defmodule SalixAnalytics.SlackMessageSearchIndexTest do
  use SystemsClock.Case, async: false

  alias SalixAnalytics.{SlackMessageSearchIndex, SlackSemanticIndex}

  @tuple_in_pattern ~r/(?<!sipHash128)\(connect_id,\s*workspace_id,\s*channel_id,\s*message_ts_us,\s*change_epoch,\s*message_identity,\s*payload_identity\)\s+IN/i
  @siphash_in_pattern ~r/sipHash128\(connect_id,\s*workspace_id,\s*channel_id,\s*message_ts_us,\s*change_epoch,\s*message_identity,\s*payload_identity\)\s+IN\s*\(\s*SELECT\s+sipHash128\(connect_id,\s*workspace_id,\s*channel_id,\s*message_ts_us,\s*change_epoch,\s*message_identity,\s*payload_identity\)/i

  describe "candidates_sql/2 branch pruning, single-pass pos, and sipHash128 join" do
    test "semantic mode avoids SELECT * and chunks/file_id, preserves two-stage FINAL, and uses sipHash128" do
      sql = SlackMessageSearchIndex.candidates_sql(:semantic)

      refute sql =~ ~r/SELECT\s+\*/i
      refute sql =~ ~r/\bchunks\b/
      refute sql =~ ~r/\bpages\b/
      refute sql =~ ~r/\bstarts\b/
      refute sql =~ ~r/\bends\b/
      refute sql =~ ~r/\bfile_id\b/
      assert sql =~ ~r/\bembeddings\b/
      assert sql =~ ~r/\bkinds\b/

      assert sql =~
               ~r/build_id IN \(SELECT build_id FROM \{\{database\}\}\.slack_message_search_components FINAL/

      assert sql =~ @siphash_in_pattern
      refute sql =~ @tuple_in_pattern
    end

    test "keyword mode with empty kind keeps UNION ALL, computes pos once in documents, and pre-filters attachments" do
      sql = SlackMessageSearchIndex.candidates_sql(:keyword)

      refute sql =~ ~r/SELECT\s+\*/i
      refute sql =~ ~r/\bembeddings\b/
      assert sql =~ ~r/\bUNION ALL\b/
      assert sql =~ ~r/\bchunks\b/
      assert sql =~ ~r/\bkinds\b/

      [branch1, branch2] = String.split(sql, "UNION ALL", parts: 2)

      assert length(Regex.scan(~r/positionCaseInsensitiveUTF8/, branch1)) == 1

      assert branch2 =~
               ~r/FROM \{\{database\}\}\.slack_message_search_components FINAL\s+PREWHERE[\s\S]*?AND file_id != ''\s+WHERE/

      assert branch2 =~
               ~r/arrayExists\(c -> positionCaseInsensitiveUTF8\(c, \{query:String\}\) > 0, chunks\)/

      assert branch2 =~ @siphash_in_pattern
      refute branch2 =~ @tuple_in_pattern
      refute branch2 =~ ~r/build_id IN \(SELECT build_id/
      refute branch2 =~ ~r/ARRAY JOIN[\s\S]*?WHERE[\s\S]*?file_id\s*!=/
    end

    test "keyword mode with kind message_text prunes attachment branch and UNION ALL" do
      sql = SlackMessageSearchIndex.candidates_sql(:keyword, "message_text")

      refute sql =~ ~r/slack_message_search_components/
      refute sql =~ ~r/\bUNION ALL\b/
      assert sql =~ ~r/FROM \{\{database\}\}\.slack_message_search_documents FINAL/
      assert length(Regex.scan(~r/positionCaseInsensitiveUTF8/, sql)) == 1
    end

    test "keyword mode with attachment kind prunes document branch and UNION ALL" do
      sql = SlackMessageSearchIndex.candidates_sql(:keyword, "document_text")

      refute sql =~ ~r/'lexical' AS component/
      refute sql =~ ~r/\bUNION ALL\b/

      assert sql =~
               ~r/FROM \{\{database\}\}\.slack_message_search_components FINAL\s+PREWHERE[\s\S]*?AND file_id != ''\s+WHERE/

      assert sql =~
               ~r/arrayExists\(c -> positionCaseInsensitiveUTF8\(c, \{query:String\}\) > 0, chunks\)/

      assert sql =~ @siphash_in_pattern
      refute sql =~ @tuple_in_pattern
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
  end
end
