defmodule BridgeForTeamsWeb.DashboardAPIRestrictedProjectsTest do
  @moduledoc """
  A `"cxo"` or `"privacy"` Agent Swarm through the dashboard API: an org admin
  gets the same not found as for an unknown Swarm on every page and write that
  names it, and changes nothing; the org owner manages both, but reads no
  conversation of the `"privacy"` one, finds no data policy for it, and
  cannot unlock or edit the `"cxo"` one's inbound whitelist.

  The Salix seam is scripted, so what is asserted is what crossed it. These
  swap the global `:salix_client` app env, so they run serially.
  """
  use BridgeForTeamsWeb.DashboardCase, async: false

  use SystemsClock.Test,
    scope: ["Elixir.SalixStore", "Elixir.BridgeForTeamsWeb", "Elixir.BridgeForTeams"]

  alias BridgeForTeams.{Memberships, Observability, Repo}
  alias BridgeForTeams.Schema.Project

  @secret "TOP-SECRET-CONVERSATION"

  defmodule Client do
    use BridgeForTeams.TestSupport.CanonicalAgentClient
    @moduledoc false

    @secret "TOP-SECRET-CONVERSATION"

    def memory_writers_overview(_tenant_id, group_id),
      do:
        called(
          {:overview, group_id},
          {:ok,
           %{
             "group_id" => group_id,
             "memory_writers" => %{"restricted" => false, "writers" => []},
             "connects" => [%{"connect_id" => "cnx1", "provider" => "feishu", "name" => "Bot"}]
           }}
        )

    def data_policy_people(_tenant, group_id, connect_id, query),
      do: called({:people, group_id, connect_id, query}, {:ok, []})

    def update_group(group_id, tenant_id, attrs) when is_binary(tenant_id) and is_map(attrs),
      do: called({:update_group, group_id, attrs}, {:ok, %{}})

    def list_group_conversations(group_id, _opts),
      do:
        called(
          {:list_conversations, group_id},
          {:ok, %{"data" => [conversation()], "next_cursor" => nil}}
        )

    def get_group_conversation_with_messages(group_id, _conversation_id, _opts),
      do:
        called(
          {:read_conversation, group_id},
          {:ok,
           %{
             "conversation" => conversation(),
             "messages" => [%{"message_id" => "m1", "content" => [%{"text" => @secret}]}]
           }}
        )

    def get_group_conversation(group_id, _conversation_id),
      do: called({:read_conversation, group_id}, {:ok, conversation()})

    defp conversation,
      do: %{
        "conversation_id" => "cnv1_secret",
        "kind" => "agent_task",
        "title" => @secret,
        "status" => "open"
      }

    defp called(call, reply) do
      SystemsRuntime.Proc.send(SystemsRuntime.Proc.self(), call)
      reply
    end
  end

  setup %{conn: conn} do
    previous = SystemsRuntime.get_env(:bridge_for_teams_core, :salix_client)
    SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, Client)

    on_exit(fn ->
      if previous,
        do: SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, previous),
        else: SystemsRuntime.delete_env(:bridge_for_teams_core, :salix_client)
    end)

    %{conn: owner_conn, org: org, user: owner} = register_and_log_in_user(%{conn: conn})
    admin = user_fixture()
    {:ok, _} = Memberships.put_org_member(org.id, admin.id, "admin")

    %{
      org: org,
      owner: owner,
      owner_conn: owner_conn,
      admin_conn: log_in_user(build_conn(), admin),
      cxo: restricted_project!(org, "cxo"),
      privacy: restricted_project!(org, "privacy")
    }
  end

  defp restricted_project!(org, kind) do
    Repo.insert!(%Project{
      org_id: org.id,
      name: "#{kind} swarm",
      slug: "#{kind}-swarm",
      kind: kind,
      salix_group_id: SalixStore.Ids.new_group_id(org.salix_tenant_id)
    })
  end

  defp api(org, rest), do: "/dashboard/api/v1/orgs/#{org.slug}" <> rest

  test "an org admin gets not found on every page and write of a restricted Swarm, and changes nothing",
       %{org: org, admin_conn: conn, cxo: cxo, privacy: privacy} do
    for project <- [cxo, privacy] do
      swarm = "/projects/#{project.id}"

      for path <- [
            swarm <> "/overview",
            swarm <> "/tasks",
            swarm <> "/tasks/cnv1_secret",
            swarm <> "/connections",
            swarm <> "/settings",
            "/meetings/#{project.id}",
            "/data-policy/#{project.id}",
            "/data-policy/#{project.id}/connects/cnx1/people?query=ann"
          ] do
        response = conn |> get(api(org, path)) |> response(404)
        refute response =~ project.name, path
      end

      conn
      |> patch(api(org, "/data-policy/#{project.id}"), %{
        "memory_writers" => %{"restricted" => true, "writers" => []}
      })
      |> json_response(404)

      conn
      |> patch(api(org, "/data-policy/#{project.id}"), %{"supervisors" => []})
      |> json_response(404)

      conn
      |> patch(api(org, "/data-policy/#{project.id}"), %{
        "inbound_whitelist" => %{"restricted" => false, "members" => []}
      })
      |> json_response(404)

      conn
      |> get(api(org, "/billing/usage-audit?project_id=#{project.id}"))
      |> json_response(404)

      refute conn |> get(api(org, "/projects")) |> response(200) =~ project.name
    end

    refute_received {:update_group, _, _}
    refute_received {:overview, _}
    refute_received {:people, _, _, _}
  end

  test "the org owner manages a cxo Swarm's data policy", %{
    org: org,
    owner_conn: conn,
    cxo: cxo
  } do
    assert %{"data" => %{"connects" => [_]}} =
             conn |> get(api(org, "/data-policy/#{cxo.id}")) |> json_response(200)

    conn
    |> patch(api(org, "/data-policy/#{cxo.id}"), %{
      "memory_writers" => %{"restricted" => true, "writers" => []}
    })
    |> json_response(200)

    group = cxo.salix_group_id
    assert_received {:update_group, ^group, %{"memory_writers" => %{"restricted" => true}}}
  end

  test "the org owner reads a cxo Swarm's whitelist but cannot unlock or edit it", %{
    org: org,
    owner_conn: conn,
    cxo: cxo
  } do
    assert %{
             "data" => %{
               "inbound_whitelist" => %{"restricted" => true, "locked" => true, "members" => []}
             }
           } = conn |> get(api(org, "/data-policy/#{cxo.id}")) |> json_response(200)

    for whitelist <- [
          %{"restricted" => false, "members" => []},
          %{"restricted" => true, "members" => [%{"connect_id" => "cnx1", "id" => "ou_x"}]}
        ] do
      assert %{"error" => %{"code" => "inbound_whitelist_locked"}} =
               conn
               |> patch(api(org, "/data-policy/#{cxo.id}"), %{"inbound_whitelist" => whitelist})
               |> json_response(422)
    end

    refute_received {:update_group, _, _}
  end

  test "a privacy Swarm has no data policy, for its owner either", %{
    org: org,
    owner_conn: conn,
    privacy: privacy
  } do
    assert %{"error" => %{"code" => "project_not_found"}} =
             conn |> get(api(org, "/data-policy/#{privacy.id}")) |> json_response(404)

    assert %{"error" => %{"code" => "project_not_found"}} =
             conn
             |> patch(api(org, "/data-policy/#{privacy.id}"), %{
               "inbound_whitelist" => %{"restricted" => true, "members" => []}
             })
             |> json_response(404)

    refute_received {:overview, _}
    refute_received {:update_group, _, _}
  end

  test "the org owner reads no conversation of a privacy Swarm", %{
    org: org,
    owner_conn: conn,
    privacy: privacy
  } do
    swarm = "/projects/#{privacy.id}"

    for path <- [swarm <> "/tasks", swarm <> "/tasks/cnv1_secret", swarm <> "/overview"] do
      refute get(conn, api(org, path)).resp_body =~ @secret, path
    end

    refute_received {:list_conversations, _}
    refute_received {:read_conversation, _}
  end

  test "an org admin's audit page shows no row about a restricted Swarm", %{
    org: org,
    owner: owner,
    admin_conn: admin_conn,
    owner_conn: owner_conn,
    cxo: cxo
  } do
    {:ok, _} = Memberships.put_project_member(cxo.id, owner.id, "admin", actor_user_id: owner.id)

    {:ok, _} =
      Observability.record_audit(%{
        org_id: org.id,
        actor_user_id: owner.id,
        action: "integration.feishu.created",
        resource_type: "project",
        resource_id: cxo.id,
        resource_label: cxo.name,
        result: "ok"
      })

    rows = fn conn ->
      %{"data" => %{"entries" => entries}} =
        conn |> get(api(org, "/audit")) |> json_response(200)

      Enum.filter(entries, &(inspect(&1) =~ cxo.name or inspect(&1) =~ cxo.id))
    end

    assert rows.(admin_conn) == []
    assert length(rows.(owner_conn)) >= 1
  end
end
