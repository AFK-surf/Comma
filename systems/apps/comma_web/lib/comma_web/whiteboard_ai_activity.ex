defmodule CommaWeb.WhiteboardAiActivity do
  @moduledoc """
  Stateless in-memory tracker for active AI activities (multi-AI cursors) on
  collaborative whiteboards.

  Maintains zero PostgreSQL tables and performs zero DB I/O:

    * Active entries live in a `:protected` ETS table (`read_concurrency: true`)
      keyed by `{{group_id, board_id}, id}` so `list_active/2` and
      `active_count/2` never contend on the GenServer mailbox.
    * `start/4` is idempotent on `{group_id, board_id, id}`, assigns the lowest
      unused `lane` (`0, 1, 2, ...`) per `{group_id, board_id, source_node_id}`,
      and picks a non-colliding OKLCH `color_index` (`0..7`) per board.
    * `seq` is strictly monotonic and phases advance strictly forward
      (`queued` -> `reading` -> `working` -> `done` | `failed` | `canceled`).
    * `SystemsRuntime.Proc.monitor/1` watches `owner_pid`; unexpected crashes or
      aborted HTTP requests immediately free the lane and broadcast
      `phase: "canceled"`.
    * Entries carry a 90 s TTL renewed every 30 s while `owner_pid` is alive;
      expired entries are swept automatically.
    * Cross-node late-join sync uses `:pg` under
      `CommaWeb.WhiteboardRealtimeSocket.pg_scope()`.
  """

  use GenServer

  alias Comma.Whiteboards

  @table __MODULE__
  @board_index __MODULE__.BoardIndex
  @salix_session_index __MODULE__.SalixSessionIndex
  @task_supervisor __MODULE__.TaskSupervisor
  @pg_group :whiteboard_ai_trackers
  @ttl_ms 90_000
  @max_salix_ttl_ms 600_000
  @tick_ms 30_000
  @max_cjk_graphemes 6
  @max_ascii_graphemes 16
  @max_source_message_lookup 8

  @phase_ranks %{
    "queued" => 1,
    "reading" => 2,
    "working" => 3,
    "done" => 4,
    "failed" => 4,
    "canceled" => 4
  }

  @active_phases ~w(queued reading working)
  @terminal_phases ~w(done failed canceled)
  @media_tools ~w(image.generate video.generate)

  def ttl_ms, do: @ttl_ms
  def max_salix_ttl_ms, do: @max_salix_ttl_ms
  def tick_ms, do: @tick_ms

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Starts (or idempotently returns an existing active) AI activity on
  `{group_id, board_id}` and broadcasts an `ai_activity` frame on PubSub.
  """
  @spec start(String.t(), String.t(), map(), pid() | nil) :: {:ok, map()} | {:error, term()}
  def start(group_id, board_id, attrs, owner_pid \\ SystemsRuntime.Proc.self())
      when is_binary(group_id) and is_binary(board_id) and is_map(attrs) do
    if running?() do
      SystemsClock.call(__MODULE__, {:start, group_id, board_id, attrs, owner_pid}, 5_000)
    else
      {:error, :not_started}
    end
  end

  @doc """
  Advances an active AI activity to a later phase (`reading`, `working`),
  incrementing `seq` and broadcasting the updated `ai_activity` frame.
  """
  @spec update_phase(String.t(), String.t(), String.t(), String.t(), map()) ::
          {:ok, map()} | {:error, term()}
  def update_phase(group_id, board_id, id, phase, extra \\ %{})
      when is_binary(group_id) and is_binary(board_id) and is_binary(id) and is_binary(phase) and
             is_map(extra) do
    if running?() do
      SystemsClock.call(__MODULE__, {:update_phase, group_id, board_id, id, phase, extra}, 5_000)
    else
      {:error, :not_started}
    end
  end

  @doc """
  Terminates an active AI activity (`done`, `failed`, or `canceled`), frees its
  `lane` and `color_index`, and broadcasts the terminal `ai_activity` frame.

  When `owner_pid` is provided and the active entry is owned by a different
  process, the call is ignored so duplicate concurrent requests with the same
  `client_request_id` cannot prematurely cancel the original owner's activity.
  """
  @spec finish(String.t(), String.t(), String.t(), String.t(), pid() | nil) :: :ok
  def finish(group_id, board_id, id, terminal_phase, owner_pid \\ nil)
      when is_binary(group_id) and is_binary(board_id) and is_binary(id) and
             terminal_phase in @terminal_phases and (is_pid(owner_pid) or is_nil(owner_pid)) do
    if running?() do
      SystemsClock.call(
        __MODULE__,
        {:finish, group_id, board_id, id, terminal_phase, owner_pid},
        5_000
      )
    else
      :ok
    end
  end

  @doc "Runs one TTL renewal/expiry sweep synchronously (used by tests when periodic tick is disabled)."
  @spec sweep() :: :ok
  def sweep do
    if running?() do
      SystemsClock.call(__MODULE__, :sweep, 5_000)
    else
      :ok
    end
  end

  @doc "Waits until all queued casts and in-flight async enrichment/liveness tasks have settled."
  @spec drain() :: :ok
  def drain do
    if running?() do
      SystemsClock.call(__MODULE__, :drain, 5_000)
    else
      :ok
    end
  end

  @doc """
  Triggers asynchronous enrichment for any unenriched Salix tool activities on
  `{group_id, board_id}` when a late-joining viewer connects.
  """
  @spec ensure_board_enriched(String.t(), String.t()) :: :ok
  def ensure_board_enriched(group_id, board_id)
      when is_binary(group_id) and is_binary(board_id) do
    if running?() and has_active_for_board?(group_id, board_id) do
      GenServer.cast(__MODULE__, {:ensure_board_enriched, group_id, board_id})
    end

    :ok
  end

  def ensure_board_enriched(_, _), do: :ok

  @doc """
  Returns all currently active, non-expired AI activities on `{group_id, board_id}`
  sorted deterministically by `{started_at_ms, id}` (for `hello.activities`).
  Uses the O(k_board) secondary board index without scanning the full table.
  """
  @spec list_active(String.t(), String.t()) :: [map()]
  def list_active(group_id, board_id) when is_binary(group_id) and is_binary(board_id) do
    if table_ready?() do
      now = SystemsClock.system_time(:millisecond)

      lookup_board_entries(group_id, board_id)
      |> Enum.reduce([], fn {_key, entry}, acc ->
        if entry.activity["expires_at_ms"] > now do
          [entry.activity | acc]
        else
          acc
        end
      end)
      |> Enum.sort_by(fn act -> {act["started_at_ms"], act["id"]} end)
    else
      []
    end
  end

  def list_active(_, _), do: []

  @doc "Alias for `list_active/2` backed by the O(k_board) secondary board index."
  @spec list_for_board(String.t(), String.t()) :: [map()]
  def list_for_board(group_id, board_id), do: list_active(group_id, board_id)

  @doc "O(k_board) ETS-indexed count of currently active, non-expired AI activities on a board."
  @spec active_count(String.t(), String.t()) :: non_neg_integer()
  def active_count(group_id, board_id) when is_binary(group_id) and is_binary(board_id) do
    if table_ready?() do
      now = SystemsClock.system_time(:millisecond)

      lookup_board_entries(group_id, board_id)
      |> Enum.count(fn {_key, entry} -> entry.activity["expires_at_ms"] > now end)
    else
      0
    end
  end

  def active_count(_, _), do: 0

  @doc "Alias for `active_count/2` backed by the O(k_board) secondary board index."
  @spec count_for_board(String.t(), String.t()) :: non_neg_integer()
  def count_for_board(group_id, board_id), do: active_count(group_id, board_id)

  @doc "O(k_board) ETS-indexed check for whether a board has any active, non-expired AI activity."
  @spec has_active_for_board?(String.t(), String.t()) :: boolean()
  def has_active_for_board?(group_id, board_id)
      when is_binary(group_id) and is_binary(board_id) do
    if table_ready?() do
      now = SystemsClock.system_time(:millisecond)

      lookup_board_entries(group_id, board_id)
      |> Enum.any?(fn {_key, entry} -> entry.activity["expires_at_ms"] > now end)
    else
      false
    end
  end

  def has_active_for_board?(_, _), do: false

  @doc """
  Requests remote cluster nodes' trackers (via `:pg`) to push any active
  activities for `{group_id, board_id}` to `requester_pid`.
  """
  @spec sync_remote_activities(String.t(), String.t(), pid()) :: :ok
  def sync_remote_activities(group_id, board_id, requester_pid)
      when is_binary(group_id) and is_binary(board_id) and is_pid(requester_pid) do
    pg_scope = CommaWeb.WhiteboardRealtimeSocket.pg_scope()

    if SystemsRuntime.Proc.whereis(pg_scope) != nil do
      me_node = SystemsRuntime.Proc.node()

      pg_scope
      |> :pg.get_members(@pg_group)
      |> Enum.reject(&(SystemsRuntime.Proc.node(&1) == me_node))
      |> Enum.each(fn remote_pid ->
        _ =
          SystemsRuntime.Proc.send_nosuspend(
            remote_pid,
            {:wb_ai_sync, group_id, board_id, requester_pid}
          )
      end)
    end

    :ok
  end

  def sync_remote_activities(_, _, _), do: :ok

  @doc """
  Bridges `SalixAgent` `{:activity, act}` events onto the canonical task
  whiteboard (`wb_<conversation_id>`).

  Strictly non-blocking and O(1) in-memory on the caller (SalixAgent Actor) stack:
  performs zero DB queries, zero cross-service RPCs, and zero `GenServer.call`s.
  Unrelated events return `:ok` immediately. Media start events are cast to the
  tracker to record a lightweight ETS entry; DB enrichment is deferred to an
  async supervised task only when the board has active WebSocket subscribers.
  """
  @spec on_salix_activity(map()) :: :ok
  def on_salix_activity(act) when is_map(act) do
    if running?() do
      group_id = blank_to_nil(field(act, "agent_group_id", :agent_group_id))
      conversation_id = blank_to_nil(field(act, "conversation_id", :conversation_id))
      agent_id = blank_to_nil(field(act, "agent_id", :agent_id))
      session_id = blank_to_nil(field(act, "session_id", :session_id))
      phase = field(act, "phase", :phase)
      status = field(act, "status", :status)
      tool_name = field(act, "tool_name", :tool_name)

      session_tracked? =
        is_binary(agent_id) and is_binary(session_id) and table_ready?() and
          :ets.member(@salix_session_index, {agent_id, session_id})

      cond do
        is_binary(group_id) and is_binary(conversation_id) and
          phase == "execution" and status == "running" and tool_name in @media_tools ->
          board_id = Whiteboards.canonical_task_board_id(conversation_id)
          GenServer.cast(__MODULE__, {:salix_start, group_id, board_id, act})
          :ok

        session_tracked? and status in ["failed", "canceled"] ->
          GenServer.cast(
            __MODULE__,
            {:salix_session_terminal, agent_id, session_id, status, act}
          )

          :ok

        session_tracked? and phase == "execution" and status == "completed" ->
          GenServer.cast(
            __MODULE__,
            {:salix_session_terminal, agent_id, session_id, "done", act}
          )

          :ok

        session_tracked? and phase in ["idle", "thinking", "messaging"] ->
          GenServer.cast(__MODULE__, {:salix_session_done, agent_id, session_id})
          :ok

        is_binary(group_id) and is_binary(conversation_id) ->
          board_id = Whiteboards.canonical_task_board_id(conversation_id)

          cond do
            phase == "execution" and status == "completed" ->
              if tool_name in @media_tools or has_active_for_board?(group_id, board_id) do
                GenServer.cast(__MODULE__, {:salix_finish_tool, group_id, board_id, act, "done"})
              end

              :ok

            status in ["failed", "canceled"] ->
              if has_active_for_board?(group_id, board_id) do
                GenServer.cast(__MODULE__, {:salix_terminal, group_id, board_id, act, status})
              end

              :ok

            phase in ["idle", "thinking", "messaging"] ->
              if has_active_for_board?(group_id, board_id) do
                GenServer.cast(__MODULE__, {:salix_idle, group_id, board_id, act})
              end

              :ok

            true ->
              :ok
          end

        true ->
          :ok
      end
    else
      :ok
    end
  end

  def on_salix_activity(_), do: :ok

  @doc """
  Formats a concise `action_label`: empty string for `remove_bg` / `upscale` /
  `split_layers`, or trimmed to at most 6 CJK grapheme clusters / 16 ASCII characters.
  """
  @spec concise_action_label(String.t() | nil, String.t() | nil) :: String.t()
  def concise_action_label(worker_kind, _raw)
      when worker_kind in ["remove_bg", "upscale", "split_layers"],
      do: ""

  def concise_action_label(_worker_kind, raw) when is_binary(raw) do
    cleaned =
      raw
      |> String.replace(~r/\s+/u, " ")
      |> String.trim()

    if cleaned == "" do
      ""
    else
      limit =
        if Regex.match?(
             ~r/[\x{2E80}-\x{9FFF}\x{3400}-\x{4DBF}\x{F900}-\x{FAFF}\x{AC00}-\x{D7AF}]/u,
             cleaned
           ) do
          @max_cjk_graphemes
        else
          @max_ascii_graphemes
        end

      cleaned
      |> String.graphemes()
      |> Enum.take(limit)
      |> Enum.join()
      |> String.trim_trailing()
    end
  end

  def concise_action_label(_worker_kind, _raw), do: ""

  @doc "Default OKLCH palette index (0..7) for a worker kind and label."
  @spec default_color_index(String.t() | nil, String.t() | nil) :: 0..7
  def default_color_index("image_model", _label), do: 0
  def default_color_index("upscale", _label), do: 1
  def default_color_index("video_model", _label), do: 2
  def default_color_index("remove_bg", _label), do: 3
  def default_color_index("split_layers", _label), do: 4

  def default_color_index(_kind, label) when is_binary(label),
    do: rem(:erlang.phash2(label), 8)

  def default_color_index(_kind, _label), do: 0

  ## GenServer callbacks

  @impl GenServer
  def init(_opts) do
    :ets.new(@table, [:named_table, :set, :protected, read_concurrency: true])
    :ets.new(@board_index, [:named_table, :bag, :protected, read_concurrency: true])
    :ets.new(@salix_session_index, [:named_table, :bag, :protected, read_concurrency: true])

    pg_scope = CommaWeb.WhiteboardRealtimeSocket.pg_scope()

    if SystemsRuntime.Proc.whereis(pg_scope) != nil do
      :ok = :pg.join(pg_scope, @pg_group, SystemsRuntime.Proc.self())
    end

    {:ok,
     %{
       monitors: %{},
       tick_ref: nil,
       probing: MapSet.new(),
       enriching: MapSet.new(),
       task_monitors: %{},
       drain_waiters: []
     }}
  end

  @impl GenServer
  def handle_call({:start, group_id, board_id, attrs, owner_pid}, _from, state) do
    now = SystemsClock.system_time(:millisecond)
    id = extract_id(attrs)
    key = {{group_id, board_id}, id}

    case lookup_live_entry(key, now, state) do
      {:live, existing, state} ->
        {:reply, {:ok, existing.activity}, state}

      {:missing, state} ->
        worker = normalize_worker(field(attrs, "worker", :worker))
        source_node_id = blank_to_nil(field(attrs, "source_node_id", :source_node_id))
        node_id = blank_to_nil(field(attrs, "node_id", :node_id))
        raw_phase = field(attrs, "phase", :phase)

        phase =
          cond do
            raw_phase in @active_phases -> raw_phase
            is_binary(source_node_id) -> "reading"
            true -> "working"
          end

        lane = allocate_lane(group_id, board_id, source_node_id, now)
        color_index = allocate_color_index(group_id, board_id, worker, now)

        action_label =
          concise_action_label(worker["kind"], field(attrs, "action_label", :action_label))

        requester = normalize_requester(field(attrs, "requester", :requester))
        source_kind = field(attrs, "source_kind", :source_kind) || :generic
        response_id = blank_to_nil(field(attrs, "response_id", :response_id))
        agent_id = blank_to_nil(field(attrs, "agent_id", :agent_id))
        session_id = blank_to_nil(field(attrs, "session_id", :session_id))

        activity = %{
          "id" => id,
          "seq" => 1,
          "phase" => phase,
          "source_node_id" => source_node_id,
          "node_id" => node_id,
          "lane" => lane,
          "color_index" => color_index,
          "worker" => worker,
          "action_label" => action_label,
          "requester" => requester,
          "started_at_ms" => now,
          "expires_at_ms" => now + @ttl_ms
        }

        {monitor_ref, monitors} =
          if is_pid(owner_pid) do
            ref = SystemsRuntime.Proc.monitor(owner_pid)
            {ref, Map.put(state.monitors, ref, key)}
          else
            {nil, state.monitors}
          end

        entry = %{
          group_id: group_id,
          board_id: board_id,
          id: id,
          owner_pid: owner_pid,
          monitor_ref: monitor_ref,
          source_kind: source_kind,
          response_id: response_id,
          agent_id: agent_id,
          session_id: session_id,
          started_at_ms: now,
          activity: activity
        }

        :ets.insert(@table, {key, entry})
        :ets.insert(@board_index, {{group_id, board_id}, key})

        if source_kind == :salix_tool and is_binary(agent_id) and is_binary(session_id) do
          :ets.insert(@salix_session_index, {{agent_id, session_id}, key})
        end

        broadcast_activity(group_id, board_id, activity, source_kind)

        state = %{state | monitors: monitors} |> ensure_tick_scheduled()
        {:reply, {:ok, activity}, state}
    end
  end

  def handle_call({:update_phase, group_id, board_id, id, phase, extra}, _from, state) do
    now = SystemsClock.system_time(:millisecond)
    key = {{group_id, board_id}, id}

    case lookup_live_entry(key, now, state) do
      {:live, entry, state} ->
        old_phase = entry.activity["phase"]
        old_rank = Map.get(@phase_ranks, old_phase, 0)
        new_rank = Map.get(@phase_ranks, phase, 0)

        cond do
          phase in @terminal_phases ->
            state = finalize_entry(key, entry, phase, state)

            {:reply,
             {:ok,
              Map.merge(entry.activity, %{"phase" => phase, "seq" => entry.activity["seq"] + 1})},
             state}

          phase in @active_phases and new_rank > old_rank ->
            updated_worker =
              case field(extra, "worker", :worker) do
                %{} = w -> normalize_worker(w)
                _ -> entry.activity["worker"]
              end

            updated_node_id =
              case fetch_optional(extra, "node_id", :node_id) do
                {:ok, val} -> blank_to_nil(val)
                :error -> entry.activity["node_id"]
              end

            updated_source_node_id =
              case fetch_optional(extra, "source_node_id", :source_node_id) do
                {:ok, val} -> blank_to_nil(val)
                :error -> entry.activity["source_node_id"]
              end

            updated_action_label =
              case fetch_optional(extra, "action_label", :action_label) do
                {:ok, val} -> concise_action_label(updated_worker["kind"], val)
                :error -> entry.activity["action_label"]
              end

            updated_activity =
              Map.merge(entry.activity, %{
                "seq" => entry.activity["seq"] + 1,
                "phase" => phase,
                "worker" => updated_worker,
                "node_id" => updated_node_id,
                "source_node_id" => updated_source_node_id,
                "action_label" => updated_action_label,
                "expires_at_ms" => now + @ttl_ms
              })

            :ets.insert(@table, {key, %{entry | activity: updated_activity}})
            broadcast_activity(group_id, board_id, updated_activity, entry.source_kind)
            {:reply, {:ok, updated_activity}, state}

          true ->
            {:reply, {:ok, entry.activity}, state}
        end

      {:missing, state} ->
        {:reply, {:error, :not_found}, state}
    end
  end

  def handle_call({:finish, group_id, board_id, id, terminal_phase, caller_pid}, _from, state) do
    key = {{group_id, board_id}, id}

    state =
      case :ets.lookup(@table, key) do
        [{^key, entry}] ->
          if is_pid(caller_pid) and is_pid(entry.owner_pid) and entry.owner_pid != caller_pid do
            state
          else
            finalize_entry(key, entry, terminal_phase, state)
          end

        [] ->
          state
      end

    {:reply, :ok, state}
  end

  def handle_call({:finish_salix_tools, group_id, board_id, scope, terminal_phase}, _from, state) do
    entries = lookup_board_entries(group_id, board_id)

    state =
      Enum.reduce(entries, state, fn {key, entry}, acc ->
        if (entry.source_kind == :salix_tool or String.starts_with?(entry.id, "tool_")) and
             salix_scope_matches?(entry, scope) do
          finalize_entry(key, entry, terminal_phase, acc)
        else
          acc
        end
      end)

    {:reply, :ok, state}
  end

  def handle_call(:sweep, _from, state) do
    {:reply, :ok, run_tick(state)}
  end

  def handle_call(:drain, from, state) do
    if map_size(state.task_monitors) == 0 do
      {:reply, :ok, state}
    else
      {:noreply, %{state | drain_waiters: [from | state.drain_waiters]}}
    end
  end

  @impl GenServer
  def handle_cast({:salix_start, group_id, board_id, act}, state) do
    {:noreply, handle_salix_start(group_id, board_id, act, state)}
  end

  def handle_cast({:salix_finish_tool, group_id, board_id, act, terminal_phase}, state) do
    {:noreply, handle_salix_finish_tool(group_id, board_id, act, terminal_phase, state)}
  end

  def handle_cast({:salix_terminal, group_id, board_id, act, terminal_phase}, state) do
    {:noreply, handle_salix_terminal(group_id, board_id, act, terminal_phase, state)}
  end

  def handle_cast({:salix_idle, group_id, board_id, act}, state) do
    scope = extract_salix_scope(act)
    {:noreply, finish_matching_salix_tools(group_id, board_id, scope, "done", state)}
  end

  def handle_cast({:salix_session_done, agent_id, session_id}, state) do
    {:noreply, handle_salix_session_done(agent_id, session_id, state)}
  end

  def handle_cast({:salix_session_terminal, agent_id, session_id, terminal_phase, act}, state) do
    {:noreply, handle_salix_session_terminal(agent_id, session_id, terminal_phase, act, state)}
  end

  def handle_cast({:ensure_board_enriched, group_id, board_id}, state) do
    state =
      lookup_board_entries(group_id, board_id)
      |> Enum.reduce(state, fn {key, entry}, acc ->
        maybe_schedule_enrichment(key, entry, acc)
      end)

    {:noreply, state}
  end

  @impl GenServer
  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    case Map.pop(state.task_monitors, ref) do
      {{kind, key}, task_monitors} ->
        state =
          state
          |> Map.put(:task_monitors, task_monitors)
          |> clear_inflight_task(kind, key)
          |> maybe_reply_drain_waiters()

        {:noreply, state}

      {nil, _task_monitors} ->
        case Map.pop(state.monitors, ref) do
          {nil, _monitors} ->
            {:noreply, state}

          {key, monitors} ->
            state = %{state | monitors: monitors}

            state =
              case :ets.lookup(@table, key) do
                [{^key, entry}] ->
                  finalize_entry(key, %{entry | monitor_ref: nil}, "canceled", state)

                [] ->
                  state
              end

            {:noreply, state}
        end
    end
  end

  def handle_info({:salix_enriched, key, enriched}, state) when is_map(enriched) do
    state = %{state | enriching: MapSet.delete(state.enriching, key)}
    {:noreply, apply_salix_enrichment(key, enriched, state)}
  end

  def handle_info({:salix_liveness_result, key, alive?}, state) when is_boolean(alive?) do
    state = %{state | probing: MapSet.delete(state.probing, key)}
    {:noreply, apply_salix_liveness(key, alive?, state)}
  end

  def handle_info(:tick, state) do
    {:noreply, run_tick(%{state | tick_ref: nil})}
  end

  def handle_info({:wb_ai_sync, group_id, board_id, requester_pid}, state)
      when is_binary(group_id) and is_binary(board_id) and is_pid(requester_pid) do
    group_id
    |> list_active(board_id)
    |> Enum.each(fn activity ->
      frame = Map.put(activity, "t", "ai_activity")
      _ = SystemsRuntime.Proc.send_nosuspend(requester_pid, {:wb_ai_activity, frame})
    end)

    {:noreply, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  ## SalixAgent activity bridge

  defp handle_salix_start(group_id, board_id, act, state) do
    now = SystemsClock.system_time(:millisecond)
    tool_name = field(act, "tool_name", :tool_name)
    tool_call_id = blank_to_nil(field(act, "tool_call_id", :tool_call_id))
    id = "tool_" <> (tool_call_id || tool_name)
    key = {{group_id, board_id}, id}

    case lookup_live_entry(key, now, state) do
      {:live, existing, state} ->
        if CommaWeb.WhiteboardRealtimeSocket.has_subscribers?(group_id, board_id) do
          maybe_schedule_enrichment(key, existing, state)
        else
          state
        end

      {:missing, state} ->
        scope = extract_salix_scope(act)
        worker_kind = if tool_name == "video.generate", do: "video_model", else: "image_model"
        default_label = if tool_name == "video.generate", do: "Video", else: "Image"
        conversation_id = blank_to_nil(field(act, "conversation_id", :conversation_id))
        participant_id = blank_to_nil(field(act, "participant_id", :participant_id))
        agent_id = blank_to_nil(field(act, "agent_id", :agent_id))
        source_node_id = extract_salix_source_node_id(act)
        requester = extract_salix_requester(act)
        start_phase = if is_binary(source_node_id), do: "reading", else: "working"
        goal = field(act, "goal", :goal)
        worker = %{"kind" => worker_kind, "label" => default_label}
        lane = allocate_lane(group_id, board_id, source_node_id, now)
        color_index = allocate_color_index(group_id, board_id, worker, now)
        action_label = concise_action_label(worker_kind, goal || "")

        activity = %{
          "id" => id,
          "seq" => 1,
          "phase" => start_phase,
          "source_node_id" => source_node_id,
          "node_id" => nil,
          "lane" => lane,
          "color_index" => color_index,
          "worker" => worker,
          "action_label" => action_label,
          "requester" => requester,
          "started_at_ms" => now,
          "expires_at_ms" => now + @ttl_ms
        }

        source_message_ids =
          case field(act, "source_message_ids", :source_message_ids) do
            ids when is_list(ids) -> ids
            _ -> []
          end

        needs_enrich? =
          is_binary(conversation_id) and
            (((is_nil(source_node_id) or is_nil(requester)) and source_message_ids != []) or
               is_binary(participant_id) or is_binary(agent_id))

        entry = %{
          group_id: group_id,
          board_id: board_id,
          id: id,
          owner_pid: nil,
          monitor_ref: nil,
          source_kind: :salix_tool,
          response_id: scope.response_id,
          agent_id: agent_id,
          session_id: scope.session_id,
          started_at_ms: now,
          enriched?: not needs_enrich?,
          enrich_ctx: %{
            conversation_id: conversation_id,
            participant_id: participant_id,
            agent_id: agent_id,
            source_message_ids: source_message_ids,
            default_label: default_label
          },
          activity: activity
        }

        :ets.insert(@table, {key, entry})
        :ets.insert(@board_index, {{group_id, board_id}, key})

        if is_binary(agent_id) and is_binary(scope.session_id) do
          :ets.insert(@salix_session_index, {{agent_id, scope.session_id}, key})
        end

        broadcast_activity(group_id, board_id, activity, :salix_tool)

        state = ensure_tick_scheduled(state)

        if needs_enrich? and
             CommaWeb.WhiteboardRealtimeSocket.has_subscribers?(group_id, board_id) do
          maybe_schedule_enrichment(key, entry, state)
        else
          state
        end
    end
  end

  defp handle_salix_finish_tool(group_id, board_id, act, terminal_phase, state) do
    tool_name = field(act, "tool_name", :tool_name)
    tool_call_id = blank_to_nil(field(act, "tool_call_id", :tool_call_id))

    cond do
      is_binary(tool_call_id) ->
        finish_entry_if_present(
          {{group_id, board_id}, "tool_" <> tool_call_id},
          terminal_phase,
          state
        )

      tool_name in @media_tools ->
        finish_entry_if_present(
          {{group_id, board_id}, "tool_" <> tool_name},
          terminal_phase,
          state
        )

      true ->
        state
    end
  end

  defp handle_salix_terminal(group_id, board_id, act, terminal_phase, state) do
    phase = field(act, "phase", :phase)
    tool_name = field(act, "tool_name", :tool_name)
    tool_call_id = blank_to_nil(field(act, "tool_call_id", :tool_call_id))

    specific_key =
      cond do
        phase == "execution" and is_binary(tool_call_id) ->
          {{group_id, board_id}, "tool_" <> tool_call_id}

        phase == "execution" and tool_name in @media_tools ->
          {{group_id, board_id}, "tool_" <> tool_name}

        true ->
          nil
      end

    case specific_key && :ets.lookup(@table, specific_key) do
      [{^specific_key, entry}] ->
        finalize_entry(specific_key, entry, terminal_phase, state)

      _ ->
        scope = extract_salix_scope(act)
        finish_matching_salix_tools(group_id, board_id, scope, terminal_phase, state)
    end
  end

  defp finish_entry_if_present(key, terminal_phase, state) do
    case :ets.lookup(@table, key) do
      [{^key, entry}] -> finalize_entry(key, entry, terminal_phase, state)
      [] -> state
    end
  end

  defp finish_matching_salix_tools(group_id, board_id, scope, terminal_phase, state) do
    lookup_board_entries(group_id, board_id)
    |> Enum.reduce(state, fn {key, entry}, acc ->
      if (entry.source_kind == :salix_tool or String.starts_with?(entry.id, "tool_")) and
           salix_scope_matches?(entry, scope) do
        finalize_entry(key, entry, terminal_phase, acc)
      else
        acc
      end
    end)
  end

  defp handle_salix_session_done(agent_id, session_id, state) do
    lookup_salix_session_entries(agent_id, session_id)
    |> Enum.reduce(state, fn {key, entry}, acc ->
      if entry.source_kind == :salix_tool or String.starts_with?(entry.id, "tool_") do
        finalize_entry(key, entry, "done", acc)
      else
        acc
      end
    end)
  end

  defp handle_salix_session_terminal(agent_id, session_id, terminal_phase, act, state) do
    entries = lookup_salix_session_entries(agent_id, session_id)
    tool_call_id = blank_to_nil(field(act, "tool_call_id", :tool_call_id))
    tool_name = field(act, "tool_name", :tool_name)

    target_id =
      cond do
        is_binary(tool_call_id) -> "tool_" <> tool_call_id
        tool_name in @media_tools -> "tool_" <> tool_name
        true -> nil
      end

    matching =
      if is_binary(target_id) do
        Enum.filter(entries, fn {_key, entry} -> entry.id == target_id end)
      else
        []
      end

    targets = if matching != [], do: matching, else: entries

    Enum.reduce(targets, state, fn {key, entry}, acc ->
      if entry.source_kind == :salix_tool or String.starts_with?(entry.id, "tool_") do
        finalize_entry(key, entry, terminal_phase, acc)
      else
        acc
      end
    end)
  end

  defp maybe_schedule_enrichment(
         key,
         %{source_kind: :salix_tool, enriched?: false, enrich_ctx: %{} = ctx} = entry,
         state
       ) do
    if MapSet.member?(state.enriching, key) do
      state
    else
      server = SystemsRuntime.Proc.self()
      group_id = entry.group_id
      board_id = entry.board_id
      existing_source = entry.activity["source_node_id"]
      existing_requester = entry.activity["requester"]

      fun = fn ->
        {resolved_source_node_id, resolved_requester} =
          if (is_nil(existing_source) or is_nil(existing_requester)) and
               ctx.source_message_ids != [] do
            resolve_salix_message_context(
              group_id,
              board_id,
              ctx.conversation_id,
              ctx.source_message_ids
            )
          else
            {nil, nil}
          end

        worker_label =
          resolve_salix_worker_label(
            group_id,
            ctx.conversation_id,
            ctx.participant_id,
            ctx.agent_id,
            ctx.default_label
          )

        enriched = %{
          source_node_id: resolved_source_node_id,
          requester: resolved_requester,
          worker_label: worker_label
        }

        _ = SystemsRuntime.Proc.send_nosuspend(server, {:salix_enriched, key, enriched})
      end

      case start_supervised_task(fun) do
        {:ok, ref} ->
          %{
            state
            | enriching: MapSet.put(state.enriching, key),
              task_monitors: Map.put(state.task_monitors, ref, {:enrich, key})
          }

        :error ->
          state
      end
    end
  end

  defp maybe_schedule_enrichment(_key, _entry, state), do: state

  defp apply_salix_enrichment(key, enriched, state) do
    case :ets.lookup(@table, key) do
      [{^key, entry}] ->
        act = entry.activity
        next_source = act["source_node_id"] || enriched[:source_node_id]
        next_requester = act["requester"] || enriched[:requester]

        next_worker =
          case enriched[:worker_label] do
            label when is_binary(label) and label != "" ->
              Map.put(act["worker"], "label", label)

            _ ->
              act["worker"]
          end

        next_phase =
          if is_nil(act["source_node_id"]) and is_binary(next_source) and
               act["phase"] == "working" do
            "reading"
          else
            act["phase"]
          end

        changed? =
          next_source != act["source_node_id"] or
            next_requester != act["requester"] or
            next_worker != act["worker"] or
            next_phase != act["phase"]

        if changed? do
          now = SystemsClock.system_time(:millisecond)

          next_lane =
            if next_source != act["source_node_id"] do
              allocate_lane(entry.group_id, entry.board_id, next_source, now)
            else
              act["lane"]
            end

          updated_activity =
            Map.merge(act, %{
              "seq" => act["seq"] + 1,
              "phase" => next_phase,
              "source_node_id" => next_source,
              "lane" => next_lane,
              "worker" => next_worker,
              "requester" => next_requester
            })

          :ets.insert(@table, {key, %{entry | enriched?: true, activity: updated_activity}})
          broadcast_activity(entry.group_id, entry.board_id, updated_activity, entry.source_kind)
        else
          :ets.insert(@table, {key, %{entry | enriched?: true}})
        end

        state

      [] ->
        state
    end
  end

  defp apply_salix_liveness(key, alive?, state) do
    now = SystemsClock.system_time(:millisecond)

    case :ets.lookup(@table, key) do
      [{^key, entry}] ->
        cond do
          alive? and now - entry.started_at_ms < @max_salix_ttl_ms ->
            renewed =
              Map.merge(entry.activity, %{
                "seq" => entry.activity["seq"] + 1,
                "expires_at_ms" => now + @ttl_ms
              })

            :ets.insert(@table, {key, %{entry | activity: renewed}})
            broadcast_activity(entry.group_id, entry.board_id, renewed, entry.source_kind)
            state

          not alive? ->
            finalize_entry(key, entry, "canceled", state)

          entry.activity["expires_at_ms"] <= now ->
            finalize_entry(key, entry, "canceled", state)

          true ->
            state
        end

      [] ->
        state
    end
  end

  defp start_supervised_task(fun) when is_function(fun, 0) do
    if SystemsRuntime.Proc.whereis(@task_supervisor) != nil do
      case Task.Supervisor.start_child(@task_supervisor, fun) do
        {:ok, pid} -> {:ok, SystemsRuntime.Proc.monitor(pid)}
        _ -> :error
      end
    else
      :error
    end
  end

  defp clear_inflight_task(state, :enrich, key),
    do: %{state | enriching: MapSet.delete(state.enriching, key)}

  defp clear_inflight_task(state, :probe, key),
    do: %{state | probing: MapSet.delete(state.probing, key)}

  defp clear_inflight_task(state, _kind, _key), do: state

  defp maybe_reply_drain_waiters(%{task_monitors: tm, drain_waiters: waiters} = state)
       when map_size(tm) == 0 and waiters != [] do
    Enum.each(waiters, &GenServer.reply(&1, :ok))
    %{state | drain_waiters: []}
  end

  defp maybe_reply_drain_waiters(state), do: state

  defp extract_salix_scope(act) do
    response_id =
      blank_to_nil(field(act, "response_id", :response_id)) ||
        blank_to_nil(field(act, "response_key", :response_key))

    session_id = blank_to_nil(field(act, "session_id", :session_id))
    %{response_id: response_id, session_id: session_id}
  end

  defp salix_scope_matches?(entry, %{response_id: resp_id, session_id: sess_id}) do
    entry_resp = Map.get(entry, :response_id)
    entry_sess = Map.get(entry, :session_id)

    cond do
      is_binary(resp_id) and is_binary(entry_resp) ->
        entry_resp == resp_id

      is_binary(resp_id) ->
        is_nil(entry_resp) and is_binary(sess_id) and entry_sess == sess_id

      is_binary(sess_id) and is_binary(entry_sess) ->
        entry_sess == sess_id

      is_binary(sess_id) ->
        false

      true ->
        is_nil(entry_resp) and is_nil(entry_sess)
    end
  end

  defp extract_salix_source_node_id(act) do
    blank_to_nil(field(act, "source_node_id", :source_node_id)) ||
      blank_to_nil(nested_field(act, "context", "source_node_id")) ||
      blank_to_nil(nested_field(act, "metadata", "source_node_id"))
  end

  defp extract_salix_requester(act) do
    case field(act, "requester", :requester) ||
           nested_field(act, "context", "requester") ||
           nested_field(act, "metadata", "requester") do
      %{} = req ->
        normalize_requester(req)

      _ ->
        user_id =
          blank_to_nil(field(act, "user_id", :user_id)) ||
            blank_to_nil(field(act, "requester_user_id", :requester_user_id)) ||
            blank_to_nil(nested_field(act, "context", "user_id")) ||
            blank_to_nil(nested_field(act, "metadata", "user_id"))

        if is_binary(user_id) do
          name =
            blank_to_nil(field(act, "display_name", :display_name)) ||
              blank_to_nil(field(act, "requester_name", :requester_name)) ||
              blank_to_nil(field(act, "name", :name)) ||
              blank_to_nil(nested_field(act, "context", "display_name")) ||
              blank_to_nil(nested_field(act, "metadata", "display_name"))

          avatar_url =
            blank_to_nil(field(act, "avatar_url", :avatar_url)) ||
              blank_to_nil(nested_field(act, "context", "avatar_url")) ||
              blank_to_nil(nested_field(act, "metadata", "avatar_url"))

          %{"user_id" => user_id, "name" => name, "avatar_url" => avatar_url}
        else
          nil
        end
    end
  end

  defp nested_field(map, parent_key, child_key) when is_map(map) do
    parent =
      case Map.fetch(map, parent_key) do
        {:ok, %{} = val} -> val
        _ -> nil
      end

    if is_map(parent), do: Map.get(parent, child_key), else: nil
  end

  defp resolve_salix_message_context(group_id, board_id, conversation_id, raw_source_ids)
       when is_binary(group_id) and is_binary(board_id) and is_binary(conversation_id) do
    source_ids =
      case raw_source_ids do
        ids when is_list(ids) ->
          ids
          |> Enum.filter(&(is_binary(&1) and String.trim(&1) != ""))
          |> Enum.reverse()
          |> Enum.take(@max_source_message_lookup)

        _ ->
          []
      end

    Enum.reduce_while(source_ids, {nil, nil}, fn msg_id, {node_acc, req_acc} ->
      case safe_get_conversation_message(group_id, conversation_id, msg_id) do
        %{} = msg ->
          next_node = node_acc || extract_source_node_id_from_message(msg)
          next_req = req_acc || extract_requester_from_message(group_id, board_id, msg)

          if is_binary(next_node) and is_map(next_req) do
            {:halt, {next_node, next_req}}
          else
            {:cont, {next_node, next_req}}
          end

        _ ->
          {:cont, {node_acc, req_acc}}
      end
    end)
  rescue
    _ -> {nil, nil}
  catch
    _, _ -> {nil, nil}
  end

  defp resolve_salix_message_context(_group_id, _board_id, _conversation_id, _raw_source_ids),
    do: {nil, nil}

  defp safe_get_conversation_message(group_id, conversation_id, message_id) do
    try do
      case SalixIM.Conversations.get_group_conversation_message(
             group_id,
             conversation_id,
             message_id
           ) do
        {:ok, %{} = msg} -> msg
        _ -> nil
      end
    rescue
      _ -> nil
    catch
      _, _ -> nil
    end
  end

  defp extract_source_node_id_from_message(%{} = msg) do
    text = extract_message_text(msg)

    if is_binary(text) and String.contains?(text, "<whiteboard_selection_context") do
      parse_whiteboard_selection_context(text)
    else
      nil
    end
  end

  defp extract_message_text(%{"content" => content}) when is_binary(content), do: content

  defp extract_message_text(%{"content" => blocks}) when is_list(blocks) do
    blocks
    |> Enum.flat_map(fn
      %{"type" => "text", "text" => t} when is_binary(t) -> [t]
      %{"text" => t} when is_binary(t) -> [t]
      t when is_binary(t) -> [t]
      _ -> []
    end)
    |> Enum.join("\n")
  end

  defp extract_message_text(%{"text" => text}) when is_binary(text), do: text
  defp extract_message_text(_), do: nil

  defp parse_whiteboard_selection_context(text) when is_binary(text) do
    case Regex.run(
           ~r/<whiteboard_selection_context\b[^>]*>(.*?)<\/whiteboard_selection_context>/s,
           text
         ) do
      [_full, inner] ->
        trimmed = String.trim(inner)
        parse_selection_context_json(trimmed) || parse_selection_context_xml(trimmed)

      _ ->
        nil
    end
  end

  defp parse_selection_context_json(trimmed) when is_binary(trimmed) do
    case Jason.decode(trimmed) do
      {:ok, %{} = data} ->
        blank_to_nil(data["source_node_id"]) ||
          first_nonblank_string(data["node_ids"]) ||
          first_node_id(data["nodes"])

      _ ->
        nil
    end
  end

  defp parse_selection_context_xml(trimmed) when is_binary(trimmed) do
    case Regex.run(~r/<node\b[^>]*\bid=["']([^"']+)["']/i, trimmed) do
      [_full, id] -> blank_to_nil(id)
      _ -> nil
    end
  end

  defp first_nonblank_string(list) when is_list(list) do
    Enum.find_value(list, &blank_to_nil/1)
  end

  defp first_nonblank_string(_), do: nil

  defp first_node_id(nodes) when is_list(nodes) do
    Enum.find_value(nodes, fn
      %{} = node -> blank_to_nil(node["id"] || node["node_id"])
      _ -> nil
    end)
  end

  defp first_node_id(_), do: nil

  defp extract_requester_from_message(group_id, board_id, %{} = msg) do
    raw_user_id =
      blank_to_nil(msg["user_id"]) ||
        blank_to_nil(msg["sender_user_id"]) ||
        blank_to_nil(nested_field(msg, "metadata", "user_id"))

    user_id =
      case raw_user_id do
        "current" -> nil
        id -> id
      end

    if is_binary(user_id) do
      direct_name =
        blank_to_nil(msg["display_name"]) ||
          blank_to_nil(msg["user_name"]) ||
          blank_to_nil(msg["sender_name"])

      direct_avatar = blank_to_nil(msg["avatar_url"])

      {name, avatar_url} =
        if is_nil(direct_name) or is_nil(direct_avatar) do
          case safe_get_user(user_id) do
            %{} = user ->
              {
                direct_name || blank_to_nil(user["name"]),
                direct_avatar || build_member_avatar_url(group_id, board_id, user)
              }

            nil ->
              {direct_name, direct_avatar}
          end
        else
          {direct_name, direct_avatar}
        end

      %{
        "user_id" => user_id,
        "name" => name,
        "avatar_url" => avatar_url
      }
    else
      nil
    end
  end

  defp safe_get_user(user_id) when is_binary(user_id) do
    try do
      case Comma.Accounts.get_user(user_id) do
        {:ok, %{} = user} -> user
        _ -> nil
      end
    rescue
      _ -> nil
    catch
      _, _ -> nil
    end
  end

  defp build_member_avatar_url(group_id, board_id, %{
         "id" => user_id,
         "avatar_id" => avatar_id
       })
       when is_binary(group_id) and group_id != "" and is_binary(board_id) and
              board_id != "" and is_binary(user_id) and user_id != "" and
              is_binary(avatar_id) and avatar_id != "" do
    "/v1/comma/whiteboards/#{group_id}/#{board_id}/avatars/#{user_id}/#{avatar_id}"
  end

  defp build_member_avatar_url(_group_id, _board_id, _user), do: nil

  defp resolve_salix_worker_label(
         group_id,
         conversation_id,
         participant_id,
         agent_id,
         default_label
       ) do
    participant =
      if is_binary(group_id) and is_binary(conversation_id) and is_binary(participant_id) do
        safe_get_participant(group_id, conversation_id, participant_id)
      else
        nil
      end

    participant_label =
      if is_map(participant) do
        blank_to_nil(participant["agent_name"]) ||
          blank_to_nil(participant["display_name"]) ||
          blank_to_nil(participant["name"]) ||
          blank_to_nil(nested_field(participant, "payload", "agent_name")) ||
          blank_to_nil(nested_field(participant, "payload", "display_name"))
      else
        nil
      end

    resolved_agent_id =
      agent_id ||
        if is_map(participant), do: blank_to_nil(participant["agent_id"]), else: nil

    label =
      participant_label ||
        if(is_binary(resolved_agent_id), do: safe_get_agent_name(resolved_agent_id), else: nil)

    case label do
      name when is_binary(name) -> String.slice(name, 0, 32)
      _ -> default_label
    end
  end

  defp safe_get_participant(group_id, conversation_id, participant_id) do
    try do
      case SalixIM.Conversations.get_group_conversation_participant(
             group_id,
             conversation_id,
             participant_id
           ) do
        {:ok, %{} = participant} -> participant
        _ -> nil
      end
    rescue
      _ -> nil
    catch
      _, _ -> nil
    end
  end

  defp safe_get_agent_name(agent_id) when is_binary(agent_id) do
    try do
      case SalixIM.GroupDirectory.get_agent(agent_id) do
        {:ok, %{} = agent} ->
          blank_to_nil(agent["name"]) || blank_to_nil(agent["display_name"])

        _ ->
          nil
      end
    rescue
      _ -> nil
    catch
      _, _ -> nil
    end
  end

  ## Internal helpers

  defp lookup_live_entry(key, now, state) do
    case :ets.lookup(@table, key) do
      [{^key, entry}] ->
        if entry.activity["expires_at_ms"] > now do
          {:live, entry, state}
        else
          state = finalize_entry(key, entry, "canceled", state)
          {:missing, state}
        end

      [] ->
        {:missing, state}
    end
  end

  defp finalize_entry(key, entry, terminal_phase, state) do
    state =
      case entry.monitor_ref do
        ref when is_reference(ref) ->
          _ = SystemsRuntime.Proc.demonitor(ref, [:flush])
          %{state | monitors: Map.delete(state.monitors, ref)}

        _ ->
          state
      end

    :ets.delete(@table, key)
    :ets.delete_object(@board_index, {{entry.group_id, entry.board_id}, key})

    if is_binary(entry.agent_id) and is_binary(entry.session_id) do
      :ets.delete_object(@salix_session_index, {{entry.agent_id, entry.session_id}, key})
    end

    final_activity =
      Map.merge(entry.activity, %{
        "seq" => entry.activity["seq"] + 1,
        "phase" => terminal_phase
      })

    broadcast_activity(entry.group_id, entry.board_id, final_activity, entry.source_kind)
    maybe_cancel_tick(state)
  end

  defp lookup_board_entries(group_id, board_id) do
    @board_index
    |> :ets.lookup({group_id, board_id})
    |> Enum.flat_map(fn {_board_key, key} ->
      :ets.lookup(@table, key)
    end)
  end

  defp lookup_salix_session_entries(agent_id, session_id) do
    @salix_session_index
    |> :ets.lookup({agent_id, session_id})
    |> Enum.flat_map(fn {_session_key, key} ->
      :ets.lookup(@table, key)
    end)
  end

  defp maybe_cancel_tick(%{tick_ref: ref} = state) when is_reference(ref) do
    if :ets.info(@table, :size) == 0 do
      _ = SystemsClock.cancel_timer(ref)
      %{state | tick_ref: nil}
    else
      state
    end
  end

  defp maybe_cancel_tick(state), do: state

  defp allocate_lane(group_id, board_id, source_node_id, now) do
    used =
      lookup_board_entries(group_id, board_id)
      |> Enum.reduce(MapSet.new(), fn {_key, entry}, acc ->
        act = entry.activity

        if act["expires_at_ms"] > now and act["source_node_id"] == source_node_id do
          MapSet.put(acc, act["lane"])
        else
          acc
        end
      end)

    Stream.iterate(0, &(&1 + 1))
    |> Enum.find(&(not MapSet.member?(used, &1)))
  end

  defp allocate_color_index(group_id, board_id, worker, now) do
    base = default_color_index(worker["kind"], worker["label"])

    used =
      lookup_board_entries(group_id, board_id)
      |> Enum.reduce(MapSet.new(), fn {_key, entry}, acc ->
        act = entry.activity

        if act["expires_at_ms"] > now and is_integer(act["color_index"]) do
          MapSet.put(acc, act["color_index"])
        else
          acc
        end
      end)

    Enum.find_value(0..7, base, fn offset ->
      candidate = rem(base + offset, 8)
      if MapSet.member?(used, candidate), do: nil, else: candidate
    end)
  end

  defp broadcast_activity(group_id, board_id, activity, source_kind) do
    should_broadcast? =
      source_kind != :salix_tool or
        CommaWeb.WhiteboardRealtimeSocket.has_subscribers?(group_id, board_id)

    if should_broadcast? and SystemsRuntime.Proc.whereis(SalixWeb.PubSub) != nil do
      topic = Whiteboards.pubsub_topic(group_id, board_id)
      frame = Map.put(activity, "t", "ai_activity")
      Phoenix.PubSub.broadcast(SalixWeb.PubSub, topic, {:wb_ai_activity, frame})
    end

    :ok
  end

  defp run_tick(state) do
    if :ets.info(@table, :size) == 0 do
      maybe_cancel_tick(state)
    else
      now = SystemsClock.system_time(:millisecond)
      entries = :ets.tab2list(@table)

      state =
        Enum.reduce(entries, state, fn {key, entry}, acc ->
          cond do
            entry.source_kind == :salix_tool ->
              handle_salix_tick_entry(key, entry, now, acc)

            entry.activity["expires_at_ms"] <= now ->
              finalize_entry(key, entry, "canceled", acc)

            is_pid(entry.owner_pid) and SystemsRuntime.Proc.alive?(entry.owner_pid) ->
              renewed =
                Map.merge(entry.activity, %{
                  "seq" => entry.activity["seq"] + 1,
                  "expires_at_ms" => now + @ttl_ms
                })

              :ets.insert(@table, {key, %{entry | activity: renewed}})
              broadcast_activity(entry.group_id, entry.board_id, renewed, entry.source_kind)
              acc

            true ->
              acc
          end
        end)

      if :ets.info(@table, :size) > 0 do
        ensure_tick_scheduled(state)
      else
        maybe_cancel_tick(state)
      end
    end
  end

  defp handle_salix_tick_entry(key, entry, now, state) do
    started_at_ms = entry.started_at_ms
    agent_id = entry.agent_id
    session_id = entry.session_id

    cond do
      is_integer(started_at_ms) and now - started_at_ms >= @max_salix_ttl_ms ->
        finalize_entry(key, entry, "canceled", state)

      is_binary(agent_id) and is_binary(session_id) and not MapSet.member?(state.probing, key) ->
        server = SystemsRuntime.Proc.self()

        fun = fn ->
          alive? = salix_session_running?(agent_id, session_id)
          _ = SystemsRuntime.Proc.send_nosuspend(server, {:salix_liveness_result, key, alive?})
        end

        case start_supervised_task(fun) do
          {:ok, ref} ->
            %{
              state
              | probing: MapSet.put(state.probing, key),
                task_monitors: Map.put(state.task_monitors, ref, {:probe, key})
            }

          :error ->
            if entry.activity["expires_at_ms"] <= now do
              finalize_entry(key, entry, "canceled", state)
            else
              state
            end
        end

      is_binary(agent_id) and is_binary(session_id) and MapSet.member?(state.probing, key) ->
        state

      entry.activity["expires_at_ms"] <= now ->
        finalize_entry(key, entry, "canceled", state)

      true ->
        state
    end
  end

  defp salix_session_running?(agent_id, session_id) do
    try do
      case SalixAgent.ActivitySurface.get_session(agent_id, session_id) do
        %{"phase" => "execution", "status" => "running"} -> true
        %{phase: "execution", status: "running"} -> true
        _ -> false
      end
    rescue
      _ -> false
    catch
      _, _ -> false
    end
  end

  defp ensure_tick_scheduled(%{tick_ref: nil} = state) do
    if SystemsRuntime.get_env(:comma_web, :whiteboard_ai_activity_tick, true) do
      ref = SystemsClock.send_after(SystemsRuntime.Proc.self(), :tick, @tick_ms)
      %{state | tick_ref: ref}
    else
      state
    end
  end

  defp ensure_tick_scheduled(state), do: state

  defp running?, do: SystemsRuntime.Proc.whereis(__MODULE__) != nil

  defp table_ready?,
    do:
      :ets.whereis(@table) != :undefined and
        :ets.whereis(@board_index) != :undefined and
        :ets.whereis(@salix_session_index) != :undefined

  defp extract_id(attrs) do
    case blank_to_nil(field(attrs, "id", :id)) do
      id when is_binary(id) ->
        id

      nil ->
        "act_" <> Base.url_encode64(SystemsRuntime.Proc.random_bytes(8), padding: false)
    end
  end

  defp normalize_worker(%{} = worker) do
    kind = blank_to_nil(field(worker, "kind", :kind)) || "image_model"
    label = blank_to_nil(field(worker, "label", :label)) || "AI"
    %{"kind" => kind, "label" => label}
  end

  defp normalize_worker(_), do: %{"kind" => "image_model", "label" => "AI"}

  defp normalize_requester(%{} = req) do
    user_id = blank_to_nil(field(req, "user_id", :user_id))

    if is_binary(user_id) do
      name =
        blank_to_nil(field(req, "name", :name)) ||
          blank_to_nil(field(req, "display_name", :display_name))

      %{
        "user_id" => user_id,
        "name" => name,
        "avatar_url" => blank_to_nil(field(req, "avatar_url", :avatar_url))
      }
    else
      nil
    end
  end

  defp normalize_requester(_), do: nil

  defp field(map, str_key, atom_key) do
    case Map.fetch(map, str_key) do
      {:ok, val} -> val
      :error -> Map.get(map, atom_key)
    end
  end

  defp fetch_optional(map, str_key, atom_key) do
    case Map.fetch(map, str_key) do
      {:ok, val} -> {:ok, val}
      :error -> Map.fetch(map, atom_key)
    end
  end

  defp blank_to_nil(val) when is_binary(val) do
    case String.trim(val) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp blank_to_nil(_), do: nil
end
