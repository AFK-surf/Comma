defmodule SalixIM.Provider.LarkSuite.Messages do
  @moduledoc false

  import SalixIM.Provider.Util, only: [ensure_connected: 1, str: 1]

  alias SalixIM.Provider.LarkSuite.Message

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

  defp require_value(value, key) do
    if str(value) == "", do: {:error, "#{key} is required"}, else: :ok
  end

  defp segment(value), do: value |> str() |> URI.encode_www_form()
end
