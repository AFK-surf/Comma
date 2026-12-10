defmodule SalixIM.TaskWatchRecovery do
  @moduledoc """
  Starts the owners of the active Tasks placed on this node after it starts,
  so each Task's `SalixIM.TaskWorkerWatch` and `SalixIM.StationTaskWatch` are
  armed again.

  A Task's owner (`SalixIM.ConversationActor`) starts on demand and nothing
  starts it again after a node restart or a placement change: reads do not
  start owners, and a Task whose Worker stopped or sits idle is touched by
  nobody. Its watches are the only things that remind the Worker and tell
  the Router, and their timers live in the owner, so every deployment
  silenced stop and stall detection for every open Task until something
  wrote to it. This server starts the owner of each such Task that
  placement puts on this node (`SalixIM.ConversationPlacement.owner?/2`, then
  `ensure_started/3`, local for an owned Task) and asks it to reconcile its
  watches: an owner already running may have started without them (a
  maintenance call or a memory consultation starts it with
  `wake_on_recovery: false`). The watches then rebuild their state from the
  Messages and remind or report as they would have.

  An owner started for the Worker watch arms its watches only
  (`wake_on_recovery: false, watch_on_recovery: true`): it wakes no
  participant, because `SalixIM.ConversationLogRecovery` already drains
  deliveries a restart cut off. So each such Task keeps one owner and its two
  watches resident until the node stops, and no participant actor. Every node sweeps at its
  own start and at each placement change, so together the nodes cover every
  Task once, without remote calls.

  Two sets of Tasks are read:

    * active Tasks with a station row
      (`SalixStore.StationTaskSessions.active_tasks/3`), for the station
      watch, which has its own 24 h staleness rule;
    * active Tasks with no station updated in the last `recent_ms` (24 h),
      for the Worker watch (`SalixIM.ConversationPGStore.recent_active_tasks/4`).
      Their owners start without waking participants. A Task
      left open and untouched longer is not started: its Worker stopped a
      day ago or more, and the first deployment would otherwise remind
      every abandoned Task at once.

  Runs once `first_sweep_ms` after this server starts, when the node is
  ready to own keys (`node_ready/0`, from the placement ring), and after each
  placement change (`ring_changed/0`). Pokes within `debounce_ms` of each
  other run one sweep. A sweep already running is not interrupted.

  Bound, per sweep: one page read of `page_size` per `page_size` active
  station Tasks; one index seek per Group with an open Task (the partial
  index `salix_conversations_activity` holds open Tasks only) and one page
  read per `page_size` of its active Tasks updated in the window; one
  placement lookup per Task read; one local `ensure_started` and one
  reconcile message per Task placed here. An owner already running costs a
  registry lookup. Each Task is read once; ended Tasks cost nothing. No
  scan per request: sweeps happen at node start and placement change only,
  one at a time per node.
  """

  use SystemsRuntime.Server

  require Logger

  alias SalixIM.ConversationPGStore
  alias SalixIM.ConversationPlacement
  alias SalixStore.StationTaskSessions

  @page_size 100
  @recent_ms :timer.hours(24)
  @watch_only [wake_on_recovery: false, watch_on_recovery: true]
  @first_sweep_ms :timer.seconds(60)
  @debounce_ms :timer.seconds(5)
  @event "task_watch_recovery"

  def start_link(opts \\ []),
    do: SystemsRuntime.Server.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "This node is ready to own keys: sweep soon. Only sends."
  @spec node_ready() :: :ok
  def node_ready, do: poke()

  @doc "Placement changed: sweep soon. Only sends."
  @spec ring_changed() :: :ok
  def ring_changed, do: poke()

  @doc """
  One sweep now, in the caller: the owners of the active Tasks placed on
  this node are started and asked to reconcile their watches. `{:ok,
  %{tasks, started, skipped, failed}}`: `tasks` the Tasks read, `skipped`
  those placed on another node, `failed` the Tasks whose start failed with
  why; `{:error, reason}` when a page read failed. `group_id: id` keeps to
  one Group's Tasks (a test or an operator; the node's own sweeps read all).
  """
  @spec sweep(keyword()) :: {:ok, map()} | {:error, term()}
  def sweep(opts \\ []) do
    page_size = Keyword.get(opts, :page_size, @page_size)
    group_id = Keyword.get(opts, :group_id)
    since = DateTime.from_unix!(SystemsClock.system_time(:millisecond) - @recent_ms, :millisecond)
    started_at = SystemsClock.monotonic_time(:millisecond)
    acc = %{tasks: 0, started: 0, skipped: 0, failed: []}

    with {:ok, acc} <- station_pages(nil, page_size, [group: group_id], acc),
         {:ok, acc} <- recent_groups(group_id, since, page_size, acc) do
      result = %{acc | failed: Enum.reverse(acc.failed)}

      Logger.log(
        if(result.failed == [], do: :info, else: :warning),
        "Task owners started after node start: tasks=#{result.tasks} started=#{result.started} skipped=#{result.skipped} failed=#{length(result.failed)}",
        event: @event,
        component: "salix_im",
        tasks: result.tasks,
        started: result.started,
        skipped: result.skipped,
        failed: length(result.failed),
        duration_ms: SystemsClock.monotonic_time(:millisecond) - started_at
      )

      {:ok, result}
    else
      {:error, reason} = error ->
        Logger.warning("Task owners not started after node start: #{inspect(reason)}",
          event: @event,
          component: "salix_im"
        )

        error
    end
  end

  defp station_pages(cursor, page_size, read, acc) do
    case StationTaskSessions.active_tasks(cursor, page_size, read) do
      {:ok, []} ->
        {:ok, acc}

      {:ok, tasks} ->
        acc = Enum.reduce(tasks, acc, &start_owner(&1, [], &2))

        if length(tasks) < page_size,
          do: {:ok, acc},
          else: station_pages(List.last(tasks), page_size, read, acc)

      {:error, _reason} = error ->
        error
    end
  end

  # One Group when the caller names it; otherwise each Group with an open
  # Task, in key order.
  defp recent_groups(group_id, since, page_size, acc) when is_binary(group_id),
    do: recent_pages(group_id, since, nil, page_size, acc)

  defp recent_groups(nil, since, page_size, acc), do: next_group(nil, since, page_size, acc)

  defp next_group(after_group, since, page_size, acc) do
    case ConversationPGStore.next_open_task_group(after_group) do
      {:ok, nil} ->
        {:ok, acc}

      {:ok, group_id} ->
        with {:ok, acc} <- recent_pages(group_id, since, nil, page_size, acc),
             do: next_group(group_id, since, page_size, acc)

      {:error, _reason} = error ->
        error
    end
  end

  defp recent_pages(group_id, since, cursor, page_size, acc) do
    case ConversationPGStore.recent_active_tasks(group_id, since, cursor, page_size) do
      {:ok, []} ->
        {:ok, acc}

      {:ok, tasks} ->
        acc =
          Enum.reduce(tasks, acc, fn {_updated_at, conversation_id}, acc ->
            start_owner({group_id, conversation_id}, @watch_only, acc)
          end)

        if length(tasks) < page_size,
          do: {:ok, acc},
          else: recent_pages(group_id, since, List.last(tasks), page_size, acc)

      {:error, _reason} = error ->
        error
    end
  end

  defp start_owner({group_id, conversation_id} = task, start, acc) do
    acc = %{acc | tasks: acc.tasks + 1}

    if ConversationPlacement.owner?(group_id, conversation_id),
      do: start_owned(task, start, acc),
      else: %{acc | skipped: acc.skipped + 1}
  end

  # Placed here, so the start is local; its own node sweeps a Task placed
  # elsewhere. A new owner reconciles its watches as it recovers, after a
  # retry if it must; one already running may have started without them, so
  # it is asked too. Reconciling twice changes nothing.
  defp start_owned({group_id, conversation_id} = task, start, acc) do
    case ConversationPlacement.ensure_started(group_id, conversation_id, start) do
      {:ok, pid} ->
        SystemsRuntime.Proc.send(pid, :reconcile_task_watches)
        %{acc | started: acc.started + 1}

      {:error, reason} ->
        Logger.warning(
          "Task #{conversation_id} owner not started after node start: #{inspect(reason)}",
          event: @event,
          component: "salix_im",
          group_id: group_id,
          conversation_id: conversation_id
        )

        %{acc | failed: [{task, reason} | acc.failed]}
    end
  end

  defp poke do
    case SystemsRuntime.Proc.whereis(__MODULE__) do
      nil -> :ok
      pid -> SystemsRuntime.Proc.send(pid, :poke)
    end

    :ok
  end

  @impl true
  def init(opts) do
    state = %{
      page_size: Keyword.get(opts, :page_size, @page_size),
      debounce_ms: Keyword.get(opts, :debounce_ms, @debounce_ms),
      timer: nil
    }

    # Without a first delay (nil) only pokes sweep.
    {:ok, arm(state, Keyword.get(opts, :first_sweep_ms, @first_sweep_ms))}
  end

  @impl true
  def handle_info(:poke, state), do: {:noreply, arm(state, state.debounce_ms)}

  def handle_info(:sweep, state) do
    _ = sweep(page_size: state.page_size)
    {:noreply, %{state | timer: nil}}
  end

  def handle_info(_message, state), do: {:noreply, state}

  # One timer at a time: a poke while one is armed changes nothing.
  defp arm(%{timer: nil} = state, delay) when is_integer(delay),
    do: %{state | timer: SystemsClock.send_after(SystemsRuntime.Proc.self(), :sweep, delay)}

  defp arm(state, _delay), do: state
end
