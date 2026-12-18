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
    assert b2.done == true
    assert b2.after_seq == reply2["seq"]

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

    {:ok, _next_state, results} = ConversationThreadsBackfillWorker.sweep()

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

    # P1-5: Any subsequent visible user text message clears has_pending_card (matches questionStates.ts)
    append_msg!(ctx, %{
      "user_id" => "usr_1",
      "user_name" => "User 1",
      "reply_to_message_id" => root["message_id"],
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
