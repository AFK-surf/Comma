defmodule SalixAgent.TeamWorkspace do
  @moduledoc """
  Whether a Salix Group is a Comma Team Workspace's, which runs only in the
  cloud: inside Salix and on its Tasks' L4ES sandboxes. It never connects a
  member's own computer, so a Task there is never placed on a Station (a
  desktop, a still.fail station or an Agent VMM Host) or the Cloud VM
  (docs/architecture/DOMAIN_CONCEPTS.md, "Team Workspaces run only in the
  cloud").

  Comma owns the answer (`Comma.Workspaces.team_group?/1`); Salix asks it
  as `SalixAgent.CloudVM` does, without a compile-time dependency. A Group of
  no Comma Workspace (a BridgeForTeams Project) is not one. A read that
  raises answers as `SalixAgent.CloudVM` does (not one): Comma's own routes
  already refuse every way a computer joins a Team Workspace's Group
  (`Comma.Workspaces.team_group?/1`), so this check only keeps a Task off a
  computer that is not there.
  """

  @workspaces :"Elixir.Comma.Workspaces"

  @spec cloud_only?(String.t() | nil) :: boolean()
  def cloud_only?(group_id) when is_binary(group_id) and group_id != "" do
    if Code.ensure_loaded?(@workspaces) and function_exported?(@workspaces, :team_group?, 1),
      do: apply(@workspaces, :team_group?, [group_id]) == true,
      else: false
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  def cloud_only?(_group_id), do: false
end
