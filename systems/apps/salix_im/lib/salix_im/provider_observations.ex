defmodule SalixIM.ProviderObservations do
  @moduledoc false

  alias SalixStore.{CasRecord, Keys, S3}

  @scan_page_size 500
  # How many message ids a QQ chat remembers to recognize a redelivery.
  @qq_recent_message_ids 32
  @qq_message_refs 64
  # Bounded expression-context caps per connect / chat.
  @max_lark_suite_emojis 128
  @max_emoji_name_bytes 64
  @max_emoji_count 10_000
  @max_telegram_available_reactions 128
  @max_telegram_observed_reactions 64
  @max_telegram_message_custom_emojis 32
  @max_telegram_custom_emojis_per_message 16
  # A Feishu or Lark event names its sender by id only. Records written before
  # the sender's name was dropped hold the event's `sender_type` ("user") as
  # the name, so a listed user carries ids only.
  @unobserved_user_fields ~w(name email)

  def upsert_telegram_chat(connect, attrs) when is_map(connect) and is_map(attrs) do
    connect_id = connect["connect_id"]
    chat_id = trim(attrs["chat_id"])

    if chat_id == "" do
      :ok
    else
      upsert(Keys.ctl_im_telegram_chat(connect_id, chat_id), %{
        "connect_id" => connect_id,
        "chat_id" => chat_id,
        "chat_type" => trim(attrs["chat_type"]),
        "title" => trim(attrs["title"]),
        "username" => trim(attrs["username"]),
        "last_message_at" => attrs["last_message_at"] || now()
      })
    end
  end

  def upsert_telegram_user(connect, attrs) when is_map(connect) and is_map(attrs) do
    connect_id = connect["connect_id"]
    user_id = trim(attrs["user_id"])

    if user_id == "" do
      :ok
    else
      upsert(Keys.ctl_im_telegram_user(connect_id, user_id), %{
        "connect_id" => connect_id,
        "user_id" => user_id,
        "username" => trim(attrs["username"]),
        "display_name" => trim(attrs["display_name"]),
        "is_bot" => attrs["is_bot"] == true,
        "last_seen_at" => attrs["last_seen_at"] || now()
      })
    end
  end

  def list_telegram_chats(connect_id, query, limit) do
    with {:ok, records} <- scan_records(Keys.ctl_im_telegram_chats_prefix(connect_id)) do
      {:ok,
       records
       |> filter(query, ["chat_id", "title", "username"])
       |> Enum.take(clamp_limit(limit))}
    end
  end

  def list_telegram_users(connect_id, query, limit) do
    with {:ok, records} <- scan_records(Keys.ctl_im_telegram_users_prefix(connect_id)) do
      {:ok,
       records
       |> filter(query, ["user_id", "username", "display_name"])
       |> Enum.take(clamp_limit(limit))}
    end
  end

  def get_telegram_chat(connect_id, chat_id),
    do: CasRecord.get(Keys.ctl_im_telegram_chat(connect_id, trim(chat_id)))

  @doc """
  Records Telegram `getChat` (`ChatFullInfo`) metadata for a chat, including
  admin-configured `available_reactions` and group sticker/custom-emoji pack
  names, without discarding previously observed message fields.
  """
  def record_telegram_chat_info(connect, chat_id, chat_info)
      when is_map(connect) and is_map(chat_info) do
    connect_id = trim(connect["connect_id"])
    chat_id = trim(chat_id)

    if connect_id == "" or chat_id == "" do
      :ok
    else
      now = now()

      {mode, reactions} =
        case chat_info["available_reactions"] do
          list when is_list(list) -> {"explicit", normalize_telegram_reactions(list)}
          _all -> {"all", []}
        end

      attrs =
        %{
          "connect_id" => connect_id,
          "chat_id" => chat_id,
          "available_reactions_mode" => mode,
          "available_reactions" => reactions,
          "sticker_set_name" => trim(chat_info["sticker_set_name"]),
          "custom_emoji_sticker_set_name" => trim(chat_info["custom_emoji_sticker_set_name"]),
          "chat_info_synced_at" => now
        }
        |> maybe_put_nonblank("chat_type", trim(chat_info["type"]))
        |> maybe_put_nonblank("title", trim(chat_info["title"]))
        |> maybe_put_nonblank("username", trim(chat_info["username"]))

      upsert(Keys.ctl_im_telegram_chat(connect_id, chat_id), attrs)
    end
  end

  def record_telegram_chat_info(_connect, _chat_id, _chat_info), do: :ok

  @doc """
  Records reactions observed on a Telegram message (`message_reaction` update):
  tracks bounded reaction counts for the chat and remembers which
  `custom_emoji_id`s are present on recent messages (Telegram lets bots react
  with a custom emoji already present on that message).
  """
  def record_telegram_reaction(connect, chat_id, message_id, reaction_items)
      when is_map(connect) and is_list(reaction_items) do
    connect_id = trim(connect["connect_id"])
    chat_id = trim(chat_id)
    message_id = trim(message_id)
    normalized = normalize_telegram_reactions(reaction_items)

    if connect_id == "" or chat_id == "" or normalized == [] do
      :ok
    else
      now = now()

      custom_ids =
        normalized
        |> Enum.flat_map(fn
          %{"type" => "custom_emoji", "custom_emoji_id" => id} -> [id]
          _ -> []
        end)
        |> Enum.uniq()
        |> Enum.take(@max_telegram_custom_emojis_per_message)

      tokens =
        Enum.flat_map(normalized, fn
          %{"type" => "emoji", "emoji" => emoji} -> [emoji]
          %{"type" => "custom_emoji", "custom_emoji_id" => id} -> ["custom_emoji:" <> id]
          _ -> []
        end)

      CasRecord.update(Keys.ctl_im_telegram_chat(connect_id, chat_id), fn current ->
        base =
          current ||
            %{
              "connect_id" => connect_id,
              "chat_id" => chat_id,
              "created_at" => now
            }

        observed =
          merge_emoji_counts(
            base["observed_reactions"],
            tokens,
            now,
            @max_telegram_observed_reactions
          )

        msg_customs =
          update_telegram_message_custom_emojis(
            base["message_custom_emojis"],
            message_id,
            custom_ids
          )

        base
        |> Map.put("observed_reactions", observed)
        |> Map.put("message_custom_emojis", msg_customs)
        |> Map.put("updated_at", now)
      end)
      |> case do
        {:ok, _chat} -> :ok
        other -> other
      end
    end
  end

  def record_telegram_reaction(_connect, _chat_id, _message_id, _reaction_items), do: :ok

  @doc """
  Records the newest message a QQ chat sent to the bot. QQ accepts a reply to
  that message for a few minutes and a few times; `reserve_qq_reply/4` spends
  those replies.
  """
  def upsert_qq_chat(connect, attrs) when is_map(connect) and is_map(attrs) do
    connect_id = connect["connect_id"]
    chat_id = trim(attrs["chat_id"])

    message_id = trim(attrs["message_id"])
    # The index QQ quotes this message by; see `remember_qq_sent_message/4`.
    ref = trim(attrs["message_ref"])

    if chat_id == "" do
      :ok
    else
      now = now()

      observed = %{
        "connect_id" => connect_id,
        "chat_id" => chat_id,
        "chat_type" => trim(attrs["chat_type"]),
        "last_sender_id" => trim(attrs["sender_id"]),
        "last_sender_name" => trim(attrs["sender_name"]),
        "last_message_id" => message_id,
        "last_message_at" => attrs["message_at"] || now,
        "reply_seq" => 0,
        # A chat that writes is one the bot is in; see `note_qq_chat/4`.
        "present" => true,
        "updated_at" => now
      }

      # The newest message is the one a reply answers, and it only moves
      # forward. A message seen before is a redelivery, whatever arrived since:
      # the replies made to it stay counted, because QQ refuses a second reply
      # with a used sequence number. QQ's send time has one-second precision,
      # so the ids seen lately decide, and the time only rejects a message
      # older than the newest one.
      CasRecord.update(Keys.ctl_im_qq_chat(connect_id, chat_id), fn
        nil ->
          observed
          |> Map.put("created_at", now)
          |> Map.put("recent_message_ids", [message_id])
          |> put_message_ref(message_id, ref)

        current ->
          seen = List.wrap(current["recent_message_ids"])

          if message_id == "" or message_id == current["last_message_id"] or message_id in seen or
               num(current["last_message_at"]) > observed["last_message_at"] do
            {:unchanged, current}
          else
            current
            |> Map.merge(observed)
            |> Map.put(
              "recent_message_ids",
              Enum.take([message_id | seen], @qq_recent_message_ids)
            )
            |> put_message_ref(message_id, ref)
          end
      end)
      |> case do
        {:ok, _chat} -> :ok
        other -> other
      end
    end
  end

  @doc "Records whether a QQ chat currently accepts proactive messages from the bot."
  def set_qq_chat_proactive(connect, chat_id, chat_type, proactive?)
      when is_map(connect) and is_boolean(proactive?) do
    connect_id = connect["connect_id"]
    chat_id = trim(chat_id)

    if chat_id == "" do
      :ok
    else
      upsert(Keys.ctl_im_qq_chat(connect_id, chat_id), %{
        "connect_id" => connect_id,
        "chat_id" => chat_id,
        "chat_type" => chat_type,
        "proactive" => proactive?
      })
    end
  end

  @doc """
  Records a message the bot sent to a QQ chat: its ID, so that the bot can
  take back what it sent and nothing else, and the index QQ quotes it by when
  QQ returned one.
  """
  def remember_qq_sent_message(connect, chat_id, message_id, ref) when is_map(connect) do
    {chat_id, message_id, ref} = {trim(chat_id), trim(message_id), trim(ref)}

    if chat_id == "" or message_id == "" do
      :ok
    else
      connect_id = connect["connect_id"]

      CasRecord.update(Keys.ctl_im_qq_chat(connect_id, chat_id), fn current ->
        chat =
          current ||
            %{
              "connect_id" => connect_id,
              "chat_id" => chat_id,
              "chat_type" =>
                if(String.starts_with?(chat_id, "group:"), do: "group", else: "private"),
              "created_at" => now()
            }

        sent = chat["sent_message_ids"] |> List.wrap() |> List.delete(message_id)

        chat
        |> Map.put("sent_message_ids", Enum.take([message_id | sent], @qq_message_refs))
        |> put_message_ref(message_id, ref)
      end)
      |> case do
        {:ok, _chat} -> :ok
        other -> other
      end
    end
  end

  @doc "True when the bot sent this message to the chat lately."
  def qq_sent_message?(connect_id, chat_id, message_id) do
    case get_qq_chat(connect_id, chat_id) do
      {:ok, %{"sent_message_ids" => sent}} when is_list(sent) -> trim(message_id) in sent
      _none -> false
    end
  end

  defp put_message_ref(chat, message_id, ref) when message_id != "" and ref != "" do
    kept = chat["message_refs"] |> List.wrap() |> Enum.reject(&match?([^message_id, _ref], &1))
    Map.put(chat, "message_refs", Enum.take([[message_id, ref] | kept], @qq_message_refs))
  end

  defp put_message_ref(chat, _message_id, _ref), do: chat

  @doc "The quote index kept for a message of a QQ chat, or `nil`."
  def qq_message_ref(connect_id, chat_id, message_id) do
    message_id = trim(message_id)

    case get_qq_chat(connect_id, chat_id) do
      {:ok, %{"message_refs" => refs}} when is_list(refs) ->
        Enum.find_value(refs, fn
          [^message_id, ref] -> ref
          _other -> nil
        end)

      _none ->
        nil
    end
  end

  @doc """
  Records facts QQ reported about a chat outside a message: the bot joined or
  left a group, a person added or removed the bot, or the group's name.
  """
  def note_qq_chat(connect, chat_id, chat_type, facts)
      when is_map(connect) and is_map(facts) do
    connect_id = connect["connect_id"]
    chat_id = trim(chat_id)

    if chat_id == "" do
      :ok
    else
      upsert(
        Keys.ctl_im_qq_chat(connect_id, chat_id),
        facts
        |> Map.take(~w(present name added_by added_from))
        |> Map.merge(%{
          "connect_id" => connect_id,
          "chat_id" => chat_id,
          "chat_type" => chat_type
        })
      )
    end
  end

  def get_qq_chat(connect_id, chat_id),
    do: CasRecord.get(Keys.ctl_im_qq_chat(connect_id, trim(chat_id)))

  def list_qq_chats(connect_id, query, limit) do
    with {:ok, records} <- scan_records(Keys.ctl_im_qq_chats_prefix(connect_id)) do
      {:ok,
       records
       |> filter(query, ["chat_id", "chat_type", "name", "last_sender_name"])
       |> Enum.take(clamp_limit(limit))}
    end
  end

  @doc """
  Takes the next reply to the chat's newest message.

  Returns `{:ok, message_id, seq}` while that message is younger than
  `window_ms` and has fewer than `max_replies` replies, and `:none` otherwise
  or for a chat that never wrote to the bot.
  """
  def reserve_qq_reply(connect_id, chat_id, window_ms, max_replies) do
    now = now()

    CasRecord.update(
      Keys.ctl_im_qq_chat(connect_id, trim(chat_id)),
      fn current ->
        message_id = trim(current["last_message_id"])
        seq = num(current["reply_seq"])

        if message_id != "" and now - num(current["last_message_at"]) < window_ms and
             seq < max_replies,
           do: Map.put(current, "reply_seq", seq + 1),
           else: {:error, :no_reply_window}
      end,
      create: false
    )
    |> case do
      {:ok, %{"last_message_id" => message_id, "reply_seq" => seq}} -> {:ok, message_id, seq}
      _none -> :none
    end
  end

  @doc """
  Records the newest message a LINE chat sent to the bot, with the reply
  token LINE gave for it. A reply with that token is free; any other send is
  a push message, which counts against the channel's monthly quota.
  `take_line_reply_token/3` spends the token.
  """
  def upsert_line_chat(connect, attrs) when is_map(connect) and is_map(attrs) do
    connect_id = connect["connect_id"]
    chat_id = trim(attrs["chat_id"])
    message_at = attrs["message_at"] || now()

    if chat_id == "" do
      :ok
    else
      observed = %{
        "connect_id" => connect_id,
        "chat_id" => chat_id,
        "chat_type" => trim(attrs["chat_type"]),
        "last_sender_id" => trim(attrs["sender_id"]),
        "last_message_id" => trim(attrs["message_id"]),
        "last_message_at" => message_at,
        "reply_token" => trim(attrs["reply_token"]),
        "updated_at" => now()
      }

      # A redelivered or late event never replaces a newer message's token.
      CasRecord.update(Keys.ctl_im_line_chat(connect_id, chat_id), fn
        nil ->
          Map.put(observed, "created_at", observed["updated_at"])

        current ->
          if num(current["last_message_at"]) > message_at or
               trim(current["last_message_id"]) == observed["last_message_id"],
             do: {:unchanged, current},
             else: Map.merge(current, observed)
      end)
      |> case do
        {:ok, _chat} -> :ok
        other -> other
      end
    end
  end

  @doc """
  Takes the reply token of the chat's newest message once, while it is
  younger than `max_age_ms`. Returns `{:ok, token}` or `:none`.
  """
  def take_line_reply_token(connect_id, chat_id, max_age_ms) do
    now = now()

    CasRecord.update(
      Keys.ctl_im_line_chat(connect_id, trim(chat_id)),
      fn current ->
        token = trim(current["reply_token"])

        if token != "" and now - num(current["last_message_at"]) < max_age_ms,
          do: current |> Map.put("reply_token", "") |> Map.put("taken_reply_token", token),
          else: {:error, :no_reply_token}
      end,
      create: false
    )
    |> case do
      {:ok, %{"taken_reply_token" => token}} when token != "" -> {:ok, token}
      _none -> :none
    end
  end

  def get_line_chat(connect_id, chat_id),
    do: CasRecord.get(Keys.ctl_im_line_chat(connect_id, trim(chat_id)))

  def list_line_chats(connect_id, query, limit) do
    with {:ok, records} <- scan_records(Keys.ctl_im_line_chats_prefix(connect_id)) do
      {:ok,
       records
       |> Enum.map(&Map.drop(&1, ["reply_token", "taken_reply_token"]))
       |> filter(query, ["chat_id", "chat_type"])
       |> Enum.take(clamp_limit(limit))}
    end
  end

  def upsert_feishu_chat(connect, attrs) when is_map(connect) and is_map(attrs) do
    connect_id = connect["connect_id"]
    chat_id = trim(attrs["chat_id"])

    if chat_id == "" do
      :ok
    else
      upsert(Keys.ctl_im_feishu_chat(connect_id, chat_id), %{
        "connect_id" => connect_id,
        "chat_id" => chat_id,
        "chat_type" => trim(attrs["chat_type"]),
        "name" => trim(attrs["name"]),
        "last_message_at" => attrs["last_message_at"] || now()
      })
    end
  end

  def upsert_feishu_user(connect, attrs) when is_map(connect) and is_map(attrs) do
    connect_id = connect["connect_id"]
    open_id = trim(attrs["open_id"])

    if open_id == "" do
      :ok
    else
      upsert(Keys.ctl_im_feishu_user(connect_id, open_id), %{
        "connect_id" => connect_id,
        "open_id" => open_id,
        "union_id" => trim(attrs["union_id"]),
        "user_id" => trim(attrs["user_id"]),
        "last_seen_at" => attrs["last_seen_at"] || now()
      })
    end
  end

  def list_feishu_chats(connect_id, query, limit) do
    with {:ok, records} <- scan_records(Keys.ctl_im_feishu_chats_prefix(connect_id)) do
      {:ok,
       records
       |> filter(query, ["chat_id", "chat_type", "name"])
       |> Enum.take(clamp_limit(limit))}
    end
  end

  def list_feishu_users(connect_id, query, limit) do
    with {:ok, records} <- scan_records(Keys.ctl_im_feishu_users_prefix(connect_id)) do
      {:ok,
       records
       |> Enum.map(&Map.drop(&1, @unobserved_user_fields))
       |> filter(query, ["open_id", "union_id", "user_id"])
       |> Enum.take(clamp_limit(limit))}
    end
  end

  def upsert_lark_chat(connect, attrs) when is_map(connect) and is_map(attrs) do
    connect_id = connect["connect_id"]
    chat_id = trim(attrs["chat_id"])

    if chat_id == "" do
      :ok
    else
      upsert(Keys.ctl_im_lark_chat(connect_id, chat_id), %{
        "connect_id" => connect_id,
        "chat_id" => chat_id,
        "chat_type" => trim(attrs["chat_type"]),
        "name" => trim(attrs["name"]),
        "last_message_at" => attrs["last_message_at"] || now()
      })
    end
  end

  def upsert_lark_user(connect, attrs) when is_map(connect) and is_map(attrs) do
    connect_id = connect["connect_id"]
    open_id = trim(attrs["open_id"])

    if open_id == "" do
      :ok
    else
      upsert(Keys.ctl_im_lark_user(connect_id, open_id), %{
        "connect_id" => connect_id,
        "open_id" => open_id,
        "union_id" => trim(attrs["union_id"]),
        "user_id" => trim(attrs["user_id"]),
        "last_seen_at" => attrs["last_seen_at"] || now()
      })
    end
  end

  def list_lark_chats(connect_id, query, limit) do
    with {:ok, records} <- scan_records(Keys.ctl_im_lark_chats_prefix(connect_id)) do
      {:ok,
       records
       |> filter(query, ["chat_id", "chat_type", "name"])
       |> Enum.take(clamp_limit(limit))}
    end
  end

  def list_lark_users(connect_id, query, limit) do
    with {:ok, records} <- scan_records(Keys.ctl_im_lark_users_prefix(connect_id)) do
      {:ok,
       records
       |> Enum.map(&Map.drop(&1, @unobserved_user_fields))
       |> filter(query, ["open_id", "union_id", "user_id"])
       |> Enum.take(clamp_limit(limit))}
    end
  end

  @doc "Records one observed Feishu or Lark reaction `emoji_type` for `connect_id`."
  def record_lark_suite_emoji(provider, connect_id, emoji_type, opts \\ [])
      when provider in ["feishu", "lark"] do
    record_lark_suite_emojis(provider, connect_id, [emoji_type], opts)
  end

  @doc """
  Records observed Feishu or Lark reaction `emoji_type`s for `connect_id` in
  one bounded CAS record. Pass `mark_sampled: true` when updating after a
  history `list_reactions` sample so callers respect the sample TTL.
  """
  def record_lark_suite_emojis(provider, connect_id, emoji_types, opts \\ [])
      when provider in ["feishu", "lark"] and is_list(emoji_types) do
    connect_id = trim(connect_id)
    mark_sampled? = Keyword.get(opts, :mark_sampled, false)
    valid = Enum.filter(emoji_types, &valid_lark_emoji_type?/1) |> Enum.map(&String.trim/1)

    if connect_id == "" or (valid == [] and not mark_sampled?) do
      :ok
    else
      now = now()

      CasRecord.update(lark_suite_emojis_key(provider, connect_id), fn current ->
        base =
          current ||
            %{
              "connect_id" => connect_id,
              "provider" => provider,
              "emojis" => %{},
              "created_at" => now
            }

        emojis =
          merge_emoji_counts(base["emojis"], valid, now, @max_lark_suite_emojis)

        base
        |> Map.put("emojis", emojis)
        |> then(&if(mark_sampled?, do: Map.put(&1, "last_sampled_at", now), else: &1))
        |> Map.put("updated_at", now)
      end)
      |> case do
        {:ok, _record} -> :ok
        other -> other
      end
    end
  end

  @doc "Reads the bounded observed emoji record for a Feishu or Lark connect."
  def get_lark_suite_emojis(provider, connect_id) when provider in ["feishu", "lark"] do
    connect_id = trim(connect_id)

    if connect_id == "",
      do: {:error, :not_found},
      else: CasRecord.get(lark_suite_emojis_key(provider, connect_id))
  end

  defp lark_suite_emojis_key("feishu", connect_id), do: Keys.ctl_im_feishu_emojis(connect_id)
  defp lark_suite_emojis_key("lark", connect_id), do: Keys.ctl_im_lark_emojis(connect_id)

  defp valid_lark_emoji_type?(value) when is_binary(value) do
    trimmed = String.trim(value)

    byte_size(trimmed) in 1..@max_emoji_name_bytes and String.valid?(trimmed) and
      not Regex.match?(~r/[\x00-\x1F\x7F\s]/u, trimmed)
  end

  defp valid_lark_emoji_type?(_value), do: false

  defp merge_emoji_counts(existing, tokens, now, max_entries) do
    existing = if is_map(existing), do: existing, else: %{}

    updated =
      Enum.reduce(tokens, existing, fn token, acc ->
        current = Map.get(acc, token)
        prev_count = if is_map(current), do: num(current["count"]), else: 0
        next_count = min(prev_count + 1, @max_emoji_count)
        Map.put(acc, token, %{"count" => next_count, "last_seen_at" => now})
      end)

    if map_size(updated) <= max_entries do
      updated
    else
      updated
      |> Enum.sort_by(fn {token, meta} -> {-num(meta["last_seen_at"]), token} end)
      |> Enum.take(max_entries)
      |> Map.new()
    end
  end

  defp normalize_telegram_reactions(items) do
    items
    |> Enum.flat_map(fn
      %{"type" => "emoji", "emoji" => emoji} when is_binary(emoji) ->
        case String.trim(emoji) do
          "" -> []
          trimmed -> [%{"type" => "emoji", "emoji" => trimmed}]
        end

      %{"type" => "custom_emoji", "custom_emoji_id" => id} when is_binary(id) ->
        case String.trim(id) do
          "" ->
            []

          trimmed ->
            if byte_size(trimmed) <= @max_emoji_name_bytes,
              do: [%{"type" => "custom_emoji", "custom_emoji_id" => trimmed}],
              else: []
        end

      _other ->
        []
    end)
    |> Enum.uniq()
    |> Enum.take(@max_telegram_available_reactions)
  end

  defp update_telegram_message_custom_emojis(existing, "", _custom_ids),
    do: List.wrap(existing)

  defp update_telegram_message_custom_emojis(existing, _message_id, []),
    do: List.wrap(existing)

  defp update_telegram_message_custom_emojis(existing, message_id, custom_ids) do
    existing = List.wrap(existing)

    prev_ids =
      Enum.find_value(existing, [], fn
        %{"message_id" => ^message_id, "custom_emoji_ids" => ids} when is_list(ids) -> ids
        _ -> nil
      end)

    merged_ids =
      (prev_ids ++ custom_ids)
      |> Enum.uniq()
      |> Enum.take(@max_telegram_custom_emojis_per_message)

    rest = Enum.reject(existing, &match?(%{"message_id" => ^message_id}, &1))

    [%{"message_id" => message_id, "custom_emoji_ids" => merged_ids} | rest]
    |> Enum.take(@max_telegram_message_custom_emojis)
  end

  defp maybe_put_nonblank(map, _key, ""), do: map
  defp maybe_put_nonblank(map, key, value), do: Map.put(map, key, value)

  @doc false
  def coverage_seed_page(%{"provider" => provider, "connect_id" => connect_id}, cursor, limit)
      when provider in ["qq", "telegram"] and limit in 1..100 do
    {prefix, key_for} =
      case provider do
        "qq" ->
          {Keys.ctl_im_qq_chats_prefix(connect_id), &Keys.ctl_im_qq_chat(connect_id, &1)}

        "telegram" ->
          {Keys.ctl_im_telegram_chats_prefix(connect_id),
           &Keys.ctl_im_telegram_chat(connect_id, &1)}
      end

    list_opts = [max_keys: limit]

    list_opts =
      if cursor, do: Keyword.put(list_opts, :continuation_token, cursor), else: list_opts

    with {:ok, %{objects: objects, next: next}} <- S3.list(prefix, list_opts),
         true <- length(objects) <= limit and (is_nil(next) or (next != cursor and objects != [])) do
      Enum.reduce_while(objects, {:ok, []}, fn %{key: key}, {:ok, rows} ->
        case CasRecord.get(key, :invalid_observation_record) do
          {:ok, %{"connect_id" => ^connect_id, "chat_id" => id} = row}
          when is_binary(id) and id != "" ->
            if key_for.(id) == key,
              do: {:cont, {:ok, [row | rows]}},
              else: {:halt, {:error, :invalid_observation_record}}

          {:error, reason} ->
            {:halt, {:error, reason}}

          _ ->
            {:halt, {:error, :invalid_observation_record}}
        end
      end)
      |> case do
        {:ok, rows} -> {:ok, rows, next}
        {:error, _} = error -> error
      end
    else
      false -> {:error, :invalid_pagination}
      {:error, _} = error -> error
    end
  end

  defp scan_records(prefix), do: scan_records_page(prefix, nil, MapSet.new(), [])

  defp scan_records_page(prefix, token, seen, acc) do
    opts = [max_keys: @scan_page_size]
    opts = if token, do: Keyword.put(opts, :continuation_token, token), else: opts

    case S3.list(prefix, opts) do
      {:ok, %{objects: objects, next: next}} ->
        case load_observation_records(objects, acc) do
          {:ok, records} when is_nil(next) ->
            {:ok, Enum.reverse(records)}

          {:ok, records} when is_binary(next) and next != "" ->
            if MapSet.member?(seen, next) do
              {:error, :invalid_pagination}
            else
              scan_records_page(prefix, next, MapSet.put(seen, next), records)
            end

          {:ok, _records} ->
            {:error, :invalid_pagination}

          {:error, _reason} = error ->
            error
        end

      {:error, _reason} = error ->
        error

      other ->
        {:error, {:observation_scan_failed, other}}
    end
  end

  defp load_observation_records(objects, acc) do
    Enum.reduce_while(objects, {:ok, acc}, fn %{key: key}, {:ok, records} ->
      case CasRecord.get(key, :invalid_observation_record) do
        {:ok, record} -> {:cont, {:ok, [record | records]}}
        {:error, reason} -> {:halt, {:error, {:observation_record_unavailable, key, reason}}}
      end
    end)
  end

  defp upsert(key, attrs) do
    now = now()

    rec =
      attrs
      |> Enum.reject(fn {_k, v} -> is_nil(v) end)
      |> Map.new()
      |> Map.put_new("created_at", now)
      |> Map.put("updated_at", now)

    CasRecord.update(key, fn
      nil ->
        rec

      current ->
        rec
        |> Map.put("created_at", current["created_at"] || now)
        |> then(&Map.merge(current, &1))
    end)
    |> case do
      {:ok, _} -> :ok
      other -> other
    end
  end

  defp filter(records, query, fields) do
    query = String.downcase(trim(query))

    records
    |> Enum.sort_by(&(&1["updated_at"] || 0), :desc)
    |> Enum.filter(fn rec ->
      query == "" or
        Enum.any?(fields, fn field ->
          rec[field]
          |> trim()
          |> String.downcase()
          |> String.contains?(query)
        end)
    end)
  end

  defp clamp_limit(limit) do
    case num(limit) do
      n when n <= 0 -> 50
      n when n > 100 -> 100
      n -> n
    end
  end

  defp trim(nil), do: ""
  defp trim(value) when is_binary(value), do: String.trim(value)
  defp trim(value), do: value |> to_string() |> String.trim()
  defp num(value) when is_integer(value), do: value
  defp num(value) when is_float(value), do: trunc(value)

  defp num(value) when is_binary(value) do
    case Integer.parse(value) do
      {n, _} -> n
      :error -> 0
    end
  end

  defp num(_), do: 0
  defp now, do: SystemsClock.system_time(:millisecond)
end
