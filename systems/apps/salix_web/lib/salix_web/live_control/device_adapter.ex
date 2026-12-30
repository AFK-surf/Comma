defmodule SalixWeb.LiveControl.DeviceAdapter do
  @behaviour SalixVoice.LiveControl.DevicePort
  alias SalixAgent.DirectScreenComputerUse, as: Lease

  @impl true
  def open(t, opts) do
    with :ok <- Lease.live_control(t.device_id, :open) do
      result = call(t, "open", opts)
      if match?({:error, _}, result), do: Lease.live_control(t.device_id, :close)

      with {:ok, ack} <- result do
        {:ok,
         Map.merge(t, %{
           device_context: device_context(ack["device_context"]),
           platform: if(identifier?(ack["platform"]), do: ack["platform"]),
           capabilities: capabilities(ack["capabilities"])
         })}
      end
    end
  end

  defp identifier?(value), do: is_binary(value) and value =~ ~r/\A[a-z][a-z0-9_]*\z/

  defp capabilities(%{"actions" => actions, "zoom_rect" => zoom})
       when is_list(actions) and is_boolean(zoom) do
    if Enum.all?(actions, &identifier?/1),
      do: %{"actions" => Enum.uniq(actions), "zoom_rect" => zoom}
  end

  defp capabilities(_), do: nil

  @doc false
  def device_context(%{"running_apps" => apps, "display_count" => n} = c)
      when is_list(apps) and is_integer(n) and n > 0 do
    front = c["frontmost_app"]
    names = Enum.take(apps, 25)

    if (is_nil(front) or is_binary(front)) and Enum.all?(names, &is_binary/1) do
      %{
        "running_apps" => Enum.map(names, &String.byte_slice(&1, 0, 48)),
        "display_count" => n,
        "frontmost_app" => front && String.byte_slice(front, 0, 48)
      }
    end
  end

  def device_context(_), do: nil

  @impl true
  def frame_req(t, opts), do: call(t, "frame_req", opts)
  @impl true
  def act(t, payload), do: call(t, "act", payload)
  @impl true
  def cancel_act(t, payload) do
    with {:ok, _} <- call(t, "cancel_act", payload), do: :ok
  end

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
