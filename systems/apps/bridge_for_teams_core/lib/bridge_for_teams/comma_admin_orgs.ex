defmodule BridgeForTeams.CommaAdminOrgs do
  @moduledoc """
  Read-only operational projection of Organizations for Comma Admin
  (`Comma.Ports.CftBridge.list_orgs_for_admin/1` and `get_org_for_admin/1`).

  It reads `organizations`, `org_memberships`, `org_member_comma_bindings`,
  `projects`, and `agents` and adds no entity. Comma authorizes the operator;
  this module only reads. Every read is bounded:

    * A page holds at most #{50} Organizations, newest first
      (`organizations_created_at_id_idx`), with an opaque keyset cursor bound
      to a digest of the search. Only the listed columns are read, never the
      icon.
    * A search matches an exact Organization id, billing account id, Salix
      Tenant id, or slug (unique indexes), or a case-insensitive prefix of the
      slug or the name (`text_pattern_ops` indexes).
    * The member and binding counts of a page come from one `GROUP BY` query
      each over the page's Organization ids (skipped with
      `include_counts: false`). Binding counts take bindings of live members
      only, as `TeamWorkspaceAdminRead` does.
  """

  import Ecto.Query

  alias BridgeForTeams.Repo
  alias BridgeForTeams.Schema.{OrgMemberCommaBinding, OrgMembership, Organization, Project}

  @default_limit 25
  @max_limit 50
  @max_query_bytes 320
  @pending_binding_statuses ~w(pending_signup pending_acceptance provisioning)
  @org_fields [
    :id,
    :slug,
    :name,
    :status,
    :salix_tenant_id,
    :billing_account_id,
    :created_at,
    :updated_at
  ]
  @counted_binding_statuses ["active" | @pending_binding_statuses]

  @doc """
  One page of Organizations. `params`: `q` (optional search), `cursor` (the
  `next_cursor` of the page before, bound to the same `q`), `limit`
  (default #{@default_limit}, at most #{@max_limit}), and `include_counts`
  (default true; false leaves `counts` out).

  `{:ok, %{orgs: [...], next_cursor: String.t() | nil}}`, or
  `{:error, :invalid_cursor | :invalid_filter}`.
  """
  @spec list_orgs_for_admin(map()) :: {:ok, map()} | {:error, :invalid_cursor | :invalid_filter}
  def list_orgs_for_admin(params) when is_map(params) do
    limit = clamp_limit(param(params, :limit))

    with {:ok, q} <- normalize_query(param(params, :q)),
         {:ok, cursor} <- decode_cursor(param(params, :cursor), q) do
      rows =
        from(o in Organization,
          order_by: [desc: o.created_at, desc: o.id],
          limit: ^(limit + 1),
          select: struct(o, @org_fields)
        )
        |> search(q)
        |> after_cursor(cursor)
        |> Repo.all()

      page = Enum.take(rows, limit)

      summaries =
        if param(params, :include_counts) == false do
          Enum.map(page, &org_summary/1)
        else
          counts = counts_by_org(Enum.map(page, & &1.id))
          Enum.map(page, &Map.put(org_summary(&1), :counts, Map.fetch!(counts, &1.id)))
        end

      next_cursor =
        if length(rows) > limit, do: encode_cursor(List.last(page), q), else: nil

      {:ok,
       %{
         orgs: summaries,
         next_cursor: next_cursor
       }}
    end
  end

  def list_orgs_for_admin(_params), do: {:error, :invalid_filter}

  @doc """
  One Organization with its counts (members, active and pending Team
  Workspace bindings, active Agent Swarms) and its CFT console link.
  `{:error, :not_found}` for an unknown id.
  """
  @spec get_org_for_admin(term()) :: {:ok, map()} | {:error, :not_found}
  def get_org_for_admin(org_id) when is_binary(org_id) do
    with {:ok, uuid} <- Ecto.UUID.cast(org_id),
         %Organization{} = org <-
           Repo.one(from(o in Organization, where: o.id == ^uuid, select: struct(o, @org_fields))) do
      counts = Map.fetch!(counts_by_org([org.id]), org.id)

      swarms =
        Repo.one(
          from(p in Project,
            where: p.org_id == ^org.id and is_nil(p.archived_at),
            select: count(p.id)
          )
        )

      {:ok,
       org
       |> org_summary()
       |> Map.merge(%{
         counts: Map.put(counts, :swarms, swarms),
         cft_console_url: console_url(org)
       })}
    else
      _ -> {:error, :not_found}
    end
  end

  def get_org_for_admin(_org_id), do: {:error, :not_found}

  defp org_summary(%Organization{} = org) do
    %{
      id: org.id,
      slug: org.slug,
      name: org.name,
      status: org.status,
      salix_tenant_id: org.salix_tenant_id,
      billing_account_id: org.billing_account_id,
      inserted_at: org.created_at,
      updated_at: org.updated_at
    }
  end

  defp counts_by_org([]), do: %{}

  defp counts_by_org(org_ids) do
    members =
      from(m in OrgMembership,
        where: m.org_id in ^org_ids,
        group_by: m.org_id,
        select: {m.org_id, count(m.id)}
      )
      |> Repo.all()
      |> Map.new()

    bindings =
      from(b in OrgMemberCommaBinding,
        join: m in OrgMembership,
        on: m.org_id == b.org_id and m.user_id == b.user_id,
        where: b.org_id in ^org_ids and b.status in @counted_binding_statuses,
        group_by: b.org_id,
        select:
          {b.org_id, filter(count(b.id), b.status == "active"),
           filter(count(b.id), b.status in @pending_binding_statuses)}
      )
      |> Repo.all()
      |> Map.new(fn {org_id, active, pending} -> {org_id, {active, pending}} end)

    Map.new(org_ids, fn org_id ->
      {active, pending} = Map.get(bindings, org_id, {0, 0})

      {org_id,
       %{members: Map.get(members, org_id, 0), active_bindings: active, pending_bindings: pending}}
    end)
  end

  # The dashboard sign-in page for the org (`TeamWorkspaceAdminRead` builds the
  # same link); nil when the dashboard URL is not configured.
  defp console_url(%Organization{slug: slug}) when is_binary(slug) do
    case SystemsRuntime.get_env(:bridge_for_teams_web, :public_base_url) do
      base when is_binary(base) and base != "" ->
        query = URI.encode_query(%{"o" => slug, "return_to" => "/orgs/#{slug}"})
        String.trim_trailing(base, "/") <> "/login?" <> query

      _unset ->
        nil
    end
  end

  defp console_url(_org), do: nil

  defp search(query, nil), do: query

  defp search(query, q) do
    lowered = String.downcase(q)
    prefix = escape_like(lowered) <> "%"

    exact =
      dynamic(
        [o],
        o.billing_account_id == ^q or o.salix_tenant_id == ^q or o.slug == ^lowered or
          fragment("? LIKE ?", o.slug, ^prefix) or
          fragment("lower(?) LIKE ?", o.name, ^prefix)
      )

    condition =
      case Ecto.UUID.cast(q) do
        {:ok, uuid} -> dynamic([o], o.id == ^uuid or ^exact)
        :error -> exact
      end

    from(o in query, where: ^condition)
  end

  defp after_cursor(query, nil), do: query

  defp after_cursor(query, {created_at, id}) do
    from(o in query,
      where:
        fragment(
          "(?, ?) < (?, ?)",
          o.created_at,
          o.id,
          type(^created_at, :utc_datetime_usec),
          type(^id, :binary_id)
        )
    )
  end

  defp encode_cursor(%Organization{created_at: created_at, id: id}, q) do
    %{"t" => DateTime.to_unix(created_at, :microsecond), "id" => id, "q" => query_digest(q)}
    |> Jason.encode!()
    |> Base.url_encode64(padding: false)
  end

  defp decode_cursor(blank, _q) when blank in [nil, ""], do: {:ok, nil}

  defp decode_cursor(cursor, q) when is_binary(cursor) and byte_size(cursor) <= 512 do
    digest = query_digest(q)

    with {:ok, json} <- Base.url_decode64(cursor, padding: false),
         {:ok, %{"t" => t, "id" => id, "q" => ^digest}} when is_integer(t) <- Jason.decode(json),
         {:ok, uuid} <- Ecto.UUID.cast(id),
         {:ok, created_at} <- DateTime.from_unix(t, :microsecond) do
      {:ok, {created_at, uuid}}
    else
      _ -> {:error, :invalid_cursor}
    end
  end

  defp decode_cursor(_cursor, _q), do: {:error, :invalid_cursor}

  # The cursor names its search by digest, so its size does not grow with `q`.
  defp query_digest(q), do: :crypto.hash(:sha256, q || "") |> Base.url_encode64(padding: false)

  defp normalize_query(blank) when blank in [nil, ""], do: {:ok, nil}

  defp normalize_query(q) when is_binary(q) do
    case String.trim(q) do
      "" -> {:ok, nil}
      trimmed when byte_size(trimmed) <= @max_query_bytes -> {:ok, trimmed}
      _ -> {:error, :invalid_filter}
    end
  end

  defp normalize_query(_q), do: {:error, :invalid_filter}

  defp escape_like(value), do: String.replace(value, ~r/([\\%_])/, "\\\\\\1")

  defp clamp_limit(limit) when is_integer(limit), do: limit |> max(1) |> min(@max_limit)

  defp clamp_limit(limit) when is_binary(limit) do
    case Integer.parse(limit) do
      {n, ""} -> clamp_limit(n)
      _ -> @default_limit
    end
  end

  defp clamp_limit(_limit), do: @default_limit

  defp param(params, key), do: Map.get(params, key, Map.get(params, Atom.to_string(key)))
end
