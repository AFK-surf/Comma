defmodule SalixIM.ChatPresence.Observed do
  @moduledoc "Projects QQ, Telegram, and WeCom group events without claiming complete coverage."

  @behaviour SalixIM.ChatPresence.Adapter

  alias SalixIM.{ChatPresence, ProviderObservations}
  alias SalixIM.Provider.Telegram
  alias SalixStore.IMChatPresence

  @telegram_groups ~w(group supergroup)
  @telegram_present ~w(member administrator creator)
  @telegram_absent ~w(left kicked)
  @qq_events ~w(GROUP_ADD_ROBOT GROUP_DEL_ROBOT GROUP_AT_MESSAGE_CREATE GROUP_MESSAGE_CREATE)
  @seed_page_size 100

  @impl true
  def fetch_page(_connect, _cursor), do: {:error, :observed_only}

  def qq(connect, type, openid, ts)
      when type in @qq_events and
             is_binary(openid) and openid != "" do
    ChatPresence.project(fn ->
      with {:ok, current, scope} <- ChatPresence.current_scope(connect),
           {:ok, row} <- row(current, "group:" <> openid, nil) do
        if type == "GROUP_DEL_ROBOT",
          do: ChatPresence.mark_left(scope, row["chat_id"], ts),
          else: ChatPresence.observe(scope, row, ts)
      end
    end)
  end

  def qq(_connect, _type, _id, _ts), do: :ok

  def wecom(connect, "group:" <> id = chat_id, ts) when id != "" do
    ChatPresence.project(fn ->
      with {:ok, current, scope} <- ChatPresence.current_scope(connect),
           {:ok, row} <- row(current, chat_id, nil) do
        ChatPresence.observe(scope, row, ts)
      end
    end)
  end

  def wecom(_connect, _chat_id, _ts), do: :ok

  def telegram_membership(connect, %{"chat" => %{"type" => type} = chat} = event, update_id)
      when type in @telegram_groups do
    result =
      ChatPresence.project_result(fn ->
        member = event["new_chat_member"] || %{}
        id = telegram_id(chat["id"])
        bot = telegram_id(get_in(member, ["user", "id"]))

        with true <- is_binary(id) and is_binary(bot),
             {:ok, current, scope} <- ChatPresence.current_scope(connect),
             true <- bot == telegram_id(current["bot_user_id"]),
             status when is_boolean(status) <- telegram_presence(member),
             true <- not status or Telegram.chat_allowed?(current, id),
             ts when is_integer(ts) <- telegram_timestamp(event["date"]),
             {:ok, row} <- row(current, id, chat["title"]) do
          event_scope = Map.put(scope, "event_sequence", telegram_sequence(update_id))

          write =
            if status,
              do: ChatPresence.observe(event_scope, row, ts),
              else: ChatPresence.mark_left(event_scope, id, ts)

          with :ok <- write, do: {:ok, :observed}
        else
          {:error, reason} when reason not in [:not_found, :out_of_scope] -> {:error, reason}
          _ -> {:error, :ignored}
        end
      end)

    if result == :ok, do: {:ok, :observed}, else: result
  end

  def telegram_membership(_connect, _event, _update_id), do: {:error, :ignored}

  defp telegram_presence(%{"status" => status}) when status in @telegram_present, do: true
  defp telegram_presence(%{"status" => status}) when status in @telegram_absent, do: false
  defp telegram_presence(%{"status" => "restricted", "is_member" => member}), do: member
  defp telegram_presence(_member), do: nil

  def telegram_message(connect, %{"chat" => %{"type" => type} = chat} = message, update_id)
      when type in @telegram_groups do
    ChatPresence.project(fn ->
      with id when is_binary(id) <- telegram_id(chat["id"]),
           ts when is_integer(ts) <- telegram_timestamp(message["date"]),
           {:ok, current, scope} <- ChatPresence.current_scope(connect) do
        scope = Map.put(scope, "event_sequence", telegram_sequence(update_id))

        case {telegram_id(message["migrate_to_chat_id"]),
              telegram_id(message["migrate_from_chat_id"])} do
          {new, _} when is_binary(new) ->
            migrate_telegram(current, scope, id, new, chat["title"], ts)

          {_, old} when is_binary(old) ->
            migrate_telegram(current, scope, old, id, chat["title"], ts)

          _ ->
            with true <- Telegram.chat_allowed?(current, id),
                 {:ok, row} <- row(current, id, chat["title"]) do
              ChatPresence.observe(scope, row, ts)
            end
        end
      end
    end)
  end

  def telegram_message(_connect, _message, _update_id), do: :ok

  defp migrate_telegram(connect, scope, old, new, name, ts) when old != new do
    case {Telegram.chat_allowed?(connect, old), Telegram.chat_allowed?(connect, new)} do
      {_, true} ->
        with {:ok, row} <- row(connect, new, name) do
          ChatPresence.move_observed_chat(scope, old, row, ts)
        end

      {true, false} ->
        ChatPresence.move_observed_chat(scope, old, %{}, ts)

      {false, false} ->
        :ok
    end
  end

  defp migrate_telegram(_connect, _scope, id, id, _name, _ts), do: :ok

  @doc "Seeds one bounded page of existing S3 group observations."
  def seed_page(connect, cursor \\ nil)

  def seed_page(%{"provider" => provider} = connect, cursor)
      when provider in ["qq", "telegram"] do
    with {:ok, current, scope} <- ChatPresence.current_scope(connect),
         {:ok, records, next} <-
           ProviderObservations.coverage_seed_page(current, cursor, @seed_page_size),
         {:ok, current, ^scope} <- ChatPresence.current_scope(connect) do
      seeds = Enum.flat_map(records, &seed_row(current, &1))

      case IMChatPresence.seed(scope, seeds, DateTime.to_naive(SystemsClock.utc_now())) do
        {:ok, count} -> {:ok, count, next}
        {:error, _} = error -> error
      end
    else
      {:ok, _, _} -> {:error, :connect_changed}
      {:error, _} = error -> error
    end
  end

  def seed_page(_connect, _cursor), do: {:error, :unsupported_provider}

  defp seed_row(%{"provider" => "qq"} = connect, %{"chat_id" => "group:" <> _ = id} = observed) do
    case observed["present"] do
      true ->
        seed_row(
          connect,
          id,
          observed["name"],
          observed["last_message_at"] || observed["updated_at"],
          true
        )

      false ->
        seed_row(connect, id, nil, observed["updated_at"], false)

      _ ->
        []
    end
  end

  defp seed_row(%{"provider" => "telegram"} = connect, %{"chat_type" => type} = observed)
       when type in @telegram_groups do
    id = observed["chat_id"]

    if Telegram.chat_allowed?(connect, id),
      do: seed_row(connect, id, observed["title"], observed["last_message_at"], true),
      else: []
  end

  defp seed_row(_connect, _observed), do: []

  defp seed_row(connect, id, name, timestamp, present) do
    with ts when is_integer(ts) and ts > 0 <- observation_timestamp(timestamp),
         # Historical records omit bot identity. Only records from the current
         # known installation can be attributed safely to a reused Connect ID.
         true <-
           div(ts, 1_000) >=
             (connect["coverage_identity_started_at"] || connect["connected_at"] || 0),
         {:ok, row} <- row(connect, id, name) do
      [Map.merge(row, %{"last_event_ts" => ts, "present" => present})]
    else
      _ -> []
    end
  end

  defp observation_timestamp(ts) when is_integer(ts) and ts >= 1_000_000_000_000, do: ts * 1_000
  defp observation_timestamp(ts), do: telegram_timestamp(ts)

  defp telegram_sequence(id) when is_integer(id) and id > 0, do: id
  defp telegram_sequence(_id), do: nil

  defp telegram_timestamp(ts) when is_integer(ts) and ts > 0, do: ts * 1_000_000
  defp telegram_timestamp(_ts), do: nil

  defp telegram_id(id) when is_integer(id) and id != 0, do: Integer.to_string(id)

  defp telegram_id(id) when is_binary(id) do
    case Integer.parse(id) do
      {number, ""} when number != 0 -> Integer.to_string(number)
      _ -> nil
    end
  end

  defp telegram_id(_id), do: nil

  defp row(%{"provider" => "qq"} = connect, "group:" <> id = chat_id, name) when id != "",
    do: bot_row("qq", connect["app_id"], chat_id, id, name)

  defp row(%{"provider" => "wecom"} = connect, "group:" <> id = chat_id, name) when id != "",
    do: bot_row("wecom", connect["corp_id"] || connect["app_id"], chat_id, id, name)

  defp row(%{"provider" => "telegram"}, id, name) when is_binary(id) and id != "",
    do: {:ok, presence_row(id, "telegram:" <> id, "global", name)}

  defp row(_connect, _id, _name), do: {:error, :invalid_chat}

  defp bot_row(provider, bot, chat_id, id, name) when is_binary(bot) and bot != "",
    do: {:ok, presence_row(chat_id, "#{provider}:#{bot}:#{id}", "bot", name)}

  defp bot_row(_provider, _bot, _chat_id, _id, _name), do: {:error, :invalid_bot}

  defp presence_row(id, key, scope, name) do
    %{
      "chat_id" => id,
      "dedupe_key" => key,
      "dedupe_scope" => scope,
      "name" => if(is_binary(name) and name != "", do: name),
      "observed_boundary" => "unknown",
      "boundary_basis" => "platform_no_boundary"
    }
  end
end
