defmodule SalixAgent.SendMessageDraftStream do
  @moduledoc """
  Incrementally projects text and inline `<UI>...</UI>` CIR v1 previews from an
  exact internal send.

  Provider tool deltas remain opaque JSON until this module can decode a safe
  structural prefix and prove the exact target conversation. It returns only
  semantic text (and optional compiled CIR v1 preview); raw fragments and parser
  diagnostics never leave this module.
  """

  require Logger

  alias SalixStore.IntelligentUI
  alias SalixStore.IntelligentUI.Compiler
  alias SalixStore.IntelligentUI.Scanner

  @dispatcher "call"
  @target "im_api.internal.send_message"
  @connect_id "internal"
  @max_arguments_bytes 256 * 1_024
  @max_tool_calls 16
  @ui_compile_throttle_ms 50

  defstruct calls: %{},
            published_call: nil,
            published_text: nil,
            published_ui: nil,
            ui_scanner: nil,
            ui_closed?: false,
            last_ui_compile_ms: nil,
            last_ui_len: 0,
            intelligent_ui_enabled?: nil

  @type action :: :noop | {:publish, String.t()} | {:publish, String.t(), map()}
  @type t :: %__MODULE__{
          calls: map(),
          published_call: term() | nil,
          published_text: String.t() | nil,
          published_ui: map() | nil,
          ui_scanner: Scanner.t() | nil,
          ui_closed?: boolean(),
          last_ui_compile_ms: integer() | nil,
          last_ui_len: non_neg_integer(),
          intelligent_ui_enabled?: boolean() | nil
        }

  @spec new(keyword() | map()) :: t()
  def new(opts \\ [])

  def new(opts) when is_list(opts) do
    enabled =
      case Keyword.fetch(opts, :intelligent_ui_enabled) do
        {:ok, v} when is_boolean(v) -> v
        _ -> nil
      end

    %__MODULE__{ui_scanner: Scanner.new(), intelligent_ui_enabled?: enabled}
  end

  def new(ctx) when is_map(ctx) do
    %__MODULE__{ui_scanner: Scanner.new(), intelligent_ui_enabled?: IntelligentUI.enabled?(ctx)}
  end

  @doc """
  Consumes one provider tool-argument delta.

  A publication is returned only when the accumulated JSON prefix establishes
  the tool envelope, target API, internal connect, exact conversation and one
  plain-text content block. Raw `end_turn` deltas never publish a draft.
  """
  @spec consume(t(), term(), map()) :: {t(), action()}
  def consume(state, delta, scope)

  def consume(%__MODULE__{} = state, delta, scope) when is_map(scope) do
    with {:ok, key, name, fragment} <- normalize_delta(delta),
         true <- Map.has_key?(state.calls, key) or map_size(state.calls) < @max_tool_calls,
         {:ok, call} <- append_fragment(Map.get(state.calls, key), name, fragment) do
      state = %{state | calls: Map.put(state.calls, key, call)}

      try do
        maybe_publish(state, key, scope, fragment)
      rescue
        e ->
          Logger.warning(
            "SendMessageDraftStream.consume UI projection rescued #{inspect(e.__struct__)}: #{Exception.message(e)}"
          )

          {state, :noop}
      end
    else
      _ -> {state, :noop}
    end
  end

  def consume(%__MODULE__{} = state, _delta, _scope), do: {state, :noop}

  @doc """
  Whether the completed response is exactly one eligible source-bound send.

  This is the handoff guard used to keep a streamed participant draft alive
  until that tool has executed. Message authority still belongs to the normal
  provider call and Conversation owner.
  """
  @spec exact_source_send?([term()], map() | nil, term()) :: boolean()
  def exact_source_send?([call], scope, :clean) when is_map(call) and is_map(scope) do
    exact_canonical_send?(call, scope)
  end

  def exact_source_send?(_calls, _scope, _phase), do: false

  @doc false
  def publish_terminal_reply(
        [%{name: @target, args: params, terminal_reply: binding}],
        %{terminal_decision_outcome: outcome, visible_reply_phase: :clean} = ctx
      )
      when is_map(binding) and outcome in ["done", "blocked"] do
    if is_map(ctx[:proactive_implicit_notify]) do
      :ok
    else
      scope = ctx[:visible_reply_scope]
      args = %{"tool" => @target, "params" => params}

      with true <- is_map(scope),
           {:ok, text} <- source_text(args, scope),
           :ok <- SalixAgent.VisibleReply.authorize(ctx.agent_id, scope) do
        {display_text, ui} = project_terminal_text_and_ui(text, ctx)

        SalixAgent.VisibleReply.publish_delta(
          ctx.agent_id,
          ctx.session_id,
          scope,
          display_text,
          nil,
          ui
        )
      else
        _ -> :ok
      end
    end
  end

  def publish_terminal_reply(_calls, _ctx), do: :ok

  defp exact_canonical_send?(call, scope) do
    with {:ok, args} <- send_arguments(text(value(call, "name")), value(call, "args")),
         {:ok, _text} <- source_text(args, scope) do
      true
    else
      _ -> false
    end
  end

  defp maybe_publish(%{published_call: nil} = state, key, scope, _fragment) do
    candidates =
      state.calls
      |> Enum.flat_map(fn {candidate_key, call} ->
        case projected_text(call, scope) do
          {:ok, text} -> [{candidate_key, text}]
          :pending -> []
        end
      end)

    case candidates do
      [{^key, text}] -> publish(state, key, text)
      [_single_other] -> {state, :noop}
      _ -> {state, :noop}
    end
  end

  defp maybe_publish(%{published_call: key} = state, key, scope, fragment) do
    call = Map.fetch!(state.calls, key)

    if skip_throttled_ui_decode?(state, call, fragment) do
      {state, :noop}
    else
      case projected_text(call, scope) do
        {:ok, text} -> publish(state, key, text)
        :pending -> {state, :noop}
      end
    end
  end

  defp maybe_publish(state, _key, _scope, _fragment), do: {state, :noop}

  # Avoid O(N^2) full JSON decoding on intermediate 64B UI chunks while inside
  # the 50ms compile throttle window, unless outer JSON is complete or the newly
  # arrived tail could close `</UI>` (including JSON-escaped or whitespace-padded forms).
  defp skip_throttled_ui_decode?(_state, %{scan_stack: [], scan_mode: :outside}, _fragment),
    do: false

  defp skip_throttled_ui_decode?(
         %{published_ui: ui, ui_closed?: false, last_ui_compile_ms: last_ms},
         %{arguments: args},
         fragment
       )
       when is_map(ui) and is_integer(last_ms) and is_binary(args) and is_binary(fragment) do
    now_ms = SystemsClock.monotonic_time(:millisecond)

    if now_ms - last_ms < @ui_compile_throttle_ms do
      frag_len = byte_size(fragment)
      args_len = byte_size(args)
      window_len = min(args_len, frag_len + 32)
      tail = binary_part(args, args_len - window_len, window_len)
      not String.contains?(tail, ["/UI", "\\/", "\\u00", "UI>"])
    else
      false
    end
  end

  defp skip_throttled_ui_decode?(_state, _call, _fragment), do: false

  defp project_terminal_text_and_ui(raw_text, ctx) do
    if IntelligentUI.enabled?(ctx) do
      try do
        case Scanner.extract_single(raw_text) do
          :none ->
            {raw_text, nil}

          {:ok, prefix, ui_src, suffix} ->
            display_text = combine_display_text(prefix, suffix)

            case Compiler.compile(ui_src) do
              {:ok, cir} -> {display_text, cir}
              _error -> {display_text, nil}
            end

          {:error, :unclosed_ui} ->
            {Scanner.strip_ui_blocks(raw_text), nil}

          {:error, :multiple_ui} ->
            {Scanner.strip_ui_blocks(raw_text), nil}
        end
      rescue
        e ->
          Logger.warning(
            "SendMessageDraftStream.project_terminal_text_and_ui rescued #{inspect(e.__struct__)}: #{Exception.message(e)}"
          )

          {"", nil}
      end
    else
      {raw_text, nil}
    end
  end

  defp publish(state, key, raw_text) do
    enabled? =
      case state.intelligent_ui_enabled? do
        v when is_boolean(v) -> v
        nil -> IntelligentUI.enabled?()
      end

    if not enabled? do
      if state.published_text == raw_text do
        {state, :noop}
      else
        {%{state | published_call: key, published_text: raw_text}, {:publish, raw_text}}
      end
    else
      scanner = Scanner.advance(state.ui_scanner || Scanner.new(), raw_text, false)
      state = %{state | ui_scanner: scanner}

      case Scanner.slice_state(scanner, raw_text) do
        :none ->
          if state.published_text == raw_text do
            {state, :noop}
          else
            {%{state | published_call: key, published_text: raw_text}, {:publish, raw_text}}
          end

        {:ok, prefix, ui_src, suffix, closed?} ->
          safe_suffix =
            if closed? do
              case Scanner.safe_suffix(suffix) do
                {:ok, s} -> s
                {:multiple, clean} -> clean
              end
            else
              suffix
            end

          publish_with_inline_ui(state, key, prefix, ui_src, safe_suffix, closed?)
      end
    end
  end

  defp publish_with_inline_ui(state, key, prefix, ui_src, suffix, closed?) do
    display_text = combine_display_text(prefix, suffix)
    ui_len = byte_size(ui_src)
    now_ms = SystemsClock.monotonic_time(:millisecond)

    # Bypass 50ms throttle ONLY on initial UI frame or actual `</UI>` close (P1-1)
    should_compile? =
      state.published_ui == nil or
        (closed? and not state.ui_closed?) or
        (ui_len > state.last_ui_len and
           (state.last_ui_compile_ms == nil or
              now_ms - state.last_ui_compile_ms >= @ui_compile_throttle_ms))

    {next_ui, next_compile_ms, next_ui_len, next_closed?} =
      if should_compile? do
        compile_res =
          if closed? do
            Compiler.compile(ui_src)
          else
            Compiler.compile_stream_checked(ui_src)
          end

        case compile_res do
          {:ok, cir} ->
            {cir, now_ms, ui_len, closed?}

          _error ->
            cond do
              is_map(state.published_ui) ->
                # Preserve last valid frame rather than regressing to an empty placeholder
                # or publishing an invalid closed frame.
                {state.published_ui, now_ms, ui_len, state.ui_closed?}

              closed? ->
                # Closed frame failed strict compilation and no prior frame exists: do not publish UI.
                {nil, now_ms, ui_len, false}

              true ->
                {:ok, placeholder} = Compiler.compile_stream(ui_src)
                {placeholder, now_ms, ui_len, false}
            end
        end
      else
        {state.published_ui, state.last_ui_compile_ms, state.last_ui_len, state.ui_closed?}
      end

    text_changed? = display_text != state.published_text
    ui_changed? = next_ui != state.published_ui

    next_state = %{
      state
      | published_call: key,
        published_text: display_text,
        published_ui: next_ui,
        ui_closed?: next_closed?,
        last_ui_compile_ms: next_compile_ms,
        last_ui_len: next_ui_len
    }

    cond do
      (text_changed? or ui_changed?) and is_map(next_ui) ->
        {next_state, {:publish, display_text, next_ui}}

      text_changed? and display_text != "" ->
        {next_state, {:publish, display_text}}

      true ->
        {next_state, :noop}
    end
  end

  defp combine_display_text(prefix, suffix) do
    p = String.trim_trailing(prefix)
    s = String.trim_leading(suffix)

    cond do
      p == "" -> s
      s == "" -> p
      true -> p <> "\n" <> s
    end
  end

  defp projected_text(%{name: name, disabled?: false, scan_error?: false} = call, scope) do
    with {:ok, decoded} <- decode_json_prefix(call),
         {:ok, args} <- send_arguments(name, decoded) do
      source_text(args, scope)
    else
      _ -> :pending
    end
  end

  defp projected_text(_call, _scope), do: :pending

  defp send_arguments(@dispatcher, args) when is_map(args), do: {:ok, args}
  defp send_arguments(_name, _args), do: :error

  defp source_text(args, scope) do
    with @target <- text(value(args, "tool")),
         params when is_map(params) <- value(args, "params"),
         @connect_id <- text(value(params, "connect_id")),
         conversation_id when is_binary(conversation_id) <- value(params, "conversation_id"),
         true <- conversation_id == value(scope, "conversation_id"),
         {:ok, text} <- plain_text_content(value(params, "content")),
         true <- text != "" do
      {:ok, text}
    else
      _ -> :pending
    end
  end

  defp plain_text_content([block]) when is_map(block) do
    case {text(value(block, "type")), value(block, "text")} do
      {"text", text} when is_binary(text) -> {:ok, text}
      _ -> :error
    end
  end

  defp plain_text_content(_content), do: :error

  defp normalize_delta(delta) when is_map(delta) do
    fragment = value(delta, "fragment")
    name = present(value(delta, "name"))
    id = present(value(delta, "id"))
    index = value(delta, "index")

    key =
      cond do
        is_integer(index) and index >= 0 -> {:index, index}
        is_binary(id) -> {:id, id}
        true -> :default
      end

    if is_binary(fragment), do: {:ok, key, name, fragment}, else: :error
  end

  defp normalize_delta(_delta), do: :error

  defp append_fragment(nil, name, fragment) do
    append_fragment(
      %{
        name: name,
        arguments: "",
        disabled?: false,
        scan_offset: 0,
        scan_stack: [],
        scan_mode: :outside,
        scan_error?: false
      },
      name,
      fragment
    )
  end

  defp append_fragment(%{disabled?: true} = call, _name, _fragment), do: {:ok, call}

  defp append_fragment(call, name, fragment) do
    with {:ok, call} <- merge_name(call, name),
         arguments <- call.arguments <> fragment,
         true <- byte_size(arguments) <= @max_arguments_bytes do
      if call.scan_error? do
        {:ok, %{call | arguments: arguments}}
      else
        case scan_json(arguments, call.scan_offset, call.scan_stack, call.scan_mode) do
          {:ok, stack, mode} ->
            {:ok,
             %{
               call
               | arguments: arguments,
                 scan_offset: byte_size(arguments),
                 scan_stack: stack,
                 scan_mode: mode
             }}

          :error ->
            {:ok, %{call | arguments: arguments, scan_error?: true}}
        end
      end
    else
      _ -> {:ok, %{call | disabled?: true}}
    end
  end

  defp merge_name(%{name: nil} = call, name), do: {:ok, %{call | name: name}}
  defp merge_name(call, nil), do: {:ok, call}
  defp merge_name(%{name: name} = call, name), do: {:ok, call}
  defp merge_name(_call, _name), do: :error

  # Complete only the lexical JSON prefix that the provider has already sent,
  # reusing the incremental scanner cursor stored on `call` (O(N) total).
  defp decode_json_prefix(%{arguments: arguments, scan_stack: stack, scan_mode: mode}) do
    with true <- byte_size(arguments) <= @max_arguments_bytes,
         {:ok, completed} <- complete_from_cursor(arguments, stack, mode),
         {:ok, decoded} <- Jason.decode(completed),
         true <- is_map(decoded) do
      {:ok, decoded}
    else
      _ -> :error
    end
  end

  defp complete_from_cursor(arguments, stack, :outside) do
    {:ok, arguments <> List.to_string(stack)}
  end

  defp complete_from_cursor(arguments, stack, {:string, :plain, _escape_start}) do
    {:ok, arguments <> "\"" <> List.to_string(stack)}
  end

  defp complete_from_cursor(arguments, stack, {:string, _incomplete_escape, escape_start}) do
    prefix = binary_part(arguments, 0, escape_start)
    {:ok, prefix <> "\"" <> List.to_string(stack)}
  end

  defp scan_json(binary, offset, stack, mode) when offset == byte_size(binary),
    do: {:ok, stack, mode}

  defp scan_json(binary, offset, stack, :outside) do
    byte = :binary.at(binary, offset)

    case byte do
      ?{ -> scan_json(binary, offset + 1, [?} | stack], :outside)
      ?[ -> scan_json(binary, offset + 1, [?] | stack], :outside)
      ?} -> close_container(binary, offset, stack, ?})
      ?] -> close_container(binary, offset, stack, ?])
      ?" -> scan_json(binary, offset + 1, stack, {:string, :plain, offset})
      _ -> scan_json(binary, offset + 1, stack, :outside)
    end
  end

  defp scan_json(binary, offset, stack, {:string, :plain, _escape_start} = mode) do
    byte = :binary.at(binary, offset)

    cond do
      byte == ?" -> scan_json(binary, offset + 1, stack, :outside)
      byte == ?\\ -> scan_json(binary, offset + 1, stack, {:string, :escape, offset})
      byte < 0x20 -> :error
      true -> scan_json(binary, offset + 1, stack, mode)
    end
  end

  defp scan_json(binary, offset, stack, {:string, :escape, escape_start}) do
    case :binary.at(binary, offset) do
      ?u ->
        scan_json(binary, offset + 1, stack, {:string, {:unicode, 0}, escape_start})

      byte when byte in [?", ?\\, ?/, ?b, ?f, ?n, ?r, ?t] ->
        scan_json(binary, offset + 1, stack, {:string, :plain, offset + 1})

      _ ->
        :error
    end
  end

  defp scan_json(binary, offset, stack, {:string, {:unicode, count}, escape_start}) do
    if hex?(:binary.at(binary, offset)) do
      if count == 3,
        do: scan_json(binary, offset + 1, stack, {:string, :plain, offset + 1}),
        else: scan_json(binary, offset + 1, stack, {:string, {:unicode, count + 1}, escape_start})
    else
      :error
    end
  end

  defp close_container(binary, offset, [expected | stack], expected),
    do: scan_json(binary, offset + 1, stack, :outside)

  defp close_container(_binary, _offset, _stack, _actual), do: :error

  defp hex?(byte), do: byte in ?0..?9 or byte in ?a..?f or byte in ?A..?F

  defp value(map, key) when is_map(map) do
    Map.get(map, key) || atom_value(map, key)
  end

  defp value(_map, _key), do: nil

  defp atom_value(map, key) do
    Map.get(map, String.to_existing_atom(key))
  rescue
    ArgumentError -> nil
  end

  defp present(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      value -> value
    end
  end

  defp present(_value), do: nil
  defp text(value) when is_binary(value), do: String.trim(value)
  defp text(_value), do: ""
end
