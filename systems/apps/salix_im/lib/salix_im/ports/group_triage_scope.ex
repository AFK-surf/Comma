defmodule SalixIM.Ports.GroupTriageScope do
  @moduledoc """
  Resolves the product-owned `{project_id, agent_id}` scope of a Salix Group
  Router for shared Swarm knowledge (`triage_context_entries`).

  Salix cannot depend on the product (`bridge_for_teams_core`), so the product
  registers its implementation at start (`config :salix_im, :group_triage_scope`,
  mirroring `SalixIM.Ports.Organizations`). When unconfigured or when the
  organization, project, or Router is missing or archived, returns `:none`.
  """

  @type scope :: %{project_id: String.t(), agent_id: String.t()}

  @callback resolve_scope(
              tenant_id :: String.t(),
              group_id :: String.t(),
              router_agent_id :: String.t()
            ) :: {:ok, scope()} | :none

  @spec resolve(String.t(), String.t(), String.t()) :: {:ok, scope()} | :none
  def resolve(tenant_id, group_id, router_agent_id)
      when is_binary(tenant_id) and is_binary(group_id) and is_binary(router_agent_id) do
    case SystemsRuntime.get_env(:salix_im, :group_triage_scope) do
      nil -> :none
      module -> module.resolve_scope(tenant_id, group_id, router_agent_id)
    end
  rescue
    _exception -> :none
  catch
    _kind, _reason -> :none
  end

  def resolve(_tenant_id, _group_id, _router_agent_id), do: :none
end
