defmodule SalixAgent.SessionHistoryTest do
  use SystemsClock.Case, async: false
  use SalixAgent.TestSupport.Settle
  alias SalixAgent.SessionHistory.{Document, Hot, Source, Worker}
  alias SalixAgent.Tools.History
  alias SalixAgent.InternalSession
  alias SalixAgent.InternalSessionStore.{PG, PGCodec, Revision}
  alias SalixStore.{Codec, Keys, S3, SealedSegments}
  alias SalixStore.Repo
  @session "ses1_0000000000000000991"

  defmodule Cold do
    def transfer(a, s, docs) do
      Process.put(:cold_calls, Process.get(:cold_calls, 0) + 1)

      case Process.get(:cold_failure) do
        nil ->
          Process.put(
            {:cold, a, s},
            Enum.uniq_by((Process.get({:cold, a, s}) || []) ++ docs, &{&1["seq"], &1["part"]})
          )

          :ok

        failure ->
          {:error, failure}
      end
    end

    def search(a, s, q, ceiling, before, part, limit) do
      if Process.get(:cold_failure) do
        {:error, :unavailable}
      else
        rows =
          (Process.get({:cold, a, s}) || [])
          |> Enum.filter(
            &(&1["seq"] <= ceiling and {&1["seq"], &1["part"]} < {before, part} and
                ((is_nil(q) and &1["part"] == 0) or
                   (is_list(q) and &1["kind"] != "fact" and
                      Enum.all?(q, fn t -> String.contains?(&1["text"], t) end))))
          )
          |> Enum.sort_by(&{&1["seq"], &1["part"]}, :desc)
          |> Enum.take(limit)

        {:ok, rows}
      end
    end

    def summaries(a, s, kind, terms, ceiling, limit) do
      rows =
        (Process.get({:cold, a, s}) || [])
        |> Enum.filter(
          &(&1["seq"] <= ceiling and &1["tool_name"] == kind and
              Enum.any?(terms, fn t -> String.contains?(&1["text"], t) end))
        )
        |> Enum.sort_by(&{&1["seq"], &1["part"]}, :desc)
        |> Enum.take(limit)

      {:ok, rows}
    end
  end

  setup do
    start_supervised!(SalixStore.S3.Fake)
    start_supervised!(SalixAgent.SessionHistory.Scheduler)

    opts =
      SalixStore.Repo.config()
      |> Keyword.drop([:name, :pool, :pool_size])
      |> Keyword.put(:pool_size, 4)

    start_supervised!({SalixStore.SessionHistoryRepo, opts})
    old = SystemsRuntime.get_env(:salix_agent, :session_history_cold)
    SystemsRuntime.put_env(:salix_agent, :session_history_cold, Cold)

    on_exit(fn ->
      if old,
        do: SystemsRuntime.put_env(:salix_agent, :session_history_cold, old),
        else: SystemsRuntime.delete_env(:salix_agent, :session_history_cold)
    end)

    agent = "history-test-#{Base.encode16(SystemsRuntime.Proc.random_bytes(16))}"

    SalixAgent.TestSupport.SessionFixture.cleanup_on_exit(agent)

    Repo.query!(
      "INSERT INTO salix_agents (agent_id,tenant_id,group_id,role,config_revision,config_payload,owner_node,owner_epoch,lease_until,root_revision) VALUES($1,'tenant','group','worker',1,$2,'owner',1,clock_timestamp()+interval '1 minute',1)",
      [agent, PGCodec.encode(%{})]
    )

    %{agent: agent, ctx: %{agent_id: agent, session_id: @session}}
  end

  defp state(agent, count) do
    messages =
      for seq <- 1..count, do: %{id: seq, seq: seq, role: "user", content: "needle #{seq}"}

    %{
      InternalSession.export(InternalSession.new(agent, @session, %{}))
      | storage_format: 3,
        messages: messages,
        last_seq: count,
        next_message_id: count + 1
    }
  end

  defp save(state) do
    refs =
      Map.new(state.segment_catalog || [], fn [first, last, messages, bytes] ->
        {first,
         %{
           "first_seq" => first,
           "last_seq" => last,
           "record_count" => last - first + 1,
           "message_count" => messages,
           "uncompressed_bytes" => bytes,
           "encoding" => "etf.zst",
           "object_key" =>
             Keys.agent_internal_runtime_session_segment(state.agent_id, state.session_id, first),
           "source_session" => nil
         }}
      end)

    state = state |> Map.put(:archive_refs, refs) |> InternalSession.open()

    fresh = %Revision{
      state: state,
      cursor: InternalSession.start_revision(state, nil),
      revision: nil
    }

    assert {:ok, _} = fresh |> PG.freeze(1) |> PG.execute()
  end

  defp search(ctx, args \\ %{}),
    do: History.search(Map.merge(%{"query" => "needle"}, args), ctx) |> Jason.decode!()

  test "search is session-scoped and includes original history after compaction and segment archival",
       %{agent: agent, ctx: ctx} do
    state = state(agent, 3)

    full = %{
      seq: 1,
      kind: "tool_result",
      data: %{"tool_name" => "env.exec", "result_json" => "needle original tool payload"}
    }

    records = [
      full,
      %{seq: 2, kind: "message", data: %{"id" => 2, "role" => "user", "content" => "other text"}}
    ]

    {:ok, _} =
      S3.put(
        Keys.agent_internal_runtime_session_segment(agent, @session, 1),
        SealedSegments.encode(records)
      )

    entry = SealedSegments.entry_for(records)

    state = %{
      state
      | messages: [List.last(state.messages)],
        archived_through: 2,
        compacted_seq: 2,
        compacted_through: 2,
        summary: "short summary",
        segment_catalog: [entry]
    }

    save(state)
    Worker.index(agent, @session)
    Worker.index(agent, @session)
    result = search(ctx)
    assert result["complete"]
    assert Enum.any?(result["results"], &String.contains?(&1["snippet"], "original tool payload"))
    original = History.get(%{"seq" => 1}, ctx) |> Jason.decode!()
    assert original["text"] == "needle original tool payload"
    assert search(ctx, %{"session_id" => "other"})["complete"] == false
    assert {:ok, head} = Source.read(agent, @session)
    assert {:ok, %{kind: "tool_result"}} = Source.record(agent, head, 1)
  end

  test "search matches every term of a multi-word query in any order", %{agent: agent, ctx: ctx} do
    state = state(agent, 3)

    messages = [
      %{
        id: 1,
        seq: 1,
        role: "assistant",
        content: "Saved the Telethon login to /tg/session_string.txt"
      },
      %{id: 2, seq: 2, role: "user", content: "watch Shadow TPOM on Telegram"},
      %{id: 3, seq: 3, role: "user", content: "unrelated"}
    ]

    save(%{state | messages: messages})
    Worker.index(agent, @session)

    seqs = fn query -> Enum.map(search(ctx, %{"query" => query})["results"], & &1["seq"]) end

    assert seqs.("telegram 沙箱 安装 telethon 登录") == []
    assert seqs.("session_string telethon") == [1]
    assert seqs.("tpom  Shadow") == [2]
    assert seqs.("telethon shadow") == []

    assert search(ctx, %{"query" => Enum.map_join(1..9, " ", &"t#{&1}")})["error"] ==
             "history_unavailable_or_invalid_request"
  end

  defp summary_fact(seq, text) do
    %{
      "seq" => seq,
      "kind" => "compaction_summary",
      "source" => "compaction",
      "event" => %{
        "summary" => text,
        "compacted_through" => seq,
        "summary_sequence" => seq
      }
    }
  end

  test "search results hold original records; replaced summaries are episodes, all summaries replay",
       %{agent: agent, ctx: ctx} do
    state = state(agent, 4)

    messages = [
      %{
        id: 1,
        seq: 1,
        role: "user",
        content: "send the morning brief to Telegram"
      },
      %{
        id: 2,
        seq: 3,
        role: "user",
        content: "fix the Telegram markdown"
      }
    ]

    # seq 2 was replaced by the compaction that moved compacted_seq to 3; seq 4
    # is the summary still in model context.
    save(%{
      state
      | messages: messages,
        compacted_seq: 3,
        events: [
          summary_fact(
            2,
            "## Telegram account\n- Telethon login on the Mac for the Telegram account\n- session ~/.tg_user.session"
          ),
          summary_fact(4, "## Brief\n- sent to Telegram chat 335416158 via telethon")
        ]
    })

    Worker.index(agent, @session)

    result = search(ctx, %{"query" => "telethon telegram"})
    assert result["results"] == []
    assert [%{"seq" => 2, "matched_terms" => 2} = first] = result["episodes"]
    assert first["snippet"] =~ "telethon login on the mac for the telegram account"

    telegram = search(ctx, %{"query" => "telegram"})
    assert Enum.map(telegram["results"], & &1["seq"]) == [3, 1]
    assert Enum.map(telegram["episodes"], & &1["seq"]) == [2]

    # No episode matches: no episodes key.
    refute Map.has_key?(search(ctx, %{"query" => "markdown"}), "episodes")

    # Replay: the listing and get read every summary, the current one included.
    listed = History.list(%{}, ctx) |> Jason.decode!()
    assert Enum.map(listed["results"], & &1["seq"]) == [4, 3, 2, 1]
    assert History.get(%{"seq" => 4}, ctx) |> Jason.decode!() |> Map.get("text") =~ "335416158"
    assert History.get(%{"seq" => 2}, ctx) |> Jason.decode!() |> Map.get("text") =~ "tg_user"

    next = search(ctx, %{"query" => "telegram", "limit" => 1})

    refute Map.has_key?(
             search(ctx, %{"query" => "telegram", "cursor" => next["next_cursor"]}),
             "episodes"
           )
  end

  test "a summary longer than one index part ranks by the terms of all its parts", %{
    agent: agent,
    ctx: ctx
  } do
    state = state(agent, 3)
    filler = String.duplicate("x", 450)
    long = "alpha opened the run\n" <> String.duplicate("filler line\n", 750) <> "beta closed it"
    assert String.length(long) > 8_500

    save(%{
      state
      | messages: [%{id: 1, seq: 3, role: "user", content: "next"}],
        compacted_seq: 3,
        events: [
          summary_fact(1, long),
          summary_fact(2, "## Notes\n" <> filler <> "\n- the zebra key decided it\n- done")
        ]
    })

    Worker.index(agent, @session)

    assert [%{"seq" => 1, "matched_terms" => 2}] =
             search(ctx, %{"query" => "alpha beta"})["episodes"]

    assert [%{"seq" => 2, "snippet" => snippet}] = search(ctx, %{"query" => "zebra"})["episodes"]
    assert snippet =~ "the zebra key decided it"
    assert String.length(snippet) <= 400
  end

  test "an unimported legacy source cannot masquerade as an empty complete PG history", %{
    agent: agent,
    ctx: ctx
  } do
    source = %{state(agent, 1) | storage_format: 1, last_seq: 0}

    {:ok, _} =
      S3.put(
        Keys.agent_internal_runtime_session(agent, @session),
        Codec.encode_snapshot(source)
      )

    result = search(ctx)
    refute result["complete"]
    assert result["reason"] == "not_found"
    assert {:error, :not_found} = Source.read(agent, @session)
  end

  test "list returns one brief entry per record and get returns paged single-record details", %{
    agent: agent,
    ctx: ctx
  } do
    source = state(agent, 3)
    long = %{hd(source.messages) | content: String.duplicate("a", 20_000) <> "original tail"}
    source = %{source | messages: [long | tl(source.messages)]}
    save(source)
    Worker.index(agent, @session)
    first = History.list(%{"limit" => 2}, ctx) |> Jason.decode!()
    assert Enum.map(first["results"], & &1["seq"]) == [3, 2]

    assert Enum.all?(
             first["results"],
             &(String.length(&1["preview"]) <= 160 and not Map.has_key?(&1, "text"))
           )

    next = History.list(%{"cursor" => first["next_cursor"]}, ctx) |> Jason.decode!()
    assert Enum.map(next["results"], & &1["seq"]) == [1]
    detail = History.get(%{"seq" => 1}, ctx) |> Jason.decode!()
    assert detail["role"] == "user"
    assert detail["kind"] == "message"
    assert String.length(detail["text"]) == 8000
    assert detail["next_offset"] == 8000
    tail = History.get(%{"seq" => 1, "offset" => 16_000}, ctx) |> Jason.decode!()
    assert String.ends_with?(tail["text"], "original tail")
    assert is_nil(tail["next_offset"])
    refute (History.list(%{"session_id" => "other"}, ctx) |> Jason.decode!())["complete"]

    assert (History.list(%{"cursor" => "bogus"}, ctx) |> Jason.decode!())["reason"] ==
             "invalid_cursor"

    assert (History.get(%{"seq" => 0}, ctx) |> Jason.decode!())["reason"] == "invalid_arguments"
  end

  test "one maintenance visit indexes a backlog larger than one source page", %{agent: agent} do
    save(state(agent, 300))
    id = {__MODULE__, make_ref()}
    owner = self()

    # The setup starts the history repo with the main repo's configuration.
    events =
      [
        SalixStore.SessionHistoryRepo.config()[:telemetry_prefix],
        Repo.config()[:telemetry_prefix]
      ]
      |> Enum.uniq()
      |> Enum.map(&(&1 ++ [:query]))

    :ok =
      :telemetry.attach_many(
        id,
        events,
        fn _, _, %{query: query, result: result}, _ ->
          cond do
            query =~ "INSERT INTO agent_session_history_documents" ->
              {:ok, %{num_rows: rows}} = result
              send(owner, {:history_insert, rows})

            query =~ "SET indexed_through" ->
              send(owner, :history_append)

            true ->
              :ok
          end
        end,
        nil
      )

    try do
      Worker.index(agent, @session)
    after
      :telemetry.detach(id)
    end

    assert Hot.state(agent, @session).indexed == 300
    inserts = drain_messages(:history_insert)
    # Each append writes its whole batch with one statement.
    assert length(inserts) == length(drain_messages(:history_append))
    assert Enum.sum(inserts) == 300
  end

  defp drain_messages(tag, acc \\ []) do
    receive do
      {^tag, value} -> drain_messages(tag, [value | acc])
      ^tag -> drain_messages(tag, [tag | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  # The first hot window holds no hit, one hit stays hot and the rest are cold.
  @hits [800, 500, 100]
  test "a search that runs out of time resumes from where it stopped", %{agent: agent, ctx: ctx} do
    messages =
      for seq <- 1..1000,
          do: %{
            id: seq,
            seq: seq,
            role: "user",
            content: if(seq in @hits, do: "needle", else: "hay")
          }

    save(%{state(agent, 1000) | messages: messages})
    Worker.index(agent, @session)
    assert Hot.state(agent, @session).cold > 0

    SystemsRuntime.put_env(:salix_agent, :session_history_scan_budget_ms, 0)
    on_exit(fn -> SystemsRuntime.delete_env(:salix_agent, :session_history_scan_budget_ms) end)

    pages =
      Stream.unfold(%{}, fn
        nil ->
          nil

        args ->
          (page = search(ctx, args)) &&
            {page, page["next_cursor"] && %{"cursor" => page["next_cursor"]}}
      end)
      |> Enum.to_list()

    assert Enum.any?(pages, &(&1["results"] == [] and &1["has_more"]))
    # No page fills its 10 results: each one the hot scan stopped says it is incomplete.
    assert Enum.all?(pages, &(&1["complete"] == not &1["has_more"]))

    assert Enum.flat_map(pages, &Enum.map(&1["results"], fn hit -> hit["seq"] end)) ==
             @hits
  end

  test "search skips cold index when hot already fills the page", %{agent: agent, ctx: ctx} do
    source = state(agent, 300)
    first = %{hd(source.messages) | content: "onlycold needle 1"}
    save(%{source | messages: [first | tl(source.messages)]})
    Worker.index(agent, @session)
    assert %{indexed: 300, cold: cold} = Hot.state(agent, @session)
    assert cold > 0

    Process.put(:cold_failure, :unavailable)
    on_exit(fn -> Process.delete(:cold_failure) end)

    hot_page = search(ctx, %{"query" => "needle", "limit" => 10})
    assert hot_page["complete"]
    assert hot_page["has_more"]
    assert Enum.map(hot_page["results"], & &1["seq"]) == Enum.to_list(300..291//-1)

    cold_miss = search(ctx, %{"query" => "onlycold"})
    assert cold_miss["reason"] == "cold_index_unavailable"

    Process.delete(:cold_failure)
    assert [%{"seq" => 1}] = search(ctx, %{"query" => "onlycold"})["results"]
  end

  test "search bounds single-record multi-part hot scans and resumes without skipping parts", %{
    agent: agent,
    ctx: ctx
  } do
    wide = "onlyfirstpart " <> String.duplicate("z", 8_192 * 200)

    assert length(Document.documents(%{seq: 2, kind: "message", data: %{"content" => wide}})) >
             128

    save(%{
      state(agent, 2)
      | messages: [
          %{id: 1, seq: 1, role: "user", content: "small"},
          %{id: 2, seq: 2, role: "user", content: wide}
        ]
    })

    Worker.index(agent, @session)
    assert %{indexed: 2, cold: 0} = Hot.state(agent, @session)

    with_scan_budget(0)
    found = pages(&History.search(&1, ctx), %{"query" => "onlyfirstpart", "limit" => 10})
    assert length(found) >= 2
    assert hd(found)["results"] == []
    refute hd(found)["complete"]
    assert hd(found)["has_more"]
    assert List.last(found)["complete"]

    hits =
      found
      |> Enum.flat_map(& &1["results"])
      |> Enum.map(&{&1["seq"], &1["part"]})

    assert hits == [{2, 0}]
  end

  defmodule PagedCold do
    def transfer(a, s, docs), do: Cold.transfer(a, s, docs)

    def summaries(a, s, kind, terms, ceiling, limit),
      do: Cold.summaries(a, s, kind, terms, ceiling, limit)

    def search_page(a, s, q, ceiling, before_seq, before_part, limit, _budget_ms) do
      high = min(ceiling, if(before_part > 0, do: before_seq, else: before_seq - 1))

      if high <= 0 or limit <= 0 do
        {:ok, [], nil}
      else
        low = max(high - 200, 0)

        rows =
          (Process.get({:cold, a, s}) || [])
          |> Enum.filter(
            &(&1["seq"] > low and &1["seq"] <= high and
                {&1["seq"], &1["part"]} < {before_seq, before_part} and
                ((is_nil(q) and &1["part"] == 0) or
                   (is_list(q) and &1["kind"] != "fact" and
                      Enum.all?(q, fn t -> String.contains?(&1["text"], t) end))))
          )
          |> Enum.sort_by(&{&1["seq"], &1["part"]}, :desc)
          |> Enum.take(limit)

        resume = if length(rows) < limit and low > 0, do: {low + 1, 0}
        {:ok, rows, resume}
      end
    end
  end

  test "search resumes across budgeted cold search_page windows", %{agent: agent, ctx: ctx} do
    messages =
      for seq <- 1..900,
          do: %{
            id: seq,
            seq: seq,
            role: "user",
            content: if(seq in [600, 150], do: "coldneedle", else: "hay")
          }

    save(%{state(agent, 900) | messages: messages})
    Worker.index(agent, @session)
    assert %{indexed: 900, cold: cold} = Hot.state(agent, @session)
    assert cold >= 600

    SystemsRuntime.put_env(:salix_agent, :session_history_cold, PagedCold)

    try do
      found = pages(&History.search(&1, ctx), %{"query" => "coldneedle", "limit" => 10})
      assert Enum.any?(found, &(&1["results"] == [] and &1["has_more"] and not &1["complete"]))
      assert List.last(found)["complete"]
      assert seqs(found) == [600, 150]
    after
      SystemsRuntime.put_env(:salix_agent, :session_history_cold, Cold)
    end
  end

  test "an oversized cold prefix parks transfer without blocking new canonical indexing", %{
    agent: agent,
    ctx: ctx
  } do
    source = state(agent, 300)
    large = %{hd(source.messages) | content: String.duplicate("x", 8192 * 128)}

    assert length(
             Document.documents(%{seq: 1, kind: "message", data: %{"content" => large.content}})
           ) > 128

    save(%{source | messages: [large | tl(source.messages)]})
    Worker.index(agent, @session)
    assert %{indexed: 300, cold: 0, parked: true} = Hot.state(agent, @session)
    # Discovery no longer reads the parked Session at all.
    assert pending_rows(agent) == 0
    due = pending_addresses()
    refute [agent, @session] in due

    # The parked record and the records after it stay readable from PG.
    assert [%{"seq" => 1} | _] = search(ctx, %{"query" => "xxxxxxxx"})["results"]
    assert [%{"seq" => 300}] = search(ctx, %{"query" => "needle 300"})["results"]

    assert {:ok, version} = PG.read(agent, @session)

    assert {:ok, _} =
             PG.commit_revision(version, 1, [
               %{"type" => "assistant", "message_id" => 301, "content" => "new range"}
             ])

    due = pending_addresses()
    assert [agent, @session] in due
    Worker.index(agent, @session)
    assert %{indexed: 301, cold: 0, parked: true} = Hot.state(agent, @session)
    assert pending_rows(agent) == 0
    due = pending_addresses()
    refute [agent, @session] in due
  end

  defp pending_rows(agent) do
    [[count]] =
      Repo.query!(
        """
        SELECT count(*) FROM agent_session_history_states
        WHERE agent_id=$1 AND (target_seq>indexed_through OR
          (cold_through<GREATEST(indexed_through-256,0) AND cold_through IS DISTINCT FROM parked_cold_through))
        """,
        [agent]
      ).rows

    count
  end

  test "cold failure defers handoff across hints while new indexing and archive work continue", %{
    agent: agent
  } do
    save(state(agent, 300))
    Process.put(:cold_failure, :unavailable)
    telemetry_id = {__MODULE__, make_ref()}
    owner = self()

    :ok =
      :telemetry.attach(
        telemetry_id,
        [:salix, :operation, :stop],
        fn _, _, metadata, _ ->
          if metadata.operation == "session_history_index",
            do: send(owner, {:index_outcome, metadata.outcome})
        end,
        nil
      )

    try do
      assert {:error, :unavailable} =
               Worker.safely("session_history_index", fn -> Worker.index(agent, @session) end)

      assert_received {:index_outcome, "error"}
    after
      :telemetry.detach(telemetry_id)
    end

    assert %{indexed: 300, cold: 0} = Hot.state(agent, @session)
    assert {:ok, %{expected_through: archived}} = PG.archive_head(agent, @session)
    assert archived > 0
    due = pending_addresses()
    refute [agent, @session] in due
    assert Process.get(:cold_calls) == 1

    assert {:ok, version} = PG.read(agent, @session)

    assert {:ok, _} =
             PG.commit_revision(version, 1, [
               %{"type" => "assistant", "message_id" => 301, "content" => "new range"}
             ])

    assert [agent, @session] in pending_addresses()
    visit = SystemsRuntime.Task.async(fn -> Worker.index(agent, @session) end)
    assert :ok = settled_await(visit)
    assert %{indexed: 301, cold: 0} = Hot.state(agent, @session)
    assert Process.get(:cold_calls) == 1

    Process.delete(:cold_failure)
    SystemsClock.advance(5_000)
    assert [agent, @session] in pending_addresses()
    assert :ok = Worker.index(agent, @session)
    assert %{indexed: 301, cold: 45} = Hot.state(agent, @session)
    :ok = Hot.defer_transfer(agent, @session, 0)
    assert Hot.state(agent, @session).transfer_ready
    due = pending_addresses()
    refute [agent, @session] in due

    id = {__MODULE__, make_ref()}
    owner = self()

    events =
      [
        SalixStore.SessionHistoryRepo.config()[:telemetry_prefix],
        Repo.config()[:telemetry_prefix]
      ]
      |> Enum.uniq()
      |> Enum.map(&(&1 ++ [:query]))

    :ok =
      :telemetry.attach_many(
        id,
        events,
        fn _, _, metadata, _ ->
          case metadata.result do
            {:ok, %{columns: columns}} when is_list(columns) ->
              if Enum.any?(columns, &(&1 in ["payload", "object_key"])),
                do: send(owner, :canonical_read)

            _ ->
              :ok
          end
        end,
        nil
      )

    try do
      assert {:ok, [_]} = PG.history_page(agent, @session, 0, 1)
      assert_received :canonical_read
      # A cold read can emit more than one directory query. Consume the
      # positive probe before measuring the caught-up worker visit.
      drain = fn recur ->
        receive do
          :canonical_read -> recur.(recur)
        after
          0 -> :ok
        end
      end

      drain.(drain)
      Worker.index(agent, @session)
      refute_received :canonical_read
    after
      :telemetry.detach(id)
    end
  end

  defp pages(tool, args) do
    Stream.unfold(args, fn
      nil ->
        nil

      args ->
        page = args |> tool.() |> Jason.decode!()

        next =
          page["next_cursor"] &&
            args |> Map.delete("before_seq") |> Map.put("cursor", page["next_cursor"])

        {page, next}
    end)
    |> Enum.to_list()
  end

  defp seqs(pages), do: Enum.flat_map(pages, &Enum.map(&1["results"], fn hit -> hit["seq"] end))

  defp with_scan_budget(ms) do
    SystemsRuntime.put_env(:salix_agent, :session_history_scan_budget_ms, ms)
    on_exit(fn -> SystemsRuntime.delete_env(:salix_agent, :session_history_scan_budget_ms) end)
  end

  test "records the index has not reached are listed and searched at once, as once indexed",
       %{agent: agent, ctx: ctx} do
    messages = [
      %{id: 1, seq: 1, role: "user", content: "needle ask"},
      %{id: 2, seq: 2, role: "assistant", content: "needle answer"},
      %{id: 3, seq: 3, role: "user", content: "needle again"}
    ]

    save(%{state(agent, 3) | messages: messages})
    assert %{indexed: 0} = Hot.state(agent, @session)

    read = fn ->
      {Jason.decode!(History.list(%{}, ctx)),
       Jason.decode!(History.search(%{"query" => "needle"}, ctx))}
    end

    {listed, found} = unindexed = read.()
    assert Enum.map(listed["results"], & &1["seq"]) == [3, 2, 1]
    assert Enum.map(found["results"], & &1["seq"]) == [3, 2, 1]
    assert listed["complete"] and found["complete"] and listed["indexed_through"] == 0

    Worker.index(agent, @session)
    assert %{indexed: 3} = Hot.state(agent, @session)
    {listed, found} = read.()
    {old_listed, old_found} = unindexed
    assert listed["results"] == old_listed["results"]
    assert found["results"] == old_found["results"]
  end

  test "pages run from the unindexed tail through the hot and cold ranges without gaps or repeats",
       %{agent: agent, ctx: ctx} do
    save(state(agent, 600))
    Worker.index(agent, @session)
    assert %{indexed: 600, cold: cold} = Hot.state(agent, @session)
    assert cold > 0
    assert {:ok, version} = PG.read(agent, @session)

    events =
      for id <- 601..640,
          do: %{"type" => "assistant", "message_id" => id, "content" => "needle tail #{id}"}

    assert {:ok, _} = PG.commit_revision(version, 1, events)
    assert %{indexed: 600} = Hot.state(agent, @session)
    assert {:ok, %{last_seq: last}} = Source.read(agent, @session)
    assert last > 600
    all = Enum.to_list(last..1//-1)

    listed = pages(&History.list(&1, ctx), %{"limit" => 20})
    assert seqs(listed) == all
    assert Enum.all?(listed, & &1["complete"])

    found = pages(&History.search(&1, ctx), %{"query" => "needle", "limit" => 20})
    assert seqs(found) == all

    # A tail scan out of time stops incomplete and its cursor resumes below it.
    with_scan_budget(0)
    sparse = pages(&History.search(&1, ctx), %{"query" => "tail 61", "limit" => 20})
    assert Enum.any?(sparse, &(not &1["complete"] and &1["has_more"]))
    hits = Enum.flat_map(sparse, & &1["results"])
    assert length(hits) == 10 and length(Enum.uniq_by(hits, & &1["seq"])) == 10
    assert Enum.all?(hits, &(&1["snippet"] =~ "needle tail 61"))
  end

  test "a search pages through the parts of a long unindexed record newest part first",
       %{agent: agent, ctx: ctx} do
    long = String.duplicate("needle ", 3000)

    save(%{
      state(agent, 2)
      | messages: [
          %{id: 1, seq: 1, role: "user", content: "needle short"},
          %{id: 2, seq: 2, role: "tool", tool_call_id: "c1", content: long}
        ]
    })

    parts = fn ->
      pages(&History.search(&1, ctx), %{"query" => "needle", "limit" => 1})
      |> Enum.flat_map(& &1["results"])
      |> Enum.map(&{&1["seq"], &1["part"]})
    end

    assert parts.() == [{2, 2}, {2, 1}, {2, 0}, {1, 0}]
    Worker.index(agent, @session)
    assert %{indexed: 2} = Hot.state(agent, @session)
    assert parts.() == [{2, 2}, {2, 1}, {2, 0}, {1, 0}]
  end

  test "before_seq lists strictly below a seq, indexed or not", %{agent: agent, ctx: ctx} do
    save(state(agent, 30))

    check = fn ->
      first = History.list(%{"before_seq" => 11, "limit" => 5}, ctx) |> Jason.decode!()
      assert Enum.map(first["results"], & &1["seq"]) == [10, 9, 8, 7, 6]

      assert seqs(pages(&History.list(&1, ctx), %{"before_seq" => 11, "limit" => 5})) ==
               Enum.to_list(10..1//-1)

      assert seqs(pages(&History.list(&1, ctx), %{"before_seq" => 1})) == []

      assert Enum.map(
               History.list(%{"before_seq" => 99}, ctx) |> Jason.decode!() |> Map.get("results"),
               & &1["seq"]
             ) ==
               Enum.to_list(30..21//-1)
    end

    check.()
    Worker.index(agent, @session)
    assert %{indexed: 30} = Hot.state(agent, @session)
    check.()

    cursor = (History.list(%{"limit" => 1}, ctx) |> Jason.decode!())["next_cursor"]

    for args <- [
          %{"before_seq" => 0},
          %{"before_seq" => "5"},
          %{"before_seq" => 5, "cursor" => cursor},
          %{"role" => "assistant"}
        ] do
      assert (History.list(args, ctx) |> Jason.decode!())["reason"] == "invalid_arguments"
    end
  end

  test "role user lists only user messages among tool traffic, archived ones included",
       %{agent: agent, ctx: ctx} do
    archived = [
      %{
        seq: 1,
        kind: "message",
        data: %{"id" => 1, "role" => "user", "content" => "archived ask"}
      },
      %{seq: 2, kind: "tool_result", data: %{"tool_name" => "env.exec", "result_json" => "out"}}
    ]

    {:ok, _} =
      S3.put(
        Keys.agent_internal_runtime_session_segment(agent, @session, 1),
        SealedSegments.encode(archived)
      )

    messages =
      for seq <- 3..62 do
        case rem(seq, 3) do
          0 ->
            %{id: seq, seq: seq, role: "user", content: "decision #{seq}"}

          1 ->
            %{
              id: seq,
              seq: seq,
              role: "assistant",
              content: "running",
              tool_calls: [
                %{
                  "id" => "call#{seq}",
                  "type" => "function",
                  "function" => %{"name" => "env.exec", "arguments" => "{}"}
                }
              ]
            }

          2 ->
            %{
              id: seq,
              seq: seq,
              role: "tool",
              tool_call_id: "call#{seq - 1}",
              content: "tool output #{seq}"
            }
        end
      end

    save(%{
      state(agent, 62)
      | messages: messages,
        archived_through: 2,
        segment_catalog: [SealedSegments.entry_for(archived)]
    })

    users = Enum.to_list(60..3//-3) ++ [1]
    args = %{"role" => "user", "limit" => 5}
    listed = pages(&History.list(&1, ctx), args)
    assert seqs(listed) == users
    assert Enum.all?(listed, &(length(&1["results"]) <= 5))
    assert List.last(Enum.flat_map(listed, & &1["results"]))["preview"] == "archived ask"

    # Below a seq, as after a handover.
    assert seqs(
             pages(&History.list(&1, ctx), %{"role" => "user", "before_seq" => 31, "limit" => 3})
           ) ==
             Enum.filter(users, &(&1 < 31))

    # Out of time, each page still makes progress and the cursor resumes exactly.
    with_scan_budget(0)
    stopped = pages(&History.list(&1, ctx), %{"role" => "user", "limit" => 20})
    assert Enum.any?(stopped, &(not &1["complete"]))
    assert seqs(stopped) == users

    # A role cursor continues only a listing of the same role.
    cursor = hd(listed)["next_cursor"]

    assert (History.list(%{"cursor" => cursor}, ctx) |> Jason.decode!())["reason"] ==
             "invalid_cursor"
  end

  test "role user entries say when each message was sent", %{agent: agent, ctx: ctx} do
    sent = %{"source_sent_at" => "2026-12-09T15:10:00Z", "received_at" => "2026-12-09T15:10:01Z"}

    save(%{
      state(agent, 3)
      | messages: [
          %{id: 1, seq: 1, role: "user", content: "old", created_at: 1_796_800_000},
          %{id: 2, seq: 2, role: "assistant", content: "reply", created_at: 1_796_800_001},
          %{id: 3, seq: 3, role: "user", content: "new", created_at: 1, input_time: sent}
        ]
    })

    assert [
             %{"seq" => 3, "at" => "2026-12-09T15:10:00Z"},
             %{"seq" => 1, "at" => "2026-12-09T07:06:40Z"}
           ] = (History.list(%{"role" => "user"}, ctx) |> Jason.decode!())["results"]
  end

  defmodule Elsewhere do
    @moduledoc false
    alias SalixAgent.Placement.LocalFleet
    def ensure_started(agent, opts), do: LocalFleet.ensure_started(agent, opts)
    def stop_existing(agent, opts), do: LocalFleet.stop_existing(agent, opts)
    def placed_here?(_agent), do: false
  end

  test "a node leaves a Session placed on another node to that node's visit", %{agent: agent} do
    save(state(agent, 40))
    assert %{indexed: 0, target: 40} = Hot.state(agent, @session)
    old = SystemsRuntime.get_env(:salix_agent, :placement)
    on_exit(fn -> restore_placement(old) end)
    SystemsRuntime.put_env(:salix_agent, :placement, Elsewhere)

    # The node this Agent is placed on is inside a visit and holds the row.
    {:ok, visits} =
      Repo.transaction(fn ->
        Repo.query!(
          "SELECT indexed_through FROM agent_session_history_states WHERE agent_id=$1 AND session_id=$2 FOR UPDATE",
          [agent, @session]
        )

        SystemsRuntime.Task.async(fn -> discover_and_visit(agent) end) |> settled_await()
      end)

    assert visits == []

    restore_placement(nil)
    assert [:ok] = discover_and_visit(agent)
    assert %{indexed: 40, target: 40} = Hot.state(agent, @session)
  end

  test "snapshot reads a consistent view without waiting on the history row lock", %{
    agent: agent
  } do
    save(state(agent, 40))
    assert :ok = Worker.index(agent, @session)
    assert %{indexed: 40, target: 40, cold: 0} = Hot.state(agent, @session)

    {:error, outcome} =
      Repo.transaction(fn ->
        Repo.query!(
          "SELECT indexed_through FROM agent_session_history_states WHERE agent_id=$1 AND session_id=$2 FOR UPDATE",
          [agent, @session]
        )

        Repo.query!(
          "DELETE FROM agent_session_history_documents WHERE agent_id=$1 AND session_id=$2",
          [agent, @session]
        )

        Repo.query!(
          "UPDATE agent_session_history_states SET cold_through=40 WHERE agent_id=$1 AND session_id=$2",
          [agent, @session]
        )

        result =
          SystemsRuntime.Task.async(fn ->
            Hot.snapshot(agent, @session, nil, 40, 41, 0, 50)
          end)
          |> settled_await()

        Repo.rollback(result)
      end)

    assert {:ok, {%{indexed: 40, cold: 0}, rows, nil}} = outcome
    assert rows != []
  end

  test "a visit with nothing to index or hand off does not wait on the history row", %{
    agent: agent
  } do
    save(state(agent, 40))
    assert :ok = Worker.index(agent, @session)
    assert %{indexed: 40, target: 40, cold: 0, transfer_ready: true} = Hot.state(agent, @session)

    # Another visit or a Session commit holds the row.
    {:ok, outcome} =
      Repo.transaction(fn ->
        Repo.query!(
          "SELECT indexed_through FROM agent_session_history_states WHERE agent_id=$1 AND session_id=$2 FOR UPDATE",
          [agent, @session]
        )

        SystemsRuntime.Task.async(fn -> visit(agent) end) |> settled_await()
      end)

    assert outcome == :ok
  end

  defp restore_placement(nil), do: SystemsRuntime.delete_env(:salix_agent, :placement)
  defp restore_placement(old), do: SystemsRuntime.put_env(:salix_agent, :placement, old)

  # One pass of this node's Worker over the due pages, then the visit its
  # Scheduler starts for this Session. Rows other tests left are discarded.
  defp discover_and_visit(agent, state \\ %{cursor: nil, archive_cursor: nil}) do
    {:noreply, next} = Worker.handle_info(:tick, state)
    queued = Worker.take_key({agent, @session})
    for {key, _} <- Worker.pending_hints(), do: Worker.take_key(key)

    cond do
      queued -> [visit(agent)]
      next.cursor -> discover_and_visit(agent, next)
      true -> []
    end
  end

  defp visit(agent) do
    Worker.index(agent, @session)
  rescue
    error in Postgrex.Error -> error.postgres.code
  end

  defp pending_addresses(cursor \\ nil, acc \\ []) do
    {page, next} = Hot.due(cursor)
    if next, do: pending_addresses(next, acc ++ page), else: acc ++ page
  end
end
