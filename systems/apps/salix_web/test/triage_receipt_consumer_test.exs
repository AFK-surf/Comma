defmodule Salix.Bindings.TriageReceiptConsumerTest do
  require SystemsRuntime.Proc

  use SystemsClock.Case, async: false

  use SalixAgent.TestSupport.Settle

  defmodule RecordingAgentDelivery do
    @behaviour SalixIM.Ports.AgentDelivery

    @impl true
    def notify_conversation(agent, source),
      do: SalixIM.TestSupport.ConversationDelivery.notify(__MODULE__, agent, source)

    def deliver(agent_id, payload, opts) do
      if pid = SystemsRuntime.get_env(:salix_web, :triage_receipt_consumer_test_pid) do
        SystemsRuntime.Proc.send(pid, {:agent_delivery, agent_id, payload, opts})
      end

      SystemsRuntime.get_env(
        :salix_web,
        :triage_receipt_consumer_delivery_result,
        {:ok, :created}
      )
    end

    @impl true
    def get_session(_agent_id, _session_id, _opts), do: {:error, :not_found}

    @impl true
    def get_session_messages(_agent_id, _session_id), do: {:error, :not_found}
  end

  alias SalixIM.Triage.Bucketing
  alias SalixIM.Provider.Slack.ThreadRouteOwner
  alias SalixIM.ProviderConnects
  alias SalixIM.TestSupport.HistoricalProviderReceipts, as: ProviderReceipts
  alias SalixStore.{CasRecord, Crypto, Ids, Keys, Repo, S3, ULID}

  setup do
    previous_backend = SystemsRuntime.get_env(:salix_store, :s3_backend)
    previous_agent_delivery = SystemsRuntime.get_env(:salix_im, :agent_delivery_mod)
    previous_test_pid = SystemsRuntime.get_env(:salix_web, :triage_receipt_consumer_test_pid)

    previous_delivery_result =
      SystemsRuntime.get_env(:salix_web, :triage_receipt_consumer_delivery_result)

    SystemsRuntime.put_env(:salix_store, :s3_backend, S3.Fake)

    if SystemsRuntime.Proc.whereis(S3.Fake), do: S3.Fake.reset(), else: start_supervised!(S3.Fake)

    tenant_id = Ids.new_tenant_id()
    group_id = Ids.new_group_id(tenant_id)
    agent_id = Ids.new_agent_id(group_id)
    connect_id = Ids.new_connect_id()

    group = %{
      "tenant_id" => tenant_id,
      "group_id" => group_id,
      "router_agent_id" => agent_id,
      "router_conversation_id" => Ids.new_conversation_id()
    }

    router_agent = %{
      "tenant_id" => tenant_id,
      "group_id" => group_id,
      "agent_id" => agent_id,
      "role" => "router",
      "router_session_id" => Ids.new_session_id(),
      "heartbeat_schedule_id" => "schedule-triage-admission-test"
    }

    connect = %{
      "provider" => "slack",
      "tenant_id" => tenant_id,
      "group_id" => group_id,
      "connect_id" => connect_id,
      "connect_generation" => ULID.generate(),
      "workspace_id" => "T_TRIAGE_ADMISSION",
      "approved_channel_id" => "C_TRIAGE_ADMISSION",
      "inbound_agent_id" => agent_id,
      "app_id" => "A_TRIAGE_ADMISSION",
      "bot_user_id" => "U_TRIAGE_ADMISSION_BOT",
      "bot_id" => "B_TRIAGE_ADMISSION_BOT",
      "bot_token" => "xoxb-private-admission-token",
      "signing_secret" => "triage-admission-signing-secret",
      "oauth_completed_at" => 1,
      "triage_enabled" => true,
      "disabled_at" => nil,
      "deleted_at" => nil
    }

    assert {:ok, _group} = CasRecord.create(Keys.ctl_group(group_id), group)

    assert {:ok, _agent} =
             SalixStore.AgentPGStore.create(
               agent_id,
               to_string(node()),
               SalixAgent.State,
               router_agent
             )

    assert {:ok, _connect} = CasRecord.create(Keys.ctl_im_connect(group_id, connect_id), connect)
    provision_channel!(connect)

    assert {:ok, authority} =
             ProviderConnects.get_slack_triage_authority(tenant_id, group_id, connect_id)

    assert {:ok, :created, receipt} =
             ProviderReceipts.record_slack_triage_clickhouse(
               authority,
               verified_clickhouse(authority),
               7
             )

    namespace = "triage-admission-#{SystemsRuntime.Proc.unique_integer([:positive])}"

    runtime =
      start_supervised!(
        {SalixIM.Triage.Runtime, name: nil, mode: :review, namespace: namespace},
        id: SystemsRuntime.Proc.make_ref()
      )

    on_exit(fn ->
      restore_env(:salix_store, :s3_backend, previous_backend)
      restore_env(:salix_im, :agent_delivery_mod, previous_agent_delivery)
      restore_env(:salix_web, :triage_receipt_consumer_test_pid, previous_test_pid)

      restore_env(
        :salix_web,
        :triage_receipt_consumer_delivery_result,
        previous_delivery_result
      )

      S3.Fake.clear_blackhole()
    end)

    {:ok,
     authority: authority,
     connect: connect,
     namespace: namespace,
     receipt: receipt,
     runtime: runtime}
  end

  test "production consumer admits one CH receipt and restart replay is byte-idempotent",
       %{
         authority: authority,
         connect: connect,
         namespace: namespace,
         receipt: receipt,
         runtime: runtime
       } do
    opts = [delivery_mode: :review, runtime: runtime]

    assert :ok =
             Salix.Bindings.TriageReceiptConsumer.handle_typed_receipt(authority, receipt, opts)

    scope = Bucketing.scope_key(receipt)

    marker_key =
      SalixStore.TriageKeys.ctl_im_triage_projection_marker(namespace, receipt["receipt_ref"])

    alias_key =
      SalixStore.TriageKeys.ctl_im_triage_source_alias(namespace, Bucketing.source_key(receipt))

    bucket_key = SalixStore.TriageKeys.ctl_im_triage_bucket(namespace, scope)

    assert {:ok, marker} = CasRecord.get(marker_key)
    assert {:ok, source_alias} = CasRecord.get(alias_key)
    assert {:ok, bucket} = CasRecord.get(bucket_key)

    assert marker == %{
             "schema" => "comma.triage-receipt-projection.v1",
             "receipt_ref" => receipt["receipt_ref"],
             "event_id" => receipt["event_id"]
           }

    assert source_alias == %{
             "schema" => "comma.triage-source-alias.v1",
             "source_message_ref" => receipt["source_message_ref"],
             "canonical_receipt_ref" => receipt["receipt_ref"],
             "recipient_key" => Crypto.hex(connect["connect_id"])
           }

    assert bucket["schema"] == "comma.triage-durable-bucket.v1"
    assert bucket["bucket_scope"] == scope
    assert bucket["open_receipts"] == [receipt]
    assert bucket["sealed_generations"] == []

    :ok = GenServer.stop(runtime)

    restarted =
      start_supervised!(
        {SalixIM.Triage.Runtime, name: nil, mode: :review, namespace: namespace},
        id: SystemsRuntime.Proc.make_ref()
      )

    assert :ok =
             Salix.Bindings.TriageReceiptConsumer.handle_typed_receipt(
               authority,
               receipt,
               delivery_mode: :review,
               runtime: restarted
             )

    assert CasRecord.get(marker_key) == {:ok, marker}
    assert CasRecord.get(alias_key) == {:ok, source_alias}
    assert CasRecord.get(bucket_key) == {:ok, bucket}
  end

  test "supervised recovery admits a durable CH receipt without another callback",
       %{authority: authority, namespace: namespace, receipt: receipt, runtime: runtime} do
    bucket_key =
      SalixStore.TriageKeys.ctl_im_triage_bucket(namespace, Bucketing.scope_key(receipt))

    assert CasRecord.get(bucket_key) == {:error, :not_found}

    recovery_name =
      {:global, {:triage_receipt_recovery_test, SystemsRuntime.Proc.unique_integer([:positive])}}

    recovery =
      start_supervised!(
        {SalixIM.Triage.ReceiptRecovery,
         name: recovery_name,
         runtime: runtime,
         interval_ms: 5,
         full_ring_idle_ms: 5,
         held_poll_ms: 5,
         lease_key:
           "ctl/test/triage-receipt-recovery/#{SystemsRuntime.Proc.unique_integer([:positive])}",
         lease_ttl_ms: 50},
        id: SystemsRuntime.Proc.make_ref()
      )

    assert SystemsRuntime.Proc.alive?(recovery)

    assert eventually(fn ->
             CasRecord.get(bucket_key) ==
               {:ok,
                %{
                  "schema" => "comma.triage-durable-bucket.v1",
                  "bucket_scope" => Bucketing.scope_key(receipt),
                  "open_generation" => bucket_generation(CasRecord.get(bucket_key)),
                  "open_first_at" => receipt["created_at"],
                  "open_last_at" => receipt["created_at"],
                  "open_fast_path" => receipt["triage_event"]["fast_path"],
                  "open_receipts" => [receipt],
                  "sealed_generations" => []
                }}
           end)

    assert CasRecord.get(receipt_storage_key(receipt)) == {:ok, receipt}

    assert {:ok, bucket_before_restart} = CasRecord.get(bucket_key)
    SystemsRuntime.Proc.exit(recovery, :kill)

    assert eventually(fn ->
             case GenServer.whereis(recovery_name) do
               pid when SystemsRuntime.Proc.is_process(pid) ->
                 pid != recovery and SystemsRuntime.Proc.alive?(pid)

               _missing ->
                 false
             end
           end)

    assert {:ok, :created, after_restart_receipt} =
             ProviderReceipts.record_slack_triage_clickhouse(
               authority,
               verified_clickhouse(authority, "1787020000.000099", "1787020000.000001"),
               8
             )

    after_restart_bucket_key =
      SalixStore.TriageKeys.ctl_im_triage_bucket(
        namespace,
        Bucketing.scope_key(after_restart_receipt)
      )

    assert eventually(fn ->
             with {:ok, bucket} <- CasRecord.get(after_restart_bucket_key) do
               after_restart_bucket_key == bucket_key and
                 bucket["open_generation"] == bucket_before_restart["open_generation"] and
                 bucket["open_receipts"] == [receipt, after_restart_receipt]
             else
               _missing -> false
             end
           end)

    assert {:ok, :created, sibling_thread_receipt} =
             ProviderReceipts.record_slack_triage_clickhouse(
               authority,
               verified_clickhouse(authority, "1787020000.000199"),
               9
             )

    sibling_bucket_key =
      SalixStore.TriageKeys.ctl_im_triage_bucket(
        namespace,
        Bucketing.scope_key(sibling_thread_receipt)
      )

    assert sibling_bucket_key != bucket_key

    assert eventually(fn ->
             with {:ok, bucket} <- CasRecord.get(sibling_bucket_key) do
               bucket["bucket_scope"] == Bucketing.scope_key(sibling_thread_receipt) and
                 bucket["open_receipts"] == [sibling_thread_receipt]
             else
               _missing -> false
             end
           end)
  end

  test "authority rotation while the PostgreSQL bucket transaction is stalled leaves only an inert old-generation projection",
       %{
         authority: authority,
         connect: connect,
         namespace: namespace,
         receipt: receipt,
         runtime: runtime
       } do
    bucket_key =
      SalixStore.TriageKeys.ctl_im_triage_bucket(namespace, Bucketing.scope_key(receipt))

    seed_empty_bucket!(bucket_key, Bucketing.scope_key(receipt))
    {locker, locker_backend_pid} = hold_bucket_lock!(bucket_key)

    admission =
      SystemsRuntime.Task.async(fn ->
        Salix.Bindings.TriageReceiptConsumer.handle_typed_receipt(
          authority,
          receipt,
          delivery_mode: :review,
          runtime: runtime
        )
      end)

    assert eventually(fn -> blocked_by?(locker_backend_pid) end)

    connect_key = Keys.ctl_im_connect(connect["group_id"], connect["connect_id"])

    assert {:ok, rotated} =
             CasRecord.update(connect_key, fn current ->
               current
               |> Map.put("connect_generation", ULID.generate())
               |> Map.put("triage_enabled", false)
             end)

    refute rotated["connect_generation"] == authority["connect_generation"]
    release_bucket_lock!(locker, bucket_key)
    assert settled_await(admission) == {:error, :slack_triage_authority_stale}

    assert {:ok, bucket} = CasRecord.get(bucket_key)
    assert bucket["open_receipts"] == [receipt]

    assert bucket["open_receipts"] |> hd() |> Map.fetch!("connect_generation") ==
             authority["connect_generation"]

    # The engine Runtime always carries an `active` map, a local bucket view,
    # and flush schedules — asserting those KEYS are absent was a leftover from
    # the pre-engine state shape and passed for the wrong reason on both sides.
    # What a rotated generation must leave behind is no ARMED work of any kind
    # for its scope.
    state = :sys.get_state(runtime, :infinity)
    scope_key = Bucketing.scope_key(receipt)

    refute Map.has_key?(state.active, scope_key)
    refute Map.has_key?(state.buckets, scope_key)
    refute Map.has_key?(state.flush_schedules, scope_key)

    assert Salix.Bindings.TriageReceiptConsumer.handle_typed_receipt(
             authority,
             receipt,
             delivery_mode: :review,
             runtime: runtime
           ) == {:error, :slack_triage_authority_stale}

    assert CasRecord.get(bucket_key) == {:ok, bucket}
  end

  test "a sealed canonical directed-agent duplicate retries the stable Router projection",
       %{
         authority: authority,
         connect: connect,
         namespace: namespace,
         runtime: runtime
       } do
    verified =
      authority
      |> verified_root("Ev-triage-agent-evidence-only", "1787020000.000004")
      |> Map.merge(%{
        "event_type" => "app_mention",
        "actor_id" => "U_TRIAGE_ADMISSION_PEER_AGENT",
        "actor_kind" => "agent",
        "text" => "<@#{authority["bot_user_id"]}> peer context"
      })

    assert {:ok, :created, receipt} =
             ProviderReceipts.record_slack_triage_root(authority, verified)

    scope = legacy_scope(authority, connect, verified)

    assert ThreadRouteOwner.claim_legacy(scope, String.duplicate("a", 64)) == {:ok, :legacy}

    SystemsRuntime.put_env(:salix_im, :agent_delivery_mod, RecordingAgentDelivery)

    SystemsRuntime.put_env(
      :salix_web,
      :triage_receipt_consumer_test_pid,
      SystemsRuntime.Proc.self()
    )

    assert Salix.Bindings.TriageReceiptConsumer.handle_typed_receipt(
             authority,
             receipt,
             delivery_mode: :review,
             runtime: runtime
           ) == :ok

    settle_receive({:agent_delivery, _, _, first_opts})
    assert first_opts[:no_wake] == true

    bucket_scope = Bucketing.scope_key(receipt)
    assert {:ok, bucket} = Bucketing.load(namespace, bucket_scope)
    assert Bucketing.open_member?(bucket, receipt["receipt_ref"])

    generation = bucket["open_generation"]

    assert {:ok, %{"generation" => ^generation}} =
             Bucketing.seal(
               namespace,
               bucket_scope,
               generation,
               %{debounce_ms: 0, max_wait_ms: 1},
               receipt["created_at"] + 1
             )

    assert Salix.Bindings.TriageReceiptConsumer.handle_typed_receipt(
             authority,
             receipt,
             delivery_mode: :review,
             runtime: runtime
           ) == :ok

    settle_refute_receive({:agent_delivery, _, _, _}, 100)

    bucket_key =
      SalixStore.TriageKeys.ctl_im_triage_bucket(namespace, bucket_scope)

    assert {:ok, sealed_bucket} = CasRecord.get(bucket_key)
    refute Bucketing.open_member?(sealed_bucket, receipt["receipt_ref"])
    assert Bucketing.member?(sealed_bucket, receipt["receipt_ref"])
  end

  defp verified_clickhouse(
         authority,
         message_ts \\ "1787020000.000001",
         root_thread_ts \\ nil
       ) do
    [seconds, micros] = String.split(message_ts, ".", parts: 2)
    message_ts_us = String.to_integer(seconds) * 1_000_000 + String.to_integer(micros)

    %{
      "workspace_id" => authority["workspace_id"],
      "channel_id" => authority["approved_channel_id"],
      "root_thread_ts" => root_thread_ts || message_ts,
      "message_ts" => message_ts,
      "message_ts_us" => message_ts_us,
      "observed_version" => message_ts_us * 2,
      "ingest_at" => "2026-09-01T00:00:01.000Z",
      "actor_id" => "U_TRIAGE_ADMISSION_HUMAN",
      "actor_kind" => "human",
      "text" => "please review this update"
    }
  end

  defp verified_root(
         authority,
         event_id \\ "Ev-triage-admission",
         message_ts \\ "1787020000.000001"
       ) do
    %{
      "provider_event_id" => event_id,
      "callback_app_id" => authority["app_id"],
      "workspace_id" => authority["workspace_id"],
      "channel_id" => authority["approved_channel_id"],
      "root_thread_ts" => message_ts,
      "message_ts" => message_ts,
      "event_type" => "message",
      "actor_id" => "U_TRIAGE_ADMISSION_HUMAN",
      "actor_kind" => "human",
      "text" => "please review this update"
    }
  end

  defp legacy_scope(authority, connect, verified) do
    %{
      "tenant_id" => authority["tenant_id"],
      "group_id" => authority["group_id"],
      "connect_id" => authority["connect_id"],
      "connect_generation" => connect["connect_generation"],
      "workspace_id" => authority["workspace_id"],
      "channel_id" => authority["approved_channel_id"],
      "root_thread_ts" => verified["root_thread_ts"]
    }
  end

  defp receipt_storage_key(receipt),
    do: Keys.ctl_im_slack_event_receipt(receipt["connect_id"], receipt["event_id"])

  defp seed_empty_bucket!(bucket_key, scope) do
    bucket = %{
      "schema" => "comma.triage-durable-bucket.v1",
      "bucket_scope" => scope,
      "open_generation" => ULID.generate(),
      "open_first_at" => nil,
      "open_last_at" => nil,
      "open_fast_path" => false,
      "open_receipts" => [],
      "sealed_generations" => []
    }

    assert {:ok, ^bucket} = CasRecord.create(bucket_key, bucket)
  end

  defp hold_bucket_lock!(bucket_key) do
    test = SystemsRuntime.Proc.self()

    locker =
      SystemsRuntime.Task.async(fn ->
        Repo.transaction(fn ->
          %{rows: [[backend_pid]]} = Repo.query!("SELECT pg_backend_pid()")

          Repo.query!("SELECT 1 FROM triage_buckets WHERE record_key = $1 FOR UPDATE", [
            bucket_key
          ])

          owner_ref = SystemsRuntime.Proc.monitor(test)

          SystemsRuntime.Proc.send(
            test,
            {:bucket_lock_acquired, SystemsRuntime.Proc.self(), backend_pid, bucket_key}
          )

          SystemsRuntime.Proc.receive do
            {:release_bucket_lock, ^bucket_key} ->
              SystemsRuntime.Proc.demonitor(owner_ref, [:flush])
              :released

            {:DOWN, ^owner_ref, :process, _, _} ->
              Repo.rollback(:bucket_lock_owner_down)
          end
        end)
      end)

    locker_pid = locker.pid
    settle_receive({:bucket_lock_acquired, ^locker_pid, backend_pid, ^bucket_key})
    {locker, backend_pid}
  end

  defp release_bucket_lock!(locker, bucket_key) do
    SystemsRuntime.Proc.send(locker.pid, {:release_bucket_lock, bucket_key})
    assert settled_await(locker) == {:ok, :released}
  end

  defp blocked_by?(backend_pid) do
    case Repo.query(
           "SELECT EXISTS (SELECT 1 FROM pg_stat_activity WHERE $1 = ANY(pg_blocking_pids(pid)))",
           [backend_pid]
         ) do
      {:ok, %{rows: [[blocked?]]}} -> blocked?
      _unavailable -> false
    end
  end

  defp bucket_generation({:ok, %{"open_generation" => generation}}), do: generation
  defp bucket_generation(_missing), do: nil

  defp provision_channel!(authority) do
    assert {:ok, _channel} =
             SalixStore.SlackTriageChannels.provision(%{
               "tenant_id" => authority["tenant_id"],
               "group_id" => authority["group_id"],
               "connect_id" => authority["connect_id"],
               "channel_id" => authority["approved_channel_id"],
               "installation_generation" => authority["connect_generation"],
               "workspace_id" => authority["workspace_id"],
               "channel_name" => "triage",
               "channel_generation" => authority["connect_generation"]
             })

    :ok
  end

  # Settles until the condition holds; it fails on clock time if it never does.
  # Some conditions hold only while a transaction waits on a lock, so they are
  # checked while the system is busy too.
  defp eventually(fun, _retries \\ nil), do: SystemsClock.settle(eager: true, until: fun)

  defp restore_env(app, key, nil), do: SystemsRuntime.delete_env(app, key)
  defp restore_env(app, key, value), do: SystemsRuntime.put_env(app, key, value)
end
