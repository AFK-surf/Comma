defmodule SalixStore.CxoConversationSearchTest do
  @moduledoc """
  The CXO global read queries of the Task-search projection
  (`ConversationSearch.search_cxo_targets/3`, `cxo_window/4`): one query for
  every target of the tenant, only Groups with a target row, and nothing from
  before a target's `visible_from`.
  """
  use SystemsClock.Case, async: false
  use SalixStore.QueueCase, queues: [:conversation_search_jobs]

  alias SalixStore.{ConversationSearch, CxoReadTargets, Repo, SearchDocumentEnvelope}

  @generation "test-search-generation"
  @marker "conversation_search_projection_v1"
  @visible_from ~U[2026-12-01 00:00:00.000000Z]
  @visible_ms DateTime.to_unix(@visible_from, :millisecond)
  @before_ms @visible_ms - 60_000
  @after_ms @visible_ms + 60_000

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
      DELETE FROM cxo_read_targets;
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

    tenant_id = tenant(1)
    %{tenant_id: tenant_id}
  end

  test "one query searches every target of the tenant, past the 64-Group bound", %{
    tenant_id: tenant_id
  } do
    groups = for n <- 1..80, do: group(tenant_id, n)
    target = Enum.at(groups, 74)

    project(target, "task-75", "Quarterly plan", @after_ms, [
      message("m-1", 1, @after_ms, "budget needle approved")
    ])

    # The same words in a Group of the tenant without a target row, and in a
    # target-shaped Group of another tenant.
    project(group(tenant_id, 99), "task-hidden", "Hidden", @after_ms, [
      message("h-1", 1, @after_ms, "budget needle hidden")
    ])

    other_tenant = tenant(2)

    project(group(other_tenant, 1), "task-other", "Other", @after_ms, [
      message("o-1", 1, @after_ms, "budget needle other tenant")
    ])

    replace_targets!(tenant_id, [hd(groups)])
    replace_targets!(other_tenant, [group(other_tenant, 1)])

    {one_target, one_count} = counting_queries(fn -> search(tenant_id, "budget needle") end)
    assert one_target == []

    replace_targets!(tenant_id, groups)
    {all_targets, all_count} = counting_queries(fn -> search(tenant_id, "budget needle") end)

    assert [%{"group_id" => ^target, "conversation_id" => "task-75"} = hit] = all_targets
    assert hit["matched_field"] == "content"
    assert hit["message_id"] == "m-1"
    # 1 target or 80: the same number of SQL statements.
    assert one_count > 0
    assert all_count == one_count

    # `group_ids` narrows to targets; a Group without a row stays empty.
    assert {:ok, [%{"conversation_id" => "task-75"}]} =
             ConversationSearch.search_cxo_targets(tenant_id, "budget needle",
               group_ids: [target]
             )

    assert {:ok, []} =
             ConversationSearch.search_cxo_targets(tenant_id, "budget needle",
               group_ids: [group(tenant_id, 99)]
             )
  end

  test "nothing from before visible_from is found", %{tenant_id: tenant_id} do
    swarm = group(tenant_id, 1)
    replace_targets!(tenant_id, [swarm])

    # An old Task: its old title and old Message are never found; its new
    # Message is, without the old title.
    project(swarm, "task-old", "Secret acquisition", @before_ms, [
      message("old-1", 1, @before_ms, "acquisition price before the switch"),
      message("old-2", 2, @after_ms, "acquisition follow-up after the switch")
    ])

    # A Task created after: its title is found.
    project(swarm, "task-new", "Acquisition review", @after_ms, [
      message("new-1", 1, @after_ms, "nothing to match")
    ])

    # A state written before the release has no creation time: no title hit.
    project(swarm, "task-legacy", "Acquisition legacy", nil, [])

    assert {:ok, hits} = ConversationSearch.search_cxo_targets(tenant_id, "acquisition")

    assert hits |> Enum.map(& &1["conversation_id"]) |> Enum.sort() == ["task-new", "task-old"]

    new_hit = Enum.find(hits, &(&1["conversation_id"] == "task-new"))
    old_hit = Enum.find(hits, &(&1["conversation_id"] == "task-old"))
    assert new_hit["matched_field"] == "title"
    assert new_hit["title"] == "Acquisition review"
    assert old_hit["matched_field"] == "content"
    assert old_hit["message_id"] == "old-2"
    assert old_hit["title"] == ""
    refute Jason.encode!(hits) =~ "price before the switch"
    refute Jason.encode!(hits) =~ "Secret"

    assert {:ok, []} = ConversationSearch.search_cxo_targets(tenant_id, "price before")
  end

  test "a visible_from inside a millisecond hides that whole millisecond", %{
    tenant_id: tenant_id
  } do
    swarm = group(tenant_id, 1)

    assert :ok =
             CxoReadTargets.replace(tenant_id, [
               %{
                 group_id: swarm,
                 target_kind: "standard_swarm",
                 visible_from: DateTime.add(@visible_from, 500, :microsecond)
               }
             ])

    # Created in the millisecond visible_from falls in: before it.
    project(swarm, "task-edge", "Ledger edge", @visible_ms, [
      message("edge-1", 1, @visible_ms, "ledger entry early"),
      message("edge-2", 2, @visible_ms + 1, "ledger entry late")
    ])

    project(swarm, "task-next", "Ledger next", @visible_ms + 1, [])

    hits = search(tenant_id, "ledger")
    edge = Enum.find(hits, &(&1["conversation_id"] == "task-edge"))
    next = Enum.find(hits, &(&1["conversation_id"] == "task-next"))
    assert length(hits) == 2
    assert %{"matched_field" => "content", "message_id" => "edge-2", "title" => ""} = edge
    assert %{"matched_field" => "title", "title" => "Ledger next"} = next
    assert search(tenant_id, "entry early") == []

    assert {:ok, %{entries: [entry], next: nil}} =
             ConversationSearch.cxo_window(tenant_id, @visible_ms - 10, @visible_ms + 10)

    assert %{"conversation_id" => "task-edge", "title" => "", "message_count" => 1} = entry
    assert entry["first_message_at_ms"] == @visible_ms + 1
  end

  test "the window lists visible Tasks by time, one bounded page at a time", %{
    tenant_id: tenant_id
  } do
    [a, b] = [group(tenant_id, 1), group(tenant_id, 2)]
    hidden = group(tenant_id, 3)
    replace_targets!(tenant_id, [a, b])

    project(a, "task-a1", "A one", @after_ms, [message("a1-1", 1, @after_ms, "x")])
    project(a, "task-a2", "A two", @after_ms, [message("a2-1", 1, @after_ms + 1, "x")])

    project(b, "task-b1", "Old B", @before_ms, [
      message("b1-1", 1, @before_ms, "x"),
      message("b1-2", 2, @after_ms + 2, "x")
    ])

    # Only before visible_from, or outside the window, or not a target.
    project(b, "task-b2", "B before", @before_ms, [message("b2-1", 1, @before_ms, "x")])
    project(b, "task-b3", "B late", @after_ms, [message("b3-1", 1, @after_ms + 600_000, "x")])
    project(hidden, "task-h", "Hidden", @after_ms, [message("h-1", 1, @after_ms, "x")])

    since = @before_ms - 1
    until = @after_ms + 300_000

    assert {:ok, %{entries: page1, next: next}} =
             ConversationSearch.cxo_window(tenant_id, since, until, limit: 2)

    assert Enum.map(page1, &{&1["group_id"], &1["conversation_id"]}) == [
             {a, "task-a1"},
             {a, "task-a2"}
           ]

    assert next == {a, "task-a2"}

    assert {:ok, %{entries: [b1], next: nil}} =
             ConversationSearch.cxo_window(tenant_id, since, until, limit: 2, after: next)

    # Only the visible Message counts, and the old Task's title is left out.
    assert b1["conversation_id"] == "task-b1"
    assert b1["message_count"] == 1
    assert b1["first_message_at_ms"] == @after_ms + 2
    assert b1["title"] == ""
    assert hd(page1)["title"] == "A one"
    assert hd(page1)["target_kind"] == "standard_swarm"

    assert {:error, :invalid} = ConversationSearch.cxo_window(tenant_id, until, since)

    assert {:error, :invalid} =
             ConversationSearch.cxo_window(tenant_id, since, until, limit: 101)
  end

  defp search(tenant_id, query) do
    assert {:ok, hits} = ConversationSearch.search_cxo_targets(tenant_id, query)
    hits
  end

  # The SQL statements `fun` runs in this process.
  defp counting_queries(fun) do
    counter = :counters.new(1, [])
    handler = {__MODULE__, SystemsRuntime.Proc.make_ref()}
    pid = SystemsRuntime.Proc.self()

    :ok =
      :telemetry.attach(
        handler,
        [:salix_store, :repo, :query],
        &__MODULE__.count_query/4,
        {pid, counter}
      )

    try do
      result = fun.()
      {result, :counters.get(counter, 1)}
    after
      :telemetry.detach(handler)
    end
  end

  @doc false
  def count_query(_event, _measurements, _metadata, {pid, counter}) do
    if SystemsRuntime.Proc.self() == pid, do: :counters.add(counter, 1, 1)
  end

  defp replace_targets!(tenant_id, group_ids) do
    assert :ok =
             CxoReadTargets.replace(
               tenant_id,
               Enum.map(group_ids, fn group_id ->
                 %{
                   group_id: group_id,
                   target_kind: "standard_swarm",
                   visible_from: @visible_from
                 }
               end)
             )
  end

  defp tenant(n), do: "ten1_" <> body(n)
  defp group("ten1_" <> tenant_body, n), do: "grp1_" <> tenant_body <> "_" <> body(1000 + n)
  defp body(n), do: "1" <> (n |> Integer.to_string() |> String.pad_leading(18, "0"))

  defp project(group_id, conversation_id, title, created_at, messages) do
    head = if messages == [], do: 0, else: hd(messages).seq
    tail = if messages == [], do: 0, else: List.last(messages).seq

    snapshot = %{
      group_id: group_id,
      conversation_id: conversation_id,
      title_envelope: SearchDocumentEnvelope.build(:title, title),
      source_version: max(tail, 1),
      task_created_at: created_at,
      message_head_seq: head,
      message_tail_seq: tail
    }

    assert :ok = ConversationSearch.enqueue_rebuild(group_id, conversation_id)
    assert {:ok, claim} = ConversationSearch.claim_one("test-projector", 30_000)
    assert :ok = ConversationSearch.replace_task(claim, snapshot, messages)
    assert :ok = ConversationSearch.complete(claim)
  end

  defp message(id, seq, created_at, content) do
    assert {:ok, %{message: message}} =
             SearchDocumentEnvelope.message_slot(%{
               id: id,
               seq: seq,
               created_at: created_at,
               content: content
             })

    message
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
end
