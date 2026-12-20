defmodule SalixStore.TriageContextMaintenance do
  @moduledoc """
  Bounded offline maintenance for `triage_context_entries`.
  Resolves stale `project`-scoped `project_fact` rows (`stale_expired`)
  and overdue `project`-scoped `follow_up` rows (`follow_up_expired`).
  """

  alias SalixStore.Repo

  @default_stale_days 45
  @default_follow_up_stale_days 14
  @default_limit 200

  @spec expire_stale_project_facts(keyword()) :: {:ok, non_neg_integer()} | {:error, term()}
  def expire_stale_project_facts(opts \\ []) when is_list(opts) do
    stale_days = Keyword.get(opts, :stale_days, @default_stale_days)
    limit = Keyword.get(opts, :limit, @default_limit)
    now = Keyword.get_lazy(opts, :now, &SystemsClock.utc_now/0)

    if is_integer(stale_days) and stale_days > 0 and is_integer(limit) and limit > 0 and
         match?(%DateTime{}, now) do
      cutoff = DateTime.add(now, -stale_days * 86_400, :second)

      eff = """
      CASE WHEN payload->>'evidence_at_ms' ~ '^[0-9]{12,15}$'
        THEN to_timestamp((payload->>'evidence_at_ms')::double precision / 1000.0)
        ELSE updated_at END
      """

      sql = """
      WITH stale AS (
        SELECT entry_id FROM triage_context_entries
        WHERE state = 'active' AND kind = 'project_fact' AND payload->>'knowledge_scope' = 'project'
          AND (#{eff}) < $1
        ORDER BY (#{eff}) ASC, entry_id ASC
        LIMIT $2 FOR UPDATE SKIP LOCKED
      )
      UPDATE triage_context_entries AS t
      SET state = 'resolved', resolved_at = $3, updated_at = $3,
          payload = jsonb_set(t.payload, '{resolved_reason}', to_jsonb('stale_expired'::text), true)
      FROM stale WHERE t.entry_id = stale.entry_id
      """

      case Repo.query(sql, [cutoff, limit, now]) do
        {:ok, %{num_rows: count}} -> {:ok, count}
        {:error, reason} -> {:error, reason}
      end
    else
      {:error, :invalid}
    end
  end

  @spec expire_stale_follow_ups(keyword()) :: {:ok, non_neg_integer()} | {:error, term()}
  def expire_stale_follow_ups(opts \\ []) when is_list(opts) do
    stale_days = Keyword.get(opts, :stale_days, @default_follow_up_stale_days)
    limit = Keyword.get(opts, :limit, @default_limit)
    now = Keyword.get_lazy(opts, :now, &SystemsClock.utc_now/0)

    if is_integer(stale_days) and stale_days > 0 and is_integer(limit) and limit > 0 and
         match?(%DateTime{}, now) do
      cutoff = DateTime.add(now, -stale_days * 86_400, :second)

      sql = """
      WITH stale AS (
        SELECT entry_id FROM triage_context_entries
        WHERE state = 'active' AND kind = 'follow_up' AND payload->>'knowledge_scope' = 'project'
          AND next_check_at < $1
        ORDER BY next_check_at ASC, entry_id ASC
        LIMIT $2 FOR UPDATE SKIP LOCKED
      )
      UPDATE triage_context_entries AS t
      SET state = 'resolved', resolved_at = $3, updated_at = $3,
          payload = jsonb_set(t.payload, '{resolved_reason}', to_jsonb('follow_up_expired'::text), true)
      FROM stale WHERE t.entry_id = stale.entry_id
      """

      case Repo.query(sql, [cutoff, limit, now]) do
        {:ok, %{num_rows: count}} -> {:ok, count}
        {:error, reason} -> {:error, reason}
      end
    else
      {:error, :invalid}
    end
  end
end
