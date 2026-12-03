defmodule Comma.Workers.TeamWorkspaceResumption do
  @moduledoc """
  Makes the Salix scope of a reactivated Team Comma Workspace take writes
  again: the L4ES workspaces of its Group and of the Collaborative Task
  Groups it hosts are resumed (`Comma.Salix.Client.resume_workspace_scope/1`),
  so its coding sandboxes start as before a suspension.

  It runs under the workspace's lifecycle lock, like
  `Comma.Workers.TeamWorkspaceSuspension`, and reads the workspace there: an
  active one is resumed at its current `binding_version`, whichever
  reactivation enqueued the job; L4ES refuses an older version than it
  applied. A workspace suspended again since is left to its suspension.
  """

  use Oban.Worker,
    queue: :comma_external,
    max_attempts: 12,
    # One unfinished job per workspace and binding version: a newer
    # reactivation is never folded into a job already running. Each job
    # resumes at the version current when it takes the lock.
    unique: [
      period: :infinity,
      fields: [:worker, :args],
      keys: [:workspace_id, :binding_version],
      states: :incomplete
    ]

  alias Comma.Data.Workspace
  alias Comma.Repo
  alias Comma.Salix.Client, as: Salix
  alias Comma.TeamWorkspaces

  @doc "Enqueues the resumption of Comma Workspace `workspace_id`, bound at `binding_version`."
  def enqueue(workspace_id, binding_version) when is_binary(workspace_id) do
    args = %{"workspace_id" => workspace_id, "binding_version" => binding_version}
    Oban.insert!(Comma.Oban, new(args))
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"workspace_id" => workspace_id}}) do
    case TeamWorkspaces.with_workspace_lifecycle_lock(
           workspace_id,
           fn ->
             case Repo.get(Workspace, workspace_id) do
               %Workspace{kind: "team", status: status} = ws
               when status in ["active", "provisioning"] ->
                 resume(ws)

               _suspended_or_deleted ->
                 :ok
             end
           end,
           timeout: :infinity
         ) do
      {:ok, result} -> result
      {:error, reason} -> {:error, reason}
    end
  end

  defp resume(ws) do
    case Salix.resume_workspace_scope(%{
           "id" => ws.id,
           "salix_tenant_id" => ws.salix_tenant_id,
           "default_group_id" => ws.salix_group_id,
           "binding_version" => ws.binding_version
         }) do
      :ok -> :ok
      {:error, reason} when reason in [:salix_client_not_configured, :not_implemented] -> :ok
      {:error, reason} -> {:error, reason}
    end
  end
end
