defmodule SalixIM.SlackMirrorServeTest do
  @moduledoc """
  Agent-facing Slack history/replies/search tools read the mirror when it is on.
  Backfill and `API.conversation_*` stay on Slack; search has no Slack HTTP path.
  """
  use SystemsClock.Case, async: false

  use SalixAgent.TestSupport.Settle
  alias SalixIM.Provider.Slack
  alias SalixStore.Repo

  defmodule Mirror do
    @moduledoc false
    def record_batch(_rows), do: :ok
    def record_reaction_batch(_rows), do: :ok
    def record_pin_batch(_rows), do: :ok
    def record_metadata_batch(_rows), do: :ok
  end

  defmodule Reader do
    @moduledoc false
    def history(scope, opts) do
      SystemsRuntime.Proc.send(SystemsRuntime.Proc.self(), {:mirror_history, scope, opts})

      {:ok,
       %{
         messages: [
           %{
             "type" => "message",
             "ts" => "1787019000.000100",
             "text" => "from-mirror-history",
             "user" => "U1"
           }
         ],
         next_cursor: nil,
         has_more?: false
       }}
    end

    def replies(scope, root_ts, opts) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.Proc.self(),
        {:mirror_replies, scope, root_ts, opts}
      )

      {:ok,
       %{
         messages: [
           %{
             "type" => "message",
             "ts" => root_ts,
             "text" => "from-mirror-replies",
             "user" => "U1"
           }
         ],
         next_cursor: nil,
         has_more?: false
       }}
    end

    def search(scope, opts) do
      SystemsRuntime.Proc.send(SystemsRuntime.Proc.self(), {:mirror_search, scope, opts})

      {:ok,
       %{
         messages: [
           %{
             "type" => "message",
             "ts" => "1787019000.000100",
             "text" => "from-mirror-search",
             "user" => "U1",
             "channel" => "C9"
           }
         ],
         next_cursor: nil,
         has_more?: false
       }}
    end
  end

  # 200 hits, newest first, keyed like the ClickHouse reader: the page after
  # (ts_us, channel) holds the hits ordered strictly before it.
  defmodule BulkReader do
    @moduledoc false
    @base_us 1_787_000_000_000_000

    def hits do
      for n <- 199..0//-1 do
        ts_us = @base_us + n * 1_000_000
        seconds = div(ts_us, 1_000_000)
        ts = "#{seconds}.000000"

        text =
          if rem(n, 5) == 0,
            do: "short deploy note #{n}",
            else:
              String.duplicate("部署流水线日志记录", 60) <>
                " Deploy #{n} " <> String.duplicate("测试环境回滚", 80)

        %{
          "type" => "message",
          "ts" => ts,
          "text" => text,
          "user" => "U1",
          "channel" => if(rem(n, 2) == 0, do: "C9", else: "C8"),
          "ts_us" => ts_us
        }
      end
    end

    def search(scope, opts) do
      SystemsRuntime.Proc.send(SystemsRuntime.Proc.self(), {:bulk_search, scope, opts})
      limit = Keyword.fetch!(opts, :limit)

      rest =
        case {opts[:cursor_ts_us], opts[:cursor_channel_id]} do
          {nil, nil} ->
            hits()

          {ts_us, channel} ->
            Enum.filter(hits(), &({&1["ts_us"], &1["channel"]} < {ts_us, channel}))
        end

      page = Enum.take(rest, limit)
      last = List.last(page)
      has_more? = length(rest) > limit

      {:ok,
       %{
         messages: Enum.map(page, &Map.delete(&1, "ts_us")),
         next_cursor: if(has_more?, do: {last["ts_us"], last["channel"]}, else: nil),
         has_more?: has_more?
       }}
    end
  end

  defmodule NoHistoryReader do
    @moduledoc false
    def read_thread(_scope, _root_ts, _opts), do: {:error, :unused}
  end

  setup do
    previous_mirror = SystemsRuntime.get_env(:salix_im, :slack_message_mirror_mod)
    previous_reader = SystemsRuntime.get_env(:salix_im, :slack_message_mirror_reader_mod)

    on_exit(fn ->
      restore_env(:salix_im, :slack_message_mirror_mod, previous_mirror)
      restore_env(:salix_im, :slack_message_mirror_reader_mod, previous_reader)
    end)

    Repo.query!("DELETE FROM slack_mirror_outbox")
    :ok
  end

  test "slack.get_channel_history reads the mirror instead of Slack" do
    SystemsRuntime.put_env(:salix_im, :slack_message_mirror_mod, Mirror)
    SystemsRuntime.put_env(:salix_im, :slack_message_mirror_reader_mod, Reader)

    assert {:ok, %{"messages" => [message], "has_more" => false}} =
             Slack.call(%{}, connect(), "slack.get_channel_history", %{
               "channel" => "C9",
               "oldest" => "1787018000.000000",
               "latest" => "1787019000.000200",
               "inclusive" => true
             })

    assert message["text"] == "from-mirror-history"
    assert_received {:mirror_history, scope, opts}
    assert scope["channel_id"] == "C9"
    assert opts[:oldest] == "1787018000.000000"
    assert opts[:latest] == "1787019000.000200"
    assert opts[:inclusive] == true
  end

  test "a finished mirror page that is not fully indexed is incomplete, not empty" do
    SystemsRuntime.put_env(:salix_im, :slack_message_mirror_mod, Mirror)
    SystemsRuntime.put_env(:salix_im, :slack_message_mirror_reader_mod, Reader)

    assert {:ok, page} =
             Slack.call(%{}, connect(), "slack.get_channel_history", %{"channel" => "C9"})

    assert page["messages"] != []
    assert page["incomplete"]["reason"] == "not_synced"
    refute Map.has_key?(hd(page["messages"]), "stale")
  end

  test "slack.search reads the mirror and does not call Slack" do
    SystemsRuntime.put_env(:salix_im, :slack_message_mirror_mod, Mirror)
    SystemsRuntime.put_env(:salix_im, :slack_message_mirror_reader_mod, Reader)

    assert {:ok, page} =
             Slack.call(%{}, connect(), "slack.search", %{"query" => "deploy"})

    assert hd(page["messages"])["text"] == "from-mirror-search"
    assert page["query"] == "deploy"
    assert_received {:mirror_search, scope, opts}
    assert scope == %{"tenant_id" => "ten1_mirror", "workspace_id" => "T_MIRROR"}
    assert opts[:patterns] == ["%deploy%"]
    refute Map.has_key?(scope, "channel_id")
  end

  test "slack.search pages fit 48 KB, cut long text to a hit window, and resume without loss" do
    SystemsRuntime.put_env(:salix_im, :slack_message_mirror_mod, Mirror)
    SystemsRuntime.put_env(:salix_im, :slack_message_mirror_reader_mod, BulkReader)

    pages = search_all(%{"query" => "deploy", "count" => 50}, [])

    assert_received {:bulk_search, _scope, opts}
    assert opts[:limit] == 50

    for page <- pages do
      assert byte_size(Jason.encode!(page)) <= 48 * 1024
    end

    # A long page is cut by bytes before count, and the cut page still says
    # there is more.
    assert Enum.any?(pages, &(length(&1["messages"]) < 50 and &1["has_more"] == true))

    messages = Enum.flat_map(pages, & &1["messages"])
    expected = BulkReader.hits()

    assert Enum.map(messages, &{&1["channel"], &1["ts"]}) ==
             Enum.map(expected, &{&1["channel"], &1["ts"]})

    for {message, hit} <- Enum.zip(messages, expected) do
      if String.length(hit["text"]) <= 400 do
        assert message["text"] == hit["text"]
        refute Map.has_key?(message, "truncated")
      else
        assert message["truncated"] == true
        assert String.starts_with?(message["text"], "...")
        assert String.ends_with?(message["text"], "...")
        assert message["text"] =~ ~r/Deploy \d+/
        assert String.valid?(message["text"])
        assert String.length(message["text"]) <= 366
        assert String.starts_with?(message["permalink"], "https://mirror.slack.com/archives/")
      end
    end
  end

  test "slack.search ignores scope tool_call_id and still rejects caller unknown params" do
    SystemsRuntime.put_env(:salix_im, :slack_message_mirror_mod, Mirror)
    SystemsRuntime.put_env(:salix_im, :slack_message_mirror_reader_mod, Reader)

    scope_without_id = %{agent_id: "agt1_search"}
    scope_with_id = %{agent_id: "agt1_search", tool_call_id: "call_search_123"}

    basic_params = %{"query" => "deploy"}

    assert {:ok, expected_basic} =
             Slack.call(scope_without_id, %{}, connect(), "slack.search", basic_params)

    assert {:ok, actual_basic} =
             Slack.call(scope_with_id, %{}, connect(), "slack.search", basic_params)

    assert actual_basic == expected_basic

    # Also cover count/sort/sort_dir/cursor via BulkReader
    SystemsRuntime.put_env(:salix_im, :slack_message_mirror_reader_mod, BulkReader)

    assert {:ok, first_page} =
             Slack.call(scope_with_id, %{}, connect(), "slack.search", %{
               "query" => "deploy",
               "count" => 5,
               "sort" => "timestamp",
               "sort_dir" => "desc"
             })

    cursor = first_page["response_metadata"]["next_cursor"]
    assert is_binary(cursor) and cursor != ""

    paged_params = %{
      "query" => "deploy",
      "count" => 5,
      "sort" => "timestamp",
      "sort_dir" => "desc",
      "cursor" => cursor
    }

    assert {:ok, expected_paged} =
             Slack.call(scope_without_id, %{}, connect(), "slack.search", paged_params)

    assert {:ok, actual_paged} =
             Slack.call(scope_with_id, %{}, connect(), "slack.search", paged_params)

    assert actual_paged == expected_paged

    # Explicit unknown keys from the caller (including "__tool_call_id" and "foo") stay rejected
    assert {:error, err_internal} =
             Slack.call(scope_with_id, %{}, connect(), "slack.search", %{
               "query" => "deploy",
               "__tool_call_id" => "caller_injected"
             })

    assert err_internal =~ "unknown parameter(s): __tool_call_id"
    assert err_internal =~ "supported: query, count (or limit), cursor, sort, sort_dir"

    assert {:error, err_foo} =
             Slack.call(scope_with_id, %{}, connect(), "slack.search", %{
               "query" => "deploy",
               "foo" => "bar"
             })

    assert err_foo =~ "unknown parameter(s): foo"
    assert err_foo =~ "supported: query, count (or limit), cursor, sort, sort_dir"
  end

  test "slack.search accepts limit alias and returns actionable diagnostics for invalid parameters" do
    SystemsRuntime.put_env(:salix_im, :slack_message_mirror_mod, Mirror)
    SystemsRuntime.put_env(:salix_im, :slack_message_mirror_reader_mod, Reader)

    assert {:ok, _page} =
             Slack.call(%{}, connect(), "slack.search", %{"query" => "deploy", "limit" => 10})

    assert_received {:mirror_search, _scope, opts}
    assert opts[:limit] == 10

    assert {:ok, _page} =
             Slack.call(%{}, connect(), "slack.search", %{
               "query" => "deploy",
               "count" => 10,
               "limit" => 10
             })

    assert_received {:mirror_search, _scope, opts_same}
    assert opts_same[:limit] == 10

    assert {:error, "pass either count or limit, not conflicting values"} =
             Slack.call(%{}, connect(), "slack.search", %{
               "query" => "deploy",
               "count" => 10,
               "limit" => 20
             })

    for bad <- [
          %{"query" => "deploy", "count" => 0},
          %{"query" => "deploy", "count" => 51},
          %{"query" => "deploy", "count" => nil},
          %{"query" => "deploy", "count" => "10"},
          %{"query" => "deploy", "limit" => -1},
          %{"query" => "deploy", "limit" => 200},
          %{"query" => "deploy", "limit" => nil},
          %{"query" => "deploy", "limit" => "10"}
        ] do
      assert {:error, err} = Slack.call(%{}, connect(), "slack.search", bad)
      assert err =~ "must be an integer between 1 and 50"
      refute err == "invalid_arguments"
    end

    assert {:error, "sort=score is not supported; sort is timestamp only"} =
             Slack.call(%{}, connect(), "slack.search", %{"query" => "deploy", "sort" => "score"})

    for bad_sort <- ["relevance", "TIMESTAMP", nil] do
      assert {:error, sort_err} =
               Slack.call(%{}, connect(), "slack.search", %{
                 "query" => "deploy",
                 "sort" => bad_sort
               })

      assert sort_err =~ "invalid sort"
      assert sort_err =~ ~s(only "timestamp" is supported)
    end

    for bad_dir <- ["up", "ASC", nil] do
      assert {:error, dir_err} =
               Slack.call(%{}, connect(), "slack.search", %{
                 "query" => "deploy",
                 "sort_dir" => bad_dir
               })

      assert dir_err =~ "invalid sort_dir"
      assert dir_err =~ ~s(supported: "asc" or "desc")
    end

    for bad_cursor <- ["*", "not-a-valid-cursor", nil] do
      assert {:error, cur_err} =
               Slack.call(%{}, connect(), "slack.search", %{
                 "query" => "deploy",
                 "cursor" => bad_cursor
               })

      assert cur_err =~ "invalid cursor"
      refute cur_err == "invalid_arguments"
    end

    assert {:error, chan_err} =
             Slack.call(%{}, connect(), "slack.search", %{
               "query" => "deploy",
               "channel" => "C123"
             })

    assert chan_err =~ "unknown parameter(s): channel"
    assert chan_err =~ "supported: query, count (or limit), cursor, sort, sort_dir"

    assert {:error, terms_err} =
             Slack.call(%{}, connect(), "slack.search", %{
               "query" => "a b c d e f g h i"
             })

    assert terms_err == "too many search terms (max 8)"
  end

  defmodule OverBudgetReader do
    @moduledoc false
    def search(_scope, _opts),
      do:
        {:error,
         {:read_over_budget,
          %{code: 159, message: "Code: 159. DB::Exception: Timeout exceeded for PRIVATE_TERM"}}}
  end

  test "slack.search logs over-budget code and reason without leaking raw exception body" do
    SystemsRuntime.put_env(:salix_im, :slack_message_mirror_mod, Mirror)
    SystemsRuntime.put_env(:salix_im, :slack_message_mirror_reader_mod, OverBudgetReader)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:error, msg} = Slack.call(%{}, connect(), "slack.search", %{"query" => "deploy"})
        assert msg =~ "narrow with in:, from:, after:, or a longer keyword"
      end)

    assert log =~ "slack.search read over budget"
    assert log =~ "reason=timeout_exceeded"
    assert log =~ "code=159"
    refute log =~ "PRIVATE_TERM"
    refute log =~ "DB::Exception"
  end

  test "slack.search and get_channel_history use coverage/3, omit older_than on unstarted holes, and fail closed on ledger errors" do
    SystemsRuntime.put_env(:salix_im, :slack_message_mirror_mod, Mirror)
    SystemsRuntime.put_env(:salix_im, :slack_message_mirror_reader_mod, Reader)

    Repo.query!("DELETE FROM slack_mirror_channel_watermarks WHERE tenant_id = 'ten1_mirror'")

    # 1) Empty workspace -> not_synced (no older_than)
    assert {:ok, empty_page} = Slack.call(%{}, connect(), "slack.search", %{"query" => "deploy"})
    assert empty_page["incomplete"] == %{"reason" => "not_synced"}
    refute Map.has_key?(empty_page["incomplete"], "older_than")

    # 2) Single partial channel -> not_synced with older_than
    # 2026-08-10 = 1_786_320_000s
    c1 = %{
      "tenant_id" => "ten1_mirror",
      "workspace_id" => "T_MIRROR",
      "channel_id" => "C01COV001"
    }

    c2 = %{
      "tenant_id" => "ten1_mirror",
      "workspace_id" => "T_MIRROR",
      "channel_id" => "C01COV002"
    }

    {:ok, _} = SalixStore.SlackMirrorBackfillLedger.claim_channel(c1, 60_000)

    :ok =
      SalixStore.SlackMirrorBackfillLedger.lower_watermark(
        c1,
        1_786_320_000_000_000,
        1_786_500_000_000_000
      )

    assert {:ok, partial_page} =
             Slack.call(%{}, connect(), "slack.search", %{"query" => "deploy"})

    assert partial_page["incomplete"] == %{
             "reason" => "not_synced",
             "older_than" => "1786320000.000000"
           }

    # after: past the partial floor -> complete
    assert {:ok, after_page} =
             Slack.call(%{}, connect(), "slack.search", %{"query" => "deploy after:2026-08-15"})

    refute Map.has_key?(after_page, "incomplete")

    # 3) Mixed unstarted (NULL) + partial (>0) -> not_synced WITHOUT misleading older_than
    {:ok, _} = SalixStore.SlackMirrorBackfillLedger.claim_channel(c2, 60_000)

    assert {:ok, mixed_page} = Slack.call(%{}, connect(), "slack.search", %{"query" => "deploy"})
    assert mixed_page["incomplete"] == %{"reason" => "not_synced"}
    refute Map.has_key?(mixed_page["incomplete"], "older_than")

    # Single-channel isolation: in:C01COV001 keeps its older_than, in:C01COV002 omits older_than
    assert {:ok, ch1_page} =
             Slack.call(%{}, connect(), "slack.search", %{"query" => "in:C01COV001 deploy"})

    assert ch1_page["incomplete"] == %{
             "reason" => "not_synced",
             "older_than" => "1786320000.000000"
           }

    assert {:ok, ch2_page} =
             Slack.call(%{}, connect(), "slack.search", %{"query" => "in:C01COV002 deploy"})

    assert ch2_page["incomplete"] == %{"reason" => "not_synced"}

    # get_channel_history on unstarted channel omits nil older_than
    assert {:ok, hist_unstarted} =
             Slack.call(%{}, connect(), "slack.get_channel_history", %{"channel" => "C01COV002"})

    assert hist_unstarted["incomplete"] == %{"reason" => "not_synced"}
    refute Map.has_key?(hist_unstarted["incomplete"], "older_than")

    # 4) All exhausted -> complete (no incomplete key)
    :ok = SalixStore.SlackMirrorBackfillLedger.mark_exhausted(c1)
    :ok = SalixStore.SlackMirrorBackfillLedger.mark_exhausted(c2)

    assert {:ok, done_page} = Slack.call(%{}, connect(), "slack.search", %{"query" => "deploy"})
    refute Map.has_key?(done_page, "incomplete")

    # 5) Ledger query error (malformed workspace key) -> fail-closed not_synced on both search & history
    bad_conn = Map.put(connect(), "workspace_id", " ")

    assert {:ok, err_search} = Slack.call(%{}, bad_conn, "slack.search", %{"query" => "deploy"})
    assert err_search["incomplete"] == %{"reason" => "not_synced"}

    assert {:ok, err_hist} =
             Slack.call(%{}, bad_conn, "slack.get_channel_history", %{"channel" => "C01COV001"})

    assert err_hist["incomplete"] == %{"reason" => "not_synced"}
  end

  defp search_all(params, acc) do
    assert {:ok, page} = Slack.call(%{}, connect(), "slack.search", params)
    acc = [page | acc]

    if page["has_more"] do
      cursor = page["response_metadata"]["next_cursor"]
      assert cursor != ""
      search_all(Map.put(params, "cursor", cursor), acc)
    else
      Enum.reverse(acc)
    end
  end

  defp connect do
    %{
      "tenant_id" => "ten1_mirror",
      "workspace_id" => "T_MIRROR",
      "workspace_url" => "https://mirror.slack.com",
      "channel_id" => "C_MIRROR"
    }
  end

  defp restore_env(app, key, nil), do: SystemsRuntime.delete_env(app, key)
  defp restore_env(app, key, value), do: SystemsRuntime.put_env(app, key, value)
end
