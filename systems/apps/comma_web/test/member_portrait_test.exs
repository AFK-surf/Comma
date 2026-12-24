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
          "public" => true,
          "direct" => false,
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
    - About you · ongoing: active sprint at day 14 · 2026-11-23 · watch: term:ActiveSprint
    - About you · ongoing: finished rollout at day 15 · 2026-11-22 · watch: term:FinishedRollout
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

  test "with_targets applies past minute 15, targets keeps all work terms alongside interest terms, and router_quiet requires Jev verification" do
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
    assert length(targets["work_terms"]) == 5
    assert length(targets["terms"]) == 7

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

  test "targets retains all 14 work terms without truncation or displacement by interest terms" do
    work_watch = Enum.map_join(1..14, ", ", &"term:WorkTerm#{&1}")

    statements = [
      %{"text" => "About you · duty: owns core services · 2026-12-01 · watch: #{work_watch}"},
      %{
        "text" =>
          "About you · interest: hardware hobbies · 2026-12-01 · watch: term:InterestOne, term:InterestTwo"
      },
      %{
        "text" => "About you · exclusion: muted promo · 2026-12-01 · watch: term:ExcludedTerm"
      }
    ]

    targets = MemberPortrait.targets(statements)
    expected_work = for i <- 1..14, do: "WorkTerm#{i}"

    assert targets["work_terms"] == expected_work
    assert targets["terms"] == expected_work ++ ["InterestOne", "InterestTwo"]
    refute "InterestOne" in targets["work_terms"]
    refute "ExcludedTerm" in targets["terms"]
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
           "home_message_id" => "msg-#{prefix}-#{i}",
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
          "public" => true,
          "direct" => false,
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

  test "delivery_engagement separates OTP from regular buckets, counts strong engagement receipts, and excludes quiet/agent/expired entries" do
    now_ms = 20 * 86_400_000
    old_72h = now_ms - 72 * 3_600_000
    recent_2h = now_ms - 2 * 3_600_000
    expired_15d = now_ms - 15 * 86_400_000

    interactions = %{
      "otp-copied" => %{
        "owner_id" => "u1",
        "automatic" => true,
        "account_id" => "ca-gmail",
        "pool" => "code",
        "state" => "active",
        "home_message_id" => "msg-otp-1",
        "subject" => "Login code 123456",
        "source_url" => "https://mail.google.com/mail/u/0/#inbox/otp1",
        "decision" => %{"decision" => "notify"},
        "assessment" => %{"code" => true, "link" => "account"},
        "changed_at" => recent_2h
      },
      "otp-unacted" => %{
        "owner_id" => "u1",
        "automatic" => true,
        "account_id" => "ca-gmail",
        "pool" => "code",
        "state" => "active",
        "home_message_id" => "msg-otp-2",
        "subject" => "Security code 654321",
        "source_url" => "https://mail.google.com/mail/u/0/#inbox/otp2",
        "decision" => %{"decision" => "notify"},
        "assessment" => %{"code" => true, "link" => "account"},
        "changed_at" => old_72h
      },
      "gh-link-opened" => %{
        "owner_id" => "u1",
        "automatic" => true,
        "account_id" => "ca-gh",
        "state" => "active",
        "home_message_id" => "msg-gh-1",
        "subject" => "Build failed #1",
        "source_url" => "https://github.com/AFK-surf/alpha/pull/1",
        "decision" => %{"decision" => "notify"},
        "assessment" => %{"link" => "authored"},
        "changed_at" => old_72h
      },
      "gh-home-replied" => %{
        "owner_id" => "u1",
        "automatic" => true,
        "account_id" => "ca-gh",
        "state" => "active",
        "home_message_id" => "msg-gh-2",
        "subject" => "Build failed #2",
        "source_url" => "https://github.com/AFK-surf/alpha/pull/2",
        "decision" => %{"decision" => "notify"},
        "assessment" => %{"link" => "authored"},
        "changed_at" => old_72h
      },
      "gh-handled" => %{
        "owner_id" => "u1",
        "automatic" => true,
        "account_id" => "ca-gh",
        "state" => "handled",
        "resolution" => %{"summary" => "Done"},
        "subject" => "Build failed #3",
        "source_url" => "https://github.com/AFK-surf/alpha/pull/3",
        "decision" => %{"decision" => "notify"},
        "assessment" => %{"link" => "authored"},
        "changed_at" => old_72h
      },
      "gh-dismissed" => %{
        "owner_id" => "u1",
        "automatic" => true,
        "account_id" => "ca-gh",
        "state" => "handled",
        "resolution" => "dismissed",
        "subject" => "Build failed #4",
        "source_url" => "https://github.com/AFK-surf/alpha/pull/4",
        "decision" => %{"decision" => "notify"},
        "assessment" => %{"link" => "authored"},
        "changed_at" => old_72h
      },
      "gh-unengaged" => %{
        "owner_id" => "u1",
        "automatic" => true,
        "account_id" => "ca-gh",
        "state" => "active",
        "home_message_id" => "msg-gh-unengaged",
        "subject" => "Build failed #5",
        "source_url" => "https://github.com/AFK-surf/alpha/pull/5",
        "decision" => %{"decision" => "notify"},
        "assessment" => %{"link" => "authored"},
        "changed_at" => old_72h
      },
      "gh-quiet-excluded" => %{
        "owner_id" => "u1",
        "automatic" => true,
        "account_id" => "ca-gh",
        "state" => "quiet",
        "subject" => "Quiet item",
        "source_url" => "https://github.com/AFK-surf/alpha/pull/6",
        "changed_at" => old_72h
      },
      "gh-expired-excluded" => %{
        "owner_id" => "u1",
        "automatic" => true,
        "account_id" => "ca-gh",
        "state" => "active",
        "subject" => "Old item",
        "source_url" => "https://github.com/AFK-surf/alpha/pull/7",
        "decision" => %{"decision" => "notify"},
        "changed_at" => expired_15d
      },
      "task-excluded" => %{
        "owner_id" => "u1",
        "automatic" => true,
        "account_id" => "task",
        "state" => "active",
        "subject" => "Task stop",
        "source_url" => "https://github.com/AFK-surf/alpha/pull/8",
        "decision" => %{"decision" => "notify"},
        "changed_at" => old_72h
      }
    }

    receipts = [
      %{
        "message_id" => "msg-otp-1",
        "key" => "otp-copied",
        "action" => "copied",
        "first_at" => recent_2h
      },
      %{
        "message_id" => "msg-gh-1",
        "key" => "gh-link-opened",
        "action" => "link_opened",
        "first_at" => old_72h + 1000
      }
    ]

    home_messages = [
      %{
        "kind" => "message",
        "actor_type" => "user",
        "user_id" => "u1",
        "reply_to_message_id" => "msg-gh-2",
        "content" => [%{"type" => "text", "text" => "Checking this now"}],
        "metadata" => %{}
      }
    ]

    profile = %Comma.Data.RecommendationProfile{user_id: "u1"}

    result =
      MemberPortrait.delivery_engagement(
        profile,
        [],
        interactions,
        receipts,
        home_messages,
        now_ms
      )

    assert result["otp"] == %{"sent" => 2, "copied" => 1}
    assert [bucket] = result["buckets"]
    assert bucket["bucket"] == "repo:AFK-surf/alpha"
    assert bucket["sent"] == 5
    assert bucket["engaged"] == 3
    assert bucket["dismissed"] == 1
    assert bucket["unengaged"] == 1
  end

  test "feedback_signals admits high-frequency zero-engagement authored/assigned/account buckets while protecting redlines and engaged buckets" do
    now_ms = 20 * 86_400_000
    old_ms = now_ms - 72 * 3_600_000

    build_n = fn prefix, n, link, extra ->
      Map.new(1..n, fn i ->
        {"#{prefix}-#{i}",
         Map.merge(
           %{
             "automatic" => true,
             "account_id" => "ca-gh",
             "state" => "active",
             "home_message_id" => "msg-#{prefix}-#{i}",
             "subject" => "Routine PR update ##{i}",
             "source_url" => "https://github.com/AFK-surf/#{prefix}/pull/#{i}",
             "decision" => %{"decision" => "notify"},
             "assessment" => %{"link" => link, "role" => "act"},
             "changed_at" => old_ms
           },
           extra
         )}
      end)
    end

    interactions =
      build_n.("authored-4", 4, "authored", %{})
      |> Map.merge(build_n.("account-4", 4, "account", %{}))
      |> Map.merge(build_n.("authored-engaged", 5, "authored", %{}))
      |> Map.merge(build_n.("named-5", 5, "named", %{}))
      |> Map.merge(build_n.("dm-5", 5, "authored", %{"channel" => "DM with Alice"}))
      |> Map.merge(
        build_n.("due-5", 5, "authored", %{
          "assessment" => %{"link" => "authored", "due" => "2026-12-30T18:00:00Z"}
        })
      )
      |> Map.merge(
        build_n.("irrev-5", 5, "authored", %{
          "assessment" => %{"link" => "authored", "reversible" => false}
        })
      )

    receipts = [
      %{
        "message_id" => "msg-authored-engaged-1",
        "key" => "authored-engaged-1",
        "action" => "link_opened",
        "first_at" => old_ms + 500
      }
    ]

    signals =
      MemberPortrait.feedback_signals(nil, [], interactions, [], now_ms,
        interaction_receipts: receipts
      )

    by_bucket = Map.new(signals, &{&1["bucket"], &1})

    assert by_bucket["repo:AFK-surf/authored-4"]["signal"] == "ignored_automatic"
    assert by_bucket["repo:AFK-surf/authored-4"]["sent"] == 4
    assert by_bucket["repo:AFK-surf/authored-4"]["engaged"] == 0
    assert by_bucket["repo:AFK-surf/account-4"]["signal"] == "ignored_automatic"

    refute Map.has_key?(by_bucket, "repo:AFK-surf/authored-engaged")
    refute Map.has_key?(by_bucket, "repo:AFK-surf/named-5")
    refute Map.has_key?(by_bucket, "DM with Alice")
    refute Map.has_key?(by_bucket, "repo:AFK-surf/due-5")
    refute Map.has_key?(by_bucket, "repo:AFK-surf/irrev-5")
  end

  test "borderline_noise_candidates filters scope_rules, 30-day reflection cooldown, OTP, and redlines" do
    now_ms = 40 * 86_400_000
    old_72h = now_ms - 72 * 3_600_000

    build_entries = fn prefix, count, url_base, extra ->
      Map.new(1..count, fn i ->
        {"#{prefix}-#{i}",
         Map.merge(
           %{
             "owner_id" => "u1",
             "automatic" => true,
             "account_id" => "src_gh",
             "state" => "active",
             "home_message_id" => "msg-#{prefix}-#{i}",
             "subject" => "Bot digest ##{i}",
             "source_url" => "#{url_base}/#{i}",
             "decision" => %{"decision" => "notify"},
             "assessment" => %{"link" => "portrait"},
             "changed_at" => old_72h
           },
           extra
         )}
      end)
    end

    entries =
      build_entries.("covered", 4, "https://github.com/AFK-surf/covered/pull", %{})
      |> Map.merge(build_entries.("asked", 4, "https://github.com/AFK-surf/asked/pull", %{}))
      |> Map.merge(
        build_entries.("named", 4, "https://github.com/AFK-surf/named/pull", %{
          "assessment" => %{"link" => "named"}
        })
      )
      |> Map.merge(
        build_entries.("otp", 4, "https://mail.google.com/mail/u/0/#inbox", %{
          "pool" => "code",
          "assessment" => %{"code" => true}
        })
      )
      |> Map.merge(
        build_entries.("eligible", 3, "https://github.com/AFK-surf/eligible/pull", %{})
      )

    conv = %{
      "metadata" => %{
        "mail_interactions" => entries,
        "proactive" => %{
          "u1" => %{
            "scope_rules" => %{
              "github_repo:afk-surf/covered" => %{
                "mode" => "brief_only",
                "label" => "AFK-surf/covered"
              }
            }
          }
        }
      }
    }

    home_messages = [
      %{
        "kind" => "message",
        "actor_type" => "agent",
        "created_at" => now_ms - 10 * 86_400_000,
        "metadata" => %{
          "proactive_morning_brief" => true,
          "proactive_owner" => "u1",
          "proactive_reflection_bucket" =>
            MemberPortrait.reflection_dedupe_token("github_repo:afk-surf/asked")
        }
      }
    ]

    assert [candidate] =
             MemberPortrait.borderline_noise_candidates(conv, "u1", [], home_messages, now_ms)

    assert candidate.bucket ==
             MemberPortrait.reflection_dedupe_token("github_repo:afk-surf/eligible")

    assert candidate.label == "AFK-surf/eligible"
    assert candidate.sent == 3
    assert candidate.unengaged == 3
    assert candidate.source_ids == ["src_gh"]

    # After 30 days cooldown expires, the previously asked bucket (higher unengaged=4) becomes eligible again.
    old_brief_messages = [
      %{
        "kind" => "message",
        "actor_type" => "agent",
        "created_at" => now_ms - 31 * 86_400_000,
        "metadata" => %{
          "proactive_morning_brief" => true,
          "proactive_owner" => "u1",
          "proactive_reflection_bucket" =>
            MemberPortrait.reflection_dedupe_token("github_repo:afk-surf/asked")
        }
      }
    ]

    assert [reeligible] =
             MemberPortrait.borderline_noise_candidates(
               conv,
               "u1",
               [],
               old_brief_messages,
               now_ms
             )

    assert reeligible.bucket ==
             MemberPortrait.reflection_dedupe_token("github_repo:afk-surf/asked")
  end

  test "build prioritizes top 5 active ongoing entries ahead of duty and keeps deliveryEngagement read-only while feedbackSignals grounds preference/exclusion" do
    today = ~D[2026-12-22]

    input =
      MemberPortrait.input(
        [],
        [],
        [%{"text" => "Existing fact"}],
        "lin",
        [],
        %{
          "feedbackSignals" => [
            %{
              "signal" => "ignored_automatic",
              "bucket" => "#deploy-bot",
              "channel" => "#deploy-bot",
              "count" => 5,
              "sent" => 5,
              "engaged" => 0,
              "samples" => ["Deploy succeeded #1"]
            }
          ],
          "deliveryEngagement" => %{
            "buckets" => [
              %{
                "bucket" => "#deploy-bot",
                "channel" => "#deploy-bot",
                "sent" => 5,
                "engaged" => 0,
                "dismissed" => 0,
                "unengaged" => 5
              }
            ]
          }
        }
      )

    answer = %{
      "entries" => [
        %{"kind" => "duty", "text" => "Maintains platform infra", "evidence" => ["facts"]},
        %{
          "kind" => "ongoing",
          "text" => "Ship Wave 2 proactive rollout",
          "evidence" => ["facts"]
        },
        %{"kind" => "ongoing", "text" => "Cut Q4 mobile release", "evidence" => ["facts"]},
        %{
          "kind" => "preference",
          "text" => "Roll #deploy-bot pings into morning brief",
          "evidence" => ["feedbackSignals"],
          "watch" => ["#deploy-bot"]
        },
        # feedbackSignals MUST NOT authorize substring-matched #deploy when only #deploy-bot is confirmed
        %{
          "kind" => "exclusion",
          "text" => "Mute #deploy alerts",
          "evidence" => ["feedbackSignals"],
          "watch" => ["#deploy"]
        },
        %{
          "kind" => "exclusion",
          "text" => "Mute #deploy alerts without watch",
          "evidence" => ["feedbackSignals"]
        },
        # deliveryEngagement is read-only context and MUST NEVER ground any entry
        %{
          "kind" => "preference",
          "text" => "Roll #deploy-bot pings via read-only engagement",
          "evidence" => ["deliveryEngagement"],
          "watch" => ["#deploy-bot"]
        },
        %{
          "kind" => "duty",
          "text" => "Owns deploy bot",
          "evidence" => ["deliveryEngagement"]
        },
        %{
          "kind" => "interest",
          "text" => "Follows deploy bot",
          "evidence" => ["deliveryEngagement"]
        }
      ]
    }

    assert {:ok, built} = MemberPortrait.build(answer, input, today)
    texts = Enum.map(built, & &1["text"])

    assert "Roll #deploy-bot pings into morning brief" in texts
    refute "Mute #deploy alerts" in texts
    refute "Mute #deploy alerts without watch" in texts
    refute "Roll #deploy-bot pings via read-only engagement" in texts
    refute "Owns deploy bot" in texts
    refute "Follows deploy bot" in texts

    # Preference/guard first, then top ongoing entries ahead of duty.
    assert Enum.find_index(texts, &(&1 == "Ship Wave 2 proactive rollout")) <
             Enum.find_index(texts, &(&1 == "Maintains platform infra"))

    assert Enum.find_index(texts, &(&1 == "Cut Q4 mobile release")) <
             Enum.find_index(texts, &(&1 == "Maintains platform infra"))
  end

  test "delivery_engagement enforces strict home_message_id receipt matching, OTP copied-only, strict owner_id, and excludes future/non-notify/hard-protected" do
    now_ms = 20 * 86_400_000
    old_72h = now_ms - 72 * 3_600_000

    interactions = %{
      # Same thread key as receipt, but DIFFERENT home_message_id -> must NOT count as engaged
      "gh-cross-msg" => %{
        "owner_id" => "u1",
        "automatic" => true,
        "account_id" => "ca-gh",
        "state" => "active",
        "home_message_id" => "msg-new-gen",
        "source_url" => "https://github.com/AFK-surf/strict/pull/1",
        "decision" => %{"decision" => "notify", "decided_at" => old_72h},
        "assessment" => %{"link" => "portrait"},
        "changed_at" => old_72h
      },
      # Owner reply with nil user_id -> must NOT count as engaged
      "gh-nil-user" => %{
        "owner_id" => "u1",
        "automatic" => true,
        "account_id" => "ca-gh",
        "state" => "active",
        "home_message_id" => "msg-nil-user",
        "source_url" => "https://github.com/AFK-surf/strict/pull/2",
        "decision" => %{"decision" => "notify", "decided_at" => old_72h},
        "assessment" => %{"link" => "portrait"},
        "changed_at" => old_72h
      },
      # Future timestamp -> must be excluded entirely
      "gh-future" => %{
        "owner_id" => "u1",
        "automatic" => true,
        "account_id" => "ca-gh",
        "state" => "active",
        "home_message_id" => "msg-future",
        "source_url" => "https://github.com/AFK-surf/strict/pull/3",
        "decision" => %{"decision" => "notify", "decided_at" => now_ms + 3_600_000},
        "assessment" => %{"link" => "portrait"},
        "changed_at" => now_ms + 3_600_000
      },
      # Non-notify (failed) -> must be excluded entirely
      "gh-failed" => %{
        "owner_id" => "u1",
        "automatic" => true,
        "account_id" => "ca-gh",
        "state" => "active",
        "home_message_id" => "msg-failed",
        "source_url" => "https://github.com/AFK-surf/strict/pull/4",
        "decision" => %{"decision" => "failed", "decided_at" => old_72h},
        "assessment" => %{"link" => "portrait"},
        "changed_at" => old_72h
      },
      # Hard-protected (named) -> must NOT increment unengaged
      "gh-named" => %{
        "owner_id" => "u1",
        "automatic" => true,
        "account_id" => "ca-gh",
        "state" => "active",
        "home_message_id" => "msg-named",
        "source_url" => "https://github.com/AFK-surf/strict/pull/5",
        "decision" => %{"decision" => "notify", "decided_at" => old_72h},
        "assessment" => %{"link" => "named"},
        "changed_at" => old_72h
      },
      # OTP with Home text reply only (no copied receipt) -> copied must remain 0
      "otp-replied" => %{
        "owner_id" => "u1",
        "automatic" => true,
        "account_id" => "ca-mail",
        "pool" => "code",
        "state" => "active",
        "home_message_id" => "msg-otp-reply",
        "decision" => %{"decision" => "notify", "decided_at" => old_72h},
        "assessment" => %{"code" => true},
        "changed_at" => old_72h
      }
    }

    receipts = [
      # Matches key "gh-cross-msg" but belongs to an older home_message_id -> must NOT match
      %{
        "message_id" => "msg-old-gen",
        "key" => "gh-cross-msg",
        "action" => "link_opened",
        "first_at" => old_72h + 100
      }
    ]

    home_messages = [
      %{
        "kind" => "message",
        "actor_type" => "user",
        "user_id" => nil,
        "reply_to_message_id" => "msg-nil-user",
        "content" => [%{"type" => "text", "text" => "anonymous reply"}],
        "metadata" => %{}
      },
      %{
        "kind" => "message",
        "actor_type" => "user",
        "user_id" => "u1",
        "reply_to_message_id" => "msg-otp-reply",
        "content" => [%{"type" => "text", "text" => "thanks"}],
        "metadata" => %{}
      }
    ]

    profile = %Comma.Data.RecommendationProfile{user_id: "u1"}

    result =
      MemberPortrait.delivery_engagement(
        profile,
        [],
        interactions,
        receipts,
        home_messages,
        now_ms
      )

    assert result["otp"] == %{"sent" => 1, "copied" => 0}
    assert [bucket] = result["buckets"]
    assert bucket["bucket"] == "repo:AFK-surf/strict"
    # Only gh-cross-msg, gh-nil-user, gh-named counted in sent (future & failed excluded)
    assert bucket["sent"] == 3
    assert bucket["engaged"] == 0
    # gh-named is hard-protected so unengaged is 2, not 3
    assert bucket["unengaged"] == 2
  end

  test "build rejects deliveryEngagement as standalone or mixed evidence and never leaks its buckets into watch" do
    today = ~D[2026-12-22]

    input =
      MemberPortrait.input(
        [],
        [],
        [%{"text" => "Existing fact"}],
        "lin",
        [],
        %{
          "deliveryEngagement" => %{
            "otp" => %{"sent" => 4, "copied" => 0},
            "buckets" => [
              %{
                "bucket" => "#build-bot",
                "channel" => "#build-bot",
                "sent" => 6,
                "engaged" => 0,
                "dismissed" => 0,
                "unengaged" => 6
              },
              %{
                "bucket" => "#build",
                "channel" => "#build",
                "sent" => 5,
                "engaged" => 0,
                "dismissed" => 0,
                "unengaged" => 5
              }
            ]
          }
        }
      )

    # deliveryEngagement alone is not portrait evidence (has_evidence? false when no other evidence)
    assert MemberPortrait.has_evidence?(%{"deliveryEngagement" => input["deliveryEngagement"]}) ==
             false

    answer = %{
      "entries" => [
        %{
          "kind" => "exclusion",
          "text" => "Mute #build-bot",
          "evidence" => ["deliveryEngagement"],
          "watch" => ["#build-bot"]
        },
        %{
          "kind" => "exclusion",
          "text" => "Mute #build via mixed evidence",
          "evidence" => ["deliveryEngagement", "facts"],
          "watch" => ["#build"]
        },
        %{
          "kind" => "duty",
          "text" => "Valid entry grounded only by facts",
          "evidence" => ["facts"]
        }
      ]
    }

    assert {:ok, built} = MemberPortrait.build(answer, input, today)
    # Any entry citing deliveryEngagement (standalone or mixed) is rejected completely
    refute Enum.any?(built, &(&1["text"] == "Mute #build-bot"))
    refute Enum.any?(built, &(&1["text"] == "Mute #build via mixed evidence"))
    # Valid entry grounded solely by facts still passes
    assert Enum.any?(built, &(&1["text"] == "Valid entry grounded only by facts"))
  end

  test "structured feedbackSignals stay strictly exact-matched when mixed with unstructured dismissed mail or unrelated facts, and allow trailing sentence periods" do
    today = ~D[2026-12-22]

    # Case A: #deploy-bot (structured) + unstructured dismissed mail (no bucket/channel)
    input_with_mail =
      MemberPortrait.input(
        [],
        [],
        [%{"text" => "Existing fact"}],
        "lin",
        [],
        %{
          "feedbackSignals" => [
            %{
              "signal" => "ignored_automatic",
              "bucket" => "#deploy-bot",
              "channel" => "#deploy-bot",
              "count" => 5,
              "samples" => ["Deploy succeeded #1"]
            },
            %{
              "signal" => "dismissed",
              "title" => "Unrelated marketing digest",
              "url" => "https://mail.google.com/mail/u/0/#inbox/m-dismissed"
            }
          ]
        }
      )
      |> Map.put("activeChannels", [%{"channel" => "#deploy"}])

    answer_with_mail = %{
      "entries" => [
        %{
          "kind" => "duty",
          "text" => "Owns production rollouts in #deploy",
          "evidence" => ["activeChannels"],
          "watch" => ["#deploy"]
        },
        %{
          "kind" => "exclusion",
          "text" => "Mute #deploy alerts",
          "evidence" => ["feedbackSignals"],
          "watch" => ["#deploy"]
        },
        %{
          "kind" => "exclusion",
          "text" => "Mute #deploy alerts without watch",
          "evidence" => ["feedbackSignals"]
        },
        %{
          "kind" => "preference",
          "text" => "Roll alerts into the brief for #deploy-bot.",
          "evidence" => ["feedbackSignals"],
          "watch" => ["#deploy-bot"]
        }
      ]
    }

    assert {:ok, built_a} = MemberPortrait.build(answer_with_mail, input_with_mail, today)
    texts_a = Enum.map(built_a, & &1["text"])
    refute "Mute #deploy alerts" in texts_a
    refute "Mute #deploy alerts without watch" in texts_a
    assert "Roll alerts into the brief for #deploy-bot." in texts_a

    stmts_a = MemberPortrait.render_note(nil, built_a, today) |> MemberPortrait.statements()
    assert "deploy" in MemberPortrait.targets(stmts_a)["channels"]

    # Case B: no dismissed mail, mixed evidence ["feedbackSignals", "facts"] with unrelated fact
    input_mixed_facts =
      MemberPortrait.input(
        [],
        [],
        [%{"text" => "Existing fact"}],
        "lin",
        [],
        %{
          "feedbackSignals" => [
            %{
              "signal" => "ignored_automatic",
              "bucket" => "#deploy-bot",
              "channel" => "#deploy-bot",
              "count" => 5,
              "samples" => ["Deploy succeeded #1"]
            }
          ]
        }
      )
      |> Map.put("activeChannels", [%{"channel" => "#deploy"}])

    answer_mixed_facts = %{
      "entries" => [
        %{
          "kind" => "duty",
          "text" => "Owns production rollouts in #deploy",
          "evidence" => ["activeChannels"],
          "watch" => ["#deploy"]
        },
        %{
          "kind" => "exclusion",
          "text" => "Mute #deploy alerts via mixed facts",
          "evidence" => ["feedbackSignals", "facts"],
          "watch" => ["#deploy"]
        }
      ]
    }

    assert {:ok, built_b} = MemberPortrait.build(answer_mixed_facts, input_mixed_facts, today)
    refute Enum.any?(built_b, &(&1["text"] == "Mute #deploy alerts via mixed facts"))

    stmts_b = MemberPortrait.render_note(nil, built_b, today) |> MemberPortrait.statements()
    assert "deploy" in MemberPortrait.targets(stmts_b)["channels"]

    # Case C: dotted channel names + trailing sentence periods (#ops.v2 allowed, #ops.v1 / #ops rejected)
    input_dotted =
      MemberPortrait.input(
        [],
        [],
        [],
        "lin",
        [],
        %{
          "feedbackSignals" => [
            %{
              "signal" => "ignored_automatic",
              "bucket" => "#ops.v2",
              "channel" => "#ops.v2",
              "count" => 5,
              "samples" => ["Ops v2 heartbeat"]
            }
          ]
        }
      )

    answer_dotted = %{
      "entries" => [
        %{
          "kind" => "preference",
          "text" => "Roll alerts for #ops.v2.",
          "evidence" => ["feedbackSignals"],
          "watch" => ["#ops.v2"]
        },
        %{
          "kind" => "exclusion",
          "text" => "Mute #ops.v1.",
          "evidence" => ["feedbackSignals"],
          "watch" => ["#ops.v1"]
        },
        %{
          "kind" => "exclusion",
          "text" => "Mute #ops.",
          "evidence" => ["feedbackSignals"]
        }
      ]
    }

    assert {:ok, built_c} = MemberPortrait.build(answer_dotted, input_dotted, today)
    texts_c = Enum.map(built_c, & &1["text"])
    assert texts_c == ["Roll alerts for #ops.v2."]
    assert hd(built_c)["watch"] == ["#ops.v2"]
  end

  test "real Slack D* DM URLs and direct_message: true (Feishu p2p) never enter feedback_signals or borderline_noise_candidates" do
    now_ms = 20 * 86_400_000
    old_ms = now_ms - 72 * 3_600_000

    entries =
      Map.new(1..5, fn i ->
        {"slack-dm-#{i}",
         %{
           "owner_id" => "u1",
           "automatic" => true,
           "account_id" => "src_slack",
           "channel" => "slack",
           "state" => "active",
           "subject" => "Ping ##{i}",
           "source_url" => "https://acme.slack.com/archives/D0987654321/p179500000000000#{i}",
           "decision" => %{"decision" => "notify", "decided_at" => old_ms},
           "assessment" => %{"link" => "portrait"},
           "changed_at" => old_ms
         }}
      end)
      |> Map.merge(
        Map.new(1..5, fn i ->
          {"feishu-p2p-#{i}",
           %{
             "owner_id" => "u1",
             "automatic" => true,
             "account_id" => "src_feishu",
             "channel" => "feishu",
             "direct_message" => true,
             "state" => "active",
             "subject" => "Direct chat ##{i}",
             "source_url" => "https://open.feishu.cn/open-apis/im/v1/messages/m#{i}",
             "decision" => %{"decision" => "notify", "decided_at" => old_ms},
             "assessment" => %{"link" => "portrait"},
             "changed_at" => old_ms
           }}
        end)
      )

    assert MemberPortrait.feedback_signals(nil, [], entries, [], now_ms) == []

    conv = %{"metadata" => %{"mail_interactions" => entries}}
    assert MemberPortrait.borderline_noise_candidates(conv, "u1", [], [], now_ms) == []
  end

  test "mixed bucket strips soft-protected authored rows from count and samples when engaged > 0" do
    now_ms = 20 * 86_400_000
    old_ms = now_ms - 72 * 3_600_000

    interactions = %{
      "mix-engaged" => %{
        "automatic" => true,
        "account_id" => "ca-gh",
        "state" => "handled",
        "home_message_id" => "msg-mix-engaged",
        "subject" => "Handled PR",
        "source_url" => "https://github.com/AFK-surf/mixed/pull/1",
        "decision" => %{"decision" => "notify", "decided_at" => old_ms},
        "assessment" => %{"link" => "portrait"},
        "changed_at" => old_ms
      },
      "mix-authored" => %{
        "automatic" => true,
        "account_id" => "ca-gh",
        "state" => "active",
        "home_message_id" => "msg-mix-authored",
        "subject" => "Authored PR must be stripped",
        "source_url" => "https://github.com/AFK-surf/mixed/pull/2",
        "decision" => %{"decision" => "notify", "decided_at" => old_ms},
        "assessment" => %{"link" => "authored"},
        "changed_at" => old_ms
      },
      "mix-ord-1" => %{
        "automatic" => true,
        "account_id" => "ca-gh",
        "state" => "active",
        "home_message_id" => "msg-mix-ord-1",
        "subject" => "Ordinary 1",
        "source_url" => "https://github.com/AFK-surf/mixed/pull/3",
        "decision" => %{"decision" => "notify", "decided_at" => old_ms},
        "assessment" => %{"link" => "portrait"},
        "changed_at" => old_ms
      },
      "mix-ord-2" => %{
        "automatic" => true,
        "account_id" => "ca-gh",
        "state" => "active",
        "home_message_id" => "msg-mix-ord-2",
        "subject" => "Ordinary 2",
        "source_url" => "https://github.com/AFK-surf/mixed/pull/4",
        "decision" => %{"decision" => "notify", "decided_at" => old_ms},
        "assessment" => %{"link" => "portrait"},
        "changed_at" => old_ms
      },
      "mix-ord-3" => %{
        "automatic" => true,
        "account_id" => "ca-gh",
        "state" => "active",
        "home_message_id" => "msg-mix-ord-3",
        "subject" => "Ordinary 3",
        "source_url" => "https://github.com/AFK-surf/mixed/pull/5",
        "decision" => %{"decision" => "notify", "decided_at" => old_ms},
        "assessment" => %{"link" => "portrait"},
        "changed_at" => old_ms
      }
    }

    signals = MemberPortrait.feedback_signals(nil, [], interactions, [], now_ms)
    assert [sig] = signals
    assert sig["bucket"] == "repo:AFK-surf/mixed"
    # Only the 3 ordinary rows count; the authored row is stripped from both count and samples.
    assert sig["count"] == 3
    refute "Authored PR must be stripped" in sig["samples"]
  end

  test "borderline_noise_candidates rejects unsafe raw labels (sensitive after char 48 or Feishu oc_/ou_ IDs), isolates dual workspaces, and respects prompted_until_ms" do
    now_ms = 40 * 86_400_000
    old_ms = now_ms - 72 * 3_600_000

    build_ch = fn prefix, src, ch, extra ->
      Map.new(1..4, fn i ->
        {"#{prefix}-#{i}",
         Map.merge(
           %{
             "owner_id" => "u1",
             "automatic" => true,
             "account_id" => src,
             "channel" => ch,
             "state" => "active",
             "home_message_id" => "msg-#{prefix}-#{i}",
             "subject" => "Alert ##{i}",
             "decision" => %{"decision" => "notify", "decided_at" => old_ms},
             "assessment" => %{"link" => "portrait"},
             "changed_at" => old_ms
           },
           extra
         )}
      end)
    end

    # 1) Unsafe label: sensitive word appears AFTER char 48, and another with Feishu oc_ ID
    unsafe_entries =
      build_ch.("sens", "src_a", String.duplicate("a", 50) <> " password", %{})
      |> Map.merge(build_ch.("feishu", "src_a", "oc_1234567890abcdef", %{}))

    assert MemberPortrait.borderline_noise_candidates(
             %{"metadata" => %{"mail_interactions" => unsafe_entries}},
             "u1",
             [],
             [],
             now_ms,
             enabled_source_ids: MapSet.new(["src_a"])
           ) == []

    # 2) Dual-workspace same #build channel: src_disabled is disabled, src_enabled is enabled -> src_enabled still eligible!
    dual_entries =
      build_ch.("ws-a", "src_disabled", "#build", %{
        "source_url" => "https://wsa.slack.com/archives/C111111111/p1"
      })
      |> Map.merge(
        build_ch.("ws-b", "src_enabled", "#build", %{
          "source_url" => "https://wsb.slack.com/archives/C222222222/p1"
        })
      )

    conv_dual = %{"metadata" => %{"mail_interactions" => dual_entries}}

    assert [cand] =
             MemberPortrait.borderline_noise_candidates(
               conv_dual,
               "u1",
               [],
               [],
               now_ms,
               enabled_source_ids: MapSet.new(["src_enabled"])
             )

    assert cand.source_ids == ["src_enabled"]
    assert cand.label == "#build"

    # 3) scope_rules with active prompted_until_ms suppresses candidate
    conv_prompted = %{
      "metadata" => %{
        "mail_interactions" => dual_entries,
        "proactive" => %{
          "u1" => %{
            "scope_rules" => %{
              "slack_channel:C222222222" => %{
                "mode" => "normal",
                "prompted_until_ms" => now_ms + 86_400_000
              }
            }
          }
        }
      }
    }

    assert MemberPortrait.borderline_noise_candidates(
             conv_prompted,
             "u1",
             [],
             [],
             now_ms,
             enabled_source_ids: MapSet.new(["src_enabled"])
           ) == []
  end

  test "build and select_for_pregate preserve model importance order for top 5 active ongoing ahead of 12 duties and yesterday's #1" do
    today = ~D[2026-12-22]
    yesterday = ~D[2026-12-21]

    tasks = Enum.map_join(1..6, " ", &"MinorTask#{&1}")

    input =
      MemberPortrait.input([], [], [%{"text" => tasks}], "lin", [], %{})
      |> Map.put("previous", [
        %{
          "kind" => "ongoing",
          "text" => "Top priority launch blocker from yesterday",
          "watch" => ["term:LaunchBlocker"],
          "seen" => Date.to_iso8601(yesterday)
        }
      ])

    duties =
      for i <- 1..12 do
        %{"kind" => "duty", "text" => "Owns service #{i}", "evidence" => ["facts"]}
      end

    minor_ongoing =
      for i <- 1..6 do
        %{
          "kind" => "ongoing",
          "text" => "Minor task #{i}",
          "watch" => ["term:MinorTask#{i}"],
          "evidence" => ["facts"]
        }
      end

    answer = %{
      "entries" =>
        duties ++
          [
            %{
              "kind" => "ongoing",
              "text" => "Top priority launch blocker from yesterday",
              "watch" => ["term:LaunchBlocker"],
              "evidence" => ["previous"]
            }
          ] ++ minor_ongoing
    }

    assert {:ok, built} = MemberPortrait.build(answer, input, today)
    texts = Enum.map(built, & &1["text"])

    assert Enum.find_index(texts, &(&1 == "Top priority launch blocker from yesterday")) <
             Enum.find_index(texts, &(&1 == "Minor task 1"))

    assert Enum.find_index(texts, &(&1 == "Top priority launch blocker from yesterday")) <
             Enum.find_index(texts, &(&1 == "Owns service 1"))

    # select_for_pregate also keeps top 5 ongoing ahead of 12 duties inside the 12-line pregate budget
    statements =
      MemberPortrait.render_note(nil, built, today)
      |> MemberPortrait.statements()

    pregate = MemberPortrait.select_for_pregate(statements, %{})
    assert length(pregate) == 12
    assert Enum.at(pregate, 0) =~ "LaunchBlocker"

    assert Enum.find_index(pregate, &(&1 =~ "MinorTask4")) <
             Enum.find_index(pregate, &(&1 =~ "Owns service"))
  end

  test "covered_home_ids excludes truncated/uncovered targets from unengaged and close-action card answers are not positive engagement" do
    now_ms = 30 * 86_400_000
    old_ms = now_ms - 72 * 3_600_000

    interactions =
      Map.new(1..4, fn i ->
        {"uncov-#{i}",
         %{
           "owner_id" => "u1",
           "automatic" => true,
           "account_id" => "src_gh",
           "state" => "active",
           "home_message_id" => "msg-uncov-#{i}",
           "subject" => "CI Digest ##{i}",
           "source_url" => "https://github.com/AFK-surf/truncated-repo/pull/#{i}",
           "decision" => %{"decision" => "notify", "decided_at" => old_ms},
           "assessment" => %{"link" => "portrait"},
           "changed_at" => old_ms
         }}
      end)

    # 1) When covered_home_ids is empty (e.g. truncated past 500 msgs / 100 targets or PG error),
    # none of the targets may be judged unengaged, ignored_automatic, or borderline noise.
    eng_uncovered =
      MemberPortrait.delivery_engagement(
        %Comma.Data.RecommendationProfile{user_id: "u1"},
        [],
        interactions,
        [],
        [],
        now_ms,
        covered_home_ids: MapSet.new()
      )

    assert hd(eng_uncovered["buckets"])["unengaged"] == 0

    assert MemberPortrait.feedback_signals(
             %Comma.Data.RecommendationProfile{user_id: "u1"},
             [],
             interactions,
             [],
             now_ms,
             covered_home_ids: MapSet.new()
           ) == []

    assert MemberPortrait.borderline_noise_candidates(
             %{"metadata" => %{"mail_interactions" => interactions}},
             "u1",
             [],
             [],
             now_ms,
             covered_home_ids: MapSet.new()
           ) == []

    # 2) Card answer selecting only a close-action choice (choice_ids: ["later"], action: "close", no other text)
    # must NOT count as positive engagement.
    close_card_messages = [
      %{
        "message_id" => "msg-uncov-1",
        "kind" => "message",
        "actor_type" => "agent",
        "content" => [
          %{
            "type" => "question",
            "choices" => [
              %{"id" => "later", "label" => "Later", "action" => "close"},
              %{"id" => "open", "label" => "Handle now", "action" => "reply"}
            ]
          }
        ]
      },
      %{
        "message_id" => "msg-close-reply-1",
        "kind" => "message",
        "actor_type" => "user",
        "user_id" => "u1",
        "metadata" => %{"message_type" => "text"},
        "content" => [
          %{
            "type" => "question_answer",
            "question_message_id" => "msg-uncov-1",
            "choice_ids" => ["later"],
            "other" => ""
          }
        ]
      }
    ]

    all_covered = MapSet.new(["msg-uncov-1", "msg-uncov-2", "msg-uncov-3", "msg-uncov-4"])

    eng_close =
      MemberPortrait.delivery_engagement(
        %Comma.Data.RecommendationProfile{user_id: "u1"},
        [],
        interactions,
        [],
        [],
        now_ms,
        extra_home_messages: close_card_messages,
        covered_home_ids: all_covered
      )

    assert hd(eng_close["buckets"])["engaged"] == 0
    assert hd(eng_close["buckets"])["unengaged"] == 4
  end

  test "router deliveries without home_message_id and pending entries are never counted as unengaged or ignored_automatic, and unsafe #1 falls back to #2 before take(1)" do
    now_ms = 30 * 86_400_000
    old_ms = now_ms - 72 * 3_600_000

    # 1) Router deliveries (home_message_id == nil) + pending entries must have unengaged == 0
    router_and_pending =
      Map.new(1..4, fn i ->
        {"router-#{i}",
         %{
           "owner_id" => "u1",
           "automatic" => true,
           "account_id" => "src_gh",
           "state" => "active",
           "home_message_id" => nil,
           "subject" => "Router update ##{i}",
           "source_url" => "https://github.com/AFK-surf/router-only/pull/#{i}",
           "decision" => %{"decision" => "notify", "decided_at" => old_ms},
           "assessment" => %{"link" => "portrait"},
           "changed_at" => old_ms
         }}
      end)
      |> Map.merge(
        Map.new(1..4, fn i ->
          {"pending-#{i}",
           %{
             "owner_id" => "u1",
             "automatic" => true,
             "account_id" => "src_gh",
             "state" => "active",
             "home_message_id" => "msg-pend-#{i}",
             "pending" => %{"command" => %{"action" => "present"}},
             "subject" => "Pending update ##{i}",
             "source_url" => "https://github.com/AFK-surf/pending-only/pull/#{i}",
             "decision" => %{"decision" => "notify", "decided_at" => old_ms},
             "assessment" => %{"link" => "portrait"},
             "changed_at" => old_ms
           }}
        end)
      )

    profile = %Comma.Data.RecommendationProfile{user_id: "u1"}
    eng = MemberPortrait.delivery_engagement(profile, [], router_and_pending, [], [], now_ms)

    router_bucket =
      Enum.find(eng["buckets"] || [], &(&1["bucket"] == "repo:AFK-surf/router-only"))

    assert router_bucket["sent"] == 4
    assert router_bucket["unengaged"] == 0
    refute Enum.any?(eng["buckets"] || [], &(&1["bucket"] == "repo:AFK-surf/pending-only"))
    assert MemberPortrait.feedback_signals(profile, [], router_and_pending, [], now_ms) == []

    assert MemberPortrait.borderline_noise_candidates(
             %{"metadata" => %{"mail_interactions" => router_and_pending}},
             "u1",
             [],
             [],
             now_ms
           ) == []

    # 2) Unsafe #1 (higher unengaged=5, label has oc_ ID) is filtered BEFORE take(1), falling back to #2 (unengaged=3)
    fallback_entries =
      Map.new(1..5, fn i ->
        {"unsafe-#{i}",
         %{
           "owner_id" => "u1",
           "automatic" => true,
           "account_id" => "src_feishu",
           "channel" => "oc_1234567890abcdef",
           "state" => "active",
           "home_message_id" => "msg-unsafe-#{i}",
           "subject" => "Alert ##{i}",
           "decision" => %{"decision" => "notify", "decided_at" => old_ms},
           "assessment" => %{"link" => "portrait"},
           "changed_at" => old_ms
         }}
      end)
      |> Map.merge(
        Map.new(1..3, fn i ->
          {"safe-#{i}",
           %{
             "owner_id" => "u1",
             "automatic" => true,
             "account_id" => "src_feishu",
             "channel" => "Build Alerts",
             "scope" => %{"key" => "feishu_chat:oc_abcdef12", "label" => "Build Alerts"},
             "state" => "active",
             "home_message_id" => "msg-safe-#{i}",
             "subject" => "Build ##{i}",
             "decision" => %{"decision" => "notify", "decided_at" => old_ms},
             "assessment" => %{"link" => "portrait"},
             "changed_at" => old_ms
           }}
        end)
      )

    assert [cand] =
             MemberPortrait.borderline_noise_candidates(
               %{"metadata" => %{"mail_interactions" => fallback_entries}},
               "u1",
               [],
               [],
               now_ms
             )

    assert cand.label == "Build Alerts"
    assert cand.bucket == MemberPortrait.reflection_dedupe_token("feishu_chat:oc_abcdef12")
    refute cand.bucket =~ "oc_"
  end

  test "known source_id never falls back to another source's pool item on shared URL, and ProactiveCheck.Delivery flags Slack D* and Feishu p2p as direct_message" do
    now_ms = 20 * 86_400_000
    old_ms = now_ms - 72 * 3_600_000
    shared_url = "https://mail.google.com/mail/u/0/#inbox/shared1"

    pool_items = [
      %Comma.Data.MemberSourceItem{
        source_id: "src_b_disabled",
        url: shared_url,
        facts: %{"from" => "alerts@other-source.example.com"}
      }
    ]

    entries =
      Map.new(1..3, fn i ->
        {"mail-#{i}",
         %{
           "owner_id" => "u1",
           "automatic" => true,
           "account_id" => "src_a_enabled",
           "state" => "active",
           "home_message_id" => "msg-mail-#{i}",
           "subject" => "Digest ##{i}",
           "source_url" => shared_url,
           "decision" => %{"decision" => "notify", "decided_at" => old_ms},
           "assessment" => %{"link" => "portrait"},
           "changed_at" => old_ms
         }}
      end)

    # src_a_enabled has no sender in entry or its own pool items -> must NOT borrow sender from src_b_disabled!
    assert MemberPortrait.borderline_noise_candidates(
             %{"metadata" => %{"mail_interactions" => entries}},
             "u1",
             pool_items,
             [],
             now_ms,
             enabled_source_ids: MapSet.new(["src_a_enabled"])
           ) == []

    # Production Delivery DM classifier
    assert CommaWeb.ProactiveCheck.Delivery.direct_message_item?(%{
             "url" => "https://acme.slack.com/archives/D0987654321/p1795000000000001"
           })

    assert CommaWeb.ProactiveCheck.Delivery.direct_message_item?(%{
             "facts" => %{"chatType" => "p2p"}
           })

    refute CommaWeb.ProactiveCheck.Delivery.direct_message_item?(%{
             "url" => "https://acme.slack.com/archives/C0987654321/p1795000000000001",
             "facts" => %{"chatType" => "group"}
           })
  end
