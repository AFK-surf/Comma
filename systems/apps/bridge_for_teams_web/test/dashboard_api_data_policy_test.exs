defmodule BridgeForTeamsWeb.DashboardAPIDataPolicyTest do
  require SystemsRuntime.Proc

  @moduledoc """
  The Data policy API behind the React page at `/orgs/:org/data-policy`: who
  may make an Agent Swarm's assistant change its memory. Each write reaches
  Salix with the org's own group id through the group control API, members
  get the non-member 404, writes need the CSRF token, and a read costs the
  same queries however many Agent Swarms the org has.

  The Salix seam is scripted, so what is asserted is what crossed it. These
  swap the global `:salix_client` app env, so they run serially.
  """
  use BridgeForTeamsWeb.DashboardCase, async: false

  use SystemsClock.Test,
    scope: ["Elixir.SalixStore", "Elixir.BridgeForTeamsWeb", "Elixir.BridgeForTeams"]

  alias BridgeForTeams.Memberships

  defmodule Client do
    use BridgeForTeams.TestSupport.CanonicalAgentClient
    @moduledoc false

    def memory_writers_overview(_tenant_id, group_id),
      do: Process.get(:overview, {:ok, overview(group_id, %{})})

    def data_policy_people(_tenant, group_id, connect_id, query),
      do: called({:people, group_id, connect_id, query}, {:ok, Process.get(:people, [])})

    def data_policy_describe_people(_tenant, group_id, connect_id, ids),
      do:
        called({:describe_people, group_id, connect_id, ids}, {:ok, Process.get(:described, %{})})

    def data_policy_departments(_tenant, group_id, connect_id),
      do:
        called(
          {:departments, group_id, connect_id},
          {:ok,
           %{
             "departments" => Process.get(:departments, []),
             "complete" => true
           }}
        )

    # Same argument order as the behaviour and `BridgeForTeams.Salix.Erpc`.
    def update_group(group_id, tenant_id, attrs) when is_binary(tenant_id) and is_map(attrs),
      do: called({:update_group, group_id, attrs}, {:ok, %{}})

    defp called(call, reply) do
      SystemsRuntime.Proc.send(SystemsRuntime.Proc.self(), call)
      reply
    end

    def overview(group_id, overrides) do
      Map.merge(
        %{
          "group_id" => group_id,
          "memory_writers" => %{"restricted" => false, "writers" => []},
          "connects" => []
        },
        overrides
      )
    end
  end

  @restrict %{"memory_writers" => %{"restricted" => true, "writers" => []}}

  setup %{conn: conn} do
    previous = SystemsRuntime.get_env(:bridge_for_teams_core, :salix_client)
    SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, Client)

    on_exit(fn ->
      if previous,
        do: SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, previous),
        else: SystemsRuntime.delete_env(:bridge_for_teams_core, :salix_client)
    end)

    %{conn: conn, org: org, user: user} = register_and_log_in_user(%{conn: conn})
    %{conn: conn, org: org, user: user, project: bare_project_fixture(org, %{name: "Bridge"})}
  end

  describe "reading" do
    test "people come with name and email, found by query or described by id",
         %{conn: conn, org: org, project: project} do
      ann = %{"id" => "U01", "name" => "Ann Li", "email" => "ann@acme.test", "token" => "x"}

      Process.put(:people, [ann])
      path = policy_path(org, project) <> "/connects/cnx1/people"

      # Only the id, name and email of a person reach the page.
      assert %{"people" => [shown]} =
               conn |> get(path, %{"query" => "ann"}) |> json_response(200) |> data()

      assert shown == %{"id" => "U01", "name" => "Ann Li", "email" => "ann@acme.test"}

      assert_received {:people, group_id, "cnx1", "ann"}
      assert group_id == project.salix_group_id

      Process.put(:described, %{"U02" => %{"id" => "U02", "name" => "Bob", "email" => nil}})

      assert %{"people" => %{"U02" => %{"name" => "Bob"}}} =
               conn |> get(path, %{"ids" => "U02,U03"}) |> json_response(200) |> data()

      assert_received {:describe_people, _group, "cnx1", ["U02", "U03"]}
    end

    test "another organization's Agent Swarm is not found", %{conn: conn, org: org} do
      foreign = bare_project_fixture(org_fixture())

      assert %{"error" => %{"code" => "project_not_found"}} =
               conn |> get(policy_path(org, foreign)) |> json_response(404)

      assert %{"error" => %{"code" => "project_not_found"}} =
               conn
               |> patch(policy_path(org, foreign), %{
                 "memory_writers" => %{"restricted" => true, "writers" => []}
               })
               |> json_response(404)

      refute_received {:update_group, _, _}
    end

    test "costs the same queries however many Agent Swarms the org has",
         %{conn: conn, org: org, project: project} do
      few = query_count(conn, policy_path(org, project))
      for n <- 1..20, do: bare_project_fixture(org, %{name: "Swarm #{n}"})
      assert query_count(conn, policy_path(org, project)) == few
    end
  end

  describe "who may use it" do
    test "members and non-members get the non-member 404 and write nothing",
         %{org: org, project: project} do
      member = user_fixture()
      {:ok, _} = Memberships.put_org_member(org.id, member.id, "member")

      for user <- [member, user_fixture()] do
        conn = log_in_user(build_conn(), user)

        assert %{"error" => %{"code" => "org_not_found"}} =
                 conn |> get(policy_path(org, project)) |> json_response(404)

        assert %{"error" => %{"code" => "org_not_found"}} =
                 conn
                 |> patch(policy_path(org, project), %{
                   "memory_writers" => %{"restricted" => true, "writers" => []}
                 })
                 |> json_response(404)
      end

      refute_received {:update_group, _, _}
    end

    test "writes need the page's CSRF token", %{conn: conn, org: org, project: project} do
      conn = get(conn, ~p"/orgs/#{org.slug}/data-policy")

      [_, token] =
        Regex.run(~r/<meta name="csrf-token" content="([^"]+)"/, html_response(conn, 200))

      conn = conn |> recycle() |> put_private(:plug_skip_csrf_protection, false)

      assert_error_sent(403, fn ->
        patch(conn, policy_path(org, project), @restrict)
      end)

      refute_received {:update_group, _, _}

      assert %{"ok" => true} =
               conn
               |> put_req_header("x-csrf-token", token)
               |> patch(policy_path(org, project), @restrict)
               |> json_response(200)
    end
  end

  describe "memory writers" do
    test "the switch and the people are written together and read back",
         %{conn: conn, org: org, project: project} do
      Process.put(
        :overview,
        {:ok,
         Client.overview(project.salix_group_id, %{
           "memory_writers" => %{
             "restricted" => true,
             "writers" => ["provider_user|cnx1|ou_boss"]
           },
           "connects" => [%{"connect_id" => "cnx1", "provider" => "lark"}]
         })}
      )

      assert %{
               "memory_writers" => %{
                 "restricted" => true,
                 "writers" => [%{"connect_id" => "cnx1", "id" => "ou_boss"}]
               }
             } =
               conn
               |> patch(policy_path(org, project), %{
                 "memory_writers" => %{
                   "restricted" => true,
                   "writers" => [%{"connect_id" => "cnx1", "id" => "ou_boss"}]
                 }
               })
               |> json_response(200)
               |> data()

      assert_received {:update_group, group_id,
                       %{
                         "memory_writers" => %{
                           "restricted" => true,
                           "writers" => ["provider_user|cnx1|ou_boss"]
                         }
                       }}

      assert group_id == project.salix_group_id

      for invalid <- [
            %{"restricted" => "yes", "writers" => []},
            %{"restricted" => true, "writers" => [%{"connect_id" => "elsewhere", "id" => "ou"}]}
          ] do
        assert conn
               |> patch(policy_path(org, project), %{"memory_writers" => invalid})
               |> json_response(422)
      end

      refute_received {:update_group, _, _}
    end

    test "an administrator turns the inbound whitelist on with its people, and reads it back",
         %{conn: conn, org: org, project: project} do
      Process.put(
        :overview,
        {:ok,
         Client.overview(project.salix_group_id, %{
           "inbound_whitelist" => %{
             "restricted" => true,
             "members" => ["provider_user|cnx1|ou_rep"]
           },
           "lead_principals" => ["provider_user|cnx1|ou_lead"],
           "connects" => [%{"connect_id" => "cnx1", "provider" => "feishu"}]
         })}
      )

      assert %{
               "inbound_whitelist" => %{
                 "restricted" => true,
                 "locked" => false,
                 "members" => [%{"connect_id" => "cnx1", "id" => "ou_rep"}]
               },
               "lead_principals" => [%{"connect_id" => "cnx1", "id" => "ou_lead"}]
             } =
               conn
               |> patch(policy_path(org, project), %{
                 "inbound_whitelist" => %{
                   "restricted" => true,
                   "members" => [%{"connect_id" => "cnx1", "id" => "ou_rep"}]
                 }
               })
               |> json_response(200)
               |> data()

      assert_received {:update_group, group_id,
                       %{
                         "inbound_whitelist" => %{
                           "restricted" => true,
                           "members" => ["provider_user|cnx1|ou_rep"]
                         }
                       }}

      assert group_id == project.salix_group_id

      # Turning it on syncs the leads, so a Swarm from before the whitelist
      # does not lock them out.
      import Ecto.Query, only: [from: 2]

      assert BridgeForTeams.Repo.exists?(
               from(r in BridgeForTeams.Schema.ReconcileOutbox,
                 where:
                   r.op == "sync_inbound_principals" and r.aggregate_id == ^project.id and
                     r.status == "pending"
               )
             )

      # A person of another connect, invalid deny_external, or no switch, is refused.
      for invalid <- [
            %{"restricted" => true, "members" => [%{"connect_id" => "elsewhere", "id" => "ou"}]},
            %{"restricted" => false, "members" => [], "deny_external" => "yes"},
            %{"members" => []}
          ] do
        assert conn
               |> patch(policy_path(org, project), %{"inbound_whitelist" => invalid})
               |> json_response(422)
      end

      refute_received {:update_group, _, _}

      # Turning deny_external on writes it, and omitting it on a later write preserves it.
      Process.put(
        :overview,
        {:ok,
         Client.overview(project.salix_group_id, %{
           "inbound_whitelist" => %{
             "restricted" => false,
             "members" => [],
             "deny_external" => true
           },
           "connects" => [%{"connect_id" => "cnx1", "provider" => "feishu"}]
         })}
      )

      assert %{
               "inbound_whitelist" => %{
                 "restricted" => false,
                 "deny_external" => true,
                 "locked" => false,
                 "members" => []
               }
             } =
               conn
               |> patch(policy_path(org, project), %{
                 "inbound_whitelist" => %{
                   "restricted" => false,
                   "members" => [],
                   "deny_external" => true
                 }
               })
               |> json_response(200)
               |> data()

      assert_received {:update_group, ^group_id,
                       %{
                         "inbound_whitelist" => %{
                           "restricted" => false,
                           "members" => [],
                           "deny_external" => true
                         }
                       }}

      assert conn
             |> patch(policy_path(org, project), %{
               "inbound_whitelist" => %{"restricted" => true, "members" => []}
             })
             |> json_response(200)

      assert_received {:update_group, ^group_id,
                       %{
                         "inbound_whitelist" => %{
                           "restricted" => true,
                           "members" => [],
                           "deny_external" => true
                         }
                       }}

      # Reading departments for a connect and saving department rules.
      Process.put(:departments, [
        %{
          "id" => "od_eng",
          "name" => "Engineering",
          "path" => "Engineering",
          "parent_id" => "0",
          "extra" => "stripped"
        }
      ])

      assert %{
               "departments" => [
                 %{
                   "id" => "od_eng",
                   "name" => "Engineering",
                   "path" => "Engineering",
                   "parent_id" => "0"
                 }
               ],
               "complete" => true
             } =
               conn
               |> get(policy_path(org, project) <> "/connects/cnx1/departments")
               |> json_response(200)
               |> data()

      assert_received {:departments, ^group_id, "cnx1"}

      dept_rule = %{
        "connect_id" => "cnx1",
        "department_id" => "od_eng",
        "include_children" => true
      }

      Process.put(
        :overview,
        {:ok,
         Client.overview(project.salix_group_id, %{
           "inbound_whitelist" => %{
             "restricted" => true,
             "members" => [],
             "deny_external" => true,
             "departments" => [dept_rule]
           },
           "department_principals" => ["provider_user|cnx1|ou_dev1"],
           "connects" => [
             %{"connect_id" => "cnx1", "provider" => "feishu"},
             %{"connect_id" => "cnx_slack", "provider" => "slack"}
           ]
         })}
      )

      assert %{
               "inbound_whitelist" => %{"departments" => [^dept_rule]},
               "department_principals_count" => 1
             } =
               conn
               |> patch(policy_path(org, project), %{
                 "inbound_whitelist" => %{
                   "restricted" => true,
                   "members" => [],
                   "departments" => [dept_rule]
                 }
               })
               |> json_response(200)
               |> data()

      assert_received {:update_group, ^group_id,
                       %{
                         "inbound_whitelist" => %{
                           "restricted" => true,
                           "members" => [],
                           "deny_external" => true,
                           "departments" => [^dept_rule]
                         }
                       }}

      # Slack connects and invalid department rules are refused with 422.
      for bad_depts <- [
            [%{"connect_id" => "cnx_slack", "department_id" => "od_eng"}],
            [%{"connect_id" => "cnx1", "department_id" => ""}],
            "not-a-list"
          ] do
        assert conn
               |> patch(policy_path(org, project), %{
                 "inbound_whitelist" => %{
                   "restricted" => true,
                   "members" => [],
                   "departments" => bad_depts
                 }
               })
               |> json_response(422)
      end

      refute_received {:update_group, _, _}
    end

    test "anyone may write until an administrator turns the switch on",
         %{conn: conn, org: org, project: project} do
      assert %{"memory_writers" => %{"restricted" => false, "writers" => []}} =
               conn |> get(policy_path(org, project)) |> json_response(200) |> data()
    end
  end

  # `BridgeForTeams.SwarmGovernance`: under strict governance an org admin who
  # is not an owner reads and writes no Swarm's Data policy; its lead does.
  test "under strict Swarm governance only the owner and the lead reach the Data policy",
       %{conn: conn, org: org, user: owner, project: project} do
    [admin, lead] = for _ <- 1..2, do: user_fixture()
    {:ok, _} = Memberships.put_org_member(org.id, admin.id, "admin")
    {:ok, _} = Memberships.put_org_member(org.id, lead.id, "member")
    {:ok, _} = Memberships.put_project_member(project.id, lead.id, "admin")
    admin_conn = log_in_user(build_conn(), admin)

    admin_conn |> get(policy_path(org, project)) |> json_response(200)

    {:ok, _} =
      BridgeForTeams.SwarmGovernance.set(org, true, actor_user_id: owner.id)

    admin_conn |> get(policy_path(org, project)) |> json_response(404)
    admin_conn |> patch(policy_path(org, project), @restrict) |> json_response(404)
    refute_received {:update_group, _, _}

    for user_conn <- [conn, log_in_user(build_conn(), lead)] do
      user_conn |> get(policy_path(org, project)) |> json_response(200)
      user_conn |> patch(policy_path(org, project), @restrict) |> json_response(200)
      assert_received {:update_group, _, @restrict}
    end
  end

  defp policy_path(org, project),
    do: ~p"/dashboard/api/v1/orgs/#{org.slug}/data-policy/#{project.id}"

  defp connect_path(org, project, rest),
    do: policy_path(org, project) <> "/connects/cnx1" <> rest

  defp data(%{"data" => data}), do: data

  defp query_count(conn, path) do
    test_pid = SystemsRuntime.Proc.self()
    handler = "data-policy-query-count-#{SystemsRuntime.Proc.unique_integer([:positive])}"

    :ok =
      SystemsRuntime.Telemetry.attach(
        handler,
        [:bridge_for_teams, :repo, :query],
        fn _event, _measurements, _metadata, _config ->
          if SystemsRuntime.Proc.self() == test_pid,
            do: SystemsRuntime.Proc.send(test_pid, :repo_query)
        end,
        nil
      )

    try do
      conn |> get(path) |> json_response(200)
      count_messages(0)
    after
      SystemsRuntime.Telemetry.detach(handler)
    end
  end

  defp count_messages(count) do
    SystemsRuntime.Proc.receive do
      :repo_query -> count_messages(count + 1)
    after
      0 -> count
    end
  end
end
