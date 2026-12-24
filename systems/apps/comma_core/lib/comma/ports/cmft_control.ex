defmodule Comma.Ports.CmftControl do
  @moduledoc """
  Narrow runtime port from `comma_core` / `comma_web` to `BridgeForTeams.Cmft`.

  Uses local-first bounded dispatch through `Comma.TaskSupervisor` (matching
  `Comma.Ports.CftBridge.Erpc`) when `BridgeForTeams.Repo` is running on the
  current node, falling back to ETS-cached peer discovery + bounded `:erpc.call/5`
  to a visible peer node running `:bridge_for_teams_core`. Keeps zero compile-time
  dependency on `bridge_for_teams_*`.

  Hot-path isolation (`resolve_cmft_project/1`):
  - Backed by ETS (`Comma.Ports.CmftControl.Cache`, zero `:persistent_term.put`
    global GC) and kept immediately coherent across cluster nodes via
    `SalixStore.Stations.Events.cmft_mode_topic/0`.
  - Pure-Comma deployments (no local or peer `BridgeForTeams.Repo`) return
    `{:ok, :cloud}` with zero DB/RPC traffic.
  - On BFT refresh/RPC failure, **only** groups in `:last_known_cmft_groups`
    fail closed (`{:error, :cft_unavailable}`); all other groups (including all
    Comma personal workspaces and cloud CFT Swarms) continue on `:cloud` with
    zero blast radius.
  """

  alias Comma.Ports.CmftControl.Cache

  @target_mod :"Elixir.BridgeForTeams.Cmft"
  @bft_repo :"Elixir.BridgeForTeams.Repo"
  @default_timeout 15_000
  @default_hot_path_timeout_ms 300
  @default_refresh_rpc_timeout_ms 5_000
  @probe_timeout 1_500
  @default_cache_ttl_ms 5_000
  @peer_cache_ttl_ms 5_000

  # ── Projects & Sandboxes ───────────────────────────────────────────────

  def list_projects(opts \\ []), do: rpc(:list_projects, [opts])

  def get_project_status(project_ref, opts \\ []),
    do: rpc(:get_project_status, [project_ref, opts])

  def eligible_station_ids(project_id, opts \\ []),
    do: rpc(:eligible_station_ids, [project_id, opts])

  def set_execution_mode(project_ref, mode, opts \\ []) do
    result = rpc(:set_execution_mode, [project_ref, mode, opts])

    case result do
      {:ok, %{"salix_group_id" => group_id, "execution_mode" => updated_mode}}
      when is_binary(group_id) and updated_mode in ["cloud", "cmft"] ->
        Cache.apply_mode_change(group_id, updated_mode)

      _ ->
        :ok
    end

    result
  end

  def create_sandbox(project_ref, attrs \\ %{}), do: rpc(:create_sandbox, [project_ref, attrs])
  def start_sandbox(sandbox_id, opts \\ []), do: rpc(:start_sandbox, [sandbox_id, opts])
  def stop_sandbox(sandbox_id), do: rpc(:stop_sandbox, [sandbox_id])
  def restart_sandbox(sandbox_id, opts \\ []), do: rpc(:restart_sandbox, [sandbox_id, opts])
  def sync_sandbox(sandbox_id), do: rpc(:sync_sandbox, [sandbox_id])
  def delete_sandbox(sandbox_id), do: rpc(:delete_sandbox, [sandbox_id])

  # ── Subscription Pools & Accounts ──────────────────────────────────────

  def list_pools(opts \\ []), do: rpc(:list_pools, [opts])
  def create_pool(attrs), do: rpc(:create_pool, [attrs])
  def update_pool(pool_id, attrs), do: rpc(:update_pool, [pool_id, attrs])
  def delete_pool(pool_id), do: rpc(:delete_pool, [pool_id])
  def add_account(pool_id, attrs), do: rpc(:add_account, [pool_id, attrs])
  def update_account(account_id, attrs), do: rpc(:update_account, [account_id, attrs])
  def delete_account(account_id), do: rpc(:delete_account, [account_id])
  def assign_account(account_id, sandbox_id), do: rpc(:assign_account, [account_id, sandbox_id])
  def refresh_account(account_id), do: rpc(:refresh_account, [account_id])

  # ── Enrollment & Station Lifecycle ─────────────────────────────────────

  def consume_enroll_token(tenant_id, group_id, token_id, secret),
    do: rpc(:consume_enroll_token, [tenant_id, group_id, token_id, secret])

  def validate_enroll_token_v2(tenant_id, group_id, token_id, secret, station_id),
    do: rpc(:validate_enroll_token_v2, [tenant_id, group_id, token_id, secret, station_id])

  def register_managed_station(sandbox_id, station_id),
    do: rpc(:register_managed_station, [sandbox_id, station_id])

  def register_managed_station_with_rollback(sandbox_id, station_id),
    do: rpc(:register_managed_station_with_rollback, [sandbox_id, station_id])

  @doc """
  Read-only capability check: verifies the target BFT node supports atomic
  generation-stamped snapshot registration (`/4`) and read-only pre-admit token
  validation (`validate_enroll_token_v2/5`) before entering CMFT enrollment.
  """
  def snapshot_registration_supported? do
    mod = target_mod()

    cond do
      local_ready?() ->
        Code.ensure_loaded?(mod) and
          function_exported?(mod, :register_managed_station_with_rollback, 4) and
          function_exported?(mod, :validate_enroll_token_v2, 5)

      peer = cached_bft_node() ->
        remote_exported?(peer, mod, :register_managed_station_with_rollback, 4) and
          remote_exported?(peer, mod, :validate_enroll_token_v2, 5)

      true ->
        false
    end
  end

  @doc false
  def remote_exported?(peer, mod, fun, arity)
      when is_atom(peer) and is_atom(mod) and is_atom(fun) and is_integer(arity) do
    :erpc.call(peer, Code, :ensure_loaded?, [mod], @probe_timeout) == true and
      :erpc.call(peer, Kernel, :function_exported?, [mod, fun, arity], @probe_timeout) == true
  rescue
    _ -> false
  catch
    _, _ -> false
  end

  @doc """
  Pre-consume readiness check for CMFT enrollment: verifies atomic generation-
  stamped registration support AND ensures no `"deleting"` sandbox currently
  holds `station_id` (preventing single-use invite burn on unique key conflict).
  """
  def cmft_registration_ready?(station_id) when is_binary(station_id) do
    if not snapshot_registration_supported?() do
      {:error, :bft_subsystem_unavailable}
    else
      mod = target_mod()

      deleting_check =
        cond do
          local_ready?(:station_deletion_in_progress?, 1) ->
            rpc(:station_deletion_in_progress?, [station_id])

          local_ready?() ->
            false

          peer = cached_bft_node() ->
            if remote_exported?(peer, mod, :station_deletion_in_progress?, 1),
              do: rpc(:station_deletion_in_progress?, [station_id]),
              else: false

          true ->
            {:error, :bft_subsystem_unavailable}
        end

      case deleting_check do
        true -> {:error, :station_deletion_in_progress}
        false -> :ok
        {:error, reason} -> {:error, reason}
        _ -> {:error, :bft_subsystem_unavailable}
      end
    end
  end

  def register_managed_station_with_rollback(sandbox_id, station_id, enrolled_at_us, opts \\ []),
    do:
      rpc(:register_managed_station_with_rollback, [
        sandbox_id,
        station_id,
        enrolled_at_us,
        opts
      ])

  def restore_managed_station(snapshot),
    do: rpc(:restore_managed_station, [snapshot])

  def rollback_managed_station_enrollment(sandbox_id, station_id, enrolled_at_us),
    do: rpc(:rollback_managed_station_enrollment, [sandbox_id, station_id, enrolled_at_us])

  def confirm_managed_station_enrollment(sandbox_id, station_id, enrolled_at_us),
    do: rpc(:confirm_managed_station_enrollment, [sandbox_id, station_id, enrolled_at_us])

  def unregister_managed_station(station_id),
    do: rpc(:unregister_managed_station, [station_id])

  @doc """
  Read-only pre-consume readiness check for ordinary station enrollment:
  verifies that BFT is reachable and either exports rollback-safe
  `unregister_managed_station_with_rollback/1` OR confirms `station_id` is not
  currently managed (so no BFT binding can be irreversibly lost on a rolling-
  upgrade older BFT node if downstream S3 connector minting fails).
  """
  def standard_unregister_supported?(station_id) when is_binary(station_id) do
    mod = target_mod()

    cond do
      local_ready?(:unregister_managed_station_with_rollback, 1) ->
        :ok

      local_ready?() ->
        if function_exported?(mod, :is_managed_station?, 1) do
          case rpc(:is_managed_station?, [station_id]) do
            false -> :ok
            _ -> {:error, :bft_subsystem_unavailable}
          end
        else
          # Narrow unit-test stub exporting only unregister_managed_station/1.
          if mod != @target_mod and function_exported?(mod, :unregister_managed_station, 1),
            do: :ok,
            else: {:error, :bft_subsystem_unavailable}
        end

      peer = cached_bft_node() ->
        cond do
          remote_exported?(peer, mod, :unregister_managed_station_with_rollback, 1) ->
            :ok

          remote_exported?(peer, mod, :is_managed_station?, 1) ->
            case rpc(:is_managed_station?, [station_id]) do
              false -> :ok
              _ -> {:error, :bft_subsystem_unavailable}
            end

          true ->
            {:error, :bft_subsystem_unavailable}
        end

      true ->
        {:error, :bft_subsystem_unavailable}
    end
  end

  def unregister_managed_station_with_rollback(
        station_id,
        target_enrolled_at_us \\ nil,
        opts \\ []
      ) do
    mod = target_mod()

    cond do
      opts != [] and local_ready?(:unregister_managed_station_with_rollback, 3) ->
        rpc(:unregister_managed_station_with_rollback, [station_id, target_enrolled_at_us, opts])

      not is_nil(target_enrolled_at_us) and
          local_ready?(:unregister_managed_station_with_rollback, 2) ->
        rpc(:unregister_managed_station_with_rollback, [station_id, target_enrolled_at_us])

      local_ready?(:unregister_managed_station_with_rollback, 1) ->
        rpc(:unregister_managed_station_with_rollback, [station_id])

      local_ready?() ->
        cond do
          function_exported?(mod, :is_managed_station?, 1) ->
            case rpc(:is_managed_station?, [station_id]) do
              false -> {:ok, nil}
              _ -> {:error, :bft_subsystem_unavailable}
            end

          mod != @target_mod and function_exported?(mod, :unregister_managed_station, 1) ->
            case rpc(:unregister_managed_station, [station_id]) do
              :ok -> {:ok, nil}
              other -> other
            end

          true ->
            {:error, :bft_subsystem_unavailable}
        end

      peer = cached_bft_node() ->
        cond do
          opts != [] and
              remote_exported?(peer, mod, :unregister_managed_station_with_rollback, 3) ->
            rpc(:unregister_managed_station_with_rollback, [
              station_id,
              target_enrolled_at_us,
              opts
            ])

          not is_nil(target_enrolled_at_us) and
              remote_exported?(peer, mod, :unregister_managed_station_with_rollback, 2) ->
            rpc(:unregister_managed_station_with_rollback, [station_id, target_enrolled_at_us])

          remote_exported?(peer, mod, :unregister_managed_station_with_rollback, 1) ->
            rpc(:unregister_managed_station_with_rollback, [station_id])

          remote_exported?(peer, mod, :is_managed_station?, 1) ->
            case rpc(:is_managed_station?, [station_id]) do
              false -> {:ok, nil}
              _ -> {:error, :bft_subsystem_unavailable}
            end

          true ->
            {:error, :bft_subsystem_unavailable}
        end

      true ->
        {:error, :bft_subsystem_unavailable}
    end
  end

  def rollback_standard_unregister(station_id, target_enrolled_at_us \\ nil, opts \\ []) do
    mod = target_mod()

    cond do
      opts != [] and local_ready?(:rollback_standard_unregister, 3) ->
        rpc(:rollback_standard_unregister, [station_id, target_enrolled_at_us, opts])

      local_ready?() ->
        rpc(:rollback_standard_unregister, [station_id, target_enrolled_at_us])

      peer = cached_bft_node() ->
        if opts != [] and remote_exported?(peer, mod, :rollback_standard_unregister, 3) do
          rpc(:rollback_standard_unregister, [station_id, target_enrolled_at_us, opts])
        else
          rpc(:rollback_standard_unregister, [station_id, target_enrolled_at_us])
        end

      true ->
        {:error, :bft_subsystem_unavailable}
    end
  end

  def confirm_standard_unregister(station_id, target_enrolled_at_us \\ nil),
    do: rpc(:confirm_standard_unregister, [station_id, target_enrolled_at_us])

  def verify_managed_station(station_id, expected_enrolled_at_us \\ nil, opts \\ []),
    do: rpc(:verify_managed_station, [station_id, expected_enrolled_at_us, opts])

  def claim_legacy_station_binding(sandbox_id, expected_station_id, expected_enrolled_at_us),
    do:
      rpc(:claim_legacy_station_binding, [
        sandbox_id,
        expected_station_id,
        expected_enrolled_at_us
      ])

  def release_legacy_station_binding(sandbox_id, expected_station_id),
    do: rpc(:release_legacy_station_binding, [sandbox_id, expected_station_id])

  @backfill_rpc_timeout 30_000

  def backfill_bft_release_page(position \\ nil, opts \\ []),
    do: rpc(:backfill_bft_release_page, [position, opts], @backfill_rpc_timeout)

  def backfill_non_team_group_markers_page(after_id \\ nil, opts \\ []),
    do: rpc(:backfill_non_team_group_markers_page, [after_id, opts], @backfill_rpc_timeout)

  def backfill_bound_station_generations_page(after_id \\ nil, opts \\ []),
    do: rpc(:backfill_bound_station_generations_page, [after_id, opts], @backfill_rpc_timeout)

  def unregister_managed_station(station_id, expected_enrolled_at_us),
    do: rpc(:unregister_managed_station, [station_id, expected_enrolled_at_us])

  def unregister_managed_station_outside_group(station_id, group_id),
    do: rpc(:unregister_managed_station_outside_group, [station_id, group_id])

  def is_managed_station?(station_id) do
    case rpc(:is_managed_station?, [station_id]) do
      true -> true
      _ -> false
    end
  end

  # ── Monoid v3 Primitives ───────────────────────────────────────────────

  def managed_profiles_frame(station_id, expected_enrolled_at_us \\ nil) do
    result =
      if is_integer(expected_enrolled_at_us) do
        rpc_with_generation_arity(
          :managed_profiles_frame,
          [station_id, expected_enrolled_at_us],
          [station_id]
        )
      else
        rpc(:managed_profiles_frame, [station_id])
      end

    case result do
      {:ok, frame} -> {:ok, frame}
      _ -> :not_managed
    end
  end

  def record_managed_profiles_status(station_id, payload, expected_enrolled_at_us \\ nil) do
    if is_integer(expected_enrolled_at_us) do
      rpc_with_generation_arity(
        :record_managed_profiles_status,
        [station_id, payload, expected_enrolled_at_us],
        [station_id, payload]
      )
    else
      rpc(:record_managed_profiles_status, [station_id, payload])
    end
  end

  def managed_mcp_servers_frame(station_id, origin \\ nil, expected_enrolled_at_us \\ nil) do
    result =
      if is_integer(expected_enrolled_at_us) do
        rpc_with_generation_arity(
          :managed_mcp_servers_frame,
          [station_id, origin, expected_enrolled_at_us],
          [station_id, origin]
        )
      else
        rpc(:managed_mcp_servers_frame, [station_id, origin])
      end

    case result do
      {:ok, frame} -> {:ok, frame}
      _ -> :not_managed
    end
  end

  defp rpc_with_generation_arity(fun, gen_args, legacy_args) do
    mod = target_mod()
    gen_arity = length(gen_args)
    legacy_arity = length(legacy_args)

    cond do
      local_ready?(fun, gen_arity) ->
        rpc(fun, gen_args)

      local_ready?(fun, legacy_arity) and mod != @target_mod ->
        rpc(fun, legacy_args)

      peer = cached_bft_node() ->
        if remote_exported?(peer, mod, fun, gen_arity) do
          rpc(fun, gen_args)
        else
          {:error, :bft_subsystem_unavailable}
        end

      true ->
        {:error, :bft_subsystem_unavailable}
    end
  end

  def station_mcp_context(station_id, expected_enrolled_at_us \\ nil) do
    if is_integer(expected_enrolled_at_us) do
      rpc_with_generation_arity(
        :station_mcp_context,
        [station_id, expected_enrolled_at_us],
        [station_id]
      )
    else
      rpc(:station_mcp_context, [station_id])
    end
  end

  @doc """
  Resolves whether `salix_group_id` belongs to an active CFT Project in `"cmft"`
  mode.

  - Zero per-message PG queries for non-CMFT groups (ETS lookup).
  - Zero blast radius on BFT failure: only groups previously known to be in
    `"cmft"` mode fail closed with `{:error, :cft_unavailable}`; all other
    groups (including Comma personal workspaces) continue on `{:ok, :cloud}`.
  """
  def resolve_cmft_project(salix_group_id) when is_binary(salix_group_id) do
    if not bft_present?() do
      if Cache.last_known_member?(salix_group_id),
        do: {:error, :cft_unavailable},
        else: {:ok, :cloud}
    else
      case cached_cmft_group_ids() do
        {:ok, group_set} ->
          if MapSet.member?(group_set, salix_group_id) do
            do_resolve_cmft_project(salix_group_id)
          else
            {:ok, :cloud}
          end

        {:error, _reason} ->
          # Zero blast radius: only fail closed for groups known to be in cmft mode.
          if Cache.last_known_member?(salix_group_id),
            do: {:error, :cft_unavailable},
            else: {:ok, :cloud}
      end
    end
  end

  def resolve_cmft_project(_), do: {:ok, :cloud}

  @doc """
  Whether an agent of `role` in `salix_group_id` ran on the group's CMFT
  machine when this node last knew, from its ETS cache alone (no database or
  RPC): the group in `"cmft"` mode and, in a `workers_only` workspace, not
  the Router. Unknown answers false. A hint for work that only prepares a
  cloud round, never a routing decision (`resolve_cmft_project/1` decides).
  """
  def runs_on_cmft_cached?(salix_group_id, role) when is_binary(salix_group_id) do
    member? =
      case Cache.get_groups(SystemsClock.monotonic_time(:millisecond)) do
        {:hit, group_set} -> MapSet.member?(group_set, salix_group_id)
        :miss -> Cache.last_known_member?(salix_group_id)
      end

    member? and
      case Cache.workspace_mode(salix_group_id) do
        {:ok, "workers_only"} -> role != "router"
        {:ok, _full} -> true
        :miss -> false
      end
  end

  def runs_on_cmft_cached?(_group_id, _role), do: false

  @doc """
  Whether `salix_group_id` has a bound Monoid workspace when this node last
  knew, from its ETS cache alone (no database or RPC): the group in `"cmft"`
  mode with a non-empty cached `cmft_workspace_mode` (the schema constraint
  keeps `cmft_workspace_device_id` and `cmft_workspace_mode` populated
  together). Unknown answers false. A hint for cloud round configuration,
  never a routing decision (`resolve_cmft_project/1` decides).
  """
  def cmft_workspace_cached?(salix_group_id)
      when is_binary(salix_group_id) and salix_group_id != "" do
    member? =
      case Cache.get_groups(SystemsClock.monotonic_time(:millisecond)) do
        {:hit, group_set} -> MapSet.member?(group_set, salix_group_id)
        :miss -> Cache.last_known_member?(salix_group_id)
      end

    member? and
      case Cache.workspace_mode(salix_group_id) do
        {:ok, mode} when is_binary(mode) and mode != "" -> true
        _ -> false
      end
  end

  def cmft_workspace_cached?(_group_id), do: false

  def invalidate_cmft_group_cache do
    Cache.invalidate()
  end

  def record_channel_thread(thread_key, project_id, salix_group_id, attrs),
    do: rpc(:record_channel_thread, [thread_key, project_id, salix_group_id, attrs])

  def authorize_channel_outbound(station_id, thread_key, expected_enrolled_at_us \\ nil) do
    if is_integer(expected_enrolled_at_us) do
      rpc_with_generation_arity(
        :authorize_channel_outbound,
        [station_id, thread_key, expected_enrolled_at_us],
        [station_id, thread_key]
      )
    else
      rpc(:authorize_channel_outbound, [station_id, thread_key])
    end
  end

  # ── CMFT v2: workspace binding, affinity, usage ────────────────────────

  def project_mcp_context(project_id, device_id),
    do: rpc(:project_mcp_context, [project_id, device_id])

  @doc "See `BridgeForTeams.Cmft.claim_request_thread/4`."
  def claim_request_thread(thread_key, project_id, salix_group_id, attrs),
    do: rpc(:claim_request_thread, [thread_key, project_id, salix_group_id, attrs])

  @doc "See `BridgeForTeams.Cmft.swarm_request_binding/2`."
  def swarm_request_binding(project_id, thread_key),
    do: rpc(:swarm_request_binding, [project_id, thread_key])

  def thread_affinity(thread_key, project_id),
    do: rpc(:thread_affinity, [thread_key, project_id])

  @doc "See `BridgeForTeams.Cmft.channel_thread_source/2`."
  def channel_thread_source(thread_key, project_id),
    do: rpc(:channel_thread_source, [thread_key, project_id])

  def bind_workspace(project_ref, device_id, mode),
    do: rpc(:bind_workspace, [project_ref, device_id, mode])

  def set_workspace_mode(project_ref, mode), do: rpc(:set_workspace_mode, [project_ref, mode])

  def unbind_workspace(project_ref), do: rpc(:unbind_workspace, [project_ref])

  def record_turn_usage(project_id, reported_by, attrs),
    do: rpc(:record_turn_usage, [project_id, reported_by, attrs])

  def usage_summary(project_id, since), do: rpc(:usage_summary, [project_id, since])

  # ── Cache Helpers ──────────────────────────────────────────────────────

  defp do_resolve_cmft_project(salix_group_id) do
    rpc_timeout =
      SystemsRuntime.get_env(:comma_core, :cmft_control_rpc_timeout_ms, @default_timeout)

    timeout =
      if rpc_timeout <= 0,
        do: 0,
        else: min(rpc_timeout, max(hot_path_timeout_ms(), 2_000))

    case rpc(:resolve_cmft_project, [salix_group_id], timeout) do
      {:ok, {:cmft, ctx}} ->
        Cache.note_workspace_mode(salix_group_id, ctx[:cmft_workspace_mode])
        {:ok, {:cmft, ctx}}

      {:ok, :cloud} ->
        {:ok, :cloud}

      {:error, _} ->
        {:error, :cft_unavailable}

      _ ->
        {:error, :cft_unavailable}
    end
  end

  defp cached_cmft_group_ids do
    ttl = SystemsRuntime.get_env(:comma_core, :cmft_group_cache_ttl_ms, @default_cache_ttl_ms)
    now = SystemsClock.monotonic_time(:millisecond)

    case if(ttl > 0, do: Cache.get_groups(now), else: :miss) do
      {:hit, group_set} ->
        {:ok, group_set}

      :miss ->
        hot_timeout = hot_path_timeout_ms()

        fetch_fn = fn ->
          case SystemsRuntime.get_env(:comma_core, :cmft_active_groups_fetcher) do
            fun when is_function(fun, 0) ->
              fun.()

            _ ->
              refresh_timeout =
                SystemsRuntime.get_env(
                  :comma_core,
                  :cmft_refresh_rpc_timeout_ms,
                  @default_refresh_rpc_timeout_ms
                )

              rpc(:active_cmft_group_ids, [], refresh_timeout)
          end
        end

        Cache.ensure_fresh(fetch_fn, ttl, hot_timeout)
    end
  end

  defp hot_path_timeout_ms do
    hot =
      SystemsRuntime.get_env(
        :comma_core,
        :cmft_hot_path_rpc_timeout_ms,
        @default_hot_path_timeout_ms
      )

    rpc_timeout =
      SystemsRuntime.get_env(:comma_core, :cmft_control_rpc_timeout_ms, @default_timeout)

    min(max(hot, 0), max(rpc_timeout, 0))
  end

  @doc false
  def bft_present? do
    local_ready?() or cached_bft_node() != nil
  end

  # ── Bounded Transport (aligned with Comma.Ports.CftBridge.Erpc) ────────

  defp rpc(fun, args) do
    total_timeout =
      SystemsRuntime.get_env(:comma_core, :cmft_control_rpc_timeout_ms, @default_timeout)

    rpc(fun, args, total_timeout)
  end

  defp rpc(fun, args, total_timeout) do
    deadline_ms = SystemsClock.monotonic_time(:millisecond) + max(total_timeout, 0)

    cond do
      local_ready?(fun, length(args)) ->
        call_local(fun, args, deadline_ms)

      peer = cached_bft_node(deadline_ms) ->
        call_peer(peer, fun, args, deadline_ms)

      true ->
        {:error, :bft_subsystem_unavailable}
    end
  end

  defp local_ready? do
    Code.ensure_loaded?(target_mod()) and SystemsRuntime.Proc.whereis(bft_repo()) != nil
  end

  defp local_ready?(fun, arity) do
    local_ready?() and function_exported?(target_mod(), fun, arity)
  end

  defp call_local(fun, args, deadline_ms) do
    remaining = deadline_ms - SystemsClock.monotonic_time(:millisecond)

    if remaining <= 0 do
      {:error, :bft_subsystem_unavailable}
    else
      case SystemsRuntime.Proc.whereis(Comma.TaskSupervisor) do
        pid when is_pid(pid) ->
          task =
            SystemsRuntime.TaskSupervisor.async_nolink(Comma.TaskSupervisor, fn ->
              apply(target_mod(), fun, args)
            end)

          case SystemsClock.yield(task, remaining) || Task.shutdown(task, :brutal_kill) do
            {:ok, result} -> result
            _ -> {:error, :bft_subsystem_unavailable}
          end

        _ ->
          {:error, :bft_subsystem_unavailable}
      end
    end
  rescue
    _ -> {:error, :bft_subsystem_unavailable}
  catch
    _, _ -> {:error, :bft_subsystem_unavailable}
  end

  defp cached_bft_node(deadline_ms \\ nil) do
    now = SystemsClock.monotonic_time(:millisecond)

    case Cache.get_peer(now) do
      {:hit, peer} ->
        peer

      :miss ->
        peer = pick_bft_node(deadline_ms || now + @probe_timeout)
        Cache.put_peer(now + @peer_cache_ttl_ms, peer)
        peer
    end
  end

  defp pick_bft_node(deadline_ms) do
    Enum.reduce_while(Node.list(:visible), nil, fn node, nil ->
      remaining = deadline_ms - SystemsClock.monotonic_time(:millisecond)

      if remaining <= 0 do
        {:halt, nil}
      else
        probe_ms = min(@probe_timeout, remaining)

        present? =
          try do
            :erpc.call(node, Process, :whereis, [bft_repo()], probe_ms) != nil
          rescue
            _ -> false
          catch
            _, _ -> false
          end

        if present?, do: {:halt, node}, else: {:cont, nil}
      end
    end)
  end

  defp call_peer(node, fun, args, deadline_ms) do
    remaining = deadline_ms - SystemsClock.monotonic_time(:millisecond)

    if remaining <= 0 do
      {:error, :bft_subsystem_unavailable}
    else
      try do
        :erpc.call(node, target_mod(), fun, args, remaining)
      rescue
        _ ->
          Cache.invalidate_peer()
          {:error, :bft_subsystem_unavailable}
      catch
        _, _ ->
          Cache.invalidate_peer()
          {:error, :bft_subsystem_unavailable}
      end
    end
  end

  defp target_mod do
    SystemsRuntime.get_env(:comma_core, :cmft_control_target_mod, @target_mod)
  end

  defp bft_repo do
    SystemsRuntime.get_env(:comma_core, :cmft_control_bft_repo, @bft_repo)
  end
end
