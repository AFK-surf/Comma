defmodule SalixVerifiedKernel.Session.Queue do
  @moduledoc false

  alias SalixVerifiedKernel.Session.{Data, Effect, Json, Metadata, Ops}

  @spec queue_keys(map(), term(), term()) :: [term()]
  def queue_keys(event, payload, kind) do
    common = [
      Data.event(event, "dedupe_key"),
      Data.event(event, "source_message_id"),
      Data.event(payload, "source_message_id")
    ]

    all =
      if kind === "runtime_message" do
        common ++ [Data.event(payload, "runtime_message_id")]
      else
        common
      end

    Data.uniq(Enum.reject(all, &Data.missing?/1))
  end

  @spec validate_queue(term(), map()) :: :ok
  def validate_queue(kind, event) do
    if kind !== "user_message" and kind !== "runtime_message" do
      Metadata.argument_error("queue_append kind must be user_message or runtime_message")
    end

    payload = Data.stringify(Data.default(Data.event(event, "payload"), %{}))
    keys = queue_keys(event, payload, kind)

    if keys == [] do
      if kind === "user_message" do
        Metadata.argument_error(
          "user_message queue item requires source_message_id or dedupe_key"
        )
      else
        Metadata.argument_error(
          "runtime_message queue item requires runtime_message_id or dedupe_key"
        )
      end
    end

    if kind === "user_message" do
      role = Data.default(Data.event(payload, "role"), "user")

      if role !== "user" and role !== "summary" do
        Metadata.argument_error("user_message queue item role must be user or summary")
      end

      if role === "summary" and Data.event(event, "wake") !== false do
        Metadata.argument_error("summary user_message queue item must use wake=false")
      end
    end

    :ok
  end

  @spec queue_item_id(term()) :: integer()
  def queue_item_id(item) do
    binary = Data.access!(item, "queue_id")
    atom = Data.access!(item, :queue_id)
    Data.integer_value(Data.default(binary, atom))
  end

  @spec normalize_queue(term()) :: [map()]
  def normalize_queue(value) when is_list(value) do
    if improper_list?(value) do
      Effect.fail(:enum_filter_tail, [])
    else
      value
      |> Enum.filter(&is_map/1)
      |> Enum.map(&Data.shallow_stringify/1)
      |> Enum.filter(&(queue_item_id(&1) > 0))
      |> Enum.sort_by(&queue_item_id/1, &Data.at_most?/2)
    end
  end

  def normalize_queue(_value), do: []

  defp improper_list?([]), do: false
  defp improper_list?([_ | rest]), do: improper_list?(rest)
  defp improper_list?(_tail), do: true

  @spec queue_append(map(), map()) :: map()
  def queue_append(state, event) do
    if not Map.has_key?(event, "kind"), do: Effect.fail(:function_clause, [])
    raw_kind = Map.get(event, "kind")
    validate_queue(raw_kind, event)
    kind = Data.event(event, "kind")
    payload = Data.stringify(Data.default(Data.event(event, "payload"), %{}))
    keys = queue_keys(event, payload, raw_kind)
    key = Data.default(Data.event(event, "dedupe_key"), List.first(keys))
    dedupe = Data.field(state, :input_dedupe)

    if Data.dedupe_hit?(dedupe, keys) do
      state
    else
      id = Data.default(Data.field(state, :next_queue_id), 1)
      wake = Data.event(event, "wake") !== false
      item0 = %{"queue_id" => id, "wake" => wake, "payload" => payload}
      item1 = Data.nonnil_put(item0, "kind", kind)
      item2 = Data.nonnil_put(item1, "dedupe_key", key)
      item = Data.nonnil_put(item2, "created_at", Data.event(event, "created_at"))
      queue = normalize_queue(Data.field(state, :input_queue)) ++ [item]
      next = Data.maximum(Data.default(Data.field(state, :next_queue_id), 1), Data.add(id, 1))
      next_dedupe = Data.add_dedupe(dedupe, keys)

      activity =
        Data.default(Data.event(event, "created_at"), Data.field(state, :last_activity_at))

      Data.write!(state,
        input_queue: queue,
        next_queue_id: next,
        input_dedupe: next_dedupe,
        last_activity_at: Ops.metadata_seconds(activity)
      )
    end
  end

  @spec collect_refs(term()) :: [binary()]
  def collect_refs(value) when is_map(value) do
    direct =
      if Map.has_key?(value, "result_ref"),
        do: Map.get(value, "result_ref"),
        else: Map.get(value, :result_ref)

    initial = if is_binary(direct) and direct != "", do: [direct], else: []

    Data.enum_fold(value, initial, fn acc, {_k, item} ->
      acc ++ collect_refs(item)
    end)
  end

  def collect_refs(value) when is_list(value) do
    Data.enum_fold(value, [], fn acc, item -> acc ++ collect_refs(item) end)
  end

  def collect_refs(_value), do: []

  @spec may_hold_ref?(binary()) :: boolean()
  def may_hold_ref?(bytes) when is_binary(bytes) do
    json_container?(bytes) and
      (Data.contains_bytes?(bytes, "result_ref") or Data.contains_bytes?(bytes, "\\u"))
  end

  defp json_container?(<<b, rest::binary>>) when b in [?\s, ?\t, ?\r, ?\n],
    do: json_container?(rest)

  defp json_container?(<<?{, _::binary>>), do: true
  defp json_container?(<<?[, _::binary>>), do: true
  defp json_container?(_), do: false

  defp may_protect?(_bytes, nil), do: true

  defp may_protect?(bytes, %MapSet{} = candidates) do
    MapSet.size(candidates) > 0 and
      (Data.contains_bytes?(bytes, "\\u") or has_candidate?(bytes, candidates))
  end

  defp has_candidate?(bytes, candidates) do
    size = byte_size(bytes)

    :binary.matches(bytes, "trf1_")
    |> Enum.any?(fn {pos, _len} ->
      (pos + 24 <= size and MapSet.member?(candidates, binary_part(bytes, pos, 24))) or
        (pos + 25 <= size and MapSet.member?(candidates, binary_part(bytes, pos, 25)))
    end)
  end

  defp content_key?(key), do: key === :content or key === "content"

  defp other_refs(value) when is_map(value) do
    if Enum.any?(:maps.to_list(value), fn {k, v} ->
         (is_map(v) or is_list(v)) and not content_key?(k)
       end) do
      collect_refs(:maps.filter(fn k, _v -> not content_key?(k) end, value))
    else
      direct =
        if Map.has_key?(value, "result_ref"),
          do: Map.get(value, "result_ref"),
          else: Map.get(value, :result_ref)

      if is_binary(direct) and direct != "", do: [direct], else: []
    end
  end

  @spec refs_in_message(term(), MapSet.t() | nil) :: [binary()]
  def refs_in_message(value, candidates \\ nil) do
    if not is_map(value) do
      []
    else
      content = Data.default(Map.get(value, :content), Map.get(value, "content"))
      refs = other_refs(value)

      more =
        case content do
          bytes when is_binary(bytes) ->
            if not may_protect?(bytes, candidates) or not may_hold_ref?(bytes) do
              []
            else
              case candidates do
                %MapSet{} ->
                  case Json.result_refs(bytes) do
                    {:ok, found} -> found
                    {:error, :syntax} -> []
                    {:error, :resource_bound} -> Effect.fail(:invalid_observation, [])
                  end

                nil ->
                  case Json.decode_result(bytes) do
                    {:ok, decoded} -> collect_refs(decoded)
                    {:error, :syntax} -> []
                    {:error, :resource_bound} -> Effect.fail(:invalid_observation, [])
                  end
              end
            end

          container when is_map(container) or is_list(container) ->
            collect_refs(container)

          _ ->
            []
        end

      refs ++ more
    end
  end

  @spec valid_id?(term(), binary()) :: boolean()
  def valid_id?(value, kind), do: Data.valid_id?(value, kind)

  @spec record_ref(term()) :: term()
  def record_ref(record) do
    if not is_map(record), do: Effect.fail(:function_clause, [])
    ref = Data.alias_val(record, "result_ref", :result_ref)

    if is_binary(ref) and ref != "" do
      ref
    else
      Data.alias_val(record, "tool_call_id", :tool_call_id)
    end
  end

  defp erase_refs(remaining, refs) do
    Enum.reduce(refs, remaining, fn
      ref, set when is_binary(ref) -> MapSet.delete(set, ref)
      _other, set -> set
    end)
  end

  defp protected_candidates(state, candidates) do
    queue = Data.default(Data.field(state, :input_queue), [])

    remaining =
      Data.enum_fold(queue, candidates, fn rem_set, item ->
        payload = Data.default(Data.event(item, "payload"), %{})
        id = Data.alias_val(payload, "tool_call_id", "source_tool_call_id")
        erase_refs(rem_set, [id | refs_in_message(payload)])
      end)

    wait = Data.field(state, :wait)

    remaining =
      if is_map(wait) do
        ids =
          Data.aliases(wait, ["tool_call_ids", :tool_call_ids, "tool_call_id", :tool_call_id])

        erase_refs(remaining, Data.wrap(ids))
      else
        remaining
      end

    messages = Data.default(Data.field(state, :messages), [])

    remaining =
      if MapSet.size(remaining) == 0 do
        remaining
      else
        Data.enum_until(messages, remaining, fn rem_set, message ->
          calls = Data.default(Data.access!(message, :tool_calls), [])

          rem_set =
            Data.enum_fold(calls, rem_set, fn inner_set, call ->
              erase_refs(inner_set, [Data.alias_val(call, "id", :id)])
            end)

          rem_set =
            if MapSet.size(rem_set) == 0 do
              rem_set
            else
              erase_refs(rem_set, refs_in_message(message, rem_set))
            end

          {MapSet.size(rem_set) > 0, rem_set}
        end)
      end

    # Every stored record is still validated as without candidates.
    _ = Data.enum_map(Data.default(Data.field(state, :async_results), []), &record_ref/1)

    remaining =
      case Data.field(state, :summary) do
        summary when is_binary(summary) ->
          Enum.reduce(remaining, remaining, fn ref, set ->
            if Data.contains_bytes?(summary, ref), do: MapSet.delete(set, ref), else: set
          end)

        _ ->
          remaining
      end

    Enum.reduce(candidates, [], fn ref, found ->
      if MapSet.member?(remaining, ref), do: found, else: [ref | found]
    end)
  end

  @spec protected_refs(map(), MapSet.t() | nil) :: [term()]
  def protected_refs(state, candidates \\ nil) do
    case candidates do
      %MapSet{} ->
        protected_candidates(state, candidates)

      nil ->
        queue = Data.default(Data.field(state, :input_queue), [])

        queue_ids =
          Data.enum_fold(queue, [], fn acc, item ->
            payload = Data.default(Data.event(item, "payload"), %{})
            id = Data.alias_val(payload, "tool_call_id", "source_tool_call_id")
            if is_binary(id), do: [id | acc], else: acc
          end)

        wait = Data.field(state, :wait)

        wait_ids =
          if is_map(wait) do
            ids =
              Data.aliases(wait, ["tool_call_ids", :tool_call_ids, "tool_call_id", :tool_call_id])

            ids |> Data.wrap() |> Enum.filter(&is_binary/1)
          else
            []
          end

        messages = Data.default(Data.field(state, :messages), [])

        window_ids =
          Data.enum_fold(messages, [], fn acc, message ->
            calls = Data.default(Data.access!(message, :tool_calls), [])

            Data.enum_fold(calls, acc, fn ids, call ->
              id = Data.alias_val(call, "id", :id)
              if is_binary(id), do: [id | ids], else: ids
            end)
          end)

        queued_refs =
          Data.enum_fold(queue, [], fn acc, item ->
            payload = Data.default(Data.event(item, "payload"), %{})
            Enum.reverse(refs_in_message(payload)) ++ acc
          end)

        message_refs =
          Data.enum_fold(messages, [], fn acc, item ->
            Enum.reverse(refs_in_message(item)) ++ acc
          end)

        known_keys =
          state
          |> Data.field(:async_result_refs)
          |> Data.default(%{})
          |> Data.entries()
          |> Enum.map(&elem(&1, 0))

        record_refs =
          Data.enum_map(Data.default(Data.field(state, :async_results), []), &record_ref/1)

        known = Data.uniq(Enum.filter(known_keys ++ record_refs, &valid_id?(&1, "trf1")))
        summary = Data.field(state, :summary)

        summary_refs =
          case summary do
            bytes when is_binary(bytes) ->
              Enum.filter(known, fn
                needle when is_binary(needle) -> Data.contains_bytes?(bytes, needle)
                _ -> false
              end)

            _ ->
              []
          end

        Data.uniq(
          Enum.reverse(queue_ids) ++
            wait_ids ++
            Enum.reverse(window_ids) ++
            Enum.reverse(queued_refs) ++
            Enum.reverse(message_refs) ++
            summary_refs
        )
    end
  end

  @spec prune_result_refs(map()) :: map()
  def prune_result_refs(state) do
    refs = Data.default(Data.field(state, :async_result_refs), %{})
    items = Data.entries(refs)

    if items == [] do
      state
    else
      compacted = Data.default(Data.field(state, :compacted_seq), 0)
      droppable = Enum.filter(items, fn {_k, seq} -> not Data.greater?(seq, compacted) end)

      candidates =
        if Enum.all?(droppable, fn {k, _seq} -> valid_id?(k, "trf1") end) do
          Enum.reduce(droppable, MapSet.new(), fn
            {raw, _seq}, acc when is_binary(raw) -> MapSet.put(acc, raw)
            _other, acc -> acc
          end)
        else
          nil
        end

      protected_ids = protected_refs(state, candidates)

      protected_set =
        Enum.reduce(protected_ids, MapSet.new(), fn
          raw, acc when is_binary(raw) -> MapSet.put(acc, raw)
          _other, acc -> acc
        end)

      kept =
        Enum.filter(items, fn {k, seq} ->
          cond do
            Data.greater?(seq, compacted) -> true
            is_binary(k) -> MapSet.member?(protected_set, k)
            true -> Enum.any?(protected_ids, &(&1 === k))
          end
        end)

      Data.write!(state, async_result_refs: Map.new(kept))
    end
  end

  @spec queue_ack(map(), map()) :: map()
  def queue_ack(state, event) do
    ack =
      Data.maximum(
        Data.default(Data.field(state, :queue_ack_id), 0),
        Data.default(Data.event(event, "queue_ack_id"), 0)
      )

    queue = normalize_queue(Data.field(state, :input_queue))
    kept = Enum.filter(queue, fn item -> Data.greater?(queue_item_id(item), ack) end)

    state
    |> Data.write!(queue_ack_id: ack, input_queue: kept)
    |> prune_result_refs()
  end

  @spec queue_consume(map(), map()) :: map()
  def queue_consume(state, event) do
    id = Data.get_in_map!(event, "queue_id")
    queue = normalize_queue(Data.field(state, :input_queue))
    kept = Enum.filter(queue, fn item -> not Data.numeric_eq?(queue_item_id(item), id) end)

    state
    |> Data.write!(input_queue: kept)
    |> prune_result_refs()
  end
end
