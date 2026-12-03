defmodule SalixIM.ChatPresence.Dashboard do
  @moduledoc """
  Reads coverage for authorized Salix group IDs supplied by BFT.
  Summary reads cache installation coordinates. Detail and refresh resolve live records.
  """

  alias SalixIM.{ChatPresence, ProviderConnects}
  alias SalixIM.ChatPresence.{Aggregate, InstallationCache}
  alias SalixStore.IMChatPresence

  @max_groups 1_000
  @max_installations 2_000
  @concurrency 16
  @read_budget 700
  @refresh_budget 3_000

  def summary(tenant, groups) do
    with {:ok, active} <- cached_installations(tenant, groups) do
      ChatPresence.aggregate(tenant, groups, active, [])
    end
  end

  def chats(tenant, groups, filters) do
    with {:ok, active} <- live_installations(tenant, groups) do
      Aggregate.chats(tenant, groups, active, filters)
    end
  end

  def connections(tenant, group) do
    with {:ok, active} <- live_installations(tenant, [group]) do
      Aggregate.connections(tenant, [group], active)
    end
  end

  def refresh(tenant, groups) do
    with {:ok, connects, _count} <-
           collect(groups, {[], 0}, @refresh_budget, fn group ->
             ProviderConnects.list_group_coverage_connects(tenant, group)
           end) do
      {queued, failed} =
        Enum.reduce(connects, {0, 0}, fn connect, {queued, failed} ->
          case ChatPresence.request_refresh(connect) do
            :ok -> {queued + 1, failed}
            {:error, :observed_only} -> {queued, failed}
            {:error, _reason} -> {queued, failed + 1}
          end
        end)

      {:ok, %{queued: queued, failed: failed}}
    end
  end

  defp cached_installations(tenant, groups) when length(groups) <= @max_groups do
    with {:ok, versions} <- IMChatPresence.installation_versions(tenant, groups) do
      {missing, cached, count} =
        Enum.reduce(groups, {[], [], 0}, fn group, {missing, cached, count} ->
          version = versions[group]

          case InstallationCache.lookup(tenant, group, version) do
            {:ok, records} -> {missing, Enum.reverse(records, cached), count + length(records)}
            :miss -> {[{group, version} | missing], cached, count}
          end
        end)

      with {:ok, records, _count} <-
             collect(missing, {cached, count}, @read_budget, fn {group, version} ->
               InstallationCache.load(tenant, group, version)
             end) do
        {:ok, records}
      end
    end
  end

  defp cached_installations(_tenant, _groups), do: {:error, :budget_exceeded}

  defp live_installations(tenant, groups) when length(groups) <= @max_groups do
    with {:ok, records, _count} <-
           collect(groups, {[], 0}, @read_budget, fn group ->
             ProviderConnects.list_group_coverage_installations(tenant, group)
           end) do
      {:ok, records}
    end
  end

  defp live_installations(_tenant, _groups), do: {:error, :budget_exceeded}

  defp collect([], {records, count}, _budget, _read) when count <= @max_installations,
    do: {:ok, records, count}

  defp collect(groups, {records, count}, budget, read)
       when length(groups) <= @max_groups and count <= @max_installations do
    case SystemsClock.run_bounded(fn -> read_groups(groups, {records, count}, read) end, budget) do
      {:ok, result} -> result
      :timeout -> {:error, :timeout}
      {:exit, _reason} -> {:error, :unavailable}
    end
  end

  defp collect(_groups, _cached, _budget, _read), do: {:error, :budget_exceeded}

  defp read_groups(groups, {records, count}, read) do
    groups
    |> SystemsClock.async_stream(read,
      ordered: false,
      max_concurrency: @concurrency,
      timeout: :infinity
    )
    |> Enum.reduce_while({:ok, records, count}, fn
      {:ok, {:ok, entries}}, {:ok, acc, count}
      when count + length(entries) <= @max_installations ->
        {:cont, {:ok, Enum.reverse(entries, acc), count + length(entries)}}

      {:ok, {:ok, _entries}}, _acc ->
        {:halt, {:error, :budget_exceeded}}

      {:ok, {:error, _} = error}, _acc ->
        {:halt, error}
    end)
  end
end
