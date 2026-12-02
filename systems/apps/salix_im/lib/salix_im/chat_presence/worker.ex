defmodule SalixIM.ChatPresence.Worker do
  @moduledoc """
  Registers and retires at most 25 installations per catalog tick. A short
  cluster lease limits the scan to one node. Each node runs at most two
  reconciliations. PostgreSQL claims each installation once across nodes.
  """

  use SystemsRuntime.Server
  require Logger

  alias SalixIM.{ChatPresence, ProviderConnects}
  alias SalixIM.ChatPresence.Slack
  alias SalixStore.{IMChatPresence, Lease, ULID}

  @catalog_interval_ms 60_000
  @catalog_lease_ms 180_000
  @catalog_lease_key "ctl/im_chat_presence/discovery_lease.json"
  @poll_interval_ms 5_000
  @pass_lease_ms 900_000
  @page_size 25
  @max_passes 2
  @task_supervisor SalixIM.ChatPresence.Tasks

  def start_link(opts \\ []),
    do: SystemsRuntime.Server.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(opts) do
    state = %{
      holder: ULID.generate(),
      discovery: nil,
      cleanup: nil,
      tasks: %{},
      catalog_ms: Keyword.get(opts, :catalog_interval_ms, @catalog_interval_ms),
      poll_ms: Keyword.get(opts, :poll_interval_ms, @poll_interval_ms)
    }

    schedule(:catalog, state.catalog_ms)
    schedule(:reconcile, state.poll_ms)
    {:ok, state}
  end

  @impl true
  def handle_info(:catalog, state) do
    state =
      case catalog_with_lease(state) do
        {:ok, next} -> next
        :busy -> %{state | discovery: nil, cleanup: nil}
        {:error, _reason} -> log_failure(state)
      end

    schedule(:catalog, state.catalog_ms)
    {:noreply, state}
  end

  def handle_info(:reconcile, state) do
    # The supervisor can still have tasks from a previous Worker instance.
    occupied =
      max(map_size(state.tasks), length(SystemsRuntime.TaskSupervisor.children(@task_supervisor)))

    tasks = start_due(state.tasks, max(@max_passes - occupied, 0))

    schedule(:reconcile, state.poll_ms)
    {:noreply, %{state | tasks: tasks}}
  end

  def handle_info({ref, _result}, state) when is_map_key(state.tasks, ref) do
    SystemsRuntime.Proc.demonitor(ref, [:flush])
    {:noreply, %{state | tasks: Map.delete(state.tasks, ref)}}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, state)
      when is_map_key(state.tasks, ref) do
    {:noreply, log_failure(%{state | tasks: Map.delete(state.tasks, ref)})}
  end

  defp schedule(_event, nil), do: :ok

  defp schedule(event, delay),
    do: SystemsClock.send_after(SystemsRuntime.Proc.self(), event, delay)

  defp start_due(tasks, 0), do: tasks

  defp start_due(tasks, remaining) do
    case claim_due() do
      {:ok, lease} ->
        task =
          SystemsRuntime.TaskSupervisor.async_nolink(@task_supervisor, fn -> reconcile(lease) end)

        start_due(Map.put(tasks, task.ref, true), remaining - 1)

      :empty ->
        tasks

      {:error, _reason} ->
        Logger.warning("IM chat presence claim failed")
        tasks
    end
  end

  defp claim_due do
    ChatPresence.claim_due(@pass_lease_ms)
  rescue
    _ -> {:error, :store_unavailable}
  end

  defp reconcile(%{"provider" => "slack"} = lease),
    do: Slack.with_pacing(fn -> ChatPresence.reconcile(lease) end)

  defp reconcile(lease), do: ChatPresence.reconcile(lease)

  defp catalog_with_lease(state) do
    # Keep ownership between pages. A missed renewal allows another node to
    # restart its cursor without changing installation schedules.
    case Lease.acquire(@catalog_lease_key, state.holder, ttl_ms: @catalog_lease_ms) do
      {:ok, _lease} ->
        {:ok, %{state | discovery: discover(state.discovery), cleanup: cleanup(state.cleanup)}}

      {:error, {:held_by, _, _}} ->
        :busy

      {:error, _} = error ->
        error
    end
  rescue
    _ -> {:error, :catalog_failed}
  end

  @doc false
  def discover(cursor) do
    case ProviderConnects.list_coverage_connect_page(@page_size, cursor) do
      {:ok, connects, next} ->
        SalixStore.ReadScope.run(fn ->
          Enum.each(connects, fn connect ->
            ChatPresence.project(fn -> ChatPresence.register_connect(connect) end)
          end)
        end)

        next

      {:error, _} ->
        log_failure(cursor)
    end
  end

  @doc false
  def cleanup(cursor) do
    case IMChatPresence.list_installations(cursor, @page_size) do
      {:ok, installations} ->
        SalixStore.ReadScope.run(fn ->
          Enum.each(installations, fn installation ->
            ChatPresence.project(fn -> maybe_retire(installation) end)
          end)
        end)

        if length(installations) == @page_size, do: List.last(installations)["connect_id"]

      {:error, _} ->
        log_failure(cursor)
    end
  end

  defp maybe_retire(installation) do
    expected = installation["installation_generation"]

    with {:ok, connect} <-
           ProviderConnects.get_active_connect_by_id(
             installation["group_id"],
             installation["connect_id"],
             installation["provider"]
           ),
         {:ok, %{"installation_generation" => ^expected}} <- ChatPresence.cft_scope(connect) do
      :ok
    else
      {:error, reason} when reason in [:not_found, :out_of_scope] ->
        IMChatPresence.retire(installation)

      {:ok, _new_generation} ->
        IMChatPresence.retire(installation)

      {:error, _} = error ->
        error
    end
  end

  defp log_failure(state) do
    Logger.warning("IM chat presence worker operation failed")
    state
  end
end
