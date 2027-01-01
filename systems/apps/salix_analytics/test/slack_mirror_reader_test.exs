defmodule SalixAnalytics.SlackMirror.ReaderTest do
  use SystemsClock.Case, async: false

  alias SalixAnalytics.SlackMirror.Reader

  defmodule Mock do
    @moduledoc false
    import Plug.Conn
    use Agent

    def start_link(_opts),
      do:
        Agent.start_link(fn -> %{requests: [], status: 200, bodies: [""]} end,
          name: __MODULE__
        )

    def respond_with(body), do: respond_with_many([body])

    def respond_with_many(bodies),
      do: Agent.update(__MODULE__, &%{&1 | status: 200, bodies: bodies})

    def last_request, do: Agent.get(__MODULE__, &List.first(&1.requests))
    def requests, do: Agent.get(__MODULE__, &Enum.reverse(&1.requests))
    def init(opts), do: opts

    def call(conn, _opts) do
      conn = fetch_query_params(conn)
      {:ok, raw, conn} = read_body(conn)

      {status, body} =
        Agent.get_and_update(__MODULE__, fn state ->
          [body | rest] = state.bodies

          {{state.status, body},
           %{
             state
             | requests: [Map.put(conn.query_params, "__body", raw) | state.requests],
               bodies: if(rest == [], do: [body], else: rest)
           }}
        end)

      send_resp(conn, status, body)
    end
  end

  setup do
    start_supervised!(Mock)

    bandit =
      start_supervised!(
        {Bandit,
         plug: Mock,
         ip: {127, 0, 0, 1},
         port: 0,
         startup_log: false,
         thousand_island_options: [num_acceptors: 2]},
        id: {__MODULE__, :bandit}
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(bandit)
    previous = SystemsRuntime.get_env(:salix_analytics, :clickhouse)

    SystemsRuntime.put_env(:salix_analytics, :clickhouse,
      base_url: "http://127.0.0.1:#{port}/",
      table: "test.analytics_events"
    )

    on_exit(fn ->
      if is_nil(previous),
        do: SystemsRuntime.delete_env(:salix_analytics, :clickhouse),
        else: SystemsRuntime.put_env(:salix_analytics, :clickhouse, previous)
    end)

    :ok
  end

  test "list_changes is authority-scoped, cursor-bound, and returns a bounded next cursor" do
    Mock.respond_with(Jason.encode!(row()))

    window = %{
      "lower_bound" => %{
        "ingest_at" => "2026-09-01T00:00:00.000Z",
        "message_ts_us" => 0,
        "version" => 0
      },
      "page_after" => %{
        "ingest_at" => "2026-09-01T00:00:00.500Z",
        "message_ts_us" => 1_787_019_000_000_000,
        "version" => 3_574_038_000_000_000
      },
      "tail" => %{
        "ingest_at" => "2026-09-01T00:00:02.000Z",
        "message_ts_us" => 1_787_019_002_000_000,
        "version" => 3_574_038_004_000_000
      }
    }

    assert {:ok, %{rows: [returned], next_cursor: next_cursor, has_more?: false}} =
             Reader.list_changes(scope(), window, 25)

    assert returned == row()

    assert next_cursor == %{
             "ingest_at" => row()["ingest_at"],
             "message_ts_us" => row()["message_ts_us"],
             "version" => row()["version"]
           }

    request = Mock.last_request()
    sql = request["__body"]

    assert request["param_tenant_id"] == "tenant-atlas"
    assert request["param_workspace_id"] == "T_ATLAS"
    assert request["param_channel_id"] == "C_ATLAS"
    assert request["param_lower_ingest_at"] == window["lower_bound"]["ingest_at"]
    assert request["param_tail_ingest_at"] == window["tail"]["ingest_at"]
    assert request["param_after_ingest_at"] == window["page_after"]["ingest_at"]
    assert request["param_has_page_after"] == "1"
    assert request["param_limit"] == "26"
    assert sql =~ "test.slack_message_event_triggers"
    assert sql =~ "test.slack_messages"
    assert sql =~ "FINAL"
    assert sql =~ "messages.tenant_id AS tenant_id"
    assert sql =~ "messages.message_ts_us AS message_ts_us"
    assert sql =~ "triggers.version AS version"
    refute sql =~ "messages.version AS version"
    assert sql =~ "triggers.tenant_id = {tenant_id:String}"
    assert sql =~ "triggers.workspace_id = {workspace_id:String}"
    assert sql =~ "triggers.channel_id = {channel_id:String}"
    assert sql =~ "(triggers.ingest_at, triggers.message_ts_us, triggers.version) >="
    assert sql =~ "(triggers.ingest_at, triggers.message_ts_us, triggers.version) <="
    assert sql =~ "{has_page_after:UInt8} = 0 OR"

    assert sql =~
             "ORDER BY triggers.ingest_at ASC, triggers.message_ts_us ASC, triggers.version ASC"

    refute sql =~ "ingest_source = 'webhook'"
    refute sql =~ "tenant-atlas"
  end

  test "latest_states re-reads the winning state for the requested physical messages" do
    current = row() |> Map.put("text", "edited text") |> Map.put("version", row()["version"] + 2)
    Mock.respond_with(Jason.encode!(current))

    assert {:ok, %{1_787_019_001_000_001 => ^current}} =
             Reader.latest_states(scope(), [1_787_019_001_000_001])

    request = Mock.last_request()
    sql = request["__body"]
    assert request["param_message_ts_us_0"] == "1787019001000001"
    assert sql =~ "FINAL"
    assert sql =~ "message_ts_us = {message_ts_us_0:UInt64}"
    assert sql =~ "test.slack_messages"
  end

  test "latest_states returns an empty result without querying ClickHouse" do
    assert {:ok, %{}} = Reader.latest_states(scope(), [])
    assert Mock.requests() == []
  end

  test "a new pass uses an inclusive overlap boundary and an exact captured tail" do
    Mock.respond_with("")

    lower = %{
      "ingest_at" => "2026-09-01T00:00:00.000Z",
      "message_ts_us" => 0,
      "version" => 0
    }

    tail = %{
      "ingest_at" => "2026-09-01T00:00:01.123Z",
      "message_ts_us" => 1_787_019_001_000_001,
      "version" => 3_574_038_002_000_002
    }

    assert {:ok, %{rows: [], next_cursor: nil, has_more?: false}} =
             Reader.list_changes(
               scope(),
               %{"lower_bound" => lower, "page_after" => nil, "tail" => tail},
               25
             )

    request = Mock.last_request()
    assert request["param_has_page_after"] == "0"
    assert request["param_after_ingest_at"] == lower["ingest_at"]
    assert request["param_tail_ingest_at"] == tail["ingest_at"]

    assert request["__body"] =~
             "(triggers.ingest_at, triggers.message_ts_us, triggers.version) >="

    assert request["__body"] =~
             "(triggers.ingest_at, triggers.message_ts_us, triggers.version) <="
  end

  test "an empty terminal page clears the prior page cursor" do
    Mock.respond_with("")

    lower = %{
      "ingest_at" => "2026-09-01T00:00:00.000Z",
      "message_ts_us" => 0,
      "version" => 0
    }

    page_after = %{
      "ingest_at" => "2026-09-01T00:00:00.500Z",
      "message_ts_us" => 1_787_019_000_500_000,
      "version" => 3_574_038_001_000_000
    }

    tail = %{
      "ingest_at" => "2026-09-01T00:00:01.123Z",
      "message_ts_us" => 1_787_019_001_000_001,
      "version" => 3_574_038_002_000_002
    }

    assert {:ok, %{rows: [], next_cursor: nil, has_more?: false}} =
             Reader.list_changes(
               scope(),
               %{"lower_bound" => lower, "page_after" => page_after, "tail" => tail},
               25
             )

    assert Mock.last_request()["param_has_page_after"] == "1"
  end

  test "tail captures the current ingestion tuple without exposing message content" do
    tail = Map.take(row(), ~w(ingest_at message_ts_us version))
    Mock.respond_with(Jason.encode!(tail))

    assert Reader.tail(scope()) == {:ok, tail}

    request = Mock.last_request()
    sql = request["__body"]
    assert sql =~ "slack_message_event_triggers"
    assert sql =~ "triggers.message_ts_us AS message_ts_us"
    assert sql =~ "triggers.version AS version"

    assert sql =~
             "ORDER BY triggers.ingest_at DESC, triggers.message_ts_us DESC, triggers.version DESC"

    refute sql =~ "ingest_source = 'webhook'"
    refute sql =~ "actor_id"
    refute sql =~ "text,"
  end

  test "read_thread returns bounded current messages and aggregated reaction context" do
    root = thread_row()

    reply =
      thread_row()
      |> Map.put("message_ts_us", 1_787_019_002_000_002)
      |> Map.put("message_ts", "1787019002.000002")
      |> Map.put("thread_ts", root["message_ts"])
      |> Map.put("text", "thread reply")

    reactions = [
      %{
        "message_ts_us" => reply["message_ts_us"],
        "message_ts" => reply["message_ts"],
        "reaction" => "eyes",
        "count" => 2
      }
    ]

    Mock.respond_with_many([
      Enum.map_join([index_row(root), index_row(reply)], "\n", &Jason.encode!/1),
      Enum.map_join([root, reply], "\n", &Jason.encode!/1),
      Enum.map_join(reactions, "\n", &Jason.encode!/1)
    ])

    assert {:ok,
            %{
              messages: [^root, ^reply],
              reactions: ^reactions,
              complete?: true,
              truncated_reason: nil
            }} = Reader.read_thread(scope(), root["message_ts"], limit: 20, max_bytes: 4_096)

    [index_request, message_request, reaction_request] = Mock.requests()
    index_sql = index_request["__body"]
    message_sql = message_request["__body"]
    reaction_sql = reaction_request["__body"]

    assert index_request["param_root_ts"] == root["message_ts"]
    assert index_request["param_root_ts_us"] == Integer.to_string(root["message_ts_us"])
    assert index_request["param_limit"] == "21"
    assert index_sql =~ "length(payload) AS payload_bytes"
    assert index_sql =~ "message_ts_us = {root_ts_us:UInt64}"
    assert index_sql =~ "thread_ts = {root_ts:String}"
    refute index_sql =~ "AS ingest_at"
    assert message_request["param_message_ts_us_0"] == Integer.to_string(root["message_ts_us"])
    assert message_request["param_message_ts_us_1"] == Integer.to_string(reply["message_ts_us"])
    assert message_sql =~ "ORDER BY message_ts_us ASC"
    assert message_sql =~ "payload"
    assert reaction_sql =~ "test.slack_message_reaction_deltas FINAL"
    assert reaction_sql =~ "deleted = false"
    assert reaction_sql =~ "argMax(deleted, version)"
    assert reaction_sql =~ "message_ts_us = {message_ts_us_0:UInt64}"
    assert reaction_sql =~ "message_ts_us = {message_ts_us_1:UInt64}"
  end

  test "read_thread marks count overflow as incomplete without reading reactions" do
    first = thread_row()

    second =
      thread_row()
      |> Map.put("message_ts_us", first["message_ts_us"] + 1)
      |> Map.put("message_ts", "1787019001.000002")
      |> Map.put("thread_ts", first["message_ts"])

    Mock.respond_with_many([
      Enum.map_join([index_row(first), index_row(second)], "\n", &Jason.encode!/1),
      Jason.encode!(first)
    ])

    assert {:ok, %{messages: [^first], reactions: [], complete?: false, truncated_reason: :count}} =
             Reader.read_thread(scope(), first["message_ts"], limit: 1, max_bytes: 4_096)

    assert length(Mock.requests()) == 2
  end

  test "channel batches read sibling roots, older thread context and later answers in one bounded read" do
    root = thread_row()

    sibling =
      root
      |> Map.put("message_ts_us", root["message_ts_us"] + 1)
      |> Map.put("message_ts", "1787019001.000002")
      |> Map.put("thread_ts", "")

    later =
      root
      |> Map.put("message_ts_us", root["message_ts_us"] + 2)
      |> Map.put("message_ts", "1787019001.000003")
      |> Map.put("thread_ts", root["message_ts"])

    messages = [root, sibling, later]

    window = %{
      "oldest_ts_us" => sibling["message_ts_us"],
      "latest_ts_us" => sibling["message_ts_us"],
      "thread_roots" => [root["message_ts"], sibling["message_ts"]]
    }

    Mock.respond_with_many([
      Enum.map_join(messages, "\n", &Jason.encode!(index_row(&1))),
      Enum.map_join(messages, "\n", &Jason.encode!/1),
      ""
    ])

    assert {:ok, %{messages: ^messages, complete?: true}} =
             Reader.read_channel(scope(), window, limit: 200, max_bytes: 1_048_576)

    [index, payload, reactions] = Mock.requests()
    assert index["param_limit"] == "201"
    assert index["param_oldest_ts_us"] == to_string(sibling["message_ts_us"])
    assert index["param_roots"] == "['1787019001.000001','1787019001.000002']"
    assert index["__body"] =~ "thread_ts IN {roots:Array(String)}"
    assert index["__body"] =~ "message_ts_us >= {oldest_ts_us:UInt64}"

    for request <- [index, payload, reactions] do
      assert request["param_tenant_id"] == scope()["tenant_id"]
      assert request["param_workspace_id"] == scope()["workspace_id"]
      assert request["param_channel_id"] == scope()["channel_id"]
    end
  end

  test "channel batch capacity errors remain explicit and avoid reading oversized bodies" do
    root = thread_row()

    window = %{
      "oldest_ts_us" => root["message_ts_us"],
      "latest_ts_us" => root["message_ts_us"],
      "thread_roots" => [root["message_ts"]]
    }

    Mock.respond_with(
      Jason.encode!(%{
        "message_ts_us" => root["message_ts_us"],
        "payload_bytes" => 100,
        "text_bytes" => 5
      })
    )

    assert {:ok, %{messages: [], complete?: false, truncated_reason: :bytes}} =
             Reader.read_channel(scope(), window, limit: 200, max_bytes: 10)

    assert length(Mock.requests()) == 1

    assert {:error, :invalid_slack_mirror_read} =
             Reader.read_channel(scope(), Map.put(window, "thread_roots", ["untrusted'root"]), [])

    assert length(Mock.requests()) == 1
  end

  test "read_channel prioritizes target thread rows over older background and keeps target-thread overflow fail-closed" do
    base = thread_row()
    base_ts_us = 1_787_019_000_000_000

    bg_rows =
      for n <- 1..200 do
        ts_us = base_ts_us + n * 250_000

        ts =
          "#{div(ts_us, 1_000_000)}.#{String.pad_leading(Integer.to_string(rem(ts_us, 1_000_000)), 6, "0")}"

        base
        |> Map.put("message_ts", ts)
        |> Map.put("message_ts_us", ts_us)
        |> Map.put("thread_ts", "")
        |> Map.put("text", "bg-#{n}")
      end

    target_ts_us = base_ts_us + 90_000_000
    target_ts = "#{div(target_ts_us, 1_000_000)}.000000"

    target_row =
      base
      |> Map.put("message_ts", target_ts)
      |> Map.put("message_ts_us", target_ts_us)
      |> Map.put("thread_ts", "")
      |> Map.put("text", "target question")

    window = %{
      "oldest_ts_us" => target_ts_us - 120_000_000,
      "latest_ts_us" => target_ts_us,
      "thread_roots" => [target_ts]
    }

    # ClickHouse returns target rows first (ASC), then background rows newest-first (DESC), LIMIT 201.
    index_rows =
      [Map.put(index_row(target_row), "in_target", 1)] ++
        Enum.map(Enum.reverse(bg_rows), &Map.put(index_row(&1), "in_target", 0))

    expected_messages = Enum.drop(bg_rows, 1) ++ [target_row]

    Mock.respond_with_many([
      Enum.map_join(index_rows, "\n", &Jason.encode!/1),
      Enum.map_join(expected_messages, "\n", &Jason.encode!/1),
      ""
    ])

    assert {:ok, %{messages: messages, complete?: true, truncated_reason: nil}} =
             Reader.read_channel(scope(), window,
               limit: 200,
               max_bytes: 1_048_576,
               trim_background: true
             )

    assert length(messages) == 200
    assert List.last(messages)["message_ts"] == target_ts
    assert hd(messages)["text"] == "bg-2"

    # When the target thread itself exceeds limit (201 target rows), read_channel still fails closed.
    overflow_target_index =
      for n <- 1..201 do
        %{
          "message_ts_us" => base_ts_us + n,
          "payload_bytes" => 10,
          "text_bytes" => 5,
          "in_target" => 1
        }
      end

    overflow_rows =
      for n <- 1..200 do
        ts_us = base_ts_us + n

        ts =
          "#{div(ts_us, 1_000_000)}.#{String.pad_leading(Integer.to_string(rem(ts_us, 1_000_000)), 6, "0")}"

        base
        |> Map.put("message_ts", ts)
        |> Map.put("message_ts_us", ts_us)
        |> Map.put("thread_ts", target_ts)
      end

    Mock.respond_with_many([
      Enum.map_join(overflow_target_index, "\n", &Jason.encode!/1),
      Enum.map_join(overflow_rows, "\n", &Jason.encode!/1)
    ])

    assert {:ok, %{complete?: false, truncated_reason: :count}} =
             Reader.read_channel(scope(), window,
               limit: 200,
               max_bytes: 1_048_576,
               trim_background: true
             )

    # Background bytes (payload or reactions) exceeding max_bytes trim background rather than truncating the target.
    small_target =
      base
      |> Map.put("message_ts", target_ts)
      |> Map.put("message_ts_us", target_ts_us)
      |> Map.put("thread_ts", "")
      |> Map.put("text", "ok")
      |> Map.put("payload", "{}")

    big_bg =
      base
      |> Map.put("message_ts", hd(bg_rows)["message_ts"])
      |> Map.put("message_ts_us", hd(bg_rows)["message_ts_us"])
      |> Map.put("thread_ts", "")
      |> Map.put("text", String.duplicate("b", 40))
      |> Map.put("payload", "{}")

    Mock.respond_with_many([
      Enum.map_join(
        [
          Map.put(index_row(small_target), "in_target", 1),
          Map.put(index_row(big_bg), "in_target", 0)
        ],
        "\n",
        &Jason.encode!/1
      ),
      Jason.encode!(small_target),
      ""
    ])

    assert {:ok, %{messages: [returned], complete?: true, truncated_reason: nil}} =
             Reader.read_channel(scope(), window,
               limit: 200,
               max_bytes: 20,
               trim_background: true
             )

    assert returned["message_ts"] == target_ts

    # Delayed processing: an answer 1s after the target beats 200 unrelated
    # messages posted an hour later because background ordering prioritizes
    # proximity to latest_ts_us.
    answer_ts_us = target_ts_us + 1_000_000
    answer_ts = "#{div(answer_ts_us, 1_000_000)}.000000"

    answer_row =
      base
      |> Map.put("message_ts", answer_ts)
      |> Map.put("message_ts_us", answer_ts_us)
      |> Map.put("thread_ts", "")
      |> Map.put("text", "Already fixed")

    later_rows =
      for n <- 1..200 do
        ts_us = target_ts_us + 3_600_000_000 + n * 1_000_000
        ts = "#{div(ts_us, 1_000_000)}.000000"

        base
        |> Map.put("message_ts", ts)
        |> Map.put("message_ts_us", ts_us)
        |> Map.put("thread_ts", "")
        |> Map.put("text", "later-#{n}")
      end

    delayed_index =
      [Map.put(index_row(target_row), "in_target", 1)] ++
        [Map.put(index_row(answer_row), "in_target", 0)] ++
        Enum.map(Enum.take(later_rows, 199), &Map.put(index_row(&1), "in_target", 0))

    delayed_expected = [target_row, answer_row] ++ Enum.take(later_rows, 198)

    Mock.respond_with_many([
      Enum.map_join(delayed_index, "\n", &Jason.encode!/1),
      Enum.map_join(delayed_expected, "\n", &Jason.encode!/1),
      ""
    ])

    assert {:ok, %{messages: delayed_messages, complete?: true, truncated_reason: nil}} =
             Reader.read_channel(scope(), window,
               limit: 200,
               max_bytes: 1_048_576,
               trim_background: true
             )

    assert length(delayed_messages) == 200
    assert Enum.at(delayed_messages, 0)["message_ts"] == target_ts
    assert Enum.at(delayed_messages, 1)["text"] == "Already fixed"

    # Without trim_background (default strict legacy channel read), 200 target
    # rows plus 1 later channel message still fails closed with :count.
    strict_overflow_index =
      for n <- 1..201 do
        %{
          "message_ts_us" => base_ts_us + n,
          "payload_bytes" => 10,
          "text_bytes" => 5
        }
      end

    Mock.respond_with_many([
      Enum.map_join(strict_overflow_index, "\n", &Jason.encode!/1),
      Enum.map_join(overflow_rows, "\n", &Jason.encode!/1)
    ])

    assert {:ok, %{complete?: false, truncated_reason: :count}} =
             Reader.read_channel(scope(), window, limit: 200, max_bytes: 1_048_576)
  end

  test "history returns channel-visible Slack objects newest first" do
    root = serve_row()

    payload =
      Jason.encode!(%{
        "type" => "message",
        "ts" => root["message_ts"],
        "text" => "please review this update",
        "user" => "U_HUMAN"
      })

    root = Map.put(root, "payload", payload)

    Mock.respond_with_many([
      Jason.encode!(root),
      "",
      "",
      "",
      ""
    ])

    assert {:ok, %{messages: [message], has_more?: false, next_cursor: nil}} =
             Reader.history(scope(), limit: 20)

    assert message["ts"] == root["message_ts"]
    assert message["text"] == "please review this update"
    assert message["user"] == "U_HUMAN"
    assert Mock.requests() |> hd() |> Map.get("__body") =~ "thread_ts = message_ts"
  end

  test "history accepts whole-second time bounds for neighboring messages" do
    row = serve_row()
    Mock.respond_with_many([Jason.encode!(row), "", "", "", ""])

    assert {:ok, %{messages: [_]}} =
             Reader.history(scope(), oldest: "1787019000", latest: "1787019100", limit: 10)

    request = hd(Mock.requests())
    assert request["param_oldest_us"] == "1787019000000000"
    assert request["param_latest_us"] == "1787019100000000"
  end

  test "replies returns one thread oldest first and overlays reactions" do
    root = serve_row()

    payload =
      Jason.encode!(%{
        "type" => "message",
        "ts" => root["message_ts"],
        "text" => "root",
        "user" => "U_HUMAN"
      })

    root = Map.put(root, "payload", payload)

    Mock.respond_with_many([
      Jason.encode!(root),
      "",
      Jason.encode!(%{
        "message_ts_us" => root["message_ts_us"],
        "user_id" => "U_REACTOR",
        "reaction" => "eyes",
        "version" => 4,
        "deleted" => false
      }),
      "",
      ""
    ])

    assert {:ok, %{messages: [message], has_more?: false}} =
             Reader.replies(scope(), root["message_ts"], limit: 20)

    assert message["reactions"] == [
             %{"name" => "eyes", "count" => 1, "users" => ["U_REACTOR"]}
           ]
  end

  test "history prefers the payload side table over an empty message row" do
    root = serve_row()

    stored =
      Jason.encode!(%{
        "type" => "message",
        "ts" => root["message_ts"],
        "text" => "from-side-table"
      })

    Mock.respond_with_many([
      Jason.encode!(root),
      Jason.encode!(%{
        "message_ts_us" => root["message_ts_us"],
        "payload" => stored,
        "observed_ts_us" => 0
      }),
      "",
      "",
      ""
    ])

    assert {:ok, %{messages: [message]}} = Reader.history(scope(), limit: 20)
    assert message["text"] == "from-side-table"
  end

  test "a reaction tombstone clears reactions still sitting on the payload" do
    root = serve_row()

    payload =
      Jason.encode!(%{
        "type" => "message",
        "ts" => root["message_ts"],
        "text" => "root",
        "reactions" => [%{"name" => "eyes", "count" => 1, "users" => ["U_REACTOR"]}]
      })

    root = Map.put(root, "payload", payload)

    Mock.respond_with_many([
      Jason.encode!(root),
      "",
      Jason.encode!(%{
        "message_ts_us" => root["message_ts_us"],
        "user_id" => "U_REACTOR",
        "reaction" => "eyes",
        "version" => 5,
        "deleted" => true
      }),
      "",
      ""
    ])

    assert {:ok, %{messages: [message]}} = Reader.replies(scope(), root["message_ts"], limit: 20)
    refute Map.has_key?(message, "reactions")
  end

  test "a history reaction snapshot plus one live add keeps the snapshot count" do
    root = serve_row()

    payload =
      Jason.encode!(%{
        "type" => "message",
        "ts" => root["message_ts"],
        "text" => "root",
        "reactions" => [
          %{"name" => "eyes", "count" => 100, "users" => ["U1"]}
        ]
      })

    root = Map.put(root, "payload", payload)

    Mock.respond_with_many([
      Jason.encode!(root),
      "",
      Jason.encode!(%{
        "message_ts_us" => root["message_ts_us"],
        "user_id" => "U101",
        "reaction" => "eyes",
        "version" => 4,
        "deleted" => false
      }),
      "",
      ""
    ])

    assert {:ok, %{messages: [message]}} = Reader.replies(scope(), root["message_ts"], limit: 20)

    assert message["reactions"] == [
             %{"name" => "eyes", "count" => 101, "users" => ["U1", "U101"]}
           ]
  end

  test "a reaction tombstone does not drop other snapshot reactors" do
    root = serve_row()

    payload =
      Jason.encode!(%{
        "type" => "message",
        "ts" => root["message_ts"],
        "text" => "root",
        "reactions" => [
          %{"name" => "eyes", "count" => 100, "users" => ["U1", "U2"]}
        ]
      })

    root = Map.put(root, "payload", payload)

    Mock.respond_with_many([
      Jason.encode!(root),
      "",
      Jason.encode!(%{
        "message_ts_us" => root["message_ts_us"],
        "user_id" => "U1",
        "reaction" => "eyes",
        "version" => 5,
        "deleted" => true
      }),
      "",
      ""
    ])

    assert {:ok, %{messages: [message]}} = Reader.replies(scope(), root["message_ts"], limit: 20)

    assert message["reactions"] == [
             %{"name" => "eyes", "count" => 99, "users" => ["U2"]}
           ]
  end

  test "a reaction logged after the history request starts is applied" do
    root = serve_row()

    payload =
      Jason.encode!(%{
        "type" => "message",
        "ts" => root["message_ts"],
        "text" => "root",
        "reactions" => [%{"name" => "eyes", "count" => 100, "users" => ["U1"]}]
      })

    root = Map.put(root, "payload", payload)

    Mock.respond_with_many([
      Jason.encode!(root),
      Jason.encode!(%{
        "message_ts_us" => root["message_ts_us"],
        "payload" => payload,
        "observed_ts_us" => 1_000
      }),
      Jason.encode!(%{
        "message_ts_us" => root["message_ts_us"],
        "user_id" => "U101",
        "reaction" => "eyes",
        "version" => 4_000,
        "deleted" => false
      }),
      "",
      ""
    ])

    assert {:ok, %{messages: [message]}} = Reader.replies(scope(), root["message_ts"], limit: 20)

    assert message["reactions"] == [
             %{"name" => "eyes", "count" => 101, "users" => ["U1", "U101"]}
           ]
  end

  test "a live reaction before the snapshot cut is not applied twice" do
    root = serve_row()

    payload =
      Jason.encode!(%{
        "type" => "message",
        "ts" => root["message_ts"],
        "text" => "root",
        "reactions" => [%{"name" => "eyes", "count" => 101, "users" => ["U1"]}]
      })

    root = Map.put(root, "payload", payload)

    Mock.respond_with_many([
      Jason.encode!(root),
      Jason.encode!(%{
        "message_ts_us" => root["message_ts_us"],
        "payload" => payload,
        "observed_ts_us" => 2_000
      }),
      Jason.encode!(%{
        "message_ts_us" => root["message_ts_us"],
        "user_id" => "U101",
        "reaction" => "eyes",
        "version" => 2_000,
        "deleted" => false
      }),
      "",
      ""
    ])

    assert {:ok, %{messages: [message]}} = Reader.replies(scope(), root["message_ts"], limit: 20)

    assert message["reactions"] == [
             %{"name" => "eyes", "count" => 101, "users" => ["U1"]}
           ]
  end

  test "a hidden snapshot reactor is removed by a post-cut tombstone" do
    root = serve_row()

    payload =
      Jason.encode!(%{
        "type" => "message",
        "ts" => root["message_ts"],
        "text" => "root",
        "reactions" => [%{"name" => "eyes", "count" => 100, "users" => ["U1"]}]
      })

    root = Map.put(root, "payload", payload)

    Mock.respond_with_many([
      Jason.encode!(root),
      Jason.encode!(%{
        "message_ts_us" => root["message_ts_us"],
        "payload" => payload,
        "observed_ts_us" => 1_000
      }),
      Jason.encode!(%{
        "message_ts_us" => root["message_ts_us"],
        "user_id" => "U_HIDDEN",
        "reaction" => "eyes",
        "version" => 4_000,
        "deleted" => true
      }),
      "",
      ""
    ])

    assert {:ok, %{messages: [message]}} = Reader.replies(scope(), root["message_ts"], limit: 20)

    assert message["reactions"] == [
             %{"name" => "eyes", "count" => 99, "users" => ["U1"]}
           ]
  end

  test "a hidden tombstone does not drop listed snapshot reactors" do
    root = serve_row()

    payload =
      Jason.encode!(%{
        "type" => "message",
        "ts" => root["message_ts"],
        "text" => "root",
        "reactions" => [%{"name" => "eyes", "count" => 1, "users" => ["U1"]}]
      })

    root = Map.put(root, "payload", payload)

    Mock.respond_with_many([
      Jason.encode!(root),
      Jason.encode!(%{
        "message_ts_us" => root["message_ts_us"],
        "payload" => payload,
        "observed_ts_us" => 1_000
      }),
      Jason.encode!(%{
        "message_ts_us" => root["message_ts_us"],
        "user_id" => "U_HIDDEN",
        "reaction" => "eyes",
        "version" => 4_000,
        "deleted" => true
      }),
      "",
      ""
    ])

    assert {:ok, %{messages: [message]}} = Reader.replies(scope(), root["message_ts"], limit: 20)

    assert message["reactions"] == [
             %{"name" => "eyes", "count" => 1, "users" => ["U1"]}
           ]
  end

  test "add then remove after the snapshot cut nets zero" do
    root = serve_row()

    payload =
      Jason.encode!(%{
        "type" => "message",
        "ts" => root["message_ts"],
        "text" => "root",
        "reactions" => [%{"name" => "eyes", "count" => 100, "users" => ["U1"]}]
      })

    root = Map.put(root, "payload", payload)

    Mock.respond_with_many([
      Jason.encode!(root),
      Jason.encode!(%{
        "message_ts_us" => root["message_ts_us"],
        "payload" => payload,
        "observed_ts_us" => 1_000
      }),
      Jason.encode!(%{
        "message_ts_us" => root["message_ts_us"],
        "user_id" => "U101",
        "reaction" => "eyes",
        "version" => 4_001,
        "deleted" => true
      }) <>
        "\n" <>
        Jason.encode!(%{
          "message_ts_us" => root["message_ts_us"],
          "user_id" => "U101",
          "reaction" => "eyes",
          "version" => 4_000,
          "deleted" => false
        }),
      "",
      ""
    ])

    assert {:ok, %{messages: [message]}} = Reader.replies(scope(), root["message_ts"], limit: 20)

    assert message["reactions"] == [
             %{"name" => "eyes", "count" => 100, "users" => ["U1"]}
           ]
  end

  test "replies overlay a live pin onto the Slack object" do
    root = serve_row()
    payload = Jason.encode!(%{"type" => "message", "ts" => root["message_ts"], "text" => "root"})
    root = Map.put(root, "payload", payload)

    Mock.respond_with_many([
      Jason.encode!(root),
      "",
      "",
      Jason.encode!(%{
        "message_ts_us" => root["message_ts_us"],
        "message_ts" => root["message_ts"],
        "pinned_by" => "U_PIN",
        "pinned_ts" => "1787019009",
        "version" => 3_574_038_018_000_000,
        "deleted" => false
      }),
      ""
    ])

    assert {:ok, %{messages: [message]}} = Reader.replies(scope(), root["message_ts"], limit: 20)
    assert message["pinned_to"] == ["C_ATLAS"]
    assert message["pinned_info"]["pinned_by"] == "U_PIN"
    assert message["pinned_info"]["pinned_ts"] == 1_787_019_009
    refute message["pinned_info"]["pinned_ts"] == root["message_ts"]
  end

  test "a pin overlay falls back to the event version when pinned_ts is empty" do
    root = serve_row()
    payload = Jason.encode!(%{"type" => "message", "ts" => root["message_ts"], "text" => "root"})
    root = Map.put(root, "payload", payload)

    Mock.respond_with_many([
      Jason.encode!(root),
      "",
      "",
      Jason.encode!(%{
        "message_ts_us" => root["message_ts_us"],
        "message_ts" => root["message_ts"],
        "pinned_by" => "U_PIN",
        "pinned_ts" => "",
        "version" => 3_574_038_018_000_000,
        "deleted" => false
      }),
      ""
    ])

    assert {:ok, %{messages: [message]}} = Reader.replies(scope(), root["message_ts"], limit: 20)
    assert message["pinned_info"]["pinned_ts"] == 1_787_019_009
  end

  test "read_thread counts payload bytes and does not transfer an over-budget payload" do
    first = thread_row()

    Mock.respond_with(
      Jason.encode!(%{
        "message_ts_us" => first["message_ts_us"],
        "payload_bytes" => 100,
        "text_bytes" => 5
      })
    )

    assert {:ok, %{messages: [], reactions: [], complete?: false, truncated_reason: :bytes}} =
             Reader.read_thread(scope(), first["message_ts"], limit: 20, max_bytes: 10)

    assert length(Mock.requests()) == 1
    assert Mock.last_request()["__body"] =~ "length(payload) AS payload_bytes"
    refute Mock.last_request()["__body"] =~ "AS ingest_at"
  end

  test "search uses ILIKE binds, includes thread replies, and paginates by ts+channel" do
    root =
      Map.put(serve_row(), "payload", Jason.encode!(%{"type" => "message", "text" => "deploy"}))

    Mock.respond_with_many([
      Jason.encode!(root),
      "",
      "",
      "",
      ""
    ])

    assert {:ok, %{messages: [message], has_more?: false, next_cursor: nil}} =
             Reader.search(workspace_scope(),
               patterns: ["%deploy%"],
               limit: 20
             )

    assert message["text"] == "deploy"
    first_request = Mock.requests() |> hd()
    sql = Map.get(first_request, "__body")
    assert first_request["do_not_merge_across_partitions_select_final"] == "1"
    assert sql =~ "FROM test.slack_messages AS m FINAL"
    assert sql =~ "PREWHERE m.tenant_id = {tenant_id:String}"
    assert sql =~ "concat(lowerUTF8(m.text), lowerUTF8(m.body_text)) LIKE {term_0:String}"

    assert sql =~
             "lowerUTF8(m.text) LIKE {term_0:String} OR lowerUTF8(m.body_text) LIKE {term_0:String}"

    refute sql =~ "slack_message_payloads"
    refute sql =~ "JSONExtractRaw"
    refute sql =~ "JSONExtractString"
    refute sql =~ "thread_ts = ''"
    refute sql =~ "deploy"
    assert sql =~ "ORDER BY m.message_ts_us DESC, m.channel_id DESC"
  end

  test "search in: is a channel predicate and from: binds actor_id" do
    Mock.respond_with("")

    assert {:ok, %{messages: []}} =
             Reader.search(workspace_scope(),
               patterns: ["%api%"],
               channel_id: "C_ATLAS",
               actor_id: "U_HUMAN",
               after_date: "2026-01-01",
               after_us: 1_767_225_600_000_000,
               has_file: true
             )

    sql = Mock.last_request()["__body"]
    assert sql =~ "m.channel_id = {channel_id:String}"
    assert sql =~ "m.actor_id = {actor_id:String}"
    assert sql =~ "m.file_count > 0"
    assert sql =~ "m.event_date >= {after_date:Date}"
  end

  test "search ORs AND-groups and applies exclusions to the whole query" do
    Mock.respond_with("")

    assert {:ok, %{messages: []}} =
             Reader.search(workspace_scope(),
               patterns: [["%deploy%"], ["%rollback%"]],
               exclude_patterns: ["%secret%"],
               limit: 20
             )

    sql = Mock.last_request()["__body"]
    assert sql =~ "concat(lowerUTF8(m.text), lowerUTF8(m.body_text)) LIKE {term_0:String}"
    assert sql =~ ") OR ("
    assert sql =~ "concat(lowerUTF8(m.text), lowerUTF8(m.body_text)) LIKE {term_1:String}"

    assert sql =~
             "NOT (lowerUTF8(m.text) LIKE {term_2:String} OR lowerUTF8(m.body_text) LIKE {term_2:String})"

    refute sql =~ "slack_message_payloads"
    refute sql =~ "JSONExtractRaw"
    refute sql =~ "extractAll("
  end

  test "search falls back to single-column OR for anchored or escaped-trailing patterns" do
    Mock.respond_with("")

    assert {:ok, %{messages: []}} =
             Reader.search(workspace_scope(),
               patterns: ["deploy%"],
               limit: 20
             )

    sql = Mock.last_request()["__body"]
    refute sql =~ "concat(lowerUTF8(m.text), lowerUTF8(m.body_text))"

    assert sql =~
             "(lowerUTF8(m.text) LIKE {term_0:String} OR lowerUTF8(m.body_text) LIKE {term_0:String})"

    Mock.respond_with("")

    assert {:ok, %{messages: []}} =
             Reader.search(workspace_scope(),
               patterns: ["%foo\\%"],
               limit: 20
             )

    escaped_sql = Mock.last_request()["__body"]
    refute escaped_sql =~ "concat(lowerUTF8(m.text), lowerUTF8(m.body_text))"

    assert escaped_sql =~
             "(lowerUTF8(m.text) LIKE {term_0:String} OR lowerUTF8(m.body_text) LIKE {term_0:String})"
  end

  test "search rejects a workspace-wide scan with no selective predicate" do
    assert {:error, :invalid_slack_mirror_read} = Reader.search(workspace_scope(), limit: 20)
  end

  test "search isolates tenants" do
    foreign = serve_row() |> Map.put("tenant_id", "other") |> Map.put("payload", "")
    Mock.respond_with(Jason.encode!(foreign))

    assert {:error, :invalid_slack_mirror_row} =
             Reader.search(workspace_scope(), patterns: ["%review%"])
  end

  test "history and search reject rows with invalid observed_ts_us" do
    for bad <- [-1, "bad"] do
      Mock.respond_with(Jason.encode!(Map.put(serve_row(), "observed_ts_us", bad)))
      assert {:error, :invalid_slack_mirror_row} = Reader.history(scope(), limit: 20)

      Mock.respond_with(Jason.encode!(Map.put(serve_row(), "observed_ts_us", bad)))

      assert {:error, :invalid_slack_mirror_row} =
               Reader.search(workspace_scope(), patterns: ["%review%"])
    end
  end

  test "history, replies, and search accept legacy 15-key rows without observed_ts_us while rejecting invalid present values" do
    legacy_row = Map.delete(serve_row(), "observed_ts_us")

    reaction_row =
      Jason.encode!(%{
        "message_ts_us" => legacy_row["message_ts_us"],
        "user_id" => "U_REACTOR",
        "reaction" => "rocket",
        "version" => 2,
        "deleted" => false
      })

    pair_reaction_row =
      Jason.encode!(%{
        "channel_id" => legacy_row["channel_id"],
        "message_ts_us" => legacy_row["message_ts_us"],
        "user_id" => "U_REACTOR",
        "reaction" => "rocket",
        "version" => 2,
        "deleted" => false
      })

    Mock.respond_with_many([Jason.encode!(legacy_row), "", reaction_row, "", ""])
    assert {:ok, %{messages: [history_msg]}} = Reader.history(scope(), limit: 20)
    assert history_msg["ts"] == legacy_row["message_ts"]

    assert history_msg["reactions"] == [
             %{"name" => "rocket", "count" => 1, "users" => ["U_REACTOR"]}
           ]

    Mock.respond_with_many([Jason.encode!(legacy_row), "", reaction_row, "", ""])

    assert {:ok, %{messages: [reply_msg]}} =
             Reader.replies(scope(), legacy_row["message_ts"], limit: 20)

    assert reply_msg["ts"] == legacy_row["message_ts"]

    assert reply_msg["reactions"] == [
             %{"name" => "rocket", "count" => 1, "users" => ["U_REACTOR"]}
           ]

    Mock.respond_with_many([Jason.encode!(legacy_row), "", pair_reaction_row, "", ""])

    assert {:ok, %{messages: [search_msg]}} =
             Reader.search(workspace_scope(), patterns: ["%review%"], limit: 20)

    assert search_msg["ts"] == legacy_row["message_ts"]

    assert search_msg["reactions"] == [
             %{"name" => "rocket", "count" => 1, "users" => ["U_REACTOR"]}
           ]

    for bad <- [nil, -1, "bad"] do
      bad_row = Jason.encode!(Map.put(serve_row(), "observed_ts_us", bad))

      Mock.respond_with(bad_row)
      assert {:error, :invalid_slack_mirror_row} = Reader.history(scope(), limit: 20)

      Mock.respond_with(bad_row)

      assert {:error, :invalid_slack_mirror_row} =
               Reader.replies(scope(), legacy_row["message_ts"], limit: 20)

      Mock.respond_with(bad_row)

      assert {:error, :invalid_slack_mirror_row} =
               Reader.search(workspace_scope(), patterns: ["%review%"], limit: 20)
    end
  end

  test "history and search use main row observed_ts_us when falling back from stale lower-version side-table payload" do
    main_row =
      serve_row()
      |> Map.put("version", 4)
      |> Map.put("observed_ts_us", 100)
      |> Map.put(
        "payload",
        Jason.encode!(%{
          "type" => "message",
          "text" => "please review this update",
          "reactions" => [%{"name" => "eyes", "count" => 2, "users" => ["U1"]}]
        })
      )

    stale_side = %{
      "message_ts_us" => main_row["message_ts_us"],
      "version" => 2,
      "payload" => Jason.encode!(%{"type" => "message", "text" => "stale v2"}),
      "observed_ts_us" => 50
    }

    stale_pair_side = Map.put(stale_side, "channel_id", main_row["channel_id"])

    old_delta = %{
      "message_ts_us" => main_row["message_ts_us"],
      "user_id" => "U2",
      "reaction" => "eyes",
      "version" => 160,
      "deleted" => false
    }

    new_delta = %{
      "message_ts_us" => main_row["message_ts_us"],
      "user_id" => "U3",
      "reaction" => "eyes",
      "version" => 240,
      "deleted" => false
    }

    Mock.respond_with_many([
      Jason.encode!(main_row),
      Jason.encode!(stale_side),
      Enum.map_join([old_delta, new_delta], "\n", &Jason.encode!/1),
      "",
      ""
    ])

    assert {:ok, %{messages: [hist_msg]}} = Reader.history(scope(), limit: 20)
    assert [%{"name" => "eyes", "count" => 3, "users" => ["U1", "U3"]}] = hist_msg["reactions"]

    old_pair_delta = Map.put(old_delta, "channel_id", main_row["channel_id"])
    new_pair_delta = Map.put(new_delta, "channel_id", main_row["channel_id"])

    Mock.respond_with_many([
      Jason.encode!(main_row),
      Jason.encode!(stale_pair_side),
      Enum.map_join([old_pair_delta, new_pair_delta], "\n", &Jason.encode!/1),
      "",
      ""
    ])

    assert {:ok, %{messages: [search_msg]}} =
             Reader.search(workspace_scope(), patterns: ["%review%"])

    assert [%{"name" => "eyes", "count" => 3, "users" => ["U1", "U3"]}] = search_msg["reactions"]
  end

  test "search supports optional exclude_dm boolean prefilter and defaults to 0" do
    Mock.respond_with("")
    assert {:ok, %{messages: []}} = Reader.search(workspace_scope(), patterns: ["%deploy%"])

    default_req = Mock.last_request()
    assert default_req["param_exclude_dm"] == "0"

    assert default_req["__body"] =~
             "({exclude_dm:UInt8} = 0 OR (not startsWith(m.channel_id, 'D') AND not startsWith(m.channel_id, 'd')))"

    Mock.respond_with("")

    assert {:ok, %{messages: []}} =
             Reader.search(workspace_scope(), patterns: ["%deploy%"], exclude_dm: true)

    dm_filtered_req = Mock.last_request()
    assert dm_filtered_req["param_exclude_dm"] == "1"

    assert dm_filtered_req["__body"] =~
             "({exclude_dm:UInt8} = 0 OR (not startsWith(m.channel_id, 'D') AND not startsWith(m.channel_id, 'd')))"

    assert {:error, :invalid_slack_mirror_read} =
             Reader.search(workspace_scope(), patterns: ["%deploy%"], exclude_dm: "yes")
  end

  defp workspace_scope do
    %{"tenant_id" => "tenant-atlas", "workspace_id" => "T_ATLAS"}
  end

  defp scope do
    %{
      "tenant_id" => "tenant-atlas",
      "workspace_id" => "T_ATLAS",
      "channel_id" => "C_ATLAS"
    }
  end

  defp row do
    %{
      "tenant_id" => "tenant-atlas",
      "workspace_id" => "T_ATLAS",
      "channel_id" => "C_ATLAS",
      "message_ts_us" => 1_787_019_001_000_001,
      "message_ts" => "1787019001.000001",
      "thread_ts" => "",
      "version" => 3_574_038_002_000_002,
      "deleted" => false,
      "actor_kind" => "user",
      "actor_id" => "U_HUMAN",
      "actor_label" => "",
      "subtype" => "",
      "text" => "please review this update",
      "ingest_at" => "2026-09-01T00:00:01.123Z"
    }
  end

  defp thread_row, do: Map.put(row(), "payload", "")

  defp serve_row, do: Map.put(thread_row(), "observed_ts_us", 0)

  defp index_row(row) do
    %{
      "message_ts_us" => row["message_ts_us"],
      "payload_bytes" => byte_size(row["payload"] || ""),
      "text_bytes" => byte_size(row["text"] || "")
    }
  end
end
