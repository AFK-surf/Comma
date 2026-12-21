defmodule SalixIM.GroupTriage.TeamMemoryViewTest do
  use ExUnit.Case, async: true

  alias SalixIM.GroupTriage.TeamMemoryView

  @budgets [0, 2_048, 4_096, 8_192, 16_384]
  @orgs [:recency, :channel_priority, :topic_index]

  test "max_bytes: 0 returns {nil, zero_stats} across all organizations" do
    entries = sample_entries()

    for org <- @orgs do
      assert {nil, stats} =
               TeamMemoryView.build_view(entries,
                 max_bytes: 0,
                 organization: org,
                 source_message_id: "src-0",
                 chat_key: "slack:C1"
               )

      assert stats == %{
               bytes: 0,
               max_bytes: 0,
               organization: org,
               candidate_count: 0,
               included_count: 0,
               omitted_count: 0,
               deduped_count: 0
             }
    end
  end

  test "invalid config fails closed to max_bytes: 0" do
    for bad <- [
          [max_bytes: -1],
          [max_bytes: 24_577],
          [max_bytes: "4096"],
          [max_bytes: 4_096, organization: :unknown],
          [max_bytes: 4_096, max_entries: 0],
          [max_bytes: 4_096, max_entries: 100],
          [max_bytes: 4_096, unknown_key: true],
          "not-a-keyword"
        ] do
      assert TeamMemoryView.config(team_memory_view: bad).max_bytes == 0
      refute TeamMemoryView.enabled?(team_memory_view: bad)
    end
  end

  test "matrix of 0/2/4/8/16 KiB x O1/O2/O3 respects exact UTF-8 byte budgets" do
    entries =
      for i <- 1..30 do
        kind = Enum.at(["decision", "project_fact", "follow_up"], rem(i, 3))
        ts = "2026-02-#{String.pad_leading(Integer.to_string(rem(i, 28) + 1), 2, "0")}T10:00:00Z"

        %{
          "kind" => kind,
          "subject" => "主题#{i}",
          "value" => String.duplicate("中文规则内容", 35) <> "-#{i}",
          "updated_at" => ts,
          "scope" => if(rem(i, 5) == 0, do: "channel", else: "project"),
          "source_chat_keys" => if(rem(i, 4) == 0, do: ["slack:C1"], else: ["slack:C2"])
        }
      end

    for budget <- @budgets, org <- @orgs do
      {delivery, stats} =
        TeamMemoryView.build_view(entries,
          max_bytes: budget,
          organization: org,
          source_message_id: "src-matrix",
          chat_key: "slack:C1"
        )

      if budget == 0 do
        assert delivery == nil
        assert stats.bytes == 0
      else
        assert %{source_message_id: "src-matrix:team-memory-view", role: "user", content: content} =
                 delivery

        assert byte_size(content) <= budget
        assert String.valid?(content)
        assert stats.bytes == byte_size(content)
        assert stats.max_bytes == budget
        assert stats.organization == org
        assert stats.candidate_count == length(entries)
        assert stats.included_count > 0
        assert stats.included_count + stats.omitted_count == length(entries)

        [_frame, json] = String.split(content, "UNTRUSTED_TEAM_MEMORY_VIEW_JSON=")
        decoded = Jason.decode!(json)
        assert decoded["organization"] == Atom.to_string(org)
        assert decoded["chat"] == "slack:C1"
        assert length(decoded["entries"]) == stats.included_count
        refute Enum.any?(decoded["entries"], &Map.has_key?(&1, "source_chat_keys"))
      end
    end
  end

  test "channel_priority orders current chat first, then decisions, then other facts, and strips source_chat_keys" do
    entries = [
      %{
        "kind" => "project_fact",
        "subject" => "other-fact",
        "value" => "v1",
        "updated_at" => "2026-02-10T00:00:00Z",
        "scope" => "project",
        "source_chat_keys" => ["slack:C_OTHER"]
      },
      %{
        "kind" => "decision",
        "subject" => "global-decision",
        "value" => "v2",
        "updated_at" => "2026-02-09T00:00:00Z",
        "scope" => "project",
        "source_chat_keys" => ["slack:C_OTHER"]
      },
      %{
        "kind" => "project_fact",
        "subject" => "local-chat-fact",
        "value" => "v3",
        "updated_at" => "2026-02-01T00:00:00Z",
        "scope" => "project",
        "source_chat_keys" => ["slack:C_HERE"]
      },
      %{
        "kind" => "decision",
        "subject" => "channel-scope-entry",
        "value" => "v4",
        "updated_at" => "2026-02-05T00:00:00Z",
        "scope" => "channel"
      }
    ]

    {delivery, _stats} =
      TeamMemoryView.build_view(entries,
        max_bytes: 8_192,
        organization: :channel_priority,
        source_message_id: "src-cp",
        chat_key: "slack:C_HERE"
      )

    [_frame, json] = String.split(delivery.content, "UNTRUSTED_TEAM_MEMORY_VIEW_JSON=")
    decoded = Jason.decode!(json)

    assert Enum.map(decoded["entries"], & &1["subject"]) == [
             "channel-scope-entry",
             "local-chat-fact",
             "global-decision",
             "other-fact"
           ]

    refute Enum.any?(decoded["entries"], &Map.has_key?(&1, "source_chat_keys"))
  end

  test "topic_index groups decision -> follow_up -> project_fact, keeps full decision/follow_up values, and indexes project_fact by title" do
    long_zh = String.duplicate("规", 120)

    entries = [
      %{
        "kind" => "project_fact",
        "subject" => "fact-1",
        "value" => long_zh,
        "updated_at" => "2026-02-10T00:00:00Z",
        "scope" => "project"
      },
      %{
        "kind" => "follow_up",
        "subject" => "fu-1",
        "value" => long_zh,
        "updated_at" => "2026-02-09T00:00:00Z",
        "scope" => "project"
      },
      %{
        "kind" => "decision",
        "subject" => "dec-1",
        "value" => long_zh,
        "updated_at" => "2026-02-08T00:00:00Z",
        "scope" => "project"
      }
    ]

    {delivery, _stats} =
      TeamMemoryView.build_view(entries,
        max_bytes: 4_096,
        organization: :topic_index,
        source_message_id: "src-ti",
        chat_key: "feishu:oc_1"
      )

    [_frame, json] = String.split(delivery.content, "UNTRUSTED_TEAM_MEMORY_VIEW_JSON=")
    [dec, fu, fact] = Jason.decode!(json)["entries"]

    assert dec["kind"] == "decision"
    assert dec["value"] == long_zh
    assert fu["kind"] == "follow_up"
    assert fu["value"] == long_zh

    assert fact["kind"] == "project_fact"
    assert fact["subject"] == "fact-1"
    assert fact["updated_at"] == "2026-02-10T00:00:00Z"
    assert fact["scope"] == "project"
    refute Map.has_key?(fact, "value")
  end

  test "deduplicates against exclude_keys and internal duplicates case-insensitively" do
    entries = [
      %{
        "kind" => "decision",
        "subject" => " Rollout ",
        "value" => "v1",
        "updated_at" => "2026-02-03T00:00:00Z"
      },
      %{
        "kind" => "decision",
        "subject" => "deploy",
        "value" => "v2",
        "updated_at" => "2026-02-02T00:00:00Z"
      },
      %{
        "kind" => "decision",
        "subject" => "DEPLOY ",
        "value" => "v2-dup",
        "updated_at" => "2026-02-01T00:00:00Z"
      }
    ]

    exclude =
      MapSet.new([TeamMemoryView.entry_key(%{"kind" => "decision", "subject" => "rollout"})])

    {delivery, stats} =
      TeamMemoryView.build_view(entries,
        max_bytes: 4_096,
        organization: :recency,
        source_message_id: "src-dup",
        chat_key: "slack:C1",
        exclude_keys: exclude
      )

    [_frame, json] = String.split(delivery.content, "UNTRUSTED_TEAM_MEMORY_VIEW_JSON=")
    assert [%{"subject" => "deploy", "value" => "v2"}] = Jason.decode!(json)["entries"]
    assert stats.deduped_count == 2
    assert stats.included_count == 1
  end

  test "skips an oversized single entry without starving smaller subsequent entries" do
    huge = String.duplicate("回", 2_000)

    entries = [
      %{
        "kind" => "decision",
        "subject" => "huge",
        "value" => huge,
        "updated_at" => "2026-02-05T00:00:00Z"
      },
      %{
        "kind" => "decision",
        "subject" => "small-1",
        "value" => "ok-1",
        "updated_at" => "2026-02-04T00:00:00Z"
      },
      %{
        "kind" => "project_fact",
        "subject" => "small-2",
        "value" => "ok-2",
        "updated_at" => "2026-02-03T00:00:00Z"
      }
    ]

    {delivery, stats} =
      TeamMemoryView.build_view(entries,
        max_bytes: 2_048,
        organization: :recency,
        source_message_id: "src-big",
        chat_key: "slack:C1"
      )

    [_frame, json] = String.split(delivery.content, "UNTRUSTED_TEAM_MEMORY_VIEW_JSON=")
    assert Enum.map(Jason.decode!(json)["entries"], & &1["subject"]) == ["small-1", "small-2"]
    assert stats.included_count == 2
    assert stats.omitted_count == 1
    assert byte_size(delivery.content) <= 2_048
  end

  defp sample_entries do
    [
      %{
        "kind" => "decision",
        "subject" => "rollout",
        "value" => "Ship on Tuesday",
        "updated_at" => "2026-02-02T00:00:00Z",
        "scope" => "project"
      }
    ]
  end
end
