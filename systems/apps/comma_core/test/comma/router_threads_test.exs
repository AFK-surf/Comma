defmodule Comma.RouterThreadsTest.Salix do
  def resolve_workspace_scope(workspace) do
    {:ok, Map.put(workspace, "router_conversation_id", Process.get(:router_id))}
  end

  def get_group_conversation(_workspace, id) do
    {:ok,
     %{
       "kind" => "user_chat",
       "conversation_id" => id,
       "message_tail_seq" => Process.get(:router_tail_seq, 0),
       "message_count" => Process.get(:router_tail_seq, 0)
     }}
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
    threads = Process.get(:router_threads, %{})
    {:ok, Map.take(threads, root_ids)}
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

    {:ok, %{"data" => items, "has_more" => false, "next_cursor" => nil}}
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
end
