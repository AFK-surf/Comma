defmodule BridgeForTeamsWeb.DashboardUsageTest do
  @moduledoc """
  The usage pages: the organization's for owners and admins, a Swarm's for
  its members without people and accounts; Salix's rows added up by the
  viewer's day, against the days before, and split with named entries.
  """
  use BridgeForTeamsWeb.DashboardCase, async: false

  alias BridgeForTeams.{Memberships, Projects}
  alias BridgeForTeams.Salix.Reconciler

  @now ~U[2026-12-07 10:00:00.000000Z]

  defmodule FakeUsageClient do
    use BridgeForTeams.TestSupport.CanonicalAgentClient
    @moduledoc false

    def llm_usage(_tenant, [group], %{offset: 480}) do
      row = fn attrs ->
        Map.merge(
          %{
            day: ~D[2026-12-07],
            group_id: group,
            conversation_id: "cnv_1",
            model: "codex-mini",
            requester: "provider_user|con_1|U1",
            account_id: "acc_1",
            calls: 2,
            unpriced_calls: 0,
            input: 1_000,
            output: 100,
            cache_read: 500,
            cache_write: 0,
            cost: 1.5
          },
          attrs
        )
      end

      {:ok,
       %{
         rows: [
           row.(%{}),
           row.(%{day: ~D[2026-12-06], conversation_id: "cnv_2", model: "other", cost: 0.5}),
           # The days before.
           row.(%{day: ~D[2026-11-01], cost: 4.0})
         ],
         conversations: true,
         year: [
           %{
             day: ~D[2026-11-01],
             group_id: group,
             model: "codex-mini",
             requester: "",
             account_id: "",
             tokens: 9
           }
         ],
         refreshed_at: ~U[2026-12-07 09:58:00Z],
         recorded_from: ~U[2026-12-01 00:00:00Z],
         names: %{
           models: %{"codex-mini" => "Codex Mini"},
           conversations: %{"cnv_1" => "Refund above the limit"},
           accounts: %{"acc_1" => "Team key"}
         }
       }}
    end

    def data_policy_describe_people(_tenant, _group, "con_1", ["U1"]),
      do: {:ok, %{"U1" => %{"name" => "Lin", "email" => "lin@example.com"}}}
  end

  setup %{conn: conn} do
    :ok = SystemsClock.manual(epoch: @now)
    on_exit(&SystemsClock.reset/0)

    %{conn: conn, user: user, org: org} = register_and_log_in_user(%{conn: conn})
    {:ok, project} = Projects.create_project(org.id, %{"name" => "Support", "slug" => "support"})
    drain_all()
    with_client(FakeUsageClient)
    {:ok, project} = Projects.get_project(project.id)
    %{conn: conn, user: user, org: org, project: project}
  end

  test "an owner reads the organization's usage by day and split by model, Swarm and person",
       %{conn: conn, org: org, project: project} do
    data =
      conn
      |> get("/dashboard/api/v1/orgs/#{org.slug}/usage?days=30&utc_offset=480")
      |> json_response(200)
      |> Map.fetch!("data")

    assert %{"calls" => 4, "cost" => 2.0, "input" => 2_000} = data["total"]
    assert %{"cost" => 4.0} = data["previous"]
    assert length(data["daily"]) == 30
    assert %{"day" => "2026-12-07", "cost" => 1.5} = List.last(data["daily"])

    by = Map.new(data["breakdowns"], &{&1["by"], &1})
    assert [%{"name" => "Codex Mini"}, %{"name" => "other"}] = by["models"]["items"]
    assert [%{"name" => "Support", "key" => key}] = by["swarms"]["items"]
    assert key == project.id

    assert [%{"name" => "Refund above the limit", "href" => href} | _] =
             by["conversations"]["items"]

    assert href == "/orgs/#{org.slug}/projects/#{project.id}/tasks/cnv_1"
    assert [%{"name" => "Lin"}] = by["members"]["items"]
    assert by["members"]["since"] == "2026-12-01"
    assert [%{"name" => "Team key"}] = by["accounts"]["items"]
    assert [%{"day" => "2026-11-01", "tokens" => 9}] = data["year"]["days"]
  end

  test "one day and one model narrow every figure", %{conn: conn, org: org} do
    data =
      conn
      |> get(
        "/dashboard/api/v1/orgs/#{org.slug}/usage?days=7&utc_offset=480&day=2026-12-06&only=models&key=other"
      )
      |> json_response(200)
      |> Map.fetch!("data")

    assert %{"calls" => 2, "cost" => 0.5} = data["total"]
    assert data["previous"] == nil
    assert %{"by" => "models", "key" => "other", "name" => "other"} = data["only"]
  end

  test "a Swarm member reads the Swarm's usage without people or accounts; the organization's is refused",
       %{conn: conn, org: org, project: project} do
    member = user_fixture()
    {:ok, _} = Memberships.put_org_member(org.id, member.id, "member")
    {:ok, _} = Memberships.put_project_member(project.id, member.id, "user")
    conn = log_in_user(conn, member)

    data =
      conn
      |> get("/dashboard/api/v1/orgs/#{org.slug}/projects/#{project.id}/usage?utc_offset=480")
      |> json_response(200)
      |> Map.fetch!("data")

    assert Enum.map(data["breakdowns"], & &1["by"]) == ["models", "conversations"]

    assert conn
           |> get(
             "/dashboard/api/v1/orgs/#{org.slug}/projects/#{project.id}/usage?only=members&key=x"
           )
           |> json_response(403)

    assert conn |> get("/dashboard/api/v1/orgs/#{org.slug}/usage") |> json_response(403)
  end

  defp with_client(client) do
    previous = SystemsRuntime.get_env(:bridge_for_teams_core, :salix_client)
    SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, client)

    on_exit(fn ->
      if previous,
        do: SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, previous),
        else: SystemsRuntime.delete_env(:bridge_for_teams_core, :salix_client)
    end)
  end

  defp drain_all do
    case Reconciler.drain_once() do
      {:ok, 0} -> :ok
      {:ok, _} -> drain_all()
    end
  end
end
