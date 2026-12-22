defmodule CommaWeb.ProactiveQuietWindowTest do
  @moduledoc """
  Contract tests for owner-configured temporary `quiet_window`:
  - `QuietHours.quiet_hours_until_ms/5` & `quiet_hours_from_ms/3` (UTC/nil tz, urgent pierces, max with night quiet)
  - `ProactiveTr.awake/2` (active skip and scheduled deadline capping)
  - `proactive.act` `quiet_window` authorization (owner vs handoff-only), `proactive.state`, and `ProactiveNotebook`
  - `ProactiveMorningBrief.deliver/5` (08:00 local delivers normally vs skips on explicit `quiet_window`)
  - `ProactiveCheck` pending `direct_home` recovery deferral during `quiet_window` and `owner_quiet_hours_until_ms/6`
  """

  use SystemsClock.Case, async: false
  use SalixAgent.TestSupport.Settle, scope: ["Elixir.CommaWeb", "Elixir.Comma"]

  import Comma.WorkspaceTestSupport
  import Ecto.Query, only: [from: 2]

  alias Comma.{Accounts, Recommendations, Repo}
  alias Comma.Data.{MemberSourceItem, MemberSourceState}
  alias CommaWeb.ProactiveCheck.QuietHours

  alias CommaWeb.{
    HomeMail,
    Proactive,
    ProactiveCheck,
    ProactiveMorningBrief,
    ProactiveNotebook,
    ProactiveTr
  }

  alias SalixIM.{ConversationServer, Conversations, MailInteraction}

  setup_all do
    unless SystemsRuntime.Proc.whereis(BillingCore.Repo), do: start_supervised!(BillingCore.Repo)
    Ecto.Adapters.SQL.Sandbox.mode(BillingCore.Repo, :manual)
    :ok
  end

  setup do
    comma_owner = CommaWeb.TestRepoSandbox.start_owner!(:transaction)
    billing_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(BillingCore.Repo, shared: true)

    on_exit(fn ->
      CommaWeb.TestRepoSandbox.stop_owner(comma_owner)
      Ecto.Adapters.SQL.Sandbox.stop_owner(billing_owner)
    end)

    :ok
  end

  describe "QuietHours temporary quiet_window semantics" do
    test "enforces quiet_window even on nil/UTC timezone, honors urgent pierces first, and takes max with night quiet" do
      # 2026-12-21 15:00 UTC == 2026-12-21 23:00 Asia/Shanghai (inside night quiet 22:00-09:00)
      night_now_ms = DateTime.to_unix(~U[2026-12-21 15:00:00Z], :millisecond)
      # 2026-12-22 01:00 UTC == 2026-12-22 09:00 Asia/Shanghai
      night_end_ms = DateTime.to_unix(~U[2026-12-22 01:00:00Z], :millisecond)

      short_qw = %{"from_ms" => night_now_ms - 60_000, "until_ms" => night_now_ms + 3_600_000}
      long_qw = %{"from_ms" => night_now_ms - 60_000, "until_ms" => night_end_ms + 3 * 3_600_000}

      # Works even when timezone is nil or UTC.
      for tz <- [nil, "", "UTC", "Etc/UTC"] do
        assert ProactiveCheck.quiet_hours_until_ms(tz, %{}, "ordinary", night_now_ms,
                 quiet_window: short_qw
               ) == short_qw["until_ms"]
      end

      # Night quiet + temporary quiet window takes max.
      assert ProactiveCheck.quiet_hours_until_ms("Asia/Shanghai", %{}, "ordinary", night_now_ms,
               quiet_window: short_qw
             ) == night_end_ms

      assert ProactiveCheck.quiet_hours_until_ms("Asia/Shanghai", %{}, "ordinary", night_now_ms,
               quiet_window: long_qw
             ) == long_qw["until_ms"]

      # Fresh non-junk verification code pierces quiet_window.
      fresh_code = %{
        "arrivedAt" => DateTime.from_unix!(night_now_ms - 60_000, :millisecond),
        "assessment" => %{"code" => true}
      }

      assert ProactiveCheck.quiet_hours_until_ms("UTC", fresh_code, "code", night_now_ms,
               quiet_window: long_qw
             ) == nil

      # Imminent obligation due within 2h pierces quiet_window.
      imminent_due = %{
        "assessment" => %{
          "role" => "act",
          "due" =>
            DateTime.to_iso8601(DateTime.from_unix!(night_now_ms + 30 * 60_000, :millisecond))
        }
      }

      assert ProactiveCheck.quiet_hours_until_ms("UTC", imminent_due, "ordinary", night_now_ms,
               quiet_window: long_qw
             ) == nil

      # Irreversible reserve emergency pierces quiet_window.
      irreversible_emergency = %{
        "assessment" => %{"role" => "act", "reversible" => false}
      }

      assert ProactiveCheck.quiet_hours_until_ms(
               "UTC",
               irreversible_emergency,
               "reserve",
               night_now_ms,
               quiet_window: long_qw
             ) == nil

      # Future scheduled quiet_window does not block before from_ms.
      future_qw = %{
        "from_ms" => night_now_ms + 3_600_000,
        "until_ms" => night_now_ms + 5 * 3_600_000
      }

      assert ProactiveCheck.quiet_hours_until_ms("UTC", %{}, "ordinary", night_now_ms,
               quiet_window: future_qw
             ) == nil
    end

    test "quiet_hours_from_ms and ProactiveTr.awake respect active and scheduled quiet_window" do
      # 2026-12-21 04:00 UTC == 2026-12-21 12:00 Asia/Shanghai (daytime)
      day_now_ms = DateTime.to_unix(~U[2026-12-21 04:00:00Z], :millisecond)
      # 2026-12-21 14:00 UTC == 2026-12-21 22:00 Asia/Shanghai
      night_start_ms = DateTime.to_unix(~U[2026-12-21 14:00:00Z], :millisecond)

      scheduled_early = %{
        "from_ms" => day_now_ms + 2 * 3_600_000,
        "until_ms" => day_now_ms + 5 * 3_600_000
      }

      active_now = %{
        "from_ms" => day_now_ms - 60_000,
        "until_ms" => day_now_ms + 2 * 3_600_000
      }

      # Scheduled earlier than 22:00 local caps quiet_hours_from_ms.
      assert ProactiveCheck.quiet_hours_from_ms("Asia/Shanghai", day_now_ms,
               quiet_window: scheduled_early
             ) == scheduled_early["from_ms"]

      # Scheduled later than 22:00 local keeps 22:00 local.
      scheduled_late = %{
        "from_ms" => night_start_ms + 3_600_000,
        "until_ms" => night_start_ms + 3 * 3_600_000
      }

      assert ProactiveCheck.quiet_hours_from_ms("Asia/Shanghai", day_now_ms,
               quiet_window: scheduled_late
             ) == night_start_ms

      # Active quiet_window returns now_ms even in UTC.
      assert ProactiveCheck.quiet_hours_from_ms("UTC", day_now_ms, quiet_window: active_now) ==
               day_now_ms

      assert ProactiveCheck.quiet_hours_from_ms("UTC", day_now_ms, quiet_window: scheduled_early) ==
               scheduled_early["from_ms"]

      ports = %{clock: %{now: fn -> day_now_ms end}}

      assert ProactiveTr.awake(
               %{profile: %{timezone: "UTC"}, quiet_window: active_now},
               ports
             ) == {:skip, :quiet_hours}

      assert ProactiveTr.awake(
               %{profile: %{timezone: "Asia/Shanghai"}, quiet_window: scheduled_early},
               ports
             ) == {:ok, scheduled_early["from_ms"]}
    end
  end

  describe "proactive.act quiet_window, proactive.state, and ProactiveNotebook" do
    test "enforces owner authorization, exposes quiet_window in state & notebook, and supports clear" do
      {:ok, owner} =
        Accounts.create_user(%{
          "email" => "qw-act-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
        })

      workspace = create_ready_workspace!(owner, %{"name" => "Quiet Window Test"})
      {:ok, _profile} = Recommendations.ensure_runtime_profile(workspace["id"], owner["id"])
      group_id = workspace["default_group_id"]
      {:ok, workspace, ctx, _home} = HomeMail.context(owner, %{}, group_id)

      now_ms = SystemsClock.system_time(:millisecond)
      until_iso = DateTime.to_iso8601(DateTime.from_unix!(now_ms + 3 * 3_600_000, :millisecond))

      # Background handoff-only provenance cannot configure quiet_window.
      handoff_origin = %{
        "provider" => "internal",
        "source_actor_type" => "system",
        "principal_ref" => %{"subject_id" => owner["id"]},
        "proactive_handoff" => true
      }

      handoff_ctx = %{ctx | acting: {:person, handoff_origin, nil}}

      assert {:error, :proactive_handoff_not_delegation} =
               Proactive.act(
                 %{
                   "action" => "quiet_window",
                   "quiet_until_at" => until_iso,
                   "reason" => "handoff spoof",
                   "request_id" => "req-qw-handoff"
                 },
                 handoff_ctx
               )

      # Delegated schedule, API key, and non-handoff system principals cannot configure quiet_window.
      schedule_origin = %{
        "provider" => "schedule",
        "source_actor_type" => "system",
        "authority" => %{
          "integrity" => "command",
          "principal" =>
            SalixAgent.Principal.encode!({:schedule, "sched_1", {:comma_user, owner["id"]}})
        }
      }

      assert SalixAgent.Principal.from_origin(schedule_origin) ==
               {:schedule, "sched_1", {:comma_user, owner["id"]}}

      api_key_origin = %{
        "provider" => "loop",
        "source_actor_type" => "system",
        "authority" => %{
          "integrity" => "command",
          "principal" =>
            SalixAgent.Principal.encode!({:api_key, "key_1", {:comma_user, owner["id"]}})
        }
      }

      assert SalixAgent.Principal.from_origin(api_key_origin) ==
               {:api_key, "key_1", {:comma_user, owner["id"]}}

      system_origin = %{
        "provider" => "internal",
        "source_actor_type" => "system",
        "principal_ref" => %{"subject_id" => owner["id"]}
      }

      assert SalixAgent.Principal.from_origin(system_origin) == {:comma_user, owner["id"]}

      assert {:error, :proactive_handoff_not_delegation} =
               Proactive.act(
                 %{
                   "action" => "quiet_window",
                   "quiet_until_at" => until_iso,
                   "reason" => "schedule attempt",
                   "request_id" => "req-qw-sched"
                 },
                 %{ctx | acting: {:person, schedule_origin, nil}}
               )

      assert {:error, :proactive_handoff_not_delegation} =
               Proactive.act(
                 %{
                   "action" => "quiet_window",
                   "quiet_until_at" => until_iso,
                   "reason" => "api key attempt",
                   "request_id" => "req-qw-apikey"
                 },
                 %{ctx | acting: {:person, api_key_origin, nil}}
               )

      assert {:error, :proactive_handoff_not_delegation} =
               Proactive.act(
                 %{
                   "action" => "quiet_window",
                   "quiet_until_at" => until_iso,
                   "reason" => "system non-handoff attempt",
                   "request_id" => "req-qw-system"
                 },
                 %{ctx | acting: {:person, system_origin, nil}}
               )

      # Owner-authorized call succeeds with ISO-8601 timestamp.
      assert {:ok, %{"quiet_window" => qw}} =
               Proactive.act(
                 %{
                   "action" => "quiet_window",
                   "quiet_until_at" => until_iso,
                   "reason" => "今早请假",
                   "request_id" => "req-qw-owner-1"
                 },
                 ctx
               )

      assert qw["reason"] == "今早请假"
      assert qw["until_ms"] > now_ms

      # proactive.state surfaces quiet_window.
      assert {:ok, state} = Proactive.state(%{}, ctx)
      assert state["quiet_window"]["reason"] == "今早请假"
      assert state["quiet_window"]["until_ms"] == qw["until_ms"]

      # ProactiveNotebook renders a single concise status line.
      assert {:ok, notebook} = ProactiveNotebook.render_for(workspace, owner["id"])
      assert notebook =~ "Temporary quiet window active until"
      assert notebook =~ "今早请假"

      # owner_quiet_hours_until_ms honors quiet_window even with bare (workspace_id, owner_id).
      assert ProactiveCheck.owner_quiet_hours_until_ms(
               workspace["id"],
               owner["id"],
               %{},
               "ordinary",
               now_ms
             ) == qw["until_ms"]

      # Once the active one is cleared, a scheduled window renders its line in the notebook.
      assert {:ok, %{"quiet_window" => nil}} =
               Proactive.act(
                 %{"action" => "quiet_window", "clear" => true, "request_id" => "req-qw-end"},
                 ctx
               )

      future_from_ms = now_ms + 4 * 3_600_000
      future_until_ms = future_from_ms + 2 * 3_600_000

      assert {:ok, %{"quiet_window" => scheduled_qw}} =
               Proactive.act(
                 %{
                   "action" => "quiet_window",
                   "quiet_from_at" => future_from_ms,
                   "quiet_until_at" => future_until_ms,
                   "reason" => "下午飞北京",
                   "request_id" => "req-qw-owner-2"
                 },
                 ctx
               )

      assert scheduled_qw["from_ms"] == future_from_ms
      assert {:ok, notebook_sched} = ProactiveNotebook.render_for(workspace, owner["id"])
      assert notebook_sched =~ "Scheduled temporary quiet window:"
      assert notebook_sched =~ "下午飞北京"

      # Clear removes quiet_window from state and notebook.
      assert {:ok, %{"quiet_window" => nil}} =
               Proactive.act(
                 %{"action" => "quiet_window", "clear" => true, "request_id" => "req-qw-clear"},
                 ctx
               )

      assert {:ok, state_after} = Proactive.state(%{}, ctx)
      refute Map.has_key?(state_after, "quiet_window")

      assert {:ok, notebook_after} = ProactiveNotebook.render_for(workspace, owner["id"])
      refute notebook_after =~ "Temporary quiet window"
      refute notebook_after =~ "Scheduled temporary quiet window"
    end

    test "shortening or clearing quiet_window pulls forward deferred items and Oban deferred deliveries" do
      {:ok, owner} =
        Accounts.create_user(%{
          "email" => "qw-resched-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
        })

      workspace = create_ready_workspace!(owner, %{"name" => "Reschedule QW Test"})
      group_id = workspace["default_group_id"]
      {:ok, profile} = Recommendations.ensure_runtime_profile(workspace["id"], owner["id"])
      {:ok, workspace, ctx, home} = HomeMail.context(owner, %{}, group_id)

      now = SystemsClock.utc_now()
      now_ms = DateTime.to_unix(now, :millisecond)
      long_until_ms = now_ms + 8 * 3_600_000
      short_until_ms = now_ms + 2 * 3_600_000

      assert {:ok, _} =
               Proactive.act(
                 %{
                   "action" => "quiet_window",
                   "quiet_until_at" => long_until_ms,
                   "reason" => "全天请假",
                   "request_id" => "req-qw-long"
                 },
                 ctx
               )

      {:ok, profile} =
        profile
        |> Ecto.Changeset.change(%{
          sources: [
            %{
              "connectionId" => "src_slack",
              "toolkit" => "slack",
              "appId" => "slack",
              "enabled" => true
            }
          ]
        })
        |> Repo.update()

      Repo.insert!(%MemberSourceState{
        profile_id: profile.id,
        source_id: "src_slack",
        toolkit: "slack",
        app: "Slack",
        current_keys: ["deferred_resched_1"],
        collected_at: now,
        attempted_at: now
      })

      deferred_item =
        Repo.insert!(%MemberSourceItem{
          profile_id: profile.id,
          source_id: "src_slack",
          toolkit: "slack",
          item_key: "deferred_resched_1",
          url: "https://acme.slack.com/archives/C01234567/p1795000011000100",
          app: "Slack",
          title: "Deferred item during quiet window",
          excerpt: "Needs attention",
          relationship: "mentioned_you",
          facts: %{"channelName" => "eng"},
          fingerprint: "v3:deferred_resched_1",
          baseline: false,
          first_seen_at: DateTime.add(now, -600, :second),
          last_seen_at: DateTime.add(now, -600, :second),
          changed_at: DateTime.add(now, -600, :second),
          attention: %{
            "outcome" => "deferred",
            "reason" => "quiet_hours",
            "next_at" => long_until_ms,
            "at" => now_ms
          }
        })

      {:ok, oban_job} =
        CommaWeb.ProactiveDeferredDelivery.enqueue_close_advice(
          %{
            "workspace_id" => workspace["id"],
            "group_id" => group_id,
            "home_id" => home,
            "owner_id" => owner["id"],
            "router_agent_id" => ctx.agent_id,
            "key" => "src_slack:thread_resched_1",
            "obs" => "obs_resched_1",
            "subject" => "Handled thread",
            "closure_text" => "Already resolved."
          },
          long_until_ms
        )

      long_dt = DateTime.from_unix!(long_until_ms, :millisecond)

      {:ok, brief_job} =
        %{"profile_id" => profile.id, "local_date" => "2026-12-22", "run_id" => "r-resched"}
        |> ProactiveMorningBrief.new(scheduled_at: long_dt, meta: %{"quiet_snoozed" => true})
        |> then(&Oban.insert(Comma.Oban, &1))

      {:ok, task_job} =
        %{"group_id" => group_id, "task_id" => "tsk_resched_1", "version" => 1}
        |> CommaWeb.ProactiveTask.new(scheduled_at: long_dt, meta: %{"quiet_snoozed" => true})
        |> then(&Oban.insert(Comma.Oban, &1))

      {:ok, collab_job} =
        %{"op" => "tell", "to" => owner["id"], "group_id" => group_id, "task_id" => "tsk_c1"}
        |> CommaWeb.CollaborationNotice.new(
          scheduled_at: long_dt,
          meta: %{"quiet_snoozed" => true}
        )
        |> then(&Oban.insert(Comma.Oban, &1))

      {:ok, fallback_job} =
        %{
          "workspace_id" => workspace["id"],
          "group_id" => group_id,
          "home_id" => home,
          "owner_user_id" => owner["id"],
          "key" => "src_slack:fb_1",
          "generation" => 1,
          "notify_request_id" => "req-fb-1",
          "after_seq" => 1
        }
        |> CommaWeb.ProactiveUnreadFallback.new(
          scheduled_at: long_dt,
          meta: %{"quiet_snoozed" => true}
        )
        |> then(&Oban.insert(Comma.Oban, &1))

      # Ordinary unread fallback (180s grace window, NO quiet_snoozed meta) must NOT be pulled early!
      normal_fallback_dt = DateTime.add(now, 180, :second)

      {:ok, normal_fallback_job} =
        %{
          "workspace_id" => workspace["id"],
          "group_id" => group_id,
          "home_id" => home,
          "owner_user_id" => owner["id"],
          "key" => "src_slack:fb_grace",
          "generation" => 1,
          "notify_request_id" => "req-fb-grace",
          "after_seq" => 2
        }
        |> CommaWeb.ProactiveUnreadFallback.new(scheduled_at: normal_fallback_dt)
        |> then(&Oban.insert(Comma.Oban, &1))

      snooze_key = MailInteraction.key("ca_gmail", "quiet-snooze-resched-1")

      {:ok, _} =
        ConversationServer.mail_interaction(group_id, home, owner["id"], ctx.agent_id, %{
          "action" => "present",
          "automatic" => true,
          "urgency" => "high",
          "pool" => "ordinary",
          "key" => snooze_key,
          "request_id" => "present-snooze-resched-1",
          "account_id" => "ca_gmail",
          "thread_id" => "quiet-snooze-resched-1",
          "message_id" => "m-snooze-resched-1",
          "subject" => "Snoozed quiet item",
          "text" => "Snoozed quiet item."
        })

      {:ok, _} =
        ConversationServer.mail_interaction(group_id, home, owner["id"], ctx.agent_id, %{
          "action" => "snooze",
          "key" => snooze_key,
          "generation" => 1,
          "request_id" => "quiet:sched-resched-1",
          "run_at" => long_until_ms,
          "reason" => "quiet_hours"
        })

      # Manual user snooze omitting `reason` after an auto quiet_hours snooze inherits
      # followup_reason == "quiet_hours" in MailInteraction, but has a non-quiet request_id
      # and must NOT be overwritten when quiet_window changes!
      manual_snooze_key = MailInteraction.key("ca_gmail", "manual-snooze-resched-1")
      manual_run_at = long_until_ms + 3_600_000

      {:ok, _} =
        ConversationServer.mail_interaction(group_id, home, owner["id"], ctx.agent_id, %{
          "action" => "present",
          "automatic" => true,
          "urgency" => "high",
          "pool" => "ordinary",
          "key" => manual_snooze_key,
          "request_id" => "present-manual-snooze-1",
          "account_id" => "ca_gmail",
          "thread_id" => "manual-snooze-resched-1",
          "message_id" => "m-manual-snooze-1",
          "subject" => "User manually snoozed item",
          "text" => "User manually snoozed item."
        })

      {:ok, _} =
        ConversationServer.mail_interaction(group_id, home, owner["id"], ctx.agent_id, %{
          "action" => "snooze",
          "key" => manual_snooze_key,
          "generation" => 1,
          "request_id" => "quiet:sched-manual-initial",
          "run_at" => long_until_ms,
          "reason" => "quiet_hours"
        })

      {:ok, _} =
        ConversationServer.mail_interaction(group_id, home, owner["id"], ctx.agent_id, %{
          "action" => "snooze",
          "key" => manual_snooze_key,
          "generation" => 2,
          "request_id" => "user-manual-snooze-1",
          "run_at" => manual_run_at
        })

      # 1) Shortening quiet_window pulls deferred item, quiet-snoozed Oban jobs, and quiet: Home snooze forward,
      #    while leaving ordinary unread fallback and manual user snooze untouched.
      assert {:ok, _} =
               Proactive.act(
                 %{
                   "action" => "quiet_window",
                   "quiet_until_at" => short_until_ms,
                   "reason" => "提前回来",
                   "request_id" => "req-qw-short"
                 },
                 ctx
               )

      assert Repo.get!(MemberSourceItem, deferred_item.id).attention["next_at"] == short_until_ms

      for job_id <- [oban_job.id, brief_job.id, task_job.id, collab_job.id, fallback_job.id] do
        assert DateTime.to_unix(Repo.get!(Oban.Job, job_id).scheduled_at, :millisecond) ==
                 short_until_ms
      end

      assert DateTime.to_unix(
               Repo.get!(Oban.Job, normal_fallback_job.id).scheduled_at,
               :millisecond
             ) == DateTime.to_unix(normal_fallback_dt, :millisecond)

      {:ok, conv_short} = Conversations.get_group_conversation_record(group_id, home)
      assert MailInteraction.entries(conv_short)[snooze_key]["run_at"] == short_until_ms
      assert MailInteraction.entries(conv_short)[manual_snooze_key]["run_at"] == manual_run_at

      # 2) Moving the active window to TOMORROW (clear, then set) releases current deferred items &
      #    quiet-snoozed jobs immediately, still preserving ordinary/manual jobs. Setting tomorrow's
      #    window alone would keep the active one.
      tomorrow_from = now_ms + 24 * 3_600_000
      tomorrow_until = tomorrow_from + 6 * 3_600_000

      assert {:ok, _} =
               Proactive.act(
                 %{
                   "action" => "quiet_window",
                   "clear" => true,
                   "request_id" => "req-qw-move-end"
                 },
                 ctx
               )

      assert {:ok, _} =
               Proactive.act(
                 %{
                   "action" => "quiet_window",
                   "quiet_from_at" => tomorrow_from,
                   "quiet_until_at" => tomorrow_until,
                   "reason" => "改到明天请假",
                   "request_id" => "req-qw-move-tomorrow"
                 },
                 ctx
               )

      now_after_move = SystemsClock.system_time(:millisecond)
      assert Repo.get!(MemberSourceItem, deferred_item.id).attention["next_at"] <= now_after_move

      for job_id <- [oban_job.id, brief_job.id, task_job.id, collab_job.id, fallback_job.id] do
        assert DateTime.to_unix(Repo.get!(Oban.Job, job_id).scheduled_at, :millisecond) <=
                 now_after_move
      end

      assert DateTime.to_unix(
               Repo.get!(Oban.Job, normal_fallback_job.id).scheduled_at,
               :millisecond
             ) == DateTime.to_unix(normal_fallback_dt, :millisecond)

      {:ok, conv_moved} = Conversations.get_group_conversation_record(group_id, home)
      assert MailInteraction.entries(conv_moved)[snooze_key]["run_at"] <= now_after_move + 2_000
      assert MailInteraction.entries(conv_moved)[manual_snooze_key]["run_at"] == manual_run_at

      # 3) Idempotent retry when deferred item already has next_at <= now_ms (updated == 0)
      #    still enqueues ProactiveCheck so an earlier partial failure recovers cleanly.
      check_worker = Oban.Worker.to_string(CommaWeb.ProactiveCheck)

      from(j in Oban.Job,
        where: j.worker == ^check_worker and fragment("?->>'profile_id' = ?", j.args, ^profile.id)
      )
      |> Repo.delete_all()

      assert {:ok, _} =
               Proactive.act(
                 %{
                   "action" => "quiet_window",
                   "clear" => true,
                   "request_id" => "req-qw-retry-enqueue"
                 },
                 ctx
               )

      assert Repo.exists?(
               from(j in Oban.Job,
                 where:
                   j.worker == ^check_worker and
                     fragment("?->>'profile_id' = ?", j.args, ^profile.id)
               )
             )
    end
  end

  test "the screening reads the notebook without the portrait, which the owner's file keeps" do
    {:ok, owner} =
      Accounts.create_user(%{
        "email" => "notebook-#{SystemsRuntime.Proc.unique_integer([:positive])}@example.com"
      })

    workspace = create_ready_workspace!(owner, %{"name" => "Notebook"})
    {:ok, _} = Recommendations.ensure_runtime_profile(workspace["id"], owner["id"])

    preloaded = %{
      portrait: [
        %{"kind" => "duty", "text" => "About you · Lin runs the Example Garden releases"}
      ]
    }

    assert {:ok, file} = ProactiveNotebook.render_for(workspace, owner["id"], preloaded)
    assert file =~ "Example Garden"

    context =
      ProactiveNotebook.context(workspace, owner["id"], workspace["router_agent_id"], preloaded)

    assert context =~ "## Watching"
    refute context =~ "Example Garden"
  end

  describe "ProactiveMorningBrief respects explicit quiet_window without blocking 08:00 night quiet" do
    test "delivers at 08:00 local normally, but skips when owner set an explicit quiet_window" do
      {:ok, owner} =
        Accounts.create_user(%{
          "email" => "qw-brief-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
        })

      workspace = create_ready_workspace!(owner, %{"name" => "Brief QW Test"})
      group_id = workspace["default_group_id"]
      {:ok, profile} = Recommendations.ensure_runtime_profile(workspace["id"], owner["id"])

      {:ok, profile} =
        profile
        |> Ecto.Changeset.change(%{
          timezone: "Asia/Shanghai",
          sources: [
            %{
              "connectionId" => "src_slack",
              "toolkit" => "slack",
              "appId" => "slack",
              "enabled" => true
            }
          ]
        })
        |> Repo.update()

      {:ok, workspace, _ctx, home} = HomeMail.context(owner, %{}, group_id)

      # Next 08:00 Asia/Shanghai (00:00 UTC) in the future relative to SystemsClock
      # so it is intentionally inside 22:00-09:00 night quiet while still >= SystemsClock.now.
      clock_now = SystemsClock.utc_now()
      next_day = Date.add(DateTime.to_date(clock_now), 1)
      brief_now = DateTime.new!(next_day, ~T[00:00:00.000000], "Etc/UTC")
      brief_now_ms = DateTime.to_unix(brief_now, :millisecond)

      Repo.insert!(%MemberSourceState{
        profile_id: profile.id,
        source_id: "src_slack",
        toolkit: "slack",
        app: "Slack",
        current_keys: ["brief_item_1"],
        collected_at: brief_now,
        attempted_at: brief_now
      })

      Repo.insert!(%MemberSourceItem{
        profile_id: profile.id,
        source_id: "src_slack",
        toolkit: "slack",
        item_key: "brief_item_1",
        url: "https://acme.slack.com/archives/C01234567/p1795000009000100",
        app: "Slack",
        title: "Review Q4 budget draft",
        excerpt: "Needs sign-off today",
        relationship: "mentioned_you",
        facts: %{"channelName" => "finance"},
        fingerprint: "v3:brief_item_1",
        baseline: false,
        first_seen_at: DateTime.add(brief_now, -3600, :second),
        last_seen_at: DateTime.add(brief_now, -3600, :second),
        changed_at: DateTime.add(brief_now, -3600, :second),
        attention: %{
          "outcome" => "quiet",
          "role" => "reference",
          "at" => brief_now_ms - 3_600_000,
          "assessment" => %{"scope_brief_only" => true, "scope_label" => "#finance"}
        }
      })

      # 1) Same-day explicit quiet_window (07:30-10:30 local) -> snoozes via perform_job!
      same_day_until_ms = brief_now_ms + 2 * 3_600_000 + 30 * 60_000

      assert {:ok, %{"quiet_window" => _}} =
               ConversationServer.configure_proactive_quiet_window(
                 group_id,
                 home,
                 owner["id"],
                 %{
                   "from_ms" => brief_now_ms - 30 * 60_000,
                   "until_ms" => same_day_until_ms,
                   "reason" => "上午请假",
                   "request_id" => "brief-qw-sameday"
                 }
               )

      local_date_iso =
        brief_now
        |> DateTime.shift_zone!("Asia/Shanghai")
        |> DateTime.to_date()
        |> Date.to_iso8601()

      job = %Oban.Job{
        args: %{
          "profile_id" => profile.id,
          "local_date" => local_date_iso,
          "run_id" => "run-brief-qw-sameday",
          "locale" => "zh-CN"
        }
      }

      assert {:snooze, snooze_s} =
               ProactiveMorningBrief.perform_job(job, now: brief_now, use_llm: false)

      assert snooze_s >= 2 * 3_600

      {:ok, msgs_snoozed} = Conversations.list_group_conversation_messages(group_id, home)

      refute Enum.any?(
               msgs_snoozed,
               &(get_in(&1, ["metadata", "proactive_morning_brief"]) == true)
             )

      # 2) Multi-day vacation quiet_window (crosses local calendar day) -> skipped (:ok)!
      assert {:ok, %{"quiet_window" => _}} =
               ConversationServer.configure_proactive_quiet_window(
                 group_id,
                 home,
                 owner["id"],
                 %{
                   "from_ms" => brief_now_ms - 3_600_000,
                   "until_ms" => brief_now_ms + 36 * 3_600_000,
                   "reason" => "年假",
                   "request_id" => "brief-qw-multiday"
                 }
               )

      assert :ok =
               ProactiveMorningBrief.perform_job(
                 %Oban.Job{args: Map.put(job.args, "run_id", "run-brief-qw-multiday")},
                 now: brief_now,
                 use_llm: false
               )

      assert {:ok, :skipped} =
               ProactiveMorningBrief.deliver(
                 workspace,
                 profile,
                 %{id: "run-brief-qw-1", trigger: "schedule"},
                 "zh-CN",
                 now: brief_now,
                 use_llm: false
               )

      {:ok, msgs_skipped} = Conversations.list_group_conversation_messages(group_id, home)

      refute Enum.any?(
               msgs_skipped,
               &(get_in(&1, ["metadata", "proactive_morning_brief"]) == true)
             )

      # 3) Clear explicit quiet_window -> 08:00 local brief delivers normally despite 22:00-09:00 night quiet,
      #    and if router_context failed on first attempt, repair still succeeds even inside an active quiet_window!
      assert {:ok, %{"quiet_window" => nil}} =
               ConversationServer.configure_proactive_quiet_window(
                 group_id,
                 home,
                 owner["id"],
                 %{"clear" => true, "request_id" => "brief-qw-clear"}
               )

      assert {:error, {:router_context_failed, :simulated_outage}} =
               ProactiveMorningBrief.deliver(
                 workspace,
                 profile,
                 %{id: "run-brief-qw-2", trigger: "schedule"},
                 "zh-CN",
                 now: brief_now,
                 use_llm: false,
                 ctx_fn: fn _g, _req, _payload, _meta -> {:error, :simulated_outage} end
               )

      {:ok, msgs_delivered} = Conversations.list_group_conversation_messages(group_id, home)

      assert Enum.any?(
               msgs_delivered,
               &(get_in(&1, ["metadata", "proactive_morning_brief"]) == true)
             )

      # Re-enable quiet_window: router_context repair must still proceed and return :already_delivered.
      assert {:ok, %{"quiet_window" => _}} =
               ConversationServer.configure_proactive_quiet_window(
                 group_id,
                 home,
                 owner["id"],
                 %{
                   "from_ms" => brief_now_ms - 60_000,
                   "until_ms" => brief_now_ms + 36 * 3_600_000,
                   "reason" => "请假中",
                   "request_id" => "brief-qw-repair"
                 }
               )

      assert {:ok, :already_delivered} =
               ProactiveMorningBrief.deliver(
                 workspace,
                 profile,
                 %{id: "run-brief-qw-repair", trigger: "schedule"},
                 "zh-CN",
                 now: brief_now,
                 use_llm: false
               )
    end
  end

  describe "Pre-commit quiet_window rechecks in Delivery and HomeMail" do
    test "Delivery pre-commit recheck defers if quiet_window activates during briefing enrich" do
      {:ok, owner} =
        Accounts.create_user(%{
          "email" => "qw-enrich-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
        })

      workspace = create_ready_workspace!(owner, %{"name" => "Enrich Recheck Test"})
      group_id = workspace["default_group_id"]
      {:ok, profile} = Recommendations.ensure_runtime_profile(workspace["id"], owner["id"])

      {:ok, profile} =
        profile
        |> Ecto.Changeset.change(%{
          timezone: "UTC",
          sources: [
            %{
              "connectionId" => "src_slack",
              "toolkit" => "slack",
              "appId" => "slack",
              "enabled" => true
            }
          ]
        })
        |> Repo.update()

      {:ok, workspace, ctx, home} = HomeMail.context(owner, %{}, group_id)
      now = SystemsClock.utc_now()
      now_ms = DateTime.to_unix(now, :millisecond)
      until_ms = now_ms + 3 * 3_600_000

      Repo.insert!(%MemberSourceState{
        profile_id: profile.id,
        source_id: "src_slack",
        toolkit: "slack",
        app: "Slack",
        current_keys: ["enrich_race_1"],
        collected_at: now,
        attempted_at: now
      })

      record =
        Repo.insert!(%MemberSourceItem{
          profile_id: profile.id,
          source_id: "src_slack",
          toolkit: "slack",
          item_key: "enrich_race_1",
          url: "https://acme.slack.com/archives/C01234567/p1795000013000100",
          app: "Slack",
          title: "Need your sign-off on design doc",
          excerpt: "Please review and approve",
          prompt_context: "Please review and approve",
          relationship: "mentioned_you",
          facts: %{"channelName" => "design"},
          fingerprint: "v3:enrich_race_1",
          baseline: false,
          first_seen_at: DateTime.add(now, -120, :second),
          last_seen_at: DateTime.add(now, -120, :second),
          changed_at: DateTime.add(now, -120, :second)
        })

      {:ok, conv_before} = Conversations.get_group_conversation_record(group_id, home)

      # Activate quiet_window AFTER conv_before was captured (simulating user enabling
      # quiet_window while screening/briefing enrichment is in flight).
      {:ok, _} =
        ConversationServer.configure_proactive_quiet_window(
          group_id,
          home,
          owner["id"],
          %{
            "from_ms" => now_ms - 1_000,
            "until_ms" => until_ms,
            "reason" => "突然开会",
            "request_id" => "qw-mid-enrich"
          }
        )

      judged_item = %{
        "id" => record.id,
        "record" => record,
        "source_id" => record.source_id,
        "toolkit" => record.toolkit,
        "url" => record.url,
        "title" => record.title,
        "excerpt" => record.excerpt,
        "prompt_context" => record.prompt_context,
        "fingerprint" => record.fingerprint,
        "relationship" => record.relationship,
        "facts" => record.facts,
        "decision" => "interrupt",
        "urgency" => "high",
        "role" => "act",
        "pool" => "ordinary",
        "reason" => "needs sign-off",
        "message" => "Design doc needs your sign-off.",
        "assessment" => %{"role" => "act", "link" => "mentioned"},
        "research" => [%{"summary" => "Context note"}]
      }

      assert {:ok, :deferred} =
               CommaWeb.ProactiveCheck.Delivery.dispose(
                 workspace,
                 ctx,
                 home,
                 profile,
                 conv_before,
                 judged_item,
                 "Design doc needs your sign-off.",
                 now_ms,
                 nil
               )

      deferred = Repo.get!(MemberSourceItem, record.id)
      assert deferred.attention["outcome"] == "deferred"
      assert deferred.attention["reason"] == "quiet_hours"
      assert deferred.attention["judged_reason"] == "needs sign-off"
      assert deferred.attention["next_at"] == until_ms

      {:ok, msgs} = Conversations.list_group_conversation_messages(group_id, home)

      refute Enum.any?(msgs, fn msg ->
               get_in(msg, ["metadata", "proactive_direct"]) == true
             end)
    end

    test "a focus window set now keeps tomorrow's window, and each applies in its own time" do
      {:ok, owner} =
        Accounts.create_user(%{
          "email" => "qw-two-#{SystemsRuntime.Proc.unique_integer([:positive])}@example.com"
        })

      workspace = create_ready_workspace!(owner, %{"name" => "Two Quiet Windows Test"})
      {:ok, _profile} = Recommendations.ensure_runtime_profile(workspace["id"], owner["id"])
      {:ok, _workspace, ctx, home} = HomeMail.context(owner, %{}, workspace["default_group_id"])

      now_ms = SystemsClock.system_time(:millisecond)
      hour = 3_600_000
      focus_end = now_ms + 2 * hour
      {trip_from, trip_until} = {now_ms + 26 * hour, now_ms + 31 * hour}

      assert {:ok, %{"quiet_window" => %{"from_ms" => ^trip_from}}} =
               Proactive.act(
                 %{
                   "action" => "quiet_window",
                   "quiet_from_at" => trip_from,
                   "quiet_until_at" => trip_until,
                   "reason" => "明天下午出差",
                   "request_id" => "qw-trip"
                 },
                 ctx
               )

      assert {:ok, %{"quiet_window" => %{"until_ms" => ^focus_end}}} =
               Proactive.act(
                 %{
                   "action" => "quiet_window",
                   "quiet_until_at" => focus_end,
                   "request_id" => "qw-focus"
                 },
                 ctx
               )

      assert {:ok, state} = Proactive.state(%{}, ctx)

      assert [%{"until_ms" => ^focus_end}, %{"from_ms" => ^trip_from, "until_ms" => ^trip_until}] =
               state["quiet_windows"]

      {:ok, conversation} = Conversations.get_group_conversation_record(ctx.group_id, home)
      opts = [conversation: conversation, owner_id: owner["id"]]
      until = &QuietHours.quiet_hours_until_ms("UTC", %{}, "ordinary", &1, opts)

      assert until.(now_ms + hour) == focus_end
      assert until.(focus_end) == nil
      assert QuietHours.quiet_hours_from_ms("UTC", focus_end, opts) == trip_from
      assert until.(trip_from) == trip_until
      assert until.(trip_until) == nil

      # Ending the focus early names it, so tomorrow's window stays. The request
      # has nothing that the previous release would take for clearing them all.
      [focus, _trip] = state["quiet_windows"]
      named = %{"clear" => true, "quiet_from_at" => focus["from_ms"]}

      assert {:ok, %{"clear_window" => window} = params} =
               Proactive.build_quiet_window_params(
                 Map.put(named, "quiet_until_at", focus["until_ms"])
               )

      assert window == Map.take(focus, ~w(from_ms until_ms))
      refute Map.has_key?(params, "clear") or Map.has_key?(params, "until_ms")

      assert {:error, :invalid_proactive_quiet_window} =
               Proactive.build_quiet_window_params(named)

      assert {:ok, %{"clear" => true}} =
               Proactive.build_quiet_window_params(%{"clear" => true})

      assert {:ok, %{"quiet_windows" => [%{"from_ms" => ^trip_from}]}} =
               Proactive.act(
                 %{
                   "action" => "quiet_window",
                   "clear" => true,
                   "quiet_from_at" => focus["from_ms"],
                   "quiet_until_at" => focus["until_ms"],
                   "request_id" => "qw-focus-end"
                 },
                 ctx
               )
    end

    test "HomeMail.receive_schedule re-snoozes automatic followup during active quiet_window" do
      {:ok, owner} =
        Accounts.create_user(%{
          "email" => "qw-followup-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
        })

      workspace = create_ready_workspace!(owner, %{"name" => "HomeMail Followup QW Test"})
      group_id = workspace["default_group_id"]
      {:ok, _profile} = Recommendations.ensure_runtime_profile(workspace["id"], owner["id"])
      {:ok, _workspace, ctx, home} = HomeMail.context(owner, %{}, group_id)

      now_ms = SystemsClock.system_time(:millisecond)
      until_ms = now_ms + 3 * 3_600_000
      key = MailInteraction.key("ca_gmail", "followup-qw-1")

      {:ok, _} =
        ConversationServer.mail_interaction(group_id, home, owner["id"], ctx.agent_id, %{
          "action" => "present",
          "automatic" => true,
          "urgency" => "high",
          "pool" => "ordinary",
          "key" => key,
          "request_id" => "present-followup-qw-1",
          "account_id" => "ca_gmail",
          "thread_id" => "followup-qw-1",
          "message_id" => "m-followup-qw-1",
          "subject" => "Followup item",
          "text" => "Followup item."
        })

      {:ok, snoozed} =
        ConversationServer.mail_interaction(group_id, home, owner["id"], ctx.agent_id, %{
          "action" => "snooze",
          "key" => key,
          "generation" => 1,
          "request_id" => "snooze-followup-qw-1",
          "run_at" => now_ms + 10_000,
          "reason" => "Check whether legal replied"
        })

      schedule_id = snoozed["schedule_id"]
      assert is_binary(schedule_id)

      assert {:ok, _} =
               ConversationServer.configure_proactive_quiet_window(
                 group_id,
                 home,
                 owner["id"],
                 %{
                   "from_ms" => now_ms - 60_000,
                   "until_ms" => until_ms,
                   "reason" => "午休免打扰",
                   "request_id" => "qw-followup-set"
                 }
               )

      assert {:ok, :fired} =
               HomeMail.receive_schedule(
                 %{
                   "group_id" => group_id,
                   "conversation_id" => home,
                   "key" => key,
                   "generation" => snoozed["generation"]
                 },
                 schedule_id: schedule_id
               )

      {:ok, conv_after} = Conversations.get_group_conversation_record(group_id, home)
      entry_after = MailInteraction.entries(conv_after)[key]
      assert entry_after["state"] == "snoozed"
      assert entry_after["followup_reason"] == "Check whether legal replied"
      assert entry_after["snooze_cause"] == "quiet_hours"
      assert entry_after["request_id"] == "quiet:" <> schedule_id
      assert entry_after["run_at"] == until_ms

      # The owner links a Task, which replaces the request ID of the snooze.
      assert {:ok, %{"request_id" => "task:conv_qw"}} =
               ConversationServer.mail_interaction(group_id, home, owner["id"], ctx.agent_id, %{
                 "action" => "link_task",
                 "key" => key,
                 "generation" => entry_after["generation"],
                 "request_id" => "task:conv_qw",
                 "task_id" => "conv_qw"
               })

      # Shortening and then clearing the window pulls the recheck forward and keeps the reason.
      short_until_ms = now_ms + 3_600_000

      for {args, latest} <- [
            {%{"quiet_until_at" => short_until_ms}, short_until_ms},
            {%{"clear" => true}, now_ms + 60_000}
          ] do
        assert {:ok, _} =
                 Proactive.act(
                   Map.merge(args, %{
                     "action" => "quiet_window",
                     "request_id" => "qw-followup-#{latest}"
                   }),
                   ctx
                 )

        {:ok, conv} = Conversations.get_group_conversation_record(group_id, home)
        pulled = MailInteraction.entries(conv)[key]
        assert pulled["run_at"] <= latest
        assert pulled["followup_reason"] == "Check whether legal replied"
        assert pulled["snooze_cause"] == "quiet_hours"
      end
    end
  end

  describe "an off-page item held through a long quiet window" do
    setup do
      {:ok, owner} =
        Accounts.create_user(%{
          "email" => "qw-held-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
        })

      workspace = create_ready_workspace!(owner, %{"name" => "Held QW Test"})
      {:ok, profile} = Recommendations.ensure_runtime_profile(workspace["id"], owner["id"])

      profile =
        profile
        |> Ecto.Changeset.change(%{
          timezone: "Etc/UTC",
          sources: [
            %{
              "connectionId" => "src_slack",
              "toolkit" => "slack",
              "appId" => "slack",
              "enabled" => true
            }
          ]
        })
        |> Repo.update!()

      {:ok, workspace, ctx, home} = HomeMail.context(owner, %{}, workspace["default_group_id"])
      now = SystemsClock.utc_now()

      # The latest page no longer returns the item.
      Repo.insert!(%MemberSourceState{
        profile_id: profile.id,
        source_id: "src_slack",
        toolkit: "slack",
        app: "Slack",
        current_keys: [],
        collected_at: now,
        attempted_at: now
      })

      record =
        Repo.insert!(%MemberSourceItem{
          profile_id: profile.id,
          source_id: "src_slack",
          toolkit: "slack",
          item_key: "held",
          url: "https://acme.slack.com/archives/C01234567/p1795000013000200",
          app: "Slack",
          title: "Need your sign-off",
          excerpt: "Please review",
          relationship: "mentioned_you",
          facts: %{},
          fingerprint: "v3:held",
          baseline: false,
          first_seen_at: now,
          last_seen_at: now,
          changed_at: now
        })

      f = %{workspace: workspace, profile: profile, ctx: ctx, home: home, id: record.id}
      Map.put(f, :start_ms, DateTime.to_unix(now, :millisecond))
    end

    @hour 3_600_000

    defp quiet_until!(f, until_ms) do
      assert {:ok, _} =
               Proactive.act(
                 %{
                   "action" => "quiet_window",
                   "quiet_until_at" => until_ms,
                   "request_id" => "qw-held-#{until_ms}"
                 },
                 f.ctx
               )
    end

    defp held(f), do: Repo.get(MemberSourceItem, f.id)

    defp matter(f) do
      record = held(f)

      %{
        "id" => record.id,
        "record" => record,
        "sourceId" => record.source_id,
        "toolkit" => record.toolkit,
        "url" => record.url,
        "title" => record.title,
        "excerpt" => record.excerpt,
        "relationship" => record.relationship,
        "facts" => record.facts,
        "decision" => "interrupt",
        "urgency" => "high",
        "role" => "act",
        "reason" => "needs sign-off",
        "assessment" => %{"role" => "act", "link" => "mentioned", "due" => f[:due]}
      }
    end

    # The check judged the item worth an interruption: hold it back or deliver it.
    defp dispose(f, busy, conversation \\ nil) do
      conversation = conversation || home_conversation(f)

      CommaWeb.ProactiveCheck.Delivery.dispose(
        f.workspace,
        f.ctx,
        f.home,
        f.profile,
        conversation,
        matter(f),
        "Please sign off.",
        SystemsClock.system_time(:millisecond),
        busy
      )
    end

    defp home_conversation(f) do
      {:ok, conversation} =
        Conversations.get_group_conversation_record(f.workspace["default_group_id"], f.home)

      conversation
    end

    # Runs `fun` once, right after the check stored its deferral.
    defp after_deferral!(fun) do
      handler = "qw-race-#{SystemsRuntime.Proc.unique_integer([:positive])}"
      test_pid = self()

      :ok =
        :telemetry.attach(
          handler,
          [:comma, :repo, :query],
          fn _event, _measurements, %{query: query}, _config ->
            if self() == test_pid and query =~ ~r/^UPDATE "comma_member_source_items"/ do
              :telemetry.detach(handler)
              fun.()
              send(test_pid, :raced)
            end
          end,
          nil
        )

      on_exit(fn -> :telemetry.detach(handler) end)
    end

    # Moves the clock, and collects an empty page then.
    defp at!(f, ms) do
      SystemsClock.advance(ms - SystemsClock.system_time(:millisecond))
      now = SystemsClock.utc_now()

      Repo.update_all(from(s in MemberSourceState, where: s.profile_id == ^f.profile.id),
        set: [collected_at: now, attempted_at: now]
      )

      Comma.MemberSourceItems.expire(now)
    end

    defp pending?(f), do: Comma.MemberSourceItems.pending?(f.profile.id)

    test "waits through a meeting that covers the end of the window", f do
      ends_at = f.start_ms + 6 * 24 * @hour
      quiet_until!(f, ends_at)
      assert {:ok, :deferred} = dispose(f, nil)
      at!(f, ends_at)
      assert pending?(f)
      after_meeting = ends_at + 2 * @hour
      assert {:ok, :deferred} = dispose(f, {:busy, after_meeting})

      assert %{"reason" => "in_meeting", "next_at" => ^after_meeting} = held(f).attention
      refute pending?(f)
      assert Comma.MemberSourceItems.next_wakeup_at(f.profile.id, ends_at) == after_meeting
      assert held(f).attention["quiet_hold_until"] == ends_at + 24 * @hour

      at!(f, after_meeting)
      assert pending?(f)

      # Another meeting does not move the end of the protection.
      assert {:ok, :deferred} = dispose(f, {:busy, ends_at + 30 * @hour})
      assert Comma.MemberSourceItems.next_wakeup_at(f.profile.id, after_meeting) == nil
      at!(f, ends_at + 25 * @hour)
      assert held(f) == nil
    end

    test "waits through an unclear and a failed screening until the protection ends", f do
      ends_at = f.start_ms + 6 * 24 * @hour
      quiet_until!(f, ends_at)
      assert {:ok, :deferred} = dispose(f, nil)
      at!(f, ends_at)

      :ok = CommaWeb.ProactiveCheck.Closure.retry([matter(f)])
      assert %{"outcome" => "retry", "attempts" => 1} = held(f).attention
      at!(f, ends_at + @hour)
      assert pending?(f)

      :ok = CommaWeb.ProactiveCheck.Closure.failed([matter(f)], :timeout)
      assert %{"outcome" => "retry", "failures" => 1} = held(f).attention
      assert held(f).attention["quiet_hold_until"] == ends_at + 24 * @hour
      at!(f, ends_at + 23 * @hour)
      assert pending?(f)

      at!(f, ends_at + 25 * @hour)
      refute pending?(f)
      assert held(f) == nil
    end

    test "a stopped collection never leaves it both waiting and expired", f do
      ends_at = f.start_ms + 6 * 24 * @hour
      quiet_until!(f, ends_at)
      assert {:ok, :deferred} = dispose(f, nil)

      # The last collection runs four hours in.
      at!(f, f.start_ms + 4 * @hour)
      SystemsClock.advance((6 * 24 + 12 - 4) * @hour)
      assert pending?(f)
      assert Comma.MemberSourceItems.expire() == 0
      SystemsClock.advance(13 * @hour)
      refute pending?(f)
      assert Comma.MemberSourceItems.expire() == 1
    end

    test "a check that shortens its own deferral never undoes the owner's newer end", f do
      day = 24 * @hour
      quiet_until!(f, f.start_ms + 5 * day)
      stale = home_conversation(f)
      quiet_until!(f, f.start_ms + 3 * day)

      # The owner's newer end reaches the row before the check pulls it back to day 3.
      after_deferral!(fn ->
        from(i in MemberSourceItem, where: i.id == ^f.id)
        |> Comma.MemberSourceItems.move_quiet_deferrals(f.start_ms + day, f.start_ms, 0)
      end)

      assert {:ok, :deferred} = dispose(f, nil, stale)
      assert_received :raced
      assert held(f).attention["next_at"] == f.start_ms + day
      assert held(f).attention["quiet_hold_until"] == f.start_ms + 2 * day
    end

    test "a check that started before the owner extended the window defers to the new end", f do
      day = 24 * @hour
      quiet_until!(f, f.start_ms + 5 * day)
      stale = home_conversation(f)
      quiet_until!(f, f.start_ms + 7 * day)

      assert {:ok, :deferred} = dispose(f, nil, stale)
      assert held(f).attention["next_at"] == f.start_ms + 7 * day
      assert held(f).attention["quiet_hold_until"] == f.start_ms + 8 * day
      wake_at = f.start_ms + 7 * day - @hour
      assert Comma.MemberSourceItems.next_wakeup_at(f.profile.id, wake_at) == f.start_ms + 7 * day
    end

    test "a late extension keeps the earlier check for a due time", f do
      day = 24 * @hour
      quiet_until!(f, f.start_ms + 5 * day)
      stale = home_conversation(f)
      quiet_until!(f, f.start_ms + 7 * day)
      due_ms = f.start_ms + 6 * day
      due = due_ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()

      assert {:ok, :deferred} = dispose(Map.put(f, :due, due), nil, stale)
      assert held(f).attention["next_at"] == due_ms - 2 * @hour
    end

    test "a longer window moves the check and the protection, but not a check for a due time",
         f do
      day = 24 * @hour
      quiet_until!(f, f.start_ms + 5 * day)
      assert {:ok, :deferred} = dispose(f, nil)
      base = Map.take(held(f), MemberSourceItem.__schema__(:fields)) |> Map.delete(:id)
      due_ms = f.start_ms + 6 * day

      other = fn key, attention ->
        struct(MemberSourceItem, base)
        |> Map.merge(%{item_key: key, attention: Map.merge(base.attention, attention)})
        |> Repo.insert!()
      end

      due =
        other.("due", %{
          "due_at" => due_ms,
          "assessment" => %{
            "due" => due_ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()
          }
        })

      over = other.("over", %{"next_at" => f.start_ms, "quiet_hold_until" => f.start_ms})

      at!(f, f.start_ms + 5 * day - @hour)
      quiet_until!(f, f.start_ms + 7 * day)

      assert %{"next_at" => next_at, "quiet_hold_until" => hold} = held(f).attention
      assert {next_at, hold} == {f.start_ms + 7 * day, f.start_ms + 8 * day}
      assert Repo.get!(MemberSourceItem, due.id).attention == due.attention
      assert Repo.get!(MemberSourceItem, over.id).attention == over.attention

      # The check at the old end never ran.
      at!(f, f.start_ms + 7 * day - @hour)
      refute held(f) == nil
      at!(f, f.start_ms + 7 * day)
      assert held(f).id in Enum.map(Comma.MemberSourceItems.pending(f.profile.id, 9), & &1.id)

      # A sooner end brings both back.
      quiet_until!(f, f.start_ms + 9 * day)
      quiet_until!(f, f.start_ms + 8 * day)
      assert held(f).attention["next_at"] == f.start_ms + 8 * day
      assert held(f).attention["quiet_hold_until"] == f.start_ms + 9 * day
    end
  end

  describe "R5 reliability closure: strict wakeup, pending snooze replay, Dekker barrier, FirstAudit, MeetingPrep" do
    test "P1-1: ProactiveCheck.schedule_wakeup strict?: true propagates errors while default swallows" do
      {:ok, owner} =
        Accounts.create_user(%{
          "email" => "qw-strict-wk-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
        })

      workspace = create_ready_workspace!(owner, %{"name" => "Strict Wakeup Test"})
      {:ok, profile} = Recommendations.ensure_runtime_profile(workspace["id"], owner["id"])

      # Huge timestamp causes DateTime.from_unix!/2 to raise ArgumentError.
      invalid_now_ms = 1_000_000_000_000_000_000_000

      assert :ok = ProactiveCheck.schedule_wakeup(profile.id, invalid_now_ms)

      assert {:error, {:wakeup_schedule_failed, %ArgumentError{}}} =
               ProactiveCheck.schedule_wakeup(profile.id, invalid_now_ms, strict?: true)
    end

    test "P1-2: reschedule_quiet_snoozed_entries replays pending quiet snooze and propagates errors" do
      {:ok, owner} =
        Accounts.create_user(%{
          "email" => "qw-pend-snz-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
        })

      workspace = create_ready_workspace!(owner, %{"name" => "Pending Snooze Replay Test"})
      group_id = workspace["default_group_id"]
      {:ok, _profile} = Recommendations.ensure_runtime_profile(workspace["id"], owner["id"])
      {:ok, _workspace, ctx, home} = HomeMail.context(owner, %{}, group_id)

      now_ms = SystemsClock.system_time(:millisecond)
      key = MailInteraction.key("ca_gmail", "pending-snooze-replay-1")

      pending_snooze_cmd = %{
        "action" => "snooze",
        "key" => key,
        "generation" => 1,
        "request_id" => "qw-resched:prev-incomplete",
        "run_at" => now_ms + 30_000,
        "reason" => "quiet_hours"
      }

      pending_entry = %{
        "owner_id" => owner["id"],
        "account_id" => "ca_gmail",
        "thread_id" => "pending-snooze-replay-1",
        "message_id" => "m-pend-snz-1",
        "subject" => "Pending quiet snooze",
        "generation" => 2,
        "state" => "snoozed",
        "automatic" => true,
        "pool" => "ordinary",
        "followup_reason" => "quiet_hours",
        "request_id" => "qw-resched:prev-incomplete",
        "run_at" => now_ms + 500,
        "schedule_id" => SalixStore.Ids.new_schedule_id(),
        "pending" => %{"command" => pending_snooze_cmd, "old_schedule_id" => nil}
      }

      {:ok, conv0} = Conversations.get_group_conversation_record(group_id, home)
      existing0 = Map.get(conv0["metadata"] || %{}, "mail_interactions") || %{}

      assert {:ok, _} =
               ConversationServer.update_group_conversation_metadata_key(
                 group_id,
                 home,
                 "mail_interactions",
                 Map.put(existing0, key, pending_entry)
               )

      # Clearing quiet_window replays the pending snooze even though run_at <= target,
      # creating the schedule and clearing pending.
      assert {:ok, _} =
               Proactive.act(
                 %{
                   "action" => "quiet_window",
                   "clear" => true,
                   "request_id" => "req-qw-replay-pending"
                 },
                 ctx
               )

      {:ok, conv_after} = Conversations.get_group_conversation_record(group_id, home)
      replayed = MailInteraction.entries(conv_after)[key]
      assert is_nil(replayed["pending"])
      assert is_binary(replayed["schedule_id"]) and replayed["schedule_id"] != ""

      # Invalid pending snooze command that fails mail_interaction propagates {:error, _}.
      bad_key = MailInteraction.key("ca_gmail", "pending-snooze-bad-1")

      bad_pending_entry = %{
        "owner_id" => owner["id"],
        "account_id" => "ca_gmail",
        "thread_id" => "pending-snooze-bad-1",
        "message_id" => "m-pend-bad-1",
        "subject" => "Bad pending quiet snooze",
        "generation" => 2,
        "state" => "snoozed",
        "automatic" => true,
        "pool" => "ordinary",
        "followup_reason" => "quiet_hours",
        "request_id" => "quiet:bad-cmd",
        "run_at" => now_ms + 500,
        "schedule_id" => nil,
        "pending" => %{
          "command" => %{
            "action" => "snooze",
            "key" => bad_key,
            "generation" => 1,
            "request_id" => "quiet:bad-cmd",
            "run_at" => "not-an-integer",
            "reason" => "quiet_hours"
          },
          "old_schedule_id" => nil
        }
      }

      {:ok, conv1} = Conversations.get_group_conversation_record(group_id, home)
      existing1 = Map.get(conv1["metadata"] || %{}, "mail_interactions") || %{}

      assert {:ok, _} =
               ConversationServer.update_group_conversation_metadata_key(
                 group_id,
                 home,
                 "mail_interactions",
                 Map.put(existing1, bad_key, bad_pending_entry)
               )

      assert {:error, _} =
               Proactive.act(
                 %{
                   "action" => "quiet_window",
                   "clear" => true,
                   "request_id" => "req-qw-replay-bad"
                 },
                 ctx
               )
    end

    test "P1-3: QuietHours.snooze_job propagates meta errors, rechecks clear, and Dekker barrier catches executing->scheduled race" do
      {:ok, owner} =
        Accounts.create_user(%{
          "email" => "qw-dekker-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
        })

      workspace = create_ready_workspace!(owner, %{"name" => "Dekker Barrier Test"})
      group_id = workspace["default_group_id"]
      {:ok, profile} = Recommendations.ensure_runtime_profile(workspace["id"], owner["id"])
      {:ok, _workspace, _ctx, _home} = HomeMail.context(owner, %{}, group_id)

      now = SystemsClock.utc_now()
      now_ms = DateTime.to_unix(now, :millisecond)
      long_until_ms = now_ms + 4 * 3_600_000
      long_dt = DateTime.from_unix!(long_until_ms, :millisecond)

      # (a) put_job_meta failure propagates {:error, :meta_update_failed} instead of snoozing.
      missing_job = %Oban.Job{id: -999_999, state: "executing", attempt: 1}

      assert {:error, :meta_update_failed} =
               QuietHours.snooze_job(missing_job, long_until_ms, now_ms, fn -> long_until_ms end)

      # (b) Real executing DB job: snooze_job writes quiet_snoozed + attempt and returns {:snooze, 1} when recheck returns nil.
      {:ok, db_job} =
        %{"profile_id" => profile.id, "local_date" => "2026-12-22", "run_id" => "r-dekker-1"}
        |> ProactiveMorningBrief.new(scheduled_at: long_dt)
        |> then(&Oban.insert(Comma.Oban, &1))

      {1, _} =
        from(j in Oban.Job, where: j.id == ^db_job.id)
        |> Repo.update_all(set: [state: "executing", attempt: 1])

      exec_job = Repo.get!(Oban.Job, db_job.id)

      assert {:snooze, 1} =
               QuietHours.snooze_job(exec_job, long_until_ms, now_ms, fn -> nil end)

      updated_exec = Repo.get!(Oban.Job, db_job.id)
      assert updated_exec.meta["quiet_snoozed"] == true
      assert updated_exec.meta["quiet_snoozed_attempt"] == 1

      # (c) Deterministic executing -> scheduled transition between poll 1's intermediate pull
      #     and poll 2's count == 0 final pull: barrier must pull scheduled_at <= now.
      flipped = :atomics.new(1, [])

      on_poll_wait = fn ->
        :atomics.add(flipped, 1, 1)

        from(j in Oban.Job, where: j.id == ^db_job.id)
        |> Repo.update_all(set: [state: "scheduled", scheduled_at: long_dt])
      end

      assert :ok =
               Proactive.reschedule_owner_oban_jobs(
                 group_id,
                 owner["id"],
                 profile.id,
                 now,
                 barrier_sleep_ms: 5,
                 barrier_max_polls: 3,
                 on_poll_wait: on_poll_wait
               )

      assert :atomics.get(flipped, 1) == 1
      pulled = Repo.get!(Oban.Job, db_job.id)
      assert pulled.state == "scheduled"

      assert DateTime.to_unix(pulled.scheduled_at, :millisecond) <=
               SystemsClock.system_time(:millisecond)

      # (d) Stuck executing quiet-snoozed job returns {:error, :quiet_reschedule_in_progress} when barrier times out.
      {1, _} =
        from(j in Oban.Job, where: j.id == ^db_job.id)
        |> Repo.update_all(set: [state: "executing", attempt: 1])

      assert {:error, :quiet_reschedule_in_progress} =
               Proactive.reschedule_owner_oban_jobs(
                 group_id,
                 owner["id"],
                 profile.id,
                 now,
                 barrier_sleep_ms: 5,
                 barrier_max_polls: 1
               )
    end

    test "P1-4: ProactiveFirstAudit respects explicit quiet_window, snoozes with meta, reschedules on clear, and repairs router_context" do
      {:ok, owner} =
        Accounts.create_user(%{
          "email" => "qw-audit-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
        })

      workspace = create_ready_workspace!(owner, %{"name" => "FirstAudit QW Test"})
      group_id = workspace["default_group_id"]
      {:ok, profile} = Recommendations.ensure_runtime_profile(workspace["id"], owner["id"])

      {:ok, profile} =
        profile
        |> Ecto.Changeset.change(%{
          timezone: "Asia/Shanghai",
          sources: [
            %{
              "connectionId" => "src_gmail",
              "toolkit" => "gmail",
              "appId" => "gmail",
              "enabled" => true
            }
          ]
        })
        |> Repo.update()

      {:ok, _workspace, ctx, home} = HomeMail.context(owner, %{}, group_id)
      now = SystemsClock.utc_now()
      now_ms = DateTime.to_unix(now, :millisecond)
      until_ms = now_ms + 3 * 3_600_000
      long_dt = DateTime.from_unix!(until_ms, :millisecond)

      Repo.insert!(%MemberSourceState{
        profile_id: profile.id,
        source_id: "src_gmail",
        toolkit: "gmail",
        app: "Gmail",
        current_keys: ["audit_item_1"],
        baseline_at: now,
        collected_at: now,
        attempted_at: now
      })

      audit_item =
        Repo.insert!(%MemberSourceItem{
          profile_id: profile.id,
          source_id: "src_gmail",
          toolkit: "gmail",
          item_key: "audit_item_1",
          url: "https://mail.google.com/mail/u/0/#inbox/audit_msg_1",
          app: "Gmail",
          title: "Urgent contract review",
          excerpt: "Please review the attached contract before Friday",
          prompt_context: "Please review the attached contract before Friday",
          relationship: "direct",
          facts: %{"sender" => "legal@example.com"},
          fingerprint: "v3:audit_item_1",
          baseline: true,
          first_seen_at: DateTime.add(now, -3600, :second),
          last_seen_at: DateTime.add(now, -3600, :second),
          changed_at: DateTime.add(now, -3600, :second)
        })

      # 1) Active quiet_window defers before calling LLM and posts zero Home messages.
      assert {:ok, _} =
               ConversationServer.configure_proactive_quiet_window(
                 group_id,
                 home,
                 owner["id"],
                 %{
                   "from_ms" => now_ms - 60_000,
                   "until_ms" => until_ms,
                   "reason" => "专注写代码",
                   "request_id" => "qw-audit-set"
                 }
               )

      assert {:ok, {:deferred, ^until_ms}} =
               CommaWeb.ProactiveFirstAudit.run(profile.id, "src_gmail",
                 now: now,
                 llm_fn: fn _msgs, _opts -> flunk("must not call LLM during quiet_window") end
               )

      # 2) Oban perform marks quiet_snoozed + attempt and returns {:snooze, _}, then clear pulls scheduled_at back.
      {:ok, audit_job} =
        %{"profile_id" => profile.id, "source_id" => "src_gmail"}
        |> CommaWeb.ProactiveFirstAudit.new()
        |> then(&Oban.insert(Comma.Oban, &1))

      {1, _} =
        from(j in Oban.Job, where: j.id == ^audit_job.id)
        |> Repo.update_all(set: [state: "executing", attempt: 1])

      assert {:snooze, snooze_s} =
               CommaWeb.ProactiveFirstAudit.perform(Repo.get!(Oban.Job, audit_job.id))

      assert snooze_s >= 60

      snoozed_job = Repo.get!(Oban.Job, audit_job.id)
      assert snoozed_job.meta["quiet_snoozed"] == true
      assert snoozed_job.meta["quiet_snoozed_attempt"] == 1

      {1, _} =
        from(j in Oban.Job, where: j.id == ^audit_job.id)
        |> Repo.update_all(set: [state: "scheduled", scheduled_at: long_dt])

      assert {:ok, _} =
               Proactive.act(
                 %{"action" => "quiet_window", "clear" => true, "request_id" => "qw-audit-clear"},
                 ctx
               )

      assert DateTime.to_unix(Repo.get!(Oban.Job, audit_job.id).scheduled_at, :millisecond) <=
               SystemsClock.system_time(:millisecond)

      # 3) Deliver Home message with simulated router_context failure, re-enable quiet_window,
      #    and verify router_context repair still succeeds during active quiet_window!
      llm_ok = fn _msgs, _opts ->
        {:ok,
         %{
           "items" => [
             %{
               "id" => audit_item.id,
               "summary" => "Legal asked for contract review before Friday.",
               "nextStep" => "Review and reply."
             }
           ]
         }}
      end

      assert {:error, {:router_context_failed, :simulated_outage}} =
               CommaWeb.ProactiveFirstAudit.run(profile.id, "src_gmail",
                 now: now,
                 llm_fn: llm_ok,
                 ctx_fn: fn _g, _req, _payload, _meta -> {:error, :simulated_outage} end
               )

      assert {:ok, _} =
               ConversationServer.configure_proactive_quiet_window(
                 group_id,
                 home,
                 owner["id"],
                 %{
                   "from_ms" => now_ms - 60_000,
                   "until_ms" => until_ms,
                   "reason" => "再次请假",
                   "request_id" => "qw-audit-repair"
                 }
               )

      assert {:ok, :already_delivered} =
               CommaWeb.ProactiveFirstAudit.run(profile.id, "src_gmail",
                 now: now,
                 llm_fn: fn _msgs, _opts -> flunk("must not call LLM on repair") end
               )
    end

    test "P1-5: ProactiveMeetingPrep quiet_hours deferral past prep_cutoff stays recoverable on shorten and clear" do
      {:ok, owner} =
        Accounts.create_user(%{
          "email" => "qw-prep-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
        })

      workspace = create_ready_workspace!(owner, %{"name" => "MeetingPrep QW Test"})
      group_id = workspace["default_group_id"]
      {:ok, profile} = Recommendations.ensure_runtime_profile(workspace["id"], owner["id"])

      {:ok, profile} =
        profile
        |> Ecto.Changeset.change(%{
          timezone: "UTC",
          sources: [
            %{
              "connectionId" => "src_gmail",
              "toolkit" => "gmail",
              "appId" => "gmail",
              "enabled" => true
            },
            %{
              "connectionId" => "src_cal",
              "toolkit" => "googlecalendar",
              "appId" => "googlecalendar",
              "enabled" => true
            }
          ]
        })
        |> Repo.update()

      {:ok, _workspace, ctx, _home} = HomeMail.context(owner, %{}, group_id)
      now = SystemsClock.utc_now()
      now_ms = DateTime.to_unix(now, :millisecond)
      meeting_start_ms = now_ms + 25 * 60_000
      meeting_end_ms = meeting_start_ms + 30 * 60_000
      long_until_ms = now_ms + 2 * 3_600_000
      short_until_ms = now_ms + 10 * 60_000

      Repo.insert!(%MemberSourceState{
        profile_id: profile.id,
        source_id: "src_cal",
        toolkit: "googlecalendar",
        app: "Calendar",
        current_keys: ["cal_prep_1"],
        collected_at: now,
        attempted_at: now
      })

      cal_record =
        Repo.insert!(%MemberSourceItem{
          profile_id: profile.id,
          source_id: "src_cal",
          toolkit: "googlecalendar",
          item_key: "cal_prep_1",
          url: "https://calendar.google.com/event?eid=prep1",
          app: "Calendar",
          title: "Architecture Sync",
          excerpt: "Review Q1 roadmap",
          prompt_context: "Review Q1 roadmap",
          relationship: "direct",
          facts: %{
            "start" => DateTime.to_iso8601(DateTime.from_unix!(meeting_start_ms, :millisecond)),
            "end" => DateTime.to_iso8601(DateTime.from_unix!(meeting_end_ms, :millisecond)),
            "attendeeCount" => 2,
            "attendeesSummary" => "Alice, Bob"
          },
          fingerprint: "v3:cal_prep_1",
          baseline: true,
          first_seen_at: DateTime.add(now, -3600, :second),
          last_seen_at: DateTime.add(now, -3600, :second),
          changed_at: DateTime.add(now, -3600, :second)
        })

      [prep_item] = CommaWeb.ProactiveMeetingPrep.candidates(profile.id, now_ms)
      assert prep_item["meeting_prep"] == true

      # Defer past prep_cutoff (meeting_start_ms - 5m) due to quiet_hours -> mark_deferred (NOT mark_checked!).
      CommaWeb.ProactiveCheck.Closure.settle(
        [prep_item],
        "deferred",
        "normal",
        %{"role" => "prep"},
        reason: "quiet_hours",
        next_at: long_until_ms
      )

      after_defer = Repo.get!(MemberSourceItem, cal_record.id)
      assert is_nil(after_defer.attention["prep_start_ms"])
      assert after_defer.attention["prep_deferred_reason"] == "quiet_hours"
      assert after_defer.attention["prep_deferred_until"] == long_until_ms
      refute CommaWeb.ProactiveMeetingPrep.due?(profile.id, now_ms)

      # Ordinary settle/2 and settle_if_pending_ids/2 must preserve prep_deferred_reason.
      Comma.MemberSourceItems.settle([after_defer], %{
        "outcome" => "quiet",
        "reason" => "ordinary_calendar_settle"
      })

      after_ordinary_settle = Repo.get!(MemberSourceItem, cal_record.id)
      assert after_ordinary_settle.attention["outcome"] == "quiet"
      assert after_ordinary_settle.attention["prep_deferred_reason"] == "quiet_hours"
      assert after_ordinary_settle.attention["prep_deferred_until"] == long_until_ms

      cal_record_id = cal_record.id

      assert [^cal_record_id] =
               Comma.MemberSourceItems.settle_if_pending_ids([after_ordinary_settle], %{
                 "outcome" => "deferred",
                 "reason" => "ordinary_defer",
                 "next_at" => now_ms + 600_000
               })

      after_pending_settle = Repo.get!(MemberSourceItem, cal_record.id)
      assert after_pending_settle.attention["outcome"] == "deferred"
      assert after_pending_settle.attention["prep_deferred_reason"] == "quiet_hours"
      assert after_pending_settle.attention["prep_deferred_until"] == long_until_ms

      # Shorten quiet_window to 10m (before prep_cutoff) -> prep_deferred_until pulled back & next_wakeup_at points to it.
      assert {:ok, _} =
               Proactive.act(
                 %{
                   "action" => "quiet_window",
                   "quiet_until_at" => short_until_ms,
                   "reason" => "提前结束免打扰",
                   "request_id" => "req-qw-prep-short"
                 },
                 ctx
               )

      after_short = Repo.get!(MemberSourceItem, cal_record.id)
      assert after_short.attention["prep_deferred_until"] == short_until_ms
      assert Comma.MemberSourceItems.next_wakeup_at(profile.id, now_ms) == short_until_ms

      # Clear quiet_window while still in prep window -> prep_deferred_until <= now, due? == true, ProactiveCheck enqueued!
      check_worker = Oban.Worker.to_string(CommaWeb.ProactiveCheck)

      from(j in Oban.Job,
        where: j.worker == ^check_worker and fragment("?->>'profile_id' = ?", j.args, ^profile.id)
      )
      |> Repo.delete_all()

      assert {:ok, _} =
               Proactive.act(
                 %{
                   "action" => "quiet_window",
                   "clear" => true,
                   "request_id" => "req-qw-prep-clear"
                 },
                 ctx
               )

      now_after = SystemsClock.system_time(:millisecond)
      after_clear = Repo.get!(MemberSourceItem, cal_record.id)
      assert after_clear.attention["prep_deferred_until"] <= now_after
      assert CommaWeb.ProactiveMeetingPrep.due?(profile.id, now_after)

      assert Repo.exists?(
               from(j in Oban.Job,
                 where:
                   j.worker == ^check_worker and
                     fragment("?->>'profile_id' = ?", j.args, ^profile.id)
               )
             )
    end

    test "R6 P1-2a: ProactiveDeferredDelivery reconciles stale deliver_at_ms on enqueue when quiet_window cleared or shortened" do
      {:ok, owner} =
        Accounts.create_user(%{
          "email" => "qw-reconcile-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
        })

      workspace = create_ready_workspace!(owner, %{"name" => "Deferred Reconcile Test"})
      group_id = workspace["default_group_id"]
      {:ok, profile} = Recommendations.ensure_runtime_profile(workspace["id"], owner["id"])

      now = SystemsClock.utc_now()
      now_ms = DateTime.to_unix(now, :millisecond)

      daytime_tz =
        Enum.find(["UTC", "Asia/Tokyo", "America/New_York"], fn tz ->
          is_nil(
            CommaWeb.ProactiveCheck.QuietHours.quiet_hours_until_ms(tz, %{}, "ordinary", now_ms)
          )
        end)

      assert is_binary(daytime_tz)

      {:ok, _profile} =
        profile
        |> Ecto.Changeset.change(%{timezone: daytime_tz})
        |> Repo.update()

      {:ok, _workspace, ctx, home} = HomeMail.context(owner, %{}, group_id)
      stale_4h_ms = now_ms + 4 * 3_600_000

      # 1) No active quiet_window in DB -> stale 4h deliver_at_ms is pulled back to <= now on enqueue.
      close_payload = %{
        "workspace_id" => workspace["id"],
        "group_id" => group_id,
        "home_id" => home,
        "owner_id" => owner["id"],
        "router_agent_id" => ctx.agent_id,
        "key" => MailInteraction.key("src_gmail", "reconcile-close-1"),
        "obs" => "obs-reconcile-1",
        "subject" => "Contract signed",
        "url" => "https://mail.google.com/mail/u/0/#inbox/rc1",
        "closure_text" => "Already handled.",
        "prior_advice" => "Sign contract",
        "resolution" => %{"reason" => "resolved"}
      }

      assert {:ok, close_job} =
               CommaWeb.ProactiveDeferredDelivery.enqueue_close_advice(close_payload, stale_4h_ms)

      assert DateTime.to_unix(close_job.scheduled_at, :millisecond) <=
               SystemsClock.system_time(:millisecond)

      assert DateTime.to_unix(Repo.get!(Oban.Job, close_job.id).scheduled_at, :millisecond) <=
               SystemsClock.system_time(:millisecond)

      watch_payload = %{
        "workspace_id" => workspace["id"],
        "group_id" => group_id,
        "home_id" => home,
        "owner_id" => owner["id"],
        "router_agent_id" => ctx.agent_id,
        "command" => %{
          "action" => "present",
          "key" => MailInteraction.key("src_gmail", "reconcile-watch-1"),
          "request_id" => "watch-reconcile-1"
        }
      }

      assert {:ok, watch_job} =
               CommaWeb.ProactiveDeferredDelivery.enqueue_implicit_watch(
                 watch_payload,
                 stale_4h_ms
               )

      assert DateTime.to_unix(watch_job.scheduled_at, :millisecond) <=
               SystemsClock.system_time(:millisecond)

      assert DateTime.to_unix(Repo.get!(Oban.Job, watch_job.id).scheduled_at, :millisecond) <=
               SystemsClock.system_time(:millisecond)

      # 2) Shortened 30m quiet_window in DB -> stale 4h deliver_at_ms is pulled back to 30m until_ms.
      short_until_ms = now_ms + 30 * 60_000

      assert {:ok, _} =
               ConversationServer.configure_proactive_quiet_window(
                 group_id,
                 home,
                 owner["id"],
                 %{
                   "from_ms" => now_ms - 60_000,
                   "until_ms" => short_until_ms,
                   "reason" => "短会",
                   "request_id" => "qw-reconcile-short"
                 }
               )

      assert {:ok, short_job} =
               CommaWeb.ProactiveDeferredDelivery.enqueue_close_advice(
                 Map.put(close_payload, "obs", "obs-reconcile-short"),
                 stale_4h_ms
               )

      assert DateTime.to_unix(short_job.scheduled_at, :millisecond) == short_until_ms

      assert DateTime.to_unix(Repo.get!(Oban.Job, short_job.id).scheduled_at, :millisecond) ==
               short_until_ms
    end

    test "R7-1: Closure.settle_screened commits handled first during quiet_window and enqueues close_advice that pulls back on clear" do
      {:ok, owner} =
        Accounts.create_user(%{
          "email" => "qw-closure-r7-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
        })

      workspace = create_ready_workspace!(owner, %{"name" => "Closure R7 Test"})
      group_id = workspace["default_group_id"]
      {:ok, profile} = Recommendations.ensure_runtime_profile(workspace["id"], owner["id"])

      now = SystemsClock.utc_now()
      now_ms = DateTime.to_unix(now, :millisecond)

      daytime_tz =
        Enum.find(["UTC", "Asia/Tokyo", "America/New_York"], fn tz ->
          is_nil(
            CommaWeb.ProactiveCheck.QuietHours.quiet_hours_until_ms(tz, %{}, "ordinary", now_ms)
          )
        end)

      assert is_binary(daytime_tz)

      {:ok, profile} =
        profile
        |> Ecto.Changeset.change(%{timezone: daytime_tz})
        |> Repo.update()

      {:ok, _workspace, ctx, home} = HomeMail.context(owner, %{}, group_id)
      long_until_ms = now_ms + 3 * 3_600_000

      key = MailInteraction.key("src_gmail", "closure-r7-1")

      assert {:ok, msg} =
               ConversationServer.append_group_conversation_agent_message(
                 group_id,
                 home,
                 ctx.agent_id,
                 %{
                   "content" => [%{"type" => "text", "text" => "Please sign the vendor NDA."}],
                   "client_request_id" => "closure-r7-home-msg"
                 }
               )

      active_entry = %{
        "owner_id" => owner["id"],
        "account_id" => "src_gmail",
        "thread_id" => "closure-r7-1",
        "message_id" => "m-closure-r7-1",
        "subject" => "Vendor NDA",
        "source_url" => "https://mail.google.com/mail/u/0/#inbox/closure_r7_1",
        "generation" => 1,
        "state" => "active",
        "automatic" => true,
        "decision" => %{"decision" => "notify"},
        "home_message_id" => msg["message_id"],
        "pool" => "ordinary",
        "request_id" => "present-closure-r7-1"
      }

      {:ok, conv0} = Conversations.get_group_conversation_record(group_id, home)
      existing0 = Map.get(conv0["metadata"] || %{}, "mail_interactions") || %{}

      assert {:ok, _} =
               ConversationServer.update_group_conversation_metadata_key(
                 group_id,
                 home,
                 "mail_interactions",
                 Map.put(existing0, key, active_entry)
               )

      assert {:ok, _} =
               ConversationServer.configure_proactive_quiet_window(
                 group_id,
                 home,
                 owner["id"],
                 %{
                   "from_ms" => now_ms - 60_000,
                   "until_ms" => long_until_ms,
                   "reason" => "开会免打扰",
                   "request_id" => "qw-closure-r7-set"
                 }
               )

      {:ok, conv_qw} = Conversations.get_group_conversation_record(group_id, home)

      matter = %{
        "sourceId" => "src_gmail",
        "url" => "https://mail.google.com/mail/u/0/#inbox/closure_r7_1",
        "title" => "Vendor NDA",
        "excerpt" => "Already signed by legal.",
        "members" => []
      }

      assessment = %{
        "role" => "reference",
        "reason" => "Already signed by legal.",
        "continues" => %{"key" => key}
      }

      assert [] =
               CommaWeb.ProactiveCheck.Closure.settle_screened(
                 ctx,
                 home,
                 profile,
                 conv_qw,
                 matter,
                 {:ok, {:settle, "resolved", assessment}},
                 now_ms
               )

      {:ok, conv_after} = Conversations.get_group_conversation_record(group_id, home)
      closed_entry = MailInteraction.entries(conv_after)[key]
      assert closed_entry["state"] == "handled"
      assert get_in(closed_entry, ["resolution", "advice_closed"]) == true

      deferred_worker = Oban.Worker.to_string(CommaWeb.ProactiveDeferredDelivery)

      [close_job] =
        from(j in Oban.Job,
          where:
            j.worker == ^deferred_worker and
              fragment("?->>'kind' = 'close_advice'", j.args) and
              fragment("?->>'key' = ?", j.args, ^key)
        )
        |> Repo.all()

      assert DateTime.to_unix(close_job.scheduled_at, :millisecond) == long_until_ms

      assert {:ok, _} =
               Proactive.act(
                 %{
                   "action" => "quiet_window",
                   "clear" => true,
                   "request_id" => "qw-closure-r7-clear"
                 },
                 ctx
               )

      assert DateTime.to_unix(Repo.get!(Oban.Job, close_job.id).scheduled_at, :millisecond) <=
               SystemsClock.system_time(:millisecond)
    end

    test "R7-2: Delivery recheck enqueues followup beside executing job and strict? propagates errors" do
      {:ok, owner} =
        Accounts.create_user(%{
          "email" => "qw-deliv-rc-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
        })

      workspace = create_ready_workspace!(owner, %{"name" => "Delivery Recheck Test"})
      group_id = workspace["default_group_id"]
      {:ok, profile} = Recommendations.ensure_runtime_profile(workspace["id"], owner["id"])

      now = SystemsClock.utc_now()
      now_ms = DateTime.to_unix(now, :millisecond)

      daytime_tz =
        Enum.find(["UTC", "Asia/Tokyo", "America/New_York"], fn tz ->
          is_nil(
            CommaWeb.ProactiveCheck.QuietHours.quiet_hours_until_ms(tz, %{}, "ordinary", now_ms)
          )
        end)

      assert is_binary(daytime_tz)

      {:ok, profile} =
        profile
        |> Ecto.Changeset.change(%{
          timezone: daytime_tz,
          sources: [
            %{
              "connectionId" => "src_gmail",
              "toolkit" => "gmail",
              "appId" => "gmail",
              "enabled" => true
            },
            %{
              "connectionId" => "src_cal",
              "toolkit" => "googlecalendar",
              "appId" => "googlecalendar",
              "enabled" => true
            }
          ]
        })
        |> Repo.update()

      {:ok, workspace, ctx, home} = HomeMail.context(owner, %{}, group_id)
      long_until_ms = now_ms + 4 * 3_600_000

      # Configure quiet_window and snapshot stale_conv, then clear quiet_window in DB.
      assert {:ok, _} =
               ConversationServer.configure_proactive_quiet_window(
                 group_id,
                 home,
                 owner["id"],
                 %{
                   "from_ms" => now_ms - 60_000,
                   "until_ms" => long_until_ms,
                   "reason" => "请假",
                   "request_id" => "qw-deliv-set"
                 }
               )

      {:ok, stale_conv} = Conversations.get_group_conversation_record(group_id, home)

      assert {:ok, _} =
               ConversationServer.configure_proactive_quiet_window(
                 group_id,
                 home,
                 owner["id"],
                 %{"clear" => true, "request_id" => "qw-deliv-clear"}
               )

      check_worker = Oban.Worker.to_string(CommaWeb.ProactiveCheck)

      from(j in Oban.Job,
        where: j.worker == ^check_worker and fragment("?->>'profile_id' = ?", j.args, ^profile.id)
      )
      |> Repo.delete_all()

      # Insert an already-executing ProactiveCheck job (simulating the currently running worker).
      {:ok, exec_check} =
        %{"profile_id" => profile.id}
        |> CommaWeb.ProactiveCheck.new()
        |> then(&Oban.insert(Comma.Oban, &1))

      {1, _} =
        from(j in Oban.Job, where: j.id == ^exec_check.id)
        |> Repo.update_all(set: [state: "executing"])

      # (a) Normal pending item: Delivery.dispose writes deferred, rechecks fresh DB, pulls next_at,
      #     and enqueues a NEW scheduled ProactiveCheck job alongside the executing one!
      Repo.insert!(%MemberSourceState{
        profile_id: profile.id,
        source_id: "src_gmail",
        toolkit: "gmail",
        app: "Gmail",
        current_keys: ["deliv_recheck_1"],
        collected_at: now,
        attempted_at: now
      })

      record =
        Repo.insert!(%MemberSourceItem{
          profile_id: profile.id,
          source_id: "src_gmail",
          toolkit: "gmail",
          item_key: "deliv_recheck_1",
          url: "https://mail.google.com/mail/u/0/#inbox/deliv_rc_1",
          app: "Gmail",
          title: "Need approval today",
          excerpt: "Can you approve this PR?",
          prompt_context: "Can you approve this PR?",
          relationship: "direct",
          facts: %{"from" => "alice@example.com"},
          fingerprint: "v3:deliv_recheck_1",
          baseline: false,
          first_seen_at: now,
          last_seen_at: now,
          changed_at: now
        })

      item = %{
        "id" => record.id,
        "record" => record,
        "sourceId" => "src_gmail",
        "toolkit" => "gmail",
        "app" => "Gmail",
        "title" => record.title,
        "url" => record.url,
        "excerpt" => record.excerpt,
        "promptContext" => record.prompt_context,
        "relationship" => "direct",
        "facts" => record.facts,
        "decision" => "interrupt",
        "role" => "act",
        "urgency" => "high",
        "assessment" => %{"role" => "act", "reason" => "Direct approval request"}
      }

      item = Map.put(item, "members", [item])

      assert {:ok, :deferred} =
               CommaWeb.ProactiveCheck.Delivery.dispose(
                 workspace,
                 ctx,
                 home,
                 profile,
                 stale_conv,
                 item,
                 "Alice needs your approval.",
                 now_ms,
                 :free
               )

      reloaded = Repo.get!(MemberSourceItem, record.id)
      assert reloaded.attention["outcome"] == "deferred"
      assert reloaded.attention["reason"] == "quiet_hours"
      assert reloaded.attention["next_at"] <= SystemsClock.system_time(:millisecond)

      assert Repo.exists?(
               from(j in Oban.Job,
                 where:
                   j.worker == ^check_worker and
                     j.state == "scheduled" and
                     j.id != ^exec_check.id and
                     fragment("?->>'profile_id' = ?", j.args, ^profile.id)
               )
             )

      # (b) Baseline calendar meeting_prep item (settle normal item out of pending first,
      #     remove scheduled job while keeping executing job): Delivery.dispose pulls
      #     prep_deferred_until <= now and enqueues a NEW scheduled ProactiveCheck via check_prep?: true!
      Comma.MemberSourceItems.settle([reloaded], %{"outcome" => "routed"})

      from(j in Oban.Job,
        where:
          j.worker == ^check_worker and
            j.state == "scheduled" and
            fragment("?->>'profile_id' = ?", j.args, ^profile.id)
      )
      |> Repo.delete_all()

      meeting_start_ms = now_ms + 20 * 60_000
      meeting_end_ms = meeting_start_ms + 30 * 60_000

      Repo.insert!(%MemberSourceState{
        profile_id: profile.id,
        source_id: "src_cal",
        toolkit: "googlecalendar",
        app: "Calendar",
        current_keys: ["cal_r7_prep"],
        collected_at: now,
        attempted_at: now
      })

      cal_record =
        Repo.insert!(%MemberSourceItem{
          profile_id: profile.id,
          source_id: "src_cal",
          toolkit: "googlecalendar",
          item_key: "cal_r7_prep",
          url: "https://calendar.google.com/event?eid=r7prep",
          app: "Calendar",
          title: "Design Review",
          excerpt: "Review API design",
          prompt_context: "Review API design",
          relationship: "direct",
          facts: %{
            "start" => DateTime.to_iso8601(DateTime.from_unix!(meeting_start_ms, :millisecond)),
            "end" => DateTime.to_iso8601(DateTime.from_unix!(meeting_end_ms, :millisecond)),
            "attendeeCount" => 2,
            "attendeesSummary" => "Alice, Bob"
          },
          fingerprint: "v3:cal_r7_prep",
          baseline: true,
          first_seen_at: DateTime.add(now, -3600, :second),
          last_seen_at: DateTime.add(now, -3600, :second),
          changed_at: DateTime.add(now, -3600, :second)
        })

      [prep_item] = CommaWeb.ProactiveMeetingPrep.candidates(profile.id, now_ms)

      prep_handoff =
        Map.merge(prep_item, %{
          "decision" => "signal",
          "role" => "calendar",
          "urgency" => "normal",
          "assessment" => %{"role" => "calendar", "prep" => true, "link" => "named"}
        })

      assert {:ok, :deferred} =
               CommaWeb.ProactiveCheck.Delivery.dispose(
                 workspace,
                 ctx,
                 home,
                 profile,
                 stale_conv,
                 prep_handoff,
                 "Upcoming Design Review in 20m.",
                 now_ms,
                 :free
               )

      cal_reloaded = Repo.get!(MemberSourceItem, cal_record.id)
      assert cal_reloaded.attention["prep_deferred_reason"] == "quiet_hours"

      assert cal_reloaded.attention["prep_deferred_until"] <=
               SystemsClock.system_time(:millisecond)

      assert Repo.exists?(
               from(j in Oban.Job,
                 where:
                   j.worker == ^check_worker and
                     j.state == "scheduled" and
                     j.id != ^exec_check.id and
                     fragment("?->>'profile_id' = ?", j.args, ^profile.id)
               )
             )

      # (c) maybe_enqueue_followup strict?: true propagates exceptions while default tolerates them.
      assert :ok = CommaWeb.ProactiveCheck.maybe_enqueue_followup("not-a-uuid")

      assert {:error, {:followup_enqueue_failed, _}} =
               CommaWeb.ProactiveCheck.maybe_enqueue_followup("not-a-uuid", strict?: true)
    end

    test "R7-3: HomeMail quiet snooze write-then-recheck pulls run_at back with qw-resched:hm: when quiet_window cleared" do
      {:ok, owner} =
        Accounts.create_user(%{
          "email" => "qw-hm-rc-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
        })

      workspace = create_ready_workspace!(owner, %{"name" => "HomeMail Recheck Test"})
      group_id = workspace["default_group_id"]
      {:ok, profile} = Recommendations.ensure_runtime_profile(workspace["id"], owner["id"])

      now = SystemsClock.utc_now()
      now_ms = DateTime.to_unix(now, :millisecond)

      daytime_tz =
        Enum.find(["UTC", "Asia/Tokyo", "America/New_York"], fn tz ->
          is_nil(
            CommaWeb.ProactiveCheck.QuietHours.quiet_hours_until_ms(tz, %{}, "ordinary", now_ms)
          )
        end)

      assert is_binary(daytime_tz)

      {:ok, _profile} =
        profile
        |> Ecto.Changeset.change(%{timezone: daytime_tz})
        |> Repo.update()

      {:ok, _workspace, ctx, home} = HomeMail.context(owner, %{}, group_id)
      long_until_ms = now_ms + 4 * 3_600_000
      key = MailInteraction.key("ca_gmail", "hm-reconcile-1")

      seed_entry = %{
        "owner_id" => owner["id"],
        "account_id" => "ca_gmail",
        "thread_id" => "hm-reconcile-1",
        "message_id" => "m-hm-rc-1",
        "subject" => "Follow up after quiet window",
        "generation" => 1,
        "state" => "snoozed",
        "automatic" => true,
        "pool" => "ordinary",
        "decision" => nil,
        "request_id" => "seed-hm-rc-1",
        "run_at" => now_ms - 1_000,
        "schedule_id" => SalixStore.Ids.new_schedule_id()
      }

      {:ok, conv0} = Conversations.get_group_conversation_record(group_id, home)
      existing0 = Map.get(conv0["metadata"] || %{}, "mail_interactions") || %{}

      assert {:ok, _} =
               ConversationServer.update_group_conversation_metadata_key(
                 group_id,
                 home,
                 "mail_interactions",
                 Map.put(existing0, key, seed_entry)
               )

      assert {:ok, _} =
               ConversationServer.configure_proactive_quiet_window(
                 group_id,
                 home,
                 owner["id"],
                 %{
                   "from_ms" => now_ms - 60_000,
                   "until_ms" => long_until_ms,
                   "reason" => "请假",
                   "request_id" => "qw-hm-rc-set"
                 }
               )

      {:ok, stale_conv} = Conversations.get_group_conversation_record(group_id, home)
      seeded_value = MailInteraction.entries(stale_conv)[key]

      # Clear quiet_window in DB before run_followup executes with stale_conv.
      assert {:ok, _} =
               ConversationServer.configure_proactive_quiet_window(
                 group_id,
                 home,
                 owner["id"],
                 %{"clear" => true, "request_id" => "qw-hm-rc-clear"}
               )

      assert {:ok, :fired} =
               HomeMail.run_followup(ctx, home, key, seeded_value, stale_conv,
                 schedule_id: "sch_r7_reconcile"
               )

      {:ok, conv_after} = Conversations.get_group_conversation_record(group_id, home)
      updated = MailInteraction.entries(conv_after)[key]
      assert updated["state"] == "snoozed"
      assert updated["request_id"] == "qw-resched:hm:sch_r7_reconcile"
      assert updated["run_at"] <= SystemsClock.system_time(:millisecond) + 5_000

      assert is_binary(updated["schedule_id"]) and
               updated["schedule_id"] != seeded_value["schedule_id"]
    end

    test "R8-1: clearing quiet_window enqueues scheduled ProactiveCheck for baseline meeting_prep even beside executing job" do
      {:ok, owner} =
        Accounts.create_user(%{
          "email" => "qw-r8-prep-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
        })

      workspace = create_ready_workspace!(owner, %{"name" => "R8 Prep Clear Test"})
      group_id = workspace["default_group_id"]
      {:ok, profile} = Recommendations.ensure_runtime_profile(workspace["id"], owner["id"])

      {:ok, profile} =
        profile
        |> Ecto.Changeset.change(%{
          timezone: "UTC",
          sources: [
            %{
              "connectionId" => "src_cal",
              "toolkit" => "googlecalendar",
              "appId" => "googlecalendar",
              "enabled" => true
            }
          ]
        })
        |> Repo.update()

      {:ok, _workspace, ctx, _home} = HomeMail.context(owner, %{}, group_id)
      now = SystemsClock.utc_now()
      now_ms = DateTime.to_unix(now, :millisecond)
      meeting_start_ms = now_ms + 25 * 60_000
      meeting_end_ms = meeting_start_ms + 30 * 60_000
      long_until_ms = now_ms + 2 * 3_600_000

      Repo.insert!(%MemberSourceState{
        profile_id: profile.id,
        source_id: "src_cal",
        toolkit: "googlecalendar",
        app: "Calendar",
        current_keys: ["cal_r8_prep"],
        collected_at: now,
        attempted_at: now
      })

      Repo.insert!(%MemberSourceItem{
        profile_id: profile.id,
        source_id: "src_cal",
        toolkit: "googlecalendar",
        item_key: "cal_r8_prep",
        url: "https://calendar.google.com/event?eid=r8prep",
        app: "Calendar",
        title: "Release Readiness",
        excerpt: "Go/no-go review",
        prompt_context: "Go/no-go review",
        relationship: "direct",
        facts: %{
          "start" => DateTime.to_iso8601(DateTime.from_unix!(meeting_start_ms, :millisecond)),
          "end" => DateTime.to_iso8601(DateTime.from_unix!(meeting_end_ms, :millisecond)),
          "attendeeCount" => 2,
          "attendeesSummary" => "Alice, Bob"
        },
        fingerprint: "v3:cal_r8_prep",
        baseline: true,
        first_seen_at: DateTime.add(now, -3600, :second),
        last_seen_at: DateTime.add(now, -3600, :second),
        changed_at: DateTime.add(now, -3600, :second),
        attention: %{
          "prep_deferred_start_ms" => meeting_start_ms,
          "prep_deferred_until" => long_until_ms,
          "prep_deferred_reason" => "quiet_hours"
        }
      })

      check_worker = Oban.Worker.to_string(CommaWeb.ProactiveCheck)

      from(j in Oban.Job,
        where: j.worker == ^check_worker and fragment("?->>'profile_id' = ?", j.args, ^profile.id)
      )
      |> Repo.delete_all()

      {:ok, exec_check} =
        %{"profile_id" => profile.id}
        |> CommaWeb.ProactiveCheck.new()
        |> then(&Oban.insert(Comma.Oban, &1))

      {1, _} =
        from(j in Oban.Job, where: j.id == ^exec_check.id)
        |> Repo.update_all(set: [state: "executing"])

      assert {:ok, _} =
               Proactive.act(
                 %{
                   "action" => "quiet_window",
                   "clear" => true,
                   "request_id" => "req-qw-r8-prep-clear"
                 },
                 ctx
               )

      assert Repo.exists?(
               from(j in Oban.Job,
                 where:
                   j.worker == ^check_worker and
                     j.state == "scheduled" and
                     j.id != ^exec_check.id and
                     fragment("?->>'profile_id' = ?", j.args, ^profile.id)
               )
             )
    end

    test "R8-2: HomeMail.receive_schedule preserves due schedule on create failure and recovers + reconciles on retry" do
      prev_schedules_mod = SystemsRuntime.get_env(:salix_agent, :schedules_mod)
      stub_tab = :ets.new(:r8_schedules_stub, [:set, :public])
      :ets.insert(stub_tab, {:fail_create?, true})
      :ets.insert(stub_tab, {:deleted, []})
      :persistent_term.put({__MODULE__, :r8_schedules_stub}, stub_tab)

      on_exit(fn ->
        :persistent_term.erase({__MODULE__, :r8_schedules_stub})

        if is_nil(prev_schedules_mod),
          do: SystemsRuntime.delete_env(:salix_agent, :schedules_mod),
          else: SystemsRuntime.put_env(:salix_agent, :schedules_mod, prev_schedules_mod)
      end)

      SystemsRuntime.put_env(:salix_agent, :schedules_mod, __MODULE__.R8SchedulesStub)

      {:ok, owner} =
        Accounts.create_user(%{
          "email" => "qw-r8-hm-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
        })

      workspace = create_ready_workspace!(owner, %{"name" => "R8 HomeMail Retry Test"})
      group_id = workspace["default_group_id"]
      {:ok, profile} = Recommendations.ensure_runtime_profile(workspace["id"], owner["id"])

      now = SystemsClock.utc_now()
      now_ms = DateTime.to_unix(now, :millisecond)

      daytime_tz =
        Enum.find(["UTC", "Asia/Tokyo", "America/New_York"], fn tz ->
          is_nil(
            CommaWeb.ProactiveCheck.QuietHours.quiet_hours_until_ms(tz, %{}, "ordinary", now_ms)
          )
        end)

      assert is_binary(daytime_tz)

      {:ok, _profile} =
        profile
        |> Ecto.Changeset.change(%{timezone: daytime_tz})
        |> Repo.update()

      {:ok, _workspace, _ctx, home} = HomeMail.context(owner, %{}, group_id)
      long_until_ms = now_ms + 4 * 3_600_000
      key = MailInteraction.key("ca_gmail", "r8-hm-retry-1")
      orig_schedule_id = SalixStore.Ids.new_schedule_id()

      seed_entry = %{
        "owner_id" => owner["id"],
        "account_id" => "ca_gmail",
        "thread_id" => "r8-hm-retry-1",
        "message_id" => "m-r8-hm-1",
        "subject" => "Retry quiet snooze",
        "generation" => 1,
        "state" => "snoozed",
        "automatic" => true,
        "pool" => "ordinary",
        "decision" => nil,
        "request_id" => "seed-r8-hm-1",
        "run_at" => now_ms - 1_000,
        "schedule_id" => orig_schedule_id
      }

      {:ok, conv0} = Conversations.get_group_conversation_record(group_id, home)
      existing0 = Map.get(conv0["metadata"] || %{}, "mail_interactions") || %{}

      assert {:ok, _} =
               ConversationServer.update_group_conversation_metadata_key(
                 group_id,
                 home,
                 "mail_interactions",
                 Map.put(existing0, key, seed_entry)
               )

      assert {:ok, _} =
               ConversationServer.configure_proactive_quiet_window(
                 group_id,
                 home,
                 owner["id"],
                 %{
                   "from_ms" => now_ms - 60_000,
                   "until_ms" => long_until_ms,
                   "reason" => "请假",
                   "request_id" => "qw-r8-hm-set"
                 }
               )

      payload = %{
        "group_id" => group_id,
        "conversation_id" => home,
        "key" => key,
        "generation" => 1
      }

      # 1) First attempt fails on schedule create: orig_schedule_id must NOT be deleted and pending stays.
      assert {:error, :simulated_schedule_failure} =
               HomeMail.receive_schedule(payload, schedule_id: orig_schedule_id)

      refute orig_schedule_id in (:ets.lookup_element(stub_tab, :deleted, 2) || [])

      {:ok, conv_failed} = Conversations.get_group_conversation_record(group_id, home)
      pending_entry = MailInteraction.entries(conv_failed)[key]

      assert get_in(pending_entry, ["pending", "command", "request_id"]) ==
               "quiet:" <> orig_schedule_id

      # 2) Clear quiet_window, restore schedule create, and retry the exact same receive_schedule:
      #    pending quiet: completes AND reconcile_quiet_snooze pulls run_at back to <= now + 5s!
      assert {:ok, _} =
               ConversationServer.configure_proactive_quiet_window(
                 group_id,
                 home,
                 owner["id"],
                 %{"clear" => true, "request_id" => "qw-r8-hm-clear"}
               )

      :ets.insert(stub_tab, {:fail_create?, false})

      assert {:ok, :fired} = HomeMail.receive_schedule(payload, schedule_id: orig_schedule_id)

      {:ok, conv_recovered} = Conversations.get_group_conversation_record(group_id, home)
      recovered = MailInteraction.entries(conv_recovered)[key]
      assert is_nil(recovered["pending"])
      assert recovered["state"] == "snoozed"
      assert recovered["request_id"] == "qw-resched:hm:" <> orig_schedule_id
      assert recovered["run_at"] <= SystemsClock.system_time(:millisecond) + 5_000

      assert is_binary(recovered["schedule_id"]) and
               recovered["schedule_id"] != orig_schedule_id
    end

    test "R9-1: quiet: pending recovery preserves concurrent manual snooze via generation guard" do
      prev_schedules_mod = SystemsRuntime.get_env(:salix_agent, :schedules_mod)
      stub_tab = :ets.new(:r9_schedules_stub_1, [:set, :public])
      :ets.insert(stub_tab, {:fail_create?, true})
      :ets.insert(stub_tab, {:deleted, []})
      :persistent_term.put({__MODULE__, :r8_schedules_stub}, stub_tab)

      on_exit(fn ->
        :persistent_term.erase({__MODULE__, :r8_schedules_stub})

        if is_nil(prev_schedules_mod),
          do: SystemsRuntime.delete_env(:salix_agent, :schedules_mod),
          else: SystemsRuntime.put_env(:salix_agent, :schedules_mod, prev_schedules_mod)
      end)

      SystemsRuntime.put_env(:salix_agent, :schedules_mod, __MODULE__.R8SchedulesStub)

      {:ok, owner} =
        Accounts.create_user(%{
          "email" => "qw-r9-1-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
        })

      workspace = create_ready_workspace!(owner, %{"name" => "R9-1 Manual Snooze Guard Test"})
      group_id = workspace["default_group_id"]
      {:ok, profile} = Recommendations.ensure_runtime_profile(workspace["id"], owner["id"])

      now = SystemsClock.utc_now()
      now_ms = DateTime.to_unix(now, :millisecond)

      daytime_tz =
        Enum.find(["UTC", "Asia/Tokyo", "America/New_York"], fn tz ->
          is_nil(
            CommaWeb.ProactiveCheck.QuietHours.quiet_hours_until_ms(tz, %{}, "ordinary", now_ms)
          )
        end)

      assert is_binary(daytime_tz)

      {:ok, _profile} =
        profile
        |> Ecto.Changeset.change(%{timezone: daytime_tz})
        |> Repo.update()

      {:ok, _workspace, ctx, home} = HomeMail.context(owner, %{}, group_id)
      long_until_ms = now_ms + 4 * 3_600_000
      tomorrow_ms = now_ms + 24 * 3_600_000
      key = MailInteraction.key("ca_gmail", "r9-manual-guard-1")
      orig_schedule_id = SalixStore.Ids.new_schedule_id()

      seed_entry = %{
        "owner_id" => owner["id"],
        "account_id" => "ca_gmail",
        "thread_id" => "r9-manual-guard-1",
        "message_id" => "m-r9-1",
        "subject" => "Manual snooze race",
        "generation" => 1,
        "state" => "snoozed",
        "automatic" => true,
        "pool" => "ordinary",
        "decision" => nil,
        "request_id" => "seed-r9-1",
        "run_at" => now_ms - 1_000,
        "schedule_id" => orig_schedule_id
      }

      {:ok, conv0} = Conversations.get_group_conversation_record(group_id, home)
      existing0 = Map.get(conv0["metadata"] || %{}, "mail_interactions") || %{}

      assert {:ok, _} =
               ConversationServer.update_group_conversation_metadata_key(
                 group_id,
                 home,
                 "mail_interactions",
                 Map.put(existing0, key, seed_entry)
               )

      assert {:ok, _} =
               ConversationServer.configure_proactive_quiet_window(
                 group_id,
                 home,
                 owner["id"],
                 %{
                   "from_ms" => now_ms - 60_000,
                   "until_ms" => long_until_ms,
                   "reason" => "请假",
                   "request_id" => "qw-r9-1-set"
                 }
               )

      payload = %{
        "group_id" => group_id,
        "conversation_id" => home,
        "key" => key,
        "generation" => 1
      }

      # 1) First attempt fails on schedule create, leaving pending quiet:<orig_schedule_id> at gen 2.
      assert {:error, :simulated_schedule_failure} =
               HomeMail.receive_schedule(payload, schedule_id: orig_schedule_id)

      # 2) Clear quiet_window so reconcile_quiet_snooze would try to pull back gen 2.
      assert {:ok, _} =
               ConversationServer.configure_proactive_quiet_window(
                 group_id,
                 home,
                 owner["id"],
                 %{"clear" => true, "request_id" => "qw-r9-1-clear"}
               )

      # 3) On quiet: schedule create (gen 2), queue a manual snooze to tomorrow into ConversationActor's
      #    mailbox before resume_pending returns, so it commits gen 3 ahead of reconcile_quiet_snooze.
      test_pid = self()

      manual_cmd = %{
        "action" => "snooze",
        "key" => key,
        "generation" => 2,
        "request_id" => "manual-snooze-r9-1",
        "run_at" => tomorrow_ms,
        "reason" => "manual_tomorrow"
      }

      :ets.insert(stub_tab, {:fail_create?, false})

      :ets.insert(
        stub_tab,
        {:create_fn,
         fn id, params ->
           res = SalixCluster.Schedules.create(id, params)

           if get_in(params, ["payload", "generation"]) == 2 do
             :ets.delete(stub_tab, :create_fn)
             actor_pid = self()
             q0 = elem(Process.info(actor_pid, :message_queue_len), 1)

             spawn(fn ->
               manual_res =
                 ConversationServer.mail_interaction(
                   group_id,
                   home,
                   owner["id"],
                   ctx.agent_id,
                   manual_cmd
                 )

               send(test_pid, {:r9_manual_snooze_done, manual_res})
             end)

             wait_for_mailbox_growth(actor_pid, q0, 100_000)
           end

           res
         end}
      )

      assert {:ok, :fired} = HomeMail.receive_schedule(payload, schedule_id: orig_schedule_id)

      manual_entry =
        receive do
          {:r9_manual_snooze_done, {:ok, entry}} -> entry
        end

      {:ok, conv_after} = Conversations.get_group_conversation_record(group_id, home)
      after_entry = MailInteraction.entries(conv_after)[key]

      assert after_entry["generation"] == 3
      assert after_entry["run_at"] == tomorrow_ms
      assert after_entry["followup_reason"] == "manual_tomorrow"
      assert after_entry["request_id"] == "manual-snooze-r9-1"
      assert after_entry["schedule_id"] == manual_entry["schedule_id"]
    end

    test "R9-2: qw-resched:hm: schedule create failure preserves pending and recovers cleanly on retry" do
      prev_schedules_mod = SystemsRuntime.get_env(:salix_agent, :schedules_mod)
      stub_tab = :ets.new(:r9_schedules_stub_2, [:set, :public])
      :ets.insert(stub_tab, {:fail_create?, true})
      :ets.insert(stub_tab, {:deleted, []})
      :persistent_term.put({__MODULE__, :r8_schedules_stub}, stub_tab)

      on_exit(fn ->
        :persistent_term.erase({__MODULE__, :r8_schedules_stub})

        if is_nil(prev_schedules_mod),
          do: SystemsRuntime.delete_env(:salix_agent, :schedules_mod),
          else: SystemsRuntime.put_env(:salix_agent, :schedules_mod, prev_schedules_mod)
      end)

      SystemsRuntime.put_env(:salix_agent, :schedules_mod, __MODULE__.R8SchedulesStub)

      {:ok, owner} =
        Accounts.create_user(%{
          "email" => "qw-r9-2-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
        })

      workspace = create_ready_workspace!(owner, %{"name" => "R9-2 Resched Retry Test"})
      group_id = workspace["default_group_id"]
      {:ok, profile} = Recommendations.ensure_runtime_profile(workspace["id"], owner["id"])

      now = SystemsClock.utc_now()
      now_ms = DateTime.to_unix(now, :millisecond)

      daytime_tz =
        Enum.find(["UTC", "Asia/Tokyo", "America/New_York"], fn tz ->
          is_nil(
            CommaWeb.ProactiveCheck.QuietHours.quiet_hours_until_ms(tz, %{}, "ordinary", now_ms)
          )
        end)

      assert is_binary(daytime_tz)

      {:ok, _profile} =
        profile
        |> Ecto.Changeset.change(%{timezone: daytime_tz})
        |> Repo.update()

      {:ok, _workspace, _ctx, home} = HomeMail.context(owner, %{}, group_id)
      long_until_ms = now_ms + 4 * 3_600_000
      key = MailInteraction.key("ca_gmail", "r9-resched-retry-1")
      orig_schedule_id = SalixStore.Ids.new_schedule_id()

      seed_entry = %{
        "owner_id" => owner["id"],
        "account_id" => "ca_gmail",
        "thread_id" => "r9-resched-retry-1",
        "message_id" => "m-r9-2",
        "subject" => "Resched retry",
        "generation" => 1,
        "state" => "snoozed",
        "automatic" => true,
        "pool" => "ordinary",
        "decision" => nil,
        "request_id" => "seed-r9-2",
        "run_at" => now_ms - 1_000,
        "schedule_id" => orig_schedule_id
      }

      {:ok, conv0} = Conversations.get_group_conversation_record(group_id, home)
      existing0 = Map.get(conv0["metadata"] || %{}, "mail_interactions") || %{}

      assert {:ok, _} =
               ConversationServer.update_group_conversation_metadata_key(
                 group_id,
                 home,
                 "mail_interactions",
                 Map.put(existing0, key, seed_entry)
               )

      assert {:ok, _} =
               ConversationServer.configure_proactive_quiet_window(
                 group_id,
                 home,
                 owner["id"],
                 %{
                   "from_ms" => now_ms - 60_000,
                   "until_ms" => long_until_ms,
                   "reason" => "请假",
                   "request_id" => "qw-r9-2-set"
                 }
               )

      payload = %{
        "group_id" => group_id,
        "conversation_id" => home,
        "key" => key,
        "generation" => 1
      }

      # 1) Fail initial quiet: create to stage pending quiet:<orig_schedule_id>.
      assert {:error, :simulated_schedule_failure} =
               HomeMail.receive_schedule(payload, schedule_id: orig_schedule_id)

      # 2) Clear quiet_window; allow quiet: (gen 2) to succeed and fail qw-resched:hm: (gen 3) once.
      assert {:ok, _} =
               ConversationServer.configure_proactive_quiet_window(
                 group_id,
                 home,
                 owner["id"],
                 %{"clear" => true, "request_id" => "qw-r9-2-clear"}
               )

      :ets.insert(stub_tab, {:fail_create?, false})

      :ets.insert(
        stub_tab,
        {:create_fn,
         fn id, params ->
           case get_in(params, ["payload", "generation"]) do
             2 ->
               :ets.insert(stub_tab, {:quiet_schedule_id, id})
               SalixCluster.Schedules.create(id, params)

             3 ->
               {:error, :simulated_schedule_failure}

             _ ->
               SalixCluster.Schedules.create(id, params)
           end
         end}
      )

      assert {:error, :simulated_schedule_failure} =
               HomeMail.receive_schedule(payload, schedule_id: orig_schedule_id)

      quiet_schedule_id = :ets.lookup_element(stub_tab, :quiet_schedule_id, 2)
      assert is_binary(quiet_schedule_id)

      {:ok, conv_pending} = Conversations.get_group_conversation_record(group_id, home)
      pending_resched = MailInteraction.entries(conv_pending)[key]

      assert get_in(pending_resched, ["pending", "command", "request_id"]) ==
               "qw-resched:hm:" <> orig_schedule_id

      # 3) Restore create/2 and retry with the same orig_schedule_id: recovers and leaves only new schedule.
      :ets.delete(stub_tab, :create_fn)

      assert {:ok, :fired} = HomeMail.receive_schedule(payload, schedule_id: orig_schedule_id)

      {:ok, conv_recovered} = Conversations.get_group_conversation_record(group_id, home)
      recovered = MailInteraction.entries(conv_recovered)[key]

      assert is_nil(recovered["pending"])
      assert recovered["state"] == "snoozed"
      assert recovered["request_id"] == "qw-resched:hm:" <> orig_schedule_id
      assert recovered["run_at"] <= SystemsClock.system_time(:millisecond) + 5_000
      assert quiet_schedule_id in (:ets.lookup_element(stub_tab, :deleted, 2) || [])

      assert is_binary(recovered["schedule_id"]) and
               recovered["schedule_id"] not in [orig_schedule_id, quiet_schedule_id]
    end
  end

  defp wait_for_mailbox_growth(_pid, _q0, 0), do: :ok

  defp wait_for_mailbox_growth(pid, q0, tries) do
    case Process.info(pid, :message_queue_len) do
      {:message_queue_len, q} when q > q0 ->
        :ok

      _ ->
        :erlang.yield()
        wait_for_mailbox_growth(pid, q0, tries - 1)
    end
  end

  defmodule R8SchedulesStub do
    def create(id, params) do
      tab = :persistent_term.get({CommaWeb.ProactiveQuietWindowTest, :r8_schedules_stub})

      case :ets.lookup(tab, :create_fn) do
        [{:create_fn, fun}] when is_function(fun, 2) ->
          fun.(id, params)

        _ ->
          if :ets.lookup_element(tab, :fail_create?, 2) do
            {:error, :simulated_schedule_failure}
          else
            SalixCluster.Schedules.create(id, params)
          end
      end
    end

    def delete(id) do
      tab = :persistent_term.get({CommaWeb.ProactiveQuietWindowTest, :r8_schedules_stub})
      deleted = :ets.lookup_element(tab, :deleted, 2)
      :ets.insert(tab, {:deleted, [id | deleted]})
      SalixCluster.Schedules.delete(id)
    end
  end
end
