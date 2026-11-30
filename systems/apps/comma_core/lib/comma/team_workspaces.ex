defmodule Comma.TeamWorkspaces do
  @moduledoc """
  Lifecycle authority for `kind: "team"` Comma Workspaces.

  - `provision_for_member/1`: idempotently creates or reactivates a member's
    Team Comma Workspace strictly by their accepted `comma_user_id` (never by
    email lookup), fenced by `(org_id, bft_user_id)` binding version watermark,
    and ensures their `BillingCore.TeamWorkspacePools` member cap.
  - `suspend_for_member/1`: fences via `comma_team_binding_watermarks` (even
    before any workspace exists to prevent resurrection by stale replays),
    marks workspace `"suspended"`, membership `"removed"`, revokes ONLY the
    member's own org-scoped Task Request grants (never touching grants between
    other colleagues), removes the member from colleagues' collaborative tasks
    in the same org (`"removed"` + guest session revocation), enqueues
    `Comma.Workers.TeamWorkspaceSuspension` in the same transaction, and
    suspends the member cap in `BillingCore.TeamWorkspacePools`.
  - Invitation & colleague helpers backing §4.3 HTTP endpoints.
  """

  import Ecto.Query

  alias Comma.Accounts.User
  alias Comma.CollaborationGuests

  alias Comma.Data.{
    TaskCollaborator,
    TaskRequestGrant,
    TeamBindingWatermark,
    Workspace,
    WorkspaceMembership
  }

  alias Comma.Ports.CftBridge
  alias Comma.{Operations, Repo, Workspaces}
  alias Comma.Workers.TeamWorkspaceSuspension
  alias Ecto.Multi
  alias SalixStore.Ids

  @doc "Alias of `provision_for_member/1` matching `BridgeForTeams.Ports.CommaTeamWorkspace`."
  @spec provision_member_workspace(map()) ::
          {:ok, map()} | {:error, :stale_binding_version | term()}
  def provision_member_workspace(params), do: provision_for_member(params)

  @doc "Alias of `suspend_for_member/1` matching `BridgeForTeams.Ports.CommaTeamWorkspace`."
  @spec suspend_member_workspace(map()) :: :ok | {:error, :stale_binding_version | term()}
  def suspend_member_workspace(params), do: suspend_for_member(params)

  @doc """
  Idempotently provisions or reactivates a `kind: "team"` Workspace for an
  accepted `comma_user_id` under `(org_id, bft_user_id, binding_id, binding_version)`.
  """
  @spec provision_for_member(map()) :: {:ok, map()} | {:error, :stale_binding_version | term()}
  def provision_for_member(params) when is_map(params) do
    with {:ok, req} <- validate_provision_params(params),
         {:ok, %{workspace: workspace, guest_collaborator_ids: guest_ids}} <-
           provision_in_comma(req) do
      # Broadcast collaborator revocations immediately after commit so a
      # transient BillingCore failure never drops disconnect notifications.
      Enum.each(guest_ids, &CollaborationGuests.broadcast_revoked/1)

      with :ok <- ensure_billing_cap(req, workspace) do
        Workspaces.get(workspace.id)
      end
    end
  end

  def provision_for_member(_), do: {:error, :invalid_provision_params}

  @doc """
  Suspends a member's Team Comma Workspace and revokes org-scoped access.
  Records the monotonic watermark even when no workspace exists yet.
  """
  @spec suspend_for_member(map()) :: :ok | {:error, :stale_binding_version | term()}
  def suspend_for_member(params) when is_map(params) do
    with {:ok, req} <- validate_suspend_params(params),
         {:ok, %{workspace_id: ws_id, guest_collaborator_ids: guest_ids, stale_reclaim?: stale?}} <-
           suspend_in_comma(req) do
      Enum.each(guest_ids, &CollaborationGuests.broadcast_revoked/1)

      if stale? do
        :ok
      else
        case BillingCore.TeamWorkspacePools.suspend_member_cap(%{
               org_id: req.org_id,
               bft_user_id: req.bft_user_id,
               workspace_id: ws_id,
               binding_id: req.binding_id,
               binding_version: req.binding_version
             }) do
          :ok -> :ok
          {:error, :stale_binding_version} -> {:error, :stale_binding_version}
          {:error, reason} -> {:error, reason}
        end
      end
    end
  end

  def suspend_for_member(_), do: {:error, :invalid_suspend_params}

  @doc "Lists pending Team Workspace invitations for a Comma user via CftBridge."
  def list_pending_invitations(comma_user_id) when is_binary(comma_user_id) do
    case CftBridge.list_pending_invitations(comma_user_id) do
      {:ok, invitations} when is_list(invitations) ->
        {:ok, %{"invitations" => invitations, "degraded" => false}}

      {:error, :bft_subsystem_unavailable} ->
        {:ok, %{"invitations" => [], "degraded" => true}}

      {:error, _reason} ->
        {:ok, %{"invitations" => [], "degraded" => true}}
    end
  end

  @doc "Accepts a pending Team Workspace invitation via CftBridge and returns the full workspace."
  def accept_invitation(comma_user_id, binding_id, binding_version)
      when is_binary(comma_user_id) and is_binary(binding_id) and is_integer(binding_version) and
             binding_version > 0 do
    case CftBridge.accept_member_binding(%{
           comma_user_id: comma_user_id,
           binding_id: binding_id,
           binding_version: binding_version
         }) do
      {:ok, response} when is_map(response) ->
        case extract_workspace_id(response) do
          ws_id when is_binary(ws_id) and ws_id != "" ->
            with {:ok, workspace} <- Workspaces.get(ws_id) do
              {:ok, Workspaces.public(workspace)}
            end

          _ ->
            {:error, :workspace_not_found}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  def accept_invitation(_comma_user_id, _binding_id, _binding_version),
    do: {:error, {:bad_request, "invalid binding_version"}}

  defp extract_workspace_id(%{"workspace_id" => ws_id}) when is_binary(ws_id), do: ws_id
  defp extract_workspace_id(%{workspace_id: ws_id}) when is_binary(ws_id), do: ws_id

  defp extract_workspace_id(%{"workspace" => %{"id" => ws_id}}) when is_binary(ws_id), do: ws_id
  defp extract_workspace_id(%{"workspace" => %{id: ws_id}}) when is_binary(ws_id), do: ws_id
  defp extract_workspace_id(%{workspace: %{"id" => ws_id}}) when is_binary(ws_id), do: ws_id
  defp extract_workspace_id(%{workspace: %{id: ws_id}}) when is_binary(ws_id), do: ws_id
  defp extract_workspace_id(_response), do: nil

  @doc "Declines a pending Team Workspace invitation via CftBridge."
  def decline_invitation(comma_user_id, binding_id, binding_version)
      when is_binary(comma_user_id) and is_binary(binding_id) and is_integer(binding_version) and
             binding_version > 0 do
    CftBridge.decline_member_binding(%{
      comma_user_id: comma_user_id,
      binding_id: binding_id,
      binding_version: binding_version
    })
  end

  def decline_invitation(_comma_user_id, _binding_id, _binding_version),
    do: {:error, {:bad_request, "invalid binding_version"}}

  @doc """
  Lists active colleagues in the same organization for a Team Comma Workspace.
  Reads active `kind: "team"` workspaces in `org_id` (excluding the requester)
  and annotates whether an org-scoped Task Request grant already exists.
  """
  def list_colleagues(user, session, workspace_id) do
    with {:ok, %{"kind" => "team", "org_id" => org_id}} <-
           Workspaces.authorize(user, session, workspace_id) do
      rows =
        Repo.all(
          from(w in Workspace,
            join: u in User,
            on: u.id == w.owner_user_id,
            join: m in WorkspaceMembership,
            on:
              m.workspace_id == w.id and m.user_id == w.owner_user_id and m.role == "owner" and
                m.status == "active",
            where:
              w.kind == "team" and w.org_id == ^org_id and w.status == "active" and
                not is_nil(w.bft_user_id) and w.owner_user_id != ^user["id"] and
                u.status == "active",
            order_by: [asc: u.name, asc: u.email, asc: w.id],
            limit: 200,
            select: %{
              workspace_id: w.id,
              user_id: u.id,
              bft_user_id: w.bft_user_id,
              name: u.name,
              email: u.email
            }
          )
        )

      ws_ids = Enum.map(rows, & &1.workspace_id)

      existing_grants =
        if ws_ids == [] do
          %{}
        else
          Repo.all(
            from(g in TaskRequestGrant,
              where:
                g.org_id == ^org_id and g.workspace_id in ^ws_ids and
                  g.grantee_user_id == ^user["id"] and g.status == "active",
              select: {g.workspace_id, g.id}
            )
          )
          |> Map.new()
        end

      colleagues =
        Enum.map(rows, fn row ->
          grant_id = Map.get(existing_grants, row.workspace_id)

          %{
            "workspace_id" => row.workspace_id,
            "comma_user_id" => row.user_id,
            "user_id" => row.user_id,
            "bft_user_id" => row.bft_user_id,
            "name" => row.name,
            "email" => row.email,
            "connected" => not is_nil(grant_id),
            "grant_id" => grant_id
          }
        end)

      {:ok, %{"colleagues" => colleagues}}
    else
      {:ok, _non_team} -> {:error, :forbidden}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Connects the current user to a colleague's active Team Workspace in the same
  organization, creating an org-scoped `mode: "review"` Task Request grant.
  """
  def connect_colleague(user, session, workspace_id, target_workspace_id)
      when is_binary(target_workspace_id) and target_workspace_id != "" do
    with {:ok, %{"kind" => "team", "org_id" => org_id}} <-
           Workspaces.authorize(user, session, workspace_id) do
      user_id = user["id"]

      case Repo.one(
             from(w in Workspace,
               where:
                 w.id == ^target_workspace_id and w.kind == "team" and w.org_id == ^org_id and
                   w.status == "active",
               limit: 1
             )
           ) do
        nil ->
          {:error, :not_found}

        %Workspace{owner_user_id: ^user_id} ->
          {:error, {:bad_request, "cannot connect to own workspace"}}

        %Workspace{} = target_ws ->
          Comma.TaskRequests.ensure_org_colleague_grant(target_ws, user_id)
      end
    else
      {:ok, _non_team} -> {:error, :forbidden}
      {:error, reason} -> {:error, reason}
    end
  end

  def connect_colleague(_user, _session, _workspace_id, _target_workspace_id),
    do: {:error, {:bad_request, "colleague_workspace_id is required"}}

  # ---- Internal provisioning & suspension ----

  @doc false
  def advisory_lock_binding!(org_id, bft_user_id)
      when is_binary(org_id) and is_binary(bft_user_id) do
    Ecto.Adapters.SQL.query!(
      Repo,
      "SELECT pg_advisory_xact_lock(hashtextextended($1, 0))",
      [org_id <> ":" <> bft_user_id]
    )

    :ok
  end

  @doc false
  def advisory_lock_workspace_lifecycle!(workspace_id) when is_binary(workspace_id) do
    Ecto.Adapters.SQL.query!(
      Repo,
      "SELECT pg_advisory_xact_lock(hashtextextended($1, 0))",
      ["team_ws_lifecycle:" <> workspace_id]
    )

    :ok
  end

  @doc false
  def with_workspace_lifecycle_lock(workspace_id, fun)
      when is_binary(workspace_id) and is_function(fun, 0) do
    Repo.transaction(fn ->
      advisory_lock_workspace_lifecycle!(workspace_id)
      fun.()
    end)
  end

  defp provision_in_comma(req) do
    now = SystemsClock.timestamp(:utc_datetime_usec)

    Repo.transaction(fn ->
      # Lock user row first (matching AccountDeletion lock order: User -> binding lock)
      # to prevent concurrent deletion and provisioning for the same account.
      case Repo.one(from(u in User, where: u.id == ^req.comma_user_id, lock: "FOR UPDATE")) do
        %User{status: "active"} -> :ok
        _ -> Repo.rollback(:user_not_found)
      end

      advisory_lock_binding!(req.org_id, req.bft_user_id)
      wm = lock_watermark(req.org_id, req.bft_user_id)

      case check_watermark(wm, :provision, req) do
        {:replay, ws_id} when is_binary(ws_id) ->
          case Repo.get(Workspace, ws_id) do
            %Workspace{} = ws -> %{workspace: ws, guest_collaborator_ids: []}
            nil -> Repo.rollback(:workspace_not_found)
          end

        :stale ->
          Repo.rollback(:stale_binding_version)

        :ok ->
          ws = upsert_team_workspace!(req, now)

          # Rebinding symmetry with T1 `upsert_member_cap`: synchronously suspend
          # any other active/provisioning team workspace under the same
          # `(org_id, bft_user_id)` so a rebind can never leave the old account
          # with live access if the old suspend RPC arrives late.
          old_workspaces =
            Repo.all(
              from(w in Workspace,
                where:
                  w.kind == "team" and w.org_id == ^req.org_id and
                    w.bft_user_id == ^req.bft_user_id and w.id != ^ws.id and
                    w.status not in ["suspended", "deleted"],
                lock: "FOR UPDATE"
              )
            )

          guest_ids =
            Enum.flat_map(old_workspaces, fn old_ws ->
              suspend_workspace_records!(
                old_ws,
                req.org_id,
                old_ws.binding_id || req.binding_id,
                req.binding_version,
                now
              )
            end)

          upsert_watermark!(%{
            org_id: req.org_id,
            bft_user_id: req.bft_user_id,
            binding_id: req.binding_id,
            last_version: req.binding_version,
            last_op: "provision",
            target_comma_user_id: req.comma_user_id,
            target_workspace_id: ws.id,
            updated_at: now
          })

          %{workspace: ws, guest_collaborator_ids: guest_ids}
      end
    end)
  end

  defp upsert_team_workspace!(req, now) do
    # Match exact `(org_id, owner_user_id, bft_user_id)` so a Comma user who was
    # previously bound to a different `bft_user_id` in the same org gets a fresh
    # workspace instead of mutating the old workspace's `bft_user_id`.
    existing =
      Repo.one(
        from(w in Workspace,
          where:
            w.kind == "team" and w.org_id == ^req.org_id and
              w.owner_user_id == ^req.comma_user_id and w.bft_user_id == ^req.bft_user_id and
              w.status != "deleted",
          lock: "FOR UPDATE",
          limit: 1
        )
      )

    case existing do
      %Workspace{} = ws ->
        if ws.status == "suspended" do
          # Linearize reactivation against any in-flight TeamWorkspaceSuspension cleanup
          # for this workspace_id so old suspension jobs never tear down reactivated resources.
          advisory_lock_workspace_lifecycle!(ws.id)
        end

        needs_convergence? =
          ws.status == "suspended" and not workspace_converged_before?(ws.id)

        next_status =
          cond do
            needs_convergence? -> "provisioning"
            ws.status == "suspended" -> "active"
            true -> ws.status
          end

        next_lock_version =
          if needs_convergence?, do: (ws.lock_version || 1) + 1, else: ws.lock_version

        changeset =
          ws
          |> Ecto.Changeset.change(
            name: req.org_name,
            org_name: req.org_name,
            org_salix_tenant_id: req.org_salix_tenant_id,
            bft_user_id: req.bft_user_id,
            binding_id: req.binding_id,
            binding_version: req.binding_version,
            status: next_status,
            lock_version: next_lock_version,
            updated_at: now
          )
          |> Ecto.Changeset.unique_constraint([:org_id, :owner_user_id],
            name: :comma_workspaces_team_org_owner_uidx
          )

        updated =
          case Repo.update(changeset) do
            {:ok, record} -> record
            {:error, reason} -> Repo.rollback(reason)
          end

        if needs_convergence? do
          operation_id = convergence_operation_id(ws.id, next_lock_version)

          Multi.new()
          |> Operations.create_with_job(
            %{
              operation_id: operation_id,
              operation_type: "workspace_convergence",
              owner_type: "workspace",
              owner_id: ws.id,
              generation: next_lock_version,
              status: "pending",
              attempt: 0,
              external_idempotency_key:
                "comma.workspace.convergence/v1/#{ws.id}/#{next_lock_version}",
              metadata: %{}
            },
            Comma.Workers.WorkspaceConvergence.new(%{"operation_id" => operation_id})
          )
          |> Repo.transaction()
          |> case do
            {:ok, _} -> :ok
            {:error, _step, reason, _changes} -> Repo.rollback(reason)
          end
        end

        ensure_owner_membership_active!(ws.id, req.comma_user_id, now)
        updated

      nil ->
        id = "wsp_" <> Base.url_encode64(SystemsRuntime.Proc.random_bytes(18), padding: false)
        tenant_id = Ids.new_tenant_id()
        group_id = Ids.new_group_id(tenant_id)
        router_agent_id = Ids.new_agent_id(group_id)
        billing_account_id = BillingCore.TeamWorkspacePools.member_billing_account_id(id)

        workspace_map = %{
          "id" => id,
          "salix_tenant_id" => tenant_id,
          "default_group_id" => group_id,
          "router_agent_id" => router_agent_id
        }

        attrs = %{
          id: id,
          owner_user_id: req.comma_user_id,
          salix_tenant_id: tenant_id,
          salix_group_id: group_id,
          group_generation: Workspaces.group_binding_revision(workspace_map),
          salix_router_agent_id: router_agent_id,
          salix_worker_agent_id: nil,
          kind: "team",
          org_id: req.org_id,
          org_name: req.org_name,
          org_salix_tenant_id: req.org_salix_tenant_id,
          bft_user_id: req.bft_user_id,
          binding_id: req.binding_id,
          binding_version: req.binding_version,
          billing_owner_id: billing_account_id,
          name: req.org_name,
          status: "provisioning"
        }

        operation_id = convergence_operation_id(id, 1)

        multi =
          Multi.new()
          |> Multi.insert(:workspace, Workspace.changeset(%Workspace{}, attrs))
          |> Multi.insert(:owner_membership, fn %{workspace: stored} ->
            WorkspaceMembership.changeset(%WorkspaceMembership{}, %{
              workspace_id: stored.id,
              user_id: req.comma_user_id,
              role: "owner",
              status: "active"
            })
          end)
          |> Operations.create_with_job(
            %{
              operation_id: operation_id,
              operation_type: "workspace_convergence",
              owner_type: "workspace",
              owner_id: id,
              generation: 1,
              status: "pending",
              attempt: 0,
              external_idempotency_key: "comma.workspace.convergence/v1/#{id}/1",
              metadata: %{}
            },
            Comma.Workers.WorkspaceConvergence.new(%{"operation_id" => operation_id})
          )

        case Repo.transaction(multi) do
          {:ok, %{workspace: stored}} -> stored
          {:error, _step, reason, _changes} -> Repo.rollback(reason)
        end
    end
  end

  defp workspace_converged_before?(workspace_id) do
    Repo.exists?(
      from(op in Comma.Data.ExternalOperation,
        where:
          op.operation_type == "workspace_convergence" and op.owner_type == "workspace" and
            op.owner_id == ^workspace_id and op.status == "succeeded"
      )
    )
  end

  defp ensure_owner_membership_active!(workspace_id, user_id, now) do
    case Repo.one(
           from(m in WorkspaceMembership,
             where: m.workspace_id == ^workspace_id and m.user_id == ^user_id,
             lock: "FOR UPDATE"
           )
         ) do
      %WorkspaceMembership{} = membership ->
        membership
        |> Ecto.Changeset.change(role: "owner", status: "active", updated_at: now)
        |> Repo.update!()

      nil ->
        %WorkspaceMembership{}
        |> WorkspaceMembership.changeset(%{
          workspace_id: workspace_id,
          user_id: user_id,
          role: "owner",
          status: "active"
        })
        |> Repo.insert!()
    end
  end

  defp ensure_billing_cap(req, %Workspace{} = ws) do
    pool_id = BillingCore.TeamWorkspacePools.pool_billing_account_id(req.org_id)
    org_ba_id = BillingCore.TeamWorkspacePools.org_billing_account_id(req.org_id)

    with {:ok, _pool} <- BillingCore.TeamWorkspacePools.ensure_pool(req.org_id, org_ba_id),
         {:ok, _cap} <-
           BillingCore.TeamWorkspacePools.upsert_member_cap(%{
             member_billing_account_id: ws.billing_owner_id,
             pool_billing_account_id: pool_id,
             org_id: req.org_id,
             bft_user_id: req.bft_user_id,
             comma_user_id: req.comma_user_id,
             workspace_id: ws.id,
             binding_id: req.binding_id,
             binding_version: req.binding_version,
             cap_credits: req.cap_credits,
             actor_user_id: req.actor_user_id
           }) do
      :ok
    end
  end

  defp suspend_in_comma(req) do
    now = SystemsClock.timestamp(:utc_datetime_usec)

    Repo.transaction(fn ->
      advisory_lock_binding!(req.org_id, req.bft_user_id)
      wm = lock_watermark(req.org_id, req.bft_user_id)

      case check_watermark(wm, :suspend, req) do
        {:replay, ws_id} ->
          %{
            workspace_id: ws_id || req.workspace_id,
            guest_collaborator_ids: [],
            stale_reclaim?: false
          }

        :stale ->
          reclaim_explicit_old_workspace!(wm, req, now)

        :ok ->
          ws = find_target_workspace_locked(req, wm)
          ws_id = if(ws, do: ws.id, else: req.workspace_id)
          target_user_id = if(ws, do: ws.owner_user_id, else: req.comma_user_id)

          upsert_watermark!(%{
            org_id: req.org_id,
            bft_user_id: req.bft_user_id,
            binding_id: req.binding_id,
            last_version: req.binding_version,
            last_op: "suspend",
            target_comma_user_id: target_user_id,
            target_workspace_id: ws_id,
            updated_at: now
          })

          guest_ids =
            if ws do
              suspend_workspace_records!(ws, req.org_id, req.binding_id, req.binding_version, now)
            else
              []
            end

          %{workspace_id: ws_id, guest_collaborator_ids: guest_ids, stale_reclaim?: false}
      end
    end)
  end

  # When a rebind has already advanced the `(org_id, bft_user_id)` watermark to a
  # newer workspace, ONLY a strictly lower-version (`req.binding_version < wm.last_version`)
  # late `suspend` naming an explicit old `workspace_id` may reclaim that old workspace
  # without regressing the watermark. A same-version target conflict MUST fail with
  # `:stale_binding_version` and never fall into old-workspace reclaim.
  defp reclaim_explicit_old_workspace!(%TeamBindingWatermark{} = wm, req, now) do
    if req.binding_version < wm.last_version and
         is_binary(req.workspace_id) and req.workspace_id != "" and
         wm.target_workspace_id != req.workspace_id do
      case Repo.one(
             from(w in Workspace,
               where:
                 w.id == ^req.workspace_id and w.kind == "team" and w.org_id == ^req.org_id and
                   w.bft_user_id == ^req.bft_user_id and
                   (is_nil(w.binding_id) or w.binding_id == ^req.binding_id) and
                   w.status != "deleted",
               lock: "FOR UPDATE",
               limit: 1
             )
           ) do
        %Workspace{status: "suspended"} = old_ws ->
          %{workspace_id: old_ws.id, guest_collaborator_ids: [], stale_reclaim?: true}

        %Workspace{} = old_ws ->
          guest_ids =
            suspend_workspace_records!(
              old_ws,
              req.org_id,
              req.binding_id,
              req.binding_version,
              now
            )

          %{workspace_id: old_ws.id, guest_collaborator_ids: guest_ids, stale_reclaim?: true}

        nil ->
          Repo.rollback(:stale_binding_version)
      end
    else
      Repo.rollback(:stale_binding_version)
    end
  end

  defp suspend_workspace_records!(%Workspace{} = ws, org_id, binding_id, binding_version, now) do
    owner_user_id = ws.owner_user_id

    # Acquire the outer Comma.Repo per-group credential lifecycle lock FIRST so
    # concurrent station credential issuance blocks until this outer Comma.Repo
    # transaction commits, and sample the revocation timestamp strictly AFTER
    # acquiring the lock.
    if is_binary(ws.salix_group_id) do
      Comma.Stations.Members.lock_group_cred_lifecycle!(ws.salix_group_id)
    end

    ws
    |> Ecto.Changeset.change(
      status: "suspended",
      binding_version: max(ws.binding_version || 0, binding_version),
      updated_at: now
    )
    |> Repo.update!()

    from(m in WorkspaceMembership,
      where: m.workspace_id == ^ws.id and m.user_id == ^owner_user_id
    )
    |> Repo.update_all(set: [status: "removed", updated_at: now])

    # Revoke ONLY grants in this org involving this member (either outgoing from
    # this workspace or granted to this member). Never touch B <-> C grants.
    from(g in TaskRequestGrant,
      where:
        g.org_id == ^org_id and
          (g.workspace_id == ^ws.id or g.grantee_user_id == ^owner_user_id) and
          g.status != "revoked"
    )
    |> Repo.update_all(set: [status: "revoked", revoked_at: now, updated_at: now])

    # Remove this member from all colleagues' collaborative tasks in the same org.
    collab_rows =
      Repo.all(
        from(c in TaskCollaborator,
          join: w in Workspace,
          on: w.id == c.workspace_id,
          where:
            w.kind == "team" and w.org_id == ^org_id and c.user_id == ^owner_user_id and
              c.status in ["invited", "active"],
          select: c.id
        )
      )

    if collab_rows != [] do
      from(c in TaskCollaborator, where: c.id in ^collab_rows)
      |> Repo.update_all(set: [status: "removed", decided_at: now, updated_at: now])

      from(s in Comma.Data.CollaborationGuestSession,
        where: s.collaborator_id in ^collab_rows and is_nil(s.revoked_at)
      )
      |> Repo.update_all(set: [revoked_at: now, updated_at: now])
    end

    removed_member_user_ids = if(collab_rows != [], do: [owner_user_id], else: [])

    revocation_now = SystemsClock.system_time(:second)

    suspended_at =
      if is_binary(ws.salix_tenant_id) and is_binary(ws.salix_group_id) and
           is_binary(owner_user_id) do
        {at, _revs} =
          SalixStore.Stations.Revocations.revoke_member_monotonic!(
            ws.salix_tenant_id,
            ws.salix_group_id,
            owner_user_id,
            revocation_now
          )

        at
      else
        revocation_now
      end

    Oban.insert!(
      Comma.Oban,
      TeamWorkspaceSuspension.new(%{
        "workspace_id" => ws.id,
        "user_id" => owner_user_id,
        "binding_id" => binding_id,
        "binding_version" => binding_version,
        "suspended_at" => suspended_at,
        "guest_collaborator_ids" => collab_rows,
        "removed_member_user_ids" => removed_member_user_ids
      })
    )

    collab_rows
  end

  defp find_target_workspace_locked(req, wm) do
    candidate_ws_id = req.workspace_id || (wm && wm.target_workspace_id)

    cond do
      is_binary(candidate_ws_id) and candidate_ws_id != "" ->
        Repo.one(
          from(w in Workspace,
            where:
              w.id == ^candidate_ws_id and w.kind == "team" and w.org_id == ^req.org_id and
                w.bft_user_id == ^req.bft_user_id and w.status != "deleted",
            lock: "FOR UPDATE",
            limit: 1
          )
        )

      is_binary(req.comma_user_id) and req.comma_user_id != "" ->
        Repo.one(
          from(w in Workspace,
            where:
              w.kind == "team" and w.org_id == ^req.org_id and
                w.owner_user_id == ^req.comma_user_id and w.bft_user_id == ^req.bft_user_id and
                w.status != "deleted",
            lock: "FOR UPDATE",
            limit: 1
          )
        )

      true ->
        Repo.one(
          from(w in Workspace,
            where:
              w.kind == "team" and w.org_id == ^req.org_id and
                w.bft_user_id == ^req.bft_user_id and w.status != "deleted",
            order_by: [desc: w.binding_version, desc: w.inserted_at],
            lock: "FOR UPDATE",
            limit: 1
          )
        )
    end
  end

  defp lock_watermark(org_id, bft_user_id) do
    Repo.one(
      from(wm in TeamBindingWatermark,
        where: wm.org_id == ^org_id and wm.bft_user_id == ^bft_user_id,
        lock: "FOR UPDATE"
      )
    )
  end

  defp check_watermark(nil, _op, _req), do: :ok

  defp check_watermark(%TeamBindingWatermark{last_version: last}, _op, %{binding_version: v})
       when v < last,
       do: :stale

  defp check_watermark(%TeamBindingWatermark{last_version: v} = wm, :provision, %{
         binding_version: v,
         binding_id: binding_id,
         comma_user_id: comma_user_id
       }) do
    if wm.last_op == "provision" and wm.binding_id == binding_id and
         wm.target_comma_user_id == comma_user_id do
      {:replay, wm.target_workspace_id}
    else
      :stale
    end
  end

  defp check_watermark(
         %TeamBindingWatermark{last_version: v} = wm,
         :suspend,
         %{
           binding_version: v,
           binding_id: binding_id,
           workspace_id: req_ws_id
         } = req
       ) do
    same_op? = wm.last_op == "suspend" and wm.binding_id == binding_id

    cond do
      not same_op? ->
        :stale

      is_binary(req_ws_id) and req_ws_id != "" ->
        if wm.target_workspace_id == req_ws_id,
          do: {:replay, wm.target_workspace_id},
          else: :stale

      is_nil(wm.target_workspace_id) ->
        if wm.target_comma_user_id == req.comma_user_id, do: {:replay, nil}, else: :stale

      is_binary(req.comma_user_id) and req.comma_user_id != "" and
          wm.target_comma_user_id == req.comma_user_id ->
        resolved_ws_id =
          Repo.one(
            from(w in Workspace,
              where:
                w.kind == "team" and w.org_id == ^req.org_id and
                  w.bft_user_id == ^req.bft_user_id and
                  w.owner_user_id == ^req.comma_user_id and w.status != "deleted",
              select: w.id,
              limit: 1
            )
          )

        if resolved_ws_id == wm.target_workspace_id do
          {:replay, wm.target_workspace_id}
        else
          :stale
        end

      true ->
        :stale
    end
  end

  defp check_watermark(%TeamBindingWatermark{last_version: last}, _op, %{binding_version: v})
       when v > last,
       do: :ok

  defp upsert_watermark!(attrs) do
    %{num_rows: updated} =
      Ecto.Adapters.SQL.query!(
        Repo,
        """
        INSERT INTO comma_team_binding_watermarks (
          org_id, bft_user_id, binding_id, last_version, last_op,
          target_comma_user_id, target_workspace_id, updated_at
        )
        VALUES ($1, $2, $3, $4, $5, $6, $7, $8)
        ON CONFLICT (org_id, bft_user_id) DO UPDATE SET
          binding_id = EXCLUDED.binding_id,
          last_version = EXCLUDED.last_version,
          last_op = EXCLUDED.last_op,
          target_comma_user_id = EXCLUDED.target_comma_user_id,
          target_workspace_id = EXCLUDED.target_workspace_id,
          updated_at = EXCLUDED.updated_at
        WHERE comma_team_binding_watermarks.last_version < EXCLUDED.last_version
           OR (
             comma_team_binding_watermarks.last_version = EXCLUDED.last_version
             AND comma_team_binding_watermarks.last_op = EXCLUDED.last_op
             AND comma_team_binding_watermarks.binding_id = EXCLUDED.binding_id
             AND comma_team_binding_watermarks.target_workspace_id IS NOT DISTINCT FROM EXCLUDED.target_workspace_id
           )
        RETURNING last_version
        """,
        [
          attrs.org_id,
          attrs.bft_user_id,
          attrs.binding_id,
          attrs.last_version,
          attrs.last_op,
          attrs.target_comma_user_id,
          attrs.target_workspace_id,
          attrs.updated_at
        ]
      )

    if updated == 0, do: Repo.rollback(:stale_binding_version), else: :ok
  end

  defp validate_provision_params(params) do
    org_id = fetch_str(params, :org_id)
    org_name = fetch_str(params, :org_name)
    bft_user_id = fetch_str(params, :bft_user_id)
    comma_user_id = fetch_str(params, :comma_user_id)
    binding_id = fetch_str(params, :binding_id)
    binding_version = fetch_pos_int(params, :binding_version)

    if Enum.all?([org_id, org_name, bft_user_id, comma_user_id, binding_id], &is_binary/1) and
         is_integer(binding_version) do
      {:ok,
       %{
         org_id: org_id,
         org_name: org_name,
         org_salix_tenant_id: fetch_str(params, :org_salix_tenant_id),
         bft_user_id: bft_user_id,
         comma_user_id: comma_user_id,
         binding_id: binding_id,
         binding_version: binding_version,
         cap_credits: Map.get(params, :cap_credits, Map.get(params, "cap_credits")),
         actor_user_id: fetch_str(params, :actor_user_id)
       }}
    else
      {:error, :invalid_provision_params}
    end
  end

  defp validate_suspend_params(params) do
    org_id = fetch_str(params, :org_id)
    bft_user_id = fetch_str(params, :bft_user_id)
    binding_id = fetch_str(params, :binding_id)
    binding_version = fetch_pos_int(params, :binding_version)

    if Enum.all?([org_id, bft_user_id, binding_id], &is_binary/1) and is_integer(binding_version) do
      {:ok,
       %{
         org_id: org_id,
         bft_user_id: bft_user_id,
         comma_user_id: fetch_str(params, :comma_user_id),
         workspace_id: fetch_str(params, :workspace_id),
         binding_id: binding_id,
         binding_version: binding_version
       }}
    else
      {:error, :invalid_suspend_params}
    end
  end

  defp fetch_str(params, key) do
    val = Map.get(params, key, Map.get(params, Atom.to_string(key)))

    if is_binary(val) do
      trimmed = String.trim(val)
      if trimmed == "", do: nil, else: trimmed
    else
      nil
    end
  end

  defp fetch_pos_int(params, key) do
    case Map.get(params, key, Map.get(params, Atom.to_string(key))) do
      n when is_integer(n) and n > 0 -> n
      _ -> nil
    end
  end

  defp convergence_operation_id(workspace_id, generation) do
    digest =
      :crypto.hash(:sha256, "#{workspace_id}:#{generation}")
      |> Base.url_encode64(padding: false)

    "wsp_converge_" <> digest
  end
end
