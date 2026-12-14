defmodule CommaWeb.Coding.EndpointsTest do
  use SystemsClock.Case, async: false
  use SalixAgent.TestSupport.Settle

  alias Comma.{Accounts, Repo}
  alias Comma.Data.{Workspace, WorkspaceMembership}
  alias SalixStore.Ids

  defmodule FakeTaskCreate do
    @moduledoc false
    def task_worker(_scope),
      do: {:ok, SystemsRuntime.fetch_env!(:comma_web, :coding_test_worker_id)}

    def runs_on(_scope, request), do: {:ok, request}
    def session_model(_scope, choice), do: {:ok, choice}

    def create_task_conversation(group_id, _router_agent_id, _worker_agent_id, attrs) do
      {:ok,
       %{
         "conversation_id" => "cnv_coding_" <> attrs["client_request_id"],
         "group_id" => group_id
       }}
    end
  end

  defmodule GitHub do
    @moduledoc false
    def token(_tenant, _group), do: {:ok, %{token: "ghu_x", expires_at: nil}}

    def repos("ghu_x", page),
      do:
        {:ok,
         [
           %{
             owner: "acme",
             name: "api",
             default_branch: "main",
             private: true,
             pushed_at: "p#{page}"
           }
         ]}

    def repo_owners("ghu_x", 1) do
      {:ok,
       %{
         owners: [
           %{
             login: "lin",
             kind: "user",
             avatar_url: "https://avatars.githubusercontent.com/u/1?v=4"
           },
           %{login: "acme", kind: "organization", avatar_url: "https://example.com/acme.png"}
         ],
         has_more: true
       }}
    end

    def repo_owners("ghu_x", 2),
      do: {:ok, %{owners: [%{login: "acme", kind: "organization"}], has_more: false}}

    def repo_search("ghu_x", "acme", "organization", "ios", 2),
      do: {:ok, %{repos: [%{owner: "acme", name: "ios"}], has_more: false, limited: false}}

    def branches("ghu_x", "acme", "api", 1), do: {:ok, ["main", "release/2.1"]}
    def branches("ghu_x", _owner, _name, _page), do: {:error, :not_found}
  end

  defmodule L4ESSigner do
    @moduledoc false
    def sign(_claims), do: {:ok, "test-l4es-assertion"}
  end

  setup do
    owner = CommaWeb.TestRepoSandbox.start_owner!(:transaction)
    SystemsRuntime.put_env(:salix_web, :coding_github, GitHub)

    on_exit(fn ->
      SystemsRuntime.delete_env(:salix_web, :coding_github)
      CommaWeb.TestRepoSandbox.stop_owner(owner)
    end)

    {owner_user, owner_session} = user!()
    {viewer, viewer_session} = user!()
    workspace = workspace!(owner_user)
    member!(workspace, viewer, "viewer")

    %{
      base: "/v1/comma/workspaces/#{workspace.id}/coding",
      owner: owner_session,
      viewer: viewer_session,
      workspace: workspace
    }
  end

  test "a member reads a page of the connected GitHub account's repositories and a repository's branches",
       ctx do
    assert %{status: 200, body: %{"repos" => [repo]}} =
             get(ctx.base <> "/repos?page=2", ctx.owner)

    assert repo == %{
             "owner" => "acme",
             "name" => "api",
             "default_branch" => "main",
             "private" => true,
             "pushed_at" => "p2"
           }

    assert %{status: 200, body: %{"branches" => ["main", "release/2.1"]}} =
             get(ctx.base <> "/repos/acme/api/branches", ctx.viewer)

    assert %{status: 404} = get(ctx.base <> "/repos/acme/other/branches", ctx.owner)

    assert %{status: 401} =
             CommaWeb.TestSupport.RouterClient.request!(:get, ctx.base <> "/repos", retry: false)
  end

  test "a member browses owners and searches within one owner", ctx do
    # Each owner's avatar by a reference this server signed; none for a host it does not read.
    assert %{status: 200, body: %{"owners" => [lin, acme], "has_more" => true}} =
             get(ctx.base <> "/repo-owners", ctx.viewer)

    assert %{"login" => "lin", "kind" => "user", "avatar_ref" => ref} = lin

    assert CommaWeb.LinkPreviewAvatar.url(ref) ==
             {:ok, "https://avatars.githubusercontent.com/u/1?v=4"}

    assert %{"login" => "acme", "avatar_ref" => nil} = acme

    assert %{
             status: 200,
             body: %{"owners" => [%{"login" => "acme", "avatar_ref" => nil}], "has_more" => false}
           } = get(ctx.base <> "/repo-owners?page=2", ctx.viewer)

    assert %{status: 200, body: %{"repos" => [%{"owner" => "acme", "name" => "ios"}]}} =
             get(ctx.base <> "/repo-search?owner=acme&kind=organization&q=ios&page=2", ctx.viewer)

    assert %{status: 400} =
             get(ctx.base <> "/repo-search?owner=acme%20org:other&kind=organization", ctx.owner)

    assert %{status: 401} =
             CommaWeb.TestSupport.RouterClient.request!(
               :get,
               ctx.base <> "/repo-owners",
               retry: false
             )
  end

  test "a read-only member starts no session, and a start needs its words and request id", ctx do
    body = %{
      "text" => "fix it",
      "client_request_id" => "k1",
      "repo" => %{"owner" => "acme", "name" => "api"}
    }

    assert %{status: 403} = post(ctx.base <> "/sessions", ctx.viewer, body)

    assert %{status: 400, body: %{"message" => "text is required"}} =
             post(ctx.base <> "/sessions", ctx.owner, Map.put(body, "text", " "))

    assert %{status: 400, body: %{"message" => "client_request_id is required"}} =
             post(ctx.base <> "/sessions", ctx.owner, Map.delete(body, "client_request_id"))

    assert %{status: 400} =
             post(
               ctx.base <> "/sessions",
               ctx.owner,
               Map.put(body, "model", %{"provider" => "gemini"})
             )
  end

  test "starting a coding session stages a no_wake coding_task notice in the Router conversation",
       ctx do
    {:ok, tenant} = Salix.Control.Tenants.create(%{"name" => "Coding start notice"})
    tenant_id = tenant["tenant_id"]
    {:ok, group} = Salix.Control.Groups.create(%{"name" => "Coding start notice"}, tenant_id)
    group_id = group["group_id"]

    {:ok, router} =
      SalixAgent.Control.create(
        %{"group_id" => group_id, "name" => "Router", "role" => "router"},
        tenant_id
      )

    {:ok, worker} =
      SalixAgent.Control.create(
        %{"group_id" => group_id, "name" => "Worker", "role" => "worker"},
        tenant_id
      )

    {:ok, _group} =
      SalixStore.CasRecord.update(
        SalixStore.Keys.ctl_group(group_id),
        &Map.put(&1, "router_agent_id", router["agent_id"])
      )

    _workspace =
      ctx.workspace
      |> Ecto.Changeset.change(
        salix_tenant_id: tenant_id,
        salix_group_id: group_id,
        salix_router_agent_id: router["agent_id"],
        salix_worker_agent_id: worker["agent_id"]
      )
      |> Repo.update!()

    prev_task_create = SystemsRuntime.get_env(:salix_im, :task_create_mod)
    prev_worker = SystemsRuntime.get_env(:comma_web, :coding_test_worker_id)
    SystemsRuntime.put_env(:salix_im, :task_create_mod, FakeTaskCreate)
    SystemsRuntime.put_env(:comma_web, :coding_test_worker_id, worker["agent_id"])

    on_exit(fn ->
      if prev_task_create,
        do: SystemsRuntime.put_env(:salix_im, :task_create_mod, prev_task_create),
        else: SystemsRuntime.delete_env(:salix_im, :task_create_mod)

      if prev_worker,
        do: SystemsRuntime.put_env(:comma_web, :coding_test_worker_id, prev_worker),
        else: SystemsRuntime.delete_env(:comma_web, :coding_test_worker_id)
    end)

    {:ok, home} = SalixIM.RouterConversationInput.ensure(group_id)

    body = %{
      "text" => "Fix flaky websocket reconnect\nCheck retry backoff too",
      "client_request_id" => "req-coding-1",
      "repo" => %{"owner" => "acme", "name" => "api"}
    }

    assert %{status: 201, body: %{"task_id" => task_id, "group_id" => ^group_id}} =
             post(ctx.base <> "/sessions", ctx.owner, body)

    find_notices = fn ->
      {:ok, msgs} =
        SalixIM.Conversations.list_group_conversation_messages(group_id, home["conversation_id"])

      Enum.filter(msgs, &(get_in(&1, ["metadata", "event_type"]) == "coding_task"))
    end

    assert settle_until(fn -> length(find_notices.()) == 1 end)

    [notice] = find_notices.()
    assert notice["actor_type"] == "system"
    assert get_in(notice, ["metadata", "provider"]) == "comma"
    assert inspect(notice) =~ "Fix flaky websocket reconnect"
    assert inspect(notice) =~ task_id
    assert inspect(notice) =~ "acme/api"

    # Retrying with the same client_request_id does not duplicate the notice.
    assert %{status: 201, body: %{"task_id" => ^task_id}} =
             post(ctx.base <> "/sessions", ctx.owner, body)

    settle()
    assert length(find_notices.()) == 1
  end

  test "a Task that is no coding session of the Workspace is not found", ctx do
    assert %{status: 404} = get(ctx.base <> "/sessions/cnv_missing", ctx.owner)
    assert %{status: 404} = get(ctx.base <> "/sessions/cnv_missing/changes", ctx.owner)
    assert %{status: 404} = get(ctx.base <> "/sessions/cnv_missing/history", ctx.owner)
    assert %{status: 404} = post(ctx.base <> "/sessions/cnv_missing/terminal", ctx.owner, %{})

    assert %{status: 403} =
             post(ctx.base <> "/sessions/cnv_missing/pull-request", ctx.viewer, %{})
  end

  test "a writable peer cannot open the terminal of another member's shared sandbox", ctx do
    alias SalixStore.CodingSandboxes

    {peer, peer_session} = user!()
    member!(ctx.workspace, peer, "member")
    {:ok, tenant} = Salix.Control.Tenants.create(%{"name" => "Coding terminal"})

    {:ok, group} =
      Salix.Control.Groups.create(%{"name" => "Coding terminal"}, tenant["tenant_id"])

    workspace =
      ctx.workspace
      |> Ecto.Changeset.change(
        salix_tenant_id: tenant["tenant_id"],
        salix_group_id: group["group_id"]
      )
      |> Repo.update!()

    task = Ids.new_conversation_id()

    {:ok, workload} =
      CodingSandboxes.create(%{
        tenant_id: workspace.salix_tenant_id,
        group_id: workspace.salix_group_id,
        conversation_id: task,
        workspace: "comma:" <> workspace.salix_group_id,
        member_user_id: workspace.owner_user_id
      })

    {:ok, seed} =
      SalixIM.ConversationSeedInput.prepare(workspace.salix_group_id, task, %{
        "messages" => [],
        "conversation" => %{
          "kind" => "agent_task",
          "runs_on" => %{"kind" => "sandbox", "device_id" => workload.spec["device_id"]},
          "owner_user_id" => workspace.owner_user_id,
          "participants" => []
        }
      })

    assert {:ok, _} =
             SalixIM.ConversationServer.seed_group_conversation_transcript(
               workspace.salix_group_id,
               task,
               seed
             )

    assert {:ok, _} =
             CodingSandboxes.update(workload.id, fn w ->
               {:ok,
                Map.merge(w.spec, %{
                  "state" => "ready",
                  "sandbox" => "shared-machine",
                  "next_check_at" => nil
                })}
             end)

    Req.Test.stub(__MODULE__, &Req.Test.json(&1, %{"members" => []}))
    Req.Test.set_req_test_to_shared()

    config = [
      l4es: [url: "https://l4es.example.test", req_options: [plug: {Req.Test, __MODULE__}]],
      l4es_assertion_signer: L4ESSigner
    ]

    for {key, value} <- config do
      previous = SystemsRuntime.get_env(:salix_web, key)
      SystemsRuntime.put_env(:salix_web, key, value)

      on_exit(fn ->
        if previous,
          do: SystemsRuntime.put_env(:salix_web, key, previous),
          else: SystemsRuntime.delete_env(:salix_web, key)
      end)
    end

    assert %{status: 403, body: %{"error" => "forbidden"}} =
             post(ctx.base <> "/sessions/" <> task <> "/terminal", peer_session, %{})

    expected = "https://l4es.example.test/t/comma:#{workspace.salix_group_id}/shared-machine"

    assert %{status: 200, body: %{"url" => ^expected}} =
             post(ctx.base <> "/sessions/" <> task <> "/terminal", ctx.owner, %{})
  end

  test "only the owner or a manager releases a member sandbox keepalive", ctx do
    alias SalixStore.CodingSandboxes

    {peer, peer_session} = user!()
    member!(ctx.workspace, peer, "member")
    {:ok, tenant} = Salix.Control.Tenants.create(%{"name" => "Coding keepalive"})

    {:ok, group} =
      Salix.Control.Groups.create(%{"name" => "Coding keepalive"}, tenant["tenant_id"])

    workspace =
      ctx.workspace
      |> Ecto.Changeset.change(
        salix_tenant_id: tenant["tenant_id"],
        salix_group_id: group["group_id"]
      )
      |> Repo.update!()

    task = Ids.new_conversation_id()

    {:ok, workload} =
      CodingSandboxes.create(%{
        tenant_id: workspace.salix_tenant_id,
        group_id: workspace.salix_group_id,
        conversation_id: task,
        workspace: "comma:" <> workspace.salix_group_id,
        member_user_id: workspace.owner_user_id
      })

    {:ok, _} =
      CodingSandboxes.update(workload.id, fn w ->
        {:ok, Map.merge(w.spec, %{"state" => "ready", "sandbox" => "shared-machine"})}
      end)

    until = SystemsClock.system_time(:millisecond) + 86_400_000

    {:ok, _} =
      CodingSandboxes.update(CodingSandboxes.task_ref(workload), fn t ->
        {:ok, Map.put(t.spec, "keepalive_until", until)}
      end)

    assert %{status: 200, body: %{"active" => false, "until" => nil}} =
             get(ctx.base <> "/sandbox/keepalive", peer_session)

    assert %{status: 200, body: %{"active" => true, "task_ids" => [^task], "until" => iso}} =
             get(ctx.base <> "/sandbox/keepalive", ctx.owner)

    assert {:ok, at, _} = DateTime.from_iso8601(iso)
    assert DateTime.to_unix(at, :millisecond) == until

    assert %{status: 403} =
             post(ctx.base <> "/sandbox/keepalive/release", peer_session, %{
               "member_user_id" => workspace.owner_user_id
             })

    assert %{status: 403} =
             post(ctx.base <> "/sandbox/keepalive/release", ctx.viewer, %{})

    assert %{status: 200, body: %{"active" => true}} =
             get(ctx.base <> "/sandbox/keepalive", ctx.owner)

    assert %{status: 200, body: %{"active" => false, "released" => 1, "task_ids" => []}} =
             post(ctx.base <> "/sandbox/keepalive/release", ctx.owner, %{})

    # A Workspace manager releases another member's leases.
    peer_task = Ids.new_conversation_id()

    {:ok, peer_workload} =
      CodingSandboxes.create(%{
        tenant_id: workspace.salix_tenant_id,
        group_id: workspace.salix_group_id,
        conversation_id: peer_task,
        workspace: "comma:" <> workspace.salix_group_id,
        member_user_id: peer["id"]
      })

    {:ok, _} =
      CodingSandboxes.update(peer_workload.id, fn w ->
        {:ok, Map.merge(w.spec, %{"state" => "ready", "sandbox" => "peer-machine"})}
      end)

    {:ok, _} =
      CodingSandboxes.update(CodingSandboxes.task_ref(peer_workload), fn t ->
        {:ok, Map.put(t.spec, "keepalive_until", until)}
      end)

    assert %{status: 200, body: %{"active" => true, "task_count" => 1}} =
             get(ctx.base <> "/sandbox/keepalive", peer_session)

    assert %{status: 200, body: %{"released" => 1, "active" => false}} =
             post(ctx.base <> "/sandbox/keepalive/release", ctx.owner, %{
               "member_user_id" => peer["id"]
             })

    assert %{status: 200, body: %{"active" => false}} =
             get(ctx.base <> "/sandbox/keepalive", peer_session)
  end

  test "public_history_page strips internal session ledgers, session IDs, and agent_id" do
    raw_page = %{
      "start" => %{"session_id" => "sess_start_999"},
      "total" => 2,
      "session_id" => "sess_page_ext_1",
      "entries" => [
        ["sess_sneaky_list_999"],
        %{"kind" => 123, "text" => "sess_bad_kind_999"},
        %{
          "at" => "2026-11-26T00:00:00Z",
          "kind" => "tool_call",
          "text" => "mix test",
          "tool" => "shell",
          "ok" => true,
          "callId" => "call_1",
          "subagent" => false,
          "session_id" => "sess_entry_ext_2",
          "agent_id" => "agt_entry_secret"
        },
        %{
          "at" => %{"leak" => "sess_bad_at_999"},
          "kind" => "assistant",
          "text" => "Done.",
          "tool" => %{"leak" => "sess_bad_tool_999"},
          "ok" => "sess_bad_ok_999"
        }
      ],
      "agent_id" => "agt_secret_123",
      "sessions" => %{
        "sess_sentinel_live_991" => %{"modelCalls" => 10},
        "sess_sentinel_retired_992" => %{"modelCalls" => 4}
      },
      "retired_sessions" => %{
        "sess_sentinel_retired_992" => %{"modelCalls" => 4}
      },
      "task_usage" => %{
        "sessions" => %{"sess_sentinel_live_991" => %{"modelCalls" => 10}}
      }
    }

    merged_usage = %{
      "modelCalls" => 15,
      "inputTokens" => 1500,
      "cachedTokens" => 100,
      "outputTokens" => 300,
      "model" => "claude-opus-5",
      "models" => %{
        "claude-opus-5" => %{
          "modelCalls" => 10,
          "inputTokens" => 1000,
          "cachedTokens" => 100,
          "outputTokens" => 200
        },
        "gpt-6.2-sol" => %{
          "modelCalls" => 5,
          "inputTokens" => 500,
          "cachedTokens" => 0,
          "outputTokens" => 100
        }
      },
      "partial" => true,
      "sessions" => %{
        "sess_sentinel_live_991" => %{"modelCalls" => 10}
      },
      "retired_sessions" => %{
        "sess_sentinel_retired_992" => %{"modelCalls" => 4}
      },
      "by_slot" => %{
        "lead" => %{
          "slot" => "lead",
          "session" => "sess_sentinel_live_991",
          "agent_id" => "agt_secret_123",
          "is_primary" => true,
          "usage" => %{
            "modelCalls" => 10,
            "inputTokens" => 1000,
            "cachedTokens" => 100,
            "outputTokens" => 200,
            "model" => "claude-opus-5"
          }
        },
        "auditor" => %{
          "slot" => "auditor",
          "session" => "sess_sentinel_retired_992",
          "is_primary" => false,
          "unreadable" => true,
          "usage" => nil
        }
      }
    }

    sanitized = CommaWeb.Coding.Endpoints.public_history_page(raw_page, merged_usage)
    encoded = Jason.encode!(sanitized)

    refute encoded =~ "sess_sentinel_live_991"
    refute encoded =~ "sess_sentinel_retired_992"
    refute encoded =~ "sess_page_ext_1"
    refute encoded =~ "sess_entry_ext_2"
    refute encoded =~ "sess_sneaky_list_999"
    refute encoded =~ "sess_start_999"
    refute encoded =~ "sess_bad_kind_999"
    refute encoded =~ "sess_bad_at_999"
    refute encoded =~ "sess_bad_tool_999"
    refute encoded =~ "sess_bad_ok_999"
    refute encoded =~ "agent_id"
    refute encoded =~ "retired_sessions"
    refute encoded =~ "task_usage"

    assert sanitized["available"] == true
    assert sanitized["start"] == 0
    assert [entry, second] = sanitized["entries"]

    assert entry == %{
             "at" => "2026-11-26T00:00:00Z",
             "kind" => "tool_call",
             "text" => "mix test",
             "tool" => "shell",
             "ok" => true,
             "callId" => "call_1",
             "subagent" => false
           }

    assert second == %{"at" => nil, "kind" => "assistant", "text" => "Done."}

    assert sanitized["usage"]["modelCalls"] == 15
    assert sanitized["usage"]["partial"] == true
    assert sanitized["usage"]["by_slot"]["lead"]["usage"]["modelCalls"] == 10
    assert sanitized["usage"]["by_slot"]["auditor"]["unreadable"] == true
    assert sanitized["usage"]["by_slot"]["auditor"]["usage"] == nil
  end

  defp user! do
    {:ok, user} =
      Accounts.create_user(%{
        "email" => "coding-#{SystemsRuntime.Proc.unique_integer([:positive])}@example.test"
      })

    {:ok, session} =
      Accounts.create_session(user["id"], client_kind: "ios", client_platform: "ios")

    {user, session}
  end

  defp workspace!(user) do
    tenant = Ids.new_tenant_id()
    group = Ids.new_group_id(tenant)

    workspace =
      Repo.insert!(%Workspace{
        id: "wsp_coding_#{SystemsRuntime.Proc.unique_integer([:positive])}",
        owner_user_id: user["id"],
        salix_tenant_id: tenant,
        salix_group_id: group,
        group_generation: "coding-test",
        salix_router_agent_id: Ids.new_agent_id(group),
        salix_worker_agent_id: Ids.new_agent_id(group),
        billing_owner_id: "coding-test",
        name: "Coding team",
        status: "active"
      })

    member!(workspace, user, "owner")
    workspace
  end

  defp member!(workspace, user, role) do
    Repo.insert!(%WorkspaceMembership{
      workspace_id: workspace.id,
      user_id: user["id"],
      role: role,
      status: "active"
    })
  end

  defp auth(session), do: [{"authorization", "Bearer " <> session["token"]}]

  defp get(url, session),
    do:
      CommaWeb.TestSupport.RouterClient.request!(:get, url, headers: auth(session), retry: false)

  defp post(url, session, body),
    do:
      CommaWeb.TestSupport.RouterClient.request!(
        :post,
        url,
        json: body,
        headers: auth(session),
        retry: false
      )
end
