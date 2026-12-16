defmodule SalixWeb.LiveControl.Socket do
  @behaviour WebSock
  alias SalixVoice.LiveControl.{Session, Supervisor, Protocol}
  alias SalixWeb.LiveControl.{AdapterB, DeviceAdapter}
  alias SystemsRuntime.Proc

  @impl true
  def init(s) do
    :ok = :pg.join(SalixVoice.PG, {:live_control_group, s.group_id}, Proc.self())
    :ok = :pg.join(SalixVoice.PG, {:voice_key, s.key_id}, Proc.self())
    {:ok, Map.merge(s, %{pid: nil, expiry: nil})}
  end

  @impl true
  def handle_in({json, [opcode: :text]}, s) do
    with {:ok, m} <- Protocol.client(json), do: input(m["type"], m, s), else: (_ -> invalid(s))
  end

  def handle_in(_, s), do: {:stop, :normal, 1003, s}

  defp input("session.start", m, %{pid: nil} = s), do: start(s, m)
  defp input("session.stop", _, s), do: {:stop, :normal, s}
  defp input("ping", _, s), do: reply(s, Protocol.event("pong"))

  defp input("frame.prefetch", m, s) when is_pid(s.pid) do
    Session.prefetch(s.pid, m["draft"])
    {:ok, s}
  end

  defp input("user.cancel", _, s) when is_pid(s.pid) do
    Session.cancel_command(s.pid)
    {:ok, s}
  end

  defp input("user.command", m, s) when is_pid(s.pid) do
    Session.command(s.pid, m["command_id"], m["text"])
    {:ok, s}
  end

  defp input(_, _, s), do: invalid(s)
  defp invalid(s), do: reply(s, Protocol.error("invalid_frame"))

  defp start(s, m) do
    with {:ok, key} <-
           Salix.Control.GroupApiKeys.current_voice_key(s.group_id, s.tenant_id, s.key_id),
         {:ok, %{"router_agent_id" => agent} = group} when is_binary(agent) <-
           Salix.Control.Groups.get(s.group_id, s.tenant_id),
         false <- group["operator"] == true,
         args = %{
           owner: Proc.self(),
           agent_id: agent,
           device_id: m["device_id"],
           environment_id: m["environment"],
           model_override: m["model_override"],
           crop: m["crop"] || "active_window",
           model: AdapterB,
           device: DeviceAdapter,
           handoff: Map.get(s, :handoff, SalixWeb.LiveControl.HandoffAdapter)
         },
         {:ok, pid} <- Supervisor.start(Map.merge(s, args)) do
      Proc.monitor(pid)
      expiry(%{s | pid: pid}, key["expires_at"] && key["expires_at"] * 1000)
    else
      _ -> {:stop, :normal, 4403, s}
    end
  end

  @impl true
  def handle_info({:event, pid, event}, %{pid: pid} = s), do: reply(s, event)
  def handle_info({:DOWN, _, :process, pid, _}, %{pid: pid} = s), do: {:stop, :normal, s}
  def handle_info({:voice_key_revoked, _}, s), do: {:stop, :normal, 4401, s}
  def handle_info({:voice_group_revoked, _}, s), do: {:stop, :normal, 4401, s}
  def handle_info({:voice_key_expiry, id, at}, %{key_id: id} = s), do: expiry(s, at)

  def handle_info({:timeout, ref, :expired}, %{expiry: ref} = s) when is_reference(ref),
    do: {:stop, :normal, 4401, s}

  def handle_info(_, s), do: {:ok, s}
  defp reply(s, event), do: {:push, {:text, Jason.encode!(event)}, s}

  defp expiry(s, at) do
    SystemsClock.cancel_timer(s.expiry)
    delay = at && at - SystemsClock.system_time(:millisecond)

    if is_integer(delay) and delay <= 0,
      do: {:stop, :normal, 4401, s},
      else: {:ok, %{s | expiry: delay && SystemsClock.start_timer(delay, Proc.self(), :expired)}}
  end

  @impl true
  def terminate(_, s) do
    SystemsClock.cancel_timer(s.expiry)
    if s.pid, do: Session.stop(s.pid)
    :ok
  end
end
