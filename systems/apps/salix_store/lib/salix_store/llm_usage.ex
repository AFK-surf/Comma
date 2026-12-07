defmodule SalixStore.LLMUsage do
  @moduledoc """
  The metered model calls of Comma for Teams Groups, added up by the hour:
  one row per Group, hour, Session, model, person (`requester`, an encoded
  principal) and model account. An empty text is none of them.

  ClickHouse keeps the calls and cannot be read by Group within a bound, so
  `SalixWeb.LLMUsageRollup` reads one UTC day of every Group at once and
  replaces that day here (`claim/1`, `replace/3`). The table is a disposable
  projection. A day is read again until a day after it ended, when late rows
  have arrived, and then it is settled. `report/4` reads a span of it by
  index.
  """

  import Ecto.Query

  alias SalixStore.Repo

  @kept_days 366
  @refresh_s 300
  @claim_s 120
  @settle_s 86_400
  @max_backoff 8
  @batch 1_000
  @max_rows 50_000
  @sums ~w(calls unpriced_calls input output cache_read cache_write cost)a

  defmodule Hour do
    @moduledoc "One row of the usage projection."
    use Ecto.Schema

    @primary_key false
    schema "salix_llm_usage_hours" do
      field(:day, :date, primary_key: true)
      field(:key, :string, primary_key: true)
      field(:tenant_id, :string)
      field(:group_id, :string)
      field(:hour, :utc_datetime)
      field(:session_id, :string, default: "")
      field(:conversation_id, :string, default: "")
      field(:model, :string, default: "")
      field(:requester, :string, default: "")
      field(:account_id, :string, default: "")
      field(:calls, :integer, default: 0)
      field(:unpriced_calls, :integer, default: 0)
      field(:input, :integer, default: 0)
      field(:output, :integer, default: 0)
      field(:cache_read, :integer, default: 0)
      field(:cache_write, :integer, default: 0)
      field(:cost, :float, default: 0.0)
    end
  end

  @columns Hour.__schema__(:fields)

  @doc """
  Claims the latest day that is due: `{:ok, %{day, claim}}` or `:none`. A
  claim is valid for two minutes; another node then may take the day.
  """
  @spec claim(DateTime.t()) ::
          {:ok, %{day: Date.t(), claim: String.t()}} | :none | {:error, term()}
  def claim(now) do
    today = DateTime.to_date(now)
    claim = SystemsRuntime.Proc.uuid()

    case Repo.query(
           """
           WITH due AS (
             SELECT d::date AS day
             FROM generate_series($1::date - #{@kept_days - 1}, $1::date, '1 day') AS d
             LEFT JOIN salix_llm_usage_days s ON s.day = d::date
             WHERE s.day IS NULL OR (NOT s.settled AND s.due_at <= $2)
             ORDER BY d DESC LIMIT 1
           )
           INSERT INTO salix_llm_usage_days AS s (day, due_at, claim)
           SELECT day, $3, $4 FROM due
           ON CONFLICT (day) DO UPDATE SET due_at = EXCLUDED.due_at, claim = EXCLUDED.claim
             WHERE NOT s.settled AND s.due_at <= $2
           RETURNING day
           """,
           [today, now, DateTime.add(now, @claim_s, :second), claim]
         ) do
      {:ok, %{rows: [[day]]}} -> {:ok, %{day: day, claim: claim}}
      {:ok, %{rows: []}} -> :none
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Replaces the claimed day with `rows` and says when it is due again, or that
  it is settled. Only rows that differ are written. `{:error, :claim_lost}`
  when another node took the day meanwhile.
  """
  @spec replace(%{day: Date.t(), claim: String.t()}, [map()], DateTime.t()) ::
          :ok | {:error, term()}
  def replace(%{day: day, claim: claim}, rows, now) do
    ended = DateTime.new!(Date.add(day, 1), ~T[00:00:00], "Etc/UTC")
    settled = DateTime.diff(now, ended) >= @settle_s
    wanted = Map.new(rows, fn row -> row |> put_key(day) |> then(&{&1.key, &1}) end)

    recorded_from =
      rows
      |> Enum.filter(&(&1[:recorded] == true))
      |> Enum.map(& &1.hour)
      |> Enum.min(DateTime, fn -> nil end)

    Repo.transaction(
      fn ->
        {fenced, _} =
          Repo.update_all(
            from(d in "salix_llm_usage_days", where: d.day == ^day and d.claim == ^claim),
            set: [
              settled: settled,
              refreshed_at: now,
              due_at: DateTime.add(now, @refresh_s, :second),
              claim: nil,
              failures: 0,
              recorded_from: recorded_from
            ]
          )

        if fenced != 1, do: Repo.rollback(:claim_lost)

        held = Map.new(Repo.all(from(h in Hour, where: h.day == ^day)), &{&1.key, fields(&1)})

        held
        |> Map.keys()
        |> Enum.reject(&is_map_key(wanted, &1))
        |> Enum.chunk_every(@batch)
        |> Enum.each(&Repo.delete_all(from(h in Hour, where: h.day == ^day and h.key in ^&1)))

        wanted
        |> Enum.reject(fn {key, row} -> held[key] == row end)
        |> Enum.map(&elem(&1, 1))
        |> Enum.chunk_every(@batch)
        |> Enum.each(
          &Repo.insert_all(Hour, &1,
            on_conflict: {:replace, [:conversation_id, :requester | @sums]},
            conflict_target: [:day, :key]
          )
        )
      end,
      timeout: 120_000
    )
    |> case do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Gives a claimed day back after a failed read; each failure in a row waits longer."
  @spec failed(%{day: Date.t(), claim: String.t()}, DateTime.t()) :: :ok
  def failed(%{day: day, claim: claim}, now) do
    Repo.query(
      """
      UPDATE salix_llm_usage_days
      SET claim = NULL, failures = failures + 1,
          due_at = $3::timestamptz + (#{@refresh_s} * power(2, LEAST(failures, #{@max_backoff}))) * interval '1 second'
      WHERE day = $1 AND claim = $2
      """,
      [day, claim, now]
    )

    :ok
  end

  @doc "Deletes the days older than a year."
  @spec prune(DateTime.t()) :: :ok
  def prune(now) do
    first = now |> DateTime.to_date() |> Date.add(1 - @kept_days)
    Repo.delete_all(from(h in Hour, where: h.day < ^first))
    Repo.delete_all(from(d in "salix_llm_usage_days", where: d.day < ^first))
    :ok
  end

  @doc """
  The Conversation each Session works in, of those that work in one only:
  `%{{group_id, session_id} => conversation_id}`.
  A Session that only delegates a Task (the Router's) does not work in it.
  """
  @spec conversations([{String.t(), String.t()}]) ::
          {:ok, %{{String.t(), String.t()} => String.t()}} | {:error, term()}
  def conversations(sessions) do
    sessions
    |> Enum.uniq()
    |> Enum.chunk_every(@batch)
    |> Enum.reduce_while({:ok, %{}}, fn batch, {:ok, found} ->
      {groups, ids} = Enum.unzip(batch)

      case Repo.query(
             """
             SELECT p.group_id, p.session_id, p.conversation_id, p.payload
             FROM unnest($1::text[], $2::text[]) AS s(group_id, session_id)
             JOIN salix_conversation_participants p
               ON p.group_id = s.group_id AND p.session_id = s.session_id
             WHERE p.session_id IS NOT NULL AND p.deleted_at IS NULL
             """,
             [groups, ids]
           ) do
        {:ok, %{rows: rows}} -> {:cont, {:ok, Map.merge(found, sole_conversations(rows))}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp sole_conversations(rows) do
    rows
    |> Enum.reject(fn [_group, _session, _conversation, payload] ->
      :erlang.binary_to_term(payload, [:safe])["role_label"] == "delegator"
    end)
    |> Enum.group_by(fn [group, session | _] -> {group, session} end, &Enum.at(&1, 2))
    |> Enum.flat_map(fn {session, conversations} ->
      case Enum.uniq(conversations) do
        [one] -> [{session, one}]
        _ -> []
      end
    end)
    |> Map.new()
  end

  @doc """
  The usage of the tenant's `group_ids` from `from` until `to`, added up by
  day (of a clock `offset` minutes east of UTC), Group, Conversation, model,
  person and account. A span with more than #{@max_rows} of them is added up
  without Conversations, and `conversations` is then false.

  Also each day's tokens since `year_from` (`year`), of the one Group, model,
  person, account or Conversation `only` names (`{field, key}`), when the projection last
  read a day, and since when people and accounts are recorded.
  """
  @spec report(String.t(), [String.t()], map()) :: {:ok, map()} | {:error, term()}
  def report(
        tenant_id,
        group_ids,
        %{
          from: %DateTime{} = from,
          to: %DateTime{} = to,
          year_from: %DateTime{} = year_from,
          offset: offset
        } = query
      )
      when is_binary(tenant_id) and is_list(group_ids) and offset in -840..840 do
    scope = from(h in Hour, where: h.tenant_id == ^tenant_id and h.group_id in ^group_ids)
    span = where(scope, [h], h.hour >= ^from and h.hour < ^to)

    {rows, conversations} =
      case cube(span, offset, true) do
        rows when length(rows) > @max_rows -> {cube(span, offset, false), false}
        rows -> {rows, true}
      end

    if length(rows) > @max_rows do
      {:error, :too_much_usage}
    else
      {:ok,
       %{
         rows: rows,
         conversations: conversations,
         year:
           scope
           |> where([h], h.hour >= ^year_from and h.hour < ^to)
           |> only(query[:only])
           |> year(offset),
         refreshed_at:
           Repo.one(
             from(d in "salix_llm_usage_days",
               select: type(max(d.refreshed_at), :utc_datetime_usec)
             )
           ),
         recorded_from:
           Repo.one(
             from(d in "salix_llm_usage_days", select: type(min(d.recorded_from), :utc_datetime))
           )
       }}
    end
  end

  def report(_tenant_id, _group_ids, _span), do: {:error, :invalid_span}

  # The day of an hour on the reader's clock.
  defmacrop local_day(hour, offset) do
    quote do
      fragment(
        "((? AT TIME ZONE 'UTC') AT TIME ZONE 'UTC' + ? * interval '1 minute')::date",
        unquote(hour),
        unquote(offset)
      )
    end
  end

  defp cube(span, offset, conversations) do
    rows =
      from(h in span,
        select: %{
          day: selected_as(local_day(h.hour, ^offset), :local_day),
          group_id: h.group_id,
          model: h.model,
          requester: h.requester,
          account_id: h.account_id,
          calls: type(sum(h.calls), :integer),
          unpriced_calls: type(sum(h.unpriced_calls), :integer),
          input: type(sum(h.input), :integer),
          output: type(sum(h.output), :integer),
          cache_read: type(sum(h.cache_read), :integer),
          cache_write: type(sum(h.cache_write), :integer),
          cost: sum(h.cost)
        },
        limit: @max_rows + 1
      )

    if conversations do
      rows
      |> group_by(
        [h],
        [
          selected_as(:local_day),
          h.group_id,
          h.model,
          h.requester,
          h.account_id,
          h.conversation_id
        ]
      )
      |> select_merge([h], %{conversation_id: h.conversation_id})
    else
      rows
      |> group_by([h], [selected_as(:local_day), h.group_id, h.model, h.requester, h.account_id])
      |> select_merge([h], %{conversation_id: ""})
    end
    |> Repo.all()
  end

  # The year is of the one entry the page shows, when it shows one.
  defp only(scope, {field, key})
       when field in [:group_id, :model, :requester, :account_id, :conversation_id] and
              is_binary(key),
       do: where(scope, [h], field(h, ^field) == ^key)

  defp only(scope, _all), do: scope

  # At most one row a day.
  defp year(scope, offset) do
    from(h in scope,
      group_by: selected_as(:local_day),
      select: %{
        day: selected_as(local_day(h.hour, ^offset), :local_day),
        tokens: type(sum(h.input) + sum(h.output), :integer)
      }
    )
    |> Repo.all()
  end

  @doc "The tokens of one Group since `from`, for its overview."
  @spec totals(String.t(), String.t(), DateTime.t()) :: {:ok, map()}
  def totals(tenant_id, group_id, %DateTime{} = from) do
    {:ok,
     Repo.one(
       from(h in Hour,
         where: h.tenant_id == ^tenant_id and h.group_id == ^group_id and h.hour >= ^from,
         select: %{
           "input" => type(coalesce(sum(h.input), 0), :integer),
           "output" => type(coalesce(sum(h.output), 0), :integer),
           "cache_read" => type(coalesce(sum(h.cache_read), 0), :integer),
           "cache_write" => type(coalesce(sum(h.cache_write), 0), :integer)
         }
       )
     )}
  end

  # A row is the same one after its Conversation or its person was found.
  defp put_key(row, day) do
    key =
      [row.tenant_id, row.group_id, DateTime.to_unix(row.hour), row.session_id, row.model] ++
        [row.recorded_requester, row.account_id]

    digest =
      :crypto.hash(:sha256, :erlang.term_to_binary(key)) |> Base.url_encode64(padding: false)

    row
    |> Map.take(@columns)
    |> Map.merge(%{day: day, key: digest})
    |> then(&fields(struct!(Hour, &1)))
  end

  defp fields(%Hour{} = hour), do: Map.take(hour, @columns)
end
