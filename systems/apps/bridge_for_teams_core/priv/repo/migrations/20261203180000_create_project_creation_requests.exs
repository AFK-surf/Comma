defmodule BridgeForTeams.Repo.Migrations.CreateProjectCreationRequests do
  use Ecto.Migration

  # Expand only: a new table. A Project creation request is one org member's
  # request for a new `"standard"` Agent Swarm while the Organization's strict
  # Swarm governance is on, and an owner's decision on it
  # (`BridgeForTeams.ProjectCreationRequests`). An approved request names the
  # Project it created.
  def change do
    create table(:project_creation_requests, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :org_id, references(:organizations, type: :binary_id, on_delete: :delete_all),
        null: false

      add :requester_user_id, references(:users, type: :binary_id, on_delete: :delete_all),
        null: false

      add :requested_lead_user_id, references(:users, type: :binary_id, on_delete: :delete_all),
        null: false

      add :requested_name, :string, null: false
      add :reason, :text
      add :status, :string, null: false, default: "pending"
      add :decided_by_user_id, references(:users, type: :binary_id, on_delete: :nilify_all)
      add :decided_at, :utc_datetime_usec
      add :decision_note, :text
      add :created_project_id, references(:projects, type: :binary_id, on_delete: :nilify_all)

      timestamps(type: :utc_datetime_usec, inserted_at: :created_at)
    end

    create constraint(:project_creation_requests, :project_creation_requests_status_valid,
             check: "status IN ('pending', 'approved', 'rejected', 'cancelled')"
           )

    # A request creates at most one Project, and an approved one names it.
    create unique_index(:project_creation_requests, [:created_project_id],
             where: "created_project_id IS NOT NULL"
           )

    # The owner's list of an Organization's requests, newest first, by status.
    create index(:project_creation_requests, [:org_id, :status, :created_at])

    # A member's own requests, and the pending cap per member.
    create index(:project_creation_requests, [:org_id, :requester_user_id, :created_at],
             name: :project_creation_requests_requester_index
           )
  end
end
