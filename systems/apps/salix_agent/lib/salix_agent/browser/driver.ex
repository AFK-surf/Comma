defmodule SalixAgent.Browser.Driver do
  @moduledoc "Native CDP driver. One pending operation and a bounded stream lifecycle queue."
  use SystemsRuntime.Server
  alias SalixStore.{BrowserSettings, BrowserBindings}
  alias SalixAgent.Browser.{Connection, Commands}

  def child_spec(row),
    do: %{
      id: {__MODULE__, row.agent_id, row.session_id},
      start: {__MODULE__, :start_link, [row]},
      restart: :temporary
    }

  def start_link(row), do: SystemsRuntime.Server.start_link(__MODULE__, row, name: name(row))

  # The process address is cluster-wide. SQL admission remains authoritative
  # if distribution partitions or a driver disappears during an operation.
  defp name(row),
    do: {:global, {__MODULE__, row.agent_id, row.session_id, row.provider_id}}

  def ensure(row) do
    case SystemsRuntime.Server.whereis(name(row)) do
      nil ->
        case SystemsRuntime.DynamicSupervisor.start_child(
               SalixAgent.Browser.Supervisor,
               {__MODULE__, row}
             ) do
          {:ok, pid} -> {:ok, pid}
          {:error, {:already_started, pid}} -> {:ok, pid}
          _ -> {:error, :browser_driver_unavailable}
        end

      pid ->
        {:ok, pid}
    end
  end

  def observe(row) do
    case SystemsRuntime.Server.whereis(name(row)) do
      nil -> {:error, :browser_driver_unavailable}
      pid -> {:ok, pid}
    end
  end

  def activate(row) do
    with {:ok, pid} <- ensure(row), do: SystemsRuntime.Server.call(pid, :activate)
  end

  def call(row, op, args \\ %{}) do
    driver =
      if op in ~w(storage_export stream_start stream_stop), do: observe(row), else: ensure(row)

    with {:ok, pid} <- driver, do: request(pid, op, args)
  end

  def request(pid, op, args), do: SystemsClock.call(pid, {:command, op, args}, 40_000)

  def frame(pid, tab, subscriber_pid \\ nil),
    do: SystemsClock.call(pid, {:frame, tab, subscriber_pid}, 2000)

  def dialog(pid, tab), do: SystemsClock.call(pid, {:dialog, tab}, 2000)

  def subscribe_frames(pid, tab, subscriber_pid),
    do: subscribe_frames(pid, tab, nil, subscriber_pid)

  def subscribe_frames(pid, tab, stream_id, subscriber_pid),
    do: SystemsClock.call(pid, {:subscribe_frames, tab, stream_id, subscriber_pid}, 2000)

  def unsubscribe_frames(pid, session, subscriber_pid),
    do: unsubscribe_frames(pid, session, nil, subscriber_pid)

  def unsubscribe_frames(pid, session, stream_id, subscriber_pid) do
    SystemsClock.call(pid, {:unsubscribe_frames, session, stream_id, subscriber_pid}, 2000)
  catch
    :exit, _ -> :ok
  end

  def stop(row) do
    if pid = SystemsRuntime.Server.whereis(name(row)) do
      try do
        SystemsRuntime.Server.stop(pid, :normal, 5000)
      catch
        :exit, _ -> :ok
      end
    end

    :ok
  end

  @impl true
  def format_status(status),
    do: Map.merge(status, %{state: :browser_driver, message: :redacted, log: []})

  @impl true
  def init(row) do
    with {:ok, token} <- BrowserSettings.unseal(row.token_ciphertext, row.credential_scope),
         {:ok, snapshot} <- SalixStore.BrowserStorage.load(row) do
      options = SalixAgent.Browser.provider().connection(row, token)

      init_connection(
        options ++
          [
            timeout: row.options["operation_timeout_ms"] || 15_000,
            origins: Map.keys(snapshot["origins"]),
            origin_access:
              Map.new(Map.keys(snapshot["origins"]), fn origin ->
                {origin, get_in(snapshot, ["last_used", "origin:" <> origin]) || 0}
              end),
            binding: row,
            snapshot: snapshot
          ]
      )
    else
      _ -> {:stop, :browser_driver_unavailable}
    end
  end

  # Also used by integration tests with a real local Chromium CDP endpoint.
  def init_connection(opts) do
    SystemsRuntime.Proc.trap_exit(true)

    with {:ok, conn} <-
           Connection.start_link(Keyword.put(opts, :owner, SystemsRuntime.Proc.self())),
         :ok <- Connection.await_upgrade(conn) do
      {:ok,
       %{
         commands:
           SalixAgent.Browser.Storage.seed(
             Commands.new(conn, Keyword.get(opts, :timeout, 15_000)),
             Keyword.get(opts, :snapshot, SalixStore.BrowserStorage.empty())
           ),
         pending: nil,
         pending_op: nil,
         pending_args: nil,
         pending_stops: MapSet.new(),
         pending_reconciles: MapSet.new(),
         queue: :queue.new(),
         stream_monitors: %{},
         idle: idle_timer(),
         binding: Keyword.get(opts, :binding),
         checkpoint_timer: nil,
         checkpoint_worker: nil,
         last_activity: SystemsClock.monotonic_time(:millisecond)
       }}
    else
      _ ->
        {:stop, :browser_driver_unavailable}
    end
  end

  @impl true
  def handle_call(:activate, _, state), do: {:reply, :ok, activity(state)}

  def handle_call({:command, op, args}, from, state) do
    state =
      if op in ~w(storage_export storage_restore stream_start stream_stop),
        do: state,
        else: activity(state)

    cond do
      is_nil(state.pending) ->
        state = maybe_monitor_stream_start(state, op, args, from)
        {:noreply, start_command(state, op, args, from)}

      (op in ["stream_start", "stream_stop"] or state.pending_op == "storage_export") and
          :queue.len(state.queue) < 32 ->
        state = maybe_monitor_stream_start(state, op, args, from)
        {:noreply, %{state | queue: :queue.in({op, args, from, deadline()}, state.queue)}}

      true ->
        {:reply, {:error, :browser_driver_busy}, state}
    end
  end

  def handle_call({:frame, tab, subscriber_pid}, _, state) do
    frame =
      if session = state.commands.tabs[tab],
        do: Connection.frame(state.commands.conn, session, subscriber_pid)

    frame = if frame, do: Map.put(frame, "tab_id", tab)
    {:reply, {:ok, frame}, state}
  end

  def handle_call({:dialog, tab}, _, state) do
    dialog =
      if session = state.commands.tabs[tab], do: Connection.dialog(state.commands.conn, session)

    {:reply, {:ok, dialog}, state}
  end

  def handle_call({:subscribe_frames, tab, stream_id, subscriber_pid}, _, state) do
    case state.commands.tabs[tab] do
      nil ->
        {:reply, :error, state}

      session ->
        Connection.subscribe_frames(state.commands.conn, session, subscriber_pid)
        state = ensure_stream_monitor(state, tab, stream_id, subscriber_pid)
        {:reply, {:ok, session}, state}
    end
  end

  def handle_call({:unsubscribe_frames, session, _stream_id, subscriber_pid}, _, state) do
    Connection.unsubscribe_frames(state.commands.conn, session, subscriber_pid)
    {:reply, :ok, state}
  end

  @impl true
  def handle_cast({:stop_stream, tab, viewer}, state) do
    enqueue_stream_stop(state, tab, viewer)
  end

  @impl true
  def handle_info({:completed, pid, result}, %{pending: {pid, from, timer}} = state) do
    SystemsClock.cancel_timer(timer)
    completed_op = state.pending_op
    completed_args = state.pending_args

    {reply, commands} =
      case result do
        {:ok, value, commands} -> {{:ok, value}, commands}
        {:error, reason} -> {{:error, reason}, state.commands}
        {:error, reason, details} -> {{:error, reason, details}, state.commands}
        {:error, reason, details, commands} -> {{:error, reason, details}, commands}
      end

    if from, do: SystemsRuntime.Server.reply(from, reply)

    state = %{state | commands: commands, pending: nil, pending_op: nil, pending_args: nil}

    state =
      cond do
        completed_op == "stream_stop" and is_map(completed_args) ->
          viewer = completed_args["viewer_id"] || "default"

          %{
            state
            | pending_stops:
                MapSet.delete(state.pending_stops, {completed_args["tab_id"], viewer})
          }
          |> demonitor_stream(completed_args["tab_id"], viewer)

        completed_op == "stream_start" and not match?({:ok, _}, reply) and is_map(completed_args) ->
          demonitor_stream(
            state,
            completed_args["tab_id"],
            completed_args["viewer_id"] || "default"
          )

        true ->
          state
      end

    state =
      if completed_op != "dialog_closed_hook" do
        enqueue_pending_dialog_reconciles(state)
      else
        state
      end

    start_next_queued(state)
  end

  def handle_info(:checkpoint, state) do
    state = %{state | checkpoint_timer: nil}

    if state.binding && state.binding.options["shared_storage"] == true &&
         is_nil(state.checkpoint_worker) &&
         SystemsClock.monotonic_time(:millisecond) - state.last_activity <
           (state.binding.options["idle_timeout_ms"] || 60000) do
      owner = SystemsRuntime.Proc.self()
      binding = state.binding

      {pid, _} =
        spawn_monitor(fn ->
          SalixAgent.Browser.checkpoint(binding)
          SystemsRuntime.Proc.send(owner, :checkpoint_finished)
        end)

      {:noreply, %{state | checkpoint_worker: pid}}
    else
      {:noreply, state}
    end
  end

  def handle_info(:checkpoint_finished, state),
    do: {:noreply, schedule_checkpoint(%{state | checkpoint_worker: nil})}

  def handle_info({:DOWN, _, :process, pid, _}, %{checkpoint_worker: pid} = state),
    do: {:noreply, schedule_checkpoint(%{state | checkpoint_worker: nil})}

  def handle_info({:DOWN, ref, :process, pid, _}, state) do
    case Map.pop(state.stream_monitors, ref) do
      {{tab, stream_id, ^pid}, monitors} ->
        state = %{state | stream_monitors: monitors}

        if session = state.commands.tabs[tab] do
          if SystemsRuntime.Proc.alive?(state.commands.conn) do
            Connection.unsubscribe_frames(state.commands.conn, session, pid)
          end
        end

        enqueue_stream_stop(state, tab, stream_id)

      {nil, _} ->
        {:noreply, state}
    end
  end

  def handle_info({:dialog_closed, session}, state) do
    case Enum.find(state.commands.tabs, fn {_tab, s} -> s == session end) do
      {tab, ^session} ->
        if needs_dialog_reconcile?(state.commands, tab, session) do
          enqueue_dialog_reconcile(state, tab)
        else
          {:noreply, state}
        end

      nil ->
        {:noreply, state}
    end
  end

  def handle_info({:command_timeout, pid}, %{pending: {pid, _, _}} = state),
    do: {:stop, :normal, state}

  def handle_info({:EXIT, conn, _}, %{commands: %{conn: conn}} = state),
    do: {:stop, :normal, state}

  def handle_info({:EXIT, pid, _}, %{pending: {pid, _, _}} = state), do: {:stop, :normal, state}

  def handle_info(:idle, state) do
    SystemsClock.cancel_timer(state.idle)
    remaining = state.last_activity + 600_000 - SystemsClock.monotonic_time(:millisecond)
    remaining = if remaining > 0, do: remaining, else: control_remaining(state.binding)

    if remaining > 0,
      do:
        {:noreply,
         %{state | idle: SystemsClock.send_after(SystemsRuntime.Proc.self(), :idle, remaining)}},
      else: {:stop, :normal, state}
  end

  def handle_info(_, state), do: {:noreply, state}

  defp maybe_monitor_stream_start(
         state,
         "stream_start",
         %{"tab_id" => tab} = args,
         {caller_pid, _}
       )
       when is_binary(tab) and is_pid(caller_pid) do
    ensure_stream_monitor(state, tab, args["viewer_id"] || "default", caller_pid)
  end

  defp maybe_monitor_stream_start(state, _op, _args, _from), do: state

  defp ensure_stream_monitor(state, tab, stream_id, subscriber_pid)
       when is_binary(tab) and is_binary(stream_id) and is_pid(subscriber_pid) do
    already? =
      Enum.any?(state.stream_monitors, fn
        {_ref, {^tab, ^stream_id, ^subscriber_pid}} -> true
        _ -> false
      end)

    if already? do
      state
    else
      mon_ref = SystemsRuntime.Proc.monitor(subscriber_pid)

      %{
        state
        | stream_monitors:
            Map.put(state.stream_monitors, mon_ref, {tab, stream_id, subscriber_pid})
      }
    end
  end

  defp ensure_stream_monitor(state, _tab, _stream_id, _subscriber_pid), do: state

  defp demonitor_stream(state, tab, stream_id) when is_binary(tab) and is_binary(stream_id) do
    {matched, remaining} =
      Enum.split_with(state.stream_monitors, fn
        {_ref, {^tab, ^stream_id, _pid}} -> true
        _ -> false
      end)

    Enum.each(matched, fn {ref, _} -> SystemsRuntime.Proc.demonitor(ref, [:flush]) end)
    %{state | stream_monitors: Map.new(remaining)}
  end

  defp demonitor_stream(state, _tab, _stream_id), do: state

  defp needs_dialog_reconcile?(commands, tab, session) do
    viewers = Map.get(commands.viewers, tab, MapSet.new())

    MapSet.member?(commands.screencast_pending, tab) or
      MapSet.member?(commands.pending_release, session) or
      (MapSet.member?(commands.screencast_active, tab) and MapSet.size(viewers) == 0)
  end

  defp enqueue_pending_dialog_reconciles(state) do
    if SystemsRuntime.Proc.alive?(state.commands.conn) do
      Enum.reduce(state.commands.tabs, state, fn {tab, session}, acc ->
        if needs_dialog_reconcile?(acc.commands, tab, session) and
             is_nil(Connection.dialog(acc.commands.conn, session)) do
          %{acc | pending_reconciles: MapSet.put(acc.pending_reconciles, tab)}
        else
          acc
        end
      end)
    else
      state
    end
  end

  defp enqueue_dialog_reconcile(state, tab) when is_binary(tab) do
    cond do
      MapSet.member?(state.pending_reconciles, tab) ->
        {:noreply, state}

      is_nil(state.pending) ->
        {:noreply, start_command(state, "dialog_closed_hook", %{"tab_id" => tab}, nil)}

      true ->
        {:noreply, %{state | pending_reconciles: MapSet.put(state.pending_reconciles, tab)}}
    end
  end

  defp enqueue_stream_stop(state, tab, viewer) when is_binary(tab) do
    viewer = viewer || "default"

    already_running? =
      state.pending_op == "stream_stop" and is_map(state.pending_args) and
        state.pending_args["tab_id"] == tab and
        (state.pending_args["viewer_id"] || "default") == viewer

    cond do
      already_running? or MapSet.member?(state.pending_stops, {tab, viewer}) ->
        {:noreply, state}

      is_nil(state.pending) ->
        {:noreply,
         start_command(state, "stream_stop", %{"tab_id" => tab, "viewer_id" => viewer}, nil)}

      true ->
        {:noreply, %{state | pending_stops: MapSet.put(state.pending_stops, {tab, viewer})}}
    end
  end

  defp enqueue_stream_stop(state, _tab, _viewer), do: {:noreply, state}

  defp start_next_queued(state) do
    case Enum.at(state.pending_stops, 0) do
      {tab, viewer} ->
        pending_stops = MapSet.delete(state.pending_stops, {tab, viewer})

        {:noreply,
         start_command(
           %{state | pending_stops: pending_stops},
           "stream_stop",
           %{"tab_id" => tab, "viewer_id" => viewer},
           nil
         )}

      nil ->
        case Enum.at(state.pending_reconciles, 0) do
          tab when is_binary(tab) ->
            pending_reconciles = MapSet.delete(state.pending_reconciles, tab)
            next_state = %{state | pending_reconciles: pending_reconciles}
            session = next_state.commands.tabs[tab]

            if session && needs_dialog_reconcile?(next_state.commands, tab, session) do
              {:noreply, start_command(next_state, "dialog_closed_hook", %{"tab_id" => tab}, nil)}
            else
              start_next_queued(next_state)
            end

          nil ->
            start_next_from_queue(state)
        end
    end
  end

  defp start_next_from_queue(state) do
    case :queue.out(state.queue) do
      {{:value, {"stream_start", args, {caller_pid, _tag}, _deadline}}, queue} ->
        if SystemsRuntime.Proc.alive?(caller_pid) do
          start_next_queued_item(state, queue)
        else
          state =
            demonitor_stream(
              %{state | queue: queue},
              args["tab_id"],
              args["viewer_id"] || "default"
            )

          start_next_from_queue(state)
        end

      {{:value, {op, args, from, deadline}}, queue} ->
        remaining = deadline - SystemsClock.monotonic_time(:millisecond)

        if remaining > 0 do
          {:noreply, start_command(%{state | queue: queue}, op, args, from, remaining)}
        else
          {:stop, :normal, state}
        end

      {:empty, _} ->
        {:noreply, state}
    end
  end

  defp start_next_queued_item(state, _queue) do
    {{:value, {op, args, from, deadline}}, queue} = :queue.out(state.queue)
    remaining = deadline - SystemsClock.monotonic_time(:millisecond)

    if remaining > 0 do
      {:noreply, start_command(%{state | queue: queue}, op, args, from, remaining)}
    else
      {:stop, :normal, state}
    end
  end

  defp start_command(state, op, args, from, timeout \\ 35_000) do
    timeout =
      if op in ["storage_export", "storage_restore"],
        do: min(timeout, min(args["timeout_ms"] || 15_000, 15_000)),
        else: timeout

    owner = SystemsRuntime.Proc.self()
    commands = state.commands

    pid =
      SystemsRuntime.Proc.spawn_link(fn ->
        result =
          try do
            {value, commands} = Commands.execute(commands, op, args)
            {:ok, value, commands}
          rescue
            _ -> {:error, "browser_operation_failed"}
          catch
            {:browser_error, reason} -> {:error, reason}
            {:browser_error, reason, details} -> {:error, reason, details}
            {:browser_error, reason, details, commands} -> {:error, reason, details, commands}
            :exit, _ -> {:error, :browser_outcome_unknown}
          end

        SystemsRuntime.Proc.send(owner, {:completed, SystemsRuntime.Proc.self(), result})
      end)

    timer = SystemsClock.send_after(SystemsRuntime.Proc.self(), {:command_timeout, pid}, timeout)
    %{state | pending: {pid, from, timer}, pending_op: op, pending_args: args}
  end

  @impl true
  def terminate(_, state) do
    if state.pending do
      {pid, from, _} = state.pending
      SystemsRuntime.Proc.exit(pid, :kill)
      if from, do: SystemsRuntime.Server.reply(from, {:error, :browser_outcome_unknown})
    end

    for {_, _, from, _} <- :queue.to_list(state.queue),
        from != nil,
        do: SystemsRuntime.Server.reply(from, {:error, :browser_outcome_unknown})

    if SystemsRuntime.Proc.alive?(state.commands.conn) do
      try do
        SystemsRuntime.Server.stop(state.commands.conn, :normal)
      catch
        :exit, _ -> :ok
      end
    end

    :ok
  end

  # One timer and at most one save per active Group. Observation streams do
  # not renew activity or keep an otherwise idle provider browser alive.
  defp schedule_checkpoint(%{binding: nil} = state), do: state

  defp schedule_checkpoint(%{checkpoint_timer: nil} = state),
    do: %{
      state
      | checkpoint_timer: SystemsClock.send_after(SystemsRuntime.Proc.self(), :checkpoint, 15_000)
    }

  defp schedule_checkpoint(state), do: state

  defp deadline, do: SystemsClock.monotonic_time(:millisecond) + 35_000
  defp idle_timer, do: SystemsClock.send_after(SystemsRuntime.Proc.self(), :idle, 600_000)

  # Check one binding only at idle expiry, then at the active lease expiry.
  # Passive viewers never grant a lease or refresh command activity.
  defp control_remaining(nil), do: 0

  defp control_remaining(binding) do
    case BrowserBindings.get(binding) do
      %{provider_id: id, status: "ready", control: "human", controller_expires_at: expires}
      when id == binding.provider_id and not is_nil(expires) ->
        max(0, DateTime.diff(expires, SystemsClock.utc_now(), :millisecond))

      _ ->
        0
    end
  end

  defp activity(state) do
    SystemsClock.cancel_timer(state.idle)

    schedule_checkpoint(%{
      state
      | idle: idle_timer(),
        last_activity: SystemsClock.monotonic_time(:millisecond)
    })
  end
end
