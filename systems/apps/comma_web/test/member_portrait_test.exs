defmodule CommaWeb.MemberPortraitTest do
  use ExUnit.Case, async: true

  alias CommaWeb.MemberPortrait

  test "feedback_signals captures dismissed card on the first Home message and never duplicates the last message" do
    now_ms = 1_795_000_000_000

    mail_interactions = %{
      "slack:card-1" => %{
        "automatic" => true,
        "account_id" => "slack",
        "home_message_id" => "msg-agent-1",
        "subject" => "Weekly marketing newsletter",
        "channel" => "marketing",
        "source_url" => "https://acme.slack.com/archives/C1/p1",
        "state" => "active",
        "changed_at" => now_ms
      },
      "slack:card-2" => %{
        "automatic" => true,
        "account_id" => "slack",
        "home_message_id" => "msg-agent-2",
        "subject" => "Office snack survey",
        "channel" => "random",
        "source_url" => "https://acme.slack.com/archives/C2/p2",
        "state" => "active",
        "changed_at" => now_ms
      }
    }

    dismissal = fn id, reply_to ->
      %{
        "id" => id,
        "kind" => "message",
        "actor_type" => "user",
        "reply_to_message_id" => reply_to,
        "metadata" => %{"message_type" => "text"},
        "content" => [%{"type" => "question_answer", "action" => "close"}]
      }
    end

    # First message in the Home window is a direct reply dismissal (no prior message in slice).
    messages = [
      dismissal.("u-1", "msg-agent-1"),
      %{"id" => "msg-agent-2", "kind" => "message", "actor_type" => "agent"},
      dismissal.("u-2", nil)
    ]

    signals = MemberPortrait.feedback_signals(nil, [], mail_interactions, messages, now_ms)
    subjects = Enum.map(signals, & &1["subject"])

    assert subjects == ["Weekly marketing newsletter", "Office snack survey"]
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
end
