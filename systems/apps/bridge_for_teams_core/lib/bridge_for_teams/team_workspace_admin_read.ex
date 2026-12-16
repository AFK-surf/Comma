defmodule BridgeForTeams.TeamWorkspaceAdminRead do
  @moduledoc """
  Read-only views of an organization for the Team Workspace settings section
  of the Comma client.

  Every entry point authorizes the caller with
  `BridgeForTeams.TeamWorkspaceAdminAuth.authorize_org_action/4` for
  `:read_org` on the live rows first, then reads with the live role. The
  results are plain data (string keys, ISO 8601 times) that cross `:erpc`.

  Visibility follows the CFT dashboard rules:

    * Every member sees the org profile, seat accounting, whether SSO is on,
      the member directory (name, email, role), and their own Team Workspace
      binding, cap, and usage.
    * Owners and admins also see the model policy, department and search-grant
      counts, the SSO connection summary, the pool balance and org usage, and
      every member's binding, cap, and usage.

  No secret is ever read into a result: the SSO `client_secret` only shows as
  `client_secret_configured`. The org icon (an inline data URL of up to
  512,000 characters) is not in the overview; `org_icon/3` returns its bytes.
  """

  import Ecto.Query

  alias BillingCore.{TeamsAccess, TeamWorkspacePools}
  alias BridgeForTeams.{Models, Orgs, Repo, TeamWorkspaceAdminAuth, TeamWorkspaceProjection}

  alias BridgeForTeams.Schema.{
    Department,
    OrgMemberCommaBinding,
    OrgMembership,
    OrgSsoIdentity,
    SearchGrant,
    User
  }

  @admin_roles ~w(owner admin)
  @role_rank %{"member" => 1, "admin" => 2, "owner" => 3}
  @pending_binding_statuses ~w(pending_signup pending_acceptance provisioning)
  @default_page_size 50
  @max_page_size 100
  @max_offset 100_000
  @max_query_chars 100
  @member_roles ~w(owner admin member)
  @binding_filters ["none" | OrgMemberCommaBinding.statuses()]

  @icon_types [
    {"data:image/png;base64,", "image/png"},
    {"data:image/jpeg;base64,", "image/jpeg"},
    {"data:image/jpg;base64,", "image/jpeg"},
    {"data:image/gif;base64,", "image/gif"},
    {"data:image/webp;base64,", "image/webp"}
  ]

  @doc "Largest accepted member page size."
  @spec max_page_size() :: pos_integer()
  def max_page_size, do: @max_page_size

  @doc """
  The settings overview: `general`, `seats`, `permissions`, `security`, and
  `usage`. Options: `:request_id`.
  """
  @spec org_overview(map(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def org_overview(principal, org_ref, opts \\ []) do
    with {:ok, ctx} <- authorize(principal, org_ref, opts) do
      now = SystemsClock.utc_now()
      admin? = ctx.role in @admin_roles
      org = ctx.org
      roles = role_counts(org.id)
      bindings = binding_counts(org.id)
      billing = billing(org)
      snapshot = usage_snapshot(org.id, [ctx.bft_user.id], now)

      {:ok,
       %{
         "general" => general(ctx, roles, billing),
         "seats" => seats(roles, bindings, billing, admin?),
         "permissions" => permissions(ctx, roles, billing, admin?),
         "security" => security(org, admin?),
         "usage" => usage(ctx, billing, snapshot, admin?)
       }}
    end
  end

  @doc """
  One page of the member directory. `params` (string or atom keys):
  `limit` (1..#{@max_page_size}, default #{@default_page_size}), `offset`
  (default 0), `query` (matches email or name, case-insensitive), `role`
  (`owner`, `admin`, or `member`), and `binding_status` (a binding status, or
  `none` for no binding).
  Owners and admins get every row's binding, cap, and usage; a member gets
  them only on their own row, so `binding_status` is for owners and admins
  only (`:insufficient_role`).
  """
  @spec list_org_members(map(), map(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def list_org_members(principal, org_ref, params, opts \\ []) do
    with {:ok, page} <- page_params(params),
         {:ok, ctx} <- authorize(principal, org_ref, opts),
         :ok <- binding_filter_allowed(ctx, page) do
      {:ok, member_page(ctx, page)}
    end
  end

  defp binding_filter_allowed(ctx, %{binding_status: status}) when is_binary(status),
    do: if(ctx.role in @admin_roles, do: :ok, else: {:error, :insufficient_role})

  defp binding_filter_allowed(_ctx, _page), do: :ok

  @doc """
  The org icon as bytes: `%{"content_type", "data", "etag"}`, or
  `{:error, :not_found}` when the org has none.
  """
  @spec org_icon(map(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def org_icon(principal, org_ref, opts \\ []) do
    with {:ok, ctx} <- authorize(principal, org_ref, opts) do
      decode_icon(ctx.org.icon)
    end
  end

  defp authorize(principal, org_ref, opts),
    do: TeamWorkspaceAdminAuth.authorize_org_action(principal, org_ref, :read_org, opts)

  # ---- overview ----

  defp general(%{org: org} = ctx, roles, billing) do
    %{
      "org_id" => org.id,
      "name" => org.name,
      "slug" => org.slug,
      "status" => org.status,
      "default_locale" => org.default_locale,
      "has_icon" => present?(org.icon),
      "icon_hash" => TeamWorkspaceProjection.icon_hash(org.icon),
      "icon_etag" => icon_etag(org.icon),
      "my_role" => ctx.role,
      "member_count" => roles.total,
      "owner_count" => roles.owner,
      "admin_count" => roles.admin,
      "billing_tier" => billing.tier,
      "billing_available" => billing.available,
      "subscription_active" => billing.subscription_active,
      "seat_limit" => finite_limit(billing),
      "cft_dashboard_url" =>
        dashboard_url(org, if(ctx.role in @admin_roles, do: "/settings", else: ""))
    }
  end

  defp seats(roles, bindings, billing, admin?) do
    purchased = billing.seats
    limit = Map.get(billing, :limit, purchased)
    remaining = if is_integer(limit), do: max(limit - roles.total, 0)

    %{
      "seat_consumption_rule" => "org_membership",
      "purchased_seats" => purchased,
      "directory_member_count" => roles.total,
      "occupied_seats" => roles.total,
      "remaining_seats" => remaining,
      "over_purchased_seats" => is_integer(limit) and roles.total > limit,
      "pending_target" => Map.get(billing, :pending_target),
      "pending_operation_key" => if(admin?, do: Map.get(billing, :pending_operation_key)),
      "seat_limit" => if(is_integer(limit), do: limit),
      "active_bindings_count" => Map.get(bindings, "active", 0),
      "pending_bindings_count" =>
        @pending_binding_statuses |> Enum.map(&Map.get(bindings, &1, 0)) |> Enum.sum()
    }
  end

  defp permissions(%{org: org, role: role}, roles, billing, admin?) do
    sole_owner? = role == "owner" and roles.owner == 1
    reaches? = &reaches?(role, &1)

    base = %{
      "my_role" => role,
      "capabilities" => %{
        "can_update_org" => reaches?.(:update_org),
        "can_manage_members" => reaches?.(:manage_members),
        "can_invite" => reaches?.(:manage_members) and can_invite?(billing, roles.total),
        "can_manage_seats" => reaches?.(:manage_seats) and seat_management_available?(billing),
        "can_topup" => admin? and can_topup?(billing),
        "can_manage_models" => reaches?.(:manage_models),
        "can_leave_org" => reaches?.(:leave_org) and not sole_owner?,
        "is_sole_owner" => sole_owner?
      }
    }

    if admin? do
      Map.merge(base, %{
        "model_policy" => %{
          "allowed_models" => Enum.map(org.allowed_models || [], &model_option/1),
          "default_router_model" => model_option(org.default_router_model),
          "default_task_model" => model_option(org.default_task_model)
        },
        "department_count" => count(from(d in Department, where: d.org_id == ^org.id)),
        "search_grant_count" => count(from(g in SearchGrant, where: g.org_id == ^org.id))
      })
    else
      Map.merge(base, %{
        "model_policy" => nil,
        "department_count" => nil,
        "search_grant_count" => nil
      })
    end
  end

  defp model_option(nil), do: nil

  defp model_option(%{} = choice) do
    option = Models.option(choice, [])
    %{"key" => option["key"], "label" => option["label"], "choice" => option["choice"]}
  end

  defp security(org, admin?) do
    sso = Orgs.get_sso_connection(org.id)
    base = %{"sso_enabled" => not is_nil(sso)}

    if admin? do
      Map.merge(base, %{
        "provider" => sso && sso.provider,
        "allowed_domains" => (sso && sso.allowed_domains) || [],
        "default_role" => sso && (sso.default_role || "member"),
        "client_secret_configured" => not is_nil(sso) and present?(sso.client_secret),
        "last_verified_at" => sso && iso8601(sso.last_verified_at),
        "cft_security_url" => dashboard_url(org, "/settings/sso")
      })
    else
      base
    end
  end

  defp usage(ctx, billing, snapshot, admin?) do
    base = %{
      "billing_tier" => billing.tier,
      "upgrade_placeholder" =>
        billing.tier == "self_serve" and Map.get(billing, :limit) == :unlimited,
      "seat_subscription_status" => Map.get(billing, :subscription_status),
      "can_topup" => admin? and can_topup?(billing),
      "payer_label_kind" => "company_pool"
    }

    case snapshot do
      {:ok, %{pool: pool, members_by_bft_user_id: members}} ->
        me = same_binding_usage(Map.get(members, ctx.bft_user.id), ctx.binding)

        Map.merge(base, %{
          "available" => true,
          "pool" => pool_dto(pool, admin?),
          "me" => me && member_usage_dto(me),
          "exhaustion_state" => exhaustion_state(pool, me)
        })

      :unavailable ->
        Map.merge(base, %{
          "available" => false,
          "pool" => nil,
          "me" => nil,
          "exhaustion_state" => nil
        })
    end
  end

  defp pool_dto(pool, admin?) do
    base = %{
      "status" => pool_status(pool),
      "period_start" => iso8601(pool.period_start),
      "period_end" => iso8601(pool.period_end)
    }

    if admin? do
      Map.merge(base, %{
        "granted_credits" => pool.granted_credits,
        "used_credits" => pool.used_credits,
        "remaining_credits" => pool.remaining_credits,
        "expiring_credits" => pool.expiring_credits,
        "prepaid_credits" => pool.prepaid_credits,
        "default_member_cap_credits" => pool.default_member_cap_credits
      })
    else
      base
    end
  end

  defp pool_status(%{exists: false}), do: "not_provisioned"
  defp pool_status(%{remaining_credits: remaining}) when remaining > 0, do: "active"
  defp pool_status(%{window_id: nil, granted_credits: 0}), do: "no_active_window"
  defp pool_status(_pool), do: "exhausted"

  # Same precedence as `BillingCore.FeeControl`: an empty pool refuses every
  # member, so it wins over the member's own cap.
  defp exhaustion_state(_pool, nil), do: nil
  defp exhaustion_state(%{remaining_credits: pool}, _me) when pool <= 0, do: "team_pool_exhausted"

  defp exhaustion_state(_pool, %{member_remaining_credits: mine}) when mine <= 0,
    do: "member_cap_exhausted"

  defp exhaustion_state(_pool, _me), do: "none"

  defp member_usage_dto(usage) do
    %{
      "status" => usage.status,
      "cap_credits" => usage.cap_credits,
      "cap_is_custom" => usage.cap_is_custom,
      "monthly_used_credits" => usage.used_credits,
      "remaining_credits" => usage.member_remaining_credits,
      "effective_remaining_credits" => usage.effective_remaining_credits
    }
  end

  # A cap row of an older binding version belongs to a replaced workspace.
  defp same_binding_usage(%{binding_version: version} = usage, %{binding_version: version}),
    do: usage

  defp same_binding_usage(_usage, _binding), do: nil

  # ---- members ----

  defp page_params(params) when is_map(params) do
    with {:ok, limit} <- int_param(params, "limit", @default_page_size, 1..@max_page_size),
         {:ok, offset} <- int_param(params, "offset", 0, 0..@max_offset),
         {:ok, query} <- query_param(params),
         {:ok, role} <- enum_param(params, "role", @member_roles),
         {:ok, binding_status} <- enum_param(params, "binding_status", @binding_filters) do
      {:ok,
       %{
         limit: limit,
         offset: offset,
         query: query,
         role: role,
         binding_status: binding_status
       }}
    end
  end

  defp page_params(_params), do: {:error, :invalid_page}

  defp int_param(params, key, default, range) do
    case param(params, key) do
      nil ->
        {:ok, default}

      value when is_integer(value) ->
        if value in range, do: {:ok, value}, else: {:error, :invalid_page}

      value when is_binary(value) ->
        case Integer.parse(String.trim(value)) do
          {int, ""} -> int_param(%{key => int}, key, default, range)
          _ -> {:error, :invalid_page}
        end

      _other ->
        {:error, :invalid_page}
    end
  end

  defp query_param(params) do
    case param(params, "query") do
      nil ->
        {:ok, nil}

      value when is_binary(value) ->
        case String.trim(value) do
          "" ->
            {:ok, nil}

          q ->
            if String.length(q) <= @max_query_chars, do: {:ok, q}, else: {:error, :invalid_page}
        end

      _other ->
        {:error, :invalid_page}
    end
  end

  defp enum_param(params, key, allowed) do
    case param(params, key) do
      nil ->
        {:ok, nil}

      "" ->
        {:ok, nil}

      value when is_binary(value) ->
        if value in allowed, do: {:ok, value}, else: {:error, :invalid_page}

      _other ->
        {:error, :invalid_page}
    end
  end

  defp param(params, key) do
    case Map.fetch(params, key) do
      {:ok, value} -> value
      :error -> Map.get(params, String.to_existing_atom(key))
    end
  end

  defp member_page(%{org: org} = ctx, page) do
    admin? = ctx.role in @admin_roles

    filtered =
      org.id
      |> member_query(page.query)
      |> member_filters(page)

    total = count(filtered)

    rows =
      filtered
      |> order_by([m, u],
        asc: fragment("CASE ? WHEN 'owner' THEN 0 WHEN 'admin' THEN 1 ELSE 2 END", m.role),
        asc_nulls_last: u.name,
        asc_nulls_last: u.email,
        asc: u.id
      )
      |> limit(^page.limit)
      |> offset(^page.offset)
      |> select([m, u, b], {m, u, b})
      |> Repo.all()

    user_ids = Enum.map(rows, fn {m, _u, _b} -> m.user_id end)
    detail_ids = if admin?, do: user_ids, else: Enum.filter(user_ids, &(&1 == ctx.bft_user.id))
    identities = sso_identities(org.id, user_ids)

    usage_by_user =
      case detail_ids do
        [] ->
          %{}

        ids ->
          case usage_snapshot(org.id, ids, SystemsClock.utc_now()) do
            {:ok, %{members_by_bft_user_id: members}} -> members
            :unavailable -> %{}
          end
      end

    next_offset = page.offset + length(rows)

    %{
      "view" => if(admin?, do: "admin", else: "directory"),
      "members" =>
        Enum.map(rows, fn {m, u, b} ->
          detail? = admin? or m.user_id == ctx.bft_user.id
          member_dto(ctx, m, u, b, Map.get(identities, m.user_id), usage_by_user, detail?)
        end),
      "total" => total,
      "limit" => page.limit,
      "offset" => page.offset,
      "next_offset" => if(next_offset < total and rows != [], do: next_offset),
      "query" => page.query
    }
  end

  defp member_query(org_id, query) do
    base =
      from(m in OrgMembership,
        join: u in User,
        on: u.id == m.user_id,
        left_join: b in OrgMemberCommaBinding,
        on: b.org_id == m.org_id and b.user_id == m.user_id,
        where: m.org_id == ^org_id
      )

    case query do
      nil ->
        base

      q ->
        pattern = "%" <> escape_like(q) <> "%"
        where(base, [_m, u], ilike(u.email, ^pattern) or ilike(u.name, ^pattern))
    end
  end

  defp member_filters(query, page) do
    query =
      case page.role do
        nil -> query
        role -> where(query, [m], m.role == ^role)
      end

    case page.binding_status do
      nil -> query
      "none" -> where(query, [_m, _u, b], is_nil(b.id))
      status -> where(query, [_m, _u, b], b.status == ^status)
    end
  end

  defp escape_like(text), do: String.replace(text, ~r/[\\%_]/, "\\\\\\0")

  # Feishu first, as on the CFT Members page: a phone-only Feishu user has no
  # email or name of their own.
  defp sso_identities(_org_id, []), do: %{}

  defp sso_identities(org_id, user_ids) do
    from(i in OrgSsoIdentity,
      where: i.org_id == ^org_id and i.user_id in ^user_ids,
      order_by: [asc: fragment("CASE WHEN ? = 'feishu' THEN 0 ELSE 1 END", i.provider), asc: i.id]
    )
    |> Repo.all()
    |> Enum.reduce(%{}, fn identity, acc -> Map.put_new(acc, identity.user_id, identity) end)
  end

  defp member_dto(ctx, membership, user, binding, identity, usage_by_user, detail?) do
    base = %{
      "bft_user_id" => user.id,
      "name" =>
        trimmed(user.name) || (identity && trimmed(identity.display_name)) || trimmed(user.email),
      "email" => trimmed(user.email),
      "role" => membership.role,
      "joined_at" => iso8601(membership.created_at),
      "is_self" => user.id == ctx.bft_user.id
    }

    if detail? do
      usage = binding && same_binding_usage(Map.get(usage_by_user, user.id), binding)

      Map.merge(base, %{
        "user_status" => user.status,
        "sso_provider" => identity && identity.provider,
        "binding" => binding && binding_dto(binding),
        "usage" =>
          usage &&
            %{
              "cap_credits" => usage.cap_credits,
              "cap_is_custom" => usage.cap_is_custom,
              "monthly_used_credits" => usage.used_credits,
              "remaining_credits" => usage.member_remaining_credits
            }
      })
    else
      base
    end
  end

  defp binding_dto(binding) do
    %{
      "binding_id" => binding.id,
      "binding_status" => binding.status,
      "binding_version" => binding.binding_version,
      "comma_email" => binding.comma_email,
      "team_workspace_id" => binding.team_workspace_id
    }
  end

  # ---- shared reads ----

  defp role_counts(org_id) do
    counts =
      from(m in OrgMembership,
        where: m.org_id == ^org_id,
        group_by: m.role,
        select: {m.role, count(m.id)}
      )
      |> Repo.all()
      |> Map.new()

    %{
      total: counts |> Map.values() |> Enum.sum(),
      owner: Map.get(counts, "owner", 0),
      admin: Map.get(counts, "admin", 0)
    }
  end

  # Bindings of current members only: a removed member's binding no longer
  # holds a Team Workspace of this org.
  defp binding_counts(org_id) do
    from(b in OrgMemberCommaBinding,
      join: m in OrgMembership,
      on: m.org_id == b.org_id and m.user_id == b.user_id,
      where: b.org_id == ^org_id,
      group_by: b.status,
      select: {b.status, count(b.id)}
    )
    |> Repo.all()
    |> Map.new()
  end

  defp billing(org) do
    case TeamsAccess.check(org.billing_account_id) do
      {:ok, :unmanaged} ->
        %{tier: "unmanaged", seats: nil, subscription_active: nil, available: true}

      {:ok, :self_serve} ->
        case TeamsAccess.self_serve_seat_state(org.billing_account_id) do
          {:ok, state} ->
            Map.merge(state, %{
              tier: "self_serve",
              seats: state.purchased,
              subscription_active: state.subscription_status == "active",
              available: true
            })

          {:error, _} ->
            %{tier: "self_serve", seats: nil, subscription_active: nil, available: false}
        end

      {:ok, seats} when is_integer(seats) ->
        %{tier: "managed", seats: seats, subscription_active: true, available: true}

      {:error, :teams_subscription_required} ->
        %{tier: "managed", seats: 0, subscription_active: false, available: true}

      {:error, _unavailable} ->
        %{tier: nil, seats: nil, subscription_active: nil, available: false}
    end
  end

  defp finite_limit(billing) do
    case Map.get(billing, :limit, billing.seats) do
      limit when is_integer(limit) -> limit
      _ -> nil
    end
  end

  defp can_invite?(%{available: false}, _), do: false
  defp can_invite?(%{tier: "managed", subscription_active: active?}, _), do: active?

  defp can_invite?(%{tier: "self_serve", limit: limit}, occupied) when is_integer(limit),
    do: occupied < limit

  defp can_invite?(_billing, _occupied), do: true

  defp can_topup?(%{available: false}), do: false
  defp can_topup?(%{tier: "self_serve", limit: limit}), do: limit == :unlimited
  defp can_topup?(_billing), do: true

  defp seat_management_available?(%{tier: "self_serve", limit: limit}), do: is_integer(limit)
  defp seat_management_available?(_), do: false

  defp usage_snapshot(org_id, bft_user_ids, now) do
    TeamWorkspacePools.get_org_usage_snapshot(org_id, now, bft_user_ids: bft_user_ids)
  rescue
    _ -> :unavailable
  catch
    _kind, _reason -> :unavailable
  end

  defp reaches?(role, capability) do
    required = Map.fetch!(TeamWorkspaceAdminAuth.capability_roles(), capability)
    Map.get(@role_rank, role, 0) >= Map.fetch!(@role_rank, required)
  end

  defp count(query), do: Repo.aggregate(exclude(query, :order_by), :count)

  # The dashboard sign-in page: `o` names the org, and a signed-in browser goes
  # straight to `return_to`. No credential is in the link.
  defp dashboard_url(org, page) do
    case SystemsRuntime.get_env(:bridge_for_teams_web, :public_base_url) do
      base when is_binary(base) and base != "" ->
        query = URI.encode_query(%{"o" => org.slug, "return_to" => "/orgs/#{org.slug}#{page}"})
        String.trim_trailing(base, "/") <> "/login?" <> query

      _unset ->
        nil
    end
  end

  # ---- icon ----

  defp decode_icon(icon) when is_binary(icon) and icon != "" do
    with {prefix, type} <-
           Enum.find(@icon_types, fn {prefix, _} -> String.starts_with?(icon, prefix) end),
         {:ok, data} <-
           Base.decode64(
             binary_part(icon, byte_size(prefix), byte_size(icon) - byte_size(prefix)),
             ignore: :whitespace
           ) do
      {:ok, %{"content_type" => type, "data" => data, "etag" => icon_etag(icon)}}
    else
      _ -> {:error, :not_found}
    end
  end

  defp decode_icon(_icon), do: {:error, :not_found}

  # A cache validator for the client, not an integrity check: the projected `org_icon_hash` (`TeamWorkspaceProjection.icon_hash/1`) as an
  # HTTP entity tag, so a client can match either one to the icon it holds.
  defp icon_etag(icon) do
    case TeamWorkspaceProjection.icon_hash(icon) do
      nil -> nil
      hash -> "\"" <> hash <> "\""
    end
  end

  # ---- helpers ----

  defp iso8601(%DateTime{} = dt), do: DateTime.to_iso8601(dt)
  defp iso8601(%NaiveDateTime{} = dt), do: NaiveDateTime.to_iso8601(dt)
  defp iso8601(_value), do: nil

  defp present?(value), do: is_binary(value) and String.trim(value) != ""

  defp trimmed(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp trimmed(_value), do: nil
end
