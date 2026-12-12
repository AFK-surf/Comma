defmodule SalixMeetNative.SessionProtocol do
  @moduledoc false

  alias SalixMeetNative.{Events, Frames, MediaSession, Transport}

  def decode_answer(body) do
    case MediaSession.decode_answer(body) do
      {:ok, answer} -> {:ok, answer}
      :error -> {:error, :undecodable_answer}
    end
  end

  def roster_view(roster),
    do: roster |> Enum.map(&{&1["device"], &1["name"], &1["state"]}) |> Enum.sort()

  def self_status(js) when is_atom(js) do
    case Events.join_state(js) do
      "state" <> _ -> nil
      st -> st
    end
  end

  def self_status(_js), do: nil

  def snippet(body), do: binary_part(body, 0, min(byte_size(body), 200))

  def put_attempt(%{attempt: a} = state, kv), do: %{state | attempt: Enum.into(kv, a)}

  def observe_dcrpc(%{attempt: a} = state, data) do
    with {:ok, req_id, counter} <- Frames.dcrpc_search_response(data),
         {kind, pending} when kind != nil <- Map.pop(a.dcrpc_pending, req_id) do
      put_attempt(state,
        dcrpc_pending: pending,
        dcrpc_counters: Map.put(a.dcrpc_counters, kind, counter)
      )
    else
      _ -> state
    end
  end

  def refresh_dcrpc(%{attempt: a} = state) do
    if Transport.channel_open?(a.transport, "dcrpc") do
      counters = if rem(a.dcrpc_cycle, 3) == 0, do: %{}, else: a.dcrpc_counters
      kinds = if rem(a.dcrpc_cycle, 2) == 1, do: [2, 1], else: [1, 2]

      {seq, pending} =
        Enum.reduce(kinds, {a.dcrpc_seq, a.dcrpc_pending}, fn kind, {seq, pending} ->
          seq = seq + 1

          frame =
            Frames.dcrpc_refresh(
              seq,
              a.msid,
              Frames.refresh_client_info(),
              kind,
              Map.get(counters, kind)
            )

          Transport.send_data(a.transport, "dcrpc", frame)
          {seq, Map.put(pending, seq, kind)}
        end)

      # Declare the bot's own (muted) send streams so the SFU registers it in the media graph.
      pub_seq = seq + 1

      Transport.send_data(
        a.transport,
        "dcrpc",
        Frames.publish(pub_seq, a.msid, a.dcrpc_request_id)
      )

      state =
        put_attempt(state,
          dcrpc_seq: pub_seq,
          dcrpc_pending: pending,
          dcrpc_cycle: a.dcrpc_cycle + 1
        )

      {state, 30_000}
    else
      {state, 1_000}
    end
  end
end
