defmodule SalixStore.IMChatPresence do
  @moduledoc """
  PostgreSQL storage for the disposable IM chat presence projection.

  A lease uses the installation generation, pass start and expiry as its fence.
  A complete pass publishes all rows and its completion time in one transaction.
  """

  alias SalixStore.Repo

  def register(scope, completeness, now), do: register(scope, completeness, now, true)

  defp register(scope, completeness, now, update_completeness?) do
    Repo.query(
      """
      WITH registered AS (
      INSERT INTO im_chat_presence_connects AS c
        (tenant_id, group_id, provider, connect_id, installation_generation,
         completeness, due_at, inserted_at, updated_at)
      VALUES ($1, $2, $3, $4, $5, $6, $7, $7, $7)
      ON CONFLICT (connect_id) DO UPDATE
      SET installation_generation = EXCLUDED.installation_generation,
          completeness = EXCLUDED.completeness, due_at = EXCLUDED.due_at,
          leased_until = NULL, cursor = NULL, pass_started_at = NULL,
          last_complete_at = NULL, last_complete_started_at = NULL, last_error = NULL,
          config_version = 0, org_boundary_trusted = NULL,
          updated_at = EXCLUDED.updated_at
      WHERE c.tenant_id = EXCLUDED.tenant_id AND c.group_id = EXCLUDED.group_id
        AND c.provider = EXCLUDED.provider
        AND (c.installation_generation COLLATE "C" < EXCLUDED.installation_generation
             OR ($8 AND c.installation_generation = EXCLUDED.installation_generation
                 AND c.completeness <> EXCLUDED.completeness))
      RETURNING tenant_id, connect_id, installation_generation
      ),
      current_generation AS (
        SELECT tenant_id, connect_id, installation_generation FROM registered
        UNION
        SELECT tenant_id, connect_id, installation_generation FROM im_chat_presence_connects
        WHERE tenant_id = $1 AND group_id = $2 AND provider = $3 AND connect_id = $4
          AND installation_generation = $5
      )
      DELETE FROM im_chat_presence p USING current_generation r
      WHERE p.tenant_id = r.tenant_id AND p.connect_id = r.connect_id
        AND p.installation_generation COLLATE "C" < r.installation_generation
      """,
      scope_params(scope) ++ [completeness, now, update_completeness?]
    )
    |> write_result()
  end

  @doc "Marks a canonical Connect change for readers on every Salix node."
  def touch_installation(scope, completeness, now) do
    with :ok <- register(scope, completeness, now, false) do
      Repo.query(
        """
        UPDATE im_chat_presence_connects
        SET updated_at = GREATEST($6, updated_at + interval '1 microsecond')
        WHERE tenant_id = $1 AND group_id = $2 AND provider = $3 AND connect_id = $4
          AND installation_generation = $5
        """,
        scope_params(scope) ++ [now]
      )
      |> write_result()
    end
  end

  @doc "Reads the committed projection versions for the authorized groups in one query."
  def installation_versions(_tenant, []), do: {:ok, %{}}

  def installation_versions(tenant, groups) do
    # Every installation participates. A group-wide maximum could hide a change to
    # a different installation, for example when claims on two nodes use different wall clocks.
    case Repo.query(
           """
           SELECT group_id,
                  jsonb_agg(jsonb_build_array(connect_id, xmin::text, updated_at, config_version)
                            ORDER BY connect_id)
           FROM im_chat_presence_connects
           WHERE tenant_id = $1 AND group_id = ANY($2::text[])
           GROUP BY group_id
           """,
           [tenant, groups],
           timeout: 250
         ) do
      {:ok, %{rows: rows}} -> {:ok, Map.new(rows, fn [group, version] -> {group, version} end)}
      {:error, _} = error -> error
    end
  end

  @doc false
  def list_installations(cursor, limit) do
    case Repo.query(
           """
           SELECT tenant_id, group_id, provider, connect_id, installation_generation, updated_at
           FROM im_chat_presence_connects
           WHERE connect_id > $1
           ORDER BY connect_id
           LIMIT $2
           """,
           [cursor || "", limit]
         ) do
      {:ok, %{rows: rows, columns: columns}} ->
        {:ok, Enum.map(rows, &Map.new(Enum.zip(columns, &1)))}

      {:error, _} = error ->
        error
    end
  end

  @doc false
  def retire(installation) do
    Repo.query(
      """
      WITH retired AS (
        DELETE FROM im_chat_presence_connects
        WHERE tenant_id = $1 AND group_id = $2 AND provider = $3 AND connect_id = $4
          AND installation_generation = $5 AND updated_at = $6
        RETURNING connect_id
      )
      DELETE FROM im_chat_presence p USING retired r
      WHERE p.tenant_id = $1 AND p.connect_id = r.connect_id
        AND p.installation_generation COLLATE "C" <= $5
      """,
      scope_params(installation) ++ [installation["updated_at"]]
    )
    |> write_result()
  end

  def claim_due(now, leased_until) do
    case Repo.query(
           """
           UPDATE im_chat_presence_connects
           SET leased_until = $2, pass_started_at = $1, cursor = NULL, updated_at = $1
           WHERE connect_id = (
             SELECT connect_id FROM im_chat_presence_connects
             WHERE due_at <= $1 AND (leased_until IS NULL OR leased_until <= $1)
               AND completeness = 'complete'
             ORDER BY due_at, connect_id
             LIMIT 1
             FOR UPDATE SKIP LOCKED
           )
           RETURNING tenant_id, group_id, provider, connect_id, installation_generation,
                     pass_started_at, leased_until
           """,
           [now, leased_until]
         ) do
      {:ok, %{rows: [row], columns: columns}} ->
        {:ok, Map.new(Enum.zip(columns, row))}

      {:ok, %{rows: []}} ->
        :empty

      {:error, _} = error ->
        error
    end
  end

  def event(scope, completeness, chat, present, event_ts, now, refresh? \\ true) do
    Repo.transaction(fn ->
      with :ok <- register(scope, completeness, now, false),
           {:ok, %{num_rows: written}} <- write_event(scope, chat, present, event_ts, now),
           :ok <- refresh_after_event(scope, completeness, present and refresh?, written, now) do
        :ok
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
    |> transaction_result()
  end

  defp write_event(scope, chat, present, event_ts, now) do
    Repo.query(
      """
      WITH current_connect AS MATERIALIZED (
        SELECT last_complete_started_at
        FROM im_chat_presence_connects
        WHERE connect_id = $4 AND tenant_id = $1 AND group_id = $2 AND provider = $3
          AND installation_generation = $5
          AND ($15::integer IS NULL OR config_version <= $15)
        FOR UPDATE
      )
      INSERT INTO im_chat_presence AS p
        (tenant_id, group_id, provider, connect_id, installation_generation,
         chat_id, dedupe_key, dedupe_scope, name, observed_boundary, boundary_basis,
         present, left_at, observed_at, last_event_ts, last_event_sequence, inserted_at, updated_at)
      SELECT $1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12,
             CASE WHEN $12 THEN NULL ELSE $14::timestamp END,
             CASE WHEN $3 = 'wecom' THEN LEAST($14, to_timestamp($13::bigint / 1e6) AT TIME ZONE 'UTC')
                  ELSE $14 END,
             $13::bigint, $16::bigint, $14, $14
      FROM current_connect
      WHERE last_complete_started_at IS NULL
         OR extract(epoch FROM last_complete_started_at) * 1000000 <= $13::bigint
      ON CONFLICT (tenant_id, connect_id, installation_generation, chat_id) DO UPDATE
      SET dedupe_key = CASE WHEN EXCLUDED.present THEN EXCLUDED.dedupe_key ELSE p.dedupe_key END,
          dedupe_scope = CASE WHEN EXCLUDED.present THEN EXCLUDED.dedupe_scope ELSE p.dedupe_scope END,
          name = COALESCE(EXCLUDED.name, p.name), dashboard_name = NULL, dashboard_name_verified_at = NULL,
          observed_boundary = EXCLUDED.observed_boundary, boundary_basis = EXCLUDED.boundary_basis,
          present = EXCLUDED.present, left_at = EXCLUDED.left_at, observed_at = EXCLUDED.observed_at,
          verified_at = NULL, last_event_ts = EXCLUDED.last_event_ts,
          last_event_sequence = EXCLUDED.last_event_sequence,
          revision = p.revision + 1, updated_at = EXCLUDED.updated_at
      WHERE p.boundary_basis <> 'chat_id_migrated'
        AND (p.last_event_ts IS NULL
             OR (p.last_event_ts, COALESCE(p.last_event_sequence, 0)) <
                (EXCLUDED.last_event_ts, COALESCE(EXCLUDED.last_event_sequence, 0))
             OR (p.last_event_sequence IS NULL AND EXCLUDED.last_event_sequence IS NULL
                 AND p.last_event_ts = EXCLUDED.last_event_ts AND p.present AND NOT EXCLUDED.present))
      """,
      scope_params(scope) ++
        Enum.map(
          ~w(chat_id dedupe_key dedupe_scope name observed_boundary boundary_basis),
          &chat[&1]
        ) ++
        [present, event_ts, now, scope["config_version"], scope["event_sequence"]]
    )
  end

  defp refresh_after_event(scope, "complete", true, 1, now),
    do: request_refresh(scope, now)

  defp refresh_after_event(_scope, _completeness, _present, _written, _now), do: :ok

  @doc "Clears the public Slack name and fences snapshots that started before the privacy event."
  def redact_dashboard_name(scope, chat, event_ts, now) do
    Repo.transaction(fn ->
      with :ok <- write_dashboard_name_redaction(scope, chat, event_ts, now),
           :ok <- request_refresh(scope, now, true) do
        :ok
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
    |> transaction_result()
  end

  defp write_dashboard_name_redaction(scope, chat, event_ts, now) do
    Repo.query(
      """
      WITH current_connect AS MATERIALIZED (
        SELECT connect_id
        FROM im_chat_presence_connects
        WHERE tenant_id = $1 AND group_id = $2 AND provider = $3
          AND connect_id = $4 AND installation_generation = $5
        FOR UPDATE
      )
      INSERT INTO im_chat_presence AS p
        (tenant_id, group_id, provider, connect_id, installation_generation,
         chat_id, dedupe_key, dedupe_scope, observed_boundary, boundary_basis,
         present, observed_at, last_event_ts, inserted_at, updated_at)
      SELECT $1, $2, $3, $4, $5, $6, $7, $8, 'unknown', 'audit_pending',
             false, $10, $9, $10, $10
      FROM current_connect
      ON CONFLICT (tenant_id, connect_id, installation_generation, chat_id) DO UPDATE
      SET dashboard_name = NULL, dashboard_name_verified_at = NULL,
          last_event_ts = GREATEST(p.last_event_ts, EXCLUDED.last_event_ts),
          last_event_sequence = CASE WHEN p.last_event_ts > EXCLUDED.last_event_ts
                                THEN p.last_event_sequence END,
          updated_at = EXCLUDED.updated_at, revision = p.revision + 1
      """,
      scope_params(scope) ++
        [chat["chat_id"], chat["dedupe_key"], chat["dedupe_scope"], event_ts, now]
    )
    |> write_result()
  end

  def request_refresh(scope, now, invalidate_snapshot? \\ false) do
    due = NaiveDateTime.add(now, 5, :second)

    Repo.query(
      """
      UPDATE im_chat_presence_connects
      SET due_at = CASE
            WHEN $8 THEN $7
            WHEN leased_until > $6 AND due_at <= pass_started_at
            THEN GREATEST($7, pass_started_at + interval '1 microsecond')
            ELSE LEAST(due_at, $7) END,
          leased_until = CASE WHEN $8 THEN NULL ELSE leased_until END,
          cursor = CASE WHEN $8 THEN NULL ELSE cursor END,
          pass_started_at = CASE WHEN $8 THEN NULL ELSE pass_started_at END,
          last_complete_at = CASE WHEN $8 THEN NULL ELSE last_complete_at END,
          updated_at = $6
      WHERE tenant_id = $1 AND group_id = $2 AND provider = $3 AND connect_id = $4
        AND installation_generation = $5 AND completeness = 'complete'
      """,
      scope_params(scope) ++ [now, due, invalidate_snapshot?]
    )
    |> write_result()
  end

  def record_member_placement(scope, chat_id, boundary, basis, event_ts, now) do
    result =
      Repo.query(
        """
        WITH installation AS MATERIALIZED (
          SELECT connect_id FROM im_chat_presence_connects
          WHERE tenant_id = $1 AND group_id = $2 AND provider = $3 AND connect_id = $4
            AND installation_generation = $5
          FOR UPDATE
        ),
        changed AS (
          UPDATE im_chat_presence p
          SET observed_boundary = CASE
                WHEN p.observed_boundary = 'external' OR $7 = 'external' THEN 'external'
                ELSE 'unknown'
              END,
              boundary_basis = CASE
                WHEN p.observed_boundary = 'external' THEN p.boundary_basis
                WHEN $7 = 'external' OR p.observed_boundary = 'internal' THEN $8
                ELSE p.boundary_basis
              END,
              last_event_ts = $9, updated_at = $10, revision = revision + 1
          FROM installation i
          WHERE p.tenant_id = $1 AND p.connect_id = i.connect_id
            AND p.installation_generation = $5 AND p.chat_id = $6 AND p.present
            AND (p.last_event_ts IS NULL OR p.last_event_ts < $9)
          RETURNING 1
        )
        SELECT EXISTS (SELECT FROM changed) OR EXISTS (
          SELECT FROM im_chat_presence
          WHERE tenant_id = $1 AND connect_id = $4 AND installation_generation = $5 AND chat_id = $6
        )
        """,
        scope_params(scope) ++ [chat_id, boundary, basis, event_ts, now]
      )

    case result do
      {:ok, %{rows: [[true]]}} -> :ok
      {:ok, %{rows: [[false]]}} -> :missing
      {:error, _} = error -> error
    end
  end

  @doc "Moves a chat to its provider's new identity and fences old-ID replay."
  def migrate_chat(scope, completeness, old_id, chat, event_ts, now) do
    Repo.transaction(fn ->
      with :ok <- register(scope, completeness, now, false),
           {:ok, %{num_rows: written}} <-
             Repo.query(
               """
               WITH current_connect AS MATERIALIZED (
                 SELECT connect_id FROM im_chat_presence_connects
                 WHERE tenant_id = $1 AND group_id = $2 AND provider = $3 AND connect_id = $4
                   AND installation_generation = $5
                 FOR UPDATE
               ),
               old_chat AS MATERIALIZED (
                 SELECT p.* FROM im_chat_presence p JOIN current_connect c USING (connect_id)
                 WHERE p.tenant_id = $1 AND p.installation_generation = $5 AND p.chat_id = $6
                   AND p.boundary_basis <> 'chat_id_migrated'
               ),
               retired AS (
                 INSERT INTO im_chat_presence AS p
                   (tenant_id, group_id, provider, connect_id, installation_generation,
                    chat_id, dedupe_key, dedupe_scope, observed_boundary, boundary_basis,
                    present, left_at, observed_at, last_event_ts, last_event_sequence, inserted_at, updated_at)
                 SELECT $1, $2, $3, $4, $5, $6, $6, 'global', 'unknown', 'chat_id_migrated',
                        false, $11, $11, $12, $13, $11, $11 FROM current_connect
                 ON CONFLICT (tenant_id, connect_id, installation_generation, chat_id) DO UPDATE
                 SET name = NULL, dashboard_name = NULL, dashboard_name_verified_at = NULL, dedupe_key = $6, dedupe_scope = 'global',
                     observed_boundary = 'unknown', boundary_basis = 'chat_id_migrated',
                     present = false, left_at = $11, verified_at = NULL, last_event_ts = $12,
                     last_event_sequence = $13,
                     updated_at = $11, revision = p.revision + 1
                 WHERE p.boundary_basis <> 'chat_id_migrated'
                 RETURNING chat_id
               )
               INSERT INTO im_chat_presence AS p
                 (tenant_id, group_id, provider, connect_id, installation_generation,
                  chat_id, dedupe_key, dedupe_scope, name, observed_boundary, boundary_basis,
                  present, left_at, observed_at, last_event_ts, last_event_sequence,
                  inserted_at, updated_at, revision)
               SELECT $1, $2, $3, $4, $5, $7, $8, $9,
                      COALESCE($10, o.name), $14, $15,
                      COALESCE($3 = 'slack' OR o.present, true),
                      CASE WHEN $3 <> 'slack' THEN o.left_at END, $11, $12, $13,
                      COALESCE(o.inserted_at, $11), $11, COALESCE(o.revision, 0) + 1
               FROM retired r LEFT JOIN old_chat o ON r.chat_id = o.chat_id
               WHERE $7::text IS NOT NULL
               ON CONFLICT (tenant_id, connect_id, installation_generation, chat_id) DO UPDATE
               SET name = COALESCE(EXCLUDED.name, p.name), dashboard_name = NULL, dashboard_name_verified_at = NULL,
                   dedupe_key = EXCLUDED.dedupe_key, dedupe_scope = EXCLUDED.dedupe_scope,
                   observed_boundary = EXCLUDED.observed_boundary, boundary_basis = EXCLUDED.boundary_basis,
                   present = EXCLUDED.present, left_at = EXCLUDED.left_at,
                   observed_at = EXCLUDED.observed_at, verified_at = NULL,
                   last_event_ts = EXCLUDED.last_event_ts, last_event_sequence = EXCLUDED.last_event_sequence,
                   updated_at = EXCLUDED.updated_at,
                   revision = p.revision + 1
               WHERE p.boundary_basis <> 'chat_id_migrated'
                 AND (p.last_event_ts IS NULL
                      OR (p.last_event_ts, COALESCE(p.last_event_sequence, 0)) <
                         (EXCLUDED.last_event_ts, COALESCE(EXCLUDED.last_event_sequence, 0)))
               """,
               scope_params(scope) ++
                 [
                   old_id,
                   chat["chat_id"],
                   chat["dedupe_key"],
                   chat["dedupe_scope"],
                   chat["name"],
                   now,
                   event_ts,
                   scope["event_sequence"],
                   chat["observed_boundary"],
                   chat["boundary_basis"]
                 ]
             ),
           :ok <- refresh_after_migration(scope, completeness, chat, written, now) do
        :ok
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
    |> transaction_result()
  end

  defp refresh_after_migration(%{"provider" => "slack"} = scope, "complete", chat, _, now)
       when not is_map_key(chat, "chat_id"),
       do: request_refresh(scope, now, true)

  defp refresh_after_migration(scope, completeness, _chat, written, now),
    do: refresh_after_event(scope, completeness, true, written, now)

  @doc "Imports legacy rows without replacing a live observation or a departure."
  def seed(scope, rows, now) do
    with :ok <- register(scope, "observed_only", now, false),
         {:ok, %{num_rows: inserted}} <-
           Repo.query(
             """
             WITH current_connect AS MATERIALIZED (
               SELECT connect_id FROM im_chat_presence_connects
               WHERE tenant_id = $1 AND group_id = $2 AND provider = $3 AND connect_id = $4
                 AND installation_generation = $5 AND completeness = 'observed_only'
               FOR UPDATE
             )
             INSERT INTO im_chat_presence
               (tenant_id, group_id, provider, connect_id, installation_generation,
                chat_id, dedupe_key, dedupe_scope, name, observed_boundary, boundary_basis,
                present, left_at, observed_at, last_event_ts, inserted_at, updated_at)
             SELECT $1, $2, $3, $4, $5, chat_id, dedupe_key, dedupe_scope, name,
                    'unknown', 'platform_no_boundary', present,
                    CASE WHEN present THEN NULL ELSE sample_at END,
                    sample_at, last_event_ts, $7, $7
             FROM current_connect CROSS JOIN jsonb_to_recordset($6::jsonb) AS incoming(
               chat_id text, dedupe_key text, dedupe_scope text, name text,
               present boolean, last_event_ts bigint
             )
             CROSS JOIN LATERAL (VALUES (LEAST($7::timestamp,
               to_timestamp(last_event_ts / 1e6) AT TIME ZONE 'UTC'))) AS sample(sample_at)
             ORDER BY chat_id
             ON CONFLICT (tenant_id, connect_id, installation_generation, chat_id) DO NOTHING
             """,
             scope_params(scope) ++ [rows, now]
           ) do
      {:ok, inserted}
    end
  end

  def checkpoint(lease, cursor, now) do
    renewed_until = NaiveDateTime.add(now, lease["ttl_ms"], :millisecond)

    result =
      Repo.query(
        """
        UPDATE im_chat_presence_connects
        SET cursor = $6, leased_until = $7, updated_at = $5
        WHERE connect_id = $1 AND installation_generation = $2
          AND pass_started_at = $3 AND leased_until = $4 AND leased_until > $5
        """,
        lease_params(lease, now) ++ [cursor, renewed_until]
      )
      |> lease_result()

    with :ok <- result, do: {:ok, %{lease | "leased_until" => renewed_until}}
  end

  def fail(lease, error_code, now, due_at) do
    Repo.query(
      """
      UPDATE im_chat_presence_connects
      SET leased_until = NULL, cursor = NULL, last_error = $6, due_at = $7, updated_at = $5
      WHERE connect_id = $1 AND installation_generation = $2
        AND pass_started_at = $3 AND leased_until = $4
      """,
      lease_params(lease, now) ++ [error_code, due_at]
    )
    |> lease_result()
  end

  def complete(lease, chats, now, due_at) do
    Repo.transaction(fn ->
      # Update first to lock and fence the lease before publishing any chat rows.
      # Readers see the status and the new snapshot together at commit.
      case Repo.query(
             """
             UPDATE im_chat_presence_connects
             SET leased_until = NULL, cursor = NULL, last_complete_at = $5,
                 last_complete_started_at = date_trunc('milliseconds', pass_started_at),
                 last_error = NULL,
                 due_at = CASE WHEN due_at > pass_started_at
                               THEN GREATEST(due_at, $5 + interval '5 seconds') ELSE $6 END,
                 updated_at = $5,
                 config_version = $7, org_boundary_trusted = $8
             WHERE connect_id = $1 AND installation_generation = $2
               AND pass_started_at = $3 AND leased_until = $4 AND leased_until > $5
             """,
             lease_params(lease, now) ++
               [due_at, Map.get(lease, "config_version", 0), lease["org_boundary_trusted"]]
           )
           |> lease_result() do
        :ok ->
          publish(lease, chats, now)

        {:error, reason} ->
          Repo.rollback(reason)
      end
    end)
    |> transaction_result()
  end

  def invalidate(scope, config_version, now) do
    Repo.query(
      """
      UPDATE im_chat_presence_connects
      SET due_at = $6, leased_until = NULL, cursor = NULL, pass_started_at = NULL,
          last_complete_at = NULL, org_boundary_trusted = NULL, config_version = $7, updated_at = $6
      WHERE tenant_id = $1 AND group_id = $2 AND provider = $3 AND connect_id = $4
        AND installation_generation = $5 AND config_version < $7
      """,
      scope_params(scope) ++ [now, config_version]
    )
    |> write_result()
  end

  defp publish(lease, chats, now) do
    started_at = lease["pass_started_at"]
    # Provider event timestamps have millisecond precision. Use the full
    # receive time to protect concurrent writes, including events in this millisecond.
    cut = DateTime.to_unix(DateTime.from_naive!(started_at, "Etc/UTC"), :millisecond) * 1_000
    scope = scope_params(lease)

    Repo.query!(
      """
      INSERT INTO im_chat_presence AS p
        (tenant_id, group_id, provider, connect_id, installation_generation,
         chat_id, dedupe_key, dedupe_scope, name, dashboard_name, dashboard_name_verified_at, observed_boundary, boundary_basis,
         verified_at, observed_at, last_event_ts, inserted_at, updated_at)
      SELECT $1, $2, $3, $4, $5,
             chat_id, dedupe_key, dedupe_scope, name, dashboard_name,
             CASE WHEN dashboard_name IS NOT NULL THEN date_trunc('milliseconds', $7::timestamp) END,
             observed_boundary, boundary_basis,
             $8, $7, $9, $8, $8
      FROM jsonb_to_recordset($6::jsonb) AS incoming(
        chat_id text, dedupe_key text, dedupe_scope text, name text,
        dashboard_name text, observed_boundary text, boundary_basis text
      )
      ORDER BY chat_id
      ON CONFLICT (tenant_id, connect_id, installation_generation, chat_id) DO UPDATE
      SET dedupe_key = EXCLUDED.dedupe_key, dedupe_scope = EXCLUDED.dedupe_scope,
          name = COALESCE(EXCLUDED.name, p.name), dashboard_name = EXCLUDED.dashboard_name,
          dashboard_name_verified_at = EXCLUDED.dashboard_name_verified_at,
          present = true, left_at = NULL,
          observed_boundary = EXCLUDED.observed_boundary, boundary_basis = EXCLUDED.boundary_basis,
          verified_at = EXCLUDED.verified_at, observed_at = EXCLUDED.observed_at,
          last_event_ts = $9,
          revision = p.revision + 1, updated_at = EXCLUDED.updated_at
      WHERE p.boundary_basis <> 'chat_id_migrated'
        AND (p.provider <> 'slack' OR p.updated_at < $7)
        AND (p.last_event_ts IS NULL OR p.last_event_ts < $9
             OR (p.last_event_ts = $9 AND p.observed_at < $7))
      """,
      scope ++ [chats, started_at, now, cut]
    )

    Repo.query!(
      """
      UPDATE im_chat_presence
      SET present = false, left_at = COALESCE(left_at, $5), last_event_ts = $6,
          revision = revision + 1, updated_at = $5
      WHERE tenant_id = $1 AND connect_id = $2 AND installation_generation = $3
        AND present AND (verified_at IS NULL OR verified_at < $4)
        AND observed_at < $4 - interval '2 seconds'
        AND (provider <> 'slack' OR updated_at < $4)
        AND (last_event_ts IS NULL OR last_event_ts <= $6)
      """,
      [
        lease["tenant_id"],
        lease["connect_id"],
        lease["installation_generation"],
        started_at,
        now,
        cut
      ]
    )

    :ok
  end

  def aggregate_input(
        tenant_id,
        group_ids,
        active,
        cutoff,
        activity_cutoff,
        budget,
        detail? \\ false,
        names_since \\ nil
      ) do
    Repo.query(
      """
      WITH active AS (
        SELECT a.connect_id, a.installation_generation, COALESCE(c.group_id, a.group_id) AS group_id,
               COALESCE(c.provider, a.provider) AS provider,
               a.org_boundary_allowed, a.allowed_chat_ids, c.completeness, c.last_error,
               c.last_complete_started_at,
               CASE WHEN c.config_version = a.config_version
                     AND c.org_boundary_trusted IS NOT DISTINCT FROM a.org_boundary_allowed
                    THEN c.last_complete_at END AS last_complete_at
        FROM jsonb_to_recordset($3::jsonb)
           AS a(connect_id text, installation_generation text, provider text, group_id text,
                config_version integer, org_boundary_allowed boolean, allowed_chat_ids text[])
        LEFT JOIN im_chat_presence_connects c
          ON c.connect_id = a.connect_id AND c.installation_generation = a.installation_generation
        WHERE c.connect_id IS NULL OR (c.tenant_id = $1 AND c.group_id = ANY($2::text[]))
      ),
      observed AS (
        SELECT p.provider, p.dedupe_key, p.dedupe_scope,
               CASE WHEN $7 THEN p.group_id END AS group_id,
               CASE WHEN $7 THEN p.connect_id END AS connect_id,
               CASE WHEN $7 AND p.provider IN ('feishu', 'lark')
                    THEN NULLIF(BTRIM(p.name), '')
                    WHEN $7 AND a.last_error IS NULL AND $8::timestamp IS NOT NULL
                         AND a.last_complete_started_at >= GREATEST($4, $8::timestamp)
                         AND p.verified_at = a.last_complete_at
                         AND p.dashboard_name_verified_at = a.last_complete_started_at
                    THEN p.dashboard_name END AS dashboard_name,
               CASE WHEN $7 AND p.provider IN ('feishu', 'lark')
                    THEN (extract(epoch FROM p.updated_at) * 1000000)::bigint END AS name_updated_at,
               CASE WHEN a.org_boundary_allowed IS FALSE
                     AND p.boundary_basis IN ('platform_flag_org_connect', 'member_audit_org_connect')
                    THEN 'unknown' ELSE p.observed_boundary END AS observed_boundary,
               COALESCE(p.verified_at = a.last_complete_at, false) AS verified
        FROM active a
        JOIN im_chat_presence p USING (connect_id, installation_generation)
        WHERE p.tenant_id = $1 AND p.group_id = ANY($2::text[]) AND p.present
          AND (p.provider <> 'wecom' OR p.observed_at >= $5)
          AND (a.allowed_chat_ids IS NULL OR p.chat_id = ANY(a.allowed_chat_ids))
        LIMIT $6
      )
      SELECT
        (SELECT COALESCE(jsonb_agg(observed), '[]'::jsonb) FROM observed),
        (SELECT COALESCE(jsonb_agg(jsonb_build_object(
                  'provider', provider, 'completeness', completeness,
                  'connect_id', CASE WHEN $7 THEN connect_id END,
                  'group_id', CASE WHEN $7 THEN group_id END,
                  'complete_at', (extract(epoch FROM last_complete_at) * 1000000)::bigint,
                  'fresh', COALESCE(last_complete_at >= $4, false),
                  'failed', last_error IS NOT NULL
                )), '[]'::jsonb)
         FROM active)
      """,
      [tenant_id, group_ids, active, cutoff, activity_cutoff, budget + 1, detail?, names_since],
      timeout: 900
    )
  end

  defp scope_params(scope),
    do: Enum.map(~w(tenant_id group_id provider connect_id installation_generation), &scope[&1])

  defp lease_params(lease, now),
    do:
      Enum.map(~w(connect_id installation_generation pass_started_at leased_until), &lease[&1]) ++
        [now]

  defp transaction_result({:ok, :ok}), do: :ok
  defp transaction_result({:error, _} = error), do: error

  defp write_result({:ok, _}), do: :ok
  defp write_result({:error, _} = error), do: error

  defp lease_result({:ok, %{num_rows: 1}}), do: :ok
  defp lease_result({:ok, %{num_rows: 0}}), do: {:error, :stale_lease}
  defp lease_result({:error, _} = error), do: error
end
