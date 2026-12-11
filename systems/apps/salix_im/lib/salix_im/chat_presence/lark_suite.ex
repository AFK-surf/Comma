defmodule SalixIM.ChatPresence.LarkSuite do
  @moduledoc """
  Bot membership enumeration and verified membership events for Feishu and Lark.
  """

  @behaviour SalixIM.ChatPresence.Adapter

  alias SalixIM.ChatPresence
  alias SalixIM.Provider.{Feishu, Lark}
  alias SalixIM.ProviderConnects
  alias SalixIM.ProviderConnects.Members

  require Logger

  @leave_events ~w(im.chat.member.bot.deleted_v1 im.chat.disbanded_v1)
  @page_size 100

  @impl true
  def fetch_page(%{"provider" => provider} = connect, cursor) do
    api = if provider == "feishu", do: Feishu.API, else: Lark.API

    case api.get(connect, "/im/v1/chats", %{page_size: @page_size, page_token: cursor}) do
      {:ok, data} -> normalize_page(connect, data)
      {:error, reason} -> {:error, provider_error(reason)}
    end
  end

  def leave_events, do: @leave_events

  @doc "Applies a membership event after ingress authenticates its envelope."
  def observe_event(connect, %{"header" => header, "event" => event})
      when is_map(header) and is_map(event) do
    with {:ok, scope} <- ChatPresence.cft_scope(connect),
         {:ok, current} <-
           ProviderConnects.fetch_im_connect(scope["group_id"], scope["connect_id"]),
         {:ok, ^scope} <- ChatPresence.cft_scope(current),
         chat_id when is_binary(chat_id) and chat_id != "" <- event["chat_id"],
         event_ts when is_integer(event_ts) <- milliseconds(header["create_time"]) do
      result =
        case header["event_type"] do
          "im.chat.member.bot.added_v1" ->
            chat = Map.put_new(event, "tenant_key", header["tenant_key"])

            with {:ok, presence} <- chat_presence(current, chat) do
              ChatPresence.observe(scope, presence, event_ts)
            end

          type when type in @leave_events ->
            ChatPresence.mark_left(scope, chat_id, event_ts)
        end

      if match?({:error, _}, result), do: Logger.warning("IM chat presence event write failed")
    end

    :ok
  rescue
    _ -> projection_failed()
  catch
    _, _ -> projection_failed()
  end

  def observe_event(_connect, _event), do: :ok

  defp projection_failed do
    Logger.warning("IM chat presence projection write failed")
    :ok
  end

  defp normalize_page(connect, %{"has_more" => has_more} = data) when is_boolean(has_more) do
    items = data["items"]

    with true <- is_nil(items) or is_list(items),
         {:ok, next} <- next_cursor(has_more, data["page_token"]),
         {:ok, chats} <- normalize_rows(connect, List.wrap(items)) do
      {:ok, chats, next}
    else
      false -> {:error, :invalid_page}
      {:error, _} = error -> error
    end
  end

  defp normalize_page(_connect, _data), do: {:error, :invalid_page}

  defp next_cursor(false, _token), do: {:ok, nil}
  defp next_cursor(true, token) when is_binary(token) and token != "", do: {:ok, token}
  defp next_cursor(true, _token), do: {:error, :invalid_pagination}

  defp normalize_rows(connect, chats) do
    chats
    |> Enum.reduce_while({:ok, []}, fn
      %{"chat_mode" => "p2p"}, result ->
        {:cont, result}

      %{"chat_status" => status}, result when status not in [nil, "normal"] ->
        {:cont, result}

      chat, {:ok, rows} ->
        case chat_presence(connect, chat) do
          {:ok, row} -> {:cont, {:ok, [row | rows]}}
          {:error, _} = error -> {:halt, error}
        end
    end)
  end

  defp chat_presence(connect, %{"chat_id" => id} = chat) when is_binary(id) and id != "" do
    tenant_key = chat["tenant_key"] || connect["tenant_key"]

    if is_binary(tenant_key) and tenant_key != "" do
      {boundary, basis} = boundary(chat["external"], Members.member_scope(connect))

      {:ok,
       %{
         "chat_id" => id,
         "dedupe_key" => Enum.join([connect["provider"], tenant_key, id], ":"),
         "dedupe_scope" => "provider_tenant",
         "name" => present_name(chat["name"]),
         "observed_boundary" => boundary,
         "boundary_basis" => basis
       }}
    else
      {:error, :tenant_key_missing}
    end
  end

  defp chat_presence(_connect, _chat), do: {:error, :invalid_chat}

  defp present_name(name) when is_binary(name) do
    case String.trim(name) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp present_name(_name), do: nil

  defp boundary(true, _scope), do: {"external", "platform_flag_external"}
  defp boundary(false, "organization"), do: {"internal", "platform_flag_org_connect"}
  defp boundary(false, "external"), do: {"unknown", "connect_policy_unverified"}
  defp boundary(_, _scope), do: {"unknown", "platform_flag_missing"}

  defp milliseconds(value) when is_integer(value) and value > 0, do: value * 1_000

  defp milliseconds(value) when is_binary(value) do
    case Integer.parse(value) do
      {int, ""} -> milliseconds(int)
      _ -> nil
    end
  end

  defp milliseconds(_value), do: nil

  defp provider_error(reason) when is_binary(reason) do
    cond do
      String.contains?(reason, ["HTTP 429", "API error 99991400"]) -> :rate_limited
      String.contains?(reason, "HTTP 403") -> :forbidden
      true -> :read_failed
    end
  end

  defp provider_error(_reason), do: :read_failed
end
