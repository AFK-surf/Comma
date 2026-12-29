defmodule SalixAgent.InternalSessionStore.PG do
  @moduledoc false

  require Logger

  alias SalixAgent.{InternalSession, SessionStorageRevision, SessionWorkRecovery}
  alias SalixAgent.InternalSessionStore.{PGCodec, Revision}
  alias SalixStore.{Keys, Repo}
  alias SalixStore.SessionHistoryRepo, as: HistoryRepo

  @page_size 128
  @archive_page_size 2_048
  # Two pre-transaction checkout retries (max 3 attempts total) with equal jitter
  # in [base, 2 * base]: 100..200 ms then 300..600 ms. Avoids lockstep 50 ms retry
  # storms while still absorbing brief connection-pool blips.
  @checkout_retry_base_delays_ms [100, 300]
  @freeze_steps {__MODULE__, :freeze_steps}
  @write_steps {__MODULE__, :write_steps}
  @archive_batch_records 256
  @archive_idle_seconds 30
  # What a read of a session's newest messages may touch (`recent_messages/4`).
  @recent_hot_records 200
  @recent_archive_spans 8
  @archive_columns "s.birth_kind,s.deleted_at,s.control_payload IS NOT NULL AS materialized,s.revision,s.storage_revision,s.last_seq,s.archived_through,s.archive_target_seq,s.last_activity_at"
  @session_columns ~w(agent_id session_id birth_kind name hidden created_at last_activity_at revision storage_revision runtime_epoch control_payload context_revision last_seq compacted_seq queue_ack_id next_queue_id next_message_id archived_through next_run_at work_reasons dispatch_after archive_target_seq deleted_at)

  defmodule Pending do
    @moduledoc false
    @enforce_keys [
      :agent_id,
      :session_id,
      :expected_revision,
      :runtime_epoch,
      :storage_revision,
      :delta,
      :candidate
    ]
    @derive {Inspect,
             only: [:agent_id, :session_id, :expected_revision, :runtime_epoch, :storage_revision]}
    defstruct [
      :agent_id,
      :session_id,
      :expected_revision,
      :runtime_epoch,
      :storage_revision,
      :delta,
      :candidate,
      :command,
      :base_storage_revision,
      :base_archived_through,
      :archive_refs
    ]
  end

  defmodule CreatedSeed do
    @moduledoc false
    @enforce_keys [:owned, :pending]
    @derive {Inspect, only: []}
    defstruct [:owned, :pending]
  end

  defmodule InputEffect do
    @moduledoc false
    @enforce_keys [:agent_id, :session_id, :expected_revision, :runtime_epoch, :command, :request]
    @derive {Inspect, only: [:agent_id, :session_id, :expected_revision, :runtime_epoch]}
    defstruct [:agent_id, :session_id, :expected_revision, :runtime_epoch, :command, :request]
  end

  defmodule Archive do
    @moduledoc false
    @enforce_keys [
      :agent_id,
      :session_id,
      :expected_through,
      :candidate_through,
      :through,
      :entries
    ]
    defstruct [
      :agent_id,
      :session_id,
      :expected_through,
      :candidate_through,
      :through,
      :entries,
      :expected_storage_revision
    ]
  end

  defmodule Import do
    @moduledoc false
    @enforce_keys [
      :agent_id,
      :session_id,
      :runtime_epoch,
      :storage_revision,
      :delta,
      :archive_refs
    ]
    @derive {Inspect, only: [:agent_id, :session_id]}
    defstruct [:agent_id, :session_id, :runtime_epoch, :storage_revision, :delta, :archive_refs]
  end

  # The offline importer owns its marker and complete Agent root transaction.
  # Preparing this value neither claims runtime authority nor stamps a new
  # storage identity. All legacy reads precede SQL; archive bytes stay intact.
  def prepare_import(agent_id, state, exact_archive_refs) do
    with {:ok, state} <-
           state
           |> InternalSession.stamp(agent_id: agent_id)
           |> InternalSession.prepare_write() do
      cursor = InternalSession.start_revision(state, nil)
      {:ok, delta} = InternalSession.revision_delta(cursor)
      reasons = InternalSession.work_reasons(state)

      delta =
        delta
        |> Map.put("work_reasons", reasons)
        |> Map.put("next_run_at_ms", next_run(state, reasons))
        |> Map.put("archives_add", archive_entries(exact_archive_refs))

      compacted = InternalSession.get(state, :compacted_seq) || 0
      delta = if compacted > 0, do: Map.put(delta, "archive_target_seq", compacted), else: delta

      {:ok,
       %Import{
         agent_id: agent_id,
         session_id: InternalSession.session_id(state),
         runtime_epoch: InternalSession.get(state, :runtime_epoch),
         storage_revision: InternalSession.get(state, :storage_revision),
         delta: delta,
         archive_refs: exact_archive_refs
       }}
    end
  end

  @doc false
  def import_birth_page(cursor) do
    {condition, params} =
      case cursor do
        nil -> {"", []}
        {agent, session} -> {"WHERE (agent_id,session_id)>($1,$2)", [agent, session]}
      end

    case Repo.query(
           "SELECT agent_id,session_id,birth_kind FROM salix_sessions #{condition} ORDER BY agent_id,session_id LIMIT 1000",
           params
         ) do
      {:ok, %{rows: rows}} -> {:ok, rows}
      _ -> {:error, :import_state_unavailable}
    end
  end

  def import_session!(%Import{} = frozen) do
    encoded = encode_delta(frozen)
    import_birth!(frozen.agent_id, frozen.session_id, :internal)
    previous = session_row(frozen.agent_id, frozen.session_id, "")
    write_delta(frozen, previous, 1, encoded, max_rows: 512)
    :ok
  end

  def import_birth!(agent_id, session_id, kind) when kind in [:internal, :retired] do
    Repo.query!(
      "INSERT INTO salix_sessions (agent_id,session_id,birth_kind,revision) VALUES($1,$2,$3,0)",
      [agent_id, session_id, Atom.to_string(kind)]
    )

    :ok
  end

  def archive_work_page(cursor \\ nil) do
    result =
      rows(
        """
        WITH page AS MATERIALIZED (
          SELECT s.agent_id,s.session_id,s.archive_target_seq,s.archived_through,s.last_activity_at
          FROM salix_sessions s
          JOIN salix_agents a ON a.agent_id=s.agent_id AND a.config_revision>0
          WHERE s.birth_kind='internal' AND s.control_payload IS NOT NULL
            AND s.deleted_at IS NULL AND s.archive_target_seq IS NOT NULL
            AND s.archive_target_seq>COALESCE(s.archived_through,0)
            AND (s.agent_id,s.session_id)>($1,$2)
          ORDER BY s.agent_id,s.session_id LIMIT #{@page_size}
        )
        SELECT s.agent_id,s.session_id,(#{archive_due_sql()}) AS ready
        FROM page s ORDER BY s.agent_id,s.session_id
        """,
        (cursor || ["", ""]) ++ [archive_idle_cutoff()]
      )

    ids = for row <- result, row["ready"], do: [row["agent_id"], row["session_id"]]
    last = List.last(result)
    next = if length(result) == @page_size, do: [last["agent_id"], last["session_id"]]
    {:ok, ids, next}
  end

  def archive_head(agent_id, session_id) do
    case rows(
           "SELECT #{@archive_columns},#{archive_ready_sql()} AS ready FROM salix_sessions s WHERE s.agent_id=$1 AND s.session_id=$2",
           [agent_id, session_id] ++ archive_policy_params()
         ) do
      [%{"birth_kind" => "internal", "deleted_at" => nil, "materialized" => true} = row] ->
        {:ok,
         %{
           agent_id: agent_id,
           session_id: session_id,
           expected_through: row["archived_through"] || 0,
           target: row["archive_target_seq"],
           storage_revision: row["storage_revision"],
           ready: row["ready"]
         }}

      [%{"birth_kind" => "retired"}] ->
        {:error, :session_read_only}

      _ ->
        {:error, :not_found}
    end
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error] -> {:error, error}
  end

  defp archive_policy_params do
    [
      archive_idle_cutoff(),
      SalixStore.SealedSegments.line_bytes()
    ]
  end

  defp archive_idle_cutoff,
    do: DateTime.from_unix!(SystemsClock.system_time(:second) - @archive_idle_seconds)

  defp archive_due_sql do
    """
    s.archive_target_seq-COALESCE(s.archived_through,0)>=#{@archive_batch_records}
    OR s.last_activity_at IS NULL OR s.last_activity_at<=$3
    """
  end

  # Examine payload lengths only, over a bounded prefix of the pending range.
  # The cursor advances over the captured page even when no row is ready.
  defp archive_ready_sql do
    """
    CASE
      WHEN COALESCE(s.archive_target_seq,0)<=COALESCE(s.archived_through,0) THEN false
      WHEN #{archive_due_sql()} THEN true
      ELSE COALESCE((
        SELECT sum(h.bytes) FROM (
          SELECT octet_length(r.payload) AS bytes FROM salix_session_records r
          WHERE r.agent_id=s.agent_id AND r.session_id=s.session_id
            AND r.seq>COALESCE(s.archived_through,0) AND r.seq<=s.archive_target_seq
          ORDER BY r.seq LIMIT #{@archive_batch_records}
        ) h
      ),0)>=$4
    END
    """
  end

  # The one-time runner admits unchanged imports and resumes existing work.
  # A pending target grants ordinary archival, not proof of an unchanged import.
  def archive_maintenance_page(cursor \\ nil, agent_id \\ nil) do
    page =
      rows(
        """
        SELECT s.agent_id,s.session_id FROM salix_sessions s
        JOIN salix_agents a ON a.agent_id=s.agent_id AND a.config_revision>0
        WHERE s.birth_kind='internal' AND s.control_payload IS NOT NULL
          AND s.deleted_at IS NULL AND (s.agent_id,s.session_id)>($1,$2)
          AND ($3::text IS NULL OR s.agent_id=$3)
          AND (
            s.last_seq>COALESCE(s.archived_through,0)
            OR EXISTS (
              SELECT 1 FROM salix_session_records r
              WHERE r.agent_id=s.agent_id AND r.session_id=s.session_id
                AND r.seq<=s.archived_through
            )
          )
        ORDER BY s.agent_id,s.session_id LIMIT #{@page_size}
        """,
        (cursor || ["", ""]) ++ [agent_id]
      )

    ids = Enum.map(page, &[&1["agent_id"], &1["session_id"]])
    {:ok, ids, if(length(ids) == @page_size, do: List.last(ids))}
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error] -> {:error, error}
  end

  def admit_archive_maintenance(agent_id, session_id) do
    Repo.transaction(fn ->
      lock_archive_agent(agent_id)
      row = archive_row(agent_id, session_id, "FOR UPDATE")
      internal!(row)
      through = row["archived_through"] || 0
      last = row["last_seq"] || 0

      previous_target = row["archive_target_seq"]

      if last > through do
        target = max(previous_target || 0, last)

        Repo.query!(
          "UPDATE salix_sessions SET archive_target_seq=$3 WHERE agent_id=$1 AND session_id=$2",
          [agent_id, session_id, target]
        )
      end

      target = if row["revision"] == 1, do: last, else: previous_target

      if is_integer(target) and target > through do
        %{
          agent_id: agent_id,
          session_id: session_id,
          expected_through: through,
          target: target,
          storage_revision: row["storage_revision"]
        }
      end
    end)
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error] -> {:error, error}
  end

  def archive_window(head, existing, line) do
    Repo.transaction(fn ->
      Repo.query!("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY", [])
      row = archive_row(head.agent_id, head.session_id, "")
      internal!(row)
      expect_archive_storage(row, head[:expected_storage_revision])
      if row["archived_through"] != head.expected_through, do: Repo.rollback(:stale_archive)
      ceiling = min(min(row["archive_target_seq"] || 0, row["last_seq"] || 0), head.target || 0)
      scope = [head.agent_id, head.session_id]

      records =
        case existing do
          {:ok, landed} ->
            if List.last(landed).seq > ceiling, do: Repo.rollback(:stale_archive)
            archive_records(scope, head.expected_through, ceiling, length(landed), [])

          {:error, :not_found} ->
            archive_prefix(
              scope,
              head.expected_through,
              ceiling,
              line,
              [],
              0,
              @archive_batch_records
            )
        end

      last =
        case List.last(records) do
          nil -> head.expected_through
          record -> record["seq"]
        end

      %{
        agent_id: head.agent_id,
        session_id: head.session_id,
        expected_through: head.expected_through,
        candidate_through: last,
        record_count: length(records),
        expected_storage_revision: head[:expected_storage_revision],
        state:
          PGCodec.archive_window(
            head.agent_id,
            head.session_id,
            head.expected_through,
            last,
            records
          )
      }
    end)
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error] -> {:error, error}
  end

  defp archive_prefix(_scope, after_seq, ceiling, _line, pages, _bytes, left)
       when after_seq >= ceiling or left == 0,
       do: pages |> Enum.reverse() |> List.flatten()

  defp archive_prefix(scope, after_seq, ceiling, line, pages, bytes, left) do
    sizes =
      rows(
        "SELECT seq,octet_length(payload) AS bytes FROM salix_session_records WHERE agent_id=$1 AND session_id=$2 AND seq>$3 AND seq<=$4 ORDER BY seq LIMIT $5",
        scope ++ [after_seq, ceiling, min(left, @page_size)]
      )

    if sizes == [], do: Repo.rollback(:source_gap)

    # This is a transfer budget, not the archive cut. Payload ETF and the
    # shaped archive ETF have different sizes. Only the native cut below
    # decides the archive boundary; allow the original oversized record.
    {selected, _} =
      Enum.reduce_while(sizes, {[], 0}, fn row, {selected, size} ->
        next = size + row["bytes"]

        if selected == [] or next <= line - bytes,
          do: {:cont, {[row | selected], next}},
          else: {:halt, {selected, size}}
      end)

    last = hd(selected)["seq"]

    page =
      rows(
        "SELECT seq,kind,payload FROM salix_session_records WHERE agent_id=$1 AND session_id=$2 AND seq>$3 AND seq<=$4 ORDER BY seq",
        scope ++ [after_seq, last]
      )

    [agent, session] = scope
    plan = PGCodec.archive_window(agent, session, after_seq, last, page)

    {count, bytes} =
      case InternalSession.archive_cut(plan, line, bytes) do
        {:ok, count, total} -> {count, total}
        {:error, reason} -> Repo.rollback(reason)
      end

    pages = [Enum.take(page, count) | pages]

    if bytes >= line or List.last(page)["seq"] >= ceiling do
      pages |> Enum.reverse() |> List.flatten()
    else
      archive_prefix(scope, List.last(page)["seq"], ceiling, line, pages, bytes, left - count)
    end
  end

  defp archive_records(_scope, after_seq, ceiling, left, acc)
       when after_seq >= ceiling or left == 0,
       do: acc |> Enum.reverse() |> List.flatten()

  defp archive_records(scope, after_seq, ceiling, left, acc) do
    page =
      rows(
        "SELECT seq,kind,payload FROM salix_session_records WHERE agent_id=$1 AND session_id=$2 AND seq>$3 AND seq<=$4 ORDER BY seq LIMIT $5",
        scope ++ [after_seq, ceiling, min(left, @page_size)]
      )

    case page do
      [] ->
        acc |> Enum.reverse() |> List.flatten()

      _ ->
        archive_records(scope, List.last(page)["seq"], ceiling, left - length(page), [page | acc])
    end
  end

  def prepare_archive(window, event) do
    entries = event["segments"]
    through = event["archived_through"]

    tiled =
      Enum.reduce_while(entries, window.expected_through, fn entry, previous ->
        case SalixStore.SealedSegments.parse_entry(entry) do
          [first, last, _, _] when first == previous + 1 -> {:cont, last}
          _ -> {:halt, :invalid}
        end
      end)

    if entries != [] and tiled == through and through <= window.candidate_through do
      {:ok,
       %Archive{
         agent_id: window.agent_id,
         session_id: window.session_id,
         expected_through: window.expected_through,
         candidate_through: window.candidate_through,
         through: through,
         expected_storage_revision: window[:expected_storage_revision],
         entries:
           Enum.map(entries, fn [first, last, messages, bytes] ->
             %{
               "first_seq" => first,
               "last_seq" => last,
               "message_count" => messages,
               "record_count" => last - first + 1,
               "uncompressed_bytes" => bytes,
               "object_key" =>
                 Keys.agent_internal_runtime_session_segment(
                   window.agent_id,
                   window.session_id,
                   first
                 ),
               "encoding" => "etf.zst",
               "source_session" => nil,
               "byte_offset" => nil,
               "byte_length" => nil
             }
           end)
       }}
    else
      {:error, :invalid_archive_publication}
    end
  end

  # The committed target grants this storage transfer. Publish one cut and
  # remove its PG bodies together, without writing a captured business view.
  def publish_archive(%Archive{} = archive) do
    started = SystemsClock.monotonic_time(:millisecond)

    case Repo.transaction(fn ->
           lock_archive_agent(archive.agent_id)
           row = archive_row(archive.agent_id, archive.session_id, "FOR UPDATE")
           internal!(row)

           cond do
             row["archived_through"] == archive.expected_through ->
               expect_archive_storage(row, archive.expected_storage_revision)

               if archive.through > (row["last_seq"] || 0) or
                    archive.through > (row["archive_target_seq"] || 0),
                  do: Repo.rollback(:stale_archive)

               insert_archives([archive.agent_id, archive.session_id], archive.entries)

               Repo.query!(
                 "DELETE FROM salix_session_records WHERE agent_id=$1 AND session_id=$2 AND seq>$3 AND seq<=$4",
                 [archive.agent_id, archive.session_id, archive.expected_through, archive.through]
               )

               Repo.query!(
                 "UPDATE salix_sessions SET archived_through=$3,revision=revision+1,archive_target_seq=CASE WHEN archive_target_seq<=$3 THEN NULL ELSE archive_target_seq END WHERE agent_id=$1 AND session_id=$2",
                 [archive.agent_id, archive.session_id, archive.through]
               )

               {:published, row["revision"]}

             row["archived_through"] >= archive.through ->
               published =
                 rows(
                   "SELECT first_seq,last_seq,object_key,encoding,record_count,message_count,uncompressed_bytes,source_session,byte_offset,byte_length FROM salix_session_archives WHERE agent_id=$1 AND session_id=$2 AND first_seq>=$3 AND first_seq<=$4 ORDER BY first_seq",
                   [
                     archive.agent_id,
                     archive.session_id,
                     archive.expected_through + 1,
                     archive.through
                   ]
                 )

               if published != archive.entries, do: Repo.rollback(:stale_archive)
               :published

             true ->
               Repo.rollback(:stale_archive)
           end
         end) do
      {:ok, {:published, previous_revision}} ->
        fields =
          SalixAgent.DeliveryTelemetry.identity(archive.agent_id, archive.session_id)
          |> Map.merge(%{
            cached_revision: previous_revision,
            current_revision: previous_revision + 1,
            archived_from: archive.expected_through,
            archived_through: archive.through
          })

        SalixAgent.DeliveryTelemetry.emit(
          :archive_published,
          :ok,
          SystemsClock.monotonic_time(:millisecond) - started,
          fields
        )

        {:ok, :archived}

      {:ok, :published} ->
        {:ok, :archived}

      error ->
        error
    end
  rescue
    error in Postgrex.Error -> {:error, {:rolled_back, error}}
    _error in DBConnection.ConnectionError -> {:error, :archive_indeterminate, archive}
  catch
    :exit, _reason -> {:error, :archive_indeterminate, archive}
  end

  def settle_archive(%Archive{} = archive), do: publish_archive(archive)

  defp expect_archive_storage(_row, nil), do: :ok

  defp expect_archive_storage(row, %{value: expected}) do
    if row["storage_revision"] != expected, do: Repo.rollback(:session_changed)
  end

  defp lock_archive_agent(agent_id) do
    case Repo.query!(
           "SELECT config_revision FROM salix_agents WHERE agent_id=$1 FOR KEY SHARE",
           [agent_id]
         ).rows do
      [[revision]] when revision > 0 -> :ok
      _ -> Repo.rollback(:agent_not_found)
    end
  end

  def prepare_created_seed(%SalixStore.Agent.Owned{} = owned, state) do
    with {:ok, state} <-
           state
           |> InternalSession.stamp(agent_id: owned.agent_id)
           |> InternalSession.prepare_write() do
      pending = state |> InternalSession.start_revision(nil) |> revision() |> freeze(owned.epoch)
      {:ok, %CreatedSeed{owned: owned, pending: pending}}
    end
  end

  def seed_created(%CreatedSeed{} = seed) do
    encoded = encode_delta(seed.pending)

    case transaction(seed.pending, fn _key ->
           SalixStore.AgentPGStore.lock_creation!(seed.owned)
           ensure_birth(seed.pending.agent_id, seed.pending.session_id)
           row = session_row(seed.pending.agent_id, seed.pending.session_id, "FOR UPDATE")
           apply_locked(seed.pending, row, encoded)
         end) do
      {:error, :commit_indeterminate, _pending} -> {:error, :commit_indeterminate, seed}
      result -> result
    end
  end

  def settle_created(%CreatedSeed{} = seed), do: seed_created(seed)

  def delete_created_session!(agent_id, session_id) do
    scope = [agent_id, session_id]

    Repo.query!(
      "UPDATE salix_sessions SET context_revision = NULL WHERE agent_id = $1 AND session_id = $2",
      scope
    )

    for table <-
          ~w(salix_session_inputs salix_session_input_dedupe salix_session_sources salix_session_records salix_session_archives salix_session_contexts agent_session_history_states salix_sessions) do
      Repo.query!("DELETE FROM #{table} WHERE agent_id = $1 AND session_id = $2", scope)
    end

    :ok
  end

  def create(agent_id, session_id, epoch, attrs \\ %{}) do
    state = InternalSession.new(agent_id, session_id, attrs)
    cursor = InternalSession.start_revision(state, nil)
    cursor |> revision() |> freeze(epoch) |> execute()
  end

  def read(agent_id, session_id) do
    case Repo.transaction(fn ->
           Repo.query!("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY")
           row = session_row(agent_id, session_id, "")
           snapshot(row)
         end) do
      {:ok, snapshot} -> hydrate(snapshot)
      {:error, reason} -> {:error, reason}
    end
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error] -> {:error, error}
  end

  def recent_messages(agent_id, session_id, limit, pick) do
    case Repo.transaction(fn ->
           Repo.query!("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY")
           row = session_row(agent_id, session_id, "")
           internal!(row)
           if is_nil(row["control_payload"]), do: Repo.rollback(:not_found)
           recent_window(row)
         end) do
      {:ok, {hot, spans, compacted}} ->
        picked = hot |> Enum.map(&PGCodec.message/1) |> Enum.flat_map(pick) |> Enum.take(limit)
        {:ok, recent_archived(spans, compacted, picked, limit, pick)}

      {:error, reason} ->
        {:error, reason}
    end
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error] -> {:error, error}
  end

  def input_committed?(agent_id, session_id, source_id) do
    case rows(
           """
           SELECT s.birth_kind, s.deleted_at, s.control_payload IS NOT NULL AS stored,
                  EXISTS(SELECT 1 FROM salix_session_input_dedupe d
                         WHERE d.agent_id=s.agent_id AND d.session_id=s.session_id
                           AND d.dedupe_key=$3) AS committed
           FROM salix_sessions s WHERE s.agent_id=$1 AND s.session_id=$2
           """,
           [agent_id, session_id, PGCodec.identity(source_id)]
         ) do
      [%{"birth_kind" => "retired"}] ->
        {:error, :session_read_only}

      [
        %{
          "birth_kind" => "internal",
          "deleted_at" => nil,
          "stored" => true,
          "committed" => committed
        }
      ] ->
        {:ok, committed}

      _ ->
        {:error, :not_found}
    end
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error] -> {:error, error}
  end

  def external_shell_input_committed?(agent_id, session_id, source_id) do
    sql =
      "SELECT 1 FROM salix_sessions s JOIN salix_session_input_dedupe d ON d.agent_id = s.agent_id AND d.session_id = s.session_id " <>
        "WHERE s.agent_id = $1 AND s.session_id = $2 AND s.birth_kind = 'internal' AND s.deleted_at IS NULL AND s.control_payload IS NOT NULL AND s.revision = 1 AND COALESCE(s.last_seq, 0) = 0 " <>
        "AND NOT EXISTS (SELECT 1 FROM salix_session_inputs i WHERE i.agent_id = s.agent_id AND i.session_id = s.session_id) AND d.dedupe_key = $3 AND d.queue_id IS NULL AND d.accepted_revision = s.revision LIMIT 1"

    {:ok, rows(sql, [agent_id, session_id, PGCodec.identity(source_id)]) != []}
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error] -> {:error, error}
  end

  @doc """
  Whether the Session holds a turn an external runtime's turn end may
  acknowledge: any transcript record or queued input. A Session an external
  runtime alone fed holds none. Reads its row and one input key.
  """
  @spec holds_turn?(String.t(), String.t()) :: {:ok, boolean()} | {:error, term()}
  def holds_turn?(agent_id, session_id) do
    case rows(
           """
           SELECT COALESCE(s.last_seq, 0) > 0
                  OR EXISTS(SELECT 1 FROM salix_session_inputs i
                            WHERE i.agent_id = s.agent_id AND i.session_id = s.session_id) AS holds
           FROM salix_sessions s WHERE s.agent_id = $1 AND s.session_id = $2
           """,
           [agent_id, session_id]
         ) do
      [%{"holds" => holds}] -> {:ok, holds == true}
      [] -> {:ok, false}
    end
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error] -> {:error, error}
  end

  # The session's visibility from its row alone, without reading its records.
  def hidden(agent_id, session_id) do
    case rows(
           "SELECT birth_kind, deleted_at, hidden, control_payload IS NOT NULL AS stored FROM salix_sessions WHERE agent_id = $1 AND session_id = $2",
           [agent_id, session_id]
         ) do
      [%{"birth_kind" => "retired"}] ->
        {:error, :session_read_only}

      [%{"birth_kind" => "internal", "deleted_at" => nil, "stored" => true} = row] ->
        {:ok, row["hidden"] == true}

      _ ->
        {:error, :not_found}
    end
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error] -> {:error, error}
  end

  def birth(agent_id, session_id) do
    case rows(
           "SELECT birth_kind, deleted_at FROM salix_sessions WHERE agent_id = $1 AND session_id = $2",
           [agent_id, session_id]
         ) do
      [] -> {:ok, :new}
      [%{"birth_kind" => "retired"}] -> {:ok, :retired}
      [%{"deleted_at" => deleted}] when not is_nil(deleted) -> {:ok, :deleted}
      [_] -> {:ok, :internal}
    end
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error] -> {:error, error}
  end

  def session_ids(agent_id, cursor, limit) do
    condition = if cursor, do: "AND session_id > $3", else: ""
    params = [agent_id, limit] ++ if(cursor, do: [cursor], else: [])

    {:ok,
     rows(
       "SELECT session_id FROM salix_sessions WHERE agent_id = $1 AND birth_kind = 'internal' AND deleted_at IS NULL AND control_payload IS NOT NULL #{condition} ORDER BY session_id LIMIT $2",
       params
     )
     |> Enum.map(& &1["session_id"])}
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error] -> {:error, error}
  end

  def repair_session_ids(agent_id, cursor \\ nil) do
    condition = if cursor, do: "AND session_id > $2", else: ""
    params = if cursor, do: [agent_id, cursor], else: [agent_id]

    result =
      rows(
        "SELECT session_id FROM salix_sessions WHERE agent_id = $1 " <>
          "AND birth_kind = 'internal' AND control_payload IS NOT NULL AND deleted_at IS NULL " <>
          "AND cardinality(work_reasons) > 0 #{condition} ORDER BY session_id LIMIT #{@page_size}",
        params
      )

    ids = Enum.map(result, & &1["session_id"])
    {:ok, ids, if(length(ids) == @page_size, do: List.last(ids))}
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error] -> {:error, error}
  end

  def history_info(agent_id, session_id) do
    history_snapshot(fn ->
      row = history_session(agent_id, session_id)
      compacted_seq = row["compacted_seq"] || 0

      clear_seq =
        case row["context_revision"] do
          rev when is_integer(rev) ->
            case history_rows(
                   "SELECT payload FROM salix_session_contexts WHERE agent_id = $1 AND session_id = $2 AND context_revision = $3",
                   [agent_id, session_id, rev]
                 ) do
              [%{"payload" => payload}] when is_binary(payload) ->
                case decode_context_clear_seq(payload, compacted_seq) do
                  {:ok, seq} -> seq
                  {:error, reason} -> HistoryRepo.rollback(reason)
                end

              _ ->
                HistoryRepo.rollback(:context_missing)
            end

          _ ->
            HistoryRepo.rollback(:context_missing)
        end

      %{
        agent_id: agent_id,
        session_id: session_id,
        last_seq: row["last_seq"],
        compacted_seq: compacted_seq,
        clear_seq: clear_seq
      }
    end)
  end

  defp decode_context_clear_seq(payload, compacted_seq) do
    ctx = PGCodec.decode(payload)

    if is_map(ctx) do
      {:ok, recover_clear_seq(ctx, compacted_seq)}
    else
      {:error, :invalid_context}
    end
  rescue
    _ -> {:error, :invalid_context}
  end

  defp recover_clear_seq(ctx, compacted_seq) when is_map(ctx) do
    raw_clear_seq = Map.get(ctx, :clear_seq, Map.get(ctx, "clear_seq"))

    cond do
      is_integer(raw_clear_seq) and raw_clear_seq > 0 ->
        raw_clear_seq

      is_nil(raw_clear_seq) and clear_handover?(ctx) ->
        compacted_seq

      true ->
        0
    end
  end

  defp clear_handover?(ctx) do
    case Map.get(ctx, :handover, Map.get(ctx, "handover")) do
      %{"mode" => "clear"} -> true
      %{mode: "clear"} -> true
      _ -> false
    end
  end

  # Pick the body location and copy the hot page in one MVCC snapshot. Cleanup
  # cannot turn a page selected as hot into a missing record after this read.
  def history_page(agent_id, session_id, after_seq, through) do
    snapshot =
      history_snapshot(fn ->
        row = history_session(agent_id, session_id)
        ceiling = min(through, row["last_seq"])
        first = after_seq + 1

        cond do
          first > ceiling ->
            {:hot, []}

          first <= row["archived_through"] ->
            case history_rows(
                   "SELECT * FROM salix_session_archives WHERE agent_id = $1 AND session_id = $2 AND first_seq <= $3 AND last_seq >= $3 ORDER BY first_seq DESC LIMIT 1",
                   [agent_id, session_id, first]
                 ) do
              [span] -> {:cold, span, ceiling}
              [] -> HistoryRepo.rollback({:archive_incomplete, %{missing_seq: first}})
            end

          true ->
            {:hot,
             history_rows(
               "SELECT seq, kind, payload FROM salix_session_records WHERE agent_id = $1 AND session_id = $2 AND seq > $3 AND seq <= $4 ORDER BY seq LIMIT 32",
               [agent_id, session_id, after_seq, ceiling]
             )}
        end
      end)

    case snapshot do
      {:ok, {:hot, rows}} ->
        {:ok, Enum.map(rows, &PGCodec.history_record/1)}

      {:ok, {:cold, span, ceiling}} ->
        with {:ok, records} <- SalixAgent.InternalSessionArchiveReader.read_descriptors([span]) do
          {:ok,
           records |> Enum.filter(&(&1.seq > after_seq and &1.seq <= ceiling)) |> Enum.take(32)}
        end

      error ->
        error
    end
  end

  # Newest-first counterpart of history_page: the records in (after_seq,
  # through], from the top down. One call reads at most 32 hot records or the
  # one archive span that holds the top seq. Returns the top it read from.
  def history_tail_page(agent_id, session_id, after_seq, through) do
    snapshot =
      history_snapshot(fn ->
        row = history_session(agent_id, session_id)
        ceiling = min(through, row["last_seq"])
        archived = row["archived_through"] || 0

        cond do
          ceiling <= after_seq ->
            {:hot, ceiling, []}

          ceiling > archived ->
            {:hot, ceiling,
             history_rows(
               "SELECT seq, kind, payload FROM salix_session_records WHERE agent_id = $1 AND session_id = $2 AND seq > $3 AND seq <= $4 ORDER BY seq DESC LIMIT 32",
               [agent_id, session_id, max(after_seq, archived), ceiling]
             )}

          true ->
            case history_rows(
                   "SELECT * FROM salix_session_archives WHERE agent_id = $1 AND session_id = $2 AND first_seq <= $3 AND last_seq >= $3 ORDER BY first_seq DESC LIMIT 1",
                   [agent_id, session_id, ceiling]
                 ) do
              [span] -> {:cold, ceiling, span}
              [] -> HistoryRepo.rollback({:archive_incomplete, %{missing_seq: ceiling}})
            end
        end
      end)

    case snapshot do
      {:ok, {:hot, ceiling, rows}} ->
        {:ok, {ceiling, Enum.map(rows, &PGCodec.history_record/1)}}

      {:ok, {:cold, ceiling, span}} ->
        with {:ok, records} <- SalixAgent.InternalSessionArchiveReader.read_descriptors([span]) do
          {:ok,
           {ceiling,
            records
            |> Enum.filter(&(&1.seq > after_seq and &1.seq <= ceiling))
            |> Enum.sort_by(& &1.seq, :desc)}}
        end

      error ->
        error
    end
  end

  defp history_session(agent_id, session_id) do
    case history_rows(
           "SELECT birth_kind, deleted_at, control_payload IS NOT NULL AS materialized, last_seq, archived_through, compacted_seq, context_revision FROM salix_sessions WHERE agent_id = $1 AND session_id = $2",
           [agent_id, session_id]
         ) do
      [%{"birth_kind" => "internal", "deleted_at" => nil, "materialized" => true} = row] -> row
      [%{"birth_kind" => "retired"}] -> HistoryRepo.rollback(:session_read_only)
      _ -> HistoryRepo.rollback(:not_found)
    end
  end

  defp history_snapshot(fun) do
    HistoryRepo.transaction(fn ->
      Ecto.Adapters.SQL.query!(
        HistoryRepo,
        "SET TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY",
        [],
        log: false
      )

      fun.()
    end)
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error] -> {:error, error}
  end

  defp history_rows(sql, params) do
    %{columns: columns, rows: rows} =
      Ecto.Adapters.SQL.query!(HistoryRepo, sql, params, log: false)

    Enum.map(rows, &Map.new(Enum.zip(columns, &1)))
  end

  # This freezes an already admitted working revision. Input admission itself
  # runs under the Session lock in input/4 or commit_events/5.
  def freeze(%Revision{} = version, epoch, opts \\ []) do
    storage_revision = Keyword.get_lazy(opts, :storage_revision, &SessionStorageRevision.new/0)

    stamped = stamp(storage_revision, epoch, activity_revision(version))

    cursor =
      step(:write, fn -> InternalSession.write_revision(version.cursor, [stamped], nil) end)

    freeze_cursor(cursor, epoch, storage_revision, opts[:command])
  end

  # A freeze reaches the database nowhere, so its time is the kernel's. Each
  # call is timed apart while `fun` runs, by name, for the slow fence log.
  @doc false
  def time_freeze(fun) do
    Process.put(@freeze_steps, %{})

    try do
      {fun.(), Process.get(@freeze_steps)}
    after
      Process.delete(@freeze_steps)
    end
  end

  defp step(name, fun) do
    case Process.get(@freeze_steps) do
      nil ->
        fun.()

      %{} ->
        started = SystemsClock.monotonic_time()
        result = fun.()
        elapsed = SystemsClock.monotonic_time() - started
        steps = Process.get(@freeze_steps)
        Process.put(@freeze_steps, Map.update(steps, name, elapsed, &(&1 + elapsed)))
        result
    end
  end

  @doc false
  def time_write(fun) do
    Process.put(@write_steps, %{})

    try do
      {fun.(), Process.get(@write_steps)}
    after
      Process.delete(@write_steps)
    end
  end

  defp write_step(name, fun) do
    case Process.get(@write_steps) do
      nil ->
        fun.()

      %{} ->
        started = SystemsClock.monotonic_time()
        result = fun.()
        elapsed = SystemsClock.monotonic_time() - started
        steps = Process.get(@write_steps)
        Process.put(@write_steps, Map.update(steps, name, elapsed, &(&1 + elapsed)))
        result
    end
  end

  def execute(%Pending{} = pending) do
    encoded = encode_delta(pending)
    transaction(pending, fn _key -> apply_pending(pending, encoded) end)
  end

  def execute_storage(%Pending{} = pending) do
    encoded = encode_delta(pending)
    transaction_storage(pending, fn _key -> apply_pending(pending, encoded) end)
  end

  def settle(%Pending{} = pending), do: execute(pending)

  def settle_storage(%Pending{} = pending), do: execute_storage(pending)

  def settle_input(%Pending{} = pending), do: pending |> settle() |> complete_input()

  def freeze_command(command, epoch) do
    case prepare_input({command, {:fence}}, epoch) do
      {:prepared, pending} -> {:ok, pending}
      {:clean, _command} -> :clean
    end
  end

  def fence_command(command, epoch) do
    case freeze_command(command, epoch) do
      {:ok, pending} ->
        execute(pending)

      :clean ->
        base = command |> InternalSession.command_revision() |> revision()

        confirm_clean_command_storage(
          command,
          InternalSession.agent_id(base.state),
          InternalSession.session_id(base.state),
          base.revision,
          epoch
        )
        |> finish_storage()
    end
  end

  def confirm_clean_command_storage(command, agent_id, session_id, expected_revision, epoch) do
    transaction_storage(nil, fn _key ->
      lock_agent(agent_id, epoch)
      row = session_row(agent_id, session_id, "FOR UPDATE")
      expect_revision(row, expected_revision)
      {:clean, command, row["revision"]}
    end)
  end

  def finish_storage({:storage_committed, pending, revision}),
    do: write_step(:kernel_commit, fn -> finish(pending, revision) end)

  def finish_storage({:storage_rebased, pending, revision, new_through, new_archives}),
    do:
      write_step(:kernel_commit, fn ->
        rebase_archive_commit(pending, revision, new_through, new_archives)
      end)

  def finish_storage({:storage_clean, command, revision}),
    do: write_step(:kernel_commit, fn -> finish_command(command, revision) end)

  def finish_storage(other), do: other

  def confirm_revision(%Revision{} = base, epoch) do
    transaction(nil, fn _key ->
      lock_agent(InternalSession.agent_id(base.state), epoch)

      row =
        session_row(
          InternalSession.agent_id(base.state),
          InternalSession.session_id(base.state),
          "FOR UPDATE"
        )

      expect_base(row, base)
      {:revision, base}
    end)
  end

  def commit_revision(%Revision{} = base, epoch, events, opts \\ []) when is_list(events) do
    agent_id = InternalSession.agent_id(base.state)
    session_id = InternalSession.session_id(base.state)

    with {:ok, result_facts} <- prepare_result_facts(base.state, events) do
      keys = InternalSession.input_identity_keys(base.state, events)

      transaction(nil, fn key ->
        lock_agent(agent_id, epoch)
        if is_nil(base.revision), do: ensure_birth(agent_id, session_id)
        row = session_row(agent_id, session_id, "FOR UPDATE")
        expect_revision(row, base.revision || 0)
        hits = durable_hits(agent_id, session_id, keys)
        base = with_hits(base, hits)

        case SalixAgent.InternalSession.State.validate_events(events) do
          :ok -> :ok
          {:error, reason} -> Repo.rollback(reason)
        end

        case InternalSession.validate_stored_results(base.state, events, result_facts) do
          :ok -> :ok
          {:error, reason} -> Repo.rollback(reason)
        end

        cursor = InternalSession.write_revision(base.cursor, events, opts[:hwm])
        pending = cursor |> revision() |> freeze(epoch)
        Process.put(key, pending)
        apply_locked(pending, row)
      end)
    end
  end

  # Volatile staging never acknowledges receipt. Identity-bearing writes use
  # the same expected revision and lock order as the eventual durable fence.
  def stage_revision(%Revision{} = base, epoch, events, opts \\ []) do
    stage(base, epoch, events, fn admitted, _hits ->
      admitted.cursor
      |> InternalSession.write_revision(events, opts[:hwm])
      |> revision()
    end)
  end

  def stage_command(command, epoch, events) do
    base = command |> InternalSession.command_revision() |> revision()

    stage(base, epoch, events, fn _admitted, hits ->
      {command, {:validate_write, _}} = InternalSession.command_step(command, :write_hits, hits)
      InternalSession.command_step(command, :write_result, :ok)
    end)
  end

  defp stage(base, epoch, events, apply) do
    with :ok <- SalixAgent.InternalSession.State.validate_events(events),
         {:ok, facts} <- prepare_result_facts(base.state, events) do
      keys = InternalSession.input_identity_keys(base.state, events)

      if keys == [] do
        with :ok <- InternalSession.validate_stored_results(base.state, events, facts),
             do: {:ok, apply.(base, [])}
      else
        transaction(nil, fn _key ->
          agent_id = InternalSession.agent_id(base.state)
          session_id = InternalSession.session_id(base.state)
          lock_agent(agent_id, epoch)
          if is_nil(base.revision), do: ensure_birth(agent_id, session_id)
          row = session_row(agent_id, session_id, "FOR UPDATE")
          expect_base(row, base)
          hits = durable_hits(agent_id, session_id, keys)
          admitted = with_hits(base, hits)

          case InternalSession.validate_stored_results(admitted.state, events, facts) do
            :ok -> Repo.rollback({:staged_write, apply.(admitted, hits)})
            {:error, reason} -> Repo.rollback(reason)
          end
        end)
      end
    end
  end

  def prepare_result_facts(state, events) do
    state
    |> InternalSession.stored_result_requests(events)
    |> Enum.reduce_while({:ok, []}, fn {ref, seq}, {:ok, facts} ->
      case SalixAgent.InternalSessionStore.fetch_archived_record(
             InternalSession.agent_id(state),
             InternalSession.session_id(state),
             state,
             seq
           ) do
        {:ok, record} -> {:cont, {:ok, [{ref, seq, record} | facts]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  def input_revision(%Revision{} = version, epoch, entry) when is_map(entry) do
    input_version(
      InternalSession.agent_id(version.state),
      InternalSession.session_id(version.state),
      epoch,
      entry,
      version,
      nil
    )
  end

  def stage_input_revision(%Revision{} = version, epoch, entry) when is_map(entry) do
    input_version(
      InternalSession.agent_id(version.state),
      InternalSession.session_id(version.state),
      epoch,
      entry,
      version,
      :stage_conversation
    )
  end

  defp input_version(agent_id, session_id, epoch, entry, resident, mode) do
    entry = SalixAgent.Utf8.scrub_session_input(entry)

    transaction(nil, fn key ->
      lock_agent(agent_id, epoch)
      ensure_birth(agent_id, session_id)
      row = session_row(agent_id, session_id, "FOR UPDATE")
      internal!(row)
      born = is_nil(row["control_payload"])

      if resident, do: expect_revision(row, resident.revision || 0)

      base = resident

      command =
        mode ||
          if is_map(entry[:conversation_source] || entry["conversation_source"]),
            do: :conversation_input,
            else: :input

      case prepare_input(
             InternalSession.start_command(base.cursor, :pg_input, {entry, born, command}, nil),
             epoch
           ) do
        {:prepared, pending} ->
          Process.put(key, pending)
          apply_locked(pending, row)

        {:clean, command} ->
          {:clean, command, row["revision"]}

        {:error, reason} ->
          Repo.rollback(reason)

        {:staged, command, result} ->
          Repo.rollback(
            {:input_staged, result, command |> InternalSession.command_revision() |> revision()}
          )

        {:effect, command, request} ->
          Repo.rollback(
            {:input_effect,
             %InputEffect{
               agent_id: agent_id,
               session_id: session_id,
               expected_revision: row["revision"],
               runtime_epoch: epoch,
               command: command,
               request: request
             }}
          )
      end
    end)
    |> complete_input()
  end

  def continue_input(%InputEffect{} = effect, result) do
    transaction(nil, fn key ->
      lock_agent(effect.agent_id, effect.runtime_epoch)
      if effect.expected_revision == 0, do: ensure_birth(effect.agent_id, effect.session_id)
      row = session_row(effect.agent_id, effect.session_id, "FOR UPDATE")
      expect_revision(row, effect.expected_revision)

      step =
        InternalSession.command_step(
          effect.command,
          :effect_result,
          InternalSession.Command.external_error(result)
        )

      case prepare_input(step, effect.runtime_epoch) do
        {:prepared, pending} ->
          Process.put(key, pending)
          apply_locked(pending, row)

        {:clean, command} ->
          {:clean, command, row["revision"]}

        {:error, reason} ->
          Repo.rollback(reason)

        {:staged, command, result} ->
          Repo.rollback(
            {:input_staged, result, command |> InternalSession.command_revision() |> revision()}
          )
      end
    end)
    |> complete_input()
  end

  defp prepare_input({command, {:validate_write, events}}, epoch) do
    result = SalixAgent.InternalSession.State.validate_events(events)
    command |> InternalSession.command_step(:write_result, result) |> prepare_input(epoch)
  end

  defp prepare_input({command, {:effect, {:input_dedupe, keys}}}, epoch) do
    state = command |> InternalSession.command_revision() |> revision()

    hits =
      durable_hits(
        InternalSession.agent_id(state.state),
        InternalSession.session_id(state.state),
        keys
      )

    command |> InternalSession.command_step(:identity_result, hits) |> prepare_input(epoch)
  end

  defp prepare_input({command, {:fence}}, epoch) do
    cursor = InternalSession.command_revision(command)

    if step(:pending, fn -> InternalSession.revision_pending?(cursor) end) do
      storage_revision = SessionStorageRevision.new()
      activity = cursor |> viewed_revision() |> activity_revision()

      {prepared, {:prepared}} =
        step(:prepare, fn ->
          InternalSession.command_step(
            command,
            :pg_prepare,
            {storage_revision, epoch, to_string(SystemsRuntime.Proc.node()), activity}
          )
        end)

      cursor = InternalSession.command_revision(prepared)
      {:prepared, freeze_cursor(cursor, epoch, storage_revision, prepared)}
    else
      {:clean, command}
    end
  end

  defp prepare_input({_command, {:return, {:error, reason}, _}}, _epoch), do: {:error, reason}

  defp prepare_input({command, {:return, {:ok, :staged, _events} = result, _}}, _epoch),
    do: {:staged, command, result}

  defp prepare_input({command, {:effect, {:workspace, _, _, _, _} = request}}, _epoch),
    do: {:effect, command, request}

  defp freeze_cursor(cursor, epoch, storage_revision, command) do
    candidate = viewed_revision(cursor)
    baseline = baseline_view(cursor)

    {:ok, delta} = step(:delta, fn -> InternalSession.revision_delta(cursor) end)

    refs =
      if delta["kind"] == "create" or delta["archives_add"] != [] do
        step(:reads, fn -> InternalSession.get(candidate.state, :archive_refs) end)
      else
        nil
      end

    delta =
      if delta["kind"] == "create" and is_map(refs),
        do: Map.put(delta, "archives_add", archive_entries(refs)),
        else: delta

    reasons = step(:reads, fn -> InternalSession.work_reasons(candidate.state) end)

    delta =
      delta
      |> Map.put("work_reasons", reasons)
      |> Map.put("next_run_at_ms", step(:reads, fn -> next_run(candidate.state, reasons) end))

    delta =
      if delta["records"] != [] or Map.has_key?(delta["columns"], "compacted_seq") do
        last = step(:reads, fn -> InternalSession.get(candidate.state, :last_seq) || 0 end)
        through = step(:reads, fn -> InternalSession.archived_through(candidate.state) || 0 end)
        if last > through, do: Map.put(delta, "archive_target_seq", last), else: delta
      else
        delta
      end

    %Pending{
      agent_id: InternalSession.agent_id(candidate.state),
      session_id: InternalSession.session_id(candidate.state),
      expected_revision: candidate.revision || 0,
      runtime_epoch: epoch,
      storage_revision: storage_revision,
      delta: delta,
      candidate: candidate,
      command: command,
      base_storage_revision:
        step(:reads, fn -> InternalSession.get(baseline, :storage_revision) end),
      base_archived_through:
        step(:reads, fn -> InternalSession.archived_through(baseline) || 0 end),
      archive_refs: refs
    }
  end

  defp viewed_revision(cursor), do: step(:view, fn -> revision(cursor) end)

  defp baseline_view(cursor) do
    step(:baseline, fn ->
      {baseline, _, _} =
        cursor |> InternalSession.revision_baseline() |> InternalSession.revision_view()

      baseline
    end)
  end

  defp next_run(state, reasons) do
    if SessionWorkRecovery.immediate_recovery_reasons?(reasons) do
      SystemsClock.system_time(:millisecond)
    else
      SessionWorkRecovery.recover_after_ms(reasons, InternalSession.recovery_wait(state))
    end
  end

  defp transaction(initial_pending, fun),
    do: transaction_storage(initial_pending, fun) |> finish_storage()

  defp transaction_storage(initial_pending, fun),
    do: transaction_storage(initial_pending, fun, @checkout_retry_base_delays_ms, 1)

  defp transaction_storage(initial_pending, fun, retry_delays, attempt) do
    key = {__MODULE__, SystemsRuntime.Proc.make_ref()}
    entered_key = {__MODULE__, :entered, key}
    if initial_pending, do: Process.put(key, initial_pending)

    try do
      case write_step(:pg_tx, fn ->
             Repo.transaction(fn ->
               Process.put(entered_key, true)

               case fun.(key) do
                 {:committed, pending, revision} ->
                   {:committed, pending, revision,
                    notify_in_tx(pending.agent_id, pending.session_id, revision)}

                 {:rebased, pending, revision, new_through, new_archives} ->
                   {:rebased, pending, revision, new_through, new_archives,
                    notify_in_tx(pending.agent_id, pending.session_id, revision)}

                 other ->
                   other
               end
             end)
           end) do
        {:ok, {:committed, pending, revision, notify_payload}} ->
          if is_binary(notify_payload),
            do: SalixStore.SessionWorkNotifications.expect_delivery(notify_payload)

          {:storage_committed, pending, revision}

        # The write landed over an archive publication, which moved
        # archived_through. Carry only the newly published archive spans so
        # kernel commit can advance the resident state incrementally.
        {:ok, {:rebased, pending, revision, new_through, new_archives, notify_payload}} ->
          if is_binary(notify_payload),
            do: SalixStore.SessionWorkNotifications.expect_delivery(notify_payload)

          {:storage_rebased, pending, revision, new_through, new_archives}

        {:ok, {:clean, command, revision}} ->
          {:storage_clean, command, revision}

        {:ok, {:revision, version}} ->
          {:ok, version}

        {:ok, {:cleaned}} ->
          :ok

        {:error, {:staged_write, value}} ->
          {:ok, value}

        {:error, {:input_effect, effect}} ->
          {:effect_required, effect}

        {:error, {:input_staged, result, version}} ->
          {result, version}

        {:error, reason} ->
          {:error, reason}
      end
    rescue
      error in Postgrex.Error ->
        {:error, {:rolled_back, error}}

      error in DBConnection.ConnectionError ->
        case {Process.get(entered_key), retry_delays} do
          {nil, [base_delay_ms | rest]} ->
            Process.delete(key)
            Process.delete(entered_key)
            delay_ms = checkout_retry_delay_ms(base_delay_ms)

            Salix.Telemetry.emit_session_store_checkout_retry(delay_ms, attempt, error.reason)

            SystemsClock.sleep(delay_ms)
            transaction_storage(initial_pending, fun, rest, attempt + 1)

          _ ->
            indeterminate(Process.get(key), error)
        end
    catch
      :exit, reason -> indeterminate(Process.get(key), reason)
    after
      Process.delete(key)
      Process.delete(entered_key)
    end
  end

  # PostgreSQL defers pg_notify until COMMIT and discards it on ROLLBACK, so
  # emitting the hint inside the Session transaction removes a second Repo
  # checkout per commit. Keep expect_delivery/1 post-commit for test clocks.
  defp notify_in_tx(agent_id, session_id, revision) do
    write_step(:notify, fn ->
      case SalixStore.SessionWorkNotifications.encode(%{
             agent_id: agent_id,
             runtime_kind: "internal",
             session_id: session_id,
             revision: revision
           }) do
        {:ok, payload} ->
          Repo.query!("SELECT pg_notify($1, $2)", [
            SalixStore.SessionWorkNotifications.channel(),
            payload
          ])

          payload

        {:error, :invalid} ->
          nil
      end
    end)
  end

  defp indeterminate(nil, reason), do: {:error, {:unavailable, reason}}
  defp indeterminate(pending, _reason), do: {:error, :commit_indeterminate, pending}

  defp checkout_retry_delay_ms(base_ms) when is_integer(base_ms) and base_ms > 0 do
    base_ms + SystemsRuntime.Proc.uniform(base_ms + 1) - 1
  end

  defp apply_pending(pending, encoded) do
    lock_agent(pending.agent_id, pending.runtime_epoch)
    if pending.expected_revision == 0, do: ensure_birth(pending.agent_id, pending.session_id)
    row = session_row(pending.agent_id, pending.session_id, "FOR UPDATE")

    if archive_only_advance?(pending, row) do
      next = row["revision"] + 1
      write_delta(pending, row, next, encoded)
      new_through = row["archived_through"] || 0
      old_through = pending.base_archived_through || 0

      new_archives =
        if new_through > old_through do
          rows(
            "SELECT * FROM salix_session_archives WHERE agent_id = $1 AND session_id = $2 AND first_seq > $3 AND last_seq <= $4 ORDER BY first_seq",
            [pending.agent_id, pending.session_id, old_through, new_through]
          )
        else
          []
        end

      {:rebased, pending, next, new_through, new_archives}
    else
      apply_locked(pending, row, encoded)
    end
  end

  # Archive publication advances the SQL revision and moves bodies of committed
  # records to the archive, and changes nothing else. A frozen owner write whose
  # base is the stored business state (same storage revision) and that adds
  # only records after the archived range still applies as written; refusing
  # it as stale dropped the owner's model response at every publication.
  defp archive_only_advance?(%Pending{command: nil} = pending, row) do
    through = row["archived_through"] || 0

    internal!(row)

    pending.expected_revision > 0 and row["revision"] > pending.expected_revision and
      not is_nil(pending.base_storage_revision) and
      row["storage_revision"] == pending.base_storage_revision and
      pending.delta["kind"] != "create" and
      Enum.all?(pending.delta["records"], &(&1["seq"] > through))
  end

  defp archive_only_advance?(_pending, _row), do: false

  defp apply_locked(pending, row, encoded \\ nil) do
    internal!(row)

    cond do
      row["storage_revision"] == pending.storage_revision ->
        # Archive publication can advance the SQL revision without changing this
        # business storage identity. Confirm the frozen candidate at its own
        # revision; a later write must reload the newer archive projection.
        {:committed, pending, pending.expected_revision + 1}

      row["revision"] != pending.expected_revision ->
        Repo.rollback({:stale_revision, row["revision"]})

      true ->
        next = row["revision"] + 1
        write_delta(pending, row, next, encoded || encode_delta(pending))
        {:committed, pending, next}
    end
  end

  # tla/salix/RpcDeliver.tla PgStageCommit abstracts this holder check.
  # tla/salix/SessionEpochFence.tla maps the captured epoch and Session revision
  # to the stale-writer fence; this ancestor lock also serializes owner changes.
  # Agent KEY SHARE remains held through the Session FOR UPDATE and commit;
  # the SQL epoch check is finer than the model's holder identity.
  defp lock_agent(agent_id, epoch) do
    case Repo.query!(
           "SELECT owner_epoch, config_revision FROM salix_agents WHERE agent_id = $1 FOR KEY SHARE",
           [
             agent_id
           ]
         ).rows do
      [[^epoch, config_revision]] when config_revision > 0 -> :ok
      [[_current, 0]] -> Repo.rollback(:agent_not_found)
      [[current, _config_revision]] -> Repo.rollback({:fenced, current})
      [] -> Repo.rollback(:agent_not_found)
    end
  end

  defp ensure_birth(agent_id, session_id) do
    Repo.query!(
      """
      INSERT INTO salix_sessions (agent_id, session_id, birth_kind, revision)
      VALUES ($1, $2, 'internal', 0) ON CONFLICT (agent_id, session_id) DO NOTHING
      """,
      [agent_id, session_id]
    )
  end

  defp internal!(%{"birth_kind" => "internal", "deleted_at" => nil}), do: :ok
  defp internal!(%{"birth_kind" => "retired"}), do: Repo.rollback(:session_read_only)
  defp internal!(_row), do: Repo.rollback(:not_found)

  # A working revision stays usable over an archive publication made since it
  # was read: the row keeps the base's storage revision, and the frozen write
  # that follows lands over the publication (archive_only_advance?/2).
  defp expect_base(row, %Revision{revision: expected} = base) when is_integer(expected) do
    internal!(row)

    storage = InternalSession.get(base.state, :storage_revision)

    unless row["revision"] == expected or
             (row["revision"] > expected and not is_nil(storage) and
                row["storage_revision"] == storage),
           do: Repo.rollback({:stale_revision, row["revision"]})
  end

  defp expect_base(row, base), do: expect_revision(row, base.revision || 0)

  defp expect_revision(row, expected) do
    internal!(row)
    if row["revision"] != expected, do: Repo.rollback({:stale_revision, row["revision"]})
  end

  defp session_row(agent_id, session_id, lock) do
    case rows(
           "SELECT #{Enum.join(@session_columns, ", ")} FROM salix_sessions WHERE agent_id = $1 AND session_id = $2 #{lock}",
           [agent_id, session_id]
         ) do
      [row] -> row
      [] -> Repo.rollback(:not_found)
    end
  end

  defp snapshot(row) do
    internal!(row)
    if is_nil(row["control_payload"]), do: Repo.rollback(:not_found)
    scope = [row["agent_id"], row["session_id"]]

    context =
      case rows(
             "SELECT payload FROM salix_session_contexts WHERE agent_id = $1 AND session_id = $2 AND context_revision = $3",
             scope ++ [row["context_revision"]]
           ) do
        [%{"payload" => payload}] -> payload
        [] -> Repo.rollback(:session_context_missing)
      end

    inputs = page_all("salix_session_inputs", "queue_id", scope)
    sources = page_all("salix_session_sources", "participant_id", scope)
    records = page_all("salix_session_records", "seq", scope, row["archived_through"] || 0)
    archives = page_all("salix_session_archives", "first_seq", scope, nil, [], @archive_page_size)

    {row, context, inputs, sources, records, archives}
  end

  defp recent_window(row) do
    scope = [row["agent_id"], row["session_id"]]
    compacted = row["compacted_seq"] || 0
    archived = row["archived_through"] || 0

    hot =
      rows(
        "SELECT seq, kind, payload FROM salix_session_records WHERE agent_id = $1 AND session_id = $2 AND seq > $3 AND kind = 'message' ORDER BY seq DESC LIMIT #{@recent_hot_records}",
        scope ++ [max(compacted, archived)]
      )

    spans =
      rows(
        "SELECT * FROM salix_session_archives WHERE agent_id = $1 AND session_id = $2 AND last_seq > $3 AND first_seq <= $4 ORDER BY first_seq DESC LIMIT #{@recent_archive_spans}",
        scope ++ [compacted, archived]
      )

    {hot, spans, compacted}
  end

  defp recent_archived(spans, compacted, picked, limit, pick) do
    Enum.reduce_while(spans, picked, fn span, picked ->
      if length(picked) >= limit do
        {:halt, picked}
      else
        case SalixAgent.InternalSessionArchiveReader.read_descriptors([span]) do
          {:ok, records} ->
            older =
              records
              |> Enum.filter(&(&1.kind == "message" and &1.seq > compacted))
              |> Enum.sort_by(& &1.seq, :desc)
              |> Enum.map(&PGCodec.archived_message/1)
              |> Enum.flat_map(pick)

            {:cont, Enum.take(picked ++ older, limit)}

          {:error, reason} ->
            Logger.warning(
              "session recent messages stopped at an archive read reason=#{inspect(reason)}"
            )

            {:halt, picked}
        end
      end
    end)
  end

  defp archive_row(agent_id, session_id, lock) do
    case rows(
           "SELECT #{@archive_columns} FROM salix_sessions s WHERE s.agent_id=$1 AND s.session_id=$2 #{lock}",
           [agent_id, session_id]
         ) do
      [row] -> row
      [] -> Repo.rollback(:not_found)
    end
  end

  defp hydrate({row, context, inputs, sources, records, archives}) do
    with {:ok, cold} <- PGCodec.hydrate_records(row, records, archives),
         {:ok, state} <- PGCodec.state(row, context, inputs, sources, records, archives, cold) do
      # The revision cursor holds the state; the restored handle is not
      # returned, so release it rather than leave it for a collection.
      cursor = InternalSession.start_revision(state, row["revision"])
      InternalSession.release(state)
      {:ok, revision(cursor)}
    end
  end

  defp page_all(table, key, scope, cursor \\ nil, acc \\ [], page_size \\ @page_size) do
    condition = if is_nil(cursor), do: "", else: "AND #{key} > $3"
    params = if is_nil(cursor), do: scope, else: scope ++ [cursor]

    page =
      rows(
        "SELECT * FROM #{table} WHERE agent_id = $1 AND session_id = $2 #{condition} ORDER BY #{key} LIMIT #{page_size}",
        params
      )

    if length(page) == page_size do
      page_all(table, key, scope, List.last(page)[key], [page | acc], page_size)
    else
      [page | acc] |> Enum.reverse() |> List.flatten()
    end
  end

  # One-time removal of bodies left by the former two-stage publisher.
  # New publications remove their own range in publish_archive/1.
  def cleanup_archived(agent_id, session_id) do
    Repo.transaction(fn ->
      lock_archive_agent(agent_id)
      row = archive_row(agent_id, session_id, "FOR UPDATE")
      internal!(row)
      through = row["archived_through"] || 0

      deleted =
        Repo.query!(
          "WITH batch AS (SELECT seq FROM salix_session_records WHERE agent_id=$1 AND session_id=$2 AND seq<=$3 ORDER BY seq LIMIT #{@page_size}) DELETE FROM salix_session_records r USING batch b WHERE r.agent_id=$1 AND r.session_id=$2 AND r.seq=b.seq",
          [agent_id, session_id, through]
        ).num_rows

      remaining =
        Repo.query!(
          "SELECT 1 FROM salix_session_records WHERE agent_id=$1 AND session_id=$2 AND seq<=$3 LIMIT 1",
          [agent_id, session_id, through]
        ).rows != []

      if not remaining and is_integer(row["archive_target_seq"]) and
           row["archive_target_seq"] <= through do
        Repo.query!(
          "UPDATE salix_sessions SET archive_target_seq=NULL WHERE agent_id=$1 AND session_id=$2",
          [agent_id, session_id]
        )
      end

      %{deleted: deleted, remaining: remaining}
    end)
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error] -> {:error, error}
  end

  defp insert_archives(scope, entries, opts \\ []) do
    columns =
      ~w(agent_id session_id first_seq last_seq object_key encoding record_count message_count uncompressed_bytes source_session byte_offset byte_length)

    rows =
      for entry <- entries do
        scope ++ Enum.map(Enum.drop(columns, 2), &entry[&1])
      end

    SalixStore.PGAuthorityImport.insert_many!("salix_session_archives", columns, rows, opts)
  end

  defp durable_hits(_agent_id, _session_id, []), do: []

  defp durable_hits(agent_id, session_id, keys) do
    keys
    |> Enum.uniq()
    |> Enum.chunk_every(@page_size)
    |> Enum.flat_map(fn page ->
      rows(
        "SELECT dedupe_key FROM salix_session_input_dedupe WHERE agent_id = $1 AND session_id = $2 AND dedupe_key = ANY($3::bytea[])",
        [agent_id, session_id, Enum.map(page, &PGCodec.identity/1)]
      )
      |> Enum.map(&PGCodec.decode(&1["dedupe_key"]))
    end)
  end

  @doc """
  The stored provenance of `source_message_ids` among this Session's
  accepted inputs and the inputs an external runtime is taking
  (`prepare_external_delivery/4`), read by primary key from their dedupe or
  pending rows, without reading the Session: `%{id => provenance}` (`role`, and `origin` for a
  `user` input) for a row that has it, `%{id => nil}` for a row written
  before it was kept or whose origin was too large to keep. An id that names no
  input of the Session is absent.
  """
  @spec load_dedupe_provenance(String.t(), String.t(), [String.t()]) ::
          {:ok, %{String.t() => map() | nil}} | {:error, term()}
  def load_dedupe_provenance(_agent_id, _session_id, []), do: {:ok, %{}}

  def load_dedupe_provenance(agent_id, session_id, source_message_ids)
      when is_binary(agent_id) and is_binary(session_id) and is_list(source_message_ids) do
    keys = source_message_ids |> Enum.uniq() |> Enum.take(@page_size)

    # An input still pending its runtime's ack (`prepare_external_delivery/4`)
    # answers from its pending row; an accepted one from its dedupe row.
    by_key =
      Map.new(keys, &{PGCodec.identity(&1), {&1, :accepted}})
      |> Map.merge(Map.new(keys, &{pending_key(&1), {&1, :pending}}))

    found =
      rows(
        "SELECT dedupe_key, provenance FROM salix_session_input_dedupe WHERE agent_id = $1 AND session_id = $2 AND dedupe_key = ANY($3::bytea[])",
        [agent_id, session_id, Map.keys(by_key)]
      )
      |> Enum.map(&{Map.fetch!(by_key, &1["dedupe_key"]), &1["provenance"]})
      |> Enum.sort_by(fn {{_id, state}, _} -> if state == :accepted, do: 1, else: 0 end)
      |> Map.new(fn {{id, _state}, provenance} -> {id, provenance} end)

    {:ok, found}
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error] -> {:error, error}
  end

  @doc """
  Readies an input an external runtime (CMFT) is about to take, before its
  frame leaves: the Session's row exists (birth only: no state, records,
  archive or segment), and a pending row keeps the input's provenance under
  its own key (`pending_key/1`), so a tool call the frame's token makes finds
  the input's origin at once (`load_dedupe_provenance/3`).

  The pending key never equals an input's dedupe key, so no reader of the
  dedupe key (this release's or an older one's) takes a pending input for a
  duplicate: a refused frame's retry, on CMFT or in the cloud, stages it.
  `epoch` is the agent owner epoch the caller holds; a stale one is refused
  (`{:fenced, current}`) and writes nothing.

  `{:ok, :prepared}`, `{:ok, :duplicate}` when the input was accepted, or
  `{:error, :session_read_only}` for a retired or deleted Session.
  """
  @spec prepare_external_delivery(String.t(), String.t(), map(), non_neg_integer()) ::
          {:ok, :prepared | :duplicate} | {:error, term()}
  def prepare_external_delivery(agent_id, session_id, entry, epoch)
      when is_binary(agent_id) and is_binary(session_id) and is_map(entry) and
             is_integer(epoch) do
    external_transaction(fn ->
      _revision = external_session!(agent_id, session_id, epoch)

      case external_source_id(entry) do
        nil ->
          :prepared

        source_id ->
          if accepted?(agent_id, session_id, source_id) do
            :duplicate
          else
            Repo.query!(
              """
              INSERT INTO salix_session_input_dedupe
                (agent_id, session_id, dedupe_key, queue_id, accepted_revision, provenance)
              VALUES ($1, $2, $3, NULL, NULL, $4)
              ON CONFLICT (agent_id, session_id, dedupe_key) DO UPDATE
                SET provenance = EXCLUDED.provenance
              """,
              [agent_id, session_id, pending_key(source_id), external_provenance(entry)]
            )

            :prepared
          end
      end
    end)
  end

  @doc """
  Accepts an input an external runtime (CMFT) took, in one transaction and
  without the Session's actor: the input's dedupe row is written with its
  provenance (its pending row goes), and the conversation source frontier
  the input carries (`conversation_source`) moves to it. The first accepted
  input stores the Session once, empty (`seed_external_shell/3`), so every
  reader of a stored Session finds them; later ones write no Session state,
  and none writes a record, archive or segment. A frontier never moves back. `epoch` is the agent
  owner epoch the caller holds; a stale one is refused (`{:fenced,
  current}`) and writes nothing.

  `{:ok, :committed}`, `{:ok, :duplicate}` when the input was accepted before
  (its frontier still moves), or `{:error, :session_read_only}` for a retired
  or deleted Session.
  """
  @spec commit_external_delivery(String.t(), String.t(), map(), non_neg_integer()) ::
          {:ok, :committed | :duplicate} | {:error, term()}
  def commit_external_delivery(agent_id, session_id, entry, epoch)
      when is_binary(agent_id) and is_binary(session_id) and is_map(entry) and
             is_integer(epoch) do
    case accept_external(agent_id, session_id, entry, epoch) do
      {:error, :needs_shell} ->
        with :ok <- seed_external_shell(agent_id, session_id, epoch) do
          case accept_external(agent_id, session_id, entry, epoch) do
            {:error, :needs_shell} -> {:error, {:unavailable, :session_shell}}
            result -> result
          end
        end

      result ->
        result
    end
  end

  defp accept_external(agent_id, session_id, entry, epoch) do
    external_transaction(fn ->
      revision = external_session!(agent_id, session_id, epoch, :stored)

      result =
        case external_source_id(entry) do
          nil ->
            :committed

          source_id ->
            %{num_rows: rows} =
              Repo.query!(
                """
                INSERT INTO salix_session_input_dedupe
                  (agent_id, session_id, dedupe_key, queue_id, accepted_revision, provenance)
                VALUES ($1, $2, $3, NULL, $4, $5)
                ON CONFLICT (agent_id, session_id, dedupe_key) DO NOTHING
                """,
                [
                  agent_id,
                  session_id,
                  PGCodec.identity(source_id),
                  revision,
                  external_provenance(entry)
                ]
              )

            Repo.query!(
              "DELETE FROM salix_session_input_dedupe WHERE agent_id = $1 AND session_id = $2 AND dedupe_key = $3",
              [agent_id, session_id, pending_key(source_id)]
            )

            if rows == 1, do: :committed, else: :duplicate
        end

      advance_external_source(agent_id, session_id, entry)
      result
    end)
  end

  @doc """
  The Session's conversation source frontiers, by participant id, read from
  `salix_session_sources` alone (no Session row or record): what the
  Session took from each Conversation, whether its own owner or an external
  runtime took it.
  """
  @spec load_session_sources(String.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def load_session_sources(agent_id, session_id)
      when is_binary(agent_id) and is_binary(session_id) do
    {:ok,
     rows(
       "SELECT participant_id, conversation_id, generation, start_seq, seq, last_rejection FROM salix_session_sources WHERE agent_id = $1 AND session_id = $2",
       [agent_id, session_id]
     )
     |> Map.new(&PGCodec.source_row/1)}
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error] -> {:error, error}
  end

  defp external_transaction(fun) do
    case Repo.transaction(fun) do
      {:ok, result} -> {:ok, result}
      {:error, reason} -> {:error, reason}
    end
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error] -> {:error, error}
  end

  # The agent held FOR KEY SHARE at the caller's owner epoch (`lock_agent/2`, as
  # every Session write), then the Session's row, born when missing (as
  # `ensure_birth/2` births it for the Session's owner) and held FOR SHARE
  # against a concurrent retirement: its revision, or a rollback for a
  # stale owner or a Session that takes no input.
  #
  # An accepted input needs the Session stored (`:stored`): the first one
  # rolls back with `:needs_shell`, and its caller seeds the shell first.
  defp external_session!(agent_id, session_id, epoch, need \\ :row) do
    lock_agent(agent_id, epoch)
    ensure_birth(agent_id, session_id)

    case rows(
           "SELECT birth_kind, deleted_at, revision, control_payload IS NOT NULL AS stored FROM salix_sessions WHERE agent_id = $1 AND session_id = $2 FOR SHARE",
           [agent_id, session_id]
         ) do
      [%{"birth_kind" => "internal", "deleted_at" => nil, "stored" => false}]
      when need == :stored ->
        Repo.rollback(:needs_shell)

      [%{"birth_kind" => "internal", "deleted_at" => nil, "revision" => revision}] ->
        revision

      _ ->
        Repo.rollback(:session_read_only)
    end
  end

  # A Session an external runtime feeds is stored once, empty, when it accepts
  # its first input: the state a fresh Session has (no message, record, input
  # or archive) and the frontiers already kept, written as any Session's
  # creation is. Every reader of a stored Session, this release's or an older
  # one's, then reads its frontiers and accepted inputs. Its revision never
  # moves while only the external runtime feeds it. A concurrent first input
  # that stored it first leaves nothing to do.
  defp seed_external_shell(agent_id, session_id, epoch) do
    with {:ok, sources} <- load_session_sources(agent_id, session_id) do
      attrs = if sources == %{}, do: %{}, else: %{"conversation_sources" => sources}

      case settle_shell(create(agent_id, session_id, epoch, attrs), 5) do
        {:ok, %Revision{} = version} ->
          InternalSession.release(version.cursor)
          :ok

        {:error, {:stale_revision, _}} ->
          :ok

        {:error, _} = error ->
          error
      end
    end
  end

  defp settle_shell({:error, :commit_indeterminate, pending}, left) when left > 0,
    do: settle_shell(settle(pending), left - 1)

  defp settle_shell({:error, :commit_indeterminate, _pending}, _left),
    do: {:error, {:unavailable, :commit_indeterminate}}

  defp settle_shell(result, _left), do: result

  # The key a pending input's row is kept under: an Erlang tuple's encoding,
  # which no input's dedupe key (an encoded string, `PGCodec.identity/1`)
  # ever equals.
  defp pending_key(source_id), do: PGCodec.identity({:cmft_pending, source_id})

  defp accepted?(agent_id, session_id, source_id) do
    rows(
      "SELECT 1 FROM salix_session_input_dedupe WHERE agent_id = $1 AND session_id = $2 AND dedupe_key = $3",
      [agent_id, session_id, PGCodec.identity(source_id)]
    ) != []
  end

  defp external_source_id(entry) do
    case Map.get(entry, :source_message_id) || Map.get(entry, "source_message_id") do
      id when is_binary(id) and id != "" -> id
      _ -> nil
    end
  end

  defp external_provenance(entry) do
    with %{} = payload <- Map.get(entry, :payload) || Map.get(entry, "payload"),
         {:ok, provenance} <- provenance_of(payload) do
      provenance
    else
      _ -> nil
    end
  rescue
    _ -> nil
  end

  # The frontier moves forward only, or to another Conversation binding. A
  # rejection the source records stays until the next one replaces it.
  defp advance_external_source(agent_id, session_id, entry) do
    case Map.get(entry, :conversation_source) || Map.get(entry, "conversation_source") do
      %{} = source ->
        participant = source["participant_id"] || source[:participant_id]
        rejection? = Map.has_key?(source, "last_rejection")

        if is_binary(participant) do
          Repo.query!(
            """
            INSERT INTO salix_session_sources
              (agent_id, session_id, participant_id, conversation_id, generation, start_seq, seq, last_rejection)
            VALUES ($1, $2, $3, $4, $5, $6, $7, $8)
            ON CONFLICT (agent_id, session_id, participant_id) DO UPDATE
              SET conversation_id = EXCLUDED.conversation_id,
                  generation = EXCLUDED.generation,
                  start_seq = EXCLUDED.start_seq,
                  seq = EXCLUDED.seq,
                  last_rejection = CASE WHEN $9 THEN EXCLUDED.last_rejection
                                        ELSE salix_session_sources.last_rejection END
              WHERE salix_session_sources.conversation_id <> EXCLUDED.conversation_id
                 OR salix_session_sources.seq < EXCLUDED.seq
            """,
            [
              agent_id,
              session_id,
              participant,
              source["conversation_id"] || source[:conversation_id],
              source["generation"] || source[:generation] || session_id,
              source["start_seq"] || source[:start_seq] || 0,
              source["seq"] || source[:seq],
              PGCodec.identity(source["last_rejection"]),
              rejection?
            ]
          )
        end

      _ ->
        :ok
    end
  end

  # What a dedupe row keeps of the input it accepted: its role and, for a
  # `user` input (a person's or an agent's message, the only role the
  # Session gives an origin), its trusted origin, whole, as JSON, at most
  # 256 KiB (a Slack message's 40,000 characters fit whole). A longer one
  # keeps its `source_text` cut to its first 4 KiB, so
  # its identity and reply place survive. Any other queued item, and an
  # origin that does not encode or still does not fit, keeps none (NULL): a
  # reader falls back to the Session.
  @max_provenance_bytes 256 * 1024

  defp input_provenance(items) do
    items
    |> List.wrap()
    |> Enum.reduce(%{}, fn item, acc ->
      with queue_id when is_integer(queue_id) <- field(item, "queue_id"),
           "user_message" <- to_string(field(item, "kind")),
           %{} = payload <- field(item, "payload"),
           {:ok, provenance} <- provenance_of(payload) do
        Map.put(acc, queue_id, provenance)
      else
        _ -> acc
      end
    end)
  rescue
    _ -> %{}
  end

  defp provenance_of(payload) do
    role = to_string(field(payload, "role") || "user")

    provenance =
      case field(payload, "trusted_origin") do
        %{} = origin when role == "user" and map_size(origin) > 0 ->
          %{"role" => role, "origin" => origin}

        _ ->
          %{"role" => role}
      end

    # A long message keeps its origin, with its text cut.
    [provenance, compact(provenance)]
    |> Enum.find_value(:none, fn candidate ->
      with {:ok, encoded} <- Jason.encode(candidate),
           true <- byte_size(encoded) <= @max_provenance_bytes do
        {:ok, Jason.decode!(encoded)}
      else
        _ -> nil
      end
    end)
  end

  defp compact(%{"origin" => origin} = provenance),
    do: %{provenance | "origin" => SalixAgent.ExternalToolCall.compact_origin(origin, 4_096)}

  defp compact(provenance), do: provenance

  defp field(map, key) when is_map(map),
    do: Map.get(map, key) || Map.get(map, String.to_existing_atom(key))

  defp field(_map, _key), do: nil

  defp with_hits(version, hits) do
    version.cursor |> InternalSession.add_input_hits(hits) |> revision()
  end

  # The ledger supersedes a retired reply obligation map: once it is stored,
  # the old key goes, so a later reload never converts again.
  defp control_payload(control, put) do
    merged = Map.merge(control, put)

    if Map.has_key?(merged, "activation_sources"),
      do: Map.delete(merged, PGCodec.retired_ledger()),
      else: merged
  end

  # Pre-encodes all revision-independent payloads and row shapes before acquiring
  # a Postgres connection or row lock, shortening `pg_tx` connection hold time.
  @doc false
  def encode_delta(pending) do
    scope = [pending.agent_id, pending.session_id]
    delta = pending.delta

    records =
      for record <- Enum.sort_by(delta["records"], & &1["seq"]) do
        scope ++
          [
            record["seq"],
            record["kind"],
            PGCodec.identity(record["record_id"]),
            PGCodec.encode(record["payload"])
          ]
      end

    inputs =
      for item <- Enum.sort_by(delta["inputs_put"], & &1["queue_id"]) do
        {id, kind, dedupe, payload} = PGCodec.input(item)
        {id, kind, dedupe, payload}
      end

    dedupe =
      if delta["dedupe_add"] == [] do
        []
      else
        provenance = input_provenance(delta["inputs_put"])

        delta["dedupe_add"]
        |> Enum.map(fn {key, queue_id} ->
          {PGCodec.identity(key), queue_id, Map.get(provenance, queue_id)}
        end)
        |> Enum.sort_by(&elem(&1, 0))
      end

    sources =
      for {participant_id, source} <- Enum.sort(delta["sources_put"]) do
        scope ++
          [
            participant_id,
            source["conversation_id"],
            source["generation"],
            source["start_seq"] || 0,
            source["seq"],
            PGCodec.identity(source["last_rejection"])
          ]
      end

    archives =
      if delta["kind"] == "create" and delta["archives_add"] != [] do
        refs = archive_refs(pending)

        Enum.map(delta["archives_add"], fn [first, _, _, _] ->
          Map.fetch!(refs, first)
        end)
      else
        []
      end

    context_payload =
      if delta["context"], do: PGCodec.encode(delta["context"]), else: nil

    base_patch =
      delta["columns"]
      |> Map.update("created_at", nil, &PGCodec.timestamp/1)
      |> Map.update("last_activity_at", nil, &PGCodec.timestamp/1)
      |> Enum.reject(fn {key, _} ->
        key in ~w(created_at last_activity_at) and not Map.has_key?(delta["columns"], key)
      end)
      |> Map.new()
      |> Map.merge(%{
        "storage_revision" => pending.storage_revision,
        "runtime_epoch" => pending.runtime_epoch,
        "work_reasons" => delta["work_reasons"],
        "next_run_at" => PGCodec.timestamp_ms(delta["next_run_at_ms"]),
        "dispatch_after" => nil
      })
      |> Map.merge(Map.take(delta, ["archive_target_seq"]))

    %{
      records: records,
      inputs: inputs,
      dedupe: dedupe,
      inputs_remove: delta["inputs_remove"],
      sources: sources,
      archives: archives,
      context_payload: context_payload,
      base_patch: base_patch
    }
  end

  defp write_delta(pending, previous, revision, encoded, opts \\ []) do
    scope = [pending.agent_id, pending.session_id]
    delta = pending.delta

    if delta["kind"] != "create" and
         (delta["archives_add"] != [] or Map.has_key?(delta["columns"], "archived_through")),
       do: Repo.rollback(:archive_publication_required)

    if encoded.records != [] do
      SalixStore.PGAuthorityImport.insert_many!(
        "salix_session_records",
        ~w(agent_id session_id seq kind record_id payload),
        encoded.records,
        opts
      )
    end

    if encoded.inputs != [] do
      inputs =
        for {id, kind, dedupe, payload} <- encoded.inputs do
          scope ++ [id, kind, dedupe, payload, revision]
        end

      SalixStore.PGAuthorityImport.insert_many!(
        "salix_session_inputs",
        ~w(agent_id session_id queue_id kind dedupe_key payload accepted_revision),
        inputs,
        Keyword.put(opts, :conflict, {:update, ~w(agent_id session_id queue_id), ~w(payload)})
      )
    end

    if encoded.dedupe != [] do
      dedupe =
        for {encoded_key, queue_id, prov} <- encoded.dedupe do
          scope ++ [encoded_key, queue_id, revision, prov]
        end

      SalixStore.PGAuthorityImport.insert_many!(
        "salix_session_input_dedupe",
        ~w(agent_id session_id dedupe_key queue_id accepted_revision provenance),
        dedupe,
        Keyword.put(opts, :conflict, {:nothing, ~w(agent_id session_id dedupe_key)})
      )
    end

    if encoded.inputs_remove != [] do
      Repo.query!(
        "DELETE FROM salix_session_inputs WHERE agent_id = $1 AND session_id = $2 AND queue_id = ANY($3::bigint[])",
        scope ++ [encoded.inputs_remove]
      )
    end

    if encoded.sources != [] do
      SalixStore.PGAuthorityImport.insert_many!(
        "salix_session_sources",
        ~w(agent_id session_id participant_id conversation_id generation start_seq seq last_rejection),
        encoded.sources,
        Keyword.put(
          opts,
          :conflict,
          {:update, ~w(agent_id session_id participant_id),
           ~w(conversation_id generation start_seq seq last_rejection)}
        )
      )
    end

    if encoded.archives != [] do
      insert_archives(scope, encoded.archives, opts)
    end

    context_revision =
      if encoded.context_payload do
        next = (previous["context_revision"] || 0) + 1

        Repo.query!(
          "INSERT INTO salix_session_contexts (agent_id, session_id, context_revision, payload) VALUES ($1, $2, $3, $4)",
          scope ++ [next, encoded.context_payload]
        )

        maybe_sync_standing_memory_clear_seq!(scope, delta["context"], delta["columns"])

        next
      else
        previous["context_revision"]
      end

    patch =
      if delta["control_put"] == %{} do
        encoded.base_patch
      else
        control =
          if previous["control_payload"],
            do: PGCodec.decode(previous["control_payload"]),
            else: %{}

        Map.put(
          encoded.base_patch,
          "control_payload",
          PGCodec.encode(control_payload(control, delta["control_put"]))
        )
      end

    patch =
      Map.merge(patch, %{
        "revision" => revision,
        "context_revision" => context_revision
      })

    ordered = Enum.sort(patch)

    assignments =
      ordered
      |> Enum.with_index(3)
      |> Enum.map_join(", ", fn {{key, _}, index} -> "#{key} = $#{index}" end)

    Repo.query!(
      "UPDATE salix_sessions SET #{assignments} WHERE agent_id = $1 AND session_id = $2",
      scope ++ Enum.map(ordered, &elem(&1, 1))
    )

    last_seq = delta["columns"]["last_seq"] || previous["last_seq"] || 0

    if last_seq > 0 and (delta["kind"] == "create" or delta["records"] != []) do
      Repo.query!(
        """
        INSERT INTO agent_session_history_states (agent_id, session_id, target_seq)
        VALUES ($1, $2, $3) ON CONFLICT (agent_id, session_id)
        DO UPDATE SET target_seq = GREATEST(agent_session_history_states.target_seq, EXCLUDED.target_seq)
        """,
        scope ++ [last_seq]
      )
    end
  end

  defp maybe_sync_standing_memory_clear_seq!([agent_id, session_id], context, columns)
       when is_binary(agent_id) and is_binary(session_id) and is_map(context) do
    compacted_seq =
      case Map.get(columns || %{}, "compacted_seq") do
        n when is_integer(n) and n > 0 -> n
        _ -> 0
      end

    clear_seq = recover_clear_seq(context, compacted_seq)

    if is_integer(clear_seq) and clear_seq > 0 do
      group_id =
        try do
          SalixStore.Ids.group_id_from_agent!(agent_id)
        rescue
          _ -> nil
        end

      if is_binary(group_id) and group_id != "" do
        SalixStore.CondensedWorkspaces.advance_standing_clear_floor_in_tx!(
          group_id,
          agent_id,
          session_id,
          clear_seq
        )
      end
    end

    :ok
  end

  defp maybe_sync_standing_memory_clear_seq!(_scope, _context, _columns), do: :ok

  defp archive_refs(%Import{archive_refs: refs}), do: refs
  defp archive_refs(%Pending{archive_refs: refs}) when is_map(refs), do: refs

  defp archive_refs(pending) do
    InternalSession.get(pending.candidate.state, :archive_refs) || %{}
  end

  defp archive_entries(refs) do
    refs
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map(fn {_first, row} ->
      Enum.map(~w(first_seq last_seq message_count uncompressed_bytes), &Map.fetch!(row, &1))
    end)
  end

  defp finish(%Pending{command: nil} = pending, version) do
    {:ok,
     pending.candidate.cursor
     |> InternalSession.commit_revision_delta(version)
     |> revision()}
  end

  defp finish(%Pending{command: command}, version),
    do: finish_command(command, version)

  defp finish_command(command, version) do
    {command, {:committed}} =
      InternalSession.command_step(command, :pg_committed, version)

    {:ok, command}
  end

  defp rebase_archive_commit(%Pending{command: nil} = pending, version, new_through, new_archives)
       when is_integer(new_through) and is_list(new_archives) and new_archives != [] do
    old_through = pending.base_archived_through || 0
    delta = pending.delta

    if not Map.has_key?(delta["columns"], "archived_through") and
         delta["archives_add"] == [] and
         Enum.all?(new_archives, &(&1["encoding"] != "jsonl")) and
         contiguous_archive_spans?(new_archives, old_through + 1, new_through) do
      added_catalog =
        Enum.map(new_archives, fn archive ->
          [
            archive["first_seq"],
            archive["last_seq"],
            archive["message_count"],
            archive["uncompressed_bytes"]
          ]
        end)

      added_refs = Map.new(new_archives, &{&1["first_seq"], &1})

      case InternalSession.rebase_archive_commit(
             pending.candidate.cursor,
             version,
             old_through,
             new_through,
             added_catalog,
             added_refs
           ) do
        {:ok, committed} ->
          Salix.Telemetry.emit_session_store_archive_rebase(:incremental)
          {:ok, revision(committed)}

        :fallback ->
          Salix.Telemetry.emit_session_store_archive_rebase(:fallback)
          read(pending.agent_id, pending.session_id)
      end
    else
      Salix.Telemetry.emit_session_store_archive_rebase(:fallback)
      read(pending.agent_id, pending.session_id)
    end
  end

  defp rebase_archive_commit(pending, _version, _new_through, _new_archives) do
    Salix.Telemetry.emit_session_store_archive_rebase(:fallback)
    read(pending.agent_id, pending.session_id)
  end

  defp contiguous_archive_spans?(spans, expected_first, target_last)
       when is_integer(expected_first) and is_integer(target_last) and
              expected_first <= target_last do
    final =
      Enum.reduce_while(spans, expected_first, fn span, next ->
        first = span["first_seq"]
        last = span["last_seq"]

        if is_integer(first) and is_integer(last) and first == next and last >= first do
          {:cont, last + 1}
        else
          {:halt, :invalid}
        end
      end)

    final == target_last + 1
  end

  defp contiguous_archive_spans?(_spans, _expected_first, _target_last), do: false

  defp complete_input({:ok, {:verified_kernel, 1, :command_driver, _} = command}),
    do: command |> InternalSession.command_step(:next, nil) |> finish_input()

  defp complete_input(result), do: result

  defp finish_input({command, {:effect, {:notify, "input_accepted", events}}}) do
    state = command |> InternalSession.command_revision() |> revision()

    SalixAgent.RouterRequestMonitor.enqueued(
      InternalSession.agent_id(state.state),
      InternalSession.session_id(state.state),
      events
    )

    command |> InternalSession.command_step(:effect_result, :ok) |> finish_input()
  end

  defp finish_input({command, {:return, result, _checkpoint}}),
    do: {result, command |> InternalSession.command_revision() |> revision()}

  defp revision(cursor) do
    {state, etag, pending?} = InternalSession.revision_view(cursor)
    %Revision{cursor: cursor, state: state, revision: etag, pending: if(pending?, do: cursor)}
  end

  defp activity_revision(version) do
    baseline = baseline_view(version.cursor)

    step(:activity, fn ->
      InternalSession.query(
        baseline,
        :activity_revision,
        {InternalSession.monitored_activity_signature(version.state),
         SessionStorageRevision.new()}
      )
    end)
  end

  defp stamp(storage_revision, epoch, activity),
    do: %{
      "type" => "session_stamp",
      "storage_revision" => storage_revision,
      "activity_revision" => activity,
      "runtime_epoch" => epoch,
      "runtime_node" => to_string(SystemsRuntime.Proc.node())
    }

  defp rows(sql, params) do
    %{columns: columns, rows: rows} = Repo.query!(sql, params)
    Enum.map(rows, &Map.new(Enum.zip(columns, &1)))
  end
end
