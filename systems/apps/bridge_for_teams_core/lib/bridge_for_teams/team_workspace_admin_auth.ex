defmodule BridgeForTeams.TeamWorkspaceAdminAuth do
  @moduledoc """
  Live organization authorization for a Comma user who acts through a Team
  Comma Workspace (`comma_client` app requests and `comma_agent` tool calls).

  Every decision reads the current rows. Nothing here caches a role:

    1. The Comma principal must be a registered, active Comma account with a
       verified email. Comma builds the principal on its server from the
       authenticated account; a guest or unverified account is refused.
    2. An `"active"` `OrgMemberCommaBinding` must lock that exact
       `comma_user_id` in the requested org (and Team Workspace, when given).
    3. The bound BFT `User` must be active, and the live `OrgMembership` row
       gives the role. A client-supplied or Comma-side snapshot role is never
       read.
    4. The role must reach the capability's minimum role. The cross-Swarm
       capabilities `:read_swarm_usage` and `:manage_swarm_models`
       (`BridgeForTeams.TeamWorkspaceAdminSwarms`) need `owner`; the others
       need `admin` or `member`.

  `run_org_action/5` repeats the decision inside one transaction and holds
  `FOR SHARE` locks on the binding and membership rows until the action
  commits, so a concurrent demotion, removal, or binding revocation waits for
  the action instead of racing it.

  Audit rows go through `BridgeForTeams.Observability` with the BFT user as
  actor. `audit_opts/1` feeds the existing `Memberships` / `Orgs` write
  pipelines; `record_audit/2` writes a custom action. Both always stamp
  `source`, `comma_user_id`, `workspace_id`, and `binding_id` from the
  context, so a caller cannot relabel the source.
  """

  import Ecto.Query

  alias BridgeForTeams.{Accounts, Observability, Repo}
  alias BridgeForTeams.Schema.{Organization, OrgMemberCommaBinding, OrgMembership, User}

  @sources ~w(comma_client comma_agent)
  @role_rank %{"member" => 1, "admin" => 2, "owner" => 3}

  @capability_roles %{
    read_org: "member",
    leave_org: "member",
    update_org: "admin",
    manage_members: "admin",
    manage_seats: "admin",
    manage_models: "admin",
    manage_tenant_config: "admin",
    read_swarm_usage: "owner",
    manage_swarm_models: "owner"
  }
  @capability_names Map.new(@capability_roles, fn {cap, _role} -> {Atom.to_string(cap), cap} end)

  @typedoc "Server-built Comma account facts. Never taken from a request body."
  @type principal :: %{
          required(:comma_user_id) => String.t(),
          required(:kind) => String.t(),
          required(:email) => String.t(),
          required(:email_verified) => boolean(),
          required(:status) => String.t(),
          required(:source) => String.t(),
          optional(:name) => String.t() | nil
        }

  @typedoc "Which org the action targets: an org id, a Team Workspace id, or both (must agree)."
  @type org_ref :: %{optional(:org_id) => String.t(), optional(:workspace_id) => String.t()}

  @type capability ::
          :read_org
          | :leave_org
          | :update_org
          | :manage_members
          | :manage_seats
          | :manage_models
          | :manage_tenant_config
          | :read_swarm_usage
          | :manage_swarm_models

  @type context :: %{
          org: Organization.t(),
          bft_user: User.t(),
          membership: OrgMembership.t(),
          binding: OrgMemberCommaBinding.t(),
          role: String.t(),
          capability: capability() | nil,
          source: String.t(),
          comma_user_id: String.t(),
          workspace_id: String.t(),
          audit_actor: map()
        }

  @type denial ::
          :invalid_principal
          | :invalid_source
          | :guest_not_allowed
          | :unverified_email
          | :inactive_account
          | :invalid_org_ref
          | :invalid_capability
          | :not_bound
          | :inactive_bft_user
          | :not_member
          | :insufficient_role

  @doc "Capabilities and the minimum org role each one needs."
  @spec capability_roles() :: %{capability() => String.t()}
  def capability_roles, do: @capability_roles

  @doc "Accepted values of `principal.source`."
  @spec sources() :: [String.t()]
  def sources, do: @sources

  @doc """
  Resolve the live org context of `principal` for `org_ref`. No role check.

  Options: `:request_id` (stamped on audit rows), `:lock` (`FOR SHARE` on the
  binding and membership rows; only meaningful inside a transaction).
  """
  @spec resolve_member_context(principal(), org_ref(), keyword()) ::
          {:ok, context()} | {:error, denial()}
  def resolve_member_context(principal, org_ref, opts \\ []) do
    lock? = Keyword.get(opts, :lock, false)

    with {:ok, principal} <- verify_principal(principal),
         {:ok, scope} <- normalize_org_ref(org_ref),
         {:ok, binding} <- fetch_active_binding(principal.comma_user_id, scope, lock?),
         {:ok, org} <- fetch_org(binding.org_id),
         {:ok, user} <- fetch_active_user(binding.user_id),
         {:ok, membership} <- fetch_membership(org.id, user.id, lock?) do
      {:ok, build_context(principal, binding, org, user, membership, opts)}
    end
  end

  @doc """
  Resolve the live context and require the role that `capability` needs.

  A refusal for insufficient role on a write capability records a `denied`
  audit row in the org; a refused read (`:read_org`, `:read_swarm_usage`)
  records none. Other refusals record nothing in the org, because the caller
  has no proven standing there. A granted `:manage_tenant_config`
  records an `ok` row with `opts[:operation]`: the write it authorizes runs
  in Comma and Salix, not here.
  """
  @spec authorize_org_action(principal(), org_ref(), capability() | String.t(), keyword()) ::
          {:ok, context()} | {:error, denial()}
  def authorize_org_action(principal, org_ref, capability, opts \\ []) do
    case decide(principal, org_ref, capability, opts) do
      {:ok, %{capability: :manage_tenant_config} = ctx} ->
        record_tenant_config_write(ctx, Keyword.get(opts, :operation))
        {:ok, ctx}

      {:ok, ctx} ->
        {:ok, ctx}

      {:denied, ctx, cap} ->
        record_denied(ctx, cap, Keyword.get(opts, :operation))
        {:error, :insufficient_role}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Authorize and run `fun.(context)` in one transaction that holds `FOR SHARE`
  locks on the binding and membership rows. `fun` returns `{:ok, value}` or
  `{:error, reason}`; an error rolls the whole action back.

  With `lock_org: true` the transaction first takes the `FOR UPDATE` lock on
  the target org row, the lock `Memberships` writes take before they touch a
  membership. Use it when `fun` changes memberships, so the lock order matches
  theirs.
  """
  @spec run_org_action(
          principal(),
          org_ref(),
          capability() | String.t(),
          (context() -> {:ok, term()} | {:error, term()}),
          keyword()
        ) :: {:ok, term()} | {:error, term()}
  def run_org_action(principal, org_ref, capability, fun, opts \\ [])
      when is_function(fun, 1) do
    locked_opts = Keyword.put(opts, :lock, true)

    Repo.transaction(fn ->
      if Keyword.get(opts, :lock_org, false), do: lock_bound_org(principal, org_ref)

      case decide(principal, org_ref, capability, locked_opts) do
        {:ok, ctx} ->
          case fun.(ctx) do
            {:ok, value} -> value
            {:error, reason} -> Repo.rollback(reason)
          end

        {:denied, ctx, cap} ->
          Repo.rollback({__MODULE__, :denied, ctx, cap})

        {:error, reason} ->
          Repo.rollback(reason)
      end
    end)
    |> case do
      {:error, {__MODULE__, :denied, ctx, cap}} ->
        record_denied(ctx, cap, Keyword.get(opts, :operation))
        {:error, :insufficient_role}

      other ->
        other
    end
  end

  @doc """
  Options for the audited `Memberships` / `Orgs` writes, e.g.
  `Memberships.put_org_member(org_id, user_id, role, audit_opts(ctx))`.
  """
  @spec audit_opts(context()) :: keyword()
  def audit_opts(%{audit_actor: actor} = ctx) do
    [
      actor_user_id: actor.actor_user_id,
      actor_label: actor.actor_label,
      request_id: actor.request_id,
      audit_metadata: audit_metadata(ctx)
    ]
  end

  @doc "Metadata every audit row of this context carries."
  @spec audit_metadata(context()) :: map()
  def audit_metadata(%{audit_actor: actor}) do
    %{
      "source" => actor.source,
      "comma_user_id" => actor.comma_user_id,
      "workspace_id" => actor.workspace_id,
      "binding_id" => actor.binding_id
    }
  end

  @doc """
  Record an audit row for a custom action in the context's org. `attrs` needs
  `:action` and `:resource_type`; actor, org, request id, and the context
  metadata come from `ctx` and override `attrs`.
  """
  @spec record_audit(context(), map()) :: {:ok, term()} | {:error, term()}
  def record_audit(%{org: org, audit_actor: actor} = ctx, attrs) when is_map(attrs) do
    metadata = Map.merge(Map.get(attrs, :metadata, %{}), audit_metadata(ctx))

    attrs
    |> Map.merge(%{
      org_id: org.id,
      actor_user_id: actor.actor_user_id,
      actor_label: actor.actor_label,
      request_id: actor.request_id,
      metadata: metadata
    })
    |> Map.put_new(:result, "ok")
    |> Observability.record_audit()
  end

  @doc """
  Find, or create once, the BFT `User` whose email is the principal's verified
  Comma email. Comma emails are verified at sign-in (OTP or OAuth), so the
  same address is the same person, as in OIDC just-in-time provisioning.
  Refuses a guest, unverified, or inactive Comma account, and an inactive BFT
  user.
  """
  @spec find_or_create_bft_user_for_comma_user(principal()) ::
          {:ok, User.t()} | {:error, denial() | Ecto.Changeset.t()}
  def find_or_create_bft_user_for_comma_user(principal) do
    with {:ok, principal} <- verify_principal(principal) do
      email = OrgMemberCommaBinding.normalize_email(principal.email)

      case Accounts.get_user_by_email(email) do
        {:ok, user} ->
          require_active_user(user)

        {:error, :not_found} ->
          case Accounts.create_user(%{email: email, name: principal.name}) do
            {:ok, user} ->
              {:ok, user}

            {:error, %Ecto.Changeset{} = changeset} ->
              # A concurrent call created the same email first.
              case Accounts.get_user_by_email(email) do
                {:ok, user} -> require_active_user(user)
                {:error, :not_found} -> {:error, changeset}
              end
          end
      end
    end
  end

  @doc "Plain-data view of a context, safe to return over `:erpc`."
  @spec context_dto(context()) :: map()
  def context_dto(%{} = ctx) do
    %{
      org_id: ctx.org.id,
      org_name: ctx.org.name,
      org_slug: ctx.org.slug,
      org_status: ctx.org.status,
      org_salix_tenant_id: ctx.org.salix_tenant_id,
      bft_user_id: ctx.bft_user.id,
      role: ctx.role,
      capability: ctx.capability,
      source: ctx.source,
      comma_user_id: ctx.comma_user_id,
      workspace_id: ctx.workspace_id,
      binding_id: ctx.binding.id,
      binding_version: ctx.binding.binding_version,
      audit_actor: ctx.audit_actor
    }
  end

  # ---- decision ----

  defp decide(principal, org_ref, capability, opts) do
    with {:ok, cap} <- normalize_capability(capability),
         {:ok, ctx} <- resolve_member_context(principal, org_ref, opts) do
      ctx = %{ctx | capability: cap}

      if role_reaches?(ctx.role, Map.fetch!(@capability_roles, cap)),
        do: {:ok, ctx},
        else: {:denied, ctx, cap}
    end
  end

  defp role_reaches?(role, required) do
    case {Map.get(@role_rank, role), Map.fetch!(@role_rank, required)} do
      {rank, min} when is_integer(rank) -> rank >= min
      _unknown_role -> false
    end
  end

  defp normalize_capability(cap) when is_map_key(@capability_roles, cap), do: {:ok, cap}

  defp normalize_capability(cap) when is_binary(cap) do
    case Map.fetch(@capability_names, cap) do
      {:ok, cap} -> {:ok, cap}
      :error -> {:error, :invalid_capability}
    end
  end

  defp normalize_capability(_cap), do: {:error, :invalid_capability}

  # ---- principal ----

  defp verify_principal(%{comma_user_id: id, source: source} = principal)
       when is_binary(id) and id != "" do
    cond do
      source not in @sources ->
        {:error, :invalid_source}

      Map.get(principal, :kind) != "registered" ->
        {:error, :guest_not_allowed}

      Map.get(principal, :email_verified) != true or not verified_address?(principal[:email]) ->
        {:error, :unverified_email}

      Map.get(principal, :status) != "active" ->
        {:error, :inactive_account}

      true ->
        {:ok,
         %{
           comma_user_id: id,
           source: source,
           email: principal.email,
           name: blank_to_nil(Map.get(principal, :name))
         }}
    end
  end

  defp verify_principal(_principal), do: {:error, :invalid_principal}

  # Guest placeholders use the reserved `.invalid` TLD (RFC 2606).
  defp verified_address?(email) do
    case OrgMemberCommaBinding.normalize_email(email) do
      nil ->
        false

      normalized ->
        String.contains?(normalized, "@") and not String.ends_with?(normalized, ".invalid")
    end
  end

  # ---- live rows ----

  defp normalize_org_ref(%{} = ref) do
    org_id = Map.get(ref, :org_id)
    workspace_id = Map.get(ref, :workspace_id)

    with {:ok, org_id} <- optional_uuid(org_id),
         {:ok, workspace_id} <- optional_text(workspace_id) do
      if is_nil(org_id) and is_nil(workspace_id),
        do: {:error, :invalid_org_ref},
        else: {:ok, %{org_id: org_id, workspace_id: workspace_id}}
    end
  end

  defp normalize_org_ref(_ref), do: {:error, :invalid_org_ref}

  defp optional_uuid(nil), do: {:ok, nil}

  defp optional_uuid(value) do
    case Ecto.UUID.cast(value) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> {:error, :invalid_org_ref}
    end
  end

  defp optional_text(nil), do: {:ok, nil}
  defp optional_text(value) when is_binary(value) and value != "", do: {:ok, value}
  defp optional_text(_value), do: {:error, :invalid_org_ref}

  defp fetch_active_binding(comma_user_id, scope, lock?) do
    from(b in OrgMemberCommaBinding,
      where:
        b.comma_user_id == ^comma_user_id and b.status == "active" and
          not is_nil(b.team_workspace_id),
      order_by: [asc: b.id],
      limit: 2
    )
    |> scope_binding(scope)
    |> maybe_lock(lock?)
    |> Repo.all()
    |> case do
      [binding] -> {:ok, binding}
      # Zero rows, or two orgs matched by workspace id alone: refuse.
      _none_or_ambiguous -> {:error, :not_bound}
    end
  end

  defp scope_binding(query, %{org_id: org_id, workspace_id: workspace_id}) do
    query
    |> then(&if(org_id, do: where(&1, [b], b.org_id == ^org_id), else: &1))
    |> then(&if(workspace_id, do: where(&1, [b], b.team_workspace_id == ^workspace_id), else: &1))
  end

  defp fetch_org(org_id) do
    case Repo.get(Organization, org_id) do
      %Organization{} = org -> {:ok, org}
      nil -> {:error, :not_bound}
    end
  end

  defp fetch_active_user(user_id) do
    case Repo.get(User, user_id) do
      %User{} = user -> require_active_user(user)
      nil -> {:error, :inactive_bft_user}
    end
  end

  defp require_active_user(%User{status: "active"} = user), do: {:ok, user}
  defp require_active_user(%User{}), do: {:error, :inactive_bft_user}

  defp fetch_membership(org_id, user_id, lock?) do
    from(m in OrgMembership, where: m.org_id == ^org_id and m.user_id == ^user_id)
    |> maybe_lock(lock?)
    |> Repo.one()
    |> case do
      %OrgMembership{} = membership -> {:ok, membership}
      nil -> {:error, :not_member}
    end
  end

  # Unlocked read to find the org; `decide/4` then re-reads everything under
  # its own locks. A refusal here locks nothing and `decide/4` refuses too.
  defp lock_bound_org(principal, org_ref) do
    with {:ok, principal} <- verify_principal(principal),
         {:ok, scope} <- normalize_org_ref(org_ref),
         {:ok, binding} <- fetch_active_binding(principal.comma_user_id, scope, false) do
      from(o in Organization, where: o.id == ^binding.org_id, select: o.id, lock: "FOR UPDATE")
      |> Repo.one()
    end

    :ok
  end

  defp maybe_lock(query, true), do: lock(query, "FOR SHARE")
  defp maybe_lock(query, _lock?), do: query

  # ---- context & audit ----

  defp build_context(principal, binding, org, user, membership, opts) do
    request_id =
      case Keyword.get(opts, :request_id) do
        id when is_binary(id) and id != "" -> id
        _ -> SystemsRuntime.Proc.uuid()
      end

    %{
      org: org,
      bft_user: user,
      membership: membership,
      binding: binding,
      role: membership.role,
      capability: nil,
      source: principal.source,
      comma_user_id: principal.comma_user_id,
      workspace_id: binding.team_workspace_id,
      audit_actor: %{
        actor_user_id: user.id,
        actor_label: blank_to_nil(user.email) || blank_to_nil(user.name) || user.id,
        source: principal.source,
        comma_user_id: principal.comma_user_id,
        workspace_id: binding.team_workspace_id,
        binding_id: binding.id,
        request_id: request_id
      }
    }
  end

  # `:manage_tenant_config` authorizes a Comma write that lands outside CFT, in
  # the org's Salix Tenant (an MCP or plugin definition, an OAuth provider
  # app). CFT does not run that write, so the authorization itself is the
  # audited fact, with the named operation.
  defp record_tenant_config_write(%{org: org, audit_actor: actor} = ctx, operation) do
    _ =
      Observability.record_write_attempt(%{
        org_id: org.id,
        actor_user_id: actor.actor_user_id,
        actor_label: actor.actor_label,
        action: "team_workspace.manage_tenant_config",
        resource_type: "organization",
        resource_id: org.id,
        resource_label: org.name,
        result: "ok",
        request_id: actor.request_id,
        metadata:
          Map.merge(audit_metadata(ctx), %{
            "capability" => "manage_tenant_config",
            "operation" => audit_operation(operation),
            "role" => ctx.role
          })
      })

    :ok
  end

  defp put_operation(metadata, cap, operation)
       when cap in [:manage_tenant_config, :manage_swarm_models],
       do: Map.put(metadata, "operation", audit_operation(operation))

  defp put_operation(metadata, _cap, _operation), do: metadata

  defp audit_operation(operation)
       when is_binary(operation) and operation != "" and byte_size(operation) <= 64,
       do: operation

  defp audit_operation(_operation), do: "unspecified"

  # A refused read changes nothing; a Router retrying it must not fill the
  # audit trail.
  defp record_denied(_ctx, cap, _operation) when cap in [:read_org, :read_swarm_usage],
    do: :ok

  defp record_denied(%{org: org, audit_actor: actor} = ctx, cap, operation) do
    _ =
      Observability.record_write_attempt(%{
        org_id: org.id,
        actor_user_id: actor.actor_user_id,
        actor_label: actor.actor_label,
        action: "team_workspace.#{cap}",
        resource_type: "organization",
        resource_id: org.id,
        resource_label: org.name,
        result: "denied",
        reason: :insufficient_role,
        request_id: actor.request_id,
        metadata:
          Map.merge(audit_metadata(ctx), %{
            "capability" => Atom.to_string(cap),
            "role" => ctx.role,
            "required_role" => Map.fetch!(@capability_roles, cap)
          })
          |> put_operation(cap, operation)
      })

    :ok
  end

  defp blank_to_nil(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp blank_to_nil(_value), do: nil
end
