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

        {:ok, _other} ->
          {:ok, :not_team}

        {:error, :not_found} ->
          {:ok, :not_team}

        {:error, _reason} ->
          {:error, :org_policy_unavailable}

        _other ->
          {:ok, :not_team}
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

  @spec capability_disabled?(policy(), String.t()) :: boolean()
  def capability_disabled?(%{disabled_personal_im_capabilities: disabled}, capability)
      when is_list(disabled) and is_binary(capability) do
    capability in disabled
  end

  def capability_disabled?(_policy, _capability), do: false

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
