defmodule SalixIM.ChatPresence.InstallationCache do
  @moduledoc false

  use SystemsRuntime.Server

  require Logger

  alias SalixIM.{ChatPresence, ProviderConnects}
  alias SystemsRuntime.ETS

  @ttl_ms 30_000
  @max_entries 4_096

  def start_link(_opts),
    do: SystemsRuntime.Server.start_link(__MODULE__, :ok, name: __MODULE__)

  @impl true
  def init(:ok) do
    ETS.new(__MODULE__, [:named_table, :protected, read_concurrency: true])
    {:ok, %{}}
  end

  def lookup(tenant, group, version) do
    now = now()

    case ETS.lookup(__MODULE__, {tenant, group}) do
      [{_, ^version, _, expires, {:ok, _} = value}] when expires > now -> value
      _ -> :miss
    end
  end

  def load(tenant, group, version) do
    key = {tenant, group}

    case SystemsRuntime.Server.call(__MODULE__, {:reserve, key, version}) do
      {:load, token} ->
        result = ProviderConnects.list_group_coverage_installations(tenant, group)
        SystemsRuntime.Server.call(__MODULE__, {:fill, key, version, token, result})

      result ->
        result
    end
  end

  def changed(record), do: changed(nil, record)

  def changed(previous, record) do
    if ChatPresence.active_installation_key(previous) !=
         ChatPresence.active_installation_key(record) do
      case ChatPresence.record_installation_change(previous, record) do
        :ok -> :ok
        {:error, _} -> Logger.warning("IM coverage installation version write failed")
      end
    end

    :ok
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  @impl true
  def handle_call({:reserve, key, version}, _caller, state) do
    now = now()

    case ETS.lookup(__MODULE__, key) do
      [{^key, ^version, _, expires, {:ok, _} = value}] when expires > now ->
        {:reply, value, state}

      [{^key, ^version, token, expires, :loading}] when expires > now ->
        {:reply, {:load, token}, state}

      _ ->
        if ETS.info(__MODULE__, :size) >= @max_entries do
          ETS.select_delete(__MODULE__, [{{:_, :_, :_, :"$1", :_}, [{:"=<", :"$1", now}], [true]}])
        end

        if ETS.info(__MODULE__, :size) < @max_entries do
          token = make_ref()
          ETS.insert(__MODULE__, {key, version, token, now + @ttl_ms, :loading})
          {:reply, {:load, token}, state}
        else
          {:reply, {:error, :budget_exceeded}, state}
        end
    end
  end

  def handle_call({:fill, key, version, token, result}, _caller, state) do
    case ETS.lookup(__MODULE__, key) do
      [{^key, ^version, ^token, _, {:ok, _} = value}] ->
        {:reply, value, state}

      [{^key, ^version, ^token, _, :loading}] ->
        if match?({:ok, _}, result) do
          ETS.insert(__MODULE__, {key, version, token, now() + @ttl_ms, result})
        end

        {:reply, result, state}

      _ ->
        {:reply, {:error, :coverage_changed}, state}
    end
  end

  defp now, do: SystemsClock.monotonic_time(:millisecond)
end
