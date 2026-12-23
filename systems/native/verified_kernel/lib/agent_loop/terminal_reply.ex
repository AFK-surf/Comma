defmodule SalixVerifiedKernel.AgentLoop.TerminalReply do
  @moduledoc """
  Admission of one tool call against the current terminal-reply scope.

  Destination authorization and disclosure checks run elsewhere. This gate
  owns the channel welcome, Telegram interactive cards, and replies carried by
  runtime completion decisions. Only those three attach a terminal binding; an
  ordinary send passes unchanged. The host supplies the call's name, arguments,
  id and reply intent, and the scope from `terminal_reply_context`.
  """

  @onboarding_tools [
    "im_api.slack.post_message",
    "im_api.slack.post_channel_message",
    "im_api.feishu.send_message",
    "im_api.lark.send_message"
  ]
  @chat_send_tools ["im_api.feishu.send_message", "im_api.lark.send_message"]
  @interactive_tools [
    "question.request",
    "permission.request",
    "location.request",
    "oauth.request_authorization"
  ]

  @optional_params_by_tool %{
    "im_api.signal.send_message" => ["chat_id"],
    "im_api.qq.send_message" => ["chat_id"],
    "im_api.line.send_message" => ["chat_id"],
    "im_api.wecom.send_message" => ["chat_id"]
  }

  @doc false
  def optional_params_for_tool(tool) when is_binary(tool),
    do: Map.get(@optional_params_by_tool, tool, [])

  def optional_params_for_tool(_tool), do: []

  @doc """
  Returns `{:ok, args, binding | nil}` or `{:error, reason}`. Throws
  `:schema_error` when a field has no schema-defined string conversion.
  """
  def admit(call, scope, flags) do
    name = key(call, "name")
    args = default(key(call, "args"), %{})
    id = key(call, "id")
    intent = default(key(call, "reply_intent"), %{})
    envelope? = key(flags, "llm_tool_envelope") === true
    eligible? = key(scope, "eligible") === true
    failure? = key(flags, "runtime_failure_delivery") === true
    decision_outcome = key(flags, "terminal_decision_outcome")
    decision? = decision_outcome != nil

    cond do
      is_map(scope) and key(scope, "kind") == "channel_onboarding" and name in @onboarding_tools ->
        if source_send?(name, args, scope) and eligible? and envelope? do
          {:ok, args, binding(scope, "done", id)}
        else
          {:error,
           "A channel welcome must be one standalone send to the joined channel, with no running work."}
        end

      name in @interactive_tools and is_map(scope) and key(scope, "kind") == "ledger" and
          key(scope, "telegram") != [] ->
        case prompt_entry(args, scope) do
          entry when is_map(entry) ->
            if envelope? do
              {:ok, args,
               %{
                 "kind" => "telegram",
                 "obligation_key" => key(entry, "obligation_key"),
                 "telegram" => entry,
                 "outcome" => "blocked",
                 "tool_call_id" => id,
                 "assistant_id" => key(scope, "assistant_id"),
                 "last_ack_message_id" => key(scope, "last_ack_message_id"),
                 "agent_id" => key(scope, "agent_id"),
                 "session_id" => key(scope, "session_id")
               }}
            else
              {:error, "Telegram questions must be calls of this activation's person."}
            end

          _ ->
            {:error,
             "Name the person's source_message_id: several Telegram people wait in this activation."}
        end

      true ->
        args = default_optional_params(name, args, scope)

        admit_regular(
          name,
          args,
          scope,
          intent,
          id,
          eligible?,
          envelope?,
          failure?,
          decision?,
          decision_outcome
        )
    end
  end

  defp admit_regular(
         name,
         args,
         scope,
         intent,
         id,
         eligible?,
         envelope?,
         failure?,
         decision?,
         decision_outcome
       ) do
    if source_send?(name, args, scope) do
      args = default_reply_target(name, args, scope)
      outcome = final_outcome(intent)

      cond do
        failure? ->
          cond do
            key(intent, "reply_mode") == "progress" ->
              {:ok, args, nil}

            outcome == nil ->
              {:error,
               "A runtime failure reply requires reply_mode=progress or final with final_outcome."}

            true ->
              {:ok, args, nil}
          end

        decision? ->
          cond do
            decision_outcome not in ["done", "blocked"] ->
              {:error, "A terminal decision reply requires a final outcome."}

            eligible? and envelope? ->
              {:ok, args, reply_binding(name, args, scope, decision_outcome, id)}

            true ->
              {:ok, args, nil}
          end

        true ->
          {:ok, args, nil}
      end
    else
      cond do
        decision? ->
          {:error, terminal_decision_refusal(scope)}

        failure? and key(intent, "reply_mode") == "final" ->
          {:error, "A runtime failure reply must target the current accepted source destination."}

        true ->
          {:ok, args, nil}
      end
    end
  end

  @doc false
  def text(nil), do: ""
  def text(value), do: string_chars(value)

  @doc false
  def string_chars(value) when is_binary(value), do: value
  def string_chars(nil), do: ""
  def string_chars(value) when is_atom(value), do: Atom.to_string(value)
  def string_chars(value) when is_integer(value), do: Integer.to_string(value)
  def string_chars(value) when is_float(value), do: Float.to_string(value)

  def string_chars(value) when is_list(value) do
    case char_data(value) do
      {:ok, binary} -> binary
      :error -> throw(:schema_error)
    end
  end

  def string_chars(_value), do: throw(:schema_error)

  defp char_data(raw) when is_binary(raw) do
    if String.valid?(raw), do: {:ok, raw}, else: :error
  end

  defp char_data(n) when is_integer(n) do
    if n >= 0 and n <= 0x10FFFF and not (n >= 0xD800 and n <= 0xDFFF) do
      {:ok, <<n::utf8>>}
    else
      :error
    end
  end

  defp char_data(list) when is_list(list) do
    Enum.reduce_while(list, {:ok, []}, fn item, {:ok, acc} ->
      case char_data(item) do
        {:ok, part} -> {:cont, {:ok, [part | acc]}}
        :error -> {:halt, :error}
      end
    end)
    |> case do
      {:ok, parts} -> {:ok, parts |> Enum.reverse() |> IO.iodata_to_binary()}
      :error -> :error
    end
  end

  defp char_data(_value), do: :error

  @doc false
  def trim(raw) when is_binary(raw) do
    size = byte_size(raw)
    start_pos = trim_front(raw, 0, size)
    stop_pos = trim_back(raw, start_pos, size)

    cond do
      start_pos == 0 and stop_pos == size -> raw
      String.valid?(raw) -> binary_part(raw, start_pos, stop_pos - start_pos)
      true -> raw
    end
  end

  defp trim_front(_raw, pos, size) when pos >= size, do: pos

  defp trim_front(raw, pos, size) do
    {code, len} = utf8_char_at(raw, pos, size)

    if whitespace?(code) do
      trim_front(raw, pos + len, size)
    else
      pos
    end
  end

  defp trim_back(_raw, start_pos, stop_pos) when stop_pos <= start_pos, do: stop_pos

  defp trim_back(raw, start_pos, stop_pos) do
    lead = lead_index(raw, stop_pos - 1, 3)
    {code, _len} = utf8_char_at(raw, lead, byte_size(raw))

    if whitespace?(code) do
      trim_back(raw, start_pos, lead)
    else
      stop_pos
    end
  end

  defp lead_index(_raw, k, 0), do: k

  defp lead_index(raw, k, fuel) do
    byte = :binary.at(raw, k)

    if k > 0 and byte >= 0x80 and byte < 0xC0 do
      lead_index(raw, k - 1, fuel - 1)
    else
      k
    end
  end

  defp utf8_char_at(raw, pos, size) do
    b0 = :binary.at(raw, pos)

    len =
      cond do
        b0 < 0x80 -> 1
        b0 < 0xE0 -> 2
        b0 < 0xF0 -> 3
        true -> 4
      end

    if pos + len > size do
      {0xFFFD, 1}
    else
      case len do
        1 ->
          {b0, 1}

        2 ->
          b1 = :binary.at(raw, pos + 1)
          {Bitwise.bor(Bitwise.bsl(rem(b0, 0x20), 6), rem(b1, 0x40)), 2}

        3 ->
          b1 = :binary.at(raw, pos + 1)
          b2 = :binary.at(raw, pos + 2)

          {Bitwise.bor(
             Bitwise.bsl(rem(b0, 0x10), 12),
             Bitwise.bor(Bitwise.bsl(rem(b1, 0x40), 6), rem(b2, 0x40))
           ), 3}

        4 ->
          b1 = :binary.at(raw, pos + 1)
          b2 = :binary.at(raw, pos + 2)
          b3 = :binary.at(raw, pos + 3)

          {Bitwise.bor(
             Bitwise.bsl(rem(b0, 0x08), 18),
             Bitwise.bor(
               Bitwise.bsl(rem(b1, 0x40), 12),
               Bitwise.bor(Bitwise.bsl(rem(b2, 0x40), 6), rem(b3, 0x40))
             )
           ), 4}
      end
    end
  end

  defp whitespace?(n) do
    (n >= 9 and n <= 13) or n == 32 or n == 133 or n == 160 or n == 5760 or
      (n >= 8192 and n <= 8202) or n == 8232 or n == 8233 or n == 8239 or n == 8287 or n == 12288
  end

  defp trimmed(value) do
    case text(value) do
      raw when is_binary(raw) -> trim(raw)
      other -> other
    end
  end

  defp default_optional_params(name, args, scope) do
    optional = optional_params_for_tool(name)

    if not is_map(scope) or not is_map(args) or optional == [] do
      args
    else
      connect = text(key(args, "connect_id"))
      targets = if is_list(key(scope, "targets")), do: key(scope, "targets"), else: []

      Enum.reduce(optional, args, fn param_name, acc ->
        current = trimmed(key(acc, param_name))

        if current != "" do
          acc
        else
          values =
            targets
            |> Enum.filter(fn target ->
              key(target, "tool") == name and
                text(key(key(target, "params"), "connect_id")) == connect
            end)
            |> Enum.map(fn target -> trimmed(key(key(target, "params"), param_name)) end)
            |> Enum.filter(&(&1 != ""))
            |> Enum.uniq()

          case values do
            [only] -> Map.put(acc, param_name, only)
            _ -> acc
          end
        end
      end)
    end
  end

  @no_waiting_person_refusal "No person is waiting for a reply in this activation (for example, their request was already answered or handed off to a Task), so end_turn cannot carry reply. Omit reply to finish, or send a message directly with call and then call end_turn without reply."

  defp terminal_decision_refusal(scope) do
    base = "A terminal decision reply must go to a person waiting in this activation."

    cond do
      not is_map(scope) ->
        @no_waiting_person_refusal

      Map.has_key?(scope, "targets") and key(scope, "targets") == [] and
          key(scope, "telegram") in [nil, []] ->
        @no_waiting_person_refusal

      true ->
        targets = if is_list(key(scope, "targets")), do: key(scope, "targets"), else: []

        {_seen, formatted} =
          Enum.reduce_while(targets, {[], []}, fn target, {seen, acc} ->
            if length(acc) >= 3 do
              {:halt, {seen, acc}}
            else
              tool = key(target, "tool")
              params = key(target, "params")

              with true <- is_binary(tool) and String.valid?(tool),
                   true <- is_map(params) and not is_struct(params),
                   false <- Enum.any?(seen, &(&1 === params)),
                   {:ok, json} <- encode_json(params) do
                {:cont, {[params | seen], acc ++ ["#{tool} with params #{json}"]}}
              else
                _ -> {:cont, {seen, acc}}
              end
            end
          end)

        kept =
          Enum.reduce_while(formatted, [], fn item, acc ->
            candidate = acc ++ [item]

            label =
              if length(candidate) == 1,
                do: " Valid reply target: ",
                else: " Valid reply targets: "

            full = base <> label <> Enum.join(candidate, "; ") <> "."

            if byte_size(full) <= 450 do
              {:cont, candidate}
            else
              {:halt, acc}
            end
          end)

        if kept == [] do
          base
        else
          label =
            if length(kept) == 1, do: " Valid reply target: ", else: " Valid reply targets: "

          base <> label <> Enum.join(kept, "; ") <> "."
        end
    end
  end

  defp encode_json(value) do
    {:ok, value |> encode_json_value() |> IO.iodata_to_binary()}
  catch
    :json_error -> :error
  end

  defp encode_json_value(nil), do: "null"
  defp encode_json_value(true), do: "true"
  defp encode_json_value(false), do: "false"
  defp encode_json_value(atom) when is_atom(atom), do: encode_json_binary(Atom.to_string(atom))
  defp encode_json_value(n) when is_integer(n), do: Integer.to_string(n)
  defp encode_json_value(f) when is_float(f), do: Float.to_string(f)
  defp encode_json_value(raw) when is_binary(raw), do: encode_json_binary(raw)

  defp encode_json_value(list) when is_list(list) do
    [?[, Enum.intersperse(Enum.map(list, &encode_json_value/1), ?,), ?]]
  end

  defp encode_json_value(map) when is_map(map) do
    if is_struct(map), do: throw(:json_error)

    pairs =
      map
      |> Enum.map(fn {k, v} ->
        key_str =
          cond do
            is_atom(k) -> Atom.to_string(k)
            true -> string_chars(k)
          end

        if not String.valid?(key_str), do: throw(:json_error)
        {key_str, v}
      end)
      |> Enum.sort_by(fn {k, _v} -> k end)
      |> Enum.map(fn {k, v} -> [encode_json_binary(k), ?:, encode_json_value(v)] end)
      |> Enum.intersperse(?,)

    [?{, pairs, ?}]
  catch
    :schema_error -> throw(:json_error)
  end

  defp encode_json_value(_value), do: throw(:json_error)

  defp encode_json_binary(raw) do
    if not String.valid?(raw), do: throw(:json_error)
    [?", escape_json_bytes(raw), ?"]
  end

  defp escape_json_bytes(<<>>), do: []
  defp escape_json_bytes(<<?", rest::binary>>), do: ["\\\"" | escape_json_bytes(rest)]
  defp escape_json_bytes(<<?\\, rest::binary>>), do: ["\\\\" | escape_json_bytes(rest)]
  defp escape_json_bytes(<<8, rest::binary>>), do: ["\\b" | escape_json_bytes(rest)]
  defp escape_json_bytes(<<9, rest::binary>>), do: ["\\t" | escape_json_bytes(rest)]
  defp escape_json_bytes(<<10, rest::binary>>), do: ["\\n" | escape_json_bytes(rest)]
  defp escape_json_bytes(<<12, rest::binary>>), do: ["\\f" | escape_json_bytes(rest)]
  defp escape_json_bytes(<<13, rest::binary>>), do: ["\\r" | escape_json_bytes(rest)]

  defp escape_json_bytes(<<b, rest::binary>>) when b < 32 do
    hex = b |> Integer.to_string(16) |> String.upcase() |> String.pad_leading(4, "0")
    ["\\u", hex | escape_json_bytes(rest)]
  end

  defp escape_json_bytes(<<b, rest::binary>>), do: [b | escape_json_bytes(rest)]

  defp matching_target(name, args, scope) do
    targets = key(scope, "targets")
    targets = if is_list(targets), do: targets, else: []

    Enum.find(targets, fn target ->
      tool = key(target, "tool")

      if name != tool do
        false
      else
        params = key(target, "params")
        if not is_map(params), do: throw(:schema_error)

        params_match? =
          Enum.all?(params, fn
            {k, expected} when is_binary(k) ->
              text(key(args, k)) == expected

            _ ->
              false
          end)

        broadcast = key(args, "reply_broadcast")
        broadcasts? = broadcast in [true, "true", 1, "1"]
        filter = key(args, "delivery_filter")

        params_match? and not broadcasts? and
          (tool != "im_api.internal.send_message" or filter == nil or filter == %{})
      end
    end)
  end

  defp source_send?(name, args, scope) do
    cond do
      not is_map(scope) ->
        false

      key(scope, "kind") == "channel_onboarding" ->
        if not (name in @onboarding_tools and
                  text(key(args, "connect_id")) == key(scope, "connect_id")) do
          false
        else
          if name in @chat_send_tools do
            text(key(args, "chat_id")) == key(scope, "chat_id") and
              text(key(args, "user_id")) == "" and text(key(args, "reply_to")) == ""
          else
            text(key(args, "channel")) == key(scope, "chat_id") and
              text(key(args, "thread_ts")) == ""
          end
        end

      Map.has_key?(scope, "targets") ->
        matching_target(name, args, scope) != nil

      true ->
        name == "im_api.telegram.send_message" and
          trimmed(key(args, "connect_id")) == trimmed(key(scope, "connect_id")) and
          text(key(args, "chat_id")) == key(scope, "chat_id") and
          text(key(args, "message_thread_id")) == key(scope, "message_thread_id")
    end
  end

  defp default_reply_target(name, args, scope) do
    entries = if is_list(key(scope, "telegram")), do: key(scope, "telegram"), else: []
    chat = text(key(args, "chat_id"))
    thread = text(key(args, "message_thread_id"))

    found =
      if name == "im_api.telegram.send_message" do
        Enum.find(entries, fn entry ->
          key(entry, "chat_id") == chat and key(entry, "message_thread_id") == thread
        end)
      end

    id =
      case found do
        nil -> key(scope, "reply_to_message_id")
        entry -> key(entry, "reply_to_message_id")
      end

    current = key(args, "reply_to_message_id")

    if is_binary(id) and id != "" and (current == nil or current == "") and is_map(args) do
      args
      |> Map.put("reply_to_message_id", id)
      |> Map.put("allow_sending_without_reply", true)
    else
      args
    end
  end

  defp binding(scope, outcome, id) do
    scope
    |> Map.put("outcome", outcome)
    |> Map.put("tool_call_id", id)
    |> Map.delete("eligible")
  end

  defp reply_binding(name, args, scope, outcome, id) do
    target = matching_target(name, args, scope)
    base = scope |> binding(outcome, id) |> Map.delete("targets")

    if Map.has_key?(scope, "targets") do
      Map.put(base, "reply_target", target)
    else
      base
    end
  end

  defp final_outcome(intent) do
    outcome = key(intent, "final_outcome")

    if key(intent, "reply_mode") == "final" and outcome in ["done", "blocked"] do
      outcome
    end
  end

  defp prompt_entry(args, scope) do
    entries = if is_list(key(scope, "telegram")), do: key(scope, "telegram"), else: []
    named = key(args, "source_message_id")

    chosen =
      if is_binary(named) and named != "" do
        Enum.filter(entries, fn entry ->
          case key(entry, "source_message_ids") do
            ids when is_list(ids) -> named in ids
            _ -> false
          end
        end)
      else
        entries
      end

    case chosen do
      [entry] -> entry
      _ -> nil
    end
  end

  defp key(map, k) when is_map(map), do: Map.get(map, k)
  defp key(_map, _k), do: nil

  defp default(value, fallback) when value in [nil, false], do: fallback
  defp default(value, _fallback), do: value
end
