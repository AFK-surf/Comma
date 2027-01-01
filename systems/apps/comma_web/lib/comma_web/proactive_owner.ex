defmodule CommaWeb.ProactiveOwner do
  @moduledoc """
  Shared, fail-closed owner identity resolution for station-hosted Task rows
  (`SalixStore.StationTaskIndex`) read by proactive consumers (`MemberPortrait`,
  `ProactiveResearch`, `ProactiveExecution`).

  Always requires a valid `owner_email` for `owner_user_id`. Bound still.fail
  device owner emails (`SalixEnv.StillfailDevices.owner_emails_by_device/1`,
  allowing a personal owner's still.fail email to differ from their Comma
  email) are admitted ONLY when `owner_user_id` is verified as the sole owner
  and member of a single-owner personal Workspace for `group_id`. In shared or
  multi-member Workspaces, rows must match `owner_email` strictly.
  """

  require Logger

  @doc "Normalized lowercase owner email for `owner_user_id`, or nil."
  def owner_email(owner_user_id) when is_binary(owner_user_id) do
    case Comma.Accounts.get_user(owner_user_id) do
      {:ok, %{"email" => email}} -> normalize_email(email)
      _ -> nil
    end
  rescue
    _ -> nil
  end

  def owner_email(_owner_user_id), do: nil

  @doc """
  True when `workspace` is a single-owner standard or team Workspace with
  `owner_user_id` as its owner and sole member.
  """
  def single_owner_workspace?(%{"owner_user_id" => owner} = workspace, owner_user_id)
      when is_binary(owner_user_id) and owner == owner_user_id do
    group = workspace["default_group_id"] || workspace["salix_group_id"] || workspace["group_id"]

    internal? =
      not Map.has_key?(workspace, "group_id") and workspace["status"] in [nil, "active"]

    loaded? =
      case workspace["members"] do
        [%{"user_id" => ^owner_user_id} = member] -> member["role"] in [nil, "owner"]
        _ -> false
      end

    is_nil(workspace["home_group_id"]) and not match?([_, _ | _], workspace["members"]) and
      Map.get(workspace, "kind", "standard") in ["standard", "team"] and
      workspace["status"] in [nil, "active", "ready"] and
      ((internal? and loaded?) or active_sole_owner_group?(group, owner_user_id))
  end

  def single_owner_workspace?(_workspace, _owner_user_id), do: false

  defp active_sole_owner_group?(group, owner_user_id) when is_binary(group) do
    with {:ok, record} <- Comma.Workspaces.get_by_group(group),
         true <- record["status"] == "active" and record["kind"] in ["standard", "team"] do
      Comma.Workspaces.sole_owner_user_id(group) == {:ok, owner_user_id}
    else
      _ -> false
    end
  end

  defp active_sole_owner_group?(_group, _owner_user_id), do: false

  @doc """
  True only when `workspace` has `owner_user_id` as its owner and sole member.
  Only in that single-owner personal Workspace can the Group's still.fail
  station bindings be attributed unambiguously to `owner_user_id`.
  """
  def personal_workspace_owner?(workspace, owner_user_id),
    do:
      single_owner_workspace?(workspace, owner_user_id) and
        Map.get(workspace, "kind", "standard") == "standard"

  @doc """
  Bound still.fail owner email per `device_id` attributable to `owner_user_id`
  in `group_id`. Returns `%{}` unless `owner_user_id` is proven to be the sole
  owner and member of `group_id`'s Workspace (fail-closed in shared Workspaces).
  """
  def device_owner_emails(group_id, owner_user_id, workspace \\ nil)

  def device_owner_emails(group_id, owner_user_id, workspace)
      when is_binary(group_id) and is_binary(owner_user_id) do
    resolved_workspace =
      if is_map(workspace) do
        workspace
      else
        case Comma.Workspaces.get_by_group(group_id) do
          {:ok, ws} -> ws
          _ -> nil
        end
      end

    if personal_workspace_owner?(resolved_workspace, owner_user_id) do
      SalixEnv.StillfailDevices.owner_emails_by_device(group_id)
    else
      %{}
    end
  rescue
    _ -> %{}
  end

  def device_owner_emails(_group_id, _owner_user_id, _workspace), do: %{}

  @doc """
  Lists up to `limit` active station rows (Comma Tasks and personal `still.fail`
  chats) involving `owner_user_id` in `group_id`, distinguishing empty results
  (`{:ok, []}`) from lookup or query failures (`{:error, reason}`).
  """
  def owner_station_rows_result(
        group_id,
        owner_user_id,
        limit \\ 50,
        workspace \\ nil,
        opts \\ []
      )

  def owner_station_rows_result(group_id, owner_user_id, limit, workspace, opts)
      when is_binary(group_id) and is_binary(owner_user_id) and is_integer(limit) and limit > 0 do
    case owner_email(owner_user_id) do
      nil ->
        {:error, :owner_email_unavailable}

      email ->
        device_emails = device_owner_emails(group_id, owner_user_id, workspace)

        {:ok,
         SalixStore.StationTaskIndex.list_for_owner(group_id, email, limit, device_emails, opts)}
    end
  rescue
    e ->
      Logger.warning(
        "proactive_owner_station_rows_failed group_id=#{group_id} owner_user_id=#{owner_user_id} error=#{inspect(e.__struct__)}"
      )

      {:error, {:exception, e.__struct__}}
  end

  def owner_station_rows_result(_group_id, _owner_user_id, _limit, _workspace, _opts),
    do: {:error, :invalid_args}

  @doc "Normalizes a valid email address to trimmed lowercase, else nil."
  def normalize_email(value) when is_binary(value) do
    trimmed = value |> String.trim() |> String.downcase()

    if byte_size(trimmed) <= 200 and Regex.match?(~r/^[^\s@]+@[^\s@]+$/, trimmed),
      do: trimmed,
      else: nil
  end

  def normalize_email(_other), do: nil
end
