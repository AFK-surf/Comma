defmodule SalixIM.Provider.LarkSuite.Messages do
  @moduledoc false

  import SalixIM.Provider.Util, only: [ensure_connected: 1, int_or: 2, maybe_put: 3, str: 1]

  alias SalixIM.Provider.LarkSuite.Message

  @unknown_delivery_message "Delivery outcome is unknown because the request timed out or lost connection after dispatch. " <>
                              "Do NOT resend this message and do NOT fall back to another messaging platform; check the target conversation or ask the user."

  @doc "Standard message returned when a post-dispatch send outcome is unknown."
  @spec unknown_delivery_message() :: String.t()
  def unknown_delivery_message, do: @unknown_delivery_message

  @doc """
  Returns `true` when an error from a Feishu/Lark write request indicates an
  ambiguous post-dispatch transport/timeout/5xx outcome.
  """
  @spec ambiguous_write_error?(term()) :: boolean()
  def ambiguous_write_error?(reason) when is_binary(reason) do
    down = String.downcase(reason)

    if String.contains?(down, "tenant_access_token") do
      false
    else
      String.contains?(down, "write outcome unknown") or
        String.contains?(down, "http 502") or
        String.contains?(down, "http 503") or
        String.contains?(down, "http 504") or
        String.contains?(down, ":timeout") or
        String.contains?(down, "timeout") or
        String.contains?(down, ":closed") or
        String.contains?(down, "econnreset")
    end
  end

  def ambiguous_write_error?(:delivery_outcome_unknown), do: true
  def ambiguous_write_error?(:timeout), do: true
  def ambiguous_write_error?(:closed), do: true
  def ambiguous_write_error?(:econnreset), do: true
  def ambiguous_write_error?(_reason), do: false

  @doc """
  Maps an ambiguous Feishu/Lark write error in native `im_api.*` operations to
  an explicit `unknown_delivery_outcome_do_not_retry` error string.
  """
  @spec wrap_native_write_result({:ok, term()} | {:error, term()}) ::
          {:ok, term()} | {:error, term()}
  def wrap_native_write_result({:ok, _} = ok), do: ok

  def wrap_native_write_result({:error, reason}) do
    if ambiguous_write_error?(reason) do
      detail = if is_binary(reason), do: " (#{reason})", else: ""

      {:error, "unknown_delivery_outcome_do_not_retry: " <> @unknown_delivery_message <> detail}
    else
      {:error, reason}
    end
  end

  def post_reply_card(connect, message_id, card, uuid, reply_in_thread?, region) do
    region.api.post(connect, "/im/v1/messages/#{segment(message_id)}/reply", %{
      "msg_type" => "interactive",
      "content" => Jason.encode!(card),
      "reply_in_thread" => reply_in_thread?,
      "uuid" => uuid
    })
  end

  def message_chat_id(connect, message_id, region) do
    with :ok <- ensure_connected(connect),
         {:ok, message} <- raw_message(connect, message_id, region) do
      case str(message["chat_id"]) do
        "" -> {:error, "#{region.product} get-message response did not contain a chat_id"}
        chat_id -> {:ok, chat_id}
      end
    end
  end

  def message_address(connect, message_id, region) do
    with :ok <- ensure_connected(connect),
         {:ok, message} <- raw_message(connect, message_id, region) do
      case str(message["chat_id"]) do
        "" ->
          {:error, "#{region.product} get-message response did not contain a chat_id"}

        chat_id ->
          {:ok,
           %{
             "chat_id" => chat_id,
             "thread_id" => str(message["thread_id"]),
             "root_id" => str(message["root_id"])
           }}
      end
    end
  end

  def update_card(connect, message_id, card, region)
      when is_binary(message_id) and is_map(card) do
    with :ok <- ensure_connected(connect) do
      region.api.patch(connect, "/im/v1/messages/#{segment(message_id)}", %{
        "content" => Jason.encode!(card)
      })
    end
  end

  def delete_card(connect, message_id, region) when is_binary(message_id) do
    with :ok <- ensure_connected(connect),
         do: region.api.delete(connect, "/im/v1/messages/#{segment(message_id)}")
  end

  def raw_message(connect, message_id, region) do
    with {:ok, [message | _carried]} <- raw_message_items(connect, message_id, region),
         do: {:ok, message}
  end

  def raw_message_items(connect, message_id, region) do
    with :ok <- require_value(message_id, "message_id"),
         {:ok, data} <-
           region.api.get(connect, "/im/v1/messages/#{segment(message_id)}", %{
             card_msg_content_type: "raw_card_content",
             with_sender_name: true
           }) do
      case data do
        %{"items" => [message | _] = items} when is_map(message) ->
          {:ok, Enum.filter(items, &is_map/1)}

        %{"message_id" => _} = message ->
          {:ok, [message]}

        _ ->
          {:error, "#{region.product} get-message response did not contain a message"}
      end
    end
  end

  def find_attachment(message, file_key, resource_type, region) do
    Message.attachments(message)
    |> Enum.find(fn attachment ->
      attachment["file_key"] == str(file_key) and
        attachment["resource_type"] == resource_type
    end)
    |> case do
      nil ->
        {:error,
         "#{region.product} message does not contain the requested #{resource_type} resource"}

      attachment ->
        {:ok, attachment}
    end
  end

  def search_user_messages(%{"user_access_token" => token} = connect, params, region)
      when is_binary(token) and token != "" do
    with {:ok, page_token} <- search_page_token(params, region),
         {:ok, body} <- search_user_messages_body(params),
         size = (params["page_size"] || 20) |> int_or(20) |> min(50) |> max(1),
         query =
           %{"user_id_type" => "open_id", "page_size" => Integer.to_string(size)}
           |> maybe_put("page_token", page_token)
           |> URI.encode_query(),
         {:ok, data} <- region.api.post_read(connect, "/search/v2/message?" <> query, body),
         {:ok, pagination} <- search_page_metadata(data, page_token, region) do
      items =
        data["items"]
        |> List.wrap()
        |> Enum.filter(&is_binary/1)

      {:ok, Map.put(pagination, "message_ids", items)}
    end
  end

  def search_user_messages(_connect, _params, region) do
    {:error,
     "#{region.provider}.search_user_messages requires a signed-in #{region.product} user account; it cannot run as the app"}
  end

  @doc """
  Send or reply to a Feishu/Lark text message strictly as the signed-in user.

  Hard gate: requires a non-blank `user_access_token` in `connect` and never
  falls back to an app/tenant access token. Always attaches a deterministic
  `uuid` (<= 50 chars) derived from `idempotency_key` to prevent duplicate
  delivery on retries.
  """
  def send_as_user(%{"user_access_token" => token} = connect, params, region)
      when is_binary(token) and token != "" and is_map(params) do
    with {:ok, text} <- require_send_text(params),
         {final_text, attribution_applied?} <- apply_send_attribution(text, params),
         uuid <- idempotency_uuid(params["idempotency_key"]),
         {:ok, path, body} <- build_send_as_user_request(params, final_text, uuid) do
      # Pass only user_access_token (and optional test/base URL metadata) so
      # the API layer can never fall back to tenant/app credentials.
      user_connect =
        connect
        |> Map.drop(["app_id", "app_secret", "tenant_access_token"])
        |> Map.put("user_access_token", token)
        |> Map.put("member_only", true)

      case region.api.post(user_connect, path, body) do
        {:ok, data} when is_map(data) ->
          {:ok,
           %{
             "message_id" => str(data["message_id"]),
             "chat_id" => str(data["chat_id"]),
             "thread_id" => str(data["thread_id"]),
             "root_id" => str(data["root_id"]),
             "uuid" => uuid,
             "attribution_applied" => attribution_applied?
           }}

        {:error, _reason} = error ->
          map_send_as_user_error(error, region)
      end
    end
  end

  def send_as_user(_connect, _params, region) do
    {:error,
     "#{region.provider} send_as_user requires a signed-in #{region.product} user_access_token; it cannot run as the app"}
  end

  @doc false
  def idempotency_uuid(key) when is_binary(key) and key != "" do
    <<a::32, b::16, c::12, _::4, d::14, _::2, e::48, _rest::binary>> =
      :crypto.hash(:sha256, "comma:personal_im:send_as_user:v1:" <> key)

    versioned_c = Bitwise.bor(0x5000, c)
    variant_d = Bitwise.bor(0x8000, d)

    :io_lib.format("~8.16.0b-~4.16.0b-~4.16.0b-~4.16.0b-~12.16.0b", [
      a,
      b,
      versioned_c,
      variant_d,
      e
    ])
    |> IO.iodata_to_binary()
  end

  def idempotency_uuid(_other), do: SystemsRuntime.Proc.uuid()

  defp require_send_text(params) do
    case params["text"] do
      text when is_binary(text) ->
        if String.trim(text) == "", do: {:error, "text is required"}, else: {:ok, text}

      _ ->
        {:error, "text is required"}
    end
  end

  defp apply_send_attribution(text, params) do
    if params["attribution_applied"] == true do
      suffix = non_blank(params["attribution_text"]) || "经 Comma 发送"
      tail = "\n\n— " <> suffix

      final_text =
        if String.ends_with?(text, tail), do: text, else: text <> tail

      {final_text, true}
    else
      {text, false}
    end
  end

  defp build_send_as_user_request(params, final_text, uuid) do
    content = Jason.encode!(%{"text" => final_text})

    case non_blank(params["reply_to_message_id"]) do
      reply_id when is_binary(reply_id) ->
        body = %{
          "msg_type" => "text",
          "content" => content,
          "reply_in_thread" => params["reply_in_thread"] == true,
          "uuid" => uuid
        }

        {:ok, "/im/v1/messages/#{segment(reply_id)}/reply", body}

      nil ->
        target_type = non_blank(params["target_type"])
        target_id = non_blank(params["target_id"])

        cond do
          target_type not in ["chat_id", "open_id"] ->
            {:error, "target_type must be chat_id or open_id"}

          is_nil(target_id) ->
            {:error, "target_id is required"}

          true ->
            query = URI.encode_query(%{"receive_id_type" => target_type})

            body = %{
              "receive_id" => target_id,
              "msg_type" => "text",
              "content" => content,
              "uuid" => uuid
            }

            {:ok, "/im/v1/messages?" <> query, body}
        end
    end
  end

  defp map_send_as_user_error({:error, reason}, region) when is_binary(reason) do
    cond do
      ambiguous_write_error?(reason) ->
        {:error, :delivery_outcome_unknown}

      String.contains?(reason, "99991679") ->
        {:error,
         "#{region.product} user account lacks message-sending permission (99991679). " <>
           "Request capability `im_speak` (`im:message` and `im:message.send_as_user`) via " <>
           "oauth.request_authorization(provider: #{inspect(region.provider)}, capabilities: [\"im_speak\"]) before retrying. " <>
           "Original error: #{reason}"}

      String.contains?(reason, "99991672") ->
        {:error,
         "#{region.product} app lacks message-sending permission (99991672). " <>
           "A tenant admin must enable `im:message` and `im:message.send_as_user` (`im_speak`) on the " <>
           "#{region.product} app and publish a new version, then re-authorize with capability `im_speak`. " <>
           "Original error: #{reason}"}

      true ->
        {:error, reason}
    end
  end

  defp map_send_as_user_error({:error, reason}, _region) do
    if ambiguous_write_error?(reason) do
      {:error, :delivery_outcome_unknown}
    else
      {:error, reason}
    end
  end

  defp search_user_messages_body(params) when is_map(params) do
    with {:ok, from_ids} <- optional_string_list(params, "from_ids"),
         {:ok, chat_ids} <- optional_string_list(params, "chat_ids"),
         {:ok, at_chatter_ids} <- optional_string_list(params, "at_chatter_ids") do
      body =
        %{}
        |> maybe_put("query", non_blank(params["query"]))
        |> maybe_put("from_ids", from_ids)
        |> maybe_put("chat_ids", chat_ids)
        |> maybe_put("message_type", non_blank(params["message_type"]))
        |> maybe_put("at_chatter_ids", at_chatter_ids)
        |> maybe_put("from_type", non_blank(params["from_type"]))
        |> maybe_put("chat_type", non_blank(params["chat_type"]))
        |> maybe_put("start_time", non_blank_scalar(params["start_time"]))
        |> maybe_put("end_time", non_blank_scalar(params["end_time"]))

      if map_size(body) == 0 do
        {:error,
         "pass query or at least one filter (from_ids, chat_ids, message_type, at_chatter_ids, from_type, chat_type, start_time, end_time)"}
      else
        {:ok, Map.put_new(body, "query", "")}
      end
    end
  end

  defp optional_string_list(params, key) do
    case Map.get(params, key) do
      nil ->
        {:ok, nil}

      list when is_list(list) ->
        cleaned = list |> Enum.map(&str/1) |> Enum.reject(&(&1 == ""))
        if cleaned == [], do: {:ok, nil}, else: {:ok, Enum.uniq(cleaned)}

      _other ->
        {:error, "#{key} must be a list of strings"}
    end
  end

  defp non_blank(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp non_blank(_value), do: nil

  defp non_blank_scalar(value) when is_integer(value), do: Integer.to_string(value)
  defp non_blank_scalar(value), do: non_blank(value)

  defp search_page_token(params, region) do
    case Map.fetch(params, "page_token") do
      :error ->
        {:ok, nil}

      {:ok, nil} ->
        {:ok, nil}

      {:ok, token} when is_binary(token) ->
        case String.trim(token) do
          "" ->
            {:error,
             "#{region.product} pagination invalid_page_token: page_token must be a nonblank string when provided"}

          trimmed ->
            {:ok, trimmed}
        end

      {:ok, _other} ->
        {:error,
         "#{region.product} pagination invalid_page_token: page_token must be a nonblank string when provided"}
    end
  end

  defp search_page_metadata(data, current_page_token, region) do
    case Map.get(data, "has_more", false) do
      true ->
        next = str(data["page_token"])

        cond do
          next == "" ->
            {:error,
             "#{region.product} pagination incomplete: has_more response returned a blank page_token"}

          next == current_page_token ->
            {:error,
             "#{region.product} pagination incomplete: has_more response repeated page_token and did not advance"}

          true ->
            {:ok, %{"has_more" => true, "next_page_token" => next}}
        end

      false ->
        {:ok, %{"has_more" => false, "next_page_token" => ""}}

      _other ->
        {:error, "#{region.product} pagination incomplete: response has_more must be a boolean"}
    end
  end

  defp require_value(value, key) do
    if str(value) == "", do: {:error, "#{key} is required"}, else: :ok
  end

  defp segment(value), do: value |> str() |> URI.encode_www_form()
end
