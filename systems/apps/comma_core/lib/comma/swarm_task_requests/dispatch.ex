defmodule Comma.SwarmTaskRequests.Dispatch do
  @moduledoc "Create or recover the CFT Task for a persisted Swarm request."
  use Oban.Worker, queue: :comma_external, max_attempts: 8

  import Ecto.Query

  alias Comma.Ports.CftBridge
  alias Comma.Repo
  alias Comma.SwarmTaskRequests
  alias Comma.SwarmTaskRequests.Request

  @permanent ~w(forbidden cmft_handoff_unsupported budget_exhausted insufficient_credits teams_subscription_required)a
  @unavailable {:error, :dispatch_unavailable}
  @active_states ~w(available scheduled executing retryable suspended)

  @impl Oban.Worker
  def timeout(_job), do: 60_000

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"id" => id}} = job) do
    case SwarmTaskRequests.get(id) do
      %Request{status: "pending"} = request -> dispatch(request, job)
      _ -> :ok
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
         {:ok, %{"conversation_id" => task_id}} when is_binary(task_id) and task_id != "" <-
           CftBridge.dispatch_swarm_task_request(Map.from_struct(request)) do
      SwarmTaskRequests.dispatched(request, task_id)
    else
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

  def active?(job_id) when is_integer(job_id) do
    Repo.exists?(from(j in Oban.Job, where: j.id == ^job_id and j.state in @active_states))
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
