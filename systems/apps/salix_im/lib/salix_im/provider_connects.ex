defmodule SalixIM.ProviderConnects do
  @moduledoc """
  Owns IM provider-connect lifecycle and runtime state.

  Group and agent records are read through `SalixIM.GroupDirectory`; provider
  identity, receipt, and observation records have separate domain owners.
  """

  require Logger

  alias SalixIM.ChatPresence.InstallationCache
  alias SalixIM.Ports.ProviderAppStore
  alias SalixIM.ProviderConnects.Members
  alias SalixIM.Provider.Slack.ConversationIngress, as: SlackConversationIngress
  alias SalixIM.Provider.Slack.Permalink, as: SlackPermalink

  alias SalixIM.{
    GroupDirectory,
    ProviderAttachments,
    ProviderConversationInput,
    ProviderIdentity,
    ProviderIdentityBarrier,
    SlackScopes
  }

  alias SalixStore.{
    CasRecord,
    Ids,
    Keys,
    ReadScope,
    S3,
    ULID
  }

  @connect_scan_max_records 1_000
  @max_pre_delivery_bytes 32_768
  @polled_index_read_concurrency 16
  @polled_index_read_timeout_ms 20_000
  @default_stale_index_delete_timeout_ms 5_000
  @socket_index_grace_ms 10 * 60_000
  @telegram_allowed_chats_max 200
  @active_connect_lookup_max_keys 1_000
  @slack_bot_identity_backfill_cursor_prefix "v1."
  @slack_generation_backfill_page_max 1_000
  @legacy_app_name_max_bytes 256
  # `approved_channel_name` is deliberately absent: it is a presentation field
  # like `bot_username`/`workspace_name`, never part of the authority pin, and a
  # change to it must never rotate the connect generation. The pin is written
  # against the channel *id*, which is what Slack routes on.
  @slack_triage_authority_keys ~w(
    provider tenant_id group_id connect_id connect_generation workspace_id
    approved_channel_id inbound_agent_id app_id bot_user_id bot_id oauth_completed_at
    triage_enabled
  )

  # ---- connect lifecycle ----

  def list_group_im_connects(group_id, provider \\ nil) do
    with {:ok, _group} <- GroupDirectory.get_group(group_id),
         {:ok, records} <- scan_connect_records(Keys.ctl_im_connects_prefix(group_id)) do
      {:ok,
       records
       |> Enum.reject(& &1["deleted_at"])
       |> Enum.filter(&(blank?(provider) or &1["provider"] == provider))
       |> Enum.sort_by(&(&1["created_at"] || 0), :desc)
       |> Enum.map(&(&1 |> im_connect_public() |> put_socket_online()))}
    end
  end

  @doc "Returns coverage coordinates for a group's active CFT installations."
  def list_group_coverage_installations(tenant_id, group_id) do
    with {:ok, connects} <- list_group_coverage_connects(tenant_id, group_id) do
      {:ok, Enum.map(connects, &SalixIM.ChatPresence.active_installation/1)}
    end
  end

  @doc false
  def list_group_coverage_connects(tenant_id, group_id) do
    ReadScope.run(fn ->
      with {:ok, _group} <- GroupDirectory.get_group(group_id, tenant_id),
           {:ok, connects} <- scan_connect_records(Keys.ctl_im_connects_prefix(group_id)) do
        Enum.reduce_while(connects, {:ok, []}, fn connect, {:ok, active} ->
          if connect["tenant_id"] == tenant_id and connect["group_id"] == group_id do
            case SalixIM.ChatPresence.cft_scope(connect) do
              {:ok, _scope} -> {:cont, {:ok, [connect | active]}}
              {:error, :out_of_scope} -> {:cont, {:ok, active}}
              {:error, _} = error -> {:halt, error}
            end
          else
            {:halt, {:error, :invalid_connect_record}}
          end
        end)
      end
    end)
  end

  # A WeCom connect's saved status says its credentials were accepted; whether
  # its long connection is subscribed now is a fact of the cluster's `:pg`.
  defp put_socket_online(%{"provider" => "wecom", "connect_id" => connect_id} = connect)
       when is_binary(connect_id),
       do: Map.put(connect, "socket_online", SalixIM.WeComSocket.connected?(connect_id))

  defp put_socket_online(connect), do: connect

  def list_tool_connects(group_id, supported_providers \\ nil, agent_id \\ nil, agent_role \\ nil) do
    with {:ok, group} <- GroupDirectory.get_group(group_id),
         {:ok, records} <- scan_connect_records(Keys.ctl_im_connects_prefix(group_id)) do
      supported_providers =
        case supported_providers do
          nil -> nil
          providers -> List.wrap(providers)
        end

      agent_id = trim(agent_id)
      agent_role = trim(agent_role)
      router_agent_id = trim(group["router_agent_id"])

      connects =
        records
        |> Enum.reject(& &1["deleted_at"])
        |> Enum.reject(& &1["disabled_at"])
        |> Enum.filter(&(is_nil(supported_providers) or &1["provider"] in supported_providers))
        |> Enum.filter(&tool_connect_visible_to_agent?(&1, agent_id, router_agent_id, agent_role))
        |> Enum.filter(&tool_visible_connect?/1)
        |> Enum.sort_by(&{&1["provider"] || "", &1["created_at"] || 0, &1["connect_id"] || ""})
        |> Enum.map(&tool_connect_summary/1)

      {:ok, connects}
    end
  end

  def get_active_connect_by_id(group_id, connect_id, provider \\ nil) do
    with {:ok, rec} <- CasRecord.get(Keys.ctl_im_connect(group_id, trim(connect_id))),
         true <- is_nil(rec["deleted_at"]) and is_nil(rec["disabled_at"]),
         true <- blank?(provider) or rec["provider"] == provider do
      {:ok, rec}
    else
      false -> {:error, :not_found}
      other -> other
    end
  end

  @doc """
  The App Secret of a Lark or Feishu connect's app. A scanned connect owns its
  secret; a Feishu connect made before that uses the Workspace's tenant app.
  """
  def app_secret(%{"provider" => "feishu"} = rec),
    do: trim(feishu_tenant_app_for_connect(rec)["app_secret"])

  def app_secret(%{"provider" => "lark"} = rec), do: trim(rec["app_secret"])
  def app_secret(_rec), do: ""

  @doc "Resolve one current Router-owned connection for a validated Task grant."
  def get_delegatable_connect_by_id(group_id, connect_id, provider) do
    case get_delegatable_connect_by_id_with_status(group_id, connect_id, provider) do
      {:ok, connect} -> {:ok, connect}
      _ -> {:error, :not_found}
    end
  end

  @doc false
  def get_delegatable_connect_by_id_with_status(group_id, connect_id, provider) do
    with {:ok, group} <- GroupDirectory.get_group(group_id),
         {:ok, router_scope} <- GroupDirectory.scope_for_agent(group["router_agent_id"]),
         {:ok, connect} <- get_agent_visible_connect_by_id(router_scope, connect_id, provider),
         true <- tool_visible_connect?(connect) do
      {:ok, connect}
    else
      false -> {:error, :not_found}
      {:error, :not_found} -> {:error, :not_found}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc false
  def delegated_tool_summary(connect), do: tool_connect_summary(connect)

  @doc "Reads the current stored IM connect record for one exact {group, connect} key."
  def fetch_im_connect(group_id, connect_id),
    do: read_im_connect(Keys.ctl_im_connect(trim(group_id), trim(connect_id)))

  # The inbound resolver and the ingress re-read address the same physical
  # record inside one callback; the read scope serves the second from the
  # first. Outside a scope this is a plain store read.
  defp read_im_connect(key),
    do: ReadScope.fetch({:record, key}, fn -> CasRecord.get(key) end)

  @doc """
  Current group-connect authorization for a finite message-search candidate set.

  This does not reuse provider-operation role policy or personal Slack identity.
  At most 64 distinct candidate connects, four local reads in flight, and a
  three-second batch deadline. There is no per-channel/file provider request.
  Modeled in tla/salix/MessageSearchGroupScope.tla.
  """
  def authorize_message_search(scope, candidates) when length(candidates) <= 200 do
    connects = Enum.map(candidates, & &1["connect_id"]) |> Enum.uniq()

    with true <- length(connects) <= 64,
         {:ok, _} <- GroupDirectory.get_group(scope.group_id, scope.tenant_id) do
      task = SystemsRuntime.Task.async(fn -> read_search_connects(scope, connects) end)

      case SystemsClock.yield(task, 3000) || SystemsRuntime.Task.shutdown(task, :brutal_kill) do
        {:ok, result} -> result
        _ -> {:error, :search_scope_unavailable}
      end
    else
      false -> {:error, :search_scope_over_budget}
      _ -> {:error, :search_scope_unavailable}
    end
  end

  defp read_search_connects(scope, connects) do
    connects
    |> SystemsClock.async_stream(
      fn id ->
        case get_active_connect_by_id(scope.group_id, id, "slack") do
          {:ok, current} ->
            if current["tenant_id"] == scope.tenant_id and current["group_id"] == scope.group_id and
                 message_search_connect_active?(current),
               do: {:ok, {id, current["workspace_id"]}},
               else: {:ok, nil}

          {:error, :not_found} ->
            {:ok, nil}

          _ ->
            {:error, :search_scope_unavailable}
        end
      end,
      max_concurrency: 4,
      timeout: 3000,
      on_timeout: :kill_task,
      ordered: false
    )
    |> Enum.reduce_while({:ok, MapSet.new()}, fn
      {:ok, {:ok, nil}}, acc -> {:cont, acc}
      {:ok, {:ok, identity}}, {:ok, allowed} -> {:cont, {:ok, MapSet.put(allowed, identity)}}
      _, _ -> {:halt, {:error, :search_scope_unavailable}}
    end)
  rescue
    _ -> {:error, :search_scope_unavailable}
  catch
    :exit, _ -> {:error, :search_scope_unavailable}
  end

  @doc """
  Reads the current stored IM connect record addressed by an opaque physical
  locator (as handed out by `SalixIM.ProviderIdentity`).

  The locator is only ever produced by this domain, but it travels through
  caller-held snapshots, so it is confined to the IM connect prefix here:
  anything else is `{:error, :invalid_key}` and the caller falls back to the
  record's body coordinates.

  The locator is a raw S3 key and is never normalized: a trailing space is a
  legal, distinct key, so trimming here would GET a nonexistent sibling of the
  exact record the resolver listed.
  """
  def fetch_im_connect_by_key(key) when is_binary(key) do
    if String.starts_with?(key, Keys.ctl_im_connects_all_prefix()),
      do: read_im_connect(key),
      else: {:error, :invalid_key}
  end

  def fetch_im_connect_by_key(_key), do: {:error, :invalid_key}

  def get_im_connect_public(tenant_id, group_id, connect_id) do
    with {:ok, _group} <- GroupDirectory.get_group(group_id, tenant_id),
         {:ok, rec} <- CasRecord.get(Keys.ctl_im_connect(group_id, trim(connect_id))),
         true <- is_nil(rec["deleted_at"]) and rec["tenant_id"] == tenant_id do
      {:ok, im_connect_public(rec)}
    else
      false -> {:error, :not_found}
      other -> other
    end
  end

  def get_agent_visible_connect_by_id(
        %{group_id: group_id, agent_id: agent_id} = scope,
        connect_id,
        provider
      ) do
    agent_role =
      case scope do
        %{agent: %{"role" => role}} when is_binary(role) -> trim(role)
        _missing_agent -> ""
      end

    with {:ok, rec} <- get_active_connect_by_id(group_id, connect_id, provider),
         {:ok, group} <- GroupDirectory.get_group(group_id),
         true <-
           tool_connect_visible_to_agent?(
             rec,
             trim(agent_id),
             trim(group["router_agent_id"]),
             agent_role
           ) do
      {:ok, rec}
    else
      false -> {:error, :not_found}
      other -> other
    end
  end

  @doc """
  The Lark and Feishu connects that get their events through a long
  connection (`SalixIM.LarkSocketRuntime`), each with the App Secret its
  socket opens with: a Feishu connect's is the tenant Feishu app's.

  They are read through their index (`index_socket_connect/1`), so the cost
  is that of the socket connects alone. An entry whose connect is deleted or
  no longer a socket connect is removed. An entry whose connect is not there
  yet is removed only after `@socket_index_grace_ms`: the entry is written
  before the connect.
  """
  def list_socket_connects do
    with {:ok, objects} <- list_s3_objects_paginated(Keys.ctl_im_socket_connects_prefix()) do
      {:ok,
       objects
       |> Enum.flat_map(&indexed_socket_connect/1)
       |> Enum.reject(& &1["disabled_at"])
       |> Enum.filter(&tool_visible_connect?/1)
       |> Enum.sort_by(&{&1["provider"] || "", &1["created_at"] || 0, &1["connect_id"] || ""})
       |> Enum.map(&with_socket_secret/1)
       |> Enum.filter(&(trim(&1["app_secret"]) != ""))}
    end
  end

  defp indexed_socket_connect(%{key: key}) do
    with {:ok, %{"group_id" => group_id, "connect_id" => connect_id}} <- CasRecord.get(key),
         {:ok, rec} <- CasRecord.get(Keys.ctl_im_connect(group_id, connect_id)) do
      if socket_connect?(rec) and is_nil(rec["deleted_at"]) do
        [rec]
      else
        _ = S3.delete(key)
        []
      end
    else
      {:error, :not_found} ->
        with {:ok, entry} <- CasRecord.get(key),
             true <- now() - num(entry["created_at"]) > @socket_index_grace_ms do
          _ = S3.delete(key)
        end

        []

      _unreadable ->
        []
    end
  end

  defp socket_connect?(%{"provider" => provider, "events" => events})
       when provider in ["lark", "feishu"] and is_binary(events),
       do: String.trim(events) == "socket"

  defp socket_connect?(_rec), do: false

  @doc """
  Indexes a Lark or Feishu connect whose events come through a long
  connection, for `list_socket_connects/0`. Any other connect is left out.
  """
  def index_socket_connect(rec) when is_map(rec) do
    if socket_connect?(rec) do
      with group_id when is_binary(group_id) <- rec["group_id"],
           connect_id when is_binary(connect_id) <- rec["connect_id"],
           group_id = String.trim(group_id),
           connect_id = String.trim(connect_id),
           true <- group_id != "" and connect_id != "" do
        case CasRecord.ensure(Keys.ctl_im_socket_connect(connect_id), fn ->
               %{
                 "group_id" => group_id,
                 "connect_id" => connect_id,
                 "created_at" => now()
               }
             end) do
          {:ok, %{"group_id" => ^group_id, "connect_id" => ^connect_id}} -> :ok
          {:ok, _other} -> {:error, :connect_index_conflict}
          other -> other
        end
      else
        _ -> {:error, :invalid_connect_record}
      end
    else
      :ok
    end
  end

  def index_socket_connect(_rec), do: {:error, :invalid_connect_record}

  @doc """
  Indexes every socket connect stored before the index existed: one paginated
  scan of all connects. `SalixIM.LarkSocketRuntime` runs it once when it
  starts, never in its passes.
  """
  def index_socket_connects do
    unwrap_index_pass(index_all_connects_detailed(&index_socket_connect/1))
  end

  defp with_socket_secret(%{"provider" => "feishu"} = connect),
    do: Map.put(connect, "app_secret", trim(feishu_tenant_app_for_connect(connect)["app_secret"]))

  defp with_socket_secret(connect), do: connect

  defp polled_connect?(%{"provider" => "wechat"} = rec),
    do: rec["runtime_mode"] != "webhook" and rec["status"] in ["prepared", "connected"]

  defp polled_connect?(%{"provider" => "telegram"} = rec),
    do: rec["runtime_mode"] != "webhook" and rec["status"] != "pending"

  defp polled_connect?(_rec), do: false

  @doc """
  Indexes a polled Telegram or WeChat connect for
  `list_runtime_provider_connects/1`. Any other connect is left out.
  """
  def index_polled_connect(rec) when is_map(rec) do
    if polled_connect?(rec) do
      with group_id when is_binary(group_id) <- rec["group_id"],
           connect_id when is_binary(connect_id) <- rec["connect_id"],
           group_id = String.trim(group_id),
           connect_id = String.trim(connect_id),
           true <- group_id != "" and connect_id != "" do
        case CasRecord.ensure(Keys.ctl_im_polled_connect(connect_id), fn ->
               %{
                 "group_id" => group_id,
                 "connect_id" => connect_id,
                 "created_at" => now()
               }
             end) do
          {:ok, %{"group_id" => ^group_id, "connect_id" => ^connect_id}} -> :ok
          {:ok, _other} -> {:error, :connect_index_conflict}
          other -> other
        end
      else
        _ -> {:error, :invalid_connect_record}
      end
    else
      :ok
    end
  end

  def index_polled_connect(_rec), do: {:error, :invalid_connect_record}

  @doc """
  Indexes every polled connect (and legacy Slack `oauth_state` entry) stored
  before the indexes existed: one paginated scan of all connects.
  """
  def index_polled_connects do
    unwrap_index_pass(index_polled_connects_pass())
  end

  @doc """
  One startup backfill pass that indexes polled connects and legacy Slack
  `oauth_state` entries, returning `{:partial, failed_keys, first_error}` when
  specific connect keys failed so the caller can retry only those keys without
  re-listing `ctl/im_connects/`.
  """
  def index_polled_connects_pass do
    index_all_connects_detailed(&index_polled_and_oauth_record/1)
  end

  @doc """
  Retries indexing only the specific `ctl/im_connects/` keys that failed during
  a previous startup backfill pass, without listing `ctl/im_connects/`.
  """
  def retry_index_polled_connects(failed_keys) when is_list(failed_keys) do
    {remaining_rev, first_error} =
      Enum.reduce(failed_keys, {[], nil}, fn key, {rem_acc, err_acc} ->
        case index_connect_key(key, &index_polled_and_oauth_record/1, allow_not_found?: true) do
          :ok -> {rem_acc, err_acc}
          {:error, _} = err -> {[key | rem_acc], err_acc || err}
        end
      end)

    case remaining_rev do
      [] -> :ok
      keys -> {:partial, Enum.reverse(keys), first_error}
    end
  end

  @doc """
  Indexes every live Slack connect's `oauth_state` for O(1) OAuth callback
  resolution.
  """
  def index_slack_oauth_states do
    unwrap_index_pass(index_all_connects_detailed(&index_slack_oauth_record/1))
  end

  defp index_polled_and_oauth_record(rec) do
    polled_res = index_polled_connect(rec)
    oauth_res = index_slack_oauth_record(rec)

    case {polled_res, oauth_res} do
      {:ok, :ok} -> :ok
      {{:error, _} = err, _} -> err
      {_, {:error, _} = err} -> err
    end
  end

  defp index_slack_oauth_record(%{"provider" => "slack"} = rec) do
    case rec["oauth_state"] do
      nil ->
        :ok

      state when is_binary(state) ->
        case String.trim(state) do
          "" -> :ok
          trimmed -> index_slack_oauth_state(rec["group_id"], rec["connect_id"], trimmed)
        end

      _non_binary ->
        {:error, :invalid_connect_record}
    end
  end

  defp index_slack_oauth_record(_rec), do: :ok

  defp unwrap_index_pass(:ok), do: :ok
  defp unwrap_index_pass({:partial, _failed_keys, first_error}), do: first_error
  defp unwrap_index_pass({:error, _reason} = error), do: error

  defp load_indexed_polled_connects([]), do: {:ok, []}

  defp load_indexed_polled_connects(objects) do
    SystemsClock.async_stream_nolink(
      objects,
      &indexed_polled_connect/1,
      max_concurrency: @polled_index_read_concurrency,
      ordered: true,
      timeout: @polled_index_read_timeout_ms,
      on_timeout: :kill_task
    )
    |> Enum.reduce_while({:ok, {[], []}}, fn
      {:ok, {:ok, :skip}}, {:ok, acc} ->
        {:cont, {:ok, acc}}

      {:ok, {:ok, {:stale, key}}}, {:ok, {records, stale_keys}} ->
        {:cont, {:ok, {records, [key | stale_keys]}}}

      {:ok, {:ok, rec}}, {:ok, {records, stale_keys}} ->
        {:cont, {:ok, {[rec | records], stale_keys}}}

      {:ok, {:error, _reason} = error}, {:ok, _acc} ->
        {:halt, error}

      {:exit, reason}, {:ok, _acc} ->
        {:halt, {:error, {:connect_index_read_failed, reason}}}
    end)
    |> case do
      {:ok, {records, stale_keys}} ->
        cleanup_stale_polled_index_keys(Enum.reverse(stale_keys))
        {:ok, Enum.reverse(records)}

      error ->
        error
    end
  end

  defp cleanup_stale_polled_index_keys([]), do: :ok

  defp cleanup_stale_polled_index_keys(stale_keys) do
    stale_keys
    |> Enum.take(@polled_index_read_concurrency)
    |> SystemsClock.async_stream_nolink(
      &safe_delete_index/1,
      max_concurrency: @polled_index_read_concurrency,
      ordered: false,
      timeout: stale_index_delete_timeout_ms(),
      on_timeout: :kill_task
    )
    |> Enum.each(fn _ -> :ok end)
  end

  defp stale_index_delete_timeout_ms do
    :salix_im
    |> SystemsRuntime.get_env(
      :polled_index_delete_timeout_ms,
      @default_stale_index_delete_timeout_ms
    )
    |> num()
    |> max(1)
  end

  defp safe_delete_index(key) do
    _ = S3.delete(key)
    :ok
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  defp indexed_polled_connect(%{key: key}) do
    case CasRecord.get(key, :invalid_connect_index) do
      {:ok, %{"group_id" => group_id, "connect_id" => connect_id} = entry}
      when is_binary(group_id) and group_id != "" and is_binary(connect_id) and connect_id != "" ->
        connect_key = Keys.ctl_im_connect(group_id, connect_id)

        case CasRecord.get(connect_key, :invalid_connect_record) do
          {:ok, rec} ->
            if polled_connect?(rec) and is_nil(rec["deleted_at"]) and
                 rec["group_id"] == group_id and rec["connect_id"] == connect_id do
              {:ok, rec}
            else
              {:ok, {:stale, key}}
            end

          {:error, :not_found} ->
            if now() - num(entry["created_at"]) > @socket_index_grace_ms do
              {:ok, {:stale, key}}
            else
              {:ok, :skip}
            end

          {:error, reason} ->
            {:error, {:connect_record_unavailable, connect_key, reason}}
        end

      {:ok, _malformed} ->
        {:error, {:connect_record_unavailable, key, :invalid_connect_index}}

      {:error, :not_found} ->
        {:ok, :skip}

      {:error, reason} ->
        {:error, {:connect_record_unavailable, key, reason}}
    end
  end

  def list_runtime_provider_connects(providers \\ ["telegram", "wechat"]) do
    providers = providers |> List.wrap() |> Enum.map(&trim/1)

    with {:ok, objects} <- list_s3_objects_paginated(Keys.ctl_im_polled_connects_prefix()),
         {:ok, records} <- load_indexed_polled_connects(objects) do
      {:ok,
       records
       |> Enum.reject(& &1["disabled_at"])
       |> Enum.filter(&(&1["provider"] in providers))
       |> Enum.filter(&tool_visible_connect?/1)
       |> Enum.sort_by(&{&1["provider"] || "", &1["created_at"] || 0, &1["connect_id"] || ""})}
    end
  end

  @doc """
  Validate local Slack connect preconditions (group existence, member_scope,
  inbound_agent_id, and inbound_tasks) before making external Slack API calls.
  """
  @spec validate_slack_im_connect_preconditions(String.t(), String.t(), map()) ::
          :ok | {:error, term()}
  def validate_slack_im_connect_preconditions(tenant_id, group_id, attrs) when is_map(attrs) do
    with {:ok, group} <- GroupDirectory.get_group(group_id, tenant_id),
         :ok <- validate_slack_member_scope_attr(attrs),
         {:ok, _inbound_agent, _inbound_tasks} <- resolve_slack_inbound(group, attrs) do
      :ok
    end
  end

  defp validate_slack_member_scope_attr(%{"member_scope" => nil}), do: :ok
  defp validate_slack_member_scope_attr(%{"member_scope" => ""}), do: :ok

  defp validate_slack_member_scope_attr(%{"member_scope" => scope})
       when scope in ["organization", "external"],
       do: :ok

  defp validate_slack_member_scope_attr(%{"member_scope" => _other}),
    do: {:error, :invalid_member_scope}

  defp validate_slack_member_scope_attr(_attrs), do: :ok

  def create_slack_im_connect(tenant_id, group_id, attrs) when is_map(attrs) do
    with {:ok, group} <- GroupDirectory.get_group(group_id, tenant_id),
         :ok <-
           validate_required_attrs(attrs, [
             "app_id",
             "client_id",
             "client_secret",
             "signing_secret"
           ]),
         {:ok, inbound_agent, inbound_tasks} <- resolve_slack_inbound(group, attrs),
         app_id <- trim(attrs["app_id"]),
         :ok <- ProviderIdentity.ensure_available("slack", app_id) do
      now = now()
      connect_id = Ids.new_connect_id()
      oauth_state = random_id()

      rec =
        %{
          "connect_id" => connect_id,
          "tenant_id" => tenant_id,
          "group_id" => group_id,
          "provider" => "slack",
          "app_name" => nonblank(attrs["app_name"], "Comma"),
          "app_id" => trim(attrs["app_id"]),
          "slack_commands" => %{
            "app_id" => trim(attrs["app_id"]),
            "revision" => 0,
            "commands" => [],
            "status" => "not_configured"
          },
          "client_id" => trim(attrs["client_id"]),
          "client_secret" => trim(attrs["client_secret"]),
          "signing_secret" => trim(attrs["signing_secret"]),
          "inbound_agent_id" => inbound_agent["agent_id"],
          "connect_generation" => ULID.generate(),
          "triage_activation_generation" => ULID.generate(),
          "triage_enabled" => false,
          "oauth_state" => oauth_state,
          "oauth_completed_at" => 0,
          "member_scope" => Members.initial_scope(attrs),
          "created_at" => now,
          "updated_at" => now
        }
        |> maybe_put_nonblank(
          "inbound_event_not_before_ms",
          attrs["inbound_event_not_before_ms"]
        )
        |> maybe_put_nonblank("initiator_email", attrs["initiator_email"])
        |> put_inbound_tasks(inbound_tasks)
        |> maybe_put_slack_auto_join(attrs["auto_join_public_channels"])

      with :ok <-
             ProviderIdentity.reserve_provider("slack", app_id, tenant_id, group_id, connect_id),
           :ok <- index_slack_oauth_state(group_id, connect_id, oauth_state) do
        case CasRecord.create(Keys.ctl_im_connect(group_id, connect_id), rec) do
          {:ok, rec} ->
            InstallationCache.changed(rec)
            observe_search_connect(rec)
            {:ok, im_connect_public(rec)}

          other ->
            delete_slack_oauth_state_index(oauth_state)
            _ = ProviderIdentity.release_provider("slack", app_id, connect_id)
            other
        end
      else
        other ->
          _ = ProviderIdentity.release_provider("slack", app_id, connect_id)
          other
      end
    end
  end

  def update_slack_im_connect(tenant_id, group_id, connect_id, attrs) when is_map(attrs) do
    with {:ok, group} <- GroupDirectory.get_group(group_id, tenant_id),
         {:ok, current} <- get_active_connect_by_id(group_id, connect_id, "slack"),
         true <- current["tenant_id"] == tenant_id,
         {:ok, exemptions} <- validate_audience_exemptions(attrs),
         next_app_id <- nonblank(attrs["app_id"], current["app_id"]),
         {:ok, inbound_agent, inbound_tasks} <- resolve_slack_inbound(group, attrs, current),
         :ok <- ProviderIdentity.ensure_available("slack", next_app_id, connect_id) do
      new_oauth_state = if attrs["reset_oauth"] == true, do: random_id(), else: nil

      with :ok <-
             if(new_oauth_state,
               do: index_slack_oauth_state(group_id, connect_id, new_oauth_state),
               else: :ok
             ) do
        ProviderIdentity.update(
          "slack",
          tenant_id,
          group_id,
          connect_id,
          current["app_id"],
          next_app_id,
          fn ->
            # Test pause point INSIDE the protocol's in-flight window: the
            # NEW identity is reserved, the canonical CAS has not landed.
            ProviderIdentityBarrier.hit(:connect_update_canonical)

            update_existing(Keys.ctl_im_connect(group_id, connect_id), fn rec ->
              rec
              |> maybe_revoke_slack_triage_on_update(
                next_app_id,
                inbound_agent["agent_id"],
                attrs
              )
              |> maybe_put_nonblank("app_name", attrs["app_name"])
              |> then(fn record ->
                if current["app_id"] == next_app_id,
                  do: record,
                  else:
                    Map.put(record, "slack_commands", %{
                      "app_id" => next_app_id,
                      "revision" => 0,
                      "commands" => [],
                      "status" => "not_configured"
                    })
              end)
              |> Map.put("app_id", next_app_id)
              |> maybe_put_nonblank("client_id", attrs["client_id"])
              |> maybe_put_nonblank("client_secret", attrs["client_secret"])
              |> maybe_put_nonblank("signing_secret", attrs["signing_secret"])
              |> maybe_put_nonblank("initiator_email", attrs["initiator_email"])
              |> Map.put("inbound_agent_id", inbound_agent["agent_id"])
              |> put_inbound_tasks(inbound_tasks)
              |> maybe_reset_slack_oauth(new_oauth_state)
              |> maybe_put_slack_auto_join(attrs["auto_join_public_channels"])
              |> put_audience_exemptions(exemptions)
              |> Map.put("updated_at", now())
            end)
          end
        )
        |> case do
          {:ok, _rec} = ok ->
            public_result(ok)

          other ->
            if new_oauth_state, do: delete_slack_oauth_state_index(new_oauth_state)
            other
        end
      end
    else
      false -> {:error, :not_found}
      other -> other
    end
  end

  def create_telegram_im_connect(tenant_id, group_id, attrs) when is_map(attrs) do
    with {:ok, bot} <- validate_telegram_bot_token(attrs["bot_token"]),
         {:ok, allowed} <- telegram_allowed_chats(attrs),
         {:ok, rec} <-
           create_secret_connect(
             tenant_id,
             group_id,
             "telegram",
             attrs,
             ["bot_token"],
             fn rec ->
               rec
               |> put_telegram_bot_fields(attrs, bot)
               |> put_telegram_allowed_chats(allowed)
             end,
             identity: {"telegram", trim(bot["id"])},
             index: &index_polled_connect/1
           ) do
      sync_telegram_commands(rec, attrs)
      {:ok, rec}
    end
  end

  # The bot's task commands (`SalixIM.TelegramCommands`). Only a path that has
  # just checked the token with `getMe` calls this; a failure is logged and
  # leaves the connect as it is.
  defp sync_telegram_commands(rec, attrs) do
    _ = SalixIM.TelegramCommands.sync(Map.put(rec, "bot_token", trim(attrs["bot_token"])))
    :ok
  end

  defp put_telegram_bot_fields(rec, attrs, bot) do
    rec
    |> Map.put("bot_token", trim(attrs["bot_token"]))
    |> Map.put("bot_user_id", trim(bot["id"]))
    |> Map.put("bot_username", trim(bot["username"]))
    |> Map.put("bot_display_name", trim(bot["first_name"]))
    |> Map.put("can_read_all_group_messages", bot["can_read_all_group_messages"] == true)
    |> Map.put("updates_offset", 0)
    |> Map.put("status", "connected")
    |> Map.put("last_error", "")
    |> Map.put("connected_at", now())
  end

  # `allowed_chat_ids` names the chats a connect serves (`SalixIM.Provider.Telegram`).
  # A connect created without one serves every chat that reaches its bot.
  defp telegram_allowed_chats(%{"allowed_chat_ids" => ids}) when is_list(ids) do
    allowed = ids |> Enum.map(&trim/1) |> Enum.reject(&(&1 == "")) |> Enum.uniq()

    if length(allowed) <= @telegram_allowed_chats_max,
      do: {:ok, allowed},
      else:
        {:error,
         {:bad_request, "allowed_chat_ids has more than #{@telegram_allowed_chats_max} chats"}}
  end

  defp telegram_allowed_chats(%{"allowed_chat_ids" => _ids}),
    do: {:error, {:bad_request, "allowed_chat_ids must be a list"}}

  defp telegram_allowed_chats(_attrs), do: {:ok, nil}

  defp put_telegram_allowed_chats(rec, nil), do: rec
  defp put_telegram_allowed_chats(rec, allowed), do: Map.put(rec, "allowed_chat_ids", allowed)

  @audience_exemption_ids_max 200

  defp validate_audience_exemptions(attrs) do
    with {:ok, chats} <- audience_exemption_ids(attrs, "trusted_internal_chat_ids"),
         {:ok, users} <- audience_exemption_ids(attrs, "trusted_external_user_ids") do
      {:ok, {chats, users}}
    end
  end

  defp audience_exemption_ids(attrs, key) do
    case Map.fetch(attrs, key) do
      :error ->
        {:ok, :unchanged}

      {:ok, ids} when is_list(ids) ->
        if Enum.all?(ids, &is_binary/1) do
          normalized =
            ids
            |> Enum.map(&String.trim/1)
            |> Enum.reject(&(&1 == ""))
            |> Enum.uniq()

          if length(normalized) <= @audience_exemption_ids_max,
            do: {:ok, normalized},
            else:
              {:error,
               {:bad_request, "#{key} has more than #{@audience_exemption_ids_max} entries"}}
        else
          {:error, {:bad_request, "#{key} must be a list of strings"}}
        end

      {:ok, _other} ->
        {:error, {:bad_request, "#{key} must be a list of strings"}}
    end
  end

  defp put_audience_exemptions(rec, {chats, users}) do
    rec
    |> maybe_put_audience_exemption("trusted_internal_chat_ids", chats)
    |> maybe_put_audience_exemption("trusted_external_user_ids", users)
  end

  defp maybe_put_audience_exemption(rec, _key, :unchanged), do: rec
  defp maybe_put_audience_exemption(rec, key, ids), do: Map.put(rec, key, ids)

  @doc "The chats noted on a connect, allowed or not, so an admin can pick the ones it serves."
  def list_telegram_observed_chats(tenant_id, group_id, connect_id) do
    with {:ok, current} <- get_active_or_disabled_connect(group_id, connect_id),
         true <- current["tenant_id"] == tenant_id and current["provider"] == "telegram" do
      SalixIM.ProviderObservations.list_telegram_chats(connect_id, nil, 100)
    else
      false -> {:error, :not_found}
      other -> other
    end
  end

  @doc """
  Prepares a disabled Comma iMessage DM route; uses CommaTelegramBinding.tla's prepare transition.
  A Photon route also records the assigned line's Photon User as its sender.
  """
  def ensure_managed_imessage_im_connect(tenant_id, group_id, %{"transport" => "photon"} = attrs) do
    photon = SalixIM.PhotonIMessage

    if photon.configured?() do
      create_secret_connect(
        tenant_id,
        group_id,
        "imessage",
        attrs,
        ["sender_handle", "chat_guid", "agent_user_id"],
        fn rec ->
          Map.merge(rec, %{
            "managed_by" => "comma_product",
            "managed_peer_id" => trim(attrs["sender_handle"]),
            "managed_chat_id" => trim(attrs["chat_guid"]),
            "relay_id" => photon.relay_id(),
            "bot_user_id" => trim(attrs["agent_user_id"]),
            "bot_display_name" => photon.identity(),
            "runtime_mode" => "photon",
            "status" => "connected",
            "disabled_at" => now()
          })
        end
      )
    else
      {:error, :imessage_unavailable}
    end
  end

  def ensure_managed_imessage_im_connect(tenant_id, group_id, attrs) when is_map(attrs) do
    relay = SalixIM.IMessageRelay

    if relay.configured?() do
      create_secret_connect(
        tenant_id,
        group_id,
        "imessage",
        attrs,
        ["sender_handle", "chat_guid"],
        fn rec ->
          Map.merge(rec, %{
            "managed_by" => "comma_product",
            "managed_peer_id" => trim(attrs["sender_handle"]),
            "managed_chat_id" => trim(attrs["chat_guid"]),
            "relay_id" => relay.relay_id(),
            "bot_user_id" => relay.shared_handle(),
            "bot_display_name" => relay.shared_identity(),
            "runtime_mode" => "product_relay",
            "status" => "connected",
            "disabled_at" => now()
          })
        end
      )
    else
      {:error, :imessage_unavailable}
    end
  end

  @doc "Comma coordinator only, after the authoritative binding has committed."
  def activate_managed_imessage_im_connect(tenant_id, group_id, connect_id) do
    with {:ok, rec} <- get_active_or_disabled_connect(group_id, connect_id),
         true <- rec["managed_by"] == "comma_product" and rec["provider"] == "imessage" do
      set_im_connect_disabled(tenant_id, group_id, connect_id, false)
    else
      false -> {:error, :not_found}
      other -> other
    end
  end

  @doc """
  Prepares a fresh, disabled Comma product Telegram connect for one Group.

  The bot token is shared product configuration, while `managed_peer_id` is the
  only Telegram DM this Group may address. Comma activates it only AFTER its
  binding transaction commits. A failed/ambiguous prepare cannot grant send
  authority. Ids and peers are immutable; deletion is terminal, including when
  a delayed activation CAS races deletion. Modeled in CommaTelegramBinding.tla.
  These connects are excluded from ProviderRuntime polling.
  """
  def ensure_managed_telegram_im_connect(tenant_id, group_id, attrs) when is_map(attrs) do
    telegram_user_id = trim(attrs["telegram_user_id"])

    with {:ok, _group} <- GroupDirectory.get_group(group_id, tenant_id),
         true <- telegram_user_id != "",
         {:ok, bot} <- validate_telegram_bot_token(attrs["bot_token"]) do
      managed_fields = fn rec ->
        rec
        |> Map.put("bot_token", trim(attrs["bot_token"]))
        |> Map.put("bot_user_id", trim(bot["id"]))
        |> Map.put("bot_username", trim(bot["username"]))
        |> Map.put("bot_display_name", trim(bot["first_name"]))
        |> Map.put("managed_by", "comma_product")
        |> Map.put("managed_peer_id", telegram_user_id)
        |> Map.put("runtime_mode", "webhook")
        |> Map.put("status", "connected")
        |> Map.put("last_error", "")
        |> Map.put("connected_at", now())
        |> Map.put("disabled_at", now())
      end

      create_secret_connect(
        tenant_id,
        group_id,
        "telegram",
        attrs,
        ["bot_token", "telegram_user_id"],
        managed_fields
      )
    else
      false -> {:error, {:bad_request, "telegram_user_id is required"}}
      other -> other
    end
  end

  @doc "Comma lifecycle coordinator only; the binding must already be committed."
  def activate_managed_telegram_im_connect(tenant_id, group_id, connect_id) do
    with {:ok, rec} <- get_active_or_disabled_connect(group_id, connect_id),
         true <- rec["managed_by"] == "comma_product" and rec["provider"] == "telegram" do
      set_im_connect_disabled(tenant_id, group_id, connect_id, false)
    else
      false -> {:error, :not_found}
      other -> other
    end
  end

  @telegram_external_user_exemption_error "trusted_external_user_ids is not supported for telegram connects; use trusted_internal_chat_ids for groups or allowed_chat_ids for private chats"

  defp validate_telegram_audience_exemptions(attrs) do
    if Map.has_key?(attrs, "trusted_external_user_ids") do
      {:error, {:bad_request, @telegram_external_user_exemption_error}}
    else
      validate_audience_exemptions(attrs)
    end
  end

  # A request with `allowed_chat_ids` or audience exemptions and no token
  # changes those lists and nothing else: the token path below also rewinds
  # the update offset.
  def update_telegram_im_connect(
        tenant_id,
        group_id,
        connect_id,
        attrs
      )
      when is_map(attrs) and not is_map_key(attrs, "bot_token") and
             (is_map_key(attrs, "allowed_chat_ids") or
                is_map_key(attrs, "trusted_internal_chat_ids") or
                is_map_key(attrs, "trusted_external_user_ids")) do
    with :ok <- reject_managed_telegram_mutation(group_id, connect_id),
         {:ok, current} <- get_active_or_disabled_connect(group_id, connect_id),
         true <- current["tenant_id"] == tenant_id and current["provider"] == "telegram",
         {:ok, allowed} <- telegram_allowed_chats(attrs),
         {:ok, exemptions} <- validate_telegram_audience_exemptions(attrs) do
      update_existing(Keys.ctl_im_connect(group_id, connect_id), fn rec ->
        rec
        |> put_telegram_allowed_chats(allowed)
        |> put_audience_exemptions(exemptions)
        |> Map.put("updated_at", now())
      end)
      |> public_result()
    else
      false -> {:error, :not_found}
      other -> other
    end
  end

  def update_telegram_im_connect(tenant_id, group_id, connect_id, attrs) when is_map(attrs) do
    with :ok <- reject_managed_telegram_mutation(group_id, connect_id),
         {:ok, current} <- get_active_or_disabled_connect(group_id, connect_id),
         true <- current["tenant_id"] == tenant_id and current["provider"] == "telegram",
         {:ok, bot} <- validate_telegram_bot_token(attrs["bot_token"]),
         {:ok, allowed} <- telegram_allowed_chats(attrs),
         {:ok, exemptions} <- validate_telegram_audience_exemptions(attrs) do
      ProviderIdentity.update(
        "telegram",
        tenant_id,
        group_id,
        connect_id,
        current["bot_user_id"],
        bot["id"],
        fn ->
          update_secret_connect(
            tenant_id,
            group_id,
            connect_id,
            "telegram",
            attrs,
            ["bot_token"],
            fn rec ->
              rec
              |> put_telegram_bot_fields(attrs, bot)
              |> put_telegram_allowed_chats(allowed)
              |> put_audience_exemptions(exemptions)
            end
          )
        end
      )
      |> tap(fn
        {:ok, rec} -> sync_telegram_commands(rec, attrs)
        _error -> :ok
      end)
    else
      false -> {:error, :not_found}
      other -> other
    end
  end

  @feishu_event_fields ["events", "owner_only", "owner_open_id"]

  @doc """
  Connects the tenant's Feishu app to a Group. The app's secrets live in the
  tenant Feishu-app store (`SalixIM.Ports.ProviderAppStore`); Feishu delivers
  events to `webhook_url`.

  With `"events" => "socket"` the events come through the app's long
  connection (`SalixIM.LarkSocket`) instead, as for a Lark connect: an app
  made by a scan has no request URL. `"owner_only" => true` makes it one
  person's bot (Comma): only `"owner_open_id"`'s messages and card presses
  reach the Router, and nobody's when it is missing.
  """
  def create_feishu_im_connect(tenant_id, group_id, attrs) when is_map(attrs) do
    app_id = trim(attrs["app_id"])

    with :ok <- validate_lark_choice(attrs, "events", ["webhook", "socket"]),
         :ok <- validate_lark_owner(attrs),
         {:ok, attrs, own_secret} <- feishu_connect_secrets(tenant_id, %{}, attrs),
         {:ok, token} <- validate_feishu_credentials(app_id, attrs["app_secret"]),
         :ok <- ProviderIdentity.ensure_available("feishu", app_id) do
      bot = fetch_feishu_bot_info(token)
      tenant_key = nonblank(attrs["tenant_key"], fetch_feishu_tenant_key(token))

      create_secret_connect(
        tenant_id,
        group_id,
        "feishu",
        attrs,
        ["app_id"],
        fn rec ->
          rec
          |> Map.put("app_name", nonblank(attrs["app_name"], nonblank(bot.app_name, "Comma")))
          |> put_lark_suite_installation(app_id)
          |> put_optional_nonblank("tenant_key", tenant_key)
          |> put_own_feishu_secret(own_secret)
          |> Map.put("bot_open_id", bot.open_id)
          |> put_feishu_events(attrs)
          |> Map.put("member_scope", Members.initial_scope(attrs))
          |> Map.put("status", "connected")
          |> Map.put("last_error", "")
          |> Map.put("connected_at", now())
        end,
        identity: {"feishu", app_id}
      )
      |> sync_directory()
    end
  end

  def update_feishu_im_connect(tenant_id, group_id, connect_id, attrs)
      when is_map(attrs) and not is_map_key(attrs, "app_id") and
             not is_map_key(attrs, "app_secret") and
             (is_map_key(attrs, "trusted_internal_chat_ids") or
                is_map_key(attrs, "trusted_external_user_ids")) do
    with {:ok, current} <- get_active_or_disabled_connect(group_id, connect_id),
         true <- current["tenant_id"] == tenant_id and current["provider"] == "feishu",
         {:ok, exemptions} <- validate_audience_exemptions(attrs) do
      update_existing(Keys.ctl_im_connect(group_id, connect_id), fn rec ->
        rec
        |> put_audience_exemptions(exemptions)
        |> Map.put("updated_at", now())
      end)
      |> public_result()
    else
      false -> {:error, :not_found}
      other -> other
    end
  end

  def update_feishu_im_connect(tenant_id, group_id, connect_id, attrs) when is_map(attrs) do
    app_id = trim(attrs["app_id"])

    with {:ok, current} <- get_active_or_disabled_connect(group_id, connect_id),
         true <- current["tenant_id"] == tenant_id and current["provider"] == "feishu",
         {:ok, exemptions} <- validate_audience_exemptions(attrs),
         {:ok, attrs, own_secret} <- feishu_connect_secrets(tenant_id, current, attrs),
         {:ok, token} <- validate_feishu_credentials(app_id, attrs["app_secret"]),
         :ok <- ProviderIdentity.ensure_available("feishu", app_id, connect_id) do
      bot = fetch_feishu_bot_info(token)
      same_app? = trim(current["app_id"]) == app_id

      tenant_key =
        nonblank(
          attrs["tenant_key"],
          nonblank(
            fetch_feishu_tenant_key(token),
            if(same_app?, do: trim(current["tenant_key"]), else: "")
          )
        )

      bot_open_id =
        nonblank(bot.open_id, if(same_app?, do: trim(current["bot_open_id"]), else: ""))

      # One-time compatibility guard for legacy "Bridge" connects backfilled in #5912;
      # remove the != "Bridge" exclusion once that backfill completes.
      preserved_app_name =
        if same_app? and trim(current["app_name"]) != "Bridge",
          do: current["app_name"],
          else: ""

      app_name =
        nonblank(attrs["app_name"], nonblank(bot.app_name, nonblank(preserved_app_name, "Comma")))

      ProviderIdentity.update(
        "feishu",
        tenant_id,
        group_id,
        connect_id,
        current["app_id"],
        app_id,
        fn ->
          update_secret_connect(
            tenant_id,
            group_id,
            connect_id,
            "feishu",
            attrs,
            ["app_id"],
            fn rec ->
              rec
              |> Map.put("app_name", app_name)
              |> put_lark_suite_installation(app_id)
              |> put_optional_nonblank("tenant_key", tenant_key)
              |> put_own_feishu_secret(own_secret)
              |> Map.put("bot_open_id", bot_open_id)
              |> put_feishu_events(Map.merge(Map.take(current, @feishu_event_fields), attrs))
              |> put_audience_exemptions(exemptions)
              |> Map.put("status", "connected")
              |> Map.put("last_error", "")
              |> Map.put("connected_at", now())
              |> Map.delete("missing_scopes")
            end
          )
        end
      )
      |> sync_directory()
    else
      false -> {:error, :not_found}
      other -> other
    end
  end

  # A Feishu or Lark connect whose app was set up or changed reads its
  # Contacts data range into the stored copy, in the background.
  defp sync_directory({:ok, %{"provider" => "feishu"} = connect} = result) do
    SalixIM.Provider.Feishu.DirectorySnapshot.schedule(connect)
    result
  end

  defp sync_directory({:ok, %{"provider" => "lark"} = connect} = result) do
    SalixIM.Provider.Lark.DirectorySnapshot.schedule(connect)
    result
  end

  defp sync_directory(result), do: result

  # How a Feishu connect gets its events, and whose messages it takes.
  defp put_feishu_events(rec, attrs) do
    events = lark_events(attrs)

    rec
    |> Map.put("events", events)
    |> Map.put("owner_only", attrs["owner_only"] == true)
    |> Map.put("owner_open_id", trim(attrs["owner_open_id"]))
    |> Map.put(
      "webhook_url",
      if(events == "webhook", do: public_base_url() <> "/v1/im/feishu/events", else: "")
    )
  end

  @doc """
  Begins making a Feishu app by a scan (`SalixIM.Provider.Lark.Registration`):
  the link a person opens in Feishu and the device code to finish it with.
  """
  def begin_feishu_registration(name, opts \\ []),
    do: SalixIM.Provider.Lark.Registration.begin("feishu", nonblank(name, "Comma"), opts)

  @doc """
  Asks once whether the scan made the app
  (`SalixIM.Provider.Lark.Registration.poll/2`). A Lark account's app is
  refused: its socket only opens on Lark's hosts.
  """
  def poll_feishu_registration(domain, device_code) do
    case SalixIM.Provider.Lark.Registration.poll(domain, device_code) do
      {:ok, %{domain: "lark"}} -> {:error, "This is a Lark account. Connect it to Lark."}
      other -> other
    end
  end

  @doc """
  Asks once whether the scan made the Feishu app, and connects its bot to the
  Group when it did. The connect owns the app's App Secret, as a Lark connect
  does, so a tenant can connect several scanned apps; its events come through
  the long connection. With `owner: true` the person who made the app is the
  one person whose messages reach the Router.

  A Lark account's app is refused. Returns `{:ok, connect}`,
  `{:pending, domain}` or `{:slow_down, domain}` (ask again on `domain`), or
  `{:error, reason}`. Asked again after it connected, it answers the same
  connect.
  """
  def finish_feishu_registration(tenant_id, group_id, domain, device_code, opts \\ []) do
    owner? = Keyword.get(opts, :owner, false)

    case poll_feishu_registration(domain, device_code) do
      # An owner's bot without its owner would answer everyone of the tenant.
      {:ok, %{open_id: nil}} when owner? ->
        {:error, "Feishu did not say who made the app"}

      {:ok, app} ->
        with {:ok, nil} <- scanned_connect(group_id, "feishu", app.app_id),
             {:error, _reason} = error <-
               create_feishu_im_connect(tenant_id, group_id, %{
                 "app_id" => app.app_id,
                 "app_secret" => app.app_secret,
                 "events" => "socket",
                 "owner_only" => owner?,
                 "owner_open_id" => if(owner?, do: app.open_id, else: ""),
                 "member_scope" => Keyword.get(opts, :member_scope)
               }),
             {:ok, nil} <- scanned_connect(group_id, "feishu", app.app_id) do
          error
        end
        |> refresh_scanned(app)

      other ->
        other
    end
  end

  @doc """
  Connects one QQ bot to a Group. The bot's AppID and AppSecret belong to the
  connect. QQ delivers events to `webhook_url`, which the bot's owner saves in
  the QQ bot console.
  """
  def create_qq_im_connect(tenant_id, group_id, attrs) when is_map(attrs) do
    app_id = trim(attrs["app_id"])

    with :ok <- validate_required_attrs(attrs, ["app_id", "app_secret"]),
         {:ok, bot} <- validate_qq_credentials(app_id, attrs["app_secret"]),
         :ok <- ProviderIdentity.ensure_available("qq", app_id) do
      create_secret_connect(
        tenant_id,
        group_id,
        "qq",
        attrs,
        ["app_id", "app_secret"],
        &put_qq_connect_fields(&1, attrs, bot),
        identity: {"qq", app_id}
      )
      |> sync_qq_command_panels(attrs)
    end
  end

  # A request with `command_menu` and no credentials changes the bot's command
  # menu (`SalixIM.Provider.QQ.Menu`) and nothing else.
  def update_qq_im_connect(tenant_id, group_id, connect_id, %{"command_menu" => items} = attrs)
      when not is_map_key(attrs, "app_secret") do
    with {:ok, current} <- get_active_or_disabled_connect(group_id, connect_id),
         true <- current["tenant_id"] == tenant_id and current["provider"] == "qq",
         {:ok, shortcuts} <- qq_command_menu(items) do
      # QQ gets the menu first: a menu QQ refused is not stored.
      case SalixIM.Provider.QQ.Menu.sync(Map.put(current, "command_menu", shortcuts)) do
        %{"private" => "failed", "group" => "failed"} ->
          {:error, {:bad_request, "QQ did not take the command menu; try again"}}

        synced ->
          update_existing(Keys.ctl_im_connect(group_id, connect_id), fn rec ->
            rec
            |> Map.put("command_menu", shortcuts)
            |> Map.put("command_menu_sync", synced)
            |> Map.put("updated_at", now())
          end)
          |> public_result()
      end
    else
      false -> {:error, :not_found}
      other -> other
    end
  end

  def update_qq_im_connect(tenant_id, group_id, connect_id, attrs) when is_map(attrs) do
    app_id = trim(attrs["app_id"])

    with {:ok, current} <- get_active_or_disabled_connect(group_id, connect_id),
         true <- current["tenant_id"] == tenant_id and current["provider"] == "qq",
         :ok <- validate_required_attrs(attrs, ["app_id", "app_secret"]),
         {:ok, bot} <- validate_qq_credentials(app_id, attrs["app_secret"]),
         :ok <- ProviderIdentity.ensure_available("qq", app_id, connect_id) do
      ProviderIdentity.update(
        "qq",
        tenant_id,
        group_id,
        connect_id,
        current["app_id"],
        app_id,
        fn ->
          update_secret_connect(
            tenant_id,
            group_id,
            connect_id,
            "qq",
            attrs,
            ["app_id", "app_secret"],
            &put_qq_connect_fields(&1, attrs, bot)
          )
        end
      )
      |> sync_qq_command_panels(attrs)
    else
      false -> {:error, :not_found}
      other -> other
    end
  end

  @doc """
  Prepares a fresh, disabled Comma product LINE connect for one Group.

  The channel secret and access token are the product's one LINE Official
  Account, and `managed_peer_id` is the only LINE user this Group serves: the
  user's private chat, and the groups where that user mentions the account.
  Comma activates it only after its binding commits, as for Telegram
  (CommaTelegramBinding.tla's prepare transition).
  """
  def ensure_managed_line_im_connect(tenant_id, group_id, attrs) when is_map(attrs) do
    with :ok <-
           validate_required_attrs(attrs, [
             "channel_secret",
             "channel_access_token",
             "line_user_id"
           ]),
         {:ok, bot} <- validate_line_credentials(attrs["channel_access_token"]) do
      create_secret_connect(
        tenant_id,
        group_id,
        "line",
        attrs,
        ["channel_secret", "channel_access_token", "line_user_id"],
        fn rec ->
          rec
          |> Map.put("app_id", trim(bot["userId"]))
          |> Map.put("channel_secret", trim(attrs["channel_secret"]))
          |> Map.put("channel_access_token", trim(attrs["channel_access_token"]))
          |> Map.put("bot_user_id", trim(bot["userId"]))
          |> Map.put("bot_username", trim(bot["basicId"]))
          |> Map.put("bot_display_name", trim(bot["displayName"]))
          |> Map.put("managed_by", "comma_product")
          |> Map.put("managed_peer_id", trim(attrs["line_user_id"]))
          |> Map.put("runtime_mode", "webhook")
          |> Map.put("status", "connected")
          |> Map.put("last_error", "")
          |> Map.put("connected_at", now())
          |> Map.put("disabled_at", now())
        end
      )
    end
  end

  @doc "Comma lifecycle coordinator only; the binding must already be committed."
  def activate_managed_line_im_connect(tenant_id, group_id, connect_id) do
    with {:ok, rec} <- get_active_or_disabled_connect(group_id, connect_id),
         true <- rec["managed_by"] == "comma_product" and rec["provider"] == "line" do
      set_im_connect_disabled(tenant_id, group_id, connect_id, false)
    else
      false -> {:error, :not_found}
      other -> other
    end
  end

  defp validate_line_credentials(token) do
    case SalixIM.Provider.Line.bot_info(trim(token)) do
      {:ok, %{"userId" => user_id} = bot} when is_binary(user_id) and user_id != "" ->
        {:ok, bot}

      {:ok, _body} ->
        {:error, {:bad_request, "LINE did not return the bot for this channel access token"}}

      {:error, reason} ->
        {:error,
         {:bad_request,
          "LINE credential check failed: " <> SalixIM.Provider.Line.error_text(reason)}}
    end
  end

  # Best effort: a bot connects whether or not QQ takes its menu, and the
  # outcome is kept for the page that shows the connect.
  defp sync_qq_command_panels(
         {:ok, %{"connect_id" => connect_id, "group_id" => group_id}} = saved,
         attrs
       ) do
    key = Keys.ctl_im_connect(group_id, connect_id)

    with {:ok, rec} <- CasRecord.get(key),
         synced =
           SalixIM.Provider.QQ.Menu.sync(Map.put(rec, "app_secret", trim(attrs["app_secret"]))),
         {:ok, rec} <- update_existing(key, &Map.put(&1, "command_menu_sync", synced)) do
      {:ok, im_connect_public(rec)}
    else
      _unavailable -> saved
    end
  end

  defp sync_qq_command_panels(other, _attrs), do: other

  defp qq_command_menu(items) do
    case SalixIM.Provider.QQ.Menu.validate(items) do
      {:ok, shortcuts} -> {:ok, shortcuts}
      {:error, message} -> {:error, {:bad_request, message}}
    end
  end

  defp put_qq_connect_fields(rec, attrs, bot) do
    app_id = trim(attrs["app_id"])

    rec
    |> Map.put("app_id", app_id)
    |> Map.put("app_secret", trim(attrs["app_secret"]))
    |> Map.put("bot_user_id", trim(bot["id"]))
    |> Map.put("bot_username", trim(bot["username"]))
    |> Map.put("runtime_mode", "webhook")
    |> Map.put(
      "webhook_url",
      public_base_url() <> "/v1/im/qq/events?app_id=" <> URI.encode_www_form(app_id)
    )
    |> Map.put("status", "connected")
    |> Map.put("last_error", "")
    |> Map.put("connected_at", now())
  end

  @doc """
  Connects one Lark app's bot to a Group. The App ID, the App Secret and the
  values that verify a callback (Verification Token, Encrypt Key) belong to
  the connect. Lark delivers events to `webhook_url`, which the app's owner
  saves as the request URL of the app's event subscription.

  With `"events" => "socket"` the events come through the app's long
  connection (`SalixIM.LarkSocket`) instead: an app made by a scan
  (`SalixIM.Provider.Lark.Registration`) has no request URL. Such a connect
  needs no Verification Token or Encrypt Key and has no `webhook_url`.
  `"owner_only" => true` makes it one person's bot (Comma): only
  `"owner_open_id"`'s messages reach the Router, and nobody's when it is
  missing. A shared bot (no `owner_only`) takes everyone the app hears.
  """
  def create_lark_im_connect(tenant_id, group_id, attrs) when is_map(attrs) do
    app_id = trim(attrs["app_id"])

    with :ok <- validate_lark_attrs(attrs),
         {:ok, bot} <- validate_lark_credentials(attrs),
         :ok <- ProviderIdentity.ensure_available("lark", app_id) do
      tenant_key = nonblank(attrs["tenant_key"], fetch_lark_tenant_key(attrs))

      create_secret_connect(
        tenant_id,
        group_id,
        "lark",
        attrs,
        ["app_id", "app_secret"],
        &(&1
          |> put_lark_connect_fields(attrs, bot)
          |> put_optional_nonblank("tenant_key", tenant_key)
          |> Map.put("member_scope", Members.initial_scope(attrs))),
        identity: {"lark", app_id}
      )
      |> sync_directory()
    end
  end

  @doc """
  Begins making a Lark app by a scan (`SalixIM.Provider.Lark.Registration`):
  the link a person opens in Lark and the device code to finish it with.
  With `app_id:` the scan updates that app to the scopes a connect needs now
  instead of making one.
  """
  def begin_lark_registration(name, opts \\ []),
    do: SalixIM.Provider.Lark.Registration.begin("lark", nonblank(name, "Comma"), opts)

  @doc """
  Asks once whether the scan made the app
  (`SalixIM.Provider.Lark.Registration.poll/2`). A Feishu account's app is
  refused: Lark's hosts answer its credentials, but its socket only opens on
  Feishu's.
  """
  def poll_lark_registration(domain, device_code) do
    case SalixIM.Provider.Lark.Registration.poll(domain, device_code) do
      {:ok, %{brand: "feishu"}} -> {:error, "This is a Feishu account. Connect it to Feishu."}
      other -> other
    end
  end

  @doc """
  Asks once whether the scan made the app, and connects the app's bot to the
  Group when it did. The connect gets its events through the long connection.
  With `owner: true` the person who made the app is the one person whose
  messages reach the Router (a person's own bot in Comma).

  Returns `{:ok, connect}`, `{:pending, domain}` or `{:slow_down, domain}`
  (ask again on `domain`), or `{:error, reason}`. Asked again after it
  connected, it answers the same connect.
  """
  def finish_lark_registration(tenant_id, group_id, domain, device_code, opts \\ []) do
    owner? = Keyword.get(opts, :owner, false)

    case poll_lark_registration(domain, device_code) do
      # An owner's bot without its owner would answer everyone of the tenant.
      {:ok, %{open_id: nil}} when owner? ->
        {:error, "Lark did not say who made the app"}

      {:ok, app} ->
        with {:ok, nil} <- scanned_connect(group_id, "lark", app.app_id),
             {:error, _reason} = error <-
               create_lark_im_connect(tenant_id, group_id, %{
                 "app_id" => app.app_id,
                 "app_secret" => app.app_secret,
                 "events" => "socket",
                 "owner_only" => owner?,
                 "owner_open_id" => if(owner?, do: app.open_id, else: ""),
                 "member_scope" => Keyword.get(opts, :member_scope)
               }),
             {:ok, nil} <- scanned_connect(group_id, "lark", app.app_id) do
          error
        end
        |> refresh_scanned(app)

      other ->
        other
    end
  end

  # A scan of an app the Group already has updated the app (`begin/3` with
  # its `app_id`): it has the scopes asked for now, and its secret.
  defp refresh_scanned({:ok, %{"events" => "socket", "missing_scopes" => [_ | _]} = connect}, app) do
    update_existing(Keys.ctl_im_connect(connect["group_id"], connect["connect_id"]), fn rec ->
      rec
      |> Map.delete("missing_scopes")
      |> then(
        &if(trim(&1["app_secret"]) != "", do: Map.put(&1, "app_secret", app.app_secret), else: &1)
      )
      |> Map.put("updated_at", now())
    end)
    |> public_result()
    |> sync_directory()
  end

  defp refresh_scanned(result, _app), do: result

  # The connect a scan's app already has in the Group: a later step of the
  # first attempt can fail, the same device code answers the same app, and
  # two asks can overlap, so a refused connect looks again before it fails.
  defp scanned_connect(group_id, provider, app_id) do
    with {:ok, connects} <- list_group_im_connects(group_id, provider) do
      case Enum.find(connects, &(&1["app_id"] == app_id)) do
        nil -> {:ok, nil}
        connect -> {:ok, connect}
      end
    end
  end

  def update_lark_im_connect(tenant_id, group_id, connect_id, attrs)
      when is_map(attrs) and not is_map_key(attrs, "app_id") and
             not is_map_key(attrs, "app_secret") and
             (is_map_key(attrs, "trusted_internal_chat_ids") or
                is_map_key(attrs, "trusted_external_user_ids")) do
    with {:ok, current} <- get_active_or_disabled_connect(group_id, connect_id),
         true <- current["tenant_id"] == tenant_id and current["provider"] == "lark",
         {:ok, exemptions} <- validate_audience_exemptions(attrs) do
      update_existing(Keys.ctl_im_connect(group_id, connect_id), fn rec ->
        rec
        |> put_audience_exemptions(exemptions)
        |> Map.put("updated_at", now())
      end)
      |> public_result()
    else
      false -> {:error, :not_found}
      other -> other
    end
  end

  def update_lark_im_connect(tenant_id, group_id, connect_id, attrs) when is_map(attrs) do
    app_id = trim(attrs["app_id"])

    with {:ok, current} <- get_active_or_disabled_connect(group_id, connect_id),
         true <- current["tenant_id"] == tenant_id and current["provider"] == "lark",
         {:ok, exemptions} <- validate_audience_exemptions(attrs),
         :ok <- validate_lark_attrs(attrs),
         {:ok, bot} <- validate_lark_credentials(attrs),
         :ok <- ProviderIdentity.ensure_available("lark", app_id, connect_id) do
      same_app? = trim(current["app_id"]) == app_id

      tenant_key =
        nonblank(
          attrs["tenant_key"],
          nonblank(
            fetch_lark_tenant_key(attrs),
            if(same_app?, do: trim(current["tenant_key"]), else: "")
          )
        )

      ProviderIdentity.update(
        "lark",
        tenant_id,
        group_id,
        connect_id,
        current["app_id"],
        app_id,
        fn ->
          update_secret_connect(
            tenant_id,
            group_id,
            connect_id,
            "lark",
            attrs,
            ["app_id", "app_secret"],
            fn rec ->
              rec
              |> put_lark_connect_fields(attrs, bot)
              |> put_optional_nonblank("tenant_key", tenant_key)
              |> put_audience_exemptions(exemptions)
            end
          )
        end
      )
      |> sync_directory()
    else
      false -> {:error, :not_found}
      other -> other
    end
  end

  # A callback is accepted only against one of these two values
  # (`SalixIM.LarkInbound`), so a webhook connect without both could receive
  # nothing. A socket connect is proven by the long connection itself.
  defp validate_lark_attrs(attrs) do
    with :ok <- validate_required_attrs(attrs, ["app_id", "app_secret"]),
         :ok <- validate_lark_choice(attrs, "events", ["webhook", "socket"]),
         :ok <- validate_lark_owner(attrs) do
      if lark_events(attrs) == "webhook" and trim(attrs["verification_token"]) == "" and
           trim(attrs["encrypt_key"]) == "",
         do: {:error, {:bad_request, "verification_token or encrypt_key is required"}},
         else: :ok
    end
  end

  defp validate_lark_owner(%{"owner_only" => true} = attrs) do
    if trim(attrs["owner_open_id"]) == "",
      do: {:error, {:bad_request, "owner_open_id is required for an owner's bot"}},
      else: :ok
  end

  defp validate_lark_owner(_attrs), do: :ok

  defp validate_lark_choice(attrs, key, allowed) do
    case trim(attrs[key]) do
      "" -> :ok
      value -> if value in allowed, do: :ok, else: {:error, {:bad_request, "invalid #{key}"}}
    end
  end

  @doc "How a Lark connect gets its events: `\"webhook\"` or `\"socket\"`."
  def lark_events(rec) do
    case trim(rec["events"]) do
      "socket" -> "socket"
      _ -> "webhook"
    end
  end

  defp put_lark_connect_fields(rec, attrs, bot) do
    app_id = trim(attrs["app_id"])
    events = lark_events(attrs)

    webhook_url =
      if events == "webhook",
        do: public_base_url() <> "/v1/im/lark/events?app_id=" <> URI.encode_www_form(app_id),
        else: ""

    rec
    |> put_lark_suite_installation(app_id)
    |> Map.put("app_secret", trim(attrs["app_secret"]))
    |> Map.put("verification_token", trim(attrs["verification_token"]))
    |> Map.put("encrypt_key", trim(attrs["encrypt_key"]))
    |> Map.put("events", events)
    |> Map.put("owner_only", attrs["owner_only"] == true)
    |> Map.put("owner_open_id", trim(attrs["owner_open_id"]))
    |> Map.put("app_name", nonblank(bot["app_name"], "Comma"))
    |> Map.put("bot_open_id", trim(bot["open_id"]))
    |> Map.put("webhook_url", webhook_url)
    |> Map.put("status", "connected")
    |> Map.put("last_error", "")
    |> Map.put("connected_at", now())
    |> Map.delete("missing_scopes")
  end

  # An app replacement starts a new coverage installation. Credential changes
  # for the same app keep its membership evidence.
  defp put_lark_suite_installation(rec, app_id) do
    if rec["app_id"] == app_id do
      rec
    else
      rec
      |> Map.put("app_id", app_id)
      |> Map.put("connect_generation", ULID.generate(rec["connect_generation"]))
      |> Map.delete("tenant_key")
    end
  end

  # The bot's own identity proves the credentials and gives the open_id a
  # group mention names the bot by.
  defp validate_lark_credentials(attrs) do
    case SalixIM.Provider.Lark.API.get(
           %{
             "app_id" => trim(attrs["app_id"]),
             "app_secret" => trim(attrs["app_secret"])
           },
           "/bot/v3/info"
         ) do
      {:ok, %{"bot" => %{"open_id" => open_id} = bot}}
      when is_binary(open_id) and open_id != "" ->
        {:ok, bot}

      {:ok, _body} ->
        {:error,
         {:bad_request,
          "Lark app has no bot; enable the Bot capability in the Lark Developer Console and publish the app"}}

      {:error, reason} ->
        {:error, {:bad_request, "Lark credential check failed: " <> to_string(reason)}}
    end
  end

  defp validate_qq_credentials(app_id, app_secret) do
    case SalixIM.Provider.QQ.API.bot_profile(%{
           "app_id" => app_id,
           "app_secret" => trim(app_secret)
         }) do
      {:ok, %{"id" => _id} = bot} ->
        {:ok, bot}

      {:ok, _body} ->
        {:error, {:bad_request, "QQ bot profile is not available for this AppID"}}

      {:error, reason} ->
        {:error,
         {:bad_request,
          "QQ credential check failed: " <> SalixIM.Provider.QQ.API.error_text(reason)}}
    end
  end

  @doc """
  Connects one WeCom (企业微信) AI bot in API mode with the long connection
  to a Group. The bot's Bot ID (`app_id`) and Secret (`app_secret`) belong to
  the connect. WeCom has no callback address for such a bot: the bot's
  messages come through the socket `SalixIM.WeComSocketRuntime` holds, which
  the connect's index entry (`list_wecom_connects/0`) makes it open.

  The credentials are checked by subscribing once. WeCom keeps one socket
  per bot, so the check takes the bot from any program that holds it; this
  connect's own socket takes it back shortly after.
  """
  def create_wecom_im_connect(tenant_id, group_id, attrs) when is_map(attrs) do
    bot_id = trim(attrs["app_id"])

    with :ok <- validate_required_attrs(attrs, ["app_id", "app_secret"]),
         :ok <- validate_wecom_credentials(bot_id, attrs["app_secret"]),
         :ok <- ProviderIdentity.ensure_available("wecom", bot_id) do
      create_secret_connect(
        tenant_id,
        group_id,
        "wecom",
        attrs,
        ["app_id", "app_secret"],
        &put_wecom_connect_fields(&1, attrs),
        identity: {"wecom", bot_id},
        index: &index_wecom_connect/1
      )
    end
  end

  def update_wecom_im_connect(tenant_id, group_id, connect_id, attrs) when is_map(attrs) do
    bot_id = trim(attrs["app_id"])

    with {:ok, current} <- get_active_or_disabled_connect(group_id, connect_id),
         true <- current["tenant_id"] == tenant_id and current["provider"] == "wecom",
         :ok <- validate_required_attrs(attrs, ["app_id", "app_secret"]),
         :ok <- validate_wecom_credentials(bot_id, attrs["app_secret"]),
         :ok <- ProviderIdentity.ensure_available("wecom", bot_id, connect_id),
         :ok <- index_wecom_connect(current) do
      ProviderIdentity.update(
        "wecom",
        tenant_id,
        group_id,
        connect_id,
        current["app_id"],
        bot_id,
        fn ->
          update_secret_connect(
            tenant_id,
            group_id,
            connect_id,
            "wecom",
            attrs,
            ["app_id", "app_secret"],
            &put_wecom_connect_fields(&1, attrs)
          )
        end
      )
    else
      false -> {:error, :not_found}
      other -> other
    end
  end

  defp put_wecom_connect_fields(rec, attrs) do
    rec
    |> Map.put("app_id", trim(attrs["app_id"]))
    |> Map.put("app_secret", trim(attrs["app_secret"]))
    |> Map.put("runtime_mode", "socket")
    |> Map.put("status", "connected")
    |> Map.put("last_error", "")
    |> Map.put("connected_at", now())
  end

  defp validate_wecom_credentials(bot_id, secret) do
    case SalixIM.Provider.WeCom.check_credentials(bot_id, trim(secret)) do
      :ok ->
        :ok

      {:error, {:wecom, _code, _message}} ->
        {:error, {:bad_request, "WeCom refused this Bot ID and Secret"}}

      {:error, reason} ->
        {:error,
         {:bad_request,
          "WeCom credential check failed: " <> SalixIM.Provider.WeCom.error_text(reason)}}
    end
  end

  @doc """
  The WeCom connects whose long connections `SalixIM.WeComSocketRuntime`
  holds, read through their index (`index_wecom_connect/1`), so the cost is
  that of the WeCom connects alone. An entry whose connect is deleted is
  removed. An entry whose connect is not there yet is removed only after
  `@socket_index_grace_ms`: the entry is written before the connect.
  """
  def list_wecom_connects do
    with {:ok, objects} <- list_s3_objects_paginated(Keys.ctl_im_wecom_connects_prefix()) do
      {:ok,
       objects
       |> Enum.flat_map(&indexed_wecom_connect/1)
       |> Enum.reject(& &1["disabled_at"])
       |> Enum.filter(&tool_visible_connect?/1)
       |> Enum.sort_by(&{&1["created_at"] || 0, &1["connect_id"] || ""})}
    end
  end

  defp indexed_wecom_connect(%{key: key}) do
    with {:ok, %{"group_id" => group_id, "connect_id" => connect_id}} <- CasRecord.get(key),
         {:ok, rec} <- CasRecord.get(Keys.ctl_im_connect(group_id, connect_id)) do
      if rec["provider"] == "wecom" and is_nil(rec["deleted_at"]) do
        [rec]
      else
        _ = S3.delete(key)
        []
      end
    else
      {:error, :not_found} ->
        with {:ok, entry} <- CasRecord.get(key),
             true <- now() - num(entry["created_at"]) > @socket_index_grace_ms do
          _ = S3.delete(key)
        end

        []

      _unreadable ->
        []
    end
  end

  defp index_wecom_connect(rec) do
    connect_id = trim(rec["connect_id"])

    case CasRecord.ensure(Keys.ctl_im_wecom_connect(connect_id), fn ->
           %{
             "group_id" => trim(rec["group_id"]),
             "connect_id" => connect_id,
             "created_at" => now()
           }
         end) do
      {:ok, _entry} -> :ok
      other -> other
    end
  end

  # ---- voice (SalixIM.VoiceConnects owns the voice connect contract) ----

  defdelegate ensure_voice_im_connect(tenant_id, group_id), to: SalixIM.VoiceConnects
  defdelegate get_voice_im_connect(tenant_id, group_id), to: SalixIM.VoiceConnects

  defdelegate check_voice_number_available(tenant_id, group_id, carrier, line, e164),
    to: SalixIM.VoiceConnects

  defdelegate confirm_voice_number(tenant_id, group_id, carrier, line, e164),
    to: SalixIM.VoiceConnects

  defdelegate remove_voice_number(tenant_id, group_id, e164, opts \\ []),
    to: SalixIM.VoiceConnects

  defdelegate set_voice_number_pin(tenant_id, group_id, e164, pin), to: SalixIM.VoiceConnects

  defdelegate verify_voice_pin(group_id, connect_id, carrier, line, e164, pin, opts \\ []),
    to: SalixIM.VoiceConnects

  defdelegate find_voice_connect(carrier, line, e164), to: SalixIM.VoiceConnects

  defdelegate update_voice_preferences(tenant_id, group_id, changes), to: SalixIM.VoiceConnects
  defdelegate voice_preferences(group_id, connect_id), to: SalixIM.VoiceConnects

  defdelegate dispatch_quick_cua_task(group_id, router_agent_id, attrs),
    to: SalixIM.QuickCuaTask,
    as: :dispatch

  defdelegate append_quick_cua_turn(group_id, task_id, router_id, attrs),
    to: SalixIM.QuickCuaTask,
    as: :append_turn

  defdelegate close_quick_cua_task(group_id, task_id), to: SalixIM.QuickCuaTask, as: :close

  defdelegate cancel_quick_cua_task(group_id, conversation_id),
    to: SalixIM.QuickCuaTask,
    as: :cancel

  # ---- signal (SalixIM.SignalConnects owns the Signal connect contract) ----

  defdelegate ensure_signal_im_connect(tenant_id, group_id), to: SalixIM.SignalConnects
  defdelegate get_signal_im_connect(tenant_id, group_id), to: SalixIM.SignalConnects
  defdelegate find_signal_connect(account_id, peer), to: SalixIM.SignalConnects

  def disable_im_connect(tenant_id, group_id, connect_id, opts \\ []),
    do: set_im_connect_disabled(tenant_id, group_id, connect_id, true, opts)

  def enable_im_connect(tenant_id, group_id, connect_id, opts \\ []) do
    with :ok <- reject_managed_telegram_mutation(group_id, connect_id) do
      set_im_connect_disabled(tenant_id, group_id, connect_id, false, opts)
    end
  end

  @doc """
  Idempotently completes a pending PG channel-knowledge resync and conditional
  S3 CAS unlock for a group-triage connect. Safe to retry after PG outages or
  lost S3 unlock receipts.
  """
  @spec complete_connect_knowledge_resync(String.t(), String.t(), String.t(), keyword()) ::
          :ok | {:error, term()}
  def complete_connect_knowledge_resync(tenant_id, group_id, connect_id, opts \\ []) do
    active_epoch_opt = Keyword.get(opts, :exclude_batch_for_active_epoch)

    bound_active_epoch? =
      match?(
        {observed_epoch, batch_id}
        when is_integer(observed_epoch) and observed_epoch > 0 and is_binary(batch_id),
        active_epoch_opt
      )

    with {:ok, _group} <- GroupDirectory.get_group(group_id, tenant_id),
         {:ok, rec} <- get_active_or_disabled_connect(group_id, connect_id),
         true <- rec["tenant_id"] == tenant_id do
      provider = rec["provider"]
      epoch = rec["knowledge_resync_epoch"]

      case active_epoch_opt do
        {observed_epoch, batch_id}
        when is_integer(observed_epoch) and observed_epoch > 0 and is_binary(batch_id) ->
          cond do
            not is_nil(rec["disabled_at"]) or not is_nil(rec["deleted_at"]) or
                epoch != observed_epoch ->
              {:error, :connect_changed}

            provider in SalixIM.GroupTriage.Adapter.providers() and
                rec["knowledge_resync_pending"] == true ->
              resync_opts =
                opts
                |> Keyword.delete(:exclude_batch_for_active_epoch)
                |> Keyword.put(:exclude_batch_id, batch_id)

              run_connect_knowledge_resync(
                tenant_id,
                group_id,
                provider,
                connect_id,
                epoch,
                false,
                resync_opts
              )

            true ->
              :ok
          end

        _none ->
          if provider in SalixIM.GroupTriage.Adapter.providers() and
               rec["knowledge_resync_pending"] == true and is_integer(epoch) and epoch > 0 do
            run_connect_knowledge_resync(
              tenant_id,
              group_id,
              provider,
              connect_id,
              epoch,
              not is_nil(rec["disabled_at"]),
              Keyword.delete(opts, :exclude_batch_id)
            )
          else
            :ok
          end
      end
    else
      false ->
        if bound_active_epoch?, do: {:error, :connect_changed}, else: {:error, :not_found}

      {:error, :not_found} ->
        if bound_active_epoch?, do: {:error, :connect_changed}, else: {:error, :not_found}

      other ->
        other
    end
  end

  defp reject_managed_telegram_mutation(group_id, connect_id) do
    case get_active_or_disabled_connect(group_id, connect_id) do
      {:ok, %{"managed_by" => "comma_product", "provider" => "wechat"}} ->
        {:error, {:bad_request, "Manage this WeChat connection in Comma Settings"}}

      {:ok, %{"managed_by" => "comma_product", "provider" => "imessage"}} ->
        {:error, {:bad_request, "Manage this iMessage connection in Comma Settings"}}

      {:ok, %{"managed_by" => "comma_product", "provider" => "telegram"}} ->
        {:error, {:bad_request, "Manage this Telegram connection in Comma Settings"}}

      {:ok, %{"managed_by" => "comma_product", "provider" => "line"}} ->
        {:error, {:bad_request, "Manage this LINE connection in Comma Settings"}}

      {:ok, _connect} ->
        :ok

      other ->
        other
    end
  end

  def delete_im_connect(tenant_id, group_id, connect_id) do
    with {:ok, _group} <- GroupDirectory.get_group(group_id, tenant_id),
         {:ok, rec} <- CasRecord.get(Keys.ctl_im_connect(group_id, connect_id)),
         true <- rec["tenant_id"] == tenant_id do
      retire_connect(rec)
    else
      false -> {:error, :not_found}
      other -> other
    end
  end

  @doc """
  Retire a group's provider routes, including disabled routes and orphaned
  records whose group has already been removed. Internal lifecycle operation:
  the caller must supply the owning tenant and its canonical group ID.
  """
  def delete_group_im_connects(tenant_id, group_id) do
    if Ids.valid_group_id_for_tenant?(group_id, tenant_id) do
      prefix = Keys.ctl_im_connects_prefix(group_id)

      with {:ok, %{objects: objects, next: nil}}
           when length(objects) <= @connect_scan_max_records <-
             S3.list(prefix, max_keys: @connect_scan_max_records),
           {:ok, records} <- owned_connect_records(objects, tenant_id, group_id) do
        Enum.reduce_while(records, :ok, fn rec, :ok ->
          case retire_connect(rec) do
            :ok -> {:cont, :ok}
            error -> {:halt, error}
          end
        end)
      else
        {:ok, %{next: _}} -> {:error, :connect_scan_limit_exceeded}
        {:error, _} = error -> error
      end
    else
      {:error, :not_found}
    end
  end

  defp owned_connect_records(objects, tenant_id, group_id) do
    Enum.reduce_while(objects, {:ok, []}, fn %{key: key}, {:ok, records} ->
      case CasRecord.get(key) do
        {:ok, rec} ->
          if owned_connect?(rec, key, tenant_id, group_id) do
            {:cont, {:ok, [rec | records]}}
          else
            {:halt, {:error, :invalid_connect_record}}
          end

        error ->
          {:halt, error}
      end
    end)
  end

  defp owned_connect?(rec, key, tenant_id, group_id) do
    is_binary(rec["connect_id"]) and rec["connect_id"] != "" and
      rec["tenant_id"] == tenant_id and rec["group_id"] == group_id and
      key == Keys.ctl_im_connect(group_id, rec["connect_id"])
  end

  defp retire_connect(rec) do
    key = Keys.ctl_im_connect(rec["group_id"], rec["connect_id"])

    maybe_with_slack_authority_write(rec, fn ->
      update_existing(key, fn current ->
        cond do
          not owned_connect?(current, key, rec["tenant_id"], rec["group_id"]) ->
            {:error, :invalid_connect_record}

          not is_nil(current["deleted_at"]) ->
            {:unchanged, current}

          true ->
            current
            |> establish_or_rotate_slack_triage_generation()
            |> Map.put("deleted_at", now())
            |> Map.put("updated_at", now())
        end
      end)
      |> case do
        # Retry release even after the tombstone landed: a failed release must
        # not strand the provider reservation permanently.
        {:ok, deleted} ->
          drop_directory_copy(deleted)

          if deleted["provider"] == "slack",
            do: delete_slack_oauth_state_index(deleted["oauth_state"])

          # Both run on every retry; neither waits for the other.
          identity = ProviderIdentity.release(deleted)
          triage = retire_group_triage(deleted)
          if identity == :ok, do: triage, else: identity

        error ->
          error
      end
    end)
  end

  @doc """
  Releases the chats a removed connect of `tenant_id` still watches in group
  triage (`SalixIM.GroupTriage`): `:released` when the connect of `group_id`
  is deleted or gone, `:held` while it exists. For a chat whose holder was
  removed before its retirement released it.
  """
  @spec release_retired_triage(String.t(), String.t(), String.t(), String.t()) ::
          :released | :held | {:error, term()}
  def release_retired_triage(tenant_id, provider, group_id, connect_id)
      when is_binary(group_id) and is_binary(connect_id) do
    case CasRecord.get(Keys.ctl_im_connect(group_id, connect_id)) do
      {:ok,
       %{"deleted_at" => deleted_at, "tenant_id" => ^tenant_id, "provider" => ^provider} =
           rec}
      when not is_nil(deleted_at) ->
        released(retire_group_triage(rec))

      {:ok, _connect} ->
        :held

      {:error, :not_found} ->
        released(
          retire_group_triage(%{
            "tenant_id" => tenant_id,
            "provider" => provider,
            "group_id" => group_id,
            "connect_id" => connect_id
          })
        )

      {:error, _reason} = error ->
        error
    end
  end

  def release_retired_triage(_tenant_id, _provider, _group_id, _connect_id), do: :held

  defp released(:ok), do: :released
  defp released({:error, _reason} = error), do: error

  # A removed connect no longer watches its chats (`SalixIM.GroupTriage`), so
  # another connect of the tenant can watch them. A failure fails the
  # retirement, and the caller's retry runs it again.
  defp retire_group_triage(%{"provider" => provider} = connect) do
    if provider in SalixIM.GroupTriage.Adapter.providers(),
      do:
        SalixIM.GroupTriage.store(provider).retire_source(
          connect["tenant_id"],
          provider,
          connect["connect_id"],
          group_id: connect["group_id"]
        ),
      else: :ok
  end

  defp drop_directory_copy(%{"provider" => "feishu", "connect_id" => connect_id}),
    do: SalixIM.Provider.Feishu.DirectorySnapshot.delete(connect_id)

  defp drop_directory_copy(%{"provider" => "lark", "connect_id" => connect_id}),
    do: SalixIM.Provider.Lark.DirectorySnapshot.delete(connect_id)

  defp drop_directory_copy(_connect), do: :ok

  def find_slack_im_connect_by_oauth_state(state) do
    case non_blank_binary(state) do
      nil ->
        {:error, :not_found}

      state ->
        index_key = Keys.ctl_im_slack_oauth_state(state)

        case CasRecord.get(index_key, :invalid_connect_index) do
          {:ok, %{"group_id" => group_id, "connect_id" => connect_id}}
          when is_binary(group_id) and group_id != "" and is_binary(connect_id) and
                 connect_id != "" ->
            connect_key = Keys.ctl_im_connect(group_id, connect_id)

            case CasRecord.get(connect_key, :invalid_connect_record) do
              {:ok, rec} ->
                if rec["provider"] == "slack" and rec["oauth_state"] == state and
                     is_nil(rec["deleted_at"]) and rec["group_id"] == group_id and
                     rec["connect_id"] == connect_id do
                  {:ok, rec}
                else
                  _ = S3.delete(index_key)
                  {:error, :not_found}
                end

              {:error, :not_found} ->
                _ = S3.delete(index_key)
                {:error, :not_found}

              {:error, reason} ->
                {:error, {:connect_record_unavailable, connect_key, reason}}
            end

          {:ok, _malformed} ->
            {:error, {:connect_record_unavailable, index_key, :invalid_connect_index}}

          {:error, :not_found} ->
            {:error, :not_found}

          {:error, reason} ->
            {:error, {:connect_record_unavailable, index_key, reason}}
        end
    end
  end

  defp index_slack_oauth_state(group_id, connect_id, state)
       when is_binary(group_id) and is_binary(connect_id) and is_binary(state) do
    state = String.trim(state)
    group_id = String.trim(group_id)
    connect_id = String.trim(connect_id)

    cond do
      state == "" ->
        :ok

      group_id == "" or connect_id == "" ->
        {:error, :invalid_connect_record}

      true ->
        case CasRecord.ensure(Keys.ctl_im_slack_oauth_state(state), fn ->
               %{
                 "group_id" => group_id,
                 "connect_id" => connect_id,
                 "created_at" => now()
               }
             end) do
          {:ok, %{"group_id" => ^group_id, "connect_id" => ^connect_id}} -> :ok
          {:ok, _other} -> {:error, :connect_index_conflict}
          other -> other
        end
    end
  end

  defp index_slack_oauth_state(_group_id, _connect_id, nil), do: :ok

  defp index_slack_oauth_state(_group_id, _connect_id, _state),
    do: {:error, :invalid_connect_record}

  defp delete_slack_oauth_state_index(state) do
    case non_blank_binary(state) do
      nil ->
        :ok

      trimmed ->
        _ = S3.delete(Keys.ctl_im_slack_oauth_state(trimmed))
        :ok
    end
  end

  defp non_blank_binary(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp non_blank_binary(_value), do: nil

  def complete_slack_im_connect_oauth(connect, oauth) do
    key = Keys.ctl_im_connect(connect["group_id"], connect["connect_id"])
    expected_state = non_blank_binary(connect["oauth_state"])
    now = now()

    update_existing(key, fn current ->
      if expected_state != nil and current["oauth_state"] != expected_state do
        {:error, :stale_oauth_state}
      else
        case prepare_slack_triage_oauth_completion(current, oauth) do
          {:error, _reason} = error ->
            error

          rec ->
            rec
            |> Map.put("bot_token", oauth["bot_token"])
            |> Map.put("bot_id", oauth["bot_id"])
            |> Map.put("bot_user_id", oauth["bot_user_id"])
            |> Map.put("bot_username", oauth["bot_username"])
            |> Map.put("workspace_id", oauth["workspace_id"])
            |> Map.put("workspace_name", oauth["workspace_name"])
            |> put_optional_slack_workspace_url(oauth["workspace_url"])
            |> Map.put("enterprise_id", oauth["enterprise_id"])
            |> Map.put("owner_user_id", oauth["owner_user_id"])
            # `oauth_completed_at` is a Triage-authority member and every captured
            # pin compares the authority map byte-exactly, so a completion that
            # moves the timestamp — including a plain re-completion of the SAME
            # Slack identity — must retire those pins under a fresh generation.
            # Fencing it here is what makes the reply-settlement model's premise
            # true: every connect-owned change that retires a pinnable authority
            # carries a generation rotation, so no captured pin can survive a
            # change it cannot see.
            |> Map.put("oauth_completed_at", now)
            |> Map.put("updated_at", now)
            |> fence_slack_triage_authority_change(current)
            |> put_slack_scope_snapshot(oauth)
        end
      end
    end)
    |> public_result()
  end

  @welcome_in_flight_lease_ms 120_000
  @welcome_max_attempts 3
  @join_suppression_max_entries 64

  @doc """
  Atomically claims a persistent welcome-DM delivery state slot on the Slack
  connect record for `receipt_key`, issuing a unique `claim_id` fenced by
  `expected_generation`.

  State transitions:
    * absent / retryable `failed_definite` (attempts < #{@welcome_max_attempts}) -> `{:ok, {:send, entry}}`
    * `ambiguous` or expired `in_flight` -> `{:ok, {:reconcile, entry}}`
    * `sent` -> `{:error, :already_sent}`
    * active `in_flight` within lease -> `{:error, :in_flight}`
    * `failed_definite` at max attempts -> `{:error, :max_attempts_reached}`
    * mismatched `connect_generation` -> `{:error, :stale_connect_generation}`
  """
  def claim_slack_onboarding_welcome_receipt(
        group_id,
        connect_id,
        expected_generation,
        receipt_key,
        operation_ref,
        opts \\ []
      )
      when is_binary(group_id) and is_binary(connect_id) and is_binary(expected_generation) and
             is_binary(receipt_key) and is_binary(operation_ref) and is_list(opts) do
    key = Keys.ctl_im_connect(group_id, connect_id)
    lease_ms = Keyword.get(opts, :lease_ms, @welcome_in_flight_lease_ms)
    max_attempts = Keyword.get(opts, :max_attempts, @welcome_max_attempts)
    oldest_ts = Keyword.get(opts, :oldest_ts)
    claim_id = ULID.generate()
    now = Keyword.get(opts, :now_ms, now())

    case CasRecord.update(key, fn
           nil ->
             {:error, :not_found}

           %{"provider" => "slack"} = current ->
             if expected_generation != "" and current["connect_generation"] != expected_generation do
               {:error, :stale_connect_generation}
             else
               receipts =
                 if is_map(current["onboarding_welcome_receipts"]),
                   do: current["onboarding_welcome_receipts"],
                   else: %{}

               existing = Map.get(receipts, receipt_key)

               decide_welcome_claim(
                 current,
                 receipts,
                 existing,
                 receipt_key,
                 operation_ref,
                 expected_generation,
                 claim_id,
                 oldest_ts,
                 lease_ms,
                 max_attempts,
                 now
               )
             end

           _other ->
             {:error, :not_found}
         end) do
      {:ok, rec} ->
        entry = get_in(rec, ["onboarding_welcome_receipts", receipt_key]) || %{}
        mode = if entry["reconcile_required"] == true, do: :reconcile, else: :send
        {:ok, {mode, entry}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp decide_welcome_claim(
         current,
         receipts,
         existing,
         receipt_key,
         operation_ref,
         expected_generation,
         claim_id,
         oldest_ts,
         lease_ms,
         max_attempts,
         now
       ) do
    status = is_map(existing) && existing["status"]
    attempts = (is_map(existing) && is_integer(existing["attempts"]) && existing["attempts"]) || 0

    claimed_at =
      (is_map(existing) && is_integer(existing["claimed_at"]) && existing["claimed_at"]) || 0

    sending_at =
      (is_map(existing) && is_integer(existing["sending_at"]) && existing["sending_at"]) ||
        claimed_at

    lease_anchor = if status == "sending", do: sending_at, else: claimed_at

    next_retry_at =
      is_map(existing) && is_integer(existing["next_retry_at"]) && existing["next_retry_at"]

    cond do
      status == "sent" ->
        {:error, :already_sent}

      status in ["in_flight", "sending"] and now - lease_anchor < lease_ms ->
        {:error, :in_flight}

      status in ["failed_definite", "ambiguous"] and is_integer(next_retry_at) and
          next_retry_at > now ->
        {:error, {:retry_not_due, next_retry_at}}

      status == "failed_definite" and attempts >= max_attempts ->
        {:error, :max_attempts_reached}

      status in ["ambiguous", "in_flight", "sending"] ->
        # An expired `"sending"` receipt crossed the pre-POST fence and may have
        # already dispatched `chat.postMessage`: lock it to reconcile-only so a
        # subsequent empty history lookup stays `ambiguous` instead of resending.
        reconcile_only? = status == "sending" or existing["reconcile_only"] == true

        entry =
          existing
          |> Map.merge(%{
            "status" => "in_flight",
            "claim_id" => claim_id,
            "operation_ref" => existing["operation_ref"] || operation_ref,
            "generation" => expected_generation,
            "attempts" => attempts,
            "claimed_at" => now,
            "reconcile_required" => true,
            "reconcile_only" => reconcile_only?
          })

        current
        |> Map.put("onboarding_welcome_receipts", Map.put(receipts, receipt_key, entry))
        |> Map.put("updated_at", now)

      true ->
        entry = %{
          "status" => "in_flight",
          "claim_id" => claim_id,
          "operation_ref" => operation_ref,
          "generation" => expected_generation,
          "attempts" => attempts + 1,
          "claimed_at" => now,
          "oldest_ts" => (is_map(existing) && existing["oldest_ts"]) || oldest_ts,
          "reconcile_required" => false,
          "reconcile_only" => false
        }

        current
        |> Map.put("onboarding_welcome_receipts", Map.put(receipts, receipt_key, entry))
        |> Map.put("updated_at", now)
    end
  end

  @doc """
  Final pre-POST CAS fence: verifies `expected_generation`, `claim_id`,
  `status == "in_flight"`, and an unexpired lease before flipping the receipt to
  `"sending"`. Returns `{:error, :stale_claim}` if another worker took over or
  the lease expired, aborting before `chat.postMessage` is called.
  """
  def confirm_slack_onboarding_welcome_sending(
        group_id,
        connect_id,
        expected_generation,
        receipt_key,
        claim_id,
        opts \\ []
      )
      when is_binary(group_id) and is_binary(connect_id) and is_binary(expected_generation) and
             is_binary(receipt_key) and is_binary(claim_id) and is_list(opts) do
    key = Keys.ctl_im_connect(group_id, connect_id)
    lease_ms = Keyword.get(opts, :lease_ms, @welcome_in_flight_lease_ms)
    channel_id = non_blank_binary(Keyword.get(opts, :channel_id))
    now = Keyword.get(opts, :now_ms, now())

    case CasRecord.update(key, fn
           nil ->
             {:error, :not_found}

           %{"provider" => "slack"} = current ->
             receipts =
               if is_map(current["onboarding_welcome_receipts"]),
                 do: current["onboarding_welcome_receipts"],
                 else: %{}

             existing = Map.get(receipts, receipt_key)

             claimed_at =
               (is_map(existing) && is_integer(existing["claimed_at"]) && existing["claimed_at"]) ||
                 0

             cond do
               expected_generation != "" and current["connect_generation"] != expected_generation ->
                 {:error, :stale_claim}

               not is_map(existing) or existing["status"] != "in_flight" or
                   existing["claim_id"] != claim_id ->
                 {:error, :stale_claim}

               now - claimed_at >= lease_ms ->
                 {:error, :stale_claim}

               true ->
                 next_entry =
                   existing
                   |> Map.merge(%{
                     "status" => "sending",
                     "channel_id" => channel_id || existing["channel_id"],
                     "sending_at" => now,
                     "updated_at" => now
                   })

                 current
                 |> Map.put(
                   "onboarding_welcome_receipts",
                   Map.put(receipts, receipt_key, next_entry)
                 )
                 |> Map.put("updated_at", now)
             end

           _other ->
             {:error, :not_found}
         end) do
      {:ok, _rec} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Increments `attempts` before a post-reconciliation resend, fenced by
  `expected_generation`, `claim_id`, and `max_attempts`.
  """
  def reserve_slack_onboarding_welcome_retry_send(
        group_id,
        connect_id,
        expected_generation,
        receipt_key,
        claim_id,
        opts \\ []
      )
      when is_binary(group_id) and is_binary(connect_id) and is_binary(expected_generation) and
             is_binary(receipt_key) and is_binary(claim_id) and is_list(opts) do
    key = Keys.ctl_im_connect(group_id, connect_id)
    max_attempts = Keyword.get(opts, :max_attempts, @welcome_max_attempts)
    now = now()

    case CasRecord.update(key, fn
           nil ->
             {:error, :not_found}

           %{"provider" => "slack"} = current ->
             receipts =
               if is_map(current["onboarding_welcome_receipts"]),
                 do: current["onboarding_welcome_receipts"],
                 else: %{}

             existing = Map.get(receipts, receipt_key)

             attempts =
               (is_map(existing) && is_integer(existing["attempts"]) && existing["attempts"]) || 0

             cond do
               expected_generation != "" and current["connect_generation"] != expected_generation ->
                 {:error, :stale_claim}

               not is_map(existing) or existing["status"] != "in_flight" or
                   existing["claim_id"] != claim_id ->
                 {:error, :stale_claim}

               attempts >= max_attempts ->
                 {:error, :max_attempts_reached}

               true ->
                 next_entry =
                   existing
                   |> Map.merge(%{
                     "attempts" => attempts + 1,
                     "reconcile_required" => false,
                     "updated_at" => now
                   })

                 current
                 |> Map.put(
                   "onboarding_welcome_receipts",
                   Map.put(receipts, receipt_key, next_entry)
                 )
                 |> Map.put("updated_at", now)
             end

           _other ->
             {:error, :not_found}
         end) do
      {:ok, rec} ->
        {:ok, get_in(rec, ["onboarding_welcome_receipts", receipt_key]) || %{}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Settles a claimed welcome-DM receipt to `sent`, `ambiguous`, or `failed_definite`.

  Enforces `expected_generation`, matching `claim_id`, and `status in ["in_flight", "sending"]`;
  a `sent` receipt is never overwritten. Returns `{:error, :stale_claim}` if fenced.
  """
  def settle_slack_onboarding_welcome_receipt(
        group_id,
        connect_id,
        expected_generation,
        receipt_key,
        claim_id,
        settlement
      )
      when is_binary(group_id) and is_binary(connect_id) and is_binary(expected_generation) and
             is_binary(receipt_key) and is_binary(claim_id) do
    key = Keys.ctl_im_connect(group_id, connect_id)
    now = now()

    case CasRecord.update(key, fn
           nil ->
             {:error, :not_found}

           %{"provider" => "slack"} = current ->
             receipts =
               if is_map(current["onboarding_welcome_receipts"]),
                 do: current["onboarding_welcome_receipts"],
                 else: %{}

             existing = Map.get(receipts, receipt_key)

             cond do
               expected_generation != "" and current["connect_generation"] != expected_generation ->
                 {:error, :stale_claim}

               not is_map(existing) or existing["status"] == "sent" ->
                 {:error, :stale_claim}

               existing["status"] not in ["in_flight", "sending"] or
                   existing["claim_id"] != claim_id ->
                 {:error, :stale_claim}

               true ->
                 next_entry = apply_welcome_settlement(existing, settlement, now)

                 current
                 |> Map.put(
                   "onboarding_welcome_receipts",
                   Map.put(receipts, receipt_key, next_entry)
                 )
                 |> Map.put("updated_at", now)
             end

           _other ->
             {:error, :not_found}
         end) do
      {:ok, _rec} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp apply_welcome_settlement(base, {:sent, ts, channel_id}, now) do
    base
    |> Map.merge(%{
      "status" => "sent",
      "ts" => ts,
      "channel_id" => channel_id || base["channel_id"],
      "sent_at" => now,
      "reconcile_required" => false,
      "reconcile_only" => false,
      "next_retry_at" => nil
    })
  end

  defp apply_welcome_settlement(base, {:ambiguous, channel_id, reason, next_retry_at}, now) do
    base
    |> Map.merge(%{
      "status" => "ambiguous",
      "channel_id" => channel_id || base["channel_id"],
      "last_error" => reason,
      "reconcile_required" => true,
      "reconcile_only" => base["status"] == "sending" or base["reconcile_only"] == true,
      "next_retry_at" => next_retry_at,
      "updated_at" => now
    })
  end

  defp apply_welcome_settlement(base, {:failed_definite, reason, next_retry_at}, now) do
    base
    |> Map.merge(%{
      "status" => "failed_definite",
      "last_error" => reason,
      "reconcile_required" => false,
      "next_retry_at" => next_retry_at,
      "updated_at" => now
    })
  end

  @doc """
  Records a cross-replica short-lived batch-join greeting suppression marker on
  the Slack connect record under `channel_id => %{op_id => %{generation, expires_at}}`.
  Prunes expired entries and evicts oldest `op_id` entries beyond
  #{@join_suppression_max_entries} total without overwriting concurrent joins.
  """
  def put_slack_onboarding_join_suppression(
        group_id,
        connect_id,
        channel_id,
        generation,
        op_id,
        ttl_ms \\ 300_000
      )
      when is_binary(group_id) and is_binary(connect_id) and is_binary(channel_id) and
             is_binary(op_id) and is_integer(ttl_ms) and ttl_ms > 0 do
    key = Keys.ctl_im_connect(group_id, connect_id)
    now = now()

    case CasRecord.update(key, fn
           nil ->
             {:error, :not_found}

           %{"provider" => "slack"} = current ->
             suppressions =
               current["onboarding_join_suppressions"]
               |> prune_join_suppressions(now)
               |> put_channel_op_suppression(channel_id, op_id, %{
                 "generation" => generation,
                 "expires_at" => now + ttl_ms
               })
               |> bound_join_suppressions(@join_suppression_max_entries)

             current
             |> Map.put("onboarding_join_suppressions", suppressions)
             |> Map.put("updated_at", now)

           _other ->
             {:error, :not_found}
         end) do
      {:ok, _rec} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Conditionally removes only `op_id` under `channel_id`, preserving any sibling
  concurrent join operations for the same channel.
  """
  def delete_slack_onboarding_join_suppression(group_id, connect_id, channel_id, op_id)
      when is_binary(group_id) and is_binary(connect_id) and is_binary(channel_id) and
             is_binary(op_id) do
    key = Keys.ctl_im_connect(group_id, connect_id)
    now = now()

    case CasRecord.update(key, fn
           nil ->
             {:error, :not_found}

           %{"provider" => "slack"} = current ->
             suppressions =
               current["onboarding_join_suppressions"]
               |> prune_join_suppressions(now)
               |> delete_channel_op_suppression(channel_id, op_id)

             current
             |> Map.put("onboarding_join_suppressions", suppressions)
             |> Map.put("updated_at", now)

           _other ->
             {:error, :not_found}
         end) do
      {:ok, _rec} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Returns true when `channel_id` has at least one active cross-replica batch-join suppression on `connect`."
  def slack_onboarding_join_suppressed?(connect, channel_id)
      when is_map(connect) and is_binary(channel_id) do
    channel_id = String.trim(channel_id)
    now = now()
    current_gen = non_blank_binary(connect["connect_generation"])

    connect
    |> get_in(["onboarding_join_suppressions", channel_id])
    |> normalize_channel_ops()
    |> Enum.any?(fn {_op_id, entry} ->
      active_join_suppression_entry?(entry, now, current_gen)
    end)
  end

  def slack_onboarding_join_suppressed?(_connect, _channel_id), do: false

  @doc """
  Checks and single-use consumes one active batch-join suppression marker for
  `channel_id` on `connect`. Distinguishes `{:ok, :suppressed}`,
  `{:ok, :not_suppressed}`, and `{:error, reason}` (storage/CAS failure).
  """
  def consume_slack_onboarding_join_suppression(connect, channel_id)
      when is_map(connect) and is_binary(channel_id) do
    channel_id = String.trim(channel_id)
    group_id = non_blank_binary(connect["group_id"])
    connect_id = non_blank_binary(connect["connect_id"])

    cond do
      group_id == nil or connect_id == nil ->
        {:ok, :not_suppressed}

      not slack_onboarding_join_suppressed?(connect, channel_id) ->
        {:ok, :not_suppressed}

      true ->
        key = Keys.ctl_im_connect(group_id, connect_id)
        now = now()
        current_gen = non_blank_binary(connect["connect_generation"])

        case CasRecord.update(key, fn
               %{"provider" => "slack"} = current ->
                 suppressions =
                   prune_join_suppressions(current["onboarding_join_suppressions"], now)

                 ops = Map.get(suppressions, channel_id, %{})

                 matching_op_id =
                   ops
                   |> Enum.filter(fn {_id, entry} ->
                     active_join_suppression_entry?(entry, now, current_gen)
                   end)
                   |> Enum.min_by(fn {_id, entry} -> entry["expires_at"] || 0 end, fn -> nil end)
                   |> case do
                     {id, _entry} -> id
                     nil -> nil
                   end

                 if is_binary(matching_op_id) do
                   updated =
                     delete_channel_op_suppression(suppressions, channel_id, matching_op_id)

                   current
                   |> Map.put("onboarding_join_suppressions", updated)
                   |> Map.put("updated_at", now)
                 else
                   {:error, :not_suppressed}
                 end

               nil ->
                 {:error, :not_found}

               _other ->
                 {:error, :not_found}
             end) do
          {:ok, _rec} -> {:ok, :suppressed}
          {:error, :not_suppressed} -> {:ok, :not_suppressed}
          {:error, reason} -> {:error, reason}
        end
    end
  end

  def consume_slack_onboarding_join_suppression(_connect, _channel_id), do: {:ok, :not_suppressed}

  defp active_join_suppression_entry?(%{"expires_at" => exp} = entry, now, current_gen)
       when is_integer(exp) and exp > now do
    gen = non_blank_binary(entry["generation"])
    gen == nil or current_gen == nil or gen == current_gen
  end

  defp active_join_suppression_entry?(_entry, _now, _current_gen), do: false

  defp normalize_channel_ops(%{"expires_at" => _} = legacy_single) do
    %{"legacy" => legacy_single}
  end

  defp normalize_channel_ops(ops) when is_map(ops), do: ops
  defp normalize_channel_ops(_other), do: %{}

  defp put_channel_op_suppression(suppressions, channel_id, op_id, entry) do
    ops =
      suppressions
      |> Map.get(channel_id)
      |> normalize_channel_ops()
      |> Map.put(op_id, entry)

    Map.put(suppressions, channel_id, ops)
  end

  defp delete_channel_op_suppression(suppressions, channel_id, op_id) do
    ops =
      suppressions
      |> Map.get(channel_id)
      |> normalize_channel_ops()
      |> Map.delete(op_id)

    if map_size(ops) == 0,
      do: Map.delete(suppressions, channel_id),
      else: Map.put(suppressions, channel_id, ops)
  end

  defp prune_join_suppressions(map, now) when is_map(map) do
    Enum.reduce(map, %{}, fn {channel_id, raw_ops}, acc ->
      valid_ops =
        raw_ops
        |> normalize_channel_ops()
        |> Map.reject(fn {_op_id, entry} ->
          not is_map(entry) or not is_integer(entry["expires_at"]) or entry["expires_at"] <= now
        end)

      if map_size(valid_ops) > 0, do: Map.put(acc, channel_id, valid_ops), else: acc
    end)
  end

  defp prune_join_suppressions(_other, _now), do: %{}

  defp bound_join_suppressions(map, max_entries) do
    flat =
      for {channel_id, ops} <- map,
          {op_id, entry} <- normalize_channel_ops(ops) do
        {channel_id, op_id, entry}
      end

    if length(flat) <= max_entries do
      map
    else
      flat
      |> Enum.sort_by(fn {_ch, _op, entry} -> entry["expires_at"] || 0 end, :desc)
      |> Enum.take(max_entries)
      |> Enum.reduce(%{}, fn {ch, op, entry}, acc ->
        put_channel_op_suppression(acc, ch, op, entry)
      end)
    end
  end

  def list_slack_bot_identity_backfill_candidates(limit \\ 100, cursor \\ nil),
    do: scan_slack_connect_page(limit, cursor, &slack_bot_identity_backfill_candidate?/1)

  @doc """
  One bounded page of Slack connects whose messages the mirror may backfill.

  Same paginated scan as the bot-identity backfill above with a different
  predicate; the error atoms below still name that caller because it is the
  one they were published under and tests pin them.

  The predicate is broader than the bot-identity one: this wants every
  installation that can currently read Slack, not the subset missing a field.
  `workspace_id` is required because it is part of the mirror's ClickHouse
  key, so a connect without one has nowhere to file its messages.
  """
  def list_slack_mirror_backfill_connects(limit \\ 100, cursor \\ nil),
    do: scan_slack_connect_page(limit, cursor, &slack_mirror_backfill_connect?/1)

  @doc "One page of connected Feishu connects for the Feishu mirror backfill."
  def list_feishu_mirror_backfill_connects(limit \\ 100, cursor \\ nil),
    do: scan_slack_connect_page(limit, cursor, &feishu_mirror_backfill_connect?/1)

  @doc "One page of connected Lark connects for the Lark message record backfill."
  def list_lark_message_record_backfill_connects(limit \\ 100, cursor \\ nil),
    do: scan_slack_connect_page(limit, cursor, &lark_message_record_backfill_connect?/1)

  @doc "Reference-only search discovery, including revoked records to update the catalog."
  def list_slack_search_connects(limit \\ 20, cursor \\ nil) do
    with {:ok, page} <- scan_slack_connect_page(limit, cursor, &(&1["provider"] == "slack")) do
      references =
        Enum.map(page.candidates, fn connect ->
          Map.take(connect, ~w(tenant_id group_id connect_id connect_generation workspace_id))
          |> Map.put("active", message_search_connect_active?(connect))
        end)

      {:ok, %{page | candidates: references}}
    end
  end

  @doc false
  def list_coverage_connect_page(limit, cursor, providers \\ SalixIM.ChatPresence.providers()) do
    with {:ok, page, records} <- scan_im_connect_records(limit, cursor) do
      {:ok, Enum.filter(records, &(&1["provider"] in providers)), page.next_cursor}
    end
  end

  defp scan_slack_connect_page(limit, cursor, candidate?) do
    with {:ok, page, records} <- scan_im_connect_records(limit, cursor) do
      observe_search_connects(records)
      {:ok, Map.put(page, :candidates, Enum.filter(records, candidate?))}
    end
  end

  defp scan_im_connect_records(limit, cursor) do
    limit = limit |> max(1) |> min(1_000)
    prefix = Keys.ctl_im_connects_all_prefix()

    with {:ok, start_after} <- decode_slack_bot_identity_backfill_cursor(cursor, prefix),
         {:ok, page} <- list_slack_bot_identity_backfill_page(prefix, limit, start_after),
         {:ok, records} <- hydrate_slack_bot_identity_backfill_page(page.objects, prefix) do
      scan_complete = not continuation?(page.next)

      {:ok,
       %{
         scanned_count: length(records),
         next_cursor: slack_bot_identity_backfill_next_cursor(page.objects, scan_complete),
         scan_complete: scan_complete
       }, records}
    end
  end

  defp slack_mirror_backfill_connect?(rec) do
    rec["provider"] == "slack" and is_nil(rec["deleted_at"]) and
      is_nil(rec["disabled_at"]) and num(rec["oauth_completed_at"]) > 0 and
      trim(rec["bot_token"]) != "" and trim(rec["workspace_id"]) != "" and
      trim(rec["tenant_id"]) != "" and trim(rec["group_id"]) != "" and
      trim(rec["connect_id"]) != "" and trim(rec["connect_generation"]) != ""
  end

  defp feishu_mirror_backfill_connect?(rec) do
    rec["provider"] == "feishu" and rec["status"] == "connected" and is_nil(rec["deleted_at"]) and
      is_nil(rec["disabled_at"]) and
      Enum.all?(~w(app_id tenant_id group_id connect_id), &(trim(rec[&1]) != ""))
  end

  # A Lark connect holds its app's credentials; the walk calls Lark with them.
  defp lark_message_record_backfill_connect?(rec) do
    rec["provider"] == "lark" and rec["status"] == "connected" and is_nil(rec["deleted_at"]) and
      is_nil(rec["disabled_at"]) and
      Enum.all?(~w(app_id app_secret tenant_id group_id connect_id), &(trim(rec[&1]) != ""))
  end

  # Retained data belongs to the logical connect/workspace. Credential and
  # Triage generations do not revoke or re-index that data; the owner may
  # explicitly disable/delete the connect or change its workspace.
  defp message_search_connect_active?(rec) do
    rec["provider"] == "slack" and is_nil(rec["deleted_at"]) and is_nil(rec["disabled_at"]) and
      Enum.all?(~w(tenant_id group_id connect_id workspace_id), &(trim(rec[&1]) != ""))
  end

  defp list_slack_bot_identity_backfill_page(prefix, limit, start_after) do
    opts = [max_keys: limit]
    opts = if start_after, do: Keyword.put(opts, :start_after, start_after), else: opts

    case S3.list(prefix, opts) do
      {:ok, %{objects: objects, next: next}} when is_list(objects) ->
        if continuation?(next) and objects == [] do
          {:error, {:slack_bot_identity_backfill_list_failed, :empty_continuation_page}}
        else
          {:ok, %{objects: objects, next: next}}
        end

      {:error, reason} ->
        {:error, {:slack_bot_identity_backfill_list_failed, reason}}

      other ->
        {:error, {:slack_bot_identity_backfill_list_failed, other}}
    end
  end

  defp hydrate_slack_bot_identity_backfill_page(objects, prefix) do
    Enum.reduce_while(objects, {:ok, []}, fn object, {:ok, acc} ->
      case hydrate_slack_bot_identity_backfill_object(object, prefix) do
        {:ok, rec} -> {:cont, {:ok, [rec | acc]}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, records} -> {:ok, Enum.reverse(records)}
      other -> other
    end
  end

  defp hydrate_slack_bot_identity_backfill_object(%{key: key}, prefix)
       when is_binary(key) do
    cond do
      not slack_bot_identity_backfill_key?(key, prefix) ->
        {:error,
         {:slack_bot_identity_backfill_connect_unavailable, key, :invalid_record_identity}}

      true ->
        case CasRecord.get(key) do
          {:ok, rec} when is_map(rec) ->
            if slack_bot_identity_backfill_record_matches_key?(rec, key) do
              {:ok, rec}
            else
              {:error,
               {:slack_bot_identity_backfill_connect_unavailable, key, :invalid_record_identity}}
            end

          {:error, reason} ->
            {:error, {:slack_bot_identity_backfill_connect_unavailable, key, reason}}
        end
    end
  end

  defp hydrate_slack_bot_identity_backfill_object(_object, _prefix) do
    {:error,
     {:slack_bot_identity_backfill_connect_unavailable, :invalid_key, :invalid_record_identity}}
  end

  defp slack_bot_identity_backfill_candidate?(rec) do
    rec["provider"] == "slack" and is_nil(rec["deleted_at"]) and
      is_nil(rec["disabled_at"]) and num(rec["oauth_completed_at"]) > 0 and
      trim(rec["bot_token"]) != "" and
      (trim(rec["bot_id"]) == "" or trim(rec["bot_user_id"]) == "" or
         trim(rec["bot_username"]) == "")
  end

  defp slack_bot_identity_backfill_next_cursor(_objects, true), do: nil

  defp slack_bot_identity_backfill_next_cursor(objects, false) do
    objects
    |> List.last()
    |> Map.fetch!(:key)
    |> then(
      &(@slack_bot_identity_backfill_cursor_prefix <> Base.url_encode64(&1, padding: false))
    )
  end

  defp decode_slack_bot_identity_backfill_cursor(nil, _prefix), do: {:ok, nil}
  defp decode_slack_bot_identity_backfill_cursor("", _prefix), do: {:ok, nil}

  defp decode_slack_bot_identity_backfill_cursor(
         @slack_bot_identity_backfill_cursor_prefix <> encoded,
         prefix
       ) do
    with {:ok, key} <- Base.url_decode64(encoded, padding: false),
         true <- slack_bot_identity_backfill_key?(key, prefix) do
      {:ok, key}
    else
      _ -> {:error, :invalid_slack_bot_identity_backfill_cursor}
    end
  end

  defp decode_slack_bot_identity_backfill_cursor(_cursor, _prefix),
    do: {:error, :invalid_slack_bot_identity_backfill_cursor}

  defp slack_bot_identity_backfill_key?(key, prefix) when is_binary(key),
    do: connect_record_key?(key, prefix)

  # Whether one listed object under the connect prefix is a connect RECORD and
  # not a folder marker or some other stray object sharing the prefix.
  defp connect_record_key?(key, prefix) when is_binary(key) do
    if String.starts_with?(key, prefix) do
      case String.replace_prefix(key, prefix, "") |> String.split("/") do
        [group_id, connect_file] ->
          group_id != "" and connect_file not in ["", ".json"] and
            String.ends_with?(connect_file, ".json")

        _ ->
          false
      end
    else
      false
    end
  end

  defp slack_bot_identity_backfill_record_matches_key?(rec, key) do
    group_id = trim(rec["group_id"])
    connect_id = trim(rec["connect_id"])

    group_id != "" and connect_id != "" and Keys.ctl_im_connect(group_id, connect_id) == key
  end

  defp continuation?(value), do: is_binary(value) and value != ""

  @doc """
  Establishes a `connect_generation` on every ACTIVE Slack connect lacking one.

  Operator-invoked once per environment: the writer only establishes a
  generation on records it happens to write, so connects provisioned before the
  fence and untouched since stay bare until this runs. Idempotent — a record
  that already carries a valid ULID generation is never written, and deleted
  records are skipped so a tombstone's retired epoch is never resurrected.

  Options:

    * `:dry_run` — defaults to `true`. A dry run reports what a real run would
      establish and writes nothing.

  Returns `{:ok, summary}` where `summary` counts `:scanned` objects,
  `:slack` connect records among them, `:already_generation`,
  `:skipped_deleted`, and `:established` (would-establish under `dry_run`),
  plus an `:errors` list of `%{key: key, reason: reason}` for records that
  could not be read or written. Listing failures abort with `{:error, reason}`.
  """
  def backfill_slack_connect_generations(opts \\ []) when is_list(opts) do
    case Keyword.get(opts, :dry_run, true) do
      dry_run? when is_boolean(dry_run?) ->
        summary = %{
          dry_run: dry_run?,
          scanned: 0,
          slack: 0,
          already_generation: 0,
          skipped_deleted: 0,
          established: 0,
          errors: []
        }

        scan_slack_connect_generation_backfill(
          Keys.ctl_im_connects_all_prefix(),
          nil,
          summary,
          dry_run?
        )

      _invalid ->
        {:error, :invalid_slack_generation_backfill_options}
    end
  end

  defp scan_slack_connect_generation_backfill(prefix, start_after, summary, dry_run?) do
    with {:ok, %{objects: objects, next: next}} <-
           slack_connect_generation_backfill_page(prefix, start_after) do
      summary =
        Enum.reduce(
          objects,
          summary,
          &backfill_slack_connect_generation(&1, &2, prefix, dry_run?)
        )

      if continuation?(next) do
        scan_slack_connect_generation_backfill(
          prefix,
          objects |> List.last() |> Map.fetch!(:key),
          summary,
          dry_run?
        )
      else
        {:ok, %{summary | errors: Enum.reverse(summary.errors)}}
      end
    end
  end

  defp slack_connect_generation_backfill_page(prefix, start_after) do
    opts = [max_keys: @slack_generation_backfill_page_max] |> maybe_start_after(start_after)

    with {:ok, %{objects: objects, next: next}} when is_list(objects) <- S3.list(prefix, opts),
         :ok <- validate_slack_connect_generation_backfill_page(objects, start_after, next) do
      {:ok, %{objects: objects, next: next}}
    else
      {:error, reason} -> {:error, {:slack_generation_backfill_list_failed, reason}}
      other -> {:error, {:slack_generation_backfill_list_failed, other}}
    end
  end

  # Keys must strictly advance past `start_after`, or a paged scan of a large
  # prefix could loop forever on a backend that ignores the continuation.
  defp validate_slack_connect_generation_backfill_page(objects, start_after, next) do
    keys = Enum.map(objects, &Map.get(&1, :key))

    valid? =
      Enum.all?(keys, &is_binary/1) and keys == Enum.sort(keys) and keys == Enum.uniq(keys) and
        (is_nil(start_after) or Enum.all?(keys, &(&1 > start_after))) and
        not (objects == [] and continuation?(next))

    if valid?, do: :ok, else: {:error, :invalid_slack_generation_backfill_page}
  end

  defp backfill_slack_connect_generation(%{key: key}, summary, prefix, dry_run?)
       when is_binary(key) do
    summary = Map.update!(summary, :scanned, &(&1 + 1))

    if connect_record_key?(key, prefix) do
      case CasRecord.get(key) do
        {:ok, rec} when is_map(rec) ->
          classify_slack_connect_generation_backfill(key, rec, summary, dry_run?)

        {:error, reason} ->
          record_slack_generation_backfill_error(summary, key, reason)
      end
    else
      summary
    end
  end

  defp backfill_slack_connect_generation(_object, summary, _prefix, _dry_run?),
    do: Map.update!(summary, :scanned, &(&1 + 1))

  defp classify_slack_connect_generation_backfill(key, rec, summary, dry_run?) do
    if rec["provider"] == "slack" do
      summary = Map.update!(summary, :slack, &(&1 + 1))

      cond do
        not is_nil(rec["deleted_at"]) ->
          Map.update!(summary, :skipped_deleted, &(&1 + 1))

        ULID.valid?(rec["connect_generation"]) ->
          Map.update!(summary, :already_generation, &(&1 + 1))

        dry_run? ->
          Map.update!(summary, :established, &(&1 + 1))

        true ->
          establish_backfilled_slack_connect_generation(key, summary)
      end
    else
      summary
    end
  end

  defp establish_backfilled_slack_connect_generation(key, summary) do
    update_existing(key, fn rec ->
      # Re-checked inside the CAS: the record read during the scan may have
      # gained a generation, or been deleted, since it was listed. The refusal
      # returns `{:unchanged, rec}` — the CAS primitive's abort — so no PUT is
      # issued at all. Returning `rec` here would still commit a same-body write
      # over whatever the concurrent writer just landed, which for a racing
      # delete means the backfill rewrites a tombstone it must never touch.
      if rec["provider"] == "slack" and is_nil(rec["deleted_at"]) and
           not ULID.valid?(rec["connect_generation"]) do
        rec
        |> establish_or_rotate_slack_triage_generation()
        |> Map.put("updated_at", now())
      else
        {:unchanged, rec}
      end
    end)
    |> case do
      {:ok, rec} ->
        # Deleted-ness is classified FIRST. `delete_im_connect/3` establishes a
        # generation on the tombstone it writes, so a record deleted between the
        # scan's read and this CAS comes back carrying BOTH `deleted_at` and a
        # valid generation. Checking the generation first would bucket that
        # tombstone as `established` and report work this backfill never did.
        cond do
          not is_nil(rec["deleted_at"]) ->
            Map.update!(summary, :skipped_deleted, &(&1 + 1))

          ULID.valid?(rec["connect_generation"]) ->
            Map.update!(summary, :established, &(&1 + 1))

          true ->
            record_slack_generation_backfill_error(summary, key, :generation_not_established)
        end

      {:error, reason} ->
        record_slack_generation_backfill_error(summary, key, reason)
    end
  end

  defp record_slack_generation_backfill_error(summary, key, reason),
    do: Map.update!(summary, :errors, &[%{key: key, reason: reason} | &1])

  @doc """
  Replaces the legacy display name of one Feishu or Lark connect and changes
  nothing else (#5912).

  Operator-invoked owner operation for connects stored before #5738 with the
  generic `"app_name" => "Bridge"`, which inbound messages carry as the bot's
  own name. The caller resolves the new name. The write is one CAS on the
  connect record that sets `app_name` and `updated_at` only: it validates no
  credentials, changes no lifecycle, event, owner or member field, schedules no
  directory sync, writes no socket index, and calls no provider API.

  Inside the CAS the record must still be the undeleted Feishu or Lark connect
  of `tenant_id` and `group_id` at its own key, and its trimmed `app_name` must
  still equal `:expected`; any other name is left as it is and refused. A
  record that already carries `app_name` is reported `:unchanged` without a
  write, so a rerun is safe.

  Options:

    * `:dry_run` — defaults to `true`: classify the current record, write nothing.
    * `:expected` — the name to replace, defaults to `"Bridge"`.

  Returns `{:ok, %{result: :renamed | :would_rename | :unchanged, provider: provider}}`
  or `{:error, reason}` with `:not_found`, `:deleted`, `:unsupported_provider`,
  `:app_name_mismatch`, `:invalid_app_name`, `:invalid_options` or a store error.
  """
  def replace_legacy_app_name(tenant_id, group_id, connect_id, app_name, opts \\ [])
      when is_list(opts) do
    tenant_id = trim(tenant_id)
    group_id = trim(group_id)
    key = Keys.ctl_im_connect(group_id, trim(connect_id))
    expected = trim(Keyword.get(opts, :expected, "Bridge"))
    app_name = trim(app_name)

    case Keyword.get(opts, :dry_run, true) do
      dry_run? when not is_boolean(dry_run?) ->
        {:error, :invalid_options}

      _dry_run? when expected == "" ->
        {:error, :invalid_options}

      _dry_run?
      when app_name == "" or app_name == expected or
             byte_size(app_name) > @legacy_app_name_max_bytes ->
        {:error, :invalid_app_name}

      true ->
        with {:ok, rec} <- CasRecord.get(key),
             {:ok, change} <-
               legacy_app_name_change(rec, key, tenant_id, group_id, expected, app_name) do
          result = if change == :rename, do: :would_rename, else: :unchanged
          {:ok, %{result: result, provider: rec["provider"]}}
        end

      false ->
        CasRecord.update(
          key,
          fn rec ->
            case legacy_app_name_change(rec, key, tenant_id, group_id, expected, app_name) do
              {:ok, :rename} ->
                rec
                |> Map.put("app_name", app_name)
                |> Map.put("updated_at", now())

              # No PUT at all: `{:unchanged, value}` is the CAS primitive's
              # abort, and its value is returned as is.
              {:ok, :unchanged} ->
                {:unchanged, {:unchanged, rec}}

              {:error, _reason} = error ->
                error
            end
          end,
          create: false
        )
        |> case do
          {:ok, {:unchanged, rec}} ->
            {:ok, %{result: :unchanged, provider: rec["provider"]}}

          {:ok, rec} ->
            {:ok, %{result: :renamed, provider: rec["provider"]}}

          {:error, _reason} = error ->
            error
        end
    end
  end

  defp legacy_app_name_change(rec, key, tenant_id, group_id, expected, app_name) do
    current = trim(rec["app_name"])

    cond do
      not owned_connect?(rec, key, tenant_id, group_id) -> {:error, :not_found}
      not is_nil(rec["deleted_at"]) -> {:error, :deleted}
      rec["provider"] not in ["feishu", "lark"] -> {:error, :unsupported_provider}
      current == app_name -> {:ok, :unchanged}
      current == expected -> {:ok, :rename}
      true -> {:error, :app_name_mismatch}
    end
  end

  def put_slack_bot_identity(
        connect,
        bot_id,
        bot_user_id,
        bot_username \\ "",
        workspace_url \\ nil
      ) do
    bot_id = trim(bot_id)
    bot_user_id = trim(bot_user_id)
    bot_username = trim(bot_username)

    if bot_id == "" or bot_user_id == "" do
      {:error, {:bad_request, "bot_id and bot_user_id are required"}}
    else
      key = Keys.ctl_im_connect(connect["group_id"], connect["connect_id"])
      expected_token = trim(connect["bot_token"])
      now = now()

      update_existing(key, fn rec ->
        if rec["provider"] == "slack" and is_nil(rec["deleted_at"]) and
             trim(rec["bot_token"]) == expected_token do
          # `bot_id`/`bot_user_id` are Triage-authority members, so a non-no-op
          # rewrite must retire every captured authority pin: the reply-settlement
          # model proves no-ABA only on a monotone epoch, and without this a
          # B_ONE -> B_TWO -> B_ONE rewrite would leave the generation untouched
          # and let an old captured authority re-verify field-for-field. The
          # common identity backfill / OAuth-reuse re-write carries the same
          # values and stays generation-stable, so in-flight callbacks are not
          # invalidated by a no-op; `bot_username` is presentation only and
          # never rotates.
          rec =
            if trim(rec["bot_id"]) == bot_id and trim(rec["bot_user_id"]) == bot_user_id,
              do: rec,
              else: establish_or_rotate_slack_triage_generation(rec)

          rec
          |> Map.put("bot_id", bot_id)
          |> Map.put("bot_user_id", bot_user_id)
          |> maybe_put_nonblank("bot_username", bot_username)
          |> maybe_put_slack_workspace_url(workspace_url)
          |> Map.put("bot_identity_resolved_at", now)
          |> Map.put("updated_at", now)
        else
          rec
        end
      end)
      |> case do
        {:ok, %{"bot_id" => ^bot_id} = rec} -> {:ok, slack_connect_public(rec)}
        {:ok, _rec} -> {:error, :stale_connect}
        other -> other
      end
    end
  end

  @doc """
  Record that this Feishu bot has joined a group thread. A `privacy` Group's
  bot records nothing (`SalixIM.PrivacyCftRouter` reads no marks).
  """
  def record_feishu_thread_participation(connect, chat_id, thread_id)
      when is_map(connect) do
    if SalixIM.LarkSuiteInboundGate.privacy_connect?(connect),
      do: :ok,
      else: do_record_feishu_thread_participation(connect, chat_id, thread_id)
  end

  defp do_record_feishu_thread_participation(connect, chat_id, thread_id) do
    group_id = trim(connect["group_id"])
    connect_id = trim(connect["connect_id"])
    chat_id = trim(chat_id)
    thread_id = trim(thread_id)

    with :ok <- require_thread_participation_identity(group_id, connect_id, chat_id, thread_id) do
      key = Keys.ctl_im_feishu_thread_participation(group_id, connect_id, chat_id, thread_id)
      timestamp = now()

      record = %{
        "group_id" => group_id,
        "connect_id" => connect_id,
        "chat_id" => chat_id,
        "thread_id" => thread_id,
        "created_at" => timestamp,
        "last_active_at" => timestamp,
        "expires_at" => timestamp + feishu_thread_participation_ttl_ms()
      }

      case CasRecord.create(key, record) do
        {:ok, _record} ->
          :ok

        {:error, :exists} ->
          touch_feishu_thread_participation(key, record)

        {:error, _} = error ->
          error
      end
    end
  end

  @doc "Record a derived Feishu thread unless already `:left`; does not renew active markers."
  def record_feishu_thread_participation_if_not_left(connect, chat_id, thread_id)
      when is_map(connect) do
    if SalixIM.LarkSuiteInboundGate.privacy_connect?(connect) do
      :ok
    else
      with {:ok, key, id} <- feishu_thread_key_identity(connect, chat_id, thread_id) do
        ts = now()
        exp = ts + feishu_thread_participation_ttl_ms()

        feishu_thread_cas_update(key, fn
          nil ->
            Map.merge(id, %{"created_at" => ts, "last_active_at" => ts, "expires_at" => exp})

          cur ->
            cond do
              num(cur["expires_at"]) > ts and feishu_id_match?(cur, id) ->
                {:unchanged, cur}

              not is_nil(cur["left_at"]) ->
                {:error, :thread_left}

              true ->
                cur
                |> Map.merge(id)
                |> Map.put_new("created_at", ts)
                |> Map.merge(%{"last_active_at" => ts, "expires_at" => exp})
                |> Map.delete("left_at")
            end
        end)
      end
    end
  end

  @doc "Return true only for an unexpired Feishu bot-participated thread without extending its TTL."
  def feishu_thread_participating?(connect, chat_id, thread_id) when is_map(connect),
    do: feishu_thread_participation_active?(connect, chat_id, thread_id)

  @doc "Read an unexpired Feishu participation marker without extending its TTL."
  def feishu_thread_participation_active?(connect, chat_id, thread_id) when is_map(connect) do
    feishu_thread_participation_status(connect, chat_id, thread_id) == :participating
  end

  @doc "Return `:participating`, `:left`, or `:none` for a Feishu group thread without extending its TTL."
  def feishu_thread_participation_status(connect, chat_id, thread_id) when is_map(connect) do
    group_id = trim(connect["group_id"])
    connect_id = trim(connect["connect_id"])
    chat_id = trim(chat_id)
    thread_id = trim(thread_id)

    with :ok <- require_thread_participation_identity(group_id, connect_id, chat_id, thread_id),
         key <- Keys.ctl_im_feishu_thread_participation(group_id, connect_id, chat_id, thread_id),
         {:ok, record} <- CasRecord.get(key),
         true <- record["group_id"] == group_id and record["connect_id"] == connect_id,
         true <- record["chat_id"] == chat_id and record["thread_id"] == thread_id do
      cond do
        num(record["expires_at"]) > now() -> :participating
        not is_nil(record["left_at"]) -> :left
        true -> :none
      end
    else
      _reason -> :none
    end
  end

  @doc """
  Stop following one Feishu group thread on the Router's request: marks it
  `:left` (creating the tombstone when absent, except for an absent
  `chat_id == thread_id` created-group mark), so unmentioned replies and group
  triage stay quiet. A later reply of the bot into the thread
  (`record_feishu_thread_participation/3`) follows it again.
  """
  def leave_feishu_thread_participation(connect, chat_id, thread_id) when is_map(connect) do
    with {:ok, key, id} <- feishu_thread_key_identity(connect, chat_id, thread_id),
         {:ok, kind} <- SalixIM.LarkSuiteInboundGate.connect_kind(connect) do
      if kind == "privacy" do
        :ok
      else
        same? = id["chat_id"] == id["thread_id"]
        ts = now()

        feishu_thread_cas_update(key, fn
          nil when same? ->
            {:unchanged, %{}}

          nil ->
            Map.merge(id, %{"expires_at" => 0, "left_at" => ts})

          cur ->
            if num(cur["expires_at"]) <= 0 and not is_nil(cur["left_at"]) and
                 feishu_id_match?(cur, id),
               do: {:unchanged, cur},
               else: cur |> Map.merge(id) |> Map.merge(%{"expires_at" => 0, "left_at" => ts})
        end)
      end
    end
  end

  defp feishu_thread_key_identity(connect, chat_id, thread_id) do
    group_id = trim(connect["group_id"])
    connect_id = trim(connect["connect_id"])
    chat_id = trim(chat_id)
    thread_id = trim(thread_id)

    with :ok <- require_thread_participation_identity(group_id, connect_id, chat_id, thread_id) do
      id = %{
        "group_id" => group_id,
        "connect_id" => connect_id,
        "chat_id" => chat_id,
        "thread_id" => thread_id
      }

      {:ok, Keys.ctl_im_feishu_thread_participation(group_id, connect_id, chat_id, thread_id), id}
    end
  end

  defp feishu_id_match?(cur, id), do: Enum.all?(id, fn {k, v} -> cur[k] == v end)

  defp feishu_thread_cas_update(key, fun) do
    case CasRecord.update(key, fun) do
      {:ok, _record} -> :ok
      {:error, _reason} = error -> error
    end
  end

  defp touch_feishu_thread_participation(key, updates) do
    update_existing(key, fn current ->
      current
      |> Map.put("last_active_at", updates["last_active_at"])
      |> Map.put("expires_at", updates["expires_at"])
      |> Map.delete("left_at")
    end)
    |> case do
      {:ok, _record} -> :ok
      {:error, _} = error -> error
    end
  end

  defp require_thread_participation_identity(group_id, connect_id, chat_id, thread_id) do
    if Enum.all?([group_id, connect_id, chat_id, thread_id], &(&1 != "")),
      do: :ok,
      else: {:error, :invalid_feishu_thread_participation}
  end

  defp feishu_thread_participation_ttl_ms do
    SystemsRuntime.get_env(:salix_im, :feishu_thread_participation_ttl_seconds, 30 * 24 * 60 * 60) *
      1_000
  end

  def find_active_im_connect_by_id(connect_id) do
    connect_id = trim(connect_id)

    if connect_id == "" do
      {:error, :not_found}
    else
      with {:ok, active} <- find_active_im_connects_by_ids([connect_id]) do
        case Map.fetch(active, connect_id) do
          {:ok, rec} -> {:ok, rec}
          :error -> {:error, :not_found}
        end
      end
    end
  end

  defp maybe_start_after(opts, nil), do: opts
  defp maybe_start_after(opts, key), do: Keyword.put(opts, :start_after, key)

  @doc "Resolve configured connect ids with one bounded paginated scan, never one global scan per id."
  def find_active_im_connects_by_ids(connect_ids, provider \\ nil) do
    requested =
      connect_ids
      |> List.wrap()
      |> Enum.map(&trim/1)
      |> Enum.reject(&(&1 == ""))
      |> MapSet.new()

    if MapSet.size(requested) == 0 do
      {:ok, %{}}
    else
      with {:ok, {_seen, active}} <-
             reduce_s3_pages(
               Keys.ctl_im_connects_all_prefix(),
               active_connect_lookup_page_size(),
               {MapSet.new(), %{}},
               fn objects, {seen, active} ->
                 case collect_requested_connects(objects, requested, provider, seen, active) do
                   {:ok, next_seen, next_active} -> {:cont, {next_seen, next_active}}
                   {:error, _reason} = error -> {:halt, error}
                 end
               end
             ) do
        {:ok, active}
      end
    end
  end

  defp collect_requested_connects(objects, requested, provider, seen, active) do
    Enum.reduce_while(objects, {:ok, seen, active}, fn object, {:ok, seen, active} ->
      connect_id = connect_id_from_key(object.key)

      if MapSet.member?(requested, connect_id) do
        case CasRecord.get(object.key) do
          {:ok, rec} ->
            cond do
              trim(rec["connect_id"]) != connect_id ->
                {:halt, {:error, :invalid_connect_record}}

              MapSet.member?(seen, connect_id) ->
                {:halt, {:error, :duplicate_connect_id}}

              rec["deleted_at"] || rec["disabled_at"] ||
                  (not blank?(provider) and rec["provider"] != provider) ->
                {:cont, {:ok, MapSet.put(seen, connect_id), active}}

              true ->
                {:cont, {:ok, MapSet.put(seen, connect_id), Map.put(active, connect_id, rec)}}
            end

          {:error, reason} ->
            {:halt, {:error, reason}}
        end
      else
        {:cont, {:ok, seen, active}}
      end
    end)
  end

  defp connect_scan_page_size,
    do: SystemsRuntime.get_env(:salix_im, :connect_scan_page_size, @connect_scan_max_records)

  defp active_connect_lookup_page_size,
    do:
      SystemsRuntime.get_env(
        :salix_im,
        :active_connect_lookup_page_size,
        @active_connect_lookup_max_keys
      )

  defp reduce_s3_pages(prefix, page_size, initial_acc, fun) do
    do_reduce_s3_pages(prefix, page_size, nil, nil, MapSet.new(), initial_acc, fun)
  end

  defp do_reduce_s3_pages(prefix, page_size, token, last_key, seen_tokens, acc, fun) do
    opts =
      [max_keys: page_size] ++
        if(continuation?(token), do: [continuation_token: token], else: [])

    case S3.list(prefix, opts) do
      {:ok, %{objects: objects, next: next}} when is_list(objects) ->
        with :ok <- validate_s3_page(objects, last_key, token, next, seen_tokens) do
          next_last_key =
            case List.last(objects) do
              %{key: key} -> key
              _ -> last_key
            end

          case fun.(objects, acc) do
            {:cont, next_acc} ->
              if continuation?(next) do
                do_reduce_s3_pages(
                  prefix,
                  page_size,
                  next,
                  next_last_key,
                  MapSet.put(seen_tokens, next),
                  next_acc,
                  fun
                )
              else
                {:ok, next_acc}
              end

            {:halt, result} ->
              result
          end
        end

      {:error, _reason} = error ->
        error

      other ->
        {:error, {:connect_scan_failed, other}}
    end
  end

  defp validate_s3_page(objects, last_key, token, next, seen_tokens) do
    keys = Enum.map(objects, &Map.get(&1, :key))

    valid_keys? =
      Enum.all?(keys, &is_binary/1) and
        keys == Enum.sort(keys) and
        keys == Enum.uniq(keys) and
        (is_nil(last_key) or Enum.all?(keys, &(&1 > last_key)))

    valid_next? =
      if continuation?(next) do
        objects != [] and next != token and not MapSet.member?(seen_tokens, next)
      else
        true
      end

    if valid_keys? and valid_next?,
      do: :ok,
      else: {:error, {:connect_scan_failed, :invalid_continuation_page}}
  end

  defp list_s3_objects_paginated(prefix, page_size \\ connect_scan_page_size()) do
    with {:ok, pages} <-
           reduce_s3_pages(prefix, page_size, [], fn objects, acc ->
             {:cont, [objects | acc]}
           end) do
      {:ok, pages |> Enum.reverse() |> List.flatten()}
    end
  end

  defp index_all_connects_detailed(indexer) do
    case reduce_s3_pages(
           Keys.ctl_im_connects_all_prefix(),
           connect_scan_page_size(),
           {[], nil},
           fn objects, {failed_rev, first_error} ->
             {next_failed, next_error} =
               Enum.reduce(objects, {failed_rev, first_error}, fn %{key: key}, {f_acc, err} ->
                 case index_connect_key(key, indexer, allow_not_found?: false) do
                   :ok -> {f_acc, err}
                   {:error, _} = key_err -> {[key | f_acc], err || key_err}
                 end
               end)

             {:cont, {next_failed, next_error}}
           end
         ) do
      {:ok, {[], nil}} -> :ok
      {:ok, {failed_rev, first_error}} -> {:partial, Enum.reverse(failed_rev), first_error}
      {:error, _reason} = error -> error
    end
  end

  defp index_connect_key(key, indexer, opts) do
    allow_not_found? = Keyword.get(opts, :allow_not_found?, false)

    case CasRecord.get(key, :invalid_connect_record) do
      {:ok, rec} ->
        cond do
          not valid_connect_key_coordinates?(rec, key) ->
            {:error, {:connect_record_unavailable, key, :invalid_connect_record}}

          not is_nil(rec["deleted_at"]) ->
            :ok

          true ->
            indexer.(rec)
        end

      {:error, :not_found} when allow_not_found? ->
        :ok

      {:error, reason} ->
        {:error, {:connect_record_unavailable, key, reason}}
    end
  rescue
    exception ->
      {:error,
       {:connect_record_unavailable, key, {:index_record_exception, exception.__struct__}}}
  end

  defp valid_connect_key_coordinates?(
         %{"group_id" => group_id, "connect_id" => connect_id},
         key
       )
       when is_binary(group_id) and group_id != "" and is_binary(connect_id) and
              connect_id != "" and is_binary(key) do
    Keys.ctl_im_connect(group_id, connect_id) == key
  end

  defp valid_connect_key_coordinates?(_rec, _key), do: false

  defp scan_connect_records(prefix) do
    with {:ok, %{objects: objects, next: nil}}
         when length(objects) <= @connect_scan_max_records <-
           S3.list(prefix, max_keys: @connect_scan_max_records) do
      Enum.reduce_while(objects, {:ok, []}, fn %{key: key}, {:ok, records} ->
        case CasRecord.get(key, :invalid_connect_record) do
          {:ok, record} -> {:cont, {:ok, [record | records]}}
          {:error, reason} -> {:halt, {:error, {:connect_record_unavailable, key, reason}}}
        end
      end)
      |> then(fn
        {:ok, records} -> {:ok, Enum.reverse(records)}
        error -> error
      end)
    else
      {:ok, %{next: _continuation}} -> {:error, :connect_scan_limit_exceeded}
      {:error, _reason} = error -> error
      other -> {:error, {:connect_scan_failed, other}}
    end
  end

  defp connect_id_from_key(key) do
    key
    |> String.split("/")
    |> List.last()
    |> to_string()
    |> String.trim_trailing(".json")
  end

  # ---- provider inbound router session ----

  def agent_group_router_session_id(router_agent_id, group_id) do
    with {:ok, group} <- GroupDirectory.get_group(group_id),
         {:ok, router_agent} <- GroupDirectory.get_agent(router_agent_id),
         :ok <- ensure_group_router_agent(group, router_agent) do
      SalixStore.RuntimeIds.persisted_router_session_id(router_agent)
    end
  end

  defp ensure_group_router_agent(group, router_agent) do
    cond do
      trim(router_agent["agent_id"]) == "" ->
        {:error, :router_agent_id_required}

      trim(router_agent["role"]) != "router" ->
        {:error, :not_group_router_agent}

      trim(group["router_agent_id"]) != trim(router_agent["agent_id"]) ->
        {:error, :not_group_router_agent}

      true ->
        :ok
    end
  end

  @doc false
  def validate_group_router(group_id) do
    with {:ok, group} <- GroupDirectory.get_group(group_id),
         {:ok, _router} <- resolve_group_router_agent(group),
         do: :ok
  end

  def enqueue_group_router_im_provider_message(
        group_id,
        content,
        metadata,
        source_message_id,
        opts \\ []
      ) do
    with {:ok, group} <-
           SalixIM.QQTiming.measure("group_check", fn -> GroupDirectory.get_group(group_id) end),
         :ok <-
           validate_required_attrs(
             %{"source_message_id" => source_message_id},
             ["source_message_id"]
           ),
         :ok <-
           SalixIM.OperatorAudience.admit_inbound(
             group,
             metadata,
             trim(source_message_id)
           ),
         # An external Feishu, Lark or Telegram chat is answered by its own
         # Worker. Neither the Router nor a control command sees what it says.
         :none <- SalixIM.PrivacyCftRouter.take(group, metadata, trim(source_message_id), opts),
         # A `<salix-command>` block in what the SENDER TYPED is an instruction
         # to Salix, not agent input. Interception is here — the single funnel
         # every provider inbound crosses — so no provider can deliver such a
         # message as a prompt, and none can both execute and deliver it.
         #
         # It reads `opts[:command_text]` and never `content`: `content` is
         # Salix-composed and interpolates provider-supplied names (a Slack
         # display name, a new channel's name, a meeting summary), so scanning
         # it would let anyone who can pick a display name run commands on
         # every message they send. `:command_text` is a per-provider GRANT,
         # not merely "the text" — an ingress path passes it only for a human
         # message that addressed the bot and is not a receipt replay, and a
         # path that passes none cannot produce a command at all.
         :none <-
           SalixIM.QQTiming.measure("control_command", fn ->
             SalixIM.ControlCommand.intercept(
               group_id,
               Keyword.get(opts, :command_text),
               metadata,
               replayed?: Keyword.get(opts, :command_replayed?, false)
             )
           end) do
      deliver_router_provider_message(group_id, content, metadata, source_message_id, opts)
    end
  end

  defp deliver_router_provider_message(
         group_id,
         content,
         metadata,
         source_message_id,
         opts
       ) do
    with {:ok, group} <-
           SalixIM.QQTiming.measure("group_lookup", fn -> GroupDirectory.get_group(group_id) end),
         {:ok, router_agent} <-
           SalixIM.QQTiming.measure("router_lookup", fn -> resolve_group_router_agent(group) end),
         {:ok, staged_attachments, failed_attachments} <-
           SalixIM.QQTiming.measure("attachments", fn ->
             ProviderAttachments.stage(
               router_agent["agent_id"],
               Keyword.get(opts, :attachments, [])
             )
           end),
         {:ok, delivery} <-
           SalixIM.QQTiming.measure("delivery_payload", fn ->
             SalixIM.AgentDeliveryPayload.provider_router_delivery(
               group,
               router_agent,
               content,
               metadata,
               Keyword.put(opts, :source_message_id, source_message_id)
             )
           end) do
      agent_id = router_agent["agent_id"]

      pre_deliveries =
        opts
        |> Keyword.get(:pre_deliveries, [])
        |> List.wrap()
        |> Enum.filter(&is_map/1)
        |> with_channel_knowledge(group, router_agent, metadata, source_message_id, opts)

      model_content =
        router_model_content(delivery["content"], staged_attachments, failed_attachments)

      payload =
        %{
          content: model_content.content,
          trusted_attachment_refs: model_content.trusted_attachment_refs,
          session_id: get_in(delivery, ["participant_payload", "session_id"]),
          name: delivery["delivery_session_name"],
          billing_context: delivery["delivery_billing_context"],
          provider_reply_obligation: delivery["provider_reply_obligation"],
          trusted_origin: delivery["trusted_origin"],
          source_sent_at_ms: delivery["source_sent_at_ms"],
          # Provider messages are user input. The canonical role is required
          # by external-runtime admission (an external ROUTER is a legal
          # control-plane combination), and harmless for internal targets
          # (#870 review round 3).
          role: "user",
          platform_media: SalixIM.PlatformMessage.inbound_media(agent_id, staged_attachments),
          no_wake: context_only_router_input?(metadata),
          pre_deliveries: if(pre_deliveries == [], do: nil, else: pre_deliveries)
        }
        |> Enum.reject(fn {_key, value} -> is_nil(value) or value == "" or value == %{} end)
        |> Map.new()

      case SalixIM.RouterConversationInput.append_provider_input(
             group_id,
             source_message_id,
             payload,
             metadata
           ) do
        {:ok, appended} ->
          SalixIM.QQTiming.measure("inbound_status", fn ->
            SalixIM.PrivateChatStatus.record_inbound(
              group_id,
              metadata,
              source_message_id,
              agent_id,
              Map.get(payload, :session_id)
            )
          end)

          unless Map.get(payload, :no_wake) do
            SalixIM.LarkSuiteProgressCard.record_inbound(
              group_id,
              metadata,
              source_message_id,
              agent_id,
              Map.get(payload, :session_id),
              Keyword.get(opts, :trusted_source_text),
              Keyword.get(opts, :assigned)
            )
          end

          if Keyword.get(opts, :return_inserted?, false) do
            {:ok,
             %{
               status: :queued,
               inserted: is_map(appended) and Map.get(appended, "inserted") == true
             }}
          else
            {:ok, :queued}
          end

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  # A person's direct mention in a Slack, Feishu or Lark group chat also
  # carries that chat's own knowledge, within the combined 32 KiB
  # `pre_deliveries` cap: as many entries as fit. A full cap reads nothing.
  defp with_channel_knowledge(pre_deliveries, group, router_agent, metadata, source_id, opts) do
    bytes = fn list ->
      case Jason.encode(list) do
        {:ok, json} -> byte_size(json)
        {:error, _reason} -> :unbounded
      end
    end

    fits_one? = &(bytes.(pre_deliveries ++ [&1]) <= @max_pre_delivery_bytes)
    fits_many? = &(bytes.(pre_deliveries ++ &1) <= @max_pre_delivery_bytes)

    knowledge_opts =
      opts
      |> Keyword.put(:channel_knowledge_fits?, fits_one?)
      |> Keyword.put(:pre_deliveries_fits?, fits_many?)

    with false <- context_only_router_input?(metadata),
         true <- pre_deliveries == [] or bytes.(pre_deliveries) < @max_pre_delivery_bytes,
         [_ | _] = added <-
           SalixIM.GroupTriage.Knowledge.channel_pre_deliveries(
             group,
             router_agent,
             metadata,
             source_id,
             knowledge_opts
           ),
         true <- bytes.(pre_deliveries ++ added) <= @max_pre_delivery_bytes do
      pre_deliveries ++ added
    else
      _none -> pre_deliveries
    end
  end

  defp context_only_router_input?(metadata) do
    metadata["router_activation_mode"] == "context_only" and
      (metadata["event_type"] == "meeting.completed" or
         metadata["provider"] in ["api", "telegram"])
  end

  defp resolve_group_router_agent(group) do
    case trim(group["router_agent_id"]) do
      "" ->
        {:error, :router_not_configured}

      agent_id ->
        with {:ok, router_agent} <- GroupDirectory.get_agent(agent_id),
             :ok <- ensure_group_router_agent(group, router_agent) do
          {:ok, router_agent}
        end
    end
  end

  defp router_model_content(content, staged_attachments, failed_attachments) do
    blocks =
      ProviderConversationInput.content_with_attachments(
        staged_attachments,
        content,
        failed_attachments
      )

    refs = Enum.filter(blocks, &(&1["type"] in ["file", "image"]))

    %{
      content:
        if(refs == [] and failed_attachments == [], do: content, else: Jason.encode!(blocks)),
      trusted_attachment_refs: if(refs == [], do: nil, else: refs)
    }
  end

  # A Slack connection delivers to its Group's Router, or binds each thread to
  # a Task of the Group's Task agent (`inbound_tasks`, with the model those
  # Tasks run; none: the default Task model). A Worker bound before Workers
  # were retired stays bound until the connection changes. An update that
  # names neither keeps the current binding.
  defp resolve_slack_inbound(group, attrs, current \\ %{}) do
    current_tasks = current["inbound_tasks"]

    case attrs["inbound_tasks"] do
      %{} = tasks ->
        scope = %{tenant_id: group["tenant_id"], group_id: group["group_id"]}

        with {:ok, agent} <- slack_task_agent(scope),
             {:ok, model} <- slack_task_model(scope, tasks["model"]) do
          {:ok, agent, if(model, do: %{"model" => model}, else: %{})}
        end

      nil when is_map(current_tasks) ->
        if trim(attrs["inbound_agent_id"]) == "" do
          with {:ok, agent} <- resolve_connect_inbound_agent(group, current),
               do: {:ok, agent, current_tasks}
        else
          with {:ok, agent} <- resolve_slack_inbound_agent(group, attrs, current),
               do: {:ok, agent, nil}
        end

      nil ->
        with {:ok, agent} <- resolve_slack_inbound_agent(group, attrs, current),
             do: {:ok, agent, nil}

      _other ->
        {:error, {:bad_request, "inbound_tasks must be an object"}}
    end
  end

  defp slack_task_agent(scope) do
    with {:ok, agent_id} <- SalixIM.Ports.TaskCreate.task_worker(scope),
         {:ok, agent} <- GroupDirectory.get_agent(agent_id) do
      {:ok, agent}
    else
      {:error, :task_worker_required} -> {:error, :task_agent_unavailable}
      {:error, _reason} = error -> error
    end
  end

  defp slack_task_model(_scope, nil), do: {:ok, nil}

  defp slack_task_model(scope, choice) when is_map(choice),
    do: SalixIM.Ports.TaskCreate.session_model(Map.put(scope, :runs_on, nil), choice)

  defp slack_task_model(_scope, _choice),
    do: {:error, {:bad_request, "inbound_tasks.model must be an object"}}

  defp put_inbound_tasks(rec, nil), do: Map.delete(rec, "inbound_tasks")
  defp put_inbound_tasks(rec, tasks), do: Map.put(rec, "inbound_tasks", tasks)

  defp resolve_slack_inbound_agent(group, attrs, current) do
    inbound_agent_id =
      attrs
      |> Map.get("inbound_agent_id")
      |> nonblank(nonblank(current["inbound_agent_id"], group["router_agent_id"]))
      |> trim()

    cond do
      inbound_agent_id == "" ->
        {:error, {:bad_request, "inbound_agent_id is required"}}

      true ->
        with {:ok, agent} <- GroupDirectory.get_agent(inbound_agent_id),
             :ok <- validate_slack_inbound_agent(group, agent) do
          {:ok, agent}
        else
          {:error, :not_found} ->
            {:error, {:bad_request, "inbound_agent_id is not a group agent"}}

          {:error, {:bad_request, _}} = error ->
            error

          other ->
            other
        end
    end
  end

  defp validate_slack_inbound_agent(group, agent) do
    cond do
      trim(agent["group_id"]) != trim(group["group_id"]) ->
        {:error, {:bad_request, "inbound_agent_id is not a group agent"}}

      trim(agent["role"]) not in ["router", "worker"] ->
        {:error, {:bad_request, "inbound agent role must be router or worker"}}

      trim(agent["role"]) == "router" and trim(group["router_agent_id"]) == "" ->
        {:error, :router_not_configured}

      trim(agent["role"]) == "router" and
          trim(agent["agent_id"]) != trim(group["router_agent_id"]) ->
        {:error, {:bad_request, "router inbound agent must be the group router"}}

      true ->
        :ok
    end
  end

  def resolve_im_connect_inbound_agent(connect, attrs \\ %{})

  def resolve_im_connect_inbound_agent(%{"provider" => "slack"} = connect, attrs) do
    with {:ok, group} <- GroupDirectory.get_group(connect["group_id"]),
         {:ok, agent} <- resolve_slack_thread_or_connect_agent(group, connect, attrs) do
      {:ok, agent}
    end
  end

  def resolve_im_connect_inbound_agent(_connect, _attrs), do: {:error, :unsupported_provider}

  defp resolve_slack_thread_or_connect_agent(group, connect, attrs) do
    channel_id = trim(attrs["channel_id"])
    thread_ts = trim(attrs["thread_ts"])

    if channel_id != "" and thread_ts != "" do
      case SlackConversationIngress.get_thread_binding(
             group["group_id"],
             connect["connect_id"],
             channel_id,
             thread_ts
           ) do
        {:ok, binding} ->
          if SlackConversationIngress.task_thread_binding_record?(binding),
            do: resolve_connect_inbound_agent(group, connect),
            else: resolve_bound_slack_worker(group, binding)

        {:error, :not_found} ->
          resolve_connect_inbound_agent(group, connect)

        {:error, _} = error ->
          error
      end
    else
      resolve_connect_inbound_agent(group, connect)
    end
  end

  # A connection bound to Tasks delivers a new thread to the Group's Task
  # agent, resolved now: one bound by the release that retired Workers still
  # names the Worker it delivered to before.
  defp resolve_connect_inbound_agent(group, %{"inbound_tasks" => %{}}),
    do: slack_task_agent(%{tenant_id: group["tenant_id"], group_id: group["group_id"]})

  defp resolve_connect_inbound_agent(group, connect),
    do: resolve_slack_inbound_agent(group, %{}, connect)

  defp resolve_bound_slack_worker(group, binding) do
    with {:ok, agent} <- GroupDirectory.get_agent(binding["worker_agent_id"]),
         :ok <- validate_slack_inbound_agent(group, agent),
         true <- trim(agent["role"]) == "worker" do
      {:ok, agent}
    else
      false -> {:error, :invalid_slack_thread_binding}
      {:error, :not_found} -> {:error, :slack_thread_worker_not_found}
      {:error, _} = error -> error
    end
  end

  def update_wechat_im_context(group_id, connect_id, context_token, event_id) do
    context_token = trim(context_token)

    if context_token == "" do
      :ok
    else
      update_existing(Keys.ctl_im_connect(group_id, connect_id), fn rec ->
        rec
        |> Map.put("latest_context_token", context_token)
        |> Map.put("latest_context_message_id", trim(event_id))
        |> Map.put("updated_at", now())
      end)
      |> case do
        {:ok, _} -> :ok
        other -> other
      end
    end
  end

  @doc """
  Forgets the WeChat reply context a refused send used. `:ok` when this call
  forgot it, `:unchanged` when it was gone or a newer one had replaced it.
  """
  def clear_wechat_im_context(group_id, connect_id, expected_context_token) do
    expected = trim(expected_context_token)

    if expected == "" or trim(group_id) == "" or trim(connect_id) == "" do
      :unchanged
    else
      update_existing(Keys.ctl_im_connect(group_id, connect_id), fn rec ->
        if rec["provider"] == "wechat" and is_nil(rec["deleted_at"]) and
             is_nil(rec["disabled_at"]) and trim(rec["latest_context_token"]) == expected do
          rec
          |> Map.delete("latest_context_token")
          |> Map.delete("latest_context_message_id")
          |> Map.put("updated_at", now())
        else
          {:error, :context_replaced}
        end
      end)
      |> case do
        {:ok, _} -> :ok
        {:error, reason} when reason in [:not_found, :context_replaced] -> :unchanged
        other -> other
      end
    end
  end

  # The IM Connect owns unfinished polling work. Revision comparisons and the
  # pending head share one CAS object; a lease only reduces duplicate requests.
  # Never truncate a provider batch and then acknowledge its next cursor.
  def admit_wechat_poll(connect, messages, next_cursor) do
    pending = %{"messages" => messages, "next_cursor" => next_cursor}

    if is_list(messages) and length(messages) <= 100 and
         Enum.all?(messages, &is_map/1) and
         byte_size(Jason.encode!(pending)) <= 1_048_576 do
      update_wechat_poll(connect, fn current ->
        cond do
          is_map(current["pending_wechat_poll"]) ->
            {:unchanged, current}

          wechat_poll_revision(current) != wechat_poll_revision(connect) or
              current["updates_buf"] != connect["updates_buf"] ->
            {:error, :stale_wechat_poll}

          true ->
            current
            |> Map.put("wechat_poll_revision", wechat_poll_revision(current) + 1)
            |> Map.put("pending_wechat_poll", pending)
        end
      end)
    else
      {:error, :wechat_poll_batch_limit}
    end
  end

  def advance_wechat_poll(connect) do
    update_wechat_poll(connect, fn current ->
      if wechat_poll_revision(current) == wechat_poll_revision(connect) and
           is_map(current["pending_wechat_poll"]) do
        pending = current["pending_wechat_poll"]
        remaining = Enum.drop(pending["messages"], 1)

        current =
          current
          |> Map.put("wechat_poll_revision", wechat_poll_revision(current) + 1)
          |> Map.put("updated_at", now())

        if remaining == [] do
          current
          |> Map.put("updates_buf", pending["next_cursor"])
          |> Map.delete("pending_wechat_poll")
        else
          Map.put(current, "pending_wechat_poll", %{pending | "messages" => remaining})
        end
      else
        {:error, :stale_wechat_poll}
      end
    end)
  end

  def prepare_wechat_poll(connect, revision, context_token, event_id) do
    update_wechat_poll(connect, fn current ->
      if wechat_poll_revision(current) == revision and is_map(current["pending_wechat_poll"]) do
        if trim(context_token) == "" do
          {:unchanged, current}
        else
          current
          |> Map.put("latest_context_token", trim(context_token))
          |> Map.put("latest_context_message_id", trim(event_id))
        end
      else
        {:error, :stale_wechat_poll}
      end
    end)
    |> case do
      {:ok, _} -> :ok
      error -> error
    end
  end

  defp wechat_poll_revision(connect), do: connect["wechat_poll_revision"] || 0

  defp update_wechat_poll(connect, fun) do
    update_existing(Keys.ctl_im_connect(connect["group_id"], connect["connect_id"]), fn current ->
      if current["provider"] == "wechat" and is_nil(current["deleted_at"]) and
           is_nil(current["disabled_at"]),
         do: fun.(current),
         else: {:error, :not_found}
    end)
  end

  def update_telegram_im_offset(group_id, connect_id, offset) do
    update_existing(Keys.ctl_im_connect(group_id, connect_id), fn rec ->
      rec
      |> Map.put("updates_offset", num(offset))
      |> Map.put("updated_at", now())
    end)
    |> case do
      {:ok, _} -> :ok
      other -> other
    end
  end

  @doc """
  Records that Lark or Feishu refused a Lark or Feishu connect's app for want
  of `scope` (`SalixIM.Provider.Lark.API.missing_scope/1`), so the member
  sees which scope to give the app. A new scan that updates the app
  (`finish_lark_registration/5`) or new credentials clear it.
  """
  def note_missing_scope(%{"group_id" => group_id, "connect_id" => connect_id} = connect, scope)
      when is_binary(scope) and scope != "" do
    if scope in List.wrap(connect["missing_scopes"]) do
      :ok
    else
      update_existing(Keys.ctl_im_connect(group_id, connect_id), fn rec ->
        scopes = List.wrap(rec["missing_scopes"])

        if scope in scopes or length(scopes) >= 20 do
          {:unchanged, rec}
        else
          rec
          |> Map.put("missing_scopes", scopes ++ [scope])
          |> Map.put("updated_at", now())
        end
      end)
      |> case do
        {:ok, _} -> :ok
        other -> other
      end
    end
  end

  def note_missing_scope(_connect, _scope), do: :ok

  @doc """
  Records the Feishu or Lark installation's `tenant_key` on a connect that does
  not hold one yet (from `/tenant/v2/tenant/query` or a verified callback header).
  Never overwrites an existing `tenant_key`.
  """
  @spec note_lark_suite_tenant_key(map(), String.t()) :: :ok | {:error, term()}
  def note_lark_suite_tenant_key(
        %{"group_id" => group_id, "connect_id" => connect_id, "provider" => provider} = connect,
        tenant_key
      )
      when provider in ["feishu", "lark"] and is_binary(group_id) and is_binary(connect_id) and
             is_binary(tenant_key) do
    tenant_key = trim(tenant_key)

    cond do
      tenant_key == "" ->
        :ok

      trim(connect["tenant_key"]) != "" ->
        :ok

      true ->
        case CasRecord.update(
               Keys.ctl_im_connect(group_id, connect_id),
               fn rec ->
                 if trim(rec["tenant_key"]) != "" do
                   {:unchanged, rec}
                 else
                   rec
                   |> Map.put("tenant_key", tenant_key)
                   |> Map.put("updated_at", now())
                 end
               end,
               create: false,
               return_previous: true
             ) do
          {:ok, {previous, rec}} ->
            InstallationCache.changed(previous, rec)
            :ok

          :unchanged ->
            :ok

          {:error, :not_found} ->
            :ok

          other ->
            other
        end
    end
  end

  def note_lark_suite_tenant_key(_connect, _tenant_key), do: :ok

  def mark_im_connect_error(group_id, connect_id, message) do
    update_existing(Keys.ctl_im_connect(group_id, connect_id), fn rec ->
      rec
      |> Map.put("status", "error")
      |> Map.put("last_error", trim(message))
      |> Map.put("updated_at", now())
    end)
    |> case do
      {:ok, rec} ->
        if rec["provider"] == "wechat" do
          cleanup_stale_polled_index_keys([
            Keys.ctl_im_polled_connect(rec["connect_id"] || trim(connect_id))
          ])
        end

        :ok

      other ->
        other
    end
  end

  defp update_existing(key, fun) do
    case CasRecord.update(key, fun, create: false, return_previous: true) do
      {:ok, {previous, rec}} ->
        InstallationCache.changed(previous, rec)
        observe_search_connect(rec)

        if previous["provider"] == "slack" and previous["oauth_state"] != rec["oauth_state"] do
          delete_slack_oauth_state_index(previous["oauth_state"])
        end

        # A connect that became a socket connect. One whose index entry is
        # not written is found by the next start of the socket runtime.
        with {:error, reason} <- index_socket_connect(rec) do
          Logger.warning("socket connect not indexed",
            connect_id: rec["connect_id"],
            reason: inspect(reason)
          )
        end

        {:ok, rec}

      error ->
        error
    end
  end

  # The owner repairs this projection during its existing mirror-discovery page.
  defp observe_search_connect(connect), do: observe_search_connects([connect])

  defp observe_search_connects(connects) do
    connects
    |> Enum.filter(&(&1["provider"] == "slack"))
    |> Enum.map(fn connect ->
      connect
      |> Map.take(~w(tenant_id group_id connect_id connect_generation workspace_id))
      |> Map.put("active", message_search_connect_active?(connect))
    end)
    |> Enum.chunk_every(200)
    |> Enum.each(&SalixStore.SlackSearchCatalog.remember_connects/1)

    :ok
  end

  # ---- projection helpers ----

  defp tool_visible_connect?(%{"provider" => "slack"} = rec),
    do:
      trim(rec["workspace_id"]) != "" and trim(rec["bot_token"]) != "" and
        num(rec["oauth_completed_at"]) > 0

  defp tool_visible_connect?(%{"provider" => "telegram"} = rec),
    do:
      rec["status"] == "connected" and trim(rec["bot_token"]) != "" and
        (trim(rec["bot_user_id"]) != "" or trim(rec["bot_username"]) != "")

  defp tool_visible_connect?(%{"provider" => "imessage"} = rec),
    do: rec["status"] == "connected" and SalixIM.Provider.IMessage.current_transport?(rec)

  defp tool_visible_connect?(%{"provider" => "feishu"} = rec),
    do:
      rec["status"] == "connected" and trim(rec["app_id"]) != "" and
        feishu_tenant_app_configured?(rec)

  defp tool_visible_connect?(%{"provider" => "wechat"} = rec),
    do:
      rec["status"] == "connected" and trim(rec["wechat_id"]) != "" and
        trim(rec["token"]) != "" and trim(rec["base_url"]) != ""

  defp tool_visible_connect?(%{"provider" => "qq"} = rec),
    do:
      rec["status"] == "connected" and trim(rec["app_id"]) != "" and
        trim(rec["app_secret"]) != ""

  defp tool_visible_connect?(%{"provider" => "wecom"} = rec),
    do:
      rec["status"] == "connected" and trim(rec["app_id"]) != "" and
        trim(rec["app_secret"]) != ""

  defp tool_visible_connect?(%{"provider" => "line"} = rec),
    do:
      rec["status"] == "connected" and trim(rec["app_id"]) != "" and
        trim(rec["channel_access_token"]) != ""

  defp tool_visible_connect?(%{"provider" => "lark"} = rec),
    do:
      rec["status"] == "connected" and trim(rec["app_id"]) != "" and
        trim(rec["app_secret"]) != ""

  defp tool_visible_connect?(%{"provider" => "voice"} = rec), do: rec["status"] == "connected"
  defp tool_visible_connect?(%{"provider" => "signal"} = rec), do: rec["status"] == "connected"

  defp tool_visible_connect?(_), do: false

  defp tool_connect_visible_to_agent?(
         %{"provider" => "slack"} = rec,
         agent_id,
         router_agent_id,
         agent_role
       ) do
    bound_agent_id = trim(rec["inbound_agent_id"])
    effective_bound_agent_id = nonblank(bound_agent_id, router_agent_id)

    cond do
      agent_id == "" -> true
      effective_bound_agent_id == "" -> false
      effective_bound_agent_id != router_agent_id -> false
      # A router-bound Slack connect is the group's canonical Slack API
      # surface: the router owns it fully, and workers may reach it for the
      # provider's read-only operations (the dispatch fence rejects the rest).
      # Worker-bound connects stay ingress-only and tool-invisible.
      agent_role == "worker" -> true
      true -> agent_id == router_agent_id
    end
  end

  # A Feishu connect belongs to the Group, not to one agent. Workers reach it
  # for the read and cloud-document operations; the dispatch fence rejects
  # the rest.
  defp tool_connect_visible_to_agent?(%{"provider" => "feishu"}, agent_id, router_agent_id, role) do
    cond do
      agent_id == "" -> true
      router_agent_id == "" -> false
      role == "worker" -> true
      true -> agent_id == router_agent_id
    end
  end

  # A Lark connect belongs to the Group in the same way. Workers reach it for
  # the read, cloud document and Minutes operations; the dispatch fence
  # rejects the rest.
  defp tool_connect_visible_to_agent?(%{"provider" => "lark"}, agent_id, router_agent_id, role) do
    cond do
      agent_id == "" -> true
      router_agent_id == "" -> false
      role == "worker" -> true
      true -> agent_id == router_agent_id
    end
  end

  # Every other connect belongs to the Group as well. Workers reach it for
  # the provider's read operations; the dispatch fence rejects the rest.
  defp tool_connect_visible_to_agent?(_rec, agent_id, router_agent_id, agent_role) do
    cond do
      agent_id == "" -> true
      router_agent_id == "" -> false
      agent_role == "worker" -> true
      true -> agent_id == router_agent_id
    end
  end

  defp tool_connect_summary(%{"provider" => "slack"} = rec) do
    %{
      "connect_id" => rec["connect_id"],
      "provider" => "slack",
      "workspace_id" => rec["workspace_id"],
      "workspace_name" => rec["workspace_name"] || "",
      "oauth_bot_scopes" => slack_scope_projection(rec)
    }
    |> put_optional_nonblank("enterprise_id", rec["enterprise_id"])
  end

  defp tool_connect_summary(%{"provider" => "telegram"} = rec) do
    %{
      "connect_id" => rec["connect_id"],
      "provider" => "telegram"
    }
    |> put_optional_nonblank("bot_user_id", rec["bot_user_id"])
    |> put_optional_nonblank("bot_username", rec["bot_username"])
  end

  defp tool_connect_summary(%{"provider" => "imessage"} = rec) do
    Map.take(rec, ["connect_id", "provider", "bot_user_id", "bot_display_name"])
  end

  defp tool_connect_summary(%{"provider" => "wechat"} = rec) do
    %{
      "connect_id" => rec["connect_id"],
      "provider" => "wechat"
    }
    |> put_optional_nonblank("wechat_id", rec["wechat_id"])
  end

  defp tool_connect_summary(%{"provider" => "feishu"} = rec) do
    %{
      "connect_id" => rec["connect_id"],
      "provider" => "feishu"
    }
    |> put_optional_nonblank("app_name", rec["app_name"])
    |> put_optional_nonblank("tenant_key", rec["tenant_key"])
  end

  defp tool_connect_summary(%{"provider" => "qq"} = rec) do
    %{
      "connect_id" => rec["connect_id"],
      "provider" => "qq"
    }
    |> put_optional_nonblank("bot_username", rec["bot_username"])
  end

  defp tool_connect_summary(%{"provider" => "line"} = rec) do
    %{
      "connect_id" => rec["connect_id"],
      "provider" => "line"
    }
    |> put_optional_nonblank("bot_display_name", rec["bot_display_name"])
    |> put_optional_nonblank("bot_username", rec["bot_username"])
  end

  defp tool_connect_summary(%{"provider" => "lark"} = rec) do
    %{
      "connect_id" => rec["connect_id"],
      "provider" => "lark"
    }
    |> put_optional_nonblank("app_name", rec["app_name"])
  end

  defp tool_connect_summary(rec),
    do: %{"connect_id" => rec["connect_id"], "provider" => rec["provider"]}

  defp im_connect_public(%{"provider" => "slack"} = rec), do: slack_connect_public(rec)
  defp im_connect_public(%{"provider" => "feishu"} = rec), do: feishu_connect_public(rec)
  defp im_connect_public(%{"provider" => "qq"} = rec), do: qq_connect_public(rec)
  defp im_connect_public(%{"provider" => "lark"} = rec), do: lark_connect_public(rec)
  defp im_connect_public(%{"provider" => "line"} = rec), do: line_connect_public(rec)
  defp im_connect_public(%{"provider" => "wecom"} = rec), do: wecom_connect_public(rec)
  defp im_connect_public(%{"provider" => "voice"} = rec), do: SalixIM.VoiceConnects.public(rec)
  defp im_connect_public(%{"provider" => "signal"} = rec), do: SalixIM.SignalConnects.public(rec)

  defp im_connect_public(rec) do
    rec
    |> Map.take([
      "connect_id",
      "tenant_id",
      "group_id",
      "provider",
      "app_name",
      "app_id",
      "tenant_key",
      "client_id",
      "workspace_id",
      "workspace_name",
      "enterprise_id",
      "owner_user_id",
      "bot_user_id",
      "bot_username",
      "bot_display_name",
      "allowed_chat_ids",
      "can_read_all_group_messages",
      "webhook_url",
      "status",
      "last_error",
      "connected_at",
      "disabled_at",
      "created_at",
      "updated_at"
    ])
    |> Map.put("bot_token_configured", trim(rec["bot_token"]) != "")
    |> Map.put("trusted_internal_chat_ids", List.wrap(rec["trusted_internal_chat_ids"]))
  end

  defp wecom_connect_public(rec) do
    rec
    |> Map.take([
      "connect_id",
      "tenant_id",
      "group_id",
      "provider",
      "app_id",
      "status",
      "last_error",
      "connected_at",
      "disabled_at",
      "created_at",
      "updated_at"
    ])
    |> Map.put("app_secret_configured", trim(rec["app_secret"]) != "")
  end

  defp qq_connect_public(rec) do
    rec
    |> Map.take([
      "connect_id",
      "tenant_id",
      "group_id",
      "provider",
      "app_id",
      "bot_user_id",
      "bot_username",
      "webhook_url",
      "status",
      "last_error",
      "connected_at",
      "disabled_at",
      "created_at",
      "updated_at"
    ])
    |> Map.put("app_secret_configured", trim(rec["app_secret"]) != "")
    |> Map.put("command_menu", SalixIM.Provider.QQ.Menu.shortcuts(rec))
    |> Map.put("command_menu_sync", rec["command_menu_sync"] || %{})
  end

  defp line_connect_public(rec) do
    rec
    |> Map.take([
      "connect_id",
      "tenant_id",
      "group_id",
      "provider",
      "bot_user_id",
      "bot_username",
      "bot_display_name",
      "managed_by",
      "managed_peer_id",
      "runtime_mode",
      "status",
      "last_error",
      "connected_at",
      "disabled_at",
      "created_at",
      "updated_at"
    ])
    |> Map.put("channel_secret_configured", trim(rec["channel_secret"]) != "")
    |> Map.put("channel_access_token_configured", trim(rec["channel_access_token"]) != "")
  end

  defp lark_connect_public(rec) do
    rec
    |> Map.take([
      "connect_id",
      "connect_generation",
      "coverage_config_version",
      "tenant_id",
      "group_id",
      "provider",
      "app_id",
      "app_name",
      "bot_open_id",
      "webhook_url",
      "owner_only",
      "owner_open_id",
      "status",
      "last_error",
      "connected_at",
      "disabled_at",
      "created_at",
      "updated_at"
    ])
    |> Map.put("events", lark_events(rec))
    |> Map.put("missing_scopes", List.wrap(rec["missing_scopes"]))
    |> Map.put("app_secret_configured", trim(rec["app_secret"]) != "")
    |> Map.put("verification_token_configured", trim(rec["verification_token"]) != "")
    |> Map.put("encrypt_key_configured", trim(rec["encrypt_key"]) != "")
    |> put_member_fields(rec)
    |> put_audience_exemption_fields(rec)
  end

  defp feishu_connect_public(rec) do
    app = feishu_tenant_app_for_connect(rec)

    rec
    |> Map.take([
      "connect_id",
      "connect_generation",
      "coverage_config_version",
      "tenant_id",
      "group_id",
      "provider",
      "app_name",
      "app_id",
      "tenant_key",
      "bot_open_id",
      "webhook_url",
      "owner_only",
      "owner_open_id",
      "status",
      "last_error",
      "connected_at",
      "disabled_at",
      "created_at",
      "updated_at"
    ])
    |> Map.put("events", lark_events(rec))
    |> Map.put("missing_scopes", List.wrap(rec["missing_scopes"]))
    |> Map.put("app_secret_configured", trim(app["app_secret"]) != "")
    |> Map.put("verification_token_configured", trim(app["verification_token"]) != "")
    |> Map.put("encrypt_key_configured", trim(app["encrypt_key"]) != "")
    |> put_member_fields(rec)
    |> put_audience_exemption_fields(rec)
  end

  defp slack_connect_public(rec) do
    rec
    |> Map.take([
      "connect_id",
      "tenant_id",
      "group_id",
      "provider",
      "app_name",
      "app_id",
      "client_id",
      "workspace_id",
      "workspace_name",
      "enterprise_id",
      "owner_user_id",
      "bot_id",
      "bot_user_id",
      "bot_username",
      "inbound_agent_id",
      "inbound_tasks",
      "approved_channel_id",
      "approved_channel_name",
      "oauth_completed_at",
      "disabled_at",
      "created_at",
      "updated_at"
    ])
    |> Map.put("oauth_bot_scopes", slack_scope_projection(rec))
    |> Map.put("triage_enabled", rec["triage_enabled"] == true)
    |> Map.put("auto_join_public_channels", slack_auto_join_public_channels?(rec))
    |> Map.put("client_secret_configured", trim(rec["client_secret"]) != "")
    |> Map.put("signing_secret_configured", trim(rec["signing_secret"]) != "")
    |> Map.put("oauth_url", slack_oauth_url(rec))
    |> put_member_fields(rec)
    |> put_audience_exemption_fields(rec)
  end

  defp put_audience_exemption_fields(public, rec) do
    public
    |> Map.put("trusted_internal_chat_ids", List.wrap(rec["trusted_internal_chat_ids"]))
    |> Map.put("trusted_external_user_ids", List.wrap(rec["trusted_external_user_ids"]))
  end

  # Whose people the connect's people are (`SalixIM.ProviderConnects.Members`).
  defp put_member_fields(public, rec) do
    public
    |> Map.put("member_scope", Members.member_scope(rec))
    |> Map.put("member_grants", Members.member_grants(rec))
  end

  @doc false
  def slack_oauth_url(rec) do
    scopes = SlackScopes.bot()

    scopes =
      if SalixIM.SlackCommands.list(rec) == [],
        do: scopes,
        else: Enum.uniq(scopes ++ ["commands"])

    URI.encode_query(%{
      "client_id" => trim(rec["client_id"]),
      "scope" => Enum.join(scopes, ","),
      "redirect_uri" => public_base_url() <> "/v1/im/slack/oauth/callback",
      "state" => trim(rec["oauth_state"])
    })
    |> then(&("https://slack.com/oauth/v2/authorize?" <> &1))
  end

  defp validate_telegram_bot_token(token) do
    token = trim(token)

    if token == "" do
      {:error, {:bad_request, "bot_token is required"}}
    else
      base =
        :salix_im
        |> SystemsRuntime.get_env(:telegram_api_base_url, "https://api.telegram.org")
        |> trim()
        |> default_base("https://api.telegram.org")

      case Req.get("#{base}/bot#{token}/getMe", retry: false) do
        {:ok, %{status: status, body: %{"ok" => true, "result" => bot}}}
        when status in 200..299 and is_map(bot) ->
          {:ok, bot}

        {:ok, %{body: %{"ok" => false, "description" => desc}}} ->
          {:error, {:bad_request, "Telegram getMe failed: #{desc}"}}

        {:ok, %{status: status}} ->
          {:error, {:bad_request, "Telegram getMe failed: HTTP #{status}"}}

        {:error, reason} ->
          {:error, {:bad_request, "Telegram getMe failed: #{inspect(reason)}"}}
      end
    end
  end

  # Where a Feishu connect's App Secret is: an app made by a scan owns it, as a
  # Lark connect does, so a tenant can scan several. Its events come through
  # the long connection, so it has no token or key. Any other connect takes
  # its secrets from the tenant Feishu-app store (`resolve_feishu_bot_secrets/2`).
  # Returns the attrs with the secret to use, and the secret the connect owns
  # ("" for none).
  defp feishu_connect_secrets(tenant_id, current, attrs) do
    given = trim(attrs["app_secret"])
    owned = trim(current["app_secret"])
    socket? = lark_events(Map.merge(Map.take(current, ["events"]), attrs)) == "socket"

    cond do
      given != "" and socket? ->
        with :ok <- reject_feishu_connect_secrets(Map.delete(attrs, "app_secret")),
             do: {:ok, attrs, given}

      owned != "" ->
        with :ok <- reject_feishu_connect_secrets(attrs),
             do: {:ok, Map.put(attrs, "app_secret", owned), owned}

      true ->
        with :ok <- reject_feishu_connect_secrets(attrs),
             {:ok, attrs} <- resolve_feishu_bot_secrets(tenant_id, attrs),
             do: {:ok, attrs, ""}
    end
  end

  defp put_own_feishu_secret(rec, ""), do: Map.delete(rec, "app_secret")
  defp put_own_feishu_secret(rec, secret), do: Map.put(rec, "app_secret", secret)

  # Feishu bot secrets of any connect but one made by a scan live only in the
  # tenant Feishu-app store. Those connect records carry app identity and
  # webhook status; they never own app_secret, verification_token, or
  # encrypt_key.
  defp reject_feishu_connect_secrets(attrs) do
    case Enum.find(["app_secret", "verification_token", "encrypt_key"], &(trim(attrs[&1]) != "")) do
      nil ->
        :ok

      field ->
        {:error,
         {:bad_request,
          "#{field} is managed by the tenant Feishu app store and must not be sent to the Feishu connect API"}}
    end
  end

  defp resolve_feishu_bot_secrets(tenant_id, attrs) do
    app_id = trim(attrs["app_id"])

    cond do
      app_id == "" ->
        # Let validate_feishu_credentials/2 surface the "app_id is required" error.
        {:ok, attrs}

      true ->
        case tenant_feishu_app(tenant_id, app_id) do
          {:ok, app} ->
            case trim(app["app_id"]) do
              tenant_app_id when tenant_app_id in ["", app_id] ->
                {:ok,
                 attrs
                 |> Map.put("app_secret", trim(app["app_secret"]))
                 |> Map.put("verification_token", trim(app["verification_token"]))
                 |> Map.put("encrypt_key", trim(app["encrypt_key"]))}

              _other ->
                {:error,
                 {:bad_request,
                  "Feishu tenant app_id does not match the connect app_id. Update the tenant Feishu app first."}}
            end

          :none ->
            {:error,
             {:bad_request,
              "Feishu app secret is not configured. Configure the tenant Feishu app first."}}

          {:error, reason} ->
            {:error,
             {:bad_request,
              "The tenant Feishu app store is unavailable (#{inspect(reason)}). Retry once it recovers."}}
        end
    end
  end

  # Read the tenant Feishu-app store through the provider app port.
  # Returns `{:ok, app_map}` (string-keyed) when configured, `:none` otherwise.
  defp tenant_feishu_app(tenant_id, app_id) do
    case trim(tenant_id) do
      "" -> :none
      tenant_id -> ProviderAppStore.get_feishu_tenant_app(tenant_id, trim(app_id))
    end
  end

  defp feishu_tenant_app(tenant_id, app_id) do
    case tenant_feishu_app(tenant_id, app_id) do
      {:ok, app} when is_map(app) -> app
      _ -> %{}
    end
  end

  defp feishu_tenant_app_configured?(rec) do
    rec
    |> feishu_tenant_app_for_connect()
    |> Map.get("app_secret")
    |> trim()
    |> Kernel.!=("")
  end

  # A connect made by a scan is its own app (`feishu_connect_secrets/3`).
  defp feishu_tenant_app_for_connect(%{"app_secret" => secret} = rec)
       when is_binary(secret) and secret != "",
       do: %{"app_id" => trim(rec["app_id"]), "app_secret" => secret}

  defp feishu_tenant_app_for_connect(rec) do
    app = feishu_tenant_app(rec["tenant_id"], rec["app_id"])
    connect_app_id = trim(rec["app_id"])

    case trim(app["app_id"]) do
      "" -> app
      app_id when app_id == connect_app_id -> app
      _ -> %{}
    end
  end

  defp validate_feishu_credentials(app_id, app_secret) do
    app_id = trim(app_id)
    app_secret = trim(app_secret)

    cond do
      app_id == "" ->
        {:error, {:bad_request, "app_id is required"}}

      app_secret == "" ->
        {:error, {:bad_request, "app_secret is required"}}

      true ->
        base = feishu_api_base()

        case Req.post(
               "#{base}/auth/v3/tenant_access_token/internal",
               [json: %{"app_id" => app_id, "app_secret" => app_secret}, retry: false] ++
                 SalixStore.OAuth.Adapters.LarkSuite.auth_timeouts()
             ) do
          {:ok, %{status: status, body: %{"code" => 0, "tenant_access_token" => token}}}
          when status in 200..299 and is_binary(token) and token != "" ->
            {:ok, token}

          {:ok, %{body: %{"code" => code, "msg" => msg}}} ->
            {:error, {:bad_request, "Feishu credential validation failed: #{code} #{msg}"}}

          {:ok, %{status: status}} ->
            {:error, {:bad_request, "Feishu credential validation failed: HTTP #{status}"}}

          {:error, reason} ->
            {:error, {:bad_request, "Feishu credential validation failed: #{inspect(reason)}"}}
        end
    end
  end

  defp feishu_api_base do
    :salix_im
    |> SystemsRuntime.get_env(:feishu_api_base_url, "https://open.feishu.cn/open-apis")
    |> trim()
    |> default_base("https://open.feishu.cn/open-apis")
  end

  defp fetch_feishu_bot_info(token) do
    token = trim(token)

    if token == "" do
      %{open_id: "", app_name: ""}
    else
      case Req.get(
             "#{feishu_api_base()}/bot/v3/info",
             [headers: [{"authorization", "Bearer #{token}"}], retry: false] ++
               SalixStore.OAuth.Adapters.LarkSuite.auth_timeouts()
           ) do
        {:ok, %{status: status, body: %{"code" => 0, "bot" => %{"open_id" => open_id} = bot}}}
        when status in 200..299 ->
          %{open_id: trim(open_id), app_name: trim(bot["app_name"])}

        _ ->
          %{open_id: "", app_name: ""}
      end
    end
  rescue
    _ -> %{open_id: "", app_name: ""}
  end

  defp fetch_feishu_tenant_key(token) do
    token = trim(token)

    if token == "" do
      ""
    else
      case Req.get(
             "#{feishu_api_base()}/tenant/v2/tenant/query",
             [headers: [{"authorization", "Bearer #{token}"}], retry: false] ++
               SalixStore.OAuth.Adapters.LarkSuite.auth_timeouts(3_000)
           ) do
        {:ok,
         %{
           status: status,
           body: %{"code" => 0, "data" => %{"tenant" => %{"tenant_key" => tenant_key}}}
         }}
        when status in 200..299 ->
          trim(tenant_key)

        _ ->
          ""
      end
    end
  rescue
    _ -> ""
  end

  defp lark_api_base do
    :salix_im
    |> SystemsRuntime.get_env(:lark_api_base_url, "https://open.larksuite.com/open-apis")
    |> trim()
    |> default_base("https://open.larksuite.com/open-apis")
  end

  defp fetch_lark_tenant_key(attrs) do
    connect = %{
      "app_id" => trim(attrs["app_id"]),
      "app_secret" => trim(attrs["app_secret"])
    }

    with {:ok, token} <- SalixIM.Provider.Lark.API.tenant_access_token(connect),
         {:ok,
          %{
            status: status,
            body: %{"code" => 0, "data" => %{"tenant" => %{"tenant_key" => tenant_key}}}
          }}
         when status in 200..299 <-
           Req.get(
             "#{lark_api_base()}/tenant/v2/tenant/query",
             [headers: [{"authorization", "Bearer #{token}"}], retry: false] ++
               SalixStore.OAuth.Adapters.LarkSuite.auth_timeouts(3_000)
           ) do
      trim(tenant_key)
    else
      _ -> ""
    end
  rescue
    _ -> ""
  end

  defp default_base("", fallback), do: fallback
  defp default_base(base, _fallback), do: String.trim_trailing(base, "/")

  defp create_secret_connect(
         tenant_id,
         group_id,
         provider,
         attrs,
         required,
         put_fields,
         opts \\ []
       ) do
    with {:ok, _group} <- GroupDirectory.get_group(group_id, tenant_id),
         :ok <- validate_required_attrs(attrs, required) do
      now = now()
      connect_id = Ids.new_connect_id()
      identity = Keyword.get(opts, :identity)

      rec =
        %{
          "connect_id" => connect_id,
          "tenant_id" => tenant_id,
          "group_id" => group_id,
          "provider" => provider,
          "created_at" => now,
          "updated_at" => now
        }
        |> put_fields.()

      # A provider whose connects a runtime finds through an index of its
      # own writes the entry before the connect.
      index = Keyword.get(opts, :index, fn _rec -> :ok end)

      with :ok <- ProviderIdentity.reserve(identity, tenant_id, group_id, connect_id),
           :ok <- index_socket_connect(rec),
           :ok <- index.(rec),
           {:ok, rec} <- CasRecord.create(Keys.ctl_im_connect(group_id, connect_id), rec) do
        InstallationCache.changed(rec)
        {:ok, im_connect_public(rec)}
      else
        other ->
          _ = ProviderIdentity.release(identity, connect_id)
          other
      end
    end
  end

  defp update_secret_connect(
         tenant_id,
         group_id,
         connect_id,
         provider,
         attrs,
         required,
         put_fields
       ) do
    with {:ok, _group} <- GroupDirectory.get_group(group_id, tenant_id),
         :ok <- validate_required_attrs(attrs, required),
         {:ok, current} <- get_active_or_disabled_connect(group_id, connect_id),
         true <- current["tenant_id"] == tenant_id and current["provider"] == provider do
      update_existing(Keys.ctl_im_connect(group_id, connect_id), fn rec ->
        rec
        |> put_fields.()
        |> fence_observed_coverage_identity(rec)
        |> Map.put("updated_at", now())
      end)
      |> public_result()
    else
      false -> {:error, :not_found}
      other -> other
    end
  end

  defp fence_observed_coverage_identity(%{"provider" => provider} = next, previous)
       when provider in ["qq", "telegram", "wecom"] do
    identity = if provider == "telegram", do: "bot_user_id", else: "app_id"

    if next[identity] == previous[identity] do
      next
    else
      next
      |> Map.put("connect_generation", ULID.generate(previous["connect_generation"]))
      |> Map.put("coverage_identity_started_at", now())
    end
  end

  defp fence_observed_coverage_identity(next, _previous), do: next

  defp get_active_or_disabled_connect(group_id, connect_id) do
    case CasRecord.get(Keys.ctl_im_connect(group_id, trim(connect_id))) do
      {:ok, rec} -> if rec["deleted_at"], do: {:error, :not_found}, else: {:ok, rec}
      other -> other
    end
  end

  defp set_im_connect_disabled(tenant_id, group_id, connect_id, disabled?, opts \\ []) do
    with {:ok, _group} <- GroupDirectory.get_group(group_id, tenant_id),
         {:ok, rec} <- get_active_or_disabled_connect(group_id, connect_id),
         true <- rec["tenant_id"] == tenant_id do
      triage_provider? = rec["provider"] in SalixIM.GroupTriage.Adapter.providers()

      maybe_with_slack_authority_write(rec, fn ->
        update_existing(Keys.ctl_im_connect(group_id, connect_id), fn current ->
          currently_disabled? = not is_nil(current["disabled_at"])

          if currently_disabled? == disabled? do
            # Same-state call: NEVER bump knowledge_resync_epoch. If
            # knowledge_resync_pending is true, keep the existing epoch so the
            # caller resumes PG resync + conditional unlock; otherwise true no-op.
            {:unchanged, current}
          else
            current =
              if disabled? do
                current
                |> Map.put("disabled_at", now())
                |> maybe_revoke_disabled_slack_triage()
              else
                Map.delete(current, "disabled_at")
              end

            current =
              if triage_provider? do
                next_epoch =
                  case current["knowledge_resync_epoch"] do
                    n when is_integer(n) and n >= 0 -> n + 1
                    _ -> 1
                  end

                current
                |> Map.put("knowledge_resync_epoch", next_epoch)
                |> Map.put("knowledge_resync_pending", true)
              else
                current
              end

            Map.put(current, "updated_at", now())
          end
        end)
        |> case do
          {:ok, updated} ->
            epoch = updated["knowledge_resync_epoch"]

            if triage_provider? and updated["knowledge_resync_pending"] == true and
                 is_integer(epoch) and epoch > 0 do
              run_connect_knowledge_resync(
                tenant_id,
                group_id,
                updated["provider"],
                connect_id,
                epoch,
                not is_nil(updated["disabled_at"]),
                opts
              )
            else
              :ok
            end

          other ->
            other
        end
      end)
    else
      false -> {:error, :not_found}
      other -> other
    end
  end

  defp run_connect_knowledge_resync(
         tenant_id,
         group_id,
         provider,
         connect_id,
         epoch,
         disabled?,
         opts
       ) do
    resync_fn =
      Keyword.get(opts, :resync_fn, fn t_id, prov, c_id, ep ->
        SalixIM.GroupTriage.store(prov).resync_connect_authority(t_id, prov, c_id, ep, opts)
      end)

    case resync_fn.(tenant_id, provider, connect_id, epoch) do
      {:ok, status} when status in [:applied, :already_applied, :noop] ->
        if disabled? do
          :ok
        else
          unlock_connect_knowledge_resync(group_id, connect_id, epoch, opts)
        end

      {:ok, :stale_epoch} ->
        :ok

      {:error, _reason} = error ->
        error
    end
  end

  @doc false
  def unlock_connect_knowledge_resync(group_id, connect_id, epoch, opts \\ [])
      when is_binary(group_id) and is_binary(connect_id) and is_integer(epoch) and epoch > 0 do
    key = Keys.ctl_im_connect(group_id, connect_id)
    cas_opts = [create: false] ++ Keyword.take(opts, [:store, :attempts])

    case CasRecord.update(
           key,
           fn
             %{} = current ->
               # Condition strictly inside CAS callback after each re-read so
               # 412 / ambiguous-result retries re-check fresh state and a stale
               # retry can NEVER unlock a newer disable or higher epoch.
               if current["knowledge_resync_epoch"] == epoch and
                    is_nil(current["disabled_at"]) and
                    is_nil(current["deleted_at"]) do
                 current
                 |> Map.put("knowledge_resync_pending", false)
                 |> Map.put("updated_at", now())
               else
                 {:unchanged, current}
               end
           end,
           cas_opts
         ) do
      {:ok, _updated} -> :ok
      {:error, _reason} = error -> error
    end
  end

  defp maybe_revoke_disabled_slack_triage(%{"provider" => "slack"} = rec) do
    if rec["triage_enabled"] == true do
      rec
      |> establish_slack_triage_generation_if_missing()
      |> maybe_rotate_slack_triage_activation(false)
      |> Map.put("triage_enabled", false)
    else
      rec
    end
  end

  defp maybe_revoke_disabled_slack_triage(rec), do: rec

  defp maybe_rotate_slack_triage_activation(rec, false) do
    if rec["triage_enabled"] == true,
      do: Map.put(rec, "triage_activation_generation", ULID.generate()),
      else: rec
  end

  defp maybe_with_slack_authority_write(_rec, fun), do: fun.()

  defp public_result({:ok, rec}), do: {:ok, im_connect_public(rec)}
  defp public_result(other), do: other

  defp validate_required_attrs(attrs, required) do
    case Enum.find(required, &(trim(attrs[&1]) == "")) do
      nil -> :ok
      field -> {:error, {:bad_request, "#{field} is required"}}
    end
  end

  defp maybe_reset_slack_oauth(rec, nil), do: rec

  defp maybe_reset_slack_oauth(rec, new_oauth_state) when is_binary(new_oauth_state) do
    rec
    |> Map.put("oauth_state", new_oauth_state)
    |> Map.put("oauth_completed_at", 0)
    |> Map.put("triage_enabled", false)
    |> Map.delete("approved_channel_id")
    # The name is only ever a label for the id; it must not outlive it.
    |> Map.delete("approved_channel_name")
    |> establish_or_rotate_slack_triage_generation()
    |> Map.drop([
      "bot_token",
      "bot_id",
      "bot_user_id",
      "bot_username",
      "workspace_id",
      "workspace_name",
      "workspace_url",
      "enterprise_id",
      "owner_user_id",
      "granted_bot_scopes",
      "granted_bot_scopes_generation"
    ])
  end

  defp put_optional_slack_workspace_url(rec, raw_url) do
    case SlackPermalink.normalize_workspace_url(raw_url) do
      url when is_binary(url) -> Map.put(rec, "workspace_url", url)
      nil -> Map.delete(rec, "workspace_url")
    end
  end

  defp maybe_put_slack_workspace_url(rec, raw_url) do
    case SlackPermalink.normalize_workspace_url(raw_url) do
      url when is_binary(url) -> Map.put(rec, "workspace_url", url)
      nil -> rec
    end
  end

  defp put_slack_scope_snapshot(rec, oauth) do
    case normalize_scope_list(if(is_map(oauth), do: oauth["granted_bot_scopes"])) do
      {:ok, scopes} ->
        rec
        |> Map.put("granted_bot_scopes", scopes)
        |> Map.put("granted_bot_scopes_generation", rec["connect_generation"])

      :error ->
        # Reauthorization replaces the installation evidence. Never carry a
        # prior token's scope snapshot into a completion that supplied none or
        # malformed evidence.
        rec
        |> Map.delete("granted_bot_scopes")
        |> Map.delete("granted_bot_scopes_generation")
    end
  end

  defp slack_scope_projection(rec) do
    generation_matches? =
      trim(rec["connect_generation"]) != "" and
        rec["granted_bot_scopes_generation"] == rec["connect_generation"]

    case {generation_matches?, rec["granted_bot_scopes"]} do
      {true, scopes} when is_list(scopes) ->
        case normalize_scope_list(scopes) do
          {:ok, normalized} ->
            %{
              "status" => "known",
              "scopes" => normalized,
              "observed_at" => rec["oauth_completed_at"]
            }

          :error ->
            %{"status" => "unknown"}
        end

      _missing_stale_or_invalid ->
        %{
          "status" => "unknown"
        }
    end
  end

  defp normalize_scope_list(scopes) when is_list(scopes) do
    if scopes != [] and
         Enum.all?(scopes, &(is_binary(&1) and Regex.match?(~r/\A[a-zA-Z0-9._:-]+\z/, &1))) do
      {:ok, scopes |> Enum.uniq() |> Enum.sort()}
    else
      :error
    end
  end

  defp normalize_scope_list(_scopes), do: :error

  # Establish-if-missing, rotate-if-present, for Slack connect records only.
  #
  # A Slack connect provisioned before the generation fence carries no
  # `connect_generation` at all, and the previous rotate-only helper left those
  # records bare forever: a credential or identity change moved a pinnable
  # authority member with no epoch move to fence it. Every trigger point below
  # is a change that retires a pinnable authority, so the record must come out
  # of it carrying a generation either way — a first one when it had none, a
  # fresh one when it had one. The generation is therefore mandatory for every
  # Slack connect that has been written since; `backfill_slack_connect_generations/1`
  # closes the same gap for records nothing has written to yet.
  #
  # The provider guard is load-bearing: `delete_im_connect/3` runs this over
  # connects of EVERY provider, and only Slack has a generation in its model.
  defp establish_or_rotate_slack_triage_generation(%{"provider" => "slack"} = rec),
    do: Map.put(rec, "connect_generation", ULID.generate())

  defp establish_or_rotate_slack_triage_generation(rec), do: rec

  # Provisioning a sibling channel must not rotate a valid installation fence,
  # but legacy Slack records may predate the fence entirely. Establish the
  # missing value in the same S3 CAS before the PostgreSQL channel row refers to
  # it; otherwise a valid first provision fails after the compatibility rollout.
  defp establish_slack_triage_generation_if_missing(%{"provider" => "slack"} = rec) do
    if ULID.valid?(rec["connect_generation"]),
      do: rec,
      else: Map.put(rec, "connect_generation", ULID.generate())
  end

  defp establish_slack_triage_generation_if_missing(rec), do: rec

  # Connect-record invariant: any change that can RETIRE an existing pinnable
  # authority lands under a fresh `connect_generation` in the same CAS, so a
  # captured pin can never verify field-for-field against an authority the
  # writer has since retired. That covers moving a Triage-authority member,
  # disabling, and deleting. It is deliberately not universal over the authority
  # keys: `set_slack_triage_enabled(..., true)` changes `triage_enabled` without
  # rotating, because the disabled state holds no live pin — there is nothing to
  # retire, and the preceding disable already rotated. Callers pass the record as
  # read; a write that already rotated (identity change, OAuth reset,
  # provisioning) keeps its single rotation, and a write that touches only
  # non-authority fields (`bot_username`, `updated_at`, cursors, status) stays
  # generation-stable so in-flight callbacks are not invalidated by a no-op.
  defp fence_slack_triage_authority_change(next, current) do
    cond do
      next["connect_generation"] != current["connect_generation"] ->
        next

      slack_triage_authority_fence_fields(next) == slack_triage_authority_fence_fields(current) ->
        next

      true ->
        establish_or_rotate_slack_triage_generation(next)
    end
  end

  defp slack_triage_authority_fence_fields(rec),
    do: Map.take(rec, @slack_triage_authority_keys -- ["connect_generation"])

  defp prepare_slack_triage_oauth_completion(rec, oauth) do
    if established_slack_oauth_identity?(rec) and slack_oauth_identity_changed?(rec, oauth) do
      if rec["triage_enabled"] == true do
        {:error, :slack_triage_authority_conflict}
      else
        rec
        |> Map.put("triage_enabled", false)
        |> Map.delete("approved_channel_id")
        |> Map.delete("approved_channel_name")
        |> establish_or_rotate_slack_triage_generation()
      end
    else
      rec
    end
  end

  defp established_slack_oauth_identity?(rec) do
    num(rec["oauth_completed_at"]) > 0 or
      Enum.any?(["bot_token", "bot_id", "bot_user_id", "workspace_id"], fn field ->
        trim(rec[field]) != ""
      end)
  end

  defp slack_oauth_identity_changed?(rec, oauth) do
    Enum.any?(["bot_token", "bot_id", "bot_user_id", "workspace_id"], fn field ->
      trim(rec[field]) != trim(oauth[field])
    end)
  end

  defp maybe_revoke_slack_triage_on_update(rec, next_app_id, next_inbound_agent_id, attrs) do
    changed? =
      trim(next_app_id) != trim(rec["app_id"]) or
        trim(next_inbound_agent_id) != trim(rec["inbound_agent_id"]) or
        slack_attr_changed?(rec, attrs, "client_id") or
        slack_attr_changed?(rec, attrs, "client_secret") or
        slack_attr_changed?(rec, attrs, "signing_secret")

    if changed? and attrs["reset_oauth"] != true do
      rec
      |> Map.put("triage_enabled", false)
      |> establish_or_rotate_slack_triage_generation()
    else
      rec
    end
  end

  # Whether the connect joins each new public channel Slack reports
  # (`channel_created`). Connects saved before the switch existed have no
  # field and keep joining.
  def slack_auto_join_public_channels?(rec), do: rec["auto_join_public_channels"] != false

  defp maybe_put_slack_auto_join(rec, enabled) when is_boolean(enabled),
    do: Map.put(rec, "auto_join_public_channels", enabled)

  defp maybe_put_slack_auto_join(rec, _absent), do: rec

  # ---- member scope and grants (`SalixIM.ProviderConnects.Members`) ----

  @doc "Whether a Slack, Feishu or Lark connect's people are the organization's: `\"organization\"` or `\"external\"`."
  defdelegate member_scope(rec), to: Members

  @doc "The connect's live member grant for `subject`, or nil."
  defdelegate member_grant(rec, subject), to: Members

  @doc "Sets a Slack, Feishu or Lark connect's member scope; returns the public connect."
  defdelegate set_member_scope(tenant_id, group_id, connect_id, scope),
    to: Members,
    as: :set_scope

  @doc "Grants one person of an external connect access by name; returns the public connect."
  defdelegate put_member_grant(
                tenant_id,
                group_id,
                connect_id,
                subject,
                expires_in_days,
                granted_by
              ),
              to: Members,
              as: :grant

  @doc "Removes one person's member grant; returns the public connect."
  defdelegate delete_member_grant(tenant_id, group_id, connect_id, subject),
    to: Members,
    as: :revoke

  @doc "People of the connect for the grant picker: `%{\"people\", \"complete\"}`."
  defdelegate search_member_people(tenant_id, group_id, connect_id, query),
    to: Members,
    as: :people

  @doc false
  # The public shape of a connect record, for `SalixIM.ProviderConnects.Members`.
  def connect_public(rec), do: im_connect_public(rec)

  defp slack_attr_changed?(rec, attrs, field) do
    case trim(attrs[field]) do
      "" -> false
      value -> value != trim(rec[field])
    end
  end

  # ---- validation / primitives ----

  defp put_optional_nonblank(map, key, value) do
    case trim(value) do
      "" -> map
      value -> Map.put(map, key, value)
    end
  end

  defp maybe_put_nonblank(map, key, value) do
    case trim(value) do
      "" -> map
      value -> Map.put(map, key, value)
    end
  end

  defp nonblank(value, fallback) do
    case trim(value) do
      "" -> fallback
      value -> value
    end
  end

  defp blank?(value), do: trim(value) == ""

  defp trim(nil), do: ""
  defp trim(value) when is_binary(value), do: String.trim(value)
  defp trim(value), do: value |> to_string() |> String.trim()

  defp num(value) when is_integer(value), do: value
  defp num(value) when is_float(value), do: trunc(value)

  defp num(value) when is_binary(value) do
    case Integer.parse(value) do
      {n, _} -> n
      :error -> 0
    end
  end

  defp num(_), do: 0

  def public_base_url do
    SystemsRuntime.get_env(:salix_im, :public_base_url, "http://127.0.0.1:4000")
    |> trim()
    |> String.trim_trailing("/")
  end

  defp random_id, do: Base.url_encode64(SystemsRuntime.Proc.random_bytes(9), padding: false)
  defp now, do: SystemsClock.system_time(:millisecond)
end
