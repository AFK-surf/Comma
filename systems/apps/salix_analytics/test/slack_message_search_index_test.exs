defmodule SalixAnalytics.SlackMessageSearchIndexTest do
  use SystemsClock.Case, async: false

  alias SalixAnalytics.{SlackMessageSearchIndex, SlackSemanticIndex}

  @tuple_in_pattern ~r/(?<!sipHash128)\(connect_id,\s*workspace_id,\s*channel_id,\s*message_ts_us,\s*change_epoch,\s*message_identity,\s*payload_identity\)\s+IN/i
  @siphash_in_pattern ~r/sipHash128\(connect_id,\s*workspace_id,\s*channel_id,\s*message_ts_us,\s*change_epoch,\s*message_identity,\s*payload_identity\)\s+IN\s*\(\s*SELECT\s+sipHash128\(connect_id,\s*workspace_id,\s*channel_id,\s*message_ts_us,\s*change_epoch,\s*message_identity,\s*payload_identity\)/i

  describe "candidates_sql/2 branch pruning, single-pass pos, and sipHash128 join" do
    test "semantic mode avoids SELECT * and chunks/file_id, omits kinds when unfiltered, preserves two-step top-N late materialization, and uses sipHash128" do
      sql = SlackMessageSearchIndex.candidates_sql(:semantic)

      refute sql =~ ~r/SELECT\s+\*/i
      refute sql =~ ~r/\bchunks\b/
      refute sql =~ ~r/\bpages\b/
      refute sql =~ ~r/\bstarts\b/
      refute sql =~ ~r/\bends\b/
      refute sql =~ ~r/\bfile_id\b/
      assert sql =~ ~r/\bembeddings\b/
      refute sql =~ ~r/\bkinds\b/

      assert sql =~
               ~r/build_id IN \(\s*SELECT build_id\s+FROM \{\{database\}\}\.slack_message_search_components FINAL/

      assert sql =~ ~r/\(connect_id, workspace_id, channel_id, message_ts_us\) IN \(/
      assert sql =~ ~r/INNER JOIN \(/
      assert sql =~ @siphash_in_pattern
      refute sql =~ @tuple_in_pattern

      filtered_sql = SlackMessageSearchIndex.candidates_sql(:semantic, "ocr_text")
      assert filtered_sql =~ ~r/\bkinds\b/
      assert filtered_sql =~ ~r/has\(kinds, \{kind:String\}\)/
    end

    test "keyword mode with empty kind keeps UNION ALL, uses non-FINAL skip-index prefilter on both documents and attachments, and drops WITH matched" do
      sql = SlackMessageSearchIndex.candidates_sql(:keyword)

      refute sql =~ ~r/SELECT\s+\*/i
      refute sql =~ ~r/\bembeddings\b/
      assert sql =~ ~r/\bUNION ALL\b/
      assert sql =~ ~r/\bchunks\b/
      assert sql =~ ~r/\bkinds\b/

      [branch1, branch2] = String.split(sql, "UNION ALL", parts: 2)

      assert branch1 =~ ~r/lowerUTF8\(search_text\) LIKE \{query_like_lower:String\}/
      assert branch1 =~ ~r/FROM \{\{database\}\}\.slack_message_search_documents FINAL/
      assert branch1 =~ ~r/FROM \{\{database\}\}\.slack_message_search_documents\s+PREWHERE/

      refute branch2 =~ ~r/WITH matched AS \(/

      assert branch2 =~
               ~r/FROM \{\{database\}\}\.slack_message_search_components FINAL\s+PREWHERE[\s\S]*?AND file_id != ''\s+WHERE/

      assert branch2 =~
               ~r/FROM \{\{database\}\}\.slack_message_search_components\s+PREWHERE[\s\S]*?AND file_id != ''\s+WHERE/

      assert branch2 =~
               ~r/lowerUTF8\(arrayStringConcat\(chunks, ' '\)\) LIKE \{query_like_lower:String\}/

      assert branch2 =~ ~r/actor_id=\{sender:String\}/

      assert branch2 =~
               ~r/arrayExists\(c -> positionCaseInsensitiveUTF8\(c, \{query:String\}\) > 0, chunks\)/

      refute branch2 =~ @siphash_in_pattern
      refute branch2 =~ @tuple_in_pattern
      refute branch2 =~ ~r/build_id IN \(SELECT build_id/
      refute branch2 =~ ~r/ARRAY JOIN[\s\S]*?WHERE[\s\S]*?file_id\s*!=/
    end

    test "keyword mode with kind message_text prunes attachment branch and UNION ALL" do
      sql = SlackMessageSearchIndex.candidates_sql(:keyword, "message_text")

      refute sql =~ ~r/slack_message_search_components/
      refute sql =~ ~r/\bUNION ALL\b/
      assert sql =~ ~r/FROM \{\{database\}\}\.slack_message_search_documents FINAL/
      assert sql =~ ~r/lowerUTF8\(search_text\) LIKE \{query_like_lower:String\}/
    end

    test "keyword mode with attachment kind prunes document branch and UNION ALL while prefiltering attachments" do
      sql = SlackMessageSearchIndex.candidates_sql(:keyword, "document_text")

      refute sql =~ ~r/'lexical' AS component/
      refute sql =~ ~r/\bUNION ALL\b/
      refute sql =~ ~r/WITH matched AS \(/

      assert sql =~
               ~r/FROM \{\{database\}\}\.slack_message_search_components FINAL\s+PREWHERE[\s\S]*?AND file_id != ''\s+WHERE/

      assert sql =~
               ~r/lowerUTF8\(arrayStringConcat\(chunks, ' '\)\) LIKE \{query_like_lower:String\}/

      assert sql =~ ~r/actor_id=\{sender:String\}/

      assert sql =~
               ~r/arrayExists\(c -> positionCaseInsensitiveUTF8\(c, \{query:String\}\) > 0, chunks\)/

      refute sql =~ @siphash_in_pattern
      refute sql =~ @tuple_in_pattern
    end

    test "query_like_pattern downcases, escapes LIKE wildcards including Unicode, wildcards ICU folding edge chars, and bounds long probes" do
      assert SlackMessageSearchIndex.query_like_pattern("Deploy") == "%deploy%"
      assert SlackMessageSearchIndex.query_like_pattern("100%_a\\b") == "%100\\%\\_a\\\\b%"
      assert SlackMessageSearchIndex.query_like_pattern("100%") == "%100\\%%"
      assert SlackMessageSearchIndex.query_like_pattern("部署 Rollback") == "%部署 rollback%"
      assert SlackMessageSearchIndex.query_like_pattern("Über") == "%über%"
      assert SlackMessageSearchIndex.query_like_pattern("阿木") == "%阿木%"
      assert SlackMessageSearchIndex.query_like_pattern("ΣΣ") == "%"
      assert SlackMessageSearchIndex.query_like_pattern("fooΣΣbar") == "%foo%bar%"
      assert SlackMessageSearchIndex.query_like_pattern("İ") == "%"
      assert SlackMessageSearchIndex.query_like_pattern("AΣ\u0301") == "%a%"

      long = String.duplicate("跨边界检索", 90)
      pattern = SlackMessageSearchIndex.query_like_pattern(long)
      assert String.starts_with?(pattern, "%跨边界检索")
      assert String.ends_with?(pattern, "%")
      assert String.length(pattern) == 34
    end
  end

  describe "SlackSemanticIndex.query/4 ClickHouse timeout budget" do
    test "classifies Code: 159 after 2500ms as :read_over_budget and still bounds queries at 3500ms" do
      SystemsClock.manual(drive: true)

      previous_ch = SystemsRuntime.get_env(:salix_analytics, :clickhouse)
      previous_ss = SystemsRuntime.get_env(:salix_analytics, :slack_semantic_search)

      on_exit(fn ->
        SystemsClock.reset()

        if is_nil(previous_ch),
          do: SystemsRuntime.delete_env(:salix_analytics, :clickhouse),
          else: SystemsRuntime.put_env(:salix_analytics, :clickhouse, previous_ch)

        if is_nil(previous_ss),
          do: SystemsRuntime.delete_env(:salix_analytics, :slack_semantic_search),
          else: SystemsRuntime.put_env(:salix_analytics, :slack_semantic_search, previous_ss)
      end)

      SystemsRuntime.put_env(:salix_analytics, :clickhouse,
        base_url: "http://127.0.0.1:1",
        database: "fixture"
      )

      timeout_plug = fn delay_ms ->
        fn conn ->
          SystemsClock.sleep(delay_ms)

          Plug.Conn.send_resp(
            conn,
            500,
            "Code: 159. DB::Exception: Timeout exceeded: elapsed 2.01 seconds, maximum: 2."
          )
        end
      end

      SystemsRuntime.put_env(:salix_analytics, :slack_semantic_search,
        environment: "test",
        req_options: [plug: timeout_plug.(2600)]
      )

      assert {:error, :read_over_budget} =
               SlackSemanticIndex.query("SELECT 1", [], 10)

      SystemsRuntime.put_env(:salix_analytics, :slack_semantic_search,
        environment: "test",
        req_options: [plug: timeout_plug.(3600)]
      )

      assert {:error, :semantic_unavailable} =
               SlackSemanticIndex.query("SELECT 1", [], 10)
    end

    test "foreground candidates/6 sends SQL and mode-scoped param_* via multipart/form-data and keeps settings in URL" do
      SystemsClock.manual(drive: true)

      previous_ch = SystemsRuntime.get_env(:salix_analytics, :clickhouse)
      previous_ss = SystemsRuntime.get_env(:salix_analytics, :slack_semantic_search)
      parent = self()

      on_exit(fn ->
        SystemsClock.reset()

        if is_nil(previous_ch),
          do: SystemsRuntime.delete_env(:salix_analytics, :clickhouse),
          else: SystemsRuntime.put_env(:salix_analytics, :clickhouse, previous_ch)

        if is_nil(previous_ss),
          do: SystemsRuntime.delete_env(:salix_analytics, :slack_semantic_search),
          else: SystemsRuntime.put_env(:salix_analytics, :slack_semantic_search, previous_ss)
      end)

      SystemsRuntime.put_env(:salix_analytics, :clickhouse,
        base_url: "http://127.0.0.1:1",
        database: "fixture"
      )

      SystemsRuntime.put_env(:salix_analytics, :slack_semantic_search,
        environment: "test",
        req_options: [
          plug: fn conn ->
            conn = Plug.Conn.fetch_query_params(conn)
            {:ok, body, conn} = Plug.Conn.read_body(conn)
            content_type = Plug.Conn.get_req_header(conn, "content-type") |> List.first()
            send(parent, {:req, conn.query_params, content_type, body})
            SystemsClock.sleep(3_000)
            Plug.Conn.send_resp(conn, 200, "")
          end
        ]
      )

      scope = %{tenant_id: "t1", group_id: "g1"}
      connects = [%{"connect_id" => "c1", "workspace_id" => "T1"}]

      keyword_filters = %{
        mode: :keyword,
        kind: "",
        oldest: 0,
        latest: 1_800_000_000_000_000,
        workspace: "",
        channel: "",
        sender: ""
      }

      assert {:ok, []} =
               SlackMessageSearchIndex.candidates(
                 scope,
                 connects,
                 "deploy",
                 nil,
                 keyword_filters,
                 20
               )

      assert_received {:req, kw_params, kw_ct, kw_body}
      assert kw_params["max_rows_to_read"] == "8388608"
      assert kw_params["max_bytes_to_read"] == Integer.to_string(2 * 1024 * 1024 * 1024)
      assert kw_params["max_execution_time"] == "4"
      assert kw_params["max_threads"] == "4"
      assert kw_params["max_memory_usage"] == Integer.to_string(256 * 1024 * 1024)
      assert kw_params["max_block_size"] == "4096"
      refute Map.has_key?(kw_params, "param_query_like_lower")
      refute Map.has_key?(kw_params, "param_query")
      assert kw_ct =~ "multipart/form-data; boundary="
      assert kw_body =~ ~s(name="query")
      assert kw_body =~ ~s(name="param_query_like_lower"\r\n\r\n%deploy%\r\n)
      assert kw_body =~ ~s(name="param_query"\r\n\r\ndeploy\r\n)
      refute kw_body =~ ~s(name="param_vector")

      semantic_filters = %{keyword_filters | mode: :semantic}
      vector = [1.0 | List.duplicate(0.0, 255)]

      assert {:ok, []} =
               SlackMessageSearchIndex.candidates(
                 scope,
                 connects,
                 "deploy",
                 vector,
                 semantic_filters,
                 20
               )

      assert_received {:req, sem_params, sem_ct, sem_body}
      refute Map.has_key?(sem_params, "param_vector")
      assert sem_ct =~ "multipart/form-data; boundary="
      assert sem_body =~ ~s(name="param_vector")
      refute sem_body =~ ~s(name="param_query_like_lower")
      refute sem_body =~ ~s(name="param_query")
    end

    test "hybrid candidates runs 2.5s + 2.5s branches serially within 6.5s shared budget and fuses hits" do
      SystemsClock.manual(drive: true)

      previous_ch = SystemsRuntime.get_env(:salix_analytics, :clickhouse)
      previous_ss = SystemsRuntime.get_env(:salix_analytics, :slack_semantic_search)

      on_exit(fn ->
        SystemsClock.reset()

        if is_nil(previous_ch),
          do: SystemsRuntime.delete_env(:salix_analytics, :clickhouse),
          else: SystemsRuntime.put_env(:salix_analytics, :clickhouse, previous_ch)

        if is_nil(previous_ss),
          do: SystemsRuntime.delete_env(:salix_analytics, :slack_semantic_search),
          else: SystemsRuntime.put_env(:salix_analytics, :slack_semantic_search, previous_ss)
      end)

      SystemsRuntime.put_env(:salix_analytics, :clickhouse,
        base_url: "http://127.0.0.1:1",
        database: "fixture"
      )

      row = fn ts_us, component ->
        Jason.encode!(%{
          "tenant_id" => "t1",
          "group_id" => "g1",
          "workspace_id" => "T1",
          "channel_id" => "C1",
          "message_ts_us" => ts_us,
          "connect_id" => "c1",
          "connect_generation" => "gen1",
          "component" => component,
          "build_id" => "00000000-0000-0000-0000-000000000001",
          "message_identity" => "m1",
          "payload_identity" => "p1",
          "unit" => 1,
          "match_offset" => 1,
          "match_length" => 6,
          "distance" => 0.1
        })
      end

      SystemsRuntime.put_env(:salix_analytics, :slack_semantic_search,
        environment: "test",
        url: "http://127.0.0.1:1/embed",
        client_id: "test",
        client_secret: "test",
        req_options: [
          plug: fn conn ->
            {:ok, body, conn} = Plug.Conn.read_body(conn)

            if conn.request_path == "/embed" do
              conn
              |> Plug.Conn.put_resp_content_type("application/json")
              |> Plug.Conn.send_resp(
                200,
                Jason.encode!(%{"embedding" => [1.0 | List.duplicate(0.0, 255)]})
              )
            else
              SystemsClock.sleep(2_500)

              resp =
                if String.contains?(body, "cosineDistance"),
                  do: row.(1_700_000_000_000_001, "text:0"),
                  else: row.(1_700_000_000_000_002, "lexical")

              Plug.Conn.send_resp(conn, 200, resp <> "\n")
            end
          end
        ]
      )

      scope = %{tenant_id: "t1", group_id: "g1"}
      connects = [%{"connect_id" => "c1", "workspace_id" => "T1"}]

      request = %{
        "query" => "deploy",
        "mode" => "hybrid",
        "kind" => "",
        "oldest" => 0,
        "latest" => 1_800_000_000_000_000,
        "workspace" => "",
        "channel" => "",
        "sender" => ""
      }

      started = SystemsClock.monotonic_time(:millisecond)

      assert {:ok, hits} =
               SalixAnalytics.SlackMessageSearch.candidates(scope, connects, request)

      elapsed = SystemsClock.monotonic_time(:millisecond) - started
      assert length(hits) == 2
      assert elapsed >= 5_000 and elapsed <= 6_500
    end

    test "hybrid candidates aborts before keyword branch when remaining budget drops below 500ms" do
      SystemsClock.manual(drive: true)

      previous_ch = SystemsRuntime.get_env(:salix_analytics, :clickhouse)
      previous_ss = SystemsRuntime.get_env(:salix_analytics, :slack_semantic_search)
      parent = self()

      on_exit(fn ->
        SystemsClock.reset()

        if is_nil(previous_ch),
          do: SystemsRuntime.delete_env(:salix_analytics, :clickhouse),
          else: SystemsRuntime.put_env(:salix_analytics, :clickhouse, previous_ch)

        if is_nil(previous_ss),
          do: SystemsRuntime.delete_env(:salix_analytics, :slack_semantic_search),
          else: SystemsRuntime.put_env(:salix_analytics, :slack_semantic_search, previous_ss)
      end)

      SystemsRuntime.put_env(:salix_analytics, :clickhouse,
        base_url: "http://127.0.0.1:1",
        database: "fixture"
      )

      SystemsRuntime.put_env(:salix_analytics, :slack_semantic_search,
        environment: "test",
        url: "http://127.0.0.1:1/embed",
        client_id: "test",
        client_secret: "test",
        req_options: [
          plug: fn conn ->
            {:ok, body, conn} = Plug.Conn.read_body(conn)

            cond do
              conn.request_path == "/embed" ->
                SystemsClock.sleep(2_400)

                conn
                |> Plug.Conn.put_resp_content_type("application/json")
                |> Plug.Conn.send_resp(
                  200,
                  Jason.encode!(%{"embedding" => [1.0 | List.duplicate(0.0, 255)]})
                )

              String.contains?(body, "cosineDistance") ->
                send(parent, :semantic_called)
                SystemsClock.sleep(3_700)
                Plug.Conn.send_resp(conn, 200, "")

              true ->
                send(parent, :keyword_called)
                Plug.Conn.send_resp(conn, 200, "")
            end
          end
        ]
      )

      scope = %{tenant_id: "t1", group_id: "g1"}
      connects = [%{"connect_id" => "c1", "workspace_id" => "T1"}]

      request = %{
        "query" => "deploy",
        "mode" => "hybrid",
        "kind" => "",
        "oldest" => 0,
        "latest" => 1_800_000_000_000_000,
        "workspace" => "",
        "channel" => "",
        "sender" => ""
      }

      started = SystemsClock.monotonic_time(:millisecond)

      assert {:error, :semantic_unavailable} =
               SalixAnalytics.SlackMessageSearch.candidates(scope, connects, request)

      elapsed = SystemsClock.monotonic_time(:millisecond) - started
      assert elapsed >= 6_100 and elapsed < 10_000
      assert_received :semantic_called
      refute_received :keyword_called
    end

    test "three concurrent hybrid requests use at most one ClickHouse connection each without pool exhaustion" do
      SystemsClock.manual(drive: true)

      previous_ch = SystemsRuntime.get_env(:salix_analytics, :clickhouse)
      previous_ss = SystemsRuntime.get_env(:salix_analytics, :slack_semantic_search)
      in_flight = :counters.new(2, [:atomics])

      on_exit(fn ->
        SystemsClock.reset()

        if is_nil(previous_ch),
          do: SystemsRuntime.delete_env(:salix_analytics, :clickhouse),
          else: SystemsRuntime.put_env(:salix_analytics, :clickhouse, previous_ch)

        if is_nil(previous_ss),
          do: SystemsRuntime.delete_env(:salix_analytics, :slack_semantic_search),
          else: SystemsRuntime.put_env(:salix_analytics, :slack_semantic_search, previous_ss)
      end)

      SystemsRuntime.put_env(:salix_analytics, :clickhouse,
        base_url: "http://127.0.0.1:1",
        database: "fixture"
      )

      SystemsRuntime.put_env(:salix_analytics, :slack_semantic_search,
        environment: "test",
        url: "http://127.0.0.1:1/embed",
        client_id: "test",
        client_secret: "test",
        req_options: [
          plug: fn conn ->
            if conn.request_path == "/embed" do
              conn
              |> Plug.Conn.put_resp_content_type("application/json")
              |> Plug.Conn.send_resp(
                200,
                Jason.encode!(%{"embedding" => [1.0 | List.duplicate(0.0, 255)]})
              )
            else
              :counters.add(in_flight, 1, 1)
              current = :counters.get(in_flight, 1)
              if current > :counters.get(in_flight, 2), do: :counters.put(in_flight, 2, current)
              SystemsClock.sleep(500)
              :counters.sub(in_flight, 1, 1)
              Plug.Conn.send_resp(conn, 200, "")
            end
          end
        ]
      )

      scope = %{tenant_id: "t1", group_id: "g1"}
      connects = [%{"connect_id" => "c1", "workspace_id" => "T1"}]

      request = %{
        "query" => "deploy",
        "mode" => "hybrid",
        "kind" => "",
        "oldest" => 0,
        "latest" => 1_800_000_000_000_000,
        "workspace" => "",
        "channel" => "",
        "sender" => ""
      }

      tasks =
        for _ <- 1..3 do
          SystemsRuntime.Task.async(fn ->
            SalixAnalytics.SlackMessageSearch.candidates(scope, connects, request)
          end)
        end

      results = Enum.map(tasks, &SystemsRuntime.Task.await(&1, :infinity))
      assert Enum.all?(results, &(&1 == {:ok, []}))
      assert :counters.get(in_flight, 2) <= 3
    end
  end
end
