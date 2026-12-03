defmodule SalixIM.ChatPresence do
  @moduledoc """
  Observes current IM group memberships for CFT coverage reporting.

  The caller supplies its visible Groups and active installations built
  with `active_installation/1` from the connection owner's current records.
  This projection adds no authority.
  """

  require Logger

  alias SalixIM.ChatPresence.{Aggregate, LarkSuite, Observed, Signal, Slack}
  alias SalixIM.{GroupDirectory, ProviderConnects}
  alias SalixStore.{CasRecord, IMChatPresence, Keys, ReadScope}

  @providers ~w(slack feishu lark qq telegram wecom signal)
  @complete_providers ~w(slack feishu lark signal)
  @day_ms 86_400_000
  @retry_ms 900_000
  @max_chats_per_pass 20_000
  @max_pages_per_pass 200
  @scope_keys ~w(tenant_id group_id provider connect_id installation_generation)

  defdelegate aggregate(tenant_id, visible_group_ids, active_installations, opts \\ []),
    to: Aggregate

  @doc "Returns the generation that coverage reads pin for the supplied connect."
  def installation_generation(%{"connect_generation" => generation})
      when is_binary(generation) and generation != "",
      do: generation

  def installation_generation(%{"provider" => "signal", "connect_id" => id}),
    do: "!" <> id

  def installation_generation(%{"provider" => provider, "app_id" => id})
      when provider in ["feishu", "lark"] and is_binary(id) and id != "",
      do: "!" <> id

  def installation_generation(%{"provider" => provider, "connect_id" => id})
      when provider in ["slack", "qq", "telegram", "wecom"] and is_binary(id) and id != "",
      do: "!" <> id

  def installation_generation(_connect), do: nil

  @doc "Coverage identity and current configuration from the connection owner's record."
  def active_installation(connect) do
    %{
      "connect_id" => connect["connect_id"],
      "group_id" => connect["group_id"],
      "installation_generation" => installation_generation(connect),
      "provider" => connect["provider"],
      "config_version" => config_version(connect),
      "org_boundary_allowed" => org_boundary_allowed(connect),
      "allowed_chat_ids" => telegram_allowlist(connect)
    }
  end

  @doc false
  def active_installation_key(connect) when is_map(connect) do
    if active?(connect), do: active_installation(connect)
  end

  def active_installation_key(_connect), do: nil

  @doc false
  def record_installation_change(previous, connect) do
    case cft_scope(connect) do
      {:ok, scope} ->
        IMChatPresence.touch_installation(scope, completeness(scope), now())

      {:error, :out_of_scope} ->
        # Retained projection rows still carry the version for a disabled or deleted connect.
        case cft_scope(previous) do
          {:ok, scope} -> IMChatPresence.touch_installation(scope, completeness(scope), now())
          {:error, :out_of_scope} -> :ok
          error -> error
        end

      error ->
        error
    end
  end

  defp telegram_allowlist(%{"provider" => "telegram", "allowed_chat_ids" => ids} = connect)
       when is_list(ids) do
    if connect["managed_by"] != "comma_product", do: ids
  end

  defp telegram_allowlist(_connect), do: nil

  @doc false
  def bump_config_version(connect),
    do: Map.update(connect, "coverage_config_version", 1, &(&1 + 1))

  defp config_version(connect), do: Map.get(connect, "coverage_config_version", 0)

  defp org_boundary_allowed(%{"provider" => provider} = connect)
       when provider in ["feishu", "lark", "slack"],
       do: ProviderConnects.member_scope(connect) == "organization"

  defp org_boundary_allowed(_connect), do: nil

  @doc "Registers an active CFT installation from its canonical connect."
  def register_connect(connect) do
    with {:ok, scope} <- cft_scope(connect),
         :ok <- register(scope, completeness(scope)) do
      if config_version(connect) > 0 and completeness(scope) == "complete" do
        IMChatPresence.invalidate(scope, config_version(connect), now())
      else
        :ok
      end
    end
  end

  @doc "Brings forward the next complete reconciliation for a canonical connect."
  def request_refresh(connect, opts \\ []) do
    with {:ok, scope} <- cft_scope(connect),
         "complete" <- completeness(scope),
         :ok <- register_connect(connect) do
      IMChatPresence.request_refresh(scope, now(), Keyword.get(opts, :invalidate_snapshot, false))
    else
      "observed_only" -> {:error, :observed_only}
      {:error, _} = error -> error
    end
  end

  @doc false
  def providers, do: @providers

  @doc false
  def project(fun) do
    project_result(fun)
    :ok
  end

  @doc false
  def project_result(fun) do
    case fun.() do
      {:error, reason} when reason not in [:out_of_scope, :not_found, :ignored] ->
        projection_failed()

      result ->
        result
    end
  rescue
    _ -> projection_failed()
  catch
    _, _ -> projection_failed()
  end

  defp projection_failed do
    Logger.warning("IM chat presence projection write failed")
    :ok
  end

  @doc false
  def member_scope_changed(connect) do
    if connect["provider"] in ["slack", "feishu", "lark"] do
      project(fn -> invalidate_connect(connect) end)
    else
      :ok
    end
  end

  @doc "Registers a generation without changing the schedule of an existing installation."
  def register(scope, completeness) when completeness in ["complete", "observed_only"],
    do: IMChatPresence.register(scope, completeness, now())

  @doc "Leases one due complete installation. An expired attempt starts again at page one."
  def claim_due(ttl_ms \\ 120_000) when is_integer(ttl_ms) and ttl_ms > 0 do
    now = now()

    case IMChatPresence.claim_due(now, NaiveDateTime.add(now, ttl_ms, :millisecond)) do
      {:ok, lease} -> {:ok, Map.put(lease, "ttl_ms", ttl_ms)}
      other -> other
    end
  end

  @doc false
  def invalidate_connect(connect) do
    with {:ok, scope} <- cft_scope(connect),
         :ok <- register(scope, "complete"),
         do: IMChatPresence.invalidate(scope, config_version(connect), now())
  end

  @doc "Records a group join or observation with its provider timestamp in microseconds."
  def observe(scope, chat, event_ts, opts \\ []) when is_integer(event_ts) and event_ts > 0,
    do:
      IMChatPresence.event(
        scope,
        completeness(scope),
        chat,
        true,
        event_ts,
        now(),
        Keyword.get(opts, :refresh, true)
      )

  @doc false
  def redact_dashboard_name(connect, chat, event_ts) do
    with {:ok, scope} <- cft_scope(connect),
         :ok <- register_connect(connect) do
      IMChatPresence.redact_dashboard_name(scope, chat, event_ts, now())
    else
      {:error, :out_of_scope} -> :ok
      error -> error
    end
  end

  @doc "Records a departure even if the corresponding join has not arrived."
  def mark_left(scope, chat_id, event_ts) when is_integer(event_ts) and event_ts > 0 do
    tombstone = %{
      "chat_id" => chat_id,
      "dedupe_key" => chat_id,
      "dedupe_scope" => "global",
      "observed_boundary" => "unknown",
      "boundary_basis" => "platform_no_boundary"
    }

    IMChatPresence.event(scope, completeness(scope), tombstone, false, event_ts, now())
  end

  @doc false
  def record_member_placement(scope, id, boundary, basis, ts),
    do: IMChatPresence.record_member_placement(scope, id, boundary, basis, ts, now())

  @doc false
  def migrate_chat(scope, old_id, chat, ts),
    do: IMChatPresence.migrate_chat(scope, completeness(scope), old_id, chat, ts, now())

  @doc false
  def move_observed_chat(scope, old_id, chat, ts),
    do: IMChatPresence.migrate_chat(scope, "observed_only", old_id, chat, ts, now())

  @doc "Runs one leased pass against the current installation and publishes it on success."
  def reconcile(lease) do
    with {:ok, connect} <- active_connect(lease),
         {:ok, scope} <- cft_scope(connect),
         true <- Map.take(lease, @scope_keys) == scope || {:error, :stale_installation},
         {:ok, adapter} <- adapter(scope["provider"]),
         {:ok, state} <- prepare_adapter(adapter, connect) do
      case collect_pages(adapter, connect, state, lease, nil, MapSet.new(), %{}, 0) do
        {:ok, chats, lease} -> finish_pass(lease, connect, chats)
        {:error, reason, lease} -> fail_pass(lease, reason)
      end
    else
      {:error, reason} -> fail_pass(lease, reason)
    end
  end

  defp active_connect(scope),
    do:
      ProviderConnects.get_active_connect_by_id(
        scope["group_id"],
        scope["connect_id"],
        scope["provider"]
      )

  defp finish_pass(lease, connect, chats) do
    # Bindings and routing can change during provider reads. Publish only
    # against the same current connect and the same lease.
    with {:ok, current} <- active_connect(lease),
         {:ok, scope} <- cft_scope(current),
         true <- scope == Map.take(lease, @scope_keys),
         true <- active_installation(current) == active_installation(connect) do
      now = now()
      due_at = NaiveDateTime.add(now, @day_ms, :millisecond)

      lease =
        Map.merge(lease, %{
          "config_version" => config_version(connect),
          "org_boundary_trusted" => org_boundary_allowed(connect)
        })

      case IMChatPresence.complete(lease, Map.values(chats), now, due_at) do
        :ok -> :ok
        {:error, reason} -> fail_pass(lease, reason)
      end
    else
      _ -> fail_pass(lease, :connect_changed)
    end
  rescue
    _ in [DBConnection.ConnectionError, Postgrex.Error] -> fail_pass(lease, :store_unavailable)
  end

  defp prepare_adapter(Slack, connect), do: adapter_call(fn -> Slack.prepare(connect) end)
  defp prepare_adapter(_adapter, _connect), do: {:ok, nil}

  defp fetch_page(Slack, connect, cursor, state), do: Slack.fetch_page(connect, cursor, state)

  defp fetch_page(adapter, connect, cursor, state) do
    with {:ok, page, next} <- adapter.fetch_page(connect, cursor), do: {:ok, page, next, state}
  end

  defp adapter_call(fun) do
    fun.()
  rescue
    _ in [DBConnection.ConnectionError, Postgrex.Error] -> {:error, :store_unavailable}
    _ -> {:error, :adapter_exception}
  catch
    _, _ -> {:error, :adapter_exception}
  end

  defp collect_pages(
         _adapter,
         _connect,
         _state,
         lease,
         _cursor,
         _seen,
         _chats,
         @max_pages_per_pass
       ),
       do: {:error, :page_budget_exceeded, lease}

  defp collect_pages(adapter, connect, state, lease, cursor, seen, chats, pages) do
    with {:ok, page, next, state} <-
           adapter_call(fn -> fetch_page(adapter, connect, cursor, state) end),
         chats = Enum.reduce(page, chats, &Map.put(&2, &1["chat_id"], &1)),
         true <- map_size(chats) <= @max_chats_per_pass || {:error, :chat_budget_exceeded} do
      case next do
        nil ->
          {:ok, chats, lease}

        next ->
          with false <- MapSet.member?(seen, next),
               {:ok, renewed} <- IMChatPresence.checkpoint(lease, next, now()) do
            collect_pages(
              adapter,
              connect,
              state,
              renewed,
              next,
              MapSet.put(seen, next),
              chats,
              pages + 1
            )
          else
            true -> {:error, :invalid_pagination, lease}
            {:error, reason} -> {:error, reason, lease}
          end
      end
    else
      {:error, reason} -> {:error, reason, lease}
    end
  rescue
    _ in [DBConnection.ConnectionError, Postgrex.Error] -> {:error, :store_unavailable, lease}
  end

  defp fail_pass(lease, reason) do
    now = now()

    code =
      case reason do
        :stale_lease -> "lease_expired"
        reason when is_atom(reason) -> Atom.to_string(reason)
        _ -> "read_failed"
      end

    case IMChatPresence.fail(lease, code, now, NaiveDateTime.add(now, @retry_ms, :millisecond)) do
      :ok -> {:error, reason}
      {:error, _} = error -> error
    end
  end

  @doc false
  def cft_scope(%{"tenant_id" => tenant, "group_id" => group, "connect_id" => id} = connect)
      when is_binary(tenant) and is_binary(group) and is_binary(id) do
    with true <- active?(connect),
         {:ok, %{"product" => "cft"} = tenant_record} <-
           ReadScope.fetch({:record, Keys.ctl_tenant(tenant)}, fn ->
             CasRecord.get(Keys.ctl_tenant(tenant))
           end),
         true <- live_record?(tenant_record),
         {:ok, group_record} <- GroupDirectory.get_group(group, tenant),
         true <- live_record?(group_record) do
      scope =
        connect
        |> Map.take(@scope_keys)
        |> Map.put("installation_generation", installation_generation(connect))

      {:ok, scope}
    else
      {:error, :not_found} -> {:error, :out_of_scope}
      {:error, _reason} = error -> error
      _ -> {:error, :out_of_scope}
    end
  end

  def cft_scope(_connect), do: {:error, :out_of_scope}

  @doc false
  def current_scope(snapshot) do
    with {:ok, current} <- active_connect(snapshot),
         true <- installation_generation(current) == installation_generation(snapshot),
         {:ok, scope} <- cft_scope(current) do
      {:ok, current, scope}
    else
      false -> {:error, :out_of_scope}
      {:error, _} = error -> error
    end
  end

  defp active?(connect) do
    connect["provider"] in @providers and active_provider?(connect) and live_record?(connect) and
      is_nil(connect["disabled_at"]) and connect["owner_only"] != true and
      is_binary(installation_generation(connect))
  end

  defp active_provider?(%{"provider" => "slack"} = connect) do
    is_integer(connect["oauth_completed_at"]) and connect["oauth_completed_at"] > 0 and
      Enum.all?(~w(bot_token workspace_id), &(is_binary(connect[&1]) and connect[&1] != ""))
  end

  defp active_provider?(connect), do: connect["status"] == "connected"

  defp live_record?(record), do: is_nil(record["archived_at"]) and is_nil(record["deleted_at"])

  defp adapter(provider) when provider in ["feishu", "lark"], do: {:ok, LarkSuite}
  defp adapter("signal"), do: {:ok, Signal}
  defp adapter("slack"), do: {:ok, Slack}
  defp adapter(provider) when provider in ["qq", "telegram", "wecom"], do: {:ok, Observed}
  defp adapter(_provider), do: {:error, :unsupported_provider}

  @doc false
  def completeness(%{"provider" => provider}) when provider in @complete_providers, do: "complete"
  def completeness(%{"provider" => provider}) when provider in @providers, do: "observed_only"

  defp now, do: DateTime.to_naive(SystemsClock.utc_now())
end
