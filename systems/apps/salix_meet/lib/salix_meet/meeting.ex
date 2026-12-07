defmodule SalixMeet.Meeting do
  @moduledoc """
  One GenServer per live meeting. It holds
  leadership by CAS-renewing the `meet/{id}/state.json` object on an interval —
  the lease is folded into that object. Other writers (the join outbox,
  delivery) CAS the same object, so renewal fences on the leader's epoch, not on
  its last ETag: a claim by another node changes the epoch, and the process then
  **surrenders** (drops to standby).

  Join is at-most-once through the durable `SalixMeet.JoinDispatch` outbox.
  The Meeting process gates calls on live leadership, while the winning caller
  owns the bounded external runtime call. Replays and re-elections are
  resumable from S3, never from process memory.
  """
  use SystemsRuntime.Server
  require Logger

  alias SalixMeet.Store

  @renew_interval 10_000

  def start_link(opts) do
    id = Keyword.fetch!(opts, :id)
    SystemsRuntime.Server.start_link(__MODULE__, opts, name: via(id))
  end

  @doc "Is this node currently the meeting leader?"
  @spec leader?(String.t()) :: boolean()
  def leader?(id) do
    case SystemsRuntime.Registry.lookup(SalixMeet.Registry, id) do
      [{pid, _}] -> SystemsRuntime.Server.call(pid, :leader?)
      [] -> false
    end
  end

  @doc "Request to join (at most once). Returns the `join_requested_at` timestamp."
  @spec join(String.t()) :: {:ok, integer()} | {:error, term()}
  def join(id) do
    case SystemsRuntime.Registry.lookup(SalixMeet.Registry, id) do
      [{pid, _}] ->
        if SystemsRuntime.Server.call(pid, :leader?),
          do: SalixMeet.JoinDispatch.run(id),
          else: {:error, :not_leader}

      [] ->
        {:error, :not_running}
    end
  end

  @doc "Stops a locally running meeting process on this node, if any."
  @spec stop_local(String.t()) :: :ok
  def stop_local(id) when is_binary(id) and id != "" do
    if SystemsRuntime.Proc.whereis(SalixMeet.Registry) do
      case SystemsRuntime.Registry.lookup(SalixMeet.Registry, id) do
        [{pid, _}] ->
          if SystemsRuntime.Proc.whereis(SalixMeet.MeetingSup) do
            _ = SystemsRuntime.DynamicSupervisor.terminate_child(SalixMeet.MeetingSup, pid)
          else
            _ = SystemsRuntime.Server.stop(pid, :normal, 1_000)
          end

          :ok

        [] ->
          :ok
      end
    else
      :ok
    end
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  @doc "Stops every meeting process for `id` across all connected nodes."
  @spec stop_cluster(String.t()) :: :ok
  def stop_cluster(id) when is_binary(id) and id != "" do
    nodes = [node() | Node.list()]
    _ = :erpc.multicall(nodes, __MODULE__, :stop_local, [id], 5_000)
    :ok
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp via(id), do: {:via, SystemsRuntime.Registry, {SalixMeet.Registry, id}}

  @impl true
  def init(opts) do
    state = %{
      id: Keyword.fetch!(opts, :id),
      node: Keyword.get(opts, :node, to_string(node())),
      interval: Keyword.get(opts, :interval_ms, @renew_interval),
      etag: nil,
      doc: nil,
      live_work_running: false
    }

    {:ok, state, {:continue, :acquire}}
  end

  @impl true
  def handle_continue(:acquire, state), do: {:noreply, tick(state)}

  @impl true
  def handle_info(:tick, state), do: {:noreply, tick(state)}

  def handle_info({:DOWN, _ref, :process, _pid, _reason}, state),
    do: {:noreply, %{state | live_work_running: false}}

  @impl true
  def handle_call(:leader?, _from, state), do: {:reply, leader_held?(state), state}

  defp leader_held?(state), do: state.etag != nil and state.doc["leader_node"] == state.node

  defp tick(state) do
    state = acquire_or_renew(state)
    state = maybe_run_live_work(state)
    SystemsClock.send_after(SystemsRuntime.Proc.self(), :tick, state.interval)
    state
  end

  defp maybe_run_live_work(%{live_work_running: true} = state), do: state

  defp maybe_run_live_work(state) do
    id = state.id

    cond do
      not leader_held?(state) ->
        state

      # Lark holds this bot in the meeting: the leader reads what Lark heard,
      # and the copilot answers what that read brought.
      SalixMeet.LarkBot.live?(state.doc) ->
        spawn_live_work(state, fn ->
          _ = SalixMeet.LarkBot.poll(id)
          if copilot_enabled?(), do: SalixMeet.Ports.Copilot.maybe_speak(id)
        end)

      copilot_enabled?() and active?(state.doc) ->
        spawn_live_work(state, fn -> SalixMeet.Ports.Copilot.maybe_speak(id) end)

      true ->
        state
    end
  end

  defp spawn_live_work(state, work) do
    spawn_monitor(work)
    %{state | live_work_running: true}
  end

  defp active?(doc), do: get_in(doc || %{}, ["state", "status"]) == "active"

  defp copilot_enabled?, do: SystemsRuntime.get_env(:salix_meet, :copilot_enabled, true)

  # Standby: (re)load the state object — resumable across restarts/elections —
  # then try to claim leadership by CAS.
  defp acquire_or_renew(%{etag: nil} = state) do
    case load(state.id) do
      {:ok, _doc, etag} -> claim(%{state | etag: etag})
      {:error, _} -> state
    end
  end

  # Leader: CAS-renew the epoch it holds; a lost epoch surrenders (fail-closed).
  defp acquire_or_renew(state) do
    case Store.renew_leader(state.id, state.node, state.doc["epoch"]) do
      {:ok, doc, etag} ->
        %{state | doc: doc, etag: etag}

      {:error, :lost} ->
        Logger.info("meeting #{state.id}: surrendered leadership (CAS lost)")
        %{state | doc: nil, etag: nil}

      {:error, {:held_by, _, _}} ->
        %{state | doc: nil, etag: nil}

      _ ->
        %{state | doc: nil, etag: nil}
    end
  end

  defp claim(state) do
    case Store.claim_leader(state.id, state.node, state.etag) do
      {:ok, doc, etag} ->
        Logger.info("meeting #{state.id}: leader on #{state.node}")
        %{state | doc: doc, etag: etag}

      _ ->
        %{state | doc: nil, etag: nil}
    end
  end

  # Resumable load: create-once on first sight, otherwise read the existing doc.
  defp load(id) do
    case Store.create_once(id) do
      {:ok, doc, etag} -> {:ok, doc, etag}
      {:error, :exists} -> Store.get(id)
      other -> other
    end
  end
end
