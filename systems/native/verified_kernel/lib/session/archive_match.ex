defmodule SalixVerifiedKernel.Session.ArchiveMatch do
  @moduledoc false

  alias SalixVerifiedKernel.Session.{Data, Effect}

  def canonical(record) do
    data = Data.get_in_map(record, :data)
    kind = Data.get_in_map(data, "kind")

    if Data.get_in_map(record, :kind) === "fact" and
         kind in ["runaway_guard_reset", "runaway_unsettled_round"] do
      case Data.get_in_map(data, "event") do
        event when is_map(event) ->
          filtered = Data.remove(event, "activation_key")
          Data.put(record, :data, Data.put(data, "event", filtered))

        _ ->
          record
      end
    else
      record
    end
  end

  def request(landed, window) do
    {:request_batch,
     [
       {:deterministic_etf, landed |> Enum.take(length(window)) |> Enum.map(&canonical/1)},
       {:deterministic_etf, window |> Enum.take(length(landed)) |> Enum.map(&canonical/1)}
     ]}
  end

  def check(_state, {landed, window}) when is_list(landed) and is_list(window) do
    encoded = Effect.observe(request(landed, window))

    case encoded do
      [left, right] when is_binary(left) and is_binary(right) ->
        cond do
          left !== right -> {:error, :segment_divergence}
          length(landed) > length(window) -> {:error, :archive_ahead}
          true -> :ok
        end

      _ ->
        Effect.fail(:invalid_observation)
    end
  end

  def check(_state, _args), do: Effect.fail(:invalid_term)

  def table, do: [{"archive_match_prefix", &check/2}]
end
