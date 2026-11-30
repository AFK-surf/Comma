defmodule Comma.Ports.CftBridge do
  @moduledoc """
  Narrow port from `comma_core` / `comma_web` to BridgeForTeams (CFT).

  `comma_core` has zero compile-time dependency on `bridge_for_teams_*`. The
  concrete adapter is injected via `:comma_core, :cft_bridge_mod` (local call
  in unified nodes or `:erpc` across pods). When unconfigured, every callback
  fails closed with `{:error, :bft_subsystem_unavailable}` and never raises.
  """

  @callback claim_pending_bindings(comma_user_id :: String.t(), verified_email :: String.t()) ::
              {:ok, [map()]} | {:error, term()}

  @callback list_pending_invitations(comma_user_id :: String.t()) ::
              {:ok, [map()]} | {:error, term()}

  @callback accept_member_binding(%{
              comma_user_id: String.t(),
              binding_id: String.t(),
              binding_version: pos_integer()
            }) :: {:ok, map()} | {:error, :stale_binding_version | term()}

  @callback decline_member_binding(%{
              comma_user_id: String.t(),
              binding_id: String.t(),
              binding_version: pos_integer()
            }) :: :ok | {:error, :stale_binding_version | term()}

  @callback notify_member_account_deleted(%{
              org_id: String.t(),
              bft_user_id: String.t(),
              comma_user_id: String.t(),
              workspace_id: String.t(),
              binding_id: String.t(),
              binding_version: pos_integer()
            }) ::
              {:ok, %{binding_version: pos_integer(), status: String.t()}}
              | {:error, :stale_binding_version | term()}

  @callback resolve_member_binding(%{
              org_salix_tenant_id: String.t(),
              comma_user_id: String.t() | nil,
              connect_id: String.t() | nil,
              provider_subject_type: String.t() | nil,
              subject: String.t() | nil,
              group_id: String.t(),
              origin_message_ref: map() | String.t(),
              origin_thread_id: String.t() | nil
            }) ::
              {:ok,
               %{
                 org_id: String.t(),
                 bft_user_id: String.t(),
                 comma_user_id: String.t(),
                 team_workspace_id: String.t(),
                 binding_id: String.t(),
                 binding_version: pos_integer(),
                 audience_scope: :internal_only | :external_or_mixed | :unknown,
                 can_access_group: boolean()
               }}
              | {:error, :not_cft_org | :not_member | :not_bound | term()}

  @callback verify_receipt_delivery(%{
              org_id: String.t(),
              sender_bft_user_id: String.t(),
              sender_binding_id: String.t(),
              sender_binding_version: pos_integer(),
              recipient_bft_user_id: String.t(),
              binding_id: String.t(),
              binding_version: pos_integer(),
              origin_group_id: String.t(),
              origin_message_ref: map() | String.t(),
              origin_thread_id: String.t() | nil
            }) :: {:ok, %{allowed: boolean(), reason: atom() | nil}} | {:error, term()}

  @callback list_active_org_bindings(org_id :: String.t()) ::
              {:ok, [map()]} | {:error, term()}

  @callback list_accessible_swarms(org_id :: String.t(), bft_user_id :: String.t()) ::
              {:ok, [map()]} | {:error, term()}

  @callback send_to_swarm(
              org_id :: String.t(),
              bft_user_id :: String.t(),
              swarm_id :: String.t(),
              payload :: map()
            ) :: {:ok, map()} | {:error, term()}

  @doc "Returns the configured adapter module, or `nil` when unconfigured."
  @spec impl() :: module() | nil
  def impl do
    mod =
      SystemsRuntime.get_env(:comma_core, :cft_bridge_mod) ||
        SystemsRuntime.get_env(:comma_core, :cft_bridge_adapter)

    case mod do
      m when is_atom(m) and not is_nil(m) -> m
      _ -> nil
    end
  end

  def claim_pending_bindings(comma_user_id, verified_email),
    do: dispatch(:claim_pending_bindings, [comma_user_id, verified_email])

  def list_pending_invitations(comma_user_id),
    do: dispatch(:list_pending_invitations, [comma_user_id])

  def accept_member_binding(params),
    do: dispatch(:accept_member_binding, [params])

  def decline_member_binding(params),
    do: dispatch(:decline_member_binding, [params])

  def notify_member_account_deleted(params),
    do: dispatch(:notify_member_account_deleted, [params])

  def resolve_member_binding(params),
    do: dispatch(:resolve_member_binding, [params])

  def verify_receipt_delivery(params),
    do: dispatch(:verify_receipt_delivery, [params])

  def list_active_org_bindings(org_id),
    do: dispatch(:list_active_org_bindings, [org_id])

  def list_accessible_swarms(org_id, bft_user_id),
    do: dispatch(:list_accessible_swarms, [org_id, bft_user_id])

  def send_to_swarm(org_id, bft_user_id, swarm_id, payload),
    do: dispatch(:send_to_swarm, [org_id, bft_user_id, swarm_id, payload])

  defp dispatch(fun, args) do
    case impl() do
      nil ->
        {:error, :bft_subsystem_unavailable}

      mod ->
        if Code.ensure_loaded?(mod) and function_exported?(mod, fun, length(args)) do
          apply(mod, fun, args)
        else
          {:error, :bft_subsystem_unavailable}
        end
    end
  end
end
