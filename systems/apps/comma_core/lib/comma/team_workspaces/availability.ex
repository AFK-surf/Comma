defmodule Comma.TeamWorkspaces.Availability do
  @moduledoc """
  The Team Workspace feature flag: who can see, open and create
  `kind: "team"` Comma Workspaces.

  A User has Team Workspaces when one of these is true:

  - `comma.team_workspaces_enabled` is on for the deployment
    (`:comma_core, :team_workspaces_enabled`). It is off in production unless
    the JSON turns it on, and on in development and tests.
  - The Team Workspace's Comma for Teams Organization is in
    `comma.team_workspaces_org_ids` (`:comma_core, :team_workspaces_org_ids`).
    This opens that Organization's Team Workspaces and invitations to its
    members. It does not let them create a new Organization.
  - The User is a Comma admin (`Comma.Admin.admin_user?/1`): the operator's
    admin email domain, or an `allow` admin access override.

  For any other User, `Comma.Workspaces` does not list or authorize their Team
  Workspaces, and they cannot create one or see or accept an invitation to
  one. The flag only hides: it suspends, deletes or changes no Workspace,
  binding or Organization, and Comma for Teams keeps working. When the flag
  turns on again, the same Team Workspaces show again.
  """

  alias Comma.{Accounts, Admin}

  @doc "Whether the deployment turned Team Workspaces on for every User."
  @spec globally_enabled?() :: boolean()
  def globally_enabled?,
    do: SystemsRuntime.get_env(:comma_core, :team_workspaces_enabled, false) == true

  @doc """
  Whether `user` (a public User map, or its id) has the Team Workspaces of the
  Organization `org_id`. Without an Organization, whether the User can create
  a new Team Workspace.
  """
  @spec enabled_for?(map() | String.t() | nil, String.t() | nil) :: boolean()
  def enabled_for?(user, org_id \\ nil) do
    globally_enabled?() or org_enabled?(org_id) or admin?(user)
  end

  @doc """
  The Workspaces of `rows` that `user_id` may see: every Workspace that is not
  a Team Workspace, and the Team Workspaces that `enabled_for?/2` allows. The
  User is read only when a Team Workspace needs the admin check.
  """
  @spec visible(list(), String.t()) :: list()
  def visible(rows, user_id) when is_list(rows) do
    hidden =
      if globally_enabled?(),
        do: [],
        else: Enum.filter(rows, &(check_org(&1) == :hidden))

    if hidden == [] or admin?(user_id), do: rows, else: Enum.reject(rows, &(&1 in hidden))
  end

  @doc """
  How the flag treats the members of Organization `org_id`, for Comma Admin
  to read: `%{enabled: true, source: "global"}` when the deployment turned
  Team Workspaces on, `%{enabled: true, source: "org_allowlisted"}` when
  `comma.team_workspaces_org_ids` names the Organization, else
  `%{enabled: false, source: "hidden"}`. Comma admins always see Team
  Workspaces; this describes the other members. The configuration JSON owns
  the flag (`config_managed: true`); no API changes it.
  """
  @spec org_visibility(String.t() | nil) :: %{
          enabled: boolean(),
          source: String.t(),
          config_managed: true
        }
  def org_visibility(org_id) do
    {enabled, source} =
      cond do
        globally_enabled?() -> {true, "global"}
        org_enabled?(org_id) -> {true, "org_allowlisted"}
        true -> {false, "hidden"}
      end

    %{enabled: enabled, source: source, config_managed: true}
  end

  @doc """
  `:ok` when `user` has `workspace` (a `Comma.Data.Workspace` or a Workspace
  map), else `{:error, :not_found}`, so a hidden Team Workspace looks absent.
  """
  @spec check(map() | String.t() | nil, map()) :: :ok | {:error, :not_found}
  def check(user, workspace) do
    case team_org(workspace) do
      :not_team -> :ok
      {:team, org_id} -> if enabled_for?(user, org_id), do: :ok, else: {:error, :not_found}
    end
  end

  @doc "Whether `invitation` (an item of `Comma.TeamWorkspaces.list_pending_invitations/1`) shows to `user`."
  @spec invitation_visible?(map() | String.t(), map()) :: boolean()
  def invitation_visible?(user, invitation) when is_map(invitation),
    do: enabled_for?(user, invitation["org_id"])

  # `:hidden`: a Team Workspace that only the admin check can still show.
  defp check_org(row) do
    case team_org(row) do
      {:team, org_id} -> if org_enabled?(org_id), do: :shown, else: :hidden
      :not_team -> :shown
    end
  end

  defp team_org(%{kind: "team"} = workspace), do: {:team, Map.get(workspace, :org_id)}
  defp team_org(%{"kind" => "team"} = workspace), do: {:team, workspace["org_id"]}
  defp team_org(_workspace), do: :not_team

  defp org_enabled?(org_id) when is_binary(org_id) and org_id != "" do
    org_id in List.wrap(SystemsRuntime.get_env(:comma_core, :team_workspaces_org_ids, []))
  end

  defp org_enabled?(_org_id), do: false

  defp admin?(%{"id" => _} = user), do: Admin.admin_user?(user)

  defp admin?(user_id) when is_binary(user_id) and user_id != "" do
    case Accounts.get_user(user_id) do
      {:ok, user} -> Admin.admin_user?(user)
      _ -> false
    end
  end

  defp admin?(_user), do: false
end
