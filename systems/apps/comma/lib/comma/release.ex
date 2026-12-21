defmodule Comma.Release do
  @moduledoc """
  Release-time entrypoints for schema migrations and deterministic local seeds.

  Progressive reconciliation belongs to domain workers. External provider sync
  remains an explicit operation and historical Salix migration manifests are
  retained only as offline baseline evidence.
  """

  @doc """
  One bounded Agent handoff page, called by the release runner ONLY after core
  rollout success. Use release RPC on a serving node; no application bootstrap,
  global maintenance or rollback is performed. The cursor is base64 JSON from
  the preceding response. An error leaves prior claims intact for exact retry.
  """
  def transfer_agent_configuration_page(cursor \\ nil) do
    rollout = Module.concat([SalixStore, AgentConfigurationRollout])
    transfer = Module.concat([BridgeForTeams, Agents, ConfigurationTransfer])

    decoded = if cursor, do: apply(Jason, :decode!, [Base.decode64!(cursor)]), else: nil

    result =
      cond do
        is_map(decoded) and decoded["stage"] == "cloudflare_profile" ->
          transfer_cloudflare_profile_page(decoded["source"])

        is_map(decoded) and decoded["stage"] == "group_compute" ->
          transfer_group_compute_page(decoded["source"])

        is_map(decoded) and decoded["stage"] == "station_roster" ->
          finish_station_roster()

        is_map(decoded) and decoded["stage"] == "conversation_search" ->
          open_conversation_search()

        is_map(decoded) and decoded["stage"] == "conversation_search_titles" ->
          conversation_search_titles_page()

        is_map(decoded) and decoded["stage"] == "task_files" ->
          open_task_files()

        is_map(decoded) and decoded["stage"] == "task_feed" ->
          open_task_feed()

        is_map(decoded) and decoded["stage"] == "cloud_vm_cutover" ->
          cloud_vm_cutover_page()

        is_map(decoded) and decoded["stage"] == "tenant_directory" ->
          tenant_directory_page()

        is_map(decoded) and decoded["stage"] == "stillfail_stations" ->
          stillfail_stations_page()

        is_map(decoded) and decoded["stage"] == "group_ownership_markers" ->
          group_ownership_markers_page()

        is_map(decoded) and decoded["stage"] == "workspace_provisioning" ->
          retry_workspace_provisioning_page(decoded["source"])

        is_map(decoded) and decoded["stage"] == "operator_prompt_refresh" ->
          operator_prompt_refresh_page(decoded["source"])

        true ->
          with {:ok, phase} <- apply(rollout, :state, []) do
            if phase == :complete do
              transfer_group_compute_page(nil)
            else
              with :ok <- apply(rollout, :open, []) do
                case apply(transfer, :page, [decoded]) do
                  {:ok, %{next_cursor: nil} = summary} ->
                    {:ok,
                     %{summary | next_cursor: %{"stage" => "group_compute", "source" => nil}}}

                  result ->
                    result
                end
              end
            end
          end
      end

    case result do
      {:ok, summary} ->
        next =
          if summary.next_cursor,
            do: apply(Jason, :encode!, [summary.next_cursor]) |> Base.encode64()

        payload =
          %{processed: summary.processed, next_cursor: next}
          |> then(fn map ->
            pending_claim = Map.get(summary, :pending_claim, 0)
            if pending_claim > 0, do: Map.put(map, :pending_claim, pending_claim), else: map
          end)
          |> then(fn map ->
            if is_nil(next) and enabled?(:bridge_for_teams, deployed_subsystems()) do
              Map.put(map, :cmft_protocol_activation_required, true)
            else
              map
            end
          end)

        IO.puts(
          "COMMA_AGENT_TRANSFER_RESULT:" <>
            apply(Jason, :encode!, [payload])
        )

        :ok

      {:error, reason} ->
        raise "Configuration/Compute handoff paused; core remains online. Retry this page: #{inspect(reason)}"
    end
  end

  defp transfer_group_compute_page(cursor) do
    migration = Module.concat([SalixStore, ComputeMigration])

    case apply(migration, :transfer_page, [cursor]) do
      {:ok, %{next_cursor: nil} = summary} ->
        {:ok, %{summary | next_cursor: %{"stage" => "cloudflare_profile", "source" => nil}}}

      {:ok, %{next_cursor: next} = summary} ->
        {:ok, %{summary | next_cursor: %{"stage" => "group_compute", "source" => next}}}

      error ->
        error
    end
  end

  defp transfer_cloudflare_profile_page(cursor) do
    migration = Module.concat([SalixStore, CloudflareProfileHandoff])

    case apply(migration, :transfer_page, [cursor]) do
      {:ok, %{next_cursor: nil} = summary} ->
        {:ok, %{summary | next_cursor: %{"stage" => "station_roster"}}}

      {:ok, %{next_cursor: next} = summary} ->
        {:ok, %{summary | next_cursor: %{"stage" => "cloudflare_profile", "source" => next}}}

      error ->
        error
    end
  end

  # Core rollout has succeeded, so no server of the release
  # before is left to write Comma's station tables: what they wrote is merged
  # into Salix once more and the window closes
  # (`Comma.Stations.SalixCopy.finish/1`). Done already, it does nothing. A
  # node without the Comma product has no such tables.
  defp finish_station_roster do
    copy = Module.concat([Comma, Stations, SalixCopy])
    repo = Module.concat([Comma, Repo])

    if enabled?(:comma_product, enabled_subsystems()) and Code.ensure_loaded?(copy) and
         SystemsRuntime.Proc.whereis(repo) != nil do
      case apply(copy, :finish, [repo]) do
        {:ok, _} ->
          {:ok, %{processed: 1, next_cursor: %{"stage" => "conversation_search"}}}

        {:error, reason} ->
          {:error, {:station_roster, reason}}
      end
    else
      {:ok, %{processed: 0, next_cursor: %{"stage" => "conversation_search"}}}
    end
  end

  # Core rollout has succeeded, so every writer runs the configured Task-search
  # generation: the release records that fleet fact and opens a bounded PG
  # backfill. The generation seals after the scan and its jobs finish. A node without Salix
  # or without a configured generation has nothing to open. Search failing to
  # open does not fail the release: it stays unavailable until the next one.
  defp open_conversation_search do
    search = Module.concat([SalixStore, ConversationSearch])
    authority = "comma-release:" <> (System.get_env("COMMA_REVISION") || "unknown")

    if enabled?(:salix, enabled_subsystems()) and Code.ensure_loaded?(search) do
      case apply(search, :open_after_rollout, [authority]) do
        {:ok, :opened} ->
          {:ok, %{processed: 1, next_cursor: %{"stage" => "conversation_search_titles"}}}

        {:ok, _state} ->
          {:ok, %{processed: 0, next_cursor: %{"stage" => "conversation_search_titles"}}}

        {:error, reason} ->
          IO.puts(:stderr, "Task search was not opened: #{inspect(reason)}")
          {:ok, %{processed: 0, next_cursor: %{"stage" => "conversation_search_titles"}}}
      end
    else
      {:ok, %{processed: 0, next_cursor: %{"stage" => "workspace_provisioning"}}}
    end
  end

  # Task search titles get their one-character grams
  # (`SalixStore.ConversationSearch.title_unigrams_after_rollout_page/1`): core
  # rollout has succeeded, so no server of the release before is left to write
  # a title without them. Page by page; once done, it does nothing. A page that
  # fails pauses the job, which runs the same page again.
  defp conversation_search_titles_page do
    search = Module.concat([SalixStore, ConversationSearch])

    if enabled?(:salix, enabled_subsystems()) and Code.ensure_loaded?(search) do
      case apply(search, :title_unigrams_after_rollout_page, []) do
        {:ok, %{processed: processed, done: true}} ->
          {:ok, %{processed: processed, next_cursor: %{"stage" => "task_files"}}}

        {:ok, %{processed: processed, done: false}} ->
          {:ok, %{processed: processed, next_cursor: %{"stage" => "conversation_search_titles"}}}

        {:error, reason} ->
          {:error, {:conversation_search_titles, reason}}
      end
    else
      {:ok, %{processed: 0, next_cursor: %{"stage" => "task_files"}}}
    end
  end

  # The Task file index (`SalixIM.TaskFiles`): core rollout has succeeded, so
  # no server of the release before is left to append a Message without
  # indexing it. The release records that and opens the backfill, which every
  # Pod drains (`SalixIM.TaskFilesBackfill`); Task file reads open once it
  # completes. A node without Salix has nothing to open. The backfill failing to
  # open does not fail the release: Task files stay unavailable until the next.
  defp open_task_files do
    files = Module.concat([SalixIM, TaskFiles])
    authority = "comma-release:" <> (System.get_env("COMMA_REVISION") || "unknown")

    if enabled?(:salix, enabled_subsystems()) and Code.ensure_loaded?(files) do
      case apply(files, :open_after_rollout, [authority]) do
        {:ok, :opened} ->
          {:ok, %{processed: 1, next_cursor: %{"stage" => "task_feed"}}}

        {:ok, _state} ->
          {:ok, %{processed: 0, next_cursor: %{"stage" => "task_feed"}}}

        {:error, reason} ->
          IO.puts(:stderr, "Task files were not opened: #{inspect(reason)}")
          {:ok, %{processed: 0, next_cursor: %{"stage" => "task_feed"}}}
      end
    else
      {:ok, %{processed: 0, next_cursor: %{"stage" => "task_feed"}}}
    end
  end

  # The Task Feed projection (`SalixIM.TaskFeed`): core rollout has succeeded,
  # so every server projects live writes. The release opens the bounded
  # historical backfill (`SalixIM.TaskFeedBackfill`); failure does not block
  # the release.
  defp open_task_feed do
    feed = Module.concat([SalixIM, TaskFeed])
    authority = "comma-release:" <> (System.get_env("COMMA_REVISION") || "unknown")

    if enabled?(:salix, enabled_subsystems()) and Code.ensure_loaded?(feed) do
      case apply(feed, :open_after_rollout, [authority]) do
        {:ok, :opened} ->
          {:ok, %{processed: 1, next_cursor: %{"stage" => "cloud_vm_cutover"}}}

        {:ok, _state} ->
          {:ok, %{processed: 0, next_cursor: %{"stage" => "cloud_vm_cutover"}}}

        {:error, reason} ->
          IO.puts(:stderr, "Task feed backfill was not opened: #{inspect(reason)}")
          {:ok, %{processed: 0, next_cursor: %{"stage" => "cloud_vm_cutover"}}}
      end
    else
      {:ok, %{processed: 0, next_cursor: %{"stage" => "cloud_vm_cutover"}}}
    end
  end

  # The Cloud VM cutover (`SalixWeb.Migrations.CloudVMCutover`): where the
  # deployment retires the Cloud VM, what names it is changed once, page by
  # page, and the Cloudflare VMs are asked to stop. Elsewhere, and once done,
  # it does nothing. A node without Salix has nothing to change. A page that
  # fails pauses the job, which runs the same page again.
  defp cloud_vm_cutover_page do
    cutover = Module.concat([SalixWeb, Migrations, CloudVMCutover])

    if enabled?(:salix, enabled_subsystems()) and Code.ensure_loaded?(cutover) do
      case apply(cutover, :after_rollout_page, []) do
        {:ok, %{processed: processed, done: true}} ->
          {:ok, %{processed: processed, next_cursor: %{"stage" => "tenant_directory"}}}

        {:ok, %{processed: processed, done: false}} ->
          {:ok, %{processed: processed, next_cursor: %{"stage" => "cloud_vm_cutover"}}}

        {:error, reason} ->
          {:error, {:cloud_vm_cutover, reason}}
      end
    else
      {:ok, %{processed: 0, next_cursor: %{"stage" => "tenant_directory"}}}
    end
  end

  # The Tenant directory backfill (`SalixWeb.Migrations.TenantDirectoryBackfill`):
  # core rollout has succeeded, so every Pod that makes a Tenant also writes
  # its directory row; the backfill fills the rows of the Tenants made before,
  # page by page, and records which product made each one. Once done, it does
  # nothing. A node without Salix has no directory. A page that fails pauses
  # the job, which runs the same page again.
  defp tenant_directory_page do
    backfill = Module.concat([SalixWeb, Migrations, TenantDirectoryBackfill])

    if enabled?(:salix, enabled_subsystems()) and Code.ensure_loaded?(backfill) do
      case apply(backfill, :after_rollout_page, [&tenant_products/1]) do
        {:ok, %{processed: processed, done: true}} ->
          {:ok, %{processed: processed, next_cursor: %{"stage" => "stillfail_stations"}}}

        {:ok, %{processed: processed, done: false}} ->
          {:ok, %{processed: processed, next_cursor: %{"stage" => "tenant_directory"}}}

        {:error, reason} ->
          {:error, {:tenant_directory, reason}}
      end
    else
      {:ok, %{processed: 0, next_cursor: %{"stage" => "stillfail_stations"}}}
    end
  end

  # The still.fail station directory backfill
  # (`SalixWeb.Migrations.StillfailStationsBackfill`): core rollout has
  # succeeded, so every Pod minting a still.fail connect line also writes its
  # Postgres candidate directory row; this pass fills rows (and workspace_id)
  # for devices made before across all Tenants and Groups (including CFT).
  defp stillfail_stations_page do
    backfill = Module.concat([SalixWeb, Migrations, StillfailStationsBackfill])

    if enabled?(:salix, enabled_subsystems()) and Code.ensure_loaded?(backfill) do
      case apply(backfill, :after_rollout_page, []) do
        {:ok, %{processed: processed, done: true}} ->
          {:ok, %{processed: processed, next_cursor: %{"stage" => "group_ownership_markers"}}}

        {:ok, %{processed: processed, done: false}} ->
          {:ok, %{processed: processed, next_cursor: %{"stage" => "stillfail_stations"}}}

        {:error, reason} ->
          {:error, {:stillfail_stations, reason}}
      end
    else
      {:ok, %{processed: 0, next_cursor: %{"stage" => "group_ownership_markers"}}}
    end
  end

  @group_ownership_markers_comma_marker "group_ownership_markers_comma_v1"
  @group_ownership_markers_bft_marker "group_ownership_markers_bft_v1"

  @doc """
  RPC entrypoint called by `comma-release` on split owner pods when `pod/comma-0`
  reports `:comma_product_backfill_pending` or `:bft_backfill_pending`.

  Prints `COMMA_GROUP_MARKERS_LOCAL_RESULT:{...}` with `"owner": false` when this
  pod does not run the target subsystem's Repo, or advances one bounded page in
  `salix_cutover_markers` when this pod owns the Repo.
  """
  def backfill_group_ownership_markers_local_page_rpc(subsystem \\ :auto) do
    case do_local_owner_markers_page(subsystem) do
      {:ok, %{owner: owner, processed: processed, pending_claim: pending_claim, done: done}} ->
        IO.puts(
          "COMMA_GROUP_MARKERS_LOCAL_RESULT:" <>
            apply(Jason, :encode!, [
              %{
                owner: owner,
                processed: processed,
                pending_claim: pending_claim,
                done: done
              }
            ])
        )

        :ok

      {:error, reason} ->
        raise "Group ownership markers local backfill paused: #{inspect(reason)}"
    end
  end

  defp do_local_owner_markers_page(subsystem) do
    markers = Module.concat([SalixStore, CutoverMarkers])
    salix_repo = Module.concat([SalixStore, Repo])

    comma_repo =
      SystemsRuntime.get_env(
        :comma_core,
        :team_workspaces_repo_process,
        Module.concat([Comma, Repo])
      )

    bft_repo =
      SystemsRuntime.get_env(
        :comma_core,
        :cmft_control_bft_repo,
        Module.concat([BridgeForTeams, Repo])
      )

    if not (Code.ensure_loaded?(markers) and SystemsRuntime.Proc.whereis(salix_repo) != nil) do
      {:error, :salix_store_unavailable}
    else
      case subsystem do
        :comma_product ->
          if SystemsRuntime.Proc.whereis(comma_repo) != nil do
            with {:ok, summary} <- run_comma_markers_cutover_page(markers) do
              {:ok,
               %{
                 owner: true,
                 processed: summary.processed,
                 pending_claim: Map.get(summary, :pending_claim, 0),
                 done: summary.done
               }}
            end
          else
            {:ok, %{owner: false, processed: 0, pending_claim: 0, done: false}}
          end

        :bridge_for_teams ->
          if SystemsRuntime.Proc.whereis(bft_repo) != nil do
            with {:ok, summary} <- run_bft_markers_cutover_page(markers) do
              {:ok,
               %{
                 owner: true,
                 processed: summary.processed,
                 pending_claim: Map.get(summary, :pending_claim, 0),
                 done: summary.done
               }}
            end
          else
            {:ok, %{owner: false, processed: 0, pending_claim: 0, done: false}}
          end

        :auto ->
          cond do
            SystemsRuntime.Proc.whereis(comma_repo) != nil and
                not apply(markers, :completed_cleanly?, [@group_ownership_markers_comma_marker]) ->
              do_local_owner_markers_page(:comma_product)

            SystemsRuntime.Proc.whereis(bft_repo) != nil and
                not apply(markers, :completed_cleanly?, [@group_ownership_markers_bft_marker]) ->
              do_local_owner_markers_page(:bridge_for_teams)

            true ->
              {:ok, %{owner: false, processed: 0, pending_claim: 0, done: true}}
          end
      end
    end
  end

  @doc """
  Runs one bounded, resumable page of local-subsystem group ownership marker /
  CMFT generation backfill and records durable progress in `salix_cutover_markers`.
  """
  def backfill_group_ownership_markers_local_page(subsystem \\ :auto) do
    markers = Module.concat([SalixStore, CutoverMarkers])
    salix_repo = Module.concat([SalixStore, Repo])

    if Code.ensure_loaded?(markers) and SystemsRuntime.Proc.whereis(salix_repo) != nil do
      case subsystem do
        :comma_product ->
          run_comma_markers_cutover_page(markers)

        :bridge_for_teams ->
          run_bft_markers_cutover_page(markers)

        :auto ->
          enabled = enabled_subsystems()

          cond do
            enabled?(:comma_product, enabled) and
                not apply(markers, :completed_cleanly?, [@group_ownership_markers_comma_marker]) ->
              run_comma_markers_cutover_page(markers)

            enabled?(:bridge_for_teams, enabled) and
                not apply(markers, :completed_cleanly?, [@group_ownership_markers_bft_marker]) ->
              run_bft_markers_cutover_page(markers)

            true ->
              {:ok, %{processed: 0, pending_claim: 0, done: true}}
          end
      end
    else
      {:error, :salix_store_unavailable}
    end
  end

  # Durable, keyset-paginated group ownership markers (`team` / `non_team`) for
  # standalone Salix credential checks, plus pre-upgrade CMFT bound-station
  # reconciliation. Each owner (Comma and BFT) persists its own page cursor,
  # pending_claim count/IDs, and completion record in `salix_cutover_markers`.
  @cmft_generation_protocol_marker "cmft_generation_protocol_v1"

  defp group_ownership_markers_page do
    markers = Module.concat([SalixStore, CutoverMarkers])
    salix_repo = Module.concat([SalixStore, Repo])

    if not (Code.ensure_loaded?(markers) and SystemsRuntime.Proc.whereis(salix_repo) != nil) do
      {:error, {:group_ownership_markers, :salix_store_unavailable}}
    else
      deployed = deployed_subsystems()

      # Explicitly reset markers to `skipped_not_deployed` whenever a product
      # subsystem is absent from the active deployment topology, even if a prior
      # deployment had marked it `complete`. Re-adding the subsystem later will
      # therefore run a fresh backfill and fresh CMFT protocol verification.
      if not enabled?(:comma_product, deployed) do
        apply(markers, :record, [
          @group_ownership_markers_comma_marker,
          %{"phase" => "skipped_not_deployed", "failed" => 0}
        ])
      end

      if not enabled?(:bridge_for_teams, deployed) do
        apply(markers, :record, [
          @group_ownership_markers_bft_marker,
          %{"phase" => "skipped_not_deployed", "failed" => 0}
        ])

        apply(markers, :record, [
          @cmft_generation_protocol_marker,
          %{"phase" => "skipped_not_deployed", "failed" => 0}
        ])
      end

      comma_done? =
        not enabled?(:comma_product, deployed) or
          apply(markers, :completed_cleanly?, [@group_ownership_markers_comma_marker])

      bft_done? =
        not enabled?(:bridge_for_teams, deployed) or
          apply(markers, :completed_cleanly?, [@group_ownership_markers_bft_marker])

      cond do
        not comma_done? ->
          case run_comma_markers_cutover_page(markers) do
            {:ok, %{processed: 0, done: true}} ->
              advance_bft_markers_stage(markers)

            {:ok, %{processed: processed, done: _} = summary} ->
              {:ok,
               %{
                 processed: processed,
                 pending_claim: Map.get(summary, :pending_claim, 0),
                 next_cursor: %{"stage" => "group_ownership_markers"}
               }}

            {:error, reason} ->
              {:error, {:group_ownership_markers, reason}}
          end

        not bft_done? ->
          advance_bft_markers_stage(markers)

        true ->
          bft_ev = apply(markers, :get, [@group_ownership_markers_bft_marker]) || %{}

          {:ok,
           %{
             processed: 0,
             pending_claim: bft_ev["pending_claim"] || 0,
             next_cursor: %{"stage" => "workspace_provisioning"}
           }}
      end
    end
  end

  defp advance_bft_markers_stage(markers) do
    if apply(markers, :completed_cleanly?, [@group_ownership_markers_bft_marker]) do
      bft_ev = apply(markers, :get, [@group_ownership_markers_bft_marker]) || %{}

      {:ok,
       %{
         processed: 0,
         pending_claim: bft_ev["pending_claim"] || 0,
         next_cursor: %{"stage" => "workspace_provisioning"}
       }}
    else
      case run_bft_markers_cutover_page(markers) do
        {:ok, %{processed: processed, done: true} = summary} ->
          bft_ev = apply(markers, :get, [@group_ownership_markers_bft_marker]) || %{}

          {:ok,
           %{
             processed: processed,
             pending_claim:
               max(Map.get(summary, :pending_claim, 0), bft_ev["pending_claim"] || 0),
             next_cursor: %{"stage" => "workspace_provisioning"}
           }}

        {:ok, %{processed: processed, done: false} = summary} ->
          {:ok,
           %{
             processed: processed,
             pending_claim: Map.get(summary, :pending_claim, 0),
             next_cursor: %{"stage" => "group_ownership_markers"}
           }}

        {:error, reason} ->
          {:error, {:group_ownership_markers, reason}}
      end
    end
  end

  defp run_comma_markers_cutover_page(markers) do
    apply(markers, :page, [
      @group_ownership_markers_comma_marker,
      &dispatch_comma_markers_page/1
    ])
  end

  defp run_bft_markers_cutover_page(markers) do
    apply(markers, :page, [
      @group_ownership_markers_bft_marker,
      &dispatch_bft_markers_page/1
    ])
  end

  defp dispatch_comma_markers_page(after_id) do
    tw = Module.concat([Comma, TeamWorkspaces])

    comma_repo =
      SystemsRuntime.get_env(
        :comma_core,
        :team_workspaces_repo_process,
        Module.concat([Comma, Repo])
      )

    cond do
      Code.ensure_loaded?(tw) and
        function_exported?(tw, :backfill_group_ownership_markers_page, 1) and
          SystemsRuntime.Proc.whereis(comma_repo) != nil ->
        apply(tw, :backfill_group_ownership_markers_page, [after_id])

      peer = find_comma_product_peer(comma_repo) ->
        try do
          :erpc.call(peer, tw, :backfill_group_ownership_markers_page, [after_id], 30_000)
        rescue
          err -> {:error, {:comma_product_peer_failed, err}}
        catch
          _, reason -> {:error, {:comma_product_peer_failed, reason}}
        end

      enabled?(:comma_product, deployed_subsystems()) ->
        {:error, :comma_product_backfill_pending}

      true ->
        # Deployment manifest confirms :comma_product is not deployed in this cluster.
        # Record `skipped_not_deployed` (never `complete`) so adding :comma_product later
        # automatically runs the real backfill.
        {:ok, %{processed: 0, next: nil, skipped_not_deployed: true}}
    end
  end

  defp dispatch_bft_markers_page(position) do
    cmft_mod =
      SystemsRuntime.get_env(
        :comma_core,
        :cmft_control_target_mod,
        Module.concat([BridgeForTeams, Cmft])
      )

    bft_repo =
      SystemsRuntime.get_env(
        :comma_core,
        :cmft_control_bft_repo,
        Module.concat([BridgeForTeams, Repo])
      )

    cond do
      Code.ensure_loaded?(cmft_mod) and
        function_exported?(cmft_mod, :backfill_bft_release_page, 1) and
          SystemsRuntime.Proc.whereis(bft_repo) != nil ->
        apply(cmft_mod, :backfill_bft_release_page, [position])

      peer = find_bft_peer(bft_repo) ->
        try do
          :erpc.call(peer, cmft_mod, :backfill_bft_release_page, [position], 30_000)
        rescue
          err -> {:error, {:bft_peer_failed, err}}
        catch
          _, reason -> {:error, {:bft_peer_failed, reason}}
        end

      enabled?(:bridge_for_teams, deployed_subsystems()) ->
        {:error, :bft_backfill_pending}

      true ->
        # Deployment manifest confirms :bridge_for_teams is not deployed in this cluster.
        # Record `skipped_not_deployed` (never `complete`) so adding :bridge_for_teams
        # later runs the real BFT backfill and never opens the CMFT protocol gate early.
        {:ok, %{processed: 0, next: nil, skipped_not_deployed: true}}
    end
  end

  @doc "Probes whether this pod supports generation-stamped CMFT station enrollment."
  def cmft_generation_protocol_probe do
    enabled = enabled_subsystems()
    comma_stations = Module.concat([Comma, Stations])
    bft_cmft = Module.concat([BridgeForTeams, Cmft])

    comma_ok? =
      not enabled?(:comma_product, enabled) or
        (Code.ensure_loaded?(comma_stations) and
           function_exported?(comma_stations, :cmft_generation_protocol_version, 0) and
           apply(comma_stations, :cmft_generation_protocol_version, []) == 1)

    bft_ok? =
      not enabled?(:bridge_for_teams, enabled) or
        (Code.ensure_loaded?(bft_cmft) and
           function_exported?(bft_cmft, :cmft_generation_protocol_version, 0) and
           apply(bft_cmft, :cmft_generation_protocol_version, []) == 1)

    %{
      supported: comma_ok? and bft_ok?,
      comma_product: enabled?(:comma_product, enabled),
      bridge_for_teams: enabled?(:bridge_for_teams, enabled),
      deployed_subsystems: Enum.map(deployed_subsystems(), &Atom.to_string/1),
      protocol_version: 1
    }
  end

  @doc "Release RPC wrapper for `cmft_generation_protocol_probe/0`."
  def cmft_generation_protocol_probe_rpc do
    result = cmft_generation_protocol_probe()
    IO.puts("COMMA_CMFT_PROTOCOL_PROBE:" <> apply(Jason, :encode!, [result]))
    :ok
  end

  @doc """
  Activates the live CMFT generation protocol readiness gate (`cmft_generation_protocol_v1`)
  ONLY after real BFT data backfill (`group_ownership_markers_bft_v1`) is complete AND
  every connected Comma enrollment writer supports protocol v1.
  """
  def activate_cmft_generation_protocol(verified_writers \\ []) when is_list(verified_writers) do
    markers = Module.concat([SalixStore, CutoverMarkers])
    salix_repo = Module.concat([SalixStore, Repo])

    cond do
      not (Code.ensure_loaded?(markers) and SystemsRuntime.Proc.whereis(salix_repo) != nil) ->
        {:error, :salix_store_unavailable}

      not enabled?(:bridge_for_teams, deployed_subsystems()) ->
        apply(markers, :record, [
          @cmft_generation_protocol_marker,
          %{"phase" => "skipped_not_deployed", "failed" => 0}
        ])

        {:ok, :skipped_not_deployed}

      not apply(markers, :completed_cleanly?, [@group_ownership_markers_bft_marker]) ->
        {:error, :bft_backfill_incomplete}

      not all_connected_comma_writers_upgraded?() ->
        {:error, :legacy_comma_writer_connected}

      true ->
        apply(markers, :record, [
          @cmft_generation_protocol_marker,
          %{
            "phase" => "complete",
            "failed" => 0,
            "protocol_version" => 1,
            "verified_writers" => verified_writers
          }
        ])

        {:ok, :activated}
    end
  end

  @doc "Release RPC wrapper for `activate_cmft_generation_protocol/1`."
  def activate_cmft_generation_protocol_rpc(verified_writers \\ []) do
    case activate_cmft_generation_protocol(verified_writers) do
      {:ok, :activated} ->
        IO.puts(
          "COMMA_CMFT_PROTOCOL_ACTIVATE:" <>
            apply(Jason, :encode!, [%{activated: true, protocol_version: 1}])
        )

        :ok

      {:ok, :skipped_not_deployed} ->
        IO.puts(
          "COMMA_CMFT_PROTOCOL_ACTIVATE:" <>
            apply(Jason, :encode!, [%{activated: false, skipped_not_deployed: true}])
        )

        :ok

      {:error, reason} ->
        raise "CMFT generation protocol activation refused: #{inspect(reason)}"
    end
  end

  @doc "Closes `cmft_generation_protocol_v1` (called before rollback or downgrade)."
  def deactivate_cmft_generation_protocol do
    markers = Module.concat([SalixStore, CutoverMarkers])

    salix_repo =
      SystemsRuntime.get_env(
        :comma,
        :salix_store_repo_process,
        Module.concat([SalixStore, Repo])
      )

    if Code.ensure_loaded?(markers) and SystemsRuntime.Proc.whereis(salix_repo) != nil do
      apply(markers, :record, [
        @cmft_generation_protocol_marker,
        %{"phase" => "closed", "failed" => 0}
      ])

      :ok
    else
      {:error, :salix_store_unavailable}
    end
  end

  @doc "Release RPC wrapper for `deactivate_cmft_generation_protocol/0`."
  def deactivate_cmft_generation_protocol_rpc do
    case deactivate_cmft_generation_protocol() do
      :ok ->
        IO.puts(
          "COMMA_CMFT_PROTOCOL_DEACTIVATE:" <> apply(Jason, :encode!, [%{activated: false}])
        )

        :ok

      {:error, reason} ->
        raise "CMFT generation protocol deactivation refused: #{inspect(reason)}"
    end
  end

  defp all_connected_comma_writers_upgraded? do
    bft_cmft = Module.concat([BridgeForTeams, Cmft])

    if Code.ensure_loaded?(bft_cmft) and
         function_exported?(bft_cmft, :all_connected_comma_writers_upgraded?, 0) do
      apply(bft_cmft, :all_connected_comma_writers_upgraded?, [])
    else
      true
    end
  end

  defp deployed_subsystems do
    comma = Module.concat([Comma])

    if Code.ensure_loaded?(comma) and function_exported?(comma, :deployed_subsystems, 0) do
      apply(comma, :deployed_subsystems, [])
    else
      enabled_subsystems()
    end
  end

  defp find_comma_product_peer(comma_repo) do
    case SystemsRuntime.get_env(:comma, :group_ownership_markers_comma_peer_fn, nil) do
      fun when is_function(fun, 0) ->
        fun.()

      _ ->
        Enum.find(Node.list(:visible), fn node ->
          try do
            :erpc.call(node, Process, :whereis, [comma_repo], 1_500) != nil
          rescue
            _ -> false
          catch
            _, _ -> false
          end
        end)
    end
  end

  defp find_bft_peer(bft_repo, deadline \\ nil) do
    case SystemsRuntime.get_env(:comma, :group_ownership_markers_bft_peer_fn, nil) do
      fun when is_function(fun, 0) ->
        fun.()

      _ ->
        Enum.find(Node.list(:visible), fn node ->
          # With a `deadline`, each node is asked only for what is left of it.
          timeout =
            if deadline,
              do: min(1_500, deadline - SystemsClock.monotonic_time(:millisecond)),
              else: 1_500

          try do
            timeout > 0 and :erpc.call(node, Process, :whereis, [bft_repo], timeout) != nil
          rescue
            _ -> false
          catch
            _, _ -> false
          end
        end)
    end
  end

  @doc false
  # The product that made each of one page of Tenant ids, from the product
  # stores' own Tenant mappings, each read with one indexed query: a standard
  # or legacy Team Workspace's Tenant, the guest policy's Tenant and every router-only
  # (guest) Tenant are Comma's; an Organization's Tenant is Comma for Teams'.
  # A store this node does not run maps nothing.
  def tenant_products(tenant_ids) when is_list(tenant_ids) do
    enabled = enabled_subsystems()
    comma = comma_tenant_ids(tenant_ids, enabled)
    cft = cft_tenant_ids(tenant_ids, enabled)

    {:ok,
     Map.new(tenant_ids, fn id ->
       product =
         cond do
           MapSet.member?(comma, id) -> "comma"
           MapSet.member?(cft, id) -> "cft"
           true -> nil
         end

       {id, product}
     end)}
  rescue
    exception -> {:error, {:tenant_products, Exception.message(exception)}}
  end

  defp comma_tenant_ids([], _enabled), do: MapSet.new()

  defp comma_tenant_ids(tenant_ids, enabled) do
    repo = Module.concat([Comma, Repo])
    profiles = Module.concat([SalixStore, TenantProfiles])
    guests = apply(profiles, :router_only_ids, [tenant_ids])

    if enabled?(:comma_product, enabled) and SystemsRuntime.Proc.whereis(repo) != nil do
      %{rows: workspace_rows} =
        sql_query!(
          repo,
          """
          SELECT salix_tenant_id FROM comma_workspaces
          WHERE salix_tenant_id = ANY($1)
            AND kind IN ('standard', 'team')
            AND (kind <> 'team' OR salix_tenant_id IS DISTINCT FROM org_salix_tenant_id)
          """,
          [tenant_ids]
        )

      %{rows: policy_rows} =
        sql_query!(
          repo,
          "SELECT salix_tenant_id FROM comma_guest_policy WHERE id = 1 AND salix_tenant_id = ANY($1)",
          [tenant_ids]
        )

      (workspace_rows ++ policy_rows)
      |> Enum.map(&hd/1)
      |> MapSet.new()
      |> MapSet.union(guests)
    else
      guests
    end
  end

  defp cft_tenant_ids([], _enabled), do: MapSet.new()

  defp cft_tenant_ids(tenant_ids, enabled) do
    repo = Module.concat([BridgeForTeams, Repo])

    if enabled?(:bridge_for_teams, enabled) and SystemsRuntime.Proc.whereis(repo) != nil do
      %{rows: rows} =
        sql_query!(
          repo,
          "SELECT salix_tenant_id FROM organizations WHERE salix_tenant_id = ANY($1)",
          [tenant_ids]
        )

      rows |> Enum.map(&hd/1) |> MapSet.new()
    else
      MapSet.new()
    end
  end

  defp sql_query!(repo, sql, params),
    do: apply(Module.concat([Ecto, Adapters, SQL]), :query!, [repo, sql, params])

  @doc """
  Explicit ops task (run via `bin/comma rpc` on a serving node after all pods
  include PR #6764) to isolate historical cross-tenant shared `blobs/{uuid}`
  entries before personal tenant erasure runs.

  Defaults to `dry_run: true`. Pass `dry_run: false` to copy shared Team blobs
  into fresh Team-owned UUIDs and record the `forwarded_blob_isolation_v1`
  cutover marker (which requires `failed == 0` and zero post-apply live shared
  blobs to unblock `SalixTenantErasure`).
  """
  def backfill_forwarded_blobs(opts \\ []) when is_list(opts) do
    comma_repo = Module.concat([Comma, Repo])
    salix_repo = Module.concat([SalixStore, Repo])
    backfill = Module.concat([SalixWeb, Migrations, ForwardedBlobBackfill])

    group_resolver = fn -> resolve_backfill_groups(comma_repo, salix_repo) end

    apply(backfill, :run, [
      opts
      |> Keyword.put_new(:dry_run, true)
      |> Keyword.put(:group_resolver, group_resolver)
    ])
  end

  defp resolve_backfill_groups(comma_repo, salix_repo) do
    %{rows: team_ws_rows} =
      sql_query!(
        comma_repo,
        "SELECT DISTINCT salix_group_id FROM comma_workspaces WHERE kind = 'team' AND salix_group_id IS NOT NULL",
        []
      )

    %{rows: team_collab_rows} =
      sql_query!(
        comma_repo,
        """
        SELECT DISTINCT c.group_id
        FROM comma_task_collaborators c
        JOIN comma_workspaces w ON w.id = c.workspace_id
        WHERE w.kind = 'team' AND c.group_id IS NOT NULL
        """,
        []
      )

    %{rows: personal_ws_rows} =
      sql_query!(
        comma_repo,
        "SELECT DISTINCT salix_group_id FROM comma_workspaces WHERE kind <> 'team' AND salix_group_id IS NOT NULL",
        []
      )

    %{rows: personal_collab_rows} =
      sql_query!(
        comma_repo,
        """
        SELECT DISTINCT c.group_id
        FROM comma_task_collaborators c
        JOIN comma_workspaces w ON w.id = c.workspace_id
        WHERE w.kind <> 'team' AND c.group_id IS NOT NULL
        """,
        []
      )

    %{rows: deleted_collab_rows} =
      sql_query!(
        comma_repo,
        """
        SELECT DISTINCT
          NULLIF(elem->>'group_id', '') AS group_id,
          NULLIF(elem->>'salix_tenant_id', '') AS salix_tenant_id
        FROM comma_external_operations,
             LATERAL jsonb_array_elements(metadata->'collaboration_groups') AS elem
        WHERE operation_type = 'account_deletion'
          AND jsonb_typeof(metadata->'collaboration_groups') = 'array'
        """,
        []
      )

    deleted_personal_collab_group_ids =
      Enum.flat_map(deleted_collab_rows, fn
        [gid, _tid] when is_binary(gid) and gid != "" -> [gid]
        _ -> []
      end)

    deleted_personal_collab_tenant_ids =
      Enum.flat_map(deleted_collab_rows, fn
        [_gid, tid] when is_binary(tid) and tid != "" -> [tid]
        _ -> []
      end)

    %{rows: team_tenant_rows} =
      sql_query!(
        comma_repo,
        """
        SELECT DISTINCT salix_tenant_id
        FROM comma_workspaces
        WHERE kind = 'team' AND salix_tenant_id IS NOT NULL
        UNION
        SELECT DISTINCT org_salix_tenant_id
        FROM comma_workspaces
        WHERE kind = 'team' AND org_salix_tenant_id IS NOT NULL
        """,
        []
      )

    %{rows: personal_tenant_rows} =
      sql_query!(
        comma_repo,
        """
        SELECT DISTINCT salix_tenant_id
        FROM comma_workspaces
        WHERE kind <> 'team' AND salix_tenant_id IS NOT NULL
        """,
        []
      )

    team_tenant_set =
      team_tenant_rows
      |> Enum.map(&hd/1)
      |> Enum.filter(&(is_binary(&1) and &1 != ""))
      |> MapSet.new()

    raw_personal_tenant_set =
      (Enum.map(personal_tenant_rows, &hd/1) ++ deleted_personal_collab_tenant_ids)
      |> Enum.filter(&(is_binary(&1) and &1 != ""))
      |> MapSet.new()

    tenant_overlap_count =
      team_tenant_set
      |> MapSet.intersection(raw_personal_tenant_set)
      |> MapSet.size()

    {discovered_team_groups, discovered_personal_groups} =
      discover_salix_agent_groups(salix_repo, team_tenant_set, raw_personal_tenant_set)

    team_group_set =
      (Enum.map(team_ws_rows ++ team_collab_rows, &hd/1) ++ MapSet.to_list(discovered_team_groups))
      |> Enum.filter(&(is_binary(&1) and &1 != ""))
      |> MapSet.new()

    raw_personal_group_set =
      (Enum.map(personal_ws_rows ++ personal_collab_rows, &hd/1) ++
         deleted_personal_collab_group_ids ++ MapSet.to_list(discovered_personal_groups))
      |> Enum.filter(&(is_binary(&1) and &1 != ""))
      |> MapSet.new()

    group_overlap_count =
      team_group_set
      |> MapSet.intersection(raw_personal_group_set)
      |> MapSet.size()

    if tenant_overlap_count > 0 or group_overlap_count > 0 do
      {:error,
       {:group_ownership_overlap,
        %{
          tenant_overlap_count: tenant_overlap_count,
          group_overlap_count: group_overlap_count
        }}}
    else
      team_group_ids = team_group_set |> MapSet.to_list() |> Enum.sort()
      personal_group_ids = raw_personal_group_set |> MapSet.to_list() |> Enum.sort()
      {:ok, team_group_ids, personal_group_ids}
    end
  end

  @salix_agents_scan_page_size 1000

  defp discover_salix_agent_groups(salix_repo, team_tenant_set, personal_tenant_set) do
    if MapSet.size(team_tenant_set) == 0 and MapSet.size(personal_tenant_set) == 0 do
      {MapSet.new(), MapSet.new()}
    else
      scan_salix_agent_groups_page(
        salix_repo,
        nil,
        team_tenant_set,
        personal_tenant_set,
        MapSet.new(),
        MapSet.new()
      )
    end
  end

  # Bounded primary-key scan over `salix_agents (agent_id)` — avoids unindexed
  # `WHERE tenant_id = ANY(...)` scans on production Postgres.
  defp scan_salix_agent_groups_page(
         salix_repo,
         cursor,
         team_tenant_set,
         personal_tenant_set,
         team_groups,
         personal_groups
       ) do
    %{rows: rows} =
      if is_nil(cursor) do
        sql_query!(
          salix_repo,
          """
          SELECT agent_id, tenant_id, group_id
          FROM salix_agents
          ORDER BY agent_id
          LIMIT $1
          """,
          [@salix_agents_scan_page_size]
        )
      else
        sql_query!(
          salix_repo,
          """
          SELECT agent_id, tenant_id, group_id
          FROM salix_agents
          WHERE agent_id > $1
          ORDER BY agent_id
          LIMIT $2
          """,
          [cursor, @salix_agents_scan_page_size]
        )
      end

    if rows == [] do
      {team_groups, personal_groups}
    else
      {next_team, next_personal} =
        Enum.reduce(rows, {team_groups, personal_groups}, fn
          [_aid, tid, gid], {t_acc, p_acc} when is_binary(gid) and gid != "" ->
            t_acc =
              if MapSet.member?(team_tenant_set, tid), do: MapSet.put(t_acc, gid), else: t_acc

            p_acc =
              if MapSet.member?(personal_tenant_set, tid), do: MapSet.put(p_acc, gid), else: p_acc

            {t_acc, p_acc}

          _row, acc ->
            acc
        end)

      if length(rows) < @salix_agents_scan_page_size do
        {next_team, next_personal}
      else
        [last_agent_id, _tid, _gid] = List.last(rows)

        scan_salix_agent_groups_page(
          salix_repo,
          last_agent_id,
          team_tenant_set,
          personal_tenant_set,
          next_team,
          next_personal
        )
      end
    end
  end

  @blob_backfill_marker_scalar_keys [
    "phase",
    "error_code",
    "processed",
    "isolated",
    "skipped_changed",
    "skipped_missing",
    "failed",
    "shared_blob_uuids",
    "shared_entries_outside_forward_path",
    "post_apply_verified",
    "post_apply_shared_blob_uuids",
    "post_apply_live_shared_blob_uuids",
    "post_apply_missing_shared_blob_uuids"
  ]

  @allowed_blob_backfill_error_codes [
    "team_manifest_read_failed",
    "personal_manifest_read_failed",
    "post_apply_head_failed",
    "group_ownership_overlap",
    "already_running",
    "run_lost_ownership",
    "verification_failed",
    "unexpected_exception"
  ]

  @erasure_launch_at ~U[2026-12-09 16:46:26Z]
  @deleted_users_erasure_page_size 200
  @salix_agents_erasure_page_size 500

  @doc """
  Read-only, zero-PII aggregate audit of account-deletion rollout readiness.

  Returns ONLY aggregate counts, booleans, and whitelisted scalar marker fields
  (never user IDs, emails, workspace IDs, tenant IDs, group IDs, or agent IDs).
  """
  @spec audit_account_deletion_rollout() :: {:ok, map()}
  def audit_account_deletion_rollout do
    comma_repo = Module.concat([Comma, Repo])
    salix_repo = Module.concat([SalixStore, Repo])
    analytics = Module.concat([Comma, Analytics])
    tenant_erasure = Module.concat([Salix, Control, TenantErasure])
    cutover_markers = Module.concat([SalixStore, CutoverMarkers])

    posthog_configured? = apply(analytics, :person_deletion_configured?, [])
    backfill_complete? = apply(tenant_erasure, :blob_backfill_complete?, [])
    marker_name = apply(tenant_erasure, :blob_backfill_marker, [])
    raw_marker = apply(cutover_markers, :get, [marker_name])

    %{rows: [[deleted_personal_workspaces, deleted_personal_workspace_owners]]} =
      sql_query!(
        comma_repo,
        """
        SELECT
          COUNT(*)::bigint,
          COUNT(DISTINCT owner_user_id)::bigint
        FROM comma_workspaces
        WHERE kind = 'standard' AND status = 'deleted'
        """,
        []
      )

    %{
      rows: [
        [
          deleted_users_total,
          deleted_users_since_erasure_launch,
          deleted_users_missing_deleted_at
        ]
      ]
    } =
      sql_query!(
        comma_repo,
        """
        SELECT
          COUNT(*)::bigint,
          COUNT(*) FILTER (WHERE deleted_at >= '2026-12-09T16:46:26Z'::timestamptz)::bigint,
          COUNT(*) FILTER (WHERE deleted_at IS NULL)::bigint
        FROM comma_users
        WHERE status = 'deleted'
        """,
        []
      )

    %{rows: deletion_op_rows} =
      sql_query!(
        comma_repo,
        """
        SELECT
          status,
          COALESCE(metadata->'terminal_evidence'->>'posthog_person_deleted' = 'true', false) AS posthog_person_deleted,
          COUNT(*)::bigint AS count
        FROM comma_external_operations
        WHERE operation_type = 'account_deletion'
        GROUP BY 1, 2
        ORDER BY 1, 2
        """,
        []
      )

    %{rows: purge_queue_rows} =
      sql_query!(
        salix_repo,
        """
        SELECT status, pass, COUNT(*)::bigint AS count
        FROM salix_tenant_purge_queue
        GROUP BY 1, 2
        ORDER BY 1, 2
        """,
        []
      )

    %{rows: oban_job_rows} =
      sql_query!(
        comma_repo,
        """
        SELECT state, COUNT(*)::bigint AS count
        FROM oban_jobs
        WHERE worker = 'Comma.Workers.SalixTenantErasure'
        GROUP BY 1
        ORDER BY 1
        """,
        []
      )

    deleted_users_personal_erasure =
      audit_deleted_users_personal_erasure(comma_repo, salix_repo)

    {:ok,
     %{
       "posthog_person_deletion_configured" => posthog_configured? == true,
       "blob_backfill_complete" => backfill_complete? == true,
       "blob_backfill_marker" => sanitize_blob_backfill_marker(raw_marker),
       "deleted_users_total" => deleted_users_total,
       "deleted_users_since_erasure_launch" => deleted_users_since_erasure_launch,
       "deleted_users_missing_deleted_at" => deleted_users_missing_deleted_at,
       "deleted_personal_workspaces" => deleted_personal_workspaces,
       "deleted_personal_workspace_owners" => deleted_personal_workspace_owners,
       "deleted_users_personal_erasure" => deleted_users_personal_erasure,
       "account_deletion_operations" =>
         Enum.map(deletion_op_rows, fn [status, posthog_deleted, count] ->
           %{
             "status" => status,
             "posthog_person_deleted" => posthog_deleted == true,
             "count" => count
           }
         end),
       "salix_tenant_purge_queue" =>
         Enum.map(purge_queue_rows, fn [status, pass, count] ->
           %{"status" => status, "pass" => pass, "count" => count}
         end),
       "salix_erasure_oban_jobs" =>
         Enum.map(oban_job_rows, fn [state, count] ->
           %{"state" => state, "count" => count}
         end)
     }}
  end

  defp audit_deleted_users_personal_erasure(comma_repo, salix_repo) do
    empty_summary = %{
      "users_with_personal_workspace" => 0,
      "users_erased" => 0,
      "users_salix_unerased_total" => 0,
      "users_salix_unerased_pre_erasure_launch" => 0,
      "users_salix_unerased_since_erasure_launch" => 0,
      "users_salix_unerased_missing_deleted_at" => 0,
      "users_clickhouse_pending_only" => 0,
      "users_unknown" => 0
    }

    # Pass 1: PK-page deleted users with personal workspaces into compact
    # {uid => {bucket, [tids]}} and target_tids MapSet.
    {user_workspaces, target_tids} =
      scan_deleted_user_workspaces_page(comma_repo, nil, %{}, MapSet.new())

    if map_size(user_workspaces) == 0 do
      empty_summary
    else
      # Pass 2: One PK-paged scan of salix_agents (ORDER BY agent_id LIMIT 500),
      # collecting only tenant_ids present in target_tids.
      agent_tids =
        if MapSet.size(target_tids) == 0 do
          MapSet.new()
        else
          scan_salix_agents_for_tenants(salix_repo, target_tids, nil, MapSet.new())
        end

      # Pass 3: Query salix_tenant_purge_queue in chunks of 200 by PK tenant_id.
      purge_map = fetch_purge_queue_by_tenants(salix_repo, target_tids)

      # Pass 4: Check S3.head(Keys.ctl_tenant(tid)) for each target tenant_id.
      head_states = fetch_ctl_tenant_head_states(target_tids)

      Enum.reduce(user_workspaces, empty_summary, fn {_uid, {bucket, tids}}, acc ->
        user_state =
          Enum.reduce(tids, :erased, fn tid, state_acc ->
            ws_state = classify_workspace_erasure_state(tid, agent_tids, purge_map, head_states)
            merge_erasure_state(state_acc, ws_state)
          end)

        acc = Map.update!(acc, "users_with_personal_workspace", &(&1 + 1))

        case user_state do
          :erased ->
            Map.update!(acc, "users_erased", &(&1 + 1))

          :clickhouse_pending ->
            Map.update!(acc, "users_clickhouse_pending_only", &(&1 + 1))

          :unknown ->
            Map.update!(acc, "users_unknown", &(&1 + 1))

          :salix_unerased ->
            bucket_key =
              case bucket do
                :pre_launch -> "users_salix_unerased_pre_erasure_launch"
                :since_launch -> "users_salix_unerased_since_erasure_launch"
                :missing_deleted_at -> "users_salix_unerased_missing_deleted_at"
              end

            acc
            |> Map.update!("users_salix_unerased_total", &(&1 + 1))
            |> Map.update!(bucket_key, &(&1 + 1))
        end
      end)
    end
  end

  defp scan_deleted_user_workspaces_page(comma_repo, cursor, user_workspaces, target_tids) do
    %{rows: rows} =
      case cursor do
        nil ->
          sql_query!(
            comma_repo,
            """
            SELECT u.id, w.id, u.deleted_at, w.salix_tenant_id
            FROM comma_users u
            JOIN comma_workspaces w ON w.owner_user_id = u.id
            WHERE u.status = 'deleted' AND w.kind = 'standard'
            ORDER BY u.id, w.id
            LIMIT $1
            """,
            [@deleted_users_erasure_page_size]
          )

        {last_user_id, last_workspace_id} ->
          sql_query!(
            comma_repo,
            """
            SELECT u.id, w.id, u.deleted_at, w.salix_tenant_id
            FROM comma_users u
            JOIN comma_workspaces w ON w.owner_user_id = u.id
            WHERE u.status = 'deleted'
              AND w.kind = 'standard'
              AND (u.id, w.id) > ($1, $2)
            ORDER BY u.id, w.id
            LIMIT $3
            """,
            [last_user_id, last_workspace_id, @deleted_users_erasure_page_size]
          )
      end

    if rows == [] do
      {user_workspaces, target_tids}
    else
      {next_user_workspaces, next_target_tids} =
        Enum.reduce(rows, {user_workspaces, target_tids}, fn [uid, _wid, deleted_at, tid],
                                                             {uw_acc, tid_acc} ->
          bucket = deleted_at_bucket(deleted_at)

          uw_acc =
            Map.update(uw_acc, uid, {bucket, [tid]}, fn {prev_bucket, prev_tids} ->
              {prev_bucket, [tid | prev_tids]}
            end)

          tid_acc =
            if is_binary(tid) and tid != "",
              do: MapSet.put(tid_acc, tid),
              else: tid_acc

          {uw_acc, tid_acc}
        end)

      if length(rows) < @deleted_users_erasure_page_size do
        {next_user_workspaces, next_target_tids}
      else
        [last_user_id, last_workspace_id, _deleted_at, _tid] = List.last(rows)

        scan_deleted_user_workspaces_page(
          comma_repo,
          {last_user_id, last_workspace_id},
          next_user_workspaces,
          next_target_tids
        )
      end
    end
  end

  defp scan_salix_agents_for_tenants(salix_repo, target_tids, cursor, found_tids) do
    %{rows: rows} =
      case cursor do
        nil ->
          sql_query!(
            salix_repo,
            """
            SELECT agent_id, tenant_id
            FROM salix_agents
            ORDER BY agent_id
            LIMIT $1
            """,
            [@salix_agents_erasure_page_size]
          )

        last_agent_id ->
          sql_query!(
            salix_repo,
            """
            SELECT agent_id, tenant_id
            FROM salix_agents
            WHERE agent_id > $1
            ORDER BY agent_id
            LIMIT $2
            """,
            [last_agent_id, @salix_agents_erasure_page_size]
          )
      end

    if rows == [] do
      found_tids
    else
      next_found =
        Enum.reduce(rows, found_tids, fn [_agent_id, tid], acc ->
          if is_binary(tid) and MapSet.member?(target_tids, tid),
            do: MapSet.put(acc, tid),
            else: acc
        end)

      if length(rows) < @salix_agents_erasure_page_size do
        next_found
      else
        [last_agent_id, _tid] = List.last(rows)
        scan_salix_agents_for_tenants(salix_repo, target_tids, last_agent_id, next_found)
      end
    end
  end

  defp fetch_purge_queue_by_tenants(salix_repo, target_tids) do
    target_tids
    |> MapSet.to_list()
    |> Enum.chunk_every(@deleted_users_erasure_page_size)
    |> Enum.reduce(%{}, fn chunk, acc ->
      %{rows: rows} =
        sql_query!(
          salix_repo,
          "SELECT tenant_id, status, pass FROM salix_tenant_purge_queue WHERE tenant_id = ANY($1)",
          [chunk]
        )

      Enum.reduce(rows, acc, fn [tid, status, pass], map ->
        Map.put(map, tid, {status, pass})
      end)
    end)
  end

  defp fetch_ctl_tenant_head_states(target_tids) do
    s3 = Module.concat([SalixStore, S3])
    keys = Module.concat([SalixStore, Keys])

    target_tids
    |> MapSet.to_list()
    |> Map.new(fn tid ->
      key = apply(keys, :ctl_tenant, [tid])

      state =
        case apply(s3, :head, [key]) do
          {:ok, _} -> :exists
          {:error, :not_found} -> :missing
          {:error, _} -> :error
        end

      {tid, state}
    end)
  end

  defp classify_workspace_erasure_state(tid, _agent_tids, _purge_map, _head_states)
       when not is_binary(tid) or tid == "",
       do: :unknown

  defp classify_workspace_erasure_state(tid, agent_tids, purge_map, head_states) do
    head_state = Map.get(head_states, tid, :error)
    purge_entry = Map.get(purge_map, tid)

    purge_pre_pass1? =
      case purge_entry do
        nil -> false
        {_status, pass} -> not is_integer(pass) or pass < 1
      end

    clickhouse_pending? =
      case purge_entry do
        nil -> false
        {"completed", pass} when is_integer(pass) and pass >= 2 -> false
        {_status, pass} when is_integer(pass) and pass >= 1 -> true
        _ -> false
      end

    cond do
      MapSet.member?(agent_tids, tid) or head_state == :exists or purge_pre_pass1? ->
        :salix_unerased

      head_state == :error ->
        :unknown

      clickhouse_pending? ->
        :clickhouse_pending

      true ->
        :erased
    end
  end

  defp merge_erasure_state(:salix_unerased, _), do: :salix_unerased
  defp merge_erasure_state(_, :salix_unerased), do: :salix_unerased
  defp merge_erasure_state(:unknown, _), do: :unknown
  defp merge_erasure_state(_, :unknown), do: :unknown
  defp merge_erasure_state(:clickhouse_pending, _), do: :clickhouse_pending
  defp merge_erasure_state(_, :clickhouse_pending), do: :clickhouse_pending
  defp merge_erasure_state(:erased, :erased), do: :erased

  defp deleted_at_bucket(nil), do: :missing_deleted_at

  defp deleted_at_bucket(%DateTime{} = dt) do
    if DateTime.compare(dt, @erasure_launch_at) == :lt, do: :pre_launch, else: :since_launch
  end

  defp deleted_at_bucket(%NaiveDateTime{} = ndt) do
    case DateTime.from_naive(ndt, "Etc/UTC") do
      {:ok, dt} -> deleted_at_bucket(dt)
      _ -> :missing_deleted_at
    end
  end

  defp deleted_at_bucket(_other), do: :missing_deleted_at

  defp sanitize_blob_backfill_marker(nil), do: nil

  defp sanitize_blob_backfill_marker(marker) when is_map(marker) do
    Enum.reduce(@blob_backfill_marker_scalar_keys, %{}, fn key, acc ->
      case Map.fetch(marker, key) do
        {:ok, val} when key == "phase" and val in ["complete", "incomplete", "running"] ->
          Map.put(acc, key, val)

        {:ok, val} when key == "error_code" and val in @allowed_blob_backfill_error_codes ->
          Map.put(acc, key, val)

        {:ok, val} when is_integer(val) or is_boolean(val) ->
          Map.put(acc, key, val)

        _ ->
          acc
      end
    end)
  end

  defp sanitize_blob_backfill_marker(_other), do: nil

  # Queue recovery after core rollout. Billing and Salix are rechecked by the
  # worker; this page does not wait for any provider, including Synchronicity.
  defp retry_workspace_provisioning_page(cursor) do
    workspaces = Module.concat([Comma, Workspaces])
    repo = Module.concat([Comma, Repo])

    if enabled?(:comma_product, enabled_subsystems()) and Code.ensure_loaded?(workspaces) and
         SystemsRuntime.Proc.whereis(repo) != nil do
      case apply(workspaces, :retry_failed_provisioning_page, [cursor]) do
        {:ok, %{next_cursor: nil} = summary} ->
          {:ok,
           %{summary | next_cursor: %{"stage" => "operator_prompt_refresh", "source" => nil}}}

        {:ok, %{next_cursor: next} = summary} ->
          {:ok,
           %{summary | next_cursor: %{"stage" => "workspace_provisioning", "source" => next}}}

        {:error, reason} ->
          {:error, {:workspace_provisioning, reason}}
      end
    else
      {:ok,
       %{processed: 0, next_cursor: %{"stage" => "operator_prompt_refresh", "source" => nil}}}
    end
  end

  # Queue one bounded page of AI colleague instruction and default-schedule
  # refreshes after core rollout so existing Operators converge idempotently.
  # The stage keeps its name; each page retires the fixed schedules of up to
  # 25 AI colleagues (`BridgeForTeams.Operators.retire_page/2`) within a 20 s
  # budget. The budget travels as a duration: the node that runs the page
  # starts its own clock.
  @operator_page_budget_ms 20_000

  defp operator_prompt_refresh_page(cursor) do
    operators =
      SystemsRuntime.get_env(
        :comma,
        :operator_prompt_refresh_module,
        Module.concat([BridgeForTeams, Operators])
      )

    repo =
      SystemsRuntime.get_env(
        :comma_core,
        :cmft_control_bft_repo,
        Module.concat([BridgeForTeams, Repo])
      )

    deadline = SystemsClock.monotonic_time(:millisecond) + @operator_page_budget_ms
    remaining = fn -> deadline - SystemsClock.monotonic_time(:millisecond) end

    result =
      cond do
        not enabled?(:bridge_for_teams, deployed_subsystems()) ->
          {:ok, %{processed: 0, next: nil}}

        Code.ensure_loaded?(operators) and SystemsRuntime.Proc.whereis(repo) != nil ->
          case remaining.() do
            remaining_ms when remaining_ms > 0 ->
              apply(operators, :retire_page, [cursor, remaining_ms])

            _none_left ->
              {:error, :page_budget_exhausted}
          end

        peer = find_bft_peer(repo, deadline) ->
          # The peer starts its own clock from what is left here.
          case remaining.() do
            remaining_ms when remaining_ms > 0 ->
              try do
                :erpc.call(
                  peer,
                  operators,
                  :retire_page,
                  [cursor, remaining_ms],
                  remaining_ms
                )
              rescue
                err -> {:error, {:bft_peer_failed, err}}
              catch
                _, reason -> {:error, {:bft_peer_failed, reason}}
              end

            _none_left ->
              {:error, :page_budget_exhausted}
          end

        remaining.() <= 0 ->
          {:error, :page_budget_exhausted}

        true ->
          {:error, :bft_repo_unavailable}
      end

    case result do
      {:ok, %{processed: processed, next: nil}} ->
        {:ok, %{processed: processed, next_cursor: nil}}

      {:ok, %{processed: processed, next: next}} ->
        {:ok,
         %{
           processed: processed,
           next_cursor: %{"stage" => "operator_prompt_refresh", "source" => next}
         }}

      {:error, reason} ->
        {:error, {:operator_prompt_refresh, reason}}
    end
  end

  @synchronicity_default_limit 100
  @synchronicity_max_limit 1_000

  @doc "Read one bounded S or C source page without changing source data or progress."
  def inventory_salix_pg(unit, cursor \\ nil, opts \\ []) when unit in [:s, :c] do
    source = salix_pg_import_module(unit)
    common = Module.concat([SalixStore, PGAuthorityImport])
    apply(common, :with_dependencies, [fn -> apply(source, :inventory, [cursor, opts]) end])
  end

  @doc "Import bounded S or C pages in the release runner's writer-frozen maintenance window."
  def import_salix_pg(unit, opts \\ []) when unit in [:s, :c] do
    unless Keyword.get(opts, :confirm_no_writers, false),
      do: raise(ArgumentError, "PG authority import requires confirm_no_writers: true")

    source = salix_pg_import_module(unit)
    common = Module.concat([SalixStore, PGAuthorityImport])
    apply(common, :with_dependencies, [fn -> apply(source, :run, [opts]) end])
  end

  @doc "Complete both bounded imports inside the release runner's exclusive stage."
  def migrate_salix_pg_authority(opts \\ []) do
    common = Module.concat([SalixStore, PGAuthorityImport])

    apply(common, :with_dependencies, [
      fn ->
        apply(common, :with_source_budget, [
          fn shared ->
            {:ok, supervisor} = Task.Supervisor.start_link(max_children: 2)

            try do
              results =
                Task.Supervisor.async_stream_nolink(
                  supervisor,
                  [:s, :c],
                  &complete_salix_pg_unit(&1, Keyword.merge(opts, shared)),
                  max_concurrency: 2,
                  ordered: true,
                  timeout: :infinity
                )
                |> Enum.to_list()

              # Exhaust both tasks before reporting an error: the peer must no
              # longer be reading or committing when dependencies are stopped.
              Enum.zip([:s, :c], results)
              |> Enum.each(fn
                {_unit, {:ok, :ok}} ->
                  :ok

                {unit, result} ->
                  raise "Salix #{unit} authority import failed: #{inspect(result)}"
              end)
            after
              Supervisor.stop(supervisor)
            end
          end,
          opts
        ])
      end
    ])

    :ok
  end

  defp complete_salix_pg_unit(unit, opts) do
    apply(salix_pg_import_module(unit), :with_context, [
      &complete_salix_pg_import(unit, &1),
      opts
    ])
  end

  defp complete_salix_pg_import(unit, opts) do
    case apply(salix_pg_import_module(unit), :step, [opts]) do
      {:ok, %{phase: "complete", cursor: %{"phase" => "complete"}}} -> :ok
      {:ok, _progress} -> complete_salix_pg_import(unit, opts)
      error -> error
    end
  end

  defp salix_pg_import_module(:s), do: Module.concat([SalixAgent, PGImport])
  defp salix_pg_import_module(:c), do: Module.concat([SalixIM, PGImport])

  @doc "Prune expired, verified format-3 migration backups; defaults to dry-run."
  def prune_salix_format3_backups(opts \\ []) do
    {:ok, _} = Application.ensure_all_started(:salix_store)

    case apply(Module.concat([SalixAgent, SessionFormat3BackupPrune]), :run, [opts]) do
      {:ok, summary} ->
        IO.puts("salix format-3 backup prune: #{inspect(summary)}")
        {:ok, summary}

      {:error, reason} ->
        raise "salix format-3 backup prune stopped: #{inspect(reason)}"
    end
  end

  @doc """
  Release-native Synchronicity provisioning for one Comma Workspace or a bounded
  batch of missing or existing mappings.

      bin/comma rpc 'Comma.Release.provision_synchronicity("wsp_...")'
      bin/comma rpc 'Comma.Release.provision_synchronicity(all_missing: true, limit: 100)'

  The OTP release ships no Mix runtime, so production operators use this entry
  instead of `mix comma.synchronicity.provision`. Batch successes are persisted
  before later rows run. All-missing retries skip rows with both ids. A failed
  provider call raises after printing the bounded summary so the release command
  exits nonzero.
  Use refresh_all: true to include mapped rows. Page with last_workspace_id as
  after_id until processed is zero. Retry failed ids before advancing.
  The control plane enforces enabled browsing and hosting on each refresh.
  """
  @spec provision_synchronicity(String.t() | keyword()) :: {:ok, map()}
  def provision_synchronicity(workspace_id) when is_binary(workspace_id) do
    if workspace_id == "", do: raise("Synchronicity Workspace id must not be empty")

    ensure_comma_core_started!()

    synchronicity = Module.concat([Comma, Synchronicity])

    case apply(synchronicity, :provision_workspace_by_id, [workspace_id]) do
      {:ok, result} ->
        summary = %{
          mode: :workspace,
          workspace_id: workspace_id,
          processed: 1,
          succeeded: 1,
          failed: 0,
          remote_created: result.created
        }

        IO.puts("Synchronicity provisioning: #{inspect(summary)}")
        {:ok, summary}

      {:error, reason} ->
        raise "Synchronicity provisioning failed for #{workspace_id}: #{inspect(reason)}"
    end
  end

  def provision_synchronicity(opts) when is_list(opts) do
    ensure_provision_options!(opts)
    limit = Keyword.get(opts, :limit, @synchronicity_default_limit)
    ensure_synchronicity_limit!(limit)
    ensure_comma_core_started!()

    synchronicity = Module.concat([Comma, Synchronicity])

    mode = if Keyword.get(opts, :refresh_all) == true, do: :refresh_all, else: :all_missing

    result =
      case mode do
        :refresh_all -> apply(synchronicity, :refresh_all, [limit, Keyword.get(opts, :after_id)])
        :all_missing -> apply(synchronicity, :provision_missing, [limit])
      end

    case result do
      {:ok, summary} ->
        summary = Map.put(summary, :mode, mode)
        IO.puts("Synchronicity provisioning: #{inspect(summary)}")
        {:ok, summary}

      {:error, %{failed: failed} = summary} ->
        IO.puts("Synchronicity provisioning: #{inspect(Map.put(summary, :mode, mode))}")
        raise "Synchronicity provisioning left #{failed} Workspace(s) unresolved"

      {:error, reason} ->
        raise "Synchronicity provisioning failed: #{inspect(reason)}"
    end
  end

  def provision_synchronicity(_target) do
    raise ArgumentError,
          "expected a Workspace id, all_missing: true, or refresh_all: true"
  end

  @doc """
  Release-native entry for the archived-schedule sweep (#849): pause the
  agent-receiver schedules of every already-archived agent, once.

      bin/comma eval 'Comma.Release.pause_archived_agent_schedules()'
      bin/comma eval 'Comma.Release.pause_archived_agent_schedules(dry_run: true)'

  Same contract as `mix salix.schedules.pause_archived`: idempotent,
  user-paused rows untouched, raises when any per-agent update failed.
  """
  @spec pause_archived_agent_schedules(keyword()) :: {:ok, map()}
  def pause_archived_agent_schedules(opts \\ []) do
    case Application.ensure_all_started(:salix_store) do
      {:ok, _started} ->
        case apply(Module.concat([SalixAgent, ArchivedScheduleSweep]), :run, [opts]) do
          {:ok, summary} ->
            IO.puts("archived-schedule sweep: #{inspect(summary)}")
            {:ok, summary}

          {:error, reason} ->
            # `bin/comma eval` exits 0 for any returned value — raising is the
            # only way a failed sweep fails the invocation.
            raise "archived-schedule sweep failed: #{inspect(reason)}"
        end

      {:error, reason} ->
        raise "could not start salix_store for the archived-schedule sweep: #{inspect(reason)}"
    end
  end

  @doc """
  One-time repair of Routine member provenance on legacy managed OAuth
  connections (see `CommaWeb.MemberIdentityBackfill`). Run it on the serving
  node; the default lists candidates without writing:

      bin/comma rpc 'Comma.Release.backfill_member_identity(dry_run: true)'
      bin/comma rpc 'Comma.Release.backfill_member_identity(dry_run: false)'

  Each call covers at most 100 profiles; repeat with `after: <next_after>`
  until `next_after` is nil.
  """
  @spec backfill_member_identity(keyword()) :: {:ok, map()}
  def backfill_member_identity(opts \\ []) do
    case apply(Module.concat([CommaWeb, MemberIdentityBackfill]), :run, [opts]) do
      {:ok, %{"failed" => 0} = summary} ->
        IO.puts("member identity backfill: #{apply(Jason, :encode!, [summary])}")
        {:ok, summary}

      {:ok, summary} ->
        raise "member identity backfill failed: #{apply(Jason, :encode!, [summary])}"
    end
  end

  @doc """
  Release-native entry for the format-1 backup prune (the OTP release ships
  no Mix, so the documented Mix task cannot run in a pod):

      bin/comma eval 'Comma.Release.prune_salix_format1_backups()'
      bin/comma eval 'Comma.Release.prune_salix_format1_backups(dry_run: true)'

  Same contract as `mix salix.session.prune_format1_backups`: refuses inside
  the retention window, verifies the sampled migrated sessions through the
  real window/archive read path, deletes only afterwards.
  """
  @spec prune_salix_format1_backups(keyword()) :: {:ok, map()}
  def prune_salix_format1_backups(opts \\ []) do
    case Application.ensure_all_started(:salix_store) do
      {:ok, _started} ->
        case apply(Module.concat([SalixAgent, SessionFormat1BackupPrune]), :run, [opts]) do
          {:ok, summary} ->
            IO.puts("salix format-1 backup prune: #{inspect(summary)}")
            {:ok, summary}

          {:error, reason} ->
            # `bin/comma eval` exits 0 for any returned value — raising is the
            # only way a failed prune fails the invocation.
            raise "salix format-1 backup prune failed: #{inspect(reason)}"
        end

      {:error, reason} ->
        raise "could not start salix_store for the backup prune: #{inspect(reason)}"
    end
  end

  defp ensure_provision_options!(opts) do
    if Keyword.keyword?(opts) do
      allowed = [:all_missing, :refresh_all, :limit, :after_id]
      unknown = Keyword.keys(opts) -- allowed

      cond do
        unknown != [] ->
          raise ArgumentError, "unknown Synchronicity provisioning options: #{inspect(unknown)}"

        {Keyword.get(opts, :all_missing, false), Keyword.get(opts, :refresh_all, false)} not in [
          {true, false},
          {false, true}
        ] ->
          raise ArgumentError,
                "batch Synchronicity provisioning requires all_missing: true or refresh_all: true, not both"

        Keyword.has_key?(opts, :after_id) and
            (Keyword.get(opts, :refresh_all) != true or
               not is_binary(opts[:after_id]) or opts[:after_id] == "") ->
          raise ArgumentError, "after_id requires refresh_all: true and a nonempty Workspace id"

        true ->
          :ok
      end
    else
      raise ArgumentError,
            "expected a Workspace id, all_missing: true, or refresh_all: true"
    end
  end

  defp ensure_synchronicity_limit!(limit)
       when is_integer(limit) and limit in 1..@synchronicity_max_limit,
       do: :ok

  defp ensure_synchronicity_limit!(_limit) do
    raise ArgumentError,
          "Synchronicity provisioning limit must be between 1 and #{@synchronicity_max_limit}"
  end

  defp ensure_comma_core_started! do
    case Application.ensure_all_started(:comma_core) do
      {:ok, _started} ->
        synchronicity = Module.concat([Comma, Synchronicity])

        unless apply(synchronicity, :configured?, []) do
          raise "Synchronicity provisioning is not configured"
        end

        :ok

      {:error, reason} ->
        raise "could not start comma_core for Synchronicity provisioning: #{inspect(reason)}"
    end
  end

  @doc "Run pending schemas and deterministic local seeds."
  @spec migrate() :: :ok
  def migrate do
    enabled = enabled_subsystems()

    if Enum.any?(enabled, &(&1 in [:salix, :comma_product, :bridge_for_teams])) do
      Module.concat([BillingCore, Release])
      |> apply(:migrate, [])
    end

    if enabled?(:alert_router, enabled) do
      migrate_alert_router_schema()
    end

    # Salix before the products: a product migration may read or fill a Salix
    # table (the manifest's salix-before-bridge/comma ordering constraints).
    if enabled?(:salix, enabled) do
      migrate_salix_schema()

      Module.concat([SalixAnalytics, Migrations])
      |> apply(:migrate, [])
    end

    if enabled?(:comma_product, enabled) do
      migrate_comma_schema()
      sync_billing_catalog(provider_sync: false)
      finish_station_roster_offline(enabled)
    end

    if enabled?(:bridge_for_teams, enabled) do
      Module.concat([BridgeForTeams, Release])
      |> apply(:migrate, [])
    end

    :ok
  end

  @doc "Return the deterministic candidate release plan."
  def plan do
    case Comma.ReleasePlan.plan() do
      {:ok, plan} -> plan
      {:error, reason} -> raise "release plan rejected: #{inspect(reason)}"
    end
  end

  @doc "Return the candidate release plan as one JSON envelope."
  def plan_json, do: apply(Jason, :encode!, [plan()])

  @doc "Execute only the ids authorized by the persisted candidate plan."
  def execute_plan_stage(stage, manifest_digest, allowed_ids)
      when is_binary(stage) and is_binary(manifest_digest) and is_list(allowed_ids) do
    execute_plan_stage(stage, manifest_digest, allowed_ids, [])
  end

  @doc false
  def execute_plan_stage(stage, manifest_digest, allowed_ids, opts)
      when is_binary(stage) and is_binary(manifest_digest) and is_list(allowed_ids) do
    plan_fun = Keyword.get(opts, :plan, &plan/0)
    current = plan_fun.()

    if current.manifestDigest != manifest_digest do
      raise "release manifest digest drift"
    end

    # TLA: tla/salix/SalixLegacyMigrationRelease.tla::RejectStageExecution.
    if field(current, :requiredMode) == "blocked_legacy" do
      raise "release plan mode #{field(current, :requiredMode)} forbids stage execution"
    end

    ensure_stage_authorized!(current, stage, allowed_ids)
    ensure_online_steps_converged!(current, stage)

    pending =
      stage_pending_ids(current, stage)
      |> Enum.map(&field(&1, :id))

    # Drift guard. Every pending step must be authorized, in plan order: the
    # authorized ids that are still pending must equal `pending` exactly. An
    # authorized id that is NO LONGER pending was already applied on a prior
    # attempt — the migration ledger (schema_migrations) is the durable
    # completion record — so it is adopted as an idempotent no-op instead of
    # raising drift. This closes the lost-completion / Job-GC recovery wedge
    # without a controller-side adoption protocol: a re-launched exclusive step
    # re-runs harmlessly (Ecto `:already_up`; `TenantApiKeyCutover.run/0` is a
    # marker no-op). The manifest digest is verified above, so every id is a
    # real manifest step, and the executor still rejects ids invalid for the
    # stage. Order-sensitivity for pending work is preserved.
    authorized_pending = Enum.filter(allowed_ids, &(&1 in pending))
    if authorized_pending != pending, do: raise("authorized pending ids drift")

    adopted = allowed_ids -- pending

    if adopted != [] do
      require Logger

      Logger.info(
        "release stage #{stage}: adopting already-applied authorized steps #{inspect(adopted)}"
      )
    end

    result =
      case stage do
        "online" ->
          Keyword.get(opts, :online_executor, &execute_online_steps/1).(allowed_ids)

        "cutover" ->
          Keyword.get(opts, :cutover_executor, fn ids ->
            execute_cutover_steps(ids, manifest_digest: manifest_digest)
          end).(allowed_ids)

        "provider" ->
          Keyword.get(opts, :provider_executor, fn -> run_provider_sequence(allowed_ids) end).()

        _ ->
          raise "unknown release stage"
      end

    if stage in ["online", "cutover"] do
      remaining =
        plan_fun.().pendingSteps
        |> Enum.filter(&(field(&1, :id) in allowed_ids))
        |> Enum.map(&field(&1, :id))
        |> Enum.sort()

      if remaining != [],
        do: raise("authorized release steps did not converge: #{inspect(remaining)}")
    end

    result
  end

  @doc "Sync the shipped Comma billing catalog."
  @spec sync_billing_catalog(keyword()) :: [map()]
  def sync_billing_catalog(opts \\ []) do
    Application.load(:comma_core)

    catalog =
      Module.concat([Comma, Billing, PricingV1])
      |> apply(:catalog, [])

    case Keyword.get(opts, :provider_sync, true) do
      false -> sync_local_billing_catalog(catalog, opts)
      _ -> sync_billing_provider_catalog(catalog, opts)
    end
  end

  @doc """
  Explicitly converge the Comma billing catalog with its external payment provider.

  Keep this out of `migrate/0`: provider API failures must not block deterministic
  schema rollout.
  """
  @spec sync_billing_provider_catalog(map() | keyword()) :: [map()]
  def sync_billing_provider_catalog(catalog_or_opts \\ []) do
    {catalog, opts} =
      if is_map(catalog_or_opts) do
        {catalog_or_opts, []}
      else
        Application.load(:comma_core)

        catalog =
          Module.concat([Comma, Billing, PricingV1])
          |> apply(:catalog, [])

        {catalog, catalog_or_opts}
      end

    Module.concat([BillingStripe, Release])
    |> apply(:sync_catalog, [catalog, opts])
  end

  @spec sync_billing_provider_catalog(map(), keyword()) :: [map()]
  def sync_billing_provider_catalog(catalog, opts) when is_map(catalog) do
    Module.concat([BillingStripe, Release])
    |> apply(:sync_catalog, [catalog, opts])
  end

  @doc "Converge the nondefault Comma portal, or bootstrap it before the first live release."
  def sync_billing_portal(opts \\ []) do
    Application.load(:comma_core)
    catalog = Module.concat([Comma, Billing, PricingV1]) |> apply(:catalog, [])
    Module.concat([BillingStripe, Release]) |> apply(:sync_portal, [catalog, opts])
  end

  @doc "Converge the Teams quarterly price and its local mapping through an explicit ops command."
  def sync_teams_billing(opts \\ []) do
    Module.concat([BillingStripe, Release]) |> apply(:sync_teams_catalog, [opts])
  end

  defp sync_local_billing_catalog(catalog, opts) do
    load_billing_commerce_apps()
    attrs = opts |> Keyword.delete(:provider_sync) |> Keyword.put_new(:provider_sync, :skipped)

    for repo <- billing_core_repos() do
      {:ok, {:ok, summary}, _started} =
        Module.concat([Ecto, Migrator])
        |> apply(:with_repo, [
          repo,
          fn started_repo ->
            Module.concat([BillingCommerce])
            |> apply(:sync_local_pricing_catalog, [
              catalog,
              Keyword.put(attrs, :repo, started_repo)
            ])
          end
        ])

      %{
        local: summary,
        provider: "stripe",
        provider_prices: [],
        provider_sync: :skipped,
        reason: :release_migration_local_only
      }
    end
  end

  defp billing_core_repos do
    SystemsRuntime.get_env(:billing_core, :ecto_repos, [])
  end

  defp migrate_comma_schema do
    Application.load(:comma_core)
    migrator = Module.concat([Ecto, Migrator])

    for repo <- SystemsRuntime.get_env(:comma_core, :ecto_repos, []) do
      {:ok, _, _} =
        apply(migrator, :with_repo, [
          repo,
          fn started_repo -> apply(migrator, :run, [started_repo, :up, [all: true]]) end
        ])
    end
  end

  # This one-shot path runs with no server up (Compose stops the stack for an
  # upgrade), so the station roster's move to Salix has no rollout window:
  # the last merge and the `complete` marker follow the schema at once.
  defp finish_station_roster_offline(enabled) do
    salix_repo = Module.concat([SalixStore, Repo])

    if enabled?(:salix, enabled) and
         salix_repo in SystemsRuntime.get_env(:salix_store, :ecto_repos, []) do
      stop_salix_store_without_repo!()
      {:ok, _} = Application.ensure_all_started(:salix_store)
      migrator = Module.concat([Ecto, Migrator])

      for repo <- SystemsRuntime.get_env(:comma_core, :ecto_repos, []) do
        {:ok, {:ok, _}, _} =
          apply(migrator, :with_repo, [
            repo,
            fn started ->
              apply(Module.concat([Comma, Stations, SalixCopy]), :finish, [started])
            end
          ])
      end
    end

    :ok
  end

  defp migrate_alert_router_schema do
    Application.load(:alert_router)
    migrator = Module.concat([Ecto, Migrator])

    for repo <- SystemsRuntime.get_env(:alert_router, :ecto_repos, []) do
      {:ok, _, _} =
        apply(migrator, :with_repo, [
          repo,
          fn started_repo -> apply(migrator, :run, [started_repo, :up, [all: true]]) end
        ])
    end
  end

  # Salix control-plane repo (docs/storage-search.md).
  # `:ecto_repos` is registered by runtime.exs only when `salix.database.url`
  # is configured, so nodes without the control database no-op here.
  defp migrate_salix_schema do
    Application.load(:salix_store)
    migrator = Module.concat([Ecto, Migrator])

    for repo <- SystemsRuntime.get_env(:salix_store, :ecto_repos, []) do
      {:ok, _, _} =
        apply(migrator, :with_repo, [
          repo,
          fn started_repo -> apply(migrator, :run, [started_repo, :up, [all: true]]) end
        ])
    end

    run_salix_cutover_for_dev_compose()
  end

  # `migrate/0` is the dev/compose/test one-shot path (docker-compose comma-migrate
  # and the release adapter tests). Production never calls it: the release
  # controller drives manifest-authorized steps through `execute_plan_stage/3`.
  # Dev/compose would otherwise leave control-plane markers absent or retained
  # nested participant state invisible to the flat-only runtime. Run these
  # cutovers here before the serving `comma` container starts. Normal production
  # and staging releases classify the published incompatible relocation as
  # `legacy` and reject it; crossing that boundary requires a separately audited
  # upgrade. This local path keeps dev/compose on the idempotent pre-serving
  # relocation contract.
  defp run_salix_cutover_for_dev_compose do
    cutovers =
      [
        Module.concat([SalixStore, TenantApiKeyCutover]),
        Module.concat([SalixStore, ProviderCredentialsCutover]),
        Module.concat([SalixStore, TenantConfigsCutover]),
        Module.concat([SalixStore, SchedulesCutover]),
        Module.concat([SalixStore, OAuthAppsCutover])
      ]
      |> Enum.filter(&Code.ensure_loaded?/1)

    if SystemsRuntime.get_env(:salix_store, :start_repo, false) and cutovers != [] do
      # `bin/comma eval` (docker-compose comma-migrate) does not start applications,
      # and the migrator's with_repo only starts/stops the repo. The cutovers
      # need the whole :salix_store app up — the S3 client's Finch pool and
      # storage config — exactly as the production release-migration files do
      # before calling run/0. Without this the eval crashes and the dev stack
      # never boots (worse than the uncertified state PR-A set out to fix).
      stop_salix_store_without_repo!()

      case Application.ensure_all_started(:salix_store) do
        {:ok, _started} -> :ok
        {:error, reason} -> raise "could not start salix_store for cutover: #{inspect(reason)}"
      end

      Enum.each(cutovers, fn cutover ->
        case apply(cutover, :run, []) do
          :ok -> :ok
          {:error, reason} -> raise "salix cutover #{inspect(cutover)} failed: #{inspect(reason)}"
        end
      end)

      participant_release = Module.concat([SalixIM, Release])

      apply(participant_release, :migrate_conversation_participant_states, [
        [confirm_no_writers: true]
      ])
    end
  end

  # A schema migration may start :salix_store while the migrator's with_repo
  # owns SalixStore.Repo. SalixStore.Application does not supervise that Repo,
  # and with_repo stops it once the migrations finish, so the application keeps
  # running without a Repo and `Application.ensure_all_started/1` is a no-op.
  # Stop it so whoever starts it next gets a supervised Repo.
  defp stop_salix_store_without_repo! do
    started? =
      Enum.any?(Application.started_applications(), fn {app, _, _} -> app == :salix_store end)

    if started? and is_nil(SystemsRuntime.Proc.whereis(Module.concat([SalixStore, Repo]))) do
      :ok = Application.stop(:salix_store)
    end
  end

  defp load_billing_commerce_apps do
    Application.load(:billing_core)
    Application.load(:billing_commerce)
  end

  defp enabled_subsystems do
    Module.concat([Comma]) |> apply(:enabled_subsystems, [])
  end

  defp enabled?(subsystem, enabled), do: subsystem in enabled

  defp execute_online_steps(ids) do
    execute_authorized_schema_steps(ids, allow_local_seed: true)
  end

  @doc false
  def execute_authorized_schema_steps(ids, opts \\ []) do
    allow_local_seed = Keyword.get(opts, :allow_local_seed, false)
    steps = Keyword.get(opts, :manifest, Comma.ReleaseManifestV2.manifest())["steps"]

    Enum.each(ids, fn
      "comma-local-seed" when allow_local_seed ->
        sync_billing_catalog(provider_sync: false)

      "alert-router-" <> version = id ->
        run_ecto_migration(AlertRouter.Repo, :alert_router, version, step_execution(steps, id))

      "comma-" <> version = id ->
        run_ecto_migration(Comma.Repo, :comma_core, version, step_execution(steps, id))

      "billing-" <> version = id ->
        run_ecto_migration(BillingCore.Repo, :billing_core, version, step_execution(steps, id))

      "bridge-" <> version = id ->
        run_ecto_migration(
          BridgeForTeams.Repo,
          :bridge_for_teams_core,
          version,
          step_execution(steps, id)
        )

      "salix-" <> version = id ->
        run_ecto_migration(SalixStore.Repo, :salix_store, version, step_execution(steps, id))

      "analytics-" <> _ ->
        :ok

      id ->
        raise "unsupported schema release step: #{id}"
    end)

    analytics =
      for "analytics-" <> version <- ids,
          do: String.to_integer(version)

    if analytics != [] do
      clickhouse_opts = SystemsRuntime.get_env(:comma, :release_clickhouse_opts, [])

      case apply(SalixAnalytics.Migrations, :migrate_versions, [analytics, clickhouse_opts]) do
        {:ok, _} -> :ok
        {:error, reason} -> raise "analytics migration failed: #{inspect(reason)}"
      end
    end

    :ok
  end

  @doc false
  def execute_cutover_steps(ids, opts \\ []) do
    schema_ids =
      Enum.filter(ids, fn id ->
        Regex.match?(~r/^(alert-router|comma|billing|bridge|salix|analytics)-\d+$/, id)
      end)

    unknown = ids -- schema_ids
    if unknown != [], do: raise("unsupported cutover release steps: #{inspect(unknown)}")

    schema_runner = Keyword.get(opts, :schema_runner, &execute_authorized_schema_steps/1)
    schema_runner.(schema_ids)
    :ok
  end

  defp run_ecto_migration(repo, app, version_text, step) do
    version = String.to_integer(version_text)
    source = SystemsRuntime.get_env(:comma, :release_ecto_sources, %{}) |> Map.get(app, [])
    repo = Keyword.get(source, :repo, repo)

    # A migration authored in priv/release_migrations (exclusive cutover steps)
    # vs priv/repo/migrations (expand steps) is resolved by locating the version
    # file in whichever directory holds it — the manifest is the authority for
    # which steps exist, and the file's directory is discovered, not hardcoded
    # per version. A `:migration_dir` override (tests) still wins.
    path =
      case Keyword.fetch(source, :migration_dir) do
        {:ok, dir} -> resolve_migration_file(dir, app, version)
        :error -> resolve_migration_file(app, version)
      end

    modules = migration_modules(path)

    unless Enum.all?(modules, &Code.ensure_loaded?/1), do: Code.require_file(path)

    modules = Enum.filter(modules, &function_exported?(&1, :__migration__, 0))

    module =
      case modules do
        [module] -> module
        _ -> raise "migration file must define exactly one Ecto migration: #{path}"
      end

    migrator = Module.concat([Ecto, Migrator])

    {:ok, result, _started} =
      apply(migrator, :with_repo, [
        repo,
        fn started ->
          # The V2 manifest is the execution authority. Comma/Billing/BFT share
          # one physical ledger (salix_store keeps an isolated
          # salix_schema_migrations ledger), and phase-separated exclusive steps
          # can intentionally run below later expand versions. Ecto's global
          # numeric ordering cannot represent that contract; exact manifest IDs,
          # checksums, pending drift, and the declared repair/postcondition
          # contract provide the fail-closed authorization and diagnosis
          # boundary instead.
          with_step_repo(started, step, fn step_repo ->
            apply(migrator, :up, [
              started,
              version,
              module,
              [strict_version_order: false, dynamic_repo: step_repo]
            ])
          end)
        end
      ])

    if result not in [:ok, :already_up],
      do: raise("unexpected Ecto migration result: #{inspect(result)}")

    # A later step of another owner may write to Salix (a product's copy into
    # a Salix table) and starts :salix_store for its Repo.
    stop_salix_store_without_repo!()

    :ok
  end

  # Each manifest step runs on its own two-connection pool whose Postgres
  # session carries the step's execution facts, so the server enforces them
  # even when the release Pod dies:
  #
  #   * `statement_timeout` is `execution.timeoutSeconds`, the deadline of each
  #     statement in the step, Ecto's own DDL (run with client `:infinity`)
  #     and a migration's direct `repo().query!` calls included. The client
  #     pool deadline is a little longer, so the server cancel arrives as
  #     `query_canceled` and Postgrex never silently re-sends the statement on
  #     a new connection.
  #   * `client_connection_check_interval` ends a running statement soon after
  #     its client socket closes (Pod killed, Job deleted or past its deadline).
  #   * `lock_timeout` is `execution.lockBudgetSeconds` only for a
  #     transactional step. A non-transactional step is mostly `CREATE/DROP
  #     INDEX CONCURRENTLY`, which waits as lock waits for every older
  #     transaction to finish. A short lock budget would cancel the build on
  #     any ordinary long transaction and leave an invalid index, so such a
  #     step runs with `lock_timeout = 0` and only `statement_timeout` bounds it.
  #   * `application_name` is `comma-release:<step id>`, to find and cancel the
  #     step's backend in `pg_stat_activity`.
  #
  # Only test plans name steps that are not in the compiled manifest; those
  # keep the Repo default.
  @step_client_grace_ms 5_000
  @step_client_check_interval_ms 10_000

  defp step_execution(steps, step_id) do
    Enum.find_value(steps, fn
      %{"id" => ^step_id, "execution" => %{"timeoutSeconds" => _seconds} = execution} ->
        Map.put(execution, "id", step_id)

      _step ->
        nil
    end)
  end

  defp step_session_parameters(%{"id" => id, "timeoutSeconds" => seconds} = execution) do
    lock_timeout_ms =
      case execution do
        %{"transactional" => true, "lockBudgetSeconds" => budget} -> budget * 1_000
        _execution -> 0
      end

    # Postgres keeps at most 63 bytes (NAMEDATALEN - 1) of application_name.
    application_name = "comma-release:" <> id

    [
      application_name: binary_part(application_name, 0, min(byte_size(application_name), 63)),
      statement_timeout: Integer.to_string(seconds * 1_000),
      lock_timeout: Integer.to_string(lock_timeout_ms),
      client_connection_check_interval: Integer.to_string(@step_client_check_interval_ms)
    ]
  end

  defp with_step_repo(repo, nil, fun), do: fun.(apply(repo, :get_dynamic_repo, []))

  defp with_step_repo(repo, %{"timeoutSeconds" => seconds} = execution, fun) do
    parameters =
      Keyword.merge(
        Keyword.get(apply(repo, :config, []), :parameters, []),
        step_session_parameters(execution)
      )

    {:ok, step_repo} =
      apply(repo, :start_link, [
        [
          name: nil,
          pool: DBConnection.ConnectionPool,
          pool_size: 2,
          timeout: seconds * 1_000 + @step_client_grace_ms,
          parameters: parameters
        ]
      ])

    try do
      fun.(step_repo)
    after
      Supervisor.stop(step_repo)
    end
  end

  @doc false
  # Test hook: the authorized-step file path the real release entrypoint resolves
  # for `app`/`version` (including the `release_ecto_sources` override), or raises
  # exactly as production would. Mirrors run_ecto_migration's resolution without
  # running the migration.
  def authorized_migration_path(app, version) when is_atom(app) and is_integer(version) do
    source = SystemsRuntime.get_env(:comma, :release_ecto_sources, %{}) |> Map.get(app, [])

    case Keyword.fetch(source, :migration_dir) do
      {:ok, dir} -> resolve_migration_file(dir, app, version)
      :error -> resolve_migration_file(app, version)
    end
  end

  @doc false
  # Test hook for the `:migration_dir` override branch (async-safe: no global env).
  def authorized_migration_path(app, version, override_dir)
      when is_atom(app) and is_integer(version) and is_binary(override_dir),
      do: resolve_migration_file(override_dir, app, version)

  # Locate a migration's source file by version across the directories an app can
  # author them in. Expand steps live in priv/repo/migrations (or a
  # `:migration_dir` override redirecting that base); operational compatibility,
  # legacy, and exclusive steps live in priv/release_migrations. Both are searched
  # so a step resolves regardless of phase, and a `:migration_dir` override never
  # hides the app's release-migration directory. Version numbers are unique per app.
  defp resolve_migration_file(app, version) do
    app
    |> candidate_migration_dirs(nil)
    |> find_authorized_migration(app, version)
  end

  defp resolve_migration_file(dir, app, version) do
    app
    |> candidate_migration_dirs(dir)
    |> find_authorized_migration(app, version)
  end

  defp candidate_migration_dirs(app, override) do
    base = override || Application.app_dir(app, "priv/repo/migrations")
    Enum.uniq([base, Application.app_dir(app, "priv/release_migrations")])
  end

  defp find_authorized_migration(dirs, app, version) do
    dirs
    |> Enum.flat_map(&Path.wildcard(Path.join(&1, "#{version}_*.exs")))
    |> Enum.uniq()
    |> resolve_migration_match(app, version)
  end

  defp resolve_migration_match(paths, app, version) do
    case paths do
      [path] -> path
      [] -> raise "authorized migration file missing: #{app}/#{version}"
      paths -> raise "duplicate authorized migration files: #{inspect(paths)}"
    end
  end

  defp migration_modules(path) do
    {:ok, ast} = path |> File.read!() |> Code.string_to_quoted(file: path)

    {_ast, modules} =
      Macro.prewalk(ast, [], fn
        {:defmodule, _meta, [{:__aliases__, _alias_meta, parts}, _body]} = node, acc ->
          {node, [Module.concat(parts) | acc]}

        node, acc ->
          {node, acc}
      end)

    Enum.reverse(modules)
  end

  defp stage_pending_ids(current, "provider"),
    do: Enum.map(current.providerPendingIDs, &%{id: &1})

  defp stage_pending_ids(current, stage) when stage in ["online", "cutover"] do
    current.pendingSteps
    |> Enum.filter(&(stage_for_phase(field(&1, :phase)) == stage))
  end

  defp stage_pending_ids(_current, _stage), do: raise("unknown release stage")

  defp ensure_stage_authorized!(current, stage, allowed_ids)
       when stage in ["online", "cutover"] do
    stage_by_id =
      (Comma.ReleaseManifestV2.manifest()["steps"] ++ field(current, :pendingSteps))
      |> Map.new(fn step ->
        {field(step, :id), stage_for_phase(field(step, :phase))}
      end)

    unauthorized = Enum.reject(allowed_ids, &(Map.get(stage_by_id, &1) == stage))

    if unauthorized != [] do
      raise "authorized pending ids drift: #{inspect(unauthorized)} are not authorized for #{stage}"
    end
  end

  defp ensure_stage_authorized!(_current, _stage, _allowed_ids), do: :ok

  defp ensure_online_steps_converged!(current, "cutover") do
    pending =
      stage_pending_ids(current, "online")
      |> Enum.map(&field(&1, :id))

    if pending != [] do
      raise "cutover requires all online release steps to converge: #{inspect(pending)}"
    end
  end

  defp ensure_online_steps_converged!(_current, _stage), do: :ok

  defp stage_for_phase(phase) when phase in ["expand", "local_seed"], do: "online"
  defp stage_for_phase("exclusive"), do: "cutover"
  defp stage_for_phase("legacy"), do: "blocked_legacy"
  defp stage_for_phase("contract"), do: "deferred"
  defp stage_for_phase(phase), do: raise("unknown release step phase: #{inspect(phase)}")

  defp field(map, key), do: Map.get(map, key, Map.get(map, Atom.to_string(key)))

  defp run_provider_sequence(allowed_ids) do
    {:ok, _} = Application.ensure_all_started(:comma_core)

    if "comma-signup-credits" in allowed_ids do
      case apply(Module.concat([Comma, Billing, SignupCredits]), :converge, []) do
        :ok ->
          :ok

        {:error, reason} ->
          raise "Comma registration credits remain unresolved: #{inspect(reason)}"
      end
    end

    if "billing-provider" in allowed_ids, do: run_billing_provider_sequence()
  end

  defp run_billing_provider_sequence do
    require_provider = System.get_env("REQUIRE_PROVIDER", "false") == "true"

    sync_billing_provider_catalog(
      require_provider: require_provider,
      dry_run: true,
      max_attempts: 3
    )

    sync_billing_provider_catalog(require_provider: require_provider, max_attempts: 3)

    sync_billing_provider_catalog(
      require_provider: require_provider,
      dry_run: true,
      verify_local_mapping: true,
      max_attempts: 3
    )

    if require_provider do
      sync_billing_portal(dry_run: true, max_attempts: 3)
      sync_billing_portal(max_attempts: 3)
      sync_billing_portal(dry_run: true, verify: true, max_attempts: 3)
    end
  end
end
