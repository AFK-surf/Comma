defmodule CommaWeb.RouterThreadsEndpointsTest do
  use SystemsClock.Case, async: false
  use SalixAgent.TestSupport.Settle, scope: ["Elixir.CommaWeb", "Elixir.Comma"]

  require Ecto.Query
  import Plug.Conn
  import Plug.Test

  alias Comma.{Accounts, Repo}
  alias Comma.Data.{Workspace, WorkspaceMembership}
  alias SalixIM.ConversationPGStore
  alias SalixStore.Ids

  @opts CommaWeb.Router.init([])

  defmodule LiveSalixClient do
    def resolve_workspace_scope(workspace) do
      {:ok, Map.put(workspace, "router_conversation_id", Process.get(:test_router_id))}
    end

    def get_group_conversation(workspace, conversation_id) do
      SalixIM.Conversations.get_group_conversation_record(
        workspace["default_group_id"],
        conversation_id
      )
    end

    def get_group_conversation_with_messages(workspace, conversation_id, opts) do
      SalixIM.Conversations.get_group_conversation_with_messages(
        workspace["default_group_id"],
        conversation_id,
        opts
      )
    end

    def get_group_conversation_message(workspace, conversation_id, message_id) do
      if Process.get(:track_message_reads) do
        Process.put(:message_read_count, (Process.get(:message_read_count) || 0) + 1)
      end

      SalixIM.Conversations.get_group_conversation_message(
        workspace["default_group_id"],
        conversation_id,
        message_id
      )
    end

    def list_group_conversation_message_page(workspace, conversation_id, opts) do
      SalixIM.Conversations.list_group_conversation_message_page(
        workspace["default_group_id"],
        conversation_id,
        opts
      )
    end

    def list_group_conversation_threads(workspace, conversation_id, opts) do
      SalixIM.Conversations.list_group_conversation_threads(
        workspace["default_group_id"],
        conversation_id,
        opts
      )
    end

    def get_group_conversation_thread_messages(workspace, conversation_id, root_message_id, opts) do
      SalixIM.Conversations.get_group_conversation_thread_messages(
        workspace["default_group_id"],
        conversation_id,
        root_message_id,
        opts
      )
    end

    def get_group_conversation_thread_summaries(workspace, conversation_id, root_ids) do
      SalixIM.Conversations.get_group_conversation_thread_summaries(
        workspace["default_group_id"],
        conversation_id,
        root_ids
      )
    end

    def count_group_conversation_unread_threads(
          workspace,
          conversation_id,
          baseline_seq,
          muted_ids,
          marked_unread_ids,
          read_overrides
        ) do
      SalixIM.Conversations.count_group_conversation_unread_threads(
        workspace["default_group_id"],
        conversation_id,
        baseline_seq,
        muted_ids,
        marked_unread_ids,
        read_overrides
      )
    end

    def get_group_conversation_message_with_previews(workspace, conversation_id, message_id) do
      if Process.get(:track_message_reads) do
        Process.put(:message_read_count, (Process.get(:message_read_count) || 0) + 1)
      end

      SalixIM.Conversations.get_group_conversation_message(
        workspace["default_group_id"],
        conversation_id,
        message_id,
        reply_previews: true
      )
    end

    def conversation_activity_context(_workspace, conversation_id) do
      {:ok,
       %{
         participant_id: Process.get(:sse_router_participant_id) || "prt_router_1",
         conversation_id: conversation_id
       }}
    end

    def subscribe_group_conversation(workspace, conversation_id, subscriber) do
      if pending_msg = Process.delete(:sse_live_message_event) do
        SystemsRuntime.Proc.send(
          subscriber,
          {:conversation_message_created, workspace["default_group_id"], conversation_id,
           pending_msg["message_id"], pending_msg["seq"]}
        )
      end

      {:ok, %{"owner_pid" => nil, "tail_seq" => 0}}
    end

    def subscribe_group_conversation_participant(
          workspace,
          conversation_id,
          participant_id,
          subscriber
        ) do
      if drafts = Process.delete(:sse_draft_sequence) do
        Process.put(:sse_draft_queue, drafts)

        Enum.each(drafts, fn _draft ->
          SystemsRuntime.Proc.send(
            subscriber,
            {:conversation_participant_status_changed, workspace["default_group_id"],
             conversation_id, participant_id}
          )
        end)
      end

      initial = Process.delete(:sse_initial_participant_status) || %{}
      {:ok, %{"owner_pid" => nil, "status" => initial}}
    end

    def get_group_conversation_participant_status(_workspace, _conversation_id, _participant_id) do
      case Process.get(:sse_draft_queue, []) do
        [next | rest] ->
          Process.put(:sse_draft_queue, rest)
          {:ok, %{"draft" => next}}

        [] ->
          {:ok, %{}}
      end
    end

    def list_group_conversation_participants(_workspace, _conversation_id, _opts) do
      case Process.get(:sse_router_participant_id) do
        pid when is_binary(pid) ->
          {:ok,
           %{
             "participants" => [
               %{
                 "participant_id" => pid,
                 "actor_type" => "agent",
                 "agent_id" => Process.get(:test_router_agent_id),
                 "state" => "active"
               }
             ]
           }}

        _ ->
          {:ok, %{"participants" => []}}
      end
    end

    # Unused required callbacks
    def provision_workspace_scope(_), do: :ok
    def update_workspace_vm(_, _), do: :ok
    def create_group_conversation(_, _), do: {:error, :not_implemented}
    def ensure_group_router_conversation(_), do: {:error, :not_implemented}
    def list_group_conversations(_, _), do: {:ok, []}
    def list_groups_conversations(_, _), do: {:ok, %{}}
    def list_station_tasks(_), do: {:ok, []}
    def subscribe_station_tasks(_, _), do: :ok
    def send_group_conversation_message(_, _, _), do: {:error, :not_implemented}
    def cancel_group_conversation(_, _), do: {:error, :not_implemented}
    def ensure_group_conversation_user_participant(_, _, _), do: {:ok, %{}}
    def reconcile_group_conversation_router_participant(_, _), do: {:ok, %{}}
  end

  setup do
    owner = CommaWeb.TestRepoSandbox.start_owner!(:transaction)
    prior = SystemsRuntime.get_env(:comma_core, :salix_client)
    SystemsRuntime.put_env(:comma_core, :salix_client, LiveSalixClient)
    Comma.PodLifecycle.reset_for_test()

    on_exit(fn ->
      CommaWeb.TestRepoSandbox.stop_owner(owner)
      SystemsRuntime.put_env(:comma_core, :salix_client, prior)
      Comma.PodLifecycle.reset_for_test()
    end)

    {:ok, user} =
      Accounts.create_user(%{
        "email" => "http-thr-#{SystemsRuntime.Proc.unique_integer([:positive])}@example.test"
      })

    {:ok, session} = Accounts.create_session(user["id"])
    tenant = Ids.new_tenant_id()
    group = Ids.new_group_id(tenant)
    router_id = Ids.new_conversation_id()
    router_agent_id = Ids.new_agent_id(group)

    Process.put(:test_router_id, router_id)
    Process.put(:test_router_agent_id, router_agent_id)

    ws =
      Repo.insert!(%Workspace{
        id: "wsp_http_thr_#{SystemsRuntime.Proc.unique_integer([:positive])}",
        owner_user_id: user["id"],
        billing_owner_id: user["id"],
        salix_tenant_id: tenant,
        salix_group_id: group,
        group_generation: "http-thr",
        salix_router_agent_id: router_agent_id,
        status: "active",
        router_notification_state: %{
          "conversation_id" => router_id,
          "observed_seq" => 0,
          "read_seq" => 0,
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

    pg_scope = ConversationPGStore.new(group, router_id)

    {:ok, :inserted, _conv, _rev} =
      ConversationPGStore.create(pg_scope, %{
        "agent_group_id" => group,
        "conversation_id" => router_id,
        "kind" => "user_chat",
        "title" => "Router",
        "status" => "active",
        "created_at" => SystemsClock.system_time(:millisecond),
        "updated_at" => SystemsClock.system_time(:millisecond)
      })

    %{
      user: user,
      session: session,
      group: group,
      router_id: router_id,
      router_agent_id: router_agent_id,
      pg_scope: pg_scope,
      workspace: ws
    }
  end

  defp append_msg!(ctx, attrs) do
    msg_id = Map.get(attrs, "message_id") || Ids.new_message_id()
    reply_to = Map.get(attrs, "reply_to_message_id")
    thread_root = Map.get(attrs, "thread_root_message_id", reply_to || msg_id)
    {:ok, conv, rev} = ConversationPGStore.read(ctx.pg_scope)
    tick = Process.get(:test_msg_tick, 0) + 1
    Process.put(:test_msg_tick, tick)

    message =
      %{
        "message_id" => msg_id,
        "actor_type" => "user",
        "user_id" => ctx.user["id"],
        "user_name" => "Zanwei",
        "content" => [%{"type" => "text", "text" => "hello"}],
        "created_at" => SystemsClock.system_time(:millisecond) + tick * 10,
        "thread_root_message_id" => thread_root
      }
      |> Map.merge(attrs)
      |> Map.put("message_id", msg_id)

    {:ok, :inserted, _updated, inserted, _next_rev} =
      ConversationPGStore.append(ctx.pg_scope, {conv, rev}, message)

    inserted[:appended_message]
  end

  defp authed_conn(method, path, session, body \\ nil) do
    conn =
      if body do
        conn(method, path, Jason.encode!(body))
        |> put_req_header("content-type", "application/json")
      else
        conn(method, path)
      end

    conn
    |> put_req_header("authorization", "Bearer #{session["token"]}")
    |> CommaWeb.Router.call(@opts)
  end

  defp parse_sse_events(body) do
    body
    |> String.split("\n\n", trim: true)
    |> Enum.flat_map(fn chunk ->
      lines = String.split(chunk, "\n")
      event = Enum.find_value(lines, &String.replace_prefix(&1, "event: ", ""))

      data =
        Enum.find_value(lines, fn l ->
          if String.starts_with?(l, "data: "), do: String.replace_prefix(l, "data: ", "")
        end)

      if event && data do
        [{event, Jason.decode!(data)}]
      else
        []
      end
    end)
  end

  test "HTTP thread endpoints: scope=main, threads list, thread messages, read/mute/read-all",
       ctx do
    root1 = append_msg!(ctx, %{"content" => [%{"type" => "text", "text" => "root one"}]})

    reply1 =
      append_msg!(ctx, %{
        "actor_type" => "agent",
        "agent_id" => ctx.router_agent_id,
        "agent_name" => "Comma",
        "reply_to_message_id" => root1["message_id"],
        "thread_root_message_id" => root1["message_id"],
        "content" => [%{"type" => "text", "text" => "reply one"}]
      })

    root2 =
      append_msg!(ctx, %{
        "content" => [%{"type" => "text", "text" => "slack root"}],
        "metadata" => %{"platform" => "slack"}
      })

    _reply2 =
      append_msg!(ctx, %{
        "actor_type" => "agent",
        "agent_id" => ctx.router_agent_id,
        "agent_name" => "Comma",
        "reply_to_message_id" => root2["message_id"],
        "thread_root_message_id" => root2["message_id"],
        "content" => [%{"type" => "text", "text" => "slack reply"}]
      })

    base = "/v1/comma/groups/#{ctx.group}/conversations/#{ctx.router_id}"

    # 1. GET /messages?scope=main returns only roots with enriched thread_summary
    conn = authed_conn(:get, "#{base}/messages?scope=main&limit=10", ctx.session)
    assert conn.status == 200
    body = Jason.decode!(conn.resp_body)

    assert Enum.map(body["data"], & &1["message_id"]) == [
             root1["message_id"],
             root2["message_id"]
           ]

    assert body["threads_indexed"] == true
    assert body["applied_scope"] == "main"

    first_summary = hd(body["data"])["thread_summary"]
    assert first_summary["reply_count"] == 1
    assert first_summary["unread"] == true
    assert first_summary["muted"] == false
    refute Map.has_key?(first_summary, "root_preview")

    # 2. GET /threads with platform filter & keyset pagination
    conn_slack = authed_conn(:get, "#{base}/threads?platform=slack&limit=10", ctx.session)
    assert conn_slack.status == 200
    slack_body = Jason.decode!(conn_slack.resp_body)
    assert Enum.map(slack_body["data"], & &1["root_message_id"]) == [root2["message_id"]]
    assert slack_body["unread_thread_count"] == 2
    assert slack_body["threads_indexed"] == true

    conn_p1 = authed_conn(:get, "#{base}/threads?limit=1", ctx.session)
    p1 = Jason.decode!(conn_p1.resp_body)
    assert length(p1["data"]) == 1
    assert p1["has_more"] == true
    assert is_binary(p1["next_cursor"])

    conn_p2 =
      authed_conn(:get, "#{base}/threads?limit=1&cursor=#{p1["next_cursor"]}", ctx.session)

    p2 = Jason.decode!(conn_p2.resp_body)
    assert length(p2["data"]) == 1
    assert p2["has_more"] == false
    assert hd(p2["data"])["root_message_id"] != hd(p1["data"])["root_message_id"]

    # 3. GET /threads/:root_id/messages
    conn_tm =
      authed_conn(:get, "#{base}/threads/#{root1["message_id"]}/messages?limit=50", ctx.session)

    assert conn_tm.status == 200
    tm = Jason.decode!(conn_tm.resp_body)
    assert tm["root"]["message_id"] == root1["message_id"]
    assert tm["thread_summary"]["reply_count"] == 1
    assert Enum.map(tm["data"], & &1["message_id"]) == [root1["message_id"], reply1["message_id"]]

    # 4. POST /threads/:root_id/read, PUT /mute, POST /read-all
    conn_read =
      authed_conn(:post, "#{base}/threads/#{root1["message_id"]}/read", ctx.session, %{
        "read_seq" => reply1["seq"]
      })

    assert conn_read.status == 200
    read_body = Jason.decode!(conn_read.resp_body)
    assert read_body["unread"] == false
    assert read_body["unread_thread_count"] == 1

    conn_mute =
      authed_conn(:put, "#{base}/threads/#{root2["message_id"]}/mute", ctx.session, %{
        "muted" => true
      })

    assert conn_mute.status == 200
    mute_body = Jason.decode!(conn_mute.resp_body)
    assert mute_body["muted"] == true
    assert mute_body["unread_thread_count"] == 0

    conn_all = authed_conn(:post, "#{base}/threads/read-all", ctx.session, %{})
    assert conn_all.status == 200
    assert Jason.decode!(conn_all.resp_body)["unread_thread_count"] == 0
  end

  test "SSE /events?scope=main sends snapshot with unread_thread_count, live message with thread_summary, and draft deltas with thread_root_message_id (0 reads per delta)",
       ctx do
    root = append_msg!(ctx, %{"content" => [%{"type" => "text", "text" => "sse root"}]})

    reply =
      append_msg!(ctx, %{
        "actor_type" => "agent",
        "agent_id" => ctx.router_agent_id,
        "agent_name" => "Comma",
        "reply_to_message_id" => root["message_id"],
        "thread_root_message_id" => root["message_id"],
        "content" => [%{"type" => "text", "text" => "sse reply"}]
      })

    participant_id = Ids.new_participant_id()

    {:ok, encoded_source_id} =
      SalixIM.ConversationSourceIdentity.encode(
        ctx.router_id,
        reply["message_id"],
        participant_id
      )

    Process.put(:sse_live_message_event, reply)
    Process.put(:sse_router_participant_id, participant_id)
    Process.put(:track_message_reads, true)
    Process.put(:message_read_count, 0)

    response_key = "rsp_" <> Base.url_encode64(<<1::144>>, padding: false)

    draft1 = %{
      "response_key" => response_key,
      "revision" => 1,
      "source_message_ids" => [encoded_source_id],
      "text" => "Hel"
    }

    draft2 = %{
      "response_key" => response_key,
      "revision" => 2,
      "source_message_ids" => [encoded_source_id],
      "text" => "Hello"
    }

    draft3 = %{
      "response_key" => response_key,
      "revision" => 3,
      "source_message_ids" => [encoded_source_id],
      "text" => "Hello world"
    }

    Process.put(:sse_initial_participant_status, %{"draft" => draft1})
    Process.put(:sse_draft_sequence, [draft2, draft3])

    base = "/v1/comma/groups/#{ctx.group}/conversations/#{ctx.router_id}"
    conn = authed_conn(:get, "#{base}/events?message_limit=24&scope=main&wait=10", ctx.session)
    assert conn.status == 200

    events = parse_sse_events(conn.resp_body)

    # Snapshot has scope=main roots + thread_summary + unread_thread_count
    {_ev, snapshot} = Enum.find(events, fn {name, _} -> name == "snapshot" end)
    assert snapshot["unread_thread_count"] == 1
    assert Enum.map(snapshot["messages"], & &1["message_id"]) == [root["message_id"]]
    assert hd(snapshot["messages"])["thread_summary"]["reply_count"] == 1

    # Live message event carries thread_summary
    {_ev, live_msg} = Enum.find(events, fn {name, _} -> name == "message" end)
    assert live_msg["message"]["message_id"] == reply["message_id"]
    assert live_msg["thread_summary"]["root_message_id"] == root["message_id"]
    assert live_msg["thread_summary"]["reply_count"] == 1

    # Draft started & deltas carry resolved thread_root_message_id (resolved ONCE, not per delta!)
    draft_events =
      Enum.filter(events, fn {name, _} ->
        name in ["message_draft_started", "message_draft_delta"]
      end)

    assert length(draft_events) == 3

    for {_name, payload} <- draft_events do
      assert payload["thread_root_message_id"] == root["message_id"]
    end

    # Total get_group_conversation_message calls: 1 for live_message_event + 1 for initial draft start = 2 (0 for draft2 & draft3 deltas!)
    assert Process.get(:message_read_count) == 2
  end

  test "adversarial isolation: Team Workspace separation, suspended workspace fail-closed, requester/collaborator denied, agent_task rejected and never folded",
       ctx do
    # 1. Create a thread in Personal workspace
    root_personal =
      append_msg!(ctx, %{"content" => [%{"type" => "text", "text" => "personal root"}]})

    reply_personal =
      append_msg!(ctx, %{
        "actor_type" => "agent",
        "agent_id" => ctx.router_agent_id,
        "reply_to_message_id" => root_personal["message_id"],
        "thread_root_message_id" => root_personal["message_id"],
        "content" => [%{"type" => "text", "text" => "personal reply"}]
      })

    # 2. Create a second (Team-style) Workspace for the same user with its own Router chat
    team_tenant = Ids.new_tenant_id()
    team_group = Ids.new_group_id(team_tenant)
    team_router_id = Ids.new_conversation_id()
    team_router_agent_id = Ids.new_agent_id(team_group)

    team_ws =
      Repo.insert!(%Workspace{
        id: "wsp_team_thr_#{SystemsRuntime.Proc.unique_integer([:positive])}",
        owner_user_id: ctx.user["id"],
        billing_owner_id: ctx.user["id"],
        salix_tenant_id: team_tenant,
        salix_group_id: team_group,
        group_generation: "team-thr",
        salix_router_agent_id: team_router_agent_id,
        status: "active",
        router_notification_state: %{
          "conversation_id" => team_router_id,
          "observed_seq" => 0,
          "read_seq" => 0,
          "total_count" => 0,
          "read_count" => 0,
          "latest_seq" => 0,
          "latest_message_id" => nil,
          "latest_preview" => nil,
          "pending" => false
        }
      })

    Repo.insert!(%WorkspaceMembership{
      workspace_id: team_ws.id,
      user_id: ctx.user["id"],
      role: "owner",
      status: "active"
    })

    team_scope = ConversationPGStore.new(team_group, team_router_id)

    {:ok, :inserted, _, _} =
      ConversationPGStore.create(team_scope, %{
        "agent_group_id" => team_group,
        "conversation_id" => team_router_id,
        "kind" => "user_chat",
        "title" => "Team Router",
        "status" => "active",
        "created_at" => SystemsClock.system_time(:millisecond),
        "updated_at" => SystemsClock.system_time(:millisecond)
      })

    team_ctx = %{ctx | pg_scope: team_scope, router_agent_id: team_router_agent_id}

    root_team =
      append_msg!(team_ctx, %{"content" => [%{"type" => "text", "text" => "team root"}]})

    _reply_team =
      append_msg!(team_ctx, %{
        "actor_type" => "agent",
        "agent_id" => team_router_agent_id,
        "reply_to_message_id" => root_team["message_id"],
        "thread_root_message_id" => root_team["message_id"],
        "content" => [%{"type" => "text", "text" => "team reply"}]
      })

    # Reading Personal thread does NOT affect Team workspace's unread_thread_count
    personal_base = "/v1/comma/groups/#{ctx.group}/conversations/#{ctx.router_id}"
    team_base = "/v1/comma/groups/#{team_group}/conversations/#{team_router_id}"

    conn_read =
      authed_conn(
        :post,
        "#{personal_base}/threads/#{root_personal["message_id"]}/read",
        ctx.session,
        %{
          "read_seq" => reply_personal["seq"]
        }
      )

    assert conn_read.status == 200
    assert Jason.decode!(conn_read.resp_body)["unread_thread_count"] == 0

    Process.put(:test_router_id, team_router_id)
    conn_team_list = authed_conn(:get, "#{team_base}/threads", ctx.session)
    assert conn_team_list.status == 200
    assert Jason.decode!(conn_team_list.resp_body)["unread_thread_count"] == 1

    # 3. Suspended workspace fails closed on /threads* read & write
    Repo.update_all(
      Ecto.Query.from(w in Workspace, where: w.id == ^team_ws.id),
      set: [status: "suspended"]
    )

    assert authed_conn(:get, "#{team_base}/threads", ctx.session).status in [403, 404, 503]

    assert authed_conn(
             :post,
             "#{team_base}/threads/#{root_team["message_id"]}/read",
             ctx.session,
             %{"read_seq" => 2}
           ).status in [403, 404, 503]

    # 4. Unrelated user (e.g. Task Request sender or Collaborator-only member) is denied on host's /threads*
    Process.put(:test_router_id, ctx.router_id)

    {:ok, outsider} =
      Accounts.create_user(%{
        "email" => "outsider-#{SystemsRuntime.Proc.unique_integer([:positive])}@example.test"
      })

    {:ok, outsider_session} = Accounts.create_session(outsider["id"])

    assert authed_conn(:get, "#{personal_base}/threads", outsider_session).status in [403, 404]

    assert authed_conn(
             :get,
             "#{personal_base}/threads/#{root_personal["message_id"]}/messages",
             outsider_session
           ).status in [403, 404]

    assert authed_conn(
             :post,
             "#{personal_base}/threads/#{root_personal["message_id"]}/read",
             outsider_session,
             %{"read_seq" => 2}
           ).status in [403, 404]

    assert authed_conn(
             :put,
             "#{personal_base}/threads/#{root_personal["message_id"]}/mute",
             outsider_session,
             %{"muted" => true}
           ).status in [403, 404]

    assert authed_conn(:post, "#{personal_base}/threads/read-all", outsider_session, %{}).status in [
             403,
             404
           ]

    # 5. agent_task (e.g. Collaborative Task): /threads* rejected (400 unsupported_for_kind),
    #    no rows in salix_conversation_threads, and scope=main does NOT fold replies
    task_id = Ids.new_conversation_id()
    task_scope = ConversationPGStore.new(ctx.group, task_id)

    {:ok, :inserted, _, _} =
      ConversationPGStore.create(task_scope, %{
        "agent_group_id" => ctx.group,
        "conversation_id" => task_id,
        "kind" => "agent_task",
        "title" => "Collab Task",
        "status" => "active",
        "created_at" => SystemsClock.system_time(:millisecond),
        "updated_at" => SystemsClock.system_time(:millisecond)
      })

    task_ctx = %{ctx | pg_scope: task_scope}

    task_root =
      append_msg!(task_ctx, %{"content" => [%{"type" => "text", "text" => "task root"}]})

    task_reply =
      append_msg!(task_ctx, %{
        "actor_type" => "agent",
        "agent_id" => ctx.router_agent_id,
        "reply_to_message_id" => task_root["message_id"],
        "thread_root_message_id" => task_root["message_id"],
        "content" => [%{"type" => "text", "text" => "task reply"}]
      })

    # Zero projection rows in salix_conversation_threads for agent_task
    %{rows: [[task_thread_rows]]} =
      SalixStore.Repo.query!(
        "SELECT count(*) FROM salix_conversation_threads WHERE group_id = $1 AND conversation_id = $2",
        [ctx.group, task_id]
      )

    assert task_thread_rows == 0

    task_base = "/v1/comma/groups/#{ctx.group}/conversations/#{task_id}"
    assert authed_conn(:get, "#{task_base}/threads", ctx.session).status in [400, 404]

    assert authed_conn(
             :post,
             "#{task_base}/threads/#{task_root["message_id"]}/read",
             ctx.session,
             %{"read_seq" => 2}
           ).status in [400, 404]

    # scope=main on agent_task falls back to all (does NOT fold replies)
    conn_task_msgs = authed_conn(:get, "#{task_base}/messages?scope=main&limit=10", ctx.session)
    assert conn_task_msgs.status == 200
    task_msgs = Jason.decode!(conn_task_msgs.resp_body)["data"]

    assert Enum.map(task_msgs, & &1["message_id"]) == [
             task_root["message_id"],
             task_reply["message_id"]
           ]
  end

  test "P0-3, P1-3, P1-4, P1-7: SSE suppresses internal agent_input, reply_id returns 400, restricted session 403, GuestRoutes allow /threads*, signal platform allowed",
       ctx do
    root = append_msg!(ctx, %{"content" => [%{"type" => "text", "text" => "root"}]})

    reply =
      append_msg!(ctx, %{
        "actor_type" => "agent",
        "agent_id" => ctx.router_agent_id,
        "reply_to_message_id" => root["message_id"],
        "thread_root_message_id" => root["message_id"],
        "content" => [%{"type" => "text", "text" => "reply"}]
      })

    internal_msg =
      append_msg!(ctx, %{
        "actor_type" => "system",
        "user_id" => nil,
        "content" => [%{"type" => "text", "text" => "internal prompt"}],
        "reply_to_message_id" => root["message_id"],
        "thread_root_message_id" => root["message_id"],
        "agent_input" => %{"kind" => "wake", "content" => "secret internal"}
      })

    internal_root =
      append_msg!(ctx, %{
        "actor_type" => "system",
        "user_id" => nil,
        "content" => [%{"type" => "text", "text" => "internal root prompt"}],
        "agent_input" => %{"kind" => "wake", "content" => "secret internal root"}
      })

    base = "/v1/comma/groups/#{ctx.group}/conversations/#{ctx.router_id}"

    # P0-3 & P1-5: reply_id as root -> 400; internal agent_input as root -> 404 on read/messages/mute
    assert authed_conn(:get, "#{base}/threads/#{reply["message_id"]}/messages", ctx.session).status ==
             400

    assert authed_conn(
             :get,
             "#{base}/threads/#{internal_msg["message_id"]}/messages",
             ctx.session
           ).status == 404

    assert authed_conn(
             :post,
             "#{base}/threads/#{internal_root["message_id"]}/read",
             ctx.session,
             %{"read_seq" => internal_root["seq"]}
           ).status == 404

    assert authed_conn(
             :put,
             "#{base}/threads/#{internal_root["message_id"]}/mute",
             ctx.session,
             %{"muted" => true}
           ).status == 404

    # P0-3: SSE must NOT emit `event: message` for internal agent_input
    Process.put(:sse_live_message_event, internal_msg)

    conn_sse =
      authed_conn(:get, "#{base}/events?message_limit=24&scope=main&wait=10", ctx.session)

    assert conn_sse.status == 200
    sse_events = parse_sse_events(conn_sse.resp_body)
    refute Enum.any?(sse_events, fn {name, _} -> name == "message" end)

    # P1-3: restricted session gets 403 on write endpoints
    {:ok, restricted} =
      Accounts.create_session(ctx.user["id"], restricted: true, session_source: "ops_api")

    assert authed_conn(:post, "#{base}/threads/#{root["message_id"]}/read", restricted, %{
             "read_seq" => reply["seq"]
           }).status == 403

    assert authed_conn(:put, "#{base}/threads/#{root["message_id"]}/mute", restricted, %{
             "muted" => true
           }).status == 403

    assert authed_conn(:post, "#{base}/threads/read-all", restricted, %{}).status == 403

    # P1-7: signal platform filter accepted, unknown platform rejected with 400
    assert authed_conn(:get, "#{base}/threads?platform=signal", ctx.session).status == 200
    assert authed_conn(:get, "#{base}/threads?platform=nonexistent", ctx.session).status == 400

    # P1-4: GuestRoutes allow all 5 /threads* routes
    assert CommaWeb.GuestRoutes.allowed?("GET", "#{base}/threads")
    assert CommaWeb.GuestRoutes.allowed?("GET", "#{base}/threads/#{root["message_id"]}/messages")
    assert CommaWeb.GuestRoutes.allowed?("POST", "#{base}/threads/read-all")
    assert CommaWeb.GuestRoutes.allowed?("POST", "#{base}/threads/#{root["message_id"]}/read")
    assert CommaWeb.GuestRoutes.allowed?("PUT", "#{base}/threads/#{root["message_id"]}/mute")
  end

  test "HTTP /threads, /threads/:root/messages, and /messages thread_summary expose live task_title and task_conversation_id",
       ctx do
    task_id = Ids.new_conversation_id()
    task_scope = ConversationPGStore.new(ctx.group, task_id)
    now = SystemsClock.system_time(:millisecond)

    {:ok, :inserted, _, task_rev} =
      ConversationPGStore.create(task_scope, %{
        "agent_group_id" => ctx.group,
        "conversation_id" => task_id,
        "kind" => "agent_task",
        "title" => "Initial Deploy Task",
        "status" => "active",
        "created_at" => now,
        "updated_at" => now
      })

    root = append_msg!(ctx, %{"content" => [%{"type" => "text", "text" => "Ship the fix"}]})

    _reply =
      append_msg!(ctx, %{
        "actor_type" => "agent",
        "agent_id" => ctx.router_agent_id,
        "agent_name" => "Comma",
        "reply_to_message_id" => root["message_id"],
        "thread_root_message_id" => root["message_id"],
        "content" => [
          %{"type" => "text", "text" => "On it:"},
          %{
            "type" => "conversation_ref",
            "kind" => "agent_task",
            "conversation_id" => task_id
          }
        ]
      })

    # Rename task to verify real-time title across all 3 endpoints
    {:ok, _, _, _} =
      ConversationPGStore.update(task_scope, task_rev, fn conv ->
        Map.put(conv, "title", "Live Renamed Deploy Task")
      end)

    base = "/v1/comma/groups/#{ctx.group}/conversations/#{ctx.router_id}"

    conn_list = authed_conn(:get, "#{base}/threads", ctx.session)
    assert conn_list.status == 200
    [thread_item] = Jason.decode!(conn_list.resp_body)["data"]
    assert thread_item["task_conversation_id"] == task_id
    assert thread_item["task_title"] == "Live Renamed Deploy Task"

    conn_thread = authed_conn(:get, "#{base}/threads/#{root["message_id"]}/messages", ctx.session)
    assert conn_thread.status == 200
    thread_summary = Jason.decode!(conn_thread.resp_body)["thread_summary"]
    assert thread_summary["task_conversation_id"] == task_id
    assert thread_summary["task_title"] == "Live Renamed Deploy Task"

    conn_msgs = authed_conn(:get, "#{base}/messages?scope=main", ctx.session)
    assert conn_msgs.status == 200

    root_in_main =
      Jason.decode!(conn_msgs.resp_body)["data"]
      |> Enum.find(&(&1["message_id"] == root["message_id"]))

    assert root_in_main["thread_summary"]["task_conversation_id"] == task_id
    assert root_in_main["thread_summary"]["task_title"] == "Live Renamed Deploy Task"
  end

  test "agent_task draft state skips resolve_draft_thread_root_message_id and omits thread_root_message_id",
       ctx do
    task_id = Ids.new_conversation_id()
    msg_id = Ids.new_message_id()
    participant_id = Ids.new_participant_id()

    {:ok, encoded_source_id} =
      SalixIM.ConversationSourceIdentity.encode(task_id, msg_id, participant_id)

    Process.put(:track_message_reads, true)
    Process.put(:message_read_count, 0)

    response_key = "rsp_" <> Base.url_encode64(<<2::144>>, padding: false)

    draft = %{
      "response_key" => response_key,
      "revision" => 1,
      "source_message_ids" => [encoded_source_id],
      "text" => "Working"
    }

    {:ok, ws_map} = Comma.Workspaces.get(ctx.workspace.id)

    stream_context = %{
      conversation_id: task_id,
      kind: "agent_task",
      source_conversation_id: task_id,
      participant_id: participant_id,
      workspace: ws_map
    }

    state = CommaWeb.Router.participant_draft_state(draft, stream_context)
    assert is_map(state)
    assert state.thread_root_message_id == nil
    assert Process.get(:message_read_count) == 0
  end

  test "GET /messages?scope=main and GET /events?scope=main return question_answers sidecar without mixing into data/messages",
       ctx do
    q_msg =
      append_msg!(ctx, %{
        "actor_type" => "agent",
        "agent_id" => ctx.router_agent_id,
        "content" => [
          %{
            "type" => "question",
            "prompt" => "Proceed with rollout?",
            "choices" => [%{"id" => "c1", "label" => "Proceed"}]
          }
        ]
      })

    ans_msg =
      append_msg!(ctx, %{
        "actor_type" => "user",
        "reply_to_message_id" => q_msg["message_id"],
        "thread_root_message_id" => q_msg["message_id"],
        "client_request_id" => "question-answer:" <> q_msg["message_id"],
        "request_identity" => "client_request:question-answer:" <> q_msg["message_id"],
        "content" => [
          %{"type" => "text", "text" => "Proceed"},
          %{
            "type" => "question_answer",
            "question_message_id" => q_msg["message_id"],
            "choice_ids" => ["c1"]
          }
        ]
      })

    base = "/v1/comma/groups/#{ctx.group}/conversations/#{ctx.router_id}"

    # 1. GET /messages?scope=main
    conn_msgs = authed_conn(:get, "#{base}/messages?scope=main", ctx.session)
    assert conn_msgs.status == 200
    body = Jason.decode!(conn_msgs.resp_body)
    assert Enum.map(body["data"], & &1["message_id"]) == [q_msg["message_id"]]
    assert Enum.map(body["question_answers"], & &1["message_id"]) == [ans_msg["message_id"]]

    # 2. GET /events?scope=main&wait=0 SSE snapshot
    conn_sse = authed_conn(:get, "#{base}/events?scope=main&wait=0", ctx.session)
    assert conn_sse.status == 200

    snapshot_json =
      conn_sse.resp_body
      |> String.split("\n\n", trim: true)
      |> Enum.find_value(fn frame ->
        if String.contains?(frame, "event: snapshot") do
          frame
          |> String.split("\n")
          |> Enum.find_value(fn
            "data: " <> json -> json
            _ -> nil
          end)
        end
      end)

    assert is_binary(snapshot_json)
    snapshot = Jason.decode!(snapshot_json)
    assert Enum.map(snapshot["messages"], & &1["message_id"]) == [q_msg["message_id"]]
    assert Enum.map(snapshot["question_answers"], & &1["message_id"]) == [ans_msg["message_id"]]

    # 3. GET /events?scope=main&after_seq=<q_seq>&open_question_ids=<q_id>&wait=0 returns incremental folded question_answers with empty messages
    conn_sse_inc =
      authed_conn(
        :get,
        "#{base}/events?scope=main&after_seq=#{q_msg["seq"]}&open_question_ids=#{q_msg["message_id"]}&wait=0",
        ctx.session
      )

    assert conn_sse_inc.status == 200

    inc_snapshot =
      conn_sse_inc.resp_body
      |> String.split("\n\n", trim: true)
      |> Enum.find_value(fn frame ->
        if String.contains?(frame, "event: snapshot") do
          frame
          |> String.split("\n")
          |> Enum.find_value(fn
            "data: " <> json -> Jason.decode!(json)
            _ -> nil
          end)
        end
      end)

    assert inc_snapshot["messages"] == []

    assert Enum.map(inc_snapshot["question_answers"], & &1["message_id"]) == [
             ans_msg["message_id"]
           ]

    # 4. Long thread (>50 replies): GET /threads/:root_id/messages forwards question_answers sidecar
    for i <- 1..55 do
      append_msg!(ctx, %{
        "actor_type" => "agent",
        "agent_id" => ctx.router_agent_id,
        "reply_to_message_id" => q_msg["message_id"],
        "thread_root_message_id" => q_msg["message_id"],
        "content" => [%{"type" => "text", "text" => "reply #{i}"}]
      })
    end

    # Ordinary user direct reply on tail page must NOT shadow off-page explicit answer
    append_msg!(ctx, %{
      "actor_type" => "user",
      "user_id" => ctx.user["id"],
      "reply_to_message_id" => q_msg["message_id"],
      "thread_root_message_id" => q_msg["message_id"],
      "content" => [%{"type" => "text", "text" => "Tail direct reply"}]
    })

    conn_thread =
      authed_conn(:get, "#{base}/threads/#{q_msg["message_id"]}/messages?limit=50", ctx.session)

    assert conn_thread.status == 200
    thread_body = Jason.decode!(conn_thread.resp_body)
    refute Enum.any?(thread_body["data"], &(&1["message_id"] == ans_msg["message_id"]))

    assert Enum.map(thread_body["question_answers"], & &1["message_id"]) == [
             ans_msg["message_id"]
           ]

    # 5. Real ConversationActor write path: independent: true answer is marked silent (no empty thread) and Step 1 hits after 55 replies
    real_tenant = SalixAgent.TestSupport.new_tenant_id()
    real_group = Ids.new_group_id(real_tenant)
    SalixAgent.TestSupport.create_control_group!(real_group, %{"name" => "Question Write Path"})

    real_router =
      SalixAgent.TestSupport.create_control_agent_in_group!(real_tenant, real_group, %{
        "name" => "Router",
        "role" => "router"
      })

    real_router_id = real_router["agent_id"]

    {:ok, _group} =
      SalixStore.CasRecord.update(SalixStore.Keys.ctl_group(real_group), fn group ->
        Map.put(group, "router_agent_id", real_router_id)
      end)

    {:ok, real_conv} =
      SalixIM.ConversationInput.create_group_conversation(real_group, %{
        "kind" => "user_chat",
        "title" => "Real Router",
        "participants" => [
          %{
            "actor_type" => "user",
            "user_id" => ctx.user["id"],
            "state" => "active",
            "notification_filter" => %{"messages" => "all", "statuses" => "none"}
          },
          %{
            "actor_type" => "agent",
            "agent_id" => real_router_id,
            "state" => "active",
            "notification_filter" => %{"messages" => "all", "statuses" => "none"}
          }
        ]
      })

    real_conv_id = real_conv["conversation_id"]
    real_scope = ConversationPGStore.new(real_group, real_conv_id)

    # Append an independent: true question (as server mark_independent/1 produces)
    {:ok, conv, rev} = ConversationPGStore.read(real_scope)
    q_indep_id = Ids.new_message_id()

    {:ok, :inserted, _updated, inserted_indep, _next_rev} =
      ConversationPGStore.append(real_scope, {conv, rev}, %{
        "message_id" => q_indep_id,
        "thread_root_message_id" => q_indep_id,
        "actor_type" => "agent",
        "agent_id" => real_router_id,
        "created_at" => SystemsClock.system_time(:millisecond) + 1000,
        "content" => [
          %{
            "type" => "question",
            "prompt" => "Independent confirm?",
            "independent" => true,
            "choices" => [%{"id" => "c1", "label" => "Confirm"}]
          }
        ]
      })

    q_indep_marked = inserted_indep[:appended_message]

    {:ok, ans_indep} =
      SalixIM.ConversationServer.append_group_conversation_message(real_group, real_conv_id, %{
        "actor_type" => "user",
        "user_id" => ctx.user["id"],
        "client_request_id" => "question-answer:" <> q_indep_marked["message_id"],
        "reply_to_message_id" => q_indep_marked["message_id"],
        "delivery_filter" => %{"participant_ids" => []},
        "content" => [
          %{"type" => "text", "text" => "Confirm"},
          %{
            "type" => "question_answer",
            "question_message_id" => q_indep_marked["message_id"],
            "choice_ids" => ["c1"]
          }
        ]
      })

    {:ok, stored_ans_indep} =
      ConversationPGStore.message_by_id(real_scope, ans_indep["message_id"])

    assert get_in(stored_ans_indep, ["metadata", "silent_question_answer"]) == true

    {:ok, real_threads} =
      SalixIM.Conversations.list_group_conversation_threads(real_group, real_conv_id, [])

    refute q_indep_marked["message_id"] in Enum.map(real_threads["data"], & &1["root_message_id"])

    # skip_behavior: "dismiss" skip and action: "close" choice are marked silent_question_answer by ConversationActor
    {:ok, q_dismiss_marked} =
      SalixIM.ConversationServer.append_group_conversation_message(real_group, real_conv_id, %{
        "actor_type" => "agent",
        "agent_id" => real_router_id,
        "delivery_filter" => %{"participant_ids" => []},
        "content" => [
          %{
            "type" => "question",
            "prompt" => "Need follow-up?",
            "skip_behavior" => "dismiss",
            "choices" => [
              %{"id" => "act", "label" => "Follow up"},
              %{"id" => "dismiss", "label" => "Dismiss", "action" => "close"}
            ]
          }
        ]
      })

    {:ok, ans_dismiss_marked} =
      SalixIM.ConversationServer.append_group_conversation_message(real_group, real_conv_id, %{
        "actor_type" => "user",
        "user_id" => ctx.user["id"],
        "client_request_id" => "question-answer:" <> q_dismiss_marked["message_id"],
        "reply_to_message_id" => q_dismiss_marked["message_id"],
        "delivery_filter" => %{"participant_ids" => []},
        "content" => [
          %{"type" => "text", "text" => "Dismissed."},
          %{
            "type" => "question_answer",
            "question_message_id" => q_dismiss_marked["message_id"],
            "choice_ids" => [],
            "skipped" => true
          }
        ]
      })

    {:ok, stored_ans_dismiss} =
      ConversationPGStore.message_by_id(real_scope, ans_dismiss_marked["message_id"])

    assert get_in(stored_ans_dismiss, ["metadata", "silent_question_answer"]) == true

    {:ok, q_close_marked} =
      SalixIM.ConversationServer.append_group_conversation_message(real_group, real_conv_id, %{
        "actor_type" => "agent",
        "agent_id" => real_router_id,
        "delivery_filter" => %{"participant_ids" => []},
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

    {:ok, ans_close_marked} =
      SalixIM.ConversationServer.append_group_conversation_message(real_group, real_conv_id, %{
        "actor_type" => "user",
        "user_id" => ctx.user["id"],
        "client_request_id" => "question-answer:" <> q_close_marked["message_id"],
        "reply_to_message_id" => q_close_marked["message_id"],
        "delivery_filter" => %{"participant_ids" => []},
        "content" => [
          %{"type" => "text", "text" => "Not mine"},
          %{
            "type" => "question_answer",
            "question_message_id" => q_close_marked["message_id"],
            "choice_ids" => ["not_mine"],
            "skipped" => false
          }
        ]
      })

    {:ok, stored_ans_close} =
      ConversationPGStore.message_by_id(real_scope, ans_close_marked["message_id"])

    assert get_in(stored_ans_close, ["metadata", "silent_question_answer"]) == true

    {:ok, real_threads_after_dismiss} =
      SalixIM.Conversations.list_group_conversation_threads(real_group, real_conv_id, [])

    thread_roots = Enum.map(real_threads_after_dismiss["data"], & &1["root_message_id"])
    refute q_dismiss_marked["message_id"] in thread_roots
    refute q_close_marked["message_id"] in thread_roots

    # Independent question answer WITH content attachment (image/file block) must NOT be marked silent
    {:ok, conv2, rev2} = ConversationPGStore.read(real_scope)
    q_indep_att_id = Ids.new_message_id()

    {:ok, :inserted, _updated, inserted_att, _next_rev} =
      ConversationPGStore.append(real_scope, {conv2, rev2}, %{
        "message_id" => q_indep_att_id,
        "thread_root_message_id" => q_indep_att_id,
        "actor_type" => "agent",
        "agent_id" => real_router_id,
        "created_at" => SystemsClock.system_time(:millisecond) + 2000,
        "content" => [
          %{
            "type" => "question",
            "prompt" => "Independent with file?",
            "independent" => true,
            "choices" => [%{"id" => "c1", "label" => "Confirm"}]
          }
        ]
      })

    q_indep_att = inserted_att[:appended_message]

    {:ok, ans_indep_att} =
      SalixIM.ConversationServer.append_group_conversation_message(real_group, real_conv_id, %{
        "actor_type" => "user",
        "user_id" => ctx.user["id"],
        "client_request_id" => "question-answer:" <> q_indep_att["message_id"],
        "reply_to_message_id" => q_indep_att["message_id"],
        "delivery_filter" => %{"participant_ids" => []},
        "content" => [
          %{"type" => "text", "text" => "Confirm with file"},
          %{"type" => "file", "file_name" => "spec.pdf", "mime_type" => "application/pdf"},
          %{
            "type" => "question_answer",
            "question_message_id" => q_indep_att["message_id"],
            "choice_ids" => ["c1"]
          }
        ]
      })

    {:ok, stored_ans_att} =
      ConversationPGStore.message_by_id(real_scope, ans_indep_att["message_id"])

    refute get_in(stored_ans_att, ["metadata", "silent_question_answer"]) == true

    {:ok, real_threads_after_att} =
      SalixIM.Conversations.list_group_conversation_threads(real_group, real_conv_id, [])

    assert q_indep_att["message_id"] in Enum.map(
             real_threads_after_att["data"],
             & &1["root_message_id"]
           )

    {:ok, q_late} =
      SalixIM.ConversationServer.append_group_conversation_message(real_group, real_conv_id, %{
        "actor_type" => "agent",
        "agent_id" => real_router_id,
        "delivery_filter" => %{"participant_ids" => []},
        "content" => [
          %{
            "type" => "question",
            "prompt" => "Late Step 1?",
            "choices" => [%{"id" => "c1", "label" => "Yes"}]
          }
        ]
      })

    for i <- 1..55 do
      {:ok, _} =
        SalixIM.ConversationServer.append_group_conversation_message(real_group, real_conv_id, %{
          "actor_type" => "agent",
          "agent_id" => real_router_id,
          "reply_to_message_id" => q_late["message_id"],
          "delivery_filter" => %{"participant_ids" => []},
          "content" => [%{"type" => "text", "text" => "chatter #{i}"}]
        })
    end

    {:ok, ans_late} =
      SalixIM.ConversationServer.append_group_conversation_message(real_group, real_conv_id, %{
        "actor_type" => "user",
        "user_id" => ctx.user["id"],
        "client_request_id" => "question-answer:" <> q_late["message_id"],
        "reply_to_message_id" => q_late["message_id"],
        "delivery_filter" => %{"participant_ids" => []},
        "content" => [
          %{"type" => "text", "text" => "Yes"},
          %{
            "type" => "question_answer",
            "question_message_id" => q_late["message_id"],
            "choice_ids" => ["c1"]
          }
        ]
      })

    {:ok, real_main_page} =
      SalixIM.Conversations.list_group_conversation_message_page(real_group, real_conv_id,
        scope: "main"
      )

    late_answers = real_main_page["question_answers"] || []
    assert Enum.any?(late_answers, &(&1["message_id"] == ans_late["message_id"]))
    assert Enum.any?(late_answers, &(&1["message_id"] == ans_indep["message_id"]))
  end

  test "GET /messages and GET /events with scope=main and open_question_ids return ordinary direct reply R2 even after 250 folded agent replies + new root",
       ctx do
    q1 =
      append_msg!(ctx, %{
        "actor_type" => "agent",
        "agent_id" => ctx.router_agent_id,
        "content" => [
          %{
            "type" => "question",
            "prompt" => "Ordinary question?",
            "choices" => [%{"id" => "c1", "label" => "Yes"}]
          }
        ]
      })

    # Ordinary direct reply R2 (no question_answer block, no canonical request_identity)
    r2 =
      append_msg!(ctx, %{
        "actor_type" => "user",
        "reply_to_message_id" => q1["message_id"],
        "thread_root_message_id" => q1["message_id"],
        "content" => [%{"type" => "text", "text" => "Let's do it tomorrow"}]
      })

    for i <- 1..250 do
      append_msg!(ctx, %{
        "actor_type" => "agent",
        "agent_id" => ctx.router_agent_id,
        "reply_to_message_id" => q1["message_id"],
        "thread_root_message_id" => q1["message_id"],
        "content" => [%{"type" => "text", "text" => "folded agent follow-up #{i}"}]
      })
    end

    m253 =
      append_msg!(ctx, %{
        "actor_type" => "agent",
        "agent_id" => ctx.router_agent_id,
        "content" => [%{"type" => "text", "text" => "New root after 250 replies"}]
      })

    base = "/v1/comma/groups/#{ctx.group}/conversations/#{ctx.router_id}"

    conn_msgs =
      authed_conn(
        :get,
        "#{base}/messages?scope=main&after=#{q1["seq"]}&open_question_ids=#{q1["message_id"]}",
        ctx.session
      )

    assert conn_msgs.status == 200
    body = Jason.decode!(conn_msgs.resp_body)
    assert Enum.map(body["data"], & &1["message_id"]) == [m253["message_id"]]
    assert Enum.map(body["question_answers"], & &1["message_id"]) == [r2["message_id"]]

    conn_sse =
      authed_conn(
        :get,
        "#{base}/events?scope=main&after_seq=#{q1["seq"]}&open_question_ids=#{q1["message_id"]}&wait=0",
        ctx.session
      )

    assert conn_sse.status == 200

    {_ev, snapshot} =
      conn_sse.resp_body
      |> parse_sse_events()
      |> Enum.find(fn {name, _} -> name == "snapshot" end)

    assert Enum.map(snapshot["messages"], & &1["message_id"]) == [m253["message_id"]]
    assert Enum.map(snapshot["question_answers"], & &1["message_id"]) == [r2["message_id"]]
  end

  test "GET /messages and GET /events with scope=main return 56th ordinary direct reply after 55 agent replies on incremental catch-up and fresh reopen",
       ctx do
    q1 =
      append_msg!(ctx, %{
        "actor_type" => "agent",
        "agent_id" => ctx.router_agent_id,
        "content" => [
          %{
            "type" => "question",
            "prompt" => "Late direct reply?",
            "choices" => [%{"id" => "c1", "label" => "Yes"}]
          }
        ]
      })

    for i <- 1..55 do
      append_msg!(ctx, %{
        "actor_type" => "agent",
        "agent_id" => ctx.router_agent_id,
        "reply_to_message_id" => q1["message_id"],
        "thread_root_message_id" => q1["message_id"],
        "content" => [%{"type" => "text", "text" => "agent reply #{i}"}]
      })
    end

    r56 =
      append_msg!(ctx, %{
        "actor_type" => "user",
        "reply_to_message_id" => q1["message_id"],
        "thread_root_message_id" => q1["message_id"],
        "content" => [%{"type" => "text", "text" => "56th ordinary direct reply"}]
      })

    new_root =
      append_msg!(ctx, %{
        "actor_type" => "agent",
        "agent_id" => ctx.router_agent_id,
        "content" => [%{"type" => "text", "text" => "New root after R56"}]
      })

    base = "/v1/comma/groups/#{ctx.group}/conversations/#{ctx.router_id}"

    # 1. Incremental HTTP GET /messages?scope=main&after=...&open_question_ids=Q1
    conn_inc =
      authed_conn(
        :get,
        "#{base}/messages?scope=main&after=#{q1["seq"]}&open_question_ids=#{q1["message_id"]}",
        ctx.session
      )

    assert conn_inc.status == 200
    inc_body = Jason.decode!(conn_inc.resp_body)
    assert Enum.map(inc_body["data"], & &1["message_id"]) == [new_root["message_id"]]
    assert Enum.map(inc_body["question_answers"], & &1["message_id"]) == [r56["message_id"]]

    # 2. Incremental SSE GET /events?scope=main&after_seq=...&open_question_ids=Q1
    conn_sse =
      authed_conn(
        :get,
        "#{base}/events?scope=main&after_seq=#{q1["seq"]}&open_question_ids=#{q1["message_id"]}&wait=0",
        ctx.session
      )

    assert conn_sse.status == 200

    {_ev, snapshot} =
      conn_sse.resp_body
      |> parse_sse_events()
      |> Enum.find(fn {name, _} -> name == "snapshot" end)

    assert Enum.map(snapshot["messages"], & &1["message_id"]) == [new_root["message_id"]]
    assert Enum.map(snapshot["question_answers"], & &1["message_id"]) == [r56["message_id"]]

    # 3. Fresh reopen GET /messages?scope=main
    conn_fresh = authed_conn(:get, "#{base}/messages?scope=main", ctx.session)
    assert conn_fresh.status == 200
    fresh_body = Jason.decode!(conn_fresh.resp_body)

    assert Enum.map(fresh_body["data"], & &1["message_id"]) == [
             q1["message_id"],
             new_root["message_id"]
           ]

    assert Enum.map(fresh_body["question_answers"], & &1["message_id"]) == [r56["message_id"]]
  end

  test "GET /threads/:root_id/messages returns 503 question_state_indexing before backfill, returns earliest winning explicit answer sidecar over tail B(c2) after backfill, and omits sidecar when winner is on a has_older=true page",
       ctx do
    q_root =
      append_msg!(ctx, %{
        "actor_type" => "agent",
        "agent_id" => ctx.router_agent_id,
        "content" => [
          %{
            "type" => "question",
            "prompt" => "Pick first?",
            "choices" => [
              %{"id" => "c1", "label" => "First"},
              %{"id" => "c2", "label" => "Second"}
            ]
          }
        ]
      })

    # Put 10 earlier replies before ans_a so a page containing ans_a still has has_older == true
    for i <- 1..10 do
      append_msg!(ctx, %{
        "actor_type" => "agent",
        "agent_id" => ctx.router_agent_id,
        "reply_to_message_id" => q_root["message_id"],
        "thread_root_message_id" => q_root["message_id"],
        "content" => [%{"type" => "text", "text" => "Before A #{i}"}]
      })
    end

    ans_a =
      append_msg!(ctx, %{
        "actor_type" => "user",
        "user_id" => ctx.user["id"],
        "client_request_id" => "custom-first-ans",
        "reply_to_message_id" => q_root["message_id"],
        "thread_root_message_id" => q_root["message_id"],
        "content" => [
          %{"type" => "text", "text" => "First"},
          %{
            "type" => "question_answer",
            "question_message_id" => q_root["message_id"],
            "choice_ids" => ["c1"]
          }
        ]
      })

    for i <- 1..55 do
      append_msg!(ctx, %{
        "actor_type" => "agent",
        "agent_id" => ctx.router_agent_id,
        "reply_to_message_id" => q_root["message_id"],
        "thread_root_message_id" => q_root["message_id"],
        "content" => [%{"type" => "text", "text" => "Follow-up #{i}"}]
      })
    end

    ans_b =
      append_msg!(ctx, %{
        "actor_type" => "user",
        "user_id" => ctx.user["id"],
        "client_request_id" => "question-answer:" <> q_root["message_id"],
        "request_identity" => "client_request:question-answer:" <> q_root["message_id"],
        "reply_to_message_id" => q_root["message_id"],
        "thread_root_message_id" => q_root["message_id"],
        "content" => [
          %{"type" => "text", "text" => "Second"},
          %{
            "type" => "question_answer",
            "question_message_id" => q_root["message_id"],
            "choice_ids" => ["c2"]
          }
        ]
      })

    base = "/v1/comma/groups/#{ctx.group}/conversations/#{ctx.router_id}"

    # 0. Before question_state backfill catches up -> 503 question_state_indexing on long question-root thread
    SalixStore.Repo.query!(
      "UPDATE salix_conversations SET question_state_indexed_seq = 0 WHERE group_id = $1 AND conversation_id = $2",
      [ctx.group, ctx.router_id]
    )

    conn_503 =
      authed_conn(:get, "#{base}/threads/#{q_root["message_id"]}/messages?limit=50", ctx.session)

    assert conn_503.status == 503
    assert Jason.decode!(conn_503.resp_body)["error"] == "question_state_indexing"

    SalixStore.Repo.query!(
      "UPDATE salix_conversations SET question_state_indexed_seq = message_tail_seq WHERE group_id = $1 AND conversation_id = $2",
      [ctx.group, ctx.router_id]
    )

    # 1. Tail page (contains later ans_b, has_older: true) MUST still return earliest ans_a as sidecar
    conn_tail =
      authed_conn(:get, "#{base}/threads/#{q_root["message_id"]}/messages?limit=50", ctx.session)

    assert conn_tail.status == 200
    tail_body = Jason.decode!(conn_tail.resp_body)
    assert tail_body["has_older"] == true
    assert Enum.any?(tail_body["data"], &(&1["message_id"] == ans_b["message_id"]))
    assert Enum.map(tail_body["question_answers"], & &1["message_id"]) == [ans_a["message_id"]]

    # 2. Page that contains winning ans_a AND has_older: true omits redundant question_answers sidecar
    conn_mid =
      authed_conn(
        :get,
        "#{base}/threads/#{q_root["message_id"]}/messages?before=#{ans_a["seq"] + 3}&limit=5",
        ctx.session
      )

    assert conn_mid.status == 200
    mid_body = Jason.decode!(conn_mid.resp_body)
    assert mid_body["has_older"] == true
    assert Enum.any?(mid_body["data"], &(&1["message_id"] == ans_a["message_id"]))
    refute Map.has_key?(mid_body, "question_answers")
  end
end
