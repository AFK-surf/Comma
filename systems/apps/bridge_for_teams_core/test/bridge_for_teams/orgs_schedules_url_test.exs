defmodule BridgeForTeams.OrgsSchedulesUrlTest do
  @moduledoc """
  `BridgeForTeams.Orgs.schedules_url/1` resolves the dashboard Schedules URL
  for a Salix group when `:public_base_url` is configured and returns `nil`
  when unconfigured or unknown.
  """
  use SystemsClock.Case, async: false

  alias BridgeForTeams.{Orgs, Repo}
  alias BridgeForTeams.Schema.{Organization, Project}

  setup do
    Ecto.Adapters.SQL.Sandbox.checkout(Repo)
    previous_base = SystemsRuntime.get_env(:bridge_for_teams_web, :public_base_url)

    on_exit(fn ->
      case previous_base do
        nil -> SystemsRuntime.delete_env(:bridge_for_teams_web, :public_base_url)
        val -> SystemsRuntime.put_env(:bridge_for_teams_web, :public_base_url, val)
      end
    end)

    suffix = SystemsRuntime.Proc.unique_integer([:positive])
    tenant_id = SalixStore.Ids.new_tenant_id()
    group_id = SalixStore.Ids.new_group_id(tenant_id)

    org =
      %Organization{}
      |> Organization.changeset(%{
        name: "Schedules Url Org #{suffix}",
        slug: "schedules-url-org-#{suffix}",
        salix_tenant_id: tenant_id,
        billing_account_id: "bridge-ba-sched-url-#{suffix}"
      })
      |> Repo.insert!()

    project =
      %Project{}
      |> Project.changeset(%{
        org_id: org.id,
        name: "Alpha Swarm",
        slug: "alpha-swarm-#{suffix}",
        salix_group_id: group_id
      })
      |> Repo.insert!()

    %{org: org, project: project, group_id: group_id}
  end

  test "returns dashboard schedules URL when public_base_url is configured", ctx do
    SystemsRuntime.put_env(:bridge_for_teams_web, :public_base_url, "https://app.example.com/")

    assert Orgs.schedules_url(ctx.group_id) ==
             "https://app.example.com/orgs/#{ctx.org.slug}/projects/#{ctx.project.id}/schedules"
  end

  test "returns nil when public_base_url is missing, malformed, or group is unknown", ctx do
    SystemsRuntime.delete_env(:bridge_for_teams_web, :public_base_url)
    assert Orgs.schedules_url(ctx.group_id) == nil

    for bad_url <- [
          "",
          "not-a-url",
          "javascript:alert(1)",
          "https://app.example.com?foo=bar",
          "https://app.example.com#frag",
          "https://user:pass@app.example.com"
        ] do
      SystemsRuntime.put_env(:bridge_for_teams_web, :public_base_url, bad_url)
      assert Orgs.schedules_url(ctx.group_id) == nil
    end

    SystemsRuntime.put_env(:bridge_for_teams_web, :public_base_url, "https://app.example.com")
    assert Orgs.schedules_url(SalixStore.Ids.new_group_id(ctx.org.salix_tenant_id)) == nil
  end
end
