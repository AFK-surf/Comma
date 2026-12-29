defmodule SalixStore.HomeWidgets.SourceLifecycle do
  @moduledoc """
  Runtime port invoked by `SalixStore.HomeWidgets` after a Postgres transaction
  commits a widget-owned Loop pause or Undo resume, keeping `salix_store` free
  of compile-time dependencies on `salix_agent`.
  """

  @callback release_after_pause(agent_id :: String.t(), loop_id :: String.t()) :: :ok
  @callback adopt_after_resume(agent_id :: String.t()) :: :ok
  @optional_callbacks adopt_after_resume: 1
end
