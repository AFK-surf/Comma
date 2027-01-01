defmodule SalixAgent.SubscriptionStore do
  @moduledoc false
  alias SalixStore.{Repo, StationRuntime}
  import StationRuntime, only: [is_supported: 1]

  # The operator secret protects stored subscription material. Tenant and record
  # identity bind ciphertext to its owner, as in the previous encrypted vault.
  def seal(tenant, id, value) do
    with {:ok, key} <- key() do
      nonce = SystemsRuntime.Proc.random_bytes(12)

      {body, tag} =
        :crypto.crypto_one_time_aead(
          :aes_256_gcm,
          key,
          nonce,
          Jason.encode!(value),
          tenant <> ":" <> id,
          true
        )

      {:ok, Base.encode64(nonce <> tag <> body)}
    end
  end

  def open(tenant, id, encoded) do
    with {:ok, key} <- key(),
         {:ok, <<nonce::binary-size(12), tag::binary-size(16), body::binary>>} <-
           Base.decode64(encoded),
         plain when is_binary(plain) <-
           :crypto.crypto_one_time_aead(
             :aes_256_gcm,
             key,
             nonce,
             body,
             tenant <> ":" <> id,
             tag,
             false
           ),
         {:ok, value} <- Jason.decode(plain) do
      {:ok, value}
    else
      _ -> {:error, :unavailable}
    end
  end

  defp key do
    case SystemsRuntime.get_env(:salix_agent, :subscription_storage_key) do
      secret when is_binary(secret) and byte_size(secret) == 32 ->
        {:ok, secret}

      _ ->
        {:error, :not_configured}
    end
  end

  # URL-safe base64 has no ".": an id is always a whole edition (see `edition/1`).
  def id, do: Base.url_encode64(SystemsRuntime.Proc.random_bytes(24), padding: false)

  # Records are stored as the shared Profile (SalixAgent.Profiles). The API
  # keeps its earlier shape: `credential_kind`, `provider`, `connection`, the
  # status words and the allowance as remaining percent with ISO times.
  def public(%{"credential" => "api_key"} = record) do
    connection = connection(record)

    %{
      "id" => record["id"],
      "version" => record["version"],
      "credential_kind" => "provider_api_key",
      # A key has no sign-in to expire; whether it works shows on use.
      "status" => "active",
      "source" => record["source"] || "custom",
      "name" => record["name"],
      "key_hint" => record["key_hint"],
      "models" => record["models"],
      "model_info" => record["model_info"] || %{},
      "disabled_models" => record["disabled_models"] || [],
      "priority" => priority(record),
      "connection" => connection,
      "compatible_runtimes" => compatible_runtimes(connection["protocol"]),
      "disabled" => record["disabled"] == true,
      "saved" => true,
      "actions" => ["edit_name", "edit_connection", "disable", "delete", "view_usage"]
    }
    |> Map.merge(Map.take(record, ["route_overrides"]))
  end

  def public(%{"credential" => "subscription"} = record) do
    record
    |> Map.drop([
      "credential",
      "credentials",
      "prepared",
      "expires_at",
      "cooldown_until",
      "credential_revision",
      "refresh_deadline",
      "models_checked_at",
      "models_revision",
      "outage_dismissed_epoch"
    ])
    |> Map.merge(%{
      "credential_kind" => "subscription_oauth",
      "provider" => record["source"],
      "status" => public_status(record)
    })
    |> Map.put_new("name", record["email"])
    |> Map.put_new("disabled_models", [])
    |> public_model_listing()
    |> then(fn view ->
      if is_map(record["quota"]),
        do: Map.put(view, "quota", public_quota(record["quota"])),
        else: view
    end)
  end

  def public(record),
    do:
      record
      |> Map.take(["id", "version"])
      |> Map.put("credential_kind", "unknown")

  @doc "A key's address as the runtimes are given it: `endpoint`, `protocol`, `auth_scheme`."
  def connection(record) do
    %{
      "endpoint" => record["endpoint"],
      "protocol" => wire_protocol(record["protocol"]),
      "auth_scheme" => record["auth"]
    }
    |> Map.reject(fn {_, v} -> is_nil(v) end)
  end

  @doc "How a runtime delivery names a record's credential (`credential_kind`)."
  def wire_kind(%{"credential" => "api_key"}), do: "provider_api_key"
  def wire_kind(%{"credential" => "subscription"}), do: "subscription_oauth"
  def wire_kind(_), do: nil

  @doc "The stored credential for a delivery's `credential_kind`."
  def stored_kind("provider_api_key"), do: "api_key"
  def stored_kind("subscription_oauth"), do: "subscription"
  def stored_kind(_), do: nil

  def wire_protocol("anthropic"), do: "anthropic_messages"
  def wire_protocol("chat_completions"), do: "openai_completions"
  def wire_protocol("responses"), do: "openai_responses"
  def wire_protocol(_), do: nil

  def stored_protocol("anthropic_messages"), do: "anthropic"
  def stored_protocol("openai_completions"), do: "chat_completions"
  def stored_protocol("openai_responses"), do: "responses"
  def stored_protocol(_), do: nil

  defp public_model_listing(%{"model_info" => info} = view) when is_map(info) do
    as_of = SystemsClock.utc_now()

    Map.put(
      view,
      "model_info",
      Map.new(info, fn {id, model} ->
        if is_map(model) and not SalixAgent.Models.discovery_listed?(model, as_of),
          do: {id, Map.put(model, "listed", false)},
          else: {id, model}
      end)
    )
  end

  defp public_model_listing(view), do: view

  defp public_status(%{"status" => "ok"}), do: "active"

  defp public_status(%{"status" => "login"} = record) do
    if refresh_claim_active?(record), do: "active", else: "reauthorization_required"
  end

  defp public_status(%{"status" => other}), do: other
  defp public_status(_), do: nil

  defp refresh_claim_active?(%{"status" => "login", "refresh_deadline" => deadline})
       when is_integer(deadline),
       do: deadline > SystemsClock.system_time(:second)

  defp refresh_claim_active?(_record), do: false

  defp public_quota(quota) do
    quota
    |> Map.drop(["observed_at", "windows"])
    |> Map.merge(%{
      "observed_at" => iso(quota["observed_at"]),
      "windows" =>
        Enum.map(quota["windows"] || [], fn w ->
          %{
            "period" => period(w["minutes"]),
            "remaining_percent" => 100 - (w["used_percent"] || 0),
            "reset_at" => iso(w["resets_at"]),
            "model" => w["model"]
          }
          |> Map.reject(fn {_, v} -> is_nil(v) end)
        end)
    })
    |> then(fn q ->
      case quota["resets"] do
        [_ | _] = resets ->
          Map.put(
            q,
            "resets",
            Enum.map(resets, fn r ->
              Map.update(r, "expiries", [], fn ends -> Enum.map(ends, &iso/1) end)
            end)
          )

        _ ->
          Map.delete(q, "resets")
      end
    end)
    |> Map.reject(fn {_, v} -> is_nil(v) end)
  end

  # The API's words for a window's length: a plan's short window, its week, its month.
  defp period(minutes) when is_integer(minutes) and minutes > 8 * 24 * 60, do: "month"
  defp period(minutes) when is_integer(minutes) and minutes > 24 * 60, do: "week"
  defp period(_), do: "short"

  defp iso(ms) when is_integer(ms),
    do: ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()

  defp iso(_), do: nil

  @doc "The station runtimes that accept an account API key using the wire protocol."
  def compatible_runtimes(protocol) do
    protocol |> stored_protocol() |> StationRuntime.account_key_runtime() |> List.wrap()
  end

  def get(tenant, id) do
    case query("SELECT value, version FROM subscription_accounts WHERE tenant_id=$1 AND id=$2", [
           tenant,
           id
         ]) do
      {:ok, %{rows: [[value, version]]}} -> {:ok, Map.put(value, "version", version)}
      {:ok, _} -> {:error, :not_found}
      error -> error
    end
  end

  @defer_profiles_notify_key {__MODULE__, :defer_profiles_notify}
  @pending_profiles_notify_key {__MODULE__, :pending_profiles_notify}

  def create(tenant, value) do
    version = id()

    case query(
           "INSERT INTO subscription_accounts (tenant_id,id,value,version) VALUES ($1,$2,$3,$4)",
           [tenant, value["id"], value, version]
         ) do
      {:ok, _} ->
        notify_profiles_changed(tenant)
        {:ok, Map.put(value, "version", version)}

      error ->
        error
    end
  end

  def connect(tenant, provider, email, credentials) do
    email_key = if is_binary(email), do: email |> String.trim() |> String.downcase(), else: ""

    with_deferred_profiles_notify(tenant, fn ->
      Repo.transaction(fn ->
        with {:ok, _} <- query("SET LOCAL lock_timeout = '5s'", []),
             # This lock serializes tenant imports across nodes. Hash collisions
             # only serialize unrelated tenants. They do not identify accounts.
             {:ok, _} <-
               query("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", [
                 "subscription-connect:" <> tenant
               ]),
             {:ok, %{rows: rows}} <-
               query(
                 """
                 SELECT value,version FROM subscription_accounts
                 WHERE tenant_id=$1 AND value->>'source'=$2
                   AND value->>'credential'='subscription'
                   AND lower(btrim(value->>'email'))=$3 AND $3<>''
                 ORDER BY id LIMIT 1 FOR UPDATE
                 """,
                 [tenant, provider, email_key]
               ),
             record = connected_record(rows, provider),
             {:ok, ciphertext} <- seal(tenant, record["id"], credentials),
             value =
               record
               |> Map.drop([
                 "version",
                 "quota",
                 "expires_at",
                 "cooldown_until",
                 "refresh_deadline",
                 "reset_attempt",
                 "outage_dismissed_epoch"
               ])
               |> Map.merge(%{
                 "credential" => "subscription",
                 "email" => email,
                 "credentials" => ciphertext,
                 "credential_revision" => id(),
                 "status" => "ok",
                 "prepared" => false
               }),
             {:ok, saved} <- save_connection(tenant, value, record["version"]) do
          saved
        else
          {:error, reason} -> Repo.rollback(reason)
        end
      end)
    end)
  end

  defp connected_record([], provider),
    do: %{"id" => id(), "source" => provider, "disabled" => false}

  defp connected_record([[value, version]], _provider),
    do: Map.put(value, "version", version)

  defp save_connection(tenant, value, nil), do: create(tenant, value)

  defp save_connection(tenant, value, version) do
    with {:ok, saved} <- update(tenant, value, version),
         {:ok, _} <- reset_quota_poll(tenant, value["id"]),
         {:ok, _} <-
           if(saved["disabled"] == false,
             do: wake_runtime_bindings(tenant, value["id"]),
             else: {:ok, :unchanged}
           ) do
      {:ok, saved}
    end
  end

  @doc "Reset quota backoff so the quota worker polls a reauthorized subscription promptly."
  def reset_quota_poll(tenant, id) do
    query(
      "UPDATE subscription_accounts SET poll_delay_seconds=0,next_poll_at=now() WHERE tenant_id=$1 AND id=$2",
      [tenant, id]
    )
  end

  @doc "Wake bound device runtimes so reauthorized/re-enabled credentials are delivered and probed promptly."
  def wake_runtime_bindings(tenant, id) do
    query(
      """
      UPDATE runtime_subscription_bindings
      SET status='pending',failures=0,next_delivery_at=now(),
          revision=nextval('runtime_subscription_delivery_revision')
      WHERE tenant_id=$1 AND account_id=$2 AND enabled=true AND workload_id IS NULL
        AND status IN ('delivery_failed','account_unavailable','pending','ready')
      """,
      [tenant, id]
    )
  end

  # A version is `EDITION` or `EDITION.WRITE`. A write that a user asks for
  # (`update/3`) starts a new edition; a background write
  # (`update_background/3`: quota, credential refresh, cooldown, reset
  # bookkeeping) keeps the edition of the version it replaces. Two versions
  # of one account with the same edition differ only by background writes, so
  # the fields a user edits are the same in both. Versions written before
  # editions existed have no dot: each is its own edition.
  def update(tenant, value, expected) do
    case write(tenant, value, expected, id()) do
      {:ok, _} = ok ->
        notify_profiles_changed(tenant)
        ok

      error ->
        error
    end
  end

  @doc "Writes as `update/3`, keeping the edition of `expected`: a background write."
  def update_background(tenant, value, expected) when is_binary(expected),
    do: write(tenant, value, expected, edition(expected) <> "." <> id())

  def update_background(_tenant, _value, _expected), do: {:error, :conflict}

  @doc "The edition of an account version."
  def edition(version) when is_binary(version),
    do: version |> String.split(".", parts: 2) |> hd()

  defp write(tenant, value, expected, version) do
    case query(
           "UPDATE subscription_accounts SET value=$3,version=$4 WHERE tenant_id=$1 AND id=$2 AND version=$5",
           [tenant, value["id"], Map.delete(value, "version"), version, expected]
         ) do
      {:ok, %{num_rows: 1}} -> {:ok, Map.put(value, "version", version)}
      {:ok, _} -> {:error, :conflict}
      error -> error
    end
  end

  def delete(tenant, id, version) do
    case query("DELETE FROM subscription_accounts WHERE tenant_id=$1 AND id=$2 AND version=$3", [
           tenant,
           id,
           version
         ]) do
      {:ok, %{num_rows: 1}} ->
        notify_profiles_changed(tenant)
        {:ok, nil}

      {:ok, _} ->
        {:error, :conflict}

      error ->
        error
    end
  end

  @doc """
  Applies a user's change to the account as it is now. `expected` is the
  version the user saw: the current one, or one that only background writes
  have replaced since (same edition). Any other version is a conflict, as is a
  user write in between. The row stays locked from the check to the write, so
  a background write in between waits and then fails its own check.
  """
  def update_edition(tenant, id, expected, update, require_unbound \\ false)
      when is_function(update, 1) do
    locked_account(tenant, id, fn record ->
      cond do
        not is_binary(expected) or edition(record["version"]) != edition(expected) ->
          {:error, :conflict}

        require_unbound and binding_exists?(tenant, id) ->
          {:error, :account_in_use}

        true ->
          update.(record)
      end
    end)
  end

  @doc """
  Writes back the result of background work that called out after reading
  the account (a credential refresh, a quota or reset answer, a cooldown).
  Under the row lock, `change` is applied to the account as it is now when
  `still?` holds for it; otherwise the result is dropped as a conflict. A
  user's change made meanwhile is kept, and a replacement or a deletion is
  never overwritten or brought back.
  """
  def apply_background(tenant, id, still?, change)
      when is_function(still?, 1) and is_function(change, 1) do
    locked_account(tenant, id, fn current ->
      if still?.(current) do
        next = change.(current)

        case update_background(tenant, next, current["version"]) do
          {:ok, _} = ok ->
            if station_effective_status(current) != station_effective_status(next) or
                 confirmed_signed_out_state?(current) != confirmed_signed_out_state?(next) or
                 current["disabled"] != next["disabled"] or current["models"] != next["models"] do
              notify_profiles_changed(tenant)
            end

            ok

          error ->
            error
        end
      else
        {:error, :conflict}
      end
    end)
  end

  def update_locked(tenant, id, expected, update, require_unbound \\ false)
      when is_function(update, 1) do
    locked_account(tenant, id, fn record ->
      cond do
        record["version"] != expected ->
          {:error, :conflict}

        require_unbound and binding_exists?(tenant, id) ->
          {:error, :account_in_use}

        true ->
          update.(record)
      end
    end)
  end

  @doc """
  Deletes the account a user saw at `expected`, as `update_edition/5`
  applies a change: background writes since do not make it a conflict.
  """
  def delete_edition(tenant, id, expected, require_unbound \\ false) do
    locked_account(tenant, id, fn record ->
      cond do
        not is_binary(expected) or edition(record["version"]) != edition(expected) ->
          {:error, :conflict}

        require_unbound and binding_exists?(tenant, id) ->
          {:error, :account_in_use}

        true ->
          delete(tenant, id, record["version"])
      end
    end)
  end

  def delete_locked(tenant, id, expected) do
    locked_account(tenant, id, fn record ->
      cond do
        record["version"] != expected -> {:error, :conflict}
        binding_exists?(tenant, id) -> {:error, :account_in_use}
        true -> delete(tenant, id, expected)
      end
    end)
  end

  def locked_account(tenant, id, operation) when is_function(operation, 1) do
    with_deferred_profiles_notify(tenant, fn ->
      Repo.transaction(fn ->
        with {:ok, %{rows: [[value, version]]}} <-
               query(
                 "SELECT value,version FROM subscription_accounts WHERE tenant_id=$1 AND id=$2 FOR UPDATE",
                 [tenant, id]
               ),
             result <- operation.(Map.put(value, "version", version)) do
          case result do
            {:ok, value} -> value
            {:error, reason} -> Repo.rollback(reason)
          end
        else
          {:ok, %{rows: []}} -> Repo.rollback(:not_found)
          {:error, reason} -> Repo.rollback(reason)
        end
      end)
    end)
  end

  defp with_deferred_profiles_notify(tenant, fun) do
    if Process.get(@defer_profiles_notify_key) do
      fun.()
    else
      Process.put(@defer_profiles_notify_key, tenant)
      Process.delete(@pending_profiles_notify_key)

      try do
        result = fun.()

        if match?({:ok, _}, result) and Process.get(@pending_profiles_notify_key) == tenant do
          _ = SalixStore.Stations.Events.profiles_changed(tenant)
        end

        result
      after
        Process.delete(@defer_profiles_notify_key)
        Process.delete(@pending_profiles_notify_key)
      end
    end
  end

  # A token refresh temporarily claims the row with `status: "login"` and an
  # integer `refresh_deadline`. Treat an active claim as effectively `"ok"` so
  # routine refreshes do not broadcast churn while an actual sign-out
  # (`status: "login"` with `refresh_deadline: nil`) or expired claim recovery does.
  defp station_effective_status(%{"status" => "login"} = record) do
    if refresh_claim_active?(record), do: "ok", else: "login"
  end

  defp station_effective_status(record), do: record["status"]

  defp confirmed_signed_out_state?(%{"status" => "login"} = record),
    do: is_nil(record["refresh_deadline"])

  defp confirmed_signed_out_state?(_record), do: false

  defp notify_profiles_changed(tenant) do
    if Process.get(@defer_profiles_notify_key) == tenant do
      Process.put(@pending_profiles_notify_key, tenant)
    else
      _ = SalixStore.Stations.Events.profiles_changed(tenant)
    end

    :ok
  end

  def binding_exists?(tenant, id) do
    case query(
           "SELECT EXISTS(SELECT 1 FROM runtime_subscription_bindings WHERE tenant_id=$1 AND account_id=$2)",
           [tenant, id]
         ) do
      {:ok, %{rows: [[exists]]}} -> exists
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  @candidate_scan 200

  @doc """
  Enabled device runtime subscription bindings for `tenant` and `group_id`
  matching `account_ids`. Returns `{:ok, [{account_id, device_id}, ...]}` as a
  bounded read-only lookup safe outside transactions.
  """
  def bound_device_accounts(tenant, group_id, account_ids)
      when is_binary(tenant) and tenant != "" and is_binary(group_id) and group_id != "" and
             is_list(account_ids) do
    ids =
      account_ids
      |> Enum.filter(&(is_binary(&1) and &1 != ""))
      |> Enum.uniq()
      |> Enum.take(@candidate_scan)

    if ids == [] do
      {:ok, []}
    else
      case query(
             """
             SELECT DISTINCT account_id, device_id
             FROM runtime_subscription_bindings
             WHERE tenant_id=$1
               AND group_id=$2
               AND workload_id IS NULL
               AND account_id = ANY($3::text[])
               AND enabled=true
               AND device_id IS NOT NULL
             ORDER BY account_id, device_id
             LIMIT #{@candidate_scan}
             """,
             [tenant, group_id, ids]
           ) do
        {:ok, %{rows: rows}} ->
          {:ok, Enum.map(rows, fn [account_id, device_id] -> {account_id, device_id} end)}

        error ->
          error
      end
    end
  end

  def bound_device_accounts(_tenant, _group_id, _account_ids), do: {:ok, []}

  def list_bindings(tenant, account_id, after_id \\ 0) do
    with true <- is_integer(after_id) and after_id >= 0,
         {:ok, %{rows: rows}} <-
           query(
             """
             SELECT id,project_id,workload_id,group_id,device_id,device_runtime_id,enabled,status
             FROM runtime_subscription_bindings
             WHERE tenant_id=$1 AND account_id=$2 AND id>$3
             ORDER BY id LIMIT 26
             """,
             [tenant, account_id, after_id]
           ) do
      bindings =
        rows
        |> Enum.take(25)
        |> Enum.map(fn [id, project, workload, group, device, runtime, enabled, status] ->
          %{
            "id" => id,
            "project_id" => project,
            "workload_id" => workload,
            "group_id" => group,
            "device_id" => device,
            "device_runtime_id" => runtime,
            "enabled" => enabled,
            "status" => status
          }
        end)

      {:ok,
       %{
         "bindings" => bindings,
         "next" => if(length(rows) > 25, do: List.last(bindings)["id"], else: nil)
       }}
    else
      false -> {:error, :invalid_input}
      error -> error
    end
  end

  # API-key Profiles a request may use. A tenant connects a handful; the cap
  # keeps one dispatch bounded however many are saved.
  @doc """
  Metadata from a Profile that lists the model. Prefer subscriptions in service,
  then keys in service, then other subscriptions and keys. A source restricts
  the lookup to subscriptions in service. A Profile id restricts it to that Profile.
  """
  def unlisted_model_info(tenant, model, source \\ nil, profile_id \\ nil)

  def unlisted_model_info(tenant, model, source, profile_id) when is_binary(model) do
    now = SystemsClock.system_time(:second)

    case query(
           """
           SELECT info, credential, source
           FROM (
             SELECT id, value->'model_info'->$2 AS info,
               value->>'credential' AS credential, value->>'source' AS source,
               CASE
                 WHEN value->>'disabled'='false'
                   AND NOT (COALESCE(value->'disabled_models', '[]'::jsonb) ? $2)
                   AND value->>'credential'='subscription'
                   AND (value->>'status'='ok' OR (value->>'status'='login'
                     AND NULLIF(value->>'refresh_deadline', '')::bigint > $4)) THEN 0
                 WHEN value->>'disabled'='false'
                   AND NOT (COALESCE(value->'disabled_models', '[]'::jsonb) ? $2)
                   AND value->>'credential'='api_key' THEN 1
                 WHEN value->>'credential'='subscription' THEN 2
                 ELSE 3
               END AS preference
             FROM subscription_accounts
             WHERE tenant_id=$1 AND value->'models' ? $2
               AND (value->>'credential'='subscription'
                 OR (value->>'credential'='api_key' AND value->>'source'='custom'))
               AND ($5::text IS NULL OR id=$5)
           ) AS listings
           WHERE $3::text IS NULL OR (source=$3 AND preference=0)
           ORDER BY preference, (info IS NOT NULL) DESC, id
           LIMIT 1
           """,
           [tenant, model, source, now, profile_id]
         ) do
      {:ok, %{rows: [[info, credential, source]]}} ->
        {:ok,
         %{info: if(is_map(info), do: info, else: %{}), credential: credential, source: source}}

      _ ->
        :error
    end
  end

  def unlisted_model_info(_, _, _, _), do: :error

  # The order API keys serve in: higher `priority` first (an integer from
  # -1000 to 1000, absent or malformed counting as 0), then by id. Every
  # reader of the serving order uses it, so the dispatch, the platform route
  # table and the operator's view agree.
  @key_order """
  CASE WHEN (value->>'priority') ~ '^-?[0-9]{1,4}$'
    THEN (value->>'priority')::integer ELSE 0 END DESC, id ASC
  """

  @usable_key_limit 50

  @doc "The serving order's `priority` of an API-key record, as `@key_order` reads it."
  def priority(%{"priority" => priority}) when is_integer(priority) and priority in -9999..9999,
    do: priority

  def priority(%{"priority" => priority}) when is_binary(priority) do
    if String.match?(priority, ~r/\A-?[0-9]{1,4}\z/),
      do: String.to_integer(priority),
      else: 0
  end

  def priority(_record), do: 0

  @doc "Up to 50 enabled API keys in serving order (`@key_order`)."
  def usable_api_keys(tenant) do
    with {:ok, %{rows: rows}} <-
           query(
             """
             SELECT value,version FROM subscription_accounts
             WHERE tenant_id=$1 AND value->>'credential'='api_key'
               AND value->>'disabled'='false'
             ORDER BY #{@key_order} LIMIT #{@usable_key_limit}
             """,
             [tenant]
           ) do
      {:ok, Enum.map(rows, fn [value, version] -> Map.put(value, "version", version) end)}
    end
  end

  @doc """
  Up to 50 API keys, enabled or not, in serving order (`@key_order`), with
  their sealed credentials; `truncated` is true when more exist. When it is
  false, the enabled ones are exactly what `usable_api_keys/1` reads.
  """
  def api_keys_in_order(tenant) do
    with {:ok, %{rows: rows}} <-
           query(
             """
             SELECT value,version FROM subscription_accounts
             WHERE tenant_id=$1 AND value->>'credential'='api_key'
             ORDER BY #{@key_order} LIMIT #{@usable_key_limit + 1}
             """,
             [tenant]
           ) do
      {:ok,
       %{
         records:
           rows
           |> Enum.take(@usable_key_limit)
           |> Enum.map(fn [value, version] -> Map.put(value, "version", version) end),
         truncated: length(rows) > @usable_key_limit
       }}
    end
  end

  @serving_profile_limit 100
  @serving_subscription_limit 200

  @doc """
  Up to 100 Profiles that can serve Agent requests now: enabled API keys and
  enabled, signed-in subscriptions. `truncated` is true when more exist.
  """
  def serving_profiles(tenant) do
    profile_page(
      tenant,
      """
      SELECT value,version FROM subscription_accounts
      WHERE tenant_id=$1 AND value->>'disabled'='false'
        AND (value->>'credential'='api_key'
          OR (value->>'credential'='subscription' AND value->>'status'='ok'))
      ORDER BY id LIMIT $2
      """
    )
  end

  @doc """
  Up to 200 enabled, signed-in subscription Profiles for `source` (excluding
  API keys and scoped per source so large key lists or one source's pool never
  crowd out another source's healthy subscription fallback).
  """
  def serving_subscriptions(tenant, source) when is_binary(tenant) and is_binary(source) do
    with {:ok, %{rows: rows}} <-
           query(
             """
             SELECT value,version FROM subscription_accounts
             WHERE tenant_id=$1 AND value->>'source'=$2
               AND value->>'disabled'='false'
               AND value->>'credential'='subscription' AND value->>'status'='ok'
             ORDER BY id LIMIT $3
             """,
             [tenant, source, @serving_subscription_limit + 1]
           ) do
      {:ok,
       %{
         profiles:
           rows
           |> Enum.take(@serving_subscription_limit)
           |> Enum.map(fn [value, version] -> Map.put(value, "version", version) end),
         truncated: length(rows) > @serving_subscription_limit
       }}
    end
  end

  @doc """
  Up to 100 enabled Profiles, whatever a subscription's sign-in state.
  `truncated` is true when more exist.
  """
  def enabled_profiles(tenant) do
    profile_page(
      tenant,
      """
      SELECT value,version FROM subscription_accounts
      WHERE tenant_id=$1 AND value->>'disabled'='false'
      ORDER BY id LIMIT $2
      """
    )
  end

  defp profile_page(tenant, sql, limit \\ @serving_profile_limit) do
    with {:ok, %{rows: rows}} <- query(sql, [tenant, limit + 1]) do
      {:ok,
       %{
         profiles:
           rows
           |> Enum.take(limit)
           |> Enum.map(fn [value, version] -> Map.put(value, "version", version) end),
         truncated: length(rows) > limit
       }}
    end
  end

  # Comma apps released before Profiles parse only Codex and Claude
  # subscriptions and fail the whole page on any other account.
  @legacy_view "AND value->>'credential'='subscription' AND value->>'source' IN ('codex','claude')"

  @doc """
  One page of accounts. `:legacy` lists only Codex and Claude subscriptions,
  the accounts that Comma apps released before Profiles can show.
  """
  def list(tenant, after_id, view \\ :all) do
    filter = if view == :legacy, do: @legacy_view, else: ""

    with {:ok, %{rows: rows}} <-
           query(
             "SELECT value,version FROM subscription_accounts WHERE tenant_id=$1 AND id>$2 #{filter} ORDER BY id LIMIT 26",
             [tenant, after_id]
           ) do
      accounts =
        Enum.take(rows, 25)
        |> Enum.map(fn [value, version] -> value |> Map.put("version", version) |> public() end)

      {:ok,
       %{
         "accounts" => accounts,
         "next" => if(length(rows) > 25, do: List.last(accounts)["id"], else: "")
       }}
    end
  end

  # A runtime may serve multiple models. Only a provider-wide window used up
  # blocks the whole target (SalixAgent.Profiles: a refill due is whole again).
  def runtime_quota_exhausted?(tenant, account) do
    case get(tenant, account) do
      {:ok, %{"credential" => "subscription"} = record} -> SalixAgent.Profiles.exhausted?(record)
      _ -> false
    end
  end

  @runtime_candidate_scan 50

  @doc "Bounded compatible account candidates for automatic Cloud VM runtime binding."
  def runtime_candidates(tenant, provider, after_id \\ "") when is_supported(provider) do
    now = SystemsClock.system_time(:millisecond)

    query(
      """
      SELECT value,version FROM subscription_accounts
      WHERE tenant_id=$1 AND id>$3 AND value->>'disabled'='false'
        AND ((value->>'credential'='subscription' AND value->>'source'=$2 AND value->>'status'='ok')
          OR (value->>'credential'='api_key' AND value->>'protocol'=$4))
      ORDER BY id LIMIT #{@runtime_candidate_scan}
      """,
      [tenant, provider, after_id, StationRuntime.account_key_protocol(provider)]
    )
    |> case do
      {:ok, %{rows: rows}} ->
        {:ok,
         rows
         |> Enum.map(fn [value, _version] -> value end)
         |> Enum.filter(fn record ->
           record["credential"] == "api_key" or
             (not SalixAgent.Profiles.exhausted?(record) and
                (record["cooldown_until"] || 0) <= now)
         end)
         |> Enum.take(3)
         |> Enum.map(& &1["id"])}

      _ ->
        {:error, :account_pool_unavailable}
    end
  end

  @station_accounts 50

  @doc """
  The enabled accounts a Workload's station can run Claude or Codex with: their
  subscriptions that need no new sign-in (`status` `ok`), and API keys of the Anthropic protocol (Claude's). First
  #{@station_accounts}, by id. When a Task selects an account, return only
  that account if it is on that list.
  """
  def station_accounts(tenant, account_id \\ nil) do
    now = SystemsClock.system_time(:second)

    query(
      """
      SELECT value,version FROM subscription_accounts
      WHERE tenant_id=$1 AND value->>'disabled'='false'
        AND ((value->>'credential'='subscription' AND value->>'source'=ANY($2)
            AND (value->>'status'='ok'
              OR (value->>'status'='login'
                AND NULLIF(value->>'refresh_deadline', '') IS NOT NULL
                AND (value->>'refresh_deadline')::bigint > $4)))
          OR (value->>'credential'='api_key' AND value->>'protocol'=ANY($3)))
      ORDER BY id LIMIT #{@station_accounts}
      """,
      [tenant, StationRuntime.supported(), StationRuntime.account_key_protocols(), now]
    )
    |> case do
      {:ok, %{rows: rows}} ->
        accounts = Enum.map(rows, fn [value, version] -> Map.put(value, "version", version) end)

        if is_binary(account_id),
          do: {:ok, Enum.filter(accounts, &(&1["id"] == account_id))},
          else: {:ok, accounts}

      _ ->
        {:error, :account_pool_unavailable}
    end
  end

  @doc """
  What each account of `tenant` is (`id`, `credential`, `source`), whatever its
  state: one signed out, turned off or no longer lent still names what an
  earlier model call ran on. First #{@station_accounts}, by id.
  """
  def account_labels(tenant) do
    query(
      """
      SELECT value->>'id', value->>'credential', value->>'source' FROM subscription_accounts
      WHERE tenant_id=$1 ORDER BY id LIMIT #{@station_accounts}
      """,
      [tenant]
    )
    |> case do
      {:ok, %{rows: rows}} ->
        {:ok,
         for [id, credential, source] <- rows, is_binary(id) do
           %{"id" => id, "credential" => credential, "source" => source}
         end}

      _ ->
        {:error, :account_pool_unavailable}
    end
  end

  @doc """
  The names of `ids` among the accounts of `tenant`, whatever their state, as
  the accounts page shows them: `%{id => name}`. One without a name is left out.
  """
  def account_names(tenant, ids) when is_list(ids) do
    query(
      """
      SELECT id, coalesce(nullif(value->>'name', ''), value->>'email') FROM subscription_accounts
      WHERE tenant_id=$1 AND id = ANY($2)
      """,
      [tenant, Enum.take(ids, 500)]
    )
    |> case do
      {:ok, %{rows: rows}} ->
        {:ok, for([id, name] <- rows, is_binary(name), into: %{}, do: {id, name})}

      _ ->
        {:error, :account_pool_unavailable}
    end
  end

  # Discovery needs one enabled account, even when its inference quota is exhausted.
  def discovery_account(tenant, provider) do
    sql = """
    SELECT value,version FROM subscription_accounts
    WHERE tenant_id=$1 AND value->>'source'=$2
      AND value->>'credential'='subscription'
      AND value->>'disabled'='false' AND value->>'status'='ok'
    ORDER BY id LIMIT 1
    """

    case query(sql, [tenant, provider]) do
      {:ok, %{rows: [[value, version]]}} -> {:ok, Map.put(value, "version", version)}
      {:ok, %{rows: []}} -> {:error, :model_discovery_no_account}
      {:error, reason} -> {:error, reason}
    end
  end

  # Indexed tenant lookup; ranking is performed in the database and returns only
  # three candidates. The request path never loads a whole pool into the caller.
  # `only`: one account id (a pin), which then passes the same filter.
  # `exclude`: accounts this request already tried.
  # `catalog_model`: the catalog id served; an account that turned it off is skipped.
  # A tenant's accounts of one provider are few: all are read, and the
  # Profiles' pool (SalixAgent.Profiles, the one a station runs) orders them.

  @doc "Whether a subscription account is enabled and effectively signed in (including an active refresh claim)."
  def effective_ok?(%{"credential" => "subscription", "disabled" => false} = record),
    do: record["status"] == "ok" or refresh_claim_active?(record)

  def effective_ok?(_record), do: false

  @doc """
  Unprojected enabled cloud subscriptions of `tenant` that are confirmed signed
  out (`status == "login"` and `refresh_deadline IS NULL`, excluding CMFT
  station-managed accounts). Bounded to #{@candidate_scan} rows ordered by id.
  """
  def confirmed_signed_out_subscriptions(tenant) when is_binary(tenant) and tenant != "" do
    sql = """
    SELECT value,version FROM subscription_accounts
    WHERE tenant_id=$1
      AND value->>'credential'='subscription'
      AND value->>'disabled'='false'
      AND COALESCE(value->>'managed_by', '') != 'cmft_station'
      AND value->>'status'='login'
      AND value->>'refresh_deadline' IS NULL
    ORDER BY id LIMIT #{@candidate_scan}
    """

    with {:ok, %{rows: rows}} <- query(sql, [tenant]) do
      {:ok, Enum.map(rows, fn [value, version] -> Map.put(value, "version", version) end)}
    end
  end

  def confirmed_signed_out_subscriptions(_tenant), do: {:ok, []}

  @doc """
  Scans at most `page_size` rows in primary-key `(tenant_id, id)` order after
  `cursor` (or from the start when `cursor` is `nil`) and recovers up to `limit`
  enabled cloud subscription rows stuck in an expired refresh claim
  (`status == "login"` with integer `refresh_deadline <= now`).

  Never scans past `page_size` rows, never touches confirmed sign-outs
  (`refresh_deadline IS NULL`) or active in-flight claims (`refresh_deadline > now`),
  and advances `next_cursor` even when 0 rows match (wrapping to `nil` at end of table).
  """
  def recover_expired_refresh_claims(cursor \\ nil, page_size \\ 200, limit \\ 20)
      when (is_nil(cursor) or
              (is_tuple(cursor) and tuple_size(cursor) == 2 and is_binary(elem(cursor, 0)) and
                 is_binary(elem(cursor, 1)))) and
             is_integer(page_size) and page_size > 0 and is_integer(limit) and limit > 0 do
    now = SystemsClock.system_time(:second)
    suffix = id()
    {sql, params} = recover_expired_refresh_claims_query(cursor, page_size, now, limit, suffix)

    case query(sql, params) do
      {:ok, %{rows: rows}} ->
        {scanned, last_tenant, last_id} =
          case rows do
            [[count, lt, lid | _] | _] -> {count || 0, lt, lid}
            _ -> {0, nil, nil}
          end

        recovered =
          rows
          |> Enum.flat_map(fn
            [_, _, _, tenant, account_id] when is_binary(tenant) and is_binary(account_id) ->
              [{tenant, account_id}]

            _ ->
              []
          end)
          |> Enum.sort()

        recovered
        |> Enum.map(&elem(&1, 0))
        |> Enum.uniq()
        |> Enum.each(&notify_profiles_changed/1)

        next_cursor =
          cond do
            length(recovered) >= limit ->
              List.last(recovered)

            scanned >= page_size and is_binary(last_tenant) and is_binary(last_id) ->
              {last_tenant, last_id}

            true ->
              nil
          end

        {:ok, %{recovered: recovered, next_cursor: next_cursor, scanned: scanned}}

      error ->
        error
    end
  end

  @doc false
  def recover_expired_refresh_claims_query(nil, page_size, now, limit, suffix) do
    sql = """
    WITH page AS MATERIALIZED (
      SELECT tenant_id, id, value
      FROM subscription_accounts
      ORDER BY tenant_id, id
      LIMIT $1
    ),
    page_meta AS (
      SELECT count(*)::bigint AS scanned,
             (SELECT tenant_id FROM page ORDER BY tenant_id DESC, id DESC LIMIT 1) AS last_tenant_id,
             (SELECT id FROM page ORDER BY tenant_id DESC, id DESC LIMIT 1) AS last_id
      FROM page
    ),
    stale_candidates AS (
      SELECT tenant_id, id
      FROM page
      WHERE value->>'credential'='subscription'
        AND value->>'disabled'='false'
        AND value->>'status'='login'
        AND COALESCE(value->>'managed_by', '') != 'cmft_station'
        AND NULLIF(value->>'refresh_deadline', '') IS NOT NULL
        AND (value->>'refresh_deadline') ~ '^[0-9]+$'
        AND (value->>'refresh_deadline')::bigint <= $2
      ORDER BY tenant_id, id
      LIMIT $3
    ),
    stale AS (
      SELECT a.tenant_id, a.id, a.version
      FROM stale_candidates c
      JOIN subscription_accounts a
        ON a.tenant_id = c.tenant_id AND a.id = c.id
      FOR UPDATE OF a SKIP LOCKED
    ),
    updated AS (
      UPDATE subscription_accounts a
      SET value = (a.value - 'refresh_deadline') || '{"status":"ok"}'::jsonb,
          version = split_part(a.version, '.', 1) || '.' || $4,
          next_poll_at = now()
      FROM stale
      WHERE a.tenant_id = stale.tenant_id
        AND a.id = stale.id
        AND a.version = stale.version
        AND a.value->>'credential'='subscription'
        AND a.value->>'disabled'='false'
        AND a.value->>'status'='login'
        AND COALESCE(a.value->>'managed_by', '') != 'cmft_station'
        AND NULLIF(a.value->>'refresh_deadline', '') IS NOT NULL
        AND (a.value->>'refresh_deadline') ~ '^[0-9]+$'
        AND (a.value->>'refresh_deadline')::bigint <= $2
      RETURNING a.tenant_id, a.id
    )
    SELECT m.scanned, m.last_tenant_id, m.last_id, u.tenant_id, u.id
    FROM page_meta m
    LEFT JOIN updated u ON true
    """

    {sql, [page_size, now, limit, suffix]}
  end

  def recover_expired_refresh_claims_query(
        {cursor_tenant, cursor_id},
        page_size,
        now,
        limit,
        suffix
      ) do
    sql = """
    WITH page AS MATERIALIZED (
      SELECT tenant_id, id, value
      FROM subscription_accounts
      WHERE (tenant_id, id) > ($1::text, $2::text)
      ORDER BY tenant_id, id
      LIMIT $3
    ),
    page_meta AS (
      SELECT count(*)::bigint AS scanned,
             (SELECT tenant_id FROM page ORDER BY tenant_id DESC, id DESC LIMIT 1) AS last_tenant_id,
             (SELECT id FROM page ORDER BY tenant_id DESC, id DESC LIMIT 1) AS last_id
      FROM page
    ),
    stale_candidates AS (
      SELECT tenant_id, id
      FROM page
      WHERE value->>'credential'='subscription'
        AND value->>'disabled'='false'
        AND value->>'status'='login'
        AND COALESCE(value->>'managed_by', '') != 'cmft_station'
        AND NULLIF(value->>'refresh_deadline', '') IS NOT NULL
        AND (value->>'refresh_deadline') ~ '^[0-9]+$'
        AND (value->>'refresh_deadline')::bigint <= $4
      ORDER BY tenant_id, id
      LIMIT $5
    ),
    stale AS (
      SELECT a.tenant_id, a.id, a.version
      FROM stale_candidates c
      JOIN subscription_accounts a
        ON a.tenant_id = c.tenant_id AND a.id = c.id
      FOR UPDATE OF a SKIP LOCKED
    ),
    updated AS (
      UPDATE subscription_accounts a
      SET value = (a.value - 'refresh_deadline') || '{"status":"ok"}'::jsonb,
          version = split_part(a.version, '.', 1) || '.' || $6,
          next_poll_at = now()
      FROM stale
      WHERE a.tenant_id = stale.tenant_id
        AND a.id = stale.id
        AND a.version = stale.version
        AND a.value->>'credential'='subscription'
        AND a.value->>'disabled'='false'
        AND a.value->>'status'='login'
        AND COALESCE(a.value->>'managed_by', '') != 'cmft_station'
        AND NULLIF(a.value->>'refresh_deadline', '') IS NOT NULL
        AND (a.value->>'refresh_deadline') ~ '^[0-9]+$'
        AND (a.value->>'refresh_deadline')::bigint <= $4
      RETURNING a.tenant_id, a.id
    )
    SELECT m.scanned, m.last_tenant_id, m.last_id, u.tenant_id, u.id
    FROM page_meta m
    LEFT JOIN updated u ON true
    """

    {sql, [cursor_tenant, cursor_id, page_size, now, limit, suffix]}
  end

  @doc """
  Enabled, non-CMFT cloud subscription records of `tenant` for `provider` that
  are effectively signed in (`status == "ok"` or active `refresh_deadline > now`).
  Bounded to #{@candidate_scan} rows ordered by id.
  """
  def effective_subscriptions(tenant, provider, only \\ nil)

  def effective_subscriptions(tenant, provider, only)
      when is_binary(tenant) and tenant != "" and is_binary(provider) and provider != "" do
    now = SystemsClock.system_time(:second)

    sql = """
    SELECT value,version FROM subscription_accounts a
    WHERE tenant_id=$1 AND value->>'source'=$2
      AND value->>'credential'='subscription' AND value->>'disabled'='false'
      AND COALESCE(value->>'managed_by', '') != 'cmft_station'
      AND (value->>'status'='ok'
        OR (value->>'status'='login'
          AND NULLIF(value->>'refresh_deadline', '') IS NOT NULL
          AND (value->>'refresh_deadline')::bigint > $4))
      AND ($3::text IS NULL OR a.id=$3)
    ORDER BY a.id LIMIT #{@candidate_scan}
    """

    with {:ok, %{rows: rows}} <- query(sql, [tenant, provider, only, now]) do
      {:ok,
       Enum.map(rows, fn [v, version] ->
         v |> Map.put("version", version) |> Map.put("status", "ok")
       end)}
    end
  end

  def effective_subscriptions(_tenant, _provider, _only), do: {:ok, []}

  @doc """
  Whether any enabled, effectively signed-in cloud subscription account of `provider`
  (optionally restricted to `only`) serves `model` / `catalog_model`.
  """
  def effective_candidates?(tenant, provider, model \\ nil, only \\ nil, catalog_model \\ nil)

  def effective_candidates?(tenant, provider, model, only, catalog_model)
      when is_binary(tenant) and tenant != "" and is_binary(provider) and provider != "" do
    case effective_subscriptions(tenant, provider, only) do
      {:ok, records} ->
        if is_nil(model) and is_nil(catalog_model) do
          records != []
        else
          SalixAgent.Profiles.rank(records,
            model: catalog_model,
            provider_model: model,
            keep_unusable: true
          ) != []
        end

      _ ->
        false
    end
  end

  def effective_candidates?(_tenant, _provider, _model, _only, _catalog_model), do: false

  def candidates(tenant, provider, model, only \\ nil, exclude \\ [], catalog_model \\ nil) do
    with {:ok, records} <- serving_accounts(tenant, provider, only, exclude) do
      {:ok,
       records
       |> SalixAgent.Profiles.rank(model: catalog_model, provider_model: model)
       |> Enum.take(3)}
    end
  end

  @doc """
  The enabled, signed-in accounts that serve the model but that their used-up
  windows hold back, when no account of the provider can take it now (none
  otherwise). Same filter as `candidates/6`.
  """
  def held_back(tenant, provider, model, only \\ nil, catalog_model \\ nil) do
    with {:ok, records} <- serving_accounts(tenant, provider, only, []) do
      opts = [model: catalog_model, provider_model: model]

      {:ok,
       if(SalixAgent.Profiles.rank(records, opts) == [],
         do: SalixAgent.Profiles.rank(records, [keep_unusable: true] ++ opts),
         else: []
       )}
    end
  end

  @doc "A signed-out subscription that would otherwise serve this model, for recovery guidance."
  def reauthorization_account(tenant, provider, model, only, catalog_model) do
    sql = """
    SELECT value FROM subscription_accounts
    WHERE tenant_id=$1 AND value->>'source'=$2
      AND value->>'credential'='subscription' AND value->>'disabled'='false'
      AND value->>'status'='login'
      AND value->>'refresh_deadline' IS NULL
      AND ($3::text IS NULL OR id=$3)
    ORDER BY id LIMIT #{@candidate_scan}
    """

    with {:ok, %{rows: rows}} <- query(sql, [tenant, provider, only]) do
      # This projection checks model policy only. It never authorizes dispatch.
      records = Enum.map(rows, fn [record] -> Map.put(record, "status", "ok") end)

      {:ok,
       records
       |> SalixAgent.Profiles.rank(
         model: catalog_model,
         provider_model: model,
         keep_unusable: true
       )
       |> List.first()}
    end
  end

  defp serving_accounts(tenant, provider, only, exclude) do
    sql = """
    SELECT value,version FROM subscription_accounts a
    WHERE tenant_id=$1 AND value->>'source'=$2
      AND value->>'credential'='subscription' AND value->>'disabled'='false'
      AND value->>'status'='ok'
      AND ($3::text IS NULL OR a.id=$3)
      AND NOT (a.id = ANY($4::text[]))
    ORDER BY a.id LIMIT #{@candidate_scan}
    """

    with {:ok, %{rows: rows}} <- query(sql, [tenant, provider, only, exclude]) do
      {:ok, Enum.map(rows, fn [v, version] -> Map.put(v, "version", version) end)}
    end
  end

  def query(sql, args) do
    result = Repo.query(sql, args, log: false)

    if match?({:error, _}, result) do
      SalixAgent.SubscriptionLog.emit("subscription_storage_failure",
        outcome: "error",
        error_code: "storage_error"
      )
    end

    result
  end
end
