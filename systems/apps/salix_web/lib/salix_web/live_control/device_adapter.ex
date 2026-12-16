defmodule SalixWeb.LiveControl.DeviceAdapter do
  @behaviour SalixVoice.LiveControl.DevicePort
  alias SalixAgent.DirectScreenComputerUse, as: Lease

  @impl true
  def open(t, opts) do
    with :ok <- Lease.live_control(t.device_id, :open) do
      result = call(t, "open", opts)
      if match?({:error, _}, result), do: Lease.live_control(t.device_id, :close)
      with {:ok, _} <- result, do: {:ok, t}
    end
  end

  @impl true
  def frame_req(t, opts), do: call(t, "frame_req", opts)
  @impl true
  def act(t, payload), do: call(t, "act", payload)
  @impl true
  def heartbeat(t) do
    with {:ok, _} <- call(t, "heartbeat", %{}), do: :ok
  end

  @impl true
  def close(t) do
    reply = call(t, "close", %{})
    with :ok <- Lease.live_control(t.device_id, :close), {:ok, _} <- reply, do: :ok
  end

  defp call(t, op, opts) do
    params = Map.merge(opts, %{op: op, session_id: t.session_id})

    expected = Map.get(%{"frame_req" => "frame", "act" => "act_receipt"}, op, "ack")
    ref = {t.device_id, t.environment_id}

    case SalixWeb.EnvDispatch.live_control(t, ref, params) do
      {:ok, %{"ok" => true, "type" => ^expected} = result} -> {:ok, result}
      {:ok, %{"ok" => false, "code" => code, "type" => "error"}} -> {:error, code}
      _ -> {:error, :transport_error}
    end
  catch
    _, _ -> {:error, :transport_error}
  end
end
