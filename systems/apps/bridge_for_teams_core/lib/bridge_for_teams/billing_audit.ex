defmodule BridgeForTeams.BillingAudit do
  @moduledoc """
  Organization usage from the append-only charge ledger.

  Billing and Bridge can use separate databases. The ledger scopes, filters,
  and aggregates charges. Bridge supplies display fields for the resulting IDs.

  Totals count every charge of the organization, and the member breakdown adds
  up to them: charges that name no member (group chats, Swarm Tasks) form one
  row with no `member_user_id`. Only Swarms of a kind the
  viewer's org role sees (`Memberships.visible_kinds/1`) get a name or may be
  a filter: another one's rows keep their amounts without a Swarm.
  """

  import Ecto.Query

  alias BillingCore.TeamWorkspacePools
  alias BridgeForTeams.{Memberships, Projects, Repo}
  alias BridgeForTeams.Schema.{Project, User}

  @text_filters ~w(provider model resource_kind)
  @day 86_400
  @summary_limit 100

  # Caps can outlive a binding. Keep those accounts in the historical scope.
  @historical_accounts """
  WITH historical_accounts AS (
    SELECT $2::text AS account_id, NULL::text AS member_user_id
    UNION ALL
    SELECT member_billing_account_id, bft_user_id
    FROM team_workspace_member_caps WHERE org_id = $1
      AND member_billing_account_id IS DISTINCT FROM $2
  )
  """

  @ledger_fields """
  l.id, l.group_id, l.source_key, l.resource_kind, l.provider, l.sku AS model,
  l.calculated_credits, l.charged_credits, l.grace_credits, l.credits_per_usd,
  l.charged_credits::numeric / NULLIF(l.credits_per_usd, 0) AS usd_amount,
  l.status, l.inserted_at,
  CASE WHEN starts_with(l.billing_account_id, 'ba_team_ws_')
       THEN 'team_workspace' ELSE 'swarm' END AS source
  """

  @filters """
  WHERE inserted_at >= $3 AND inserted_at < $4
    AND ($5::text IS NULL OR member_user_id = $5)
    AND ($6::text IS NULL OR (source = 'swarm' AND group_id = $6))
    AND ($7::text IS NULL OR provider = $7)
    AND ($8::text IS NULL OR model = $8)
    AND ($9::text IS NULL OR resource_kind = $9)
    AND ($10::text = 'all' OR source = $10)
  """

  @current_charges """
  SELECT * FROM (
    SELECT #{@ledger_fields}, l.bft_user_id AS member_user_id
    FROM credit_ledger l WHERE l.org_id = $1
  ) attributed
  #{@filters}
  """

  @historical_charges """
  SELECT * FROM (
    SELECT #{@ledger_fields}, COALESCE(l.bft_user_id, account.member_user_id) AS member_user_id
    FROM credit_ledger l WHERE l.org_id IS NULL AND l.billing_account_id = account.account_id
  ) attributed
  #{@filters}
  """

  @page_filter """
  AND ($11::timestamptz IS NULL OR (
    inserted_at <= $11 AND (inserted_at < $11 OR id > $12)
  ))
  ORDER BY inserted_at DESC, id ASC
  LIMIT $13
  """

  # Seek and stop inside each index before merging the per-account candidates.
  @page_sql @historical_accounts <>
              """
              , candidates AS (
                (#{@current_charges} #{@page_filter})
                UNION ALL
                SELECT batch.*
                FROM historical_accounts account
                CROSS JOIN LATERAL (#{@historical_charges} #{@page_filter}) batch
              )
              SELECT * FROM candidates
              ORDER BY inserted_at DESC, id ASC
              LIMIT $13
              """

  @summary_scope @historical_accounts <>
                   """
                   , filtered AS (
                     #{@current_charges}
                     UNION ALL
                     SELECT charge.*
                     FROM historical_accounts account
                     CROSS JOIN LATERAL (#{@historical_charges}) charge
                   )
                   """

  @doc """
  Validate filters and resolve any Swarm filter in the current organization,
  for a viewer with `org_role` (`nil` sees only `"standard"` Swarms).
  """
  def prepare(org, params, org_role \\ nil) do
    kinds = Memberships.visible_kinds(org_role)

    with {:ok, cursor} <- parse_cursor(params["cursor"]),
         {:ok, from, to, period_kind} <- time_window(org, params, cursor),
         {:ok, limit} <- parse_limit(params["limit"]),
         {:ok, source} <- parse_source(params["source"]),
         {:ok, member_id} <- parse_uuid(params["member_user_id"], "member_user_id"),
         {:ok, project_id} <- parse_uuid(params["project_id"], "project_id"),
         {:ok, group_id} <- project_group(org.id, project_id, kinds),
         {:ok, text_filters} <- text_filters(params) do
      filters =
        Map.merge(text_filters, %{
          "from" => from,
          "to" => to,
          "limit" => limit,
          "source" => source,
          "member_user_id" => member_id,
          "project_id" => project_id
        })

      args =
        [org.id, org.billing_account_id, from, to, member_id, group_id] ++
          Enum.map(@text_filters, &filters[&1]) ++ [source]

      {:ok,
       %{
         org_id: org.id,
         kinds: kinds,
         args: args,
         filters: filters,
         period_kind: period_kind,
         cursor: cursor && cursor.position
       }}
    end
  end

  def list(query) do
    {items, next} = page(query, query.cursor, query.filters["limit"])

    %{
      items: items,
      next_cursor: next && encode_cursor(next, query.filters),
      has_more: next != nil,
      summary: summary(query),
      filters: query.filters,
      period_kind: query.period_kind,
      period_start: query.filters["from"],
      period_end: query.filters["to"]
    }
  end

  @doc "Return up to limit rows and a position for the next batch."
  def page(query, cursor, limit) do
    {at, id} = cursor || {nil, nil}

    rows = query!(@page_sql, query.args ++ [at, id, limit + 1])

    {rows, extra} = Enum.split(rows, limit)

    position =
      if extra != [] do
        %{inserted_at: at, id: id} = List.last(rows)
        {at, id}
      end

    metadata = load_metadata(query, rows)

    {Enum.map(rows, &detail(&1, metadata)), position}
  end

  defp summary(query) do
    rows =
      query!(
        @summary_scope <>
          """
          , buckets AS (
            SELECT member_user_id,
                   CASE WHEN source = 'swarm' THEN group_id END AS group_id,
                   provider, model, calculated_credits, charged_credits, grace_credits,
                   usd_amount
            FROM filtered
          ),
          totals AS (
            SELECT CASE
                     WHEN GROUPING(member_user_id) = 0 THEN 'member'
                     WHEN GROUPING(group_id) = 0 THEN 'swarm'
                     WHEN GROUPING(provider) = 0 THEN 'model'
                     ELSE 'total'
                   END AS dimension,
                   member_user_id, group_id, provider, model,
                   COUNT(*) AS row_count,
                   COALESCE(SUM(calculated_credits), 0) AS calculated_credits,
                   COALESCE(SUM(charged_credits), 0) AS charged_credits,
                   COALESCE(SUM(grace_credits), 0) AS grace_credits,
                   COALESCE(SUM(usd_amount), 0) AS usd_amount
            FROM buckets
            GROUP BY GROUPING SETS ((), (member_user_id), (group_id), (provider, model))
            HAVING GROUPING(group_id) = 1 OR group_id IS NOT NULL
          ),
          ranked AS (
            SELECT *, ROW_NUMBER() OVER (
              PARTITION BY dimension
              ORDER BY charged_credits DESC, member_user_id, group_id, provider, model
            ) AS rank
            FROM totals
          )
          SELECT dimension, member_user_id, group_id, provider, model, row_count,
                 calculated_credits, charged_credits, grace_credits, usd_amount
          FROM ranked
          WHERE rank <= $11
          ORDER BY dimension, rank
          """,
        query.args ++ [@summary_limit + 1]
      )

    buckets = Enum.group_by(rows, & &1.dimension)
    [total] = Map.fetch!(buckets, "total")
    {members, extra_members} = Enum.split(Map.get(buckets, "member", []), @summary_limit)
    {swarms, extra_swarms} = Enum.split(Map.get(buckets, "swarm", []), @summary_limit)
    {models, extra_models} = Enum.split(Map.get(buckets, "model", []), @summary_limit)
    metadata = load_metadata(query, members ++ swarms)

    %{
      total: totals(total),
      by_member: Enum.map(members, &Map.merge(totals(&1), member(&1, metadata))),
      by_swarm: Enum.map(swarms, &Map.merge(totals(&1), project(&1, metadata))),
      by_model: Enum.map(models, &Map.merge(totals(&1), Map.take(&1, [:provider, :model]))),
      has_more: %{
        by_member: extra_members != [],
        by_swarm: extra_swarms != [],
        by_model: extra_models != []
      }
    }
  end

  defp query!(statement, args) do
    %{columns: columns, rows: rows} = Ecto.Adapters.SQL.query!(BillingCore.Repo, statement, args)
    keys = Enum.map(columns, &String.to_existing_atom/1)

    Enum.map(rows, &Map.new(Enum.zip(keys, &1)))
  end

  defp load_metadata(%{org_id: org_id} = query, rows) do
    kinds = Map.get(query, :kinds, ["standard"])

    member_ids =
      rows
      |> Enum.flat_map(fn row ->
        case Ecto.UUID.cast(row.member_user_id) do
          {:ok, id} -> [id]
          :error -> []
        end
      end)
      |> Enum.uniq()

    group_ids = rows |> Enum.map(& &1.group_id) |> Enum.reject(&is_nil/1) |> Enum.uniq()

    members =
      if member_ids == [] do
        %{}
      else
        from(u in User, where: u.id in ^member_ids, select: {u.id, {u.name, u.email}})
        |> Repo.all()
        |> Map.new()
      end

    projects =
      if group_ids == [] do
        %{}
      else
        from(p in Project,
          where: p.org_id == ^org_id and p.salix_group_id in ^group_ids and p.kind in ^kinds,
          select: {p.salix_group_id, {p.id, p.name}}
        )
        |> Repo.all()
        |> Map.new()
      end

    {members, projects}
  end

  defp detail(row, metadata) do
    row
    |> Map.delete(:group_id)
    |> Map.update!(:usd_amount, &decimal_string/1)
    |> Map.update!(:inserted_at, &DateTime.to_iso8601/1)
    |> Map.merge(member(row, metadata))
    |> Map.merge(project(row, metadata))
  end

  defp totals(row) do
    row
    |> Map.take([:row_count, :calculated_credits, :charged_credits, :grace_credits, :usd_amount])
    |> Map.update!(:calculated_credits, &Decimal.to_integer/1)
    |> Map.update!(:charged_credits, &Decimal.to_integer/1)
    |> Map.update!(:grace_credits, &Decimal.to_integer/1)
    |> Map.update!(:usd_amount, &decimal_string/1)
  end

  defp decimal_string(nil), do: nil
  defp decimal_string(value), do: value |> Decimal.normalize() |> Decimal.to_string(:normal)

  defp member(row, {members, _projects}) do
    {name, email} = Map.get(members, row.member_user_id, {nil, nil})
    %{member_user_id: row.member_user_id, member_name: name, member_email: email}
  end

  defp project(row, {_members, projects}) do
    {id, name} = Map.get(projects, row.group_id, {nil, nil})
    %{project_id: id, swarm_name: name}
  end

  defp project_group(_org_id, nil, _kinds), do: {:ok, nil}

  defp project_group(org_id, project_id, kinds) do
    case Projects.get_project(project_id) do
      {:ok, %{org_id: ^org_id, salix_group_id: group_id, kind: kind}}
      when is_binary(group_id) ->
        if kind in kinds, do: {:ok, group_id}, else: {:error, :not_found}

      _ ->
        {:error, :not_found}
    end
  end

  # With no cursor and no `from` or `to` (absent or nil), the window is the
  # organization's current service month, the one member caps and the pool
  # count in. An organization without one gets the last 30 days.
  defp time_window(org, params, cursor) do
    if is_nil(cursor) and is_nil(params["from"]) and is_nil(params["to"]) do
      case TeamWorkspacePools.current_window(org.id, SystemsClock.utc_now()) do
        {:ok, from, to} ->
          {:ok, from, to, "billing_period"}

        :none ->
          with {:ok, from, to} <- time_window(params, nil), do: {:ok, from, to, "rolling_30d"}
      end
    else
      with {:ok, from, to} <- time_window(params, cursor), do: {:ok, from, to, "custom"}
    end
  end

  defp time_window(params, cursor) do
    default_to = if cursor, do: cursor.to, else: SystemsClock.utc_now()

    with {:ok, to} <- parse_time(params["to"], default_to, "to"),
         default_from = if(cursor, do: cursor.from, else: DateTime.add(to, -30 * @day)),
         {:ok, from} <- parse_time(params["from"], default_from, "from"),
         true <- DateTime.compare(from, to) == :lt,
         true <- DateTime.diff(to, from, :microsecond) <= 90 * @day * 1_000_000,
         true <- cursor_matches_window?(cursor, from, to) do
      {:ok, from, to}
    else
      false -> {:error, {:invalid_filter, "time_window"}}
      error -> error
    end
  end

  defp cursor_matches_window?(nil, _from, _to), do: true

  defp cursor_matches_window?(cursor, from, to) do
    {at, _id} = cursor.position

    DateTime.compare(from, cursor.from) == :eq and DateTime.compare(to, cursor.to) == :eq and
      DateTime.compare(at, from) != :lt and DateTime.compare(at, to) == :lt
  end

  defp parse_time(nil, default, _field), do: {:ok, default}

  defp parse_time(value, _default, field) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, at, 0} -> {:ok, at}
      _ -> {:error, {:invalid_filter, field}}
    end
  end

  defp parse_time(_, _default, field), do: {:error, {:invalid_filter, field}}

  defp parse_limit(nil), do: {:ok, 50}

  defp parse_limit(value) when is_binary(value) and byte_size(value) <= 3 do
    case Integer.parse(value) do
      {limit, ""} when limit in 1..200 -> {:ok, limit}
      _ -> {:error, {:invalid_filter, "limit"}}
    end
  end

  defp parse_limit(_), do: {:error, {:invalid_filter, "limit"}}

  defp parse_source(nil), do: {:ok, "all"}
  defp parse_source(value) when value in ~w(all team_workspace swarm), do: {:ok, value}
  defp parse_source(_), do: {:error, {:invalid_filter, "source"}}

  defp parse_uuid(nil, _field), do: {:ok, nil}

  defp parse_uuid(value, field) when is_binary(value) and byte_size(value) == 36 do
    case Ecto.UUID.cast(value) do
      {:ok, id} -> {:ok, id}
      :error -> {:error, {:invalid_filter, field}}
    end
  end

  defp parse_uuid(_, field), do: {:error, {:invalid_filter, field}}

  defp text_filters(params) do
    filters = Map.take(params, @text_filters)

    case Enum.find(filters, fn {_key, value} -> not valid_text?(value, 256) end) do
      nil -> {:ok, filters}
      {key, _} -> {:error, {:invalid_filter, key}}
    end
  end

  defp valid_text?(value, max_length) when is_binary(value) do
    byte_size(value) in 1..max_length and String.valid?(value) and
      not String.contains?(value, <<0>>)
  end

  defp valid_text?(_value, _max_length), do: false

  defp encode_cursor({at, id}, %{"from" => from, "to" => to}) do
    [DateTime.to_iso8601(at), id, DateTime.to_iso8601(from), DateTime.to_iso8601(to)]
    |> Jason.encode!()
    |> Base.url_encode64(padding: false)
  end

  defp parse_cursor(nil), do: {:ok, nil}

  defp parse_cursor(value) when is_binary(value) and byte_size(value) <= 512 do
    with {:ok, json} <- Base.url_decode64(value, padding: false),
         {:ok, [at, id, from, to]} <- Jason.decode(json),
         true <- valid_text?(id, 128),
         {:ok, %DateTime{} = at} <- parse_time(at, nil, "cursor"),
         {:ok, %DateTime{} = from} <- parse_time(from, nil, "cursor"),
         {:ok, %DateTime{} = to} <- parse_time(to, nil, "cursor") do
      {:ok, %{position: {at, id}, from: from, to: to}}
    else
      _ -> {:error, {:invalid_filter, "cursor"}}
    end
  end

  defp parse_cursor(_), do: {:error, {:invalid_filter, "cursor"}}
end
