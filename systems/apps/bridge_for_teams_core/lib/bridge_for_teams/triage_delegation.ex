defmodule BridgeForTeams.TriageDelegation do
  @moduledoc """
  Resolves the public voice and pause state for a Swarm (`SalixIM.Ports.CmftVoice`).
  """

  import Ecto.Query, only: [from: 2]

  alias BridgeForTeams.Schema.Project

  @doc """
  Who speaks publicly for `group_id`'s Triage (`SalixIM.Ports.CmftVoice`):
  `{:ok, :router}` when the Swarm's Router runs on its CMFT machine (not
  `workers_only`); for an AI colleague `{:ok, :operator}`, and
  `{:ok, :paused}` while its lead paused it (before any other answer);
  `{:ok, :triage}` otherwise. The retired probation columns are not read: a
  colleague hired before it was retired is `:operator` too. It reads the CMFT project
  authority directly (`BridgeForTeams.Cmft.resolve_cmft_project/1`, no cache),
  so a Repo that is not running yet answers `{:error, :cft_unavailable}` and
  the caller retries.
  """
  def triage_voice(group_id) when is_binary(group_id) and group_id != "" do
    operator = operator(group_id)

    case {operator, cmft_mod().resolve_cmft_project(group_id)} do
      {{_template, %DateTime{}}, _mode} ->
        {:ok, :paused}

      {_operator, {:ok, {:cmft, %{cmft_workspace_mode: "workers_only"}}}} ->
        operator_voice(operator)

      {_operator, {:ok, {:cmft, _project_ctx}}} ->
        {:ok, :router}

      {_operator, {:ok, :cloud}} ->
        operator_voice(operator)

      {_operator, _unavailable} ->
        {:error, :cft_unavailable}
    end
  rescue
    _exception -> {:error, :cft_unavailable}
  catch
    :exit, _reason -> {:error, :cft_unavailable}
  end

  def triage_voice(_group_id), do: {:error, :cft_unavailable}

  # An AI colleague (`BridgeForTeams.Operators`) speaks only through its
  # Router, which decides under its own standing rules when to ask its lead
  # first.
  defp operator_voice({template, _paused_at}) when is_binary(template), do: {:ok, :operator}
  defp operator_voice(_not_operator), do: {:ok, :triage}

  # The AI colleague profile of the Swarm of `group_id` (role, pause), or nil
  # for any other Swarm.
  defp operator(group_id) do
    from(p in Project,
      where:
        p.salix_group_id == ^group_id and is_nil(p.archived_at) and
          not is_nil(p.operator_role_template),
      select: {p.operator_role_template, p.operator_paused_at},
      limit: 1
    )
    |> BridgeForTeams.Repo.one()
  end

  @doc """
  Whether the Swarm of `group_id` is an AI colleague its lead paused
  (`SalixIM.Ports.CmftVoice.swarm_paused?/1`): its Router then hears no
  person's chat message. `{:error, :cft_unavailable}` when that cannot be read
  now, so the provider delivers again.
  """
  def swarm_paused?(group_id) when is_binary(group_id) and group_id != "" do
    case operator(group_id) do
      {_template, %DateTime{}} -> {:ok, true}
      _working -> {:ok, false}
    end
  rescue
    _exception -> {:error, :cft_unavailable}
  catch
    :exit, _reason -> {:error, :cft_unavailable}
  end

  def swarm_paused?(_group_id), do: {:ok, false}

  defp cmft_mod,
    do: SystemsRuntime.get_env(:bridge_for_teams_core, :triage_cmft_mod, BridgeForTeams.Cmft)
end
