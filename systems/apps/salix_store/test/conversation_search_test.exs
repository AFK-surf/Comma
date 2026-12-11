defmodule SalixStore.ConversationSearchTest do
  require SystemsRuntime.Proc

  use SystemsClock.Case, async: false
  use SalixStore.QueueCase, queues: [:conversation_search_jobs]

  alias SalixStore.{ConversationSearch, Repo, SearchDocumentEnvelope}

  @generation "test-search-generation"
  @marker "conversation_search_projection_v1"

  setup do
    previous = SystemsRuntime.get_env(:salix_store, :conversation_search_writer_generation)
    SystemsRuntime.put_env(:salix_store, :conversation_search_writer_generation, @generation)

    Repo.query!("""
    DO $$
    BEGIN
      DELETE FROM conversation_search_backfill_runs;
      DELETE FROM conversation_search_documents;
      DELETE FROM conversation_search_gc_runs;
      DELETE FROM conversation_search_states;
    END $$;
    """)

    Repo.query!("DELETE FROM salix_cutover_markers WHERE name = $1", [@marker])
    seed_ready(@generation)

    on_exit(fn ->
      if is_nil(previous),
        do: SystemsRuntime.delete_env(:salix_store, :conversation_search_writer_generation),
        else:
          SystemsRuntime.put_env(:salix_store, :conversation_search_writer_generation, previous)
    end)

    :ok
  end

  test "mail lookup is scoped and changed association forces message rebuild" do
    snapshot = %{
      group_id: "group-mail",
      conversation_id: "task-mail",
      title_envelope: SearchDocumentEnvelope.build(:title, "Mail Task"),
      source_version: 1,
      message_head_seq: 1,
      message_tail_seq: 1,
      mail_account_id: "account-a",
      mail_thread_id: "thread-a"
    }

    assert :ok = ConversationSearch.enqueue_rebuild("group-mail", "task-mail")
    assert {:ok, claim} = ConversationSearch.claim_one("mail-projector", 30_000)

    assert :ok =
             ConversationSearch.replace_task(claim, snapshot, [message("mail-1", 1, "source")])

    assert :ok = ConversationSearch.complete(claim)

    assert {:ok, [%{conversation_id: "task-mail"}]} =
             ConversationSearch.mail_tasks("group-mail", "account-a", ["thread-a"])

    assert {:ok, []} = ConversationSearch.mail_tasks("other-group", "account-a", ["thread-a"])
    assert {:ok, []} = ConversationSearch.mail_tasks("group-mail", "other-account", ["thread-a"])

    assert {:ok, :ok} =
             Repo.transaction(fn ->
               ConversationSearch.enqueue_source!(
                 "group-mail",
                 "task-mail",
                 :message,
                 "mail-2",
                 2
               )
             end)

    assert {:ok, append} = ConversationSearch.claim_one("mail-projector", 30_000)
    changed = %{snapshot | source_version: 2, message_tail_seq: 2, mail_thread_id: "thread-b"}

    assert {:error, :requires_rebuild} =
             ConversationSearch.apply_message(append, changed, message("mail-2", 2, "reply"))

    assert :ok =
             ConversationSearch.replace_task(append, changed, [
               message("mail-1", 1, "source"),
               message("mail-2", 2, "reply")
             ])

    assert :ok = ConversationSearch.complete(append)
    assert {:ok, []} = ConversationSearch.mail_tasks("group-mail", "account-a", ["thread-a"])

    assert {:ok, [%{conversation_id: "task-mail"}]} =
             ConversationSearch.mail_tasks("group-mail", "account-a", ["thread-b"])
  end

  test "atomic replacement inserts title and differently sized message gram arrays" do
    project("group-a", "task-a", "Alpha 🚀 plan", [
      message("message-a", 1, "tiny alpha"),
      message("message-b", 2, "a much longer alpha message with many different bigrams")
    ])

    project("group-b", "task-b", "Alpha elsewhere", [])

    assert {:ok, [%{"conversation_id" => "task-a"} = title_hit]} =
             ConversationSearch.search("group-a", "alpha")

    assert title_hit["matched_field"] == "title"
    assert title_hit["snippet"] == title_hit["title"]
    assert title_hit["updated_at"] == 2
    assert_utf16_highlight(title_hit, "Alpha")

    refute Map.has_key?(title_hit, "message_id")
    assert %{"snippet" => content_snippet} = content_match = title_hit["content_match"]
    assert content_snippet == "a much longer alpha message with many different bigrams"
    assert_utf16_highlight(content_match, "alpha")
    # The Message the content match came from, by id and `seq`.
    assert %{"message_id" => "message-b", "message_seq" => 2} = content_match

    assert {:ok,
            [
              %{
                "conversation_id" => "task-a",
                "matched_field" => "content",
                "message_id" => "message-b",
                "message_seq" => 2
              }
            ]} = ConversationSearch.search("group-a", "longer alpha")

    assert {:ok, [%{"message_id" => "message-a", "message_seq" => 1}]} =
             ConversationSearch.search("group-a", "tiny alpha")
  end

  test "message matches list every matching Message of one Task, oldest first" do
    project("group-a", "task-a", "Release plan", [
      message("message-1", 1, "Detached HEAD on round4"),
      message("message-2", 2, "nothing here"),
      message("message-3", 3, "round5 is detached too")
    ])

    project("group-a", "task-b", "Other", [message("message-b", 1, "detached elsewhere")])
    project("group-b", "task-a", "Same id, other Group", [message("message-x", 1, "detached")])

    assert {:ok,
            [
              %{"message_id" => "message-1", "message_seq" => 1},
              %{"message_id" => "message-3", "message_seq" => 3}
            ]} = ConversationSearch.message_matches("group-a", "task-a", "detached")

    assert {:ok, []} = ConversationSearch.message_matches("group-a", "task-a", "plan")
    assert {:ok, []} = ConversationSearch.message_matches("group-a", "task-a", "d")
  end

  test "two-codepoint CJK and English plus punctuation use bigram acceleration and exact fold" do
    project("group-short", "task-short", "AI 深色 Budget 50%_done ---", [])

    for query <- ["AI", "深色", "50%", "---"] do
      assert {:ok, [%{"conversation_id" => "task-short"} = title_only_hit]} =
               ConversationSearch.search("group-short", query)

      refute Map.has_key?(title_only_hit, "content_match")
    end

    assert {:ok, []} = ConversationSearch.search("group-short", "50_")
    assert {:error, :invalid} = ConversationSearch.search("group-short", "A" <> <<0>>)
  end

  test "a one-character query matches Task titles and not Messages" do
    project("group-one", "task-title", "安俞真机场照", [])
    project("group-one", "task-message", "Other", [message("message-1", 1, "安排一下")])

    assert {:ok, [%{"conversation_id" => "task-title", "matched_field" => "title"}]} =
             ConversationSearch.search("group-one", "安")

    assert {:ok, [%{"conversation_id" => "task-title"}]} =
             ConversationSearch.search_groups(["group-one"], " 安 ")

    assert {:ok, []} = ConversationSearch.search("group-one", "排")
  end

  test "more title hits than the limit keep the most recently updated Tasks" do
    project("group-many", "task-1", "安排 1", [message("many-1", 1, "note")])
    for n <- 2..3, do: project("group-many", "task-#{n}", "安排 #{n}", [])

    assert {:ok, [%{"conversation_id" => "task-3"}]} =
             ConversationSearch.search("group-many", "安", limit: 1)

    assert {:ok, [%{"conversation_id" => "task-3"}]} =
             ConversationSearch.search("group-many", "安排", limit: 1)

    # An append updates the Task and leaves its title document as it is.
    append("group-many", "task-1", "安排 1", [message("many-2", 2, "later note")])

    assert {:ok, [%{"conversation_id" => "task-1"}]} =
             ConversationSearch.search("group-many", "安", limit: 1)

    assert {:ok, [%{"conversation_id" => "task-1"} | _]} =
             ConversationSearch.search_groups(["group-many"], "安排", limit: 1)
  end

  test "one job appends every Message after the projected tail and rewrites nothing else" do
    project("group-run", "task-run", "Run plan", [message("run-1", 1, "first note")])
    before = row_versions("group-run", "task-run")

    for seq <- 2..3 do
      assert {:ok, :ok} =
               Repo.transaction(fn ->
                 ConversationSearch.enqueue_source!(
                   "group-run",
                   "task-run",
                   :message,
                   "run-#{seq}",
                   seq
                 )
               end)
    end

    assert {:ok, %{operation: :message, source_id: "run-3", source_seq: 3} = claim} =
             ConversationSearch.claim_one("run-projector", 30_000)

    assert {:ok, 1} = ConversationSearch.projected_tail(claim)
    snapshot = snapshot("group-run", "task-run", "Run plan", 1, 3)
    appended = [message("run-2", 2, "second note"), message("run-3", 3, "third note")]

    # A range that does not start after the projected tail is not an append.
    assert {:error, :requires_rebuild} =
             ConversationSearch.apply_messages(claim, snapshot, 3, tl(appended))

    assert :ok = ConversationSearch.apply_messages(claim, snapshot, 2, appended)
    assert :ok = ConversationSearch.complete(claim)

    # The title and the first Message are the rows written before.
    assert Map.take(row_versions("group-run", "task-run"), ["title", "run-1"]) == before

    assert {:ok, [%{"message_seq" => 1}, %{"message_seq" => 2}, %{"message_seq" => 3}]} =
             ConversationSearch.message_matches("group-run", "task-run", "note")

    assert {:ok, [%{"message_id" => "run-3"}]} =
             ConversationSearch.search("group-run", "third note")
  end

  test "the after-rollout pass gives titles projected before it their unigrams" do
    marker = "conversation_search_title_unigrams_v1:" <> @generation
    Repo.query!("DELETE FROM salix_cutover_markers WHERE name = $1", [marker])
    on_exit(fn -> Repo.query!("DELETE FROM salix_cutover_markers WHERE name = $1", [marker]) end)

    project("group-old", "task-a", "安俞真机场照", [])
    project("group-old", "task-b", "Other", [message("message-1", 1, "安排一下")])

    # Titles an earlier release projected hold bigrams only.
    Repo.query!(
      "UPDATE conversation_search_documents SET short_grams = " <>
        "ARRAY(SELECT gram FROM unnest(short_grams) AS gram WHERE gram NOT LIKE 'u:%')"
    )

    assert {:ok, []} = ConversationSearch.search("group-old", "安")

    assert {:ok, %{processed: 1, done: false}} =
             ConversationSearch.title_unigrams_after_rollout_page(1)

    assert {:ok, %{processed: 1, done: false}} =
             ConversationSearch.title_unigrams_after_rollout_page(1)

    assert {:ok, %{processed: 0, done: true}} =
             ConversationSearch.title_unigrams_after_rollout_page(1)

    assert {:ok, [%{"conversation_id" => "task-a"}]} = ConversationSearch.search("group-old", "安")

    %{rows: [[title_grams]]} =
      Repo.query!(
        "SELECT short_grams FROM conversation_search_documents " <>
          "WHERE conversation_id = 'task-a' AND document_type = 'title'"
      )

    assert Enum.sort(title_grams) ==
             Enum.sort(SearchDocumentEnvelope.build(:title, "安俞真机场照").short_grams)

    assert {:ok, %{processed: 0, done: true}} =
             ConversationSearch.title_unigrams_after_rollout_page(1)
  end

  test "fresh begin atomically unseals an older generation and fences stale seal/read" do
    project("group-rollout", "task-rollout", "Visible in A", [])
    assert {:ok, [_hit]} = ConversationSearch.search("group-rollout", "Visible")

    SystemsRuntime.put_env(:salix_store, :conversation_search_writer_generation, "generation-b")
    assert :ok = ConversationSearch.begin_backfill("generation-b")

    SystemsRuntime.put_env(:salix_store, :conversation_search_writer_generation, @generation)
    assert {:error, :unavailable} = ConversationSearch.search("group-rollout", "Visible")
    assert {:error, :not_ready} = ConversationSearch.seal_backfill(@generation)
  end

  test "the release opens a fresh generation once and its bounded PG scan permits sealing" do
    SystemsRuntime.put_env(:salix_store, :conversation_search_writer_generation, "generation-c")

    assert {:ok, :opened} = ConversationSearch.open_after_rollout("comma-release:test")

    assert {:ok, %{writer_barrier_authority: "comma-release:test", sealed_at: nil}} =
             ConversationSearch.backfill_state("generation-c")

    assert {:ok, :indexing} = ConversationSearch.open_after_rollout("comma-release:later")
    refute ConversationSearch.ready?()

    assert {:ok, %{complete: true}} = ConversationSearch.scan_page("generation-c")

    assert :ok = ConversationSearch.seal_backfill("generation-c")
    assert {:ok, :ready} = ConversationSearch.open_after_rollout("comma-release:later")

    SystemsRuntime.delete_env(:salix_store, :conversation_search_writer_generation)
    assert {:ok, :not_configured} = ConversationSearch.open_after_rollout("comma-release:test")
  end

  test "queue coalesces per Task and fences stale or expired claimants" do
    assert {:ok, :ok} =
             Repo.transaction(fn ->
               ConversationSearch.enqueue_source!(
                 "group-job",
                 "task-job",
                 :message,
                 "message-1",
                 1
               )
             end)

    assert {:ok, :ok} =
             Repo.transaction(fn ->
               ConversationSearch.enqueue_source!(
                 "group-job",
                 "task-job",
                 :message,
                 "message-2",
                 2
               )
             end)

    # A later Message keeps the job a Message job for the newest Message.
    assert {:ok, first} = ConversationSearch.claim_one("worker-a", 30_000)
    assert %{operation: :message, source_id: "message-2", source_seq: 2} = first

    # An earlier Message is not an append: the job becomes a rebuild.
    assert {:ok, :ok} =
             Repo.transaction(fn ->
               ConversationSearch.enqueue_source!(
                 "group-job",
                 "task-job",
                 :message,
                 "message-1",
                 1
               )
             end)

    assert {:error, :claim_lost} = ConversationSearch.complete(first)
    assert {:ok, first} = ConversationSearch.claim_one("worker-a", 30_000)
    assert first.operation == :rebuild

    assert {:ok, :ok} =
             Repo.transaction(fn ->
               ConversationSearch.enqueue_source!("group-job", "task-job", :delete, "", nil)
             end)

    assert {:error, :claim_lost} = ConversationSearch.complete(first)

    assert {:ok, second} = ConversationSearch.claim_one("worker-b", 30_000)
    assert second.operation == :delete
    assert :ok = ConversationSearch.renew_job_claim(second, 30_000)
    assert :ok = ConversationSearch.apply_delete(second)
    assert :ok = ConversationSearch.complete(second)
  end

  defp project(group_id, conversation_id, title, messages) do
    head = if messages == [], do: 0, else: hd(messages).seq
    tail = if messages == [], do: 0, else: List.last(messages).seq

    assert :ok = ConversationSearch.enqueue_rebuild(group_id, conversation_id)
    assert {:ok, claim} = ConversationSearch.claim_one("test-projector", 30_000)

    assert :ok =
             ConversationSearch.replace_task(
               claim,
               snapshot(group_id, conversation_id, title, head, tail),
               messages
             )

    assert :ok = ConversationSearch.complete(claim)
  end

  # Appends `messages` to a projected Task that holds the Messages before them.
  defp append(group_id, conversation_id, title, messages) do
    last = List.last(messages)

    assert {:ok, :ok} =
             Repo.transaction(fn ->
               ConversationSearch.enqueue_source!(
                 group_id,
                 conversation_id,
                 :message,
                 last.id,
                 last.seq
               )
             end)

    assert {:ok, claim} = ConversationSearch.claim_one("test-projector", 30_000)
    snapshot = snapshot(group_id, conversation_id, title, 1, last.seq)
    assert :ok = ConversationSearch.apply_messages(claim, snapshot, hd(messages).seq, messages)
    assert :ok = ConversationSearch.complete(claim)
  end

  defp snapshot(group_id, conversation_id, title, head, tail) do
    %{
      group_id: group_id,
      conversation_id: conversation_id,
      title_envelope: SearchDocumentEnvelope.build(:title, title),
      source_version: max(tail, 1),
      message_head_seq: head,
      message_tail_seq: tail
    }
  end

  # The row version of each document of a Task: it changes when the row is written.
  defp row_versions(group_id, conversation_id) do
    %{rows: rows} =
      Repo.query!(
        """
        SELECT document_id, xmin::text FROM conversation_search_documents
        WHERE agent_group_id = $1 AND conversation_id = $2
        """,
        [group_id, conversation_id]
      )

    Map.new(rows, fn [id, version] -> {id, version} end)
  end

  defp seed_ready(generation) do
    Repo.query!(
      """
      INSERT INTO conversation_search_backfill_runs
        (writer_generation, writer_barrier_authority, writer_barrier_at,
         scan_completed_at, sealed_at, inserted_at, updated_at)
      VALUES ($1, 'test-fixture', now(), now(), now(), now(), now())
      """,
      [generation]
    )

    Repo.query!(
      """
      INSERT INTO salix_cutover_markers (name, completed_at, evidence)
      VALUES ($1, now(), jsonb_build_object('writer_generation', $2::text, 'mode', 'test-fixture'))
      """,
      [@marker, generation]
    )
  end

  defp message(id, seq, content) do
    assert {:ok, %{message: message}} =
             SearchDocumentEnvelope.message_slot(%{
               id: id,
               seq: seq,
               created_at: seq,
               content: content
             })

    message
  end

  defp assert_utf16_highlight(hit, expected) do
    assert [%{"start" => start, "end" => finish}] = hit["highlights"]
    assert utf16_slice(hit["snippet"], start, finish) == expected
  end

  defp utf16_slice(value, start, finish) do
    utf16 = :unicode.characters_to_binary(value, :utf8, {:utf16, :little})
    bytes = binary_part(utf16, start * 2, (finish - start) * 2)
    :unicode.characters_to_binary(bytes, {:utf16, :little}, :utf8)
  end
end
