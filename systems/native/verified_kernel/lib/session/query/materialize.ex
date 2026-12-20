defmodule SalixVerifiedKernel.Session.Query.Materialize do
  @moduledoc false

  alias SalixVerifiedKernel.Session.{Activity, Data}
  alias SalixVerifiedKernel.Session.Query.State, as: StateQuery

  def find_first(_fun, []), do: nil

  def find_first(fun, [x | rest]) do
    if fun.(x), do: x, else: find_first(fun, rest)
  end

  def any_of(_fun, []), do: false

  def any_of(fun, [x | rest]) do
    if fun.(x), do: true, else: any_of(fun, rest)
  end

  def put_present(target, name, value) do
    if is_nil(value) or value === "", do: target, else: Data.put(target, name, value)
  end

  def accepted_input(item) do
    {Data.get_in_map(item, "queue_id"), Data.get_in_map(item, "kind"),
     Data.get_in_map(item, "dedupe_key"), Data.get_in_map(item, "payload")}
  end

  @carried_runtime_fields [
    "source_message_id",
    "content",
    "source_tool_call_id",
    "wait_id",
    "reason",
    "timeout_seconds",
    "deadline_ms",
    "source",
    "elapsed_ms",
    "overdue_ms",
    "tool_call_id",
    "tool_call_ids",
    "failed_tool_calls",
    "pending_external_callback_tool_calls",
    "failed_llm_call",
    "diagnostic_visibility",
    "public_summary",
    "visible_reply_origin",
    "trusted_origin",
    "trusted_origins",
    "trusted_origin_source_message_ids",
    "source_refs"
  ]

  def runtime_event(session_id, item, payload, next_id) do
    wake? = StateQuery.queue_wake?(item)
    dedupe = Data.access!(item, "dedupe_key")
    read = fn name -> Data.access!(payload, name) end
    created = Data.default(Data.access!(item, "created_at"), read.("created_at"))

    identity =
      read.("runtime_message_id")
      |> Data.default(read.("source_message_id"))
      |> Data.default(dedupe)

    summary = Data.default(read.("summary"), read.("content"))
    carried = Enum.map(@carried_runtime_fields, fn name -> {name, read.(name)} end)

    entries =
      [
        {"type", "runtime_message"},
        {"session_id", session_id},
        {"from_queue", true},
        {"message_id", next_id},
        {"runtime_message_id", identity},
        {"runtime_message_type", read.("type")},
        {"dedupe_key", dedupe},
        {"summary", summary},
        {"accepted_input", accepted_input(item)}
      ] ++
        carried ++
        [
          {"no_wake", not wake?},
          {"created_at", created}
        ]

    entries |> Enum.reject(fn {_k, v} -> is_nil(v) end) |> Map.new()
  end

  def delivery_event(session_id, item, payload, next_id) do
    wake? = StateQuery.queue_wake?(item)
    dedupe = Data.access!(item, "dedupe_key")
    read = fn name -> Data.access!(payload, name) end
    created = Data.default(Data.access!(item, "created_at"), read.("created_at"))

    event = %{
      "type" => "delivery",
      "session_id" => session_id,
      "message_id" => next_id,
      "source_message_id" => Data.default(read.("source_message_id"), dedupe),
      "dedupe_key" => dedupe,
      "role" => Data.default(read.("role"), "user"),
      "content" => read.("content"),
      "accepted_input" => accepted_input(item),
      "trusted_attachment_refs" => read.("trusted_attachment_refs"),
      "trusted_origin" => read.("trusted_origin"),
      "provider_reply_obligation" => read.("provider_reply_obligation"),
      "no_wake" => not wake?,
      "from_queue" => true,
      "created_at" => created
    }

    event
    |> put_present("billing_context", read.("billing_context"))
    |> put_present("delivered_at_ms", read.("delivered_at_ms"))
    |> put_present("input_time", read.("input_time"))
  end

  def queue_item_event(session_id, item, next_id, hwm) do
    payload = Data.stringify(Data.default(Data.access!(item, "payload"), %{}))

    event =
      if Data.access!(item, "kind") === "runtime_message" do
        runtime_event(session_id, item, payload, next_id)
      else
        delivery_event(session_id, item, payload, next_id)
      end

    {event, Data.add(next_id, 1), Data.maximum(hwm, next_id)}
  end

  def materialize_batch(_state, items, limit) do
    selected = StateQuery.take_up_to(items, limit)
    {selected, List.last(selected), []}
  end

  def activation_retry_events(state, materialized) do
    cond do
      materialized != [] ->
        []

      Data.field(state, :status) !== :idle ->
        []

      StateQuery.waiting?(state) ->
        []

      not (StateQuery.failures_exhausted?(state) or Activity.model_notification_parked?(state)) ->
        []

      StateQuery.active_human_source_ids(state) == [] ->
        []

      true ->
        found =
          find_first(
            fn item ->
              StateQuery.human_source_wakeable?(item) and
                Data.access!(item, "activation_retry_consumed") !== true
            end,
            StateQuery.unacked_items(state)
          )

        if is_nil(found) do
          []
        else
          [
            %{
              "type" => "session_event",
              "session_id" => Data.field(state, :session_id),
              "kind" => "provider_activation_retry",
              "event" => %{"queue_id" => SalixVerifiedKernel.Session.Queue.queue_item_id(found)}
            }
          ]
        end
    end
  end

  def materialize_items(session_id, items, initial) do
    Enum.reduce(items, initial, fn item, {events, next_id, hwm, wake?} ->
      {event, next_id, hwm} = queue_item_event(session_id, item, next_id, hwm)
      {[event | events], next_id, hwm, wake? or StateQuery.queue_wake?(item)}
    end)
  end

  def materialize(state, limit) do
    session_id = Data.field(state, :session_id)
    {items, ack_item, consumes} = materialize_batch(state, StateQuery.unacked_items(state), limit)
    initial_next_id = Data.default(Data.field(state, :next_message_id), 1)

    {events, _next_id, hwm, wake?} =
      materialize_items(session_id, items, {[], initial_next_id, 0, false})

    events = Enum.reverse(events)

    ack_events =
      if is_nil(ack_item) do
        []
      else
        [
          %{
            "type" => "queue_ack",
            "session_id" => session_id,
            "queue_ack_id" => SalixVerifiedKernel.Session.Queue.queue_item_id(ack_item)
          }
        ]
      end

    consume_events =
      Enum.map(consumes, fn item ->
        %{
          "type" => "queue_consume",
          "session_id" => session_id,
          "queue_id" => SalixVerifiedKernel.Session.Queue.queue_item_id(item)
        }
      end)

    retries = activation_retry_events(state, events)
    {events ++ ack_events ++ consume_events ++ retries, wake? or retries != [], hwm}
  end
end
