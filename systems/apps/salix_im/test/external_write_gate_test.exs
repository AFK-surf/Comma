defmodule SalixIM.ExternalWriteGateTest do
  @moduledoc """
  Deterministic behavior tests for `SalixIM.ExternalWriteGate` and its
  enforcement seam inside `SalixIM.Provider.call_external/6`.
  """

  use SystemsClock.Case, async: false
  use SystemsClock.Test, scope: ["Elixir.Salix"]

  alias SalixIM.{ExternalWriteGate, Provider}
  alias SalixIM.TestSupport.{BanditServer, ProviderFixture}

  import SalixIM.TestSupport.ProviderFixture, only: [seed_connect: 4]

  @blocked_error "automated or unaddressed turn cannot post to an external/shared chat or external user without explicit human approval; notify an internal owner or ask for approval in an internal channel instead"

  defp base_scope(group_id \\ "grp_ewg_1") do
    %{
      tenant_id: "ten_ewg_1",
      group_id: group_id,
      agent_id: "agt_ewg_1",
      agent: %{"role" => "router"}
    }
  end

  defp slack_connect do
    %{
      "provider" => "slack",
      "connect_id" => "con_slack_1",
      "group_id" => "grp_ewg_1",
      "tenant_id" => "ten_ewg_1",
      "workspace_id" => "T_INTERNAL",
      "bot_token" => "xoxb-test"
    }
  end

  defp lark_suite_connect(provider) do
    %{
      "provider" => provider,
      "connect_id" => "con_#{provider}_1",
      "group_id" => "grp_ewg_1",
      "tenant_id" => "ten_ewg_1",
      "tenant_key" => "tk_internal"
    }
  end

  defp ordinary_group, do: %{"group_id" => "grp_ewg_1", "operator" => false}
  defp operator_group, do: %{"group_id" => "grp_ewg_1", "operator" => true}

  describe "authorize_outbound/6 unit boundaries" do
    test "Loop wake writing to Slack external shared channel is blocked" do
      result =
        ExternalWriteGate.authorize_outbound(
          base_scope(),
          slack_connect(),
          "slack",
          "slack.post_channel_message",
          %{"channel" => "C_EXT_SHARED", "text" => "automated update"},
          group: ordinary_group(),
          tool_context: %{"loop_id" => "loop_123"},
          fetch_channel: fn ->
            %{
              "id" => "C_EXT_SHARED",
              "is_channel" => true,
              "is_ext_shared" => true,
              "is_shared" => true,
              "is_org_shared" => false,
              "num_members" => 40
            }
          end
        )

      assert result == {:error, @blocked_error}
    end

    test "Schedule wake writing to 5-member Slack channel with a guest is blocked" do
      result =
        ExternalWriteGate.authorize_outbound(
          base_scope(),
          slack_connect(),
          "slack",
          "slack.post_channel_message",
          %{"channel" => "C_SMALL_GUEST", "text" => "daily reminder"},
          group: ordinary_group(),
          tool_context: %{
            "acting" => %{
              "kind" => "person",
              "origin" => %{"provider" => "schedule"},
              "source_message_id" => "schedule:sch_1:1700000000"
            }
          },
          fetch_channel: fn ->
            %{
              "id" => "C_SMALL_GUEST",
              "is_channel" => true,
              "is_ext_shared" => false,
              "is_shared" => false,
              "is_org_shared" => false,
              "num_members" => 5
            }
          end,
          fetch_members: fn -> {:ok, ["U1", "U2", "U3", "U4", "U_GUEST"]} end,
          lookup_user: fn
            "U_GUEST" -> :external
            _ -> :internal
          end
        )

      assert result == {:error, @blocked_error}
    end

    test "Unaddressed Group Triage writing to Feishu and Lark external chats is blocked on both, internal chats allowed" do
      for provider <- ["feishu", "lark"] do
        triage_ctx = %{
          "source_message_ids" => ["im_provider:#{provider}:con_#{provider}_1:triage:batch_9"]
        }

        assert {:error, @blocked_error} ==
                 ExternalWriteGate.authorize_outbound(
                   base_scope(),
                   lark_suite_connect(provider),
                   provider,
                   "#{provider}.send_message",
                   %{"chat_id" => "oc_ext_1", "text" => "unaddressed reply"},
                   group: ordinary_group(),
                   tool_context: triage_ctx,
                   fetch_chat: fn -> {:ok, %{"chat_id" => "oc_ext_1", "external" => true}} end
                 )

        assert :ok ==
                 ExternalWriteGate.authorize_outbound(
                   base_scope(),
                   lark_suite_connect(provider),
                   provider,
                   "#{provider}.send_message",
                   %{"chat_id" => "oc_int_1", "text" => "internal reply"},
                   group: ordinary_group(),
                   tool_context: triage_ctx,
                   fetch_chat: fn -> {:ok, %{"chat_id" => "oc_int_1", "external" => false}} end
                 )
      end
    end

    test "real AgentDeliveryPayload provider_context app_authored and triage_contains_app block external Slack DM and shared channel" do
      for provider_context <- [
            %{"connect_id" => "con_slack_1", "channel_id" => "C1", "app_authored" => "true"},
            %{"connect_id" => "con_slack_1", "channel_id" => "C1", "app_authored" => true},
            %{
              "connect_id" => "con_slack_1",
              "channel_id" => "C1",
              "triage_contains_app" => "true"
            }
          ] do
        ctx = %{
          "acting" => %{
            "kind" => "source",
            "origin" => %{
              "provider" => "slack",
              "provider_context" => provider_context
            },
            "source_message_id" => "im_provider:slack:con_slack_1:C1:1700.1"
          }
        }

        assert {:error, @blocked_error} ==
                 ExternalWriteGate.authorize_outbound(
                   base_scope(),
                   slack_connect(),
                   "slack",
                   "slack.send_dm",
                   %{"user_id" => "U_EXT", "text" => "hi"},
                   group: ordinary_group(),
                   tool_context: ctx,
                   lookup_user: fn "U_EXT" -> :external end
                 )

        assert {:error, @blocked_error} ==
                 ExternalWriteGate.authorize_outbound(
                   base_scope(),
                   slack_connect(),
                   "slack",
                   "slack.post_channel_message",
                   %{"channel" => "C_EXT_SHARED", "text" => "hi"},
                   group: ordinary_group(),
                   tool_context: ctx,
                   fetch_channel: fn ->
                     %{
                       "id" => "C_EXT_SHARED",
                       "is_channel" => true,
                       "is_ext_shared" => true,
                       "is_shared" => true,
                       "is_org_shared" => false
                     }
                   end
                 )
      end
    end

    test "real ConversationDelivery Scheduled Task origin blocks external Slack channel and allows >20-member internal #general" do
      scheduled_task_origin = %{
        "provider" => "internal",
        "source_actor_type" => "system",
        "task_schedule" => %{"schedule_id" => "ts_1", "scheduled_for" => 1_700_000_000}
      }

      ctx = %{
        "acting" => %{
          "kind" => "person",
          "origin" => scheduled_task_origin,
          "source_message_id" => "cnv_task_msg_1"
        },
        "trusted_origins" => [scheduled_task_origin]
      }

      assert {:error, @blocked_error} ==
               ExternalWriteGate.authorize_outbound(
                 base_scope(),
                 slack_connect(),
                 "slack",
                 "slack.post_channel_message",
                 %{"channel" => "C_EXT_SHARED", "text" => "scheduled report"},
                 group: ordinary_group(),
                 tool_context: ctx,
                 fetch_channel: fn ->
                   %{
                     "id" => "C_EXT_SHARED",
                     "is_channel" => true,
                     "is_ext_shared" => true,
                     "is_shared" => true,
                     "is_org_shared" => false
                   }
                 end
               )

      assert :ok ==
               ExternalWriteGate.authorize_outbound(
                 base_scope(),
                 slack_connect(),
                 "slack",
                 "slack.post_channel_message",
                 %{"channel" => "C_GENERAL", "text" => "scheduled report"},
                 group: ordinary_group(),
                 tool_context: ctx,
                 fetch_channel: fn ->
                   %{
                     "id" => "C_GENERAL",
                     "is_channel" => true,
                     "is_ext_shared" => false,
                     "is_shared" => false,
                     "is_org_shared" => false,
                     "num_members" => 25
                   }
                 end
               )
    end

    test "real ConversationDelivery Group Triage Worker origin blocks external Slack channel" do
      triage_worker_origin = %{
        "provider" => "internal",
        "group_triage" => %{"provider" => "slack", "channel_id" => "C_EXT"}
      }

      ctx = %{
        "acting" => %{
          "kind" => "source",
          "origin" => triage_worker_origin,
          "source_message_id" => "cnv_triage_worker_msg_1"
        },
        "trusted_origins" => [triage_worker_origin]
      }

      assert {:error, @blocked_error} ==
               ExternalWriteGate.authorize_outbound(
                 base_scope(),
                 slack_connect(),
                 "slack",
                 "slack.post_channel_message",
                 %{"channel" => "C_EXT", "text" => "triage worker output"},
                 group: ordinary_group(),
                 tool_context: ctx,
                 fetch_channel: fn ->
                   %{
                     "id" => "C_EXT",
                     "is_channel" => true,
                     "is_ext_shared" => true,
                     "is_shared" => true,
                     "is_org_shared" => false
                   }
                 end
               )
    end

    test "normal human-initiated Worker reply (internal origin without task_schedule or group_triage) passes with zero audience calls" do
      owner = SystemsRuntime.Proc.self()

      human_worker_origin = %{
        "provider" => "internal",
        "task_schedule" => nil,
        "group_triage" => nil
      }

      ctx = %{
        "acting" => %{
          "kind" => "person",
          "origin" => human_worker_origin,
          "source_message_id" => "cnv_human_task_msg_1"
        },
        "trusted_origins" => [human_worker_origin]
      }

      assert :ok ==
               ExternalWriteGate.authorize_outbound(
                 base_scope(),
                 slack_connect(),
                 "slack",
                 "slack.post_channel_message",
                 %{"channel" => "C_EXT_SHARED", "text" => "requested update"},
                 group: ordinary_group(),
                 tool_context: ctx,
                 fetch_channel: fn ->
                   SystemsRuntime.Proc.send(owner, :unexpected_audience_call)
                   nil
                 end
               )

      refute_received :unexpected_audience_call
    end

    test "Schedule wake writing to unshared 25-member internal Slack channel (#general) is allowed" do
      owner = SystemsRuntime.Proc.self()

      assert :ok ==
               ExternalWriteGate.authorize_outbound(
                 base_scope(),
                 slack_connect(),
                 "slack",
                 "slack.post_channel_message",
                 %{"channel" => "C_GENERAL", "text" => "daily digest"},
                 group: ordinary_group(),
                 tool_context: %{
                   "source_message_ids" => ["task-schedule:ts_1:1700000000"]
                 },
                 fetch_channel: fn ->
                   %{
                     "id" => "C_GENERAL",
                     "is_channel" => true,
                     "is_ext_shared" => false,
                     "is_shared" => false,
                     "is_org_shared" => false,
                     "num_members" => 25
                   }
                 end,
                 fetch_members: fn ->
                   SystemsRuntime.Proc.send(owner, :unexpected_members_scan)
                   {:ok, []}
                 end
               )

      refute_received :unexpected_members_scan

      # When num_members is omitted, >20 members returned by conversations.members still passes.
      assert :ok ==
               ExternalWriteGate.authorize_outbound(
                 base_scope(),
                 slack_connect(),
                 "slack",
                 "slack.post_channel_message",
                 %{"channel" => "C_GENERAL", "text" => "daily digest"},
                 group: ordinary_group(),
                 tool_context: %{"loop_id" => "loop_digest"},
                 fetch_channel: fn ->
                   %{
                     "id" => "C_GENERAL",
                     "is_channel" => true,
                     "is_ext_shared" => false,
                     "is_shared" => false,
                     "is_org_shared" => false
                   }
                 end,
                 fetch_members: fn _limit -> :incomplete end
               )
    end

    test "Direct human @mention writing to Slack Connect external shared channel (#support) is allowed with zero audience calls" do
      owner = SystemsRuntime.Proc.self()

      human_ctx = %{
        "acting" => %{
          "kind" => "person",
          "origin" => %{
            "provider" => "slack",
            "provider_context" => %{"connect_id" => "con_slack_1", "channel_id" => "C_SUPPORT"}
          },
          "source_message_id" => "im_provider:slack:con_slack_1:C_SUPPORT:1700.1"
        },
        "source_message_ids" => ["im_provider:slack:con_slack_1:C_SUPPORT:1700.1"]
      }

      assert :ok ==
               ExternalWriteGate.authorize_outbound(
                 base_scope(),
                 slack_connect(),
                 "slack",
                 "slack.reply_message",
                 %{"channel" => "C_SUPPORT", "thread_ts" => "1700.1", "text" => "Sure!"},
                 group: ordinary_group(),
                 tool_context: human_ctx,
                 fetch_channel: fn ->
                   SystemsRuntime.Proc.send(owner, :unexpected_audience_call)
                   nil
                 end
               )

      refute_received :unexpected_audience_call
    end

    test "Loop/Schedule calling read-only APIs passes with zero audience API calls" do
      owner = SystemsRuntime.Proc.self()

      for {provider, api, connect} <- [
            {"slack", "slack.get_channel_history", slack_connect()},
            {"feishu", "feishu.get_chat_history", lark_suite_connect("feishu")},
            {"lark", "lark.get_chat_history", lark_suite_connect("lark")}
          ] do
        assert :ok ==
                 ExternalWriteGate.authorize_outbound(
                   base_scope(),
                   connect,
                   provider,
                   api,
                   %{"channel" => "C_EXT", "chat_id" => "oc_ext"},
                   group: ordinary_group(),
                   tool_context: %{"loop_id" => "loop_read"},
                   fetch_channel: fn ->
                     SystemsRuntime.Proc.send(owner, :unexpected_audience_call)
                     nil
                   end,
                   fetch_chat: fn ->
                     SystemsRuntime.Proc.send(owner, :unexpected_audience_call)
                     :error
                   end
                 )
      end

      refute_received :unexpected_audience_call
    end

    test "Operator Group bypasses ExternalWriteGate without duplicate audience calls" do
      owner = SystemsRuntime.Proc.self()

      assert :ok ==
               ExternalWriteGate.authorize_outbound(
                 base_scope(),
                 slack_connect(),
                 "slack",
                 "slack.post_channel_message",
                 %{"channel" => "C_EXT", "text" => "hi"},
                 group: operator_group(),
                 tool_context: %{"loop_id" => "loop_op"},
                 fetch_channel: fn ->
                   SystemsRuntime.Proc.send(owner, :unexpected_audience_call)
                   nil
                 end
               )

      refute_received :unexpected_audience_call
    end

    test "Other external IM providers fail closed on automated turns and pass with empty context" do
      tg_connect = %{"provider" => "telegram", "connect_id" => "con_tg_1"}

      assert {:error, @blocked_error} ==
               ExternalWriteGate.authorize_outbound(
                 base_scope(),
                 tg_connect,
                 "telegram",
                 "telegram.send_message",
                 %{"chat_id" => "-100123", "text" => "hi"},
                 group: ordinary_group(),
                 tool_context: %{"loop_id" => "loop_tg"}
               )

      assert :ok ==
               ExternalWriteGate.authorize_outbound(
                 base_scope(),
                 tg_connect,
                 "telegram",
                 "telegram.send_message",
                 %{"chat_id" => "-100123", "text" => "hi"},
                 group: ordinary_group(),
                 tool_context: %{}
               )
    end
  end

  describe "Provider.call_api/4 integration" do
    setup do
      {:ok, setup_ctx} = ProviderFixture.native_setup()
      tenant = Keyword.fetch!(setup_ctx, :tenant)
      group = Keyword.fetch!(setup_ctx, :group_id)
      router_agent = Keyword.fetch!(setup_ctx, :agent_id)

      {:ok, agent_pid} =
        SystemsRuntime.Agent.start_link(fn -> %{posts: [], info_calls: 0} end)

      plug = fn conn, _opts ->
        {:ok, raw_body, conn} = Plug.Conn.read_body(conn)
        params = URI.decode_query(raw_body)

        case conn.request_path do
          "/conversations.info" ->
            SystemsRuntime.Agent.update(agent_pid, &%{&1 | info_calls: &1.info_calls + 1})

            channel =
              case params["channel"] do
                "C_EXT_SHARED" ->
                  %{
                    "id" => "C_EXT_SHARED",
                    "is_channel" => true,
                    "is_ext_shared" => true,
                    "is_shared" => true,
                    "is_org_shared" => false
                  }

                "C_GENERAL" ->
                  %{
                    "id" => "C_GENERAL",
                    "is_channel" => true,
                    "is_ext_shared" => false,
                    "is_shared" => false,
                    "is_org_shared" => false,
                    "num_members" => 25
                  }
              end

            conn
            |> Plug.Conn.put_resp_content_type("application/json")
            |> Plug.Conn.send_resp(200, Jason.encode!(%{"ok" => true, "channel" => channel}))

          "/chat.postMessage" ->
            SystemsRuntime.Agent.update(agent_pid, &%{&1 | posts: [params | &1.posts]})

            conn
            |> Plug.Conn.put_resp_content_type("application/json")
            |> Plug.Conn.send_resp(
              200,
              Jason.encode!(%{
                "ok" => true,
                "ts" => "1700000001.000100",
                "channel" => params["channel"]
              })
            )

          other ->
            conn
            |> Plug.Conn.put_resp_content_type("application/json")
            |> Plug.Conn.send_resp(
              200,
              Jason.encode!(%{"ok" => false, "error" => "unmocked:#{other}"})
            )
        end
      end

      base_url = BanditServer.serve_plug!(plug)
      SystemsRuntime.put_env(:salix_im, :slack_api_base_url, base_url)

      connect =
        seed_connect(group, "con-ewg-slack", "slack", %{
          "tenant_id" => tenant,
          "workspace_id" => "T_EWG",
          "bot_token" => "xoxb-ewg-test"
        })

      {:ok, router_agent: router_agent, connect_id: connect["connect_id"], spy: agent_pid}
    end

    test "blocks automated Loop post to Slack Connect channel and allows direct human @mention and large internal #general",
         %{router_agent: router_agent, connect_id: connect_id, spy: spy} do
      assert {:error, @blocked_error} ==
               Provider.call_api(router_agent, "slack", "slack.post_channel_message", %{
                 "connect_id" => connect_id,
                 "params" => %{"channel" => "C_EXT_SHARED", "text" => "loop broadcast"},
                 "tool_context" => %{"loop_id" => "loop_e2e_1"}
               })

      assert SystemsRuntime.Agent.get(spy, & &1.posts) == []

      assert {:ok, %{"ts" => _}} =
               Provider.call_api(router_agent, "slack", "slack.post_channel_message", %{
                 "connect_id" => connect_id,
                 "params" => %{"channel" => "C_GENERAL", "text" => "daily digest"},
                 "tool_context" => %{"loop_id" => "loop_e2e_1"}
               })

      human_ctx = %{
        "acting" => %{
          "kind" => "person",
          "origin" => %{
            "provider" => "slack",
            "provider_context" => %{"connect_id" => connect_id, "channel_id" => "C_EXT_SHARED"}
          },
          "source_message_id" => "im_provider:slack:#{connect_id}:C_EXT_SHARED:1700.1"
        }
      }

      assert {:ok, %{"ts" => _}} =
               Provider.call_api(router_agent, "slack", "slack.post_channel_message", %{
                 "connect_id" => connect_id,
                 "params" => %{"channel" => "C_EXT_SHARED", "text" => "human answer"},
                 "tool_context" => human_ctx
               })

      assert length(SystemsRuntime.Agent.get(spy, & &1.posts)) == 2
    end

    test "allows human Comma DM in a mixed batch with a schedule origin (0 audience calls) while still blocking when acting is the schedule origin",
         %{router_agent: router_agent, connect_id: connect_id, spy: spy} do
      human_internal_origin = %{
        "provider" => "internal",
        "conversation_kind" => "user_chat",
        "source_actor_type" => "user"
      }

      schedule_origin = %{
        "provider" => "schedule",
        "source_actor_type" => "system"
      }

      mixed_human_ctx = %{
        "acting" => %{
          "kind" => "person",
          "origin" => human_internal_origin,
          "source_message_id" => "cnv_human_dm_1"
        },
        "trusted_origins" => [human_internal_origin, schedule_origin],
        "source_message_ids" => ["cnv_human_dm_1", "schedule:sched_mixed_1:1700000000"]
      }

      assert {:ok, %{"ts" => _}} =
               Provider.call_api(router_agent, "slack", "slack.post_channel_message", %{
                 "connect_id" => connect_id,
                 "params" => %{"channel" => "C_EXT_SHARED", "text" => "human mixed-batch reply"},
                 "tool_context" => mixed_human_ctx
               })

      assert SystemsRuntime.Agent.get(spy, & &1.info_calls) == 0
      assert length(SystemsRuntime.Agent.get(spy, & &1.posts)) == 1

      mixed_schedule_ctx = %{
        "acting" => %{
          "kind" => "source",
          "origin" => schedule_origin,
          "source_message_id" => "schedule:sched_mixed_1:1700000000"
        },
        "trusted_origins" => [human_internal_origin, schedule_origin],
        "source_message_ids" => ["cnv_human_dm_1", "schedule:sched_mixed_1:1700000000"]
      }

      assert {:error, @blocked_error} ==
               Provider.call_api(router_agent, "slack", "slack.post_channel_message", %{
                 "connect_id" => connect_id,
                 "params" => %{"channel" => "C_EXT_SHARED", "text" => "schedule mixed-batch post"},
                 "tool_context" => mixed_schedule_ctx
               })

      assert SystemsRuntime.Agent.get(spy, & &1.info_calls) == 1
      assert length(SystemsRuntime.Agent.get(spy, & &1.posts)) == 1
    end
  end
end
