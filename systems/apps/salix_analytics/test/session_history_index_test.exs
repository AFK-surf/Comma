defmodule SalixAnalytics.SessionHistoryIndexTest do
  use SystemsClock.Case, async: false
  alias SalixAnalytics.SessionHistoryIndex, as: Index
  alias SalixAgent.SessionHistory.{Document, Hot, Worker}
  alias SalixAgent.InternalSession
  alias SalixAgent.InternalSessionStore.{PG, PGCodec, Revision}
  alias SalixStore.Repo
  @url System.get_env("SESSION_HISTORY_CLICKHOUSE_URL", "http://127.0.0.1:8123")
  @moduletag :clickhouse

  setup_all do
    SalixStore.RepoTestSetup.ensure!()
  end

  setup do
    database = "session_history_test_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    cfg = SystemsRuntime.get_env(:salix_analytics, :clickhouse)
    SystemsRuntime.put_env(:salix_analytics, :clickhouse, base_url: @url, database: database)
    start_supervised!({Finch, name: SalixAgent.SessionHistory.HTTP})
    start_supervised!({Finch, name: SalixAgent.SessionHistory.TransferHTTP})
    post!("CREATE DATABASE #{database}")

    migration =
      Path.expand(
        "../priv/clickhouse/migrations/20260909000001_create_session_history.sql",
        __DIR__
      )

    post!(File.read!(migration) |> String.replace("{{database}}", database))

    on_exit(fn ->
      post!("DROP DATABASE #{database}")

      if cfg,
        do: SystemsRuntime.put_env(:salix_analytics, :clickhouse, cfg),
        else: SystemsRuntime.delete_env(:salix_analytics, :clickhouse)
    end)

    %{database: database}
  end

  test "actual insert confirmation, retry deduplication, scope isolation and literal Unicode search" do
    documents = [doc(1, "你好跨越边界 needle %_\\"), doc(2, "next needle")]
    assert :ok = Index.transfer("agent", "session", documents)
    assert :ok = Index.transfer("agent", "session", documents)
    assert {:ok, [second, first]} = Index.search("agent", "session", ["needle"], 2, 3, 0, 20)
    assert {:ok, [^second, ^first]} = Index.search("agent", "session", nil, 2, 3, 0, 20)
    assert second["seq"] == 2
    assert first["seq"] == 1
    assert {:ok, []} = Index.search("agent", "other", ["needle"], 2, 3, 0, 20)
    assert {:ok, [^first]} = Index.search("agent", "session", ["你好"], 2, 3, 0, 20)
    assert {:ok, [^first]} = Index.search("agent", "session", ["%_\\"], 2, 3, 0, 20)
    assert {:ok, [^first]} = Index.search("agent", "session", ["needle", "你好"], 2, 3, 0, 20)
    assert {:ok, []} = Index.search("agent", "session", ["next", "你好"], 2, 3, 0, 20)
  end

  test "summaries returns one kind's rows that contain any term, newest first" do
    summary = fn seq, text ->
      %{doc(seq, text) | "kind" => "fact", "tool_name" => "compaction_summary"}
    end

    documents = [
      summary.(1, "telethon login on the mac"),
      doc(2, "telethon in a tool result"),
      summary.(3, "telegram brief"),
      summary.(4, "unrelated")
    ]

    assert :ok = Index.transfer("agent", "session", documents)

    assert {:ok, rows} =
             Index.summaries(
               "agent",
               "session",
               "compaction_summary",
               ["telethon", "telegram"],
               4,
               10
             )

    assert Enum.map(rows, & &1["seq"]) == [3, 1]

    assert {:ok, [%{"seq" => 1}]} =
             Index.summaries("agent", "session", "compaction_summary", ["telethon"], 2, 10)

    # A search reads original records only; a listing keeps every record.
    assert {:ok, [%{"seq" => 2}]} =
             Index.search("agent", "session", ["telethon"], 4, 5, 0, 20)

    assert {:ok, listed} = Index.search("agent", "session", nil, 4, 5, 0, 20)
    assert Enum.map(listed, & &1["seq"]) == [4, 3, 2, 1]
  end

  test "HTTP handoff repairs replaced placeholder text before releasing hot documents", %{
    database: database
  } do
    start_supervised!(SalixStore.S3.Fake)
    opts = Repo.config() |> Keyword.drop([:name, :pool, :pool_size]) |> Keyword.put(:pool_size, 4)
    start_supervised!({SalixStore.SessionHistoryRepo, opts})
    agent = "history-http-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    session = "ses1_0000000000000000991"
    SalixAgent.TestSupport.SessionFixture.cleanup_on_exit(agent)

    Repo.query!(
      "INSERT INTO salix_agents (agent_id,tenant_id,group_id,role,config_revision,config_payload,owner_node,owner_epoch,lease_until,root_revision) VALUES($1,'tenant','group','worker',1,$2,'owner',1,clock_timestamp()+interval '1 minute',1)",
      [agent, PGCodec.encode(%{})]
    )

    messages = for seq <- 1..300, do: %{id: seq, seq: seq, role: "user", content: "needle #{seq}"}
    first = %{hd(messages) | content: "original {{database}} needle"}

    state = InternalSession.new(agent, session, %{}) |> InternalSession.export()

    state =
      state
      |> Map.merge(%{
        storage_format: 3,
        messages: [first | tl(messages)],
        last_seq: 300,
        next_message_id: 301,
        archive_refs: %{}
      })
      |> InternalSession.open()

    revision = %Revision{
      state: state,
      cursor: InternalSession.start_revision(state, nil),
      revision: nil
    }

    assert {:ok, _} = revision |> PG.freeze(1) |> PG.execute()

    [document] =
      Document.documents(%{seq: 1, kind: "message", data: %{"content" => first.content}})

    corrupted = Map.update!(document, "text", &String.replace(&1, "{{database}}", database))
    assert :ok = Index.transfer(agent, session, [corrupted])

    assert :ok = Worker.index(agent, session)
    assert %{indexed: 300, cold: 44} = Hot.state(agent, session)
    assert {:ok, [^document]} = Index.search(agent, session, ["{{database}}"], 44, 45, 0, 20)

    assert [[0]] =
             Repo.query!(
               "SELECT count(*) FROM agent_session_history_documents WHERE agent_id=$1 AND session_id=$2 AND seq<=44",
               [agent, session]
             ).rows
  end

  test "multi-tenant overlapping parts stay under 256 MiB query memory limit on search, listing, and summaries",
       %{database: database} do
    table = "#{database}.agent_session_history"
    target_hash = post_body!("SELECT cityHash64('agt2', 'ses2') % 16")

    lo_agent =
      Enum.find_value(0..200, fn i ->
        candidate = "agt0_#{i}"

        if post_body!("SELECT cityHash64('#{candidate}', 'ses') % 16") == target_hash,
          do: candidate
      end)

    hi_agent =
      Enum.find_value(0..200, fn i ->
        candidate = "agt9_#{i}"

        if post_body!("SELECT cityHash64('#{candidate}', 'ses') % 16") == target_hash,
          do: candidate
      end)

    assert is_binary(lo_agent) and is_binary(hi_agent)

    post!("SYSTEM STOP MERGES #{table}")

    padding =
      String.duplicate("alpha beta gamma delta epsilon zeta eta theta ", 180)
      |> binary_part(0, 8150)

    for p_idx <- 0..27 do
      start_seq = p_idx * 1_000 + 1

      post!("""
      INSERT INTO #{table}
      SELECT * FROM (
        SELECT '#{lo_agent}', 'ses', toUInt64(#{p_idx + 1}), toUInt32(0), 'lo', 'message', '', '[]'
        UNION ALL
        SELECT
          'agt2', 'ses2',
          number + #{start_seq} AS seq,
          toUInt32(0) AS part,
          concat('#{padding}', toString(number + #{start_seq}), if(number = 500 AND #{p_idx} >= 20, ' targetneedle', '')) AS text,
          if(number % 200 = 0, 'fact', 'tool_result') AS kind,
          if(number % 200 = 0, 'compaction_summary', 'env.exec') AS tool_name,
          '["agent_private"]' AS label
        FROM numbers(1000)
        UNION ALL
        SELECT '#{hi_agent}', 'ses', toUInt64(#{p_idx + 1}), toUInt32(0), 'hi', 'message', '', '[]'
      )
      """)
    end

    # Overwrite seq 25501 so the stale version's `targetneedle` must be filtered out.
    post!("""
    INSERT INTO #{table}
    VALUES ('agt2', 'ses2', 25501, 0, '#{padding}25501 replaced', 'tool_result', 'env.exec', '["agent_private"]')
    """)

    # Rare search spanning 8 parts with 1 overwritten stale match.
    assert {:ok, rare_rows} =
             Index.search("agt2", "ses2", ["targetneedle"], 28_000, 28_001, 0, 21)

    assert Enum.map(rare_rows, & &1["seq"]) == [
             27_501,
             26_501,
             24_501,
             23_501,
             22_501,
             21_501,
             20_501
           ]

    # Common search matching every row across all 28 parts.
    assert {:ok, common_rows} = Index.search("agt2", "ses2", ["alpha"], 28_000, 28_001, 0, 21)
    assert length(common_rows) == 21
    assert hd(common_rows)["seq"] == 28_000

    # Listing (`terms = nil`) across all 28 parts.
    assert {:ok, listed_rows} = Index.search("agt2", "ses2", nil, 28_000, 28_001, 0, 21)
    assert Enum.map(listed_rows, & &1["seq"]) == Enum.to_list(28_000..27_980//-1)

    # Compaction summaries across all 28 parts.
    assert {:ok, summary_rows} =
             Index.summaries("agt2", "ses2", "compaction_summary", ["alpha"], 28_000, 32)

    assert length(summary_rows) == 32
    assert hd(summary_rows)["seq"] == 27_801
  end

  test "search backfills past stale overwritten candidates to fill limit", %{database: database} do
    post!("SYSTEM STOP MERGES #{database}.agent_session_history")

    assert :ok =
             Index.transfer("agt-bf", "ses-bf", [
               doc(1, "needle oldest"),
               doc(2, "needle middle"),
               doc(3, "needle newest")
             ])

    # Overwrite seq 3 to remove the term; limit=2 must backfill to include seq 1.
    assert :ok = Index.transfer("agt-bf", "ses-bf", [doc(3, "replaced without term")])

    assert {:ok, rows} = Index.search("agt-bf", "ses-bf", ["needle"], 3, 4, 0, 2)
    assert Enum.map(rows, & &1["seq"]) == [2, 1]
  end

  test "search returns cold_unavailable when backfill rounds are exhausted", %{database: database} do
    post!("SYSTEM STOP MERGES #{database}.agent_session_history")

    assert :ok =
             Index.transfer(
               "agt-bf-cap",
               "ses-bf-cap",
               for(seq <- 1..6, do: doc(seq, "needle #{seq}"))
             )

    assert :ok =
             Index.transfer(
               "agt-bf-cap",
               "ses-bf-cap",
               for(seq <- 2..6, do: doc(seq, "replaced #{seq}"))
             )

    assert {:error, :cold_unavailable} =
             Index.search("agt-bf-cap", "ses-bf-cap", ["needle"], 6, 7, 0, 1)
  end

  test "search_page scans bounded seq windows newest first and resumes without gaps or repeats" do
    docs = [
      doc(100, "needle oldest"),
      doc(8_500, "needle middle"),
      %{doc(16_808, "needle lower edge p0") | "part" => 0},
      %{doc(16_808, "needle lower edge p1") | "part" => 1},
      %{doc(16_809, "needle upper edge p0") | "part" => 0},
      %{doc(16_809, "needle upper edge p1") | "part" => 1},
      doc(25_000, "needle newest")
    ]

    assert :ok = Index.transfer("agt-win", "ses-win", docs)

    assert {:ok, page1, {16_809, 0}} =
             Index.search_page("agt-win", "ses-win", ["needle"], 25_000, 25_001, 0, 10, 0)

    assert Enum.map(page1, &{&1["seq"], &1["part"]}) == [{25_000, 0}, {16_809, 1}, {16_809, 0}]

    assert {:ok, page2, {8_617, 0}} =
             Index.search_page("agt-win", "ses-win", ["needle"], 25_000, 16_809, 0, 10, 0)

    assert Enum.map(page2, &{&1["seq"], &1["part"]}) == [{16_808, 1}, {16_808, 0}]

    assert {:ok, page3, {425, 0}} =
             Index.search_page("agt-win", "ses-win", ["needle"], 25_000, 8_617, 0, 10, 0)

    assert Enum.map(page3, &{&1["seq"], &1["part"]}) == [{8_500, 0}]

    assert {:ok, page4, nil} =
             Index.search_page("agt-win", "ses-win", ["needle"], 25_000, 425, 0, 10, 0)

    assert Enum.map(page4, &{&1["seq"], &1["part"]}) == [{100, 0}]
  end

  test "summaries PREWHERE still filters stale overwritten tool_name under FINAL", %{
    database: database
  } do
    post!("SYSTEM STOP MERGES #{database}.agent_session_history")

    stale = %{doc(1, "telethon summary") | "kind" => "fact", "tool_name" => "compaction_summary"}
    fresh = %{doc(2, "telethon summary") | "kind" => "fact", "tool_name" => "compaction_summary"}
    assert :ok = Index.transfer("agt-sum", "ses-sum", [stale, fresh])

    replaced = %{
      doc(1, "telethon tool output")
      | "kind" => "tool_result",
        "tool_name" => "env.exec"
    }

    assert :ok = Index.transfer("agt-sum", "ses-sum", [replaced])

    assert {:ok, [%{"seq" => 2}]} =
             Index.summaries("agt-sum", "ses-sum", "compaction_summary", ["telethon"], 2, 10)
  end

  defp doc(seq, text),
    do: %{
      "seq" => seq,
      "part" => 0,
      "text" => text,
      "kind" => "tool_result",
      "tool_name" => "env.exec",
      "label" => ["agent_private"]
    }

  defp post!(body) do
    {:ok, %{status: 200}} = Req.post(@url, body: body, retry: false)
  end

  defp post_body!(body) do
    {:ok, %{status: 200, body: resp}} = Req.post(@url, body: body, retry: false)
    String.trim(to_string(resp))
  end
end
