defmodule Comma.TeamWorkspaces do
  @moduledoc """
  Lifecycle authority for `kind: "team"` Comma Workspaces.

  - `provision_for_member/1`: idempotently creates or reactivates a member's
    Team Comma Workspace strictly by their accepted `comma_user_id` (never by
    email lookup), fenced by `(org_id, bft_user_id)` binding version watermark,
    and ensures their `BillingCore.TeamWorkspacePools` member cap. A
    reactivation enqueues `Comma.Workers.TeamWorkspaceResumption` in the same
    transaction.
  - `suspend_for_member/1`: fences via `comma_team_binding_watermarks` (even
    before any workspace exists to prevent resurrection by stale replays),
    marks workspace `"suspended"`, membership `"removed"`, revokes ONLY the
    member's own org-scoped Task Request grants (never touching grants between
    other colleagues), removes the member from colleagues' collaborative tasks
    in the same org (`"removed"` + guest session revocation), enqueues
    `Comma.Workers.TeamWorkspaceSuspension` in the same transaction, and
    suspends the member cap in `BillingCore.TeamWorkspacePools`.
  - `apply_org_projection/1`: applies CFT's versioned org projection (org
    name, slug, icon cache key, status, model policy, and each member's org
    role) to the org's team workspaces. Each value is fenced by a monotonic
    watermark (`org_projection_version`, `org_role_version`), so a late or
    replayed snapshot never rolls back a newer one.
  - Invitation & colleague helpers backing §4.3 HTTP endpoints.

  `name` follows `org_name` until the owner renames the workspace: an org
  rename changes `name` only while it still equals the previous `org_name`.
  `org_role` is a UI display projection only. Never use it to authorize an
  organization management write; CFT `Memberships` is that authority.
  """

  import Ecto.Query

  alias Comma.Accounts.User
  alias Comma.CollaborationGuests

  alias Comma.Data.{
    TaskCollaborator,
    TaskRequest,
    TaskRequestGrant,
    TeamBindingWatermark,
    Workspace,
    WorkspaceMembership
  }

  alias Comma.Ports.CftBridge
  alias Comma.TeamWorkspaces.Availability
  alias Comma.{Collaborations, Operations, Repo, TaskRequests, Workspaces}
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
         {:ok, %{workspace: workspace, guest_collaborator_ids: guest_ids, notices: notices}} <-
           provision_in_comma(req) do
      # Broadcast collaborator revocations immediately after commit so a
      # transient BillingCore failure never drops disconnect notifications.
      Enum.each(guest_ids, &CollaborationGuests.broadcast_revoked/1)
      broadcast_suspend_notices(req.org_id, notices)
      # A reactivated Workspace is active at once; a new one when its convergence ends.
      if workspace.status == "active", do: colleagues_changed(req.org_id)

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
         {:ok,
          %{
            workspace_id: ws_id,
            guest_collaborator_ids: guest_ids,
            stale_reclaim?: stale?,
            notices: notices
          }} <-
           suspend_in_comma(req) do
      Enum.each(guest_ids, &CollaborationGuests.broadcast_revoked/1)
      broadcast_suspend_notices(req.org_id, notices)
      unless stale?, do: colleagues_changed(req.org_id)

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

  @doc """
  Applies a versioned org projection from CFT
  (`BridgeForTeams.TeamWorkspaceProjection`) to the org's `kind: "team"`
  Workspaces in one statement per part:

    * `org` (`name`, `slug`, `icon_hash`, `status`, `model_policy`) updates
      every team Workspace of `org_id` whose `org_projection_version` is lower
      than `version`.
    * `member` (`bft_user_id`, `role`) updates that member's team Workspaces
      whose `org_role_version` is lower than `version`.

  A snapshot at or below the stored watermark changes nothing, so retries and
  out-of-order deliveries are safe. Never touches `standard` or `guest`
  Workspaces.
  """
  @spec apply_org_projection(map()) ::
          {:ok, %{org_rows: non_neg_integer(), member_rows: non_neg_integer()}}
          | {:error, :invalid_org_projection}
  def apply_org_projection(params) when is_map(params) do
    with {:ok, req} <- validate_projection_params(params) do
      now = SystemsClock.timestamp(:utc_datetime_usec)
      org_rows = apply_org_snapshot(req.org_id, req.version, req.org, now)
      member_rows = apply_member_role(req.org_id, req.version, req.member, now)

      if org_rows > 0 do
        org_changed(req.org_id)
      end

      {:ok, %{org_rows: org_rows, member_rows: member_rows}}
    end
  end

  def apply_org_projection(_params), do: {:error, :invalid_org_projection}

  @cxo_read_chunk 500

  @doc """
  The Salix Groups of the named `kind: "team"` Workspaces of `org_id` that
  CFT's CXO global read may target (`BridgeForTeams.CxoGlobalRead`): only a
  Workspace of that org whose Group is in the org's tenant
  (`org_salix_tenant_id` and `salix_tenant_id` both equal to it). `"active"`
  maps each such Workspace that is `active` to its Group; `"provisioning"`
  lists those still being made, so the caller syncs again once they are
  active. Every other id (another org or tenant, a personal Workspace, a
  suspended, failed or deleted one, an unknown id) is left out. One query per
  #{@cxo_read_chunk} ids.
  """
  @spec cxo_read_workspace_groups(String.t(), String.t(), [String.t()]) ::
          {:ok, %{String.t() => map() | [String.t()]}} | {:error, :invalid_cxo_read_request}
  def cxo_read_workspace_groups(org_id, tenant_id, workspace_ids)
      when is_binary(org_id) and is_binary(tenant_id) and is_list(workspace_ids) do
    if Ids.valid_tenant_id?(tenant_id) do
      rows =
        workspace_ids
        |> Enum.filter(&(is_binary(&1) and &1 != ""))
        |> Enum.uniq()
        |> Enum.chunk_every(@cxo_read_chunk)
        |> Enum.flat_map(fn ids ->
          from(w in Workspace,
            where:
              w.id in ^ids and w.kind == "team" and w.org_id == ^org_id and
                w.org_salix_tenant_id == ^tenant_id and w.salix_tenant_id == ^tenant_id and
                w.status in ["active", "provisioning"],
            select: {w.id, w.salix_group_id, w.status}
          )
          |> Repo.all()
        end)

      active =
        for {id, group_id, "active"} <- rows,
            is_binary(group_id) and Ids.valid_group_id_for_tenant?(group_id, tenant_id),
            into: %{},
            do: {id, group_id}

      {:ok,
       %{
         "active" => active,
         "provisioning" => for({id, _group_id, "provisioning"} <- rows, do: id) |> Enum.sort()
       }}
    else
      {:error, :invalid_cxo_read_request}
    end
  end

  def cxo_read_workspace_groups(_org_id, _tenant_id, _workspace_ids),
    do: {:error, :invalid_cxo_read_request}

  defp apply_org_snapshot(_org_id, _version, nil, _now), do: 0

  defp apply_org_snapshot(org_id, version, org, now) do
    {count, _} =
      from(w in Workspace,
        where:
          w.kind == "team" and w.org_id == ^org_id and w.status != "deleted" and
            w.org_projection_version < ^version,
        update: [
          set: [
            name:
              fragment(
                "CASE WHEN ? IS NOT DISTINCT FROM ? THEN ? ELSE ? END",
                w.name,
                w.org_name,
                ^org.name,
                w.name
              ),
            org_name: ^org.name,
            org_slug: ^org.slug,
            org_icon_hash: ^org.icon_hash,
            org_status: ^org.status,
            org_model_policy: ^org.model_policy,
            org_projection_version: ^version,
            updated_at: ^now
          ]
        ]
      )
      |> Repo.update_all([])

    count
  end

  defp apply_member_role(_org_id, _version, nil, _now), do: 0

  defp apply_member_role(org_id, version, member, now) do
    {count, _} =
      from(w in Workspace,
        where:
          w.kind == "team" and w.org_id == ^org_id and w.bft_user_id == ^member.bft_user_id and
            w.status != "deleted" and w.org_role_version < ^version
      )
      |> Repo.update_all(set: [org_role: member.role, org_role_version: version, updated_at: now])

    count
  end

  # Provision carries the snapshot CFT read with the binding. It replaces the
  # stored projection only when it is at least as new as the stored watermark.
  defp provision_projection_changes(%Workspace{} = ws, req) do
    version = req.org_projection_version

    org_changes =
      if version >= (ws.org_projection_version || 0) do
        [
          name: if(ws.name == ws.org_name, do: req.org_name, else: ws.name),
          org_name: req.org_name,
          org_slug: req.org_slug,
          org_icon_hash: req.org_icon_hash,
          org_status: req.org_status,
          org_model_policy: req.org_model_policy,
          org_projection_version: version
        ]
      else
        []
      end

    role_changes =
      if version >= (ws.org_role_version || 0),
        do: [org_role: req.org_role, org_role_version: version],
        else: []

    org_changes ++ role_changes
  end

  defp validate_projection_params(params) do
    org_id = fetch_str(params, :org_id)
    version = fetch_non_neg_int(params, :version)
    org = Map.get(params, :org, Map.get(params, "org"))
    member = Map.get(params, :member, Map.get(params, "member"))

    with true <- is_binary(org_id) and is_integer(version),
         {:ok, org} <- validate_projection_org(org),
         {:ok, member} <- validate_projection_member(member) do
      {:ok, %{org_id: org_id, version: version, org: org, member: member}}
    else
      _ -> {:error, :invalid_org_projection}
    end
  end

  defp validate_projection_org(nil), do: {:ok, nil}

  defp validate_projection_org(%{} = org) do
    case fetch_str(org, :name) do
      name when is_binary(name) ->
        {:ok,
         %{
           name: name,
           slug: fetch_str(org, :slug),
           icon_hash: fetch_str(org, :icon_hash),
           status: fetch_str(org, :status),
           model_policy: fetch_map(org, :model_policy)
         }}

      nil ->
        :error
    end
  end

  defp validate_projection_org(_org), do: :error

  defp validate_projection_member(nil), do: {:ok, nil}

  defp validate_projection_member(%{} = member) do
    case fetch_str(member, :bft_user_id) do
      bft_user_id when is_binary(bft_user_id) ->
        {:ok, %{bft_user_id: bft_user_id, role: fetch_str(member, :role)}}

      nil ->
        :error
    end
  end

  defp validate_projection_member(_member), do: :error

  @doc """
  The pending invitations of `user` (a public User map) that the Team
  Workspace flag shows them (`Comma.TeamWorkspaces.Availability`).
  """
  def list_visible_invitations(%{"id" => user_id} = user) when is_binary(user_id) do
    {:ok, payload} = list_pending_invitations(user_id)

    {:ok,
     Map.update!(payload, "invitations", fn invitations ->
       Enum.filter(invitations, &Availability.invitation_visible?(user, &1))
     end)}
  end

  @doc """
  `accept_invitation/3` for `user`, when the Team Workspace flag shows them the
  invitation's Organization. Otherwise `{:error, :not_found}`.
  """
  def accept_visible_invitation(%{"id" => user_id} = user, binding_id, binding_version)
      when is_binary(user_id) do
    if Availability.enabled_for?(user) or visible_invitation?(user, binding_id) do
      accept_invitation(user_id, binding_id, binding_version)
    else
      {:error, :not_found}
    end
  end

  defp visible_invitation?(user, binding_id) do
    {:ok, %{"invitations" => invitations}} = list_visible_invitations(user)
    Enum.any?(invitations, &(&1["binding_id"] == binding_id))
  end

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

  @doc """
  Creates (or resumes, by `idempotency_key`) a self-serve Comma for Teams
  Organization owned by `principal` (`CommaWeb.TeamWorkspaceAdminAuth`) and
  returns its Team Comma Workspace and Organization summary.
  """
  @spec create_self_serve(CftBridge.admin_principal(), map()) ::
          {:ok, %{String.t() => map()}} | {:error, atom()}
  def create_self_serve(principal, params) when is_map(principal) and is_map(params) do
    case CftBridge.create_self_serve_team_workspace(principal, params) do
      {:ok, %{workspace_id: ws_id} = created} when is_binary(ws_id) and ws_id != "" ->
        with {:ok, workspace} <- Workspaces.get(ws_id) do
          {:ok,
           %{
             "workspace" => Workspaces.public(workspace),
             "organization" => %{
               "id" => created.org_id,
               "name" => created.org_name,
               "slug" => created.org_slug,
               "billing_tier" => created.billing_tier,
               "role" => created.role
             }
           }}
        end

      {:ok, _no_workspace} ->
        {:error, :workspace_not_found}

      {:error, reason} ->
        {:error, reason}
    end
  end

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

  @org_icon_types %{
    "image/png" => "image/png",
    "image/jpeg" => "image/jpeg",
    "image/jpg" => "image/jpeg",
    "image/webp" => "image/webp"
  }

  @doc """
  The CFT org icon of the caller's own active Team Workspace, read live from
  CFT and decoded from its data URL. Only PNG, JPEG and WebP are served.

  Returns `{:ok, %{content_type, body, etag}}`, where `etag` is the SHA-256
  of the data URL (the same value as `org_icon_hash`). Errors: `:forbidden`
  (not a Team Workspace), `:not_found` (no icon), `:org_icon_unsupported`,
  `:bft_subsystem_unavailable`, or an error of `Workspaces.authorize/3`.
  """
  def org_icon(user, session, workspace_id) do
    with {:ok, workspace} <- Workspaces.authorize(user, session, workspace_id),
         {:ok, org_id} <- team_org_id(workspace),
         {:ok, icon} <- read_org_icon(org_id) do
      decode_org_icon(icon)
    end
  end

  defp team_org_id(%{"kind" => "team", "org_id" => org_id}) when is_binary(org_id),
    do: {:ok, org_id}

  defp team_org_id(_workspace), do: {:error, :forbidden}

  defp read_org_icon(org_id) do
    case CftBridge.get_org_icon(org_id) do
      {:ok, icon} when is_binary(icon) and icon != "" -> {:ok, icon}
      {:ok, _none} -> {:error, :not_found}
      {:error, :not_found} -> {:error, :not_found}
      {:error, _reason} -> {:error, :bft_subsystem_unavailable}
    end
  end

  defp decode_org_icon("data:" <> rest = icon) do
    with [type, data] <- :binary.split(rest, ";base64,"),
         {:ok, content_type} <- Map.fetch(@org_icon_types, String.downcase(type)),
         {:ok, body} <- Base.decode64(data, ignore: :whitespace) do
      etag = :crypto.hash(:sha256, icon) |> Base.encode16(case: :lower)
      {:ok, %{content_type: content_type, body: body, etag: etag}}
    else
      _ -> {:error, :org_icon_unsupported}
    end
  end

  defp decode_org_icon(_icon), do: {:error, :org_icon_unsupported}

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
              email: u.email,
              avatar_id: u.avatar_id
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
            # Read at `colleague_avatar/5`: no grant is needed to see a colleague's face.
            "avatar_id" => row.avatar_id,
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
  Sends the calling process `{:team_colleagues_changed, org_id}` each time a
  member's Team Workspace in the org becomes active or is suspended (the
  `list_colleagues/3` rows change). The caller has already authorized the
  Workspace (its Group's task list stream).
  """
  def subscribe_colleagues(%{"kind" => "team", "org_id" => org_id})
      when is_binary(org_id) and org_id != "",
      do: Phoenix.PubSub.subscribe(pubsub(), colleagues_topic(org_id))

  def subscribe_colleagues(_workspace), do: {:error, :not_found}

  @doc """
  Tells the org's open task list streams that its colleague list changed: one
  broadcast per member change, whose subscribers are only the streams open now.
  """
  def colleagues_changed(org_id) when is_binary(org_id) and org_id != "",
    do:
      Phoenix.PubSub.broadcast(
        pubsub(),
        colleagues_topic(org_id),
        {:team_colleagues_changed, org_id}
      )

  def colleagues_changed(_org_id), do: :ok

  defp colleagues_topic(org_id), do: "team_colleagues:" <> org_id

  @doc """
  Sends the calling process `{:team_org_changed, org_id}` each time the org's
  projected profile (`name`, `slug`, `icon_hash`, `status`, `model_policy`)
  updates on its Team Workspaces.
  """
  def subscribe_org(%{"kind" => "team", "org_id" => org_id})
      when is_binary(org_id) and org_id != "",
      do: Phoenix.PubSub.subscribe(pubsub(), org_topic(org_id))

  def subscribe_org(_workspace), do: {:error, :not_found}

  @doc """
  Tells the org's open task list streams that its projected org profile changed:
  one broadcast per org projection change, whose subscribers are only open streams.
  """
  def org_changed(org_id) when is_binary(org_id) and org_id != "",
    do: Phoenix.PubSub.broadcast(pubsub(), org_topic(org_id), {:team_org_changed, org_id})

  def org_changed(_org_id), do: :ok

  defp org_topic(org_id), do: "team_org:" <> org_id

  defp pubsub, do: SystemsRuntime.get_env(:comma_core, :pubsub_server, CommaWeb.PubSub)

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

  @doc """
  The avatar of a colleague listed by `list_colleagues/3` (the owner of
  another active Team Workspace in the same organization), at revision
  `avatar_id`: `{:ok, content_type, body}`.
  """
  def colleague_avatar(user, session, workspace_id, colleague_workspace_id, avatar_id)
      when is_binary(colleague_workspace_id) and is_binary(avatar_id) do
    with {:ok, %{"kind" => "team", "org_id" => org_id}} <-
           Workspaces.authorize(user, session, workspace_id),
         # The same rows `list_colleagues/3` lists, and only those.
         owner when is_binary(owner) <-
           Repo.one(
             from(w in Workspace,
               join: u in User,
               on: u.id == w.owner_user_id,
               join: m in WorkspaceMembership,
               on:
                 m.workspace_id == w.id and m.user_id == w.owner_user_id and
                   m.role == "owner" and m.status == "active",
               where:
                 w.id == ^colleague_workspace_id and w.kind == "team" and
                   w.org_id == ^org_id and w.status == "active" and
                   not is_nil(w.bft_user_id) and w.owner_user_id != ^user["id"] and
                   u.status == "active",
               limit: 1,
               select: u.id
             )
           ) do
      Comma.ProfileAvatar.fetch(owner, avatar_id)
    else
      {:ok, _non_team} -> {:error, :forbidden}
      nil -> {:error, :not_found}
      {:error, _reason} = error -> error
    end
  end

  def colleague_avatar(_user, _session, _workspace_id, _colleague_workspace_id, _avatar_id),
    do: {:error, :not_found}

  @doc """
  The avatars of the org members `bft_user_ids` (one Settings › Members page)
  whose Team Workspace in `org_id` is active: `%{bft_user_id => %{"workspace_id"
  => ..., "avatar_id" => ...}}`. One indexed read for the page. The viewer reads
  a colleague's avatar at `colleague_avatar/5` (the same active-workspace rows)
  and their own as their profile avatar.
  """
  def member_avatars(org_id, bft_user_ids)
      when is_binary(org_id) and is_list(bft_user_ids) do
    ids = Enum.filter(bft_user_ids, &is_binary/1)

    if ids == [] do
      %{}
    else
      from(w in Workspace,
        join: u in User,
        on: u.id == w.owner_user_id,
        join: m in WorkspaceMembership,
        on:
          m.workspace_id == w.id and m.user_id == w.owner_user_id and m.role == "owner" and
            m.status == "active",
        where:
          w.kind == "team" and w.org_id == ^org_id and w.status == "active" and
            w.bft_user_id in ^ids and u.status == "active" and not is_nil(u.avatar_id),
        select: {w.bft_user_id, w.id, u.avatar_id}
      )
      |> Repo.all()
      |> Map.new(fn {bft_user_id, workspace_id, avatar_id} ->
        {bft_user_id, %{"workspace_id" => workspace_id, "avatar_id" => avatar_id}}
      end)
    end
  end

  def member_avatars(_org_id, _bft_user_ids), do: %{}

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
  def with_workspace_lifecycle_lock(workspace_id, fun, opts \\ [])
      when is_binary(workspace_id) and is_function(fun, 0) do
    Repo.transaction(
      fn ->
        advisory_lock_workspace_lifecycle!(workspace_id)
        fun.()
      end,
      opts
    )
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
            %Workspace{} = ws ->
              %{workspace: ws, guest_collaborator_ids: [], notices: empty_suspend_notices()}

            nil ->
              Repo.rollback(:workspace_not_found)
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

          suspended_results =
            Enum.map(old_workspaces, fn old_ws ->
              suspend_workspace_records!(
                old_ws,
                req.org_id,
                old_ws.binding_id || req.binding_id,
                req.binding_version,
                now
              )
            end)

          guest_ids = Enum.flat_map(suspended_results, &elem(&1, 0))

          notices = %{
            incoming_ws_ids:
              suspended_results
              |> Enum.flat_map(&elem(&1, 1).incoming_ws_ids)
              |> Enum.uniq(),
            sent_user_ids:
              suspended_results
              |> Enum.flat_map(&elem(&1, 1).sent_user_ids)
              |> Enum.uniq(),
            collab_user_ids:
              suspended_results
              |> Enum.flat_map(&elem(&1, 1).collab_user_ids)
              |> Enum.uniq()
          }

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

          %{workspace: ws, guest_collaborator_ids: guest_ids, notices: notices}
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
            org_salix_tenant_id: req.org_salix_tenant_id,
            bft_user_id: req.bft_user_id,
            binding_id: req.binding_id,
            binding_version: req.binding_version,
            status: next_status,
            lock_version: next_lock_version,
            updated_at: now
          )
          |> Ecto.Changeset.change(provision_projection_changes(ws, req))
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

        # A suspension fenced its L4ES workspaces: they take writes again.
        if ws.status == "suspended" do
          Comma.Workers.TeamWorkspaceResumption.enqueue(ws.id, req.binding_version)
        end

        ensure_owner_membership_active!(ws.id, req.comma_user_id, now)
        updated

      nil ->
        id = "wsp_" <> Base.url_encode64(SystemsRuntime.Proc.random_bytes(18), padding: false)
        tenant_id = req.org_salix_tenant_id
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
          org_slug: req.org_slug,
          org_icon_hash: req.org_icon_hash,
          org_status: req.org_status,
          org_model_policy: req.org_model_policy,
          org_role: req.org_role,
          org_projection_version: req.org_projection_version,
          org_role_version: req.org_projection_version,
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
            stale_reclaim?: false,
            notices: empty_suspend_notices()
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

          {guest_ids, notices} =
            if ws do
              suspend_workspace_records!(ws, req.org_id, req.binding_id, req.binding_version, now)
            else
              {[], empty_suspend_notices()}
            end

          %{
            workspace_id: ws_id,
            guest_collaborator_ids: guest_ids,
            stale_reclaim?: false,
            notices: notices
          }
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
          %{
            workspace_id: old_ws.id,
            guest_collaborator_ids: [],
            stale_reclaim?: true,
            notices: empty_suspend_notices()
          }

        %Workspace{} = old_ws ->
          {guest_ids, notices} =
            suspend_workspace_records!(
              old_ws,
              req.org_id,
              req.binding_id,
              req.binding_version,
              now
            )

          %{
            workspace_id: old_ws.id,
            guest_collaborator_ids: guest_ids,
            stale_reclaim?: true,
            notices: notices
          }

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

    # Revoke ONLY invited/active grants in this org involving this member (never
    # touch B <-> C grants, and preserve `blocked` rows across suspension/reactivation).
    {_revoked_count, revoked_grantees} =
      from(g in TaskRequestGrant,
        where:
          g.org_id == ^org_id and
            (g.workspace_id == ^ws.id or g.grantee_user_id == ^owner_user_id) and
            g.status in ["invited", "active"],
        select: g.grantee_user_id
      )
      |> Repo.update_all(set: [status: "revoked", revoked_at: now, updated_at: now])

    # Decline pending org Task Requests to or from this suspended workspace/member.
    {_declined_count, declined_requests} =
      from(r in TaskRequest,
        where:
          r.org_id == ^org_id and r.status == "pending" and
            (r.workspace_id == ^ws.id or r.sender_user_id == ^owner_user_id),
        select: {r.workspace_id, r.sender_user_id}
      )
      |> Repo.update_all(set: [status: "declined", decided_at: now, updated_at: now])

    hosted_collab_user_ids =
      Repo.all(
        from(c in TaskCollaborator,
          where:
            c.workspace_id == ^ws.id and c.status in ["invited", "active"] and
              not is_nil(c.user_id),
          distinct: true,
          select: c.user_id
        )
      )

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

    notices = %{
      incoming_ws_ids:
        ([ws.id | Enum.map(declined_requests, &elem(&1, 0))]
         |> Enum.filter(&is_binary/1)
         |> Enum.uniq()),
      sent_user_ids:
        ((revoked_grantees ++ Enum.map(declined_requests, &elem(&1, 1)))
         |> Enum.filter(&is_binary/1)
         |> Enum.uniq()),
      collab_user_ids:
        ((removed_member_user_ids ++ hosted_collab_user_ids)
         |> Enum.filter(&is_binary/1)
         |> Enum.uniq())
    }

    {collab_rows, notices}
  end

  defp empty_suspend_notices,
    do: %{incoming_ws_ids: [], sent_user_ids: [], collab_user_ids: []}

  defp broadcast_suspend_notices(org_id, notices) do
    Enum.each(notices.incoming_ws_ids, &TaskRequests.broadcast_incoming_changed/1)
    Enum.each(notices.sent_user_ids, &TaskRequests.broadcast_sent_changed(&1, org_id))
    Enum.each(notices.collab_user_ids, &Collaborations.broadcast_changed/1)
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
    org_salix_tenant_id = fetch_str(params, :org_salix_tenant_id)
    bft_user_id = fetch_str(params, :bft_user_id)
    comma_user_id = fetch_str(params, :comma_user_id)
    binding_id = fetch_str(params, :binding_id)
    binding_version = fetch_pos_int(params, :binding_version)

    if Enum.all?([org_id, org_name, bft_user_id, comma_user_id, binding_id], &is_binary/1) and
         Ids.valid_tenant_id?(org_salix_tenant_id) and is_integer(binding_version) do
      {:ok,
       %{
         org_id: org_id,
         org_name: org_name,
         org_salix_tenant_id: org_salix_tenant_id,
         bft_user_id: bft_user_id,
         comma_user_id: comma_user_id,
         binding_id: binding_id,
         binding_version: binding_version,
         cap_credits: Map.get(params, :cap_credits, Map.get(params, "cap_credits")),
         actor_user_id: fetch_str(params, :actor_user_id),
         # A provision from a CFT release without the projection carries
         # version 0 and changes only a workspace that never got a projection.
         org_projection_version: fetch_non_neg_int(params, :org_projection_version) || 0,
         org_slug: fetch_str(params, :org_slug),
         org_icon_hash: fetch_str(params, :org_icon_hash),
         org_status: fetch_str(params, :org_status),
         org_model_policy: fetch_map(params, :org_model_policy),
         org_role: fetch_str(params, :org_role)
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

  defp fetch_non_neg_int(params, key) do
    case Map.get(params, key, Map.get(params, Atom.to_string(key))) do
      n when is_integer(n) and n >= 0 -> n
      _ -> nil
    end
  end

  defp fetch_map(params, key) do
    case Map.get(params, key, Map.get(params, Atom.to_string(key))) do
      %{} = map -> map
      _ -> nil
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
