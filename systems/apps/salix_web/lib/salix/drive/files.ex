defmodule Salix.Drive.Files do
  require SystemsClock

  @moduledoc """
  The Synchronicity control-plane file API, driven with a group's Drive
  binding (`Salix.Drive.Handle`): one directory listing, one path's versions,
  a streamed download, a streamed upload, and a withdrawal, under
  `/api/orgs/<slug>/networks/<network>/browse/...`.

  What the API is, so callers do not expect more of it:

    * Reads answer from the member the control plane picks, usually a user's
      device, or `cloud-1` with the devices offline. A device has not seen a
      write until it syncs, so where a device and `cloud-1` both hold the
      space, a read also compares `cloud-1`'s view: `cloud-1` answers when its
      version is newer or the device has none. A failed answer from one of
      them is served by the other.
    * A write is published as `cloud-1`'s own version of the path. It never
      alters a version a user's device published; where one exists, both are
      visible (divergence) and the newest is selected. Devices see the write
      at their next anti-entropy round, not instantly.
    * A delete withdraws `cloud-1`'s version only. `still_published: true`
      means a user's device still asserts the path, and only that device can
      retract it. Neither that nor `withdrawn: false` is a failure.
    * Bytes per write are capped by the control plane (1 GiB by default), with
      `Content-Length` required, so a streamed upload must know its size.

  Every refusal is classified into one bounded vocabulary (`error/0`), whether
  it arrived as JSON or, from the file route, as plain `code: message`.
  """

  alias Salix.Drive.Handle

  @stream_supervisor Salix.Drive.Files.StreamSupervisor
  @connect_timeout 5_000
  @metadata_retry_delay_ms 150
  @metadata_retry_min_budget_ms 1_000
  @metadata_retry_min_after_sleep_ms @metadata_retry_min_budget_ms - @metadata_retry_delay_ms
  @read_timeout 60_000
  # How long a read waits for the second view. The control plane gives up on a
  # hung tunnel only after 15 s, and every read would wait for it.
  @hosted_view_timeout 5_000
  @walk_timeout 15_000
  @write_timeout 600_000
  # Pages of one directory followed before a listing is cut short.
  @max_list_pages 50
  @max_movable_device_holders 8
  @max_online_device_holders 8
  @max_offline_stat_probes 64
  @offline_probe_budget_slot 3 + @max_online_device_holders
  @walk_truncated_slot 4 + @max_online_device_holders

  @type entry :: %{
          name: String.t(),
          path: String.t(),
          kind: String.t(),
          size: non_neg_integer(),
          mtime_ns: non_neg_integer(),
          versions: non_neg_integer(),
          origin: String.t(),
          root: String.t()
        }

  @type error ::
          {:error,
           :not_found
           | :auth
           | :browse_disabled
           | :hosting_disabled
           | :no_device_attached
           | :no_cloud_attached
           | :precondition
           | :too_large
           | :over_budget
           | {:retryable, term()}
           | {:invalid, term()}}

  @doc """
  Builds walk-scoped options for traversing a directory tree: resolves the
  online space-holder topology once (`GET /browse`), allocates a per-walk
  atomic circuit breaker for failing views (slot 1 = first device leg,
  slot 2 = hosted leg, slots 3..9 = additional device legs), and computes a
  monotonic walk deadline (`deadline_ms`).
  """
  @spec new_walk_opts(Handle.t(), keyword()) :: keyword()
  def new_walk_opts(%Handle{} = drive, opts \\ []) when is_list(opts) do
    walk_timeout_ms =
      Keyword.get(
        opts,
        :walk_timeout,
        SystemsRuntime.get_env(:salix_web, :drive_walk_timeout_ms, @walk_timeout)
      )

    started_ms = SystemsClock.monotonic_time(:millisecond)
    deadline_ms = started_ms + walk_timeout_ms
    browse_timeout = min(@hosted_view_timeout, max(walk_timeout_ms, 1))
    views = resolve_views(drive, browse_timeout, deadline_ms)

    hosted_reader =
      case views do
        {:multi, _devs, hosted_origin} when is_binary(hosted_origin) and hosted_origin != "" ->
          {:ok, hosted_origin}

        _ ->
          :none
      end

    [
      drive_handle: drive,
      views: views,
      hosted_reader: hosted_reader,
      walk_state: :atomics.new(@walk_truncated_slot, []),
      deadline_ms: deadline_ms
    ]
  end

  @doc """
  Returns `true` when any `list/3` call using `opts` hit `@max_list_pages` or
  a stalled duplicate cursor, so callers traversing a tree never report a
  page-capped directory as complete.
  """
  @spec walk_truncated?(keyword()) :: boolean()
  def walk_truncated?(opts) when is_list(opts) do
    case Keyword.get(opts, :walk_state) do
      nil ->
        false

      walk_state ->
        :atomics.info(walk_state).size >= @walk_truncated_slot and
          :atomics.get(walk_state, @walk_truncated_slot) != 0
    end
  end

  @doc """
  The entries of one directory (`""` for the space root), every page followed
  up to a bound. Directories are `kind: "dir"`; a `tombstone` is a path whose
  selected version is a deletion.

  Pass `Files.new_walk_opts(drive)` when walking a tree so `GET /browse` is
  resolved once per walk (capturing all online space holders), failing views
  trip for the rest of the walk, and the walk stops at its monotonic deadline.
  Passing `hosted_reader:` alone is retained only for legacy callers and does
  not pin `device_origin`.
  """
  @spec list(Handle.t(), String.t(), keyword()) :: {:ok, [entry()]} | error()
  def list(%Handle{} = drive, path, opts \\ []) when is_binary(path) and is_list(opts) do
    measured(fn ->
      deadline_ms = Keyword.get(opts, :deadline_ms)
      walk_state = Keyword.get(opts, :walk_state)

      if walk_expired?(deadline_ms) do
        {:error, {:retryable, :walk_timeout}}
      else
        views = views_from_opts(drive, opts, deadline_ms)

        if walk_expired?(deadline_ms) do
          {:error, {:retryable, :walk_timeout}}
        else
          case views do
            {:error, _} = err ->
              err

            {:multi, device_origins, hosted_origin} ->
              budget = offline_probe_budget(walk_state, opts)

              with {:ok, entries} <-
                     list_multi_views(
                       drive,
                       path,
                       device_origins,
                       hosted_origin,
                       walk_state,
                       deadline_ms,
                       budget
                     ) do
                {:ok, Enum.map(entries, &Map.delete(&1, :all))}
              end

            :single ->
              case list_pages(drive, path, [], "", [], 0, deadline_ms) do
                {:ok, %{entries: entries, complete?: complete?}} ->
                  if not complete?, do: mark_walk_truncated(walk_state)
                  {:ok, Enum.map(entries, &Map.delete(&1, :all))}

                {:error, _} = err ->
                  err
              end
          end
        end
      end
    end)
  end

  defp build_legs(device_origins, hosted_origin) do
    Enum.with_index(device_origins, fn orig, idx -> {:device, idx, orig} end) ++
      if(is_binary(hosted_origin) and hosted_origin != "",
        do: [{:hosted, hosted_origin}],
        else: []
      )
  end

  defp leg_slot({:device, 0, _}), do: 1
  defp leg_slot({:hosted, _}), do: 2
  defp leg_slot({:device, idx, _}) when is_integer(idx) and idx >= 1, do: idx + 2

  defp leg_origin({:device, _, orig}), do: orig
  defp leg_origin({:hosted, orig}), do: orig

  defp leg_reader({:hosted, h}, _legs, _walk_state), do: hosted_view(h)

  defp leg_reader({:device, _idx, orig} = leg, legs, walk_state) do
    other_live? =
      Enum.any?(legs, fn other ->
        other != leg and walk_slot_tripped(walk_state, leg_slot(other)) == :not_tripped
      end)

    extra_opts = if other_live?, do: [receive_timeout: @hosted_view_timeout], else: []
    local_view(orig, extra_opts)
  end

  defp offline_probe_budget(walk_state, opts) do
    max_probes =
      Keyword.get(
        opts,
        :max_offline_stat_probes,
        SystemsRuntime.get_env(
          :salix_web,
          :drive_max_offline_stat_probes,
          @max_offline_stat_probes
        )
      )

    case Keyword.get(opts, :probe_counter) do
      counter when counter != nil ->
        {counter, 1, max_probes, false}

      nil ->
        if walk_state != nil and :atomics.info(walk_state).size >= @offline_probe_budget_slot do
          {walk_state, @offline_probe_budget_slot, max_probes, true}
        else
          {:atomics.new(1, []), 1, max_probes, true}
        end
    end
  end

  defp list_multi_views(
         drive,
         path,
         device_origins,
         hosted_origin,
         walk_state,
         deadline_ms,
         budget
       ) do
    legs = build_legs(device_origins, hosted_origin)

    results =
      map_active_legs(legs, walk_state, fn _leg, reader ->
        list_pages(drive, path, reader ++ [all: "1"], "", [], 0, deadline_ms)
      end)

    cond do
      Enum.any?(results, &match?({_leg, {:error, {:retryable, :walk_timeout}}}, &1)) or
          walk_expired?(deadline_ms) ->
        {:error, {:retryable, :walk_timeout}}

      true ->
        case Enum.find_value(results, fn {_leg, res} ->
               if hard_stat_error?(res), do: res, else: nil
             end) do
          {:error, _} = hard_err ->
            hard_err

          nil ->
            any_ok? = Enum.any?(results, &match?({_, {:ok, _}}, &1))

            if any_ok? do
              if Enum.any?(results, fn
                   {_, {:ok, %{complete?: false}}} -> true
                   {_, {:error, reason}} when reason != :not_found -> true
                   {_, {:skipped, _}} -> true
                   _ -> false
                 end) do
                mark_walk_truncated(walk_state)
              end

              for {leg, {:error, reason}} <- results, reason != :not_found do
                trip_walk_slot(walk_state, leg_slot(leg), reason)
              end

              with {:ok, merged} <-
                     merge_multi_entries(drive, legs, results, walk_state, deadline_ms, budget) do
                has_live_entry? = Enum.any?(merged, &(&1.kind != "tombstone"))

                if not has_live_entry? do
                  case non_missing_stat_error(results) do
                    nil -> {:ok, merged}
                    err -> err
                  end
                else
                  {:ok, merged}
                end
              end
            else
              pick_multi_list_error(results)
            end
        end
    end
  end

  defp map_active_legs(legs, walk_state, fun) when is_function(fun, 2) do
    tagged =
      Enum.map(legs, fn leg ->
        case walk_slot_tripped(walk_state, leg_slot(leg)) do
          {:tripped, reason} -> {:skipped, leg, reason}
          :not_tripped -> {:active, leg, leg_reader(leg, legs, walk_state)}
        end
      end)

    active = for {:active, leg, reader} <- tagged, do: {leg, reader}

    active_results =
      case active do
        [] ->
          []

        [{leg, reader}] ->
          [{leg, fun.(leg, reader)}]

        many ->
          many
          |> SystemsClock.async_stream_nolink(
            fn {leg, reader} -> {leg, fun.(leg, reader)} end,
            max_concurrency: length(many),
            ordered: true,
            timeout: :infinity
          )
          |> Enum.map(fn
            {:ok, res} ->
              res

            {:exit, {reason, stacktrace}} when is_list(stacktrace) ->
              :erlang.raise(:error, reason, stacktrace)

            {:exit, reason} ->
              exit(reason)
          end)
      end

    by_leg = Map.new(active_results)

    Enum.map(tagged, fn
      {:skipped, leg, reason} -> {leg, {:skipped, reason}}
      {:active, leg, _reader} -> {leg, Map.fetch!(by_leg, leg)}
    end)
  end

  defp mark_walk_truncated(nil), do: :ok

  defp mark_walk_truncated(walk_state) do
    if :atomics.info(walk_state).size >= @walk_truncated_slot do
      :atomics.put(walk_state, @walk_truncated_slot, 1)
    end

    :ok
  end

  defp entry_versions(%{all: all}) when is_list(all) and all != [], do: all

  defp entry_versions(entry) do
    [
      %{
        root: entry.root,
        kind: entry.kind,
        size: entry.size,
        mtime_ns: entry.mtime_ns,
        seq: 0,
        attestors: if(entry.origin != "", do: [entry.origin], else: [])
      }
    ]
  end

  defp index_ls_results(results) do
    Enum.map(results, fn
      {leg, {:ok, %{entries: entries, complete?: complete?, max_path: max_path}}} ->
        {leg, {:ok, Map.new(entries, &{&1.path, &1}), complete?, max_path}}

      {leg, other} ->
        {leg, other}
    end)
  end

  defp entries_for_ls_path(indexed_results, path) do
    Enum.flat_map(indexed_results, fn
      {leg, {:ok, by_path, _complete?, _max_path}} ->
        case Map.fetch(by_path, path) do
          {:ok, e} -> [{leg, e}]
          :error -> []
        end

      _ ->
        []
    end)
  end

  defp build_ls_path_observations(indexed_results, path) do
    Enum.map(indexed_results, fn
      {leg, {:ok, by_path, complete?, max_path}} ->
        case Map.fetch(by_path, path) do
          {:ok, e} ->
            {leg, {:ok, entry_versions(e), e}}

          :error ->
            if complete? or (is_binary(max_path) and path <= max_path) do
              {leg, {:ok, [], nil}}
            else
              {leg, :unscanned}
            end
        end

      {leg, {:error, :not_found}} ->
        {leg, {:ok, [], nil}}

      {leg, {:error, reason}} ->
        {leg, {:failed, reason}}

      {leg, {:skipped, reason}} ->
        {leg, {:failed, reason}}
    end)
  end

  defp apply_probed_observations(observations, probed_map, _template_entry)
       when map_size(probed_map) == 0,
       do: observations

  defp apply_probed_observations(observations, probed_map, template_entry) do
    Enum.map(observations, fn
      {leg, {:ok, [], nil}} = obs ->
        case Map.fetch(probed_map, leg) do
          {:ok, vs} ->
            synth_raw =
              if is_map(template_entry),
                do: %{template_entry | versions: length(vs)},
                else: nil

            {leg, {:ok, vs, synth_raw}}

          :error ->
            obs
        end

      other ->
        other
    end)
  end

  defp offline_disambiguation_legs(eval, observations) do
    omitted_legs =
      for {leg, {:ok, [], nil}} <- observations, do: leg

    if eval.live_candidates == [] or omitted_legs == [] do
      []
    else
      responded_origins =
        for {leg, {:ok, _vs, _raw}} <- observations,
            orig = leg_origin(leg),
            is_binary(orig) and orig != "",
            into: MapSet.new(),
            do: orig

      unscanned_origins =
        for {leg, :unscanned} <- observations,
            orig = leg_origin(leg),
            is_binary(orig) and orig != "",
            into: MapSet.new(),
            do: orig

      has_offline_attestor? =
        Enum.any?(eval.live_candidates, fn c ->
          Enum.any?(c.effective_attestors, fn a ->
            is_binary(a) and a != "" and
              not MapSet.member?(responded_origins, a) and
              not MapSet.member?(unscanned_origins, a)
          end)
        end)

      if has_offline_attestor?, do: omitted_legs, else: []
    end
  end

  defp disambiguate_offline_path(
         drive,
         entry_path,
         observations,
         omitted_legs,
         legs,
         walk_state,
         deadline_ms,
         {budget_ref, budget_slot, max_probes, mark_on_exceed?},
         template_entry \\ nil
       ) do
    probe_res =
      Enum.reduce_while(omitted_legs, {:ok, %{}}, fn leg, {:ok, probed_acc} ->
        case walk_slot_tripped(walk_state, leg_slot(leg)) do
          {:tripped, reason} ->
            {:halt, {:error, reason}}

          :not_tripped ->
            if :atomics.add_get(budget_ref, budget_slot, 1) > max_probes do
              if mark_on_exceed?, do: mark_walk_truncated(walk_state)
              {:halt, {:error, {:retryable, :offline_probe_budget_exceeded}}}
            else
              reader = leg_reader(leg, legs, walk_state)

              case versions(drive, entry_path, reader, deadline_ms) do
                {:ok, %{versions: vs}} ->
                  {:cont, {:ok, Map.put(probed_acc, leg, vs)}}

                {:error, :not_found} ->
                  {:cont, {:ok, Map.put(probed_acc, leg, [])}}

                {:error, {:retryable, :walk_timeout}} = timeout ->
                  {:halt, timeout}

                {:error, reason} = err ->
                  if not hard_stat_error?(err) do
                    trip_walk_slot(walk_state, leg_slot(leg), reason)
                  end

                  {:halt, err}
              end
            end
        end
      end)

    with {:ok, probed_acc} <- probe_res do
      updated_observations = apply_probed_observations(observations, probed_acc, template_entry)
      new_eval = evaluate_path_versions(updated_observations)
      {:ok, updated_observations, new_eval, probed_acc}
    end
  end

  defp merge_multi_entries(drive, legs, results, walk_state, deadline_ms, budget) do
    indexed_results = index_ls_results(results)

    all_paths =
      indexed_results
      |> Enum.flat_map(fn
        {_leg, {:ok, by_path, _complete?, _max_path}} -> Map.keys(by_path)
        _ -> []
      end)
      |> Enum.uniq()
      |> Enum.sort()

    Enum.reduce_while(all_paths, {:ok, []}, fn path, {:ok, acc} ->
      entries_for_path = entries_for_ls_path(indexed_results, path)

      if Enum.all?(entries_for_path, fn {_leg, e} -> e.kind == "dir" end) do
        {_leg, best_dir} =
          Enum.max_by(entries_for_path, fn {leg, e} ->
            {e.mtime_ns, if(match?({:hosted, _}, leg), do: 1, else: 0), e.root,
             leg_origin(leg) || ""}
          end)

        {:cont, {:ok, [best_dir | acc]}}
      else
        template_entry =
          case entries_for_path do
            [{_leg, e} | _] -> e
            [] -> nil
          end

        observations = build_ls_path_observations(indexed_results, path)
        eval = evaluate_path_versions(observations)

        eval_res =
          case offline_disambiguation_legs(eval, observations) do
            [] ->
              {:ok, eval}

            omitted_legs ->
              with {:ok, _obs, new_eval, _probed} <-
                     disambiguate_offline_path(
                       drive,
                       path,
                       observations,
                       omitted_legs,
                       legs,
                       walk_state,
                       deadline_ms,
                       budget,
                       template_entry
                     ) do
                {:ok, new_eval}
              end
          end

        case eval_res do
          {:error, _} = err ->
            {:halt, err}

          {:ok, final_eval} ->
            case final_eval.live_candidates do
              [_ | _] ->
                winner = pick_live_winner(final_eval.live_candidates)
                raw = winner.raw_entry || template_entry
                v = winner.version

                merged_entry = %{
                  raw
                  | kind: v.kind,
                    size: v.size,
                    mtime_ns: v.mtime_ns,
                    root: v.root,
                    origin: winner.eff_origin
                }

                {:cont, {:ok, [merged_entry | acc]}}

              [] ->
                case Enum.filter(entries_for_path, fn {_leg, e} -> e.kind == "tombstone" end) do
                  [] ->
                    {:cont, {:ok, acc}}

                  tombs ->
                    {_leg, best_tomb} =
                      Enum.max_by(tombs, fn {leg, e} ->
                        {e.mtime_ns, if(match?({:hosted, _}, leg), do: 1, else: 0), e.root,
                         leg_origin(leg) || ""}
                      end)

                    {:cont, {:ok, [best_tomb | acc]}}
                end
            end
        end
      end
    end)
    |> case do
      {:ok, rev_entries} -> {:ok, Enum.reverse(rev_entries)}
      {:error, _} = err -> err
    end
  end

  defp pick_multi_list_error(results) do
    non_not_found =
      Enum.find_value(results, fn
        {_leg, {:error, reason}} when reason != :not_found ->
          if global_fallback_error?(reason), do: {:error, reason}, else: nil

        _ ->
          nil
      end) ||
        Enum.find_value(results, fn
          {_leg, {:error, reason}} when reason != :not_found -> {:error, reason}
          _ -> nil
        end)

    cond do
      non_not_found != nil ->
        non_not_found

      tripped =
          Enum.find_value(results, fn
            {_leg, {:skipped, reason}} -> {:error, reason}
            _ -> nil
          end) ->
        tripped

      true ->
        {:error, :not_found}
    end
  end

  defp walk_slot_tripped(nil, _slot), do: :not_tripped

  defp walk_slot_tripped(walk_state, slot) do
    if slot <= :atomics.info(walk_state).size,
      do: decode_trip_reason(:atomics.get(walk_state, slot)),
      else: :not_tripped
  end

  defp trip_walk_slot(nil, _slot, _reason), do: :ok

  defp trip_walk_slot(walk_state, slot, reason) do
    if slot <= :atomics.info(walk_state).size do
      case encode_trip_reason(reason) do
        0 -> :ok
        code -> :atomics.put(walk_state, slot, code)
      end
    end

    :ok
  end

  defp encode_trip_reason({:retryable, {:status, code}})
       when is_integer(code) and code >= 100 and code <= 999,
       do: 1000 + code

  defp encode_trip_reason({:retryable, :timeout}), do: 1
  defp encode_trip_reason({:retryable, {_struct, :timeout}}), do: 1
  defp encode_trip_reason({:retryable, _}), do: 2
  defp encode_trip_reason(:unavailable), do: 3
  defp encode_trip_reason(:no_device_attached), do: 4
  defp encode_trip_reason(:no_cloud_attached), do: 5
  defp encode_trip_reason(:auth), do: 6
  defp encode_trip_reason(:browse_disabled), do: 7
  defp encode_trip_reason(_), do: 0

  defp decode_trip_reason(0), do: :not_tripped
  defp decode_trip_reason(1), do: {:tripped, {:retryable, :timeout}}
  defp decode_trip_reason(2), do: {:tripped, {:retryable, :unavailable}}
  defp decode_trip_reason(3), do: {:tripped, :unavailable}
  defp decode_trip_reason(4), do: {:tripped, :no_device_attached}
  defp decode_trip_reason(5), do: {:tripped, :no_cloud_attached}
  defp decode_trip_reason(6), do: {:tripped, :auth}
  defp decode_trip_reason(7), do: {:tripped, :browse_disabled}

  defp decode_trip_reason(code) when code >= 1100 and code <= 1999,
    do: {:tripped, {:retryable, {:status, code - 1000}}}

  defp decode_trip_reason(_), do: {:tripped, :unavailable}

  defp walk_expired?(deadline_ms) when is_integer(deadline_ms),
    do: SystemsClock.monotonic_time(:millisecond) >= deadline_ms

  defp walk_expired?(_deadline_ms), do: false

  defp remaining_walk_ms(deadline_ms) when is_integer(deadline_ms),
    do: deadline_ms - SystemsClock.monotonic_time(:millisecond)

  defp remaining_walk_ms(_deadline_ms), do: nil

  defp views_from_opts(drive, opts, deadline_ms) do
    case Keyword.fetch(opts, :views) do
      {:ok, {:multi, devs, hosted}} when is_list(devs) ->
        {:multi, devs, hosted}

      {:ok, {:error, _} = err} ->
        err

      {:ok, {:dual, device_origin, hosted_origin, online_origins}}
      when is_binary(hosted_origin) and hosted_origin != "" and is_list(online_origins) ->
        devs =
          [device_origin | online_origins]
          |> Enum.filter(&(is_binary(&1) and &1 != "" and &1 != hosted_origin))
          |> Enum.uniq()

        {:multi, if(devs == [], do: [device_origin], else: devs), hosted_origin}

      {:ok, {:dual, device_origin, hosted_origin}}
      when is_binary(hosted_origin) and hosted_origin != "" ->
        {:multi, [device_origin], hosted_origin}

      {:ok, :single} ->
        :single

      _ ->
        case Keyword.fetch(opts, :hosted_reader) do
          {:ok, :none} ->
            :single

          {:ok, {:ok, hosted_origin}} when is_binary(hosted_origin) and hosted_origin != "" ->
            {:multi, [Keyword.get(opts, :device_origin)], hosted_origin}

          _ ->
            timeout =
              case remaining_walk_ms(deadline_ms) do
                rem when is_integer(rem) -> min(@hosted_view_timeout, max(rem, 1))
                _ -> @hosted_view_timeout
              end

            resolve_views(drive, timeout, deadline_ms)
        end
    end
  end

  @doc """
  Legacy helper that resolves only the hosted reader origin for `drive` once
  (`GET /browse`). Prefer `Files.new_walk_opts/2`, which also pins
  `device_origin`, trips failing views, and enforces a walk deadline.
  """
  @spec resolve_hosted_reader(Handle.t()) :: {:ok, String.t()} | :none
  def resolve_hosted_reader(%Handle{} = drive) do
    case resolve_views(drive) do
      {:multi, _devs, hosted_origin} when is_binary(hosted_origin) and hosted_origin != "" ->
        {:ok, hosted_origin}

      _ ->
        :none
    end
  end

  @doc """
  Checks whether `path` has at least one live (non-tombstone) child entry.
  Stops on the first page that contains a live entry (one request in the normal
  case), continuing across subsequent pages (up to `@max_list_pages`) only if
  earlier pages contained exclusively tombstones and returned a cursor.
  """
  @spec dir_exists?(Handle.t(), String.t(), keyword()) :: {:ok, boolean()} | error()
  def dir_exists?(%Handle{} = drive, path, opts \\ []) when is_binary(path) and is_list(opts) do
    measured(fn ->
      deadline_ms = Keyword.get(opts, :deadline_ms)
      walk_state = Keyword.get(opts, :walk_state)

      if walk_expired?(deadline_ms) do
        {:error, {:retryable, :walk_timeout}}
      else
        views = views_from_opts(drive, opts, deadline_ms)

        if walk_expired?(deadline_ms) do
          {:error, {:retryable, :walk_timeout}}
        else
          case views do
            {:error, _} = err ->
              err

            {:multi, device_origins, hosted_origin} ->
              budget = offline_probe_budget(walk_state, opts)

              dir_exists_multi?(
                drive,
                path,
                device_origins,
                hosted_origin,
                walk_state,
                deadline_ms,
                budget
              )

            :single ->
              dir_exists_single?(drive, path, [], "", 0, deadline_ms)
          end
        end
      end
    end)
  end

  @doc """
  Resolves the effective selected version of `path` across all online space
  holders using the same selection rules as `read/3`. Returns `{:ok, version}`
  for a live entry, `{:ok, :deleted}` for a winning tombstone or retracted
  version, `{:ok, :none}` when no holder has versions for `path`, or
  `{:error, reason}` on failure.
  """
  @spec effective_stat(Handle.t(), String.t(), keyword()) ::
          {:ok, map() | :deleted | :none} | error()
  def effective_stat(%Handle{} = drive, path, opts \\ [])
      when is_binary(path) and is_list(opts) do
    measured(fn ->
      deadline_ms = Keyword.get(opts, :deadline_ms)
      walk_state = Keyword.get(opts, :walk_state)

      if walk_expired?(deadline_ms) do
        {:error, {:retryable, :walk_timeout}}
      else
        views = views_from_opts(drive, opts, deadline_ms)

        if walk_expired?(deadline_ms) do
          {:error, {:retryable, :walk_timeout}}
        else
          case views do
            {:error, _} = err ->
              err

            {:multi, device_origins, hosted_origin} ->
              effective_stat_multi(
                drive,
                path,
                device_origins,
                hosted_origin,
                walk_state,
                deadline_ms
              )

            :single ->
              case versions(drive, path, [], deadline_ms) do
                {:ok, %{versions: vs}} ->
                  case select_view_version(vs) do
                    nil -> {:ok, :none}
                    %{kind: "tombstone"} -> {:ok, :deleted}
                    top -> {:ok, top}
                  end

                {:error, :not_found} ->
                  {:ok, :none}

                {:error, _} = error ->
                  error
              end
          end
        end
      end
    end)
  end

  @doc """
  Verifies that `path` can be moved off the cloud mount: issues a single
  `GET /browse` discovery request (failing closed on non-200 or transport
  errors), checks all live (non-tombstone) versions across every online space
  holder within a bounded deadline, and fails closed on upstream errors or
  when any live version is published by a user device (or lacks hosted-only
  attestor proof).
  """
  @spec check_movable(Handle.t(), String.t()) ::
          :ok | {:error, :not_found | :device_published | term()}
  def check_movable(%Handle{} = drive, path) when is_binary(path) do
    measured(fn ->
      deadline_ms = SystemsClock.monotonic_time(:millisecond) + @walk_timeout

      with {:ok,
            %{
              writer_origin: writer_origin,
              writer_holds_space?: writer_holds_space?,
              device_origins: device_origins
            }} <- discover_movable(drive, deadline_ms) do
        readers =
          Enum.map(device_origins, &[origin: &1, receive_timeout: @hosted_view_timeout]) ++
            if(writer_holds_space? and is_binary(writer_origin) and writer_origin != "",
              do: [hosted_view(writer_origin)],
              else: []
            )

        readers = if readers == [], do: [[]], else: readers

        with {:ok, all_versions} <- collect_movable_versions(drive, path, readers, deadline_ms) do
          live = Enum.reject(all_versions, &(&1.kind == "tombstone"))

          cond do
            live == [] ->
              {:error, :not_found}

            not (is_binary(writer_origin) and writer_origin != "") ->
              {:error, :device_published}

            Enum.any?(live, fn v ->
              v.attestors == [] or Enum.any?(v.attestors, &(&1 != writer_origin))
            end) ->
              {:error, :device_published}

            true ->
              :ok
          end
        end
      end
    end)
  end

  defp collect_movable_versions(drive, path, readers, deadline_ms) do
    Enum.reduce_while(readers, {:ok, []}, fn reader, {:ok, acc} ->
      case extract_versions_or_empty(versions(drive, path, reader, deadline_ms)) do
        {:ok, vs} -> {:cont, {:ok, acc ++ vs}}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  defp discover_movable(%Handle{} = drive, deadline_ms) do
    result =
      request(drive, :get, "browse",
        receive_timeout: @hosted_view_timeout,
        retry_transient: true,
        deadline_ms: deadline_ms
      )

    if walk_expired?(deadline_ms) do
      {:error, {:retryable, :walk_timeout}}
    else
      case result do
        {:ok, %Req.Response{status: 200, body: %{"devices" => devices} = body}}
        when is_list(devices) ->
          writes = body["writes"]
          writer = if is_map(writes), do: writes["device"], else: nil

          holders =
            Enum.filter(devices, fn device ->
              is_map(device) and is_list(device["spaces"]) and drive.space in device["spaces"]
            end)

          writer_matches =
            if is_binary(writer) and writer != "",
              do: Enum.filter(devices, &(is_map(&1) and &1["device"] == writer)),
              else: []

          writer_missing_origin? =
            Enum.any?(writer_matches, fn device ->
              not (is_binary(device["origin"]) and device["origin"] != "")
            end)

          writer_origins =
            writer_matches
            |> Enum.map(& &1["origin"])
            |> Enum.filter(&(is_binary(&1) and &1 != ""))
            |> Enum.uniq()

          if writer_missing_origin? or length(writer_origins) > 1 do
            {:error, :device_published}
          else
            writer_origin = List.first(writer_origins)

            writer_holds_space? =
              Enum.any?(writer_matches, fn device ->
                is_list(device["spaces"]) and drive.space in device["spaces"]
              end)

            non_writer_holders =
              Enum.reject(holders, fn device ->
                is_binary(writer_origin) and device["origin"] == writer_origin
              end)

            missing_origin? =
              Enum.any?(non_writer_holders, fn device ->
                not (is_binary(device["origin"]) and device["origin"] != "")
              end)

            device_origins =
              non_writer_holders
              |> Enum.map(& &1["origin"])
              |> Enum.filter(&(is_binary(&1) and &1 != "" and &1 != writer_origin))
              |> Enum.uniq()

            if missing_origin? or length(device_origins) > @max_movable_device_holders do
              {:error, :device_published}
            else
              {:ok,
               %{
                 writer_origin: writer_origin,
                 writer_holds_space?: writer_holds_space?,
                 device_origins: device_origins
               }}
            end
          end

        {:ok, %Req.Response{status: 200}} ->
          {:error, {:invalid, :malformed_success_body}}

        {:ok, %Req.Response{status: status, body: body}} ->
          {:error, classify(status, body)}

        {:error, reason} ->
          {:error, {:retryable, transport_reason(reason)}}
      end
    end
  end

  @doc "Every version of one path, oldest first (ascending selection order) as the control plane orders them."
  @spec stat(Handle.t(), String.t()) :: {:ok, %{versions: [map()]}} | error()
  def stat(%Handle{} = drive, path) when is_binary(path) do
    measured(fn -> versions(drive, path, []) end)
  end

  @doc """
  The bytes of one path, at most `max_bytes` of them. The third element says
  whether the file was longer than that; the download is cancelled at the cap
  rather than drained.
  """
  @spec read(Handle.t(), String.t(), pos_integer()) ::
          {:ok, binary(), boolean()} | error()
  def read(%Handle{} = drive, path, max_bytes)
      when is_binary(path) and is_integer(max_bytes) and max_bytes > 0 do
    measured(fn ->
      with {:ok, stream, _size} <- open_newest(drive, path) do
        collect_bounded(stream, max_bytes)
      end
    end)
  end

  @doc """
  Reads up to `max_bytes` of one path along with the strong `ETag` root from
  the same byte response for optimistic concurrency (`If-Match`) on edits.
  Returns `nil` when the response carries no strong `ETag` (weak `W/` tags
  are rejected and no post-read `browse/stat` fallback is performed).
  """
  @spec read_with_etag(Handle.t(), String.t(), pos_integer()) ::
          {:ok, binary(), boolean(), String.t() | nil} | error()
  def read_with_etag(%Handle{} = drive, path, max_bytes)
      when is_binary(path) and is_integer(max_bytes) and max_bytes > 0 do
    measured(fn ->
      with {:ok, stream, _size, etag} <- open_newest_with_etag(drive, path),
           {:ok, body, truncated} <- collect_bounded(stream, max_bytes) do
        {:ok, body, truncated, etag}
      end
    end)
  end

  @doc """
  A lazy stream of the bytes of one path, and its size. The download runs in its
  own unlinked process so callers may enumerate the stream from another process
  (such as a bounded worker task), and halting or exiting cancels it cleanly.
  """
  @spec stream(Handle.t(), String.t()) ::
          {:ok, Enumerable.t(), non_neg_integer() | nil} | error()
  def stream(%Handle{} = drive, path) when is_binary(path) do
    measured(fn -> open_newest(drive, path) end)
  end

  @doc """
  Publishes `body` (a binary, or an enumerable of binaries totalling exactly
  `size` bytes) as `cloud-1`'s version of the path. Options: `if_none_match:
  true` to create only, `if_match: root` to replace only that selected version.
  """
  @spec write(Handle.t(), String.t(), iodata() | Enumerable.t(), non_neg_integer(), keyword()) ::
          {:ok, %{root: String.t(), size: non_neg_integer(), seq: non_neg_integer()}} | error()
  def write(%Handle{} = drive, path, body, size, opts \\ [])
      when is_binary(path) and is_integer(size) and size >= 0 and is_list(opts) do
    measured(fn ->
      headers =
        [{"content-length", Integer.to_string(size)}] ++
          if(opts[:if_none_match], do: [{"if-none-match", "*"}], else: []) ++
          case opts[:if_match] do
            root when is_binary(root) -> [{"if-match", "\"" <> root <> "\""}]
            _ -> []
          end

      case request(drive, :put, "browse/file",
             params: [space: drive.space, path: path],
             headers: headers,
             body: body,
             receive_timeout: @write_timeout
           ) do
        {:ok, %Req.Response{status: 200, body: %{"root" => root} = result}} ->
          {:ok,
           %{
             root: root,
             size: integer(result["size"], size),
             seq: integer(result["seq"], 0)
           }}

        {:ok, %Req.Response{status: 200}} ->
          {:error, {:invalid, :malformed_success_body}}

        {:ok, %Req.Response{status: status, body: body}} ->
          {:error, classify(status, body)}

        {:error, reason} ->
          {:error, {:retryable, transport_reason(reason)}}
      end
    end)
  end

  @doc "Withdraws `cloud-1`'s version of the path (see the module note)."
  @spec delete(Handle.t(), String.t()) ::
          {:ok, %{withdrawn: boolean(), still_published: boolean()}} | error()
  def delete(%Handle{} = drive, path) when is_binary(path) do
    measured(fn ->
      case request(drive, :delete, "browse/file", params: [space: drive.space, path: path]) do
        {:ok, %Req.Response{status: 200, body: %{} = body}} ->
          {:ok,
           %{
             withdrawn: body["withdrawn"] == true,
             still_published: body["still_published"] == true
           }}

        {:ok, %Req.Response{status: 200}} ->
          {:error, {:invalid, :malformed_success_body}}

        {:ok, %Req.Response{status: status, body: body}} ->
          {:error, classify(status, body)}

        {:error, reason} ->
          {:error, {:retryable, transport_reason(reason)}}
      end
    end)
  end

  @doc """
  Whether browsing is enabled, an attached reader holds the bound space,
  and the network has an attached write tunnel. A write still requires the
  hosted replica to hold the space. Network attachment alone does not prove
  that the bound space exists.
  """
  @spec status(Handle.t()) ::
          {:ok, %{browse_enabled: boolean(), attached: boolean(), writes: boolean()}} | error()
  def status(%Handle{} = drive) do
    measured(fn ->
      case request(drive, :get, "browse", retry_transient: true) do
        {:ok, %Req.Response{status: 200, body: %{} = body}} ->
          writes = body["writes"] || %{}
          writes_ready? = writes["enabled"] == true and writes["attached"] == true

          if body["enabled"] == true do
            with {:ok, %{attached?: attached?}} <- space_holder_origins(body, drive.space) do
              {:ok,
               %{
                 browse_enabled: true,
                 attached: attached?,
                 writes: writes_ready?
               }}
            end
          else
            {:ok,
             %{
               browse_enabled: false,
               attached: attached?(body, drive.space),
               writes: writes_ready?
             }}
          end

        {:ok, %Req.Response{status: status, body: body}} ->
          {:error, classify(status, body)}

        {:error, reason} ->
          {:error, {:retryable, transport_reason(reason)}}
      end
    end)
  end

  @doc """
  Maps a refusal to the bounded error vocabulary. Pure, so it is tested
  without a transport. `body` is the decoded JSON map, or the plain text the
  file route answers with (`code: message`).
  """
  @spec classify(non_neg_integer(), term()) :: term()
  def classify(status, body) do
    code = error_code(body)

    case {status, code} do
      {404, _} -> :not_found
      {status, _} when status in [401, 403] -> :auth
      {409, "browse-disabled"} -> :browse_disabled
      {409, "file browsing is not enabled"} -> :browse_disabled
      {409, "hosting-disabled"} -> :hosting_disabled
      {409, code} -> {:invalid, {:conflict, code}}
      {412, _} -> :precondition
      {413, _} -> :too_large
      {507, _} -> :over_budget
      {503, "no-cloud-attached"} -> :no_cloud_attached
      {503, "no-device-attached"} -> :no_device_attached
      # The download route returns this routing refusal without a code prefix.
      {503, "no attached daemon holds " <> _space} -> :no_device_attached
      {status, _} when status == 429 or status in 500..599 -> {:retryable, {:status, status}}
      {400, code} -> {:invalid, {:bad_request, code}}
      {status, _} -> {:invalid, {:unexpected_status, status}}
    end
  end

  # ---- transport ----

  defp request(%Handle{} = drive, method, route, opts) do
    {receive_timeout, opts} = Keyword.pop(opts, :receive_timeout, read_timeout(drive))
    {extra_headers, opts} = Keyword.pop(opts, :headers, [])
    {retry_transient?, opts} = Keyword.pop(opts, :retry_transient, false)
    {deadline_ms, opts} = Keyword.pop(opts, :deadline_ms, nil)

    result =
      do_request(drive, method, route, receive_timeout, extra_headers, opts, deadline_ms)

    if retry_transient? and transient_metadata_failure?(result) do
      {delay_ms, explicit_retry_after?} = metadata_retry_delay_ms(result)

      if retry_budget_allows?(deadline_ms, delay_ms, explicit_retry_after?, receive_timeout) do
        if delay_ms > 0, do: SystemsClock.sleep(delay_ms)

        case remaining_walk_ms(deadline_ms) do
          rem when is_integer(rem) and rem <= 0 ->
            {:error, %Req.TransportError{reason: :timeout}}

          _ ->
            do_request(drive, method, route, receive_timeout, extra_headers, opts, deadline_ms)
        end
      else
        result
      end
    else
      result
    end
  end

  defp do_request(
         %Handle{} = drive,
         method,
         route,
         receive_timeout,
         extra_headers,
         opts,
         deadline_ms
       ) do
    base_options = [
      method: method,
      url: route_url(drive, route),
      headers: [{"authorization", "Bearer " <> drive.token} | extra_headers],
      receive_timeout: receive_timeout
    ]

    merged =
      base_options
      |> Keyword.merge(opts)
      |> Keyword.merge(drive.req_options)

    merged =
      if Keyword.has_key?(merged, :finch) do
        merged
      else
        Keyword.put(merged, :connect_options, merge_connect_options(opts, drive.req_options))
      end

    case remaining_walk_ms(deadline_ms) do
      rem when is_integer(rem) and rem <= 0 ->
        {:error, %Req.TransportError{reason: :timeout}}

      rem when is_integer(rem) ->
        effective_timeout =
          case Keyword.get(merged, :receive_timeout, receive_timeout) do
            ms when is_integer(ms) and ms > 0 -> ms
            _ -> receive_timeout
          end

        bounded_options =
          merged
          |> Keyword.put(:receive_timeout, min(effective_timeout, rem))
          |> Keyword.put(:retry, false)

        run_bounded_request(bounded_options, rem)

      _ ->
        Req.request(Req.new(Keyword.put(merged, :retry, false)))
    end
  end

  defp run_bounded_request(options, remaining_ms) do
    case SystemsClock.run_bounded(fn -> Req.request(Req.new(options)) end, remaining_ms) do
      {:ok, result} -> result
      :timeout -> {:error, %Req.TransportError{reason: :timeout}}
      {:exit, {kind, reason}} -> :erlang.raise(kind, reason, [])
      {:exit, reason} -> exit(reason)
    end
  end

  defp merge_connect_options(opts, req_options) do
    [timeout: @connect_timeout]
    |> merge_connect_option_list(Keyword.get(opts, :connect_options))
    |> merge_connect_option_list(Keyword.get(req_options, :connect_options))
  end

  defp merge_connect_option_list(base, custom) when is_list(custom),
    do: Keyword.merge(base, custom)

  defp merge_connect_option_list(base, _custom), do: base

  defp transient_metadata_failure?({:error, _reason}), do: true

  defp transient_metadata_failure?({:ok, %Req.Response{status: status}})
       when status in [429, 500, 502, 504],
       do: true

  defp transient_metadata_failure?({:ok, %Req.Response{status: 503, body: body}}),
    do: classify(503, body) == {:retryable, {:status, 503}}

  defp transient_metadata_failure?(_result), do: false

  defp metadata_retry_delay_ms({:ok, %Req.Response{status: status} = response})
       when status in [429, 503] do
    case retry_after_ms(response) do
      ms when is_integer(ms) -> {ms, true}
      nil -> {@metadata_retry_delay_ms, false}
    end
  end

  defp metadata_retry_delay_ms(_result), do: {@metadata_retry_delay_ms, false}

  @max_retry_after_cap_ms 86_400_000

  defp retry_after_ms(%Req.Response{} = response) do
    case Req.Response.get_header(response, "retry-after") do
      [value | _] when is_binary(value) ->
        trimmed = String.trim(value)

        if trimmed != "" and all_ascii_digits?(trimmed) do
          case String.trim_leading(trimmed, "0") do
            "" -> 0
            digits when byte_size(digits) > 10 -> @max_retry_after_cap_ms
            digits -> String.to_integer(digits) * 1_000
          end
        else
          nil
        end

      _ ->
        nil
    end
  end

  defp all_ascii_digits?(<<c, rest::binary>>) when c in ?0..?9, do: all_ascii_digits?(rest)
  defp all_ascii_digits?(<<>>), do: true
  defp all_ascii_digits?(_), do: false

  defp retry_budget_allows?(nil, _delay_ms, false, _receive_timeout), do: true

  defp retry_budget_allows?(nil, delay_ms, true, receive_timeout) do
    cap_ms = min(receive_timeout, @hosted_view_timeout)
    delay_ms <= cap_ms
  end

  defp retry_budget_allows?(deadline_ms, delay_ms, _explicit?, _receive_timeout)
       when is_integer(deadline_ms) do
    min_required =
      max(@metadata_retry_min_budget_ms, delay_ms + @metadata_retry_min_after_sleep_ms)

    remaining_walk_ms(deadline_ms) > min_required
  end

  defp route_url(%Handle{} = drive, route) do
    drive.base_url <>
      "/api/orgs/" <>
      URI.encode(drive.org_slug) <>
      "/networks/" <> URI.encode(drive.network) <> "/" <> route
  end

  # Resolves all online space holders (user devices and the hosted writer).
  # Explicitly rejects topologies exceeding `@max_online_device_holders`
  # instead of silently truncating holders.
  defp space_holder_origins(%{"devices" => devices} = body, space) when is_list(devices) do
    writes = body["writes"]
    writer = if is_map(writes), do: writes["device"], else: nil

    space_devices =
      Enum.filter(devices, fn device ->
        is_map(device) and is_list(device["spaces"]) and space in device["spaces"]
      end)

    holders =
      Enum.filter(space_devices, fn device ->
        is_binary(device["origin"]) and device["origin"] != ""
      end)

    hosted_holder =
      if is_binary(writer) and writer != "",
        do: Enum.find(holders, &(&1["device"] == writer)),
        else: nil

    hosted_origin = if is_map(hosted_holder), do: hosted_holder["origin"], else: nil

    device_origins =
      holders
      |> Enum.reject(&(is_binary(hosted_origin) and &1["origin"] == hosted_origin))
      |> Enum.map(& &1["origin"])
      |> Enum.uniq()

    if length(device_origins) > @max_online_device_holders do
      {:error, {:retryable, :probe_budget_exceeded}}
    else
      {:ok,
       %{
         attached?: space_devices != [],
         device_origins: device_origins,
         hosted_origin: hosted_origin
       }}
    end
  end

  defp space_holder_origins(_body, _space) do
    {:ok, %{attached?: false, device_origins: [], hosted_origin: nil}}
  end

  defp resolve_views(drive, timeout \\ @hosted_view_timeout, deadline_ms \\ nil) do
    case request(drive, :get, "browse",
           receive_timeout: timeout,
           retry_transient: true,
           deadline_ms: deadline_ms
         ) do
      {:ok, %Req.Response{status: 200, body: %{"devices" => devices} = body}}
      when is_list(devices) ->
        case space_holder_origins(body, drive.space) do
          {:error, _} = err ->
            err

          {:ok, %{device_origins: device_origins, hosted_origin: hosted_origin}} ->
            if device_origins == [] or
                 (hosted_origin == nil and length(device_origins) <= 1) do
              :single
            else
              {:multi, device_origins, hosted_origin}
            end
        end

      {:ok, %Req.Response{status: status}} when status in [401, 403] ->
        {:error, :auth}

      {:ok, %Req.Response{status: 409, body: body}} ->
        case classify(409, body) do
          reason when reason in [:browse_disabled, :hosting_disabled] -> {:error, reason}
          _ -> :single
        end

      {:ok, %Req.Response{status: status, body: body}}
      when status == 429 or status in 500..599 ->
        {:error, classify(status, body)}

      {:error, reason} ->
        if walk_expired?(deadline_ms),
          do: {:error, {:retryable, :walk_timeout}},
          else: {:error, {:retryable, transport_reason(reason)}}

      _ ->
        :single
    end
  end

  defp local_view(device_origin, extra_opts)
       when is_binary(device_origin) and device_origin != "",
       do: [origin: device_origin] ++ extra_opts

  defp local_view(_device_origin, extra_opts), do: extra_opts

  defp hosted_view(origin), do: [origin: origin, receive_timeout: @hosted_view_timeout]

  defp global_fallback_error?({:retryable, _}), do: true

  defp global_fallback_error?(reason)
       when reason in [
              :auth,
              :browse_disabled,
              :unavailable,
              :no_device_attached,
              :no_cloud_attached
            ],
       do: true

  defp global_fallback_error?(_reason), do: false

  defp extract_versions_or_empty({:ok, %{versions: vs}}), do: {:ok, vs}
  defp extract_versions_or_empty({:error, :not_found}), do: {:ok, []}
  defp extract_versions_or_empty({:error, _} = error), do: error

  defp hard_stat_error?({:error, reason})
       when reason in [
              :auth,
              :browse_disabled,
              :hosting_disabled,
              :precondition,
              :too_large,
              :over_budget
            ],
       do: true

  defp hard_stat_error?({:error, {:invalid, _}}), do: true
  defp hard_stat_error?(_), do: false

  # `browse/stat` returns versions in ascending selection order (oldest first,
  # greatest/newest last). `VersionPolicy::Newest` picks the last non-tombstone
  # version; only when every entry is a tombstone is the path deleted.
  defp select_view_version([]), do: nil

  defp select_view_version(versions) when is_list(versions) do
    case Enum.reject(versions, &(&1.kind == "tombstone")) do
      [] -> List.last(versions)
      live -> List.last(live)
    end
  end

  # Opens the path from `cloud-1` whenever the hosted replica is at least as
  # new as the device (or the device has none), avoiding slow device tunnels
  # for synced files. Falls back to other live holders on retryable failure.
  defp open_newest(drive, path) do
    with {:ok, stream, size, _etag} <- open_newest_with_etag(drive, path) do
      {:ok, stream, size}
    end
  end

  defp query_multi_versions(drive, path, legs, walk_state, deadline_ms) do
    results =
      map_active_legs(legs, walk_state, fn _leg, reader ->
        versions(drive, path, reader, deadline_ms)
      end)

    cond do
      Enum.any?(results, &match?({_leg, {:error, {:retryable, :walk_timeout}}}, &1)) or
          walk_expired?(deadline_ms) ->
        {:error, {:retryable, :walk_timeout}}

      true ->
        case Enum.find_value(results, fn {_leg, res} ->
               if hard_stat_error?(res), do: res, else: nil
             end) do
          {:error, _} = hard_err ->
            hard_err

          nil ->
            any_answered? =
              Enum.any?(results, fn
                {_, {:ok, _}} -> true
                {_, {:error, :not_found}} -> true
                _ -> false
              end)

            if any_answered? do
              for {leg, {:error, reason}} <- results, reason != :not_found do
                trip_walk_slot(walk_state, leg_slot(leg), reason)
              end
            end

            {:ok, results}
        end
    end
  end

  defp holder_attests_version?(vs_a, a, v) do
    indexed = Enum.with_index(vs_a)

    match_idx =
      indexed
      |> Enum.filter(fn {e, _idx} ->
        e.kind != "tombstone" and
          (e.root == v.root or (v.root == "" and a in e.attestors)) and
          (e.attestors == [] or a in e.attestors)
      end)
      |> Enum.map(&elem(&1, 1))
      |> List.last()

    case match_idx do
      nil ->
        false

      idx ->
        not Enum.any?(indexed, fn {t, t_idx} ->
          t_att = normalized_attestors(t)

          (t.kind == "tombstone" and
             (t_att == [] or a in t_att) and
             (t_idx > idx or t.mtime_ns == 0 or
                ((t_att == [] or t_att == [a]) and t.mtime_ns >= v.mtime_ns))) or
            (t.kind != "tombstone" and
               t_idx > idx and
               (t_att == [] or a in t_att) and
               v.root != "" and t.root != "" and t.root != v.root)
        end)
    end
  end

  defp normalized_attestors(v) do
    (v.attestors || [])
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
    |> Enum.uniq()
  end

  defp offline_version_retracts?(a, v, t) do
    if normalized_attestors(t) == [a] do
      single_causal_seq? = normalized_attestors(v) == [a] and v.seq > 0 and t.seq > 0

      if t.kind == "tombstone" do
        if single_causal_seq?,
          do: t.seq > v.seq,
          else: t.mtime_ns == 0 or t.mtime_ns >= v.mtime_ns
      else
        v.root != "" and t.root != "" and t.root != v.root and
          if(single_causal_seq?, do: t.seq > v.seq, else: t.mtime_ns > v.mtime_ns)
      end
    else
      false
    end
  end

  defp attestor_retracted?(a, v, responded_by_origin, all_peer_versions) do
    case Map.fetch(responded_by_origin, a) do
      {:ok, vs_a} ->
        not holder_attests_version?(vs_a, a, v)

      :error ->
        Enum.any?(all_peer_versions, &offline_version_retracts?(a, v, &1))
    end
  end

  defp effective_version_mtime(v, effective, attestors, all_peer_versions) do
    if v.root != "" and length(effective) < length(attestors) do
      clean_records =
        Enum.filter(all_peer_versions, fn pv ->
          pv_att = normalized_attestors(pv)

          pv.kind != "tombstone" and pv.root == v.root and pv_att != [] and
            Enum.all?(pv_att, &(&1 in effective))
        end)

      covered =
        clean_records
        |> Enum.flat_map(&normalized_attestors/1)
        |> MapSet.new()

      if Enum.all?(effective, &MapSet.member?(covered, &1)) do
        clean_records |> Enum.map(& &1.mtime_ns) |> Enum.max()
      else
        v.mtime_ns
      end
    else
      v.mtime_ns
    end
  end

  defp put_nonempty_root(set, root) when is_binary(root) and root != "",
    do: MapSet.put(set, root)

  defp put_nonempty_root(set, _root), do: set

  defp stat_leg_observations(results) do
    Enum.map(results, fn
      {leg, {:ok, %{versions: vs}}} -> {leg, {:ok, vs, nil}}
      {leg, {:error, :not_found}} -> {leg, {:ok, [], nil}}
      {leg, {:error, reason}} -> {leg, {:failed, reason}}
      {leg, {:skipped, reason}} -> {leg, {:failed, reason}}
    end)
  end

  defp evaluate_path_versions(leg_observations) do
    responded_by_origin =
      Enum.reduce(leg_observations, %{}, fn
        {leg, {:ok, vs, _raw}}, acc ->
          origin = leg_origin(leg)
          if is_binary(origin) and origin != "", do: Map.put(acc, origin, vs), else: acc

        _, acc ->
          acc
      end)

    all_peer_versions =
      Enum.flat_map(leg_observations, fn
        {_leg, {:ok, vs, _raw}} -> vs
        _ -> []
      end)

    selected_by_leg =
      for {leg, {:ok, vs, _raw}} <- leg_observations, into: %{} do
        {leg, select_view_version(vs)}
      end

    init_retracted_roots =
      Enum.reduce(all_peer_versions, MapSet.new(), fn v, acc ->
        if v.kind == "tombstone", do: put_nonempty_root(acc, v.root), else: acc
      end)

    init_tombstone? =
      Enum.any?(selected_by_leg, fn {_leg, sel} -> match?(%{kind: "tombstone"}, sel) end)

    {live_candidates, any_retracted?, any_tombstone?, retracted_roots} =
      Enum.reduce(leg_observations, {[], false, init_tombstone?, init_retracted_roots}, fn
        {leg, {:ok, vs, raw_entry}}, {live_acc, retracted?, tomb?, roots} ->
          holder = leg_origin(leg) || ""
          is_hosted? = match?({:hosted, _}, leg)

          last_live_idx =
            vs
            |> Enum.with_index()
            |> Enum.reduce(nil, fn
              {%{kind: "tombstone"}, _i}, acc -> acc
              {_v, i}, _acc -> i
            end)

          default_live = if is_integer(last_live_idx), do: Enum.at(vs, last_live_idx), else: nil

          {surviving, leg_retracted?, leg_tomb?, leg_roots} =
            vs
            |> Enum.with_index()
            |> Enum.reduce({[], retracted?, tomb?, roots}, fn
              {%{kind: "tombstone"}, _idx}, {s_acc, r?, _t?, r_roots} ->
                {s_acc, r?, true, r_roots}

              {v, idx}, {s_acc, r?, t?, r_roots} ->
                attestors = normalized_attestors(v)

                if attestors != [] do
                  effective =
                    Enum.reject(
                      attestors,
                      &attestor_retracted?(&1, v, responded_by_origin, all_peer_versions)
                    )

                  if effective == [] do
                    {s_acc, true, t?, put_nonempty_root(r_roots, v.root)}
                  else
                    eff_mtime =
                      effective_version_mtime(v, effective, attestors, all_peer_versions)

                    eff_v = %{v | mtime_ns: eff_mtime}
                    deflated? = eff_mtime != v.mtime_ns

                    eff_origin =
                      if holder in effective, do: holder, else: Enum.max(effective)

                    is_default_on_leg? =
                      default_live != nil and
                        if(eff_v.root != "",
                          do: default_live.root == eff_v.root,
                          else: idx == last_live_idx
                        )

                    from_origin =
                      if is_default_on_leg? or eff_origin == "", do: nil, else: eff_origin

                    cand = %{
                      leg: leg,
                      version: eff_v,
                      raw_entry: raw_entry,
                      holder: holder,
                      is_hosted?: is_hosted?,
                      is_default_on_leg?: is_default_on_leg?,
                      effective_attestors: effective,
                      eff_origin: eff_origin,
                      from_origin: from_origin,
                      deflated?: deflated?,
                      idx: idx
                    }

                    {[cand | s_acc], r?, t?, r_roots}
                  end
                else
                  superseded? =
                    if is_hosted? do
                      Enum.any?(selected_by_leg, fn {other_leg, other_sel} ->
                        match?({:device, _, _}, other_leg) and
                          match?(%{kind: "tombstone"}, other_sel)
                      end)
                    else
                      Enum.any?(selected_by_leg, fn {other_leg, other_sel} ->
                        other_leg != leg and
                          match?(%{kind: "tombstone"}, other_sel) and
                          other_sel.mtime_ns > 0 and other_sel.mtime_ns >= v.mtime_ns
                      end)
                    end

                  if superseded? do
                    {s_acc, r?, true, put_nonempty_root(r_roots, v.root)}
                  else
                    cand = %{
                      leg: leg,
                      version: v,
                      raw_entry: raw_entry,
                      holder: holder,
                      is_hosted?: is_hosted?,
                      is_default_on_leg?: true,
                      effective_attestors: [],
                      eff_origin: if(raw_entry != nil, do: raw_entry.origin, else: ""),
                      from_origin: nil,
                      deflated?: false,
                      idx: idx
                    }

                    {[cand | s_acc], r?, t?, r_roots}
                  end
                end
            end)

          case Enum.reverse(surviving) do
            [] ->
              {live_acc, leg_retracted?, leg_tomb?, leg_roots}

            ordered_surviving ->
              best_on_leg =
                if Enum.any?(ordered_surviving, & &1.deflated?) do
                  Enum.max_by(ordered_surviving, fn c -> {c.version.mtime_ns, c.idx} end)
                else
                  List.last(ordered_surviving)
                end

              {[best_on_leg | live_acc], leg_retracted?, leg_tomb?, leg_roots}
          end

        _, acc ->
          acc
      end)

    %{
      live_candidates: Enum.reverse(live_candidates),
      any_retracted?: any_retracted?,
      any_tombstone?: any_tombstone?,
      retracted_roots: retracted_roots,
      all_explicitly_empty?:
        Enum.all?(leg_observations, fn
          {_leg, {:ok, [], _raw}} -> true
          _ -> false
        end)
    }
  end

  defp candidate_rank(c) do
    {
      c.version.mtime_ns,
      if(c.is_hosted? and c.is_default_on_leg?, do: 1, else: 0),
      c.version.root,
      if(c.is_default_on_leg?, do: 1, else: 0),
      if(c.is_hosted?, do: 1, else: 0),
      c.holder
    }
  end

  defp pick_live_winner(live_candidates) do
    Enum.max_by(live_candidates, &candidate_rank/1)
  end

  defp non_missing_stat_error(results) do
    has_non_missing? =
      Enum.any?(results, fn
        {_leg, {:error, reason}} when reason != :not_found -> true
        {_leg, {:skipped, reason}} when reason != :not_found -> true
        _ -> false
      end)

    if has_non_missing?, do: pick_multi_list_error(results), else: nil
  end

  defp effective_stat_multi(drive, path, device_origins, hosted_origin, walk_state, deadline_ms) do
    legs = build_legs(device_origins, hosted_origin)

    with {:ok, results} <- query_multi_versions(drive, path, legs, walk_state, deadline_ms) do
      eval = evaluate_path_versions(stat_leg_observations(results))

      cond do
        eval.live_candidates != [] ->
          {:ok, pick_live_winner(eval.live_candidates).version}

        err = non_missing_stat_error(results) ->
          err

        eval.any_retracted? or eval.any_tombstone? ->
          {:ok, :deleted}

        eval.all_explicitly_empty? ->
          {:ok, :none}

        true ->
          pick_multi_list_error(results)
      end
    end
  end

  defp open_newest_with_etag(drive, path) do
    case resolve_views(drive) do
      {:error, _} = err ->
        err

      {:multi, device_origins, hosted_origin} ->
        legs = build_legs(device_origins, hosted_origin)

        case query_multi_versions(drive, path, legs, nil, nil) do
          {:error, _} = err ->
            err

          {:ok, results} ->
            eval = evaluate_path_versions(stat_leg_observations(results))

            cond do
              eval.live_candidates != [] ->
                winner = pick_live_winner(eval.live_candidates)
                read_legs = order_live_read_legs(eval.live_candidates, winner)
                open_legs_with_fallback(drive, path, read_legs, eval.retracted_roots)

              err = non_missing_stat_error(results) ->
                err

              eval.any_retracted? or eval.any_tombstone? ->
                {:error, :not_found}

              eval.all_explicitly_empty? ->
                {:error, :not_found}

              true ->
                pick_multi_list_error(results)
            end
        end

      :single ->
        open_stream_with_etag(drive, path, [])
    end
  end

  defp order_live_read_legs(live_candidates, winner) do
    {matching, others} =
      Enum.split_with(live_candidates, fn c ->
        c.version.mtime_ns == winner.version.mtime_ns and
          (winner.version.root == "" or c.version.root == winner.version.root)
      end)

    ordered =
      Enum.sort_by(matching, &candidate_rank/1, :desc) ++
        Enum.sort_by(others, &candidate_rank/1, :desc)

    ordered
    |> Enum.map(&{&1.leg, &1.version.root, &1.from_origin})
    |> Enum.uniq_by(&elem(&1, 0))
  end

  defp open_legs_with_fallback(drive, path, [first | rest], retracted_roots) do
    case open_checked_leg(drive, path, first, retracted_roots) do
      {:ok, _, _, _} = opened ->
        opened

      {:error, first_reason} ->
        if fallback_open_error?(first_reason) and rest != [] do
          open_legs_with_fallback(drive, path, rest, retracted_roots, first_reason)
        else
          {:error, first_reason}
        end
    end
  end

  defp open_legs_with_fallback(_drive, _path, [], _retracted_roots, prev_reason),
    do: {:error, prev_reason}

  defp open_legs_with_fallback(drive, path, [next | rest], retracted_roots, prev_reason) do
    case open_checked_leg(drive, path, next, retracted_roots) do
      {:ok, _, _, _} = opened ->
        opened

      {:error, next_reason} ->
        {:error, merged} = merge_open_errors(prev_reason, next_reason)

        if fallback_open_error?(next_reason) and rest != [] do
          open_legs_with_fallback(drive, path, rest, retracted_roots, merged)
        else
          {:error, merged}
        end
    end
  end

  defp open_checked_leg(drive, path, {leg, expected_root, from_origin}, retracted_roots) do
    open_stream_with_etag(
      drive,
      path,
      open_leg_reader(leg, from_origin),
      {expected_root, retracted_roots}
    )
  end

  defp check_response_root(resp_root, {expected_root, retracted_roots})
       when is_binary(expected_root) and expected_root != "" and
              is_binary(resp_root) and resp_root != "" and
              resp_root != expected_root do
    if MapSet.member?(retracted_roots, resp_root),
      do: {:error, :not_found},
      else: {:error, {:retryable, :version_changed}}
  end

  defp check_response_root(_resp_root, _root_check), do: :ok

  defp open_leg_reader({:hosted, h}, from_origin), do: [origin: h] ++ from_param(from_origin)

  defp open_leg_reader({:device, _, orig}, from_origin),
    do: local_view(orig, from_param(from_origin))

  defp from_param(from_origin) when is_binary(from_origin) and from_origin != "",
    do: [from: from_origin]

  defp from_param(_), do: []

  defp fallback_open_error?(reason)
       when reason in [:not_found, :no_device_attached, :no_cloud_attached],
       do: true

  defp fallback_open_error?({:retryable, _}), do: true
  defp fallback_open_error?(_), do: false

  defp merge_open_errors(:not_found, second_reason), do: {:error, second_reason}
  defp merge_open_errors(first_reason, :not_found), do: {:error, first_reason}

  defp merge_open_errors(first_reason, second_reason) do
    if hard_stat_error?({:error, second_reason}),
      do: {:error, second_reason},
      else: {:error, first_reason}
  end

  defp versions(drive, path, reader, deadline_ms \\ nil) do
    remaining_ms = remaining_walk_ms(deadline_ms)

    if is_integer(remaining_ms) and remaining_ms <= 0 do
      {:error, {:retryable, :walk_timeout}}
    else
      {request_opts, params} = Keyword.split(reader, [:receive_timeout])

      request_opts =
        if is_integer(remaining_ms) do
          clamped =
            min(Keyword.get(request_opts, :receive_timeout, read_timeout(drive)), remaining_ms)

          Keyword.put(request_opts, :receive_timeout, clamped)
        else
          request_opts
        end

      result =
        request(
          drive,
          :get,
          "browse/stat",
          [
            params: [space: drive.space, path: path] ++ params,
            retry_transient: true,
            deadline_ms: deadline_ms
          ] ++ request_opts
        )

      if walk_expired?(deadline_ms) do
        {:error, {:retryable, :walk_timeout}}
      else
        case result do
          {:ok, %Req.Response{status: 200, body: %{"versions" => versions}}}
          when is_list(versions) ->
            {:ok, %{versions: Enum.map(versions, &version/1)}}

          {:ok, %Req.Response{status: status, body: body}} ->
            {:error, classify(status, body)}

          {:error, reason} ->
            {:error, {:retryable, transport_reason(reason)}}
        end
      end
    end
  end

  defp dir_exists_single?(_drive, _path, _reader, _cursor, @max_list_pages, _deadline_ms),
    do: {:error, :too_large}

  defp dir_exists_single?(drive, path, reader, cursor, page, deadline_ms) do
    case list_page_with_cursor(drive, path, reader, cursor, deadline_ms) do
      {:ok, entries, next_cursor} ->
        cond do
          Enum.any?(entries, &(&1.kind != "tombstone")) ->
            {:ok, true}

          is_binary(next_cursor) and next_cursor != "" and next_cursor == cursor ->
            {:error, :too_large}

          is_binary(next_cursor) and next_cursor != "" ->
            dir_exists_single?(drive, path, reader, next_cursor, page + 1, deadline_ms)

          true ->
            {:ok, false}
        end

      {:error, :not_found} ->
        {:ok, false}

      {:error, _} = error ->
        error
    end
  end

  defp dir_exists_multi?(
         drive,
         path,
         device_origins,
         hosted_origin,
         walk_state,
         deadline_ms,
         budget
       ) do
    legs = build_legs(device_origins, hosted_origin)

    results =
      map_active_legs(legs, walk_state, fn _leg, reader ->
        list_pages(drive, path, reader ++ [all: "1"], "", [], 0, deadline_ms)
      end)

    cond do
      Enum.any?(results, &match?({_leg, {:error, {:retryable, :walk_timeout}}}, &1)) or
          walk_expired?(deadline_ms) ->
        {:error, {:retryable, :walk_timeout}}

      true ->
        case Enum.find_value(results, fn {_leg, res} ->
               if hard_stat_error?(res), do: res, else: nil
             end) do
          {:error, _} = hard_err ->
            hard_err

          nil ->
            any_ok? = Enum.any?(results, &match?({_, {:ok, _}}, &1))

            if any_ok? do
              for {leg, {:error, reason}} <- results, reason != :not_found do
                trip_walk_slot(walk_state, leg_slot(leg), reason)
              end

              indexed_results = index_ls_results(results)

              all_paths =
                indexed_results
                |> Enum.flat_map(fn
                  {_leg, {:ok, by_path, _complete?, _max_path}} -> Map.keys(by_path)
                  _ -> []
                end)
                |> Enum.uniq()
                |> Enum.sort()

              probe_result =
                Enum.reduce_while(all_paths, :not_found, fn entry_path, :not_found ->
                  observations = build_ls_path_observations(indexed_results, entry_path)

                  if Enum.any?(observations, &match?({_leg, :unscanned}, &1)) do
                    {:cont, :not_found}
                  else
                    entries_for_path = entries_for_ls_path(indexed_results, entry_path)

                    cond do
                      entries_for_path == [] ->
                        {:cont, :not_found}

                      Enum.all?(entries_for_path, fn {_leg, e} -> e.kind == "dir" end) ->
                        {:halt, {:ok, true}}

                      true ->
                        eval = evaluate_path_versions(observations)

                        case offline_disambiguation_legs(eval, observations) do
                          [] ->
                            if eval.live_candidates != [],
                              do: {:halt, {:ok, true}},
                              else: {:cont, :not_found}

                          omitted_legs ->
                            case disambiguate_offline_path(
                                   drive,
                                   entry_path,
                                   observations,
                                   omitted_legs,
                                   legs,
                                   walk_state,
                                   deadline_ms,
                                   budget
                                 ) do
                              {:error, _} = err ->
                                {:halt, err}

                              {:ok, _updated_obs, new_eval, _probed} ->
                                if new_eval.live_candidates != [],
                                  do: {:halt, {:ok, true}},
                                  else: {:cont, :not_found}
                            end
                        end
                    end
                  end
                end)

              case probe_result do
                {:ok, true} ->
                  {:ok, true}

                {:error, _} = err ->
                  err

                :not_found ->
                  cond do
                    Enum.any?(results, &match?({_, {:ok, %{complete?: false}}}, &1)) ->
                      {:error, :too_large}

                    err = non_missing_stat_error(results) ->
                      err

                    true ->
                      {:ok, false}
                  end
              end
            else
              case pick_multi_list_error(results) do
                {:error, :not_found} -> {:ok, false}
                {:error, _} = err -> err
              end
            end
        end
    end
  end

  defp list_page_with_cursor(drive, path, reader, cursor, deadline_ms) do
    remaining_ms = remaining_walk_ms(deadline_ms)

    if is_integer(remaining_ms) and remaining_ms <= 0 do
      {:error, {:retryable, :walk_timeout}}
    else
      {request_opts, reader_params} = Keyword.split(reader, [:receive_timeout])

      request_opts =
        if is_integer(remaining_ms) do
          clamped =
            min(Keyword.get(request_opts, :receive_timeout, read_timeout(drive)), remaining_ms)

          Keyword.put(request_opts, :receive_timeout, clamped)
        else
          request_opts
        end

      params =
        [space: drive.space, path: path] ++
          reader_params ++ if(cursor == "", do: [], else: [cursor: cursor])

      result =
        request(
          drive,
          :get,
          "browse/ls",
          [params: params, retry_transient: true, deadline_ms: deadline_ms] ++ request_opts
        )

      if walk_expired?(deadline_ms) do
        {:error, {:retryable, :walk_timeout}}
      else
        case result do
          {:ok, %Req.Response{status: 200, body: %{"entries" => entries} = body}}
          when is_list(entries) ->
            {:ok, Enum.map(entries, &entry/1), body["cursor"]}

          {:ok, %Req.Response{status: 200}} ->
            {:error, {:invalid, :malformed_success_body}}

          {:ok, %Req.Response{status: status, body: body}} ->
            {:error, classify(status, body)}

          {:error, reason} ->
            {:error, {:retryable, transport_reason(reason)}}
        end
      end
    end
  end

  defp list_pages(_drive, _path, _reader, _cursor, acc, @max_list_pages, _deadline_ms) do
    entries = acc |> Enum.reverse() |> List.flatten()
    {:ok, %{entries: entries, complete?: false, max_path: max_entry_path(entries)}}
  end

  defp list_pages(drive, path, reader, cursor, acc, page, deadline_ms) do
    remaining_ms =
      if is_integer(deadline_ms),
        do: deadline_ms - SystemsClock.monotonic_time(:millisecond),
        else: nil

    if is_integer(remaining_ms) and remaining_ms <= 0 do
      {:error, {:retryable, :walk_timeout}}
    else
      {request_opts, reader_params} = Keyword.split(reader, [:receive_timeout])

      request_opts =
        if is_integer(remaining_ms) do
          clamped =
            min(Keyword.get(request_opts, :receive_timeout, read_timeout(drive)), remaining_ms)

          Keyword.put(request_opts, :receive_timeout, clamped)
        else
          request_opts
        end

      params =
        [space: drive.space, path: path] ++
          reader_params ++ if(cursor == "", do: [], else: [cursor: cursor])

      result =
        request(
          drive,
          :get,
          "browse/ls",
          [params: params, retry_transient: true, deadline_ms: deadline_ms] ++ request_opts
        )

      if walk_expired?(deadline_ms) do
        {:error, {:retryable, :walk_timeout}}
      else
        case result do
          {:ok, %Req.Response{status: 200, body: %{"entries" => entries} = body}}
          when is_list(entries) ->
            acc = [Enum.map(entries, &entry/1) | acc]
            next = body["cursor"]
            has_more? = is_binary(next) and next != ""
            stalled? = has_more? and next == cursor

            if has_more? and not stalled? do
              list_pages(drive, path, reader, next, acc, page + 1, deadline_ms)
            else
              all_entries = acc |> Enum.reverse() |> List.flatten()

              {:ok,
               %{
                 entries: all_entries,
                 complete?: not has_more?,
                 max_path: max_entry_path(all_entries)
               }}
            end

          {:ok, %Req.Response{status: 200}} ->
            {:error, {:invalid, :malformed_success_body}}

          {:ok, %Req.Response{status: status, body: body}} ->
            {:error, classify(status, body)}

          {:error, reason} ->
            {:error, {:retryable, transport_reason(reason)}}
        end
      end
    end
  end

  defp max_entry_path([]), do: nil
  defp max_entry_path(entries), do: entries |> Enum.map(& &1.path) |> Enum.max()

  # Opens the download in an unlinked owner process and hands back a lazy stream
  # over its chunks. Response headers have arrived when this returns, so a
  # refusal is classified here while the body can be consumed from any process
  # without cross-process mailbox stalls or `:shutdown` exits on cancellation.
  defp open_stream_with_etag(drive, path, reader, root_check \\ nil) do
    opener = SystemsRuntime.Proc.self()
    open_ref = SystemsRuntime.Proc.make_ref()
    timeout = read_timeout(drive)

    with {:ok, owner} <-
           start_stream_owner(fn ->
             stream_owner(drive, path, reader, opener, open_ref, timeout, root_check)
           end) do
      mon = SystemsRuntime.Proc.monitor(owner)

      SystemsClock.vreceive do
        {^open_ref, {:ok, {:body, body}, size, etag}} ->
          SystemsRuntime.Proc.demonitor(mon, [:flush])
          {:ok, chunk_stream_body(body), size, etag}

        {^open_ref, {:ok, :async, size, etag}} ->
          SystemsRuntime.Proc.demonitor(mon, [:flush])
          {:ok, owner_chunk_stream(owner, timeout), size, etag}

        {^open_ref, {:error, _} = error} ->
          SystemsRuntime.Proc.demonitor(mon, [:flush])
          error

        {:DOWN, ^mon, :process, ^owner, reason} ->
          {:error, {:retryable, {:stream_owner_down, reason}}}
      after
        timeout + 5_000 ->
          SystemsRuntime.Proc.exit(owner, :kill)

          SystemsClock.vreceive do
            {:DOWN, ^mon, :process, ^owner, _reason} -> :ok
          after
            1_000 -> SystemsRuntime.Proc.demonitor(mon, [:flush])
          end

          flush_open_reply(open_ref)
          {:error, {:retryable, :timeout}}
      end
    end
  end

  defp start_stream_owner(fun) do
    if SystemsRuntime.Proc.whereis(@stream_supervisor) do
      case SystemsRuntime.TaskSupervisor.start_child(@stream_supervisor, fun) do
        {:ok, pid} -> {:ok, pid}
        {:error, reason} -> {:error, {:retryable, {:stream_owner, reason}}}
      end
    else
      {:ok, SystemsRuntime.Proc.spawn(fun)}
    end
  end

  defp flush_open_reply(open_ref) do
    SystemsClock.vreceive do
      {^open_ref, _} -> :ok
    after
      0 -> :ok
    end
  end

  defp stream_owner(drive, path, reader, opener, open_ref, timeout, root_check) do
    SystemsRuntime.Proc.trap_exit(true)
    opener_mon = SystemsRuntime.Proc.monitor(opener)

    case request(drive, :get, "browse/file",
           params: [space: drive.space, path: path] ++ reader,
           into: :self
         ) do
      {:ok, %Req.Response{status: 200, body: %Req.Response.Async{}} = response} ->
        etag = response_etag(response)

        case check_response_root(etag, root_check) do
          :ok ->
            SystemsRuntime.Proc.send(
              opener,
              {open_ref, {:ok, :async, content_length(response), etag}}
            )

            serve_async_stream(response, opener_mon, opener, timeout)

          {:error, _} = err ->
            cancel_response(response)
            SystemsRuntime.Proc.demonitor(opener_mon, [:flush])
            SystemsRuntime.Proc.send(opener, {open_ref, err})
        end

      {:ok, %Req.Response{status: 200, body: body} = response} ->
        etag = response_etag(response)
        SystemsRuntime.Proc.demonitor(opener_mon, [:flush])

        reply =
          case check_response_root(etag, root_check) do
            :ok -> {:ok, {:body, body}, content_length(response), etag}
            {:error, _} = err -> err
          end

        SystemsRuntime.Proc.send(opener, {open_ref, reply})

      {:ok, %Req.Response{status: status} = response} ->
        text = drain_text(response, timeout)
        SystemsRuntime.Proc.demonitor(opener_mon, [:flush])
        SystemsRuntime.Proc.send(opener, {open_ref, {:error, classify(status, text)}})

      {:error, reason} ->
        SystemsRuntime.Proc.demonitor(opener_mon, [:flush])
        reply = {:error, {:retryable, transport_reason(reason)}}
        SystemsRuntime.Proc.send(opener, {open_ref, reply})
    end
  end

  defp serve_async_stream(response, watch_mon, watched_pid, timeout) do
    SystemsClock.vreceive do
      {:next, from, req_ref} ->
        {watch_mon, watched_pid} =
          if from == watched_pid do
            {watch_mon, watched_pid}
          else
            SystemsRuntime.Proc.demonitor(watch_mon, [:flush])
            {SystemsRuntime.Proc.monitor(from), from}
          end

        case next_chunks_from_req(response, watch_mon, watched_pid, timeout) do
          {:ok, data, :done} ->
            SystemsRuntime.Proc.send(from, {req_ref, {:ok, data, :done}})
            SystemsRuntime.Proc.demonitor(watch_mon, [:flush])
            :ok

          {:ok, data, :open} ->
            SystemsRuntime.Proc.send(from, {req_ref, {:ok, data, :open}})
            serve_async_stream(response, watch_mon, watched_pid, timeout)

          {:error, message} ->
            cancel_response(response)
            SystemsRuntime.Proc.send(from, {req_ref, {:error, message}})
            SystemsRuntime.Proc.demonitor(watch_mon, [:flush])
            :ok

          :stop ->
            cancel_response(response)
            SystemsRuntime.Proc.demonitor(watch_mon, [:flush])
            :ok
        end

      :cancel ->
        cancel_response(response)
        SystemsRuntime.Proc.demonitor(watch_mon, [:flush])
        :ok

      {:DOWN, ^watch_mon, :process, ^watched_pid, _reason} ->
        cancel_response(response)
        :ok

      {:EXIT, _pid, _reason} ->
        serve_async_stream(response, watch_mon, watched_pid, timeout)
    after
      timeout ->
        cancel_response(response)
        SystemsRuntime.Proc.demonitor(watch_mon, [:flush])
        :ok
    end
  end

  defp next_chunks_from_req(response, watch_mon, watched_pid, timeout) do
    SystemsClock.vreceive do
      :cancel ->
        :stop

      {:DOWN, ^watch_mon, :process, ^watched_pid, _reason} ->
        :stop

      message ->
        case Req.parse_message(response, message) do
          {:ok, parts} ->
            data = for {:data, chunk} <- parts, do: chunk

            if :done in parts do
              {:ok, data, :done}
            else
              drain_buffered_chunks(response, Enum.reverse(data))
            end

          {:error, reason} ->
            {:error, format_stream_error(reason)}

          :unknown ->
            next_chunks_from_req(response, watch_mon, watched_pid, timeout)
        end
    after
      timeout ->
        {:error, "synchronicity download stalled"}
    end
  end

  defp drain_buffered_chunks(%Req.Response{body: %Req.Response.Async{ref: ref}} = response, acc) do
    SystemsClock.vreceive do
      {^ref, _} = message ->
        case Req.parse_message(response, message) do
          {:ok, parts} ->
            data = for {:data, chunk} <- parts, do: chunk
            next_acc = Enum.reverse(data) ++ acc

            if :done in parts do
              {:ok, Enum.reverse(next_acc), :done}
            else
              drain_buffered_chunks(response, next_acc)
            end

          {:error, reason} ->
            {:error, format_stream_error(reason)}

          :unknown ->
            drain_buffered_chunks(response, acc)
        end
    after
      0 ->
        {:ok, Enum.reverse(acc), :open}
    end
  end

  defp drain_buffered_chunks(_response, acc), do: {:ok, Enum.reverse(acc), :open}

  defp owner_chunk_stream(owner, timeout) do
    Stream.resource(
      fn ->
        mon = SystemsRuntime.Proc.monitor(owner)
        {owner, mon, :open}
      end,
      fn
        {owner, mon, :done} ->
          {:halt, {owner, mon, :done}}

        {owner, mon, :open} ->
          req_ref = SystemsRuntime.Proc.make_ref()
          SystemsRuntime.Proc.send(owner, {:next, SystemsRuntime.Proc.self(), req_ref})

          SystemsClock.vreceive do
            {^req_ref, {:ok, data, state}} ->
              {data, {owner, mon, state}}

            {^req_ref, {:error, message}} ->
              raise message

            {:DOWN, ^mon, :process, ^owner, _reason} ->
              raise "synchronicity download terminated"
          after
            timeout + 5_000 ->
              raise "synchronicity download stalled"
          end
      end,
      fn {owner, mon, state} ->
        if state == :open, do: SystemsRuntime.Proc.send(owner, :cancel)
        SystemsRuntime.Proc.demonitor(mon, [:flush])
        :ok
      end
    )
  end

  # A non-async body (a test transport that answered whole) streams as one chunk.
  defp chunk_stream_body(body) when is_binary(body), do: [body]
  defp chunk_stream_body(body), do: [IO.iodata_to_binary(body)]

  defp direct_chunk_stream(%Req.Response{body: %Req.Response.Async{}} = response, timeout) do
    Stream.resource(
      fn -> {response, :open} end,
      fn
        {response, :open} -> next_direct_chunks(response, timeout)
        {response, :done} -> {:halt, {response, :done}}
      end,
      fn
        {response, :open} -> cancel_response(response)
        {_response, :done} -> :ok
      end
    )
  end

  defp next_direct_chunks(response, timeout) do
    SystemsClock.vreceive do
      message ->
        case Req.parse_message(response, message) do
          {:ok, parts} ->
            data = for {:data, chunk} <- parts, do: chunk
            state = if :done in parts, do: :done, else: :open
            {data, {response, state}}

          {:error, reason} ->
            raise format_stream_error(reason)

          :unknown ->
            next_direct_chunks(response, timeout)
        end
    after
      timeout ->
        raise "synchronicity download stalled"
    end
  end

  defp drain_text(%Req.Response{body: %Req.Response.Async{}} = response, timeout) do
    case collect_bounded(direct_chunk_stream(response, timeout), 64 * 1024) do
      {:ok, text, _truncated} -> text
      _ -> ""
    end
  end

  defp drain_text(%Req.Response{body: body}, _timeout), do: body

  defp cancel_response(response) do
    _ = Req.cancel_async_response(response)
    :ok
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  defp read_timeout(%Handle{req_options: req_options}) when is_list(req_options) do
    case Keyword.get(req_options, :receive_timeout, @read_timeout) do
      ms when is_integer(ms) and ms > 0 -> ms
      _ -> @read_timeout
    end
  end

  defp read_timeout(_drive), do: @read_timeout

  defp format_stream_error(%{__exception__: true, reason: :timeout}),
    do: "synchronicity download stalled"

  defp format_stream_error(:timeout),
    do: "synchronicity download stalled"

  defp format_stream_error(%{__exception__: true} = error) do
    case Exception.message(error) do
      "timeout" -> "synchronicity download stalled"
      message -> "synchronicity download failed: " <> message
    end
  end

  defp format_stream_error(reason),
    do: "synchronicity download failed: " <> inspect(reason)

  defp collect_bounded(stream, max_bytes) do
    {chunks, size, truncated} =
      Enum.reduce_while(stream, {[], 0, false}, fn chunk, {acc, size, _} ->
        size = size + byte_size(chunk)

        if size > max_bytes do
          {:halt, {[chunk | acc], size, true}}
        else
          {:cont, {[chunk | acc], size, false}}
        end
      end)

    body = acc_binary(chunks)

    if truncated or size > max_bytes,
      do: {:ok, binary_part(body, 0, max_bytes), true},
      else: {:ok, body, false}
  rescue
    error -> {:error, {:retryable, {:download, Exception.message(error)}}}
  end

  defp acc_binary(chunks), do: chunks |> Enum.reverse() |> IO.iodata_to_binary()

  defp content_length(response) do
    case Req.Response.get_header(response, "content-length") do
      [value | _] ->
        case Integer.parse(value) do
          {size, ""} when size >= 0 -> size
          _ -> nil
        end

      _ ->
        nil
    end
  end

  defp response_etag(response) do
    parse_synch_root(response) || parse_strong_etag(response)
  end

  defp parse_synch_root(response) do
    case Req.Response.get_header(response, "x-synch-root") do
      [value] when is_binary(value) ->
        trimmed = String.trim(value)

        if trimmed != "" and
             not String.starts_with?(trimmed, "W/") and
             not String.starts_with?(trimmed, "w/") and
             not String.contains?(trimmed, ["\"", ","]) and
             not Regex.match?(~r/\s/, trimmed) do
          trimmed
        else
          nil
        end

      _ ->
        nil
    end
  end

  defp parse_strong_etag(response) do
    case Req.Response.get_header(response, "etag") do
      [value] when is_binary(value) ->
        trimmed = String.trim(value)

        if String.starts_with?(trimmed, "\"") and String.ends_with?(trimmed, "\"") and
             byte_size(trimmed) >= 3 do
          inner = binary_part(trimmed, 1, byte_size(trimmed) - 2)
          if String.contains?(inner, "\""), do: nil, else: inner
        else
          nil
        end

      _ ->
        nil
    end
  end

  # Match browse_api.pick/3: a reader must advertise the requested space.
  # A newly provisioned cloud replica can be attached with no spaces.
  defp attached?(%{"devices" => devices}, space) when is_list(devices) do
    Enum.any?(devices, fn
      %{"spaces" => spaces} when is_list(spaces) -> space in spaces
      _ -> false
    end)
  end

  defp attached?(_body, _space), do: false

  # ---- shapes ----

  defp entry(%{} = raw) do
    %{
      name: string(raw["name"]),
      path: string(raw["path"]),
      kind: string(raw["kind"]),
      size: integer(raw["size"], 0),
      mtime_ns: integer(raw["mtime_ns"], 0),
      versions: integer(raw["versions"], 0),
      origin: string(raw["origin"]),
      root: string(raw["root"]),
      all: parse_entry_versions(raw["all"])
    }
  end

  defp parse_entry_versions(vs) when is_list(vs), do: Enum.map(vs, &version/1)
  defp parse_entry_versions(_), do: []

  defp version(%{} = raw) do
    %{
      root: string(raw["root"]),
      kind: string(raw["kind"]),
      size: integer(raw["size"], 0),
      mtime_ns: integer(raw["mtime_ns"], 0),
      seq: integer(raw["seq"], 0),
      attestors: List.wrap(raw["attestors"]) |> Enum.filter(&is_binary/1)
    }
  end

  defp string(value) when is_binary(value), do: value
  defp string(_value), do: ""

  defp integer(value, _default) when is_integer(value) and value >= 0, do: value
  defp integer(_value, default), do: default

  # JSON refusals carry `error.code`; the file route answers plain
  # `code: message`. Both come back as the bare code.
  defp error_code(%{"error" => %{"code" => code}}) when is_binary(code), do: code

  defp error_code(text) when is_binary(text) do
    case String.split(text, ":", parts: 2) do
      [code, _rest] -> String.trim(code)
      [code] -> String.trim(code)
    end
  end

  defp error_code(_body), do: nil

  defp transport_reason(%{__struct__: struct, reason: reason}), do: {struct, reason}
  defp transport_reason(%{__struct__: struct}), do: struct
  defp transport_reason(reason), do: reason

  # One bounded operation label for every file call; the outcome vocabulary
  # is `Salix.Telemetry`'s.
  defp measured(fun) do
    started_at = SystemsClock.monotonic_time()

    try do
      result = fun.()
      emit(outcome(result), started_at)
      result
    catch
      kind, reason ->
        emit("error", started_at)
        :erlang.raise(kind, reason, __STACKTRACE__)
    end
  end

  defp emit(outcome, started_at) do
    Salix.Telemetry.emit_operation(
      "salix_web",
      "drive_files",
      :salix,
      outcome,
      SystemsClock.monotonic_time() - started_at
    )
  end

  defp outcome({:ok, _}), do: "ok"
  defp outcome({:ok, _, _}), do: "ok"
  defp outcome({:ok, _, _, _}), do: "ok"
  defp outcome({:error, :not_found}), do: "other"
  defp outcome({:error, :auth}), do: "rejected"
  defp outcome({:error, :precondition}), do: "conflict"
  defp outcome({:error, reason}) when reason in [:too_large, :over_budget], do: "rejected"

  defp outcome({:error, reason})
       when reason in [
              :browse_disabled,
              :hosting_disabled,
              :no_device_attached,
              :no_cloud_attached
            ],
       do: "unavailable"

  defp outcome({:error, {:retryable, _}}), do: "unavailable"
  defp outcome({:error, {:invalid, _}}), do: "rejected"
  defp outcome(_), do: "other"
end
