defmodule BridgeForTeams.TeamWorkspaceProjection do
  @moduledoc """
  Versioned Org -> Team Comma Workspace projection.

  CFT owns `Organization` and `OrgMembership`. Each member's Team Comma
  Workspace (`comma_workspaces`, `kind: "team"`) keeps a read-only copy of the
  organization fields and of that member's org role, for display in the Comma
  clients. This module sends that copy to
  `Comma.TeamWorkspaces.apply_org_projection/1`.

  Ordering: `organizations.team_projection_version` increases by 1 in the same
  transaction as each projected change (`Orgs.update_org/3` on a field in
  `projected_org_fields/0`, `Memberships.put_org_member/4` on a role change).
  The same transaction enqueues a `reconcile_outbox` row (op
  `"team_workspace_projection"`). `BridgeForTeams.Salix.Reconciler` applies the
  row with `perform/1`, which reads the current state and version in one SQL
  statement and sends them. Comma applies a snapshot only when its version is
  higher than the stored watermark, so late, retried or out-of-order rows never
  roll back a newer value.

  The icon is never sent: the projection holds only `icon_hash`, a SHA-256 cache
  key of the stored icon data URL that changes when the icon changes. It is no
  integrity or security check.

  `org_role` in the projection is for UI display only. CFT authorizes every
  organization management write against `OrgMembership` (`Memberships`).
  """

  require Logger

  import Ecto.Query

  alias BridgeForTeams.{Outbox, Repo}
  alias BridgeForTeams.Ports.CommaTeamWorkspace
  alias BridgeForTeams.Schema.{Organization, OrgMemberCommaBinding, OrgMembership}

  @aggregate "team_workspace_projection"
  @op "team_workspace_projection"
  @projected_org_fields [
    :name,
    :slug,
    :icon,
    :status,
    :allowed_models,
    :default_router_model,
    :default_task_model
  ]

  @doc "The `Organization` fields that Team Comma Workspaces project."
  @spec projected_org_fields() :: [atom()]
  def projected_org_fields, do: @projected_org_fields

  @doc """
  Call inside the `Orgs.update_org/3` transaction. When a projected field
  changed, advances the version and enqueues an org projection row.
  Returns the updated organization with its current version.
  """
  @spec after_org_update(Organization.t(), Organization.t()) ::
          {:ok, Organization.t()} | {:error, term()}
  def after_org_update(%Organization{} = old, %Organization{} = updated) do
    if Enum.any?(@projected_org_fields, &(Map.get(old, &1) != Map.get(updated, &1))) do
      version = bump_version!(updated.id)

      with :ok <- maybe_enqueue(updated.id, %{"scope" => "org", "org_id" => updated.id}) do
        {:ok, %{updated | team_projection_version: version}}
      end
    else
      {:ok, updated}
    end
  end

  @doc """
  Call inside the `Memberships.put_org_member/4` transaction. When an existing
  member's role changed, advances the version and enqueues a member role row.
  """
  @spec after_member_role_change(OrgMembership.t() | nil, OrgMembership.t()) ::
          :ok | {:error, term()}
  def after_member_role_change(%OrgMembership{role: role}, %OrgMembership{role: role}), do: :ok

  def after_member_role_change(%OrgMembership{}, %OrgMembership{} = membership) do
    _version = bump_version!(membership.org_id)

    maybe_enqueue(
      membership.org_id,
      %{
        "scope" => "member",
        "org_id" => membership.org_id,
        "bft_user_id" => membership.user_id
      },
      membership.user_id
    )
  end

  # A new member has no Team Comma Workspace yet: provisioning carries the role.
  def after_member_role_change(nil, %OrgMembership{}), do: :ok

  @doc """
  The projection fields that `provision_member_workspace` carries, so a newly
  provisioned or reactivated workspace starts from the current snapshot.
  """
  @spec provision_fields(Organization.t(), String.t()) :: map()
  def provision_fields(%Organization{} = org, bft_user_id) when is_binary(bft_user_id) do
    snapshot = org_snapshot(org)

    role =
      Repo.one(
        from(m in OrgMembership,
          where: m.org_id == ^org.id and m.user_id == ^bft_user_id,
          select: m.role
        )
      )

    %{
      org_projection_version: org.team_projection_version || 0,
      org_slug: snapshot["slug"],
      org_icon_hash: snapshot["icon_hash"],
      org_status: snapshot["status"],
      org_model_policy: snapshot["model_policy"],
      org_role: role
    }
  end

  @doc """
  Re-sends the projection of every organization that has a Team Comma
  Workspace binding: for each one, in its own transaction, advances the
  version and enqueues one org row and one member row per bound member.
  Run once after the release that adds the projection, for workspaces
  provisioned before it. Safe to run again: each row sends the then-current
  state, so a repeat run only rewrites the same values.
  """
  @spec enqueue_backfill() :: %{orgs: non_neg_integer(), member_rows: non_neg_integer()}
  def enqueue_backfill do
    from(b in OrgMemberCommaBinding, distinct: true, select: b.org_id)
    |> Repo.all()
    |> Enum.reduce(%{orgs: 0, member_rows: 0}, fn org_id, acc ->
      case Repo.transaction(fn -> backfill_org(org_id) end) do
        {:ok, nil} ->
          acc

        {:ok, members} ->
          %{orgs: acc.orgs + 1, member_rows: acc.member_rows + members}

        {:error, reason} ->
          raise "team workspace projection backfill failed: #{inspect(reason)}"
      end
    end)
  end

  defp backfill_org(org_id) do
    if Repo.exists?(from(o in Organization, where: o.id == ^org_id)) do
      _version = bump_version!(org_id)
      {:ok, _} = Outbox.enqueue(@aggregate, org_id, @op, %{"scope" => "org", "org_id" => org_id})

      from(b in OrgMemberCommaBinding,
        where: b.org_id == ^org_id,
        distinct: true,
        select: b.user_id
      )
      |> Repo.all()
      |> Enum.map(fn user_id ->
        {:ok, _} =
          Outbox.enqueue(@aggregate, org_id, @op, %{
            "scope" => "member",
            "org_id" => org_id,
            "bft_user_id" => user_id
          })
      end)
      |> length()
    end
  end

  @doc """
  Applies one outbox row (`BridgeForTeams.Salix.Reconciler`). Reads the current
  state and version, then sends them to Comma. Comma failures are transient so
  the row stays pending; an organization that no longer exists has nothing to
  project.
  """
  @spec perform(map()) :: {:ok, term()} | {:error, term()}
  def perform(%{} = payload) do
    payload = Map.new(payload, fn {k, v} -> {to_string(k), v} end)

    case {fetch(payload, "scope"), fetch(payload, "org_id"), fetch(payload, "bft_user_id")} do
      {"org", org_id, _} when is_binary(org_id) ->
        case Repo.get(Organization, org_id) do
          nil ->
            {:ok, :org_not_found}

          %Organization{} = org ->
            send_projection(%{
              org_id: org.id,
              version: org.team_projection_version || 0,
              org: org_snapshot(org)
            })
        end

      {"member", org_id, bft_user_id} when is_binary(org_id) and is_binary(bft_user_id) ->
        # One statement, so the role and the version are one consistent pair.
        case Repo.one(
               from(o in Organization,
                 left_join: m in OrgMembership,
                 on: m.org_id == o.id and m.user_id == ^bft_user_id,
                 where: o.id == ^org_id,
                 select: {o.team_projection_version, m.role}
               )
             ) do
          nil ->
            {:ok, :org_not_found}

          {version, role} ->
            send_projection(%{
              org_id: org_id,
              version: version || 0,
              member: %{"bft_user_id" => bft_user_id, "role" => role}
            })
        end

      _invalid ->
        {:error, :invalid_team_workspace_projection}
    end
  end

  @doc """
  Best-effort immediate settlement of pending org projection rows for `org_id`
  after a committed org write, so an immediate workspace list read sees the new
  org name, slug, icon hash, and model policy without waiting for the periodic
  reconciler tick. A transient failure leaves the outbox row pending for
  `BridgeForTeams.Salix.Reconciler`.
  """
  @spec settle_org(String.t()) :: :ok
  def settle_org(org_id) when is_binary(org_id) and org_id != "" do
    case BridgeForTeams.Salix.Reconciler.settle_aggregate(@aggregate, org_id) do
      {:ok, _count} ->
        :ok

      other ->
        Logger.warning("settle_org #{org_id} returned #{inspect(other)}")
        :ok
    end
  rescue
    error ->
      Logger.warning("settle_org #{org_id} raised: #{Exception.message(error)}")
      :ok
  catch
    kind, reason ->
      Logger.warning("settle_org #{org_id} caught: #{inspect({kind, reason})}")
      :ok
  end

  def settle_org(_org_id), do: :ok

  @doc "The org-level snapshot (no icon bytes)."
  @spec org_snapshot(Organization.t()) :: map()
  def org_snapshot(%Organization{} = org) do
    %{
      "name" => org.name,
      "slug" => org.slug,
      "icon_hash" => icon_hash(org.icon),
      "status" => org.status,
      "model_policy" => %{
        "allowed_models" => org.allowed_models || [],
        "default_router_model" => org.default_router_model,
        "default_task_model" => org.default_task_model
      }
    }
  end

  @doc "SHA-256 cache key (lowercase hex) of an icon data URL, or nil."
  @spec icon_hash(String.t() | nil) :: String.t() | nil
  def icon_hash(icon) when is_binary(icon) and icon != "",
    do: :crypto.hash(:sha256, icon) |> Base.encode16(case: :lower)

  def icon_hash(_icon), do: nil

  defp send_projection(params) do
    result =
      try do
        CommaTeamWorkspace.impl().apply_org_projection(params)
      rescue
        e -> {:error, {:comma_exception, e.__struct__}}
      catch
        kind, reason -> {:error, {:comma_exit, {kind, reason}}}
      end

    case result do
      {:ok, _} = ok -> ok
      {:error, :invalid_org_projection} = error -> error
      {:error, reason} -> {:error, {:transient, reason}}
      other -> {:error, {:transient, {:unexpected_projection_result, other}}}
    end
  end

  defp bump_version!(org_id) do
    {1, [version]} =
      from(o in Organization,
        where: o.id == ^org_id,
        select: o.team_projection_version
      )
      |> Repo.update_all(inc: [team_projection_version: 1])

    version
  end

  # Enqueue only when a Team Comma Workspace can exist for the scope. A binding
  # created later provisions with the then-current snapshot.
  defp maybe_enqueue(org_id, payload, user_id \\ nil) do
    query = from(b in OrgMemberCommaBinding, where: b.org_id == ^org_id)
    query = if user_id, do: from(b in query, where: b.user_id == ^user_id), else: query

    if Repo.exists?(query) do
      case Outbox.enqueue(@aggregate, org_id, @op, payload) do
        {:ok, _row} -> :ok
        {:error, reason} -> {:error, reason}
      end
    else
      :ok
    end
  end

  defp fetch(map, key) do
    case Map.get(map, key) do
      value when is_binary(value) and value != "" -> value
      _ -> nil
    end
  end
end
