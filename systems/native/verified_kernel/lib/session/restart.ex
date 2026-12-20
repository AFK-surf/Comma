defmodule SalixVerifiedKernel.Session.Restart do
  @moduledoc false

  alias SalixVerifiedKernel.Session.{Data, Effect, Presentation, Progress}
  alias SalixVerifiedKernel.Session.Query.{Repair, Round}

  defp request(name, args, context), do: {:perform, {name, args}, context}
  defp done(result), do: {:return, result}
  defp get_list(ctx, key), do: Data.wrap(Map.get(ctx, key))
  defp add_items(ctx, key, items), do: Map.put(ctx, key, get_list(ctx, key) ++ items)

  defp direct?(record) do
    Round.value_of(record, "completion_owner") in ["direct_poll", :direct_poll]
  end

  defp callback?(record) do
    Round.value_of(record, "completion_mode") in ["external_callback", :external_callback]
  end

  defp call_id(record) do
    Data.default(Map.get(record, "tool_call_id"), Map.get(record, :tool_call_id))
  end

  defp restart_result(id, name) do
    %{
      id: id,
      name: name,
      content: "tool call did not complete (recovered after interruption)",
      error: true,
      status: "error",
      error_class: "runtime_restarted",
      error_message: "tool call did not complete (recovered after interruption)",
      diagnostic_visibility: "model_only",
      events: []
    }
  end

  defp failure_reason(record) do
    if callback?(record), do: "capability_request_inactive", else: "runtime_restarted"
  end

  defp fail_running(ctx, record) do
    base = restart_result(call_id(record), Map.get(record, "tool_name"))

    result =
      if callback?(record) do
        message = "external capability request expired or is no longer pending"

        base
        |> Map.put(:error_class, failure_reason(record))
        |> Map.put(:error_message, message)
        |> Map.put(:content, message)
      else
        base
      end

    ctx = add_items(ctx, "failed", [record])
    ctx = if direct?(record), do: ctx, else: add_items(ctx, "policy_results", [result])

    request(
      "encode_failed",
      {record, result, direct?(record)},
      Map.put(ctx, "phase", "failed_encoded")
    )
  end

  defp queue_event(sid, identity, payload, now) do
    %{
      "type" => "queue_append",
      "session_id" => sid,
      "kind" => "runtime_message",
      "wake" => true,
      "dedupe_key" => identity,
      "created_at" => now,
      "payload" => Map.put(payload, "runtime_message_id", identity)
    }
  end

  defp join_ids(values) do
    values
    |> Enum.map(fn value ->
      raw = Data.string_chars!(value)
      if not is_binary(raw), do: Effect.fail(:badarg)
      raw
    end)
    |> Enum.join(",")
  end

  defp inherit(payload, sources) do
    ids =
      sources
      |> Enum.flat_map(&Data.wrap(Round.value_of(&1, "trusted_origin_source_message_ids")))
      |> Round.normalize_ids()

    origins =
      sources
      |> Enum.flat_map(fn source ->
        case Round.value_of(source, "trusted_origins") do
          [_ | _] = list -> Enum.filter(list, &is_map/1)
          _ -> Enum.filter(Data.wrap(Round.value_of(source, "trusted_origin")), &is_map/1)
        end
      end)
      |> Data.uniq()

    if ids == [] or origins == [] do
      payload
    else
      origin =
        sources
        |> Enum.reverse()
        |> Enum.map(&Round.value_of(&1, "trusted_origin"))
        |> Enum.find(&Data.truthy?/1)

      payload =
        payload
        |> Map.put("trusted_origins", origins)
        |> Map.put("trusted_origin_source_message_ids", ids)

      if is_map(origin), do: Map.put(payload, "trusted_origin", origin), else: payload
    end
  end

  defp final_plan(state, ctx) do
    sid = Data.field(state, :session_id)
    if not is_binary(sid), do: Effect.fail(:badarg)
    active = Data.field(state, :status) === :active
    idle = %{"type" => "status", "session_id" => sid, "status" => "idle"}
    now = div(Data.integer_value(Effect.observe(:time)), 1000)
    missing = get_list(ctx, "missing_events") ++ get_list(ctx, "external_events")
    repair = missing ++ if(missing != [] and active, do: [idle], else: [])

    restarted = get_list(ctx, "restarted")

    failed_refs =
      Enum.map(restarted, fn call ->
        %{"tool_call_id" => Map.get(call, :id), "reason" => "runtime_restarted"}
      end)

    restarted_ids = join_ids(Enum.map(restarted, &Map.get(&1, :id)))

    missing_notice =
      if restarted == [] do
        []
      else
        [
          queue_event(
            sid,
            "runtime-recovered:missing-tool-results:" <> sid <> ":" <> restarted_ids,
            %{
              "type" => "runtime_recovered",
              "summary" =>
                "agent session recovered after interruption; some tool calls did not complete",
              "content" =>
                "agent session recovered after interruption; listed tool calls were completed with failure results and were not automatically retried",
              "diagnostic_visibility" => "model_only",
              "failed_tool_calls" => failed_refs,
              "source_refs" => %{"failed_tool_calls" => failed_refs}
            },
            now
          )
        ]
      end

    external = get_list(ctx, "external")

    pending_refs =
      Enum.map(external, fn call ->
        %{
          "tool_call_id" => Map.get(call, :id),
          "tool_name" => Map.get(call, :name),
          "reason" => "external_callback_pending"
        }
      end)

    external_ids = external |> Enum.map(&Map.get(&1, :id)) |> Data.sorted() |> join_ids()

    external_notice =
      if not active or external == [] do
        []
      else
        [
          queue_event(
            sid,
            "runtime-recovered:external-callback-missing:" <> sid <> ":" <> external_ids,
            %{
              "type" => "runtime_recovered",
              "summary" =>
                "agent session recovered after restart; external callback tool calls are still pending",
              "content" =>
                "agent session recovered after interruption; listed external callback tool calls are still waiting for external completion",
              "pending_external_callback_tool_calls" => pending_refs,
              "source_refs" => %{"pending_external_callback_tool_calls" => pending_refs}
            },
            now
          )
        ]
      end

    running = Enum.reject(get_list(ctx, "failed"), &direct?/1)
    pending = Enum.reject(get_list(ctx, "pending"), &direct?/1)

    async_events =
      if running == [] and (pending == [] or not active) do
        []
      else
        refs = fn records, reason ->
          Enum.map(records, fn record ->
            %{
              "tool_call_id" => call_id(record),
              "tool_name" => Map.get(record, "tool_name"),
              "reason" =>
                if(reason == "runtime_restarted", do: failure_reason(record), else: reason)
            }
          end)
        end

        failed = refs.(running, "runtime_restarted")
        ext = refs.(pending, "external_callback_pending")

        summary =
          cond do
            running == [] ->
              "agent session recovered after restart; external callback tool calls are still pending"

            pending == [] ->
              "agent session recovered after restart; some async tool calls failed"

            true ->
              "agent session recovered after restart; some async tool calls failed and external callback tool calls are still pending"
          end

        content =
          cond do
            running == [] ->
              "agent session recovered after restart; listed external callback tool calls are still waiting for external completion"

            pending == [] ->
              "agent session recovered after restart; listed async tool calls failed and were not automatically retried"

            true ->
              "agent session recovered after restart; listed async tool calls failed and were not automatically retried; listed external callback tool calls are still waiting for external completion"
          end

        payload = %{
          "type" => "runtime_recovered",
          "summary" => summary,
          "content" => content,
          "failed_tool_calls" => failed,
          "pending_external_callback_tool_calls" => ext,
          "source_refs" => %{
            "failed_tool_calls" => failed,
            "pending_external_callback_tool_calls" => ext
          }
        }

        payload =
          if running == [],
            do: payload,
            else: Map.put(payload, "diagnostic_visibility", "model_only")

        ids = fn records ->
          records |> Enum.map(&call_id/1) |> Enum.reject(&is_nil/1) |> Data.sorted()
        end

        identity =
          "runtime-recovered:async:" <>
            sid <>
            ":failed:" <> join_ids(ids.(running)) <> ":pending:" <> join_ids(ids.(pending))

        if(active and missing == [], do: [idle], else: []) ++
          [queue_event(sid, identity, inherit(payload, running ++ pending), now)]
      end

    scan = Map.get(ctx, "scan")

    llm_events =
      if not active or pending != [] or Data.truthy?(Map.get(scan, "visible_reply_intent?")) or
           Data.wrap(Map.get(scan, "missing_calls")) != [] or
           Enum.reject(Data.wrap(Map.get(scan, "running_async")), &direct?/1) != [] do
        []
      else
        if Map.get(ctx, "recovery") === :resume_stable_input or
             Map.get(scan, "last_message_role") == "tool" do
          [idle]
        else
          last = Data.default(Map.get(scan, "last_message_id"), Map.get(ctx, "next_id"))
          identity = "runtime-recovered:llm:" <> sid <> ":message-" <> join_ids([last])

          [
            idle,
            queue_event(
              sid,
              identity,
              %{
                "type" => "runtime_recovered",
                "summary" => "agent session recovered after an in-flight LLM call failed",
                "content" =>
                  "agent session recovered after restart; the in-flight LLM call failed and was not automatically retried",
                "diagnostic_visibility" => "user_reportable",
                "public_summary" => "The previous response was interrupted. Please try again.",
                "failed_llm_call" => %{"reason" => "runtime_restarted"},
                "source_refs" => %{"failed_llm_call" => %{"reason" => "runtime_restarted"}}
              },
              now
            )
          ]
        end
      end

    recovered_idle =
      if active and
           (Data.truthy?(Map.get(ctx, "agent_recovered")) or
              Data.truthy?(Map.get(ctx, "capability_unavailable"))) and
           not Enum.any?(repair ++ async_events, fn event ->
             Map.get(event, "type") == "status" and Map.get(event, "status") == "idle"
           end) do
        [idle]
      else
        []
      end

    events =
      repair ++
        missing_notice ++
        external_notice ++
        get_list(ctx, "recovered_events") ++
        recovered_idle ++
        get_list(ctx, "failure_events") ++
        get_list(ctx, "capability_events") ++ async_events ++ llm_events

    next_id = Map.get(ctx, "next_id")

    events =
      Presentation.recovered_completion(
        state,
        {events, get_list(ctx, "policy_results"), max(0, Data.integer_value(next_id) - 1)}
      )

    done({events, next_id})
  end

  defp next(state, ctx) do
    cond do
      match?([_ | _], get_list(ctx, "missing")) ->
        [call | rest] = get_list(ctx, "missing")

        request(
          "capability",
          %{
            "tool_call_id" => Map.get(call, :id),
            "tool_name" => Map.get(call, :name),
            "input" => Map.get(call, :args),
            "status" => "running",
            "completion_mode" => "external_callback"
          },
          ctx
          |> Map.put("missing", rest)
          |> Map.put("current", call)
          |> Map.put("phase", "missing_pending")
        )

      match?([_ | _], get_list(ctx, "external_todo")) ->
        [call | rest] = get_list(ctx, "external_todo")

        request(
          "encode_external",
          {call, Map.get(ctx, "next_id"), Map.get(call, "capability_record")},
          ctx |> Map.put("external_todo", rest) |> Map.put("phase", "external_encoded")
        )

      match?([_ | _], get_list(ctx, "running")) ->
        [record | rest] = get_list(ctx, "running")

        next_ctx =
          ctx
          |> Map.put("running", rest)
          |> Map.put("current", record)
          |> Map.put("phase", "running_pending")

        request("capability", record, next_ctx)

      true ->
        final_plan(state, ctx)
    end
  end

  def start(state, {live, recovery}) do
    scan = Repair.repair_scan(state)
    live_list = Data.wrap(live)

    running =
      scan
      |> Map.get("running_async")
      |> Data.wrap()
      |> Enum.filter(fn record -> callback?(record) or call_id(record) not in live_list end)

    ctx = %{
      "scan" => scan,
      "missing" => Map.get(scan, "missing_calls"),
      "running" => running,
      "live" => live,
      "recovery" => recovery,
      "next_id" => Data.default(Data.field(state, :next_message_id), 1),
      "policy_results" => []
    }

    next(state, ctx)
  end

  def start(_state, _args), do: Effect.fail(:function_clause)

  defp resume_capability(state, ctx, observation) do
    current = Map.get(ctx, "current")
    kind = Map.get(observation, "state")
    ctx = add_items(ctx, "capability_events", Data.wrap(Map.get(observation, "events")))

    if kind == "settled" or Progress.terminal?(current) do
      next(state, ctx)
    else
      record = Data.default(Map.get(observation, "record"), current)
      ctx = Map.put(ctx, "current", record)

      cond do
        kind == "unavailable" ->
          next(state, Map.put(ctx, "capability_unavailable", true))

        kind == "pending" ->
          next(state, add_items(ctx, "pending", [record]))

        kind in ["terminal", "unknown"] ->
          result = Presentation.label(Map.get(observation, "result"))
          ctx = Map.put(ctx, "result", result)

          request(
            "encode_recovered",
            {record, result},
            Map.put(ctx, "phase", "recovered_encoded")
          )

        callback?(record) ->
          fail_running(ctx, record)

        true ->
          request("staged_result", record, Map.put(ctx, "phase", "staged"))
      end
    end
  end

  def resume(state, {ctx, observation}) do
    phase = Map.get(ctx, "phase")
    current = Map.get(ctx, "current")

    cond do
      phase == "missing_pending" ->
        if Map.get(observation, "state") == "absent" do
          request("guidance", current, Map.put(ctx, "phase", "guidance"))
        else
          record = Map.get(observation, "record")
          call = Map.put(current, "capability_record", record)

          next_ctx =
            ctx
            |> Map.put("current", call)
            |> Map.put("capability_observation", observation)

          request(
            "encode_external",
            {call, Map.get(ctx, "next_id"), record},
            Map.put(next_ctx, "phase", "missing_capability_encoded")
          )
        end

      phase == "missing_capability_encoded" ->
        next_ctx =
          ctx
          |> add_items("external_events", Data.wrap(observation))
          |> Map.put("next_id", Data.add(Map.get(ctx, "next_id"), 1))

        cap_obs = Map.get(ctx, "capability_observation")
        record = Map.get(cap_obs, "record")
        resume_capability(state, Map.put(next_ctx, "current", record), cap_obs)

      phase == "guidance" ->
        {result, restarted} =
          case observation do
            {:ok, res} ->
              {res, false}

            :not_recoverable ->
              {restart_result(Map.get(current, :id), Map.get(current, :name)), true}

            _ ->
              {nil, false}
          end

        if result === nil, do: Effect.fail(:invalid_observation)
        result = Presentation.label(result)
        next_ctx = add_items(ctx, "policy_results", [result])
        next_ctx = if restarted, do: add_items(next_ctx, "restarted", [current]), else: next_ctx

        request(
          "encode_missing",
          {Map.get(next_ctx, "next_id"), result},
          Map.put(next_ctx, "phase", "missing_encoded")
        )

      phase in ["missing_encoded", "external_encoded"] ->
        key = if phase == "missing_encoded", do: "missing_events", else: "external_events"
        events = if phase == "missing_encoded", do: [observation], else: Data.wrap(observation)

        next_ctx =
          ctx
          |> add_items(key, events)
          |> Map.put("next_id", Data.add(Map.get(ctx, "next_id"), 1))

        next(state, next_ctx)

      phase == "running_pending" ->
        resume_capability(state, ctx, observation)

      phase == "staged" ->
        case observation do
          {:ok, res} ->
            result = Presentation.label(res)
            next_ctx = Map.put(ctx, "result", result)

            request(
              "encode_recovered",
              {current, result},
              Map.put(next_ctx, "phase", "recovered_encoded")
            )

          {:error, :not_found} ->
            fail_running(ctx, current)

          {:error, reason} ->
            done({:error, {:staged_async_result_read_failed, call_id(current), reason}})

          _ ->
            Effect.fail(:invalid_observation)
        end

      phase == "recovered_encoded" ->
        case observation do
          {events, handoff} ->
            if callback?(current) and Data.truthy?(handoff) do
              fail_running(ctx, current)
            else
              next_ctx = add_items(ctx, "recovered_events", Data.wrap(events))

              next_ctx =
                if direct?(current),
                  do: next_ctx,
                  else: Map.put(next_ctx, "agent_recovered", true)

              next_ctx =
                if direct?(current) or Data.truthy?(handoff),
                  do: next_ctx,
                  else: add_items(next_ctx, "policy_results", [Map.get(ctx, "result")])

              next(state, next_ctx)
            end

          _ ->
            Effect.fail(:invalid_observation)
        end

      phase == "failed_encoded" ->
        next(state, add_items(ctx, "failure_events", Data.wrap(observation)))

      true ->
        Effect.fail(:invalid_observation)
    end
  end

  def resume(_state, _args), do: Effect.fail(:function_clause)

  def table do
    [{"restart_plan", &start/2}, {"resume_restart", &resume/2}]
  end
end
