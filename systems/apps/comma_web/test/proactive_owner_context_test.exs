defmodule CommaWeb.ProactiveOwnerContextTest do
  use ExUnit.Case, async: true

  alias CommaWeb.{ProactiveDirectHome, ProactiveOwnerContext, RecommendationRenderer}

  describe "effective_locale/2" do
    test "follows Chinese when owner's latest typed Home message contains Han characters despite English UI locale" do
      history = [
        %{
          "kind" => "message",
          "actor_type" => "user",
          "content" => [%{"type" => "text", "text" => "Can you check the staging deploy?"}]
        },
        %{
          "kind" => "message",
          "actor_type" => "agent",
          "content" => [%{"type" => "text", "text" => "Sure, looking into it now."}]
        },
        %{
          "kind" => "message",
          "actor_type" => "user",
          "content" => [%{"type" => "text", "text" => "帮我看下这个告警是不是已经恢复了"}]
        }
      ]

      assert ProactiveOwnerContext.effective_locale(history, "en") == "zh-CN"
    end

    test "follows English when owner's latest typed Home message is Latin script despite Chinese UI locale" do
      history = [
        %{
          "kind" => "message",
          "actor_type" => "user",
          "content" => [%{"type" => "text", "text" => "先按原计划推进"}]
        },
        %{
          "kind" => "message",
          "actor_type" => "user",
          "content" => [%{"type" => "text", "text" => "Please summarize the Q4 renewal thread"}]
        }
      ]

      assert ProactiveOwnerContext.effective_locale(history, "zh-CN") == "en"
    end

    test "ignores assistant/system messages, pure URLs, pure symbols, and card actions, falling back to UI locale" do
      history_only_non_typed = [
        %{
          "kind" => "message",
          "actor_type" => "agent",
          "content" => [%{"type" => "text", "text" => "这是一条助手消息"}]
        },
        %{
          "kind" => "system",
          "actor_type" => "user",
          "content" => [%{"type" => "text", "text" => "系统事件"}]
        },
        %{
          "kind" => "message",
          "actor_type" => "user",
          "metadata" => %{"card_action" => "dismiss"},
          "content" => [%{"type" => "text", "text" => "关闭卡片"}]
        },
        %{
          "kind" => "message",
          "actor_type" => "user",
          "content" => [%{"type" => "text", "text" => "https://github.com/acme/console/pull/101"}]
        },
        %{
          "kind" => "message",
          "actor_type" => "user",
          "content" => [%{"type" => "text", "text" => "👍 12345 !!!"}]
        }
      ]

      assert ProactiveOwnerContext.effective_locale(history_only_non_typed, "en") == "en"
      assert ProactiveOwnerContext.effective_locale([], "zh-CN") == "zh-CN"
      assert ProactiveOwnerContext.effective_locale(nil, "en") == "en"
    end

    test "skips trailing pure-URL user message and uses the earlier typed user message" do
      history = [
        %{
          "kind" => "message",
          "actor_type" => "user",
          "content" => [%{"type" => "text", "text" => "帮我盯一下这个工单"}]
        },
        %{
          "kind" => "message",
          "actor_type" => "user",
          "content" => [%{"type" => "text", "text" => "https://github.com/acme/app/issues/42"}]
        }
      ]

      assert ProactiveOwnerContext.effective_locale(history, "en") == "zh-CN"
    end

    test "skips real card click/dismiss question_answer messages and returns earlier typed Chinese" do
      history = [
        %{
          "kind" => "message",
          "actor_type" => "user",
          "content" => [%{"type" => "text", "text" => "今天帮我跟进下账单告警"}]
        },
        %{
          "kind" => "message",
          "actor_type" => "user",
          "content" => [
            %{
              "type" => "question_answer",
              "question_message_id" => "msg_q_1",
              "choice_ids" => ["dismiss"]
            },
            %{"type" => "text", "text" => "Got it, not needed"}
          ]
        },
        %{
          "kind" => "message",
          "actor_type" => "user",
          "metadata" => %{"silent_question_answer" => true},
          "content" => [%{"type" => "text", "text" => "Dismissed"}]
        },
        %{
          "kind" => "message",
          "actor_type" => "user",
          "request_identity" => "client_request:question-answer:msg_q_2",
          "content" => [%{"type" => "text", "text" => "Looks good, skip"}]
        }
      ]

      assert ProactiveOwnerContext.effective_locale(history, "en") == "zh-CN"
    end

    test "falls back on Japanese kana, Korean Hangul with Latin acronyms, bare code lines, and non-ASCII URLs; detects space-separated Chinese after URLs" do
      ja_history = [
        %{
          "kind" => "message",
          "actor_type" => "user",
          "content" => [%{"type" => "text", "text" => "本日のデプロイ状況を確認してください"}]
        }
      ]

      assert ProactiveOwnerContext.effective_locale(ja_history, "ja") == "ja"

      ko_history = [
        %{
          "kind" => "message",
          "actor_type" => "user",
          "content" => [%{"type" => "text", "text" => "PR 리뷰 부탁드립니다"}]
        }
      ]

      assert ProactiveOwnerContext.effective_locale(ko_history, "ko") == "ko"

      code_only_history = [
        %{
          "kind" => "message",
          "actor_type" => "user",
          "content" => [
            %{"type" => "text", "text" => "```elixir\ndef check_status, do: :ok\n```"}
          ]
        },
        %{
          "kind" => "message",
          "actor_type" => "user",
          "content" => [%{"type" => "text", "text" => "`git status --short`"}]
        },
        %{
          "kind" => "message",
          "actor_type" => "user",
          "content" => [%{"type" => "text", "text" => "const x = 1"}]
        },
        %{
          "kind" => "message",
          "actor_type" => "user",
          "content" => [%{"type" => "text", "text" => "import Foo.Bar"}]
        },
        %{
          "kind" => "message",
          "actor_type" => "user",
          "content" => [%{"type" => "text", "text" => "let foo = bar()\ndef baz(x)"}]
        }
      ]

      assert ProactiveOwnerContext.effective_locale(code_only_history, "zh-CN") == "zh-CN"

      natural_import_history = [
        %{
          "kind" => "message",
          "actor_type" => "user",
          "content" => [%{"type" => "text", "text" => "import my calendar"}]
        }
      ]

      assert ProactiveOwnerContext.effective_locale(natural_import_history, "zh-CN") == "en"

      non_ascii_url_only = [
        %{
          "kind" => "message",
          "actor_type" => "user",
          "content" => [%{"type" => "text", "text" => "https://example.com/中文"}]
        }
      ]

      assert ProactiveOwnerContext.effective_locale(non_ascii_url_only, "en") == "en"

      url_with_zh_punct = [
        %{
          "kind" => "message",
          "actor_type" => "user",
          "content" => [%{"type" => "text", "text" => "https://example.com，帮我总结"}]
        }
      ]

      assert ProactiveOwnerContext.effective_locale(url_with_zh_punct, "en") == "zh-CN"

      url_with_zh_note = [
        %{
          "kind" => "message",
          "actor_type" => "user",
          "content" => [%{"type" => "text", "text" => "https://example.com/1 请看一下"}]
        }
      ]

      assert ProactiveOwnerContext.effective_locale(url_with_zh_note, "en") == "zh-CN"
    end

    test "run_otp_fast_pass does not invoke lazy locale thunk when no OTP candidates exist" do
      test_pid = self()

      non_otp_matter = %{
        "id" => "m-non-otp",
        "toolkit" => "slack",
        "title" => "Weekly sync notes",
        "excerpt" => "Everything is on track for Friday."
      }

      lazy_locale = fn ->
        send(test_pid, :locale_thunk_called)
        "zh-CN"
      end

      assert {[], [^non_otp_matter]} =
               CommaWeb.ProactiveCheck.Pipeline.run_otp_fast_pass(
                 [non_otp_matter],
                 %{locale: lazy_locale},
                 %{decide: fn _, _, _ -> {:ok, %{}} end}
               )

      refute_received :locale_thunk_called
    end
  end

  describe "resolve_home_locale/5" do
    test "widens Home lookup to limit 60 when the latest 12 messages contain only proactive/system/card traffic" do
      test_pid = self()

      earlier_zh = %{
        "kind" => "message",
        "actor_type" => "user",
        "content" => [%{"type" => "text", "text" => "后面有事直接中文发我"}]
      }

      recent_12 =
        for i <- 1..10 do
          %{
            "kind" => "message",
            "actor_type" => "agent",
            "metadata" => %{"proactive_direct" => true},
            "content" => [%{"type" => "text", "text" => "Automated proactive alert #{i}"}]
          }
        end ++
          [
            %{
              "kind" => "message",
              "actor_type" => "user",
              "metadata" => %{"silent_question_answer" => true},
              "content" => [
                %{"type" => "question_answer", "choice_ids" => ["dismiss"]},
                %{"type" => "text", "text" => "Got it, not needed"}
              ]
            },
            %{
              "kind" => "message",
              "actor_type" => "user",
              "metadata" => %{"context_only" => true},
              "content" => [%{"type" => "text", "text" => "Context event"}]
            }
          ]

      page_fn = fn group_id, home, opts ->
        send(test_pid, {:wider_page_lookup, group_id, home, opts})
        {:ok, %{"messages" => [earlier_zh | recent_12]}}
      end

      assert ProactiveOwnerContext.resolve_home_locale(
               "grp_1",
               "cnv_home_1",
               recent_12,
               "en",
               page_fn: page_fn
             ) == "zh-CN"

      assert_received {:wider_page_lookup, "grp_1", "cnv_home_1", [limit: 60]}
    end

    test "does not issue wider lookup when the short history already contains a typed owner message" do
      test_pid = self()

      short_history = [
        %{
          "kind" => "message",
          "actor_type" => "user",
          "content" => [%{"type" => "text", "text" => "先按中文通知我"}]
        }
      ]

      page_fn = fn _group_id, _home, _opts ->
        send(test_pid, :unexpected_wider_lookup)
        {:ok, %{"messages" => []}}
      end

      assert ProactiveOwnerContext.resolve_home_locale(
               "grp_1",
               "cnv_home_1",
               short_history,
               "en",
               page_fn: page_fn
             ) == "zh-CN"

      refute_received :unexpected_wider_lookup
    end
  end

  describe "pipeline and renderer locale propagation" do
    test "to_pipeline_ctx/2 computes locale from Home history and falls back to owner_ctx.locale" do
      owner_ctx = %ProactiveOwnerContext{locale: "en", timezone: "Asia/Shanghai"}

      zh_history = [
        %{
          "kind" => "message",
          "actor_type" => "user",
          "content" => [%{"type" => "text", "text" => "用中文回复我就好"}]
        }
      ]

      assert %{locale: "zh-CN"} = ProactiveOwnerContext.to_pipeline_ctx(owner_ctx, zh_history)
      assert %{locale: "en"} = ProactiveOwnerContext.to_pipeline_ctx(owner_ctx, [])
    end

    test "ProactiveDirectHome.build/1 uses history-inferred locale when explicit locale is absent" do
      history = [
        %{
          "kind" => "message",
          "actor_type" => "user",
          "content" => [%{"type" => "text", "text" => "后面有事直接中文发我"}]
        }
      ]

      payload =
        ProactiveDirectHome.build(%{
          home: "cnv_home_1",
          item: %{
            "url" => "https://acme.slack.com/archives/C1/p1",
            "title" => "Billing alert",
            "toolkit" => "slack",
            "pool" => "ordinary",
            "decision" => "interrupt",
            "role" => "act"
          },
          message: "账单余额不足，需要充值。",
          evidence: %{},
          profile: %{timezone: "Asia/Shanghai", locale: "en"},
          history: history,
          read_recipe: nil,
          channel: "#billing",
          continues: nil,
          snapshot_tail_seq: 10
        })

      assert get_in(payload, ["metadata", "proactive_locale"]) == "zh-CN"
      assert get_in(payload, ["router_context", "locale"]) == "zh-CN"
    end

    test "RecommendationRenderer.attention_messages respects passed locale override" do
      now = ~U[2026-12-22 02:00:00Z]
      input = %{"candidates" => [%{"id" => "c1", "title" => "Alert"}]}

      [zh_sys, %{role: "user", content: zh_prefix}, %{role: "user", runtime_trailing: true}] =
        RecommendationRenderer.attention_messages(input, "zh-CN", "Asia/Shanghai", now)

      [en_sys, %{role: "user", content: en_prefix}, %{role: "user", runtime_trailing: true}] =
        RecommendationRenderer.attention_messages(input, "en", "Asia/Shanghai", now)

      assert Jason.decode!(zh_prefix)["outputLanguage"] == "zh-CN"
      assert Jason.decode!(en_prefix)["outputLanguage"] == "en"
      refute zh_sys.content == en_sys.content
    end
  end
end
