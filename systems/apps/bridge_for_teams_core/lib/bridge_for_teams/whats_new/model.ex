defmodule BridgeForTeams.WhatsNew.Model do
  @moduledoc """
  The model boundary of What's new: it reads the code changes of a dashboard
  version and answers the decoded JSON entry. The implementation runs in Salix
  on the platform's own model; `BridgeForTeams.WhatsNew` checks the entry.
  """

  @callback write(version :: String.t(), changes :: String.t()) ::
              {:ok, map()} | {:error, term()}

  @spec impl() :: module() | nil
  def impl, do: SystemsRuntime.get_env(:bridge_for_teams_core, :whats_new_model)
end
