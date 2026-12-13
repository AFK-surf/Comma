defmodule SalixAgent.TestSupport.OperatorPause do
  @moduledoc """
  The Group port with CFT's pause read in place: Group records come from the
  control store as `Salix.Bindings.AgentGroupContext` reads them (a missing
  record is `:not_found`), and `swarm_paused/1` answers what the test set and
  counts each call.

  `install!/0` binds it for the test, working, and restores the binding on
  exit; `set/1` takes `:working`, `:paused`, `:unreadable` (the pause read
  fails) or `:group_unreadable` (the Group record read fails).
  """

  @behaviour SalixAgent.GroupContext

  alias SalixAgent.TestSupport.GroupContext

  def install! do
    previous = SystemsRuntime.get_env(:salix_agent, :group_context_mod)
    SystemsRuntime.put_env(:salix_agent, :group_context_mod, __MODULE__)
    SystemsRuntime.PersistentTerm.put({__MODULE__, :calls}, :atomics.new(1, signed: false))
    set(:working)

    ExUnit.Callbacks.on_exit(fn ->
      if previous,
        do: SystemsRuntime.put_env(:salix_agent, :group_context_mod, previous),
        else: SystemsRuntime.delete_env(:salix_agent, :group_context_mod)

      SystemsRuntime.PersistentTerm.erase({__MODULE__, :answer})
      SystemsRuntime.PersistentTerm.erase({__MODULE__, :calls})
    end)

    :ok
  end

  def set(answer) when answer in [:working, :paused, :unreadable, :group_unreadable],
    do: SystemsRuntime.PersistentTerm.put({__MODULE__, :answer}, answer)

  @doc "How many times the pause was read since `install!/0`."
  def calls, do: :atomics.get(SystemsRuntime.PersistentTerm.get({__MODULE__, :calls}), 1)

  @impl true
  def list(tenant_id), do: GroupContext.list(tenant_id)

  @impl true
  def get(group_id, tenant_id) do
    with :ok <- group_readable(),
         {:ok, %{body: body}} <- SalixStore.S3.get(SalixStore.Keys.ctl_group(group_id)),
         {:ok, %{"tenant_id" => ^tenant_id} = group} <- Jason.decode(body) do
      {:ok, group}
    else
      {:ok, _other_tenant} -> {:error, :not_found}
      {:error, _reason} = error -> error
    end
  end

  defp group_readable do
    if SystemsRuntime.PersistentTerm.get({__MODULE__, :answer}) == :group_unreadable,
      do: {:error, :unavailable},
      else: :ok
  end

  @impl true
  def swarm_paused(_group_id) do
    :atomics.add(SystemsRuntime.PersistentTerm.get({__MODULE__, :calls}), 1, 1)

    case SystemsRuntime.PersistentTerm.get({__MODULE__, :answer}) do
      :working -> {:ok, false}
      :paused -> {:ok, true}
      :unreadable -> {:error, :cft_unavailable}
      :group_unreadable -> {:ok, false}
    end
  end
end
