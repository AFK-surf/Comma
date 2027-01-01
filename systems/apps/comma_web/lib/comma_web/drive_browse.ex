defmodule CommaWeb.DriveBrowse do
  @moduledoc """
  Read-only browser access to a Workspace's Comma Drive, for clients that run
  no Synchronicity node of their own (the web client).

  Reads go through the `SalixAgent.Drive` port with the Workspace group's
  Drive binding, the same way the Router's `/drive` mount reads. They serve
  the newest version an attached device or the hosted replica holds of each
  path: with the devices offline, a file one saved moments ago may not be there
  yet. Nothing here writes.

  The caller authorizes the group first (the router requires the owner's full
  Workspace session). Paths are Drive-relative, without a leading slash.

  A tree is one walk of `browse/ls`, which lists one directory per call. The
  walk stops at 2,000 entries, 64 listings or 32 levels, whichever comes
  first, and says so with `truncated: true`; a subdirectory whose listing
  fails is left out the same way. The web client reads a tree when Drive
  opens and when its window regains focus, never on a timer.
  """

  alias SalixAgent.Drive

  @max_entries 2_000
  @max_requests 64
  @max_depth 32
  @max_concurrency 8
  @max_path_bytes 4_096
  @default_max_offline_stat_probes 64

  @type entry :: %{
          required(String.t()) => String.t() | non_neg_integer() | nil
        }

  @doc "Every file and directory of the group's Drive, up to the walk's bounds."
  @spec tree(String.t()) ::
          {:ok, %{String.t() => [entry()] | boolean()}} | {:error, term()}
  def tree(group_id) when is_binary(group_id) do
    impl = Drive.impl()
    list_opts = resolve_list_opts(impl, group_id)
    max_probes = max_offline_stat_probes()
    root_probe_counter = :atomics.new(1, [])

    root_opts =
      if supports_list_opts?(impl) do
        Keyword.merge(list_opts,
          probe_counter: root_probe_counter,
          max_offline_stat_probes: max_probes
        )
      else
        list_opts
      end

    case list_dir(impl, group_id, "", root_opts) do
      {:ok, entries} ->
        root_probes_used = min(:atomics.get(root_probe_counter, 1), max_probes)
        probes_remaining = max(max_probes - root_probes_used, 0)

        budget = %{
          entries: 0,
          requests: 1,
          probes_remaining: probes_remaining,
          truncated: false,
          halted: false,
          list_opts: list_opts
        }

        {acc, next_level, budget} = admit_entries(entries, 0, [], [], budget)
        {acc, budget} = walk_levels(impl, group_id, Enum.reverse(next_level), [], acc, budget)
        truncated = budget.truncated or walk_truncated?(impl, list_opts)

        {:ok, %{"entries" => Enum.reverse(acc), "truncated" => truncated}}

      {:error, _reason} = error ->
        error
    end
  end

  @doc """
  Opens one file for streaming: `{:ok, stream, size}`, where the stream may
  be consumed by any process.
  """
  @spec open_file(String.t(), term()) ::
          {:ok, Enumerable.t(), non_neg_integer() | nil} | {:error, term()}
  def open_file(group_id, path) when is_binary(group_id) do
    with {:ok, path} <- file_path(path) do
      Drive.impl().stream(group_id, path)
    end
  end

  @doc "A file path the walk could have returned, or `{:error, :invalid_path}`."
  @spec file_path(term()) :: {:ok, String.t()} | {:error, :invalid_path}
  def file_path(path)
      when is_binary(path) and path != "" and byte_size(path) <= @max_path_bytes do
    if String.valid?(path) and not String.contains?(path, "\0") and
         Enum.all?(String.split(path, "/"), &(&1 not in ["", ".", ".."])) do
      {:ok, path}
    else
      {:error, :invalid_path}
    end
  end

  def file_path(_path), do: {:error, :invalid_path}

  # Entries of one directory are filtered and sorted deterministically by path,
  # admitted up to the remaining entry budget, and its subdirectories queued
  # for the next breadth-first level. Levels are expanded in bounded concurrent
  # batches of at most `@max_concurrency`, preserving ascending `dir.path`
  # ordering and enforcing the global request, entry, and depth budgets.
  defp admit_entries(entries, depth, acc, next_level, budget) do
    room = max(@max_entries - budget.entries, 0)

    {admitted, rest} =
      entries
      |> Enum.filter(&(&1.kind in ["file", "dir"]))
      |> Enum.sort_by(& &1.path)
      |> Enum.split(room)

    budget = %{
      budget
      | entries: budget.entries + length(admitted),
        truncated: budget.truncated or rest != []
    }

    acc = Enum.reduce(admitted, acc, &[view(&1) | &2])

    {next_level, budget} =
      admitted
      |> Enum.filter(&(&1.kind == "dir"))
      |> Enum.reduce({next_level, budget}, fn dir, {dirs_acc, b} ->
        if depth + 1 > @max_depth do
          {dirs_acc, %{b | truncated: true}}
        else
          {[{dir, depth + 1} | dirs_acc], b}
        end
      end)

    {acc, next_level, budget}
  end

  defp walk_levels(_impl, _group_id, [], [], acc, budget), do: {acc, budget}

  defp walk_levels(_impl, _group_id, _current, _next, acc, %{halted: true} = budget),
    do: {acc, budget}

  defp walk_levels(impl, group_id, [], next_level, acc, budget) do
    walk_levels(impl, group_id, Enum.reverse(next_level), [], acc, budget)
  end

  defp walk_levels(impl, group_id, current_level, next_level, acc, budget) do
    cond do
      budget.entries >= @max_entries or budget.requests >= @max_requests ->
        {acc, %{budget | truncated: true}}

      true ->
        take_n = min(@max_concurrency, @max_requests - budget.requests)
        {batch, rest_level} = Enum.split(current_level, take_n)
        budget = %{budget | requests: budget.requests + length(batch)}

        {batch_results, zero_probe_pass?} =
          fetch_dir_batch(impl, group_id, batch, budget.list_opts, budget.probes_remaining)

        {acc, next_level, budget} =
          Enum.reduce(batch_results, {acc, next_level, budget}, fn
            _item, {acc_in, next_in, %{halted: true} = b_in} ->
              {acc_in, next_in, b_in}

            {{dir, depth}, {:error, {:retryable, :offline_probe_budget_exceeded}}, probes_used},
            {acc_in, next_in, b_in}
            when zero_probe_pass? ->
              b_after_pass1 = %{
                b_in
                | probes_remaining: max(b_in.probes_remaining - probes_used, 0)
              }

              if b_after_pass1.probes_remaining > 0 and b_after_pass1.requests < @max_requests do
                {{_, _}, retry_res, retry_probes} =
                  run_dir_with_probe_budget(
                    impl,
                    group_id,
                    dir,
                    depth,
                    b_after_pass1.list_opts,
                    b_after_pass1.probes_remaining
                  )

                b_after_retry = %{
                  b_after_pass1
                  | requests: b_after_pass1.requests + 1,
                    probes_remaining: max(b_after_pass1.probes_remaining - retry_probes, 0)
                }

                apply_dir_result(retry_res, depth, acc_in, next_in, b_after_retry)
              else
                {acc_in, next_in, %{b_after_pass1 | truncated: true}}
              end

            {{_dir, depth}, result, probes_used}, {acc_in, next_in, b_in} ->
              b_after = %{b_in | probes_remaining: max(b_in.probes_remaining - probes_used, 0)}
              apply_dir_result(result, depth, acc_in, next_in, b_after)
          end)

        walk_levels(impl, group_id, rest_level, next_level, acc, budget)
    end
  end

  defp apply_dir_result({:ok, children}, depth, acc_in, next_in, b_in) do
    admit_entries(children, depth, acc_in, next_in, b_in)
  end

  defp apply_dir_result({:error, reason}, _depth, acc_in, next_in, b_in) do
    if global_upstream_error?(reason) do
      {acc_in, next_in, %{b_in | truncated: true, halted: true}}
    else
      {acc_in, next_in, %{b_in | truncated: true}}
    end
  end

  defp fetch_dir_batch(impl, group_id, [{dir, depth}], list_opts, probes_remaining) do
    {[run_dir_with_probe_budget(impl, group_id, dir, depth, list_opts, probes_remaining)], false}
  end

  defp fetch_dir_batch(impl, group_id, batch, list_opts, _probes_remaining) do
    results =
      batch
      |> SystemsClock.async_stream_nolink(
        fn {dir, depth} ->
          run_dir_with_probe_budget(impl, group_id, dir, depth, list_opts, 0)
        end,
        max_concurrency: @max_concurrency,
        ordered: true,
        timeout: :infinity
      )
      |> Enum.map(fn
        {:ok, result} ->
          result

        {:exit, {reason, stacktrace}} when is_list(stacktrace) ->
          :erlang.raise(:error, reason, stacktrace)

        {:exit, reason} ->
          exit(reason)
      end)

    {results, true}
  end

  defp run_dir_with_probe_budget(impl, group_id, dir, depth, list_opts, max_probes) do
    counter = :atomics.new(1, [])

    dir_opts =
      if supports_list_opts?(impl) do
        Keyword.merge(list_opts,
          probe_counter: counter,
          max_offline_stat_probes: max_probes
        )
      else
        list_opts
      end

    res = list_dir(impl, group_id, dir.path, dir_opts)
    probes_used = min(:atomics.get(counter, 1), max_probes)
    {{dir, depth}, res, probes_used}
  end

  defp max_offline_stat_probes do
    SystemsRuntime.get_env(
      :salix_web,
      :drive_max_offline_stat_probes,
      @default_max_offline_stat_probes
    )
  end

  defp resolve_list_opts(impl, group_id) do
    if Code.ensure_loaded?(impl) and function_exported?(impl, :list_opts, 1),
      do: impl.list_opts(group_id),
      else: []
  end

  defp walk_truncated?(impl, list_opts) do
    list_opts != [] and Code.ensure_loaded?(impl) and
      function_exported?(impl, :walk_truncated?, 1) and
      impl.walk_truncated?(list_opts) == true
  end

  defp supports_list_opts?(impl) do
    Code.ensure_loaded?(impl) and function_exported?(impl, :list, 3)
  end

  defp list_dir(impl, group_id, path, list_opts) do
    if supports_list_opts?(impl),
      do: impl.list(group_id, path, list_opts),
      else: impl.list(group_id, path)
  end

  defp global_upstream_error?({:retryable, :offline_probe_budget_exceeded}), do: false
  defp global_upstream_error?({:retryable, _}), do: true

  defp global_upstream_error?(reason)
       when reason in [
              :no_device_attached,
              :no_cloud_attached,
              :auth,
              :browse_disabled,
              :unavailable,
              :not_configured,
              :drive_not_configured
            ],
       do: true

  defp global_upstream_error?(_reason), do: false

  defp view(entry) do
    %{
      "path" => entry.path,
      "name" => entry.name,
      "kind" => entry.kind,
      "size" => entry.size,
      "modified_at" => entry[:modified_at]
    }
  end
end
