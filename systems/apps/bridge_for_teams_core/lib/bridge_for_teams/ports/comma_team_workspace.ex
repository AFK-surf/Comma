defmodule BridgeForTeams.Ports.CommaTeamWorkspace do
  @moduledoc """
  Narrow cross-subsystem port from BridgeForTeams to Comma for Team Workspace
  provisioning and suspension (team-workspace-design-v3.md §4.2).

  `bridge_for_teams_core` has zero compile-time dependency on `comma_core`.
  In production this port is implemented by
  `BridgeForTeams.Comma.TeamWorkspaceAdapter` (local-first with `:erpc`
  fallback); tests inject a stub via `:bridge_for_teams_core, :comma_team_workspace_adapter`.
  """

  @type provision_params :: %{
          org_id: String.t(),
          org_name: String.t(),
          org_salix_tenant_id: String.t(),
          bft_user_id: String.t(),
          comma_user_id: String.t(),
          binding_id: String.t(),
          binding_version: pos_integer(),
          idempotency_key: String.t(),
          org_projection_version: non_neg_integer(),
          org_slug: String.t() | nil,
          org_icon_hash: String.t() | nil,
          org_status: String.t() | nil,
          org_model_policy: map() | nil,
          org_role: String.t() | nil
        }

  @typedoc """
  A versioned org projection (`BridgeForTeams.TeamWorkspaceProjection`):
  `org` carries the org-level snapshot, `member` one member's org role.
  """
  @type org_projection_params :: %{
          required(:org_id) => String.t(),
          required(:version) => non_neg_integer(),
          optional(:org) => map(),
          optional(:member) => %{String.t() => String.t() | nil}
        }

  @type suspend_params :: %{
          org_id: String.t(),
          bft_user_id: String.t(),
          comma_user_id: String.t() | nil,
          workspace_id: String.t() | nil,
          binding_id: String.t(),
          binding_version: pos_integer(),
          idempotency_key: String.t()
        }

  @callback provision_member_workspace(provision_params()) ::
              {:ok, map()} | {:error, :stale_binding_version | term()}

  @callback suspend_member_workspace(suspend_params()) ::
              :ok | {:error, :stale_binding_version | term()}

  @callback apply_org_projection(org_projection_params()) :: {:ok, map()} | {:error, term()}

  @callback personal_dashboard_origins(String.t(), String.t(), [{String.t(), String.t()}]) ::
              {:ok, %{String.t() => String.t()}} | {:error, term()}

  @typedoc """
  The Salix Groups of the named Team Workspaces that CXO global read may
  target (`BridgeForTeams.CxoGlobalRead`): `"active"` maps each `kind: "team"`
  Workspace of the org, in the org's tenant, that is `active` now to its Group;
  `"provisioning"` lists those still being made. Any other id is left out.
  """
  @type cxo_read_groups :: %{String.t() => %{String.t() => String.t()} | [String.t()]}

  @callback cxo_read_workspace_groups(
              org_id :: String.t(),
              org_salix_tenant_id :: String.t(),
              workspace_ids :: [String.t()]
            ) :: {:ok, cxo_read_groups()} | {:error, term()}

  @optional_callbacks apply_org_projection: 1,
                      personal_dashboard_origins: 3,
                      cxo_read_workspace_groups: 3

  @doc "Returns the configured adapter module."
  @spec impl() :: module()
  def impl do
    SystemsRuntime.get_env(
      :bridge_for_teams_core,
      :comma_team_workspace_adapter,
      BridgeForTeams.Comma.TeamWorkspaceAdapter
    )
  end
end
