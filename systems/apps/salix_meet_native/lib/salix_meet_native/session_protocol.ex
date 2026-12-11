defmodule SalixMeetNative.SessionProtocol do
  @moduledoc false

  alias SalixMeetNative.{Events, MediaSession}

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
end
