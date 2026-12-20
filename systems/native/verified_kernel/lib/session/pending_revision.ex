defmodule SalixVerifiedKernel.Session.PendingRevision do
  @moduledoc false

  alias SalixVerifiedKernel.Session.{BatchExecution, Data, Effect, StorageDelta}

  def pack(cursor) do
    {:session_pending_revision, cursor.baseline, cursor.working, cursor.revision, cursor.events,
     cursor.hwm, cursor.dedupe_added}
  end

  def unpack({:session_pending_revision, baseline, working, etag, events, hwm, dedupe_added})
      when is_list(events) and is_list(dedupe_added) do
    %{
      baseline: baseline,
      working: working,
      revision: etag,
      events: events,
      hwm: hwm,
      dedupe_added: dedupe_added
    }
  end

  def unpack(_), do: nil

  def hwm_events(hwm) when is_integer(hwm) and hwm >= 0 do
    [%{"type" => "bump_hwm", "hwm" => hwm}]
  end

  def hwm_events(_hwm), do: []

  def merge_hwm(nil, right), do: right
  def merge_hwm(left, nil), do: left
  def merge_hwm(left, right), do: Data.maximum(left, right)

  def accept(cursor, {working, {:done}}), do: {pack(%{cursor | working: working}), {:done}}

  def accept(cursor, {batch, response}) when not is_nil(batch),
    do: {{:session_delta_batch, pack(cursor), batch}, response}

  def accept(_cursor, {nil, response}), do: {nil, response}

  def capture_delta(cursor, before_state, after_state, event, result) do
    case Effect.run([], fn -> StorageDelta.capture_dedupe(before_state, after_state, event) end) do
      {:ok, added} ->
        accept(%{cursor | dedupe_added: cursor.dedupe_added ++ added}, result)

      {:raised, reason} ->
        {nil, {:raised, reason}}

      _ ->
        {nil, {:raised, {:invalid_observation, []}}}
    end
  end

  def accept_captured(cursor, before_state, event, {after_state, {:done}} = result)
      when not is_nil(after_state),
      do: capture_delta(cursor, before_state, after_state, event, result)

  def accept_captured(
        cursor,
        before_state,
        event,
        {{:session_batch_next, after_state, _}, {:next}} = result
      ),
      do: capture_delta(cursor, before_state, after_state, event, result)

  def accept_captured(cursor, before_state, event, {batch, {:observe, _} = response})
      when not is_nil(batch),
      do: {{:session_delta_observe, pack(cursor), before_state, event, batch}, response}

  def accept_captured(cursor, _before_state, _event, result), do: accept(cursor, result)

  def write(cursor, events, hwm) do
    case Effect.run([], fn -> merge_hwm(cursor.hwm, hwm) end) do
      {:ok, merged} ->
        updated = %{cursor | events: cursor.events ++ events, hwm: merged}
        accept(updated, BatchExecution.next(cursor.working, events ++ hwm_events(hwm)))

      {:raised, reason} ->
        {nil, {:raised, reason}}

      _ ->
        {nil, {:raised, {:invalid_observation, []}}}
    end
  end

  def resident(current, operation, args) do
    case {operation, current} do
      {:init, state} when not is_nil(state) ->
        {pack(%{
           baseline: state,
           working: state,
           revision: args,
           events: [],
           hwm: nil,
           dedupe_added: []
         }), {:done}}

      {:run,
       {:session_delta_batch, saved, {:session_batch_next, before_state, [event | _]} = batch}} ->
        case unpack(saved) do
          nil ->
            {nil, {:raised, {:invalid_observation, []}}}

          cursor ->
            accept_captured(
              cursor,
              before_state,
              event,
              BatchExecution.resident(batch, operation, args)
            )
        end

      {:resume, {:session_delta_observe, saved, before_state, event, batch}} ->
        case unpack(saved) do
          nil ->
            {nil, {:raised, {:invalid_observation, []}}}

          cursor ->
            accept_captured(
              cursor,
              before_state,
              event,
              BatchExecution.resident(batch, operation, args)
            )
        end

      {_, saved} when not is_nil(saved) ->
        case unpack(saved) do
          nil ->
            {nil, {:raised, {:invalid_observation, []}}}

          cursor ->
            case {operation, args} do
              {:write, {events, hwm}} when is_list(events) ->
                write(cursor, events, hwm)

              {:working, _} ->
                {cursor.working, {:done}}

              {:baseline, _} ->
                {cursor.baseline, {:baseline, cursor.revision}}

              {:metadata, _} ->
                {saved, {:metadata, cursor.events, cursor.hwm}}

              _ ->
                {nil, {:raised, {:invalid_observation, []}}}
            end
        end

      _ ->
        {nil, {:raised, {:invalid_observation, []}}}
    end
  end
end
