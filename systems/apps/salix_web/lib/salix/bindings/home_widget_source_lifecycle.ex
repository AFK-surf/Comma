defmodule Salix.Bindings.HomeWidgetSourceLifecycle do
  @moduledoc """
  Runtime port bridging `SalixStore.HomeWidgets` post-commit source lifecycle
  transitions (pause on widget archive, resume on Undo) to `SalixAgent.Loops`.
  """

  @behaviour SalixStore.HomeWidgets.SourceLifecycle

  @impl true
  def release_after_pause(agent_id, loop_id),
    do: SalixAgent.Loops.release_after_pause(agent_id, loop_id)

  @impl true
  def adopt_after_resume(agent_id),
    do: SalixAgent.Loops.adopt_after_resume(agent_id)
end
