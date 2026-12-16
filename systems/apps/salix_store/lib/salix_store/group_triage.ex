defmodule SalixStore.GroupTriage do
  @moduledoc """
  Postgres storage of Feishu, Lark and Telegram group triage
  (`lark_suite_triage_*`). Slack group triage keeps the same records in its
  own tables (`slack_group_triage_*`, `SalixStore.SlackGroupTriage`, which
  calls this module with `family: :slack`); the older Slack triage keeps its
  own intake and patrol tables. Swarm-level project facts and decisions are
  shared through `SalixStore.TriageProductRuntime` (`triage_context_entries`).

  * A source is one Feishu, Lark or Telegram connect of a Group, with the Router Agent
    it answers as and its monitoring switch.
  * A chat is one group chat a source watches. At most one source of a tenant
    watches one chat at a time (`lark_suite_triage_chats_active_owner_idx`):
    two Agent Swarms in a shared group never both answer. A paused chat lets
    another Swarm take the group.
  * A batch collects the ambient messages of one chat thread during the
    debounce window, then one worker claims it, evaluates it (retrying a
    transient evaluation failure within its window) and records the outcome.
    Message text is stored redacted and is read only through
    `get_batch_for_reveal/3`; `list_activity/3` returns no text.
  * A `delegate` batch stays `investigating` while its private investigation
    Task runs. `settle_investigation/5` ends it quietly, or makes it
    claimable again with a draft reply that the worker checks before it
    answers; `take_investigations/2` checks running ones against their Task
    and expires them. Pausing a chat or source stales its unsettled batches
    and running investigations at once, under the row lock that
    `confirm_send_authority/2` takes before any write to the chat.

  Time comes from `SystemsClock`; each write takes `:now` (a `DateTime`) for
  deterministic tests.
  """

  alias SalixStore.Repo

  # Each family of providers keeps its own tables; a call names its family
  # (`:family`, `:lark_suite` by default) and touches only those tables.
  # Slack's batches also record when their one write to the chat started
  # (`effect_fence`, `SalixStore.SlackGroupTriage`).
  @families %{
    lark_suite: %{
      prefix: "lark_suite_triage",
      providers: ~w(feishu lark telegram),
      batch_id_prefix: "ltb_",
      effect_fence: false,
      effect_fence_read: true,
      rollout: nil
    },
    slack: %{
      prefix: "slack_group_triage",
      providers: ~w(slack),
      batch_id_prefix: "sgb_",
      effect_fence: true,
      effect_fence_read: true,
      rollout: nil
    }
  }
  @providers @families.lark_suite.providers
  @kinds ~w(reply reaction silence delegate)
  @max_messages 10
  @max_text_bytes 4_000
  # Calibrated debounce window: 8 s coalesces rapid multi-message bursts and
  # colleague follow-ups while bounding worst-case wait at 30 s.
  @debounce_ms 8_000
  # A busy thread is still evaluated: the window moves with each message but
  # never past this bound from the batch's first message.
  @max_wait_ms 30_000
  @dedupe_window_ms 24 * 3_600_000
  @lease_ms 120_000
  # A private investigation answers only this long after its batch was due.
  @investigation_ttl_ms 15 * 60_000
  # How often one running investigation is checked against its Task.
  @investigation_check_ms 30_000
  @max_page 50
  @bearer ~r/Bearer\s+\S+/i

  @batch_columns ~w(
    id tenant_id provider group_id connect_id router_agent_id chat_id chat_name thread_key
    state due_at lease_holder lease_until target_message_id latest_message_at_ms message_ids
    messages_json decision_kind reason_code reply_text reaction_emoji task_title
    task_conversation_id error_code inserted_at updated_at settled_at
  )

  @type source :: map()
  @type batch :: map()

  def providers, do: @providers
  def debounce_ms, do: @debounce_ms

  ## Sources and chats

  @doc "Every source of a Group (`tenant_id`, `group_id`), each with its chats."
  @spec list_group_sources(String.t(), String.t(), keyword()) ::
          {:ok, [source()]} | {:error, term()}
  def list_group_sources(tenant_id, group_id, opts \\ [])
      when is_binary(tenant_id) and is_binary(group_id) do
    t = family(opts)

    with {:ok, sources} <-
           select(
             """
             SELECT tenant_id, provider, connect_id, group_id, router_agent_id, enabled,
                    updated_by, inserted_at, updated_at
             FROM #{t.sources}
             WHERE tenant_id = $1 AND group_id = $2
             ORDER BY provider, connect_id
             """,
             [tenant_id, group_id]
           ),
         {:ok, chats} <-
           select(
             """
             SELECT tenant_id, provider, connect_id, chat_id, group_id, chat_name, enabled,
                    inserted_at, updated_at
             FROM #{t.chats}
             WHERE tenant_id = $1 AND group_id = $2
             ORDER BY chat_name, chat_id
             """,
             [tenant_id, group_id]
           ) do
      by_source = Enum.group_by(chats, &{&1.provider, &1.connect_id})

      {:ok,
       Enum.map(sources, fn source ->
         Map.put(source, :chats, Map.get(by_source, {source.provider, source.connect_id}, []))
       end)}
    end
  end

  @doc """
  Creates or updates one source: `tenant_id`, `provider`, `connect_id`,
  `group_id`, `router_agent_id`, `enabled`, `updated_by`.
  """
  @spec upsert_source(map(), keyword()) :: {:ok, source()} | {:error, term()}
  def upsert_source(attrs, opts \\ []) when is_map(attrs) do
    now = now(opts)

    with {:ok, attrs} <- source_attrs(attrs, family(opts)) do
      transaction(fn ->
        with {:ok, source} <- write_source(attrs, now),
             :ok <-
               stale_unsettled(
                 attrs.t,
                 attrs.tenant_id,
                 attrs.provider,
                 attrs.connect_id,
                 nil,
                 if(attrs.enabled, do: attrs.router_agent_id),
                 now
               ) do
          {:ok, source}
        end
      end)
    end
  end

  @doc """
  Ends a removed connect's triage: its source and every chat of it stop, so
  another source of the tenant can watch those chats, and its unsettled
  batches are settled `stale`. Idempotent; `:ok` when the connect had none.
  """
  @spec retire_source(String.t(), String.t(), String.t(), keyword()) :: :ok | {:error, term()}
  def retire_source(tenant_id, provider, connect_id, opts \\ []) do
    now = now(opts)
    t = family(opts)

    transaction(fn ->
      with {:ok, _sources} <-
             Repo.query(
               """
               UPDATE #{t.sources} SET enabled = false, updated_at = $4
               WHERE tenant_id = $1 AND provider = $2 AND connect_id = $3 AND enabled = true
               """,
               [tenant_id, provider, connect_id, now]
             ),
           {:ok, _chats} <-
             Repo.query(
               """
               UPDATE #{t.chats} SET enabled = false, updated_at = $4
               WHERE tenant_id = $1 AND provider = $2 AND connect_id = $3 AND enabled = true
               """,
               [tenant_id, provider, connect_id, now]
             ),
           :ok <- stale_unsettled(t, tenant_id, provider, connect_id, nil, nil, now) do
        {:ok, :retired}
      end
    end)
    |> case do
      {:ok, :retired} -> :ok
      {:error, _reason} = error -> error
    end
  end

  defp write_source(%{t: t} = attrs, now) do
    select_one(
      """
      INSERT INTO #{t.sources}
        (tenant_id, provider, connect_id, group_id, router_agent_id, enabled, updated_by,
         inserted_at, updated_at)
      VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $8)
      ON CONFLICT (tenant_id, provider, connect_id) DO UPDATE SET
        group_id = EXCLUDED.group_id,
        router_agent_id = EXCLUDED.router_agent_id,
        enabled = EXCLUDED.enabled,
        updated_by = EXCLUDED.updated_by,
        updated_at = EXCLUDED.updated_at
      RETURNING tenant_id, provider, connect_id, group_id, router_agent_id, enabled,
                updated_by, inserted_at, updated_at
      """,
      [
        attrs.tenant_id,
        attrs.provider,
        attrs.connect_id,
        attrs.group_id,
        attrs.router_agent_id,
        attrs.enabled,
        attrs.updated_by,
        now
      ]
    )
  end

  @doc """
  Adds a chat to a source, or enables it again: `tenant_id`, `provider`,
  `connect_id`, `group_id`, `chat_id`, `chat_name`. A chat another active
  source of the tenant watches is refused with the Group and connect that hold
  it. If the holding source is disabled, its chat row is paused first so the
  new source can claim the chat.
  """
  @spec add_or_enable_chat(map(), keyword()) ::
          {:ok, map()} | {:error, {:chat_already_claimed, map()} | term()}
  def add_or_enable_chat(attrs, opts \\ []) when is_map(attrs) do
    now = now(opts)

    with {:ok, attrs} <- chat_attrs(attrs, family(opts)) do
      transaction(fn ->
        with :ok <-
               release_inactive_owner(
                 attrs.t,
                 attrs.tenant_id,
                 attrs.provider,
                 attrs.chat_id,
                 attrs.connect_id,
                 now
               ) do
          select_one(
            """
            INSERT INTO #{attrs.t.chats}
              (tenant_id, provider, connect_id, chat_id, group_id, chat_name, enabled,
               inserted_at, updated_at)
            VALUES ($1, $2, $3, $4, $5, $6, true, $7, $7)
            ON CONFLICT (tenant_id, provider, connect_id, chat_id) DO UPDATE SET
              enabled = true,
              chat_name = CASE WHEN EXCLUDED.chat_name = '' THEN #{attrs.t.chats}.chat_name
                               ELSE EXCLUDED.chat_name END,
              updated_at = EXCLUDED.updated_at
            RETURNING tenant_id, provider, connect_id, chat_id, group_id, chat_name, enabled,
                      inserted_at, updated_at
            """,
            [
              attrs.tenant_id,
              attrs.provider,
              attrs.connect_id,
              attrs.chat_id,
              attrs.group_id,
              attrs.chat_name,
              now
            ]
          )
        end
      end)
      |> claimed(attrs.t, attrs)
    end
  end

  @doc "Pauses or resumes one chat of a source. Resuming is refused while another active source holds it."
  @spec set_chat_enabled(String.t(), String.t(), String.t(), String.t(), boolean(), keyword()) ::
          {:ok, map()} | {:error, :not_found | {:chat_already_claimed, map()} | term()}
  def set_chat_enabled(tenant_id, provider, connect_id, chat_id, false, opts) do
    now = now(opts)
    t = family(opts)

    transaction(fn ->
      with {:ok, chat} <-
             select_one(
               """
               UPDATE #{t.chats} SET enabled = false, updated_at = $5
               WHERE tenant_id = $1 AND provider = $2 AND connect_id = $3 AND chat_id = $4
               RETURNING tenant_id, provider, connect_id, chat_id, group_id, chat_name, enabled,
                         inserted_at, updated_at
               """,
               [tenant_id, provider, connect_id, chat_id, now]
             ),
           :ok <- stale_unsettled(t, tenant_id, provider, connect_id, chat_id, nil, now) do
        {:ok, chat}
      end
    end)
    |> claimed(t, %{
      tenant_id: tenant_id,
      provider: provider,
      connect_id: connect_id,
      chat_id: chat_id
    })
  end

  def set_chat_enabled(tenant_id, provider, connect_id, chat_id, true, opts) do
    now = now(opts)
    t = family(opts)

    attrs = %{
      tenant_id: tenant_id,
      provider: provider,
      connect_id: connect_id,
      chat_id: chat_id
    }

    transaction(fn ->
      with {:ok, [_exists]} <-
             select(
               """
               SELECT 1 FROM #{t.chats}
               WHERE tenant_id = $1 AND provider = $2 AND connect_id = $3 AND chat_id = $4
               FOR UPDATE
               """,
               [tenant_id, provider, connect_id, chat_id],
               :rows
             ),
           :ok <- release_inactive_owner(t, tenant_id, provider, chat_id, connect_id, now) do
        select_one(
          """
          UPDATE #{t.chats} SET enabled = true, updated_at = $5
          WHERE tenant_id = $1 AND provider = $2 AND connect_id = $3 AND chat_id = $4
          RETURNING tenant_id, provider, connect_id, chat_id, group_id, chat_name, enabled,
                    inserted_at, updated_at
          """,
          [tenant_id, provider, connect_id, chat_id, now]
        )
      else
        {:ok, []} -> {:ok, nil}
        {:error, _reason} = error -> error
      end
    end)
    |> claimed(t, attrs)
  end

  def set_chat_enabled(tenant_id, provider, connect_id, chat_id, enabled),
    do: set_chat_enabled(tenant_id, provider, connect_id, chat_id, enabled, [])

  @doc """
  The enabled source and enabled chat that watch `chat_id` through
  `connect_id`, or `:none`.
  """
  @spec active_source_for_chat(String.t(), String.t(), String.t(), String.t(), keyword()) ::
          {:ok, %{source: source(), chat: map()}} | :none | {:error, term()}
  def active_source_for_chat(tenant_id, provider, connect_id, chat_id, opts \\ [])

  def active_source_for_chat(tenant_id, provider, connect_id, chat_id, opts)
      when is_binary(tenant_id) and is_binary(provider) and is_binary(connect_id) and
             is_binary(chat_id) do
    t = family(opts)

    case select(
           """
           SELECT s.group_id, s.router_agent_id, s.enabled, c.chat_name, c.enabled
           FROM #{t.sources} s
           JOIN #{t.chats} c
             ON c.tenant_id = s.tenant_id AND c.provider = s.provider AND c.connect_id = s.connect_id
           WHERE s.tenant_id = $1 AND s.provider = $2 AND s.connect_id = $3 AND c.chat_id = $4
             AND s.enabled = true AND c.enabled = true
           """,
           [tenant_id, provider, connect_id, chat_id],
           :rows
         ) do
      {:ok, [[group_id, router_agent_id, true, chat_name, true]]} ->
        {:ok,
         %{
           source: %{
             tenant_id: tenant_id,
             provider: provider,
             connect_id: connect_id,
             group_id: group_id,
             router_agent_id: router_agent_id,
             enabled: true
           },
           chat: %{chat_id: chat_id, chat_name: chat_name, enabled: true}
         }}

      {:ok, _none} ->
        :none

      {:error, _reason} = error ->
        error
    end
  end

  def active_source_for_chat(_tenant_id, _provider, _connect_id, _chat_id, _opts), do: :none

  ## Batches

  @doc """
  Adds one ambient message to the collecting batch of its chat thread, or
  starts one. `context`: `tenant_id`, `provider`, `group_id`, `connect_id`,
  `router_agent_id`, `chat_id`, `chat_name`, `thread_key`. `message`:
  `message_id`, `sender_id`, `sender_name`, `text`, `sent_at_ms`, and an
  optional `reply_to` (`message_id`, `sender_name`, `text`, `sent_at_ms`), the
  earlier message it quotes, and an optional `sender_type` (`"user"` or
  `"app"`, kept only when the adapter knows it).

  A message already in this chat's batches of the last day is ignored. Text
  is redacted (`Bearer` credentials) before it is stored, and a batch keeps
  the newest #{@max_messages} messages; its target is the newest one.
  """
  @spec append_ambient_message(map(), map(), keyword()) ::
          {:ok, :appended | :duplicate, String.t() | nil} | {:error, term()}
  def append_ambient_message(context, message, opts \\ [])
      when is_map(context) and is_map(message) do
    now = now(opts)

    with {:ok, context} <- batch_context(context, family(opts)),
         {:ok, message} <- message_attrs(message) do
      transaction(fn -> append(context, message, now) end)
    end
  end

  defp append(%{t: t} = context, message, now) do
    since = NaiveDateTime.add(now, -@dedupe_window_ms, :millisecond)

    case select(
           """
           SELECT 1 FROM #{t.batches}
           WHERE tenant_id = $1 AND provider = $2 AND connect_id = $3 AND chat_id = $4
             AND inserted_at >= $5 AND $6 = ANY(message_ids)
           LIMIT 1
           """,
           [
             context.tenant_id,
             context.provider,
             context.connect_id,
             context.chat_id,
             since,
             message.message_id
           ],
           :rows
         ) do
      {:ok, [_hit]} -> {:ok, :duplicate, nil}
      {:ok, []} -> append_new(context, message, now)
      {:error, _reason} = error -> error
    end
  end

  defp append_new(context, message, now) do
    case collecting_for_update(context) do
      {:ok, nil} ->
        insert_batch(context, message, now)

      {:ok, batch} ->
        update_batch(context.t, batch, message, now)

      {:error, _reason} = error ->
        error
    end
  end

  defp collecting_for_update(%{t: t} = context) do
    case select(
           "SELECT #{Enum.join(@batch_columns, ", ")} FROM #{t.batches} " <>
             "WHERE tenant_id = $1 AND provider = $2 AND connect_id = $3 AND chat_id = $4 " <>
             "AND thread_key = $5 AND state = 'collecting' FOR UPDATE",
           [
             context.tenant_id,
             context.provider,
             context.connect_id,
             context.chat_id,
             context.thread_key
           ]
         ) do
      {:ok, [batch]} -> {:ok, batch}
      {:ok, []} -> {:ok, nil}
      {:error, _reason} = error -> error
    end
  end

  defp insert_batch(%{t: t} = context, message, now) do
    id = t.batch_id_prefix <> SystemsRuntime.Proc.uuid()
    due = NaiveDateTime.add(now, @debounce_ms, :millisecond)

    case Repo.query(
           """
           INSERT INTO #{t.batches}
             (id, tenant_id, provider, group_id, connect_id, router_agent_id, chat_id, chat_name,
              thread_key, state, due_at, target_message_id, latest_message_at_ms, message_ids,
              messages_json, inserted_at, updated_at)
           VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, 'collecting', $10, $11, $12, $13, $14,
                   $15, $15)
           ON CONFLICT (tenant_id, provider, connect_id, chat_id, thread_key)
             WHERE state = 'collecting' DO NOTHING
           """,
           [
             id,
             context.tenant_id,
             context.provider,
             context.group_id,
             context.connect_id,
             context.router_agent_id,
             context.chat_id,
             context.chat_name,
             context.thread_key,
             due,
             message.message_id,
             message.sent_at_ms,
             [message.message_id],
             [message_json(message)],
             now
           ]
         ) do
      {:ok, %{num_rows: 1}} ->
        {:ok, :appended, id}

      # Another delivery started the batch first: join it.
      {:ok, %{num_rows: 0}} ->
        case collecting_for_update(context) do
          {:ok, %{} = batch} -> update_batch(t, batch, message, now)
          {:ok, nil} -> {:error, :batch_conflict}
          {:error, _reason} = error -> error
        end

      {:error, _reason} = error ->
        error
    end
  end

  defp update_batch(t, batch, message, now) do
    messages =
      (batch.messages_json ++ [message_json(message)])
      |> Enum.sort_by(&message_order(batch.provider, &1))
      |> Enum.take(-@max_messages)

    target = List.last(messages)
    deadline = NaiveDateTime.add(batch.inserted_at, @max_wait_ms, :millisecond)
    due = Enum.min([NaiveDateTime.add(now, @debounce_ms, :millisecond), deadline], NaiveDateTime)

    case Repo.query(
           """
           UPDATE #{t.batches} SET
             message_ids = $2, messages_json = $3, target_message_id = $4,
             latest_message_at_ms = $5, due_at = $6, updated_at = $7
           WHERE id = $1 AND state = 'collecting'
           """,
           [
             batch.id,
             Enum.uniq(batch.message_ids ++ [message.message_id]),
             messages,
             target["message_id"],
             max(batch.latest_message_at_ms, message.sent_at_ms),
             due,
             now
           ]
         ) do
      {:ok, %{num_rows: 1}} -> {:ok, :appended, batch.id}
      {:ok, _} -> {:error, :batch_conflict}
      {:error, _reason} = error -> error
    end
  end

  @doc """
  Claims up to `limit` batches whose window has closed, and batches whose
  earlier claim lapsed, for `holder` (`FOR UPDATE SKIP LOCKED`).

  In a family with an effect fence (Slack), a lapsed claim whose write to
  the chat had started (`confirm_send_authority/2`) is never claimed again:
  whether that write reached the chat is unknown, so the batch is settled
  `failed` (`effect_unknown`) here, at most `limit` per call, and nothing
  more is written for it.
  """
  @spec claim_due_batches(String.t(), pos_integer(), keyword()) ::
          {:ok, [batch()]} | {:error, term()}
  def claim_due_batches(holder, limit, opts \\ [])
      when is_binary(holder) and is_integer(limit) and limit > 0 do
    now = now(opts)
    t = family(opts)
    limit = min(limit, @max_page)

    with :ok <- settle_unknown_effects(t, now, limit) do
      select(
        """
        WITH due AS (
          SELECT id FROM #{t.batches}
          WHERE (state = 'collecting' AND due_at <= $1)
             OR (state = 'claimed' AND lease_until <= $1#{unfenced(t)})
          ORDER BY due_at
          LIMIT $2
          FOR UPDATE SKIP LOCKED
        )
        UPDATE #{t.batches} b SET
          state = 'claimed', lease_holder = $3, lease_until = $4, updated_at = $1
        FROM due WHERE b.id = due.id
        RETURNING #{Enum.map_join(@batch_columns, ", ", &("b." <> &1))}
        """,
        [now, limit, holder, NaiveDateTime.add(now, @lease_ms, :millisecond)]
      )
    end
  end

  defp unfenced(%{effect_fence: true}), do: " AND effect_started_at IS NULL"
  defp unfenced(%{effect_fence_read: true}), do: " AND effect_started_at IS NULL"
  defp unfenced(_t), do: ""

  defp settle_unknown_effects(%{effect_fence: fence, effect_fence_read: read} = t, now, limit)
       when fence or read do
    case Repo.query(
           """
           WITH lapsed AS (
             SELECT id FROM #{t.batches}
             WHERE state = 'claimed' AND lease_until <= $1 AND effect_started_at IS NOT NULL
             ORDER BY due_at
             LIMIT $2
             FOR UPDATE SKIP LOCKED
           )
           UPDATE #{t.batches} b SET
             state = 'failed', error_code = 'effect_unknown', lease_holder = NULL,
             lease_until = NULL, settled_at = $1, updated_at = $1
           FROM lapsed WHERE b.id = lapsed.id
           """,
           [now, limit]
         ) do
      {:ok, _result} -> :ok
      {:error, _reason} = error -> error
    end
  end

  defp settle_unknown_effects(_t, _now, _limit), do: :ok

  # Another batch of the same chat thread with a newer message than `b`'s
  # newest, whatever its state: a settled batch supersedes an older one as a
  # pending one does. Batches started up to a day before `b` are read (the
  # chat index), so neither clock skew between nodes nor a message delivered
  # late hides a newer one. At the same millisecond the source decides, as in
  # `message_order/2`:
  # Telegram dates have whole seconds, but its message ids grow within a chat,
  # so the higher id is newer; a Slack `ts` (`<seconds>.<microseconds>`) is
  # the message's own time, compared as that pair of numbers; Feishu and Lark
  # ids carry no order, so both batches stop (their millisecond times rarely
  # meet across a 3 s debounce).
  defp superseded_sql(t),
    do: """
    EXISTS (
      SELECT 1 FROM #{t.batches} o
      WHERE o.tenant_id = b.tenant_id AND o.provider = b.provider
        AND o.connect_id = b.connect_id AND o.chat_id = b.chat_id
        AND o.inserted_at >= b.inserted_at - interval '24 hours'
        AND o.thread_key = b.thread_key AND o.id <> b.id
        AND (o.latest_message_at_ms > b.latest_message_at_ms
             OR (o.latest_message_at_ms = b.latest_message_at_ms
                 AND CASE
                       WHEN b.provider = 'telegram'
                            AND o.target_message_id ~ '^[0-9]{1,18}$'
                            AND b.target_message_id ~ '^[0-9]{1,18}$'
                       THEN o.target_message_id::bigint > b.target_message_id::bigint
                       WHEN b.provider = 'slack'
                            AND o.target_message_id ~ '^[0-9]{1,12}[.][0-9]{1,6}$'
                            AND b.target_message_id ~ '^[0-9]{1,12}[.][0-9]{1,6}$'
                       THEN (split_part(o.target_message_id, '.', 1)::bigint,
                             rpad(split_part(o.target_message_id, '.', 2), 6, '0')::bigint)
                            > (split_part(b.target_message_id, '.', 1)::bigint,
                               rpad(split_part(b.target_message_id, '.', 2), 6, '0')::bigint)
                       ELSE true
                     END))
    )
    """

  # The source and chat of `b` still answer, as `b`'s Router.
  defp answering_sql(t),
    do: """
    EXISTS (
      SELECT 1 FROM #{t.sources} s
      JOIN #{t.chats} c
        ON c.tenant_id = s.tenant_id AND c.provider = s.provider AND c.connect_id = s.connect_id
      WHERE s.tenant_id = b.tenant_id AND s.provider = b.provider
        AND s.connect_id = b.connect_id AND c.chat_id = b.chat_id
        AND s.enabled = true AND c.enabled = true AND s.router_agent_id = b.router_agent_id
    )
    """

  @doc """
  Whether another batch of the same chat thread holds a newer message than
  this batch's newest (`latest_message_at_ms`; at the same millisecond, a
  higher Telegram message id or Slack `ts`, or any Feishu or Lark batch),
  whatever its state.
  An unreadable store answers `true`, so nothing is written to the chat.
  """
  @spec superseded?(batch(), keyword()) :: boolean()
  def superseded?(batch, opts \\ []) do
    t = family(opts)

    case select(
           "SELECT 1 FROM #{t.batches} b WHERE b.id = $1 AND #{superseded_sql(t)}",
           [batch.id],
           :rows
         ) do
      {:ok, []} -> false
      _hit_or_unknown -> true
    end
  end

  @doc """
  Grants the claimed batch the one write to its chat, right before the write
  and after any slow read: in one statement that locks the batch row, its
  claim must still be `holder`'s and unexpired, its source and chat must
  still answer, and no batch may supersede it (`superseded?/1`). Pausing a
  chat or source stales the row under the same lock, so a pause either
  comes first and nothing is written, or comes after the grant.
  With an effect fence (Slack), the same statement records that the write
  starts (`effect_started_at`), once per claim: a claim that lapses after it
  is never answered again (`claim_due_batches/3`).

  `handoff: true` grants a hand-off to the Router instead: claim and source
  as above, but a newer batch of the thread does not refuse it (the
  Router, one session, reads both), and no effect fence is set (the Router's
  queue takes one source id once, so a retried hand-off delivers nothing
  twice). With `check_superseded: true` as well (an AI colleague's wake-up),
  a newer batch of the thread refuses the hand-off as it refuses a write.
  `:ok`, or `:refused`.
  """
  @spec confirm_send_authority(batch(), keyword()) :: :ok | :refused
  def confirm_send_authority(batch, opts \\ []) do
    t = family(opts)
    handoff? = Keyword.get(opts, :handoff, false)

    fence =
      if t.effect_fence and not handoff?,
        do: {", effect_started_at = $3", " AND b.effect_started_at IS NULL"},
        else: {"", ""}

    superseded =
      if handoff? and not Keyword.get(opts, :check_superseded, false),
        do: "",
        else: " AND NOT #{superseded_sql(t)}"

    case Repo.query(
           """
           UPDATE #{t.batches} b SET updated_at = $3#{elem(fence, 0)}
           WHERE b.id = $1 AND b.state = 'claimed' AND b.lease_holder = $2
             AND b.lease_until > $3#{elem(fence, 1)}
             AND #{answering_sql(t)}#{superseded}
           RETURNING b.id
           """,
           [batch.id, batch.lease_holder, now(opts)]
         ) do
      {:ok, %{num_rows: 1}} -> :ok
      _refused_or_unknown -> :refused
    end
  end

  @doc """
  Records the outcome of a claimed batch. `outcome`: `state` (`applied`,
  `stale` or `failed`) and any of `decision_kind`, `reason_code`,
  `reply_text`, `reaction_emoji`, `task_title`, `task_conversation_id`,
  `error_code`, and `messages_json` with sender names resolved. Only the claim's holder settles it.
  """
  @spec complete_batch(String.t(), String.t(), map(), keyword()) ::
          :ok | {:error, :lease_lost | term()}
  def complete_batch(batch_id, holder, outcome, opts \\ []) when is_map(outcome) do
    state = outcome[:state]
    t = family(opts)

    if state in ~w(applied stale failed) do
      case Repo.query(
             """
             UPDATE #{t.batches} SET
               state = $3, decision_kind = $4, reason_code = $5, reply_text = $6,
               reaction_emoji = $7, task_title = $8, task_conversation_id = $9, error_code = $10,
               lease_holder = NULL, lease_until = NULL, settled_at = $11, updated_at = $11,
               messages_json = COALESCE($12, messages_json)
             WHERE id = $1 AND state = 'claimed' AND lease_holder = $2
             """,
             [
               batch_id,
               holder,
               state,
               outcome[:decision_kind],
               outcome[:reason_code],
               outcome[:reply_text],
               outcome[:reaction_emoji],
               outcome[:task_title],
               outcome[:task_conversation_id],
               outcome[:error_code],
               now(opts),
               outcome_messages(outcome[:messages_json])
             ]
           ) do
        {:ok, %{num_rows: 1}} -> :ok
        {:ok, _} -> {:error, :lease_lost}
        {:error, _reason} = error -> error
      end
    else
      {:error, :invalid_outcome}
    end
  end

  @doc """
  Settles the private investigation of a `delegate` batch
  (`SalixIM.GroupTriageTask`). Only a batch of Group `group_id` whose
  investigation Task is `task_conversation_id` and that still is
  `investigating` moves:

  * `{:reply, text}`: the batch is claimable again at once (`claimed`, its
    lease lapsed, `investigation_ready`) with the redacted `text` as its
    draft, so the worker checks the chat again before it answers;
  * `:silent` or `:failed`: the batch stays settled with nothing written to
    the chat (`investigation_silent`, `investigation_failed`).

  A batch already settled, staled by an admin, or of another Task is left as
  it is: a settlement asked again answers `:ok` and changes nothing.
  """
  @spec settle_investigation(
          String.t(),
          String.t(),
          String.t(),
          {:reply, String.t()} | :silent | :failed,
          keyword()
        ) :: :ok | {:error, term()}
  def settle_investigation(group_id, batch_id, task_conversation_id, result, opts \\ [])
      when is_binary(group_id) and is_binary(batch_id) and is_binary(task_conversation_id) do
    now = now(opts)
    t = family(opts)

    # The delegation's grant started the fence of its claim; the draft's
    # answer is a new claim with its own one write.
    {sql, params} =
      case result do
        {:reply, text} when is_binary(text) ->
          {"state = 'claimed', lease_holder = NULL, lease_until = $4, " <>
             "reason_code = 'investigation_ready', reply_text = $5" <>
             if(t.effect_fence or t.effect_fence_read, do: ", effect_started_at = NULL", else: ""),
           [now, text |> redact() |> bounded(@max_text_bytes)]}

        :silent ->
          {"reason_code = 'investigation_silent'", [now]}

        :failed ->
          {"reason_code = 'investigation_failed'", [now]}
      end

    case Repo.query(
           "UPDATE #{t.batches} SET #{sql}, updated_at = $4 " <>
             "WHERE id = $1 AND group_id = $2 AND task_conversation_id = $3 " <>
             "AND state = 'applied' AND decision_kind = 'delegate' " <>
             "AND reason_code = 'investigating'",
           [batch_id, group_id, task_conversation_id | params]
         ) do
      {:ok, %{num_rows: 1}} -> :ok
      {:ok, _none} -> unrecorded(t, group_id, batch_id)
      {:error, _reason} = error -> error
    end
  end

  # A Task can end before its batch, still claimed, records it: that
  # settlement is refused so it comes again (`SalixIM.GroupTriageTask`), and
  # the investigation sweep picks it up as well. Any other batch is left as
  # it is.
  defp unrecorded(t, group_id, batch_id) do
    case select(
           "SELECT 1 FROM #{t.batches} WHERE id = $1 AND group_id = $2 " <>
             "AND state = 'claimed' AND decision_kind IS NULL",
           [batch_id, group_id],
           :rows
         ) do
      {:ok, []} -> :ok
      {:ok, _claimed} -> {:error, :batch_not_investigating}
      {:error, _reason} = error -> error
    end
  end

  @doc """
  Takes up to `limit` running investigations for a check against their Task
  (`SalixIM.GroupTriage.Worker`): each is checked at most every
  #{div(@investigation_check_ms, 1_000)} s by one node (`FOR UPDATE SKIP
  LOCKED`). One that was due more than #{div(@investigation_ttl_ms, 60_000)}
  minutes ago is settled `stale` (`investigation_expired`) here and not
  answered, at most `limit` per call, however long ago it was due, so a
  stopped sweep catches up in bounded steps. Both reads use the partial
  index of running investigations. Answers the batches to check (`id`,
  `group_id`, `task_conversation_id`).
  """
  @spec take_investigations(pos_integer(), keyword()) :: {:ok, [map()]} | {:error, term()}
  def take_investigations(limit, opts \\ []) when is_integer(limit) and limit > 0 do
    now = now(opts)
    t = family(opts)

    limit = min(limit, @max_page)
    expired_before = NaiveDateTime.add(now, -@investigation_ttl_ms, :millisecond)

    with {:ok, _expired} <-
           Repo.query(
             """
             WITH expired AS (
               SELECT id FROM #{t.batches}
               WHERE state = 'applied' AND decision_kind = 'delegate'
                 AND reason_code = 'investigating' AND due_at <= $2
               ORDER BY due_at
               LIMIT $3
               FOR UPDATE SKIP LOCKED
             )
             UPDATE #{t.batches} b SET
               state = 'stale', reason_code = 'investigation_expired', updated_at = $1
             FROM expired WHERE b.id = expired.id
             """,
             [now, expired_before, limit]
           ) do
      select(
        """
        WITH due AS (
          SELECT id FROM #{t.batches}
          WHERE state = 'applied' AND decision_kind = 'delegate'
            AND reason_code = 'investigating' AND due_at > $2 AND due_at <= $1
            AND updated_at <= $3
          ORDER BY updated_at
          LIMIT $4
          FOR UPDATE SKIP LOCKED
        )
        UPDATE #{t.batches} b SET updated_at = $1
        FROM due WHERE b.id = due.id
        RETURNING b.id, b.group_id, b.task_conversation_id
        """,
        [
          now,
          expired_before,
          NaiveDateTime.add(now, -@investigation_check_ms, :millisecond),
          limit
        ]
      )
    end
  end

  @doc """
  One page of a Router Agent's settled batches, newest first, without message
  text. `opts`: `provider` (one of the family's), `kind` (`reply`,
  `reaction`, `silence`, `delegate`), `chat_id`, `before` (a `{inserted_at_us, id}`
  cursor), `limit` (at most #{@max_page}).
  """
  @spec list_activity(String.t(), String.t(), keyword()) ::
          {:ok, %{items: [map()], next_cursor: {integer(), String.t()} | nil}} | {:error, term()}
  def list_activity(tenant_id, router_agent_id, opts \\ []) do
    t = family(opts)
    limit = opts |> Keyword.get(:limit, 20) |> max(1) |> min(@max_page)
    provider = Keyword.get(opts, :provider)
    kind = Keyword.get(opts, :kind)
    chat_id = Keyword.get(opts, :chat_id)

    {before_at, before_id} =
      case Keyword.get(opts, :before) do
        {us, id} when is_integer(us) and is_binary(id) -> {from_us(us), id}
        _none -> {nil, nil}
      end

    params = [
      tenant_id,
      router_agent_id,
      if(kind in @kinds, do: kind),
      present(chat_id),
      before_at,
      before_id,
      if(provider in t.providers, do: provider),
      limit + 1
    ]

    with {:ok, rows} <-
           select(
             """
             SELECT #{Enum.join(@batch_columns, ", ")} FROM #{t.batches}
             WHERE tenant_id = $1 AND router_agent_id = $2
               AND state IN ('applied', 'stale', 'failed')
               AND ($3::text IS NULL OR decision_kind = $3)
               AND ($4::text IS NULL OR chat_id = $4)
               AND ($5::timestamp IS NULL OR (inserted_at, id) < ($5, $6::text))
               AND ($7::text IS NULL OR provider = $7)
             ORDER BY inserted_at DESC, id DESC
             LIMIT $8
             """,
             params
           ) do
      {page, rest} = Enum.split(rows, limit)

      next =
        case {rest, List.last(page)} do
          {[_ | _], %{} = last} -> {to_us(last.inserted_at), last.id}
          _ -> nil
        end

      {:ok, %{items: Enum.map(page, &without_text/1), next_cursor: next}}
    end
  end

  @doc """
  Counts recent settled operator wake/router batches in the same chat whose
  messages are all bot/app-authored, bounded to the newest 50 rows since
  `since_naive` using the chat recency index.
  """
  @spec count_recent_operator_bot_wakes(
          String.t(),
          String.t(),
          String.t(),
          String.t(),
          NaiveDateTime.t(),
          keyword()
        ) :: {:ok, non_neg_integer()} | {:error, term()}
  def count_recent_operator_bot_wakes(
        tenant_id,
        provider,
        connect_id,
        chat_id,
        %NaiveDateTime{} = since_naive,
        opts \\ []
      ) do
    t = family(opts)

    if provider in t.providers do
      case Repo.query(
             """
             SELECT messages_json FROM #{t.batches}
             WHERE tenant_id = $1 AND provider = $2 AND connect_id = $3 AND chat_id = $4
               AND inserted_at >= $5
               AND state = 'applied'
               AND (
                 (decision_kind = 'delegate' AND reason_code IN ('operator_wake', 'cmft_router'))
                 OR (decision_kind = 'reply' AND reason_code = 'operator_fork_reply')
               )
             ORDER BY inserted_at DESC
             LIMIT 50
             """,
             [tenant_id, provider, connect_id, chat_id, since_naive]
           ) do
        {:ok, %{rows: rows}} ->
          count =
            Enum.count(rows, fn
              [messages] when is_list(messages) and messages != [] ->
                Enum.all?(messages, &app_sender?(&1, provider))

              _other ->
                false
            end)

          {:ok, count}

        {:error, reason} ->
          {:error, reason}
      end
    else
      {:error, :invalid}
    end
  end

  defp app_sender?(%{"sender_type" => "app"}, _provider), do: true
  defp app_sender?(%{"sender_type" => "user"}, _provider), do: false

  defp app_sender?(%{} = message, "slack"),
    do: not Regex.match?(~r/^[UW][A-Z0-9]+$/, to_string(message["sender_id"] || ""))

  defp app_sender?(_message, _provider), do: false

  @doc "One settled batch of a Router Agent with its redacted message text, for an audited reveal."
  @spec get_batch_for_reveal(String.t(), String.t(), String.t(), keyword()) ::
          {:ok, batch()} | {:error, :not_found | term()}
  def get_batch_for_reveal(tenant_id, router_agent_id, batch_id, opts \\ []) do
    t = family(opts)

    case select(
           "SELECT #{Enum.join(@batch_columns, ", ")} FROM #{t.batches} " <>
             "WHERE tenant_id = $1 AND router_agent_id = $2 AND id = $3 " <>
             "AND state IN ('applied', 'stale', 'failed')",
           [tenant_id, router_agent_id, batch_id]
         ) do
      {:ok, [batch]} -> {:ok, batch}
      {:ok, []} -> {:error, :not_found}
      {:error, _reason} = error -> error
    end
  end

  @doc """
  The order of a chat's messages, the one order of batches (`superseded?/1`)
  and of the messages in a batch: by `sent_at_ms`, then, at the same
  millisecond, by a Telegram message id as a number (Telegram dates have
  whole seconds; its ids grow within a chat), or by a Slack `ts`
  (`<seconds>.<microseconds>`) as that pair of numbers. Feishu and Lark ids
  carry no order: a stable sort keeps such messages as they arrived.
  """
  @spec message_order(String.t(), map()) :: {integer(), {0 | 1, integer()}}
  def message_order(provider, message) do
    id = to_string(message["message_id"] || "")

    {message["sent_at_ms"] || 0, tie(provider, id)}
  end

  defp tie("telegram", id) do
    if Regex.match?(~r/\A[0-9]{1,18}\z/, id), do: {1, String.to_integer(id)}, else: {0, 0}
  end

  defp tie("slack", id) do
    case Regex.run(~r/\A([0-9]{1,12})\.([0-9]{1,6})\z/, id) do
      [_ts, seconds, micros] ->
        {1,
         String.to_integer(seconds) * 1_000_000 +
           String.to_integer(String.pad_trailing(micros, 6, "0"))}

      nil ->
        {0, 0}
    end
  end

  defp tie(_provider, _id), do: {0, 0}

  @doc "A message's text as a batch stores it: credentials redacted, bounded."
  @spec stored_text(term()) :: String.t()
  def stored_text(text), do: text |> to_string() |> redact() |> bounded(@max_text_bytes)

  @doc "Replaces `Bearer` credentials in `text`."
  @spec redact(String.t()) :: String.t()
  def redact(text) when is_binary(text),
    do: Regex.replace(@bearer, text, "[Bearer-credential withheld]")

  ## Helpers

  # Sender names resolved at evaluation replace the stored ones; nothing else
  # of a message changes after intake.
  defp outcome_messages(messages) when is_list(messages),
    do:
      Enum.map(
        messages,
        &Map.take(
          &1,
          ~w(message_id sender_id sender_name text sent_at_ms sent_at_verified reply_to sender_type bot_user_id bot_team_id file_attachments)
        )
      )

  defp outcome_messages(_messages), do: nil

  defp without_text(batch) do
    %{
      batch
      | messages_json:
          Enum.map(
            batch.messages_json,
            &Map.take(&1, ~w(message_id sender_id sender_name sent_at_ms))
          )
    }
    |> Map.drop([:reply_text])
  end

  defp claimed({:error, %Postgrex.Error{postgres: %{constraint: constraint}}} = error, t, attrs) do
    if constraint == t.chats <> "_active_owner_idx",
      do: claimed_by(t, attrs),
      else: error
  end

  defp claimed({:ok, nil}, _t, _attrs), do: {:error, :not_found}
  defp claimed(result, _t, _attrs), do: result

  defp claimed_by(t, attrs) do
    case select(
           """
           SELECT group_id, connect_id FROM #{t.chats}
           WHERE tenant_id = $1 AND provider = $2 AND chat_id = $3 AND enabled = true
           LIMIT 1
           """,
           [attrs.tenant_id, attrs.provider, attrs.chat_id],
           :rows
         ) do
      {:ok, [[group_id, connect_id]]} ->
        {:error, {:chat_already_claimed, %{group_id: group_id, connect_id: connect_id}}}

      _gone ->
        {:error, {:chat_already_claimed, %{group_id: nil, connect_id: nil}}}
    end
  end

  defp source_attrs(attrs, t) do
    with {:ok, base} <-
           keys(attrs, ~w(tenant_id provider connect_id group_id router_agent_id)a, t),
         true <- is_boolean(attrs[:enabled]) || {:error, :invalid} do
      {:ok,
       Map.merge(base, %{t: t, enabled: attrs[:enabled], updated_by: present(attrs[:updated_by])})}
    end
  end

  defp chat_attrs(attrs, t) do
    with {:ok, base} <- keys(attrs, ~w(tenant_id provider connect_id group_id chat_id)a, t) do
      {:ok, Map.merge(base, %{t: t, chat_name: bounded(attrs[:chat_name] || "", 256)})}
    end
  end

  defp batch_context(context, t) do
    with {:ok, base} <-
           keys(context, ~w(tenant_id provider group_id connect_id router_agent_id chat_id)a, t) do
      {:ok,
       Map.merge(base, %{
         t: t,
         chat_name: bounded(context[:chat_name] || "", 256),
         thread_key: bounded(context[:thread_key] || "", 256)
       })}
    end
  end

  defp message_attrs(message) do
    with {:ok, %{message_id: id}} <- keys(message, [:message_id], nil),
         true <-
           (is_integer(message[:sent_at_ms]) and message[:sent_at_ms] >= 0) || {:error, :invalid} do
      {:ok,
       %{
         message_id: id,
         sender_id: bounded(message[:sender_id] || "", 128),
         sender_name: bounded(message[:sender_name] || "", 256),
         text: stored_text(message[:text]),
         sent_at_ms: message[:sent_at_ms],
         sent_at_verified: message[:sent_at_verified] == true,
         reply_to: reply_to_json(message[:reply_to]),
         sender_type: if(message[:sender_type] in ~w(user app), do: message[:sender_type]),
         bot_user_id: optional_bounded(message[:bot_user_id], 64),
         bot_team_id: optional_bounded(message[:bot_team_id], 64),
         file_attachments: file_attachments_json(message[:file_attachments])
       }}
    end
  end

  defp file_attachments_json(files) when is_list(files) and files != [] do
    files
    |> Enum.take(10)
    |> Enum.flat_map(fn
      %{"name" => name, "kind" => kind}
      when is_binary(name) and is_binary(kind) and
             kind in ~w(image pdf text audio video file) ->
        trimmed = name |> redact() |> bounded(128)
        if trimmed != "", do: [%{"name" => trimmed, "kind" => kind}], else: []

      _other ->
        []
    end)
    |> case do
      [] -> nil
      list -> list
    end
  end

  defp file_attachments_json(_files), do: nil

  # The quoted message, stored as the message's context: redacted and bounded
  # as message text is.
  defp reply_to_json(%{} = quoted) do
    id = present(quoted[:message_id])
    text = quoted[:text] |> to_string() |> String.trim()

    if is_binary(id) and text != "" do
      %{
        "message_id" => id,
        "sender_name" => bounded(quoted[:sender_name] || "", 256),
        "text" => text |> redact() |> bounded(@max_text_bytes),
        "sent_at_ms" => if(is_integer(quoted[:sent_at_ms]), do: quoted[:sent_at_ms], else: 0)
      }
    end
  end

  defp reply_to_json(_quoted), do: nil

  defp message_json(message) do
    json = %{
      "message_id" => message.message_id,
      "sender_id" => message.sender_id,
      "sender_name" => message.sender_name,
      "text" => message.text,
      "sent_at_ms" => message.sent_at_ms
    }

    json = if message.reply_to, do: Map.put(json, "reply_to", message.reply_to), else: json

    json =
      if message.sent_at_verified,
        do: Map.put(json, "sent_at_verified", true),
        else: json

    json =
      if message.sender_type, do: Map.put(json, "sender_type", message.sender_type), else: json

    json =
      if message.bot_user_id, do: Map.put(json, "bot_user_id", message.bot_user_id), else: json

    json =
      if message.bot_team_id, do: Map.put(json, "bot_team_id", message.bot_team_id), else: json

    if is_list(message[:file_attachments]) and message[:file_attachments] != [],
      do: Map.put(json, "file_attachments", message.file_attachments),
      else: json
  end

  defp optional_bounded(value, max) when is_binary(value) do
    case value |> String.trim() |> bounded(max) do
      "" -> nil
      nonblank -> nonblank
    end
  end

  defp optional_bounded(_value, _max), do: nil

  defp keys(attrs, keys, t) do
    values = Map.new(keys, &{&1, present(attrs[&1])})

    cond do
      Enum.any?(values, fn {_key, value} -> is_nil(value) end) -> {:error, :invalid}
      Map.has_key?(values, :provider) and values.provider not in t.providers -> {:error, :invalid}
      true -> {:ok, values}
    end
  end

  # The unsettled batches of a connect (or one chat of it) that no longer
  # answers, or that answer as another Router than `router_agent_id`, and
  # their private investigations still running: they are settled `stale` at
  # once and never claimed again, so nothing of them reaches the chat.
  defp stale_unsettled(t, tenant_id, provider, connect_id, chat_id, router_agent_id, now) do
    case Repo.query(
           """
           UPDATE #{t.batches} SET
             state = 'stale', reason_code = 'source_disabled', lease_holder = NULL,
             lease_until = NULL, settled_at = $6, updated_at = $6
           WHERE tenant_id = $1 AND provider = $2 AND connect_id = $3
             AND ($4::text IS NULL OR chat_id = $4)
             AND ($5::text IS NULL OR router_agent_id <> $5)
             AND (state IN ('collecting', 'claimed')
                  OR (state = 'applied' AND decision_kind = 'delegate'
                      AND reason_code = 'investigating'))
           """,
           [tenant_id, provider, connect_id, chat_id, router_agent_id, now]
         ) do
      {:ok, _result} -> :ok
      {:error, _reason} = error -> error
    end
  end

  defp release_inactive_owner(t, tenant_id, provider, chat_id, connect_id, now) do
    case select(
           """
           SELECT c.connect_id, c.group_id, COALESCE(s.enabled, false)
           FROM #{t.chats} c
           LEFT JOIN #{t.sources} s
             ON s.tenant_id = c.tenant_id AND s.provider = c.provider AND s.connect_id = c.connect_id
           WHERE c.tenant_id = $1 AND c.provider = $2 AND c.chat_id = $3
             AND c.enabled = true AND c.connect_id <> $4
           FOR UPDATE OF c
           """,
           [tenant_id, provider, chat_id, connect_id],
           :rows
         ) do
      {:ok, []} ->
        :ok

      {:ok, [[owner_connect_id, owner_group_id, true]]} ->
        {:error,
         {:chat_already_claimed, %{group_id: owner_group_id, connect_id: owner_connect_id}}}

      {:ok, [[owner_connect_id, _owner_group_id, false]]} ->
        case Repo.query(
               """
               UPDATE #{t.chats} SET enabled = false, updated_at = $5
               WHERE tenant_id = $1 AND provider = $2 AND connect_id = $3 AND chat_id = $4
                 AND enabled = true
               """,
               [tenant_id, provider, owner_connect_id, chat_id, now]
             ) do
          {:ok, _} -> :ok
          {:error, _reason} = error -> error
        end

      {:error, _reason} = error ->
        error
    end
  end

  defp transaction(fun) do
    case Repo.transaction(fn ->
           case fun.() do
             {:ok, _} = ok -> ok
             {:ok, _status, _id} = ok -> ok
             {:error, reason} -> Repo.rollback(reason)
           end
         end) do
      {:ok, result} -> result
      {:error, _reason} = error -> error
    end
  end

  defp select(sql, params, shape \\ :maps) do
    case Repo.query(sql, params) do
      {:ok, %{rows: rows}} when shape == :rows ->
        {:ok, rows}

      {:ok, %{columns: columns, rows: rows}} ->
        # Column names come from this module's own SQL.
        keys = Enum.map(columns, &String.to_atom/1)
        {:ok, Enum.map(rows, &(keys |> Enum.zip(&1) |> Map.new()))}

      {:error, _reason} = error ->
        error
    end
  end

  defp select_one(sql, params) do
    case select(sql, params) do
      {:ok, [row]} -> {:ok, row}
      {:ok, []} -> {:ok, nil}
      {:error, _reason} = error -> error
    end
  end

  defp family(opts) do
    family = Map.fetch!(@families, Keyword.get(opts, :family, :lark_suite))

    Map.merge(family, %{
      sources: family.prefix <> "_sources",
      chats: family.prefix <> "_chats",
      batches: family.prefix <> "_batches"
    })
  end

  defp now(opts) do
    case Keyword.get(opts, :now) do
      %DateTime{} = at -> DateTime.to_naive(at)
      %NaiveDateTime{} = at -> at
      nil -> DateTime.to_naive(SystemsClock.utc_now())
    end
  end

  @doc false
  def to_us(%NaiveDateTime{} = at),
    do: at |> DateTime.from_naive!("Etc/UTC") |> DateTime.to_unix(:microsecond)

  def to_us(_at), do: nil

  defp from_us(us), do: us |> DateTime.from_unix!(:microsecond) |> DateTime.to_naive()

  defp present(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      value -> value
    end
  end

  defp present(_value), do: nil

  defp bounded(value, max) when is_binary(value) do
    if byte_size(value) <= max,
      do: value,
      else: value |> binary_part(0, max) |> String.chunk(:valid) |> hd()
  end

  defp bounded(_value, _max), do: ""
end
