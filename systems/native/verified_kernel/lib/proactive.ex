defmodule SalixVerifiedKernel.Proactive do
  @moduledoc """
  Verified proactive attention kernel decisions over explicit ETF data:
  station-task stop monotonicity and urgent system-card pool routing,
  bounded meeting/budget deferral liveness, active-worker strong-anchor
  absorption, and calibrated System-1 pre-gate thresholds.
  """

  @type observation :: {1..3, integer()}
  @type track :: :unseen | {:open | :handled | :left, integer(), integer()}
  @type phase :: :working | :done | :failed | :need | {:need, atom() | String.t()}

  @doc """
  Advances `track` against `(phase, at_ms)` with recent cutoff `since_ms`.

  Returns `{next_track, transition}` where `transition` is:
  - `:noop`
  - `{:present, {tag, at_ms}, :ordinary | :reserve | :code, :high | :normal}`
  - `{:close, {tag, at_ms}}`
  """
  def step_stop(track, phase, at_ms, since_ms)
      when is_integer(at_ms) and is_integer(since_ms) do
    call(:step_stop, {track, phase, at_ms, since_ms})
  end

  @doc """
  Transitions `{:open, tag, at_ms}` to `{{:handled, tag, at_ms}, true}` when the
  Router forwards a reply into the station-hosted Task; leaves all other states
  unchanged with `false`.
  """
  def router_replied(track), do: call(:router_replied, track)

  @doc """
  Returns the effective meeting busy-until timestamp (`integer() | nil`) for
  `pool` (`:ordinary | :reserve | :code`). `:code` and `:reserve` always bypass
  calendar meeting deferral (`nil`).
  """
  def effective_busy_until(pool, meeting_busy_until_ms)
      when pool in [:ordinary, :reserve, :code] and
             (is_integer(meeting_busy_until_ms) or is_nil(meeting_busy_until_ms)) do
    call(:effective_busy_until, {pool, meeting_busy_until_ms})
  end

  @doc """
  Computes `{next_at_ms, due_wake_ms | nil}` for a deferred proactive matter.
  """
  def schedule_deferral(
        opens_at_ms,
        now_ms,
        lead_ms,
        busy_until_ms,
        due_ms,
        reserve_window_at_ms,
        is_act?
      )
      when is_integer(opens_at_ms) and is_integer(now_ms) and is_integer(lead_ms) and
             is_boolean(is_act?) do
    call(
      :schedule_deferral,
      {opens_at_ms, now_ms, lead_ms, busy_until_ms, due_ms, reserve_window_at_ms, is_act?}
    )
  end

  @doc """
  Returns `true` iff a passive arrival (`direct_human? == false`, `code_hint? == false`,
  `incomplete? == false`) shares at least one strong resource anchor with an active
  `in_progress` station worker.
  """
  def absorb_by_worker?(direct_human?, code_hint?, incomplete?, item_anchors, worker_anchors)
      when is_boolean(direct_human?) and is_boolean(code_hint?) and is_boolean(incomplete?) and
             is_list(item_anchors) and is_list(worker_anchors) do
    call(
      :absorb_by_worker,
      {direct_human?, code_hint?, incomplete?, Enum.map(item_anchors, &to_string/1),
       Enum.map(worker_anchors, &to_string/1)}
    )
  end

  @doc """
  Calibrated System-1 Jev gate: returns `:quiet` or `:escalate_to_llm`.
  """
  def gate_jev(is_quiet_choice?, prob_bp, raw_threshold_bp)
      when is_boolean(is_quiet_choice?) and is_integer(prob_bp) and is_integer(raw_threshold_bp) do
    call(:gate_jev, {is_quiet_choice?, prob_bp, raw_threshold_bp})
  end

  defp call(operation, payload) do
    case SalixVerifiedKernel.invoke(:proactive, operation, payload) do
      {:ok, result} -> result
      {:error, owner, code} -> raise ArgumentError, "verified kernel #{owner}: #{code}"
    end
  end
end
