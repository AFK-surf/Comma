defmodule CommaWeb.CollaborationTools do
  @moduledoc """
  Product adapter for `SalixAgent.Tools.Collaborations`.

  Strictly scoped to the active Comma Workspace's owner acting as a verified
  human person in the current turn (`SalixStore.ActingPerson.person/1`, never
  non-person background/proactive sources or other users), and isolated to the
  current Workspace domain (personal vs Team Workspace organization).
  """

  alias Comma.{Accounts, Collaborations, ProviderUserLinks, Workspaces}
  alias CommaWeb.{CollaborationNotice, TrustedPrincipal}

  def list(args, ctx) do
    with {:ok, workspace, user} <- authorize_owner(ctx),
         {:ok, status_filter} <- parse_status_filter(args),
         {:ok, items} <-
           Collaborations.list(user, %{},
             workspace_id: workspace["id"],
             status: status_filter
           ) do
      projected = Enum.map(items, &project_item/1)
      {:ok, %{"status" => "ok", "collaborations" => projected, "count" => length(projected)}}
    end
  end

  def accept(args, ctx) do
    with {:ok, workspace, user} <- authorize_owner(ctx),
         {:ok, id} <- collaboration_id(args),
         {:ok, %{"id" => row_id, "status" => status}} <-
           Collaborations.accept(user, %{}, id, workspace_id: workspace["id"]) do
      {:ok, %{"status" => status, "collaboration_id" => row_id}}
    end
  end

  def decline(args, ctx) do
    with {:ok, workspace, user} <- authorize_owner(ctx),
         {:ok, id} <- collaboration_id(args),
         {:ok, %{"id" => row_id, "status" => status} = row} <-
           Collaborations.decline(user, %{}, id, workspace_id: workspace["id"]) do
      CollaborationNotice.notify_member_changed(row)
      {:ok, %{"status" => status, "collaboration_id" => row_id}}
    end
  end

  defp authorize_owner(ctx) do
    with {:ok, %{"status" => "active", "owner_user_id" => owner_id} = workspace} <-
           fetch_workspace(ctx),
         :ok <- verify_owner_principal(ctx, workspace, owner_id),
         {:ok, user} <- fetch_active_owner(owner_id) do
      {:ok, workspace, user}
    else
      {:ok, _inactive_workspace} -> {:error, :workspace_not_found}
      {:error, _reason} = error -> error
    end
  end

  defp fetch_workspace(ctx) do
    case ctx[:group_id] do
      group_id when is_binary(group_id) and group_id != "" ->
        case Workspaces.get_by_group(group_id) do
          {:ok, workspace} -> {:ok, workspace}
          {:error, :not_found} -> {:error, :workspace_not_found}
        end

      _ ->
        {:error, :workspace_not_found}
    end
  end

  defp verify_owner_principal(ctx, workspace, owner_id) do
    case SalixStore.ActingPerson.person(ctx) do
      nil ->
        {:error, :owner_required}

      origin ->
        case TrustedPrincipal.from_origin(origin) do
          {:comma_user, ^owner_id} ->
            :ok

          {:provider_user, connect, subject} ->
            if workspace["kind"] != "team" and
                 ProviderUserLinks.resolve(connect, subject) == {:ok, owner_id} do
              :ok
            else
              {:error, :owner_required}
            end

          _other ->
            {:error, :owner_required}
        end
    end
  end

  defp fetch_active_owner(owner_id) do
    case Accounts.get_user(owner_id) do
      {:ok, %{"status" => "active"} = user} -> {:ok, user}
      {:ok, _inactive} -> {:error, :inactive_account}
      {:error, _} -> {:error, :inactive_account}
    end
  end

  defp parse_status_filter(args) when is_map(args) do
    case Map.get(args, "status") do
      nil -> {:ok, "all"}
      status when status in ["invited", "active", "all"] -> {:ok, status}
      _ -> {:error, :invalid_params}
    end
  end

  defp parse_status_filter(_args), do: {:ok, "all"}

  defp collaboration_id(args) when is_map(args) do
    case Map.get(args, "collaboration_id") do
      id when is_binary(id) ->
        trimmed = String.trim(id)
        if trimmed != "", do: {:ok, trimmed}, else: {:error, :invalid_params}

      _ ->
        {:error, :invalid_params}
    end
  end

  defp collaboration_id(_args), do: {:error, :invalid_params}

  defp project_item(item) do
    %{
      "collaboration_id" => item["id"],
      "status" => item["status"],
      "title" => item["title"],
      "task_id" => get_in(item, ["task", "id"]),
      "host" => %{
        "name" => get_in(item, ["host", "name"]),
        "email" => get_in(item, ["host", "email"])
      },
      "member_count" => item["member_count"],
      "invited_at" => item["invited_at"]
    }
  end
end
