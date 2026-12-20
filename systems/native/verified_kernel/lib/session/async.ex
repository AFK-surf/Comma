defmodule SalixVerifiedKernel.Session.Async do
  @moduledoc false

  alias SalixVerifiedKernel.Session.{Data, Progress}

  @spec resolve_result(map(), term()) :: {:ok, term()} | {:archived, term()} | :not_found
  def resolve_result(state, ref) do
    calls = Data.default(Data.field(state, :async_tool_calls), %{})
    results = Data.default(Data.field(state, :async_results), [])
    live = Data.get_in_map!(calls, ref)

    if Data.truthy?(live) do
      {:ok, live}
    else
      refs = Data.default(Data.field(state, :async_result_refs), %{})
      seq = Data.get_in_map!(refs, ref)

      if Data.truthy?(seq) do
        found =
          Data.enum_find(results, fn cand -> Data.numeric_eq?(Data.access!(cand, "seq"), seq) end)

        if found === nil, do: {:archived, seq}, else: {:ok, found}
      else
        by_ref =
          Data.enum_find(results, fn cand ->
            Data.numeric_eq?(Data.access!(cand, "result_ref"), ref)
          end)

        if Data.truthy?(by_ref) do
          {:ok, by_ref}
        else
          by_id =
            Data.enum_find(results, fn cand ->
              Data.numeric_eq?(Data.access!(cand, "tool_call_id"), ref)
            end)

          if Data.truthy?(by_id), do: {:ok, by_id}, else: :not_found
        end
      end
    end
  end

  @spec existing_terminal?(map(), term()) :: boolean()
  def existing_terminal?(state, id) do
    if not is_binary(id) or id == "" do
      false
    else
      case resolve_result(state, id) do
        {:ok, record} -> Progress.terminal?(record)
        {:archived, _} -> true
        _ -> false
      end
    end
  end

  @spec capability_due_at(term()) :: term()
  def capability_due_at(record) when is_map(record) do
    cond do
      Map.get(record, "completion_mode") !== "external_callback" or
          Map.get(record, "capability_sync_failed") === true ->
        nil

      is_integer(Map.get(record, "capability_retry_at_ms")) ->
        Map.get(record, "capability_retry_at_ms")

      Progress.terminal?(record) ->
        Data.default(Map.get(record, "completed_at"), 1)

      is_integer(Map.get(record, "capability_deadline_ms")) ->
        Map.get(record, "capability_deadline_ms")

      true ->
        1
    end
  end

  def capability_due_at(_record), do: nil

  @spec capability_sync(map(), map()) :: map()
  def capability_sync(state, event) do
    id = Map.get(event, "tool_call_id")
    calls = Data.default(Data.field(state, :async_tool_calls), %{})
    record = Data.get_in_map!(calls, id)

    cond do
      not is_map(record) or
          (Map.get(record, "completion_mode") !== "external_callback" and
             Map.get(event, "completion_mode") !== "external_callback") ->
        state

      Map.get(event, "settled") === true and Progress.terminal?(record) ->
        Data.write!(state, async_tool_calls: Data.remove(calls, id))

      true ->
        patch =
          Data.select(event, [
            "completion_mode",
            "capability_request_id",
            "capability_deadline_ms",
            "capability_retry_at_ms",
            "capability_sync_failed",
            "capability_error_since_ms"
          ])

        merged = Data.merge(record, patch)
        Data.write!(state, async_tool_calls: Data.put(calls, id, merged))
    end
  end

  @spec async_start(map(), map()) :: map()
  def async_start(state, event) do
    id = Map.get(event, "tool_call_id")

    if existing_terminal?(state, id) do
      state
    else
      selected =
        Data.select(event, [
          "tool_call_id",
          "tool_name",
          "input",
          "status",
          "completion_mode",
          "completion_owner",
          "started_at",
          "auto_wait_seconds",
          "visible_reply_origin",
          "terminal_reply",
          "capability_request_id",
          "capability_deadline_ms",
          "capability_retry_at_ms",
          "capability_sync_failed",
          "capability_error_since_ms",
          "trusted_origin",
          "trusted_origins",
          "trusted_origin_source_message_ids"
        ])

      record = Map.put(selected, "status", Data.default(Map.get(event, "status"), "running"))
      calls = Data.default(Data.field(state, :async_tool_calls), %{})
      Data.write!(state, async_tool_calls: Data.put(calls, id, record))
    end
  end

  @spec business_output(term(), term()) :: term()
  def business_output(content, output) do
    if output === nil or Data.numeric_eq?(output, content), do: content, else: {content, output}
  end

  @spec latest_round(term()) :: term()
  def latest_round(messages) do
    found =
      messages
      |> Data.wrap()
      |> Enum.reverse()
      |> Enum.find(fn message ->
        is_map(message) and
          Data.default(Map.get(message, :role), Map.get(message, "role")) === "assistant"
      end)

    case found do
      nil -> nil
      message -> Data.default(Map.get(message, :id), Map.get(message, "id"))
    end
  end

  @spec note_result(map(), term(), term(), term(), term(), term(), term()) :: map()
  def note_result(state, tool, input, status, error_class, message, content) do
    if not is_binary(tool) or tool in ["wait_for", "tool_call.get_result"] or
         status in ["async_running", "running"] do
      state
    else
      outcome = if status === "error", do: "failed", else: status
      eff_input = if status === "guidance", do: nil, else: input
      hash = Data.fingerprint({tool, eff_input, outcome, error_class, message, content})
      previous = Data.field(state, :repeated_tool_result_streak)
      round = latest_round(Data.field(state, :messages))
      old_count = if is_map(previous), do: Map.get(previous, "count"), else: nil

      repeats? =
        is_map(previous) and Map.get(previous, "fingerprint") === hash and
          is_integer(old_count) and old_count > 0

      count =
        cond do
          not repeats? -> 1
          is_integer(round) and Map.get(previous, "round") === round -> old_count
          true -> Data.add(old_count, 1)
        end

      Data.write!(state,
        repeated_tool_result_streak: %{
          "fingerprint" => hash,
          "tool_name" => tool,
          "count" => count,
          "round" => round
        }
      )
    end
  end

  @spec note_async_result(map(), map(), map(), binary()) :: map()
  def note_async_result(state, existing, event, status) do
    raw_result = Data.event(event, "result")
    result = if is_map(raw_result), do: raw_result, else: %{}
    tool = Data.event(existing, "tool_name")
    input = Data.event(existing, "input")
    error_class = Data.event(event, "error_class")
    message = Data.event(event, "error_message")
    content = Data.event(result, "content")
    output = Data.event(result, "output")

    note_result(
      state,
      tool,
      input,
      status,
      error_class,
      message,
      business_output(content, output)
    )
  end

  @spec async_terminal(map(), map(), binary()) :: map()
  def async_terminal(state, event, status) do
    id = Map.get(event, "tool_call_id")
    calls = Data.default(Data.field(state, :async_tool_calls), %{})
    existing = Data.get_in_map!(calls, id)

    if existing === nil or Progress.terminal?(existing) do
      state
    else
      overlay =
        Data.select(event, [
          "result",
          "error",
          "error_class",
          "error_message",
          "diagnostic_visibility",
          "public_summary",
          "visible_reply_origin",
          "duration_ms",
          "completed_at",
          "cancelled_at",
          "cancel_reason"
        ])

      record0 =
        existing
        |> Data.merge(overlay)
        |> Map.put("status", status)
        |> Map.put("kind", "async_result")
        |> Map.put("tool_call_id", id)

      seq = Data.add(Data.default(Data.field(state, :last_seq), 0), 1)
      record = Map.put(record0, "seq", seq)
      results = Data.append(Data.default(Data.field(state, :async_results), []), [record])
      refs = Data.put(Data.default(Data.field(state, :async_result_refs), %{}), id, seq)

      next_calls =
        if Map.get(existing, "completion_mode") === "external_callback" do
          updated =
            record
            |> Map.put("capability_retry_at_ms", Map.get(record, "completed_at"))
            |> Map.put("capability_sync_failed", false)

          Data.put(calls, id, updated)
        else
          Data.remove(calls, id)
        end

      next =
        Data.write!(state,
          async_tool_calls: next_calls,
          async_results: results,
          async_result_refs: refs,
          last_seq: seq
        )

      note_async_result(next, existing, event, status)
    end
  end
end
