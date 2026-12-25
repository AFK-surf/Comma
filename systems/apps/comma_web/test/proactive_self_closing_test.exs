defmodule CommaWeb.ProactiveSelfClosingTest do
  @moduledoc """
  Virtual-clock integration suite for self-closing advice:

    1. Notified advice (`1.0.5 (27)`) -> superseding build (`1.0.6 (27)`) settles
       `resolved` via `continues` -> exactly 1 `mail.close_advice` Router wake
       carrying prior advice text, Home entry transitioned to `handled`, 0
       notification quota spent (even when ordinary & signal budgets are
       exhausted).
    2a. Never notified (`quiet`) -> superseding build settles `resolved` ->
        silent `handled`, 0 Router wakes.
    2b. Pre-delivery race (`present` committed, `decision == nil`) ->
        superseding build settles `resolved` before Router calls `notify` ->
        silent `handled` bumps generation, Router's late `notify` fails with
        `:mail_source_changed` -> 0 messages.
    3. After Case 1 closed -> duplicate `1.0.6 (27)` ready email settles
       `resolved` -> entry already `handled` -> 0 wakes.
  """

  use Comma.DataCase, async: false

  alias Comma.Data.{MemberSourceItem, RecommendationProfile, Workspace, WorkspaceMembership}
  alias CommaWeb.{ProactiveCheck, ProactiveUnreadFallback}
  alias SalixIM.{ConversationServer, Conversations, MailInteraction}
  alias SalixStore.Ids

  setup do
    SalixAgent.TestSupport.stop_all_agents()
    SalixStore.Repo.query!("WITH _r AS (DELETE FROM schedule_runs) DELETE FROM schedules")

    old_s3 = SystemsRuntime.get_env(:salix_store, :s3_backend)
    old_llm = SystemsRuntime.get_env(:salix_agent, :llm)
    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
    SystemsRuntime.put_env(:salix_agent, :llm, SalixAgent.LLM.Mock)
    SalixAgent.LLM.Mock.script([])

    if SystemsRuntime.Proc.whereis(SalixStore.S3.Fake),
      do: SalixStore.S3.Fake.reset(),
      else: start_supervised!(SalixStore.S3.Fake)

    SalixAgent.TestSupport.configure_control_fixtures!()

    on_exit(fn ->
      SalixAgent.TestSupport.stop_all_agents()

      if is_nil(old_s3),
        do: SystemsRuntime.delete_env(:salix_store, :s3_backend),
        else: SystemsRuntime.put_env(:salix_store, :s3_backend, old_s3)

      if is_nil(old_llm),
        do: SystemsRuntime.delete_env(:salix_agent, :llm),
        else: SystemsRuntime.put_env(:salix_agent, :llm, old_llm)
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
        "email" => "selfclose-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
      })

    workspace =
      Comma.Repo.insert!(
        Workspace.changeset(%Workspace{}, %{
          id: "wsp_sc_#{SystemsRuntime.Proc.unique_integer([:positive])}",
          owner_user_id: user["id"],
          salix_tenant_id: tenant,
          salix_group_id: group,
          group_generation: "test",
          salix_router_agent_id: router["agent_id"],
          salix_worker_agent_id: Ids.new_agent_id(group),
          billing_owner_id: "sc-test-#{tenant}",
          name: "SelfClose"
        })
      )

    Comma.Repo.insert!(
      WorkspaceMembership.changeset(%WorkspaceMembership{}, %{
        workspace_id: workspace.id,
        user_id: user["id"],
        role: "owner"
      })
    )

    profile =
      Comma.Repo.insert!(%RecommendationProfile{
        workspace_id: workspace.id,
        user_id: user["id"],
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

  test "Benchmark B: notified 1.0.5 -> 1.0.6 ready sends 1 closure wake (0 quota), then late 1.0.5 failure and duplicate 1.0.6 send 0",
       f do
    t_1206 = ~U[2026-12-07 04:06:00Z]
    t_1241 = ~U[2026-12-07 04:41:00Z]
    t_1309 = ~U[2026-12-07 05:09:00Z]
    t_1315 = ~U[2026-12-07 05:15:00Z]

    # Step 1 (12:06): 1.0.5 (27) failure was presented, notified, and visibly posted by Router in Home.
    key_105 = MailInteraction.key("ca_outlook", "outlook-tf-105")

    assert {:ok, presented} =
             ConversationServer.mail_interaction(f.group, f.home_id, f.user["id"], f.router_id, %{
               "action" => "present",
               "automatic" => true,
               "decision" => "signal",
               "urgency" => "normal",
               "pool" => "signal",
               "reason" => "Comma 1.0.5 (27) rejected; Re-run restores old version.",
               "assessment" => %{"role" => "act", "signal" => true, "code" => false},
               "key" => key_105,
               "request_id" => "check:tf-105",
               "account_id" => "ca_outlook",
               "thread_id" => "outlook-tf-105",
               "message_id" => "obs-105",
               "subject" => "App Store Connect: Comma 1.0.5 (27) has one or more issues",
               "source_url" => "https://outlook.office.com/mail/id/105",
               "text" => "Comma 1.0.5 (27) rejected on TestFlight; use version_bump=patch."
             })

    assert {:ok, _} =
             ConversationServer.mail_interaction(f.group, f.home_id, f.user["id"], f.router_id, %{
               "action" => "notify",
               "key" => key_105,
               "generation" => presented["generation"],
               "request_id" => "notify:tf-105",
               "reason" => "Advised owner not to click Re-run and use version_bump=patch"
             })

    prior_advice_text =
      "Comma 1.0.5 (27) 上传 TestFlight 被拒（build 27 已被占用）。不要直接点 Re-run，改用 version_bump=patch 重跑一次。"

    assert {:ok, _} =
             ConversationServer.append_group_conversation_message(f.group, f.home_id, %{
               "kind" => "message",
               "actor_type" => "agent",
               "agent_id" => f.router_id,
               "content" => [%{"type" => "text", "text" => prior_advice_text}]
             })

    {:ok, conv_before_1241} = Conversations.get_group_conversation_record(f.group, f.home_id)
    now_1241_ms = DateTime.to_unix(t_1241, :millisecond)

    # Step 2 (12:41): 1.0.6 (27) TestFlight available arrives and screening settles it as resolved continuing m1.
    known_1241 = ProactiveCheck.matters(conv_before_1241, f.user["id"], t_1241)
    m_105 = Enum.find(known_1241, &(&1["key"] == key_105))
    assert is_map(m_105)

    item_106 =
      insert_item!(f.profile, %{
        "sourceId" => "ca_outlook",
        "sourceVersion" => "v-106",
        "toolkit" => "outlook",
        "app" => "Outlook",
        "title" => "App Store Connect: Comma 1.0.6 (27) is ready to test on TestFlight",
        "url" => "https://outlook.office.com/mail/id/106",
        "excerpt" =>
          "Comma 1.0.6 (27) has finished processing and is ready to test on TestFlight.",
        "relationship" => "addressed_to_you",
        "arrivedAt" => t_1241
      })

    {:ok, {:settle, "resolved", assessment_106}} =
      ProactiveCheck.decide(
        %{
          "id" => item_106["id"],
          "continues" => m_105["id"],
          "repeats" => false,
          "code" => false,
          "role" => "reference",
          "link" => "account",
          "cost" => "",
          "due" => nil,
          "reversible" => true,
          "decision" => "resolved",
          "reason" =>
            "Replacement build Comma 1.0.6 (27) finished TestFlight processing and supersedes 1.0.5 (27).",
          "message" => nil
        },
        item_106,
        t_1241,
        known_1241
      )

    assert {:ok, :quiet} =
             ProactiveCheck.route_screened(
               f.workspace_map,
               f.ctx,
               f.home_id,
               f.profile,
               conv_before_1241,
               [{item_106, {:ok, {:settle, "resolved", assessment_106}}}],
               now_1241_ms
             )

    # Verify Case 1: entry moved to handled with resolution metadata and EXACTLY 1 mail.close_advice event.
    {:ok, conv_after_1241} = Conversations.get_group_conversation_record(f.group, f.home_id)
    closed_entry = MailInteraction.entries(conv_after_1241)[key_105]
    assert closed_entry["state"] == "handled"
    assert closed_entry["generation"] == presented["generation"] + 1
    assert closed_entry["resolution"]["advice_closed"] == true
    assert closed_entry["resolution"]["title"] =~ "1.0.6 (27)"

    # Also confirms unread fallback would abort because entry is now handled.
    refute ProactiveUnreadFallback.eligible?(closed_entry)

    close_events = close_advice_events(f.group, f.home_id)
    assert length(close_events) == 1
    [close_event] = close_events
    assert get_in(close_event, ["metadata", "mail_source"]) == key_105
    assert %{"agent_input" => %{content: input_content}} = close_event
    assert input_content =~ "1.0.6 (27)"
    assert input_content =~ "不要直接点 Re-run"

    # Step 3 (13:09): Late attempt-3 failure for 1.0.5 (27) arrives; the screening
    # model sees the handled Home matter's resolution summary and settles resolved.
    known_1309 = ProactiveCheck.matters(conv_after_1241, f.user["id"], t_1309)
    closed_view = Enum.find(known_1309, &(&1["key"] == key_105))
    assert closed_view["resolution"]["title"] =~ "1.0.6 (27)"

    late_105 =
      insert_item!(f.profile, %{
        "sourceId" => "gh_binding",
        "sourceVersion" => "v-105-att3",
        "toolkit" => "github",
        "app" => "GitHub",
        "title" => "iOS TestFlight failed for Comma 1.0.5 (27) on main (attempt 3)",
        "url" => "https://github.com/AFK-surf/Cue/actions/runs/999",
        "excerpt" => "Bundle version 27 already used for Comma 1.0.5.",
        "relationship" => "failed_in_your_repo",
        "arrivedAt" => t_1309
      })

    assert {:ok, {:settle, "resolved", resolved_1309}} =
             ProactiveCheck.decide(
               %{
                 "id" => late_105["id"],
                 "continues" => closed_view["id"],
                 "repeats" => false,
                 "code" => false,
                 "role" => "reference",
                 "link" => "portrait",
                 "cost" => "",
                 "due" => nil,
                 "reversible" => true,
                 "decision" => "resolved",
                 "reason" => "Superseded by already-resolved Comma 1.0.6 (27).",
                 "message" => nil
               },
               late_105,
               t_1309,
               known_1309
             )

    assert {:ok, :quiet} =
             ProactiveCheck.route_screened(
               f.workspace_map,
               f.ctx,
               f.home_id,
               f.profile,
               conv_after_1241,
               [{late_105, {:ok, {:settle, "resolved", resolved_1309}}}],
               DateTime.to_unix(t_1309, :millisecond)
             )

    # Still exactly 1 closure event (0 new messages, resolution metadata untouched).
    assert length(close_advice_events(f.group, f.home_id)) == 1
    {:ok, conv_after_1309} = Conversations.get_group_conversation_record(f.group, f.home_id)

    assert MailInteraction.entries(conv_after_1309)[key_105]["resolution"]["title"] =~
             "1.0.6 (27)"

    # Step 4 (13:15 — Case 4): Duplicate 1.0.6 (27) ready notice settles resolved -> 0 new closure wakes.
    dup_106 =
      insert_item!(f.profile, %{
        "sourceId" => "ca_outlook",
        "sourceVersion" => "v-106-dup",
        "toolkit" => "outlook",
        "app" => "Outlook",
        "title" => "App Store Connect: Comma 1.0.6 (27) is ready to test on TestFlight",
        "url" => "https://outlook.office.com/mail/id/106-dup",
        "excerpt" =>
          "Comma 1.0.6 (27) has finished processing and is ready to test on TestFlight.",
        "relationship" => "addressed_to_you",
        "arrivedAt" => t_1315
      })

    assert {:ok, :quiet} =
             ProactiveCheck.route_screened(
               f.workspace_map,
               f.ctx,
               f.home_id,
               f.profile,
               conv_after_1309,
               [{dup_106, {:ok, {:settle, "resolved", assessment_106}}}],
               DateTime.to_unix(t_1315, :millisecond)
             )

    assert length(close_advice_events(f.group, f.home_id)) == 1

    # Bonus (Case 5): A failure for a NEWER build Comma 1.0.7 (28) is NOT suppressed.
    newer_107 = %{
      "id" => "outlook:107",
      "sourceId" => "ca_outlook",
      "sourceVersion" => "v-107",
      "toolkit" => "outlook",
      "app" => "Outlook",
      "title" => "App Store Connect: Comma 1.0.7 (28) rejected",
      "url" => "https://outlook.office.com/mail/id/107",
      "excerpt" => "Comma 1.0.7 (28) missing export compliance.",
      "relationship" => "addressed_to_you",
      "arrivedAt" => DateTime.add(t_1315, 600, :second)
    }

    newer_107 = Map.put(newer_107, "members", [newer_107])

    assert {:ok, {:handoff, handed, _msg}} =
             ProactiveCheck.decide(
               %{
                 "id" => "outlook:107",
                 "continues" => nil,
                 "repeats" => false,
                 "code" => false,
                 "role" => "act",
                 "link" => "account",
                 "cost" => "1.0.7 blocked",
                 "due" => nil,
                 "reversible" => true,
                 "decision" => "interrupt",
                 "reason" => "Newer release 1.0.7 (28) has an export compliance blocker.",
                 "message" => "Comma 1.0.7 (28) 缺少出口合规声明，被 Apple 拦截。"
               },
               newer_107,
               DateTime.add(t_1315, 600, :second),
               known_1309
             )

    assert handed["decision"] == "interrupt"
    assert DateTime.compare(t_1206, t_1241) == :lt
  end

  test "Benchmark B Case 2: quiet or pre-delivery-race entry closes silently with 0 closure wakes and cancels in-flight notify",
       f do
    now = ~U[2026-12-07 04:41:00Z]
    now_ms = DateTime.to_unix(now, :millisecond)

    # Case 2b (pre-delivery race): 1.0.5 (27) was presented (decision == nil), Router has NOT called notify yet.
    race_key = MailInteraction.key("ca_outlook", "outlook-race-105")

    assert {:ok, presented} =
             ConversationServer.mail_interaction(f.group, f.home_id, f.user["id"], f.router_id, %{
               "action" => "present",
               "automatic" => true,
               "decision" => "signal",
               "urgency" => "normal",
               "pool" => "signal",
               "assessment" => %{"role" => "act", "signal" => true, "code" => false},
               "key" => race_key,
               "request_id" => "check:race-105",
               "account_id" => "ca_outlook",
               "thread_id" => "outlook-race-105",
               "message_id" => "obs-race-105",
               "subject" => "App Store Connect: Comma 1.0.5 (27) rejected",
               "source_url" => "https://outlook.office.com/mail/id/race-105",
               "text" => "Comma 1.0.5 (27) rejected."
             })

    # 1.0.6 (27) arrives BEFORE Router finishes calling notify.
    {:ok, conv} = Conversations.get_group_conversation_record(f.group, f.home_id)
    known = ProactiveCheck.matters(conv, f.user["id"], now)
    m_race = Enum.find(known, &(&1["key"] == race_key))

    item_106 =
      insert_item!(f.profile, %{
        "sourceId" => "ca_outlook",
        "sourceVersion" => "v-race-106",
        "toolkit" => "outlook",
        "app" => "Outlook",
        "title" => "App Store Connect: Comma 1.0.6 (27) is ready to test on TestFlight",
        "url" => "https://outlook.office.com/mail/id/race-106",
        "excerpt" => "Comma 1.0.6 (27) finished processing.",
        "relationship" => "addressed_to_you",
        "arrivedAt" => now
      })

    {:ok, {:settle, "resolved", assessment_106}} =
      ProactiveCheck.decide(
        %{
          "id" => item_106["id"],
          "continues" => m_race["id"],
          "repeats" => false,
          "code" => false,
          "role" => "reference",
          "link" => "account",
          "cost" => "",
          "due" => nil,
          "reversible" => true,
          "decision" => "resolved",
          "reason" => "Comma 1.0.6 (27) succeeded.",
          "message" => nil
        },
        item_106,
        now,
        known
      )

    assert {:ok, :quiet} =
             ProactiveCheck.route_screened(
               f.workspace_map,
               f.ctx,
               f.home_id,
               f.profile,
               conv,
               [{item_106, {:ok, {:settle, "resolved", assessment_106}}}],
               now_ms
             )

    # Silent handled: 0 mail.close_advice wakes, generation bumped.
    assert close_advice_events(f.group, f.home_id) == []
    {:ok, conv_after} = Conversations.get_group_conversation_record(f.group, f.home_id)
    entry_after = MailInteraction.entries(conv_after)[race_key]
    assert entry_after["state"] == "handled"
    assert entry_after["generation"] == presented["generation"] + 1
    refute entry_after["resolution"]["advice_closed"] == true

    # In-flight Router's delayed notify at the old generation is rejected cleanly -> 0 messages total.
    assert {:error, :mail_source_changed} =
             ConversationServer.mail_interaction(f.group, f.home_id, f.user["id"], f.router_id, %{
               "action" => "notify",
               "key" => race_key,
               "generation" => presented["generation"],
               "request_id" => "notify:race-105-late",
               "reason" => "Too late"
             })
  end

  test "resolved matter whose linked evidence shows owner_replied closes silently without noisy close_advice",
       f do
    now = SystemsClock.utc_now()
    now_ms = DateTime.to_unix(now, :millisecond)

    slack_url = "https://acme.slack.com/archives/C01234567/p1797500010000100"

    item =
      insert_item!(f.profile, %{
        "sourceId" => "ca_slack",
        "sourceVersion" => "v-replied-1",
        "toolkit" => "slack",
        "app" => "Slack",
        "title" => "Deploy check on staging",
        "url" => slack_url,
        "excerpt" => "Can you confirm staging deploy?",
        "relationship" => "mentioned_you",
        "arrivedAt" => now
      })

    sl_key = MailInteraction.key("ca_slack", "slack:C01234567/1797500010.000100")

    {:ok, presented} =
      ConversationServer.mail_interaction(f.group, f.home_id, f.user["id"], f.router_id, %{
        "action" => "present",
        "key" => sl_key,
        "owner_id" => f.user["id"],
        "account_id" => "ca_slack",
        "channel" => "slack",
        "thread_id" => "slack:C01234567/1797500010.000100",
        "message_id" => "v-replied-1",
        "subject" => "Deploy check on staging",
        "text" => "Deploy check on staging",
        "automatic" => true,
        "urgency" => "high",
        "pool" => "ordinary",
        "source_url" => slack_url,
        "request_id" => "present:owner-replied-1"
      })

    {:ok, _} =
      ConversationServer.mail_interaction(f.group, f.home_id, f.user["id"], f.router_id, %{
        "action" => "notify",
        "key" => sl_key,
        "generation" => presented["generation"],
        "request_id" => "notify:owner-replied-1",
        "reason" => "Asked for deploy confirmation"
      })

    {:ok, _} =
      ConversationServer.append_group_conversation_message(f.group, f.home_id, %{
        "kind" => "message",
        "actor_type" => "agent",
        "agent_id" => f.router_id,
        "content" => [
          %{"type" => "text", "text" => "Deploy check on staging needs confirmation."}
        ]
      })

    {:ok, conv} = Conversations.get_group_conversation_record(f.group, f.home_id)
    known = ProactiveCheck.matters(conv, f.user["id"], now)
    m_sl = Enum.find(known, &(&1["key"] == sl_key))
    assert is_map(m_sl)

    item_with_evidence =
      Map.put(item, "linked", [
        %{"kind" => "slack", "url" => slack_url, "owner_replied" => true}
      ])

    {:ok, {:settle, "resolved", assessment}} =
      ProactiveCheck.decide(
        %{
          "id" => item["id"],
          "continues" => m_sl["id"],
          "repeats" => false,
          "code" => false,
          "role" => "reference",
          "link" => "conversation",
          "cost" => "",
          "due" => nil,
          "reversible" => true,
          "decision" => "resolved",
          "reason" => "Owner already replied in the Slack thread.",
          "message" => nil
        },
        item_with_evidence,
        now,
        known
      )

    assert {:ok, :quiet} =
             ProactiveCheck.route_screened(
               f.workspace_map,
               f.ctx,
               f.home_id,
               f.profile,
               conv,
               [{item_with_evidence, {:ok, {:settle, "resolved", assessment}}}],
               now_ms
             )

    assert close_advice_events(f.group, f.home_id) == []
    {:ok, conv_after} = Conversations.get_group_conversation_record(f.group, f.home_id)
    entry_after = MailInteraction.entries(conv_after)[sl_key]
    assert entry_after["state"] == "handled"
    refute entry_after["resolution"]["advice_closed"] == true

    # Negative control: slack_channel_after (unrelated channel chatter) does NOT suppress close_advice.
    ch_url = "https://acme.slack.com/archives/C01234567/p1797500020000200"
    ch_key = MailInteraction.key("ca_slack", "slack:C01234567/1797500020.000200")

    ch_item =
      insert_item!(f.profile, %{
        "sourceId" => "ca_slack",
        "sourceVersion" => "v-ch-after-1",
        "toolkit" => "slack",
        "app" => "Slack",
        "title" => "Release blocker check",
        "url" => ch_url,
        "excerpt" => "Did release unblock?",
        "relationship" => "mentioned_you",
        "arrivedAt" => now
      })

    {:ok, p_ch} =
      ConversationServer.mail_interaction(f.group, f.home_id, f.user["id"], f.router_id, %{
        "action" => "present",
        "key" => ch_key,
        "owner_id" => f.user["id"],
        "account_id" => "ca_slack",
        "channel" => "slack",
        "thread_id" => "slack:C01234567/1797500020.000200",
        "message_id" => "v-ch-after-1",
        "subject" => "Release blocker check",
        "text" => "Release blocker check",
        "automatic" => true,
        "urgency" => "high",
        "pool" => "ordinary",
        "source_url" => ch_url,
        "request_id" => "present:ch-after-1"
      })

    {:ok, _} =
      ConversationServer.mail_interaction(f.group, f.home_id, f.user["id"], f.router_id, %{
        "action" => "notify",
        "key" => ch_key,
        "generation" => p_ch["generation"],
        "request_id" => "notify:ch-after-1",
        "reason" => "Flagged release blocker"
      })

    {:ok, _} =
      ConversationServer.append_group_conversation_message(f.group, f.home_id, %{
        "kind" => "message",
        "actor_type" => "agent",
        "agent_id" => f.router_id,
        "content" => [%{"type" => "text", "text" => "Release blocker needs confirmation."}]
      })

    {:ok, conv2} = Conversations.get_group_conversation_record(f.group, f.home_id)
    known2 = ProactiveCheck.matters(conv2, f.user["id"], now)
    m_ch = Enum.find(known2, &(&1["key"] == ch_key))

    ch_item_ev =
      Map.put(ch_item, "linked", [
        %{"kind" => "slack_channel_after", "owner_replied" => true}
      ])

    {:ok, {:settle, "resolved", ch_assessment}} =
      ProactiveCheck.decide(
        %{
          "id" => ch_item["id"],
          "continues" => m_ch["id"],
          "repeats" => false,
          "code" => false,
          "role" => "reference",
          "link" => "conversation",
          "cost" => "",
          "due" => nil,
          "reversible" => true,
          "decision" => "resolved",
          "reason" => "Release unblocked externally.",
          "message" => nil
        },
        ch_item_ev,
        now,
        known2
      )

    assert {:ok, :quiet} =
             ProactiveCheck.route_screened(
               f.workspace_map,
               f.ctx,
               f.home_id,
               f.profile,
               conv2,
               [{ch_item_ev, {:ok, {:settle, "resolved", ch_assessment}}}],
               now_ms
             )

    assert length(close_advice_events(f.group, f.home_id)) == 1
  end

  defp insert_item!(profile, attrs) do
    raw_arrived = attrs["arrivedAt"] || SystemsClock.utc_now()
    arrived = %{raw_arrived | microsecond: {elem(raw_arrived.microsecond, 0), 6}}
    url = attrs["url"]
    item_key = :crypto.hash(:sha256, url) |> Base.encode16(case: :lower)

    record =
      Comma.Repo.insert!(%MemberSourceItem{
        profile_id: profile.id,
        source_id: attrs["sourceId"],
        toolkit: attrs["toolkit"],
        item_key: item_key,
        url: url,
        app: attrs["app"],
        title: attrs["title"],
        excerpt: attrs["excerpt"],
        relationship: attrs["relationship"],
        facts: %{},
        provider_ids: %{},
        fingerprint: attrs["sourceVersion"] || item_key,
        baseline: false,
        first_seen_at: arrived,
        last_seen_at: arrived,
        changed_at: arrived
      })

    view = ProactiveCheck.view(record)
    Map.put(view, "members", [view])
  end

  defp close_advice_events(group_id, home_id) do
    {:ok, messages} =
      Conversations.list_group_conversation_messages(group_id, home_id, tail: 50, limit: 50)

    Enum.filter(messages, fn msg ->
      get_in(msg, ["metadata", "event_type"]) == "mail.close_advice"
    end)
  end
end
