defmodule Comma.Workspaces do
  @moduledoc "Comma-owned account context and authorization for admitted Salix Groups."

  import Ecto.Query

  alias Comma.Accounts.User
  alias Comma.Data.{Workspace, WorkspaceMembership}
  alias Comma.Operations
  alias Comma.Repo
  alias Comma.TeamWorkspaces.Availability, as: TeamAvailability
  alias Comma.WorkspaceGroupBinding
  alias Comma.Workspaces.{Capabilities, DefaultName}
  alias Ecto.Multi
  alias SalixStore.Ids

  @workspace_list_limit 100
  @membership_limit 100

  def create_for_user(user_id, attrs \\ %{}) do
    id = attrs["workspace_id"] || attrs[:workspace_id] || new_id("wsp")
    vm = Map.get(attrs, "vm", Map.get(attrs, :vm))

    with :ok <- reject_salix_identity(attrs),
         {:ok, vm} <- normalize_vm(vm, allow_recreate?: false) do
      tenant_id = Ids.new_tenant_id()
      group_id = Ids.new_group_id(tenant_id)
      router_agent_id = Ids.new_agent_id(group_id)

      workspace =
        %{
          "id" => id,
          "name" => attrs["name"] || attrs[:name] || default_name(user_id),
          "owner_user_id" => user_id,
          "billing_account_id" =>
            attr(attrs, :billing_account_id) || billing_account_prefix() <> id,
          "salix_tenant_id" => tenant_id,
          "members" => [%{"user_id" => user_id, "role" => "owner"}],
          "default_group_id" => group_id,
          "router_agent_id" => router_agent_id,
          # The Router creates Workers when work needs one.
          "default_worker_agent_id" => nil,
          "created_at" => unix_time(SystemsClock.utc_now()),
          "updated_at" => unix_time(SystemsClock.utc_now())
        }
        |> put_optional("vm", vm)

      with {:ok, stored, _operation_id} <- insert_workspace_with_owner(workspace) do
        get(stored.id)
      end
    end
  end

  defp default_name(user_id) do
    from(user in User, where: user.id == ^user_id, select: user.email)
    |> Repo.one()
    |> DefaultName.for_email()
  end

  @doc """
  Create a guest Workspace: one Router agent without a Cloud VM in the shared,
  router-only guest Salix Tenant. It has no Worker agent.
  """
  def create_guest_for_user(user_id, tenant_id) when is_binary(tenant_id) do
    id = new_id("wsp")
    group_id = Ids.new_group_id(tenant_id)

    workspace = %{
      "id" => id,
      "kind" => "guest",
      "name" => "Guest workspace",
      "owner_user_id" => user_id,
      "billing_account_id" => billing_account_prefix() <> id,
      "salix_tenant_id" => tenant_id,
      "members" => [%{"user_id" => user_id, "role" => "owner"}],
      "default_group_id" => group_id,
      "router_agent_id" => Ids.new_agent_id(group_id),
      "default_worker_agent_id" => nil,
      "created_at" => unix_time(SystemsClock.utc_now()),
      "updated_at" => unix_time(SystemsClock.utc_now())
    }

    with {:ok, stored, _operation_id} <- insert_workspace_with_owner(workspace) do
      get(stored.id)
    end
  end

  def list_for_user(user_id, session \\ %{}) do
    with {:ok, scoped_workspace_id} <- scoped_workspace_id(session) do
      query =
        from(workspace in Workspace,
          join: membership in WorkspaceMembership,
          on: membership.workspace_id == workspace.id,
          where:
            workspace.owner_user_id == ^user_id and membership.user_id == ^user_id and
              membership.role == "owner" and membership.status == "active" and
              (workspace.status == "active" or
                 (workspace.kind == "team" and workspace.status == "provisioning")),
          order_by: [
            asc: fragment("CASE WHEN ? = 'standard' THEN 0 ELSE 1 END", workspace.kind),
            asc_nulls_last: workspace.org_name,
            asc: workspace.inserted_at,
            asc: workspace.id
          ],
          limit: ^(@workspace_list_limit + 1)
        )
        |> maybe_scope_workspace(scoped_workspace_id)

      rows =
        Repo.all(query)
        |> Enum.take(@workspace_list_limit)
        |> TeamAvailability.visible(user_id)

      {:ok, workspace_maps(rows)}
    end
  end

  def create_for_session(_user_id, %{"restricted" => true}, _attrs), do: {:error, :forbidden}

  def create_for_session(_user_id, _session, _attrs),
    do: {:error, :workspace_creation_managed}

  defp billing_account_prefix do
    SystemsRuntime.get_env(:comma_core, :billing_account_prefix, "comma-ba-")
  end

  def get(id) when is_binary(id) do
    case Repo.get(Workspace, id) do
      nil -> {:error, :not_found}
      workspace -> {:ok, workspace_map(workspace, memberships_for([id])[id] || [])}
    end
  end

  def get(_id), do: {:error, :not_found}

  @doc "Whether a Team Workspace uses the Organization's Salix Tenant."
  def shared_org_tenant?(kind, tenant_id, org_tenant_id) do
    kind == "team" and is_binary(org_tenant_id) and tenant_id == org_tenant_id
  end

  @doc "The Workspace that owns an exact Salix Group. Grants no authority."
  def get_by_group(group_id) when is_binary(group_id) do
    with true <- Ids.valid_group_id?(group_id),
         %Workspace{id: id} = workspace <- Repo.get_by(Workspace, salix_group_id: group_id) do
      {:ok, workspace_map(workspace, memberships_for([id])[id] || [])}
    else
      _ -> {:error, :not_found}
    end
  end

  def get_by_group(_group_id), do: {:error, :not_found}

  @doc """
  True only when `user_id` is the sole owner and member of a personal `standard`
  Workspace. Shared, team, or multi-member Workspaces fail closed (`false`).
  """
  @spec personal_owner?(map() | nil, String.t() | nil) :: boolean()
  def personal_owner?(%{"owner_user_id" => owner} = workspace, user_id)
      when is_binary(user_id) and owner == user_id do
    if Map.get(workspace, "kind", "standard") == "standard" do
      members = workspace["members"] || []
      Enum.map(members, & &1["user_id"]) in [[], [user_id]]
    else
      false
    end
  end

  def personal_owner?(_workspace, _user_id), do: false

  @doc """
  Whether an exact Salix Group is a Team Workspace's (`kind == "team"`). A Team
  Workspace has no legacy Cloud VM (its cloud machine work runs in L4ES
  sandboxes) while allowing a member to connect their own computers
  (`:local_computers`). One read of the unique `salix_group_id` index. Grants no
  authority.
  """
  def team_group?(group_id) when is_binary(group_id) and group_id != "" do
    Repo.exists?(
      from(workspace in Workspace,
        where: workspace.salix_group_id == ^group_id and workspace.kind == "team"
      )
    )
  end

  def team_group?(_group_id), do: false

  @doc """
  Returns `{:ok, %{user_id: owner_user_id, workspace_id: workspace_id}}` when
  `group_id` is a Comma Workspace whose owner is its sole active member, or
  `:none` otherwise.
  """
  def sole_owner_identity(group_id) when is_binary(group_id) and group_id != "" do
    case Repo.one(
           from(workspace in Workspace,
             where: workspace.salix_group_id == ^group_id,
             select: {workspace.id, workspace.owner_user_id}
           )
         ) do
      {workspace_id, owner_user_id} when is_binary(owner_user_id) and owner_user_id != "" ->
        other_member? =
          Repo.exists?(
            from(m in Comma.Data.WorkspaceMembership,
              where:
                m.workspace_id == ^workspace_id and m.status == "active" and
                  m.user_id != ^owner_user_id
            )
          )

        if other_member?,
          do: :none,
          else: {:ok, %{user_id: owner_user_id, workspace_id: workspace_id}}

      _ ->
        :none
    end
  end

  def sole_owner_identity(_group_id), do: :none

  @doc """
  Returns `{:ok, owner_user_id}` when `group_id` is a Comma Workspace whose
  owner is its sole active member, or `:none` otherwise.
  """
  def sole_owner_user_id(group_id) do
    case sole_owner_identity(group_id) do
      {:ok, %{user_id: owner_user_id}} -> {:ok, owner_user_id}
      :none -> :none
    end
  end

  @doc """
  Requeues at most 100 failed Workspace provisions after rollout. Each retry
  uses a new convergence generation and preserves the prior operation and all
  provider identities. Core provisioning must succeed before readiness.
  """
  def retry_failed_provisioning_page(after_id) do
    ids =
      from(workspace in Workspace,
        where: workspace.status == "provisioning_failed",
        order_by: [asc: workspace.id],
        limit: 100,
        select: workspace.id
      )
      |> then(fn query ->
        if after_id, do: where(query, [workspace], workspace.id > ^after_id), else: query
      end)
      |> Repo.all()

    with :ok <-
           Enum.reduce_while(ids, :ok, fn id, :ok ->
             case retry_failed_provisioning(id) do
               :ok -> {:cont, :ok}
               {:error, reason} -> {:halt, {:error, {:workspace, id, reason}}}
             end
           end) do
      {:ok, %{processed: length(ids), next_cursor: if(length(ids) == 100, do: List.last(ids))}}
    end
  end

  defp retry_failed_provisioning(id) do
    Multi.new()
    |> Multi.run(:locked_workspace, fn repo, _changes ->
      {:ok,
       repo.one(from(workspace in Workspace, where: workspace.id == ^id, lock: "FOR UPDATE"))}
    end)
    |> Multi.merge(fn %{locked_workspace: workspace} ->
      if match?(%Workspace{status: "provisioning_failed"}, workspace) and
           match?(%User{status: "active"}, Repo.get(User, workspace.owner_user_id)) and
           active_owner?(workspace, workspace.owner_user_id) do
        generation = workspace.lock_version + 1
        operation_id = convergence_operation_id(id, generation)

        Multi.new()
        |> Multi.update(
          :workspace,
          Ecto.Changeset.change(workspace, status: "provisioning", lock_version: generation)
        )
        |> Operations.create_with_job(
          convergence_operation_attrs(id, generation),
          Comma.Workers.WorkspaceConvergence.new(%{"operation_id" => operation_id})
        )
      else
        Multi.new()
      end
    end)
    |> Repo.transaction()
    |> case do
      {:ok, _changes} -> :ok
      {:error, _step, reason, _changes} -> {:error, reason}
    end
  end

  @doc false
  def group_binding_revision(workspace) when is_map(workspace) do
    WorkspaceGroupBinding.revision(workspace)
  end

  @doc "Return the Comma product Workspace with its canonical admitted Salix Group id."
  def public(workspace) when is_map(workspace) do
    workspace
    |> Map.put("group_id", workspace["default_group_id"])
    |> Map.put("kind", workspace["kind"] || "standard")
    |> Map.put("org_id", workspace["org_id"])
    |> Map.put("org_name", workspace["org_name"])
    |> put_team_org_projection(workspace)
    |> Map.put("cft_connected", workspace["cft_connected"] == true)
    |> Map.drop([
      "salix_tenant_id",
      "default_group_id",
      "router_agent_id",
      "default_worker_agent_id",
      "org_salix_tenant_id",
      "org_model_policy",
      "bft_user_id",
      "binding_id",
      "binding_version"
    ])
    |> Map.update("members", [], fn members ->
      Enum.filter(
        members,
        &(&1["user_id"] == workspace["owner_user_id"] and &1["role"] == "owner")
      )
    end)
    |> Map.update("status", nil, &public_status/1)
  end

  # The CFT org projection of a Team Workspace, nil on other kinds. The icon
  # is never inlined (a data URL of up to 512 KB): `org_icon_url` names
  # `GET /v1/comma/workspaces/:id/org-icon`, versioned by `org_icon_hash`.
  # `org_role` is a UI display projection only and never authorizes a write.
  defp put_team_org_projection(public, %{"kind" => "team"} = workspace) do
    icon_hash = workspace["org_icon_hash"]

    public
    |> Map.put("org_slug", workspace["org_slug"])
    |> Map.put("org_icon_hash", icon_hash)
    |> Map.put("org_icon_url", org_icon_url(workspace["id"], icon_hash))
    |> Map.put("org_status", workspace["org_status"])
    |> Map.put("org_role", workspace["org_role"])
  end

  defp put_team_org_projection(public, _workspace) do
    Map.merge(public, %{
      "org_slug" => nil,
      "org_icon_hash" => nil,
      "org_icon_url" => nil,
      "org_status" => nil,
      "org_role" => nil
    })
  end

  defp org_icon_url(workspace_id, hash) when is_binary(hash) and hash != "",
    do: "/v1/comma/workspaces/#{URI.encode(workspace_id)}/org-icon?v=#{URI.encode_www_form(hash)}"

  defp org_icon_url(_workspace_id, _hash), do: nil

  def update(user, session, workspace_id, attrs) do
    with {:ok, _workspace} <- authorize(user, session, workspace_id),
         {:ok, updates, command_vm} <- normalize_updates(attrs),
         {:ok, stored, _operation_id} <-
           update_workspace(user, session, workspace_id, updates, command_vm) do
      get(stored.id)
    end
  end

  def authorize(user, session, workspace_id) do
    with %Workspace{} = workspace <- Repo.get(Workspace, workspace_id),
         :ok <- session_scope(session, workspace_id, nil),
         true <- active_owner?(workspace, user["id"]),
         :ok <- TeamAvailability.check(user, workspace),
         :ok <- workspace_ready(workspace) do
      {:ok, workspace_map(workspace, memberships_for([workspace_id])[workspace_id] || [])}
    else
      nil -> {:error, :not_found}
      false -> {:error, :forbidden}
      {:error, _} = error -> error
    end
  end

  @doc "Checks Workspace ownership, readiness and session scope before the requested grant."
  def authorize_capability(user, session, workspace_id, capability) do
    with {:ok, workspace} <- authorize(user, session, workspace_id),
         :ok <- Capabilities.check(workspace["kind"], capability) do
      {:ok, workspace}
    end
  end

  @doc "Authorizes a Workspace with `:local_computers` for the still.fail station install adapter."
  def authorize_standard(user, session, workspace_id) do
    authorize_capability(user, session, workspace_id, :local_computers)
  end

  @doc """
  The host Workspace of a Collaborative Task, for a member reaching that one
  Task (`Comma.Collaborations.authorize_member/3`, which is the authority).
  """
  def collaboration_host(workspace_id) do
    with %Workspace{} = workspace <- Repo.get(Workspace, workspace_id),
         :ok <- workspace_ready(workspace) do
      {:ok, workspace_map(workspace, memberships_for([workspace.id])[workspace.id] || [])}
    else
      _ -> {:error, :not_found}
    end
  end

  @doc false
  def scope_collaboration_group(workspace, group_id) when is_binary(group_id) do
    workspace
    |> Map.put("default_group_id", group_id)
    |> Map.put("home_group_id", workspace["default_group_id"])
  end

  @doc "Authorize an exact Group without making the Workspace its resource owner."
  def authorize_group(user, session, group_id) when is_binary(group_id) do
    with true <- Ids.valid_group_id?(group_id),
         {:ok, workspace, collaboration_group?} <- lookup_group_workspace(user, group_id),
         :ok <- group_session_scope(session, group_id, nil),
         true <- active_owner?(workspace, user["id"]),
         :ok <- TeamAvailability.check(user, workspace),
         :ok <- workspace_ready(workspace) do
      base = workspace_map(workspace, memberships_for([workspace.id])[workspace.id] || [])

      result =
        if collaboration_group? do
          scope_collaboration_group(base, group_id)
        else
          base
        end

      {:ok, result}
    else
      false -> {:error, :not_found}
      {:error, _} = error -> error
    end
  end

  def authorize_group(_user, _session, _group_id), do: {:error, :not_found}

  defp lookup_group_workspace(user, group_id) do
    case Repo.get_by(Workspace, salix_group_id: group_id) do
      %Workspace{} = workspace ->
        {:ok, workspace, false}

      nil ->
        with user_id when is_binary(user_id) <- user["id"],
             workspace_id when is_binary(workspace_id) <-
               lookup_hosted_collaboration_workspace_id(user_id, group_id),
             %Workspace{} = workspace <- Repo.get(Workspace, workspace_id) do
          {:ok, workspace, true}
        else
          _ -> {:error, :not_found}
        end
    end
  end

  defp lookup_hosted_collaboration_workspace_id(user_id, group_id) do
    Repo.one(
      from(c in Comma.Data.TaskCollaborator,
        where: c.group_id == ^group_id and c.host_user_id == ^user_id,
        select: c.workspace_id,
        limit: 1
      )
    ) ||
      case Comma.Salix.Client.collaboration_group_workspace_id(group_id) do
        {:ok, workspace_id} when is_binary(workspace_id) and workspace_id != "" -> workspace_id
        _ -> nil
      end
  end

  @doc """
  Re-checks, without a session, that `user_id` still owns the ready Workspace
  of an exact Group (either its home Group or an isolated Collaborative Task
  Group hosted in that Workspace). A Task Share uses this to read as its creator.
  """
  def authorize_group_owner(workspace_id, group_id, user_id)
      when is_binary(workspace_id) and is_binary(group_id) and is_binary(user_id) do
    with true <- Ids.valid_group_id?(group_id),
         {:ok, workspace, collaboration_group?} <-
           lookup_owned_group_workspace(workspace_id, group_id),
         true <- active_owner?(workspace, user_id),
         :ok <- workspace_ready(workspace) do
      base = workspace_map(workspace, memberships_for([workspace.id])[workspace.id] || [])

      result =
        if collaboration_group? do
          scope_collaboration_group(base, group_id)
        else
          base
        end

      {:ok, result}
    else
      _ -> {:error, :not_found}
    end
  end

  def authorize_group_owner(_workspace_id, _group_id, _user_id), do: {:error, :not_found}

  defp lookup_owned_group_workspace(workspace_id, group_id) do
    case Repo.get_by(Workspace, salix_group_id: group_id) do
      %Workspace{id: ^workspace_id} = workspace ->
        {:ok, workspace, false}

      %Workspace{} ->
        {:error, :not_found}

      nil ->
        owned? =
          Repo.exists?(
            from(c in Comma.Data.TaskCollaborator,
              where: c.workspace_id == ^workspace_id and c.group_id == ^group_id
            )
          ) or
            Comma.Salix.Client.collaboration_group_workspace_id(group_id) == {:ok, workspace_id}

        with true <- owned?,
             %Workspace{} = workspace <- Repo.get(Workspace, workspace_id) do
          {:ok, workspace, true}
        else
          _ -> {:error, :not_found}
        end
    end
  end

  @doc false
  def active_owner?(
        %Workspace{id: workspace_id, owner_user_id: user_id},
        user_id
      )
      when is_binary(user_id) do
    Repo.exists?(
      from(membership in WorkspaceMembership,
        where:
          membership.workspace_id == ^workspace_id and membership.user_id == ^user_id and
            membership.role == "owner" and membership.status == "active"
      )
    )
  end

  def active_owner?(_workspace, _user_id), do: false

  defp workspace_ready(%Workspace{status: "active"}), do: :ok

  defp workspace_ready(%Workspace{status: "provisioning"}),
    do: {:error, :workspace_provisioning}

  defp workspace_ready(%Workspace{status: "provisioning_failed"}),
    do: {:error, :workspace_provisioning_failed}

  defp workspace_ready(%Workspace{}), do: {:error, :workspace_unavailable}

  defp public_status("active"), do: "ready"
  defp public_status("provisioning_failed"), do: "failed"
  defp public_status(status), do: status

  def session_scope(%{"restricted" => true} = session, workspace_id, conversation_id) do
    scoped_workspace_id = session["workspace_id"]
    scoped_conversation_id = session["conversation_id"]

    cond do
      not is_binary(scoped_workspace_id) or scoped_workspace_id == "" ->
        {:error, :forbidden}

      scoped_workspace_id != workspace_id ->
        {:error, :forbidden}

      is_nil(scoped_conversation_id) ->
        :ok

      not is_binary(scoped_conversation_id) or scoped_conversation_id == "" ->
        {:error, :forbidden}

      is_nil(conversation_id) or scoped_conversation_id == conversation_id ->
        :ok

      true ->
        {:error, :forbidden}
    end
  end

  def session_scope(_session, _workspace_id, _conversation_id), do: :ok

  @doc false
  def group_session_scope(%{"restricted" => true} = session, group_id, conversation_id) do
    scoped_group_id = session["group_id"]
    scoped_conversation_id = session["conversation_id"]

    if is_nil(scoped_group_id) do
      legacy_group_session_scope(session, group_id, conversation_id)
    else
      exact_group_session_scope(
        scoped_group_id,
        scoped_conversation_id,
        group_id,
        conversation_id
      )
    end
  end

  def group_session_scope(_session, _group_id, _conversation_id), do: :ok

  defp exact_group_session_scope(
         scoped_group_id,
         scoped_conversation_id,
         group_id,
         conversation_id
       ) do
    cond do
      not is_binary(scoped_group_id) or scoped_group_id == "" ->
        {:error, :forbidden}

      scoped_group_id != group_id ->
        {:error, :forbidden}

      is_nil(scoped_conversation_id) ->
        :ok

      not is_binary(scoped_conversation_id) or scoped_conversation_id == "" ->
        {:error, :forbidden}

      is_nil(conversation_id) or scoped_conversation_id == conversation_id ->
        :ok

      true ->
        {:error, :forbidden}
    end
  end

  defp legacy_group_session_scope(session, group_id, conversation_id) do
    workspace_id = session["workspace_id"]
    scoped_conversation_id = session["conversation_id"]

    cond do
      not is_binary(group_id) or group_id == "" ->
        {:error, :forbidden}

      not is_binary(workspace_id) or workspace_id == "" ->
        {:error, :forbidden}

      not is_binary(scoped_conversation_id) or scoped_conversation_id == "" ->
        {:error, :forbidden}

      not workspace_bound_to_group?(workspace_id, group_id) ->
        {:error, :forbidden}

      is_nil(conversation_id) or scoped_conversation_id == conversation_id ->
        :ok

      true ->
        {:error, :forbidden}
    end
  end

  defp workspace_bound_to_group?(workspace_id, group_id) do
    Repo.exists?(
      from(workspace in Workspace,
        where: workspace.id == ^workspace_id and workspace.salix_group_id == ^group_id
      )
    )
  end

  defp insert_workspace_with_owner(workspace) do
    attrs = workspace_attrs(workspace)
    operation_id = convergence_operation_id(workspace["id"], 1)

    multi =
      Multi.new()
      |> Multi.insert(:workspace, Workspace.changeset(%Workspace{}, attrs))
      |> Multi.insert(:owner_membership, fn %{workspace: stored} ->
        WorkspaceMembership.changeset(%WorkspaceMembership{}, %{
          workspace_id: stored.id,
          user_id: workspace["owner_user_id"],
          role: "owner",
          status: "active"
        })
      end)
      |> Multi.run(:group_ownership_marker, fn _repo, %{workspace: stored} ->
        kind = if stored.kind == "team", do: "team", else: "non_team"

        case Comma.TeamWorkspaces.record_group_ownership_marker(
               stored.salix_tenant_id,
               stored.salix_group_id,
               kind,
               stored.id
             ) do
          :ok -> {:ok, :recorded}
          {:error, reason} -> {:error, reason}
        end
      end)
      |> Operations.create_with_job(
        convergence_operation_attrs(workspace["id"], 1),
        Comma.Workers.WorkspaceConvergence.new(%{"operation_id" => operation_id})
      )

    case Repo.transaction(multi) do
      {:ok, %{workspace: stored}} ->
        {:ok, stored, operation_id}

      {:error, _step, reason, _changes} ->
        {:error, reason}
    end
  end

  defp update_workspace(user, session, workspace_id, updates, command_vm) do
    multi =
      Multi.new()
      |> Multi.run(:locked_workspace, fn repo, _changes ->
        workspace =
          repo.one(from(row in Workspace, where: row.id == ^workspace_id, lock: "FOR UPDATE"))

        cond do
          is_nil(workspace) ->
            {:error, :not_found}

          session_scope(session, workspace_id, nil) != :ok ->
            {:error, :forbidden}

          not active_owner?(workspace, user["id"]) ->
            {:error, :forbidden}

          not is_nil(command_vm) and
              (workspace.kind == "guest" or
                 shared_org_tenant?(
                   workspace.kind,
                   workspace.salix_tenant_id,
                   workspace.org_salix_tenant_id
                 )) ->
            {:error, :forbidden}

          true ->
            {:ok, workspace}
        end
      end)
      |> Multi.update(:workspace, fn %{locked_workspace: workspace} ->
        next_generation = workspace.lock_version + 1

        changes =
          %{}
          |> maybe_copy_update(updates, "name", :name)
          |> maybe_copy_update(updates, "vm", :vm)
          |> put_vm_recreate_generation(command_vm, next_generation)

        workspace
        |> Workspace.changeset(changes)
        |> Ecto.Changeset.optimistic_lock(:lock_version)
      end)
      |> Multi.merge(fn %{workspace: stored} ->
        if is_nil(command_vm) do
          Multi.new()
        else
          operation_id = convergence_operation_id(stored.id, stored.lock_version)

          Operations.create_with_job(
            Multi.new(),
            convergence_operation_attrs(stored.id, stored.lock_version),
            Comma.Workers.WorkspaceConvergence.new(%{"operation_id" => operation_id})
          )
        end
      end)

    case Repo.transaction(multi) do
      {:ok, %{workspace: stored}} ->
        operation_id =
          if is_nil(command_vm),
            do: nil,
            else: convergence_operation_id(stored.id, stored.lock_version)

        {:ok, stored, operation_id}

      {:error, _step, reason, _changes} ->
        {:error, reason}
    end
  end

  defp scoped_workspace_id(%{"restricted" => true, "workspace_id" => workspace_id})
       when is_binary(workspace_id) and workspace_id != "",
       do: {:ok, workspace_id}

  defp scoped_workspace_id(%{"restricted" => true}), do: {:error, :forbidden}

  defp scoped_workspace_id(_session), do: {:ok, nil}

  defp maybe_scope_workspace(query, nil), do: query

  defp maybe_scope_workspace(query, workspace_id),
    do: from(workspace in query, where: workspace.id == ^workspace_id)

  defp workspace_maps([]), do: []

  defp workspace_maps(workspaces) do
    memberships = memberships_for(Enum.map(workspaces, & &1.id))
    Enum.map(workspaces, &workspace_map(&1, memberships[&1.id] || []))
  end

  defp memberships_for([]), do: %{}

  defp memberships_for(workspace_ids) do
    from(membership in WorkspaceMembership,
      where: membership.workspace_id in ^workspace_ids and membership.status == "active",
      order_by: [asc: membership.workspace_id, asc: membership.inserted_at, asc: membership.id],
      limit: ^(length(workspace_ids) * @membership_limit)
    )
    |> Repo.all()
    |> Enum.group_by(& &1.workspace_id)
    |> Map.new(fn {workspace_id, memberships} ->
      {workspace_id, Enum.take(memberships, @membership_limit)}
    end)
  end

  defp workspace_map(%Workspace{} = workspace, memberships) do
    cft_connected =
      workspace.kind == "team" and is_binary(workspace.org_salix_tenant_id) and
        workspace.org_salix_tenant_id != ""

    %{
      "id" => workspace.id,
      "name" => workspace.name,
      "owner_user_id" => workspace.owner_user_id,
      "billing_account_id" => workspace.billing_owner_id,
      "salix_tenant_id" => workspace.salix_tenant_id,
      "members" => Enum.map(memberships, &%{"user_id" => &1.user_id, "role" => &1.role}),
      "default_group_id" => workspace.salix_group_id,
      "router_agent_id" => workspace.salix_router_agent_id,
      "default_worker_agent_id" => workspace.salix_worker_agent_id,
      "kind" => workspace.kind,
      "org_id" => workspace.org_id,
      "org_name" => workspace.org_name,
      "org_slug" => workspace.org_slug,
      "org_icon_hash" => workspace.org_icon_hash,
      "org_status" => workspace.org_status,
      # UI display projection only. Never authorizes an admin write: CFT
      # (`CftBridge.authorize_org_action/4`) is that authority.
      "org_role" => workspace.org_role,
      "org_salix_tenant_id" => workspace.org_salix_tenant_id,
      "org_model_policy" => workspace.org_model_policy,
      "bft_user_id" => workspace.bft_user_id,
      "binding_id" => workspace.binding_id,
      "binding_version" => workspace.binding_version,
      "cft_connected" => cft_connected,
      "status" => workspace.status,
      "created_at" => unix_time(workspace.inserted_at),
      "updated_at" => unix_time(workspace.updated_at)
    }
    |> put_optional("vm", workspace.vm)
  end

  defp workspace_attrs(workspace) do
    %{
      id: workspace["id"],
      owner_user_id: workspace["owner_user_id"],
      salix_tenant_id: workspace["salix_tenant_id"],
      salix_group_id: workspace["default_group_id"],
      group_generation: group_binding_revision(workspace),
      salix_router_agent_id: workspace["router_agent_id"],
      salix_worker_agent_id: workspace["default_worker_agent_id"],
      kind: workspace["kind"] || "standard",
      billing_owner_id: workspace["billing_account_id"],
      name: workspace["name"],
      vm: workspace["vm"],
      status: "provisioning"
    }
  end

  defp maybe_copy_update(changes, updates, source, target) do
    if Map.has_key?(updates, source), do: Map.put(changes, target, updates[source]), else: changes
  end

  defp normalize_updates(attrs) when is_map(attrs) do
    attrs = stringify(attrs)

    with {:ok, vm} <- normalize_vm(attrs["vm"], allow_recreate?: true) do
      updates =
        %{}
        |> maybe_put_name(attrs)
        |> maybe_put_vm(vm)

      command_vm = if Map.has_key?(attrs, "vm"), do: attrs["vm"], else: nil
      {:ok, updates, command_vm}
    end
  end

  defp normalize_updates(_attrs), do: {:error, {:bad_request, "invalid request body"}}

  defp maybe_put_name(updates, %{"name" => name}) when is_binary(name) do
    case String.trim(name) do
      "" -> updates
      trimmed -> Map.put(updates, "name", trimmed)
    end
  end

  defp maybe_put_name(updates, _attrs), do: updates
  defp maybe_put_vm(updates, nil), do: updates
  defp maybe_put_vm(updates, vm), do: Map.put(updates, "vm", strip_vm_command_flags(vm))

  defp put_vm_recreate_generation(changes, nil, _generation), do: changes

  defp put_vm_recreate_generation(changes, vm, generation) do
    Map.put(changes, :vm_recreate_generation, if(vm["recreate"] == true, do: generation))
  end

  defp normalize_vm(nil, _opts), do: {:ok, nil}

  defp normalize_vm(vm, opts) when is_map(vm) do
    vm = stringify(vm)

    cond do
      Map.has_key?(vm, "enabled") ->
        {:error,
         {:bad_request,
          "vm.enabled is retired: a Group has a Cloud VM unless sandboxes take its place"}}

      vm["provider"] not in [nil, "", "cloudflare"] ->
        {:error, {:bad_request, "vm.provider must be cloudflare"}}

      Map.has_key?(vm, "recreate") and not Keyword.get(opts, :allow_recreate?, false) ->
        {:error, {:bad_request, "vm.recreate is only supported when updating a workspace"}}

      Map.has_key?(vm, "recreate") and not is_boolean(vm["recreate"]) ->
        {:error, {:bad_request, "vm.recreate must be boolean"}}

      true ->
        normalized =
          %{}
          |> put_optional("provider", blank_to_nil(vm["provider"]))
          |> put_optional("recreate", vm["recreate"])

        {:ok, normalized}
    end
  end

  defp normalize_vm(_vm, _opts), do: {:error, {:bad_request, "vm must be an object"}}
  defp strip_vm_command_flags(vm) when is_map(vm), do: Map.delete(vm, "recreate")
  defp strip_vm_command_flags(vm), do: vm

  defp stringify(map) when is_map(map) do
    Map.new(map, fn {key, value} ->
      value = if is_map(value), do: stringify(value), else: value
      {to_string(key), value}
    end)
  end

  defp put_optional(map, _key, nil), do: map
  defp put_optional(map, key, value), do: Map.put(map, key, value)

  defp blank_to_nil(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp blank_to_nil(value), do: value

  defp attr(attrs, key) do
    value = attrs[to_string(key)] || attrs[key]

    if is_binary(value) do
      value = String.trim(value)
      if value == "", do: nil, else: value
    else
      value
    end
  end

  defp reject_salix_identity(attrs) do
    fields = ~w(salix_tenant_id default_group_id router_agent_id default_worker_agent_id)

    case Enum.find(fields, &(Map.has_key?(attrs, &1) or Map.has_key?(attrs, String.to_atom(&1)))) do
      nil -> :ok
      field -> {:error, {:bad_request, "#{field} is generated by the workspace owner"}}
    end
  end

  defp new_id(prefix),
    do: prefix <> "_" <> Base.url_encode64(SystemsRuntime.Proc.random_bytes(18), padding: false)

  defp convergence_operation_attrs(workspace_id, generation) do
    %{
      operation_id: convergence_operation_id(workspace_id, generation),
      operation_type: "workspace_convergence",
      owner_type: "workspace",
      owner_id: workspace_id,
      generation: generation,
      status: "pending",
      attempt: 0,
      external_idempotency_key: "comma.workspace.convergence/v1/#{workspace_id}/#{generation}",
      metadata: %{}
    }
  end

  defp convergence_operation_id(workspace_id, generation) do
    digest =
      :crypto.hash(:sha256, "#{workspace_id}:#{generation}")
      |> Base.url_encode64(padding: false)

    "wsp_converge_" <> digest
  end

  defp unix_time(nil), do: nil
  defp unix_time(%DateTime{} = value), do: DateTime.to_unix(value, :second)
end
