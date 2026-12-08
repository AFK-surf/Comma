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
  defdelegate managed_profiles_frame(station_id), to: Subscriptions
  defdelegate record_managed_profiles_status(station_id, payload), to: Subscriptions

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
                s.project_id == ^project.id and s.state != "deleted" and not is_nil(s.station_id),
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
              online?.(s.station_id) and Map.get(enabled_counts, s.id, 0) > 0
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

              {:ok, updated} =
                sandbox
                |> CmftSandbox.changeset(%{
                  state: mapped_state,
                  last_l4es_state: l4es_state,
                  last_error: nil,
                  last_synced_at: SystemsClock.timestamp(:utc_datetime_usec)
                })
                |> Repo.update()

              {:ok, serialize_sandbox(updated, 0, MapSet.new())}

            {:error, reason} ->
              {:ok, errored} =
                sandbox
                |> CmftSandbox.changeset(%{
                  state: "error",
                  last_error: format_reason(reason),
                  last_synced_at: SystemsClock.timestamp(:utc_datetime_usec)
                })
                |> Repo.update()

              {:error, {:l4es_error, reason, serialize_sandbox(errored, 0, MapSet.new())}}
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
             revoke_unconsumed_tokens_in_tx(sandbox.id)

             case issue_enroll_token_in_tx(sandbox, "cmft-restart") do
               {:ok, updated_sandbox, token_str} -> {updated_sandbox, token_str}
               {:error, reason} -> Repo.rollback(reason)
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

          {:ok, updated} =
            sandbox
            |> CmftSandbox.changeset(%{
              state: map_l4es_state(l4es_state, "running"),
              desired_state: "running",
              last_l4es_state: l4es_state,
              last_error: nil,
              last_synced_at: SystemsClock.timestamp(:utc_datetime_usec)
            })
            |> Repo.update()

          {:ok, serialize_sandbox_with_counts(updated)}

        {:error, reason} ->
          mark_sandbox_error(sandbox, reason)
          {:error, {:l4es_error, reason}}
      end
    end
  end

  def stop_sandbox(sandbox_id) when is_binary(sandbox_id) do
    with {:ok, sandbox} <- fetch_sandbox(sandbox_id) do
      case L4ESClient.impl().stop_sandbox(sandbox.salix_group_id, sandbox.sandbox_name) do
        res when res == :ok or elem(res, 0) == :ok ->
          l4es_state =
            if(is_tuple(res), do: extract_l4es_state(elem(res, 1)), else: nil) || "stopped"

          {:ok, updated} =
            sandbox
            |> CmftSandbox.changeset(%{
              state: map_l4es_state(l4es_state, "stopped"),
              desired_state: "stopped",
              last_l4es_state: l4es_state,
              last_error: nil,
              last_synced_at: SystemsClock.timestamp(:utc_datetime_usec)
            })
            |> Repo.update()

          {:ok, serialize_sandbox_with_counts(updated)}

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

          {:ok, updated} =
            sandbox
            |> CmftSandbox.changeset(%{
              state: map_l4es_state(l4es_state, sandbox.state),
              last_l4es_state: l4es_state,
              last_error: nil,
              last_synced_at: SystemsClock.timestamp(:utc_datetime_usec)
            })
            |> Repo.update()

          {:ok, serialize_sandbox_with_counts(updated)}

        {:error, reason} ->
          mark_sandbox_error(sandbox, reason)
          {:error, {:l4es_error, reason}}
      end
    end
  end

  @doc """
  Deletes a CMFT sandbox in strict fail-closed order:
  1. Remove its station from `SalixStore.Stations` Roster (if enrolled). If
     roster removal fails, return the error and keep `station_id` intact so
     the operator can safely retry.
  2. Delete the L4ES sandbox (treating `:ok` or `{:error, :not_found}` as gone).
  3. Unassign hosted subscription accounts in `SubscriptionStore`, revoke
     enroll tokens, mark sandbox `deleted` / `station_id: nil`, and broadcast
     `Events.station_removed` + `Events.roster_changed`.
  """
  def delete_sandbox(sandbox_id) when is_binary(sandbox_id) do
    with {:ok, sandbox} <- fetch_sandbox(sandbox_id),
         :ok <- remove_station_from_roster(sandbox) do
      l4es_res = L4ESClient.impl().delete_sandbox(sandbox.salix_group_id, sandbox.sandbox_name)

      case l4es_res do
        res when res == :ok or elem(res, 0) == :ok or res == {:error, :not_found} ->
          _ = Subscriptions.unassign_sandbox_accounts(sandbox.id)
          now = SystemsClock.timestamp(:utc_datetime_usec)

          Repo.transaction(fn ->
            from(t in CmftEnrollToken,
              where: t.sandbox_id == ^sandbox.id and is_nil(t.revoked_at)
            )
            |> Repo.update_all(set: [revoked_at: now])

            {:ok, deleted} =
              sandbox
              |> CmftSandbox.changeset(%{
                state: "deleted",
                desired_state: "deleted",
                station_id: nil,
                last_error: nil,
                last_synced_at: now
              })
              |> Repo.update()

            deleted
          end)
          |> case do
            {:ok, deleted} ->
              if is_binary(sandbox.station_id) do
                broadcast_station_removed(sandbox.station_id, sandbox.salix_group_id)
              end

              {:ok, serialize_sandbox(deleted, 0, MapSet.new())}

            {:error, reason} ->
              {:error, reason}
          end

        {:error, reason} ->
          mark_sandbox_error(sandbox, reason)
          {:error, {:l4es_error, reason}}
      end
    end
  end

  defp remove_station_from_roster(%CmftSandbox{station_id: nil}), do: :ok

  defp remove_station_from_roster(%CmftSandbox{
         salix_tenant_id: tenant_id,
         salix_group_id: group_id,
         station_id: station_id
       }) do
    roster_mod =
      SystemsRuntime.get_env(
        :bridge_for_teams_core,
        :cmft_station_roster_mod,
        SalixStore.Stations
      )

    case roster_mod.remove(tenant_id, group_id, station_id) do
      :ok -> :ok
      {:error, :not_found} -> :ok
      {:error, :station_removed} -> :ok
      {:error, reason} -> {:error, {:roster_remove_failed, reason}}
    end
  end

  defp broadcast_station_removed(station_id, group_id) do
    try do
      Events.station_removed(station_id)
      Events.roster_changed(group_id)
    rescue
      _ -> :ok
    catch
      :exit, _ -> :ok
    end
  end

  # ── Enrollment Token & Station Binding ─────────────────────────────────

  def consume_enroll_token(tenant_id, group_id, token_id, secret)
      when is_binary(tenant_id) and is_binary(group_id) and is_binary(token_id) and
             is_binary(secret) do
    now = SystemsClock.timestamp(:utc_datetime_usec)

    with {:ok, uuid} <- Ecto.UUID.cast(token_id) do
      Repo.transaction(fn ->
        case Repo.one(
               from(t in CmftEnrollToken,
                 where: t.id == ^uuid,
                 lock: "FOR UPDATE"
               )
             ) do
          nil ->
            Repo.rollback(:token_expired_or_used)

          %CmftEnrollToken{} = token ->
            secret_hash = :crypto.hash(:sha256, secret)

            cond do
              token.tenant_id != tenant_id or token.group_id != group_id ->
                Repo.rollback(:token_expired_or_used)

              not is_nil(token.revoked_at) ->
                Repo.rollback(:token_expired_or_used)

              DateTime.compare(token.expires_at, now) != :gt ->
                Repo.rollback(:token_expired_or_used)

              token.uses_count >= token.max_uses ->
                Repo.rollback(:token_expired_or_used)

              not :crypto.hash_equals(token.secret_hash, secret_hash) ->
                Repo.rollback(:token_expired_or_used)

              true ->
                {:ok, updated} =
                  token
                  |> CmftEnrollToken.changeset(%{uses_count: token.uses_count + 1})
                  |> Repo.update()

                %{
                  "tenant_id" => updated.tenant_id,
                  "group_id" => updated.group_id,
                  "user_id" => updated.enroller_user_id,
                  "name" => updated.name,
                  "sandbox_id" => updated.sandbox_id,
                  "project_id" => updated.project_id,
                  "org_id" => updated.org_id,
                  "cmft" => true
                }
            end
        end
      end)
    else
      :error -> {:error, :token_expired_or_used}
    end
  end

  def register_managed_station(sandbox_id, station_id)
      when is_binary(sandbox_id) and is_binary(station_id) do
    now = SystemsClock.timestamp(:utc_datetime_usec)

    with {:ok, uuid} <- Ecto.UUID.cast(sandbox_id) do
      Repo.transaction(fn ->
        from(s in CmftSandbox,
          where: s.station_id == ^station_id and s.id != ^uuid
        )
        |> Repo.update_all(set: [station_id: nil, updated_at: now])

        case Repo.get(CmftSandbox, uuid) do
          nil ->
            Repo.rollback(:sandbox_not_found)

          %CmftSandbox{state: "deleted"} ->
            Repo.rollback(:sandbox_deleted)

          %CmftSandbox{} = sandbox ->
            {:ok, updated} =
              sandbox
              |> CmftSandbox.changeset(%{
                station_id: station_id,
                state: if(sandbox.state == "provisioning", do: "running", else: sandbox.state),
                last_synced_at: now
              })
              |> Repo.update()

            updated
        end
      end)
      |> case do
        {:ok, _updated} -> :ok
        {:error, reason} -> {:error, reason}
      end
    else
      :error -> {:error, :sandbox_not_found}
    end
  end

  def unregister_managed_station(station_id) when is_binary(station_id) do
    now = SystemsClock.timestamp(:utc_datetime_usec)

    from(s in CmftSandbox, where: s.station_id == ^station_id)
    |> Repo.update_all(set: [station_id: nil, updated_at: now])

    :ok
  end

  def unregister_managed_station_outside_group(station_id, group_id)
      when is_binary(station_id) and is_binary(group_id) do
    now = SystemsClock.timestamp(:utc_datetime_usec)

    from(s in CmftSandbox, where: s.station_id == ^station_id and s.salix_group_id != ^group_id)
    |> Repo.update_all(set: [station_id: nil, updated_at: now])

    :ok
  end

  @doc """
  Verifies that `station_id` is currently active in `SalixStore.Stations` Roster
  and still belongs to `(expected_tenant_id, expected_group_id)`.
  """
  def verify_station_roster_group(station_id, expected_tenant_id, expected_group_id)
      when is_binary(station_id) and is_binary(expected_tenant_id) and
             is_binary(expected_group_id) do
    roster_mod =
      SystemsRuntime.get_env(
        :bridge_for_teams_core,
        :cmft_station_roster_mod,
        SalixStore.Stations
      )

    case roster_mod.active_station(station_id) do
      {:ok, %{tenant_id: ^expected_tenant_id, group_id: ^expected_group_id}} ->
        :ok

      {:ok, _other_group} ->
        {:error, :station_group_mismatch}

      {:error, :station_removed} ->
        {:error, :station_removed}

      {:error, _} ->
        {:error, :station_not_enrolled}
    end
  end

  def is_managed_station?(station_id) when is_binary(station_id) do
    Repo.exists?(
      from(s in CmftSandbox,
        where: s.station_id == ^station_id and s.state != "deleted"
      )
    )
  end

  # ── Monoid v3 Primitive 2: `managed_mcp_servers` ───────────────────────

  def managed_mcp_servers_frame(station_id, origin \\ nil) when is_binary(station_id) do
    case Repo.one(
           from(s in CmftSandbox,
             join: p in Project,
             on: p.id == s.project_id,
             join: o in Organization,
             on: o.id == p.org_id,
             where: s.station_id == ^station_id and s.state != "deleted",
             select: {s, p, o},
             limit: 1
           )
         ) do
      nil ->
        :not_managed

      {_sandbox, %Project{} = project, %Organization{} = org} ->
        case verify_station_roster_group(station_id, org.salix_tenant_id, project.salix_group_id) do
          :ok ->
            resolved_origin = non_empty_string(origin) || default_cloud_origin()

            servers =
              if project.execution_mode == "cmft" and is_nil(project.archived_at) and
                   project.status == "active" and org.status == "active" do
                %{
                  "cft" => %{
                    "type" => "http",
                    "url" =>
                      String.trim_trailing(resolved_origin, "/") <> "/v1/comma/stations/mcp",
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

          {:error, _reason} ->
            :not_managed
        end
    end
  end

  def station_mcp_context(station_id) when is_binary(station_id) do
    case Repo.one(
           from(s in CmftSandbox,
             join: p in Project,
             on: p.id == s.project_id,
             join: o in Organization,
             on: o.id == p.org_id,
             where: s.station_id == ^station_id and s.state != "deleted",
             select: {s, p, o},
             limit: 1
           )
         ) do
      nil ->
        {:error, :not_managed}

      {sandbox, %Project{} = project, %Organization{} = org} ->
        with :ok <-
               verify_station_roster_group(
                 station_id,
                 org.salix_tenant_id,
                 project.salix_group_id
               ) do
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

  def authorize_channel_outbound(station_id, thread_key)
      when is_binary(station_id) and is_binary(thread_key) do
    with {:ok, ctx} <- station_mcp_context(station_id) do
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
        where: s.project_id == ^project_id and s.station_id == ^machine and s.state != "deleted"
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
          %CmftSandbox{state: state} = sandbox when state != "deleted" -> {:ok, sandbox}
          _ -> {:error, :not_found}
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
            s.project_id == ^project_id and s.state != "deleted" and not is_nil(s.station_id),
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

  defp mark_sandbox_error(sandbox, reason) do
    sandbox
    |> CmftSandbox.changeset(%{
      state: "error",
      last_error: format_reason(reason),
      last_synced_at: SystemsClock.timestamp(:utc_datetime_usec)
    })
    |> Repo.update()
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

  defp serialize_project(project, org, sandboxes, enabled_counts, online_set) do
    eligible =
      sandboxes
      |> Enum.filter(fn s ->
        is_binary(s.station_id) and MapSet.member?(online_set, s.station_id) and
          Map.get(enabled_counts, s.id, 0) > 0
      end)
      |> Enum.map(& &1.station_id)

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
      "sandboxes" =>
        Enum.map(sandboxes, fn s ->
          serialize_sandbox(s, Map.get(enabled_counts, s.id, 0), online_set)
        end)
    }
  end

  defp serialize_sandbox_with_counts(sandbox) do
    counts = Subscriptions.enabled_account_counts_by_sandbox([sandbox.id])
    online_set = online_station_ids_for_group(sandbox.salix_group_id)
    serialize_sandbox(sandbox, Map.get(counts, sandbox.id, 0), online_set)
  end

  defp serialize_sandbox(%CmftSandbox{} = s, enabled_accounts_count, online_set) do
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
      "eligible" => online and enabled_accounts_count > 0,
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
