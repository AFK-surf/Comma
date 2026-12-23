defmodule SalixWeb.ConversationMessagingTest do
  require SystemsRuntime.Proc

  @moduledoc """
  Conversation messaging end-to-end:
  POST conversations/{id}/messages accepts durable group conversation messages
  without synchronously materializing a runtime session. Router conversation
  messages remain the explicit special case that deliver into the router agent.
  Also covers the message validation contract, activity-surface dismissal, and
  the group conversation SSE events stream (`message_created` over a real
  chunked connection).
  """
  use SystemsClock.Case, async: false

  alias SalixWeb.TestSupport.SSEChunks

  use SalixAgent.TestSupport.Settle, scope: ["Elixir.SalixWeb", "Elixir.SalixEnv"]
  alias SalixAgent.LLM.Mock

  alias SalixIM.{
    ConversationServer,
    ProviderConnects,
    RouterConversationInput,
    TaskConversationInput
  }

  alias SalixStore.{Ids, Keys}

  @host {127, 0, 0, 1}
  @token "test-token"

  defmodule RecordingSlackAPI do
    @moduledoc false
    use Agent
    import Plug.Conn

    def start_link(_opts), do: Agent.start_link(fn -> [] end, name: __MODULE__)
    def requests, do: Agent.get(__MODULE__, &Enum.reverse/1)

    def init(opts), do: opts

    def call(conn, _opts) do
      {:ok, raw_body, conn} = read_body(conn)

      Agent.update(__MODULE__, fn requests ->
        [%{method: conn.method, path: conn.request_path, body: raw_body} | requests]
      end)

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(
        200,
        Jason.encode!(%{"ok" => true, "channel" => "C-loop", "ts" => "700.001"})
      )
    end
  end

  defmodule RecordingFeishuDirectDelivery do
    @moduledoc false
    @behaviour SalixIM.Ports.FeishuDirectDelivery

    use Agent

    def start_link(_opts), do: Agent.start_link(fn -> %{} end, name: __MODULE__)

    def records, do: Agent.get(__MODULE__, & &1)

    @impl true
    def post_text(connect, target, text, mentions, operation_ref) do
      record = %{
        "connect_id" => connect["connect_id"],
        "target" => target,
        "text" => text,
        "mentions" => mentions,
        "operation_ref" => operation_ref
      }

      Agent.get_and_update(__MODULE__, fn records ->
        existing = records[operation_ref]
        status = %{"message_id" => "om_calendar", "operation_ref" => operation_ref}

        if existing do
          {{:ok, status}, put_in(records, [operation_ref, "attempts"], existing["attempts"] + 1)}
        else
          {{:ok, status}, Map.put(records, operation_ref, Map.put(record, "attempts", 1))}
        end
      end)
    end

    @impl true
    def post_file(_agent_id, _connect, _target, _path, _blob_ref, _operation_ref),
      do: {:error, :unexpected_file_delivery}
  end

  defmodule CaptureAgentDelivery do
    @moduledoc false
    @behaviour SalixIM.Ports.AgentDelivery

    def notify_conversation(agent, source),
      do: SalixIM.TestSupport.ConversationDelivery.notify(__MODULE__, agent, source)

    def deliver(_agent_id, _payload, _opts), do: {:ok, :created}

    @impl true
    def get_session(_agent_id, _session_id, _opts), do: {:error, :not_implemented}

    @impl true
    def get_session_messages(_agent_id, _session_id), do: {:error, :not_implemented}

    @impl true
    def consult_memory(agent_id, session_id, question, request_id, _opts) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.Proc.self(),
        {:memory_consulted, agent_id, session_id, question, request_id}
      )

      {:ok, %{"status" => "answered", "answer" => "captured"}}
    end
  end

  defmodule BlockingMemoryDelivery do
    @moduledoc false
    @behaviour SalixIM.Ports.AgentDelivery

    @impl true
    def deliver(_agent_id, _payload, _opts), do: {:ok, :created}

    @impl true
    def get_session(_agent_id, _session_id, _opts), do: {:error, :not_implemented}

    @impl true
    def get_session_messages(_agent_id, _session_id), do: {:error, :not_implemented}

    @impl true
    def consult_memory(_agent_id, _session_id, _question, _request_id, _opts) do
      owner = SystemsRuntime.PersistentTerm.get({__MODULE__, :owner})
      SystemsRuntime.Proc.send(owner, {:memory_consultation_started, SystemsRuntime.Proc.self()})

      SystemsRuntime.Proc.receive do
        :finish_memory_consultation -> {:ok, %{"status" => "answered", "answer" => "stale"}}
      end
    end
  end

  # Routing/session-isolation fixtures keep the Worker busy. Its scripted LLM
  # does not publish a Task result; testing silent-stop recovery belongs to
  # the TaskWorkerWatch actor tests, not these exact-message assertions.
  defmodule WorkingSessionActivity do
    @behaviour SalixIM.Ports.SessionActivity
    @impl true
    def get(_agent_id, _session_id),
      do: {:ok, %{"state" => "active", "status" => "is working..."}}

    @impl true
    def subscribe(_agent_id, _session_id), do: :ok
    @impl true
    def unsubscribe(_agent_id, _session_id), do: :ok
  end

  setup context do
    if context[:keep_worker_working] do
      previous = SystemsRuntime.get_env(:salix_im, :session_activity_mod)
      SystemsRuntime.put_env(:salix_im, :session_activity_mod, WorkingSessionActivity)
      on_exit(fn -> put_or_delete_env(:salix_im, :session_activity_mod, previous) end)
    end

    :ok
  end

  setup do
    SalixAgent.TestSupport.stop_all_agents()
    prev = SystemsRuntime.get_env(:salix_store, :s3_backend)
    prev_llm = SystemsRuntime.get_env(:salix_agent, :llm)
    prev_im_provider = SystemsRuntime.get_env(:salix_agent, :im_provider_mod)
    prev_visible_reply = SystemsRuntime.get_env(:salix_agent, :visible_reply_mod)
    prev_oauth_store_mod = SystemsRuntime.get_env(:salix_agent, :oauth_store_mod)
    prev_task_create_mod = SystemsRuntime.get_env(:salix_im, :task_create_mod)
    prev_agent_delivery = SystemsRuntime.get_env(:salix_im, :agent_delivery_mod)
    prev_agent_workspace = SystemsRuntime.get_env(:salix_im, :agent_workspace_mod)
    prev_provider_app_store = SystemsRuntime.get_env(:salix_im, :provider_app_store_mod)
    prev_api_token = SystemsRuntime.get_env(:salix_web, :api_token)
    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
    SystemsRuntime.put_env(:salix_web, :api_token, @token)

    if SystemsRuntime.Proc.whereis(SalixStore.S3.Fake) do
      SalixStore.S3.Fake.reset()
    else
      start_supervised!(SalixStore.S3.Fake)
    end

    start_supervised!(Mock)
    SystemsRuntime.put_env(:salix_agent, :llm, Mock)
    SystemsRuntime.put_env(:salix_agent, :im_provider_mod, Salix.Bindings.AgentIMProvider)
    SystemsRuntime.put_env(:salix_agent, :visible_reply_mod, Salix.Bindings.AgentVisibleReply)
    SystemsRuntime.put_env(:salix_agent, :oauth_store_mod, Salix.Bindings.AgentOAuthStore)
    SystemsRuntime.put_env(:salix_im, :task_create_mod, Salix.Bindings.AgentConversations)
    SystemsRuntime.put_env(:salix_im, :agent_delivery_mod, Salix.Bindings.IMAgentDelivery)
    SystemsRuntime.put_env(:salix_im, :agent_workspace_mod, Salix.Bindings.IMAgentWorkspace)
    SystemsRuntime.put_env(:salix_im, :provider_app_store_mod, Salix.Bindings.IMProviderAppStore)

    on_exit(fn ->
      SalixAgent.TestSupport.stop_all_agents()
      SystemsRuntime.put_env(:salix_store, :s3_backend, prev)
      SystemsRuntime.put_env(:salix_agent, :llm, prev_llm)
      put_or_delete_env(:salix_agent, :im_provider_mod, prev_im_provider)
      put_or_delete_env(:salix_agent, :visible_reply_mod, prev_visible_reply)
      put_or_delete_env(:salix_agent, :oauth_store_mod, prev_oauth_store_mod)
      put_or_delete_env(:salix_im, :task_create_mod, prev_task_create_mod)
      put_or_delete_env(:salix_im, :agent_delivery_mod, prev_agent_delivery)
      put_or_delete_env(:salix_im, :agent_workspace_mod, prev_agent_workspace)
      put_or_delete_env(:salix_im, :provider_app_store_mod, prev_provider_app_store)
      put_or_delete_env(:salix_web, :api_token, prev_api_token)
    end)

    tenant_id =
      admin_req(:post, "/v1/admin/tenants", json: %{name: "Conv Tenant"}).body["tenant_id"]

    tenant_key =
      admin_req(:post, "/v1/admin/tenants/#{tenant_id}/api-keys", json: %{name: "test"}).body[
        "key"
      ]

    Process.put(:test_tenant_id, tenant_id)
    Process.put(:test_tenant_key, tenant_key)

    SalixAgent.TestSupport.configure_platform_models!()

    group =
      req(:post, "/v1/runtime/agent-groups", json: %{name: "Conv group"}).body

    agent =
      req(:post, "/v1/runtime/agents",
        json: %{
          group_id: group["group_id"],
          name: "Conv agent",
          role: "router"
        }
      ).body

    assert req(:patch, "/v1/runtime/agent-groups/#{group["group_id"]}",
             json: %{router_agent_id: agent["agent_id"]}
           ).status == 200

    {:ok, group_id: group["group_id"], agent_id: agent["agent_id"], tenant_id: tenant_id}
  end

  # Tenant-scoped calls use the tenant API key; admin_req uses the admin token
  # for the genuinely-admin surface (tenant + key creation).
  defp req(method, path, opts \\ []), do: req_as(tenant_key(), method, path, opts)

  @doc false
  def terminal_llm_response(content) when is_binary(content) do
    {:assistant, content,
     [
       %{
         id: "test-end-turn-#{SystemsRuntime.Proc.unique_integer([:positive, :monotonic])}",
         name: "end_turn",
         args: %{"outcome" => "done"}
       }
     ]}
  end

  defp admin_req(method, path, opts), do: req_as(@token, method, path, opts)

  defp req_as(token, method, path, opts) do
    headers = [{"authorization", "Bearer " <> token}]
    SalixWeb.TestSupport.EndpointClient.request!(method, path, [headers: headers] ++ opts)
  end

  defp tenant_key, do: Process.get(:test_tenant_key)

  defp router_session_id(agent_id, group_id),
    do:
      unwrap_router_session_id(ProviderConnects.agent_group_router_session_id(agent_id, group_id))

  defp unwrap_router_session_id({:ok, session_id}), do: session_id

  defp assert_direct_router_session_message(agent_id, group_id, source_id, text) do
    session_id = router_session_id(agent_id, group_id)

    assert eventually(fn ->
             case SalixAgent.InternalSessionStore.read(agent_id, session_id) do
               {:ok, session} ->
                 Enum.any?(SalixAgent.InternalSession.get(session, :messages), fn message ->
                   message.role == "user" and
                     to_string(Map.get(message, :source_message_id) || "") == source_id and
                     String.contains?(to_string(Map.get(message, :content) || ""), text)
                 end)

               _ ->
                 false
             end
           end)

    assert {:ok, messages} =
             SalixIM.RouterConversationProjection.list_group_router_messages(group_id)

    assert Enum.count(messages, &(&1["source_message_id"] == source_id)) == 1

    {:ok, session} = SalixAgent.InternalSessionStore.read(agent_id, session_id)
    session
  end

  defmodule AttachmentWriteFault do
    @moduledoc false
    @behaviour SalixStore.S3
    use Agent

    def start_link(opts), do: Agent.start_link(fn -> Map.new(opts) end, name: __MODULE__)
    def attempts, do: Agent.get(__MODULE__, & &1.attempts)

    @impl true
    def put(key, body, opts) do
      failure =
        Agent.get_and_update(__MODULE__, fn state ->
          if key == state.key do
            attempt = state.attempts + 1
            fail? = state.mode == :always or attempt == 2
            {if(fail?, do: state.reason), %{state | attempts: attempt}}
          else
            {nil, state}
          end
        end)

      if failure, do: {:error, failure}, else: SalixStore.S3.Fake.put(key, body, opts)
    end

    defdelegate get(key, opts), to: SalixStore.S3.Fake
    defdelegate list(prefix, opts), to: SalixStore.S3.Fake
    defdelegate put_stream(key, stream, opts), to: SalixStore.S3.Fake
    defdelegate stream(key, opts), to: SalixStore.S3.Fake
    defdelegate head(key), to: SalixStore.S3.Fake
    defdelegate delete(key, opts), to: SalixStore.S3.Fake
    defdelegate multipart_create(key, opts), to: SalixStore.S3.Fake
    defdelegate multipart_upload_part(key, upload_id, part_number, body), to: SalixStore.S3.Fake
    defdelegate multipart_complete(key, upload_id, parts), to: SalixStore.S3.Fake
    defdelegate multipart_abort(key, upload_id), to: SalixStore.S3.Fake
    defdelegate multipart_uploads(prefix, opts), to: SalixStore.S3.Fake
  end

  @tag :worker_file_delivery
  test "HTTP-triggered Agent corrects a rejected file_ref block before publishing a downloadable PDF",
       %{
         group_id: group_id,
         agent_id: agent_id
       } do
    conversation = create_conversation_with_agent(group_id, agent_id, title: "Deliver a PDF")
    conversation_id = conversation["conversation_id"]
    participants = conversation_participants(group_id, conversation_id)
    user = Enum.find(participants, &(&1["actor_type"] == "user"))
    participant = Enum.find(participants, &(&1["agent_id"] == agent_id))
    session_id = get_in(participant, ["payload", "session_id"])
    pdf = File.read!(Path.expand("../../salix_agent/test/fixtures/attached-report.pdf", __DIR__))
    path = "/artifacts/Apple_Report_2026.pdf"
    assert %{status: 200} = req(:put, "/v1/runtime/agents/#{agent_id}/files" <> path, body: pdf)

    block = %{
      "type" => "file",
      "file_name" => "Apple_Report_2026.pdf",
      "mime_type" => "application/pdf"
    }

    forged_ref = %{
      "kind" => "blob",
      "uuid" => String.duplicate("a", 32),
      "hash" => String.duplicate("b", 64),
      "size" => 1
    }

    bad =
      block
      |> Map.put("file_ref", %{"environment_id" => "vfs", "path" => path})
      |> Map.put("blob_ref", forged_ref)

    good = block |> Map.put("path", path) |> Map.put("blob_ref", forged_ref)

    send_call = fn id, file ->
      %{
        id: id,
        name: "call",
        args: %{
          "tool" => "im_api.internal.send_message",
          "params" => %{
            "connect_id" => "internal",
            "conversation_id" => conversation_id,
            "content" => [%{"type" => "text", "text" => "PDF report"}, file]
          }
        }
      }
    end

    Mock.script([
      {:assistant, "", [send_call.("bad-file-block", bad)]},
      {:assistant, "", [send_call.("corrected-file-block", good)]},
      terminal_llm_response("")
    ])

    assert %{status: 201} =
             req(
               :post,
               "/v1/runtime/agent-groups/#{group_id}/conversations/#{conversation_id}/messages",
               json: %{
                 participant_id: user["participant_id"],
                 actor_type: "user",
                 user_id: "current",
                 content: [%{type: "text", text: "Please deliver the PDF file"}],
                 client_request_id: "pdf-request"
               }
             )

    session =
      eventually(fn ->
        with {:ok, session} <- SalixAgent.InternalSessionStore.read(agent_id, session_id),
             {:ok, %{"status" => status}} when status in ["completed", "failed"] <-
               SalixAgent.InternalSession.lookup_async_call(session, "corrected-file-block") do
          session
        else
          _ -> nil
        end
      end)

    assert {:ok, %{"status" => "completed"}} =
             SalixAgent.InternalSession.lookup_async_call(session, "corrected-file-block")

    assert {:ok, %{"status" => "failed"} = rejected} =
             SalixAgent.InternalSession.lookup_async_call(session, "bad-file-block")

    assert Jason.encode!(rejected) =~ "path"
    assert Jason.encode!(rejected) =~ "VFS"

    response =
      req(:get, "/v1/runtime/agent-groups/#{group_id}/conversations/#{conversation_id}/messages")

    assert response.status == 200
    assert [message] = Enum.filter(response.body, &(&1["actor_type"] == "agent"))
    assert [_, file] = message["content"]
    assert file["path"] == path
    refute file["blob_ref"] == forged_ref
    assert {:ok, %{"ref" => ref}} = SalixAgent.AgentWorkspace.entry(agent_id, path)
    assert file["blob_ref"] == ref
    assert %{status: 200, body: ^pdf} = req(:get, "/v1/runtime/agents/#{agent_id}/files" <> path)
  end

  for {name, mode, reason, outcome, failures} <- [
        {"recovers after a partial multi-file materialization", :second, {:http, 503},
         "delivered", 1},
        {"exhausts the existing budget during a storage outage", :always, {:http, 503}, "failed",
         3},
        {"does not retry permanent storage rejection", :always, {:http, 403}, "failed", 1}
      ] do
    @tag :worker_file_delivery
    test "Worker attachment delivery #{name}", context do
      %{group_id: group_id, agent_id: router_id} = context

      worker =
        req(:post, "/v1/runtime/agents",
          json: %{
            group_id: group_id,
            name: "PDF worker",
            role: "worker"
          }
        ).body

      worker_id = worker["agent_id"]

      assert {:ok, task} =
               SalixCluster.TaskSchedules.create_task_conversation(
                 group_id,
                 router_id,
                 worker_id,
                 %{
                   content: "Prepare the PDF",
                   title: "PDF task",
                   client_request_id: "pdf-task",
                   origin_session_id: router_session_id(router_id, group_id)
                 }
               )

      conversation_id = task["conversation_id"]
      participants = conversation_participants(group_id, conversation_id)
      worker_participant = Enum.find(participants, &(&1["agent_id"] == worker_id))
      router_participant = Enum.find(participants, &(&1["agent_id"] == router_id))
      worker_session_id = get_in(worker_participant, ["payload", "session_id"])

      eventually_admission(group_id, conversation_id, task["message_id"], worker_participant)

      eventually(fn ->
        case SalixAgent.InternalSessionStore.read(worker_id, worker_session_id) do
          {:ok, session} -> SalixAgent.InternalSession.status(session) == :idle
          _ -> false
        end
      end)

      paths = ["/artifacts/report.pdf", "/artifacts/notes.txt"]

      bodies = [
        File.read!(Path.expand("../../salix_agent/test/fixtures/attached-report.pdf", __DIR__)),
        "notes"
      ]

      for {path, body} <- Enum.zip(paths, bodies) do
        assert %{status: 200} =
                 req(:put, "/v1/runtime/agents/#{worker_id}/files" <> path, body: body)
      end

      # Only the receiving workspace's PUT is faulted. The production binding,
      # attachment mapper, ParticipantActor and Agent session delivery all run.
      start_supervised!(
        {AttachmentWriteFault,
         key: Keys.agent_workspace_state(router_id),
         attempts: 0,
         mode: unquote(mode),
         reason: unquote(Macro.escape(reason))}
      )

      SystemsRuntime.put_env(:salix_store, :s3_backend, AttachmentWriteFault)
      old_backoff = SystemsRuntime.get_env(:salix_im, :conversation_delivery_retry_backoff_ms)
      SystemsRuntime.put_env(:salix_im, :conversation_delivery_retry_backoff_ms, 25)

      on_exit(fn ->
        # The faulting backend stops with the test; later exit callbacks
        # (the platform model settings restore) write through the Fake.
        SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
        put_or_delete_env(:salix_im, :conversation_delivery_retry_backoff_ms, old_backoff)
      end)

      # The second block has only a display title; its local copy keeps the
      # VFS name and extension.
      blocks = [
        %{"type" => "file", "path" => "/artifacts/report.pdf", "file_name" => "report.pdf"},
        %{"type" => "file", "path" => "/artifacts/notes.txt", "title" => "Meeting notes"}
      ]

      assert {:ok, sent} =
               Salix.Bindings.AgentIMProvider.call_api(
                 worker_id,
                 "internal",
                 "internal.send_message",
                 %{
                   "connect_id" => "internal",
                   "tool_call_id" => "deliver-worker-files",
                   "params" => %{
                     "conversation_id" => conversation_id,
                     "content" => [%{"type" => "text", "text" => "Files ready"} | blocks]
                   },
                   "tool_context" => %{
                     "runtime_kind" => "internal",
                     "session_id" => worker_session_id
                   }
                 }
               )

      message_id = sent["message_id"]

      progress = eventually_admission(group_id, conversation_id, message_id, router_participant)

      if unquote(outcome) == "failed",
        do: assert(AttachmentWriteFault.attempts() == unquote(failures))

      source_id =
        "groupconv:#{conversation_id}:#{message_id}:#{router_participant["participant_id"]}"

      if unquote(outcome) == "delivered" do
        session =
          eventually(fn ->
            with {:ok, session} <-
                   SalixAgent.InternalSessionStore.read(
                     router_id,
                     router_session_id(router_id, group_id)
                   ),
                 true <-
                   Enum.any?(
                     SalixAgent.InternalSession.get(session, :messages),
                     &(Map.get(&1, :source_message_id) == source_id)
                   ) do
              session
            else
              _ -> nil
            end
          end)

        assert [_] =
                 Enum.filter(
                   SalixAgent.InternalSession.get(session, :messages),
                   &(&1.role == "user" and Map.get(&1, :source_message_id) == source_id)
                 )

        for {{path, body}, index} <- Enum.zip(paths, bodies) |> Enum.with_index(1) do
          local = "/.conversation-attachments/#{message_id}/#{index}-#{Path.basename(path)}"

          assert %{status: 200, body: ^body} =
                   req(:get, "/v1/runtime/agents/#{router_id}/files" <> local)

          assert {:ok, %{"ref" => source_ref}} = SalixAgent.AgentWorkspace.entry(worker_id, path)

          assert {:ok, %{"ref" => ^source_ref}} =
                   SalixAgent.AgentWorkspace.entry(router_id, local)
        end
      else
        assert inspect(progress["last_rejection"]) =~ "cannot share Conversation attachment"

        case SalixAgent.InternalSessionStore.read(
               router_id,
               router_session_id(router_id, group_id)
             ) do
          {:ok, session} ->
            refute Enum.any?(
                     SalixAgent.InternalSession.get(session, :messages),
                     &(Map.get(&1, :source_message_id) == source_id)
                   )

          {:error, :not_found} ->
            :ok
        end
      end

      assert %{status: 200, body: messages} =
               req(
                 :get,
                 "/v1/runtime/agent-groups/#{group_id}/conversations/#{conversation_id}/messages"
               )

      assert [_] = Enum.filter(messages, &(&1["message_id"] == message_id))
    end
  end

  test "memory consultation search resolves a Task hit to its exact Worker Session", %{
    group_id: group_id,
    agent_id: router_id
  } do
    SystemsRuntime.put_env(:salix_im, :agent_delivery_mod, CaptureAgentDelivery)

    worker =
      req(:post, "/v1/runtime/agents",
        json: %{
          group_id: group_id,
          name: "Recall worker",
          role: "worker"
        }
      ).body

    attrs = %{
      "title" => "Recall deployment",
      "content" => "The recall needle is blue deployment.",
      "client_request_id" => "recall-task-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    }

    assert {:ok, conversation_id} =
             ConversationServer.reserve_task_conversation_id(
               group_id,
               router_id,
               worker["agent_id"],
               attrs
             )

    assert {:ok, %{"conversation_id" => ^conversation_id}} =
             TaskConversationInput.create_with_id(
               group_id,
               conversation_id,
               router_id,
               worker["agent_id"],
               attrs
               |> Map.put("schedule", %{
                 "schedule_id" => nil,
                 "command" => attrs["content"]
               })
               |> Map.put("initial_message_attrs", %{
                 "kind" => "message",
                 "actor_type" => "agent",
                 "agent_id" => router_id,
                 "content" => attrs["content"],
                 "metadata" => %{"message_type" => "task_command"},
                 "client_request_id" => "delegate-" <> conversation_id
               })
             )

    assert {:ok, %{targets: [target], truncated: false}} =
             Salix.Bindings.AgentConversations.search_worker_sessions(
               group_id,
               "recall needle",
               [],
               10
             )

    assert target.agent_id == worker["agent_id"]
    assert Ids.valid_participant_id?(target.participant_id)
    assert Ids.valid_session_id?(target.session_id)
    assert target.runtime_kind == "internal"
    assert target.conversation_ref["conversation_id"] == conversation_id
    assert target.conversation_ref["snippet"] =~ "recall needle"

    assert {:ok, %{targets: [keyword_target], truncated: false}} =
             Salix.Bindings.AgentConversations.search_worker_sessions(
               group_id,
               "unrelated recall deployment words",
               [],
               10
             )

    assert keyword_target.agent_id == worker["agent_id"]
    assert keyword_target.session_id == target.session_id

    assert {:ok, %{targets: [referenced_target], truncated: false}} =
             Salix.Bindings.AgentConversations.search_worker_sessions(
               group_id,
               "keywords that do not match",
               [%{"conversation_id" => conversation_id}],
               10
             )

    assert referenced_target.agent_id == worker["agent_id"]
    assert referenced_target.session_id == target.session_id
    assert referenced_target.conversation_ref["conversation_id"] == conversation_id

    assert {:ok, before_conversation} =
             SalixIM.Conversations.get_group_conversation(group_id, conversation_id)

    assert {:ok, before_participants} =
             SalixIM.Conversations.list_group_conversation_participants(
               group_id,
               conversation_id
             )

    assert {:ok, before_messages} =
             SalixIM.Conversations.list_group_conversation_messages(
               group_id,
               conversation_id,
               limit: 100
             )

    assert {:ok, %{"status" => "answered", "answer" => "captured"}} =
             Salix.Bindings.AgentConversations.consult_worker_session(
               group_id,
               target,
               "What did this Worker remember?",
               "memory-consultation-test",
               timeout: 1_000
             )

    settle_receive(
      {:memory_consulted, worker_id, session_id, "What did this Worker remember?",
       "memory-consultation-test"}
    )

    assert worker_id == worker["agent_id"]
    assert session_id == target.session_id

    assert {:ok, ^before_conversation} =
             SalixIM.Conversations.get_group_conversation(group_id, conversation_id)

    assert {:ok, ^before_participants} =
             SalixIM.Conversations.list_group_conversation_participants(
               group_id,
               conversation_id
             )

    assert {:ok, ^before_messages} =
             SalixIM.Conversations.list_group_conversation_messages(
               group_id,
               conversation_id,
               limit: 100
             )

    SystemsRuntime.put_env(:salix_im, :agent_delivery_mod, BlockingMemoryDelivery)

    SystemsRuntime.PersistentTerm.put(
      {BlockingMemoryDelivery, :owner},
      SystemsRuntime.Proc.self()
    )

    on_exit(fn -> SystemsRuntime.PersistentTerm.erase({BlockingMemoryDelivery, :owner}) end)

    stale_consultation =
      SystemsRuntime.Task.async(fn ->
        Salix.Bindings.AgentConversations.consult_worker_session(
          group_id,
          target,
          "Can a removed Participant still authorize this answer?",
          "memory-consultation-stale-binding",
          timeout: 1_000
        )
      end)

    settle_receive({:memory_consultation_started, consultation_pid})

    assert {:ok, _participant} =
             ConversationServer.deactivate_group_conversation_participant(
               group_id,
               conversation_id,
               target.participant_id
             )

    SystemsRuntime.Proc.send(consultation_pid, :finish_memory_consultation)
    assert {:error, _reason} = settled_await(stale_consultation)

    assert {:ok, %{targets: [], truncated: false}} =
             Salix.Bindings.AgentConversations.search_worker_sessions(
               group_id,
               "recall needle",
               [%{"conversation_id" => Ids.new_conversation_id()}],
               10
             )
  end

  test "Feishu calendar notifications deliver directly without creating a Router Conversation",
       %{group_id: group_id, tenant_id: tenant_id, agent_id: router_id} do
    start_supervised!(RecordingFeishuDirectDelivery)
    previous_delivery = SystemsRuntime.get_env(:salix_im, :feishu_direct_delivery_mod)

    SystemsRuntime.put_env(
      :salix_im,
      :feishu_direct_delivery_mod,
      RecordingFeishuDirectDelivery
    )

    on_exit(fn ->
      put_or_delete_env(:salix_im, :feishu_direct_delivery_mod, previous_delivery)
    end)

    now = SystemsClock.system_time(:millisecond)

    connect = %{
      "connect_id" => "feishu-calendar-#{SystemsRuntime.Proc.unique_integer([:positive])}",
      "tenant_id" => tenant_id,
      "group_id" => group_id,
      "provider" => "feishu",
      "status" => "connected",
      "app_name" => "calendar-notify-test",
      "app_id" => "cli_calendar_notify",
      "app_secret" => "secret",
      "inbound_agent_id" => router_id,
      "bot_open_id" => "ou_bot",
      "created_at" => now,
      "updated_at" => now
    }

    assert {:ok, ^connect} =
             SalixStore.CasRecord.create(
               Keys.ctl_im_connect(group_id, connect["connect_id"]),
               connect
             )

    target = %{
      "provider" => "feishu",
      "mode" => "notify",
      "tenant_id" => tenant_id,
      "group_id" => group_id,
      "connect_id" => connect["connect_id"],
      "chat_id" => "oc_calendar",
      "mentions" => %{
        "mode" => "users",
        "users" => [%{"user_id" => "ou_alice", "name" => "Alice"}]
      }
    }

    event = %{
      "event_id" => "evt-calendar-1",
      "title" => "项目同步会",
      "start_time" => "2026-07-20T10:00:00+08:00",
      "time_zone" => "Asia/Shanghai",
      "meet_url" => "https://meet.google.com/abc-defg-hij"
    }

    assert {:ok, :queued} =
             Salix.Bindings.MeetingCalendarNotifier.notify(target, event, "occurrence-1")

    assert {:ok, :queued} =
             Salix.Bindings.MeetingCalendarNotifier.notify(target, event, "occurrence-1")

    assert %{
             "calendar-notify:occurrence-1" => %{
               "attempts" => 2,
               "connect_id" => connect_id,
               "operation_ref" => "calendar-notify:occurrence-1",
               "target" => %{"chat_id" => "oc_calendar", "chat_type" => "group"},
               "mentions" => %{
                 "mode" => "users",
                 "users" => [%{"user_id" => "ou_alice", "name" => "Alice"}]
               }
             }
           } = RecordingFeishuDirectDelivery.records()

    assert connect_id == connect["connect_id"]
  end

  defmodule TwoTaskDelegationLLM do
    @moduledoc false
    @behaviour SalixAgent.LLM

    use Agent

    def start_link(_opts \\ []) do
      Agent.start_link(fn -> %{} end, name: __MODULE__)
    end

    def configure(config) when is_map(config) do
      ensure_started()
      Agent.update(__MODULE__, fn _ -> config end)
    end

    @impl true
    def complete(messages, tools), do: complete_stream(messages, tools, fn _ -> :ok end, [])

    @impl true
    def complete(messages, tools, llm_opts),
      do: complete_stream(messages, tools, fn _ -> :ok end, llm_opts)

    @impl true
    def complete_stream(messages, tools, on_delta),
      do: complete_stream(messages, tools, on_delta, [])

    @impl true
    def complete_stream(messages, tools, on_delta, _llm_opts) do
      config = config()

      cond do
        completed_delegate_results?(messages) ->
          stream("delegated", on_delta)
          SalixWeb.ConversationMessagingTest.terminal_llm_response("delegated")

        router_task_request?(messages, tools) ->
          stream("delegating two tasks", on_delta)

          {:assistant, "delegating two tasks",
           [
             %{
               id: "delegate-a",
               name: "call",
               args: %{
                 "tool" => "im_api.internal.task.create",
                 "params" => %{
                   "runs_on" => %{"kind" => "default"},
                   "connect_id" => "internal",
                   "agent_id" => config.target_agent_id,
                   "content" => config.task_a_content,
                   "title" => "Task A"
                 }
               }
             },
             %{
               id: "delegate-b",
               name: "call",
               args: %{
                 "tool" => "im_api.internal.task.create",
                 "params" => %{
                   "runs_on" => %{"kind" => "default"},
                   "connect_id" => "internal",
                   "agent_id" => config.target_agent_id,
                   "content" => config.task_b_content,
                   "title" => "Task B"
                 }
               }
             }
           ]}

        true ->
          stream("worker received task", on_delta)
          SalixWeb.ConversationMessagingTest.terminal_llm_response("worker received task")
      end
    end

    defp ensure_started do
      case SystemsRuntime.Proc.whereis(__MODULE__) do
        nil -> {:ok, _pid} = start_link()
        _pid -> :ok
      end
    end

    defp config do
      ensure_started()
      Agent.get(__MODULE__, & &1)
    end

    defp completed_delegate_results?(messages) do
      ids =
        messages
        |> Enum.filter(fn message ->
          (Map.get(message, :role) || Map.get(message, "role")) == "runtime" and
            (Map.get(message, :type) || Map.get(message, "type")) == "tool_call_completed"
        end)
        |> Enum.map(&(Map.get(&1, :source_tool_call_id) || Map.get(&1, "source_tool_call_id")))
        |> MapSet.new()

      MapSet.subset?(MapSet.new(["delegate-a", "delegate-b"]), ids)
    end

    defp router_task_request?(messages, tools) do
      has_tool?(tools, "call") and
        messages_text(messages) =~ "create two tasks for the codex worker"
    end

    defp has_tool?(tools, name) do
      Enum.any?(tools, &((Map.get(&1, "name") || Map.get(&1, :name)) == name))
    end

    defp messages_text(messages) do
      messages
      |> Enum.map(&(Map.get(&1, :content) || Map.get(&1, "content") || ""))
      |> Enum.map_join("\n", &content_text/1)
    end

    defp content_text(content) when is_binary(content), do: content

    defp content_text(content) when is_list(content) do
      content
      |> Enum.map(fn
        %{"text" => text} -> text
        %{text: text} -> text
        other -> inspect(other)
      end)
      |> Enum.join("\n")
    end

    defp content_text(content), do: to_string(content)

    defp stream(text, on_delta) do
      if text != "", do: on_delta.(text)
    end
  end

  defp create_conversation(group_id, attrs) do
    attrs = Map.new(attrs, fn {key, value} -> {to_string(key), value} end)

    req(:post, "/v1/runtime/agent-groups/#{group_id}/conversations",
      json:
        attrs
        |> Map.put_new(
          "client_request_id",
          "test-create-#{SystemsRuntime.Proc.unique_integer([:positive])}"
        )
        |> Map.put_new("title", "Chat")
        |> Map.put_new("participants", [])
    ).body
  end

  defp create_conversation_with_agent(group_id, agent_id, attrs) do
    attrs = Map.new(attrs, fn {key, value} -> {to_string(key), value} end)
    now = SystemsClock.system_time(:millisecond)

    create_conversation(group_id, %{
      "title" => attrs["title"] || "Chat",
      "participants" => [
        %{
          "actor_type" => "user",
          "user_id" => "current",
          "state" => "active",
          "notification_filter" => %{"messages" => "all", "statuses" => "none"},
          "created_at" => now,
          "updated_at" => now
        },
        %{
          "actor_type" => "agent",
          "agent_id" => agent_id,
          "role_label" => "agent",
          "state" => "active",
          "notification_filter" => %{"messages" => "all", "statuses" => "none"},
          "created_at" => now,
          "updated_at" => now
        }
      ]
    })
  end

  defp conversation_participants(group_id, conversation_id) do
    req(
      :get,
      "/v1/runtime/agent-groups/#{group_id}/conversations/#{conversation_id}/participants"
    ).body["participants"] || []
  end

  test "provider participant message route queues provider-only delivery", %{group_id: group_id} do
    conversation =
      create_conversation(group_id, %{
        "title" => "Provider route",
        "participants" => [
          %{
            "actor_type" => "provider",
            "provider" => "slack",
            "role_label" => "slack_thread",
            "state" => "active",
            "notification_filter" => %{"messages" => "all", "statuses" => "none"},
            "payload" => %{
              "connect_id" => "route-connect",
              "workspace_id" => "T-route",
              "channel_id" => "C-route",
              "thread_ts" => "111.000"
            }
          }
        ]
      })

    conversation_id = conversation["conversation_id"]
    assert SalixStore.Ids.valid_conversation_id?(conversation_id)

    [provider_participant] = conversation_participants(group_id, conversation_id)
    participant_id = provider_participant["participant_id"]
    assert SalixStore.Ids.valid_participant_id?(participant_id)

    response =
      req(
        :post,
        "/v1/runtime/agent-groups/#{group_id}/conversations/#{conversation_id}/provider-participants/#{URI.encode_www_form(participant_id)}/messages",
        json: %{
          "idempotency_key" => "route-provider-message",
          "content" => [%{"type" => "text", "text" => "Task: https://task.example"}],
          "metadata" => %{"source" => "route_test"}
        }
      )

    assert response.status == 202
    assert response.body["delivery_status"] == "queued"
    assert response.body["participant_id"] == participant_id

    [command] =
      req(:get, "/v1/runtime/agent-groups/#{group_id}/conversations/#{conversation_id}/messages").body

    assert command["kind"] == "app_event"
    assert command["delivery_filter"] == %{"participant_ids" => [participant_id]}

    delivery =
      eventually_delivery(group_id, conversation_id, response.body["message_id"], participant_id)

    assert delivery["delivery_kind"] == "participant_notification"
    assert delivery["notification_kind"] == "provider_participant_message"
    assert delivery["participant_actor_type"] == "provider"
    assert delivery["participant_payload"]["connect_id"] == "route-connect"
    assert delivery["participant_payload"]["channel_id"] == "C-route"
    assert delivery["participant_payload"]["thread_ts"] == "111.000"

    assert delivery["message_content"] == [
             %{"type" => "text", "text" => "Task: https://task.example"}
           ]
  end

  test "a product Task without a Router round selects a model with its prepared Participant identity",
       %{
         group_id: group_id,
         agent_id: router_id,
         tenant_id: tenant_id
       } do
    SalixAgent.TestSupport.subscription!(tenant_id, "codex")
    alias SalixAgent.DecideFixture
    DecideFixture.start_provider()
    DecideFixture.put_env(:llm_metering_mod, DecideFixture.Meter)
    DecideFixture.put_env(:event_archive_mod, DecideFixture.Archive)
    DecideFixture.put_env(:decide_test_pid, SystemsRuntime.Proc.self())
    DecideFixture.put_env(:decide_test_deny, false)

    policy = %{
      "mode" => "jev",
      "instructions" => "Choose the model for this Task.",
      "candidates" => [
        %{"model" => "gpt-6-sol", "reasoning_effort" => "medium", "description" => "Workhorse"},
        %{"model" => "gpt-6-luna", "reasoning_effort" => "medium", "description" => "Small model"}
      ]
    }

    assert req(:patch, "/v1/runtime/agent-groups/#{group_id}",
             json: %{task_model_selection: policy}
           ).status == 200

    Mock.script([{:final, "Product task complete"}])

    assert {:ok, created} =
             SalixIM.TaskPlacement.create_task_conversation(group_id, router_id, %{
               "content" => "Find the answer",
               "title" => "Product task",
               "client_request_id" => "product-selection"
             })

    settle_receive({:decision_request, _, _, _})
    settle_receive({:decision_meter_before, %{entrypoint: "task_model_selection"} = before})
    assert before.salix_agent_id == router_id
    assert before.session_id == router_session_id(router_id, group_id)
    assert before.billing_context["salix_agent_id"] == router_id
    assert before.billing_context["salix_group_id"] == group_id
    settle_receive({:decision_archive, %{boundary: :llm_request} = archived})
    assert archived.agent_id == before.salix_agent_id
    assert archived.session_id == before.session_id

    participant =
      Enum.find(
        conversation_participants(group_id, created["conversation_id"]),
        &(&1["role_label"] == "worker")
      )

    assert participant["payload"]["session_model"]["model"] == "gpt-6-sol"

    {:ok, conversation} =
      SalixIM.Conversations.get_group_conversation(group_id, created["conversation_id"])

    evidence = conversation["metadata"]["task_model_selection"]
    assert evidence["session_id"] == participant["payload"]["session_id"]
    assert evidence["policy_mode"] == "jev"
    assert evidence["decision_source"] == "jev"
    assert evidence["usage"] == %{"input_tokens" => 123, "output_tokens" => 7}
    refute Enum.any?(~w(request decision route source), &Map.has_key?(evidence, &1))
  end

  test "routing and explicit Tasks keep the same paid and platform choices", ctx do
    alias SalixWeb.Dashboard.{RoutingForm, RoutingModels}

    {:ok, _profile} =
      SalixAgent.AccountPool.create(ctx.tenant_id, %{
        "credential_kind" => "provider_api_key",
        "source" => "deepseek",
        "api_key" => "fixture-routing-paid-key-0000000000"
      })

    paid = %{
      "kind" => "catalog",
      "model" => "deepseek-flash",
      "reasoning_effort" => "high",
      "allow_paid" => true
    }

    {:ok, group} = Salix.Control.Groups.get(ctx.group_id, ctx.tenant_id)
    {:ok, %{"models" => models}} = RoutingModels.load(group, ctx.tenant_id)

    for {kind, choice} <- [
          {"paid", paid},
          {"platform", %{"kind" => "platform", "tier" => "worker"}}
        ] do
      rows = %{
        "0" => %{
          "key" => "research",
          "description" => "Research tasks",
          "model" => RoutingForm.model_key(choice),
          "effort" => choice["reasoning_effort"] || "default"
        }
      }

      {:ok, policy} = RoutingForm.policy(nil, rows, true, models)

      for {id, model} <- [{"explicit-#{kind}", choice}, {"routed-#{kind}", nil}] do
        if is_nil(model) do
          assert req(:patch, "/v1/runtime/agent-groups/#{ctx.group_id}",
                   json: %{task_model_selection: policy}
                 ).status == 200
        end

        Mock.script([{:final, "Task complete"}])

        assert {:ok, created} =
                 SalixIM.TaskPlacement.create_task_conversation(ctx.group_id, ctx.agent_id, %{
                   "content" => "Research the question",
                   "client_request_id" => id,
                   "model" => model
                 })

        worker =
          Enum.find(
            conversation_participants(ctx.group_id, created["conversation_id"]),
            &(&1["role_label"] == "worker")
          )

        assert worker["payload"]["session_model"] == choice

        if is_nil(model) do
          {:ok, conversation} =
            SalixIM.Conversations.get_group_conversation(ctx.group_id, created["conversation_id"])

          assert conversation["metadata"]["task_model_selection"]["selected_model"] == choice
        end
      end
    end
  end

  test "explicit Task selection rejects inherited choices and commits the requested effort", %{
    group_id: group_id,
    agent_id: router_id,
    tenant_id: tenant_id
  } do
    SalixAgent.TestSupport.subscription!(tenant_id, "codex")

    policy = %{
      "mode" => "explicit",
      "actions" => [
        %{"model" => "gpt-6-sol", "reasoning_effort" => "medium"}
      ]
    }

    assert req(:patch, "/v1/runtime/agent-groups/#{group_id}",
             json: %{task_model_selection: policy}
           ).status == 200

    worker =
      req(:post, "/v1/runtime/agents",
        json: %{group_id: group_id, name: "Explicit worker", role: "worker"}
      ).body

    params = %{
      "runs_on" => %{"kind" => "default"},
      "agent_id" => worker["agent_id"],
      "content" => "List the requested records",
      "title" => "Explicit task"
    }

    assert {:error, _} =
             call_internal_provider(
               router_id,
               group_id,
               "internal.task.create",
               params,
               "explicit-omitted"
             )

    choice = %{"kind" => "catalog", "model" => "gpt-6-sol", "reasoning_effort" => "medium"}

    assert {:error, _} =
             call_internal_provider(
               router_id,
               group_id,
               "internal.task.create",
               Map.put(params, "model", Map.delete(choice, "reasoning_effort")),
               "explicit-effort-omitted"
             )

    Mock.script([{:final, "Explicit task complete"}])

    assert {:ok, created} =
             call_internal_provider(
               router_id,
               group_id,
               "internal.task.create",
               Map.put(params, "model", choice),
               "explicit-valid"
             )

    participant =
      Enum.find(
        conversation_participants(group_id, created["conversation_id"]),
        &(&1["agent_id"] == worker["agent_id"])
      )

    assert eventually(fn ->
             case SalixAgent.InternalSessionStore.read(
                    worker["agent_id"],
                    participant["payload"]["session_id"]
                  ) do
               {:ok, session} ->
                 SalixAgent.InternalSession.get(session, :model)["reasoning_effort"] == "medium"

               _ ->
                 false
             end
           end)
  end

  test "product Task creation enforces explicit choices before committing", %{
    group_id: group_id,
    agent_id: router_id,
    tenant_id: tenant_id
  } do
    SalixAgent.TestSupport.subscription!(tenant_id, "codex")

    policy = %{
      "mode" => "explicit",
      "actions" => [
        %{"model" => "gpt-6-sol", "reasoning_effort" => "medium"}
      ]
    }

    assert req(:patch, "/v1/runtime/agent-groups/#{group_id}",
             json: %{task_model_selection: policy}
           ).status == 200

    attrs = %{"content" => "List records", "client_request_id" => "product-explicit"}
    choice = %{"kind" => "catalog", "model" => "gpt-6-sol", "reasoning_effort" => "medium"}

    for model <- [
          nil,
          Map.put(choice, "model", "gpt-6-luna"),
          Map.delete(choice, "reasoning_effort")
        ] do
      assert {:error, {:bad_request, message}} =
               SalixIM.TaskPlacement.create_task_conversation(
                 group_id,
                 router_id,
                 attrs
                 |> Map.put("model", model)
                 |> Map.put("client_request_id", "product-explicit-" <> Jason.encode!(model))
               )

      assert message =~ "choose an allowed model"
    end

    assert {:ok, page} = SalixIM.Conversations.list_group_conversations(group_id, limit: 100)
    refute Enum.any?(page["data"], &(&1["kind"] == "agent_task"))

    Mock.script([{:final, "Explicit product task complete"}])

    assert {:ok, created} =
             SalixIM.TaskPlacement.create_task_conversation(
               group_id,
               router_id,
               Map.put(attrs, "model", choice)
             )

    worker =
      Enum.find(
        conversation_participants(group_id, created["conversation_id"]),
        &(&1["role_label"] == "worker")
      )

    assert worker["payload"]["session_model"]["reasoning_effort"] == "medium"
  end

  test "routing errors explain recovery and leave no Task, while direct routes keep metadata small",
       %{
         group_id: group_id,
         agent_id: router_id,
         tenant_id: tenant_id
       } do
    SalixAgent.TestSupport.subscription!(tenant_id, "codex")
    alias SalixAgent.DecideFixture
    DecideFixture.start_provider()
    DecideFixture.put_env(:llm_metering_mod, DecideFixture.Meter)
    DecideFixture.put_env(:event_archive_mod, DecideFixture.Archive)
    DecideFixture.put_env(:decide_test_pid, SystemsRuntime.Proc.self())
    DecideFixture.put_env(:decide_test_deny, false)

    entry = %{
      "key" => "all",
      "description" => "All tasks",
      "model" => %{"kind" => "catalog", "model" => "gpt-6-sol", "reasoning_effort" => "medium"}
    }

    policy = %{
      "mode" => "routes",
      "schema_version" => 2,
      "revision" => "compact",
      "entries" => [entry, Map.put(entry, "key", "other")]
    }

    assert req(:patch, "/v1/runtime/agent-groups/#{group_id}",
             json: %{task_model_selection: policy}
           ).status == 200

    long = String.duplicate("任务", 12_000)
    attrs = %{"client_request_id" => "failed-routing"}

    assert {:error, {:task_model_selection_failed, oversized}} =
             SalixIM.TaskPlacement.create_task_conversation(
               group_id,
               router_id,
               Map.put(attrs, "content", long)
             )

    assert oversized =~ "input_too_large"
    assert oversized =~ "64 KiB"
    assert oversized =~ "Shorten"
    settle_refute_receive({:decision_request, _, _, _})

    for {content, code} <- [{"rate", "rate_limited"}, {"slow", "timeout"}] do
      assert {:error, {:task_model_selection_failed, message}} =
               SalixIM.TaskPlacement.create_task_conversation(
                 group_id,
                 router_id,
                 attrs
                 |> Map.put("content", content)
                 |> Map.put("client_request_id", "failed-routing-" <> content)
               )

      assert message =~ code
      assert message =~ "Retry"
      settle_receive({:decision_request, _, _, _})
    end

    # A billing refusal keeps the Team scope for HTTP endpoints.
    DecideFixture.put_env(:decide_test_deny, %{
      reason: "insufficient_credits",
      exhaustion_scope: :team_member_cap
    })

    assert {:error, {:task_model_selection_failed, billing}} =
             SalixIM.TaskPlacement.create_task_conversation(
               group_id,
               router_id,
               attrs
               |> Map.put("content", "billing")
               |> Map.put("client_request_id", "failed-routing-billing")
             )

    assert {:billing_unavailable, "insufficient_credits", "team_member_cap"} =
             Salix.Bindings.AgentConversations.classify_selection_error(billing)

    settle_refute_receive({:decision_request, _, _, _})
    DecideFixture.put_env(:decide_test_deny, false)

    assert {:ok, page} = SalixIM.Conversations.list_group_conversations(group_id, limit: 100)
    refute Enum.any?(page["data"], &(&1["kind"] == "agent_task"))

    # One entry requires no inference, so a large command is still valid.
    assert req(:patch, "/v1/runtime/agent-groups/#{group_id}",
             json: %{task_model_selection: Map.put(policy, "entries", [entry])}
           ).status == 200

    Mock.script([{:final, "Long task complete"}])

    assert {:ok, created} =
             SalixIM.TaskPlacement.create_task_conversation(
               group_id,
               router_id,
               Map.put(attrs, "content", long)
             )

    {:ok, conversation} =
      SalixIM.Conversations.get_group_conversation(group_id, created["conversation_id"])

    evidence = conversation["metadata"]["task_model_selection"]
    assert evidence["policy_mode"] == "routes"
    assert evidence["decision_source"] == "direct"
    assert evidence["rule_version"] == "compact"
    assert evidence["tag_key"] == "all"
    assert byte_size(Jason.encode!(evidence)) < 1024
    refute Enum.any?(~w(request decision route source), &Map.has_key?(evidence, &1))
    settle_refute_receive({:decision_request, _, _, _})
  end

  test "Task tool selects a model with code-built Jev input and preserves it on retry", %{
    group_id: group_id,
    agent_id: router_id,
    tenant_id: tenant_id
  } do
    SalixAgent.TestSupport.subscription!(tenant_id, "codex")
    alias SalixAgent.DecideFixture

    state =
      SalixAgent.InternalSession.new(router_id, router_session_id(router_id, group_id), %{
        "billing_context" => %{"billing_account_id" => "selection-test"}
      })

    :ok = SalixAgent.TestSupport.SessionFixture.seed(router_id, state)
    DecideFixture.start_provider()
    DecideFixture.put_env(:llm_metering_mod, DecideFixture.Meter)
    DecideFixture.put_env(:event_archive_mod, DecideFixture.Archive)
    DecideFixture.put_env(:decide_test_pid, SystemsRuntime.Proc.self())
    DecideFixture.put_env(:decide_test_deny, false)

    policy = %{
      "mode" => "jev",
      "instructions" => "Choose the model for this Task.",
      "candidates" => [
        %{"model" => "gpt-6-sol", "reasoning_effort" => "medium", "description" => "Workhorse"},
        %{"model" => "gpt-6-luna", "reasoning_effort" => "medium", "description" => "Small model"}
      ]
    }

    assert req(:patch, "/v1/runtime/agent-groups/#{group_id}",
             json: %{task_model_selection: policy}
           ).status == 200

    worker =
      req(:post, "/v1/runtime/agents",
        json: %{group_id: group_id, name: "Selected worker", role: "worker"}
      ).body

    worker_id = worker["agent_id"]

    params = %{
      "runs_on" => %{"kind" => "default"},
      "agent_id" => worker_id,
      "content" => "Find the answer",
      "title" => "Selected task"
    }

    {:ok, manual} = SalixIM.Provider.provider_manual("internal", router_id)
    create = Enum.find(manual["apis"], &(&1["name"] == "internal.task.create"))
    assert Map.has_key?(create["input_schema"]["properties"], "model")
    assert Map.has_key?(create["input_schema"]["properties"], "runs_on")

    Mock.script([{:final, "Explicit model complete"}])

    assert {:ok, explicit} =
             call_internal_provider(
               router_id,
               group_id,
               "internal.task.create",
               Map.put(params, "model", %{"kind" => "catalog", "model" => "gpt-6-luna"}),
               "override"
             )

    explicit_worker =
      Enum.find(
        conversation_participants(group_id, explicit["conversation_id"]),
        &(&1["agent_id"] == worker_id)
      )

    assert explicit_worker["payload"]["session_model"]["model"] == "gpt-6-luna"

    # Invalid target discovery must not spend a decision call.
    assert {:error, _} =
             call_internal_provider(
               router_id,
               group_id,
               "internal.task.create",
               Map.put(params, "agent_id", "missing-worker"),
               "missing-worker"
             )

    settle_refute_receive({:decision_request, _, _, _})

    Mock.script([{:final, "Task complete"}])

    assert {:ok, created} =
             call_internal_provider(
               router_id,
               group_id,
               "internal.task.create",
               params,
               "selected-task"
             )

    settle_receive({:decision_request, _, _, request})

    assert request ==
             Map.put(
               SalixIM.TaskModelSelection.request(policy, params["content"]),
               "model",
               "jev-fixture"
             )

    settle_receive({:decision_meter_before, %{entrypoint: "task_model_selection"} = before})
    assert before.entrypoint == "task_model_selection"
    assert before.salix_agent_id == router_id
    assert before.session_id == router_session_id(router_id, group_id)

    settle_receive(
      {:decision_archive,
       %{boundary: :llm_request, agent_id: ^router_id, payload: %{"request_body" => _}} = archived}
    )

    assert archived.session_id == before.session_id
    assert Jason.decode!(archived.payload["request_body"]) == request

    conversation_id = created["conversation_id"]

    participant =
      Enum.find(
        conversation_participants(group_id, conversation_id),
        &(&1["agent_id"] == worker_id)
      )

    assert participant["payload"]["session_model"]["model"] == "gpt-6-sol"

    session =
      eventually(fn ->
        case SalixAgent.InternalSessionStore.read(worker_id, participant["payload"]["session_id"]) do
          {:ok, session} -> if SalixAgent.InternalSession.get(session, :model), do: session
          _ -> nil
        end
      end)

    assert SalixAgent.InternalSession.get(session, :model)["model"] == "gpt-6-sol"

    assert {:ok, replay} =
             call_internal_provider(
               router_id,
               group_id,
               "internal.task.create",
               params,
               "selected-task"
             )

    assert replay["conversation_id"] == conversation_id
    assert replay["inserted"] == false
    settle_refute_receive({:decision_request, _, _, _})
  end

  test "a learning route table learns from accepted reviews and rejects replay conflicts and other tenants",
       context do
    %{group_id: group_id, agent_id: router_id, tenant_id: tenant_id} = context
    alias SalixAgent.TaskRouting.Learner
    params = prepare_learning_worker(context)

    entry = %{
      "key" => "records",
      "description" => "Read records",
      "model" => %{"kind" => "catalog", "model" => "gpt-6-sol", "reasoning_effort" => "medium"}
    }

    policy = %{
      "mode" => "routes",
      "schema_version" => 2,
      "revision" => "learning",
      "learning" => true,
      "entries" => [entry]
    }

    assert req(:patch, "/v1/runtime/agent-groups/#{group_id}",
             json: %{task_model_selection: policy}
           ).status == 200

    generation = Learner.generation(entry["key"], entry["description"])
    Mock.script([{:final, "Graded work complete"}])

    assert {:ok, task} =
             call_internal_provider(
               router_id,
               group_id,
               "internal.task.create",
               params,
               "learning-1"
             )

    id = task["conversation_id"]
    {:ok, conversation} = SalixIM.Conversations.get_group_conversation(group_id, id)
    evidence = conversation["metadata"]["task_model_selection"]
    assert evidence["learning_generation"] == generation
    assert evidence["learning_reason"] in ~w(initial explore)
    arm = Jason.decode!(evidence["learning_arm"])
    assert arm["model"] == evidence["selected_model"]["model"]
    assert arm["reasoning_effort"] == evidence["selected_model"]["reasoning_effort"]

    await_learning_worker(group_id, id, "Graded work complete")

    {:ok, review} =
      ConversationServer.update_group_conversation(group_id, id, %{
        "status" => "ready_for_review"
      })

    assert {:ok, %{"status" => "completed"}} =
             ConversationServer.set_task_status(
               group_id,
               id,
               "completed",
               review["updated_at"],
               "usr_learning"
             )

    # Accepting the review records the Task's sample without a grader.
    assert eventually(fn ->
             match?(
               {:ok, %{"routes" => [%{"revision" => 1}]}},
               Salix.TaskRoutingLearning.get(group_id, tenant_id)
             )
           end)

    {:ok, %{"routes" => [route]}} = Salix.TaskRoutingLearning.get(group_id, tenant_id)
    assert route["generation"] == generation
    assert Enum.any?(route["arms"], &(&1["arm"] == evidence["learning_arm"] and &1["tasks"] == 1))

    grade = %{"outcome" => "task_failure"}

    # The Task gave its one sample; a different grade conflicts with it.
    assert req(:post, "/v1/runtime/agent-groups/#{group_id}/routing-learning/feedback/#{id}",
             json: grade
           ).status == 409

    assert req(:post, "/v1/runtime/agent-groups/#{group_id}/routing-learning/feedback/#{id}",
             json: %{outcome: String.duplicate("x", 5000)}
           ).status == 413

    {:ok, other} = Salix.Control.Tenants.create(%{"name" => "Other learning tenant"})

    assert {:error, :not_found} =
             Salix.TaskRoutingLearning.feedback(group_id, other["tenant_id"], id, grade)

    # A changed description starts new evidence for its route only.
    changed = put_in(policy, ["entries", Access.at(0), "description"], "Read many records")

    assert req(:patch, "/v1/runtime/agent-groups/#{group_id}",
             json: %{task_model_selection: changed}
           ).status == 200

    assert {:ok, %{"routes" => [%{"revision" => 0}]}} =
             Salix.TaskRoutingLearning.get(group_id, tenant_id)

    assert req(:patch, "/v1/runtime/agent-groups/#{group_id}",
             json: %{task_model_selection: Map.delete(changed, "learning")}
           ).status == 200

    assert {:error, :learning_disabled} = Salix.TaskRoutingLearning.get(group_id, tenant_id)
  end

  test "the platform route table routes built-in Tasks and learns in its own evidence only",
       context do
    %{group_id: group_id, agent_id: router_id} = context
    alias SalixAgent.{AccountPool, PlatformModels}
    alias SalixAgent.TaskRouting.Learner
    params = prepare_learning_worker(context)
    platform = AccountPool.platform_tenant()

    on_exit(fn ->
      SalixStore.S3.delete(Keys.ctl_system_platform_models())

      SalixAgent.SubscriptionStore.query(
        "DELETE FROM subscription_accounts WHERE tenant_id=$1",
        [platform]
      )
    end)

    {:ok, profile} =
      AccountPool.create(platform, %{
        "credential_kind" => "provider_api_key",
        "source" => "custom",
        "api_key" => "sk-platform-routing-0123456789",
        "base_url" => "https://gateway.example.test/v1",
        "protocol" => "responses",
        "models" => ["gpt-6-sol", "gpt-6-luna"]
      })

    {:ok, _} =
      PlatformModels.put(%{
        "tiers" => %{"worker" => %{"profile_id" => profile["id"], "model" => "gpt-6-luna"}}
      })

    # A fresh route key: the platform's evidence is shared by every Group.
    entry = %{
      "key" => "records-" <> SystemsRuntime.Proc.uuid(),
      "description" => "Read records",
      "model" => %{
        "kind" => "platform",
        "tier" => "worker",
        "model" => "gpt-6-sol",
        "reasoning_effort" => "low"
      }
    }

    policy = %{
      "mode" => "routes",
      "schema_version" => 2,
      "revision" => "platform-learning",
      "learning" => true,
      "entries" => [entry]
    }

    {:ok, _} = PlatformModels.put_routing(nil, policy)

    # Learning must keep distinct effort arms, including exploration candidates.
    choices =
      for n <- 1..100 do
        {:ok, choice, _} =
          Salix.TaskRoutingLearning.choose(
            %{"routing_scope" => "platform"},
            policy,
            %{"tag_key" => entry["key"]},
            entry["model"],
            "effort-task-#{n}"
          )

        choice
      end

    assert Enum.any?(choices, &(&1["reasoning_effort"] == "low"))
    assert Enum.any?(choices, &(&1["reasoning_effort"] in ["medium", "high"]))

    generation = Learner.generation(entry["key"], entry["description"])
    Mock.script([{:final, "Platform routed work complete"}])

    assert {:ok, task} =
             call_internal_provider(
               router_id,
               group_id,
               "internal.task.create",
               params,
               "platform-routing-1"
             )

    id = task["conversation_id"]
    {:ok, conversation} = SalixIM.Conversations.get_group_conversation(group_id, id)
    evidence = conversation["metadata"]["task_model_selection"]
    assert evidence["routing_scope"] == "platform"
    assert evidence["tag_key"] == entry["key"]
    assert evidence["learning_generation"] == generation
    %{"kind" => "platform", "tier" => "worker", "model" => chosen} = evidence["selected_model"]
    assert chosen in ~w(gpt-6-sol gpt-6-luna)
    assert Jason.decode!(evidence["learning_arm"]) == evidence["selected_model"]

    worker = await_learning_worker(group_id, id, "Platform routed work complete")
    assert worker["payload"]["session_model"] == evidence["selected_model"]

    assert {:ok, llm} =
             SalixAgent.ModelChoice.resolve_llm(evidence["selected_model"], context.tenant_id)

    llm = Map.new(llm, fn {key, value} -> {to_string(key), value} end)
    assert llm["base_url"] == "catalog://"
    assert llm["platform_only"] == true
    assert llm["credential_scope"] == "platform"
    assert llm["model"] == chosen
    assert llm["reasoning_effort"] == evidence["selected_model"]["reasoning_effort"]
    refute Map.has_key?(llm, "api_key")
    refute Map.has_key?(llm, "protocol")

    transport = fn url, opts ->
      assert url == "https://gateway.example.test/v1/responses"
      body = Jason.decode!(opts[:body])
      assert body["model"] == chosen

      assert get_in(body, ["reasoning", "effort"]) ==
               evidence["selected_model"]["reasoning_effort"]

      {:ok,
       %{
         status: 200,
         body: %{
           "output" => [
             %{"type" => "message", "content" => [%{"type" => "output_text", "text" => "ok"}]}
           ]
         }
       }}
    end

    admit_seen = SystemsRuntime.Atomics.new(1, [])

    assert {:final, "ok"} =
             AccountPool.dispatch(
               Map.put(llm, "platform_admit", fn nil ->
                 SystemsRuntime.Atomics.put(admit_seen, 1, 1)
                 :ok
               end),
               fn opts ->
                 SalixLlm.Provider.complete(
                   [%{role: "user", content: "Check route"}],
                   [],
                   Map.put(opts, "transport", transport)
                 )
               end
             )

    assert SystemsRuntime.Atomics.get(admit_seen, 1) == 1

    {:ok, review} =
      ConversationServer.update_group_conversation(group_id, id, %{
        "status" => "ready_for_review"
      })

    assert {:ok, %{"status" => "completed"}} =
             ConversationServer.set_task_status(
               group_id,
               id,
               "completed",
               review["updated_at"],
               "usr_platform_learning"
             )

    # The accepted review is the platform's sample, not the Group's.
    assert eventually(fn ->
             match?(
               {:ok, %{"routes" => [%{"revision" => 1}]}},
               Salix.TaskRoutingLearning.platform_summary(policy)
             )
           end)

    assert {:ok, %{"routes" => [%{"revision" => 0}]}} =
             Salix.TaskRoutingLearning.summary(group_id, policy)

    # A tenant cannot grade the platform's evidence.
    assert req(:post, "/v1/runtime/agent-groups/#{group_id}/routing-learning/feedback/#{id}",
             json: %{outcome: "task_failure"}
           ).status == 409

    # A Slack thread bound to Tasks makes a built-in Task: the platform table
    # routes it once, and redelivery keeps its model.
    slack_id = Ids.new_conversation_id()

    materialization = %{
      "title" => "Slack request",
      "command" => "Read the records",
      "created_at" => SystemsClock.system_time(:millisecond)
    }

    for _delivery <- 1..2 do
      assert {:ok, %{"conversation_id" => ^slack_id}} =
               TaskConversationInput.ensure_with_id(
                 group_id,
                 slack_id,
                 params["agent_id"],
                 materialization
               )
    end

    {:ok, slack} = SalixIM.Conversations.get_group_conversation(group_id, slack_id)
    slack_evidence = slack["metadata"]["task_model_selection"]
    assert slack_evidence["routing_scope"] == "platform"
    assert slack_evidence["tag_key"] == entry["key"]

    slack_worker =
      Enum.find(conversation_participants(group_id, slack_id), &(&1["role_label"] == "worker"))

    assert slack_worker["payload"]["session_model"] == slack_evidence["selected_model"]

    # A Group with its own route table keeps it: the platform table is not used.
    group_entry = %{
      "key" => "records",
      "description" => "Read records",
      "model" => %{"kind" => "catalog", "model" => "gpt-6-sol", "reasoning_effort" => "medium"}
    }

    assert req(:patch, "/v1/runtime/agent-groups/#{group_id}",
             json: %{
               task_model_selection: %{
                 "mode" => "routes",
                 "schema_version" => 2,
                 "revision" => "group",
                 "entries" => [group_entry]
               }
             }
           ).status == 200

    Mock.script([{:final, "Group routed work complete"}])

    assert {:ok, group_task} =
             call_internal_provider(
               router_id,
               group_id,
               "internal.task.create",
               params,
               "platform-routing-2"
             )

    {:ok, group_conversation} =
      SalixIM.Conversations.get_group_conversation(group_id, group_task["conversation_id"])

    group_evidence = group_conversation["metadata"]["task_model_selection"]
    assert group_evidence["routing_scope"] == "group"
    assert group_evidence["selected_model"]["model"] == "gpt-6-sol"
  end

  defp await_learning_worker(group_id, id, content) do
    worker = Enum.find(conversation_participants(group_id, id), &(&1["role_label"] == "worker"))

    assert eventually(fn ->
             case SalixAgent.InternalAgentRuntime.get_session_messages(
                    worker["agent_id"],
                    worker["payload"]["session_id"]
                  ) do
               {:ok, history} ->
                 Enum.any?(
                   history["messages"],
                   &(&1["role"] == "assistant" and content_text(&1["content"]) == content)
                 )

               _ ->
                 false
             end
           end)

    worker
  end

  defp prepare_learning_worker(%{group_id: group_id, agent_id: router_id, tenant_id: tenant_id}) do
    alias SalixAgent.DecideFixture

    state =
      SalixAgent.InternalSession.new(router_id, router_session_id(router_id, group_id), %{
        "billing_context" => %{"billing_account_id" => "learning-test"}
      })

    :ok = SalixAgent.TestSupport.SessionFixture.seed(router_id, state)
    DecideFixture.start_provider()
    DecideFixture.put_env(:llm_metering_mod, DecideFixture.Meter)
    DecideFixture.put_env(:event_archive_mod, DecideFixture.Archive)
    DecideFixture.put_env(:decide_test_pid, SystemsRuntime.Proc.self())
    DecideFixture.put_env(:decide_test_deny, false)
    profile_id = SalixAgent.SubscriptionStore.id()

    {:ok, sealed} =
      SalixAgent.SubscriptionStore.seal(tenant_id, profile_id, %{
        "access_token" => "test-only-subscription"
      })

    {:ok, _} =
      SalixAgent.SubscriptionStore.create(tenant_id, %{
        "id" => profile_id,
        "credential" => "subscription",
        "source" => "codex",
        "email" => "learning-test@example.com",
        "disabled" => false,
        "status" => "ok",
        "credentials" => sealed,
        "prepared" => true,
        "expires_at" => DateTime.to_iso8601(DateTime.add(SystemsClock.utc_now(), 3600))
      })

    worker =
      req(:post, "/v1/runtime/agents",
        json: %{group_id: group_id, name: "Learning worker", role: "worker"}
      ).body

    %{
      "runs_on" => %{"kind" => "default"},
      "agent_id" => worker["agent_id"],
      "content" => "List the records",
      "title" => "Learning task"
    }
  end

  test "route tables apply updated rules while committed Tasks keep their model", %{
    group_id: group_id,
    agent_id: router_id
  } do
    alias SalixAgent.DecideFixture

    state =
      SalixAgent.InternalSession.new(router_id, router_session_id(router_id, group_id), %{
        "billing_context" => %{"billing_account_id" => "tag-rule-test"}
      })

    :ok = SalixAgent.TestSupport.SessionFixture.seed(router_id, state)
    DecideFixture.start_provider()
    DecideFixture.put_env(:llm_metering_mod, DecideFixture.Meter)
    DecideFixture.put_env(:event_archive_mod, DecideFixture.Archive)
    DecideFixture.put_env(:decide_test_pid, SystemsRuntime.Proc.self())
    DecideFixture.put_env(:decide_test_deny, false)

    tenant_id = SalixStore.Ids.tenant_id_from_group!(group_id)
    profile_id = SalixAgent.SubscriptionStore.id()

    {:ok, sealed} =
      SalixAgent.SubscriptionStore.seal(tenant_id, profile_id, %{
        "access_token" => "test-only-subscription"
      })

    {:ok, _} =
      SalixAgent.SubscriptionStore.create(tenant_id, %{
        "id" => profile_id,
        "credential" => "subscription",
        "source" => "codex",
        "email" => "rule-test@example.com",
        "disabled" => false,
        "status" => "ok",
        "credentials" => sealed,
        "prepared" => true,
        "expires_at" => DateTime.to_iso8601(DateTime.add(SystemsClock.utc_now(), 3600))
      })

    policy = %{
      "mode" => "routes",
      "schema_version" => 2,
      "revision" => "R0",
      "entries" => [
        %{
          "key" => "records",
          "description" => "Record lookups",
          "model" => %{
            "kind" => "catalog",
            "model" => "gpt-6-sol",
            "reasoning_effort" => "medium"
          }
        },
        %{
          "key" => "other",
          "description" => "Everything else",
          "model" => %{"kind" => "catalog", "model" => "gpt-6-luna", "reasoning_effort" => "high"}
        }
      ]
    }

    assert req(:patch, "/v1/runtime/agent-groups/#{group_id}",
             json: %{task_model_selection: policy}
           ).status == 200

    worker =
      req(:post, "/v1/runtime/agents",
        json: %{group_id: group_id, name: "Rule worker", role: "worker"}
      ).body

    worker_id = worker["agent_id"]

    params = %{
      "runs_on" => %{"kind" => "default"},
      "agent_id" => worker_id,
      "content" => "List the requested records",
      "title" => "Rule task"
    }

    Mock.script([{:final, "Explicit task complete"}])

    assert {:ok, explicit} =
             call_internal_provider(
               router_id,
               group_id,
               "internal.task.create",
               Map.put(params, "model", %{"kind" => "catalog", "model" => "gpt-6-luna"}),
               "tag-override"
             )

    participant =
      Enum.find(
        conversation_participants(group_id, explicit["conversation_id"]),
        &(&1["agent_id"] == worker_id)
      )

    assert participant["payload"]["session_model"]["model"] == "gpt-6-luna"

    settle_refute_receive({:decision_request, _, _, _})

    Mock.script([{:final, "First task complete"}])

    assert {:ok, created} =
             call_internal_provider(
               router_id,
               group_id,
               "internal.task.create",
               params,
               "tag-rule-task"
             )

    settle_receive({:decision_request, _, _, request})
    assert request["state"] == params["content"]

    assert request["questions"] ==
             SalixIM.TaskModelSelection.request(policy, params["content"])["questions"]

    conversation =
      req(
        :get,
        "/v1/runtime/agent-groups/#{group_id}/conversations/#{created["conversation_id"]}"
      ).body

    evidence = conversation["metadata"]["task_model_selection"]
    assert evidence["policy_mode"] == "routes"
    assert evidence["decision_source"] == "jev"
    assert evidence["usage"] == %{"input_tokens" => 123, "output_tokens" => 7}
    refute Enum.any?(~w(request decision route source), &Map.has_key?(evidence, &1))
    assert evidence["tag_key"] == "records"
    assert evidence["rule_version"] == "R0"
    assert evidence["selected_model"]["model"] == "gpt-6-sol"

    participant =
      Enum.find(
        conversation_participants(group_id, created["conversation_id"]),
        &(&1["agent_id"] == worker_id)
      )

    first_session_id = participant["payload"]["session_id"]

    assert eventually(fn ->
             {:ok, history} =
               SalixAgent.InternalAgentRuntime.get_session_messages(worker_id, first_session_id)

             Enum.any?(
               history["messages"],
               &(&1["role"] == "assistant" and
                   content_text(&1["content"]) == "First task complete")
             )
           end)

    policy =
      policy
      |> Map.put("revision", "R1")
      |> put_in(
        ["entries", Access.at(0), "model"],
        %{"kind" => "catalog", "model" => "gpt-6-luna", "reasoning_effort" => "high"}
      )

    assert req(:patch, "/v1/runtime/agent-groups/#{group_id}",
             json: %{task_model_selection: policy}
           ).status == 200

    assert {:ok, replay} =
             call_internal_provider(
               router_id,
               group_id,
               "internal.task.create",
               params,
               "tag-rule-task"
             )

    assert replay["conversation_id"] == created["conversation_id"]
    settle_refute_receive({:decision_request, _, _, _})
    {:ok, first_session} = SalixAgent.InternalSessionStore.read(worker_id, first_session_id)
    assert SalixAgent.InternalSession.get(first_session, :model)["model"] == "gpt-6-sol"

    Mock.script([{:final, "Second task complete"}])

    assert {:ok, next} =
             call_internal_provider(
               router_id,
               group_id,
               "internal.task.create",
               params,
               "tag-rule-next"
             )

    settle_receive({:decision_request, _, _, next_request})
    assert next_request == request

    next_conversation =
      req(:get, "/v1/runtime/agent-groups/#{group_id}/conversations/#{next["conversation_id"]}").body

    next_evidence = next_conversation["metadata"]["task_model_selection"]
    assert next_evidence["rule_version"] == "R1"
    assert next_evidence["tag_key"] == evidence["tag_key"]
    assert next_evidence["selected_model"]["model"] == "gpt-6-luna"
    assert next_evidence["selected_model"]["reasoning_effort"] == "high"

    next_participant =
      Enum.find(
        conversation_participants(group_id, next["conversation_id"]),
        &(&1["agent_id"] == worker_id)
      )

    assert eventually(fn ->
             {:ok, history} =
               SalixAgent.InternalAgentRuntime.get_session_messages(
                 worker_id,
                 next_participant["payload"]["session_id"]
               )

             Enum.any?(
               history["messages"],
               &(&1["role"] == "assistant" and
                   content_text(&1["content"]) == "Second task complete")
             )
           end)

    {:ok, second_session} =
      SalixAgent.InternalSessionStore.read(worker_id, next_participant["payload"]["session_id"])

    assert SalixAgent.InternalSession.get(second_session, :model)["reasoning_effort"] == "high"
  end

  test "failed automatic selection creates no Task and can retry the same command", %{
    group_id: group_id,
    agent_id: router_id,
    tenant_id: tenant_id
  } do
    SalixAgent.TestSupport.subscription!(tenant_id, "codex")
    alias SalixAgent.DecideFixture

    state =
      SalixAgent.InternalSession.new(router_id, router_session_id(router_id, group_id), %{
        "billing_context" => %{"billing_account_id" => "selection-test"}
      })

    :ok = SalixAgent.TestSupport.SessionFixture.seed(router_id, state)
    DecideFixture.start_provider()
    DecideFixture.put_env(:llm_metering_mod, DecideFixture.Meter)
    DecideFixture.put_env(:event_archive_mod, DecideFixture.Archive)
    DecideFixture.put_env(:decide_test_pid, SystemsRuntime.Proc.self())
    DecideFixture.put_env(:decide_test_deny, true)

    policy = %{
      "mode" => "jev",
      "instructions" => "Choose the model",
      "candidates" => [
        %{"model" => "gpt-6-sol", "reasoning_effort" => "medium", "description" => "Workhorse"},
        %{"model" => "gpt-6-luna", "reasoning_effort" => "medium", "description" => "Small model"}
      ]
    }

    assert req(:patch, "/v1/runtime/agent-groups/#{group_id}",
             json: %{task_model_selection: policy}
           ).status == 200

    worker =
      req(:post, "/v1/runtime/agents",
        json: %{group_id: group_id, name: "Retry worker", role: "worker"}
      ).body

    params = %{
      "runs_on" => %{"kind" => "default"},
      "agent_id" => worker["agent_id"],
      "content" => "Retry this command"
    }

    assert {:error, error} =
             call_internal_provider(
               router_id,
               group_id,
               "internal.task.create",
               params,
               "retry-selection"
             )

    assert error =~ "task_model_selection_failed"
    assert {:ok, page} = SalixIM.Conversations.list_group_conversations(group_id, limit: 100)
    refute Enum.any?(page["data"], &(&1["kind"] == "agent_task"))
    SystemsRuntime.put_env(:salix_agent, :decide_test_deny, false)
    Mock.script([{:final, "Task complete"}])

    assert {:ok, _} =
             call_internal_provider(
               router_id,
               group_id,
               "internal.task.create",
               params,
               "retry-selection"
             )

    settle_receive({:decision_request, _, _, _})
  end

  test "internal Task-create provider returns production binding validation failures as errors",
       %{
         group_id: group_id,
         agent_id: router_id
       } do
    assert {:error, "content is required"} =
             call_internal_provider(
               router_id,
               group_id,
               "internal.task.create",
               %{},
               "invalid-production-task-create"
             )
  end

  test "im_api.internal.task.create task conversation uses normal participant dispatch and source context",
       %{
         group_id: group_id,
         agent_id: delegator_id
       } do
    target =
      req(:post, "/v1/runtime/agents",
        json: %{
          group_id: group_id,
          name: "Task worker",
          role: "worker"
        }
      ).body

    target_id = target["agent_id"]
    parent = create_conversation_with_agent(group_id, delegator_id, %{title: "Parent chat"})
    parent_conversation_id = parent["conversation_id"]
    task_request_id = "task-e2e-#{SystemsRuntime.Proc.unique_integer([:positive])}"

    assert {:ok, result} =
             SalixCluster.TaskSchedules.create_task_conversation(
               group_id,
               delegator_id,
               target_id,
               %{
                 content: "compute 6*7",
                 title: "Math task",
                 client_request_id: task_request_id,
                 origin_session_id: router_session_id(delegator_id, group_id),
                 source_refs: %{"parent_conversation_id" => parent_conversation_id}
               }
             )

    conversation_id = result["conversation_id"]
    assert SalixStore.Ids.valid_conversation_id?(conversation_id)
    assert result["delivery_status"] == "queued"
    assert result["worker_agent_id"] == target_id

    conversation =
      req(:get, "/v1/runtime/agent-groups/#{group_id}/conversations/#{conversation_id}").body

    assert conversation["kind"] == "agent_task"
    assert conversation["created_by_agent_id"] == delegator_id
    assert conversation["source_refs"]["parent_conversation_id"] == parent_conversation_id

    participants = conversation_participants(group_id, conversation_id)

    # Router agents always use the canonical group router session. The original
    # task source stays in conversation context, not participant session
    # identity.
    assert Enum.any?(
             participants,
             &(&1["agent_id"] == delegator_id and &1["role_label"] == "delegator" and
                 get_in(&1, ["payload", "session_id"]) ==
                   router_session_id(delegator_id, group_id) and
                 not Map.has_key?(&1, "session_id"))
           )

    assert Enum.any?(
             participants,
             &(&1["agent_id"] == target_id and &1["role_label"] == "worker" and
                 SalixStore.Ids.valid_session_id?(get_in(&1, ["payload", "session_id"])) and
                 not Map.has_key?(&1, "session_id"))
           )

    worker_participant = Enum.find(participants, &(&1["agent_id"] == target_id))
    delegator_participant = Enum.find(participants, &(&1["agent_id"] == delegator_id))
    worker_participant_id = worker_participant["participant_id"]
    delegator_participant_id = delegator_participant["participant_id"]
    worker_session_id = get_in(worker_participant, ["payload", "session_id"])
    refute worker_session_id == router_session_id(delegator_id, group_id)

    assert {:ok, _retry_result} =
             SalixCluster.TaskSchedules.create_task_conversation(
               group_id,
               delegator_id,
               target_id,
               %{
                 content: "compute 6*7",
                 title: "Math task",
                 client_request_id: task_request_id,
                 origin_session_id: router_session_id(delegator_id, group_id),
                 source_refs: %{"parent_conversation_id" => parent_conversation_id}
               }
             )

    retry_worker =
      group_id
      |> conversation_participants(conversation_id)
      |> Enum.find(&(&1["agent_id"] == target_id))

    assert get_in(retry_worker, ["payload", "session_id"]) == worker_session_id

    messages =
      req(
        :get,
        "/v1/runtime/agent-groups/#{group_id}/conversations/#{conversation_id}/messages"
      ).body

    assert [
             %{
               "actor_type" => "agent",
               "agent_id" => ^delegator_id,
               "participant_id" => ^delegator_participant_id,
               "content" => [%{"type" => "text", "text" => "compute 6*7"}]
             }
           ] = messages

    session =
      eventually(fn ->
        case SalixAgent.InternalSessionStore.read(target_id, worker_session_id) do
          {:ok, session} ->
            if Enum.any?(
                 SalixAgent.InternalSession.get(session, :messages),
                 &(&1.role == "user" and &1.content == "compute 6*7")
               ) do
              session
            end

          _ ->
            nil
        end
      end)

    assert Enum.any?(
             SalixAgent.InternalSession.get(session, :messages),
             &(&1.role == "summary" and
                 &1.content =~ "conversation_kind: agent_task" and
                 &1.content =~ "participant_id: #{worker_participant_id}" and
                 &1.content =~ "participant_role_label: worker" and
                 not (&1.content =~ "parent_conversation_id") and
                 &1.content =~ "from_participant_id: #{delegator_participant_id}" and
                 &1.content =~ "from_role_label: delegator" and
                 &1.content =~ "conversation_id: #{conversation_id}")
           )

    assert Enum.any?(
             SalixAgent.InternalSession.get(session, :messages),
             &(&1.role == "user" and &1.content == "compute 6*7")
           )

    assert {:ok, worker_result} =
             SalixIM.ConversationServer.append_group_conversation_agent_message(
               group_id,
               conversation_id,
               target_id,
               %{
                 "client_request_id" => "worker-report-1",
                 "content" => [%{"type" => "text", "text" => "result is 42"}]
               }
             )

    assert worker_result["delivery_status"] == "queued"

    delegator_session_id = router_session_id(delegator_id, group_id)

    delegator_session =
      eventually(fn ->
        case SalixAgent.InternalSessionStore.read(delegator_id, delegator_session_id) do
          {:ok, session} ->
            if Enum.any?(
                 SalixAgent.InternalSession.get(session, :messages),
                 &(&1.role == "user" and &1.content == "result is 42")
               ) do
              session
            end

          _ ->
            nil
        end
      end)

    report_context =
      Enum.find(
        SalixAgent.InternalSession.get(delegator_session, :messages),
        &(&1.role == "summary" and
            &1.content =~ "from_participant_id: #{worker_participant_id}")
      )

    assert report_context.content =~ "conversation_kind: agent_task"
    assert report_context.content =~ "participant_id: #{delegator_participant_id}"
    assert report_context.content =~ "participant_role_label: delegator"
    # The delegator delivers the report to the Task's parent, which the
    # report names as a fact. No instruction comes with it.
    assert report_context.content =~ "- parent_conversation_id: #{parent_conversation_id}"
    assert report_context.content =~ "from_role_label: worker"
    refute report_context.content =~ "im_api.internal.send_message"

    assert SalixAgent.InternalSession.session_id(delegator_session) != worker_session_id
  end

  test "Slack endpoint ignores own bot mentions and accepts app-attributed users",
       %{group_id: group_id, tenant_id: tenant_id, agent_id: router_id} do
    secret = "slack-loop-secret"
    app_id = "A-loop-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    now = SystemsClock.system_time(:millisecond)

    connect = %{
      "connect_id" => "slack-loop-#{SystemsRuntime.Proc.unique_integer([:positive])}",
      "tenant_id" => tenant_id,
      "group_id" => group_id,
      "provider" => "slack",
      "app_name" => "loop-test",
      "app_id" => app_id,
      "signing_secret" => secret,
      "inbound_agent_id" => router_id,
      "bot_token" => "xoxb-loop-test",
      "bot_id" => "B-own",
      "bot_user_id" => "Ubot",
      "workspace_id" => "T-worker",
      "oauth_completed_at" => now,
      "created_at" => now,
      "updated_at" => now
    }

    assert {:ok, ^connect} =
             SalixStore.CasRecord.create(
               Keys.ctl_im_connect(group_id, connect["connect_id"]),
               connect
             )

    start_supervised!(RecordingSlackAPI)

    port = SalixIM.TestSupport.BanditServer.start_plug!(RecordingSlackAPI)

    previous_slack_api_base = SystemsRuntime.get_env(:salix_im, :slack_api_base_url)
    SystemsRuntime.put_env(:salix_im, :slack_api_base_url, "http://127.0.0.1:#{port}")

    on_exit(fn ->
      put_or_delete_env(:salix_im, :slack_api_base_url, previous_slack_api_base)
    end)

    ignored_response =
      post_slack_event!(
        secret,
        slack_envelope(app_id, "Ev-own-bot-profile", %{
          "type" => "app_mention",
          "subtype" => "bot_message",
          "bot_id" => "B-own",
          "text" => "echo <@Ubot>",
          "channel" => "C-loop",
          "channel_type" => "channel",
          "ts" => "700.000"
        })
      )

    assert ignored_response.status == 200
    assert ignored_response.body == %{"ignored" => true}

    SystemsClock.sleep(50)
    assert SalixIM.RouterConversationProjection.list_group_router_messages(group_id) == {:ok, []}

    assert {:ok, %{"data" => conversations}} =
             SalixIM.Conversations.list_group_conversations(group_id, limit: 10)

    refute Enum.any?(conversations, &(&1["kind"] == "agent_task"))
    assert RecordingSlackAPI.requests() == []

    Mock.script([{:final, "accepted human reply"}])

    deliver_slack_event!(
      secret,
      slack_envelope(app_id, "Ev-human-same-app", %{
        "type" => "app_mention",
        "user" => "U-human",
        "bot_id" => "B-own",
        "app_id" => app_id,
        "bot_profile" => %{"app_id" => app_id},
        "text" => "<@Ubot> human request",
        "channel" => "C-loop",
        "channel_type" => "channel",
        "ts" => "700.002"
      })
    )

    source_id = "im_provider:slack:#{connect["connect_id"]}:C-loop:700.002"

    assert_direct_router_session_message(router_id, group_id, source_id, "human request")

    deliver_slack_event!(
      secret,
      slack_envelope(app_id, "Ev-human-same-app-duplicate", %{
        "type" => "message",
        "user" => "U-human",
        "bot_id" => "B-own",
        "app_id" => app_id,
        "bot_profile" => %{"app_id" => app_id},
        "text" => "<@Ubot> human request",
        "channel" => "C-loop",
        "channel_type" => "channel",
        "ts" => "700.002"
      })
    )

    SystemsClock.sleep(50)

    {:ok, session} =
      SalixAgent.InternalSessionStore.read(router_id, router_session_id(router_id, group_id))

    assert Enum.count(
             SalixAgent.InternalSession.get(session, :messages),
             &(&1.role == "user" and
                 to_string(Map.get(&1, :source_message_id) || "") == source_id)
           ) == 1
  end

  test "Slack endpoint ignores foreign Task-card metadata without entering settlement",
       %{group_id: group_id, tenant_id: tenant_id, agent_id: router_id} do
    secret = "slack-foreign-task-card-secret"
    app_id = "A-foreign-task-card-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    connect_id = "slack-foreign-task-card-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    foreign_conversation_id = Ids.new_conversation_id()
    now = SystemsClock.system_time(:millisecond)

    connect = %{
      "connect_id" => connect_id,
      "tenant_id" => tenant_id,
      "group_id" => group_id,
      "provider" => "slack",
      "app_name" => "foreign-task-card-test",
      "app_id" => app_id,
      "signing_secret" => secret,
      "inbound_agent_id" => router_id,
      "bot_token" => "xoxb-foreign-task-card-test",
      "bot_user_id" => "Ubot",
      "workspace_id" => "T-worker",
      "oauth_completed_at" => now,
      "triage_provisioned_at" => now,
      "created_at" => now,
      "updated_at" => now
    }

    assert {:ok, ^connect} =
             SalixStore.CasRecord.create(
               Keys.ctl_im_connect(group_id, connect_id),
               connect
             )

    previous_diagnostic_sink = SystemsRuntime.get_env(:salix_im, :diagnostic_sink)
    parent = SystemsRuntime.Proc.self()

    SystemsRuntime.put_env(:salix_im, :diagnostic_sink, fn diagnostic ->
      SystemsRuntime.Proc.send(parent, {:foreign_task_card_diagnostic, diagnostic})
    end)

    on_exit(fn ->
      put_or_delete_env(:salix_im, :diagnostic_sink, previous_diagnostic_sink)
    end)

    response =
      post_slack_event!(
        secret,
        slack_envelope(app_id, "Ev-foreign-task-card", %{
          "type" => "message_metadata_posted",
          "app_id" => app_id,
          "channel_id" => "C-foreign-task-card",
          "message_ts" => "701.001",
          "metadata" => %{
            "event_type" => SalixIM.SlackTaskCard.metadata_event_type(),
            "event_payload" => %{
              "group_id" => group_id,
              "conversation_id" => foreign_conversation_id,
              "participant_id" => "ptp_foreign",
              "delivery_id" => "delivery_foreign",
              "operation_ref" => "operation_foreign",
              "connect_id" => "another-connect",
              "block_id" => "block_foreign",
              "render_version" => 3
            }
          }
        })
      )

    assert response.status == 200

    assert response.body == %{
             "ignored" => true,
             "ignored_reason" => "invalid_task_card_metadata_route"
           }

    settle_receive({:foreign_task_card_diagnostic, diagnostic})
    assert diagnostic.status == "ignored"
    assert diagnostic.severity == "warning"
    assert diagnostic.reason_class == "invalid_task_card_metadata_route"
    assert diagnostic.event_type == "slack.callback.ignored"

    assert SalixIM.Conversations.get_group_conversation_record(
             group_id,
             foreign_conversation_id
           ) == {:error, :not_found}
  end

  @tag :keep_worker_working
  test "router im_api.internal.task.create creates two task conversations for the same worker without sharing sessions",
       %{
         group_id: group_id,
         agent_id: router_id
       } do
    target =
      req(:post, "/v1/runtime/agents",
        json: %{
          group_id: group_id,
          name: "Codex worker",
          role: "worker"
        }
      ).body

    target_id = target["agent_id"]
    task_a_content = "task A marker #{SystemsRuntime.Proc.unique_integer([:positive])}"
    task_b_content = "task B marker #{SystemsRuntime.Proc.unique_integer([:positive])}"

    TwoTaskDelegationLLM.configure(%{
      target_agent_id: target_id,
      task_a_content: task_a_content,
      task_b_content: task_b_content
    })

    SystemsRuntime.put_env(:salix_agent, :llm, TwoTaskDelegationLLM)

    send_result =
      req(:post, "/v1/runtime/agent-groups/#{group_id}/router/messages",
        json: %{
          content: [%{type: "text", text: "create two tasks for the codex worker"}],
          client_request_id: "router-two-tasks"
        }
      )

    assert send_result.status == 201
    assert send_result.body["delivery_status"] == "queued"

    router_session_id = router_session_id(router_id, group_id)

    router_session =
      eventually(fn ->
        case SalixAgent.InternalSessionStore.read(router_id, router_session_id) do
          {:ok, session} ->
            if Enum.any?(
                 SalixAgent.InternalSession.get(session, :messages),
                 &(&1.role == "assistant" and &1.content == "delegated")
               ) do
              session
            end

          _ ->
            nil
        end
      end)

    assert {:ok, %{"status" => "completed"} = delegate_a} =
             SalixAgent.InternalSession.lookup_async_call(router_session, "delegate-a")

    assert get_in(delegate_a, ["result", "content"]) =~
             "\"conversation_kind\":\"agent_task\""

    assert get_in(delegate_a, ["result", "content"]) =~ "\"title\":\"Task A\""

    assert {:ok, %{"status" => "completed"} = delegate_b} =
             SalixAgent.InternalSession.lookup_async_call(router_session, "delegate-b")

    assert get_in(delegate_b, ["result", "content"]) =~
             "\"conversation_kind\":\"agent_task\""

    assert get_in(delegate_b, ["result", "content"]) =~ "\"title\":\"Task B\""

    {:ok, listed} = SalixIM.Conversations.list_group_conversations(group_id, limit: 100)

    task_conversations =
      listed["data"]
      |> Enum.filter(&(&1["kind"] == "agent_task"))
      |> Enum.sort_by(& &1["title"])

    assert length(task_conversations) == 2

    task_a = Enum.find(task_conversations, &(&1["title"] == "Task A"))
    task_b = Enum.find(task_conversations, &(&1["title"] == "Task B"))

    assert task_a["created_by_agent_id"] == router_id
    assert task_b["created_by_agent_id"] == router_id
    refute task_a["conversation_id"] == task_b["conversation_id"]

    worker_deliveries =
      Map.new([task_a, task_b], fn conversation ->
        participants = conversation_participants(group_id, conversation["conversation_id"])

        assert Enum.any?(
                 participants,
                 &(&1["agent_id"] == router_id and &1["role_label"] == "delegator" and
                     get_in(&1, ["payload", "session_id"]) ==
                       router_session_id(router_id, group_id) and
                     not Map.has_key?(&1, "session_id"))
               )

        worker_participant =
          Enum.find(
            participants,
            &(&1["agent_id"] == target_id and &1["role_label"] == "worker")
          )

        worker_session_id = get_in(worker_participant, ["payload", "session_id"])
        assert SalixStore.Ids.valid_session_id?(worker_session_id)
        refute Map.has_key?(worker_participant, "session_id")

        {conversation["conversation_id"],
         %{
           participant_id: worker_participant["participant_id"],
           session_id: worker_session_id
         }}
      end)

    task_a_id = task_a["conversation_id"]
    task_b_id = task_b["conversation_id"]
    task_a_delivery = Map.fetch!(worker_deliveries, task_a_id)
    task_b_delivery = Map.fetch!(worker_deliveries, task_b_id)
    task_a_session_id = task_a_delivery.session_id
    task_b_session_id = task_b_delivery.session_id
    refute task_a_session_id == task_b_session_id

    task_a_messages =
      req(:get, "/v1/runtime/agent-groups/#{group_id}/conversations/#{task_a_id}/messages").body

    task_b_messages =
      req(:get, "/v1/runtime/agent-groups/#{group_id}/conversations/#{task_b_id}/messages").body

    assert [
             %{
               "actor_type" => "agent",
               "agent_id" => ^router_id,
               "content" => task_a_content_body,
               "message_id" => _task_a_message_id
             }
           ] =
             task_a_messages

    assert content_text(task_a_content_body) == task_a_content

    assert [
             %{
               "actor_type" => "agent",
               "agent_id" => ^router_id,
               "content" => task_b_content_body,
               "message_id" => _task_b_message_id
             }
           ] =
             task_b_messages

    assert content_text(task_b_content_body) == task_b_content

    session_a =
      eventually(fn ->
        case SalixAgent.InternalSessionStore.read(target_id, task_a_session_id) do
          {:ok, session} ->
            if Enum.any?(
                 SalixAgent.InternalSession.get(session, :messages),
                 &(&1.role == "user" and &1.content == task_a_content)
               ) do
              session
            end

          _ ->
            nil
        end
      end)

    session_b =
      eventually(fn ->
        case SalixAgent.InternalSessionStore.read(target_id, task_b_session_id) do
          {:ok, session} ->
            if Enum.any?(
                 SalixAgent.InternalSession.get(session, :messages),
                 &(&1.role == "user" and &1.content == task_b_content)
               ) do
              session
            end

          _ ->
            nil
        end
      end)

    assert SalixAgent.InternalSession.session_id(session_a) == task_a_session_id
    assert SalixAgent.InternalSession.session_id(session_b) == task_b_session_id

    refute SalixAgent.InternalSession.session_id(session_a) ==
             SalixAgent.InternalSession.session_id(session_b)

    assert SalixAgent.InternalSession.session_id(router_session) not in [
             task_a_session_id,
             task_b_session_id
           ]
  end

  test "group routes own conversations", %{
    group_id: group_id,
    agent_id: agent_id
  } do
    created =
      req(
        :post,
        "/v1/runtime/agent-groups/#{group_id}/conversations",
        json: %{
          client_request_id: "group-route-create",
          title: "Via group route",
          participants: [
            %{
              actor_type: "user",
              user_id: "current",
              state: "active",
              notification_filter: %{messages: "all", statuses: "none"}
            },
            %{
              actor_type: "agent",
              agent_id: agent_id,
              state: "active",
              notification_filter: %{messages: "all", statuses: "none"}
            }
          ]
        }
      )

    assert created.status == 201
    conversation_id = created.body["conversation_id"]

    assert req(
             :get,
             "/v1/runtime/agent-groups/#{group_id}/conversations/#{conversation_id}"
           ).body["title"] == "Via group route"

    sent =
      req(:post, "/v1/runtime/agent-groups/#{group_id}/conversations/#{conversation_id}/messages",
        json: %{
          content: [%{type: "text", text: "hello group conversation"}],
          client_request_id: "group-cm-1"
        }
      )

    assert sent.status == 201
    assert sent.body["conversation_id"] == conversation_id
    assert sent.body["delivery_status"] == "queued"

    session_id = router_session_id(agent_id, group_id)

    session =
      eventually(fn ->
        case SalixAgent.InternalSessionStore.read(agent_id, session_id) do
          {:ok, session} ->
            if Enum.any?(
                 SalixAgent.InternalSession.get(session, :messages),
                 &(&1.role == "user" and &1.content == "hello group conversation")
               ) do
              session
            end

          _ ->
            nil
        end
      end)

    guidance =
      Enum.find(
        SalixAgent.InternalSession.get(session, :messages),
        &(&1.role == "summary" and &1.content =~ "conversation_kind: user_chat")
      )

    assert guidance.content =~ "from_actor_type: user"
    refute guidance.content =~ "im_api.internal.send_message"
    refute guidance.content =~ "end_turn"
  end

  defmodule SlowLLM do
    @moduledoc """
    Blocks a round until the test releases it (or 4 s pass), so a read path
    coupled to the agent runtime would stall.
    """
    @behaviour SalixAgent.LLM
    @key {__MODULE__, :release}

    def configure, do: SystemsRuntime.PersistentTerm.put(@key, false)

    def release do
      SystemsRuntime.PersistentTerm.put(@key, true)
    end

    def complete(_messages, _tools) do
      wait_release(200)
      SalixWeb.ConversationMessagingTest.terminal_llm_response("slow reply")
    end

    defp wait_release(0), do: :ok

    defp wait_release(polls) do
      unless SystemsRuntime.PersistentTerm.get(@key, true) do
        SystemsClock.sleep(20)
        wait_release(polls - 1)
      end
    end
  end

  defmodule StreamingInternalSendLLM do
    @moduledoc false
    @behaviour SalixAgent.LLM

    @owner_key {__MODULE__, :owner}
    @tool_call_id "streaming-internal-send"
    @draft_prefix "正在"
    @final_text "正在给你发送"

    def configure(owner, outcome \\ :success),
      do: SystemsRuntime.PersistentTerm.put(@owner_key, %{owner: owner, outcome: outcome})

    def clear, do: SystemsRuntime.PersistentTerm.erase(@owner_key)

    @impl true
    def complete(messages, tools), do: complete_stream(messages, tools, fn _ -> :ok end, [])

    @impl true
    def complete(messages, tools, opts),
      do: complete_stream(messages, tools, fn _ -> :ok end, opts)

    @impl true
    def complete_stream(messages, tools, on_delta),
      do: complete_stream(messages, tools, on_delta, [])

    @impl true
    def complete_stream(messages, _tools, _on_delta, opts) do
      if tool_completed?(messages) do
        SalixWeb.ConversationMessagingTest.terminal_llm_response("done")
      else
        %{owner: owner, outcome: outcome} = SystemsRuntime.PersistentTerm.get(@owner_key)
        conversation_id = source_field(messages, "conversation_id")

        rejected_param =
          if outcome == :rejected,
            do: ~s(,"delivery_filter":{"participant_ids":["ptp1_0000000000000000000"]}),
            else: ""

        encoded_args =
          ~s({"tool":"im_api.internal.send_message","params":{"connect_id":"internal","conversation_id":#{Jason.encode!(conversation_id)},"content":[{"type":"text","text":"#{@final_text}"}]#{rejected_param}}})

        {prefix, suffix} = split_after(encoded_args, @draft_prefix)
        on_tool_delta = option(opts, :on_tool_delta)

        owner_ref = SystemsRuntime.Proc.monitor(owner)

        SystemsRuntime.Proc.send(
          owner,
          {:streaming_internal_send_started, conversation_id, SystemsRuntime.Proc.self()}
        )

        SystemsRuntime.Proc.receive do
          :emit_send_message_prefix ->
            emit_fragments(on_tool_delta, prefix, true)
            SystemsRuntime.Proc.send(owner, :send_message_prefix_emitted)

          {:DOWN, ^owner_ref, :process, _, _} ->
            exit(:shutdown)
        end

        SystemsRuntime.Proc.receive do
          :emit_send_message_suffix ->
            emit_fragments(on_tool_delta, suffix, false)
            SystemsRuntime.Proc.send(owner, :send_message_suffix_emitted)

          {:DOWN, ^owner_ref, :process, _, _} ->
            exit(:shutdown)
        end

        SystemsRuntime.Proc.receive do
          :finish_send_message_stream ->
            SystemsRuntime.Proc.demonitor(owner_ref, [:flush])

            {:assistant, "",
             [
               %{
                 id: @tool_call_id,
                 name: "call",
                 args: Jason.decode!(encoded_args)
               }
             ]}

          {:DOWN, ^owner_ref, :process, _, _} ->
            exit(:shutdown)
        end
      end
    end

    defp emit_fragments(on_tool_delta, encoded, first?) when is_function(on_tool_delta, 1) do
      encoded
      |> String.graphemes()
      |> Enum.chunk_every(7)
      |> Enum.map(&Enum.join/1)
      |> Enum.with_index()
      |> Enum.each(fn {fragment, index} ->
        on_tool_delta.(%{
          index: 0,
          name: if(first? and index == 0, do: "call"),
          fragment: fragment
        })
      end)
    end

    defp emit_fragments(_on_tool_delta, _encoded, _first?), do: :ok

    defp split_after(encoded, marker) do
      {start, size} = :binary.match(encoded, marker)
      split_at = start + size
      :erlang.split_binary(encoded, split_at)
    end

    defp tool_completed?(messages) do
      Enum.any?(messages, fn message ->
        (Map.get(message, :role) || Map.get(message, "role")) == "tool" and
          (Map.get(message, :tool_call_id) || Map.get(message, "tool_call_id")) == @tool_call_id
      end)
    end

    # The source-context summary is not necessarily the last summary: other
    # summaries can follow it. Read the field from whichever summary carries it.
    defp source_field(messages, field) do
      pattern = ~r/(?:^|\n)- #{Regex.escape(field)}: ([^\n]+)/

      messages
      |> Enum.filter(&((Map.get(&1, :role) || Map.get(&1, "role")) == "summary"))
      |> Enum.reverse()
      |> Enum.find_value("", fn message ->
        content = to_string(Map.get(message, :content) || Map.get(message, "content") || "")

        case Regex.run(pattern, content) do
          [_, value] -> String.trim(value)
          _ -> nil
        end
      end)
    end

    defp option(opts, key) when is_list(opts), do: Keyword.get(opts, key)
    defp option(opts, key) when is_map(opts), do: Map.get(opts, key)
  end

  defmodule VisibleReplyNestedSendLLM do
    @moduledoc false
    @behaviour SalixAgent.LLM

    @owner_key {__MODULE__, :owner}
    @outer_tool_call_id "nested-source-send-js"
    @explicit_text "explicit nested reply"
    @runtime_final "runtime-only after nested send"

    def configure(owner), do: SystemsRuntime.PersistentTerm.put(@owner_key, owner)
    def clear, do: SystemsRuntime.PersistentTerm.erase(@owner_key)

    @impl true
    def complete(messages, tools), do: complete_stream(messages, tools, fn _ -> :ok end, [])

    @impl true
    def complete(messages, tools, opts),
      do: complete_stream(messages, tools, fn _ -> :ok end, opts)

    @impl true
    def complete_stream(messages, tools, on_delta),
      do: complete_stream(messages, tools, on_delta, [])

    @impl true
    def complete_stream(messages, _tools, on_delta, _opts) do
      if nested_send_completed?(messages) do
        on_delta.(@runtime_final)

        SystemsRuntime.Proc.send(
          SystemsRuntime.PersistentTerm.get(@owner_key),
          :nested_source_send_final_returned
        )

        SalixWeb.ConversationMessagingTest.terminal_llm_response(@runtime_final)
      else
        conversation_id = source_field(messages, "conversation_id")

        params = %{
          "connect_id" => "internal",
          "conversation_id" => conversation_id,
          "content" => [%{"type" => "text", "text" => @explicit_text}]
        }

        source =
          SalixAgent.SpinfoamFixture.script_call_program(
            Jason.encode!(%{"tool" => "im_api.internal.send_message", "args" => params})
          )

        {:assistant, "",
         [
           %{
             id: @outer_tool_call_id,
             name: "call",
             args: %{"tool" => "script.run", "params" => %{"source" => source}}
           }
         ]}
      end
    end

    defp nested_send_completed?(messages) do
      Enum.any?(messages, fn message ->
        (Map.get(message, :role) || Map.get(message, "role")) == "tool" and
          (Map.get(message, :tool_call_id) || Map.get(message, "tool_call_id")) ==
            @outer_tool_call_id
      end)
    end

    # The source-context summary is not necessarily the last summary: other
    # summaries can follow it. Read the field from whichever summary carries it.
    defp source_field(messages, field) do
      pattern = ~r/(?:^|\n)- #{Regex.escape(field)}: ([^\n]+)/

      messages
      |> Enum.filter(&((Map.get(&1, :role) || Map.get(&1, "role")) == "summary"))
      |> Enum.reverse()
      |> Enum.find_value("", fn message ->
        content = to_string(Map.get(message, :content) || Map.get(message, "content") || "")

        case Regex.run(pattern, content) do
          [_, value] -> String.trim(value)
          _ -> nil
        end
      end)
    end
  end

  defmodule RepairNestedFailureLLM do
    @moduledoc false
    @behaviour SalixAgent.LLM

    @state_key {__MODULE__, :state}
    @outer_tool_call_id "nested-source-send-js-failure"
    @repair_tool_call_id "nested-source-send-repair-action"
    @explicit_text "explicit nested reply before JavaScript failure"
    @repair_text "agent-chosen follow-up after JavaScript failure"
    @runtime_final "runtime-only after nested send failure"

    def configure(owner, conversation_id) do
      SystemsRuntime.PersistentTerm.put(@state_key, %{
        owner: owner,
        conversation_id: conversation_id,
        calls: :atomics.new(1, [])
      })
    end

    def clear, do: SystemsRuntime.PersistentTerm.erase(@state_key)

    @impl true
    def complete(messages, tools), do: complete_stream(messages, tools, fn _ -> :ok end, [])

    @impl true
    def complete(messages, tools, opts),
      do: complete_stream(messages, tools, fn _ -> :ok end, opts)

    @impl true
    def complete_stream(messages, tools, on_delta),
      do: complete_stream(messages, tools, on_delta, [])

    @impl true
    def complete_stream(_messages, _tools, on_delta, _opts) do
      %{owner: owner, conversation_id: conversation_id, calls: calls} =
        SystemsRuntime.PersistentTerm.get(@state_key)

      initial_params = %{
        "connect_id" => "internal",
        "conversation_id" => conversation_id,
        "content" => [%{"type" => "text", "text" => @explicit_text}]
      }

      case :atomics.add_get(calls, 1, 1) do
        1 ->
          # Send, then fail: the program returns non-zero after the nested send.
          source =
            SalixAgent.SpinfoamFixture.script_call_program(
              Jason.encode!(%{
                "tool" => "im_api.internal.send_message",
                "args" => initial_params
              }),
              exit_code: 1
            )

          {:assistant, "",
           [
             %{
               id: @outer_tool_call_id,
               name: "call",
               args: %{"tool" => "script.run", "params" => %{"source" => source}}
             }
           ]}

        2 ->
          repair_params =
            put_in(initial_params, ["content"], [
              %{"type" => "text", "text" => @repair_text}
            ])

          {:assistant, "",
           [
             %{
               id: @repair_tool_call_id,
               name: "call",
               args: %{"tool" => "im_api.internal.send_message", "params" => repair_params}
             }
           ]}

        _ ->
          on_delta.(@runtime_final)
          SystemsRuntime.Proc.send(owner, :nested_source_send_failure_final_returned)
          SalixWeb.ConversationMessagingTest.terminal_llm_response(@runtime_final)
      end
    end
  end

  test "message reads are served from durable conversation state", %{
    group_id: group_id
  } do
    SlowLLM.configure()
    SystemsRuntime.put_env(:salix_agent, :llm, SlowLLM)

    on_exit(fn ->
      SlowLLM.release()
      SystemsRuntime.put_env(:salix_agent, :llm, SalixAgent.LLM.Mock)
    end)

    conversation =
      req(:get, "/v1/runtime/agent-groups/#{group_id}/router/conversation").body

    conversation_id = conversation["conversation_id"]
    path = "/v1/runtime/agent-groups/#{group_id}/conversations/#{conversation_id}/messages"

    sent =
      req(:post, "/v1/runtime/agent-groups/#{group_id}/router/messages",
        json: %{
          content: [%{type: "text", text: "take your time"}],
          client_request_id: "slow-1"
        }
      ).body

    assert sent["delivery_status"] == "queued"
    assert SalixStore.Ids.valid_message_id?(sent["message_id"])

    {micros, response} = :timer.tc(fn -> req(:get, path <> "?limit=500") end)

    assert response.status == 200
    assert Enum.any?(response.body, &(&1["message_id"] == sent["message_id"]))
    # Conversation reads are backed by durable conversation state. They must not
    # depend on whether the agent runtime has processed participant delivery.
    assert micros < 3_000_000
  end

  test "conversation events stream carries a canonical user message append", %{
    group_id: group_id,
    agent_id: agent_id
  } do
    SlowLLM.configure()
    SystemsRuntime.put_env(:salix_agent, :llm, SlowLLM)

    on_exit(fn ->
      SlowLLM.release()
      SystemsRuntime.put_env(:salix_agent, :llm, SalixAgent.LLM.Mock)
    end)

    conversation = create_conversation_with_agent(group_id, agent_id, title: "Live user")
    conversation_id = conversation["conversation_id"]

    client = open_stream("/v1/runtime/agent-groups/#{group_id}/conversations/events")
    on_exit(fn -> SystemsRuntime.Proc.exit(client, :kill) end)

    settle_receive({:sse_headers, headers})
    assert headers =~ "HTTP/1.1 200"

    sent =
      req(
        :post,
        "/v1/runtime/agent-groups/#{group_id}/conversations/#{conversation_id}/messages",
        json: %{
          content: [%{type: "text", text: "show immediately"}],
          client_request_id: "sse-user-1"
        }
      ).body

    assert sent["delivery_status"] == "queued"
    message_id = sent["message_id"]
    assert Ids.valid_message_id?(message_id)

    settle_receive(
      {:sse_frame,
       %{
         "event" => "message_created",
         "data" => %{
           "conversation_id" => ^conversation_id,
           "message_id" => ^message_id,
           "actor_type" => "user"
         }
       }}
    )
  end

  test "an explicit internal send streams through the exact participant before Message append", %{
    group_id: group_id,
    agent_id: agent_id
  } do
    previous_llm = SystemsRuntime.get_env(:salix_agent, :llm)
    SystemsRuntime.put_env(:salix_agent, :llm, StreamingInternalSendLLM)
    StreamingInternalSendLLM.configure(SystemsRuntime.Proc.self())

    on_exit(fn ->
      SalixAgent.TestSupport.stop_all_agents()
      StreamingInternalSendLLM.clear()
      SystemsRuntime.put_env(:salix_agent, :llm, previous_llm)
    end)

    conversation =
      create_conversation_with_agent(group_id, agent_id, title: "Streaming internal send")

    conversation_id = conversation["conversation_id"]
    participants = conversation_participants(group_id, conversation_id)
    user_participant = Enum.find(participants, &(&1["actor_type"] == "user"))
    agent_participant = Enum.find(participants, &(&1["agent_id"] == agent_id))
    participant_id = agent_participant["participant_id"]

    sent =
      req(
        :post,
        "/v1/runtime/agent-groups/#{group_id}/conversations/#{conversation_id}/messages",
        json: %{
          participant_id: user_participant["participant_id"],
          actor_type: "user",
          user_id: "current",
          content: [%{type: "text", text: "流式回复给我"}],
          client_request_id: "streaming-internal-send-1"
        }
      )

    assert sent.status == 201
    settle_receive({:streaming_internal_send_started, ^conversation_id, llm_pid})

    assert {:ok, %{"owner_pid" => _owner, "status" => initial_status}} =
             ConversationServer.subscribe_group_conversation_participant(
               group_id,
               conversation_id,
               participant_id,
               SystemsRuntime.Proc.self()
             )

    assert initial_status["conversation_id"] == conversation_id
    assert initial_status["participant_id"] == participant_id

    SystemsRuntime.Proc.send(llm_pid, :emit_send_message_prefix)
    settle_receive(:send_message_prefix_emitted)

    prefix_status =
      eventually(fn ->
        case ConversationServer.get_group_conversation_participant_status(
               group_id,
               conversation_id,
               participant_id
             ) do
          {:ok, %{"draft" => %{"text" => "正在"}} = status} -> status
          _ -> nil
        end
      end)

    assert prefix_status["draft"]["status"] == "streaming"

    # While the reply streams, the person still waits in the ledger.
    {:ok, streaming} =
      SalixAgent.InternalSessionStore.read(
        agent_id,
        get_in(agent_participant, ["payload", "session_id"])
      )

    assert [_entry] = SalixAgent.ProviderReplyObligation.pending(streaming)

    messages_before_send =
      req(
        :get,
        "/v1/runtime/agent-groups/#{group_id}/conversations/#{conversation_id}/messages"
      ).body

    assert Enum.map(messages_before_send, &content_text(&1["content"])) == ["流式回复给我"]

    SystemsRuntime.Proc.send(llm_pid, :emit_send_message_suffix)
    settle_receive(:send_message_suffix_emitted)

    assert eventually(fn ->
             case ConversationServer.get_group_conversation_participant_status(
                    group_id,
                    conversation_id,
                    participant_id
                  ) do
               {:ok, %{"draft" => %{"text" => "正在给你发送"}}} -> true
               _ -> false
             end
           end)

    SystemsRuntime.Proc.send(llm_pid, :finish_send_message_stream)

    messages_after_send =
      eventually(fn ->
        messages =
          req(
            :get,
            "/v1/runtime/agent-groups/#{group_id}/conversations/#{conversation_id}/messages"
          ).body

        if Enum.map(messages, &content_text(&1["content"])) == [
             "流式回复给我",
             "正在给你发送"
           ],
           do: messages
      end)

    assert Enum.map(messages_after_send, & &1["actor_type"]) == ["user", "agent"]

    assert eventually(fn ->
             case ConversationServer.get_group_conversation_participant_status(
                    group_id,
                    conversation_id,
                    participant_id
                  ) do
               {:ok, status} -> is_nil(status["draft"])
               _ -> false
             end
           end)

    # The draft was only a preview: the message committed through
    # `im_api.internal.send_message`, whose egress fact closed the person's
    # ledger entry, so no runtime notice follows.
    session_id = get_in(agent_participant, ["payload", "session_id"])

    assert eventually(fn ->
             with {:ok, session} <- SalixAgent.InternalSessionStore.read(agent_id, session_id) do
               SalixAgent.ProviderReplyObligation.pending(session) == [] and
                 not Enum.any?(
                   SalixAgent.InternalSession.get(session, :events),
                   &(&1["kind"] == "runtime_failure_reply_settled")
                 )
             else
               _ -> false
             end
           end)
  end

  test "a Comma reply narrowed by its delivery filter answers only the people it reached", %{
    group_id: group_id,
    agent_id: agent_id
  } do
    previous_llm = SystemsRuntime.get_env(:salix_agent, :llm)
    SystemsRuntime.put_env(:salix_agent, :llm, StreamingInternalSendLLM)
    StreamingInternalSendLLM.configure(SystemsRuntime.Proc.self())

    on_exit(fn ->
      SalixAgent.TestSupport.stop_all_agents()
      StreamingInternalSendLLM.clear()
      SystemsRuntime.put_env(:salix_agent, :llm, previous_llm)
    end)

    conversation = create_conversation_with_agent(group_id, agent_id, title: "Filtered reply")
    conversation_id = conversation["conversation_id"]
    participants = conversation_participants(group_id, conversation_id)
    alice = Enum.find(participants, &(&1["actor_type"] == "user"))["participant_id"]
    agent = Enum.find(participants, &(&1["agent_id"] == agent_id))
    session_id = get_in(agent, ["payload", "session_id"])

    assert req(
             :post,
             "/v1/runtime/agent-groups/#{group_id}/conversations/#{conversation_id}/messages",
             json: %{
               participant_id: alice,
               actor_type: "user",
               user_id: "current",
               content: [%{type: "text", text: "答复我"}],
               client_request_id: "filtered-reply-1"
             }
           ).status == 201

    # The round holds while the test decides what the reply reached.
    settle_receive({:streaming_internal_send_started, ^conversation_id, _llm_pid})

    {:ok, session} =
      eventually(fn ->
        case SalixAgent.InternalSessionStore.read(agent_id, session_id) do
          {:ok, _} = ok -> ok
          _ -> nil
        end
      end)

    # The real delivery seals who wrote the input apart from the receiving Agent.
    [input] =
      for %{role: "user"} = message <- SalixAgent.InternalSession.get(session, :messages),
          do: message

    origin = input.trusted_origin
    assert origin["source_participant_id"] == alice
    assert origin["participant_id"] != alice

    send_to = fn ids ->
      SalixAgent.InternalSession.provider_egress_event(
        session_id,
        "im_api.internal.send_message",
        %{"connect_id" => "internal", "conversation_id" => conversation_id},
        %{"delivered_to" => %{"participant_ids" => ids}},
        "reply"
      )
    end

    waiting = fn session, events ->
      session
      |> SalixAgent.InternalSession.apply_events(events)
      |> SalixAgent.ProviderReplyObligation.pending()
      |> Enum.map(& &1["source_message_ids"])
    end

    assert [[source]] = waiting.(session, [])

    for {ids, expected} <- [
          {[alice], []},
          {[agent["participant_id"]], [[source]]},
          {["ptp1_someone_else"], [[source]]},
          {[], [[source]]}
        ] do
      assert waiting.(session, [send_to.(ids)]) == expected, inspect(ids)
    end

    # Bob writes in the same conversation (his input as the delivery seals it,
    # with his own sender): a reply sent to Alice alone leaves Bob waiting.
    bob =
      origin
      |> Map.merge(%{
        "source_participant_id" => "ptp1_bob",
        "source_message_id" => "bob-request",
        "message_id" => "msg1_bob"
      })

    with_bob =
      SalixAgent.InternalSession.apply_events(session, [
        %{
          "type" => "delivery",
          "from_queue" => true,
          "message_id" => SalixAgent.InternalSession.get(session, :next_message_id),
          "role" => "user",
          "source_message_id" => "bob-request",
          "content" => "and me",
          "trusted_origin" => bob
        }
      ])

    assert waiting.(with_bob, []) == [[source, "bob-request"]]
    assert waiting.(with_bob, [send_to.([alice])]) == [["bob-request"]]
    assert waiting.(with_bob, [send_to.(["ptp1_bob"])]) == [[source]]
  end

  test "a rejected streamed internal send clears participant draft without appending a Message",
       %{
         group_id: group_id,
         agent_id: agent_id
       } do
    previous_llm = SystemsRuntime.get_env(:salix_agent, :llm)
    SystemsRuntime.put_env(:salix_agent, :llm, StreamingInternalSendLLM)
    StreamingInternalSendLLM.configure(SystemsRuntime.Proc.self(), :rejected)

    on_exit(fn ->
      SalixAgent.TestSupport.stop_all_agents()
      StreamingInternalSendLLM.clear()
      SystemsRuntime.put_env(:salix_agent, :llm, previous_llm)
    end)

    conversation =
      create_conversation_with_agent(group_id, agent_id, title: "Rejected streaming send")

    conversation_id = conversation["conversation_id"]
    participants = conversation_participants(group_id, conversation_id)
    user_participant = Enum.find(participants, &(&1["actor_type"] == "user"))
    agent_participant = Enum.find(participants, &(&1["agent_id"] == agent_id))
    participant_id = agent_participant["participant_id"]
    session_id = get_in(agent_participant, ["payload", "session_id"])

    assert %{status: 201} =
             req(
               :post,
               "/v1/runtime/agent-groups/#{group_id}/conversations/#{conversation_id}/messages",
               json: %{
                 participant_id: user_participant["participant_id"],
                 actor_type: "user",
                 user_id: "current",
                 content: [%{type: "text", text: "这条不要发出去"}],
                 client_request_id: "rejected-streaming-internal-send-1"
               }
             )

    settle_receive({:streaming_internal_send_started, ^conversation_id, llm_pid})

    assert {:ok, %{"status" => _initial_status}} =
             ConversationServer.subscribe_group_conversation_participant(
               group_id,
               conversation_id,
               participant_id,
               SystemsRuntime.Proc.self()
             )

    SystemsRuntime.Proc.send(llm_pid, :emit_send_message_prefix)
    settle_receive(:send_message_prefix_emitted)
    SystemsRuntime.Proc.send(llm_pid, :emit_send_message_suffix)
    settle_receive(:send_message_suffix_emitted)

    assert eventually(fn ->
             case ConversationServer.get_group_conversation_participant_status(
                    group_id,
                    conversation_id,
                    participant_id
                  ) do
               {:ok, %{"draft" => %{"text" => "正在给你发送"}}} -> true
               _ -> false
             end
           end)

    SystemsRuntime.Proc.send(llm_pid, :finish_send_message_stream)

    failed_call =
      eventually(fn ->
        with {:ok, session} <- SalixAgent.InternalSessionStore.read(agent_id, session_id),
             {:ok, %{"status" => "failed"} = call} <-
               SalixAgent.InternalSession.lookup_async_call(
                 session,
                 "streaming-internal-send"
               ) do
          call
        else
          _ -> nil
        end
      end)

    assert failed_call["tool_name"] == "im_api.internal.send_message"

    assert eventually(fn ->
             case ConversationServer.get_group_conversation_participant_status(
                    group_id,
                    conversation_id,
                    participant_id
                  ) do
               {:ok, status} -> is_nil(status["draft"])
               _ -> false
             end
           end)

    messages =
      req(
        :get,
        "/v1/runtime/agent-groups/#{group_id}/conversations/#{conversation_id}/messages"
      ).body

    # The rejected send appends nothing. The person got no reply, so the
    # stopped activation sends them its one runtime notice.
    assert [question, notice] = Enum.map(messages, &content_text(&1["content"]))
    assert question == "这条不要发出去"
    assert notice =~ "I couldn't complete this request"
  end

  @tag :spinfoam
  @tag skip:
         if(SalixAgent.SpinfoamFixture.available?(),
           do: false,
           else: "spinfoam binary unavailable"
         )
  test "a successful internal send nested in a script owns the source reply", %{
    group_id: group_id,
    agent_id: agent_id
  } do
    previous_llm = SystemsRuntime.get_env(:salix_agent, :llm)
    SystemsRuntime.put_env(:salix_agent, :llm, VisibleReplyNestedSendLLM)
    VisibleReplyNestedSendLLM.configure(SystemsRuntime.Proc.self())

    on_exit(fn ->
      VisibleReplyNestedSendLLM.clear()
      SystemsRuntime.put_env(:salix_agent, :llm, previous_llm)
    end)

    conversation = create_conversation_with_agent(group_id, agent_id, title: "Nested source send")
    conversation_id = conversation["conversation_id"]

    participants = conversation_participants(group_id, conversation_id)
    user_participant = Enum.find(participants, &(&1["actor_type"] == "user"))
    agent_participant = Enum.find(participants, &(&1["agent_id"] == agent_id))
    session_id = get_in(agent_participant, ["payload", "session_id"])

    sent =
      req(
        :post,
        "/v1/runtime/agent-groups/#{group_id}/conversations/#{conversation_id}/messages",
        json: %{
          participant_id: user_participant["participant_id"],
          actor_type: "user",
          user_id: "current",
          content: [%{type: "text", text: "send from a nested script"}],
          client_request_id: "visible-reply-nested-send-1"
        }
      )

    assert sent.status == 201

    assert {:ok, source_identity} =
             SalixIM.ConversationSourceIdentity.encode(
               conversation_id,
               sent.body["message_id"],
               agent_participant["participant_id"]
             )

    settle_receive(:nested_source_send_final_returned)

    session =
      eventually(fn ->
        with {:ok, session} <- SalixAgent.InternalSessionStore.read(agent_id, session_id),
             :idle <- SalixAgent.InternalSession.status(session) do
          session
        else
          _ -> nil
        end
      end)

    assert Enum.any?(SalixAgent.InternalSession.get(session, :events), fn event ->
             event["kind"] == "visible_reply_egress" and
               event["source"] == "script_host" and
               event["method"] == "im_api.internal.send_message" and
               get_in(event, ["event", "agent_group_id"]) == group_id and
               get_in(event, ["event", "conversation_id"]) == conversation_id and
               get_in(event, ["event", "source_message_ids"]) == [source_identity]
           end)

    assert Enum.any?(SalixAgent.InternalSession.get(session, :messages), fn message ->
             message.role == "assistant" and
               message.content == "runtime-only after nested send" and
               message.tool_calls == []
           end)

    messages =
      req(
        :get,
        "/v1/runtime/agent-groups/#{group_id}/conversations/#{conversation_id}/messages"
      ).body

    assert Enum.map(messages, &content_text(&1["content"])) == [
             "send from a nested script",
             "explicit nested reply"
           ]

    assert Enum.map(messages, & &1["actor_type"]) == ["user", "agent"]
  end

  @tag :spinfoam
  @tag skip:
         if(SalixAgent.SpinfoamFixture.available?(),
           do: false,
           else: "spinfoam binary unavailable"
         )
  test "repair after a nested script failure executes the agent's follow-up send", %{
    group_id: group_id,
    agent_id: agent_id
  } do
    previous_llm = SystemsRuntime.get_env(:salix_agent, :llm)
    SystemsRuntime.put_env(:salix_agent, :llm, RepairNestedFailureLLM)

    conversation =
      create_conversation_with_agent(group_id, agent_id, title: "Nested source send failure")

    conversation_id = conversation["conversation_id"]
    RepairNestedFailureLLM.configure(SystemsRuntime.Proc.self(), conversation_id)

    on_exit(fn ->
      RepairNestedFailureLLM.clear()
      SystemsRuntime.put_env(:salix_agent, :llm, previous_llm)
    end)

    participants = conversation_participants(group_id, conversation_id)
    user_participant = Enum.find(participants, &(&1["actor_type"] == "user"))
    agent_participant = Enum.find(participants, &(&1["agent_id"] == agent_id))
    session_id = get_in(agent_participant, ["payload", "session_id"])

    sent =
      req(
        :post,
        "/v1/runtime/agent-groups/#{group_id}/conversations/#{conversation_id}/messages",
        json: %{
          participant_id: user_participant["participant_id"],
          actor_type: "user",
          user_id: "current",
          content: [%{type: "text", text: "send, then fail in the script"}],
          client_request_id: "visible-reply-nested-send-failure-1"
        }
      )

    assert sent.status == 201

    assert {:ok, source_identity} =
             SalixIM.ConversationSourceIdentity.encode(
               conversation_id,
               sent.body["message_id"],
               agent_participant["participant_id"]
             )

    settle_receive(:nested_source_send_failure_final_returned)

    session =
      eventually(fn ->
        case SalixAgent.InternalSessionStore.read(agent_id, session_id) do
          {:ok, session} ->
            if SalixAgent.InternalSession.status(session) == :idle and
                 SalixAgent.InternalSession.get(session, :visible_reply_repair) == nil and
                 not SalixAgent.InternalSession.pending_visible_reply?(session) and
                 SalixAgent.InternalSession.work_reasons(session) == [],
               do: session

          _ ->
            nil
        end
      end)

    assert Enum.any?(SalixAgent.InternalSession.get(session, :events), fn event ->
             event["kind"] == "visible_reply_egress" and
               event["source"] == "script_host" and
               event["method"] == "im_api.internal.send_message" and
               get_in(event, ["event", "agent_group_id"]) == group_id and
               get_in(event, ["event", "conversation_id"]) == conversation_id and
               get_in(event, ["event", "source_message_ids"]) == [source_identity]
           end)

    assert {:ok, %{"status" => "failed"} = js_failure} =
             SalixAgent.InternalSession.lookup_async_call(
               session,
               "nested-source-send-js-failure"
             )

    assert js_failure["error_class"] == "tool_error"
    assert js_failure["diagnostic_visibility"] == "model_only"
    assert get_in(js_failure, ["result", "content"]) =~ "script exited with code 1"

    assert Enum.any?(SalixAgent.InternalSession.get(session, :messages), fn message ->
             message.role == "assistant" and
               message.content == "runtime-only after nested send failure" and
               message.tool_calls == []
           end)

    messages =
      req(
        :get,
        "/v1/runtime/agent-groups/#{group_id}/conversations/#{conversation_id}/messages"
      ).body

    assert Enum.map(messages, &content_text(&1["content"])) == [
             "send, then fail in the script",
             "explicit nested reply before JavaScript failure",
             "agent-chosen follow-up after JavaScript failure"
           ]

    assert Enum.map(messages, & &1["actor_type"]) == ["user", "agent", "agent"]
  end

  test "message validation matches willow's contract", %{group_id: group_id} do
    conversation =
      req(:post, "/v1/runtime/agent-groups/#{group_id}/conversations",
        json: %{
          name: "Val",
          participants: [
            %{
              actor_type: "user",
              user_id: "current",
              state: "active",
              notification_filter: %{messages: "all", statuses: "none"}
            }
          ]
        }
      ).body

    path =
      "/v1/runtime/agent-groups/#{group_id}/conversations/#{conversation["conversation_id"]}/messages"

    assert %{status: 400, body: %{"error" => "content is required"}} =
             req(:post, path, json: %{content: [], source_message_id: "test-msg-10"})

    assert %{status: 400, body: %{"error" => "invalid IM message kind"}} =
             req(:post, path, json: %{kind: "bogus", content: [%{type: "text", text: "x"}]})

    assert %{
             status: 400,
             body: %{"error" => "content must include at least one non-image_url content block"}
           } =
             req(:post, path,
               json: %{content: [%{type: "image_url", image_url: %{url: "http://x"}}]}
             )

    assert %{status: 400, body: %{"error" => "invalid IM message metadata"}} =
             req(:post, path, json: %{content: [%{type: "text", text: "x"}], metadata: "nope"})

    # app_event: no content required, recorded without participant delivery.
    assert %{status: 201, body: %{"delivery_status" => "recorded"}} =
             req(:post, path, json: %{kind: "app_event"})

    assert %{status: 400, body: %{"error" => "limit must be <= 1000"}} =
             req(:get, path <> "?limit=2000")
  end

  test "activity surface dismissal stamps the conversation", %{group_id: group_id} do
    conversation =
      req(:post, "/v1/runtime/agent-groups/#{group_id}/conversations", json: %{title: "Dismiss"}).body

    conversation_id = conversation["conversation_id"]

    dismissal =
      req(
        :post,
        "/v1/runtime/agent-groups/#{group_id}/conversations/#{conversation_id}/activity-surface-dismissal"
      )

    assert dismissal.status == 200
    assert dismissal.body["conversation_id"] == conversation_id
    assert is_integer(dismissal.body["activity_surface_dismissed_at"])

    assert req(
             :get,
             "/v1/runtime/agent-groups/#{group_id}/conversations/#{conversation_id}"
           ).body[
             "activity_surface_dismissed_at"
           ] == dismissal.body["activity_surface_dismissed_at"]
  end

  test "conversation events stream emits explicitly appended user and agent messages", %{
    group_id: group_id,
    agent_id: agent_id
  } do
    conversation =
      req(:get, "/v1/runtime/agent-groups/#{group_id}/router/conversation").body

    conversation_id = conversation["conversation_id"]

    client = open_stream("/v1/runtime/agent-groups/#{group_id}/conversations/events")
    on_exit(fn -> SystemsRuntime.Proc.exit(client, :kill) end)

    settle_receive({:sse_headers, headers})
    assert headers =~ "HTTP/1.1 200"
    assert String.downcase(headers) =~ "content-type: text/event-stream"

    sent =
      req(:post, "/v1/runtime/agent-groups/#{group_id}/router/messages",
        json: %{content: [%{type: "text", text: "stream me"}], client_request_id: "sse-1"}
      ).body

    assert sent["delivery_status"] == "queued"
    message_id = sent["message_id"]
    assert Ids.valid_message_id?(message_id)

    settle_receive(
      {:sse_frame,
       %{
         "event" => "message_created",
         "data" => %{
           "conversation_id" => ^conversation_id,
           "message_id" => ^message_id,
           "actor_type" => "user"
         }
       }}
    )

    assert {:ok, %{"message_id" => agent_message_id}} =
             ConversationServer.append_group_conversation_agent_message(
               group_id,
               conversation_id,
               agent_id,
               %{
                 "content" => "explicit SSE reply",
                 "client_request_id" => "explicit-sse-reply-1"
               }
             )

    settle_receive(
      {:sse_frame,
       %{
         "event" => "message_created",
         "data" => %{
           "conversation_id" => ^conversation_id,
           "message_id" => ^agent_message_id,
           "actor_type" => "agent",
           "content" => [%{"type" => "text", "text" => "explicit SSE reply"}]
         }
       }}
    )
  end

  # ---- minimal raw SSE client (chunked HTTP; pattern from sse_live_test) ----

  defp open_stream(path) do
    parent = SystemsRuntime.Proc.self()
    # Capture the key in the test process — the spawned reader has its own
    # (empty) process dictionary, so tenant_key() must be resolved out here.
    token = tenant_key()

    SystemsRuntime.Proc.spawn(fn ->
      port = SalixWeb.Application.http_port()
      {:ok, sock} = :gen_tcp.connect(@host, port, [:binary, active: false, packet: :raw], 2_000)

      request =
        "GET #{path} HTTP/1.1\r\n" <>
          "host: 127.0.0.1:#{port}\r\n" <>
          "authorization: Bearer #{token}\r\n" <>
          "accept: text/event-stream\r\n" <>
          "\r\n"

      :ok = :gen_tcp.send(sock, request)
      recv_loop(sock, parent, %{phase: :headers, buf: "", sse: ""})
      :gen_tcp.close(sock)
    end)
  end

  defp recv_loop(sock, parent, st) do
    case :gen_tcp.recv(sock, 0, 15_000) do
      {:ok, bytes} ->
        case ingest(parent, %{st | buf: st.buf <> bytes}) do
          {:cont, st} -> recv_loop(sock, parent, st)
          :done -> SystemsRuntime.Proc.send(parent, {:sse_closed, :final_chunk})
        end

      {:error, reason} ->
        SystemsRuntime.Proc.send(parent, {:sse_closed, reason})
    end
  end

  defp ingest(parent, %{phase: :headers, buf: buf} = st) do
    case :binary.split(buf, "\r\n\r\n") do
      [head, rest] ->
        SystemsRuntime.Proc.send(parent, {:sse_headers, head})
        ingest(parent, %{st | phase: :body, buf: rest})

      [_incomplete] ->
        {:cont, st}
    end
  end

  defp ingest(parent, %{phase: :body, buf: buf, sse: sse} = st) do
    case SSEChunks.dechunk(buf, "") do
      {:more, data, rest} ->
        {:cont, emit_frames(parent, %{st | buf: rest, sse: sse <> data})}

      {:done, data, _} ->
        _ = emit_frames(parent, %{st | sse: sse <> data})
        :done
    end
  end

  defp emit_frames(parent, %{sse: sse} = st) do
    parts = String.split(sse, "\n\n")
    {complete, [remainder]} = Enum.split(parts, length(parts) - 1)

    for frame <- complete, frame != "" do
      parsed =
        frame
        |> String.split("\n", trim: true)
        |> Enum.reduce(%{}, fn line, acc ->
          case line do
            "event: " <> event -> Map.put(acc, "event", event)
            "data: " <> data -> Map.put(acc, "data", Jason.decode!(data))
            _ -> acc
          end
        end)

      if Map.has_key?(parsed, "event"), do: SystemsRuntime.Proc.send(parent, {:sse_frame, parsed})
    end

    %{st | sse: remainder}
  end

  # Settles until the condition holds; it fails on clock time if it never does.
  defp eventually(fun, _retries \\ nil), do: settle_until(fun)

  defp eventually_admission(group, conversation, message, participant) do
    {:ok, messages} = SalixIM.Conversations.list_group_conversation_messages(group, conversation)
    seq = Enum.find(messages, &(&1["message_id"] == message))["seq"]

    eventually(fn ->
      with {:ok, sources, _} <-
             SalixAgent.ConversationConsumer.progress(
               participant["agent_id"],
               participant["payload"]["session_id"]
             ),
           %{"seq" => admitted} = source <- sources[participant["participant_id"]],
           true <- admitted >= seq,
           do: source,
           else: (_ -> nil)
    end)
  end

  defp eventually_delivery(group_id, conversation_id, message_id, participant_id) do
    scope = SalixIM.ConversationParticipantPGStore.new(group_id, conversation_id, participant_id)
    delivery_id = Enum.join([group_id, conversation_id, message_id, participant_id], ":")

    eventually(fn ->
      case SalixIM.ConversationParticipantPGStore.read_delivery(scope, delivery_id) do
        {:ok, record, _revision} -> record
        _ -> nil
      end
    end)
  end

  defp content_text(content) when is_binary(content), do: content

  defp content_text(content) when is_list(content) do
    content
    |> Enum.filter(&(is_map(&1) and &1["type"] == "text"))
    |> Enum.map_join("\n", &to_string(&1["text"] || ""))
  end

  defp content_text(_content), do: ""

  defp slack_envelope(app_id, event_id, event) do
    %{
      "type" => "event_callback",
      "api_app_id" => app_id,
      "team_id" => "T-worker",
      "event_id" => event_id,
      "event" => event
    }
  end

  defp deliver_slack_event!(secret, envelope) do
    response = post_slack_event!(secret, envelope)

    assert response.status == 200
    assert response.body == %{"ok" => true}
  end

  defp post_slack_event!(secret, envelope) do
    raw = Jason.encode!(envelope)

    SalixWeb.TestSupport.EndpointClient.request!(:post, "/v1/im/slack/events",
      body: raw,
      headers: [{"content-type", "application/json"} | sign_slack_body(raw, secret)]
    )
  end

  defp sign_slack_body(body, secret, timestamp \\ SystemsClock.system_time(:second)) do
    mac =
      :crypto.mac(:hmac, :sha256, secret, "v0:#{timestamp}:#{body}")
      |> Base.encode16(case: :lower)

    [
      {"x-slack-request-timestamp", Integer.to_string(timestamp)},
      {"x-slack-signature", "v0=" <> mac}
    ]
  end

  defp call_internal_provider(agent_id, group_id, api, params, tool_call_id) do
    Salix.Bindings.AgentIMProvider.call_api(agent_id, "internal", api, %{
      "connect_id" => "internal",
      "tool_call_id" => tool_call_id,
      "params" => params,
      "tool_context" => %{
        "runtime_kind" => "internal",
        "session_id" => router_session_id(agent_id, group_id)
      }
    })
  end

  defp put_or_delete_env(app, key, nil), do: SystemsRuntime.delete_env(app, key)
  defp put_or_delete_env(app, key, value), do: SystemsRuntime.put_env(app, key, value)
end
