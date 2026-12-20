defmodule SalixVerifiedKernel.Session.TranscriptCore do
  @moduledoc false

  alias SalixVerifiedKernel.Session.{Data, Effect, Inspect, Json, Ops}

  @spec content_bytes(term()) :: integer()
  def content_bytes(nil), do: 0
  def content_bytes(bytes) when is_binary(bytes), do: byte_size(bytes)

  def content_bytes(value) do
    case Json.encode(value) do
      nil -> byte_size(Inspect.render(value, 20, 4096))
      bytes -> byte_size(bytes)
    end
  end

  @spec tool_call_bytes(term()) :: integer()
  def tool_call_bytes([_ | _] = value) do
    case Json.encode(value) do
      nil -> 0
      bytes -> byte_size(bytes)
    end
  end

  def tool_call_bytes(_value), do: 0

  @spec provider_bytes(term()) :: integer()
  def provider_bytes(value) when is_map(value) do
    cond do
      Map.has_key?(value, "items") -> content_bytes(Map.get(value, "items"))
      Map.has_key?(value, :items) -> content_bytes(Map.get(value, :items))
      true -> 0
    end
  end

  def provider_bytes(_value), do: 0

  @spec message_bytes(map()) :: number()
  def message_bytes(message) do
    content = content_bytes(Data.access!(message, :content))
    calls = tool_call_bytes(Data.access!(message, :tool_calls))

    attachments =
      content_bytes(Data.alias_val(message, :trusted_attachment_refs, "trusted_attachment_refs"))

    provider = content_bytes(Data.alias_val(message, :provider_meta, "provider_meta"))

    content
    |> Data.add(calls)
    |> Data.add(attachments)
    |> Data.add(provider)
  end

  @spec recompute_bytes(map()) :: number()
  def recompute_bytes(state) do
    summary = Data.field(state, :summary)

    summary_bytes =
      if Data.truthy?(summary) do
        case Data.string_chars!(summary) do
          bytes when is_binary(bytes) -> byte_size(bytes)
          _ -> Effect.fail(:badarg, [])
        end
      else
        0
      end

    provider = provider_bytes(Data.field(state, :provider_compaction))
    compacted = Data.default(Data.field(state, :compacted_through), 0)
    initial = Data.add(summary_bytes, provider)

    Data.enum_fold(Data.field(state, :messages), initial, fn acc, message ->
      if Data.greater?(Data.default(Data.access!(message, :id), 0), compacted) do
        Data.add(acc, message_bytes(message))
      else
        acc
      end
    end)
  end

  @spec context_bytes(map()) :: number()
  def context_bytes(state) do
    count = Data.field(state, :live_context_bytes)
    if is_integer(count), do: count, else: recompute_bytes(state)
  end

  @spec append_fields(map(), map(), map()) :: map()
  def append_fields(state, event, message) do
    seq = Data.add(Data.default(Data.field(state, :last_seq), 0), 1)
    stamped = Map.put(message, :seq, seq)
    messages = Data.append(Data.field(state, :messages), [stamped])
    context = context_bytes(state)
    added = message_bytes(stamped)
    timestamp = Data.event(event, "created_at")

    activity =
      if Data.truthy?(timestamp), do: timestamp, else: Data.field(state, :last_activity_at)

    Data.write!(state,
      messages: messages,
      last_seq: seq,
      live_context_bytes: Data.add(context, added),
      last_activity_at: Ops.metadata_seconds(activity)
    )
  end

  @spec bump_hwm(map(), term()) :: map()
  def bump_hwm(state, hwm) do
    if is_integer(hwm) and hwm >= 0 do
      next = Data.maximum(Data.default(Data.field(state, :next_message_id), 1), Data.add(hwm, 1))
      Data.write!(state, next_message_id: next)
    else
      state
    end
  end

  @spec bump_hwm_event(map(), map()) :: map()
  def bump_hwm_event(state, event), do: bump_hwm(state, Data.event(event, "hwm"))

  @spec append_message(map(), map(), map()) :: map()
  def append_message(state, event, message) do
    state
    |> append_fields(event, message)
    |> bump_hwm(Data.event(event, "message_id"))
  end

  @spec trace_fields(map(), [binary()]) :: map()
  def trace_fields(event, names) do
    Enum.reduce(names, %{}, fn name, acc ->
      Data.put(acc, Data.to_existing_atom!(name), Data.event(event, name))
    end)
  end

  @spec message_trace(map()) :: map()
  def message_trace(event) do
    trace_fields(event, [
      "execution_timing",
      "model",
      "input_tokens",
      "output_tokens",
      "cache_read_input_tokens",
      "cache_write_input_tokens",
      "request_summary_sequence",
      "request_compacted_through",
      "request_input_through",
      "record_input_through",
      "turn_id",
      "round_id",
      "request_id",
      "trace_id",
      "profile_id",
      "protocol"
    ])
  end

  @spec tool_trace(map()) :: map()
  def tool_trace(event) do
    trace_fields(event, [
      "execution_timing",
      "tool_name",
      "status",
      "duration_ms",
      "input",
      "output",
      "error_class",
      "error_message",
      "guidance_reason",
      "diagnostic_visibility",
      "public_summary",
      "repair_outcome",
      "visible_reply_origin",
      "turn_id",
      "round_id",
      "request_id",
      "trace_id",
      "started_at",
      "completed_at"
    ])
  end

  @spec migration_version(term()) :: integer()
  def migration_version(version) when is_integer(version), do: max(version, 0)

  def migration_version(bytes) when is_binary(bytes) do
    max(Data.integer_value(Data.trim(bytes)), 0)
  end

  def migration_version(_version), do: 0

  @spec provider_states(term()) :: map()
  def provider_states(value) when is_map(value) do
    states = Data.stringify(value)
    legacy = Map.get(states, "runtime_context")

    migrated =
      if not Map.has_key?(states, "migration_notice") and is_map(legacy) and
           Map.has_key?(legacy, "version") do
        states
        |> Data.remove("runtime_context")
        |> Map.put("migration_notice", %{
          "version" => migration_version(Map.get(legacy, "version"))
        })
      else
        states
      end

    migrated
    |> Data.entries()
    |> Enum.filter(fn {_k, v} -> is_map(v) and map_size(v) > 0 end)
    |> Map.new()
  end

  def provider_states(_value), do: %{}

  @spec private_metadata(term()) :: map()
  def private_metadata(value) when is_map(value) do
    normalized = Data.shallow_stringify(value)
    providers = provider_states(Map.get(normalized, "context_provider_states"))
    updated = Map.put(normalized, "context_provider_states", providers)

    updated
    |> Data.entries()
    |> Enum.filter(fn {k, v} ->
      v !== nil and not (k === "context_provider_states" and v === %{})
    end)
    |> Map.new()
  end

  def private_metadata(_value), do: %{}
end
