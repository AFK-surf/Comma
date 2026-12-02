defmodule SalixIM.Provider.Telegram do
  @moduledoc false

  import SalixIM.Provider.Util

  alias SalixIM.ProviderObservations
  alias SalixIM.TelegramText

  # Runtime-only topic transport. Model calls use open_task_topic, which owns
  # Task authorization and the durable creation reservation.
  def topic_request(connect, method, params) when method in ["getMe", "createForumTopic"] do
    with :ok <- ensure_connected(connect) do
      request(fn ->
        Req.post("#{telegram_api_base(connect)}/bot#{connect["bot_token"]}/#{method}",
          json: params,
          retry: false,
          receive_timeout: 10_000
        )
      end)
    end
  end

  # Runtime-only reaction for group triage (`SalixIM.GroupTriage.Telegram`);
  # no model tool sets reactions.
  def set_reaction(connect, chat_id, message_id, emoji) do
    with :ok <- ensure_connected(connect),
         true <- chat_allowed?(connect, str(chat_id)) || {:error, "chat not allowed"} do
      request(fn ->
        Req.post("#{telegram_api_base(connect)}/bot#{connect["bot_token"]}/setMessageReaction",
          json: %{
            "chat_id" => str(chat_id),
            "message_id" => int_or_string(message_id),
            "reaction" => [%{"type" => "emoji", "emoji" => emoji}]
          },
          retry: false,
          receive_timeout: 10_000
        )
      end)
    end
  end

  defp int_or_string(value) do
    case Integer.parse(str(value)) do
      {int, ""} -> int
      _other -> str(value)
    end
  end

  # ---- Telegram dispatch ----

  @doc """
  Whether a connect serves a chat. Telegram lets anyone write to a bot or add it
  to a group, so a connect with `allowed_chat_ids` takes and sends only those
  chats. A private chat's id is the person's id. A connect without the field
  serves every chat, and a Comma-managed connect is bound to its one peer.
  """
  def chat_allowed?(%{"managed_by" => "comma_product"}, _chat_id), do: true
  def chat_allowed?(%{"allowed_chat_ids" => ids}, chat_id) when is_list(ids), do: chat_id in ids
  def chat_allowed?(_connect, _chat_id), do: true

  def call(agent_id, connect, api, params) do
    with :ok <- ensure_connected(connect),
         :ok <- authorize_call(connect, api, params) do
      do_call_telegram(agent_id, connect, api, params)
    end
  end

  defp do_call_telegram(agent_id, connect, api, params)
       when api in ["telegram.send_message", "telegram.remove_reply_keyboard"] do
    with {:ok, rendered} <-
           TelegramText.message(str(params["text"]), params["text_format"] || "markdown") do
      placement = placement(params)

      placement =
        if api == "telegram.remove_reply_keyboard",
          do: Map.put(placement, "reply_markup", %{"remove_keyboard" => true}),
          else: app_buttons(placement, connect, str(params["text"]))

      send_message(connect, placement, rendered, SystemsClock.monotonic_time())
    end
    |> reply_sent(agent_id, connect, params)
  end

  defp do_call_telegram(agent_id, connect, api, params)
       when api in ["telegram.send_photo", "telegram.send_document"] do
    field = if api == "telegram.send_photo", do: :photo, else: :document

    with {:ok, caption} <-
           TelegramText.caption(str(params["caption"]), params["text_format"] || "markdown"),
         {:ok, upload} <- read_agent_upload(agent_id, params["path"]) do
      fields =
        %{chat_id: str(params["chat_id"])}
        |> Map.put(field, {upload.data, filename: upload.filename})
        |> Map.merge(caption.fields)
        |> maybe_put(:message_thread_id, presence(str(params["message_thread_id"])))
        |> maybe_put(:reply_to_message_id, presence(str(params["reply_to_message_id"])))

      post = fn fields ->
        Req.post(
          "#{telegram_api_base(connect)}/bot#{connect["bot_token"]}/#{telegram_send_file_method(api)}",
          form_multipart: fields,
          plugins: [SalixIM.Multipart],
          retry: false
        )
      end

      response = post.(fields)

      response =
        if fields[:parse_mode] && format_rejected?(response) do
          case TelegramText.caption_fallback(caption.plain) do
            {:ok, fallback} -> post.(fields |> Map.delete(:parse_mode) |> Map.merge(fallback))
            {:error, _} -> response
          end
        else
          response
        end

      request(fn -> response end)
    end
    |> reply_sent(agent_id, connect, params)
  end

  defp do_call_telegram(_agent_id, connect, "telegram.list_chats", params) do
    with {:ok, chats} <-
           ProviderObservations.list_telegram_chats(
             connect["connect_id"],
             params["query"],
             params["limit"]
           ) do
      {:ok, %{"chats" => Enum.filter(chats, &chat_allowed?(connect, str(&1["chat_id"])))}}
    end
  end

  defp do_call_telegram(_agent_id, connect, "telegram.list_users", params) do
    with {:ok, users} <-
           ProviderObservations.list_telegram_users(
             connect["connect_id"],
             params["query"],
             params["limit"]
           ) do
      {:ok, %{"users" => users}}
    end
  end

  defp do_call_telegram(_agent_id, connect, "telegram.get_chat", params) do
    chat_id = str(params["chat_id"])

    case ProviderObservations.get_telegram_chat(connect["connect_id"], chat_id) do
      {:ok, chat} ->
        {:ok, %{"chat" => chat}}

      {:error, :not_found} ->
        post_json(telegram_api_base(connect), "/bot#{connect["bot_token"]}/getChat", %{
          "chat_id" => chat_id
        })

      other ->
        other
    end
  end

  defp do_call_telegram(_agent_id, _connect, _api, _params),
    do: {:error, "unsupported Telegram provider api"}

  # A Comma-managed chat shows no app cards, so the Router gives an app's Comma URL (`internal.apps.*`). Each such
  # URL gets a button under the message that opens the app inside Telegram (`SalixIM.MiniApps.telegram_buttons/2`).
  defp app_buttons(placement, %{"managed_by" => "comma_product", "group_id" => group_id}, text)
       when is_binary(group_id) and group_id != "" do
    case SalixIM.MiniApps.telegram_buttons(group_id, text) do
      [] ->
        placement

      buttons ->
        Map.put(placement, "reply_markup", %{"inline_keyboard" => Enum.map(buttons, &[&1])})
    end
  end

  defp app_buttons(placement, _connect, _text), do: placement

  defp reply_sent({:ok, _} = result, agent_id, connect, params) do
    SalixIM.PrivateChatStatus.provider_reply_sent(agent_id, connect, params)
    result
  end

  defp reply_sent(result, _agent_id, _connect, _params), do: result

  # Observe the actual transport result before the shared provider adapter
  # turns it into the existing public result. Authorization failures never
  # reach this boundary; no peer, credential, or provider text enters telemetry.
  defp placement(params) do
    %{"chat_id" => str(params["chat_id"])}
    |> maybe_put_present("message_thread_id", params["message_thread_id"])
    |> maybe_put_present("reply_parameters", reply_parameters(params))
  end

  defp reply_parameters(%{"reply_to_message_id" => id} = params) when id not in [nil, ""] do
    %{"message_id" => id}
    |> maybe_put_present("allow_sending_without_reply", params["allow_sending_without_reply"])
  end

  defp reply_parameters(_), do: nil

  defp send_message(connect, placement, rendered, started) do
    response =
      post_text(connect, rendered.method, Map.merge(placement, rendered.fields))

    response =
      if rendered.fields["parse_mode"] == "HTML" and format_rejected?(response) do
        case TelegramText.plain_fallback(rendered.plain) do
          {:ok, fields} -> post_text(connect, "sendMessage", Map.merge(placement, fields))
          {:error, _} -> response
        end
      else
        response
      end

    result = request(fn -> response end)
    emit_send(connect, send_outcome(response), started)
    result
  rescue
    exception ->
      emit_send(connect, :error, started)
      reraise exception, __STACKTRACE__
  catch
    kind, reason ->
      emit_send(connect, :error, started)
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  defp post_text(connect, method, body) do
    Req.post("#{telegram_api_base(connect)}/bot#{connect["bot_token"]}/#{method}",
      json: body,
      retry: false
    )
  end

  # Only a definitive parser rejection proves nothing was delivered. Never
  # retry timeouts, 5xx, rate limits or generic 400s as another message format.
  defp format_rejected?(
         {:ok, %{status: 400, body: %{"ok" => false, "description" => description}}}
       )
       when is_binary(description) do
    Enum.any?(
      ["Bad Request: can't parse entities", "Bad Request: can't parse rich message"],
      &String.starts_with?(description, &1)
    )
  end

  defp format_rejected?(_), do: false

  defp send_outcome({:ok, %{status: 403}}), do: :rejected

  defp send_outcome({:ok, %{status: status, body: %{"ok" => false, "error_code" => 403}}})
       when status in 200..299,
       do: :rejected

  defp send_outcome({:ok, %{status: status, body: %{"ok" => true, "result" => _result}}})
       when status in 200..299,
       do: :ok

  defp send_outcome({:error, %Req.TransportError{reason: :timeout}}), do: :timeout
  defp send_outcome({:error, _reason}), do: :unavailable
  defp send_outcome(_response), do: :error

  defp emit_send(connect, outcome, started) do
    surface = if connect["managed_by"] == "comma_product", do: "comma", else: "salix"

    SystemsRuntime.Telemetry.execute(
      [:salix, :operation, :stop],
      %{duration: SystemsClock.monotonic_time() - started},
      %{
        component: "salix_im",
        operation: "telegram_send_message",
        surface: surface,
        outcome: outcome
      }
    )
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  defp authorize_call(%{"managed_by" => "comma_product"} = connect, api, params) do
    peer_id = str(connect["managed_peer_id"])

    cond do
      api not in [
        "telegram.send_message",
        "telegram.remove_reply_keyboard",
        "telegram.send_photo",
        "telegram.send_document",
        "telegram.get_chat"
      ] ->
        {:error, "unsupported Telegram API for a Comma-managed direct message"}

      peer_id == "" or str(params["chat_id"]) != peer_id ->
        {:error, "Telegram chat_id is outside this Comma-managed direct message"}

      true ->
        :ok
    end
  end

  defp authorize_call(_connect, api, _params)
       when api in ["telegram.list_chats", "telegram.list_users"],
       do: :ok

  defp authorize_call(connect, _api, params) do
    if chat_allowed?(connect, str(params["chat_id"])),
      do: :ok,
      else: {:error, "Telegram chat_id is not allowed for this connect"}
  end

  defp telegram_api_base(_connect),
    do:
      :salix_im
      |> SystemsRuntime.get_env(:telegram_api_base_url, "https://api.telegram.org")
      |> str()
      |> default_base("https://api.telegram.org")

  defp telegram_send_file_method("telegram.send_photo"), do: "sendPhoto"
  defp telegram_send_file_method("telegram.send_document"), do: "sendDocument"
end
