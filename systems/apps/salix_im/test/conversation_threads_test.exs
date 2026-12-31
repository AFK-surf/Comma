defmodule SalixIM.ConversationThreadsTest do
  use SystemsClock.Case, async: false
  use SalixStore.QueueCase, queues: [:conversation_search_jobs]

  alias SalixIM.{
    ConversationPGStore,
    Conversations,
    ConversationServer,
    ConversationThreads,
    ConversationThreadsBackfillWorker
  }

  alias SalixStore.{Ids, Repo}

  defp setup_user_chat(extra \\ %{}) do
    tenant_id = Ids.new_tenant_id()
    group_id = Ids.new_group_id(tenant_id)
    conversation_id = Ids.new_conversation_id()
    scope = ConversationPGStore.new(group_id, conversation_id)

    record =
      Map.merge(
        %{
          "agent_group_id" => group_id,
          "conversation_id" => conversation_id,
          "kind" => "user_chat",
          "title" => "Router",
          "status" => "active",
          "created_at" => SystemsClock.system_time(:millisecond),
          "updated_at" => SystemsClock.system_time(:millisecond)
        },
        extra
      )

    {:ok, :inserted, conv, rev} = ConversationPGStore.create(scope, record)
    %{group_id: group_id, conversation_id: conversation_id, scope: scope, conv: conv, rev: rev}
  end

  defp append_msg!(ctx, attrs) do
    msg_id = Map.get(attrs, "message_id") || Ids.new_message_id()
    reply_to = Map.get(attrs, "reply_to_message_id")

    thread_root =
      cond do
        Map.has_key?(attrs, "thread_root_message_id") -> Map.get(attrs, "thread_root_message_id")
        is_binary(reply_to) -> reply_to
        true -> msg_id
      end

    {:ok, conv, rev} = ConversationPGStore.read(ctx.scope)
    tick = Process.get(:test_msg_tick, 0) + 1
    Process.put(:test_msg_tick, tick)

    message =
      %{
        "message_id" => msg_id,
        "actor_type" => "user",
        "user_id" => "usr_test",
        "user_name" => "Test User",
        "content" => [%{"type" => "text", "text" => "hello"}],
        "metadata" => %{},
        "created_at" => SystemsClock.system_time(:millisecond) + tick * 10,
        "thread_root_message_id" => thread_root
      }
      |> Map.merge(attrs)
      |> Map.put("message_id", msg_id)

    {:ok, :inserted, _updated, inserted, _next_rev} =
      ConversationPGStore.append(ctx.scope, {conv, rev}, message)

    inserted[:appended_message]
  end

  test "scope=main prevents starvation under a 100-reply thread, creates zero reply_count=0 rows, and paginates accurately" do
    ctx = setup_user_chat()

    roots =
      for i <- 1..10 do
        append_msg!(ctx, %{"content" => [%{"type" => "text", "text" => "root #{i}"}]})
      end

    # P1-6: standalone root messages create ZERO rows in salix_conversation_threads
    %{rows: [[zero_rows]]} =
      Repo.query!(
        "SELECT count(*) FROM salix_conversation_threads WHERE group_id = $1 AND conversation_id = $2",
        [ctx.group_id, ctx.conversation_id]
      )

    assert zero_rows == 0

    target_root = Enum.at(roots, 4)

    for j <- 1..100 do
      append_msg!(ctx, %{
        "actor_type" => if(rem(j, 2) == 0, do: "user", else: "agent"),
        "agent_id" => if(rem(j, 2) == 1, do: "agt_router", else: nil),
        "agent_name" => if(rem(j, 2) == 1, do: "Comma", else: nil),
        "reply_to_message_id" => target_root["message_id"],
        "thread_root_message_id" => target_root["message_id"],
        "content" => [%{"type" => "text", "text" => "reply #{j}"}]
      })
    end

    # Only 1 projection row exists (for the thread with replies)
    %{rows: [[one_row]]} =
      Repo.query!(
        "SELECT count(*) FROM salix_conversation_threads WHERE group_id = $1 AND conversation_id = $2",
        [ctx.group_id, ctx.conversation_id]
      )

    assert one_row == 1

    {:ok, page} =
      Conversations.list_group_conversation_message_page(
        ctx.group_id,
        ctx.conversation_id,
        scope: "main",
        limit: 10
      )

    assert length(page["messages"]) == 10
    assert Enum.map(page["messages"], & &1["message_id"]) == Enum.map(roots, & &1["message_id"])
    assert page["has_older"] == false
    assert page["has_newer"] == false

    {:ok, tail_page} =
      Conversations.list_group_conversation_message_page(
        ctx.group_id,
        ctx.conversation_id,
        scope: "main",
        limit: 4
      )

    assert length(tail_page["messages"]) == 4
    assert tail_page["has_older"] == true
    assert tail_page["has_newer"] == false
    first_tail_seq = hd(tail_page["messages"])["seq"]

    {:ok, older_page} =
      Conversations.list_group_conversation_message_page(
        ctx.group_id,
        ctx.conversation_id,
        scope: "main",
        before: first_tail_seq,
        limit: 4
      )

    assert length(older_page["messages"]) == 4
    assert older_page["has_older"] == true
    assert older_page["has_newer"] == true

    {:ok, summaries} =
      Conversations.get_group_conversation_thread_summaries(
        ctx.group_id,
        ctx.conversation_id,
        Enum.map(roots, & &1["message_id"])
      )

    assert Map.keys(summaries) == [target_root["message_id"]]
    summary = summaries[target_root["message_id"]]
    assert summary["reply_count"] == 100
    assert summary["last_reply_preview"] == "reply 100"
  end

  test "P0-1: inbound third-party agent_input (Telegram/WeChat/Signal) projects platform/role/preview while internal agent_input is excluded" do
    ctx = setup_user_chat()

    for {provider, text} <- [
          {"telegram", "Telegram root ask"},
          {"wechat", "WeChat root ask"},
          {"signal", "Signal root ask"}
        ] do
      root =
        append_msg!(ctx, %{
          "actor_type" => "system",
          "user_id" => nil,
          "user_name" => nil,
          "content" => [],
          "agent_input" => %{
            "trusted_origin" => %{
              "provider" => provider,
              "source_actor_type" => "provider_user",
              "source_text" => text,
              "sender_name" => "#{provider}-user"
            }
          }
        })

      # Follow-up from same provider + true internal system wake (must be ignored)
      append_msg!(ctx, %{
        "actor_type" => "system",
        "user_id" => nil,
        "user_name" => nil,
        "content" => [],
        "reply_to_message_id" => root["message_id"],
        "thread_root_message_id" => root["message_id"],
        "agent_input" => %{
          "trusted_origin" => %{
            "provider" => provider,
            "source_actor_type" => "provider_user",
            "source_text" => "#{provider} follow-up"
          }
        }
      })

      internal_wake =
        append_msg!(ctx, %{
          "actor_type" => "system",
          "user_id" => nil,
          "user_name" => nil,
          "content" => [%{"type" => "text", "text" => "internal system wake"}],
          "reply_to_message_id" => root["message_id"],
          "thread_root_message_id" => root["message_id"],
          "agent_input" => %{"kind" => "wake", "content" => "secret prompt"}
        })

      # P0-3: requesting thread messages with an internal agent_input ID returns :not_found
      assert {:error, :not_found} ==
               Conversations.get_group_conversation_thread_messages(
                 ctx.group_id,
                 ctx.conversation_id,
                 internal_wake["message_id"]
               )

      {:ok, list} =
        Conversations.list_group_conversation_threads(
          ctx.group_id,
          ctx.conversation_id,
          platform: provider
        )

      assert length(list["data"]) == 1
      item = hd(list["data"])
      assert item["root_message_id"] == root["message_id"]
      assert item["root_platform_source"] == provider
      assert item["root_actor_type"] == "user"
      assert item["root_preview"] == text
      assert item["reply_count"] == 1
      assert item["last_reply_preview"] == "#{provider} follow-up"
      assert item["last_reply_actor_type"] == "user"
    end
  end

  test "P0-3: thread_messages rejects reply message_id as root and invisible internal message_id" do
    ctx = setup_user_chat()
    root = append_msg!(ctx, %{"content" => [%{"type" => "text", "text" => "root"}]})

    reply =
      append_msg!(ctx, %{
        "actor_type" => "agent",
        "agent_id" => "agt_router",
        "reply_to_message_id" => root["message_id"],
        "thread_root_message_id" => root["message_id"],
        "content" => [%{"type" => "text", "text" => "reply"}]
      })

    assert {:error, {:bad_request, "root_message_id must be a thread root"}} ==
             Conversations.get_group_conversation_thread_messages(
               ctx.group_id,
               ctx.conversation_id,
               reply["message_id"]
             )
  end

  test "thread messages hydrate transparently across hot PG rows and S3 archived rows, and cold-root reply preserves real root_seq without S3 I/O in tx" do
    ctx = setup_user_chat()
    root = append_msg!(ctx, %{"content" => [%{"type" => "text", "text" => "archived root"}]})

    replies =
      for i <- 1..6 do
        append_msg!(ctx, %{
          "reply_to_message_id" => root["message_id"],
          "thread_root_message_id" => root["message_id"],
          "content" => [%{"type" => "text", "text" => "thread msg #{i}"}]
        })
      end

    # Archive the first 4 messages (root + 3 replies) to S3 and clear PG payload
    {:ok, pending} = ConversationPGStore.prepare_archive(ctx.scope, 4)
    {:ok, _archive} = ConversationPGStore.execute(pending)

    %{rows: [[archived_count]]} =
      Repo.query!(
        """
        SELECT count(*)
        FROM salix_conversation_messages
        WHERE group_id = $1 AND conversation_id = $2
          AND archive_first_seq IS NOT NULL AND payload IS NULL
        """,
        [ctx.group_id, ctx.conversation_id]
      )

    assert archived_count == 4

    {:ok, thread_page} =
      Conversations.get_group_conversation_thread_messages(
        ctx.group_id,
        ctx.conversation_id,
        root["message_id"],
        limit: 50
      )

    assert thread_page["root"]["message_id"] == root["message_id"]
    assert thread_page["thread_summary"]["reply_count"] == 6

    expected_ids = [root["message_id"] | Enum.map(replies, & &1["message_id"])]
    assert Enum.map(thread_page["messages"], & &1["message_id"]) == expected_ids

    # P1-6: Delete projection row while root is archived (`payload IS NULL`), then append
    # a new reply -> must seed using real PG `root_seq == 1` (never reply's seq!) with zero S3 I/O in tx.
    Repo.query!(
      "DELETE FROM salix_conversation_threads WHERE group_id = $1 AND conversation_id = $2",
      [ctx.group_id, ctx.conversation_id]
    )

    reply7 =
      append_msg!(ctx, %{
        "reply_to_message_id" => root["message_id"],
        "thread_root_message_id" => root["message_id"],
        "content" => [%{"type" => "text", "text" => "reply after cold root"}]
      })

    root_id = root["message_id"]

    {:ok, %{^root_id => seeded}} =
      Conversations.get_group_conversation_thread_summaries(
        ctx.group_id,
        ctx.conversation_id,
        [root_id]
      )

    assert seeded["root_seq"] == root["seq"]
    assert seeded["last_reply_seq"] == reply7["seq"]
  end

  test "P0-4: idempotent batched backfill handles hot + S3 archived legacy user_chat without clearing archive_first_seq or double-counting" do
    ctx = setup_user_chat(%{"threads_indexed" => false})
    root = append_msg!(ctx, %{"content" => [%{"type" => "text", "text" => "legacy root"}]})

    reply1 =
      append_msg!(ctx, %{
        "actor_type" => "agent",
        "agent_id" => "agt_router",
        "reply_to_message_id" => root["message_id"],
        "thread_root_message_id" => root["message_id"],
        "content" => [%{"type" => "text", "text" => "legacy reply 1"}]
      })

    reply2 =
      append_msg!(ctx, %{
        "actor_type" => "user",
        "reply_to_message_id" => root["message_id"],
        "thread_root_message_id" => root["message_id"],
        "content" => [%{"type" => "text", "text" => "legacy reply 2"}]
      })

    # Archive root + reply1 to S3 (`payload IS NULL`, `archive_first_seq IS NOT NULL`)
    {:ok, pending} = ConversationPGStore.prepare_archive(ctx.scope, 2)
    {:ok, _} = ConversationPGStore.execute(pending)

    # Simulate pre-migration state: NULL SQL column & no projection rows
    Repo.query!(
      "UPDATE salix_conversation_messages SET thread_root_message_id = NULL WHERE group_id = $1 AND conversation_id = $2",
      [ctx.group_id, ctx.conversation_id]
    )

    Repo.query!(
      "DELETE FROM salix_conversation_threads WHERE group_id = $1 AND conversation_id = $2",
      [ctx.group_id, ctx.conversation_id]
    )

    # Before backfill: threads_indexed == false so scope=main falls back safely (applied_scope: "all")
    {:ok, fallback_page} =
      Conversations.list_group_conversation_message_page(
        ctx.group_id,
        ctx.conversation_id,
        scope: "main",
        limit: 10
      )

    assert length(fallback_page["messages"]) == 3
    assert fallback_page["threads_indexed"] == false
    assert fallback_page["applied_scope"] == "all"

    # P1-1 & P1-4: Run O(N) cursor batched backfill strictly through ConversationServer -> Actor
    {:ok, b1} =
      ConversationServer.backfill_thread_projection(ctx.group_id, ctx.conversation_id, 0, 2)

    assert b1.updated == 2
    assert b1.done == false
    assert b1.after_seq == reply1["seq"]

    {:ok, b2} =
      ConversationServer.backfill_thread_projection(
        ctx.group_id,
        ctx.conversation_id,
        b1.after_seq,
        2
      )

    assert b2.updated == 1
    assert b2.done == false
    assert b2.after_seq == 0

    # Complete the second phase (fold -> publish -> cleanup -> question_state_indexed_seq)
    drain_backfill!(ctx.group_id, ctx.conversation_id, 2)

    # Re-running backfill is a 100% idempotent no-op (never double-counts reply_count!)
    {:ok, b3} =
      ConversationServer.backfill_thread_projection(ctx.group_id, ctx.conversation_id, 0, 2)

    assert b3.updated == 0
    assert b3.done == true

    # Archived rows STILL have archive_first_seq IS NOT NULL and payload IS NULL
    %{rows: [[still_cold]]} =
      Repo.query!(
        """
        SELECT count(*) FROM salix_conversation_messages
        WHERE group_id = $1 AND conversation_id = $2
          AND archive_first_seq IS NOT NULL AND payload IS NULL
          AND thread_root_message_id = $3
        """,
        [ctx.group_id, ctx.conversation_id, root["message_id"]]
      )

    assert still_cold == 2

    # Projection row is exact (reply_count == 2, never doubled)
    root_id = root["message_id"]

    {:ok, %{^root_id => summary}} =
      Conversations.get_group_conversation_thread_summaries(
        ctx.group_id,
        ctx.conversation_id,
        [root_id]
      )

    assert summary["reply_count"] == 2
    assert summary["last_reply_message_id"] == reply2["message_id"]
    assert summary["root_preview"] == "legacy root"

    # After backfill: threads_indexed == true so scope=main now folds replies cleanly!
    {:ok, main_page} =
      Conversations.list_group_conversation_message_page(
        ctx.group_id,
        ctx.conversation_id,
        scope: "main",
        limit: 10
      )

    assert Enum.map(main_page["messages"], & &1["message_id"]) == [root_id]
    assert main_page["threads_indexed"] == true
    assert main_page["applied_scope"] == "main"

    {:ok, thread_page} =
      Conversations.get_group_conversation_thread_messages(
        ctx.group_id,
        ctx.conversation_id,
        root_id
      )

    assert Enum.map(thread_page["messages"], & &1["message_id"]) == [
             root_id,
             reply1["message_id"],
             reply2["message_id"]
           ]
  end

  test "P1-2: ConversationThreadsBackfillWorker.sweep/1 discovers legacy user_chat and backfills to threads_indexed == true" do
    ctx = setup_user_chat(%{"threads_indexed" => false})
    root = append_msg!(ctx, %{"content" => [%{"type" => "text", "text" => "worker root"}]})

    reply =
      append_msg!(ctx, %{
        "actor_type" => "agent",
        "agent_id" => "agt_router",
        "reply_to_message_id" => root["message_id"],
        "thread_root_message_id" => root["message_id"],
        "content" => [%{"type" => "text", "text" => "worker reply"}]
      })

    Repo.query!(
      "UPDATE salix_conversation_messages SET thread_root_message_id = NULL WHERE group_id = $1 AND conversation_id = $2",
      [ctx.group_id, ctx.conversation_id]
    )

    Repo.query!(
      "DELETE FROM salix_conversation_threads WHERE group_id = $1 AND conversation_id = $2",
      [ctx.group_id, ctx.conversation_id]
    )

    results =
      Enum.reduce_while(1..5, {nil, []}, fn _, {st, acc} ->
        {:ok, next_st, batch_res} =
          if st,
            do: ConversationThreadsBackfillWorker.sweep(st),
            else: ConversationThreadsBackfillWorker.sweep()

        all = acc ++ batch_res

        if Enum.any?(all, fn {g, c, res} ->
             g == ctx.group_id and c == ctx.conversation_id and match?({:ok, %{done: true}}, res)
           end) do
          {:halt, all}
        else
          {:cont, {next_st, all}}
        end
      end)

    assert Enum.any?(results, fn {g, c, res} ->
             g == ctx.group_id and c == ctx.conversation_id and match?({:ok, %{done: true}}, res)
           end)

    {:ok, updated, _rev} = ConversationPGStore.read(ctx.scope)
    assert updated["threads_indexed"] == true

    root_id = root["message_id"]

    {:ok, %{^root_id => summary}} =
      Conversations.get_group_conversation_thread_summaries(
        ctx.group_id,
        ctx.conversation_id,
        [root_id]
      )

    assert summary["reply_count"] == 1
    assert summary["last_reply_message_id"] == reply["message_id"]
  end

  test "P1-3: rebuild_thread_rows_in_tx! merges concurrent hot replies committed after pre-hydration without losing updates" do
    ctx = setup_user_chat()
    root = append_msg!(ctx, %{"content" => [%{"type" => "text", "text" => "race root"}]})

    reply1 =
      append_msg!(ctx, %{
        "actor_type" => "agent",
        "agent_id" => "agt_router",
        "reply_to_message_id" => root["message_id"],
        "thread_root_message_id" => root["message_id"],
        "content" => [%{"type" => "text", "text" => "reply 1"}]
      })

    # Snapshot pre-hydrated messages BEFORE reply2 arrives
    prehydrated = %{root["message_id"] => [root, reply1]}

    # Concurrent live reply2 commits after pre-hydration
    reply2 =
      append_msg!(ctx, %{
        "actor_type" => "user",
        "reply_to_message_id" => root["message_id"],
        "thread_root_message_id" => root["message_id"],
        "content" => [%{"type" => "text", "text" => "concurrent live reply 2"}]
      })

    # Now rebuild using the stale pre-hydrated snapshot -> must merge reply2 from PG!
    {:ok, :ok} =
      Repo.transaction(fn ->
        ConversationThreads.rebuild_thread_rows_in_tx!(ctx.scope, prehydrated)
      end)

    root_id = root["message_id"]

    {:ok, %{^root_id => summary}} =
      Conversations.get_group_conversation_thread_summaries(
        ctx.group_id,
        ctx.conversation_id,
        [root_id]
      )

    assert summary["reply_count"] == 2
    assert summary["last_reply_seq"] == reply2["seq"]
    assert summary["last_reply_message_id"] == reply2["message_id"]
    assert summary["last_reply_preview"] == "concurrent live reply 2"
  end

  test "excludes hidden/private/agent_input, caps participants at 8, truncates preview at 200, and clears pending card on user reply" do
    ctx = setup_user_chat()
    long_text = String.duplicate("a", 250)

    root =
      append_msg!(ctx, %{
        "user_id" => "usr_0",
        "user_name" => "User 0",
        "content" => [%{"type" => "text", "text" => long_text}]
      })

    append_msg!(ctx, %{
      "visibility" => "hidden",
      "reply_to_message_id" => root["message_id"],
      "thread_root_message_id" => root["message_id"],
      "content" => [%{"type" => "text", "text" => "hidden"}]
    })

    append_msg!(ctx, %{
      "visibility" => "private",
      "reply_to_message_id" => root["message_id"],
      "thread_root_message_id" => root["message_id"],
      "content" => [%{"type" => "text", "text" => "private"}]
    })

    append_msg!(ctx, %{
      "agent_input" => %{"kind" => "wake"},
      "reply_to_message_id" => root["message_id"],
      "thread_root_message_id" => root["message_id"],
      "content" => [%{"type" => "text", "text" => "internal wake"}]
    })

    {:ok, empty_summaries} =
      Conversations.get_group_conversation_thread_summaries(
        ctx.group_id,
        ctx.conversation_id,
        [root["message_id"]]
      )

    assert empty_summaries == %{}

    for i <- 1..10 do
      append_msg!(ctx, %{
        "user_id" => "usr_#{i}",
        "user_name" => "User #{i}",
        "reply_to_message_id" => root["message_id"],
        "thread_root_message_id" => root["message_id"],
        "content" => [%{"type" => "text", "text" => "reply from #{i}"}]
      })
    end

    q_reply =
      append_msg!(ctx, %{
        "actor_type" => "agent",
        "agent_id" => "agt_router",
        "agent_name" => "Comma",
        "reply_to_message_id" => root["message_id"],
        "thread_root_message_id" => root["message_id"],
        "content" => [%{"type" => "question", "prompt" => "Pick one?"}]
      })

    root_id = root["message_id"]

    {:ok, %{^root_id => summary}} =
      Conversations.get_group_conversation_thread_summaries(
        ctx.group_id,
        ctx.conversation_id,
        [root_id]
      )

    assert summary["reply_count"] == 11
    assert String.length(summary["root_preview"]) <= 200
    assert String.ends_with?(summary["root_preview"], "…")
    assert length(summary["participants"]) == 8
    assert hd(summary["participants"])["agent_id"] == "agt_router"
    assert summary["has_pending_card"] == true

    # Unified target-closing semantics (1:1 with questionStates.ts):
    # Direct reply targeting root_id (not q_reply) keeps has_pending_card true (live and rebuilt).
    append_msg!(ctx, %{
      "user_id" => "usr_1",
      "user_name" => "User 1",
      "reply_to_message_id" => root["message_id"],
      "thread_root_message_id" => root["message_id"],
      "content" => [%{"type" => "text", "text" => "Side comment on root"}]
    })

    {:ok, %{^root_id => still_open}} =
      Conversations.get_group_conversation_thread_summaries(
        ctx.group_id,
        ctx.conversation_id,
        [root_id]
      )

    assert still_open["has_pending_card"] == true

    Repo.query!(
      "UPDATE salix_conversation_messages SET thread_root_message_id = NULL WHERE group_id = $1 AND conversation_id = $2",
      [ctx.group_id, ctx.conversation_id]
    )

    Repo.query!(
      "UPDATE salix_conversations SET threads_indexed = false WHERE group_id = $1 AND conversation_id = $2",
      [ctx.group_id, ctx.conversation_id]
    )

    assert {:ok, %{done: true}} =
             ConversationServer.backfill_thread_projection(
               ctx.group_id,
               ctx.conversation_id,
               0,
               200
             )

    {:ok, %{^root_id => rebuilt_still_open}} =
      Conversations.get_group_conversation_thread_summaries(
        ctx.group_id,
        ctx.conversation_id,
        [root_id]
      )

    assert rebuilt_still_open["has_pending_card"] == true

    # Direct reply targeting q_reply itself clears has_pending_card (live and rebuilt).
    append_msg!(ctx, %{
      "user_id" => "usr_1",
      "user_name" => "User 1",
      "reply_to_message_id" => q_reply["message_id"],
      "thread_root_message_id" => root["message_id"],
      "content" => [%{"type" => "text", "text" => "Never mind, do option B"}]
    })

    {:ok, %{^root_id => cleared}} =
      Conversations.get_group_conversation_thread_summaries(
        ctx.group_id,
        ctx.conversation_id,
        [root_id]
      )

    assert cleared["has_pending_card"] == false
    assert ConversationThreads.visible_thread_message?(%{"visibility" => "hidden"}) == false
  end

  test "P0-4: EXPLAIN (ANALYZE, BUFFERS) with exact production SQL shapes on 3000+ rows (2000 agent_task NULL + 1020 user_chat)" do
    ctx = setup_user_chat()
    base_ms = SystemsClock.system_time(:millisecond)

    # Create an agent_task conversation with 2,000 messages (SQL column thread_root_message_id = NULL)
    task_id = Ids.new_conversation_id()
    task_scope = ConversationPGStore.new(ctx.group_id, task_id)

    {:ok, :inserted, _, _} =
      ConversationPGStore.create(task_scope, %{
        "agent_group_id" => ctx.group_id,
        "conversation_id" => task_id,
        "kind" => "agent_task",
        "title" => "Heavy Task",
        "status" => "active",
        "created_at" => base_ms,
        "updated_at" => base_ms
      })

    task_rows =
      for seq <- 1..2_000 do
        mid = Ids.new_message_id()

        msg = %{
          "message_id" => mid,
          "seq" => seq,
          "actor_type" => "agent",
          "content" => [%{"type" => "text", "text" => "task step #{seq}"}],
          "metadata" => %{},
          "created_at" => base_ms + seq
        }

        {seq, mid, nil, :erlang.term_to_binary(msg)}
      end

    bulk_insert_messages!(ctx.group_id, task_id, task_rows)

    # Insert 1,020 user_chat messages: 50 roots + 220 replies in hot thread + 750 replies in other threads
    root_ids = for _ <- 1..50, do: Ids.new_message_id()
    hot_root = hd(root_ids)

    uc_rows =
      Enum.with_index(root_ids, 1)
      |> Enum.map(fn {mid, seq} ->
        msg = %{
          "message_id" => mid,
          "seq" => seq,
          "actor_type" => "user",
          "content" => [%{"type" => "text", "text" => "root #{seq}"}],
          "metadata" => %{},
          "created_at" => base_ms + seq,
          "thread_root_message_id" => mid
        }

        {seq, mid, mid, :erlang.term_to_binary(msg)}
      end)

    hot_replies =
      for i <- 1..220 do
        seq = 50 + i
        mid = Ids.new_message_id()

        msg = %{
          "message_id" => mid,
          "seq" => seq,
          "actor_type" => "agent",
          "reply_to_message_id" => hot_root,
          "thread_root_message_id" => hot_root,
          "content" => [%{"type" => "text", "text" => "hot reply #{i}"}],
          "metadata" => %{},
          "created_at" => base_ms + seq
        }

        {seq, mid, hot_root, :erlang.term_to_binary(msg)}
      end

    other_replies =
      for i <- 1..750 do
        seq = 270 + i
        mid = Ids.new_message_id()
        r = Enum.at(root_ids, rem(i, 49) + 1)

        msg = %{
          "message_id" => mid,
          "seq" => seq,
          "actor_type" => "agent",
          "reply_to_message_id" => r,
          "thread_root_message_id" => r,
          "content" => [%{"type" => "text", "text" => "reply #{i}"}],
          "metadata" => %{},
          "created_at" => base_ms + seq
        }

        {seq, mid, r, :erlang.term_to_binary(msg)}
      end

    bulk_insert_messages!(
      ctx.group_id,
      ctx.conversation_id,
      uc_rows ++ hot_replies ++ other_replies
    )

    # Seed 50 active rows in salix_conversation_threads for list_active / count_unread EXPLAIN
    now_dt = DateTime.from_unix!(base_ms, :millisecond)

    for {rid, idx} <- Enum.with_index(root_ids, 1) do
      last_at = DateTime.add(now_dt, idx * 1_000, :millisecond)

      Repo.query!(
        """
        INSERT INTO salix_conversation_threads
          (group_id, conversation_id, root_message_id, root_seq, root_actor_type,
           root_created_at, reply_count, last_reply_seq, last_reply_message_id,
           last_reply_at, participants, has_pending_card)
        VALUES ($1,$2,$3,$4,'user',$5,15,$6,$7,$8,'[]'::jsonb,false)
        """,
        [
          ctx.group_id,
          ctx.conversation_id,
          rid,
          idx,
          now_dt,
          50 + idx * 10,
          Ids.new_message_id(),
          last_at
        ]
      )
    end

    Repo.query!("ANALYZE salix_conversation_messages")
    Repo.query!("ANALYZE salix_conversation_threads")

    # Run exact production SQL shapes inside an explicit read-only transaction (no planner hacks!)
    {:ok, {main_plan, thread_plan, list_plan, count_plan}} =
      Repo.transaction(fn ->
        %{rows: main_rows} =
          Repo.query!(
            """
            EXPLAIN (ANALYZE, BUFFERS)
            SELECT m.seq, m.message_id, m.request_identity, m.request_fingerprint,
                   m.revision, m.payload, m.tombstone, m.archive_first_seq,
                   a.last_seq, a.object_key, a.encoding
            FROM salix_conversation_messages m
            JOIN salix_conversations c USING (group_id, conversation_id)
            LEFT JOIN salix_conversation_archives a
              ON a.group_id = m.group_id AND a.conversation_id = m.conversation_id
                 AND a.first_seq = m.archive_first_seq
            WHERE m.group_id = $1 AND m.conversation_id = $2
              AND c.revision > 0 AND c.deleted_at IS NULL AND m.seq IS NOT NULL
              AND m.thread_root_message_id IS NOT NULL
              AND m.thread_root_message_id = m.message_id
              AND NOT m.tombstone
            ORDER BY m.seq DESC
            LIMIT 25
            """,
            [ctx.group_id, ctx.conversation_id]
          )

        %{rows: thread_rows} =
          Repo.query!(
            """
            EXPLAIN (ANALYZE, BUFFERS)
            SELECT m.seq, m.message_id, m.request_identity, m.request_fingerprint,
                   m.revision, m.payload, m.tombstone, m.archive_first_seq,
                   a.last_seq, a.object_key, a.encoding
            FROM salix_conversation_messages m
            JOIN salix_conversations c USING (group_id, conversation_id)
            LEFT JOIN salix_conversation_archives a
              ON a.group_id = m.group_id AND a.conversation_id = m.conversation_id
                 AND a.first_seq = m.archive_first_seq
            WHERE m.group_id = $1 AND m.conversation_id = $2
              AND c.revision > 0 AND c.deleted_at IS NULL AND m.seq IS NOT NULL
              AND m.thread_root_message_id IS NOT NULL
              AND m.thread_root_message_id = $3
              AND NOT m.tombstone
            ORDER BY m.seq DESC
            LIMIT 51
            """,
            [ctx.group_id, ctx.conversation_id, hot_root]
          )

        %{rows: list_rows} =
          Repo.query!(
            """
            EXPLAIN (ANALYZE, BUFFERS)
            SELECT t.root_message_id, t.reply_count, t.last_reply_at
            FROM salix_conversation_threads t
            WHERE t.group_id = $1 AND t.conversation_id = $2 AND t.reply_count > 0
            ORDER BY t.last_reply_at DESC, t.root_message_id DESC
            LIMIT 51
            """,
            [ctx.group_id, ctx.conversation_id]
          )

        %{rows: count_rows} =
          Repo.query!(
            """
            EXPLAIN (ANALYZE, BUFFERS)
            SELECT COUNT(*)
            FROM (
              SELECT 1
              FROM salix_conversation_threads t
              WHERE t.group_id = $1 AND t.conversation_id = $2
                AND t.reply_count > 0
                AND t.last_reply_seq > $3
              LIMIT 1000
            ) sub
            """,
            [ctx.group_id, ctx.conversation_id, 200]
          )

        {
          Enum.map_join(main_rows, "\n", &hd/1),
          Enum.map_join(thread_rows, "\n", &hd/1),
          Enum.map_join(list_rows, "\n", &hd/1),
          Enum.map_join(count_rows, "\n", &hd/1)
        }
      end)

    assert String.contains?(main_plan, "salix_conversation_messages_main_timeline_idx")
    refute String.contains?(main_plan, "Seq Scan on salix_conversation_messages")
    assert String.contains?(thread_plan, "salix_conversation_messages_thread_root_seq_idx")
    refute String.contains?(thread_plan, "Seq Scan on salix_conversation_messages")

    if path = System.get_env("THREAD_EXPLAIN_OUT") do
      File.write!(
        path,
        "=== 1. scope=main (exact load_message_snapshots SQL, 3020 rows incl. 2000 agent_task NULL) ===\n#{main_plan}\n\n" <>
          "=== 2. threads/:root_id/messages (exact load_message_snapshots SQL, 221 msgs in thread) ===\n#{thread_plan}\n\n" <>
          "=== 3. list_active (salix_conversation_threads_active_idx) ===\n#{list_plan}\n\n" <>
          "=== 4. count_unread (salix_conversation_threads_unread_scan_idx, capped 1000) ===\n#{count_plan}\n"
      )
    end
  end

  test "multi-source batch reply attribution prioritizes explicit target, resolves acting message on multi-thread ambiguity, and emits telemetry" do
    ctx = setup_user_chat()
    root_a = append_msg!(ctx, %{"content" => [%{"type" => "text", "text" => "thread A"}]})
    root_b = append_msg!(ctx, %{"content" => [%{"type" => "text", "text" => "thread B"}]})

    participant_id = Ids.new_participant_id()

    {:ok, src_a} =
      SalixIM.ConversationSourceIdentity.encode(
        ctx.conversation_id,
        root_a["message_id"],
        participant_id
      )

    {:ok, src_b} =
      SalixIM.ConversationSourceIdentity.encode(
        ctx.conversation_id,
        root_b["message_id"],
        participant_id
      )

    handler_id = "ambiguous-batch-test-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    test_pid = SystemsRuntime.Proc.self()

    :telemetry.attach(
      handler_id,
      [:salix_im, :router_reply_target_ambiguous_batch],
      fn event, measurements, metadata, _config ->
        SystemsRuntime.Proc.send(test_pid, {:telemetry_event, event, measurements, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    scope = %{group_id: ctx.group_id}

    conversation = %{
      "conversation_id" => ctx.conversation_id,
      "kind" => "user_chat"
    }

    assert {"reply_to_message_id", root_b["message_id"]} ==
             SalixIM.Provider.Internal.resolve_reply_target(scope, conversation, %{
               "reply_to_message_id" => root_b["message_id"]
             })

    acting_a = SalixStore.ActingPerson.encode({:person, %{"provider" => "comma"}, src_a})

    result =
      try do
        Process.put(:salix_im_provider_tool_context, %{
          "acting" => acting_a,
          "source_message_ids" => [src_a, src_b]
        })

        SalixIM.Provider.Internal.resolve_reply_target(scope, conversation, %{})
      after
        Process.delete(:salix_im_provider_tool_context)
      end

    assert result == {:default_reply_to_message_id, root_a["message_id"]}

    assert_received {:telemetry_event, [:salix_im, :router_reply_target_ambiguous_batch],
                     %{count: 1},
                     %{workload: :router, component: :salix_im, surface: :internal_provider}}

    result_no_acting =
      try do
        Process.put(:salix_im_provider_tool_context, %{
          "source_message_ids" => [src_a, src_b]
        })

        SalixIM.Provider.Internal.resolve_reply_target(scope, conversation, %{})
      after
        Process.delete(:salix_im_provider_tool_context)
      end

    assert result_no_acting == {:default_reply_to_message_id, root_b["message_id"]}

    assert_received {:telemetry_event, [:salix_im, :router_reply_target_ambiguous_batch],
                     %{count: 1},
                     %{workload: :router, component: :salix_im, surface: :internal_provider}}
  end

  test "platform filter normalizes casing and whitespace for Comma, third-party, and blank values" do
    ctx = setup_user_chat()

    comma_root =
      append_msg!(ctx, %{"content" => [%{"type" => "text", "text" => "native comma root"}]})

    append_msg!(ctx, %{
      "actor_type" => "agent",
      "agent_id" => "agt_router",
      "reply_to_message_id" => comma_root["message_id"],
      "thread_root_message_id" => comma_root["message_id"],
      "content" => [%{"type" => "text", "text" => "native comma reply"}]
    })

    telegram_root =
      append_msg!(ctx, %{
        "actor_type" => "system",
        "user_id" => nil,
        "user_name" => nil,
        "content" => [],
        "agent_input" => %{
          "trusted_origin" => %{
            "provider" => "telegram",
            "source_actor_type" => "provider_user",
            "source_text" => "telegram root",
            "sender_name" => "tg-user"
          }
        }
      })

    append_msg!(ctx, %{
      "actor_type" => "agent",
      "agent_id" => "agt_router",
      "reply_to_message_id" => telegram_root["message_id"],
      "thread_root_message_id" => telegram_root["message_id"],
      "content" => [%{"type" => "text", "text" => "telegram reply"}]
    })

    for filter <- ["Comma", " comma "] do
      {:ok, list} = ConversationThreads.list_active(ctx.scope, platform: filter)
      assert Enum.map(list["data"], & &1["root_message_id"]) == [comma_root["message_id"]]
    end

    {:ok, tg_list} = ConversationThreads.list_active(ctx.scope, platform: " Telegram ")
    assert Enum.map(tg_list["data"], & &1["root_message_id"]) == [telegram_root["message_id"]]

    {:ok, all_list} = ConversationThreads.list_active(ctx.scope, platform: "  ")

    assert Enum.sort(Enum.map(all_list["data"], & &1["root_message_id"])) ==
             Enum.sort([comma_root["message_id"], telegram_root["message_id"]])
  end

  test "S3 cold-archived root receiving first reply is asynchronously hydrated by backfill worker without overwriting replies" do
    ctx = setup_user_chat()

    root =
      append_msg!(ctx, %{
        "actor_type" => "user",
        "user_id" => "usr_cold_root",
        "user_name" => "Cold Root Author",
        "content" => [%{"type" => "text", "text" => "cold archived root question"}]
      })

    # Archive the standalone root to S3 (`payload IS NULL`, `archive_first_seq IS NOT NULL`)
    {:ok, pending} = ConversationPGStore.prepare_archive(ctx.scope, 1)
    {:ok, _} = ConversationPGStore.execute(pending)

    # First reply arrives while root is cold (zero S3 I/O in hot write tx)
    reply1 =
      append_msg!(ctx, %{
        "actor_type" => "agent",
        "user_id" => nil,
        "user_name" => nil,
        "agent_id" => "agt_router",
        "agent_name" => "Comma",
        "reply_to_message_id" => root["message_id"],
        "thread_root_message_id" => root["message_id"],
        "content" => [%{"type" => "text", "text" => "first cold reply"}]
      })

    reply2 =
      append_msg!(ctx, %{
        "actor_type" => "user",
        "user_id" => "usr_second",
        "user_name" => "Second Replier",
        "reply_to_message_id" => root["message_id"],
        "thread_root_message_id" => root["message_id"],
        "content" => [%{"type" => "text", "text" => "second cold reply"}]
      })

    {:ok, before_summary} = ConversationThreads.get_summary(ctx.scope, root["message_id"])
    assert before_summary["root_actor_type"] == nil
    assert before_summary["root_preview"] == nil
    assert before_summary["reply_count"] == 2
    assert before_summary["last_reply_message_id"] == reply2["message_id"]
    assert before_summary["last_reply_seq"] == reply2["seq"]

    # Sweep asynchronously hydrates the cold root from S3
    assert {:ok, _state, results} = ConversationThreadsBackfillWorker.sweep()
    assert results != []

    {:ok, after_summary} = ConversationThreads.get_summary(ctx.scope, root["message_id"])
    assert after_summary["root_actor_type"] == "user"
    assert after_summary["root_preview"] == "cold archived root question"
    assert after_summary["root_created_at"] == root["created_at"]
    assert after_summary["reply_count"] == 2
    assert after_summary["last_reply_message_id"] == reply2["message_id"]
    assert after_summary["last_reply_seq"] == reply2["seq"]
    assert after_summary["last_reply_preview"] == "second cold reply"

    participant_ids =
      after_summary["participants"]
      |> Enum.map(&(&1["user_id"] || &1["agent_id"]))
      |> Enum.sort()

    assert participant_ids == Enum.sort(["usr_cold_root", "agt_router", "usr_second"])
    refute reply1["message_id"] == reply2["message_id"]
  end

  test "missing cold root is marked unknown by backfill worker and not re-scanned on subsequent sweep" do
    ctx = setup_user_chat()
    missing_root_id = Ids.new_message_id()

    reply =
      append_msg!(ctx, %{
        "actor_type" => "agent",
        "agent_id" => "agt_router",
        "reply_to_message_id" => missing_root_id,
        "thread_root_message_id" => missing_root_id,
        "content" => [%{"type" => "text", "text" => "reply to vanished root"}]
      })

    {:ok, before_summary} = ConversationThreads.get_summary(ctx.scope, missing_root_id)
    assert before_summary["root_actor_type"] == nil
    assert before_summary["reply_count"] == 1
    assert before_summary["last_reply_message_id"] == reply["message_id"]

    assert {:ok, state1, results1} = ConversationThreadsBackfillWorker.sweep()
    assert results1 != []

    {:ok, after_summary} = ConversationThreads.get_summary(ctx.scope, missing_root_id)
    assert after_summary["root_actor_type"] == nil
    assert after_summary["reply_count"] == 1
    assert after_summary["last_reply_message_id"] == reply["message_id"]

    %{rows: [[db_actor_type]]} =
      Repo.query!(
        """
        SELECT root_actor_type
        FROM salix_conversation_threads
        WHERE group_id = $1 AND conversation_id = $2 AND root_message_id = $3
        """,
        [ctx.group_id, ctx.conversation_id, missing_root_id]
      )

    assert db_actor_type == "unknown"

    # Second sweep finds no remaining cold roots for this conversation
    assert {:ok, state2, []} = ConversationThreadsBackfillWorker.sweep(state1)
    assert state2.cold_after_key == nil
    assert {:ok, state3, []} = ConversationThreadsBackfillWorker.sweep(state2)
    assert state3.cold_after_key == nil
  end

  test "hidden and private roots (cold-archived and hot) never leak preview or author into thread projection" do
    ctx = setup_user_chat()

    cold_hidden =
      append_msg!(ctx, %{
        "actor_type" => "user",
        "user_id" => "usr_secret_cold_hidden",
        "user_name" => "Secret Cold Hidden",
        "visibility" => "hidden",
        "content" => [%{"type" => "text", "text" => "TOP SECRET COLD HIDDEN"}]
      })

    cold_private =
      append_msg!(ctx, %{
        "actor_type" => "user",
        "user_id" => "usr_secret_cold_private",
        "user_name" => "Secret Cold Private",
        "visibility" => "private",
        "content" => [%{"type" => "text", "text" => "TOP SECRET COLD PRIVATE"}]
      })

    # Archive both hidden/private roots to S3 (`payload IS NULL`)
    {:ok, pending} = ConversationPGStore.prepare_archive(ctx.scope, 2)
    {:ok, _} = ConversationPGStore.execute(pending)

    # Hot hidden root stays in PG
    hot_hidden =
      append_msg!(ctx, %{
        "actor_type" => "user",
        "user_id" => "usr_secret_hot_hidden",
        "user_name" => "Secret Hot Hidden",
        "visibility" => "hidden",
        "content" => [%{"type" => "text", "text" => "TOP SECRET HOT HIDDEN"}]
      })

    for root <- [cold_hidden, cold_private, hot_hidden] do
      append_msg!(ctx, %{
        "actor_type" => "agent",
        "user_id" => nil,
        "user_name" => nil,
        "agent_id" => "agt_router",
        "agent_name" => "Comma",
        "reply_to_message_id" => root["message_id"],
        "thread_root_message_id" => root["message_id"],
        "content" => [%{"type" => "text", "text" => "public reply"}]
      })
    end

    # Hot hidden root is immediately marked 'unknown' in DB without leaking preview or author
    %{rows: [[hot_db_actor]]} =
      Repo.query!(
        """
        SELECT root_actor_type
        FROM salix_conversation_threads
        WHERE group_id = $1 AND conversation_id = $2 AND root_message_id = $3
        """,
        [ctx.group_id, ctx.conversation_id, hot_hidden["message_id"]]
      )

    assert hot_db_actor == "unknown"

    # Sweep processes the two cold hidden/private roots and marks them 'unknown' without leaking
    assert {:ok, state1, results1} = ConversationThreadsBackfillWorker.sweep()
    assert results1 != []

    for {root, secret_uid} <- [
          {cold_hidden, "usr_secret_cold_hidden"},
          {cold_private, "usr_secret_cold_private"},
          {hot_hidden, "usr_secret_hot_hidden"}
        ] do
      {:ok, summary} = ConversationThreads.get_summary(ctx.scope, root["message_id"])
      assert summary["root_actor_type"] == nil
      assert summary["root_preview"] == nil
      refute Enum.any?(summary["participants"], &(&1["user_id"] == secret_uid))

      %{rows: [[db_actor]]} =
        Repo.query!(
          """
          SELECT root_actor_type
          FROM salix_conversation_threads
          WHERE group_id = $1 AND conversation_id = $2 AND root_message_id = $3
          """,
          [ctx.group_id, ctx.conversation_id, root["message_id"]]
        )

      assert db_actor == "unknown"
    end

    # Second sweep is empty (no infinite rescan)
    assert {:ok, state2, []} = ConversationThreadsBackfillWorker.sweep(state1)
    assert state2.cold_after_key == nil
    assert {:ok, _state3, []} = ConversationThreadsBackfillWorker.sweep(state2)
  end

  test "concurrent cold-root hydration and reply upsert preserve both root and reply participants" do
    ctx = setup_user_chat()

    root =
      append_msg!(ctx, %{
        "actor_type" => "user",
        "user_id" => "usr_concurrent_root",
        "user_name" => "Concurrent Root",
        "content" => [%{"type" => "text", "text" => "concurrent cold root"}]
      })

    {:ok, pending} = ConversationPGStore.prepare_archive(ctx.scope, 1)
    {:ok, _} = ConversationPGStore.execute(pending)

    append_msg!(ctx, %{
      "actor_type" => "agent",
      "user_id" => nil,
      "user_name" => nil,
      "agent_id" => "agt_router",
      "agent_name" => "Comma",
      "reply_to_message_id" => root["message_id"],
      "thread_root_message_id" => root["message_id"],
      "content" => [%{"type" => "text", "text" => "first reply"}]
    })

    # Race cold-root hydration against concurrent reply projection
    hydrate_task =
      SystemsRuntime.Task.async(fn ->
        ConversationThreads.hydrate_cold_roots(ctx.scope, 20)
      end)

    reply_task =
      SystemsRuntime.Task.async(fn ->
        append_msg!(ctx, %{
          "actor_type" => "user",
          "user_id" => "usr_concurrent_reply",
          "user_name" => "Concurrent Replier",
          "reply_to_message_id" => root["message_id"],
          "thread_root_message_id" => root["message_id"],
          "content" => [%{"type" => "text", "text" => "concurrent reply"}]
        })
      end)

    assert {:ok, %{hydrated: 1}} = SystemsRuntime.Task.await(hydrate_task, :infinity)
    reply2 = SystemsRuntime.Task.await(reply_task, :infinity)

    {:ok, summary} = ConversationThreads.get_summary(ctx.scope, root["message_id"])
    assert summary["root_actor_type"] == "user"
    assert summary["root_preview"] == "concurrent cold root"
    assert summary["reply_count"] == 2
    assert summary["last_reply_message_id"] == reply2["message_id"]

    participant_ids =
      summary["participants"]
      |> Enum.map(&(&1["user_id"] || &1["agent_id"]))
      |> Enum.sort()

    assert participant_ids ==
             Enum.sort(["agt_router", "usr_concurrent_reply", "usr_concurrent_root"])
  end

  test "backfill worker backs off to idle interval when cold-root sweep makes zero progress" do
    next_with_cold = %{after_key: nil, cursors: %{}, cold_after_key: ["grp_1", "cnv_1"]}

    # All cold-root rows skipped (e.g. transient S3 error) -> idle 60s backoff while preserving cursor
    # so subsequent pages are never starved (wrap-around happens naturally on empty page).
    skipped_results = [{"grp_1", "cnv_1", {:ok, %{hydrated: 0, unknown: 0, skipped: 3}}}]

    assert {^next_with_cold, 60_000} =
             ConversationThreadsBackfillWorker.next_tick_decision(next_with_cold, skipped_results)

    # Cold-root error -> idle 60s backoff while preserving cursor
    errored_results = [{"grp_1", "cnv_1", {:error, :cold_root_hydration_failed}}]

    assert {^next_with_cold, 60_000} =
             ConversationThreadsBackfillWorker.next_tick_decision(next_with_cold, errored_results)

    # Empty page wraps cursor to nil and backs off to idle 60s
    empty_next = %{after_key: nil, cursors: %{}, cold_after_key: nil}

    assert {^empty_next, 60_000} =
             ConversationThreadsBackfillWorker.next_tick_decision(empty_next, [])

    # Cold-root progress -> stay active (1s) and keep cursor
    progressed_results = [{"grp_1", "cnv_1", {:ok, %{hydrated: 1, unknown: 0, skipped: 0}}}]

    assert {^next_with_cold, 1_000} =
             ConversationThreadsBackfillWorker.next_tick_decision(
               next_with_cold,
               progressed_results
             )

    # Legacy backfill cursor active -> stay active (1s) even if cold-root skipped
    next_with_backfill = %{
      after_key: ["grp_1", "cnv_1"],
      cursors: %{},
      cold_after_key: ["grp_1", "cnv_1"]
    }

    assert {^next_with_backfill, 1_000} =
             ConversationThreadsBackfillWorker.next_tick_decision(
               next_with_backfill,
               skipped_results
             )
  end

  test "thread summary resolves real-time task_title, preserves task ref across plain replies, and hides deleted/cross-group tasks" do
    ctx = setup_user_chat()

    task_id = Ids.new_conversation_id()
    task_scope = ConversationPGStore.new(ctx.group_id, task_id)
    now = SystemsClock.system_time(:millisecond)

    {:ok, :inserted, task_conv, task_rev} =
      ConversationPGStore.create(task_scope, %{
        "agent_group_id" => ctx.group_id,
        "conversation_id" => task_id,
        "kind" => "agent_task",
        "title" => "Original Task Title",
        "status" => "active",
        "created_at" => now,
        "updated_at" => now
      })

    other_tenant = Ids.new_tenant_id()
    other_group = Ids.new_group_id(other_tenant)
    other_task_id = Ids.new_conversation_id()
    other_task_scope = ConversationPGStore.new(other_group, other_task_id)

    {:ok, :inserted, _, _} =
      ConversationPGStore.create(other_task_scope, %{
        "agent_group_id" => other_group,
        "conversation_id" => other_task_id,
        "kind" => "agent_task",
        "title" => "Secret Cross-Group Task",
        "status" => "active",
        "created_at" => now,
        "updated_at" => now
      })

    root = append_msg!(ctx, %{"content" => [%{"type" => "text", "text" => "Please analyze Q4"}]})

    # Agent reply referencing the task (block-level conversation_ref)
    _reply_with_task =
      append_msg!(ctx, %{
        "actor_type" => "agent",
        "agent_id" => "agt_router",
        "agent_name" => "Comma",
        "reply_to_message_id" => root["message_id"],
        "thread_root_message_id" => root["message_id"],
        "content" => [
          %{"type" => "text", "text" => "Started a task:"},
          %{
            "type" => "conversation_ref",
            "kind" => "agent_task",
            "conversation_id" => task_id
          }
        ]
      })

    # Subsequent plain-text reply must NOT clear latest_task_conversation_id
    _plain_followup =
      append_msg!(ctx, %{
        "actor_type" => "user",
        "reply_to_message_id" => root["message_id"],
        "thread_root_message_id" => root["message_id"],
        "content" => [%{"type" => "text", "text" => "Thanks!"}]
      })

    root_id = root["message_id"]

    {:ok, %{^root_id => summary}} =
      Conversations.get_group_conversation_thread_summaries(
        ctx.group_id,
        ctx.conversation_id,
        [root_id]
      )

    assert summary["task_conversation_id"] == task_id
    assert summary["task_title"] == "Original Task Title"
    refute Map.has_key?(summary, "_latest_task_conversation_id")

    {:ok, single} = ConversationThreads.get_summary(ctx.scope, root_id)
    assert single["task_conversation_id"] == task_id
    assert single["task_title"] == "Original Task Title"

    {:ok, %{"data" => [listed]}} = ConversationThreads.list_active(ctx.scope)
    assert listed["task_conversation_id"] == task_id
    assert listed["task_title"] == "Original Task Title"

    # Renaming the Task immediately updates task_title on read (zero stale copy)
    {:ok, _prev_task, _updated_task, _rev2} =
      ConversationPGStore.update(task_scope, task_rev, fn conv ->
        Map.put(conv, "title", "Renamed Live Task Title")
      end)

    {:ok, %{^root_id => renamed_summary}} =
      Conversations.get_group_conversation_thread_summaries(
        ctx.group_id,
        ctx.conversation_id,
        [root_id]
      )

    assert renamed_summary["task_conversation_id"] == task_id
    assert renamed_summary["task_title"] == "Renamed Live Task Title"

    # Soft-deleting the Task hides both task_conversation_id and task_title (no ghost leak)
    Repo.query!(
      "UPDATE salix_conversations SET deleted_at = NOW() WHERE group_id = $1 AND conversation_id = $2",
      [ctx.group_id, task_id]
    )

    {:ok, %{^root_id => deleted_summary}} =
      Conversations.get_group_conversation_thread_summaries(
        ctx.group_id,
        ctx.conversation_id,
        [root_id]
      )

    refute Map.has_key?(deleted_summary, "task_conversation_id")
    refute Map.has_key?(deleted_summary, "task_title")

    # Cross-group task ref must never resolve across group boundary
    cross_root = append_msg!(ctx, %{"content" => [%{"type" => "text", "text" => "Cross group"}]})

    append_msg!(ctx, %{
      "actor_type" => "agent",
      "agent_id" => "agt_router",
      "reply_to_message_id" => cross_root["message_id"],
      "thread_root_message_id" => cross_root["message_id"],
      "content" => [
        %{
          "type" => "conversation_ref",
          "kind" => "agent_task",
          "conversation_id" => other_task_id,
          "presentation" => "inline"
        }
      ]
    })

    {:ok, cross_summary} = ConversationThreads.get_summary(ctx.scope, cross_root["message_id"])
    refute Map.has_key?(cross_summary, "task_conversation_id")
    refute Map.has_key?(cross_summary, "task_title")
    _ = task_conv
  end

  test "origin_thread_previews resolves root, thread reply, standalone root fallback, and omits tombstone/hidden" do
    ctx = setup_user_chat()

    # 1. Active thread: root + child reply
    thread_root =
      append_msg!(ctx, %{"content" => [%{"type" => "text", "text" => "Thread opening sentence"}]})

    thread_reply =
      append_msg!(ctx, %{
        "actor_type" => "agent",
        "agent_id" => "agt_router",
        "reply_to_message_id" => thread_root["message_id"],
        "thread_root_message_id" => thread_root["message_id"],
        "content" => [%{"type" => "text", "text" => "Follow-up reply"}]
      })

    # 2. Standalone root with NO row in salix_conversation_threads
    standalone_root =
      append_msg!(ctx, %{
        "content" => [%{"type" => "text", "text" => "Standalone root message"}]
      })

    # 3. Hidden message and tombstoned message
    hidden_msg =
      append_msg!(ctx, %{
        "visibility" => "hidden",
        "content" => [%{"type" => "text", "text" => "Internal secret note"}]
      })

    tombstoned_msg =
      append_msg!(ctx, %{
        "content" => [%{"type" => "text", "text" => "Deleted message"}]
      })

    Repo.query!(
      "UPDATE salix_conversation_messages SET tombstone = true WHERE group_id = $1 AND conversation_id = $2 AND message_id = $3",
      [ctx.group_id, ctx.conversation_id, tombstoned_msg["message_id"]]
    )

    {:ok, previews} =
      Conversations.get_group_conversation_origin_thread_previews(
        ctx.group_id,
        ctx.conversation_id,
        [
          thread_root["message_id"],
          thread_reply["message_id"],
          standalone_root["message_id"],
          hidden_msg["message_id"],
          tombstoned_msg["message_id"]
        ]
      )

    assert previews[thread_root["message_id"]] == %{
             "root_message_id" => thread_root["message_id"],
             "preview" => "Thread opening sentence"
           }

    assert previews[thread_reply["message_id"]] == %{
             "root_message_id" => thread_root["message_id"],
             "preview" => "Thread opening sentence"
           }

    assert previews[standalone_root["message_id"]] == %{
             "root_message_id" => standalone_root["message_id"],
             "preview" => "Standalone root message"
           }

    refute Map.has_key?(previews, hidden_msg["message_id"])
    refute Map.has_key?(previews, tombstoned_msg["message_id"])

    # 4. Tombstoned thread root (with cleared root_preview) must NOT fall back to child reply text
    orphan_root =
      append_msg!(ctx, %{"content" => [%{"type" => "text", "text" => "Deleted thread root"}]})

    orphan_reply =
      append_msg!(ctx, %{
        "actor_type" => "agent",
        "agent_id" => "agt_router",
        "reply_to_message_id" => orphan_root["message_id"],
        "thread_root_message_id" => orphan_root["message_id"],
        "content" => [%{"type" => "text", "text" => "Child reply must not become root preview"}]
      })

    Repo.query!(
      "UPDATE salix_conversation_messages SET tombstone = true WHERE group_id = $1 AND conversation_id = $2 AND message_id = $3",
      [ctx.group_id, ctx.conversation_id, orphan_root["message_id"]]
    )

    Repo.query!(
      "UPDATE salix_conversation_threads SET root_preview = NULL WHERE group_id = $1 AND conversation_id = $2 AND root_message_id = $3",
      [ctx.group_id, ctx.conversation_id, orphan_root["message_id"]]
    )

    {:ok, orphan_previews} =
      Conversations.get_group_conversation_origin_thread_previews(
        ctx.group_id,
        ctx.conversation_id,
        [orphan_reply["message_id"]]
      )

    refute Map.has_key?(orphan_previews, orphan_reply["message_id"])
  end

  test "scope=main and thread_messages compute covered from raw messages before hidden filtering and return {:range_gap, bounds}" do
    ctx = setup_user_chat()

    root = append_msg!(ctx, %{"content" => [%{"type" => "text", "text" => "visible root"}]})

    hidden_main =
      append_msg!(ctx, %{
        "visibility" => "hidden",
        "content" => [%{"type" => "text", "text" => "hidden main"}]
      })

    hidden_reply =
      append_msg!(ctx, %{
        "visibility" => "hidden",
        "reply_to_message_id" => root["message_id"],
        "thread_root_message_id" => root["message_id"],
        "content" => [%{"type" => "text", "text" => "hidden reply"}]
      })

    # Page containing only the hidden main message still returns non-nil covered span
    {:ok, main_page} =
      Conversations.list_group_conversation_message_page(
        ctx.group_id,
        ctx.conversation_id,
        scope: "main",
        after_seq: root["seq"],
        limit: 1
      )

    assert main_page["covered"] == %{
             "first_seq" => hidden_main["seq"],
             "last_seq" => hidden_main["seq"]
           }

    # Thread page containing only the hidden reply still returns non-nil covered span
    {:ok, thread_page} =
      Conversations.get_group_conversation_thread_messages(
        ctx.group_id,
        ctx.conversation_id,
        root["message_id"],
        after_seq: root["seq"],
        limit: 1
      )

    assert thread_page["covered"] == %{
             "first_seq" => hidden_reply["seq"],
             "last_seq" => hidden_reply["seq"]
           }

    # Out-of-bounds after_seq returns {:error, {:range_gap, bounds}}
    expected_bounds = %{"head_seq" => root["seq"], "tail_seq" => hidden_reply["seq"]}

    assert {:error, {:range_gap, ^expected_bounds}} =
             Conversations.list_group_conversation_message_page(
               ctx.group_id,
               ctx.conversation_id,
               scope: "main",
               after_seq: hidden_reply["seq"] + 10,
               limit: 10
             )

    assert {:error, {:range_gap, ^expected_bounds}} =
             Conversations.get_group_conversation_thread_messages(
               ctx.group_id,
               ctx.conversation_id,
               root["message_id"],
               after_seq: hidden_reply["seq"] + 10,
               limit: 10
             )
  end

  test "scope=main returns question_answers sidecar via request_identity and LATERAL fallback, hydrates archived deciders, and excludes silent question_answer from thread projection" do
    ctx = setup_user_chat()

    # Plain root with no question card -> scope=main omits question_answers
    _plain = append_msg!(ctx, %{"content" => [%{"type" => "text", "text" => "plain root"}]})

    {:ok, plain_page} =
      Conversations.list_group_conversation_message_page(
        ctx.group_id,
        ctx.conversation_id,
        scope: "main",
        limit: 50
      )

    refute Map.has_key?(plain_page, "question_answers")

    # 1. Question answered via standard client_request_id ("question-answer:<qid>") with text -> Step 1 + creates thread
    q_std =
      append_msg!(ctx, %{
        "actor_type" => "agent",
        "agent_id" => "agt_router",
        "content" => [
          %{
            "type" => "question",
            "prompt" => "Deploy now?",
            "choices" => [%{"id" => "c1", "label" => "Yes"}, %{"id" => "c2", "label" => "No"}]
          }
        ]
      })

    ans_std =
      append_msg!(ctx, %{
        "actor_type" => "user",
        "reply_to_message_id" => q_std["message_id"],
        "thread_root_message_id" => q_std["message_id"],
        "client_request_id" => "question-answer:" <> q_std["message_id"],
        "request_identity" => "client_request:question-answer:" <> q_std["message_id"],
        "content" => [
          %{"type" => "text", "text" => "Yes"},
          %{
            "type" => "question_answer",
            "question_message_id" => q_std["message_id"],
            "choice_ids" => ["c1"]
          }
        ]
      })

    # 2. Question folded via silent sf-card-sync:<qid> -> Step 1, must NOT create empty thread row
    q_sync =
      append_msg!(ctx, %{
        "actor_type" => "agent",
        "agent_id" => "agt_router",
        "content" => [
          %{
            "type" => "question",
            "prompt" => "Approve sync?",
            "independent" => true,
            "choices" => [%{"id" => "c1", "label" => "Approve"}]
          }
        ]
      })

    ans_sync =
      append_msg!(ctx, %{
        "actor_type" => "user",
        "reply_to_message_id" => q_sync["message_id"],
        "thread_root_message_id" => q_sync["message_id"],
        "client_request_id" => "sf-card-sync:" <> q_sync["message_id"],
        "request_identity" => "client_request:sf-card-sync:" <> q_sync["message_id"],
        "content" => [
          %{
            "type" => "question_answer",
            "question_message_id" => q_sync["message_id"],
            "choice_ids" => ["c1"]
          }
        ]
      })

    # 3. Question with pure textless question_answer (custom client_request_id) -> Step 2 LATERAL, must NOT create thread row
    q_silent =
      append_msg!(ctx, %{
        "actor_type" => "agent",
        "agent_id" => "agt_router",
        "content" => [
          %{
            "type" => "question",
            "prompt" => "Silent skip?",
            "choices" => [%{"id" => "c1", "label" => "Continue"}]
          }
        ]
      })

    ans_silent =
      append_msg!(ctx, %{
        "actor_type" => "user",
        "reply_to_message_id" => q_silent["message_id"],
        "thread_root_message_id" => q_silent["message_id"],
        "client_request_id" => "custom-silent-1",
        "request_identity" => "client_request:custom-silent-1",
        "content" => [
          %{
            "type" => "question_answer",
            "question_message_id" => q_silent["message_id"],
            "choice_ids" => [],
            "skipped" => true
          }
        ]
      })

    # 4. Question answered via plain direct reply (no question_answer block) -> Step 2 LATERAL fallback
    q_direct =
      append_msg!(ctx, %{
        "actor_type" => "agent",
        "agent_id" => "agt_router",
        "content" => [
          %{
            "type" => "question",
            "prompt" => "Any thoughts?",
            "choices" => [%{"id" => "c1", "label" => "Looks good"}]
          }
        ]
      })

    ans_direct =
      append_msg!(ctx, %{
        "actor_type" => "user",
        "reply_to_message_id" => q_direct["message_id"],
        "thread_root_message_id" => q_direct["message_id"],
        "content" => [%{"type" => "text", "text" => "Ship it tomorrow"}]
      })

    # Archive the first 4 messages (including q_std and ans_std) to verify S3 hydration of deciders
    {:ok, pending_arch} = ConversationPGStore.prepare_archive(ctx.scope, 4)
    {:ok, _archive} = ConversationPGStore.execute(pending_arch)

    # Verify silent question_answer messages did NOT create empty thread rows, while normal answers did
    {:ok, summaries} =
      Conversations.get_group_conversation_thread_summaries(
        ctx.group_id,
        ctx.conversation_id,
        [
          q_std["message_id"],
          q_sync["message_id"],
          q_silent["message_id"],
          q_direct["message_id"]
        ]
      )

    assert Map.has_key?(summaries, q_std["message_id"])
    assert summaries[q_std["message_id"]]["reply_count"] == 1
    assert Map.has_key?(summaries, q_direct["message_id"])
    assert summaries[q_direct["message_id"]]["reply_count"] == 1
    refute Map.has_key?(summaries, q_sync["message_id"])
    refute Map.has_key?(summaries, q_silent["message_id"])

    # Verify scope=main returns all 4 deciders in sidecar question_answers and NEVER mixes them into messages
    {:ok, page} =
      Conversations.list_group_conversation_message_page(
        ctx.group_id,
        ctx.conversation_id,
        scope: "main",
        limit: 50
      )

    main_ids = Enum.map(page["messages"], & &1["message_id"])
    assert q_std["message_id"] in main_ids
    assert q_sync["message_id"] in main_ids
    assert q_silent["message_id"] in main_ids
    assert q_direct["message_id"] in main_ids
    refute ans_std["message_id"] in main_ids
    refute ans_sync["message_id"] in main_ids
    refute ans_silent["message_id"] in main_ids
    refute ans_direct["message_id"] in main_ids

    decider_ids = Enum.map(page["question_answers"], & &1["message_id"])

    assert decider_ids == [
             ans_std["message_id"],
             ans_sync["message_id"],
             ans_silent["message_id"],
             ans_direct["message_id"]
           ]
  end

  test "after_seq incremental folded deciders, silent independent answers, has_pending_card sync, Step 1 >50 hit, and long thread root decider" do
    ctx = setup_user_chat()
    user_id = "usr_#{Ids.new_message_id()}"

    # 1. P1 #2: after_seq incremental folded deciders (no new roots, new root + offline answer, at tail)
    q1 =
      append_msg!(ctx, %{
        "actor_type" => "agent",
        "agent_id" => "agt_router",
        "content" => [
          %{
            "type" => "question",
            "prompt" => "Approve deploy?",
            "choices" => [%{"id" => "c1", "label" => "Approve"}]
          }
        ]
      })

    # At tail (after_seq == q1.seq) -> no question_answers sidecar
    {:ok, at_tail} =
      Conversations.list_group_conversation_message_page(
        ctx.group_id,
        ctx.conversation_id,
        scope: "main",
        after_seq: q1["seq"]
      )

    assert at_tail["messages"] == []
    refute Map.has_key?(at_tail, "question_answers")

    # Another device answers q1 while device A is offline
    ans1 =
      append_msg!(ctx, %{
        "actor_type" => "user",
        "user_id" => user_id,
        "reply_to_message_id" => q1["message_id"],
        "thread_root_message_id" => q1["message_id"],
        "client_request_id" => "question-answer:" <> q1["message_id"],
        "request_identity" => "client_request:question-answer:" <> q1["message_id"],
        "content" => [
          %{"type" => "text", "text" => "Approve"},
          %{
            "type" => "question_answer",
            "question_message_id" => q1["message_id"],
            "choice_ids" => ["c1"]
          }
        ]
      })

    # (a) No new roots, only offline folded answer (fetched via open_question_ids)
    {:ok, page_inc} =
      Conversations.list_group_conversation_message_page(
        ctx.group_id,
        ctx.conversation_id,
        scope: "main",
        after_seq: q1["seq"],
        open_question_ids: [q1["message_id"]]
      )

    assert page_inc["messages"] == []
    assert Enum.map(page_inc["question_answers"], & &1["message_id"]) == [ans1["message_id"]]

    # Without open_question_ids and empty messages -> zero extra query, no question_answers
    {:ok, page_empty_no_ids} =
      Conversations.list_group_conversation_message_page(
        ctx.group_id,
        ctx.conversation_id,
        scope: "main",
        after_seq: q1["seq"]
      )

    assert page_empty_no_ids["messages"] == []
    refute Map.has_key?(page_empty_no_ids, "question_answers")

    {:ok, snap_inc} =
      Conversations.get_group_conversation_with_messages(
        ctx.group_id,
        ctx.conversation_id,
        scope: "main",
        after_seq: q1["seq"],
        open_question_ids: [q1["message_id"]],
        tail: 50
      )

    assert snap_inc["messages"] == []
    assert Enum.map(snap_inc["question_answers"], & &1["message_id"]) == [ans1["message_id"]]

    # (b) New root + offline folded answer for earlier root
    q2 =
      append_msg!(ctx, %{
        "actor_type" => "agent",
        "agent_id" => "agt_router",
        "content" => [
          %{
            "type" => "question",
            "prompt" => "Second question?",
            "choices" => [%{"id" => "c1", "label" => "Yes"}]
          }
        ]
      })

    {:ok, page_both} =
      Conversations.list_group_conversation_message_page(
        ctx.group_id,
        ctx.conversation_id,
        scope: "main",
        after_seq: q1["seq"],
        open_question_ids: [q1["message_id"]]
      )

    assert Enum.map(page_both["messages"], & &1["message_id"]) == [q2["message_id"]]
    assert Enum.map(page_both["question_answers"], & &1["message_id"]) == [ans1["message_id"]]

    # 2. P1 #3: independent: true answer marked silent_question_answer (no empty thread) and matches rebuild
    q_indep =
      append_msg!(ctx, %{
        "actor_type" => "agent",
        "agent_id" => "agt_router",
        "content" => [
          %{
            "type" => "question",
            "prompt" => "Independent card?",
            "independent" => true,
            "choices" => [%{"id" => "c1", "label" => "Confirm"}]
          }
        ]
      })

    ans_indep =
      append_msg!(ctx, %{
        "actor_type" => "user",
        "user_id" => user_id,
        "client_request_id" => "question-answer:" <> q_indep["message_id"],
        "request_identity" => "client_request:question-answer:" <> q_indep["message_id"],
        "reply_to_message_id" => q_indep["message_id"],
        "thread_root_message_id" => q_indep["message_id"],
        "metadata" => %{"silent_question_answer" => true},
        "content" => [
          %{"type" => "text", "text" => "Confirm"},
          %{
            "type" => "question_answer",
            "question_message_id" => q_indep["message_id"],
            "choice_ids" => ["c1"]
          }
        ]
      })

    assert get_in(ans_indep, ["metadata", "silent_question_answer"]) == true
    assert {:ok, nil} = ConversationThreads.get_summary(ctx.scope, q_indep["message_id"])

    # 2b. skip_behavior: "dismiss" skip and action: "close" choice are marked silent_question_answer (no empty thread)
    q_dismiss =
      append_msg!(ctx, %{
        "actor_type" => "agent",
        "agent_id" => "agt_router",
        "content" => [
          %{
            "type" => "question",
            "prompt" => "Need follow-up?",
            "skip_behavior" => "dismiss",
            "choices" => [
              %{"id" => "act", "label" => "Follow up"},
              %{"id" => "close_opt", "label" => "Dismiss", "action" => "close"}
            ]
          }
        ]
      })

    ans_dismiss =
      append_msg!(ctx, %{
        "actor_type" => "user",
        "user_id" => user_id,
        "client_request_id" => "question-answer:" <> q_dismiss["message_id"],
        "request_identity" => "client_request:question-answer:" <> q_dismiss["message_id"],
        "reply_to_message_id" => q_dismiss["message_id"],
        "thread_root_message_id" => q_dismiss["message_id"],
        "metadata" => %{"silent_question_answer" => true},
        "content" => [
          %{"type" => "text", "text" => "Dismissed."},
          %{
            "type" => "question_answer",
            "question_message_id" => q_dismiss["message_id"],
            "choice_ids" => [],
            "skipped" => true
          }
        ]
      })

    assert SalixIM.ConversationQuestion.dismiss_answer?(
             SalixIM.ConversationQuestion.answer_block(ans_dismiss["content"]),
             SalixIM.ConversationQuestion.question_block(q_dismiss["content"])
           )

    assert {:ok, nil} = ConversationThreads.get_summary(ctx.scope, q_dismiss["message_id"])

    q_close =
      append_msg!(ctx, %{
        "actor_type" => "agent",
        "agent_id" => "agt_router",
        "content" => [
          %{
            "type" => "question",
            "prompt" => "Is this yours?",
            "skip_behavior" => "dismiss",
            "choices" => [
              %{"id" => "act", "label" => "Yes"},
              %{"id" => "not_mine", "label" => "Not mine", "action" => "close"}
            ]
          }
        ]
      })

    ans_close =
      append_msg!(ctx, %{
        "actor_type" => "user",
        "user_id" => user_id,
        "client_request_id" => "question-answer:" <> q_close["message_id"],
        "request_identity" => "client_request:question-answer:" <> q_close["message_id"],
        "reply_to_message_id" => q_close["message_id"],
        "thread_root_message_id" => q_close["message_id"],
        "metadata" => %{"silent_question_answer" => true},
        "content" => [
          %{"type" => "text", "text" => "Not mine"},
          %{
            "type" => "question_answer",
            "question_message_id" => q_close["message_id"],
            "choice_ids" => ["not_mine"],
            "skipped" => false
          }
        ]
      })

    assert SalixIM.ConversationQuestion.dismiss_answer?(
             SalixIM.ConversationQuestion.answer_block(ans_close["content"]),
             SalixIM.ConversationQuestion.question_block(q_close["content"])
           )

    refute SalixIM.ConversationQuestion.dismiss_answer?(
             %{"skipped" => true, "choice_ids" => []},
             %{"type" => "question", "skip_behavior" => "decide", "choices" => []}
           )

    assert {:ok, nil} = ConversationThreads.get_summary(ctx.scope, q_close["message_id"])

    # Existing thread with has_pending_card: true receives silent sf-card-sync -> flips has_pending_card to false without bumping reply_count
    q_pending =
      append_msg!(ctx, %{
        "actor_type" => "agent",
        "agent_id" => "agt_router",
        "content" => [
          %{
            "type" => "question",
            "prompt" => "Sync test?",
            "choices" => [%{"id" => "c1", "label" => "Done"}]
          }
        ]
      })

    append_msg!(ctx, %{
      "actor_type" => "agent",
      "agent_id" => "agt_router",
      "reply_to_message_id" => q_pending["message_id"],
      "thread_root_message_id" => q_pending["message_id"],
      "content" => [%{"type" => "text", "text" => "Agent follow-up note"}]
    })

    {:ok, sum_before} = ConversationThreads.get_summary(ctx.scope, q_pending["message_id"])
    assert sum_before["reply_count"] == 1
    assert sum_before["has_pending_card"] == true

    append_msg!(ctx, %{
      "actor_type" => "user",
      "user_id" => user_id,
      "client_request_id" => "sf-card-sync:" <> q_pending["message_id"],
      "request_identity" => "client_request:sf-card-sync:" <> q_pending["message_id"],
      "reply_to_message_id" => q_pending["message_id"],
      "thread_root_message_id" => q_pending["message_id"],
      "content" => [
        %{
          "type" => "question_answer",
          "question_message_id" => q_pending["message_id"],
          "choice_ids" => ["c1"]
        }
      ]
    })

    {:ok, sum_after} = ConversationThreads.get_summary(ctx.scope, q_pending["message_id"])
    assert sum_after["reply_count"] == 1
    assert sum_after["has_pending_card"] == false

    # Rebuild in-place must delete historical empty thread rows (no manual DELETE) and match live summaries
    Repo.query!(
      """
      INSERT INTO salix_conversation_threads
        (group_id, conversation_id, root_message_id, root_seq, root_actor_type,
         root_created_at, reply_count, last_reply_seq, last_reply_message_id,
         last_reply_at, participants, has_pending_card)
      VALUES ($1, $2, $3, $4, 'agent', now(), 1, $5, $6, now(), '[]'::jsonb, false)
      ON CONFLICT DO NOTHING
      """,
      [
        ctx.group_id,
        ctx.conversation_id,
        q_indep["message_id"],
        q_indep["seq"],
        ans_indep["seq"],
        ans_indep["message_id"]
      ]
    )

    assert {:ok, %{"reply_count" => 1}} =
             ConversationThreads.get_summary(ctx.scope, q_indep["message_id"])

    # Thread with two open questions Q_a (root) and Q_b (reply): silent answer to Q_a must NOT clear has_pending_card while Q_b is open
    q_multi_a =
      append_msg!(ctx, %{
        "actor_type" => "agent",
        "agent_id" => "agt_router",
        "content" => [
          %{
            "type" => "question",
            "prompt" => "Multi A?",
            "choices" => [%{"id" => "c1", "label" => "A"}]
          }
        ]
      })

    q_multi_b =
      append_msg!(ctx, %{
        "actor_type" => "agent",
        "agent_id" => "agt_router",
        "reply_to_message_id" => q_multi_a["message_id"],
        "thread_root_message_id" => q_multi_a["message_id"],
        "content" => [
          %{
            "type" => "question",
            "prompt" => "Multi B?",
            "choices" => [%{"id" => "c1", "label" => "B"}]
          }
        ]
      })

    append_msg!(ctx, %{
      "actor_type" => "user",
      "user_id" => user_id,
      "client_request_id" => "sf-card-sync:" <> q_multi_a["message_id"],
      "request_identity" => "client_request:sf-card-sync:" <> q_multi_a["message_id"],
      "reply_to_message_id" => q_multi_a["message_id"],
      "thread_root_message_id" => q_multi_a["message_id"],
      "content" => [
        %{
          "type" => "question_answer",
          "question_message_id" => q_multi_a["message_id"],
          "choice_ids" => ["c1"]
        }
      ]
    })

    {:ok, sum_multi_live} = ConversationThreads.get_summary(ctx.scope, q_multi_a["message_id"])
    assert sum_multi_live["has_pending_card"] == true

    Repo.query!(
      "UPDATE salix_conversation_messages SET thread_root_message_id = NULL WHERE group_id = $1 AND conversation_id = $2",
      [ctx.group_id, ctx.conversation_id]
    )

    Repo.query!(
      "UPDATE salix_conversations SET threads_indexed = false WHERE group_id = $1 AND conversation_id = $2",
      [ctx.group_id, ctx.conversation_id]
    )

    assert {:ok, %{done: true}} =
             ConversationServer.backfill_thread_projection(
               ctx.group_id,
               ctx.conversation_id,
               0,
               200
             )

    assert {:ok, nil} = ConversationThreads.get_summary(ctx.scope, q_indep["message_id"])
    {:ok, sum_rebuilt} = ConversationThreads.get_summary(ctx.scope, q_pending["message_id"])
    assert sum_rebuilt["reply_count"] == 1
    assert sum_rebuilt["has_pending_card"] == false
    {:ok, sum_multi_rebuilt} = ConversationThreads.get_summary(ctx.scope, q_multi_a["message_id"])
    assert sum_multi_rebuilt["has_pending_card"] == true

    # Answering Q_b silently now clears has_pending_card to false
    append_msg!(ctx, %{
      "actor_type" => "user",
      "user_id" => user_id,
      "client_request_id" => "sf-card-sync:" <> q_multi_b["message_id"],
      "request_identity" => "client_request:sf-card-sync:" <> q_multi_b["message_id"],
      "reply_to_message_id" => q_multi_b["message_id"],
      "thread_root_message_id" => q_multi_a["message_id"],
      "content" => [
        %{
          "type" => "question_answer",
          "question_message_id" => q_multi_b["message_id"],
          "choice_ids" => ["c1"]
        }
      ]
    })

    {:ok, sum_multi_done} = ConversationThreads.get_summary(ctx.scope, q_multi_a["message_id"])
    assert sum_multi_done["has_pending_card"] == false

    # 3. P2 #2: Step 1 hits canonical request_identity even after 55 replies (past Step 2 LIMIT 50)
    q_late =
      append_msg!(ctx, %{
        "actor_type" => "agent",
        "agent_id" => "agt_router",
        "content" => [
          %{
            "type" => "question",
            "prompt" => "Late answer?",
            "choices" => [%{"id" => "c1", "label" => "Yes"}]
          }
        ]
      })

    for i <- 1..55 do
      append_msg!(ctx, %{
        "actor_type" => "agent",
        "agent_id" => "agt_router",
        "reply_to_message_id" => q_late["message_id"],
        "thread_root_message_id" => q_late["message_id"],
        "content" => [%{"type" => "text", "text" => "chatter #{i}"}]
      })
    end

    ans_late =
      append_msg!(ctx, %{
        "actor_type" => "user",
        "user_id" => user_id,
        "client_request_id" => "question-answer:" <> q_late["message_id"],
        "request_identity" => "client_request:question-answer:" <> q_late["message_id"],
        "reply_to_message_id" => q_late["message_id"],
        "thread_root_message_id" => q_late["message_id"],
        "content" => [
          %{"type" => "text", "text" => "Yes"},
          %{
            "type" => "question_answer",
            "question_message_id" => q_late["message_id"],
            "choice_ids" => ["c1"]
          }
        ]
      })

    {:ok, late_deciders} =
      ConversationPGStore.question_deciders_for_roots(ctx.scope, [q_late["message_id"]])

    assert Enum.map(late_deciders, & &1["message_id"]) == [ans_late["message_id"]]

    # 4. P1 #4: Long thread (>50 replies) root card answered at reply #1 -> tail page includes question_answers sidecar
    q_long =
      append_msg!(ctx, %{
        "actor_type" => "agent",
        "agent_id" => "agt_router",
        "content" => [
          %{
            "type" => "question",
            "prompt" => "Long thread question?",
            "choices" => [%{"id" => "c1", "label" => "Go"}]
          }
        ]
      })

    ans_long =
      append_msg!(ctx, %{
        "actor_type" => "user",
        "user_id" => user_id,
        "client_request_id" => "question-answer:" <> q_long["message_id"],
        "request_identity" => "client_request:question-answer:" <> q_long["message_id"],
        "reply_to_message_id" => q_long["message_id"],
        "thread_root_message_id" => q_long["message_id"],
        "content" => [
          %{"type" => "text", "text" => "Go"},
          %{
            "type" => "question_answer",
            "question_message_id" => q_long["message_id"],
            "choice_ids" => ["c1"]
          }
        ]
      })

    for i <- 1..55 do
      append_msg!(ctx, %{
        "actor_type" => "agent",
        "agent_id" => "agt_router",
        "reply_to_message_id" => q_long["message_id"],
        "thread_root_message_id" => q_long["message_id"],
        "content" => [%{"type" => "text", "text" => "follow-up #{i}"}]
      })
    end

    # Even when the tail page contains an ordinary user direct reply to root, off-page explicit answer ans_long is still returned
    append_msg!(ctx, %{
      "actor_type" => "user",
      "user_id" => user_id,
      "reply_to_message_id" => q_long["message_id"],
      "thread_root_message_id" => q_long["message_id"],
      "content" => [%{"type" => "text", "text" => "Thanks for the follow-ups"}]
    })

    {:ok, tail_thread} =
      Conversations.get_group_conversation_thread_messages(
        ctx.group_id,
        ctx.conversation_id,
        q_long["message_id"],
        limit: 50
      )

    refute Enum.any?(tail_thread["messages"], &(&1["message_id"] == ans_long["message_id"]))

    assert Enum.map(tail_thread["question_answers"], & &1["message_id"]) == [
             ans_long["message_id"]
           ]

    # When answer IS already in the page (short thread q1), question_answers is omitted (zero extra query)
    {:ok, short_thread} =
      Conversations.get_group_conversation_thread_messages(
        ctx.group_id,
        ctx.conversation_id,
        q1["message_id"],
        limit: 50
      )

    assert Enum.any?(short_thread["messages"], &(&1["message_id"] == ans1["message_id"]))
    refute Map.has_key?(short_thread, "question_answers")

    # 5. Large offline span (>200 folded agent replies before standard user answer): after_seq catch-up still returns A207
    q_gap =
      append_msg!(ctx, %{
        "actor_type" => "agent",
        "agent_id" => "agt_router",
        "content" => [
          %{
            "type" => "question",
            "prompt" => "Large offline gap?",
            "choices" => [%{"id" => "c1", "label" => "OK"}]
          }
        ]
      })

    for i <- 1..205 do
      append_msg!(ctx, %{
        "actor_type" => "agent",
        "agent_id" => "agt_router",
        "reply_to_message_id" => q_gap["message_id"],
        "thread_root_message_id" => q_gap["message_id"],
        "content" => [%{"type" => "text", "text" => "gap chatter #{i}"}]
      })
    end

    ans_gap =
      append_msg!(ctx, %{
        "actor_type" => "user",
        "user_id" => user_id,
        "client_request_id" => "question-answer:" <> q_gap["message_id"],
        "request_identity" => "client_request:question-answer:" <> q_gap["message_id"],
        "reply_to_message_id" => q_gap["message_id"],
        "thread_root_message_id" => q_gap["message_id"],
        "content" => [
          %{"type" => "text", "text" => "OK"},
          %{
            "type" => "question_answer",
            "question_message_id" => q_gap["message_id"],
            "choice_ids" => ["c1"]
          }
        ]
      })

    {:ok, gap_only} =
      Conversations.list_group_conversation_message_page(
        ctx.group_id,
        ctx.conversation_id,
        scope: "main",
        after_seq: q_gap["seq"],
        open_question_ids: [q_gap["message_id"]]
      )

    assert gap_only["messages"] == []
    assert Enum.map(gap_only["question_answers"], & &1["message_id"]) == [ans_gap["message_id"]]

    new_root =
      append_msg!(ctx, %{
        "actor_type" => "agent",
        "agent_id" => "agt_router",
        "content" => [%{"type" => "text", "text" => "Post-gap root"}]
      })

    {:ok, gap_with_root} =
      Conversations.list_group_conversation_message_page(
        ctx.group_id,
        ctx.conversation_id,
        scope: "main",
        after_seq: q_gap["seq"],
        open_question_ids: [q_gap["message_id"]]
      )

    assert Enum.map(gap_with_root["messages"], & &1["message_id"]) == [new_root["message_id"]]

    assert Enum.map(gap_with_root["question_answers"], & &1["message_id"]) == [
             ans_gap["message_id"]
           ]
  end

  test "normal Q1 + normal Q2: explicit text answer to Q1 keeps has_pending_card true live and rebuilt; >100 replies with open Q2 at #105 stays true on silent Q1 answer" do
    ctx = setup_user_chat()
    user_id = "usr_1"

    # 1. Normal Q1 (root) + normal Q2 (reply) -> visible explicit text answer to Q1 keeps has_pending_card true
    q1 =
      append_msg!(ctx, %{
        "actor_type" => "agent",
        "agent_id" => "agt_router",
        "content" => [
          %{
            "type" => "question",
            "prompt" => "First question?",
            "choices" => [%{"id" => "c1", "label" => "One"}]
          }
        ]
      })

    q2 =
      append_msg!(ctx, %{
        "actor_type" => "agent",
        "agent_id" => "agt_router",
        "reply_to_message_id" => q1["message_id"],
        "thread_root_message_id" => q1["message_id"],
        "content" => [
          %{
            "type" => "question",
            "prompt" => "Second question?",
            "choices" => [%{"id" => "c1", "label" => "Two"}]
          }
        ]
      })

    append_msg!(ctx, %{
      "actor_type" => "user",
      "user_id" => user_id,
      "client_request_id" => "question-answer:" <> q1["message_id"],
      "request_identity" => "client_request:question-answer:" <> q1["message_id"],
      "reply_to_message_id" => q1["message_id"],
      "thread_root_message_id" => q1["message_id"],
      "content" => [
        %{"type" => "text", "text" => "One"},
        %{
          "type" => "question_answer",
          "question_message_id" => q1["message_id"],
          "choice_ids" => ["c1"]
        }
      ]
    })

    {:ok, live_after_q1} = ConversationThreads.get_summary(ctx.scope, q1["message_id"])
    assert live_after_q1["has_pending_card"] == true

    # Rebuild must agree: has_pending_card == true
    Repo.query!(
      "UPDATE salix_conversation_messages SET thread_root_message_id = NULL WHERE group_id = $1 AND conversation_id = $2",
      [ctx.group_id, ctx.conversation_id]
    )

    Repo.query!(
      "UPDATE salix_conversations SET threads_indexed = false WHERE group_id = $1 AND conversation_id = $2",
      [ctx.group_id, ctx.conversation_id]
    )

    assert {:ok, %{done: true}} =
             ConversationServer.backfill_thread_projection(
               ctx.group_id,
               ctx.conversation_id,
               0,
               200
             )

    {:ok, rebuilt_after_q1} = ConversationThreads.get_summary(ctx.scope, q1["message_id"])
    assert rebuilt_after_q1["has_pending_card"] == true

    # Answering Q2 flips has_pending_card to false
    append_msg!(ctx, %{
      "actor_type" => "user",
      "user_id" => user_id,
      "client_request_id" => "question-answer:" <> q2["message_id"],
      "request_identity" => "client_request:question-answer:" <> q2["message_id"],
      "reply_to_message_id" => q2["message_id"],
      "thread_root_message_id" => q1["message_id"],
      "content" => [
        %{"type" => "text", "text" => "Two"},
        %{
          "type" => "question_answer",
          "question_message_id" => q2["message_id"],
          "choice_ids" => ["c1"]
        }
      ]
    })

    {:ok, live_after_q2} = ConversationThreads.get_summary(ctx.scope, q1["message_id"])
    assert live_after_q2["has_pending_card"] == false

    # 2. Thread with >100 hot replies and open Q2 at reply #105: silent answer to root Q1 keeps has_pending_card == true
    q_big =
      append_msg!(ctx, %{
        "actor_type" => "agent",
        "agent_id" => "agt_router",
        "content" => [
          %{
            "type" => "question",
            "prompt" => "Big thread root?",
            "choices" => [%{"id" => "c1", "label" => "Yes"}]
          }
        ]
      })

    for i <- 1..104 do
      append_msg!(ctx, %{
        "actor_type" => "agent",
        "agent_id" => "agt_router",
        "reply_to_message_id" => q_big["message_id"],
        "thread_root_message_id" => q_big["message_id"],
        "content" => [%{"type" => "text", "text" => "reply #{i}"}]
      })
    end

    _q_big_105 =
      append_msg!(ctx, %{
        "actor_type" => "agent",
        "agent_id" => "agt_router",
        "reply_to_message_id" => q_big["message_id"],
        "thread_root_message_id" => q_big["message_id"],
        "content" => [
          %{
            "type" => "question",
            "prompt" => "Question at #105?",
            "choices" => [%{"id" => "c1", "label" => "Approve"}]
          }
        ]
      })

    append_msg!(ctx, %{
      "actor_type" => "user",
      "user_id" => user_id,
      "client_request_id" => "sf-card-sync:" <> q_big["message_id"],
      "request_identity" => "client_request:sf-card-sync:" <> q_big["message_id"],
      "reply_to_message_id" => q_big["message_id"],
      "thread_root_message_id" => q_big["message_id"],
      "content" => [
        %{
          "type" => "question_answer",
          "question_message_id" => q_big["message_id"],
          "choice_ids" => ["c1"]
        }
      ]
    })

    {:ok, big_summary} = ConversationThreads.get_summary(ctx.scope, q_big["message_id"])
    assert big_summary["has_pending_card"] == true
  end

  test "backfill with silent-only batch preserves existing summary and archive hydration failure aborts without deleting summary or marking threads_indexed" do
    ctx = setup_user_chat()
    user_id = "usr_1"

    root =
      append_msg!(ctx, %{
        "actor_type" => "agent",
        "agent_id" => "agt_router",
        "content" => [
          %{
            "type" => "question",
            "prompt" => "Archive failure test?",
            "choices" => [%{"id" => "c1", "label" => "OK"}]
          }
        ]
      })

    visible_reply =
      append_msg!(ctx, %{
        "actor_type" => "agent",
        "agent_id" => "agt_router",
        "reply_to_message_id" => root["message_id"],
        "thread_root_message_id" => root["message_id"],
        "content" => [%{"type" => "text", "text" => "Existing visible reply"}]
      })

    # Archive root + visible_reply so load_hydrated_threads_outside_tx must hydrate from S3 archive
    {:ok, pending_arch} = ConversationPGStore.prepare_archive(ctx.scope, visible_reply["seq"])
    {:ok, _} = ConversationPGStore.execute(pending_arch)

    silent_ans =
      append_msg!(ctx, %{
        "actor_type" => "user",
        "user_id" => user_id,
        "client_request_id" => "sf-card-sync:" <> root["message_id"],
        "request_identity" => "client_request:sf-card-sync:" <> root["message_id"],
        "reply_to_message_id" => root["message_id"],
        "thread_root_message_id" => root["message_id"],
        "content" => [
          %{
            "type" => "question_answer",
            "question_message_id" => root["message_id"],
            "choice_ids" => ["c1"]
          }
        ]
      })

    # Force only the silent answer into an unindexed backfill batch
    Repo.query!(
      "UPDATE salix_conversation_messages SET thread_root_message_id = NULL WHERE group_id = $1 AND conversation_id = $2 AND message_id = $3",
      [ctx.group_id, ctx.conversation_id, silent_ans["message_id"]]
    )

    Repo.query!(
      "UPDATE salix_conversations SET threads_indexed = false WHERE group_id = $1 AND conversation_id = $2",
      [ctx.group_id, ctx.conversation_id]
    )

    # Corrupt archive object_key to simulate transient S3 hydration failure
    %{rows: [[orig_key]]} =
      Repo.query!(
        "SELECT object_key FROM salix_conversation_archives WHERE group_id = $1 AND conversation_id = $2 LIMIT 1",
        [ctx.group_id, ctx.conversation_id]
      )

    Repo.query!(
      "UPDATE salix_conversation_archives SET object_key = 'missing/corrupt-archive-key' WHERE group_id = $1 AND conversation_id = $2",
      [ctx.group_id, ctx.conversation_id]
    )

    assert {:error, _reason} = ConversationThreads.prepare_backfill_batch(ctx.scope, 0, 100)

    assert {:error, _reason} =
             ConversationServer.backfill_thread_projection(
               ctx.group_id,
               ctx.conversation_id,
               0,
               100
             )

    # Existing summary MUST survive untouched and threads_indexed MUST remain false
    {:ok, kept_summary} = ConversationThreads.get_summary(ctx.scope, root["message_id"])
    assert kept_summary["reply_count"] == 1
    assert kept_summary["last_reply_message_id"] == visible_reply["message_id"]
    {:ok, conv_failed, _rev} = ConversationPGStore.read(ctx.scope)
    assert conv_failed["threads_indexed"] == false

    # Restore archive key -> backfill completes cleanly and preserves the existing summary
    Repo.query!(
      "UPDATE salix_conversation_archives SET object_key = $3 WHERE group_id = $1 AND conversation_id = $2",
      [ctx.group_id, ctx.conversation_id, orig_key]
    )

    assert {:ok, %{done: true}} =
             ConversationServer.backfill_thread_projection(
               ctx.group_id,
               ctx.conversation_id,
               0,
               100
             )

    {:ok, final_summary} = ConversationThreads.get_summary(ctx.scope, root["message_id"])
    assert final_summary["reply_count"] == 1
    assert final_summary["last_reply_message_id"] == visible_reply["message_id"]
    assert final_summary["has_pending_card"] == false
    {:ok, conv_done, _rev} = ConversationPGStore.read(ctx.scope)
    assert conv_done["threads_indexed"] == true
  end

  test "pending_question_state FSM: >200 replies + archived Q1/Q2 stays true on silent Q1 answer; cold-root hydration restores exact open/answered pending state" do
    ctx = setup_user_chat()
    user_id = "usr_1"

    # 1. Q1 (root) -> Q2 (open) -> 210 agent replies -> archive Q1 & Q2 -> silent answer Q1 -> has_pending_card stays true live and rebuilt
    q1 =
      append_msg!(ctx, %{
        "actor_type" => "agent",
        "agent_id" => "agt_router",
        "content" => [
          %{
            "type" => "question",
            "prompt" => "Archived Q1?",
            "choices" => [%{"id" => "c1", "label" => "One"}]
          }
        ]
      })

    q2 =
      append_msg!(ctx, %{
        "actor_type" => "agent",
        "agent_id" => "agt_router",
        "reply_to_message_id" => q1["message_id"],
        "thread_root_message_id" => q1["message_id"],
        "content" => [
          %{
            "type" => "question",
            "prompt" => "Archived Q2?",
            "choices" => [%{"id" => "c1", "label" => "Two"}]
          }
        ]
      })

    for i <- 1..210 do
      append_msg!(ctx, %{
        "actor_type" => "agent",
        "agent_id" => "agt_router",
        "reply_to_message_id" => q1["message_id"],
        "thread_root_message_id" => q1["message_id"],
        "content" => [%{"type" => "text", "text" => "long reply #{i}"}]
      })
    end

    # Archive Q1 & Q2 (payload = NULL in PG)
    {:ok, pending_arch} = ConversationPGStore.prepare_archive(ctx.scope, q2["seq"])
    {:ok, _} = ConversationPGStore.execute(pending_arch)

    append_msg!(ctx, %{
      "actor_type" => "user",
      "user_id" => user_id,
      "client_request_id" => "sf-card-sync:" <> q1["message_id"],
      "request_identity" => "client_request:sf-card-sync:" <> q1["message_id"],
      "reply_to_message_id" => q1["message_id"],
      "thread_root_message_id" => q1["message_id"],
      "content" => [
        %{
          "type" => "question_answer",
          "question_message_id" => q1["message_id"],
          "choice_ids" => ["c1"]
        }
      ]
    })

    {:ok, live_sum} = ConversationThreads.get_summary(ctx.scope, q1["message_id"])
    assert live_sum["has_pending_card"] == true

    # Rebuild agrees: has_pending_card == true
    Repo.query!(
      "UPDATE salix_conversation_messages SET thread_root_message_id = NULL WHERE group_id = $1 AND conversation_id = $2",
      [ctx.group_id, ctx.conversation_id]
    )

    Repo.query!(
      "UPDATE salix_conversations SET threads_indexed = false WHERE group_id = $1 AND conversation_id = $2",
      [ctx.group_id, ctx.conversation_id]
    )

    assert {:ok, %{done: true}} =
             ConversationServer.backfill_thread_projection(
               ctx.group_id,
               ctx.conversation_id,
               0,
               500
             )

    {:ok, rebuilt_sum} = ConversationThreads.get_summary(ctx.scope, q1["message_id"])
    assert rebuilt_sum["has_pending_card"] == true

    # 2. Cold-root hydration: archived root Q_cold_open + agent follow-up -> hydrate_cold_roots restores has_pending_card == true
    q_cold_open =
      append_msg!(ctx, %{
        "actor_type" => "agent",
        "agent_id" => "agt_router",
        "content" => [
          %{
            "type" => "question",
            "prompt" => "Cold open root?",
            "choices" => [%{"id" => "c1", "label" => "Yes"}]
          }
        ]
      })

    q_cold_answered =
      append_msg!(ctx, %{
        "actor_type" => "agent",
        "agent_id" => "agt_router",
        "content" => [
          %{
            "type" => "question",
            "prompt" => "Cold answered root?",
            "choices" => [%{"id" => "c1", "label" => "Yes"}]
          }
        ]
      })

    # Silently answer q_cold_answered BEFORE archiving and BEFORE first visible reply
    append_msg!(ctx, %{
      "actor_type" => "user",
      "user_id" => user_id,
      "client_request_id" => "sf-card-sync:" <> q_cold_answered["message_id"],
      "request_identity" => "client_request:sf-card-sync:" <> q_cold_answered["message_id"],
      "reply_to_message_id" => q_cold_answered["message_id"],
      "thread_root_message_id" => q_cold_answered["message_id"],
      "content" => [
        %{
          "type" => "question_answer",
          "question_message_id" => q_cold_answered["message_id"],
          "choice_ids" => ["c1"]
        }
      ]
    })

    {:ok, cold_arch} = ConversationPGStore.prepare_archive(ctx.scope, q_cold_answered["seq"])
    {:ok, _} = ConversationPGStore.execute(cold_arch)

    for cold_root <- [q_cold_open, q_cold_answered] do
      append_msg!(ctx, %{
        "actor_type" => "agent",
        "agent_id" => "agt_router",
        "reply_to_message_id" => cold_root["message_id"],
        "thread_root_message_id" => cold_root["message_id"],
        "content" => [%{"type" => "text", "text" => "Agent follow-up on cold root"}]
      })
    end

    assert {:ok, %{hydrated: 2}} = ConversationThreads.hydrate_cold_roots(ctx.scope, 20)

    {:ok, open_cold_sum} = ConversationThreads.get_summary(ctx.scope, q_cold_open["message_id"])
    assert open_cold_sum["has_pending_card"] == true

    {:ok, answered_cold_sum} =
      ConversationThreads.get_summary(ctx.scope, q_cold_answered["message_id"])

    assert answered_cold_sum["has_pending_card"] == false
  end

  test "question deciders projection: hits ordinary direct reply after 55 agent replies, keeps earliest custom explicit answer over later canonical answer, and uses PK index" do
    ctx = setup_user_chat()
    user_id = "usr_1"

    # 1. Q + 55 agent replies + 56th ordinary direct reply R56 -> exact O(1) hit
    q_dir =
      append_msg!(ctx, %{
        "actor_type" => "agent",
        "agent_id" => "agt_router",
        "content" => [
          %{
            "type" => "question",
            "prompt" => "Direct after 55?",
            "choices" => [%{"id" => "c1", "label" => "OK"}]
          }
        ]
      })

    for i <- 1..55 do
      append_msg!(ctx, %{
        "actor_type" => "agent",
        "agent_id" => "agt_router",
        "reply_to_message_id" => q_dir["message_id"],
        "thread_root_message_id" => q_dir["message_id"],
        "content" => [%{"type" => "text", "text" => "agent chatter #{i}"}]
      })
    end

    r56 =
      append_msg!(ctx, %{
        "actor_type" => "user",
        "user_id" => user_id,
        "reply_to_message_id" => q_dir["message_id"],
        "thread_root_message_id" => q_dir["message_id"],
        "content" => [%{"type" => "text", "text" => "56th ordinary direct reply"}]
      })

    {:ok, dir_deciders} =
      ConversationPGStore.question_deciders_for_roots(ctx.scope, [q_dir["message_id"]])

    assert Enum.map(dir_deciders, & &1["message_id"]) == [r56["message_id"]]

    {:ok, main_page} =
      Conversations.list_group_conversation_message_page(
        ctx.group_id,
        ctx.conversation_id,
        scope: "main"
      )

    assert Enum.any?(
             main_page["question_answers"] || [],
             &(&1["message_id"] == r56["message_id"])
           )

    # 2. Custom explicit answer A2 before canonical question-answer:Q A5 -> earliest A2 wins
    q_custom =
      append_msg!(ctx, %{
        "actor_type" => "agent",
        "agent_id" => "agt_router",
        "content" => [
          %{
            "type" => "question",
            "prompt" => "Custom first?",
            "choices" => [
              %{"id" => "c1", "label" => "First"},
              %{"id" => "c2", "label" => "Second"}
            ]
          }
        ]
      })

    a2_custom =
      append_msg!(ctx, %{
        "actor_type" => "user",
        "user_id" => user_id,
        "client_request_id" => "custom-req-1",
        "request_identity" => "client_request:custom-req-1",
        "reply_to_message_id" => q_custom["message_id"],
        "thread_root_message_id" => q_custom["message_id"],
        "content" => [
          %{"type" => "text", "text" => "First"},
          %{
            "type" => "question_answer",
            "question_message_id" => q_custom["message_id"],
            "choice_ids" => ["c1"]
          }
        ]
      })

    _a5_canonical =
      append_msg!(ctx, %{
        "actor_type" => "user",
        "user_id" => user_id,
        "client_request_id" => "question-answer:" <> q_custom["message_id"],
        "request_identity" => "client_request:question-answer:" <> q_custom["message_id"],
        "reply_to_message_id" => q_custom["message_id"],
        "thread_root_message_id" => q_custom["message_id"],
        "content" => [
          %{"type" => "text", "text" => "Second"},
          %{
            "type" => "question_answer",
            "question_message_id" => q_custom["message_id"],
            "choice_ids" => ["c2"]
          }
        ]
      })

    {:ok, custom_deciders} =
      ConversationPGStore.question_deciders_for_roots(ctx.scope, [q_custom["message_id"]])

    assert Enum.map(custom_deciders, & &1["message_id"]) == [a2_custom["message_id"]]

    # 3. Default-planner EXPLAIN (ANALYZE, BUFFERS) on the real production JOIN + LEFT JOIN + ORDER BY SQL
    #    (no enable_seqscan = off) after seeding representative multi-conversation scale + ANALYZE
    seed_now = ~U[2026-12-20 00:00:00Z]

    for c_idx <- 1..20 do
      other_conv = "cnv_plan_seed_#{c_idx}"

      Repo.query!(
        """
        INSERT INTO salix_conversations
          (group_id, conversation_id, revision, metadata, kind, updated_at,
           message_tail_seq, message_head_seq, log_start_seq, provider_status_version,
           membership_revision, threads_indexed, question_state_indexed_seq)
        VALUES ($1, $2, 1, $3, 'user_chat', $4, 110, 1, 1, 0, 0, true, 110)
        """,
        [ctx.group_id, other_conv, :erlang.term_to_binary(%{}), seed_now]
      )

      msg_rows =
        for i <- 1..110 do
          mid = "msg_seed_#{c_idx}_#{i}"

          payload =
            :erlang.term_to_binary(%{
              "message_id" => mid,
              "seq" => i,
              "actor_type" => "user",
              "content" => [%{"type" => "text", "text" => "seed #{i}"}]
            })

          {i, mid, mid, payload}
        end

      bulk_insert_messages!(ctx.group_id, other_conv, msg_rows)

      decider_rows =
        for i <- 1..110 do
          {"msg_seed_q_#{c_idx}_#{i}", "explicit", "msg_seed_#{c_idx}_#{i}", i}
        end

      ConversationThreads.upsert_question_deciders_batch!(
        ConversationPGStore.new(ctx.group_id, other_conv),
        decider_rows
      )
    end

    Repo.query!(
      "ANALYZE salix_conversation_question_deciders, salix_conversation_messages, salix_conversations",
      []
    )

    %{rows: plan_rows} =
      Repo.query!(
        """
        EXPLAIN (ANALYZE, BUFFERS)
        SELECT m.seq, m.message_id, m.request_identity, m.request_fingerprint,
               m.revision, m.payload, m.tombstone, m.archive_first_seq,
               a.last_seq, a.object_key, a.encoding,
               d.target_message_id, d.decider_kind
        FROM salix_conversation_question_deciders d
        JOIN salix_conversation_messages m
          ON m.group_id = d.group_id
         AND m.conversation_id = d.conversation_id
         AND m.seq = d.decider_seq
         AND NOT m.tombstone
        JOIN salix_conversations c
          ON c.group_id = $1 AND c.conversation_id = $2
         AND c.revision > 0 AND c.deleted_at IS NULL
        LEFT JOIN salix_conversation_archives a
          ON a.group_id = $1 AND a.conversation_id = $2
         AND a.first_seq = m.archive_first_seq
        WHERE d.group_id = $1
          AND d.conversation_id = $2
          AND d.target_message_id = ANY($3::text[])
        ORDER BY m.seq ASC
        """,
        [ctx.group_id, ctx.conversation_id, [q_dir["message_id"], q_custom["message_id"]]]
      )

    plan_text = Enum.map_join(plan_rows, "\n", &hd/1)
    assert plan_text =~ "salix_conversation_question_deciders_pkey"
  end

  test "question_state_indexed backfill repairs pre-migration threads_indexed=true conversations (archived root, mis-cleared R->Q->R, silent empty row, 56th direct reply, custom-vs-canonical) and disables LATERAL after completion" do
    ctx = setup_user_chat()
    user_id = "usr_1"

    # ① Single-card thread whose root will be archived
    q_arc =
      append_msg!(ctx, %{
        "actor_type" => "agent",
        "agent_id" => "agt_router",
        "content" => [
          %{
            "type" => "question",
            "prompt" => "Archived root card?",
            "choices" => [%{"id" => "c1", "label" => "Yes"}]
          }
        ]
      })

    _arc_followup =
      append_msg!(ctx, %{
        "actor_type" => "agent",
        "agent_id" => "agt_router",
        "reply_to_message_id" => q_arc["message_id"],
        "thread_root_message_id" => q_arc["message_id"],
        "content" => [%{"type" => "text", "text" => "Agent follow-up"}]
      })

    # Archive q_arc + followup to S3 archive
    {:ok, pending_arch} = ConversationPGStore.prepare_archive(ctx.scope, q_arc["seq"] + 1)
    {:ok, _} = ConversationPGStore.execute(pending_arch)

    # ② R -> Q -> user direct reply to R (old release falsely cleared has_pending_card = false)
    r_mis = append_msg!(ctx, %{"content" => [%{"type" => "text", "text" => "Root R"}]})

    q_mis =
      append_msg!(ctx, %{
        "actor_type" => "agent",
        "agent_id" => "agt_router",
        "reply_to_message_id" => r_mis["message_id"],
        "thread_root_message_id" => r_mis["message_id"],
        "content" => [
          %{
            "type" => "question",
            "prompt" => "Child Q?",
            "choices" => [%{"id" => "c1", "label" => "A"}]
          }
        ]
      })

    _u_reply_r =
      append_msg!(ctx, %{
        "actor_type" => "user",
        "user_id" => user_id,
        "reply_to_message_id" => r_mis["message_id"],
        "thread_root_message_id" => r_mis["message_id"],
        "content" => [%{"type" => "text", "text" => "Comment on R"}]
      })

    # ③ Old silent empty thread row (silent sf-card-sync answer only)
    q_sil =
      append_msg!(ctx, %{
        "actor_type" => "agent",
        "agent_id" => "agt_router",
        "content" => [
          %{
            "type" => "question",
            "prompt" => "Silent empty row?",
            "choices" => [%{"id" => "c1", "label" => "Done"}]
          }
        ]
      })

    sil_ans =
      append_msg!(ctx, %{
        "actor_type" => "user",
        "user_id" => user_id,
        "client_request_id" => "sf-card-sync:" <> q_sil["message_id"],
        "request_identity" => "client_request:sf-card-sync:" <> q_sil["message_id"],
        "reply_to_message_id" => q_sil["message_id"],
        "thread_root_message_id" => q_sil["message_id"],
        "content" => [
          %{
            "type" => "question_answer",
            "question_message_id" => q_sil["message_id"],
            "choice_ids" => ["c1"]
          }
        ]
      })

    # ④ 56th ordinary direct reply
    q_56 =
      append_msg!(ctx, %{
        "actor_type" => "agent",
        "agent_id" => "agt_router",
        "content" => [
          %{
            "type" => "question",
            "prompt" => "56th reply card?",
            "choices" => [%{"id" => "c1", "label" => "Yes"}]
          }
        ]
      })

    for i <- 1..55 do
      append_msg!(ctx, %{
        "actor_type" => "agent",
        "agent_id" => "agt_router",
        "reply_to_message_id" => q_56["message_id"],
        "thread_root_message_id" => q_56["message_id"],
        "content" => [%{"type" => "text", "text" => "Legacy agent #{i}"}]
      })
    end

    r56 =
      append_msg!(ctx, %{
        "actor_type" => "user",
        "user_id" => user_id,
        "reply_to_message_id" => q_56["message_id"],
        "thread_root_message_id" => q_56["message_id"],
        "content" => [%{"type" => "text", "text" => "Direct reply 56"}]
      })

    # ⑤ Legacy custom first answer A (before migration) + later canonical answer B (after migration)
    q_dual =
      append_msg!(ctx, %{
        "actor_type" => "agent",
        "agent_id" => "agt_router",
        "content" => [
          %{
            "type" => "question",
            "prompt" => "Dual answer?",
            "choices" => [
              %{"id" => "c1", "label" => "First"},
              %{"id" => "c2", "label" => "Second"}
            ]
          }
        ]
      })

    a_custom =
      append_msg!(ctx, %{
        "actor_type" => "user",
        "user_id" => user_id,
        "client_request_id" => "legacy-custom-ans",
        "reply_to_message_id" => q_dual["message_id"],
        "thread_root_message_id" => q_dual["message_id"],
        "content" => [
          %{"type" => "text", "text" => "First"},
          %{
            "type" => "question_answer",
            "question_message_id" => q_dual["message_id"],
            "choice_ids" => ["c1"]
          }
        ]
      })

    # Simulate exact pre-migration legacy DB state:
    # - threads_indexed = true, question_state_indexed_seq = 0 (not yet caught up)
    # - thread_root_message_id intact
    # - salix_conversation_question_deciders empty
    # - pending_question_state = NULL on all threads
    # - r_mis falsely cleared to has_pending_card = false
    # - q_sil has a stale empty thread row from old release
    Repo.query!(
      "DELETE FROM salix_conversation_question_deciders WHERE group_id = $1 AND conversation_id = $2",
      [ctx.group_id, ctx.conversation_id]
    )

    Repo.query!(
      "UPDATE salix_conversation_threads SET pending_question_state = NULL WHERE group_id = $1 AND conversation_id = $2",
      [ctx.group_id, ctx.conversation_id]
    )

    Repo.query!(
      "UPDATE salix_conversation_threads SET has_pending_card = false WHERE group_id = $1 AND conversation_id = $2 AND root_message_id = $3",
      [ctx.group_id, ctx.conversation_id, r_mis["message_id"]]
    )

    now = ~U[2026-12-20 00:00:00Z]

    Repo.query!(
      """
      INSERT INTO salix_conversation_threads
        (group_id, conversation_id, root_message_id, root_seq, root_actor_type, root_created_at,
         reply_count, last_reply_seq, last_reply_message_id, last_reply_at, has_pending_card, pending_question_state)
      VALUES ($1, $2, $3, $4, 'agent', $5, 1, $6, $7, $5, false, NULL)
      ON CONFLICT (group_id, conversation_id, root_message_id) DO NOTHING
      """,
      [
        ctx.group_id,
        ctx.conversation_id,
        q_sil["message_id"],
        q_sil["seq"],
        now,
        sil_ans["seq"],
        sil_ans["message_id"]
      ]
    )

    Repo.query!(
      "UPDATE salix_conversations SET threads_indexed = true, question_state_indexed_seq = 0 WHERE group_id = $1 AND conversation_id = $2",
      [ctx.group_id, ctx.conversation_id]
    )

    # Post-migration canonical answer B arrives BEFORE backfill completes
    _b_canonical =
      append_msg!(ctx, %{
        "actor_type" => "user",
        "user_id" => user_id,
        "client_request_id" => "question-answer:" <> q_dual["message_id"],
        "request_identity" => "client_request:question-answer:" <> q_dual["message_id"],
        "reply_to_message_id" => q_dual["message_id"],
        "thread_root_message_id" => q_dual["message_id"],
        "content" => [
          %{"type" => "text", "text" => "Second"},
          %{
            "type" => "question_answer",
            "question_message_id" => q_dual["message_id"],
            "choice_ids" => ["c2"]
          }
        ]
      })

    # Before backfill completes (question_state_indexed_seq < message_tail_seq):
    # scope=main falls back to applied_scope: "all", threads_indexed: false, and never leaks wrong option B!
    {:ok, pre_page} =
      Conversations.list_group_conversation_message_page(
        ctx.group_id,
        ctx.conversation_id,
        scope: "main",
        limit: 50
      )

    assert pre_page["applied_scope"] == "all"
    assert pre_page["threads_indexed"] == false
    refute Map.has_key?(pre_page, "question_answers")

    # ⑥ Drive ConversationThreadsBackfillWorker.sweep/1 until question_state_complete?
    {_final_state, sweeps} =
      Enum.reduce_while(
        1..20,
        {%{after_key: nil, qstate_after_key: nil, cursors: %{}, cold_after_key: nil}, 0},
        fn _, {st, n} ->
          {:ok, next_st, _res} = ConversationThreadsBackfillWorker.sweep(st)
          {:ok, rec, _rev} = ConversationPGStore.read(ctx.scope)

          if ConversationPGStore.question_state_complete?(rec) do
            {:halt, {next_st, n + 1}}
          else
            {:cont, {next_st, n + 1}}
          end
        end
      )

    assert sweeps >= 1
    {:ok, rec_after, _rev} = ConversationPGStore.read(ctx.scope)
    assert rec_after["threads_indexed"] == true
    assert rec_after["question_state_indexed_seq"] == rec_after["message_tail_seq"]
    refute Map.has_key?(rec_after, "question_state_backfill_seq")

    # Staging table must be cleared upon atomic publish
    assert %{rows: [[0]]} =
             Repo.query!(
               "SELECT COUNT(*) FROM salix_conversation_thread_backfill WHERE group_id = $1 AND conversation_id = $2",
               [ctx.group_id, ctx.conversation_id]
             )

    # Verify ① archived-root thread now has non-nil pending_question_state and clears to false on answer
    {:ok, arc_sum_before} = ConversationThreads.get_summary(ctx.scope, q_arc["message_id"])
    assert arc_sum_before["has_pending_card"] == true

    _ans_arc =
      append_msg!(ctx, %{
        "actor_type" => "user",
        "user_id" => user_id,
        "client_request_id" => "sf-card-sync:" <> q_arc["message_id"],
        "request_identity" => "client_request:sf-card-sync:" <> q_arc["message_id"],
        "reply_to_message_id" => q_arc["message_id"],
        "thread_root_message_id" => q_arc["message_id"],
        "content" => [
          %{
            "type" => "question_answer",
            "question_message_id" => q_arc["message_id"],
            "choice_ids" => ["c1"]
          }
        ]
      })

    {:ok, arc_sum_after} = ConversationThreads.get_summary(ctx.scope, q_arc["message_id"])
    assert arc_sum_after["has_pending_card"] == false

    # Verify ② mis-cleared R -> Q -> reply-to-R restored to has_pending_card == true
    {:ok, mis_sum} = ConversationThreads.get_summary(ctx.scope, r_mis["message_id"])
    assert mis_sum["has_pending_card"] == true
    assert is_binary(q_mis["message_id"])

    # Verify ③ old silent empty thread row was deleted in place
    assert {:ok, nil} = ConversationThreads.get_summary(ctx.scope, q_sil["message_id"])

    # Verify ④ & ⑤ PK-only question_deciders_for_roots/2 returns r56 and earliest custom a_custom
    {:ok, post_deciders} =
      ConversationPGStore.question_deciders_for_roots(ctx.scope, [
        q_56["message_id"],
        q_dual["message_id"]
      ])

    assert Enum.map(post_deciders, & &1["message_id"]) == [
             r56["message_id"],
             a_custom["message_id"]
           ]

    # ⑦ Verify PK-only question_deciders_for_roots/2 NEVER falls back to LATERAL
    q_unanswered =
      append_msg!(ctx, %{
        "actor_type" => "agent",
        "agent_id" => "agt_router",
        "content" => [
          %{
            "type" => "question",
            "prompt" => "No LATERAL test?",
            "choices" => [%{"id" => "c1", "label" => "Yes"}]
          }
        ]
      })

    ghost_seq = q_unanswered["seq"] + 1
    ghost_mid = "msg_ghost_lateral_only"

    ghost_payload =
      :erlang.term_to_binary(%{
        "message_id" => ghost_mid,
        "seq" => ghost_seq,
        "actor_type" => "user",
        "user_id" => user_id,
        "reply_to_message_id" => q_unanswered["message_id"],
        "thread_root_message_id" => q_unanswered["message_id"],
        "content" => [%{"type" => "text", "text" => "Only discoverable via LATERAL"}]
      })

    bulk_insert_messages!(ctx.group_id, ctx.conversation_id, [
      {ghost_seq, ghost_mid, q_unanswered["message_id"], ghost_payload}
    ])

    assert {:ok, []} =
             ConversationPGStore.question_deciders_for_roots(ctx.scope, [
               q_unanswered["message_id"]
             ])
  end

  test "P1 #1/#2/#3: pre-backfill gating, rolling-deploy old-pod gap self-healing, multi-batch O(batch_size) single-pass backfill, and empty-queue default EXPLAIN" do
    user_id = "usr_1"

    # === 1. P1 #1: Q -> 55 agent replies -> custom A(c1) -> 55 agent replies -> post-migration B(c2) ===
    ctx1 = setup_user_chat()

    q1 =
      append_msg!(ctx1, %{
        "actor_type" => "agent",
        "agent_id" => "agt_router",
        "content" => [
          %{
            "type" => "question",
            "prompt" => "Deep custom answer?",
            "choices" => [
              %{"id" => "c1", "label" => "First"},
              %{"id" => "c2", "label" => "Second"}
            ]
          }
        ]
      })

    for i <- 1..55 do
      append_msg!(ctx1, %{
        "actor_type" => "agent",
        "agent_id" => "agt_router",
        "reply_to_message_id" => q1["message_id"],
        "thread_root_message_id" => q1["message_id"],
        "content" => [%{"type" => "text", "text" => "Before A #{i}"}]
      })
    end

    a_c1 =
      append_msg!(ctx1, %{
        "actor_type" => "user",
        "user_id" => user_id,
        "client_request_id" => "legacy-deep-custom",
        "reply_to_message_id" => q1["message_id"],
        "thread_root_message_id" => q1["message_id"],
        "content" => [
          %{"type" => "text", "text" => "First"},
          %{
            "type" => "question_answer",
            "question_message_id" => q1["message_id"],
            "choice_ids" => ["c1"]
          }
        ]
      })

    for i <- 1..55 do
      append_msg!(ctx1, %{
        "actor_type" => "agent",
        "agent_id" => "agt_router",
        "reply_to_message_id" => q1["message_id"],
        "thread_root_message_id" => q1["message_id"],
        "content" => [%{"type" => "text", "text" => "After A #{i}"}]
      })
    end

    # Reset to pre-migration state (question_state_indexed_seq = 0, empty deciders)
    Repo.query!(
      "DELETE FROM salix_conversation_question_deciders WHERE group_id = $1 AND conversation_id = $2",
      [ctx1.group_id, ctx1.conversation_id]
    )

    Repo.query!(
      "UPDATE salix_conversations SET question_state_indexed_seq = 0 WHERE group_id = $1 AND conversation_id = $2",
      [ctx1.group_id, ctx1.conversation_id]
    )

    # Post-migration canonical answer B(c2) arrives before backfill
    _b_c2 =
      append_msg!(ctx1, %{
        "actor_type" => "user",
        "user_id" => user_id,
        "client_request_id" => "question-answer:" <> q1["message_id"],
        "request_identity" => "client_request:question-answer:" <> q1["message_id"],
        "reply_to_message_id" => q1["message_id"],
        "thread_root_message_id" => q1["message_id"],
        "content" => [
          %{"type" => "text", "text" => "Second"},
          %{
            "type" => "question_answer",
            "question_message_id" => q1["message_id"],
            "choice_ids" => ["c2"]
          }
        ]
      })

    # Before backfill: scope=main falls back to all (no wrong B), long thread returns 503 :question_state_indexing
    {:ok, pre_main} =
      Conversations.list_group_conversation_message_page(
        ctx1.group_id,
        ctx1.conversation_id,
        scope: "main",
        limit: 50
      )

    assert pre_main["applied_scope"] == "all"
    assert pre_main["threads_indexed"] == false
    refute Map.has_key?(pre_main, "question_answers")

    assert {:error, :question_state_indexing} =
             Conversations.get_group_conversation_thread_messages(
               ctx1.group_id,
               ctx1.conversation_id,
               q1["message_id"],
               limit: 50
             )

    # Backfill completes -> both scope=main and long thread return A(c1)
    Enum.reduce_while(
      1..10,
      %{after_key: nil, qstate_after_key: nil, cursors: %{}, cold_after_key: nil},
      fn _, st ->
        {:ok, next_st, _} = ConversationThreadsBackfillWorker.sweep(st)
        {:ok, rec, _} = ConversationPGStore.read(ctx1.scope)

        if ConversationPGStore.question_state_complete?(rec),
          do: {:halt, next_st},
          else: {:cont, next_st}
      end
    )

    {:ok, post_main} =
      Conversations.list_group_conversation_message_page(
        ctx1.group_id,
        ctx1.conversation_id,
        scope: "main",
        limit: 50
      )

    assert post_main["applied_scope"] == "main"
    assert Enum.map(post_main["question_answers"], & &1["message_id"]) == [a_c1["message_id"]]

    {:ok, post_thread} =
      Conversations.get_group_conversation_thread_messages(
        ctx1.group_id,
        ctx1.conversation_id,
        q1["message_id"],
        limit: 50
      )

    assert Enum.map(post_thread["question_answers"], & &1["message_id"]) == [a_c1["message_id"]]

    # === 2. P1 #2: Rolling-deploy old-pod write gap detection & self-healing ===
    ctx2 = setup_user_chat()

    q2 =
      append_msg!(ctx2, %{
        "actor_type" => "agent",
        "agent_id" => "agt_router",
        "content" => [
          %{
            "type" => "question",
            "prompt" => "Rolling deploy?",
            "choices" => [%{"id" => "c1", "label" => "OK"}]
          }
        ]
      })

    {:ok, rec2_before, _} = ConversationPGStore.read(ctx2.scope)
    assert rec2_before["question_state_indexed_seq"] == q2["seq"]

    # Simulate old pod appending an answer: writes message + advances message_tail_seq,
    # does NOT advance question_state_indexed_seq and does NOT write question_deciders
    old_pod_seq = q2["seq"] + 1
    old_pod_mid = "msg_old_pod_ans"

    old_pod_payload =
      :erlang.term_to_binary(%{
        "message_id" => old_pod_mid,
        "seq" => old_pod_seq,
        "actor_type" => "user",
        "user_id" => user_id,
        "client_request_id" => "question-answer:" <> q2["message_id"],
        "reply_to_message_id" => q2["message_id"],
        "thread_root_message_id" => q2["message_id"],
        "content" => [
          %{"type" => "text", "text" => "OK"},
          %{
            "type" => "question_answer",
            "question_message_id" => q2["message_id"],
            "choice_ids" => ["c1"]
          }
        ]
      })

    bulk_insert_messages!(ctx2.group_id, ctx2.conversation_id, [
      {old_pod_seq, old_pod_mid, q2["message_id"], old_pod_payload}
    ])

    Repo.query!(
      "UPDATE salix_conversations SET message_tail_seq = $3 WHERE group_id = $1 AND conversation_id = $2",
      [ctx2.group_id, ctx2.conversation_id, old_pod_seq]
    )

    # New pod appends another message -> question_state_indexed_seq MUST NOT jump over the gap!
    _new_pod_msg = append_msg!(ctx2, %{"content" => [%{"type" => "text", "text" => "New pod"}]})
    {:ok, rec2_gap, _} = ConversationPGStore.read(ctx2.scope)
    assert rec2_gap["question_state_indexed_seq"] == q2["seq"]
    assert rec2_gap["question_state_indexed_seq"] < rec2_gap["message_tail_seq"]

    # Discovered by question_state_backfill_work_page and read degrades to applied_scope: "all"
    {:ok, %{rows: work_rows}} = ConversationPGStore.question_state_backfill_work_page(nil, 100)
    assert [ctx2.group_id, ctx2.conversation_id] in work_rows

    {:ok, gap_page} =
      Conversations.list_group_conversation_message_page(
        ctx2.group_id,
        ctx2.conversation_id,
        scope: "main",
        limit: 50
      )

    assert gap_page["applied_scope"] == "all"

    # Worker sweeps heal the gap completely (fold -> publish -> cleanup)
    Enum.reduce_while(1..5, nil, fn _, st ->
      {:ok, next_st, _res} =
        if st,
          do: ConversationThreadsBackfillWorker.sweep(st),
          else: ConversationThreadsBackfillWorker.sweep()

      {:ok, rec, _} = ConversationPGStore.read(ctx2.scope)

      if rec["question_state_indexed_seq"] == rec["message_tail_seq"],
        do: {:halt, :ok},
        else: {:cont, next_st}
    end)

    {:ok, rec2_healed, _} = ConversationPGStore.read(ctx2.scope)
    assert rec2_healed["question_state_indexed_seq"] == rec2_healed["message_tail_seq"]

    {:ok, healed_page} =
      Conversations.list_group_conversation_message_page(
        ctx2.group_id,
        ctx2.conversation_id,
        scope: "main",
        limit: 50
      )

    assert healed_page["applied_scope"] == "main"
    assert Enum.map(healed_page["question_answers"], & &1["message_id"]) == [old_pod_mid]

    # === 3. P1 #3: >220 msgs multi-batch cursor/resume/no-skip + 250-msg single-thread O(batch_size) ===
    ctx3 = setup_user_chat()

    q3 =
      append_msg!(ctx3, %{
        "actor_type" => "agent",
        "agent_id" => "agt_router",
        "content" => [
          %{
            "type" => "question",
            "prompt" => "Long 250 thread?",
            "choices" => [%{"id" => "c1", "label" => "Yes"}]
          }
        ]
      })

    rows250 =
      for seq <- 2..250 do
        mid = SalixStore.Ids.new_message_id()

        payload =
          :erlang.term_to_binary(%{
            "message_id" => mid,
            "seq" => seq,
            "actor_type" => "agent",
            "agent_id" => "agt_router",
            "reply_to_message_id" => q3["message_id"],
            "thread_root_message_id" => q3["message_id"],
            "content" => [%{"type" => "text", "text" => "Long reply #{seq}"}],
            "metadata" => %{},
            "created_at" => 1_700_000_000_000 + seq
          })

        {seq, mid, q3["message_id"], payload}
      end

    bulk_insert_messages!(ctx3.group_id, ctx3.conversation_id, rows250)

    Repo.query!(
      "UPDATE salix_conversations SET message_tail_seq = 250, question_state_indexed_seq = 0 WHERE group_id = $1 AND conversation_id = $2",
      [ctx3.group_id, ctx3.conversation_id]
    )

    # Archive first 150 messages to S3
    {:ok, arch3} = ConversationPGStore.prepare_archive(ctx3.scope, 150)
    {:ok, _} = ConversationPGStore.execute(arch3)

    # Single-batch O(batch_size) check: preparing batch at after_seq=100, limit=100 reads <= 100 messages (NOT all 250!)
    {:ok, bounded_batch} =
      ConversationThreads.prepare_question_state_backfill_batch(ctx3.scope, 100, 100)

    assert length(bounded_batch.messages) == 100
    assert map_size(bounded_batch.missing_roots) <= 1

    # Batch 1 from 0 -> done: false, persists question_state_backfill_seq = 100
    {:ok, r1} =
      ConversationServer.backfill_thread_projection(ctx3.group_id, ctx3.conversation_id, 0, 100)

    assert r1.done == false
    assert r1.after_seq == 100
    {:ok, rec3_b1, _} = ConversationPGStore.read(ctx3.scope)
    assert rec3_b1["question_state_backfill_seq"] == 100

    # Jumping ahead with after_seq = 200 (> prev_progress 100) MUST NOT mark complete
    {:ok, r_skip} =
      ConversationServer.backfill_thread_projection(ctx3.group_id, ctx3.conversation_id, 200, 100)

    assert r_skip.done == false
    {:ok, rec3_skip, _} = ConversationPGStore.read(ctx3.scope)
    assert rec3_skip["question_state_indexed_seq"] == 0
    assert rec3_skip["question_state_backfill_seq"] == 100

    # Simulate worker losing in-memory cursor and passing after_seq = 0 -> automatically resumes from 100!
    {:ok, r2} =
      ConversationServer.backfill_thread_projection(ctx3.group_id, ctx3.conversation_id, 0, 100)

    assert r2.done == false
    assert r2.after_seq == 200

    # Batch 3 finishes fold -> transitions to publish -> cleanup -> done
    {:ok, r3} =
      ConversationServer.backfill_thread_projection(ctx3.group_id, ctx3.conversation_id, 200, 100)

    assert r3.done == false
    drain_backfill!(ctx3.group_id, ctx3.conversation_id, 100)

    {:ok, rec3_done, _} = ConversationPGStore.read(ctx3.scope)
    assert rec3_done["question_state_indexed_seq"] == 250
    refute Map.has_key?(rec3_done, "question_state_backfill_seq")
    refute Map.has_key?(rec3_done, "question_state_backfill_stage")

    {:ok, sum3} = ConversationThreads.get_summary(ctx3.scope, q3["message_id"])
    assert sum3["reply_count"] == 249
    assert sum3["has_pending_card"] == true

    # === 4. P1 #3: Empty-queue default EXPLAIN (no enable_seqscan=off) on 2,000+ analyzed conversations ===
    seed_ts = ~U[2026-12-20 00:00:00Z]
    empty_meta = :erlang.term_to_binary(%{})

    for chunk <- Enum.chunk_every(1..2_100, 300) do
      vals =
        chunk
        |> Enum.with_index()
        |> Enum.map_join(",", fn {_, idx} ->
          b = idx + 4
          "($1,$#{b}::text,1,$2,'user_chat',$3,10,1,1,0,0,true,10)"
        end)

      cids = Enum.map(chunk, &"cnv_empty_q_#{&1}")

      Repo.query!(
        """
        INSERT INTO salix_conversations
          (group_id, conversation_id, revision, metadata, kind, updated_at,
           message_tail_seq, message_head_seq, log_start_seq, provider_status_version,
           membership_revision, threads_indexed, question_state_indexed_seq)
        VALUES #{vals}
        """,
        [ctx3.group_id, empty_meta, seed_ts | cids]
      )
    end

    Repo.query!("ANALYZE salix_conversations", [])

    %{rows: qstate_plan} =
      Repo.query!(
        """
        EXPLAIN (ANALYZE, BUFFERS)
        SELECT group_id, conversation_id
        FROM salix_conversations
        WHERE kind = 'user_chat' AND revision > 0 AND deleted_at IS NULL
          AND threads_indexed
          AND question_state_indexed_seq < message_tail_seq
          AND (group_id, conversation_id) > ($1, $2)
        ORDER BY group_id, conversation_id
        LIMIT $3
        """,
        ["", "", 16]
      )

    assert Enum.map_join(qstate_plan, "\n", &hd/1) =~ "salix_conversations_qstate_backfill_idx"

    %{rows: threads_plan} =
      Repo.query!(
        """
        EXPLAIN (ANALYZE, BUFFERS)
        SELECT group_id, conversation_id
        FROM salix_conversations
        WHERE kind = 'user_chat' AND revision > 0 AND deleted_at IS NULL
          AND NOT threads_indexed
          AND (group_id, conversation_id) > ($1, $2)
        ORDER BY group_id, conversation_id
        LIMIT $3
        """,
        ["", "", 16]
      )

    assert Enum.map_join(threads_plan, "\n", &hd/1) =~ "salix_conversations_threads_backfill_idx"
  end

  test "PR2 R8: P1-1 legacy payloads without thread_root_message_id (hot + S3 archived) survive Phase 1+2, and P1-3 bounded publish/cleanup handles concurrent append" do
    # === 1. P1-1: Hot + S3-archived legacy messages with NO thread_root_message_id in payload ===
    ctx = setup_user_chat(%{"threads_indexed" => false})
    root_cold = append_msg!(ctx, %{"content" => [%{"type" => "text", "text" => "cold root"}]})

    reply_cold =
      append_msg!(ctx, %{
        "actor_type" => "agent",
        "agent_id" => "agt_router",
        "reply_to_message_id" => root_cold["message_id"],
        "content" => [%{"type" => "text", "text" => "cold reply"}]
      })

    root_hot =
      append_msg!(ctx, %{
        "actor_type" => "agent",
        "agent_id" => "agt_router",
        "content" => [
          %{
            "type" => "question",
            "prompt" => "Hot Q?",
            "choices" => [%{"id" => "c1", "label" => "Yes"}]
          }
        ]
      })

    reply_hot =
      append_msg!(ctx, %{
        "actor_type" => "agent",
        "agent_id" => "agt_router",
        "reply_to_message_id" => root_hot["message_id"],
        "content" => [%{"type" => "text", "text" => "hot followup"}]
      })

    # Strip thread_root_message_id from ALL payloads (simulating pre-thread-feature legacy messages)
    for m <- [root_cold, reply_cold, root_hot, reply_hot] do
      %{rows: [[raw_bin]]} =
        Repo.query!(
          "SELECT payload FROM salix_conversation_messages WHERE group_id = $1 AND conversation_id = $2 AND message_id = $3",
          [ctx.group_id, ctx.conversation_id, m["message_id"]]
        )

      stripped = raw_bin |> :erlang.binary_to_term() |> Map.delete("thread_root_message_id")

      Repo.query!(
        "UPDATE salix_conversation_messages SET payload = $4, thread_root_message_id = NULL WHERE group_id = $1 AND conversation_id = $2 AND message_id = $3",
        [ctx.group_id, ctx.conversation_id, m["message_id"], :erlang.term_to_binary(stripped)]
      )
    end

    Repo.query!(
      "DELETE FROM salix_conversation_threads WHERE group_id = $1 AND conversation_id = $2",
      [ctx.group_id, ctx.conversation_id]
    )

    # Archive root_cold + reply_cold to S3 with stripped payloads
    {:ok, arch} = ConversationPGStore.prepare_archive(ctx.scope, 2)
    {:ok, _} = ConversationPGStore.execute(arch)

    # Before backfill complete: P2-2 gates list_threads & summaries
    {:ok, pre_list} =
      Conversations.list_group_conversation_threads(ctx.group_id, ctx.conversation_id)

    assert pre_list["data"] == []
    assert pre_list["threads_indexed"] == false

    {:ok, pre_sums} =
      Conversations.get_group_conversation_thread_summaries(
        ctx.group_id,
        ctx.conversation_id,
        [root_cold["message_id"], root_hot["message_id"]]
      )

    assert pre_sums == %{}

    # Run Phase 1 + Phase 2 to completion
    drain_backfill!(ctx.group_id, ctx.conversation_id, 2)

    {:ok, rec_done, _} = ConversationPGStore.read(ctx.scope)
    assert rec_done["threads_indexed"] == true
    assert rec_done["question_state_indexed_seq"] == 4

    # Both archived AND hot legacy threads MUST survive with exact counts and pending_card state!
    {:ok, post_list} =
      Conversations.list_group_conversation_threads(ctx.group_id, ctx.conversation_id)

    assert post_list["threads_indexed"] == true
    assert length(post_list["data"]) == 2

    by_root = Map.new(post_list["data"], &{&1["root_message_id"], &1})
    assert by_root[root_cold["message_id"]]["reply_count"] == 1
    assert by_root[root_cold["message_id"]]["has_pending_card"] == false
    assert by_root[root_hot["message_id"]]["reply_count"] == 1
    assert by_root[root_hot["message_id"]]["has_pending_card"] == true

    # === 2. P1-3: 15-thread conversation, batch_size=5 bounded publish/cleanup + concurrent append ===
    ctx2 = setup_user_chat(%{})

    roots15 =
      for i <- 1..15 do
        r = append_msg!(ctx2, %{"content" => [%{"type" => "text", "text" => "Root #{i}"}]})

        _rep =
          append_msg!(ctx2, %{
            "actor_type" => "agent",
            "agent_id" => "agt_router",
            "reply_to_message_id" => r["message_id"],
            "thread_root_message_id" => r["message_id"],
            "content" => [%{"type" => "text", "text" => "Reply #{i}"}]
          })

        r
      end

    # Insert 1 stale empty thread row and reset question_state_indexed_seq = 0
    Repo.query!(
      """
      INSERT INTO salix_conversation_threads
        (group_id, conversation_id, root_message_id, root_seq, root_actor_type, root_preview,
         root_created_at, reply_count, last_reply_seq, last_reply_message_id, last_reply_at,
         last_reply_preview, last_reply_actor_type, participants, has_pending_card, pending_question_state)
      VALUES ($1, $2, 'msg_stale_empty_r8', 1, 'user', 'stale', now(), 1, 2, 'msg_stale_rep', now(), 'stale', 'user', '[]'::jsonb, false, NULL)
      """,
      [ctx2.group_id, ctx2.conversation_id]
    )

    Repo.query!(
      "UPDATE salix_conversations SET question_state_indexed_seq = 0 WHERE group_id = $1 AND conversation_id = $2",
      [ctx2.group_id, ctx2.conversation_id]
    )

    # Fold all 30 messages with batch_size=10 until stage becomes "publish"
    Enum.reduce_while(1..10, 0, fn _, cursor ->
      {:ok, res} =
        ConversationServer.backfill_thread_projection(
          ctx2.group_id,
          ctx2.conversation_id,
          cursor,
          10
        )

      {:ok, rec, _} = ConversationPGStore.read(ctx2.scope)

      if rec["question_state_backfill_stage"] == "publish",
        do: {:halt, :ok},
        else: {:cont, res.after_seq}
    end)

    # Run publish batch 1 (batch_size=5) and count repo queries via telemetry: MUST be constant & bounded!
    query_counter = :atomics.new(1, [])
    handler_id = "r8-publish-sql-count-#{SystemsRuntime.Proc.unique_integer([:positive])}"

    :telemetry.attach(
      handler_id,
      [:salix_store, :repo, :query],
      fn _ev, _meas, _meta, counter -> :atomics.add(counter, 1, 1) end,
      query_counter
    )

    try do
      {:ok, pub1} =
        ConversationServer.backfill_thread_projection(ctx2.group_id, ctx2.conversation_id, 0, 5)

      assert pub1.done == false
      assert pub1.updated == 5
    after
      :telemetry.detach(handler_id)
    end

    # Constant SQL statements per publish batch (read + tx begin/lock/check/select/unnest-upsert/save/commit <= 12, NOT linear in 15!)
    assert :atomics.get(query_counter, 1) <= 12

    {:ok, rec_pub1, _} = ConversationPGStore.read(ctx2.scope)
    prev_pub_cursor = rec_pub1["question_state_backfill_cursor"]
    assert is_binary(prev_pub_cursor)

    # Concurrent append to root #1 DURING publish stage -> MUST stay monotonically in "publish",
    # delta-fold & republish root #1 in-place, and advance publish cursor without restarting!
    first_root = hd(roots15)

    _concurrent_rep =
      append_msg!(ctx2, %{
        "actor_type" => "agent",
        "agent_id" => "agt_router",
        "reply_to_message_id" => first_root["message_id"],
        "thread_root_message_id" => first_root["message_id"],
        "content" => [%{"type" => "text", "text" => "Concurrent reply during publish"}]
      })

    {:ok, mono_step} =
      ConversationServer.backfill_thread_projection(ctx2.group_id, ctx2.conversation_id, 0, 5)

    assert mono_step.done == false
    {:ok, rec_fb, _} = ConversationPGStore.read(ctx2.scope)
    assert rec_fb["question_state_backfill_stage"] == "publish"
    assert rec_fb["question_state_backfill_seq"] == 31
    assert rec_fb["question_state_backfill_cursor"] > prev_pub_cursor

    # Drain remaining publish -> cleanup steps with batch_size=5
    drain_backfill!(ctx2.group_id, ctx2.conversation_id, 5)

    {:ok, rec2_done, _} = ConversationPGStore.read(ctx2.scope)
    assert rec2_done["question_state_indexed_seq"] == 31
    refute Map.has_key?(rec2_done, "question_state_backfill_stage")
    refute Map.has_key?(rec2_done, "question_state_backfill_cursor")

    # Stale empty row was cleaned up and all 15 threads have exact counts (root #1 has 2 replies!)
    {:ok, list2} =
      Conversations.list_group_conversation_threads(ctx2.group_id, ctx2.conversation_id,
        limit: 50
      )

    assert length(list2["data"]) == 15
    by_root2 = Map.new(list2["data"], &{&1["root_message_id"], &1})
    refute Map.has_key?(by_root2, "msg_stale_empty_r8")
    assert by_root2[first_root["message_id"]]["reply_count"] == 2

    for r <- tl(roots15) do
      assert by_root2[r["message_id"]]["reply_count"] == 1
    end
  end

  test "PR2 R9: P1-1 monotonic active convergence + async staging prune, P1-3 PK keyset cleanup EXPLAIN, P2-2 unindexed summary/unread gating" do
    # === 1. P2-2: Unindexed conversation gates thread_summary & unread_thread_count ===
    ctx_p2 = setup_user_chat(%{})
    r_p2 = append_msg!(ctx_p2, %{"content" => [%{"type" => "text", "text" => "Unindexed root"}]})

    _rep_p2 =
      append_msg!(ctx_p2, %{
        "actor_type" => "agent",
        "agent_id" => "agt_router",
        "reply_to_message_id" => r_p2["message_id"],
        "thread_root_message_id" => r_p2["message_id"],
        "content" => [%{"type" => "text", "text" => "Unindexed reply"}]
      })

    Repo.query!(
      "UPDATE salix_conversations SET question_state_indexed_seq = 0 WHERE group_id = $1 AND conversation_id = $2",
      [ctx_p2.group_id, ctx_p2.conversation_id]
    )

    {:ok, unindexed_detail} =
      Conversations.get_group_conversation_thread_messages(
        ctx_p2.group_id,
        ctx_p2.conversation_id,
        r_p2["message_id"],
        limit: 50
      )

    assert unindexed_detail["root"]["message_id"] == r_p2["message_id"]
    assert length(unindexed_detail["messages"]) == 2
    assert unindexed_detail["thread_summary"] == nil

    assert {:ok, 0} =
             Conversations.count_group_conversation_unread_threads(
               ctx_p2.group_id,
               ctx_p2.conversation_id,
               0,
               [],
               [],
               []
             )

    drain_backfill!(ctx_p2.group_id, ctx_p2.conversation_id, 50)

    {:ok, indexed_detail} =
      Conversations.get_group_conversation_thread_messages(
        ctx_p2.group_id,
        ctx_p2.conversation_id,
        r_p2["message_id"],
        limit: 50
      )

    assert indexed_detail["thread_summary"]["root_message_id"] == r_p2["message_id"]
    assert indexed_detail["thread_summary"]["reply_count"] == 1

    assert {:ok, 1} =
             Conversations.count_group_conversation_unread_threads(
               ctx_p2.group_id,
               ctx_p2.conversation_id,
               0,
               [],
               [],
               []
             )

    # === 2. P1-1: Single active conversation with concurrent appends before EVERY worker sweep ===
    ctx = setup_user_chat(%{})

    q_root =
      append_msg!(ctx, %{
        "actor_type" => "agent",
        "agent_id" => "agt_router",
        "content" => [
          %{
            "type" => "question",
            "prompt" => "Active Q?",
            "choices" => [%{"id" => "c1", "label" => "Yes"}]
          }
        ]
      })

    other_root =
      append_msg!(ctx, %{
        "content" => [%{"type" => "text", "text" => "Other root"}]
      })

    # Seed 220 historical replies across both roots so fold spans multiple batches
    hist_rows =
      for seq <- 3..222 do
        root_id = if rem(seq, 2) == 0, do: q_root["message_id"], else: other_root["message_id"]
        mid = SalixStore.Ids.new_message_id()

        payload =
          :erlang.term_to_binary(%{
            "message_id" => mid,
            "seq" => seq,
            "actor_type" => "agent",
            "agent_id" => "agt_router",
            "reply_to_message_id" => root_id,
            "thread_root_message_id" => root_id,
            "content" => [%{"type" => "text", "text" => "Hist #{seq}"}],
            "metadata" => %{},
            "created_at" => 1_700_000_000_000 + seq
          })

        {seq, mid, root_id, payload}
      end

    bulk_insert_messages!(ctx.group_id, ctx.conversation_id, hist_rows)

    Repo.query!(
      "UPDATE salix_conversations SET message_tail_seq = 222, question_state_indexed_seq = 0 WHERE group_id = $1 AND conversation_id = $2",
      [ctx.group_id, ctx.conversation_id]
    )

    # Drive worker sweeps while appending 1 new message BEFORE EVERY sweep until ready
    {done_state, appended_q_replies, appended_other_replies} =
      Enum.reduce_while(1..20, {nil, 0, 0}, fn step, {st, q_cnt, o_cnt} ->
        {q_cnt, o_cnt} =
          case rem(step, 3) do
            1 ->
              _ =
                append_msg!(ctx, %{
                  "actor_type" => "agent",
                  "agent_id" => "agt_router",
                  "reply_to_message_id" => q_root["message_id"],
                  "thread_root_message_id" => q_root["message_id"],
                  "content" => [%{"type" => "text", "text" => "Live Q reply #{step}"}]
                })

              {q_cnt + 1, o_cnt}

            2 ->
              _ =
                append_msg!(ctx, %{
                  "actor_type" => "agent",
                  "agent_id" => "agt_router",
                  "reply_to_message_id" => other_root["message_id"],
                  "thread_root_message_id" => other_root["message_id"],
                  "content" => [%{"type" => "text", "text" => "Live other reply #{step}"}]
                })

              {q_cnt, o_cnt + 1}

            0 ->
              _ =
                append_msg!(ctx, %{"content" => [%{"type" => "text", "text" => "Main #{step}"}]})

              {q_cnt, o_cnt}
          end

        {:ok, next_st, results} =
          if st,
            do: ConversationThreadsBackfillWorker.sweep(st),
            else: ConversationThreadsBackfillWorker.sweep()

        # Worker MUST stay on 1s active interval (never sleep 60s while single conv is pending)
        assert {_tick_st, 1_000} =
                 ConversationThreadsBackfillWorker.next_tick_decision(next_st, results)

        {:ok, rec, _} = ConversationPGStore.read(ctx.scope)

        if rec["question_state_indexed_seq"] == rec["message_tail_seq"] and
             rec["question_state_indexed_seq"] > 0 do
          {:halt, {next_st, q_cnt, o_cnt}}
        else
          {:cont, {next_st, q_cnt, o_cnt}}
        end
      end)

    {:ok, rec_ready, _} = ConversationPGStore.read(ctx.scope)
    assert rec_ready["question_state_indexed_seq"] == rec_ready["message_tail_seq"]

    {:ok, sum_q} = ConversationThreads.get_summary(ctx.scope, q_root["message_id"])
    {:ok, sum_o} = ConversationThreads.get_summary(ctx.scope, other_root["message_id"])
    assert sum_q["reply_count"] == 110 + appended_q_replies
    assert sum_q["has_pending_card"] == true
    assert sum_o["reply_count"] == 110 + appended_other_replies
    assert sum_o["has_pending_card"] == false

    # Async staging prune drains salix_conversation_thread_backfill and then idles at 60_000 ms
    {_final_st, final_tick} =
      Enum.reduce_while(1..10, {done_state, 1_000}, fn _, {st, _} ->
        {:ok, next_st, results} = ConversationThreadsBackfillWorker.sweep(st)
        {_tick_st, tick} = ConversationThreadsBackfillWorker.next_tick_decision(next_st, results)

        if tick == 60_000 do
          {:halt, {next_st, tick}}
        else
          {:cont, {next_st, tick}}
        end
      end)

    assert final_tick == 60_000

    %{rows: [[remaining_staged]]} =
      Repo.query!(
        "SELECT COUNT(*) FROM salix_conversation_thread_backfill WHERE group_id = $1 AND conversation_id = $2",
        [ctx.group_id, ctx.conversation_id]
      )

    assert remaining_staged == 0

    # === 3. P1-3: Default-planner EXPLAIN on 1,100+ fresh rows + stale rows in salix_conversation_threads ===
    ctx_ex = setup_user_chat(%{})
    gen = 42
    fresh_pqs = %{"_gen" => gen, "open_independent" => [], "open_regular" => nil}
    stale_pqs = %{"_gen" => gen - 1, "open_independent" => [], "open_regular" => nil}
    now_ts = ~U[2026-12-20 00:00:00Z]

    for chunk <- Enum.chunk_every(1..1_100, 200) do
      vals =
        chunk
        |> Enum.with_index()
        |> Enum.map_join(",", fn {i, idx} ->
          b = idx * 3 + 4
          pqs_param = if rem(i, 100) == 0, do: "$3", else: "$2"

          "($1, $#{b}::text, $#{b + 1}::text, $#{b + 2}::bigint, 'user', 'r', '#{DateTime.to_iso8601(now_ts)}'::timestamptz, 1, $#{b + 2}::bigint + 1, 'm_rep', '#{DateTime.to_iso8601(now_ts)}'::timestamptz, 'rep', 'agent', '[]'::jsonb, false, #{pqs_param}::jsonb)"
        end)

      params =
        Enum.flat_map(chunk, fn i ->
          [
            ctx_ex.conversation_id,
            "msg_pk_#{String.pad_leading(Integer.to_string(i), 5, "0")}",
            i
          ]
        end)

      Repo.query!(
        """
        INSERT INTO salix_conversation_threads
          (group_id, conversation_id, root_message_id, root_seq, root_actor_type, root_preview,
           root_created_at, reply_count, last_reply_seq, last_reply_message_id, last_reply_at,
           last_reply_preview, last_reply_actor_type, participants, has_pending_card, pending_question_state)
        VALUES #{vals}
        """,
        [ctx_ex.group_id, fresh_pqs, stale_pqs | params]
      )
    end

    Repo.query!("ANALYZE salix_conversation_threads", [])

    # Default planner (NO enable_seqscan = off): PK keyset scan with zero filtered-out rows
    %{rows: explain_rows} =
      Repo.query!(
        """
        EXPLAIN (ANALYZE, BUFFERS)
        SELECT root_message_id,
               (pending_question_state IS NULL
                OR COALESCE((pending_question_state->>'_gen')::bigint, 0) <> $3) AS is_stale
        FROM salix_conversation_threads
        WHERE group_id = $1 AND conversation_id = $2 AND root_message_id > $4
        ORDER BY root_message_id ASC
        LIMIT $5
        """,
        [ctx_ex.group_id, ctx_ex.conversation_id, gen, "msg_pk_00050", 100]
      )

    plan_text = Enum.map_join(explain_rows, "\n", &hd/1)
    assert plan_text =~ "salix_conversation_threads_pkey"
    refute plan_text =~ "Rows Removed by Filter"
    assert plan_text =~ ~r/actual time=.*rows=100 /
  end

  test "PR2 R10: P1-3 prune_completed_staging_page uses PK keyset scan with zero filter-discarded rows, does not spin on unfinished rows, and prunes completed tail" do
    # Create an unfinished conversation (question_state_indexed_seq = 0 < message_tail_seq = 10)
    # and a completed conversation (threads_indexed = true, question_state_indexed_seq = 10 == message_tail_seq)
    ctx_unfin = setup_user_chat(%{})
    ctx_done = setup_user_chat(%{})
    unfin_gid = "grp_a_unfin_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    done_gid = "grp_z_done_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    seed_ts = ~U[2026-12-20 00:00:00Z]
    empty_meta = :erlang.term_to_binary(%{})

    Repo.query!(
      """
      INSERT INTO salix_conversations
        (group_id, conversation_id, revision, metadata, kind, updated_at,
         message_tail_seq, message_head_seq, log_start_seq, provider_status_version,
         membership_revision, threads_indexed, question_state_indexed_seq)
      VALUES
        ($1, $2, 1, $3, 'user_chat', $4, 10, 1, 1, 0, 0, true, 0),
        ($5, $6, 1, $3, 'user_chat', $4, 10, 1, 1, 0, 0, true, 10)
      """,
      [
        unfin_gid,
        ctx_unfin.conversation_id,
        empty_meta,
        seed_ts,
        done_gid,
        ctx_done.conversation_id
      ]
    )

    on_exit(fn ->
      Repo.query!("DELETE FROM salix_conversations WHERE group_id IN ($1, $2)", [
        unfin_gid,
        done_gid
      ])
    end)

    # Seed 1,500 unfinished staging rows (sorting before done_gid) + 5 completed staging rows at PK tail
    for chunk <- Enum.chunk_every(1..1_500, 300) do
      vals =
        chunk
        |> Enum.with_index()
        |> Enum.map_join(",", fn {_, idx} ->
          b = idx + 3
          "($1, $2, $#{b}::text, '{}'::jsonb)"
        end)

      rids = Enum.map(chunk, &"msg_st_#{String.pad_leading(Integer.to_string(&1), 5, "0")}")

      Repo.query!(
        "INSERT INTO salix_conversation_thread_backfill (group_id, conversation_id, root_message_id, summary) VALUES #{vals}",
        [unfin_gid, ctx_unfin.conversation_id | rids]
      )
    end

    for i <- 1..5 do
      Repo.query!(
        "INSERT INTO salix_conversation_thread_backfill (group_id, conversation_id, root_message_id, summary) VALUES ($1, $2, $3, '{}'::jsonb)",
        [done_gid, ctx_done.conversation_id, "msg_done_#{i}"]
      )
    end

    Repo.query!("ANALYZE salix_conversation_thread_backfill", [])

    # 1. Default planner EXPLAIN (NO enable_seqscan=off): strict PK keyset scan, zero Rows Removed by Filter, rows=100
    %{rows: explain_rows} =
      Repo.query!(
        """
        EXPLAIN (ANALYZE, BUFFERS)
        SELECT group_id, conversation_id, root_message_id
        FROM salix_conversation_thread_backfill
        WHERE (group_id, conversation_id, root_message_id) > ($1, $2, $3)
        ORDER BY group_id ASC, conversation_id ASC, root_message_id ASC
        LIMIT $4
        """,
        [unfin_gid, ctx_unfin.conversation_id, "msg_st_00100", 100]
      )

    plan_text = Enum.map_join(explain_rows, "\n", &hd/1)
    assert plan_text =~ "salix_conversation_thread_backfill_pkey"
    refute plan_text =~ "Rows Removed by Filter"
    assert plan_text =~ ~r/actual time=.*rows=100 /

    # 2. Zero-pruned page MUST NOT trigger 1_000ms active spin in next_tick_decision
    {:ok, p1} = ConversationThreads.prune_completed_staging_page(nil, 100)
    assert p1.scanned == 100
    assert p1.pruned == 0
    assert p1.next_after_key != nil

    idle_state = %{
      after_key: nil,
      qstate_after_key: nil,
      cursors: %{},
      cold_after_key: nil,
      prune_queue: MapSet.new(),
      prune_after_key: p1.next_after_key
    }

    assert {_st, 60_000} = ConversationThreadsBackfillWorker.next_tick_decision(idle_state, [])

    # 3. Paginate through all remaining pages -> prunes all 5 completed rows and preserves all 1,500 unfinished rows
    total_pruned =
      Enum.reduce_while(1..25, {p1.next_after_key, 0}, fn _, {cursor, acc} ->
        {:ok, page} = ConversationThreads.prune_completed_staging_page(cursor, 100)
        next_acc = acc + page.pruned

        if page.next_after_key == nil,
          do: {:halt, next_acc},
          else: {:cont, {page.next_after_key, next_acc}}
      end)

    assert total_pruned == 5

    %{rows: [[unfin_left]]} =
      Repo.query!(
        "SELECT COUNT(*) FROM salix_conversation_thread_backfill WHERE group_id = $1",
        [unfin_gid]
      )

    %{rows: [[done_left]]} =
      Repo.query!(
        "SELECT COUNT(*) FROM salix_conversation_thread_backfill WHERE group_id = $1",
        [done_gid]
      )

    assert unfin_left == 1_500
    assert done_left == 0
  end

  test "strips NUL bytes from thread previews and participants during live projection and backfill" do
    ctx = setup_user_chat(%{"threads_indexed" => true})

    root =
      append_msg!(ctx, %{
        "user_name" => "Alice\0Smith",
        "content" => [%{"type" => "text", "text" => "root\0message"}]
      })

    append_msg!(ctx, %{
      "actor_type" => "agent",
      "agent_id" => "agt_router",
      "agent_name" => "Com\0ma",
      "reply_to_message_id" => root["message_id"],
      "thread_root_message_id" => root["message_id"],
      "content" => [%{"type" => "text", "text" => "reply\0body"}]
    })

    assert {:ok, summary} = ConversationThreads.get_summary(ctx.scope, root["message_id"])
    assert summary["root_preview"] == "rootmessage"
    assert summary["last_reply_preview"] == "replybody"
    assert Enum.map(summary["participants"], & &1["name"]) == ["Comma", "AliceSmith"]

    append_msg!(ctx, %{
      "actor_type" => "agent",
      "agent_id" => "agt_router",
      "agent_name" => "Com\0ma",
      "reply_to_message_id" => root["message_id"],
      "thread_root_message_id" => root["message_id"],
      "content" => [%{"type" => "text", "text" => "\0\0"}]
    })

    assert {:ok, after_dup} = ConversationThreads.get_summary(ctx.scope, root["message_id"])
    assert after_dup["reply_count"] == 2
    assert after_dup["last_reply_preview"] == nil
    assert Enum.map(after_dup["participants"], & &1["name"]) == ["Comma", "AliceSmith"]

    Repo.query!(
      "DELETE FROM salix_conversation_threads WHERE group_id = $1 AND conversation_id = $2",
      [ctx.group_id, ctx.conversation_id]
    )

    {:ok, conv, rev} = ConversationPGStore.read(ctx.scope)

    {:ok, _prev, _updated, _next_rev} =
      ConversationPGStore.update(ctx.scope, {conv, rev}, fn rec ->
        rec
        |> Map.put("threads_indexed", false)
        |> Map.put("question_state_indexed_seq", 0)
      end)

    drain_backfill!(ctx.group_id, ctx.conversation_id, 10)

    assert {:ok, %{} = rebuilt} = ConversationThreads.get_summary(ctx.scope, root["message_id"])
    assert rebuilt["root_preview"] == "rootmessage"
    assert rebuilt["reply_count"] == 2
    assert rebuilt["last_reply_preview"] == nil
    assert Enum.map(rebuilt["participants"], & &1["name"]) == ["Comma", "AliceSmith"]
  end

  defp drain_backfill!(group_id, conversation_id, batch_size, max_steps \\ 50) do
    res =
      Enum.reduce_while(1..max_steps, 0, fn _, cursor ->
        {:ok, res} =
          ConversationServer.backfill_thread_projection(
            group_id,
            conversation_id,
            cursor,
            batch_size
          )

        if res.done, do: {:halt, res}, else: {:cont, res.after_seq}
      end)

    if Map.get(res, :prune_staging) == true do
      Enum.reduce_while(1..max_steps, :ok, fn _, _ ->
        case ConversationThreads.prune_completed_staging_for_scope(
               %{group_id: group_id, conversation_id: conversation_id},
               batch_size
             ) do
          {:ok, n} when n >= batch_size -> {:cont, :ok}
          _ -> {:halt, :ok}
        end
      end)
    end

    res
  end

  defp bulk_insert_messages!(group_id, conversation_id, all_rows) do
    for chunk <- Enum.chunk_every(all_rows, 200) do
      values_sql =
        chunk
        |> Enum.with_index()
        |> Enum.map_join(",", fn {_row, idx} ->
          b = idx * 4 + 3
          "($1,$2,$#{b}::bigint,$#{b + 1}::text,$#{b + 2}::text,1,false,$#{b + 3}::bytea)"
        end)

      params =
        Enum.flat_map(chunk, fn {seq, mid, root, payload} -> [seq, mid, root, payload] end)

      Repo.query!(
        """
        INSERT INTO salix_conversation_messages
          (group_id, conversation_id, seq, message_id, thread_root_message_id, revision, tombstone, payload)
        VALUES #{values_sql}
        """,
        [group_id, conversation_id | params]
      )
    end
  end
end
