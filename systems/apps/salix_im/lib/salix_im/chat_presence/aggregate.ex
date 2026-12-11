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

    with {:ok, rows, status, now} <-
           input(tenant_id, visible_group_ids, active_installations, budget, false) do
      {:ok, summarize(rows, status, now)}
    end
  end

  def chats(tenant_id, groups, active, filters) do
    names_since = SystemsRuntime.get_env(:salix_im, :group_coverage_dashboard_names_since)

    with {:ok, rows, status, now} <-
           input(tenant_id, groups, active, @max_rows, true, names_since) do
      matches =
        rows
        |> Enum.group_by(&{&1["provider"], &1["dedupe_key"]})
        |> Enum.sort_by(fn {key, _rows} -> key end)
        |> Enum.map(&chat/1)
        |> Enum.filter(&matches?(&1, filters))

      offset = filters.offset
      {items, overflow} = matches |> Enum.drop(offset) |> Enum.split(50)

      {:ok,
       %{
         items: items,
         next_cursor: if(overflow != [], do: Integer.to_string(offset + length(items))),
         previous_cursor: if(offset > 0, do: Integer.to_string(max(0, offset - 50))),
         summary: filtered_summary(rows, status, now, filters.group_id)
       }}
    end
  end

  def connections(tenant_id, groups, active) do
    with {:ok, rows, status, _now} <- input(tenant_id, groups, active, @max_rows, true) do
      counts =
        rows
        |> Enum.uniq_by(&{&1["connect_id"], &1["dedupe_key"]})
        |> Enum.frequencies_by(& &1["connect_id"])

      unverified =
        for %{"verified" => false, "connect_id" => id} <- rows, into: MapSet.new(), do: id

      {:ok,
       Map.new(status, fn connection ->
         id = connection["connect_id"]

         state =
           cond do
             connection["provider"] in ~w(qq telegram wecom) -> "observed_only"
             connection["failed"] -> "failed"
             is_nil(connection["complete_at"]) -> "pending"
             not connection["fresh"] -> "stale"
             MapSet.member?(unverified, id) -> "pending"
             true -> "synced"
           end

         {id, %{count: Map.get(counts, id, 0), state: state, provider: connection["provider"]}}
       end)}
    end
  end

  defp chat({{provider, _key}, rows}) do
    group_ids = rows |> Enum.map(& &1["group_id"]) |> Enum.uniq() |> Enum.sort()
    name = chat_name(provider, rows)

    boundary =
      if hd(rows)["dedupe_scope"] == "bot" do
        "unknown"
      else
        rows
        |> Enum.map(& &1["observed_boundary"])
        |> Enum.max_by(&Map.fetch!(@boundary_rank, &1))
      end

    %{
      provider: provider,
      boundary: boundary,
      name: name,
      group_ids: group_ids,
      overlap_count: length(group_ids)
    }
  end

  defp chat_name(provider, rows) when provider in ["feishu", "lark"] do
    rows
    |> Enum.filter(&is_binary(&1["dashboard_name"]))
    |> case do
      [] ->
        nil

      named ->
        named
        |> Enum.max_by(&{&1["name_updated_at"] || 0, &1["dashboard_name"]})
        |> Map.fetch!("dashboard_name")
    end
  end

  defp chat_name(_provider, rows) do
    case rows |> Enum.map(& &1["dashboard_name"]) |> Enum.uniq() do
      [name] -> name
      _ -> nil
    end
  end

  defp matches?(chat, filters) do
    (is_nil(filters.group_id) or filters.group_id in chat.group_ids) and
      (is_nil(filters.provider) or filters.provider == chat.provider) and
      (is_nil(filters.boundary) or filters.boundary == chat.boundary)
  end

  defp input(tenant_id, groups, active, budget, detail?, names_since \\ nil) do
    if length(groups) <= @max_groups and
         length(active) <= @max_installations and budget in 0..@max_rows do
      run_query(tenant_id, groups, active, budget, detail?, names_since)
    else
      {:error, :budget_exceeded}
    end
  end

  defp run_query(tenant_id, groups, active, budget, detail?, names_since) do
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
           budget,
           detail?,
           if(names_since, do: DateTime.to_naive(names_since))
         ) do
      {:ok, %{rows: [[rows, status]]}} when length(rows) <= budget ->
        {:ok, rows, status, now}

      {:ok, _} ->
        {:error, :budget_exceeded}

      {:error, _} = error ->
        error
    end
  end

  defp filtered_summary(rows, status, now, nil), do: summarize(rows, status, now)

  defp filtered_summary(rows, status, now, group_id) do
    summarize(
      Enum.filter(rows, &(&1["group_id"] == group_id)),
      Enum.filter(status, &(&1["group_id"] == group_id)),
      now
    )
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
