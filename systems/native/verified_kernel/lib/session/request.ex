defmodule SalixVerifiedKernel.Session.Request do
  @moduledoc false

  alias SalixVerifiedKernel.Session.{
    Attachments,
    Data,
    Effect,
    Json,
    Presentation,
    RequestPage
  }

  alias SalixVerifiedKernel.Session.Query.{
    Compaction,
    Materialize,
    Provenance,
    Reply,
    Round
  }

  @interaction_tools [
    "question.request",
    "permission.request",
    "location.request",
    "oauth.request_authorization"
  ]

  def summary(content) do
    %{role: "summary", content: content, system_part: "static_prompt"}
  end

  def cat(parts) when is_list(parts) do
    parts
    |> Enum.map(fn part ->
      bytes = Data.string_chars!(part)
      if not is_binary(bytes), do: Effect.fail(:badarg)
      bytes
    end)
    |> IO.iodata_to_binary()
  end

  def json(value) do
    case Json.encode(value) do
      bytes when is_binary(bytes) -> bytes
      nil -> Effect.fail(:badarg)
    end
  end

  def conversation_header(message) do
    origin = Round.value_of(message, "trusted_origin")

    with true <- is_map(origin) and Map.get(origin, "show_conversation") === true,
         true <- Map.get(origin, "provider") == "internal",
         conversation when is_binary(conversation) <- Map.get(origin, "conversation_id"),
         content when is_binary(content) <- Round.value_of(message, "content") do
      header = "[conversation " <> conversation <> "] "

      if Data.contains_bytes?(content, header) do
        message
      else
        key = if Map.has_key?(message, :content), do: :content, else: "content"
        Map.put(message, key, header <> content)
      end
    else
      _ -> message
    end
  end

  def annotate(message) when not is_map(message), do: message

  def annotate(message) do
    if Provenance.text(Round.value_of(message, "role")) == "user" do
      conversation_header(message)
    else
      message
    end
  end

  def model_messages(nil), do: []

  def model_messages(delta) do
    delta
    |> Data.fetch(:messages)
    |> Data.as_list()
    |> Enum.map(fn payload ->
      payload = Data.stringify(payload)

      Data.present(%{
        role: "runtime",
        kind: "runtime_message",
        runtime_message_id: Map.get(payload, "runtime_message_id"),
        type: Data.default(Map.get(payload, "runtime_message_type"), Map.get(payload, "type")),
        summary: Map.get(payload, "summary"),
        content_kind: Map.get(payload, "content_kind"),
        content: Data.default(Map.get(payload, "content"), Map.get(payload, "summary")),
        source_refs: Data.default(Map.get(payload, "source_refs"), %{})
      })
    end)
  end

  def prepend(messages, prompt) do
    messages = Data.as_list(messages)
    if is_binary(prompt) and prompt != "", do: [summary(prompt) | messages], else: messages
  end

  def platform_reminder(disclosure) do
    tools = Data.as_list(Data.get_in_map(disclosure, "tools"))

    available =
      tools
      |> Enum.map(&Data.get_in_map(&1, "name"))
      |> Enum.filter(&(&1 in @interaction_tools))

    question =
      if "question.request" in available do
        " When a question needs selectable answers in the current Telegram chat, call question.request with choices to send native inline buttons. These buttons are available now even if an earlier answer said otherwise; use help for the current parameters if needed. question.request requires locale even when an older successful call omitted it: include locale=zh-CN for Chinese dialogue or locale=en for English dialogue."
      else
        ""
      end

    location =
      if "location.request" in available do
        " location.request requires an explicit locale too. For city-level information such as weather, ask for the city with question.request or a text reply instead of requesting precise coordinates unnecessarily. location.request offers native Telegram location sharing and an optional exact-prompt city reply. Sending that prompt does not mean coordinates were obtained."
      else
        ""
      end

    cat([
      "Current-source interaction tools: ",
      json(available),
      ". This list overrides older tool descriptions and earlier assistant claims about availability.",
      question,
      location,
      " For Telegram native interactions, infer locale from the current dialogue and pass it explicitly: zh-CN for Chinese or en for English. Do not use the Telegram client's language or translate the user's option text.  Never claim an unavailable popup, button, location or authorization request was sent. If the needed interaction is unavailable, ask a plain-text question through the current source reply path (for location, ask for a city). Telegram native question delivery ends the activation; the user's later response is a new input, not a running tool to poll."
    ])
  end

  def context(state) do
    messages =
      Data.as_list(Compaction.context_prefix(state)) ++
        Data.as_list(Compaction.request_live_messages(state))

    messages
    |> Presentation.sanitize_context()
    |> Data.as_list()
    |> Enum.map(fn message -> RequestPage.fit(&annotate/1, message) |> annotate() end)
  end

  def selects?({:runtime_message_id, id}, message) when is_map(message) do
    value = Map.get(message, "runtime_message_id")
    selected = if Data.truthy?(value), do: value, else: Map.get(message, :runtime_message_id)
    selected === id
  end

  def selects?({:tool_ids, ids}, message) when is_list(ids) and is_map(message) do
    Attachments.field(message, "role") == "tool" and Attachments.field(message, "id") in ids
  end

  def selects?(_selector, _message), do: false

  def context_where(state, selector) do
    messages =
      Data.as_list(Compaction.context_prefix(state)) ++
        Data.as_list(Compaction.request_live_messages(state))

    messages
    |> Enum.filter(&selects?(selector, &1))
    |> Presentation.sanitize_context()
    |> Data.as_list()
    |> Enum.map(fn message -> RequestPage.fit(&annotate/1, message) |> annotate() end)
    |> Enum.filter(&selects?(selector, &1))
  end

  def input_text(state, source_id) do
    floor =
      Data.maximum(
        Data.default(Round.value_of(state, "compacted_through"), 0),
        Data.default(Round.value_of(state, "last_ack_message_id"), 0)
      )

    messages = Data.as_list(Data.field(state, :messages))

    message =
      Materialize.find_first(
        fn message ->
          if Round.value_of(message, "role") != "user" or
               Round.value_of(message, "no_wake") === true or
               Round.value_of(message, "do_not_send_to_llm") === true or
               Round.value_of(message, "source_message_id") !== source_id do
            false
          else
            Data.greater?(Data.default(Round.value_of(message, "id"), 0), floor)
          end
        end,
        messages
      )

    Round.value_of(message, "content")
  end

  def build(_state, {ctx, delta, prompt}) do
    delta = delta |> model_messages() |> Data.as_list() |> Presentation.sanitize_context()
    Data.as_list(prepend(Data.as_list(ctx) ++ Data.as_list(delta), prompt))
  end

  def build(_state, _args), do: Effect.fail(:function_clause)

  def prefetch(state) do
    watermark = Data.default(Round.value_of(state, "last_ack_message_id"), 0)

    stored =
      case Round.value_of(state, "messages") do
        messages when is_list(messages) -> messages
        _ -> []
      end

    fresh =
      Enum.filter(stored, fn message ->
        id = Attachments.field(message, "id")
        not is_integer(watermark) or (is_integer(id) and id > watermark)
      end)

    Attachments.prefetch(fresh, watermark)
  end

  def dispatch(state, args, prefetched \\ [], static_router_prompt \\ nil)

  def dispatch(state, {delta, protocol, cfg, tools, mode}, prefetched, static_router_prompt) do
    {_, prompt} = Reply.prompt_snapshot(state, nil)

    messages =
      case build(state, {context(state), delta, prompt}) do
        [%{role: "summary", system_part: "static_prompt", content: ^prompt} = head | rest]
        when is_binary(prompt) and prompt == static_router_prompt ->
          [Map.put(head, :static_router_instructions, true) | rest]

        messages ->
          messages
      end

    watermark = Data.default(Round.value_of(state, "last_ack_message_id"), 0)
    messages = Attachments.inline(messages, watermark, true, prefetched)

    cond do
      protocol === :neutral ->
        messages

      not is_binary(protocol) ->
        Effect.fail(:badarg)

      true ->
        {:neutral_provider_request, protocol, cfg, messages, Data.as_list(tools), mode}
    end
  end

  def dispatch(_state, _args, _prefetched, _prompt), do: Effect.fail(:function_clause)

  def part(_state, {:attachment_source, message}), do: Attachments.source(message)

  def part(_state, {:inline_attachments, messages, watermark, enabled}) when is_list(messages) do
    Attachments.inline(messages, watermark, enabled !== false)
  end

  def part(_state, {:prepend, messages, prompt}), do: prepend(messages, prompt)
  def part(_state, {:model_messages, delta}), do: model_messages(delta)
  def part(_state, {:annotate_message, message}), do: annotate(message)

  def part(_state, {:annotate_messages, messages}) do
    if is_list(messages), do: Enum.map(messages, &annotate/1), else: messages
  end

  def part(_state, {:platform_reminder, disclosure}), do: platform_reminder(disclosure)
  def part(_state, _args), do: Effect.fail(:function_clause)

  def table do
    [
      {"provider_request_part", &part/2},
      {"provider_dispatch", fn state, args -> dispatch(state, args) end},
      {"provider_request_input_text", &input_text/2},
      {"provider_context", fn state, _args -> context(state) end},
      {"provider_context_where", &context_where/2}
    ]
  end
end
