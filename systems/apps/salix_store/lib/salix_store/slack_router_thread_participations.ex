defmodule SalixStore.SlackRouterThreadParticipations do
  @moduledoc """
  Durable state of a Router bot's Slack thread participation.

  One exact `(group, connect, workspace, bot, channel, thread)` row stores
  `participating`, `not_participating`, `left`, or `yielded`; an absent or expired
  row means `unknown`. Participating rows use a 30-day TTL renewed on write
  (`mark_participating/7`, `mark_mentioned/7`); read hits (`status/7`) never
  renew it. Confirmed not-participating rows use a fixed 24-hour TTL that reads
  never renew. A Router that left a thread on request (`mark_left/6`) is stored
  as `left` with a fixed 30-day TTL. While the leave is active, only a new human
  mention can restore participation. History observations and outbound replies
  cannot undo a leave.

  A person may address one other Slack user in a thread this Router continues
  (`record_pending_handoff/3`). When that user's app then replies,
  `confirm_yield/3` stores `yielded` for the rest of the participation TTL:
  unmentioned replies no longer continue the thread, and sends stay allowed.
  Only a later human mention restores participation. `address_ts_us` and
  `status_ts_us` are Slack message times, and they order the pending address,
  the Router's replies, the yield, and the restoring mention strictly: a late or
  repeated callback cannot undo a newer transition. A leave ends a pending
  handoff and keeps the newest time stored before it. It sets no time of its
  own, so a leave with no timed write before it has no such bound.

  `lookup_state/2` and `lookup_status/7` report a failed read as an error.
  Router callbacks fail on it, so Slack retries them. Ambient observation is
  best effort, and stores nothing for a thread it cannot read.

  The original `expires_at` column also supports historical participation rows.
  An active leave or yield takes precedence over that column.
  """

  require Logger

  alias SalixStore.Repo

  @participating_ttl_days 30
  @not_participating_ttl_hours 24
  @left_ttl_days 30
  @default_query_timeout_ms 250
  @default_cleanup_limit 1_000
  @max_cleanup_limit 10_000

  # A write at Slack time $8 ends a handoff addressed at or before it. A mention
  # without a time ends any; an untimed reply or history observation ends none.
  # A lapsed row keeps none.
  @keep_pending_sql "(p.participation_status = 'participating' AND (p.expires_at > EXCLUDED.last_active_at OR p.status_expires_at > EXCLUDED.last_active_at) AND (p.address_ts_us > $8::bigint OR ($8::bigint IS NULL AND NOT $7)))"

  @mark_participating_sql """
  WITH cache_clock AS (
    SELECT timezone('UTC', clock_timestamp()) AS now
  )
  INSERT INTO slack_router_thread_participations AS p (
    group_id,
    connect_id,
    workspace_id,
    bot_user_id,
    channel_id,
    thread_ts,
    participation_status,
    last_active_at,
    expires_at,
    status_expires_at,
    status_ts_us
  )
  SELECT
    $1, $2, $3, $4, $5, $6,
    'participating',
    cache_clock.now,
    cache_clock.now + interval '#{@participating_ttl_days} days',
    cache_clock.now + interval '#{@participating_ttl_days} days',
    $8::bigint
  FROM cache_clock
  ON CONFLICT (group_id, connect_id, workspace_id, bot_user_id, channel_id, thread_ts)
  DO UPDATE SET
    participation_status = 'participating',
    last_active_at = GREATEST(p.last_active_at, EXCLUDED.last_active_at),
    expires_at = GREATEST(p.expires_at, EXCLUDED.expires_at),
    status_expires_at =
      GREATEST(COALESCE(p.status_expires_at, p.expires_at), EXCLUDED.status_expires_at),
    pending_recipient_id = CASE WHEN #{@keep_pending_sql} THEN p.pending_recipient_id END,
    address_ts_us = CASE WHEN #{@keep_pending_sql} THEN p.address_ts_us END,
    status_ts_us = GREATEST(p.status_ts_us, $8::bigint)
  WHERE p.participation_status NOT IN ('left', 'yielded')
     OR p.status_expires_at <= EXCLUDED.last_active_at
     OR ($7 AND ($8::bigint IS NULL OR COALESCE(p.status_ts_us, 0) < $8::bigint))
  """

  @mark_not_participating_sql """
  WITH cache_clock AS (
    SELECT timezone('UTC', clock_timestamp()) AS now
  )
  INSERT INTO slack_router_thread_participations (
    group_id,
    connect_id,
    workspace_id,
    bot_user_id,
    channel_id,
    thread_ts,
    participation_status,
    last_active_at,
    expires_at,
    status_expires_at
  )
  SELECT
    $1, $2, $3, $4, $5, $6,
    'not_participating',
    cache_clock.now,
    cache_clock.now,
    cache_clock.now + interval '#{@not_participating_ttl_hours} hours'
  FROM cache_clock
  ON CONFLICT (group_id, connect_id, workspace_id, bot_user_id, channel_id, thread_ts)
  DO UPDATE SET
    participation_status = 'not_participating',
    last_active_at = EXCLUDED.last_active_at,
    expires_at = EXCLUDED.expires_at,
    status_expires_at = EXCLUDED.status_expires_at,
    pending_recipient_id = NULL,
    address_ts_us = NULL
  WHERE slack_router_thread_participations.expires_at <= EXCLUDED.last_active_at
    AND (
      slack_router_thread_participations.participation_status = 'not_participating'
      OR COALESCE(
        slack_router_thread_participations.status_expires_at,
        slack_router_thread_participations.expires_at
      ) <= EXCLUDED.last_active_at
    )
  RETURNING participation_status
  """

  # Unconditional: leaving overrides a participating row. `expires_at` is the
  # observation time, as for not-participating rows, so neither runtime renews it.
  # The leave has no Slack time of its own, and keeps the row's `status_ts_us`.
  @mark_left_sql """
  WITH cache_clock AS (
    SELECT timezone('UTC', clock_timestamp()) AS now
  )
  INSERT INTO slack_router_thread_participations (
    group_id,
    connect_id,
    workspace_id,
    bot_user_id,
    channel_id,
    thread_ts,
    participation_status,
    last_active_at,
    expires_at,
    status_expires_at
  )
  SELECT
    $1, $2, $3, $4, $5, $6,
    'left',
    cache_clock.now,
    cache_clock.now,
    cache_clock.now + interval '#{@left_ttl_days} days'
  FROM cache_clock
  ON CONFLICT (group_id, connect_id, workspace_id, bot_user_id, channel_id, thread_ts)
  DO UPDATE SET
    participation_status = 'left',
    last_active_at = EXCLUDED.last_active_at,
    expires_at = EXCLUDED.expires_at,
    status_expires_at = EXCLUDED.status_expires_at,
    pending_recipient_id = NULL,
    address_ts_us = NULL
  """

  # The caller has established that this Router continues the thread, so an
  # absent or lapsed row becomes participating. A live row keeps its TTL: being
  # addressed past is not activity. An active leave or yield, a newer address,
  # and a newer transition all win.
  @record_pending_handoff_sql """
  WITH cache_clock AS (
    SELECT timezone('UTC', clock_timestamp()) AS now
  )
  INSERT INTO slack_router_thread_participations AS p (
    group_id, connect_id, workspace_id, bot_user_id, channel_id, thread_ts,
    participation_status, last_active_at, expires_at, status_expires_at,
    pending_recipient_id, address_ts_us
  )
  SELECT
    $1, $2, $3, $4, $5, $6, 'participating', cache_clock.now,
    cache_clock.now + interval '#{@participating_ttl_days} days',
    cache_clock.now + interval '#{@participating_ttl_days} days',
    $7, $8
  FROM cache_clock
  ON CONFLICT (group_id, connect_id, workspace_id, bot_user_id, channel_id, thread_ts)
  DO UPDATE SET
    participation_status = 'participating',
    last_active_at = EXCLUDED.last_active_at,
    expires_at = CASE WHEN p.expires_at > EXCLUDED.last_active_at
      THEN p.expires_at ELSE EXCLUDED.expires_at END,
    status_expires_at = CASE WHEN p.expires_at > EXCLUDED.last_active_at
      THEN p.status_expires_at ELSE EXCLUDED.status_expires_at END,
    pending_recipient_id = EXCLUDED.pending_recipient_id,
    address_ts_us = EXCLUDED.address_ts_us
  WHERE (p.participation_status NOT IN ('left', 'yielded')
         OR p.status_expires_at <= EXCLUDED.last_active_at)
    AND COALESCE(p.address_ts_us, 0) <= EXCLUDED.address_ts_us
    AND COALESCE(p.status_ts_us, 0) < EXCLUDED.address_ts_us
  """

  # `expires_at` is the observation time, as for a leave. The yield lasts for
  # what was left of the participation, at most 30 days.
  @confirm_yield_sql """
  WITH cache_clock AS (
    SELECT timezone('UTC', clock_timestamp()) AS now
  )
  UPDATE slack_router_thread_participations AS p
  SET
    participation_status = 'yielded',
    expires_at = cache_clock.now,
    status_expires_at = LEAST(
      GREATEST(COALESCE(p.status_expires_at, p.expires_at), cache_clock.now),
      cache_clock.now + interval '#{@participating_ttl_days} days'
    ),
    pending_recipient_id = NULL,
    address_ts_us = NULL,
    status_ts_us = $8
  FROM cache_clock
  WHERE (p.group_id, p.connect_id, p.workspace_id, p.bot_user_id, p.channel_id, p.thread_ts) =
        ($1, $2, $3, $4, $5, $6)
    AND p.participation_status = 'participating'
    AND (p.expires_at > cache_clock.now OR p.status_expires_at > cache_clock.now)
    AND p.pending_recipient_id = $7
    AND p.address_ts_us < $8
    AND COALESCE(p.status_ts_us, 0) < $8
  """

  @status_sql """
  WITH cache_clock AS (
    SELECT timezone('UTC', clock_timestamp()) AS now
  )
  SELECT
    status,
    CASE WHEN status = 'participating' THEN pending_recipient_id END,
    CASE WHEN status = 'participating' THEN address_ts_us END
  FROM (
  SELECT
    CASE
      WHEN participation.participation_status NOT IN ('left', 'yielded')
        AND (
          participation.expires_at > cache_clock.now
          OR (
            participation.participation_status = 'participating'
            AND COALESCE(participation.status_expires_at, participation.expires_at) > cache_clock.now
          )
        )
      THEN 'participating'
      WHEN participation.participation_status IN ('not_participating', 'left', 'yielded')
        AND participation.expires_at <= cache_clock.now
        AND COALESCE(participation.status_expires_at, participation.expires_at) > cache_clock.now
      THEN participation.participation_status
      ELSE 'unknown'
    END AS status,
    participation.pending_recipient_id,
    participation.address_ts_us
  FROM slack_router_thread_participations AS participation, cache_clock
  WHERE participation.group_id = $1
    AND participation.connect_id = $2
    AND participation.workspace_id = $3
    AND participation.bot_user_id = $4
    AND participation.channel_id = $5
    AND participation.thread_ts = $6
  ) AS read
  """

  @cleanup_sql """
  WITH expired AS (
    SELECT
      group_id,
      connect_id,
      workspace_id,
      bot_user_id,
      channel_id,
      thread_ts
    FROM slack_router_thread_participations
    WHERE status_expires_at <= timezone('UTC', statement_timestamp())
      AND expires_at <= timezone('UTC', statement_timestamp())
    ORDER BY
      status_expires_at,
      group_id,
      connect_id,
      workspace_id,
      bot_user_id,
      channel_id,
      thread_ts
    LIMIT $1
    FOR UPDATE SKIP LOCKED
  )
  DELETE FROM slack_router_thread_participations AS participation
  USING expired
  WHERE participation.group_id = expired.group_id
    AND participation.connect_id = expired.connect_id
    AND participation.workspace_id = expired.workspace_id
    AND participation.bot_user_id = expired.bot_user_id
    AND participation.channel_id = expired.channel_id
    AND participation.thread_ts = expired.thread_ts
  """

  @cleanup_legacy_rows_sql """
  WITH expired AS (
    SELECT
      group_id,
      connect_id,
      workspace_id,
      bot_user_id,
      channel_id,
      thread_ts
    FROM slack_router_thread_participations
    WHERE status_expires_at IS NULL
      AND expires_at <= timezone('UTC', statement_timestamp())
    ORDER BY expires_at, group_id, connect_id, workspace_id, bot_user_id, channel_id, thread_ts
    LIMIT $1
    FOR UPDATE SKIP LOCKED
  )
  DELETE FROM slack_router_thread_participations AS participation
  USING expired
  WHERE participation.group_id = expired.group_id
    AND participation.connect_id = expired.connect_id
    AND participation.workspace_id = expired.workspace_id
    AND participation.bot_user_id = expired.bot_user_id
    AND participation.channel_id = expired.channel_id
    AND participation.thread_ts = expired.thread_ts
  """

  @typedoc "One part of the exact `(group, connect, workspace, bot, channel, thread)` key."
  @type id :: String.t()
  @type status :: :participating | :not_participating | :left | :yielded | :unknown
  @type state :: %{status: status, pending_recipient_id: id | nil, address_ts_us: integer() | nil}

  @doc """
  Mark one exact Router-thread identity as participating. It never undoes an
  active leave or yield, and says which one stands. The Router's own reply at
  Slack time `ts_us` ends a handoff addressed before it, and an address older
  than that reply records nothing later.
  """
  @spec mark_participating(id, id, id, id, id, id, non_neg_integer() | nil) ::
          :ok | {:error, :invalid_identity | :thread_left | :thread_yielded | term()}
  def mark_participating(group, connect, workspace, bot, channel, thread, ts_us \\ nil),
    do: write_participating([group, connect, workspace, bot, channel, thread], false, ts_us)

  @doc """
  Restore participation after a new human mention at Slack time `ts_us`. A
  mention that is not newer than the active leave or yield changes nothing and
  is `:ok`.
  """
  @spec mark_mentioned(id, id, id, id, id, id, non_neg_integer() | nil) ::
          :ok | {:error, :invalid_identity | term()}
  def mark_mentioned(group, connect, workspace, bot, channel, thread, ts_us \\ nil),
    do: write_participating([group, connect, workspace, bot, channel, thread], true, ts_us)

  defp write_participating(identity, rejoin?, ts_us) do
    if valid_identity?(identity) and (is_nil(ts_us) or is_integer(ts_us)) do
      safe_query(fn ->
        case Repo.query(@mark_participating_sql, identity ++ [rejoin?, ts_us],
               timeout: @default_query_timeout_ms
             ) do
          {:ok, %{num_rows: 0}} when not rejoin? -> {:error, standing_status(identity)}
          {:ok, _result} -> :ok
          {:error, reason} -> {:error, reason}
        end
      end)
    else
      {:error, :invalid_identity}
    end
  end

  defp status_atom("participating"), do: :participating
  defp status_atom("not_participating"), do: :not_participating
  defp status_atom("left"), do: :left
  defp status_atom("yielded"), do: :yielded
  defp status_atom("unknown"), do: :unknown

  defp standing_status(identity) do
    if match?({:ok, %{status: :yielded}}, lookup_state(identity)),
      do: :thread_yielded,
      else: :thread_left
  end

  @doc """
  Record that a person addressed only `recipient_id`, at Slack time
  `address_ts_us`, in the thread `identity` that this Router continues. A
  superseded write is `:ok` and changes nothing.
  """
  @spec record_pending_handoff([id], id, non_neg_integer()) ::
          :ok | {:error, :invalid_identity | term()}
  def record_pending_handoff(identity, recipient_id, address_ts_us) do
    with {:ok, _result} <-
           handoff_query(@record_pending_handoff_sql, identity, recipient_id, address_ts_us),
         do: :ok
  end

  @doc """
  Yield the thread `identity` when the addressed recipient replied at Slack
  time `reply_ts_us`. Returns the status that holds afterwards: `:yielded`, or
  what a concurrent leave, mention, or newer address left in place.
  """
  @spec confirm_yield([id], id, non_neg_integer()) ::
          {:ok, status} | {:error, :invalid_identity | term()}
  def confirm_yield(identity, recipient_id, reply_ts_us) do
    case handoff_query(@confirm_yield_sql, identity, recipient_id, reply_ts_us) do
      {:ok, %{num_rows: 1}} -> {:ok, :yielded}
      {:ok, _lost} -> with {:ok, state} <- lookup_state(identity), do: {:ok, state.status}
      {:error, reason} -> {:error, reason}
    end
  end

  defp handoff_query(sql, identity, recipient_id, ts_us) do
    if valid_identity?([recipient_id | identity]) and is_integer(ts_us) do
      safe_query(fn ->
        Repo.query(sql, identity ++ [recipient_id, ts_us], timeout: @default_query_timeout_ms)
      end)
    else
      {:error, :invalid_identity}
    end
  end

  @doc "Compatibility name for `mark_participating/6`."
  def record(group_id, connect_id, workspace_id, bot_user_id, channel_id, thread_ts),
    do: mark_participating(group_id, connect_id, workspace_id, bot_user_id, channel_id, thread_ts)

  @doc """
  Mark one exact Router-thread identity as left: not participating for a fixed
  30 days, whatever it was. The leave ends a pending handoff. It carries no
  Slack time: it keeps the newest time a timed write stored before it (the
  Router's goodbye reply, for one), and only a human mention newer than that
  time restores participation. A row with no such time has no bound, so any
  new human mention restores it.
  """
  @spec mark_left(id, id, id, id, id, id) :: :ok | {:error, :invalid_identity | term()}
  def mark_left(group, connect, workspace, bot, channel, thread),
    do: write_left([group, connect, workspace, bot, channel, thread])

  @doc "Mark one exact Router-thread identity as confirmed not participating."
  @spec mark_not_participating(
          String.t(),
          String.t(),
          String.t(),
          String.t(),
          String.t(),
          String.t()
        ) ::
          {:ok, status} | {:error, :invalid_identity | term()}
  def mark_not_participating(
        group_id,
        connect_id,
        workspace_id,
        bot_user_id,
        channel_id,
        thread_ts
      ) do
    identity = [group_id, connect_id, workspace_id, bot_user_id, channel_id, thread_ts]

    if valid_identity?(identity) do
      safe_query(fn ->
        case Repo.query(@mark_not_participating_sql, identity, timeout: @default_query_timeout_ms) do
          {:ok, %{rows: [["not_participating"]]}} ->
            {:ok, :not_participating}

          # A concurrent mention or leave can reject the negative observation.
          {:ok, %{num_rows: 0, rows: []}} ->
            {:ok, status(group_id, connect_id, workspace_id, bot_user_id, channel_id, thread_ts)}

          {:ok, result} ->
            {:error, {:unexpected_not_participating_write_result, result}}

          {:error, reason} ->
            {:error, reason}
        end
      end)
    else
      {:error, :invalid_identity}
    end
  end

  @doc """
  Look up the status and the pending handoff of one exact key in one read,
  distinguishing missing or expired rows (status `:unknown`) from invalid
  identities or database failures (`{:error, reason}`).

  Read hits never renew `expires_at` or `status_expires_at`; write paths
  (`mark_participating/7`, `mark_mentioned/7`) still renew the 30-day TTL.
  """
  @spec lookup_state([id], keyword()) :: {:ok, state} | {:error, :invalid_identity | term()}
  def lookup_state(identity, opts \\ []) do
    if valid_identity?(identity) do
      case safe_query(fn ->
             Repo.query(@status_sql, identity, timeout: query_timeout_ms(opts))
           end) do
        {:ok, %{rows: [[status, recipient_id, address_ts_us]]}} ->
          {:ok,
           %{
             status: status_atom(status),
             pending_recipient_id: recipient_id,
             address_ts_us: address_ts_us
           }}

        {:ok, _result} ->
          {:ok, %{status: :unknown, pending_recipient_id: nil, address_ts_us: nil}}

        {:error, reason} ->
          Logger.debug(
            "slack router thread participation status lookup failed: #{inspect(reason)}"
          )

          {:error, reason}
      end
    else
      {:error, :invalid_identity}
    end
  end

  @doc "The status of `lookup_state/2` alone."
  @spec lookup_status(id, id, id, id, id, id, keyword()) ::
          {:ok, status} | {:error, :invalid_identity | term()}
  def lookup_status(group, connect, workspace, bot, channel, thread, opts \\ []) do
    with {:ok, state} <- lookup_state([group, connect, workspace, bot, channel, thread], opts),
         do: {:ok, state.status}
  end

  @doc """
  Return the status of one exact key, as `lookup_status/7` does.

  Read hits never renew `expires_at` or `status_expires_at`; write paths
  (`mark_participating/7`, `mark_mentioned/7`) still renew the 30-day TTL.
  Database failure and invalid identity return `:unknown`.
  """
  @spec status(id, id, id, id, id, id, keyword()) :: status
  def status(group_id, connect_id, workspace_id, bot_user_id, channel_id, thread_ts, opts \\ []) do
    case lookup_status(
           group_id,
           connect_id,
           workspace_id,
           bot_user_id,
           channel_id,
           thread_ts,
           opts
         ) do
      {:ok, status} -> status
      {:error, _reason} -> :unknown
    end
  end

  @doc "Return true only when `status/7` is `:participating`."
  @spec participating?(
          String.t(),
          String.t(),
          String.t(),
          String.t(),
          String.t(),
          String.t(),
          keyword()
        ) :: boolean()
  def participating?(
        group_id,
        connect_id,
        workspace_id,
        bot_user_id,
        channel_id,
        thread_ts,
        opts \\ []
      ) do
    status(group_id, connect_id, workspace_id, bot_user_id, channel_id, thread_ts, opts) ==
      :participating
  end

  @doc "Delete at most `limit` expired status rows."
  @spec cleanup_expired(integer()) :: {:ok, non_neg_integer()} | {:error, term()}
  def cleanup_expired(limit \\ @default_cleanup_limit) do
    cleanup(@cleanup_sql, limit)
  end

  @doc "Delete at most `limit` expired pre-status rows left by the rollout."
  @spec cleanup_legacy_expired(integer()) :: {:ok, non_neg_integer()} | {:error, term()}
  def cleanup_legacy_expired(limit \\ @default_cleanup_limit) do
    cleanup(@cleanup_legacy_rows_sql, limit)
  end

  defp cleanup(sql, limit) do
    limit = bounded_limit(limit)

    safe_query(fn ->
      case Repo.query(sql, [limit]) do
        {:ok, %{num_rows: count}} -> {:ok, count}
        {:error, reason} -> {:error, reason}
      end
    end)
  end

  defp write_left(identity) do
    if valid_identity?(identity) do
      safe_query(fn ->
        case Repo.query(@mark_left_sql, identity, timeout: @default_query_timeout_ms) do
          {:ok, _result} -> :ok
          {:error, reason} -> {:error, reason}
        end
      end)
    else
      {:error, :invalid_identity}
    end
  end

  defp safe_query(fun) do
    fun.()
  rescue
    exception -> {:error, exception}
  catch
    :exit, reason -> {:error, reason}
  end

  defp valid_identity?(parts) do
    Enum.all?(parts, fn part ->
      is_binary(part) and String.valid?(part) and String.trim(part) != ""
    end)
  end

  defp bounded_limit(limit) when is_integer(limit) and limit > 0,
    do: min(limit, @max_cleanup_limit)

  defp bounded_limit(_limit), do: @default_cleanup_limit

  defp query_timeout_ms(opts) do
    case Keyword.get(opts, :timeout_ms, @default_query_timeout_ms) do
      timeout when is_integer(timeout) and timeout > 0 -> timeout
      _ -> @default_query_timeout_ms
    end
  end
end
