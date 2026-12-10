defmodule SalixIM.MailInteraction do
  @moduledoc "Bounded mail interaction values owned by the Home Conversation."
  @key "mail_interactions"
  @limit 128
  @max_bytes 256_000
  @stale_evict_ms 14 * 24 * 60 * 60 * 1000
  @recent_detail_ms 7 * 24 * 60 * 60 * 1000
  @automatic_stale_evict_ms 3 * 24 * 60 * 60 * 1000
  @max_reason_chars 200

  # Two budgets per owner, each split into an ordinary pool and a reserve.
  # Automatic handoffs wake the Router with evidence; their daily cap bounds
  # its cost. Notifications are the Router's decisions to interrupt the owner
  # about an automatic matter; they bound a Router that is wrong about what
  # must be known now. A decision to stay quiet spends no notification.
  # Replies and reminders the owner asked for are not automatic and are not
  # limited.
  #
  # Only a reserve-eligible matter (`reserve_eligible?/2`) may spend the
  # reserve, and only after the ordinary pool is closed; it also skips the
  # notification spacing. Eligibility is checked again at each spend from the
  # stored assessment, never taken from the caller's `pool` alone, and an
  # urgency label never grants it.
  #
  # A login or verification code (`"pool" => "code"`, with `code` true in the
  # stored assessment) spends its own cap instead of the ordinary pools and
  # the reserve: a code lapses in minutes, so it cannot wait for spacing, and
  # a run of codes must not use up what other matters need that day.
  #
  # A high-signal proactive insight (`"pool" => "signal"`, with `signal` true
  # in the stored assessment) spends its own strict cap (at most two
  # notifications in 24 hours, spaced two hours apart) instead of the ordinary
  # pools or the reserve, so non-obligation insights cannot spam or starve
  # urgent reminders.
  #
  # Owner-initiated agent stops (`account_id` in `@agent_accounts`: Tasks and
  # still.fail station chats) spend their own pools instead of the passive
  # inbox budgets: `"agent"` for ordinary agent stops (high cap, no spacing)
  # and `"agent_code"` (with `code` true in the stored assessment) for expiring
  # interactive agent cards (login, vault/secret approval, sign-in, device
  # grant) so active agent work neither starves nor is starved by external
  # inbox mail/Slack/GitHub traffic or email OTP limits.
  # A pre-meeting brief (`"pool" => "prep"`, with `prep` true in the stored
  # assessment) spends its own unspaced pool so product insights in `signal`
  # never starve meeting prep and back-to-back meetings can all receive briefs.
  @window_ms 24 * 60 * 60 * 1000
  # Short TTL for an in-flight automatic handoff reservation before the Router
  # commits `notify`, `quiet`, `handled`, `snooze`, or `failed`.
  @inflight_ttl_ms 90 * 1000
  # Each entry specifies {persisted metadata field, minimum spacing in ms, daily cap}.
  @budgets %{
    ordinary: %{handoff: {"sent_at", 0, 12}, notification: {"notified_at", 30 * 60 * 1000, 5}},
    reserve: %{handoff: {"reserve_sent_at", 0, 6}, notification: {"reserve_notified_at", 0, 4}},
    code: %{handoff: {"code_sent_at", 0, 6}, notification: {"code_notified_at", 0, 6}},
    prep: %{handoff: {"prep_sent_at", 0, 12}, notification: {"prep_notified_at", 0, 8}},
    signal: %{
      handoff: {"signal_sent_at", 0, 4},
      notification: {"signal_notified_at", 2 * 60 * 60 * 1000, 2}
    },
    agent: %{handoff: {"agent_sent_at", 0, 120}, notification: {"agent_notified_at", 0, 30}},
    agent_code: %{
      handoff: {"agent_code_sent_at", 0, 40},
      notification: {"agent_code_notified_at", 0, 40}
    }
  }
  @agent_accounts ~w(station_task task)
  @stillfail_notification_levels ~w(off action_needed issues all)
  @default_stillfail_notification_level "action_needed"
  # The action window of the reserve:
  # - Reversible costs: overdue by at most 2h to due within 6h (so loose next-day
  #   or day-old reversible items stay in the ordinary spaced pool).
  # - Irreversible costs: overdue by at most 24h to due within 72h, or undated
  #   irreversible threats (e.g. an unrecognized sign-in).
  @reserve_window_ms 6 * 60 * 60 * 1000
  @reserve_reversible_overdue_ms 2 * 60 * 60 * 1000
  @reserve_irreversible_ms 72 * 60 * 60 * 1000
  @reserve_irreversible_overdue_ms 24 * 60 * 60 * 1000

  def entries(conversation), do: get_in(conversation, ["metadata", @key]) || %{}
  def key(account, thread), do: Jason.encode!([account, thread])

  # The owner's switch for automatic messages lives beside their budget. An
  # absent preference is on; an explicit off stays until the owner turns it on.
  def enabled?(conversation, owner),
    do: get_in(conversation, ["metadata", "proactive", owner, "enabled"]) != false

  def configure(conversation, owner, enabled, request_id, timestamp)
      when is_binary(owner) and is_boolean(enabled) and is_binary(request_id) and
             byte_size(request_id) in 1..128 do
    owners = get_in(conversation, ["metadata", "proactive"]) || %{}
    current = owners[owner] || %{}

    cond do
      current["request_id"] == request_id and current["enabled"] != enabled ->
        {:error, :mail_request_conflict}

      current["request_id"] == request_id ->
        conversation

      map_size(owners) >= 16 and not Map.has_key?(owners, owner) ->
        {:error, :mail_tracking_capacity}

      true ->
        preference =
          Map.merge(current, %{
            "enabled" => enabled,
            "request_id" => request_id,
            "revision" => (current["revision"] || 0) + 1
          })

        conversation
        |> put_owner(owners, owner, preference)
        |> Map.put("updated_at", timestamp)
    end
  end

  def configure(_, _, _, _, _), do: {:error, :invalid_proactive_settings}

  @doc "Valid proactive notification levels for still.fail station chats, from quietest to broadest."
  def stillfail_notification_levels, do: @stillfail_notification_levels

  @doc "The owner's still.fail proactive notification level; defaults to `\"action_needed\"`."
  def stillfail_notification_level(conversation, owner) do
    case get_in(conversation, ["metadata", "proactive", owner, "stillfail_notification_level"]) do
      level when level in @stillfail_notification_levels -> level
      _ -> @default_stillfail_notification_level
    end
  end

  @doc "Whether a still.fail proactive notification level admits the given stop kind (`need`, `failed`, `done`)."
  def stillfail_notification_allows?("off", _kind), do: false
  def stillfail_notification_allows?("action_needed", "need"), do: true
  def stillfail_notification_allows?("action_needed", _kind), do: false
  def stillfail_notification_allows?("issues", kind) when kind in ~w(need failed), do: true
  def stillfail_notification_allows?("issues", _kind), do: false
  def stillfail_notification_allows?("all", kind) when kind in ~w(need failed done), do: true
  def stillfail_notification_allows?(_, _), do: false

  def configure_stillfail_notifications(conversation, owner, level, request_id, timestamp)
      when is_binary(owner) and level in @stillfail_notification_levels and
             is_binary(request_id) and byte_size(request_id) in 1..128 do
    owners = get_in(conversation, ["metadata", "proactive"]) || %{}
    current = owners[owner] || %{}

    cond do
      current["stillfail_request_id"] == request_id and
          current["stillfail_notification_level"] != level ->
        {:error, :mail_request_conflict}

      current["stillfail_request_id"] == request_id ->
        conversation

      map_size(owners) >= 16 and not Map.has_key?(owners, owner) ->
        {:error, :mail_tracking_capacity}

      true ->
        preference =
          Map.merge(current, %{
            "stillfail_notification_level" => level,
            "stillfail_request_id" => request_id,
            "revision" => (current["revision"] || 0) + 1
          })

        conversation
        |> put_owner(owners, owner, preference)
        |> Map.put("updated_at", timestamp)
    end
  end

  def configure_stillfail_notifications(_, _, _, _, _),
    do: {:error, :invalid_proactive_settings}

  defp put_owner(conversation, owners, owner, value),
    do:
      Map.put(
        conversation,
        "metadata",
        Map.put(conversation["metadata"] || %{}, "proactive", Map.put(owners, owner, value))
      )

  @pool_strings %{
    "ordinary" => :ordinary,
    "reserve" => :reserve,
    "code" => :code,
    "prep" => :prep,
    "signal" => :signal,
    "agent" => :agent,
    "agent_code" => :agent_code
  }
  @status_pools [:reserve, :prep, :signal, :agent, :agent_code]

  @doc "All configured budget pools."
  def pools, do: Map.keys(@budgets)

  @doc "Normalizes a pool atom or string to a known budget pool; unknown pools fall back to `:ordinary`."
  def normalize_pool(pool) when is_atom(pool) and is_map_key(@budgets, pool), do: pool
  def normalize_pool(pool) when is_binary(pool), do: Map.get(@pool_strings, pool, :ordinary)
  def normalize_pool(_pool), do: :ordinary

  @doc """
  Unified table-driven budget evaluator shared by pre-check, race re-read,
  status projection, and admission.

  Options:
    * `:include_inflight` (boolean, default `false`) — when `kind == :notification`,
      counts active short-TTL in-flight automatic handoffs (excluding `:exclude_key`).
    * `:exclude_key` — matter key excluded from in-flight counting.
    * `:standalone` (boolean, default `false`) — when `true` and `pool == :reserve`,
      inspects the reserve pool directly instead of ordinary-with-reserve-fallback.
  """
  def pool_budget(conversation, owner, pool, kind, now, opts \\ [])
      when kind in [:handoff, :notification] do
    pool_atom = normalize_pool(pool)

    cond do
      kind == :notification and Keyword.get(opts, :include_inflight, false) ->
        handoff_notification_selection(
          conversation,
          owner,
          now,
          pool_atom,
          Keyword.get(opts, :exclude_key)
        )
        |> elem(1)

      pool_atom == :reserve and not Keyword.get(opts, :standalone, false) ->
        pooled_budget(conversation, owner, kind, now, true) |> elem(1)

      true ->
        budget(conversation, owner, budget_for(pool_atom, kind), now, false)
    end
  end

  @doc """
  Projects all owner budget status maps directly from `@budgets` using `format/1`
  for `HomeMail.status/3` so status keys never drift from the budget table.
  """
  def budget_status(conversation, owner, now, format) when is_function(format, 1) do
    base = %{
      "automatic_budget" => format.(pool_budget(conversation, owner, :ordinary, :handoff, now)),
      "notification_budget" =>
        format.(pool_budget(conversation, owner, :ordinary, :notification, now))
    }

    Enum.reduce(@status_pools, base, fn pool, acc ->
      Map.put(acc, "#{pool}_budget", %{
        "handoff" =>
          format.(pool_budget(conversation, owner, pool, :handoff, now, standalone: true)),
        "notification" =>
          format.(pool_budget(conversation, owner, pool, :notification, now, standalone: true))
      })
    end)
  end

  def automatic_budget(conversation, owner, now, reserve \\ false),
    do:
      pool_budget(conversation, owner, if(reserve, do: :reserve, else: :ordinary), :handoff, now)

  def notification_budget(conversation, owner, now, reserve \\ false),
    do:
      pool_budget(
        conversation,
        owner,
        if(reserve, do: :reserve, else: :ordinary),
        :notification,
        now
      )

  def code_budget(conversation, owner, kind, now),
    do: pool_budget(conversation, owner, :code, kind, now)

  def prep_budget(conversation, owner, kind, now),
    do: pool_budget(conversation, owner, :prep, kind, now)

  def handoff_notification_budget(conversation, owner, pool, now, exclude_key \\ nil),
    do:
      pool_budget(conversation, owner, pool, :notification, now,
        include_inflight: true,
        exclude_key: exclude_key
      )

  def signal_budget(conversation, owner, kind, now),
    do: pool_budget(conversation, owner, :signal, kind, now)

  def agent_budget(conversation, owner, kind, now),
    do: pool_budget(conversation, owner, :agent, kind, now)

  def agent_code_budget(conversation, owner, kind, now),
    do: pool_budget(conversation, owner, :agent_code, kind, now)

  def reserve_budget(conversation, owner, kind, now),
    do: pool_budget(conversation, owner, :reserve, kind, now, standalone: true)

  @doc """
  Whether an assessment makes its matter reserve-eligible at `now` (Unix
  milliseconds): the owner must act (`role` `act`), there is a cost, and it
  lands inside the action window or cannot be undone and names no time.
  """
  def reserve_eligible?(assessment, now) when is_map(assessment) do
    with false <-
           assessment["signal"] == true or assessment["prep"] == true or
             assessment["junk"] == true,
         "act" <- assessment["role"],
         cost when is_binary(cost) and cost != "" <- assessment["cost"] do
      case DateTime.from_iso8601(assessment["due"] || "") do
        {:ok, due, _offset} ->
          left = DateTime.to_unix(due, :millisecond) - now

          {overdue, window} =
            if assessment["reversible"] == false,
              do: {@reserve_irreversible_overdue_ms, @reserve_irreversible_ms},
              else: {@reserve_reversible_overdue_ms, @reserve_window_ms}

          left >= -overdue and left <= window

        _ ->
          is_nil(assessment["due"]) and assessment["reversible"] == false
      end
    else
      _ -> false
    end
  end

  def reserve_eligible?(_assessment, _now), do: false

  @doc "When an eligible-later assessment enters the reserve window, or nil."
  def reserve_window_at(assessment, now) when is_map(assessment) do
    with {:ok, due, _offset} <- DateTime.from_iso8601(assessment["due"] || "") do
      window =
        if assessment["reversible"] == false,
          do: @reserve_irreversible_ms,
          else: @reserve_window_ms

      at = DateTime.to_unix(due, :millisecond) - window
      if at > now, do: at
    else
      _ -> nil
    end
  end

  def reserve_window_at(_assessment, _now), do: nil

  defp budget_for(pool, :handoff), do: @budgets[pool].handoff
  defp budget_for(pool, _kind), do: @budgets[pool].notification

  # A reserve-eligible matter can bypass ordinary spacing. It spends the
  # reserve only once the ordinary pool is full.
  defp pooled_budget(conversation, owner, kind, now, reserve) do
    ordinary = budget_for(:ordinary, kind)

    case {budget(conversation, owner, ordinary, now, reserve), reserve} do
      {{:open, _} = open, _} ->
        {ordinary, open}

      {{:closed, _} = closed, false} ->
        {ordinary, closed}

      {{:closed, ordinary_at}, true} ->
        reserve = budget_for(:reserve, kind)

        case budget(conversation, owner, reserve, now, false) do
          {:open, _} = open -> {reserve, open}
          {:closed, reserve_at} -> {reserve, {:closed, min(ordinary_at, reserve_at)}}
        end
    end
  end

  defp budget_selection(conversation, owner, kind, now, :reserve),
    do: pooled_budget(conversation, owner, kind, now, true)

  defp budget_selection(conversation, owner, kind, now, pool) do
    selected = budget_for(pool, kind)
    {selected, budget(conversation, owner, selected, now, false)}
  end

  defp budget(conversation, owner, {field, spacing, limit}, now, skip_spacing) do
    spacing = if skip_spacing, do: 0, else: spacing

    case spends(conversation, owner, field, now) do
      sent when length(sent) >= limit ->
        {:closed, max(Enum.at(sent, limit - 1) + @window_ms, hd(sent) + spacing)}

      [latest | _] when spacing > 0 and now - latest < spacing ->
        {:closed, latest + spacing}

      sent ->
        {:open, limit - length(sent)}
    end
  end

  defp handoff_notification_selection(conversation, owner, now, :reserve, exclude_key) do
    ordinary = budget_for(:ordinary, :notification)

    case budget_with_inflight(conversation, owner, ordinary, now, true, exclude_key) do
      {:open, _} = open ->
        {ordinary, open}

      {:closed, ordinary_at} ->
        reserve = budget_for(:reserve, :notification)

        case budget_with_inflight(conversation, owner, reserve, now, false, exclude_key) do
          {:open, _} = open -> {reserve, open}
          {:closed, reserve_at} -> {reserve, {:closed, min(ordinary_at, reserve_at)}}
        end
    end
  end

  defp handoff_notification_selection(conversation, owner, now, pool, exclude_key) do
    selected = budget_for(pool, :notification)
    {selected, budget_with_inflight(conversation, owner, selected, now, false, exclude_key)}
  end

  defp budget_with_inflight(
         conversation,
         owner,
         {field, spacing, limit},
         now,
         skip_spacing,
         exclude_key
       ) do
    spacing = if skip_spacing, do: 0, else: spacing
    persisted = spends(conversation, owner, field, now)
    inflight = inflight_spends(conversation, owner, field, now, exclude_key)
    total = length(persisted) + length(inflight)

    cap_reopen =
      if total >= limit do
        (Enum.map(persisted, &(&1 + @window_ms)) ++ Enum.map(inflight, &(&1 + @inflight_ttl_ms)))
        |> Enum.sort()
        |> Enum.at(total - limit)
      end

    spacing_reopen =
      if spacing > 0 do
        persisted_until =
          case persisted do
            [latest | _] when now - latest < spacing -> latest + spacing
            _ -> nil
          end

        inflight_until =
          case inflight do
            [latest | _] when now - latest < spacing ->
              min(latest + spacing, latest + @inflight_ttl_ms)

            _ ->
              nil
          end

        max_present(persisted_until, inflight_until)
      end

    case max_present(cap_reopen, spacing_reopen) do
      nil -> {:open, limit - total}
      reopen_at -> {:closed, reopen_at}
    end
  end

  defp max_present(nil, other), do: other
  defp max_present(other, nil), do: other
  defp max_present(a, b), do: max(a, b)

  # Newest first, only active in-flight reservations inside `@inflight_ttl_ms`.
  defp inflight_spends(conversation, owner, field, now, exclude_key) do
    case get_in(conversation, ["metadata", "proactive", owner, "inflight", field]) do
      %{} = map ->
        for {k, ts} <- map,
            k != exclude_key,
            is_integer(ts) and now - ts < @inflight_ttl_ms do
          ts
        end
        |> Enum.sort(:desc)

      _ ->
        []
    end
  end

  # Newest first, only spends inside the window. Other owners' values stay.
  defp spends(conversation, owner, field, now) do
    (get_in(conversation, ["metadata", "proactive", owner, field]) || [])
    |> Enum.filter(&(is_integer(&1) and now - &1 < @window_ms))
    |> Enum.sort(:desc)
  end

  defp record_spend(conversation, owner, {field, _spacing, limit}, now) do
    update_owner_proactive(conversation, owner, fn owner_map ->
      sent = Enum.take([now | spends(conversation, owner, field, now)], limit)
      Map.put(owner_map, field, sent)
    end)
  end

  defp record_inflight(conversation, owner, {notif_field, _spacing, _limit}, key, now) do
    update_owner_proactive(conversation, owner, fn owner_map ->
      inflight =
        owner_map
        |> Map.get("inflight")
        |> prune_inflight(now, key)
        |> Map.update(notif_field, %{key => now}, &Map.put(&1, key, now))

      Map.put(owner_map, "inflight", inflight)
    end)
  end

  defp clear_inflight(conversation, owner, key, now) do
    case get_in(conversation, ["metadata", "proactive", owner, "inflight"]) do
      %{} = raw ->
        pruned = prune_inflight(raw, now, key)

        if pruned == raw do
          conversation
        else
          update_owner_proactive(conversation, owner, fn owner_map ->
            if map_size(pruned) == 0,
              do: Map.delete(owner_map, "inflight"),
              else: Map.put(owner_map, "inflight", pruned)
          end)
        end

      _ ->
        conversation
    end
  end

  defp prune_inflight(%{} = inflight, now, drop_key) do
    inflight
    |> Enum.reduce(%{}, fn {field, entries}, acc ->
      kept =
        case entries do
          %{} = map ->
            for {k, ts} <- map,
                k != drop_key,
                is_integer(ts) and now - ts < @inflight_ttl_ms,
                into: %{} do
              {k, ts}
            end

          _ ->
            %{}
        end

      if map_size(kept) == 0, do: acc, else: Map.put(acc, field, kept)
    end)
  end

  defp prune_inflight(_other, _now, _drop_key), do: %{}

  defp update_owner_proactive(conversation, owner, fun) do
    owners = get_in(conversation, ["metadata", "proactive"]) || %{}

    if map_size(owners) >= 16 and not Map.has_key?(owners, owner) do
      {:error, :mail_tracking_capacity}
    else
      put_owner(conversation, owners, owner, fun.(owners[owner] || %{}))
    end
  end

  @doc """
  Plans one command and stores its pending value in the conversation. A new
  automatic message spends its budget in the same write.
  """
  def reserve(conversation, owner, command, now, timestamp, opts \\ []) do
    current = entries(conversation)[command["key"]]

    case plan(conversation, owner, command, now, opts) do
      {:ok, :unchanged} ->
        conversation

      {:ok, next} ->
        with %{} = updated <- commit(conversation, command["key"], next, timestamp, now, opts) do
          if next == current do
            updated
          else
            apply_proactive_accounting(updated, conversation, owner, command, current, now)
          end
        end

      error ->
        error
    end
  end

  defp apply_proactive_accounting(updated, conversation, owner, command, current, now) do
    key = command["key"]

    case automatic_charge(conversation, owner, command, current, now) do
      {:direct_home, selected, notif_selected} ->
        with %{} = spent <- record_spend(updated, owner, selected, now),
             %{} = spent <- record_spend(spent, owner, notif_selected, now) do
          clear_inflight(spent, owner, key, now)
        end

      {:handoff, selected, _status, notif_selected} ->
        with %{} = spent <- record_spend(updated, owner, selected, now) do
          if is_tuple(notif_selected) do
            record_inflight(spent, owner, notif_selected, key, now)
          else
            clear_inflight(spent, owner, key, now)
          end
        end

      {:notification, selected, _status} ->
        with %{} = spent <- record_spend(updated, owner, selected, now) do
          clear_inflight(spent, owner, key, now)
        end

      nil ->
        if command["action"] in ~w(quiet handled snooze failed close_advice present) do
          clear_inflight(updated, owner, key, now)
        else
          updated
        end
    end
  end

  # The caller's pool asks for the reserve; the stored assessment must still
  # earn it now.
  defp reserve?(value, now),
    do: value["pool"] == "reserve" and reserve_eligible?(value["assessment"], now)

  # A code spends the code pool only when its stored assessment says it is one.
  defp code?(value),
    do: value["pool"] == "code" and get_in(value, ["assessment", "code"]) == true

  # A pre-meeting brief spends the prep pool only when its stored assessment says it is one.
  defp prep?(value),
    do: value["pool"] == "prep" and get_in(value, ["assessment", "prep"]) == true

  # A signal spends the signal pool only when its stored assessment says it is one.
  defp signal?(value),
    do: value["pool"] == "signal" and get_in(value, ["assessment", "signal"]) == true

  # Agent pools are valid only for owner-initiated agent accounts (`station_task`
  # and `task`), anchored to the stored `account_id` once a matter exists.
  defp agent_account?(command, current) do
    account = (is_map(current) and current["account_id"]) || command["account_id"]
    account in @agent_accounts
  end

  defp agent?(value, current),
    do: value["pool"] == "agent" and agent_account?(value, current)

  defp agent_code?(value, current),
    do:
      value["pool"] == "agent_code" and agent_account?(value, current) and
        get_in(value, ["assessment", "code"]) == true

  defp automatic_present?(command),
    do: command["automatic"] == true and command["action"] == "present"

  # A notification is recorded once per observation. `notify` keeps the
  # generation, so a retry under a new `request_id` (after an uncertain result)
  # would otherwise spend the notification budget again. While the matter's
  # latest command is that `notify` at the same generation, nothing changed
  # since: the retry returns the recorded decision and spends nothing. A new
  # handoff, observation or decision changes the latest command, so a later
  # `notify` is a new notification.
  defp renotify?(command, current) do
    command["action"] == "notify" and is_map(current) and
      command["generation"] == current["generation"] and
      match?(%{"action" => "notify"}, current["last_command"]) and
      current["last_command"]["generation"] == current["generation"] and
      match?(%{"decision" => "notify"}, current["decision"])
  end

  # The stored matter, not the caller, says whether a notification is automatic.
  defp automatic_notify?(command, current),
    do: command["action"] == "notify" and is_map(current) and current["automatic"] == true

  defp automatic_charge(conversation, owner, command, current, now) do
    cond do
      automatic_present?(command) ->
        pool = budget_pool(command, current, now)
        {selected, handoff_status} = budget_selection(conversation, owner, :handoff, now, pool)

        cond do
          is_map(command["direct_home"]) and pool in [:agent, :agent_code] ->
            {:handoff, selected, handoff_status, nil}

          is_map(command["direct_home"]) ->
            {notif_selected, notif_status} =
              handoff_notification_selection(conversation, owner, now, pool, command["key"])

            case {handoff_status, notif_status} do
              {{:closed, _}, _} ->
                {:handoff, selected, handoff_status, nil}

              {_, {:closed, _}} ->
                {:notification, notif_selected, notif_status}

              _ ->
                {:direct_home, selected, notif_selected}
            end

          true ->
            {notif_selected, notif_status} =
              handoff_notification_selection(conversation, owner, now, pool, command["key"])

            case {handoff_status, notif_status} do
              {{:closed, _}, _} ->
                {:handoff, selected, handoff_status, nil}

              {_, {:closed, _}} ->
                {:notification, notif_selected, notif_status}

              _ ->
                {:handoff, selected, handoff_status, notif_selected}
            end
        end

      automatic_notify?(command, current) ->
        {selected, status} =
          budget_selection(
            conversation,
            owner,
            :notification,
            now,
            budget_pool(current, current, now)
          )

        {:notification, selected, status}

      true ->
        nil
    end
  end

  defp budget_pool(value, current, now) do
    cond do
      agent_code?(value, current) -> :agent_code
      agent?(value, current) -> :agent
      code?(value) -> :code
      prep?(value) -> :prep
      signal?(value) -> :signal
      reserve?(value, now) -> :reserve
      true -> :ordinary
    end
  end

  defp automatic_budget_error(conversation, owner, command, current, now) do
    case automatic_charge(conversation, owner, command, current, now) do
      {:handoff, _selected, {:closed, _}, _notif} ->
        {:error, :proactive_budget_exhausted}

      {:notification, _selected, {:closed, _}} ->
        {:error, :proactive_notification_budget_exhausted}

      _ ->
        nil
    end
  end

  def plan(conversation, owner, command, now, opts \\ []) do
    values = entries(conversation)
    key = command["key"]
    current = values[key]
    protected_keys = Keyword.get(opts, :protected_keys, :loop_requests_only)

    cond do
      not is_binary(key) or byte_size(key) > 600 ->
        {:error, :invalid_mail_source}

      is_map(current) and current["owner_id"] != owner ->
        {:error, :mail_owner_mismatch}

      is_map(current) and current["pending"] != nil ->
        if current["pending"]["command"] == command,
          do: {:ok, current},
          else: {:error, :mail_operation_pending}

      is_map(current) and current["request_id"] == command["request_id"] ->
        if same_command?(current["last_command"], command),
          do: {:ok, :unchanged},
          else: {:error, :mail_request_conflict}

      renotify?(command, current) ->
        {:ok, :unchanged}

      automatic_present?(command) and not enabled?(conversation, owner) ->
        {:error, :proactive_disabled}

      command["action"] == "close_advice" and not enabled?(conversation, owner) ->
        {:error, :proactive_disabled}

      not is_binary(command["request_id"]) or byte_size(command["request_id"]) not in 1..128 ->
        {:error, :mail_request_id_required}

      is_nil(current) and command["action"] not in ~w(present track) ->
        {:error, :mail_source_not_found}

      is_map(current) and command["generation"] != current["generation"] ->
        {:error, :mail_source_changed}

      command["action"] == "close_advice" and not close_advice_eligible?(current) ->
        {:error, :mail_close_advice_not_eligible}

      is_map(current) and current["state"] == "handled" and command["action"] in ~w(present track) and
          command["message_id"] == current["message_id"] ->
        {:error, :mail_source_handled}

      budget_error = automatic_budget_error(conversation, owner, command, current, now) ->
        budget_error

      is_nil(current) and map_size(values) >= @limit and
          evictable(values, now, protected_keys) == [] ->
        {:error, :mail_tracking_capacity}

      true ->
        transition(current, owner, command, now)
    end
  end

  defp transition(current, owner, command, now) do
    base =
      current ||
        Map.merge(
          Map.take(command, ~w(account_id thread_id message_id subject source_url read)),
          %{
            "owner_id" => owner,
            "generation" => 0,
            "state" => "active",
            "delegate_request_id" => SalixStore.Ids.new_message_id()
          }
        )

    base =
      if (base["state"] == "handled" or
            (is_binary(base["task_id"]) and command["retire_task_id"] == base["task_id"])) and
           command["action"] in ~w(present track) and
           command["message_id"] != base["message_id"] do
        base
        |> Map.put("task_id", nil)
        |> Map.put("delegate_request_id", SalixStore.Ids.new_message_id())
      else
        base
      end

    base =
      if is_nil(base["task_id"]) and is_binary(command["task_id"]),
        do: Map.put(base, "task_id", command["task_id"]),
        else: base

    action = command["action"]

    valid =
      case action do
        "present" ->
          is_map(command["direct_home"]) or
            (is_binary(command["text"]) and byte_size(command["text"]) in 1..8000)

        "snooze" ->
          is_integer(command["run_at"]) and command["run_at"] > 0

        "handled" ->
          true

        "close_advice" ->
          is_binary(command["text"]) and byte_size(command["text"]) in 1..4000

        "track" ->
          true

        "failed" ->
          is_binary(command["error"])

        "quiet" ->
          true

        "notify" ->
          true

        "link_task" ->
          is_binary(command["task_id"])

        _ ->
          false
      end

    if valid do
      state =
        case action do
          "handled" -> "handled"
          "close_advice" -> "handled"
          "snooze" -> "snoozed"
          "failed" -> "failed"
          "quiet" -> "quiet"
          "link_task" -> base["state"]
          "notify" -> base["state"]
          _ -> "active"
        end

      {schedule_id, run_at, old_schedule} =
        case action do
          "snooze" -> {SalixStore.Ids.new_schedule_id(), command["run_at"], base["schedule_id"]}
          # Linking a Task or notifying keeps a pending recheck.
          action when action in ~w(link_task notify) -> {base["schedule_id"], base["run_at"], nil}
          _ -> {nil, nil, base["schedule_id"]}
        end

      due_wakeup? = action == "present" and is_binary(command["due_schedule_id"])
      base_junk? = get_in(base, ["assessment", "junk"]) == true

      next_automatic =
        cond do
          action != "present" ->
            base["automatic"]

          due_wakeup? ->
            command["automatic"] == true or
              (base["automatic"] == true and is_nil(base["decision"]))

          true ->
            command["automatic"] == true
        end

      next_assessment =
        cond do
          action != "present" ->
            base["assessment"]

          due_wakeup? ->
            (command["assessment"] || base["assessment"])
            |> compact_assessment(:active)
            |> then(fn
              %{} = a when base_junk? -> Map.put(a, "junk", true)
              nil when base_junk? -> %{"junk" => true}
              other -> other
            end)

          true ->
            compact_assessment(command["assessment"], :active)
        end

      next =
        Map.merge(base, %{
          # Linking a Task or recording a notification keeps the generation, so a
          # pending recheck scheduled at that generation still fires.
          "generation" => base["generation"] + if(action in ~w(link_task notify), do: 0, else: 1),
          "state" => state,
          "error" => command["error"],
          "task_id" => if(action == "link_task", do: command["task_id"], else: base["task_id"]),
          "request_id" => command["request_id"],
          "last_command" => compact_command(command),
          "followup_reason" =>
            if(action == "snooze",
              do: command["reason"] || base["followup_reason"],
              else: base["followup_reason"]
            ),
          "message_id" => command["message_id"] || base["message_id"],
          "subject" => command["subject"] || base["subject"],
          "source_url" => command["source_url"] || base["source_url"],
          "read" => command["read"] || base["read"],
          "run_at" => run_at,
          "schedule_id" => schedule_id,
          # When the matter last changed, for the owner's notebook.
          "changed_at" => now,
          # Whether the latest handoff was automatic. The Router's decision on
          # an automatic matter spends the notification budget.
          "automatic" => next_automatic,
          "urgency" =>
            if(action == "present",
              do: command["urgency"] || if(due_wakeup?, do: base["urgency"]),
              else: base["urgency"]
            ),
          # The pool the latest automatic handoff may spend: the Router's
          # notification on a reserve-eligible matter may use the reserve.
          "pool" =>
            if(action == "present",
              do: command["pool"] || if(due_wakeup?, do: base["pool"]),
              else: base["pool"]
            ),
          # What happens if the owner does nothing, and the earlier matter this
          # one continues, as the latest automatic handoff judged them.
          "assessment" => next_assessment,
          "continues" =>
            if(action == "present",
              do: compact_continues(command["continues"]) || compact_continues(base["continues"]),
              else: compact_continues(base["continues"])
            ),
          # The latest Loop wakes on this matter, so a redelivered older wake is
          # recognized as a duplicate instead of re-presenting the matter.
          "loop_requests" =>
            if(String.starts_with?(command["request_id"] || "", "loop:"),
              do: Enum.take(Enum.uniq([command["request_id"] | base["loop_requests"] || []]), 8),
              else: base["loop_requests"]
            ),
          # The Router's latest decision and its reason, shown to the owner.
          "decision" =>
            cond do
              action in ~w(notify quiet) ->
                %{
                  "decision" => action,
                  "reason" => clip_text(command["reason"], @max_reason_chars),
                  "decided_at" => now
                }

              action == "present" and is_map(command["direct_home"]) ->
                %{
                  "decision" => "notify",
                  "reason" =>
                    clip_text(command["direct_home"]["reason"], @max_reason_chars) ||
                      "direct_station_task",
                  "decided_at" => now
                }

              # A new handoff awaits a new decision.
              action == "present" ->
                nil

              true ->
                base["decision"]
            end,
          "home_message_id" =>
            if(action in ~w(handled close_advice), do: nil, else: base["home_message_id"]),
          "resolution" =>
            cond do
              action in ~w(handled close_advice) and is_map(command["resolution"]) ->
                compact_resolution(
                  Map.merge(command["resolution"], %{
                    "advice_closed" => action == "close_advice",
                    "closed_at" => now
                  })
                )

              action == "close_advice" ->
                %{"advice_closed" => true, "closed_at" => now}

              action == "present" ->
                nil

              true ->
                base["resolution"]
            end,
          "pending" => %{"command" => command, "old_schedule_id" => old_schedule}
        })
        |> maybe_put_entry_field("channel", command["channel"] || base["channel"])
        |> then(fn map ->
          if action == "present", do: Map.delete(map, "presented_seq"), else: map
        end)

      {:ok, next}
    else
      {:error, :invalid_mail_action}
    end
  end

  @doc false
  def near_capacity?(conversation, command \\ nil) do
    values = entries(conversation)
    command_bytes = if is_map(command), do: byte_size(Jason.encode!(command)), else: 0

    map_size(values) >= @limit - 1 or
      byte_size(Jason.encode!(values)) + command_bytes * 2 + 8_192 >= @max_bytes
  end

  @doc false
  def active_watched_keys(agent_id, owner) when is_binary(agent_id) and is_binary(owner) do
    case SalixStore.Loops.proactive_monitors(agent_id) do
      {:ok, rows} ->
        for %{"status" => "active", "config" => config} <- rows,
            watch_owner(config) == owner,
            is_binary(config["source_ref"]),
            into: MapSet.new(),
            do: key(watch_source_account(config["source"] || %{}), config["source_ref"])

      _ ->
        :unavailable
    end
  end

  def active_watched_keys(_agent_id, _owner), do: :unavailable

  defp watch_owner(config) when is_map(config) do
    get_in(config, ["comma_proactive", "user_id"]) || get_in(config, ["comma_mail", "user_id"])
  end

  defp watch_owner(_config), do: nil

  defp watch_source_account(%{"tool" => "recommendation.read", "arguments" => args})
       when is_map(args),
       do: args["source_id"] || "internal"

  defp watch_source_account(%{"tool" => tool}) when tool in ~w(web.search web.read_pages),
    do: "web"

  defp watch_source_account(read) when is_map(read),
    do: get_in(read, ["arguments", "connected_account_id"]) || "internal"

  defp watch_source_account(_read), do: "internal"

  def commit(conversation, key, value, timestamp, now \\ nil, opts \\ []) do
    protected_keys = Keyword.get(opts, :protected_keys, :loop_requests_only)

    values =
      conversation
      |> entries()
      |> Map.put(key, value)
      |> compact_entries(now)
      |> fit(key, now, protected_keys)

    metadata = Map.put(conversation["metadata"] || %{}, @key, values)

    if map_size(values) <= @limit and byte_size(Jason.encode!(values)) <= @max_bytes,
      do: conversation |> Map.put("metadata", metadata) |> Map.put("updated_at", timestamp),
      else: {:error, :mail_tracking_capacity}
  end

  # Every commit eagerly compacts finalized entries in place (digesting legacy
  # `last_command`, trimming `continues` to `subject`, stripping verbose prose
  # and recipes from settled/stale automatic matters, and omitting empty keys)
  # so active conversations stay far below the 256 KB ceiling instead of parking
  # against it. When the store is still full, eviction drops Tier-1 settled
  # matters (handled, quiet or failed, with nothing pending, no Schedule, no
  # Task, and not actively watched) oldest first; then Tier-2 stale matters
  # untouched for at least 14 days (unlinked active matters or settled matters
  # retaining an old task_id, excluding active watches and owned `task` matters
  # still awaiting a `left:` leave observation); and finally Tier-3 unlinked
  # automatic active reminders untouched for at least 3 days (never manual
  # matters, never pending, scheduled, task-linked, watched, or awaiting-leave
  # `task` matters). When active watch lookup is `:unavailable`, eviction fails
  # closed across every tier rather than dropping a potentially watched matter.
  defp fit(values, key, now, protected_keys) do
    if fits?(values) do
      values
    else
      evict_until_fits(values, key, now, protected_keys)
    end
  end

  defp evict_until_fits(values, key, now, protected_keys) do
    if fits?(values) do
      values
    else
      case values |> Map.delete(key) |> evictable(now, protected_keys) do
        [oldest | _] ->
          values |> Map.delete(oldest) |> evict_until_fits(key, now, protected_keys)

        [] ->
          values
      end
    end
  end

  defp fits?(values),
    do: map_size(values) <= @limit and byte_size(Jason.encode!(values)) <= @max_bytes

  defp evictable(values, now, protected_keys) do
    tier1 =
      values
      |> Enum.filter(fn {key, value} -> tier1_evictable?(key, value, protected_keys) end)
      |> Enum.sort_by(fn {_key, value} -> value["changed_at"] || 0 end)
      |> Enum.map(&elem(&1, 0))

    if tier1 != [] or not is_integer(now) do
      tier1
    else
      tier2 =
        values
        |> Enum.filter(fn {key, value} -> tier2_evictable?(key, value, now, protected_keys) end)
        |> Enum.sort_by(fn {_key, value} -> value["changed_at"] || 0 end)
        |> Enum.map(&elem(&1, 0))

      if tier2 != [] do
        tier2
      else
        values
        |> Enum.filter(fn {key, value} -> tier3_evictable?(key, value, now, protected_keys) end)
        |> Enum.sort_by(fn {_key, value} -> value["changed_at"] || 0 end)
        |> Enum.map(&elem(&1, 0))
      end
    end
  end

  defp tier1_evictable?(key, value, protected_keys) when is_map(value) do
    value["state"] in ~w(handled quiet failed) and is_nil(value["pending"]) and
      is_nil(value["schedule_id"]) and is_nil(value["task_id"]) and
      not watched_entry?(key, value, protected_keys)
  end

  defp tier1_evictable?(_key, _value, _protected_keys), do: false

  defp tier2_evictable?(key, value, now, protected_keys) when is_map(value) and is_integer(now) do
    changed_at = value["changed_at"]

    is_nil(value["pending"]) and is_nil(value["schedule_id"]) and
      not watched_entry?(key, value, protected_keys) and
      not pending_task_leave?(value) and
      is_integer(changed_at) and now - changed_at >= @stale_evict_ms and
      ((value["state"] == "active" and is_nil(value["task_id"])) or
         value["state"] in ~w(handled quiet failed))
  end

  defp tier2_evictable?(_key, _value, _now, _protected_keys), do: false

  defp tier3_evictable?(key, value, now, protected_keys) when is_map(value) and is_integer(now) do
    changed_at = value["changed_at"]

    value["state"] == "active" and value["automatic"] == true and
      is_nil(value["pending"]) and is_nil(value["schedule_id"]) and is_nil(value["task_id"]) and
      not watched_entry?(key, value, protected_keys) and
      not pending_task_leave?(value) and
      is_integer(changed_at) and now - changed_at >= @automatic_stale_evict_ms
  end

  defp tier3_evictable?(_key, _value, _now, _protected_keys), do: false

  defp watched_entry?(key, _value, %MapSet{} = protected), do: MapSet.member?(protected, key)
  defp watched_entry?(_key, _value, :unavailable), do: true

  defp watched_entry?(_key, value, :loop_requests_only),
    do: is_list(value["loop_requests"]) and value["loop_requests"] != []

  defp watched_entry?(_key, _value, _other), do: true

  # `ProactiveTask` relies on `["task", task_id]` keeping its non-`left:`
  # observation until the Task leaves escalated/failed (`DOMAIN_CONCEPTS.md:3308`).
  defp pending_task_leave?(value) do
    value["account_id"] == "task" and
      not String.starts_with?(value["message_id"] || "", "left:")
  end

  # Compact idempotency witness for `last_command`: preserves the small fields
  # read by Home/Notebook (`action`, `generation`, `request_id`) plus a
  # deterministic canonical JSON SHA-256 digest of the full command for exact
  # replay/conflict checks without persisting duplicate multi-KB payloads.
  # Idempotency witness only; not a security or authenticity boundary.
  defp compact_command(
         %{
           "action" => _,
           "generation" => _,
           "request_id" => _,
           "command_sha256" => digest
         } = command
       )
       when map_size(command) == 4 and is_binary(digest),
       do: command

  defp compact_command(command) when is_map(command) do
    %{
      "action" => command["action"],
      "generation" => command["generation"],
      "request_id" => command["request_id"],
      "command_sha256" => command_digest(command)
    }
  end

  defp compact_command(other), do: other

  defp compact_entries(values, now) do
    Map.new(values, fn {key, value} ->
      {key, if(is_map(value), do: compact_entry_if_finalized(value, now), else: value)}
    end)
  end

  defp compact_entry_if_finalized(%{"pending" => pending} = entry, _now)
       when not is_nil(pending),
       do: entry

  defp compact_entry_if_finalized(entry, now) when is_map(entry) do
    terminal? = entry["state"] in ~w(quiet handled failed) and is_nil(entry["schedule_id"])

    old_detail? =
      is_integer(now) and is_integer(entry["changed_at"]) and
        now - entry["changed_at"] >= @recent_detail_ms

    stale_auto_active? =
      entry["state"] == "active" and entry["automatic"] == true and
        is_nil(entry["task_id"]) and is_nil(entry["schedule_id"]) and old_detail?

    assessment_mode =
      cond do
        old_detail? and (terminal? or stale_auto_active?) -> :stale
        terminal? -> :terminal_recent
        true -> :active
      end

    drop_reason? = (entry["state"] in ~w(quiet handled) and old_detail?) or stale_auto_active?

    slim_read? =
      (entry["state"] == "quiet" and entry["automatic"] == true and is_nil(entry["task_id"]) and
         is_nil(entry["schedule_id"])) or stale_auto_active?

    entry
    |> Map.delete("display_names")
    |> maybe_update_key("last_command", &compact_command/1)
    |> put_or_drop("continues", compact_continues(entry["continues"]))
    |> put_or_drop("decision", compact_decision(entry["decision"], drop_reason?))
    |> put_or_drop("assessment", compact_assessment(entry["assessment"], assessment_mode))
    |> put_or_drop(
      "resolution",
      if(old_detail?, do: nil, else: compact_resolution(entry["resolution"]))
    )
    |> then(fn map -> if terminal?, do: Map.delete(map, "followup_reason"), else: map end)
    |> then(fn map ->
      if slim_read? and is_map(map["read"]),
        do: Map.put(map, "read", slim_read(map["read"])),
        else: map
    end)
    |> Enum.reject(fn {_k, v} -> v in [nil, []] end)
    |> Map.new()
  end

  defp compact_continues(%{"subject" => subject}) when is_binary(subject) and subject != "",
    do: %{"subject" => clip_text(subject, @max_reason_chars)}

  defp compact_continues(_), do: nil

  defp close_advice_eligible?(
         %{
           "state" => "active",
           "automatic" => true,
           "decision" => %{"decision" => "notify"}
         } = current
       ) do
    is_nil(current["task_id"]) and is_nil(current["schedule_id"])
  end

  defp close_advice_eligible?(_current), do: false

  defp compact_resolution(%{} = resolution) do
    target =
      case resolution["target"] do
        %{"version" => [maj, min, pat]} = t
        when is_integer(maj) and is_integer(min) and is_integer(pat) ->
          %{
            "version" => [maj, min, pat],
            "tokens" => Enum.take(List.wrap(t["tokens"]), 8),
            "label" => clip_text(t["label"], 64)
          }
          |> maybe_put_entry_field("build", if(is_integer(t["build"]), do: t["build"]))
          |> maybe_put_entry_field(
            "repo",
            if(is_binary(t["repo"]), do: clip_text(t["repo"], 120))
          )

        _ ->
          nil
      end

    %{}
    |> maybe_put_entry_field(
      "kind",
      if(is_binary(resolution["kind"]), do: clip_text(resolution["kind"], 32))
    )
    |> maybe_put_entry_field(
      "title",
      if(is_binary(resolution["title"]), do: clip_text(resolution["title"], 160))
    )
    |> maybe_put_entry_field(
      "summary",
      if(is_binary(resolution["summary"]),
        do: clip_text(resolution["summary"], @max_reason_chars)
      )
    )
    |> maybe_put_entry_field(
      "url",
      if(is_binary(resolution["url"]), do: clip_text(resolution["url"], 512))
    )
    |> maybe_put_entry_field("target", target)
    |> then(fn map ->
      if resolution["advice_closed"] == true, do: Map.put(map, "advice_closed", true), else: map
    end)
    |> maybe_put_entry_field(
      "closed_at",
      if(is_integer(resolution["closed_at"]), do: resolution["closed_at"])
    )
    |> then(&if(map_size(&1) == 0, do: nil, else: &1))
  end

  defp compact_resolution(_), do: nil

  defp compact_decision(%{} = decision, true), do: Map.delete(decision, "reason")

  defp compact_decision(%{"reason" => reason} = decision, false) when is_binary(reason),
    do: Map.put(decision, "reason", clip_text(reason, @max_reason_chars))

  defp compact_decision(%{} = decision, false), do: decision
  defp compact_decision(_, _), do: nil

  defp compact_assessment(%{} = assessment, :stale) do
    kept =
      assessment
      |> Map.take(["code", "signal", "prep", "junk"])
      |> Enum.filter(fn {_k, v} -> v == true end)
      |> Map.new()
      |> preserve_feedback_guards(assessment)

    if kept == %{}, do: nil, else: kept
  end

  defp compact_assessment(%{} = assessment, :terminal_recent) do
    kept =
      assessment
      |> Map.take(["code", "signal", "prep", "junk"])
      |> Enum.filter(fn {_k, v} -> v == true end)
      |> Map.new()
      |> preserve_feedback_guards(assessment)

    if kept == %{}, do: nil, else: kept
  end

  defp compact_assessment(%{"cost" => cost} = assessment, :active) when is_binary(cost),
    do: Map.put(assessment, "cost", clip_text(cost, @max_reason_chars))

  defp compact_assessment(%{} = assessment, :active), do: assessment
  defp compact_assessment(_, _), do: nil

  defp preserve_feedback_guards(map, assessment) do
    map
    |> then(fn acc ->
      if assessment["reversible"] == false, do: Map.put(acc, "reversible", false), else: acc
    end)
    |> then(fn acc ->
      case assessment["due"] do
        due when is_binary(due) and due != "" -> Map.put(acc, "due", due)
        _ -> acc
      end
    end)
    |> then(fn acc ->
      case assessment["link"] do
        link when is_binary(link) and link != "" -> Map.put(acc, "link", link)
        _ -> acc
      end
    end)
  end

  defp slim_read(%{"tool" => tool} = read) when is_binary(tool) do
    case get_in(read, ["arguments", "tool_slug"]) do
      slug when is_binary(slug) and slug != "" ->
        %{"tool" => tool, "arguments" => %{"tool_slug" => slug}}

      _ ->
        %{"tool" => tool}
    end
  end

  defp slim_read(read), do: read

  defp clip_text(text, max) when is_binary(text) do
    if String.length(text) > max,
      do: String.slice(text, 0, max - 1) <> "…",
      else: text
  end

  defp clip_text(other, _max), do: other

  defp maybe_update_key(map, key, fun) do
    case Map.fetch(map, key) do
      {:ok, value} when is_map(value) -> Map.put(map, key, fun.(value))
      _ -> map
    end
  end

  defp put_or_drop(map, key, nil), do: Map.delete(map, key)
  defp put_or_drop(map, key, value), do: Map.put(map, key, value)

  defp same_command?(
         %{
           "action" => _,
           "generation" => _,
           "request_id" => _,
           "command_sha256" => digest
         } = stored,
         command
       )
       when map_size(stored) == 4 and is_binary(digest) and is_map(command) do
    digest == command_digest(command)
  end

  defp same_command?(stored, command), do: stored == command

  defp command_digest(command) do
    command
    |> canonical_json()
    |> Jason.encode!()
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  defp canonical_json(%{} = map) when not is_struct(map) do
    map
    |> Enum.sort_by(fn {k, _v} -> to_string(k) end)
    |> Enum.map(fn {k, v} -> {k, canonical_json(v)} end)
    |> Jason.OrderedObject.new()
  end

  defp canonical_json(list) when is_list(list), do: Enum.map(list, &canonical_json/1)
  defp canonical_json(other), do: other

  def public(value),
    do:
      value
      |> Map.drop(~w(pending last_command display_names presented_seq))
      |> Map.put("saving", not is_nil(value["pending"]))

  defp maybe_put_entry_field(map, _key, value) when value in [nil, "", %{}], do: map
  defp maybe_put_entry_field(map, key, value), do: Map.put(map, key, value)
end
