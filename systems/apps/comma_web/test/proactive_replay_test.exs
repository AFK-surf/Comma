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

  test "a replayed deferral is a recheck before its due wake and a due wakeup after it" do
    test = self()
    next_at = DateTime.to_unix(~U[2026-12-22 09:00:00Z], :millisecond)
    due_at = DateTime.to_unix(~U[2026-12-22 14:00:00Z], :millisecond)

    entry = %{
      "toolkit" => "outlook",
      "app" => "Outlook",
      "url" => "https://outlook.office.com/mail/id/msg-held",
      "title" => "Contract needs a signature",
      "relationship" => "direct_email",
      "sender" => "ops@example.com",
      "ts" => "2026-12-22T00:30:00Z",
      "attention" => %{"outcome" => "deferred", "next_at" => next_at, "due_at" => due_at}
    }

    judge = fn messages ->
      %{"candidates" => [candidate]} = user_input(messages)
      send(test, {:wake, candidate["priorAttention"]["wakeReason"]})
      {:ok, Jason.encode!(screened(candidate["id"], nil))}
    end

    for {now, wake_reason} <- [
          {"2026-12-22T09:00:00Z", "budget_recheck"},
          {"2026-12-22T14:00:00Z", "due_wakeup"}
        ] do
      ProactiveReplay.run(
        %{
          "owner" => %{"user" => "U1", "team" => "T1"},
          "labels" => %{},
          "now" => now,
          "pending_since" => "2026-12-22T00:00:00Z",
          "scenarios" => [%{"name" => "held", "inject" => [entry]}]
        },
        judge
      )

      assert_received {:wake, ^wake_reason}
    end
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
    assert "in:#patrol-test after:2026-10-09" in queries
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
               "kind" => "ongoing",
               "text" =>
                 "testing Comma 1.0.4 Usage billing with cue.surf/comma.surf workspace rule"
             },
             %{
               "kind" => "duty",
               "text" => "maintains Medalsmith in motion-space/medalsmith",
               "watch" => ["repo:motion-space/medalsmith"]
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

    assert Enum.map(input["previous"], &{&1["kind"], &1["text"], &1["seen"]}) == [
             {"duty", "maintains PaymentsService", ~D[2026-11-10]},
             {"duty", "维护计费引擎", ~D[2026-11-15]},
             {"exclusion", "payroll approvals", ~D[2026-06-01]}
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
            }
          ]
        },
        input,
        ~D[2026-12-02]
      )

    assert {:error, :invalid_portrait} =
             MemberPortrait.build(
               %{
                 "entries" => [
                   %{"kind" => "duty", "text" => "duty: duty: ", "evidence" => ["home"]}
                 ]
               },
               input,
               ~D[2026-12-02]
             )

    # Priority order puts exclusions ahead of duties, newest duties first.
    assert Enum.map(entries, &{&1["kind"], &1["text"], &1["seen"]}) == [
             {"exclusion", "payroll approvals", ~D[2026-06-01]},
             {"duty", "owns BillingCLI", ~D[2026-12-02]},
             {"duty", "维护计费引擎", ~D[2026-11-15]},
             {"duty", "maintains PaymentsService", ~D[2026-11-10]}
           ]

    rendered = MemberPortrait.render_note(note, entries, "en")
    assert rendered =~ "- About you · duty: maintains PaymentsService · 2026-11-10"
    assert rendered =~ "- About you · duty: owns BillingCLI · 2026-12-02"
    refute rendered =~ "duty: duty:"
    refute rendered =~ "exclusion: exclusion:"
  end

  test "MemberPortrait enforces evidence-kind typing (personalSignals grounds interest only), word-boundary watch terms, deduplication, and priority capping at 55" do
    passive_input =
      MemberPortrait.input(
        [],
        [
          %{
            "kind" => "message",
            "actor_type" => "user",
            "metadata" => %{"message_type" => "text"},
            "content" => [
              %{"type" => "text", "text" => "FluxNote desktop-shell rescue plan #dev-ops"}
            ]
          }
        ],
        [],
        "linwei",
        [],
        %{
          "personalSignals" => [
            %{
              "app" => "Gmail",
              "title" => "Sentry daily error digest & Steam indie wishlist sale",
              "excerpt" => "Automated digest and Steam sale",
              "url" => "https://mail.google.com/mail/u/0/#inbox/passive1"
            }
          ]
        }
      )

    raw_entries =
      [
        %{
          "kind" => "duty",
          "text" => "Receives Sentry daily error digest",
          "evidence" => ["personalSignals", "https://mail.google.com/mail/u/0/#inbox/passive1"]
        },
        %{
          "kind" => "ongoing",
          "text" => "Monitors automated newsletter digests",
          "evidence" => ["personalSignals"]
        },
        %{
          "kind" => "alias",
          "text" => "Shared support@acme.dev inbox",
          "evidence" => ["personalSignals"]
        },
        %{
          "kind" => "interest",
          "text" => "Follows Steam indie wishlist sales",
          "evidence" => ["personalSignals"],
          "watch" => ["term:Steam"]
        },
        %{
          "kind" => "duty",
          "text" => "Owns desktop-shell stability",
          "evidence" => ["home"],
          "watch" => ["term:desktop-shell", "term:Cue"]
        },
        %{
          "kind" => "duty",
          "text" => "owns desktop-shell stability",
          "evidence" => ["home"],
          "watch" => ["term:FluxNote"]
        }
      ] ++
        for(
          i <- 1..50,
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
             MemberPortrait.build(%{"entries" => raw_entries}, passive_input, ~D[2026-12-02])

    assert length(built) == 55
    # Passive inbox signals cannot ground duty, ongoing, or alias entries, only interest.
    refute Enum.any?(built, &String.contains?(&1["text"], "Sentry"))
    refute Enum.any?(built, &String.contains?(&1["text"], "automated newsletter"))
    refute Enum.any?(built, &String.contains?(&1["text"], "support@acme.dev"))
    assert Enum.any?(built, &(&1["kind"] == "interest" and String.contains?(&1["text"], "Steam")))

    # Guards stay at the front in priority order so render_note byte truncation never drops them.
    assert Enum.take(Enum.map(built, & &1["kind"]), 2) == ["exclusion", "preference"]

    # Case-insensitive dedup merges watches, and ASCII word boundary rejects "Cue" from "rescue".
    deduped = Enum.filter(built, &(String.downcase(&1["text"]) == "owns desktop-shell stability"))
    assert [single] = deduped
    assert Enum.sort(single["watch"]) == ["term:FluxNote", "term:desktop-shell"]
  end

  test "MemberPortrait caps >55 entries keeping top 5 ongoing priorities and newest duties ahead of overflow ongoing and place" do
    alias CommaWeb.MemberPortrait

    older_statements =
      for i <- 1..40 do
        %{
          "text" => "关于你 · 进行中: 旧进行中事项 #{i} · 2026-11-2#{rem(i, 9) + 1} · watch: term:Project#{i}"
        }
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
        i <- 1..40,
        do: %{
          "kind" => "ongoing",
          "text" => "旧进行中事项 #{i}",
          "watch" => ["term:Project#{i}"],
          "evidence" => ["previous"]
        }
      ) ++
        for(
          i <- 1..20,
          do: %{"kind" => "place", "text" => "常驻频道 ##{i}", "evidence" => ["home"]}
        ) ++
        [
          %{"kind" => "duty", "text" => "核心桌面端发版负责人", "evidence" => ["home"]}
        ]

    assert {:ok, built} = MemberPortrait.build(%{"entries" => entries}, input, ~D[2026-12-02])
    assert length(built) == 55

    assert Enum.map(Enum.take(built, 5), & &1["text"]) ==
             Enum.map(1..5, &"旧进行中事项 #{&1}")

    assert Enum.at(built, 5)["text"] == "核心桌面端发版负责人"
  end

  test "paired flat-channel replay guards both false-nag on meeting_prep and false-close on unanswered mentions" do
    now_iso = "2026-12-07T02:38:00Z"

    kase = %{
      "name" => "flat_channel_paired_guard",
      "now" => now_iso,
      "pending_since" => "2026-12-06T00:00:00Z",
      "locale" => "zh-CN",
      "timezone" => "Asia/Shanghai",
      "owner" => %{
        "user" => "U0OWNER",
        "team" => "T0TEAM",
        "handle" => "peng",
        "mail" => "pengxiao@cue.surf"
      },
      "user_md" =>
        "<!-- comma:portrait -->\n- 关于你 · 职责: 负责浏览器运行时 · 2026-12-06\n<!-- /comma:portrait -->\n",
      "notebook" => """
      # Comma 记事本

      ## 你可能还没结的事（从你在 Slack 的发言里找的；已经结了或不归你，告诉我一声）

      - [把 Chromium base 传 R2](https://team.slack.com/archives/C0BEVT4QPC7/p1796548000000100) — 你答应的；对方：zanwei.guo；记录于 12-06

      ## 我对你的了解（存在精简工作区里，说错了请告诉我）

      - 关于你 · 职责: 负责浏览器运行时 · 2026-12-06
      """,
      "memory" => [
        %{
          "path" => "/memory/episodes/2026-10-28.md",
          "text" => "Cue Team stand-up: zanwei.guo@cue.surf reviewed October milestones."
        },
        %{
          "path" => "/memory/semantic/team.md",
          "text" => "zanwei.guo@cue.surf leads browser runtime integration."
        }
      ],
      "home" => [
        %{
          "from" => "agent",
          "created_at" => "2026-12-06T11:21:00Z",
          "text" => "昨天提醒：郭赞威让你传 R2 并回仓库地址"
        },
        %{
          "from" => "agent",
          "created_at" => "2026-12-07T02:00:00Z",
          "text" => "刚发的一条普通提醒"
        },
        %{
          "from" => "user",
          "created_at" => "2026-12-07T02:20:00Z",
          "text" => "准备开站会了"
        }
      ],
      "labels" => %{
        "standup" => "https://calendar.google.com/event?eid=standup",
        "flat_mention" => "https://team.slack.com/archives/C0BEVT4QPC7/p1796608000000100"
      },
      "slack" => %{
        "search" => [
          %{
            "query" => "<@U0OWNER> after:2026-11-30",
            "matches" => [
              %{
                "user" => "U0ZANWEI",
                "username" => "zanwei.guo",
                "ts" => "1796608000.000100",
                "channel" => %{"id" => "C0BEVT4QPC7", "name" => "browser-dm", "is_mpim" => true},
                "text" => "<@U0OWNER> 新包什么时候能验证？",
                "permalink" => "https://team.slack.com/archives/C0BEVT4QPC7/p1796608000000100"
              }
            ]
          },
          %{
            "query" => "to:me after:2026-11-30",
            "matches" => [
              %{
                "user" => "U0ZANWEI",
                "username" => "zanwei.guo",
                "ts" => "1796608000.000100",
                "channel" => %{"id" => "C0BEVT4QPC7", "name" => "browser-dm", "is_mpim" => true},
                "text" => "<@U0OWNER> 新包什么时候能验证？",
                "permalink" => "https://team.slack.com/archives/C0BEVT4QPC7/p1796608000000100"
              }
            ]
          },
          %{"query" => "is:thread with:<@U0OWNER> after:2026-11-30", "matches" => []},
          %{
            "query" => "from:<@U0OWNER> after:2026-11-30",
            "matches" => [
              %{
                "user" => "U0OWNER",
                "username" => "peng",
                "ts" => "1796608200.000200",
                "channel" => %{"id" => "C0BEVT4QPC7", "name" => "browser-dm", "is_mpim" => true},
                "text" => "哈哈",
                "permalink" => "https://team.slack.com/archives/C0BEVT4QPC7/p1796608200000200"
              }
            ]
          }
        ],
        "replies" => []
      },
      "calendar" => [
        %{
          "id" => "standup",
          "summary" => "Cue Team's Stand-up Meeting",
          "htmlLink" => "https://calendar.google.com/event?eid=standup",
          "start" => %{"dateTime" => "2026-12-07T03:00:00Z"},
          "end" => %{"dateTime" => "2026-12-07T03:30:00Z"},
          "attendees" => ["pengxiao@cue.surf", "zanwei.guo@cue.surf"]
        }
      ],
      "scenarios" => [
        %{
          "name" => "meeting_prep_no_stale_false_nag",
          "only" => [],
          "only_slack" => [],
          "only_calendar" => ["standup"],
          "expect" => %{"not_routed" => ["standup"]}
        },
        %{
          "name" => "flat_mention_not_false_closed_by_small_talk",
          "only" => [],
          "only_calendar" => [],
          "only_slack" => ["flat_mention"],
          "expect" => %{
            "collected_any" => ["flat_mention"],
            "routed_any" => ["flat_mention"],
            "decision_any" => ["interrupt"]
          }
        }
      ]
    }

    seen_inputs = Agent.start_link(fn -> %{} end) |> elem(1)

    judge = fn messages ->
      payload = user_input(messages)
      [candidate] = payload["candidates"]
      Agent.update(seen_inputs, &Map.put(&1, candidate["id"], payload))

      if String.starts_with?(candidate["id"], "mp:") do
        {:ok, Jason.encode!(screened(candidate["id"], nil))}
      else
        {:ok, Jason.encode!(screened(candidate["id"], "interrupt"))}
      end
    end

    [prep_report, mention_report] = ProactiveReplay.run(kase, judge)

    assert Enum.all?(prep_report["checks"], & &1["pass"])
    assert Enum.all?(mention_report["checks"], & &1["pass"])

    inputs = Agent.get(seen_inputs, & &1)
    {_, prep_input} = Enum.find(inputs, fn {id, _} -> String.starts_with?(id, "mp:") end)

    # meeting_prep retains open_threads as unverified clues to verify before asserting
    # unfinished status, while still excluding 40-day episodes, 15h-old reminders, and
    # Comma agent self-echo.
    assert prep_input["notebook"] =~ "把 Chromium base 传 R2"
    assert prep_input["notebook"] =~ "负责浏览器运行时"

    assert prep_input["conversation"] == [
             %{"from" => "member", "text" => "准备开站会了", "sentAt" => "2026-12-07T02:20:00Z"}
           ]

    related = prep_input["relatedContext"] || []
    assert Enum.any?(related, &(&1["path"] == "/memory/semantic/team.md"))
    refute Enum.any?(related, &String.starts_with?(&1["path"] || "", "/memory/episodes/"))
  end

  test "life obligations with real deadlines are routed while real-estate ads and promos stay quiet" do
    kase =
      "fixtures/proactive_replay/life_obligations_2026_12_08.json"
      |> Path.expand(__DIR__)
      |> ProactiveReplay.load!()

    judge = fn messages ->
      %{"candidates" => [candidate]} = user_input(messages)
      encoded = Jason.encode!(candidate)

      answer =
        cond do
          encoded =~ "河昱雅颂府" and encoded =~ "补件" ->
            %{
              "id" => candidate["id"],
              "role" => "act",
              "link" => "named",
              "cost" => "逾期未补件视为放弃本批配售资格",
              "due" => "2026-12-10T09:00:00Z",
              "reversible" => false,
              "decision" => "interrupt",
              "reason" => "Housing application supplement is due Dec 10 17:00 CST.",
              "message" => "河昱雅颂府配售申请需在 12 月 10 日 17:00 前补交社保明细，逾期视同放弃。"
            }

          encoded =~ "JP-88412" ->
            %{
              "id" => candidate["id"],
              "role" => "act",
              "link" => "named",
              "cost" => "Visa biometric slot and booking fee forfeited",
              "due" => "2026-12-08T10:00:00Z",
              "reversible" => false,
              "decision" => "interrupt",
              "reason" => "Visa biometric appointment was moved to tomorrow.",
              "message" => "日本签证录指纹改到明天 10:00，需今天 18:00 前确认或改期。"
            }

          encoded =~ "INS-2026-901" ->
            %{
              "id" => candidate["id"],
              "role" => "act",
              "link" => "account",
              "cost" => "医疗险保单宽限期截止后失效",
              "due" => "2026-12-10T15:59:00Z",
              "reversible" => false,
              "decision" => "interrupt",
              "reason" => "Medical insurance grace period ends in 2 days.",
              "message" => "家庭百万医疗险续保扣款失败，宽限期 12 月 10 日截止。"
            }

          encoded =~ "春季入学名额确认" ->
            %{
              "id" => candidate["id"],
              "role" => "act",
              "link" => "named",
              "cost" => "逾期未确认将顺延给候补家庭",
              "due" => "2026-12-09T09:00:00Z",
              "reversible" => false,
              "decision" => "interrupt",
              "reason" => "School enrollment seat confirmation closes Dec 9 17:00 CST.",
              "message" => "春季入学名额需在 12 月 9 日 17:00 前确认并上传户口本。"
            }

          true ->
            screened(candidate["id"], nil)
        end

      {:ok, Jason.encode!(answer)}
    end

    [housing, multi, promos] = ProactiveReplay.run(kase, judge)

    assert Enum.all?(housing["checks"], & &1["pass"])
    assert Enum.all?(multi["checks"], & &1["pass"])
    assert Enum.all?(promos["checks"], & &1["pass"])

    housing_outcomes = Map.new(housing["judgment"]["screened"], &{&1["url"], &1["outcome"]})
    assert housing_outcomes["housing_supplement"] == "routed"
    assert housing_outcomes["property_ad"] == "quiet"
    assert housing_outcomes["city_newsletter"] == "quiet"

    multi_outcomes = Map.new(multi["judgment"]["screened"], &{&1["url"], &1["outcome"]})
    assert multi_outcomes["visa_appointment"] == "routed"
    assert multi_outcomes["insurance_cutoff"] == "routed"
    assert multi_outcomes["school_confirm"] == "routed"
    assert multi_outcomes["airline_sale"] == "quiet"

    assert %{"outcome" => "quiet", "decision" => "briefing"} = promos["judgment"]
    assert Enum.all?(promos["judgment"]["screened"], &(&1["outcome"] == "quiet"))
  end

  defp scenarios(kase, names),
    do: Map.update!(kase, "scenarios", fn all -> Enum.filter(all, &(&1["name"] in names)) end)

  defp user_input(messages) do
    messages
    |> Enum.filter(&(&1.role == "user"))
    |> Enum.reduce(%{}, fn %{content: content}, acc ->
      Map.merge(acc, Jason.decode!(content))
    end)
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
