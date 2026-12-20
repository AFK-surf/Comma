defmodule SalixStore.OAuth.LarkSuite.OrgPolicy do
  @moduledoc """
  Runtime lookup for an organization's `BridgeForTeams.MemberImPolicy` from a
  Salix Group id (`group_id`), with zero compile-time dependency on
  `comma_core` or `bridge_for_teams_*`.

  Returns:
    * `{:ok, :not_team}` when `group_id` is not a Team Workspace (personal
      Workspace, standalone Group, or when `Comma.Workspaces` is not loaded);
    * `{:ok, {:team, policy}}` when the Team Workspace's live organization
      policy was fetched;
    * `{:error, :org_policy_unavailable}` when `group_id` is a Team Workspace
      (or workspace lookup failed) and the organization policy could not be
      verified — callers MUST fail closed.
  """

  @type policy :: %{
          require_directory_email_match: boolean(),
          personal_im_attribution_suffix: boolean(),
          disabled_personal_im_capabilities: [String.t()]
        }

  @spec for_group(String.t() | nil) ::
          {:ok, :not_team | {:team, policy()}} | {:error, :org_policy_unavailable}
  def for_group(group_id) when is_binary(group_id) and group_id != "" do
    workspaces = SystemsRuntime.get_env(:salix_agent, :workspaces_mod, :"Elixir.Comma.Workspaces")

    if Code.ensure_loaded?(workspaces) and function_exported?(workspaces, :get_by_group, 1) do
      case apply(workspaces, :get_by_group, [group_id]) do
        {:ok, %{"kind" => "team", "org_id" => org_id}}
        when is_binary(org_id) and org_id != "" ->
          fetch_cft_policy(org_id)

        {:ok, %{"kind" => "team"}} ->
          {:error, :org_policy_unavailable}

        {:ok, _other} ->
          {:ok, :not_team}

        {:error, :not_found} ->
          {:ok, :not_team}

        {:error, _reason} ->
          {:error, :org_policy_unavailable}

        _other ->
          {:error, :org_policy_unavailable}
      end
    else
      {:ok, :not_team}
    end
  rescue
    _ ->
      {:error, :org_policy_unavailable}
  catch
    _, _ -> {:error, :org_policy_unavailable}
  end

  def for_group(_group_id), do: {:ok, :not_team}

  @doc """
  Returns `{:ok, owner_user_id}` only when `group_id` is an active sole-owner
  personal Workspace (`kind in ["standard", "guest"]`). Fails closed (`:none`)
  for Team Workspaces, multi-member Workspaces, inactive Workspaces,
  standalone Groups, missing modules, or lookup errors.
  """
  @spec personal_sole_owner_user_id(String.t() | nil) :: {:ok, String.t()} | :none
  def personal_sole_owner_user_id(group_id) when is_binary(group_id) and group_id != "" do
    workspaces = SystemsRuntime.get_env(:salix_agent, :workspaces_mod, :"Elixir.Comma.Workspaces")

    if Code.ensure_loaded?(workspaces) and
         function_exported?(workspaces, :get_by_group, 1) and
         function_exported?(workspaces, :sole_owner_user_id, 1) and
         not privacy_group?(group_id) do
      with {:ok, %{"kind" => kind, "status" => "active"}} when kind in ["standard", "guest"] <-
             apply(workspaces, :get_by_group, [group_id]),
           {:ok, owner_uid} when is_binary(owner_uid) and owner_uid != "" <-
             apply(workspaces, :sole_owner_user_id, [group_id]) do
        {:ok, owner_uid}
      else
        _ -> :none
      end
    else
      :none
    end
  rescue
    _ -> :none
  catch
    _, _ -> :none
  end

  def personal_sole_owner_user_id(_group_id), do: :none

  defp privacy_group?(group_id) do
    case SalixStore.CasRecord.get(SalixStore.Keys.ctl_group(group_id), :invalid_group) do
      {:ok, %{"project_kind" => "privacy"}} -> true
      _ -> false
    end
  rescue
    _ -> false
  catch
    _, _ -> false
  end

  @doc """
  Returns `true` only when `group_id` is an active sole-owner personal
  Workspace (`kind in ["standard", "guest"]`). Fails closed (`false`) for Team
  Workspaces, multi-member Workspaces, inactive Workspaces, standalone Groups,
  missing modules, or lookup errors.
  """
  @spec personal_sole_owner_group?(String.t() | nil) :: boolean()
  def personal_sole_owner_group?(group_id),
    do: match?({:ok, _}, personal_sole_owner_user_id(group_id))

  @spec capability_disabled?(policy(), String.t()) :: boolean()
  def capability_disabled?(%{disabled_personal_im_capabilities: disabled}, capability)
      when is_list(disabled) and is_binary(capability) do
    capability in disabled
  end

  def capability_disabled?(_policy, _capability), do: false

  @doc """
  Single-authority check for `<provider>-member` OAuth connections against the
  organization's `require_directory_email_match` policy. Fails closed when the
  team policy cannot be fetched.
  """
  @spec check_member_connection(String.t() | nil, map() | nil) ::
          {:ok, :not_team | {:team, policy()}}
          | {:error, :directory_email_verification_required | :org_policy_unavailable}
  def check_member_connection(group_id, conn_record) do
    verified? =
      is_map(conn_record) and conn_record["verification_method"] == "device_directory_email"

    case for_group(group_id) do
      {:ok, :not_team} ->
        {:ok, :not_team}

      {:error, :org_policy_unavailable} ->
        if verified?,
          do: {:error, :org_policy_unavailable},
          else: {:error, :directory_email_verification_required}

      {:ok, {:team, policy}} ->
        if policy.require_directory_email_match == true and not verified? do
          {:error, :directory_email_verification_required}
        else
          {:ok, {:team, policy}}
        end
    end
  end

  @doc """
  Checks an HTTP method and path against a fetched team policy's
  `disabled_personal_im_capabilities`. Fails closed on unclassified paths when
  any capability is disabled.
  """
  @spec check_member_path(policy(), String.t(), String.t()) ::
          :ok | {:error, {:capability_disabled, String.t()} | :unclassified_path_blocked}
  def check_member_path(%{disabled_personal_im_capabilities: []}, _method, _path), do: :ok

  def check_member_path(%{disabled_personal_im_capabilities: [_ | _]} = policy, method, path) do
    capability =
      case SalixStore.OAuth.EgressPolicy.decode_and_normalize_path(path || "") do
        {:ok, normalized} -> SalixStore.OAuth.EgressPolicy.path_capability(method, normalized)
        :invalid -> nil
      end

    cond do
      capability == :core ->
        :ok

      is_binary(capability) and capability_disabled?(policy, capability) ->
        {:error, {:capability_disabled, capability}}

      is_nil(capability) ->
        {:error, :unclassified_path_blocked}

      true ->
        :ok
    end
  end

  def check_member_path(_policy, _method, _path), do: {:error, :org_policy_unavailable}

  @doc """
  Checks only the path capability policy for `group_id` when the caller
  verifies the connection separately (e.g., `web.http_request` prior to
  `OAuthCredentials.resolve_for_call/3`). Fails closed on policy lookup error.
  """
  @spec check_member_path_for_group(String.t() | nil, String.t(), String.t()) ::
          :ok
          | {:error,
             :org_policy_unavailable
             | {:capability_disabled, String.t()}
             | :unclassified_path_blocked}
  def check_member_path_for_group(group_id, method, path) do
    case for_group(group_id) do
      {:ok, :not_team} -> :ok
      {:ok, {:team, policy}} -> check_member_path(policy, method, path)
      {:error, _reason} = error -> error
    end
  end

  @doc """
  Single-RPC check combining `require_directory_email_match` and
  `disabled_personal_im_capabilities` for an outbound `<provider>-member` HTTP
  request.
  """
  @spec check_member_request(String.t() | nil, map(), String.t(), String.t()) ::
          :ok
          | {:error,
             :directory_email_verification_required
             | :org_policy_unavailable
             | {:capability_disabled, String.t()}
             | :unclassified_path_blocked}
  def check_member_request(group_id, conn_record, method, path) do
    case check_member_connection(group_id, conn_record) do
      {:ok, :not_team} -> :ok
      {:ok, {:team, policy}} -> check_member_path(policy, method, path)
      {:error, _reason} = error -> error
    end
  end

  defp fetch_cft_policy(org_id) do
    cft_bridge = :"Elixir.Comma.Ports.CftBridge"

    if Code.ensure_loaded?(cft_bridge) and function_exported?(cft_bridge, :member_im_policy, 1) do
      case apply(cft_bridge, :member_im_policy, [org_id]) do
        {:ok, %{} = policy} ->
          disabled =
            policy
            |> Map.get(:disabled_personal_im_capabilities, [])
            |> List.wrap()
            |> Enum.filter(&is_binary/1)
            |> Enum.uniq()
            |> Enum.sort()

          {:ok,
           {:team,
            %{
              require_directory_email_match: policy[:require_directory_email_match] == true,
              personal_im_attribution_suffix: policy[:personal_im_attribution_suffix] == true,
              disabled_personal_im_capabilities: disabled
            }}}

        _error ->
          {:error, :org_policy_unavailable}
      end
    else
      {:ok, :not_team}
    end
  end
end
