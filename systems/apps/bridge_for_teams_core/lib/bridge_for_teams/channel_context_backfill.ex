defmodule BridgeForTeams.ChannelContextBackfill do
  @moduledoc "Self-draining dual-family channel-context backfill worker (1 active timer/pod)."

  use SystemsRuntime.Server
  require Logger

  alias BridgeForTeams.Triage
  alias SalixStore.ChannelContextBackfill, as: StoreBackfill
  alias SystemsClock, as: Clock
  alias SystemsRuntime.{Proc, Server}

  @idle_msg "Channel context backfill idle: SalixStore.Repo or BridgeForTeams.Repo absent"
  @delays %{page_ms: 100, retry_ms: 5_000, closed_ms: 30_000, complete_recheck_ms: 60_000}

  def start_link(opts \\ []),
    do: Server.start_link(__MODULE__, opts, name: opts[:name] || __MODULE__)

  def kick(server \\ __MODULE__) do
    pid = if is_pid(server), do: server, else: Proc.whereis(server)
    if is_pid(pid), do: Server.cast(pid, :kick)
    :ok
  end

  def resume_writes(opts \\ []) when is_list(opts) do
    {server, store_opts} = Keyword.pop(opts, :server, __MODULE__)

    with {:ok, status} <- StoreBackfill.resume_writes(store_opts) do
      kick(server)
      {:ok, status}
    end
  end

  @impl true
  def init(opts),
    do: {:ok, schedule(%{timer: nil, tick_seq: 0, last_warn_ms: nil, opts: opts}, 0)}

  @impl true
  def handle_cast(:kick, state), do: {:noreply, schedule(state, 0)}

  @impl true
  def handle_info({:tick, seq}, %{tick_seq: seq} = state) do
    state = %{state | timer: nil}
    repos = state.opts[:repos] || [SalixStore.Repo, BridgeForTeams.Repo]

    {ms, state} =
      if Enum.all?(repos, &Proc.whereis/1),
        do: step(state),
        else: {state.opts[:closed_ms] || @delays.closed_ms, maybe_warn(state, @idle_msg)}

    {:noreply, schedule(state, ms)}
  end

  def handle_info({:tick, _stale}, state), do: {:noreply, state}

  defp step(state) do
    opts = state.opts
    resolve = opts[:resolve_project_fn] || (&Triage.resolve_project_id/2)

    case StoreBackfill.run_page(resolve, page_size: opts[:page_size] || 100) do
      {:ok, :complete} -> {opts[:complete_recheck_ms] || @delays.complete_recheck_ms, state}
      {:ok, %{done: true}} -> {opts[:complete_recheck_ms] || @delays.complete_recheck_ms, state}
      {:ok, :closed} -> {opts[:closed_ms] || @delays.closed_ms, state}
      {:ok, %{done: false}} -> {opts[:page_ms] || @delays.page_ms, state}
      {:error, :marker_advanced} -> {opts[:page_ms] || @delays.page_ms, state}
      {:error, r} -> failed(r, state)
    end
  rescue
    e -> failed(Exception.message(e), state)
  catch
    :exit, r -> failed(r, state)
  end

  defp failed(r, state),
    do:
      {state.opts[:retry_ms] || @delays.retry_ms,
       maybe_warn(state, "Channel context backfill failed: #{inspect(r)}")}

  defp maybe_warn(state, msg) do
    now = Clock.monotonic_time(:millisecond)
    due? = is_nil(state.last_warn_ms) or now - state.last_warn_ms >= 300_000

    if due?,
      do:
        (
          Logger.warning(msg)
          %{state | last_warn_ms: now}
        ),
      else: state
  end

  defp schedule(state, ms) do
    if state.timer, do: Clock.cancel_timer(state.timer)
    seq = state.tick_seq + 1
    %{state | timer: Clock.send_after(Proc.self(), {:tick, seq}, ms), tick_seq: seq}
  end
end
