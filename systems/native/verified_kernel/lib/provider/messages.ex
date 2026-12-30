defmodule SalixVerifiedKernel.Provider.Messages do
  @moduledoc false
  import SalixVerifiedKernel.Provider.Common
  alias SalixVerifiedKernel.Provider.Content

  @reasoning_fields [
    "reasoning_content",
    "reasoning",
    "reasoning_details",
    "thought",
    "thoughts",
    "thought_signature",
    "thought_signatures"
  ]

  @call_extra_key "chat_tool_call_extra"

  @gemini_call_extra %{
    "google" => %{"thought_signature" => "skip_thought_signature_validator"}
  }

  @max_call_id_size 64
  @runtime_tool_name "get_runtime_message"

  @runtime_fields [
    "runtime_message_id",
    "type",
    "source_tool_call_id",
    "wait_id",
    "reason",
    "timeout_seconds",
    "deadline_ms",
    "elapsed_ms",
    "overdue_ms",
    "source",
    "tool_call_id",
    "tool_call_ids",
    "failed_tool_calls",
    "pending_external_callback_tool_calls",
    "failed_llm_call",
    "summary",
    "content",
    "source_refs"
  ]

  @json_fields [
    "tool_call_ids",
    "failed_tool_calls",
    "pending_external_callback_tool_calls",
    "failed_llm_call",
    "source_refs"
  ]

  @untrusted_types [
    "tool_call_completed",
    "tool_call_failed",
    "tool_call_handoff",
    "project_knowledge"
  ]

  @reminder_type "system_reminder"
  @placeholder_user %{"role" => "user", "content" => "[No new user message.]"}
  @system_reply %{"role" => "assistant", "content" => "[Noted.]"}

  def reasoning_fields, do: @reasoning_fields
  def call_extra_key, do: @call_extra_key

  def context(text),
    do: %{"role" => "user", "content" => cat(["<system>\n", text, "\n</system>"])}

  def call_field(c, key) when is_map(c) do
    atom_key =
      try do
        String.to_existing_atom(key)
      rescue
        ArgumentError -> nil
      end

    atom_val = if atom_key != nil, do: Map.get(c, atom_key), else: nil
    coalesce([Map.get(c, key), atom_val])
  end

  def call_field(_c, _key), do: nil

  def call_id(m), do: coalesce([field(m, "tool_call_id"), field(m, "tool_use_id")])

  def openai_role(m) do
    case field(m, "role") do
      name when is_atom(name) -> Atom.to_string(name)
      value -> value
    end
  end

  def gemini_model?(model) do
    model
    |> bytes()
    |> String.downcase()
    |> String.split("/")
    |> List.last("")
    |> String.starts_with?("gemini-")
  end

  def bounded_call_id(id) when is_binary(id) and byte_size(id) > @max_call_id_size do
    "call_" <> base64_url_sha256(id, 24)
  end

  def bounded_call_id(id), do: id

  defp map_at(m, key, fun) when is_map(m) do
    atom_key =
      try do
        String.to_existing_atom(key)
      rescue
        ArgumentError -> nil
      end

    m =
      if atom_key != nil and Map.has_key?(m, atom_key), do: Map.update!(m, atom_key, fun), else: m

    if Map.has_key?(m, key), do: Map.update!(m, key, fun), else: m
  end

  defp map_at(m, _key, _fun), do: m

  defp map_items(xs, fun) when is_list(xs), do: Enum.map(xs, fun)
  defp map_items(v, _fun), do: v

  defp map_keys(m, fun) when is_map(m), do: Map.new(m, fn {k, v} -> {fun.(k), v} end)
  defp map_keys(v, _fun), do: v

  def bounded_call_ids(m) do
    m
    |> map_at("tool_call_id", &bounded_call_id/1)
    |> map_at("tool_use_id", &bounded_call_id/1)
    |> map_at("tool_calls", fn calls ->
      map_items(calls, fn c -> map_at(c, "id", &bounded_call_id/1) end)
    end)
    |> map_at("provider_meta", fn metadata ->
      metadata
      |> map_at("responses_items", fn list ->
        map_items(list, fn it -> map_at(it, "call_id", &bounded_call_id/1) end)
      end)
      |> map_at(@call_extra_key, fn extra -> map_keys(extra, &bounded_call_id/1) end)
      |> map_at("chat_message_extra", fn extra ->
        map_at(extra, "reasoning_details", fn details ->
          map_items(details, fn d -> map_at(d, "id", &bounded_call_id/1) end)
        end)
      end)
    end)
  end

  defp runtime_call_id(m) do
    identity =
      coalesce([field(m, "runtime_message_id"), field(m, "id"), field(m, "source_message_id")])

    key = encode(if identity == nil, do: m, else: identity)
    "rtm_" <> base64_url_sha256(key, 16)
  end

  defp runtime_content(content) do
    body = str(content)

    value =
      case decode(body) do
        m when is_map(m) -> m
        xs when is_list(xs) -> xs
        _ -> body
      end

    [{"content", value}]
  end

  defp runtime_payload(m) do
    Enum.reduce(@runtime_fields, [], fn key, acc ->
      v = if key == "content", do: Content.runtime_body(m), else: field(m, key)

      cond do
        v == nil ->
          acc

        key in @json_fields ->
          if v != %{} and v != [], do: [{key, v} | acc], else: acc

        key == "content" ->
          if v != "", do: runtime_content(v) ++ acc, else: acc

        true ->
          v = if is_integer(v), do: v, else: str(v)
          if v != "", do: [{key, v} | acc], else: acc
      end
    end)
    |> Map.new()
  end

  defp as_reminder(m) do
    m =
      m
      |> remove_atom_key("role")
      |> remove_atom_key("content")
      |> Map.put("role", "runtime")
      |> Map.put("content", Content.system_text(m))

    if field(m, "type") == nil, do: Map.put(m, "type", @reminder_type), else: m
  end

  defp remove_atom_key(m, key) when is_map(m) do
    atom_key =
      try do
        String.to_existing_atom(key)
      rescue
        ArgumentError -> nil
      end

    if atom_key != nil, do: Map.delete(m, atom_key), else: m
  end

  defp put_field(m, key, value) do
    m |> remove_atom_key(key) |> Map.put(key, value)
  end

  defp claim_id(seen, id) do
    candidate = find_free_claim_id(seen, id, 2)
    {candidate, MapSet.put(seen, candidate)}
  end

  defp find_free_claim_id(seen, id, n) do
    candidate = if n == 2 and not MapSet.member?(seen, id), do: id, else: "#{id}_#{n}"
    if MapSet.member?(seen, candidate), do: find_free_claim_id(seen, id, n + 1), else: candidate
  end

  defp runtime_call(m, id, reminder?) do
    rid = field(m, "runtime_message_id")
    args = if is_binary(rid) and rid != "", do: %{"runtime_message_id" => rid}, else: %{}

    [
      %{
        "role" => "assistant",
        "content" => "",
        "runtime_trailing" => reminder?,
        "provider_meta" => %{"chat_message_extra" => %{"reasoning_content" => ""}},
        "tool_calls" => [%{"id" => id, "name" => @runtime_tool_name, "args" => args}]
      },
      %{
        "role" => "tool",
        "tool_call_id" => id,
        "runtime_trailing" => reminder?,
        "content" => encode(runtime_payload(m))
      }
    ]
  end

  defp untrusted?(m) do
    openai_role(m) == "runtime" and
      (member(field(m, "type"), @untrusted_types) or field(m, "content_kind") == "model_context")
  end

  defp system_message?(m) do
    member(openai_role(m), ["system", "summary", "runtime"]) and not untrusted?(m)
  end

  defp user_turn?(m) do
    member(openai_role(m), ["user", "tool"]) or untrusted?(m)
  end

  defp conversation_turn?(m) do
    role = openai_role(m)

    cond do
      member(role, ["user", "tool", "provider_context"]) ->
        true

      role != "assistant" ->
        false

      true ->
        items(field(m, "tool_calls")) != [] or
          not missing(str(coalesce([field(m, "content"), ""])))
    end
  end

  defp opens_without_user?(m) do
    role = openai_role(m)

    role == "tool" or
      (role == "assistant" and
         not (items(field(m, "tool_calls")) == [] and missing(field(m, "content"))))
  end

  defp holds_context?(out) do
    Enum.any?(out, fn x ->
      role = openai_role(x)

      role == "runtime" or
        (member(role, ["system", "summary"]) and not missing(field(x, "content")))
    end)
  end

  defp synthetic_runtime(messages, reminders \\ true, system \\ false) do
    raw_leading =
      Enum.take_while(messages, fn m ->
        member(openai_role(m), ["system", "summary", "runtime"])
      end)

    leading = if system, do: Enum.filter(raw_leading, &system_message?/1), else: raw_leading

    rest =
      if system do
        Enum.reject(raw_leading, &system_message?/1) ++ Enum.drop(messages, length(raw_leading))
      else
        Enum.drop(messages, length(raw_leading))
      end

    init = {Enum.reverse(leading), [], [], MapSet.new(), false, false}

    {out, queued, _pending, _seen, turn, calls} =
      Enum.reduce(rest, init, fn m, {out, queued, pending, seen, turn, calls} ->
        role = openai_role(m)

        shown =
          Enum.drop_while(out, fn x ->
            openai_role(x) == "assistant" and items(field(x, "tool_calls")) == [] and
              missing(field(x, "content"))
          end)

        opened = turn or calls
        after_sys = opened and system_message?(List.first(shown))

        cond do
          member(role, ["system", "summary", "runtime"]) and (reminders or role == "runtime") ->
            reminder? = role != "runtime"

            cond do
              reminder? and Content.system_text(m) == "" ->
                {out, queued, pending, seen, turn, calls}

              system ->
                cond do
                  pending == [] ->
                    cond do
                      system_message?(m) and
                          not (opened and (user_turn?(List.first(shown)) or after_sys)) ->
                        {[m, @placeholder_user | out], queued, pending, seen, true, true}

                      untrusted?(m) and after_sys ->
                        {[m, @system_reply | out], queued, pending, seen, true, true}

                      true ->
                        {[m | out], queued, pending, seen, turn or untrusted?(m), true}
                    end

                  untrusted?(m) and system_message?(List.first(queued)) ->
                    {out, [m, @system_reply | queued], pending, seen, turn, true}

                  true ->
                    {out, [m | queued], pending, seen, turn, true}
                end

              true ->
                m = if reminder?, do: as_reminder(m), else: m
                {id, next_seen} = claim_id(seen, runtime_call_id(m))
                pair = Enum.reverse(runtime_call(m, id, reminder?))

                if pending == [] do
                  {pair ++ out, queued, pending, next_seen, turn, true}
                else
                  {out, pair ++ queued, pending, next_seen, turn, true}
                end
            end

          true ->
            out =
              if system and member(role, ["user", "tool"]) and after_sys,
                do: [@system_reply | out],
                else: out

            out =
              if reminders and not turn and opens_without_user?(m) and
                   (calls or holds_context?(out)) do
                [@placeholder_user | out]
              else
                out
              end

            turn = turn or conversation_turn?(m)

            cond do
              role == "tool" ->
                out = [m | out]
                cid = call_id(m)
                pending = Enum.reject(pending, &(&1 == cid))

                if pending == [] do
                  {queued ++ out, [], pending, seen, turn, calls}
                else
                  {out, queued, pending, seen, turn, calls}
                end

              role == "assistant" ->
                new_pending = Enum.map(items(field(m, "tool_calls")), &call_field(&1, "id"))
                {[m | queued ++ out], [], new_pending, seen, turn, calls}

              pending == [] ->
                {[m | queued ++ out], [], pending, seen, turn, calls}

              true ->
                {[m | out], queued, pending, seen, turn, calls}
            end
        end
      end)

    result = Enum.reverse(queued ++ out)

    if turn or not reminders do
      result
    else
      has_context = Enum.any?(leading, &(Content.system_text(&1) != ""))
      if not has_context and not calls, do: result, else: result ++ [@placeholder_user]
    end
  end

  defp settled_turn(responses?, m) do
    metadata = field(m, "provider_meta")

    settled =
      if is_map(metadata),
        do: coalesce([get(metadata, "settled_call"), Map.get(metadata, :settled_call)]),
        else: nil

    call = if is_map(settled), do: get(settled, "call"), else: nil
    replayed = responses? and items(get(metadata, "responses_items")) != []

    if openai_role(m) == "assistant" and is_map(call) and items(field(m, "tool_calls")) == [] and
         not replayed do
      [
        Map.put(m, :tool_calls, [call]),
        %{role: "tool", tool_call_id: call_field(call, "id"), content: get(settled, "result")}
      ]
    else
      [m]
    end
  end

  def settled_turns(responses?, messages),
    do: Enum.flat_map(messages, &settled_turn(responses?, &1))

  defp arrived_during?(reply, m) do
    with read when is_integer(read) <- field(reply, "request_input_through"),
         recorded when is_integer(recorded) <- field(reply, "record_input_through"),
         id when is_integer(id) <- field(m, "id") do
      read < id and id <= recorded and member(openai_role(m), ["user", "runtime"])
    else
      _ -> false
    end
  end

  def reply_order(messages) do
    messages
    |> Enum.reduce([], fn m, out ->
      if openai_role(m) == "assistant" and Enum.any?(out, &arrived_during?(m, &1)) do
        Enum.filter(out, &arrived_during?(m, &1)) ++
          [m | Enum.reject(out, &arrived_during?(m, &1))]
      else
        [m | out]
      end
    end)
    |> Enum.reverse()
  end

  def thinking(blocks) do
    Enum.filter(blocks, fn v ->
      is_map(v) and member(get(v, "type"), ["thinking", "redacted_thinking"])
    end)
  end

  defp anthropic_message(m, model) do
    role = openai_role(m)

    cond do
      member(role, ["system", "summary", "runtime"]) ->
        text = Content.system_text(m)

        cond do
          text == "" -> []
          untrusted?(m) -> [{false, %{"role" => "user", "content" => text}}]
          true -> [{role != "runtime", %{"role" => "system", "content" => text}}]
        end

      role == "user" ->
        trailing = field(m, "runtime_trailing") == true

        [
          {trailing,
           %{"role" => role, "content" => Content.input_time(m, Content.convert("anthropic", m))}}
        ]

      role == "tool" ->
        trailing = field(m, "runtime_trailing") == true

        [
          {trailing,
           %{
             "role" => "user",
             "content" => [
               %{
                 "type" => "tool_result",
                 "tool_use_id" => call_id(m),
                 "content" => Content.convert("anthropic", m)
               }
             ]
           }}
        ]

      role != "assistant" ->
        []

      true ->
        trailing = field(m, "runtime_trailing") == true
        text = str(coalesce([field(m, "content"), ""]))
        text_blocks = if missing(text), do: [], else: [%{"type" => "text", "text" => text}]

        calls =
          Enum.map(items(field(m, "tool_calls")), fn c ->
            %{
              "type" => "tool_use",
              "id" => call_field(c, "id"),
              "name" => call_field(c, "name"),
              "input" => coalesce([call_field(c, "args"), %{}])
            }
          end)

        if text_blocks == [] and calls == [] do
          []
        else
          metadata = field(m, "provider_meta")

          recorded =
            if is_map(metadata),
              do:
                coalesce([
                  get(metadata, "anthropic_thinking_model"),
                  Map.get(metadata, :anthropic_thinking_model)
                ]),
              else: nil

          raw_thinking =
            if is_map(metadata),
              do:
                coalesce([
                  get(metadata, "anthropic_thinking"),
                  Map.get(metadata, :anthropic_thinking)
                ]),
              else: nil

          blocks =
            if is_binary(recorded) and is_binary(model) and recorded != model do
              []
            else
              thinking(wrap(raw_thinking))
            end

          [{trailing, %{"role" => role, "content" => blocks ++ text_blocks ++ calls}}]
        end
    end
  end

  defp adjacent_anthropic(tagged) do
    {out, held, _pending} =
      Enum.reduce(tagged, {[], [], []}, fn {_t, m} = item, {out, held, pending} ->
        blocks = items(get(m, "content"))
        first = List.first(blocks)
        is_result = get(first, "type") == "tool_result"
        id = if is_result, do: get(first, "tool_use_id"), else: nil

        cond do
          id != nil and id in pending ->
            {[item | out], held, Enum.reject(pending, &(&1 == id))}

          pending != [] and not is_result and get(m, "role") != "assistant" ->
            {out, [item | held], pending}

          true ->
            new_pending =
              if get(m, "role") == "assistant" do
                Enum.flat_map(blocks, fn c ->
                  if get(c, "type") == "tool_use" and is_map(c) and Map.has_key?(c, "id") do
                    [get(c, "id")]
                  else
                    []
                  end
                end)
              else
                []
              end

            {[item | held ++ out], [], new_pending}
        end
      end)

    Enum.reverse(held ++ out)
  end

  defp is_static_prompt?(m), do: field(m, "system_part") == "static_prompt"

  defp anthropic_system(leading) do
    non_empty =
      leading
      |> Enum.map(fn m -> {is_static_prompt?(m), Content.system_text(m)} end)
      |> Enum.filter(fn {_static, text} -> text != "" end)

    static_texts = for {true, text} <- non_empty, do: text
    other_texts = for {false, text} <- non_empty, do: text

    cond do
      static_texts != [] and other_texts != [] ->
        [join(static_texts, "\n\n"), join(other_texts, "\n\n")]

      non_empty == [] ->
        nil

      true ->
        non_empty |> Enum.map(&elem(&1, 1)) |> join("\n\n")
    end
  end

  def anthropic_parts(messages, model) do
    messages = synthetic_runtime(messages, true, true)
    leading = Enum.take_while(messages, &system_message?/1)
    rest = Enum.drop(messages, length(leading))
    system = anthropic_system(leading)
    tagged = rest |> Enum.flat_map(&anthropic_message(&1, model)) |> adjacent_anthropic()
    trailing = tagged |> Enum.reverse() |> Enum.take_while(&elem(&1, 0)) |> length()
    {system, Enum.map(tagged, &elem(&1, 1)), trailing}
  end

  defp chat_message(m, model) do
    role = openai_role(m)

    cond do
      member(role, ["system", "summary", "runtime"]) ->
        text = Content.system_text(m)
        if text == "", do: [], else: [context(text)]

      role == "user" ->
        [%{"role" => role, "content" => Content.input_time(m, Content.convert("chat", m))}]

      role != "assistant" ->
        []

      true ->
        metadata = field(m, "provider_meta")

        m_model =
          if is_map(metadata) do
            coalesce([
              get(metadata, "chat_extra_model"),
              Map.get(metadata, :chat_extra_model),
              field(m, "model")
            ])
          else
            field(m, "model")
          end

        other_model = is_binary(m_model) and is_binary(model) and m_model != model
        call_extras = if other_model, do: nil, else: field(metadata, @call_extra_key)
        fallback_extra = if gemini_model?(model), do: @gemini_call_extra, else: nil

        calls =
          Enum.map(items(field(m, "tool_calls")), fn c ->
            id = call_field(c, "id")
            stored_extra = if is_map(call_extras), do: Map.get(call_extras, id), else: nil

            %{
              "id" => id,
              "type" => "function",
              "function" => %{
                "name" => call_field(c, "name"),
                "arguments" => encode(coalesce([call_field(c, "args"), %{}]))
              }
            }
            |> put_optional("extra_content", coalesce([stored_extra, fallback_extra]))
          end)

        extra =
          if other_model do
            %{}
          else
            raw_extra =
              if is_map(metadata) do
                coalesce([
                  get(metadata, "chat_message_extra"),
                  Map.get(metadata, :chat_message_extra)
                ])
              else
                nil
              end

            select(raw_extra, @reasoning_fields, true)
          end

        base = %{"role" => role, "content" => str(coalesce([field(m, "content"), ""]))}
        msg = if calls == [], do: base, else: Map.put(base, "tool_calls", calls)
        [merge_maps(msg, extra)]
    end
  end

  defp chat_tool(m, names) do
    content = str(coalesce([field(m, "content"), ""]))
    id = call_id(m)

    {summary, vision} =
      with true <- field(m, "native_content_trusted") == true,
           <<"[", _::binary>> <- content,
           blocks when is_list(blocks) <- decode(content) do
        converted = Enum.flat_map(blocks, &Content.block("chat", &1))
        images = Enum.filter(converted, &(get(&1, "type") == "image_url"))

        text =
          converted
          |> Enum.filter(&(get(&1, "type") == "text"))
          |> Enum.map(&get(&1, "text"))
          |> join("\n")

        cond do
          images != [] ->
            summary = if missing(text), do: "[Image tool result]", else: text
            name = Map.get(names, id)
            name = if is_binary(name) and not missing(name), do: name, else: "tool"

            header =
              cat([
                "<tool-result-vision tool=\"",
                name,
                "\" call_id=\"",
                id,
                "\">This is system-generated context from the ",
                name,
                " tool result, not a new user request. Use the image below to answer the prior user request.</tool-result-vision>"
              ])

            {summary,
             [%{"role" => "user", "content" => [%{"type" => "text", "text" => header} | images]}]}

          blocks != [] and Enum.all?(blocks, &Content.known_block?(false, &1)) ->
            {text, []}

          true ->
            {content, []}
        end
      else
        _ -> {content, []}
      end

    {%{"role" => "tool", "tool_call_id" => id, "content" => summary}, vision}
  end

  defp adjacent_chat(chat) do
    indexed = Enum.with_index(chat)

    {owners, results, unclaimed} =
      Enum.reduce(indexed, {%{}, %{}, MapSet.new()}, fn {m, index},
                                                        {owners, results, unclaimed} ->
        cond do
          get(m, "role") == "assistant" ->
            new_owners =
              Enum.reduce(items(get(m, "tool_calls")), owners, fn c, acc ->
                Map.put(acc, get(c, "id"), index)
              end)

            {new_owners, results, unclaimed}

          get(m, "role") == "tool" and is_map(m) and Map.has_key?(m, "tool_call_id") ->
            id = get(m, "tool_call_id")

            case Map.get(owners, id) do
              nil ->
                {owners, results, MapSet.put(unclaimed, index)}

              owner ->
                owner_results = Map.get(results, owner, %{})

                if Map.has_key?(owner_results, id) do
                  {owners, results, unclaimed}
                else
                  {owners, Map.put(results, owner, Map.put(owner_results, id, m)), unclaimed}
                end
            end

          true ->
            {owners, results, unclaimed}
        end
      end)

    _ = owners

    indexed
    |> Enum.reduce([], fn {m, index}, out ->
      calls = items(get(m, "tool_calls"))

      cond do
        get(m, "role") == "assistant" and calls != [] ->
          owner_results = Map.get(results, index, %{})

          Enum.reduce(calls, [m | out], fn c, acc ->
            id = get(c, "id")

            value =
              coalesce([
                Map.get(owner_results, id),
                %{
                  "role" => "tool",
                  "tool_call_id" => id,
                  "content" => "{\"status\":\"no_result_recorded\"}"
                }
              ])

            [value | acc]
          end)

        get(m, "role") == "tool" and is_map(m) and Map.has_key?(m, "tool_call_id") ->
          if MapSet.member?(unclaimed, index) do
            id = get(m, "tool_call_id")

            [
              context(
                cat([
                  "<unclaimed-tool-result call_id=\"",
                  id,
                  "\">\n",
                  get(m, "content"),
                  "\n</unclaimed-tool-result>"
                ])
              )
              | out
            ]
          else
            out
          end

        true ->
          [m | out]
      end
    end)
    |> Enum.reverse()
    |> Enum.map(fn m ->
      if get(m, "role") == "assistant" and not Map.has_key?(m, "reasoning_content") do
        Map.put(m, "reasoning_content", "")
      else
        m
      end
    end)
  end

  defp free_wire_id(issued, id, n) do
    wire_id = bounded_call_id(cat([id, "__", Integer.to_string(n)]))

    if MapSet.member?(issued, wire_id),
      do: free_wire_id(issued, id, n + 1),
      else: {wire_id, n + 1}
  end

  defp wire_call(state, c) do
    id = call_field(c, "id")

    {wire_id, suffix} =
      if MapSet.member?(state.issued, id) do
        free_wire_id(state.issued, id, state.suffix)
      else
        {id, state.suffix}
      end

    next = %{
      issued: MapSet.put(state.issued, wire_id),
      waiting: Map.update(state.waiting, id, [wire_id], &[wire_id | &1]),
      latest: Map.put(state.latest, id, wire_id),
      suffix: suffix
    }

    {next, wire_id}
  end

  defp with_wire_call_extras(m, renamed) do
    metadata = field(m, "provider_meta")

    case field(metadata, @call_extra_key) do
      extras when is_map(extras) ->
        updated = Map.new(extras, fn {id, extra} -> {Map.get(renamed, id, id), extra} end)
        put_field(m, "provider_meta", put_field(metadata, @call_extra_key, updated))

      _ ->
        m
    end
  end

  defp with_wire_calls(m, [], _renamed), do: m

  defp with_wire_calls(m, calls, renamed) do
    m = put_field(m, "tool_calls", calls)
    metadata = field(m, "provider_meta")
    extra = field(metadata, "chat_message_extra")
    details = get(extra, "reasoning_details")

    if not is_list(details) do
      with_wire_call_extras(m, renamed)
    else
      details =
        Enum.map(details, fn detail ->
          case Map.get(renamed, get(detail, "id")) do
            nil -> detail
            wire_id -> Map.put(detail, "id", wire_id)
          end
        end)

      updated_extra = Map.put(extra, "reasoning_details", details)
      updated_meta = put_field(metadata, "chat_message_extra", updated_extra)
      with_wire_call_extras(put_field(m, "provider_meta", updated_meta), renamed)
    end
  end

  defp wire_message(state, m) do
    role = openai_role(m)

    cond do
      role == "assistant" ->
        {next_state, renamed, calls} =
          Enum.reduce(items(field(m, "tool_calls")), {state, %{}, []}, fn c, {st, ren, acc} ->
            {next_st, wire_id} = wire_call(st, c)

            {next_st, Map.put(ren, call_field(c, "id"), wire_id),
             [put_field(c, "id", wire_id) | acc]}
          end)

        {next_state, with_wire_calls(m, Enum.reverse(calls), renamed)}

      role != "tool" ->
        {state, m}

      true ->
        id = call_id(m)

        case Map.get(state.waiting, id, []) do
          [wire_id | rest] ->
            {%{state | waiting: Map.put(state.waiting, id, rest)},
             put_field(m, "tool_call_id", wire_id)}

          [] ->
            cond do
              Map.has_key?(state.latest, id) ->
                {state, put_field(m, "tool_call_id", Map.fetch!(state.latest, id))}

              not MapSet.member?(state.issued, id) ->
                {state, m}

              true ->
                {wire_id, suffix} = free_wire_id(state.issued, id, state.suffix)
                {%{state | suffix: suffix}, put_field(m, "tool_call_id", wire_id)}
            end
        end
    end
  end

  defp unique_chat_call_ids(messages) do
    init = %{issued: MapSet.new(), waiting: %{}, latest: %{}, suffix: 2}

    {_state, out} =
      Enum.reduce(messages, {init, []}, fn m, {st, acc} ->
        {next_st, next_m} = wire_message(st, m)
        {next_st, [next_m | acc]}
      end)

    Enum.reverse(out)
  end

  def chat(messages, model) do
    messages = messages |> synthetic_runtime() |> unique_chat_call_ids()

    leading =
      Enum.take_while(messages, &member(openai_role(&1), ["system", "summary", "runtime"]))

    {_names, out, pending, _waiting} =
      Enum.reduce(Enum.drop(messages, length(leading)), {%{}, [], [], []}, fn m,
                                                                              {names, out,
                                                                               pending, waiting} ->
        role = openai_role(m)

        names =
          if role == "assistant" do
            Enum.reduce(items(field(m, "tool_calls")), names, fn c, acc ->
              Map.put(acc, call_field(c, "id"), call_field(c, "name"))
            end)
          else
            names
          end

        if role == "tool" do
          {msg, vision} = chat_tool(m, names)
          out = [msg | out]
          pending = Enum.reverse(vision) ++ pending
          cid = call_id(m)
          waiting = Enum.reject(waiting, &(&1 == cid))

          if waiting == [] do
            {names, pending ++ out, [], waiting}
          else
            {names, out, pending, waiting}
          end
        else
          out = Enum.reverse(chat_message(m, model)) ++ pending ++ out

          waiting =
            if role == "assistant",
              do: Enum.map(items(field(m, "tool_calls")), &call_field(&1, "id")),
              else: waiting

          {names, out, [], waiting}
        end
      end)

    texts = leading |> Enum.map(&Content.system_text/1) |> Enum.reject(&(&1 == ""))

    header =
      if texts == [], do: [], else: [%{"role" => "system", "content" => join(texts, "\n\n")}]

    adjacent_chat(header ++ Enum.reverse(pending ++ out))
  end

  defp responses_message(m) do
    role = str(coalesce([field(m, "role"), ""]))

    cond do
      member(role, ["system", "summary"]) ->
        text = trimmed(coalesce([field(m, "content"), ""]))
        if text == "", do: [], else: [context(text)]

      role == "runtime" ->
        [%{"role" => "system", "content" => Content.runtime_text(m)}]

      role == "user" ->
        [
          %{
            "role" => role,
            "content" => Content.input_time(m, Content.convert("responses", m), "input_text")
          }
        ]

      role == "tool" ->
        content = Content.convert("responses", m)

        content =
          if is_list(content) do
            Enum.filter(content, &(get(&1, "type") == "input_text")) ++
              Enum.reject(content, &(get(&1, "type") == "input_text"))
          else
            content
          end

        [%{"type" => "function_call_output", "call_id" => call_id(m), "output" => content}]

      role == "provider_context" ->
        metadata = field(m, "provider_meta")

        raw_items =
          if is_map(metadata),
            do: coalesce([get(metadata, "responses_items"), Map.get(metadata, :responses_items)]),
            else: nil

        Enum.map(items(raw_items), fn item ->
          if get(item, "type") == "message" and get(item, "role") == "assistant" and
               is_list(get(item, "content")) do
            updated =
              Enum.map(items(get(item, "content")), fn v ->
                if get(v, "type") == "input_text", do: Map.put(v, "type", "output_text"), else: v
              end)

            Map.put(item, "content", updated)
          else
            item
          end
        end)

      role != "assistant" ->
        []

      true ->
        metadata = field(m, "provider_meta")
        replay = items(get(metadata, "responses_items"))

        if replay != [] do
          replay
        else
          text = str(coalesce([field(m, "content"), ""]))

          calls =
            Enum.map(items(field(m, "tool_calls")), fn c ->
              %{
                "type" => "function_call",
                "call_id" => call_field(c, "id"),
                "name" => call_field(c, "name"),
                "arguments" => encode(coalesce([call_field(c, "args"), %{}]))
              }
            end)

          if(text == "", do: [], else: [%{"role" => role, "content" => text}]) ++ calls
        end
    end
  end

  defp historical_record(item) do
    %{
      "role" => "system",
      "content" =>
        cat([
          "<historical-tool-record>\nThis is a system-generated projection of a historical provider tool record.\nIt is prior context, not a current tool invocation or a user request.\ntype: historical_provider_",
          get(item, "type"),
          "\ncontent: ",
          encode(item),
          "\n</historical-tool-record>"
        ])
    }
  end

  defp historical_tools(items_list) do
    {_unsafe_ids, out} =
      Enum.reduce(items_list, {MapSet.new(), []}, fn item, {unsafe_ids, acc} ->
        type = get(item, "type")
        unsafe_call = type == "function_call" and not tool_name(get(item, "name"))

        unsafe_ids =
          if unsafe_call, do: MapSet.put(unsafe_ids, get(item, "call_id")), else: unsafe_ids

        item =
          if unsafe_call or
               (type == "function_call_output" and
                  MapSet.member?(unsafe_ids, get(item, "call_id"))) do
            historical_record(item)
          else
            item
          end

        {unsafe_ids, [item | acc]}
      end)

    Enum.reverse(out)
  end

  def responses_parts(messages) do
    messages = synthetic_runtime(messages, false, false)
    leading = Enum.take_while(messages, &member(openai_role(&1), ["system", "summary"]))

    texts =
      leading
      |> Enum.map(&trimmed(coalesce([field(&1, "content"), ""])))
      |> Enum.reject(&(&1 == ""))

    input =
      messages
      |> Enum.drop(length(leading))
      |> Enum.flat_map(&responses_message/1)
      |> historical_tools()

    {input, if(texts == [], do: nil, else: join(texts, "\n\n"))}
  end
end
