defmodule SalixIM.ConversationThreads do
  @moduledoc """
  Bounded per-thread summary projection for `user_chat` conversations.

  Rows are created lazily on the first visible reply (`reply_count >= 1`)
  inside `SalixIM.ConversationPGStore`'s existing row-locked conversation
  transaction with zero S3 I/O inside the write transaction.
  """

  alias SalixIM.{ConversationArchive, ConversationPGStore, ConversationQuestion, PlatformMessage}
  alias SalixStore.{JSON, Repo}

  @max_preview_chars 200
  @max_participants 8
  @max_unread_count 1_000
  @default_backfill_batch 100

  @doc """
  Normalizes a stored message for thread visibility and summary extraction.

  Inbound third-party messages (`telegram`, `wechat`, `signal`, `slack`,
  `feishu`, `lark`, `imessage`, `discord`) are persisted with
  `actor_type: "system"` and `agent_input` without `platform_message`;
  `PlatformMessage.inbound/1` derives the public presentation without I/O.
  """
  def normalize_for_projection(%{"actor_type" => "system", "agent_input" => input} = message)
      when is_map(input) and not is_map_key(message, "platform_message") do
    case PlatformMessage.inbound(input) do
      %{} = presentation -> Map.put(message, "platform_message", presentation)
      _ -> message
    end
  end

  def normalize_for_projection(message), do: message

  @doc """
  Projects a committed reply into `salix_conversation_threads` inside the
  caller's active `SalixStore.Repo` transaction.

  Standalone root messages (`message_id == root_id`) do not create rows
  (zero write amplification, zero `reply_count == 0` dead rows).
  """
  def project_message!(scope, %{"kind" => "user_chat"}, message) when is_map(message) do
    normalized = normalize_for_projection(message)
    root_id = normalized["thread_root_message_id"] || normalized["message_id"]

    record_question_decider!(scope, normalized)

    cond do
      visible_normalized_message?(normalized) ->
        if normalized["message_id"] != root_id do
          upsert_reply!(scope, root_id, normalized)
        end

      silent_question_answer_for_projection?(normalized) and normalized["message_id"] != root_id ->
        clear_existing_thread_pending_card!(scope, root_id, normalized)

      true ->
        :ok
    end

    :ok
  end

  def project_message!(_scope, _conversation, _message), do: :ok

  @doc """
  Batch-loads active thread summaries (`reply_count > 0`) for the given
  `root_message_ids` in a single indexed query.
  """
  def summaries_by_roots(_scope, []), do: {:ok, %{}}

  def summaries_by_roots(scope, root_message_ids) when is_list(root_message_ids) do
    ids =
      root_message_ids
      |> Enum.filter(&(is_binary(&1) and &1 != ""))
      |> Enum.uniq()

    if ids == [] do
      {:ok, %{}}
    else
      case query(
             """
             SELECT root_message_id, root_seq, root_actor_type, root_platform_source,
                    root_preview, root_created_at, reply_count, last_reply_seq,
                    last_reply_message_id, last_reply_at, last_reply_preview,
                    last_reply_actor_type, last_reply_platform_source,
                    participants, has_pending_card, latest_task_conversation_id
             FROM salix_conversation_threads
             WHERE group_id = $1 AND conversation_id = $2
               AND root_message_id = ANY($3::text[])
               AND reply_count > 0
             """,
             [scope.group_id, scope.conversation_id, ids]
           ) do
        {:ok, %{rows: rows}} ->
          summaries =
            rows
            |> Enum.map(&decode_summary/1)
            |> then(&attach_task_titles(scope, &1))

          {:ok, Map.new(summaries, &{&1["root_message_id"], &1})}

        {:error, _} ->
          {:error, :unavailable}
      end
    end
  end

  @doc """
  Returns a single thread summary (or `{:ok, nil}` when absent).
  """
  def get_summary(scope, root_message_id) when is_binary(root_message_id) do
    case query(
           """
           SELECT root_message_id, root_seq, root_actor_type, root_platform_source,
                  root_preview, root_created_at, reply_count, last_reply_seq,
                  last_reply_message_id, last_reply_at, last_reply_preview,
                  last_reply_actor_type, last_reply_platform_source,
                  participants, has_pending_card, latest_task_conversation_id
           FROM salix_conversation_threads
           WHERE group_id = $1 AND conversation_id = $2 AND root_message_id = $3
           """,
           [scope.group_id, scope.conversation_id, root_message_id]
         ) do
      {:ok, %{rows: [row]}} ->
        [summary] = attach_task_titles(scope, [decode_summary(row)])
        {:ok, summary}

      {:ok, %{rows: []}} ->
        {:ok, nil}

      {:error, _} ->
        {:error, :unavailable}
    end
  end

  @doc """
  Keyset-paginated list of active threads (`reply_count > 0`), ordered by
  `last_reply_at DESC, root_message_id DESC` using `salix_conversation_threads_active_idx`.

  When `unread_filter` is provided, unread filtering (including per-thread
  `read_seq` overrides and `marked_unread` pins) executes inside the single
  indexed SQL query with exact microsecond keyset pagination.
  """
  def list_active(scope, opts \\ []) do
    limit = opts |> Keyword.get(:limit, 50) |> max(1) |> min(200)
    cursor = Keyword.get(opts, :cursor)
    platform = Keyword.get(opts, :platform)
    exclude_root_ids = Keyword.get(opts, :exclude_root_ids, [])
    unread_filter = Keyword.get(opts, :unread_filter)

    {join_sql, clauses, params} =
      {"", ["t.group_id = $1", "t.conversation_id = $2", "t.reply_count > 0"],
       [scope.group_id, scope.conversation_id]}
      |> add_cursor_clause(cursor)
      |> add_platform_clause(platform)
      |> add_exclude_clause(exclude_root_ids)
      |> add_unread_filter_clause(unread_filter)

    limit_idx = length(params) + 1

    sql = """
    SELECT t.root_message_id, t.root_seq, t.root_actor_type, t.root_platform_source,
           t.root_preview, t.root_created_at, t.reply_count, t.last_reply_seq,
           t.last_reply_message_id, t.last_reply_at, t.last_reply_preview,
           t.last_reply_actor_type, t.last_reply_platform_source,
           t.participants, t.has_pending_card, t.latest_task_conversation_id
    FROM salix_conversation_threads t
    #{join_sql}
    WHERE #{Enum.join(clauses, " AND ")}
    ORDER BY t.last_reply_at DESC, t.root_message_id DESC
    LIMIT $#{limit_idx}
    """

    case query(sql, params ++ [limit + 1]) do
      {:ok, %{rows: rows}} ->
        has_more = length(rows) > limit

        items =
          rows
          |> Enum.take(limit)
          |> Enum.map(&decode_summary/1)
          |> then(&attach_task_titles(scope, &1))

        next_cursor =
          if has_more do
            last = List.last(items)
            encode_cursor(last["_last_reply_at_us"], last["root_message_id"])
          end

        {:ok,
         %{
           "data" => Enum.map(items, &Map.delete(&1, "_last_reply_at_us")),
           "has_more" => has_more,
           "next_cursor" => next_cursor
         }}

      {:error, _} ->
        {:error, :unavailable}
    end
  end

  @doc """
  Batch-resolves the originating thread's root message ID and first-message
  preview for a list of `parent_message_ids` in a single indexed SQL query.
  """
  def origin_thread_previews(_scope, []), do: {:ok, %{}}

  def origin_thread_previews(scope, parent_message_ids) when is_list(parent_message_ids) do
    ids =
      parent_message_ids
      |> Enum.filter(&(is_binary(&1) and &1 != ""))
      |> Enum.uniq()

    if ids == [] do
      {:ok, %{}}
    else
      case query(
             """
             SELECT
               m.message_id,
               COALESCE(m.thread_root_message_id, m.message_id) AS root_id,
               t.root_preview,
               r.seq AS root_seq,
               r.payload AS root_payload
             FROM salix_conversation_messages m
             LEFT JOIN salix_conversation_threads t
               ON t.group_id = m.group_id
              AND t.conversation_id = m.conversation_id
              AND t.root_message_id = COALESCE(m.thread_root_message_id, m.message_id)
              AND t.reply_count > 0
             LEFT JOIN salix_conversation_messages r
               ON t.root_preview IS NULL
              AND r.group_id = m.group_id
              AND r.conversation_id = m.conversation_id
              AND r.message_id = COALESCE(m.thread_root_message_id, m.message_id)
              AND NOT r.tombstone
             WHERE m.group_id = $1
               AND m.conversation_id = $2
               AND m.message_id = ANY($3::text[])
               AND NOT m.tombstone
             """,
             [scope.group_id, scope.conversation_id, ids]
           ) do
        {:ok, %{rows: rows}} ->
          previews =
            Enum.reduce(rows, %{}, fn
              [msg_id, root_id, thread_root_preview, root_seq, root_payload], acc ->
                preview =
                  origin_preview_from_row(
                    thread_root_preview,
                    root_seq,
                    root_payload
                  )

                if is_binary(root_id) and root_id != "" and is_binary(preview) and preview != "" do
                  Map.put(acc, msg_id, %{
                    "root_message_id" => root_id,
                    "preview" => preview
                  })
                else
                  acc
                end
            end)

          {:ok, previews}

        {:error, _} ->
          {:error, :unavailable}
      end
    end
  end

  defp origin_preview_from_row(thread_root_preview, _root_seq, _root_payload)
       when is_binary(thread_root_preview) and thread_root_preview != "" do
    if String.trim(thread_root_preview) != "", do: thread_root_preview, else: nil
  end

  defp origin_preview_from_row(_thread_root_preview, root_seq, root_payload) do
    with true <- is_binary(root_payload),
         %{} = decoded <- safe_decode_term(root_payload) do
      msg =
        decoded
        |> then(fn m -> if is_integer(root_seq), do: Map.put_new(m, "seq", root_seq), else: m end)
        |> normalize_for_projection()

      if visible_normalized_message?(msg) do
        extract_preview(msg)
      end
    else
      _ -> nil
    end
  end

  @doc """
  Extracts the last valid non-empty `agent_task` `conversation_id` from
  `conversation_ref` blocks in a message's `content` (and optional `refs`).
  """
  def extract_latest_task_id(message) when is_map(message) do
    content_blocks = if is_list(message["content"]), do: message["content"], else: []
    ref_blocks = if is_list(message["refs"]), do: message["refs"], else: []

    (content_blocks ++ ref_blocks)
    |> Enum.reduce(nil, fn
      %{
        "type" => "conversation_ref",
        "kind" => "agent_task",
        "conversation_id" => id
      },
      acc
      when is_binary(id) ->
        case id |> JSON.strip_nul() |> String.trim() do
          "" -> acc
          trimmed -> trimmed
        end

      _other, acc ->
        acc
    end)
  end

  def extract_latest_task_id(_), do: nil

  defp attach_task_titles(_scope, []), do: []

  defp attach_task_titles(scope, summaries) when is_list(summaries) do
    task_ids =
      summaries
      |> Enum.map(& &1["_latest_task_conversation_id"])
      |> Enum.filter(&(is_binary(&1) and &1 != ""))
      |> Enum.uniq()

    if task_ids == [] do
      Enum.map(summaries, &Map.delete(&1, "_latest_task_conversation_id"))
    else
      titles_by_id =
        case query(
               """
               SELECT conversation_id, metadata
               FROM salix_conversations
               WHERE group_id = $1
                 AND conversation_id = ANY($2::text[])
                 AND kind = 'agent_task'
                 AND deleted_at IS NULL
               """,
               [scope.group_id, task_ids]
             ) do
          {:ok, %{rows: rows}} ->
            Enum.reduce(rows, %{}, fn [conv_id, metadata_bin], acc ->
              with %{} = metadata <- safe_decode_term(metadata_bin),
                   title when is_binary(title) <- metadata["title"],
                   trimmed when trimmed != "" <- String.trim(title) do
                Map.put(acc, conv_id, trimmed)
              else
                _ -> acc
              end
            end)

          {:error, _} ->
            %{}
        end

      Enum.map(summaries, fn summary ->
        task_id = summary["_latest_task_conversation_id"]
        cleaned = Map.delete(summary, "_latest_task_conversation_id")

        case task_id && Map.get(titles_by_id, task_id) do
          title when is_binary(title) and title != "" ->
            cleaned
            |> Map.put("task_conversation_id", task_id)
            |> Map.put("task_title", title)

          _ ->
            cleaned
        end
      end)
    end
  end

  defp safe_decode_term(bin) when is_binary(bin) do
    :erlang.binary_to_term(bin, [:safe])
  rescue
    _ -> nil
  end

  defp safe_decode_term(_), do: nil

  @doc """
  Counts unread active threads in a single bounded indexed SQL query
  (capped at #{@max_unread_count}, zero tuples transferred).
  """
  def count_unread(
        scope,
        baseline_seq,
        muted_ids \\ [],
        marked_unread_ids \\ [],
        read_overrides \\ []
      )
      when is_integer(baseline_seq) and baseline_seq >= 0 and is_list(muted_ids) and
             is_list(marked_unread_ids) and is_list(read_overrides) do
    {read_ids, read_seqs} = Enum.unzip(read_overrides)

    unread_filter = %{
      baseline_seq: baseline_seq,
      marked_unread_ids: marked_unread_ids,
      read_override_ids: read_ids,
      read_override_seqs: read_seqs
    }

    {join_sql, clauses, params} =
      {"", ["t.group_id = $1", "t.conversation_id = $2", "t.reply_count > 0"],
       [scope.group_id, scope.conversation_id]}
      |> add_exclude_clause(muted_ids)
      |> add_unread_filter_clause(unread_filter)

    limit_idx = length(params) + 1

    sql = """
    SELECT COUNT(*)
    FROM (
      SELECT 1
      FROM salix_conversation_threads t
      #{join_sql}
      WHERE #{Enum.join(clauses, " AND ")}
      LIMIT $#{limit_idx}
    ) sub
    """

    case query(sql, params ++ [@max_unread_count]) do
      {:ok, %{rows: [[count]]}} -> {:ok, count}
      {:error, _} -> {:error, :unavailable}
    end
  end

  @doc """
  Asynchronously hydrates `salix_conversation_threads` rows whose root message
  was cold-archived in S3 when the first reply arrived (`root_actor_type IS NULL`).

  Loads root messages outside any PG transaction (allowing S3 archive hydration),
  then updates only the root metadata columns and merges `root_participant` inside
  a short row-locked transaction without touching `reply_count` or `last_reply_*`.
  """
  def hydrate_cold_roots(scope, limit \\ 20)
      when is_integer(limit) and limit >= 1 do
    limit = min(limit, 100)

    case query(
           """
           SELECT root_message_id
           FROM salix_conversation_threads
           WHERE group_id = $1 AND conversation_id = $2 AND root_actor_type IS NULL
           ORDER BY root_message_id
           LIMIT $3
           """,
           [scope.group_id, scope.conversation_id, limit]
         ) do
      {:ok, %{rows: rows}} ->
        summary =
          Enum.reduce(rows, %{hydrated: 0, unknown: 0, skipped: 0}, fn [root_id], acc ->
            case hydrate_cold_root(scope, root_id) do
              :hydrated -> %{acc | hydrated: acc.hydrated + 1}
              :unknown -> %{acc | unknown: acc.unknown + 1}
              :skipped -> %{acc | skipped: acc.skipped + 1}
            end
          end)

        {:ok, summary}

      {:error, _} ->
        {:error, :unavailable}
    end
  end

  @doc """
  Prepares one O(N) keyset-paginated backfill batch (`seq > after_seq`,
  `batch_size + 1` lookahead) OUTSIDE the write transaction so hot PG + S3 cold
  archive hydration never holds a PG row lock.

  Mutating the conversation must still go through
  `ConversationServer.backfill_thread_projection/4`.
  """
  def prepare_backfill_batch(scope, after_seq, batch_size \\ @default_backfill_batch)
      when is_integer(after_seq) and after_seq >= 0 and is_integer(batch_size) do
    batch_size = batch_size |> max(1) |> min(500)

    with {:ok, snapshots} <- load_unindexed_snapshots(scope, after_seq, batch_size + 1) do
      has_more = length(snapshots) > batch_size
      page_snaps = Enum.take(snapshots, batch_size)

      with {:ok, messages} <- ConversationArchive.hydrate_many(page_snaps),
           resolved = resolve_batch_roots(scope, messages),
           affected_roots =
             resolved
             |> Enum.filter(fn {msg, root_id} -> msg["message_id"] != root_id end)
             |> Enum.map(&elem(&1, 1))
             |> Enum.uniq(),
           {:ok, hydrated_threads} <-
             load_hydrated_threads_outside_tx(scope, affected_roots, resolved) do
        next_seq =
          case resolved do
            [] -> after_seq
            list -> list |> List.last() |> elem(0) |> Map.get("seq", after_seq)
          end

        {:ok,
         %{
           resolved: resolved,
           hydrated_threads: hydrated_threads,
           after_seq: next_seq,
           has_more: has_more,
           updated: length(resolved)
         }}
      end
    end
  end

  @doc """
  Prepares one bounded O(batch_size) batch of `question_state_indexed_seq`
  backfill work outside the write transaction: hydrates at most `batch_size`
  messages (`seq > effective_after_seq`) and, for any non-root reply whose root
  is neither in this batch nor already staged in `salix_conversation_thread_backfill`,
  hydrates only that root message itself (never re-reading full threads).
  """
  def prepare_question_state_backfill_batch(
        scope,
        effective_after_seq,
        batch_size \\ @default_backfill_batch
      )
      when is_integer(effective_after_seq) and effective_after_seq >= 0 and
             is_integer(batch_size) do
    batch_size = batch_size |> max(1) |> min(500)

    with {:ok, snap_pairs} <-
           ConversationPGStore.message_snapshots_with_thread_root(
             scope,
             "m.seq > $3 AND NOT m.tombstone ORDER BY m.seq ASC LIMIT $4",
             [effective_after_seq, batch_size + 1]
           ) do
      has_more = length(snap_pairs) > batch_size
      page_pairs = Enum.take(snap_pairs, batch_size)
      page_snaps = Enum.map(page_pairs, &elem(&1, 0))
      sql_roots = Map.new(page_pairs, fn {snap, sql_root} -> {snap.message_id, sql_root} end)

      with {:ok, raw_messages} <- ConversationArchive.hydrate_many(page_snaps) do
        messages =
          Enum.map(raw_messages, fn msg ->
            case Map.get(sql_roots, msg["message_id"]) do
              root when is_binary(root) and root != "" ->
                Map.put(msg, "thread_root_message_id", root)

              _ ->
                msg
            end
          end)

        normalized = Enum.map(messages, &normalize_for_projection/1)
        batch_deciders = extract_question_deciders_batch(normalized)

        batch_msg_ids = MapSet.new(messages, & &1["message_id"])

        candidate_roots =
          messages
          |> Enum.filter(fn msg ->
            root_id = msg["thread_root_message_id"]
            is_binary(root_id) and root_id != "" and root_id != msg["message_id"]
          end)
          |> Enum.map(& &1["thread_root_message_id"])
          |> Enum.uniq()
          |> Enum.reject(&MapSet.member?(batch_msg_ids, &1))

        with {:ok, already_staged} <-
               if(effective_after_seq > 0,
                 do: staged_backfill_roots(scope, candidate_roots),
                 else: {:ok, MapSet.new()}
               ),
             missing_root_ids =
               Enum.reject(candidate_roots, &MapSet.member?(already_staged, &1)),
             {:ok, missing_roots} <- load_single_messages_by_ids(scope, missing_root_ids) do
          next_seq =
            case messages do
              [] -> effective_after_seq
              list -> list |> List.last() |> Map.get("seq", effective_after_seq)
            end

          {:ok,
           %{
             messages: messages,
             missing_roots: missing_roots,
             batch_deciders: batch_deciders,
             after_seq: next_seq,
             has_more: has_more,
             updated: length(messages)
           }}
        end
      end
    end
  end

  defp staged_backfill_roots(_scope, []), do: {:ok, MapSet.new()}

  defp staged_backfill_roots(scope, root_ids) do
    case query(
           """
           SELECT root_message_id
           FROM salix_conversation_thread_backfill
           WHERE group_id = $1 AND conversation_id = $2
             AND root_message_id = ANY($3::text[])
           """,
           [scope.group_id, scope.conversation_id, root_ids]
         ) do
      {:ok, %{rows: rows}} -> {:ok, MapSet.new(rows, &hd/1)}
      {:error, _} -> {:error, :unavailable}
    end
  end

  defp load_single_messages_by_ids(_scope, []), do: {:ok, %{}}

  defp load_single_messages_by_ids(scope, message_ids) do
    with {:ok, snaps} <-
           ConversationPGStore.message_snapshots(
             scope,
             "m.message_id = ANY($3::text[]) AND NOT m.tombstone",
             [message_ids]
           ),
         {:ok, msgs} <- ConversationArchive.hydrate_many(snaps) do
      {:ok, Map.new(msgs, &{&1["message_id"], &1})}
    end
  end

  @doc """
  Applies one O(batch_size) forward incremental backfill batch into
  `salix_conversation_thread_backfill` and `salix_conversation_question_deciders`
  inside an active `locked(scope)` write transaction.
  """
  def apply_question_state_backfill_batch_in_tx!(scope, batch, _effective_after_seq) do
    messages = batch.messages
    missing_roots = batch.missing_roots
    roots_in_batch = Map.new(messages, &{&1["message_id"], &1})

    touched_roots =
      messages
      |> Enum.filter(fn msg ->
        root_id = msg["thread_root_message_id"]
        is_binary(root_id) and root_id != "" and root_id != msg["message_id"]
      end)
      |> Enum.map(& &1["thread_root_message_id"])
      |> Enum.uniq()

    if touched_roots != [] do
      existing_staged =
        case Repo.query!(
               """
               SELECT root_message_id, summary
               FROM salix_conversation_thread_backfill
               WHERE group_id = $1 AND conversation_id = $2
                 AND root_message_id = ANY($3::text[])
               """,
               [scope.group_id, scope.conversation_id, touched_roots]
             ) do
          %{rows: rows} -> Map.new(rows, fn [rid, summary] -> {rid, summary} end)
        end

      updated_staged =
        Enum.reduce(messages, existing_staged, fn raw_msg, staged ->
          norm = normalize_for_projection(raw_msg)
          root_id = norm["thread_root_message_id"]

          if is_binary(root_id) and root_id != "" and root_id != norm["message_id"] do
            entry =
              Map.get(staged, root_id) ||
                init_backfill_entry(
                  root_id,
                  Map.get(roots_in_batch, root_id) || Map.get(missing_roots, root_id),
                  norm
                )

            Map.put(staged, root_id, fold_reply_into_backfill_entry(entry, norm))
          else
            staged
          end
        end)

      upsert_staged_backfill_batch!(scope, Map.take(updated_staged, touched_roots))
    end

    upsert_question_deciders_batch!(scope, batch.batch_deciders)
    touched_roots
  end

  @doc """
  Publishes one bounded batch (at most `batch_size` roots) from
  `salix_conversation_thread_backfill` into `salix_conversation_threads` using
  single-statement `unnest` batch upsert and `ANY` batch delete, tagging each
  published row with `"_gen" => gen` in `pending_question_state`.
  Returns `{processed_count, next_cursor, has_more_staged?}`.
  """
  def publish_question_state_backfill_batch_in_tx!(scope, gen, cursor, batch_size)
      when is_integer(gen) and is_integer(batch_size) and batch_size >= 1 do
    %{rows: rows} =
      if is_binary(cursor) and cursor != "" do
        Repo.query!(
          """
          SELECT root_message_id, summary
          FROM salix_conversation_thread_backfill
          WHERE group_id = $1 AND conversation_id = $2
            AND root_message_id > $3
          ORDER BY root_message_id ASC
          LIMIT $4
          """,
          [scope.group_id, scope.conversation_id, cursor, batch_size]
        )
      else
        Repo.query!(
          """
          SELECT root_message_id, summary
          FROM salix_conversation_thread_backfill
          WHERE group_id = $1 AND conversation_id = $2
          ORDER BY root_message_id ASC
          LIMIT $3
          """,
          [scope.group_id, scope.conversation_id, batch_size]
        )
      end

    publish_staged_rows_in_tx!(scope, gen, rows)

    next_cursor =
      case List.last(rows) do
        [last_root_id, _] -> last_root_id
        nil -> cursor
      end

    {length(rows), next_cursor, length(rows) >= batch_size}
  end

  @doc """
  Publishes a bounded set of specific `root_ids` (`<= batch_size`) from
  `salix_conversation_thread_backfill` into `salix_conversation_threads` tagged
  with `"_gen" => gen`. Used to keep already-published roots fresh when new
  messages arrive during `"publish"` or `"cleanup"` without resetting cursors.
  """
  def publish_staged_roots_in_tx!(_scope, _gen, []), do: :ok

  def publish_staged_roots_in_tx!(scope, gen, root_ids) when is_integer(gen) do
    %{rows: rows} =
      Repo.query!(
        """
        SELECT root_message_id, summary
        FROM salix_conversation_thread_backfill
        WHERE group_id = $1 AND conversation_id = $2
          AND root_message_id = ANY($3::text[])
        """,
        [scope.group_id, scope.conversation_id, root_ids]
      )

    publish_staged_rows_in_tx!(scope, gen, rows)
    :ok
  end

  defp publish_staged_rows_in_tx!(_scope, _gen, []), do: :ok

  defp publish_staged_rows_in_tx!(scope, gen, rows) do
    {to_upsert, to_delete} =
      Enum.reduce(rows, {[], []}, fn [root_id, s], {ups, dels} ->
        if (s["reply_count"] || 0) > 0 do
          pqs =
            (s["pending_question_state"] || empty_pending_question_state())
            |> Map.put("_gen", gen)

          entry = %{
            root_message_id: root_id,
            root_seq: s["root_seq"],
            root_actor_type: s["root_actor_type"],
            root_platform_source: s["root_platform_source"],
            root_preview: s["root_preview"],
            root_created_at: parse_staged_datetime(s["root_created_at"]),
            reply_count: s["reply_count"],
            last_reply_seq: s["last_reply_seq"],
            last_reply_message_id: s["last_reply_message_id"],
            last_reply_at: parse_staged_datetime(s["last_reply_at"]),
            last_reply_preview: s["last_reply_preview"],
            last_reply_actor_type: s["last_reply_actor_type"],
            last_reply_platform_source: s["last_reply_platform_source"],
            participants: s["participants"] || [],
            has_pending_card: pending_card_open?(pqs),
            latest_task_conversation_id: s["latest_task_conversation_id"],
            pending_question_state: pqs
          }

          {[entry | ups], dels}
        else
          {ups, [root_id | dels]}
        end
      end)

    if to_upsert != [] do
      upsert_rebuilt_summaries_batch!(scope, Enum.reverse(to_upsert))
    end

    if to_delete != [] do
      Repo.query!(
        """
        DELETE FROM salix_conversation_threads
        WHERE group_id = $1 AND conversation_id = $2
          AND root_message_id = ANY($3::text[])
        """,
        [scope.group_id, scope.conversation_id, to_delete]
      )
    end
  end

  @doc """
  Scans at most `batch_size` rows in `salix_conversation_threads` in PK order
  (`root_message_id > cursor`), deleting any rows whose `pending_question_state`
  does not carry the current backfill generation `gen`. Zero filtered-out rows.
  Returns `{scanned_count, deleted_count, last_root_id}`.
  """
  def cleanup_stale_threads_page_in_tx!(scope, gen, cursor, batch_size)
      when is_integer(gen) and is_integer(batch_size) and batch_size >= 1 do
    %{rows: rows} =
      if is_binary(cursor) and cursor != "" do
        Repo.query!(
          """
          SELECT root_message_id,
                 (pending_question_state IS NULL
                  OR COALESCE((pending_question_state->>'_gen')::bigint, 0) <> $3) AS is_stale
          FROM salix_conversation_threads
          WHERE group_id = $1 AND conversation_id = $2
            AND root_message_id > $4
          ORDER BY root_message_id ASC
          LIMIT $5
          """,
          [scope.group_id, scope.conversation_id, gen, cursor, batch_size]
        )
      else
        Repo.query!(
          """
          SELECT root_message_id,
                 (pending_question_state IS NULL
                  OR COALESCE((pending_question_state->>'_gen')::bigint, 0) <> $3) AS is_stale
          FROM salix_conversation_threads
          WHERE group_id = $1 AND conversation_id = $2
          ORDER BY root_message_id ASC
          LIMIT $4
          """,
          [scope.group_id, scope.conversation_id, gen, batch_size]
        )
      end

    stale_ids =
      for [root_id, true] <- rows, do: root_id

    if stale_ids != [] do
      Repo.query!(
        """
        DELETE FROM salix_conversation_threads
        WHERE group_id = $1 AND conversation_id = $2
          AND root_message_id = ANY($3::text[])
        """,
        [scope.group_id, scope.conversation_id, stale_ids]
      )
    end

    last_root_id =
      case List.last(rows) do
        [rid, _] -> rid
        nil -> cursor
      end

    {length(rows), length(stale_ids), last_root_id}
  end

  @doc """
  Deletes at most `batch_size` staging rows from `salix_conversation_thread_backfill`
  for a conversation that has already reached `question_state_complete?` (no
  conversation write lock required).
  """
  def prune_completed_staging_for_scope(scope, batch_size \\ @default_backfill_batch)
      when is_integer(batch_size) and batch_size >= 1 do
    case query(
           """
           DELETE FROM salix_conversation_thread_backfill
           WHERE ctid IN (
             SELECT b.ctid
             FROM salix_conversation_thread_backfill b
             JOIN salix_conversations c USING (group_id, conversation_id)
             WHERE b.group_id = $1 AND b.conversation_id = $2
               AND c.threads_indexed
               AND c.question_state_indexed_seq >= c.message_tail_seq
             LIMIT $3
           )
           """,
           [scope.group_id, scope.conversation_id, batch_size]
         ) do
      {:ok, %{num_rows: deleted}} -> {:ok, deleted}
      {:error, _} -> {:error, :unavailable}
    end
  end

  @doc """
  Scans one bounded PK keyset page (at most `batch_size` rows) of
  `salix_conversation_thread_backfill` with zero filter-discarded rows, then
  deletes only the rows on that page whose conversation has already reached
  `question_state_complete?`.
  """
  def prune_completed_staging_page(after_key \\ nil, batch_size \\ @default_backfill_batch)
      when is_integer(batch_size) and batch_size >= 1 do
    page_result =
      case after_key do
        {g, c, r} when is_binary(g) and is_binary(c) and is_binary(r) ->
          query(
            """
            SELECT group_id, conversation_id, root_message_id
            FROM salix_conversation_thread_backfill
            WHERE (group_id, conversation_id, root_message_id) > ($1, $2, $3)
            ORDER BY group_id ASC, conversation_id ASC, root_message_id ASC
            LIMIT $4
            """,
            [g, c, r, batch_size]
          )

        _ ->
          query(
            """
            SELECT group_id, conversation_id, root_message_id
            FROM salix_conversation_thread_backfill
            ORDER BY group_id ASC, conversation_id ASC, root_message_id ASC
            LIMIT $1
            """,
            [batch_size]
          )
      end

    case page_result do
      {:ok, %{rows: []}} ->
        {:ok, %{scanned: 0, pruned: 0, next_after_key: nil}}

      {:ok, %{rows: rows}} ->
        scanned = length(rows)

        next_after_key =
          if scanned < batch_size do
            nil
          else
            [lg, lc, lr] = List.last(rows)
            {lg, lc, lr}
          end

        {gs, cs, rs} =
          Enum.reduce(rows, {[], [], []}, fn [g, c, r], {ga, ca, ra} ->
            {[g | ga], [c | ca], [r | ra]}
          end)

        case query(
               """
               DELETE FROM salix_conversation_thread_backfill b
               USING unnest($1::text[], $2::text[], $3::text[]) AS u(group_id, conversation_id, root_message_id)
               JOIN salix_conversations c
                 ON c.group_id = u.group_id AND c.conversation_id = u.conversation_id
               WHERE b.group_id = u.group_id
                 AND b.conversation_id = u.conversation_id
                 AND b.root_message_id = u.root_message_id
                 AND c.threads_indexed
                 AND c.question_state_indexed_seq >= c.message_tail_seq
               """,
               [Enum.reverse(gs), Enum.reverse(cs), Enum.reverse(rs)]
             ) do
          {:ok, %{num_rows: deleted}} ->
            {:ok, %{scanned: scanned, pruned: deleted, next_after_key: next_after_key}}

          {:error, _} ->
            {:error, :unavailable}
        end

      {:error, _} ->
        {:error, :unavailable}
    end
  end

  @doc """
  Deletes at most `batch_size` staging rows from `salix_conversation_thread_backfill`.
  """
  def prune_question_state_staging_batch_in_tx!(scope, batch_size)
      when is_integer(batch_size) and batch_size >= 1 do
    %{num_rows: deleted} =
      Repo.query!(
        """
        DELETE FROM salix_conversation_thread_backfill
        WHERE ctid IN (
          SELECT ctid
          FROM salix_conversation_thread_backfill
          WHERE group_id = $1 AND conversation_id = $2
          LIMIT $3
        )
        """,
        [scope.group_id, scope.conversation_id, batch_size]
      )

    deleted
  end

  defp upsert_rebuilt_summaries_batch!(_scope, []), do: :ok

  defp upsert_rebuilt_summaries_batch!(scope, summaries) do
    Repo.query!(
      """
      INSERT INTO salix_conversation_threads
        (group_id, conversation_id, root_message_id, root_seq, root_actor_type,
         root_platform_source, root_preview, root_created_at, reply_count,
         last_reply_seq, last_reply_message_id, last_reply_at, last_reply_preview,
         last_reply_actor_type, last_reply_platform_source, participants, has_pending_card,
         latest_task_conversation_id, pending_question_state)
      SELECT $1, $2, u.root_message_id, u.root_seq, u.root_actor_type,
             u.root_platform_source, u.root_preview, u.root_created_at, u.reply_count,
             u.last_reply_seq, u.last_reply_message_id, u.last_reply_at, u.last_reply_preview,
             u.last_reply_actor_type, u.last_reply_platform_source, u.participants::jsonb,
             u.has_pending_card, u.latest_task_conversation_id, u.pending_question_state::jsonb
      FROM unnest(
        $3::text[], $4::bigint[], $5::text[], $6::text[], $7::text[], $8::timestamptz[],
        $9::integer[], $10::bigint[], $11::text[], $12::timestamptz[], $13::text[],
        $14::text[], $15::text[], $16::text[], $17::boolean[], $18::text[], $19::text[]
      ) AS u(
        root_message_id, root_seq, root_actor_type, root_platform_source, root_preview,
        root_created_at, reply_count, last_reply_seq, last_reply_message_id, last_reply_at,
        last_reply_preview, last_reply_actor_type, last_reply_platform_source,
        participants, has_pending_card, latest_task_conversation_id, pending_question_state
      )
      ON CONFLICT (group_id, conversation_id, root_message_id) DO UPDATE
      SET root_seq = EXCLUDED.root_seq,
          root_actor_type = EXCLUDED.root_actor_type,
          root_platform_source = EXCLUDED.root_platform_source,
          root_preview = EXCLUDED.root_preview,
          root_created_at = EXCLUDED.root_created_at,
          reply_count = EXCLUDED.reply_count,
          last_reply_seq = EXCLUDED.last_reply_seq,
          last_reply_message_id = EXCLUDED.last_reply_message_id,
          last_reply_at = EXCLUDED.last_reply_at,
          last_reply_preview = EXCLUDED.last_reply_preview,
          last_reply_actor_type = EXCLUDED.last_reply_actor_type,
          last_reply_platform_source = EXCLUDED.last_reply_platform_source,
          participants = EXCLUDED.participants,
          has_pending_card = EXCLUDED.has_pending_card,
          latest_task_conversation_id = EXCLUDED.latest_task_conversation_id,
          pending_question_state = EXCLUDED.pending_question_state
      """,
      [
        scope.group_id,
        scope.conversation_id,
        Enum.map(summaries, & &1.root_message_id),
        Enum.map(summaries, & &1.root_seq),
        Enum.map(summaries, & &1.root_actor_type),
        Enum.map(summaries, & &1.root_platform_source),
        Enum.map(summaries, & &1.root_preview),
        Enum.map(summaries, & &1.root_created_at),
        Enum.map(summaries, & &1.reply_count),
        Enum.map(summaries, & &1.last_reply_seq),
        Enum.map(summaries, & &1.last_reply_message_id),
        Enum.map(summaries, & &1.last_reply_at),
        Enum.map(summaries, & &1.last_reply_preview),
        Enum.map(summaries, & &1.last_reply_actor_type),
        Enum.map(summaries, & &1.last_reply_platform_source),
        Enum.map(summaries, &Jason.encode!(&1.participants)),
        Enum.map(summaries, & &1.has_pending_card),
        Enum.map(summaries, & &1.latest_task_conversation_id),
        Enum.map(summaries, &Jason.encode!(&1.pending_question_state))
      ]
    )

    :ok
  end

  defp init_backfill_entry(root_id, raw_root, first_reply_norm) do
    root_norm = if is_map(raw_root), do: normalize_for_projection(raw_root), else: nil

    visible_root =
      if root_norm && visible_normalized_message?(root_norm), do: root_norm, else: nil

    root_independent_q? =
      is_map(visible_root) and agent_question?(visible_root) and
        match?(
          %{"independent" => true},
          ConversationQuestion.question_block(visible_root["content"])
        )

    initial_pqs =
      if root_norm do
        advance_pending_question_state(empty_pending_question_state(), root_norm, root_norm)
      else
        empty_pending_question_state()
      end

    root_dt =
      if visible_root,
        do: message_datetime(visible_root),
        else: message_datetime(first_reply_norm)

    root_participant = if visible_root, do: extract_participant(visible_root), else: nil

    %{
      "root_message_id" => root_id,
      "root_seq" => (root_norm && root_norm["seq"]) || first_reply_norm["seq"],
      "root_actor_type" =>
        if(visible_root,
          do: normalize_actor_type(visible_root) || "unknown",
          else: "unknown"
        ),
      "root_platform_source" =>
        if(visible_root, do: extract_platform_source(visible_root), else: nil),
      "root_preview" => if(visible_root, do: extract_preview(visible_root), else: nil),
      "root_created_at" => DateTime.to_iso8601(root_dt),
      "root_independent_question" => root_independent_q?,
      "reply_count" => 0,
      "last_reply_seq" => nil,
      "last_reply_message_id" => nil,
      "last_reply_at" => nil,
      "last_reply_preview" => nil,
      "last_reply_actor_type" => nil,
      "last_reply_platform_source" => nil,
      "participants" => if(root_participant, do: [root_participant], else: []),
      "latest_task_conversation_id" =>
        if(visible_root, do: extract_latest_task_id(visible_root), else: nil),
      "pending_question_state" => initial_pqs
    }
  end

  defp fold_reply_into_backfill_entry(entry, reply_norm) do
    root_id = entry["root_message_id"]

    root_hint =
      if entry["root_independent_question"] == true do
        %{"message_id" => root_id, "content" => [%{"type" => "question", "independent" => true}]}
      else
        nil
      end

    next_pqs =
      advance_pending_question_state(
        entry["pending_question_state"] || empty_pending_question_state(),
        reply_norm,
        root_hint
      )

    if visible_normalized_message?(reply_norm, root_hint) do
      reply_dt = message_datetime(reply_norm)

      entry
      |> Map.put("reply_count", (entry["reply_count"] || 0) + 1)
      |> Map.put("last_reply_seq", reply_norm["seq"])
      |> Map.put("last_reply_message_id", reply_norm["message_id"])
      |> Map.put("last_reply_at", DateTime.to_iso8601(reply_dt))
      |> Map.put("last_reply_preview", extract_preview(reply_norm))
      |> Map.put("last_reply_actor_type", normalize_actor_type(reply_norm))
      |> Map.put("last_reply_platform_source", extract_platform_source(reply_norm))
      |> Map.put(
        "participants",
        merge_participants(entry["participants"] || [], extract_participant(reply_norm))
      )
      |> Map.put(
        "latest_task_conversation_id",
        extract_latest_task_id(reply_norm) || entry["latest_task_conversation_id"]
      )
      |> Map.put("pending_question_state", next_pqs)
    else
      Map.put(entry, "pending_question_state", next_pqs)
    end
  end

  defp upsert_staged_backfill_batch!(_scope, staged) when map_size(staged) == 0, do: :ok

  defp upsert_staged_backfill_batch!(scope, staged) do
    {root_ids, summaries} =
      Enum.unzip(staged)

    Repo.query!(
      """
      INSERT INTO salix_conversation_thread_backfill
        (group_id, conversation_id, root_message_id, summary)
      SELECT $1, $2, t.root_message_id, t.summary
      FROM unnest($3::text[], $4::jsonb[]) AS t(root_message_id, summary)
      ON CONFLICT (group_id, conversation_id, root_message_id) DO UPDATE
      SET summary = EXCLUDED.summary
      """,
      [scope.group_id, scope.conversation_id, root_ids, summaries]
    )

    :ok
  end

  defp parse_staged_datetime(iso) when is_binary(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, dt, _} -> dt
      _ -> ~U[1970-01-01 00:00:00Z]
    end
  end

  defp parse_staged_datetime(_), do: ~U[1970-01-01 00:00:00Z]

  @doc """
  Batch-upserts earliest `(target_message_id, decider_kind)` entries into
  `salix_conversation_question_deciders` inside an active write transaction.
  """
  def upsert_question_deciders_batch!(_scope, []), do: :ok

  def upsert_question_deciders_batch!(scope, deciders) when is_list(deciders) do
    deduped =
      deciders
      |> Enum.reduce(%{}, fn {target_id, kind, _msg_id, seq} = entry, acc ->
        key = {target_id, kind}

        case Map.get(acc, key) do
          nil -> Map.put(acc, key, entry)
          {_t, _k, _m, prev_seq} when seq < prev_seq -> Map.put(acc, key, entry)
          _ -> acc
        end
      end)
      |> Map.values()

    if deduped != [] do
      target_ids = Enum.map(deduped, &elem(&1, 0))
      kinds = Enum.map(deduped, &elem(&1, 1))
      msg_ids = Enum.map(deduped, &elem(&1, 2))
      seqs = Enum.map(deduped, &elem(&1, 3))

      Repo.query!(
        """
        INSERT INTO salix_conversation_question_deciders
          (group_id, conversation_id, target_message_id, decider_kind, decider_message_id, decider_seq)
        SELECT $1, $2, t.target_message_id, t.decider_kind, t.decider_message_id, t.decider_seq
        FROM unnest($3::text[], $4::text[], $5::text[], $6::bigint[])
          AS t(target_message_id, decider_kind, decider_message_id, decider_seq)
        ON CONFLICT (group_id, conversation_id, target_message_id, decider_kind) DO UPDATE
        SET decider_message_id = EXCLUDED.decider_message_id,
            decider_seq = EXCLUDED.decider_seq
        WHERE EXCLUDED.decider_seq < salix_conversation_question_deciders.decider_seq
        """,
        [scope.group_id, scope.conversation_id, target_ids, kinds, msg_ids, seqs]
      )
    end

    :ok
  end

  @doc """
  Idempotently rebuilds `salix_conversation_threads` rows for the given
  pre-hydrated thread groups inside an active `locked(scope)` write transaction.

  Before upserting each thread, merges any newer hot PG rows (`seq > max_seq`)
  committed concurrently since pre-hydration so live replies are never lost.
  """
  def rebuild_thread_rows_in_tx!(scope, hydrated_threads) when is_map(hydrated_threads) do
    all_deciders =
      Enum.reduce(hydrated_threads, [], fn {root_id, prehydrated_msgs}, deciders_acc ->
        max_seq =
          prehydrated_msgs
          |> Enum.map(&(&1["seq"] || 0))
          |> Enum.max(fn -> 0 end)

        newer_hot =
          case Repo.query!(
                 """
                 SELECT payload
                 FROM salix_conversation_messages
                 WHERE group_id = $1 AND conversation_id = $2
                   AND thread_root_message_id IS NOT NULL
                   AND thread_root_message_id = $3
                   AND seq > $4 AND payload IS NOT NULL AND NOT tombstone
                 ORDER BY seq ASC
                 """,
                 [scope.group_id, scope.conversation_id, root_id, max_seq]
               ) do
            %{rows: rows} ->
              Enum.map(rows, fn [payload] -> :erlang.binary_to_term(payload, [:safe]) end)
          end

        merged =
          (prehydrated_msgs ++ newer_hot)
          |> Enum.uniq_by(& &1["message_id"])
          |> Enum.sort_by(& &1["seq"])

        thread_deciders =
          merged
          |> Enum.map(&normalize_for_projection/1)
          |> extract_question_deciders_batch()

        case build_summary_from_messages(root_id, merged) do
          nil ->
            Repo.query!(
              """
              DELETE FROM salix_conversation_threads
              WHERE group_id = $1 AND conversation_id = $2 AND root_message_id = $3
              """,
              [scope.group_id, scope.conversation_id, root_id]
            )

          summary ->
            upsert_rebuilt_summary!(scope, summary)
        end

        thread_deciders ++ deciders_acc
      end)

    upsert_question_deciders_batch!(scope, all_deciders)
    :ok
  end

  @doc false
  def load_hydrated_threads_outside_tx(_scope, [], _resolved), do: {:ok, %{}}

  def load_hydrated_threads_outside_tx(scope, affected_roots, resolved) do
    batch_by_root =
      resolved
      |> Enum.group_by(&elem(&1, 1), &elem(&1, 0))

    Enum.reduce_while(affected_roots, {:ok, %{}}, fn root_id, {:ok, acc} ->
      with {:ok, snaps} <-
             ConversationPGStore.message_snapshots(
               scope,
               "NOT m.tombstone AND (m.message_id = $3 OR m.thread_root_message_id = $3) ORDER BY m.seq ASC",
               [root_id]
             ),
           {:ok, existing} <- ConversationArchive.hydrate_many(snaps) do
        combined =
          (existing ++ Map.get(batch_by_root, root_id, []))
          |> Enum.uniq_by(& &1["message_id"])
          |> Enum.sort_by(& &1["seq"])

        {:cont, {:ok, Map.put(acc, root_id, combined)}}
      else
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  def encode_cursor(last_reply_at_us, root_message_id)
      when is_integer(last_reply_at_us) and is_binary(root_message_id) do
    %{"t" => last_reply_at_us, "id" => root_message_id}
    |> Jason.encode!()
    |> Base.url_encode64(padding: false)
  end

  def decode_cursor(nil), do: {:ok, nil}
  def decode_cursor(""), do: {:ok, nil}

  def decode_cursor(cursor) when is_binary(cursor) do
    with {:ok, raw} <- Base.url_decode64(cursor, padding: false),
         {:ok, %{"t" => us, "id" => id}} when is_integer(us) and is_binary(id) and id != "" <-
           Jason.decode(raw),
         {:ok, dt} <- DateTime.from_unix(us, :microsecond) do
      {:ok, {dt, id}}
    else
      _ -> {:error, {:bad_request, "invalid cursor"}}
    end
  end

  def decode_cursor(_), do: {:error, {:bad_request, "invalid cursor"}}

  @doc """
  Whether a committed message is visible in a `user_chat` thread projection
  and eligible for thread endpoints and SSE `message` events.
  """
  def visible_thread_message?(message) when is_map(message) do
    message
    |> normalize_for_projection()
    |> visible_normalized_message?()
  end

  def visible_thread_message?(_), do: false

  defp visible_normalized_message?(message, root \\ nil) when is_map(message) do
    base_visible_normalized_message?(message) and not silent_question_answer?(message, root)
  end

  defp base_visible_normalized_message?(message) when is_map(message) do
    is_integer(message["seq"]) and message["seq"] > 0 and
      is_binary(message["message_id"]) and message["message_id"] != "" and
      message["visibility"] not in ["hidden", "private"] and
      not is_map(message["provider_status"]) and
      not is_map(message["provider_effect"]) and
      if is_map(message["agent_input"]) do
        is_map(message["platform_message"])
      else
        visible_actor_or_event?(message)
      end
  end

  defp silent_question_answer_for_projection?(message, root \\ nil) when is_map(message) do
    base_visible_normalized_message?(message) and silent_question_answer?(message, root)
  end

  defp silent_question_answer?(%{"actor_type" => "user"} = message, root) do
    content = message["content"]

    case ConversationQuestion.answer_block(content) do
      nil ->
        false

      answer ->
        cond do
          sf_card_sync_request?(message) ->
            true

          has_non_empty_list?(message["attachments"]) or has_non_empty_list?(message["refs"]) or
              has_content_attachment?(content) ->
            false

          get_in(message, ["metadata", "silent_question_answer"]) == true ->
            true

          independent_question_target?(root, answer) ->
            true

          true ->
            Enum.all?(content, fn
              %{"type" => "question_answer"} ->
                true

              %{"type" => "text", "text" => text} when is_binary(text) ->
                String.trim(text) == ""

              %{"type" => "text"} ->
                true

              _ ->
                false
            end)
        end
    end
  end

  defp silent_question_answer?(_, _root), do: false

  defp independent_question_target?(
         %{"message_id" => root_id} = root,
         %{
           "question_message_id" => root_id
         } = answer
       ) do
    case ConversationQuestion.question_block(root["content"]) do
      %{"independent" => true} -> true
      %{} = question -> ConversationQuestion.dismiss_answer?(answer, question)
      _ -> false
    end
  end

  defp independent_question_target?(_, _), do: false

  defp extract_question_deciders_batch(normalized_msgs) when is_list(normalized_msgs) do
    normalized_msgs
    |> Enum.reduce(%{}, fn msg, acc ->
      case extract_question_decider(msg) do
        {target_id, kind, _msg_id, seq} = entry ->
          key = {target_id, kind}

          case Map.get(acc, key) do
            nil -> Map.put(acc, key, entry)
            {_t, _k, _m, prev_seq} when seq < prev_seq -> Map.put(acc, key, entry)
            _ -> acc
          end

        nil ->
          acc
      end
    end)
    |> Map.values()
  end

  defp extract_question_decider(%{"actor_type" => "user"} = msg) do
    if base_visible_normalized_message?(msg) and is_binary(msg["message_id"]) and
         is_integer(msg["seq"]) do
      case ConversationQuestion.answer_block(msg["content"]) do
        %{"question_message_id" => qid} when is_binary(qid) and qid != "" ->
          {qid, "explicit", msg["message_id"], msg["seq"]}

        _ ->
          reply_to = msg["reply_to_message_id"]

          if is_binary(reply_to) and reply_to != "" do
            {reply_to, "direct", msg["message_id"], msg["seq"]}
          end
      end
    end
  end

  defp extract_question_decider(_msg), do: nil

  defp record_question_decider!(scope, msg) do
    case extract_question_decider(msg) do
      {target_id, kind, msg_id, seq} ->
        upsert_question_decider!(scope, target_id, kind, msg_id, seq)

      nil ->
        :ok
    end

    :ok
  end

  defp upsert_question_decider!(scope, target_id, kind, msg_id, seq) do
    Repo.query!(
      """
      INSERT INTO salix_conversation_question_deciders
        (group_id, conversation_id, target_message_id, decider_kind, decider_message_id, decider_seq)
      VALUES ($1, $2, $3, $4, $5, $6)
      ON CONFLICT (group_id, conversation_id, target_message_id, decider_kind) DO UPDATE
      SET decider_message_id = EXCLUDED.decider_message_id,
          decider_seq = EXCLUDED.decider_seq
      WHERE EXCLUDED.decider_seq < salix_conversation_question_deciders.decider_seq
      """,
      [scope.group_id, scope.conversation_id, target_id, kind, msg_id, seq]
    )
  end

  defp decider_kinds_for_target_in_tx(scope, target_id) do
    %{rows: rows} =
      Repo.query!(
        """
        SELECT decider_kind
        FROM salix_conversation_question_deciders
        WHERE group_id = $1 AND conversation_id = $2 AND target_message_id = $3
        """,
        [scope.group_id, scope.conversation_id, target_id]
      )

    MapSet.new(rows, fn [kind] -> kind end)
  end

  defp clear_existing_thread_pending_card!(scope, root_id, message)
       when is_binary(root_id) and is_map(message) do
    seq = message["seq"]

    if is_integer(seq) do
      case Repo.query!(
             """
             SELECT has_pending_card, last_reply_seq, pending_question_state
             FROM salix_conversation_threads
             WHERE group_id = $1 AND conversation_id = $2 AND root_message_id = $3
             FOR UPDATE
             """,
             [scope.group_id, scope.conversation_id, root_id]
           ) do
        %{rows: [[true, last_reply_seq, existing_pqs]]}
        when last_reply_seq < seq and is_map(existing_pqs) ->
          next_pqs = advance_pending_question_state(existing_pqs, message)
          next_pending = pending_card_open?(next_pqs)

          Repo.query!(
            """
            UPDATE salix_conversation_threads
            SET has_pending_card = $4,
                pending_question_state = $5::jsonb
            WHERE group_id = $1 AND conversation_id = $2 AND root_message_id = $3
              AND last_reply_seq < $6
            """,
            [scope.group_id, scope.conversation_id, root_id, next_pending, next_pqs, seq]
          )

        _ ->
          :ok
      end
    end
  end

  defp has_content_attachment?(content) when is_list(content) do
    Enum.any?(content, fn
      %{"type" => type} when type in ["text", "question_answer"] -> false
      _ -> true
    end)
  end

  defp sf_card_sync_request?(message) do
    (is_binary(message["client_request_id"]) and
       String.starts_with?(message["client_request_id"], "sf-card-sync:")) or
      (is_binary(message["request_identity"]) and
         String.starts_with?(message["request_identity"], "client_request:sf-card-sync:"))
  end

  defp has_non_empty_list?(value) when is_list(value), do: value != []
  defp has_non_empty_list?(_), do: false

  defp visible_actor_or_event?(%{"actor_type" => actor_type})
       when actor_type in ["user", "agent", "provider_user"],
       do: true

  defp visible_actor_or_event?(%{
         "actor_type" => "system",
         "kind" => "app_event",
         "metadata" => %{"event_type" => "provider.message"},
         "platform_message" => %{}
       }),
       do: true

  defp visible_actor_or_event?(%{"actor_type" => "system", "kind" => kind})
       when kind in [nil, "message"],
       do: true

  defp visible_actor_or_event?(_), do: false

  defp upsert_reply!(scope, root_id, message) do
    reply_at = message_datetime(message)
    reply_preview = extract_preview(message)
    reply_actor = normalize_actor_type(message)
    reply_platform = extract_platform_source(message)
    reply_participant = extract_participant(message)
    reply_task_id = extract_latest_task_id(message)

    case Repo.query!(
           """
           SELECT participants, has_pending_card, pending_question_state
           FROM salix_conversation_threads
           WHERE group_id = $1 AND conversation_id = $2 AND root_message_id = $3
           FOR UPDATE
           """,
           [scope.group_id, scope.conversation_id, root_id]
         ) do
      %{rows: [[existing_participants, existing_pending, existing_pqs]]} ->
        merged_participants = merge_participants(existing_participants, reply_participant)

        {next_pending, next_pqs} =
          cond do
            is_map(existing_pqs) ->
              pqs = advance_pending_question_state(existing_pqs, message)
              {pending_card_open?(pqs), pqs}

            existing_pending != true ->
              pqs = advance_pending_question_state(empty_pending_question_state(), message)
              {pending_card_open?(pqs), pqs}

            true ->
              {true, nil}
          end

        Repo.query!(
          """
          UPDATE salix_conversation_threads
          SET reply_count = reply_count + 1,
              last_reply_seq = GREATEST(last_reply_seq, $4),
              last_reply_message_id = CASE WHEN $4 >= last_reply_seq THEN $5 ELSE last_reply_message_id END,
              last_reply_at = CASE WHEN $4 >= last_reply_seq THEN $6 ELSE last_reply_at END,
              last_reply_preview = CASE WHEN $4 >= last_reply_seq THEN $7 ELSE last_reply_preview END,
              last_reply_actor_type = CASE WHEN $4 >= last_reply_seq THEN $8 ELSE last_reply_actor_type END,
              last_reply_platform_source = CASE WHEN $4 >= last_reply_seq THEN $9 ELSE last_reply_platform_source END,
              participants = $10::jsonb,
              has_pending_card = $11,
              latest_task_conversation_id = CASE
                WHEN $12::text IS NOT NULL AND ($4 >= last_reply_seq OR latest_task_conversation_id IS NULL)
                  THEN $12
                ELSE latest_task_conversation_id
              END,
              pending_question_state = $13::jsonb
          WHERE group_id = $1 AND conversation_id = $2 AND root_message_id = $3
          """,
          [
            scope.group_id,
            scope.conversation_id,
            root_id,
            message["seq"],
            message["message_id"],
            reply_at,
            reply_preview,
            reply_actor,
            reply_platform,
            merged_participants,
            next_pending,
            reply_task_id,
            next_pqs
          ]
        )

      %{rows: []} ->
        seed_root_with_reply!(
          scope,
          root_id,
          message,
          reply_at,
          reply_preview,
          reply_actor,
          reply_platform,
          reply_participant,
          reply_task_id
        )
    end
  end

  # Reads ONLY hot PG columns inside the row-locked write transaction (zero S3 I/O).
  # Even when the root payload has been archived to S3 (`payload IS NULL`), we still
  # preserve the true `root_seq` from PG rather than substituting `reply["seq"]`.
  defp seed_root_with_reply!(
         scope,
         root_id,
         reply,
         reply_at,
         reply_preview,
         reply_actor,
         reply_platform,
         reply_participant,
         reply_task_id
       ) do
    {root_seq_from_pg, root} = read_hot_root_in_tx(scope, root_id)

    if is_integer(root_seq_from_pg) do
      Repo.query!(
        """
        UPDATE salix_conversation_messages
        SET thread_root_message_id = $3
        WHERE group_id = $1 AND conversation_id = $2 AND message_id = $3
          AND thread_root_message_id IS NULL
        """,
        [scope.group_id, scope.conversation_id, root_id]
      )
    end

    root_norm = if is_map(root), do: normalize_for_projection(root), else: nil

    visible_root =
      if root_norm && visible_normalized_message?(root_norm), do: root_norm, else: nil

    root_seq = root_seq_from_pg || reply["seq"]

    root_actor =
      cond do
        visible_root -> normalize_actor_type(visible_root) || "unknown"
        is_map(root) -> "unknown"
        true -> nil
      end

    root_platform = if visible_root, do: extract_platform_source(visible_root), else: nil
    root_preview = if visible_root, do: extract_preview(visible_root), else: nil
    root_created_at = if visible_root, do: message_datetime(visible_root), else: reply_at
    root_participant = if visible_root, do: extract_participant(visible_root), else: nil

    participants =
      [root_participant]
      |> Enum.reject(&is_nil/1)
      |> merge_participants(reply_participant)

    initial_pqs =
      if visible_root do
        root_state =
          if agent_question?(visible_root) do
            decider_kinds = decider_kinds_for_target_in_tx(scope, root_id)
            seed_root_question_state(visible_root, decider_kinds)
          else
            advance_pending_question_state(
              empty_pending_question_state(),
              visible_root,
              visible_root
            )
          end

        advance_pending_question_state(root_state, reply, visible_root)
      else
        advance_pending_question_state(empty_pending_question_state(), reply)
      end

    initial_pending = pending_card_open?(initial_pqs)

    initial_task_id =
      reply_task_id || if(visible_root, do: extract_latest_task_id(visible_root), else: nil)

    Repo.query!(
      """
      INSERT INTO salix_conversation_threads
        (group_id, conversation_id, root_message_id, root_seq, root_actor_type,
         root_platform_source, root_preview, root_created_at, reply_count,
         last_reply_seq, last_reply_message_id, last_reply_at, last_reply_preview,
         last_reply_actor_type, last_reply_platform_source, participants, has_pending_card,
         latest_task_conversation_id, pending_question_state)
      VALUES ($1, $2, $3, $4, $5, $6, $7, $8, 1, $9, $10, $11, $12, $13, $14, $15::jsonb, $16, $17, $18::jsonb)
      ON CONFLICT (group_id, conversation_id, root_message_id) DO UPDATE
      SET reply_count = salix_conversation_threads.reply_count + 1,
          last_reply_seq = GREATEST(salix_conversation_threads.last_reply_seq, EXCLUDED.last_reply_seq),
          last_reply_message_id = CASE WHEN EXCLUDED.last_reply_seq >= salix_conversation_threads.last_reply_seq THEN EXCLUDED.last_reply_message_id ELSE salix_conversation_threads.last_reply_message_id END,
          last_reply_at = CASE WHEN EXCLUDED.last_reply_seq >= salix_conversation_threads.last_reply_seq THEN EXCLUDED.last_reply_at ELSE salix_conversation_threads.last_reply_at END,
          last_reply_preview = CASE WHEN EXCLUDED.last_reply_seq >= salix_conversation_threads.last_reply_seq THEN EXCLUDED.last_reply_preview ELSE salix_conversation_threads.last_reply_preview END,
          last_reply_actor_type = CASE WHEN EXCLUDED.last_reply_seq >= salix_conversation_threads.last_reply_seq THEN EXCLUDED.last_reply_actor_type ELSE salix_conversation_threads.last_reply_actor_type END,
          last_reply_platform_source = CASE WHEN EXCLUDED.last_reply_seq >= salix_conversation_threads.last_reply_seq THEN EXCLUDED.last_reply_platform_source ELSE salix_conversation_threads.last_reply_platform_source END,
          participants = EXCLUDED.participants,
          has_pending_card = EXCLUDED.has_pending_card,
          latest_task_conversation_id = CASE
            WHEN EXCLUDED.latest_task_conversation_id IS NOT NULL
              AND (EXCLUDED.last_reply_seq >= salix_conversation_threads.last_reply_seq
                   OR salix_conversation_threads.latest_task_conversation_id IS NULL)
              THEN EXCLUDED.latest_task_conversation_id
            ELSE salix_conversation_threads.latest_task_conversation_id
          END,
          pending_question_state = EXCLUDED.pending_question_state
      """,
      [
        scope.group_id,
        scope.conversation_id,
        root_id,
        root_seq,
        root_actor,
        root_platform,
        root_preview,
        root_created_at,
        reply["seq"],
        reply["message_id"],
        reply_at,
        reply_preview,
        reply_actor,
        reply_platform,
        participants,
        initial_pending,
        initial_task_id,
        initial_pqs
      ]
    )
  end

  defp read_hot_root_in_tx(scope, root_id) do
    case Repo.query!(
           """
           SELECT seq, payload
           FROM salix_conversation_messages
           WHERE group_id = $1 AND conversation_id = $2
             AND message_id = $3 AND seq IS NOT NULL AND NOT tombstone
           LIMIT 1
           """,
           [scope.group_id, scope.conversation_id, root_id]
         ) do
      %{rows: [[seq, payload]]} when is_binary(payload) ->
        decoded = :erlang.binary_to_term(payload, [:safe])
        {seq, if(is_map(decoded), do: Map.put_new(decoded, "seq", seq), else: decoded)}

      %{rows: [[seq, nil]]} ->
        {seq, nil}

      _ ->
        {nil, nil}
    end
  end

  defp load_unindexed_snapshots(scope, after_seq, limit) do
    ConversationPGStore.message_snapshots(
      scope,
      "m.seq > $3 AND m.thread_root_message_id IS NULL AND NOT m.tombstone ORDER BY m.seq ASC LIMIT $4",
      [after_seq, limit]
    )
  end

  defp resolve_batch_roots(scope, messages) do
    {resolved, _by_id} =
      Enum.map_reduce(messages, %{}, fn msg, by_id ->
        root_id =
          cond do
            is_binary(msg["thread_root_message_id"]) and msg["thread_root_message_id"] != "" ->
              msg["thread_root_message_id"]

            is_binary(msg["reply_to_message_id"]) and msg["reply_to_message_id"] != "" ->
              resolve_parent_root(scope, msg["reply_to_message_id"], by_id) || msg["message_id"]

            true ->
              msg["message_id"]
          end

        updated_msg = Map.put(msg, "thread_root_message_id", root_id)
        {{updated_msg, root_id}, Map.put(by_id, msg["message_id"], root_id)}
      end)

    resolved
  end

  defp resolve_parent_root(scope, parent_id, by_id) do
    case Map.fetch(by_id, parent_id) do
      {:ok, root_id} ->
        root_id

      :error ->
        case Repo.query(
               """
               SELECT thread_root_message_id
               FROM salix_conversation_messages
               WHERE group_id = $1 AND conversation_id = $2 AND message_id = $3
               LIMIT 1
               """,
               [scope.group_id, scope.conversation_id, parent_id]
             ) do
          {:ok, %{rows: [[root]]}} when is_binary(root) and root != "" ->
            root

          _ ->
            case ConversationPGStore.message_by_id(scope, parent_id) do
              {:ok, parent} -> parent["thread_root_message_id"] || parent["message_id"]
              _ -> nil
            end
        end
    end
  end

  defp build_summary_from_messages(root_id, messages) do
    normalized =
      messages
      |> Enum.map(&normalize_for_projection/1)
      |> Enum.sort_by(& &1["seq"])

    raw_root = Enum.find(normalized, &(&1["message_id"] == root_id))

    visible = Enum.filter(normalized, &visible_normalized_message?(&1, raw_root))
    root = Enum.find(visible, &(&1["message_id"] == root_id))
    replies = Enum.reject(visible, &(&1["message_id"] == root_id))

    if replies == [] do
      nil
    else
      last_reply = List.last(replies)

      participants =
        visible
        |> Enum.reduce([], fn msg, acc -> merge_participants(acc, extract_participant(msg)) end)

      pending_question_state =
        Enum.reduce(
          normalized,
          empty_pending_question_state(),
          &advance_pending_question_state(&2, &1, raw_root)
        )

      has_pending_card = pending_card_open?(pending_question_state)

      latest_task_conversation_id =
        Enum.reduce(visible, nil, fn msg, acc -> extract_latest_task_id(msg) || acc end)

      %{
        root_message_id: root_id,
        root_seq: (root && root["seq"]) || hd(replies)["seq"],
        root_actor_type: if(root, do: normalize_actor_type(root)) || "unknown",
        root_platform_source: if(root, do: extract_platform_source(root)),
        root_preview: if(root, do: extract_preview(root)),
        root_created_at:
          if(root, do: message_datetime(root), else: message_datetime(hd(replies))),
        reply_count: length(replies),
        last_reply_seq: last_reply["seq"],
        last_reply_message_id: last_reply["message_id"],
        last_reply_at: message_datetime(last_reply),
        last_reply_preview: extract_preview(last_reply),
        last_reply_actor_type: normalize_actor_type(last_reply),
        last_reply_platform_source: extract_platform_source(last_reply),
        participants: participants,
        has_pending_card: has_pending_card,
        latest_task_conversation_id: latest_task_conversation_id,
        pending_question_state: pending_question_state
      }
    end
  end

  defp upsert_rebuilt_summary!(scope, s) do
    Repo.query!(
      """
      INSERT INTO salix_conversation_threads
        (group_id, conversation_id, root_message_id, root_seq, root_actor_type,
         root_platform_source, root_preview, root_created_at, reply_count,
         last_reply_seq, last_reply_message_id, last_reply_at, last_reply_preview,
         last_reply_actor_type, last_reply_platform_source, participants, has_pending_card,
         latest_task_conversation_id, pending_question_state)
      VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, $13, $14, $15, $16::jsonb, $17, $18, $19::jsonb)
      ON CONFLICT (group_id, conversation_id, root_message_id) DO UPDATE
      SET root_seq = EXCLUDED.root_seq,
          root_actor_type = EXCLUDED.root_actor_type,
          root_platform_source = EXCLUDED.root_platform_source,
          root_preview = EXCLUDED.root_preview,
          root_created_at = EXCLUDED.root_created_at,
          reply_count = EXCLUDED.reply_count,
          last_reply_seq = EXCLUDED.last_reply_seq,
          last_reply_message_id = EXCLUDED.last_reply_message_id,
          last_reply_at = EXCLUDED.last_reply_at,
          last_reply_preview = EXCLUDED.last_reply_preview,
          last_reply_actor_type = EXCLUDED.last_reply_actor_type,
          last_reply_platform_source = EXCLUDED.last_reply_platform_source,
          participants = EXCLUDED.participants,
          has_pending_card = EXCLUDED.has_pending_card,
          latest_task_conversation_id = EXCLUDED.latest_task_conversation_id,
          pending_question_state = EXCLUDED.pending_question_state
      """,
      [
        scope.group_id,
        scope.conversation_id,
        s.root_message_id,
        s.root_seq,
        s.root_actor_type,
        s.root_platform_source,
        s.root_preview,
        s.root_created_at,
        s.reply_count,
        s.last_reply_seq,
        s.last_reply_message_id,
        s.last_reply_at,
        s.last_reply_preview,
        s.last_reply_actor_type,
        s.last_reply_platform_source,
        s.participants,
        s.has_pending_card,
        s.latest_task_conversation_id,
        s.pending_question_state
      ]
    )
  end

  defp decode_summary([
         root_message_id,
         root_seq,
         root_actor_type,
         root_platform_source,
         root_preview,
         root_created_at,
         reply_count,
         last_reply_seq,
         last_reply_message_id,
         last_reply_at,
         last_reply_preview,
         last_reply_actor_type,
         last_reply_platform_source,
         participants,
         has_pending_card,
         latest_task_conversation_id
       ]) do
    %{
      "root_message_id" => root_message_id,
      "root_seq" => root_seq,
      "root_actor_type" => if(root_actor_type == "unknown", do: nil, else: root_actor_type),
      "root_platform_source" => root_platform_source,
      "root_preview" => root_preview,
      "root_created_at" => datetime_to_ms(root_created_at),
      "reply_count" => reply_count,
      "last_reply_seq" => last_reply_seq,
      "last_reply_message_id" => last_reply_message_id,
      "last_reply_at" => datetime_to_ms(last_reply_at),
      "_last_reply_at_us" => DateTime.to_unix(last_reply_at, :microsecond),
      "last_reply_preview" => last_reply_preview,
      "last_reply_actor_type" => last_reply_actor_type,
      "last_reply_platform_source" => last_reply_platform_source,
      "participants" => if(is_list(participants), do: participants, else: []),
      "has_pending_card" => has_pending_card == true,
      "_latest_task_conversation_id" => latest_task_conversation_id
    }
  end

  defp add_cursor_clause({join_sql, clauses, params}, nil), do: {join_sql, clauses, params}

  defp add_cursor_clause({join_sql, clauses, params}, {%DateTime{} = dt, root_id}) do
    i = length(params) + 1

    {join_sql, clauses ++ ["(t.last_reply_at, t.root_message_id) < ($#{i}, $#{i + 1})"],
     params ++ [dt, root_id]}
  end

  defp add_platform_clause({join_sql, clauses, params}, nil), do: {join_sql, clauses, params}

  defp add_platform_clause({join_sql, clauses, params}, platform) when is_binary(platform) do
    case platform |> String.trim() |> String.downcase() do
      "" ->
        {join_sql, clauses, params}

      "comma" ->
        {join_sql,
         clauses ++ ["(t.root_platform_source IS NULL OR t.root_platform_source = 'comma')"],
         params}

      normalized ->
        i = length(params) + 1
        {join_sql, clauses ++ ["t.root_platform_source = $#{i}"], params ++ [normalized]}
    end
  end

  defp add_exclude_clause({join_sql, clauses, params}, []), do: {join_sql, clauses, params}

  defp add_exclude_clause({join_sql, clauses, params}, exclude_ids) when is_list(exclude_ids) do
    i = length(params) + 1

    {join_sql, clauses ++ ["NOT (t.root_message_id = ANY($#{i}::text[]))"],
     params ++ [exclude_ids]}
  end

  defp add_unread_filter_clause({join_sql, clauses, params}, nil),
    do: {join_sql, clauses, params}

  defp add_unread_filter_clause(
         {join_sql, clauses, params},
         %{
           baseline_seq: baseline_seq,
           marked_unread_ids: marked_unread_ids,
           read_override_ids: read_ids,
           read_override_seqs: read_seqs
         }
       ) do
    {join_sql, clauses, params} =
      if marked_unread_ids == [] do
        i = length(params) + 1
        {join_sql, clauses ++ ["t.last_reply_seq > $#{i}"], params ++ [baseline_seq]}
      else
        i = length(params) + 1

        {join_sql,
         clauses ++ ["(t.last_reply_seq > $#{i} OR t.root_message_id = ANY($#{i + 1}::text[]))"],
         params ++ [baseline_seq, marked_unread_ids]}
      end

    if read_ids == [] do
      {join_sql, clauses, params}
    else
      i = length(params) + 1

      next_join =
        join_sql <>
          " LEFT JOIN unnest($#{i}::text[], $#{i + 1}::bigint[]) AS r(rid, rseq) ON r.rid = t.root_message_id"

      params = params ++ [read_ids, read_seqs]

      if marked_unread_ids == [] do
        {next_join, clauses ++ ["t.last_reply_seq > COALESCE(r.rseq, 0)"], params}
      else
        m_idx = length(params) + 1

        {next_join,
         clauses ++
           [
             "(t.root_message_id = ANY($#{m_idx}::text[]) OR t.last_reply_seq > COALESCE(r.rseq, 0))"
           ], params ++ [marked_unread_ids]}
      end
    end
  end

  defp normalize_actor_type(%{"platform_message" => %{"role" => "assistant"}}), do: "agent"
  defp normalize_actor_type(%{"platform_message" => %{"role" => "user"}}), do: "user"
  defp normalize_actor_type(%{"actor_type" => "provider_user"}), do: "user"

  defp normalize_actor_type(%{"actor_type" => actor_type})
       when actor_type in ["user", "agent", "system"],
       do: actor_type

  defp normalize_actor_type(_), do: nil

  defp extract_platform_source(message) do
    raw =
      get_in(message, ["platform_message", "provider"]) ||
        get_in(message, ["platform_message", "platform"]) ||
        get_in(message, ["metadata", "platform"]) ||
        get_in(message, ["metadata", "provider"]) ||
        get_in(message, ["metadata", "origin", "provider"]) ||
        get_in(message, ["agent_input", "trusted_origin", "provider"])

    case raw do
      value when is_binary(value) ->
        case value |> JSON.strip_nul() |> String.trim() |> String.downcase() do
          "" -> nil
          "internal" -> nil
          "comma" -> nil
          other -> other
        end

      _ ->
        nil
    end
  end

  defp extract_preview(message) do
    if get_in(message, ["metadata", "proactive_pool"]) == "code" do
      message
      |> SalixIM.ConversationMessage.verification_code_safe_preview()
      |> normalize_preview()
    else
      primary = message["content"] |> content_text() |> normalize_preview()

      if is_binary(primary) do
        primary
      else
        message
        |> get_in(["platform_message", "content"])
        |> content_text()
        |> normalize_preview()
      end
    end
  end

  defp content_text(text) when is_binary(text), do: text

  defp content_text(blocks) when is_list(blocks) do
    blocks
    |> Enum.flat_map(fn
      %{"type" => "text", "verification_code" => vc} = block when is_map(vc) ->
        [SalixIM.ConversationMessage.verification_code_safe_preview(block)]

      %{"type" => "text", "text" => text} when is_binary(text) ->
        case String.trim(text) do
          "" -> []
          trimmed -> [trimmed]
        end

      %{"type" => "question", "prompt" => prompt} when is_binary(prompt) ->
        case String.trim(prompt) do
          "" -> []
          trimmed -> [trimmed]
        end

      _ ->
        []
    end)
    |> Enum.join(" ")
  end

  defp content_text(_), do: ""

  defp normalize_preview(text) when is_binary(text) do
    case text |> JSON.strip_nul() |> String.replace(~r/\s+/u, " ") |> String.trim() do
      "" ->
        nil

      clean ->
        if String.length(clean) <= @max_preview_chars do
          clean
        else
          String.slice(clean, 0, @max_preview_chars - 1)
          |> String.trim_trailing()
          |> Kernel.<>("…")
        end
    end
  end

  defp extract_participant(message) do
    actor_type = normalize_actor_type(message)

    if is_binary(actor_type) do
      platform_source = extract_platform_source(message)

      name =
        (message["agent_name"] ||
           message["user_name"] ||
           get_in(message, ["platform_message", "sender_name"]) ||
           get_in(message, ["metadata", "sender_name"]) ||
           get_in(message, ["agent_input", "trusted_origin", "sender_name"]))
        |> JSON.strip_nul()

      %{
        "actor_type" => actor_type,
        "user_id" => JSON.strip_nul(message["user_id"]),
        "agent_id" => JSON.strip_nul(message["agent_id"]),
        "name" => name,
        "platform_source" => platform_source
      }
    end
  end

  defp merge_participants(existing, nil) when is_list(existing),
    do: Enum.take(existing, @max_participants)

  defp merge_participants(existing, participant) when is_list(existing) do
    key = participant_key(participant)

    [participant | Enum.reject(existing, &(participant_key(&1) == key))]
    |> Enum.take(@max_participants)
  end

  defp merge_participants(_, participant) when is_map(participant), do: [participant]
  defp merge_participants(_, _), do: []

  defp participant_key(p) when is_map(p) do
    {p["actor_type"], p["user_id"], p["agent_id"], p["platform_source"], p["name"]}
  end

  defp participant_key(_), do: nil

  # Exact finite-state machine for thread `has_pending_card`, isomorphic 1:1
  # to Core `questionStates.ts:inTranscript` without any `root_id` special case.
  defp empty_pending_question_state do
    %{
      "open_independent" => [],
      "open_regular" => nil,
      "regular_claimable" => false,
      "saw_regular_question" => false,
      "saw_non_station_agent" => false,
      "claimed_prefix" => false
    }
  end

  defp pending_card_open?(%{
         "open_regular" => open_regular,
         "open_independent" => open_indep
       }) do
    (is_binary(open_regular) and open_regular != "") or
      (is_list(open_indep) and open_indep != [])
  end

  defp pending_card_open?(_), do: false

  defp advance_pending_question_state(state, msg, raw_root \\ nil) do
    if not base_visible_normalized_message?(msg) do
      state
    else
      visible? = visible_normalized_message?(msg, raw_root)

      a_block =
        if msg["actor_type"] == "user",
          do: ConversationQuestion.answer_block(msg["content"]),
          else: nil

      q_block =
        if visible? and msg["actor_type"] == "agent",
          do: ConversationQuestion.question_block(msg["content"]),
          else: nil

      cond do
        is_map(q_block) and is_binary(msg["message_id"]) ->
          qid = msg["message_id"]

          if q_block["independent"] == true do
            indep = state["open_independent"] || []
            next_indep = if qid in indep, do: indep, else: indep ++ [qid]
            Map.put(state, "open_independent", next_indep)
          else
            state
            |> Map.put("open_regular", qid)
            |> Map.put("regular_claimable", true)
            |> Map.put("saw_regular_question", true)
          end

        match?(%{"question_message_id" => qid} when is_binary(qid), a_block) ->
          qid = a_block["question_message_id"]
          next_indep = List.delete(state["open_independent"] || [], qid)
          state = Map.put(state, "open_independent", next_indep)

          if state["open_regular"] == qid do
            state
            |> Map.put("open_regular", nil)
            |> Map.put("regular_claimable", false)
          else
            state
          end

        visible? and normalize_actor_type(msg) == "user" ->
          reply_to = msg["reply_to_message_id"]

          if is_binary(reply_to) and reply_to != "" do
            if state["open_regular"] == reply_to do
              state
              |> Map.put("open_regular", nil)
              |> Map.put("regular_claimable", false)
            else
              state
            end
          else
            state =
              if state["regular_claimable"] == true do
                state
                |> Map.put("open_regular", nil)
                |> Map.put("regular_claimable", false)
              else
                state
              end

            if state["saw_regular_question"] != true and state["saw_non_station_agent"] != true do
              Map.put(state, "claimed_prefix", true)
            else
              state
            end
          end

        visible? and normalize_actor_type(msg) == "agent" and not background_station_message?(msg) ->
          state
          |> Map.put("regular_claimable", false)
          |> Map.put("saw_non_station_agent", true)

        true ->
          state
      end
    end
  end

  defp seed_root_question_state(root_norm, decider_kinds) do
    q_block = ConversationQuestion.question_block(root_norm["content"])
    root_id = root_norm["message_id"]
    base = empty_pending_question_state()

    if q_block["independent"] == true do
      if MapSet.member?(decider_kinds, "explicit") do
        base
      else
        Map.put(base, "open_independent", [root_id])
      end
    else
      if MapSet.member?(decider_kinds, "explicit") or MapSet.member?(decider_kinds, "direct") do
        Map.put(base, "saw_regular_question", true)
      else
        base
        |> Map.put("open_regular", root_id)
        |> Map.put("regular_claimable", true)
        |> Map.put("saw_regular_question", true)
      end
    end
  end

  defp merge_cold_root_into_pending_state(existing_pqs, root_norm, decider_kinds)
       when is_map(existing_pqs) do
    q_block =
      if agent_question?(root_norm),
        do: ConversationQuestion.question_block(root_norm["content"]),
        else: nil

    root_id = root_norm["message_id"]

    cond do
      not is_map(q_block) or not is_binary(root_id) ->
        existing_pqs

      q_block["independent"] == true ->
        if MapSet.member?(decider_kinds, "explicit") do
          existing_pqs
        else
          indep = existing_pqs["open_independent"] || []
          next_indep = if root_id in indep, do: indep, else: [root_id | indep]
          Map.put(existing_pqs, "open_independent", next_indep)
        end

      true ->
        if not MapSet.member?(decider_kinds, "explicit") and
             not MapSet.member?(decider_kinds, "direct") and
             existing_pqs["saw_regular_question"] != true and
             existing_pqs["claimed_prefix"] != true do
          existing_pqs
          |> Map.put("open_regular", root_id)
          |> Map.put("regular_claimable", existing_pqs["saw_non_station_agent"] != true)
          |> Map.put("saw_regular_question", true)
        else
          existing_pqs
        end
    end
  end

  defp agent_question?(%{"actor_type" => "agent"} = message),
    do: ConversationQuestion.question_block(message["content"]) != nil

  defp agent_question?(_), do: false

  defp background_station_message?(message) do
    (is_binary(message["client_request_id"]) and
       String.starts_with?(message["client_request_id"], "station-task:")) or
      (is_binary(message["request_identity"]) and
         String.starts_with?(message["request_identity"], "client_request:station-task:"))
  end

  defp message_datetime(message) do
    raw = message["created_at"] || SystemsClock.system_time(:millisecond)

    ms =
      cond do
        is_integer(raw) and raw > 0 and raw < 10_000_000_000 -> raw * 1_000
        is_integer(raw) and raw > 0 -> raw
        true -> SystemsClock.system_time(:millisecond)
      end

    DateTime.from_unix!(ms, :millisecond)
  end

  defp datetime_to_ms(%DateTime{} = dt), do: DateTime.to_unix(dt, :millisecond)
  defp datetime_to_ms(_), do: nil

  defp hydrate_cold_root(scope, root_id) do
    case ConversationPGStore.message_by_id(scope, root_id) do
      {:ok, root} when is_map(root) ->
        if visible_thread_message?(root) do
          root_norm = normalize_for_projection(root)
          root_actor = normalize_actor_type(root_norm) || "unknown"
          root_platform = extract_platform_source(root_norm)
          root_preview = extract_preview(root_norm)
          root_created_at = message_datetime(root_norm)
          root_participant = extract_participant(root_norm)

          case Repo.transaction(fn ->
                 case Repo.query!(
                        """
                        SELECT participants, has_pending_card, pending_question_state
                        FROM salix_conversation_threads
                        WHERE group_id = $1 AND conversation_id = $2
                          AND root_message_id = $3 AND root_actor_type IS NULL
                        FOR UPDATE
                        """,
                        [scope.group_id, scope.conversation_id, root_id]
                      ) do
                   %{rows: [[existing_participants, existing_pending, existing_pqs]]} ->
                     merged_participants =
                       merge_root_participant(existing_participants, root_participant)

                     {next_pending, next_pqs} =
                       if is_map(existing_pqs) do
                         decider_kinds =
                           if agent_question?(root_norm),
                             do: decider_kinds_for_target_in_tx(scope, root_id),
                             else: MapSet.new()

                         pqs =
                           merge_cold_root_into_pending_state(
                             existing_pqs,
                             root_norm,
                             decider_kinds
                           )

                         {pending_card_open?(pqs), pqs}
                       else
                         {existing_pending == true, existing_pqs}
                       end

                     Repo.query!(
                       """
                       UPDATE salix_conversation_threads
                       SET root_actor_type = $4,
                           root_platform_source = $5,
                           root_preview = $6,
                           root_created_at = $7,
                           participants = $8::jsonb,
                           has_pending_card = $9,
                           pending_question_state = $10::jsonb
                       WHERE group_id = $1 AND conversation_id = $2
                         AND root_message_id = $3 AND root_actor_type IS NULL
                       """,
                       [
                         scope.group_id,
                         scope.conversation_id,
                         root_id,
                         root_actor,
                         root_platform,
                         root_preview,
                         root_created_at,
                         merged_participants,
                         next_pending,
                         next_pqs
                       ]
                     )

                     :hydrated

                   _ ->
                     :skipped
                 end
               end) do
            {:ok, status} -> status
            {:error, _} -> :skipped
          end
        else
          mark_cold_root_unknown(scope, root_id)
        end

      {:error, :not_found} ->
        mark_cold_root_unknown(scope, root_id)

      {:error, _} ->
        :skipped
    end
  end

  defp mark_cold_root_unknown(scope, root_id) do
    case query(
           """
           UPDATE salix_conversation_threads
           SET root_actor_type = 'unknown'
           WHERE group_id = $1 AND conversation_id = $2
             AND root_message_id = $3 AND root_actor_type IS NULL
           """,
           [scope.group_id, scope.conversation_id, root_id]
         ) do
      {:ok, %{num_rows: n}} when n > 0 -> :unknown
      _ -> :skipped
    end
  end

  defp merge_root_participant(existing, nil) when is_list(existing),
    do: Enum.take(existing, @max_participants)

  defp merge_root_participant(existing, root_participant)
       when is_list(existing) and is_map(root_participant) do
    key = participant_key(root_participant)

    if Enum.any?(existing, &(participant_key(&1) == key)) do
      Enum.take(existing, @max_participants)
    else
      (existing ++ [root_participant]) |> Enum.take(@max_participants)
    end
  end

  defp merge_root_participant(_, root_participant) when is_map(root_participant),
    do: [root_participant]

  defp merge_root_participant(_, _), do: []

  defp query(sql, params) do
    Repo.query(sql, params)
  rescue
    _error in DBConnection.ConnectionError -> {:error, :unavailable}
  catch
    :exit, _ -> {:error, :unavailable}
  end
end
