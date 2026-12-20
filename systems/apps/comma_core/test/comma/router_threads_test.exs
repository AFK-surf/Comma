defmodule Comma.RouterThreadsTest.Salix do
  def resolve_workspace_scope(workspace) do
    {:ok, Map.put(workspace, "router_conversation_id", Process.get(:router_id))}
  end

  def get_group_conversation(_workspace, id) do
    case Process.get(:router_conv_error) do
      nil ->
        {:ok,
         %{
           "kind" => "user_chat",
           "conversation_id" => id,
           "message_tail_seq" => Process.get(:router_tail_seq, 0),
           "message_count" => Process.get(:router_tail_seq, 0)
         }}

      error ->
        error
    end
  end

  def get_group_conversation_message(_workspace, _id, message_id) do
    case Enum.find(Process.get(:router_messages, []), &(&1["message_id"] == message_id)) do
      nil -> {:error, :not_found}
      msg -> {:ok, msg}
    end
  end

  def get_group_conversation_with_messages(_workspace, _id, opts) do
    messages = Process.get(:router_messages, [])

    selected =
      if opts[:through_id] do
        Enum.filter(messages, &(&1["message_id"] == opts[:through_id]))
      else
        messages
      end

    {:ok, %{"conversation" => %{"kind" => "user_chat"}, "messages" => selected}}
  end

  def list_group_conversation_message_page(_workspace, _id, opts) do
    messages = Process.get(:router_messages, [])

    selected =
      cond do
        opts[:after] ->
          Enum.filter(messages, &(&1["seq"] > opts[:after])) |> Enum.take(opts[:limit])

        opts[:around] ->
          Enum.filter(messages, &(&1["seq"] >= opts[:around])) |> Enum.take(opts[:limit])

        true ->
          Enum.take(messages, -opts[:limit])
      end

    {:ok,
     %{
       "messages" => selected,
       "bounds" =>
         if(messages != [],
           do: %{"head_seq" => hd(messages)["seq"], "tail_seq" => List.last(messages)["seq"]}
         ),
       "covered" =>
         if(selected != [],
           do: %{"first_seq" => hd(selected)["seq"], "last_seq" => List.last(selected)["seq"]}
         )
     }}
  end

  def get_group_conversation_thread_summaries(_workspace, _id, root_ids) do
    case Process.get(:router_summaries_error) do
      nil ->
        threads = Process.get(:router_threads, %{})
        {:ok, Map.take(threads, root_ids)}

      error ->
        error
    end
  end

  def count_group_conversation_unread_threads(
        _workspace,
        _id,
        baseline_seq,
        muted_ids,
        marked_unread_ids,
        read_overrides
      ) do
    muted = MapSet.new(muted_ids)
    marked = MapSet.new(marked_unread_ids)
    overrides = Map.new(read_overrides)

    count =
      Process.get(:router_threads, %{})
      |> Map.values()
      |> Enum.count(fn t ->
        rid = t["root_message_id"]
        seq = t["last_reply_seq"]

        t["reply_count"] > 0 and not MapSet.member?(muted, rid) and
          (MapSet.member?(marked, rid) or seq > max(Map.get(overrides, rid, 0), baseline_seq))
      end)

    {:ok, min(count, 1_000)}
  end

  def list_group_conversation_threads(_workspace, _id, opts) do
    exclude = MapSet.new(opts[:exclude_root_ids] || [])
    platform = opts[:platform]
    unread_filter = opts[:unread_filter]
    limit = opts[:limit] || 50

    items =
      Process.get(:router_threads, %{})
      |> Map.values()
      |> Enum.filter(&(&1["reply_count"] > 0))
      |> Enum.reject(&MapSet.member?(exclude, &1["root_message_id"]))
      |> Enum.filter(fn t ->
        case platform do
          nil -> true
          "comma" -> t["root_platform_source"] in [nil, "comma"]
          other -> t["root_platform_source"] == other
        end
      end)
      |> Enum.filter(fn t ->
        case unread_filter do
          nil ->
            true

          %{
            baseline_seq: baseline,
            marked_unread_ids: marked,
            read_override_ids: rids,
            read_override_seqs: rseqs
          } ->
            overrides = Enum.zip(rids, rseqs) |> Map.new()
            rid = t["root_message_id"]
            rid in marked or t["last_reply_seq"] > max(Map.get(overrides, rid, 0), baseline)
        end
      end)
      |> Enum.sort_by(&{-&1["last_reply_at"], &1["root_message_id"]})
      |> Enum.take(limit)

    {:ok,
     %{
       "data" => items,
       "has_more" => false,
       "next_cursor" => nil,
       "threads_indexed" => Process.get(:router_threads_indexed, true)
     }}
  end
