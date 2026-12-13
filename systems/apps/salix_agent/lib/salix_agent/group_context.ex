defmodule SalixAgent.GroupContext do
  @moduledoc """
  Group facts needed by agent control.

  `salix_agent` owns agent identity and runtime configuration. Group records
  are owned by the composition/control plane, so agent control reaches group
  facts through this port.
  """

  alias SalixStore.Ids

  @callback list(tenant_id :: String.t()) :: [map()] | {:error, term()}
  @callback get(group_id :: String.t(), tenant_id :: String.t()) ::
              {:ok, map()} | {:error, term()}

  # Whether the AI colleague of `group_id` is paused (CFT
  # `projects.operator_paused_at`). Asked only for a Group marked `operator`.
  @callback swarm_paused(group_id :: String.t()) :: {:ok, boolean()} | {:error, term()}

  @optional_callbacks swarm_paused: 1

  def list(tenant_id), do: impl().list(tenant_id)
  def get(group_id, tenant_id), do: impl().get(group_id, tenant_id)

  @doc """
  The pause gate of an AI colleague's background work: Agent and Task
  schedule fires, Loop adoption and a Loop's own outward host calls.

  `:working` for a Group whose record is read and is not marked `operator`
  (the CFT pause is not asked). For a Group marked `operator`: `:paused`
  while its lead paused it, `:working` otherwise. `{:error, reason}` when
  this cannot be decided: no binding yet (`:operator_pause_unbound`, as
  before `Salix.App.configure/0`), no Group record (`:group_not_found`), a
  failed read, or a binding without `swarm_paused/1`. The caller holds the
  work and tries again later; it never lets it through.
  """
  @spec operator_pause(String.t() | nil) :: :working | :paused | {:error, term()}
  def operator_pause(group_id) when is_binary(group_id) do
    impl = SystemsRuntime.get_env(:salix_agent, :group_context_mod)

    cond do
      not Ids.valid_group_id?(group_id) -> {:error, :group_not_found}
      is_nil(impl) -> {:error, :operator_pause_unbound}
      true -> operator_pause(impl, group_id)
    end
  rescue
    exception -> {:error, {:operator_pause_unavailable, Exception.message(exception)}}
  catch
    :exit, reason -> {:error, {:operator_pause_unavailable, reason}}
  end

  def operator_pause(_group_id), do: {:error, :group_not_found}

  @doc false
  @spec operator_paused_for_agent?(String.t() | nil, String.t() | nil) :: boolean()
  def operator_paused_for_agent?(agent_id, group_id \\ nil) do
    resolved =
      cond do
        Ids.valid_agent_id?(agent_id) -> Ids.group_id_from_agent!(agent_id)
        is_binary(group_id) and Ids.valid_group_id?(group_id) -> group_id
        true -> nil
      end

    is_binary(resolved) and operator_pause(resolved) == :paused
  end

  defp operator_pause(impl, group_id) do
    case impl.get(group_id, Ids.tenant_id_from_group!(group_id)) do
      {:ok, %{"operator" => true}} -> swarm_paused(impl, group_id)
      {:ok, _group} -> :working
      {:error, :not_found} -> {:error, :group_not_found}
      {:error, reason} -> {:error, reason}
    end
  end

  defp swarm_paused(impl, group_id) do
    if Code.ensure_loaded?(impl) and function_exported?(impl, :swarm_paused, 1) do
      case impl.swarm_paused(group_id) do
        {:ok, true} -> :paused
        {:ok, false} -> :working
        {:error, reason} -> {:error, reason}
        other -> {:error, {:unexpected, other}}
      end
    else
      {:error, :operator_pause_unbound}
    end
  end

  defp impl, do: SystemsRuntime.get_env(:salix_agent, :group_context_mod, __MODULE__.None)

  defmodule None do
    @moduledoc false
    @behaviour SalixAgent.GroupContext

    @impl true
    def list(_tenant_id), do: []

    @impl true
    def get(_group_id, _tenant_id), do: {:error, :not_found}
  end
end
