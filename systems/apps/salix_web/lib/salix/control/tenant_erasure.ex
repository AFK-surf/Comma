defmodule Salix.Control.TenantErasure do
  @moduledoc """
  Bounded, resumable, idempotent full-storage erasure for a deleted personal
  Comma (`kind == "standard"`) Salix Tenant.

  Uses live parent records (`salix_conversations`, `salix_agents`, IM connect
  tombstones, group records, S3/R2 prefixes) as the durable cursor instead of
  persisting a manifest, so each invocation finishes in bounded time and returns
  `{:more, progress}` when more work remains, `{:ok, summary}` once complete,
  or `{:error, reason}` on any transient external/storage failure so Oban
  retries before local credentials or cursors are deleted.

  Strict erasure order (preserving all system invariants):
    1. Fail-closed safety guard: refuses invalid tenant IDs, CFT (`cft` /
       `bridge_for_teams`) tenants, tenants with `cxo` or `privacy` groups, and
       fails closed if S3 group listing errors.
    2. Phase 1 (skipped on subsequent primary snooze steps once
       `TenantPurgeQueue.phase1_completed?/1` is recorded): stops live surfaces
       and tears down external integrations per Group without swallowing errors:
       API keys, Voice, ALL Agents (including hidden meeting agents via
       `archive_any/2` + `stop/2`), live Meetings, Cloud VM, Coding Sandboxes,
       Colab retirement (7-day Reaper retains lease/account rows), `Loops.Host`
       objects, Google Calendar push watches + feed subscriptions, Remote MCP
       OAuth, Managed OAuth (remote revoke + connection delete), Composio remote
       triggers & connected accounts, Photon iMessage seat release + IM connect
       teardown -> bounded per-connect S3 state purge BEFORE hard-deleting each
       connect record (preserving the connect record as cursor), and BYO LLM
       subscription accounts/bindings.
    3. Phase 2: deletes Conversations strictly through
       `SalixIM.ConversationServer.delete_group_conversation/2` before
       `Groups.delete/1`, snoozing until `salix_conversations` drains (with a
       leaf-to-root orphan fallback only if the Group record was already deleted),
       and drains `SalixStore.ConversationSearch.delete_group_batch/2`.
    4. Phase 3: records every personal `agent_id` in `SalixStore.TenantPurgeQueue`
       before deleting `salix_agents`, stops live agent runtimes, drains
       `SalixAgent.SessionHistory.Hot.delete_agent_batch/2`, removes manifest
       `blobs/{uuid}` (requiring the historical cross-tenant forwarded-blob
       backfill cutover marker `forwarded_blob_isolation_v1` to be cleanly
       complete before erasure starts), deletes agent S3 prefixes (propagating
       delete errors), deletes session PG rows using indexed predicates + short
       `statement_timeout`, and deletes `salix_agents`. On delayed `second_pass`,
       re-sweeps `agents/{id}/` S3 prefixes (and any late manifest blobs) using
       the recorded `agent_ids` in `TenantPurgeQueue`, and promotes the purge
       queue row to `pass = 1` only after `second_pass` completes.
    5. Phase 4: deletes Cloud VM durable archives in R2 and S3, then deletes
       compute/VMM/service PG tables in leaf-to-root indexed FK order.
    6. Phase 5: deletes non-group-owned S3 prefixes BEFORE calling
       `Salix.Control.Groups.delete/1` (preserving `ctl/groups/{g}.json` as
       cursor and propagating `Groups.delete` errors), anonymizes `salix_stations`
       tombstones (preserving row presence and 31-day `salix_station_revocations`),
       deletes remaining PG rows under `SET LOCAL statement_timeout`, deletes
       remaining tenant S3 prefixes, and invalidates caches.
  """

  alias Salix.Bindings.GoogleCalendarSource

  alias Salix.Control.{
    ComposioSettings,
    GroupApiKeys,
    Groups,
    PluginCatalogCache,
    RemoteMCPOAuth,
    Store,
    Tenants
  }

  alias SalixAgent.Colab.Account, as: ColabAccount
  alias SalixAgent.Loops.Host, as: LoopsHost
  alias SalixAgent.SessionHistory.Hot, as: SessionHistoryHot
  alias SalixIM.{ConversationServer, PhotonIMessage, ProviderConnects}

  alias SalixStore.{
    Codec,
    Composio,
    ConversationSearch,
    Crypto,
    CutoverMarkers,
    Ids,
    Keys,
    Repo,
    S3,
    Stations,
    TenantPurgeQueue
  }

  alias SalixWeb.CloudVM.ArchiveR2
  alias SalixWeb.{CodingSandboxes, OAuthFlow}

  @default_conversation_batch 25
  @default_agent_batch 20
  @default_search_batch 200
  @default_s3_delete_budget 500
  @default_r2_delete_budget 200
  @pg_statement_timeout_ms 5_000
  @pg_lock_timeout_ms 500

  @blob_backfill_marker CutoverMarkers.forwarded_blob_isolation_marker()

  @type step_result ::
          {:ok, map()} | {:more, map()} | {:defer, :blob_backfill_incomplete} | {:error, term()}

  @doc "Name of the cutover marker gating personal tenant erasure."
  @spec blob_backfill_marker() :: String.t()
  def blob_backfill_marker, do: @blob_backfill_marker

  @doc """
  True when historical cross-tenant forwarded blobs have been cleanly isolated
  (`phase == "complete"` and `failed == 0` on `#{@blob_backfill_marker}`).
  """
  @spec blob_backfill_complete?() :: boolean()
  def blob_backfill_complete?, do: CutoverMarkers.forwarded_blob_isolation_complete?()

  @doc """
  Executes one bounded erasure step for `tenant_id`.

  Returns `{:defer, :blob_backfill_incomplete}` before mutating or deleting any
  manifest when `#{@blob_backfill_marker}` has not completed with zero failures,
  so manifest `blobs/{uuid}` are never permanently orphaned.

  Options:
    * `:group_ids` — optional list of known `group_id`s belonging to `tenant_id`.
    * `:binding_version` — optional binding version passed to CodingSandboxes.
    * `:second_pass` — boolean indicating delayed second-pass sweep. Only when
      `second_pass: true` completes does `TenantPurgeQueue` advance to `pass = 1`.
  """
  @spec erase_step(String.t(), keyword()) :: step_result()
  def erase_step(tenant_id, opts \\ [])

  def erase_step(tenant_id, opts) when is_binary(tenant_id) and is_list(opts) do
    with {:ok, group_records} <- verify_erasable_personal_tenant(tenant_id),
         :ok <- verify_blob_backfill_ready() do
      group_ids = merge_group_ids(tenant_id, group_records, opts)
      do_erase_step(tenant_id, group_ids, opts)
    end
  end

  def erase_step(_tenant_id, _opts), do: {:error, :invalid_tenant_id}

  @doc """
  Collects canonical `blobs/{uuid}` S3 keys referenced by `agent_id`'s workspace
  manifest (`Keys.agent_workspace_state(agent_id)`). Never reads conversation
  message metadata. Only treats `:not_found` as empty; storage or decode errors
  propagate so callers retry instead of deleting the manifest and orphaning blobs.
  """
  @spec collect_agent_manifest_blobs(String.t()) :: {:ok, [String.t()]} | {:error, term()}
  def collect_agent_manifest_blobs(agent_id) when is_binary(agent_id) and agent_id != "" do
    case S3.get(Keys.agent_workspace_state(agent_id)) do
      {:ok, %{body: body}} ->
        {:ok, extract_manifest_blob_keys(Codec.decode_snapshot(body))}

      {:error, :not_found} ->
        {:ok, []}

      {:error, reason} ->
        {:error, {:manifest_read_failed, reason}}
    end
  rescue
    exception -> {:error, {:manifest_decode_failed, exception.__struct__}}
  end

  def collect_agent_manifest_blobs(_agent_id), do: {:ok, []}

  defp verify_blob_backfill_ready do
    if blob_backfill_complete?() do
      :ok
    else
      {:defer, :blob_backfill_incomplete}
    end
  end

  # ── Fail-closed safety gate & group discovery ───────────────────────────

  defp verify_erasable_personal_tenant(tenant_id) do
    if not Ids.valid_tenant_id?(tenant_id) do
      {:error, :invalid_tenant_id}
    else
      with :ok <- verify_tenant_product(tenant_id),
           {:ok, groups} <- list_all_group_records(tenant_id),
           :ok <- verify_no_protected_groups(groups) do
        {:ok, groups}
      end
    end
  end

  defp verify_tenant_product(tenant_id) do
    case Tenants.get(tenant_id) do
      {:ok, %{"product" => product}} when product in ["cft", "bridge_for_teams"] ->
        {:error, :protected_tenant}

      {:ok, _tenant} ->
        :ok

      {:error, :not_found} ->
        # Tenant record may already be deleted on retry or second pass.
        :ok

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp verify_no_protected_groups(groups) do
    if Enum.any?(groups, fn group -> group["project_kind"] in ["cxo", "privacy"] end) do
      {:error, :protected_tenant}
    else
      :ok
    end
  end

  # Fails closed on S3 listing/read errors so a transient storage fault can
  # never bypass the protected-group safety gate.
  defp list_all_group_records(tenant_id) do
    prefix = Keys.ctl_groups_prefix_for_tenant(tenant_id)

    with {:ok, objects} <- S3.list_all(prefix) do
      Enum.reduce_while(objects, {:ok, []}, fn %{key: key}, {:ok, acc} ->
        case Store.get_record(key) do
          {:ok, %{"group_id" => group_id, "tenant_id" => ^tenant_id} = group} ->
            if key == Keys.ctl_group(group_id) do
              {:cont, {:ok, [group | acc]}}
            else
              {:cont, {:ok, acc}}
            end

          {:ok, _other} ->
            {:cont, {:ok, acc}}

          {:error, :not_found} ->
            {:cont, {:ok, acc}}

          {:error, reason} ->
            {:halt, {:error, {:group_record_read_failed, reason}}}
        end
      end)
    end
  end

  defp merge_group_ids(tenant_id, group_records, opts) do
    from_s3 = Enum.map(group_records, & &1["group_id"])

    from_opts =
      opts
      |> Keyword.get(:group_ids, [])
      |> List.wrap()
      |> Enum.filter(&(is_binary(&1) and Ids.valid_group_id_for_tenant?(&1, tenant_id)))

    (from_s3 ++ from_opts)
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
    |> Enum.uniq()
    |> Enum.sort()
  end

  # ── Main ordered step pipeline ───────────────────────────────────────────

  defp do_erase_step(tenant_id, group_ids, opts) do
    second_pass? = opts[:second_pass] == true

    with :ok <- maybe_run_phase1(tenant_id, group_ids, opts, second_pass?),
         :ok <- erase_conversations_step(group_ids, opts),
         :ok <- erase_agents_step(tenant_id, group_ids, opts),
         :ok <- maybe_resweep_recorded_agents_s3(tenant_id, opts, second_pass?),
         :ok <- erase_compute_and_archives_step(tenant_id, group_ids, opts),
         :ok <- erase_groups_and_tenant_remainder_step(tenant_id, group_ids, opts) do
      with :ok <- TenantPurgeQueue.enqueue(tenant_id, [], ready: second_pass?) do
        {:ok, %{tenant_id: tenant_id, group_ids: group_ids, second_pass: second_pass?}}
      end
    end
  end

  # ── Phase 1: Live surfaces & external integrations ───────────────────────

  defp maybe_run_phase1(tenant_id, group_ids, opts, second_pass?) do
    if not second_pass? and TenantPurgeQueue.phase1_completed?(tenant_id) do
      :ok
    else
      with :ok <- stop_live_surfaces_and_integrations(tenant_id, group_ids, opts) do
        if second_pass? do
          :ok
        else
          TenantPurgeQueue.mark_phase1_completed(tenant_id)
        end
      end
    end
  end

  defp stop_live_surfaces_and_integrations(tenant_id, group_ids, opts) do
    s3_budget = Keyword.get(opts, :s3_delete_budget, @default_s3_delete_budget)

    with :ok <- ignore_not_found(Tenants.revoke_api_keys(tenant_id)),
         :ok <-
           Enum.reduce_while(group_ids, :ok, fn group_id, :ok ->
             case stop_one_group_integrations(tenant_id, group_id, opts, s3_budget) do
               :ok -> {:cont, :ok}
               other -> {:halt, other}
             end
           end),
         :ok <- ColabAccount.retire_tenant(tenant_id) do
      delete_byo_llm_subscriptions!(tenant_id)
    end
  end

  defp stop_one_group_integrations(tenant_id, group_id, opts, s3_budget) do
    with :ok <- ignore_not_found(GroupApiKeys.revoke_group(group_id, tenant_id)),
         :ok <- Groups.revoke_voice(group_id),
         :ok <- archive_and_stop_all_group_agents(tenant_id, group_id, nil),
         :ok <- SalixMeet.Runtime.stop_all_for_group(tenant_id, group_id),
         :ok <- ignore_not_found(Groups.retire_cloud_vm(group_id, tenant_id)),
         :ok <-
           CodingSandboxes.retire_group(tenant_id, group_id,
             binding_version: opts[:binding_version]
           ),
         :ok <- stop_group_calendar_watches(tenant_id, group_id),
         :ok <- teardown_group_remote_mcp(tenant_id, group_id),
         :ok <- teardown_group_oauth_bindings(tenant_id, group_id),
         :ok <- teardown_group_composio(tenant_id, group_id),
         :ok <- teardown_group_im_connects(tenant_id, group_id, s3_budget) do
      unload_group_loop_host_objects(tenant_id, group_id)
    end
  end

  defp archive_and_stop_all_group_agents(tenant_id, group_id, cursor) do
    case SalixStore.AgentPGStore.page_configs(
           %{tenant_id: tenant_id, group_id: group_id},
           limit: 200,
           cursor: cursor
         ) do
      {:ok, %{items: agents, next: next}} ->
        res =
          Enum.reduce_while(agents, :ok, fn agent, :ok ->
            agent_id = agent["agent_id"]

            archive_res =
              if Map.has_key?(agent, "archived_at") do
                :ok
              else
                case SalixAgent.Control.archive_any(agent_id, tenant_id) do
                  {:ok, _} -> :ok
                  :ok -> :ok
                  {:error, :not_found} -> :ok
                  {:error, reason} -> {:error, reason}
                end
              end

            with :ok <- archive_res do
              _ = safe_stop_agent_runtime(agent_id, tenant_id)
              {:cont, :ok}
            else
              {:error, reason} -> {:halt, {:error, reason}}
            end
          end)

        case {res, next} do
          {:ok, nil} ->
            :ok

          {:ok, next_cursor} ->
            archive_and_stop_all_group_agents(tenant_id, group_id, next_cursor)

          {{:error, _} = err, _} ->
            err
        end

      {:error, :not_found} ->
        :ok

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp safe_stop_agent_runtime(agent_id, tenant_id) do
    SalixAgent.Control.stop(agent_id, tenant_id)
  rescue
    _exception -> :ok
  catch
    :exit, _reason -> :ok
  end

  defp stop_group_calendar_watches(tenant_id, group_id) do
    with {:ok, objects} <- S3.list_all(Keys.ctl_calendars_prefix(group_id)),
         :ok <-
           Enum.reduce_while(objects, :ok, fn %{key: key}, :ok ->
             if String.contains?(key, "/sources/") and String.ends_with?(key, ".json") do
               case Store.get_record(key) do
                 {:ok, %{"watch" => %{"channel_id" => _, "resource_id" => _} = watch} = source} ->
                   case GoogleCalendarSource.stop_watch(source, watch) do
                     :ok -> {:cont, :ok}
                     {:error, :not_found} -> {:cont, :ok}
                     {:error, :not_configured} -> {:cont, :ok}
                     {:error, reason} -> {:halt, {:error, {:calendar_stop_watch_failed, reason}}}
                   end

                 {:ok, _other} ->
                   {:cont, :ok}

                 {:error, :not_found} ->
                   {:cont, :ok}

                 {:error, reason} ->
                   {:halt, {:error, {:calendar_source_read_failed, reason}}}
               end
             else
               {:cont, :ok}
             end
           end) do
      Repo.query!(
        "DELETE FROM calendar_feed_subscriptions WHERE tenant_id = $1 AND group_id = $2",
        [tenant_id, group_id]
      )

      :ok
    end
  end

  defp teardown_group_remote_mcp(tenant_id, group_id) do
    case S3.list_all(Keys.ctl_mcp_group_bindings_prefix(tenant_id, group_id)) do
      {:ok, objects} ->
        objects
        |> Enum.map(& &1.key)
        |> Enum.filter(&String.ends_with?(&1, "/state.json"))
        |> Enum.reduce_while(:ok, fn key, :ok ->
          case Store.get_record(key) do
            {:ok, %{"binding_id" => binding_id} = rec}
            when is_binary(binding_id) and binding_id != "" ->
              if rec["deleted_at"] do
                {:cont, :ok}
              else
                case RemoteMCPOAuth.disconnect(tenant_id, group_id, binding_id) do
                  :ok -> {:cont, :ok}
                  {:error, :not_found} -> {:cont, :ok}
                  {:error, reason} -> {:halt, {:error, {:remote_mcp_disconnect_failed, reason}}}
                end
              end

            {:ok, _other} ->
              {:cont, :ok}

            {:error, :not_found} ->
              {:cont, :ok}

            {:error, reason} ->
              {:halt, {:error, {:remote_mcp_read_failed, reason}}}
          end
        end)

      {:error, reason} ->
        {:error, {:remote_mcp_list_failed, reason}}
    end
  end

  defp teardown_group_oauth_bindings(tenant_id, group_id) do
    with {:ok, objects} <- S3.list_all(Keys.ctl_oauth_group_bindings_prefix(group_id)) do
      Enum.reduce_while(objects, :ok, fn %{key: key}, :ok ->
        case Store.get_record(key) do
          {:ok, %{"binding_id" => binding_id}} when is_binary(binding_id) and binding_id != "" ->
            case OAuthFlow.delete_binding(tenant_id, group_id, binding_id) do
              :ok -> {:cont, :ok}
              {:error, :not_found} -> {:cont, :ok}
              {:error, reason} -> {:halt, {:error, {:oauth_delete_binding_failed, reason}}}
            end

          {:ok, _other} ->
            {:cont, :ok}

          {:error, :not_found} ->
            {:cont, :ok}

          {:error, reason} ->
            {:halt, {:error, {:oauth_binding_read_failed, reason}}}
        end
      end)
    end
  end

  defp teardown_group_composio(tenant_id, group_id) do
    client = SystemsRuntime.get_env(:salix_web, :composio_client_mod, Composio)

    case ComposioSettings.get(tenant_id) do
      {:ok, settings} ->
        with :ok <- teardown_composio_triggers(client, settings, group_id),
             :ok <- teardown_composio_accounts(tenant_id, group_id) do
          :ok
        end

      {:error, :not_configured} ->
        :ok

      {:error, reason} ->
        {:error, {:composio_settings_failed, reason}}
    end
  end

  defp teardown_composio_triggers(client, settings, group_id) do
    case client.list_triggers(settings, group_id) do
      {:ok, %{"items" => triggers}} when is_list(triggers) ->
        Enum.reduce_while(triggers, :ok, fn trigger, :ok ->
          id = trigger["id"] || trigger["trigger_id"]

          if is_binary(id) and id != "" do
            case client.manage_trigger(settings, group_id, id, "delete") do
              :ok -> {:cont, :ok}
              {:ok, _} -> {:cont, :ok}
              {:error, :not_found} -> {:cont, :ok}
              {:error, reason} -> {:halt, {:error, {:composio_trigger_delete_failed, reason}}}
            end
          else
            {:cont, :ok}
          end
        end)

      {:ok, _other} ->
        :ok

      {:error, :not_configured} ->
        :ok

      {:error, reason} ->
        {:error, {:composio_list_triggers_failed, reason}}
    end
  end

  defp teardown_composio_accounts(tenant_id, group_id) do
    case Salix.Composio.list_all_group_connected_accounts(tenant_id, group_id) do
      {:ok, accounts} when is_list(accounts) ->
        Enum.reduce_while(accounts, :ok, fn account, :ok ->
          id = account["id"]

          if is_binary(id) and id != "" do
            case Salix.Composio.delete_group_connected_account(tenant_id, group_id, id) do
              :ok -> {:cont, :ok}
              {:ok, _} -> {:cont, :ok}
              {:error, :not_found} -> {:cont, :ok}
              {:error, reason} -> {:halt, {:error, {:composio_account_delete_failed, reason}}}
            end
          else
            {:cont, :ok}
          end
        end)

      {:error, :not_configured} ->
        :ok

      {:error, reason} ->
        {:error, {:composio_list_accounts_failed, reason}}
    end
  end

  # Strict cursor order:
  # 1. Release Photon iMessage assignments (fail on error).
  # 2. Run ProviderConnects.delete_group_im_connects (tombstones records & releases
  #    provider identities, keeping connect keys as our cursor).
  # 3. Drain ALL per-connect S3 state prefixes within `s3_budget`, returning
  #    `{:more, ...}` if budget runs out BEFORE deleting the connect record.
  # 4. Only once per-connect state is completely gone, hard-delete the tombstoned
  #    connect object (wiping bot tokens/secrets).
  defp teardown_group_im_connects(tenant_id, group_id, s3_budget) do
    with {:ok, objects} <- S3.list_all(Keys.ctl_im_connects_prefix(group_id)),
         {:ok, connects} <- read_connect_records(objects),
         :ok <- release_photon_assignments(connects),
         :ok <- ignore_not_found(ProviderConnects.delete_group_im_connects(tenant_id, group_id)) do
      Enum.reduce_while(connects, {:ok, s3_budget}, fn {key, rec}, {:ok, remaining} ->
        connect_id =
          if is_map(rec) and is_binary(rec["connect_id"]) and rec["connect_id"] != "" do
            rec["connect_id"]
          else
            Path.basename(key, ".json")
          end

        with {:ok, next_rem} <- delete_connect_s3_state_bounded(connect_id, rec, remaining),
             :ok <- delete_s3_key_checked(key) do
          Repo.query!("DELETE FROM im_chat_presence_connects WHERE connect_id = $1", [connect_id])
          {:cont, {:ok, next_rem}}
        else
          {:more, _} ->
            {:halt, {:more, %{stage: :im_connect_s3, group_id: group_id, connect_id: connect_id}}}

          {:error, reason} ->
            {:halt, {:error, {:im_connect_teardown_failed, reason}}}
        end
      end)
      |> case do
        {:ok, _remaining} -> :ok
        other -> other
      end
    end
  end

  defp read_connect_records(objects) do
    Enum.reduce_while(objects, {:ok, []}, fn %{key: key}, {:ok, acc} ->
      case Store.get_record(key) do
        {:ok, map} when is_map(map) -> {:cont, {:ok, [{key, map} | acc]}}
        {:error, :not_found} -> {:cont, {:ok, acc}}
        {:error, reason} -> {:halt, {:error, {:im_connect_read_failed, reason}}}
      end
    end)
  end

  defp release_photon_assignments(connects) do
    Enum.reduce_while(connects, :ok, fn {_key, rec}, :ok ->
      if is_map(rec) and rec["provider"] == "imessage" do
        assignment_id = rec["assignment_id"] || get_in(rec, ["photon", "assignment_id"])

        if is_binary(assignment_id) and assignment_id != "" do
          case PhotonIMessage.release_assignment(assignment_id) do
            :ok -> {:cont, :ok}
            {:error, :not_found} -> {:cont, :ok}
            {:error, reason} -> {:halt, {:error, {:photon_release_failed, reason}}}
          end
        else
          {:cont, :ok}
        end
      else
        {:cont, :ok}
      end
    end)
  end

  defp delete_connect_s3_state_bounded("", _rec, remaining), do: {:ok, remaining}

  defp delete_connect_s3_state_bounded(connect_id, rec, budget) do
    hex_id = Crypto.hex(connect_id)

    oauth_state_keys =
      case rec do
        %{"oauth_state" => state} when is_binary(state) ->
          case String.trim(state) do
            "" -> []
            trimmed -> [Keys.ctl_im_slack_oauth_state(trimmed)]
          end

        _ ->
          []
      end

    single_keys =
      [
        Keys.ctl_im_socket_connect(connect_id),
        Keys.ctl_im_wecom_connect(connect_id),
        Keys.ctl_im_polled_connect(connect_id),
        Keys.ctl_im_slack_router_status_window(connect_id),
        Keys.ctl_im_wechat_poll_lease(connect_id),
        Keys.ctl_im_telegram_poll_lease(connect_id),
        Keys.ctl_im_feishu_directory(connect_id),
        Keys.ctl_im_feishu_emojis(connect_id),
        Keys.ctl_im_lark_directory(connect_id),
        Keys.ctl_im_lark_emojis(connect_id)
      ] ++ oauth_state_keys

    prefixes = [
      "ctl/im_slack_command_threads/#{connect_id}/",
      "ctl/im_slack_event_receipts/#{connect_id}/",
      "ctl/im_question_cards/#{hex_id}/",
      "ctl/im_thread_people/#{hex_id}/",
      "ctl/im_wechat_quotes/#{hex_id}/",
      "ctl/im_wechat_event_receipts/#{connect_id}/",
      "ctl/im_telegram_event_receipts/#{connect_id}/",
      "ctl/im_feishu_event_receipts/#{connect_id}/",
      "ctl/im_lark_event_receipts/#{connect_id}/",
      Keys.ctl_im_telegram_chats_prefix(connect_id),
      Keys.ctl_im_telegram_users_prefix(connect_id),
      Keys.ctl_im_qq_chats_prefix(connect_id),
      Keys.ctl_im_line_chats_prefix(connect_id),
      Keys.ctl_im_feishu_chats_prefix(connect_id),
      Keys.ctl_im_feishu_users_prefix(connect_id),
      Keys.ctl_im_lark_chats_prefix(connect_id),
      Keys.ctl_im_lark_users_prefix(connect_id),
      Keys.ctl_meet_calendar_enrollments_prefix() <> "#{hex_id}/"
    ]

    with :ok <- delete_s3_singles_checked(single_keys) do
      delete_s3_prefixes_bounded(prefixes, budget, %{
        stage: :im_connect_s3,
        connect_id: connect_id
      })
    end
  end

  defp unload_group_loop_host_objects(tenant_id, group_id) do
    loop_ids =
      Repo.query!(
        "SELECT id FROM agent_loops WHERE tenant_id = $1 AND group_id = $2",
        [tenant_id, group_id]
      ).rows
      |> Enum.map(fn [id] -> id end)

    Enum.each(loop_ids, fn loop_id ->
      case LoopsHost.object_for_loop(loop_id) do
        object_id when is_binary(object_id) and object_id != "" ->
          _ = LoopsHost.object_stop(object_id)
          _ = LoopsHost.object_unload(object_id)

        _ ->
          :ok
      end
    end)

    :ok
  rescue
    _exception -> :ok
  end

  defp delete_byo_llm_subscriptions!(tenant_id) do
    with_pg_timeout(fn ->
      Repo.query!("DELETE FROM runtime_subscription_bindings WHERE tenant_id = $1", [tenant_id])
      Repo.query!("DELETE FROM subscription_oauth_attempts WHERE tenant_id = $1", [tenant_id])
      Repo.query!("DELETE FROM subscription_accounts WHERE tenant_id = $1", [tenant_id])
    end)
  end

  # ── Phase 2: Conversations via ConversationServer + ConversationSearch ──

  defp erase_conversations_step([], _opts), do: :ok

  defp erase_conversations_step(group_ids, opts) do
    conv_batch = Keyword.get(opts, :conversation_batch, @default_conversation_batch)
    search_batch = Keyword.get(opts, :search_batch, @default_search_batch)

    convs =
      Repo.query!(
        """
        SELECT group_id, conversation_id
        FROM salix_conversations
        WHERE group_id = ANY($1)
        ORDER BY group_id, conversation_id
        LIMIT $2
        """,
        [group_ids, conv_batch]
      ).rows

    if convs != [] do
      # Partition groups by whether the Group control record still exists:
      # live groups go strictly through `ConversationServer.delete_group_conversation`;
      # already-deleted groups (e.g. legacy retired collaboration groups) fall
      # back to leaf-to-root PG deletion so orphaned rows cannot wedge erasure.
      group_present =
        convs
        |> Enum.map(&hd/1)
        |> Enum.uniq()
        |> Map.new(fn gid ->
          {gid, match?({:ok, _}, Groups.get(gid))}
        end)

      result =
        Enum.reduce_while(convs, :ok, fn [group_id, conversation_id], :ok ->
          if Map.fetch!(group_present, group_id) do
            case ConversationServer.delete_group_conversation(group_id, conversation_id) do
              :ok ->
                {:cont, :ok}

              {:error, :not_found} ->
                # Re-check whether the group disappeared concurrently.
                if match?({:error, :not_found}, Groups.get(group_id)) do
                  delete_orphaned_conversation_rows!(group_id, conversation_id)
                end

                {:cont, :ok}

              {:error, reason} ->
                {:halt, {:error, {:conversation_delete_failed, reason}}}
            end
          else
            delete_orphaned_conversation_rows!(group_id, conversation_id)
            {:cont, :ok}
          end
        end)

      with :ok <- result do
        remaining_count =
          Repo.query!(
            "SELECT count(*) FROM salix_conversations WHERE group_id = ANY($1)",
            [group_ids]
          ).rows
          |> hd()
          |> hd()

        if remaining_count > 0 do
          {:more, %{stage: :conversations_draining, remaining: remaining_count}}
        else
          drain_conversation_search_and_aux(group_ids, search_batch)
        end
      end
    else
      drain_conversation_search_and_aux(group_ids, search_batch)
    end
  end

  defp delete_orphaned_conversation_rows!(group_id, conversation_id) do
    with_pg_timeout(fn ->
      Repo.query!(
        "DELETE FROM salix_conversation_deliveries WHERE group_id = $1 AND conversation_id = $2",
        [group_id, conversation_id]
      )

      Repo.query!(
        "DELETE FROM salix_conversation_participants WHERE group_id = $1 AND conversation_id = $2",
        [group_id, conversation_id]
      )

      Repo.query!(
        "DELETE FROM salix_conversation_messages WHERE group_id = $1 AND conversation_id = $2",
        [group_id, conversation_id]
      )

      Repo.query!(
        "DELETE FROM salix_conversation_archives WHERE group_id = $1 AND conversation_id = $2",
        [group_id, conversation_id]
      )

      Repo.query!(
        "DELETE FROM salix_conversations WHERE group_id = $1 AND conversation_id = $2",
        [group_id, conversation_id]
      )
    end)
  end

  defp drain_conversation_search_and_aux(group_ids, search_batch) do
    Enum.reduce_while(group_ids, :ok, fn group_id, :ok ->
      case ConversationSearch.delete_group_batch(group_id, limit: search_batch) do
        {:ok, %{states_deleted: states_deleted, jobs_deleted: jobs_deleted, remaining?: true}} ->
          {:halt,
           {:more,
            %{
              stage: :conversation_search_draining,
              group_id: group_id,
              deleted: states_deleted + jobs_deleted
            }}}

        {:ok, %{remaining?: false}} ->
          {:cont, :ok}

        {:error, reason} ->
          {:halt, {:error, {:conversation_search_delete_failed, reason}}}
      end
    end)
    |> case do
      :ok ->
        with_pg_timeout(fn ->
          Repo.query!("DELETE FROM conversation_log_recovery WHERE group_id = ANY($1)", [
            group_ids
          ])

          Repo.query!("DELETE FROM salix_conversation_create_requests WHERE group_id = ANY($1)", [
            group_ids
          ])

          Repo.query!("DELETE FROM salix_task_feed_entries WHERE group_id = ANY($1)", [group_ids])
          Repo.query!("DELETE FROM salix_task_files WHERE group_id = ANY($1)", [group_ids])
          Repo.query!("DELETE FROM task_label_catalogs WHERE group_id = ANY($1)", [group_ids])
          Repo.query!("DELETE FROM task_routing_feedback WHERE group_id = ANY($1)", [group_ids])
        end)

      other ->
        other
    end
  end

  # ── Phase 3: Per-Agent Erasure (salix_agents row is cursor) ─────────────

  defp erase_agents_step(_tenant_id, [], _opts), do: :ok

  defp erase_agents_step(tenant_id, group_ids, opts) do
    agent_batch = Keyword.get(opts, :agent_batch, @default_agent_batch)
    s3_budget = Keyword.get(opts, :s3_delete_budget, @default_s3_delete_budget)
    search_batch = Keyword.get(opts, :search_batch, @default_search_batch)

    agent_ids =
      Repo.query!(
        """
        SELECT agent_id
        FROM salix_agents
        WHERE group_id = ANY($1) AND tenant_id = $2
        ORDER BY group_id, agent_id
        LIMIT $3
        """,
        [group_ids, tenant_id, agent_batch]
      ).rows
      |> Enum.map(fn [id] -> id end)

    if agent_ids == [] do
      :ok
    else
      # Persist agent_ids BEFORE deleting `salix_agents` so ClickHouse purge
      # and delayed second-pass S3 sweeps retain the full agent cursor. Keep
      # `ready: false` (`pass = 0`) until all Salix PG/S3 erasure phases finish.
      with :ok <- TenantPurgeQueue.enqueue(tenant_id, agent_ids, ready: false) do
        Enum.reduce_while(agent_ids, {:ok, 0}, fn agent_id, {:ok, done_count} ->
          case erase_one_agent(tenant_id, agent_id, search_batch, s3_budget) do
            :ok ->
              {:cont, {:ok, done_count + 1}}

            {:more, progress} ->
              updated =
                if done_count > 0 do
                  Map.update(progress, :deleted, done_count, &(&1 + done_count))
                else
                  progress
                end

              {:halt, {:more, updated}}

            {:error, _} = error ->
              {:halt, error}
          end
        end)
        |> case do
          {:ok, done_count} ->
            more_agents? =
              Repo.query!(
                "SELECT EXISTS (SELECT 1 FROM salix_agents WHERE group_id = ANY($1) AND tenant_id = $2)",
                [group_ids, tenant_id]
              ).rows
              |> hd()
              |> hd()

            if more_agents?, do: {:more, %{stage: :agents, deleted: done_count}}, else: :ok

          other ->
            other
        end
      end
    end
  end

  defp erase_one_agent(tenant_id, agent_id, history_batch, s3_budget) do
    _ = safe_stop_agent_runtime(agent_id, tenant_id)

    case SessionHistoryHot.delete_agent_batch(agent_id, limit: history_batch) do
      {:ok, %{deleted: deleted, remaining?: true}} ->
        {:more, %{stage: :session_history, agent_id: agent_id, deleted: deleted}}

      {:ok, %{remaining?: false}} ->
        with {:ok, blob_keys} <- collect_agent_manifest_blobs(agent_id),
             :ok <- delete_s3_singles_checked(blob_keys),
             :ok <- delete_agent_s3(agent_id, s3_budget) do
          delete_agent_pg_rows!(tenant_id, agent_id)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  # On delayed second pass, `salix_agents` rows are already gone; use the
  # persisted `agent_ids` in `TenantPurgeQueue` to catch late S3 writes under
  # `agents/{agent_id}/` (including any late manifest blobs).
  defp maybe_resweep_recorded_agents_s3(_tenant_id, _opts, false), do: :ok

  defp maybe_resweep_recorded_agents_s3(tenant_id, opts, true) do
    s3_budget = Keyword.get(opts, :s3_delete_budget, @default_s3_delete_budget)

    agent_ids =
      case TenantPurgeQueue.get(tenant_id) do
        %TenantPurgeQueue{agent_ids: ids} when is_list(ids) -> ids
        _ -> []
      end

    Enum.reduce_while(agent_ids, {:ok, s3_budget}, fn agent_id, {:ok, remaining} ->
      with {:ok, blob_keys} <- collect_agent_manifest_blobs(agent_id),
           :ok <- delete_s3_singles_checked(blob_keys),
           {:ok, next_rem} <- delete_agent_s3_with_budget(agent_id, remaining) do
        {:cont, {:ok, next_rem}}
      else
        {:more, progress} ->
          prior_deleted = s3_budget - remaining
          updated = Map.update(progress, :deleted, prior_deleted, &(&1 + prior_deleted))
          {:halt, {:more, updated}}

        other ->
          {:halt, other}
      end
    end)
    |> case do
      {:ok, _remaining} -> :ok
      other -> other
    end
  end

  defp delete_agent_s3(agent_id, budget) do
    case delete_agent_s3_with_budget(agent_id, budget) do
      {:ok, _remaining} -> :ok
      other -> other
    end
  end

  defp delete_agent_s3_with_budget(agent_id, budget) do
    single_keys = [
      Keys.ctl_agent(agent_id),
      Keys.ctl_skill_scope_agent(agent_id),
      Keys.ctl_agent_billing_state(agent_id),
      Keys.ctl_privacy_cft_worker(agent_id),
      Keys.site_doc_namespaces(agent_id)
    ]

    prefixes = [
      "agents/#{agent_id}/",
      "sitedocs/#{agent_id}/",
      Keys.ctl_site_llm_billing_prefix(agent_id)
    ]

    with :ok <- delete_s3_singles_checked(single_keys) do
      delete_s3_prefixes_bounded(prefixes, budget, %{stage: :agent_s3, agent_id: agent_id})
    end
  end

  defp delete_agent_pg_rows!(tenant_id, agent_id) do
    with_pg_timeout(fn ->
      # Indexed via `schedules_agent_id_index (agent_id)` -> `schedule_runs_pkey (schedule_id, ...)`.
      Repo.query!(
        """
        DELETE FROM agent_loop_acks
        WHERE loop_id IN (SELECT id FROM agent_loops WHERE agent_id = $1)
        """,
        [agent_id]
      )

      Repo.query!("DELETE FROM agent_loops WHERE agent_id = $1", [agent_id])

      Repo.query!(
        """
        DELETE FROM schedule_runs
        WHERE schedule_id IN (SELECT id FROM schedules WHERE agent_id = $1)
        """,
        [agent_id]
      )

      Repo.query!("DELETE FROM schedules WHERE agent_id = $1", [agent_id])

      # Indexed per-agent tables.
      Repo.query!("DELETE FROM session_work_candidates WHERE agent_id = $1", [agent_id])

      Repo.query!(
        "DELETE FROM session_work_backfill_expected_candidates WHERE agent_id = $1",
        [agent_id]
      )

      Repo.query!("DELETE FROM salix_stillfail_watches WHERE agent_id = $1", [agent_id])
      Repo.query!("DELETE FROM browser_bindings WHERE agent_id = $1", [agent_id])

      # Indexed via `external_worker_bindings_tenant_id_agent_id_index (tenant_id, agent_id)`.
      Repo.query!(
        "DELETE FROM external_worker_bindings WHERE tenant_id = $1 AND agent_id = $2",
        [tenant_id, agent_id]
      )

      # Break circular FK (`salix_sessions.context_revision` <-> `salix_session_contexts`).
      Repo.query!(
        "UPDATE salix_sessions SET context_revision = NULL WHERE agent_id = $1",
        [agent_id]
      )

      for table <- [
            "salix_session_archives",
            "salix_session_input_dedupe",
            "salix_session_inputs",
            "salix_session_records",
            "salix_session_sources",
            "salix_session_contexts",
            "salix_sessions"
          ] do
        Repo.query!("DELETE FROM #{table} WHERE agent_id = $1", [agent_id])
      end

      Repo.query!("DELETE FROM salix_agents WHERE agent_id = $1", [agent_id])
    end)
  end

  # ── Phase 4: Cloud VM R2/S3 archives + Compute/VMM/Service PG tables ────

  defp erase_compute_and_archives_step(tenant_id, group_ids, opts) do
    r2_budget = Keyword.get(opts, :r2_delete_budget, @default_r2_delete_budget)
    s3_budget = Keyword.get(opts, :s3_delete_budget, @default_s3_delete_budget)

    with :ok <- delete_cloud_vm_archives(group_ids, r2_budget, s3_budget) do
      delete_compute_and_vmm_pg_rows!(tenant_id)
    end
  end

  defp delete_cloud_vm_archives(group_ids, r2_budget, s3_budget) do
    Enum.reduce_while(group_ids, {:ok, r2_budget, s3_budget}, fn group_id,
                                                                 {:ok, r2_rem, s3_rem} ->
      prefix = "compute/cloudflare-archives/#{URI.encode(group_id)}/"

      with {:ok, r2_deleted} <- delete_r2_prefix_bounded(prefix, r2_rem),
           {:ok, s3_deleted} <- delete_s3_prefix_bounded(prefix, s3_rem) do
        {:cont, {:ok, max(r2_rem - r2_deleted, 0), max(s3_rem - s3_deleted, 0)}}
      else
        {:more, partial_deleted} ->
          total_deleted = r2_budget - r2_rem + (s3_budget - s3_rem) + partial_deleted

          {:halt,
           {:more, %{stage: :cloud_vm_archives, group_id: group_id, deleted: total_deleted}}}

        {:error, reason} ->
          {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, _, _} -> :ok
      other -> other
    end
  end

  defp delete_compute_and_vmm_pg_rows!(tenant_id) do
    with_pg_timeout(fn ->
      # Strict leaf-to-root FK order across VMM, service routing, and compute tables.
      Repo.query!(
        """
        DELETE FROM agent_vmm_sessions
        WHERE registration_id IN (SELECT id FROM agent_vmm_registrations WHERE tenant_id = $1)
           OR allocation_id IN (
             SELECT a.id FROM compute_allocations a
             JOIN compute_environments e ON e.id = a.environment_id
             WHERE e.tenant_id = $1
           )
        """,
        [tenant_id]
      )

      Repo.query!("DELETE FROM agent_vmm_registrations WHERE tenant_id = $1", [tenant_id])
      Repo.query!("DELETE FROM agent_vmm_install_operations WHERE tenant_id = $1", [tenant_id])

      Repo.query!("DELETE FROM agent_vmm_membership_credentials WHERE tenant_id = $1", [tenant_id])

      Repo.query!("DELETE FROM agent_vmm_route_capabilities WHERE tenant_id = $1", [tenant_id])
      Repo.query!("DELETE FROM agent_vmm_trust_anchors WHERE tenant_id = $1", [tenant_id])
      Repo.query!("DELETE FROM agent_vmm_audit_events WHERE tenant_id = $1", [tenant_id])

      Repo.query!("DELETE FROM agent_vmm_admin_command_receipts WHERE tenant_id = $1", [tenant_id])

      # Indexed via `service_route_audit_route_id_created_at_index (route_id, created_at)`.
      Repo.query!(
        """
        DELETE FROM service_route_audit
        WHERE route_id IN (SELECT id FROM service_routes WHERE tenant_id = $1)
        """,
        [tenant_id]
      )

      Repo.query!("DELETE FROM service_routes WHERE tenant_id = $1", [tenant_id])
      Repo.query!("DELETE FROM service_exports WHERE tenant_id = $1", [tenant_id])
      Repo.query!("DELETE FROM service_imports WHERE tenant_id = $1", [tenant_id])

      Repo.query!("DELETE FROM external_worker_bindings WHERE tenant_id = $1", [tenant_id])
      Repo.query!("DELETE FROM external_worker_operations WHERE tenant_id = $1", [tenant_id])
      Repo.query!("DELETE FROM coding_sandbox_attachments WHERE tenant_id = $1", [tenant_id])

      Repo.query!(
        """
        DELETE FROM compute_commands
        WHERE allocation_id IN (
          SELECT a.id FROM compute_allocations a
          JOIN compute_environments e ON e.id = a.environment_id
          WHERE e.tenant_id = $1
        )
        OR workload_id IN (
          SELECT w.id FROM compute_workloads w
          JOIN compute_environments e ON e.id = w.environment_id
          WHERE e.tenant_id = $1
        )
        """,
        [tenant_id]
      )

      # Indexed via `compute_grants_environment_id_... (environment_id, ...)`.
      Repo.query!(
        """
        DELETE FROM compute_grants
        WHERE environment_id IN (SELECT id FROM compute_environments WHERE tenant_id = $1)
        """,
        [tenant_id]
      )

      Repo.query!(
        """
        DELETE FROM compute_runtime_inputs
        WHERE workload_id IN (
          SELECT w.id FROM compute_workloads w
          JOIN compute_environments e ON e.id = w.environment_id
          WHERE e.tenant_id = $1
        )
        OR runtime_instance_id IN (
          SELECT r.id FROM compute_runtime_instances r
          JOIN compute_allocations a ON a.id = r.allocation_id
          JOIN compute_environments e ON e.id = a.environment_id
          WHERE e.tenant_id = $1
        )
        """,
        [tenant_id]
      )

      Repo.query!(
        """
        DELETE FROM compute_runtime_instances
        WHERE allocation_id IN (
          SELECT a.id FROM compute_allocations a
          JOIN compute_environments e ON e.id = a.environment_id
          WHERE e.tenant_id = $1
        )
        OR workload_id IN (
          SELECT w.id FROM compute_workloads w
          JOIN compute_environments e ON e.id = w.environment_id
          WHERE e.tenant_id = $1
        )
        """,
        [tenant_id]
      )

      Repo.query!(
        """
        DELETE FROM compute_workloads
        WHERE environment_id IN (SELECT id FROM compute_environments WHERE tenant_id = $1)
        """,
        [tenant_id]
      )

      Repo.query!(
        """
        DELETE FROM compute_allocations
        WHERE environment_id IN (SELECT id FROM compute_environments WHERE tenant_id = $1)
        """,
        [tenant_id]
      )

      Repo.query!(
        """
        DELETE FROM compute_provider_bindings
        WHERE environment_id IN (SELECT id FROM compute_environments WHERE tenant_id = $1)
           OR pool_id IN (SELECT id FROM compute_pools WHERE tenant_id = $1)
        """,
        [tenant_id]
      )

      Repo.query!("DELETE FROM compute_environments WHERE tenant_id = $1", [tenant_id])
      Repo.query!("DELETE FROM compute_pools WHERE tenant_id = $1", [tenant_id])
    end)
  end

  # ── Phase 5: Group S3 -> Groups.delete -> Station tombstones -> PG & Tenant S3

  defp erase_groups_and_tenant_remainder_step(tenant_id, group_ids, opts) do
    s3_budget = Keyword.get(opts, :s3_delete_budget, @default_s3_delete_budget)

    # 1. Drain group-scoped S3 prefixes BEFORE deleting `ctl/groups/{g}.json` so
    #    the group record stays as the cursor if a prefix spans multiple budgets.
    group_prefixes =
      Enum.flat_map(group_ids, &group_s3_prefixes_before_group_delete(tenant_id, &1))

    group_singles = Enum.flat_map(group_ids, &group_s3_singles_before_group_delete/1)

    with :ok <- delete_s3_singles_checked(group_singles),
         {:ok, remaining_budget} <-
           delete_s3_prefixes_bounded(group_prefixes, s3_budget, %{stage: :group_s3}),
         # 2. Official Group deletion (BrowserStorage, SSH, DeviceSecrets, Tailnet,
         #    TaskRoutingLearning, Colab group retirement, ctl/groups/{g}.json, Voice).
         #    Propagates any non-:not_found error so SSH/Tailnet/DeviceSecrets are
         #    never orphaned by prematurely deleting `ctl/groups/{g}.json`.
         :ok <-
           Enum.reduce_while(group_ids, :ok, fn group_id, :ok ->
             with :ok <- ignore_not_found(Groups.delete(group_id)),
                  :ok <- Stations.anonymize_group_tombstones(tenant_id, group_id) do
               _ = PluginCatalogCache.invalidate_group(group_id)
               {:cont, :ok}
             else
               {:error, reason} -> {:halt, {:error, {:group_delete_failed, group_id, reason}}}
             end
           end),
         # 3. Remaining tenant & group PG rows (preserving colab_* for 7-day Reaper,
         #    salix_station_revocations for 31 days, and anonymized salix_stations rows).
         :ok <- delete_remaining_pg_rows!(tenant_id, group_ids),
         # 4. Remaining tenant S3 prefixes first, then `ctl/tenants/{t}.json` last.
         {:ok, _final_rem} <-
           delete_s3_prefixes_bounded(
             tenant_s3_prefixes(tenant_id),
             remaining_budget,
             %{stage: :tenant_s3}
           ),
         :ok <- delete_s3_singles_checked(tenant_s3_singles(tenant_id)) do
      :ok
    end
  end

  defp delete_remaining_pg_rows!(tenant_id, group_ids) do
    with_pg_timeout(fn ->
      # Acquire all 4 group-triage admin advisory locks in fixed alphabetical
      # order and lock matching sources/chats top-down before deleting rows so
      # erasure shares the exact deadlock-free lock order with group triage ops.
      for provider <- ["feishu", "lark", "slack", "telegram"] do
        Repo.query!(
          "SELECT pg_advisory_xact_lock(hashtextextended('group_triage_admin:' || $1 || ':' || $2, 0))",
          [tenant_id, provider]
        )
      end

      for table <- ["lark_suite_triage_sources", "slack_group_triage_sources"] do
        Repo.query!(
          "SELECT 1 FROM #{table} WHERE tenant_id = $1 ORDER BY connect_id ASC FOR UPDATE",
          [tenant_id]
        )
      end

      for table <- ["lark_suite_triage_chats", "slack_group_triage_chats"] do
        Repo.query!(
          "SELECT 1 FROM #{table} WHERE tenant_id = $1 ORDER BY chat_id ASC, connect_id ASC FOR UPDATE",
          [tenant_id]
        )
      end

      for table <- [
            "agent_group_api_keys",
            "tenant_api_keys",
            "tenant_configs",
            "tenant_directory",
            "feishu_tenant_apps",
            "organization_drive_files",
            "cxo_read_targets",
            "device_runtime_locators",
            "local_file_refs",
            "salix_stillfail_links",
            "salix_stillfail_stations",
            "salix_stillfail_watches",
            "browser_bindings",
            "calendar_feed_subscriptions",
            "ifc_principal_facts",
            "ifc_receipts",
            "ifc_scope_facts",
            "ifc_scope_labels",
            "ifc_scope_members",
            "ifc_tag_clearances",
            "im_chat_presence",
            "meeting_calendar_settings",
            "feishu_mirror_backfill_connects",
            "feishu_mirror_containers",
            "lark_mirror_backfill_connects",
            "lark_mirror_containers",
            "triage_channel_context_entries",
            "lark_suite_triage_batches",
            "lark_suite_triage_chats",
            "lark_suite_triage_sources",
            "slack_group_triage_batches",
            "slack_group_triage_chats",
            "slack_group_triage_sources",
            "slack_group_triage_tenants",
            "slack_mirror_backfill_connects",
            "slack_mirror_channel_watermarks",
            "slack_triage_channels",
            "salix_llm_usage_hours"
          ] do
        Repo.query!("DELETE FROM #{table} WHERE tenant_id = $1", [tenant_id])
      end

      # Tables keyed by `scope = tenant_id` (default rows use reserved `__*_default__` scopes).
      for table <- [
            "oauth_provider_apps",
            "composio_settings",
            "browser_settings",
            "drive_settings",
            "signal_accounts"
          ] do
        Repo.query!("DELETE FROM #{table} WHERE scope = $1", [tenant_id])
      end

      if group_ids != [] do
        # Indexed via `(tenant_id, group_id)` leading primary/secondary keys.
        for table <- [
              "group_browser_storage",
              "slack_triage_thread_subscriptions",
              "station_task_sessions"
            ] do
          Repo.query!(
            "DELETE FROM #{table} WHERE tenant_id = $1 AND group_id = ANY($2)",
            [tenant_id, group_ids]
          )
        end

        # Indexed via `(group_id, ...)` leading primary keys.
        for table <- [
              "salix_capability_requests",
              "condensed_workspaces",
              "drive_bindings",
              "meeting_group_projections",
              "meeting_personal_group_memberships",
              "meeting_personal_preferences",
              "meeting_personal_preparations",
              "meeting_personal_recipients",
              "slack_router_thread_participations",
              "telegram_interactions",
              "task_routing_learning"
            ] do
          Repo.query!("DELETE FROM #{table} WHERE group_id = ANY($1)", [group_ids])
        end

        # Indexed via `(workspace_id, ...)` leading keys (`workspace_id` = `group_id`),
        # strict leaf-to-root FK order: records -> widgets -> spaces.
        for table <- [
              "home_widget_records",
              "home_widgets",
              "home_spaces",
              "home_workspace_revisions",
              "home_ui_views"
            ] do
          Repo.query!("DELETE FROM #{table} WHERE workspace_id = ANY($1)", [group_ids])
        end
      end

      # Clear pending IM mirror outbox rows carrying this tenant_id in JSONB `row`.
      for table <- [
            "feishu_mirror_outbox",
            "lark_mirror_outbox",
            "qq_mirror_outbox",
            "slack_mirror_outbox",
            "slack_mirror_source_writes"
          ] do
        Repo.query!("DELETE FROM #{table} WHERE row->>'tenant_id' = $1", [tenant_id])
      end
    end)
  end

  defp group_s3_prefixes_before_group_delete(tenant_id, group_id) do
    hex_g = Crypto.hex(group_id)

    [
      Keys.ctl_group_conversations_prefix(group_id),
      Keys.ctl_group_conversation_list_prefix(group_id),
      Keys.ctl_group_task_activity_prefix(group_id),
      "ctl/group_conversation_create_requests/#{group_id}/",
      Keys.ctl_group_conversation_delivery_wakeups_prefix(group_id),
      Keys.ctl_conversation_pins_prefix(group_id),
      Keys.ctl_task_order_prefix(group_id),
      Keys.ctl_capability_requests_prefix(group_id),
      "ctl/capability_request_surfaces/#{group_id}/",
      "ctl/governance_blocked_chats/#{group_id}/",
      Keys.ctl_im_slack_thread_bindings_prefix(group_id),
      "ctl/im_telegram_task_topics/#{group_id}/",
      "ctl/im_slack_thread_route_owners/#{hex_g}/",
      Keys.ctl_im_feishu_thread_participation_prefix(group_id),
      "ctl/im_feishu_thread_bindings/#{group_id}/",
      "ctl/im_lark_threads/#{group_id}/",
      "ctl/im_lark_thread_bindings/#{group_id}/",
      "ctl/im_whitelist_requests/#{group_id}/",
      "ctl/im_inbound_blocks/#{group_id}/",
      Keys.ctl_privacy_cft_bindings_prefix(group_id),
      Keys.ctl_agent_worker_tool_idempotency_prefix(group_id),
      Keys.ctl_calendars_prefix(group_id),
      Keys.ctl_task_calendar_changes_prefix(group_id),
      "ctl/task_calendar_change_states/#{group_id}/",
      Keys.ctl_meeting_plans_dir(group_id),
      "ctl/integration_materializations/#{hex_g}/",
      "ctl/meet/member_preparer/#{group_id}/",
      "ctl/meet/calendar_autojoin/members/#{group_id}/",
      Keys.ctl_oauth_group_bindings_prefix(group_id),
      Keys.ctl_group_live_sandboxes_prefix(tenant_id, group_id),
      "ctl/tenants/#{tenant_id}/groups/#{group_id}/"
    ]
  end

  defp group_s3_singles_before_group_delete(group_id) do
    [
      Keys.ctl_group_task_activity_rebuild(group_id),
      Keys.ctl_privacy_cft_sweep(group_id),
      Keys.ctl_task_calendar_repair_track(group_id),
      Keys.ctl_vm(group_id),
      Keys.meet_agent(group_id),
      Keys.ctl_meet_calendar_index(group_id),
      Keys.ctl_meet_calendar_projection(group_id),
      Keys.ctl_skill_scope_group(group_id)
    ]
  end

  defp tenant_s3_prefixes(tenant_id) do
    [
      "ctl/tenants/#{tenant_id}/",
      Keys.ctl_private_templates_prefix(tenant_id),
      Keys.ctl_initial_agents_prefix(tenant_id),
      Keys.ctl_api_keys_prefix(tenant_id),
      "ctl/tenant_configs/#{tenant_id}/",
      Keys.ctl_oauth_provider_apps_prefix(tenant_id),
      "ctl/bridge/#{tenant_id}/",
      "ctl/bridge/cursors/#{tenant_id}/",
      "ctl/live_sandboxes/#{tenant_id}/"
    ]
  end

  defp tenant_s3_singles(tenant_id) do
    [
      Keys.ctl_tenant(tenant_id),
      Keys.ctl_skill_scope_tenant(tenant_id),
      Keys.ctl_composio_settings(tenant_id),
      Keys.ctl_feishu_tenant_app(tenant_id)
    ]
  end

  # ── Bounded S3 & R2 deleters (propagating errors) ───────────────────────

  defp delete_s3_key_checked(key) do
    case S3.delete(key) do
      :ok -> :ok
      {:ok, _} -> :ok
      {:error, :not_found} -> :ok
      {:error, reason} -> {:error, {:s3_delete_failed, key, reason}}
    end
  end

  defp delete_s3_singles_checked(keys) do
    Enum.reduce_while(keys, :ok, fn key, :ok ->
      case delete_s3_key_checked(key) do
        :ok -> {:cont, :ok}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  defp delete_s3_prefixes_bounded(prefixes, budget, more_meta) do
    Enum.reduce_while(prefixes, {:ok, budget}, fn prefix, {:ok, remaining} ->
      case delete_s3_prefix_bounded(prefix, remaining) do
        {:ok, deleted} ->
          {:cont, {:ok, max(remaining - deleted, 0)}}

        {:more, deleted} ->
          total_deleted = budget - remaining + deleted
          {:halt, {:more, Map.merge(more_meta, %{prefix: prefix, deleted: total_deleted})}}

        {:error, reason} ->
          {:halt, {:error, reason}}
      end
    end)
  end

  defp delete_s3_prefix_bounded(_prefix, 0), do: {:more, 0}

  defp delete_s3_prefix_bounded(prefix, budget) when budget > 0 do
    do_delete_s3_prefix_bounded(prefix, budget, 0)
  end

  defp do_delete_s3_prefix_bounded(_prefix, 0, deleted), do: {:more, deleted}

  defp do_delete_s3_prefix_bounded(prefix, remaining, deleted) do
    max_keys = min(remaining, 100)

    case S3.list(prefix, max_keys: max_keys) do
      {:ok, %{objects: []}} ->
        {:ok, deleted}

      {:ok, %{objects: objects, next: next}} ->
        delete_result =
          Enum.reduce_while(objects, :ok, fn %{key: key}, :ok ->
            case delete_s3_key_checked(key) do
              :ok -> {:cont, :ok}
              {:error, _} = err -> {:halt, err}
            end
          end)

        with :ok <- delete_result do
          count = length(objects)
          new_deleted = deleted + count
          new_remaining = remaining - count

          cond do
            is_nil(next) -> {:ok, new_deleted}
            new_remaining <= 0 -> {:more, new_deleted}
            true -> do_delete_s3_prefix_bounded(prefix, new_remaining, new_deleted)
          end
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp delete_r2_prefix_bounded(_prefix, 0), do: {:more, 0}

  defp delete_r2_prefix_bounded(prefix, budget) when budget > 0 do
    do_delete_r2_prefix_bounded(prefix, budget, 0)
  end

  defp do_delete_r2_prefix_bounded(_prefix, 0, deleted), do: {:more, deleted}

  defp do_delete_r2_prefix_bounded(prefix, remaining, deleted) do
    max_keys = min(remaining, 100)

    case ArchiveR2.list(prefix, max_keys) do
      {:ok, %{keys: []}} ->
        {:ok, deleted}

      {:ok, %{keys: keys, complete: complete?}} when is_list(keys) ->
        del_res =
          Enum.reduce_while(keys, :ok, fn item, :ok ->
            key =
              case item do
                %{key: k} -> k
                k when is_binary(k) -> k
                _ -> nil
              end

            if is_binary(key) do
              case ArchiveR2.delete(key) do
                :ok -> {:cont, :ok}
                {:error, reason} -> {:halt, {:error, {:r2_delete_failed, reason}}}
              end
            else
              {:cont, :ok}
            end
          end)

        with :ok <- del_res do
          count = length(keys)
          new_deleted = deleted + count
          new_remaining = remaining - count

          cond do
            complete? -> {:ok, new_deleted}
            new_remaining <= 0 -> {:more, new_deleted}
            true -> do_delete_r2_prefix_bounded(prefix, new_remaining, new_deleted)
          end
        end

      # ArchiveR2 is optional in dev/test or deployments without R2 credentials.
      {:error, :r2_archive_unavailable} ->
        {:ok, deleted}
    end
  end

  # ── Helpers ─────────────────────────────────────────────────────────────

  defp with_pg_timeout(fun) do
    case Repo.transaction(
           fn ->
             Repo.query!("SET LOCAL statement_timeout = '#{@pg_statement_timeout_ms}ms'")
             Repo.query!("SET LOCAL lock_timeout = '#{@pg_lock_timeout_ms}ms'")
             fun.()
             :ok
           end,
           timeout: @pg_statement_timeout_ms + 5_000
         ) do
      {:ok, :ok} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp extract_manifest_blob_keys(%{vfs: vfs}) when is_map(vfs), do: extract_vfs_blobs(vfs)
  defp extract_manifest_blob_keys(%{"vfs" => vfs}) when is_map(vfs), do: extract_vfs_blobs(vfs)
  defp extract_manifest_blob_keys(_other), do: []

  defp extract_vfs_blobs(vfs) do
    vfs
    |> Map.values()
    |> Enum.flat_map(fn
      %{"ref" => %{"uuid" => uuid}} when is_binary(uuid) and uuid != "" ->
        [Keys.blob(uuid)]

      %{ref: %{uuid: uuid}} when is_binary(uuid) and uuid != "" ->
        [Keys.blob(uuid)]

      %{"ref" => %{uuid: uuid}} when is_binary(uuid) and uuid != "" ->
        [Keys.blob(uuid)]

      _ ->
        []
    end)
    |> Enum.uniq()
  end

  defp ignore_not_found({:error, :not_found}), do: :ok
  defp ignore_not_found(other), do: other
end
