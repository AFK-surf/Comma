defmodule SalixIM.Provider.Slack.PersonalMessages do
  @moduledoc """
  Slack Web API helpers for `personal_im.send_message` acting as the sole
  Workspace owner's signed-in personal `xoxp-` user token, plus shared Level 2
  pre-send target verification and post-dispatch read-only reconciliation.
  """

  alias SalixIM.Provider.Slack.API

  @max_label_chars 200
  @delivery_event_type "comma_delivery"
  @reconcile_limit 20
  @max_reconcile_pages 3
  @reconcile_oldest_skew_seconds 30
  @email_regex ~r/^[^@\s]+@[^@\s]+\.[^@\s]+$/
  @ambiguous_slack_app_errors ~w(
    internal_error
    fatal_error
    timeout
    request_timeout
    service_unavailable
    temporarily_unavailable
  )

  @doc "Integer-second oldest timestamp string for Slack history reconciliation (30s skew margin)."
  @spec reconcile_oldest_ts() :: String.t()
  def reconcile_oldest_ts do
    Integer.to_string(
      max(0, div(SystemsClock.system_time(:millisecond), 1_000) - @reconcile_oldest_skew_seconds)
    )
  end

  @doc """
  Derives a deterministic `operation_ref` from `idempotency_key` (or generates
  a unique one when absent) for Slack message metadata idempotency.
  """
  @spec operation_ref(String.t() | nil) :: String.t()
  def operation_ref(key) when is_binary(key) and key != "" do
    hash = :crypto.hash(:sha256, key) |> Base.encode16(case: :lower)
    "pims_" <> binary_part(hash, 0, 32)
  end

  def operation_ref(_key) do
    hash = :crypto.hash(:sha256, SystemsRuntime.Proc.uuid()) |> Base.encode16(case: :lower)
    "pims_" <> binary_part(hash, 0, 32)
  end

  @doc "Builds the Slack `metadata` payload tagging a Comma delivery."
  @spec delivery_metadata(String.t()) :: map()
  def delivery_metadata(op_ref) when is_binary(op_ref) and op_ref != "" do
    %{
      "event_type" => @delivery_event_type,
      "event_payload" => %{"operation_ref" => op_ref}
    }
  end

  @doc """
  Sends a Slack text message as the authorizing user (`xoxp-` token).

  Attaches `metadata: %{"event_type" => "comma_delivery", "event_payload" => %{"operation_ref" => ...}}`
  (requires only existing `chat:write` scope). On ambiguous post-dispatch
  transport/timeout/502-504 errors, performs read-only reconciliation via
  `conversations.replies` / `conversations.history` (`include_all_metadata: true`);
  returns `{:error, :delivery_outcome_unknown}` if not found.
  """
  @spec send_as_user(String.t(), map()) ::
          {:ok, map()} | {:error, :delivery_outcome_unknown | String.t()}
  def send_as_user(token, spec) when is_binary(token) and token != "" and is_map(spec) do
    target_type = spec["target_type"]
    target_id = String.trim(to_string(spec["target_id"] || ""))
    reply_to = blank_to_nil(spec["reply_to_message_id"])
    op_ref = operation_ref(blank_to_nil(spec["idempotency_key"]))
    attribution_applied? = spec["attribution_applied"] == true

    final_text =
      apply_attribution(spec["text"] || "", attribution_applied?, spec["attribution_text"])

    with {:ok, channel_id} <- resolve_channel_id(token, target_type, target_id) do
      before_oldest = reconcile_oldest_ts()

      try do
        opts =
          [metadata: delivery_metadata(op_ref)]
          |> then(fn o ->
            if is_binary(reply_to), do: Keyword.put(o, :thread_ts, reply_to), else: o
          end)

        resp = API.post_message(token, channel_id, final_text, opts)

        {:ok,
         %{
           "message_id" => resp["ts"],
           "provider_message_id" => resp["ts"],
           "channel_id" => resp["channel"] || channel_id,
           "chat_id" => resp["channel"] || channel_id,
           "attribution_applied" => attribution_applied?
         }}
      rescue
        e in API.Error ->
          if ambiguous_post_dispatch_error?(e) do
            reconcile_delivery(
              token,
              channel_id,
              reply_to,
              op_ref,
              before_oldest,
              attribution_applied?
            )
          else
            {:error, e.message}
          end
      end
    end
  end

  def send_as_user(_token, _spec), do: {:error, "missing Slack user token or send spec"}

  @doc """
  Returns `true` if a `Slack.API.Error` represents an ambiguous post-dispatch
  transport/timeout/HTTP 408/HTTP 500..599 or ambiguous Slack server error
  (`internal_error`, `fatal_error`, `timeout`, `request_timeout`,
  `service_unavailable`, `temporarily_unavailable`), never deterministic 4xx or
  normal Slack `ok: false` rejections.
  """
  @spec ambiguous_post_dispatch_error?(%API.Error{} | term()) :: boolean()
  def ambiguous_post_dispatch_error?(%API.Error{status: status})
      when status == 408 or status in 500..599,
      do: true

  def ambiguous_post_dispatch_error?(%API.Error{status: nil, message: msg})
      when msg in @ambiguous_slack_app_errors,
      do: true

  def ambiguous_post_dispatch_error?(%API.Error{status: nil, message: msg}) when is_binary(msg) do
    down = String.downcase(msg)

    String.starts_with?(down, "slack api request failed:") or
      String.contains?(down, ":timeout") or
      String.contains?(down, "timeout") or
      String.contains?(down, ":closed") or
      String.contains?(down, "econnreset")
  end

  def ambiguous_post_dispatch_error?(_other), do: false

  @doc """
  Searches recent messages in `channel_id` (or thread `thread_ts`) with
  `include_all_metadata: true` for a message tagged with `operation_ref`.
  """
  @spec find_delivery_message(String.t(), String.t(), String.t() | nil, String.t(), keyword()) ::
          {:ok, map()} | :not_found | {:error, term()}
  def find_delivery_message(token, channel_id, thread_ts, op_ref, opts \\ [])
      when is_binary(token) and token != "" and is_binary(channel_id) and channel_id != "" and
             is_binary(op_ref) and op_ref != "" do
    base_opts =
      [
        include_all_metadata: true,
        limit: Keyword.get(opts, :limit, @reconcile_limit),
        oldest: Keyword.get(opts, :oldest)
      ]
      |> Enum.reject(fn {_k, v} -> is_nil(v) end)

    find_delivery_message_pages(
      token,
      channel_id,
      thread_ts,
      op_ref,
      base_opts,
      nil,
      @max_reconcile_pages
    )
  rescue
    e in API.Error -> {:error, e.message}
    e -> {:error, Exception.message(e)}
  end

  defp find_delivery_message_pages(_token, _channel_id, _thread_ts, _op_ref, _opts, _cursor, 0),
    do: :not_found

  defp find_delivery_message_pages(
         token,
         channel_id,
         thread_ts,
         op_ref,
         base_opts,
         cursor,
         pages_left
       ) do
    query_opts =
      if is_binary(cursor) and cursor != "",
        do: Keyword.put(base_opts, :cursor, cursor),
        else: base_opts

    {messages, next_cursor} =
      if is_binary(thread_ts) and thread_ts != "" do
        API.conversation_replies(token, channel_id, thread_ts, query_opts)
      else
        API.conversation_history(token, channel_id, query_opts)
      end

    case Enum.find(List.wrap(messages), &matching_delivery_message?(&1, op_ref)) do
      %{} = msg ->
        {:ok, msg}

      nil ->
        next = blank_to_nil(next_cursor)

        if is_binary(next) and next != cursor do
          find_delivery_message_pages(
            token,
            channel_id,
            thread_ts,
            op_ref,
            base_opts,
            next,
            pages_left - 1
          )
        else
          :not_found
        end
    end
  end

  @doc """
  Verifies that a Slack target (`"open_id"` user ID or `"chat_id"` channel/DM
  ID) exists, is active/unarchived, and matches optional `recipient`.

  Returns `{:ok, %{label: label | nil, verified: boolean()}}` or:
    * `{:error, :target_not_found}`
    * `{:error, :target_inactive}`
    * `{:error, {:target_recipient_mismatch, details}}`
    * `{:error, :target_verification_unavailable}`
  """
  @spec verify_target(String.t(), String.t(), String.t(), String.t() | nil) ::
          {:ok, map()} | {:error, term()}
  def verify_target(token, target_type, target_id, recipient \\ nil)

  def verify_target(token, "open_id", target_id, recipient)
      when is_binary(token) and token != "" and is_binary(target_id) and target_id != "" do
    recipient = blank_to_nil(recipient)
    user = API.user_info(token, target_id)
    verify_slack_user(user, recipient)
  rescue
    e in API.Error ->
      classify_slack_verification_error(e, recipient)

    _ ->
      {:error, :target_verification_unavailable}
  end

  def verify_target(token, "chat_id", target_id, recipient)
      when is_binary(token) and token != "" and is_binary(target_id) and target_id != "" do
    recipient = blank_to_nil(recipient)
    channel = API.conversation_info(token, target_id)

    cond do
      not is_map(channel) or map_size(channel) == 0 ->
        {:error, :target_verification_unavailable}

      channel["is_archived"] == true ->
        {:error, :target_inactive}

      channel["is_im"] == true and present?(channel["user"]) ->
        verify_target(token, "open_id", channel["user"], recipient)

      not valid_slack_channel_record?(channel) ->
        {:error, :target_verification_unavailable}

      is_binary(recipient) and not channel_matches_recipient?(channel, target_id, recipient) ->
        {:error,
         {:target_recipient_mismatch, channel_mismatch_details(channel, target_id, recipient)}}

      true ->
        label =
          if present?(channel["name"]),
            do: "#" <> String.trim(channel["name"]),
            else: nil

        {:ok,
         %{
           label: if(is_binary(label), do: String.slice(label, 0, @max_label_chars), else: nil),
           verified: is_binary(label)
         }}
    end
  rescue
    e in API.Error ->
      classify_slack_verification_error(e, recipient)

    _ ->
      {:error, :target_verification_unavailable}
  end

  def verify_target(_token, _target_type, _target_id, recipient) do
    if present?(recipient),
      do: {:error, :target_verification_unavailable},
      else: {:ok, %{label: nil, verified: false}}
  end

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
  def resolve_target_label(token, target_type, target_id) do
    case verify_target(token, target_type, target_id, nil) do
      {:ok, %{label: label, verified: verified}} -> {label, verified}
      _ -> {nil, false}
    end
  end

  defp reconcile_delivery(
         token,
         channel_id,
         reply_to,
         op_ref,
         before_oldest,
         attribution_applied?
       ) do
    case find_delivery_message(token, channel_id, reply_to, op_ref, oldest: before_oldest) do
      {:ok, msg} ->
        {:ok,
         %{
           "message_id" => msg["ts"],
           "provider_message_id" => msg["ts"],
           "channel_id" => channel_id,
           "chat_id" => channel_id,
           "reconciled" => true,
           "attribution_applied" => attribution_applied?
         }}

      _not_found_or_error ->
        {:error, :delivery_outcome_unknown}
    end
  end

  defp matching_delivery_message?(%{"metadata" => %{} = meta}, op_ref) do
    meta["event_type"] == @delivery_event_type and
      get_in(meta, ["event_payload", "operation_ref"]) == op_ref
  end

  defp matching_delivery_message?(_msg, _op_ref), do: false

  defp verify_slack_user(user, recipient) when is_map(user) do
    cond do
      map_size(user) == 0 ->
        {:error, :target_verification_unavailable}

      user["deleted"] == true ->
        {:error, :target_inactive}

      not valid_slack_user_record?(user) ->
        {:error, :target_verification_unavailable}

      is_binary(recipient) and not user_matches_recipient?(user, recipient) ->
        {:error, {:target_recipient_mismatch, user_mismatch_details(user, recipient)}}

      true ->
        profile = user["profile"] || %{}

        name =
          first_present([
            profile["real_name"],
            user["real_name"],
            profile["display_name"],
            user["name"]
          ])

        {:ok,
         %{
           label: if(is_binary(name), do: String.slice(name, 0, @max_label_chars), else: nil),
           verified: is_binary(name)
         }}
    end
  end

  defp verify_slack_user(_other, _recipient) do
    {:error, :target_verification_unavailable}
  end

  defp user_matches_recipient?(user, recipient) do
    profile = user["profile"] || %{}
    normalized = recipient |> String.trim() |> String.downcase()

    if Regex.match?(@email_regex, normalized) do
      case blank_to_nil(profile["email"]) do
        email when is_binary(email) -> String.downcase(email) == normalized
        _ -> false
      end
    else
      stripped = String.trim_leading(normalized, "@")

      [
        user["id"],
        user["name"],
        user["real_name"],
        profile["real_name"],
        profile["display_name"],
        profile["email"]
      ]
      |> Enum.map(&blank_to_nil/1)
      |> Enum.reject(&is_nil/1)
      |> Enum.map(&String.downcase/1)
      |> Enum.any?(&(&1 == stripped or &1 == normalized))
    end
  end

  defp channel_matches_recipient?(channel, target_id, recipient) do
    normalized = recipient |> String.trim() |> String.downcase()
    stripped = String.trim_leading(normalized, "#")
    name = blank_to_nil(channel["name"])
    name_norm = blank_to_nil(channel["name_normalized"])

    candidates =
      [
        channel["id"],
        target_id,
        name,
        name_norm,
        if(is_binary(name), do: "#" <> name),
        if(is_binary(name_norm), do: "#" <> name_norm)
      ]
      |> Enum.reject(&is_nil/1)
      |> Enum.map(&String.downcase/1)

    normalized in candidates or stripped in candidates
  end

  defp user_mismatch_details(user, recipient) do
    profile = user["profile"] || %{}

    actual =
      [
        profile["real_name"],
        user["real_name"],
        profile["display_name"],
        user["name"],
        profile["email"]
      ]
      |> Enum.map(&blank_to_nil/1)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()
      |> Enum.join(", ")

    %{expected: recipient, actual: if(actual == "", do: "unknown", else: actual)}
  end

  defp channel_mismatch_details(channel, target_id, recipient) do
    actual = first_present([channel["name"], channel["id"], target_id]) || "unknown"
    %{expected: recipient, actual: actual}
  end

  defp valid_slack_user_record?(user) do
    profile = if is_map(user["profile"]), do: user["profile"], else: %{}

    Enum.any?(
      [
        user["id"],
        user["name"],
        user["real_name"],
        profile["real_name"],
        profile["display_name"],
        profile["email"]
      ],
      &present?/1
    )
  end

  defp valid_slack_channel_record?(channel) do
    Enum.any?([channel["id"], channel["name"], channel["name_normalized"]], &present?/1)
  end

  defp classify_slack_verification_error(%API.Error{status: status}, _recipient)
       when is_integer(status) and status >= 500,
       do: {:error, :target_verification_unavailable}

  defp classify_slack_verification_error(%API.Error{status: nil, message: msg}, recipient) do
    cond do
      msg in ["user_not_found", "account_inactive", "channel_not_found"] ->
        {:error, :target_not_found}

      msg == "missing_scope" and is_nil(recipient) ->
        {:ok, %{label: nil, verified: false}}

      true ->
        {:error, :target_verification_unavailable}
    end
  end

  defp classify_slack_verification_error(_error, _recipient),
    do: {:error, :target_verification_unavailable}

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
