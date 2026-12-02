defmodule SalixWeb.Migrations.StillfailStationsBackfill do
  @moduledoc """
  Backfills `salix_stillfail_stations` from authoritative S3 Group device
  records across every Tenant and Group (including Comma Workspaces and CFT
  Project Groups), covering pending never-connected connect lines and connected
  stations that have not yet pushed an index page, while preserving existing
  Stats and Task index cursors.

  Runs page by page after core rollout from
  `Comma.Release.transfer_agent_configuration_page/1`, tracked by the
  `stillfail_stations_directory_v1` marker in `salix_cutover_markers`.

  Each page expands Tenants and scans Groups with bounded 8-way concurrent S3
  reads (`SystemsClock.async_stream/3`, matching `TenantDirectoryBackfill`) while
  jumping straight past `dev-sbx-*` coding sandbox key ranges via
  `start_after: dev-sbx.` and committing Postgres upserts serially in the caller
  process. Any transient S3 failure halts the page before advancing the cursor
  so a failed listing never skips a Tenant or Group or marks the backfill
  complete. Before importing a record, exact-key `SalixEnv.Registry.get_device/3`
  re-verifies live existence; any stale candidate row left by a delete racing
  with an in-flight batch is filtered by exact-key S3 reads.
  """

  alias Salix.Control.Tenants
  alias SalixEnv.{Registry, StillfailDevices}
  alias SalixStore.{CutoverMarkers, Keys, S3, StillfailStations}

  @marker "stillfail_stations_directory_v1"
  @tenant_page 50
  @group_budget 100
  @device_budget 400
  @concurrency 8
  @coding_sandbox_prefix "dev-sbx-"
  @coding_sandbox_end "dev-sbx."

  @doc "One post-rollout page, resumed via `salix_cutover_markers`."
  def after_rollout_page(opts \\ []),
    do: CutoverMarkers.page(@marker, &page(&1, opts))

  @doc """
  One bounded page from `cursor` (nil starts from the first Tenant).
  Answers `{:ok, %{processed: n, next: next_cursor}}` where `next: nil` means
  every Tenant, Group, and non-sandbox device page has been scanned.
  """
  def page(cursor, opts \\ []) do
    config = %{
      tenant_page: Keyword.get(opts, :tenant_page, @tenant_page),
      group_budget: Keyword.get(opts, :group_budget, @group_budget),
      device_budget: Keyword.get(opts, :device_budget, @device_budget),
      concurrency: opts |> Keyword.get(:concurrency, @concurrency) |> max(1)
    }

    run_budget(normalize_cursor(cursor), config, 0, 0, 0)
  end

  defp run_budget(state, config, processed, groups_done, devices_read) do
    cond do
      groups_done >= config.group_budget or devices_read >= config.device_budget ->
        {:ok, %{processed: processed, next: state_or_nil(state)}}

      match?(
        %{"pending_groups" => [[_, _] | _], "device_cursor" => cursor} when is_binary(cursor),
        state
      ) ->
        [[tenant_id, group_id] | rest] = state["pending_groups"]
        remaining_devices = max(config.device_budget - devices_read, 1)

        with {:ok, %{entries: entries, read: read, next_device_key: next_key}} <-
               fetch_group_slice(tenant_id, group_id, state["device_cursor"], remaining_devices),
             {:ok, imported} <- import_entries(entries) do
          if is_binary(next_key) do
            {:ok,
             %{processed: processed + imported, next: %{state | "device_cursor" => next_key}}}
          else
            next_state = %{state | "pending_groups" => rest, "device_cursor" => nil}

            run_budget(
              next_state,
              config,
              processed + imported,
              groups_done + 1,
              devices_read + read
            )
          end
        end

      match?(%{"pending_groups" => [[_, _] | _]}, state) ->
        remaining_groups = max(config.group_budget - groups_done, 1)
        remaining_devices = max(config.device_budget - devices_read, 1)
        batch_size = min(config.concurrency, min(remaining_groups, remaining_devices))
        {batch, tail} = Enum.split(state["pending_groups"], batch_size)
        per_group_limit = max(div(remaining_devices, max(length(batch), 1)), 1)

        with {:ok, results} <- fetch_groups_batch(batch, per_group_limit, config.concurrency) do
          commit_batch(results, tail, state, config, processed, groups_done, devices_read)
        end

      state["tenants_done"] ->
        {:ok, %{processed: processed, next: nil}}

      true ->
        with {:ok, %{tenants: tenants, next: next_tenant_cursor}} <-
               Tenants.page(state["tenant_cursor"], config.tenant_page),
             {:ok, groups} <- expand_groups(tenants, config.concurrency) do
          next_state = %{
            "tenant_cursor" => next_tenant_cursor,
            "tenants_done" => is_nil(next_tenant_cursor),
            "pending_groups" => groups,
            "device_cursor" => nil
          }

          case {groups, next_state["tenants_done"]} do
            {[], true} ->
              {:ok, %{processed: processed, next: nil}}

            {[], false} ->
              run_budget(next_state, config, processed, groups_done + 1, devices_read)

            _ ->
              run_budget(next_state, config, processed, groups_done, devices_read)
          end
        end
    end
  end

  defp fetch_groups_batch(batch, per_group_limit, concurrency) do
    batch
    |> SystemsClock.async_stream(
      fn [tenant_id, group_id] = pair ->
        case fetch_group_slice(tenant_id, group_id, nil, per_group_limit) do
          {:ok, slice} -> {:ok, {pair, slice}}
          {:error, _} = error -> error
        end
      end,
      max_concurrency: concurrency,
      ordered: true,
      timeout: :infinity
    )
    |> Enum.reduce_while({:ok, []}, fn
      {:ok, {:ok, item}}, {:ok, acc} -> {:cont, {:ok, [item | acc]}}
      {:ok, {:error, _} = error}, {:ok, _acc} -> {:halt, error}
      {:exit, reason}, {:ok, _acc} -> {:halt, {:error, {:stillfail_stations_backfill, reason}}}
    end)
    |> case do
      {:ok, items} -> {:ok, Enum.reverse(items)}
      error -> error
    end
  end

  defp commit_batch([], tail, state, config, processed, groups_done, devices_read) do
    next_state = %{state | "pending_groups" => tail, "device_cursor" => nil}
    run_budget(next_state, config, processed, groups_done, devices_read)
  end

  defp commit_batch(
         [{pair, %{entries: entries, read: read, next_device_key: next_key}} | rest_batch],
         tail,
         state,
         config,
         processed,
         groups_done,
         devices_read
       ) do
    with {:ok, imported} <- import_entries(entries) do
      if is_binary(next_key) do
        remaining_pairs = [pair | Enum.map(rest_batch, fn {p, _} -> p end)] ++ tail

        next_state = %{
          state
          | "pending_groups" => remaining_pairs,
            "device_cursor" => next_key
        }

        {:ok, %{processed: processed + imported, next: next_state}}
      else
        commit_batch(
          rest_batch,
          tail,
          state,
          config,
          processed + imported,
          groups_done + 1,
          devices_read + read
        )
      end
    end
  end

  defp fetch_group_slice(tenant_id, group_id, device_cursor, limit) do
    prefix = Keys.ctl_group_devices_prefix(tenant_id, group_id)

    with {:ok, %{objects: objects, more?: more?}} <-
           list_non_sandbox_keys_page(prefix, device_cursor, limit),
         {:ok, entries} <- read_stillfail_entries(tenant_id, group_id, prefix, objects) do
      next_device_key =
        if more? and objects != [] do
          List.last(objects).key
        else
          nil
        end

      {:ok, %{entries: entries, read: length(objects), next_device_key: next_device_key}}
    end
  end

  defp list_non_sandbox_keys_page(prefix, start_after, max_keys) do
    sandbox_start = prefix <> @coding_sandbox_prefix
    sandbox_end = prefix <> @coding_sandbox_end

    effective_start_after =
      if is_binary(start_after) and start_after >= sandbox_start and start_after < sandbox_end do
        sandbox_end
      else
        start_after
      end

    opts =
      [max_keys: max_keys]
      |> then(fn o ->
        if effective_start_after, do: Keyword.put(o, :start_after, effective_start_after), else: o
      end)

    with {:ok, %{objects: objects, next: next}} <- S3.list(prefix, opts) do
      {before_sbx, from_sbx} =
        Enum.split_while(objects, &(not String.starts_with?(&1.key, sandbox_start)))

      case from_sbx do
        [] ->
          {:ok, %{objects: before_sbx, more?: not is_nil(next)}}

        _hit_sandbox ->
          after_sbx = Enum.drop_while(from_sbx, &String.starts_with?(&1.key, sandbox_start))

          cond do
            after_sbx != [] ->
              {:ok, %{objects: before_sbx ++ after_sbx, more?: not is_nil(next)}}

            is_nil(next) ->
              {:ok, %{objects: before_sbx, more?: false}}

            true ->
              remaining = max(max_keys - length(before_sbx), 1)

              with {:ok, %{objects: post_objects, next: post_next}} <-
                     S3.list(prefix, max_keys: remaining, start_after: sandbox_end) do
                {:ok, %{objects: before_sbx ++ post_objects, more?: not is_nil(post_next)}}
              end
          end
      end
    end
  end

  defp read_stillfail_entries(tenant_id, group_id, prefix, objects) do
    Enum.reduce_while(objects, {:ok, []}, fn %{key: key}, {:ok, acc} ->
      device_id = key |> String.replace_prefix(prefix, "") |> String.trim_trailing(".json")

      # Exact S3 read verifies live existence so a concurrently removed device is
      # never resurrected into Postgres.
      case Registry.get_device(tenant_id, group_id, device_id) do
        {:ok, current} ->
          if StillfailDevices.stillfail?(current) do
            workspace = get_in(current, ["meta", "stillfail_workspace"])
            {:cont, {:ok, [{tenant_id, group_id, device_id, workspace} | acc]}}
          else
            {:cont, {:ok, acc}}
          end

        {:error, :not_found} ->
          {:cont, {:ok, acc}}

        {:error, reason} ->
          {:halt, {:error, {:stillfail_stations_backfill, reason}}}
      end
    end)
    |> case do
      {:ok, entries} -> {:ok, Enum.reverse(entries)}
      error -> error
    end
  end

  defp import_entries(entries) do
    Enum.reduce_while(entries, {:ok, 0}, fn {tenant_id, group_id, device_id, workspace},
                                            {:ok, count} ->
      case StillfailStations.import_device(tenant_id, group_id, device_id, workspace) do
        {:ok, _station} -> {:cont, {:ok, count + 1}}
        {:error, :not_this_group} -> {:cont, {:ok, count}}
        {:error, reason} -> {:halt, {:error, {:stillfail_stations_backfill, reason}}}
      end
    end)
  end

  # List group keys directly from S3 in parallel (bounded concurrency) rather
  # than `Groups.list/1` (which swallows S3 errors as `[]`), so transient
  # storage failures fail and retry the page.
  defp expand_groups(tenants, concurrency) do
    tenants
    |> SystemsClock.async_stream(
      fn %{"tenant_id" => tenant_id} ->
        group_prefix = Keys.ctl_groups_prefix_for_tenant(tenant_id)

        case S3.list_all(group_prefix) do
          {:ok, objects} ->
            pairs =
              objects
              |> Enum.map(fn %{key: key} ->
                group_id =
                  key |> String.replace_prefix("ctl/groups/", "") |> String.trim_trailing(".json")

                [tenant_id, group_id]
              end)
              |> Enum.sort_by(fn [_t, g] -> g end)

            {:ok, pairs}

          {:error, reason} ->
            {:error, {:stillfail_stations_groups, tenant_id, reason}}
        end
      end,
      max_concurrency: concurrency,
      ordered: true,
      timeout: :infinity
    )
    |> Enum.reduce_while({:ok, []}, fn
      {:ok, {:ok, pairs}}, {:ok, acc} -> {:cont, {:ok, acc ++ pairs}}
      {:ok, {:error, _} = error}, {:ok, _acc} -> {:halt, error}
      {:exit, reason}, {:ok, _acc} -> {:halt, {:error, {:stillfail_stations_groups, reason}}}
    end)
  end

  defp state_or_nil(%{"pending_groups" => [], "tenants_done" => true}), do: nil
  defp state_or_nil(state), do: state

  defp normalize_cursor(nil) do
    %{
      "tenant_cursor" => nil,
      "tenants_done" => false,
      "pending_groups" => [],
      "device_cursor" => nil
    }
  end

  defp normalize_cursor(%{} = cursor) do
    %{
      "tenant_cursor" => Map.get(cursor, "tenant_cursor"),
      "tenants_done" => Map.get(cursor, "tenants_done", false) == true,
      "pending_groups" => Map.get(cursor, "pending_groups", []),
      "device_cursor" => Map.get(cursor, "device_cursor")
    }
  end
end
