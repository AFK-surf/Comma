defmodule CommaWeb.TaskRequestAcceptedSupport do
  @moduledoc false

  import ExUnit.Assertions
  import ExUnit.Callbacks
  use Oban.Testing, repo: Comma.Repo
  import SalixAgent.TestSupport.Settle, only: [settle_until: 1]

  import CommaWeb.TestTaskRequestSupport,
    except: [all_enqueued: 1, perform_job: 2, perform_job: 3]

  alias CommaWeb.TestTaskRequestSupport.RequestWorker

  def setup_accepted_task_request! do
    SalixAgent.TestSupport.configure_platform_models!()
    owner = person("direct-owner", workspace: true)
    sender = person("direct-sender", workspace: true)
    grant_credits!(owner.workspace)
    start_supervised!({RequestWorker, self()})
    SystemsRuntime.put_env(:salix_agent, :llm, RequestWorker)
    {:ok, scope} = CommaWeb.SalixClient.resolve_workspace_scope(owner.workspace)
    RequestWorker.watch_router(scope["router_conversation_id"])

    %{
      owner: owner,
      sender: sender,
      scope: scope,
      group: scope["default_group_id"],
      incoming: "/v1/comma/workspaces/#{owner.workspace["id"]}/task-requests"
    }
  end

  def ask!(c, settings, content) do
    %{grant_id: grant_id} = grant!(c.owner, c.sender, settings)

    req(c.sender, :post, "/v1/comma/task-request-targets/#{grant_id}/requests",
      json: %{
        "content" => content,
        "client_request_id" => "ask-" <> String.replace(content, " ", "-"),
        "sender_workspace_id" => c.sender.workspace["id"]
      }
    )
    |> expect_status(201)
  end

  def task_record(c, task_id) do
    {:ok, task} = SalixIM.Conversations.get_group_conversation_record(c.group, task_id)
    task
  end

  def run_receipts!(task_id) do
    for job <- all_enqueued(worker: CommaWeb.TaskRequestReceipts, args: %{"task_id" => task_id}),
        do: assert(:ok = perform_job(CommaWeb.TaskRequestReceipts, job.args))
  end

  def in_review!(c, task_id) do
    # The Worker's turn and the watch's checks run on the test clock.
    SystemsClock.run_for(120_000)
    settle_until(fn -> task_record(c, task_id)["status"] == "ready_for_review" end)
    assert task_record(c, task_id)["status"] == "ready_for_review"
    run_receipts!(task_id)
  end

  def follow_up!(c, task_id, text) do
    req(c.owner, :post, "/v1/comma/groups/#{c.group}/conversations/#{task_id}/messages",
      json: %{
        "client_request_id" => "follow-up-" <> String.replace(text, " ", "-"),
        "message" => %{"type" => "text", "text" => text}
      }
    )
    |> expect_status(202)

    SystemsClock.run_for(60_000)
  end

  def sent_view(c, id),
    do: req(c.sender, :get, "/v1/comma/sent-task-requests/#{id}") |> expect_status(200)

  # The Router of the owner's Group was given nothing of the Task (a Task
  # from before its delegator was made silent: `SalixIM.StationTaskWatchTest`).
  def router_kept_out!(c, task_id) do
    refute_received :router_asked

    {:ok, %{"participants" => participants}} =
      SalixIM.Conversations.list_group_conversation_participants(c.group, task_id)

    router = Enum.find(participants, &(&1["role_label"] == "delegator"))

    assert router["notification_filter"] == %{"messages" => "none", "statuses" => "none"}

    {:ok, messages} =
      SalixIM.Conversations.list_group_conversation_messages(c.group, task_id, limit: 50)

    refute Enum.any?(messages, &SalixIM.ConversationMessage.targets_participant?(router, &1))
  end

  # The sender's Router learns of the result, never its words.
  def sender_router_told(c, id) do
    {:ok, home} = CommaWeb.SalixClient.resolve_workspace_scope(c.sender.workspace)

    {:ok, messages} =
      SalixIM.Conversations.list_group_conversation_messages(
        home["default_group_id"],
        home["router_conversation_id"],
        limit: 20
      )

    expected_source_id = "task-request-result:#{id}"

    Enum.filter(
      messages,
      &(&1["source_message_id"] == expected_source_id and
          get_in(&1, ["metadata", "event_type"]) == "task_request")
    )
  end
end
