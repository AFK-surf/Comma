defmodule BridgeForTeams.Cmft.Subscriptions do
  @moduledoc """
  Thin BridgeForTeams facade over `SalixAgent.CmftProfiles` (which stores all
  CMFT hosted subscription accounts directly in `SalixAgent.SubscriptionStore`
  under `SalixStore.Ids.cmft_pool_tenant_id/0`).

  Coordinates `cmft_sandboxes.profile_revision` bumps and station PubSub push
  notifications (`managed_profiles`, `managed_profiles_refresh`) without
  maintaining any parallel account table or custom encryption key.
  """

  import Ecto.Query

  alias BridgeForTeams.Repo
  alias BridgeForTeams.Schema.CmftSandbox
  alias SalixStore.Stations.Events

  @profiles_mod :"Elixir.SalixAgent.CmftProfiles"
  @salix_repo :"Elixir.SalixStore.Repo"
  @call_timeout 15_000
  @probe_timeout 1_500

  # ── Pools ──────────────────────────────────────────────────────────────

  def list_pools(opts \\ []) do
    case rpc(:list_pools, [opts]) do
      %{"pools" => pools} = page ->
        sandbox_ids =
          pools
          |> Enum.flat_map(fn pool ->
            Enum.map(pool["accounts"] || [], & &1["sandbox_id"])
          end)
          |> Enum.filter(&is_binary/1)
          |> Enum.uniq()

        sandboxes_by_id =
          if sandbox_ids == [] do
            %{}
          else
            Repo.all(from(s in CmftSandbox, where: s.id in ^sandbox_ids))
            |> Map.new(&{&1.id, &1})
          end

        enriched_pools =
          Enum.map(pools, fn pool ->
            accounts =
              Enum.map(pool["accounts"] || [], fn acct ->
                enrich_account_from_map(acct, sandboxes_by_id)
              end)

            Map.put(pool, "accounts", accounts)
          end)

        Map.put(page, "pools", enriched_pools)

      {:error, _} = err ->
        err

      _ ->
        {:error, :profiles_unavailable}
    end
  end

  defp enrich_account_from_map(acct, sandboxes_by_id) when is_map(acct) do
    case acct["sandbox_id"] do
      id when is_binary(id) ->
        case Map.get(sandboxes_by_id, id) do
          %CmftSandbox{} = sbx ->
            acct
            |> Map.put("sandbox_name", sbx.sandbox_name)
            |> Map.put("project_id", sbx.project_id)
            |> Map.put("station_id", sbx.station_id)

          nil ->
            acct
        end

      _ ->
        acct
    end
  end

  def create_pool(attrs), do: rpc(:create_pool, [attrs])
  def update_pool(pool_id, attrs), do: rpc(:update_pool, [pool_id, attrs])
  def delete_pool(pool_id), do: rpc(:delete_pool, [pool_id])

  # ── Accounts ───────────────────────────────────────────────────────────

  def add_account(pool_id, attrs) when is_binary(pool_id) and is_map(attrs) do
    with :ok <- validate_optional_target_sandbox(attrs["sandbox_id"] || attrs[:sandbox_id]),
         {:ok, account, affected_sandboxes} <- rpc(:add_account, [pool_id, attrs]) do
      bump_and_notify_sandboxes(affected_sandboxes)
      {:ok, enrich_account(account)}
    end
  end

  def update_account(account_id, attrs) when is_binary(account_id) and is_map(attrs) do
    with {:ok, account, affected_sandboxes} <- rpc(:update_account, [account_id, attrs]) do
      bump_and_notify_sandboxes(affected_sandboxes)
      {:ok, enrich_account(account)}
    end
  end

  def delete_account(account_id) when is_binary(account_id) do
    with {:ok, affected_sandboxes} <- rpc(:delete_account, [account_id]) do
      bump_and_notify_sandboxes(affected_sandboxes)
      :ok
    end
  end

  def assign_account(account_id, target_sandbox_id) when is_binary(account_id) do
    with :ok <- validate_optional_target_sandbox(target_sandbox_id),
         {:ok, account, affected_sandboxes} <-
           rpc(:assign_account, [account_id, target_sandbox_id]) do
      bump_and_notify_sandboxes(affected_sandboxes)
      {:ok, enrich_account(account)}
    end
  end

  def refresh_account(account_id) when is_binary(account_id) do
    with {:ok, sandbox_id} <- rpc(:get_account_sandbox_id, [account_id]),
         true <- is_binary(sandbox_id) || {:error, :account_unassigned},
         %CmftSandbox{station_id: station_id} when is_binary(station_id) <-
           Repo.get(CmftSandbox, sandbox_id) do
      broadcast_station(station_id, {:comma_station_cmft_profiles_refresh, [account_id]})
      {:ok, %{"account_id" => account_id, "station_id" => station_id, "requested" => true}}
    else
      nil -> {:error, :account_unassigned}
      %CmftSandbox{station_id: nil} -> {:error, :sandbox_not_enrolled}
      {:error, _} = err -> err
    end
  end

  def unassign_sandbox_accounts(sandbox_id) when is_binary(sandbox_id) do
    rpc(:unassign_sandbox_accounts, [sandbox_id])
  end

  def enabled_account_counts_by_sandbox([]), do: %{}

  def enabled_account_counts_by_sandbox(sandbox_ids) when is_list(sandbox_ids) do
    case rpc(:enabled_account_counts_by_sandbox, [sandbox_ids]) do
      map when is_map(map) -> map
      _ -> %{}
    end
  end

  @doc """
  Enabled Profiles per sandbox that are not rate limited at `now_ms`:
  `{:ok, counts}`, or `{:error, reason}` when the Profile store cannot be
  read (never mistaken for no Profile).
  """
  def usable_account_counts_by_sandbox([], _now_ms), do: {:ok, %{}}

  def usable_account_counts_by_sandbox(sandbox_ids, now_ms)
      when is_list(sandbox_ids) and is_integer(now_ms) do
    case rpc(:usable_account_counts_by_sandbox, [sandbox_ids, now_ms]) do
      {:ok, map} when is_map(map) -> {:ok, map}
      {:error, _} = error -> error
      _ -> {:error, :profiles_unavailable}
    end
  end

  # ── Monoid v3 `managed_profiles` wire protocol ─────────────────────────

  def managed_profiles_frame(station_id) when is_binary(station_id) do
    case Repo.one(
           from(s in CmftSandbox,
             where: s.station_id == ^station_id and s.state != "deleted",
             limit: 1
           )
         ) do
      nil ->
        :not_managed

      %CmftSandbox{} = sandbox ->
        case BridgeForTeams.Cmft.verify_station_roster_group(
               station_id,
               sandbox.salix_tenant_id,
               sandbox.salix_group_id
             ) do
          :ok ->
            rpc(:build_managed_profiles_frame, [sandbox.id, sandbox.profile_revision])

          {:error, _reason} ->
            :not_managed
        end
    end
  end

  def record_managed_profiles_status(station_id, payload)
      when is_binary(station_id) and is_map(payload) do
    case Repo.one(
           from(s in CmftSandbox,
             where: s.station_id == ^station_id and s.state != "deleted",
             limit: 1
           )
         ) do
      nil ->
        {:error, :not_managed}

      %CmftSandbox{} = sandbox ->
        case BridgeForTeams.Cmft.verify_station_roster_group(
               station_id,
               sandbox.salix_tenant_id,
               sandbox.salix_group_id
             ) do
          :ok ->
            do_record_managed_profiles_status(sandbox, payload)

          {:error, reason} ->
            {:error, reason}
        end
    end
  end

  defp do_record_managed_profiles_status(sandbox, payload) do
    now = SystemsClock.timestamp(:utc_datetime_usec)
    applied_rev = parse_optional_int(payload["applied_revision"])
    sync_error = parse_optional_string(payload["error"], 1000)

    sandbox_updates =
      %{last_synced_at: now, profile_sync_error: sync_error}
      |> then(fn map ->
        if is_integer(applied_rev),
          do: Map.put(map, :applied_profile_revision, applied_rev),
          else: map
      end)

    {:ok, _} =
      sandbox
      |> CmftSandbox.changeset(sandbox_updates)
      |> Repo.update()

    profiles_list = if is_list(payload["profiles"]), do: payload["profiles"], else: []
    _ = rpc(:record_profiles_status, [sandbox.id, profiles_list])
    :ok
  end

  # ── Helpers ────────────────────────────────────────────────────────────

  defp bump_and_notify_sandboxes([]), do: :ok

  defp bump_and_notify_sandboxes(sandbox_ids) do
    station_ids =
      sandbox_ids
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()
      |> Enum.flat_map(fn sandbox_id ->
        case Repo.get(CmftSandbox, sandbox_id) do
          nil ->
            []

          %CmftSandbox{} = sandbox ->
            {:ok, updated} =
              sandbox
              |> CmftSandbox.changeset(%{profile_revision: sandbox.profile_revision + 1})
              |> Repo.update()

            if is_binary(updated.station_id), do: [updated.station_id], else: []
        end
      end)

    Enum.each(Enum.uniq(station_ids), fn station_id ->
      broadcast_station(station_id, {:comma_station_cmft_profiles, station_id})
    end)
  end

  defp enrich_account(account) when is_map(account) do
    case account["sandbox_id"] do
      sid when is_binary(sid) ->
        case Repo.get(CmftSandbox, sid) do
          %CmftSandbox{} = s ->
            account
            |> Map.put("sandbox_name", s.sandbox_name)
            |> Map.put("project_id", s.project_id)
            |> Map.put("station_id", s.station_id)

          nil ->
            account
        end

      _ ->
        account
    end
  end

  defp validate_optional_target_sandbox(nil), do: :ok

  defp validate_optional_target_sandbox(sandbox_id) when is_binary(sandbox_id) do
    case Ecto.UUID.cast(sandbox_id) do
      {:ok, uuid} ->
        case Repo.get(CmftSandbox, uuid) do
          %CmftSandbox{state: state} when state != "deleted" -> :ok
          _ -> {:error, :sandbox_not_found}
        end

      :error ->
        {:error, :sandbox_not_found}
    end
  end

  defp validate_optional_target_sandbox(_), do: {:error, :sandbox_not_found}

  defp broadcast_station(station_id, msg) do
    try do
      Events.tool_request(station_id, msg)
    rescue
      _ -> :ok
    catch
      :exit, _ -> :ok
    end
  end

  defp rpc(fun, args) do
    if Code.ensure_loaded?(@profiles_mod) and SystemsRuntime.Proc.whereis(@salix_repo) != nil do
      apply(@profiles_mod, fun, args)
    else
      case find_salix_agent_node() do
        nil ->
          {:error, :profiles_unavailable}

        node ->
          try do
            :erpc.call(node, @profiles_mod, fun, args, @call_timeout)
          catch
            _, _ -> {:error, :profiles_unavailable}
          end
      end
    end
  end

  defp find_salix_agent_node do
    Enum.find(Node.list(:visible), fn node ->
      try do
        :erpc.call(node, Code, :ensure_loaded?, [@profiles_mod], @probe_timeout) == true
      catch
        _, _ -> false
      end
    end)
  end

  defp parse_optional_int(val) when is_integer(val), do: val
  defp parse_optional_int(_), do: nil

  defp parse_optional_string(val, max_len) when is_binary(val) do
    trimmed = String.trim(val)
    if trimmed == "", do: nil, else: String.slice(trimmed, 0, max_len)
  end

  defp parse_optional_string(_, _), do: nil
end
