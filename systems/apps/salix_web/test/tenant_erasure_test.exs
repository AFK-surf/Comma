defmodule SalixWeb.TenantErasureTest do
  use SystemsClock.Case, async: false
  use SalixAgent.TestSupport.Settle, scope: ["Elixir.Salix"]

  alias Salix.Control.{GroupApiKeys, Groups, TenantErasure, Tenants}
  alias SalixAgent.AgentWorkspace
  alias SalixAgent.SessionHistory.Hot, as: SessionHistoryHot
  alias SalixIM.{ConversationServer, ProviderIdentity}

  alias SalixStore.{
    Blob,
    ConversationSearch,
    CutoverMarkers,
    Keys,
    Repo,
    S3,
    Stations,
    TenantPurgeQueue
  }

  defmodule FakeComposioClient do
    def list_triggers(_settings, group_id),
      do: {:ok, %{"items" => [%{"id" => "trg_" <> group_id}]}}

    def manage_trigger(_settings, group_id, id, "delete") do
      :ets.insert(:tenant_erasure_composio_log, {{:trigger_deleted, group_id, id}, true})
      :ok
    end

    def list_connected_accounts_all(_settings, group_id),
      do: {:ok, [%{"id" => "ca_" <> group_id, "user_id" => group_id}]}

    def get_connected_account(_settings, "ca_" <> group_id = id),
      do: {:ok, %{"id" => id, "user_id" => group_id}}

    def delete_connected_account(_settings, id) do
      :ets.insert(:tenant_erasure_composio_log, {{:account_deleted, id}, true})
      :ok
    end
  end

  setup do
    SalixAgent.TestSupport.stop_all_agents()
    prev_store = SystemsRuntime.get_env(:salix_store, :s3_backend)
    prev_composio = SystemsRuntime.get_env(:salix_web, :composio_client_mod)
    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
    SystemsRuntime.put_env(:salix_web, :composio_client_mod, FakeComposioClient)

    if :ets.whereis(:tenant_erasure_composio_log) == :undefined do
      :ets.new(:tenant_erasure_composio_log, [:named_table, :public, :set])
    else
      :ets.delete_all_objects(:tenant_erasure_composio_log)
    end

    if SystemsRuntime.Proc.whereis(SalixStore.S3.Fake) do
      SalixStore.S3.Fake.reset()
    else
      start_supervised!(SalixStore.S3.Fake)
    end

    marker_name = TenantErasure.blob_backfill_marker()
    prev_marker = CutoverMarkers.get(marker_name)

    CutoverMarkers.record(marker_name, %{
      "phase" => "complete",
      "processed" => 0,
      "failed" => 0
    })

    on_exit(fn ->
      SalixAgent.TestSupport.stop_all_agents()
      SystemsRuntime.put_env(:salix_store, :s3_backend, prev_store)

      if is_nil(prev_marker) do
        Repo.query!("DELETE FROM salix_cutover_markers WHERE name = $1", [marker_name])
      else
        CutoverMarkers.record(marker_name, prev_marker)
      end

      if is_nil(prev_composio),
        do: SystemsRuntime.delete_env(:salix_web, :composio_client_mod),
        else: SystemsRuntime.put_env(:salix_web, :composio_client_mod, prev_composio)
    end)

    :ok
  end

  defp drain_erasure!(tenant_id, opts, max_steps \\ 20)

  defp drain_erasure!(_tenant_id, _opts, 0), do: flunk("tenant erasure did not converge")

  defp drain_erasure!(tenant_id, opts, remaining) do
    case TenantErasure.erase_step(tenant_id, opts) do
      {:ok, summary} ->
        summary

      {:more, _progress} ->
        # Allow async ConversationActor tombstone cleanup to settle between steps.
        settle_until(fn -> true end)
        drain_erasure!(tenant_id, opts, remaining - 1)

      {:error, reason} ->
        flunk("unexpected tenant erasure error: #{inspect(reason)}")
    end
  end

  defp seed_agent_with_workspace_and_history!(tenant_id, group_id, opts \\ []) do
    hidden? = Keyword.get(opts, :hidden, false)
    role = Keyword.get(opts, :role, "worker")

    {:ok, agent} =
      SalixAgent.Control.create(
        %{"group_id" => group_id, "name" => "Agent", "role" => role, "hidden" => hidden?},
        tenant_id
      )

    agent_id = agent["agent_id"]

    # Seed workspace manifest with a canonical blob ref.
    {:ok, ref} = Blob.put(agent_id, "secret body")
    blob_key = Keys.blob(ref.uuid)

    ws_state = %AgentWorkspace.State{
      agent_id: agent_id,
      vfs: %{
        "/notes/private.txt" => %{
          "ref" => %{
            "kind" => ref.kind,
            "uuid" => ref.uuid,
            "size" => ref.size,
            "hash" => ref.hash
          },
          "size" => ref.size,
          "hash" => ref.hash
        }
      }
    }

    {:ok, _} =
      S3.put(Keys.agent_workspace_state(agent_id), SalixStore.Codec.encode_snapshot(ws_state))

    # Seed extra agent S3 objects.
    {:ok, _} = S3.put(Keys.agent_session_birth(agent_id, "sess_1"), "{}")
    {:ok, _} = S3.put(Keys.site_doc_namespaces(agent_id), "{}")

    # Seed hot session history rows.
    Repo.query!(
      """
      INSERT INTO agent_session_history_states (agent_id, session_id, indexed_through, cold_through, target_seq)
      VALUES ($1, 'sess_1', 1, 0, 1)
      """,
      [agent_id]
    )

    Repo.query!(
      """
      INSERT INTO agent_session_history_documents (agent_id, session_id, seq, part, text, kind, tool_name, label)
      VALUES ($1, 'sess_1', 1, 0, 'private transcript', 'message', '', '{}'::jsonb)
      """,
      [agent_id]
    )

    {agent_id, blob_key}
  end

  test "erases a personal tenant end-to-end while keeping anonymized station tombstones, revocations, purge queue, and bystander intact" do
    {:ok, victim_tenant} = Tenants.create(%{"name" => "Personal Victim"})
    victim_tid = victim_tenant["tenant_id"]
    {:ok, victim_group} = Groups.create(%{"name" => "Personal Group"}, victim_tid)
    victim_gid = victim_group["group_id"]

    {:ok, bystander_tenant} = Tenants.create(%{"name" => "Bystander"})
    bystander_tid = bystander_tenant["tenant_id"]
    {:ok, bystander_group} = Groups.create(%{"name" => "Bystander Group"}, bystander_tid)
    bystander_gid = bystander_group["group_id"]

    # API keys.
    {:ok, %{"key" => victim_tkey}} = Tenants.create_api_key(victim_tid, %{"name" => "k1"})

    {:ok, %{"key" => victim_gkey}} =
      GroupApiKeys.create(victim_gid, victim_tid, %{"name" => "gk1"}, "tenant_api")

    {:ok, %{"key" => bystander_tkey}} = Tenants.create_api_key(bystander_tid, %{"name" => "bk1"})

    # Visible + hidden agents (including hidden meeting-style agent).
    {victim_worker, victim_blob} = seed_agent_with_workspace_and_history!(victim_tid, victim_gid)

    {victim_hidden, victim_hidden_blob} =
      seed_agent_with_workspace_and_history!(victim_tid, victim_gid, hidden: true)

    {bystander_worker, bystander_blob} =
      seed_agent_with_workspace_and_history!(bystander_tid, bystander_gid)

    # Conversation through official ConversationServer.
    {:ok, victim_conv} =
      ConversationServer.create_group_conversation(victim_gid, %{
        "kind" => "user_chat",
        "title" => "Private Chat"
      })

    {:ok, bystander_conv} =
      ConversationServer.create_group_conversation(bystander_gid, %{
        "kind" => "user_chat",
        "title" => "Bystander Chat"
      })

    # Seed conversation_search_states + conversation_search_documents + jobs.
    gen = ConversationSearch.writer_generation() |> elem(1)

    Repo.query!(
      """
      INSERT INTO conversation_search_states
        (writer_generation, agent_group_id, conversation_id, conversation_kind, title, source_version)
      VALUES ($1, $2, $3, 'agent_task', 'Private Search', 1)
      """,
      [gen, victim_gid, victim_conv["conversation_id"]]
    )

    Repo.query!(
      """
      INSERT INTO conversation_search_states
        (writer_generation, agent_group_id, conversation_id, conversation_kind, title, source_version)
      VALUES ($1, $2, $3, 'agent_task', 'Bystander Search', 1)
      """,
      [gen, bystander_gid, bystander_conv["conversation_id"]]
    )

    # IM connect object with secret + provider identity reservation.
    connect_id = SalixStore.Ids.new_connect_id()
    connect_key = Keys.ctl_im_connect(victim_gid, connect_id)
    app_id = "victim-feishu-app-#{connect_id}"

    {:ok, _} =
      SalixStore.CasRecord.create(connect_key, %{
        "tenant_id" => victim_tid,
        "group_id" => victim_gid,
        "connect_id" => connect_id,
        "provider" => "feishu",
        "app_id" => app_id,
        "app_secret" => "super-secret-bot-token"
      })

    :ok = ProviderIdentity.reserve_provider("feishu", app_id, victim_tid, victim_gid, connect_id)

    # Station row + station revocation row.
    now = SystemsClock.utc_now()
    station_id = Base.encode16(:crypto.hash(:sha256, victim_gid), case: :lower)

    Repo.query!(
      """
      INSERT INTO salix_stations
        (id, tenant_id, group_id, name, version, kind, enrolled_by, enrolled_at, last_seen_at, inserted_at, updated_at)
      VALUES ($1, $2, $3, 'Alice MacBook', '1.2.3', 'device', 'usr_alice', $4, $4, $4, $4)
      """,
      [station_id, victim_tid, victim_gid, now]
    )

    _ = SalixStore.Stations.Revocations.revoke([{victim_tid, victim_gid}], "sub", "usr_alice")

    # Tenant/group settings & archive objects.
    Repo.query!(
      "INSERT INTO composio_settings (scope, api_key, enabled, updated_at) VALUES ($1, 'ck_secret', true, $2)",
      [victim_tid, now]
    )

    Repo.query!(
      """
      INSERT INTO salix_llm_usage_hours
        (day, key, tenant_id, group_id, hour, session_id, model, calls, unpriced_calls, input, output, cache_read, cache_write, cost)
      VALUES ($1, $2, $3, $4, $5, 'sess_1', 'gpt', 1, 0, 10, 5, 0, 0, 0.0)
      """,
      [
        DateTime.to_date(now),
        "k_#{victim_gid}",
        victim_tid,
        victim_gid,
        DateTime.truncate(now, :second)
      ]
    )

    vm_archive_key = "compute/cloudflare-archives/#{URI.encode(victim_gid)}/op1/0"
    {:ok, _} = S3.put(vm_archive_key, "archive-bytes")

    # Run bounded primary erasure to completion; manifest blobs are always
    # deleted once the cutover marker is cleanly complete, and TenantPurgeQueue
    # stays at pass = 0 until delayed second_pass completes.
    summary = drain_erasure!(victim_tid, group_ids: [victim_gid])

    assert summary.tenant_id == victim_tid

    # API keys revoked.
    assert {:error, _} = Tenants.validate_api_key(victim_tkey)
    assert {:error, _} = GroupApiKeys.validate(victim_gkey)
    assert {:ok, ^bystander_tid, _} = Tenants.validate_api_key(bystander_tkey)

    # Tenant, group, agents, conversations, search, hot history, IM secrets, blobs, VM archive all gone.
    assert {:error, :not_found} = Tenants.get(victim_tid)
    assert {:error, :not_found} = Groups.get(victim_gid)

    assert [[0]] =
             Repo.query!("SELECT count(*) FROM salix_agents WHERE tenant_id = $1", [victim_tid]).rows

    assert [[0]] =
             Repo.query!("SELECT count(*) FROM salix_conversations WHERE group_id = $1", [
               victim_gid
             ]).rows

    assert [[0]] =
             Repo.query!(
               "SELECT count(*) FROM conversation_search_states WHERE agent_group_id = $1",
               [victim_gid]
             ).rows

    assert [[0]] =
             Repo.query!(
               "SELECT count(*) FROM agent_session_history_states WHERE agent_id = ANY($1)",
               [[victim_worker, victim_hidden]]
             ).rows

    assert [[0]] =
             Repo.query!("SELECT count(*) FROM composio_settings WHERE scope = $1", [victim_tid]).rows

    assert [[0]] =
             Repo.query!("SELECT count(*) FROM salix_llm_usage_hours WHERE tenant_id = $1", [
               victim_tid
             ]).rows

    assert {:error, :not_found} = S3.get(connect_key)
    assert {:error, :not_found} = S3.get(Keys.ctl_im_provider_identity("feishu", app_id))
    assert {:error, :not_found} = S3.get(victim_blob)
    assert {:error, :not_found} = S3.get(victim_hidden_blob)
    assert {:error, :not_found} = S3.get(vm_archive_key)

    # Composio remote trigger & connected account were deleted.
    assert [{{:trigger_deleted, ^victim_gid, _}, true}] =
             :ets.lookup(
               :tenant_erasure_composio_log,
               {:trigger_deleted, victim_gid, "trg_" <> victim_gid}
             )

    assert [{{:account_deleted, _}, true}] =
             :ets.lookup(:tenant_erasure_composio_log, {:account_deleted, "ca_" <> victim_gid})

    # Station tombstone row preserved & anonymized; revocations preserved.
    assert [["Removed Station", nil, nil, nil, removed_at]] =
             Repo.query!(
               "SELECT name, version, enrolled_by, last_seen_at, removed_at FROM salix_stations WHERE id = $1",
               [station_id]
             ).rows

    refute is_nil(removed_at)
    assert Stations.enrolled_station?(station_id)

    assert [[rev_count]] =
             Repo.query!(
               "SELECT count(*) FROM salix_station_revocations WHERE tenant_id = $1 AND group_id = $2",
               [victim_tid, victim_gid]
             ).rows

    assert rev_count >= 1

    # Former agent_ids durably queued at pass = 0 until delayed second_pass runs.
    queued = TenantPurgeQueue.get(victim_tid)
    assert queued.status == "pending"
    assert queued.pass == 0
    assert Enum.sort(queued.agent_ids) == Enum.sort([victim_worker, victim_hidden])

    assert {:ok, %{second_pass: true}} =
             TenantErasure.erase_step(victim_tid, group_ids: [victim_gid], second_pass: true)

    assert %{status: "pending", pass: 1} = TenantPurgeQueue.get(victim_tid)

    # Bystander completely untouched.
    assert {:ok, _} = Tenants.get(bystander_tid)
    assert {:ok, _} = Groups.get(bystander_gid)

    assert [[1]] =
             Repo.query!("SELECT count(*) FROM salix_agents WHERE agent_id = $1", [
               bystander_worker
             ]).rows

    assert [[1]] =
             Repo.query!("SELECT count(*) FROM salix_conversations WHERE group_id = $1", [
               bystander_gid
             ]).rows

    assert [[1]] =
             Repo.query!(
               "SELECT count(*) FROM conversation_search_states WHERE agent_group_id = $1",
               [bystander_gid]
             ).rows

    assert {:ok, _} = S3.get(bystander_blob)
  end

  test "refuses protected CFT / CXO / privacy tenants, defers erasure until blob backfill completes cleanly, and propagates manifest read errors" do
    # CFT product tenant is refused.
    cft_tid = SalixStore.Ids.new_tenant_id()
    {:ok, _} = Tenants.create_preallocated(%{"name" => "Company", "product" => "cft"}, cft_tid)
    assert {:error, :protected_tenant} = TenantErasure.erase_step(cft_tid)
    assert {:ok, _} = Tenants.get(cft_tid)

    # Personal tenant defers without touching manifest or blobs when the
    # forwarded_blob_isolation_v1 cutover marker is absent or has failed > 0.
    {:ok, tenant} = Tenants.create(%{"name" => "Deferred Until Backfill"})
    tid = tenant["tenant_id"]
    {:ok, group} = Groups.create(%{"name" => "Group"}, tid)
    gid = group["group_id"]
    {agent_id, blob_key} = seed_agent_with_workspace_and_history!(tid, gid)

    Repo.query!("DELETE FROM salix_cutover_markers WHERE name = $1", [
      TenantErasure.blob_backfill_marker()
    ])

    assert {:defer, :blob_backfill_incomplete} =
             TenantErasure.erase_step(tid, group_ids: [gid])

    assert {:ok, _} = S3.get(Keys.agent_workspace_state(agent_id))
    assert {:ok, _} = S3.get(blob_key)

    # Marker marked complete with failed > 0 still defers fail-closed.
    CutoverMarkers.record(TenantErasure.blob_backfill_marker(), %{
      "phase" => "complete",
      "processed" => 1,
      "failed" => 1
    })

    assert {:defer, :blob_backfill_incomplete} =
             TenantErasure.erase_step(tid, group_ids: [gid])

    assert {:ok, _} = S3.get(Keys.agent_workspace_state(agent_id))
    assert {:ok, _} = S3.get(blob_key)

    # Once marker is cleanly complete, a transient S3 error reading the manifest
    # propagates instead of silently skipping blob deletion and deleting the manifest.
    CutoverMarkers.record(TenantErasure.blob_backfill_marker(), %{
      "phase" => "complete",
      "processed" => 1,
      "failed" => 0
    })

    manifest_key = Keys.agent_workspace_state(agent_id)
    SalixStore.S3.Fake.set_fault({:fail, 503, :get, manifest_key})
    assert {:error, {:manifest_read_failed, _}} = TenantErasure.erase_step(tid, group_ids: [gid])
    SalixStore.S3.Fake.set_fault(nil)
    assert {:ok, _} = S3.get(manifest_key)
    assert {:ok, _} = S3.get(blob_key)

    # Retry succeeds and deletes both manifest and blob.
    drain_erasure!(tid, group_ids: [gid])
    assert {:error, :not_found} = S3.get(manifest_key)
    assert {:error, :not_found} = S3.get(blob_key)
  end

  test "erases a tenant's Slack group triage records and keeps a bystander's" do
    tenants =
      for name <- ["Erased", "Bystander"] do
        {:ok, tenant} = Tenants.create(%{"name" => name})
        tid = tenant["tenant_id"]
        {:ok, group} = Groups.create(%{"name" => "Group"}, tid)
        gid = group["group_id"]
        now = SystemsClock.utc_now()

        {:ok, _source} =
          SalixStore.SlackGroupTriage.upsert_source(%{
            tenant_id: tid,
            provider: "slack",
            connect_id: "con_slack",
            group_id: gid,
            router_agent_id: "agt_router",
            enabled: true
          })

        {:ok, _chat} =
          SalixStore.SlackGroupTriage.add_or_enable_chat(%{
            tenant_id: tid,
            provider: "slack",
            connect_id: "con_slack",
            group_id: gid,
            chat_id: "C0RD"
          })

        {:ok, :appended, _id} =
          SalixStore.SlackGroupTriage.append_ambient_message(
            %{
              tenant_id: tid,
              provider: "slack",
              group_id: gid,
              connect_id: "con_slack",
              router_agent_id: "agt_router",
              chat_id: "C0RD"
            },
            %{message_id: "1795080000.000100", text: "hi", sent_at_ms: 1_795_080_000_000}
          )

        Repo.query!(
          """
          INSERT INTO slack_group_triage_tenants (tenant_id, updated_by, inserted_at, updated_at)
          VALUES ($1, 'erasure_test', $2, $2)
          """,
          [tid, now]
        )

        {tid, gid}
      end

    [{erased, erased_group}, {bystander, _group}] = tenants
    drain_erasure!(erased, group_ids: [erased_group])

    counts = fn tid ->
      for table <-
            ~w(slack_group_triage_batches slack_group_triage_chats slack_group_triage_sources slack_group_triage_tenants) do
        [[count]] =
          Repo.query!("SELECT count(*)::int FROM #{table} WHERE tenant_id = $1", [tid]).rows

        count
      end
    end

    assert counts.(erased) == [0, 0, 0, 0]
    assert counts.(bystander) == [1, 1, 1, 1]

    for table <-
          ~w(slack_group_triage_batches slack_group_triage_chats slack_group_triage_sources slack_group_triage_tenants) do
      Repo.query!("DELETE FROM #{table} WHERE tenant_id = $1", [bystander])
    end
  end

  test "paginates across agents using salix_agents as cursor and unions agent_ids in purge queue" do
    {:ok, tenant} = Tenants.create(%{"name" => "Paginated"})
    tid = tenant["tenant_id"]
    {:ok, group} = Groups.create(%{"name" => "Group"}, tid)
    gid = group["group_id"]

    {a1, _} = seed_agent_with_workspace_and_history!(tid, gid)
    {a2, _} = seed_agent_with_workspace_and_history!(tid, gid)

    assert {:more, %{stage: :agents}} =
             TenantErasure.erase_step(tid, group_ids: [gid], agent_batch: 1)

    assert {:ok, _} =
             TenantErasure.erase_step(tid, group_ids: [gid], agent_batch: 1)

    queued = TenantPurgeQueue.get(tid)
    assert Enum.sort(queued.agent_ids) == Enum.sort([a1, a2])
    assert {:ok, %{deleted: 0, remaining?: false}} = SessionHistoryHot.delete_agent_batch(a1)

    assert {:ok, %{states_deleted: 0, jobs_deleted: 0, remaining?: false}} =
             ConversationSearch.delete_group_batch(gid)

    assert {:ok, _} = Blob.put(a1, "check")
  end

  test "propagates external Composio teardown errors before deleting local settings and fails closed on S3 safety-gate error" do
    defmodule FailingComposioClient do
      def list_triggers(_settings, _group_id), do: {:error, :upstream_503}
      def manage_trigger(_settings, _group_id, _id, _action), do: :ok
      def list_connected_accounts_all(_settings, _group_id), do: {:ok, []}
    end

    {:ok, tenant} = Tenants.create(%{"name" => "Fail Closed"})
    tid = tenant["tenant_id"]
    {:ok, group} = Groups.create(%{"name" => "Group"}, tid)
    gid = group["group_id"]
    now = SystemsClock.utc_now()

    Repo.query!(
      "INSERT INTO composio_settings (scope, api_key, enabled, updated_at) VALUES ($1, 'ck_keep', true, $2)",
      [tid, now]
    )

    SystemsRuntime.put_env(:salix_web, :composio_client_mod, FailingComposioClient)

    assert {:error, {:composio_list_triggers_failed, :upstream_503}} =
             TenantErasure.erase_step(tid, group_ids: [gid])

    # Local credentials & tenant record must remain intact for retry.
    assert [[1]] =
             Repo.query!("SELECT count(*) FROM composio_settings WHERE scope = $1", [tid]).rows

    assert {:ok, _} = Tenants.get(tid)

    # Safety gate fails closed when listing group records errors.
    SystemsRuntime.put_env(:salix_web, :composio_client_mod, FakeComposioClient)
    group_prefix = Keys.ctl_groups_prefix_for_tenant(tid)
    SalixStore.S3.Fake.set_fault({:fail, 503, :list, group_prefix})
    assert {:error, _} = TenantErasure.erase_step(tid, group_ids: [gid])
    assert {:ok, _} = Tenants.get(tid)
  end

  test "drains IM connect S3 state before deleting connect cursor, handles orphaned conversations, and re-sweeps agent S3 on second pass" do
    {:ok, tenant} = Tenants.create(%{"name" => "Cursor Test"})
    tid = tenant["tenant_id"]
    {:ok, group} = Groups.create(%{"name" => "Group"}, tid)
    gid = group["group_id"]

    # Seed an IM connect with 3 state objects and a tight s3_delete_budget of 2.
    connect_id = SalixStore.Ids.new_connect_id()
    connect_key = Keys.ctl_im_connect(gid, connect_id)

    {:ok, _} =
      SalixStore.CasRecord.create(connect_key, %{
        "tenant_id" => tid,
        "group_id" => gid,
        "connect_id" => connect_id,
        "provider" => "telegram",
        "bot_token" => "tok_secret",
        "oauth_state" => "erasure-oauth-state"
      })

    {:ok, _} = S3.put(Keys.ctl_im_polled_connect(connect_id), "{}")
    {:ok, _} = S3.put(Keys.ctl_im_slack_oauth_state("erasure-oauth-state"), "{}")

    for i <- 1..3 do
      {:ok, _} = S3.put(Keys.ctl_im_telegram_chat(connect_id, "chat_#{i}"), "{}")
    end

    # First step with s3_delete_budget: 2 pauses at :im_connect_s3 WITHOUT deleting connect_key.
    assert {:more, %{stage: :im_connect_s3, connect_id: ^connect_id}} =
             TenantErasure.erase_step(tid, group_ids: [gid], s3_delete_budget: 2)

    assert {:ok, _} = S3.get(connect_key)

    # Seed an agent & finish erasure with normal budget.
    {agent_id, _} = seed_agent_with_workspace_and_history!(tid, gid)
    drain_erasure!(tid, group_ids: [gid])

    assert {:error, :not_found} = S3.get(connect_key)
    assert {:error, :not_found} = S3.get(Keys.ctl_im_polled_connect(connect_id))
    assert {:error, :not_found} = S3.get(Keys.ctl_im_slack_oauth_state("erasure-oauth-state"))
    assert {:error, :not_found} = S3.get(Keys.ctl_im_telegram_chat(connect_id, "chat_3"))
    assert TenantPurgeQueue.phase1_completed?(tid)

    # Simulate a late write under agents/{agent_id}/ after primary pass completed.
    late_key = Keys.agent_session_birth(agent_id, "late_sess")
    {:ok, _} = S3.put(late_key, "{}")

    assert {:ok, %{second_pass: true}} =
             TenantErasure.erase_step(tid, group_ids: [gid], second_pass: true)

    assert {:error, :not_found} = S3.get(late_key)
  end

  test "erases a tenant whose Slack connect has a malformed non-string oauth_state" do
    {:ok, tenant} = Tenants.create(%{"name" => "Malformed Slack OAuth Test"})
    tid = tenant["tenant_id"]
    {:ok, group} = Groups.create(%{"name" => "Group"}, tid)
    gid = group["group_id"]

    connect_id = SalixStore.Ids.new_connect_id()
    connect_key = Keys.ctl_im_connect(gid, connect_id)

    {:ok, _} =
      SalixStore.CasRecord.create(connect_key, %{
        "tenant_id" => tid,
        "group_id" => gid,
        "connect_id" => connect_id,
        "provider" => "slack",
        "status" => "connected",
        "oauth_state" => %{}
      })

    drain_erasure!(tid, group_ids: [gid])
    assert {:error, :not_found} = S3.get(connect_key)
  end

  test "erases triage_channel_context_entries including supersede chains while preserving unrelated tenants" do
    {:ok, tenant} = Tenants.create(%{"name" => "Channel Context Erasure Target"})
    tid = tenant["tenant_id"]
    {:ok, group} = Groups.create(%{"name" => "Group"}, tid)
    gid = group["group_id"]

    {:ok, other_tenant} = Tenants.create(%{"name" => "Channel Context Erasure Other"})
    other_tid = other_tenant["tenant_id"]

    :ok =
      SalixStore.CutoverMarkers.record("channel_context_table_v1", %{
        "phase" => "complete",
        "failed" => 0,
        "backfill_complete" => true,
        "families_completed" => ["lark_suite", "slack"]
      })

    on_exit(fn ->
      Repo.query!("DELETE FROM triage_channel_context_entries WHERE tenant_id IN ($1, $2)", [
        tid,
        other_tid
      ])

      Repo.query!("DELETE FROM slack_group_triage_chats WHERE tenant_id IN ($1, $2)", [
        tid,
        other_tid
      ])

      Repo.query!("DELETE FROM slack_group_triage_sources WHERE tenant_id IN ($1, $2)", [
        tid,
        other_tid
      ])

      Repo.query!("DELETE FROM salix_cutover_markers WHERE name = 'channel_context_table_v1'", [])
    end)

    for {t, c, p} <- [{tid, "con-er-1", "proj-er-1"}, {other_tid, "con-er-2", "proj-er-2"}] do
      {:ok, _} =
        SalixStore.SlackGroupTriage.upsert_source(%{
          tenant_id: t,
          provider: "slack",
          connect_id: c,
          group_id: gid,
          router_agent_id: "r-er",
          enabled: true
        })

      {:ok, ch} =
        SalixStore.SlackGroupTriage.add_or_enable_chat(
          %{
            tenant_id: t,
            provider: "slack",
            connect_id: c,
            chat_id: "C_ER",
            group_id: gid,
            chat_name: "C_ER"
          },
          knowledge_project_id: p
        )

      bind = %{
        tenant_id: t,
        provider: "slack",
        connect_id: c,
        chat_id: "C_ER",
        channel_key: "slack:C_ER",
        authority_generation: ch.authority_generation
      }

      for step <- 1..3 do
        {:ok, _} =
          SalixStore.TriageProductRuntime.record_group_triage_context(
            p,
            "a1",
            "er-#{t}-#{step}",
            [
              %{
                "kind" => "decision",
                "subject" => "Erasure Chain",
                "value" => "v-#{step}",
                "confidence" => "explicit",
                "source_refs" => ["slack://T/C_ER/#{step}"],
                "source_attribution" => [
                  %{
                    "source_ref" => "slack://T/C_ER/#{step}",
                    "actor_id" => "slack:U1",
                    "message_ts" => ch.min_evidence_at_ms + step * 10_000,
                    "ts_verified" => true
                  }
                ]
              }
            ],
            channel: bind
          )
      end
    end

    drain_erasure!(tid, group_ids: [gid])

    assert %{rows: [[0]]} =
             Repo.query!(
               "SELECT count(*) FROM triage_channel_context_entries WHERE tenant_id = $1",
               [tid]
             )

    assert %{rows: [[3]]} =
             Repo.query!(
               "SELECT count(*) FROM triage_channel_context_entries WHERE tenant_id = $1",
               [other_tid]
             )
  end

  test "concurrent record_group_triage_context writes and drain_erasure! complete without deadlock and leave zero rows for erased tenant" do
    {:ok, tenant} = Tenants.create(%{"name" => "Concurrent Erasure Target"})
    tid = tenant["tenant_id"]
    {:ok, group} = Groups.create(%{"name" => "Group"}, tid)
    gid = group["group_id"]

    {:ok, other_tenant} = Tenants.create(%{"name" => "Concurrent Erasure Other"})
    other_tid = other_tenant["tenant_id"]

    :ok =
      SalixStore.CutoverMarkers.record("channel_context_table_v1", %{
        "phase" => "complete",
        "failed" => 0,
        "backfill_complete" => true,
        "families_completed" => ["lark_suite", "slack"]
      })

    on_exit(fn ->
      Repo.query!("DELETE FROM triage_channel_context_entries WHERE tenant_id IN ($1, $2)", [
        tid,
        other_tid
      ])

      Repo.query!("DELETE FROM slack_group_triage_chats WHERE tenant_id IN ($1, $2)", [
        tid,
        other_tid
      ])

      Repo.query!("DELETE FROM slack_group_triage_sources WHERE tenant_id IN ($1, $2)", [
        tid,
        other_tid
      ])

      Repo.query!("DELETE FROM salix_cutover_markers WHERE name = 'channel_context_table_v1'", [])
    end)

    for {t, c, p} <- [{tid, "con-cer-1", "proj-cer-1"}, {other_tid, "con-cer-2", "proj-cer-2"}] do
      {:ok, _} =
        SalixStore.SlackGroupTriage.upsert_source(%{
          tenant_id: t,
          provider: "slack",
          connect_id: c,
          group_id: gid,
          router_agent_id: "r-cer",
          enabled: true
        })

      {:ok, ch} =
        SalixStore.SlackGroupTriage.add_or_enable_chat(
          %{
            tenant_id: t,
            provider: "slack",
            connect_id: c,
            chat_id: "C_CER",
            group_id: gid,
            chat_name: "C_CER"
          },
          knowledge_project_id: p
        )

      if t == other_tid do
        {:ok, _} =
          SalixStore.TriageProductRuntime.record_group_triage_context(
            p,
            "a1",
            "cer-other-1",
            [
              %{
                "kind" => "decision",
                "subject" => "Keep Other",
                "value" => "intact",
                "confidence" => "explicit",
                "source_refs" => ["slack://T/C_CER/1"],
                "source_attribution" => [
                  %{
                    "source_ref" => "slack://T/C_CER/1",
                    "actor_id" => "slack:U1",
                    "message_ts" => ch.min_evidence_at_ms + 1_000,
                    "ts_verified" => true
                  }
                ]
              }
            ],
            channel: %{
              tenant_id: t,
              provider: "slack",
              connect_id: c,
              chat_id: "C_CER",
              channel_key: "slack:C_CER",
              authority_generation: ch.authority_generation
            }
          )
      end
    end

    {:ok, %{chat: target_ch}} =
      SalixStore.SlackGroupTriage.active_source_for_chat(tid, "slack", "con-cer-1", "C_CER")

    target_bind = %{
      tenant_id: tid,
      provider: "slack",
      connect_id: "con-cer-1",
      chat_id: "C_CER",
      channel_key: "slack:C_CER",
      authority_generation: target_ch.authority_generation
    }

    writers =
      for i <- 1..6 do
        Task.async(fn ->
          SalixStore.TriageProductRuntime.record_group_triage_context(
            "proj-cer-1",
            "a1",
            "cer-race-#{i}",
            [
              %{
                "kind" => "decision",
                "subject" => "Race Subject #{i}",
                "value" => "v-#{i}",
                "confidence" => "explicit",
                "source_refs" => ["slack://T/C_CER/r#{i}"],
                "source_attribution" => [
                  %{
                    "source_ref" => "slack://T/C_CER/r#{i}",
                    "actor_id" => "slack:U1",
                    "message_ts" => target_ch.min_evidence_at_ms + i * 1_000,
                    "ts_verified" => true
                  }
                ]
              }
            ],
            channel: target_bind
          )
        end)
      end

    drain_erasure!(tid, group_ids: [gid])

    for w <- writers do
      res = Task.await(w, :infinity)
      assert match?({:ok, _}, res) or res == {:error, :authority_stale}
    end

    assert %{rows: [[0]]} =
             Repo.query!(
               "SELECT count(*) FROM triage_channel_context_entries WHERE tenant_id = $1",
               [tid]
             )

    assert %{rows: [[1]]} =
             Repo.query!(
               "SELECT count(*) FROM triage_channel_context_entries WHERE tenant_id = $1",
               [other_tid]
             )
  end
end
