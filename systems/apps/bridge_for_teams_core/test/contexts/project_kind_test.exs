defmodule BridgeForTeams.ProjectKindTest do
  @moduledoc """
  A Project's `kind`: `"standard"` unless created otherwise, never changed
  after creation, at most one active `"cxo"` and one active `"privacy"`
  Project per organization, and projected once onto its Salix Group.
  """
  use BridgeForTeams.DataCase, async: true

  alias BridgeForTeams.{Orgs, Projects}
  alias BridgeForTeams.Schema.{Project, ReconcileOutbox}

  setup do
    {:ok, org} = Orgs.create_org(%{name: "Acme", slug: "acme"})
    %{org: org}
  end

  defp create(org, slug, opts \\ []),
    do: Projects.create_project(org.id, %{name: slug, slug: slug}, opts)

  defp create_group_attrs(project) do
    Repo.get_by!(ReconcileOutbox,
      aggregate: "project",
      aggregate_id: project.id,
      op: "create_group"
    ).payload["attrs"]
  end

  defp kind_error(%Ecto.Changeset{} = changeset),
    do: changeset |> errors_on() |> Map.get(:kind)

  test "a Project is standard unless created with another kind; attrs cannot set it", %{
    org: org
  } do
    assert {:ok, %Project{kind: "standard"} = plain} = create(org, "plain")
    assert Repo.reload!(plain).kind == "standard"

    assert {:ok, %Project{kind: "standard"}} =
             Projects.create_project(org.id, %{"name" => "x", "slug" => "x", "kind" => "cxo"})

    assert {:ok, %Project{kind: "cxo"}} = create(org, "board", kind: "cxo")
    assert {:ok, %Project{kind: "privacy"}} = create(org, "private", kind: "privacy")
  end

  test "an unknown kind is refused by the changeset and by the database", %{org: org} do
    assert {:error, %Ecto.Changeset{} = changeset} = create(org, "odd", kind: "secret")
    assert kind_error(changeset) == ["is invalid"]

    {:ok, project} = create(org, "plain")

    assert_raise Postgrex.Error, ~r/projects_kind_valid/, fn ->
      Repo.query!("UPDATE projects SET kind = 'secret' WHERE id = $1", [
        Ecto.UUID.dump!(project.id)
      ])
    end
  end

  test "kind never changes after creation", %{org: org} do
    {:ok, project} = create(org, "plain")

    for attrs <- [%{"kind" => "cxo"}, %{kind: "privacy"}, %{"kind" => "standard"}] do
      assert {:error, changeset} = Projects.update_project(project, attrs)
      assert kind_error(changeset) == ["is immutable"]
    end

    assert Repo.reload!(project).kind == "standard"
  end

  test "an organization has at most one active cxo and one active privacy Project", %{org: org} do
    {:ok, cxo} = create(org, "board", kind: "cxo")
    {:ok, privacy} = create(org, "private", kind: "privacy")

    assert {:error, changeset} = create(org, "board-2", kind: "cxo")
    assert kind_error(changeset) == ["an organization has at most one active cxo project"]

    assert {:error, changeset} = create(org, "private-2", kind: "privacy")
    assert kind_error(changeset) == ["an organization has at most one active privacy project"]

    # Archiving frees the slot.
    {:ok, _archived} = Projects.archive_project(cxo)
    {:ok, _archived} = Projects.archive_project(privacy)
    assert {:ok, %Project{kind: "cxo"}} = create(org, "board-2", kind: "cxo")
    assert {:ok, %Project{kind: "privacy"}} = create(org, "private-2", kind: "privacy")

    # Another organization has slots of its own.
    {:ok, other} = Orgs.create_org(%{name: "Other", slug: "other"})
    assert {:ok, %Project{kind: "cxo"}} = create(other, "board", kind: "cxo")
    assert {:ok, %Project{kind: "privacy"}} = create(other, "private", kind: "privacy")
  end

  test "the Salix Group is created with the Project's kind", %{org: org} do
    {:ok, plain} = create(org, "plain")
    {:ok, cxo} = create(org, "board", kind: "cxo")
    {:ok, privacy} = create(org, "private", kind: "privacy")

    # A standard Group carries no project_kind: its absence reads as standard.
    refute Map.has_key?(create_group_attrs(plain), "project_kind")
    assert create_group_attrs(cxo)["project_kind"] == "cxo"
    assert create_group_attrs(privacy)["project_kind"] == "privacy"

    # No later Group update carries it.
    for project <- [plain, cxo, privacy] do
      updates =
        Repo.all(
          from(r in ReconcileOutbox,
            where:
              r.aggregate == "project" and r.aggregate_id == ^project.id and
                r.op == "update_group"
          )
        )

      refute Enum.any?(updates, &Map.has_key?(&1.payload["attrs"], "project_kind"))
    end
  end
end
