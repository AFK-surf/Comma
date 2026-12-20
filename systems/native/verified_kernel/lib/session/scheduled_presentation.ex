defmodule SalixVerifiedKernel.Session.ScheduledPresentation do
  @moduledoc false

  alias SalixVerifiedKernel.Session.{Data, Effect, Presentation}
  alias SalixVerifiedKernel.Session.Query.Repair, as: RepairQuery
  alias SalixVerifiedKernel.Session.Query.Reply, as: ReplyQuery
  alias SalixVerifiedKernel.Session.Query.Round, as: RoundQuery

  @absent :not_scheduled_task_failure

  defp set(data, key, item) do
    Data.put(
      data,
      if(is_map(data) and Map.has_key?(data, key), do: key, else: Data.to_existing_atom!(key)),
      item
    )
  end

  defp identity(origin) when is_map(origin) do
    schedule = ReplyQuery.policy_value(origin, "task_schedule")
    conversation = RepairQuery.present_string(ReplyQuery.policy_value(origin, "conversation_id"))

    schedule_id =
      if is_map(schedule),
        do: RepairQuery.present_string(ReplyQuery.policy_value(schedule, "schedule_id")),
        else: nil

    scheduled_for =
      if is_map(schedule), do: ReplyQuery.policy_value(schedule, "scheduled_for"), else: nil

    if ReplyQuery.policy_value(origin, "provider") === "internal" and
         ReplyQuery.policy_value(origin, "conversation_kind") === "agent_task" and
         ReplyQuery.policy_value(origin, "source_actor_type") === "system" and
         is_binary(conversation) and is_binary(schedule_id) and is_integer(scheduled_for) do
      time_bytes = Data.string_chars!(scheduled_for)
      {:ok, conversation, "scheduled-task-safe-failure:" <> schedule_id <> ":" <> time_bytes}
    else
      @absent
    end
  end

  defp identity(_origin), do: @absent

  defp params(call) do
    args = ReplyQuery.policy_value(call, "args")

    if ReplyQuery.policy_value(call, "name") === "call" and is_map(args) do
      Data.default(ReplyQuery.policy_value(args, "params"), %{})
    else
      Data.default(args, %{})
    end
  end

  defp call_identity(call) when is_map(call) do
    Data.default(
      RepairQuery.present_string(ReplyQuery.policy_value(params(call), "request_id")),
      RepairQuery.present_string(ReplyQuery.policy_value(call, "id"))
    )
  end

  defp call_identity(_call), do: nil

  defp make_call(origin, call, restricted) do
    case identity(origin) do
      {:ok, conversation, request_id} ->
        call =
          Data.default(call, %{
            id: RepairQuery.scheduled_call_id_for(request_id),
            name: "call",
            args: %{"tool" => "im_api.internal.send_message"}
          })

        summary =
          "This scheduled run could not be completed because a required integration was unavailable. " <>
            "The result was recorded only in this Task; the Router must handle any requested external reporting."

        base_params = %{
          "connect_id" => "internal",
          "conversation_id" => conversation,
          "content" => [%{"type" => "text", "text" => summary}],
          "request_id" => request_id
        }

        final_params =
          if Data.truthy?(restricted),
            do: Map.put(base_params, "delivery_filter", %{"participant_ids" => []}),
            else: base_params

        args = ReplyQuery.policy_value(call, "args")

        updated_call =
          if ReplyQuery.policy_value(call, "name") === "call" and is_map(args) do
            set(call, "args", set(args, "params", final_params))
          else
            set(call, "args", final_params)
          end

        {:ok, updated_call}

      _ ->
        @absent
    end
  end

  defp make_calls(origins, restricted) do
    Enum.reduce(origins, [], fn origin, calls ->
      case make_call(origin, nil, restricted) do
        {:ok, call} ->
          id = call_identity(call)
          if Enum.any?(calls, &(call_identity(&1) === id)), do: calls, else: calls ++ [call]

        _ ->
          calls
      end
    end)
  end

  defp origins(context) do
    raw_many = ReplyQuery.policy_value(context, "trusted_origins")
    many = if is_list(raw_many), do: Data.wrap(raw_many), else: []
    one = ReplyQuery.policy_value(context, "trusted_origin")
    if is_map(one), do: Data.uniq(many ++ [one]), else: many
  end

  defp sanitize_call(call, context, restricted) do
    cond do
      not is_map(call) or not is_map(context) or
          not Presentation.required?(ReplyQuery.policy_value(context, "visible_reply_phase")) ->
        @absent

      ReplyQuery.target_tool(call) !== "im_api.internal.send_message" ->
        @absent

      true ->
        found =
          Enum.reduce(origins(context), nil, fn
            _origin, acc when acc !== nil ->
              acc

            origin, nil ->
              case identity(origin) do
                {:ok, _, request_id} ->
                  if request_id === call_identity(call), do: origin, else: nil

                _ ->
                  nil
              end
          end)

        case identity(found) do
          {:ok, conversation, _} ->
            if ReplyQuery.policy_value(params(call), "conversation_id") === conversation do
              make_call(found, call, restricted)
            else
              @absent
            end

          _ ->
            @absent
        end
    end
  end

  defp sanitize_calls([], _context, _restricted), do: @absent

  defp sanitize_calls(calls, context, restricted) do
    sanitized =
      calls
      |> Enum.map(&sanitize_call(&1, context, restricted))
      |> Enum.flat_map(fn
        {:ok, call} -> [call]
        _ -> []
      end)

    if length(sanitized) != length(calls) do
      @absent
    else
      ids = Enum.map(sanitized, &call_identity/1)

      if Enum.all?(ids, &is_binary/1) and length(Data.uniq(ids)) == length(ids) do
        {:ok, sanitized}
      else
        @absent
      end
    end
  end

  defp retry_calls([call], origins_list, restricted) when is_map(call) do
    if ReplyQuery.target_tool(call) !== "im_api.internal.send_message" do
      @absent
    else
      conversation =
        RepairQuery.present_string(ReplyQuery.policy_value(params(call), "conversation_id"))

      if not is_binary(conversation) do
        @absent
      else
        matching =
          Enum.filter(origins_list, fn origin ->
            case identity(origin) do
              {:ok, target, _} -> target === conversation
              _ -> false
            end
          end)

        calls = make_calls(matching, restricted)
        if calls == [], do: @absent, else: {:ok, calls}
      end
    end
  end

  defp retry_calls(_calls, _origins, _restricted), do: @absent

  def policy({:call, origin, call, restricted}), do: make_call(origin, call, restricted)
  def policy({:sanitize, call, context, restricted}), do: sanitize_call(call, context, restricted)

  def policy({:sanitize_calls, calls, context, restricted}),
    do: sanitize_calls(Data.as_list(calls), context, restricted)

  def policy({:call_id?, id}), do: RepairQuery.scheduled_call_id?(id)

  def policy({:mark_result, result}) do
    outcome =
      cond do
        RepairQuery.pending_result?(result) -> "scheduled_task_failure_pending"
        RepairQuery.failure_result?(result) -> "scheduled_task_failure_failed"
        true -> "contained_scheduled_task_failure"
      end

    set(result, "repair_outcome", outcome)
  end

  def policy(_), do: Effect.fail(:function_clause)

  defp response_plan(state, {kind, calls, terminal, sources, restricted}) do
    if not Presentation.required?(ReplyQuery.phase(state)) do
      :keep
    else
      origins_list = Data.as_list(RoundQuery.current_turn_trusted_origins(state, sources))

      if origins_list == [] do
        :keep
      else
        scheduled = make_calls(origins_list, restricted)

        cond do
          scheduled != [] and
              (kind === :final or (kind === :assistant and Data.truthy?(terminal))) ->
            {:replace_calls, scheduled}

          kind === :assistant ->
            case retry_calls(Data.as_list(calls), origins_list, restricted) do
              {:ok, replaced} -> {:replace_calls, replaced}
              _ -> :keep
            end

          true ->
            :keep
        end
      end
    end
  end

  defp response_plan(_state, _args), do: Effect.fail(:function_clause)

  def table do
    [
      {"scheduled_presentation", fn _, args -> policy(args) end},
      {"prepare_response", &response_plan/2}
    ]
  end
end
