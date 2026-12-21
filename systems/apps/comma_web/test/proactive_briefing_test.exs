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
      assert labels == ["发这版回复到 #release-ops", "先不用"]

      [first_choice, _dismiss] = question["choices"]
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
                   {:ok, %{"message" => "此前讨论的 staging 切流清单已进入执行阶段，Lena 提交了 [PR #8502](#{followup_url}) 请你评审。", "replyDraft" => nil}}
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
        "relatedContext" => [%{"source" => "memory", "excerpt" => "Related context so briefing runs"}]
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
        "relatedContext" => [%{"source" => "memory", "excerpt" => "Related context so briefing runs"}],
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
                   {:ok, %{"message" => "Lena 新开了 [PR #8504](#{plain_url})。", "replyDraft" => nil}}
                 end
               )

      assert_received {:e2e_plain_brief, plain_input}
      refute Map.has_key?(plain_input["matter"], "continues")
    end
  end
end