end

defmodule Comma.RouterThreadsTest do
  use Comma.DataCase, async: false

  import Ecto.Query
  alias Comma.{Accounts, Repo, RouterNotifications, RouterThreads}
  alias Comma.Data.{Workspace, WorkspaceMembership}
  alias Comma.RouterThreads.ThreadState
  alias SalixStore.Ids

  setup do
    prior = SystemsRuntime.get_env(:comma_core, :salix_client)
    SystemsRuntime.put_env(:comma_core, :salix_client, Comma.RouterThreadsTest.Salix)
    on_exit(fn -> SystemsRuntime.put_env(:comma_core, :salix_client, prior) end)

    {:ok, user} =
      Accounts.create_user(%{
        "email" => "threads-#{SystemsRuntime.Proc.unique_integer([:positive])}@example.test"
      })

    {:ok, session} = Accounts.create_session(user["id"])
    tenant = Ids.new_tenant_id()
    group = Ids.new_group_id(tenant)
    router_id = Ids.new_conversation_id()
    router_agent_id = Ids.new_agent_id(group)
    Process.put(:router_id, router_id)

    ws =
      Repo.insert!(%Workspace{
        id: "wsp_thr_#{SystemsRuntime.Proc.unique_integer([:positive])}",
        owner_user_id: user["id"],
        billing_owner_id: user["id"],
        salix_tenant_id: tenant,
        salix_group_id: group,
        group_generation: "thr-test",
        salix_router_agent_id: router_agent_id,
        status: "active",
        router_notification_state: %{
          "conversation_id" => router_id,
          "observed_seq" => 10,
          "read_seq" => 10,
          "total_count" => 0,
          "read_count" => 0,
          "latest_seq" => 0,
          "latest_message_id" => nil,
          "latest_preview" => nil,
          "pending" => false
        }
      })

    Repo.insert!(%WorkspaceMembership{
      workspace_id: ws.id,
      user_id: user["id"],
      role: "owner",
      status: "active"
    })

    %{
      user: user,
      session: session,
      group: group,
      router_id: router_id,
      router_agent_id: router_agent_id,
      workspace: ws
    }
  end

  defp thread_fixture(root_id, last_seq, opts \\ []) do
    %{
      "root_message_id" => root_id,
      "root_seq" => Keyword.get(opts, :root_seq, 1),
      "root_preview" => Keyword.get(opts, :root_preview, "root"),
      "root_actor_type" => "user",
      "root_platform_source" => Keyword.get(opts, :platform, nil),
      "root_created_at" => 1_700_000_000_000,
      "reply_count" => Keyword.get(opts, :reply_count, 2),
      "last_reply_seq" => last_seq,
      "last_reply_message_id" => Ids.new_message_id(),
      "last_reply_at" => 1_700_000_000_000 + last_seq * 1_000,
      "last_reply_preview" => "reply #{last_seq}",
      "last_reply_actor_type" => "agent",
      "last_reply_platform_source" => nil,
      "participants" => [],
      "has_pending_card" => false
    }
  end

  test "historical threads inherit read_seq baseline, reading Thread B never marks Thread A read, and mark_all_read physically compacts superseded rows",
       ctx do
    hist = Ids.new_message_id()
    thread_a = Ids.new_message_id()
    thread_b = Ids.new_message_id()

    Process.put(:router_threads, %{
      hist => thread_fixture(hist, 8),
      thread_a => thread_fixture(thread_a, 15),
      thread_b => thread_fixture(thread_b, 20)
    })

    Process.put(:router_tail_seq, 20)

    {:ok, list} = RouterThreads.list_threads(ctx.user, ctx.session, ctx.group, ctx.router_id)
    assert list["threads_read_all_seq"] == 10
    assert list["unread_thread_count"] == 2
    by_id = Map.new(list["data"], &{&1["root_message_id"], &1})
    assert by_id[hist]["unread"] == false
    assert by_id[thread_a]["unread"] == true
    assert by_id[thread_b]["unread"] == true

    # P1-2: read_seq is clamped to thread's last_reply_seq (999 -> 20)
    {:ok, res_b} =
      RouterThreads.mark_read(ctx.user, ctx.session, ctx.group, ctx.router_id, thread_b, %{
        "read_seq" => 999
      })

    assert res_b["unread"] == false
    assert res_b["read_seq"] == 20
    assert res_b["unread_thread_count"] == 1

    # Mute Thread A -> unread becomes false and unread_thread_count becomes 0
    {:ok, res_mute} =
      RouterThreads.set_muted(ctx.user, ctx.session, ctx.group, ctx.router_id, thread_a, %{
        "muted" => true
      })

    assert res_mute["muted"] == true
    assert res_mute["unread"] == false
    assert res_mute["unread_thread_count"] == 0

    {:ok, unmuted_list} =
      RouterThreads.list_threads(ctx.user, ctx.session, ctx.group, ctx.router_id,
        include_muted: "false"
      )

    refute Enum.any?(unmuted_list["data"], &(&1["root_message_id"] == thread_a))

    # P1-1 & P1-2: mark_all_read clamps up_to_seq to tail_seq (999 -> 20),
    # deletes superseded non-muted row (thread_b), and preserves muted row (thread_a)
    {:ok, all_res} =
      RouterThreads.mark_all_read(ctx.user, ctx.session, ctx.group, ctx.router_id, %{
        "up_to_seq" => 999
      })

    assert all_res["threads_read_all_seq"] == 20
    assert all_res["unread_thread_count"] == 0

    remaining_ids =
      Repo.all(
        from(s in ThreadState,
          where: s.user_id == ^ctx.user["id"] and s.workspace_id == ^ctx.workspace.id,
          select: s.root_message_id
        )
      )

    assert remaining_ids == [thread_a]
  end

  test "P0-2: fresh workspace calling mark_all_read before RouterNotifications.reconcile does not crash and preserves threads_read_all_seq",
       ctx do
    # Reset workspace to fresh/uninitialized state (router_notification_state = %{})
    Repo.update_all(
      from(w in Workspace, where: w.id == ^ctx.workspace.id),
      set: [router_notification_state: %{}]
    )

    Process.put(:router_tail_seq, 5)
    Process.put(:router_threads, %{})

    {:ok, res} = RouterThreads.mark_all_read(ctx.user, ctx.session, ctx.group, ctx.router_id, %{})
    assert res["threads_read_all_seq"] == 5

    # Now append a Router reply and reconcile RouterNotifications -> must NOT raise ArithmeticError
    Process.put(:router_messages, [
      %{
        "message_id" => Ids.new_message_id(),
        "seq" => 5,
        "actor_type" => "user",
        "content" => [%{"type" => "text", "text" => "hi"}]
      },
      %{
        "message_id" => Ids.new_message_id(),
        "seq" => 6,
        "actor_type" => "agent",
        "agent_id" => ctx.router_agent_id,
        "content" => [%{"type" => "text", "text" => "hello"}]
      }
    ])

    {:ok, ws_map} = Comma.Workspaces.get(ctx.workspace.id)
    assert {:ok, _snapshot} = RouterNotifications.reconcile(ws_map)
    assert RouterThreads.baseline_read_seq(ctx.workspace.id) == 5
  end

  test "P1-2 & P1-3: mark_read/set_muted reject unknown root_message_id with :not_found and restricted session with :forbidden",
       ctx do
    unknown_id = Ids.new_message_id()
    Process.put(:router_threads, %{})
    Process.put(:router_messages, [])

    assert {:error, :not_found} ==
             RouterThreads.mark_read(
               ctx.user,
               ctx.session,
               ctx.group,
               ctx.router_id,
               unknown_id,
               %{
                 "read_seq" => 1
               }
             )

    assert {:error, :not_found} ==
             RouterThreads.set_muted(
               ctx.user,
               ctx.session,
               ctx.group,
               ctx.router_id,
               unknown_id,
               %{
                 "muted" => true
               }
             )

    {:ok, restricted} =
      Accounts.create_session(ctx.user["id"], restricted: true, session_source: "ops_api")

    assert {:error, :forbidden} ==
             RouterThreads.mark_read(
               ctx.user,
               restricted,
               ctx.group,
               ctx.router_id,
               unknown_id,
               %{
                 "read_seq" => 1
               }
             )

    assert {:error, :forbidden} ==
             RouterThreads.set_muted(
               ctx.user,
               restricted,
               ctx.group,
               ctx.router_id,
               unknown_id,
               %{
                 "muted" => true
               }
             )

    assert {:error, :forbidden} ==
             RouterThreads.mark_all_read(ctx.user, restricted, ctx.group, ctx.router_id, %{})
  end

  test "notifications/router/read with scope=main advances main read_seq without clearing unread threads",
       ctx do
    thread_a = Ids.new_message_id()
    main_msg_id = Ids.new_message_id()

    Process.put(:router_threads, %{
      thread_a => thread_fixture(thread_a, 12)
    })

    Process.put(:router_messages, [
      %{
        "message_id" => Ids.new_message_id(),
        "seq" => 10,
        "actor_type" => "user",
        "content" => [%{"type" => "text", "text" => "baseline"}]
      },
      %{
        "message_id" => main_msg_id,
        "seq" => 15,
        "actor_type" => "agent",
        "agent_id" => ctx.router_agent_id,
        "content" => [%{"type" => "text", "text" => "new main reply"}]
      }
    ])

    {:ok, _notif} =
      RouterNotifications.read(ctx.user, ctx.session, ctx.group, main_msg_id, scope: "main")

    assert RouterNotifications.read_seq(ctx.workspace.id) == 15
    assert RouterThreads.baseline_read_seq(ctx.workspace.id) == 10

    {:ok, list} = RouterThreads.list_threads(ctx.user, ctx.session, ctx.group, ctx.router_id)
    assert list["unread_thread_count"] == 1
    assert hd(list["data"])["unread"] == true

    {:ok, _notif2} =
      RouterNotifications.read(ctx.user, ctx.session, ctx.group, main_msg_id, scope: "all")

    assert RouterThreads.baseline_read_seq(ctx.workspace.id) == 15

    {:ok, list2} = RouterThreads.list_threads(ctx.user, ctx.session, ctx.group, ctx.router_id)
    assert list2["unread_thread_count"] == 0
  end

  test "list_threads, thread_messages, and attach_thread_summaries pass through task_conversation_id and task_title",
       ctx do
    root_id = Ids.new_message_id()
    task_id = Ids.new_conversation_id()

    fixture =
      root_id
      |> thread_fixture(12)
      |> Map.put("task_conversation_id", task_id)
      |> Map.put("task_title", "Deploy staging cluster")

    Process.put(:router_threads, %{root_id => fixture})

    {:ok, list} = RouterThreads.list_threads(ctx.user, ctx.session, ctx.group, ctx.router_id)
    assert [item] = list["data"]
    assert item["task_conversation_id"] == task_id
    assert item["task_title"] == "Deploy staging cluster"

    attached =
      RouterThreads.attach_thread_summaries(
        ctx.user["id"],
        %{"id" => ctx.workspace.id, "default_group_id" => ctx.group},
        ctx.router_id,
        [%{"message_id" => root_id, "seq" => 1, "content" => []}]
      )

    assert [msg] = attached
    assert msg["thread_summary"]["task_conversation_id"] == task_id
    assert msg["thread_summary"]["task_title"] == "Deploy staging cluster"
  end

  test "mark_read, set_muted, and mark_all_read clear RouterNotifications unread positions",
       ctx do
    thread_a = Ids.new_message_id()
    thread_b = Ids.new_message_id()
    thread_c = Ids.new_message_id()

    Process.put(:router_threads, %{
      thread_a => thread_fixture(thread_a, 11),
      thread_b => thread_fixture(thread_b, 12),
      thread_c => thread_fixture(thread_c, 13)
    })

    Process.put(:router_tail_seq, 13)

    Process.put(:router_messages, [
      %{
        "message_id" => Ids.new_message_id(),
        "seq" => 10,
        "actor_type" => "user",
        "content" => [%{"type" => "text", "text" => "baseline"}]
      },
      %{
        "message_id" => Ids.new_message_id(),
        "seq" => 11,
        "actor_type" => "agent",
        "agent_id" => ctx.router_agent_id,
        "thread_root_message_id" => thread_a,
        "content" => [%{"type" => "text", "text" => "reply a"}]
      },
      %{
        "message_id" => Ids.new_message_id(),
        "seq" => 12,
        "actor_type" => "agent",
        "agent_id" => ctx.router_agent_id,
        "thread_root_message_id" => thread_b,
        "content" => [%{"type" => "text", "text" => "reply b"}]
      },
      %{
        "message_id" => Ids.new_message_id(),
        "seq" => 13,
        "actor_type" => "agent",
        "agent_id" => ctx.router_agent_id,
        "thread_root_message_id" => thread_c,
        "content" => [%{"type" => "text", "text" => "reply c"}]
      }
    ])

    {:ok, ws_map} = Comma.Workspaces.get(ctx.workspace.id)
    assert {:ok, %{"unread_count" => 3}} = RouterNotifications.reconcile(ws_map)

    {:ok, _} =
      RouterThreads.mark_read(ctx.user, ctx.session, ctx.group, ctx.router_id, thread_a, %{
        "read_seq" => 11
      })

    assert RouterNotifications.stored(ctx.workspace.id)["unread_count"] == 2

    {:ok, _} =
      RouterThreads.set_muted(ctx.user, ctx.session, ctx.group, ctx.router_id, thread_b, %{
        "muted" => true
      })

    assert RouterNotifications.stored(ctx.workspace.id)["unread_count"] == 1

    {:ok, _} = RouterThreads.mark_all_read(ctx.user, ctx.session, ctx.group, ctx.router_id, %{})
    assert RouterNotifications.stored(ctx.workspace.id)["unread_count"] == 0
  end

  test "marking a muted thread unread clears muted and returns unread: true, muted: false", ctx do
    thread_a = Ids.new_message_id()
    Process.put(:router_threads, %{thread_a => thread_fixture(thread_a, 15)})

    {:ok, muted_res} =
      RouterThreads.set_muted(ctx.user, ctx.session, ctx.group, ctx.router_id, thread_a, %{
        "muted" => true
      })

    assert muted_res["muted"] == true
    assert muted_res["unread"] == false
    assert muted_res["unread_thread_count"] == 0

    {:ok, unread_res} =
      RouterThreads.mark_read(ctx.user, ctx.session, ctx.group, ctx.router_id, thread_a, %{
        "unread" => true
      })

    assert unread_res["muted"] == false
    assert unread_res["unread"] == true
    assert unread_res["unread_thread_count"] == 1
  end

  test "mark_all_read propagates Salix get_group_conversation errors instead of clamping to 0",
       ctx do
    Process.put(:router_conv_error, {:error, :salix_unavailable})

    assert {:error, :salix_unavailable} =
             RouterThreads.mark_all_read(ctx.user, ctx.session, ctx.group, ctx.router_id, %{})
  end

  test "interleaved notification/thread mutations preserve unread_count == position count and latest_seq invariants",
       ctx do
    alias Comma.RouterNotifications.MessagePosition

    assert_invariants = fn ->
      stored = RouterNotifications.stored(ctx.workspace.id)

      count =
        Repo.aggregate(
          from(p in MessagePosition, where: p.workspace_id == ^ctx.workspace.id),
          :count
        )

      newest_seq =
        Repo.one(
          from(p in MessagePosition,
            where: p.workspace_id == ^ctx.workspace.id,
            order_by: [desc: p.seq],
            limit: 1,
            select: p.seq
          )
        ) || 0

      assert stored["unread_count"] == count
      assert stored["latest_seq"] == newest_seq
    end

    thread_a = Ids.new_message_id()
    thread_b = Ids.new_message_id()
    thread_c = Ids.new_message_id()
    main_12 = Ids.new_message_id()
    main_16 = Ids.new_message_id()

    Process.put(:router_threads, %{
      thread_a => thread_fixture(thread_a, 11),
      thread_b => thread_fixture(thread_b, 14),
      thread_c => thread_fixture(thread_c, 15)
    })

    msgs_1 = [
      %{
        "message_id" => Ids.new_message_id(),
        "seq" => 10,
        "actor_type" => "user",
        "content" => [%{"type" => "text", "text" => "baseline"}]
      },
      %{
        "message_id" => Ids.new_message_id(),
        "seq" => 11,
        "actor_type" => "agent",
        "agent_id" => ctx.router_agent_id,
        "thread_root_message_id" => thread_a,
        "content" => [%{"type" => "text", "text" => "reply a"}]
      },
      %{
        "message_id" => main_12,
        "seq" => 12,
        "actor_type" => "agent",
        "agent_id" => ctx.router_agent_id,
        "content" => [%{"type" => "text", "text" => "main 12"}]
      },
      %{
        "message_id" => Ids.new_message_id(),
        "seq" => 13,
        "actor_type" => "agent",
        "agent_id" => ctx.router_agent_id,
        "thread_root_message_id" => thread_b,
        "content" => [%{"type" => "text", "text" => "reply b1"}]
      },
      %{
        "message_id" => Ids.new_message_id(),
        "seq" => 14,
        "actor_type" => "agent",
        "agent_id" => ctx.router_agent_id,
        "thread_root_message_id" => thread_b,
        "content" => [%{"type" => "text", "text" => "reply b2"}]
      }
    ]

    Process.put(:router_messages, msgs_1)
    Process.put(:router_tail_seq, 14)

    {:ok, ws_map} = Comma.Workspaces.get(ctx.workspace.id)
    assert {:ok, _} = RouterNotifications.reconcile(ws_map)
    assert_invariants.()

    # Main read at seq 12 clears only main_12 (leaves seq 11, 13, 14)
    assert {:ok, _} =
             RouterNotifications.read(ctx.user, ctx.session, ctx.group, main_12, scope: "main")

    assert_invariants.()

    # Mute thread_b -> deletes seq 13, 14, rolls latest_seq back to 11
    assert {:ok, _} =
             RouterThreads.set_muted(ctx.user, ctx.session, ctx.group, ctx.router_id, thread_b, %{
               "muted" => true
             })

    assert_invariants.()

    # Unmute thread_b and receive thread_c (15) + main_16 (16)
    assert {:ok, _} =
             RouterThreads.set_muted(ctx.user, ctx.session, ctx.group, ctx.router_id, thread_b, %{
               "muted" => false
             })

    assert_invariants.()

    msgs_2 =
      msgs_1 ++
        [
          %{
            "message_id" => Ids.new_message_id(),
            "seq" => 15,
            "actor_type" => "agent",
            "agent_id" => ctx.router_agent_id,
            "thread_root_message_id" => thread_c,
            "content" => [%{"type" => "text", "text" => "reply c"}]
          },
          %{
            "message_id" => main_16,
            "seq" => 16,
            "actor_type" => "agent",
            "agent_id" => ctx.router_agent_id,
            "content" => [%{"type" => "text", "text" => "main 16"}]
          }
        ]

    Process.put(:router_messages, msgs_2)
    Process.put(:router_tail_seq, 16)
    assert {:ok, _} = RouterNotifications.reconcile(ws_map)
    assert_invariants.()

    # Single-thread mark_read on thread_a (seq 11) keeps thread_c (15) and main_16 (16)
    assert {:ok, _} =
             RouterThreads.mark_read(ctx.user, ctx.session, ctx.group, ctx.router_id, thread_a, %{
               "read_seq" => 11
             })

    assert_invariants.()

    # mark_all_read clears thread_c (15) while keeping main_16 (16)
    assert {:ok, _} = RouterThreads.mark_all_read(ctx.user, ctx.session, ctx.group, ctx.router_id)
    assert_invariants.()

    # scope="all" read at main_16 zeroes everything
    assert {:ok, _} =
             RouterNotifications.read(ctx.user, ctx.session, ctx.group, main_16, scope: "all")

    assert_invariants.()
  end

  test "attach_thread_summaries marks off-window muted replies and live_message_event falls back to thread_muted when summaries fail",
       ctx do
    muted_root = Ids.new_message_id()
    unmuted_root = Ids.new_message_id()
    muted_reply_id = Ids.new_message_id()
    unmuted_reply_id = Ids.new_message_id()

    Process.put(:router_threads, %{
      muted_root => thread_fixture(muted_root, 12),
      unmuted_root => thread_fixture(unmuted_root, 13)
    })

    {:ok, _} =
      RouterThreads.set_muted(ctx.user, ctx.session, ctx.group, ctx.router_id, muted_root, %{
        "muted" => true
      })

    ws_map = %{"id" => ctx.workspace.id, "default_group_id" => ctx.group}

    # Page contains ONLY off-window replies (root_ids == [])
    page = [
      %{"message_id" => muted_reply_id, "seq" => 12, "thread_root_message_id" => muted_root},
      %{"message_id" => unmuted_reply_id, "seq" => 13, "thread_root_message_id" => unmuted_root}
    ]

    [m_out, u_out] =
      RouterThreads.attach_thread_summaries(ctx.user["id"], ws_map, ctx.router_id, page)

    assert m_out["thread_muted"] == true
    refute Map.has_key?(u_out, "thread_muted")

    # Root message itself is never tagged with thread_muted (it carries thread_summary.muted instead)
    [root_out] =
      RouterThreads.attach_thread_summaries(ctx.user["id"], ws_map, ctx.router_id, [
        %{"message_id" => muted_root, "seq" => 1, "content" => []}
      ])

    refute Map.has_key?(root_out, "thread_muted")
    assert root_out["thread_summary"]["muted"] == true

    # Live SSE fallback: when Salix summaries fail, live_message_event still tags muted replies
    Process.put(:router_summaries_error, {:error, :salix_timeout})

    Process.put(:router_messages, [
      %{
        "message_id" => muted_reply_id,
        "seq" => 12,
        "actor_type" => "agent",
        "agent_id" => ctx.router_agent_id,
        "thread_root_message_id" => muted_root,
        "content" => [%{"type" => "text", "text" => "muted live reply"}]
      },
      %{
        "message_id" => unmuted_reply_id,
        "seq" => 13,
        "actor_type" => "agent",
        "agent_id" => ctx.router_agent_id,
        "thread_root_message_id" => unmuted_root,
        "content" => [%{"type" => "text", "text" => "unmuted live reply"}]
      }
    ])

    stream_ctx = %{
      kind: "user_chat",
      conversation_id: ctx.router_id,
      source_conversation_id: ctx.router_id,
      user_id: ctx.user["id"],
      workspace: ws_map
    }

    muted_event = Comma.Conversations.live_message_event(stream_ctx, muted_reply_id)
    assert muted_event["message"]["thread_muted"] == true
    refute Map.has_key?(muted_event, "thread_summary")

    unmuted_event = Comma.Conversations.live_message_event(stream_ctx, unmuted_reply_id)
    refute Map.has_key?(unmuted_event["message"], "thread_muted")
  end
end
