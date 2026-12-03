defmodule Comma.TeamWorkspaceCxoReadTest do
  @moduledoc """
  `Comma.TeamWorkspaces.cxo_read_workspace_groups/3`: CFT's CXO global read
  resolves Team Workspaces to Salix Groups only for active `kind: "team"`
  Workspaces of the asking org in its tenant; one still being made is named
  apart, and every other Workspace is left out.
  """
  use Comma.DataCase, async: false

  import Ecto.Query

  alias Comma.Data.Workspace
  alias Comma.{Repo, TeamWorkspaces, WorkspaceBootstrap}
  alias SalixStore.Ids

  setup do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(BillingCore.Repo)
    Ecto.Adapters.SQL.Sandbox.mode(BillingCore.Repo, {:shared, self()})
    :ok
  end

  defp unique(prefix), do: "#{prefix}_#{SystemsRuntime.Proc.unique_integer([:positive])}"

  defp user! do
    {:ok, user} = Comma.Accounts.create_user(%{"email" => "#{unique("u")}@comma.test"})
    user
  end

  defp team!(user, org_id, tenant, status) do
    bft_user_id = unique("bft")

    {:ok, ws} =
      TeamWorkspaces.provision_for_member(%{
        org_id: org_id,
        org_name: "Acme",
        org_salix_tenant_id: tenant,
        bft_user_id: bft_user_id,
        comma_user_id: user["id"],
        binding_id: "bnd_#{bft_user_id}",
        binding_version: 1
      })

    from(w in Workspace, where: w.id == ^ws["id"]) |> Repo.update_all(set: [status: status])
    Repo.get!(Workspace, ws["id"])
  end

  test "only active team Workspaces of the org in its tenant resolve to their Group" do
    org_id = unique("org")
    tenant = Ids.new_tenant_id()
    owner = user!()

    active = team!(owner, org_id, tenant, "active")
    making = team!(user!(), org_id, tenant, "provisioning")
    suspended = team!(user!(), org_id, tenant, "suspended")
    other_org = team!(user!(), unique("org"), Ids.new_tenant_id(), "active")
    {:ok, personal} = WorkspaceBootstrap.ensure_default(owner["id"])
    personal_id = personal["workspace"]["id"]

    ids = [active.id, making.id, suspended.id, other_org.id, personal_id, "wsp_unknown"]

    assert {:ok, %{"active" => found, "provisioning" => provisioning}} =
             TeamWorkspaces.cxo_read_workspace_groups(org_id, tenant, ids)

    assert found == %{active.id => active.salix_group_id}
    assert provisioning == [making.id]

    # The same Workspace asked under another tenant is not this org's.
    assert {:ok, %{"active" => %{}, "provisioning" => []}} =
             TeamWorkspaces.cxo_read_workspace_groups(org_id, Ids.new_tenant_id(), ids)
  end
end
