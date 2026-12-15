defmodule SalixIM.Provider.Slack.PersonalMessages do
  @moduledoc """
  Slack Web API helpers for `personal_im.send_message` acting as the sole
  Workspace owner's signed-in personal `xoxp-` user token.
  """

  alias SalixIM.Provider.Slack.API

  @max_label_chars 200

  @doc """
  Sends a Slack text message as the authorizing user (`xoxp-` token).

  `spec` keys:
    * `"target_type"` — `"chat_id"` (channel/DM id `C...`/`G...`/`D...`) or
      `"open_id"` (Slack user id `U...`/`W...`, opened via `conversations.open`)
    * `"target_id"` — target channel or user id
    * `"reply_to_message_id"` — optional Slack `thread_ts`
    * `"text"` — message text
    * `"attribution_applied"` — boolean
    * `"attribution_text"` — optional suffix appended as `\"\\n\\n\" <> suffix`
  """
  @spec send_as_user(String.t(), map()) :: {:ok, map()} | {:error, String.t()}
  def send_as_user(token, spec) when is_binary(token) and token != "" and is_map(spec) do
    target_type = spec["target_type"]
    target_id = String.trim(to_string(spec["target_id"] || ""))
    reply_to = blank_to_nil(spec["reply_to_message_id"])

    final_text =
      apply_attribution(spec["text"] || "", spec["attribution_applied"], spec["attribution_text"])

    with {:ok, channel_id} <- resolve_channel_id(token, target_type, target_id) do
      try do
        opts = if is_binary(reply_to), do: [thread_ts: reply_to], else: []
        resp = API.post_message(token, channel_id, final_text, opts)

        {:ok,
         %{
           "message_id" => resp["ts"],
           "channel_id" => resp["channel"] || channel_id
         }}
      rescue
        e in API.Error ->
          {:error, e.message}
      end
    end
  end

  def send_as_user(_token, _spec), do: {:error, "missing Slack user token or send spec"}

  @doc """
  Verifies that `reply_ts` (either a thread root `ts` or a reply `ts` inside a
  thread) exists inside `channel_id` and returns `{:ok, canonical_thread_ts}`
  where `canonical_thread_ts` is `msg["thread_ts"] || msg["ts"]`. Fails closed
  with `{:error, :reply_message_not_found}` if not found or on any Slack API
  error so a caller cannot spoof a cross-channel reply target.
  """
  @spec verify_reply_message(String.t(), String.t(), String.t()) ::
          {:ok, String.t()} | {:error, :reply_message_not_found}
  def verify_reply_message(token, channel_id, reply_ts)
      when is_binary(token) and token != "" and is_binary(channel_id) and channel_id != "" and
             is_binary(reply_ts) and reply_ts != "" do
    case API.conversation_replies(token, channel_id, reply_ts,
           oldest: reply_ts,
           latest: reply_ts,
           inclusive: true,
           limit: 2
         ) do
      {messages, _next_cursor} when is_list(messages) and messages != [] ->
        case Enum.find(messages, fn msg ->
               is_map(msg) and (msg["ts"] == reply_ts or msg["thread_ts"] == reply_ts)
             end) do
          %{} = matched ->
            canonical = blank_to_nil(matched["thread_ts"]) || blank_to_nil(matched["ts"])

            if is_binary(canonical),
              do: {:ok, canonical},
              else: {:error, :reply_message_not_found}

          nil ->
            {:error, :reply_message_not_found}
        end

      _ ->
        {:error, :reply_message_not_found}
    end
  rescue
    API.Error -> {:error, :reply_message_not_found}
    _ -> {:error, :reply_message_not_found}
  end

  def verify_reply_message(_token, _channel_id, _reply_ts),
    do: {:error, :reply_message_not_found}

  @doc """
  Resolves a server-verified display label for a Slack channel/DM (`"chat_id"`)
  or Slack user (`"open_id"`). Degrades safely to `{nil, false}` on any API
  error or missing metadata.
  """
  @spec resolve_target_label(String.t(), String.t(), String.t()) :: {String.t() | nil, boolean()}
  def resolve_target_label(token, "chat_id", target_id)
      when is_binary(token) and token != "" and is_binary(target_id) and target_id != "" do
    channel = API.conversation_info(token, target_id)

    cond do
      is_map(channel) and channel["is_im"] == true and present?(channel["user"]) ->
        resolve_user_label(token, channel["user"])

      is_map(channel) and present?(channel["name"]) ->
        label = "#" <> String.trim(channel["name"])
        {String.slice(label, 0, @max_label_chars), true}

      true ->
        {nil, false}
    end
  rescue
    _ -> {nil, false}
  end

  def resolve_target_label(token, "open_id", target_id)
      when is_binary(token) and token != "" and is_binary(target_id) and target_id != "" do
    resolve_user_label(token, target_id)
  rescue
    _ -> {nil, false}
  end

  def resolve_target_label(_token, _target_type, _target_id), do: {nil, false}

  defp resolve_channel_id(_token, "chat_id", target_id) when target_id != "",
    do: {:ok, target_id}

  defp resolve_channel_id(token, "open_id", target_id) when target_id != "" do
    resp = API.request_form(token, "conversations.open", users: target_id)

    case get_in(resp, ["channel", "id"]) do
      id when is_binary(id) and id != "" -> {:ok, id}
      _ -> {:error, "slack conversations.open returned no channel id"}
    end
  rescue
    e in API.Error ->
      {:error, e.message}
  end

  defp resolve_channel_id(_token, _target_type, _target_id),
    do: {:error, "invalid Slack target"}

  defp resolve_user_label(token, user_id) do
    user = API.user_info(token, user_id)
    profile = if is_map(user), do: user["profile"] || %{}, else: %{}

    name =
      first_present([
        profile["display_name"],
        profile["real_name"],
        is_map(user) && user["real_name"],
        is_map(user) && user["name"]
      ])

    if is_binary(name) do
      {String.slice(name, 0, @max_label_chars), true}
    else
      {nil, false}
    end
  end

  defp apply_attribution(text, true, attribution_text) when is_binary(attribution_text) do
    case String.trim(attribution_text) do
      "" -> text
      suffix -> text <> "\n\n" <> suffix
    end
  end

  defp apply_attribution(text, _applied, _attribution_text), do: text

  defp first_present(candidates) do
    Enum.find_value(candidates, fn
      val when is_binary(val) ->
        case String.trim(val) do
          "" -> nil
          trimmed -> trimmed
        end

      _ ->
        nil
    end)
  end

  defp present?(val) when is_binary(val), do: String.trim(val) != ""
  defp present?(_), do: false

  defp blank_to_nil(val) when is_binary(val) do
    case String.trim(val) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp blank_to_nil(_), do: nil
end
