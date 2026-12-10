defmodule SalixAgent.CmftProfiles do
  @moduledoc """
  CMFT subscription pool and Profile management backed directly by the native
  `SalixAgent.SubscriptionStore` Profile schema (`subscription_accounts` table
  under dedicated system tenant `SalixStore.Ids.cmft_pool_tenant_id/0`) and
  `SalixStore.TenantConfigs` (pool registry).

  Native Profile alignment:
  - Accounts are written using native `SubscriptionStore` Profile fields
    (`id`, `credential` = `"subscription"` | `"api_key"`, `source`, `name`,
    `email`, `disabled`, `status`, `quota`, `credentials`, `managed_by` =
    `"cmft_station"`), so `SubscriptionStore.public/1` and `wire_kind/1` read
    them directly without translation shims.
  - `SalixAgent.SubscriptionQuotaWorker` and cloud `AccountPool` refresh/quota
    paths explicitly exclude `managed_by = "cmft_station"` because OAuth
    refresh tokens belong exclusively to the CMFT station after one-time
    handover.
  - Credential sealing/opening uses `SubscriptionStore.seal/3` and
    `SubscriptionStore.open/3` exclusively (mandatory 32-byte
    `:salix_agent, :subscription_storage_key`; fail-closed on missing/wrong key).
  - Atomic single-transaction `FOR UPDATE` row locking serializes OAuth
    one-time handover + `managed_profiles` frame assembly against concurrent
    `assign_account/2` moves, guaranteeing two sandboxes can never receive the
    same OAuth credential.
  - Pool list queries push pagination down before loading accounts, and strip
    `credentials` in SQL (`value - 'credentials'`).
  """

  alias SalixAgent.SubscriptionStore
  alias SalixStore.{Ids, Repo, TenantConfigs}

  @pools_config_key "cmft_subscription_pools"
  @managed_by "cmft_station"
  @providers ~w(anthropic openai gemini)
  @auth_kinds ~w(oauth_token api_key session_json)
  @default_limit 50
  @max_limit 100

  def tenant_id, do: Ids.cmft_pool_tenant_id()

  # ── Pools (stored in SalixStore.TenantConfigs under cmft_pool_tenant_id) ─

  def list_pools(opts \\ []) do
    {limit, offset} = parse_pagination(opts)
    pools = load_pools() |> Enum.sort_by(& &1["name"])
    total = length(pools)
    page_pools = pools |> Enum.drop(offset) |> Enum.take(limit)
    page_pool_ids = Enum.map(page_pools, & &1["id"])
    accounts_by_pool = load_accounts_for_pools_no_secrets(page_pool_ids)

    items =
      Enum.map(page_pools, fn pool ->
        accts = Map.get(accounts_by_pool, pool["id"], [])

        %{
          "id" => pool["id"],
          "name" => pool["name"],
          "provider" => pool["provider"],
          "description" => pool["description"],
          "metadata" => pool["metadata"] || %{},
          "account_count" => length(accts),
          "assigned_count" => Enum.count(accts, &(&1["cmft_sandbox_id"] != nil)),
          "accounts" => Enum.map(accts, &serialize_account(&1, %{})),
          "created_at" => pool["created_at"],
          "updated_at" => pool["updated_at"]
        }
      end)

    %{
      "pools" => items,
      "total" => total,
      "limit" => limit,
      "offset" => offset,
      "has_more" => offset + length(items) < total
    }
  end

  def create_pool(attrs) when is_map(attrs) do
    name = parse_optional_string(get_key(attrs, "name", :name), 120)
    provider = get_key(attrs, "provider", :provider)
    description = parse_optional_string(get_key(attrs, "description", :description), 500)

    cond do
      name == nil ->
        {:error, {:validation, %{name: ["is required"]}}}

      provider not in @providers ->
        {:error, {:validation, %{provider: ["must be one of: anthropic, openai, gemini"]}}}

      true ->
        now = iso_now()

        pool = %{
          "id" => SystemsRuntime.Proc.uuid(),
          "name" => name,
          "provider" => provider,
          "description" => description,
          "metadata" => %{},
          "created_at" => now,
          "updated_at" => now
        }

        with_pools_lock(fn pools ->
          if Enum.any?(pools, &(&1["name"] == name)) do
            {:error, {:validation, %{name: ["has already been taken"]}}}
          else
            {:ok, pools ++ [pool],
             Map.merge(pool, %{"account_count" => 0, "assigned_count" => 0, "accounts" => []})}
          end
        end)
    end
  end

  def update_pool(pool_id, attrs) when is_binary(pool_id) and is_map(attrs) do
    with_pools_lock(fn pools ->
      case Enum.find_index(pools, &(&1["id"] == pool_id)) do
        nil ->
          {:error, :not_found}

        idx ->
          existing = Enum.at(pools, idx)

          new_name =
            if Map.has_key?(attrs, "name") or Map.has_key?(attrs, :name) do
              parse_optional_string(get_key(attrs, "name", :name), 120)
            else
              existing["name"]
            end

          new_desc =
            if Map.has_key?(attrs, "description") or Map.has_key?(attrs, :description) do
              parse_optional_string(get_key(attrs, "description", :description), 500)
            else
              existing["description"]
            end

          cond do
            new_name == nil ->
              {:error, {:validation, %{name: ["is required"]}}}

            Enum.any?(pools, &(&1["id"] != pool_id and &1["name"] == new_name)) ->
              {:error, {:validation, %{name: ["has already been taken"]}}}

            true ->
              updated =
                existing
                |> Map.put("name", new_name)
                |> Map.put("description", new_desc)
                |> Map.put("updated_at", iso_now())

              {:ok, List.replace_at(pools, idx, updated), updated}
          end
      end
    end)
  end

  def delete_pool(pool_id) when is_binary(pool_id) do
    case with_pools_lock(fn pools ->
           case Enum.find(pools, &(&1["id"] == pool_id)) do
             nil ->
               {:error, :not_found}

             _pool ->
               if count_accounts_in_pool(pool_id) > 0 do
                 {:error, :pool_not_empty}
               else
                 {:ok, Enum.reject(pools, &(&1["id"] == pool_id)), :ok}
               end
           end
         end) do
      {:ok, :ok} -> :ok
      other -> other
    end
  end

  # ── Accounts (native SubscriptionStore Profiles under cmft_pool_tenant_id) ─

  def add_account(pool_id, attrs) when is_binary(pool_id) and is_map(attrs) do
    with {:ok, pool} <- fetch_pool(pool_id),
         {:ok, credential} <- extract_credential(attrs) do
      provider = get_key(attrs, "provider", :provider) || pool["provider"]
      auth_kind = get_key(attrs, "auth_kind", :auth_kind) || "oauth_token"
      label = parse_optional_string(get_key(attrs, "label", :label), 120)
      email = parse_optional_string(get_key(attrs, "email", :email), 240)
      enabled = Map.get(attrs, "enabled", Map.get(attrs, :enabled, true)) == true
      metadata = get_key(attrs, "metadata", :metadata) || %{}
      sandbox_id = canonical_sandbox_id(get_key(attrs, "sandbox_id", :sandbox_id))

      cond do
        label == nil ->
          {:error, {:validation, %{label: ["is required"]}}}

        provider != pool["provider"] ->
          {:error, {:validation, %{provider: ["must match pool provider (#{pool["provider"]})"]}}}

        auth_kind not in @auth_kinds ->
          {:error,
           {:validation, %{auth_kind: ["must be one of: oauth_token, api_key, session_json"]}}}

        true ->
          account_id = SystemsRuntime.Proc.uuid()
          fingerprint = credential_fingerprint(credential)
          now = iso_now()
          sealed_payload = encode_native_credentials(auth_kind, credential)

          with {:ok, sealed} <- SubscriptionStore.seal(tenant_id(), account_id, sealed_payload) do
            value =
              %{
                # Native SubscriptionStore Profile fields
                "id" => account_id,
                "credential" => if(api_key_kind?(auth_kind), do: "api_key", else: "subscription"),
                "source" => normalize_runtime(provider),
                "name" => label,
                "email" => email,
                "disabled" => not enabled,
                "status" => "ok",
                "quota" => nil,
                "credentials" => sealed,
                "managed_by" => @managed_by,
                # Minimal CMFT pool assignment & one-time handover metadata
                "cmft_pool_id" => pool_id,
                "cmft_sandbox_id" => sandbox_id,
                "cmft_handed_off_at" => nil,
                "cmft_handed_off_sandbox_id" => nil,
                "cmft_credential_version" => 1,
                "cmft_provider" => provider,
                "cmft_auth_kind" => auth_kind,
                "cmft_credential_fingerprint" => fingerprint,
                "cmft_metadata" => if(is_map(metadata), do: metadata, else: %{}),
                "cmft_rate_limit_until_ms" => nil,
                "cmft_last_error" => nil,
                "cmft_last_reported_at" => nil,
                "cmft_created_at" => now,
                "cmft_updated_at" => now
              }
              |> Enum.reject(fn {k, v} -> k in ["email", "quota"] and is_nil(v) end)
              |> Map.new()

            with_sandbox_assignment_guard(sandbox_id, fn ->
              case SubscriptionStore.create(tenant_id(), value) do
                {:ok, saved} ->
                  affected = if is_binary(sandbox_id), do: [sandbox_id], else: []
                  {:ok, serialize_account(saved, %{}), affected}

                {:error, reason} ->
                  {:error, reason}
              end
            end)
          end
      end
    end
  end

  def update_account(account_id, attrs) when is_binary(account_id) and is_map(attrs) do
    SubscriptionStore.locked_account(tenant_id(), account_id, fn current ->
      with {:ok, sealed_updates} <- maybe_reseal_credential(account_id, current, attrs) do
        new_label =
          if Map.has_key?(attrs, "label") or Map.has_key?(attrs, :label) do
            parse_optional_string(get_key(attrs, "label", :label), 120)
          else
            current["name"]
          end

        new_enabled =
          if Map.has_key?(attrs, "enabled") or Map.has_key?(attrs, :enabled) do
            Map.get(attrs, "enabled", Map.get(attrs, :enabled)) == true
          else
            current["disabled"] != true
          end

        new_auth_kind =
          if Map.has_key?(attrs, "auth_kind") or Map.has_key?(attrs, :auth_kind) do
            get_key(attrs, "auth_kind", :auth_kind)
          else
            current["cmft_auth_kind"]
          end

        new_metadata =
          if Map.has_key?(attrs, "metadata") or Map.has_key?(attrs, :metadata) do
            m = get_key(attrs, "metadata", :metadata)
            if is_map(m), do: m, else: current["cmft_metadata"] || %{}
          else
            current["cmft_metadata"] || %{}
          end

        cond do
          new_label == nil ->
            {:error, {:validation, %{label: ["is required"]}}}

          new_auth_kind not in @auth_kinds ->
            {:error,
             {:validation, %{auth_kind: ["must be one of: oauth_token, api_key, session_json"]}}}

          true ->
            updated =
              current
              |> Map.drop(["version"])
              |> Map.merge(sealed_updates)
              |> Map.put("name", new_label)
              |> Map.put("disabled", not new_enabled)
              |> Map.put("cmft_auth_kind", new_auth_kind)
              |> Map.put(
                "credential",
                if(api_key_kind?(new_auth_kind), do: "api_key", else: "subscription")
              )
              |> Map.put("cmft_metadata", new_metadata)
              |> Map.put("cmft_updated_at", iso_now())

            case SubscriptionStore.update(tenant_id(), updated, current["version"]) do
              {:ok, saved} ->
                sbx_id = canonical_sandbox_id(saved["cmft_sandbox_id"])
                affected = if is_binary(sbx_id), do: [sbx_id], else: []
                {:ok, {serialize_account(saved, %{}), affected}}

              {:error, reason} ->
                {:error, reason}
            end
        end
      end
    end)
    |> case do
      {:ok, {serialized, affected}} -> {:ok, serialized, affected}
      {:error, reason} -> {:error, reason}
    end
  end

  defp maybe_reseal_credential(account_id, current, attrs) do
    case get_key(attrs, "credential", :credential) do
      s when is_binary(s) and s != "" ->
        auth_kind =
          get_key(attrs, "auth_kind", :auth_kind) || current["cmft_auth_kind"] || "oauth_token"

        sealed_payload = encode_native_credentials(auth_kind, s)

        with {:ok, sealed} <- SubscriptionStore.seal(tenant_id(), account_id, sealed_payload) do
          # Rotating credentials resets the one-time OAuth handover lock and
          # increments cmft_credential_version so reassignment is allowed again.
          next_ver = (current["cmft_credential_version"] || 1) + 1

          {:ok,
           %{
             "credentials" => sealed,
             "cmft_credential_fingerprint" => credential_fingerprint(s),
             "cmft_credential_version" => next_ver,
             "cmft_handed_off_at" => nil,
             "cmft_handed_off_sandbox_id" => nil,
             "status" => "ok",
             "cmft_last_error" => nil
           }}
        end

      _ ->
        {:ok, %{}}
    end
  end

  def delete_account(account_id) when is_binary(account_id) do
    SubscriptionStore.locked_account(tenant_id(), account_id, fn current ->
      sandbox_id = canonical_sandbox_id(current["cmft_sandbox_id"])

      case SubscriptionStore.delete(tenant_id(), account_id, current["version"]) do
        :ok -> {:ok, if(is_binary(sandbox_id), do: [sandbox_id], else: [])}
        {:ok, _} -> {:ok, if(is_binary(sandbox_id), do: [sandbox_id], else: [])}
        {:error, reason} -> {:error, reason}
      end
    end)
  end

  @doc """
  Concurrency-safe assignment under `SELECT ... FOR UPDATE`.
  Blocks direct reassignment of an OAuth/subscription account that was already
  handed off to another sandbox (`{:error, :oauth_handover_requires_reimport}`).
  Returns `{:ok, serialized_account, affected_sandbox_ids}`.
  """
  def assign_account(account_id, target_sandbox_id) when is_binary(account_id) do
    target_sandbox_id = canonical_sandbox_id(target_sandbox_id)

    with_sandbox_assignment_guard(target_sandbox_id, fn ->
      SubscriptionStore.locked_account(tenant_id(), account_id, fn current ->
        old_sandbox_id = canonical_sandbox_id(current["cmft_sandbox_id"])
        handed_off_sandbox = canonical_sandbox_id(current["cmft_handed_off_sandbox_id"])
        is_oauth = current["credential"] == "subscription"

        cond do
          is_oauth and is_binary(target_sandbox_id) and is_binary(handed_off_sandbox) and
              handed_off_sandbox != target_sandbox_id ->
            {:error, :oauth_handover_requires_reimport}

          true ->
            updated =
              current
              |> Map.drop(["version"])
              |> then(fn m ->
                if target_sandbox_id != old_sandbox_id do
                  Map.drop(m, [
                    "cmft_status_binding_seq",
                    "cmft_status_profile_rev",
                    "cmft_status_binding_rev",
                    "cmft_status_station_id",
                    "cmft_status_generation"
                  ])
                else
                  m
                end
              end)
              |> Map.put("cmft_sandbox_id", target_sandbox_id)
              |> Map.put("cmft_updated_at", iso_now())

            case SubscriptionStore.update(tenant_id(), updated, current["version"]) do
              {:ok, saved} ->
                affected =
                  [old_sandbox_id, target_sandbox_id]
                  |> Enum.reject(&is_nil/1)
                  |> Enum.uniq()

                {:ok, {serialize_account(saved, %{}), affected}}

              {:error, reason} ->
                {:error, reason}
            end
        end
      end)
      |> case do
        {:ok, {serialized, affected}} -> {:ok, serialized, affected}
        {:error, reason} -> {:error, reason}
      end
    end)
  end

  def get_account_sandbox_id(account_id) when is_binary(account_id) do
    case SubscriptionStore.get(tenant_id(), account_id) do
      {:ok, %{"managed_by" => @managed_by} = rec} ->
        {:ok, canonical_sandbox_id(rec["cmft_sandbox_id"])}

      {:ok, _} ->
        {:error, :not_found}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @deleted_sandbox_tombstone_prefix "cmft_sandbox_deleted:"

  defp canonical_sandbox_id(nil), do: nil

  defp canonical_sandbox_id(id) when is_binary(id) do
    trimmed = String.trim(id)

    if trimmed == "" do
      nil
    else
      case Ecto.UUID.cast(trimmed) do
        {:ok, uuid} -> uuid
        :error -> String.downcase(trimmed)
      end
    end
  end

  defp canonical_sandbox_id(_), do: nil

  def unassign_sandbox_accounts(sandbox_id) when is_binary(sandbox_id) do
    sandbox_id = canonical_sandbox_id(sandbox_id) || sandbox_id

    SalixStore.Repo.transaction(fn ->
      lock_sandbox_assignment!(sandbox_id)

      {:ok, _} =
        SalixStore.TenantConfigs.put(%{
          "tenant_id" => tenant_id(),
          "name" => @deleted_sandbox_tombstone_prefix <> sandbox_id,
          "value" => %{"deleted" => true}
        })

      case SubscriptionStore.query(
             """
             SELECT id FROM subscription_accounts
             WHERE tenant_id = $1
               AND value->>'managed_by' = $2
               AND lower(value->>'cmft_sandbox_id') = $3
             ORDER BY id
             """,
             [tenant_id(), @managed_by, sandbox_id]
           ) do
        {:ok, %{rows: rows}} ->
          rows
          |> Enum.map(fn [id] -> id end)
          |> Enum.reduce_while(:ok, fn id, :ok ->
            case SubscriptionStore.locked_account(tenant_id(), id, fn current ->
                   if canonical_sandbox_id(current["cmft_sandbox_id"]) == sandbox_id do
                     updated =
                       current
                       |> Map.drop(["version"])
                       |> Map.put("cmft_sandbox_id", nil)
                       |> Map.put("cmft_updated_at", iso_now())

                     SubscriptionStore.update(tenant_id(), updated, current["version"])
                   else
                     {:ok, current}
                   end
                 end) do
              {:ok, _} -> {:cont, :ok}
              {:error, :not_found} -> {:cont, :ok}
              {:error, reason} -> {:halt, {:error, reason}}
            end
          end)
          |> case do
            :ok -> :ok
            {:error, reason} -> SalixStore.Repo.rollback(reason)
          end

        {:error, reason} ->
          SalixStore.Repo.rollback(reason)

        other ->
          SalixStore.Repo.rollback(other)
      end
    end)
    |> case do
      {:ok, :ok} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp with_sandbox_assignment_guard(nil, fun) when is_function(fun, 0), do: fun.()

  defp with_sandbox_assignment_guard(sandbox_id, fun)
       when is_binary(sandbox_id) and is_function(fun, 0) do
    sandbox_id = canonical_sandbox_id(sandbox_id) || sandbox_id

    SalixStore.Repo.transaction(fn ->
      lock_sandbox_assignment!(sandbox_id)

      if sandbox_deleted_tombstone?(sandbox_id) do
        SalixStore.Repo.rollback(:sandbox_not_found)
      else
        case fun.() do
          {:error, reason} -> SalixStore.Repo.rollback(reason)
          ok_result -> ok_result
        end
      end
    end)
    |> case do
      {:ok, result} -> result
      {:error, reason} -> {:error, reason}
    end
  end

  defp with_sandbox_assignment_guard(_other, fun) when is_function(fun, 0), do: fun.()

  defp lock_sandbox_assignment!(sandbox_id) do
    SalixStore.Repo.query!(
      "SELECT pg_advisory_xact_lock(hashtext($1))",
      ["cmft_sandbox_assign:" <> sandbox_id]
    )

    :ok
  end

  defp sandbox_deleted_tombstone?(sandbox_id) do
    case SalixStore.TenantConfigs.get(
           tenant_id(),
           @deleted_sandbox_tombstone_prefix <> sandbox_id
         ) do
      {:ok, %{"value" => %{"deleted" => true}}} -> true
      _ -> false
    end
  end

  def enabled_account_counts_by_sandbox([]), do: %{}

  def enabled_account_counts_by_sandbox(sandbox_ids) when is_list(sandbox_ids) do
    canonical_ids = Enum.map(sandbox_ids, &(canonical_sandbox_id(&1) || &1))

    case SubscriptionStore.query(
           """
           SELECT lower(value->>'cmft_sandbox_id') AS sbx_id, COUNT(*)
           FROM subscription_accounts
           WHERE tenant_id = $1
             AND value->>'managed_by' = $2
             AND COALESCE((value->>'disabled')::boolean, false) = false
             AND lower(value->>'cmft_sandbox_id') = ANY($3)
           GROUP BY lower(value->>'cmft_sandbox_id')
           """,
           [tenant_id(), @managed_by, canonical_ids]
         ) do
      {:ok, %{rows: rows}} -> Map.new(rows, fn [sbx_id, count] -> {sbx_id, count} end)
      _ -> %{}
    end
  end

  @doc """
  Enabled Profiles per sandbox whose reported rate limit
  (`cmft_rate_limit_until_ms`) has passed at `now_ms`: the hosted quota a
  station can run new work with now: `{:ok, counts}`, or
  `{:error, :profiles_unavailable}` when the store cannot be read.
  """
  def usable_account_counts_by_sandbox([], _now_ms), do: {:ok, %{}}

  def usable_account_counts_by_sandbox(sandbox_ids, now_ms)
      when is_list(sandbox_ids) and is_integer(now_ms) do
    canonical_ids = Enum.map(sandbox_ids, &(canonical_sandbox_id(&1) || &1))

    case SubscriptionStore.query(
           """
           SELECT lower(value->>'cmft_sandbox_id') AS sbx_id, COUNT(*)
           FROM subscription_accounts
           WHERE tenant_id = $1
             AND value->>'managed_by' = $2
             AND COALESCE((value->>'disabled')::boolean, false) = false
             AND lower(value->>'cmft_sandbox_id') = ANY($3)
             AND COALESCE((value->>'cmft_rate_limit_until_ms')::bigint, 0) <= $4
           GROUP BY lower(value->>'cmft_sandbox_id')
           """,
           [tenant_id(), @managed_by, canonical_ids, now_ms]
         ) do
      {:ok, %{rows: rows}} -> {:ok, Map.new(rows, fn [sbx_id, count] -> {sbx_id, count} end)}
      _ -> {:error, :profiles_unavailable}
    end
  end

  @doc """
  Builds the `profiles` array for a `managed_profiles` wire frame for
  `sandbox_id` inside a **single `FOR UPDATE` transaction**.

  Atomically verifies ownership (`cmft_sandbox_id == sandbox_id`), opens
  credentials fail-closed via `SubscriptionStore.open/3`, reserves the one-time
  OAuth handover (`cmft_handed_off_sandbox_id` / `cmft_handed_off_at`) in the
  same row-locked transaction, and builds the frame exclusively from the locked
  and reserved rows. Concurrent `assign_account/2` calls serialize on the same
  row lock so two sandboxes can never receive the same OAuth credential.
  """
  def build_managed_profiles_frame(sandbox_id, revision, binding_seq \\ nil)
      when is_binary(sandbox_id) do
    sandbox_id = canonical_sandbox_id(sandbox_id) || sandbox_id
    rev = if is_integer(revision), do: revision, else: 1

    with {:ok, profiles} <- managed_profiles_for_sandbox(sandbox_id, binding_seq, rev) do
      {:ok,
       %{
         "type" => "managed_profiles",
         "revision" => rev,
         "profiles" => profiles
       }}
    end
  end

  def managed_profiles_for_sandbox(sandbox_id, binding_seq \\ nil, profile_rev \\ nil)
      when is_binary(sandbox_id) do
    sandbox_id = canonical_sandbox_id(sandbox_id) || sandbox_id

    result =
      Repo.transaction(fn ->
        case SubscriptionStore.query(
               """
               SELECT id, value, version
               FROM subscription_accounts
               WHERE tenant_id = $1
                 AND value->>'managed_by' = $2
                 AND lower(value->>'cmft_sandbox_id') = $3
               ORDER BY id
               FOR UPDATE
               """,
               [tenant_id(), @managed_by, sandbox_id]
             ) do
          {:ok, %{rows: rows}} ->
            Enum.reduce_while(rows, [], fn [id, value, version], acc ->
              cond do
                canonical_sandbox_id(value["cmft_sandbox_id"]) != sandbox_id ->
                  {:cont, acc}

                value["disabled"] == true ->
                  case maybe_persist_profile_handover_and_watermark(
                         value,
                         version,
                         sandbox_id,
                         false,
                         binding_seq,
                         profile_rev
                       ) do
                    :ok -> {:cont, acc}
                    {:error, reason} -> {:halt, Repo.rollback(reason)}
                  end

                true ->
                  case open_and_reserve_profile(
                         id,
                         value,
                         version,
                         sandbox_id,
                         binding_seq,
                         profile_rev
                       ) do
                    {:ok, profile} ->
                      {:cont, [profile | acc]}

                    :skip ->
                      {:cont, acc}

                    {:error, reason} ->
                      {:halt, Repo.rollback(reason)}
                  end
              end
            end)
            |> Enum.reverse()

          {:error, reason} ->
            Repo.rollback(reason)
        end
      end)

    case result do
      {:ok, profiles} -> {:ok, profiles}
      {:error, reason} -> {:error, reason}
    end
  end

  defp open_and_reserve_profile(id, value, version, sandbox_id, binding_seq, profile_rev) do
    is_oauth = value["credential"] == "subscription"
    handed_off_to = canonical_sandbox_id(value["cmft_handed_off_sandbox_id"])

    cond do
      # Defensive guard: never hand an OAuth profile to a different sandbox if
      # already handed off elsewhere.
      is_oauth and is_binary(handed_off_to) and handed_off_to != sandbox_id ->
        :skip

      true ->
        case SubscriptionStore.open(tenant_id(), id, value["credentials"]) do
          {:ok, creds} ->
            with :ok <-
                   maybe_persist_profile_handover_and_watermark(
                     value,
                     version,
                     sandbox_id,
                     is_oauth,
                     binding_seq,
                     profile_rev
                   ) do
              {:ok, build_profile_entry(value, creds)}
            end

          {:error, _reason} ->
            {:error, :credential_open_failed}
        end
    end
  end

  # Advances `(cmft_status_binding_seq, cmft_status_profile_rev)` monotonically
  # inside the existing `FOR UPDATE` profile-frame transaction (alongside one-time
  # OAuth handover) so a newly bound station or newer profile revision fences
  # delayed status RPCs from prior bindings or older revisions without any
  # cross-DB RPC during BFT enrollment/rollback.
  defp maybe_persist_profile_handover_and_watermark(
         value,
         version,
         sandbox_id,
         is_oauth,
         binding_seq,
         profile_rev
       ) do
    need_handover? =
      is_oauth and canonical_sandbox_id(value["cmft_handed_off_sandbox_id"]) != sandbox_id

    existing_seq = value["cmft_status_binding_seq"]
    existing_prof_rev = value["cmft_status_profile_rev"]

    {need_watermark?, next_seq, next_prof_rev} =
      cond do
        is_integer(binding_seq) and (not is_integer(existing_seq) or binding_seq > existing_seq) ->
          {true, binding_seq, if(is_integer(profile_rev), do: profile_rev, else: 0)}

        is_integer(binding_seq) and is_integer(existing_seq) and binding_seq == existing_seq and
          is_integer(profile_rev) and
            (not is_integer(existing_prof_rev) or profile_rev > existing_prof_rev) ->
          {true, existing_seq, profile_rev}

        true ->
          {false, existing_seq, existing_prof_rev}
      end

    if not need_handover? and not need_watermark? do
      :ok
    else
      now = iso_now()

      updated =
        value
        |> Map.drop(["version"])
        |> then(fn m ->
          if need_handover? do
            m
            |> Map.put("cmft_handed_off_sandbox_id", sandbox_id)
            |> Map.put("cmft_handed_off_at", now)
          else
            m
          end
        end)
        |> then(fn m ->
          if need_watermark? do
            m
            |> Map.put("cmft_status_binding_seq", next_seq)
            |> Map.put("cmft_status_profile_rev", next_prof_rev)
            |> Map.drop([
              "cmft_status_binding_rev",
              "cmft_status_station_id",
              "cmft_status_generation"
            ])
          else
            m
          end
        end)
        |> Map.put("cmft_updated_at", now)

      case SubscriptionStore.update(tenant_id(), updated, version) do
        {:ok, _saved} -> :ok
        {:error, reason} -> {:error, reason}
      end
    end
  end

  def record_profiles_status(sandbox_id, profiles, watermark \\ nil),
    do: record_managed_profiles_status(sandbox_id, profiles, watermark)

  def record_managed_profiles_status(sandbox_id, profiles, watermark \\ nil)
      when is_binary(sandbox_id) and is_list(profiles) do
    sandbox_id = canonical_sandbox_id(sandbox_id) || sandbox_id
    now_iso = iso_now()

    {in_seq, in_prof_rev} =
      case watermark do
        {seq, prof_rev} when is_integer(seq) ->
          {seq, if(is_integer(prof_rev), do: prof_rev, else: nil)}

        seq when is_integer(seq) ->
          {seq, nil}

        _ ->
          {nil, nil}
      end

    Enum.each(profiles, fn item ->
      id = item["id"]

      if is_binary(id) and id != "" do
        _ =
          SubscriptionStore.locked_account(tenant_id(), id, fn current ->
            existing_seq = current["cmft_status_binding_seq"]
            existing_prof_rev = current["cmft_status_profile_rev"]

            stale? =
              cond do
                # Untagged legacy 2-arg call from a pre-upgrade BFT pod MUST be
                # rejected once this account has adopted versioned watermarks,
                # while remaining compatible for pre-switch accounts (`existing_seq == nil`).
                is_nil(in_seq) and is_integer(existing_seq) ->
                  true

                is_integer(in_seq) and is_integer(existing_seq) and in_seq < existing_seq ->
                  true

                is_integer(in_seq) and is_integer(existing_seq) and in_seq == existing_seq and
                  is_integer(existing_prof_rev) and
                    (not is_integer(in_prof_rev) or in_prof_rev < existing_prof_rev) ->
                  true

                true ->
                  false
              end

            if current["managed_by"] == @managed_by and
                 canonical_sandbox_id(current["cmft_sandbox_id"]) == sandbox_id and
                 not stale? do
              quota = sanitize_quota(item["quota"])

              rl =
                if is_integer(item["rate_limit_until_ms"]),
                  do: item["rate_limit_until_ms"],
                  else: nil

              err = parse_optional_string(item["error"], 500)

              email =
                if is_binary(quota["email"]) and quota["email"] != "",
                  do: quota["email"],
                  else: current["email"]

              status = if is_binary(err) and err != "", do: "error", else: "ok"

              next_prof_rev =
                cond do
                  not is_integer(in_seq) ->
                    existing_prof_rev

                  is_integer(existing_seq) and in_seq == existing_seq ->
                    if is_integer(in_prof_rev),
                      do: max(existing_prof_rev || 0, in_prof_rev),
                      else: existing_prof_rev

                  true ->
                    in_prof_rev
                end

              updated =
                current
                |> Map.drop([
                  "version",
                  "cmft_status_binding_rev",
                  "cmft_status_station_id",
                  "cmft_status_generation"
                ])
                |> Map.put("quota", quota)
                |> Map.put("status", status)
                |> then(fn m -> if is_binary(email), do: Map.put(m, "email", email), else: m end)
                |> then(fn m ->
                  if is_integer(in_seq) do
                    m
                    |> Map.put("cmft_status_binding_seq", in_seq)
                    |> then(fn m2 ->
                      if is_integer(next_prof_rev),
                        do: Map.put(m2, "cmft_status_profile_rev", next_prof_rev),
                        else: Map.delete(m2, "cmft_status_profile_rev")
                    end)
                  else
                    m
                  end
                end)
                |> Map.put("cmft_rate_limit_until_ms", rl)
                |> Map.put("cmft_last_error", err)
                |> Map.put("cmft_last_reported_at", now_iso)
                |> Map.put("cmft_updated_at", now_iso)

              SubscriptionStore.update(tenant_id(), updated, current["version"])
            else
              {:ok, current}
            end
          end)
      end
    end)

    :ok
  end

  # ── Wire Profile Builder (aligned with monoid#9522 managed_profiles) ───

  defp build_profile_entry(value, creds) do
    runtime = value["source"] || normalize_runtime(value["cmft_provider"])
    provider = value["cmft_provider"] || runtime
    auth_kind = value["cmft_auth_kind"] || "oauth_token"
    access = build_profile_access(provider, auth_kind, creds)

    base = %{
      "id" => value["id"],
      "name" => value["name"],
      "runtime" => runtime,
      "access" => access,
      "enabled" => value["disabled"] != true
    }

    if runtime == "agy" and access["kind"] == "subscription" do
      Map.put(base, "directQuota", true)
    else
      base
    end
  end

  defp build_profile_access(provider, "api_key", %{"api_key" => key}) when is_binary(key) do
    build_api_key_access(provider, key)
  end

  defp build_profile_access(provider, "api_key", %{"raw" => raw}) when is_binary(raw) do
    build_api_key_access(provider, raw)
  end

  defp build_profile_access(_provider, _auth_kind, %{"raw" => raw}) when is_binary(raw) do
    case Jason.decode(raw) do
      {:ok, map} when is_map(map) -> Map.put_new(map, "kind", "subscription")
      _ -> %{"kind" => "subscription", "access_token" => raw}
    end
  end

  defp build_profile_access(_provider, _auth_kind, creds) when is_map(creds) do
    Map.put_new(creds, "kind", "subscription")
  end

  defp build_api_key_access(provider, key) when provider in ["claude", "anthropic"],
    do: %{"kind" => "anthropic-api", "key" => key}

  defp build_api_key_access(provider, key) when provider in ["codex", "openai"],
    do: %{"kind" => "openai-api", "key" => key}

  defp build_api_key_access(provider, key),
    do: %{"kind" => "api-provider", "provider" => provider, "key" => key}

  defp encode_native_credentials("api_key", raw) when is_binary(raw) do
    %{"api_key" => raw}
  end

  defp encode_native_credentials(_auth_kind, raw) when is_binary(raw) do
    case Jason.decode(raw) do
      {:ok, map} when is_map(map) -> map
      _ -> %{"access_token" => raw}
    end
  end

  defp normalize_runtime("anthropic"), do: "claude"
  defp normalize_runtime("openai"), do: "codex"
  defp normalize_runtime("gemini"), do: "agy"
  defp normalize_runtime(other), do: other

  defp api_key_kind?("api_key"), do: true
  defp api_key_kind?(_), do: false

  # ── Native Monoid camelCase Quota Sanitization ─────────────────────────

  defp sanitize_quota(q) when is_map(q) do
    windows =
      case q["windows"] do
        list when is_list(list) ->
          list
          |> Enum.take(32)
          |> Enum.flat_map(fn
            w when is_map(w) ->
              [
                %{
                  "id" => parse_optional_string(w["id"], 120),
                  "label" => parse_optional_string(w["label"], 120),
                  "usedPercent" => parse_optional_number(w["usedPercent"]),
                  "resetsAt" => parse_optional_int(w["resetsAt"]),
                  "windowMinutes" => parse_optional_int(w["windowMinutes"]),
                  "scope" => parse_optional_string(w["scope"], 120)
                }
                |> Enum.reject(fn {_k, v} -> is_nil(v) end)
                |> Map.new()
              ]

            _ ->
              []
          end)

        _ ->
          nil
      end

    %{
      "state" => parse_optional_string(q["state"], 64),
      "plan" => parse_optional_string(q["plan"], 120),
      "tier" => parse_optional_string(q["tier"], 120),
      "email" => parse_optional_string(q["email"], 256),
      "label" => parse_optional_string(q["label"], 120),
      "note" => parse_optional_string(q["note"], 500),
      "credits" => sanitize_optional_map_or_number(q["credits"]),
      "extra" => sanitize_optional_map(q["extra"]),
      "windows" => windows,
      "error" => parse_optional_string(q["error"], 500),
      "updatedAt" => parse_optional_int(q["updatedAt"]),
      "checkedAt" => parse_optional_int(q["checkedAt"]),
      "stale" => if(is_boolean(q["stale"]), do: q["stale"], else: nil)
    }
    |> Enum.reject(fn {_k, v} -> is_nil(v) end)
    |> Map.new()
  end

  defp sanitize_quota(_), do: %{}

  defp parse_optional_number(n) when is_integer(n) or is_float(n), do: n
  defp parse_optional_number(_), do: nil

  defp parse_optional_int(n) when is_integer(n), do: n
  defp parse_optional_int(_), do: nil

  defp sanitize_optional_map_or_number(n) when is_integer(n) or is_float(n), do: n
  defp sanitize_optional_map_or_number(m) when is_map(m), do: sanitize_optional_map(m)
  defp sanitize_optional_map_or_number(_), do: nil

  defp sanitize_optional_map(m) when is_map(m) do
    m
    |> Enum.take(32)
    |> Enum.flat_map(fn
      {k, v} when is_binary(k) and (is_binary(v) or is_number(v) or is_boolean(v)) ->
        val = if is_binary(v), do: String.slice(v, 0, 500), else: v
        [{String.slice(k, 0, 120), val}]

      _ ->
        []
    end)
    |> Map.new()
  end

  defp sanitize_optional_map(_), do: nil

  # ── Serialization (backwards-compatible with Admin UI DTOs) ────────────

  def serialize_account(value, sandbox_map) when is_map(value) do
    sandbox_id = canonical_sandbox_id(value["cmft_sandbox_id"])
    sandbox = if is_binary(sandbox_id), do: Map.get(sandbox_map, sandbox_id), else: nil

    %{
      "id" => value["id"],
      "pool_id" => value["cmft_pool_id"],
      "provider" => value["cmft_provider"] || value["source"],
      "label" => value["name"],
      "auth_kind" => value["cmft_auth_kind"],
      "credential_fingerprint" => value["cmft_credential_fingerprint"],
      "enabled" => value["disabled"] != true,
      "sandbox_id" => sandbox_id,
      "sandbox_name" => sandbox && sandbox.sandbox_name,
      "project_id" => sandbox && sandbox.project_id,
      "station_id" => sandbox && sandbox.station_id,
      "quota" => value["quota"] || %{},
      "rate_limit_until_ms" => value["cmft_rate_limit_until_ms"],
      "last_error" => value["cmft_last_error"],
      "last_reported_at" => value["cmft_last_reported_at"],
      "handed_off_at" => value["cmft_handed_off_at"],
      "handed_off_sandbox_id" => canonical_sandbox_id(value["cmft_handed_off_sandbox_id"]),
      "metadata" => value["cmft_metadata"] || %{},
      "created_at" => value["cmft_created_at"],
      "updated_at" => value["cmft_updated_at"]
    }
  end

  # ── Internal SQL & Lock Helpers ────────────────────────────────────────

  defp load_pools do
    case TenantConfigs.get(tenant_id(), @pools_config_key) do
      {:ok, %{"value" => %{"pools" => pools}}} when is_list(pools) -> pools
      _ -> []
    end
  end

  defp fetch_pool(pool_id) do
    case Enum.find(load_pools(), &(&1["id"] == pool_id)) do
      nil -> {:error, :not_found}
      pool -> {:ok, pool}
    end
  end

  defp with_pools_lock(fun) when is_function(fun, 1) do
    Repo.transaction(fn ->
      {:ok, _} =
        SubscriptionStore.query("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", [
          "cmft-pools:" <> tenant_id()
        ])

      pools = load_pools()

      case fun.(pools) do
        {:ok, new_pools, result} ->
          {:ok, _} =
            TenantConfigs.put(%{
              "tenant_id" => tenant_id(),
              "name" => @pools_config_key,
              "value" => %{"pools" => new_pools},
              "updated_at" => SystemsClock.system_time(:second)
            })

          result

        {:error, reason} ->
          Repo.rollback(reason)
      end
    end)
  end

  defp load_accounts_for_pools_no_secrets([]), do: %{}

  defp load_accounts_for_pools_no_secrets(pool_ids) when is_list(pool_ids) do
    # Strip encrypted `credentials` in SQL so list_pools never transfers
    # ciphertext out of PostgreSQL, and only fetch accounts for the current page's pools.
    case SubscriptionStore.query(
           """
           SELECT (value - 'credentials') AS val
           FROM subscription_accounts
           WHERE tenant_id = $1
             AND value->>'managed_by' = $2
             AND value->>'cmft_pool_id' = ANY($3)
           ORDER BY value->>'cmft_created_at' ASC, id ASC
           """,
           [tenant_id(), @managed_by, pool_ids]
         ) do
      {:ok, %{rows: rows}} ->
        rows
        |> Enum.map(fn [val] -> val end)
        |> Enum.group_by(& &1["cmft_pool_id"])

      _ ->
        %{}
    end
  end

  defp count_accounts_in_pool(pool_id) do
    case SubscriptionStore.query(
           """
           SELECT COUNT(*)
           FROM subscription_accounts
           WHERE tenant_id = $1
             AND value->>'managed_by' = $2
             AND value->>'cmft_pool_id' = $3
           """,
           [tenant_id(), @managed_by, pool_id]
         ) do
      {:ok, %{rows: [[count]]}} -> count
      _ -> 0
    end
  end

  defp extract_credential(attrs) do
    case get_key(attrs, "credential", :credential) do
      s when is_binary(s) ->
        trimmed = String.trim(s)

        if trimmed == "",
          do: {:error, {:validation, %{credential: ["is required"]}}},
          else: {:ok, trimmed}

      _ ->
        {:error, {:validation, %{credential: ["is required"]}}}
    end
  end

  defp credential_fingerprint(plaintext) when is_binary(plaintext) do
    :crypto.hash(:sha256, plaintext)
    |> Base.encode16(case: :lower)
    |> binary_part(0, 16)
  end

  defp parse_pagination(opts) do
    limit =
      case Keyword.get(opts, :limit) do
        n when is_integer(n) and n > 0 -> min(n, @max_limit)
        _ -> @default_limit
      end

    offset =
      case Keyword.get(opts, :offset) do
        n when is_integer(n) and n >= 0 -> n
        _ -> 0
      end

    {limit, offset}
  end

  defp parse_optional_string(nil, _max), do: nil

  defp parse_optional_string(value, max) when is_binary(value) do
    trimmed = String.trim(value)
    if trimmed == "", do: nil, else: String.slice(trimmed, 0, max)
  end

  defp parse_optional_string(_, _max), do: nil

  defp get_key(map, str_key, atom_key) do
    cond do
      Map.has_key?(map, str_key) -> Map.get(map, str_key)
      Map.has_key?(map, atom_key) -> Map.get(map, atom_key)
      true -> nil
    end
  end

  defp iso_now do
    SystemsClock.timestamp(:utc_datetime_usec) |> DateTime.to_iso8601()
  end
end
