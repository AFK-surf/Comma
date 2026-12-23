defmodule CommaWeb.ProactiveBriefingTest do
  use SystemsClock.Case, async: false
  use SalixAgent.TestSupport.Settle, scope: ["Elixir.CommaWeb", "Elixir.Comma"]

  import Comma.WorkspaceTestSupport
  import Ecto.Query

  alias Comma.{Accounts, MemberSourceItems, Recommendations, Repo}
  alias Comma.Data.MemberSourceItem

  alias CommaWeb.{
    HomeMail,
    ProactiveBriefing,
    ProactiveCheck,
    ProactiveDirectHome,
    RecommendationRenderer,
    RecommendationRuntime
  }

  alias Salix.Control.OAuthBindings
  alias SalixIM.{ConversationQuestion, Conversations}

  defmodule BriefTestLLM do
    def complete_stream(messages, _tools, _on_delta, _opts) do
      if pid = SystemsRuntime.get_env(:comma_web, :brief_test_llm_pid) do
        SystemsRuntime.Proc.send(pid, {:brief_llm_called, messages})
      end

      {:final,
       Jason.encode!(%{
         "message" => "通过真实模型映射生成的备料提醒：Sam 已确认 Staging 全绿，请确认发版。",
         "replyDraft" => %{"body" => "好的，可以发版。"}
       }), %{"model" => "test-brief"}}
    end
  end

  defmodule AllowCredits do
    def before_llm_call(_fact), do: {:ok, %{allowed?: true}}
  end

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

  describe "eligibility and reply-draft grounding" do
    test "skips codes, untrusted/junk mail, meeting prep, promotions rescues, and someday matters" do
      base = %{
        "decision" => "interrupt",
        "role" => "act",
        "toolkit" => "slack",
        "url" => "https://acme.slack.com/archives/C12345678/p1795000000000100",
        "title" => "Deploy check",
        "relationship" => "mentioned_you"
      }

      assert ProactiveBriefing.eligible?(base, "Need sign-off", false)
      refute ProactiveBriefing.eligible?(base, "Need sign-off", true)
      refute ProactiveBriefing.eligible?(base, "   ", false)

      refute ProactiveBriefing.eligible?(
               Map.put(base, "pool", "code"),
               "Code 123456",
               false
             )

      refute ProactiveBriefing.eligible?(
               Map.put(base, "relationship", "in_your_junk_folder"),
               "Junk notice",
               false
             )

      refute ProactiveBriefing.eligible?(
               Map.put(base, "meeting_prep", true),
               "Upcoming sync",
               false
             )

      refute ProactiveBriefing.eligible?(
               Map.put(base, "relationship", "mentions_your_work"),
               "Newsletter mention",
               false
             )

      refute ProactiveBriefing.eligible?(
               Map.put(base, "role", "someday"),
               "Someday note",
               false
             )
    end

    test "grounds Slack reply drafts from canonical permalink and rejects raw IDs or placeholders" do
      slack_item = %{
        "sourceId" => "src_slack",
        "toolkit" => "slack",
        "decision" => "interrupt",
        "role" => "act",
        "url" =>
          "https://acme.slack.com/archives/C0BEVT4QPC7/p1795000009000300?cid=C0BEVT4QPC7&thread_ts=1795000000.000100",
        "title" => "Release cut",
        "facts" => %{"channelName" => "#release-ops", "userNames" => %{"U01234567" => "Lena"}}
      }

      assert %{
               "kind" => "reply_slack",
               "account_id" => "src_slack",
               "channel_id" => "C0BEVT4QPC7",
               "thread_ts" => "1795000000.000100",
               "channel_name" => "release-ops",
               "body" => "好的，我下午三点前看完 PR #418 给结论。"
             } =
               ProactiveBriefing.ground_reply_draft(slack_item, %{
                 "body" => "好的，我下午三点前看完 PR #418 给结论。"
               })

      assert nil ==
               ProactiveBriefing.ground_reply_draft(slack_item, %{
                 "body" => "Hi [NAME], please check [TODO]"
               })

      assert nil ==
               ProactiveBriefing.ground_reply_draft(slack_item, %{
                 "body" => "Ask <@U99999999> in #C99999999"
               })

      assert nil ==
               ProactiveBriefing.ground_reply_draft(
                 Map.put(slack_item, "decision", "signal"),
                 %{"body" => "Sounds good"}
               )
    end

    test "grounds Gmail reply drafts with Re: subject and sender email" do
      gmail_item = %{
        "sourceId" => "src_gmail",
        "toolkit" => "gmail",
        "decision" => "interrupt",
        "role" => "act",
        "url" => "https://mail.google.com/mail/u/0/?authuser=peng@acme.com#inbox/msg_42",
        "title" => "Q4 vendor renewal",
        "facts" => %{"from" => "Alex Rivera <alex@vendor.com>", "threadId" => "thr_42"}
      }

      assert %{
               "kind" => "draft_gmail",
               "account_id" => "src_gmail",
               "to" => "alex@vendor.com",
               "subject" => "Re: Q4 vendor renewal",
               "thread_id" => "thr_42",
               "body" => "Hi Alex, approved to proceed on the annual tier."
             } =
               ProactiveBriefing.ground_reply_draft(gmail_item, %{
                 "body" => "Hi Alex, approved to proceed on the annual tier."
               })
    end
  end

  describe "post-decision enrichment, URL verification, fallback, and DirectHome cards" do
    test "enriches decided Slack matter with full thread + GitHub research, strips unverified URLs, and builds grounded reply_slack card + router_context" do
      item = %{
        "sourceId" => "src_slack",
        "toolkit" => "slack",
        "app" => "Slack",
        "decision" => "interrupt",
        "role" => "act",
        "pool" => "ordinary",
        "relationship" => "mentioned_you",
        "title" => "Ship v2.4 hotfix?",
        "excerpt" => "@peng can we ship now?",
        "reason" => "Lena is waiting on release sign-off",
        "url" =>
          "https://acme.slack.com/archives/C0BEVT4QPC7/p1795000010000200?thread_ts=1795000000.000100",
        "facts" => %{"channelName" => "release-ops", "sender" => "Lena"},
        "assessment" => %{"role" => "act", "link" => "named", "reversible" => true}
      }

      verified_pr = "https://github.com/acme/app/pull/418"
      hallucinated_url = "https://evil.example.com/phish"

      gather_fn = fn _item, _ev ->
        %{
          thread: [
            %{
              "ts" => "1795000000.000100",
              "author" => "Lena",
              "text" => "Hotfix ready in #{verified_pr}"
            },
            %{
              "ts" => "1795000005.000150",
              "author" => "Sam",
              "text" => "Staging smoke passed, zero regressions."
            },
            %{"ts" => "1795000010.000200", "author" => "Lena", "text" => "@peng can we ship now?"}
          ],
          research: [
            %{
              "source" => "github_issue",
              "query" => "acme/app#418",
              "matches" => [
                %{
                  "title" => "Fix retry storm (#418)",
                  "url" => verified_pr,
                  "snippet" => "CI green, approved by Sam."
                }
              ]
            }
          ],
          thread_urls: [verified_pr]
        }
      end

      brief_fn = fn input, _locale, _now ->
        assert length(input["fullThread"]) == 3
        assert input["replyEligible"] == true

        {:ok,
         %{
           "message" =>
             "Lena 在 #release-ops 问能否现在发 v2.4 热修；PR [418](#{verified_pr}) 已过 CI 且 Sam 确认 Staging 正常（忽略 [伪造链接](#{hallucinated_url})），只等你确认是否放行。",
           "replyDraft" => %{"body" => "可以放行，按 v2.4 热修走吧。"}
         }}
      end

      {enriched_msg, enriched_ev} =
        ProactiveBriefing.enrich(
          %{"id" => "wsp_1"},
          %{group_id: "grp_1"},
          %{user_id: "usr_1", timezone: "Asia/Shanghai", locale: "zh-CN", sources: []},
          item,
          "Lena 问能否现在发 v2.4。",
          %{
            "linked" => [],
            "execution" => %{
              "actionable" => true,
              "suggested_actions" => [%{"kind" => "draft_task", "tool" => "proactive.act"}]
            }
          },
          gather_fn: gather_fn,
          brief_fn: brief_fn,
          locale: "zh-CN"
        )

      assert enriched_msg =~ verified_pr
      refute enriched_msg =~ hallucinated_url
      assert enriched_msg =~ "Sam 确认 Staging 正常"
      assert enriched_ev["reply_draft"]["kind"] == "reply_slack"
      assert enriched_ev["reply_draft"]["channel_id"] == "C0BEVT4QPC7"
      assert enriched_ev["reply_draft"]["thread_ts"] == "1795000000.000100"
      assert is_list(enriched_ev["research"]) and length(enriched_ev["research"]) == 2

      built =
        ProactiveDirectHome.build(%{
          home: "conv_home",
          item: item,
          message: enriched_msg,
          evidence: enriched_ev,
          profile: %{user_id: "usr_1", timezone: "Asia/Shanghai", locale: "zh-CN"},
          read_recipe: %{},
          channel: "release-ops",
          continues: nil,
          snapshot_tail_seq: 10,
          locale: "zh-CN"
        })

      question = ConversationQuestion.question_block(built["content"])
      assert is_map(question)
      labels = Enum.map(question["choices"], & &1["label"])
      assert "发这版回复到 #release-ops" in labels
      assert "先不用" in labels
      reply_choice = Enum.find(question["choices"], &(&1["label"] == "发这版回复到 #release-ops"))
      assert reply_choice["description"] =~ "可以放行"

      # Router context carries bounded research and grounded reply_draft for follow-ups.
      router_ctx = built["router_context"]
      assert is_list(router_ctx["research"]) and router_ctx["research"] != []
      assert byte_size(Jason.encode!(router_ctx["research"])) <= 3_000
      assert router_ctx["reply_draft"]["kind"] == "reply_slack"
      assert router_ctx["reply_draft"]["body"] == "可以放行，按 v2.4 热修走吧。"
    end

    test "falls back cleanly to screening message on billing denial, model timeout, or malformed brief answer" do
      item = %{
        "sourceId" => "src_gmail",
        "toolkit" => "gmail",
        "decision" => "interrupt",
        "role" => "act",
        "url" => "https://mail.google.com/mail/u/0/?authuser=peng@acme.com#inbox/msg_9",
        "title" => "Contract signature",
        "facts" => %{"from" => "legal@partner.com"}
      }

      orig = "对方发来合同待签字。"

      for bad_result <- [
            {:error, :insufficient_credits},
            {:error, :model_timed_out},
            {:ok, %{"selected" => []}},
            {:ok, %{"message" => "   ", "replyDraft" => nil}}
          ] do
        {msg, ev} =
          ProactiveBriefing.enrich(
            %{"id" => "wsp_1"},
            %{group_id: "grp_1"},
            %{user_id: "usr_1", timezone: "Asia/Shanghai", locale: "zh-CN", sources: []},
            item,
            orig,
            %{"linked" => []},
            gather_fn: fn _, _ -> %{thread: [], research: [], thread_urls: []} end,
            brief_fn: fn _, _, _ -> bad_result end,
            locale: "zh-CN"
          )

        assert msg == orig
        refute Map.has_key?(ev, "reply_draft")
      end
    end

    test "builds Gmail draft_gmail button when brief produces a grounded Gmail reply draft" do
      item = %{
        "sourceId" => "src_gmail",
        "toolkit" => "gmail",
        "app" => "Gmail",
        "decision" => "interrupt",
        "role" => "act",
        "pool" => "ordinary",
        "relationship" => "awaiting_your_reply",
        "title" => "Invoice #882 approval",
        "excerpt" => "Please confirm invoice #882",
        "reason" => "Finance waiting for sign-off",
        "url" => "https://mail.google.com/mail/u/0/?authuser=peng@acme.com#inbox/msg_882",
        "facts" => %{"from" => "Finance <fin@acme.com>", "threadId" => "thr_882"},
        "assessment" => %{"role" => "act", "link" => "named", "reversible" => true}
      }

      {msg, ev} =
        ProactiveBriefing.enrich(
          %{"id" => "wsp_1"},
          %{group_id: "grp_1"},
          %{user_id: "usr_1", timezone: "Asia/Shanghai", locale: "zh-CN", sources: []},
          item,
          "财务发来发票 #882 请确认。",
          %{"linked" => []},
          gather_fn: fn _, _ -> %{thread: [], research: [], thread_urls: []} end,
          brief_fn: fn _, _, _ ->
            {:ok,
             %{
               "message" => "财务发来发票 #882（金额与上月一致），只等你确认能否付款。",
               "replyDraft" => %{"body" => "已核对发票 #882 无误，可以安排付款。"}
             }}
          end,
          locale: "zh-CN"
        )

      built =
        ProactiveDirectHome.build(%{
          home: "conv_home",
          item: item,
          message: msg,
          evidence: ev,
          profile: %{user_id: "usr_1", timezone: "Asia/Shanghai", locale: "zh-CN"},
          read_recipe: %{},
          channel: nil,
          continues: nil,
          snapshot_tail_seq: 5,
          locale: "zh-CN"
        })

      question = ConversationQuestion.question_block(built["content"])
      labels = Enum.map(question["choices"], & &1["label"])
      assert "存为 Gmail 回复草稿" in labels
      assert "先不用" in labels
      assert built["router_context"]["reply_draft"]["kind"] == "draft_gmail"
      assert built["router_context"]["reply_draft"]["to"] == "fin@acme.com"
      assert built["router_context"]["reply_draft"]["subject"] == "Re: Invoice #882 approval"
    end

    test "format_thread_messages keeps root and newest replies within the 6 KB budget" do
      messages =
        for i <- 1..50 do
          %{
            "ts" => "#{1_795_000_000 + i}.000100",
            "user" => "U01234567",
            "text" => "msg-#{i} " <> String.duplicate("x", 180)
          }
        end

      formatted =
        ProactiveBriefing.format_thread_messages(messages, %{
          "userNames" => %{"U01234567" => "Lena"}
        })

      assert byte_size(Jason.encode!(formatted)) <= 6_000
      assert hd(formatted)["text"] =~ "msg-1 "
      assert List.last(formatted)["text"] =~ "msg-50 "
      assert hd(formatted)["author"] == "Lena"
    end

    test "brief_reminder_messages builds valid JSON payload with brief_reminder_schema" do
      now = ~U[2026-12-18 02:00:00Z]

      [sys, usr] =
        RecommendationRenderer.brief_reminder_messages(
          %{"matter" => %{"title" => "Check"}, "replyEligible" => true},
          "zh-CN",
          "Asia/Shanghai",
          now
        )

      assert sys.role == "system"
      assert usr.role == "user"
      decoded = Jason.decode!(usr.content)
      assert decoded["contentSchema"] == RecommendationRenderer.brief_reminder_schema()
      assert decoded["outputLanguage"] == "zh-CN"
    end

    test "format_thread_messages preserves chronological order when truncating 50 messages" do
      messages =
        for i <- 1..50 do
          %{
            "ts" => "#{1_795_000_000 + i}.000100",
            "user" => "U01234567",
            "text" => "msg-#{i} " <> String.duplicate("y", 180)
          }
        end

      formatted =
        ProactiveBriefing.format_thread_messages(messages, %{
          "userNames" => %{"U01234567" => "Lena"}
        })

      ts_list = Enum.map(formatted, &elem(Float.parse(&1["ts"]), 0))
      assert ts_list == Enum.sort(ts_list)
      assert hd(formatted)["text"] =~ "msg-1 "
      assert List.last(formatted)["text"] =~ "msg-50 "
    end

    test "rejects non-slack.com URLs in Slack reply grounding" do
      spoofed = %{
        "sourceId" => "src_slack",
        "toolkit" => "slack",
        "decision" => "interrupt",
        "role" => "act",
        "url" => "https://evil.example.com/archives/C0BEVT4QPC7/p1795000000000100",
        "title" => "Spoofed"
      }

      assert nil == ProactiveBriefing.ground_reply_draft(spoofed, %{"body" => "Looks good"})
    end
  end

  describe "ProactiveCheck.route_screened integration" do
    test "enriches direct Home deliveries with briefing + reply_slack card + router_context and skips briefing on Router escalation" do
      prev_direct = SystemsRuntime.get_env(:comma_web, :proactive_direct_home_enabled)

      on_exit(fn ->
        if is_nil(prev_direct),
          do: SystemsRuntime.delete_env(:comma_web, :proactive_direct_home_enabled),
          else: SystemsRuntime.put_env(:comma_web, :proactive_direct_home_enabled, prev_direct)
      end)

      SystemsRuntime.put_env(:comma_web, :proactive_direct_home_enabled, true)

      if SystemsRuntime.Proc.whereis(SalixStore.S3.Fake),
        do: SalixStore.S3.Fake.reset(),
        else: start_supervised!(SalixStore.S3.Fake)

      {:ok, user} =
        Accounts.create_user(%{
          "email" => "briefing-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
        })

      assert :adopted = Accounts.adopt_locale(user["id"], "zh-CN")
      workspace = create_ready_workspace!(user, %{"name" => "Briefing Test"})
      {:ok, profile} = Recommendations.ensure_runtime_profile(workspace["id"], user["id"])
      now_dt = SystemsClock.utc_now()
      now_ms = DateTime.to_unix(now_dt, :millisecond)

      daytime_tz =
        Enum.find(
          ~w(Pacific/Honolulu America/Los_Angeles America/New_York Europe/London Asia/Shanghai Pacific/Auckland),
          "UTC",
          fn tz ->
            case DateTime.shift_zone(now_dt, tz) do
              {:ok, local} -> local.hour in 10..20
              _ -> false
            end
          end
        )

      profile =
        Repo.update!(
          Ecto.Changeset.change(profile,
            timezone: daytime_tz,
            relevance_mode: "member",
            sources: [%{"connectionId" => "src_slack", "toolkit" => "slack", "enabled" => true}]
          )
        )

      {:ok, workspace, ctx, home} = HomeMail.context(user, %{}, workspace["default_group_id"])
      group = workspace["default_group_id"]

      slack_url =
        "https://acme.slack.com/archives/C0BEVT4QPC7/p1795000010000200?thread_ts=1795000000.000100"

      assert {:ok, _} =
               MemberSourceItems.record(
                 profile.id,
                 %{
                   collected: %{
                     "src_slack" => %{"toolkit" => "slack", "app" => "Slack", "items" => []}
                   }
                 },
                 ["src_slack"],
                 now_dt
               )

      assert {:ok, %{new: 1}} =
               MemberSourceItems.record(
                 profile.id,
                 %{
                   collected: %{
                     "src_slack" => %{
                       "toolkit" => "slack",
                       "app" => "Slack",
                       "items" => [
                         %{
                           "item_key" => "brief-slack-1",
                           "toolkit" => "slack",
                           "app" => "Slack",
                           "url" => slack_url,
                           "title" => "Release sign-off",
                           "excerpt" => "@peng can we ship now?",
                           "relationship" => "mentioned_you",
                           "facts" => %{"channelName" => "release-ops", "sender" => "Lena"}
                         }
                       ]
                     }
                   }
                 },
                 ["src_slack"],
                 DateTime.add(now_dt, 5, :second)
               )

      rec =
        Repo.one!(
          from(i in MemberSourceItem, where: i.profile_id == ^profile.id and i.url == ^slack_url)
        )

      item = %{
        "id" => rec.id,
        "record" => rec,
        "sourceId" => "src_slack",
        "sourceVersion" => rec.fingerprint,
        "toolkit" => "slack",
        "app" => "Slack",
        "url" => slack_url,
        "title" => rec.title,
        "excerpt" => rec.excerpt,
        "relationship" => rec.relationship,
        "facts" => rec.facts,
        "arrivedAt" => rec.changed_at,
        "linked" => []
      }

      answer = %{
        "id" => rec.id,
        "repeats" => false,
        "code" => false,
        "role" => "act",
        "link" => "named",
        "cost" => "Release blocked",
        "due" => nil,
        "reversible" => true,
        "decision" => "interrupt",
        "reason" => "Lena waiting for go/no-go",
        "message" => "Lena 问能否现在发版。"
      }

      {:ok, {:handoff, decided, raw_msg}} = ProactiveCheck.decide(answer, item, now_dt)
      {:ok, _, snap} = ProactiveDirectHome.snapshot_history(group, home)
      {:ok, conv} = Conversations.get_group_conversation_record(group, home)

      assert {:ok, :routed} =
               ProactiveCheck.route_screened(
                 workspace,
                 ctx,
                 home,
                 profile,
                 conv,
                 [{decided, {:ok, {:handoff, decided, raw_msg}}}],
                 now_ms + 10_000,
                 3,
                 snapshot_tail_seq: snap,
                 gather_fn: fn _, _ ->
                   %{
                     thread: [
                       %{
                         "ts" => "1795000000.000100",
                         "author" => "Lena",
                         "text" => "Hotfix ready"
                       },
                       %{
                         "ts" => "1795000005.000150",
                         "author" => "Sam",
                         "text" => "Staging green"
                       },
                       %{"ts" => "1795000010.000200", "author" => "Lena", "text" => "@peng ship?"}
                     ],
                     research: [],
                     thread_urls: []
                   }
                 end,
                 brief_fn: fn _input, _locale, _now ->
                   {:ok,
                    %{
                      "message" => "Lena 在 #release-ops 问能否现在发版；Sam 已确认 Staging 全绿，只需你点头放行。",
                      "replyDraft" => %{"body" => "Staging 没问题就直接发吧。"}
                    }}
                 end
               )

      {:ok, msgs} = Conversations.list_group_conversation_messages(group, home)

      direct_msg =
        Enum.find(msgs, &(get_in(&1, ["metadata", "proactive_direct"]) == true))

      assert is_map(direct_msg)
      text_block = Enum.find(direct_msg["content"], &(&1["type"] == "text"))
      assert text_block["text"] =~ "Sam 已确认 Staging 全绿"
      question = ConversationQuestion.question_block(direct_msg["content"])
      assert Enum.any?(question["choices"], &(&1["label"] == "发这版回复到 #release-ops"))

      ctx_msg =
        Enum.find(
          msgs,
          &(get_in(&1, ["metadata", "event_type"]) == "proactive_direct_notified")
        )

      assert is_map(ctx_msg)

      ctx_json =
        Jason.decode!(ctx_msg["agent_input"][:content] || ctx_msg["agent_input"]["content"])

      assert ctx_json["reply_draft"]["kind"] == "reply_slack"
      assert ctx_json["reply_draft"]["body"] == "Staging 没问题就直接发吧。"
      assert Enum.any?(ctx_json["research"], &(&1["source"] == "slack_thread"))

      # When direct Home delivery is disabled (Router escalation path), briefing is skipped.
      SystemsRuntime.put_env(:comma_web, :proactive_direct_home_enabled, false)

      slack_url_2 =
        "https://acme.slack.com/archives/C0BEVT4QPC7/p1795000099000300?thread_ts=1795000090.000100"

      assert {:ok, %{new: 1}} =
               MemberSourceItems.record(
                 profile.id,
                 %{
                   collected: %{
                     "src_slack" => %{
                       "toolkit" => "slack",
                       "app" => "Slack",
                       "items" => [
                         %{
                           "item_key" => "brief-slack-2",
                           "toolkit" => "slack",
                           "app" => "Slack",
                           "url" => slack_url_2,
                           "title" => "Router escalation item",
                           "excerpt" => "@peng router path",
                           "relationship" => "mentioned_you",
                           "facts" => %{"channelName" => "release-ops", "sender" => "Lena"}
                         }
                       ]
                     }
                   }
                 },
                 ["src_slack"],
                 DateTime.add(now_dt, 20, :second)
               )

      rec2 =
        Repo.one!(
          from(i in MemberSourceItem,
            where: i.profile_id == ^profile.id and i.url == ^slack_url_2
          )
        )

      item2 = %{
        "id" => rec2.id,
        "record" => rec2,
        "sourceId" => "src_slack",
        "sourceVersion" => rec2.fingerprint,
        "toolkit" => "slack",
        "app" => "Slack",
        "url" => slack_url_2,
        "title" => rec2.title,
        "excerpt" => rec2.excerpt,
        "relationship" => rec2.relationship,
        "facts" => rec2.facts,
        "arrivedAt" => rec2.changed_at,
        "linked" => []
      }

      {:ok, {:handoff, decided2, raw_msg2}} =
        ProactiveCheck.decide(Map.put(answer, "id", rec2.id), item2, now_dt)

      {:ok, conv2} = Conversations.get_group_conversation_record(group, home)
      parent = SystemsRuntime.Proc.self()

      assert {:ok, :routed} =
               ProactiveCheck.route_screened(
                 workspace,
                 ctx,
                 home,
                 profile,
                 conv2,
                 [{decided2, {:ok, {:handoff, decided2, raw_msg2}}}],
                 now_ms + 30_000,
                 3,
                 snapshot_tail_seq: snap,
                 gather_fn: fn _, _ ->
                   SystemsRuntime.Proc.send(parent, :router_escalation_gather_called)
                   %{thread: [], research: [], thread_urls: []}
                 end,
                 brief_fn: fn _, _, _ ->
                   SystemsRuntime.Proc.send(parent, :router_escalation_brief_called)
                   {:ok, %{"message" => "should not run", "replyDraft" => nil}}
                 end
               )

      refute_received :router_escalation_gather_called
      refute_received :router_escalation_brief_called
    end

    test "accepts production AgentModel map choice without brief_fn and executes through LLM adapter" do
      prev_direct = SystemsRuntime.get_env(:comma_web, :proactive_direct_home_enabled)
      prev_llm = SystemsRuntime.get_env(:salix_agent, :llm)
      prev_meter = SystemsRuntime.get_env(:salix_agent, :llm_metering_mod)

      on_exit(fn ->
        SystemsRuntime.delete_env(:comma_web, :brief_test_llm_pid)

        for {app, key, val} <- [
              {:comma_web, :proactive_direct_home_enabled, prev_direct},
              {:salix_agent, :llm, prev_llm},
              {:salix_agent, :llm_metering_mod, prev_meter}
            ] do
          if is_nil(val),
            do: SystemsRuntime.delete_env(app, key),
            else: SystemsRuntime.put_env(app, key, val)
        end
      end)

      SystemsRuntime.put_env(:comma_web, :proactive_direct_home_enabled, true)
      SystemsRuntime.put_env(:salix_agent, :llm, BriefTestLLM)
      SystemsRuntime.put_env(:salix_agent, :llm_metering_mod, AllowCredits)
      SystemsRuntime.put_env(:comma_web, :brief_test_llm_pid, SystemsRuntime.Proc.self())

      if SystemsRuntime.Proc.whereis(SalixStore.S3.Fake),
        do: SalixStore.S3.Fake.reset(),
        else: start_supervised!(SalixStore.S3.Fake)

      platform = SalixAgent.AccountPool.platform_tenant()

      {:ok, account_profile} =
        SalixAgent.AccountPool.create(platform, %{
          "credential_kind" => "provider_api_key",
          "source" => "custom",
          "api_key" => "sk-local-dev-only-0123456789",
          "base_url" => "http://llm-mock:23123",
          "protocol" => "chat_completions",
          "models" => ["gpt-local-dev"]
        })

      {:ok, prev_platform_models} = SalixAgent.PlatformModels.get()

      on_exit(fn ->
        {:ok, _} = SalixAgent.PlatformModels.put(prev_platform_models)

        SalixAgent.SubscriptionStore.query("DELETE FROM subscription_accounts WHERE id=$1", [
          account_profile["id"]
        ])
      end)

      tier_entry = %{
        "profile_id" => account_profile["id"],
        "model" => "gpt-local-dev",
        "protocol" => "chat_completions"
      }

      {:ok, _} =
        SalixAgent.PlatformModels.put(
          Map.put(
            prev_platform_models,
            "tiers",
            Map.merge(prev_platform_models["tiers"] || %{}, %{
              "router" => tier_entry,
              "worker" => tier_entry
            })
          )
        )

      {:ok, user} =
        Accounts.create_user(%{
          "email" => "brief-model-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
        })

      assert :adopted = Accounts.adopt_locale(user["id"], "zh-CN")
      workspace = create_ready_workspace!(user, %{"name" => "Brief Model Test"})
      {:ok, model} = RecommendationRuntime.model(workspace["router_agent_id"])
      assert is_map(model)

      {:ok, profile} = Recommendations.ensure_runtime_profile(workspace["id"], user["id"])
      now_dt = SystemsClock.utc_now()
      now_ms = DateTime.to_unix(now_dt, :millisecond)

      daytime_tz =
        Enum.find(
          ~w(Pacific/Honolulu America/Los_Angeles America/New_York Europe/London Asia/Shanghai Pacific/Auckland),
          "UTC",
          fn tz ->
            case DateTime.shift_zone(now_dt, tz) do
              {:ok, local} -> local.hour in 10..20
              _ -> false
            end
          end
        )

      profile =
        Repo.update!(
          Ecto.Changeset.change(profile,
            timezone: daytime_tz,
            relevance_mode: "member",
            sources: [%{"connectionId" => "src_slack", "toolkit" => "slack", "enabled" => true}]
          )
        )

      {:ok, workspace, ctx, home} = HomeMail.context(user, %{}, workspace["default_group_id"])
      group = workspace["default_group_id"]

      slack_url =
        "https://acme.slack.com/archives/C0BEVT4QPC7/p1795000400000100?thread_ts=1795000390.000100"

      assert {:ok, _} =
               MemberSourceItems.record(
                 profile.id,
                 %{
                   collected: %{
                     "src_slack" => %{"toolkit" => "slack", "app" => "Slack", "items" => []}
                   }
                 },
                 ["src_slack"],
                 now_dt
               )

      assert {:ok, %{new: 1}} =
               MemberSourceItems.record(
                 profile.id,
                 %{
                   collected: %{
                     "src_slack" => %{
                       "toolkit" => "slack",
                       "app" => "Slack",
                       "items" => [
                         %{
                           "item_key" => "brief-model-1",
                           "toolkit" => "slack",
                           "app" => "Slack",
                           "url" => slack_url,
                           "title" => "Model map check",
                           "excerpt" => "@peng ready to ship?",
                           "relationship" => "mentioned_you",
                           "facts" => %{"channelName" => "release-ops", "sender" => "Lena"}
                         }
                       ]
                     }
                   }
                 },
                 ["src_slack"],
                 DateTime.add(now_dt, 5, :second)
               )

      rec =
        Repo.one!(
          from(i in MemberSourceItem, where: i.profile_id == ^profile.id and i.url == ^slack_url)
        )

      item = %{
        "id" => rec.id,
        "record" => rec,
        "sourceId" => "src_slack",
        "sourceVersion" => rec.fingerprint,
        "toolkit" => "slack",
        "app" => "Slack",
        "url" => slack_url,
        "title" => rec.title,
        "excerpt" => rec.excerpt,
        "relationship" => rec.relationship,
        "facts" => rec.facts,
        "arrivedAt" => rec.changed_at,
        "linked" => []
      }

      answer = %{
        "id" => rec.id,
        "repeats" => false,
        "code" => false,
        "role" => "act",
        "link" => "named",
        "cost" => "Release waiting",
        "due" => nil,
        "reversible" => true,
        "decision" => "interrupt",
        "reason" => "Lena waiting",
        "message" => "原筛查短句。"
      }

      {:ok, {:handoff, decided, raw_msg}} = ProactiveCheck.decide(answer, item, now_dt)
      {:ok, _, snap} = ProactiveDirectHome.snapshot_history(group, home)
      {:ok, conv} = Conversations.get_group_conversation_record(group, home)

      assert {:ok, :routed} =
               ProactiveCheck.route_screened(
                 workspace,
                 ctx,
                 home,
                 profile,
                 conv,
                 [{decided, {:ok, {:handoff, decided, raw_msg}}}],
                 now_ms + 10_000,
                 3,
                 snapshot_tail_seq: snap,
                 model: model,
                 now_at: now_dt,
                 gather_fn: fn _, _ -> %{thread: [], research: [], thread_urls: []} end
               )

      assert_received {:brief_llm_called, [_, usr]}
      decoded = Jason.decode!(usr.content)
      assert decoded["contentSchema"] == RecommendationRenderer.brief_reminder_schema()

      {:ok, msgs} = Conversations.list_group_conversation_messages(group, home)
      direct_msg = Enum.find(msgs, &(get_in(&1, ["metadata", "proactive_direct"]) == true))
      text_block = Enum.find(direct_msg["content"], &(&1["type"] == "text"))
      assert text_block["text"] =~ "通过真实模型映射生成的备料提醒"
    end
  end

  describe "hardening regressions: mirror miss, timeout detachment, sanitization, mailbox parsing, and slot reservation" do
    test "live Slack member_get/6 fetches full thread on mirror miss and skips mismatched sourceId" do
      Req.Test.set_req_test_to_shared()
      prev_s3 = SystemsRuntime.get_env(:salix_store, :s3_backend)
      prev_http = SystemsRuntime.get_env(:comma_web, :recommendation_oauth_http_options)

      on_exit(fn ->
        CommaWeb.SlackLocalMirror.clear_cache()

        for {app, key, val} <- [
              {:salix_store, :s3_backend, prev_s3},
              {:comma_web, :recommendation_oauth_http_options, prev_http}
            ] do
          if is_nil(val),
            do: SystemsRuntime.delete_env(app, key),
            else: SystemsRuntime.put_env(app, key, val)
        end
      end)

      SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)

      SystemsRuntime.put_env(:comma_web, :recommendation_oauth_http_options,
        plug: {Req.Test, __MODULE__}
      )

      if SystemsRuntime.Proc.whereis(SalixStore.S3.Fake),
        do: SalixStore.S3.Fake.reset(),
        else: start_supervised!(SalixStore.S3.Fake)

      CommaWeb.SlackLocalMirror.clear_cache()

      workspace = %{
        "id" => "wsp_live_slack",
        "owner_user_id" => "usr_live",
        "salix_tenant_id" => "ten_live",
        "default_group_id" => "grp_live"
      }

      :ok =
        SalixStore.OAuth.put("conn_slack_live", %{
          "connection_id" => "conn_slack_live",
          "tenant" => "ten_live",
          "provider" => "slack",
          "status" => "active",
          "access_token" => "xoxp-live-test",
          "scopes" => ["channels:history", "groups:history"],
          "comma_member" => %{"user_id" => "usr_live", "workspace_id" => "wsp_live_slack"},
          "metadata" => %{"metadata" => %{"authed_user_id" => "UOWNER", "team_id" => "T1"}}
        })

      {:ok, binding, nil} =
        OAuthBindings.put("ten_live", "grp_live", "slack", "slack", "conn_slack_live")

      slack_source = %{
        "kind" => "managed_oauth",
        "appId" => "slack",
        "toolkit" => "slack",
        "connectionId" => binding["binding_id"],
        "enabled" => true
      }

      parent = SystemsRuntime.Proc.self()

      Req.Test.stub(__MODULE__, fn conn ->
        case conn.request_path do
          "/api/auth.test" ->
            Req.Test.json(conn, %{"ok" => true, "user_id" => "UOWNER", "team_id" => "T1"})

          "/api/conversations.replies" ->
            SystemsRuntime.Proc.send(parent, {:replies_called, conn.query_params})

            Req.Test.json(conn, %{
              "ok" => true,
              "messages" => [
                %{"ts" => "1795000000.000100", "user" => "U1", "text" => "Root deploy note"},
                %{"ts" => "1795000010.000200", "user" => "U2", "text" => "All checks passed"}
              ]
            })

          _ ->
            Req.Test.json(conn, %{"ok" => true, "messages" => %{"matches" => []}})
        end
      end)

      item = %{
        "sourceId" => binding["binding_id"],
        "toolkit" => "slack",
        "decision" => "interrupt",
        "role" => "act",
        "title" => "Deploy",
        "url" =>
          "https://acme.slack.com/archives/C0BEVT4QPC7/p1795000010000200?thread_ts=1795000000.000100",
        "facts" => %{"userNames" => %{"U1" => "Lena", "U2" => "Sam"}}
      }

      profile = %{
        id: "00000000-0000-4000-8000-000000000001",
        user_id: "usr_live",
        timezone: "UTC",
        locale: "en",
        sources: [slack_source]
      }

      {msg, _ev} =
        ProactiveBriefing.enrich(
          workspace,
          %{group_id: "grp_live"},
          profile,
          item,
          "Original",
          %{"linked" => []},
          brief_fn: fn input, _loc, _now ->
            assert length(input["fullThread"]) == 2
            assert Enum.at(input["fullThread"], 0)["author"] == "Lena"
            assert Enum.at(input["fullThread"], 1)["text"] == "All checks passed"
            {:ok, %{"message" => "Enriched from live replies", "replyDraft" => nil}}
          end,
          locale: "en"
        )

      assert msg == "Enriched from live replies"

      assert_received {:replies_called,
                       %{"channel" => "C0BEVT4QPC7", "ts" => "1795000000.000100"}}

      # Mismatched sourceId skips Slack thread read cleanly.
      {msg2, _ev2} =
        ProactiveBriefing.enrich(
          workspace,
          %{group_id: "grp_live"},
          profile,
          Map.put(item, "sourceId", "src_slack_other"),
          "Original",
          %{"linked" => []},
          brief_fn: fn input, _loc, _now ->
            assert input["fullThread"] == []
            {:ok, %{"message" => "No mismatched read", "replyDraft" => nil}}
          end,
          locale: "en"
        )

      assert msg2 == "No mismatched read"
      refute_received {:replies_called, _}

      # Live Slack 503 failure must fail closed: skip synthesis and attach no reply draft.
      Req.Test.stub(__MODULE__, fn conn ->
        case conn.request_path do
          "/api/auth.test" ->
            Req.Test.json(conn, %{"ok" => true, "user_id" => "UOWNER", "team_id" => "T1"})

          "/api/conversations.replies" ->
            Plug.Conn.send_resp(conn, 503, "service unavailable")

          _ ->
            Req.Test.json(conn, %{"ok" => true, "messages" => %{"matches" => []}})
        end
      end)

      {msg_503, ev_503} =
        ProactiveBriefing.enrich(
          workspace,
          %{group_id: "grp_live"},
          profile,
          item,
          "Original on 503",
          %{"linked" => []},
          brief_fn: fn _, _, _ ->
            SystemsRuntime.Proc.send(parent, :brief_called_on_503)
            {:ok, %{"message" => "Must not synthesize", "replyDraft" => %{"body" => "Nope"}}}
          end,
          locale: "en"
        )

      assert msg_503 == "Original on 503"
      refute Map.has_key?(ev_503, "reply_draft")
      refute_received :brief_called_on_503
    end

    test "gather timeout detaches without killing slow work and skips brief synthesis" do
      parent = SystemsRuntime.Proc.self()

      item = %{
        "sourceId" => "src_slack",
        "toolkit" => "slack",
        "decision" => "interrupt",
        "role" => "act",
        "title" => "Slow gather",
        "url" => "https://acme.slack.com/archives/C0BEVT4QPC7/p1795000000000100"
      }

      {msg, ev} =
        ProactiveBriefing.enrich(
          %{"id" => "wsp_1"},
          %{group_id: "grp_1"},
          %{user_id: "usr_1", timezone: "UTC", locale: "en", sources: []},
          item,
          "Original screening message",
          %{"linked" => []},
          gather_timeout_ms: 20,
          gather_fn: fn _, _ ->
            SystemsRuntime.Proc.send(parent, {:gather_started, SystemsRuntime.Proc.self()})

            receive do
              :release ->
                SystemsRuntime.Proc.send(parent, :gather_completed)
                %{thread: [], research: [], thread_urls: []}
            end
          end,
          brief_fn: fn _, _, _ ->
            SystemsRuntime.Proc.send(parent, :brief_called_on_timeout)
            {:ok, %{"message" => "Must not synthesize", "replyDraft" => %{"body" => "Nope"}}}
          end,
          locale: "en"
        )

      assert msg == "Original screening message"
      refute Map.has_key?(ev, "reply_draft")
      refute_received :brief_called_on_timeout

      settle_receive({:gather_started, child})
      SystemsRuntime.Proc.send(child, :release)
      settle_receive(:gather_completed)
    end

    test "blank message discards replyDraft, marker-spliced URLs are stripped, and Slack drafts enforce verbatim <=180 char preview" do
      slack_item = %{
        "sourceId" => "src_slack",
        "toolkit" => "slack",
        "app" => "Slack",
        "decision" => "interrupt",
        "role" => "act",
        "title" => "Check PR",
        "url" =>
          "https://acme.slack.com/archives/C0BEVT4QPC7/p1795000009000300?thread_ts=1795000000.000100",
        "facts" => %{"channelName" => "release-ops"}
      }

      # Blank message must discard replyDraft completely.
      {msg_blank, ev_blank} =
        ProactiveBriefing.enrich(
          %{"id" => "wsp_1"},
          %{group_id: "grp_1"},
          %{user_id: "usr_1", timezone: "UTC", locale: "zh-CN", sources: []},
          slack_item,
          "原始提醒",
          %{"linked" => []},
          gather_fn: fn _, _ -> %{thread: [], research: [], thread_urls: []} end,
          brief_fn: fn _, _, _ ->
            {:ok,
             %{
               "message" => "   ",
               "replyDraft" => %{"body" => "好的没问题"}
             }}
          end,
          locale: "zh-CN"
        )

      assert msg_blank == "原始提醒"
      refute Map.has_key?(ev_blank, "reply_draft")

      # Marker stripping happens BEFORE URL verification, blocking `https{comma:x}://evil.invalid`.
      {msg_splice, ev_splice} =
        ProactiveBriefing.enrich(
          %{"id" => "wsp_1"},
          %{group_id: "grp_1"},
          %{user_id: "usr_1", timezone: "UTC", locale: "zh-CN", sources: []},
          slack_item,
          "原始提醒",
          %{"linked" => []},
          gather_fn: fn _, _ -> %{thread: [], research: [], thread_urls: []} end,
          brief_fn: fn _, _, _ ->
            {:ok,
             %{
               "message" => "请确认发版，详见 https{comma:x}://unverified.invalid/p 且忽略 <@U99999999>。",
               "replyDraft" => %{"body" => "请看 https://unverified.invalid/x"}
             }}
          end,
          locale: "zh-CN"
        )

      refute msg_splice =~ "unverified.invalid"
      refute msg_splice =~ "U99999999"
      refute Map.has_key?(ev_splice, "reply_draft")

      # Adversarial markdown label URL smuggling (both unverified and verified targets),
      # >900-char oversized message, and bare provider IDs (including UA1234567) fail closed.
      verified_url = slack_item["url"]

      for bad_msg <- [
            "[https://unverified.invalid/x](https://other.invalid)",
            "详见 [https://unverified.invalid/x](#{verified_url})",
            String.duplicate("字", 901),
            "请联系 UA1234567 确认发版。"
          ] do
        {msg_bad, ev_bad} =
          ProactiveBriefing.enrich(
            %{"id" => "wsp_1"},
            %{group_id: "grp_1"},
            %{user_id: "usr_1", timezone: "UTC", locale: "zh-CN", sources: []},
            slack_item,
            "原始提醒",
            %{"linked" => []},
            gather_fn: fn _, _ -> %{thread: [], research: [], thread_urls: []} end,
            brief_fn: fn _, _, _ ->
              {:ok, %{"message" => bad_msg, "replyDraft" => %{"body" => "好的，可以发版。"}}}
            end,
            locale: "zh-CN"
          )

        assert msg_bad == "原始提醒"
        refute Map.has_key?(ev_bad, "reply_draft")
      end

      # Draft label-smuggled unverified URL or bare UA1234567 is rejected, while verified URL passes.
      assert nil ==
               ProactiveBriefing.ground_reply_draft(slack_item, %{
                 "body" => "看 [https://unverified.invalid/x](#{verified_url})"
               })

      assert nil ==
               ProactiveBriefing.ground_reply_draft(slack_item, %{
                 "body" => "请 UA1234567 确认"
               })

      assert %{"kind" => "reply_slack", "body" => body_with_verified} =
               ProactiveBriefing.ground_reply_draft(slack_item, %{
                 "body" => "已确认，见 #{verified_url}"
               })

      assert body_with_verified == "已确认，见 #{verified_url}"

      # Bare provider IDs and >180 char Slack drafts are rejected; <=180 char draft previews verbatim.
      assert nil ==
               ProactiveBriefing.ground_reply_draft(slack_item, %{
                 "body" => "让 U12345678 来处理"
               })

      assert nil ==
               ProactiveBriefing.ground_reply_draft(slack_item, %{
                 "body" => String.duplicate("好", 181)
               })

      exact_180 = String.duplicate("好", 175) <> "可以发版。"
      assert String.length(exact_180) == 180

      draft_180 = ProactiveBriefing.ground_reply_draft(slack_item, %{"body" => exact_180})
      assert draft_180["body"] == exact_180

      # Preserves one reply slot even when two coding actions already exist.
      existing_exec = %{
        "actionable" => true,
        "suggested_actions" => [
          %{
            "kind" => "sandbox_pr",
            "runs_on" => %{"kind" => "sandbox"},
            "repo" => %{"owner" => "acme", "name" => "app", "pull_request" => 418}
          },
          %{
            "kind" => "new_station_task",
            "runs_on" => %{"kind" => "station", "device_id" => "dev_1"},
            "station" => "MacMini"
          }
        ]
      }

      {_, ev_slots} =
        ProactiveBriefing.enrich(
          %{"id" => "wsp_1"},
          %{group_id: "grp_1"},
          %{user_id: "usr_1", timezone: "UTC", locale: "zh-CN", sources: []},
          slack_item,
          "原始提醒",
          %{"linked" => [], "execution" => existing_exec},
          gather_fn: fn _, _ -> %{thread: [], research: [], thread_urls: []} end,
          brief_fn: fn _, _, _ ->
            {:ok, %{"message" => "PR #418 已就绪，请确认。", "replyDraft" => %{"body" => exact_180}}}
          end,
          locale: "zh-CN"
        )

      built =
        ProactiveDirectHome.build(%{
          home: "conv_home",
          item: slack_item,
          message: "PR #418 已就绪，请确认。",
          evidence: ev_slots,
          profile: %{user_id: "usr_1", timezone: "UTC", locale: "zh-CN"},
          read_recipe: %{},
          channel: "release-ops",
          continues: nil,
          snapshot_tail_seq: 1,
          locale: "zh-CN"
        })

      question = ConversationQuestion.question_block(built["content"])
      labels = Enum.map(question["choices"], & &1["label"])
      assert labels == ["发这版回复到 #release-ops", "在沙箱排查 acme/app #418", "先不用"]

      [first_choice, _second_choice, _dismiss] = question["choices"]
      assert first_choice["label"] == "发这版回复到 #release-ops"
      # Outbound Slack send must never be pre-selected as `recommended`.
      refute first_choice["recommended"] == true
      assert first_choice["description"] == "「#{exact_180}」"
      # Coding coordinates remain available in router_context.execution for explicit follow-ups.
      assert Enum.any?(
               built["router_context"]["execution"]["suggested_actions"],
               &(&1["kind"] == "sandbox_pr")
             )

      # Signals skip post-decision 3-part briefing rewrite so they stay crisp.
      refute ProactiveBriefing.eligible?(
               Map.put(slack_item, "decision", "signal"),
               "PR #871 merged a fix for #farview."
             )

      assert ProactiveBriefing.eligible?(
               Map.put(slack_item, "decision", "interrupt"),
               "Please confirm."
             )

      assert ProactiveBriefing.eligible?(
               Map.put(slack_item, "decision", "ask"),
               "Is this yours?"
             )

      # Same priority for Gmail drafts ahead of secondary coding actions.
      gmail_item = %{
        "sourceId" => "src_gmail",
        "toolkit" => "gmail",
        "app" => "Gmail",
        "decision" => "interrupt",
        "role" => "act",
        "pool" => "ordinary",
        "url" => "https://mail.google.com/mail/u/0/?authuser=peng@acme.com#inbox/msg_418",
        "title" => "Confirm PR #418 rollout",
        "facts" => %{"from" => "Lena <lena@acme.com>", "threadId" => "thr_418"}
      }

      {_, gmail_ev} =
        ProactiveBriefing.enrich(
          %{"id" => "wsp_1"},
          %{group_id: "grp_1"},
          %{user_id: "usr_1", timezone: "UTC", locale: "zh-CN", sources: []},
          gmail_item,
          "Lena 问能否推进 PR #418。",
          %{"linked" => [], "execution" => existing_exec},
          gather_fn: fn _, _ -> %{thread: [], research: [], thread_urls: []} end,
          brief_fn: fn _, _, _ ->
            {:ok,
             %{
               "message" => "PR #418 已就绪，Lena 等你回复确认。",
               "replyDraft" => %{"body" => "确认可以按计划发版。"}
             }}
          end,
          locale: "zh-CN"
        )

      gmail_built =
        ProactiveDirectHome.build(%{
          home: "conv_home",
          item: gmail_item,
          message: "PR #418 已就绪，Lena 等你回复确认。",
          evidence: gmail_ev,
          profile: %{user_id: "usr_1", timezone: "UTC", locale: "zh-CN"},
          read_recipe: %{},
          channel: nil,
          continues: nil,
          snapshot_tail_seq: 1,
          locale: "zh-CN"
        })

      gmail_q = ConversationQuestion.question_block(gmail_built["content"])

      assert Enum.map(gmail_q["choices"], & &1["label"]) == [
               "存为 Gmail 回复草稿",
               "在沙箱排查 acme/app #418",
               "先不用"
             ]

      assert hd(gmail_q["choices"])["recommended"] == true

      assert Enum.any?(
               gmail_built["router_context"]["execution"]["suggested_actions"],
               &(&1["kind"] == "sandbox_pr")
             )
    end

    test "Gmail mailbox parsing ignores spoofed display-name emails and rejects multi/truncated headers" do
      base_gmail = %{
        "sourceId" => "src_gmail",
        "toolkit" => "gmail",
        "decision" => "interrupt",
        "role" => "act",
        "url" => "https://mail.google.com/mail/u/0/?authuser=peng@acme.com#inbox/msg_7",
        "title" => "Vendor quote"
      }

      spoofed_display =
        Map.put(base_gmail, "facts", %{
          "from" => "\"ops@example.org\" <alice@example.com>"
        })

      assert %{"kind" => "draft_gmail", "to" => "alice@example.com"} =
               ProactiveBriefing.ground_reply_draft(spoofed_display, %{"body" => "Approved."})

      # Real RecommendationMemberSelection slices `facts["sender"]` to 160 chars without ellipsis.
      long_uk_email =
        String.duplicate("a", 64) <>
          "@" <>
          String.duplicate("b", 60) <>
          "." <>
          String.duplicate("c", 30) <> ".org.uk"

      silently_sliced_sender = String.slice(long_uk_email, 0, 160)
      assert String.ends_with?(silently_sliced_sender, ".org")
      assert String.length(silently_sliced_sender) == 160

      assert nil ==
               ProactiveBriefing.ground_reply_draft(
                 Map.put(base_gmail, "facts", %{"sender" => silently_sliced_sender}),
                 %{"body" => "Approved."}
               )

      assert %{"kind" => "draft_gmail", "to" => "alice@example.com"} =
               ProactiveBriefing.ground_reply_draft(
                 Map.put(base_gmail, "facts", %{"sender" => "Alice <alice@example.com>"}),
                 %{"body" => "Approved."}
               )

      for bad_from <- [
            "Alice <alice@example.com>, Bob <bob@example.com>",
            "Long Name <alice@example…",
            "Long Name <alice@example...",
            "No Email Here",
            nil
          ] do
        bad_item = Map.put(base_gmail, "facts", %{"from" => bad_from})
        assert nil == ProactiveBriefing.ground_reply_draft(bad_item, %{"body" => "Approved."})
      end
    end

    test "blocks automated no-reply, alerting, notification, and Google Group via senders from Gmail reply eligibility and grounding" do
      base_gmail = %{
        "sourceId" => "src_gmail",
        "toolkit" => "gmail",
        "decision" => "interrupt",
        "role" => "act",
        "url" => "https://mail.google.com/mail/u/0/?authuser=peng@acme.com#inbox/msg_auto",
        "title" => "Account alert"
      }

      for automated_sender <- [
            "Google Play <googleplay-noreply@google.com>",
            "Steam Support <noreply@steampowered.com>",
            "no-reply-gBZVIgbrIj3jhJSPbLcQfQ@mail.anthropic.com",
            "no_reply@example.com",
            "do_not_reply@example.com",
            "Cloud Monitoring <alerting@example.com>",
            "GitHub <notifications@github.com>",
            "PagerDuty <alerts@pagerduty.example>",
            "\"'Google Cloud Alerting' via Developer\" <developer@cue.surf>",
            "\"'Alice' via Developer\" <developer@cue.surf>"
          ] do
        item = Map.put(base_gmail, "facts", %{"sender" => automated_sender})
        refute ProactiveBriefing.reply_eligible?(item)
        assert nil == ProactiveBriefing.ground_reply_draft(item, %{"body" => "Acknowledged."})
      end

      for {human_sender, expected_email} <- [
            {"Alice <alice@example.com>", "alice@example.com"},
            {"Alice <alice+alerts@example.com>", "alice+alerts@example.com"},
            {"Alberton <alberton@example.com>", "alberton@example.com"}
          ] do
        human_item = Map.put(base_gmail, "facts", %{"sender" => human_sender})
        assert ProactiveBriefing.reply_eligible?(human_item)

        assert %{"kind" => "draft_gmail", "to" => ^expected_email} =
                 ProactiveBriefing.ground_reply_draft(human_item, %{"body" => "Sounds good."})
      end
    end

    test "allows grounded Slack reply drafts for agent/bot decision threads and attaches a non-recommended card button" do
      bot_item = %{
        "sourceId" => "src_slack",
        "toolkit" => "slack",
        "decision" => "interrupt",
        "role" => "act",
        "url" => "https://acme.slack.com/archives/C0DEPLOY01/p1795000010000100",
        "title" => "Staging cutover approval",
        "facts" => %{"channelName" => "comma-deploy", "sender" => "gemini-monoid"}
      }

      assert ProactiveBriefing.reply_eligible?(bot_item)

      draft =
        ProactiveBriefing.ground_reply_draft(bot_item, %{
          "body" => "Approved — go ahead with the staging cutover."
        })

      assert %{
               "kind" => "reply_slack",
               "channel_id" => "C0DEPLOY01",
               "thread_ts" => "1795000010.000100",
               "body" => "Approved — go ahead with the staging cutover."
             } = draft

      direct =
        CommaWeb.ProactiveDirectHome.build(%{
          home: "cnv_home_bot",
          item: bot_item,
          message: "gemini-monoid is waiting for your approval on the staging cutover.",
          evidence: %{
            "linked" => [],
            "execution" => %{"actionable" => true, "suggested_actions" => [draft]}
          },
          profile: %{id: "prof_bot"},
          read_recipe: %{},
          channel: "#comma-deploy",
          continues: nil,
          snapshot_tail_seq: 1,
          locale: "en"
        })

      q = Enum.find(direct["content"], &(&1["type"] == "question"))
      assert is_map(q)
      reply_choice = Enum.find(q["choices"], &(&1["id"] == "action_1"))
      assert is_map(reply_choice)
      assert reply_choice["description"] =~ "Approved — go ahead with the staging cutover."
      refute reply_choice["recommended"] == true
    end

    test "passes continues into brief_reminder input matter and includes prior-context recap guidance" do
      continues_meta = %{
        "key" => "slack:C01:thread_1",
        "subject" => "Staging cutover checklist"
      }

      item = %{
        "sourceId" => "src_slack",
        "toolkit" => "slack",
        "app" => "Slack",
        "decision" => "interrupt",
        "role" => "act",
        "pool" => "ordinary",
        "url" => "https://acme.slack.com/archives/C0DEPLOY01/p1795000010000100",
        "title" => "Staging cutover approval",
        "continues" => continues_meta,
        "facts" => %{"channelName" => "comma-deploy", "sender" => "Lena"}
      }

      test_pid = self()

      {_msg, _ev} =
        ProactiveBriefing.enrich(
          %{"id" => "wsp_1"},
          %{group_id: "grp_1"},
          %{user_id: "usr_1", timezone: "Asia/Shanghai", locale: "zh-CN", sources: []},
          item,
          "Lena 问能否现在切换 staging。",
          %{"linked" => []},
          gather_fn: fn _, _ -> %{thread: [], research: [], thread_urls: []} end,
          brief_fn: fn input, _locale, _now ->
            send(test_pid, {:brief_input, input})
            {:ok, %{"message" => "此前讨论的 staging 切换清单已补齐，Lena 问现在能否切流。", "replyDraft" => nil}}
          end,
          locale: "zh-CN"
        )

      assert_received {:brief_input, input}
      assert input["matter"]["continues"] == continues_meta

      # Never falls back to raw assessment.continues when Delivery filtered continues to nil,
      # and triggers briefing purely from a filtered continues map even without thread/research.
      github_continues_item = %{
        "id" => "m_gh_continues",
        "sourceId" => "src_github",
        "toolkit" => "github",
        "app" => "GitHub",
        "url" => "https://github.com/AFK-surf/Cue/pull/8420",
        "title" => "Staging cutover follow-up PR",
        "excerpt" => "Ready for final review",
        "relationship" => "review_requested",
        "decision" => "interrupt",
        "role" => "act",
        "reason" => "Review requested on staging follow-up",
        "facts" => %{"author" => "Lena", "repo" => "AFK-surf/Cue"},
        "assessment" => %{"continues" => continues_meta}
      }

      {enriched_msg, _ev_gh} =
        ProactiveBriefing.enrich(
          %{"id" => "wsp_1"},
          %{group_id: "grp_1"},
          %{user_id: "usr_1", timezone: "Asia/Shanghai", locale: "zh-CN", sources: []},
          github_continues_item,
          "Lena 请你评审 PR #8420。",
          %{"linked" => []},
          continues: continues_meta,
          gather_fn: fn _, _ -> %{thread: [], research: [], thread_urls: []} end,
          brief_fn: fn input, _locale, _now ->
            send(test_pid, {:brief_input_continues_only, input})
            {:ok, %{"message" => "此前讨论的 staging 切换已提 PR #8420，Lena 请你评审。", "replyDraft" => nil}}
          end,
          locale: "zh-CN"
        )

      assert_received {:brief_input_continues_only, input_gh}
      assert input_gh["matter"]["continues"] == continues_meta
      assert enriched_msg =~ "staging 切换"

      # Explicit continues: nil suppresses raw assessment.continues even when briefing runs via reply_ok?/context.
      {_msg2, _ev2} =
        ProactiveBriefing.enrich(
          %{"id" => "wsp_1"},
          %{group_id: "grp_1"},
          %{user_id: "usr_1", timezone: "Asia/Shanghai", locale: "zh-CN", sources: []},
          item
          |> Map.delete("continues")
          |> Map.put("assessment", %{"continues" => continues_meta}),
          "Lena 问能否现在切换 staging。",
          %{"linked" => []},
          continues: nil,
          gather_fn: fn _, _ -> %{thread: [], research: [], thread_urls: []} end,
          brief_fn: fn input, _locale, _now ->
            send(test_pid, {:brief_input_suppressed, input})
            {:ok, %{"message" => "Lena 问能否现在切换 staging。", "replyDraft" => nil}}
          end,
          locale: "zh-CN"
        )

      assert_received {:brief_input_suppressed, input2}
      refute Map.has_key?(input2["matter"], "continues")

      plain_item = Map.delete(item, "continues")

      {_msg3, _ev3} =
        ProactiveBriefing.enrich(
          %{"id" => "wsp_1"},
          %{group_id: "grp_1"},
          %{user_id: "usr_1", timezone: "Asia/Shanghai", locale: "zh-CN", sources: []},
          plain_item,
          "Lena 问能否现在切换 staging。",
          %{"linked" => []},
          gather_fn: fn _, _ -> %{thread: [], research: [], thread_urls: []} end,
          brief_fn: fn input, _locale, _now ->
            send(test_pid, {:brief_input_plain, input})
            {:ok, %{"message" => "Lena 问能否现在切换 staging。", "replyDraft" => nil}}
          end,
          locale: "zh-CN"
        )

      assert_received {:brief_input_plain, input3}
      refute Map.has_key?(input3["matter"], "continues")
    end

    test "route_screened propagates cross-key continues to ProactiveBriefing and filters same-key self-continuation" do
      prev_direct = SystemsRuntime.get_env(:comma_web, :proactive_direct_home_enabled)

      on_exit(fn ->
        if is_nil(prev_direct),
          do: SystemsRuntime.delete_env(:comma_web, :proactive_direct_home_enabled),
          else: SystemsRuntime.put_env(:comma_web, :proactive_direct_home_enabled, prev_direct)
      end)

      SystemsRuntime.put_env(:comma_web, :proactive_direct_home_enabled, true)

      if SystemsRuntime.Proc.whereis(SalixStore.S3.Fake),
        do: SalixStore.S3.Fake.reset(),
        else: start_supervised!(SalixStore.S3.Fake)

      {:ok, user} =
        Accounts.create_user(%{
          "email" => "briefing-cont-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
        })

      assert :adopted = Accounts.adopt_locale(user["id"], "zh-CN")
      workspace = create_ready_workspace!(user, %{"name" => "Briefing Continues E2E"})
      {:ok, profile} = Recommendations.ensure_runtime_profile(workspace["id"], user["id"])
      now_dt = SystemsClock.utc_now()
      now_ms = DateTime.to_unix(now_dt, :millisecond)

      daytime_tz =
        Enum.find(
          ~w(Pacific/Honolulu America/Los_Angeles America/New_York Europe/London Asia/Shanghai Pacific/Auckland),
          "UTC",
          fn tz ->
            case DateTime.shift_zone(now_dt, tz) do
              {:ok, local} -> local.hour in 10..20
              _ -> false
            end
          end
        )

      profile =
        Repo.update!(
          Ecto.Changeset.change(profile,
            timezone: daytime_tz,
            relevance_mode: "member",
            sources: [%{"connectionId" => "src_github", "toolkit" => "github", "enabled" => true}]
          )
        )

      {:ok, workspace, ctx, home} = HomeMail.context(user, %{}, workspace["default_group_id"])
      group = workspace["default_group_id"]

      assert {:ok, _} =
               MemberSourceItems.record(
                 profile.id,
                 %{
                   collected: %{
                     "src_github" => %{"toolkit" => "github", "app" => "GitHub", "items" => []}
                   }
                 },
                 ["src_github"],
                 now_dt
               )

      record_gh_item = fn url, title, excerpt ->
        assert {:ok, %{new: 1}} =
                 MemberSourceItems.record(
                   profile.id,
                   %{
                     collected: %{
                       "src_github" => %{
                         "toolkit" => "github",
                         "app" => "GitHub",
                         "items" => [
                           %{
                             "item_key" => "github:" <> url,
                             "toolkit" => "github",
                             "app" => "GitHub",
                             "url" => url,
                             "title" => title,
                             "excerpt" => excerpt,
                             "relationship" => "review_requested",
                             "facts" => %{"author" => "Lena", "repo" => "AFK-surf/Cue"}
                           }
                         ]
                       }
                     }
                   },
                   ["src_github"],
                   DateTime.add(now_dt, 5, :second)
                 )

        Repo.one!(
          from(i in MemberSourceItem,
            where: i.profile_id == ^profile.id and i.source_id == "src_github" and i.url == ^url
          )
        )
      end

      # 1. Seed an earlier active Home matter so cross-key continues stays on the direct_home path.
      earlier_url = "https://github.com/AFK-surf/Cue/pull/8501"
      earlier_rec = record_gh_item.(earlier_url, "Staging cutover checklist", "Initial checklist")

      earlier_item = %{
        "id" => "m_earlier",
        "record" => earlier_rec,
        "sourceId" => "src_github",
        "toolkit" => "github",
        "app" => "GitHub",
        "url" => earlier_url,
        "title" => earlier_rec.title,
        "excerpt" => earlier_rec.excerpt,
        "relationship" => "review_requested",
        "decision" => "interrupt",
        "urgency" => "high",
        "role" => "act",
        "reason" => "Initial checklist needs review",
        "facts" => %{"author" => "Lena", "repo" => "AFK-surf/Cue"},
        "linked" => [],
        "assessment" => %{"role" => "act", "link" => "review_requested", "reversible" => true}
      }

      {:ok, _h0, snap0} = ProactiveDirectHome.snapshot_history(group, home)
      {:ok, conv0} = Conversations.get_group_conversation_record(group, home)

      assert {:ok, :routed} =
               ProactiveCheck.route_screened(
                 workspace,
                 ctx,
                 home,
                 profile,
                 conv0,
                 [{earlier_item, {:ok, {:handoff, earlier_item, "Lena 请你先看 staging 切流清单。"}}}],
                 now_ms,
                 3,
                 snapshot_tail_seq: snap0
               )

      {:ok, conv1} = Conversations.get_group_conversation_record(group, home)
      earlier_entries = SalixIM.MailInteraction.entries(conv1)
      [{earlier_key, _entry}] = Map.to_list(earlier_entries)

      continues_meta = %{
        "key" => earlier_key,
        "subject" => "Staging cutover checklist",
        "state" => "active"
      }

      test_pid = SystemsRuntime.Proc.self()

      # 2. Cross-key continues (no thread, no research, no relatedContext) -> triggers brief_fn with filtered continues.
      followup_url = "https://github.com/AFK-surf/Cue/pull/8502"
      followup_rec = record_gh_item.(followup_url, "Staging cutover execution", "Ready to switch")

      followup_item = %{
        "id" => "m_followup",
        "record" => followup_rec,
        "sourceId" => "src_github",
        "toolkit" => "github",
        "app" => "GitHub",
        "url" => followup_url,
        "title" => followup_rec.title,
        "excerpt" => followup_rec.excerpt,
        "relationship" => "review_requested",
        "decision" => "interrupt",
        "urgency" => "high",
        "role" => "act",
        "reason" => "Follow-up PR ready for review",
        "facts" => %{"author" => "Lena", "repo" => "AFK-surf/Cue"},
        "linked" => [],
        "assessment" => %{
          "role" => "act",
          "link" => "review_requested",
          "reversible" => true,
          "continues" => continues_meta
        }
      }

      {:ok, _h1, snap1} = ProactiveDirectHome.snapshot_history(group, home)

      assert {:ok, :routed} =
               ProactiveCheck.route_screened(
                 workspace,
                 ctx,
                 home,
                 profile,
                 conv1,
                 [{followup_item, {:ok, {:handoff, followup_item, "Lena 提交了 PR #8502 请你评审。"}}}],
                 now_ms + 1_000,
                 3,
                 snapshot_tail_seq: snap1,
                 gather_fn: fn _, _ -> %{thread: [], research: [], thread_urls: []} end,
                 brief_fn: fn input, _locale, _now ->
                   send(test_pid, {:e2e_cross_key_brief, input})

                   {:ok,
                    %{
                      "message" =>
                        "此前讨论的 staging 切流清单已进入执行阶段，Lena 提交了 [PR #8502](#{followup_url}) 请你评审。",
                      "replyDraft" => nil
                    }}
                 end
               )

      assert_received {:e2e_cross_key_brief, cross_input}
      assert cross_input["matter"]["continues"] == continues_meta

      {:ok, msgs_after_cross} = Conversations.list_group_conversation_messages(group, home)

      assert Enum.any?(
               msgs_after_cross,
               &(&1["kind"] == "message" and &1["actor_type"] == "agent" and
                   String.contains?(Jason.encode!(&1["content"]), "staging 切流清单已进入执行阶段"))
             )

      # 3. Same-key self-continuation -> Delivery filters continues to nil, so brief_fn never sees raw assessment.continues.
      self_url = "https://github.com/AFK-surf/Cue/pull/8503"
      self_rec = record_gh_item.(self_url, "Self-continuation PR", "Updated")

      self_base = %{
        "id" => "m_self_cont",
        "record" => self_rec,
        "sourceId" => "src_github",
        "toolkit" => "github",
        "app" => "GitHub",
        "url" => self_url,
        "title" => self_rec.title,
        "excerpt" => self_rec.excerpt,
        "relationship" => "review_requested",
        "decision" => "interrupt",
        "urgency" => "high",
        "role" => "act",
        "reason" => "Updated PR",
        "facts" => %{"author" => "Lena", "repo" => "AFK-surf/Cue"},
        "linked" => [],
        "relatedContext" => [
          %{"source" => "memory", "excerpt" => "Related context so briefing runs"}
        ]
      }

      self_key = CommaWeb.ProactiveCheck.Closure.item_key(self_base)

      self_item =
        Map.put(self_base, "assessment", %{
          "role" => "act",
          "link" => "review_requested",
          "reversible" => true,
          "continues" => %{
            "key" => self_key,
            "subject" => "Self-continuation PR",
            "state" => "active"
          }
        })

      {:ok, conv2} = Conversations.get_group_conversation_record(group, home)
      {:ok, _h2, snap2} = ProactiveDirectHome.snapshot_history(group, home)

      assert {:ok, :routed} =
               ProactiveCheck.route_screened(
                 workspace,
                 ctx,
                 home,
                 profile,
                 conv2,
                 [{self_item, {:ok, {:handoff, self_item, "Lena 更新了 PR #8503。"}}}],
                 now_ms + 2_000,
                 3,
                 snapshot_tail_seq: snap2,
                 gather_fn: fn _, _ -> %{thread: [], research: [], thread_urls: []} end,
                 brief_fn: fn input, _locale, _now ->
                   send(test_pid, {:e2e_self_key_brief, input})
                   {:ok, %{"message" => "Lena 更新了 [PR #8503](#{self_url})。", "replyDraft" => nil}}
                 end
               )

      assert_received {:e2e_self_key_brief, self_input}
      refute Map.has_key?(self_input["matter"], "continues")

      # 4. No continues (with relatedContext) -> input["matter"] omits continues.
      plain_url = "https://github.com/AFK-surf/Cue/pull/8504"
      plain_rec = record_gh_item.(plain_url, "Plain PR", "Fresh")

      plain_e2e_item = %{
        "id" => "m_plain_e2e",
        "record" => plain_rec,
        "sourceId" => "src_github",
        "toolkit" => "github",
        "app" => "GitHub",
        "url" => plain_url,
        "title" => plain_rec.title,
        "excerpt" => plain_rec.excerpt,
        "relationship" => "review_requested",
        "decision" => "interrupt",
        "urgency" => "high",
        "role" => "act",
        "reason" => "Fresh PR",
        "facts" => %{"author" => "Lena", "repo" => "AFK-surf/Cue"},
        "linked" => [],
        "relatedContext" => [
          %{"source" => "memory", "excerpt" => "Related context so briefing runs"}
        ],
        "assessment" => %{"role" => "act", "link" => "review_requested", "reversible" => true}
      }

      {:ok, conv3} = Conversations.get_group_conversation_record(group, home)
      {:ok, _h3, snap3} = ProactiveDirectHome.snapshot_history(group, home)

      assert {:ok, :routed} =
               ProactiveCheck.route_screened(
                 workspace,
                 ctx,
                 home,
                 profile,
                 conv3,
                 [{plain_e2e_item, {:ok, {:handoff, plain_e2e_item, "Lena 新开了 PR #8504。"}}}],
                 now_ms + 3_000,
                 3,
                 snapshot_tail_seq: snap3,
                 gather_fn: fn _, _ -> %{thread: [], research: [], thread_urls: []} end,
                 brief_fn: fn input, _locale, _now ->
                   send(test_pid, {:e2e_plain_brief, input})

                   {:ok,
                    %{"message" => "Lena 新开了 [PR #8504](#{plain_url})。", "replyDraft" => nil}}
                 end
               )

      assert_received {:e2e_plain_brief, plain_input}
      refute Map.has_key?(plain_input["matter"], "continues")
    end

    test "briefing withdraw cancels delivery cleanly without blocking siblings" do
      if SystemsRuntime.Proc.whereis(SalixStore.S3.Fake),
        do: SalixStore.S3.Fake.reset(),
        else: start_supervised!(SalixStore.S3.Fake)

      {:ok, user} =
        Accounts.create_user(%{
          "email" => "lin-withdraw-#{SystemsRuntime.Proc.unique_integer([:positive])}@example.com"
        })

      workspace = create_ready_workspace!(user, %{"name" => "Briefing Withdraw E2E"})
      {:ok, profile} = Recommendations.ensure_runtime_profile(workspace["id"], user["id"])
      now_dt = SystemsClock.utc_now()
      now_ms = DateTime.to_unix(now_dt, :millisecond)

      daytime_tz =
        Enum.find(
          ~w(Pacific/Honolulu America/Los_Angeles America/New_York Europe/London Asia/Shanghai Pacific/Auckland),
          "UTC",
          fn tz ->
            case DateTime.shift_zone(now_dt, tz) do
              {:ok, local} -> local.hour in 10..20
              _ -> false
            end
          end
        )

      profile =
        Repo.update!(
          Ecto.Changeset.change(profile,
            timezone: daytime_tz,
            relevance_mode: "member",
            sources: [
              %{"connectionId" => "src_slack", "toolkit" => "slack", "enabled" => true},
              %{"connectionId" => "src_github", "toolkit" => "github", "enabled" => true}
            ]
          )
        )

      {:ok, workspace, ctx, home} = HomeMail.context(user, %{}, workspace["default_group_id"])
      group = workspace["default_group_id"]

      slack_url =
        "https://acme.slack.com/archives/C0BEVT4QPC7/p1795000009000501?thread_ts=1795000000.000100"

      item = %{
        "id" => "m_withdraw_unit",
        "sourceId" => "src_slack",
        "toolkit" => "slack",
        "app" => "Slack",
        "url" => slack_url,
        "title" => "Deploy status question",
        "excerpt" => "Can Lin check staging?",
        "relationship" => "mentioned_you",
        "decision" => "interrupt",
        "urgency" => "high",
        "role" => "act",
        "reason" => "Direct question",
        "facts" => %{"channelName" => "#release-ops"},
        "linked" => [],
        "relatedContext" => [%{"source" => "memory", "excerpt" => "Staging deploy context"}],
        "assessment" => %{"role" => "act", "link" => "named", "reversible" => true}
      }

      fresh_thread_gather = fn _, _ ->
        %{
          thread: [
            %{"sender" => "Maya", "text" => "Can Lin check staging?"},
            %{"sender" => "Sam", "text" => "Checked — staging is green, all set."}
          ],
          research: [],
          thread_urls: []
        }
      end

      # Unit: withdraw: true with fresh thread evidence, blank message, nil draft, and valid reason returns {:withdraw, reason, evidence}.
      assert {:withdraw, "Sam already answered and confirmed staging is green in thread.",
              %{"closes_prior" => false}} =
               ProactiveBriefing.enrich(
                 workspace,
                 ctx,
                 profile,
                 item,
                 "Can Lin check staging?",
                 %{},
                 gather_fn: fresh_thread_gather,
                 brief_fn: fn _input, _locale, _now ->
                   {:ok,
                    %{
                      "message" => "",
                      "replyDraft" => nil,
                      "withdraw" => true,
                      "closesPrior" => false,
                      "withdrawReason" =>
                        "Sam already answered and confirmed staging is green in thread."
                    }}
                 end
               )

      # Unit safety: empty gather (no fresh evidence) or prior-only evidence cannot withdraw.
      assert {"Can Lin check staging?", _ev} =
               ProactiveBriefing.enrich(
                 workspace,
                 ctx,
                 profile,
                 item,
                 "Can Lin check staging?",
                 %{"research" => [%{"source" => "memory", "matches" => [%{"title" => "Old"}]}]},
                 gather_fn: fn _, _ -> %{thread: [], research: [], thread_urls: []} end,
                 brief_fn: fn _input, _locale, _now ->
                   {:ok,
                    %{
                      "message" => "",
                      "replyDraft" => nil,
                      "withdraw" => true,
                      "withdrawReason" => "Should not withdraw without fresh evidence."
                    }}
                 end
               )

      # Unit safety: contradictory or malformed output (non-empty/nil/missing message, non-nil/missing replyDraft,
      # non-boolean closesPrior, or blank/oversized reason) falls back to original message.
      for bad_answer <- [
            %{
              "message" => "Still check staging.",
              "replyDraft" => nil,
              "withdraw" => true,
              "withdrawReason" => "Already handled."
            },
            %{
              "message" => nil,
              "replyDraft" => nil,
              "withdraw" => true,
              "withdrawReason" => "Already handled."
            },
            %{
              "replyDraft" => nil,
              "withdraw" => true,
              "withdrawReason" => "Already handled."
            },
            %{
              "message" => "",
              "withdraw" => true,
              "withdrawReason" => "Already handled."
            },
            %{
              "message" => "",
              "replyDraft" => %{"body" => "On it!"},
              "withdraw" => true,
              "withdrawReason" => "Already handled."
            },
            %{
              "message" => "",
              "replyDraft" => nil,
              "withdraw" => true,
              "closesPrior" => "true",
              "withdrawReason" => "Already handled."
            },
            %{
              "message" => "",
              "replyDraft" => nil,
              "withdraw" => true,
              "closesPrior" => 1,
              "withdrawReason" => "Already handled."
            },
            %{
              "message" => "",
              "replyDraft" => nil,
              "withdraw" => true,
              "withdrawReason" => "   "
            },
            %{
              "message" => "",
              "replyDraft" => nil,
              "withdraw" => true,
              "withdrawReason" => String.duplicate("x", 301)
            }
          ] do
        assert {"Can Lin check staging?", _ev} =
                 ProactiveBriefing.enrich(
                   workspace,
                   ctx,
                   profile,
                   item,
                   "Can Lin check staging?",
                   %{},
                   gather_fn: fresh_thread_gather,
                   brief_fn: fn _input, _locale, _now -> {:ok, bad_answer} end
                 )
      end

      # P1-3: non-Slack item with 8,900 bytes old research + 1 fresh research match keeps fresh research
      # ahead of old research within the 9,000-byte budget and allows withdraw; if fresh research is empty
      # or has no matches surviving in the final prompt, withdraw falls back to original message.
      non_slack_item = %{
        "id" => "m_withdraw_gh",
        "sourceId" => "src_github",
        "toolkit" => "github",
        "app" => "GitHub",
        "url" => "https://github.com/acme/console/pull/910",
        "title" => "PR #910 review needed",
        "excerpt" => "Please review PR #910",
        "relationship" => "review_requested",
        "decision" => "interrupt",
        "urgency" => "high",
        "role" => "act",
        "reason" => "Review requested",
        "facts" => %{"author" => "Maya", "repo" => "acme/console"},
        "linked" => [],
        "assessment" => %{"role" => "act", "link" => "named", "reversible" => true}
      }

      huge_old_research = [
        %{
          "source" => "memory",
          "query" => "old-context",
          "matches" => [
            %{"title" => "Old note", "snippet" => String.duplicate("a", 8_750)}
          ]
        }
      ]

      fresh_match_entry = %{
        "source" => "github_issue",
        "query" => "acme/console#910",
        "matches" => [
          %{
            "title" => "PR #910 merged",
            "url" => "https://github.com/acme/console/pull/910",
            "snippet" => "Merged by Maya"
          }
        ]
      }

      test_pid = self()

      assert {:withdraw, "PR #910 was already merged by Maya.", %{"closes_prior" => false}} =
               ProactiveBriefing.enrich(
                 workspace,
                 ctx,
                 profile,
                 non_slack_item,
                 "Please review PR #910.",
                 %{"research" => huge_old_research},
                 gather_fn: fn _, _ ->
                   %{thread: [], research: [fresh_match_entry], thread_urls: []}
                 end,
                 brief_fn: fn input, _locale, _now ->
                   send(test_pid, {:brief_prompt_research, input["research"]})

                   {:ok,
                    %{
                      "message" => "",
                      "replyDraft" => nil,
                      "withdraw" => true,
                      "closesPrior" => false,
                      "withdrawReason" => "PR #910 was already merged by Maya."
                    }}
                 end
               )

      assert_received {:brief_prompt_research, prompt_research}
      assert Enum.any?(prompt_research, &(&1["query"] == "acme/console#910"))

      # Fresh research with empty matches (or surviving zero fresh evidence) cannot withdraw.
      assert {"Please review PR #910.", _ev} =
               ProactiveBriefing.enrich(
                 workspace,
                 ctx,
                 profile,
                 non_slack_item,
                 "Please review PR #910.",
                 %{"research" => huge_old_research},
                 gather_fn: fn _, _ ->
                   %{
                     thread: [],
                     research: [
                       %{
                         "source" => "github_issue",
                         "query" => "acme/console#910",
                         "matches" => []
                       }
                     ],
                     thread_urls: []
                   }
                 end,
                 brief_fn: fn _input, _locale, _now ->
                   {:ok,
                    %{
                      "message" => "",
                      "replyDraft" => nil,
                      "withdraw" => true,
                      "closesPrior" => false,
                      "withdrawReason" => "Should fall back without visible fresh matches."
                    }}
                 end
               )

      # Delivery integration: with handoff_limit = 1, first item withdrawn does NOT consume handoff budget,
      # leaves no active obligation / next_action, and sibling item still routes cleanly.
      sibling_url = "https://github.com/acme/console/pull/901"

      assert {:ok, _} =
               MemberSourceItems.record(
                 profile.id,
                 %{
                   collected: %{
                     "src_slack" => %{"toolkit" => "slack", "app" => "Slack", "items" => []},
                     "src_github" => %{"toolkit" => "github", "app" => "GitHub", "items" => []}
                   }
                 },
                 ["src_slack", "src_github"],
                 now_dt
               )

      assert {:ok, %{new: 2}} =
               MemberSourceItems.record(
                 profile.id,
                 %{
                   collected: %{
                     "src_slack" => %{
                       "toolkit" => "slack",
                       "app" => "Slack",
                       "items" => [
                         %{
                           "item_key" => "slack:" <> slack_url,
                           "toolkit" => "slack",
                           "app" => "Slack",
                           "url" => slack_url,
                           "title" => "Deploy status question",
                           "excerpt" => "Can Lin check staging?",
                           "relationship" => "mentioned_you",
                           "facts" => %{"channelName" => "#release-ops"}
                         }
                       ]
                     },
                     "src_github" => %{
                       "toolkit" => "github",
                       "app" => "GitHub",
                       "items" => [
                         %{
                           "item_key" => "github:" <> sibling_url,
                           "toolkit" => "github",
                           "app" => "GitHub",
                           "url" => sibling_url,
                           "title" => "PR #901 needs review",
                           "excerpt" => "Please review PR #901",
                           "relationship" => "review_requested",
                           "facts" => %{"author" => "Maya", "repo" => "acme/console"}
                         }
                       ]
                     }
                   }
                 },
                 ["src_slack", "src_github"],
                 DateTime.add(now_dt, 5, :second)
               )

      rec_withdrawn =
        Repo.one!(
          from(i in MemberSourceItem,
            where:
              i.profile_id == ^profile.id and i.source_id == "src_slack" and i.url == ^slack_url
          )
        )

      rec_sibling =
        Repo.one!(
          from(i in MemberSourceItem,
            where:
              i.profile_id == ^profile.id and i.source_id == "src_github" and
                i.url == ^sibling_url
          )
        )

      withdrawn_item =
        item
        |> Map.put("record", rec_withdrawn)
        |> Map.put("arrivedAt", DateTime.add(now_dt, -60, :second))
        |> Map.put("assessment", %{
          "role" => "act",
          "link" => "named",
          "cost" => "Release blocked",
          "due" => DateTime.to_iso8601(DateTime.add(now_dt, 3_600, :second)),
          "reversible" => false
        })

      sibling_item = %{
        "id" => "m_sibling_ok",
        "record" => rec_sibling,
        "sourceId" => "src_github",
        "toolkit" => "github",
        "app" => "GitHub",
        "url" => sibling_url,
        "title" => rec_sibling.title,
        "excerpt" => rec_sibling.excerpt,
        "relationship" => "review_requested",
        "decision" => "interrupt",
        "urgency" => "high",
        "role" => "act",
        "reason" => "Review requested",
        "arrivedAt" => now_dt,
        "facts" => %{"author" => "Maya", "repo" => "acme/console"},
        "linked" => [],
        "relatedContext" => [%{"source" => "memory", "excerpt" => "PR #901 context"}],
        "assessment" => %{"role" => "act", "link" => "review_requested", "reversible" => true}
      }

      {:ok, conv} = Conversations.get_group_conversation_record(group, home)
      {:ok, _h, snap} = ProactiveDirectHome.snapshot_history(group, home)

      assert {:ok, :routed} =
               ProactiveCheck.route_screened(
                 workspace,
                 ctx,
                 home,
                 profile,
                 conv,
                 [
                   {withdrawn_item, {:ok, {:handoff, withdrawn_item, "Can Lin check staging?"}}},
                   {sibling_item,
                    {:ok, {:handoff, sibling_item, "Maya asked you to review PR #901."}}}
                 ],
                 now_ms + 5_000,
                 1,
                 snapshot_tail_seq: snap,
                 gather_fn: fresh_thread_gather,
                 brief_fn: fn input, _locale, _now ->
                   if get_in(input, ["matter", "url"]) == slack_url do
                     {:ok,
                      %{
                        "message" => "",
                        "replyDraft" => nil,
                        "withdraw" => true,
                        "closesPrior" => false,
                        "withdrawReason" => "Already answered by Sam in thread."
                      }}
                   else
                     {:ok,
                      %{
                        "message" => "Maya requested your review on [PR #901](#{sibling_url}).",
                        "replyDraft" => nil,
                        "withdraw" => false,
                        "withdrawReason" => nil
                      }}
                   end
                 end
               )

      reloaded_withdrawn = Repo.get!(MemberSourceItem, rec_withdrawn.id)
      reloaded_sibling = Repo.get!(MemberSourceItem, rec_sibling.id)

      assert reloaded_withdrawn.attention["outcome"] == "quiet"
      assert reloaded_withdrawn.attention["decision"] == "briefing"
      assert reloaded_withdrawn.attention["urgency"] == "normal"
      assert reloaded_withdrawn.attention["role"] == "reference"
      assert reloaded_withdrawn.attention["veto"] == "briefing_withdrawn"
      assert reloaded_withdrawn.attention["reason"] == "Already answered by Sam in thread."
      assert reloaded_sibling.attention["outcome"] == "routed"

      # P1-1 + P2-4: withdrawn item must not appear in active_obligations or ProactiveNotebook.pool_lists.next_actions.
      refute Enum.any?(
               MemberSourceItems.active_obligations(profile.id),
               &(&1.id == rec_withdrawn.id)
             )

      pool_lists = CommaWeb.ProactiveNotebook.pool_lists(workspace, user["id"])
      next_actions = Map.get(pool_lists, "next_actions", [])
      refute Enum.any?(next_actions, &(&1["url"] == slack_url))
    end

    test "briefing withdraw closesPrior closes prior Home notify and invalidates unread fallback" do
      {:ok, user} =
        Accounts.create_user(%{
          "email" =>
            "lin-closes-prior-#{SystemsRuntime.Proc.unique_integer([:positive])}@example.com"
        })

      workspace = create_ready_workspace!(user, %{"name" => "Briefing ClosesPrior E2E"})
      {:ok, profile} = Recommendations.ensure_runtime_profile(workspace["id"], user["id"])
      now_dt = SystemsClock.utc_now()
      now_ms = DateTime.to_unix(now_dt, :millisecond)

      daytime_tz =
        Enum.find(
          ~w(Pacific/Honolulu America/Los_Angeles America/New_York Europe/London Asia/Shanghai Pacific/Auckland),
          "UTC",
          fn tz ->
            case DateTime.shift_zone(now_dt, tz) do
              {:ok, local} -> local.hour in 10..20
              _ -> false
            end
          end
        )

      profile =
        Repo.update!(
          Ecto.Changeset.change(profile,
            timezone: daytime_tz,
            relevance_mode: "member",
            sources: [%{"connectionId" => "src_slack", "toolkit" => "slack", "enabled" => true}]
          )
        )

      {:ok, workspace, ctx, home} = HomeMail.context(user, %{}, workspace["default_group_id"])
      group = workspace["default_group_id"]

      prior_url = "https://acme.slack.com/archives/C0BEVT4QPC7/p1795000001000100"
      prior_key = SalixIM.MailInteraction.key("src_slack", "slack:C0BEVT4QPC7/1795000001.000100")

      assert {:ok, _} =
               SalixIM.ConversationServer.mail_interaction(
                 group,
                 home,
                 user["id"],
                 ctx.agent_id,
                 %{
                   "action" => "present",
                   "key" => prior_key,
                   "account_id" => "src_slack",
                   "thread_id" => "slack:C0BEVT4QPC7/1795000001.000100",
                   "subject" => "Prior staging blocker",
                   "source_url" => prior_url,
                   "automatic" => true,
                   "urgency" => "high",
                   "pool" => "ordinary",
                   "request_id" => "req-prior-1",
                   "direct_home" => %{
                     "content" => [%{"type" => "text", "text" => "Staging is blocked on PR #88."}],
                     "metadata" => %{"proactive_direct" => true},
                     "kind" => "ordinary",
                     "reason" => "Staging blocked",
                     "client_request_prefix" => "proactive-direct:",
                     "context_key_prefix" => "proactive-direct-ctx:",
                     "event_type" => "proactive_direct_notified",
                     "advise_router" => false,
                     "router_context" => %{"text" => "Staging is blocked on PR #88."}
                   }
                 }
               )

      {:ok, conv_before} = Conversations.get_group_conversation_record(group, home)
      prior_before = SalixIM.MailInteraction.entries(conv_before)[prior_key]
      assert prior_before["state"] == "active"
      assert get_in(prior_before, ["decision", "decision"]) == "notify"
      gen_before = prior_before["generation"]

      followup_url_1 =
        "https://acme.slack.com/archives/C0BEVT4QPC7/p1795000002000200?thread_ts=1795000002.000200"

      followup_url_2 =
        "https://acme.slack.com/archives/C0BEVT4QPC7/p1795000003000300?thread_ts=1795000003.000300"

      assert {:ok, _} =
               MemberSourceItems.record(
                 profile.id,
                 %{
                   collected: %{
                     "src_slack" => %{"toolkit" => "slack", "app" => "Slack", "items" => []}
                   }
                 },
                 ["src_slack"],
                 now_dt
               )

      assert {:ok, %{new: 2}} =
               MemberSourceItems.record(
                 profile.id,
                 %{
                   collected: %{
                     "src_slack" => %{
                       "toolkit" => "slack",
                       "app" => "Slack",
                       "items" => [
                         %{
                           "item_key" => "slack:" <> followup_url_1,
                           "toolkit" => "slack",
                           "app" => "Slack",
                           "url" => followup_url_1,
                           "title" => "Followup 1 on staging",
                           "excerpt" => "Any update?",
                           "relationship" => "mentioned_you",
                           "facts" => %{"channelName" => "#release-ops"}
                         },
                         %{
                           "item_key" => "slack:" <> followup_url_2,
                           "toolkit" => "slack",
                           "app" => "Slack",
                           "url" => followup_url_2,
                           "title" => "Followup 2 on staging",
                           "excerpt" => "Staging resolved?",
                           "relationship" => "mentioned_you",
                           "facts" => %{"channelName" => "#release-ops"}
                         }
                       ]
                     }
                   }
                 },
                 ["src_slack"],
                 DateTime.add(now_dt, 5, :second)
               )

      rec1 =
        Repo.one!(
          from(i in MemberSourceItem,
            where: i.profile_id == ^profile.id and i.url == ^followup_url_1
          )
        )

      rec2 =
        Repo.one!(
          from(i in MemberSourceItem,
            where: i.profile_id == ^profile.id and i.url == ^followup_url_2
          )
        )

      make_followup = fn rec, url ->
        %{
          "id" => rec.id,
          "record" => rec,
          "sourceId" => "src_slack",
          "sourceVersion" => rec.fingerprint,
          "toolkit" => "slack",
          "app" => "Slack",
          "url" => url,
          "title" => rec.title,
          "excerpt" => rec.excerpt,
          "relationship" => "mentioned_you",
          "decision" => "interrupt",
          "urgency" => "high",
          "role" => "act",
          "reason" => "Followup on prior blocker",
          "facts" => %{"channelName" => "#release-ops"},
          "linked" => [],
          "assessment" => %{
            "role" => "act",
            "link" => "named",
            "reversible" => true,
            "continues" => %{"key" => prior_key, "subject" => "Prior staging blocker"}
          }
        }
      end

      fresh_gather = fn _, _ ->
        %{
          thread: [%{"sender" => "Sam", "text" => "Staging unblocked and PR #88 deployed."}],
          research: [],
          thread_urls: []
        }
      end

      # 1. closesPrior: false -> prior Home entry remains active at original generation.
      item1 = make_followup.(rec1, followup_url_1)
      {:ok, _h, snap1} = ProactiveDirectHome.snapshot_history(group, home)

      assert {:ok, :withdrawn} =
               ProactiveCheck.route_screened(
                 workspace,
                 ctx,
                 home,
                 profile,
                 conv_before,
                 [{item1, {:ok, {:handoff, item1, "Any update?"}}}],
                 now_ms + 5_000,
                 3,
                 snapshot_tail_seq: snap1,
                 gather_fn: fresh_gather,
                 brief_fn: fn _, _, _ ->
                   {:ok,
                    %{
                      "message" => "",
                      "replyDraft" => nil,
                      "withdraw" => true,
                      "closesPrior" => false,
                      "withdrawReason" => "This followup was answered, prior blocker still open."
                    }}
                 end
               )

      {:ok, conv_after_false} = Conversations.get_group_conversation_record(group, home)
      prior_after_false = SalixIM.MailInteraction.entries(conv_after_false)[prior_key]
      assert prior_after_false["state"] == "active"
      assert prior_after_false["generation"] == gen_before

      # 2. closesPrior: true -> prior Home entry transitions to handled, generation increments,
      # invalidating pending unread fallback tied to `gen_before`.
      item2 = make_followup.(rec2, followup_url_2)
      {:ok, _h, snap2} = ProactiveDirectHome.snapshot_history(group, home)

      assert {:ok, :withdrawn} =
               ProactiveCheck.route_screened(
                 workspace,
                 ctx,
                 home,
                 profile,
                 conv_after_false,
                 [{item2, {:ok, {:handoff, item2, "Staging resolved?"}}}],
                 now_ms + 6_000,
                 3,
                 snapshot_tail_seq: snap2,
                 gather_fn: fresh_gather,
                 brief_fn: fn _, _, _ ->
                   {:ok,
                    %{
                      "message" => "",
                      "replyDraft" => nil,
                      "withdraw" => true,
                      "closesPrior" => true,
                      "withdrawReason" => "Sam confirmed staging is unblocked and PR #88 is live."
                    }}
                 end
               )

      {:ok, conv_after_true} = Conversations.get_group_conversation_record(group, home)
      prior_after_true = SalixIM.MailInteraction.entries(conv_after_true)[prior_key]
      assert prior_after_true["state"] == "handled"
      assert prior_after_true["generation"] == gen_before + 1
      assert get_in(prior_after_true, ["resolution", "summary"]) =~ "staging is unblocked"

      # Unread fallback for the old generation is now invalidated because state != "active" and generation changed.
      refute prior_after_true["state"] == "active" and
               prior_after_true["generation"] == gen_before
    end

    test "Jev local resolved has zero Home side effects and advised_text survives handled" do
      {:ok, user} =
        Accounts.create_user(%{
          "email" => "lin-p14-p16-#{SystemsRuntime.Proc.unique_integer([:positive])}@example.com"
        })

      workspace = create_ready_workspace!(user, %{"name" => "P1-4 and P1-6 E2E"})
      {:ok, profile} = Recommendations.ensure_runtime_profile(workspace["id"], user["id"])
      now_dt = SystemsClock.utc_now()
      now_ms = DateTime.to_unix(now_dt, :millisecond)

      profile =
        Repo.update!(
          Ecto.Changeset.change(profile,
            timezone: "UTC",
            relevance_mode: "member",
            sources: [%{"connectionId" => "src_github", "toolkit" => "github", "enabled" => true}]
          )
        )

      {:ok, workspace, ctx, home} = HomeMail.context(user, %{}, workspace["default_group_id"])
      group = workspace["default_group_id"]

      pr_url = "https://github.com/acme/console/pull/601"
      pr_item_stub = %{"sourceId" => "src_github", "toolkit" => "github", "url" => pr_url}
      pr_key = CommaWeb.ProactiveCheck.Closure.item_key(pr_item_stub)
      pr_ref = CommaWeb.ProactiveCheck.Closure.reference(pr_item_stub)["source_ref"]

      # Seed an open thread on pr_url to verify local Jev resolved does NOT close OpenThreads (P2-4).
      assert {:ok, _} =
               Comma.OpenThreads.upsert_assigned(profile.id, %{
                 "thread_key" => pr_key,
                 "url" => pr_url,
                 "summary" => "Follow up on PR #601",
                 "source_id" => "src_github",
                 "toolkit" => "github",
                 "evidence_at" => now_dt
               })

      # 1. Present direct_home with distinct visible advised_text != decision.reason.
      assert {:ok, public_active} =
               SalixIM.ConversationServer.mail_interaction(
                 group,
                 home,
                 user["id"],
                 ctx.agent_id,
                 %{
                   "action" => "present",
                   "key" => pr_key,
                   "account_id" => "src_github",
                   "thread_id" => pr_ref,
                   "subject" => "PR #601 closed on GitHub",
                   "source_url" => pr_url,
                   "automatic" => true,
                   "urgency" => "high",
                   "pool" => "ordinary",
                   "request_id" => "req-p16-1",
                   "direct_home" => %{
                     "content" => [
                       %{
                         "type" => "text",
                         "text" => "Visible Home advice: PR #601 merged in queue."
                       }
                     ],
                     "metadata" => %{"proactive_direct" => true},
                     "kind" => "ordinary",
                     "reason" => "Internal screening reason: github_pr_closed",
                     "client_request_prefix" => "proactive-direct:",
                     "context_key_prefix" => "proactive-direct-ctx:",
                     "event_type" => "proactive_direct_notified",
                     "advise_router" => false,
                     "router_context" => %{
                       "text" => "Visible Home advice: PR #601 merged in queue."
                     }
                   }
                 }
               )

      # P1-4/P1-5: MailInteraction.public/1 strips internal advised_text.
      refute Map.has_key?(public_active, "advised_text")

      {:ok, conv_active} = Conversations.get_group_conversation_record(group, home)
      entry_active = SalixIM.MailInteraction.entries(conv_active)[pr_key]
      assert entry_active["advised_text"] == "Visible Home advice: PR #601 merged in queue."
      gen_active = entry_active["generation"]

      # 2. P1-4 + P1-6: Jev local resolved (`:settle_local` with `pregate_local_resolved: true`)
      # settles ONLY pending row, leaving active Home MailInteraction and OpenThreads untouched.
      assert {:ok, _} =
               MemberSourceItems.record(
                 profile.id,
                 %{
                   collected: %{
                     "src_github" => %{"toolkit" => "github", "app" => "GitHub", "items" => []}
                   }
                 },
                 ["src_github"],
                 now_dt
               )

      assert {:ok, %{new: 1}} =
               MemberSourceItems.record(
                 profile.id,
                 %{
                   collected: %{
                     "src_github" => %{
                       "toolkit" => "github",
                       "app" => "GitHub",
                       "items" => [
                         %{
                           "item_key" => "routine:" <> pr_url,
                           "toolkit" => "github",
                           "app" => "GitHub",
                           "url" => pr_url,
                           "title" => "PR #601 closed on GitHub",
                           "excerpt" => "Closed",
                           "relationship" => "authored_by_you"
                         }
                       ]
                     }
                   }
                 },
                 ["src_github"],
                 DateTime.add(now_dt, 5, :second)
               )

      rec =
        Repo.one!(
          from(i in MemberSourceItem, where: i.profile_id == ^profile.id and i.url == ^pr_url)
        )

      pregate_matter = %{
        "id" => rec.id,
        "record" => rec,
        "sourceId" => "src_github",
        "sourceVersion" => rec.fingerprint,
        "toolkit" => "github",
        "url" => pr_url,
        "title" => rec.title
      }

      pregate_assessment = %{
        "role" => "reference",
        "link" => "subscribed",
        "cost" => "",
        "due" => nil,
        "reversible" => true,
        "repeats" => false,
        "code" => false,
        "pregate_local_resolved" => true,
        "reason" => "Pre-gated resolved by high-confidence Decide screen"
      }

      assert {:ok, :quiet} =
               ProactiveCheck.route_screened(
                 workspace,
                 ctx,
                 home,
                 profile,
                 conv_active,
                 [
                   {pregate_matter, {:ok, {:settle_local, "resolved", pregate_assessment}}}
                 ],
                 now_ms + 10_000,
                 3
               )

      reloaded_rec = Repo.get!(MemberSourceItem, rec.id)
      assert reloaded_rec.attention["outcome"] == "quiet"
      assert reloaded_rec.attention["decision"] == "resolved"

      {:ok, conv_after_pregate} = Conversations.get_group_conversation_record(group, home)
      entry_after_pregate = SalixIM.MailInteraction.entries(conv_after_pregate)[pr_key]
      assert entry_after_pregate["state"] == "active"
      assert entry_after_pregate["generation"] == gen_active
      assert Enum.any?(Comma.OpenThreads.list(profile.id), &(&1.url == pr_url))

      # 3. P1-6: Transition entry to `handled` (clears home_message_id/presented_seq, keeps advised_text),
      # then verify next-day `meeting_prep` receives visible advised_text rather than decision.reason.
      assert {:ok, _} =
               SalixIM.ConversationServer.mail_interaction(
                 group,
                 home,
                 user["id"],
                 ctx.agent_id,
                 %{
                   "action" => "handled",
                   "key" => pr_key,
                   "generation" => gen_active,
                   "request_id" => "req-p16-handled",
                   "resolution" => %{"kind" => "handled", "summary" => "Owner acknowledged"}
                 }
               )

      {:ok, conv_handled} = Conversations.get_group_conversation_record(group, home)
      entry_handled = SalixIM.MailInteraction.entries(conv_handled)[pr_key]
      assert entry_handled["state"] == "handled"
      assert is_nil(entry_handled["home_message_id"])
      assert is_nil(entry_handled["presented_seq"])
      assert entry_handled["advised_text"] == "Visible Home advice: PR #601 merged in queue."

      next_day = DateTime.add(now_dt, 24 * 3_600, :second)
      known_next_day = ProactiveCheck.matters(conv_handled, user["id"], next_day)

      prep_item = %{
        "id" => "prep-next-day",
        "sourceId" => "meeting_prep",
        "toolkit" => "googlecalendar",
        "url" => "https://calendar.example/e/next-day",
        "title" => "Daily Standup",
        "excerpt" => "Review #{pr_url}",
        "relationship" => "upcoming_meeting_prep",
        "meeting_prep" => true
      }

      matched =
        CommaWeb.ProactiveCheck.Screening.matched_prior_advice(
          known_next_day,
          [prep_item],
          lookup_fn: fn %{"key" => k, "_entry" => raw} ->
            CommaWeb.ProactiveCheck.Closure.delivered_advice_text(
              group,
              home,
              ctx.agent_id,
              k,
              raw
            )
          end
        )

      assert [%{"priorAdvice" => "Visible Home advice: PR #601 merged in queue."}] = matched
    end

    test "P1-1 pre-bound prior target protects newer generation, closes only continues target, and supports same-key target" do
      {:ok, user} =
        Accounts.create_user(%{
          "email" =>
            "lin-p11-target-#{SystemsRuntime.Proc.unique_integer([:positive])}@example.com"
        })

      workspace = create_ready_workspace!(user, %{"name" => "P1-1 Prebound Target"})
      {:ok, profile} = Recommendations.ensure_runtime_profile(workspace["id"], user["id"])
      now_dt = SystemsClock.utc_now()
      now_ms = DateTime.to_unix(now_dt, :millisecond)

      daytime_tz =
        Enum.find(
          ~w(Pacific/Honolulu America/Los_Angeles America/New_York Europe/London Asia/Shanghai Pacific/Auckland),
          "UTC",
          fn tz ->
            case DateTime.shift_zone(now_dt, tz) do
              {:ok, local} -> local.hour in 10..20
              _ -> false
            end
          end
        )

      profile =
        Repo.update!(
          Ecto.Changeset.change(profile,
            timezone: daytime_tz,
            relevance_mode: "member",
            sources: [%{"connectionId" => "src_slack", "toolkit" => "slack", "enabled" => true}]
          )
        )

      {:ok, workspace, ctx, home} = HomeMail.context(user, %{}, workspace["default_group_id"])
      group = workspace["default_group_id"]

      present_direct = fn key, thread_id, url, subject, text, req_id, gen, urgency ->
        cmd =
          %{
            "action" => "present",
            "key" => key,
            "account_id" => "src_slack",
            "thread_id" => thread_id,
            "subject" => subject,
            "source_url" => url,
            "automatic" => true,
            "urgency" => urgency,
            "pool" => "ordinary",
            "request_id" => req_id,
            "direct_home" => %{
              "content" => [%{"type" => "text", "text" => text}],
              "metadata" => %{"proactive_direct" => true},
              "kind" => "ordinary",
              "reason" => subject,
              "client_request_prefix" => "proactive-direct:",
              "context_key_prefix" => "proactive-direct-ctx:",
              "event_type" => "proactive_direct_notified",
              "advise_router" => false,
              "router_context" => %{"text" => text}
            }
          }
          |> then(fn m -> if is_integer(gen), do: Map.put(m, "generation", gen), else: m end)

        assert {:ok, _} =
                 SalixIM.ConversationServer.mail_interaction(
                   group,
                   home,
                   user["id"],
                   ctx.agent_id,
                   cmd
                 )
      end

      # (a) Race: A(g1) is superseded by A(g2) during brief_fn -> B withdraws, A(g2) stays active.
      url_a = "https://acme.slack.com/archives/C0BEVT4QPC7/p1796000001000100"
      key_a = SalixIM.MailInteraction.key("src_slack", "slack:C0BEVT4QPC7/1796000001.000100")

      present_direct.(
        key_a,
        "slack:C0BEVT4QPC7/1796000001.000100",
        url_a,
        "Blocker A",
        "Blocker A g1",
        "req-a-1",
        nil,
        "high"
      )

      url_b =
        "https://acme.slack.com/archives/C0BEVT4QPC7/p1796000002000200?thread_ts=1796000002.000200"

      url_c =
        "https://acme.slack.com/archives/C0BEVT4QPC7/p1796000003000300?thread_ts=1796000003.000300"

      url_d =
        "https://acme.slack.com/archives/C0BEVT4QPC7/p1796000004000400?thread_ts=1796000004.000400"

      assert {:ok, _} =
               MemberSourceItems.record(
                 profile.id,
                 %{
                   collected: %{
                     "src_slack" => %{"toolkit" => "slack", "app" => "Slack", "items" => []}
                   }
                 },
                 ["src_slack"],
                 now_dt
               )

      assert {:ok, %{new: 3}} =
               MemberSourceItems.record(
                 profile.id,
                 %{
                   collected: %{
                     "src_slack" => %{
                       "toolkit" => "slack",
                       "app" => "Slack",
                       "items" => [
                         %{
                           "item_key" => "slack:" <> url_b,
                           "toolkit" => "slack",
                           "app" => "Slack",
                           "url" => url_b,
                           "title" => "Follow-up B",
                           "excerpt" => "Update on A",
                           "relationship" => "mentioned_you",
                           "facts" => %{"channelName" => "#ops"}
                         },
                         %{
                           "item_key" => "slack:" <> url_c,
                           "toolkit" => "slack",
                           "app" => "Slack",
                           "url" => url_c,
                           "title" => "Follow-up C",
                           "excerpt" => "Update on C",
                           "relationship" => "mentioned_you",
                           "facts" => %{"channelName" => "#ops"}
                         },
                         %{
                           "item_key" => "slack:" <> url_d,
                           "toolkit" => "slack",
                           "app" => "Slack",
                           "url" => url_d,
                           "title" => "Same-key D",
                           "excerpt" => "Update on D",
                           "relationship" => "mentioned_you",
                           "facts" => %{"channelName" => "#ops"}
                         }
                       ]
                     }
                   }
                 },
                 ["src_slack"],
                 DateTime.add(now_dt, 5, :second)
               )

      rec_b =
        Repo.one!(
          from(i in MemberSourceItem, where: i.profile_id == ^profile.id and i.url == ^url_b)
        )

      rec_c =
        Repo.one!(
          from(i in MemberSourceItem, where: i.profile_id == ^profile.id and i.url == ^url_c)
        )

      rec_d =
        Repo.one!(
          from(i in MemberSourceItem, where: i.profile_id == ^profile.id and i.url == ^url_d)
        )

      {:ok, _, snap_race} = ProactiveDirectHome.snapshot_history(group, home)
      {:ok, conv_race} = Conversations.get_group_conversation_record(group, home)

      item_b = %{
        "id" => rec_b.id,
        "record" => rec_b,
        "sourceId" => "src_slack",
        "sourceVersion" => rec_b.fingerprint,
        "toolkit" => "slack",
        "app" => "Slack",
        "url" => url_b,
        "title" => rec_b.title,
        "excerpt" => rec_b.excerpt,
        "relationship" => "mentioned_you",
        "decision" => "interrupt",
        "urgency" => "high",
        "role" => "act",
        "pool" => "ordinary",
        "reason" => "Continues A",
        "facts" => %{"channelName" => "#ops"},
        "assessment" => %{
          "role" => "act",
          "link" => "named",
          "reversible" => true,
          "continues" => %{"key" => key_a, "subject" => "Blocker A"}
        }
      }

      assert {:ok, :withdrawn} =
               ProactiveCheck.route_screened(
                 workspace,
                 ctx,
                 home,
                 profile,
                 conv_race,
                 [{item_b, {:ok, {:handoff, item_b, "Check A"}}}],
                 now_ms + 10_000,
                 3,
                 snapshot_tail_seq: snap_race,
                 gather_fn: fn _, _ ->
                   %{
                     thread: [%{"sender" => "Sam", "text" => "Resolved"}],
                     research: [],
                     thread_urls: []
                   }
                 end,
                 brief_fn: fn _input, _locale, _now ->
                   # Supersede A(g1) -> A(g2) while briefing runs!
                   present_direct.(
                     key_a,
                     "slack:C0BEVT4QPC7/1796000001.000100",
                     url_a,
                     "Blocker A",
                     "Blocker A g2",
                     "req-a-2",
                     1,
                     "high"
                   )

                   {:ok,
                    %{
                      "message" => "",
                      "replyDraft" => nil,
                      "withdraw" => true,
                      "closesPrior" => true,
                      "withdrawReason" => "Resolved in thread."
                    }}
                 end
               )

      {:ok, conv_after_race} = Conversations.get_group_conversation_record(group, home)
      a_after_race = SalixIM.MailInteraction.entries(conv_after_race)[key_a]
      assert a_after_race["state"] == "active"
      assert a_after_race["generation"] == 2
      assert a_after_race["advised_text"] == "Blocker A g2"

      # (b) C has BOTH continues -> key_a AND same-key active entry -> closes ONLY key_a.
      key_c = SalixIM.MailInteraction.key("src_slack", "slack:C0BEVT4QPC7/1796000003.000300")

      present_direct.(
        key_c,
        "slack:C0BEVT4QPC7/1796000003.000300",
        url_c,
        "Same-key C",
        "Same-key C active",
        "req-c-1",
        nil,
        "normal"
      )

      {:ok, _, snap_both} = ProactiveDirectHome.snapshot_history(group, home)
      {:ok, conv_both} = Conversations.get_group_conversation_record(group, home)

      item_c = %{
        "id" => rec_c.id,
        "record" => rec_c,
        "sourceId" => "src_slack",
        "sourceVersion" => rec_c.fingerprint,
        "toolkit" => "slack",
        "app" => "Slack",
        "url" => url_c,
        "title" => rec_c.title,
        "excerpt" => rec_c.excerpt,
        "relationship" => "mentioned_you",
        "decision" => "interrupt",
        "urgency" => "high",
        "role" => "act",
        "pool" => "ordinary",
        "reason" => "Continues A",
        "facts" => %{"channelName" => "#ops"},
        "assessment" => %{
          "role" => "act",
          "link" => "named",
          "reversible" => true,
          "continues" => %{"key" => key_a, "subject" => "Blocker A"}
        }
      }

      assert {:ok, :withdrawn} =
               ProactiveCheck.route_screened(
                 workspace,
                 ctx,
                 home,
                 profile,
                 conv_both,
                 [{item_c, {:ok, {:handoff, item_c, "Check C"}}}],
                 now_ms + 20_000,
                 3,
                 snapshot_tail_seq: snap_both,
                 gather_fn: fn _, _ ->
                   %{
                     thread: [%{"sender" => "Sam", "text" => "A fixed"}],
                     research: [],
                     thread_urls: []
                   }
                 end,
                 brief_fn: fn _input, _locale, _now ->
                   {:ok,
                    %{
                      "message" => "",
                      "replyDraft" => nil,
                      "withdraw" => true,
                      "closesPrior" => true,
                      "withdrawReason" => "Blocker A resolved."
                    }}
                 end
               )

      {:ok, conv_after_both} = Conversations.get_group_conversation_record(group, home)
      assert SalixIM.MailInteraction.entries(conv_after_both)[key_a]["state"] == "handled"
      assert SalixIM.MailInteraction.entries(conv_after_both)[key_c]["state"] == "active"

      # (c) D has NO continues, same-key active entry -> model receives priorReminder and closesPrior closes it.
      key_d = SalixIM.MailInteraction.key("src_slack", "slack:C0BEVT4QPC7/1796000004.000400")

      present_direct.(
        key_d,
        "slack:C0BEVT4QPC7/1796000004.000400",
        url_d,
        "Same-key D",
        "Same-key D prior text",
        "req-d-1",
        nil,
        "normal"
      )

      {:ok, _, snap_d} = ProactiveDirectHome.snapshot_history(group, home)
      {:ok, conv_d} = Conversations.get_group_conversation_record(group, home)
      test_pid = self()

      item_d = %{
        "id" => rec_d.id,
        "record" => rec_d,
        "sourceId" => "src_slack",
        "sourceVersion" => rec_d.fingerprint,
        "toolkit" => "slack",
        "app" => "Slack",
        "url" => url_d,
        "title" => rec_d.title,
        "excerpt" => rec_d.excerpt,
        "relationship" => "mentioned_you",
        "decision" => "interrupt",
        "urgency" => "high",
        "role" => "act",
        "pool" => "ordinary",
        "reason" => "Same key D",
        "facts" => %{"channelName" => "#ops"},
        "assessment" => %{"role" => "act", "link" => "named", "reversible" => true}
      }

      assert {:ok, :withdrawn} =
               ProactiveCheck.route_screened(
                 workspace,
                 ctx,
                 home,
                 profile,
                 conv_d,
                 [{item_d, {:ok, {:handoff, item_d, "Check D"}}}],
                 now_ms + 30_000,
                 3,
                 snapshot_tail_seq: snap_d,
                 gather_fn: fn _, _ ->
                   %{
                     thread: [%{"sender" => "Sam", "text" => "D done"}],
                     research: [],
                     thread_urls: []
                   }
                 end,
                 brief_fn: fn input, _locale, _now ->
                   send(
                     test_pid,
                     {:same_key_prior_reminder, get_in(input, ["matter", "priorReminder"])}
                   )

                   {:ok,
                    %{
                      "message" => "",
                      "replyDraft" => nil,
                      "withdraw" => true,
                      "closesPrior" => true,
                      "withdrawReason" => "D resolved in thread."
                    }}
                 end
               )

      assert_received {:same_key_prior_reminder, %{"advisedText" => "Same-key D prior text"}}
      {:ok, conv_after_d} = Conversations.get_group_conversation_record(group, home)
      assert SalixIM.MailInteraction.entries(conv_after_d)[key_d]["state"] == "handled"
    end

    test "P1-4/P1-5 pending reservations and direct_code never persist or leak advised_text" do
      {:ok, user} =
        Accounts.create_user(%{
          "email" => "lin-p14-code-#{SystemsRuntime.Proc.unique_integer([:positive])}@example.com"
        })

      workspace = create_ready_workspace!(user, %{"name" => "P1-4 Code & Pending"})
      {:ok, _profile} = Recommendations.ensure_runtime_profile(workspace["id"], user["id"])
      {:ok, workspace, ctx, home} = HomeMail.context(user, %{}, workspace["default_group_id"])
      group = workspace["default_group_id"]
      now_dt = SystemsClock.utc_now()

      code_url = "https://mail.google.com/mail/u/0/#inbox/otp-msg-1"
      code_key = SalixIM.MailInteraction.key("src_gmail", "otp-thread-1")

      assert {:ok, public_code} =
               SalixIM.ConversationServer.mail_interaction(
                 group,
                 home,
                 user["id"],
                 ctx.agent_id,
                 %{
                   "action" => "present",
                   "key" => code_key,
                   "account_id" => "src_gmail",
                   "thread_id" => "otp-thread-1",
                   "subject" => "Your login code is 482910",
                   "source_url" => code_url,
                   "automatic" => true,
                   "urgency" => "high",
                   "pool" => "code",
                   "request_id" => "req-code-1",
                   "assessment" => %{"role" => "act", "code" => true, "code_expiry_guard" => true},
                   "direct_home" => %{
                     "content" => [%{"type" => "text", "text" => "Login code: 482910"}],
                     "metadata" => %{"proactive_direct" => true, "proactive_pool" => "code"},
                     "kind" => "code",
                     "reason" => "Fresh verification code",
                     "client_request_prefix" => "proactive-code:",
                     "context_key_prefix" => "proactive-code-ctx:",
                     "event_type" => "proactive_code_notified",
                     "advise_router" => false,
                     "router_context" => %{"text" => "Login code: 482910"}
                   }
                 }
               )

      refute Map.has_key?(public_code, "advised_text")

      {:ok, conv_code} = Conversations.get_group_conversation_record(group, home)
      raw_code = SalixIM.MailInteraction.entries(conv_code)[code_key]
      assert is_nil(raw_code["advised_text"])

      # HomeMail.sources/2 also strips advised_text.
      sources = HomeMail.sources(conv_code, user["id"])
      assert Enum.all?(sources, fn s -> not Map.has_key?(s, "advised_text") end)

      # Follow-up on same thread must NOT receive code text in matchedPriorAdvice.
      known_code = ProactiveCheck.matters(conv_code, user["id"], now_dt)

      followup_item = %{
        "id" => "otp-follow-1",
        "sourceId" => "src_gmail",
        "toolkit" => "gmail",
        "url" => code_url,
        "title" => "Re: Your login code",
        "excerpt" => "Follow up"
      }

      assert [] ==
               CommaWeb.ProactiveCheck.Screening.matched_prior_advice(
                 known_code,
                 [followup_item],
                 lookup_fn: fn %{"key" => k, "_entry" => raw} ->
                   CommaWeb.ProactiveCheck.Closure.delivered_advice_text(
                     group,
                     home,
                     ctx.agent_id,
                     k,
                     raw
                   )
                 end
               )

      # Reserved-only (pending != nil) entry is excluded from priorAdvice / matchedPriorAdvice.
      pending_conv = %{
        "metadata" => %{
          "mail_interactions" => %{
            "src_gmail:pending-1" => %{
              "owner_id" => user["id"],
              "state" => "active",
              "urgency" => "high",
              "subject" => "Pending reminder",
              "source_url" => "https://github.com/acme/console/pull/999",
              "changed_at" => DateTime.to_unix(now_dt, :millisecond),
              "decision" => %{"decision" => "notify", "reason" => "pending"},
              "advised_text" => "Uncommitted text should not leak",
              "pending" => %{"request_id" => "req-pending-1"}
            }
          }
        }
      }

      known_pending = ProactiveCheck.matters(pending_conv, user["id"], now_dt)
      assert [pending_matter] = known_pending
      refute Map.has_key?(pending_matter, "priorAdvice")

      assert [] ==
               CommaWeb.ProactiveCheck.Screening.matched_prior_advice(
                 known_pending,
                 [
                   %{
                     "id" => "cand-pending",
                     "sourceId" => "src_gmail",
                     "toolkit" => "github",
                     "url" => "https://github.com/acme/console/pull/999"
                   }
                 ],
                 lookup_fn: fn _ -> flunk("lookup_fn must not run for pending entries") end
               )
    end

    test "P1-1 same batch refreshes conv on :withdrawn so follow-up C deduplicates and D still routes" do
      now_dt = SystemsClock.utc_now()
      now_ms = DateTime.to_unix(now_dt, :millisecond)

      {:ok, user} =
        Accounts.create_user(%{
          "email" => "r4-p1-1-#{SystemsRuntime.Proc.unique_integer([:positive])}@example.com"
        })

      workspace = create_ready_workspace!(user, %{"name" => "R4 P1-1"})
      {:ok, profile} = Recommendations.ensure_runtime_profile(workspace["id"], user["id"])

      daytime_tz =
        Enum.find(
          ~w(Pacific/Honolulu America/Los_Angeles America/New_York Europe/London Asia/Shanghai Pacific/Auckland),
          "UTC",
          fn tz ->
            case DateTime.shift_zone(now_dt, tz) do
              {:ok, local} -> local.hour in 10..20
              _ -> false
            end
          end
        )

      profile =
        Repo.update!(
          Ecto.Changeset.change(profile,
            timezone: daytime_tz,
            relevance_mode: "member",
            sources: [%{"connectionId" => "src_slack", "toolkit" => "slack", "enabled" => true}]
          )
        )

      {:ok, workspace, ctx, home} = HomeMail.context(user, %{}, workspace["default_group_id"])
      group = workspace["default_group_id"]

      url_a = "https://acme.slack.com/archives/C0BEVT4QPC7/p1797000001000100"
      key_a = SalixIM.MailInteraction.key("src_slack", "slack:C0BEVT4QPC7/1797000001.000100")

      assert {:ok, _} =
               SalixIM.ConversationServer.mail_interaction(
                 group,
                 home,
                 user["id"],
                 ctx.agent_id,
                 %{
                   "action" => "present",
                   "key" => key_a,
                   "account_id" => "src_slack",
                   "thread_id" => "slack:C0BEVT4QPC7/1797000001.000100",
                   "subject" => "Prior blocker A",
                   "source_url" => url_a,
                   "automatic" => true,
                   "urgency" => "high",
                   "pool" => "ordinary",
                   "request_id" => "req-r4-a-1",
                   "direct_home" => %{
                     "content" => [%{"type" => "text", "text" => "Blocker A still open."}],
                     "metadata" => %{"proactive_direct" => true},
                     "kind" => "ordinary",
                     "reason" => "Blocker A",
                     "client_request_prefix" => "proactive-direct:",
                     "context_key_prefix" => "proactive-direct-ctx:",
                     "event_type" => "proactive_direct_notified",
                     "advise_router" => false,
                     "router_context" => %{"text" => "Blocker A still open."}
                   }
                 }
               )

      url_b =
        "https://acme.slack.com/archives/C0BEVT4QPC7/p1797000002000200?thread_ts=1797000002.000200"

      url_c =
        "https://acme.slack.com/archives/C0BEVT4QPC7/p1797000003000300?thread_ts=1797000003.000300"

      url_d =
        "https://acme.slack.com/archives/C0BEVT4QPC7/p1797000004000400?thread_ts=1797000004.000400"

      assert {:ok, _} =
               MemberSourceItems.record(
                 profile.id,
                 %{
                   collected: %{
                     "src_slack" => %{"toolkit" => "slack", "app" => "Slack", "items" => []}
                   }
                 },
                 ["src_slack"],
                 now_dt
               )

      assert {:ok, %{new: 3}} =
               MemberSourceItems.record(
                 profile.id,
                 %{
                   collected: %{
                     "src_slack" => %{
                       "toolkit" => "slack",
                       "app" => "Slack",
                       "items" => [
                         %{
                           "item_key" => "slack:" <> url_b,
                           "toolkit" => "slack",
                           "app" => "Slack",
                           "url" => url_b,
                           "title" => "Follow-up B",
                           "excerpt" => "B resolves A",
                           "relationship" => "mentioned_you",
                           "facts" => %{
                             "channel" => "C0BEVT4QPC7",
                             "threadTs" => "1797000002.000200",
                             "ts" => "1797000002.000200"
                           }
                         },
                         %{
                           "item_key" => "slack:" <> url_c,
                           "toolkit" => "slack",
                           "app" => "Slack",
                           "url" => url_c,
                           "title" => "Follow-up C",
                           "excerpt" => "C repeats A",
                           "relationship" => "mentioned_you",
                           "facts" => %{
                             "channel" => "C0BEVT4QPC7",
                             "threadTs" => "1797000003.000300",
                             "ts" => "1797000003.000300"
                           }
                         },
                         %{
                           "item_key" => "slack:" <> url_d,
                           "toolkit" => "slack",
                           "app" => "Slack",
                           "url" => url_d,
                           "title" => "Real alert D",
                           "excerpt" => "D still needs action",
                           "relationship" => "mentioned_you",
                           "facts" => %{
                             "channel" => "C0BEVT4QPC7",
                             "threadTs" => "1797000004.000400",
                             "ts" => "1797000004.000400"
                           }
                         }
                       ]
                     }
                   }
                 },
                 ["src_slack"],
                 now_dt
               )

      [rec_b, rec_c, rec_d] =
        MemberSourceItems.pending(profile.id, now_ms)
        |> Enum.sort_by(& &1.url)

      item_b =
        ProactiveCheck.view(rec_b)
        |> Map.merge(%{
          "decision" => "interrupt",
          "urgency" => "high",
          "role" => "act",
          "pool" => "ordinary",
          "reason" => "Check A",
          "assessment" => %{
            "role" => "act",
            "link" => "named",
            "repeats" => false,
            "continues" => %{"key" => key_a, "subject" => "Prior blocker A"}
          }
        })

      item_c =
        ProactiveCheck.view(rec_c)
        |> Map.merge(%{
          "decision" => "interrupt",
          "urgency" => "high",
          "role" => "act",
          "pool" => "ordinary",
          "reason" => "Repeat of A",
          "assessment" => %{
            "role" => "act",
            "link" => "named",
            "repeats" => true,
            "continues" => %{"key" => key_a, "subject" => "Prior blocker A"}
          }
        })

      item_d =
        ProactiveCheck.view(rec_d)
        |> Map.merge(%{
          "decision" => "interrupt",
          "urgency" => "high",
          "role" => "act",
          "pool" => "ordinary",
          "reason" => "Real D",
          "assessment" => %{
            "role" => "act",
            "link" => "named",
            "repeats" => false,
            "continues" => nil
          }
        })

      {:ok, conv_before} = Conversations.get_group_conversation_record(group, home)
      {:ok, _h, snap} = ProactiveDirectHome.snapshot_history(group, home)

      fresh_gather = fn _, _ ->
        %{
          thread: [
            %{"sender" => "Sam", "text" => "Resolved A", "ts" => "1797000002.000201"},
            %{"sender" => "Lin", "text" => "Confirmed", "ts" => "1797000002.000202"}
          ],
          research: [],
          thread_urls: []
        }
      end

      brief_fn = fn input, _locale, _opts ->
        case input["matter"]["title"] do
          "Follow-up B" ->
            {:ok,
             %{
               "withdraw" => true,
               "closesPrior" => true,
               "withdrawReason" => "Thread confirms blocker A is resolved.",
               "message" => "",
               "replyDraft" => nil
             }}

          "Real alert D" ->
            {:ok,
             %{
               "withdraw" => false,
               "closesPrior" => false,
               "withdrawReason" => nil,
               "message" => "Real alert D still needs your approval.",
               "replyDraft" => nil
             }}

          other ->
            flunk("Unexpected brief_fn call for #{inspect(other)}")
        end
      end

      assert {:ok, :routed} =
               ProactiveCheck.route_screened(
                 workspace,
                 ctx,
                 home,
                 profile,
                 conv_before,
                 [
                   {item_b, {:ok, {:handoff, item_b, "Initial B"}}},
                   {item_c, {:ok, {:handoff, item_c, "Initial C"}}},
                   {item_d, {:ok, {:handoff, item_d, "Initial D"}}}
                 ],
                 now_ms,
                 1,
                 snapshot_tail_seq: snap,
                 gather_fn: fresh_gather,
                 brief_fn: brief_fn
               )

      # B withdrew & closed A (not counted against limit 1), C deduplicated via refreshed conv, D routed cleanly.
      assert Repo.get!(MemberSourceItem, rec_b.id).attention["outcome"] == "quiet"
      assert Repo.get!(MemberSourceItem, rec_c.id).attention["outcome"] == "duplicate"
      assert Repo.get!(MemberSourceItem, rec_d.id).attention["outcome"] == "routed"

      {:ok, conv_after} = Conversations.get_group_conversation_record(group, home)
      assert SalixIM.MailInteraction.entries(conv_after)[key_a]["state"] == "handled"
    end

    test "P1-2 + P2-1 closesPrior enforces commit_time_left?, while_pending, and atomic require_unlinked" do
      now_dt = SystemsClock.utc_now()
      now_ms = DateTime.to_unix(now_dt, :millisecond)

      {:ok, user} =
        Accounts.create_user(%{
          "email" => "r4-p1-2-#{SystemsRuntime.Proc.unique_integer([:positive])}@example.com"
        })

      workspace = create_ready_workspace!(user, %{"name" => "R4 P1-2"})
      {:ok, profile} = Recommendations.ensure_runtime_profile(workspace["id"], user["id"])

      daytime_tz =
        Enum.find(
          ~w(Pacific/Honolulu America/Los_Angeles America/New_York Europe/London Asia/Shanghai Pacific/Auckland),
          "UTC",
          fn tz ->
            case DateTime.shift_zone(now_dt, tz) do
              {:ok, local} -> local.hour in 10..20
              _ -> false
            end
          end
        )

      profile =
        Repo.update!(
          Ecto.Changeset.change(profile,
            timezone: daytime_tz,
            relevance_mode: "member",
            sources: [%{"connectionId" => "src_slack", "toolkit" => "slack", "enabled" => true}]
          )
        )

      {:ok, workspace, ctx, home} = HomeMail.context(user, %{}, workspace["default_group_id"])
      group = workspace["default_group_id"]

      present_prior = fn key, url, req_id ->
        assert {:ok, _} =
                 SalixIM.ConversationServer.mail_interaction(
                   group,
                   home,
                   user["id"],
                   ctx.agent_id,
                   %{
                     "action" => "present",
                     "key" => key,
                     "account_id" => "src_slack",
                     "thread_id" => "slack:C0BEVT4QPC7/#{req_id}",
                     "subject" => "Prior #{req_id}",
                     "source_url" => url,
                     "automatic" => true,
                     "urgency" => "high",
                     "pool" => "ordinary",
                     "request_id" => req_id,
                     "direct_home" => %{
                       "content" => [%{"type" => "text", "text" => "Prior #{req_id} open."}],
                       "metadata" => %{"proactive_direct" => true},
                       "kind" => "ordinary",
                       "reason" => "Prior #{req_id}",
                       "client_request_prefix" => "proactive-direct:",
                       "context_key_prefix" => "proactive-direct-ctx:",
                       "event_type" => "proactive_direct_notified",
                       "advise_router" => false,
                       "router_context" => %{"text" => "Prior #{req_id} open."}
                     }
                   }
                 )
      end

      key_a1 = SalixIM.MailInteraction.key("src_slack", "slack:C0BEVT4QPC7/1798000001.000100")
      key_a2 = SalixIM.MailInteraction.key("src_slack", "slack:C0BEVT4QPC7/1798000002.000100")
      key_a3 = SalixIM.MailInteraction.key("src_slack", "slack:C0BEVT4QPC7/1798000003.000100")

      present_prior.(
        key_a1,
        "https://acme.slack.com/archives/C0BEVT4QPC7/p1798000001000100",
        "req-r4-p1"
      )

      present_prior.(
        key_a2,
        "https://acme.slack.com/archives/C0BEVT4QPC7/p1798000002000100",
        "req-r4-p2"
      )

      present_prior.(
        key_a3,
        "https://acme.slack.com/archives/C0BEVT4QPC7/p1798000003000100",
        "req-r4-p3"
      )

      url_b1 =
        "https://acme.slack.com/archives/C0BEVT4QPC7/p1798000011000100?thread_ts=1798000011.000100"

      url_b2 =
        "https://acme.slack.com/archives/C0BEVT4QPC7/p1798000012000100?thread_ts=1798000012.000100"

      url_b3 =
        "https://acme.slack.com/archives/C0BEVT4QPC7/p1798000013000100?thread_ts=1798000013.000100"

      assert {:ok, _} =
               MemberSourceItems.record(
                 profile.id,
                 %{
                   collected: %{
                     "src_slack" => %{"toolkit" => "slack", "app" => "Slack", "items" => []}
                   }
                 },
                 ["src_slack"],
                 now_dt
               )

      assert {:ok, %{new: 3}} =
               MemberSourceItems.record(
                 profile.id,
                 %{
                   collected: %{
                     "src_slack" => %{
                       "toolkit" => "slack",
                       "app" => "Slack",
                       "items" => [
                         %{
                           "item_key" => "slack:" <> url_b1,
                           "toolkit" => "slack",
                           "app" => "Slack",
                           "url" => url_b1,
                           "title" => "B1 out_of_time",
                           "excerpt" => "B1",
                           "relationship" => "mentioned_you",
                           "facts" => %{
                             "channel" => "C0BEVT4QPC7",
                             "threadTs" => "1798000011.000100",
                             "ts" => "1798000011.000100"
                           }
                         },
                         %{
                           "item_key" => "slack:" <> url_b2,
                           "toolkit" => "slack",
                           "app" => "Slack",
                           "url" => url_b2,
                           "title" => "B2 removed",
                           "excerpt" => "B2",
                           "relationship" => "mentioned_you",
                           "facts" => %{
                             "channel" => "C0BEVT4QPC7",
                             "threadTs" => "1798000012.000100",
                             "ts" => "1798000012.000100"
                           }
                         },
                         %{
                           "item_key" => "slack:" <> url_b3,
                           "toolkit" => "slack",
                           "app" => "Slack",
                           "url" => url_b3,
                           "title" => "B3 linked_task",
                           "excerpt" => "B3",
                           "relationship" => "mentioned_you",
                           "facts" => %{
                             "channel" => "C0BEVT4QPC7",
                             "threadTs" => "1798000013.000100",
                             "ts" => "1798000013.000100"
                           }
                         }
                       ]
                     }
                   }
                 },
                 ["src_slack"],
                 now_dt
               )

      [rec_b1, rec_b2, rec_b3] =
        MemberSourceItems.pending(profile.id, now_ms)
        |> Enum.sort_by(& &1.url)

      mk_item = fn rec, prior_key ->
        ProactiveCheck.view(rec)
        |> Map.merge(%{
          "decision" => "interrupt",
          "urgency" => "high",
          "role" => "act",
          "pool" => "ordinary",
          "reason" => "Check",
          "assessment" => %{
            "role" => "act",
            "link" => "named",
            "repeats" => false,
            "continues" => %{"key" => prior_key, "subject" => "Prior"}
          }
        })
      end

      fresh_gather = fn _, _ ->
        %{
          thread: [
            %{"sender" => "Sam", "text" => "Already fixed", "ts" => "1798000011.000101"},
            %{"sender" => "Lin", "text" => "Done", "ts" => "1798000011.000102"}
          ],
          research: [],
          thread_urls: []
        }
      end

      # (1) Virtual clock leaves only 4s before job_deadline_ms inside lock -> :deferred, A1 stays active, B1 stays pending.
      {:ok, conv1} = Conversations.get_group_conversation_record(group, home)
      {:ok, _h, snap1} = ProactiveDirectHome.snapshot_history(group, home)
      item_b1 = mk_item.(rec_b1, key_a1)
      deadline_ms = SystemsClock.monotonic_time(:millisecond) + 30_000

      brief_fn_1 = fn _input, _locale, _opts ->
        SystemsClock.run_for(26_000)

        {:ok,
         %{
           "withdraw" => true,
           "closesPrior" => true,
           "withdrawReason" => "Resolved in thread",
           "message" => "",
           "replyDraft" => nil
         }}
      end

      assert {:ok, :deferred} =
               ProactiveCheck.route_screened(
                 workspace,
                 ctx,
                 home,
                 profile,
                 conv1,
                 [{item_b1, {:ok, {:handoff, item_b1, "Initial B1"}}}],
                 now_ms,
                 3,
                 snapshot_tail_seq: snap1,
                 gather_fn: fresh_gather,
                 brief_fn: brief_fn_1,
                 job_deadline_ms: deadline_ms
               )

      {:ok, conv1_after} = Conversations.get_group_conversation_record(group, home)
      assert SalixIM.MailInteraction.entries(conv1_after)[key_a1]["state"] == "active"
      assert is_nil(Repo.get!(MemberSourceItem, rec_b1.id).attention)

      # (2) Primary row removed from current_keys during brief_fn -> while_pending returns :withdrawn, A2 stays active.
      {:ok, conv2} = Conversations.get_group_conversation_record(group, home)
      {:ok, _h, snap2} = ProactiveDirectHome.snapshot_history(group, home)
      item_b2 = mk_item.(rec_b2, key_a2)

      brief_fn_2 = fn _input, _locale, _opts ->
        assert {:ok, _} =
                 MemberSourceItems.record(
                   profile.id,
                   %{
                     collected: %{
                       "src_slack" => %{
                         "toolkit" => "slack",
                         "app" => "Slack",
                         "items" => [
                           %{
                             "item_key" => "slack:" <> url_b3,
                             "toolkit" => "slack",
                             "app" => "Slack",
                             "url" => url_b3,
                             "title" => "B3 linked_task",
                             "excerpt" => "B3",
                             "relationship" => "mentioned_you",
                             "facts" => %{
                               "channel" => "C0BEVT4QPC7",
                               "threadTs" => "1798000013.000100",
                               "ts" => "1798000013.000100"
                             }
                           }
                         ]
                       }
                     }
                   },
                   ["src_slack"],
                   DateTime.add(now_dt, 60, :second)
                 )

        {:ok,
         %{
           "withdraw" => true,
           "closesPrior" => true,
           "withdrawReason" => "Resolved in thread",
           "message" => "",
           "replyDraft" => nil
         }}
      end

      assert {:ok, :withdrawn} =
               ProactiveCheck.route_screened(
                 workspace,
                 ctx,
                 home,
                 profile,
                 conv2,
                 [{item_b2, {:ok, {:handoff, item_b2, "Initial B2"}}}],
                 now_ms,
                 3,
                 snapshot_tail_seq: snap2,
                 gather_fn: fresh_gather,
                 brief_fn: brief_fn_2
               )

      {:ok, conv2_after} = Conversations.get_group_conversation_record(group, home)
      assert SalixIM.MailInteraction.entries(conv2_after)[key_a2]["state"] == "active"

      # (3) A3 gets linked to a Task at the same generation during brief_fn -> atomic require_unlinked rejects closing A3, B3 settles quiet.
      {:ok, conv3} = Conversations.get_group_conversation_record(group, home)
      {:ok, _h, snap3} = ProactiveDirectHome.snapshot_history(group, home)
      a3_gen = SalixIM.MailInteraction.entries(conv3)[key_a3]["generation"]
      item_b3 = mk_item.(rec_b3, key_a3)

      brief_fn_3 = fn _input, _locale, _opts ->
        assert {:ok, _} =
                 SalixIM.ConversationServer.mail_interaction(
                   group,
                   home,
                   user["id"],
                   ctx.agent_id,
                   %{
                     "action" => "link_task",
                     "key" => key_a3,
                     "generation" => a3_gen,
                     "task_id" => "task-linked-r4",
                     "request_id" => "req-link-a3"
                   }
                 )

        {:ok,
         %{
           "withdraw" => true,
           "closesPrior" => true,
           "withdrawReason" => "Resolved in thread",
           "message" => "",
           "replyDraft" => nil
         }}
      end

      assert {:ok, :withdrawn} =
               ProactiveCheck.route_screened(
                 workspace,
                 ctx,
                 home,
                 profile,
                 conv3,
                 [{item_b3, {:ok, {:handoff, item_b3, "Initial B3"}}}],
                 now_ms,
                 3,
                 snapshot_tail_seq: snap3,
                 gather_fn: fresh_gather,
                 brief_fn: brief_fn_3
               )

      {:ok, conv3_after} = Conversations.get_group_conversation_record(group, home)
      a3_after = SalixIM.MailInteraction.entries(conv3_after)[key_a3]
      assert a3_after["state"] == "active"
      assert a3_after["task_id"] == "task-linked-r4"
      assert Repo.get!(MemberSourceItem, rec_b3.id).attention["outcome"] == "quiet"
    end

    test "P1-3 unified briefing parser rejects contradictory non-withdraw fields and non-boolean withdraw" do
      now_dt = ~U[2026-12-22 11:00:00Z]

      item = %{
        "id" => "slack-p1-3",
        "sourceId" => "src_slack",
        "toolkit" => "slack",
        "app" => "Slack",
        "url" =>
          "https://acme.slack.com/archives/C0BEVT4QPC7/p1799000001000100?thread_ts=1799000001.000100",
        "title" => "Check PR #900",
        "excerpt" => "Need review on PR #900",
        "relationship" => "mentioned",
        "decision" => "interrupt",
        "role" => "act",
        "facts" => %{
          "channel" => "C0BEVT4QPC7",
          "threadTs" => "1799000001.000100",
          "ts" => "1799000001.000100"
        }
      }

      gather_fn = fn _, _ ->
        %{
          thread: [
            %{"sender" => "Sam", "text" => "Opened PR #900", "ts" => "1799000001.000100"},
            %{"sender" => "Maya", "text" => "Still needs Lin", "ts" => "1799000001.000101"}
          ],
          research: [],
          thread_urls: []
        }
      end

      original = "Original PR #900 reminder."
      profile = %{user_id: "usr_p1_3", workspace_id: "ws_p1_3"}
      calls = :atomics.new(1, signed: false)

      for bad_answer <- [
            %{
              "withdraw" => false,
              "closesPrior" => true,
              "withdrawReason" => "已解决",
              "message" => "Rewritten message",
              "replyDraft" => %{"body" => "ok"}
            },
            %{
              "withdraw" => "true",
              "closesPrior" => false,
              "withdrawReason" => nil,
              "message" => "Rewritten message",
              "replyDraft" => %{"body" => "ok"}
            },
            %{
              "message" => "重写"
            },
            %{
              "withdraw" => false,
              "message" => "重写",
              "replyDraft" => %{"body" => ""}
            }
          ] do
        {msg, ev} =
          ProactiveBriefing.enrich(
            %{"id" => "ws_p1_3"},
            %{group_id: "grp_p1_3"},
            profile,
            item,
            original,
            %{},
            now_at: now_dt,
            gather_fn: gather_fn,
            brief_fn: fn _input, _locale, _opts ->
              :atomics.add(calls, 1, 1)
              {:ok, bad_answer}
            end
          )

        assert msg == original
        refute Map.has_key?(ev, "reply_draft")
      end

      assert :atomics.get(calls, 1) == 4
    end

    test "R4 P1 closesPrior preserves bare :mail_operation_pending so B stays pending and sibling D still routes" do
      now_dt = SystemsClock.utc_now()
      now_ms = DateTime.to_unix(now_dt, :millisecond)

      {:ok, user} =
        Accounts.create_user(%{
          "email" => "r5-p1-#{SystemsRuntime.Proc.unique_integer([:positive])}@example.com"
        })

      workspace = create_ready_workspace!(user, %{"name" => "R5 P1 Pending"})
      {:ok, profile} = Recommendations.ensure_runtime_profile(workspace["id"], user["id"])

      daytime_tz =
        Enum.find(
          ~w(Pacific/Honolulu America/Los_Angeles America/New_York Europe/London Asia/Shanghai Pacific/Auckland),
          "UTC",
          fn tz ->
            case DateTime.shift_zone(now_dt, tz) do
              {:ok, local} -> local.hour in 10..20
              _ -> false
            end
          end
        )

      profile =
        Repo.update!(
          Ecto.Changeset.change(profile,
            timezone: daytime_tz,
            relevance_mode: "member",
            sources: [%{"connectionId" => "src_slack", "toolkit" => "slack", "enabled" => true}]
          )
        )

      {:ok, workspace, ctx, home} = HomeMail.context(user, %{}, workspace["default_group_id"])
      group = workspace["default_group_id"]

      url_a = "https://acme.slack.com/archives/C0BEVT4QPC7/p1799100001000100"
      key_a = SalixIM.MailInteraction.key("src_slack", "slack:C0BEVT4QPC7/1799100001.000100")

      assert {:ok, _} =
               SalixIM.ConversationServer.mail_interaction(
                 group,
                 home,
                 user["id"],
                 ctx.agent_id,
                 %{
                   "action" => "present",
                   "key" => key_a,
                   "account_id" => "src_slack",
                   "thread_id" => "slack:C0BEVT4QPC7/1799100001.000100",
                   "subject" => "Prior blocker A",
                   "source_url" => url_a,
                   "automatic" => true,
                   "urgency" => "high",
                   "pool" => "ordinary",
                   "request_id" => "req-r5-a-1",
                   "direct_home" => %{
                     "content" => [%{"type" => "text", "text" => "Blocker A still open."}],
                     "metadata" => %{"proactive_direct" => true},
                     "kind" => "ordinary",
                     "reason" => "Blocker A",
                     "client_request_prefix" => "proactive-direct:",
                     "context_key_prefix" => "proactive-direct-ctx:",
                     "event_type" => "proactive_direct_notified",
                     "advise_router" => false,
                     "router_context" => %{"text" => "Blocker A still open."}
                   }
                 }
               )

      url_b =
        "https://acme.slack.com/archives/C0BEVT4QPC7/p1799100002000200?thread_ts=1799100002.000200"

      url_d =
        "https://acme.slack.com/archives/C0BEVT4QPC7/p1799100003000300?thread_ts=1799100003.000300"

      assert {:ok, _} =
               MemberSourceItems.record(
                 profile.id,
                 %{
                   collected: %{
                     "src_slack" => %{"toolkit" => "slack", "app" => "Slack", "items" => []}
                   }
                 },
                 ["src_slack"],
                 now_dt
               )

      assert {:ok, %{new: 2}} =
               MemberSourceItems.record(
                 profile.id,
                 %{
                   collected: %{
                     "src_slack" => %{
                       "toolkit" => "slack",
                       "app" => "Slack",
                       "items" => [
                         %{
                           "item_key" => "slack:" <> url_b,
                           "toolkit" => "slack",
                           "app" => "Slack",
                           "url" => url_b,
                           "title" => "Follow-up B",
                           "excerpt" => "B resolves A",
                           "relationship" => "mentioned_you",
                           "facts" => %{
                             "channel" => "C0BEVT4QPC7",
                             "threadTs" => "1799100002.000200",
                             "ts" => "1799100002.000200"
                           }
                         },
                         %{
                           "item_key" => "slack:" <> url_d,
                           "toolkit" => "slack",
                           "app" => "Slack",
                           "url" => url_d,
                           "title" => "Sibling alert D",
                           "excerpt" => "D still needs action",
                           "relationship" => "mentioned_you",
                           "facts" => %{
                             "channel" => "C0BEVT4QPC7",
                             "threadTs" => "1799100003.000300",
                             "ts" => "1799100003.000300"
                           }
                         }
                       ]
                     }
                   }
                 },
                 ["src_slack"],
                 now_dt
               )

      [rec_b, rec_d] =
        MemberSourceItems.pending(profile.id, now_ms)
        |> Enum.sort_by(& &1.url)

      item_b =
        ProactiveCheck.view(rec_b)
        |> Map.merge(%{
          "decision" => "interrupt",
          "urgency" => "high",
          "role" => "act",
          "pool" => "ordinary",
          "reason" => "Check A",
          "assessment" => %{
            "role" => "act",
            "link" => "named",
            "repeats" => false,
            "continues" => %{"key" => key_a, "subject" => "Prior blocker A"}
          }
        })

      item_d =
        ProactiveCheck.view(rec_d)
        |> Map.merge(%{
          "decision" => "interrupt",
          "urgency" => "high",
          "role" => "act",
          "pool" => "ordinary",
          "reason" => "Real D",
          "assessment" => %{
            "role" => "act",
            "link" => "named",
            "repeats" => false,
            "continues" => nil
          }
        })

      {:ok, conv_before} = Conversations.get_group_conversation_record(group, home)
      {:ok, _h, snap} = ProactiveDirectHome.snapshot_history(group, home)

      fresh_gather = fn _, _ ->
        %{
          thread: [
            %{"sender" => "Sam", "text" => "Resolved A", "ts" => "1799100002.000201"},
            %{"sender" => "Lin", "text" => "Confirmed", "ts" => "1799100002.000202"}
          ],
          research: [],
          thread_urls: []
        }
      end

      brief_fn = fn input, _locale, _opts ->
        case input["matter"]["title"] do
          "Follow-up B" ->
            {:ok, conv_cur} = Conversations.get_group_conversation_record(group, home)
            existing = get_in(conv_cur, ["metadata", "mail_interactions"]) || %{}
            a_entry = Map.fetch!(existing, key_a)

            pending_a =
              Map.put(a_entry, "pending", %{
                "command" => %{"action" => "present", "request_id" => "other-in-flight-req"}
              })

            assert {:ok, _} =
                     SalixIM.ConversationServer.update_group_conversation_metadata_key(
                       group,
                       home,
                       "mail_interactions",
                       Map.put(existing, key_a, pending_a)
                     )

            {:ok,
             %{
               "withdraw" => true,
               "closesPrior" => true,
               "withdrawReason" => "Thread confirms blocker A is resolved.",
               "message" => "",
               "replyDraft" => nil
             }}

          "Sibling alert D" ->
            {:ok,
             %{
               "withdraw" => false,
               "closesPrior" => false,
               "withdrawReason" => nil,
               "message" => "Sibling alert D still needs your approval.",
               "replyDraft" => nil
             }}
        end
      end

      assert {:error, :mail_operation_pending} =
               ProactiveCheck.route_screened(
                 workspace,
                 ctx,
                 home,
                 profile,
                 conv_before,
                 [
                   {item_b, {:ok, {:handoff, item_b, "Initial B"}}},
                   {item_d, {:ok, {:handoff, item_d, "Initial D"}}}
                 ],
                 now_ms,
                 1,
                 snapshot_tail_seq: snap,
                 gather_fn: fresh_gather,
                 brief_fn: brief_fn
               )

      assert is_nil(Repo.get!(MemberSourceItem, rec_b.id).attention)
      assert Repo.get!(MemberSourceItem, rec_d.id).attention["outcome"] == "routed"
    end
  end
end
