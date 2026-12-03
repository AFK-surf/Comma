defmodule CommaWeb.SwarmTaskRequestReceipts do
  @moduledoc "Observe Swarm Task status and publish an explicit Router report."
  use Oban.Worker, queue: :comma_external, max_attempts: 8

  alias Comma.Ports.CftBridge
  alias Comma.SwarmTaskRequests
  alias Comma.SwarmTaskRequests.{Dispatch, Request}
  alias SalixIM.{Conversations, GroupDirectory, ModelMentionTask, ProviderConnects}

  @report_event "swarm_task_request_report"

  def task_status_changed(%{
        "task_request_id" => "srq_" <> _ = id,
        "agent_group_id" => group,
        "conversation_id" => task,
        "provider_status_version" => version
      }) do
    %{"id" => id, "group" => group, "task" => task, "version" => version}
    |> new(
      unique: [
        period: :infinity,
        states: [:available, :scheduled, :executing, :retryable, :completed]
      ]
    )
    |> insert()
    |> case do
      {:ok, _job} -> :ok
      {:error, reason} -> {:error, {:swarm_request_status_enqueue, reason}}
    end
  end

  def task_status_changed(_snapshot), do: :ok

  @impl Oban.Worker
  def timeout(_job), do: 60_000

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"id" => id, "notify" => true}}) do
    case SwarmTaskRequests.get(id) do
      %Request{reported_at: %DateTime{}} = request -> notify(request)
      _ -> :ok
    end
  end

  def perform(%Oban.Job{args: %{"id" => id, "group" => group, "task" => task}}) do
    case SwarmTaskRequests.get(id) do
      %Request{salix_group_id: ^group, task_conversation_id: ^task} = request ->
        observe_status(request, group, task)

      # Salix can publish the Task's status before dispatch records the Task ID.
      %Request{salix_group_id: ^group, status: status}
      when status in ["pending", "dispatch_uncertain"] ->
        {:error, :swarm_task_binding_pending}

      _ ->
        :ok
    end
  end

  def perform(%Oban.Job{args: %{"reconcile_due" => true}}) do
    with {:ok, ids} <- SwarmTaskRequests.claim_due_reconciliation() do
      Enum.reduce_while(ids, :ok, fn id, :ok ->
        case insert(new(%{"reconcile_id" => id})) do
          {:ok, _job} -> {:cont, :ok}
          {:error, _} = error -> {:halt, error}
        end
      end)
    end
  end

  def perform(%Oban.Job{args: %{"reconcile_id" => id}}) do
    case SwarmTaskRequests.get(id) do
      %Request{next_reconcile_at: nil} ->
        :ok

      # Bound to its CMFT thread: never looked up or created in Cloud.
      %Request{task_conversation_id: "cft_req:" <> _, status: status} = request
      when status in ["pending", "dispatch_uncertain"] ->
        if Dispatch.active?(request.dispatch_job_id),
          do: :ok,
          else: CommaWeb.CmftSwarmRequests.reconcile(request)

      %Request{status: status} = request when status in ["pending", "dispatch_uncertain"] ->
        if Dispatch.active?(request.dispatch_job_id) do
          :ok
        else
          with :ok <- Dispatch.reconcile_pending(request) do
            observe_bound(SwarmTaskRequests.get(id))
          end
        end

      request ->
        observe_bound(request)
    end
  end

  # A CMFT request has no Cloud Task: its own thread on the Swarm's machine
  # (`CommaWeb.CmftSwarmRequests`).
  defp observe_bound(%Request{task_conversation_id: "cft_req:" <> _} = request),
    do: CommaWeb.CmftSwarmRequests.reconcile(request)

  defp observe_bound(%Request{salix_group_id: group, task_conversation_id: task} = request)
       when is_binary(task),
       do: observe_status(request, group, task)

  defp observe_bound(_request), do: :ok

  defp observe_status(request, group, task) do
    with {:ok, record} <- Conversations.get_group_conversation_record(group, task),
         :ok <- record_matches(request, record) do
      status = status(record)
      version = record["provider_status_version"] || 0

      if status, do: SwarmTaskRequests.record_status(request, version, status)

      if is_nil(request.reported_at) and SwarmTaskRequests.terminal?(status) do
        with :ok <- ask_router(request, task),
             do: SwarmTaskRequests.finish_reconciliation(request)
      else
        :ok
      end
    else
      {:error, :not_found} ->
        :ok =
          SwarmTaskRequests.record_status(
            request,
            (request.task_status_version || 0) + 1,
            "cancelled"
          )

        SwarmTaskRequests.finish_reconciliation(request)

      {:error, _} = error ->
        error
    end
  end

  defp status(%{"status" => status}) when status in ~w(completed failed cancelled), do: status
  defp status(%{"status" => "active"}), do: "running"
  defp status(_record), do: nil

  defp ask_router(request, task) do
    text =
      "A Comma request's Task has ended. Read the Task and choose what may be shared with its requester. " <>
        "Use task_request.report with task_id #{task}, request_id #{request.id}, and the text to share."

    case ProviderConnects.enqueue_group_router_im_provider_message(
           request.salix_group_id,
           text,
           %{
             "provider" => "comma",
             "source_actor_type" => "provider_system",
             "app_authored" => true,
             "event_type" => @report_event
           },
           report_source(task),
           swarm_request_bft_user_id: request.bft_user_id
         ) do
      {:ok, _} -> :ok
      {:error, _} = error -> error
    end
  end

  defp notify(request) do
    with :ok <- verify_requester(request) do
      ModelMentionTask.tell_router(
        request.sender_group_id,
        "swarm-request-reported:" <> request.id,
        "A CFT Swarm request has a report. Request ID #{request.id}. Status #{request.status}.",
        "swarm_task_request_reported"
      )
    else
      {:error, :forbidden} -> :ok
      {:error, _} = error -> error
    end
  end

  @doc "Report only for the Task bound to the Router's current, product-authored status event."
  def report(
        %{"task_id" => task, "request_id" => argument_id, "content" => content},
        %{group_id: group, agent_id: agent} = ctx
      )
      when is_binary(task) and is_binary(group) and is_binary(agent) do
    with :ok <- report_origin(ctx, group, task),
         {:ok, %{"router_agent_id" => ^agent}} <- GroupDirectory.get_group(group),
         {:ok, %{"source_refs" => %{"task_request_id" => "srq_" <> _ = id}} = record} <-
           Conversations.get_group_conversation_record(group, task),
         true <- argument_id == id,
         %Request{salix_group_id: ^group, task_conversation_id: ^task} = request <-
           SwarmTaskRequests.get(id),
         :ok <- record_matches(request, record),
         true <- SwarmTaskRequests.terminal?(request.status),
         true <- SwarmTaskRequests.terminal?(record["status"]),
         :ok <- verify_requester(request),
         {:ok, _saved} <-
           SwarmTaskRequests.save_report(request, content, new(%{"id" => id, "notify" => true})) do
      {:ok, %{"status" => "reported"}}
    else
      {:error, reason}
      when reason in [:bft_subsystem_unavailable, :already_reported, :invalid_report] ->
        {:error, reason}

      _ ->
        {:error, :forbidden}
    end
  end

  def report(_args, _ctx), do: {:error, :forbidden}

  defp report_origin(ctx, group, task) do
    source = report_source(task)

    allowed? =
      Enum.any?(SalixAgent.ToolCallProvenance.origins(ctx), fn
        %{
          "provider" => "comma",
          "agent_group_id" => ^group,
          "source_actor_type" => "provider_system",
          "source_message_id" => ^source,
          "provider_context" => %{"event_type" => @report_event, "app_authored" => true}
        } ->
          true

        _ ->
          false
      end)

    if allowed?, do: :ok, else: {:error, :forbidden}
  end

  defp record_matches(%Request{id: id}, %{
         "kind" => "agent_task",
         "source_refs" => %{"task_request_id" => id}
       }),
       do: :ok

  defp record_matches(_request, _task), do: {:error, :forbidden}

  @doc false
  # The requester still holds the Workspace, a full session and CFT's
  # authority for this request (policy, link or binding, membership, role).
  def verify_requester(request) do
    with {:ok, _workspace} <- SwarmTaskRequests.current_workspace(request),
         {:ok, _principal} <-
           CommaWeb.TeamWorkspaceAdminAuth.verified_principal(
             request.requester_user_id,
             "comma_client"
           ),
         {:ok, _target} <- CftBridge.verify_swarm_task_request(Map.from_struct(request), :report) do
      :ok
    else
      {:error, :bft_subsystem_unavailable} = error -> error
      _ -> {:error, :forbidden}
    end
  end

  defp report_source(task), do: "swarm-request-report:" <> task

  defp insert(job), do: Oban.insert(Comma.Oban, job)
end
