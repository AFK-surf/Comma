defmodule SalixVerifiedKernel.Session.HandoverPolicy do
  @moduledoc false

  @cold_from 50_000
  @default_threshold 1_000_000

  def reason_name(:manual), do: "manual"
  def reason_name(:clear), do: "manual_clear"
  def reason_name(:overflow), do: "context_overflow"
  def reason_name(:window), do: "context_limit"
  def reason_name(:context_cap), do: "context_cap"
  def reason_name(:switch), do: "model_or_profile_switch"
  def reason_name(:cold_cache), do: "cold_cache"
  def reason_name(:external), do: "external_runtime"

  def automatic_reason?(reason), do: reason in [:window, :context_cap, :switch, :cold_cache]

  def cold_from, do: @cold_from
  def default_threshold, do: @default_threshold

  def threshold(facts), do: Map.get(facts, :threshold) || @default_threshold

  def priced_above?(facts) do
    case Map.get(facts, :cost) do
      nil -> false
      cost -> threshold(facts) <= cost
    end
  end

  def in_generation(state) do
    case Map.get(state, :last) do
      %{generation: gen} = call -> if gen == state.generation, do: call, else: nil
      _ -> nil
    end
  end

  def expired?(facts, call) do
    case Map.get(facts, :ttl_ms) do
      nil ->
        false

      ttl ->
        touch = Map.get(facts, :touch_ms) || 0
        max(call.at_ms, touch) + ttl < facts.now_ms
    end
  end

  def marginal_worth(facts) do
    case Map.get(facts, :evictable_tokens) do
      nil ->
        nil

      evictable ->
        case {Map.get(facts, :keep_cost_micros), Map.get(facts, :handover_cost_micros)} do
          {keep_cost, handover_cost} when not is_nil(keep_cost) and not is_nil(handover_cost) ->
            min_tok = Map.get(facts, :marginal_min_tokens) || @cold_from
            savings = max(keep_cost - handover_cost, 0)
            min_tok <= evictable and threshold(facts) <= savings

          _ ->
            false
        end
    end
  end

  def cold_worth?(facts, tokens) do
    case Map.get(facts, :override) do
      choice when is_boolean(choice) ->
        choice

      nil ->
        cond do
          not Map.get(facts, :enabled, true) ->
            false

          threshold(facts) == 0 ->
            true

          true ->
            case marginal_worth(facts) do
              w when is_boolean(w) -> w
              nil -> @cold_from <= tokens or priced_above?(facts)
            end
        end
    end
  end

  def cold?(facts, call), do: expired?(facts, call) and cold_worth?(facts, call.tokens)

  def differs?(recorded, current) when not is_nil(recorded) and not is_nil(current),
    do: current != recorded

  def differs?(_recorded, _current), do: false

  def switched?(facts, call) do
    @cold_from <= call.tokens and
      (differs?(call.profile, Map.get(facts, :profile)) or
         differs?(call.model, Map.get(facts, :model)) or
         differs?(call.protocol, Map.get(facts, :protocol)))
  end

  def over_window?(facts, call), do: facts.window * 9 < call.tokens * 10

  def over_cap?(facts, call) do
    case Map.get(facts, :cap) do
      nil -> false
      cap -> cap < call.tokens
    end
  end

  def automatic(facts, call) do
    cond do
      over_window?(facts, call) -> :window
      over_cap?(facts, call) -> :context_cap
      switched?(facts, call) -> :switch
      cold?(facts, call) -> :cold_cache
      true -> nil
    end
  end

  def trigger(state, facts) do
    case Map.get(facts, :manual) do
      :afresh ->
        :manual

      :clear ->
        :clear

      nil ->
        if Map.get(state, :overflow, false) do
          :overflow
        else
          case in_generation(state) do
            nil -> nil
            call -> automatic(facts, call)
          end
        end
    end
  end
end
