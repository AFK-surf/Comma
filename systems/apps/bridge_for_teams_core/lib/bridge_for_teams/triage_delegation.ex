defmodule BridgeForTeams.TriageDelegation do
  @moduledoc """
  Resolves the public voice for a Swarm (`SalixIM.Ports.CmftVoice`).
  """

  @doc """
  Who speaks publicly for `group_id`'s Triage (`SalixIM.Ports.CmftVoice`):
  `{:ok, :router}` when the Swarm's Router runs on its CMFT machine (not
  `workers_only`); `{:ok, :triage}` otherwise. It reads the CMFT project
  authority directly (`BridgeForTeams.Cmft.resolve_cmft_project/1`, no cache),
  so a Repo that is not running yet answers `{:error, :cft_unavailable}` and
  the caller retries.
  """
  def triage_voice(group_id) when is_binary(group_id) and group_id != "" do
    case cmft_mod().resolve_cmft_project(group_id) do
      {:ok, {:cmft, %{cmft_workspace_mode: "workers_only"}}} ->
        {:ok, :triage}

      {:ok, {:cmft, _project_ctx}} ->
        {:ok, :router}

      {:ok, :cloud} ->
        {:ok, :triage}

      _unavailable ->
        {:error, :cft_unavailable}
    end
  rescue
    _exception -> {:error, :cft_unavailable}
  catch
    :exit, _reason -> {:error, :cft_unavailable}
  end

  def triage_voice(_group_id), do: {:error, :cft_unavailable}

  defp cmft_mod,
    do: SystemsRuntime.get_env(:bridge_for_teams_core, :triage_cmft_mod, BridgeForTeams.Cmft)
end
