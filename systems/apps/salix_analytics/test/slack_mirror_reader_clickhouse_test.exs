defmodule SalixAnalytics.SlackMirrorReaderClickHouseTest do
  use SystemsClock.Case, async: false

  @moduletag :clickhouse

  alias SalixAnalytics.SlackMirror.Reader

  @clickhouse_url System.get_env("SALIX_TEST_CLICKHOUSE_URL", "http://127.0.0.1:8123/")

  setup do
    database = "slack_mirror_reader_test_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    previous = SystemsRuntime.get_env(:salix_analytics, :clickhouse)

    query!("CREATE DATABASE #{database}")
    migrate!(database)

    assert "DateTime64(3)" ==
             query!(
               "SELECT type FROM system.columns WHERE database = '#{database}' AND table = 'slack_messages' AND name = 'ingest_at' FORMAT TSV"
             )
             |> String.trim()

    SystemsRuntime.put_env(:salix_analytics, :clickhouse,
      base_url: @clickhouse_url,
      table: "#{database}.events"
    )

    on_exit(fn ->
      query!("DROP DATABASE IF EXISTS #{database}")

      if is_nil(previous) do
        SystemsRuntime.delete_env(:salix_analytics, :clickhouse)
      else
        SystemsRuntime.put_env(:salix_analytics, :clickhouse, previous)
      end
    end)

    {:ok, database: database}
  end

  test "low milliseconds remain valid zero-padded ISO8601 timestamps", %{database: database} do
    for fraction <- ["001", "010", "042"] do
      row =
        message_row(ingest_at: "2026-09-02 05:38:41.#{fraction}")
        |> Map.put("channel_id", "C#{fraction}")

      insert_rows!(database, "slack_messages", [row])
      scope = Map.take(row, ~w(tenant_id workspace_id channel_id))

      assert {:ok, states} = Reader.latest_states(scope, [row["message_ts_us"]])
      timestamp = states[row["message_ts_us"]]["ingest_at"]
      assert timestamp == "2026-09-02T05:38:41.#{fraction}Z"
      refute String.contains?(timestamp, <<0>>)
      assert {:ok, _, 0} = DateTime.from_iso8601(timestamp)
    end
  end

  test "production reader query families execute against the migrated ClickHouse schema", %{
    database: database
  } do
    root = message_row(ingest_at: "2026-09-02 05:38:41.042")

    reply =
      message_row(
        message_ts_us: 1_700_000_001_000_002,
        message_ts: "1700000001.000002",
        thread_ts: root["message_ts"],
        version: 3_400_000_002_000_004,
        text: "thread reply",
        ingest_at: "2026-09-02 05:38:42.456"
      )

    insert_rows!(database, "slack_messages", [root, reply])
    insert_rows!(database, "slack_message_payloads", [payload_row(root), payload_row(reply)])
    insert_rows!(database, "slack_message_reaction_deltas", [reaction_row(reply)])

    insert_rows!(database, "slack_message_event_triggers", [trigger_row(root), trigger_row(reply)])

    scope = %{
      "tenant_id" => root["tenant_id"],
      "workspace_id" => root["workspace_id"],
      "channel_id" => root["channel_id"]
    }

    assert {:ok, tail} = Reader.tail(scope)

    assert tail == %{
             "ingest_at" => "2026-09-02T05:38:42.456Z",
             "message_ts_us" => reply["message_ts_us"],
             "version" => reply["version"]
           }

    window = %{
      "lower_bound" => %{
        "ingest_at" => "1970-01-01T00:00:00.000Z",
        "message_ts_us" => 0,
        "version" => 0
      },
      "page_after" => nil,
      "tail" => tail
    }

    assert {:ok, %{rows: [first_change], next_cursor: first_cursor, has_more?: true}} =
             Reader.list_changes(scope, window, 1)

    assert first_change["ingest_at"] == "2026-09-02T05:38:41.042Z"
    assert first_cursor == Map.take(first_change, ~w(ingest_at message_ts_us version))

    assert {:ok, %{rows: [second_change], next_cursor: second_cursor, has_more?: false}} =
             Reader.list_changes(scope, %{window | "page_after" => first_cursor}, 1)

    assert second_change["ingest_at"] == "2026-09-02T05:38:42.456Z"
    assert second_cursor == Map.take(second_change, ~w(ingest_at message_ts_us version))

    assert {:ok, latest} =
             Reader.latest_states(scope, [root["message_ts_us"], reply["message_ts_us"]])

    assert latest[root["message_ts_us"]]["ingest_at"] == "2026-09-02T05:38:41.042Z"
    assert latest[reply["message_ts_us"]]["ingest_at"] == "2026-09-02T05:38:42.456Z"

    assert {:ok,
            %{
              messages: [thread_root, thread_reply],
              reactions: [reaction],
              complete?: true,
              truncated_reason: nil
            }} = Reader.read_thread(scope, root["message_ts"], limit: 20, max_bytes: 4_096)

    assert thread_root["ingest_at"] == "2026-09-02T05:38:41.042Z"
    assert thread_reply["ingest_at"] == "2026-09-02T05:38:42.456Z"

    assert reaction == %{
             "message_ts_us" => reply["message_ts_us"],
             "message_ts" => reply["message_ts"],
             "reaction" => "eyes",
             "count" => 1
           }

    assert {:ok, %{messages: [history_message], has_more?: false}} =
             Reader.history(scope, limit: 1)

    assert history_message["ts"] == root["message_ts"]
    # The parent payload predates the reply. Onboarding must still discover
    # its archived reply stream rather than trust the stale payload count.
    assert history_message["reply_count"] == 1

    assert {:ok, %{messages: reply_messages, has_more?: false}} =
             Reader.replies(scope, root["message_ts"], limit: 20)

    assert Enum.map(reply_messages, & &1["ts"]) == [root["message_ts"], reply["message_ts"]]

    workspace_scope = Map.take(scope, ~w(tenant_id workspace_id))

    assert {:ok, %{messages: [search_message], has_more?: false}} =
             Reader.search(workspace_scope,
               patterns: ["%thread%"],
               channel_id: scope["channel_id"],
               limit: 20
             )

    assert search_message["ts"] == reply["message_ts"]

    # A reply in another workspace and a deleted reply cannot inflate the
    # selected channel's count, even when timestamps and thread ids match.
    foreign = Map.put(reply, "workspace_id", "T_OTHER")
    deleted = reply |> Map.put("deleted", true) |> Map.update!("version", &(&1 + 1))
    insert_rows!(database, "slack_messages", [foreign, deleted])
    assert {:ok, %{messages: [parent]}} = Reader.history(scope, limit: 1)
    assert parent["reply_count"] == 0
  end

  test "thread_participation names the given threads the actor wrote in", %{
    database: database
  } do
    root = message_row(thread_ts: "1700000000.000001")

    reply =
      message_row(
        message_ts_us: 1_700_000_001_000_002,
        message_ts: "1700000001.000002",
        thread_ts: "1699999000.000001"
      )

    other = %{
      message_row(message_ts_us: 1_700_000_002_000_003, message_ts: "1700000002.000003")
      | "actor_id" => "U_OTHER"
    }

    deleted =
      message_row(
        message_ts_us: 1_700_000_003_000_004,
        message_ts: "1700000003.000004",
        thread_ts: "1699999500.000001"
      )
      |> Map.put("deleted", true)

    insert_rows!(database, "slack_messages", [root, reply, other, deleted])
    scope = %{"tenant_id" => "tenant-atlas", "workspace_id" => "T_ATLAS"}

    asked = [
      {"C_ATLAS", "1700000000.000001"},
      {"C_ATLAS", "1699999000.000001"},
      {"C_ATLAS", "1700000002.000003"},
      {"C_ATLAS", "1699999500.000001"},
      {"C_ELSEWHERE", "1699999000.000001"}
    ]

    assert {:ok, wrote} = Reader.thread_participation(scope, "U_HUMAN", asked)

    assert Enum.sort(wrote) == [
             {"C_ATLAS", "1699999000.000001"},
             {"C_ATLAS", "1700000000.000001"}
           ]

    assert Reader.thread_participation(scope, "U_HUMAN", [{"C'X", "1.000001"}]) ==
             {:error, :invalid_slack_mirror_read}
  end

  test "actor_channel_counts counts each actor's live messages per channel", %{
    database: database
  } do
    rows =
      for {ts_us, channel, actor} <- [
            {1_700_000_000_000_001, "C_ATLAS", "U_HUMAN"},
            {1_700_000_001_000_001, "C_ATLAS", "U_HUMAN"},
            {1_700_000_002_000_001, "C_OTHER", "U_HUMAN"},
            {1_700_000_003_000_001, "C_ATLAS", "U_OTHER"},
            {1_600_000_000_000_001, "C_ATLAS", "U_HUMAN"}
          ] do
        message_row(message_ts_us: ts_us, message_ts: "#{div(ts_us, 1_000_000)}.000001")
        |> Map.merge(%{"channel_id" => channel, "actor_id" => actor})
      end

    insert_rows!(database, "slack_messages", rows)
    scope = %{"tenant_id" => "tenant-atlas", "workspace_id" => "T_ATLAS"}

    assert {:ok, counts} =
             Reader.actor_channel_counts(
               scope,
               ["U_HUMAN"],
               ["C_ATLAS", "C_OTHER"],
               1_699_000_000_000_000
             )

    assert Enum.sort(counts) == [{"C_ATLAS", "U_HUMAN", 2}, {"C_OTHER", "U_HUMAN", 1}]

    assert Reader.actor_channel_counts(scope, ["U'X"], ["C_ATLAS"], 0) ==
             {:error, :invalid_slack_mirror_read}
  end

  test "list_changes omits backfill while tail, history, and search still see it", %{
    database: database
  } do
    live = message_row()

    historical =
      message_row(
        message_ts_us: 1_600_000_000_000_001,
        message_ts: "1600000000.000001",
        version: 3_200_000_000_000_002,
        text: "old channel discussion",
        ingest_at: "2026-09-02 06:00:00.000"
      )
      |> Map.put("ingest_source", "backfill")

    insert_rows!(database, "slack_messages", [live, historical])
    insert_rows!(database, "slack_message_payloads", [payload_row(live), payload_row(historical)])
    insert_rows!(database, "slack_message_event_triggers", [trigger_row(live)])

    scope = %{
      "tenant_id" => live["tenant_id"],
      "workspace_id" => live["workspace_id"],
      "channel_id" => live["channel_id"]
    }

    assert {:ok, tail} = Reader.tail(scope)
    assert tail["ingest_at"] == "2026-09-02T05:38:41.123Z"
    assert tail["message_ts_us"] == live["message_ts_us"]

    window = %{
      "lower_bound" => %{
        "ingest_at" => "1970-01-01T00:00:00.000Z",
        "message_ts_us" => 0,
        "version" => 0
      },
      "page_after" => nil,
      "tail" => tail
    }

    assert {:ok, %{rows: changes, has_more?: false}} = Reader.list_changes(scope, window, 20)
    assert Enum.map(changes, & &1["message_ts_us"]) == [live["message_ts_us"]]

    assert {:ok, %{messages: history_messages}} = Reader.history(scope, limit: 20)

    assert Enum.map(history_messages, & &1["ts"]) == [
             live["message_ts"],
             historical["message_ts"]
           ]

    workspace_scope = Map.take(scope, ~w(tenant_id workspace_id))

    assert {:ok, %{messages: [search_message]}} =
             Reader.search(workspace_scope, patterns: ["%old channel%"], limit: 20)

    assert search_message["ts"] == historical["message_ts"]
  end

  test "a later backfill of the same message does not drop an unconsumed webhook trigger", %{
    database: database
  } do
    live = message_row()
    insert_rows!(database, "slack_messages", [live])
    insert_rows!(database, "slack_message_event_triggers", [trigger_row(live)])

    scope = %{
      "tenant_id" => live["tenant_id"],
      "workspace_id" => live["workspace_id"],
      "channel_id" => live["channel_id"]
    }

    {:ok, tail} = Reader.tail(scope)

    window = %{
      "lower_bound" => %{
        "ingest_at" => "1970-01-01T00:00:00.000Z",
        "message_ts_us" => 0,
        "version" => 0
      },
      "page_after" => nil,
      "tail" => tail
    }

    assert {:ok, %{rows: [first]}} = Reader.list_changes(scope, window, 20)
    assert first["message_ts_us"] == live["message_ts_us"]

    insert_rows!(database, "slack_messages", [
      live
      |> Map.put("ingest_source", "backfill")
      |> Map.put("ingest_at", "2026-09-02 06:00:01.000")
    ])

    query!("OPTIMIZE TABLE #{database}.slack_messages FINAL")

    assert {:ok, %{rows: [still]}} = Reader.list_changes(scope, window, 20)
    assert still["message_ts_us"] == live["message_ts_us"]
  end

  test "list_changes cursor stays on the trigger version after a newer message rewrite", %{
    database: database
  } do
    live = message_row()
    insert_rows!(database, "slack_messages", [live])
    insert_rows!(database, "slack_message_event_triggers", [trigger_row(live)])

    scope = %{
      "tenant_id" => live["tenant_id"],
      "workspace_id" => live["workspace_id"],
      "channel_id" => live["channel_id"]
    }

    {:ok, tail} = Reader.tail(scope)
    assert tail["version"] == live["version"]

    window = %{
      "lower_bound" => %{
        "ingest_at" => "1970-01-01T00:00:00.000Z",
        "message_ts_us" => 0,
        "version" => 0
      },
      "page_after" => nil,
      "tail" => tail
    }

    insert_rows!(database, "slack_messages", [
      live
      |> Map.put("ingest_source", "backfill")
      |> Map.put("version", live["version"] + 2)
      |> Map.put("ingest_at", "2026-09-02 06:00:01.000")
    ])

    query!("OPTIMIZE TABLE #{database}.slack_messages FINAL")

    assert {:ok, %{rows: [row], next_cursor: cursor, has_more?: false}} =
             Reader.list_changes(scope, window, 20)

    assert row["message_ts_us"] == live["message_ts_us"]
    assert row["version"] == live["version"]
    assert cursor["version"] == tail["version"]
    assert cursor["message_ts_us"] == tail["message_ts_us"]
  end

  test "search exclusions match block content, not JSON type labels", %{database: database} do
    text = "Deploy ready"

    blocks = [
      %{"type" => "section", "text" => %{"type" => "mrkdwn", "text" => text}}
    ]

    payload =
      Jason.encode!(%{
        "type" => "message",
        "ts" => "1700000000.000001",
        "text" => text,
        "blocks" => blocks
      })

    live =
      message_row(text: text)
      |> Map.put("payload", payload)
      |> Map.put("blocks", Jason.encode!(blocks))

    insert_rows!(database, "slack_messages", [live])
    insert_rows!(database, "slack_message_payloads", [payload_row(live)])

    workspace_scope = %{
      "tenant_id" => live["tenant_id"],
      "workspace_id" => live["workspace_id"]
    }

    assert {:ok, %{messages: [kept]}} =
             Reader.search(workspace_scope,
               patterns: ["%deploy%"],
               exclude_patterns: ["%type%"],
               limit: 20
             )

    assert kept["ts"] == live["message_ts"]

    assert {:ok, %{messages: []}} =
             Reader.search(workspace_scope,
               patterns: ["%deploy%"],
               exclude_patterns: ["%ready%"],
               limit: 20
             )

    assert {:ok, %{messages: [_secret_ok]}} =
             Reader.search(workspace_scope,
               patterns: ["%deploy%"],
               exclude_patterns: ["%secret%"],
               limit: 20
             )
  end

  test "backfill populates body_text without rewriting plain text, indexing button values, or shadowing side-table blocks",
       %{database: database} do
    quoted = empty_projection_message("Deploy \"secret\"", message_ts_us: 1_700_000_000_000_001)
    newline = empty_projection_message("Deploy\nsecret", message_ts_us: 1_700_000_000_000_002)
    slash = empty_projection_message("Deploy \\secret", message_ts_us: 1_700_000_000_000_003)

    plain_only =
      message_row(
        text: "Plain deploy note",
        message_ts: "1700000000.000004",
        message_ts_us: 1_700_000_000_000_004,
        version: 3_400_000_000_000_008
      )
      |> Map.put("body_text", "")

    pure_block =
      message_row(
        text: "",
        message_ts: "1700000000.000005",
        message_ts_us: 1_700_000_000_000_005,
        version: 3_400_000_000_000_010
      )
      |> Map.put("body_text", "")
      |> Map.put(
        "payload",
        Jason.encode!(%{
          "type" => "message",
          "ts" => "1700000000.000005",
          "text" => "",
          "blocks" => [
            %{
              "type" => "section",
              "text" => %{"type" => "mrkdwn", "text" => "BlockOnly 发布回滚方案"},
              "accessory" => %{
                "type" => "button",
                "text" => %{"type" => "plain_text", "text" => "Approve"},
                "value" => "internal_flag"
              }
            }
          ]
        })
      )

    pure_attachment =
      message_row(
        text: "",
        message_ts: "1700000000.000006",
        message_ts_us: 1_700_000_000_000_006,
        version: 3_400_000_000_000_012
      )
      |> Map.put("body_text", "")
      |> Map.put(
        "payload",
        Jason.encode!(%{
          "type" => "message",
          "ts" => "1700000000.000006",
          "text" => "",
          "attachments" => [
            %{
              "author_name" => "ReleaseBot",
              "footer" => "OpsFooter",
              "fields" => [%{"title" => "Env", "value" => "AttFieldValue"}]
            }
          ]
        })
      )

    # Pre-2026-09-02 row where main has empty text/body_text/payload, while
    # side table has summary text="Deploy", body_text="", and blocks="发布清单".
    # Statement 1 must NOT copy p.text into m.body_text (which would shadow
    # Statement 2's block extraction).
    side_table_blocks =
      message_row(
        text: "",
        message_ts: "1700000000.000007",
        message_ts_us: 1_700_000_000_000_007,
        version: 3_400_000_000_000_014
      )
      |> Map.put("body_text", "")
      |> Map.put("payload", "")

    side_payload =
      payload_row(side_table_blocks)
      |> Map.put("text", "Deploy")
      |> Map.put("body_text", "")
      |> Map.put(
        "payload",
        Jason.encode!(%{
          "type" => "message",
          "text" => "Deploy",
          "blocks" => [
            %{"type" => "section", "text" => %{"type" => "mrkdwn", "text" => "发布清单"}}
          ]
        })
      )

    # Pure JSON top-level {"text": "OnlyJsonTopLevel"} without blocks/attachments
    # (main & side table both have empty text/body_text, side table has payload).
    json_top_level =
      message_row(
        text: "",
        message_ts: "1700000000.000008",
        message_ts_us: 1_700_000_000_000_008,
        version: 3_400_000_000_000_016
      )
      |> Map.put("body_text", "")
      |> Map.put("payload", "")

    json_top_level_payload =
      payload_row(json_top_level)
      |> Map.put("text", "")
      |> Map.put("body_text", "")
      |> Map.put("payload", Jason.encode!(%{"text" => "OnlyJsonTopLevel"}))

    # Normal Slack message whose rich_text block mirrors text="hello".
    # Backfill must leave body_text == "" and never duplicate "hello hello".
    mirrored_rich_text =
      message_row(
        text: "hello",
        message_ts: "1700000000.000009",
        message_ts_us: 1_700_000_000_000_009,
        version: 3_400_000_000_000_018
      )
      |> Map.put("body_text", "")
      |> Map.put(
        "payload",
        Jason.encode!(%{
          "type" => "message",
          "text" => "hello",
          "blocks" => [
            %{
              "type" => "rich_text",
              "elements" => [
                %{
                  "type" => "rich_text_section",
                  "elements" => [%{"type" => "text", "text" => "hello"}]
                }
              ]
            }
          ]
        })
      )

    # Plain-text message with empty blocks: [] must also stay body_text == "".
    empty_blocks =
      message_row(
        text: "plain",
        message_ts: "1700000000.000010",
        message_ts_us: 1_700_000_000_000_010,
        version: 3_400_000_000_000_020
      )
      |> Map.put("body_text", "")
      |> Map.put(
        "payload",
        Jason.encode!(%{"type" => "message", "text" => "plain", "blocks" => []})
      )

    # Same-version & higher-version main/side summary mismatch (Astra P1-1):
    # old writer left m.text = "old writer text" while side table has "Deploy" + rich_text("发布清单").
    mismatch_same_ver =
      message_row(
        text: "old writer text",
        message_ts: "1700000000.000011",
        message_ts_us: 1_700_000_000_000_011,
        version: 3_400_000_000_000_022
      )
      |> Map.put("body_text", "")
      |> Map.put("payload", "")

    mismatch_same_ver_payload =
      payload_row(mismatch_same_ver)
      |> Map.put("text", "Deploy")
      |> Map.put("body_text", "")
      |> Map.put(
        "payload",
        Jason.encode!(%{
          "type" => "message",
          "text" => "Deploy",
          "blocks" => [
            %{
              "type" => "rich_text",
              "elements" => [
                %{
                  "type" => "rich_text_section",
                  "elements" => [%{"type" => "text", "text" => "发布清单"}]
                }
              ]
            }
          ]
        })
      )

    mismatch_higher_ver =
      message_row(
        text: "old writer text",
        message_ts: "1700000000.000012",
        message_ts_us: 1_700_000_000_000_012,
        version: 3_400_000_000_000_024
      )
      |> Map.put("body_text", "")
      |> Map.put("payload", "")

    mismatch_higher_ver_payload =
      payload_row(mismatch_higher_ver)
      |> Map.put("version", 3_400_000_000_000_026)
      |> Map.put("text", "Deploy")
      |> Map.put("body_text", "")
      |> Map.put(
        "payload",
        Jason.encode!(%{
          "type" => "message",
          "text" => "Deploy",
          "blocks" => [
            %{
              "type" => "rich_text",
              "elements" => [
                %{
                  "type" => "rich_text_section",
                  "elements" => [%{"type" => "text", "text" => "发布清单"}]
                }
              ]
            }
          ]
        })
      )

    # JSON top-level text fallback + mirrored rich_text deduplication (Astra P2):
    # both with side table and main-only must populate m.text="hello", m.body_text="" (never "hello hello").
    hello_rich_payload =
      Jason.encode!(%{
        "text" => "hello",
        "blocks" => [
          %{
            "type" => "rich_text",
            "elements" => [
              %{
                "type" => "rich_text_section",
                "elements" => [%{"type" => "text", "text" => "hello"}]
              }
            ]
          }
        ]
      })

    top_rich_with_side =
      message_row(
        text: "",
        message_ts: "1700000000.000013",
        message_ts_us: 1_700_000_000_000_013,
        version: 3_400_000_000_000_028
      )
      |> Map.put("body_text", "")
      |> Map.put("payload", "")

    top_rich_side_payload =
      payload_row(top_rich_with_side)
      |> Map.put("text", "")
      |> Map.put("body_text", "")
      |> Map.put("payload", hello_rich_payload)

    top_rich_main_only =
      message_row(
        text: "",
        message_ts: "1700000000.000014",
        message_ts_us: 1_700_000_000_000_014,
        version: 3_400_000_000_000_030
      )
      |> Map.put("body_text", "")
      |> Map.put("payload", hello_rich_payload)

    insert_rows!(database, "slack_messages", [
      quoted,
      newline,
      slash,
      plain_only,
      pure_block,
      pure_attachment,
      side_table_blocks,
      json_top_level,
      mirrored_rich_text,
      empty_blocks,
      mismatch_same_ver,
      mismatch_higher_ver,
      top_rich_with_side,
      top_rich_main_only
    ])

    insert_rows!(database, "slack_message_payloads", [
      side_payload,
      json_top_level_payload,
      mismatch_same_ver_payload,
      mismatch_higher_ver_payload,
      top_rich_side_payload
    ])

    # Run the migration SQL verbatim twice to confirm idempotency and zero cutover gap.
    run_migration!(database, "20261231000001_slack_search_indexes_and_backfill.sql")
    run_migration!(database, "20261231000001_slack_search_indexes_and_backfill.sql")

    rows_by_ts =
      query!(
        "SELECT message_ts, text, body_text FROM #{database}.slack_messages FINAL WHERE tenant_id = 'tenant-atlas' FORMAT JSONEachRow"
      )
      |> String.split("\n", trim: true)
      |> Map.new(fn line ->
        %{"message_ts" => ts, "text" => text, "body_text" => body} = Jason.decode!(line)
        {ts, %{text: text, body_text: body}}
      end)

    # Plain-text, mirrored rich_text, and empty blocks: [] rows intentionally keep body_text == "".
    assert rows_by_ts[plain_only["message_ts"]].body_text == ""
    assert rows_by_ts[mirrored_rich_text["message_ts"]].body_text == ""
    assert rows_by_ts[empty_blocks["message_ts"]].body_text == ""
    assert rows_by_ts[json_top_level["message_ts"]].text == "OnlyJsonTopLevel"
    assert rows_by_ts[json_top_level["message_ts"]].body_text == ""
    assert rows_by_ts[top_rich_with_side["message_ts"]].text == "hello"
    assert rows_by_ts[top_rich_with_side["message_ts"]].body_text == ""
    assert rows_by_ts[top_rich_main_only["message_ts"]].text == "hello"
    assert rows_by_ts[top_rich_main_only["message_ts"]].body_text == ""
    assert rows_by_ts[mismatch_same_ver["message_ts"]].text == "Deploy"
    assert rows_by_ts[mismatch_same_ver["message_ts"]].body_text == "发布清单"
    assert rows_by_ts[mismatch_higher_ver["message_ts"]].text == "Deploy"
    assert rows_by_ts[mismatch_higher_ver["message_ts"]].body_text == "发布清单"
    assert rows_by_ts[pure_block["message_ts"]].body_text =~ "BlockOnly 发布回滚方案"
    refute rows_by_ts[pure_block["message_ts"]].body_text =~ "internal_flag"
    assert rows_by_ts[pure_attachment["message_ts"]].body_text =~ "ReleaseBot"
    assert rows_by_ts[pure_attachment["message_ts"]].body_text =~ "OpsFooter"
    assert rows_by_ts[pure_attachment["message_ts"]].body_text =~ "AttFieldValue"
    assert rows_by_ts[side_table_blocks["message_ts"]].text == "Deploy"
    assert rows_by_ts[side_table_blocks["message_ts"]].body_text == "发布清单"
    assert rows_by_ts[quoted["message_ts"]].body_text =~ "Deploy \"secret\""
    assert rows_by_ts[newline["message_ts"]].body_text =~ "Deploy\nsecret"
    assert rows_by_ts[slash["message_ts"]].body_text =~ "Deploy \\secret"

    workspace_scope = %{
      "tenant_id" => quoted["tenant_id"],
      "workspace_id" => quoted["workspace_id"]
    }

    assert {:ok, %{messages: [matched_top]}} =
             Reader.search(workspace_scope, patterns: ["%onlyjsontoplevel%"], limit: 20)

    assert matched_top["ts"] == json_top_level["message_ts"]

    assert {:ok, %{messages: []}} =
             Reader.search(workspace_scope,
               patterns: ["%onlyjsontoplevel%"],
               exclude_patterns: ["%onlyjsontoplevel%"],
               limit: 20
             )

    assert {:ok, %{messages: hello_hits}} =
             Reader.search(workspace_scope, patterns: ["%hello%"], limit: 20)

    assert Enum.map(hello_hits, & &1["ts"]) |> Enum.sort() ==
             Enum.sort([
               mirrored_rich_text["message_ts"],
               top_rich_with_side["message_ts"],
               top_rich_main_only["message_ts"]
             ])

    assert {:ok, %{messages: []}} =
             Reader.search(workspace_scope, patterns: ["%hello hello%"], limit: 20)

    assert {:ok, %{messages: []}} =
             Reader.search(workspace_scope, patterns: ["%old writer text%"], limit: 20)

    assert {:ok, %{messages: [matched_plain]}} =
             Reader.search(workspace_scope, patterns: ["%plain deploy%"], limit: 20)

    assert matched_plain["ts"] == plain_only["message_ts"]

    assert {:ok, %{messages: [matched_block]}} =
             Reader.search(workspace_scope, patterns: ["%发布回滚方案%"], limit: 20)

    assert matched_block["ts"] == pure_block["message_ts"]

    assert {:ok, %{messages: []}} =
             Reader.search(workspace_scope, patterns: ["%internal_flag%"], limit: 20)

    assert {:ok, %{messages: [matched_att]}} =
             Reader.search(workspace_scope, patterns: ["%attfieldvalue%"], limit: 20)

    assert matched_att["ts"] == pure_attachment["message_ts"]

    assert {:ok, %{messages: matched_checklist}} =
             Reader.search(workspace_scope, patterns: ["%发布清单%"], limit: 20)

    assert Enum.map(matched_checklist, & &1["ts"]) |> Enum.sort() ==
             Enum.sort([
               side_table_blocks["message_ts"],
               mismatch_same_ver["message_ts"],
               mismatch_higher_ver["message_ts"]
             ])

    assert Enum.all?(matched_checklist, &(&1["text"] == "Deploy"))

    assert {:ok, %{messages: without_checklist}} =
             Reader.search(workspace_scope,
               patterns: ["%deploy%"],
               exclude_patterns: ["%发布清单%"],
               limit: 20
             )

    refute side_table_blocks["message_ts"] in Enum.map(without_checklist, & &1["ts"])
    refute mismatch_same_ver["message_ts"] in Enum.map(without_checklist, & &1["ts"])
    refute mismatch_higher_ver["message_ts"] in Enum.map(without_checklist, & &1["ts"])

    assert {:ok, %{messages: kept_non_secret}} =
             Reader.search(workspace_scope,
               patterns: ["%deploy%"],
               exclude_patterns: ["%secret%"],
               limit: 20
             )

    assert Enum.map(kept_non_secret, & &1["ts"]) |> Enum.sort() ==
             Enum.sort([
               plain_only["message_ts"],
               side_table_blocks["message_ts"],
               mismatch_same_ver["message_ts"],
               mismatch_higher_ver["message_ts"]
             ])

    assert {:ok, %{messages: kept}} =
             Reader.search(workspace_scope,
               patterns: ["%deploy%"],
               exclude_patterns: ["%type%"],
               limit: 20
             )

    assert Enum.map(kept, & &1["ts"]) |> Enum.sort() ==
             Enum.map(
               [
                 quoted,
                 newline,
                 slash,
                 plain_only,
                 side_table_blocks,
                 mismatch_same_ver,
                 mismatch_higher_ver
               ],
               & &1["message_ts"]
             )
             |> Enum.sort()
  end

  test "EXPLAIN indexes = 1 confirms idx_text_body_lower prunes monthly partitions under FINAL",
       %{database: database} do
    wait_mutations!(database)

    for {event_date, idx, body} <- [
          {"2026-07-01", 1, "ordinary july chatter"},
          {"2026-08-01", 2, "UniqueNeedleEnglish 中文索引针"},
          {"2026-09-01", 3, "ordinary september chatter"}
        ] do
      ts_us = 1_700_000_000_000_000 + idx

      row =
        message_row(
          message_ts_us: ts_us,
          message_ts: "1700000000.00000#{idx}",
          version: ts_us * 2,
          text: body
        )
        |> Map.put("event_date", event_date)

      insert_rows!(database, "slack_messages", [row])
    end

    # ClickHouse < 25.6 defaults use_skip_indexes_if_final = 0 before 25.5 exact-mode
    # PrimaryKeyExpand (>= 25.6 enables both); pass it on EXPLAIN to verify sargability safely.
    explain_en =
      query!("""
      EXPLAIN indexes = 1
      SELECT m.message_ts
      FROM #{database}.slack_messages AS m FINAL
      PREWHERE m.tenant_id = 'tenant-atlas' AND m.workspace_id = 'T_ATLAS'
      WHERE m.deleted = false
        AND (
          concat(lowerUTF8(m.text), lowerUTF8(m.body_text)) LIKE '%uniqueneedleenglish%'
          AND (lowerUTF8(m.text) LIKE '%uniqueneedleenglish%' OR lowerUTF8(m.body_text) LIKE '%uniqueneedleenglish%')
        )
      SETTINGS do_not_merge_across_partitions_select_final = 1, use_skip_indexes_if_final = 1
      """)

    assert explain_en =~ "idx_text_body_lower"

    assert [_, "1", "3"] =
             Regex.run(~r/Name: idx_text_body_lower[\s\S]*?Granules: (\d+)\/(\d+)/, explain_en)

    explain_zh =
      query!("""
      EXPLAIN indexes = 1
      SELECT m.message_ts
      FROM #{database}.slack_messages AS m FINAL
      PREWHERE m.tenant_id = 'tenant-atlas' AND m.workspace_id = 'T_ATLAS'
      WHERE m.deleted = false
        AND (
          concat(lowerUTF8(m.text), lowerUTF8(m.body_text)) LIKE '%中文索引针%'
          AND (lowerUTF8(m.text) LIKE '%中文索引针%' OR lowerUTF8(m.body_text) LIKE '%中文索引针%')
        )
      SETTINGS do_not_merge_across_partitions_select_final = 1, use_skip_indexes_if_final = 1
      """)

    assert [_, "1", "3"] =
             Regex.run(~r/Name: idx_text_body_lower[\s\S]*?Granules: (\d+)\/(\d+)/, explain_zh)

    greek_row =
      message_row(
        message_ts_us: 1_700_000_000_000_009,
        message_ts: "1700000000.000009",
        version: 3_400_000_000_000_018,
        text: "ΑΒΣ"
      )
      |> Map.put("body_text", "card")

    insert_rows!(database, "slack_messages", [greek_row])

    workspace_scope = %{
      "tenant_id" => greek_row["tenant_id"],
      "workspace_id" => greek_row["workspace_id"]
    }

    assert {:ok, %{messages: [greek_hit]}} =
             Reader.search(workspace_scope, patterns: ["%αβς%"], limit: 20)

    assert greek_hit["ts"] == greek_row["message_ts"]
  end

  test "migration 20261231000001 replaces stale m.body_text on authoritative side-table payload and reaches strict fixed point on higher-version same payload",
       %{database: database} do
    # P1-2: same-version m has stale body_text="旧清单" and old payload, while p has
    # authoritative payload with "发布清单" and empty body_text.
    old_payload =
      Jason.encode!(%{
        "type" => "message",
        "text" => "old",
        "blocks" => [%{"type" => "section", "text" => %{"type" => "mrkdwn", "text" => "旧清单"}}]
      })

    new_payload =
      Jason.encode!(%{
        "type" => "message",
        "text" => "Deploy",
        "blocks" => [
          %{"type" => "section", "text" => %{"type" => "mrkdwn", "text" => "发布清单"}}
        ]
      })

    p12_m =
      message_row(
        text: "old",
        message_ts: "1700000000.000101",
        message_ts_us: 1_700_000_000_000_101,
        version: 10
      )
      |> Map.put("body_text", "旧清单")
      |> Map.put("payload", old_payload)

    p12_p =
      payload_row(p12_m)
      |> Map.put("version", 10)
      |> Map.put("text", "Deploy")
      |> Map.put("body_text", "")
      |> Map.put("payload", new_payload)
      |> Map.put("observed_ts_us", 1_700_000_000_000_999)

    # P2-1: higher-version p (v4) with identical payload to m (v2) must converge on run 1
    # and produce zero rewrites / zero UUID rotations on run 2.
    p21_m =
      message_row(
        text: "Deploy",
        message_ts: "1700000000.000102",
        message_ts_us: 1_700_000_000_000_102,
        version: 2
      )
      |> Map.put("body_text", "")
      |> Map.put("payload", new_payload)

    p21_p =
      payload_row(p21_m)
      |> Map.put("version", 4)
      |> Map.put("text", "Deploy")
      |> Map.put("body_text", "")
      |> Map.put("payload", new_payload)
      |> Map.put("observed_ts_us", 1_700_000_000_000_888)

    insert_rows!(database, "slack_messages", [p12_m, p21_m])
    insert_rows!(database, "slack_message_payloads", [p12_p, p21_p])

    run_migration!(database, "20261231000001_slack_search_indexes_and_backfill.sql")

    snapshot = fn ->
      msgs =
        query!(
          "SELECT message_ts, version, text, body_text, observed_ts_us, toString(source_write_id) AS swid FROM #{database}.slack_messages FINAL WHERE tenant_id = 'tenant-atlas' FORMAT JSONEachRow"
        )
        |> String.split("\n", trim: true)
        |> Map.new(fn line ->
          row = Jason.decode!(line)
          {row["message_ts"], row}
        end)

      pays =
        query!(
          "SELECT message_ts_us, version, text, body_text, observed_ts_us, toString(source_write_id) AS swid FROM #{database}.slack_message_payloads FINAL WHERE tenant_id = 'tenant-atlas' FORMAT JSONEachRow"
        )
        |> String.split("\n", trim: true)
        |> Map.new(fn line ->
          row = Jason.decode!(line)
          {row["message_ts_us"], row}
        end)

      {msgs, pays}
    end

    {msgs1, pays1} = snapshot.()

    assert msgs1[p12_m["message_ts"]]["text"] == "Deploy"
    assert msgs1[p12_m["message_ts"]]["body_text"] == "发布清单"
    assert pays1[p12_m["message_ts_us"]]["body_text"] == "发布清单"
    assert pays1[p12_m["message_ts_us"]]["observed_ts_us"] == 1_700_000_000_000_999

    assert msgs1[p21_m["message_ts"]]["version"] == 4
    assert msgs1[p21_m["message_ts"]]["body_text"] == "发布清单"
    assert msgs1[p21_m["message_ts"]]["observed_ts_us"] == 1_700_000_000_000_888
    assert pays1[p21_m["message_ts_us"]]["version"] == 4
    assert pays1[p21_m["message_ts_us"]]["body_text"] == "发布清单"
    assert pays1[p21_m["message_ts_us"]]["observed_ts_us"] == 1_700_000_000_000_888

    # Run 2: strict fixed point — versions and source_write_id must remain identical.
    run_migration!(database, "20261231000001_slack_search_indexes_and_backfill.sql")
    {msgs2, pays2} = snapshot.()

    assert msgs2[p12_m["message_ts"]]["version"] == msgs1[p12_m["message_ts"]]["version"]
    assert msgs2[p12_m["message_ts"]]["swid"] == msgs1[p12_m["message_ts"]]["swid"]
    assert pays2[p12_m["message_ts_us"]]["swid"] == pays1[p12_m["message_ts_us"]]["swid"]

    assert msgs2[p21_m["message_ts"]]["version"] == 4
    assert msgs2[p21_m["message_ts"]]["swid"] == msgs1[p21_m["message_ts"]]["swid"]
    assert pays2[p21_m["message_ts_us"]]["version"] == 4
    assert pays2[p21_m["message_ts_us"]]["swid"] == pays1[p21_m["message_ts_us"]]["swid"]

    workspace_scope = %{
      "tenant_id" => p12_m["tenant_id"],
      "workspace_id" => p12_m["workspace_id"]
    }

    assert {:ok, %{messages: hits}} =
             Reader.search(workspace_scope, patterns: ["%发布清单%"], limit: 20)

    assert Enum.map(hits, & &1["ts"]) |> Enum.sort() ==
             Enum.sort([p12_m["message_ts"], p21_m["message_ts"]])

    assert {:ok, %{messages: []}} =
             Reader.search(workspace_scope, patterns: ["%旧清单%"], limit: 20)
  end

  test "migration handles same-version explicit empty text, converges files/file_count, and stays at fixed point",
       %{database: database} do
    # 1. Same-version p explicitly clears "text": "" while carrying block content.
    clear_m =
      message_row(
        text: "old_stale_kw",
        message_ts: "1700000000.000101",
        message_ts_us: 1_700_000_000_000_101,
        version: 2
      )
      |> Map.put("body_text", "")
      |> Map.put("payload", Jason.encode!(%{"type" => "message", "text" => "old_stale_kw"}))

    clear_p =
      payload_row(clear_m)
      |> Map.put("text", "")
      |> Map.put("body_text", "")
      |> Map.put(
        "payload",
        Jason.encode!(%{
          "type" => "message",
          "text" => "",
          "blocks" => [
            %{"type" => "section", "text" => %{"type" => "mrkdwn", "text" => "发布清单更新"}}
          ]
        })
      )

    # 2. m(v2) has no files, p(v4) adds application/pdf with slash in name & mimetype.
    add_file_m =
      message_row(
        text: "spec attached",
        message_ts: "1700000000.000102",
        message_ts_us: 1_700_000_000_000_102,
        version: 2
      )
      |> Map.put("body_text", "")
      |> Map.put("files", "[]")
      |> Map.put("file_count", 0)

    add_file_payload =
      Jason.encode!(%{
        "type" => "message",
        "text" => "spec attached",
        "files" => [
          %{
            "id" => "F_PDF_1",
            "name" => "docs/release-spec.pdf",
            "mimetype" => "application/pdf",
            "size" => 2048
          }
        ]
      })

    add_file_p =
      payload_row(add_file_m)
      |> Map.put("version", 4)
      |> Map.put("payload", add_file_payload)

    # 3. m(v2) has a file, p(v4) clears files: [].
    del_file_m =
      message_row(
        text: "file removed",
        message_ts: "1700000000.000103",
        message_ts_us: 1_700_000_000_000_103,
        version: 2
      )
      |> Map.put("body_text", "")
      |> Map.put(
        "files",
        Jason.encode!([
          %{"id" => "F_OLD_1", "mimetype" => "text/plain", "name" => "old.txt", "size" => 10}
        ])
      )
      |> Map.put("file_count", 1)

    del_file_p =
      payload_row(del_file_m)
      |> Map.put("version", 4)
      |> Map.put(
        "payload",
        Jason.encode!(%{"type" => "message", "text" => "file removed", "files" => []})
      )

    insert_rows!(database, "slack_messages", [clear_m, add_file_m, del_file_m])
    insert_rows!(database, "slack_message_payloads", [clear_p, add_file_p, del_file_p])

    run_migration!(database, "20261231000001_slack_search_indexes_and_backfill.sql")
    wait_mutations!(database)

    snapshot_rows = fn ->
      query!(
        "SELECT message_ts, version, text, body_text, files, file_count, toString(source_write_id) AS swid FROM #{database}.slack_messages FINAL WHERE message_ts_us IN (1700000000000101, 1700000000000102, 1700000000000103) ORDER BY message_ts_us FORMAT JSONEachRow"
      )
      |> String.split("\n", trim: true)
      |> Map.new(fn line ->
        row = Jason.decode!(line)
        {row["message_ts"], row}
      end)
    end

    snap1 = snapshot_rows.()
    assert snap1["1700000000.000101"]["text"] == ""
    assert snap1["1700000000.000101"]["body_text"] =~ "发布清单更新"

    assert snap1["1700000000.000102"]["file_count"] == 1

    assert Jason.decode!(snap1["1700000000.000102"]["files"]) == [
             %{
               "id" => "F_PDF_1",
               "mimetype" => "application/pdf",
               "name" => "docs/release-spec.pdf",
               "size" => 2048
             }
           ]

    assert snap1["1700000000.000103"]["file_count"] == 0
    assert snap1["1700000000.000103"]["files"] == "[]"

    workspace_scope = %{
      "tenant_id" => clear_m["tenant_id"],
      "workspace_id" => clear_m["workspace_id"]
    }

    assert {:ok, %{messages: [hit]}} =
             Reader.search(workspace_scope, patterns: ["%发布清单更新%"], limit: 20)

    assert hit["ts"] == "1700000000.000101"

    assert {:ok, %{messages: []}} =
             Reader.search(workspace_scope, patterns: ["%old_stale_kw%"], limit: 20)

    assert {:ok, %{messages: [file_hit]}} =
             Reader.search(workspace_scope,
               channel_id: clear_m["channel_id"],
               has_file: true,
               limit: 20
             )

    assert file_hit["ts"] == "1700000000.000102"

    assert [
             %{
               "id" => "F_PDF_1",
               "mimetype" => "application/pdf",
               "name" => "docs/release-spec.pdf",
               "size" => 2048
             }
           ] = file_hit["files"]

    # Run 2: strict fixed point (zero version/UUID/files drift).
    run_migration!(database, "20261231000001_slack_search_indexes_and_backfill.sql")
    wait_mutations!(database)
    assert snapshot_rows.() == snap1
  end

  test "migration 20261231000001 projects split-storage empty main rows in one pass at strict fixed point",
       %{database: database} do
    # Case A: split-storage empty main row (m.version=4, text="", body_text="", payload="")
    # with lower-version side-table payload carrying text in JSON.
    case_a_m =
      message_row(
        text: "",
        message_ts: "1700000000.000201",
        message_ts_us: 1_700_000_000_000_201,
        version: 4
      )
      |> Map.put("body_text", "")
      |> Map.put("payload", "")

    case_a_p =
      payload_row(case_a_m)
      |> Map.put("version", 2)
      |> Map.put("text", "")
      |> Map.put("body_text", "")
      |> Map.put(
        "payload",
        Jason.encode!(%{"type" => "message", "text" => "split_empty_main_hello"})
      )

    # Case B (control): split-storage main row with non-empty text (m.version=4) must keep
    # its newer main text while still extracting block body_text from lower-version p.payload.
    case_b_m =
      message_row(
        text: "v4_main_wins",
        message_ts: "1700000000.000202",
        message_ts_us: 1_700_000_000_000_202,
        version: 4
      )
      |> Map.put("body_text", "")
      |> Map.put("payload", "")

    case_b_p =
      payload_row(case_b_m)
      |> Map.put("version", 2)
      |> Map.put("text", "v2_stale_text")
      |> Map.put("body_text", "")
      |> Map.put(
        "payload",
        Jason.encode!(%{
          "type" => "message",
          "text" => "v2_stale_text",
          "blocks" => [
            %{
              "type" => "section",
              "text" => %{"type" => "mrkdwn", "text" => "split_v2_card_body"}
            }
          ]
        })
      )

    insert_rows!(database, "slack_messages", [case_a_m, case_b_m])
    insert_rows!(database, "slack_message_payloads", [case_a_p, case_b_p])

    channel_scope = %{
      "tenant_id" => case_a_m["tenant_id"],
      "workspace_id" => case_a_m["workspace_id"],
      "channel_id" => case_a_m["channel_id"]
    }

    start_supervised!({Finch, name: SalixAnalytics.SlackSemanticIndex.HTTP})

    # Pre-migration: search_source.sql already projects Case A's split-storage text.
    assert {:ok, [%{"source_text" => source_text_a}]} =
             SalixAnalytics.SlackMessageSearchIndex.source(
               channel_scope,
               case_a_m["message_ts_us"],
               0,
               5800
             )

    assert String.trim(source_text_a) == "split_empty_main_hello"

    # Pass 1: migration converges Case A & Case B in a single pass.
    run_migration!(database, "20261231000001_slack_search_indexes_and_backfill.sql")
    wait_mutations!(database)

    workspace_scope = %{
      "tenant_id" => case_a_m["tenant_id"],
      "workspace_id" => case_a_m["workspace_id"]
    }

    assert {:ok, %{messages: [hit_a]}} =
             Reader.search(workspace_scope, patterns: ["%split_empty_main_hello%"], limit: 20)

    assert hit_a["ts"] == case_a_m["message_ts"]

    assert {:ok, %{messages: [hit_b_text]}} =
             Reader.search(workspace_scope, patterns: ["%v4_main_wins%"], limit: 20)

    assert hit_b_text["ts"] == case_b_m["message_ts"]

    assert {:ok, %{messages: [hit_b_body]}} =
             Reader.search(workspace_scope, patterns: ["%split_v2_card_body%"], limit: 20)

    assert hit_b_body["ts"] == case_b_m["message_ts"]

    assert {:ok, %{messages: []}} =
             Reader.search(workspace_scope, patterns: ["%v2_stale_text%"], limit: 20)

    raw_counts = fn ->
      m_count =
        query!("SELECT count() FROM #{database}.slack_messages")
        |> String.trim()
        |> String.to_integer()

      p_count =
        query!("SELECT count() FROM #{database}.slack_message_payloads")
        |> String.trim()
        |> String.to_integer()

      {m_count, p_count}
    end

    write_ids = fn ->
      m_ids =
        query!("""
        SELECT message_ts, toString(source_write_id) AS source_write_id
        FROM #{database}.slack_messages FINAL
        ORDER BY message_ts
        FORMAT JSONEachRow
        """)
        |> String.split("\n", trim: true)
        |> Enum.map(&Jason.decode!/1)

      p_ids =
        query!("""
        SELECT message_ts_us, toString(source_write_id) AS source_write_id
        FROM #{database}.slack_message_payloads FINAL
        ORDER BY message_ts_us
        FORMAT JSONEachRow
        """)
        |> String.split("\n", trim: true)
        |> Enum.map(&Jason.decode!/1)

      {m_ids, p_ids}
    end

    counts_after_pass_1 = raw_counts.()
    ids_after_pass_1 = write_ids.()

    # Pass 2: strict zero physical row growth (without FINAL) and unchanged source_write_id.
    run_migration!(database, "20261231000001_slack_search_indexes_and_backfill.sql")
    wait_mutations!(database)

    assert raw_counts.() == counts_after_pass_1
    assert write_ids.() == ids_after_pass_1
  end

  test "Reader.search and Reader.history ignore stale lower-version side-table payload",
       %{database: database} do
    fresh_m =
      message_row(
        text: "v4 fresh",
        message_ts: "1700000000.000201",
        message_ts_us: 1_700_000_000_000_201,
        version: 4
      )
      |> Map.put("body_text", "fresh_v4_marker")
      |> Map.put(
        "payload",
        Jason.encode!(%{
          "type" => "message",
          "text" => "v4 fresh",
          "blocks" => [
            %{"type" => "section", "text" => %{"type" => "mrkdwn", "text" => "fresh_v4_marker"}}
          ]
        })
      )

    stale_p =
      payload_row(fresh_m)
      |> Map.put("version", 2)
      |> Map.put("text", "v2 stale")
      |> Map.put("body_text", "stale_v2_marker")
      |> Map.put(
        "payload",
        Jason.encode!(%{
          "type" => "message",
          "text" => "v2 stale",
          "blocks" => [
            %{"type" => "section", "text" => %{"type" => "mrkdwn", "text" => "stale_v2_marker"}}
          ]
        })
      )

    insert_rows!(database, "slack_messages", [fresh_m])
    insert_rows!(database, "slack_message_payloads", [stale_p])

    workspace_scope = %{
      "tenant_id" => fresh_m["tenant_id"],
      "workspace_id" => fresh_m["workspace_id"]
    }

    channel_scope = Map.put(workspace_scope, "channel_id", fresh_m["channel_id"])

    assert {:ok, %{messages: [search_msg]}} =
             Reader.search(workspace_scope, patterns: ["%fresh_v4_marker%"], limit: 10)

    assert inspect(search_msg["blocks"]) =~ "fresh_v4_marker"
    refute inspect(search_msg["blocks"]) =~ "stale_v2_marker"

    assert {:ok, %{messages: [hist_msg]}} =
             Reader.history(channel_scope, limit: 10)

    assert inspect(hist_msg["blocks"]) =~ "fresh_v4_marker"
    refute inspect(hist_msg["blocks"]) =~ "stale_v2_marker"
  end

  test "Reader.history and Reader.search preserve main row observed_ts_us reaction cut when falling back from stale side-table payload",
       %{database: database} do
    fresh_m =
      message_row(
        text: "v4 reaction cut test",
        message_ts: "1700000000.000202",
        message_ts_us: 1_700_000_000_000_202,
        version: 4
      )
      |> Map.put("observed_ts_us", 100)
      |> Map.put("body_text", "v4_reaction_cut_marker")
      |> Map.put(
        "payload",
        Jason.encode!(%{
          "type" => "message",
          "text" => "v4 reaction cut test",
          "reactions" => [%{"name" => "eyes", "count" => 2, "users" => ["U1"]}]
        })
      )

    stale_p =
      payload_row(fresh_m)
      |> Map.put("version", 2)
      |> Map.put("observed_ts_us", 50)
      |> Map.put("payload", Jason.encode!(%{"type" => "message", "text" => "v2 stale"}))

    old_delta =
      reaction_row(fresh_m)
      |> Map.put("user_id", "U2")
      |> Map.put("version", 160)
      |> Map.put("deleted", false)

    new_delta =
      reaction_row(fresh_m)
      |> Map.put("user_id", "U3")
      |> Map.put("version", 240)
      |> Map.put("deleted", false)

    insert_rows!(database, "slack_messages", [fresh_m])
    insert_rows!(database, "slack_message_payloads", [stale_p])
    insert_rows!(database, "slack_message_reaction_deltas", [old_delta, new_delta])

    workspace_scope = %{
      "tenant_id" => fresh_m["tenant_id"],
      "workspace_id" => fresh_m["workspace_id"]
    }

    channel_scope = Map.put(workspace_scope, "channel_id", fresh_m["channel_id"])

    assert {:ok, %{messages: [hist_msg]}} = Reader.history(channel_scope, limit: 10)
    assert [%{"name" => "eyes", "count" => 3, "users" => ["U1", "U3"]}] = hist_msg["reactions"]

    assert {:ok, %{messages: [search_msg]}} =
             Reader.search(workspace_scope, patterns: ["%v4_reaction_cut_marker%"], limit: 10)

    assert [%{"name" => "eyes", "count" => 3, "users" => ["U1", "U3"]}] = search_msg["reactions"]
  end

  test "migration 20261231000002 scrubs leaked attachment control values and reaches a strict fixed point",
       %{database: database} do
    # 1. Astra repro row: attachment button value leaked by 20261231000001.
    leaked_payload =
      Jason.encode!(%{
        "type" => "message",
        "text" => "",
        "attachments" => [
          %{
            "text" => "release ok",
            "fields" => [%{"title" => "env", "value" => "staging"}],
            "actions" => [
              %{"type" => "button", "text" => "view", "value" => "internal_route_42"}
            ]
          }
        ]
      })

    leaked_m =
      message_row(
        text: "",
        message_ts: "1700000000.000301",
        message_ts_us: 1_700_000_000_000_301,
        version: 10
      )
      |> Map.put("body_text", "")
      |> Map.put("payload", leaked_payload)

    leaked_p = payload_row(leaked_m)

    # 2. Substring button value ("ok" inside "release ok") must still reach 0-growth fixed point.
    substr_payload =
      Jason.encode!(%{
        "type" => "message",
        "text" => "",
        "attachments" => [
          %{
            "text" => "release ok",
            "fields" => [%{"title" => "env", "value" => "canary"}],
            "actions" => [%{"type" => "button", "text" => "confirm", "value" => "ok"}]
          }
        ]
      })

    substr_m =
      message_row(
        text: "",
        message_ts: "1700000000.000302",
        message_ts_us: 1_700_000_000_000_302,
        version: 10
      )
      |> Map.put("body_text", "")
      |> Map.put("payload", substr_payload)

    substr_p = payload_row(substr_m)

    # 3. Clean BlockText.flatten row with mention <@U123> must be untouched by 20261231000002.
    clean_payload =
      Jason.encode!(%{
        "type" => "message",
        "text" => "",
        "attachments" => [
          %{
            "text" => "deploy notice",
            "fields" => [%{"title" => "owner", "value" => "ops"}],
            "actions" => [%{"type" => "button", "text" => "ack", "value" => "ack_action_77"}],
            "blocks" => [
              %{
                "type" => "rich_text",
                "elements" => [
                  %{
                    "type" => "rich_text_section",
                    "elements" => [%{"type" => "user", "user_id" => "U123"}]
                  }
                ]
              }
            ]
          }
        ]
      })

    clean_body = "deploy notice\nowner\nops\nack\n<@U123>"

    clean_m =
      message_row(
        text: "",
        message_ts: "1700000000.000303",
        message_ts_us: 1_700_000_000_000_303,
        version: 10
      )
      |> Map.put("body_text", clean_body)
      |> Map.put("payload", clean_payload)

    clean_p = payload_row(clean_m)

    # 4. Full-width space button value ("\u3000internal_route_42\u3000") already trimmed in body_text.
    fw_payload =
      Jason.encode!(%{
        "type" => "message",
        "text" => "",
        "attachments" => [
          %{
            "text" => "release ok",
            "fields" => [%{"title" => "env", "value" => "staging"}],
            "actions" => [
              %{"type" => "button", "text" => "view", "value" => "\u3000internal_route_42\u3000"}
            ]
          }
        ]
      })

    fw_m =
      message_row(
        text: "",
        message_ts: "1700000000.000304",
        message_ts_us: 1_700_000_000_000_304,
        version: 10
      )
      |> Map.put("body_text", "view\ninternal_route_42\nenv\nstaging\nrelease ok")
      |> Map.put("payload", fw_payload)

    fw_p = payload_row(fw_m)

    # 5. Dirty BlockText.flatten rich-text row: must scrub internal_route_42 while keeping <@U123> and :tada:.
    dirty_rt_payload =
      Jason.encode!(%{
        "type" => "message",
        "text" => "",
        "attachments" => [
          %{
            "text" => "release ok",
            "fields" => [%{"title" => "env", "value" => "staging"}],
            "actions" => [
              %{"type" => "button", "text" => "view", "value" => "internal_route_42"}
            ],
            "blocks" => [
              %{
                "type" => "rich_text",
                "elements" => [
                  %{
                    "type" => "rich_text_section",
                    "elements" => [
                      %{"type" => "user", "user_id" => "U123"},
                      %{"type" => "emoji", "name" => "tada"}
                    ]
                  }
                ]
              }
            ]
          }
        ]
      })

    dirty_rt_m =
      message_row(
        text: "",
        message_ts: "1700000000.000305",
        message_ts_us: 1_700_000_000_000_305,
        version: 10
      )
      |> Map.put(
        "body_text",
        "view\ninternal_route_42\n<@U123>\n:tada:\nenv\nstaging\nrelease ok"
      )
      |> Map.put("payload", dirty_rt_payload)

    dirty_rt_p = payload_row(dirty_rt_m)

    # 6. Clean BlockText.flatten rich-text row with substring button value "ok": 0 changes in Pass 1 & Pass 2.
    clean_rt_payload =
      Jason.encode!(%{
        "type" => "message",
        "text" => "",
        "attachments" => [
          %{
            "text" => "release ok",
            "fields" => [%{"title" => "env", "value" => "canary"}],
            "actions" => [%{"type" => "button", "text" => "confirm", "value" => "ok"}],
            "blocks" => [
              %{
                "type" => "rich_text",
                "elements" => [
                  %{
                    "type" => "rich_text_section",
                    "elements" => [
                      %{"type" => "user", "user_id" => "U123"},
                      %{"type" => "emoji", "name" => "tada"}
                    ]
                  }
                ]
              }
            ]
          }
        ]
      })

    clean_rt_body = "release ok\nenv\ncanary\nconfirm\n<@U123>\n:tada:"

    clean_rt_m =
      message_row(
        text: "",
        message_ts: "1700000000.000306",
        message_ts_us: 1_700_000_000_000_306,
        version: 10
      )
      |> Map.put("body_text", clean_rt_body)
      |> Map.put("payload", clean_rt_payload)

    clean_rt_p = payload_row(clean_rt_m)

    insert_rows!(database, "slack_messages", [
      leaked_m,
      substr_m,
      clean_m,
      fw_m,
      dirty_rt_m,
      clean_rt_m
    ])

    insert_rows!(database, "slack_message_payloads", [
      leaked_p,
      substr_p,
      clean_p,
      fw_p,
      dirty_rt_p,
      clean_rt_p
    ])

    # Run legacy 20261231000001 to reproduce the leaked attachment button value.
    run_migration!(database, "20261231000001_slack_search_indexes_and_backfill.sql")
    wait_mutations!(database)

    workspace_scope = %{
      "tenant_id" => leaked_m["tenant_id"],
      "workspace_id" => leaked_m["workspace_id"]
    }

    assert {:ok, %{messages: repro_hits}} =
             Reader.search(workspace_scope, patterns: ["%internal_route_42%"], limit: 10)

    assert Enum.any?(repro_hits, &(&1["ts"] == leaked_m["message_ts"]))
    assert Enum.any?(repro_hits, &(&1["ts"] == fw_m["message_ts"]))
    assert Enum.any?(repro_hits, &(&1["ts"] == dirty_rt_m["message_ts"]))

    clean_ids_before =
      query!("""
      SELECT toString(source_write_id)
      FROM #{database}.slack_messages FINAL
      WHERE message_ts_us = #{clean_m["message_ts_us"]}
      FORMAT TSV
      """)
      |> String.trim()

    clean_rt_ids_before =
      query!("""
      SELECT toString(source_write_id)
      FROM #{database}.slack_messages FINAL
      WHERE message_ts_us = #{clean_rt_m["message_ts_us"]}
      FORMAT TSV
      """)
      |> String.trim()

    clean_rt_p_ids_before =
      query!("""
      SELECT toString(source_write_id)
      FROM #{database}.slack_message_payloads FINAL
      WHERE message_ts_us = #{clean_rt_m["message_ts_us"]}
      FORMAT TSV
      """)
      |> String.trim()

    # Pass 1 of 20261231000002 scrubs leaked control values and preserves clean mention row.
    run_migration!(database, "20261231000002_scrub_attachment_control_values.sql")
    wait_mutations!(database)

    assert {:ok, %{messages: release_hits}} =
             Reader.search(workspace_scope, patterns: ["%release%"], limit: 10)

    assert Enum.any?(release_hits, &(&1["ts"] == leaked_m["message_ts"]))

    assert {:ok, %{messages: staging_hits}} =
             Reader.search(workspace_scope, patterns: ["%staging%"], limit: 10)

    assert Enum.any?(staging_hits, &(&1["ts"] == leaked_m["message_ts"]))
    assert Enum.any?(staging_hits, &(&1["ts"] == fw_m["message_ts"]))
    assert Enum.any?(staging_hits, &(&1["ts"] == dirty_rt_m["message_ts"]))

    assert {:ok, %{messages: []}} =
             Reader.search(workspace_scope, patterns: ["%internal_route_42%"], limit: 10)

    dirty_rt_after =
      query!("""
      SELECT body_text
      FROM #{database}.slack_messages FINAL
      WHERE message_ts_us = #{dirty_rt_m["message_ts_us"]}
      FORMAT JSONEachRow
      """)
      |> String.trim()
      |> Jason.decode!()

    refute dirty_rt_after["body_text"] =~ "internal_route_42"
    assert dirty_rt_after["body_text"] =~ "<@U123>"
    assert dirty_rt_after["body_text"] =~ ":tada:"
    assert dirty_rt_after["body_text"] =~ "release ok"
    assert dirty_rt_after["body_text"] =~ "staging"

    clean_after =
      query!("""
      SELECT body_text, toString(source_write_id) AS source_write_id
      FROM #{database}.slack_messages FINAL
      WHERE message_ts_us = #{clean_m["message_ts_us"]}
      FORMAT JSONEachRow
      """)
      |> String.trim()
      |> Jason.decode!()

    assert clean_after["body_text"] == clean_body
    assert clean_after["source_write_id"] == clean_ids_before

    clean_rt_after =
      query!("""
      SELECT body_text, toString(source_write_id) AS source_write_id
      FROM #{database}.slack_messages FINAL
      WHERE message_ts_us = #{clean_rt_m["message_ts_us"]}
      FORMAT JSONEachRow
      """)
      |> String.trim()
      |> Jason.decode!()

    assert clean_rt_after["body_text"] == clean_rt_body
    assert clean_rt_after["source_write_id"] == clean_rt_ids_before

    clean_rt_p_after =
      query!("""
      SELECT body_text, toString(source_write_id) AS source_write_id
      FROM #{database}.slack_message_payloads FINAL
      WHERE message_ts_us = #{clean_rt_m["message_ts_us"]}
      FORMAT JSONEachRow
      """)
      |> String.trim()
      |> Jason.decode!()

    assert clean_rt_p_after["body_text"] == clean_rt_body
    assert clean_rt_p_after["source_write_id"] == clean_rt_p_ids_before

    raw_counts = fn ->
      m_count =
        query!("SELECT count() FROM #{database}.slack_messages")
        |> String.trim()
        |> String.to_integer()

      p_count =
        query!("SELECT count() FROM #{database}.slack_message_payloads")
        |> String.trim()
        |> String.to_integer()

      {m_count, p_count}
    end

    write_ids = fn ->
      m_ids =
        query!("""
        SELECT message_ts, toString(source_write_id) AS source_write_id
        FROM #{database}.slack_messages FINAL
        ORDER BY message_ts
        FORMAT JSONEachRow
        """)
        |> String.split("\n", trim: true)
        |> Enum.map(&Jason.decode!/1)

      p_ids =
        query!("""
        SELECT message_ts_us, toString(source_write_id) AS source_write_id
        FROM #{database}.slack_message_payloads FINAL
        ORDER BY message_ts_us
        FORMAT JSONEachRow
        """)
        |> String.split("\n", trim: true)
        |> Enum.map(&Jason.decode!/1)

      {m_ids, p_ids}
    end

    counts_after_pass_1 = raw_counts.()
    ids_after_pass_1 = write_ids.()

    # Pass 2: strict zero physical row growth and zero source_write_id rotation.
    run_migration!(database, "20261231000002_scrub_attachment_control_values.sql")
    wait_mutations!(database)

    assert raw_counts.() == counts_after_pass_1
    assert write_ids.() == ids_after_pass_1
  end

  test "migration 20261231000002 honors cross-table version precedence for attachment edits",
       %{database: database} do
    # Scenario A: slack_messages (v10) had legacy attachment control value, then
    # slack_message_payloads (v20) edited it away into plain text/blocks without attachments.
    # Migration must not resurrect v10 attachments or perform dirty writes.
    v10_att_payload =
      Jason.encode!(%{
        "type" => "message",
        "text" => "",
        "attachments" => [
          %{
            "text" => "legacy alert",
            "actions" => [
              %{"type" => "button", "text" => "open", "value" => "obsolete_v10_route"}
            ]
          }
        ]
      })

    v20_plain_payload =
      Jason.encode!(%{
        "type" => "message",
        "text" => "edited plain text",
        "blocks" => [
          %{
            "type" => "section",
            "text" => %{"type" => "mrkdwn", "text" => "edited plain text"}
          }
        ]
      })

    scene_a_ts_us = 1_700_000_000_000_401

    scene_a_m =
      message_row(
        text: "",
        message_ts: "1700000000.000401",
        message_ts_us: scene_a_ts_us,
        version: 10
      )
      |> Map.put("body_text", "open\nobsolete_v10_route\nlegacy alert")
      |> Map.put("payload", v10_att_payload)

    scene_a_p =
      scene_a_m
      |> payload_row()
      |> Map.put("version", 20)
      |> Map.put("text", "edited plain text")
      |> Map.put("body_text", "edited plain text")
      |> Map.put("payload", v20_plain_payload)

    # Scenario B: slack_messages (v10) was plain text without attachments, then
    # slack_message_payloads (v20) added attachments with a leaked button value.
    # UNION DISTINCT candidate set must pick this key up and scrub both tables.
    v20_att_payload =
      Jason.encode!(%{
        "type" => "message",
        "text" => "",
        "attachments" => [
          %{
            "text" => "deploy approved",
            "fields" => [%{"title" => "env", "value" => "prod"}],
            "actions" => [
              %{"type" => "button", "text" => "approve", "value" => "secret_v20_route"}
            ]
          }
        ]
      })

    scene_b_ts_us = 1_700_000_000_000_402

    scene_b_m =
      message_row(
        text: "initial plain text",
        message_ts: "1700000000.000402",
        message_ts_us: scene_b_ts_us,
        version: 10
      )

    scene_b_p =
      scene_b_m
      |> payload_row()
      |> Map.put("version", 20)
      |> Map.put("text", "")
      |> Map.put("body_text", "approve\nsecret_v20_route\nenv\nprod\ndeploy approved")
      |> Map.put("payload", v20_att_payload)

    insert_rows!(database, "slack_messages", [scene_a_m, scene_b_m])
    insert_rows!(database, "slack_message_payloads", [scene_a_p, scene_b_p])

    scene_a_m_id_before =
      query!("""
      SELECT toString(source_write_id)
      FROM #{database}.slack_messages FINAL
      WHERE message_ts_us = #{scene_a_ts_us}
      FORMAT TSV
      """)
      |> String.trim()

    scene_a_p_id_before =
      query!("""
      SELECT toString(source_write_id)
      FROM #{database}.slack_message_payloads FINAL
      WHERE message_ts_us = #{scene_a_ts_us}
      FORMAT TSV
      """)
      |> String.trim()

    run_migration!(database, "20261231000002_scrub_attachment_control_values.sql")
    wait_mutations!(database)

    # Scenario A: zero writes on either table, no v10 attachment resurrected.
    assert query!("""
           SELECT count()
           FROM #{database}.slack_messages
           WHERE message_ts_us = #{scene_a_ts_us}
           FORMAT TSV
           """)
           |> String.trim() == "1"

    assert query!("""
           SELECT count()
           FROM #{database}.slack_message_payloads
           WHERE message_ts_us = #{scene_a_ts_us}
           FORMAT TSV
           """)
           |> String.trim() == "1"

    assert query!("""
           SELECT toString(source_write_id)
           FROM #{database}.slack_messages FINAL
           WHERE message_ts_us = #{scene_a_ts_us}
           FORMAT TSV
           """)
           |> String.trim() == scene_a_m_id_before

    scene_a_p_after =
      query!("""
      SELECT body_text, toString(source_write_id) AS source_write_id
      FROM #{database}.slack_message_payloads FINAL
      WHERE message_ts_us = #{scene_a_ts_us}
      FORMAT JSONEachRow
      """)
      |> String.trim()
      |> Jason.decode!()

    assert scene_a_p_after["body_text"] == "edited plain text"
    assert scene_a_p_after["source_write_id"] == scene_a_p_id_before

    # Scenario B: both tables scrubbed of secret_v20_route while preserving visible attachment text.
    scene_b_m_after =
      query!("""
      SELECT version, body_text
      FROM #{database}.slack_messages FINAL
      WHERE message_ts_us = #{scene_b_ts_us}
      FORMAT JSONEachRow
      """)
      |> String.trim()
      |> Jason.decode!()

    assert scene_b_m_after["version"] == 20
    refute scene_b_m_after["body_text"] =~ "secret_v20_route"
    assert scene_b_m_after["body_text"] =~ "deploy approved"
    assert scene_b_m_after["body_text"] =~ "prod"
    assert scene_b_m_after["body_text"] =~ "approve"

    scene_b_p_after =
      query!("""
      SELECT version, body_text
      FROM #{database}.slack_message_payloads FINAL
      WHERE message_ts_us = #{scene_b_ts_us}
      FORMAT JSONEachRow
      """)
      |> String.trim()
      |> Jason.decode!()

    assert scene_b_p_after["version"] == 20
    refute scene_b_p_after["body_text"] =~ "secret_v20_route"
    assert scene_b_p_after["body_text"] =~ "deploy approved"
    assert scene_b_p_after["body_text"] =~ "prod"
    assert scene_b_p_after["body_text"] =~ "approve"

    raw_counts = fn ->
      m_count =
        query!("SELECT count() FROM #{database}.slack_messages")
        |> String.trim()
        |> String.to_integer()

      p_count =
        query!("SELECT count() FROM #{database}.slack_message_payloads")
        |> String.trim()
        |> String.to_integer()

      {m_count, p_count}
    end

    counts_after_pass_1 = raw_counts.()

    # Pass 2 reaches strict 0-row-growth fixed point.
    run_migration!(database, "20261231000002_scrub_attachment_control_values.sql")
    wait_mutations!(database)

    assert raw_counts.() == counts_after_pass_1
  end

  test "migration 20261231000002 stays within 250 MB max_memory_usage across multiple partitions",
       %{database: database} do
    months = [
      "2026-07-15",
      "2026-08-15",
      "2026-09-15",
      "2026-10-15",
      "2026-11-15",
      "2026-12-15"
    ]

    rich_text_payload = fn idx ->
      Jason.encode!(%{
        "type" => "message",
        "text" => "status update #{idx}",
        "blocks" => [
          %{
            "type" => "rich_text",
            "elements" => [
              %{
                "type" => "rich_text_section",
                "elements" => [
                  %{"type" => "text", "text" => "Deployment summary for batch #{idx} "},
                  %{"type" => "user", "user_id" => "U_OPS_1"},
                  %{"type" => "emoji", "name" => "rocket"}
                ]
              },
              %{
                "type" => "rich_text_list",
                "style" => "bullet",
                "elements" => [
                  %{
                    "type" => "rich_text_section",
                    "elements" => [
                      %{
                        "type" => "text",
                        "text" => "Check latency, saturation, and error budget #{idx}"
                      }
                    ]
                  }
                ]
              }
            ]
          }
        ]
      })
    end

    # Insert 2,400 attachment-free rich_text background rows across 6 monthly partitions.
    for {event_date, month_idx} <- Enum.with_index(months) do
      bg_messages =
        for offset <- 1..400 do
          seq = month_idx * 400 + offset
          ts_us = 1_710_000_000_000_000 + seq

          message_row(
            text: "status update #{seq}",
            message_ts: "1710000000.#{String.pad_leading(Integer.to_string(seq), 6, "0")}",
            message_ts_us: ts_us,
            version: 10
          )
          |> Map.put("event_date", event_date)
          |> Map.put("ingest_at", "#{event_date} 10:00:00.000")
          |> Map.put("body_text", "Deployment summary for batch #{seq}\n<@U_OPS_1>\n:rocket:")
          |> Map.put("payload", rich_text_payload.(seq))
        end

      insert_rows!(database, "slack_messages", bg_messages)
      insert_rows!(database, "slack_message_payloads", Enum.map(bg_messages, &payload_row/1))
    end

    # Insert 6 leaked legacy attachment rows (1 per partition) + 2 clean attachment rows.
    leaked_messages =
      for {event_date, idx} <- Enum.with_index(months, 1) do
        ts_us = 1_720_000_000_000_000 + idx

        payload =
          Jason.encode!(%{
            "type" => "message",
            "text" => "",
            "attachments" => [
              %{
                "text" => "visible_att_notice_#{idx}",
                "fields" => [%{"title" => "env", "value" => "prod"}],
                "actions" => [
                  %{"type" => "button", "text" => "ack", "value" => "leaked_btn_secret_#{idx}"}
                ]
              }
            ]
          })

        message_row(
          text: "",
          message_ts: "1720000000.#{String.pad_leading(Integer.to_string(idx), 6, "0")}",
          message_ts_us: ts_us,
          version: 10
        )
        |> Map.put("event_date", event_date)
        |> Map.put("ingest_at", "#{event_date} 11:00:00.000")
        |> Map.put(
          "body_text",
          "ack\nleaked_btn_secret_#{idx}\nenv\nprod\nvisible_att_notice_#{idx}"
        )
        |> Map.put("payload", payload)
      end

    clean_messages =
      for {event_date, idx} <- Enum.with_index(Enum.take(months, 2), 1) do
        ts_us = 1_730_000_000_000_000 + idx

        payload =
          Jason.encode!(%{
            "type" => "message",
            "text" => "",
            "attachments" => [
              %{
                "text" => "clean_att_notice_#{idx}",
                "fields" => [%{"title" => "owner", "value" => "sre"}],
                "actions" => [
                  %{"type" => "button", "text" => "ack", "value" => "clean_btn_token_#{idx}"}
                ]
              }
            ]
          })

        message_row(
          text: "",
          message_ts: "1730000000.#{String.pad_leading(Integer.to_string(idx), 6, "0")}",
          message_ts_us: ts_us,
          version: 10
        )
        |> Map.put("event_date", event_date)
        |> Map.put("ingest_at", "#{event_date} 12:00:00.000")
        |> Map.put("body_text", "clean_att_notice_#{idx}\nowner\nsre\nack")
        |> Map.put("payload", payload)
      end

    insert_rows!(database, "slack_messages", leaked_messages ++ clean_messages)

    insert_rows!(
      database,
      "slack_message_payloads",
      Enum.map(leaked_messages ++ clean_messages, &payload_row/1)
    )

    untouched_digest = fn ->
      m_digest =
        query!("""
        SELECT count(), groupBitXor(cityHash64(message_ts_us, toString(source_write_id)))
        FROM #{database}.slack_messages FINAL
        WHERE message_ts_us < 1720000000000000 OR message_ts_us >= 1730000000000000
        FORMAT TSV
        """)
        |> String.trim()

      p_digest =
        query!("""
        SELECT count(), groupBitXor(cityHash64(message_ts_us, toString(source_write_id)))
        FROM #{database}.slack_message_payloads FINAL
        WHERE message_ts_us < 1720000000000000 OR message_ts_us >= 1730000000000000
        FORMAT TSV
        """)
        |> String.trim()

      {m_digest, p_digest}
    end

    untouched_before = untouched_digest.()

    # Pass 1 under strict 250 MB ClickHouse memory cap across 6 monthly partitions.
    run_migration!(
      database,
      "20261231000002_scrub_attachment_control_values.sql",
      max_memory_usage: 250_000_000
    )

    wait_mutations!(database)

    assert query!("""
           SELECT countIf(position(body_text, 'leaked_btn_secret_') > 0)
           FROM #{database}.slack_messages FINAL
           FORMAT TSV
           """)
           |> String.trim() == "0"

    assert query!("""
           SELECT countIf(position(body_text, 'leaked_btn_secret_') > 0)
           FROM #{database}.slack_message_payloads FINAL
           FORMAT TSV
           """)
           |> String.trim() == "0"

    assert query!("""
           SELECT countIf(position(body_text, 'visible_att_notice_') > 0)
           FROM #{database}.slack_messages FINAL
           FORMAT TSV
           """)
           |> String.trim() == "6"

    assert query!("""
           SELECT countIf(position(body_text, 'visible_att_notice_') > 0)
           FROM #{database}.slack_message_payloads FINAL
           FORMAT TSV
           """)
           |> String.trim() == "6"

    # Attachment-free background rows and clean attachment rows keep identical source_write_id.
    assert untouched_digest.() == untouched_before

    raw_counts = fn ->
      m_count =
        query!("SELECT count() FROM #{database}.slack_messages")
        |> String.trim()
        |> String.to_integer()

      p_count =
        query!("SELECT count() FROM #{database}.slack_message_payloads")
        |> String.trim()
        |> String.to_integer()

      {m_count, p_count}
    end

    counts_after_pass_1 = raw_counts.()

    # Pass 2 under the same 250 MB hard cap produces strictly 0 physical row growth.
    run_migration!(
      database,
      "20261231000002_scrub_attachment_control_values.sql",
      max_memory_usage: 250_000_000
    )

    wait_mutations!(database)

    assert raw_counts.() == counts_after_pass_1
    assert untouched_digest.() == untouched_before
  end

  defp migrate!(database) do
    for migration <- [
          "20260831000001_create_slack_messages.sql",
          "20260901000001_create_slack_message_reactions.sql",
          "20260901000002_add_slack_message_actor_label.sql",
          "20260901000003_add_slack_message_payload.sql",
          "20260902000001_add_slack_mirror_component_tables.sql",
          "20260902000002_add_slack_pin_ts.sql",
          "20260902000003_add_slack_payload_search_text.sql",
          "20260902000004_add_slack_reaction_deltas.sql",
          "20260902000005_reproject_payload_search_text.sql",
          "20260903000001_create_slack_message_event_triggers.sql",
          "20260906000001_create_slack_message_search.sql",
          "20261231000001_slack_search_indexes_and_backfill.sql",
          "20261231000002_scrub_attachment_control_values.sql"
        ] do
      run_migration!(database, migration)
    end
  end

  defp run_migration!(database, migration, params \\ []) do
    :salix_analytics
    |> Application.app_dir("priv/clickhouse/migrations")
    |> Path.join(migration)
    |> File.read!()
    |> String.replace("{{database}}", database)
    |> String.split("\n")
    |> Enum.reject(&(&1 |> String.trim_leading() |> String.starts_with?("--")))
    |> Enum.join("\n")
    |> String.split(";")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.each(&query!(&1, params))
  end

  defp wait_mutations!(database, attempts \\ 100) do
    pending =
      query!(
        "SELECT count() FROM system.mutations WHERE database = '#{database}' AND is_done = 0 FORMAT TSV"
      )
      |> String.trim()
      |> String.to_integer()

    cond do
      pending == 0 ->
        :ok

      attempts > 0 ->
        SystemsClock.sleep(50)
        wait_mutations!(database, attempts - 1)

      true ->
        flunk("ClickHouse mutations in #{database} did not finish in time (pending=#{pending})")
    end
  end

  defp insert_rows!(database, table, rows) do
    body = Enum.map_join(rows, "\n", &Jason.encode!/1)
    query!("INSERT INTO #{database}.#{table} FORMAT JSONEachRow\n#{body}")
  end

  defp empty_projection_message(block_text, fields) do
    message_ts_us = Keyword.fetch!(fields, :message_ts_us)
    seconds = div(message_ts_us, 1_000_000)
    micros = rem(message_ts_us, 1_000_000)
    message_ts = "#{seconds}.#{String.pad_leading(Integer.to_string(micros), 6, "0")}"

    blocks = [
      %{"type" => "section", "text" => %{"type" => "mrkdwn", "text" => block_text}}
    ]

    payload =
      Jason.encode!(%{
        "type" => "message",
        "ts" => message_ts,
        "text" => "Deploy",
        "blocks" => blocks
      })

    message_row(
      text: "Deploy",
      message_ts: message_ts,
      message_ts_us: message_ts_us,
      version: message_ts_us * 2
    )
    |> Map.put("body_text", "")
    |> Map.put("payload", payload)
    |> Map.put("blocks", "")
  end

  defp message_row(fields \\ []) do
    message_ts = Keyword.get(fields, :message_ts, "1700000000.000001")
    text = Keyword.get(fields, :text, "please review this update")

    %{
      "event_date" => "2026-09-02",
      "tenant_id" => "tenant-atlas",
      "workspace_id" => "T_ATLAS",
      "channel_id" => "C_ATLAS",
      "message_ts_us" => Keyword.get(fields, :message_ts_us, 1_700_000_000_000_001),
      "message_ts" => message_ts,
      "thread_ts" => Keyword.get(fields, :thread_ts, ""),
      "version" => Keyword.get(fields, :version, 3_400_000_000_000_002),
      "deleted" => false,
      "actor_kind" => "user",
      "actor_id" => "U_HUMAN",
      "actor_label" => "Human",
      "subtype" => "",
      "text" => text,
      "body_text" => text,
      "blocks" => "",
      "payload" => Jason.encode!(%{"type" => "message", "ts" => message_ts, "text" => text}),
      "observed_ts_us" => Keyword.get(fields, :version, 3_400_000_000_000_002) |> div(2),
      "files" => "[]",
      "file_count" => 0,
      "reply_count" => 0,
      "edited_ts" => "",
      "ingest_source" => "webhook",
      "ingest_at" => Keyword.get(fields, :ingest_at, "2026-09-02 05:38:41.123")
    }
  end

  defp trigger_row(message) do
    Map.take(message, [
      "event_date",
      "tenant_id",
      "workspace_id",
      "channel_id",
      "message_ts_us",
      "version",
      "ingest_at"
    ])
  end

  defp payload_row(message) do
    %{
      "event_date" => message["event_date"],
      "tenant_id" => message["tenant_id"],
      "workspace_id" => message["workspace_id"],
      "channel_id" => message["channel_id"],
      "message_ts_us" => message["message_ts_us"],
      "version" => message["version"],
      "payload" => message["payload"],
      "observed_ts_us" => message["observed_ts_us"],
      "text" => message["text"],
      "body_text" => message["body_text"]
    }
  end

  defp reaction_row(message) do
    %{
      "event_date" => "2026-09-02",
      "tenant_id" => message["tenant_id"],
      "workspace_id" => message["workspace_id"],
      "channel_id" => message["channel_id"],
      "message_ts_us" => message["message_ts_us"],
      "message_ts" => message["message_ts"],
      "user_id" => "U_REACTOR",
      "reaction" => "eyes",
      "version" => message["version"] + 1,
      "deleted" => false,
      "ingest_source" => "webhook",
      "ingest_at" => "2026-09-02 05:38:42.789"
    }
  end

  defp query!(sql, extra_params \\ []) do
    %{status: status, body: body} =
      Req.post!(@clickhouse_url,
        params: Keyword.merge([output_format_json_quote_64bit_integers: 0], extra_params),
        body: sql,
        receive_timeout: 60_000
      )

    assert status in 200..299, "clickhouse rejected #{inspect(sql)}: #{body}"
    to_string(body)
  end
end
