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
          binding_version: integer() | nil,
          workspace_kind: String.t() | nil
        }

  @callback eligibility(tenant_id :: String.t(), group_id :: String.t()) ::
              {:ok, eligibility()} | {:error, term()}

  @callback eligibility_with_memory(
              tenant_id :: String.t(),
              group_id :: String.t(),
              agent_id :: String.t()
            ) :: {:ok, eligibility(), map() | nil} | {:error, term()}

  @callback personal_provider_user_owner?(
              group_id :: String.t(),
              connect_id :: String.t(),
              subject_id :: String.t(),
              owner_user_id :: String.t()
            ) :: boolean()

  @optional_callbacks eligibility_with_memory: 3, personal_provider_user_owner?: 4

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

  @doc """
  Verifies that a provider user `(connect_id, subject_id)` is bound to the
  personal Workspace's sole owner. Fails closed (`false`) when unconfigured,
  not exported, or unavailable.
  """
  @spec personal_provider_user_owner?(String.t(), String.t(), String.t(), String.t()) ::
          boolean()
  def personal_provider_user_owner?(group_id, connect_id, subject_id, owner_user_id)
      when is_binary(group_id) and group_id != "" and is_binary(connect_id) and connect_id != "" and
             is_binary(subject_id) and subject_id != "" and is_binary(owner_user_id) and
             owner_user_id != "" do
    case SystemsRuntime.get_env(:salix_agent, :standing_memory_port_mod) do
      mod when is_atom(mod) and not is_nil(mod) ->
        if Code.ensure_loaded?(mod) and
             function_exported?(mod, :personal_provider_user_owner?, 4) do
          try do
            mod.personal_provider_user_owner?(group_id, connect_id, subject_id, owner_user_id) ==
              true
          rescue
            _ -> false
          catch
            :exit, _ -> false
          end
        else
          false
        end

      _ ->
        false
    end
  end

  def personal_provider_user_owner?(_group_id, _connect_id, _subject_id, _owner_user_id),
    do: false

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
        binding_version: nil,
        workspace_kind: nil
      },
      Map.new(overrides)
    )
  end
end
