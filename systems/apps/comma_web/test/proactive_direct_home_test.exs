defmodule CommaWeb.ProactiveDirectHomeTest do
  use SystemsClock.Case, async: false
  use SalixAgent.TestSupport.Settle, scope: ["Elixir.CommaWeb", "Elixir.Comma"]

  import Comma.WorkspaceTestSupport
  import Ecto.Query

  alias Comma.{Accounts, MemberSourceItems, Recommendations, Repo, TelegramLinks}
  alias Comma.Data.MemberSourceItem
  alias CommaWeb.{HomeMail, ProactiveCheck, ProactiveDirectHome, ProactiveUnreadFallback}

  alias SalixIM.{
    ConversationQuestion,
    ConversationServer,
    Conversations,
    MailInteraction,
    ProviderConnects,
    RouterConversationInput
  }

  alias SalixIM.TestSupport.BanditServer

  defmodule TelegramAPI do
    @moduledoc false
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, _opts) do
      case {conn.method, conn.path_info} do
        {"GET", ["bot" <> _token, "getMe"]} ->
          conn
          |> put_resp_content_type("application/json")
          |> send_resp(
            200,
            Jason.encode!(%{
              "ok" => true,
              "result" => %{
                "id" => 901,
                "is_bot" => true,
                "first_name" => "Comma",
                "username" => "comma_product_bot"
              }
            })
          )

        {"POST", ["bot" <> _token, "sendMessage"]} ->
          {:ok, raw, conn} = read_body(conn)

          SystemsRuntime.Proc.send(
            SystemsRuntime.fetch_env!(:comma_web, :direct_home_test_pid),
            {:telegram_sent, Jason.decode!(raw)}
          )

          conn
          |> put_resp_content_type("application/json")
          |> send_resp(200, Jason.encode!(%{"ok" => true, "result" => %{"message_id" => 88}}))

        _ ->
          send_resp(conn, 404, "{}")
      end
    end
  end

  setup_all do
    unless SystemsRuntime.Proc.whereis(BillingCore.Repo), do: start_supervised!(BillingCore.Repo)
    Ecto.Adapters.SQL.Sandbox.mode(BillingCore.Repo, :manual)
    :ok
  end

  setup do
    comma_owner = CommaWeb.TestRepoSandbox.start_owner!(:transaction)
    billing_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(BillingCore.Repo, shared: true)

    previous =
      for {app, key} <- [
            {:salix_im, :telegram_api_base_url},
            {:comma_web, :direct_home_test_pid},
            {:comma_web, :proactive_direct_home_enabled}
          ],
          do: {app, key, SystemsRuntime.get_env(app, key)}

    on_exit(fn ->
      CommaWeb.TestRepoSandbox.stop_owner(comma_owner)
      Ecto.Adapters.SQL.Sandbox.stop_owner(billing_owner)

      for {app, key, value} <- previous do
        if is_nil(value),
          do: SystemsRuntime.delete_env(app, key),
          else: SystemsRuntime.put_env(app, key, value)
      end
    end)

    if SystemsRuntime.Proc.whereis(SalixStore.S3.Fake),
      do: SalixStore.S3.Fake.reset(),
      else: start_supervised!(SalixStore.S3.Fake)

    Repo.delete_all(from(job in Oban.Job, where: job.queue == "comma_external"))

    SystemsRuntime.put_env(
      :salix_im,
      :telegram_api_base_url,
      BanditServer.serve_shared_plug!(TelegramAPI)
    )

    SystemsRuntime.put_env(:comma_web, :direct_home_test_pid, SystemsRuntime.Proc.self())
    SystemsRuntime.delete_env(:comma_web, :proactive_direct_home_enabled)

    {:ok, user} =
      Accounts.create_user(%{
        "email" => "direct-home-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
      })

    assert :adopted = Accounts.adopt_locale(user["id"], "zh-CN")

    workspace = create_ready_workspace!(user, %{"name" => "Direct Home Test"})
    {:ok, desktop_session} = Accounts.create_session(user["id"], client_kind: "electron")
    assert :ok = Accounts.Sessions.touch_active(desktop_session)

    {:ok, profile} = Recommendations.ensure_runtime_profile(workspace["id"], user["id"])
    daytime_tz = pick_daytime_timezone(SystemsClock.utc_now())
    profile = Repo.update!(Ecto.Changeset.change(profile, timezone: daytime_tz))

    {:ok, workspace, ctx, home} = HomeMail.context(user, %{}, workspace["default_group_id"])
    connect_id = bind_telegram!(workspace, user["id"], "43001")

    %{
      user: user,
      session: desktop_session,
      workspace: workspace,
      profile: profile,
      daytime_tz: daytime_tz,
      ctx: ctx,
      home: home,
      connect_id: connect_id
    }
  end

  describe "unit: shorten_link_label/2 and build/1" do
    test "shortens long titles cleanly and falls back when blank" do
      assert ProactiveDirectHome.shorten_link_label("  Short   title  ", "GitHub") ==
               "Short title"

      long = String.duplicate("a", 60)
      short = ProactiveDirectHome.shorten_link_label(long, "GitHub")
      assert String.length(short) == 48
      assert String.ends_with?(short, "…")

      assert ProactiveDirectHome.shorten_link_label("   ", "Slack") == "Slack"
      assert ProactiveDirectHome.shorten_link_label(nil, nil) == "Source"
    end

    test "builds localized ordinary direct_home with humanized link, Notebook footer, independent question card, and compact router_context" do
      item = %{
        "sourceId" => "src_gh",
        "toolkit" => "github",
        "app" => "GitHub",
        "pool" => "ordinary",
        "decision" => "interrupt",
        "reason" => "zanwei requested your review on PR #7650",
        "relationship" => "review_requested",
        "recipient" => "pengxiao@cue.surf",
        "title" => "Fix <@U123> timeout on proactive check",
        "url" => "https://github.com/AFK-surf/Cue/pull/7650",
        "facts" => %{
          "author" => "zanwei",
          "repo" => "AFK-surf/Cue",
          "userNames" => %{"U123" => "Alice"}
        },
        "assessment" => %{
          "role" => "act",
          "link" => "review_requested",
          "cost" => "PR blocked",
          "reversible" => true
        }
      }

      evidence = %{
        "delivery" => %{"notebook" => "/Comma/Notebook.md"},
        "linked" => [
          %{
            "kind" => "github_pull_request",
            "url" => "https://github.com/AFK-surf/Cue/pull/7650",
            "title" => "Fix timeout",
            "state" => "open",
            "merged" => false
          }
        ],
        "execution" => %{
          "actionable" => true,
          "suggested_actions" => [
            %{
              "kind" => "sandbox_pr",
              "repo" => %{"owner" => "AFK-surf", "name" => "Cue", "pull_request" => 7650}
            }
          ]
        }
      }

      payload =
        ProactiveDirectHome.build(%{
          home: "cnv1_home",
          item: item,
          message: "zanwei 请你评审 PR #7650。",
          evidence: evidence,
          profile: %{locale: "zh-CN", timezone: "Asia/Shanghai"},
          read_recipe: %{"tool" => "recommendation.read", "arguments" => %{}},
          channel: nil,
          continues: nil,
          snapshot_tail_seq: 12
        })

      assert payload["if_no_owner_after_seq"] == 12
      assert payload["require_clean_state"] == true
      assert payload["kind"] == "ordinary"
      assert payload["advise_router"] == false

      [text_block | rest] = payload["content"]
      assert text_block["type"] == "text"
      assert text_block["text"] =~ "zanwei 请你评审 PR #7650。"

      assert text_block["text"] =~
               "[Fix @Alice timeout on proactive check](https://github.com/AFK-surf/Cue/pull/7650)"

      assert text_block["text"] =~ "其余事项见 [Notebook.md](comma:system-file/Comma/Notebook.md)。"

      question = Enum.find(rest, &(&1["type"] == "question"))
      assert question["independent"] == true
      assert question["skip_behavior"] == "dismiss"
      assert question["allow_other"] == true

      assert Enum.any?(
               question["choices"],
               &(&1["id"] == "action_1" and &1["recommended"] == true)
             )

      assert Enum.any?(question["choices"], &(&1["id"] == "dismiss" and &1["action"] == "close"))

      ctx = payload["router_context"]
      assert ctx["home_conversation_id"] == "cnv1_home"
      assert ctx["timezone"] == "Asia/Shanghai"
      assert ctx["subject"] == "Fix @Alice timeout on proactive check"
      assert ctx["facts"] == %{"author" => "zanwei", "repo" => "AFK-surf/Cue"}
      assert is_binary(ctx["instruction"]) and ctx["instruction"] != ""
    end

    test "prep omits Notebook footer and question card" do
      item = %{
        "sourceId" => "src_cal",
        "toolkit" => "googlecalendar",
        "app" => "Calendar",
        "pool" => "prep",
        "decision" => "signal",
        "reason" => "Meeting in 15 minutes",
        "title" => "Weekly Architecture Sync",
        "url" => "https://calendar.google.com/event/1",
        "facts" => %{},
        "assessment" => %{"role" => "calendar", "prep" => true, "signal" => true}
      }

      payload =
        ProactiveDirectHome.build(%{
          home: "cnv1_home",
          item: item,
          message: "15 分钟后是 Weekly Architecture Sync。",
          evidence: %{
            "delivery" => %{"notebook" => "/Comma/Notebook.md"},
            "execution" => %{
              "actionable" => true,
              "suggested_actions" => [%{"kind" => "draft_task"}]
            }
          },
          profile: %{locale: "en", timezone: "America/Los_Angeles"},
          read_recipe: %{"tool" => "recommendation.read", "arguments" => %{}},
          channel: nil,
          continues: nil,
          snapshot_tail_seq: 4
        })

      assert [%{"type" => "text", "text" => text}] = payload["content"]
      refute text =~ "Notebook.md"
      assert payload["kind"] == "prep"
    end
  end

  describe "unit: delivery_mode/1 escalation gates" do
    test "routes safe routine items directly and escalates every safety/dynamic gate to Router",
         c do
      group = c.workspace["default_group_id"]
      {:ok, _hist, snap_seq} = ProactiveDirectHome.snapshot_history(group, c.home)
      {:ok, conv} = Conversations.get_group_conversation_record(group, c.home)

      base = %{
        direct_code?: false,
        item: %{
          "pool" => "ordinary",
          "relationship" => "review_requested",
          "assessment" => %{"role" => "act", "reversible" => true}
        },
        message: "Please review PR #7650.",
        evidence: %{"linked" => []},
        conversation: conv,
        current: nil,
        continues: nil,
        group_id: group,
        home: c.home,
        snapshot_tail_seq: snap_seq
      }

      assert ProactiveDirectHome.delivery_mode(base) == :direct

      # direct_code? bypasses even when kill switch is off
      SystemsRuntime.put_env(:comma_web, :proactive_direct_home_enabled, false)
      assert ProactiveDirectHome.delivery_mode(%{base | direct_code?: true}) == :direct_code
      assert ProactiveDirectHome.delivery_mode(base) == {:router, :disabled}
      SystemsRuntime.delete_env(:comma_web, :proactive_direct_home_enabled)

      # Non-fast-pass code escalates
      assert ProactiveDirectHome.delivery_mode(put_in(base, [:item, "pool"], "code")) ==
               {:router, :code_unverified}

      # Untrusted junk escalates
      assert ProactiveDirectHome.delivery_mode(
               put_in(base, [:item, "relationship"], "in_your_junk_folder")
             ) == {:router, :untrusted_junk}

      # Empty message escalates
      assert ProactiveDirectHome.delivery_mode(%{base | message: "   "}) ==
               {:router, :empty_message}

      # Gate 2: non-empty linked_after_screening escalates; empty [] stays direct
      assert ProactiveDirectHome.delivery_mode(%{
               base
               | evidence: %{"linked_after_screening" => []}
             }) == :direct

      assert ProactiveDirectHome.delivery_mode(%{
               base
               | evidence: %{"linked_after_screening" => [%{"kind" => "github_pull_request"}]}
             }) == {:router, :linked_after_screening}

      # Gate 3: active task or schedule on current matter escalates
      assert ProactiveDirectHome.delivery_mode(%{base | current: %{"task_id" => "cnv1_task"}}) ==
               {:router, :active_task_or_schedule}

      assert ProactiveDirectHome.delivery_mode(%{
               base
               | current: %{"schedule_id" => "sch1_snooze"}
             }) == {:router, :active_task_or_schedule}

      # Continues: plain active prior matter stays direct; missing/handled/task-linked escalates
      conv_with_prev = fn state, extra ->
        Map.put(
          conv,
          "metadata",
          Map.put(conv["metadata"] || %{}, "mail_interactions", %{
            "prev_key" => Map.merge(%{"state" => state}, extra)
          })
        )
      end

      assert ProactiveDirectHome.delivery_mode(%{
               base
               | continues: %{"key" => "prev_key"},
                 conversation: conv_with_prev.("active", %{})
             }) == :direct

      assert ProactiveDirectHome.delivery_mode(%{
               base
               | continues: %{"key" => "prev_key"},
                 conversation: conv_with_prev.("handled", %{})
             }) == {:router, :continues_changed}

      assert ProactiveDirectHome.delivery_mode(%{
               base
               | continues: %{"key" => "prev_key"},
                 conversation: conv_with_prev.("active", %{"task_id" => "cnv1_task"})
             }) == {:router, :continues_changed}

      assert ProactiveDirectHome.delivery_mode(%{
               base
               | continues: %{"key" => "missing_key"}
             }) == {:router, :continues_changed}

      # Missing snapshot fails open to Router
      assert ProactiveDirectHome.delivery_mode(%{base | snapshot_tail_seq: nil}) ==
               {:router, :missing_snapshot}

      # Gate 1: non-owner agent message stays direct; owner message escalates
      assert {:ok, _} =
               ConversationServer.append_group_conversation_message(group, c.home, %{
                 "actor_type" => "agent",
                 "agent_id" => c.workspace["router_agent_id"],
                 "content" => [%{"type" => "text", "text" => "Prior direct note"}],
                 "delivery_filter" => %{"participant_ids" => []}
               })

      assert ProactiveDirectHome.delivery_mode(base) == :direct

      assert {:ok, _} =
               RouterConversationInput.append_user_message(group, %{
                 "content" => "PR #7650 我刚合了"
               })

      assert ProactiveDirectHome.delivery_mode(base) == {:router, :home_user_activity}
    end
  end

  describe "integration: ProactiveCheck.route_screened + HomeMail + ProactiveUnreadFallback" do
    test "default-ON online ordinary alert posts directly with card + silent context, schedules 180s fallback, and folds close tap with zero wake",
         c do
      group = c.workspace["default_group_id"]
      now_ms = SystemsClock.system_time(:millisecond)
      {:ok, _hist, snap_seq} = ProactiveDirectHome.snapshot_history(group, c.home)
      {:ok, conv} = Conversations.get_group_conversation_record(group, c.home)

      item =
        insert_pending_item!(c.profile, "github", "https://github.com/AFK-surf/Cue/pull/7680", %{
          "title" => "Fix proactive latency",
          "relationship" => "review_requested",
          "decision" => "interrupt",
          "urgency" => "high",
          "role" => "act",
          "reason" => "zanwei requested review",
          "facts" => %{"author" => "zanwei", "repo" => "AFK-surf/Cue"},
          "linked" => [
            %{
              "kind" => "github_pull_request",
              "url" => "https://github.com/AFK-surf/Cue/pull/7680",
              "state" => "open",
              "merged" => false
            }
          ],
          "assessment" => %{
            "role" => "act",
            "link" => "review_requested",
            "cost" => "PR blocked",
            "reversible" => true
          }
        })

      assert {:ok, :routed} =
               ProactiveCheck.route_screened(
                 c.workspace,
                 c.ctx,
                 c.home,
                 c.profile,
                 conv,
                 [{item, {:ok, {:handoff, item, "zanwei 请你评审 PR #7680。"}}}],
                 now_ms,
                 3,
                 snapshot_tail_seq: snap_seq
               )

      {:ok, messages} = Conversations.list_group_conversation_messages(group, c.home)

      # Visible Router reply posted directly with localized question card.
      agent_msg =
        Enum.find(messages, &(&1["kind"] == "message" and &1["actor_type"] == "agent"))

      assert is_map(agent_msg)
      question = ConversationQuestion.question_block(agent_msg["content"])
      assert is_map(question)
      assert question["independent"] == true
      assert question["prompt"] == "需要我怎么跟进？"

      # Silent no_wake context note carries key/generation/timezone/locale/facts without waking Router.
      ctx_msg =
        Enum.find(
          messages,
          &(get_in(&1, ["metadata", "event_type"]) == "proactive_direct_notified")
        )

      assert is_map(ctx_msg)
      assert length(get_in(ctx_msg, ["delivery_filter", "participant_ids"]) || []) == 1
      assert ctx_msg["agent_input"][:no_wake] == true or ctx_msg["agent_input"]["no_wake"] == true

      ctx_json =
        Jason.decode!(ctx_msg["agent_input"][:content] || ctx_msg["agent_input"]["content"])

      assert is_binary(ctx_json["key"])
      assert is_integer(ctx_json["generation"])
      assert ctx_json["timezone"] == c.daytime_tz
      assert ctx_json["locale"] == "zh-CN"
      assert ctx_json["subject"] == "Fix proactive latency"
      assert ctx_json["facts"]["author"] == "zanwei"

      # Online (app_active: true) schedules 180s unread fallback.
      assert [job] = fallback_jobs()
      assert job.state == "scheduled"
      diff = DateTime.diff(job.scheduled_at, job.inserted_at, :second)
      assert diff >= 175 and diff <= 300

      # Tapping close choice folds card without waking Router.
      assert {:ok, close_res} =
               RouterConversationInput.append_user_message(group, %{
                 "reply_to_message_id" => agent_msg["message_id"],
                 "content" => [
                   %{"type" => "text", "text" => "先不用"},
                   %{
                     "type" => "question_answer",
                     "question_message_id" => agent_msg["message_id"],
                     "choice_ids" => ["dismiss"]
                   }
                 ]
               })

      {:ok, close_msg} =
        Conversations.get_group_conversation_message(group, c.home, close_res["message_id"])

      assert get_in(close_msg, ["delivery_filter", "participant_ids"]) == []
    end

    test "default-ON offline ordinary alert enqueues immediate 0s Telegram forward with clean text",
         c do
      group = c.workspace["default_group_id"]
      assert :ok = Accounts.revoke_session(c.user["id"], c.session["id"])
      refute Accounts.present?(c.user["id"])

      now_ms = SystemsClock.system_time(:millisecond)
      {:ok, _hist, snap_seq} = ProactiveDirectHome.snapshot_history(group, c.home)
      {:ok, conv} = Conversations.get_group_conversation_record(group, c.home)

      item =
        insert_pending_item!(c.profile, "slack", "https://team.slack.com/archives/C1/p1", %{
          "title" => "Deploy freeze sign-off",
          "relationship" => "mentioned_you",
          "decision" => "interrupt",
          "urgency" => "high",
          "role" => "act",
          "reason" => "Teammate asked for approval",
          "linked" => [],
          "assessment" => %{
            "role" => "act",
            "link" => "named",
            "cost" => "Release waits",
            "reversible" => true
          }
        })

      assert {:ok, :routed} =
               ProactiveCheck.route_screened(
                 c.workspace,
                 c.ctx,
                 c.home,
                 c.profile,
                 conv,
                 [{item, {:ok, {:handoff, item, "Alex 在 #release 请你确认发版。"}}}],
                 now_ms,
                 3,
                 snapshot_tail_seq: snap_seq
               )

      assert [job] = fallback_jobs()
      assert job.state == "available"
      assert abs(DateTime.diff(job.scheduled_at, job.inserted_at, :second)) <= 2

      assert :ok = ProactiveUnreadFallback.perform(job)
      settle_receive({:telegram_sent, %{"chat_id" => "43001", "text" => sent_text}})
      assert sent_text =~ "Alex 在 #release 请你确认发版。"
      assert sent_text =~ "Deploy freeze sign-off"
      assert sent_text =~ "https://team.slack.com/archives/C1/p1"
      refute sent_text =~ "Notebook.md"
      refute sent_text =~ "先不用"
    end

    test "meeting_prep routes directly to Home with zero card and zero personal IM fallback", c do
      group = c.workspace["default_group_id"]
      assert :ok = Accounts.revoke_session(c.user["id"], c.session["id"])

      now_ms = SystemsClock.system_time(:millisecond)
      {:ok, _hist, snap_seq} = ProactiveDirectHome.snapshot_history(group, c.home)
      {:ok, conv} = Conversations.get_group_conversation_record(group, c.home)

      prep_item = %{
        "id" => "prep-1",
        "meeting_prep" => true,
        "prep_start_ms" => now_ms + 15 * 60_000,
        "sourceId" => "src_cal",
        "sourceVersion" => "prep:v1",
        "toolkit" => "googlecalendar",
        "app" => "Calendar",
        "url" => "https://calendar.google.com/event/prep1",
        "title" => "Design Review",
        "relationship" => "upcoming_meeting_prep",
        "decision" => "signal",
        "urgency" => "normal",
        "role" => "calendar",
        "reason" => "Meeting in 15m",
        "linked" => [],
        "assessment" => %{
          "role" => "calendar",
          "link" => "named",
          "prep" => true,
          "signal" => true
        }
      }

      assert {:ok, :routed} =
               ProactiveCheck.route_screened(
                 c.workspace,
                 c.ctx,
                 c.home,
                 c.profile,
                 conv,
                 [{prep_item, {:ok, {:handoff, prep_item, "15 分钟后开 Design Review。"}}}],
                 now_ms,
                 3,
                 snapshot_tail_seq: snap_seq
               )

      {:ok, messages} = Conversations.list_group_conversation_messages(group, c.home)
      agent_msg = Enum.find(messages, &(&1["kind"] == "message" and &1["actor_type"] == "agent"))
      assert is_map(agent_msg)
      assert is_nil(ConversationQuestion.question_block(agent_msg["content"]))
      assert fallback_jobs() == []
    end

    test "Gate 1 owner activity after snapshot escalates cleanly to Router handoff with zero visible direct post",
         c do
      group = c.workspace["default_group_id"]
      now_ms = SystemsClock.system_time(:millisecond)
      {:ok, _hist, snap_seq} = ProactiveDirectHome.snapshot_history(group, c.home)
      {:ok, conv} = Conversations.get_group_conversation_record(group, c.home)

      # Owner replies in Home after screening snapshot.
      assert {:ok, _} =
               RouterConversationInput.append_user_message(group, %{
                 "content" => "PR #7681 我已经自己处理了"
               })

      item =
        insert_pending_item!(c.profile, "github", "https://github.com/AFK-surf/Cue/pull/7681", %{
          "title" => "PR #7681",
          "relationship" => "review_requested",
          "decision" => "interrupt",
          "urgency" => "high",
          "role" => "act",
          "reason" => "Review requested",
          "linked" => [],
          "assessment" => %{"role" => "act", "link" => "review_requested", "reversible" => true}
        })

      assert {:ok, :routed} =
               ProactiveCheck.route_screened(
                 c.workspace,
                 c.ctx,
                 c.home,
                 c.profile,
                 conv,
                 [{item, {:ok, {:handoff, item, "请审 PR #7681。"}}}],
                 now_ms,
                 3,
                 snapshot_tail_seq: snap_seq
               )

      {:ok, messages} = Conversations.list_group_conversation_messages(group, c.home)
      refute Enum.any?(messages, &(&1["kind"] == "message" and &1["actor_type"] == "agent"))

      handoff =
        Enum.find(
          messages,
          &(is_map(&1["agent_input"]) and
              &1["agent_input"][:no_wake] != true and &1["agent_input"]["no_wake"] != true)
        )

      assert is_map(handoff)
      assert fallback_jobs() == []
    end

    test "HomeMail pending resume of direct_home present finishes delivery and enqueues offline IM fallback",
         c do
      group = c.workspace["default_group_id"]
      router = c.workspace["router_agent_id"]
      assert :ok = Accounts.revoke_session(c.user["id"], c.session["id"])
      refute Accounts.present?(c.user["id"])

      assert :ok = ProactiveUnreadFallback.ensure_read_baseline(c.workspace)

      key = MailInteraction.key("slack", "pending-direct-recovery-1")
      req_id = "check:pending-direct-recovery-1"

      pending_cmd = %{
        "action" => "present",
        "automatic" => true,
        "pool" => "reserve",
        "assessment" => %{"role" => "act", "reversible" => false, "cost" => "Urgent"},
        "key" => key,
        "request_id" => req_id,
        "account_id" => "slack",
        "thread_id" => "pending-direct-recovery-1",
        "message_id" => "m1",
        "subject" => "Pending Direct",
        "text" => "崩溃恢复后的直发提醒。",
        "direct_home" => %{
          "content" => [%{"type" => "text", "text" => "崩溃恢复后的直发提醒。"}],
          "metadata" => %{"proactive_direct" => true, "proactive_pool" => "reserve"},
          "kind" => "reserve",
          "reason" => "Urgent",
          "client_request_prefix" => "proactive-direct:",
          "context_key_prefix" => "proactive-direct-ctx:",
          "event_type" => "proactive_direct_notified",
          "advise_router" => false,
          "router_context" => %{}
        }
      }

      {:ok, conv} = Conversations.get_group_conversation_record(group, c.home)
      existing = Map.get(conv["metadata"] || %{}, "mail_interactions") || %{}

      pending_entry = %{
        "owner_id" => c.user["id"],
        "account_id" => "slack",
        "thread_id" => "pending-direct-recovery-1",
        "message_id" => "m1",
        "subject" => "Pending Direct",
        "generation" => 1,
        "state" => "active",
        "automatic" => true,
        "pool" => "reserve",
        "assessment" => %{"role" => "act", "reversible" => false, "cost" => "Urgent"},
        "decision" => %{"decision" => "notify", "reason" => "Urgent"},
        "request_id" => req_id,
        "pending" => %{"command" => pending_cmd}
      }

      assert {:ok, _} =
               ConversationServer.update_group_conversation_metadata_key(
                 group,
                 c.home,
                 "mail_interactions",
                 Map.put(existing, key, pending_entry)
               )

      assert {:ok, resumed} =
               HomeMail.action(c.user, %{}, group, %{
                 "action" => "resume",
                 "key" => key,
                 "generation" => 1,
                 "request_id" => "resume-direct-recovery-1"
               })

      assert is_binary(resumed["home_message_id"])
      assert [job] = fallback_jobs()
      assert job.state == "available"
      assert :ok = ProactiveUnreadFallback.perform(job)
      settle_receive({:telegram_sent, %{"chat_id" => "43001", "text" => "崩溃恢复后的直发提醒。"}})

      # Verify router agent id matches visible message.
      {:ok, msg} =
        Conversations.get_group_conversation_message(group, c.home, resumed["home_message_id"])

      assert msg["agent_id"] == router
    end

    test "same-batch resolved matter closes A so sibling B continuing A escalates to Router instead of direct",
         c do
      group = c.workspace["default_group_id"]
      now_ms = SystemsClock.system_time(:millisecond)

      # Seed active matter A in Home.
      item_a =
        insert_pending_item!(c.profile, "github", "https://github.com/AFK-surf/Cue/pull/7701", %{
          "title" => "PR #7701",
          "relationship" => "review_requested",
          "linked" => []
        })

      {:ok, _hist, snap_seq0} = ProactiveDirectHome.snapshot_history(group, c.home)
      {:ok, conv0} = Conversations.get_group_conversation_record(group, c.home)

      assert {:ok, :routed} =
               ProactiveCheck.route_screened(
                 c.workspace,
                 c.ctx,
                 c.home,
                 c.profile,
                 conv0,
                 [
                   {item_a,
                    {:ok,
                     {:handoff,
                      Map.merge(item_a, %{
                        "decision" => "interrupt",
                        "urgency" => "high",
                        "role" => "act",
                        "reason" => "Initial review request",
                        "assessment" => %{
                          "role" => "act",
                          "link" => "review_requested",
                          "reversible" => false,
                          "cost" => "Blocking release"
                        }
                      }), "请评审 PR #7701。"}}}
                 ],
                 now_ms,
                 3,
                 snapshot_tail_seq: snap_seq0
               )

      {:ok, conv1} = Conversations.get_group_conversation_record(group, c.home)
      [key_a] = Map.keys(MailInteraction.entries(conv1))
      {:ok, _hist, snap_seq1} = ProactiveDirectHome.snapshot_history(group, c.home)
      Repo.delete_all(from(j in Oban.Job, where: j.worker == "CommaWeb.ProactiveUnreadFallback"))

      # Now batch has: item_a2 resolved (which settles A -> handled) AND item_b continuing A.
      item_a2 =
        insert_pending_item!(c.profile, "github", "https://github.com/AFK-surf/Cue/pull/7701", %{
          "title" => "PR #7701 merged",
          "excerpt" => "Merged",
          "relationship" => "review_requested",
          "linked" => []
        })

      item_b =
        insert_pending_item!(c.profile, "slack", "https://team.slack.com/archives/C9/p7701", %{
          "title" => "Follow-up on PR #7701",
          "relationship" => "mentioned_you",
          "decision" => "interrupt",
          "urgency" => "high",
          "role" => "act",
          "reason" => "Continues PR #7701",
          "linked" => [],
          "assessment" => %{
            "role" => "act",
            "link" => "named",
            "reversible" => false,
            "cost" => "Needs verification",
            "continues" => %{"key" => key_a, "subject" => "PR #7701"}
          }
        })

      {:ok, msgs_before} = Conversations.list_group_conversation_messages(group, c.home)

      agent_count_before =
        Enum.count(msgs_before, &(&1["kind"] == "message" and &1["actor_type"] == "agent"))

      assert {:ok, :routed} =
               ProactiveCheck.route_screened(
                 c.workspace,
                 c.ctx,
                 c.home,
                 c.profile,
                 conv1,
                 [
                   {item_a2,
                    {:ok,
                     {:settle, "resolved",
                      %{"role" => "act", "reason" => "PR #7701 already merged"}}}},
                   {item_b, {:ok, {:handoff, item_b, "关于 PR #7701 的跟进消息。"}}}
                 ],
                 now_ms + 1_000,
                 3,
                 snapshot_tail_seq: snap_seq1
               )

      {:ok, msgs_after} = Conversations.list_group_conversation_messages(group, c.home)

      assert Enum.count(msgs_after, &(&1["kind"] == "message" and &1["actor_type"] == "agent")) ==
               agent_count_before

      assert Enum.any?(msgs_after, fn m ->
               is_map(m["agent_input"]) and
                 m["agent_input"][:no_wake] != true and m["agent_input"]["no_wake"] != true and
                 String.contains?(
                   m["agent_input"][:content] || m["agent_input"]["content"] || "",
                   "Follow-up on PR #7701"
                 )
             end)

      assert fallback_jobs() == []
    end

    test "lock-held atomic retry escalates to Router with single handoff spend when hot window is archived or content is invalid",
         c do
      group = c.workspace["default_group_id"]
      router = c.workspace["router_agent_id"]
      now_ms = SystemsClock.system_time(:millisecond)
      {:ok, _hist, snap_seq} = ProactiveDirectHome.snapshot_history(group, c.home)

      assert {:ok, _} =
               ConversationServer.append_group_conversation_message(group, c.home, %{
                 "actor_type" => "agent",
                 "agent_id" => router,
                 "content" => [%{"type" => "text", "text" => "Prior archived notice"}],
                 "delivery_filter" => %{"participant_ids" => []}
               })

      assert {:ok, archive} = ConversationServer.archive_messages(group, c.home)
      assert is_integer(archive.first_seq) and is_integer(archive.last_seq)
      assert archive.last_seq >= snap_seq + 1

      {:ok, conv} = Conversations.get_group_conversation_record(group, c.home)
      {:ok, before_state} = CommaWeb.Proactive.state(%{}, c.ctx)
      before_handoff = before_state["reserve_budget"]["handoff"]["remaining"]
      before_notif = before_state["reserve_budget"]["notification"]["remaining"]
      assert is_integer(before_handoff) and before_handoff >= 1
      assert is_integer(before_notif) and before_notif >= 1

      item =
        insert_pending_item!(c.profile, "github", "https://github.com/AFK-surf/Cue/pull/7702", %{
          "title" => "PR #7702 atomic race",
          "relationship" => "review_requested",
          "decision" => "interrupt",
          "urgency" => "high",
          "role" => "act",
          "reason" => "Blocking release",
          "linked" => [],
          "assessment" => %{
            "role" => "act",
            "link" => "review_requested",
            "reversible" => false,
            "cost" => "Release blocked"
          }
        })

      assert {:ok, :routed} =
               ProactiveCheck.route_screened(
                 c.workspace,
                 c.ctx,
                 c.home,
                 c.profile,
                 conv,
                 [{item, {:ok, {:handoff, item, "请审 PR #7702。"}}}],
                 now_ms,
                 3,
                 snapshot_tail_seq: snap_seq
               )

      {:ok, after_state} = CommaWeb.Proactive.state(%{}, c.ctx)
      assert after_state["reserve_budget"]["handoff"]["remaining"] == before_handoff - 1
      assert after_state["reserve_budget"]["notification"]["remaining"] == before_notif
      assert fallback_jobs() == []

      {:ok, msgs} = Conversations.list_group_conversation_messages(group, c.home)

      refute Enum.any?(msgs, fn m ->
               m["kind"] == "message" and m["actor_type"] == "agent" and
                 Enum.any?(
                   List.wrap(m["content"]),
                   &String.contains?(&1["text"] || "", "PR #7702")
                 )
             end)

      assert Enum.any?(msgs, fn m ->
               is_map(m["agent_input"]) and
                 m["agent_input"][:no_wake] != true and m["agent_input"]["no_wake"] != true and
                 String.contains?(
                   m["agent_input"][:content] || m["agent_input"]["content"] || "",
                   "PR #7702"
                 )
             end)

      # Invalid agent content ({comma:task/...}) atomically falls back to Router at zero direct spend.
      {:ok, _hist2, snap_seq2} = ProactiveDirectHome.snapshot_history(group, c.home)
      {:ok, conv2} = Conversations.get_group_conversation_record(group, c.home)

      item_bad =
        insert_pending_item!(c.profile, "slack", "https://team.slack.com/archives/C9/p7703", %{
          "title" => "Task marker text",
          "relationship" => "mentioned_you",
          "decision" => "interrupt",
          "urgency" => "high",
          "role" => "act",
          "reason" => "Blocking release",
          "linked" => [],
          "assessment" => %{
            "role" => "act",
            "link" => "named",
            "reversible" => false,
            "cost" => "Blocked"
          }
        })

      assert {:ok, :routed} =
               ProactiveCheck.route_screened(
                 c.workspace,
                 c.ctx,
                 c.home,
                 c.profile,
                 conv2,
                 [{item_bad, {:ok, {:handoff, item_bad, "请看任务\n{comma:task/cnv1_xyz}"}}}],
                 now_ms + 1_000,
                 3,
                 snapshot_tail_seq: snap_seq2
               )

      {:ok, after_bad_state} = CommaWeb.Proactive.state(%{}, c.ctx)
      assert after_bad_state["reserve_budget"]["handoff"]["remaining"] == before_handoff - 2
      assert after_bad_state["reserve_budget"]["notification"]["remaining"] == before_notif
      assert fallback_jobs() == []
    end

    test "ProactiveCheck.consume recovers crashed pending and post-commit direct_home without duplicate Home posts or lost fallback",
         c do
      group = c.workspace["default_group_id"]
      assert :ok = Accounts.revoke_session(c.user["id"], c.session["id"])
      assert :ok = ProactiveUnreadFallback.ensure_read_baseline(c.workspace)

      # 1) Crash after reserve (pending command saved, Home message not yet posted).
      item1 =
        insert_pending_item!(c.profile, "slack", "https://team.slack.com/archives/C9/p8001", %{
          "title" => "Crash point 1",
          "relationship" => "mentioned_you"
        })

      ref1 =
        CommaWeb.ProactiveRoutine.reference(
          item1["sourceId"],
          item1["url"],
          item1["promptContext"],
          nil,
          nil,
          item1["sourceVersion"],
          "slack"
        )

      key1 = MailInteraction.key(item1["sourceId"], ref1["source_ref"])

      req1 =
        "check:" <>
          Base.encode16(:crypto.hash(:sha256, key1 <> ref1["observation_id"]), case: :lower)

      pending_cmd1 = %{
        "action" => "present",
        "automatic" => true,
        "pool" => "reserve",
        "assessment" => %{"role" => "act", "reversible" => false, "cost" => "Urgent"},
        "key" => key1,
        "request_id" => req1,
        "account_id" => item1["sourceId"],
        "thread_id" => ref1["source_ref"],
        "message_id" => ref1["observation_id"],
        "subject" => "Crash point 1",
        "text" => "断点一恢复直发。",
        "direct_home" => %{
          "content" => [%{"type" => "text", "text" => "断点一恢复直发。"}],
          "metadata" => %{"proactive_direct" => true, "proactive_pool" => "reserve"},
          "kind" => "reserve",
          "reason" => "Urgent",
          "client_request_prefix" => "proactive-direct:",
          "context_key_prefix" => "proactive-direct-ctx:",
          "event_type" => "proactive_direct_notified",
          "advise_router" => false,
          "router_context" => %{}
        }
      }

      {:ok, conv0} = Conversations.get_group_conversation_record(group, c.home)
      existing0 = Map.get(conv0["metadata"] || %{}, "mail_interactions") || %{}

      pending_entry1 = %{
        "owner_id" => c.user["id"],
        "account_id" => item1["sourceId"],
        "thread_id" => ref1["source_ref"],
        "message_id" => ref1["observation_id"],
        "subject" => "Crash point 1",
        "generation" => 1,
        "state" => "active",
        "automatic" => true,
        "pool" => "reserve",
        "assessment" => %{"role" => "act", "reversible" => false, "cost" => "Urgent"},
        "decision" => %{"decision" => "notify", "reason" => "Urgent"},
        "request_id" => req1,
        "pending" => %{"command" => pending_cmd1}
      }

      assert {:ok, _} =
               ConversationServer.update_group_conversation_metadata_key(
                 group,
                 c.home,
                 "mail_interactions",
                 Map.put(existing0, key1, pending_entry1)
               )

      assert {:ok, :routed} = ProactiveCheck.consume(c.workspace, c.ctx, c.home, c.profile)
      assert [job1] = fallback_jobs()
      assert job1.state == "available"
      assert :ok = ProactiveUnreadFallback.perform(job1)
      settle_receive({:telegram_sent, %{"chat_id" => "43001", "text" => "断点一恢复直发。"}})

      assert Repo.get!(MemberSourceItem, item1["id"]).attention["outcome"] == "routed"

      # 2) Crash AFTER finalize cleared pending, BEFORE fallback enqueue & BEFORE source settle:
      Repo.delete_all(from(j in Oban.Job, where: j.worker == "CommaWeb.ProactiveUnreadFallback"))

      item2 =
        insert_pending_item!(c.profile, "slack", "https://team.slack.com/archives/C9/p8002", %{
          "title" => "Crash point 2",
          "relationship" => "mentioned_you"
        })

      ref2 =
        CommaWeb.ProactiveRoutine.reference(
          item2["sourceId"],
          item2["url"],
          item2["promptContext"],
          nil,
          nil,
          item2["sourceVersion"],
          "slack"
        )

      key2 = MailInteraction.key(item2["sourceId"], ref2["source_ref"])

      req2 =
        "check:" <>
          Base.encode16(:crypto.hash(:sha256, key2 <> ref2["observation_id"]), case: :lower)

      assert {:ok, _committed2} =
               ConversationServer.mail_interaction(
                 group,
                 c.home,
                 c.user["id"],
                 c.workspace["router_agent_id"],
                 %{
                   "action" => "present",
                   "automatic" => true,
                   "pool" => "reserve",
                   "assessment" => %{"role" => "act", "reversible" => false, "cost" => "Urgent"},
                   "key" => key2,
                   "request_id" => req2,
                   "account_id" => item2["sourceId"],
                   "thread_id" => ref2["source_ref"],
                   "message_id" => ref2["observation_id"],
                   "subject" => "Crash point 2",
                   "text" => "断点二补队直发。",
                   "direct_home" => %{
                     "content" => [%{"type" => "text", "text" => "断点二补队直发。"}],
                     "metadata" => %{"proactive_direct" => true, "proactive_pool" => "reserve"},
                     "kind" => "reserve",
                     "reason" => "Urgent",
                     "client_request_prefix" => "proactive-direct:",
                     "context_key_prefix" => "proactive-direct-ctx:",
                     "event_type" => "proactive_direct_notified",
                     "advise_router" => false,
                     "router_context" => %{}
                   }
                 }
               )

      assert fallback_jobs() == []
      assert {:ok, :idle} = ProactiveCheck.consume(c.workspace, c.ctx, c.home, c.profile)
      assert [job2] = fallback_jobs()
      assert job2.state == "available"
      assert :ok = ProactiveUnreadFallback.perform(job2)
      settle_receive({:telegram_sent, %{"chat_id" => "43001", "text" => "断点二补队直发。"}})
      assert Repo.get!(MemberSourceItem, item2["id"]).attention["outcome"] == "routed_earlier"
    end

    test "HomeMail invalid past snooze on pending direct_home fails before resuming without dropping pending recovery",
         c do
      group = c.workspace["default_group_id"]
      assert :ok = Accounts.revoke_session(c.user["id"], c.session["id"])
      assert :ok = ProactiveUnreadFallback.ensure_read_baseline(c.workspace)

      key = MailInteraction.key("slack", "invalid-snooze-pending-1")
      req_id = "check:invalid-snooze-pending-1"

      pending_cmd = %{
        "action" => "present",
        "automatic" => true,
        "pool" => "reserve",
        "assessment" => %{"role" => "act", "reversible" => false, "cost" => "Urgent"},
        "key" => key,
        "request_id" => req_id,
        "account_id" => "slack",
        "thread_id" => "invalid-snooze-pending-1",
        "message_id" => "m1",
        "subject" => "Invalid Snooze",
        "text" => "过期延后不能丢兜底。",
        "direct_home" => %{
          "content" => [%{"type" => "text", "text" => "过期延后不能丢兜底。"}],
          "reason" => "Urgent"
        }
      }

      {:ok, conv} = Conversations.get_group_conversation_record(group, c.home)
      existing = Map.get(conv["metadata"] || %{}, "mail_interactions") || %{}

      pending_entry = %{
        "owner_id" => c.user["id"],
        "account_id" => "slack",
        "thread_id" => "invalid-snooze-pending-1",
        "message_id" => "m1",
        "subject" => "Invalid Snooze",
        "generation" => 1,
        "state" => "active",
        "automatic" => true,
        "pool" => "reserve",
        "assessment" => %{"role" => "act", "reversible" => false, "cost" => "Urgent"},
        "decision" => %{"decision" => "notify", "reason" => "Urgent"},
        "request_id" => req_id,
        "pending" => %{"command" => pending_cmd}
      }

      assert {:ok, _} =
               ConversationServer.update_group_conversation_metadata_key(
                 group,
                 c.home,
                 "mail_interactions",
                 Map.put(existing, key, pending_entry)
               )

      past_ms = SystemsClock.system_time(:millisecond) - 60_000

      assert {:error, :future_mail_reminder_required} =
               HomeMail.action(c.user, %{}, group, %{
                 "action" => "snooze",
                 "key" => key,
                 "generation" => 1,
                 "request_id" => "snooze-past-1",
                 "run_at" => past_ms
               })

      assert {:ok, resumed} =
               HomeMail.action(c.user, %{}, group, %{
                 "action" => "resume",
                 "key" => key,
                 "generation" => 1,
                 "request_id" => "resume-after-invalid-snooze"
               })

      assert is_binary(resumed["home_message_id"])
      assert [job] = fallback_jobs()
      assert job.state == "available"
    end

    test "failed pending direct_home replay keeps the source item pending out of normal queue while healthy items still recover",
         c do
      group = c.workspace["default_group_id"]
      assert :ok = Accounts.revoke_session(c.user["id"], c.session["id"])
      assert :ok = ProactiveUnreadFallback.ensure_read_baseline(c.workspace)

      bad_url = "https://github.com/AFK-surf/Cue/pull/7720"
      good_url = "https://afk-ai.slack.com/archives/C123/p1797000001"

      bad_item =
        insert_pending_item!(c.profile, "github", bad_url, %{"title" => "Replay failure item"})

      profile = Repo.get!(Comma.Data.RecommendationProfile, c.profile.id)

      good_item =
        insert_pending_item!(profile, "slack", good_url, %{"title" => "Healthy replay sibling"})

      bad_ref =
        CommaWeb.ProactiveRoutine.reference(
          bad_item["sourceId"],
          bad_item["url"],
          "",
          nil,
          nil,
          bad_item["sourceVersion"],
          "github"
        )

      good_ref =
        CommaWeb.ProactiveRoutine.reference(
          good_item["sourceId"],
          good_item["url"],
          "",
          nil,
          nil,
          good_item["sourceVersion"],
          "slack"
        )

      bad_key = MailInteraction.key(bad_item["sourceId"], bad_ref["source_ref"])
      good_key = MailInteraction.key(good_item["sourceId"], good_ref["source_ref"])

      bad_cmd = %{
        "action" => "present",
        "automatic" => true,
        "pool" => "reserve",
        "assessment" => %{"role" => "act", "reversible" => false, "cost" => "Urgent"},
        "key" => bad_key,
        "request_id" => "check:replay-fail-1",
        "account_id" => bad_item["sourceId"],
        "thread_id" => bad_ref["source_ref"],
        "message_id" => bad_ref["observation_id"],
        "subject" => bad_item["title"],
        "text" => "{comma:task/tsk_invalid_replay}",
        "direct_home" => %{
          "content" => [%{"type" => "text", "text" => "{comma:task/tsk_invalid_replay}"}],
          "reason" => "Trigger deterministic append error on replay"
        }
      }

      good_cmd = %{
        "action" => "present",
        "automatic" => true,
        "pool" => "reserve",
        "assessment" => %{"role" => "act", "reversible" => false, "cost" => "Urgent"},
        "key" => good_key,
        "request_id" => "check:replay-good-1",
        "account_id" => good_item["sourceId"],
        "thread_id" => good_ref["source_ref"],
        "message_id" => good_ref["observation_id"],
        "subject" => good_item["title"],
        "text" => "健康项正常恢复。",
        "direct_home" => %{
          "content" => [%{"type" => "text", "text" => "健康项正常恢复。"}],
          "reason" => "Healthy sibling recovery"
        }
      }

      {:ok, conv} = Conversations.get_group_conversation_record(group, c.home)
      existing = Map.get(conv["metadata"] || %{}, "mail_interactions") || %{}

      seeded =
        existing
        |> Map.put(bad_key, %{
          "owner_id" => c.user["id"],
          "account_id" => bad_item["sourceId"],
          "thread_id" => bad_ref["source_ref"],
          "message_id" => bad_ref["observation_id"],
          "subject" => bad_item["title"],
          "generation" => 1,
          "state" => "active",
          "automatic" => true,
          "pool" => "reserve",
          "assessment" => %{"role" => "act", "reversible" => false, "cost" => "Urgent"},
          "decision" => %{"decision" => "notify", "reason" => "Urgent"},
          "request_id" => "check:replay-fail-1",
          "pending" => %{"command" => bad_cmd}
        })
        |> Map.put(good_key, %{
          "owner_id" => c.user["id"],
          "account_id" => good_item["sourceId"],
          "thread_id" => good_ref["source_ref"],
          "message_id" => good_ref["observation_id"],
          "subject" => good_item["title"],
          "generation" => 1,
          "state" => "active",
          "automatic" => true,
          "pool" => "reserve",
          "assessment" => %{"role" => "act", "reversible" => false, "cost" => "Urgent"},
          "decision" => %{"decision" => "notify", "reason" => "Healthy sibling recovery"},
          "request_id" => "check:replay-good-1",
          "pending" => %{"command" => good_cmd}
        })

      assert {:ok, _} =
               ConversationServer.update_group_conversation_metadata_key(
                 group,
                 c.home,
                 "mail_interactions",
                 seeded
               )

      assert {:error, {:direct_home_recovery_failed, {^bad_key, _reason}}} =
               ProactiveCheck.consume(c.workspace, c.ctx, c.home, c.profile)

      # Healthy sibling recovered and settled cleanly; failed item remains pending (never settled).
      assert Repo.get!(MemberSourceItem, good_item["id"]).attention["outcome"] == "routed"
      assert is_nil(Repo.get!(MemberSourceItem, bad_item["id"]).attention["outcome"])
      assert [job] = fallback_jobs()
      assert job.args["key"] == good_key
    end

    test "meeting_prep crash recovery replays reserved pending and settles committed entries without double spend",
         c do
      group = c.workspace["default_group_id"]
      router = c.workspace["router_agent_id"]
      assert :ok = Accounts.revoke_session(c.user["id"], c.session["id"])
      assert :ok = ProactiveUnreadFallback.ensure_read_baseline(c.workspace)

      now_ms = SystemsClock.system_time(:millisecond)
      start_1 = DateTime.from_unix!(now_ms + 15 * 60_000, :millisecond) |> DateTime.to_iso8601()
      end_1 = DateTime.from_unix!(now_ms + 45 * 60_000, :millisecond) |> DateTime.to_iso8601()
      start_2 = DateTime.from_unix!(now_ms + 20 * 60_000, :millisecond) |> DateTime.to_iso8601()
      end_2 = DateTime.from_unix!(now_ms + 50 * 60_000, :millisecond) |> DateTime.to_iso8601()

      cal_source_id = "src_googlecalendar"
      now_dt = SystemsClock.utc_now()

      sources =
        [
          %{"connectionId" => cal_source_id, "toolkit" => "googlecalendar", "enabled" => true}
          | Enum.reject(c.profile.sources || [], &(&1["connectionId"] == cal_source_id))
        ]

      _profile =
        Repo.update!(Ecto.Changeset.change(c.profile, sources: sources, relevance_mode: "member"))

      events = [
        %{
          "item_key" => "cal:prep-recover-1",
          "toolkit" => "googlecalendar",
          "app" => "Google Calendar",
          "url" => "https://calendar.google.com/event/prep-recover-1",
          "title" => "Design Sync 1",
          "excerpt" => "Review API contract",
          "relationship" => "calendar_event",
          "facts" => %{
            "start" => start_1,
            "end" => end_1,
            "status" => "confirmed",
            "attendeeCount" => 3,
            "attendees" => ["alice@example.com", "bob@example.com", "peng@example.com"]
          },
          "context" => %{}
        },
        %{
          "item_key" => "cal:prep-recover-2",
          "toolkit" => "googlecalendar",
          "app" => "Google Calendar",
          "url" => "https://calendar.google.com/event/prep-recover-2",
          "title" => "Release Sync 2",
          "excerpt" => "Go/No-Go checklist",
          "relationship" => "calendar_event",
          "facts" => %{
            "start" => start_2,
            "end" => end_2,
            "status" => "confirmed",
            "attendeeCount" => 2,
            "attendees" => ["carol@example.com", "peng@example.com"]
          },
          "context" => %{}
        }
      ]

      assert {:ok, _} =
               MemberSourceItems.record(
                 c.profile.id,
                 %{
                   collected: %{
                     cal_source_id => %{
                       "toolkit" => "googlecalendar",
                       "app" => "Google Calendar",
                       "items" => events
                     }
                   }
                 },
                 [cal_source_id],
                 now_dt
               )

      # Settle raw calendar items so only meeting_prep synthetic candidates remain due.
      cal_records =
        Repo.all(from(i in MemberSourceItem, where: i.profile_id == ^c.profile.id))

      assert length(cal_records) == 2

      assert :ok =
               MemberSourceItems.settle(cal_records, %{
                 "outcome" => "quiet",
                 "urgency" => "normal",
                 "assessment" => %{"role" => "calendar"},
                 "decision" => "briefing"
               })

      candidates = CommaWeb.ProactiveMeetingPrep.candidates(c.profile.id, now_ms)
      assert length(candidates) == 2

      cand1 =
        Enum.find(candidates, &(&1["url"] == "https://calendar.google.com/event/prep-recover-1"))

      cand2 =
        Enum.find(candidates, &(&1["url"] == "https://calendar.google.com/event/prep-recover-2"))

      assert is_map(cand1) and is_map(cand2)

      prep_ref1 =
        "meeting_prep:" <>
          Base.encode16(
            :crypto.hash(
              :sha256,
              "#{cand1["sourceId"]}:#{cand1["url"]}:#{cand1["prep_start_ms"]}"
            ),
            case: :lower
          )

      prep_ref2 =
        "meeting_prep:" <>
          Base.encode16(
            :crypto.hash(
              :sha256,
              "#{cand2["sourceId"]}:#{cand2["url"]}:#{cand2["prep_start_ms"]}"
            ),
            case: :lower
          )

      prep_obs1 = cand1["sourceVersion"] || "prep:#{cand1["prep_start_ms"]}"
      prep_obs2 = cand2["sourceVersion"] || "prep:#{cand2["prep_start_ms"]}"
      prep_key1 = MailInteraction.key(cand1["sourceId"], prep_ref1)
      prep_key2 = MailInteraction.key(cand2["sourceId"], prep_ref2)

      # Candidate 1: crash point after reserve (pending direct_home command).
      prep1_cmd = %{
        "action" => "present",
        "automatic" => true,
        "pool" => "prep",
        "assessment" => %{"role" => "act", "reversible" => true, "prep" => true, "signal" => true},
        "key" => prep_key1,
        "request_id" => "check:prep-recover-1",
        "account_id" => cand1["sourceId"],
        "thread_id" => prep_ref1,
        "message_id" => prep_obs1,
        "subject" => cand1["title"],
        "text" => "Design Sync 1 准备材料恢复。",
        "direct_home" => %{
          "content" => [%{"type" => "text", "text" => "Design Sync 1 准备材料恢复。"}],
          "reason" => "Upcoming meeting prep"
        }
      }

      # Candidate 2: crash point after commit (home_message_id written, before mark_checked/fallback).
      assert {:ok, committed_prep2} =
               ConversationServer.mail_interaction(group, c.home, c.user["id"], router, %{
                 "action" => "present",
                 "automatic" => true,
                 "pool" => "prep",
                 "assessment" => %{
                   "role" => "act",
                   "reversible" => true,
                   "prep" => true,
                   "signal" => true
                 },
                 "key" => prep_key2,
                 "request_id" => "check:prep-recover-2",
                 "account_id" => cand2["sourceId"],
                 "thread_id" => prep_ref2,
                 "message_id" => prep_obs2,
                 "subject" => cand2["title"],
                 "text" => "Release Sync 2 补队恢复。",
                 "direct_home" => %{
                   "content" => [%{"type" => "text", "text" => "Release Sync 2 补队恢复。"}],
                   "reason" => "Upcoming meeting prep"
                 }
               })

      assert committed_prep2["generation"] == 1
      assert is_binary(committed_prep2["home_message_id"])

      {:ok, conv} = Conversations.get_group_conversation_record(group, c.home)
      existing = Map.get(conv["metadata"] || %{}, "mail_interactions") || %{}

      assert {:ok, _} =
               ConversationServer.update_group_conversation_metadata_key(
                 group,
                 c.home,
                 "mail_interactions",
                 Map.put(existing, prep_key1, %{
                   "owner_id" => c.user["id"],
                   "account_id" => cand1["sourceId"],
                   "thread_id" => prep_ref1,
                   "message_id" => prep_obs1,
                   "subject" => cand1["title"],
                   "generation" => 1,
                   "state" => "active",
                   "automatic" => true,
                   "pool" => "prep",
                   "assessment" => %{
                     "role" => "act",
                     "reversible" => true,
                     "prep" => true,
                     "signal" => true
                   },
                   "decision" => %{"decision" => "notify", "reason" => "Upcoming meeting prep"},
                   "request_id" => "check:prep-recover-1",
                   "pending" => %{"command" => prep1_cmd}
                 })
               )

      assert fallback_jobs() == []
      assert {:ok, :routed} = ProactiveCheck.consume(c.workspace, c.ctx, c.home, c.profile)

      # Both prep candidates recovered cleanly, marked checked, and queued deduped fallbacks.
      assert CommaWeb.ProactiveMeetingPrep.candidates(c.profile.id, now_ms) == []
      {:ok, conv_after} = Conversations.get_group_conversation_record(group, c.home)
      entries = MailInteraction.entries(conv_after)
      assert entries[prep_key1]["generation"] == 1
      assert is_binary(entries[prep_key1]["home_message_id"])
      assert is_nil(entries[prep_key1]["pending"])
      assert entries[prep_key2]["generation"] == 1
      assert entries[prep_key2]["home_message_id"] == committed_prep2["home_message_id"]

      # Prep is Home-only and must not leak into external IM unread fallback.
      assert fallback_jobs() == []

      # Second consume is an exact no-op (no re-screening or duplicate Home messages).
      assert {:ok, :idle} = ProactiveCheck.consume(c.workspace, c.ctx, c.home, c.profile)
    end

    test "turning automatic notifications off before consume skips reserved direct_home replay and returns :off",
         c do
      group = c.workspace["default_group_id"]
      assert :ok = Accounts.revoke_session(c.user["id"], c.session["id"])
      assert :ok = ProactiveUnreadFallback.ensure_read_baseline(c.workspace)

      url = "https://github.com/AFK-surf/Cue/pull/7725"
      item = insert_pending_item!(c.profile, "github", url, %{"title" => "Disabled off test"})

      ref =
        CommaWeb.ProactiveRoutine.reference(
          item["sourceId"],
          item["url"],
          "",
          nil,
          nil,
          item["sourceVersion"],
          "github"
        )

      key = MailInteraction.key(item["sourceId"], ref["source_ref"])

      pending_cmd = %{
        "action" => "present",
        "automatic" => true,
        "pool" => "reserve",
        "assessment" => %{"role" => "act", "reversible" => false, "cost" => "Blocking release"},
        "key" => key,
        "request_id" => "check:disabled-off-1",
        "account_id" => item["sourceId"],
        "thread_id" => ref["source_ref"],
        "message_id" => ref["observation_id"],
        "subject" => item["title"],
        "text" => "关闭自动消息后不应发送。",
        "direct_home" => %{
          "content" => [%{"type" => "text", "text" => "关闭自动消息后不应发送。"}],
          "reason" => "Should not emit when disabled"
        }
      }

      {:ok, conv} = Conversations.get_group_conversation_record(group, c.home)
      existing = Map.get(conv["metadata"] || %{}, "mail_interactions") || %{}

      assert {:ok, _} =
               ConversationServer.update_group_conversation_metadata_key(
                 group,
                 c.home,
                 "mail_interactions",
                 Map.put(existing, key, %{
                   "owner_id" => c.user["id"],
                   "account_id" => item["sourceId"],
                   "thread_id" => ref["source_ref"],
                   "message_id" => ref["observation_id"],
                   "subject" => item["title"],
                   "generation" => 1,
                   "state" => "active",
                   "automatic" => true,
                   "pool" => "reserve",
                   "assessment" => %{
                     "role" => "act",
                     "reversible" => false,
                     "cost" => "Blocking release"
                   },
                   "decision" => %{"decision" => "notify", "reason" => "Should not emit"},
                   "request_id" => "check:disabled-off-1",
                   "pending" => %{"command" => pending_cmd}
                 })
               )

      assert {:ok, %{"enabled" => false}} =
               ConversationServer.configure_proactive(
                 group,
                 c.home,
                 c.user["id"],
                 false,
                 "disable-auto-off-1"
               )

      {:ok, %{"messages" => msgs_before}} =
        Conversations.list_group_conversation_message_page(group, c.home, limit: 20)

      assert {:ok, :off} = ProactiveCheck.consume(c.workspace, c.ctx, c.home, c.profile)

      {:ok, %{"messages" => msgs_after}} =
        Conversations.list_group_conversation_message_page(group, c.home, limit: 20)

      assert length(msgs_after) == length(msgs_before)
      assert fallback_jobs() == []

      {:ok, conv_after} = Conversations.get_group_conversation_record(group, c.home)
      assert is_map(MailInteraction.raw_entry(conv_after, key)["pending"])
      assert is_nil(Repo.get!(MemberSourceItem, item["id"]).attention["outcome"])
    end
  end

  defp pick_daytime_timezone(now) do
    zones = ~w(
      Pacific/Honolulu
      America/Anchorage
      America/Los_Angeles
      America/Denver
      America/Chicago
      America/New_York
      America/Sao_Paulo
      Europe/London
      Europe/Paris
      Europe/Athens
      Asia/Dubai
      Asia/Karachi
      Asia/Bangkok
      Asia/Shanghai
      Asia/Tokyo
      Australia/Sydney
      Pacific/Auckland
    )

    Enum.find(zones, "Etc/UTC", fn tz ->
      case DateTime.shift_zone(now, tz) do
        {:ok, local} -> local.hour >= 10 and local.hour <= 18
        _ -> false
      end
    end)
  end

  defp insert_pending_item!(profile, toolkit, url, attrs) do
    source_id = "src_#{toolkit}"
    now = SystemsClock.utc_now()

    sources =
      [
        %{"connectionId" => source_id, "toolkit" => toolkit, "enabled" => true}
        | Enum.reject(profile.sources || [], &(&1["connectionId"] == source_id))
      ]

    _profile =
      Repo.update!(Ecto.Changeset.change(profile, sources: sources, relevance_mode: "member"))

    assert {:ok, _} =
             MemberSourceItems.record(
               profile.id,
               %{
                 collected: %{
                   source_id => %{
                     "toolkit" => toolkit,
                     "app" => String.capitalize(toolkit),
                     "items" => []
                   }
                 }
               },
               [source_id],
               now
             )

    raw_item = %{
      "item_key" => "item:" <> Base.encode16(:crypto.hash(:sha256, url), case: :lower),
      "toolkit" => toolkit,
      "app" => String.capitalize(toolkit),
      "url" => url,
      "title" => attrs["title"] || "Item",
      "excerpt" => attrs["excerpt"] || "Needs attention",
      "relationship" => attrs["relationship"] || "mentioned_you",
      "facts" => attrs["facts"] || %{},
      "context" => %{}
    }

    assert {:ok, _} =
             MemberSourceItems.record(
               profile.id,
               %{
                 collected: %{
                   source_id => %{
                     "toolkit" => toolkit,
                     "app" => String.capitalize(toolkit),
                     "items" => [raw_item]
                   }
                 }
               },
               [source_id],
               DateTime.add(now, 1, :second)
             )

    record =
      Repo.one!(
        from(i in MemberSourceItem,
          where: i.profile_id == ^profile.id and i.url == ^url
        )
      )

    Map.merge(
      %{
        "id" => record.id,
        "record" => record,
        "sourceId" => source_id,
        "sourceVersion" => record.fingerprint,
        "toolkit" => toolkit,
        "app" => String.capitalize(toolkit),
        "url" => url,
        "arrivedAt" => record.changed_at,
        "promptContext" => record.prompt_context || ""
      },
      attrs
    )
  end

  defp bind_telegram!(workspace, owner_id, telegram_user_id) do
    assert {:ok, connect} =
             ProviderConnects.ensure_managed_telegram_im_connect(
               workspace["salix_tenant_id"],
               workspace["default_group_id"],
               %{"bot_token" => "test-telegram-token", "telegram_user_id" => telegram_user_id}
             )

    assert {:ok, _} =
             TelegramLinks.put_managed_link(
               owner_id,
               workspace["id"],
               %{"id" => telegram_user_id, "username" => "peng"},
               connect["connect_id"]
             )

    assert :ok =
             ProviderConnects.activate_managed_telegram_im_connect(
               workspace["salix_tenant_id"],
               workspace["default_group_id"],
               connect["connect_id"]
             )

    connect["connect_id"]
  end

  defp fallback_jobs do
    Repo.all(
      from(j in Oban.Job,
        where: j.worker == "CommaWeb.ProactiveUnreadFallback",
        order_by: [asc: j.id]
      )
    )
  end
end
