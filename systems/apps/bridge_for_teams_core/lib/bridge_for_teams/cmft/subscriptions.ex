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
    target_sandbox_id = attrs["sandbox_id"] || attrs[:sandbox_id]

    with {:ok, account, affected_sandboxes} <-
           with_live_target_sandbox(target_sandbox_id, fn canonical_id ->
             attrs = put_canonical_sandbox_id(attrs, canonical_id)
             rpc(:add_account, [pool_id, attrs])
           end) do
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
    with {:ok, account, affected_sandboxes} <-
           with_live_target_sandbox(target_sandbox_id, fn canonical_id ->
             rpc(:assign_account, [account_id, canonical_id])
           end) do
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
    canonical_id =
      case Ecto.UUID.cast(String.trim(sandbox_id)) do
        {:ok, uuid} -> uuid
        :error -> String.downcase(String.trim(sandbox_id))
      end

    rpc(:unassign_sandbox_accounts, [canonical_id])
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

  def managed_profiles_frame(station_id, expected_enrolled_at_us \\ nil)
      when is_binary(station_id) do
    case Repo.one(
           from(s in CmftSandbox,
             where: s.station_id == ^station_id and s.state not in ["deleting", "deleted"],
             limit: 1
           )
         ) do
      nil ->
        :not_managed

      %CmftSandbox{} = sandbox ->
        with :ok <-
               BridgeForTeams.Cmft.verify_station_roster_group(
                 station_id,
                 sandbox.salix_tenant_id,
                 sandbox.salix_group_id,
                 sandbox
               ),
             :ok <-
               BridgeForTeams.Cmft.verify_socket_generation(sandbox, expected_enrolled_at_us) do
          rpc(:build_managed_profiles_frame, [
            sandbox.id,
            sandbox.profile_revision,
            sandbox.binding_seq || 0
          ])
        else
          {:error, _reason} ->
            :not_managed
        end
    end
  end

  def record_managed_profiles_status(station_id, payload, expected_enrolled_at_us \\ nil)
      when is_binary(station_id) and is_map(payload) do
    case Repo.one(
           from(s in CmftSandbox,
             where: s.station_id == ^station_id and s.state not in ["deleting", "deleted"],
             limit: 1
           )
         ) do
      nil ->
        {:error, :not_managed}

      %CmftSandbox{} = sandbox ->
        with :ok <-
               BridgeForTeams.Cmft.verify_station_roster_group(
                 station_id,
                 sandbox.salix_tenant_id,
                 sandbox.salix_group_id,
                 sandbox
               ),
             :ok <-
               BridgeForTeams.Cmft.verify_socket_generation(sandbox, expected_enrolled_at_us) do
          do_record_managed_profiles_status(sandbox, payload, expected_enrolled_at_us)
        end
    end
  end

  defp do_record_managed_profiles_status(sandbox, payload, expected_enrolled_at_us) do
    now = SystemsClock.timestamp(:utc_datetime_usec)
    applied_rev = parse_optional_int(payload["applied_revision"])
    sync_error = parse_optional_string(payload["error"], 1000)

    set_fields =
      [last_synced_at: now, profile_sync_error: sync_error, updated_at: now]
      |> then(fn fields ->
        if is_integer(applied_rev),
          do: Keyword.put(fields, :applied_profile_revision, applied_rev),
          else: fields
      end)

    binding_query =
      from(s in CmftSandbox,
        where:
          s.id == ^sandbox.id and s.station_id == ^sandbox.station_id and
            s.state not in ["deleting", "deleted"],
        select: s.binding_seq
      )
      |> then(fn q ->
        if is_integer(expected_enrolled_at_us) do
          from(s in q, where: s.bound_station_enrolled_at_us == ^expected_enrolled_at_us)
        else
          q
        end
      end)

    update_query =
      if is_integer(applied_rev) do
        from(s in binding_query,
          where: is_nil(s.applied_profile_revision) or s.applied_profile_revision <= ^applied_rev
        )
      else
        from(s in binding_query, where: is_nil(s.applied_profile_revision))
      end

    case Repo.update_all(update_query, set: set_fields) do
      {1, [binding_seq]} ->
        profiles_list = if is_list(payload["profiles"]), do: payload["profiles"], else: []

        _ =
          rpc(:record_profiles_status, [
            sandbox.id,
            profiles_list,
            {binding_seq || 0, applied_rev}
          ])

        :ok

      _ ->
        # Distinguish a benign stale/unversioned status report (where the
        # binding is still current, only `applied_profile_revision` moved
        # ahead) from a genuine binding/generation mismatch.
        if Repo.exists?(binding_query) do
          :ok
        else
          {:error, :station_generation_mismatch}
        end
    end
  end

  # ── Helpers ────────────────────────────────────────────────────────────

  defp bump_and_notify_sandboxes([]), do: :ok

  defp bump_and_notify_sandboxes(sandbox_ids) do
    ids =
      sandbox_ids
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    now = SystemsClock.timestamp(:utc_datetime_usec)

    station_ids =
      if ids == [] do
        []
      else
        {_count, returned_station_ids} =
          from(s in CmftSandbox, where: s.id in ^ids, select: s.station_id)
          |> Repo.update_all(inc: [profile_revision: 1], set: [updated_at: now])

        Enum.filter(returned_station_ids, &is_binary/1)
      end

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

  defp with_live_target_sandbox(nil, fun), do: fun.(nil)
  defp with_live_target_sandbox("", fun), do: fun.(nil)

  defp with_live_target_sandbox(sandbox_id, fun) when is_binary(sandbox_id) do
    case Ecto.UUID.cast(String.trim(sandbox_id)) do
      {:ok, uuid} ->
        case Repo.transaction(fn ->
               case Repo.one(from(s in CmftSandbox, where: s.id == ^uuid, lock: "FOR UPDATE")) do
                 %CmftSandbox{state: state} when state not in ["deleting", "deleted"] ->
                   case fun.(uuid) do
                     {:ok, _, _} = ok -> ok
                     {:error, reason} -> Repo.rollback(reason)
                   end

                 _ ->
                   Repo.rollback(:sandbox_not_found)
               end
             end) do
          {:ok, res} -> res
          {:error, reason} -> {:error, reason}
        end

      :error ->
        {:error, :sandbox_not_found}
    end
  end

  defp with_live_target_sandbox(_other, _fun), do: {:error, :sandbox_not_found}

  defp put_canonical_sandbox_id(attrs, nil), do: attrs

  defp put_canonical_sandbox_id(attrs, canonical_id) when is_binary(canonical_id) do
    attrs
    |> Map.delete(:sandbox_id)
    |> Map.put("sandbox_id", canonical_id)
  end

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
    profiles_mod =
      SystemsRuntime.get_env(:bridge_for_teams_core, :cmft_profiles_mod, @profiles_mod)

    if Code.ensure_loaded?(profiles_mod) and SystemsRuntime.Proc.whereis(@salix_repo) != nil do
      apply(profiles_mod, fun, args)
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
