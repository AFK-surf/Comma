defmodule SalixIM.MailInteraction do
  @moduledoc "Bounded mail interaction values owned by the Home Conversation."
  @key "mail_interactions"
  # Desktop T/R proposals: their `account_id`, and where they live, apart from
  # the Home matters (`proactive_tr`, see "Desktop T/R proposals" below).
  @tr_account "proactive_root"
  @tr_store "proactive_tr"
  @limit 128
  @max_bytes 256_000
  @stale_evict_ms 14 * 24 * 60 * 60 * 1000
  @recent_detail_ms 7 * 24 * 60 * 60 * 1000
  @automatic_stale_evict_ms 3 * 24 * 60 * 60 * 1000
  @automatic_overflow_evict_ms 60 * 60 * 1000
  @max_reason_chars 200

  # Proactive reminders have no daily pool caps or spacing budgets. Delivery
  # throttling is handled by night quiet hours, active meeting deferral, 24h/7d
  # repeat deduplication, and the owner's proactive switch (`enabled?/2`).
  #
  # Pool classifications (`ordinary`, `reserve`, `code`, `prep`, `signal`,
  # `agent`, `agent_code`) are retained as semantic priority and piercing
  # classes (for example, `reserve_eligible?/2` determines urgent quiet-hours
  # and active-meeting piercing as well as repeat-dedup overrides).
  @stillfail_notification_levels ~w(off action_needed issues all)
  @default_stillfail_notification_level "action_needed"
  # The action window of `reserve_eligible?/2`:
  # - Reversible costs: overdue by at most 2h to due within 6h.
  # - Irreversible costs: overdue by at most 24h to due within 72h, or undated
  #   irreversible threats (e.g. an unrecognized sign-in).
  @reserve_window_ms 6 * 60 * 60 * 1000
  @reserve_reversible_overdue_ms 2 * 60 * 60 * 1000
  @reserve_irreversible_ms 72 * 60 * 60 * 1000
  @reserve_irreversible_overdue_ms 24 * 60 * 60 * 1000

  @doc """
  The Home matters (`mail_interactions`). Desktop T/R proposals live apart
  (`tr_entries/1`); a `proactive_root` row written there before the split is
  no Home matter and is left out.
  """
  def entries(conversation) do
    conversation
    |> raw_mail_entries()
    |> Map.reject(fn {_key, value} -> tr_entry?(value) end)
  end

  @doc false
  # The stored row of `key`, a pre-split `proactive_root` row included: only
  # for finishing a command it left pending (`ConversationActor`, `HomeMail`).
  def raw_entry(conversation, key), do: raw_mail_entries(conversation)[key]

  defp raw_mail_entries(conversation), do: get_in(conversation, ["metadata", @key]) || %{}

  def key(account, thread), do: Jason.encode!([account, thread])

  @non_dismissible_card_accounts ~w(station_task task proactive_root)

  @doc false
  # Returns the owner ID for a non-station-task proactive Home question card, or `nil`
  # for plain messages, station-task/task/T-R cards, or malformed metadata.
  def proactive_card_owner(%{"actor_type" => "agent", "metadata" => metadata} = message)
      when is_map(metadata) do
    owner = metadata["proactive_owner"]
    mail_source = metadata["mail_source"]

    with true <- is_binary(owner) and owner not in ["", "current"],
         true <- is_binary(mail_source) and mail_source != "",
         true <- is_nil(metadata["station_task_question"]),
         {:ok, [account, _thread]} when is_binary(account) and account != "" <-
           Jason.decode(mail_source),
         true <- account not in @non_dismissible_card_accounts,
         %{} <- SalixIM.ConversationQuestion.question_block(message["content"]) do
      owner
    else
      _ -> nil
    end
  end

  def proactive_card_owner(_message), do: nil

  @doc false
  # Returns the owner ID for a proactive 2nd-dismiss scope-mute prompt card, or `nil`.
  def proactive_scope_prompt_owner(%{"actor_type" => "agent", "metadata" => metadata} = message)
      when is_map(metadata) do
    owner = metadata["proactive_owner"]

    with true <- metadata["proactive_scope_prompt"] == true,
         true <- is_binary(owner) and owner not in ["", "current"],
         true <- is_nil(metadata["station_task_question"]),
         true <- SalixIM.ProactiveScope.valid_scope?(metadata["proactive_scope"]),
         %{} <- SalixIM.ConversationQuestion.question_block(message["content"]) do
      owner
    else
      _ -> nil
    end
  end

  def proactive_scope_prompt_owner(_message), do: nil

  # The owner's switch for automatic messages lives under `metadata.proactive`.
  # An absent preference is on; an explicit off stays until the owner turns it on.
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

  @max_scope_rules 64
  @scope_dismiss_window_ms 14 * 86_400_000
  @scope_prompt_cooldown_ms 30 * 86_400_000
  @scope_rule_modes ~w(muted brief_only keep clear)
  @max_quiet_window_ms 7 * 86_400_000
  @max_quiet_window_future_ms 365 * 86_400_000
  @max_quiet_window_reason_chars 120

  @doc """
  The owner's active or scheduled temporary quiet window (`until_ms > now_ms`)
  stored on the Home Conversation, or `nil` when absent or expired.
  """
  def upcoming_or_active_quiet_window(
        conversation,
        owner,
        now_ms \\ SystemsClock.system_time(:millisecond)
      )

  def upcoming_or_active_quiet_window(conversation, owner, now_ms)
      when is_binary(owner) and owner != "" and is_integer(now_ms) do
    case get_in(conversation, ["metadata", "proactive", owner, "quiet_window"]) do
      %{"from_ms" => from_ms, "until_ms" => until_ms} = qw
      when is_integer(from_ms) and is_integer(until_ms) and until_ms > from_ms and
             until_ms > now_ms ->
        %{
          "from_ms" => from_ms,
          "until_ms" => until_ms,
          "reason" => normalize_quiet_window_reason(qw["reason"]),
          "updated_at" => qw["updated_at"]
        }

      _ ->
        nil
    end
  end

  def upcoming_or_active_quiet_window(_conversation, _owner, _now_ms), do: nil

  @doc """
  The owner's currently active temporary quiet window (`from_ms <= now_ms < until_ms`),
  or `nil` when absent, scheduled for the future, or expired.
  """
  def quiet_window(conversation, owner, now_ms \\ SystemsClock.system_time(:millisecond))

  def quiet_window(conversation, owner, now_ms)
      when is_binary(owner) and owner != "" and is_integer(now_ms) do
    case upcoming_or_active_quiet_window(conversation, owner, now_ms) do
      %{"from_ms" => from_ms, "until_ms" => until_ms} = qw
      when from_ms <= now_ms and now_ms < until_ms ->
        qw

      _ ->
        nil
    end
  end

  def quiet_window(_conversation, _owner, _now_ms), do: nil

  @doc """
  Configures or clears the owner's temporary quiet window on the Home Conversation.

  Enforces `until_ms > from_ms`, `until_ms > now_ms`, `until_ms - from_ms <= 7 days`,
  and truncates `reason` to at most #{@max_quiet_window_reason_chars} characters.
  Supports `clear: true` (or `until_ms: nil`) to remove any active or scheduled window.
  When `from_ms` is omitted or `nil`, it defaults to `now_ms`.
  """
  def configure_quiet_window(conversation, owner, params, now_ms, timestamp \\ nil)

  def configure_quiet_window(conversation, owner, params, now_ms, timestamp)
      when is_map(conversation) and is_binary(owner) and owner != "" and is_map(params) and
             is_integer(now_ms) do
    owners = get_in(conversation, ["metadata", "proactive"]) || %{}
    current = owners[owner] || %{}
    request_id = fetch_param(params, "request_id", :request_id)

    valid_request_id? =
      is_nil(request_id) or (is_binary(request_id) and byte_size(request_id) in 1..128)

    same_request? = is_binary(request_id) and current["quiet_window_request_id"] == request_id

    default_from_ms =
      if same_request? and is_map(current["quiet_window"]) and
           is_integer(current["quiet_window"]["from_ms"]),
         do: current["quiet_window"]["from_ms"],
         else: now_ms

    with true <- valid_request_id? || {:error, :invalid_proactive_quiet_window},
         {:ok, next_qw} <- parse_quiet_window_params(params, now_ms, default_from_ms) do
      cond do
        same_request? ->
          if same_quiet_window?(current["quiet_window"], next_qw) do
            conversation
          else
            {:error, :mail_request_conflict}
          end

        map_size(owners) >= 16 and not Map.has_key?(owners, owner) ->
          {:error, :mail_tracking_capacity}

        true ->
          base =
            if is_nil(next_qw) do
              Map.delete(current, "quiet_window")
            else
              Map.put(current, "quiet_window", next_qw)
            end

          preference =
            base
            |> Map.put("revision", (current["revision"] || 0) + 1)
            |> then(fn map ->
              if is_binary(request_id),
                do: Map.put(map, "quiet_window_request_id", request_id),
                else: map
            end)

          updated = put_owner(conversation, owners, owner, preference)
          if is_nil(timestamp), do: updated, else: Map.put(updated, "updated_at", timestamp)
      end
    end
  end

  def configure_quiet_window(_, _, _, _, _), do: {:error, :invalid_proactive_quiet_window}

  defp parse_quiet_window_params(params, now_ms, default_from_ms) do
    clear? =
      fetch_param(params, "clear", :clear) == true or
        ((Map.has_key?(params, "until_ms") or Map.has_key?(params, :until_ms)) and
           is_nil(fetch_param(params, "until_ms", :until_ms)))

    if clear? do
      {:ok, nil}
    else
      until_ms = fetch_param(params, "until_ms", :until_ms)
      raw_from_ms = fetch_param(params, "from_ms", :from_ms)
      from_ms = if is_nil(raw_from_ms), do: default_from_ms, else: raw_from_ms
      raw_reason = fetch_param(params, "reason", :reason)

      cond do
        not is_integer(until_ms) or not is_integer(from_ms) ->
          {:error, :invalid_proactive_quiet_window}

        until_ms <= now_ms or until_ms <= from_ms ->
          {:error, :invalid_proactive_quiet_window}

        from_ms < 0 or from_ms > now_ms + @max_quiet_window_future_ms ->
          {:error, :invalid_proactive_quiet_window}

        until_ms - from_ms > @max_quiet_window_ms ->
          {:error, :invalid_proactive_quiet_window}

        not valid_unix_ms?(from_ms) or not valid_unix_ms?(until_ms) ->
          {:error, :invalid_proactive_quiet_window}

        not (is_nil(raw_reason) or is_binary(raw_reason)) ->
          {:error, :invalid_proactive_quiet_window}

        true ->
          {:ok,
           %{
             "from_ms" => from_ms,
             "until_ms" => until_ms,
             "reason" => normalize_quiet_window_reason(raw_reason),
             "updated_at" => now_ms
           }}
      end
    end
  end

  defp valid_unix_ms?(ms) when is_integer(ms) do
    match?({:ok, _}, DateTime.from_unix(ms, :millisecond))
  end

  defp normalize_quiet_window_reason(reason) when is_binary(reason) do
    trimmed =
      reason
      |> String.replace(~r/\s+/u, " ")
      |> String.trim()
      |> String.slice(0, @max_quiet_window_reason_chars)

    if trimmed == "", do: nil, else: trimmed
  end

  defp normalize_quiet_window_reason(_), do: nil

  defp same_quiet_window?(nil, nil), do: true

  defp same_quiet_window?(%{} = a, %{} = b) do
    a["from_ms"] == b["from_ms"] and
      a["until_ms"] == b["until_ms"] and
      a["reason"] == b["reason"]
  end

  defp same_quiet_window?(_, _), do: false

  defp fetch_param(params, str_key, atom_key) do
    cond do
      Map.has_key?(params, str_key) -> Map.get(params, str_key)
      Map.has_key?(params, atom_key) -> Map.get(params, atom_key)
      true -> nil
    end
  end

  @doc "All raw proactive scope rules stored for `owner` on the Home Conversation."
  def scope_rules(conversation, owner) when is_binary(owner) and owner != "" do
    case get_in(conversation, ["metadata", "proactive", owner, "scope_rules"]) do
      %{} = rules -> rules
      _ -> %{}
    end
  end

  def scope_rules(_conversation, _owner), do: %{}

  @doc "Active enforcement scope rules (`muted` or `brief_only`) for `owner`."
  def active_scope_rules(conversation, owner, _now_ms \\ nil) do
    for {scope_key, %{"mode" => mode} = rule} <- scope_rules(conversation, owner),
        mode in ~w(muted brief_only),
        SalixIM.ProactiveScope.valid_key?(scope_key),
        into: %{} do
      {scope_key,
       %{
         "mode" => mode,
         "label" => SalixIM.ProactiveScope.clean_label(rule["label"]) || scope_key,
         "updated_at" => rule["updated_at"]
       }
       |> Map.reject(fn {_k, v} -> is_nil(v) end)}
    end
  end

  @doc "Whether `scope_key` has an active `muted` or `brief_only` rule for `owner`."
  def scope_muted_or_brief_only?(conversation, owner, scope_key)
      when is_binary(owner) and owner != "" and is_binary(scope_key) and scope_key != "" do
    case Map.get(active_scope_rules(conversation, owner), scope_key) do
      %{"mode" => mode} when mode in ~w(muted brief_only) -> true
      _ -> false
    end
  end

  def scope_muted_or_brief_only?(_conversation, _owner, _scope_key), do: false

  @doc """
  Whether the owner dismissed a desktop T/R proposal matching `root_or_url`
  (by `thread_id`/`root_key` or normalized `source_url`) at or after `since_ms`.
  """
  def tr_dismissed_recently?(conversation, owner, root_or_url, since_ms)
      when is_binary(owner) and owner != "" and is_binary(root_or_url) and root_or_url != "" and
             is_integer(since_ms) do
    norm_target = normalize_dismiss_url(root_or_url)

    tr_entries(conversation)
    |> Map.values()
    |> Enum.any?(fn entry ->
      dismissed_at = entry["dismissed_at"] || entry["changed_at"]

      entry["owner_id"] == owner and
        entry["state"] == "handled" and
        entry["resolution"] == "dismissed" and
        is_integer(dismissed_at) and
        dismissed_at >= since_ms and
        (entry["thread_id"] == root_or_url or
           entry["source_url"] == root_or_url or
           (is_binary(norm_target) and
              normalize_dismiss_url(entry["source_url"]) == norm_target))
    end)
  end

  def tr_dismissed_recently?(_conversation, _owner, _root_or_url, _since_ms), do: false

  defp normalize_dismiss_url(url) when is_binary(url) do
    trimmed = String.trim(url)

    case URI.parse(trimmed) do
      %URI{scheme: scheme, host: host, path: path, query: query, fragment: fragment}
      when scheme in ["http", "https"] and is_binary(host) and host != "" ->
        down_host = String.downcase(host)
        clean_path = String.trim_trailing(path || "", "/")

        cond do
          String.ends_with?(down_host, ".slack.com") ->
            case Regex.run(~r</archives/([CGDW][A-Z0-9]{7,31})/p(\d+)>, clean_path) do
              [_, channel, p_digits] -> "slack:#{down_host}:#{channel}:#{p_digits}"
              _ -> nil
            end

          feishu_or_lark_host?(down_host) ->
            params = URI.decode_query(query || "")
            id = first_non_empty_param(params, ~w(openChatId id))

            cond do
              is_binary(id) ->
                "feishu:#{down_host}:#{clean_path}:#{id}"

              Regex.match?(
                ~r/\A\/(?:docx|docs|wiki|sheets|base|minutes|chat)\/[A-Za-z0-9_-]{8,}\z/,
                clean_path
              ) ->
                "feishu:#{down_host}:#{clean_path}"

              true ->
                nil
            end

          down_host == "mail.google.com" ->
            frag = if is_binary(fragment), do: String.trim(fragment), else: ""

            if Regex.match?(~r/\A[^\/#]+\/[A-Za-z0-9_-]{4,}\z/, frag),
              do: "gmail:#{down_host}:#{clean_path}##{frag}",
              else: nil

          true ->
            norm_query = normalize_non_tracking_query(query)

            frag =
              if is_binary(fragment) and String.trim(fragment) != "",
                do: "#" <> String.trim(fragment),
                else: ""

            "#{scheme}://#{down_host}#{clean_path}#{norm_query}#{frag}"
        end

      _ ->
        nil
    end
  end

  defp normalize_dismiss_url(_), do: nil

  defp feishu_or_lark_host?(host) do
    host in ["applink.feishu.cn", "applink.larksuite.com"] or
      String.ends_with?(host, ".feishu.cn") or
      String.ends_with?(host, ".larksuite.com")
  end

  defp first_non_empty_param(params, keys) do
    Enum.find_value(keys, fn k ->
      case Map.get(params, k) do
        v when is_binary(v) and v != "" -> String.trim(v)
        _ -> nil
      end
    end)
  end

  defp normalize_non_tracking_query(nil), do: ""
  defp normalize_non_tracking_query(""), do: ""

  defp normalize_non_tracking_query(query) when is_binary(query) do
    pairs =
      query
      |> URI.decode_query()
      |> Enum.reject(fn {k, _v} -> String.starts_with?(String.downcase(k), "utm_") end)
      |> Enum.sort()

    case pairs do
      [] -> ""
      list -> "?" <> URI.encode_query(list)
    end
  end

  @doc """
  Whether a just-dismissed automatic reminder in `scope` should emit a gentle
  one-tap mute/brief-only follow-up prompt (strictly on the 2nd+ distinct
  dismissal within 14 days, when automatic messages are enabled, the scope has
  no active mute/brief_only rule, and no 30-day prompt/keep cooldown holds).
  """
  def should_prompt_scope_mute?(conversation, owner, scope, now_ms)
      when is_binary(owner) and owner != "" and is_integer(now_ms) do
    with true <- enabled?(conversation, owner),
         %{"key" => scope_key} <- SalixIM.ProactiveScope.compact(scope) do
      rules = scope_rules(conversation, owner)
      rule = Map.get(rules, scope_key) || %{}

      cond do
        rule["mode"] in ~w(muted brief_only) ->
          false

        rule["prompt_pending_append"] == true and is_binary(rule["pending_prompt_id"]) ->
          true

        is_integer(rule["until_ms"]) and rule["until_ms"] > now_ms ->
          false

        is_integer(rule["prompted_until_ms"]) and rule["prompted_until_ms"] > now_ms ->
          false

        not has_prompt_capacity?(rules, scope_key, now_ms) ->
          false

        true ->
          window_floor_ms = now_ms - @scope_dismiss_window_ms
          cleared_at = rule["cleared_at"] || 0

          dismiss_count =
            (Map.values(entries(conversation)) ++ Map.values(tr_entries(conversation)))
            |> Enum.count(fn entry ->
              entry["owner_id"] == owner and
                entry["automatic"] == true and
                entry["state"] == "handled" and
                dismissed_resolution?(entry["resolution"]) and
                is_integer(entry["changed_at"]) and
                entry["changed_at"] >= window_floor_ms and
                entry["changed_at"] > cleared_at and
                SalixIM.ProactiveScope.key_from_entry(entry) == scope_key
            end)

          dismiss_count >= 2
      end
    else
      _ -> false
    end
  end

  def should_prompt_scope_mute?(_conversation, _owner, _scope, _now_ms), do: false

  @doc """
  Phase 1 of 2-phase prompt emission: atomically reserves a recoverable
  `pending_prompt_id` (reusing any in-flight `prompt_pending_append` reservation
  so interrupted appends or finalizations deduplicate on the exact same card ID)
  without stamping the 30-day cooldown until the card append commits.
  Never evicts active enforcement rules (`muted`/`brief_only`) or active 30-day
  cooldowns (`keep` / `prompted_until_ms > now_ms`).
  """
  def reserve_scope_prompt(conversation, owner, scope, prompt_id, now_ms, timestamp)
      when is_binary(owner) and owner != "" and is_binary(prompt_id) and
             byte_size(prompt_id) in 1..96 and is_integer(now_ms) do
    with true <- enabled?(conversation, owner),
         %{"key" => scope_key, "label" => label} <- SalixIM.ProactiveScope.compact(scope) do
      owners = get_in(conversation, ["metadata", "proactive"]) || %{}
      current = owners[owner] || %{}
      rules = if is_map(current["scope_rules"]), do: current["scope_rules"], else: %{}
      existing = Map.get(rules, scope_key) || %{}

      cond do
        existing["mode"] in ~w(muted brief_only) ->
          {:error, :scope_already_prompted}

        existing["prompt_pending_append"] == true and is_binary(existing["pending_prompt_id"]) ->
          # Resume the exact same in-flight prompt ID so append deduplicates cleanly.
          {:ok, conversation}

        is_integer(existing["until_ms"]) and existing["until_ms"] > now_ms ->
          {:error, :scope_already_prompted}

        is_integer(existing["prompted_until_ms"]) and existing["prompted_until_ms"] > now_ms ->
          {:error, :scope_already_prompted}

        map_size(owners) >= 16 and not Map.has_key?(owners, owner) ->
          {:error, :mail_tracking_capacity}

        not has_prompt_capacity?(rules, scope_key, now_ms) ->
          {:error, :scope_rules_capacity}

        true ->
          next_rule =
            existing
            |> Map.merge(%{
              "label" => label,
              "pending_prompt_id" => prompt_id,
              "prompt_pending_append" => true,
              "updated_at" => now_ms
            })

          case put_bounded_scope_rule(rules, scope_key, next_rule, now_ms, prompt_only: true) do
            {:ok, next_rules} ->
              preference =
                Map.merge(current, %{
                  "scope_rules" => next_rules,
                  "revision" => (current["revision"] || 0) + 1
                })

              {:ok,
               conversation
               |> put_owner(owners, owner, preference)
               |> Map.put("updated_at", timestamp)}

            {:error, reason} ->
              {:error, reason}
          end
      end
    else
      false -> {:error, :proactive_disabled}
      _ -> {:error, :invalid_proactive_scope}
    end
  end

  def reserve_scope_prompt(_, _, _, _, _, _), do: {:error, :invalid_proactive_scope}

  @doc """
  Phase 2 of 2-phase prompt emission: called after the prompt card message
  commits. Clears `prompt_pending_append` and stamps the 30-day prompt cooldown
  while keeping `pending_prompt_id` bound for the owner's answer.
  """
  def finalize_scope_prompt(conversation, owner, scope_key, prompt_id, now_ms, timestamp)
      when is_binary(owner) and owner != "" and is_binary(scope_key) and
             is_binary(prompt_id) and is_integer(now_ms) do
    owners = get_in(conversation, ["metadata", "proactive"]) || %{}
    current = owners[owner] || %{}
    rules = if is_map(current["scope_rules"]), do: current["scope_rules"], else: %{}

    case Map.get(rules, scope_key) do
      %{"pending_prompt_id" => ^prompt_id} = existing ->
        next_rule =
          existing
          |> Map.delete("prompt_pending_append")
          |> Map.merge(%{
            "prompted_at" => now_ms,
            "prompted_until_ms" => now_ms + @scope_prompt_cooldown_ms,
            "updated_at" => now_ms
          })

        preference =
          Map.merge(current, %{
            "scope_rules" => Map.put(rules, scope_key, next_rule),
            "revision" => (current["revision"] || 0) + 1
          })

        {:ok,
         conversation
         |> put_owner(owners, owner, preference)
         |> Map.put("updated_at", timestamp)}

      _ ->
        {:ok, conversation}
    end
  end

  def finalize_scope_prompt(conversation, _, _, _, _, _), do: {:ok, conversation}

  @doc """
  Rolls back an uncommitted `prompt_pending_append` reservation if appending the
  prompt card message returned an error, so no cooldown or slot is burned.
  """
  def abort_scope_prompt(conversation, owner, scope_key, prompt_id, timestamp)
      when is_binary(owner) and owner != "" and is_binary(scope_key) and is_binary(prompt_id) do
    owners = get_in(conversation, ["metadata", "proactive"]) || %{}
    current = owners[owner] || %{}
    rules = if is_map(current["scope_rules"]), do: current["scope_rules"], else: %{}

    case Map.get(rules, scope_key) do
      %{"prompt_pending_append" => true, "pending_prompt_id" => ^prompt_id} = existing ->
        cleaned =
          existing
          |> Map.delete("prompt_pending_append")
          |> Map.delete("pending_prompt_id")

        next_rules =
          if is_nil(cleaned["mode"]) and is_nil(cleaned["cleared_at"]) and
               is_nil(cleaned["until_ms"]) and is_nil(cleaned["prompted_until_ms"]) do
            Map.delete(rules, scope_key)
          else
            Map.put(rules, scope_key, cleaned)
          end

        preference =
          Map.merge(current, %{
            "scope_rules" => next_rules,
            "revision" => (current["revision"] || 0) + 1
          })

        {:ok,
         conversation
         |> put_owner(owners, owner, preference)
         |> Map.put("updated_at", timestamp)}

      _ ->
        {:ok, conversation}
    end
  end

  def abort_scope_prompt(conversation, _, _, _, _), do: {:ok, conversation}

  @doc """
  Configures one bounded proactive scope rule (`muted`, `brief_only`, `keep`, or `clear`)
  for `owner` on the Home Conversation. When called from a prompt card click,
  `expected_prompt_id` binds the write strictly to the currently persisted
  `pending_prompt_id`; missing, evicted, already-consumed, or superseded prompt
  IDs return `conversation` unchanged (no-op).
  """
  def configure_scope_rule(
        conversation,
        owner,
        scope_key,
        mode,
        label,
        request_id,
        now_ms,
        timestamp,
        opts \\ []
      )

  def configure_scope_rule(
        conversation,
        owner,
        scope_key,
        mode,
        label,
        request_id,
        now_ms,
        timestamp,
        opts
      )
      when is_binary(owner) and owner != "" and mode in @scope_rule_modes and
             is_binary(request_id) and byte_size(request_id) in 1..128 and is_integer(now_ms) and
             is_list(opts) do
    if SalixIM.ProactiveScope.valid_key?(scope_key) do
      owners = get_in(conversation, ["metadata", "proactive"]) || %{}
      current = owners[owner] || %{}
      rules = if is_map(current["scope_rules"]), do: current["scope_rules"], else: %{}
      existing = Map.get(rules, scope_key) || %{}
      clean_label = SalixIM.ProactiveScope.clean_label(label) || existing["label"] || scope_key
      expected_prompt_id = Keyword.get(opts, :expected_prompt_id)

      cond do
        existing["request_id"] == request_id and existing["mode"] != mode and
            not (mode == "clear" and existing["mode"] == "active") ->
          {:error, :mail_request_conflict}

        existing["request_id"] == request_id ->
          conversation

        is_binary(expected_prompt_id) and existing["pending_prompt_id"] != expected_prompt_id ->
          # Prompt card was already consumed, cleared, superseded, or evicted;
          # ignore stale replay without mutating or evicting any rule.
          conversation

        map_size(owners) >= 16 and not Map.has_key?(owners, owner) ->
          {:error, :mail_tracking_capacity}

        true ->
          next_rule =
            case mode do
              "clear" ->
                %{
                  "mode" => "active",
                  "label" => clean_label,
                  "cleared_at" => now_ms,
                  "updated_at" => now_ms,
                  "request_id" => request_id
                }

              "keep" ->
                %{
                  "mode" => "keep",
                  "label" => clean_label,
                  "until_ms" => now_ms + @scope_prompt_cooldown_ms,
                  "updated_at" => now_ms,
                  "request_id" => request_id
                }

              active_mode when active_mode in ~w(muted brief_only) ->
                %{
                  "mode" => active_mode,
                  "label" => clean_label,
                  "updated_at" => now_ms,
                  "request_id" => request_id
                }
            end

          {:ok, next_rules} = put_bounded_scope_rule(rules, scope_key, next_rule, now_ms)

          preference =
            Map.merge(current, %{
              "scope_rules" => next_rules,
              "revision" => (current["revision"] || 0) + 1
            })

          conversation
          |> put_owner(owners, owner, preference)
          |> Map.put("updated_at", timestamp)
      end
    else
      {:error, :invalid_proactive_scope}
    end
  end

  def configure_scope_rule(_, _, _, _, _, _, _, _, _), do: {:error, :invalid_proactive_scope}

  defp has_prompt_capacity?(rules, scope_key, now_ms) do
    Map.has_key?(rules, scope_key) or
      map_size(rules) < @max_scope_rules or
      Enum.any?(rules, fn {_k, r} -> reclaimable_for_prompt?(r, now_ms) end)
  end

  defp reclaimable_for_prompt?(rule, now_ms) when is_map(rule) do
    rule["mode"] not in ~w(muted brief_only) and
      not active_scope_cooldown?(rule, now_ms) and
      rule["prompt_pending_append"] != true
  end

  defp reclaimable_for_prompt?(_rule, _now_ms), do: true

  defp active_scope_cooldown?(rule, now_ms) do
    (is_integer(rule["until_ms"]) and rule["until_ms"] > now_ms) or
      (is_integer(rule["prompted_until_ms"]) and rule["prompted_until_ms"] > now_ms)
  end

  defp put_bounded_scope_rule(rules, scope_key, next_rule, now_ms, opts \\ []) do
    updated = Map.put(rules, scope_key, next_rule)

    if map_size(updated) <= @max_scope_rules do
      {:ok, updated}
    else
      candidates = Map.delete(updated, scope_key)

      if Keyword.get(opts, :prompt_only, false) do
        case Enum.filter(candidates, fn {_k, r} -> reclaimable_for_prompt?(r, now_ms) end) do
          [] ->
            {:error, :scope_rules_capacity}

          reclaimable ->
            {evict_key, _} = Enum.min_by(reclaimable, fn {_k, r} -> r["updated_at"] || 0 end)
            {:ok, Map.delete(updated, evict_key)}
        end
      else
        {evict_key, _} =
          Enum.min_by(candidates, fn {_k, r} ->
            enforcement_tier = if r["mode"] in ~w(muted brief_only), do: 1, else: 0
            active_cooldown = if active_scope_cooldown?(r, now_ms), do: 1, else: 0
            pending_prompt = if is_binary(r["pending_prompt_id"]), do: 1, else: 0
            {enforcement_tier, active_cooldown, pending_prompt, r["updated_at"] || 0}
          end)

        {:ok, Map.delete(updated, evict_key)}
      end
    end
  end

  defp put_owner(conversation, owners, owner, value),
    do:
      Map.put(
        conversation,
        "metadata",
        Map.put(conversation["metadata"] || %{}, "proactive", Map.put(owners, owner, value))
      )

  @pools [:ordinary, :reserve, :code, :prep, :signal, :agent, :agent_code]
  @pool_strings %{
    "ordinary" => :ordinary,
    "reserve" => :reserve,
    "code" => :code,
    "prep" => :prep,
    "signal" => :signal,
    "agent" => :agent,
    "agent_code" => :agent_code
  }

  @doc "All configured proactive pool classifications."
  def pools, do: @pools

  @doc "Normalizes a pool atom or string to a known pool; unknown pools fall back to `:ordinary`."
  def normalize_pool(pool) when is_atom(pool) and pool in @pools, do: pool
  def normalize_pool(pool) when is_binary(pool), do: Map.get(@pool_strings, pool, :ordinary)
  def normalize_pool(_pool), do: :ordinary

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

  @doc """
  Plans one command and stores its pending value in the conversation.
  """
  def reserve(conversation, owner, command, now, timestamp, opts \\ []) do
    case plan(conversation, owner, command, now, opts) do
      {:ok, :unchanged} ->
        conversation

      {:ok, next} ->
        commit(conversation, command["key"], next, timestamp, now, opts)

      error ->
        error
    end
  end

  defp automatic_present?(command),
    do: command["automatic"] == true and command["action"] == "present"

  # A notification is recorded once per observation. While the matter's latest
  # command is that `notify` at the same generation, a retry under a new
  # `request_id` returns the recorded decision cleanly.
  defp renotify?(command, current) do
    command["action"] == "notify" and is_map(current) and
      command["generation"] == current["generation"] and
      match?(%{"decision" => "notify"}, current["decision"]) and
      ((match?(%{"action" => "notify"}, current["last_command"]) and
          current["last_command"]["generation"] == current["generation"]) or
         (is_binary(current["home_message_id"]) and current["home_message_id"] != "" and
            current["state"] != "snoozed"))
  end

  def plan(conversation, owner, command, now, opts \\ []) do
    values = raw_mail_entries(conversation)
    key = command["key"]
    current = values[key]
    protected_keys = Keyword.get(opts, :protected_keys, :loop_requests_only)

    cond do
      not is_binary(key) or byte_size(key) > 600 ->
        {:error, :invalid_mail_source}

      is_map(current) and current["owner_id"] != owner ->
        {:error, :mail_owner_mismatch}

      # A command left pending finishes by its exact replay, a pre-split
      # `proactive_root` row's included.
      is_map(current) and current["pending"] != nil ->
        if current["pending"]["command"] == command,
          do: {:ok, current},
          else: {:error, :mail_operation_pending}

      # A pre-split `proactive_root` row is no Home matter, and none is written.
      tr_entry?(current) ->
        {:error, :mail_source_not_found}

      is_nil(current) and command["account_id"] == @tr_account ->
        {:error, :invalid_mail_source}

      is_map(current) and current["request_id"] == command["request_id"] ->
        if same_command?(current["last_command"], command),
          do: {:ok, :unchanged},
          else: {:error, :mail_request_conflict}

      renotify?(command, current) ->
        {:ok, :unchanged}

      automatic_present?(command) and not enabled?(conversation, owner) ->
        {:error, :proactive_disabled}

      command["action"] == "notify" and is_map(current) and current["automatic"] == true and
          not enabled?(conversation, owner) ->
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

      fresh_observation? =
        not due_wakeup? and
          ((action == "present" and command["automatic"] == true) or
             (action in ~w(present track) and is_binary(command["message_id"]) and
                command["message_id"] != "" and command["message_id"] != base["message_id"]))

      next_scope =
        if fresh_observation? do
          SalixIM.ProactiveScope.compact(
            get_in(command, ["direct_home", "metadata", "proactive_scope"]) || command["scope"]
          )
        else
          SalixIM.ProactiveScope.compact(
            get_in(command, ["direct_home", "metadata", "proactive_scope"]) ||
              command["scope"] ||
              base["scope"]
          )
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
          # Whether the latest handoff was automatic.
          "automatic" => next_automatic,
          "urgency" =>
            if(action == "present",
              do: command["urgency"] || if(due_wakeup?, do: base["urgency"]),
              else: base["urgency"]
            ),
          # The pool tag of the latest automatic handoff (used for quiet-hours
          # piercing, meeting-deferral bypass, and routing priority).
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
            cond do
              action in ~w(link_task notify) ->
                base["home_message_id"]

              action == "snooze" and
                  (command["account_id"] || base["account_id"]) == "station_task" ->
                base["home_message_id"]

              true ->
                nil
            end,
          "resolution" =>
            cond do
              action in ~w(handled close_advice) and is_map(command["resolution"]) ->
                compact_resolution(
                  Map.merge(command["resolution"], %{
                    "advice_closed" =>
                      action == "close_advice" or command["resolution"]["advice_closed"] == true,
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
          if is_map(next_scope),
            do: Map.put(map, "scope", next_scope),
            else: Map.delete(map, "scope")
        end)
        |> then(fn map ->
          if action in ~w(link_task notify), do: map, else: Map.delete(map, "presented_seq")
        end)

      {:ok, next}
    else
      {:error, :invalid_mail_action}
    end
  end

  @doc false
  def near_capacity?(conversation, command \\ nil) do
    values = raw_mail_entries(conversation)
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
      |> raw_mail_entries()
      |> Map.put(key, value)
      |> drop_pre_split_proposals(key)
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
  # against it. A `proactive_root` row written here before desktop T/R
  # proposals moved to `proactive_tr` is no Home matter: every write drops
  # those with nothing pending, and eviction takes any left first. When the
  # store is still full, eviction drops Tier-1 settled
  # matters (handled, quiet or failed, with nothing pending, no Schedule, no
  # Task, and not actively watched) oldest first; then Tier-2 stale matters
  # untouched for at least 14 days (unlinked active matters or settled matters
  # retaining an old task_id, plus abandoned >=14d unlinked automatic active
  # matters whose `pending.command` is explicitly an automatic `present`
  # command, excluding manual or non-`present` pending entries such as an
  # interrupted dismiss, scheduled, active watches, and owned `task` matters
  # still awaiting a `left:` leave observation); then Tier-3
  # unlinked automatic active reminders untouched for at least 3 days; and
  # finally Tier-4 oldest unlinked automatic active reminders untouched for at
  # least 1 hour when all earlier tiers are exhausted (never manual matters,
  # never <1h automatic reminders, never pending, scheduled, task-linked,
  # watched, or awaiting-leave `task` matters). When
  # active watch lookup is `:unavailable`, eviction fails closed across every
  # tier rather than dropping a potentially watched matter.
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

  defp drop_pre_split_proposals(values, key) do
    Map.reject(values, fn {k, value} ->
      k != key and tr_entry?(value) and is_nil(value["pending"])
    end)
  end

  defp evictable(values, now, protected_keys) do
    pre_split =
      values
      |> Enum.filter(fn {_key, value} -> tr_entry?(value) and is_nil(value["pending"]) end)
      |> Enum.sort_by(fn {_key, value} -> value["changed_at"] || 0 end)
      |> Enum.map(&elem(&1, 0))

    if pre_split != [], do: pre_split, else: evictable_matters(values, now, protected_keys)
  end

  defp evictable_matters(values, now, protected_keys) do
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
        tier3 =
          values
          |> Enum.filter(fn {key, value} -> tier3_evictable?(key, value, now, protected_keys) end)
          |> Enum.sort_by(fn {_key, value} -> value["changed_at"] || 0 end)
          |> Enum.map(&elem(&1, 0))

        if tier3 != [] do
          tier3
        else
          values
          |> Enum.filter(fn {key, value} -> tier4_evictable?(key, value, now, protected_keys) end)
          |> Enum.sort_by(fn {_key, value} -> value["changed_at"] || 0 end)
          |> Enum.map(&elem(&1, 0))
        end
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

    is_nil(value["schedule_id"]) and
      not watched_entry?(key, value, protected_keys) and
      not pending_task_leave?(value) and
      is_integer(changed_at) and now - changed_at >= @stale_evict_ms and
      case value["pending"] do
        nil ->
          (value["state"] == "active" and is_nil(value["task_id"])) or
            value["state"] in ~w(handled quiet failed)

        %{"command" => %{"action" => "present", "automatic" => true}} ->
          value["state"] == "active" and value["automatic"] == true and is_nil(value["task_id"])

        _ ->
          false
      end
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

  defp tier4_evictable?(key, value, now, protected_keys) when is_map(value) and is_integer(now) do
    changed_at = value["changed_at"]

    value["state"] == "active" and value["automatic"] == true and
      is_nil(value["pending"]) and is_nil(value["schedule_id"]) and is_nil(value["task_id"]) and
      not watched_entry?(key, value, protected_keys) and
      not pending_task_leave?(value) and
      is_integer(changed_at) and now - changed_at >= @automatic_overflow_evict_ms
  end

  defp tier4_evictable?(_key, _value, _now, _protected_keys), do: false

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

  @doc "Whether a `MailInteraction` resolution records an owner card dismissal or skip."
  def dismissed_resolution?("dismissed"), do: true
  def dismissed_resolution?(%{"dismissed" => true}), do: true
  def dismissed_resolution?(%{"advice_closed" => true}), do: false

  def dismissed_resolution?(%{"kind" => kind}) when kind in ~w(card_dismissed card_skipped),
    do: true

  def dismissed_resolution?(_), do: false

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
    |> then(fn map ->
      if dismissed_resolution?(resolution), do: Map.put(map, "dismissed", true), else: map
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

  # ---------------------------------------------------------------------------
  # Desktop T/R proposals (`REQ-TR-04`, `REQ-TR-05`)
  #
  # A T/R proposal is the value of one discussion root (`account_id`
  # `proactive_root`, `thread_id` the immutable `root_key`), kept in the Home
  # conversation's metadata under `proactive_tr` (`tr_entries/1`), apart from
  # the Home matters (`mail_interactions`, `entries/1`): a T/R write never
  # reads, compacts or evicts a Home matter. It shares with Home only the
  # owner's switch (`metadata.proactive`) and night quiet (the sender's
  # `deliver_before_ms`, judged at the write). Three versions stay apart:
  #
  #   * `draft_rev`: the PRD revision the owner sees, kept only as the opaque
  #     handle `tr.draft` (`draft_id`, `draft_rev`). The PRD body never enters
  #     Home metadata.
  #   * `generation`: this value's internal compare-and-set counter. Clients
  #     never send it: a background `ProactiveCheck` write that bumps it does
  #     not fail a client's Apply.
  #   * `intent_epoch`: kept in `message_id`, an opaque id (`ep_…`) new at each
  #     first observation and each reopen. Only a substantive reopen of a
  #     dismissed root advances it (at most once), never an ordinary reply. An
  #     evicted root observed again gets a new one, so an Apply retried with
  #     the old one is refused and never makes a second Task.
  #
  # Each command is one write in the Home `ConversationActor`; none wakes the
  # Router or appends to Home. An Apply first locks the acceptance receipt
  # (`intent_epoch`, `draft_rev`, `delegate_request_id`); from then on a new
  # draft can neither replace the accepted one nor rotate the request id.
  # ---------------------------------------------------------------------------

  @tr_max_reopens 1
  @tr_rewrites_per_window 2
  @tr_steers_per_window 10
  @tr_window_ms 24 * 60 * 60 * 1000
  @tr_max_edges 4
  # `proactive_tr` holds at most this many proposals and bytes in all, and
  # per owner at most this many first-round proposals never shown
  # (`tr_unseen_first_round?/1`).
  @tr_limit 64
  @tr_max_bytes 64_000
  @tr_max_entries 16

  @doc "Count of owner in-place steers recorded on `entry` within the 24h rolling window."
  def tr_steered_count(entry, now_ms) when is_map(entry) and is_integer(now_ms) do
    (get_in(entry, ["tr", "steered"]) || [])
    |> Enum.count(&(is_integer(&1) and now_ms - &1 < @tr_window_ms))
  end

  def tr_steered_count(_entry, _now_ms), do: 0

  @doc "Maximum in-place steers allowed per 24h rolling window."
  def tr_steers_per_window, do: @tr_steers_per_window

  @doc "The key of the T/R proposal of `root_key` in `tr_entries/1`."
  def tr_key(root_key) when is_binary(root_key), do: key(@tr_account, root_key)

  @doc "Whether a value is a desktop T/R proposal."
  def tr_entry?(value), do: is_map(value) and value["account_id"] == @tr_account

  @doc """
  The desktop T/R proposals of the Home conversation, by `tr_key/1`. Only this
  module, the actor's `mail_tr` reply and the T/R pipeline
  (`CommaWeb.ProactiveTr`) read them; no Home reader does.
  """
  def tr_entries(conversation), do: get_in(conversation, ["metadata", @tr_store]) || %{}

  @doc """
  The most first-round proposals never shown (`tr_unseen_first_round?/1`) one
  owner keeps.
  """
  def tr_max_entries, do: @tr_max_entries

  @doc """
  Whether a proposal is first-round and was never shown: active, not
  accepted, not delivered at its intent epoch and never reopened.
  """
  def tr_unseen_first_round?(value) do
    tr = value["tr"] || %{}

    tr_entry?(value) and value["state"] == "active" and not tr_view(value)["accepted"] and
      tr["delivered"] != value["message_id"] and (tr["reopens"] || 0) == 0
  end

  @doc """
  The T/R state of a proposal value as the pipeline reads it: the
  `intent_epoch`, whether it is accepted (receipt or Task) or dismissed at that
  epoch, the live lane, the draft handle and the stored evidence edges.
  """
  def tr_view(value) when is_map(value) do
    tr = value["tr"] || %{}
    epoch = value["message_id"]
    accepted = is_binary(value["task_id"]) or is_map(value["acceptance_receipt"])

    %{
      "intent_epoch" => epoch,
      "accepted" => accepted,
      # Dismissed, saved and burned, or settled at this epoch. An accepted
      # proposal settles as handled but is not dismissed.
      "dismissed" =>
        not accepted and
          (tr["dismissed"] == epoch or tr["saved"] == epoch or value["state"] in ~w(handled quiet)),
      "acceptance_receipt" => value["acceptance_receipt"],
      "task_id" => value["task_id"],
      "delegate_request_id" => value["delegate_request_id"],
      "tr" => tr
    }
  end

  def tr_view(_value), do: nil

  @doc """
  Applies one T/R command (`tr_observe`, `tr_propose`, `tr_draft`,
  `tr_draft_failed`, `tr_withdraw`, `tr_claim`, `tr_accept`, `tr_link_task`, `tr_dismiss`,
  `tr_save_ack`) to the Home conversation's `proactive_tr`. Returns the updated
  conversation or `{:error, reason}`; the Home matters are never touched. A
  `tr_propose` or `tr_claim` carrying `deliver_before_ms` is refused
  (`:tr_delivery_expired`), unchanged and uncharged, from that instant on.
  """
  def tr_apply(conversation, owner, %{"action" => action, "key" => key} = command, now, timestamp)
      when is_binary(owner) and is_binary(key) and is_integer(now) do
    current = tr_entries(conversation)[key]

    cond do
      byte_size(key) > 600 ->
        {:error, :invalid_mail_source}

      is_map(current) and current["owner_id"] != owner ->
        {:error, :mail_owner_mismatch}

      is_map(current) and not tr_entry?(current) ->
        {:error, :invalid_mail_source}

      action in ~w(tr_observe tr_propose tr_draft tr_claim tr_stage_intent) and
          not enabled?(conversation, owner) ->
        {:error, :proactive_disabled}

      is_nil(current) and action != "tr_observe" ->
        {:error, :mail_source_not_found}

      # Night quiet is judged here, by the actor's clock at the write: the
      # sender's deadline is when quiet starts for the owner.
      action in ~w(tr_propose tr_claim tr_stage_intent) and
        is_integer(command["deliver_before_ms"]) and
          now >= command["deliver_before_ms"] ->
        {:error, :tr_delivery_expired}

      true ->
        with {:ok, next} <- tr_transition(current, owner, command, now),
             next =
               next
               |> Map.put("generation", (next["generation"] || 0) + 1)
               |> Map.put("changed_at", now),
             {:ok, values} <- tr_fit(conversation, owner, key, next, now) do
          metadata = Map.put(conversation["metadata"] || %{}, @tr_store, values)
          conversation |> Map.put("metadata", metadata) |> Map.put("updated_at", timestamp)
        end
    end
  end

  def tr_apply(_conversation, _owner, _command, _now, _timestamp),
    do: {:error, :invalid_mail_action}

  # `proactive_tr` after writing `next` at `key`, within its bounds, or
  # `{:error, :mail_tracking_capacity}` (nothing written).
  #
  # A write that leaves `key` a first-round proposal never shown (a new root,
  # or one that becomes so again: a reopen of a gone draft, a withdrawal) first
  # evicts, among the owner's others, as many as bring them below
  # `@tr_max_entries`, so after any write the owner keeps at most that many.
  # Then, when the store
  # is over `@tr_limit` entries or `@tr_max_bytes`, eviction takes, other than
  # `key`: first-round proposals never shown (without a draft first, then the
  # one observed least lately); then settled ones (handled, or with a Task),
  # oldest first; then active ones untouched for 14 days, oldest first. A
  # fresh active proposal shown, reopened or accepted (before its Task is
  # linked) is never evicted: when only those are left the write is refused.
  defp tr_fit(conversation, owner, key, next, now) do
    values =
      conversation
      |> tr_entries()
      |> Map.delete(key)
      |> tr_make_room(owner, next)
      |> Map.put(key, next)
      |> Map.new(fn {k, value} -> {k, tr_compact(value)} end)

    values = tr_evict_until_fits(values, key, now)

    if tr_fits?(values), do: {:ok, values}, else: {:error, :mail_tracking_capacity}
  end

  defp tr_make_room(values, owner, next) do
    if tr_unseen_first_round?(next), do: tr_make_room(values, owner), else: values
  end

  defp tr_make_room(values, owner) do
    unseen =
      values
      |> Enum.filter(fn {_key, value} ->
        value["owner_id"] == owner and tr_unseen_first_round?(value)
      end)
      |> Enum.sort_by(&tr_unseen_order/1)

    excess = max(length(unseen) - @tr_max_entries + 1, 0)
    Map.drop(values, unseen |> Enum.take(excess) |> keys())
  end

  defp tr_evict_until_fits(values, key, now) do
    if tr_fits?(values) do
      values
    else
      case values |> Map.delete(key) |> tr_evictable(now) do
        [oldest | _] -> values |> Map.delete(oldest) |> tr_evict_until_fits(key, now)
        [] -> values
      end
    end
  end

  defp tr_fits?(values),
    do: map_size(values) <= @tr_limit and byte_size(Jason.encode!(values)) <= @tr_max_bytes

  defp tr_evictable(values, now) do
    unseen = values |> Enum.filter(fn {_k, v} -> tr_unseen_first_round?(v) end)

    settled =
      Enum.filter(values, fn {_k, v} -> v["state"] == "handled" or is_binary(v["task_id"]) end)

    stale =
      Enum.filter(values, fn {_k, v} ->
        v["state"] == "active" and is_integer(v["changed_at"]) and
          now - v["changed_at"] >= @stale_evict_ms
      end)

    cond do
      unseen != [] -> unseen |> Enum.sort_by(&tr_unseen_order/1) |> keys()
      settled != [] -> settled |> Enum.sort_by(&tr_age/1) |> keys()
      true -> stale |> Enum.sort_by(&tr_age/1) |> keys()
    end
  end

  # Without a draft first, then the one observed least lately.
  defp tr_unseen_order({_key, value}),
    do: {is_map((value["tr"] || %{})["draft"]), tr_age({nil, value})}

  defp tr_age({_key, value}), do: value["changed_at"] || 0

  defp keys(pairs), do: Enum.map(pairs, &elem(&1, 0))

  # A settled proposal keeps its anchor (bounded at observe; a reopen and an
  # Apply resolve the root from it), its last evaluation and, of its edges,
  # only the key of each mutual ticket edge (what still joins a ticket to this
  # root, so a dismissal holds for it). Evidence edges, rerun stamps and the
  # delivering device go: a reopen brings fresh edges, and nothing reads the
  # others once it is settled.
  defp tr_compact(%{"state" => "handled", "tr" => %{} = tr} = value) do
    joins = for %{"k" => k, "m" => true} <- List.wrap(tr["edges"]), do: %{"k" => k, "m" => true}
    tr = Map.drop(tr, ~w(edges drafted delivered_device))
    Map.put(value, "tr", if(joins == [], do: tr, else: Map.put(tr, "edges", joins)))
  end

  defp tr_compact(value), do: value

  defp new_intent_epoch, do: "ep_" <> SalixStore.Ids.new_message_id()

  defp tr_transition(nil, owner, %{"action" => "tr_observe"} = command, _now) do
    with {:ok, root_key} <- tr_text(command["root_key"], 160),
         {:ok, _anchor} <- tr_text(command["anchor"], tr_anchor_limit(command["anchor"], 256)) do
      {:ok,
       %{
         "account_id" => @tr_account,
         "thread_id" => root_key,
         "message_id" => new_intent_epoch(),
         "subject" => tr_clip(command["title"], 160) || "Discussion",
         "source_url" => tr_clip(command["source_url"], 2_048),
         "owner_id" => owner,
         "generation" => 0,
         "state" => "active",
         "automatic" => true,
         "request_id" => command["request_id"],
         "delegate_request_id" => SalixStore.Ids.new_message_id(),
         "tr" =>
           %{"anchor" => command["anchor"], "rev" => command["evidence_rev"], "reopens" => 0}
           |> Map.put("edges", tr_edges(command["edges"]))
           |> tr_put_eval(command["eval"])
       }
       |> maybe_put_tr_scope(command["scope"])}
    end
  end

  defp tr_transition(current, _owner, %{"action" => "tr_observe"} = command, _now) do
    view = tr_view(current)
    tr = current["tr"] || %{}

    # A dismissal reopens at most once. A draft whose row expired or burned
    # (`draft_gone`), or an unclicked on-demand intent that expired without a
    # draft, holds its epoch only until substantive news reopens it; that
    # reopen does not use the dismissal's one.
    gone? =
      command["draft_gone"] == true and
        (is_map(tr["draft"]) or (not is_map(tr["draft"]) and is_map(tr["intent"]))) and
        not view["dismissed"]

    reopen? =
      command["reopen"] == true and not view["accepted"] and
        ((view["dismissed"] and (tr["reopens"] || 0) < @tr_max_reopens) or gone?)

    tr =
      tr
      |> Map.put("rev", command["evidence_rev"] || tr["rev"])
      |> Map.put("edges", tr_edges(command["edges"] || tr["edges"]))
      |> tr_put_eval(command["eval"])

    next =
      if reopen? do
        current
        |> Map.drop(~w(resolution dismissed_at))
        |> Map.merge(%{
          "message_id" => new_intent_epoch(),
          "state" => "active",
          "delegate_request_id" => SalixStore.Ids.new_message_id(),
          "tr" =>
            tr
            |> Map.drop(
              ~w(dismissed lane draft intent delivered delivered_rev delivered_device r_failed saved drafted steered)
            )
            |> Map.put("reopens", (tr["reopens"] || 0) + if(gone?, do: 0, else: 1))
        })
      else
        Map.put(current, "tr", tr)
      end

    {:ok,
     next
     |> maybe_put_tr_scope(command["scope"])
     |> Map.put("request_id", command["request_id"] || current["request_id"])}
  end

  defp tr_transition(current, _owner, %{"action" => action} = command, now) do
    view = tr_view(current)
    tr = current["tr"] || %{}
    epoch = current["message_id"]

    cond do
      action == "tr_link_task" ->
        tr_link(current, command)

      action == "tr_accept" and is_map(current["acceptance_receipt"]) ->
        receipt = current["acceptance_receipt"]

        if receipt["intent_epoch"] == command["intent_epoch"] and
             receipt["draft_id"] == command["draft_id"] and
             receipt["draft_rev"] == command["draft_rev"] and receipt["lane"] == command["lane"] and
             receipt["target"] == command["target"],
           do: {:ok, current},
           else: {:error, :tr_already_accepted}

      view["accepted"] ->
        {:error, :tr_already_accepted}

      action == "tr_dismiss" and command["intent_epoch"] != epoch ->
        # A late dismissal of an earlier epoch changes nothing.
        {:ok, current}

      command["intent_epoch"] != epoch ->
        {:error, :mail_source_changed}

      action == "tr_dismiss" ->
        {:ok,
         current
         |> Map.put("state", "handled")
         |> Map.put("resolution", "dismissed")
         |> Map.put("dismissed_at", now)
         |> Map.put("changed_at", now)
         |> Map.put("tr", tr |> Map.drop(~w(lane draft intent)) |> Map.put("dismissed", epoch))}

      view["dismissed"] ->
        {:error, :mail_source_handled}

      action == "tr_propose" ->
        cond do
          is_map(tr["draft"]) or tr["delivered"] == epoch ->
            {:error, :tr_already_delivered}

          true ->
            {:ok, Map.put(current, "tr", Map.merge(tr, %{"lane" => "T", "delivered" => epoch}))}
        end

      action == "tr_stage_intent" ->
        tr_stage_intent(current, tr, command, epoch, now)

      action == "tr_draft" ->
        tr_draft(current, tr, command, now)

      action == "tr_draft_failed" ->
        {:ok, Map.put(current, "tr", Map.put(tr, "r_failed", epoch))}

      # A ready draft whose evidence changed before delivery is withdrawn: the
      # epoch stays, and a later breakpoint may draft again within the rerun cap.
      action == "tr_withdraw" ->
        cond do
          command["intent_only"] == true ->
            if get_in(tr, ["intent", "draft_id"]) == command["draft_id"] and
                 not tr_draft?(tr, "draft_id", command["draft_id"]),
               do:
                 {:ok,
                  Map.put(
                    current,
                    "tr",
                    Map.drop(tr, ~w(lane intent delivered delivered_rev delivered_device))
                  )},
               else: {:ok, current}

          tr_draft?(tr, "draft_id", command["draft_id"]) or
              get_in(tr, ["intent", "draft_id"]) == command["draft_id"] ->
            {:ok,
             Map.put(
               current,
               "tr",
               Map.drop(tr, ~w(lane draft intent delivered delivered_rev delivered_device))
             )}

          true ->
            {:ok, current}
        end

      # A draft revision of an epoch is shown proactively once, on one
      # device: no later claim (same device or another, lease or not) shows
      # it again. The owner can still open it from the draft list.
      action == "tr_claim" ->
        device = command["device_id"]

        cond do
          not (tr_draft?(tr, "draft_id", command["draft_id"]) and
                   tr_draft_rev_allowed?(tr, command["draft_rev"])) ->
            {:error, :tr_draft_changed}

          not is_binary(device) ->
            {:error, :invalid_mail_action}

          tr["delivered"] == epoch and is_integer(tr["delivered_rev"]) and
              command["draft_rev"] <= tr["delivered_rev"] ->
            {:error, :tr_already_delivered}

          true ->
            {:ok,
             Map.put(
               current,
               "tr",
               Map.merge(tr, %{
                 "delivered" => epoch,
                 "delivered_rev" => command["draft_rev"],
                 "delivered_device" => device
               })
             )}
        end

      action == "tr_accept" ->
        tr_accept(current, tr, command, now)

      action == "tr_save_ack" ->
        if tr_draft?(tr, "draft_id", command["draft_id"]) and
             tr_draft_rev_allowed?(tr, command["draft_rev"]) do
          {:ok,
           current
           |> Map.put("state", "handled")
           |> Map.put("tr", tr |> Map.drop(~w(lane draft)) |> Map.put("saved", epoch))}
        else
          {:error, :tr_draft_changed}
        end

      true ->
        {:error, :invalid_mail_action}
    end
  end

  defp maybe_put_tr_scope(entry, scope) do
    case SalixIM.ProactiveScope.compact(scope) do
      %{} = compact -> Map.put(entry, "scope", compact)
      nil -> entry
    end
  end

  defp tr_stage_intent(current, tr, command, epoch, now) do
    device = command["device_id"]
    rev = command["evidence_rev"]
    exp = command["expires_at_ms"]
    kind = command["artifact_kind"] || "prd"
    fmt = command["deliverable_format"]
    effective_now = if is_integer(command["now_ms"]), do: command["now_ms"], else: now

    expired_intent? =
      not is_map(tr["draft"]) and is_map(tr["intent"]) and
        is_integer(tr["intent"]["expires_at_ms"]) and
        effective_now >= tr["intent"]["expires_at_ms"] and
        tr["intent"]["evidence_rev"] != rev

    with {:ok, draft_id} <- tr_text(command["draft_id"], 128),
         true <- is_binary(device) and device != "",
         true <- is_binary(rev) and rev != "",
         true <- is_integer(exp) and exp > 0,
         true <- kind in ~w(prd image demo) do
      cond do
        is_map(tr["draft"]) or (tr["delivered"] == epoch and not expired_intent?) ->
          {:error, :tr_already_delivered}

        true ->
          intent_handle =
            %{
              "draft_id" => draft_id,
              "artifact_kind" => kind,
              "evidence_rev" => rev,
              "expires_at_ms" => exp,
              "device_id" => device
            }
            |> then(fn m ->
              if kind == "prd" and fmt in ~w(comparison summary reply_draft),
                do: Map.put(m, "deliverable_format", fmt),
                else: m
            end)

          {:ok,
           Map.put(
             current,
             "tr",
             tr
             |> Map.merge(%{
               "lane" => "R",
               "intent" => intent_handle,
               "rev" => rev,
               "delivered" => epoch,
               "delivered_rev" => 0,
               "delivered_device" => device
             })
             |> Map.drop(~w(r_failed withdrawn))
           )}
      end
    else
      _ -> {:error, :invalid_mail_action}
    end
  end

  # The first draft of an epoch and at most two reruns (a rewrite, or a new
  # draft after a stale one was withdrawn) in 24 hours.
  defp tr_draft(current, tr, command, now) do
    with {:ok, draft_id} <- tr_text(command["draft_id"], 128),
         rev when is_integer(rev) and rev > 0 <- command["draft_rev"] do
      steer? = command["steer"] == true
      drafted = Enum.filter(tr["drafted"] || [], &(is_integer(&1) and now - &1 < @tr_window_ms))
      steered = Enum.filter(tr["steered"] || [], &(is_integer(&1) and now - &1 < @tr_window_ms))
      same? = is_map(tr["draft"]) and tr["draft"]["draft_id"] == draft_id

      limit_exceeded? =
        if steer?,
          do: length(steered) >= @tr_steers_per_window,
          else: length(drafted) > @tr_rewrites_per_window

      cond do
        is_map(tr["draft"]) and not same? ->
          {:error, :tr_draft_changed}

        same? and rev <= tr["draft"]["draft_rev"] ->
          {:ok, current}

        limit_exceeded? ->
          {:error, :tr_rewrite_limit}

        (same? and rev != tr["draft"]["draft_rev"] + 1) or (not same? and rev != 1) ->
          {:error, :tr_draft_changed}

        true ->
          draft_handle =
            %{"draft_id" => draft_id, "draft_rev" => rev}
            |> then(fn handle ->
              case command["deliverable_format"] do
                fmt when fmt in ~w(comparison summary reply_draft) ->
                  Map.put(handle, "deliverable_format", fmt)

                _ ->
                  handle
              end
            end)

          tr_updates =
            %{
              "lane" => "R",
              "draft" => draft_handle,
              "rev" => command["evidence_rev"] || tr["rev"]
            }
            |> then(fn map ->
              if steer?,
                do: Map.put(map, "steered", [now | steered]),
                else: Map.put(map, "drafted", [now | drafted])
            end)
            |> then(fn map ->
              if command["already_delivered"] == true do
                device = command["device_id"] || tr["delivered_device"] || "on_demand"

                Map.merge(map, %{
                  "delivered" => current["message_id"],
                  "delivered_rev" => rev,
                  "delivered_device" => device
                })
              else
                map
              end
            end)

          {:ok,
           current
           # A new draft revision gets a new request id; an accepted one never
           # reaches here (the receipt is checked first).
           |> Map.put("delegate_request_id", SalixStore.Ids.new_message_id())
           |> Map.put(
             "tr",
             tr
             |> Map.merge(tr_updates)
             |> Map.drop(~w(r_failed withdrawn intent))
           )}
      end
    else
      _ -> {:error, :invalid_mail_action}
    end
  end

  defp tr_accept(current, tr, command, now) do
    lane = command["lane"]

    cond do
      lane == "R" and
          not (tr_draft?(tr, "draft_id", command["draft_id"]) and
                   tr_draft_rev_allowed?(tr, command["draft_rev"])) ->
        {:error, :tr_draft_changed}

      lane == "T" and not is_nil(command["draft_rev"]) ->
        {:error, :invalid_mail_action}

      lane in ["R", "T"] ->
        # The receipt pins what was accepted: the draft id and revision, and
        # where the Task runs. A retry must name the same; nothing else may
        # use this request id.
        receipt =
          %{
            "intent_epoch" => current["message_id"],
            "draft_id" => if(lane == "R", do: tr["draft"]["draft_id"]),
            "draft_rev" => command["draft_rev"],
            "delegate_request_id" => current["delegate_request_id"],
            "lane" => lane,
            "target" => command["target"],
            "at" => now
          }
          |> then(fn r ->
            if lane == "R" and command["artifact_kind"] in ["prd", "image", "demo"],
              do: Map.put(r, "artifact_kind", command["artifact_kind"]),
              else: r
          end)

        {:ok, Map.put(current, "acceptance_receipt", receipt)}

      true ->
        {:error, :invalid_mail_action}
    end
  end

  # A Task links only to the receipt it was made for: the same intent epoch,
  # still the proposal's, and the same delegate request id. A late link of an
  # evicted epoch never lands on a newer one.
  defp tr_link(
         current,
         %{"task_id" => task_id, "intent_epoch" => epoch, "delegate_request_id" => request_id}
       )
       when is_binary(task_id) and is_binary(epoch) and is_binary(request_id) do
    receipt = current["acceptance_receipt"]

    cond do
      not is_map(receipt) ->
        {:error, :tr_receipt_required}

      receipt["intent_epoch"] != epoch or current["message_id"] != epoch or
          receipt["delegate_request_id"] != request_id ->
        {:error, :mail_source_changed}

      is_binary(current["task_id"]) and current["task_id"] != task_id ->
        {:error, :tr_already_accepted}

      # Accepted ends the proposal: it settles as handled (not dismissed,
      # `tr_view/1`), also when the same Task is linked again, and is
      # compacted and evicted as a settled proposal.
      true ->
        tr = current["tr"] || %{}

        {:ok,
         current
         |> Map.put("task_id", task_id)
         |> Map.put("state", "handled")
         |> Map.put("tr", Map.drop(tr, ~w(lane draft)))}
    end
  end

  defp tr_link(_current, _command), do: {:error, :invalid_mail_action}

  # The last unified evaluation and the evidence it judged, so the same
  # evidence is never judged twice.
  defp tr_put_eval(tr, %{"rev" => rev, "r" => r, "t" => t} = eval)
       when is_binary(rev) and is_integer(r) and is_integer(t) do
    stored = %{"rev" => rev, "r" => r, "t" => t, "reopen" => eval["reopen"] || 0}

    stored =
      if is_integer(eval["image"]), do: Map.put(stored, "image", eval["image"]), else: stored

    stored =
      if is_integer(eval["demo"]), do: Map.put(stored, "demo", eval["demo"]), else: stored

    stored =
      if Map.has_key?(eval, "kind") and eval["kind"] in ["prd", "image", "demo", nil],
        do: Map.put(stored, "kind", eval["kind"]),
        else: stored

    Map.put(tr, "eval", stored)
  end

  defp tr_put_eval(tr, _eval), do: tr

  defp tr_draft?(tr, field, value),
    do: is_map(tr["draft"]) and not is_nil(value) and tr["draft"][field] == value

  defp tr_draft_rev_allowed?(tr, rev) do
    is_map(tr["draft"]) and is_integer(rev) and rev >= 1 and
      is_integer(tr["draft"]["draft_rev"]) and rev <= tr["draft"]["draft_rev"]
  end

  defp tr_anchor_limit("outlook:" <> _, _), do: 264
  defp tr_anchor_limit(_, limit), do: limit

  defp tr_edges(edges) when is_list(edges) do
    edges
    |> Enum.flat_map(fn
      %{"k" => k} = edge when is_binary(k) ->
        if byte_size(k) <= tr_anchor_limit(k, 200),
          do: [%{"k" => k, "t" => edge["t"], "m" => edge["m"] == true}],
          else: []

      _ ->
        []
    end)
    |> Enum.uniq_by(& &1["k"])
    |> Enum.take(@tr_max_edges)
  end

  defp tr_edges(_edges), do: []

  defp tr_text(value, max) when is_binary(value) and byte_size(value) in 1..max//1,
    do: {:ok, value}

  defp tr_text(_value, _max), do: {:error, :invalid_mail_action}

  defp tr_clip(value, max) when is_binary(value) and value != "", do: clip_text(value, max)
  defp tr_clip(_value, _max), do: nil

  @doc """
  Returns true when a `proactive_tr` command transitioned the entry's state.
  Used only for in-memory reply metadata (never persisted).
  """
  def tr_command_changed?(prev_value, next_value, %{"action" => "tr_accept"}) do
    is_nil(prev_value && prev_value["acceptance_receipt"]) and
      is_map(next_value && next_value["acceptance_receipt"])
  end

  def tr_command_changed?(prev_value, next_value, %{"action" => "tr_dismiss"} = command) do
    epoch = command["intent_epoch"]

    get_in(prev_value || %{}, ["tr", "dismissed"]) != epoch and
      get_in(next_value || %{}, ["tr", "dismissed"]) == epoch
  end

  def tr_command_changed?(prev_value, next_value, %{"action" => "tr_save_ack"} = command) do
    epoch = command["intent_epoch"]

    get_in(prev_value || %{}, ["tr", "saved"]) != epoch and
      get_in(next_value || %{}, ["tr", "saved"]) == epoch
  end

  def tr_command_changed?(prev_value, next_value, _command), do: prev_value != next_value

  def public(value) do
    base =
      value
      |> Map.drop(~w(pending last_command display_names presented_seq))
      |> Map.put("saving", not is_nil(value["pending"]))

    case SalixIM.ProactiveScope.compact(base["scope"]) do
      %{} = scope -> Map.put(base, "scope", scope)
      _ -> Map.delete(base, "scope")
    end
  end

  defp maybe_put_entry_field(map, _key, value) when value in [nil, "", %{}], do: map
  defp maybe_put_entry_field(map, key, value), do: Map.put(map, key, value)
end
