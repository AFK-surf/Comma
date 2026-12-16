defmodule BridgeForTeams.Schema.Organization do
  @moduledoc """
  Account/billing/identity root (design §5 `organizations`). Maps 1:1 onto a
  Salix **tenant** (`salix_tenant_id`) — the IM/OAuth/API-key isolation root.
  """
  use Ecto.Schema
  import Ecto.Changeset

  alias BridgeForTeams.OrgSlug

  @max_icon_chars 512_000
  @icon_prefixes [
    "data:image/png;base64,",
    "data:image/jpeg;base64,",
    "data:image/jpg;base64,",
    "data:image/gif;base64,",
    "data:image/webp;base64,"
  ]

  # Default dashboard locale for members who haven't picked one. Mirrors
  # BridgeForTeamsWeb.I18n; nil means "no org default" (fall through to
  # Accept-Language). See docs/bridge-for-teams/design.md.
  @supported_locales ~w(en zh_Hans)

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  @timestamps_opts [
    type: :utc_datetime_usec,
    inserted_at: :created_at,
    autogenerate: {SystemsClock, :timestamp, [:utc_datetime_usec]}
  ]

  schema "organizations" do
    field :name, :string
    field :slug, :string
    field :status, :string, default: "active"
    field :icon, :string
    field :billing_account_id, :string
    field :default_locale, :string
    # Model governance (`BridgeForTeams.Models`), as Salix model choices
    # (`SalixAgent.ModelChoice` values): the choices this org's admins can give
    # to Agents (empty = every model), and the choice that a new Router or
    # Worker gets. A nil default = the platform model of the role.
    field :allowed_models, {:array, :map}, default: []
    field :default_router_model, :map
    field :default_task_model, :map, source: :default_worker_model
    # Whether a used-up subscription hands over to pay-per-use keys for a
    # model that both serve: the Swarm picker then offers the model's
    # pay-per-use choice, which runs on the subscription first.
    field :pay_per_use_fallback, :boolean, default: false
    # The Org <-> Salix link: the canonical Salix tenant id.
    field :salix_tenant_id, :string
    # Monotonic counter of the Org -> Team Comma Workspace projection
    # (`BridgeForTeams.TeamWorkspaceProjection`). Only that module advances
    # it, so it is not cast.
    field :team_projection_version, :integer, default: 0
    # Task handoff switches (`BridgeForTeams.PersonalBridge`), both off by
    # default: work may go from the organization to a member's linked personal
    # Comma, and from a member's personal Comma to the organization's Agent
    # Swarms. Only `handoff_policy_changeset/2` writes them.
    field :allow_cft_to_personal, :boolean, default: false
    field :allow_personal_to_cft, :boolean, default: false
    # Strict Agent Swarm governance (`BridgeForTeams.SwarmGovernance`), off by
    # default: a `"standard"` Swarm has at most one explicit lead, and an org
    # admin who is not an owner gets no role on a Swarm from that alone. Only
    # `governance_changeset/2` writes it.
    field :strict_swarm_governance, :boolean, default: false
    # CXO global read (`BridgeForTeams.CxoGlobalRead`): nil while it is off;
    # while it is on, the time it was turned on, from which the org's `"cxo"`
    # Swarm may read its other Swarms and Team Workspaces, never earlier.
    # Turning it off clears it; turning it on again writes the new time. Only
    # `cxo_global_read_changeset/2` writes it.
    field :cxo_global_read_enabled_at, :utc_datetime_usec
    # Member personal IM policies (`BridgeForTeams.MemberImPolicy`), both off
    # by default: require Feishu/Lark directory email match (disabling browser
    # OAuth fallback for phone-only directories), and force the attribution
    # suffix on owner-sent personal IM messages. Only
    # `member_im_policy_changeset/2` writes them.
    field :require_directory_email_match, :boolean, default: false
    field :personal_im_attribution_suffix, :boolean, default: false
    field :disabled_personal_im_capabilities, {:array, :string}, default: []
    field :standing_memory_enabled, :boolean, default: true

    has_many :memberships, BridgeForTeams.Schema.OrgMembership, foreign_key: :org_id
    has_many :projects, BridgeForTeams.Schema.Project, foreign_key: :org_id
    has_many :sso_connections, BridgeForTeams.Schema.OrgSsoConnection, foreign_key: :org_id

    timestamps()
  end

  @doc """
  Changeset for an organization. A new or changed name and slug must follow
  `BridgeForTeams.OrgSlug`.
  """
  @spec changeset(t() | Ecto.Changeset.t(), map()) :: Ecto.Changeset.t()
  def changeset(org, attrs) do
    org
    |> cast(attrs, [
      :name,
      :slug,
      :status,
      :icon,
      :billing_account_id,
      :salix_tenant_id,
      :default_locale,
      :allowed_models,
      :default_router_model,
      :default_task_model,
      :pay_per_use_fallback
    ])
    |> update_change(:icon, &blank_to_nil/1)
    |> update_change(:billing_account_id, &blank_to_nil/1)
    |> update_change(:salix_tenant_id, &blank_to_nil/1)
    |> update_change(:default_locale, &blank_to_nil/1)
    |> OrgSlug.normalize_changes(:name, :slug)
    |> reject_identity_update(attrs, :salix_tenant_id)
    |> validate_required([:name, :slug, :billing_account_id, :salix_tenant_id])
    |> OrgSlug.validate_changes(:name, :slug)
    |> validate_length(:icon, max: @max_icon_chars)
    |> validate_icon()
    |> validate_model_choices()
    |> validate_inclusion(:default_locale, @supported_locales)
    |> unique_constraint(:slug)
    |> unique_constraint(:billing_account_id)
    |> unique_constraint(:salix_tenant_id)
  end

  @doc "Changeset for the task handoff switches (owner or admin, audited by the caller)."
  @spec handoff_policy_changeset(t(), map()) :: Ecto.Changeset.t()
  def handoff_policy_changeset(org, attrs) do
    org
    |> cast(attrs, [:allow_cft_to_personal, :allow_personal_to_cft])
    |> validate_required([:allow_cft_to_personal, :allow_personal_to_cft])
  end

  @doc "Changeset for the strict Agent Swarm governance switch (owner only, audited by the caller)."
  @spec governance_changeset(t(), map()) :: Ecto.Changeset.t()
  def governance_changeset(org, attrs) do
    org
    |> cast(attrs, [:strict_swarm_governance])
    |> validate_required([:strict_swarm_governance])
  end

  @doc "Changeset for the CXO global read time (owner only, audited by the caller)."
  @spec cxo_global_read_changeset(t(), DateTime.t() | nil) :: Ecto.Changeset.t()
  def cxo_global_read_changeset(org, enabled_at),
    do: change(org, cxo_global_read_enabled_at: enabled_at)

  @doc "Changeset for the member personal IM policy switches (owner or admin, audited by the caller)."
  @spec member_im_policy_changeset(t(), map()) :: Ecto.Changeset.t()
  def member_im_policy_changeset(org, attrs) do
    org
    |> cast(attrs, [
      :require_directory_email_match,
      :personal_im_attribution_suffix,
      :disabled_personal_im_capabilities,
      :standing_memory_enabled
    ])
    |> validate_required([
      :require_directory_email_match,
      :personal_im_attribution_suffix,
      :standing_memory_enabled
    ])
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

  @doc "The locales accepted for `:default_locale`."
  @spec supported_locales() :: [String.t()]
  def supported_locales, do: @supported_locales

  defp blank_to_nil(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp blank_to_nil(value), do: value

  # The shape only; `BridgeForTeams.Models` checks choices against Salix. An
  # org default or allowed choice never holds the platform Router mark: only
  # the platform admin gives it, to Routers.
  defp validate_model_choices(changeset) do
    changeset
    |> validate_change(:allowed_models, fn :allowed_models, choices ->
      if Enum.all?(choices, &model_choice?/1), do: [], else: [allowed_models: "is invalid"]
    end)
    |> validate_change(:default_router_model, &validate_model_choice/2)
    |> validate_change(:default_task_model, &validate_model_choice/2)
  end

  defp validate_model_choice(field, choice),
    do: if(model_choice?(choice), do: [], else: [{field, "is invalid"}])

  defp model_choice?(%{"platform" => true}), do: false
  defp model_choice?(%{"kind" => kind}) when is_binary(kind), do: true
  defp model_choice?(_choice), do: false

  defp validate_icon(changeset) do
    validate_change(changeset, :icon, fn :icon, icon ->
      if Enum.any?(@icon_prefixes, &String.starts_with?(icon, &1)) do
        []
      else
        [icon: "must be an inline PNG, JPEG, GIF, or WebP data URL"]
      end
    end)
  end

  @type t :: %__MODULE__{}
end
