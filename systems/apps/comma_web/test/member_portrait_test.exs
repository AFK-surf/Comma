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

  test "targets and web_radar_terms exclude preference watch targets while keeping duty/ongoing targets" do
    statements = [
      %{
        "text" =>
          "关于你 · 职责: 负责核心网关维护 · 2026-12-01 · watch: #eng-ops, repo:acme/gateway, term:FalconGW"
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
    assert targets["work_terms"] == ["FalconGW"]
    assert targets["terms"] == ["FalconGW", "Silksong"]

    refute "random-deals" in targets["channels"]
    refute "acme/promo" in targets["repos"]
    refute "FlashDeal" in targets["work_terms"]
    refute "FlashDeal" in targets["terms"]

    radar = MemberPortrait.web_radar_terms(statements)
    assert radar == ["FalconGW"]
    refute "FlashDeal" in radar
    refute "Silksong" in radar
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
end
