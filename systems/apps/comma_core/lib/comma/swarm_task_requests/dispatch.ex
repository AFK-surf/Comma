defmodule Comma.SwarmTaskRequests.Dispatch do
  @moduledoc "Create or recover the CFT Task for a persisted Swarm request."
  use Oban.Worker, queue: :comma_external, max_attempts: 8

  import Ecto.Query

  alias Comma.Ports.CftBridge
  alias Comma.Repo
  alias Comma.SwarmTaskRequests
  alias Comma.SwarmTaskRequests.Request

  @permanent ~w(forbidden inbound_whitelist_denied cmft_profile_unavailable cmft_router_unavailable cmft_rejected cmft_swarm_requests_disabled budget_exhausted insufficient_credits teams_subscription_required)a
  @unavailable {:error, :dispatch_unavailable}
  @waiting_states ~w(available scheduled retryable suspended)
  # Longer than one attempt (`timeout/1`, 60 s) with room to spare.
  @orphan_after_seconds 5 * 60

  @impl Oban.Worker
  def timeout(_job), do: 60_000

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"id" => id}} = job) do
    case SwarmTaskRequests.get(id) do
      # Bound to its CMFT thread before anything was sent: it stays on its
      # machine, never a Cloud Task (`CommaWeb.CmftSwarmRequests`).
      %Request{status: "pending", task_conversation_id: "cft_req:" <> _} = request ->
        resend_cmft(request, job)

      %Request{status: "pending"} = request ->
        dispatch(request, job)

      _ ->
        :ok
    end
  end

  defp dispatch(request, %{attempt: attempt} = job) when attempt > 1 do
    case lookup(request) do
      {:ok, %{"disposition" => "created", "conversation_id" => task}}
      when is_binary(task) and task != "" ->
        SwarmTaskRequests.dispatched(request, task)

      {:ok, %{"disposition" => "not_created"}} ->
        create(request, job, true)

      {:ok, %{"disposition" => "reserved_task_unavailable"}} ->
        create(request, job, false)

      _ ->
        @unavailable
    end
  end

  defp dispatch(request, job), do: create(request, job, true)

  defp create(request, job, confirmed_absent?) do
    with {:ok, _workspace} <- SwarmTaskRequests.current_workspace(request),
         {:ok, result} <- CftBridge.dispatch_swarm_task_request(Map.from_struct(request)),
         {:ok, task_id} <- cloud_task(result) do
      SwarmTaskRequests.dispatched(request, task_id)
    else
      # Only once Cloud holds no reservation for it: a reserved Cloud Task may
      # still commit, and the request must never run in both.
      {:cmft, :handoff} when confirmed_absent? ->
        dispatch_cmft(request, job)

      {:error, reason} when confirmed_absent? and reason in @permanent ->
        SwarmTaskRequests.dispatch_failed(request, Atom.to_string(reason))

      {:error, {:billing_unavailable, _decision}} when confirmed_absent? ->
        SwarmTaskRequests.dispatch_failed(request, "billing_unavailable")

      _error when job.attempt >= job.max_attempts ->
        settle_from_lookup(request, false)

      _error ->
        @unavailable
    end
  end

  # A Cloud Task, or a handoff to the Swarm's CMFT machine, which only Comma
  # can reach.
  defp cloud_task(%{"conversation_id" => task}) when is_binary(task) and task != "",
    do: {:ok, task}

  defp cloud_task(%{"handoff" => "cmft"}), do: {:cmft, :handoff}
  defp cloud_task(_result), do: {:error, :dispatch_unavailable}

  # A resend checks CFT's authority again, then goes only to the request's
  # mapped machine.
  defp resend_cmft(request, job) do
    with {:ok, _workspace} <- SwarmTaskRequests.current_workspace(request),
         {:ok, _verified} <-
           CftBridge.verify_swarm_task_request(Map.from_struct(request), :dispatch) do
      dispatch_cmft(request, job, :resend)
    else
      error -> settle_cmft(request, job, error, :resend)
    end
  end

  defp dispatch_cmft(request, job, phase \\ :first) do
    with :ok <- SwarmTaskRequests.admit_cmft(%{cmft: true}),
         {:ok, thread_key} <- cmft_dispatcher().dispatch(request) do
      SwarmTaskRequests.dispatched(request, thread_key)
    else
      error -> settle_cmft(request, job, error, phase)
    end
  end

  defp settle_cmft(request, job, error, phase) do
    case error do
      # A bound request may already run on its machine (its ACK lost): the
      # switch or the hosted quota stops new sends only. It waits outside the
      # in-flight limit, where its own report or the timeout ends it.
      {:error, reason}
      when reason in [:cmft_swarm_requests_disabled, :cmft_profile_unavailable] ->
        if phase == :resend or bound?(request),
          do: SwarmTaskRequests.dispatch_uncertain(request),
          else: SwarmTaskRequests.dispatch_failed(request, Atom.to_string(reason))

      {:error, reason} when reason in @permanent ->
        SwarmTaskRequests.dispatch_failed(request, Atom.to_string(reason))

      # The machine may hold the frame: leave the request to reconciliation,
      # outside the in-flight limit, where its own report can still end it.
      _ when job.attempt >= job.max_attempts ->
        case SwarmTaskRequests.get(request.id) do
          %Request{task_conversation_id: "cft_req:" <> _} = bound ->
            SwarmTaskRequests.dispatch_uncertain(bound)

          _ ->
            SwarmTaskRequests.dispatch_failed(request, "dispatch_unavailable")
        end

      _ ->
        @unavailable
    end
  end

  defp bound?(%Request{id: id}),
    do: match?(%Request{task_conversation_id: "cft_req:" <> _}, SwarmTaskRequests.get(id))

  defp cmft_dispatcher,
    do:
      SystemsRuntime.get_env(
        :comma_core,
        :cmft_swarm_request_dispatcher,
        :"Elixir.CommaWeb.CmftSwarmRequests"
      )

  @doc """
  Whether the request's dispatch job may still run. An `executing` job counts
  only while its attempt is fresh: one left `executing` by a node that died
  is an orphan, and reconciliation goes on without it.
  """
  def active?(job_id) when is_integer(job_id) do
    orphaned_before = DateTime.add(SystemsClock.utc_now(), -@orphan_after_seconds, :second)

    Repo.exists?(
      from(j in Oban.Job,
        where:
          j.id == ^job_id and
            (j.state in @waiting_states or
               (j.state == "executing" and j.attempted_at > ^orphaned_before))
      )
    )
  end

  def active?(nil), do: false

  @doc "Resolve an uncertain dispatch after its original job has stopped."
  def reconcile_pending(%Request{} = request), do: settle_from_lookup(request, true)

  defp settle_from_lookup(request, dispatch_stopped?) do
    case lookup(request) do
      {:ok, %{"disposition" => "created", "conversation_id" => task}}
      when is_binary(task) and task != "" ->
        SwarmTaskRequests.dispatched(request, task)

      {:ok, %{"disposition" => "not_created"}} ->
        SwarmTaskRequests.dispatch_failed(request, "dispatch_unavailable")

      {:ok, %{"disposition" => "reserved_task_unavailable"}} when dispatch_stopped? ->
        SwarmTaskRequests.dispatch_uncertain(request)

      _ ->
        @unavailable
    end
  end

  defp lookup(request) do
    CftBridge.lookup_swarm_task_request(%{id: request.id, salix_group_id: request.salix_group_id})
  end
end
