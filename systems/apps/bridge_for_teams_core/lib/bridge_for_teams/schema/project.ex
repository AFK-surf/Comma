defmodule BridgeForTeams.Schema.Project do
  @moduledoc """
  A project (design §5 `projects`). Maps 1:1 onto a Salix **group**
  (`salix_group_id`) within its org's tenant — the group scopes
  the project's agents, OAuth bindings and conversations (design §2).
  """
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  @timestamps_opts [
    type: :utc_datetime_usec,
    inserted_at: :created_at,
    autogenerate: {SystemsClock, :timestamp, [:utc_datetime_usec]}
  ]

  schema "projects" do
    field :name, :string
    field :slug, :string
    field :status, :string, default: "active"
    # The Project <-> Salix link (design §2): the canonical Salix group id.
    field :salix_group_id, :string
    field :archived_at, :utc_datetime_usec
    field :execution_mode, :string, default: "cloud"
    field :cmft_config, :map, default: %{}
    field :mcp_revision, :integer, default: 1
    # An existing Monoid (still.fail) workspace bound as this Swarm's CMFT
    # runtime: its `stillfail` Device id in the Swarm's Salix group, and which
    # agents it runs (`"workers_only"`: Workers, the Router stays in the cloud;
    # `"full"`: Router and Workers). Both nil when no workspace is bound.
    field :cmft_workspace_device_id, :string
    field :cmft_workspace_mode, :string

    belongs_to :org, BridgeForTeams.Schema.Organization
    belongs_to :department, BridgeForTeams.Schema.Department
    # Who created the Agent Swarm; nil for rows predating the column and for
    # system-created projects. Ordinary org members are quota-limited by it.
    belongs_to :created_by_user, BridgeForTeams.Schema.User

    has_many :memberships, BridgeForTeams.Schema.ProjectMembership, foreign_key: :project_id
    has_many :agents, BridgeForTeams.Schema.Agent, foreign_key: :project_id

    timestamps()
  end

  @doc "Changeset for a project. unique(org_id, slug); archiving releases the slug."
  @spec changeset(t() | Ecto.Changeset.t(), map()) :: Ecto.Changeset.t()
  def changeset(project, attrs) do
    project
    |> cast(attrs, [
      :org_id,
      :name,
      :slug,
      :status,
      :salix_group_id,
      :archived_at,
      :created_by_user_id
    ])
    |> reject_identity_update(attrs, :salix_group_id)
    |> validate_required([:org_id, :name, :salix_group_id])
    |> validate_active_slug()
    # The unique index is (org_id, slug); report violations on :slug so forms
    # surface the error on the field the user actually typed.
    |> unique_constraint(:slug, name: :projects_org_id_slug_index)
    |> unique_constraint(:salix_group_id)
  end

  @doc """
  Set the Project's department. Only Project creation and
  `BridgeForTeams.Departments` (under the organization lock, with search list
  reconciliation) write `department_id`; `changeset/2` does not cast it.
  """
  @spec put_department(Ecto.Changeset.t(), Ecto.UUID.t() | nil) :: Ecto.Changeset.t()
  def put_department(%Ecto.Changeset{} = changeset, department_id) do
    changeset
    |> put_change(:department_id, department_id)
    |> foreign_key_constraint(:department_id)
  end

  @doc "Changeset that only moves an existing Project to `department_id` (or none)."
  @spec department_changeset(t(), Ecto.UUID.t() | nil) :: Ecto.Changeset.t()
  def department_changeset(%__MODULE__{} = project, department_id) do
    project |> change() |> put_department(department_id)
  end

  @doc "Changeset for CMFT execution mode and configuration on a Project."
  @spec cmft_changeset(t(), map()) :: Ecto.Changeset.t()
  def cmft_changeset(%__MODULE__{} = project, attrs) do
    project
    |> cast(attrs, [:execution_mode, :cmft_config, :mcp_revision])
    |> validate_inclusion(:execution_mode, ["cloud", "cmft"])
    |> validate_number(:mcp_revision, greater_than_or_equal_to: 1)
  end

  @doc "Changeset binding (or unbinding, with nils) an existing Monoid workspace as CMFT runtime."
  @spec cmft_workspace_changeset(t(), map()) :: Ecto.Changeset.t()
  def cmft_workspace_changeset(%__MODULE__{} = project, attrs) do
    project
    |> cast(attrs, [:cmft_workspace_device_id, :cmft_workspace_mode, :mcp_revision])
    |> validate_inclusion(:cmft_workspace_mode, ["workers_only", "full"])
    |> validate_length(:cmft_workspace_device_id, min: 1, max: 255)
    |> validate_workspace_binding()
    |> check_constraint(:cmft_workspace_mode, name: :projects_cmft_workspace_mode_valid)
    |> check_constraint(:cmft_workspace_device_id,
      name: :projects_cmft_workspace_binding_complete
    )
  end

  defp validate_workspace_binding(changeset) do
    device = get_field(changeset, :cmft_workspace_device_id)
    mode = get_field(changeset, :cmft_workspace_mode)

    if is_nil(device) == is_nil(mode),
      do: changeset,
      else: add_error(changeset, :cmft_workspace_mode, "must be set together with the device")
  end

  defp reject_identity_update(%Ecto.Changeset{data: %{id: nil}} = changeset, _attrs, _field),
    do: changeset

  defp reject_identity_update(changeset, attrs, field) do
    if Map.has_key?(attrs, field) or Map.has_key?(attrs, Atom.to_string(field)) do
      add_error(changeset, field, "is immutable")
    else
      changeset
    end
  end

  # Active projects need a slug; archived ones have released theirs (NULL) so
  # the name can be recreated — archiving is one-way, there is no unarchive.
  defp validate_active_slug(changeset) do
    if get_field(changeset, :archived_at) do
      changeset
    else
      validate_required(changeset, [:slug])
    end
  end

  @type t :: %__MODULE__{}
end
