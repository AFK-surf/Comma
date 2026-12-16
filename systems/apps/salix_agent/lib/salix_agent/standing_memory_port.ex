defmodule SalixAgent.StandingMemoryPort do
  @moduledoc """
  Port keeping `salix_agent` free of compile-time dependencies on `comma_core`
  and `comma_web` when checking Standing Memory sole-owner eligibility and
  workspace/organization toggles.

  Wired in `CommaWeb.Application` to `CommaWeb.StandingMemoryAdapter` via
  `:salix_agent, :standing_memory_port_mod`. Fails closed when unconfigured or
  unavailable.
  """

  @type eligibility :: %{
          eligible?: boolean(),
          sole_owner_user_id: String.t() | nil,
          privacy_group?: boolean(),
          enabled?: boolean(),
          org_disabled?: boolean(),
          binding_version: integer() | nil
        }

  @callback eligibility(tenant_id :: String.t(), group_id :: String.t()) ::
              {:ok, eligibility()} | {:error, term()}

  @callback eligibility_with_memory(
              tenant_id :: String.t(),
              group_id :: String.t(),
              agent_id :: String.t()
            ) :: {:ok, eligibility(), map() | nil} | {:error, term()}

  @optional_callbacks eligibility_with_memory: 3

  @doc "Whether a `StandingMemoryPort` adapter is currently registered."
  @spec configured?() :: boolean()
  def configured? do
    mod = SystemsRuntime.get_env(:salix_agent, :standing_memory_port_mod)
    is_atom(mod) and not is_nil(mod)
  end

  @spec eligibility(String.t(), String.t()) :: {:ok, eligibility()} | {:error, term()}
  def eligibility(tenant_id, group_id)
      when is_binary(tenant_id) and tenant_id != "" and is_binary(group_id) and group_id != "" do
    case SystemsRuntime.get_env(:salix_agent, :standing_memory_port_mod) do
      mod when is_atom(mod) and not is_nil(mod) ->
        try do
          mod.eligibility(tenant_id, group_id)
        rescue
          _ -> {:error, :standing_memory_port_unavailable}
        catch
          :exit, _ -> {:error, :standing_memory_port_unavailable}
        end

      _ ->
        {:error, :standing_memory_port_not_configured}
    end
  end

  def eligibility(_tenant_id, _group_id), do: {:error, :invalid_scope}

  @doc """
  Fetches eligibility together with the Agent-private Standing Memory partition
  in a single `condensed_workspaces` primary-key read when supported by the
  configured adapter (falling back to `eligibility/2` + `get_standing_memory/2`
  for adapters/mocks that only implement `eligibility/2`).
  """
  @spec eligibility_with_memory(String.t(), String.t(), String.t()) ::
          {:ok, eligibility(), map() | nil} | {:error, term()}
  def eligibility_with_memory(tenant_id, group_id, agent_id)
      when is_binary(tenant_id) and tenant_id != "" and is_binary(group_id) and group_id != "" and
             is_binary(agent_id) and agent_id != "" do
    case SystemsRuntime.get_env(:salix_agent, :standing_memory_port_mod) do
      mod when is_atom(mod) and not is_nil(mod) ->
        if Code.ensure_loaded?(mod) and function_exported?(mod, :eligibility_with_memory, 3) do
          try do
            mod.eligibility_with_memory(tenant_id, group_id, agent_id)
          rescue
            _ -> {:error, :standing_memory_port_unavailable}
          catch
            :exit, _ -> {:error, :standing_memory_port_unavailable}
          end
        else
          with {:ok, elig} <- eligibility(tenant_id, group_id) do
            if elig[:eligible?] == true and elig[:enabled?] == true and
                 elig[:privacy_group?] != true and elig[:org_disabled?] != true do
              store =
                SystemsRuntime.get_env(
                  :salix_agent,
                  :standing_memory_store_mod,
                  SalixStore.CondensedWorkspaces
                )

              case store.get_standing_memory(group_id, agent_id) do
                {:ok, memory} -> {:ok, elig, memory}
                {:error, reason} -> {:error, reason}
              end
            else
              {:ok, elig, nil}
            end
          end
        end

      _ ->
        {:error, :standing_memory_port_not_configured}
    end
  end

  def eligibility_with_memory(_tenant_id, _group_id, _agent_id), do: {:error, :invalid_scope}

  @doc "Default fail-closed ineligible payload."
  @spec ineligible(keyword()) :: eligibility()
  def ineligible(overrides \\ []) do
    Map.merge(
      %{
        eligible?: false,
        sole_owner_user_id: nil,
        privacy_group?: false,
        enabled?: false,
        org_disabled?: false,
        binding_version: nil
      },
      Map.new(overrides)
    )
  end
end
