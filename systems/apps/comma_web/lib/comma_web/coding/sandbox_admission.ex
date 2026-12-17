defmodule CommaWeb.Coding.SandboxAdmission do
  @moduledoc """
  Whether a Comma Workspace may start a managed sandbox (L4ES)
  (`config :salix_web, :sandbox_admission`, `SalixWeb.CodingSandboxes.authorize/5`):
  not when it is suspended or deleted, nor when its owner's email is
  restricted (`Comma.Auth.EmailRestriction`). A Collaborative Task Group
  answers for its host Workspace. A Group of no Comma Workspace is admitted.
  The Workspace's own stations, a VMM Station or a member's computer, are not
  asked about.
  """

  import Ecto.Query

  alias Comma.Data.Workspace
  alias Comma.Repo

  def admitted?(tenant_id, group_id), do: check(tenant_id, group_id) == :ok

  @doc """
  `:ok`, `{:error, :restricted}` when the Workspace may not start a sandbox,
  or `{:error, :unavailable}` when its Group could not be read (no decision).
  """
  def check(tenant_id, group_id) when is_binary(tenant_id) and is_binary(group_id) do
    with {:ok, workspace_group_id} <- workspace_group_id(group_id),
         do: workspace_admitted?(tenant_id, workspace_group_id)
  end

  def check(_tenant_id, _group_id), do: :ok

  # A Collaborative Task Group answers for its host's home Group; one that
  # names none is admitted to nothing. A Group that cannot be read decides nothing.
  defp workspace_group_id(group_id) do
    case Salix.Control.Groups.get(group_id) do
      {:ok, %{"purpose" => "collaboration"} = group} ->
        case get_in(group, ["billing_owner", "home_group_id"]) do
          home when is_binary(home) and home != "" -> {:ok, home}
          _ -> {:error, :restricted}
        end

      {:ok, _group} ->
        {:ok, group_id}

      {:error, :not_found} ->
        {:ok, group_id}

      _ ->
        {:error, :unavailable}
    end
  end

  defp workspace_admitted?(tenant_id, workspace_group_id) do
    workspaces =
      Repo.all(
        from(w in Workspace,
          where: w.salix_tenant_id == ^tenant_id and w.salix_group_id == ^workspace_group_id,
          select: {w.status, w.owner_user_id}
        )
      )

    case Enum.find(workspaces, fn {status, _owner} -> status not in ~w(suspended deleted) end) do
      nil when workspaces != [] -> {:error, :restricted}
      nil -> :ok
      {_status, owner} -> if owner_admitted?(owner), do: :ok, else: {:error, :restricted}
    end
  end

  @doc """
  A sandbox create L4ES refused because it holds the Group's workspace
  suspended, while the Workspace here is active: its resumption was lost, so
  it is enqueued again (`Comma.Workers.TeamWorkspaceResumption`).
  """
  def resume_fenced(tenant_id, group_id) when is_binary(tenant_id) and is_binary(group_id) do
    with {:ok, workspace_group_id} <- workspace_group_id(group_id) do
      Repo.all(
        from(w in Workspace,
          where:
            w.salix_tenant_id == ^tenant_id and w.salix_group_id == ^workspace_group_id and
              w.kind == "team" and w.status in ["active", "provisioning"],
          select: {w.id, w.binding_version}
        )
      )
      |> Enum.each(fn {id, version} ->
        Comma.Workers.TeamWorkspaceResumption.enqueue(id, version)
      end)
    end

    :ok
  end

  def resume_fenced(_tenant_id, _group_id), do: :ok

  defp owner_admitted?(owner) do
    case owner && Comma.Accounts.get_user(owner) do
      {:ok, %{"email" => email}} when is_binary(email) ->
        not Comma.Auth.EmailRestriction.restricted?(email)

      _ ->
        true
    end
  end
end
