defmodule SalixIM.ChatPresence.Aggregate do
  @moduledoc false

  alias SalixStore.IMChatPresence

  @max_groups 1_000
  @max_installations 2_000
  @max_rows 20_000
  @freshness_seconds 48 * 60 * 60
  @wecom_activity_seconds 30 * 24 * 60 * 60
  @boundary_rank %{"unknown" => 0, "internal" => 1, "external" => 2}

  def aggregate(tenant_id, visible_group_ids, active_installations, opts) do
    budget = Keyword.get(opts, :row_budget, @max_rows)

    if length(visible_group_ids) <= @max_groups and
         length(active_installations) <= @max_installations and budget in 0..@max_rows do
      run_query(tenant_id, visible_group_ids, active_installations, budget)
    else
      {:error, :budget_exceeded}
    end
  end

  defp run_query(tenant_id, groups, active, budget) do
    active = Enum.uniq_by(active, &{&1["connect_id"], &1["installation_generation"]})

    now = SystemsClock.utc_now()
    cutoff = now |> DateTime.add(-@freshness_seconds, :second) |> DateTime.to_naive()

    activity_cutoff =
      now |> DateTime.add(-@wecom_activity_seconds, :second) |> DateTime.to_naive()

    case IMChatPresence.aggregate_input(
           tenant_id,
           Enum.uniq(groups),
           active,
           cutoff,
           activity_cutoff,
           budget
         ) do
      {:ok, %{rows: [[rows, status]]}} when length(rows) <= budget ->
        {:ok, summarize(rows, status, now)}

      {:ok, _} ->
        {:error, :budget_exceeded}

      {:error, _} = error ->
        error
    end
  end

  defp summarize(rows, status, now) do
    rows_by_provider = Enum.group_by(rows, & &1["provider"])

    status_by_provider = Enum.group_by(status, & &1["provider"])

    per_provider =
      (Map.keys(rows_by_provider) ++ Map.keys(status_by_provider))
      |> Enum.uniq()
      |> Enum.sort()
      |> Enum.map(fn provider ->
        provider_rows = Map.get(rows_by_provider, provider, [])
        provider_status = Map.get(status_by_provider, provider, [])
        scopes = provider_rows |> Enum.map(& &1["dedupe_scope"]) |> Enum.uniq()

        stats(provider_rows, provider_status)
        |> Map.merge(%{
          provider: provider,
          dedupe_scope: if(length(scopes) == 1, do: hd(scopes)),
          completeness:
            case provider_status |> Enum.map(& &1["completeness"]) |> Enum.uniq() do
              ["complete"] -> "complete"
              modes -> if("observed_only" in modes, do: "observed_only")
            end
        })
      end)

    completed = for %{"complete_at" => time} <- status, is_integer(time), do: time

    stats(rows, status)
    |> Map.merge(%{
      per_provider: per_provider,
      freshness: %{
        as_of: now,
        last_complete_at: completed |> Enum.min(fn -> nil end) |> from_unix(),
        incomplete_connects: Enum.count(status, &incomplete?/1),
        stale_connects: Enum.count(status, &(&1["complete_at"] && not &1["fresh"])),
        observed_only_connects: Enum.count(status, &(&1["completeness"] == "observed_only"))
      }
    })
  end

  defp stats(rows, status) do
    {bot_rows, shared_rows} = Enum.split_with(rows, &(&1["dedupe_scope"] == "bot"))

    counts =
      shared_rows
      |> Enum.reduce(%{}, fn row, by_key ->
        rank = Map.fetch!(@boundary_rank, row["observed_boundary"])
        Map.update(by_key, row["dedupe_key"], rank, &max(&1, rank))
      end)
      |> Map.values()
      |> Enum.frequencies()

    {lower, upper} =
      bot_rows
      |> Enum.group_by(& &1["provider"])
      |> Enum.reduce({0, 0}, fn {_provider, rows}, {lower, upper} ->
        bot_counts =
          rows
          |> Enum.group_by(&bot_id(&1["dedupe_key"]), & &1["dedupe_key"])
          |> Enum.map(fn {_bot, keys} -> keys |> MapSet.new() |> MapSet.size() end)

        {lower + Enum.max(bot_counts), upper + Enum.sum(bot_counts)}
      end)

    internal = Map.get(counts, 1, 0)
    external = Map.get(counts, 2, 0)
    unknown = Map.get(counts, 0, 0)
    known = internal + external + unknown
    observed_range = %{min: known + lower, max: known + upper}

    exact =
      if lower == upper and Enum.all?(status, &complete?/1) and Enum.all?(rows, & &1["verified"]),
        do: observed_range.min

    %{
      observed_range: observed_range,
      exact_total: exact,
      actual_total_upper_bound: exact,
      buckets: %{
        internal: internal,
        external: external,
        unknown_observed: %{min: unknown + lower, max: unknown + upper}
      }
    }
  end

  defp bot_id(key), do: key |> String.split(":", parts: 3) |> Enum.at(1)

  defp incomplete?(status),
    do:
      is_nil(status["completeness"]) or
        (status["completeness"] == "complete" and
           (is_nil(status["complete_at"]) or status["failed"]))

  defp complete?(status),
    do: status["completeness"] == "complete" and status["fresh"] and not status["failed"]

  defp from_unix(nil), do: nil
  defp from_unix(time), do: DateTime.from_unix!(time, :microsecond)
end
