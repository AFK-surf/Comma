defmodule CommaWeb.ProactiveQuietHoursEgressTest do
  @moduledoc """
  Unified night quiet-hours (`22:00–09:00` local) egress contract tests across
  proactive producers:

    1. Overnight `close_advice` atomically closes `MailInteraction` right away
       and schedules zero-LLM morning Home delivery at `09:00` local.
    2. `ProactiveUnreadFallback` excludes `"task"` matters and snoozes overnight
       instead of forwarding to personal IM during quiet hours.
    3. `ProactiveTask` snoozes overnight instead of waking Home at night.
    4. `HomeMail.receive_schedule` re-snoozes unnotified automatic snoozes to
       `09:00` local while allowing explicit user-requested reminders to pierce.
    5. `Comma.Recommendations.get` refreshes `profile.timezone` when the member
       reports a changed non-UTC IANA timezone (travel), while ignoring UTC/nil.
  """

  use SystemsClock.Case, async: false
  use SalixAgent.TestSupport.Settle, scope: ["Elixir.CommaWeb", "Elixir.Comma"]

  import Ecto.Query

  alias Comma.Data.{MemberSourceItem, RecommendationProfile, Workspace, WorkspaceMembership}
  alias Comma.{Recommendations, Repo}

  alias CommaWeb.{
    HomeMail,
    ProactiveCheck,
    ProactiveDeferredDelivery,
    ProactiveTask,
    ProactiveUnreadFallback
  }

  alias SalixIM.{ConversationServer, Conversations, MailInteraction}
  alias SalixStore.Ids

  defp advance_to_local_time!(timezone, hour, minute) do
    now = SystemsClock.utc_now()
    {:ok, local_now} = DateTime.shift_zone(now, timezone)
    today = DateTime.to_date(local_now)
    target_time = Time.new!(hour, minute, 0)

    candidate =
      case DateTime.new(today, target_time, timezone) do
        {:ok, dt} -> dt
        {:ambiguous, dt, _} -> dt
        {:gap, _, dt} -> dt
      end

    target_local =
      if DateTime.compare(candidate, local_now) == :gt do
        candidate
      else
        case DateTime.new(Date.add(today, 1), target_time, timezone) do
          {:ok, dt} -> dt
          {:ambiguous, dt, _} -> dt
          {:gap, _, dt} -> dt
        end
      end

    {:ok, target_utc} = DateTime.shift_zone(target_local, "Etc/UTC")

    delta_ms =
      max(DateTime.to_unix(target_utc, :millisecond) - DateTime.to_unix(now, :millisecond), 0)

    SystemsClock.advance(delta_ms)
    target_utc
  end

  setup_all do
    unless SystemsRuntime.Proc.whereis(BillingCore.Repo), do: start_supervised!(BillingCore.Repo)
    Ecto.Adapters.SQL.Sandbox.mode(BillingCore.Repo, :manual)
    :ok
  end

  setup do
    comma_owner = CommaWeb.TestRepoSandbox.start_owner!(:transaction)
    billing_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(BillingCore.Repo, shared: true)

    SalixAgent.TestSupport.stop_all_agents()
    SalixStore.Repo.query!("WITH _a AS (DELETE FROM schedule_runs) DELETE FROM schedules")
    Repo.delete_all(from(j in Oban.Job, where: j.queue == "comma_external"))

    old_s3 = SystemsRuntime.get_env(:salix_store, :s3_backend)
    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)

    if SystemsRuntime.Proc.whereis(SalixStore.S3.Fake),
      do: SalixStore.S3.Fake.reset(),
      else: start_supervised!(SalixStore.S3.Fake)

    SalixAgent.TestSupport.configure_control_fixtures!()

    on_exit(fn ->
      SalixAgent.TestSupport.stop_all_agents()
      CommaWeb.TestRepoSandbox.stop_owner(comma_owner)
      Ecto.Adapters.SQL.Sandbox.stop_owner(billing_owner)

      if is_nil(old_s3),
        do: SystemsRuntime.delete_env(:salix_store, :s3_backend),
        else: SystemsRuntime.put_env(:salix_store, :s3_backend, old_s3)
    end)

    tenant = SalixAgent.TestSupport.new_tenant_id()
    group = Ids.new_group_id(tenant)

    router =
      SalixAgent.TestSupport.create_control_agent!(Ids.new_agent_id(group), %{
        "tenant_id" => tenant,
        "group_id" => group,
        "role" => "router"
      })

    SalixAgent.TestSupport.create_control_group!(group, %{"router_agent_id" => router["agent_id"]})

    {:ok, user} =
      Comma.Accounts.create_user(%{
        "email" => "qh-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
      })

    workspace =
      Repo.insert!(
        Workspace.changeset(%Workspace{}, %{
          id: "wsp_qh_#{SystemsRuntime.Proc.unique_integer([:positive])}",
          owner_user_id: user["id"],
          salix_tenant_id: tenant,
          salix_group_id: group,
          group_generation: "test",
          salix_router_agent_id: router["agent_id"],
          salix_worker_agent_id: Ids.new_agent_id(group),
          billing_owner_id: "qh-test-#{tenant}",
          name: "QuietHours"
        })
      )

    Repo.insert!(
      WorkspaceMembership.changeset(%WorkspaceMembership{}, %{
        workspace_id: workspace.id,
        user_id: user["id"],
        role: "owner"
      })
    )

    profile =
      Repo.insert!(%RecommendationProfile{
        workspace_id: workspace.id,
        user_id: user["id"],
        timezone: "Asia/Singapore",
        relevance_mode: "member",
        sources: [],
        source_revision: 1,
        snapshot_source_revision: 1
      })

    {:ok, home} = SalixIM.RouterConversationInput.ensure(group)

    ctx = %{
      tenant_id: tenant,
      group_id: group,
      agent_id: router["agent_id"],
      session_id: router["router_session_id"]
    }

    workspace_map = %{
      "id" => workspace.id,
      "default_group_id" => group,
      "router_agent_id" => router["agent_id"]
    }

    %{
      user: user,
      workspace: workspace,
      workspace_map: workspace_map,
      profile: profile,
      group: group,
      home_id: home["conversation_id"],
      router_id: router["agent_id"],
      ctx: ctx
    }
  end

  test "overnight close_advice atomically marks handled and delivers zero-LLM Home closure at 09:00 local",
       f do
    _ = advance_to_local_time!("Asia/Singapore", 23, 30)
    now_ms = SystemsClock.system_time(:millisecond)
    morning_ms = ProactiveCheck.quiet_hours_until_ms("Asia/Singapore", %{}, "ordinary", now_ms)
    assert is_integer(morning_ms)

    key = MailInteraction.key("ca_gmail", "gmail-certum-1")

    {:ok, _} =
      ConversationServer.mail_interaction(f.group, f.home_id, f.user["id"], f.router_id, %{
        "action" => "present",
        "automatic" => true,
        "urgency" => "high",
        "decision" => "interrupt",
        "pool" => "ordinary",
        "key" => key,
        "request_id" => "present-1",
        "account_id" => "ca_gmail",
        "thread_id" => "gmail-certum-1",
        "message_id" => "msg-1",
        "subject" => "Certum invoice verification",
        "source_url" => "https://mail.google.com/mail/u/0/#inbox/certum",
        "text" => "Upload address invoice for Certum.",
        "assessment" => %{"role" => "act", "link" => "account", "cost" => "Order stalled"}
      })

    {:ok, _} =
      ConversationServer.mail_interaction(f.group, f.home_id, f.user["id"], f.router_id, %{
        "action" => "notify",
        "key" => key,
        "generation" => 1,
        "request_id" => "notify-1"
      })

    {:ok, _} =
      ConversationServer.append_group_conversation_agent_message(
        f.group,
        f.home_id,
        f.router_id,
        %{
          "content" => [%{"type" => "text", "text" => "Please upload your Certum invoice."}],
          "client_request_id" => "router-notify-1"
        }
      )

    {:ok, conv} = Conversations.get_group_conversation_record(f.group, f.home_id)

    record =
      Repo.insert!(%MemberSourceItem{
        profile_id: f.profile.id,
        source_id: "ca_gmail",
        toolkit: "gmail",
        item_key: "gmail-certum-2",
        fingerprint: "fp-resolved-1",
        title: "Certum order approved",
        url: "https://mail.google.com/mail/u/0/#inbox/certum",
        excerpt: "Your verification is complete.",
        relationship: "awaiting_your_reply",
        first_seen_at: SystemsClock.utc_now(),
        changed_at: SystemsClock.utc_now(),
        last_seen_at: SystemsClock.utc_now()
      })

    matter =
      ProactiveCheck.view(record)
      |> Map.put("sourceId", "ca_gmail")
      |> Map.put("sourceVersion", "fp-resolved-1")

    resolved_assessment = %{
      "role" => "reference",
      "reason" => "Certum approved the verification.",
      "continues" => %{"key" => key}
    }

    assert {:ok, :quiet} =
             ProactiveCheck.route_screened(
               f.workspace_map,
               f.ctx,
               f.home_id,
               f.profile,
               conv,
               [{matter, {:ok, {:settle, "resolved", resolved_assessment}}}],
               now_ms
             )

    # 1. Entry is atomically closed overnight (no unread fallback or stale followups).
    {:ok, updated_conv} = Conversations.get_group_conversation_record(f.group, f.home_id)
    entry = MailInteraction.entries(updated_conv)[key]
    assert entry["state"] == "handled"
    assert get_in(entry, ["resolution", "advice_closed"]) == true

    # 2. Zero mail.close_advice Router wake at night; one deferred Oban job scheduled for 09:00 local.
    {:ok, msgs_night} = Conversations.list_group_conversation_messages(f.group, f.home_id)

    refute Enum.any?(
             msgs_night,
             &(get_in(&1, ["metadata", "event_type"]) == "mail.close_advice")
           )

    [job] =
      Repo.all(
        from(j in Oban.Job,
          where: j.worker == "CommaWeb.ProactiveDeferredDelivery"
        )
      )

    assert job.args["kind"] == "close_advice"
    assert DateTime.to_unix(job.scheduled_at, :millisecond) == morning_ms

    # Running the job while still at night snoozes instead of posting.
    assert {:snooze, snooze_s} = ProactiveDeferredDelivery.perform(job)
    assert snooze_s > 0

    # At 09:00 local, the job posts ONE deterministic closure message straight to Home (zero LLM).
    advance_to_local_time!("Asia/Singapore", 9, 0)
    assert :ok = ProactiveDeferredDelivery.perform(job)

    {:ok, msgs_morning} = Conversations.list_group_conversation_messages(f.group, f.home_id)

    closure_msgs =
      Enum.filter(
        msgs_morning,
        &(get_in(&1, ["metadata", "message_type"]) == "proactive_close_advice")
      )

    assert length(closure_msgs) == 1
    assert hd(closure_msgs)["content"] |> hd() |> Map.get("text") =~ "Certum"

    # closure_message_text strips Slack angle-bracket links/mentions and Unicode PUA artifacts.
    dirty_text =
      ProactiveDeferredDelivery.closure_message_text(
        %{
          "subject" =>
            "PR <https://github.com/AFK-surf/Cue/pull/8094|Cue #8094> \uE005 by <@U12345678|alice> in <#C12345678|eng>",
          "summary" =>
            "Merged via <https://github.com/AFK-surf/Cue/pull/8094> \uE005 pinged <@U12345678>."
        },
        "zh-CN"
      )

    assert dirty_text =~ "Cue #8094"
    assert dirty_text =~ "@alice"
    assert dirty_text =~ "#eng"
    refute dirty_text =~ "<https://"
    refute dirty_text =~ "\uE005"
    refute dirty_text =~ "U12345678"

    # When a valid HTTPS URL is provided, inline the link directly into the sentence with no trailing reference line.
    inlined_closure =
      ProactiveDeferredDelivery.closure_message_text(
        %{
          "subject" => "PR #871 Windows updater",
          "closure_text" => "Merged into main",
          "url" => "https://github.com/AFK-surf/zan/pull/871"
        },
        "en"
      )

    assert inlined_closure =~
             "[PR #871 Windows updater](https://github.com/AFK-surf/zan/pull/871)"

    refute inlined_closure =~ "\n\n["

    # URLs containing `)` encode to `%29` in Markdown links and must still appear exactly once
    # across both deferred closures and due reminders; blank subjects retain the fallback link.
    paren_closure =
      ProactiveDeferredDelivery.closure_message_text(
        %{
          "subject" => "Build",
          "closure_text" => "Fixed",
          "url" => "https://e.test/a)b"
        },
        "en"
      )

    assert paren_closure =~ "[Build](https://e.test/a%29b)"
    refute paren_closure =~ "\n\n["
    assert length(String.split(paren_closure, "https://e.test/a%29b")) == 2

    blank_subject_closure =
      ProactiveDeferredDelivery.closure_message_text(
        %{"subject" => "", "closure_text" => "Fixed", "url" => "https://e.test/a)b"},
        "en"
      )

    assert String.ends_with?(blank_subject_closure, " [Source](https://e.test/a%29b)")
    assert length(String.split(blank_subject_closure, "https://e.test/a%29b")) == 2

    paren_due =
      CommaWeb.HomeMail.due_text(
        %{"subject" => "Build", "source_url" => "https://e.test/a)b"},
        "en",
        true
      )

    assert paren_due =~ "[Build](https://e.test/a%29b)"
    refute paren_due =~ "\n\n["
    assert length(String.split(paren_due, "https://e.test/a%29b")) == 2

    blank_due =
      CommaWeb.HomeMail.due_text(
        %{"subject" => "", "source_url" => "https://e.test/a)b"},
        "en",
        false
      )

    assert String.ends_with?(blank_due, " [Source](https://e.test/a%29b)")
    assert length(String.split(blank_due, "https://e.test/a%29b")) == 2
  end

  test "ProactiveUnreadFallback excludes task accounts and ProactiveTask snoozes overnight", f do
    refute ProactiveUnreadFallback.eligible?(%{
             "automatic" => true,
             "account_id" => "task",
             "pool" => "agent",
             "decision" => %{"decision" => "notify"},
             "state" => "active"
           })

    advance_to_local_time!("Asia/Singapore", 23, 30)

    {:ok, task} =
      ConversationServer.create_group_conversation(f.group, %{
        "kind" => "agent_task",
        "title" => "Overnight build",
        "owner_user_id" => f.user["id"],
        "created_by_agent_id" => f.router_id,
        "status" => "failed"
      })

    job = %Oban.Job{args: %{"group_id" => f.group, "task_id" => task["conversation_id"]}}
    assert {:snooze, delay_s} = ProactiveTask.perform(job)
    assert delay_s >= 9 * 3600

    # At 09:00 local, ProactiveTask delivers cleanly.
    advance_to_local_time!("Asia/Singapore", 9, 0)
    assert :ok = ProactiveTask.perform(job)
  end

  test "HomeMail.receive_schedule re-snoozes unnotified automatic snoozes overnight while explicit snoozes pierce",
       f do
    advance_to_local_time!("Asia/Singapore", 23, 30)
    now_ms = SystemsClock.system_time(:millisecond)
    morning_ms = ProactiveCheck.quiet_hours_until_ms("Asia/Singapore", %{}, "ordinary", now_ms)
    assert is_integer(morning_ms)

    auto_key = MailInteraction.key("ca_gmail", "auto-snooze-1")

    {:ok, _} =
      ConversationServer.mail_interaction(f.group, f.home_id, f.user["id"], f.router_id, %{
        "action" => "present",
        "automatic" => true,
        "urgency" => "high",
        "decision" => "interrupt",
        "pool" => "ordinary",
        "key" => auto_key,
        "request_id" => "present-auto-1",
        "account_id" => "ca_gmail",
        "thread_id" => "auto-snooze-1",
        "message_id" => "m-auto-1",
        "subject" => "Automatic deferred item",
        "source_url" => "https://mail.google.com/mail/u/0/#inbox/auto1",
        "text" => "Automatic deferred item.",
        "assessment" => %{"role" => "act", "link" => "account", "cost" => "Needs reply"}
      })

    {:ok, snoozed} =
      ConversationServer.mail_interaction(f.group, f.home_id, f.user["id"], f.router_id, %{
        "action" => "snooze",
        "key" => auto_key,
        "generation" => 1,
        "request_id" => "snooze-auto-1",
        "run_at" => now_ms + 60_000,
        "reason" => "budget closed"
      })

    schedule_id = snoozed["schedule_id"]
    gen = snoozed["generation"]

    assert {:ok, :fired} =
             HomeMail.receive_schedule(
               %{
                 "group_id" => f.group,
                 "conversation_id" => f.home_id,
                 "key" => auto_key,
                 "generation" => gen
               },
               schedule_id: schedule_id
             )

    {:ok, after_conv} = Conversations.get_group_conversation_record(f.group, f.home_id)
    after_entry = MailInteraction.entries(after_conv)[auto_key]
    assert after_entry["state"] == "snoozed"
    assert after_entry["run_at"] == morning_ms
    assert after_entry["followup_reason"] == "budget closed"
    assert after_entry["snooze_cause"] == "quiet_hours"

    # Explicit user-requested reminder (automatic: false) pierces quiet hours.
    user_key = MailInteraction.key("ca_gmail", "user-snooze-1")

    {:ok, _} =
      ConversationServer.mail_interaction(f.group, f.home_id, f.user["id"], f.router_id, %{
        "action" => "present",
        "automatic" => false,
        "key" => user_key,
        "request_id" => "present-user-1",
        "account_id" => "ca_gmail",
        "thread_id" => "user-snooze-1",
        "message_id" => "m-user-1",
        "subject" => "User requested midnight reminder",
        "source_url" => "https://mail.google.com/mail/u/0/#inbox/user1",
        "text" => "User requested midnight reminder."
      })

    {:ok, user_snoozed} =
      ConversationServer.mail_interaction(f.group, f.home_id, f.user["id"], f.router_id, %{
        "action" => "snooze",
        "key" => user_key,
        "generation" => 1,
        "request_id" => "snooze-user-1",
        "run_at" => now_ms + 60_000,
        "reason" => "user asked for 23:30"
      })

    assert {:ok, :fired} =
             HomeMail.receive_schedule(
               %{
                 "group_id" => f.group,
                 "conversation_id" => f.home_id,
                 "key" => user_key,
                 "generation" => user_snoozed["generation"]
               },
               schedule_id: user_snoozed["schedule_id"]
             )

    {:ok, conv_user} = Conversations.get_group_conversation_record(f.group, f.home_id)
    assert MailInteraction.entries(conv_user)[user_key]["state"] == "active"
  end

  test "Recommendations.get refreshes profile.timezone on valid non-UTC timezone change and ignores UTC/nil",
       f do
    assert {:ok, _} = Recommendations.get(f.user, %{}, f.workspace.id, "America/Los_Angeles")
    assert Repo.get!(RecommendationProfile, f.profile.id).timezone == "America/Los_Angeles"

    # UTC or nil must NOT clobber the member's real local timezone.
    assert {:ok, _} = Recommendations.get(f.user, %{}, f.workspace.id, "Etc/UTC")
    assert Repo.get!(RecommendationProfile, f.profile.id).timezone == "America/Los_Angeles"

    assert {:ok, _} = Recommendations.get(f.user, %{}, f.workspace.id, nil)
    assert Repo.get!(RecommendationProfile, f.profile.id).timezone == "America/Los_Angeles"
  end
end
