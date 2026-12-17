defmodule SalixAgent.ExternalToolConfigCache.Supervisor do
  @moduledoc """
  Supervises `SalixAgent.ExternalToolConfigCache` and its dedicated build
  `TaskSupervisor` under `:rest_for_one`.

  When the cache server exits or restarts, `:rest_for_one` terminates and
  rebuilds `SalixAgent.ExternalToolConfigCache.TaskSup` so no orphan build
  tasks survive past a restart and the cache's in-flight cap stays exact.
  """

  use Supervisor

  def start_link(opts \\ []) do
    SystemsRuntime.Supervisor.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    Supervisor.init(
      [
        SalixAgent.ExternalToolConfigCache,
        {SystemsRuntime.TaskSupervisor, name: SalixAgent.ExternalToolConfigCache.TaskSup}
      ],
      strategy: :rest_for_one
    )
  end
end
