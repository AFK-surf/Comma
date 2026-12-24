defmodule SalixVerifiedKernel.Provider.Request do
  @moduledoc false
  import SalixVerifiedKernel.Provider.Common
  alias SalixVerifiedKernel.Provider.Messages

  @vertex_model_path "/publishers/anthropic/models/"
  @binding_beta "thinking-binding-controls-2026-08-01"
  @ephemeral %{"type" => "ephemeral"}

  def config(overrides, api_key, auth_token) do
    list_value = fn key ->
      v = get(overrides, key)
      if is_list(v), do: v, else: nil
    end

    object_value = fn key ->
      v = get(overrides, key)
      if is_map(v), do: Map.new(v, fn {k, val} -> {str(k), val} end), else: nil
    end

    reasoning = get(overrides, "reasoning")
    effort = get(overrides, "reasoning_effort")
    cache_key = get(overrides, "prompt_cache_key")

    replay_after =
      case get(overrides, "thinking_replay_after") do
        n when is_integer(n) -> n
        :all -> :all
        "all" -> :all
        _ -> nil
      end

    %{
      protocol: coalesce([get(overrides, "protocol"), ""]),
      model: coalesce([get(overrides, "model"), ""]),
      api_key: api_key,
      auth_token: auth_token,
      base_url: coalesce([get(overrides, "base_url"), ""]),
      max_tokens: get(overrides, "max_tokens"),
      prompt_caching: get(overrides, "prompt_caching") != false,
      store: get(overrides, "store"),
      include: list_value.("include"),
      context_management: list_value.("context_management"),
      reasoning:
        cond do
          is_map(reasoning) -> reasoning
          nonempty(effort) -> %{"effort" => effort}
          true -> nil
        end,
      anthropic_stream_efforts: list_value.("anthropic_stream_efforts"),
      thinking: object_value.("thinking"),
      response_format: object_value.("response_format"),
      prompt_cache_key: if(nonempty(cache_key), do: cache_key, else: nil),
      prompt_cache_ttl: normalize_cache_ttl(get(overrides, "prompt_cache_ttl")),
      thinking_replay_after: replay_after,
      default_headers: coalesce([get(overrides, "default_headers"), %{}])
    }
  end

  defp cfg_get(cfg, key) when is_map(cfg), do: Map.get(cfg, key)
  defp cfg_get(_cfg, _key), do: nil

  defp claude_model?(model) do
    model
    |> bytes()
    |> String.downcase()
    |> String.split("/")
    |> List.last("")
    |> String.starts_with?("claude-")
  end

  def vertex?(cfg) do
    parts =
      cfg_get(cfg, :base_url)
      |> bytes()
      |> String.split("/")
      |> Enum.reject(&(&1 == ""))
      |> Enum.reverse()

    match?([_, "locations", _, "projects" | _], parts)
  end

  def binding_controls?(cfg) do
    thinking = cfg_get(cfg, :thinking)

    not vertex?(cfg) and is_map(thinking) and
      (get(thinking, "type") == "adaptive" or get(thinking, "type") == "enabled") and
      claude_model?(cfg_get(cfg, :model))
  end

  def anthropic_thinking(cfg) do
    thinking = cfg_get(cfg, :thinking)

    if binding_controls?(cfg) do
      Map.put(thinking, "block_binding", %{"prefix_mismatch_behavior" => "drop_block"})
    else
      thinking
    end
  end

  defp beta_header?({name, _value}), do: String.downcase(bytes(name)) == "anthropic-beta"
  defp beta_header?(_), do: false

  def with_binding_beta(headers) do
    if not Enum.any?(headers, &beta_header?/1) do
      headers ++ [{"anthropic-beta", @binding_beta}]
    else
      Enum.map(headers, fn
        {name, value} = header ->
          if beta_header?(header) and
               not (bytes(value)
                    |> String.split(",")
                    |> Enum.any?(&(String.trim(&1) == @binding_beta))) do
            {name, cat([value, ",", @binding_beta])}
          else
            header
          end

        other ->
          other
      end)
    end
  end

  defp normalize_cache_ttl(ttl) when ttl in ["5m", "1h"], do: ttl
  defp normalize_cache_ttl(_ttl), do: nil

  def cache_marker(cfg) do
    if claude_model?(cfg_get(cfg, :model)) and cfg_get(cfg, :prompt_cache_ttl) != "5m" do
      %{"type" => "ephemeral", "ttl" => "1h"}
    else
      @ephemeral
    end
  end

  defp mark(marker, v) when is_map(v), do: Map.put(v, "cache_control", marker)
  defp mark(_marker, v), do: v

  defp mark_last(_marker, []), do: []

  defp mark_last(marker, xs) do
    [last | rest] = Enum.reverse(xs)
    Enum.reverse([mark(marker, last) | rest])
  end

  defp system_blocks(system) when is_list(system), do: Enum.filter(system, &nonempty/1)
  defp system_blocks(_), do: []

  def cache(system, tools, messages, enabled, trailing, marker \\ @ephemeral) do
    parts = system_blocks(system)

    if enabled == false do
      system =
        if parts == [] do
          system
        else
          Enum.map(parts, &%{"type" => "text", "text" => &1})
        end

      {system, tools, messages}
    else
      {system, tools} =
        case parts do
          [first | rest] ->
            blocks =
              [
                mark(marker, %{"type" => "text", "text" => first})
                | Enum.map(rest, &%{"type" => "text", "text" => &1})
              ]

            {blocks, tools}

          [] ->
            cond do
              nonempty(system) -> {[mark(marker, %{"type" => "text", "text" => system})], tools}
              items(tools) != [] -> {system, mark_last(marker, items(tools))}
              true -> {system, tools}
            end
        end

      msgs = items(messages)
      trailing_count = if is_integer(trailing), do: max(trailing, 0), else: 0
      durable = length(msgs) - trailing_count

      {output, _marks, _distance} =
        msgs
        |> Enum.with_index()
        |> Enum.reverse()
        |> Enum.reduce({[], 0, 0}, fn {m, idx}, {acc, marks, distance} ->
          content = get(m, "content")
          distance = distance + if(is_list(content), do: length(content), else: 1)
          markable = nonempty(content) or items(content) != []

          if marks < 3 and idx < durable and markable and (marks == 0 or distance >= 15) do
            blocks =
              if is_binary(content) do
                [mark(marker, %{"type" => "text", "text" => content})]
              else
                mark_last(marker, items(content))
              end

            {[Map.put(m, "content", blocks) | acc], marks + 1, 0}
          else
            {[m | acc], marks, distance}
          end
        end)

      {system, tools, output}
    end
  end

  defp anthropic_head(cfg, vertex_body) do
    if vertex_body,
      do: {"anthropic_version", "vertex-2023-10-16"},
      else: {"model", cfg_get(cfg, :model)}
  end

  defp anthropic_envelope({head_key, head_val}, max_tokens, messages) do
    %{
      head_key => head_val,
      "max_tokens" => coalesce([max_tokens, 4096]),
      "messages" => messages
    }
  end

  defp responses_parts(
         %{base_url: "subscription://worker/v1", model: model},
         [%{role: "system", static_attention: true, content: text} | users] = messages,
         [],
         mode
       )
       when model in ["gpt-6.2-sol", "gpt-6.3-astra"] and mode in ["complete", "stream"] and
              is_binary(text) do
    {input, instructions} = Messages.responses_parts(messages)

    if instructions != nil and Enum.all?(users, &(Messages.openai_role(&1) == "user")) do
      developer = %{
        "role" => "developer",
        "content" => [%{"type" => "input_text", "text" => text}]
      }

      {[developer | input], "Follow the developer instructions in the input."}
    else
      {input, instructions}
    end
  end

  defp responses_parts(
         %{base_url: "subscription://worker/v1", model: model},
         [
           %{
             role: "summary",
             system_part: "static_prompt",
             static_router_instructions: true,
             content: text
           }
           | rest
         ] = messages,
         [_ | _],
         mode
       )
       when model in ["gpt-6.2-sol", "gpt-6.3-astra"] and mode in ["complete", "stream"] and
              is_binary(text) do
    {input, instructions} = Messages.responses_parts(messages)

    if is_binary(instructions) and instructions != "" and instructions == String.trim(text) and
         not Enum.any?(rest, &other_context?/1) and
         not Enum.any?(input, &(field(&1, "type") == "compaction")) do
      developer = %{
        "role" => "developer",
        "content" => [%{"type" => "input_text", "text" => instructions}]
      }

      {[developer | input], "Follow the developer instructions in the input."}
    else
      {input, instructions}
    end
  end

  defp responses_parts(_cfg, messages, _tools, _mode), do: Messages.responses_parts(messages)

  defp other_context?(message) do
    Messages.openai_role(message) in ["system", "summary", "provider_context", "compaction"] or
      field(message, "system_part") in ["handover_preamble", "static_prompt"] or
      field(message, "type") == "compaction"
  end

  def body(protocol, cfg, messages, tools, mode) do
    model = cfg_get(cfg, :model)
    tool_defs = if tools == [], do: nil, else: Enum.map(tools, &tool_spec(protocol, &1))

    cond do
      protocol == "anthropic" ->
        {system, msgs, trailing} = Messages.anthropic_parts(messages, model)

        {system, specs, msgs} =
          cache(
            system,
            tool_defs,
            msgs,
            cfg_get(cfg, :prompt_caching),
            trailing,
            cache_marker(cfg)
          )

        value =
          anthropic_envelope(anthropic_head(cfg, vertex?(cfg)), cfg_get(cfg, :max_tokens), msgs)
          |> put_optional("system", system)
          |> put_optional("tools", specs)
          |> put_optional("thinking", anthropic_thinking(cfg))

        reasoning = cfg_get(cfg, :reasoning)

        effort =
          if is_map(reasoning),
            do: coalesce([get(reasoning, "effort"), Map.get(reasoning, :effort)]),
            else: nil

        effort_allowed =
          member(effort, ["low", "medium", "high", "xhigh", "max"]) and
            (mode != "stream" or effort in items(cfg_get(cfg, :anthropic_stream_efforts)))

        value =
          if effort_allowed,
            do: Map.put(value, "output_config", %{"effort" => effort}),
            else: value

        if mode == "stream", do: Map.put(value, "stream", true), else: value

      protocol == "responses" ->
        {input, instructions} = responses_parts(cfg, messages, tools, mode)

        value =
          %{"model" => model, "input" => input}
          |> put_optional("instructions", instructions)
          |> put_optional("tools", tool_defs)

        if mode == "compact" do
          value
        else
          value =
            Enum.reduce(
              [:store, :include, :context_management, :reasoning, :prompt_cache_key],
              value,
              fn key, acc ->
                put_optional(acc, Atom.to_string(key), cfg_get(cfg, key))
              end
            )

          format = cfg_get(cfg, :response_format)
          value = if format != nil, do: Map.put(value, "text", %{"format" => format}), else: value
          value = put_optional(value, "max_output_tokens", cfg_get(cfg, :max_tokens))
          if mode == "stream", do: Map.put(value, "stream", true), else: value
        end

      true ->
        value =
          %{"model" => model, "messages" => Messages.chat(messages, model)}
          |> put_optional("tools", tool_defs)
          |> put_optional("prompt_cache_key", cfg_get(cfg, :prompt_cache_key))
          |> put_optional("response_format", cfg_get(cfg, :response_format))

        short =
          bytes(model)
          |> String.downcase()
          |> String.split("/")
          |> List.last("")
          |> String.trim()

        cap =
          if Enum.any?(["gpt-5", "gpt-6", "o1", "o3", "o4"], &String.starts_with?(short, &1)) do
            "max_completion_tokens"
          else
            "max_tokens"
          end

        value = put_optional(value, cap, cfg_get(cfg, :max_tokens))
        thinking = cfg_get(cfg, :thinking)
        value = if is_map(thinking), do: Map.put(value, "thinking", thinking), else: value
        reasoning = cfg_get(cfg, :reasoning)

        value =
          if nonempty(get(reasoning, "effort")),
            do: Map.put(value, "reasoning_effort", get(reasoning, "effort")),
            else: value

        model_name = model |> bytes() |> String.downcase()

        value =
          if String.starts_with?(model_name, "qwen") or String.starts_with?(model_name, "qwq") do
            cond do
              mode != "stream" ->
                Map.put(value, "enable_thinking", false)

              get(thinking, "type") != "disabled" and (is_map(thinking) or is_map(reasoning)) ->
                Map.put(value, "enable_thinking", true)

              true ->
                value
            end
          else
            value
          end

        if mode == "stream" do
          value
          |> Map.put("stream", true)
          |> Map.put("stream_options", %{"include_usage" => true})
        else
          value
        end
    end
  end

  def endpoint(protocol, cfg, mode) do
    base = bytes(cfg_get(cfg, :base_url)) |> String.trim_trailing("/")
    vertex_call = protocol == "anthropic" and vertex?(cfg)

    path =
      cond do
        vertex_call ->
          @vertex_model_path <>
            bytes(cfg_get(cfg, :model)) <>
            if(mode == "stream", do: ":streamRawPredict", else: ":rawPredict")

        protocol == "anthropic" ->
          "/v1/messages"

        protocol == "responses" ->
          if mode == "compact", do: "/responses/compact", else: "/responses"

        true ->
          "/chat/completions"
      end

    headers =
      cond do
        vertex_call ->
          key =
            if nonempty(cfg_get(cfg, :auth_token)) do
              cfg_get(cfg, :auth_token)
            else
              cfg_get(cfg, :api_key)
            end

          if nonempty(key) do
            name =
              if String.contains?(base, "://gateway.ai.cloudflare.com/") do
                "cf-aig-authorization"
              else
                "authorization"
              end

            [{name, cat(["Bearer ", key])}]
          else
            []
          end

        protocol == "anthropic" ->
          auth =
            cond do
              nonempty(cfg_get(cfg, :auth_token)) ->
                [{"authorization", cat(["Bearer ", cfg_get(cfg, :auth_token)])}]

              nonempty(cfg_get(cfg, :api_key)) ->
                [{"x-api-key", cfg_get(cfg, :api_key)}]

              true ->
                []
            end

          auth ++ [{"anthropic-version", "2023-06-01"}]

        nonempty(cfg_get(cfg, :api_key)) ->
          [{"authorization", cat(["Bearer ", cfg_get(cfg, :api_key)])}]

        true ->
          []
      end

    headers = headers ++ [{"content-type", "application/json"}]

    headers =
      if protocol != "anthropic" or mode == "stream" do
        headers ++ [{"accept-encoding", "identity"}]
      else
        headers
      end

    defaults = cfg_get(cfg, :default_headers)

    extra_headers =
      if is_map(defaults), do: Enum.map(defaults, fn {k, v} -> {str(k), str(v)} end), else: []

    headers = headers ++ extra_headers

    headers =
      if protocol == "anthropic" and binding_controls?(cfg),
        do: with_binding_beta(headers),
        else: headers

    {base <> path, headers}
  end

  def site_anthropic(cfg, messages, system, temperature, top_p, mode) do
    {url, headers} = endpoint("anthropic", cfg, mode)
    vertex_body = String.contains?(url, @vertex_model_path)
    messages = site_cache_messages(cfg, messages)

    value =
      anthropic_envelope(anthropic_head(cfg, vertex_body), cfg_get(cfg, :max_tokens), messages)
      |> put_optional("system", system)

    value =
      if not claude_model?(cfg_get(cfg, :model)) do
        value
        |> then(fn v ->
          if temperature != "", do: put_optional(v, "temperature", temperature), else: v
        end)
        |> then(fn v -> if top_p != "", do: put_optional(v, "top_p", top_p), else: v end)
      else
        value
      end

    value = if mode == "stream", do: Map.put(value, "stream", true), else: value
    {url, value, headers}
  end

  defp site_cache_messages(%{prompt_caching: false}, messages), do: messages

  defp site_cache_messages(%{site_cache_prefix_messages: n}, messages)
       when is_integer(n) and n > 0 and is_list(messages) do
    List.update_at(messages, n - 1, fn
      %{"content" => c} = m when is_binary(c) and c != "" ->
        Map.put(m, "content", [mark(@ephemeral, %{"type" => "text", "text" => c})])

      %{"content" => [_ | _] = c} = m ->
        Map.put(m, "content", mark_last(@ephemeral, c))

      m ->
        m
    end)
  end

  defp site_cache_messages(_cfg, messages), do: messages

  defp strip_thinking(m) when is_map(m) do
    key = if Map.has_key?(m, :provider_meta), do: :provider_meta, else: "provider_meta"
    pm = Map.get(m, key)

    if is_map(pm) do
      cleaned = pm |> Map.delete(:anthropic_thinking) |> Map.delete("anthropic_thinking")
      Map.put(m, key, cleaned)
    else
      m
    end
  end

  defp strip_thinking(m), do: m

  defp drop_thinking_at?(boundary, m) do
    cond do
      field(m, "acknowledged") == true ->
        true

      boundary == :all ->
        true

      is_integer(boundary) ->
        id = field(m, "id")
        is_integer(id) and id <= boundary

      true ->
        false
    end
  end

  defp without_thinking(m, boundary),
    do: if(drop_thinking_at?(boundary, m), do: strip_thinking(m), else: m)

  def thinking_replay(protocol, cfg, messages) do
    if protocol == "anthropic" and vertex?(cfg) do
      boundary = cfg_get(cfg, :thinking_replay_after)
      Enum.map(messages, &without_thinking(&1, boundary))
    else
      messages
    end
  end

  defp has_replayed_thinking?(m, model) do
    if Messages.openai_role(m) != "assistant" do
      false
    else
      has_text = not missing(coalesce([field(m, "content"), ""]))
      has_calls = items(field(m, "tool_calls")) != []

      if not has_text and not has_calls do
        false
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

        if is_binary(recorded) and is_binary(model) and recorded != model do
          false
        else
          Messages.thinking(wrap(raw_thinking)) != []
        end
      end
    end
  end

  def invalidated_thinking_boundary(protocol, cfg, messages) do
    if protocol != "anthropic" or not vertex?(cfg) do
      nil
    else
      model = cfg_get(cfg, :model)

      replayed =
        messages
        |> Messages.reply_order()
        |> then(&Messages.settled_turns(false, &1))
        |> then(&thinking_replay(protocol, cfg, &1))
        |> Enum.filter(&has_replayed_thinking?(&1, model))

      if replayed == [] do
        nil
      else
        ids = Enum.map(replayed, &field(&1, "id"))
        if Enum.all?(ids, &is_integer/1), do: Enum.reduce(ids, 0, &max/2), else: :all
      end
    end
  end

  defp thinking_block?(block) do
    is_map(block) and member(get(block, "type"), ["thinking", "redacted_thinking"])
  end

  def strip_encoded_anthropic_thinking(cfg, body) do
    with true <- vertex?(cfg),
         decoded when is_map(decoded) <- decode(body),
         msgs when is_list(msgs) <- get(decoded, "messages") do
      result =
        Enum.reduce_while(msgs, {false, []}, fn m, {removed, acc} ->
          if is_map(m) and get(m, "role") == "assistant" and is_list(get(m, "content")) do
            blocks = get(m, "content")
            kept = Enum.reject(blocks, &thinking_block?/1)

            cond do
              length(kept) < length(blocks) and kept == [] ->
                {:halt, :empty}

              length(kept) < length(blocks) ->
                {:cont, {true, [Map.put(m, "content", kept) | acc]}}

              true ->
                {:cont, {removed, [m | acc]}}
            end
          else
            {:cont, {removed, [m | acc]}}
          end
        end)

      case result do
        {true, out} -> encode(Map.put(decoded, "messages", Enum.reverse(out)))
        _ -> nil
      end
    else
      _ -> nil
    end
  end

  def encoded_body(protocol, cfg, messages, tools, mode) do
    messages =
      messages
      |> Messages.reply_order()
      |> then(&Messages.settled_turns(protocol == "responses", &1))
      |> then(&thinking_replay(protocol, cfg, &1))
      |> Enum.map(&Messages.bounded_call_ids/1)

    messages = if protocol == "anthropic", do: messages, else: Enum.map(messages, &scrub/1)
    tools = if protocol == "anthropic", do: tools, else: Enum.map(tools, &scrub/1)
    encode(scrub(body(protocol, cfg, messages, tools, mode)))
  end
end
