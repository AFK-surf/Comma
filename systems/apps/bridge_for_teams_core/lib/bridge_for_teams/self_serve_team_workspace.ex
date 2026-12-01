defmodule BridgeForTeams.SelfServeTeamWorkspace do
  @moduledoc """
  A signed-in Comma user creates a self-serve Organization and their own Team
  Comma Workspace in it (`create_team_workspace/2`), and the sole-owner check
  that blocks Comma account deletion (`sole_owner_orgs_for_comma_user/1`).

  Creation is a resumable saga over durable rows, not a compensating delete:

    1. Reserve, in one BFT transaction under a per-creator advisory lock:
       `Orgs.create_org/2` (`billing_tier: :self_serve`, so no
       `bridge_platform_unlimited` grant and a zero balance), the creator's
       `owner` Membership, and an `OrgMemberCommaBinding` that starts in
       `provisioning`. The creator asked for the Organization, so the binding
       needs no consent step.
    2. Provision through `TeamWorkspaceBridge.accept_member_binding/1`, the
       idempotent and crash-safe path of an accepted invitation: it ensures the
       zero-balance pool, calls `CommaTeamWorkspace.provision_member_workspace/1`
       under `bft:provision:<binding>:v<version>`, sets the member cap, and
       activates the binding.
    3. Record `team_workspace.self_serve_created` once.

  The Organization id is derived from `(comma_user_id, idempotency_key)`, so a
  retry or a concurrent request with the same key finds the same Organization
  and resumes it instead of creating a second one.

  When provisioning fails, the reserved rows stay and the request fails
  retryably. Deleting them instead is not safe: the provision call may have
  committed in Comma before the reply was lost, and a create-tenant outbox row
  may already have reached Salix. A retry resumes the same rows. A slug of
  the creator's own unfinished self-serve Organization (no active Team
  Workspace yet) resumes that Organization under any key and gives it the
  requested name, so a failed attempt never keeps a slug from the creator who
  chose it. The slug of an active Organization is taken, as for anyone else.
  """

  import Ecto.Query
  require Logger

  alias BridgeForTeams.{
    OrgSlug,
    Orgs,
    RateLimit,
    Repo,
    TeamWorkspaceAdminAuth,
    TeamWorkspaceBridge
  }

  alias BridgeForTeams.Schema.{AuditLog, Organization, OrgMemberCommaBinding, OrgMembership, User}

  @audit_action "team_workspace.self_serve_created"
  @default_max_orgs_per_owner 5
  # Per Comma user: a few retries in a row, then about one creation a minute.
  @default_rate_limit [burst: 10, rate: 1 / 60]
  @idempotency_key_format ~r/\A[A-Za-z0-9._:\-]{8,128}\z/
  @unfinished_statuses ~w(pending_acceptance provisioning)
  @resumable_statuses ["active" | @unfinished_statuses]
  @sole_owner_page 50

  @type create_error ::
          :invalid_params
          | :invalid_name
          | :invalid_slug
          | :reserved_slug
          | :slug_taken
          | :invalid_idempotency_key
          | :idempotency_key_conflict
          | :self_serve_org_limit_reached
          | :rate_limited
          | :rate_limiter_unavailable
          | :team_workspace_provisioning_failed
          | TeamWorkspaceAdminAuth.denial()

  @doc """
  Create (or resume) the self-serve Organization and Team Comma Workspace of
  `principal` (`t:BridgeForTeams.TeamWorkspaceAdminAuth.principal/0`).

  `params`: `name` (required), `slug` (optional; generated from the name when
  blank), `idempotency_key` (required, 8-128 of `A-Za-z0-9._:-`). Returns plain
  data that is safe over `:erpc`.
  """
  @spec create_team_workspace(map(), map()) :: {:ok, map()} | {:error, create_error()}
  def create_team_workspace(principal, params) when is_map(principal) and is_map(params) do
    with {:ok, req} <- normalize_params(params),
         {:ok, user} <- bft_user(principal),
         :ok <- rate_limit(principal.comma_user_id),
         {:ok, org, binding} <- reserve(user, principal, req) do
      provision(principal, org, binding)
    end
  end

  def create_team_workspace(_principal, _params), do: {:error, :invalid_params}

  @doc """
  Organizations where `comma_user_id`, through an `active` binding, holds the
  only `owner` Membership of an active BFT user. At most #{@sole_owner_page}
  rows, ordered by name: enough to name them to the user.
  """
  @spec sole_owner_orgs_for_comma_user(String.t()) ::
          {:ok, [%{org_id: String.t(), org_name: String.t(), org_slug: String.t()}]}
          | {:error, :invalid_params}
  def sole_owner_orgs_for_comma_user(comma_user_id)
      when is_binary(comma_user_id) and comma_user_id != "" do
    other_owner =
      from(om in OrgMembership,
        join: u in User,
        on: u.id == om.user_id,
        where:
          om.org_id == parent_as(:binding).org_id and om.user_id != parent_as(:binding).user_id and
            om.role == "owner" and u.status == "active",
        select: 1
      )

    orgs =
      from(b in OrgMemberCommaBinding,
        as: :binding,
        join: o in Organization,
        on: o.id == b.org_id,
        join: m in OrgMembership,
        on: m.org_id == b.org_id and m.user_id == b.user_id,
        where:
          b.comma_user_id == ^comma_user_id and b.status == "active" and m.role == "owner" and
            not exists(subquery(other_owner)),
        order_by: [asc: o.name, asc: o.id],
        limit: @sole_owner_page,
        select: %{org_id: o.id, org_name: o.name, org_slug: o.slug}
      )
      |> Repo.all()

    {:ok, orgs}
  end

  def sole_owner_orgs_for_comma_user(_comma_user_id), do: {:error, :invalid_params}

  # ---- input ----

  defp normalize_params(params) do
    with {:ok, name} <- normalize_name(param(params, :name)),
         {:ok, slug} <- normalize_slug(param(params, :slug)),
         {:ok, key} <- normalize_key(param(params, :idempotency_key)) do
      {:ok, %{name: name, slug: slug, idempotency_key: key}}
    end
  end

  defp param(params, key), do: Map.get(params, key, Map.get(params, Atom.to_string(key)))

  defp normalize_name(name) when is_binary(name) do
    name = String.trim(name)
    if OrgSlug.validate_name(name) == :ok, do: {:ok, name}, else: {:error, :invalid_name}
  end

  defp normalize_name(_name), do: {:error, :invalid_name}

  defp normalize_slug(nil), do: {:ok, :auto}

  defp normalize_slug(slug) when is_binary(slug) do
    case OrgSlug.normalize(slug) do
      "" ->
        {:ok, :auto}

      normalized ->
        case OrgSlug.validate(normalized) do
          :ok -> {:ok, normalized}
          {:error, :reserved} -> {:error, :reserved_slug}
          {:error, :invalid_format} -> {:error, :invalid_slug}
        end
    end
  end

  defp normalize_slug(_slug), do: {:error, :invalid_slug}

  defp normalize_key(key) when is_binary(key) do
    if Regex.match?(@idempotency_key_format, key),
      do: {:ok, key},
      else: {:error, :invalid_idempotency_key}
  end

  defp normalize_key(_key), do: {:error, :invalid_idempotency_key}

  defp bft_user(principal) do
    case TeamWorkspaceAdminAuth.find_or_create_bft_user_for_comma_user(principal) do
      {:ok, %User{} = user} -> {:ok, user}
      {:error, %Ecto.Changeset{}} -> {:error, :invalid_principal}
      {:error, reason} -> {:error, reason}
    end
  end

  defp rate_limit(comma_user_id) do
    opts =
      SystemsRuntime.get_env(
        :bridge_for_teams_core,
        :self_serve_create_rate_limit,
        @default_rate_limit
      )

    case RateLimit.hit({:self_serve_org_create, comma_user_id}, 1, opts) do
      {:ok, _remaining} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  # ---- step 1: reserve ----

  # The id is a version-8 UUID of the creator and key: the same request always
  # names the same Organization row.
  @doc false
  @spec org_id_for(String.t(), String.t()) :: Ecto.UUID.t()
  def org_id_for(comma_user_id, idempotency_key) do
    <<a::48, _::4, b::12, _::2, c::62, _::binary>> =
      :crypto.hash(
        :sha256,
        "bft:self-serve-org:v1:" <> comma_user_id <> <<0>> <> idempotency_key
      )

    Ecto.UUID.load!(<<a::48, 8::4, b::12, 2::2, c::62>>)
  end

  defp reserve(%User{} = user, principal, req) do
    org_id = org_id_for(principal.comma_user_id, req.idempotency_key)

    candidates =
      case req.slug do
        :auto -> OrgSlug.candidates(req.name, org_id)
        slug -> [slug]
      end

    # One transaction per slug candidate: a unique violation aborts it.
    Enum.reduce_while(candidates, {:error, :slug_taken}, fn slug, _acc ->
      case Repo.transaction(fn -> reserve_locked(user, principal, req, org_id, slug) end) do
        {:ok, {org, binding}} ->
          {:halt, {:ok, org, binding}}

        {:error, :slug_taken} when req.slug == :auto ->
          {:cont, {:error, :slug_taken}}

        {:error, reason} ->
          {:halt, {:error, reason}}
      end
    end)
  end

  defp reserve_locked(user, principal, req, org_id, slug) do
    # Serializes one creator's requests: the same-key check, the own-slug
    # check, and the per-owner limit read the rows the other request writes.
    Repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", [
      "bft:self-serve-org-create:" <> user.id
    ])

    cond do
      org = Repo.get(Organization, org_id) ->
        resume(org, user, principal)

      owned = owned_by_slug(user, principal, slug) ->
        resume_by_slug(owned, req)

      true ->
        with :ok <- check_owner_limit(user.id) do
          create(user, principal, req, org_id, slug)
        else
          {:error, reason} -> Repo.rollback(reason)
        end
    end
  end

  defp resume(%Organization{} = org, user, principal) do
    binding = Repo.get_by(OrgMemberCommaBinding, org_id: org.id, user_id: user.id)

    case binding do
      %OrgMemberCommaBinding{comma_user_id: comma_user_id, status: status}
      when comma_user_id == principal.comma_user_id and
             status in @resumable_statuses ->
        {org, binding}

      _other ->
        # The key's Organization exists but is no longer this creator's
        # unfinished or active Team Workspace (for example, it was unbound).
        Repo.rollback(:idempotency_key_conflict)
    end
  end

  # The creator's own unfinished self-serve Organization with this slug. An
  # active one is never resumed under another key: its slug is taken.
  defp owned_by_slug(user, principal, slug) do
    from(o in Organization,
      join: b in OrgMemberCommaBinding,
      on: b.org_id == o.id and b.user_id == ^user.id,
      join: m in OrgMembership,
      on: m.org_id == o.id and m.user_id == ^user.id,
      where:
        o.slug == ^slug and m.role == "owner" and
          b.comma_user_id == ^principal.comma_user_id and
          b.status in @unfinished_statuses and
          o.billing_account_id == fragment("'ba_teams_' || ?::text", o.id),
      select: {o, b}
    )
    |> Repo.one()
  end

  # An unfinished Organization has no active Team Workspace yet, so it can
  # take the requested name.
  defp resume_by_slug({%Organization{} = org, %OrgMemberCommaBinding{} = binding}, req) do
    if org.name != req.name do
      # `Orgs.update_org/3` also advances the Team Workspace projection, for a
      # Comma Workspace that a lost provision reply may already have made.
      case Orgs.update_org(org, %{name: req.name}) do
        {:ok, org} -> {org, binding}
        {:error, %Ecto.Changeset{} = cs} -> Repo.rollback(changeset_reason(cs))
      end
    else
      {org, binding}
    end
  end

  defp check_owner_limit(user_id) do
    max =
      SystemsRuntime.get_env(
        :bridge_for_teams_core,
        :self_serve_max_orgs_per_owner,
        @default_max_orgs_per_owner
      )

    owned =
      from(o in Organization,
        join: m in OrgMembership,
        on: m.org_id == o.id,
        where:
          m.user_id == ^user_id and m.role == "owner" and
            o.billing_account_id == fragment("'ba_teams_' || ?::text", o.id),
        select: count(o.id)
      )
      |> Repo.one()

    if owned < max, do: :ok, else: {:error, :self_serve_org_limit_reached}
  end

  defp create(user, principal, req, org_id, slug) do
    now = SystemsClock.utc_now()

    with {:ok, org} <-
           Orgs.create_org(%{name: req.name, slug: slug},
             billing_tier: :self_serve,
             id: org_id
           ),
         {:ok, _membership} <-
           %OrgMembership{}
           |> OrgMembership.changeset(%{org_id: org.id, user_id: user.id, role: "owner"})
           |> Repo.insert(),
         {:ok, binding} <-
           %OrgMemberCommaBinding{}
           |> OrgMemberCommaBinding.changeset(%{
             org_id: org.id,
             user_id: user.id,
             comma_email: principal.email,
             comma_user_id: principal.comma_user_id,
             binding_version: 1,
             status: "provisioning",
             bound_by_user_id: user.id,
             bound_at: now,
             accepted_at: now
           })
           |> Repo.insert() do
      {org, binding}
    else
      {:error, %Ecto.Changeset{} = cs} -> Repo.rollback(changeset_reason(cs))
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp changeset_reason(%Ecto.Changeset{errors: errors}) do
    slug_opts =
      case errors[:slug] do
        {_message, opts} when is_list(opts) -> opts
        _none -> nil
      end

    cond do
      slug_opts && slug_opts[:constraint] == :unique -> :slug_taken
      slug_opts && slug_opts[:validation] == :reserved -> :reserved_slug
      slug_opts -> :invalid_slug
      Keyword.has_key?(errors, :name) -> :invalid_name
      true -> :invalid_params
    end
  end

  # ---- steps 2 and 3: provision and record ----

  defp provision(principal, org, binding) do
    case TeamWorkspaceBridge.accept_member_binding(%{
           comma_user_id: principal.comma_user_id,
           binding_id: binding.id,
           binding_version: binding.binding_version
         }) do
      {:ok, %{binding: active, workspace: workspace}} ->
        record_created(principal, org)
        {:ok, dto(org, active, workspace)}

      {:error, reason} ->
        Logger.warning(
          "self-serve team workspace provisioning pending org_id=#{org.id} reason=#{inspect(reason)}"
        )

        {:error, :team_workspace_provisioning_failed}
    end
  end

  # Once per Organization: a resumed request after a lost reply does not add
  # a second row.
  defp record_created(principal, %Organization{} = org) do
    recorded? =
      Repo.exists?(from(a in AuditLog, where: a.org_id == ^org.id and a.action == @audit_action))

    with false <- recorded?,
         {:ok, ctx} <- TeamWorkspaceAdminAuth.resolve_member_context(principal, %{org_id: org.id}) do
      _ =
        TeamWorkspaceAdminAuth.record_audit(ctx, %{
          action: @audit_action,
          resource_type: "organization",
          resource_id: org.id,
          resource_label: org.name,
          metadata: %{"org_slug" => org.slug, "billing_tier" => "self_serve"}
        })
    end

    :ok
  end

  defp dto(%Organization{} = org, active, workspace) do
    %{
      org_id: org.id,
      org_name: org.name,
      org_slug: org.slug,
      billing_tier: "self_serve",
      role: "owner",
      binding_id: active.binding_id,
      binding_version: active.binding_version,
      workspace_id: active.team_workspace_id,
      workspace: workspace
    }
  end
end
