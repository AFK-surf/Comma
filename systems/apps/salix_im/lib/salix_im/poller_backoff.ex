defmodule SalixIM.PollerBackoff do
  @moduledoc false

  @max_shift 10

  @doc """
  Equal-jitter exponential backoff in milliseconds, bounded by `max_ms`.

  For `attempt >= 1` and `base_ms > 0`:

      raw = min(base_ms * 2^min(attempt, 10), max_ms)
      delay ∈ [div(raw, 2), raw]

  Uses `SystemsRuntime.Proc.uniform/1` so simulation and deterministic tests stay
  reproducible while production pods desynchronize retries after a DB pool burst.
  """
  @spec delay_ms(pos_integer(), non_neg_integer(), non_neg_integer()) :: non_neg_integer()
  def delay_ms(_attempt, base_ms, max_ms) when base_ms <= 0 or max_ms <= 0, do: 0

  def delay_ms(attempt, base_ms, max_ms)
      when is_integer(attempt) and attempt >= 1 and is_integer(base_ms) and is_integer(max_ms) do
    raw = min(base_ms * Bitwise.bsl(1, min(attempt, @max_shift)), max_ms)
    floor_ms = div(raw, 2)
    span = raw - floor_ms

    if span <= 0 do
      raw
    else
      floor_ms + SystemsRuntime.Proc.uniform(span + 1) - 1
    end
  end
end
