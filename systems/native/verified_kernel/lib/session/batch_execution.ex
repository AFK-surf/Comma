defmodule SalixVerifiedKernel.Session.BatchExecution do
  @moduledoc false

  alias SalixVerifiedKernel.Session.Kernel

  def pending(state, events), do: {:session_batch_next, state, events}
  def observing(token, events), do: {:session_batch_observe, token, events}

  def next(state, []), do: {state, {:done}}
  def next(state, events), do: {pending(state, events), {:next}}

  def accept(events, {:done, state}), do: next(state, events)

  def accept(events, {:observe, request, token}),
    do: {observing(token, events), {:observe, request}}

  def accept(_events, result), do: {nil, result}

  def resident(current, operation, args) do
    case {operation, current, args} do
      {:start, state, events} when not is_nil(state) and is_list(events) ->
        next(state, events)

      {:run, {:session_batch_next, state, [event | events]}, observations}
      when is_list(observations) ->
        accept(events, Kernel.run_trusted(state, event, observations))

      {:resume, {:session_batch_observe, token, events}, observation} when is_list(events) ->
        accept(events, Kernel.resume_trusted(token, observation))

      _ ->
        {nil, {:raised, {:invalid_observation, []}}}
    end
  end
end
