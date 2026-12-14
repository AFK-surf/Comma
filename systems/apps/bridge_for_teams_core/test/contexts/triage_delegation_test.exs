defmodule BridgeForTeams.TriageDelegationTest do
  use BridgeForTeams.DataCase, async: false

  alias BridgeForTeams.{Accounts, Orgs, TriageDelegation}
  alias BridgeForTeams.Schema.Project
  alias SalixStore.{Ids, ULID}

  defmodule UnavailableCmft do
    def resolve_cmft_project(_group_id), do: {:error, :unavailable}
  end

  setup do
    unless SystemsRuntime.Proc.whereis(Ids), do: start_supervised!(Ids)

    suffix = ULID.generate()

    {:ok, user} =
      Accounts.create_user(%{
        "email" => "triage-delegation-#{suffix}@example.com",
        "name" => "Triage owner"
      })

    {:ok, org} = Orgs.create_org(%{name: "Triage", slug: "triage-#{String.downcase(suffix)}"})
    group_id = Ids.new_group_id(Ids.new_tenant_id())

    org =
      Repo.update!(
        Ecto.Changeset.change(org, salix_tenant_id: Ids.tenant_id_from_group!(group_id))
      )

    project =
      Repo.insert!(%Project{
        org_id: org.id,
        name: "Triage",
        slug: "triage",
        salix_group_id: group_id,
        created_by_user_id: user.id
      })

    %{project: project}
  end

  test "Triage speaks through the Router only while the Router runs on CMFT", %{project: project} do
    group_id = project.salix_group_id
    assert {:ok, :triage} = TriageDelegation.triage_voice(group_id)

    project = cmft!(project, nil)
    assert {:ok, :router} = TriageDelegation.triage_voice(group_id)

    cmft!(project, "workers_only")
    assert {:ok, :triage} = TriageDelegation.triage_voice(group_id)

    SystemsRuntime.put_env(:bridge_for_teams_core, :triage_cmft_mod, UnavailableCmft)
    on_exit(fn -> SystemsRuntime.delete_env(:bridge_for_teams_core, :triage_cmft_mod) end)
    assert {:error, :cft_unavailable} = TriageDelegation.triage_voice(group_id)
    assert {:error, :cft_unavailable} = TriageDelegation.triage_voice(nil)
  end

  # A colleague hired before the probation was retired still has a probation
  # end in its row: it speaks as any other AI colleague.
  test "an AI colleague speaks as :operator, whatever its stored probation end, and not while paused",
       %{project: project} do
    group_id = project.salix_group_id

    set = fn fields ->
      BridgeForTeams.Repo.update_all(
        Ecto.Query.from(p in BridgeForTeams.Schema.Project, where: p.id == ^project.id),
        set: fields
      )
    end

    set.(
      operator_role_template: "customer_support",
      operator_charter: "Answer tickets.",
      operator_probation_days: 7,
      operator_probation_ends_at: DateTime.add(SystemsClock.utc_now(), 7 * 86_400, :second)
    )

    assert {:ok, :operator} = TriageDelegation.triage_voice(group_id)
    assert {:ok, false} = TriageDelegation.swarm_paused?(group_id)

    set.(operator_probation_days: 0, operator_probation_ends_at: nil)
    assert {:ok, :operator} = TriageDelegation.triage_voice(group_id)

    # Its Router on the CMFT machine is the voice, as for any Swarm.
    project = cmft!(project, nil)
    assert {:ok, :router} = TriageDelegation.triage_voice(group_id)
    assert {:ok, false} = TriageDelegation.swarm_paused?(group_id)

    # Paused by its lead: silent, whoever would speak.
    set.(operator_paused_at: SystemsClock.utc_now())
    assert {:ok, :paused} = TriageDelegation.triage_voice(group_id)
    assert {:ok, true} = TriageDelegation.swarm_paused?(group_id)
    cmft!(project, "workers_only")
    assert {:ok, :paused} = TriageDelegation.triage_voice(group_id)
  end

  defp cmft!(project, workspace_mode) do
    Repo.update!(
      Ecto.Changeset.change(project,
        execution_mode: "cmft",
        cmft_workspace_mode: workspace_mode,
        cmft_workspace_device_id: if(workspace_mode, do: "device-1")
      )
    )
  end
end
