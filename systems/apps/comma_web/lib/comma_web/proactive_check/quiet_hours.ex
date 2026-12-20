defmodule CommaWeb.ProactiveCheck.QuietHours do
  @moduledoc """
  Pool classification, reserve eligibility, night quiet-hours windowing, due-time
  parsing, and wake-time scheduling for `CommaWeb.ProactiveCheck`.
  """

  alias CommaWeb.{
    ProactiveAttentionSource,
    ProactiveOtpFastPath,
    ProactiveTrust
  }

  alias SalixIM.MailInteraction

  # The level the Home value and the notebook keep for each decision.
  @urgency %{
    "interrupt" => "high",
    "ask" => "ask",
    "signal" => "normal",
    "briefing" => "normal",
    "resolved" => "low"
  }

  @quiet_start_hour 22
  @quiet_end_hour 9
  @quiet_pierce_due_ms 2 * 3_600_000
  @quiet_pierce_irreversible_due_ms 6 * 3_600_000

  @doc false
  def urgency(decision), do: Map.get(@urgency, decision)

  @doc false
  def pierce_due_ms, do: @quiet_pierce_due_ms

  @doc false
  def synthetic?(item), do: item["meeting_prep"] == true

  @doc false
  def signal_only?(item),
    do: synthetic?(item) or ProactiveAttentionSource.promotion_rescue?(item)

  @doc false
  def due_ms(item) do
    with due when is_binary(due) <- get_in(item, ["assessment", "due"]),
         {:ok, at, _offset} <- DateTime.from_iso8601(due),
         do: DateTime.to_unix(at, :millisecond),
         else: (_ -> nil)
  end

  @doc """
  True when `matter` (or any grouped member inside it) is untrusted under
  `CommaWeb.ProactiveTrust`.
  """
  def junk_matter?(matter), do: ProactiveTrust.untrusted?(matter)

  @doc """
  Whether a judged item may reach the Router:
  - Obligation items (`interrupt` / `ask`): the owner must act, or may be the
    person someone waits on (`ask`), with a link beyond `subscribed`/`none`.
  - High-signal insight items (`signal`): grounded directly to the owner via a
    non-trivial `link` beyond `subscribed`/`none` (uniform for inbox and
    untrusted mail; bare literal keyword hits alone never bypass `link`).
  """
  def routable?(%{"decision" => "signal"} = item) do
    link = get_in(item, ["assessment", "link"])
    is_binary(link) and link not in ~w(subscribed none)
  end

  def routable?(item) do
    # What ties the item to the owner: watching or being copied is not
    # responsibility. An answer without a link keeps the earlier behavior.
    linked = get_in(item, ["assessment", "link"]) not in ~w(subscribed none)

    linked and item["role"] == "act"
  end

  # Maps pool strings for active-meeting deferral: `:code` and `:reserve`
  # pierce active meetings; `"signal"` maps to `:ordinary` so active meetings defer it.
  @doc false
  def pool_atom("code"), do: :code
  def pool_atom("reserve"), do: :reserve
  def pool_atom(_ordinary), do: :ordinary

  @doc false
  def pool_for(item, now \\ SystemsClock.utc_now()) do
    cond do
      code?(item) -> "code"
      prep?(item) -> "prep"
      signal?(item) -> "signal"
      reserve_eligible?(item, now) -> "reserve"
      true -> "ordinary"
    end
  end

  @doc false
  def code?(item), do: get_in(item, ["assessment", "code"]) == true

  @doc false
  def prep?(item), do: get_in(item, ["assessment", "prep"]) == true

  @doc false
  def signal?(item), do: get_in(item, ["assessment", "signal"]) == true

  @doc false
  def direct_code_eligible?(item, message, now_ms) do
    item["pool"] == "code" and
      code?(item) and
      item["decision"] == "interrupt" and
      not junk_matter?(item) and
      not synthetic?(item) and
      ProactiveOtpFastPath.freshness(item, now_ms) == :fresh and
      is_binary(message) and String.trim(message) != ""
  end

  @doc false
  def outcome("waiting"), do: "waiting"
  def outcome(_role), do: "quiet"

  @doc """
  Whether a judged matter may spend the reserve pools
  (`SalixIM.MailInteraction.reserve_eligible?/2`): the owner must act and a
  cost lands inside the action window, or cannot be undone and names no time.
  The Home Conversation checks it again when it spends.
  """
  def reserve_eligible?(item, now \\ SystemsClock.utc_now())

  def reserve_eligible?(%{"meeting_prep" => true}, _now), do: false

  def reserve_eligible?(item, now) do
    not junk_matter?(item) and
      not ProactiveAttentionSource.promotion_rescue?(item) and
      not ProactiveAttentionSource.started_calendar_event?(item, now) and
      MailInteraction.reserve_eligible?(
        Map.put(item["assessment"] || %{}, "role", item["role"]),
        DateTime.to_unix(now, :millisecond)
      )
  end

  @doc """
  The single source of truth for local night quiet hours (`22:00–09:00` local).
  Returns the epoch millisecond (`09:00` local) until which delivery must wait,
  or `nil` when delivery is allowed now.

  A timezone that is not local (nil, empty, `UTC` and its aliases) is never quiet.
  Only fresh non-junk verification codes (`pool == "code"`, age <= 10 min),
  non-junk/non-signal obligations due within 2 hours, and non-junk irreversible
  reserve emergencies pierce night quiet hours. Home notifications and desktop
  T/R delivery (`CommaWeb.ProactiveTr`) both use it.
  """
  def quiet_hours_until_ms(timezone, item, pool, now_ms) when is_integer(now_ms) do
    cond do
      not local_quiet_timezone?(timezone) ->
        nil

      pool == "code" and not junk_matter?(item) and
          ProactiveOtpFastPath.freshness(item, now_ms) == :fresh ->
        nil

      quiet_hours_pierce?(item, pool, now_ms) ->
        nil

      true ->
        next_quiet_hours_end_ms(timezone, now_ms)
    end
  end

  def quiet_hours_until_ms(_timezone, _item, _pool, _now_ms), do: nil

  @doc """
  Convenience wrapper for proactive producers that hold `(workspace_id, owner_id)`
  and look up the owner's runtime profile timezone before checking
  `quiet_hours_until_ms/4`.
  """
  def owner_quiet_hours_until_ms(
        workspace_id,
        owner_id,
        item \\ %{},
        pool \\ "ordinary",
        now_ms \\ SystemsClock.system_time(:millisecond)
      )

  def owner_quiet_hours_until_ms(workspace_id, owner_id, item, pool, now_ms)
      when is_binary(workspace_id) and is_binary(owner_id) and is_integer(now_ms) do
    case Comma.Recommendations.get_runtime_profile(workspace_id, owner_id) do
      {:ok, %{timezone: timezone}} -> quiet_hours_until_ms(timezone, item, pool, now_ms)
      _ -> nil
    end
  rescue
    _ -> nil
  end

  def owner_quiet_hours_until_ms(_workspace_id, _owner_id, _item, _pool, _now_ms), do: nil

  @doc """
  The other end of the night quiet rule of `quiet_hours_until_ms/4`: the
  epoch millisecond night quiet next starts (22:00 local) in the owner's
  `timezone` at `now_ms`; `now_ms` itself when it is already quiet; nil when
  the timezone is not local (it is never quiet). For an unpierced item,
  `quiet_hours_until_ms/4` is nil before this instant and an integer from it.
  A desktop T/R delivery carries it as its deadline (`CommaWeb.ProactiveTr`).
  """
  def quiet_hours_from_ms(timezone, now_ms) when is_integer(now_ms) do
    cond do
      not local_quiet_timezone?(timezone) -> nil
      is_integer(next_quiet_hours_end_ms(timezone, now_ms)) -> now_ms
      true -> next_quiet_hours_start_ms(timezone, now_ms)
    end
  end

  def quiet_hours_from_ms(_timezone, _now_ms), do: nil

  # Today's 22:00 local, with the DST handling of `next_quiet_hours_end_ms/2`.
  defp next_quiet_hours_start_ms(timezone, ts_ms) do
    with {:ok, utc} <- DateTime.from_unix(ts_ms, :millisecond),
         {:ok, local} <- DateTime.shift_zone(utc, timezone),
         start_local when not is_nil(start_local) <-
           (case DateTime.new(
                   DateTime.to_date(local),
                   Time.new!(@quiet_start_hour, 0, 0),
                   timezone
                 ) do
              {:ok, dt} -> dt
              {:ambiguous, dt, _} -> dt
              {:gap, _before, after_dt} -> after_dt
              _ -> nil
            end),
         {:ok, start_utc} <- DateTime.shift_zone(start_local, "Etc/UTC"),
         start_ms when start_ms > ts_ms <- DateTime.to_unix(start_utc, :millisecond) do
      start_ms
    else
      _ -> nil
    end
  end

  defp local_quiet_timezone?(tz) when is_binary(tz) do
    trimmed = String.trim(tz)
    trimmed != "" and trimmed not in ~w(UTC Etc/UTC Etc/GMT GMT)
  end

  defp local_quiet_timezone?(_), do: false

  defp quiet_hours_pierce?(item, pool, now_ms) when is_map(item) do
    if junk_matter?(item) or pool in ~w(signal prep) do
      false
    else
      assessment = item["assessment"] || %{}
      item_due_ms = due_ms(item)

      imminent_due? =
        is_integer(item_due_ms) and
          item_due_ms <= now_ms + @quiet_pierce_due_ms and
          item_due_ms >= now_ms - @quiet_pierce_due_ms

      irreversible_emergency? =
        pool == "reserve" and
          assessment["reversible"] == false and
          (is_nil(item_due_ms) or item_due_ms <= now_ms + @quiet_pierce_irreversible_due_ms)

      imminent_due? or irreversible_emergency?
    end
  end

  defp quiet_hours_pierce?(_, _, _), do: false

  defp next_quiet_hours_end_ms(timezone, ts_ms) when is_binary(timezone) and is_integer(ts_ms) do
    with {:ok, utc} <- DateTime.from_unix(ts_ms, :millisecond),
         {:ok, local} <- DateTime.shift_zone(utc, timezone),
         true <- local.hour >= @quiet_start_hour or local.hour < @quiet_end_hour do
      wake_date =
        if local.hour >= @quiet_start_hour,
          do: Date.add(DateTime.to_date(local), 1),
          else: DateTime.to_date(local)

      wake_local =
        case DateTime.new(wake_date, Time.new!(@quiet_end_hour, 0, 0), timezone) do
          {:ok, dt} -> dt
          {:ambiguous, dt, _} -> dt
          {:gap, _before, after_dt} -> after_dt
          _ -> nil
        end

      with %DateTime{} <- wake_local,
           {:ok, wake_utc} <- DateTime.shift_zone(wake_local, "Etc/UTC"),
           wake_ms when wake_ms > ts_ms <- DateTime.to_unix(wake_utc, :millisecond) do
        wake_ms
      else
        _ -> nil
      end
    else
      _ -> nil
    end
  end

  @doc false
  def due_wake_for(matter, assessment, now_ms, timezone \\ nil) do
    if ProactiveAttentionSource.confirmed_calendar_matter?(matter) and
         ((assessment || %{})["role"] == "calendar" or
            ProactiveAttentionSource.started_calendar_event?(matter, now_ms)) do
      nil
    else
      due_wake(assessment, now_ms, timezone)
    end
  end

  # When a matter with a due time is judged again: staged lead-time wakes so
  # multi-day `role: "act"` obligations wake 3 days ahead, 24h ahead, 6h ahead
  # (or 7d for irreversible via reserve_window_at), and finally at the due time.
  # Non-act roles (e.g. calendar) keep the reserve-window + due-time schedule.
  defp due_wake(assessment, now_ms, timezone) do
    with {:ok, due, _offset} <- DateTime.from_iso8601((assessment || %{})["due"] || ""),
         due_ms when due_ms > now_ms <- DateTime.to_unix(due, :millisecond) do
      act? = (assessment || %{})["role"] == "act"

      candidates =
        [
          MailInteraction.reserve_window_at(assessment, now_ms),
          if(act? and due_ms - now_ms > 3 * 86_400_000, do: due_ms - 3 * 86_400_000),
          if(act? and due_ms - now_ms > 30 * 3_600_000, do: due_ms - 86_400_000),
          if(act? and due_ms - now_ms > 6 * 3_600_000, do: due_ms - 6 * 3_600_000),
          due_ms
        ]
        |> Enum.filter(&(is_integer(&1) and &1 > now_ms))

      case Enum.min(candidates, fn -> nil end) do
        wake_ms when is_integer(wake_ms) ->
          align_wake_out_of_quiet_hours(wake_ms, due_ms, timezone)

        nil ->
          nil
      end
    else
      _ -> nil
    end
  end

  defp align_wake_out_of_quiet_hours(wake_ms, due_ms, timezone) do
    if local_quiet_timezone?(timezone) and due_ms - wake_ms > @quiet_pierce_due_ms do
      case next_quiet_hours_end_ms(timezone, wake_ms) do
        morning_ms when is_integer(morning_ms) ->
          min(morning_ms, due_ms - @quiet_pierce_due_ms)

        _ ->
          wake_ms
      end
    else
      wake_ms
    end
  end

  @doc false
  def synthetic_clock_due?(due_iso, %DateTime{} = now, matter) when is_binary(due_iso) do
    case DateTime.from_iso8601(due_iso) do
      {:ok, due_dt, _offset} ->
        refs =
          [now, ProactiveAttentionSource.age_from(matter), parse_matter_arrived_at(matter)]
          |> Enum.filter(&match?(%DateTime{}, &1))

        Enum.any?(refs, &matches_clock?(due_dt, &1))

      _ ->
        false
    end
  end

  def synthetic_clock_due?(_due_iso, _now, _matter), do: false

  defp parse_matter_arrived_at(%{"arrivedAt" => %DateTime{} = dt}), do: dt

  defp parse_matter_arrived_at(%{"arrivedAt" => iso}) when is_binary(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, dt, _offset} -> dt
      _ -> nil
    end
  end

  defp parse_matter_arrived_at(_), do: nil

  defp matches_clock?(%DateTime{} = due, %DateTime{} = ref) do
    diff = abs(DateTime.diff(due, ref, :second))
    diff <= 5 and (due.second != 0 or elem(due.microsecond, 0) != 0 or diff == 0)
  end

  @doc false
  def parse_due(due, timezone \\ "Etc/UTC")

  def parse_due(due, timezone) when is_binary(due) do
    trimmed = String.trim(due)

    case DateTime.from_iso8601(trimmed) do
      {:ok, at, _offset} ->
        DateTime.to_iso8601(at)

      {:error, _} ->
        case Date.from_iso8601(trimmed) do
          {:ok, date} ->
            tz = if is_binary(timezone) and timezone != "", do: timezone, else: "Etc/UTC"

            local =
              case DateTime.new(date, ~T[18:00:00], tz) do
                {:ok, dt} -> dt
                {:ambiguous, dt, _} -> dt
                {:gap, _before, after_dt} -> after_dt
                _ -> DateTime.new!(date, ~T[18:00:00], "Etc/UTC")
              end

            local
            |> DateTime.shift_zone!("Etc/UTC")
            |> DateTime.to_iso8601()

          {:error, _} ->
            nil
        end
    end
  end

  def parse_due(_, _timezone), do: nil
end
