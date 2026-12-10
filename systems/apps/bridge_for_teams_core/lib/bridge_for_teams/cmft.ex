defmodule BridgeForTeams.Cmft do
  @moduledoc """
  CMFT (Comma Machine for Teams) domain controller on real CFT
  (`BridgeForTeams.Schema.Organization` → `BridgeForTeams.Schema.Project` Swarm).

  Owns:
  - Per-Project `execution_mode` (`"cloud"` | `"cmft"`) and `mcp_revision`
  - L4ES sandbox lifecycle (`cmft_sandboxes`) via real `SalixWeb.L4ES` and
    single-use enroll tokens (`cmft_enroll_tokens`)
  - Single-source-of-truth `eligible_station_ids/2`
  - Monoid v3 `managed_profiles` (delegated to `BridgeForTeams.Cmft.Subscriptions`
    → `SalixAgent.CmftProfiles` → `SalixAgent.SubscriptionStore`)
  - Monoid v3 `managed_mcp_servers` frame & `station_mcp_context/1`
  - Monoid v3 `channel_inbound` / `channel_outbound` thread mapping & authorization
  - CMFT v2 bound existing Monoid workspace (`cmft_workspace_device_id`,
    `cmft_workspace_mode`), thread session affinity (`last_station_id`) and raw
    turn usage counts (`cmft_turn_usages`)
  """

  import Ecto.Query
  require Logger

  alias BridgeForTeams.Cmft.{L4ESClient, Subscriptions}
  alias BridgeForTeams.Repo

  alias BridgeForTeams.Schema.{
    Agent,
    CmftChannelThread,
    CmftEnrollToken,
    CmftSandbox,
    CmftTurnUsage,
    Organization,
    Project
  }

  alias SalixStore.Stations.Events

  @default_size "standard"
  @enroll_ttl_seconds 3600
  @default_limit 50
  @max_limit 100
  @presence_mod :"Elixir.CommaWeb.StationPresence"
  @rpc_timeout 5_000
  @probe_timeout 1_500
  @workspace_modes ["workers_only", "full"]
  @usage_roles ["router", "worker"]

  # ── Subscription Pool Delegates ────────────────────────────────────────

  defdelegate list_pools(opts \\ []), to: Subscriptions
  defdelegate create_pool(attrs), to: Subscriptions
  defdelegate update_pool(pool_id, attrs), to: Subscriptions
  defdelegate delete_pool(pool_id), to: Subscriptions
  defdelegate add_account(pool_id, attrs), to: Subscriptions
  defdelegate update_account(account_id, attrs), to: Subscriptions
  defdelegate delete_account(account_id), to: Subscriptions
  defdelegate assign_account(account_id, sandbox_id), to: Subscriptions
  defdelegate refresh_account(account_id), to: Subscriptions

  defdelegate managed_profiles_frame(station_id, expected_enrolled_at_us \\ nil),
    to: Subscriptions

  defdelegate record_managed_profiles_status(
                station_id,
                payload,
                expected_enrolled_at_us \\ nil
              ),
              to: Subscriptions

  # ── Projects Overview & Status ─────────────────────────────────────────

  def list_projects(opts \\ []) do
    org_id_filter = Keyword.get(opts, :org_id)
    online_by_group = Keyword.get(opts, :online_by_group, %{})
    limit = clamp_limit(Keyword.get(opts, :limit, @default_limit))
    offset = max(Keyword.get(opts, :offset, 0), 0)

    base_query =
      from(p in Project,
        join: o in Organization,
        on: o.id == p.org_id,
        where: is_nil(p.archived_at) and p.status == "active" and o.status == "active"
      )

    base_query =
      case org_id_filter do
        id when is_binary(id) and id != "" ->
          case Ecto.UUID.cast(id) do
            {:ok, uuid} -> where(base_query, [p, _o], p.org_id == ^uuid)
            :error -> where(base_query, [_p, _o], false)
          end

        _ ->
          base_query
      end

    total = Repo.aggregate(base_query, :count, :id)

    rows =
      Repo.all(
        from([p, o] in base_query,
          order_by: [asc: o.name, asc: p.name, asc: p.id],
          limit: ^limit,
          offset: ^offset,
          select: {p, o}
        )
      )

    project_ids = Enum.map(rows, fn {p, _o} -> p.id end)

    sandboxes_by_project =
      if project_ids == [] do
        %{}
      else
        Repo.all(
          from(s in CmftSandbox,
            where: s.project_id in ^project_ids and s.state != "deleted",
            order_by: [asc: s.created_at, asc: s.id]
          )
        )
        |> Enum.group_by(& &1.project_id)
      end

    sandbox_ids =
      sandboxes_by_project
      |> Map.values()
      |> List.flatten()
      |> Enum.map(& &1.id)

    enabled_counts = Subscriptions.enabled_account_counts_by_sandbox(sandbox_ids)

    projects =
      Enum.map(rows, fn {project, org} ->
        sandboxes = Map.get(sandboxes_by_project, project.id, [])
        online_set = resolve_online_set(project.salix_group_id, online_by_group)
        serialize_project(project, org, sandboxes, enabled_counts, online_set)
      end)

    %{
      "projects" => projects,
      "total" => total,
      "limit" => limit,
      "offset" => offset,
      "has_more" => offset + length(projects) < total
    }
  end

  def get_project_status(project_ref, opts \\ []) when is_binary(project_ref) do
    case fetch_active_project_with_org(project_ref) do
      {:ok, project, org} ->
        sandboxes =
          Repo.all(
            from(s in CmftSandbox,
              where: s.project_id == ^project.id and s.state != "deleted",
              order_by: [asc: s.created_at, asc: s.id]
            )
          )

        sandbox_ids = Enum.map(sandboxes, & &1.id)
        enabled_counts = Subscriptions.enabled_account_counts_by_sandbox(sandbox_ids)

        online_set =
          case Keyword.fetch(opts, :online_station_ids) do
            {:ok, ids} -> MapSet.new(ids)
            :error -> online_station_ids_for_group(project.salix_group_id)
          end

        {:ok, serialize_project(project, org, sandboxes, enabled_counts, online_set)}

      error ->
        error
    end
  end

  @doc """
  Single source of truth for which stations are eligible to execute CMFT work
  for a CFT Project:
  1. Non-deleted `cmft_sandboxes` row belonging to `project_id` with a non-nil `station_id`
  2. `station_id` is currently online
  3. Sandbox has >= 1 assigned enabled CMFT subscription Profile in `SubscriptionStore`

  Ordered deterministically by `sandbox.created_at` ASC, `sandbox.id` ASC.

  Options: `online_station_ids` (a list, or `:any` to skip check 2) and
  `require_quota: true`, which counts only Profiles not rate limited now
  (`SalixAgent.CmftProfiles.usable_account_counts_by_sandbox/2`) and answers
  `{:error, reason}` when the Profile store cannot be read.
  """
  def eligible_station_ids(project_id, opts \\ []) when is_binary(project_id) do
    case fetch_active_project_with_org(project_id) do
      {:ok, project, _org} ->
        online? =
          case Keyword.fetch(opts, :online_station_ids) do
            {:ok, :any} ->
              fn _station_id -> true end

            {:ok, ids} ->
              set = MapSet.new(ids)
              &MapSet.member?(set, &1)

            :error ->
              set = online_station_ids_for_group(project.salix_group_id)
              &MapSet.member?(set, &1)
          end

        sandboxes =
          Repo.all(
            from(s in CmftSandbox,
              where:
                s.project_id == ^project.id and s.state not in ["deleting", "deleted"] and
                  not is_nil(s.station_id),
              order_by: [asc: s.created_at, asc: s.id]
            )
          )

        sandbox_ids = Enum.map(sandboxes, & &1.id)

        counts =
          if Keyword.get(opts, :require_quota, false),
            do:
              Subscriptions.usable_account_counts_by_sandbox(
                sandbox_ids,
                SystemsClock.system_time(:millisecond)
              ),
            else: {:ok, Subscriptions.enabled_account_counts_by_sandbox(sandbox_ids)}

        case counts do
          {:ok, enabled_counts} ->
            sandboxes
            |> Enum.filter(fn s ->
              sandbox_dispatch_eligible?(s, Map.get(enabled_counts, s.id, 0), online?)
            end)
            |> Enum.map(& &1.station_id)

          {:error, _} = error ->
            error
        end

      {:error, _} ->
        []
    end
  end

  @doc """
  Switches a CFT Project between `"cloud"` and `"cmft"`.

  - Switching to `"cmft"` requires a ready target unless `force: true`: an
    eligible managed station (`eligible_station_ids != []`) or a bound Monoid
    workspace that is ready (`workspace_status/3`).
  - Always bumps `project.mcp_revision` and broadcasts `{:comma_station_cmft_mcp, station_id}`
    to every non-deleted managed station of the Project so stations immediately
    mount `"cft"` on `"cmft"` or unmount it (`servers: %{}`) on `"cloud"`.
  """
  def set_execution_mode(project_ref, mode, opts \\ [])

  def set_execution_mode(project_ref, mode, opts)
      when is_binary(project_ref) and mode in ["cloud", "cmft"] do
    force = Keyword.get(opts, :force, false) == true
    cmft_config_override = Keyword.get(opts, :cmft_config)

    with {:ok, project, org} <- fetch_active_project_with_org(project_ref),
         :ok <- check_cmft_readiness(project.id, mode, force, opts) do
      new_config =
        if is_map(cmft_config_override),
          do: Map.merge(project.cmft_config || %{}, cmft_config_override),
          else: project.cmft_config || %{}

      case project
           |> Project.cmft_changeset(%{
             execution_mode: mode,
             cmft_config: new_config,
             mcp_revision: (project.mcp_revision || 1) + 1
           })
           |> Repo.update() do
        {:ok, updated} ->
          notify_project_mcp_changed(updated.id)

          online_set =
            case Keyword.fetch(opts, :online_station_ids) do
              {:ok, ids} -> MapSet.new(ids)
              :error -> online_station_ids_for_group(updated.salix_group_id)
            end

          sandboxes =
            Repo.all(
              from(s in CmftSandbox,
                where: s.project_id == ^updated.id and s.state != "deleted",
                order_by: [asc: s.created_at, asc: s.id]
              )
            )

          enabled_counts =
            Subscriptions.enabled_account_counts_by_sandbox(Enum.map(sandboxes, & &1.id))

          broadcast_cmft_mode_changed(updated.salix_group_id, updated.execution_mode)
          {:ok, serialize_project(updated, org, sandboxes, enabled_counts, online_set)}

        {:error, cs} ->
          {:error, {:validation, format_errors(cs)}}
      end
    end
  end

  def set_execution_mode(_project_ref, _mode, _opts),
    do: {:error, {:validation, %{execution_mode: ["must be 'cloud' or 'cmft'"]}}}

  defp check_cmft_readiness(_project_id, "cloud", _force, _opts), do: :ok
  defp check_cmft_readiness(_project_id, "cmft", true, _opts), do: :ok

  defp check_cmft_readiness(project_id, "cmft", false, opts) do
    cond do
      eligible_station_ids(project_id, opts) != [] ->
        :ok

      workspace_ready_for_project?(project_id, opts) ->
        :ok

      true ->
        {:error, :no_eligible_cmft_station}
    end
  end

  defp workspace_ready_for_project?(project_id, opts) do
    case fetch_active_project_with_org(project_id) do
      {:ok, project, org} -> workspace_status(project, org, opts)["ready"] == true
      _ -> false
    end
  end

  # ── L4ES Sandbox Lifecycle (L4ES HTTP always outside DB tx) ────────────

  def create_sandbox(project_ref, attrs \\ %{}) when is_binary(project_ref) and is_map(attrs) do
    with {:ok, project, org} <- fetch_active_project_with_org(project_ref) do
      explicit_image =
        non_empty_string(attrs["image"] || attrs[:image]) ||
          non_empty_string(SystemsRuntime.get_env(:bridge_for_teams_core, :cmft_default_image))

      size = non_empty_string(attrs["size"] || attrs[:size]) || @default_size
      sandbox_name = build_sandbox_name(project.slug || project.id)

      enroller_user_id =
        non_empty_string(attrs["enroller_user_id"] || attrs[:enroller_user_id]) || "cmft-system"

      cloud_origin =
        non_empty_string(attrs["cloud_origin"] || attrs[:cloud_origin]) || default_cloud_origin()

      tx_result =
        Repo.transaction(fn ->
          sandbox_changeset =
            CmftSandbox.changeset(%CmftSandbox{}, %{
              org_id: org.id,
              project_id: project.id,
              salix_tenant_id: org.salix_tenant_id,
              salix_group_id: project.salix_group_id,
              sandbox_name: sandbox_name,
              image: explicit_image,
              size: size,
              state: "provisioning",
              desired_state: "running",
              profile_revision: 1
            })

          case Repo.insert(sandbox_changeset) do
            {:ok, sandbox} ->
              case issue_enroll_token_in_tx(sandbox, enroller_user_id) do
                {:ok, updated_sandbox, enroll_token_string} ->
                  {updated_sandbox, enroll_token_string}

                {:error, reason} ->
                  Repo.rollback(reason)
              end

            {:error, cs} ->
              Repo.rollback({:validation, format_errors(cs)})
          end
        end)

      case tx_result do
        {:ok, {sandbox, enroll_token_string}} ->
          l4es_opts =
            build_l4es_create_opts(sandbox, enroll_token_string, cloud_origin, explicit_image)

          case L4ESClient.impl().create_sandbox(
                 sandbox.salix_group_id,
                 sandbox.sandbox_name,
                 l4es_opts
               ) do
            {:ok, resp} ->
              l4es_state = extract_l4es_state(resp) || "running"
              mapped_state = map_l4es_state(l4es_state, "running")

              case update_live_sandbox_state(sandbox.id, %{
                     state: mapped_state,
                     last_l4es_state: l4es_state,
                     last_error: nil,
                     last_synced_at: SystemsClock.timestamp(:utc_datetime_usec)
                   }) do
                {:ok, updated} ->
                  {:ok, serialize_sandbox(updated, 0, MapSet.new())}

                {:error, :not_found} ->
                  _ = compensate_deleted_l4es_sandbox(sandbox)
                  {:error, :not_found}

                {:error, reason} ->
                  {:error, reason}
              end

            {:error, reason} ->
              mark_sandbox_error(sandbox, reason)

              case Repo.get(CmftSandbox, sandbox.id) do
                %CmftSandbox{state: state} = errored when state not in ["deleting", "deleted"] ->
                  {:error, {:l4es_error, reason, serialize_sandbox(errored, 0, MapSet.new())}}

                _ ->
                  _ = compensate_deleted_l4es_sandbox(sandbox)
                  {:error, :not_found}
              end
          end

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  @doc """
  Starts a stopped semi-persistent L4ES sandbox via `SalixWeb.L4ES.create/3`.
  Automatically issues a fresh 1h enroll token in `secrets["CMFT_ENROLL_TOKEN"]`
  so a sandbox that failed initial enrollment or moved to a fresh disk on
  another node self-heals on boot (an already-enrolled disk ignores the token).
  """
  def start_sandbox(sandbox_id, opts \\ []) when is_binary(sandbox_id) do
    cloud_origin = non_empty_string(Keyword.get(opts, :cloud_origin)) || default_cloud_origin()

    with {:ok, sandbox} <- fetch_sandbox(sandbox_id),
         {:ok, {sandbox, enroll_token_string}} <-
           Repo.transaction(fn ->
             case Repo.one(from(s in CmftSandbox, where: s.id == ^sandbox.id, lock: "FOR UPDATE")) do
               %CmftSandbox{state: state} = locked when state not in ["deleting", "deleted"] ->
                 revoke_unconsumed_tokens_in_tx(locked.id)

                 case issue_enroll_token_in_tx(locked, "cmft-restart") do
                   {:ok, updated_sandbox, token_str} -> {updated_sandbox, token_str}
                   {:error, reason} -> Repo.rollback(reason)
                 end

               _ ->
                 Repo.rollback(:not_found)
             end
           end) do
      l4es_opts =
        build_l4es_create_opts(sandbox, enroll_token_string, cloud_origin, sandbox.image)

      case L4ESClient.impl().create_sandbox(
             sandbox.salix_group_id,
             sandbox.sandbox_name,
             l4es_opts
           ) do
        {:ok, resp} ->
          l4es_state = extract_l4es_state(resp) || "running"

          case update_live_sandbox_state(sandbox.id, %{
                 state: map_l4es_state(l4es_state, "running"),
                 desired_state: "running",
                 last_l4es_state: l4es_state,
                 last_error: nil,
                 last_synced_at: SystemsClock.timestamp(:utc_datetime_usec)
               }) do
            {:ok, updated} ->
              {:ok, serialize_sandbox_with_counts(updated)}

            {:error, :not_found} ->
              _ = compensate_deleted_l4es_sandbox(sandbox)
              {:error, :not_found}

            {:error, reason} ->
              {:error, reason}
          end

        {:error, reason} ->
          mark_sandbox_error(sandbox, reason)

          case Repo.get(CmftSandbox, sandbox.id) do
            %CmftSandbox{state: state} when state not in ["deleting", "deleted"] ->
              {:error, {:l4es_error, reason}}

            _ ->
              _ = compensate_deleted_l4es_sandbox(sandbox)
              {:error, :not_found}
          end
      end
    end
  end

  def stop_sandbox(sandbox_id) when is_binary(sandbox_id) do
    with {:ok, sandbox} <- fetch_sandbox(sandbox_id) do
      case L4ESClient.impl().stop_sandbox(sandbox.salix_group_id, sandbox.sandbox_name) do
        res when res == :ok or elem(res, 0) == :ok ->
          l4es_state =
            if(is_tuple(res), do: extract_l4es_state(elem(res, 1)), else: nil) || "stopped"

          with {:ok, updated} <-
                 update_live_sandbox_state(sandbox.id, %{
                   state: map_l4es_state(l4es_state, "stopped"),
                   desired_state: "stopped",
                   last_l4es_state: l4es_state,
                   last_error: nil,
                   last_synced_at: SystemsClock.timestamp(:utc_datetime_usec)
                 }) do
            {:ok, serialize_sandbox_with_counts(updated)}
          end

        {:error, reason} ->
          mark_sandbox_error(sandbox, reason)
          {:error, {:l4es_error, reason}}
      end
    end
  end

  def restart_sandbox(sandbox_id, opts \\ []) when is_binary(sandbox_id) do
    with {:ok, sandbox} <- fetch_sandbox(sandbox_id),
         :ok <- stop_for_restart(sandbox),
         :ok <- await_not_stopping(sandbox, Keyword.get(opts, :stopping_polls, 5)) do
      start_sandbox(sandbox_id, opts)
    end
  end

  defp stop_for_restart(%CmftSandbox{} = sandbox) do
    case L4ESClient.impl().stop_sandbox(sandbox.salix_group_id, sandbox.sandbox_name) do
      res when res == :ok or elem(res, 0) == :ok ->
        :ok

      {:error, :not_found} ->
        :ok

      {:error, {:http, 404, _}} ->
        :ok

      {:error, reason} ->
        mark_sandbox_error(sandbox, reason)
        {:error, {:l4es_error, reason}}
    end
  end

  defp await_not_stopping(%CmftSandbox{} = sandbox, polls_left) when polls_left >= 0 do
    case L4ESClient.impl().get_sandbox(sandbox.salix_group_id, sandbox.sandbox_name) do
      {:ok, resp} ->
        case extract_l4es_state(resp) do
          "stopping" when polls_left > 0 ->
            SystemsClock.sleep(200)
            await_not_stopping(sandbox, polls_left - 1)

          "stopping" ->
            {:error, :sandbox_stopping}

          _ ->
            :ok
        end

      {:error, :not_found} ->
        :ok

      {:error, {:http, 404, _}} ->
        :ok

      {:error, _other} ->
        :ok
    end
  end

  def sync_sandbox(sandbox_id) when is_binary(sandbox_id) do
    with {:ok, sandbox} <- fetch_sandbox(sandbox_id) do
      case L4ESClient.impl().get_sandbox(sandbox.salix_group_id, sandbox.sandbox_name) do
        {:ok, resp} ->
          l4es_state = extract_l4es_state(resp) || sandbox.state

          with {:ok, updated} <-
                 update_live_sandbox_state(sandbox.id, %{
                   state: map_l4es_state(l4es_state, sandbox.state),
                   last_l4es_state: l4es_state,
                   last_error: nil,
                   last_synced_at: SystemsClock.timestamp(:utc_datetime_usec)
                 }) do
            {:ok, serialize_sandbox_with_counts(updated)}
          end

        {:error, reason} ->
          mark_sandbox_error(sandbox, reason)
          {:error, {:l4es_error, reason}}
      end
    end
  end

  @doc """
  Deletes a CMFT sandbox in strict fail-closed order with a durable cutoff:
  1. Atomically lock the sandbox row (`FOR UPDATE`), revoke all active enroll
     tokens, and transition `state: "deleting"` / `desired_state: "deleted"`
     (keeping `station_id` intact for retries). Concurrent enrollment attempts
     (`consume_enroll_token` and `register_managed_station_with_rollback`) lock
     the same row and reject `"deleting"` / `"deleted"`.
  2. Remove the post-cutoff `station_id` from `SalixStore.Stations` Roster,
     revoke its Connector credentials, and broadcast `Events.station_removed`
     once. If roster removal fails, return the error while keeping `"deleting"`
     and `station_id` intact so retry is safe and no new enroll can race in.
  3. Delete the L4ES sandbox (treating `:ok` or `{:error, :not_found}` as gone).
     On L4ES failure, record `last_error` while keeping `state: "deleting"`.
  4. Unassign hosted subscription accounts, mark sandbox `deleted` /
     `station_id: nil`, and broadcast `Events.roster_changed`.
  """
  def delete_sandbox(sandbox_id) when is_binary(sandbox_id) do
    case claim_sandbox_for_delete(sandbox_id) do
      {:ok, {:already_deleted, deleted}} ->
        {:ok, serialize_sandbox(deleted, 0, MapSet.new())}

      {:ok, {:deleting, sandbox, expected_enrolled_at_us, claimed_seq}} ->
        with :ok <- remove_station_from_roster(sandbox, expected_enrolled_at_us),
             {:ok, sandbox} <- clear_deleting_station_id(sandbox) do
          l4es_res =
            L4ESClient.impl().delete_sandbox(sandbox.salix_group_id, sandbox.sandbox_name)

          case l4es_res do
            res when res == :ok or elem(res, 0) == :ok or res == {:error, :not_found} ->
              case Subscriptions.unassign_sandbox_accounts(sandbox.id) do
                :ok ->
                  finalize_sandbox_deleted(sandbox.id, claimed_seq)

                {:error, reason} ->
                  mark_sandbox_delete_error(sandbox, {:unassign_accounts_failed, reason})
                  {:error, {:unassign_accounts_failed, reason}}
              end

            {:error, reason} ->
              mark_sandbox_delete_error(sandbox, reason)
              {:error, {:l4es_error, reason}}
          end
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp finalize_sandbox_deleted(sandbox_id, claimed_seq) do
    now = SystemsClock.timestamp(:utc_datetime_usec)

    Repo.transaction(fn ->
      case Repo.one(from(s in CmftSandbox, where: s.id == ^sandbox_id, lock: "FOR UPDATE")) do
        nil ->
          Repo.rollback(:not_found)

        %CmftSandbox{delete_attempt_seq: seq} when seq != claimed_seq ->
          # A later L4ES compensating-delete failure or newer delete attempt
          # superseded this claim: keep state "deleting" and preserve last_error
          # so the next retry runs L4ES delete again.
          Repo.rollback({:l4es_error, :compensating_delete_pending})

        %CmftSandbox{} = locked ->
          from(t in CmftEnrollToken,
            where: t.sandbox_id == ^locked.id and is_nil(t.revoked_at)
          )
          |> Repo.update_all(set: [revoked_at: now])

          {:ok, deleted} =
            locked
            |> CmftSandbox.changeset(%{
              state: "deleted",
              desired_state: "deleted",
              station_id: nil,
              bound_station_enrolled_at_us: nil,
              last_error: nil,
              last_synced_at: now
            })
            |> Repo.update()

          deleted
      end
    end)
    |> case do
      {:ok, deleted} ->
        {:ok, serialize_sandbox(deleted, 0, MapSet.new())}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp claim_sandbox_for_delete(sandbox_id) do
    with {:ok, uuid} <- Ecto.UUID.cast(sandbox_id) do
      now = SystemsClock.timestamp(:utc_datetime_usec)

      Repo.transaction(fn ->
        case Repo.one(from(s in CmftSandbox, where: s.id == ^uuid, lock: "FOR UPDATE")) do
          nil ->
            Repo.rollback(:not_found)

          %CmftSandbox{state: "deleted"} = deleted ->
            {:already_deleted, deleted}

          %CmftSandbox{} = sandbox ->
            expected_enrolled_at_us = current_station_enrolled_at_us(sandbox)
            next_seq = (sandbox.delete_attempt_seq || 0) + 1

            from(t in CmftEnrollToken,
              where: t.sandbox_id == ^sandbox.id and is_nil(t.revoked_at)
            )
            |> Repo.update_all(set: [revoked_at: now])

            {:ok, deleting} =
              sandbox
              |> CmftSandbox.changeset(%{
                state: "deleting",
                desired_state: "deleted",
                delete_attempt_seq: next_seq,
                last_synced_at: now
              })
              |> Repo.update()

            {:deleting, deleting, expected_enrolled_at_us, next_seq}
        end
      end)
    else
      :error -> {:error, :not_found}
    end
  end

  defp compensate_deleted_l4es_sandbox(%CmftSandbox{} = sandbox) do
    case L4ESClient.impl().delete_sandbox(sandbox.salix_group_id, sandbox.sandbox_name) do
      res when res == :ok or elem(res, 0) == :ok ->
        :ok

      {:error, :not_found} ->
        :ok

      {:error, {:http, 404, _}} ->
        :ok

      {:error, reason} ->
        # Re-open "deleted" back to "deleting" AND bump `delete_attempt_seq` so
        # neither a concurrent earlier `delete_sandbox/1` finalization nor a
        # subsequent retry can short-circuit past this pending L4ES cleanup.
        now = SystemsClock.timestamp(:utc_datetime_usec)

        from(s in CmftSandbox, where: s.id == ^sandbox.id and s.state in ["deleting", "deleted"])
        |> Repo.update_all(
          inc: [delete_attempt_seq: 1],
          set: [
            state: "deleting",
            desired_state: "deleted",
            last_error: "compensating_l4es_delete_failed: #{format_reason(reason)}",
            last_synced_at: now,
            updated_at: now
          ]
        )

        {:error, reason}
    end
  end

  defp current_station_enrolled_at_us(%CmftSandbox{station_id: nil}), do: :already_gone

  defp current_station_enrolled_at_us(%CmftSandbox{
         bound_station_enrolled_at_us: bound_us
       }) do
    roster_mod =
      SystemsRuntime.get_env(
        :bridge_for_teams_core,
        :cmft_station_roster_mod,
        SalixStore.Stations
      )

    cond do
      not (Code.ensure_loaded?(roster_mod) and
               function_exported?(roster_mod, :remove_returning_enrolled_at, 4)) ->
        :legacy_stub

      is_integer(bound_us) and bound_us > 0 ->
        {:generation, bound_us}

      true ->
        # Fail closed on pre-upgrade rows missing `bound_station_enrolled_at_us`:
        # never delete the live roster blindly (risking a taken-over station) AND
        # never mark the sandbox deleted while leaving an active legacy binding.
        {:error, :bound_generation_missing}
    end
  end

  defp clear_deleting_station_id(%CmftSandbox{station_id: nil} = sandbox) do
    {:ok, sandbox}
  end

  defp clear_deleting_station_id(%CmftSandbox{} = sandbox) do
    now = SystemsClock.timestamp(:utc_datetime_usec)

    from(s in CmftSandbox, where: s.id == ^sandbox.id and s.state == "deleting")
    |> Repo.update_all(
      set: [
        station_id: nil,
        bound_station_enrolled_at_us: nil,
        last_synced_at: now,
        updated_at: now
      ]
    )

    broadcast_roster_changed(sandbox.salix_group_id)
    {:ok, %{sandbox | station_id: nil, bound_station_enrolled_at_us: nil}}
  end

  defp mark_sandbox_delete_error(sandbox, reason) do
    now = SystemsClock.timestamp(:utc_datetime_usec)

    from(s in CmftSandbox, where: s.id == ^sandbox.id and s.state == "deleting")
    |> Repo.update_all(
      set: [
        last_error: format_reason(reason),
        last_synced_at: now,
        updated_at: now
      ]
    )
  end

  defp broadcast_roster_changed(group_id) do
    try do
      Events.roster_changed(group_id)
    rescue
      _ -> :ok
    catch
      :exit, _ -> :ok
    end
  end

  defp remove_station_from_roster(%CmftSandbox{station_id: nil}, _expected_enrolled_at_us),
    do: :ok

  defp remove_station_from_roster(%CmftSandbox{}, :already_gone), do: :ok

  defp remove_station_from_roster(%CmftSandbox{} = sandbox, {:error, reason}) do
    mark_sandbox_delete_error(sandbox, {:roster_remove_failed, reason})
    {:error, {:roster_remove_failed, reason}}
  end

  defp remove_station_from_roster(
         %CmftSandbox{
           salix_tenant_id: tenant_id,
           salix_group_id: group_id,
           station_id: station_id
         } = sandbox,
         expected_enrolled_at_us
       ) do
    roster_mod =
      SystemsRuntime.get_env(
        :bridge_for_teams_core,
        :cmft_station_roster_mod,
        SalixStore.Stations
      )

    remove_result =
      case expected_enrolled_at_us do
        {:generation, bound_us} ->
          roster_mod.remove_returning_enrolled_at(
            tenant_id,
            group_id,
            station_id,
            bound_us
          )

        :legacy_stub ->
          case roster_mod.remove(tenant_id, group_id, station_id) do
            :ok -> {:ok, nil}
            other -> other
          end
      end

    case remove_result do
      {:ok, max_enrolled_at_us} ->
        _ = revoke_cmft_station_connectors(tenant_id, group_id, station_id, max_enrolled_at_us)

        if Code.ensure_loaded?(SalixStore.Stations.Events) and
             SystemsRuntime.Proc.whereis(SalixStore.Stations.Events.pubsub()) do
          _ = SalixStore.Stations.Events.station_removed(station_id)
        end

        :ok

      {:error, reason} when reason in [:not_found, :station_removed] ->
        case expected_enrolled_at_us do
          {:generation, bound_us} ->
            # Station was already removed or taken over by a newer generation > bound_us.
            # Revoke only credentials bound to <= bound_us and do NOT close the newer station socket.
            _ = revoke_cmft_station_connectors(tenant_id, group_id, station_id, bound_us)

          _ ->
            :ok
        end

        :ok

      {:error, reason} ->
        mark_sandbox_delete_error(sandbox, {:roster_remove_failed, reason})
        {:error, {:roster_remove_failed, reason}}
    end
  end

  defp revoke_cmft_station_connectors(tenant_id, group_id, station_id, max_enrolled_at_us) do
    if Code.ensure_loaded?(SalixEnv.ConnectorTokens) and
         function_exported?(SalixEnv.ConnectorTokens, :revoke_station_devices, 4) do
      _ =
        SalixEnv.ConnectorTokens.revoke_station_devices(
          tenant_id,
          group_id,
          station_id,
          max_enrolled_at_us
        )
    end

    if Code.ensure_loaded?(SalixStore.Stations.Events) and
         function_exported?(SalixStore.Stations.Events, :group_authority_changed, 1) do
      _ = SalixStore.Stations.Events.group_authority_changed(group_id)
    end

    :ok
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  # ── Enrollment Token & Station Binding ─────────────────────────────────

  @cmft_generation_gate_marker "group_ownership_markers_bft_v1"
  @cmft_generation_protocol_marker "cmft_generation_protocol_v1"

  @doc "Protocol version of generation-stamped CMFT station bindings supported by this node."
  def cmft_generation_protocol_version, do: 1

  @doc """
  True ONLY when ALL THREE hold:
  1. Real BFT data backfill (`group_ownership_markers_bft_v1`) completed cleanly
     (never `skipped_not_deployed`),
  2. Live protocol readiness (`cmft_generation_protocol_v1`) was explicitly
     activated after verifying all serving Comma writers (and not deactivated by
     a rollback), AND
  3. No currently connected BEAM peer running `Comma.Stations` is a legacy
     writer lacking `cmft_generation_protocol_version/0 == 1`.
  """
  def cmft_generation_gate_open? do
    roster_mod =
      SystemsRuntime.get_env(
        :bridge_for_teams_core,
        :cmft_station_roster_mod,
        SalixStore.Stations
      )

    if roster_mod != SalixStore.Stations do
      true
    else
      cutover_marker_completed_cleanly?(@cmft_generation_gate_marker) and
        cutover_marker_completed_cleanly?(@cmft_generation_protocol_marker) and
        all_connected_comma_writers_upgraded?()
    end
  rescue
    _ -> false
  end

  defp cutover_marker_completed_cleanly?(marker_name) do
    markers = Module.concat([SalixStore, CutoverMarkers])

    cond do
      Code.ensure_loaded?(markers) and
        function_exported?(markers, :completed_cleanly?, 1) and
          not is_nil(SystemsRuntime.Proc.whereis(SalixStore.Repo)) ->
        apply(markers, :completed_cleanly?, [marker_name])

      peer = find_salix_store_peer() ->
        try do
          :erpc.call(peer, markers, :completed_cleanly?, [marker_name], 5_000) == true
        rescue
          _ -> false
        catch
          _, _ -> false
        end

      true ->
        false
    end
  rescue
    _ -> false
  end

  @doc false
  def all_connected_comma_writers_upgraded? do
    comma_stations = Module.concat([Comma, Stations])

    local_ok? =
      if Code.ensure_loaded?(comma_stations) do
        function_exported?(comma_stations, :cmft_generation_protocol_version, 0) and
          apply(comma_stations, :cmft_generation_protocol_version, []) == 1
      else
        true
      end

    peers_ok? =
      case SystemsRuntime.get_env(:bridge_for_teams_core, :cmft_connected_peers_probe_fn, nil) do
        fun when is_function(fun, 0) ->
          fun.() == true

        _ ->
          Enum.all?(Node.list(:visible), fn peer ->
            try do
              if :erpc.call(peer, Code, :ensure_loaded?, [comma_stations], 1_500) == true do
                :erpc.call(
                  peer,
                  :erlang,
                  :function_exported,
                  [comma_stations, :cmft_generation_protocol_version, 0],
                  1_500
                ) == true and
                  :erpc.call(peer, comma_stations, :cmft_generation_protocol_version, [], 1_500) ==
                    1
              else
                true
              end
            rescue
              _ -> false
            catch
              _, _ -> false
            end
          end)
      end

    local_ok? and peers_ok?
  end

  # Legacy 4-arg entrypoint called by old `main` Comma writers BEFORE `Roster.admit`.
  # On live `SalixStore.Stations`, fail closed BEFORE incrementing `uses_count` or
  # letting old `main` Comma enter `Roster.admit` -> `register_managed_station/2` ->
  # `Roster.remove` (which would destroy existing stations and Task/Stats indices).
  def consume_enroll_token(tenant_id, group_id, token_id, secret)
      when is_binary(tenant_id) and is_binary(group_id) and is_binary(token_id) and
             is_binary(secret) do
    roster_mod =
      SystemsRuntime.get_env(
        :bridge_for_teams_core,
        :cmft_station_roster_mod,
        SalixStore.Stations
      )

    if roster_mod == SalixStore.Stations do
      {:error, :comma_upgrade_required}
    else
      do_consume_enroll_token(tenant_id, group_id, token_id, secret)
    end
  end

  @doc """
  Read-only pre-admit validation for upgraded Comma writers: verifies the post-
  rollout generation gate is open, the enroll token is valid and unused, the
  target sandbox is live, and no `"deleting"` sandbox holds `station_id` —
  WITHOUT incrementing `uses_count`. Actual consumption runs atomically inside
  `register_managed_station_with_rollback/4`'s transaction so a concurrent
  deleting conflict rolls back both the bind and `uses_count` with zero refund RPC.
  """
  def validate_enroll_token_v2(tenant_id, group_id, token_id, secret, station_id)
      when is_binary(tenant_id) and is_binary(group_id) and is_binary(token_id) and
             is_binary(secret) and is_binary(station_id) do
    cond do
      not cmft_generation_gate_open?() ->
        {:error, :cmft_rollout_pending}

      station_deletion_in_progress?(station_id) ->
        {:error, :station_deletion_in_progress}

      true ->
        with {:ok, uuid} <- Ecto.UUID.cast(token_id) do
          now = SystemsClock.timestamp(:utc_datetime_usec)
          secret_hash = :crypto.hash(:sha256, secret)

          case Repo.get(CmftEnrollToken, uuid) do
            nil ->
              {:error, :token_expired_or_used}

            %CmftEnrollToken{} = token ->
              sandbox = Repo.get(CmftSandbox, token.sandbox_id)

              case check_enroll_token_valid(
                     token,
                     sandbox,
                     tenant_id,
                     group_id,
                     secret_hash,
                     now
                   ) do
                :ok ->
                  {:ok, enroll_grant_map(token)}

                {:error, :token_expired_or_used} ->
                  case aborted_enroll_reclaim_status(
                         sandbox,
                         token,
                         station_id,
                         tenant_id,
                         group_id,
                         secret_hash,
                         now
                       ) do
                    :reclaimable ->
                      {:ok, enroll_grant_map(token)}

                    {:error, reason} ->
                      {:error, reason}

                    :not_reclaimable ->
                      {:error, :token_expired_or_used}
                  end

                {:error, reason} ->
                  {:error, reason}
              end
          end
        else
          _ -> {:error, :token_expired_or_used}
        end
    end
  end

  defp do_consume_enroll_token(tenant_id, group_id, token_id, secret) do
    with {:ok, uuid} <- Ecto.UUID.cast(token_id) do
      now = SystemsClock.timestamp(:utc_datetime_usec)
      secret_hash = :crypto.hash(:sha256, secret)

      Repo.transaction(fn ->
        case Repo.one(from(t in CmftEnrollToken, where: t.id == ^uuid, lock: "FOR UPDATE")) do
          nil ->
            Repo.rollback(:token_expired_or_used)

          %CmftEnrollToken{} = token ->
            sandbox =
              Repo.one(
                from(s in CmftSandbox, where: s.id == ^token.sandbox_id, lock: "FOR UPDATE")
              )

            case check_enroll_token_valid(token, sandbox, tenant_id, group_id, secret_hash, now) do
              :ok ->
                {:ok, updated} =
                  token
                  |> CmftEnrollToken.changeset(%{uses_count: token.uses_count + 1})
                  |> Repo.update()

                enroll_grant_map(updated)

              {:error, reason} ->
                Repo.rollback(reason)
            end
        end
      end)
    else
      _ -> {:error, :token_expired_or_used}
    end
  end

  defp check_enroll_token_valid(token, sandbox, tenant_id, group_id, secret_hash, now) do
    cond do
      token.tenant_id != tenant_id or token.group_id != group_id ->
        {:error, :token_expired_or_used}

      not :crypto.hash_equals(token.secret_hash, secret_hash) ->
        {:error, :token_expired_or_used}

      not is_nil(token.revoked_at) ->
        {:error, :token_expired_or_used}

      DateTime.compare(token.expires_at, now) != :gt ->
        {:error, :token_expired_or_used}

      token.uses_count >= token.max_uses ->
        {:error, :token_expired_or_used}

      true ->
        case sandbox do
          %CmftSandbox{state: state} when state not in ["deleting", "deleted"] ->
            :ok

          %CmftSandbox{state: state} when state in ["deleting", "deleted"] ->
            {:error, :sandbox_deleted}

          _ ->
            {:error, :token_expired_or_used}
        end
    end
  end

  defp enroll_grant_map(%CmftEnrollToken{} = token) do
    %{
      "tenant_id" => token.tenant_id,
      "group_id" => token.group_id,
      "user_id" => token.enroller_user_id,
      "name" => token.name,
      "sandbox_id" => token.sandbox_id,
      "project_id" => token.project_id,
      "org_id" => token.org_id,
      "cmft" => true
    }
  end

  @doc """
  True when a sandbox currently in `"deleting"` state still holds `station_id`
  pending cleanup, so replacement CMFT enrollment must defer without burning a
  single-use enroll token or violating `cmft_sandboxes_station_id_unique_idx`.
  """
  def station_deletion_in_progress?(station_id) when is_binary(station_id) do
    Repo.exists?(
      from(s in CmftSandbox,
        where: s.station_id == ^station_id and s.state == "deleting"
      )
    )
  end

  def station_deletion_in_progress?(_station_id), do: false

  def register_managed_station(sandbox_id, station_id)
      when is_binary(sandbox_id) and is_binary(station_id) do
    roster_mod =
      SystemsRuntime.get_env(
        :bridge_for_teams_core,
        :cmft_station_roster_mod,
        SalixStore.Stations
      )

    if roster_mod == SalixStore.Stations and not cmft_generation_gate_open?() do
      register_legacy_in_flight_station(sandbox_id, station_id)
    else
      case register_managed_station_with_rollback(sandbox_id, station_id) do
        {:ok, _snapshot} -> :ok
        {:error, reason} -> {:error, reason}
      end
    end
  end

  # Handles an in-flight legacy `main` Comma enrollment request whose step 1
  # (`consume_enroll_token/4`) already succeeded on an old BFT pod and step 2
  # (`Roster.admit`) already committed before BFT switched over. Returning ANY
  # error here would cause old Comma's compensation block to call `Roster.remove`,
  # deleting an existing station and its Task/Stats indexes. Instead, during the
  # pre-cutover rollout window only (`not cmft_generation_gate_open?()`):
  #   1. Never perform a cross-DB `salix_stations` read that could fail transiently
  #      (old BFT never read `salix_stations` here, and post-rollout
  #      `backfill_bft_release_page` validates and cleans all `nil`-gen rows);
  #   2. If the target sandbox is missing/deleting/deleted or another deleting
  #      sandbox holds `station_id`, leave `cmft_sandboxes` untouched and return
  #      `:ok` so old Comma never executes `Roster.remove` while zero CMFT
  #      privilege is granted;
  #   3. Otherwise record the binding UNSTAMPED (`bound_station_enrolled_at_us: nil`)
  #      and bump `profile_revision` atomically so new BFT grants zero CMFT
  #      privilege until post-rollout backfill/claim/re-enroll completes.
  defp register_legacy_in_flight_station(sandbox_id, station_id) do
    with {:ok, uuid} <- Ecto.UUID.cast(sandbox_id) do
      now = SystemsClock.timestamp(:utc_datetime_usec)

      case Repo.transaction(fn ->
             deleting_holder =
               from(s in CmftSandbox,
                 where: s.station_id == ^station_id and s.id != ^uuid and s.state == "deleting",
                 limit: 1,
                 lock: "FOR UPDATE"
               )
               |> Repo.one()

             target =
               Repo.one(from(s in CmftSandbox, where: s.id == ^uuid, lock: "FOR UPDATE"))

             cond do
               not is_nil(deleting_holder) ->
                 Logger.warning(
                   "cmft_legacy_in_flight_enroll_skipped_deleting_holder sandbox_id=#{sandbox_id} station_id=#{station_id}"
                 )

                 # Pre-cutover legacy 2-arg callers (running pre-upgrade Comma)
                 # call `Roster.remove/3` on ANY error returned here. Because
                 # pre-upgrade `SalixStore.Stations.admit/4` does not bump
                 # `enrolled_at`/`updated_at` on same-group same-version re-enroll,
                 # we must never guess whether a station row is brand-new vs
                 # existing; returning `:no_op` (`:ok`) without binding the
                 # deleting/deleted sandbox preserves existing stations while
                 # leaving any unbound station rejected by `verify_managed_station`.
                 :no_op

               is_nil(target) or target.state in ["deleting", "deleted"] ->
                 Logger.warning(
                   "cmft_legacy_in_flight_enroll_skipped_deleting_target sandbox_id=#{sandbox_id} station_id=#{station_id}"
                 )

                 :no_op

               true ->
                 cleared_rows =
                   from(s in CmftSandbox,
                     where:
                       s.station_id == ^station_id and s.id != ^uuid and
                         s.state not in ["deleting", "deleted"],
                     order_by: [asc: s.id],
                     lock: "FOR UPDATE"
                   )
                   |> Repo.all()

                 if cleared_rows != [] do
                   cleared_ids = Enum.map(cleared_rows, & &1.id)

                   from(s in CmftSandbox, where: s.id in ^cleared_ids)
                   |> Repo.update_all(
                     set: [
                       station_id: nil,
                       bound_station_enrolled_at_us: nil,
                       last_enroll_rollback: nil,
                       updated_at: now
                     ],
                     inc: [binding_seq: 1]
                   )
                 end

                 case target
                      |> CmftSandbox.changeset(%{
                        station_id: station_id,
                        bound_station_enrolled_at_us: nil,
                        binding_seq: (target.binding_seq || 0) + 1,
                        last_enroll_rollback: nil,
                        state:
                          if(target.state == "provisioning",
                            do: "running",
                            else: target.state
                          ),
                        last_synced_at: now
                      })
                      |> Repo.update() do
                   {:ok, _updated} ->
                     :bound_unstamped

                   {:error, _changeset} ->
                     Repo.rollback(:no_op)
                 end
             end
           end) do
        {:ok, _} ->
          :ok

        {:error, :no_op} ->
          :ok

        {:error, reason} when reason in [:sandbox_deleted, :station_deletion_in_progress] ->
          {:error, reason}

        {:error, _reason} ->
          :ok
      end
    else
      :error -> :ok
    end
  end

  @doc """
  Atomically consumes an optional `:enroll_token` (when supplied by upgraded
  Comma) and binds `station_id` + `enrolled_at_us` to `sandbox_id` inside one
  Postgres transaction, returning a rollback snapshot so downstream enrollment
  failures restore prior bindings intact and concurrent deleting conflicts
  never burn single-use invite tokens.
  """
  def register_managed_station_with_rollback(
        sandbox_id,
        station_id,
        enrolled_at_us \\ nil,
        opts \\ []
      )
      when is_binary(sandbox_id) and is_binary(station_id) and is_list(opts) do
    if not cmft_generation_gate_open?() do
      {:error, :cmft_rollout_pending}
    else
      with {:ok, uuid} <- Ecto.UUID.cast(sandbox_id) do
        now = SystemsClock.timestamp(:utc_datetime_usec)

        Repo.transaction(fn ->
          target_locked =
            case Repo.one(from(s in CmftSandbox, where: s.id == ^uuid, lock: "FOR UPDATE")) do
              nil ->
                Repo.rollback(:sandbox_not_found)

              %CmftSandbox{state: state} when state in ["deleting", "deleted"] ->
                Repo.rollback(:sandbox_deleted)

              %CmftSandbox{} = row ->
                row
            end

          # Reconcile ANY unconfirmed prior enrollment or standard_unregister
          # on `target_locked` BEFORE clearing other sandboxes or consuming the
          # incoming token so a second invite (B) can never overwrite an
          # uncommitted first invite (A)'s baseline or leak A's invite usage.
          sandbox = reconcile_pending_enroll_in_tx!(target_locked, now)

          deleting_holder =
            from(s in CmftSandbox,
              where: s.station_id == ^station_id and s.id != ^uuid and s.state == "deleting",
              limit: 1,
              lock: "FOR UPDATE"
            )
            |> Repo.one()

          if not is_nil(deleting_holder) do
            Repo.rollback(:station_deletion_in_progress)
          end

          initial_other_rows =
            from(s in CmftSandbox,
              where:
                s.station_id == ^station_id and s.id != ^uuid and
                  s.state not in ["deleting", "deleted"],
              order_by: [asc: s.id],
              lock: "FOR UPDATE"
            )
            |> Repo.all()

          reconciled_other_rows =
            Enum.map(initial_other_rows, &reconcile_pending_enroll_in_tx!(&1, now))

          # If reconciling an aborted cross-sandbox move restored `station_id`
          # back onto an earlier sandbox, lock and capture that true holder too
          # (and reject if that earlier holder is now deleting).
          if Enum.any?(reconciled_other_rows, &(&1.station_id != station_id)) do
            if Repo.exists?(
                 from(s in CmftSandbox,
                   where: s.station_id == ^station_id and s.id != ^uuid and s.state == "deleting"
                 )
               ) do
              Repo.rollback(:station_deletion_in_progress)
            end
          end

          other_rows =
            from(s in CmftSandbox,
              where:
                s.station_id == ^station_id and s.id != ^uuid and
                  s.state not in ["deleting", "deleted"],
              order_by: [asc: s.id],
              lock: "FOR UPDATE"
            )
            |> Repo.all()

          cleared_rows =
            Enum.map(other_rows, fn row ->
              %{
                id: row.id,
                station_id: row.station_id,
                bound_station_enrolled_at_us: row.bound_station_enrolled_at_us,
                delete_attempt_seq: row.delete_attempt_seq || 0,
                cleared_binding_seq: (row.binding_seq || 0) + 1
              }
            end)

          if cleared_rows != [] do
            cleared_ids = Enum.map(cleared_rows, & &1.id)

            from(s in CmftSandbox, where: s.id in ^cleared_ids)
            |> Repo.update_all(
              set: [
                station_id: nil,
                bound_station_enrolled_at_us: nil,
                applied_profile_revision: nil,
                profile_sync_error: nil,
                last_enroll_rollback: nil,
                updated_at: now
              ],
              inc: [binding_seq: 1]
            )
          end

          resolved_enrolled_at_us =
            case resolve_registration_enrolled_at_us(sandbox, station_id, enrolled_at_us) do
              {:ok, us} -> us
              {:error, reason} -> Repo.rollback(reason)
            end

          consumed_token_id =
            case Keyword.get(opts, :enroll_token) do
              %{
                tenant_id: tok_tid,
                group_id: tok_gid,
                token_id: tok_id,
                secret: tok_secret
              } ->
                consume_enroll_token_in_tx!(
                  sandbox,
                  tok_tid,
                  tok_gid,
                  tok_id,
                  tok_secret,
                  now
                )

              _ ->
                nil
            end

          target_prev = %{
            id: sandbox.id,
            station_id: sandbox.station_id,
            bound_station_enrolled_at_us: sandbox.bound_station_enrolled_at_us,
            state: sandbox.state,
            last_synced_at: sandbox.last_synced_at,
            delete_attempt_seq: sandbox.delete_attempt_seq || 0
          }

          next_binding_seq = (sandbox.binding_seq || 0) + 1
          next_state = if(sandbox.state == "provisioning", do: "running", else: sandbox.state)

          snapshot = %{
            applied_station_id: station_id,
            applied_enrolled_at_us: resolved_enrolled_at_us,
            enroll_xid: Keyword.get(opts, :enroll_xid),
            consumed_token_id: consumed_token_id,
            cleared: cleared_rows,
            target:
              Map.merge(target_prev, %{
                applied_binding_seq: next_binding_seq,
                applied_state: next_state,
                applied_last_synced_at: now
              })
          }

          case sandbox
               |> CmftSandbox.changeset(%{
                 station_id: station_id,
                 bound_station_enrolled_at_us: resolved_enrolled_at_us,
                 binding_seq: next_binding_seq,
                 applied_profile_revision: nil,
                 profile_sync_error: nil,
                 last_enroll_rollback: serialize_enroll_rollback(snapshot),
                 state: next_state,
                 last_synced_at: now
               })
               |> Repo.update() do
            {:ok, updated} ->
              put_in(snapshot, [:target, :applied_updated_at], updated.updated_at)

            {:error, %Ecto.Changeset{errors: errors}} ->
              if Keyword.has_key?(errors, :station_id) do
                Repo.rollback(:station_deletion_in_progress)
              else
                Repo.rollback(:invalid_sandbox_update)
              end
          end
        end)
      else
        :error -> {:error, :sandbox_not_found}
      end
    end
  end

  defp consume_enroll_token_in_tx!(sandbox, tenant_id, group_id, token_id, secret, now) do
    case Ecto.UUID.cast(token_id) do
      {:ok, tok_uuid} ->
        secret_hash = :crypto.hash(:sha256, secret)

        case Repo.one(from(t in CmftEnrollToken, where: t.id == ^tok_uuid, lock: "FOR UPDATE")) do
          %CmftEnrollToken{sandbox_id: sbx_id} = token when sbx_id == sandbox.id ->
            case check_enroll_token_valid(token, sandbox, tenant_id, group_id, secret_hash, now) do
              :ok ->
                {:ok, _} =
                  token
                  |> CmftEnrollToken.changeset(%{uses_count: token.uses_count + 1})
                  |> Repo.update()

                tok_uuid

              {:error, reason} ->
                Repo.rollback(reason)
            end

          _ ->
            Repo.rollback(:token_expired_or_used)
        end

      :error ->
        Repo.rollback(:token_expired_or_used)
    end
  end

  # Require the explicit generation-stamped 3-arg contract on live rosters
  # (`SalixStore.Stations`): legacy `main` Comma writers calling 2-arg
  # `register_managed_station/2` neither advance `enrolled_at` nor unregister
  # managed bindings on subsequent same-group ordinary re-enrollments, so
  # allowing them to stamp a binding would let a later ordinary re-enrollment
  # retain full CMFT access. Fail closed until the Comma writer is upgraded.
  defp resolve_registration_enrolled_at_us(_sandbox, _station_id, enrolled_at_us)
       when is_integer(enrolled_at_us) and enrolled_at_us > 0 do
    {:ok, enrolled_at_us}
  end

  defp resolve_registration_enrolled_at_us(%CmftSandbox{} = _sandbox, _station_id, nil) do
    roster_mod =
      SystemsRuntime.get_env(
        :bridge_for_teams_core,
        :cmft_station_roster_mod,
        SalixStore.Stations
      )

    if roster_mod == SalixStore.Stations do
      {:error, :enrollment_generation_required}
    else
      # Unit-test stub roster without live `salix_stations` timestamps.
      {:ok, nil}
    end
  end

  defp resolve_registration_enrolled_at_us(_sandbox, _station_id, _other),
    do: {:error, :invalid_request}

  @doc """
  Idempotent rollback by `(sandbox_id, station_id, enrolled_at_us)` for the
  durable `last_enroll_rollback` snapshot saved inside the BFT registration
  transaction. Used when the registration RPC response is lost or times out
  after BFT already committed.
  """
  def rollback_managed_station_enrollment(sandbox_id, station_id, enrolled_at_us)
      when is_binary(sandbox_id) and is_binary(station_id) do
    with {:ok, uuid} <- Ecto.UUID.cast(sandbox_id) do
      case Repo.get(CmftSandbox, uuid) do
        %CmftSandbox{last_enroll_rollback: %{} = saved} ->
          if saved["applied_station_id"] == station_id and
               saved["applied_enrolled_at_us"] == enrolled_at_us do
            case enroll_attempt_commit_status(station_id, enrolled_at_us, saved["enroll_xid"]) do
              :uncommitted ->
                restore_managed_station(deserialize_enroll_rollback(saved))

              :in_flight ->
                {:error, :enrollment_in_progress}

              :unavailable ->
                {:error, :station_roster_unavailable}

              :committed ->
                :ok
            end
          else
            :ok
          end

        _ ->
          :ok
      end
    else
      :error -> :ok
    end
  end

  def rollback_managed_station_enrollment(_sandbox_id, _station_id, _enrolled_at_us), do: :ok

  @doc """
  Clears the transient `last_enroll_rollback` metadata once Comma has committed
  the roster row and minted the Connector credential. Best-effort: even if this
  call is dropped, `salix_stations.enrolled_at` prevents invite reuse.
  """
  def confirm_managed_station_enrollment(sandbox_id, station_id, enrolled_at_us)
      when is_binary(sandbox_id) and is_binary(station_id) do
    with {:ok, uuid} <- Ecto.UUID.cast(sandbox_id) do
      base =
        from(s in CmftSandbox,
          where:
            s.id == ^uuid and s.station_id == ^station_id and not is_nil(s.last_enroll_rollback)
        )

      query =
        if is_integer(enrolled_at_us),
          do: from(s in base, where: s.bound_station_enrolled_at_us == ^enrolled_at_us),
          else: base

      Repo.update_all(query, set: [last_enroll_rollback: nil])
      :ok
    else
      :error -> :ok
    end
  rescue
    DBConnection.OwnershipError -> :ok
  end

  def confirm_managed_station_enrollment(_sandbox_id, _station_id, _enrolled_at_us), do: :ok

  def restore_managed_station(%{cleared: cleared_rows, target: target_prev} = snapshot)
      when is_list(cleared_rows) and is_map(target_prev) do
    now = SystemsClock.timestamp(:utc_datetime_usec)
    applied_station_id = Map.get(snapshot, :applied_station_id)
    applied_enrolled_at_us = Map.get(snapshot, :applied_enrolled_at_us)
    applied_binding_seq = Map.get(target_prev, :applied_binding_seq)
    consumed_token_id = Map.get(snapshot, :consumed_token_id)

    _ =
      Repo.transaction(fn ->
        case Repo.one(from(s in CmftSandbox, where: s.id == ^target_prev.id, lock: "FOR UPDATE")) do
          %CmftSandbox{} = current ->
            seq_matches? =
              case Map.get(target_prev, :delete_attempt_seq) do
                seq when is_integer(seq) -> (current.delete_attempt_seq || 0) == seq
                _ -> true
              end

            binding_seq_matches? =
              case applied_binding_seq do
                seq when is_integer(seq) -> (current.binding_seq || 0) == seq
                _ -> true
              end

            # Fence strictly on binding-owned fields (`station_id`,
            # `bound_station_enrolled_at_us`, `binding_seq`, `state`, and
            # `delete_attempt_seq`) — NEVER `last_synced_at` or `profile_revision` —
            # so concurrent `sync_sandbox/1` OR admin profile edits cannot block
            # rollback or invite refund, while retrying `restore_managed_station/1`
            # stays idempotent because rollback itself bumps `binding_seq`.
            same_applied_bind? =
              current.state not in ["deleting", "deleted"] and seq_matches? and
                binding_seq_matches? and
                (is_nil(applied_station_id) or current.station_id == applied_station_id) and
                (not Map.has_key?(snapshot, :applied_enrolled_at_us) or
                   current.bound_station_enrolled_at_us == applied_enrolled_at_us)

            {restored_station_id, restored_enrolled_us} =
              if is_binary(target_prev.station_id) and
                   station_bound_elsewhere?(target_prev.station_id, current.id) do
                {nil, nil}
              else
                {target_prev.station_id, Map.get(target_prev, :bound_station_enrolled_at_us)}
              end

            set_fields =
              []
              |> then(fn acc ->
                if same_applied_bind? do
                  [
                    {:station_id, restored_station_id},
                    {:bound_station_enrolled_at_us, restored_enrolled_us},
                    {:binding_seq, (current.binding_seq || 0) + 1},
                    {:applied_profile_revision, nil},
                    {:profile_sync_error, nil},
                    {:last_enroll_rollback, nil}
                    | acc
                  ]
                else
                  acc
                end
              end)
              |> then(fn acc ->
                if same_applied_bind? and current.state == Map.get(target_prev, :applied_state),
                  do: [{:state, target_prev.state} | acc],
                  else: acc
              end)
              |> then(fn acc ->
                if same_applied_bind? and
                     current.last_synced_at == Map.get(target_prev, :applied_last_synced_at),
                   do: [{:last_synced_at, target_prev.last_synced_at} | acc],
                   else: acc
              end)

            if set_fields != [] do
              from(s in CmftSandbox, where: s.id == ^current.id)
              |> Repo.update_all(set: [{:updated_at, now} | set_fields])
            end

            if same_applied_bind? and is_binary(consumed_token_id) do
              refund_enroll_token_in_tx(consumed_token_id)
            end

            same_applied_bind?

          nil ->
            false
        end

        restore_cleared_sandbox_rows(cleared_rows, now)
      end)

    :ok
  end

  def restore_managed_station(%{cleared: cleared_rows} = snap) when is_list(cleared_rows) do
    if Map.has_key?(snap, :enroll_xid) or Map.has_key?(snap, :target_enrolled_at_us) do
      target_us = Map.get(snap, :target_enrolled_at_us)
      enroll_xid = Map.get(snap, :enroll_xid)
      opts = if is_binary(enroll_xid), do: [enroll_xid: enroll_xid], else: []

      cleared_rows
      |> Enum.map(& &1.station_id)
      |> Enum.filter(&is_binary/1)
      |> Enum.uniq()
      |> Enum.reduce_while(:ok, fn station_id, :ok ->
        case rollback_standard_unregister(station_id, target_us, opts) do
          :ok -> {:cont, :ok}
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end)
    else
      now = SystemsClock.timestamp(:utc_datetime_usec)

      Repo.transaction(fn ->
        restore_cleared_sandbox_rows(cleared_rows, now)
      end)

      :ok
    end
  end

  def restore_managed_station(_snapshot), do: :ok

  defp refund_enroll_token_in_tx(token_id) when is_binary(token_id) do
    case Repo.one(from(t in CmftEnrollToken, where: t.id == ^token_id, lock: "FOR UPDATE")) do
      %CmftEnrollToken{uses_count: count} = token when is_integer(count) and count > 0 ->
        _ =
          token
          |> CmftEnrollToken.changeset(%{uses_count: count - 1})
          |> Repo.update()

        :ok

      _ ->
        :ok
    end
  end

  defp aborted_enroll_reclaim_status(
         %CmftSandbox{last_enroll_rollback: %{} = saved} = sandbox,
         %CmftEnrollToken{} = token,
         station_id,
         tenant_id,
         group_id,
         secret_hash,
         now
       ) do
    basic_valid? =
      sandbox.state not in ["deleting", "deleted"] and
        token.tenant_id == tenant_id and
        token.group_id == group_id and
        token.sandbox_id == sandbox.id and
        Plug.Crypto.secure_compare(token.secret_hash, secret_hash) and
        DateTime.compare(now, token.expires_at) == :lt

    matches_saved? =
      saved["applied_station_id"] == station_id and
        saved["consumed_token_id"] == token.id and
        (sandbox.binding_seq || 0) == saved["applied_binding_seq"] and
        sandbox.station_id == station_id and
        sandbox.bound_station_enrolled_at_us == saved["applied_enrolled_at_us"]

    if basic_valid? and matches_saved? do
      case enroll_attempt_commit_status(
             station_id,
             saved["applied_enrolled_at_us"],
             saved["enroll_xid"]
           ) do
        :uncommitted -> :reclaimable
        :in_flight -> {:error, :enrollment_in_progress}
        :unavailable -> {:error, :station_roster_unavailable}
        :committed -> :not_reclaimable
      end
    else
      :not_reclaimable
    end
  end

  defp aborted_enroll_reclaim_status(_, _, _, _, _, _, _), do: :not_reclaimable

  # Determines whether an enrollment attempt at `applied_enrolled_at_us`
  # committed in `salix_stations`. `salix_stations` soft-deletes on remove
  # (`removed_at` set, `enrolled_at` preserved) and advances `enrolled_at`
  # monotonically on re-enroll, so ANY persisted row (active OR soft-deleted)
  # with `enrolled_at >= applied_enrolled_at_us` proves the attempt committed
  # (or was superseded by a later commit) and MUST NEVER be refunded.
  defp enroll_attempt_commit_status(station_id, applied_enrolled_at_us, enroll_xid)
       when is_binary(station_id) and is_integer(applied_enrolled_at_us) do
    roster_mod =
      SystemsRuntime.get_env(
        :bridge_for_teams_core,
        :cmft_station_roster_mod,
        SalixStore.Stations
      )

    case fetch_enroll_attempt_status(roster_mod, station_id, applied_enrolled_at_us, enroll_xid) do
      {:ok, status} when status in [:in_flight, :committed, :uncommitted] ->
        status

      :not_supported ->
        # Narrow unit-test stub that does not export `enroll_attempt_status/2,3`.
        case fetch_persistent_roster_row(roster_mod, station_id) do
          {:ok, %{enrolled_at: %DateTime{} = ea}} ->
            if DateTime.to_unix(ea, :microsecond) >= applied_enrolled_at_us,
              do: :committed,
              else: :uncommitted

          {:error, :not_found} ->
            :uncommitted

          {:error, :station_removed} ->
            :committed

          _ ->
            :unavailable
        end

      # Fail CLOSED on any probe error, timeout, unreachable peer, or missing
      # production export: never fall back to a plain committed roster read that
      # cannot see an in-flight Salix transaction.
      _ ->
        :unavailable
    end
  end

  defp enroll_attempt_commit_status(_station_id, _applied_enrolled_at_us, _enroll_xid),
    do: :unavailable

  defp fetch_enroll_attempt_status(
         SalixStore.Stations,
         station_id,
         applied_enrolled_at_us,
         enroll_xid
       ) do
    cond do
      Code.ensure_loaded?(SalixStore.Stations) and
        function_exported?(SalixStore.Stations, :enroll_attempt_status, 3) and
          not is_nil(SystemsRuntime.Proc.whereis(SalixStore.Repo)) ->
        run_committed_salix_read(fn ->
          SalixStore.Stations.enroll_attempt_status(
            station_id,
            applied_enrolled_at_us,
            enroll_xid
          )
        end)

      Code.ensure_loaded?(SalixStore.Stations) and
        function_exported?(SalixStore.Stations, :enroll_attempt_status, 2) and
          not is_nil(SystemsRuntime.Proc.whereis(SalixStore.Repo)) ->
        run_committed_salix_read(fn ->
          SalixStore.Stations.enroll_attempt_status(station_id, applied_enrolled_at_us)
        end)

      peer = find_salix_store_peer() ->
        cond do
          :erpc.call(
            peer,
            :erlang,
            :function_exported,
            [SalixStore.Stations, :enroll_attempt_status, 3],
            3_000
          ) == true ->
            :erpc.call(
              peer,
              SalixStore.Stations,
              :enroll_attempt_status,
              [station_id, applied_enrolled_at_us, enroll_xid],
              5_000
            )

          is_nil(enroll_xid) and
              :erpc.call(
                peer,
                :erlang,
                :function_exported,
                [SalixStore.Stations, :enroll_attempt_status, 2],
                3_000
              ) == true ->
            :erpc.call(
              peer,
              SalixStore.Stations,
              :enroll_attempt_status,
              [station_id, applied_enrolled_at_us],
              5_000
            )

          true ->
            {:error, :unavailable}
        end

      true ->
        {:error, :unavailable}
    end
  rescue
    _ -> {:error, :unavailable}
  catch
    _, _ -> {:error, :unavailable}
  end

  defp fetch_enroll_attempt_status(roster_mod, station_id, applied_enrolled_at_us, enroll_xid) do
    cond do
      function_exported?(roster_mod, :enroll_attempt_status, 3) ->
        case roster_mod.enroll_attempt_status(station_id, applied_enrolled_at_us, enroll_xid) do
          {:ok, status} when status in [:in_flight, :committed, :uncommitted] -> {:ok, status}
          _ -> {:error, :unavailable}
        end

      function_exported?(roster_mod, :enroll_attempt_status, 2) ->
        case roster_mod.enroll_attempt_status(station_id, applied_enrolled_at_us) do
          {:ok, status} when status in [:in_flight, :committed, :uncommitted] -> {:ok, status}
          _ -> {:error, :unavailable}
        end

      true ->
        :not_supported
    end
  rescue
    _ -> {:error, :unavailable}
  catch
    _, _ -> {:error, :unavailable}
  end

  defp station_bound_elsewhere?(station_id, exclude_sandbox_id) when is_binary(station_id) do
    Repo.exists?(
      from(s in CmftSandbox,
        where: s.station_id == ^station_id and s.id != ^exclude_sandbox_id
      )
    )
  end

  defp station_bound_elsewhere?(_, _), do: false

  defp reconcile_pending_enroll_in_tx!(%CmftSandbox{last_enroll_rollback: nil} = sandbox, _now),
    do: sandbox

  defp reconcile_pending_enroll_in_tx!(
         %CmftSandbox{
           last_enroll_rollback: %{"kind" => "standard_unregister"} = saved
         } = sandbox,
         now
       ) do
    still_matches? =
      is_nil(sandbox.station_id) and
        (sandbox.binding_seq || 0) == saved["cleared_binding_seq"] and
        (sandbox.delete_attempt_seq || 0) == saved["delete_attempt_seq"]

    cond do
      not still_matches? ->
        clear_last_enroll_rollback_in_tx!(sandbox, now)

      is_integer(saved["target_enrolled_at_us"]) ->
        case enroll_attempt_commit_status(
               saved["station_id"],
               saved["target_enrolled_at_us"],
               saved["enroll_xid"]
             ) do
          :in_flight ->
            Repo.rollback(:enrollment_in_progress)

          :uncommitted ->
            if station_bound_elsewhere?(saved["station_id"], sandbox.id) do
              clear_last_enroll_rollback_in_tx!(sandbox, now)
            else
              next_seq = (sandbox.binding_seq || 0) + 1

              {:ok, restored} =
                sandbox
                |> CmftSandbox.changeset(%{
                  station_id: saved["station_id"],
                  bound_station_enrolled_at_us: saved["bound_station_enrolled_at_us"],
                  binding_seq: next_seq,
                  applied_profile_revision: nil,
                  profile_sync_error: nil,
                  last_enroll_rollback: nil,
                  updated_at: now
                })
                |> Repo.update()

              restored
            end

          :committed ->
            next_seq = (sandbox.binding_seq || 0) + 1

            from(s in CmftSandbox, where: s.id == ^sandbox.id)
            |> Repo.update_all(
              set: [binding_seq: next_seq, last_enroll_rollback: nil, updated_at: now]
            )

            %{sandbox | binding_seq: next_seq, last_enroll_rollback: nil}

          :unavailable ->
            Repo.rollback(:station_roster_unavailable)
        end

      true ->
        clear_last_enroll_rollback_in_tx!(sandbox, now)
    end
  end

  defp reconcile_pending_enroll_in_tx!(
         %CmftSandbox{last_enroll_rollback: %{"target" => _} = saved} = sandbox,
         now
       ) do
    matches_saved? =
      (sandbox.binding_seq || 0) == saved["applied_binding_seq"] and
        sandbox.station_id == saved["applied_station_id"] and
        sandbox.bound_station_enrolled_at_us == saved["applied_enrolled_at_us"]

    if not matches_saved? do
      clear_last_enroll_rollback_in_tx!(sandbox, now)
    else
      case enroll_attempt_commit_status(
             saved["applied_station_id"],
             saved["applied_enrolled_at_us"],
             saved["enroll_xid"]
           ) do
        :in_flight ->
          Repo.rollback(:enrollment_in_progress)

        :uncommitted ->
          deserialized = deserialize_enroll_rollback(saved)
          target_prev = deserialized.target
          next_seq = (sandbox.binding_seq || 0) + 1

          next_state =
            if sandbox.state == Map.get(target_prev, :applied_state),
              do: target_prev.state,
              else: sandbox.state

          next_synced =
            if sandbox.last_synced_at == Map.get(target_prev, :applied_last_synced_at),
              do: target_prev.last_synced_at,
              else: sandbox.last_synced_at

          {restored_target_station_id, restored_target_enrolled_us} =
            if is_binary(target_prev.station_id) and
                 station_bound_elsewhere?(target_prev.station_id, sandbox.id) do
              {nil, nil}
            else
              {target_prev.station_id, Map.get(target_prev, :bound_station_enrolled_at_us)}
            end

          # Release/restore the target row FIRST so `applied_station_id` is freed
          # from `cmft_sandboxes_station_id_unique_idx` BEFORE restoring any prior
          # sandbox in `deserialized.cleared` (cross-sandbox move rollback).
          {:ok, restored} =
            sandbox
            |> CmftSandbox.changeset(%{
              station_id: restored_target_station_id,
              bound_station_enrolled_at_us: restored_target_enrolled_us,
              binding_seq: next_seq,
              applied_profile_revision: nil,
              profile_sync_error: nil,
              last_enroll_rollback: nil,
              state: next_state,
              last_synced_at: next_synced
            })
            |> Repo.update()

          restore_cleared_sandbox_rows(deserialized.cleared, now)

          if is_binary(deserialized.consumed_token_id) do
            refund_enroll_token_in_tx(deserialized.consumed_token_id)
          end

          restored

        :committed ->
          clear_last_enroll_rollback_in_tx!(sandbox, now)

        :unavailable ->
          Repo.rollback(:station_roster_unavailable)
      end
    end
  end

  defp reconcile_pending_enroll_in_tx!(%CmftSandbox{} = sandbox, now),
    do: clear_last_enroll_rollback_in_tx!(sandbox, now)

  defp clear_last_enroll_rollback_in_tx!(%CmftSandbox{} = sandbox, now) do
    from(s in CmftSandbox, where: s.id == ^sandbox.id)
    |> Repo.update_all(set: [last_enroll_rollback: nil, updated_at: now])

    %{sandbox | last_enroll_rollback: nil}
  end

  defp serialize_enroll_rollback(%{target: target, cleared: cleared} = snap) do
    %{
      "applied_station_id" => snap.applied_station_id,
      "applied_enrolled_at_us" => snap.applied_enrolled_at_us,
      "enroll_xid" => Map.get(snap, :enroll_xid),
      "applied_binding_seq" => target.applied_binding_seq,
      "consumed_token_id" => snap.consumed_token_id,
      "target" => %{
        "id" => target.id,
        "station_id" => target.station_id,
        "bound_station_enrolled_at_us" => target.bound_station_enrolled_at_us,
        "state" => target.state,
        "last_synced_at" => encode_optional_dt(target.last_synced_at),
        "delete_attempt_seq" => target.delete_attempt_seq,
        "applied_binding_seq" => target.applied_binding_seq,
        "applied_state" => target.applied_state,
        "applied_last_synced_at" => encode_optional_dt(target.applied_last_synced_at)
      },
      "cleared" =>
        Enum.map(cleared, fn row ->
          %{
            "id" => row.id,
            "station_id" => row.station_id,
            "bound_station_enrolled_at_us" => row.bound_station_enrolled_at_us,
            "delete_attempt_seq" => row.delete_attempt_seq,
            "cleared_binding_seq" => row.cleared_binding_seq
          }
        end)
    }
  end

  defp deserialize_enroll_rollback(%{"target" => t} = saved) do
    %{
      applied_station_id: saved["applied_station_id"],
      applied_enrolled_at_us: saved["applied_enrolled_at_us"],
      consumed_token_id: saved["consumed_token_id"],
      target: %{
        id: t["id"],
        station_id: t["station_id"],
        bound_station_enrolled_at_us: t["bound_station_enrolled_at_us"],
        state: t["state"],
        last_synced_at: decode_optional_dt(t["last_synced_at"]),
        delete_attempt_seq: t["delete_attempt_seq"],
        applied_binding_seq: t["applied_binding_seq"] || saved["applied_binding_seq"],
        applied_state: t["applied_state"],
        applied_last_synced_at: decode_optional_dt(t["applied_last_synced_at"])
      },
      cleared:
        Enum.map(saved["cleared"] || [], fn row ->
          %{
            id: row["id"],
            station_id: row["station_id"],
            bound_station_enrolled_at_us: row["bound_station_enrolled_at_us"],
            delete_attempt_seq: row["delete_attempt_seq"],
            cleared_binding_seq: row["cleared_binding_seq"]
          }
        end)
    }
  end

  defp encode_optional_dt(%DateTime{} = dt), do: DateTime.to_iso8601(dt)
  defp encode_optional_dt(_), do: nil

  defp decode_optional_dt(iso) when is_binary(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, dt, _} -> dt
      _ -> nil
    end
  end

  defp decode_optional_dt(_), do: nil

  defp restore_cleared_sandbox_rows(cleared_rows, now) do
    Enum.each(cleared_rows, fn prev ->
      # Guard restoration strictly on binding-owned fields (`station_id`,
      # `bound_station_enrolled_at_us`, `binding_seq`, `state`, and
      # `delete_attempt_seq`) rather than `profile_revision`/`last_synced_at`,
      # and bump `binding_seq` on restore so the restored station's next status
      # report is accepted monotonically.
      base =
        from(s in CmftSandbox,
          where:
            s.id == ^prev.id and is_nil(s.station_id) and is_nil(s.bound_station_enrolled_at_us) and
              s.state not in ["deleting", "deleted"]
        )

      query =
        base
        |> then(fn q ->
          case Map.get(prev, :delete_attempt_seq) do
            seq when is_integer(seq) ->
              from(s in q, where: s.delete_attempt_seq == ^seq)

            _ ->
              q
          end
        end)
        |> then(fn q ->
          case Map.get(prev, :cleared_binding_seq) do
            seq when is_integer(seq) ->
              from(s in q, where: s.binding_seq == ^seq)

            _ ->
              q
          end
        end)

      if not station_bound_elsewhere?(prev.station_id, prev.id) do
        Repo.update_all(query,
          set: [
            station_id: prev.station_id,
            bound_station_enrolled_at_us: Map.get(prev, :bound_station_enrolled_at_us),
            last_enroll_rollback: nil,
            updated_at: now
          ],
          inc: [binding_seq: 1]
        )
      else
        Repo.update_all(query,
          set: [
            last_enroll_rollback: nil,
            updated_at: now
          ]
        )
      end
    end)
  end

  @doc """
  Unregisters any live (non-deleting, non-deleted) CMFT sandbox binding for
  `station_id` and returns a rollback snapshot capturing every cleared row so a
  downstream connector-mint failure can restore the prior CMFT binding cleanly
  without rotating S3 credentials first.

  Sandboxes in `"deleting"` state retain their `station_id` reference so a
  subsequent `delete_sandbox/1` retry still performs roster cleanup (or stays
  fail-closed on unmarked legacy rows) regardless of whether ordinary re-enroll
  fails or succeeds.
  """
  def unregister_managed_station_with_rollback(
        station_id,
        target_enrolled_at_us \\ nil,
        opts \\ []
      )

  def unregister_managed_station_with_rollback(station_id, target_enrolled_at_us, opts)
      when is_binary(station_id) and is_list(opts) do
    now = SystemsClock.timestamp(:utc_datetime_usec)
    enroll_xid = Keyword.get(opts, :enroll_xid)

    Repo.transaction(fn ->
      initial_rows =
        from(s in CmftSandbox,
          where: s.station_id == ^station_id and s.state not in ["deleting", "deleted"],
          order_by: [asc: s.id],
          lock: "FOR UPDATE"
        )
        |> Repo.all()

      reconciled_rows =
        Enum.map(initial_rows, &reconcile_pending_enroll_in_tx!(&1, now))

      rows =
        if Enum.any?(reconciled_rows, &(&1.station_id != station_id)) do
          from(s in CmftSandbox,
            where: s.station_id == ^station_id and s.state not in ["deleting", "deleted"],
            order_by: [asc: s.id],
            lock: "FOR UPDATE"
          )
          |> Repo.all()
        else
          Enum.filter(
            reconciled_rows,
            &(&1.station_id == station_id and &1.state not in ["deleting", "deleted"])
          )
        end

      if rows == [] do
        # Retry recovery: if an earlier ordinary-enroll unregister committed in
        # Postgres but its reply was dropped (or rollback RPC failed), reconcile
        # the persisted snapshot via Salix's authoritative attempt status:
        #   - :in_flight   -> fail closed (:enrollment_in_progress), never race
        #   - :committed   -> prior ordinary enroll succeeded; clear stale record
        #   - :uncommitted -> prior ordinary enroll aborted; re-stamp with the new
        #                     attempt's `target_enrolled_at_us` (e.g. 400 -> 500)
        #                     and return the original baseline snapshot!
        pending_rows =
          from(s in CmftSandbox,
            where:
              is_nil(s.station_id) and s.state not in ["deleting", "deleted"] and
                fragment(
                  "?->>'kind' = 'standard_unregister' AND ?->>'station_id' = ?",
                  s.last_enroll_rollback,
                  s.last_enroll_rollback,
                  ^station_id
                ),
            order_by: [asc: s.id],
            lock: "FOR UPDATE"
          )
          |> Repo.all()

        recovered =
          Enum.flat_map(pending_rows, fn s ->
            saved = s.last_enroll_rollback || %{}

            still_matches? =
              (s.binding_seq || 0) == saved["cleared_binding_seq"] and
                (s.delete_attempt_seq || 0) == saved["delete_attempt_seq"]

            if not still_matches? do
              clear_last_enroll_rollback_in_tx!(s, now)
              []
            else
              saved_target_us = saved["target_enrolled_at_us"]

              status =
                if is_integer(saved_target_us) do
                  enroll_attempt_commit_status(station_id, saved_target_us, saved["enroll_xid"])
                else
                  :uncommitted
                end

              case status do
                :in_flight ->
                  Repo.rollback(:enrollment_in_progress)

                :unavailable ->
                  Repo.rollback(:station_roster_unavailable)

                :committed ->
                  clear_last_enroll_rollback_in_tx!(s, now)
                  []

                :uncommitted ->
                  next_target_us =
                    if is_integer(target_enrolled_at_us),
                      do: target_enrolled_at_us,
                      else: saved_target_us

                  # Always bump `binding_seq` when a new attempt takes over an
                  # aborted `standard_unregister` record so any delayed rollback
                  # snapshot from the prior attempt (`cleared_binding_seq`) is
                  # permanently fenced out!
                  next_seq = (s.binding_seq || 0) + 1

                  restamped =
                    saved
                    |> Map.put("target_enrolled_at_us", next_target_us)
                    |> Map.put("enroll_xid", enroll_xid)
                    |> Map.put("cleared_binding_seq", next_seq)

                  from(x in CmftSandbox, where: x.id == ^s.id)
                  |> Repo.update_all(
                    set: [
                      binding_seq: next_seq,
                      last_enroll_rollback: restamped,
                      updated_at: now
                    ]
                  )

                  [
                    %{
                      id: s.id,
                      station_id: saved["station_id"],
                      bound_station_enrolled_at_us: saved["bound_station_enrolled_at_us"],
                      delete_attempt_seq: saved["delete_attempt_seq"],
                      cleared_binding_seq: next_seq
                    }
                  ]
              end
            end
          end)

        if recovered == [],
          do: nil,
          else: %{
            cleared: recovered,
            target_enrolled_at_us: target_enrolled_at_us,
            enroll_xid: enroll_xid
          }
      else
        cleared =
          Enum.map(rows, fn row ->
            next_seq = (row.binding_seq || 0) + 1

            persisted = %{
              "kind" => "standard_unregister",
              "id" => row.id,
              "station_id" => row.station_id,
              "bound_station_enrolled_at_us" => row.bound_station_enrolled_at_us,
              "delete_attempt_seq" => row.delete_attempt_seq || 0,
              "cleared_binding_seq" => next_seq,
              "target_enrolled_at_us" => target_enrolled_at_us,
              "enroll_xid" => enroll_xid
            }

            from(s in CmftSandbox, where: s.id == ^row.id)
            |> Repo.update_all(
              set: [
                station_id: nil,
                bound_station_enrolled_at_us: nil,
                applied_profile_revision: nil,
                profile_sync_error: nil,
                binding_seq: next_seq,
                last_enroll_rollback: persisted,
                updated_at: now
              ]
            )

            %{
              id: row.id,
              station_id: row.station_id,
              bound_station_enrolled_at_us: row.bound_station_enrolled_at_us,
              delete_attempt_seq: row.delete_attempt_seq || 0,
              cleared_binding_seq: next_seq
            }
          end)

        %{
          cleared: cleared,
          target_enrolled_at_us: target_enrolled_at_us,
          enroll_xid: enroll_xid
        }
      end
    end)
  rescue
    DBConnection.OwnershipError -> {:ok, nil}
  end

  def unregister_managed_station_with_rollback(_station_id, _target_enrolled_at_us, _opts),
    do: {:ok, nil}

  @doc """
  Restores any CMFT sandbox bindings cleared by an aborted ordinary enrollment
  (`standard_unregister`) whose RPC reply was lost, fenced on `binding_seq`,
  `delete_attempt_seq`, and Salix uncommitted status.
  """
  def rollback_standard_unregister(
        station_id,
        target_enrolled_at_us \\ nil,
        opts \\ []
      )

  def rollback_standard_unregister(station_id, target_enrolled_at_us, opts)
      when is_binary(station_id) and is_list(opts) do
    now = SystemsClock.timestamp(:utc_datetime_usec)
    expected_xid = Keyword.get(opts, :enroll_xid)

    case Repo.transaction(fn ->
           pending =
             from(s in CmftSandbox,
               where:
                 is_nil(s.station_id) and s.state not in ["deleting", "deleted"] and
                   fragment(
                     "?->>'kind' = 'standard_unregister' AND ?->>'station_id' = ?",
                     s.last_enroll_rollback,
                     s.last_enroll_rollback,
                     ^station_id
                   ),
               order_by: [asc: s.id],
               lock: "FOR UPDATE"
             )
             |> Repo.all()

           rows =
             Enum.flat_map(pending, fn s ->
               saved = s.last_enroll_rollback || %{}
               saved_target_us = saved["target_enrolled_at_us"]
               saved_xid = saved["enroll_xid"]

               matches_op? =
                 (s.binding_seq || 0) == saved["cleared_binding_seq"] and
                   (s.delete_attempt_seq || 0) == saved["delete_attempt_seq"] and
                   (is_nil(target_enrolled_at_us) or saved_target_us == target_enrolled_at_us) and
                   (is_nil(expected_xid) or is_nil(saved_xid) or saved_xid == expected_xid)

               if not matches_op? do
                 []
               else
                 check_us = target_enrolled_at_us || saved_target_us
                 check_xid = expected_xid || saved_xid

                 status =
                   if is_integer(check_us),
                     do: enroll_attempt_commit_status(station_id, check_us, check_xid),
                     else: :uncommitted

                 case status do
                   :uncommitted ->
                     [
                       %{
                         id: s.id,
                         station_id: saved["station_id"],
                         bound_station_enrolled_at_us: saved["bound_station_enrolled_at_us"],
                         delete_attempt_seq: saved["delete_attempt_seq"],
                         cleared_binding_seq: saved["cleared_binding_seq"]
                       }
                     ]

                   :committed ->
                     clear_last_enroll_rollback_in_tx!(s, now)
                     []

                   :in_flight ->
                     Repo.rollback(:enrollment_in_progress)

                   :unavailable ->
                     Repo.rollback(:station_roster_unavailable)
                 end
               end
             end)

           restore_cleared_sandbox_rows(rows, now)
         end) do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  rescue
    DBConnection.OwnershipError -> :ok
  end

  def rollback_standard_unregister(_station_id, _target_enrolled_at_us, _opts), do: :ok

  @doc """
  Clears the persisted `standard_unregister` rollback record once `Roster.admit`
  has durably committed in `SalixStore.Repo`.
  """
  def confirm_standard_unregister(station_id, target_enrolled_at_us \\ nil)

  def confirm_standard_unregister(station_id, target_enrolled_at_us)
      when is_binary(station_id) do
    now = SystemsClock.timestamp(:utc_datetime_usec)

    Repo.transaction(fn ->
      from(s in CmftSandbox,
        where:
          fragment(
            "?->>'kind' = 'standard_unregister' AND ?->>'station_id' = ?",
            s.last_enroll_rollback,
            s.last_enroll_rollback,
            ^station_id
          ),
        lock: "FOR UPDATE"
      )
      |> Repo.all()
      |> Enum.each(fn s ->
        saved = s.last_enroll_rollback || %{}

        if is_nil(target_enrolled_at_us) or
             saved["target_enrolled_at_us"] == target_enrolled_at_us do
          from(x in CmftSandbox, where: x.id == ^s.id)
          |> Repo.update_all(
            set: [last_enroll_rollback: nil, updated_at: now],
            inc: [binding_seq: 1]
          )
        end
      end)
    end)

    :ok
  rescue
    DBConnection.OwnershipError -> :ok
  end

  def confirm_standard_unregister(_station_id, _target_enrolled_at_us), do: :ok

  def unregister_managed_station(station_id, expected_enrolled_at_us \\ nil)
      when is_binary(station_id) do
    now = SystemsClock.timestamp(:utc_datetime_usec)

    if is_integer(expected_enrolled_at_us) and expected_enrolled_at_us > 0 do
      # Exact generation match: ONLY clear bindings whose persisted
      # `bound_station_enrolled_at_us` matches the retired generation so neither
      # a newer re-enrollment nor an unmarked row is ever cleared by a delayed remove.
      from(s in CmftSandbox,
        where:
          s.station_id == ^station_id and
            s.bound_station_enrolled_at_us == ^expected_enrolled_at_us and
            s.state not in ["deleting", "deleted"]
      )
      |> Repo.update_all(
        set: [
          station_id: nil,
          bound_station_enrolled_at_us: nil,
          last_enroll_rollback: nil,
          updated_at: now
        ],
        inc: [binding_seq: 1]
      )
    else
      from(s in CmftSandbox,
        where: s.station_id == ^station_id and s.state not in ["deleting", "deleted"]
      )
      |> Repo.update_all(
        set: [
          station_id: nil,
          bound_station_enrolled_at_us: nil,
          last_enroll_rollback: nil,
          updated_at: now
        ],
        inc: [binding_seq: 1]
      )
    end

    :ok
  rescue
    DBConnection.OwnershipError -> :ok
  end

  def unregister_managed_station_outside_group(station_id, group_id)
      when is_binary(station_id) and is_binary(group_id) do
    now = SystemsClock.timestamp(:utc_datetime_usec)

    from(s in CmftSandbox,
      where:
        s.station_id == ^station_id and s.salix_group_id != ^group_id and
          s.state not in ["deleting", "deleted"]
    )
    |> Repo.update_all(
      set: [
        station_id: nil,
        bound_station_enrolled_at_us: nil,
        last_enroll_rollback: nil,
        updated_at: now
      ],
      inc: [binding_seq: 1]
    )

    :ok
  end

  @backfill_default_page_size 100

  @doc """
  Explicitly claims ownership of a pre-upgrade `cmft_sandboxes` row whose
  `bound_station_enrolled_at_us` is still `nil`, once independent ownership
  evidence identifies `(expected_station_id, expected_enrolled_at_us)`.

  Verifies against the persistent `salix_stations` roster row (without failing
  on temporarily deactivated projects) that `expected_station_id` is not removed,
  belongs to the sandbox's `(salix_tenant_id, salix_group_id)`, and currently has
  `enrolled_at == expected_enrolled_at_us`.
  """
  @spec claim_legacy_station_binding(String.t(), String.t(), pos_integer()) ::
          :ok | {:error, term()}
  def claim_legacy_station_binding(sandbox_id, expected_station_id, expected_enrolled_at_us)
      when is_binary(sandbox_id) and is_binary(expected_station_id) and
             is_integer(expected_enrolled_at_us) and expected_enrolled_at_us > 0 do
    if not cmft_generation_gate_open?() do
      {:error, :cmft_rollout_pending}
    else
      roster_mod =
        SystemsRuntime.get_env(
          :bridge_for_teams_core,
          :cmft_station_roster_mod,
          SalixStore.Stations
        )

      with {:ok, uuid} <- Ecto.UUID.cast(sandbox_id) do
        now = SystemsClock.timestamp(:utc_datetime_usec)

        Repo.transaction(fn ->
          case Repo.one(from(s in CmftSandbox, where: s.id == ^uuid, lock: "FOR UPDATE")) do
            nil ->
              Repo.rollback(:not_found)

            %CmftSandbox{state: "deleted"} ->
              Repo.rollback(:sandbox_deleted)

            %CmftSandbox{station_id: sid} when sid != expected_station_id ->
              Repo.rollback(:station_mismatch)

            %CmftSandbox{bound_station_enrolled_at_us: ^expected_enrolled_at_us} ->
              :ok

            %CmftSandbox{bound_station_enrolled_at_us: other} when is_integer(other) ->
              Repo.rollback(:station_generation_mismatch)

            %CmftSandbox{} = sb ->
              case fetch_persistent_roster_row(roster_mod, expected_station_id) do
                {:ok,
                 %{
                   removed_at: nil,
                   tenant_id: tid,
                   group_id: gid,
                   enrolled_at: %DateTime{} = enrolled_at
                 }}
                when tid == sb.salix_tenant_id and gid == sb.salix_group_id ->
                  if DateTime.to_unix(enrolled_at, :microsecond) == expected_enrolled_at_us do
                    from(s in CmftSandbox,
                      where:
                        s.id == ^sb.id and s.station_id == ^expected_station_id and
                          is_nil(s.bound_station_enrolled_at_us)
                    )
                    |> Repo.update_all(
                      set: [
                        bound_station_enrolled_at_us: expected_enrolled_at_us,
                        last_enroll_rollback: nil,
                        updated_at: now
                      ],
                      inc: [binding_seq: 1]
                    )

                    :ok
                  else
                    Repo.rollback(:station_generation_mismatch)
                  end

                {:ok, %{removed_at: %DateTime{}}} ->
                  Repo.rollback(:station_removed)

                {:ok, _other_group_or_missing_ts} ->
                  Repo.rollback(:station_group_mismatch)

                {:error, :not_found} ->
                  Repo.rollback(:station_removed)

                {:error, reason} ->
                  Repo.rollback(reason)
              end
          end
        end)
        |> case do
          {:ok, :ok} -> :ok
          {:error, reason} -> {:error, reason}
        end
      else
        :error -> {:error, :not_found}
      end
    end
  end

  def claim_legacy_station_binding(_sandbox_id, _station_id, _enrolled_at_us),
    do: {:error, :invalid_request}

  @doc """
  Detaches an unverified pre-upgrade `station_id` (`bound_station_enrolled_at_us IS NULL`)
  from a `cmft_sandboxes` row WITHOUT modifying `salix_stations` or revoking the
  station's Connector credentials. Used when an old sandbox's `station_id` was
  taken over in the same group before upgrade and must not be harmed while
  deleting the old sandbox.
  """
  @spec release_legacy_station_binding(String.t(), String.t()) :: :ok | {:error, term()}
  def release_legacy_station_binding(sandbox_id, expected_station_id)
      when is_binary(sandbox_id) and is_binary(expected_station_id) do
    with {:ok, uuid} <- Ecto.UUID.cast(sandbox_id) do
      now = SystemsClock.timestamp(:utc_datetime_usec)

      Repo.transaction(fn ->
        case Repo.one(from(s in CmftSandbox, where: s.id == ^uuid, lock: "FOR UPDATE")) do
          nil ->
            Repo.rollback(:not_found)

          %CmftSandbox{state: "deleted"} ->
            :ok

          %CmftSandbox{station_id: nil} ->
            :ok

          %CmftSandbox{station_id: sid} when sid != expected_station_id ->
            Repo.rollback(:station_mismatch)

          %CmftSandbox{bound_station_enrolled_at_us: bound_us} when is_integer(bound_us) ->
            Repo.rollback(:binding_already_verified)

          %CmftSandbox{} = sb ->
            from(s in CmftSandbox,
              where:
                s.id == ^sb.id and s.station_id == ^expected_station_id and
                  is_nil(s.bound_station_enrolled_at_us)
            )
            |> Repo.update_all(
              set: [station_id: nil, last_enroll_rollback: nil, updated_at: now],
              inc: [binding_seq: 1]
            )

            :ok
        end
      end)
      |> case do
        {:ok, :ok} -> :ok
        {:error, reason} -> {:error, reason}
      end
    else
      :error -> {:error, :not_found}
    end
  end

  def release_legacy_station_binding(_sandbox_id, _station_id),
    do: {:error, :invalid_request}

  @doc """
  Delegates one keyset-paginated BFT project `"non_team"` group ownership marker
  page to `BridgeForTeams.Projects.backfill_non_team_group_markers_page/2`.
  """
  def backfill_non_team_group_markers_page(after_id \\ nil, opts \\ []),
    do: BridgeForTeams.Projects.backfill_non_team_group_markers_page(after_id, opts)

  @doc """
  Unified keyset-paginated BFT release handoff step driven by
  `SalixStore.CutoverMarkers.page("group_ownership_markers_bft_v1", ...)`.

  1. `"projects"`: backfills `"non_team"` group ownership markers for BFT projects
     (preserving any `"team"` marker written in the Comma pass).
  2. `"cmft_generations"`: reconciles pre-upgrade `cmft_sandboxes` bindings using
     persistent `salix_stations` rows (`get_roster_row/1`), clearing only rows
     whose station is genuinely removed or moved to another group and leaving
     same-group rows (including temporarily deactivated projects) intact as
     pending explicit claim.
  """
  @spec backfill_bft_release_page(map() | nil, keyword()) ::
          {:ok, %{processed: non_neg_integer(), next: map() | nil}} | {:error, term()}
  def backfill_bft_release_page(position \\ nil, opts \\ []) do
    case position do
      nil ->
        run_bft_projects_release_page(nil, opts)

      %{"sub" => "projects"} = pos ->
        run_bft_projects_release_page(pos["after_id"], opts)

      %{"sub" => "cmft_generations"} = pos ->
        run_cmft_generations_release_page(pos["after_id"], opts)

      _ ->
        run_bft_projects_release_page(nil, opts)
    end
  end

  defp run_bft_projects_release_page(after_id, opts) do
    case BridgeForTeams.Projects.backfill_non_team_group_markers_page(after_id, opts) do
      {:ok, %{processed: 0, next: nil}} ->
        # Empty projects slice: advance straight into cmft_generations in the same RPC
        # so empty deployments finish cleanly in a single round-trip.
        run_cmft_generations_release_page(nil, opts)

      {:ok, %{processed: n, next: nil}} ->
        {:ok, %{processed: n, next: %{"sub" => "cmft_generations", "after_id" => nil}}}

      {:ok, %{processed: n, next: next_id}} ->
        {:ok, %{processed: n, next: %{"sub" => "projects", "after_id" => next_id}}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Lists all non-deleted `cmft_sandboxes` rows that still hold a pre-upgrade
  `station_id` without a verified `bound_station_enrolled_at_us` generation and
  therefore require explicit operator claim (`claim_legacy_station_binding/3`),
  release (`release_legacy_station_binding/2`), or fresh CMFT re-registration.
  """
  @spec list_pending_legacy_station_bindings() :: [map()]
  def list_pending_legacy_station_bindings do
    Repo.all(
      from(s in CmftSandbox,
        where:
          not is_nil(s.station_id) and is_nil(s.bound_station_enrolled_at_us) and
            s.state != "deleted",
        order_by: [asc: s.id],
        select: %{
          sandbox_id: s.id,
          org_id: s.org_id,
          project_id: s.project_id,
          salix_tenant_id: s.salix_tenant_id,
          salix_group_id: s.salix_group_id,
          station_id: s.station_id,
          state: s.state
        }
      )
    )
  end

  defp run_cmft_generations_release_page(after_id, opts) do
    case backfill_bound_station_generations_page(after_id, opts) do
      {:ok,
       %{
         processed: n,
         pending_claim: pc,
         pending_claim_ids: pids,
         durable_cleared_total: dct,
         next: nil
       }} ->
        {:ok,
         %{
           processed: n,
           pending_claim: pc,
           pending_claim_ids: pids,
           durable_cleared_total: dct,
           next: nil
         }}

      {:ok,
       %{
         processed: n,
         pending_claim: pc,
         pending_claim_ids: pids,
         durable_cleared_total: dct,
         next: next_id
       }} ->
        {:ok,
         %{
           processed: n,
           pending_claim: pc,
           pending_claim_ids: pids,
           durable_cleared_total: dct,
           next: %{"sub" => "cmft_generations", "after_id" => next_id}
         }}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Reconciles pre-upgrade `cmft_sandboxes` rows (`station_id IS NOT NULL` and
  `bound_station_enrolled_at_us IS NULL`).

  Reads persistent `salix_stations` rows (`get_roster_row/1`) so temporarily
  deactivated projects/orgs are NEVER treated as removed stations:
  - Genuinely removed (`removed_at != nil` or missing) or moved to another group:
    clears `station_id: nil`.
  - Still present in the sandbox's `(salix_tenant_id, salix_group_id)` with
    `removed_at == nil`: NEVER auto-stamps `bound_station_enrolled_at_us` (because
    pre-upgrade same-group ordinary re-enrollment did not clear `cmft_sandboxes`)
    and NEVER clears `station_id`. Leaves the row pending explicit claim
    (`claim_legacy_station_binding/3`) or fresh CMFT re-registration.
  """
  @spec backfill_bound_station_generations() :: {:ok, non_neg_integer()} | {:error, term()}
  def backfill_bound_station_generations do
    drain_bound_station_generation_pages(nil, 0)
  end

  defp drain_bound_station_generation_pages(after_id, total) do
    case backfill_bound_station_generations_page(after_id) do
      {:ok, %{processed: n, next: nil}} ->
        {:ok, total + n}

      {:ok, %{processed: n, next: next_id}} ->
        drain_bound_station_generation_pages(next_id, total + n)

      {:error, reason} ->
        {:error, reason}
    end
  end

  @spec backfill_bound_station_generations_page(String.t() | nil, keyword()) ::
          {:ok,
           %{
             processed: non_neg_integer(),
             cleared: non_neg_integer(),
             pending_claim: non_neg_integer(),
             next: String.t() | nil
           }}
          | {:error, term()}
  def backfill_bound_station_generations_page(after_id \\ nil, opts \\ []) do
    roster_mod =
      SystemsRuntime.get_env(
        :bridge_for_teams_core,
        :cmft_station_roster_mod,
        SalixStore.Stations
      )

    limit =
      opts
      |> Keyword.get(
        :limit,
        SystemsRuntime.get_env(
          :comma,
          :group_ownership_markers_page_size,
          @backfill_default_page_size
        )
      )
      |> max(1)

    cond do
      is_nil(SystemsRuntime.Proc.whereis(Repo)) ->
        {:error, :bft_repo_unavailable}

      not persistent_roster_available?(roster_mod) ->
        {:error, :roster_unavailable}

      true ->
        base =
          from(s in CmftSandbox,
            where:
              not is_nil(s.station_id) and is_nil(s.bound_station_enrolled_at_us) and
                s.state != "deleted",
            order_by: [asc: s.id],
            limit: ^limit
          )

        query =
          case after_id do
            id when is_binary(id) and id != "" ->
              case Ecto.UUID.cast(id) do
                {:ok, uuid} -> from(s in base, where: s.id > ^uuid)
                :error -> base
              end

            _ ->
              base
          end

        rows = Repo.all(query)
        now = SystemsClock.timestamp(:utc_datetime_usec)

        # Phase 1 (read-only): classify every row on the page before writing any
        # clear so a mid-page roster error leaves the database untouched and
        # retrying the page never undercounts already-cleared rows.
        with {:ok, %{to_clear: to_clear, pending_claim: pending, pending_claim_ids: pending_ids}} <-
               Enum.reduce_while(
                 rows,
                 {:ok, %{to_clear: [], pending_claim: 0, pending_claim_ids: []}},
                 fn sb, {:ok, acc} ->
                   case fetch_persistent_roster_row(roster_mod, sb.station_id) do
                     {:ok,
                      %{
                        removed_at: nil,
                        tenant_id: tid,
                        group_id: gid
                      }}
                     when tid == sb.salix_tenant_id and gid == sb.salix_group_id ->
                       # Station still exists in the same (tenant, group) with removed_at == nil
                       # (even if the project/org is temporarily deactivated). Because pre-upgrade
                       # ordinary re-enrollment into the same group did not clear cmft_sandboxes,
                       # we cannot prove ownership from (tenant, group, station_id) alone: leave
                       # station_id intact and bound_station_enrolled_at_us nil (pending claim).
                       {:cont,
                        {:ok,
                         acc
                         |> Map.update!(:pending_claim, &(&1 + 1))
                         |> Map.update!(:pending_claim_ids, &[sb.id | &1])}}

                     {:ok, %{removed_at: nil}} ->
                       {:cont, {:ok, Map.update!(acc, :to_clear, &[{sb.id, sb.station_id} | &1])}}

                     {:ok, %{removed_at: %DateTime{}}} ->
                       {:cont, {:ok, Map.update!(acc, :to_clear, &[{sb.id, sb.station_id} | &1])}}

                     {:error, :not_found} ->
                       {:cont, {:ok, Map.update!(acc, :to_clear, &[{sb.id, sb.station_id} | &1])}}

                     {:error, reason} ->
                       {:halt, {:error, reason}}
                   end
                 end
               ),
             # Phase 2 (atomic write): apply conditional clears inside one
             # transaction and sum the exact affected row counts returned by
             # Postgres so concurrent claims are never overcounted.
             {:ok, {cleared, durable_cleared_total}} <-
               (if to_clear == [] do
                  with {:ok, total} <-
                         read_cmft_release_counter("group_ownership_markers_bft_v1_cleared") do
                    {:ok, {0, total}}
                  end
                else
                  Repo.transaction(fn ->
                    cleared_now =
                      to_clear
                      |> Enum.reverse()
                      |> Enum.reduce(0, fn {sb_id, sb_station_id}, count ->
                        {updated, _} =
                          from(s in CmftSandbox,
                            where:
                              s.id == ^sb_id and s.station_id == ^sb_station_id and
                                is_nil(s.bound_station_enrolled_at_us)
                          )
                          |> Repo.update_all(
                            set: [
                              station_id: nil,
                              bound_station_enrolled_at_us: nil,
                              last_enroll_rollback: nil,
                              updated_at: now
                            ],
                            inc: [binding_seq: 1]
                          )

                        count + updated
                      end)

                    total =
                      increment_cmft_release_counter(
                        "group_ownership_markers_bft_v1_cleared",
                        cleared_now,
                        now
                      )

                    {cleared_now, total}
                  end)
                end) do
          next = if length(rows) == limit, do: List.last(rows).id, else: nil

          {:ok,
           %{
             processed: cleared,
             cleared: cleared,
             durable_cleared_total: durable_cleared_total,
             pending_claim: pending,
             pending_claim_ids: Enum.reverse(pending_ids),
             next: next
           }}
        end
    end
  rescue
    DBConnection.OwnershipError ->
      {:ok, %{processed: 0, cleared: 0, pending_claim: 0, pending_claim_ids: [], next: nil}}

    err ->
      {:error, err}
  catch
    :exit, reason ->
      {:error, reason}
  end

  defp persistent_roster_available?(SalixStore.Stations) do
    (Code.ensure_loaded?(SalixStore.Stations) and
       function_exported?(SalixStore.Stations, :get_roster_row, 1) and
       not is_nil(SystemsRuntime.Proc.whereis(SalixStore.Repo))) or
      not is_nil(find_salix_store_peer())
  end

  defp persistent_roster_available?(roster_mod) do
    Code.ensure_loaded?(roster_mod) and
      (function_exported?(roster_mod, :get_roster_row, 1) or
         function_exported?(roster_mod, :active_station, 1))
  end

  defp increment_cmft_release_counter(name, delta, now)
       when is_binary(name) and is_integer(delta) and delta >= 0 do
    %{rows: [[total]]} =
      Repo.query!(
        """
        INSERT INTO cmft_release_counters (name, value, updated_at)
        VALUES ($1, $2, $3)
        ON CONFLICT (name) DO UPDATE
        SET value = cmft_release_counters.value + EXCLUDED.value,
            updated_at = EXCLUDED.updated_at
        RETURNING value
        """,
        [name, delta, now]
      )

    total
  end

  defp read_cmft_release_counter(name) when is_binary(name) do
    case Repo.query("SELECT value FROM cmft_release_counters WHERE name = $1", [name]) do
      {:ok, %{rows: [[total]]}} when is_integer(total) -> {:ok, total}
      {:ok, %{rows: []}} -> {:ok, 0}
      {:ok, _other} -> {:error, :invalid_counter_result}
      {:error, reason} -> {:error, reason}
    end
  end

  defp run_committed_salix_read(fun) when is_function(fun, 0) do
    if Code.ensure_loaded?(SalixStore.Repo) and
         function_exported?(SalixStore.Repo, :in_transaction?, 0) and
         SalixStore.Repo.in_transaction?() do
      parent = SystemsRuntime.Proc.self()
      ref = SystemsRuntime.Proc.make_ref()

      {_pid, mon} =
        SystemsRuntime.Proc.spawn_monitor(fn ->
          res =
            try do
              fun.()
            rescue
              err -> {:error, err}
            catch
              _, reason -> {:error, reason}
            end

          SystemsRuntime.Proc.send(parent, {ref, res})
        end)

      receive do
        {^ref, res} ->
          SystemsRuntime.Proc.demonitor(mon, [:flush])
          res

        {:DOWN, ^mon, :process, _pid, _reason} ->
          {:error, :roster_unavailable}
      end
    else
      fun.()
    end
  end

  defp fetch_persistent_roster_row(SalixStore.Stations, station_id) do
    cond do
      Code.ensure_loaded?(SalixStore.Stations) and
        function_exported?(SalixStore.Stations, :get_roster_row, 1) and
          not is_nil(SystemsRuntime.Proc.whereis(SalixStore.Repo)) ->
        run_committed_salix_read(fn -> SalixStore.Stations.get_roster_row(station_id) end)

      peer = find_salix_store_peer() ->
        :erpc.call(peer, SalixStore.Stations, :get_roster_row, [station_id], 5_000)

      true ->
        {:error, :roster_unavailable}
    end
  rescue
    err -> {:error, err}
  catch
    _, reason -> {:error, reason}
  end

  defp fetch_persistent_roster_row(roster_mod, station_id) do
    cond do
      function_exported?(roster_mod, :get_roster_row, 1) ->
        roster_mod.get_roster_row(station_id)

      function_exported?(roster_mod, :active_station, 1) ->
        case roster_mod.active_station(station_id) do
          {:ok, row} -> {:ok, Map.put_new(row, :removed_at, nil)}
          {:error, :station_removed} -> {:error, :station_removed}
          other -> other
        end

      true ->
        {:error, :roster_unavailable}
    end
  end

  defp find_salix_store_peer do
    Enum.find(Node.list(:visible), fn node ->
      try do
        :erpc.call(node, Process, :whereis, [SalixStore.Repo], 1_500) != nil
      rescue
        _ -> false
      catch
        _, _ -> false
      end
    end)
  end

  @doc """
  Verifies that `station_id` is currently active in `SalixStore.Stations` Roster,
  still belongs to `(expected_tenant_id, expected_group_id)`, and matches the
  sandbox's persisted `bound_station_enrolled_at_us` generation.
  """
  def verify_station_roster_group(
        station_id,
        expected_tenant_id,
        expected_group_id,
        %CmftSandbox{} = sandbox
      )
      when is_binary(station_id) and is_binary(expected_tenant_id) and
             is_binary(expected_group_id) do
    roster_mod =
      SystemsRuntime.get_env(
        :bridge_for_teams_core,
        :cmft_station_roster_mod,
        SalixStore.Stations
      )

    if roster_mod == SalixStore.Stations and not cmft_generation_gate_open?() do
      {:error, :cmft_rollout_pending}
    else
      case roster_mod.active_station(station_id) do
        {:ok, %{tenant_id: ^expected_tenant_id, group_id: ^expected_group_id} = active} ->
          verify_sandbox_bound_generation(sandbox, active)

        {:ok, _other_group} ->
          {:error, :station_group_mismatch}

        {:error, :station_removed} ->
          {:error, :station_removed}

        {:error, _} ->
          {:error, :station_not_enrolled}
      end
    end
  end

  defp verify_sandbox_bound_generation(
         %CmftSandbox{bound_station_enrolled_at_us: bound_us},
         active
       )
       when is_integer(bound_us) and bound_us > 0 do
    case Map.get(active, :enrolled_at) do
      %DateTime{} = ea ->
        if DateTime.to_unix(ea, :microsecond) == bound_us,
          do: :ok,
          else: {:error, :station_generation_mismatch}

      _ ->
        :ok
    end
  end

  defp verify_sandbox_bound_generation(%CmftSandbox{bound_station_enrolled_at_us: nil}, active) do
    case Map.get(active, :enrolled_at) do
      %DateTime{} ->
        # Live SalixStore.Stations row has an enrolled_at generation, while this
        # pre-upgrade CmftSandbox has no proven bound_station_enrolled_at_us:
        # fail closed until explicitly claimed or re-registered via CMFT.
        {:error, :bound_generation_missing}

      _ ->
        # Unit-test stub roster without :enrolled_at timestamps.
        :ok
    end
  end

  @doc """
  Verifies that `station_id` is currently bound to a live (non-deleting,
  non-deleted) `CmftSandbox`, passes `verify_station_roster_group/4` (including
  exact `bound_station_enrolled_at_us` verification on live rosters), matches
  the socket's `expected_enrolled_at_us` generation when provided, and matches
  any `project_id` / `group_id` scope carried on a task dispatch frame.
  """
  @spec verify_managed_station(String.t(), integer() | nil, keyword()) ::
          :ok | {:error, atom()}
  def verify_managed_station(station_id, expected_enrolled_at_us \\ nil, opts \\ [])
      when is_binary(station_id) do
    lookup_bound = fn ->
      Repo.one(
        from(s in CmftSandbox,
          join: p in Project,
          on: p.id == s.project_id,
          join: o in Organization,
          on: o.id == p.org_id,
          where: s.station_id == ^station_id and s.state not in ["deleting", "deleted"],
          select: {s, p, o},
          limit: 1
        )
      )
    end

    result =
      case lookup_bound.() do
        nil ->
          if maybe_heal_aborted_standard_unregister(station_id),
            do: lookup_bound.(),
            else: nil

        found ->
          found
      end

    case result do
      nil ->
        {:error, :not_managed}

      {sandbox, %Project{} = project, %Organization{} = org} ->
        with :ok <-
               verify_station_roster_group(
                 station_id,
                 org.salix_tenant_id,
                 project.salix_group_id,
                 sandbox
               ),
             :ok <- verify_socket_generation(sandbox, expected_enrolled_at_us),
             :ok <- verify_dispatch_scope(sandbox, opts) do
          :ok
        end
    end
  end

  defp maybe_heal_aborted_standard_unregister(station_id) when is_binary(station_id) do
    has_pending? =
      Repo.exists?(
        from(s in CmftSandbox,
          where:
            is_nil(s.station_id) and s.state not in ["deleting", "deleted"] and
              fragment(
                "?->>'kind' = 'standard_unregister' AND ?->>'station_id' = ?",
                s.last_enroll_rollback,
                s.last_enroll_rollback,
                ^station_id
              )
        )
      )

    if has_pending? do
      rollback_standard_unregister(station_id, nil)
      true
    else
      false
    end
  rescue
    _ -> false
  end

  @doc false
  def verify_socket_generation(_sandbox, nil) do
    roster_mod =
      SystemsRuntime.get_env(
        :bridge_for_teams_core,
        :cmft_station_roster_mod,
        SalixStore.Stations
      )

    if roster_mod == SalixStore.Stations do
      {:error, :station_generation_required}
    else
      :ok
    end
  end

  def verify_socket_generation(
        %CmftSandbox{bound_station_enrolled_at_us: bound_us},
        expected_enrolled_at_us
      )
      when is_integer(expected_enrolled_at_us) do
    if is_integer(bound_us) and bound_us > 0 and bound_us == expected_enrolled_at_us,
      do: :ok,
      else: {:error, :station_generation_mismatch}
  end

  def verify_socket_generation(_sandbox, _expected_enrolled_at_us),
    do: {:error, :station_generation_mismatch}

  defp verify_dispatch_scope(%CmftSandbox{} = sandbox, opts) when is_list(opts) do
    expected_project_id = Keyword.get(opts, :project_id)
    expected_group_id = Keyword.get(opts, :group_id)

    cond do
      is_binary(expected_project_id) and expected_project_id != "" and
          sandbox.project_id != expected_project_id ->
        {:error, :station_project_mismatch}

      is_binary(expected_group_id) and expected_group_id != "" and
          sandbox.salix_group_id != expected_group_id ->
        {:error, :station_group_mismatch}

      true ->
        :ok
    end
  end

  defp verify_dispatch_scope(_sandbox, _opts), do: :ok

  def is_managed_station?(station_id) when is_binary(station_id) do
    exists_bound = fn ->
      Repo.exists?(
        from(s in CmftSandbox,
          where: s.station_id == ^station_id and s.state != "deleted"
        )
      )
    end

    case exists_bound.() do
      true ->
        true

      false ->
        if maybe_heal_aborted_standard_unregister(station_id),
          do: exists_bound.(),
          else: false
    end
  end

  # ── Monoid v3 Primitive 2: `managed_mcp_servers` ───────────────────────

  def managed_mcp_servers_frame(station_id, origin \\ nil, expected_enrolled_at_us \\ nil)
      when is_binary(station_id) do
    lookup_bound = fn ->
      Repo.one(
        from(s in CmftSandbox,
          join: p in Project,
          on: p.id == s.project_id,
          join: o in Organization,
          on: o.id == p.org_id,
          where: s.station_id == ^station_id and s.state not in ["deleting", "deleted"],
          select: {s, p, o},
          limit: 1
        )
      )
    end

    result =
      case lookup_bound.() do
        nil ->
          if maybe_heal_aborted_standard_unregister(station_id),
            do: lookup_bound.(),
            else: nil

        found ->
          found
      end

    case result do
      nil ->
        :not_managed

      {sandbox, %Project{} = project, %Organization{} = org} ->
        with :ok <-
               verify_station_roster_group(
                 station_id,
                 org.salix_tenant_id,
                 project.salix_group_id,
                 sandbox
               ),
             :ok <- verify_socket_generation(sandbox, expected_enrolled_at_us) do
          resolved_origin = non_empty_string(origin) || default_cloud_origin()

          servers =
            if project.execution_mode == "cmft" and is_nil(project.archived_at) and
                 project.status == "active" and org.status == "active" do
              %{
                "cft" => %{
                  "type" => "http",
                  "url" => String.trim_trailing(resolved_origin, "/") <> "/v1/comma/stations/mcp",
                  "auth" => "station_ed25519",
                  "authScope" => "comma-station-mcp-v1"
                }
              }
            else
              %{}
            end

          {:ok,
           %{
             "type" => "managed_mcp_servers",
             "revision" => project.mcp_revision || 1,
             "servers" => servers
           }}
        else
          {:error, _reason} ->
            :not_managed
        end
    end
  end

  def station_mcp_context(station_id, expected_enrolled_at_us \\ nil)
      when is_binary(station_id) do
    lookup_bound = fn ->
      Repo.one(
        from(s in CmftSandbox,
          join: p in Project,
          on: p.id == s.project_id,
          join: o in Organization,
          on: o.id == p.org_id,
          where: s.station_id == ^station_id and s.state not in ["deleting", "deleted"],
          select: {s, p, o},
          limit: 1
        )
      )
    end

    result =
      case lookup_bound.() do
        nil ->
          if maybe_heal_aborted_standard_unregister(station_id),
            do: lookup_bound.(),
            else: nil

        found ->
          found
      end

    case result do
      nil ->
        {:error, :not_managed}

      {sandbox, %Project{} = project, %Organization{} = org} ->
        with :ok <-
               verify_station_roster_group(
                 station_id,
                 org.salix_tenant_id,
                 project.salix_group_id,
                 sandbox
               ),
             :ok <- verify_socket_generation(sandbox, expected_enrolled_at_us) do
          cond do
            project.execution_mode != "cmft" ->
              {:error, :cmft_mcp_not_enabled}

            not is_nil(project.archived_at) or project.status != "active" or
                org.status != "active" ->
              {:error, :project_inactive}

            true ->
              router_agent_id = find_router_agent_id(project.id)

              {:ok,
               %{
                 sandbox_id: sandbox.id,
                 project_id: project.id,
                 org_id: org.id,
                 group_id: project.salix_group_id,
                 tenant_id: org.salix_tenant_id,
                 router_agent_id: router_agent_id,
                 cmft_workspace_device_id: project.cmft_workspace_device_id,
                 cmft_workspace_mode: project.cmft_workspace_mode
               }}
          end
        end
    end
  end

  # ── Monoid v3 Primitive 3: `channel_inbound` / `channel_outbound` ──────

  @doc """
  Returns the set of `salix_group_id` values for active CFT Projects currently
  in `"cmft"` execution mode.
  """
  def active_cmft_group_ids do
    if SystemsRuntime.Proc.whereis(Repo) == nil do
      {:error, :cft_unavailable}
    else
      try do
        ids =
          Repo.all(
            from(p in Project,
              where:
                p.execution_mode == "cmft" and is_nil(p.archived_at) and
                  p.status == "active" and not is_nil(p.salix_group_id),
              select: p.salix_group_id
            )
          )

        {:ok, MapSet.new(ids)}
      rescue
        _ -> {:error, :cft_unavailable}
      catch
        :exit, _ -> {:error, :cft_unavailable}
      end
    end
  end

  defp broadcast_cmft_mode_changed(group_id, mode) do
    if is_binary(group_id) and mode in ["cloud", "cmft"] do
      if SystemsRuntime.Proc.whereis(Events.pubsub()) != nil do
        Events.cmft_mode_changed(group_id, mode)
      end

      cache_mod = :"Elixir.Comma.Ports.CmftControl.Cache"

      if Code.ensure_loaded?(cache_mod) and function_exported?(cache_mod, :apply_mode_change, 2) do
        apply(cache_mod, :apply_mode_change, [group_id, mode])
      end

      nodes = Node.list(:visible)

      if nodes != [] do
        _ =
          :erpc.multicall(
            nodes,
            cache_mod,
            :apply_mode_change,
            [group_id, mode],
            1_000
          )
      end
    end

    :ok
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  @doc """
  Strictly resolves whether a Salix group belongs to an active CFT Project in
  `"cmft"` mode.

  Returns:
  - `{:ok, {:cmft, ctx}}` when the group is an active CFT Project in `"cmft"` mode
  - `{:ok, :cloud}` when the group is not a CMFT Project (normal cloud execution)
  - `{:error, :cft_unavailable}` on database/ownership/exit failure (fail-closed)
  """
  def resolve_cmft_project(salix_group_id) when is_binary(salix_group_id) do
    if SystemsRuntime.Proc.whereis(Repo) == nil do
      {:error, :cft_unavailable}
    else
      try do
        case Repo.one(
               from(p in Project,
                 join: o in Organization,
                 on: o.id == p.org_id,
                 where:
                   p.salix_group_id == ^salix_group_id and
                     is_nil(p.archived_at) and
                     p.status == "active" and
                     o.status == "active",
                 select: {p, o},
                 limit: 1
               )
             ) do
          nil ->
            {:ok, :cloud}

          {%Project{execution_mode: "cmft"} = project, %Organization{} = org} ->
            {:ok,
             {:cmft,
              %{
                project_id: project.id,
                project_name: project.name,
                org_id: org.id,
                salix_group_id: project.salix_group_id,
                salix_tenant_id: org.salix_tenant_id,
                execution_mode: project.execution_mode,
                cmft_config: project.cmft_config || %{},
                mcp_revision: project.mcp_revision || 1,
                cmft_workspace_device_id: project.cmft_workspace_device_id,
                cmft_workspace_mode: project.cmft_workspace_mode,
                router_agent_id: find_router_agent_id(project.id)
              }}}

          {%Project{}, %Organization{}} ->
            {:ok, :cloud}
        end
      rescue
        _ -> {:error, :cft_unavailable}
      catch
        :exit, _ -> {:error, :cft_unavailable}
      end
    end
  end

  def resolve_cmft_project(_), do: {:ok, :cloud}

  def record_channel_thread(thread_key, project_id, salix_group_id, attrs)
      when is_binary(thread_key) and is_binary(project_id) and is_binary(salix_group_id) and
             is_map(attrs) do
    now = SystemsClock.timestamp(:utc_datetime_usec)
    conversation_id = attrs[:conversation_id] || attrs["conversation_id"] || ""
    last_source_message_id = attrs[:last_source_message_id] || attrs["last_source_message_id"]
    last_trusted_origin = attrs[:last_trusted_origin] || attrs["last_trusted_origin"] || %{}
    last_station_id = attrs[:last_station_id] || attrs["last_station_id"]

    set =
      [
        conversation_id: conversation_id,
        last_source_message_id: last_source_message_id,
        last_trusted_origin: last_trusted_origin,
        updated_at: now
      ]
      |> then(
        &if(is_binary(last_station_id), do: [{:last_station_id, last_station_id} | &1], else: &1)
      )

    %CmftChannelThread{}
    |> CmftChannelThread.changeset(%{
      thread_key: thread_key,
      project_id: project_id,
      salix_group_id: salix_group_id,
      conversation_id: conversation_id,
      last_source_message_id: last_source_message_id,
      last_trusted_origin: last_trusted_origin,
      last_station_id: last_station_id
    })
    |> Repo.insert(
      on_conflict: [set: set],
      conflict_target: :thread_key
    )
    |> case do
      {:ok, _row} -> :ok
      {:error, cs} -> {:error, {:validation, format_errors(cs)}}
    end
  end

  def authorize_channel_outbound(station_id, thread_key, expected_enrolled_at_us \\ nil)
      when is_binary(station_id) and is_binary(thread_key) do
    with {:ok, ctx} <- station_mcp_context(station_id, expected_enrolled_at_us) do
      case Repo.get(CmftChannelThread, thread_key) do
        nil ->
          {:error, :thread_not_found}

        %CmftChannelThread{project_id: thread_project_id} = thread ->
          if thread_project_id == ctx.project_id do
            {:ok,
             %{
               project_id: ctx.project_id,
               org_id: ctx.org_id,
               salix_group_id: thread.salix_group_id,
               salix_tenant_id: ctx.tenant_id,
               conversation_id: thread.conversation_id,
               router_agent_id: ctx.router_agent_id,
               last_source_message_id: thread.last_source_message_id,
               last_trusted_origin: thread.last_trusted_origin || %{}
             }}
          else
            {:error, :cross_project_thread_forbidden}
          end
      end
    end
  end

  @doc """
  The latest input dispatched on `thread_key`, if the thread belongs to
  `project_id`: `{:ok, {source_message_id, trusted_origin}}`, or `{:ok, nil}`
  for none. A CMFT machine's draft of its turn is placed by it.
  """
  def channel_thread_source(thread_key, project_id)
      when is_binary(thread_key) and is_binary(project_id) do
    case Repo.one(
           from(t in CmftChannelThread,
             where: t.thread_key == ^thread_key and t.project_id == ^project_id,
             select: {t.last_source_message_id, t.last_trusted_origin}
           )
         ) do
      {id, %{} = origin} when is_binary(id) and id != "" -> {:ok, {id, origin}}
      _ -> {:ok, nil}
    end
  rescue
    _ -> {:error, :cft_unavailable}
  end

  @doc """
  The station (or bound workspace device) that last accepted `thread_key`, if
  the thread belongs to `project_id`: the next dispatch prefers it while it
  stays eligible.
  """
  def thread_affinity(thread_key, project_id)
      when is_binary(thread_key) and is_binary(project_id) do
    case Repo.one(
           from(t in CmftChannelThread,
             where: t.thread_key == ^thread_key and t.project_id == ^project_id,
             select: t.last_station_id
           )
         ) do
      id when is_binary(id) and id != "" -> {:ok, id}
      _ -> {:ok, nil}
    end
  rescue
    _ -> {:error, :cft_unavailable}
  end

  @doc """
  Claims a Swarm Task Request's thread (`cft_req:<srq_id>`) for one machine,
  once: the first claim inserts the mapping; any later one changes nothing.
  `{:ok, machine_id}` is the claimed machine either way, or `{:error, reason}`
  (the thread belongs to another Project, or the database could not say).
  """
  def claim_request_thread(thread_key, project_id, salix_group_id, %{
        conversation_id: conversation_id,
        machine_id: machine_id
      })
      when is_binary(thread_key) and is_binary(project_id) and is_binary(salix_group_id) and
             is_binary(conversation_id) and is_binary(machine_id) do
    %CmftChannelThread{}
    |> CmftChannelThread.changeset(%{
      thread_key: thread_key,
      project_id: project_id,
      salix_group_id: salix_group_id,
      conversation_id: conversation_id,
      last_station_id: machine_id
    })
    |> Repo.insert(on_conflict: :nothing, conflict_target: :thread_key)

    case Repo.one(
           from(t in CmftChannelThread,
             where: t.thread_key == ^thread_key and t.project_id == ^project_id,
             select: t.last_station_id
           )
         ) do
      machine when is_binary(machine) and machine != "" -> {:ok, machine}
      _ -> {:error, :thread_claimed_elsewhere}
    end
  rescue
    _ -> {:error, :cft_unavailable}
  end

  @doc """
  Whether a Swarm Task Request's thread (`cft_req:<srq_id>`) still runs on
  its mapped machine, read without cache:

    * `{:ok, {:active, machine_id}}`: the Project is active in CMFT full
      (not `workers_only`), the thread is mapped to it, and the mapped machine
      still belongs to it (the bound workspace device, or a station of a
      non-deleted sandbox of the Project);
    * `{:ok, :gone}`: any of that no longer holds (Project archived, back in
      the cloud or `workers_only`, mapping missing, workspace rebound, sandbox
      deleted);
    * `{:error, :cft_unavailable}`: the database could not say.
  """
  def swarm_request_binding(project_id, thread_key)
      when is_binary(project_id) and is_binary(thread_key) do
    with {:ok, project, _org} <- fetch_active_project_with_org(project_id),
         true <- project.execution_mode == "cmft",
         true <- project.cmft_workspace_mode != "workers_only",
         machine when is_binary(machine) and machine != "" <-
           Repo.one(
             from(t in CmftChannelThread,
               where: t.thread_key == ^thread_key and t.project_id == ^project.id,
               select: t.last_station_id
             )
           ),
         true <- machine_of_project?(project, machine) do
      {:ok, {:active, machine}}
    else
      _ -> {:ok, :gone}
    end
  rescue
    _ -> {:error, :cft_unavailable}
  catch
    :exit, _ -> {:error, :cft_unavailable}
  end

  defp machine_of_project?(%Project{cmft_workspace_device_id: machine}, machine)
       when is_binary(machine),
       do: true

  defp machine_of_project?(%Project{id: project_id}, machine) do
    Repo.exists?(
      from(s in CmftSandbox,
        where:
          s.project_id == ^project_id and s.station_id == ^machine and
            s.state not in ["deleting", "deleted"]
      )
    )
  end

  # ── CMFT v2: existing Monoid workspace as the Swarm's runtime ───────────

  @doc """
  MCP context for a bound Monoid workspace's scoped bearer token: the Project
  must be active, in `"cmft"` mode and still bound to `device_id`. A workspace
  unbound or rebound to another device loses its tokens' access at once.
  """
  def project_mcp_context(project_id, device_id)
      when is_binary(project_id) and is_binary(device_id) do
    with {:ok, project, org} <- fetch_active_project_with_org(project_id) do
      cond do
        project.execution_mode != "cmft" ->
          {:error, :cmft_mcp_not_enabled}

        project.cmft_workspace_device_id != device_id ->
          {:error, :workspace_not_bound}

        true ->
          {:ok,
           %{
             sandbox_id: nil,
             project_id: project.id,
             org_id: org.id,
             group_id: project.salix_group_id,
             tenant_id: org.salix_tenant_id,
             router_agent_id: find_router_agent_id(project.id),
             cmft_workspace_device_id: project.cmft_workspace_device_id,
             cmft_workspace_mode: project.cmft_workspace_mode
           }}
      end
    else
      {:error, :not_found} -> {:error, :project_inactive}
    end
  end

  def project_mcp_context(_project_id, _device_id), do: {:error, :project_inactive}

  @doc """
  Binds the Swarm's Salix group's `stillfail` Device `device_id` as its CMFT
  runtime in `mode` (`"workers_only"` or `"full"`). The caller verified that
  the device is one of the group's still.fail devices.
  """
  def bind_workspace(project_ref, device_id, mode)
      when is_binary(project_ref) and is_binary(device_id) and mode in @workspace_modes do
    with {:ok, project, org} <- fetch_active_project_with_org(project_ref) do
      update_workspace(project, org, %{
        cmft_workspace_device_id: device_id,
        cmft_workspace_mode: mode
      })
    end
  end

  def bind_workspace(_project_ref, _device_id, _mode),
    do: {:error, {:validation, %{cmft_workspace_mode: ["must be 'workers_only' or 'full'"]}}}

  @doc "Changes the bound workspace's mode."
  def set_workspace_mode(project_ref, mode)
      when is_binary(project_ref) and mode in @workspace_modes do
    with {:ok, project, org} <- fetch_active_project_with_org(project_ref) do
      if is_nil(project.cmft_workspace_device_id),
        do: {:error, :workspace_not_bound},
        else: update_workspace(project, org, %{cmft_workspace_mode: mode})
    end
  end

  def set_workspace_mode(_project_ref, _mode),
    do: {:error, {:validation, %{cmft_workspace_mode: ["must be 'workers_only' or 'full'"]}}}

  @doc "Unbinds the Swarm's workspace. Its scoped MCP tokens stop working at once."
  def unbind_workspace(project_ref) when is_binary(project_ref) do
    with {:ok, project, org} <- fetch_active_project_with_org(project_ref),
         {:ok, status} <-
           update_workspace(project, org, %{
             cmft_workspace_device_id: nil,
             cmft_workspace_mode: nil
           }) do
      # Without the workspace a `"cmft"` Swarm with no eligible managed station
      # has no CMFT machine left: its Router (no longer kept in the cloud by
      # `workers_only`) and Workers would wait in the retry queue. It returns
      # to the cloud.
      if status["execution_mode"] == "cmft" and eligible_station_ids(project.id) == [] do
        set_execution_mode(project.id, "cloud")
      else
        {:ok, status}
      end
    end
  end

  @doc """
  The Monoid takeover a Swarm admin turns on and off on the CFT dashboard: on
  when the Swarm is in `"cmft"` and its bound workspace runs `"full"`, so that
  Monoid workspace is the Swarm's Router. `"workspace"` is
  `workspace_status/3` (nil when no workspace is bound).
  """
  def workspace_takeover(project_ref) when is_binary(project_ref) do
    with {:ok, project, org} <- fetch_active_project_with_org(project_ref) do
      {:ok, takeover_status(project, workspace_status(project, org, []))}
    end
  end

  defp takeover_status(project, workspace) do
    %{
      "enabled" =>
        project.execution_mode == "cmft" and is_map(workspace) and workspace["mode"] == "full",
      "workspace" => workspace
    }
  end

  @doc """
  Turns the takeover on: binds the group's still.fail Device `device_id` in
  `"full"` and switches the Swarm to `"cmft"`. The caller verified that the
  device is one of the group's still.fail devices. Refused with
  `:workspace_not_ready` unless that device is ready now (connected, CMFT v2,
  session-scoped MCP), so the Swarm never leaves the cloud for a workspace
  that cannot answer. A failed switch restores the binding it replaced.
  """
  def start_workspace_takeover(project_ref, device_id)
      when is_binary(project_ref) and is_binary(device_id) do
    with {:ok, project, org} <- fetch_active_project_with_org(project_ref),
         true <- takeover_ready?(project, org, device_id) || {:error, :workspace_not_ready},
         {:ok, _status} <- bind_workspace(project.id, device_id, "full") do
      case set_execution_mode(project.id, "cmft") do
        {:ok, _status} ->
          workspace_takeover(project.id)

        {:error, _reason} = error ->
          with {:ok, current, org} <- fetch_active_project_with_org(project.id) do
            update_workspace(current, org, %{
              cmft_workspace_device_id: project.cmft_workspace_device_id,
              cmft_workspace_mode: project.cmft_workspace_mode
            })
          end

          error
      end
    end
  end

  @doc """
  Whether the group's still.fail Device `device_id` could take over now
  (`start_workspace_takeover/2` would not refuse it as not ready): connected,
  CMFT v2 and session-scoped MCP. One Device read.
  """
  def workspace_takeover_ready?(project_ref, device_id)
      when is_binary(project_ref) and is_binary(device_id) do
    case fetch_active_project_with_org(project_ref) do
      {:ok, project, org} -> takeover_ready?(project, org, device_id)
      _ -> false
    end
  end

  defp takeover_ready?(project, org, device_id) do
    candidate = %{project | cmft_workspace_device_id: device_id, cmft_workspace_mode: "full"}
    workspace_status(candidate, org, [])["ready"] == true
  end

  @doc """
  Turns the takeover off: unbinds the workspace (`unbind_workspace/1`, which
  returns a Swarm with no eligible managed station to the cloud). A binding
  that is no takeover (`"workers_only"`, or a Swarm in `"cloud"`) stays.
  """
  def stop_workspace_takeover(project_ref) when is_binary(project_ref) do
    case workspace_takeover(project_ref) do
      {:ok, %{"enabled" => true}} ->
        with {:ok, _status} <- unbind_workspace(project_ref), do: workspace_takeover(project_ref)

      other ->
        other
    end
  end

  @doc """
  Unbinds the workspace when it is the still.fail Device `device_id` (any
  bound Device for `:any`), before that Device is removed from the group: a
  removed workspace answers nothing, so the Swarm must not route to it.
  """
  def release_workspace_device(project_ref, device_id)
      when is_binary(project_ref) and (is_binary(device_id) or device_id == :any) do
    case fetch_active_project_with_org(project_ref) do
      {:ok, %Project{cmft_workspace_device_id: bound} = project, _org}
      when is_binary(bound) and (device_id == :any or device_id == bound) ->
        with {:ok, _status} <- unbind_workspace(project.id), do: :ok

      # Unbound, bound to another device, or no longer active: nothing routes to it.
      _other ->
        :ok
    end
  end

  defp update_workspace(project, org, attrs) do
    attrs = Map.put(attrs, :mcp_revision, (project.mcp_revision || 1) + 1)

    case project |> Project.cmft_workspace_changeset(attrs) |> Repo.update() do
      {:ok, updated} ->
        get_project_status(updated.id)
        |> case do
          {:ok, status} -> {:ok, status}
          _ -> {:ok, serialize_project(updated, org, [], %{}, MapSet.new())}
        end

      {:error, cs} ->
        {:error, {:validation, format_errors(cs)}}
    end
  end

  @doc """
  The bound workspace device of a Project and whether it can take CMFT v2
  work now: connected, and its station said `cmft_v2: 1` in its capabilities.
  """
  def workspace_status(%Project{cmft_workspace_device_id: nil}, _org, _opts), do: nil

  def workspace_status(%Project{} = project, %Organization{} = org, opts) do
    device =
      case Keyword.fetch(opts, :workspace_devices) do
        {:ok, devices} when is_map(devices) ->
          Map.get(devices, project.cmft_workspace_device_id)

        _ ->
          read_workspace_device(
            org.salix_tenant_id,
            project.salix_group_id,
            project.cmft_workspace_device_id
          )
      end

    # Same rule as `CommaWeb.CmftTransport.cmft_v2_workspace?/1` and
    # `SalixEnv.StillfailDevices.cmft_v2_by_device/1`.
    meta = (is_map(device) && device["meta"]) || %{}
    run_id = is_map(device) && device["connector_run_id"]

    connected =
      is_map(device) and device["status"] == "connected" and is_binary(run_id) and run_id != "" and
        meta["device_kind"] == "stillfail"

    caps = meta["capabilities"] || %{}
    v2 = caps["cmft_v2"] == 1
    scoped = caps["session_scoped_mcp"] == 1

    %{
      "device_id" => project.cmft_workspace_device_id,
      "mode" => project.cmft_workspace_mode,
      "connected" => connected,
      "cmft_v2" => v2,
      "session_scoped_mcp" => scoped,
      "name" =>
        if(is_map(device), do: device["display_name"] || get_in(device, ["meta", "name"])),
      "ready" => connected and v2 and scoped
    }
  end

  defp read_workspace_device(tenant_id, group_id, device_id) do
    mod =
      SystemsRuntime.get_env(
        :bridge_for_teams_core,
        :cmft_device_registry,
        :"Elixir.SalixEnv.Registry"
      )

    if Code.ensure_loaded?(mod) and function_exported?(mod, :get_device, 3) do
      case apply(mod, :get_device, [tenant_id, group_id, device_id]) do
        {:ok, device} when is_map(device) -> device
        _ -> nil
      end
    end
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  # ── CMFT v2: raw turn usage counts ─────────────────────────────────────

  @doc """
  Stores one turn's raw usage counts as the station reported them. A report is
  accepted only for an agent of the reporting Project: `agent_id` must be the
  Project's Router or one of its Workers. Re-sent reports (same `id`) are
  stored once.
  """
  def record_turn_usage(project_id, reported_by, attrs)
      when is_binary(project_id) and is_binary(reported_by) and is_map(attrs) do
    with {:ok, project, org} <- fetch_active_project_with_org(project_id),
         id when is_binary(id) and id != "" <- usage_string(attrs["id"]) || {:error, :missing_id},
         role when role in @usage_roles <- attrs["role"] || {:error, :invalid_role} do
      occurred_at =
        case attrs["at_ms"] do
          ms when is_integer(ms) and ms > 0 -> DateTime.from_unix!(ms, :millisecond)
          _ -> SystemsClock.timestamp(:utc_datetime_usec)
        end

      %CmftTurnUsage{}
      |> CmftTurnUsage.changeset(%{
        id: id,
        project_id: project.id,
        org_id: org.id,
        salix_group_id: project.salix_group_id,
        agent_id: usage_string(attrs["agent_id"]),
        cft_session_id: usage_string(attrs["cft_session_id"]),
        role: role,
        thread_key: usage_string(attrs["thread_key"]),
        runtime: usage_string(attrs["runtime"]),
        model: usage_string(attrs["model"]),
        input_tokens: usage_count(attrs["input_tokens"]),
        output_tokens: usage_count(attrs["output_tokens"]),
        cache_read_tokens: usage_count(attrs["cache_read_tokens"]),
        cache_write_tokens: usage_count(attrs["cache_write_tokens"]),
        duration_ms: usage_count(attrs["duration_ms"]),
        tool_calls: usage_count(attrs["tool_calls"]),
        reported_by: reported_by,
        occurred_at: occurred_at
      })
      |> insert_usage()
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_usage}
    end
  end

  @doc """
  Raw usage totals of a Project since `since` (a `DateTime`), by agent, role,
  runtime and model: what CFT's own Token ROI rules read. One indexed range
  read of the Project's rows.
  """
  def usage_summary(project_id, %DateTime{} = since) when is_binary(project_id) do
    with {:ok, project, _org} <- fetch_active_project_with_org(project_id) do
      rows =
        Repo.all(
          from(u in CmftTurnUsage,
            where: u.project_id == ^project.id and u.occurred_at >= ^since,
            group_by: [u.agent_id, u.role, u.runtime, u.model],
            order_by: [asc: u.role, asc: u.agent_id, asc: u.model],
            select: %{
              agent_id: u.agent_id,
              role: u.role,
              runtime: u.runtime,
              model: u.model,
              turns: count(u.id),
              input_tokens: sum(u.input_tokens),
              output_tokens: sum(u.output_tokens),
              cache_read_tokens: sum(u.cache_read_tokens),
              cache_write_tokens: sum(u.cache_write_tokens),
              duration_ms: sum(u.duration_ms),
              tool_calls: sum(u.tool_calls)
            }
          )
        )

      {:ok,
       Enum.map(rows, fn row ->
         Map.new(row, fn
           {k, %Decimal{} = v} -> {Atom.to_string(k), Decimal.to_integer(v)}
           {k, nil} when k not in [:agent_id, :runtime, :model] -> {Atom.to_string(k), 0}
           {k, v} -> {Atom.to_string(k), v}
         end)
       end)}
    end
  end

  # `{:ok, :inserted}` for a new turn, `{:ok, :duplicate}` for a re-sent one
  # (the same `(project_id, id)`), so the caller archives each turn once.
  defp insert_usage(%Ecto.Changeset{valid?: true} = cs) do
    row =
      cs
      |> Ecto.Changeset.apply_changes()
      |> Map.from_struct()
      |> Map.take(CmftTurnUsage.__schema__(:fields))
      |> Map.put(:created_at, SystemsClock.timestamp(:utc_datetime_usec))

    case Repo.insert_all(CmftTurnUsage, [row],
           on_conflict: :nothing,
           conflict_target: [:project_id, :id]
         ) do
      {1, _} -> {:ok, :inserted}
      {0, _} -> {:ok, :duplicate}
    end
  end

  defp insert_usage(cs), do: {:error, {:validation, format_errors(cs)}}

  @doc """
  All-time raw token totals of a Project's CMFT turns, in the shape of the
  dashboard's token usage (`BridgeForTeams.DashboardProjection`): one indexed
  aggregate read.
  """
  def usage_totals(project_id, since \\ nil) when is_binary(project_id) do
    case Ecto.UUID.cast(project_id) do
      {:ok, uuid} ->
        scope =
          if since,
            do:
              from(u in CmftTurnUsage, where: u.project_id == ^uuid and u.occurred_at >= ^since),
            else: from(u in CmftTurnUsage, where: u.project_id == ^uuid)

        [input, output, cache_read, cache_write] =
          Repo.one(
            from(u in scope,
              select: [
                sum(u.input_tokens),
                sum(u.output_tokens),
                sum(u.cache_read_tokens),
                sum(u.cache_write_tokens)
              ]
            )
          )
          |> Enum.map(&sum_int/1)

        %{
          input: input,
          output: output,
          cache_read: cache_read,
          cache_write: cache_write,
          total: input + output + cache_read + cache_write
        }

      :error ->
        %{input: 0, output: 0, cache_read: 0, cache_write: 0, total: 0}
    end
  end

  defp sum_int(nil), do: 0
  defp sum_int(%Decimal{} = d), do: Decimal.to_integer(d)
  defp sum_int(n) when is_integer(n), do: n

  defp usage_string(v) when is_binary(v) do
    case String.trim(v) do
      "" -> nil
      t -> String.slice(t, 0, 200)
    end
  end

  defp usage_string(_), do: nil

  defp usage_count(n) when is_integer(n) and n >= 0, do: n
  defp usage_count(n) when is_float(n) and n >= 0, do: trunc(n)
  defp usage_count(_), do: 0

  # ── Internal Helpers ───────────────────────────────────────────────────

  defp issue_enroll_token_in_tx(%CmftSandbox{} = sandbox, enroller_user_id) do
    raw_secret = SystemsRuntime.Proc.random_bytes(24) |> Base.url_encode64(padding: false)
    secret_hash = :crypto.hash(:sha256, raw_secret)
    now = SystemsClock.timestamp(:utc_datetime_usec)
    expires_at = DateTime.add(now, @enroll_ttl_seconds, :second)

    token_changeset =
      CmftEnrollToken.changeset(%CmftEnrollToken{}, %{
        org_id: sandbox.org_id,
        project_id: sandbox.project_id,
        sandbox_id: sandbox.id,
        tenant_id: sandbox.salix_tenant_id,
        group_id: sandbox.salix_group_id,
        enroller_user_id: enroller_user_id,
        name: sandbox.sandbox_name,
        secret_hash: secret_hash,
        max_uses: 1,
        uses_count: 0,
        expires_at: expires_at
      })

    case Repo.insert(token_changeset) do
      {:ok, token} ->
        {:ok, updated_sandbox} =
          sandbox
          |> CmftSandbox.changeset(%{enroll_token_id: token.id})
          |> Repo.update()

        enroll_token_string =
          Enum.join(
            ["cmft", sandbox.salix_tenant_id, sandbox.salix_group_id, token.id, raw_secret],
            "."
          )

        {:ok, updated_sandbox, enroll_token_string}

      {:error, cs} ->
        {:error, {:validation, format_errors(cs)}}
    end
  end

  defp revoke_unconsumed_tokens_in_tx(sandbox_id) do
    now = SystemsClock.timestamp(:utc_datetime_usec)

    from(t in CmftEnrollToken,
      where: t.sandbox_id == ^sandbox_id and is_nil(t.revoked_at) and t.uses_count < t.max_uses
    )
    |> Repo.update_all(set: [revoked_at: now])
  end

  defp build_l4es_create_opts(
         %CmftSandbox{} = sandbox,
         enroll_token_string,
         cloud_origin,
         explicit_image
       ) do
    opts = [
      size: sandbox.size,
      env: %{
        "STILLFAIL_MANAGED_PROFILES" => "1",
        "CMFT_CLOUD_ORIGIN" => cloud_origin,
        "CMFT_PROJECT_ID" => sandbox.project_id,
        "CMFT_ORG_ID" => sandbox.org_id
      },
      secrets: %{
        "CMFT_ENROLL_TOKEN" => enroll_token_string
      },
      metadata: %{
        "cmft_sandbox_id" => sandbox.id,
        "cmft_project_id" => sandbox.project_id,
        "cmft_org_id" => sandbox.org_id
      }
    ]

    if is_binary(explicit_image) and explicit_image != "" do
      Keyword.put(opts, :image, explicit_image)
    else
      opts
    end
  end

  defp fetch_active_project_with_org(ref) do
    query =
      case Ecto.UUID.cast(ref) do
        {:ok, uuid} ->
          from(p in Project,
            join: o in Organization,
            on: o.id == p.org_id,
            where:
              p.id == ^uuid and is_nil(p.archived_at) and p.status == "active" and
                o.status == "active",
            select: {p, o},
            limit: 1
          )

        :error ->
          from(p in Project,
            join: o in Organization,
            on: o.id == p.org_id,
            where:
              p.salix_group_id == ^ref and is_nil(p.archived_at) and p.status == "active" and
                o.status == "active",
            select: {p, o},
            limit: 1
          )
      end

    case Repo.one(query) do
      {project, org} -> {:ok, project, org}
      nil -> {:error, :not_found}
    end
  end

  defp fetch_sandbox(id) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} ->
        case Repo.get(CmftSandbox, uuid) do
          %CmftSandbox{state: state} = sandbox when state not in ["deleting", "deleted"] ->
            {:ok, sandbox}

          _ ->
            {:error, :not_found}
        end

      :error ->
        {:error, :not_found}
    end
  end

  defp find_router_agent_id(project_id) do
    Repo.one(
      from(a in Agent,
        where: a.project_id == ^project_id and a.role == "router",
        order_by: [asc: a.created_at],
        select: a.salix_agent_id,
        limit: 1
      )
    )
  end

  defp notify_project_mcp_changed(project_id) do
    station_ids =
      Repo.all(
        from(s in CmftSandbox,
          where:
            s.project_id == ^project_id and s.state not in ["deleting", "deleted"] and
              not is_nil(s.station_id),
          select: s.station_id
        )
      )

    Enum.each(station_ids, fn station_id ->
      try do
        Events.tool_request(station_id, {:comma_station_cmft_mcp, station_id})
      rescue
        _ -> :ok
      catch
        :exit, _ -> :ok
      end
    end)
  end

  defp update_live_sandbox_state(sandbox_id, attrs)
       when is_binary(sandbox_id) and is_map(attrs) do
    Repo.transaction(fn ->
      case Repo.one(from(s in CmftSandbox, where: s.id == ^sandbox_id, lock: "FOR UPDATE")) do
        %CmftSandbox{state: state} = current when state not in ["deleting", "deleted"] ->
          case current |> CmftSandbox.changeset(attrs) |> Repo.update() do
            {:ok, updated} -> updated
            {:error, cs} -> Repo.rollback({:validation, format_errors(cs)})
          end

        _ ->
          Repo.rollback(:not_found)
      end
    end)
  end

  defp mark_sandbox_error(sandbox, reason) do
    now = SystemsClock.timestamp(:utc_datetime_usec)

    from(s in CmftSandbox,
      where: s.id == ^sandbox.id and s.state not in ["deleting", "deleted"]
    )
    |> Repo.update_all(
      set: [
        state: "error",
        last_error: format_reason(reason),
        last_synced_at: now,
        updated_at: now
      ]
    )
  end

  defp resolve_online_set(group_id, online_by_group) when is_map(online_by_group) do
    case Map.fetch(online_by_group, group_id) do
      {:ok, ids} -> MapSet.new(ids)
      :error -> online_station_ids_for_group(group_id)
    end
  end

  defp online_station_ids_for_group(group_id) do
    if Code.ensure_loaded?(@presence_mod) and function_exported?(@presence_mod, :online, 1) and
         SystemsRuntime.Proc.whereis(@presence_mod) != nil do
      try do
        apply(@presence_mod, :online, [group_id])
      rescue
        _ -> MapSet.new()
      catch
        :exit, _ -> MapSet.new()
      end
    else
      remote_online_station_ids(group_id)
    end
  end

  defp remote_online_station_ids(group_id) do
    case Enum.find(Node.list(:visible), fn node ->
           try do
             :erpc.call(node, Process, :whereis, [@presence_mod], @probe_timeout) != nil
           catch
             _, _ -> false
           end
         end) do
      nil ->
        MapSet.new()

      node ->
        try do
          :erpc.call(node, @presence_mod, :online, [group_id], @rpc_timeout)
        catch
          _, _ -> MapSet.new()
        end
    end
  end

  defp sandbox_dispatch_eligible?(%CmftSandbox{} = s, enabled_accounts_count, online?) do
    s.state not in ["deleting", "deleted"] and
      is_binary(s.station_id) and
      online?.(s.station_id) and
      enabled_accounts_count > 0 and
      verify_station_roster_group(s.station_id, s.salix_tenant_id, s.salix_group_id, s) == :ok
  end

  defp serialize_project(project, org, sandboxes, enabled_counts, online_set) do
    online? = &MapSet.member?(online_set, &1)

    serialized_sandboxes =
      Enum.map(sandboxes, fn s ->
        count = Map.get(enabled_counts, s.id, 0)
        eligible? = sandbox_dispatch_eligible?(s, count, online?)
        serialize_sandbox(s, count, online_set, eligible?)
      end)

    eligible =
      serialized_sandboxes
      |> Enum.filter(& &1["eligible"])
      |> Enum.map(& &1["station_id"])

    workspace = workspace_status(project, org, [])

    %{
      "project_id" => project.id,
      "project_name" => project.name,
      "project_slug" => project.slug,
      "org_id" => org.id,
      "org_name" => org.name,
      "org_slug" => org.slug,
      "salix_tenant_id" => org.salix_tenant_id,
      "salix_group_id" => project.salix_group_id,
      "execution_mode" => project.execution_mode,
      "cmft_config" => project.cmft_config || %{},
      "mcp_revision" => project.mcp_revision || 1,
      "eligible_station_ids" => eligible,
      "cmft_workspace" => workspace,
      "ready_for_cmft" => eligible != [] or (is_map(workspace) and workspace["ready"] == true),
      "sandboxes" => serialized_sandboxes
    }
  end

  defp serialize_sandbox_with_counts(sandbox) do
    counts = Subscriptions.enabled_account_counts_by_sandbox([sandbox.id])
    online_set = online_station_ids_for_group(sandbox.salix_group_id)
    count = Map.get(counts, sandbox.id, 0)
    eligible? = sandbox_dispatch_eligible?(sandbox, count, &MapSet.member?(online_set, &1))
    serialize_sandbox(sandbox, count, online_set, eligible?)
  end

  defp serialize_sandbox(%CmftSandbox{} = s, enabled_accounts_count, online_set) do
    eligible? =
      sandbox_dispatch_eligible?(s, enabled_accounts_count, &MapSet.member?(online_set, &1))

    serialize_sandbox(s, enabled_accounts_count, online_set, eligible?)
  end

  defp serialize_sandbox(%CmftSandbox{} = s, enabled_accounts_count, online_set, eligible?) do
    online = is_binary(s.station_id) and MapSet.member?(online_set, s.station_id)

    %{
      "id" => s.id,
      "org_id" => s.org_id,
      "project_id" => s.project_id,
      "salix_tenant_id" => s.salix_tenant_id,
      "salix_group_id" => s.salix_group_id,
      "sandbox_name" => s.sandbox_name,
      "image" => s.image,
      "size" => s.size,
      "state" => s.state,
      "desired_state" => s.desired_state,
      "station_id" => s.station_id,
      "station_online" => online,
      "enabled_accounts_count" => enabled_accounts_count,
      "eligible" => eligible?,
      "profile_revision" => s.profile_revision,
      "applied_profile_revision" => s.applied_profile_revision,
      "profile_sync_error" => s.profile_sync_error,
      "last_l4es_state" => s.last_l4es_state,
      "last_error" => s.last_error,
      "last_synced_at" => iso8601(s.last_synced_at),
      "created_at" => iso8601(s.created_at),
      "updated_at" => iso8601(s.updated_at)
    }
  end

  defp build_sandbox_name(slug_or_id) do
    clean =
      slug_or_id
      |> to_string()
      |> String.downcase()
      |> String.replace(~r/[^a-z0-9-]+/, "-")
      |> String.trim("-")
      |> String.slice(0, 42)
      |> case do
        "" -> "swarm"
        s -> s
      end

    suffix = SystemsRuntime.Proc.random_bytes(4) |> Base.encode16(case: :lower)
    "cmft-#{clean}-#{suffix}" |> String.slice(0, 63) |> String.trim_trailing("-")
  end

  defp default_cloud_origin do
    case SystemsRuntime.get_env(:comma_core, :stations) do
      kw when is_list(kw) -> Keyword.get(kw, :origin)
      _ -> nil
    end ||
      SystemsRuntime.get_env(:comma_core, :station_origin) ||
      System.get_env("COMMA_STATION_ORIGIN") ||
      "https://api.comma.surf"
  end

  defp extract_l4es_state(%{"state" => s}) when is_binary(s), do: s
  defp extract_l4es_state(%{"status" => s}) when is_binary(s), do: s
  defp extract_l4es_state(%{state: s}) when is_binary(s), do: s
  defp extract_l4es_state(_), do: nil

  defp map_l4es_state(raw, fallback) do
    case String.downcase(to_string(raw)) do
      "running" -> "running"
      "started" -> "running"
      "stopped" -> "stopped"
      "exited" -> "stopped"
      "provisioning" -> "provisioning"
      "starting" -> "provisioning"
      "restarting" -> "restarting"
      "deleting" -> "deleting"
      "deleted" -> "deleted"
      "error" -> "error"
      "failed" -> "error"
      _ -> fallback
    end
  end

  defp clamp_limit(n) when is_integer(n) and n > 0, do: min(n, @max_limit)
  defp clamp_limit(_), do: @default_limit

  defp non_empty_string(val) when is_binary(val) do
    trimmed = String.trim(val)
    if trimmed == "", do: nil, else: trimmed
  end

  defp non_empty_string(_), do: nil

  defp format_reason(reason) when is_binary(reason), do: String.slice(reason, 0, 500)
  defp format_reason(reason), do: reason |> inspect() |> String.slice(0, 500)

  defp iso8601(%DateTime{} = dt), do: DateTime.to_iso8601(dt)
  defp iso8601(_), do: nil

  defp format_errors(cs) do
    Ecto.Changeset.traverse_errors(cs, fn {msg, opts} ->
      Enum.reduce(opts, msg, fn {k, v}, acc ->
        String.replace(acc, "%{#{k}}", to_string(v))
      end)
    end)
  end
end
