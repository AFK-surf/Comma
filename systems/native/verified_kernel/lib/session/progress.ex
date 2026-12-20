defmodule SalixVerifiedKernel.Session.Progress do
  @moduledoc false

  alias SalixVerifiedKernel.Session.{Data, Effect}

  @spec terminal?(term()) :: boolean()
  def terminal?(record) when is_map(record) do
    Map.get(record, "status") in ["completed", "failed", "cancelled"]
  end

  def terminal?(_record), do: false

  @spec progress_step(map(), map()) :: map()
  def progress_step(state, event) do
    calls = Data.default(Data.field(state, :async_tool_calls), %{})
    id = Map.get(event, "tool_call_id")
    record = Data.get_in_map!(calls, id)

    if terminal?(record) or not is_map(record) do
      state
    else
      progress = Data.default(Map.get(event, "progress"), %{})
      ev_ts = Map.get(event, "updated_at")
      timestamp = if Data.truthy?(ev_ts), do: ev_ts, else: Effect.observe(:time)
      next = record |> Map.put("progress", progress) |> Map.put("updated_at", timestamp)
      Data.write!(state, async_tool_calls: Map.put(calls, id, next))
    end
  end
end
