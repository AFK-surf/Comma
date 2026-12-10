defmodule SalixAgent.TeamWorkspace do
  @moduledoc """
  Whether a Salix Group is a Comma Team Workspace's (`kind == "team"`).

  A Team Workspace supports connecting the member's own computers
  (`:local_computers`) and running cloud machine work in L4ES sandboxes, and
  never uses a legacy Cloudflare Cloud VM.

  Comma owns the answer (`Comma.Workspaces.team_group?/1`); Salix asks it
  as `SalixAgent.CloudVM` does, without a compile-time dependency. A Group of
  no Comma Workspace (a BridgeForTeams Project) is not one.
  """

  @workspaces :"Elixir.Comma.Workspaces"

  @spec team_group?(String.t() | nil) :: boolean()
  def team_group?(group_id) do
    match?({:ok, true}, team_group_status(group_id))
  end

  @doc """
  Distinguishes a confirmed personal/non-team Group (`{:ok, false}`) from a
  lookup failure (`{:error, :unavailable}`) so callers that decide legacy
  Cloud VM fallback never fail open when Comma's database is unreachable.
  """
  @spec team_group_status(String.t() | nil) :: {:ok, boolean()} | {:error, :unavailable}
  def team_group_status(group_id) when is_binary(group_id) and group_id != "" do
    workspaces = SystemsRuntime.get_env(:salix_agent, :workspaces_mod, @workspaces)

    if Code.ensure_loaded?(workspaces) and function_exported?(workspaces, :team_group?, 1),
      do: {:ok, apply(workspaces, :team_group?, [group_id]) == true},
      else: {:ok, false}
  rescue
    DBConnection.OwnershipError -> {:ok, false}
    _ -> {:error, :unavailable}
  catch
    :exit, _ -> {:error, :unavailable}
  end

  def team_group_status(_group_id), do: {:ok, false}
end
