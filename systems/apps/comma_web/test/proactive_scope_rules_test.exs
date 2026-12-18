defmodule CommaWeb.ProactiveScopeRulesTest do
  use SystemsClock.Case, async: false
  use SalixAgent.TestSupport.Settle, scope: ["Elixir.CommaWeb", "Elixir.Comma"]

  import Comma.WorkspaceTestSupport

  alias Comma.{Accounts, Recommendations}
  alias CommaWeb.{HomeMail, Proactive, ProactiveCheck, ProactiveDirectHome}
  alias CommaWeb.ProactiveCheck.Pipeline

  alias SalixIM.{
    ConversationQuestion,
    Conversations,
    ConversationServer,
    MailInteraction,
    RouterConversationInput
  }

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

  describe "2nd-dismiss scope mute prompt" do
    test "prompts on 2nd dismiss, applies mute/brief_only deterministically, enforces in Pipeline, and allows owner clear" do
      {:ok, owner} =
        Accounts.create_user(%{
          "email" => "scope-mute-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
        })

      workspace = create_ready_workspace!(owner, %{"name" => "Scope Mute Test"})
      {:ok, profile} = Recommendations.ensure_runtime_profile(workspace["id"], owner["id"])
      {:ok, workspace, ctx, home} = HomeMail.context(owner, %{}, workspace["default_group_id"])
      group_id = workspace["default_group_id"]
      owner_id = owner["id"]
      now_dt = SystemsClock.utc_now()
      now_ms = DateTime.to_unix(now_dt, :millisecond)

      slack_url_1 =
        "https://acme.slack.com/archives/C0BEVT4QPC7/p1795000001000100"

      slack_url_2 =
        "https://acme.slack.com/archives/C0BEVT4QPC7/p1795000002000100"

      item_1 = slack_item("m1", slack_url_1, "Weekly marketing recap #1", now_dt)
      item_2 = slack_item("m2", slack_url_2, "Weekly marketing recap #2", now_dt)

      # Deliver two direct Home cards from the same Slack channel #marketing-alerts.
      msg_1 = deliver_direct_home!(group_id, home, owner_id, ctx, profile, item_1, "k1")
      msg_2 = deliver_direct_home!(group_id, home, owner_id, ctx, profile, item_2, "k2")

      assert get_in(msg_1, ["metadata", "proactive_scope"]) == %{
               "key" => "slack_channel:C0BEVT4QPC7",
               "label" => "#marketing-alerts"
             }

      # 1st Dismiss -> silent, NO scope prompt card appended.
      assert {:ok, _} = dismiss_card!(group_id, owner_id, msg_1["message_id"])
      {:ok, msgs_after_1} = Conversations.list_group_conversation_messages(group_id, home)

      refute Enum.any?(
               msgs_after_1,
               &(get_in(&1, ["metadata", "proactive_scope_prompt"]) == true)
             )

      # 2nd Dismiss in same scope -> appends ONE native zero-wake scope-mute card.
      assert {:ok, _} = dismiss_card!(group_id, owner_id, msg_2["message_id"])
      {:ok, msgs_after_2} = Conversations.list_group_conversation_messages(group_id, home)

      prompt_msgs =
        Enum.filter(msgs_after_2, &(get_in(&1, ["metadata", "proactive_scope_prompt"]) == true))

      assert length(prompt_msgs) == 1
      [prompt_msg] = prompt_msgs
      assert prompt_msg["delivery_filter"] == %{"participant_ids" => []}
      question = ConversationQuestion.question_block(prompt_msg["content"])
      assert Enum.map(question["choices"], & &1["id"]) == ~w(mute brief_only keep)

      # Unverified / non-owner attempt cannot apply the rule OR hijack the canonical answer identity.
      assert {:error, {:conflict, _}} =
               RouterConversationInput.append_user_message(group_id, %{
                 "user_id" => owner_id,
                 "client_request_id" => "question-answer:" <> prompt_msg["message_id"],
                 "reply_to_message_id" => prompt_msg["message_id"],
                 "content" => [
                   %{
                     "type" => "question_answer",
                     "question_message_id" => prompt_msg["message_id"],
                     "choice_ids" => ["mute"]
                   }
                 ]
               })

      assert {:ok, _} =
               RouterConversationInput.append_user_message(group_id, %{
                 "user_id" => owner_id,
                 "reply_to_message_id" => prompt_msg["message_id"],
                 "content" => [
                   %{
                     "type" => "question_answer",
                     "question_message_id" => prompt_msg["message_id"],
                     "choice_ids" => ["mute"]
                   }
                 ]
               })

      {:ok, conv_unverified} = Conversations.get_group_conversation_record(group_id, home)
      assert %{} == MailInteraction.active_scope_rules(conv_unverified, owner_id)

      # Verified owner clicks "mute" -> applies deterministically (no Router mention), persists muted rule, appends 1-line ack.
      assert {:ok, mute_append} =
               RouterConversationInput.append_user_message(
                 group_id,
                 %{
                   "user_id" => owner_id,
                   "reply_to_message_id" => prompt_msg["message_id"],
                   "content" => [
                     %{
                       "type" => "question_answer",
                       "question_message_id" => prompt_msg["message_id"],
                       "choice_ids" => ["mute"]
                     }
                   ]
                 },
                 comma_owner_interaction: true
               )

      assert mute_append["inserted"] == true

      # First-answer-wins conflict: a later different choice on the SAME prompt card cannot overwrite "muted".
      assert {:error, {:conflict, _}} =
               RouterConversationInput.append_user_message(
                 group_id,
                 %{
                   "user_id" => owner_id,
                   "reply_to_message_id" => prompt_msg["message_id"],
                   "content" => [
                     %{
                       "type" => "question_answer",
                       "question_message_id" => prompt_msg["message_id"],
                       "choice_ids" => ["brief_only"]
                     }
                   ]
                 },
                 comma_owner_interaction: true
               )

      {:ok, conv_muted} = Conversations.get_group_conversation_record(group_id, home)
      active_rules = MailInteraction.active_scope_rules(conv_muted, owner_id)

      assert active_rules == %{
               "slack_channel:C0BEVT4QPC7" => %{
                 "mode" => "muted",
                 "label" => "#marketing-alerts",
                 "updated_at" => active_rules["slack_channel:C0BEVT4QPC7"]["updated_at"]
               }
             }

      {:ok, msgs_after_mute} = Conversations.list_group_conversation_messages(group_id, home)

      ack_msg =
        Enum.find(msgs_after_mute, &(get_in(&1, ["metadata", "proactive_scope_ack"]) == true))

      assert is_map(ack_msg)
      assert ack_msg["delivery_filter"] == %{"participant_ids" => []}
      ack_text = Enum.find(ack_msg["content"], &(&1["type"] == "text"))["text"]
      assert ack_text =~ "#marketing-alerts"

      # Pipeline suppresses future arrivals from C0BEVT4QPC7 (even without channelName!) with ZERO Decide/LLM calls.
      parent = SystemsRuntime.Proc.self()

      new_marketing = %{
        "id" => "m3",
        "toolkit" => "slack",
        "app" => "Slack",
        "url" => "https://acme.slack.com/archives/C0BEVT4QPC7/p1795000009000100",
        "title" => "Another marketing blast",
        "excerpt" => "Check out Q4 newsletter",
        "relationship" => "in_watched_channel",
        "facts" => %{},
        "arrivedAt" => DateTime.to_iso8601(now_dt)
      }

      otp_in_same_channel = %{
        "id" => "m_otp",
        "toolkit" => "slack",
        "app" => "Slack",
        "pool" => "code",
        "url" => "https://acme.slack.com/archives/C0BEVT4QPC7/p1795000010000100",
        "title" => "Login code",
        "excerpt" => "Your verification code is 482910",
        "relationship" => "mentioned_you",
        "facts" => %{"channelName" => "marketing-alerts"},
        "arrivedAt" => DateTime.to_iso8601(now_dt)
      }

      pipeline_ctx = %{
        history: [],
        timezone: "UTC",
        statements: [],
        known: [],
        notebook: nil,
        identity: nil,
        worker_anchors: MapSet.new(),
        recent_consents: [],
        scope_rules: active_rules
      }

      ports = %{
        clock: %{now_ms: now_ms, at: now_dt},
        decide: :skip,
        llm: fn round_input, _opts ->
          cand = hd(round_input["candidates"])
          SystemsRuntime.Proc.send(parent, {:llm_screened, cand["id"]})

          {:ok,
           %{
             "id" => cand["id"],
             "continues" => nil,
             "repeats" => false,
             "code" => true,
             "role" => "act",
             "link" => "named",
             "cost" => "Sign-in code expires soon",
             "due" => nil,
             "reversible" => true,
             "decision" => "interrupt",
             "quietReason" => nil,
             "reason" => "Fresh login code",
             "message" => "登录验证码 482910。"
           }}
        end
      }

      res = Pipeline.run([new_marketing, otp_in_same_channel], pipeline_ctx, ports)

      assert [
               {^new_marketing, {:ok, {:settle_local, "briefing", muted_assess}}},
               {^otp_in_same_channel, {:ok, {:handoff, _, _}}}
             ] =
               res.screened

      assert muted_assess["quietReason"] == "scope_muted"
      assert muted_assess["scope_muted"] == true

      refute SalixStore.ProactiveKernel.routine_candidate?(%{
               "outcome" => "quiet",
               "role" => "reference",
               "assessment" => muted_assess
             })

      refute_received {:llm_screened, "m3"}
      assert_received {:llm_screened, "m_otp"}

      # proactive.state surfaces active scope_rules, and owner proactive.act scope_rule can downgrade to brief_only or clear.
      {:ok, state_res} = Proactive.state(%{}, ctx)
      assert state_res["scope_rules"]["slack_channel:C0BEVT4QPC7"]["mode"] == "muted"

      {:ok, brief_res} =
        Proactive.act(
          %{
            "action" => "scope_rule",
            "key" => "slack_channel:C0BEVT4QPC7",
            "scope_mode" => "brief_only",
            "title" => "#marketing-alerts",
            "request_id" => "req-brief-1"
          },
          ctx
        )

      assert brief_res["mode"] == "brief_only"

      brief_ctx = Map.put(pipeline_ctx, :scope_rules, brief_res["scope_rules"])
      brief_run = Pipeline.run([new_marketing], brief_ctx, ports)

      assert [{^new_marketing, {:ok, {:settle_local, "briefing", brief_assess}}}] =
               brief_run.screened

      assert brief_assess["quietReason"] == "scope_brief_only"
      assert brief_assess["scope_brief_only"] == true

      # P1 #1 regression: scope_brief_only stays eligible for Routine / daily brief candidates,
      # while muted and terminal dismissed/resolved outcomes stay excluded.
      assert SalixStore.ProactiveKernel.routine_candidate?(%{
               "outcome" => "quiet",
               "role" => "reference",
               "assessment" => brief_assess
             })

      refute SalixStore.ProactiveKernel.routine_candidate?(%{
               "outcome" => "dismissed",
               "role" => "reference",
               "assessment" => brief_assess
             })

      refute SalixStore.ProactiveKernel.routine_candidate?(%{
               "outcome" => "resolved",
               "role" => "reference",
               "assessment" => brief_assess
             })

      # Background proactive handoff alone cannot call scope_rule (anti-injection guard).
      handoff_origin = %{
        "provider" => "internal",
        "source_actor_type" => "system",
        "principal_ref" => %{"subject_id" => owner_id},
        "proactive_handoff" => true
      }

      handoff_ctx = %{ctx | acting: {:person, handoff_origin, nil}}

      assert {:error, :proactive_handoff_not_delegation} =
               Proactive.act(
                 %{
                   "action" => "scope_rule",
                   "key" => "slack_channel:C0BEVT4QPC7",
                   "scope_mode" => "clear",
                   "request_id" => "req-handoff-blocked"
                 },
                 handoff_ctx
               )

      # Owner clears the rule -> scope_rules becomes empty.
      {:ok, cleared_res} =
        Proactive.act(
          %{
            "action" => "scope_rule",
            "key" => "slack_channel:C0BEVT4QPC7",
            "scope_mode" => "clear",
            "request_id" => "req-clear-1"
          },
          ctx
        )

      assert cleared_res["scope_rules"] == %{}

      # P1 #3 regression: replaying the already-answered mute prompt card after owner `clear`
      # must be a clean no-op — never restoring `muted` and never appending a second ack.
      assert {:ok, replay_after_clear} =
               RouterConversationInput.append_user_message(
                 group_id,
                 %{
                   "user_id" => owner_id,
                   "reply_to_message_id" => prompt_msg["message_id"],
                   "content" => [
                     %{
                       "type" => "question_answer",
                       "question_message_id" => prompt_msg["message_id"],
                       "choice_ids" => ["mute"]
                     }
                   ]
                 },
                 comma_owner_interaction: true
               )

      assert replay_after_clear["inserted"] == false
      {:ok, conv_after_replay} = Conversations.get_group_conversation_record(group_id, home)
      assert %{} == MailInteraction.active_scope_rules(conv_after_replay, owner_id)

      {:ok, msgs_after_replay} = Conversations.list_group_conversation_messages(group_id, home)

      assert 1 ==
               Enum.count(
                 msgs_after_replay,
                 &(get_in(&1, ["metadata", "proactive_scope_ack"]) == true)
               )
    end

    test "keep choice snoozes silently without ack and suppresses re-prompting on 3rd dismiss" do
      {:ok, owner} =
        Accounts.create_user(%{
          "email" => "scope-keep-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
        })

      workspace = create_ready_workspace!(owner, %{"name" => "Scope Keep Test"})
      {:ok, profile} = Recommendations.ensure_runtime_profile(workspace["id"], owner["id"])
      {:ok, workspace, ctx, home} = HomeMail.context(owner, %{}, workspace["default_group_id"])
      group_id = workspace["default_group_id"]
      owner_id = owner["id"]
      now_dt = SystemsClock.utc_now()

      msg_1 =
        deliver_direct_home!(
          group_id,
          home,
          owner_id,
          ctx,
          profile,
          slack_item(
            "k1",
            "https://acme.slack.com/archives/C0BEVT4QPC8/p1795000001000100",
            "Recap 1",
            now_dt
          ),
          "keep1"
        )

      msg_2 =
        deliver_direct_home!(
          group_id,
          home,
          owner_id,
          ctx,
          profile,
          slack_item(
            "k2",
            "https://acme.slack.com/archives/C0BEVT4QPC8/p1795000002000100",
            "Recap 2",
            now_dt
          ),
          "keep2"
        )

      msg_3 =
        deliver_direct_home!(
          group_id,
          home,
          owner_id,
          ctx,
          profile,
          slack_item(
            "k3",
            "https://acme.slack.com/archives/C0BEVT4QPC8/p1795000003000100",
            "Recap 3",
            now_dt
          ),
          "keep3"
        )

      assert {:ok, _} = dismiss_card!(group_id, owner_id, msg_1["message_id"])
      assert {:ok, _} = dismiss_card!(group_id, owner_id, msg_2["message_id"])

      {:ok, msgs} = Conversations.list_group_conversation_messages(group_id, home)

      [prompt_msg] =
        Enum.filter(msgs, &(get_in(&1, ["metadata", "proactive_scope_prompt"]) == true))

      assert {:ok, _} =
               RouterConversationInput.append_user_message(
                 group_id,
                 %{
                   "user_id" => owner_id,
                   "reply_to_message_id" => prompt_msg["message_id"],
                   "content" => [
                     %{
                       "type" => "question_answer",
                       "question_message_id" => prompt_msg["message_id"],
                       "choice_ids" => ["keep"]
                     }
                   ]
                 },
                 comma_owner_interaction: true
               )

      assert {:ok, _} = dismiss_card!(group_id, owner_id, msg_3["message_id"])
      {:ok, msgs_final} = Conversations.list_group_conversation_messages(group_id, home)
      refute Enum.any?(msgs_final, &(get_in(&1, ["metadata", "proactive_scope_ack"]) == true))

      assert 1 ==
               Enum.count(
                 msgs_final,
                 &(get_in(&1, ["metadata", "proactive_scope_prompt"]) == true)
               )

      {:ok, conv} = Conversations.get_group_conversation_record(group_id, home)
      assert %{} == MailInteraction.active_scope_rules(conv, owner_id)
    end

    test "brief_only click persists brief_only silently with ack, while custom other text wakes Router without writing a rule" do
      {:ok, owner} =
        Accounts.create_user(%{
          "email" => "scope-brief-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
        })

      workspace = create_ready_workspace!(owner, %{"name" => "Scope Brief Test"})
      {:ok, profile} = Recommendations.ensure_runtime_profile(workspace["id"], owner["id"])
      {:ok, workspace, ctx, home} = HomeMail.context(owner, %{}, workspace["default_group_id"])
      group_id = workspace["default_group_id"]
      owner_id = owner["id"]
      now_dt = SystemsClock.utc_now()
      now_ms = DateTime.to_unix(now_dt, :millisecond)

      # 1) brief_only click flow on C0BEVT4QPC9
      b1 =
        deliver_direct_home!(
          group_id,
          home,
          owner_id,
          ctx,
          profile,
          slack_item(
            "b1",
            "https://acme.slack.com/archives/C0BEVT4QPC9/p1795000001000100",
            "Digest 1",
            now_dt
          ),
          "brief1"
        )

      b2 =
        deliver_direct_home!(
          group_id,
          home,
          owner_id,
          ctx,
          profile,
          slack_item(
            "b2",
            "https://acme.slack.com/archives/C0BEVT4QPC9/p1795000002000100",
            "Digest 2",
            now_dt
          ),
          "brief2"
        )

      assert {:ok, _} = dismiss_card!(group_id, owner_id, b1["message_id"])
      assert {:ok, _} = dismiss_card!(group_id, owner_id, b2["message_id"])

      {:ok, msgs} = Conversations.list_group_conversation_messages(group_id, home)

      [brief_prompt] =
        Enum.filter(msgs, &(get_in(&1, ["metadata", "proactive_scope_prompt"]) == true))

      assert {:ok, brief_answer_res} =
               RouterConversationInput.append_user_message(
                 group_id,
                 %{
                   "user_id" => owner_id,
                   "reply_to_message_id" => brief_prompt["message_id"],
                   "content" => [
                     %{
                       "type" => "question_answer",
                       "question_message_id" => brief_prompt["message_id"],
                       "choice_ids" => ["brief_only"]
                     }
                   ]
                 },
                 comma_owner_interaction: true
               )

      {:ok, router_conv} = RouterConversationInput.ensure(group_id)
      router_pid = router_conv["router_participant_id"]
      assert is_binary(router_pid)

      {:ok, msgs_after_brief} = Conversations.list_group_conversation_messages(group_id, home)

      brief_answer_msg =
        Enum.find(msgs_after_brief, &(&1["message_id"] == brief_answer_res["message_id"]))

      assert get_in(brief_answer_msg, ["delivery_filter", "participant_ids"]) == []

      {:ok, conv_brief} = Conversations.get_group_conversation_record(group_id, home)

      assert MailInteraction.active_scope_rules(conv_brief, owner_id)["slack_channel:C0BEVT4QPC9"][
               "mode"
             ] ==
               "brief_only"

      assert Enum.any?(
               msgs_after_brief,
               &(get_in(&1, ["metadata", "proactive_scope_ack"]) == true and
                   get_in(&1, ["metadata", "proactive_scope_mode"]) == "brief_only")
             )

      # 2) Custom "other" answer on a second channel C0BEVT4QPD1 wakes Router and writes no rule.
      o1 =
        deliver_direct_home!(
          group_id,
          home,
          owner_id,
          ctx,
          profile,
          slack_item(
            "o1",
            "https://acme.slack.com/archives/C0BEVT4QPD1/p1795000001000100",
            "Ops 1",
            now_dt
          ),
          "other1"
        )

      o2 =
        deliver_direct_home!(
          group_id,
          home,
          owner_id,
          ctx,
          profile,
          slack_item(
            "o2",
            "https://acme.slack.com/archives/C0BEVT4QPD1/p1795000002000100",
            "Ops 2",
            now_dt
          ),
          "other2"
        )

      assert {:ok, _} = dismiss_card!(group_id, owner_id, o1["message_id"])
      assert {:ok, _} = dismiss_card!(group_id, owner_id, o2["message_id"])

      {:ok, msgs_o} = Conversations.list_group_conversation_messages(group_id, home)

      other_prompt =
        Enum.find(
          msgs_o,
          &(get_in(&1, ["metadata", "proactive_scope_prompt"]) == true and
              get_in(&1, ["metadata", "proactive_scope", "key"]) == "slack_channel:C0BEVT4QPD1")
        )

      assert is_map(other_prompt)

      assert {:ok, other_answer_res} =
               RouterConversationInput.append_user_message(
                 group_id,
                 %{
                   "user_id" => owner_id,
                   "reply_to_message_id" => other_prompt["message_id"],
                   "content" => [
                     %{
                       "type" => "question_answer",
                       "question_message_id" => other_prompt["message_id"],
                       "choice_ids" => [],
                       "other" => "Only mute on weekends"
                     }
                   ]
                 },
                 comma_owner_interaction: true
               )

      {:ok, msgs_after_other} = Conversations.list_group_conversation_messages(group_id, home)

      other_answer_msg =
        Enum.find(msgs_after_other, &(&1["message_id"] == other_answer_res["message_id"]))

      assert get_in(other_answer_msg, ["delivery_filter", "participant_ids"]) == [router_pid]

      {:ok, conv_other} = Conversations.get_group_conversation_record(group_id, home)

      refute Map.has_key?(
               MailInteraction.active_scope_rules(conv_other, owner_id),
               "slack_channel:C0BEVT4QPD1"
             )

      # 3) Grouped matter containing a 1:1 Slack DM (nil scope), an unmuted channel, or an OTP member
      # is NEVER suppressed by matched_scope_rule/3.
      rules = %{
        "slack_channel:C0BEVT4QPC9" => %{"mode" => "muted", "label" => "#marketing-alerts"}
      }

      mixed_dm = %{
        "url" => "https://acme.slack.com/archives/C0BEVT4QPC9/p1795000009000100",
        "members" => [
          %{"url" => "https://acme.slack.com/archives/D0BEVT4QPD9/p1795000009000400"}
        ]
      }

      assert :none == ProactiveCheck.matched_scope_rule(mixed_dm, rules, now_ms)

      mixed_unmuted = %{
        "url" => "https://acme.slack.com/archives/C0BEVT4QPC9/p1795000009000100",
        "members" => [
          %{"url" => "https://acme.slack.com/archives/C0BEVT4QPD1/p1795000009000200"}
        ]
      }

      assert :none == ProactiveCheck.matched_scope_rule(mixed_unmuted, rules, now_ms)

      mixed_otp = %{
        "url" => "https://acme.slack.com/archives/C0BEVT4QPC9/p1795000009000100",
        "members" => [
          %{
            "url" => "https://acme.slack.com/archives/C0BEVT4QPC9/p1795000009000300",
            "pool" => "code"
          }
        ]
      }

      assert :none == ProactiveCheck.matched_scope_rule(mixed_otp, rules, now_ms)
    end

    test "mixed muted + brief_only grouped matter settles each member under its own mode with 0 LLM calls and never promotes muted into Routine" do
      {:ok, owner} =
        Accounts.create_user(%{
          "email" => "scope-mixed-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
        })

      workspace = create_ready_workspace!(owner, %{"name" => "Scope Mixed Test"})
      {:ok, profile} = Recommendations.ensure_runtime_profile(workspace["id"], owner["id"])
      {:ok, workspace, ctx, home} = HomeMail.context(owner, %{}, workspace["default_group_id"])
      group_id = workspace["default_group_id"]
      owner_id = owner["id"]
      now_dt = SystemsClock.utc_now()
      now_ms = DateTime.to_unix(now_dt, :millisecond)

      {:ok, _} =
        Proactive.act(
          %{
            "action" => "scope_rule",
            "key" => "slack_channel:C0BEVT4QPM1",
            "scope_mode" => "muted",
            "title" => "#muted-ch",
            "request_id" => "mix-mute-1"
          },
          ctx
        )

      {:ok, _} =
        Proactive.act(
          %{
            "action" => "scope_rule",
            "key" => "slack_channel:C0BEVT4QPB1",
            "scope_mode" => "brief_only",
            "title" => "#brief-ch",
            "request_id" => "mix-brief-1"
          },
          ctx
        )

      {:ok, conv} = Conversations.get_group_conversation_record(group_id, home)
      active_rules = MailInteraction.active_scope_rules(conv, owner_id, now_ms)

      url_a = "https://acme.slack.com/archives/C0BEVT4QPM1/p1795000011000100"
      url_b = "https://acme.slack.com/archives/C0BEVT4QPB1/p1795000012000100"

      rec_a =
        Comma.Repo.insert!(%Comma.Data.MemberSourceItem{
          profile_id: profile.id,
          source_id: "src_slack",
          toolkit: "slack",
          item_key: "k-mix-a",
          url: url_a,
          app: "Slack",
          title: "PR #42 ping in muted channel",
          excerpt: "See https://github.com/AFK-surf/Cue/pull/42",
          relationship: "mentioned_you",
          facts: %{"channelName" => "muted-ch"},
          fingerprint: "v3:mix-a",
          baseline: false,
          first_seen_at: now_dt,
          last_seen_at: now_dt,
          changed_at: now_dt
        })

      rec_b =
        Comma.Repo.insert!(%Comma.Data.MemberSourceItem{
          profile_id: profile.id,
          source_id: "src_slack",
          toolkit: "slack",
          item_key: "k-mix-b",
          url: url_b,
          app: "Slack",
          title: "PR #42 ping in brief channel",
          excerpt: "See https://github.com/AFK-surf/Cue/pull/42",
          relationship: "mentioned_you",
          facts: %{"channelName" => "brief-ch"},
          fingerprint: "v3:mix-b",
          baseline: false,
          first_seen_at: now_dt,
          last_seen_at: now_dt,
          changed_at: now_dt
        })

      member_a = %{
        "id" => rec_a.id,
        "sourceId" => "src_slack",
        "toolkit" => "slack",
        "url" => url_a,
        "title" => rec_a.title,
        "excerpt" => rec_a.excerpt,
        "facts" => rec_a.facts,
        "record" => rec_a
      }

      member_b = %{
        "id" => rec_b.id,
        "sourceId" => "src_slack",
        "toolkit" => "slack",
        "url" => url_b,
        "title" => rec_b.title,
        "excerpt" => rec_b.excerpt,
        "facts" => rec_b.facts,
        "record" => rec_b
      }

      grouped = Map.put(member_a, "members", [member_a, member_b])

      assert {:matched, "mixed", "slack_channel:C0BEVT4QPM1", "#muted-ch"} ==
               ProactiveCheck.matched_scope_rule(grouped, active_rules, now_ms)

      parent = SystemsRuntime.Proc.self()

      pipeline_ctx = %{
        history: [],
        timezone: "UTC",
        statements: [],
        known: [],
        notebook: nil,
        identity: nil,
        worker_anchors: MapSet.new(),
        recent_consents: [],
        scope_rules: active_rules
      }

      ports = %{
        clock: %{now_ms: now_ms, at: now_dt},
        decide: :skip,
        llm: fn _input, _opts ->
          SystemsRuntime.Proc.send(parent, :unexpected_llm_call)
          {:error, :unexpected}
        end
      }

      res = Pipeline.run([grouped], pipeline_ctx, ports)

      assert [{^grouped, {:ok, {:settle_local, "briefing", mixed_assess}}}] = res.screened
      assert mixed_assess["scope_rule_mixed"] == true
      refute mixed_assess["scope_brief_only"] == true
      refute_received :unexpected_llm_call

      ProactiveCheck.settle_mixed_scope_matter(
        conv,
        profile,
        grouped,
        "briefing",
        mixed_assess,
        now_ms
      )

      reloaded_a = Comma.Repo.get!(Comma.Data.MemberSourceItem, rec_a.id)
      reloaded_b = Comma.Repo.get!(Comma.Data.MemberSourceItem, rec_b.id)

      assert get_in(reloaded_a.attention, ["assessment", "scope_muted"]) == true
      refute get_in(reloaded_a.attention, ["assessment", "scope_brief_only"]) == true
      refute SalixStore.ProactiveKernel.routine_candidate?(reloaded_a.attention)

      assert get_in(reloaded_b.attention, ["assessment", "scope_brief_only"]) == true
      refute get_in(reloaded_b.attention, ["assessment", "scope_muted"]) == true
      assert SalixStore.ProactiveKernel.routine_candidate?(reloaded_b.attention)
    end

    test "recovers an interrupted post-append finalize across channel rename and locale change without duplicating or invalidating the committed prompt card" do
      {:ok, owner} =
        Accounts.create_user(%{
          "email" => "scope-recover-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
        })

      workspace = create_ready_workspace!(owner, %{"name" => "Scope Recovery Test"})
      {:ok, profile} = Recommendations.ensure_runtime_profile(workspace["id"], owner["id"])
      {:ok, workspace, ctx, home} = HomeMail.context(owner, %{}, workspace["default_group_id"])
      group_id = workspace["default_group_id"]
      owner_id = owner["id"]
      now_dt = SystemsClock.utc_now()
      now_ms = DateTime.to_unix(now_dt, :millisecond)

      old_scope = %{"key" => "slack_channel:C0BEVT4QPR1", "label" => "#old-alerts"}
      prompt_id = "sp:interrupted-q1"

      # Simulate crash window: phase-1 reservation + committed prompt card (#old-alerts, zh-CN),
      # WITHOUT phase-2 finalize (so prompt_pending_append is still true and prompted_until_ms is nil).
      pg_scope = SalixIM.ConversationPGStore.new(group_id, home)
      {:ok, _rec, rev} = SalixIM.ConversationPGStore.read(pg_scope)

      {:ok, _, _, _} =
        SalixIM.ConversationPGStore.update(pg_scope, rev, fn latest ->
          {:ok, reserved} =
            MailInteraction.reserve_scope_prompt(
              latest,
              owner_id,
              old_scope,
              prompt_id,
              now_ms,
              latest["updated_at"] || now_ms
            )

          reserved
        end)

      {:ok, router_conv} = RouterConversationInput.ensure(group_id)

      {:ok, committed_card_res} =
        ConversationServer.append_group_conversation_message(group_id, home, %{
          "kind" => "message",
          "actor_type" => "agent",
          "agent_id" => router_conv["router_agent_id"],
          "client_request_id" => "proactive-scope-prompt:" <> prompt_id,
          "delivery_filter" => %{"participant_ids" => []},
          "content" => [
            %{"type" => "text", "text" => "你最近两次划掉了来自 #old-alerts 的提醒，后面这类还要继续实时推吗？"},
            %{
              "type" => "question",
              "prompt" => "后续如何处理来自 #old-alerts 的提醒？",
              "choices" => [
                %{"id" => "mute", "label" => "以后不再提醒这类", "recommended" => true},
                %{"id" => "brief_only", "label" => "降频，只放每日晨报"},
                %{"id" => "keep", "label" => "只是这几条不用", "action" => "close"}
              ],
              "multi_select" => false,
              "allow_other" => true,
              "skip_behavior" => "dismiss",
              "independent" => true
            }
          ],
          "metadata" => %{
            "proactive_scope_prompt" => true,
            "proactive_owner" => owner_id,
            "proactive_scope" => old_scope,
            "proactive_scope_prompt_id" => prompt_id,
            "proactive_locale" => "zh-CN"
          }
        })

      # Now the same channel is renamed to #new-alerts and locale switched to "en"; another
      # reminder in C0BEVT4QPR1 is dismissed. Recovery must recognize the committed prompt card
      # by request_identity, finalize its 30-day cooldown, emit ZERO duplicate card, and keep
      # the original committed card fully clickable!
      renamed_item =
        slack_item(
          "r3",
          "https://acme.slack.com/archives/C0BEVT4QPR1/p1795000003000100",
          "Renamed channel blast",
          now_dt
        )
        |> put_in(["facts", "channelName"], "new-alerts")

      renamed_msg =
        deliver_direct_home!(group_id, home, owner_id, ctx, profile, renamed_item, "rec3")

      assert {:ok, _} = dismiss_card!(group_id, owner_id, renamed_msg["message_id"])

      {:ok, msgs_after} = Conversations.list_group_conversation_messages(group_id, home)

      prompt_msgs =
        Enum.filter(msgs_after, &(get_in(&1, ["metadata", "proactive_scope_prompt"]) == true))

      assert length(prompt_msgs) == 1
      assert hd(prompt_msgs)["message_id"] == committed_card_res["message_id"]

      {:ok, conv_finalized} = Conversations.get_group_conversation_record(group_id, home)

      rule_after_recovery =
        MailInteraction.scope_rules(conv_finalized, owner_id)["slack_channel:C0BEVT4QPR1"]

      assert rule_after_recovery["pending_prompt_id"] == prompt_id
      assert is_nil(rule_after_recovery["prompt_pending_append"])
      assert is_integer(rule_after_recovery["prompted_until_ms"])

      # Clicking "mute" on the original committed card STILL succeeds and applies muted!
      assert {:ok, _} =
               RouterConversationInput.append_user_message(
                 group_id,
                 %{
                   "user_id" => owner_id,
                   "reply_to_message_id" => committed_card_res["message_id"],
                   "content" => [
                     %{
                       "type" => "question_answer",
                       "question_message_id" => committed_card_res["message_id"],
                       "choice_ids" => ["mute"]
                     }
                   ]
                 },
                 comma_owner_interaction: true
               )

      {:ok, conv_muted} = Conversations.get_group_conversation_record(group_id, home)

      assert MailInteraction.active_scope_rules(conv_muted, owner_id)["slack_channel:C0BEVT4QPR1"][
               "mode"
             ] ==
               "muted"
    end
  end

  defp slack_item(id, url, title, now_dt) do
    %{
      "id" => id,
      "sourceId" => "src_slack",
      "toolkit" => "slack",
      "app" => "Slack",
      "url" => url,
      "title" => title,
      "excerpt" => "FYI marketing digest",
      "relationship" => "mentioned_you",
      "decision" => "interrupt",
      "role" => "act",
      "reason" => "Tagged in #marketing-alerts",
      "facts" => %{"channelName" => "marketing-alerts", "sender" => "Bot"},
      "arrivedAt" => DateTime.to_iso8601(now_dt)
    }
  end

  defp deliver_direct_home!(group_id, home, owner_id, ctx, profile, item, req_suffix) do
    {:ok, _history, snap} = ProactiveDirectHome.snapshot_history(group_id, home)

    direct =
      ProactiveDirectHome.build(%{
        home: home,
        item: item,
        message: "来自 #marketing-alerts 的更新。",
        evidence: %{
          "linked" => [],
          "execution" => %{
            "actionable" => true,
            "suggested_actions" => [
              %{
                "kind" => "sandbox_repo",
                "repo" => %{"owner" => "AFK-surf", "name" => "Cue"}
              }
            ]
          }
        },
        profile: profile,
        read_recipe: %{},
        channel: "#marketing-alerts",
        continues: nil,
        snapshot_tail_seq: snap,
        locale: "zh-CN"
      })

    key = MailInteraction.key("src_slack", "routine:" <> req_suffix)

    {:ok, saved} =
      ConversationServer.mail_interaction(group_id, home, owner_id, ctx.agent_id, %{
        "action" => "present",
        "automatic" => true,
        "key" => key,
        "request_id" => "present-" <> req_suffix,
        "account_id" => "src_slack",
        "thread_id" => "routine:" <> req_suffix,
        "message_id" => "obs-" <> req_suffix,
        "subject" => item["title"],
        "source_url" => item["url"],
        "channel" => "#marketing-alerts",
        "direct_home" => direct
      })

    {:ok, msgs} = Conversations.list_group_conversation_messages(group_id, home)
    Enum.find(msgs, &(&1["message_id"] == saved["home_message_id"]))
  end

  defp dismiss_card!(group_id, owner_id, qid) do
    RouterConversationInput.append_user_message(
      group_id,
      %{
        "user_id" => owner_id,
        "reply_to_message_id" => qid,
        "content" => [
          %{
            "type" => "question_answer",
            "question_message_id" => qid,
            "choice_ids" => ["dismiss"]
          }
        ]
      },
      comma_owner_interaction: true
    )
  end
end
