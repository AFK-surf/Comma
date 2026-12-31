defmodule SalixIM.ControlCommandSchedulesTest do
  @moduledoc """
  Read-only `schedules` control command: parsing, full-Swarm aggregation,
  fail-closed privacy redaction, prompt zero-leakage, archived-agent &
  widget_archived filtering, dashboard URL fault isolation, partial degradation,
  truncation, and cross-provider delivery.
  """
  use SystemsClock.Case, async: false

  alias SalixIM.{ControlCommand, Conversations, ConversationServer, RouterConversationInput}
  alias SalixIM.Provider.QQ.Menu
  alias SalixIM.TestSupport.BanditServer
  alias SalixStore.{CasRecord, Ids, Keys}

  defmodule MockSlack do
    use Agent
    import Plug.Conn

    def start_link(_ \\ []), do: Agent.start_link(fn -> [] end, name: __MODULE__)

    def last_text do
      Agent.get(__MODULE__, & &1)
      |> Enum.reverse()
      |> Enum.filter(&(&1.method == "chat.postMessage"))
      |> List.last()
      |> case do
        %{params: %{"text" => text}} -> text
        _ -> nil
      end
    end

    def init(opts), do: opts

    def call(conn, _opts) do
      {:ok, raw, conn} = read_body(conn)

      case conn.path_info do
        ["api", method] ->
          req = %{method: method, params: URI.decode_query(raw)}
          Agent.update(__MODULE__, &[req | &1])

          conn
          |> put_resp_content_type("application/json")
          |> send_resp(200, Jason.encode!(%{"ok" => true, "channel" => "C1", "ts" => "1.1"}))

        _ ->
          send_resp(conn, 404, "")
      end
    end
  end

  defmodule StubGroupSchedules do
    @behaviour SalixIM.Ports.GroupSchedules
    use Agent

    def start_link(_ \\ []),
      do:
        Agent.start_link(
          fn -> %{schedules: {:ok, []}, loops: {:ok, []}, calls: []} end,
          name: __MODULE__
        )

    def set(schedules_res, loops_res) do
      Agent.update(__MODULE__, &%{&1 | schedules: schedules_res, loops: loops_res})
    end

    def calls, do: Agent.get(__MODULE__, &Enum.reverse(&1.calls))

    @impl true
    def list_schedules(agent_ids, group_id) do
      Agent.update(__MODULE__, fn s ->
        %{s | calls: [{:list_schedules, agent_ids, group_id} | s.calls]}
      end)

      Agent.get(__MODULE__, & &1.schedules)
    end

    @impl true
    def list_loops(agent_ids, group_id) do
      Agent.update(__MODULE__, fn s ->
        %{s | calls: [{:list_loops, agent_ids, group_id} | s.calls]}
      end)

      Agent.get(__MODULE__, & &1.loops)
    end
  end

  defmodule StubOrganizations do
    @behaviour SalixIM.Ports.Organizations
    use Agent

    def start_link(_ \\ []), do: Agent.start_link(fn -> nil end, name: __MODULE__)

    def set_url(url), do: Agent.update(__MODULE__, fn _ -> url end)

    @impl true
    def organization_name(_tenant_id), do: "Acme Robotics"

    @impl true
    def schedules_url(_group_id) do
      case Agent.get(__MODULE__, & &1) do
        {:raise, msg} -> raise msg
        {:exit, reason} -> exit(reason)
        other -> other
      end
    end
  end

  describe "parse/1" do
    test "parses schedules with optional whitespace and rejects extra arguments" do
      assert {:ok, :schedules} = ControlCommand.parse("<salix-command>schedules</salix-command>")

      assert {:ok, :schedules} =
               ControlCommand.parse("  <salix-command>\n  SCHEDULES \n</salix-command>  ")

      assert {:error, {:bad_argument, "schedules"}} =
               ControlCommand.parse("<salix-command>schedules all</salix-command>")
    end
  end

  describe "QQ menu integration" do
    test "help_text lists /schedules and validate reserves schedules" do
      text = Menu.help_text(%{}, "group")
      assert text =~ "/schedules"

      assert {:error, reason} =
               Menu.validate([
                 %{
                   "name" => "schedules",
                   "description" => "custom",
                   "prompt" => "p",
                   "scope" => "all"
                 }
               ])

      assert reason =~ "control command"
    end
  end

  describe "execution and fail-closed redaction" do
    setup do
      SalixAgent.TestSupport.stop_all_agents()

      previous = %{
        s3: SystemsRuntime.get_env(:salix_store, :s3_backend),
        api: SystemsRuntime.get_env(:salix_im, :slack_api_base_url),
        group_schedules: SystemsRuntime.get_env(:salix_im, :group_schedules_mod),
        organizations: SystemsRuntime.get_env(:salix_im, :organizations),
        execution: SystemsRuntime.get_env(:salix_im, :control_command_execution)
      }

      SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
      start_supervised!(SalixStore.S3.Fake)
      SalixAgent.TestSupport.configure_control_fixtures!()

      start_supervised!(MockSlack)
      start_supervised!(StubGroupSchedules)
      start_supervised!(StubOrganizations)

      SystemsRuntime.put_env(:salix_im, :group_schedules_mod, StubGroupSchedules)
      SystemsRuntime.put_env(:salix_im, :organizations, StubOrganizations)
      SystemsRuntime.put_env(:salix_im, :control_command_execution, :sync)

      slack_base = BanditServer.serve_shared_plug!(MockSlack)
      SystemsRuntime.put_env(:salix_im, :slack_api_base_url, "#{slack_base}/api")

      on_exit(fn ->
        SalixAgent.TestSupport.stop_all_agents()
        restore(:salix_store, :s3_backend, previous.s3)
        restore(:salix_im, :slack_api_base_url, previous.api)
        restore(:salix_im, :group_schedules_mod, previous.group_schedules)
        restore(:salix_im, :organizations, previous.organizations)
        restore(:salix_im, :control_command_execution, previous.execution)
      end)

      tenant = SalixAgent.TestSupport.new_tenant_id()
      group_id = Ids.new_group_id(tenant)
      router_id = Ids.new_agent_id(group_id)
      worker_id = Ids.new_agent_id(group_id)
      archived_agent_id = Ids.new_agent_id(group_id)

      router =
        SalixAgent.TestSupport.create_control_agent!(router_id, %{
          "tenant_id" => tenant,
          "group_id" => group_id,
          "name" => "Router",
          "role" => "router"
        })

      worker =
        SalixAgent.TestSupport.create_control_agent!(worker_id, %{
          "tenant_id" => tenant,
          "group_id" => group_id,
          "name" => "Worker",
          "role" => "worker"
        })

      {:ok, _group} =
        CasRecord.update(Keys.ctl_group(group_id), fn rec ->
          Map.put(rec, "router_agent_id", router["agent_id"])
        end)

      now = SystemsClock.system_time(:millisecond)

      {:ok, _} =
        CasRecord.create(Keys.ctl_im_connect(group_id, "sl-1"), %{
          "tenant_id" => tenant,
          "group_id" => group_id,
          "connect_id" => "sl-1",
          "provider" => "slack",
          "workspace_id" => "T1",
          "bot_user_id" => "Ubot",
          "bot_token" => "xoxb-test",
          "inbound_agent_id" => router_id,
          "oauth_completed_at" => 1,
          "created_at" => now,
          "updated_at" => now
        })

      %{
        tenant: tenant,
        group_id: group_id,
        router_id: router_id,
        worker_id: worker_id,
        archived_agent_id: archived_agent_id,
        router_heartbeat_id: router["heartbeat_schedule_id"],
        worker_heartbeat_id: worker["heartbeat_schedule_id"],
        slack_meta: %{
          "provider" => "slack",
          "connect_id" => "sl-1",
          "channel_id" => "C1",
          "thread_ts" => "100.1",
          "source_message_id" => "slack:sl-1:100.2"
        }
      }
    end

    test "localizes schedule and loop states without exposing unknown codes", ctx do
      schedules = [%{"id" => "s", "agent_id" => ctx.router_id, "status" => "future_status"}]

      loops =
        for state <- ~w(active paused pending failed) do
          %{
            "loop_id" => state,
            "agent_id" => ctx.router_id,
            "kind" => "agent",
            "origin_chat" => %{"private" => false},
            "status" => state
          }
        end

      StubGroupSchedules.set({:ok, schedules}, {:ok, loops})
      reply = ControlCommand.Schedules.render(ctx.group_id, ctx.router_id, locale: "zh-CN")
      for label <- ~w(运行中 已暂停 待启动 失败 状态未知), do: assert(reply =~ " · #{label}")
      refute reply =~ ~r/[a-z]/

      english = ControlCommand.Schedules.render(ctx.group_id, ctx.router_id)
      for label <- ~w(active paused pending failed unknown), do: assert(english =~ " · #{label}")
    end

    test "lists full-Swarm public schedules and Task Loops, never falls back to prompt text, and strictly redacts private/unknown/archived items",
         ctx do
      {:ok, task_conv} =
        ConversationServer.create_group_conversation(ctx.group_id, %{
          "kind" => "agent_task",
          "title" => "Canary <Health> & Status",
          "participant_ids" => [ctx.router_id, ctx.worker_id]
        })

      task_id = task_conv["conversation_id"]
      t1 = DateTime.to_unix(~U[2026-12-30 09:00:00Z], :millisecond)
      t2 = DateTime.to_unix(~U[2026-12-30 10:30:00Z], :millisecond)
      t3 = DateTime.to_unix(~U[2026-12-30 11:00:00Z], :millisecond)
      t_secret = DateTime.to_unix(~U[2026-12-30 08:15:00Z], :millisecond)

      StubOrganizations.set_url("https://app.example.com/orgs/acme/projects/proj-1/schedules")

      StubGroupSchedules.set(
        {:ok,
         [
           # Heartbeat — must be filtered out completely
           %{
             "id" => ctx.router_heartbeat_id,
             "agent_id" => ctx.router_id,
             "kind" => "heartbeat",
             "name" => "Router Heartbeat",
             "interval_minutes" => 5,
             "status" => "active",
             "next_fire_at" => t1
           },
           # Untitled public shared-channel schedule — MUST NOT leak prompt body, multiline text, URLs, or webhook targets
           %{
             "id" => "sch1_public_chat_untitled",
             "agent_id" => ctx.router_id,
             "receiver" => "agent",
             "session_id" => "ses1_router",
             "name" => nil,
             "prompt" =>
               "SYNTHETIC_PROMPT_LINE1 https://hooks.example.com/webhook/abc\nSYNTHETIC_PROMPT_LINE2 deliver to ops@example.com",
             "cron" => "0 9 * * 1-5",
             "timezone" => "UTC",
             "status" => "active",
             "origin_chat" => %{"private" => false},
             "next_fire_at" => t2
           },
           # Public Task schedule (resolves Task title and escapes Slack chars)
           %{
             "id" => "sch1_task_pub",
             "receiver" => "task",
             "payload" => %{"conversation_id" => task_id, "agent_group_id" => ctx.group_id},
             "interval_minutes" => 60,
             "status" => "active",
             "next_fire_at" => t3
           },
           # Public schedule with unsafe URL in name — falls back to generic label
           %{
             "id" => "sch1_unsafe_name",
             "agent_id" => ctx.router_id,
             "receiver" => "agent",
             "name" => "Check https://internal.example.com/ops-secret",
             "interval_minutes" => 30,
             "status" => "paused"
           },
           # Public schedule with bare domain/path in name — falls back to generic label
           %{
             "id" => "sch1_bare_domain_name",
             "agent_id" => ctx.router_id,
             "receiver" => "agent",
             "name" => "Ping hooks.example.com/ops nightly",
             "interval_minutes" => 45,
             "status" => "paused"
           },
           # Public schedule with Unicode control char (U+0085 NEL) — falls back to generic label
           %{
             "id" => "sch1_unicode_ctrl_name",
             "agent_id" => ctx.router_id,
             "receiver" => "agent",
             "name" => "Daily\u0085UNICODE_CTRL_LEAK",
             "interval_minutes" => 50,
             "status" => "paused"
           },
           # Public schedule whose name contains its deliver_to target ID — falls back to generic label
           %{
             "id" => "sch1_deliver_to_leak_name",
             "agent_id" => ctx.router_id,
             "receiver" => "agent",
             "name" => "发给 D0123456789 汇总",
             "deliver_to" => %{"chat_id" => "D0123456789"},
             "interval_minutes" => 55,
             "status" => "paused"
           },
           # Archived & widget_archived schedules — excluded from both public list and private count
           %{
             "id" => "sch1_archived",
             "agent_id" => ctx.worker_id,
             "name" => "Archived Job",
             "interval_minutes" => 30,
             "status" => "paused",
             "paused_by" => "archive"
           },
           %{
             "id" => "sch1_widget_archived",
             "agent_id" => ctx.worker_id,
             "name" => "Widget Grace Job",
             "interval_minutes" => 30,
             "status" => "paused",
             "paused_by" => "widget_archived"
           },
           # Unknown receiver — fail-closed as private
           %{
             "id" => "sch1_unknown_receiver",
             "receiver" => "comma_mail",
             "name" => "SECRET_MAIL_DIGEST",
             "interval_minutes" => 60,
             "status" => "active"
           },
           # Unknown receiver with meeting_preparation map — still fail-closed as private
           %{
             "id" => "sch1_unknown_receiver_meeting",
             "receiver" => "comma_calendar",
             "name" => "SECRET_UNKNOWN_MEETING_PREP",
             "meeting_preparation" => %{"event_id" => "evt_1"},
             "origin_chat" => %{"private" => true},
             "interval_minutes" => 60,
             "status" => "active"
           },
           # Private DM schedule — MUST NOT LEAK ANY FIELD
           %{
             "id" => "sch1_priv_dm",
             "agent_id" => ctx.router_id,
             "receiver" => "agent",
             "session_id" => "ses1_dm",
             "name" => "SECRET_DM_TITLE",
             "prompt" => "SECRET_DM_PROMPT https://secret.example.com/dm",
             "deliver_to" => "SECRET_DELIVER_TO",
             "ifc_creator" => "provider_user|sl-1|U_SECRET_OWNER",
             "interval_minutes" => 15,
             "status" => "active",
             "origin_chat" => %{"private" => true},
             "next_fire_at" => t_secret
           },
           # Unknown-origin chat schedule — fail-closed as private
           %{
             "id" => "sch1_unknown_origin",
             "agent_id" => ctx.router_id,
             "receiver" => "agent",
             "session_id" => "ses1_legacy",
             "name" => "LEGACY_UNKNOWN_CHAT_TITLE",
             "prompt" => "LEGACY_UNKNOWN_PROMPT",
             "interval_minutes" => 20,
             "status" => "active",
             "origin_chat" => nil,
             "next_fire_at" => t_secret
           }
         ]},
        {:ok,
         [
           # Public Task Loop ("Proactive reflection" attached to a Task)
           %{
             "loop_id" => "lop1_task_reflect",
             "kind" => "task",
             "agent_id" => ctx.worker_id,
             "task_conversation_id" => task_id,
             "name" => "Proactive reflection",
             "status" => "active",
             "trigger" => %{"every_minutes" => 120},
             "next_run_at" => t1
           },
           # Event-triggered public agent loop — must render generic "Event-triggered", never raw event string
           %{
             "loop_id" => "lop1_event_pub",
             "kind" => "agent",
             "agent_id" => ctx.router_id,
             "name" => "Release Monitor",
             "status" => "active",
             "trigger" => %{"events" => "RAW_WEBHOOK_EVENT_URL_https://hook.example.com/ev"},
             "origin_chat" => %{"private" => false}
           },
           # Paused loop belonging to an ARCHIVED agent (not in active_agent_ids) — excluded completely
           %{
             "loop_id" => "lop1_archived_agent_paused",
             "kind" => "agent",
             "agent_id" => ctx.archived_agent_id,
             "name" => "ARCHIVED_AGENT_PAUSED_LOOP",
             "status" => "paused",
             "origin_chat" => %{"private" => false}
           },
           # Paused TASK loop belonging to an ARCHIVED agent — excluded from both public list and private count
           %{
             "loop_id" => "lop1_archived_agent_task_paused",
             "kind" => "task",
             "agent_id" => ctx.archived_agent_id,
             "task_conversation_id" => task_id,
             "name" => "ARCHIVED_AGENT_TASK_LOOP",
             "status" => "paused"
           },
           # widget_archived loop — excluded completely
           %{
             "loop_id" => "lop1_widget_archived",
             "kind" => "agent",
             "agent_id" => ctx.router_id,
             "name" => "WIDGET_ARCHIVED_LOOP",
             "status" => "paused",
             "paused_by" => "widget_archived",
             "origin_chat" => %{"private" => false}
           },
           # Proactive personal watch loop — MUST fail-closed as private
           %{
             "loop_id" => "lop1_proactive_priv",
             "kind" => "proactive",
             "agent_id" => ctx.router_id,
             "name" => "SECRET_PROACTIVE_WATCH",
             "status" => "active",
             "trigger" => %{"every_minutes" => 10},
             "origin_chat" => %{"private" => false},
             "next_run_at" => t_secret
           },
           # Private agent loop — MUST fail-closed as private
           %{
             "loop_id" => "lop1_agent_priv",
             "kind" => "agent",
             "agent_id" => ctx.router_id,
             "name" => "SECRET_AGENT_LOOP",
             "status" => "active",
             "trigger" => %{"events" => "SECRET_EVENT"},
             "origin_chat" => %{"private" => true}
           },
           # Unknown-origin agent loop — MUST fail-closed as private
           %{
             "loop_id" => "lop1_agent_unknown",
             "kind" => "agent",
             "agent_id" => ctx.router_id,
             "name" => "SECRET_UNKNOWN_LOOP",
             "status" => "paused",
             "origin_chat" => nil
           },
           # Ended loop — ignored
           %{
             "loop_id" => "lop1_ended",
             "kind" => "task",
             "agent_id" => ctx.worker_id,
             "task_conversation_id" => task_id,
             "name" => "Ended Loop",
             "status" => "ended"
           }
         ]}
      )

      assert {:ok, :command} =
               ControlCommand.intercept(
                 ctx.group_id,
                 "<salix-command>schedules</salix-command>",
                 ctx.slack_meta
               )

      [{:list_schedules, queried_agents, queried_group} | _] = StubGroupSchedules.calls()
      assert queried_group == ctx.group_id
      assert ctx.router_id in queried_agents
      assert ctx.worker_id in queried_agents
      refute ctx.archived_agent_id in queried_agents

      reply = MockSlack.last_text()
      assert is_binary(reply)

      # 8 public items: Proactive reflection, untitled chat schedule ("Scheduled task"),
      # Canary Task schedule, 4 sanitized unsafe-name schedules ("Scheduled task"),
      # Release Monitor ("Event-triggered")
      assert reply =~ "Schedules &amp; Loops (8 public)"

      assert reply =~
               "• Proactive reflection — Every 2 hours · active · next 2026-12-30 09:00 UTC"

      assert reply =~ "• Scheduled task — 0 9 * * 1-5 (UTC) · active · next 2026-12-30 10:30 UTC"

      assert reply =~
               "• Canary &lt;Health&gt; &amp; Status — Every 1 hour · active · next 2026-12-30 11:00 UTC"

      assert reply =~ "• Scheduled task — Every 30 minutes · paused"
      assert reply =~ "• Scheduled task — Every 45 minutes · paused"
      assert reply =~ "• Scheduled task — Every 50 minutes · paused"
      assert reply =~ "• Scheduled task — Every 55 minutes · paused"
      assert reply =~ "• Release Monitor — Event-triggered · active"

      # ZERO leakage of prompt bodies, raw events, unsafe URLs, bare domains, Unicode control chars,
      # deliver_to target IDs, archived/widget_archived, or private/unknown items
      for forbidden <- [
            "SYNTHETIC_PROMPT_LINE1",
            "SYNTHETIC_PROMPT_LINE2",
            "hooks.example.com",
            "ops@example.com",
            "internal.example.com",
            "UNICODE_CTRL_LEAK",
            "D0123456789",
            "RAW_WEBHOOK_EVENT_URL",
            "hook.example.com",
            "Router Heartbeat",
            "Archived Job",
            "Widget Grace Job",
            "ARCHIVED_AGENT_PAUSED_LOOP",
            "ARCHIVED_AGENT_TASK_LOOP",
            "WIDGET_ARCHIVED_LOOP",
            "Ended Loop",
            "SECRET_MAIL_DIGEST",
            "SECRET_UNKNOWN_MEETING_PREP",
            "SECRET_DM_TITLE",
            "SECRET_DM_PROMPT",
            "secret.example.com",
            "SECRET_DELIVER_TO",
            "U_SECRET_OWNER",
            "LEGACY_UNKNOWN_CHAT_TITLE",
            "LEGACY_UNKNOWN_PROMPT",
            "SECRET_PROACTIVE_WATCH",
            "SECRET_AGENT_LOOP",
            "SECRET_EVENT",
            "SECRET_UNKNOWN_LOOP",
            "08:15"
          ] do
        refute reply =~ forbidden
      end

      # Trailing private count (4 schedules + 3 loops = 7) covers both schedules and loops
      assert reply =~
               "7 private schedules/loops hidden — open Schedules in the dashboard to view yours."

      assert reply =~ "Dashboard: https://app.example.com/orgs/acme/projects/proj-1/schedules"
    end

    test "preserves normal titles containing provider or public chat_name while redacting target IDs and private chat_name",
         ctx do
      StubOrganizations.set_url(nil)

      public_deliver_to = %{
        "provider" => "slack",
        "connect_id" => "cnt_1",
        "chat_id" => "C0123456789",
        "chat_name" => "ops",
        "private" => false
      }

      StubGroupSchedules.set(
        {:ok,
         [
           %{
             "id" => "sch1_slack_digest",
             "agent_id" => ctx.router_id,
             "receiver" => "agent",
             "name" => "Daily Slack Digest",
             "deliver_to" => public_deliver_to,
             "interval_minutes" => 60,
             "status" => "paused"
           },
           %{
             "id" => "sch1_ops_digest",
             "agent_id" => ctx.router_id,
             "receiver" => "agent",
             "name" => "Ops Weekly Digest",
             "deliver_to" => public_deliver_to,
             "interval_minutes" => 120,
             "status" => "paused"
           },
           %{
             "id" => "sch1_leak_chat_id",
             "agent_id" => ctx.router_id,
             "receiver" => "agent",
             "name" => "Post to C0123456789",
             "deliver_to" => public_deliver_to,
             "interval_minutes" => 30,
             "status" => "paused"
           },
           %{
             "id" => "sch1_leak_connect_id",
             "agent_id" => ctx.router_id,
             "receiver" => "agent",
             "name" => "Sync via cnt_1",
             "deliver_to" => public_deliver_to,
             "interval_minutes" => 45,
             "status" => "paused"
           },
           %{
             "id" => "sch1_leak_private_chat_name",
             "agent_id" => ctx.router_id,
             "receiver" => "agent",
             "name" => "Notes for exec-dm-secret",
             "deliver_to" => %{
               "provider" => "slack",
               "chat_name" => "exec-dm-secret"
             },
             "interval_minutes" => 90,
             "status" => "paused"
           },
           %{
             "id" => "sch1_leak_spaced_private_chat_name",
             "agent_id" => ctx.router_id,
             "receiver" => "agent",
             "name" => "Weekly Exec  Board",
             "deliver_to" => %{
               "provider" => "slack",
               "chat_name" => "Exec Board"
             },
             "interval_minutes" => 100,
             "status" => "paused"
           },
           %{
             "id" => "sch1_leak_cjk_punct_domain",
             "agent_id" => ctx.router_id,
             "receiver" => "agent",
             "name" => "巡检：hooks.example.com/ops",
             "interval_minutes" => 110,
             "status" => "paused"
           },
           %{
             "id" => "sch1_leak_hyphen_domain",
             "agent_id" => ctx.router_id,
             "receiver" => "agent",
             "name" => "巡检-hooks.example.com/ops",
             "interval_minutes" => 115,
             "status" => "paused"
           },
           %{
             "id" => "sch1_leak_ellipsis_domain",
             "agent_id" => ctx.router_id,
             "receiver" => "agent",
             "name" => "巡检...hooks.example.com/ops",
             "interval_minutes" => 125,
             "status" => "paused"
           },
           %{
             "id" => "sch1_leak_zwsp_target",
             "agent_id" => ctx.router_id,
             "receiver" => "agent",
             "name" => "Weekly Exec Board",
             "deliver_to" => %{
               "provider" => "slack",
               "chat_name" => "Exec\u200B Board"
             },
             "interval_minutes" => 130,
             "status" => "paused"
           },
           %{
             "id" => "sch1_safe_version",
             "agent_id" => ctx.router_id,
             "receiver" => "agent",
             "name" => "Deploy v2.1",
             "deliver_to" => public_deliver_to,
             "interval_minutes" => 135,
             "status" => "paused"
           }
         ]},
        {:ok, []}
      )

      assert {:ok, :command} =
               ControlCommand.intercept(
                 ctx.group_id,
                 "<salix-command>schedules</salix-command>",
                 ctx.slack_meta
               )

      reply = MockSlack.last_text()
      assert reply =~ "Schedules &amp; Loops (11 public)"
      assert reply =~ "• Daily Slack Digest — Every 1 hour · paused"
      assert reply =~ "• Ops Weekly Digest — Every 2 hours · paused"
      assert reply =~ "• Deploy v2.1 — Every 135 minutes · paused"
      assert reply =~ "• Scheduled task — Every 30 minutes · paused"
      assert reply =~ "• Scheduled task — Every 45 minutes · paused"
      assert reply =~ "• Scheduled task — Every 90 minutes · paused"
      assert reply =~ "• Scheduled task — Every 100 minutes · paused"
      assert reply =~ "• Scheduled task — Every 110 minutes · paused"
      assert reply =~ "• Scheduled task — Every 115 minutes · paused"
      assert reply =~ "• Scheduled task — Every 125 minutes · paused"
      assert reply =~ "• Scheduled task — Every 130 minutes · paused"

      for forbidden <- [
            "C0123456789",
            "cnt_1",
            "exec-dm-secret",
            "Exec Board",
            "Exec  Board",
            "hooks.example.com"
          ] do
        refute reply =~ forbidden
      end
    end

    test "degrades gracefully when Loops are unavailable and avoids whole-Swarm empty claim",
         ctx do
      StubOrganizations.set_url(nil)

      StubGroupSchedules.set(
        {:ok,
         [
           %{
             "id" => "sch1_priv_only",
             "agent_id" => ctx.router_id,
             "receiver" => "agent",
             "session_id" => "ses1_dm",
             "name" => "SECRET_DM",
             "interval_minutes" => 60,
             "status" => "active",
             "origin_chat" => %{"private" => true}
           }
         ]},
        {:error, :unavailable}
      )

      assert {:ok, :command} =
               ControlCommand.intercept(
                 ctx.group_id,
                 "<salix-command>schedules</salix-command>",
                 ctx.slack_meta
               )

      reply = MockSlack.last_text()
      assert reply =~ "No public schedules found."
      assert reply =~ "Background Loops could not be read right now."
      assert reply =~ "1 private schedule hidden — open Schedules in the dashboard to view yours."
      refute reply =~ "No public schedules or loops in this Swarm."
      refute reply =~ "SECRET_DM"
      refute reply =~ "Dashboard:"
    end

    test "labels Schedules-only header and hidden count when Loops fail with public Schedules present",
         ctx do
      StubOrganizations.set_url(nil)

      StubGroupSchedules.set(
        {:ok,
         [
           %{
             "id" => "sch1_pub_only",
             "agent_id" => ctx.router_id,
             "receiver" => "agent",
             "name" => "Morning Digest",
             "interval_minutes" => 60,
             "status" => "paused"
           },
           %{
             "id" => "sch1_priv_side",
             "agent_id" => ctx.router_id,
             "receiver" => "agent",
             "session_id" => "ses1_dm",
             "name" => "SECRET_DM",
             "interval_minutes" => 60,
             "status" => "active",
             "origin_chat" => %{"private" => true}
           }
         ]},
        {:error, :unavailable}
      )

      assert {:ok, :command} =
               ControlCommand.intercept(
                 ctx.group_id,
                 "<salix-command>schedules</salix-command>",
                 ctx.slack_meta
               )

      reply = MockSlack.last_text()
      assert reply =~ "Schedules (1 public)"
      assert reply =~ "• Morning Digest — Every 1 hour · paused"
      assert reply =~ "Background Loops could not be read right now."
      assert reply =~ "1 private schedule hidden — open Schedules in the dashboard to view yours."
      refute reply =~ "Schedules &amp; Loops"
      refute reply =~ "SECRET_DM"
    end

    test "labels Background Loops-only header and hidden count when Schedules fail with public Loops present",
         ctx do
      StubOrganizations.set_url(nil)

      StubGroupSchedules.set(
        {:error, :timeout},
        {:ok,
         [
           %{
             "loop_id" => "lop1_pub_only",
             "kind" => "agent",
             "agent_id" => ctx.router_id,
             "name" => "Canary Watch",
             "status" => "active",
             "trigger" => %{"every_minutes" => 30},
             "origin_chat" => %{"private" => false}
           },
           %{
             "loop_id" => "lop1_priv_side",
             "kind" => "agent",
             "agent_id" => ctx.router_id,
             "name" => "SECRET_PRIVATE_LOOP",
             "status" => "active",
             "trigger" => %{"every_minutes" => 15},
             "origin_chat" => %{"private" => true}
           }
         ]}
      )

      assert {:ok, :command} =
               ControlCommand.intercept(
                 ctx.group_id,
                 "<salix-command>schedules</salix-command>",
                 ctx.slack_meta
               )

      reply = MockSlack.last_text()
      assert reply =~ "Background Loops (1 public)"
      assert reply =~ "• Canary Watch — Every 30 minutes · active"
      assert reply =~ "Schedules could not be read right now."
      assert reply =~ "1 private loop hidden — open Schedules in the dashboard to view yours."
      refute reply =~ "Schedules &amp; Loops"
      refute reply =~ "SECRET_PRIVATE_LOOP"
    end

    test "isolates dashboard URL callback exceptions and exits, and rejects invalid dashboard URLs or paths",
         ctx do
      StubGroupSchedules.set(
        {:ok,
         [
           %{
             "id" => "sch1_dash",
             "agent_id" => ctx.router_id,
             "receiver" => "agent",
             "name" => "Nightly Report",
             "interval_minutes" => 1440,
             "status" => "paused"
           }
         ]},
        {:ok, []}
      )

      StubOrganizations.set_url({:raise, "db connection timeout"})

      assert {:ok, :command} =
               ControlCommand.intercept(
                 ctx.group_id,
                 "<salix-command>schedules</salix-command>",
                 ctx.slack_meta
               )

      reply = MockSlack.last_text()
      assert reply =~ "• Nightly Report — Every 1 day · paused"
      refute reply =~ "Dashboard:"

      StubOrganizations.set_url({:exit, :boom})

      assert {:ok, :command} =
               ControlCommand.intercept(
                 ctx.group_id,
                 "<salix-command>schedules</salix-command>",
                 ctx.slack_meta
               )

      reply_exit = MockSlack.last_text()
      assert reply_exit =~ "• Nightly Report — Every 1 day · paused"
      refute reply_exit =~ "Dashboard:"

      StubOrganizations.set_url("https://app.example.com/orgs/acme?leak=1#frag")

      assert {:ok, :command} =
               ControlCommand.intercept(
                 ctx.group_id,
                 "<salix-command>schedules</salix-command>",
                 ctx.slack_meta
               )

      reply2 = MockSlack.last_text()
      assert reply2 =~ "• Nightly Report — Every 1 day · paused"
      refute reply2 =~ "Dashboard:"

      StubOrganizations.set_url("https://app.example.com/settings")

      assert {:ok, :command} =
               ControlCommand.intercept(
                 ctx.group_id,
                 "<salix-command>schedules</salix-command>",
                 ctx.slack_meta
               )

      reply3 = MockSlack.last_text()
      assert reply3 =~ "• Nightly Report — Every 1 day · paused"
      refute reply3 =~ "Dashboard:"
    end

    test "returns unavailable message when both Schedules and Loops fail", ctx do
      StubGroupSchedules.set({:error, :timeout}, {:error, :unavailable})

      assert {:ok, :command} =
               ControlCommand.intercept(
                 ctx.group_id,
                 "<salix-command>schedules</salix-command>",
                 ctx.slack_meta
               )

      reply = MockSlack.last_text()
      assert reply == "Schedules are unavailable right now."
    end

    test "returns empty state when Swarm has no schedules or loops", ctx do
      StubGroupSchedules.set({:ok, []}, {:ok, []})

      assert {:ok, :command} =
               ControlCommand.intercept(
                 ctx.group_id,
                 "<salix-command>schedules</salix-command>",
                 ctx.slack_meta
               )

      assert MockSlack.last_text() == "No active schedules or loops in this Swarm."
    end

    test "truncates at 25 public items with overflow count and sorts nil next-fire last", ctx do
      base_ms = DateTime.to_unix(~U[2026-12-30 12:00:00Z], :millisecond)

      schedules =
        for i <- 1..30 do
          %{
            "id" => "sch1_item_#{String.pad_leading(Integer.to_string(i), 2, "0")}",
            "agent_id" => ctx.router_id,
            "receiver" => "agent",
            "name" => "Public Job #{i}",
            "interval_minutes" => 60,
            "status" => if(i == 1, do: "paused", else: "active"),
            "next_fire_at" => if(i == 1, do: nil, else: base_ms + (31 - i) * 60_000)
          }
        end

      StubGroupSchedules.set({:ok, schedules}, {:ok, []})

      assert {:ok, :command} =
               ControlCommand.intercept(
                 ctx.group_id,
                 "<salix-command>schedules</salix-command>",
                 ctx.slack_meta
               )

      reply = MockSlack.last_text()
      assert reply =~ "Schedules &amp; Loops (30 public)"
      assert reply =~ "(+5 more in dashboard)"
      assert reply =~ "• Public Job 30 —"
      refute reply =~ "• Public Job 1 —"
    end

    test "extra arguments reply with dedicated usage", ctx do
      assert {:ok, :command} =
               ControlCommand.intercept(
                 ctx.group_id,
                 "<salix-command>schedules extra</salix-command>",
                 ctx.slack_meta
               )

      reply = MockSlack.last_text()
      assert reply =~ "Salix command schedules takes no argument."
      assert reply =~ "• schedules —"
    end

    test "answers schedules inside internal Comma Router chat", ctx do
      StubGroupSchedules.set(
        {:ok,
         [
           %{
             "id" => "sch1_internal",
             "agent_id" => ctx.router_id,
             "receiver" => "agent",
             "name" => "Weekly Digest",
             "interval_minutes" => 60,
             "status" => "paused"
           }
         ]},
        {:ok, []}
      )

      assert {:ok, res} =
               RouterConversationInput.append_user_message(ctx.group_id, %{
                 "client_request_id" => "req-sched-internal-1",
                 "content" => [
                   %{"type" => "text", "text" => "<salix-command>schedules</salix-command>"}
                 ]
               })

      {:ok, messages} =
        Conversations.list_group_conversation_messages(
          ctx.group_id,
          res["conversation_id"],
          limit: 10
        )

      assert Enum.any?(messages, fn msg ->
               msg["delivery_filter"] == %{"participant_ids" => []} and
                 Enum.any?(msg["content"] || [], &(&1["text"] =~ "Weekly Digest"))
             end)
    end
  end

  defp restore(app, key, nil), do: SystemsRuntime.delete_env(app, key)
  defp restore(app, key, value), do: SystemsRuntime.put_env(app, key, value)
end
