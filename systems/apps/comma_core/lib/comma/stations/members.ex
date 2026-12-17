defmodule Comma.Stations.Members do
  @moduledoc """
  `SalixStore.StationMembers` for Comma: a Comma Workspace is a Salix Group,
  and the user's role in it is their active Membership role in the active
  Workspace. Owners and admins manage the Group's stations, as in
  `Comma.Stations`; a viewer is read-only. Only an active Workspace has stations: those of a
  suspended or deleted one are refused as removed ones are.
  """

  @behaviour SalixStore.StationMembers

  import Ecto.Query

  alias Comma.Data.{Workspace, WorkspaceMembership}
  alias Comma.Repo

  @managers ~w(owner admin)
  @read_only ~w(viewer)

  @impl true
  def requester(tenant, group, connect, subject) do
    resolve_requester(tenant, group, connect, subject)
  rescue
    # Umbrella suites for other products (such as BridgeForTeams.DataCase) leave
    # Comma.Repo in manual sandbox mode without ownership while Comma.Stations.Members
    # stays registered in SalixStore.StationMembers.
    DBConnection.OwnershipError -> :none
  end

  defp resolve_requester(
         _tenant,
         group,
         %{"provider" => "telegram", "managed_by" => "comma_product", "connect_id" => connect},
         subject
       ) do
    case Comma.TelegramLinks.resolve_sender(subject) do
      {:ok,
       %{link: %{connect_id: ^connect}, user: user, workspace: %{"default_group_id" => ^group}}} ->
        {:ok, user["id"]}

      _ ->
        :none
    end
  end

  defp resolve_requester(
         _tenant,
         group,
         %{"provider" => "imessage", "managed_by" => "comma_product", "connect_id" => connect},
         subject
       ) do
    case Comma.IMessageLinks.resolve_sender(subject) do
      {:ok,
       %{link: %{connect_id: ^connect}, user: user, workspace: %{"default_group_id" => ^group}}} ->
        {:ok, user["id"]}

      _ ->
        :none
    end
  end

  defp resolve_requester(
         _tenant,
         group,
         %{"provider" => "line", "managed_by" => "comma_product", "connect_id" => connect},
         subject
       ) do
    case Comma.LineLinks.resolve_sender(subject) do
      {:ok,
       %{link: %{connect_id: ^connect}, user: user, workspace: %{"default_group_id" => ^group}}} ->
        {:ok, user["id"]}

      _ ->
        :none
    end
  end

  defp resolve_requester(
         _tenant,
         group,
         %{
           "provider" => "wechat",
           "managed_by" => "comma_product",
           "connect_id" => connect,
           "wechat_id" => subject,
           "owner_user_id" => owner
         },
         subject
       ) do
    with {:ok, workspace} <- Comma.Workspaces.authorize_group(%{"id" => owner}, %{}, group),
         {:ok, %{current: ^connect}} <- Comma.WeChatLinks.references(workspace["id"]) do
      {:ok, owner}
    else
      _ -> :none
    end
  end

  defp resolve_requester(_tenant, _group, %{"managed_by" => "comma_product"}, _subject), do: :none

  defp resolve_requester(_tenant, _group, %{"connect_id" => connect}, subject)
       when is_binary(connect) and connect != "" and is_binary(subject) and subject != "" do
    Comma.ProviderUserLinks.resolve(connect, subject)
  end

  defp resolve_requester(_, _, _, _), do: :none

  @doc """
  Acquires the per-group transaction-scoped PostgreSQL advisory lock on
  `Comma.Repo` that serializes station credential issuance against workspace /
  membership suspension across `Comma.Repo` and `SalixStore.Repo`.

  Lock order invariant: ALWAYS acquire this outer `Comma.Repo` lock BEFORE
  entering `SalixStore.Repo` / `SalixStore.Stations.Revocations.lock_group_lifecycle!/2`,
  and hold the outer `Comma.Repo` transaction until commit.
  """
  def lock_group_cred_lifecycle!(group_id) when is_binary(group_id) do
    Ecto.Adapters.SQL.query!(
      Repo,
      "SELECT pg_advisory_xact_lock(hashtext('comma_station_cred_lifecycle'), hashtext($1))",
      [group_id]
    )

    :ok
  end

  @impl true
  def with_credential_lock(group_id, fun)
      when is_binary(group_id) and is_function(fun, 0) do
    case Repo.transaction(fn ->
           lock_group_cred_lifecycle!(group_id)
           fun.()
         end) do
      {:ok, result} -> result
      {:error, reason} -> {:error, reason}
    end
  rescue
    DBConnection.OwnershipError -> fun.()
  end

  @impl true
  def role(tenant_id, group_id, user_id) do
    Repo.one(
      from(w in Workspace,
        join: m in WorkspaceMembership,
        on: m.workspace_id == w.id,
        join: u in Comma.Accounts.User,
        on: u.id == m.user_id,
        where:
          w.salix_tenant_id == ^tenant_id and w.salix_group_id == ^group_id and
            w.status == "active" and m.user_id == ^user_id and m.status == "active" and
            u.status == "active" and is_nil(u.deletion_scheduled_at),
        select: m.role
      )
    )
    |> case do
      role when is_binary(role) -> {:ok, role}
      nil -> :none
    end
  end

  @impl true
  def personal_sandbox_owner?(tenant, group, user) do
    case role(tenant, group, user) do
      {:ok, role} -> not read_only_role?(role)
      :none -> false
    end
  rescue
    DBConnection.OwnershipError -> false
  end

  @impl true
  def device_accounts_allowed?(tenant_id, group_id, user_id)
      when is_binary(tenant_id) and is_binary(group_id) and is_binary(user_id) do
    Repo.one(
      from(w in Workspace,
        join: m in WorkspaceMembership,
        on: m.workspace_id == w.id,
        join: u in Comma.Accounts.User,
        on: u.id == m.user_id,
        where:
          w.salix_tenant_id == ^tenant_id and w.salix_group_id == ^group_id and
            w.status == "active" and m.user_id == ^user_id and m.status == "active" and
            u.status == "active" and is_nil(u.deletion_scheduled_at),
        select: {w.kind, m.role}
      )
    )
    |> case do
      {kind, role} when is_binary(kind) and is_binary(role) ->
        Comma.Workspaces.Capabilities.allowed?(kind, :personal_llm_accounts) and
          not read_only_role?(role)

      _ ->
        false
    end
  rescue
    # A read that fails raises: `SalixStore.StationMembers.device_accounts/3`
    # takes it as no answer, so a station keeps the accounts it was lent.
    DBConnection.OwnershipError -> false
  end

  def device_accounts_allowed?(_tenant_id, _group_id, _user_id), do: false

  @impl true
  def workspace_accounts_allowed?(tenant_id, group_id)
      when is_binary(tenant_id) and is_binary(group_id) do
    if is_nil(SystemsRuntime.Proc.whereis(Repo)) and not Comma.TeamWorkspaces.repo_expected?() do
      :none
    else
      Repo.one(
        from(w in Workspace,
          where: w.salix_tenant_id == ^tenant_id and w.salix_group_id == ^group_id,
          select: {w.kind, w.status},
          limit: 1
        )
      )
      |> case do
        nil ->
          :none

        {kind, "active"} when is_binary(kind) ->
          Comma.Workspaces.Capabilities.allowed?(kind, :personal_llm_accounts)

        {_kind, _inactive} ->
          false
      end
    end
  rescue
    # A read that fails raises: `SalixStore.StationMembers.vmm_host_accounts/2`
    # takes it as no answer, so a station keeps the accounts it was lent.
    DBConnection.OwnershipError -> :none
  end

  def workspace_accounts_allowed?(_tenant_id, _group_id), do: :none

  # A Team Workspace's quotas are its organization's, also for one made
  # before Team Workspaces lived in the organization's tenant (its own
  # tenant then, `org_salix_tenant_id` still names the organization's). A
  # personal (`standard`) Workspace uses its own tenant (default limit 0 until
  # an admin grants seats). A guest Workspace keeps no sandbox running; an
  # inactive Workspace answers nothing.
  @impl true
  def canonical_quota_tenant(tenant_id, group_id) do
    Repo.one(
      from(w in Workspace,
        where: w.salix_tenant_id == ^tenant_id and w.salix_group_id == ^group_id,
        select: {w.kind, w.status, w.org_salix_tenant_id}
      )
    )
    |> case do
      nil -> :none
      {_kind, status, _org} when status != "active" -> {:denied, :keepalive_workspace_inactive}
      {"team", _status, org} when is_binary(org) and org != "" -> {:ok, org}
      {"team", _status, _org} -> {:ok, tenant_id}
      {"standard", _status, _org} -> {:ok, tenant_id}
      {_kind, _status, _org} -> {:denied, :keepalive_enterprise_only}
    end
  rescue
    DBConnection.OwnershipError -> :none
  end

  @impl true
  def member(tenant_id, group_id, user_id) do
    with {:ok, _role} <- role(tenant_id, group_id, user_id),
         {:ok, user} <- Comma.Accounts.get_user(user_id) do
      {:ok, %{"name" => user["name"], "email" => user["email"]}}
    else
      _ -> :none
    end
  end

  @impl true
  def manager_role?(role), do: role in @managers

  @impl true
  def read_only_role?(role), do: role in @read_only

  @impl true
  def workspace_active?(tenant_id, group_id) do
    Repo.one(
      from(w in Workspace,
        where: w.salix_tenant_id == ^tenant_id and w.salix_group_id == ^group_id,
        select: w.status
      )
    )
    |> case do
      nil -> :none
      status -> status == "active"
    end
  end

  @impl true
  def workspace_name(tenant_id, group_id) do
    Repo.one(
      from(w in Workspace,
        where: w.salix_tenant_id == ^tenant_id and w.salix_group_id == ^group_id,
        select: w.name
      )
    )
    |> case do
      name when is_binary(name) -> {:ok, name}
      nil -> :none
    end
  end
end
