defmodule BridgeForTeams.UsageReport do
  @moduledoc """
  The usage page of an organization or of one Agent Swarm: what its model
  calls used over the last 7 or 30 days of the viewer's clock, against the
  days before as many, by day and split by model, Conversation, Agent Swarm,
  person and model account, plus the tokens of each day of the last year.

  Salix keeps the calls added up by the hour (`SalixWeb.LLMUsageReport`); one
  read returns a span of them by day, Group, Conversation, model, person and
  account, with model, Conversation and account names. Turns a CMFT machine
  ran (`BridgeForTeams.Cmft`) are added from their own table. This module
  adds the rows up (`build/2`) and names Agent Swarms and people. A read is
  bounded by the span, not by the number of calls.

  Cost is an estimate at list prices; a call of a model without one counts in
  `unpriced_calls`. Input includes the cached tokens.
  """

  import Ecto.Query

  alias BridgeForTeams.Repo
  alias BridgeForTeams.Salix.Client
  alias BridgeForTeams.Schema.{CmftTurnUsage, User}

  @dimensions ~w(models conversations swarms members accounts)
  @admin_dimensions ~w(members accounts)
  @listed 200
  @series 5
  @described 50
  @describe_ms 6_000
  @sums ~w(cost calls unpriced_calls input output cache_read cache_write)a

  @doc """
  The page. `projects` are the Agent Swarms it covers (one for a Swarm's
  page), `admin` whether the viewer may see people and accounts, and `params`
  the query: `days` (7 or 30), `utc_offset` (minutes east of UTC), `day`, and
  `only` with `key`.
  """
  def page(org, projects, swarm, admin, params, now \\ SystemsClock.utc_now()) do
    groups = for p <- projects, is_binary(p.salix_group_id) and p.salix_group_id != "", do: p

    with {:ok, query} <- query(params, now, admin),
         {:ok, salix} <- salix(org, groups, query) do
      cmft = cmft(groups, query)
      # People are named for admins only: nobody else sees them.
      members = if admin, do: members(org, salix.rows), else: %{}

      {:ok,
       build(Map.update!(salix, :rows, &(&1 ++ cmft)), %{
         query: query,
         slug: org.slug,
         swarm: swarm && %{"id" => swarm.id, "name" => swarm.name},
         swarms: Map.new(groups, &{&1.salix_group_id, %{"id" => &1.id, "name" => &1.name}}),
         members: members,
         dimensions: dimensions(swarm, admin)
       })}
    end
  end

  @doc """
  The tokens of one Agent Swarm in the last 30 days, for its overview card:
  `{:ok, %{input, output, cache_read, cache_write, total}}`, `input` without
  the cached tokens, or the error of a Salix that did not answer.
  """
  def totals(%{salix_tenant_id: tenant}, project, now \\ SystemsClock.utc_now()) do
    from = DateTime.add(now, -30 * 86_400, :second)

    with {:ok, salix} <- salix_totals(tenant, project.salix_group_id, from) do
      cmft = BridgeForTeams.Cmft.usage_totals(project.id, from)
      cache_read = int(salix["cache_read"]) + cmft.cache_read
      cache_write = int(salix["cache_write"]) + cmft.cache_write

      input =
        int(salix["input"]) - int(salix["cache_read"]) - int(salix["cache_write"]) + cmft.input

      output = int(salix["output"]) + cmft.output

      {:ok,
       %{
         input: max(input, 0),
         output: output,
         cache_read: cache_read,
         cache_write: cache_write,
         total: max(input, 0) + output + cache_read + cache_write
       }}
    end
  end

  defp salix_totals(tenant, group, from)
       when is_binary(tenant) and tenant != "" and is_binary(group) and group != "" do
    case Client.call_optional(:llm_usage_totals, [tenant, group, from]) do
      {:ok, %{} = totals} -> {:ok, totals}
      {:error, reason} -> {:error, reason}
      other -> {:error, {:invalid_result, other}}
    end
  end

  defp salix_totals(_tenant, _group, _from), do: {:ok, %{}}

  defp dimensions(swarm, admin) do
    @dimensions
    |> Enum.reject(&(&1 == "swarms" and swarm != nil))
    |> Enum.reject(&(&1 in @admin_dimensions and not admin))
  end

  # ---- The query ----

  defp query(params, now, admin) do
    with {:ok, days} <- days(params["days"]),
         {:ok, offset} <- offset(params["utc_offset"]),
         today = now |> DateTime.add(offset * 60, :second) |> DateTime.to_date(),
         listed = Enum.map((days - 1)..0//-1, &Date.add(today, -&1)),
         {:ok, day} <- day(params["day"], listed),
         {:ok, only} <- only(params["only"], params["key"], admin) do
      {:ok,
       %{
         days: days,
         offset: offset,
         today: today,
         listed: listed,
         day: day,
         only: only,
         from: Date.add(today, 1 - 2 * days),
         year_from: Date.add(today, -364)
       }}
    end
  end

  defp days(nil), do: {:ok, 30}
  defp days(days) when days in ["7", 7], do: {:ok, 7}
  defp days(days) when days in ["30", 30], do: {:ok, 30}
  defp days(_days), do: {:error, :invalid_days}

  defp offset(nil), do: {:ok, 0}

  defp offset(value) when is_binary(value) do
    case Integer.parse(value) do
      {minutes, ""} when minutes in -840..840 -> {:ok, minutes}
      _invalid -> {:error, :invalid_offset}
    end
  end

  defp offset(_value), do: {:error, :invalid_offset}

  defp day(day, _listed) when day in [nil, ""], do: {:ok, nil}

  defp day(day, listed) when is_binary(day) do
    case Date.from_iso8601(day) do
      {:ok, date} -> if date in listed, do: {:ok, date}, else: {:error, :invalid_day}
      _invalid -> {:error, :invalid_day}
    end
  end

  defp day(_day, _listed), do: {:error, :invalid_day}

  defp only(by, _key, _admin) when by in [nil, ""], do: {:ok, nil}

  defp only(by, key, admin) when by in @dimensions and is_binary(key) do
    if by in @admin_dimensions and not admin,
      do: {:error, :forbidden},
      else: {:ok, %{by: by, key: key}}
  end

  defp only(_by, _key, _admin), do: {:error, :invalid_only}

  # ---- Reads ----

  defp salix(_org, [], _query), do: {:ok, empty()}

  defp salix(%{salix_tenant_id: tenant}, groups, query) when is_binary(tenant) and tenant != "" do
    span = %{
      from: midnight(query.from, query.offset),
      to: midnight(Date.add(query.today, 1), query.offset),
      year_from: midnight(query.year_from, query.offset),
      offset: query.offset,
      only: salix_only(query.only, groups)
    }

    case Client.call_optional(:llm_usage, [tenant, Enum.map(groups, & &1.salix_group_id), span]) do
      {:ok, %{rows: _} = usage} -> {:ok, usage}
      {:error, reason} -> {:error, {:salix, reason}}
      other -> {:error, {:salix, other}}
    end
  end

  defp salix(_org, _groups, _query), do: {:ok, empty()}

  # The one entry the year is of, as a column of Salix's rows.
  defp salix_only(nil, _groups), do: nil
  defp salix_only(%{by: "models", key: key}, _groups), do: {:model, key}
  defp salix_only(%{by: "conversations", key: key}, _groups), do: {:conversation_id, key}
  defp salix_only(%{by: "members", key: key}, _groups), do: {:requester, key}
  defp salix_only(%{by: "accounts", key: key}, _groups), do: {:account_id, key}

  defp salix_only(%{by: "swarms", key: key}, groups),
    do: {:group_id, Enum.find_value(groups, "", &(&1.id == key && &1.salix_group_id))}

  defp empty,
    do: %{
      rows: [],
      year: [],
      conversations: true,
      refreshed_at: nil,
      recorded_from: nil,
      names: %{models: %{}, conversations: %{}, accounts: %{}}
    }

  defp midnight(date, offset),
    do: date |> DateTime.new!(~T[00:00:00], "Etc/UTC") |> DateTime.add(-offset * 60, :second)

  # CMFT turns as rows of the same shape. They name no Conversation, person
  # or account, and have no list price here.
  defp cmft(groups, query) do
    projects = Map.new(groups, &{&1.id, &1.salix_group_id})
    from = midnight(query.year_from, query.offset)
    to = midnight(Date.add(query.today, 1), query.offset)

    from(u in CmftTurnUsage,
      where:
        u.project_id in ^Map.keys(projects) and u.occurred_at >= ^from and u.occurred_at < ^to,
      group_by: [selected_as(:day), u.project_id, u.model],
      select: %{
        day:
          selected_as(
            fragment(
              "(((? AT TIME ZONE 'UTC') AT TIME ZONE 'UTC') + ? * interval '1 minute')::date",
              u.occurred_at,
              ^query.offset
            ),
            :day
          ),
        project_id: u.project_id,
        model: u.model,
        calls: count(),
        input: sum(u.input_tokens),
        output: sum(u.output_tokens),
        cache_read: sum(u.cache_read_tokens),
        cache_write: sum(u.cache_write_tokens)
      }
    )
    |> Repo.all()
    |> Enum.map(fn row ->
      cache_read = int(row.cache_read)
      cache_write = int(row.cache_write)

      %{
        cmft: true,
        day: row.day,
        group_id: projects[row.project_id],
        conversation_id: "",
        model: row.model || "",
        requester: "",
        account_id: "",
        cost: 0.0,
        calls: row.calls,
        unpriced_calls: row.calls,
        input: int(row.input) + cache_read + cache_write,
        output: int(row.output),
        cache_read: cache_read,
        cache_write: cache_write
      }
    end)
  end

  # The name of each person rows name: a member of the organization by their
  # name, a person of a messaging connect as the connect's directory gives it.
  # At most 50 people, the costliest, and one directory read per
  # connect, all at once, each within 6 s.
  defp members(org, rows) do
    keys =
      rows
      |> Enum.reject(&(&1.requester == ""))
      |> Enum.group_by(&{&1.requester, &1.group_id}, & &1.cost)
      |> Enum.sort_by(fn {_key, costs} -> -Enum.sum(costs) end)
      |> Enum.map(&elem(&1, 0))
      |> Enum.uniq_by(&elem(&1, 0))
      |> Enum.take(@described)

    users =
      for {"bft_user|" <> id, _group} <- keys, {:ok, _} <- [Ecto.UUID.cast(id)], do: id

    named =
      from(u in User, where: u.id in ^users, select: {u.id, u.name, u.email})
      |> Repo.all()
      |> Map.new(fn {id, name, email} -> {"bft_user|" <> id, present(name) || email} end)

    provider =
      for {"provider_user|" <> rest = key, group} <- keys,
          [connect, user] <- [String.split(rest, "|", parts: 2)],
          do: {{group, connect}, {key, user}}

    provider
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> SystemsClock.async_stream(&describe(org, &1),
      max_concurrency: 8,
      timeout: @describe_ms,
      on_timeout: :kill_task
    )
    |> Enum.flat_map(fn
      {:ok, named} -> named
      _late -> []
    end)
    |> Enum.reject(&is_nil(elem(&1, 1)))
    |> Map.new()
    |> Map.merge(named)
  end

  defp describe(org, {{group, connect}, people}) do
    case Client.call_optional(:data_policy_describe_people, [
           org.salix_tenant_id,
           group,
           connect,
           Enum.map(people, &elem(&1, 1))
         ]) do
      {:ok, %{} = described} ->
        for {key, user} <- people, person = described[user], is_map(person) do
          {key, present(person["name"]) || present(person["email"])}
        end

      _unavailable ->
        []
    end
  end

  # ---- Adding up ----

  @doc """
  The page from Salix's `usage` (rows by day, Group, Conversation, model,
  person and account, each day's tokens of the year, and names) and the
  context: `query`, `slug`, `swarm`, `swarms` (by Group), `members` (names
  by person) and `dimensions`.
  """
  def build(usage, ctx) do
    %{query: query} = ctx
    rows = Enum.map(usage.rows, &Map.put(&1, :day, date(&1.day)))
    key = fn row, by -> key(row, by, ctx.swarms) end

    scoped =
      if query.only,
        do: Enum.filter(rows, &(key.(&1, query.only.by) == query.only.key)),
        else: rows

    listed = MapSet.new(query.listed)
    in_period = Enum.filter(scoped, &MapSet.member?(listed, &1.day))
    shown = if query.day, do: Enum.filter(in_period, &(&1.day == query.day)), else: in_period
    by_day = Enum.group_by(in_period, & &1.day)
    since = since(usage.recorded_from, query)

    %{
      "project" => ctx.swarm,
      "days" => query.days,
      "day" => query.day && Date.to_iso8601(query.day),
      "only" =>
        query.only &&
          %{
            "by" => query.only.by,
            "key" => query.only.key,
            "name" => name(query.only.by, query.only.key, usage.names, ctx)
          },
      "total" => sum(shown),
      "previous" => previous(scoped, query, since),
      "daily" =>
        Enum.map(query.listed, fn day ->
          Map.put(sum(by_day[day] || []), "day", Date.to_iso8601(day))
        end),
      "breakdowns" =>
        ctx.dimensions
        |> Enum.reject(&(&1 == "conversations" and usage.conversations == false))
        |> Enum.map(&breakdown(&1, shown, by_day, usage.names, ctx, since)),
      "year" => year(usage, scoped, ctx),
      "refreshed_at" => usage.refreshed_at && DateTime.to_iso8601(usage.refreshed_at)
    }
  end

  defp key(row, "models", _swarms), do: row.model
  defp key(row, "conversations", _swarms), do: row.conversation_id
  defp key(row, "swarms", swarms), do: get_in(swarms, [row.group_id, "id"]) || ""
  defp key(row, "members", _swarms), do: row.requester
  defp key(row, "accounts", _swarms), do: row.account_id

  # When people and accounts began to be recorded, if inside the span shown.
  defp since(recorded_from, query) do
    first = List.first(query.listed)

    case recorded_from do
      nil ->
        query.today

      %DateTime{} = at ->
        day = at |> DateTime.add(query.offset * 60, :second) |> DateTime.to_date()
        if Date.compare(day, first) == :gt, do: day
    end
  end

  # The days before are comparable only when all of them are recorded alike.
  defp previous(_scoped, %{day: day}, _since) when day != nil, do: nil

  defp previous(scoped, query, since) do
    if query.only && query.only.by in @admin_dimensions && since != nil do
      nil
    else
      first = List.first(query.listed)

      scoped
      |> Enum.filter(
        &(Date.compare(&1.day, first) == :lt and Date.compare(&1.day, query.from) != :lt)
      )
      |> sum()
    end
  end

  defp breakdown(by, shown, by_day, names, ctx, since) do
    key = fn row -> key(row, by, ctx.swarms) end
    groups = Enum.group_by(shown, key)

    items =
      groups
      |> Enum.map(fn {id, rows} -> {id, sum(rows)} end)
      |> Enum.map(fn {id, total} ->
        total
        |> Map.put("key", id)
        |> Map.put("name", name(by, id, names, ctx))
        |> Map.merge(link(by, id, groups[id], names, ctx))
      end)
      |> Enum.sort_by(&{&1["key"] == "", -&1["cost"], -&1["input"] - &1["output"]})

    {listed, rest} = Enum.split(items, @listed)
    top = items |> Enum.take(if length(items) > @series, do: @series - 1, else: @series)
    top_keys = Enum.map(top, & &1["key"])
    series = if length(items) > length(top), do: top_keys ++ [nil], else: top_keys
    top_set = MapSet.new(top_keys)

    %{
      "by" => by,
      "items" => listed,
      "rest" => if(rest == [], do: nil, else: add_sums(rest)),
      "since" => if(by in @admin_dimensions && since, do: Date.to_iso8601(since)),
      "series" => series,
      "daily" =>
        Enum.map(ctx.query.listed, fn day ->
          rows = by_day[day] || []

          Enum.map(series, fn
            nil -> rows |> Enum.reject(&MapSet.member?(top_set, key.(&1))) |> cost()
            id -> rows |> Enum.filter(&(key.(&1) == id)) |> cost()
          end)
        end)
    }
  end

  defp name(_by, "", _names, _ctx), do: nil
  defp name("models", id, names, _ctx), do: names.models[id] || id
  defp name("conversations", id, names, _ctx), do: names.conversations[id]

  defp name("swarms", id, _names, ctx),
    do: Enum.find_value(Map.values(ctx.swarms), &(&1["id"] == id && &1["name"]))

  defp name("members", id, _names, ctx), do: ctx.members[id] || fallback(id)
  defp name("accounts", id, names, _ctx), do: names.accounts[id]

  # A person nobody could name keeps the last part of their id.
  defp fallback(id), do: id |> String.split("|") |> List.last()

  defp link("conversations", "", _rows, _names, _ctx), do: %{"detail" => nil, "href" => nil}

  defp link("conversations", id, [row | _], _names, ctx) do
    swarm = ctx.swarms[row.group_id]

    %{
      "detail" => if(ctx.swarm == nil && swarm, do: swarm["name"]),
      "href" => swarm && "/orgs/#{ctx.slug}/projects/#{swarm["id"]}/tasks/#{URI.encode(id)}"
    }
  end

  defp link(_by, _id, _rows, _names, _ctx), do: %{"detail" => nil, "href" => nil}

  # Each day's tokens: Salix's days, already of the one entry, and CMFT turns.
  defp year(usage, scoped, ctx) do
    %{query: query} = ctx
    cmft = Enum.filter(scoped, &Map.has_key?(&1, :cmft))

    days =
      usage.year
      |> Enum.map(&Map.put(&1, :day, date(&1.day)))
      |> Kernel.++(cmft)
      |> Enum.group_by(& &1.day)
      |> Enum.map(fn {day, rows} ->
        %{"day" => Date.to_iso8601(day), "tokens" => Enum.sum(Enum.map(rows, &tokens/1))}
      end)
      |> Enum.filter(&(&1["tokens"] > 0 and &1["day"] >= Date.to_iso8601(query.year_from)))
      |> Enum.sort_by(& &1["day"])

    %{
      "from" => Date.to_iso8601(query.year_from),
      "to" => Date.to_iso8601(query.today),
      "days" => days
    }
  end

  defp tokens(%{tokens: tokens}), do: int(tokens)
  defp tokens(row), do: int(row.input) + int(row.output)

  defp sum(rows), do: rows |> Enum.map(&sums/1) |> add_sums()

  defp sums(row), do: Map.new(@sums, &{Atom.to_string(&1), Map.get(row, &1) || 0})

  defp add_sums(sums) do
    Enum.reduce(sums, Map.new(@sums, &{Atom.to_string(&1), 0}), fn one, acc ->
      Map.new(acc, fn {k, v} -> {k, v + (one[k] || 0)} end)
    end)
    |> Map.update!("cost", &(&1 / 1))
  end

  defp cost(rows), do: rows |> Enum.map(&(&1.cost || 0)) |> Enum.sum() |> Kernel./(1)

  defp date(%Date{} = date), do: date
  defp date(text) when is_binary(text), do: Date.from_iso8601!(text)

  defp int(nil), do: 0
  defp int(%Decimal{} = n), do: Decimal.to_integer(n)
  defp int(n) when is_integer(n), do: n
  defp int(n) when is_float(n), do: trunc(n)

  defp present(text) when is_binary(text) and text != "", do: text
  defp present(_text), do: nil
end
