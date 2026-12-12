defmodule SalixIM.ControlCommandTest do
  require SystemsRuntime.Proc

  @moduledoc """
  Inbound `<salix-command>` blocks: parsed at the provider funnel, executed
  against the group's Router agent, answered in the originating chat, and never
  staged for the agent loop.
  """
  use SystemsClock.Case, async: false

  use SalixAgent.TestSupport.Settle
  alias SalixIM.ControlCommand
  alias SalixIM.TestSupport.BanditServer
  alias SalixStore.Keys

  defmodule MockSlack do
    @moduledoc "Minimal recording mock of the Slack Web API."
    use Agent
    import Plug.Conn

    def start_link(_ \\ []), do: Agent.start_link(fn -> [] end, name: __MODULE__)

    def requests(method) do
      Agent.get(__MODULE__, & &1) |> Enum.reverse() |> Enum.filter(&(&1.method == method))
    end

    def last_request(method), do: method |> requests() |> List.last()

    def init(opts), do: opts

    def call(conn, _opts) do
      {:ok, raw, conn} = read_body(conn)

      case conn.path_info do
        ["api", method] ->
          req = %{method: method, params: URI.decode_query(raw)}
          Agent.update(__MODULE__, &[req | &1])

          # A slash command or audience gate reads channel/members/users first.
          params = Map.merge(URI.decode_query(conn.query_string), req.params)

          body =
            case method do
              "conversations.info" ->
                %{
                  "ok" => true,
                  "channel" => %{
                    "id" => params["channel"] || "C1",
                    "is_channel" => true,
                    "is_member" => true,
                    "is_ext_shared" => false
                  }
                }

              "conversations.members" ->
                %{
                  "ok" => true,
                  "members" => ["U1", "U-human", "Ubot"],
                  "response_metadata" => %{"next_cursor" => ""}
                }

              "users.info" ->
                %{
                  "ok" => true,
                  "user" => %{
                    "id" => params["user"] || "U-human",
                    "team_id" => "T1",
                    "is_restricted" => false,
                    "is_ultra_restricted" => false,
                    "is_stranger" => false
                  }
                }

              _ ->
                %{"ok" => true, "channel" => "C1", "ts" => "1.1"}
            end

          conn
          |> put_resp_content_type("application/json")
          |> send_resp(200, Jason.encode!(body))

        _ ->
          send_resp(conn, 404, "")
      end
    end
  end

  defmodule FakeTenantAppStore do
    @moduledoc false
    use Agent

    def start_link(_ \\ []), do: Agent.start_link(fn -> %{} end, name: __MODULE__)

    def put(tenant_id, app), do: Agent.update(__MODULE__, &Map.put(&1, tenant_id, app))

    def get_feishu_tenant_app(tenant_id) do
      case Agent.get(__MODULE__, &Map.get(&1, tenant_id)) do
        nil -> {:error, :not_configured}
        app -> {:ok, app}
      end
    end
  end

  defmodule MockFeishuAPI do
    @moduledoc "Token issuance, bot identity, and a recording message endpoint."
    use Agent
    import Plug.Conn

    def start_link(_ \\ []), do: Agent.start_link(fn -> [] end, name: __MODULE__)

    def requests, do: Agent.get(__MODULE__, & &1) |> Enum.reverse()

    def last_request(path_fragment) do
      requests()
      |> Enum.filter(&String.contains?(&1.path, path_fragment))
      |> List.last()
    end

    def init(opts), do: opts

    def call(%{request_path: "/open-apis/auth/v3/tenant_access_token/internal"} = conn, _opts) do
      json(conn, %{"code" => 0, "tenant_access_token" => "test-token"})
    end

    def call(%{request_path: "/open-apis/bot/v3/info"} = conn, _opts) do
      json(conn, %{"code" => 0, "bot" => %{"open_id" => "ou_test_bot"}})
    end

    def call(%{method: "GET", request_path: "/open-apis/im/v1/chats/" <> chat_id} = conn, _opts) do
      json(conn, %{
        "code" => 0,
        "data" => %{"chat_id" => chat_id, "external" => false, "chat_mode" => "p2p"}
      })
    end

    def call(
          %{method: "GET", request_path: "/open-apis/contact/v3/users/" <> open_id} = conn,
          _opts
        ) do
      json(conn, %{
        "code" => 0,
        "data" => %{
          "user" => %{
            "open_id" => open_id,
            "name" => "Lin",
            "status" => %{"is_activated" => true, "is_frozen" => false}
          }
        }
      })
    end

    def call(conn, _opts) do
      {:ok, raw, conn} = read_body(conn)
      body = if raw == "", do: %{}, else: Jason.decode!(raw)

      if SystemsRuntime.Proc.whereis(__MODULE__) do
        Agent.update(__MODULE__, &[%{path: conn.request_path, body: body} | &1])
      end

      json(conn, %{"code" => 0, "data" => %{"message_id" => "om_reply"}})
    end

    defp json(conn, body) do
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(200, Jason.encode!(body))
    end
  end

  defmodule DegradedAgentControl do
    @moduledoc "A runtime whose provider config could not be resolved."
    @behaviour SalixIM.Ports.AgentControl

    @impl true
    def switch_router_session(_agent_id, _tenant_id, _session_id),
      do: {:error, :agent_control_not_configured}

    @impl true
    def session_status(_agent_id, session_id),
      do: {:ok, %{"session_id" => session_id, "estimated_context_tokens" => 4_096}}

    @impl true
    def handover_session(_agent_id, _session_id, _mode),
      do: {:ok, %{"status" => "noop", "reason" => "no_new_live_messages"}}

    @impl true
    def set_handover_cold_cache(_agent_id, _session_id, choice),
      do: {:ok, %{"handover_cold_cache" => choice}}
  end

  defmodule ExternalRuntimeAgentControl do
    @moduledoc "What the binding reports for a Router on an external runtime."
    @behaviour SalixIM.Ports.AgentControl

    @impl true
    def switch_router_session(_agent_id, _tenant_id, _session_id),
      do: {:error, :agent_control_not_configured}

    @impl true
    def session_status(_agent_id, _session_id), do: {:error, :internal_runtime_only}

    @impl true
    def handover_session(_agent_id, _session_id, _mode), do: {:error, :internal_runtime_only}

    @impl true
    def set_handover_cold_cache(_agent_id, _session_id, _choice),
      do: {:error, :internal_runtime_only}
  end

  defmodule FailedAgentControl do
    @moduledoc "A session whose live activity state differs from its status."
    @behaviour SalixIM.Ports.AgentControl

    @impl true
    def switch_router_session(_agent_id, _tenant_id, _session_id),
      do: {:error, :agent_control_not_configured}

    @impl true
    def session_status(_agent_id, session_id) do
      {:ok,
       %{
         "session_id" => session_id,
         "model" => "claude-opus-5",
         "context_tokens" => 128_000,
         "estimated_context_tokens" => 100,
         "message_count" => 3,
         "compacted_through" => 0,
         "status" => "active",
         "activity_status" => "failed"
       }}
    end

    @impl true
    def handover_session(_agent_id, _session_id, _mode), do: {:ok, %{"status" => "handed_over"}}

    @impl true
    def set_handover_cold_cache(_agent_id, _session_id, choice),
      do: {:ok, %{"handover_cold_cache" => choice}}
  end

  defmodule FreshAgentControl do
    @moduledoc "A session that never started a new context generation."
    @behaviour SalixIM.Ports.AgentControl

    @impl true
    def switch_router_session(_agent_id, _tenant_id, _session_id),
      do: {:error, :agent_control_not_configured}

    @impl true
    def session_status(_agent_id, session_id) do
      {:ok,
       %{
         "session_id" => session_id,
         "model" => "claude-opus-5",
         "context_tokens" => 128_000,
         "estimated_context_tokens" => 2_048,
         "message_count" => 12,
         "compacted_through" => 0
       }}
    end

    @impl true
    def handover_session(_agent_id, _session_id, _mode), do: {:ok, %{"status" => "handed_over"}}

    @impl true
    def set_handover_cold_cache(_agent_id, _session_id, choice),
      do: {:ok, %{"handover_cold_cache" => choice}}
  end

  defmodule StubAgentControl do
    @moduledoc "Records control calls and answers with a fixed runtime status."
    @behaviour SalixIM.Ports.AgentControl

    @impl true
    def switch_router_session(agent_id, tenant_id, session_id) do
      Agent.update(__MODULE__, fn state ->
        %{
          state
          | calls: [{:switch_router_session, agent_id, tenant_id, session_id} | state.calls]
        }
      end)

      Agent.get(
        __MODULE__,
        &Map.get(&1, :clear_result, {:ok, %{"router_session_id" => "ses1_0000000000000007002"}})
      )
    end

    use Agent

    def start_link(_ \\ []),
      do: Agent.start_link(fn -> %{calls: [], surfaces: []} end, name: __MODULE__)

    def calls, do: Agent.get(__MODULE__, & &1.calls) |> Enum.reverse()

    # Observed from inside whatever process ran the command, so a test can
    # prove the webhook's observability context travelled across the Task.
    def surfaces, do: Agent.get(__MODULE__, & &1.surfaces) |> Enum.reverse()

    @impl true
    def session_status(agent_id, session_id) do
      surface = SystemsObservability.Context.current_surface()

      Agent.update(__MODULE__, fn state ->
        %{
          state
          | calls: [{:session_status, agent_id, session_id} | state.calls],
            surfaces: [surface | state.surfaces]
        }
      end)

      {:ok,
       %{
         "agent_id" => agent_id,
         "session_id" => session_id,
         "model" => "claude-opus-5",
         "provider" => "anthropic",
         "context_tokens" => 128_000,
         "estimated_context_tokens" => 41_203,
         "message_count" => 214,
         "compacted_through" => 180,
         "generation" => 3,
         "context_cap" => 100_000,
         "cache" => %{"state" => "warm", "ttl_ms" => 3_600_000},
         "status" => "active",
         "activity_status" => "thinking"
       }}
    end

    @impl true
    def handover_session(agent_id, session_id, mode) do
      Agent.update(__MODULE__, fn state ->
        %{state | calls: [{:handover_session, agent_id, session_id, mode} | state.calls]}
      end)

      Agent.get(
        __MODULE__,
        &Map.get(&1, :handover_result, {:ok, %{"status" => "handed_over", "reason" => "manual"}})
      )
    end

    @impl true
    def set_handover_cold_cache(agent_id, session_id, choice) do
      Agent.update(__MODULE__, fn state ->
        %{state | calls: [{:set_handover_cold_cache, agent_id, session_id, choice} | state.calls]}
      end)

      {:ok, %{"handover_cold_cache" => choice}}
    end
  end

  defmodule StubAgentWorkspace do
    @moduledoc """
    A canned agent VFS.

    The bodies are served through a lazy, chunked stream so a test can prove
    `cat` stops enumerating at its cap. Production blob streams are RANGED but a
    range chunk can be larger than the displayed head, so this test protects the
    enumeration/heap bound rather than claiming an exact network byte count.
    """
    @behaviour SalixIM.Ports.AgentWorkspace
    use Agent

    @chunk 1_024

    def start_link(_ \\ []), do: Agent.start_link(fn -> 0 end, name: __MODULE__)

    def chunks_read, do: Agent.get(__MODULE__, & &1)

    def files do
      %{
        "/notes.md" => "top level note\n",
        "/artifacts/report.md" => "launch report\nall green\n",
        "/artifacts/logo.png" => <<0x89, "PNG\r\n", 0x1A, 0x0A, 0, 0, 0>>,
        "/artifacts/nested/deep.txt" => "deep\n",
        "/empty.txt" => "",
        "/big.log" => String.duplicate("a", 20_000),
        # 3-byte codepoints, so the 8,000-byte cap lands mid-character.
        "/wide.txt" => String.duplicate("→", 4_000),
        "/artifacts/nested/invalid-tail.txt" => "hello" <> <<0xFF>>,
        "/artifacts/nested/incomplete-tail.txt" => "hello" <> <<0xE2, 0x86>>,
        "/artifacts/nested/invalid-large.log" =>
          String.duplicate("a", 7_999) <> <<0xFF>> <> String.duplicate("b", 1_000),
        "/artifacts/nested/stream-error.txt" => "body that cannot be fetched",
        "/ping.md" => "<!channel> ship it & <@U123>"
      }
    end

    @impl true
    def list(_agent_id, path) do
      files = files()

      case Map.fetch(files, path) do
        {:ok, body} ->
          {:file, %{"path" => path, "kind" => "file", "size" => byte_size(body)}}

        :error ->
          prefix = if String.ends_with?(path, "/"), do: path, else: path <> "/"

          entries =
            files
            |> Enum.filter(fn {file_path, _body} -> String.starts_with?(file_path, prefix) end)
            |> Enum.map(fn {file_path, body} ->
              case String.split(String.replace_prefix(file_path, prefix, ""), "/", parts: 2) do
                [name] ->
                  %{"path" => prefix <> name, "kind" => "file", "size" => byte_size(body)}

                [dir, _rest] ->
                  %{"path" => prefix <> dir <> "/", "kind" => "dir", "size" => 0}
              end
            end)
            |> Enum.uniq_by(& &1["path"])
            |> Enum.sort_by(&{&1["kind"], &1["path"]})

          if path == "/" or entries != [], do: {:ok, entries}, else: {:error, :not_found}
      end
    end

    @impl true
    def read_stream(_agent_id, path) do
      case Map.fetch(files(), path) do
        {:ok, body} when path == "/artifacts/nested/stream-error.txt" ->
          stream =
            Stream.map([:fetch], fn :fetch ->
              raise "injected ranged read failure for s3://private-bucket/blob"
            end)

          {:ok, stream, byte_size(body), Path.basename(path)}

        {:ok, body} ->
          {:ok, chunk_stream(body), byte_size(body), Path.basename(path)}

        :error ->
          {:error, "file not found in agent VFS: #{path}"}
      end
    end

    defp chunk_stream(body) do
      Stream.resource(
        fn -> 0 end,
        fn offset ->
          if offset >= byte_size(body) do
            {:halt, offset}
          else
            length = min(@chunk, byte_size(body) - offset)
            if SystemsRuntime.Proc.whereis(__MODULE__), do: Agent.update(__MODULE__, &(&1 + 1))
            {[binary_part(body, offset, length)], offset + length}
          end
        end,
        fn _offset -> :ok end
      )
    end

    @impl true
    def read_upload(_agent_id, _path, _title), do: {:error, "unsupported in this stub"}

    @impl true
    def write(_agent_id, _path, _body), do: {:error, "unsupported in this stub"}

    @impl true
    def put_ref(_agent_id, _path, _ref), do: {:error, "unsupported in this stub"}

    @impl true
    def file_ref(_agent_id, _path), do: {:error, "unsupported in this stub"}

    @impl true
    def read_ref_stream(_agent_id, _ref, _filename), do: {:error, "unsupported in this stub"}
  end

  defmodule UnreachableAgentWorkspace do
    @moduledoc "A workspace whose manifest cannot be read at all."
    @behaviour SalixIM.Ports.AgentWorkspace

    @impl true
    def list(_agent_id, _path), do: {:error, {:storage_unavailable, "s3://bucket/agents/a/vfs"}}

    @impl true
    def read_stream(_agent_id, _path), do: {:error, "agent VFS is not available"}

    @impl true
    def read_upload(_agent_id, _path, _title), do: {:error, "unsupported in this stub"}

    @impl true
    def write(_agent_id, _path, _body), do: {:error, "unsupported in this stub"}

    @impl true
    def put_ref(_agent_id, _path, _ref), do: {:error, "unsupported in this stub"}

    @impl true
    def file_ref(_agent_id, _path), do: {:error, "unsupported in this stub"}

    @impl true
    def read_ref_stream(_agent_id, _ref, _filename), do: {:error, "unsupported in this stub"}
  end

  # ---- parsing ----

  describe "parse/1" do
    test "recognizes the supported commands, with surrounding prose and casing" do
      assert {:ok, :clear} = ControlCommand.parse("<salix-command> CLEAR </salix-command>")

      assert {:error, {:unknown_command, "reset"}} =
               ControlCommand.parse("<salix-command>reset</salix-command>")

      assert {:ok, :status} = ControlCommand.parse("<salix-command>status</salix-command>")
      assert {:ok, :compact} = ControlCommand.parse("<salix-command>compact</salix-command>")

      assert {:ok, :status} =
               ControlCommand.parse("@bot please <salix-command>\n  STATUS\n</salix-command> now")
    end
  end

  # ---- pool configuration ----

  # The docs promise these caps are operator-movable; the pool is built once at
  # application start, so the helper is the only thing a test can pin.
  describe "pool caps" do
  end

  defmodule ForbiddenAgentWorkspace do
    def list(_, _), do: raise("disabled command accessed VFS list")
    def read_stream(_, _), do: raise("disabled command accessed VFS read")
  end

  # ---- interception at the provider funnel ----

  describe "provider inbound" do
    setup context do
      SalixAgent.TestSupport.stop_all_agents()

      previous = %{
        s3: SystemsRuntime.get_env(:salix_store, :s3_backend),
        api: SystemsRuntime.get_env(:salix_im, :slack_api_base_url),
        agent_control: SystemsRuntime.get_env(:salix_im, :agent_control_mod),
        agent_workspace: SystemsRuntime.get_env(:salix_im, :agent_workspace_mod),
        delivery: SystemsRuntime.get_env(:salix_im, :agent_delivery_mod),
        execution: SystemsRuntime.get_env(:salix_im, :control_command_execution)
      }

      SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
      start_supervised!(SalixStore.S3.Fake)
      SalixAgent.TestSupport.configure_control_fixtures!()

      start_supervised!(MockSlack)
      start_supervised!(StubAgentControl)
      start_supervised!(StubAgentWorkspace)
      SystemsRuntime.put_env(:salix_im, :agent_control_mod, StubAgentControl)
      SystemsRuntime.put_env(:salix_im, :agent_workspace_mod, StubAgentWorkspace)

      SystemsRuntime.put_env(
        :salix_im,
        :agent_delivery_mod,
        SalixIM.TestSupport.NoopAgentDelivery
      )

      # Commands run on a Task in production so a compaction cannot outlast the
      # webhook ACK; the suite runs them inline so the reply is observable.
      SystemsRuntime.put_env(:salix_im, :control_command_execution, :sync)

      slack_base = BanditServer.serve_shared_plug!(MockSlack)
      SystemsRuntime.put_env(:salix_im, :slack_api_base_url, "#{slack_base}/api")

      on_exit(fn ->
        SalixAgent.TestSupport.stop_all_agents()
        restore(:salix_store, :s3_backend, previous.s3)
        restore(:salix_im, :slack_api_base_url, previous.api)
        restore(:salix_im, :agent_control_mod, previous.agent_control)
        restore(:salix_im, :agent_workspace_mod, previous.agent_workspace)
        restore(:salix_im, :agent_delivery_mod, previous.delivery)
        restore(:salix_im, :control_command_execution, previous.execution)
      end)

      tenant = SalixAgent.TestSupport.new_tenant_id()
      group_id = SalixStore.Ids.new_group_id(tenant)
      agent_id = SalixStore.Ids.new_agent_id(group_id)

      agent =
        SalixAgent.TestSupport.create_control_agent!(agent_id, %{
          "tenant_id" => tenant,
          "group_id" => group_id,
          "name" => "Router",
          "role" => "router"
        })

      {:ok, _group} =
        SalixStore.CasRecord.update(Keys.ctl_group(group_id), fn rec ->
          rec
          |> Map.put("router_agent_id", agent["agent_id"])
          |> Map.put("control_command_vfs_enabled", context[:vfs_enabled] == true)
        end)

      connect_id = "sl-command"
      now = SystemsClock.system_time(:millisecond)

      {:ok, _} =
        SalixStore.CasRecord.create(Keys.ctl_im_connect(group_id, connect_id), %{
          "tenant_id" => tenant,
          "group_id" => group_id,
          "connect_id" => connect_id,
          "provider" => "slack",
          "app_id" => "A1",
          "workspace_id" => "T1",
          "bot_user_id" => "Ubot",
          "bot_token" => "xoxb-test",
          "inbound_agent_id" => agent["agent_id"],
          "oauth_completed_at" => 1,
          "created_at" => now,
          "updated_at" => now
        })

      %{group_id: group_id, agent_id: agent["agent_id"], connect_id: connect_id}
    end

    test "client commands reply in chat without Router delivery and execute once", ctx do
      attrs = %{
        "client_request_id" => "client-command-status",
        "content" => [%{"type" => "text", "text" => "<salix-command>status</salix-command>"}]
      }

      assert {:ok, first} =
               SalixIM.RouterConversationInput.append_user_message(ctx.group_id, attrs)

      assert first["inserted"]

      assert {:ok, retry} =
               SalixIM.RouterConversationInput.append_user_message(ctx.group_id, attrs)

      refute retry["inserted"]
      assert retry["message_id"] == first["message_id"]
      assert [{:session_status, agent_id, _session_id}] = StubAgentControl.calls()
      assert agent_id == ctx.agent_id

      assert {:ok, [command, reply]} =
               SalixIM.Conversations.list_group_conversation_messages(
                 ctx.group_id,
                 first["conversation_id"],
                 limit: 10
               )

      assert command["delivery_filter"] == %{"participant_ids" => []}
      assert reply["delivery_filter"] == %{"participant_ids" => []}
      assert [%{"type" => "text", "text" => text}] = reply["content"]
      assert text =~ "41,203 / 128,000 tokens"
      assert MockSlack.requests("chat.postMessage") == []
    end

    test "status answers in the source thread and stages nothing for the agent", ctx do
      assert {:ok, :command} =
               enqueue(ctx, "<salix-command>status</salix-command>", "cmd-status")

      assert [{:session_status, agent_id, session_id}] = StubAgentControl.calls()
      assert agent_id == ctx.agent_id

      assert {:ok, ^session_id} =
               SalixIM.ProviderConnects.agent_group_router_session_id(ctx.agent_id, ctx.group_id)

      req = MockSlack.last_request("chat.postMessage")
      assert req.params["channel"] == "C1"
      assert req.params["thread_ts"] == "100.000"
      assert req.params["text"] =~ "claude-opus-5 (anthropic)"
      assert req.params["text"] =~ "41,203 / 128,000 tokens (32%, soft cap 100,000)"
      assert req.params["text"] =~ "Generation: 3"
      assert req.params["text"] =~ "Cache: warm"
      assert req.params["text"] =~ "214 (generation starts after #180)"
      # The state annotation is the operationally useful half of this line —
      # it is how a chat user learns the agent is thinking, waiting or failed.
      assert req.params["text"] =~ "Session: #{session_id} (thinking)"

      refute_router_message(ctx.group_id, "cmd-status")
    end

    test "clear starts a new generation of the same Router session", ctx do
      assert {:ok, session_id} =
               SalixIM.ProviderConnects.agent_group_router_session_id(ctx.agent_id, ctx.group_id)

      assert {:ok, :command} = enqueue(ctx, "<salix-command>clear</salix-command>", "cmd-clear")

      assert [{:handover_session, agent_id, ^session_id, "clear"}, {:session_status, _, _}] =
               StubAgentControl.calls()

      assert agent_id == ctx.agent_id
      req = MockSlack.last_request("chat.postMessage")
      assert req.params["channel"] == "C1"
      assert req.params["thread_ts"] == "100.000"
      assert req.params["text"] =~ "Started a new context generation (same session)."
      refute_router_message(ctx.group_id, "cmd-clear")
    end

    test "handover starts a new generation and reports the resulting context", ctx do
      assert {:ok, :command} =
               enqueue(ctx, "<salix-command>handover</salix-command>", "cmd-handover")

      assert [{:handover_session, _agent, _session, "afresh"}, {:session_status, _, _}] =
               StubAgentControl.calls()

      req = MockSlack.last_request("chat.postMessage")
      assert req.params["text"] =~ "Started a new context generation (same session)."
      assert req.params["text"] =~ "41,203 / 128,000 tokens"

      refute_router_message(ctx.group_id, "cmd-handover")
    end

    test "compact is the former name of handover", ctx do
      assert {:ok, :command} =
               enqueue(ctx, "<salix-command>compact</salix-command>", "cmd-compact")

      assert [{:handover_session, _agent, _session, "afresh"}, {:session_status, _, _}] =
               StubAgentControl.calls()

      req = MockSlack.last_request("chat.postMessage")
      assert req.params["text"] =~ "compact is now handover"
      refute_router_message(ctx.group_id, "cmd-compact")
    end

    test "handover auto sets the session's own cold-cache choice", ctx do
      for {argument, choice, reply} <- [
            {"on", true, "on"},
            {"off", false, "off"},
            {"default", nil, "follows the Group default"}
          ] do
        assert {:ok, :command} =
                 enqueue(
                   ctx,
                   "<salix-command>handover auto #{argument}</salix-command>",
                   "cmd-auto-#{argument}"
                 )

        assert {:set_handover_cold_cache, _agent, _session, ^choice} =
                 List.last(StubAgentControl.calls())

        assert MockSlack.last_request("chat.postMessage").params["text"] =~ reply
      end

      assert {:error, {:bad_argument, "handover"}} =
               ControlCommand.parse("<salix-command>handover sideways</salix-command>")
    end

    test "VFS commands default to denied, remain intercepted, and read no workspace", ctx do
      SystemsRuntime.put_env(:salix_im, :agent_workspace_mod, ForbiddenAgentWorkspace)

      for setting <- [:missing, false, "true", 1, nil] do
        {:ok, _} =
          SalixStore.CasRecord.update(Keys.ctl_group(ctx.group_id), fn rec ->
            if setting == :missing,
              do: Map.delete(rec, "control_command_vfs_enabled"),
              else: Map.put(rec, "control_command_vfs_enabled", setting)
          end)

        for command <- ["ls /", "cat /notes.md"] do
          source_id = "denied-#{inspect(setting)}-#{command}"

          assert {:ok, :command} =
                   enqueue(ctx, "<salix-command>#{command}</salix-command>", source_id)

          assert MockSlack.last_request("chat.postMessage").params["text"] =~
                   "VFS control commands are disabled"

          refute_router_message(ctx.group_id, source_id)
        end
      end
    end

    @tag vfs_enabled: true
    test "ls lists a vfs path, marking directories and sizing files", ctx do
      assert {:ok, :command} = enqueue(ctx, "<salix-command>ls /</salix-command>", "cmd-ls-root")

      text = MockSlack.last_request("chat.postMessage").params["text"]
      # `/artifacts/nested/deep.txt` collapses into the `artifacts/` entry: a
      # listing shows one level, not the whole manifest.
      assert text =~ "/ (6 entries)"
      assert text =~ "• artifacts/"
      assert text =~ "• notes.md (15 bytes)"
      # The listing is a read: nothing was staged for the agent, and no session
      # operation ran.
      assert StubAgentControl.calls() == []
      refute_router_message(ctx.group_id, "cmd-ls-root")

      assert {:ok, :command} =
               enqueue(ctx, "<salix-command>ls /artifacts</salix-command>", "cmd-ls-dir")

      text = MockSlack.last_request("chat.postMessage").params["text"]
      assert text =~ "/artifacts (3 entries)"
      assert text =~ "• nested/"
      assert text =~ "• report.md (24 bytes)"
      # Names are shown relative to the listed directory, not as full paths.
      refute text =~ "/artifacts/report.md"
    end

    @tag vfs_enabled: true
    test "cat dumps a file with its size", ctx do
      assert {:ok, :command} =
               enqueue(ctx, "<salix-command>cat /artifacts/report.md</salix-command>", "cmd-cat")

      text = MockSlack.last_request("chat.postMessage").params["text"]
      assert text =~ "/artifacts/report.md (24 bytes)"
      assert text =~ "launch report\nall green"
      refute text =~ "showing the first"

      assert StubAgentControl.calls() == []
      refute_router_message(ctx.group_id, "cmd-cat")
    end

    # `cat` is the one command that puts bytes Salix did not compose into a
    # chat. Every Slack ping primitive is `<`-delimited, so an unescaped dump
    # of a file containing one would make the bot mass-notify the channel.
    @tag vfs_enabled: true
    test "cat cannot make the bot ping a channel", ctx do
      assert {:ok, :command} =
               enqueue(ctx, "<salix-command>cat /ping.md</salix-command>", "cmd-cat-ping")

      text = MockSlack.last_request("chat.postMessage").params["text"]
      refute text =~ "<!channel>"
      refute text =~ "<@U123>"
      assert text =~ "&lt;!channel&gt; ship it &amp; &lt;@U123&gt;"
    end

    # The composed router content interpolates the sender's Slack display name.
    # If that were the command source, anyone able to pick a display name could
    # run commands on every message they send.
    test "a command block outside the sender's own text is not a command", ctx do
      assert {:ok, :queued} =
               SalixIM.ProviderConnects.enqueue_group_router_im_provider_message(
                 ctx.group_id,
                 "Slack message from <salix-command>compact</salix-command> in C1:\nhi",
                 metadata(ctx),
                 "cmd-display-name",
                 command_text: "hi"
               )

      assert StubAgentControl.calls() == []
      assert MockSlack.requests("chat.postMessage") == []
    end
  end

  # ---- dispatch refusal ----

  describe "refusal" do
    setup [:ingress_setup, :slack_connect]

    # Production runs commands on the task supervisor, and every other test
    # pins `:sync` — so without this, `async/1` could stop executing commands
    # entirely and the suite would stay green (verified: hard-coding
    # `async/1` to refuse left 89 tests passing).
    test "the async path actually runs the command and answers", ctx do
      SystemsRuntime.delete_env(:salix_im, :control_command_execution)
      attach_operation_telemetry()

      assert {:ok, :command} =
               SalixIM.ProviderConnects.enqueue_group_router_im_provider_message(
                 ctx.group_id,
                 "Slack message from U1 in C1:\nhi",
                 %{
                   "provider" => "slack",
                   "connect_id" => ctx.connect["connect_id"],
                   "channel_id" => "C1"
                 },
                 "cmd-async",
                 command_text: "<salix-command>status</salix-command>"
               )

      assert eventually(fn ->
               req = MockSlack.last_request("chat.postMessage")
               req && req.params["text"] =~ "claude-opus-5"
             end)

      assert [{:session_status, _agent, _session}] = StubAgentControl.calls()

      # The catalog's queries select on this exact component/operation pair;
      # dropping it from the finite map degrades every one of them to nothing.
      assert_received {:operation, %{component: "salix_im", operation: "control_command"} = tags}
      assert tags.outcome == "ok"
      # `surface` is resolved on the webhook, so it must not be the junk bucket.
      assert tags.surface != "other"
    end
  end

  # ---- ingress (the seam the funnel-level tests above cannot see) ----
  #
  # Every test above calls the funnel directly with hand-built opts, so none of
  # them exercises the per-provider grant or the ingress return plumbing. That
  # gap shipped a `CaseClauseError` on every Feishu command.

  describe "slack ingress" do
    setup [:ingress_setup, :slack_connect]

    test "a display-name Meet URL is visible context but not sealed message authority", ctx do
      meet_url = "https://meet.google.com/abc-defg-hij"

      event =
        ctx
        |> slack_mention_event()
        |> Map.merge(%{
          "text" => "<@Ubot> hello from the actual message",
          "user_display_name" => meet_url
        })

      assert {:ok, :accepted} = slack_event(ctx, "Ev-display-url", event)

      {:ok, router_session_id} =
        SalixIM.ProviderConnects.agent_group_router_session_id(ctx.agent_id, ctx.group_id)

      assert eventually(fn ->
               case SalixAgent.TestSupport.SessionData.read(ctx.agent_id, router_session_id) do
                 {:ok, session} ->
                   Enum.any?(session.messages, fn message ->
                     origin = message.trusted_origin || %{}

                     message.role == "user" and is_binary(message.content) and
                       String.contains?(message.content, meet_url) and
                       origin["source_text"] == "<@Ubot> hello from the actual message" and
                       not String.contains?(origin["source_text"], "meet.google.com")
                   end)

                 _ ->
                   false
               end
             end)
    end

    test "a mention carrying a command executes it and answers in-thread", ctx do
      assert {:ok, :accepted} = slack_event(ctx, "Ev-cmd", slack_mention_event(ctx))

      assert [{:session_status, _agent, _session}] = StubAgentControl.calls()
      assert MockSlack.last_request("chat.postMessage").params["text"] =~ "claude-opus-5"

      # NOT `delivered`: nothing was staged for the Router session, so the
      # provider receipt must not claim that an agent input exists.
      settle_receive({:diagnostic, %{event_type: "slack.message.command"}})
      refute_received {:diagnostic, %{event_type: "slack.message.delivered"}}
    end

    # `enqueue_slack_event/2` admits `bot_message`, so a relay app posting into
    # a thread Salix is in would otherwise let whoever wrote the relayed text —
    # a PR title, an alert body — run commands.
    test "an app-authored message carrying a command is not a command", ctx do
      event =
        ctx
        |> slack_mention_event()
        |> Map.merge(%{"type" => "message", "bot_id" => "B-relay", "app_id" => "A-relay"})

      assert {:ok, :accepted} = slack_event(ctx, "Ev-bot", event)

      assert StubAgentControl.calls() == []
      assert MockSlack.requests("chat.postMessage") == []
    end

    # Ordinary receipt dedupe on the legacy route. The Triage route's
    # deliberate `replay_duplicate?` re-drive is a different path and is
    # covered in `slack_triage_callback_route_test.exs`.
    test "a repeated event id does not re-run the command", ctx do
      event = slack_mention_event(ctx, "compact")

      assert {:ok, :accepted} = slack_event(ctx, "Ev-replay", event)

      assert [{:handover_session, _, _, "afresh"}, {:session_status, _, _}] =
               StubAgentControl.calls()

      # Same event id again: the receipt already exists, so the legacy path
      # answers duplicate without re-running.
      assert {:ok, :duplicate} = slack_event(ctx, "Ev-replay", event)

      assert [{:handover_session, _, _, "afresh"}, {:session_status, _, _}] =
               StubAgentControl.calls()
    end
  end

  describe "feishu ingress" do
    setup [:ingress_setup, :noop_agent_delivery, :feishu_connect]

    # The regression that motivated this describe block: the inner dispatch
    # grew a `{:ok, :command}` clause and the outer one did not, so the command
    # ran, replied, and then raised — 500 to Feishu, and a permanent false
    # entry in the ingress error-rate alert.
    test "a command executes and the callback still answers cleanly", ctx do
      assert {:ok, %{ok: true, status: "command"}} =
               feishu_event(ctx, "evt-cmd", "<salix-command>status</salix-command>")

      assert [{:session_status, _agent, _session}] = StubAgentControl.calls()

      settle_receive({:diagnostic, %{event_type: "feishu.message.command"}})
      refute_received {:diagnostic, %{event_type: "feishu.message.delivered"}}
      # Round 2 added this callback outcome because its absence made every
      # Feishu command raise into `emit_feishu_diagnostic/3`'s own rescue.
      settle_receive({:diagnostic, %{event_type: "feishu.callback.command"}})
      # The answer actually reaches Feishu, threaded onto the source message.
      reply = MockFeishuAPI.last_request("/reply")
      assert reply.path =~ "om_evt-cmd"
      assert reply.body["msg_type"] == "post"

      assert [[%{"tag" => "md", "text" => status}]] =
               get_in(Jason.decode!(reply.body["content"]), ["zh_cn", "content"])

      assert status =~ "claude-opus-5"
      # p2p has no thread to stay in.
      assert reply.body["reply_in_thread"] == false
    end

    # Group chat is the primary Feishu surface, and only the mention branch
    # reaches it. Without this the whole branch could be neutered — verified by
    # mutation: hard-coding the mention predicate to `false` left the suite
    # green before this test existed.
    test "a group message that mentions the bot is a command", ctx do
      assert {:ok, %{ok: true, status: "command"}} =
               feishu_event(ctx, "evt-group-mention", "<salix-command>status</salix-command>",
                 chat_type: "group",
                 mention_bot: true
               )

      assert [{:session_status, _agent, _session}] = StubAgentControl.calls()
    end

    # A tap on the bot's menu names no chat or message: the answer goes to
    # the person, and a tap delivered again runs nothing.
    test "a tap on the bot's menu runs its command once and answers in private", ctx do
      assert {:ok, %{ok: true, status: "command"}} =
               feishu_menu_tap(ctx, "evt-menu-status", "status")

      assert [{:session_status, _agent, _session}] = StubAgentControl.calls()

      reply = MockFeishuAPI.last_request("/im/v1/messages")
      assert reply.path == "/open-apis/im/v1/messages"
      assert reply.body["receive_id"] == "ou_human"
      assert reply.body["content"] =~ "claude-opus-5"

      assert {:ok, %{ok: true, status: "duplicate"}} =
               feishu_menu_tap(ctx, "evt-menu-status", "status")

      assert [_once] = StubAgentControl.calls()
    end

    test "a tap on the bot's menu that is no command reaches the Router once", ctx do
      {:ok, stored} =
        SalixIM.ProviderConnects.get_active_connect_by_id(
          ctx.group_id,
          ctx.connect["connect_id"],
          "feishu"
        )

      for {event_id, key} <- [{"evt-menu-gpt", "newgpttask"}, {"evt-menu-own", "weekly_report"}] do
        assert {:ok, %{ok: true, status: "queued"}} = feishu_menu_tap(ctx, event_id, key)
        assert {:ok, %{ok: true, status: "duplicate"}} = feishu_menu_tap(ctx, event_id, key)
      end

      # The long connection takes the same tap.
      assert {:ok, %{ok: true, status: "queued"}} =
               SalixIM.ProviderHTTP.handle_feishu_socket_event(
                 Map.put(stored, "events", "socket"),
                 menu_tap_envelope(ctx, "evt-menu-socket", "newclaudetask 修一下 CI")
               )

      assert StubAgentControl.calls() == []
      SalixAgent.TestSupport.stop_all_agents()
    end

    # Relayed app content is written by whoever wrote the thing being relayed.
    test "an app-authored message carrying a command is not a command", ctx do
      assert {:ok, %{ok: true}} =
               feishu_event(ctx, "evt-app", "<salix-command>compact</salix-command>",
                 sender_type: "app"
               )

      assert StubAgentControl.calls() == []
      # It went to the agent loop instead; settle that before teardown so a
      # detached round does not outlive this test's fixtures.
      SalixAgent.TestSupport.stop_all_agents()
    end
  end

  # A paused AI colleague (`SalixIM.Ports.CmftVoice.swarm_paused?/1`): the
  # funnel takes a person's message and drops it; the product's own notices
  # still reach the Router; a pause it cannot read is asked again. Only a
  # Group marked an AI colleague's (`operator`) is asked at all.
  defmodule PausedSwarm do
    @moduledoc false
    def triage_voice(_group_id), do: {:ok, :paused}

    def swarm_paused?(group_id) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.fetch_env!(:salix_im, :swarm_pause_test_owner),
        {:asked, group_id}
      )

      {:ok, true}
    end
  end

  defmodule UnreadablePause do
    @moduledoc false
    def triage_voice(_group_id), do: {:error, :cft_unavailable}
    def swarm_paused?(_group_id), do: {:error, :cft_unavailable}
  end

  describe "a paused AI colleague" do
    setup [:ingress_setup, :slack_connect]

    setup ctx do
      previous = SystemsRuntime.get_env(:salix_im, :cmft_voice_mod)
      SystemsRuntime.put_env(:salix_im, :swarm_pause_test_owner, SystemsRuntime.Proc.self())

      app_id = "cli_pause_#{SystemsRuntime.Proc.unique_integer([:positive])}"

      FakeTenantAppStore.put(ctx.tenant, %{
        "app_id" => app_id,
        "app_secret" => "fs-secret",
        "verification_token" => "verify-token"
      })

      now = SystemsClock.system_time(:millisecond)

      {:ok, _} =
        SalixStore.CasRecord.create(Keys.ctl_im_connect(ctx.group_id, "con_feishu"), %{
          "tenant_id" => ctx.tenant,
          "group_id" => ctx.group_id,
          "connect_id" => "con_feishu",
          "provider" => "feishu",
          "app_id" => app_id,
          "app_name" => "Paused",
          "tenant_key" => "tk_cmd",
          "inbound_agent_id" => ctx.agent_id,
          "created_at" => now,
          "updated_at" => now
        })

      on_exit(fn ->
        restore(:salix_im, :cmft_voice_mod, previous)
        SystemsRuntime.delete_env(:salix_im, :swarm_pause_test_owner)
      end)

      :ok
    end

    test "any other Swarm is not asked, and goes on when the pause cannot be read", ctx do
      SystemsRuntime.put_env(:salix_im, :cmft_voice_mod, PausedSwarm)
      assert {:ok, :queued} = send_person(ctx, "om_plain")
      refute_received {:asked, _group_id}

      SystemsRuntime.put_env(:salix_im, :cmft_voice_mod, UnreadablePause)
      assert {:ok, :queued} = send_person(ctx, "om_plain_unreadable")
    end

    test "hears no person, still gets the product's notices, and is asked again when unreadable",
         ctx do
      mark_operator!(ctx)

      notice = %{
        "provider" => "comma",
        "source_actor_type" => "provider_system",
        "app_authored" => true,
        "event_type" => "task_request_report"
      }

      SystemsRuntime.put_env(:salix_im, :cmft_voice_mod, PausedSwarm)
      assert {:error, {:ignored, :swarm_paused}} = send_person(ctx, "om_paused")
      assert_received {:asked, group_id}
      assert group_id == ctx.group_id

      assert {:ok, :queued} =
               SalixIM.ProviderConnects.enqueue_group_router_im_provider_message(
                 ctx.group_id,
                 "A Task request was answered.",
                 notice,
                 "task-request-report:1:done"
               )

      SystemsRuntime.put_env(:salix_im, :cmft_voice_mod, UnreadablePause)
      assert {:error, :swarm_pause_unavailable} = send_person(ctx, "om_unreadable")
    end

    test "a control command still runs, and an event in no one's name still reaches the Router",
         ctx do
      mark_operator!(ctx)
      SystemsRuntime.put_env(:salix_im, :cmft_voice_mod, PausedSwarm)

      assert {:ok, :command} =
               SalixIM.ProviderConnects.enqueue_group_router_im_provider_message(
                 ctx.group_id,
                 "Slack message from U1 in C1:\nstatus",
                 %{
                   "provider" => "slack",
                   "connect_id" => ctx.connect["connect_id"],
                   "channel_id" => "C1",
                   "user_id" => "U1"
                 },
                 "cmd-paused",
                 command_text: "<salix-command>status</salix-command>"
               )

      assert [{:session_status, _agent, _session}] = StubAgentControl.calls()

      channel_created = %{
        "provider" => "slack",
        "connect_id" => ctx.connect["connect_id"],
        "channel_id" => "C2",
        "event_type" => "channel_created"
      }

      assert {:ok, :queued} =
               SalixIM.ProviderConnects.enqueue_group_router_im_provider_message(
                 ctx.group_id,
                 "A channel was made.",
                 channel_created,
                 "im_provider:slack:channel_created:C2"
               )
    end

    test "each platform is answered as for any ignored event", ctx do
      mark_operator!(ctx)
      SystemsRuntime.put_env(:salix_im, :cmft_voice_mod, PausedSwarm)

      # Slack: a mention.
      event = Map.put(slack_mention_event(ctx), "text", "<@Ubot> hello")
      assert {:error, :ignored} = slack_event(ctx, "Ev-paused", event)

      # Telegram: a message.
      connect = runtime_connect(ctx, "telegram", %{"bot_token" => "tg-token"})

      update = %{
        "update_id" => 4243,
        "message" => %{
          "message_id" => 8,
          "text" => "hello",
          "chat" => %{"id" => 99, "type" => "group"},
          "from" => %{"id" => 5, "username" => "alice"}
        }
      }

      # Telegram has no enterprise audience proof, so an operator Group rejects
      # it as `:audience_unknown` before the pause check.
      assert {:error, {:ignored, :audience_unknown}} =
               SalixIM.ProviderHTTP.handle_telegram_update(connect, update)

      assert StubAgentControl.calls() == []
      SalixAgent.TestSupport.stop_all_agents()
    end
  end

  describe "a paused AI colleague on Feishu" do
    setup [:ingress_setup, :feishu_connect]

    setup do
      previous = SystemsRuntime.get_env(:salix_im, :cmft_voice_mod)
      SystemsRuntime.put_env(:salix_im, :swarm_pause_test_owner, SystemsRuntime.Proc.self())
      SystemsRuntime.put_env(:salix_im, :cmft_voice_mod, PausedSwarm)

      on_exit(fn ->
        restore(:salix_im, :cmft_voice_mod, previous)
        SystemsRuntime.delete_env(:salix_im, :swarm_pause_test_owner)
      end)

      :ok
    end

    test "a private message is answered and dropped; a command still runs", ctx do
      mark_operator!(ctx)
      # The events route answers an ignored event 200 (`SalixWeb.Router`).
      assert {:error, {:ignored, :swarm_paused}} = feishu_event(ctx, "evt-paused", "hello")
      assert_received {:asked, _group_id}
      refute_received {:diagnostic, %{event_type: "feishu.message.delivered"}}

      assert {:ok, %{ok: true, status: "command"}} =
               feishu_event(ctx, "evt-paused-cmd", "<salix-command>status</salix-command>")

      assert [{:session_status, _agent, _session}] = StubAgentControl.calls()
    end
  end

  defp person,
    do: %{
      "provider" => "feishu",
      "connect_id" => "con_feishu",
      "chat_id" => "oc_dm",
      "chat_type" => "p2p",
      "tenant_key" => "tk_cmd",
      "sender_tenant_key" => "tk_cmd",
      "sender_open_id" => "ou_lin",
      "sender_type" => "user"
    }

  defp send_person(ctx, source_id),
    do:
      SalixIM.ProviderConnects.enqueue_group_router_im_provider_message(
        ctx.group_id,
        "Feishu message from Lin:\nhi",
        person(),
        source_id
      )

  defp mark_operator!(ctx) do
    {:ok, _group} =
      SalixStore.CasRecord.update(Keys.ctl_group(ctx.group_id), fn rec ->
        Map.put(rec, "operator", true)
      end)
  end

  # The same pause, through Slack's own callbacks: each is answered cleanly
  # (no ingress error, no crash), a person's message reaches no Router turn,
  # the product's notices still do, and a person's `<salix-command>` still
  # runs.
  describe "a paused AI colleague on Slack" do
    setup [:ingress_setup, :slack_connect]

    setup ctx do
      previous = SystemsRuntime.get_env(:salix_im, :cmft_voice_mod)
      SystemsRuntime.put_env(:salix_im, :swarm_pause_test_owner, SystemsRuntime.Proc.self())
      SystemsRuntime.put_env(:salix_im, :cmft_voice_mod, PausedSwarm)
      mark_operator!(ctx)

      on_exit(fn ->
        restore(:salix_im, :cmft_voice_mod, previous)
        SystemsRuntime.delete_env(:salix_im, :swarm_pause_test_owner)
      end)

      :ok
    end

    test "a mention and a direct message are answered, counted clean, and reach no Router turn",
         ctx do
      mention = %{
        "type" => "app_mention",
        "user" => "U-human",
        "text" => "<@Ubot> is the deploy done?",
        "channel" => "C1",
        "channel_type" => "channel",
        "ts" => "1787021764.000100"
      }

      direct = %{
        "type" => "message",
        "user" => "U-human",
        "text" => "is the deploy done?",
        "channel" => "D1",
        "channel_type" => "im",
        "ts" => "1787021764.000200"
      }

      for {event_id, event} <- [{"Ev-paused-mention", mention}, {"Ev-paused-dm", direct}] do
        result = slack_event(ctx, event_id, event)
        assert clean_ingress?(result), "#{event_id}: #{inspect(result)}"

        refute_router_message(
          ctx.group_id,
          "im_provider:slack:#{ctx.connect["connect_id"]}:#{event["channel"]}:#{event["ts"]}"
        )
      end
    end

    test "a slash command is answered as taken, not failed, and reaches no Router turn", ctx do
      connect = slash_connect(ctx)
      trigger_id = "trigger-paused-#{SystemsRuntime.Proc.unique_integer([:positive])}"

      result =
        slack_command(connect, %{
          "api_app_id" => connect["app_id"],
          "team_id" => "T1",
          "channel_id" => "C1",
          "user_id" => "U-human",
          "command" => "/newgpttask",
          "trigger_id" => trigger_id,
          "text" => "fix the login page"
        })

      # Taken and dropped: the public route answers it without a 5xx.
      assert SalixIM.ProviderHTTP.ingress_outcome(result) == "ignored", inspect(result)

      refute_router_message(
        ctx.group_id,
        "im_provider:slack:#{connect["connect_id"]}:slash:#{trigger_id}"
      )
    end

    test "the product's channel notices still reach the Router", ctx do
      channel_created = %{
        "type" => "channel_created",
        "channel" => %{
          "id" => "C-new",
          "name" => "launch",
          "created" => 1_787_042_100,
          "creator" => "U-human"
        }
      }

      bot_joined = %{
        "type" => "member_joined_channel",
        "user" => "Ubot",
        "channel" => "C-joined",
        "channel_type" => "C",
        "inviter" => "U-human"
      }

      assert {:ok, :accepted} = slack_event(ctx, "Ev-paused-created", channel_created)
      assert {:ok, :accepted} = slack_event(ctx, "Ev-paused-joined", bot_joined)

      connect_id = ctx.connect["connect_id"]

      assert router_message?(
               ctx.group_id,
               "im_provider:slack:#{connect_id}:channel_created:C-new:Ev-paused-created"
             )

      assert router_message?(
               ctx.group_id,
               "im_provider:slack:#{connect_id}:channel_joined:C-joined:Ev-paused-joined"
             )
    end

    test "a person's command still runs; their next plain message is dropped", ctx do
      assert clean_ingress?(slack_event(ctx, "Ev-paused-cmd", slack_mention_event(ctx)))
      assert [{:session_status, _agent, _session}] = StubAgentControl.calls()
      assert MockSlack.last_request("chat.postMessage").params["text"] =~ "claude-opus-5"

      plain = %{
        "type" => "app_mention",
        "user" => "U-human",
        "text" => "<@Ubot> thanks, and is the deploy done?",
        "channel" => "C1",
        "channel_type" => "channel",
        "ts" => "1787021764.000901"
      }

      assert clean_ingress?(slack_event(ctx, "Ev-paused-plain", plain))
      assert [{:session_status, _agent, _session}] = StubAgentControl.calls()

      refute_router_message(
        ctx.group_id,
        "im_provider:slack:#{ctx.connect["connect_id"]}:C1:1787021764.000901"
      )
    end
  end

  # Neither provider filters inbound for bot relevance, and Telegram's
  # `edited_message` mints a fresh `update_id`, so editing one old message into
  # a command would re-run it without limit. Both must stay non-granting until
  # such a gate exists.
  describe "providers that grant no command authority" do
    setup [:ingress_setup, :noop_agent_delivery]

    test "telegram delivers a command as ordinary agent input", ctx do
      connect = runtime_connect(ctx, "telegram", %{"bot_token" => "tg-token"})

      update = %{
        "update_id" => 4242,
        "message" => %{
          "message_id" => 7,
          "text" => "<salix-command>compact</salix-command>",
          "chat" => %{"id" => 99, "type" => "group"},
          "from" => %{"id" => 5, "username" => "alice"}
        }
      }

      assert {:ok, :queued} = SalixIM.ProviderHTTP.handle_telegram_update(connect, update)
      assert StubAgentControl.calls() == []
      SalixAgent.TestSupport.stop_all_agents()
    end

    test "wechat delivers a command as ordinary agent input", ctx do
      connect =
        runtime_connect(ctx, "wechat", %{
          "base_url" => "http://127.0.0.1:1",
          "token" => "wc-token",
          "wechat_id" => "wx1"
        })

      message = %{
        "message_id" => "wc-1",
        "text" => "<salix-command>compact</salix-command>",
        "context_token" => "ctx-1"
      }

      assert {:ok, :queued} = SalixIM.ProviderHTTP.handle_wechat_update(connect, message)
      assert StubAgentControl.calls() == []
      SalixAgent.TestSupport.stop_all_agents()
    end
  end

  # ---- ingress helpers ----

  defp runtime_connect(ctx, provider, extra) do
    connect_id = "#{provider}-cmd"
    now = SystemsClock.system_time(:millisecond)

    rec =
      Map.merge(
        %{
          "tenant_id" => ctx.tenant,
          "group_id" => ctx.group_id,
          "connect_id" => connect_id,
          "provider" => provider,
          "status" => "connected",
          "inbound_agent_id" => ctx.agent_id,
          "created_at" => now,
          "updated_at" => now
        },
        extra
      )

    {:ok, _} = SalixStore.CasRecord.create(Keys.ctl_im_connect(ctx.group_id, connect_id), rec)
    rec
  end

  defp noop_agent_delivery(_ctx) do
    SystemsRuntime.put_env(:salix_im, :agent_delivery_mod, SalixIM.TestSupport.NoopAgentDelivery)
    :ok
  end

  defp ingress_setup(_ctx) do
    SalixAgent.TestSupport.stop_all_agents()

    previous = %{
      s3: SystemsRuntime.get_env(:salix_store, :s3_backend),
      slack_api: SystemsRuntime.get_env(:salix_im, :slack_api_base_url),
      feishu_api: SystemsRuntime.get_env(:salix_im, :feishu_api_base_url),
      store: SystemsRuntime.get_env(:salix_im, :provider_app_store_mod),
      sink: SystemsRuntime.get_env(:salix_im, :diagnostic_sink),
      agent_control: SystemsRuntime.get_env(:salix_im, :agent_control_mod),
      execution: SystemsRuntime.get_env(:salix_im, :control_command_execution),
      delivery: SystemsRuntime.get_env(:salix_im, :agent_delivery_mod),
      llm: SystemsRuntime.get_env(:salix_agent, :llm)
    }

    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
    start_supervised!(SalixStore.S3.Fake)
    SalixAgent.TestSupport.configure_control_fixtures!()

    start_supervised!(MockSlack)
    start_supervised!(StubAgentControl)
    start_supervised!(FakeTenantAppStore)
    start_supervised!(MockFeishuAPI)
    start_supervised!(SalixAgent.LLM.Mock)
    SalixAgent.LLM.Mock.script([])
    SystemsRuntime.put_env(:salix_im, :agent_control_mod, StubAgentControl)
    SystemsRuntime.put_env(:salix_im, :provider_app_store_mod, FakeTenantAppStore)
    SystemsRuntime.put_env(:salix_im, :control_command_execution, :sync)
    SystemsRuntime.put_env(:salix_im, :agent_delivery_mod, SalixIM.TestSupport.AgentDelivery)
    SystemsRuntime.put_env(:salix_agent, :llm, SalixAgent.LLM.Mock)

    test_pid = SystemsRuntime.Proc.self()

    SystemsRuntime.put_env(:salix_im, :diagnostic_sink, fn d ->
      SystemsRuntime.Proc.send(test_pid, {:diagnostic, d})
    end)

    slack_base = BanditServer.serve_shared_plug!(MockSlack)
    SystemsRuntime.put_env(:salix_im, :slack_api_base_url, "#{slack_base}/api")

    feishu_base = BanditServer.serve_shared_plug!(MockFeishuAPI)
    SalixIM.Provider.Feishu.API.reset_token_cache()

    SystemsRuntime.put_env(
      :salix_im,
      :feishu_api_base_url,
      "#{feishu_base}/open-apis"
    )

    on_exit(fn ->
      SalixAgent.TestSupport.stop_all_agents()
      restore(:salix_store, :s3_backend, previous.s3)
      restore(:salix_im, :slack_api_base_url, previous.slack_api)
      restore(:salix_im, :feishu_api_base_url, previous.feishu_api)
      restore(:salix_im, :provider_app_store_mod, previous.store)
      restore(:salix_im, :diagnostic_sink, previous.sink)
      restore(:salix_im, :agent_control_mod, previous.agent_control)
      restore(:salix_im, :control_command_execution, previous.execution)
      restore(:salix_im, :agent_delivery_mod, previous.delivery)
      restore(:salix_agent, :llm, previous.llm)
    end)

    tenant = SalixAgent.TestSupport.new_tenant_id()
    group_id = SalixStore.Ids.new_group_id(tenant)
    agent_id = SalixStore.Ids.new_agent_id(group_id)

    agent =
      SalixAgent.TestSupport.create_control_agent!(agent_id, %{
        "tenant_id" => tenant,
        "group_id" => group_id,
        "name" => "Router",
        "role" => "router"
      })

    {:ok, _group} =
      SalixStore.CasRecord.update(Keys.ctl_group(group_id), fn rec ->
        Map.put(rec, "router_agent_id", agent["agent_id"])
      end)

    %{tenant: tenant, group_id: group_id, agent_id: agent["agent_id"]}
  end

  defp slack_connect(ctx) do
    connect_id = "sl-ingress"
    secret = "signing-secret"
    now = SystemsClock.system_time(:millisecond)

    {:ok, _} =
      SalixStore.CasRecord.create(Keys.ctl_im_connect(ctx.group_id, connect_id), %{
        "tenant_id" => ctx.tenant,
        "group_id" => ctx.group_id,
        "connect_id" => connect_id,
        "provider" => "slack",
        "app_id" => "A1",
        "signing_secret" => secret,
        "workspace_id" => "T1",
        "bot_user_id" => "Ubot",
        "bot_token" => "xoxb-test",
        "inbound_agent_id" => ctx.agent_id,
        "oauth_completed_at" => 1,
        "created_at" => now,
        "updated_at" => now
      })

    {:ok, connect} = SalixStore.CasRecord.get(Keys.ctl_im_connect(ctx.group_id, connect_id))
    %{connect: connect, signing_secret: secret}
  end

  # Slack HTML-escapes user-typed `<`/`>` in `text` — this is the wire form a
  # real `<salix-command>` block arrives in, and the reason the ingress has to
  # unescape before parsing.
  defp slack_mention_event(_ctx, command \\ "status") do
    %{
      "type" => "app_mention",
      "user" => "U-human",
      "text" => "<@Ubot> &lt;salix-command&gt;#{command}&lt;/salix-command&gt;",
      "channel" => "C1",
      "channel_type" => "channel",
      "ts" => "1787021764.000900"
    }
  end

  defp slack_event(ctx, event_id, event) do
    envelope = %{
      "type" => "event_callback",
      "api_app_id" => "A1",
      "team_id" => "T1",
      "event_id" => event_id,
      "event" => event
    }

    raw = Jason.encode!(envelope)
    timestamp = SystemsClock.system_time(:second)

    mac =
      :crypto.mac(:hmac, :sha256, ctx.signing_secret, "v0:#{timestamp}:#{raw}")
      |> Base.encode16(case: :lower)

    headers = [
      {"x-slack-request-timestamp", Integer.to_string(timestamp)},
      {"x-slack-signature", "v0=" <> mac}
    ]

    SalixIM.ProviderHTTP.handle_slack_event(ctx.connect, envelope, headers, raw)
  end

  defp feishu_connect(ctx) do
    app_id = "cli_cmd_#{SystemsRuntime.Proc.unique_integer([:positive])}"

    FakeTenantAppStore.put(ctx.tenant, %{
      "app_id" => app_id,
      "app_secret" => "fs-secret",
      "verification_token" => "verify-token"
    })

    {:ok, connect} =
      SalixIM.ProviderConnects.create_feishu_im_connect(ctx.tenant, ctx.group_id, %{
        "app_id" => app_id,
        "app_name" => "Commands"
      })

    %{connect: connect, app_id: app_id}
  end

  # A p2p message: `feishu_router_relevant/2` admits it without a mention, so
  # the only remaining grant condition is the sender being a person.
  defp feishu_event(ctx, event_id, text, opts \\ []) do
    envelope = %{
      "schema" => "2.0",
      "header" => %{
        "event_id" => event_id,
        "event_type" => "im.message.receive_v1",
        "token" => "verify-token",
        "app_id" => ctx.app_id,
        "tenant_key" => "tk_cmd"
      },
      "event" => %{
        "sender" => %{
          "sender_id" => %{"open_id" => "ou_human"},
          "sender_type" => Keyword.get(opts, :sender_type, "user"),
          "tenant_key" => "tk_cmd"
        },
        "message" => %{
          "message_id" => "om_" <> event_id,
          "chat_id" => "oc_cmd",
          "chat_type" => Keyword.get(opts, :chat_type, "p2p"),
          "thread_id" => Keyword.get(opts, :thread_id, ""),
          "message_type" => "text",
          "mentions" =>
            if(Keyword.get(opts, :mention_bot, false),
              do: [%{"key" => "@_user_1", "id" => %{"open_id" => "ou_test_bot"}}],
              else: []
            ),
          "content" => Jason.encode!(%{"text" => text})
        }
      }
    }

    SalixIM.ProviderHTTP.handle_feishu_request(ctx.app_id, envelope, [], Jason.encode!(envelope))
  end

  defp menu_tap_envelope(ctx, event_id, key) do
    %{
      "schema" => "2.0",
      "header" => %{
        "event_id" => event_id,
        "event_type" => "application.bot.menu_v6",
        "token" => "verify-token",
        "app_id" => ctx.app_id
      },
      "event" => %{
        "operator" => %{
          "operator_name" => "Human",
          "operator_id" => %{"open_id" => "ou_human", "union_id" => "on_human"}
        },
        "event_key" => key,
        "timestamp" => "1700000000"
      }
    }
  end

  defp feishu_menu_tap(ctx, event_id, key) do
    envelope = menu_tap_envelope(ctx, event_id, key)
    SalixIM.ProviderHTTP.handle_feishu_request(ctx.app_id, envelope, [], Jason.encode!(envelope))
  end

  # ---- helpers ----

  defp enqueue(ctx, text, source_id) do
    SalixIM.ProviderConnects.enqueue_group_router_im_provider_message(
      ctx.group_id,
      "Slack message from U1 in C1 thread 100.000:\n" <> text,
      metadata(ctx),
      source_id,
      command_text: text
    )
  end

  defp metadata(ctx) do
    %{
      "provider" => "slack",
      "connect_id" => ctx.connect_id,
      "workspace_id" => "T1",
      "channel_id" => "C1",
      "thread_ts" => "100.000",
      "message_ts" => "100.000",
      "user_id" => "U1",
      "event_type" => "app_mention"
    }
  end

  # Counted `ok` or `ignored` by the ingress metric, never an error.
  defp clean_ingress?(result),
    do: SalixIM.ProviderHTTP.ingress_outcome(result) in ["ok", "ignored"]

  defp router_message?(group_id, source_id) do
    case SalixIM.RouterConversationProjection.get_group_router_conversation(group_id) do
      {:ok, conversation} ->
        {:ok, messages} =
          SalixIM.Conversations.list_group_conversation_messages(
            group_id,
            conversation["conversation_id"],
            limit: 100
          )

        Enum.any?(messages, &(&1["source_message_id"] == source_id))

      {:error, _reason} ->
        false
    end
  end

  # A second connect of the same Router with the Task commands registered,
  # under an App ID of its own: a slash command finds its connect by App ID.
  defp slash_connect(ctx) do
    connect_id = "sl-slash"
    app_id = "A-slash-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    now = SystemsClock.system_time(:millisecond)

    {:ok, _} =
      SalixStore.CasRecord.create(Keys.ctl_im_connect(ctx.group_id, connect_id), %{
        "tenant_id" => ctx.tenant,
        "group_id" => ctx.group_id,
        "connect_id" => connect_id,
        "provider" => "slack",
        "app_id" => app_id,
        "signing_secret" => ctx.signing_secret,
        "workspace_id" => "T1",
        "bot_user_id" => "Ubot",
        "bot_token" => "xoxb-test",
        "inbound_agent_id" => ctx.agent_id,
        "oauth_completed_at" => 1,
        "slack_commands" => %{
          "app_id" => app_id,
          "revision" => 1,
          "commands" => SalixIM.SlackCommands.task_aliases(),
          "status" => "configured"
        },
        "created_at" => now,
        "updated_at" => now
      })

    {:ok, connect} = SalixStore.CasRecord.get(Keys.ctl_im_connect(ctx.group_id, connect_id))
    Map.put(connect, "signing_secret", ctx.signing_secret)
  end

  defp slack_command(connect, params) do
    raw = URI.encode_query(params)
    timestamp = SystemsClock.system_time(:second)

    mac =
      :crypto.mac(:hmac, :sha256, connect["signing_secret"], "v0:#{timestamp}:#{raw}")
      |> Base.encode16(case: :lower)

    headers = [
      {"x-slack-request-timestamp", Integer.to_string(timestamp)},
      {"x-slack-signature", "v0=" <> mac}
    ]

    SalixIM.ProviderHTTP.handle_slack_command(params, headers, raw)
  end

  defp refute_router_message(group_id, source_id) do
    case SalixIM.RouterConversationProjection.get_group_router_conversation(group_id) do
      {:ok, conversation} ->
        {:ok, messages} =
          SalixIM.Conversations.list_group_conversation_messages(
            group_id,
            conversation["conversation_id"],
            limit: 100
          )

        refute Enum.any?(messages, &(&1["source_message_id"] == source_id))

      {:error, _reason} ->
        # No Router conversation was ever created, which is the strongest form
        # of "nothing was staged for the agent loop".
        :ok
    end
  end

  # Runs the emitted metadata through the REAL `Salix.Telemetry` tag pipeline
  # (reached via the public `metrics/0`), so an operation missing from the
  # finite `@component_operations` map collapses to `"other"` here exactly as
  # it would on a scrape — which is the failure this needs to catch.
  defp attach_operation_telemetry do
    tag_values =
      Salix.Telemetry.metrics()
      |> Enum.find(&(&1.name == [:salix, :operations, :total]))
      |> Map.fetch!(:tag_values)

    test_pid = SystemsRuntime.Proc.self()
    handler = "control-command-operations-#{SystemsRuntime.Proc.unique_integer([:positive])}"

    SystemsRuntime.Telemetry.attach(
      handler,
      [:salix, :operation, :stop],
      fn _event, _measurements, metadata, _config ->
        SystemsRuntime.Proc.send(test_pid, {:operation, tag_values.(metadata)})
      end,
      nil
    )

    on_exit(fn -> SystemsRuntime.Telemetry.detach(handler) end)
  end

  # Settles until the condition holds; it fails on clock time if it never does.
  defp eventually(fun, _retries \\ nil), do: settle_until(fun)

  # put_env(key, nil) shadows get_env defaults — delete when prev was nil.
  defp restore(app, key, nil), do: SystemsRuntime.delete_env(app, key)
  defp restore(app, key, value), do: SystemsRuntime.put_env(app, key, value)
end
