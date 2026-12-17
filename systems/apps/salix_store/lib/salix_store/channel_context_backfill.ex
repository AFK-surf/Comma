defmodule SalixStore.ChannelContextBackfill do
  @moduledoc "Atomic PG state machine & dual-family backfill for `channel_context_table_v1`."

  alias SalixStore.{GroupTriage, Repo}

  @marker "channel_context_table_v1"
  @ev "salix_cutover_markers.evidence"
  @families %{"lark_suite" => :lark_suite, "slack" => :slack}
  @cursor_keys ~w(chat_id connect_id provider tenant_id)
  @run_keys ~w(phase family cursor families_completed cutover_at_ms failed processed backfill_complete manual_pause requires_rescan)
  @complete_vals ["complete", 0, true, ["lark_suite", "slack"]]
  @complete Map.new(
              Enum.zip(~w(phase failed backfill_complete families_completed), @complete_vals)
            )
  @complete_ok "(#{@ev}->'phase'='\"complete\"'::jsonb AND #{@ev}->'backfill_complete'='true'::jsonb AND jsonb_typeof(#{@ev}->'failed')='number' AND #{@ev}->>'failed'='0' AND #{@ev}->'families_completed'='[\"lark_suite\",\"slack\"]'::jsonb AND (NOT (#{@ev} ? 'manual_pause') OR #{@ev}->'manual_pause'='false'::jsonb) AND (NOT (#{@ev} ? 'requires_rescan') OR #{@ev}->'requires_rescan'='false'::jsonb))"
  @paused_resumable "(#{@ev}->'phase'='\"paused\"'::jsonb AND #{@ev}->'prev_complete'='true'::jsonb AND #{@ev}->'requires_rescan'='false'::jsonb)"
  @pc "(COALESCE(#{@complete_ok},false) OR COALESCE(#{@paused_resumable},false))"
  @pause_sql "INSERT INTO salix_cutover_markers (name, completed_at, evidence) VALUES ($1, now(), '{\"phase\":\"paused\",\"failed\":0,\"backfill_complete\":false,\"manual_pause\":true,\"prev_complete\":false,\"requires_rescan\":true}'::jsonb) ON CONFLICT (name) DO UPDATE SET completed_at=now(), evidence=jsonb_build_object('phase','paused','failed',0,'backfill_complete',false,'manual_pause',true,'prev_complete',#{@pc},'requires_rescan',($2::boolean OR NOT #{@pc})) RETURNING evidence"
  @skip_sql "INSERT INTO salix_cutover_markers (name, completed_at, evidence) VALUES ($1, now(), '{\"phase\":\"skipped_not_deployed\",\"failed\":0,\"backfill_complete\":false,\"manual_pause\":false,\"requires_rescan\":true}'::jsonb) ON CONFLICT (name) DO UPDATE SET completed_at=now(), evidence=jsonb_build_object('phase','skipped_not_deployed','failed',0,'backfill_complete',false,'requires_rescan',true,'manual_pause',COALESCE((#{@ev}->'phase'='\"paused\"'::jsonb) OR ((#{@ev} ? 'manual_pause') AND NOT (#{@ev}->'manual_pause'='false'::jsonb)),false)) RETURNING evidence"
  @insert_sql "INSERT INTO salix_cutover_markers (name, completed_at, evidence) VALUES ($1, now(), $2) ON CONFLICT (name) DO NOTHING RETURNING evidence"
  @update_sql "UPDATE salix_cutover_markers SET completed_at=now(), evidence=$2 WHERE name=$1 RETURNING evidence"
  @cas_sql "UPDATE salix_cutover_markers SET completed_at=now(), evidence=$2 WHERE name=$1 AND evidence=$3"
  @sel_sql "SELECT evidence FROM salix_cutover_markers WHERE name=$1"
  @clock_sql "SELECT (floor(extract(epoch FROM clock_timestamp()) * 1000))::bigint"
  @timeout_sql "SELECT set_config('lock_timeout',$1,true), set_config('statement_timeout',$1,true)"

  def marker, do: @marker

  def pause_writes(opts \\ []) when is_list(opts) do
    req = Keyword.get(opts, :require_rescan, false) == true
    with_lock(opts, fn r -> expect_row(r.query(@pause_sql, [@marker, req]), :paused) end)
  end

  def resume_writes(opts \\ []) when is_list(opts) do
    force = Keyword.get(opts, :force_rescan, false) == true

    transition(opts, fn cur, r ->
      cond do
        not force and match?({:ok, _}, parse_running(cur)) -> {:ok, :running}
        not force and strict_complete?(cur) -> {:ok, :complete}
        not force and safe_paused?(cur) -> update_marker(r, @complete, :complete)
        true -> {:fresh, :running}
      end
    end)
  end

  def mark_skipped_not_deployed(opts \\ []) when is_list(opts) do
    with {:error, r} <-
           with_lock(opts, fn r ->
             expect_row(r.query(@skip_sql, [@marker]), :skipped_not_deployed)
           end) do
      {:error, {:channel_context_backfill_reset_failed, r}}
    end
  end

  def open_after_rollout(opts \\ []) when is_list(opts) do
    transition(opts, fn cur, _r ->
      cond do
        is_nil(cur) -> {:fresh, :opened}
        cur["phase"] == "paused" or cur["manual_pause"] === true -> {:ok, :paused}
        unpaused_skipped?(cur) -> {:fresh, :opened}
        strict_complete?(cur) -> {:ok, :complete}
        match?({:ok, _}, parse_running(cur)) -> {:ok, :running}
        true -> {:error, :invalid_marker}
      end
    end)
  end

  def run_page(resolve_fn, opts \\ []) when is_function(resolve_fn, 2) and is_list(opts) do
    case Repo.query(@sel_sql, [@marker]) do
      {:ok, %{rows: []}} ->
        {:ok, :closed}

      {:ok, %{rows: [[%{"phase" => p}]]}} when p in ["paused", "skipped_not_deployed"] ->
        {:ok, :closed}

      {:ok, %{rows: [[%{} = ev]]}} ->
        dispatch_page(ev, resolve_fn, opts)

      {:ok, _} ->
        {:error, :invalid_marker}

      {:error, r} ->
        {:error, r}
    end
  end

  defp dispatch_page(ev, fn2, opts),
    do: if(strict_complete?(ev), do: {:ok, :complete}, else: do_page(ev, fn2, opts))

  defp do_page(ev, resolve_fn, opts) do
    with {:ok, {fam, ms, cur}} <- parse_running(ev),
         rec = [
           family: fam,
           page_size: max(opts[:page_size] || 100, 1),
           marker_fence: {@marker, ev}
         ],
         {:ok, %{processed: p, next_cursor: next}} <-
           GroupTriage.reconcile_channel_authorities_page(resolve_fn, ms, cur, [
             {:lock_timeout_ms, lock_ms(opts)} | rec
           ]) do
      tot =
        if is_integer(ev["processed"]) and ev["processed"] >= 0, do: ev["processed"] + p, else: p

      next_ev =
        cond do
          next != nil -> Map.merge(ev, %{"cursor" => next, "processed" => tot})
          fam == :lark_suite -> running_ev(ms, "slack", ["lark_suite"], tot)
          true -> Map.merge(@complete, %{"cutover_at_ms" => ms, "processed" => tot})
        end

      with {:ok, %{num_rows: n}} <-
             with_lock(opts, fn r -> r.query(@cas_sql, [@marker, next_ev, ev]) end) do
        {:ok, %{processed: p, done: n == 1 and next_ev["phase"] == "complete"}}
      end
    end
  end

  defp safe_paused?(%{"phase" => "paused", "requires_rescan" => false, "prev_complete" => true}),
    do: true

  defp safe_paused?(_), do: false

  defp unpaused_skipped?(%{"phase" => "skipped_not_deployed"} = ev),
    do: Map.get(ev, "manual_pause", false) === false

  defp unpaused_skipped?(_), do: false

  defp update_marker(r, ev, tag), do: expect_row(r.query(@update_sql, [@marker, ev]), tag)
  defp transition(opts, fun), do: with_lock(opts, fn r -> run_transition(r, fun) end)

  defp strict_complete?(%{} = ev),
    do: Map.take(ev, Map.keys(@complete)) == @complete and ev["failed"] === 0 and unpaused?(ev)

  defp strict_complete?(_), do: false

  defp unpaused?(ev),
    do:
      Map.get(ev, "manual_pause", false) === false and
        Map.get(ev, "requires_rescan", false) === false

  defp parse_running(
         %{"phase" => "running", "family" => f, "failed" => 0, "backfill_complete" => false} = ev
       ) do
    with {:ok, fam} <- Map.fetch(@families, f),
         ms when is_integer(ms) and ms > 0 <- ev["cutover_at_ms"],
         true <- unpaused?(ev),
         true <- ev["families_completed"] == if(fam == :lark_suite, do: [], else: ["lark_suite"]),
         cur = Map.get(ev, "cursor"),
         true <- is_nil(cur) or valid_cursor?(cur) do
      {:ok, {fam, ms, cur}}
    else
      _ -> {:error, :invalid_marker}
    end
  end

  defp parse_running(_), do: {:error, :invalid_marker}

  defp valid_cursor?(%{} = c),
    do:
      Enum.sort(Map.keys(c)) == @cursor_keys and
        Enum.all?(@cursor_keys, &(is_binary(c[&1]) and c[&1] != ""))

  defp valid_cursor?(_), do: false

  defp running_ev(ms, fam \\ "lark_suite", done \\ [], proc \\ 0),
    do:
      Map.new(Enum.zip(@run_keys, ["running", fam, nil, done, ms, 0, proc, false, false, false]))

  defp run_transition(r, fun) do
    case r.query(@sel_sql <> " FOR UPDATE", [@marker]) do
      {:ok, %{rows: []}} -> step_transition(r, nil, fun)
      {:ok, %{rows: [[%{} = ev]]}} -> step_transition(r, ev, fun)
      {:ok, _} -> {:error, :invalid_marker}
      {:error, err} -> {:error, err}
    end
  end

  defp step_transition(r, cur, fun) do
    with {:fresh, tag} <- fun.(cur, r),
         {:ok, %{rows: [[ms]]}} when is_integer(ms) and ms > 0 <- r.query(@clock_sql, []) do
      ev = running_ev(ms)
      if cur, do: update_marker(r, ev, tag), else: insert_or_retry(r, ev, tag, fun)
    else
      {:ok, _} = ok -> ok
      {:error, _} = err -> err
      _ -> {:error, :clock_unavailable}
    end
  end

  defp insert_or_retry(r, ev, tag, fun) do
    case r.query(@insert_sql, [@marker, ev]) do
      {:ok, %{rows: [[%{}]]}} -> {:ok, tag}
      {:ok, %{rows: []}} -> run_transition(r, fun)
      {:error, err} -> {:error, err}
    end
  end

  defp expect_row({:ok, %{rows: [[%{}]]}}, tag), do: {:ok, tag}
  defp expect_row({:ok, _}, _), do: {:error, :marker_not_applied}
  defp expect_row({:error, r}, _), do: {:error, r}

  defp lock_ms(opts),
    do: if(opts[:lock_timeout_ms] in 1..60_000, do: opts[:lock_timeout_ms], else: 5_000)

  defp with_lock(opts, fun) do
    ms = lock_ms(opts)
    r = opts[:repo] || Repo
    tx = [timeout: ms, queue: false, checkout_retries: 0]

    r.transaction(
      fn ->
        with(
          {:ok, _} <- r.query(@timeout_sql, ["#{ms}ms"]),
          {:ok, v} <- fun.(r),
          do: v,
          else: ({:error, e} -> r.rollback(e))
        )
      end,
      tx
    )
  rescue
    e -> {:error, Exception.message(e)}
  catch
    :exit, r -> {:error, r}
  end
end
