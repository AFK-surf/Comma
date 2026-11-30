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
          org_salix_tenant_id: String.t() | nil,
          bft_user_id: String.t(),
          comma_user_id: String.t(),
          binding_id: String.t(),
          binding_version: pos_integer(),
          idempotency_key: String.t()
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
