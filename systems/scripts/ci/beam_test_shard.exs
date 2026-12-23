# Splits BEAM test files across `mix test` processes by recorded duration.
#
#   elixir scripts/ci/beam_test_shard.exs INDEX COUNT TEST_DIR...
#
# Prints the test files of shard INDEX (1-based) out of COUNT, one per line.
# Every test file under the given directories belongs to exactly one
# shard. Place the longest files first on the least-loaded shard. Use the
# recorded duration or @default_seconds for a new file. Add @file_overhead_seconds
# to each file when balancing shards and jobs, even for a duration of zero.
# Only recorded or default durations determine how many processes to run.
#
# Mix's own `--partitions` deals sorted files round-robin, which puts several
# multi-minute modules on the same process; this keeps the slowest process
# close to the average instead.
#
# Plan the BEAM test jobs for a change:
#
#   elixir scripts/ci/beam_test_shard.exs --plan CHANGED_FILES|--full|--complement SKIPPED_APPS_JSON
#
# CHANGED_FILES lists repository paths, one per line. A path under
# systems/apps/APP selects APP alone: the apps that depend on it run on main,
# which always plans `--full` unless `--complement` names the strict subset of
# apps already verified by Queue CI on this exact commit SHA. Markdown files
# and paths outside systems/ that
# the BEAM tests do not read (clients, other workflows, docs) select nothing.
# Any other path selects every app. Prints the GitHub Actions matrix as JSON.
# The selected apps' recorded test time decides the number of jobs: one per
# @max_partitions processes of @target_seconds each. A partial selection that
# already needs two or more jobs, or covers at least @full_plan_ratio of the
# full suite's recorded test time, promotes to `--full` so Queue CI covers the
# whole suite and push:main can reuse it. Target one process per
# CPU on the largest runner within that budget; when a single-job selection
# already needs an 8-vCPU runner (6-7 shards), fill all @target_partitions
# cores instead of leaving 1-2 CPUs idle. Each group of selected
# apps gets one, and the rest go to the groups with the most time per shard,
# up to one shard per @target_seconds of a group. A shard holds files of one
# group only, so the apps that share a `mix test` VM are the apps that always
# ran together. Each job runs up to @max_partitions shards as concurrent
# `mix test` processes (MIX_TEST_PARTITION 1..N) on one runner, and lasts as
# long as its longest one. Every job gets an even share of each group's
# shards, and the groups' first shards spread across the jobs.
# `shards` lists each process's `INDEX COUNT TEST_DIR...` arguments,
# separated by `;`.
#
# Refresh the timings from the logs of any Systems CI test-beam run:
# SystemsClock.Formatter prints each test file's duration as
# `beam-test-file apps/APP/test/FILE SECONDS`. Durations are measured as the
# jobs run them, concurrent processes on a shared node, so @target_seconds is
# wall time a process spends on its files. Pass the logs of one run only: a
# file's durations across the logs add up. Files absent from the logs keep
# their recorded durations; files no longer in the tree are dropped:
#
#   elixir scripts/ci/beam_test_shard.exs --timings JOB_LOG...
defmodule BeamTestShard do
  @default_seconds 1.0
  @file_overhead_seconds 0.3
  @app_overhead_seconds 1.0
  @target_seconds 95
  @target_partitions 8
  @max_partitions 10
  @full_plan_ratio 0.75
  @systems_dir Path.expand("../..", __DIR__)

  defp systems_dir, do: System.get_env("BEAM_TEST_SHARD_SYSTEMS_DIR", @systems_dir)
  defp apps_dir, do: Path.join(systems_dir(), "apps")
  defp timings_path, do: Path.join(systems_dir(), "scripts/ci/beam_test_timings.json")

  # Paths outside an umbrella app that can change a BEAM test result: the rest
  # of systems/, the build and CI inputs of the BEAM jobs, and Storage's MinIO.
  @beam_inputs ~r{^(systems/|\.github/actions/|\.github/scripts/|\.github/workflows/systems-ci\.yml$|scripts/synch-lock\.sh$|selfhost/Storage\.Dockerfile$|Makefile$)}

  @auth_chain_inputs ~r{^(?:clients/packages/core/src/(?:session/|testing/|(?:host|session|core|contract|record|index)\.ts$|hosts/(?:mobile|node|utility-protocol)\.ts$)|clients/packages/(?:core-kernel|session-contract)/|clients/packages/test-utils/src/setup-network\.ts$|scripts/test-network-guard\.mjs$|clients/apps/electron/src/main/modules/session/|clients/apps/electron/src/main/(?:secure-store|clock)\.ts$|clients/apps/electron/src/test-support/in-process-core\.ts$|clients/apps/electron/e2e/auth-abuse-chain|clients/scripts/local-auth-abuse-chain\.mjs$|(?:clients/|clients/apps/electron/|clients/packages/core/|clients/packages/i18n/)?package\.json$|pnpm-(?:lock\.yaml|workspace\.yaml)$|\.npmrc$|patches/)}

  @groups [
    {"salix",
     ~w(salix_store salix_agent salix_cluster salix_calendar salix_env salix_media salix_im
        salix_analytics salix_llm salix_meet salix_meet_native salix_voice salix_signal_proto
        salix_signal salix_mcp salix_web)},
    {"product",
     ~w(systems_observability comma comma_log alert_router billing_core comma_core comma_tui
        comma_ssh billing_commerce billing_stripe billing_apple comma_web product_analytics
        systems_clock systems_runtime systems_sim bridge_for_teams_core bridge_for_teams_web)}
  ]

  def main(["--plan", "--full"]), do: plan(:all)

  def main(["--plan", "--complement", skipped_apps_file]) do
    skipped =
      skipped_apps_file
      |> File.read!()
      |> JSON.decode!()

    plan({:complement, skipped})
  end

  def main(["--plan", changed_files]) do
    changed_files
    |> File.read!()
    |> String.split("\n", trim: true)
    |> selected_apps()
    |> plan()
  end

  def main(["--timings" | logs]) when logs != [] do
    recorded =
      logs
      |> Enum.flat_map(&module_durations/1)
      |> Enum.reduce(%{}, fn {file, seconds}, acc ->
        Map.update(acc, file, seconds, &(&1 + seconds))
      end)

    # Only files that still exist: a renamed or deleted test keeps no weight.
    timings =
      recorded_timings()
      |> Map.merge(recorded)
      |> Map.filter(fn {file, _} -> File.regular?(Path.join(systems_dir(), file)) end)

    body =
      timings
      |> Enum.sort()
      |> Enum.map_join(",\n", fn {file, seconds} ->
        ~s(  "#{file}": #{Float.round(seconds, 1)})
      end)

    File.write!(timings_path(), "{\n" <> body <> "\n}\n")
    IO.puts("Recorded #{map_size(recorded)} test files in #{timings_path()}")
  end

  def main(["--batch", dir, shards]) do
    timings = recorded_timings()

    # Validate every selection before publishing any lists to the test step.
    shards
    |> String.split(";")
    |> Enum.map(fn shard -> {shard, select(String.split(shard), timings)} end)
    |> Enum.with_index(1)
    |> Enum.each(fn {{shard, files}, p} ->
      File.write!(Path.join(dir, "shard-#{p}"), [shard, "\n"])
      File.write!(Path.join(dir, "files-#{p}"), files)
    end)
  end

  def main([_, _, _ | _] = args), do: IO.write(select(args, recorded_timings()))

  def main(_args) do
    IO.puts(
      :stderr,
      "usage: beam_test_shard.exs INDEX COUNT TEST_DIR... | --batch DIR SHARDS | --plan CHANGED_FILES|--full|--complement SKIPPED_APPS_JSON | --timings JOB_LOG..."
    )

    System.halt(2)
  end

  defp select(args, timings) do
    args |> select_files(timings) |> Enum.map(&[&1, "\n"])
  end

  defp select_files([index, count | dirs], timings) when dirs != [] do
    {index, ""} = Integer.parse(index)
    {count, ""} = Integer.parse(count)

    unless index in 1..count//1 do
      raise ArgumentError, "shard index #{index} is outside 1..#{count}"
    end

    files = native_files(dirs)

    if files == [] do
      raise ArgumentError, "no test files under #{Enum.join(dirs, " ")}"
    end

    shard =
      files
      |> assign(count, timings)
      |> Map.fetch!(index)

    # An empty file list would make `mix test` run every test path.
    if shard == [] do
      raise ArgumentError, "shard #{index}/#{count} is empty; lower the shard count"
    end

    Enum.sort(shard)
  end

  defp plan(selection) do
    tested = tested_apps()
    grouped = @groups |> Enum.flat_map(fn {_, apps} -> apps end) |> MapSet.new()

    case MapSet.difference(tested, grouped) |> Enum.sort() do
      [] ->
        :ok

      missing ->
        raise ArgumentError, "apps with tests but no BEAM group: #{Enum.join(missing, ", ")}"
    end

    apps =
      case selection do
        :all ->
          tested

        {:complement, skipped} ->
          unless is_list(skipped) and skipped != [] and
                   Enum.all?(skipped, &(is_binary(&1) and &1 != "")) do
            raise ArgumentError, "complement skipped apps must be a non-empty JSON list of strings"
          end

          skip_set = MapSet.new(skipped)

          unless MapSet.size(skip_set) == length(skipped) do
            raise ArgumentError, "complement skipped apps contain duplicates"
          end

          unknown = MapSet.difference(skip_set, tested) |> Enum.sort()

          if unknown != [] do
            raise ArgumentError, "complement skipped apps unknown: #{Enum.join(unknown, ", ")}"
          end

          complement = MapSet.difference(tested, skip_set)

          if MapSet.size(complement) == 0 do
            raise ArgumentError, "complement skipped apps leave no apps to test"
          end

          IO.puts(
            :stderr,
            "complement: skipping #{MapSet.size(skip_set)} app(s) verified by Queue CI, running #{MapSet.size(complement)} remaining app(s)"
          )

          complement

        _ ->
          MapSet.intersection(selection, tested)
      end

    timings = recorded_timings()
    selected_groups = build_groups(apps, timings)
    selected_raw = selected_groups |> Enum.map(& &1.raw_load) |> Enum.sum()
    selected_jobs = max(1, ceil(selected_raw / (@target_seconds * @max_partitions)))

    groups =
      if not match?(:all, selection) and not match?({:complement, _}, selection) and
           selected_groups != [] and not MapSet.equal?(apps, tested) do
        all_groups = build_groups(tested, timings)
        full_raw = all_groups |> Enum.map(& &1.raw_load) |> Enum.sum()
        ratio = if full_raw > 0, do: selected_raw / full_raw, else: 0.0

        if selected_jobs >= 2 or ratio >= @full_plan_ratio do
          IO.puts(
            :stderr,
            "selected #{round(selected_raw)}s/#{round(full_raw)}s (#{Float.round(ratio * 100, 1)}%, #{selected_jobs} job(s)): promoting to full plan"
          )

          all_groups
        else
          selected_groups
        end
      else
        selected_groups
      end

    total = groups |> Enum.map(& &1.raw_load) |> Enum.sum()
    target_jobs = max(1, ceil(total / (@target_seconds * @max_partitions)))
    processes = target_jobs * @target_partitions
    filled = fill(groups, processes)

    # A 6-7 shard single job already runs on blacksmith-8vcpu-ubuntu-2404;
    # fill all @target_partitions cores instead of leaving 1-2 CPUs idle.
    filled =
      if target_jobs == 1 and
           Enum.sum(Enum.map(filled, & &1.count)) in 6..(@target_partitions - 1) do
        fill(Enum.map(filled, &%{&1 | most: &1.files}), @target_partitions)
      else
        filled
      end

    shards =
      filled
      |> Enum.sort_by(&(-&1.eff_load / &1.count))
      |> Enum.flat_map(fn %{group: group, dirs: dirs, files: files, eff_load: load, count: count} ->
        IO.puts(:stderr, "#{group}: #{files} files, #{round(load)}s in #{count} shard(s)")
        for index <- 1..count, do: {group, load / count, Enum.join([index, count | dirs], " ")}
      end)

    include =
      case shards do
        [] ->
          []

        shards ->
          jobs = ceil(length(shards) / @max_partitions)

          shards
          |> pack(jobs)
          |> Enum.with_index(1)
          |> Enum.map(fn {{job_load, job_shards}, index} ->
            auth_chain =
              Enum.any?(job_shards, fn shard ->
                args = String.split(shard)

                "apps/comma_web/test" in Enum.drop(args, 2) and
                  "apps/comma_web/test/auth_abuse_client_chain_test.exs" in select_files(
                    args,
                    timings
                  )
              end)

            IO.puts(:stderr, "job #{index}: #{length(job_shards)} shard(s), #{round(job_load)}s")

            %{
              index: index,
              count: jobs,
              partitions: length(job_shards),
              runner: runner(length(job_shards)),
              shards: Enum.join(job_shards, ";"),
              auth_chain: auth_chain
            }
          end)
      end

    IO.puts(JSON.encode!(%{include: include}))
  end

  defp build_groups(apps, timings) do
    for {group, group_apps} <- @groups,
        dirs = for(app <- group_apps, app in apps, do: "apps/#{app}/test"),
        files = native_files(dirs),
        files != [] do
      raw_load = files |> Enum.map(&Map.get(timings, &1, @default_seconds)) |> Enum.sum()
      most = min(length(files), max(1, ceil(raw_load / @target_seconds)))
      eff_load = raw_load + length(files) * @file_overhead_seconds

      %{
        group: group,
        dirs: dirs,
        files: length(files),
        raw_load: raw_load,
        eff_load: eff_load,
        app_overhead: length(dirs) * @app_overhead_seconds,
        most: most,
        count: 1
      }
    end
  end

  defp native_files(dirs) do
    dirs
    |> Enum.flat_map(&Path.wildcard(Path.join(&1, "**/*_test.exs")))
    |> Enum.uniq()
  end

  # Gives the groups shards up to `processes` in all: the next one to the
  # group with the most estimated time per shard that may still take one.
  defp fill(groups, processes) do
    open = Enum.filter(groups, &(&1.count < &1.most))

    if open == [] or Enum.sum(Enum.map(groups, & &1.count)) >= processes do
      groups
    else
      # Each process starts the apps again, even when it runs fewer files.
      # Rank groups by recorded test time rather than file-count overhead:
      # empirical within-job slope across 51192504519/51196168299 is ~0.02s/file,
      # so adding @file_overhead_seconds here over-penalized salix (1,046 files)
      # relative to product (597 files) and picked 9/7 while product ran slower.
      next = Enum.max_by(open, &(&1.raw_load / &1.count + &1.app_overhead))

      groups
      |> Enum.map(&if(&1.group == next.group, do: %{&1 | count: &1.count + 1}, else: &1))
      |> fill(processes)
    end
  end

  # `{group, seconds, shard}` triples, longest group first, into `count` jobs.
  # Every job takes `div(k, count)` of a group's k shards; the remaining
  # `rem(k, count)` go to as many different jobs with the fewest shards, then
  # the least estimated time, then the lowest index. So a group's shards in two
  # jobs differ by at most one, and so do the jobs' shard counts: `count` jobs
  # of @max_partitions always have room. A group's first shard, its longest
  # file, goes to the job with the fewest first shards, then the least time.
  # A job keeps its shards in the given order. Returns `{seconds, shards}` per
  # job.
  defp pack(shards, count) do
    jobs = Map.new(1..count, &{&1, %{load: 0.0, shards: [], firsts: 0}})

    shards
    |> Enum.chunk_by(&elem(&1, 0))
    |> Enum.reduce(jobs, fn [{_, seconds, _} | _] = group, jobs ->
      extra =
        jobs
        |> Enum.sort_by(fn {index, job} -> {length(job.shards), job.load, index} end)
        |> Enum.take(rem(length(group), count))
        |> MapSet.new(&elem(&1, 0))

      quota =
        Map.new(jobs, fn {index, _} ->
          {index, div(length(group), count) + if(index in extra, do: 1, else: 0)}
        end)

      {first, _} =
        jobs
        |> Enum.filter(fn {index, _} -> quota[index] > 0 end)
        |> Enum.min_by(fn {index, job} -> {job.firsts, job.load, length(job.shards), index} end)

      # Rotate from the first owner so consecutive heavy shards land on different jobs.
      order = Enum.sort_by(1..count, &Integer.mod(&1 - first, count))
      slots = for round <- 1..ceil(length(group) / count), index <- order, quota[index] >= round, do: index

      group
      |> Enum.zip(slots)
      |> Enum.reduce(update_in(jobs[first].firsts, &(&1 + 1)), fn {{_, _, shard}, index}, jobs ->
        Map.update!(jobs, index, &%{&1 | load: &1.load + seconds, shards: [shard | &1.shards]})
      end)
    end)
    |> Enum.sort()
    |> Enum.map(fn {_index, job} -> {job.load, Enum.reverse(job.shards)} end)
  end

  # Blacksmith runners: 2 vCPUs for up to two `mix test` processes, 4 for up
  # to five, 8 for more. The
  # processes keep every CPU busy: on 2026-10-14 the whole suite took 4.7
  # minutes as 5 processes on 4 CPUs and 2.6 minutes as 12 on 8.
  defp runner(partitions) when partitions <= 2, do: "blacksmith-2vcpu-ubuntu-2404"
  defp runner(partitions) when partitions <= 5, do: "blacksmith-4vcpu-ubuntu-2404"
  defp runner(_partitions), do: "blacksmith-8vcpu-ubuntu-2404"

  defp tested_apps do
    apps_dir()
    |> File.ls!()
    |> Enum.filter(&File.dir?(Path.join([apps_dir(), &1, "test"])))
    |> MapSet.new()
  end

  defp selected_apps(paths) do
    Enum.reduce_while(paths, MapSet.new(), fn path, acc ->
      cond do
        String.ends_with?(path, ".md") ->
          {:cont, acc}

        # An app's tests run alone; its code also runs the tests of every app
        # that depends on it.
        match = Regex.run(~r{^systems/apps/([^/]+)/(test/)?}, path) ->
          case match do
            [_, app, "test/"] -> {:cont, MapSet.put(acc, app)}
            [_, app | _] -> {:cont, MapSet.union(acc, with_dependents(app))}
          end

        Regex.match?(@auth_chain_inputs, path) ->
          {:cont, MapSet.put(acc, "comma_web")}

        not Regex.match?(@beam_inputs, path) ->
          {:cont, acc}

        true ->
          IO.puts(:stderr, "#{path} is outside an umbrella app: running every app")
          {:halt, :all}
      end
    end)
  end

  # `app` and every app that depends on it, directly or through others.
  defp with_dependents(app) do
    dependents =
      for dir <- File.ls!(apps_dir()),
          mix = Path.join([apps_dir(), dir, "mix.exs"]),
          File.exists?(mix),
          [_, dep] <- Regex.scan(~r/\{:(\w+),\s*in_umbrella: true/, File.read!(mix)),
          reduce: %{} do
        acc -> Map.update(acc, dep, [dir], &[dir | &1])
      end

    Stream.iterate({MapSet.new([app]), [app]}, fn {seen, frontier} ->
      next = for a <- frontier, d <- Map.get(dependents, a, []), d not in seen, uniq: true, do: d
      {MapSet.union(seen, MapSet.new(next)), next}
    end)
    |> Enum.find(fn {_seen, frontier} -> frontier == [] end)
    |> elem(0)
  end

  defp assign(files, count, timings) do
    bins = Map.new(1..count, &{&1, {0.0, []}})

    files
    |> Enum.map(&{Map.get(timings, &1, @default_seconds) + @file_overhead_seconds, &1})
    |> Enum.sort_by(fn {seconds, file} -> {-seconds, file} end)
    |> Enum.reduce(bins, fn {seconds, file}, bins ->
      {index, {load, members}} = Enum.min_by(bins, fn {index, {load, _}} -> {load, index} end)
      Map.put(bins, index, {load + seconds, [file | members]})
    end)
    |> Map.new(fn {index, {_load, members}} -> {index, members} end)
  end

  defp recorded_timings do
    if File.exists?(timings_path()), do: timings_path() |> File.read!() |> JSON.decode!(), else: %{}
  end

  # SystemsClock.Formatter's `beam-test-file apps/APP/test/FILE SECONDS`.
  defp module_durations(log) do
    log
    |> File.stream!()
    |> Enum.flat_map(fn line ->
      case Regex.run(~r/beam-test-file (apps\/\S+_test\.exs) ([\d.]+)\s*$/, line) do
        [_, file, seconds] -> [{file, elem(Float.parse(seconds), 0)}]
        nil -> []
      end
    end)
  end
end

unless System.get_env("BEAM_TEST_SHARD_NO_MAIN") == "1", do: BeamTestShard.main(System.argv())
