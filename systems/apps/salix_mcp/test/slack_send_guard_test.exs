defmodule SalixMCP.SlackSendGuardTest do
  use SystemsClock.Case, async: false

  alias SalixAgent.Tools.MCP, as: MCPTool
  alias SalixMCP.{Builtins, Provider, SlackSendGuard}
  alias SalixStore.Ids

  defmodule FakePersonalIMPort do
    @behaviour SalixAgent.PersonalIMSendPort

    def set(map), do: :persistent_term.put({__MODULE__, :cfg}, map)
    def get, do: :persistent_term.get({__MODULE__, :cfg}, %{})
    def set_default_owner(val), do: :persistent_term.put({__MODULE__, :default_owner}, val)

    @impl true
    def disclosed?(_t, _g), do: true

    @impl true
    def sole_owner_principal(_t, _g) do
      case Map.fetch(get(), :sole_owner_principal) do
        {:ok, val} -> val
        :error -> :persistent_term.get({__MODULE__, :default_owner}, :none)
      end
    end

    @impl true
    def owner_agent_task?(_t, _g, conversation_id, owner_principal) do
      allowed = Map.get(get(), :owner_agent_tasks, MapSet.new(["cnv1_task_guard"]))
      default_owner = :persistent_term.get({__MODULE__, :default_owner}, :none)

      default_owner == {:ok, owner_principal} and MapSet.member?(allowed, conversation_id)
    end

    @impl true
    def workspace_policy_mode(_t, _g), do: Map.get(get(), :policy_mode, :team)

    @impl true
    def personal_task_allowed?(_t, _g, conversation_id, owner_principal) do
      allowed = Map.get(get(), :personal_tasks_allowed, MapSet.new(["cnv1_task_guard"]))
      default_owner = :persistent_term.get({__MODULE__, :default_owner}, :none)

      default_owner == {:ok, owner_principal} and MapSet.member?(allowed, conversation_id)
    end

    @impl true
    def personal_provider_user_owner?(_g, connect_id, subject_id, owner_user_id) do
      default_owner = :persistent_term.get({__MODULE__, :default_owner}, :none)

      default_owner == {:ok, "comma_user|" <> owner_user_id} and
        {connect_id, subject_id} in [{"imc1_wx", "wx_owner"}, {"imc1_tg", "tg_owner"}]
    end

    @impl true
    def prepare_send(_t, _g, actor, params) do
      case Map.get(get(), :prepare_result) do
        fun when is_function(fun, 2) ->
          fun.(actor, params)

        nil ->
          {:ok,
           %{
             "provider" => params["provider"],
             "owner_principal" => actor,
             "sender_open_id" => "U0OWNER",
             "sender_name" => "Lin",
             "target_type" => params["target_type"],
             "target_id" => params["target_id"],
             "target_label" => "#ops",
             "target_label_verified" => true,
             "recipient" => params["recipient"],
             "reply_to_message_id" => params["reply_to_message_id"],
             "reply_in_thread" => params["reply_in_thread"] == true,
             "text" => params["text"],
             "content_sha256" => "sha256_stub_123",
             "attribution_applied" => false,
             "attribution_text" => nil,
             "allowlisted" => Map.get(get(), :allowlisted, false),
             "workspace_id" => "ws_1",
             "workspace_kind" => "standard",
             "workspace_binding_version" => 1,
             "org_id" => nil
           }}

        other ->
          other
      end
    end

    @impl true
    def execute_send(_t, _g, _actor, _spec) do
      Map.get(get(), :execute_result, {:ok, %{"message_id" => "1734160555.000100"}})
    end

    @impl true
    def record_declined(_t, _g, _actor, _spec), do: :ok
  end

  setup do
    prev_port = SystemsRuntime.get_env(:salix_agent, :personal_im_send_mod)
    prev_enabled = SystemsRuntime.get_env(:salix_agent, :personal_im_send_enabled)
    prev_mcp_provider = SystemsRuntime.get_env(:salix_agent, :mcp_provider_mod)

    SystemsRuntime.put_env(:salix_agent, :personal_im_send_mod, FakePersonalIMPort)
    SystemsRuntime.put_env(:salix_agent, :personal_im_send_enabled, true)
    SystemsRuntime.put_env(:salix_agent, :mcp_provider_mod, Provider)
    FakePersonalIMPort.set(%{})

    on_exit(fn ->
      :persistent_term.erase({FakePersonalIMPort, :cfg})
      :persistent_term.erase({FakePersonalIMPort, :default_owner})

      if prev_port,
        do: SystemsRuntime.put_env(:salix_agent, :personal_im_send_mod, prev_port),
        else: SystemsRuntime.delete_env(:salix_agent, :personal_im_send_mod)

      if is_nil(prev_enabled),
        do: SystemsRuntime.delete_env(:salix_agent, :personal_im_send_enabled),
        else: SystemsRuntime.put_env(:salix_agent, :personal_im_send_enabled, prev_enabled)

      if prev_mcp_provider,
        do: SystemsRuntime.put_env(:salix_agent, :mcp_provider_mod, prev_mcp_provider),
        else: SystemsRuntime.delete_env(:salix_agent, :mcp_provider_mod)
    end)

    tenant_id = SalixAgent.TestSupport.new_tenant_id()
    group_id = Ids.new_group_id(tenant_id)

    router =
      SalixAgent.TestSupport.create_control_agent_in_group!(tenant_id, group_id, %{
        "role" => "router"
      })

    {:ok, group} = SalixAgent.GroupContext.get(group_id, tenant_id)
    router_conv_id = group["router_conversation_id"] || "cnv1_home"

    binding_id = "mcpb_slack_guard_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    custom_alias = "my-custom-slack"

    tools = [
      %{
        "name" => "slack_read_channel",
        "description" => "Read channel",
        "annotations" => %{"readOnlyHint" => true}
      },
      %{"name" => "slack_send_message", "description" => "Send message"},
      %{"name" => "slack_send_message_draft", "description" => "Draft message"},
      %{"name" => "slack_schedule_message", "description" => "Schedule message"}
    ]

    binding = %{
      "binding_id" => binding_id,
      "tenant_id" => tenant_id,
      "group_id" => group_id,
      "mcp_id" => Builtins.slack_mcp_id(),
      "alias" => custom_alias,
      "target_ref" => "remote:slack",
      "placement" => "server",
      "enabled" => true
    }

    connection = %{
      "binding_id" => binding_id,
      "tenant_id" => tenant_id,
      "group_id" => group_id,
      "mcp_id" => Builtins.slack_mcp_id(),
      "status" => "ready",
      "discovered" => %{"tools" => tools, "resources" => [], "prompts" => []}
    }

    {:ok, _} =
      SalixStore.S3.put(
        SalixStore.Keys.ctl_mcp_group_binding(tenant_id, group_id, binding_id),
        Jason.encode!(binding)
      )

    {:ok, _} =
      SalixStore.S3.put(
        SalixStore.Keys.ctl_mcp_connection(tenant_id, group_id, binding_id),
        Jason.encode!(connection)
      )

    user_id = "usr_lin_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    FakePersonalIMPort.set_default_owner({:ok, "comma_user|" <> user_id})
    session_id = Ids.new_session_id()
    tool_call_id = "tc_mcp_slack_#{SystemsRuntime.Proc.unique_integer([:positive])}"

    origin = %{
      "provider" => "internal",
      "source_actor_type" => "user",
      "conversation_kind" => "user_chat",
      "conversation_id" => router_conv_id,
      "source_message_id" => "msg_1",
      "owner_comma_interaction_v1" => true,
      "principal_ref" => %{"namespace" => "comma_user", "subject_id" => user_id}
    }

    ctx = %{
      agent_id: router["agent_id"],
      session_id: session_id,
      role: "router",
      tool_call_id: tool_call_id,
      acting: {:person, origin, nil},
      trusted_origins: [origin]
    }

    %{
      tenant_id: tenant_id,
      group_id: group_id,
      router_conv_id: router_conv_id,
      user_id: user_id,
      origin: origin,
      agent_id: router["agent_id"],
      binding: binding,
      alias: custom_alias,
      ctx: ctx,
      tool_call_id: tool_call_id,
      scope: %{tenant_id: tenant_id, group_id: group_id}
    }
  end

  test "guarded_tool? matches official Slack MCP by mcp_id regardless of alias and skips read/draft tools",
       %{binding: binding} do
    assert SlackSendGuard.guarded_tool?(binding, "slack_send_message")
    assert SlackSendGuard.guarded_tool?(binding, "slack_schedule_message")
    refute SlackSendGuard.guarded_tool?(binding, "slack_read_channel")
    refute SlackSendGuard.guarded_tool?(binding, "slack_send_message_draft")

    refute SlackSendGuard.guarded_tool?(
             %{binding | "mcp_id" => "mcp1_other"},
             "slack_send_message"
           )
  end

  test "sole-owner allows owner schedule/loop/mixed-batch (card or allowlist direct send), refuses forged/proactive_handoff/external-mixed, and non-sole-owner still requires human_requester_required",
       %{
         agent_id: agent_id,
         alias: alias_name,
         scope: scope,
         binding: binding,
         group_id: group_id,
         router_conv_id: router_conv_id,
         user_id: user_id,
         origin: owner_origin,
         ctx: ctx
       } do
    alias SalixAgent.Principal

    owner_principal = Principal.encode!({:comma_user, user_id})
    sched_origin = Principal.schedule_origin("sched_guard_1", owner_principal)
    loop_origin = Principal.loop_origin("loop_guard_1", owner_principal)
    assert is_map(sched_origin)
    assert is_map(loop_origin)

    agent_task_origin = %{
      "provider" => "internal",
      "conversation_kind" => "agent_task",
      "source_actor_type" => "agent",
      "agent_group_id" => group_id,
      "conversation_id" => "cnv1_task_guard",
      "source_message_id" => "msg_task_guard"
    }

    unverified_task_origin = %{
      "provider" => "internal",
      "conversation_kind" => "agent_task",
      "source_actor_type" => "agent",
      "agent_group_id" => group_id,
      "conversation_id" => "cnv1_external_task",
      "source_message_id" => "msg_task_ext"
    }

    upstream_never = fn -> flunk("upstream_call_fn must NEVER be called for sole-owner sends") end

    # 1. Sole-owner valid unattended/mixed turns: untrusted -> confirmation card, allowlisted -> direct send
    allowed_contexts = [
      ctx
      |> Map.put(:acting, {:person, sched_origin, nil})
      |> Map.put(:trusted_origins, [sched_origin])
      |> Map.put(:source_message_ids, ["schedule:sched_guard_1:123"]),
      ctx
      |> Map.put(:acting, :none)
      |> Map.put(:trusted_origins, [sched_origin, agent_task_origin])
      |> Map.put(:source_message_ids, ["schedule:sched_guard_1:123", "msg_task_guard"]),
      ctx
      |> Map.put(:acting, {:person, owner_origin, "msg_1"})
      |> Map.put(:trusted_origins, [owner_origin, agent_task_origin])
      |> Map.put(:source_message_ids, ["msg_1", "msg_task_guard"])
    ]

    for turn_ctx <- allowed_contexts do
      FakePersonalIMPort.set(%{allowlisted: false})

      assert {:tool_result, {card_json, events}} =
               SlackSendGuard.call(
                 scope,
                 binding,
                 "slack_send_message",
                 "mcp.#{alias_name}.slack_send_message",
                 %{"channel_id" => "C0OPS1", "message" => "Scheduled check-in"},
                 turn_ctx,
                 upstream_never
               )

      decoded = Jason.decode!(card_json)
      assert decoded["status"] == "running"
      assert Enum.any?(events, &(&1["type"] == "async_tool_call_started"))

      assert {:ok, req} =
               SalixAgent.CapabilityRequests.get(group_id, decoded["request_id"], scope.tenant_id)

      assert req["surface_ref"]["conversation_id"] == router_conv_id

      FakePersonalIMPort.set(%{allowlisted: true})

      assert {:tool_result, sent_json} =
               SlackSendGuard.call(
                 scope,
                 binding,
                 "slack_send_message",
                 "mcp.#{alias_name}.slack_send_message",
                 %{"channel_id" => "C0OPS1", "message" => "Allowlisted scheduled update"},
                 turn_ctx,
                 upstream_never
               )

      sent = Jason.decode!(sent_json)
      assert sent["status"] == "sent"
      assert sent["approval_mode"] == "allowlist"
    end

    # 2. Sole-owner forged schedule (no authority), proactive_handoff: true, and external mixed batch -> direct_owner_required (never upstream)
    forged_schedule_ctx =
      ctx
      |> Map.put(:acting, {:person, %{"provider" => "schedule", "task_schedule" => "cron"}, nil})
      |> Map.put(:trusted_origins, [%{"provider" => "schedule", "task_schedule" => "cron"}])

    handoff_loop_ctx =
      ctx
      |> Map.put(:acting, {:person, Map.put(loop_origin, "proactive_handoff", true), nil})
      |> Map.put(:trusted_origins, [Map.put(loop_origin, "proactive_handoff", true)])

    external_mixed_ctx =
      ctx
      |> Map.put(:trusted_origins, [
        owner_origin,
        %{
          "provider" => "slack",
          "source_actor_type" => "provider_user",
          "principal_ref" => %{"connect_id" => "c1", "subject_id" => "U0EXT"}
        }
      ])

    creatorless_sched_ctx =
      ctx
      |> Map.put(:acting, :none)
      |> Map.put(:trusted_origins, [])
      |> Map.put(:source_message_ids, ["schedule:unattributed"])

    creatorless_mixed_ctx =
      ctx
      |> Map.put(:acting, {:source, agent_task_origin, "msg_task_guard"})
      |> Map.put(:trusted_origins, [agent_task_origin])
      |> Map.put(:source_message_ids, ["schedule:unattributed", "msg_task_guard"])

    unverified_task_ctx =
      ctx
      |> Map.put(:acting, {:source, unverified_task_origin, "msg_task_ext"})
      |> Map.put(:trusted_origins, [unverified_task_origin])
      |> Map.put(:source_message_ids, ["msg_task_ext"])

    for bad_ctx <- [
          forged_schedule_ctx,
          handoff_loop_ctx,
          external_mixed_ctx,
          creatorless_sched_ctx,
          creatorless_mixed_ctx,
          unverified_task_ctx
        ] do
      FakePersonalIMPort.set(%{allowlisted: true})

      assert {:tool_result, {:tool_failure, _json, "direct_owner_required", _, _, []}} =
               SlackSendGuard.call(
                 scope,
                 binding,
                 "slack_send_message",
                 "mcp.#{alias_name}.slack_send_message",
                 %{"channel_id" => "C0OPS1", "message" => "blocked"},
                 bad_ctx,
                 upstream_never
               )
    end

    # 3. Invalid Slack target still fails closed
    assert {:tool_result, {:tool_failure, _json, "invalid_slack_target", _, _, []}} =
             Provider.call_tool(
               agent_id,
               alias_name,
               "slack_send_message",
               %{"channel_id" => "#general", "message" => "hi"},
               ctx
             )

    # 4. Non-sole-owner (multi-owner Swarm: sole_owner_principal -> :none) unattended schedule/loop/no-human -> human_requester_required (never upstream)
    FakePersonalIMPort.set(%{sole_owner_principal: :none})

    for unattended_ctx <- [
          forged_schedule_ctx,
          ctx
          |> Map.put(:acting, {:person, loop_origin, nil})
          |> Map.put(:trusted_origins, [loop_origin]),
          ctx |> Map.put(:acting, :none) |> Map.put(:trusted_origins, [])
        ] do
      assert {:tool_result, {:tool_failure, _json, "human_requester_required", _, _, []}} =
               SlackSendGuard.call(
                 scope,
                 binding,
                 "slack_send_message",
                 "mcp.#{alias_name}.slack_send_message",
                 %{"channel_id" => "C0SWARM", "message" => "unattended swarm"},
                 unattended_ctx,
                 upstream_never
               )
    end

    # 5. No PersonalIMSendPort configured (nil) -> unattended schedule returns human_requester_required
    SystemsRuntime.delete_env(:salix_agent, :personal_im_send_mod)

    assert {:tool_result, {:tool_failure, _json, "human_requester_required", _, _, []}} =
             SlackSendGuard.call(
               scope,
               binding,
               "slack_send_message",
               "mcp.#{alias_name}.slack_send_message",
               %{"channel_id" => "C0SWARM", "message" => "no port unattended"},
               forged_schedule_ctx,
               upstream_never
             )
  end

  test "sole-owner slack_send_message creates confirmation card preserving tool_call_id and operation_id, and flows through Tools.MCP",
       %{alias: alias_name, ctx: ctx, tool_call_id: tool_call_id} do
    op_id = "mcp.#{alias_name}.slack_send_message"

    {content, events} =
      MCPTool.call_dynamic_operation(
        op_id,
        %{"channel_id" => "C0OPS1", "message" => "Ship update"},
        ctx
      )

    decoded = Jason.decode!(content)
    assert decoded["status"] == "running"
    assert decoded["tool_call_id"] == tool_call_id

    started = Enum.find(events, &(&1["type"] == "async_tool_call_started"))
    assert started["tool_call_id"] == tool_call_id
    assert started["tool_name"] == op_id
  end

  test "sole-owner refusals (disabled im_speak, workspace_inactive, target_inactive) NEVER fall back to upstream",
       %{scope: scope, binding: binding, ctx: ctx} do
    for {err, expected_code} <- [
          {:capability_disabled_by_org_policy, "capability_disabled_by_org_policy"},
          {:workspace_inactive, "workspace_inactive"},
          {:target_inactive, "target_inactive"}
        ] do
      FakePersonalIMPort.set(%{prepare_result: fn _a, _p -> {:error, err} end})

      upstream = fn ->
        flunk("upstream_call_fn must NEVER be called on sole-owner refusal #{inspect(err)}")
      end

      assert {:tool_result, {:tool_failure, _json, ^expected_code, _, _, []}} =
               SlackSendGuard.call(
                 scope,
                 binding,
                 "slack_send_message",
                 "mcp.#{binding["alias"]}.slack_send_message",
                 %{"channel_id" => "C0OPS1", "message" => "blocked"},
                 ctx,
                 upstream
               )
    end
  end

  test "sole-owner slack_schedule_message refuses untrusted targets and wraps upstream 504 on trusted targets as unknown_delivery_outcome_do_not_retry",
       %{scope: scope, binding: binding, ctx: ctx} do
    FakePersonalIMPort.set(%{allowlisted: false})

    upstream_never = fn -> flunk("must not schedule untrusted target") end

    assert {:tool_result,
            {:tool_failure, _json, "scheduled_send_requires_trusted_target", _, _, []}} =
             SlackSendGuard.call(
               scope,
               binding,
               "slack_schedule_message",
               "mcp.#{binding["alias"]}.slack_schedule_message",
               %{"channel_id" => "C0UNTRUSTED", "message" => "later"},
               ctx,
               upstream_never
             )

    FakePersonalIMPort.set(%{allowlisted: true})

    upstream_504 = fn -> {:error, {:http_error, 504, [], "Gateway Timeout"}} end

    assert {:tool_result,
            {:tool_failure, _json, "unknown_delivery_outcome_do_not_retry", _, msg, []}} =
             SlackSendGuard.call(
               scope,
               binding,
               "slack_schedule_message",
               "mcp.#{binding["alias"]}.slack_schedule_message",
               %{"channel_id" => "C0TRUSTED", "message" => "later"},
               ctx,
               upstream_504
             )

    assert msg =~ "Do NOT resend"
  end

  test "multi-owner (:not_sole_owner) path calls upstream and wraps timeout as unknown_delivery_outcome_do_not_retry",
       %{scope: scope, binding: binding, ctx: ctx} do
    FakePersonalIMPort.set(%{
      sole_owner_principal: :none,
      prepare_result: fn _a, _p -> {:error, :not_sole_owner} end
    })

    assert {:ok, %{"status" => "completed", "content" => "ok"}} =
             SlackSendGuard.call(
               scope,
               binding,
               "slack_send_message",
               "mcp.#{binding["alias"]}.slack_send_message",
               %{"channel_id" => "C0SWARM", "message" => "swarm hello"},
               ctx,
               fn -> {:ok, %{"status" => "completed", "content" => "ok"}} end
             )

    assert {:tool_result,
            {:tool_failure, _json, "unknown_delivery_outcome_do_not_retry", _, _, []}} =
             SlackSendGuard.call(
               scope,
               binding,
               "slack_send_message",
               "mcp.#{binding["alias"]}.slack_send_message",
               %{"channel_id" => "C0SWARM", "message" => "swarm timeout"},
               ctx,
               fn -> {:ok, %{"status" => "unavailable", "content" => "request timed out"}} end
             )
  end

  test "multi-owner (:not_sole_owner) path fails closed when recipient is specified but no Slack token is resolvable",
       %{scope: scope, binding: binding, ctx: ctx} do
    FakePersonalIMPort.set(%{
      sole_owner_principal: :none,
      prepare_result: fn _a, _p -> {:error, :not_sole_owner} end
    })

    upstream_never = fn ->
      flunk("upstream_call_fn must NOT be called when recipient cannot be verified")
    end

    assert {:tool_result,
            {:tool_failure, _json, "target_verification_unavailable", "user_reportable", _, []}} =
             SlackSendGuard.call(
               scope,
               binding,
               "slack_send_message",
               "mcp.#{binding["alias"]}.slack_send_message",
               %{
                 "channel_id" => "U0ALICE",
                 "message" => "hi",
                 "recipient" => "alice@acme.test"
               },
               ctx,
               upstream_never
             )
  end

  defmodule FakeMCPGatewayPlug do
    @moduledoc false
    use Agent
    import Plug.Conn

    def start_link(_ \\ []),
      do: Agent.start_link(fn -> %{mode: :ok, post_count: 0} end, name: __MODULE__)

    def set_mode(mode), do: Agent.update(__MODULE__, &%{&1 | mode: mode, post_count: 0})
    def post_count, do: Agent.get(__MODULE__, & &1.post_count)

    def init(opts), do: opts

    def call(conn, _opts) do
      {:ok, raw, conn} = read_body(conn, length: 1_000_000)
      decoded = if raw == "", do: %{}, else: Jason.decode!(raw)
      current_mode = Agent.get(__MODULE__, & &1.mode)

      case decoded["method"] do
        "initialize" ->
          if current_mode == :init_504 do
            send_resp(conn, 504, "Gateway Timeout")
          else
            conn
            |> put_resp_content_type("application/json")
            |> send_resp(
              200,
              Jason.encode!(%{
                "jsonrpc" => "2.0",
                "id" => decoded["id"],
                "result" => %{
                  "protocolVersion" => "2025-03-26",
                  "capabilities" => %{"tools" => %{}},
                  "serverInfo" => %{"name" => "fake-slack-mcp", "version" => "1.0.0"}
                }
              })
            )
          end

        "notifications/initialized" ->
          send_resp(conn, 202, "")

        "tools/call" ->
          mode =
            Agent.get_and_update(__MODULE__, fn state ->
              {state.mode, %{state | post_count: state.post_count + 1}}
            end)

          case mode do
            :http_504 ->
              send_resp(conn, 504, "Gateway Timeout")

            :http_503 ->
              send_resp(conn, 503, "Service Unavailable")

            :http_400 ->
              send_resp(conn, 400, "Bad Request")

            :bad_response ->
              conn
              |> put_resp_content_type("application/json")
              |> send_resp(200, "{}")

            :empty_body ->
              conn
              |> put_resp_content_type("application/json")
              |> send_resp(200, "")

            :truncated_json ->
              conn
              |> put_resp_content_type("application/json")
              |> send_resp(200, "{invalid")

            :jsonrpc_internal_error ->
              conn
              |> put_resp_content_type("application/json")
              |> send_resp(
                200,
                Jason.encode!(%{
                  "jsonrpc" => "2.0",
                  "id" => decoded["id"],
                  "error" => %{"code" => -32_603, "message" => "upstream timed out"}
                })
              )

            :jsonrpc_invalid_params ->
              conn
              |> put_resp_content_type("application/json")
              |> send_resp(
                200,
                Jason.encode!(%{
                  "jsonrpc" => "2.0",
                  "id" => decoded["id"],
                  "error" => %{"code" => -32_602, "message" => "Invalid params: channel_id"}
                })
              )

            :is_error_opaque ->
              conn
              |> put_resp_content_type("application/json")
              |> send_resp(
                200,
                Jason.encode!(%{
                  "jsonrpc" => "2.0",
                  "id" => decoded["id"],
                  "result" => %{
                    "isError" => true,
                    "content" => [%{"type" => "text", "text" => "upstream connection lost"}]
                  }
                })
              )

            {:disconnect_in_flight, notify_pid} ->
              send(notify_pid, {:in_flight_tool_call, self()})

              receive do
                :release -> :ok
              end

              conn
              |> put_resp_content_type("application/json")
              |> send_resp(
                200,
                Jason.encode!(%{
                  "jsonrpc" => "2.0",
                  "id" => decoded["id"],
                  "result" => %{
                    "content" => [%{"type" => "text", "text" => "sent"}],
                    "isError" => false
                  }
                })
              )

            :ok ->
              conn
              |> put_resp_content_type("application/json")
              |> send_resp(
                200,
                Jason.encode!(%{
                  "jsonrpc" => "2.0",
                  "id" => decoded["id"],
                  "result" => %{
                    "content" => [%{"type" => "text", "text" => "sent"}],
                    "isError" => false
                  }
                })
              )
          end

        _other ->
          send_resp(
            conn,
            200,
            Jason.encode!(%{"jsonrpc" => "2.0", "id" => decoded["id"], "result" => %{}})
          )
      end
    end
  end

  test "real Gateway.call_tool over Bandit: HTTP 504 and 503 become unknown_delivery_outcome_do_not_retry with 1 POST; HTTP 400 does not",
       %{tenant_id: tenant_id, group_id: group_id, scope: scope, ctx: ctx} do
    prev_allow_private = SystemsRuntime.get_env(:salix_mcp, :allow_private_http_targets)
    SystemsRuntime.put_env(:salix_mcp, :allow_private_http_targets, true)

    on_exit(fn ->
      if is_nil(prev_allow_private),
        do: SystemsRuntime.delete_env(:salix_mcp, :allow_private_http_targets),
        else: SystemsRuntime.put_env(:salix_mcp, :allow_private_http_targets, prev_allow_private)
    end)

    start_supervised!(FakeMCPGatewayPlug)

    server_pid =
      start_supervised!(
        {Bandit, plug: FakeMCPGatewayPlug, port: 0, ip: {127, 0, 0, 1}, startup_log: false}
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(server_pid)

    mcp_id = Builtins.slack_mcp_id()
    binding_id = "mcpb_bandit_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    remote_url = "http://127.0.0.1:#{port}/mcp"

    definition = %{
      "mcp_id" => mcp_id,
      "tenant_id" => tenant_id,
      "name" => "Fake Slack MCP",
      "server_metadata" => %{
        "remotes" => [
          %{
            "target_ref" => "remote:slack-bandit",
            "transport" => "streamable_http",
            "url" => remote_url
          }
        ]
      }
    }

    binding = %{
      "binding_id" => binding_id,
      "tenant_id" => tenant_id,
      "group_id" => group_id,
      "mcp_id" => mcp_id,
      "alias" => "slack-bandit",
      "target_ref" => "remote:slack-bandit",
      "placement" => "server",
      "enabled" => true
    }

    connection = %{
      "binding_id" => binding_id,
      "tenant_id" => tenant_id,
      "group_id" => group_id,
      "mcp_id" => mcp_id,
      "status" => "ready",
      "discovered" => %{
        "tools" => [%{"name" => "slack_send_message", "description" => "Send"}],
        "resources" => [],
        "prompts" => []
      }
    }

    {:ok, _} =
      SalixStore.S3.put(
        SalixStore.Keys.ctl_mcp_definition(tenant_id, mcp_id),
        Jason.encode!(definition)
      )

    {:ok, _} =
      SalixStore.S3.put(
        SalixStore.Keys.ctl_mcp_group_binding(tenant_id, group_id, binding_id),
        Jason.encode!(binding)
      )

    {:ok, _} =
      SalixStore.S3.put(
        SalixStore.Keys.ctl_mcp_connection(tenant_id, group_id, binding_id),
        Jason.encode!(connection)
      )

    FakePersonalIMPort.set(%{
      sole_owner_principal: :none,
      prepare_result: fn _a, _p -> {:error, :not_sole_owner} end
    })

    gateway_call = fn ->
      SalixMCP.Gateway.call_tool(
        tenant_id,
        group_id,
        binding_id,
        "slack_send_message",
        %{"channel_id" => "C0BANDIT", "message" => "hello"},
        agent_id: ctx.agent_id,
        session_id: ctx.session_id,
        tool_call_id: ctx.tool_call_id
      )
    end

    # 1. HTTP 504 -> unknown_delivery_outcome_do_not_retry, exactly 1 POST
    FakeMCPGatewayPlug.set_mode(:http_504)

    assert {:tool_result,
            {:tool_failure, _json, "unknown_delivery_outcome_do_not_retry", _, _, []}} =
             SlackSendGuard.call(
               scope,
               binding,
               "slack_send_message",
               "mcp.slack-bandit.slack_send_message",
               %{"channel_id" => "C0BANDIT", "message" => "hello"},
               ctx,
               gateway_call
             )

    assert FakeMCPGatewayPlug.post_count() == 1

    # Reset connection status to ready for next call
    {:ok, _} =
      SalixStore.S3.put(
        SalixStore.Keys.ctl_mcp_connection(tenant_id, group_id, binding_id),
        Jason.encode!(connection)
      )

    # 2. HTTP 503 -> unknown_delivery_outcome_do_not_retry, exactly 1 POST
    FakeMCPGatewayPlug.set_mode(:http_503)

    assert {:tool_result,
            {:tool_failure, _json, "unknown_delivery_outcome_do_not_retry", _, _, []}} =
             SlackSendGuard.call(
               scope,
               binding,
               "slack_send_message",
               "mcp.slack-bandit.slack_send_message",
               %{"channel_id" => "C0BANDIT", "message" => "hello"},
               ctx,
               gateway_call
             )

    assert FakeMCPGatewayPlug.post_count() == 1

    # Reset connection status to ready
    {:ok, _} =
      SalixStore.S3.put(
        SalixStore.Keys.ctl_mcp_connection(tenant_id, group_id, binding_id),
        Jason.encode!(connection)
      )

    # 3. Deterministic HTTP 400 -> NOT misclassified as unknown_delivery_outcome_do_not_retry
    FakeMCPGatewayPlug.set_mode(:http_400)

    assert {:ok, %{"status" => "protocol_error"} = resp_400} =
             SlackSendGuard.call(
               scope,
               binding,
               "slack_send_message",
               "mcp.slack-bandit.slack_send_message",
               %{"channel_id" => "C0BANDIT", "message" => "hello"},
               ctx,
               gateway_call
             )

    refute resp_400["ambiguous_delivery"] == true
    assert FakeMCPGatewayPlug.post_count() == 1

    # 4. R2 P1-1: tools/call returns HTTP 200 empty {} (:bad_response) -> unknown_delivery_outcome_do_not_retry
    {:ok, _} =
      SalixStore.S3.put(
        SalixStore.Keys.ctl_mcp_connection(tenant_id, group_id, binding_id),
        Jason.encode!(connection)
      )

    FakeMCPGatewayPlug.set_mode(:bad_response)

    assert {:tool_result,
            {:tool_failure, _json, "unknown_delivery_outcome_do_not_retry", _, _, []}} =
             SlackSendGuard.call(
               scope,
               binding,
               "slack_send_message",
               "mcp.slack-bandit.slack_send_message",
               %{"channel_id" => "C0BANDIT", "message" => "hello"},
               ctx,
               gateway_call
             )

    assert FakeMCPGatewayPlug.post_count() == 1

    # 4b. R3 P1-1: tools/call returns HTTP 200 empty body "" or truncated JSON "{invalid"
    # -> unknown_delivery_outcome_do_not_retry for both slack_send_message and slack_schedule_message
    for mode <- [:empty_body, :truncated_json],
        tool_name <- ["slack_send_message", "slack_schedule_message"] do
      {:ok, _} =
        SalixStore.S3.put(
          SalixStore.Keys.ctl_mcp_connection(tenant_id, group_id, binding_id),
          Jason.encode!(connection)
        )

      FakeMCPGatewayPlug.set_mode(mode)

      assert {:tool_result,
              {:tool_failure, _json, "unknown_delivery_outcome_do_not_retry", _, _, []}} =
               SlackSendGuard.call(
                 scope,
                 binding,
                 tool_name,
                 "mcp.slack-bandit.#{tool_name}",
                 %{"channel_id" => "C0BANDIT", "message" => "hello"},
                 ctx,
                 fn ->
                   SalixMCP.Gateway.call_tool(
                     tenant_id,
                     group_id,
                     binding_id,
                     tool_name,
                     %{"channel_id" => "C0BANDIT", "message" => "hello"},
                     agent_id: ctx.agent_id,
                     session_id: ctx.session_id,
                     tool_call_id: ctx.tool_call_id
                   )
                 end
               )

      assert FakeMCPGatewayPlug.post_count() == 1
    end

    # 4c. R4 invariant 1: JSON-RPC -32603 (internal error / upstream timeout) -> unknown_delivery_outcome_do_not_retry;
    # JSON-RPC -32602 (Invalid params, pre-execution rejection) -> ambiguous_delivery: false (not unknown)
    for tool_name <- ["slack_send_message", "slack_schedule_message"] do
      {:ok, _} =
        SalixStore.S3.put(
          SalixStore.Keys.ctl_mcp_connection(tenant_id, group_id, binding_id),
          Jason.encode!(connection)
        )

      FakeMCPGatewayPlug.set_mode(:jsonrpc_internal_error)

      assert {:tool_result,
              {:tool_failure, _json, "unknown_delivery_outcome_do_not_retry", _, _, []}} =
               SlackSendGuard.call(
                 scope,
                 binding,
                 tool_name,
                 "mcp.slack-bandit.#{tool_name}",
                 %{"channel_id" => "C0BANDIT", "message" => "hello"},
                 ctx,
                 fn ->
                   SalixMCP.Gateway.call_tool(
                     tenant_id,
                     group_id,
                     binding_id,
                     tool_name,
                     %{"channel_id" => "C0BANDIT", "message" => "hello"},
                     agent_id: ctx.agent_id,
                     session_id: ctx.session_id,
                     tool_call_id: ctx.tool_call_id
                   )
                 end
               )

      assert FakeMCPGatewayPlug.post_count() == 1

      {:ok, _} =
        SalixStore.S3.put(
          SalixStore.Keys.ctl_mcp_connection(tenant_id, group_id, binding_id),
          Jason.encode!(connection)
        )

      FakeMCPGatewayPlug.set_mode(:jsonrpc_invalid_params)

      assert {:ok, %{"ambiguous_delivery" => false}} =
               SlackSendGuard.call(
                 scope,
                 binding,
                 tool_name,
                 "mcp.slack-bandit.#{tool_name}",
                 %{"channel_id" => "C0BANDIT", "message" => "hello"},
                 ctx,
                 fn ->
                   SalixMCP.Gateway.call_tool(
                     tenant_id,
                     group_id,
                     binding_id,
                     tool_name,
                     %{"channel_id" => "C0BANDIT", "message" => "hello"},
                     agent_id: ctx.agent_id,
                     session_id: ctx.session_id,
                     tool_call_id: ctx.tool_call_id
                   )
                 end
               )

      assert FakeMCPGatewayPlug.post_count() == 1
    end

    # 4d. R5 Contrast A: HTTP 200 result with isError: true and opaque text (no keywords)
    # -> unknown_delivery_outcome_do_not_retry for both slack_send_message and slack_schedule_message
    for tool_name <- ["slack_send_message", "slack_schedule_message"] do
      {:ok, _} =
        SalixStore.S3.put(
          SalixStore.Keys.ctl_mcp_connection(tenant_id, group_id, binding_id),
          Jason.encode!(connection)
        )

      FakeMCPGatewayPlug.set_mode(:is_error_opaque)

      assert {:tool_result,
              {:tool_failure, _json, "unknown_delivery_outcome_do_not_retry", _, _, []}} =
               SlackSendGuard.call(
                 scope,
                 binding,
                 tool_name,
                 "mcp.slack-bandit.#{tool_name}",
                 %{"channel_id" => "C0BANDIT", "message" => "opaque error"},
                 ctx,
                 fn ->
                   SalixMCP.Gateway.call_tool(
                     tenant_id,
                     group_id,
                     binding_id,
                     tool_name,
                     %{"channel_id" => "C0BANDIT", "message" => "opaque error"},
                     agent_id: ctx.agent_id,
                     session_id: ctx.session_id,
                     tool_call_id: ctx.tool_call_id
                   )
                 end
               )

      assert FakeMCPGatewayPlug.post_count() == 1
    end

    # 4e. R5 Contrast B: Connection stopped in-flight after tools/call dispatched (:disconnected)
    # -> unknown_delivery_outcome_do_not_retry for both slack_send_message and slack_schedule_message
    for tool_name <- ["slack_send_message", "slack_schedule_message"] do
      {:ok, _} =
        SalixStore.S3.put(
          SalixStore.Keys.ctl_mcp_connection(tenant_id, group_id, binding_id),
          Jason.encode!(connection)
        )

      parent = self()
      FakeMCPGatewayPlug.set_mode({:disconnect_in_flight, parent})

      task =
        SystemsRuntime.Task.async(fn ->
          SlackSendGuard.call(
            scope,
            binding,
            tool_name,
            "mcp.slack-bandit.#{tool_name}",
            %{"channel_id" => "C0BANDIT", "message" => "in-flight disconnect"},
            ctx,
            fn ->
              SalixMCP.Gateway.call_tool(
                tenant_id,
                group_id,
                binding_id,
                tool_name,
                %{"channel_id" => "C0BANDIT", "message" => "in-flight disconnect"},
                agent_id: ctx.agent_id,
                session_id: ctx.session_id,
                tool_call_id: ctx.tool_call_id
              )
            end
          )
        end)

      plug_pid =
        receive do
          {:in_flight_tool_call, pid} -> pid
        end

      assert FakeMCPGatewayPlug.post_count() == 1

      [{conn_pid, _}] =
        SystemsRuntime.Registry.lookup(
          SalixMCP.ConnectionRegistry,
          {binding["group_id"], binding["binding_id"]}
        )

      assert :ok =
               SystemsRuntime.DynamicSupervisor.terminate_child(
                 SalixMCP.ConnectionSupervisor,
                 conn_pid
               )

      send(plug_pid, :release)

      assert {:tool_result,
              {:tool_failure, _json, "unknown_delivery_outcome_do_not_retry", _, _, []}} =
               SystemsRuntime.Task.await(task, :infinity)

      assert FakeMCPGatewayPlug.post_count() == 1
    end

    # 5. R2 P1-1: initialize returns HTTP 504 (0 tools/call sent) -> NOT unknown_delivery_outcome_do_not_retry
    SalixMCP.Connection.stop(binding)

    {:ok, _} =
      SalixStore.S3.put(
        SalixStore.Keys.ctl_mcp_connection(tenant_id, group_id, binding_id),
        Jason.encode!(connection)
      )

    FakeMCPGatewayPlug.set_mode(:init_504)

    for tool_name <- ["slack_send_message", "slack_schedule_message"] do
      {:ok, _} =
        SalixStore.S3.put(
          SalixStore.Keys.ctl_mcp_connection(tenant_id, group_id, binding_id),
          Jason.encode!(connection)
        )

      assert {:ok, %{"status" => "protocol_error", "ambiguous_delivery" => false}} =
               SlackSendGuard.call(
                 scope,
                 binding,
                 tool_name,
                 "mcp.slack-bandit.#{tool_name}",
                 %{"channel_id" => "C0BANDIT", "message" => "init fail"},
                 ctx,
                 fn ->
                   SalixMCP.Gateway.call_tool(
                     tenant_id,
                     group_id,
                     binding_id,
                     tool_name,
                     %{"channel_id" => "C0BANDIT", "message" => "init fail"},
                     agent_id: ctx.agent_id,
                     session_id: ctx.session_id,
                     tool_call_id: ctx.tool_call_id
                   )
                 end
               )

      assert FakeMCPGatewayPlug.post_count() == 0
    end
  end

  test "fails closed when Slack token lookup raises even if recipient is absent", %{
    binding: binding,
    ctx: ctx
  } do
    FakePersonalIMPort.set(%{
      sole_owner_principal: :none,
      prepare_result: fn _a, _p -> {:error, :not_sole_owner} end
    })

    result =
      SlackSendGuard.call(
        %{},
        binding,
        "slack_send_message",
        "mcp.my-custom-slack.slack_send_message",
        %{"channel_id" => "C0OPS", "message" => "hello"},
        ctx,
        fn -> raise("upstream must not be called") end
      )

    assert {:tool_result,
            {:tool_failure, _json, "target_verification_unavailable", "user_reportable", _, []}} =
             result
  end

  defmodule TimeoutCredentialResolver do
    @behaviour SalixMCP.Credentials

    @impl true
    def resolve(_binding), do: {:error, :timeout}

    @impl true
    def resolve_remote_headers(_definition, _binding), do: {:error, :timeout}
  end

  test "fails closed when Slack credential lookup returns {:error, :timeout} even if recipient is absent",
       %{
         scope: scope,
         binding: binding,
         ctx: ctx
       } do
    prev_resolver = SystemsRuntime.get_env(:salix_mcp, :credential_resolver_mod)
    SystemsRuntime.put_env(:salix_mcp, :credential_resolver_mod, TimeoutCredentialResolver)

    on_exit(fn ->
      if is_nil(prev_resolver),
        do: SystemsRuntime.delete_env(:salix_mcp, :credential_resolver_mod),
        else: SystemsRuntime.put_env(:salix_mcp, :credential_resolver_mod, prev_resolver)
    end)

    FakePersonalIMPort.set(%{
      sole_owner_principal: :none,
      prepare_result: fn _a, _p -> {:error, :not_sole_owner} end
    })

    binding_with_oauth = Map.put(binding, "oauth_binding_refs", %{"slack" => "slack-member"})

    result =
      SlackSendGuard.call(
        scope,
        binding_with_oauth,
        "slack_send_message",
        "mcp.my-custom-slack.slack_send_message",
        %{"channel_id" => "C0OPS", "message" => "hello"},
        ctx,
        fn -> raise("upstream must not be called") end
      )

    assert {:tool_result,
            {:tool_failure, _json, "target_verification_unavailable", "user_reportable", _, []}} =
             result
  end

  defmodule MissingOAuthCredentialResolver do
    @behaviour SalixMCP.Credentials

    @impl true
    def resolve(_binding), do: {:error, {:missing_oauth, "slack OAuth is not connected"}}

    @impl true
    def resolve_remote_headers(_definition, _binding),
      do: {:error, {:reauthorization_required, "remote MCP OAuth requires reauthorization"}}
  end

  test "treats missing OAuth / reauthorization errors as :none rather than token_lookup_failed",
       %{
         scope: scope,
         binding: binding,
         ctx: ctx
       } do
    prev_resolver = SystemsRuntime.get_env(:salix_mcp, :credential_resolver_mod)
    SystemsRuntime.put_env(:salix_mcp, :credential_resolver_mod, MissingOAuthCredentialResolver)

    on_exit(fn ->
      if is_nil(prev_resolver),
        do: SystemsRuntime.delete_env(:salix_mcp, :credential_resolver_mod),
        else: SystemsRuntime.put_env(:salix_mcp, :credential_resolver_mod, prev_resolver)
    end)

    FakePersonalIMPort.set(%{
      sole_owner_principal: :none,
      prepare_result: fn _a, _p -> {:error, :not_sole_owner} end
    })

    binding_with_oauth = Map.put(binding, "oauth_binding_refs", %{"slack" => "slack-member"})

    # Without recipient: does not shadow sign-in guidance with target_verification_unavailable.
    assert {:ok, %{"status" => "completed"}} =
             SlackSendGuard.call(
               scope,
               binding_with_oauth,
               "slack_send_message",
               "mcp.my-custom-slack.slack_send_message",
               %{"channel_id" => "C0OPS", "message" => "hello"},
               ctx,
               fn -> {:ok, %{"status" => "completed"}} end
             )

    # With recipient: still refuses to send when token is absent.
    assert {:tool_result,
            {:tool_failure, _json, "target_verification_unavailable", "user_reportable", _, []}} =
             SlackSendGuard.call(
               scope,
               binding_with_oauth,
               "slack_send_message",
               "mcp.my-custom-slack.slack_send_message",
               %{"channel_id" => "C0OPS", "message" => "hello", "recipient" => "U0PEER"},
               ctx,
               fn -> raise("upstream must not be called") end
             )
  end

  test "personal WS passes slack send/schedule directly without hijack",
       %{scope: scope, binding: binding, origin: owner_origin, user_id: user_id, ctx: ctx} do
    alias SalixAgent.Principal

    FakePersonalIMPort.set(%{policy_mode: :personal})
    owner_principal = Principal.encode!({:comma_user, user_id})
    sched_origin = Principal.schedule_origin("sched_p_slack", owner_principal)
    station_origin = Principal.station_origin("dev_p_1", {:comma_user, user_id})

    wechat_origin = %{
      "provider" => "wechat",
      "source_actor_type" => "provider_user",
      "source_message_id" => "wx_s_1",
      "provider_context" => %{"wechat_id" => "wx_owner"},
      "principal_ref" => %{"connect_id" => "imc1_wx", "subject_id" => "wx_owner"}
    }

    telegram_origin = %{
      "provider" => "telegram",
      "source_actor_type" => "provider_user",
      "source_message_id" => "tg_s_1",
      "provider_context" => %{"chat_type" => "private"},
      "principal_ref" => %{"connect_id" => "imc1_tg", "subject_id" => "tg_owner"}
    }

    allowed_contexts = [
      ctx,
      %{ctx | acting: {:person, wechat_origin, "wx_s_1"}, trusted_origins: [wechat_origin]},
      %{ctx | acting: {:person, telegram_origin, "tg_s_1"}, trusted_origins: [telegram_origin]},
      %{ctx | acting: {:person, sched_origin, nil}, trusted_origins: [sched_origin]},
      %{ctx | acting: {:person, station_origin, nil}, trusted_origins: [station_origin]},
      %{
        ctx
        | role: "worker",
          acting: {:person, wechat_origin, "wx_s_1"},
          trusted_origins: [wechat_origin]
      }
      |> Map.put(:task_conversation_id, "cnv1_task_guard")
    ]

    for tool_name <- ["slack_send_message", "slack_schedule_message"],
        turn_ctx <- allowed_contexts do
      assert {:ok, %{"status" => "completed", "content" => "upstream_ok"}} =
               SlackSendGuard.call(
                 scope,
                 binding,
                 tool_name,
                 "mcp.#{binding["alias"]}.#{tool_name}",
                 %{"channel_id" => "#general", "message" => "Direct upstream"},
                 turn_ctx,
                 fn -> {:ok, %{"status" => "completed", "content" => "upstream_ok"}} end
               )
    end

    # Ambiguous upstream 504 is still caught by invoke_upstream_guarded.
    assert {:tool_result,
            {:tool_failure, _json, "unknown_delivery_outcome_do_not_retry", _, _, []}} =
             SlackSendGuard.call(
               scope,
               binding,
               "slack_send_message",
               "mcp.#{binding["alias"]}.slack_send_message",
               %{"channel_id" => "C0OPS", "message" => "Direct timeout"},
               ctx,
               fn -> {:error, {:http_error, 504, [], "Gateway Timeout"}} end
             )

    # Blocked origins still refuse without calling upstream.
    upstream_never = fn -> flunk("upstream_call_fn must NOT be called for blocked origin") end

    foreign_origin = %{
      owner_origin
      | "principal_ref" => %{"namespace" => "comma_user", "subject_id" => "usr_other"}
    }

    handoff_origin = Map.put(owner_origin, "proactive_handoff", true)

    channel_origin = %{
      "provider" => "slack",
      "source_actor_type" => "provider_user",
      "provider_context" => %{"channel_type" => "channel"},
      "principal_ref" => %{"connect_id" => "imc1_sl", "subject_id" => "sl_stranger"}
    }

    stranger_tg_dm = %{
      "provider" => "telegram",
      "source_actor_type" => "provider_user",
      "provider_context" => %{"chat_type" => "private"},
      "principal_ref" => %{"connect_id" => "imc1_tg", "subject_id" => "tg_stranger"}
    }

    owner_tg_no_chat_type = %{
      "provider" => "telegram",
      "source_actor_type" => "provider_user",
      "principal_ref" => %{"connect_id" => "imc1_tg", "subject_id" => "tg_owner"}
    }

    for bad_ctx <- [
          %{ctx | acting: :unnamed, trusted_origins: [owner_origin]},
          %{ctx | acting: :none, trusted_origins: []},
          %{ctx | acting: {:person, foreign_origin, nil}, trusted_origins: [foreign_origin]},
          %{ctx | acting: {:person, handoff_origin, nil}, trusted_origins: [handoff_origin]},
          %{ctx | acting: {:person, channel_origin, nil}, trusted_origins: [channel_origin]},
          %{ctx | acting: {:person, stranger_tg_dm, nil}, trusted_origins: [stranger_tg_dm]},
          %{
            ctx
            | acting: {:person, owner_tg_no_chat_type, nil},
              trusted_origins: [owner_tg_no_chat_type]
          },
          Map.put(ctx, :task_conversation_id, "cnv1_task_collab")
        ] do
      assert {:tool_result, {:tool_failure, _json, _code, _, _, []}} =
               SlackSendGuard.call(
                 scope,
                 binding,
                 "slack_send_message",
                 "mcp.#{binding["alias"]}.slack_send_message",
                 %{"channel_id" => "C0OPS", "message" => "Blocked"},
                 bad_ctx,
                 upstream_never
               )
    end
  end
end
