defmodule CommaWeb.ProactiveReplayTest do
  use ExUnit.Case, async: true

  alias CommaWeb.{MemberPortrait, ProactiveReplay}

  @case_path Path.expand("fixtures/proactive_replay/patrol_token_2026_10_11.json", __DIR__)

  setup do
    {:ok, kase: ProactiveReplay.load!(@case_path)}
  end

  test "judges the pending items the recorded Slack reads produce, with the production messages",
       %{kase: kase} do
    test = self()

    judge = fn messages ->
      %{"candidates" => [candidate]} = user_input(messages)
      send(test, {:judged, candidate})
      alert? = Jason.encode!(candidate) =~ "PATROL_CREDIT_TOKEN"
      {:ok, "Answer: " <> Jason.encode!(screened(candidate["id"], if(alert?, do: "ask")))}
    end

    [first, injected] =
      ProactiveReplay.run(
        scenarios(kase, ~w(first_collection_without_portrait judge_if_collected)),
        judge
      )

    # Without a portrait the first collection reads only direct relationships;
    # mentions older than the check window are not judged.
    assert "mention_share_logs" in first["collected"]
    assert first["pending"] == []
    assert first["judgment"] == %{"outcome" => "idle"}

    # The alert and the bot's reply in its thread are one matter, judged
    # through the newest message.
    assert ["owner_ask_1305z", "alert_1304z"] in injected["matters"]
    assert %{"outcome" => "routed", "url" => "owner_ask_1305z"} = injected["judgment"]

    # The screening reads what the matter's links say now, and the handoff
    # carries it.
    assert_received {:judged, %{"linked" => [_ | _]}}
    linked = injected["judgment"]["linked"]

    assert %{"kind" => "slack_thread", "replies" => 2} =
             Enum.find(linked, &(&1["kind"] == "slack_thread"))

    assert %{"conclusion" => "failure", "attempt" => 1} =
             Enum.find(linked, &(&1["kind"] == "github_actions_run"))
  end

  test "the portrait keeps only evidenced entries and reaches the judgment", %{kase: kase} do
    test = self()

    judge = fn messages ->
      case user_input(messages) do
        %{"ownMessages" => [own | _] = all} ->
          send(test, {:own, all})

          {:ok,
           Jason.encode!(%{
             "entries" => [
               %{
                 "kind" => "duty",
                 "text" => "renews the patrol token",
                 "evidence" => [own["permalink"]]
               },
               %{
                 "kind" => "duty",
                 "text" => "approves payroll",
                 "evidence" => ["https://example.com/made-up"]
               }
             ]
           })}

        %{"candidates" => [candidate]} = input ->
          send(test, {:member, input["member"]})
          alert? = Jason.encode!(candidate) =~ "patrol failed"
          {:ok, Jason.encode!(screened(candidate["id"], if(alert?, do: "interrupt")))}
      end
    end

    [scenario] = ProactiveReplay.run(scenarios(kase, ~w(judge_if_collected_with_portrait)), judge)

    # The owner's messages carry the start of the thread each answered.
    assert_received {:own, own}
    assert Enum.any?(own, &(&1["text"] == "换了 auth token 了" and &1["thread"] =~ "401"))

    # The entry lands in the portrait section of the Router's memory file,
    # dated, in the owner's language, before the file's other facts.
    assert [
             %{"text" => "关于你 · 职责: renews the patrol token · 2026-10-11"},
             %{"text" => "Prefers short replies in Chinese."}
           ] = scenario["portrait"]

    assert_received {:member,
                     [
                       "关于你 · 职责: renews the patrol token · 2026-10-11",
                       "Prefers short replies in Chinese."
                     ]}

    assert %{"outcome" => "routed", "decision" => "interrupt"} = scenario["judgment"]
  end

  test "the portrait's targets read where the owner's work is reported, filtered by rules",
       %{kase: kase} do
    test = self()

    judge = fn messages ->
      case user_input(messages) do
        %{"ownMessages" => [own | _]} ->
          watch = ["#patrol-test", "#made-up", "kw:payroll"]

          {:ok,
           Jason.encode!(%{
             "entries" => [
               %{
                 "kind" => "duty",
                 "text" => "renews the patrol token",
                 "evidence" => [own["permalink"]],
                 "watch" => watch
               }
             ]
           })}

        %{"candidates" => [candidate]} ->
          send(test, {:candidates, [candidate]})
          {:ok, Jason.encode!(screened(candidate["id"], nil))}
      end
    end

    [scenario] = ProactiveReplay.run(scenarios(kase, ~w(steady_state)), judge)
    queries = Enum.map(scenario["queries"], & &1["query"])

    # Only channels the input names survive; keywords are not targets.
    assert "in:#patrol-test after:2026-10-10" in queries
    refute Enum.any?(queries, &(is_binary(&1) and (&1 =~ "made-up" or &1 =~ "payroll")))

    # A thread counts once, by its latest message; chatter without a request,
    # a bot or the owner's terms stays out.
    assert "owner_ask_1305z" in scenario["pending"]
    refute "alert_1304z" in scenario["collected"]
    assert_received {:candidates, candidates}

    assert Enum.all?(
             candidates,
             &(&1["relationship"] == "posted_where_your_work_is")
           )
  end

  test "a portrait entry not confirmed for 60 days expires, except an exclusion" do
    note = """
    # User

    - Prefers short replies.

    <!-- comma:portrait: Comma keeps this section from your own messages; tell your Router to change it -->
    - 关于你 · 职责: renews the patrol token · 2026-08-01
    - 关于你 · 不归你: payroll approvals · 2026-06-01
    - 关于你 · 常在: patrol-test · 2026-10-01
    <!-- /comma:portrait -->

    - Lives in Shanghai.
    """

    input = MemberPortrait.input([], [], MemberPortrait.statements(note), "kai")
    assert input["facts"] == ["Prefers short replies.", "Lives in Shanghai."]

    kept = fn kind, text -> %{"kind" => kind, "text" => text, "evidence" => ["previous"]} end

    {:ok, entries} =
      MemberPortrait.build(
        %{
          "entries" => [
            kept.("duty", "renews the patrol token"),
            kept.("exclusion", "payroll approvals"),
            kept.("place", "patrol-test"),
            kept.("ongoing", "a reworded entry nobody confirmed")
          ]
        },
        input,
        ~D[2026-10-12]
      )

    assert Enum.map(entries, &{&1["text"], &1["seen"]}) == [
             {"payroll approvals", ~D[2026-06-01]},
             {"patrol-test", ~D[2026-10-01]}
           ]

    # The refresh replaces only the portrait section.
    assert Enum.map(
             MemberPortrait.statements(MemberPortrait.render_note(note, entries, "zh-CN")),
             & &1["text"]
           ) ==
             [
               "关于你 · 不归你: payroll approvals · 2026-06-01",
               "关于你 · 常在: patrol-test · 2026-10-01",
               "Prefers short replies.",
               "Lives in Shanghai."
             ]
  end

  test "personal mail is judged from its text, and the server keeps the screening's decision" do
    kase =
      "fixtures/proactive_replay/personal_mail_2026_10_13.json"
      |> Path.expand(__DIR__)
      |> ProactiveReplay.load!()

    # The deadline and the loss are past the 255-character preview.
    judge = fn messages ->
      %{"candidates" => [candidate]} = user_input(messages)

      answer =
        if Jason.encode!(candidate) =~ "within the next 3 days" do
          %{
            "id" => candidate["id"],
            "role" => "act",
            "link" => "account",
            "cost" => "LastPass deletes the account and its vault",
            "due" => "2026-10-16T02:00:44Z",
            "reversible" => false,
            "decision" => "interrupt",
            "reason" => "The account is deleted in three days unless you sign in.",
            "message" => "LastPass 3 天后会永久删除你的账号。要我提醒你登录吗？"
          }
        else
          # A cost the server would once have raised to high stays briefing.
          Map.merge(screened(candidate["id"], nil), %{
            "cost" => "A coupon expires",
            "due" => "2026-10-14T00:00:00Z"
          })
        end

      {:ok, Jason.encode!(answer)}
    end

    [lastpass, nothing] =
      ProactiveReplay.run(scenarios(kase, ~w(lastpass_among_noise nothing_to_lose)), judge)

    assert %{
             "outcome" => "routed",
             "url" => "lastpass_final",
             "decision" => "interrupt",
             "assessment" => %{"reversible" => false, "due" => "2026-10-16T02:00:44Z"}
           } = lastpass["judgment"]

    assert Enum.all?(lastpass["checks"], & &1["pass"])
    assert %{"outcome" => "quiet", "decision" => "briefing"} = nothing["judgment"]
    assert Enum.all?(nothing["judgment"]["screened"], &(&1["outcome"] == "quiet"))
    assert Enum.all?(nothing["checks"], & &1["pass"])
  end

  test "an owner's preference stays in the portrait like an exclusion" do
    note = """
    <!-- comma:portrait: Comma keeps this section from your own messages; tell your Router to change it -->
    - 关于你 · 偏好: always tell me before an account is deleted · 2026-06-01
    - 关于你 · 进行中: the spring launch · 2026-06-01
    <!-- /comma:portrait -->
    """

    input = MemberPortrait.input([], [], MemberPortrait.statements(note), "kai")
    kept = fn kind, text -> %{"kind" => kind, "text" => text, "evidence" => ["previous"]} end

    {:ok, entries} =
      MemberPortrait.build(
        %{
          "entries" => [
            kept.("preference", "always tell me before an account is deleted"),
            kept.("ongoing", "the spring launch")
          ]
        },
        input,
        ~D[2026-10-12]
      )

    assert Enum.map(entries, & &1["text"]) == ["always tell me before an account is deleted"]
  end

  test "portrait builds grounded entries from Router memory and recent tasks without Slack" do
    input =
      MemberPortrait.input(
        [],
        [],
        [],
        "kai",
        [],
        %{
          "memory" => [
            %{
              "path" => "/memory/episodes/2026-11-24.md",
              "text" => "Maintains Medalsmith 3D medal app in repo motion-space/medalsmith."
            }
          ],
          "tasks" => [
            %{
              "source" => "station_task",
              "title" => "Comma 1.0.4 Usage billing sandbox testing",
              "note" => "Credits fulfill only for cue.surf or comma.surf workspace owners"
            }
          ]
        }
      )

    {:ok, entries} =
      MemberPortrait.build(
        %{
          "entries" => [
            %{
              "kind" => "duty",
              "text" => "maintains Medalsmith in motion-space/medalsmith",
              "evidence" => ["/memory/episodes/2026-11-24.md"],
              "watch" => ["repo:motion-space/medalsmith", "repo:made/up"]
            },
            %{
              "kind" => "ongoing",
              "text" =>
                "testing Comma 1.0.4 Usage billing with cue.surf/comma.surf workspace rule",
              "evidence" => ["tasks"]
            },
            %{
              "kind" => "duty",
              "text" => "ungrounded duty",
              "evidence" => ["home"]
            }
          ]
        },
        input,
        ~D[2026-11-25]
      )

    assert [
             %{
               "kind" => "duty",
               "text" => "maintains Medalsmith in motion-space/medalsmith",
               "watch" => ["repo:motion-space/medalsmith"]
             },
             %{
               "kind" => "ongoing",
               "text" =>
                 "testing Comma 1.0.4 Usage billing with cue.surf/comma.surf workspace rule"
             }
           ] = entries
  end

  test "portrait Home conversation excludes agent reminders and dismissed card replies" do
    agent_reminder = %{
      "kind" => "message",
      "actor_type" => "agent",
      "content" => [
        %{
          "type" => "text",
          "text" => "Teammate in #ops-alerts asked whether to add mainland relay nodes."
        }
      ]
    }

    dismissed_card = %{
      "kind" => "message",
      "actor_type" => "user",
      "content" => [
        %{"type" => "text", "text" => "Dismissed."},
        %{"type" => "question_answer", "question_message_id" => "q1", "skipped" => true}
      ]
    }

    skipped_card = %{
      "kind" => "message",
      "actor_type" => "user",
      "content" => [
        %{"type" => "text", "text" => "Skip this question. You decide."},
        %{"type" => "question_answer", "question_message_id" => "q2", "skipped" => true}
      ]
    }

    synthetic_user_msg = %{
      "kind" => "message",
      "actor_type" => "user",
      "metadata" => %{"message_type" => "recording_instruction"},
      "content" => [%{"type" => "text", "text" => "Auto-injected meeting recording prompt."}]
    }

    # Without substantive member Home messages, `conversation` is omitted and `"home"` is disallowed.
    noise_only_input =
      MemberPortrait.input(
        [],
        [agent_reminder, dismissed_card, skipped_card, synthetic_user_msg],
        [],
        "kai"
      )

    refute Map.has_key?(noise_only_input, "conversation")

    {:ok, entries_from_noise} =
      MemberPortrait.build(
        %{
          "entries" => [
            %{
              "kind" => "ongoing",
              "text" => "deciding whether to add mainland relay nodes",
              "evidence" => ["home"],
              "watch" => ["#ops-alerts"]
            }
          ]
        },
        noise_only_input,
        ~D[2026-12-02]
      )

    assert entries_from_noise == []

    # When the member also writes substantive Home messages, only their own messages enter
    # `conversation` and `corpus`; excluded agent reminders cannot ground watch targets.
    member_msg = %{
      "kind" => "message",
      "actor_type" => "user",
      "content" => [
        %{"type" => "text", "text" => "I maintain BillingEngine and follow #billing-core."}
      ]
    }

    mixed_input =
      MemberPortrait.input(
        [],
        [agent_reminder, dismissed_card, member_msg, skipped_card],
        [],
        "kai"
      )

    assert mixed_input["conversation"] == [
             %{"from" => "member", "text" => "I maintain BillingEngine and follow #billing-core."}
           ]

    {:ok, entries_from_mixed} =
      MemberPortrait.build(
        %{
          "entries" => [
            %{
              "kind" => "duty",
              "text" => "maintains BillingEngine",
              "evidence" => ["home"],
              "watch" => ["#billing-core", "#ops-alerts", "term:BillingEngine"]
            }
          ]
        },
        mixed_input,
        ~D[2026-12-02]
      )

    assert [
             %{
               "kind" => "duty",
               "text" => "maintains BillingEngine",
               "watch" => ["#billing-core", "term:BillingEngine"]
             }
           ] = entries_from_mixed
  end

  test "portrait build strips redundant kind prefixes, preserves dates, and heals stacked lines" do
    note = """
    <!-- comma:portrait: Comma keeps this section from your own messages; tell your Router to change it -->
    - About you · duty: duty: maintains PaymentsService · 2026-11-10
    - 关于你 · 职责: 职责：维护计费引擎 · 2026-11-15
    - About you · exclusion: payroll approvals · 2026-06-01
    <!-- /comma:portrait -->
    """

    input =
      MemberPortrait.input(
        [],
        [
          %{
            "kind" => "message",
            "actor_type" => "user",
            "content" => [%{"type" => "text", "text" => "I now own BillingCLI."}]
          }
        ],
        MemberPortrait.statements(note),
        "kai"
      )

    assert Enum.map(input["previous"], &{&1["text"], &1["seen"]}) == [
             {"duty: maintains PaymentsService", ~D[2026-11-10]},
             {"duty: 维护计费引擎", ~D[2026-11-15]},
             {"exclusion: payroll approvals", ~D[2026-06-01]}
           ]

    {:ok, entries} =
      MemberPortrait.build(
        %{
          "entries" => [
            %{
              "kind" => "duty",
              "text" => "duty: maintains PaymentsService",
              "evidence" => ["previous"]
            },
            %{
              "kind" => "duty",
              "text" => "职责：维护计费引擎",
              "evidence" => ["previous"]
            },
            %{
              "kind" => "exclusion",
              "text" => "About you · exclusion: exclusion: payroll approvals",
              "evidence" => ["previous"]
            },
            %{
              "kind" => "duty",
              "text" => "duty: owns BillingCLI",
              "evidence" => ["home"]
            },
            %{
              "kind" => "duty",
              "text" => "duty: duty: ",
              "evidence" => ["home"]
            }
          ]
        },
        input,
        ~D[2026-12-02]
      )

    assert Enum.map(entries, &{&1["kind"], &1["text"], &1["seen"]}) == [
             {"duty", "maintains PaymentsService", ~D[2026-11-10]},
             {"duty", "维护计费引擎", ~D[2026-11-15]},
             {"exclusion", "payroll approvals", ~D[2026-06-01]},
             {"duty", "owns BillingCLI", ~D[2026-12-02]}
           ]

    rendered = MemberPortrait.render_note(note, entries, "en")
    assert rendered =~ "- About you · duty: maintains PaymentsService · 2026-11-10"
    assert rendered =~ "- About you · duty: owns BillingCLI · 2026-12-02"
    refute rendered =~ "duty: duty:"
    refute rendered =~ "exclusion: exclusion:"
  end

  test "MemberPortrait strips legacy polluted aliases, passive-alert duties, double prefixes on view, deduplicates, and caps total entries at 14 while preserving guards" do
    legacy_note = """
    <!-- comma:portrait: Comma keeps this section from your own messages; tell your Router to change it -->
    - 关于你 · 职责: 职责：负责 desktop-shell Windows 客户端稳定性 · 2026-11-20
    - About you · alias: Shared inbox support@acme.dev · 2026-11-20
    - About you · alias: dependabot[bot] · 2026-11-20
    - About you · alias: Personal accounts linwei@acme.dev and GitHub linwei · 2026-11-20
    - About you · duty: Receives automated monitoring alerts and daily digests · 2026-11-20
    - 关于你 · 职责: 被动接收监控告警通知 · 2026-11-20
    - 关于你 · 不归你：财务报销审批 · 2026-11-01
    <!-- /comma:portrait -->
    """

    statements = MemberPortrait.statements(legacy_note)
    viewed = MemberPortrait.view(statements)

    assert Enum.any?(viewed, &(&1 == "关于你 · 职责: 负责 desktop-shell Windows 客户端稳定性 · 2026-11-20"))
    assert Enum.any?(viewed, &String.contains?(&1, "linwei@acme.dev"))
    assert Enum.any?(viewed, &(&1 == "关于你 · 不归你: 财务报销审批 · 2026-11-01"))
    refute Enum.any?(viewed, &String.contains?(&1, "职责: 职责"))
    refute Enum.any?(viewed, &String.contains?(&1, "support@acme.dev"))
    refute Enum.any?(viewed, &String.contains?(&1, "dependabot[bot]"))
    refute Enum.any?(viewed, &String.contains?(&1, "Receives automated monitoring alerts"))
    refute Enum.any?(viewed, &String.contains?(&1, "被动接收监控告警通知"))

    # Legacy polluted entries are stripped from input["previous"] so they cannot be copied forward.
    input = MemberPortrait.input([], [], statements, "linwei")
    prev_texts = Enum.map(input["previous"], & &1["text"])
    refute Enum.any?(prev_texts, &String.contains?(&1, "support@acme.dev"))
    refute Enum.any?(prev_texts, &String.contains?(&1, "dependabot[bot]"))
    refute Enum.any?(prev_texts, &String.contains?(&1, "Receives automated monitoring alerts"))
    assert Enum.any?(prev_texts, &String.contains?(&1, "desktop-shell"))

    # Build deduplicates and caps >14 entries while preserving exclusions and preferences.
    home_input =
      MemberPortrait.input(
        [],
        [
          %{
            "kind" => "message",
            "actor_type" => "user",
            "metadata" => %{"message_type" => "text"},
            "content" => [%{"type" => "text", "text" => "FluxNote desktop-shell #dev-ops"}]
          }
        ],
        [],
        "linwei"
      )

    raw_entries =
      [
        %{
          "kind" => "alias",
          "text" => "Shared ops@acme.dev mailbox",
          "evidence" => ["home"]
        },
        %{
          "kind" => "duty",
          "text" => "Receives automated nightly digest notifications",
          "evidence" => ["home"]
        },
        %{
          "kind" => "duty",
          "text" => "Owns desktop-shell stability",
          "evidence" => ["home"],
          "watch" => ["term:desktop-shell"]
        },
        %{
          "kind" => "duty",
          "text" => "owns desktop-shell stability",
          "evidence" => ["home"],
          "watch" => ["term:FluxNote"]
        }
      ] ++
        for(
          i <- 1..10,
          do: %{"kind" => "place", "text" => "Active in channel ##{i}", "evidence" => ["home"]}
        ) ++
        for(
          i <- 1..4,
          do: %{"kind" => "interest", "text" => "Follows hobby #{i}", "evidence" => ["home"]}
        ) ++
        [
          %{
            "kind" => "exclusion",
            "text" => "Payroll approvals are not mine",
            "evidence" => ["home"]
          },
          %{"kind" => "preference", "text" => "Route replies in Home", "evidence" => ["home"]}
        ]

    assert {:ok, built} =
             MemberPortrait.build(%{"entries" => raw_entries}, home_input, ~D[2026-12-02])

    assert length(built) == 14
    refute Enum.any?(built, &String.contains?(&1["text"], "ops@acme.dev"))
    refute Enum.any?(built, &String.contains?(&1["text"], "Receives automated"))

    assert Enum.any?(
             built,
             &(&1["kind"] == "exclusion" and &1["text"] == "Payroll approvals are not mine")
           )

    assert Enum.any?(
             built,
             &(&1["kind"] == "preference" and &1["text"] == "Route replies in Home")
           )

    deduped = Enum.filter(built, &(String.downcase(&1["text"]) == "owns desktop-shell stability"))
    assert [single] = deduped
    assert Enum.sort(single["watch"]) == ["term:FluxNote", "term:desktop-shell"]
  end

  test "MemberPortrait filters Chinese and English passive-alert summaries without dropping active duties, and caps work newest-duty-first" do
    alias CommaWeb.MemberPortrait

    legacy_note = """
    <!-- comma:portrait -->
    - 关于你 · 职责: 接收 Sentry 每日自动汇总邮件和每周异常趋势简报。 · 2026-11-18
    - 关于你 · 职责: 收到 GitHub Actions 夜间全量构建流水线通知邮件。 · 2026-11-15
    - 关于你 · 职责: 收到 PagerDuty 非值班抄送的测试环境磁盘水位日报。 · 2026-11-14
    - 关于你 · 职责: 收到 Datadog 每日早晨自动生成的延迟统计摘要邮件。 · 2026-11-17
    - 关于你 · 职责: 收到 Stripe 财务组自动抄送的月度对账单 PDF 汇总。 · 2026-11-19
    - 关于你 · 职责: 接收 Linear 每周一自动生成的全团队积压任务汇总。 · 2026-11-20
    - 关于你 · 职责: 收到 Cloudflare 每周流量统计简报邮件。 · 2026-11-23
    - About you · duty: CC'd on Datadog weekly digest reports · 2026-11-18
    - 关于你 · 职责: 负责处理线上 P0 告警和证书轮换 · 2026-12-01
    - 关于你 · 职责: 维护支付结算对账模块 · 2026-12-01
    - About you · duty: Owns on-call alert triage and incident response · 2026-12-01
    <!-- /comma:portrait -->
    """

    viewed = legacy_note |> MemberPortrait.statements() |> MemberPortrait.view()

    refute Enum.any?(viewed, &String.contains?(&1, "Sentry"))
    refute Enum.any?(viewed, &String.contains?(&1, "GitHub Actions"))
    refute Enum.any?(viewed, &String.contains?(&1, "PagerDuty"))
    refute Enum.any?(viewed, &String.contains?(&1, "Datadog"))
    refute Enum.any?(viewed, &String.contains?(&1, "Stripe"))
    refute Enum.any?(viewed, &String.contains?(&1, "Linear"))
    refute Enum.any?(viewed, &String.contains?(&1, "Cloudflare"))

    assert Enum.any?(viewed, &String.contains?(&1, "负责处理线上 P0 告警和证书轮换"))
    assert Enum.any?(viewed, &String.contains?(&1, "维护支付结算对账模块"))
    assert Enum.any?(viewed, &String.contains?(&1, "Owns on-call alert triage"))

    # When capping >14 entries, newer duty entries outrank older ongoing entries.
    older_statements =
      for i <- 1..10 do
        %{"text" => "关于你 · 进行中: 旧进行中事项 #{i} · 2026-11-0#{rem(i, 9) + 1}"}
      end

    input =
      MemberPortrait.input(
        [],
        [
          %{
            "kind" => "message",
            "actor_type" => "user",
            "metadata" => %{"message_type" => "text"},
            "content" => [%{"type" => "text", "text" => "核心桌面端发版负责人"}]
          }
        ],
        older_statements,
        "linwei"
      )

    entries =
      for(
        i <- 1..10,
        do: %{
          "kind" => "ongoing",
          "text" => "旧进行中事项 #{i}",
          "evidence" => ["previous"]
        }
      ) ++
        for(
          i <- 1..5,
          do: %{"kind" => "place", "text" => "常驻频道 ##{i}", "evidence" => ["home"]}
        ) ++
        [
          %{"kind" => "duty", "text" => "核心桌面端发版负责人", "evidence" => ["home"]}
        ]

    assert {:ok, built} = MemberPortrait.build(%{"entries" => entries}, input, ~D[2026-12-02])
    assert length(built) == 14
    assert Enum.any?(built, &(&1["text"] == "核心桌面端发版负责人"))
  end

  defp scenarios(kase, names),
    do: Map.update!(kase, "scenarios", fn all -> Enum.filter(all, &(&1["name"] in names)) end)

  defp user_input(messages) do
    [content] = for %{role: "user", content: content} <- messages, do: content
    Jason.decode!(content)
  end

  # One screened matter: the given decision with a message, or briefing.
  defp screened(id, nil),
    do: %{
      "id" => id,
      "role" => "reference",
      "link" => "named",
      "cost" => "",
      "due" => nil,
      "reversible" => true,
      "decision" => "briefing",
      "reason" => "Nothing to do now.",
      "message" => nil
    }

  defp screened(id, decision),
    do: %{
      "id" => id,
      "role" => "act",
      "link" => "named",
      "cost" => "巡检一直失败",
      "due" => nil,
      "reversible" => true,
      "decision" => decision,
      "reason" => "The patrol keeps failing.",
      "message" => "巡检挂了。要我看看吗？"
    }
end
