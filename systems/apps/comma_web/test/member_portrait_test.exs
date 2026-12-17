defmodule CommaWeb.MemberPortraitTest do
  use ExUnit.Case, async: true

  alias CommaWeb.MemberPortrait

  test "feedback_signals captures persisted and verified transcript card dismissals sorted newest-first" do
    now_ms = 1_795_000_000_000
    owner = "usr-owner"
    profile = %Comma.Data.RecommendationProfile{user_id: owner}

    mail_interactions = %{
      "slack:card-2" => %{
        "owner_id" => owner,
        "automatic" => true,
        "account_id" => "slack",
        "home_message_id" => "msg-agent-2",
        "subject" => "Office snack survey",
        "channel" => "random",
        "source_url" => "https://acme.slack.com/archives/C2/p2",
        "state" => "active",
        "changed_at" => now_ms - 20_000
      },
      "slack:card-3" => %{
        "owner_id" => owner,
        "automatic" => true,
        "account_id" => "slack",
        "home_message_id" => "msg-agent-3",
        "subject" => "Team lunch poll",
        "channel" => "random",
        "source_url" => "https://acme.slack.com/archives/C3/p3",
        "state" => "active",
        "changed_at" => now_ms - 30_000
      },
      "slack:persisted-new" => %{
        "owner_id" => owner,
        "automatic" => true,
        "account_id" => "slack",
        "subject" => "Scrolled-off vendor webinar",
        "channel" => "events",
        "source_url" => "https://acme.slack.com/archives/C6/p6",
        "state" => "handled",
        "resolution" => %{"dismissed" => true, "kind" => "card_dismissed"},
        "changed_at" => now_ms
      },
      # Rolling-deploy compaction by an older node strips `dismissed` while keeping `kind`.
      "slack:persisted-compact-kind" => %{
        "owner_id" => owner,
        "automatic" => true,
        "account_id" => "slack",
        "subject" => "Legacy compacted newsletter",
        "channel" => "marketing",
        "source_url" => "https://acme.slack.com/archives/C8/p8",
        "state" => "handled",
        "resolution" => %{"kind" => "card_skipped"},
        "changed_at" => now_ms - 5_000
      }
    }

    card_msg = fn id, skip_behavior ->
      %{
        "message_id" => id,
        "kind" => "message",
        "actor_type" => "agent",
        "content" => [
          %{
            "type" => "question",
            "prompt" => "Follow up?",
            "skip_behavior" => skip_behavior,
            "choices" => [
              %{"id" => "action_1", "label" => "Check it"},
              %{"id" => "dismiss", "label" => "Dismiss", "action" => "close"}
            ]
          }
        ]
      }
    end

    answer_msg = fn id, qid, text, answer ->
      %{
        "message_id" => id,
        "kind" => "message",
        "actor_type" => "user",
        "user_id" => owner,
        "owner_comma_interaction_v1" => true,
        "reply_to_message_id" => qid,
        "metadata" => %{"message_type" => "text"},
        "content" => [
          %{"type" => "text", "text" => text},
          Map.put(answer, "type", "question_answer")
        ]
      }
    end

    # Preloaded scrolled-off question (msg-agent-2) before user reply still classifies close choice.
    messages = [
      card_msg.("msg-agent-2", "dismiss"),
      card_msg.("msg-agent-3", "dismiss"),
      answer_msg.("u-2", "msg-agent-2", "Dismiss", %{
        "question_message_id" => "msg-agent-2",
        "choice_ids" => ["dismiss"]
      }),
      answer_msg.("u-3", "msg-agent-3", "Skipped", %{
        "question_message_id" => "msg-agent-3",
        "choice_ids" => [],
        "skipped" => true
      }),
      %{
        "message_id" => "u-6",
        "kind" => "message",
        "actor_type" => "user",
        "user_id" => owner,
        "metadata" => %{"message_type" => "text"},
        "content" => [%{"type" => "text", "text" => "Focus on the core billing service"}]
      }
    ]

    signals = MemberPortrait.feedback_signals(profile, [], mail_interactions, messages, now_ms)
    subjects = Enum.map(signals, & &1["subject"])

    assert subjects == [
             "Scrolled-off vendor webinar",
             "Legacy compacted newsletter",
             "Office snack survey",
             "Team lunch poll"
           ]

    # Persisted dismissals survive empty Home history after transcript scroll.
    persisted_only = MemberPortrait.feedback_signals(profile, [], mail_interactions, [], now_ms)

    assert Enum.map(persisted_only, & &1["subject"]) == [
             "Scrolled-off vendor webinar",
             "Legacy compacted newsletter"
           ]

    # Nil profile / missing user_id fails closed for dismissed_card signals.
    assert MemberPortrait.feedback_signals(nil, [], mail_interactions, messages, now_ms) == []

    # Close-action and dismiss-skip replies are excluded from member_home_conversation.
    portrait_input = MemberPortrait.input([], messages, [], "peng", [], %{})
    texts = Enum.map(portrait_input["conversation"] || [], & &1["text"])
    assert texts == ["Focus on the core billing service"]
  end

  test "feedback_signals fails closed on untrusted, wrong-owner, restricted, missing-question, decide-skip, action, advice_closed, and irreversible cards" do
    now_ms = 1_795_000_000_000
    owner = "usr-owner"
    profile = %Comma.Data.RecommendationProfile{user_id: owner}

    mail_interactions = %{
      "slack:other-owner" => %{
        "owner_id" => "usr-other",
        "automatic" => true,
        "account_id" => "slack",
        "subject" => "Other owner dismissed",
        "source_url" => "https://acme.slack.com/archives/C1/p1",
        "state" => "handled",
        "resolution" => %{"dismissed" => true, "kind" => "card_dismissed"},
        "changed_at" => now_ms
      },
      "slack:irreversible" => %{
        "owner_id" => owner,
        "automatic" => true,
        "account_id" => "slack",
        "subject" => "Domain suspension warning",
        "source_url" => "https://acme.slack.com/archives/C2/p2",
        "state" => "handled",
        "assessment" => %{"reversible" => false},
        "resolution" => %{"dismissed" => true, "kind" => "card_skipped"},
        "changed_at" => now_ms
      },
      "slack:advice-closed" => %{
        "owner_id" => owner,
        "automatic" => true,
        "account_id" => "slack",
        "subject" => "Advice closed normally",
        "source_url" => "https://acme.slack.com/archives/C3/p3",
        "state" => "handled",
        "resolution" => %{"advice_closed" => true, "kind" => "card_dismissed"},
        "changed_at" => now_ms
      },
      "slack:untrusted" => %{
        "owner_id" => owner,
        "automatic" => true,
        "account_id" => "slack",
        "home_message_id" => "q-1",
        "subject" => "Untrusted close tap",
        "source_url" => "https://acme.slack.com/archives/C4/p4",
        "state" => "active",
        "changed_at" => now_ms
      },
      "slack:decide" => %{
        "owner_id" => owner,
        "automatic" => true,
        "account_id" => "slack",
        "home_message_id" => "q-decide",
        "subject" => "Design doc needs review",
        "source_url" => "https://acme.slack.com/archives/C5/p5",
        "state" => "active",
        "changed_at" => now_ms
      },
      "slack:action" => %{
        "owner_id" => owner,
        "automatic" => true,
        "account_id" => "slack",
        "home_message_id" => "q-action",
        "subject" => "Release deploy checklist",
        "source_url" => "https://acme.slack.com/archives/C6/p6",
        "state" => "active",
        "changed_at" => now_ms
      },
      "slack:missing-q" => %{
        "owner_id" => owner,
        "automatic" => true,
        "account_id" => "slack",
        "home_message_id" => "q-missing",
        "subject" => "Scrolled-off unknown skip",
        "source_url" => "https://acme.slack.com/archives/C7/p7",
        "state" => "active",
        "changed_at" => now_ms
      }
    }

    card = fn id, skip ->
      %{
        "message_id" => id,
        "kind" => "message",
        "actor_type" => "agent",
        "content" => [
          %{
            "type" => "question",
            "prompt" => "Follow up?",
            "skip_behavior" => skip,
            "choices" => [
              %{"id" => "action_1", "label" => "Check it"},
              %{"id" => "dismiss", "label" => "Dismiss", "action" => "close"}
            ]
          }
        ]
      }
    end

    messages = [
      card.("q-1", "dismiss"),
      # Missing owner_comma_interaction_v1
      %{
        "message_id" => "u-unstamped",
        "kind" => "message",
        "actor_type" => "user",
        "user_id" => owner,
        "reply_to_message_id" => "q-1",
        "metadata" => %{"message_type" => "text"},
        "content" => [
          %{
            "type" => "question_answer",
            "question_message_id" => "q-1",
            "choice_ids" => ["dismiss"]
          }
        ]
      },
      # Restricted session
      %{
        "message_id" => "u-restricted",
        "kind" => "message",
        "actor_type" => "user",
        "user_id" => owner,
        "owner_comma_interaction_v1" => true,
        "reply_to_message_id" => "q-1",
        "metadata" => %{"message_type" => "text", "restricted_session" => true},
        "content" => [
          %{
            "type" => "question_answer",
            "question_message_id" => "q-1",
            "choice_ids" => ["dismiss"]
          }
        ]
      },
      # Wrong user_id
      %{
        "message_id" => "u-wrong",
        "kind" => "message",
        "actor_type" => "user",
        "user_id" => "usr-other",
        "owner_comma_interaction_v1" => true,
        "reply_to_message_id" => "q-1",
        "metadata" => %{"message_type" => "text"},
        "content" => [
          %{
            "type" => "question_answer",
            "question_message_id" => "q-1",
            "choice_ids" => ["dismiss"]
          }
        ]
      },
      # Default decide-skip (must NOT produce dismissed_card; pure skip boilerplate is excluded from conversation)
      card.("q-decide", "decide"),
      %{
        "message_id" => "u-decide",
        "kind" => "message",
        "actor_type" => "user",
        "user_id" => owner,
        "owner_comma_interaction_v1" => true,
        "reply_to_message_id" => "q-decide",
        "metadata" => %{"message_type" => "text"},
        "content" => [
          %{"type" => "text", "text" => "Skipped"},
          %{
            "type" => "question_answer",
            "question_message_id" => "q-decide",
            "choice_ids" => [],
            "skipped" => true
          }
        ]
      },
      # Action choice tap (must NOT produce dismissed_card and must remain in conversation)
      card.("q-action", "dismiss"),
      %{
        "message_id" => "u-action",
        "kind" => "message",
        "actor_type" => "user",
        "user_id" => owner,
        "owner_comma_interaction_v1" => true,
        "reply_to_message_id" => "q-action",
        "metadata" => %{"message_type" => "text"},
        "content" => [
          %{"type" => "text", "text" => "Check it"},
          %{
            "type" => "question_answer",
            "question_message_id" => "q-action",
            "choice_ids" => ["action_1"]
          }
        ]
      },
      # Missing referenced question block (unknown skip must fail closed)
      %{
        "message_id" => "u-missing",
        "kind" => "message",
        "actor_type" => "user",
        "user_id" => owner,
        "owner_comma_interaction_v1" => true,
        "reply_to_message_id" => "q-missing",
        "metadata" => %{"message_type" => "text"},
        "content" => [
          %{
            "type" => "question_answer",
            "question_message_id" => "q-missing",
            "choice_ids" => [],
            "skipped" => true
          }
        ]
      }
    ]

    assert MemberPortrait.feedback_signals(profile, [], mail_interactions, messages, now_ms) == []

    portrait_input = MemberPortrait.input([], messages, [], "peng", [], %{})
    texts = Enum.map(portrait_input["conversation"] || [], & &1["text"])
    assert texts == ["Check it"]
  end

  test "targets exclude preference watch targets while keeping duty/ongoing and life decision targets" do
    statements = [
      %{
        "text" =>
          "关于你 · 职责: 负责核心网关维护 · 2026-12-01 · watch: #eng-ops, repo:acme/gateway, term:FalconGW"
      },
      %{
        "text" => "关于你 · 进行中: 比较杭州河昱雅颂府和同华玥府配售房 · 2026-12-01 · watch: term:河昱雅颂府, term:同华玥府"
      },
      %{
        "text" =>
          "关于你 · 偏好: 不要推送促销或闲聊频道 · 2026-12-01 · watch: #random-deals, repo:acme/promo, term:FlashDeal"
      },
      %{
        "text" => "关于你 · 不归你: 财务报销 · 2026-12-01 · watch: #finance, term:ExpenseBot"
      },
      %{
        "text" => "关于你 · 兴趣: 独立游戏折扣 · 2026-12-01 · watch: term:Silksong"
      }
    ]

    targets = MemberPortrait.targets(statements)
    assert targets["channels"] == ["eng-ops"]
    assert targets["repos"] == ["acme/gateway"]
    assert targets["work_terms"] == ["FalconGW", "河昱雅颂府", "同华玥府"]
    assert targets["terms"] == ["FalconGW", "河昱雅颂府", "同华玥府", "Silksong"]

    refute "random-deals" in targets["channels"]
    refute "acme/promo" in targets["repos"]
    refute "FlashDeal" in targets["work_terms"]
    refute "FlashDeal" in targets["terms"]
  end

  test "targets keep up to 8 watched GitHub repositories" do
    statements =
      for i <- 1..10 do
        %{"text" => "关于你 · 职责: 负责仓库 #{i} · 2026-12-01 · watch: repo:acme/repo-#{i}"}
      end

    assert MemberPortrait.targets(statements)["repos"] == for(i <- 1..8, do: "acme/repo-#{i}")
  end

  test "build downcases mixed-case Slack channel watch targets against the lowercased corpus" do
    today = ~D[2026-12-05]

    input = %{
      "activeChannels" => [%{"channel" => "#Eng-Ops"}],
      "ownMessages" => [
        %{
          "source" => "slack",
          "channel" => "Eng-Ops",
          "text" => "Deploying hotfix to production",
          "permalink" => "https://acme.slack.com/archives/C1/p1"
        }
      ]
    }

    answer = %{
      "entries" => [
        %{
          "kind" => "duty",
          "text" => "On-call for Eng-Ops deployments",
          "evidence" => ["https://acme.slack.com/archives/C1/p1"],
          "watch" => ["#Eng-Ops"]
        }
      ]
    }

    assert {:ok, [entry]} = MemberPortrait.build(answer, input, today)
    assert entry["watch"] == ["#eng-ops"]
  end

  test "build expires unconfirmed ongoing entries after 14 days while keeping duty for 60 days and permanent kinds" do
    today = ~D[2026-12-07]

    note = """
    <!-- comma:portrait -->
    - About you · ongoing: active sprint at day 14 · 2026-11-23
    - About you · ongoing: finished rollout at day 15 · 2026-11-22
    - About you · duty: owns gateway at day 30 · 2026-11-07
    - About you · duty: old duty at day 61 · 2026-10-07
    - About you · exclusion: payroll at day 90 · 2026-09-08
    - About you · preference: concise updates at day 90 · 2026-09-08
    - About you · interest: indie puzzle games at day 90 · 2026-09-08
    <!-- /comma:portrait -->
    """

    input = MemberPortrait.input([], [], MemberPortrait.statements(note), "peng")
    kept = fn kind, text -> %{"kind" => kind, "text" => text, "evidence" => ["previous"]} end

    assert {:ok, entries} =
             MemberPortrait.build(
               %{
                 "entries" => [
                   kept.("ongoing", "active sprint at day 14"),
                   kept.("ongoing", "finished rollout at day 15"),
                   kept.("duty", "owns gateway at day 30"),
                   kept.("duty", "old duty at day 61"),
                   kept.("exclusion", "payroll at day 90"),
                   kept.("preference", "concise updates at day 90"),
                   kept.("interest", "indie puzzle games at day 90")
                 ]
               },
               input,
               today
             )

    texts = Enum.map(entries, & &1["text"])
    assert "active sprint at day 14" in texts
    refute "finished rollout at day 15" in texts
    assert "owns gateway at day 30" in texts
    refute "old duty at day 61" in texts
    assert "payroll at day 90" in texts
    assert "concise updates at day 90" in texts
    assert "indie puzzle games at day 90" in texts
  end

  test "build preserves a concrete personal ongoing decision grounded in recent tasks without work context" do
    today = ~D[2026-12-08]

    input =
      MemberPortrait.input(
        [],
        [],
        [],
        "catsjuice",
        [],
        %{
          "tasks" => [
            %{
              "source" => "agent_task",
              "title" => "杭州河昱雅颂府和同华玥府，选哪个",
              "note" => "比较两个配售型保障房项目的地段、摇号周期和补件要求"
            }
          ]
        }
      )

    answer = %{
      "entries" => [
        %{
          "kind" => "ongoing",
          "text" => "比较杭州河昱雅颂府和同华玥府配售型保障房",
          "evidence" => ["tasks"],
          "watch" => ["term:河昱雅颂府", "term:同华玥府"]
        }
      ]
    }

    assert {:ok, [entry]} = MemberPortrait.build(answer, input, today)
    assert entry["kind"] == "ongoing"
    assert entry["watch"] == ["term:河昱雅颂府", "term:同华玥府"]
  end

  test "with_targets applies past minute 15, targets reserves slots for interest terms, and router_quiet requires Jev verification" do
    statements = [
      %{
        "text" =>
          "About you · duty: maintains alpha · 2026-12-01 · watch: #ops, term:AlphaOne, term:BetaTwo, term:GammaThree, term:DeltaFour, term:EpsilonFive"
      },
      %{
        "text" =>
          "About you · interest: 3D rigging · 2026-12-01 · watch: term:Live2D, term:NanoBanana"
      }
    ]

    targets = MemberPortrait.targets(statements)
    assert "Live2D" in targets["terms"]
    assert "NanoBanana" in targets["terms"]
    assert length(targets["terms"]) == 5

    # Minute 42 (outside the old <15 minute window) must still attach memberTargets.
    late_in_hour = ~U[2026-12-10 09:42:00Z]

    assert %{"memberTargets" => %{"channels" => ["ops"]}} =
             MemberPortrait.with_targets(%{"appId" => "slack"}, targets, late_in_hour)

    assert %{"memberTargets" => %{"terms" => terms}} =
             MemberPortrait.with_targets(%{"appId" => "gmail"}, targets, late_in_hour)

    assert "Live2D" in terms

    # router_quiet is unconditionally dropped at the feedback gate (even with a ctx)
    # so unseen Router overrides never feed back into permanent portrait exclusions.
    signals = [
      %{"signal" => "explicit_dismiss", "subject" => "Promo"},
      %{"signal" => "router_quiet", "subject" => "Real customer escalation"},
      %{"signal" => "ignored_automatic", "subject" => "Weekly digest"}
    ]

    filtered = MemberPortrait.filter_feedback_signals_with_jev(signals, nil)
    assert Enum.map(filtered, & &1["signal"]) == ["explicit_dismiss"]

    filtered_with_ctx = MemberPortrait.filter_feedback_signals_with_jev(signals, %{})
    refute Enum.any?(filtered_with_ctx, &(&1["signal"] == "router_quiet"))
  end

  test "feedback_signals protects direct work obligation links from Home-silence ignored_automatic muting" do
    now_ms = 10 * 24 * 60 * 60 * 1000
    old_ms = now_ms - 72 * 60 * 60 * 1000

    build_three = fn prefix, link ->
      Map.new(1..3, fn i ->
        {"#{prefix}-#{i}",
         %{
           "automatic" => true,
           "account_id" => "ca-gh",
           "state" => "active",
           "subject" => "Review PR ##{i}",
           "source_url" => "https://github.com/AFK-surf/#{prefix}/pull/#{i}",
           "decision" => %{"decision" => "notify"},
           "assessment" => %{"link" => link, "role" => "act"},
           "changed_at" => old_ms
         }}
      end)
    end

    interactions =
      build_three.("cue", "review_requested")
      |> Map.merge(build_three.("infra", "assigned"))
      |> Map.merge(build_three.("bot", "conversation"))

    signals = MemberPortrait.feedback_signals(nil, [], interactions, [], now_ms)
    buckets = Enum.map(signals, & &1["bucket"])

    refute "repo:AFK-surf/cue" in buckets
    refute "repo:AFK-surf/infra" in buckets
    assert "repo:AFK-surf/bot" in buckets
  end

  test "build binds watch targets strictly to each entry's own cited evidence and matching previous entry" do
    today = ~D[2026-12-14]

    input = %{
      "activeChannels" => [%{"channel" => "#eng-incidents"}],
      "ownMessages" => [
        %{
          "source" => "slack",
          "channel" => "eng-incidents",
          "text" => "Triaging P0 outage in #eng-incidents",
          "permalink" => "https://acme.slack.com/archives/CINC/p1"
        }
      ],
      "ownWork" => [
        %{
          "title" => "Fix gateway timeout",
          "url" => "https://github.com/AFK-surf/Cue/pull/7621"
        }
      ],
      "feedbackSignals" => [
        %{
          "signal" => "ignored_automatic",
          "bucket" => "#deploy-bot",
          "channel" => "#deploy-bot",
          "count" => 4,
          "samples" => ["Green staging deploy #99"]
        }
      ],
      "previous" => [
        %{
          "kind" => "duty",
          "text" => "Maintains gateway",
          "seen" => "2026-12-01",
          "watch" => ["#eng-gateway"]
        }
      ]
    }

    answer = %{
      "entries" => [
        # Exclusion citing only feedbackSignals can mute #deploy-bot,
        # but MUST NOT hijack uncited #eng-incidents or repo:AFK-surf/Cue.
        %{
          "kind" => "exclusion",
          "text" => "Skip automated green deploy pings",
          "evidence" => ["feedbackSignals"],
          "watch" => ["#deploy-bot", "#eng-incidents", "repo:AFK-surf/Cue"]
        },
        # Duty citing first-party active evidence cannot steal watches from
        # feedbackSignals or unrelated previous entries.
        %{
          "kind" => "duty",
          "text" => "Handles production incident triage",
          "evidence" => ["https://acme.slack.com/archives/CINC/p1"],
          "watch" => ["#eng-incidents", "#deploy-bot", "#eng-gateway"]
        },
        # Preserved previous entry keeps its own previous watch target.
        %{
          "kind" => "duty",
          "text" => "Maintains gateway",
          "evidence" => ["previous"],
          "watch" => ["#eng-gateway", "#deploy-bot"]
        }
      ]
    }

    assert {:ok, entries} = MemberPortrait.build(answer, input, today)
    by_text = Map.new(entries, &{&1["text"], &1})

    assert by_text["Skip automated green deploy pings"]["watch"] == ["#deploy-bot"]
    assert by_text["Handles production incident triage"]["watch"] == ["#eng-incidents"]
    assert by_text["Maintains gateway"]["watch"] == ["#eng-gateway"]
  end

  test "personal_signals_from_items excludes in_your_mail_folder while keeping replied_in_your_thread" do
    now = ~U[2026-12-15 10:00:00Z]

    item = fn id, rel ->
      %Comma.Data.MemberSourceItem{
        toolkit: "outlook",
        app: "Outlook",
        title: "Update #{id}",
        excerpt: "Note #{id}",
        url: "https://outlook.office.com/mail/#{id}",
        relationship: rel,
        facts: %{"messageTimestamp" => "2026-12-15T09:00:00Z"},
        provider_ids: %{"messageId" => id, "threadId" => "t-#{id}"},
        first_seen_at: now
      }
    end

    signals =
      MemberPortrait.personal_signals_from_items([
        item.("inbox", "your_recent_inbox_and_upcoming_events"),
        item.("folder", "in_your_mail_folder"),
        item.("reply", "replied_in_your_thread")
      ])

    assert Enum.sort(Enum.map(signals, & &1["title"])) == ["Update inbox", "Update reply"]
  end

  test "build rejects malformed entry shapes, sanitizes markers, caps 55 entries / 10 interests, and defaults max_tokens" do
    today = ~D[2026-12-17]
    input = MemberPortrait.input([], [], [%{"text" => "Existing fact"}], "peng")

    assert {:ok, []} = MemberPortrait.build(%{"entries" => []}, input, today)
    valid = %{"kind" => "duty", "text" => "Owns API", "evidence" => ["facts"]}

    for bad <- [
          "not-a-map",
          %{},
          %{"kind" => "duty", "text" => "   ", "evidence" => ["facts"]},
          %{"kind" => "duty", "text" => "<!-- /comma:portrait -->", "evidence" => ["facts"]},
          %{"kind" => "duty", "text" => "<!-- -->", "evidence" => ["facts"]},
          %{"kind" => "duty", "text" => "duty:", "evidence" => ["facts"]},
          %{"kind" => "unknown", "text" => "Owns API", "evidence" => ["facts"]},
          %{"kind" => "duty", "text" => "Owns API", "evidence" => []},
          %{"kind" => "duty", "text" => "Owns API", "evidence" => [""]},
          %{"kind" => "duty", "text" => "Owns API", "evidence" => ["   "]},
          %{"kind" => "duty", "text" => "Owns API", "evidence" => ["facts"], "watch" => "#ops"}
        ] do
      assert {:error, :invalid_portrait} =
               MemberPortrait.build(%{"entries" => [bad]}, input, today)

      assert {:error, :invalid_portrait} =
               MemberPortrait.build(%{"entries" => [valid, bad]}, input, today)
    end

    # Keeps up to 10 interests and strips reserved portrait comments from rendered lines.
    raw_interests =
      for i <- 1..12,
          do: %{
            "kind" => "interest",
            "text" => "Follows topic #{i} <!-- /comma:portrait -->",
            "evidence" => ["facts"]
          }

    assert {:ok, built} = MemberPortrait.build(%{"entries" => raw_interests}, input, today)
    assert length(built) == 10
    rendered = MemberPortrait.render_note("", built, "en")
    assert length(Regex.scan(~r/<!-- \/comma:portrait -->/, rendered)) == 1

    # max_tokens defaults to 16_384 when omitted, nil, or non-positive.
    for opts <- [%{}, %{"max_tokens" => nil}, %{"max_tokens" => 0}, %{"max_tokens" => -1}] do
      assert CommaWeb.RecommendationRenderer.portrait_options(opts, %{})["max_tokens"] == 16_384
    end

    assert CommaWeb.RecommendationRenderer.portrait_options(%{"max_tokens" => 24_000}, %{})[
             "max_tokens"
           ] == 24_000

    # view/1 expands to 9,216 bytes, keeping portrait entries before handwritten lines.
    long_line = "About you · duty: " <> String.duplicate("a", 81)
    assert byte_size(long_line) == 100
    viewed = MemberPortrait.view(List.duplicate(%{"text" => long_line}, 120))
    assert length(viewed) == 92
    assert Enum.sum(Enum.map(viewed, &byte_size/1)) <= 9_216

    assert MemberPortrait.timeout(%Oban.Job{}) == 150_000
  end
end
