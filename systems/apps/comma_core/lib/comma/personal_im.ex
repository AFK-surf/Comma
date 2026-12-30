defmodule Comma.PersonalIM do
  @moduledoc """
  Shared organization policy lookup, attribution suffix formatting, and
  sole-owner authorization helpers for personal IM sending.
  """

  alias Comma.Data.Workspace
  alias Comma.Ports.CftBridge
  alias Comma.{Repo, Workspaces}

  @doc "Attribution suffix text for the given locale."
  @spec attribution_text(String.t() | nil) :: String.t()
  def attribution_text(locale),
    do: if(Comma.Locale.zh?(locale), do: "经 Comma 发送", else: "Sent via Comma")

  @doc """
  Fetches the live organization member IM policy for a Team Workspace, failing
  closed (`{:error, :org_policy_unavailable}`) if the BFT bridge returns an
  error. Personal Workspaces always return the default policy.
  """
  @spec fetch_org_policy(String.t() | nil, String.t() | nil) ::
          {:ok,
           %{
             require_directory_email_match: boolean(),
             personal_im_attribution_suffix: boolean(),
             disabled_personal_im_capabilities: [String.t()],
             standing_memory_enabled: boolean()
           }}
          | {:error, :org_policy_unavailable}
  def fetch_org_policy("team", org_id) when is_binary(org_id) and org_id != "" do
    case CftBridge.member_im_policy(org_id) do
      {:ok, %{} = policy} ->
        {:ok,
         %{
           require_directory_email_match: policy[:require_directory_email_match] == true,
           personal_im_attribution_suffix: policy[:personal_im_attribution_suffix] == true,
           disabled_personal_im_capabilities:
             policy |> Map.get(:disabled_personal_im_capabilities, []) |> List.wrap(),
           standing_memory_enabled: Map.get(policy, :standing_memory_enabled, true) != false
         }}

      {:error, _reason} ->
        {:error, :org_policy_unavailable}
    end
  end

  def fetch_org_policy("team", _missing_org_id), do: {:error, :org_policy_unavailable}

  def fetch_org_policy(_kind, _org_id) do
    {:ok,
     %{
       require_directory_email_match: false,
       personal_im_attribution_suffix: false,
       disabled_personal_im_capabilities: [],
       standing_memory_enabled: true
     }}
  end

  @doc "Authorizes that `user` (with `session`) is the sole active owner of `group_id`."
  @spec authorize_sole_owner(map(), map(), String.t()) ::
          {:ok, Workspace.t()} | {:error, :forbidden | :not_found | term()}
  def authorize_sole_owner(user, session, group_id)
      when is_map(user) and is_map(session) and is_binary(group_id) and group_id != "" do
    user_id = user["id"]

    with %Workspace{} = workspace <- Repo.get_by(Workspace, salix_group_id: group_id),
         {:ok, _authorized} <- Workspaces.authorize(user, session, workspace.id) do
      case Workspaces.sole_owner_user_id(group_id) do
        {:ok, ^user_id} -> {:ok, workspace}
        _ -> {:error, :forbidden}
      end
    else
      nil -> {:error, :not_found}
      {:error, _reason} = error -> error
    end
  end

  def authorize_sole_owner(_user, _session, _group_id), do: {:error, :forbidden}
end