end

defmodule CommaWeb.MemberPortraitAttributionTest do
  use SystemsClock.Case, async: true
  @moduletag :portrait_attribution
  alias CommaWeb.{MemberPortrait, ProactiveCheck, ProactiveResearch}
  @now ~U[2026-12-22 02:40:15Z]
  @public %{"source" => "slack", "public" => true, "direct" => false}
  @url "https://acme.slack.com/archives/C01234567/p1795000001000001?thread_ts=1795000000.000001"

  defp build_ongoing(messages) do
    entry = %{
      "kind" => "ongoing",
      "text" => "Track PionRelay",
      "watch" => ["term:PionRelay"],
      "evidence" => [hd(messages)["permalink"]]
    }

    input = MemberPortrait.input(messages, [], [], "lin")
    assert {:ok, entries} = MemberPortrait.build(%{"entries" => [entry]}, input, ~D[2026-12-22])
    MemberPortrait.render_note("", entries, "en")
  end

  defp slack_message(text) do
    %{
      "channel" => %{
        "id" => "C01234567",
        "name" => "dev",
        "is_channel" => true,
        "is_private" => false
      },
      "user" => "U1",
      "ts" => "1795000001.000001",
      "text" => text,
      "permalink" => @url
    }
  end

  defp read_own(sample, parent) do
    read = fn "GET", url, _ ->
      case URI.parse(url).path do
        "/api/auth.test" ->
          {:ok, %{"ok" => true, "user_id" => "U1", "team_id" => "TTEST"}}

        "/api/search.messages" ->
          {:ok, %{"ok" => true, "messages" => %{"matches" => [sample]}}}

        "/api/conversations.replies" ->
          {:ok, %{"ok" => true, "messages" => [%{"text" => parent}]}}
      end
    end

    assert {:ok, [own], _} = CommaWeb.RecommendationSlackMemberSource.own_messages(read, @now)
    own
  end

  test "only a public owner message with matching channel and timestamp can be quoted" do
    msg = slack_message("Can we switch PionRelay back?")

    for {sample, visible} <- [
          {msg, true},
          {put_in(msg, ["channel", "is_private"], true), false},
          {put_in(msg, ["channel", "is_im"], true), false},
          {%{msg | "ts" => "1795000002.000001"}, false}
        ] do
      own = read_own(sample, "Release plan")
      assert build_ongoing([own]) =~ msg["text"] == visible
    end
  end

  test "partial search hits need a matching public channel and share one bounded lookup" do
    parent = self()

    matches =
      for i <- 1..22, j <- 1..2 do
        %{
          "channel" => %{"id" => "C#{i}", "name" => "dev#{i}"},
          "user" => "U1",
          "ts" => "179500000#{j}.000001",
          "text" => "换了 auth token 了",
          "permalink" => "https://acme.slack.com/archives/C#{i}/p179500000#{j}000001"
        }
      end

    read = fn "GET", url, _ ->
      uri = URI.parse(url)

      case uri.path do
        "/api/auth.test" ->
          {:ok, %{"ok" => true, "user_id" => "U1", "team_id" => "TTEST"}}

        "/api/search.messages" ->
          {:ok, %{"ok" => true, "messages" => %{"matches" => matches}}}

        "/api/conversations.info" ->
          id = URI.decode_query(uri.query)["channel"]
          send(parent, {:lookup, id})

          channel = %{
            "id" => id,
            "name" => "public-dev",
            "is_channel" => true,
            "is_private" => false
          }

          case id do
            "C1" -> {:ok, %{"ok" => true, "channel" => channel}}
            "C2" -> {:ok, %{"ok" => true, "channel" => %{channel | "id" => "C1"}}}
            "C3" -> {:ok, %{"ok" => true, "channel" => %{channel | "is_private" => true}}}
            "C4" -> {:ok, %{"ok" => true, "channel" => Map.delete(channel, "is_private")}}
            _ -> {:error, :timeout}
          end
      end
    end

    assert {:ok, own, _} = CommaWeb.RecommendationSlackMemberSource.own_messages(read, @now)

    for i <- 1..20 do
      id = "C#{i}"
      assert_received {:lookup, ^id}
    end

    refute_received {:lookup, _}

    input = MemberPortrait.input(own, [], [], "lin")
    assert input["activeChannels"] == [%{"channel" => "#public-dev", "count" => 2}]
    assert Enum.filter(input["ownMessages"], & &1["text"]) == Enum.take(own, 2)
  end

  test "credential values stay out of owner text, thread context and generated entries" do
    for value <- [
          "auth token=fixture-only-abcdefgh",
          "Bearer fixture-only-abcdef",
          "sk-" <> String.duplicate("a", 32),
          "ghp_" <> String.duplicate("a", 32)
        ] do
      msg = Map.merge(@public, %{"permalink" => @url, "channel" => "ops", "text" => value})
      input = MemberPortrait.input([msg], [], [], "lin")
      refute hd(input["ownMessages"])["text"]
      refute input["activeChannels"]

      safe = Map.merge(msg, %{"text" => "Renewed the patrol token", "thread" => value})
      input = MemberPortrait.input([safe], [], [], "lin")
      assert hd(input["ownMessages"])["text"] == safe["text"]
      refute hd(input["ownMessages"])["thread"]

      entry = %{"kind" => "duty", "text" => value, "evidence" => [@url]}
      assert {:ok, []} = MemberPortrait.build(%{"entries" => [entry]}, input, ~D[2026-12-22])
    end
  end

  for {type, flags} <- [
        {"DM", %{"direct" => true, "source" => "slack"}},
        {"private channel", %{"public" => false, "direct" => false, "source" => "slack"}},
        {"unknown", %{}}
      ] do
    test "no #{type} text enters the portrait" do
      for text <- ["Your code is 123456", "4242 4242 4242 4242 exp 09/29", "下周我要离职，请先保密"] do
        message = Map.merge(unquote(Macro.escape(flags)), %{"text" => text, "permalink" => @url})
        note = build_ongoing([message])
        refute note =~ text
        assert MemberPortrait.statements(note) == []
      end
    end
  end

  for source <- ["lark", "feishu", "slack"] do
    test "a shared #{source} URL cannot pair a quote with a different message's watch" do
      source = unquote(source)

      url =
        unquote(
          if source == "slack",
            do: @url,
            else: "https://applink.larksuite.com/client/chat/open?openChatId=oc_42"
        )

      messages =
        for text <- ["Launch PionRelay", "Lunch tomorrow?"],
            do: Map.merge(@public, %{"permalink" => url, "source" => source, "text" => text})

      assert build_ongoing(messages) |> MemberPortrait.statements() == []
    end
  end

  for kind <- ~w(preference duty interest alias place exclusion ongoing) do
    test "#{kind} rejects restricted sources, even mixed with a valid fact" do
      for flags <- [
            %{"direct" => true, "source" => "slack"},
            %{"direct" => false, "source" => "slack", "public" => false},
            %{}
          ] do
        text = "下周我要离职，请先保密"
        msg = Map.merge(flags, %{"permalink" => @url, "text" => text})
        input = %{"ownMessages" => [msg], "facts" => ["Another project"]}

        for refs <- [[@url], [@url, "facts"]] do
          entry = %{"kind" => unquote(kind), "text" => text, "evidence" => refs}
          assert {:ok, []} = MemberPortrait.build(%{"entries" => [entry]}, input, ~D[2026-12-22])
        end
      end
    end
  end

  for {scenario, text} <- [
        {"separated from the cue", "Use this code to verify your email: 123456"},
        {"in a pair", "Use 123456 to verify your account. Use 654321 to verify your email."}
      ] do
    test "verification codes #{scenario} stay out of quotes, parent context and duties" do
      text = unquote(text)
      own = read_own(slack_message(text), "Release plan")
      assert own["text"] == text
      assert MemberPortrait.statements(build_ongoing([own])) == []
      refute hd(MemberPortrait.input([own], [], [], "lin")["ownMessages"])["text"]

      reply = read_own(slack_message("Track PionRelay"), text)
      assert reply["thread"] == text
      input = MemberPortrait.input([reply], [], [], "lin")
      assert hd(input["ownMessages"])["text"] == reply["text"]
      refute hd(input["ownMessages"])["thread"]

      duty = %{"kind" => "duty", "text" => text, "evidence" => [@url]}
      assert {:ok, []} = MemberPortrait.build(%{"entries" => [duty]}, input, ~D[2026-12-22])
    end
  end

  test "a public work update keeps its six-digit ticket or build number" do
    for text <- ["跟进工单 123456 的上线回归", "Build 654321 passed", "PR #123456 is ready"] do
      msg = read_own(slack_message(text), "Release plan")
      assert build_ongoing([msg]) =~ "“#{text}”"
    end
  end

  for kind <- ~w(ongoing preference duty) do
    test "#{kind} cannot persist sensitive public messages" do
      for text <- [
            "验证码 123456",
            "OTP 654321",
            "12345678 completes the email verification.",
            "Verify this account with 1234567.",
            "Your code is 123456",
            "123456",
            "4242 4242 4242 4242 exp 09/29",
            "4111111111111111",
            "有效期 09/29"
          ] do
        msg = Map.merge(@public, %{"permalink" => @url, "text" => text})
        input = MemberPortrait.input([msg], [], [], "lin")
        refute hd(input["ownMessages"])["text"]
        entry = %{"kind" => unquote(kind), "text" => text, "evidence" => [@url]}
        safe = Map.put(msg, "text", "Track PionRelay")

        assert {:ok, []} =
                 MemberPortrait.build(
                   %{"entries" => [entry]},
                   %{"ownMessages" => [safe]},
                   ~D[2026-12-22]
                 )

        assert {:ok, []} =
                 MemberPortrait.build(
                   %{"entries" => [entry]},
                   %{"ownMessages" => [msg]},
                   ~D[2026-12-22]
                 )
      end
    end
  end

  for kind <- ~w(preference duty) do
    test "#{kind} cannot reuse an ambiguous chat URL or its watch terms" do
      for source <- ~w(feishu lark) do
        url = "https://applink.#{source}.com/client/chat/open?openChatId=oc_42"

        messages =
          for text <- ["Ship PionRelay", "Lunch tomorrow?"],
              do: Map.merge(@public, %{"source" => source, "permalink" => url, "text" => text})

        input = %{"ownMessages" => messages, "facts" => ["Works on AeroGuard"]}

        entry = %{
          "kind" => unquote(kind),
          "text" => "Lunch tomorrow?",
          "evidence" => [url],
          "watch" => ["term:PionRelay"]
        }

        assert {:ok, []} = MemberPortrait.build(%{"entries" => [entry]}, input, ~D[2026-12-22])
        clean = %{entry | "evidence" => ["facts"], "text" => "Works on AeroGuard"}

        assert {:ok, [kept]} =
                 MemberPortrait.build(%{"entries" => [clean]}, input, ~D[2026-12-22])

        refute kept["watch"]
      end
    end
  end

  test "a single chat message can supply a topic without copying its body into a duty or watch" do
    url = "https://applink.feishu.cn/client/chat/open?openChatId=oc_42"
    body = "Ship PionRelay"
    msg = Map.merge(@public, %{"source" => "feishu", "permalink" => url, "text" => body})

    entry = %{
      "kind" => "duty",
      "text" => body,
      "evidence" => [url],
      "watch" => ["term:" <> body, "term:PionRelay"]
    }

    assert {:ok, [kept]} =
             MemberPortrait.build(
               %{"entries" => [entry]},
               %{"ownMessages" => [msg]},
               ~D[2026-12-22]
             )

    assert kept["watch"] == ["term:PionRelay"]
    refute kept["text"] =~ body
  end

  test "private messages cannot supply watch terms for an unrelated duty" do
    msg = %{"direct" => true, "permalink" => @url, "text" => "Ship PionRelay"}
    input = MemberPortrait.input([msg], [], [%{"text" => "Owns AeroGuard"}], "lin")

    entry = %{
      "kind" => "duty",
      "text" => "Owns AeroGuard",
      "evidence" => ["facts"],
      "watch" => ["term:PionRelay", "term:AeroGuard"]
    }

    assert {:ok, [kept]} = MemberPortrait.build(%{"entries" => [entry]}, input, ~D[2026-12-22])
    assert kept["watch"] == ["term:AeroGuard"]
  end

  test "screening skips an unsupported historical assertion with no watch" do
    entry = %{
      "kind" => "ongoing",
      "text" => "You required network fallback before release.",
      "seen" => ~D[2026-12-22]
    }

    statements = MemberPortrait.render_note("", [entry], "en") |> MemberPortrait.statements()
    refute MemberPortrait.input([], [], statements, "lin")["previous"]
    assert MemberPortrait.view(statements) == []
    assert MemberPortrait.select_for_pregate(statements, %{}) == []
  end

  for {name, note} <- [
        {"inline", "AeroGuard <!-- comma:portrait --> DeltaBridge"},
        {"incomplete",
         "AeroGuard\n<!-- comma:portrait -->\n- About you · duty: PionRelay · 2026-12-22\nDeltaBridge"},
        {"annotated",
         "AeroGuard\n<!-- comma:portrait: generated automatically -->\nPionRelay\n<!-- /comma:portrait -->\nDeltaBridge"}
      ] do
    test "research preserves handwritten text around #{name} markers" do
      env =
        ProactiveResearch.from_replay(%{
          "memory" => [%{"path" => "/memory/semantic/user.md", "text" => unquote(note)}]
        })

      for term <- ~w(AeroGuard DeltaBridge PionRelay) do
        auto =
          ProactiveResearch.local_context(
            %{"title" => term, "matchedPortraitTerms" => [term]},
            env
          )

        for matches <- [auto, env.memory.(term)],
            do: assert(matches != [] == (term != "PionRelay"))
      end
    end
  end

  for source <- ~w(paraphrase parent question) do
    test "ongoing work retains only the cited owner question for #{source}" do
      url = "https://acme.slack.com/archives/C1/p1795000000000001"
      question = "Can we switch the update channel back?"
      parent = "Require PionRelay rollback."
      claim = "Requires network backend rollback before release."

      own = [
        Map.merge(@public, %{"permalink" => url, "text" => question, "thread" => parent}),
        %{"permalink" => url <> "2", "text" => claim}
      ]

      input = MemberPortrait.input(own, [], [], "lin")

      text = %{"paraphrase" => claim, "parent" => parent, "question" => question}[unquote(source)]

      entry = %{
        "kind" => "ongoing",
        "text" => text,
        "evidence" => [url],
        "watch" => ["term:PionRelay"]
      }

      assert {:ok, entries} = MemberPortrait.build(%{"entries" => [entry]}, input, ~D[2026-12-22])
      statements = MemberPortrait.render_note("", entries, "en") |> MemberPortrait.statements()
      view = MemberPortrait.view(statements) |> Enum.join()
      refute view =~ claim
      refute view =~ parent
      assert view =~ question
      assert view =~ url
      refute "PionRelay" in MemberPortrait.targets(statements)["terms"]

      previous = MemberPortrait.input([], [], statements, "lin")
      [copy] = previous["previous"]
      unchanged = Map.take(copy, ~w(kind text)) |> Map.put("evidence", ["previous"])

      assert {:ok, [retained]} =
               MemberPortrait.build(%{"entries" => [unchanged]}, previous, ~D[2026-12-23])

      assert retained["source"] == url
      assert retained["seen"] == ~D[2026-12-22]
    end
  end

  test "a previous inference keeps its watch term without asserting an owner requirement" do
    entry = %{
      "kind" => "ongoing",
      "text" => "Requires network backend rollback before release.",
      "watch" => ["term:PionRelay"],
      "seen" => ~D[2026-12-22]
    }

    statements = MemberPortrait.render_note("", [entry], "en") |> MemberPortrait.statements()
    assert "PionRelay" in MemberPortrait.targets(statements)["terms"]

    for lines <- [
          MemberPortrait.view(statements),
          MemberPortrait.select_for_pregate(statements, %{})
        ] do
      assert Enum.join(lines) =~ "PionRelay"
      refute Enum.join(lines) =~ entry["text"]
    end
  end

  test "automatic and explicit research find manual notes on both sides of the portrait only" do
    entry = %{
      "kind" => "duty",
      "text" => "Maintains PionRelay migration in TestFlight",
      "seen" => ~D[2026-12-22]
    }

    note =
      MemberPortrait.render_note("Manual AeroGuard rotation", [entry], "en") <>
        "Manual DeltaBridge rollout"

    env =
      ProactiveResearch.from_replay(%{
        "memory" => [
          %{"path" => "/memory/semantic/user.md", "text" => note},
          %{"path" => "/memory/semantic/team.md", "text" => "Manual ZebraCache rotation"}
        ]
      })

    matter = %{"title" => entry["text"], "id" => "m1"}
    input = ProactiveCheck.attention_input([matter], [], MemberPortrait.statements(note))
    assert Enum.join(input["member"]) =~ "PionRelay"
    assert ProactiveResearch.local_context(matter, env) == []
    assert env.memory.("PionRelay") == []

    for term <- ~w(AeroGuard DeltaBridge ZebraCache) do
      found =
        ProactiveResearch.local_context(%{"title" => term, "matchedPortraitTerms" => [term]}, env)

      assert Enum.any?(found, &(&1["excerpt"] =~ term))
      refute Jason.encode!(found) =~ "PionRelay"
      assert Enum.any?(env.memory.(term), &(&1["excerpt"] =~ term))
    end
  end
end
