defmodule BridgeForTeamsWeb.ScheduleDeliveries do
  @moduledoc """
  Counts the deliveries of schedule occurrences that an Agent's Router
  sessions recorded, all sessions together. Each session dedupes a delivery
  by its source, `schedule:<id>:<run_at>`.
  """

  alias SalixAgent.InternalSessionStore.PGCodec

  @doc "The deliveries `agent_id`'s sessions recorded of the occurrences `fired` (schedule maps)."
  @spec count(String.t(), [map()]) :: non_neg_integer()
  def count(agent_id, fired) when is_binary(agent_id) and is_list(fired) do
    sources = for s <- fired, do: "schedule:#{s["id"]}:#{s["run_at"]}"

    %{rows: rows} =
      SalixStore.Repo.query!(
        "SELECT dedupe_key FROM salix_session_input_dedupe WHERE agent_id = $1",
        [agent_id]
      )

    Enum.count(rows, fn [key] ->
      decoded = inspect(PGCodec.decode(key))
      Enum.any?(sources, &String.contains?(decoded, &1))
    end)
  end
end
