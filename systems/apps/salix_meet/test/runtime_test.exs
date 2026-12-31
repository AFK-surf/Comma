defmodule SalixMeet.RuntimeTest do
  require SystemsRuntime.Proc

  use SystemsClock.Case, async: false

  use SalixAgent.TestSupport.Settle, scope: ["Elixir.SalixMeet"]
  alias SalixMeet.{Runtime, RuntimeEvents, Store}
  alias SalixAgent.AgentWorkspace
  alias SalixAgent.InternalSessionActor
  alias SalixAgent.InternalSessionStore
  alias SalixStore.{Ids, Keys, S3}
  alias __MODULE__.FakeMeetingProvider

  setup do
    prev_s3 = SystemsRuntime.get_env(:salix_store, :s3_backend)
    prev_llm = SystemsRuntime.get_env(:salix_agent, :llm)
    prev_provider = SystemsRuntime.get_env(:salix_meet, :provider_mod)
    prev_agent_runtime = SystemsRuntime.get_env(:salix_meet, :agent_runtime_mod)
    prev_dispatch = SystemsRuntime.get_env(:salix_meet, :meeting_dispatch_mod)
    prev_dispatch_test_pid = SystemsRuntime.get_env(:salix_meet, :meeting_dispatch_test_pid)

    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
    SystemsRuntime.put_env(:salix_agent, :llm, SalixAgent.LLM.Mock)
    SystemsRuntime.put_env(:salix_meet, :provider_mod, __MODULE__.FakeMeetingProvider)
    SystemsRuntime.put_env(:salix_meet, :agent_runtime_mod, SalixMeet.TestAgentRuntime)

    ensure_fake_s3_started!()
    SalixStore.S3.Fake.reset()
    ensure_mock_llm_started!()
    ensure_fake_provider_started!()
    FakeMeetingProvider.reset()
    stop_all_agents()

    on_exit(fn ->
      stop_all_agents()
      SystemsRuntime.put_env(:salix_store, :s3_backend, prev_s3)
      restore_env(:salix_agent, :llm, prev_llm)
      restore_env(:salix_meet, :provider_mod, prev_provider)
      restore_env(:salix_meet, :agent_runtime_mod, prev_agent_runtime)
      restore_env(:salix_meet, :meeting_dispatch_mod, prev_dispatch)
      restore_env(:salix_meet, :meeting_dispatch_test_pid, prev_dispatch_test_pid)
    end)

    tenant_id = SalixStore.Ids.new_tenant_id()
    group_id = SalixStore.Ids.new_group_id(tenant_id)
    put_group!(tenant_id, group_id)

    {:ok, tenant_id: tenant_id, group_id: group_id}
  end

  defmodule FakeMeetingProvider do
    use Agent

    def start_link(_ \\ []),
      do: Agent.start_link(fn -> [] end, name: __MODULE__)

    def publish(payload) do
      Agent.update(__MODULE__, &[payload | &1])
      {:ok, %{"published" => true}}
    end

    def published, do: Agent.get(__MODULE__, &Enum.reverse/1)
    def reset, do: Agent.update(__MODULE__, fn _ -> [] end)
  end

  defmodule CaptureMeetingDispatch do
    @behaviour SalixMeet.Ports.MeetingDispatch

    @impl true
    def join(_payload), do: {:ok, %{"accepted" => true}}

    @impl true
    def leave(payload) do
      if pid = SystemsRuntime.get_env(:salix_meet, :meeting_dispatch_leave_test_pid) do
        SystemsRuntime.Proc.send(pid, {:leave, payload})
      end

      :ok
    end

    @impl true
    def send_chat(payload) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.fetch_env!(:salix_meet, :meeting_dispatch_test_pid),
        payload
      )

      {:ok, payload}
    end

    @impl true
    def session_status(_payload), do: {:ok, :unavailable}
  end

  defmodule BarrierAgentRuntime do
    @behaviour SalixMeet.Ports.AgentRuntime

    def ensure_agent(request), do: SalixMeet.TestAgentRuntime.ensure_agent(request)
    def verify_agent(request), do: SalixMeet.TestAgentRuntime.verify_agent(request)

    def prepare_workspace_write(agent_id, path, data),
      do: SalixMeet.TestAgentRuntime.prepare_workspace_write(agent_id, path, data)

    def stream_workspace_write(agent_id, env_id, path, source_path) do
      test_pid = SystemsRuntime.fetch_env!(:salix_meet, :runtime_barrier_test_pid)
      SystemsRuntime.Proc.send(test_pid, {:artifact_prepare_waiting, SystemsRuntime.Proc.self()})

      SystemsRuntime.Proc.receive do
        :release_artifact_prepare ->
          SalixMeet.TestAgentRuntime.stream_workspace_write(agent_id, env_id, path, source_path)
      end
    end

    def discard_prepared_workspace_write(event),
      do: SalixAgent.AgentWorkspace.discard_prepared_write(event)

    def stat_workspace(agent_id, path),
      do: SalixMeet.TestAgentRuntime.stat_workspace(agent_id, path)

    def read_workspace(agent_id, path),
      do: SalixMeet.TestAgentRuntime.read_workspace(agent_id, path)

    def event_committed?(agent_id, session_id, source_id),
      do: SalixMeet.TestAgentRuntime.event_committed?(agent_id, session_id, source_id)

    def workspace_event_committed?(agent_id, session_id, source_id),
      do: SalixMeet.TestAgentRuntime.workspace_event_committed?(agent_id, session_id, source_id)

    def commit_event(request), do: SalixMeet.TestAgentRuntime.commit_event(request)
  end

  defmodule LateAmbiguousCommitAgentRuntime do
    @behaviour SalixMeet.Ports.AgentRuntime

    def ensure_agent(request), do: SalixMeet.TestAgentRuntime.ensure_agent(request)
    def verify_agent(request), do: SalixMeet.TestAgentRuntime.verify_agent(request)

    def prepare_workspace_write(agent_id, path, data),
      do: SalixMeet.TestAgentRuntime.prepare_workspace_write(agent_id, path, data)

    def stream_workspace_write(agent_id, env_id, path, source_path),
      do: SalixMeet.TestAgentRuntime.stream_workspace_write(agent_id, env_id, path, source_path)

    def discard_prepared_workspace_write(event),
      do: SalixMeet.TestAgentRuntime.discard_prepared_workspace_write(event)

    def stat_workspace(agent_id, path),
      do: SalixMeet.TestAgentRuntime.stat_workspace(agent_id, path)

    def read_workspace(agent_id, path),
      do: SalixMeet.TestAgentRuntime.read_workspace(agent_id, path)

    def event_committed?(agent_id, session_id, source_id),
      do: SalixMeet.TestAgentRuntime.event_committed?(agent_id, session_id, source_id)

    def workspace_event_committed?(agent_id, session_id, source_id),
      do: SalixMeet.TestAgentRuntime.workspace_event_committed?(agent_id, session_id, source_id)

    def commit_event(request) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.fetch_env!(:salix_meet, :runtime_late_commit_test_pid),
        {:late_ambiguous_commit, request}
      )

      {:error, {:ambiguous, :timeout}}
    end
  end

  test "ensure_for_group creates a hidden group-owned meeting agent", %{
    tenant_id: tenant_id,
    group_id: group_id
  } do
    assert {:ok, meeting_agent} = Runtime.ensure_for_group(tenant_id, group_id)

    assert meeting_agent["tenant_id"] == tenant_id
    assert meeting_agent["group_id"] == group_id
    assert meeting_agent["status"] == "idle"
    assert SalixStore.Ids.valid_agent_id_for_group?(meeting_agent["meeting_agent_id"], group_id)
    assert Ids.valid_session_id?(meeting_agent["meeting_session_id"])
    assert meeting_agent["billing_owner"]["billing_account_id"] == "ba-meeting-" <> group_id

    {:ok, agent} = SalixAgent.Control.get_record(meeting_agent["meeting_agent_id"])
    assert agent["tenant_id"] == tenant_id
    assert agent["group_id"] == group_id
    assert agent["role"] == "meeting"
    assert agent["purpose"] == "meeting"
    assert agent["hidden"] == true

    {:ok, group} = read_json(Keys.ctl_group(group_id))
    refute Map.has_key?(group, "router_agent_id")

    assert {:ok, session} =
             InternalSessionStore.read(
               meeting_agent["meeting_agent_id"],
               meeting_agent["meeting_session_id"]
             )

    assert SalixAgent.InternalSession.get(session, :hidden) == true
  end

  test "default chat dispatch identity is stable across retries", %{tenant_id: tenant_id} do
    meeting_id = "meeting-chat-identity"

    assert {:ok, _doc, _etag} =
             Store.create_once(meeting_id,
               state: %{
                 "attempt" => 2,
                 "copilot" => %{"caption_cursor" => 3, "chat_cursor" => 4},
                 "group_id" => "group-chat-identity",
                 "runtime_source" => "compute_workload",
                 "runtime_policy" => "compute_workload",
                 "compute_environment_id" => "environment-chat-identity",
                 "workload_id" => "workload-chat-identity",
                 "tenant_id" => tenant_id
               }
             )

    SystemsRuntime.put_env(:salix_meet, :meeting_dispatch_mod, CaptureMeetingDispatch)
    SystemsRuntime.put_env(:salix_meet, :meeting_dispatch_test_pid, SystemsRuntime.Proc.self())

    assert {:ok, first} = Runtime.send_chat(meeting_id, "same answer")
    settle_receive(first_payload)
    assert first_payload["message_id"] == first["message_id"]
    assert first_payload["tenant_id"] == tenant_id

    assert {:ok, second} = Runtime.send_chat(meeting_id, "same answer")
    settle_receive(second_payload)
    assert second_payload["message_id"] == first_payload["message_id"]
    assert second["message_id"] == first["message_id"]
  end

  test "start heartbeat and stop update durable status through the meeting agent owner", %{
    tenant_id: tenant_id,
    group_id: group_id
  } do
    assert {:ok, running} = Runtime.start_for_group(tenant_id, group_id, now: 1_000)
    agent_id = running["meeting_agent_id"]

    assert running["status"] == "running"
    assert running["started_at"] == 1_000
    assert running["heartbeat_at"] == 1_000
    assert SalixAgent.Fleet.running?(agent_id)

    assert {:ok, heartbeat} = Runtime.heartbeat(tenant_id, group_id, now: 2_000)
    assert heartbeat["status"] == "running"
    assert heartbeat["heartbeat_at"] == 2_000
    assert SalixAgent.Fleet.running?(agent_id)

    assert {:ok, stopped} = Runtime.stop_for_group(tenant_id, group_id, now: 3_000)
    assert stopped["status"] == "stopped"
    assert stopped["stopped_at"] == 3_000
    assert SalixAgent.Fleet.running?(agent_id)
  end

  test "meeting inbound commits only to the meeting agent session", %{
    tenant_id: tenant_id,
    group_id: group_id
  } do
    event = %{
      "provider" => "slack",
      "event_id" => "evt-1",
      "meet_url" => "https://meet.google.com/abc-defg-hij",
      "source" => %{"channel_id" => "C1", "thread_ts" => "111.222"}
    }

    assert {:ok, delivered} = Runtime.deliver_event(tenant_id, group_id, event)
    assert delivered["status"] == "created"

    meeting_agent = delivered["meeting_agent"]
    assert meeting_session_has?(meeting_agent, "evt-1")

    assert {:ok, session} =
             SalixAgent.InternalSessionStore.read(
               meeting_agent["meeting_agent_id"],
               meeting_agent["meeting_session_id"]
             )

    assert %{
             "billing_account_id" => billing_account_id,
             "entrypoint" => "meeting_runtime",
             "actor_type" => "system",
             "salix_agent_id" => salix_agent_id
           } = SalixAgent.InternalSession.get(session, :billing_context)

    assert billing_account_id == "ba-meeting-" <> group_id
    assert salix_agent_id == meeting_agent["meeting_agent_id"]
    assert SalixAgent.Fleet.running?(meeting_agent["meeting_agent_id"])

    assert [_] =
             Registry.lookup(
               SalixAgent.Registry,
               InternalSessionActor.key(
                 meeting_agent["meeting_agent_id"],
                 meeting_agent["meeting_session_id"]
               )
             )

    assert {:ok, []} = S3.list_all(Keys.ctl_group_conversations_prefix(group_id))
    assert {:ok, []} = S3.list_all("ctl/bridge_conversations/#{tenant_id}/")
    assert {:ok, []} = S3.list_all("ctl/bridge/")
  end

  test "a committed event replays Meeting Store projection exactly once after its ACK is lost", %{
    tenant_id: tenant_id,
    group_id: group_id
  } do
    previous_storage_authorization =
      SystemsRuntime.get_env(:salix_agent, :storage_authorization_mod)

    SystemsRuntime.put_env(
      :salix_agent,
      :storage_authorization_mod,
      SalixAgent.StorageAuthorization.Noop
    )

    on_exit(fn ->
      restore_env(
        :salix_agent,
        :storage_authorization_mod,
        previous_storage_authorization
      )
    end)

    assert {:ok, meeting_agent} = Runtime.ensure_for_group(tenant_id, group_id)
    meeting_id = "mtg-replay-#{SystemsRuntime.Proc.unique_integer([:positive])}"

    assert {:ok, _doc, _etag} =
             Store.create_once(meeting_id,
               state: %{
                 "tenant_id" => tenant_id,
                 "group_id" => group_id,
                 "status" => "active",
                 "artifact_root" => RuntimeEvents.artifact_root(meeting_id)
               }
             )

    source_path =
      Path.join(
        System.tmp_dir!(),
        "meeting-replay-#{SystemsRuntime.Proc.unique_integer([:positive])}.txt"
      )

    File.write!(source_path, "one transcript")
    on_exit(fn -> File.rm(source_path) end)

    event = %{
      "type" => "meeting_runtime_update",
      "event_id" => "runtime-replay-1",
      "meeting_id" => meeting_id,
      "status" => "done",
      "captions" => [%{"speaker" => "Ann", "text" => "hello"}],
      "chats" => [%{"sender" => "Bob", "text" => "ship it"}],
      "artifacts" => [
        %{
          "kind" => "transcript",
          "filename" => "transcript.txt",
          "content_type" => "text/plain",
          "src_path" => source_path
        }
      ]
    }

    source_id = "meeting:#{tenant_id}:#{group_id}:runtime-replay-1"
    assert {:ok, prepared} = RuntimeEvents.prepare(meeting_agent, event, "env-origin")

    assert {:ok, :created} =
             SalixMeet.TestAgentRuntime.commit_event(%{
               "tenant_id" => tenant_id,
               "group_id" => group_id,
               "agent_id" => meeting_agent["meeting_agent_id"],
               "session_id" => meeting_agent["meeting_session_id"],
               "source_id" => source_id,
               "event" => event,
               "billing_context" => %{},
               "vfs_events" => prepared.vfs_events,
               "now" => 1
             })

    File.rm!(source_path)

    artifact_path = RuntimeEvents.artifact_root(meeting_id) <> "/transcript.txt"

    :ok =
      SalixStore.S3.Fake.set_fault(
        {:fail, 503, :get, Keys.agent_workspace_state(meeting_agent["meeting_agent_id"])}
      )

    assert {:error, {:artifact_recovery_failed, ^artifact_path, {:http, 503}}} =
             Runtime.deliver_event(tenant_id, group_id, event, origin_env_id: "env-origin")

    assert {:ok, unprojected_doc, _etag} = Store.get(meeting_id)
    refute Map.has_key?(unprojected_doc["state"], "artifacts")
    refute Map.has_key?(unprojected_doc["state"], "captions")
    refute Map.has_key?(unprojected_doc["state"], "chats")

    assert {:ok, %{"status" => "duplicate"}} =
             Runtime.deliver_event(tenant_id, group_id, event, origin_env_id: "env-origin")

    assert {:ok, state_doc, _etag} = Store.get(meeting_id)
    assert [%{"speaker" => "Ann", "text" => "hello"}] = state_doc["state"]["captions"]
    assert [%{"sender" => "Bob", "text" => "ship it"}] = state_doc["state"]["chats"]

    assert {:ok, "one transcript"} =
             AgentWorkspace.read(
               meeting_agent["meeting_agent_id"],
               artifact_path
             )

    assert state_doc["state"]["artifacts"]["transcript"]["path"] ==
             artifact_path

    assert {:ok, %{"status" => "duplicate"}} =
             Runtime.deliver_event(tenant_id, group_id, event, origin_env_id: "env-origin")

    assert {:ok, replayed_doc, _etag} = Store.get(meeting_id)
    assert length(replayed_doc["state"]["captions"]) == 1
    assert length(replayed_doc["state"]["chats"]) == 1
  end

  test "an in-node runtime streams a recording above the inline cap from its own directory only",
       %{tenant_id: tenant_id, group_id: group_id} do
    previous_storage_authorization =
      SystemsRuntime.get_env(:salix_agent, :storage_authorization_mod)

    SystemsRuntime.put_env(
      :salix_agent,
      :storage_authorization_mod,
      SalixAgent.StorageAuthorization.Noop
    )

    on_exit(fn ->
      restore_env(:salix_agent, :storage_authorization_mod, previous_storage_authorization)
    end)

    assert {:ok, meeting_agent} = Runtime.ensure_for_group(tenant_id, group_id)
    agent_id = meeting_agent["meeting_agent_id"]

    dir =
      Path.join(
        System.tmp_dir!(),
        "native-rec-#{SystemsRuntime.Proc.unique_integer([:positive])}"
      )

    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)

    audio = Path.join(dir, "audio.ogg")
    File.write!(audio, :binary.copy("A", SalixStore.Blob.max_bytes() + 1024))

    outside =
      Path.join(
        System.tmp_dir!(),
        "native-outside-#{SystemsRuntime.Proc.unique_integer([:positive])}"
      )

    File.write!(outside, "secret")
    on_exit(fn -> File.rm(outside) end)
    File.ln_s!(outside, Path.join(dir, "link.ogg"))

    deliver = fn src_path, origin ->
      meeting_id = "mtg-native-#{SystemsRuntime.Proc.unique_integer([:positive])}"

      {:ok, _doc, _etag} =
        Store.create_once(meeting_id,
          state: %{
            "tenant_id" => tenant_id,
            "group_id" => group_id,
            "status" => "active",
            "artifact_root" => RuntimeEvents.artifact_root(meeting_id)
          }
        )

      event = %{
        "type" => "meeting_runtime_update",
        "event_id" => meeting_id <> ":runtime:done",
        "meeting_id" => meeting_id,
        "status" => "done",
        "artifacts" => [
          %{
            "kind" => "audio",
            "filename" => "audio.ogg",
            "content_type" => "audio/ogg",
            "src_path" => src_path
          }
        ]
      }

      {meeting_id, Runtime.deliver_event(tenant_id, group_id, event, origin_env_id: origin)}
    end

    assert {meeting_id, {:ok, _}} = deliver.(audio, {:local, dir})
    path = RuntimeEvents.artifact_root(meeting_id) <> "/audio.ogg"
    assert {:ok, %{"size" => size}} = SalixMeet.TestAgentRuntime.stat_workspace(agent_id, path)
    assert size == File.stat!(audio).size

    for src <- [
          outside,
          Path.join(dir, "../" <> Path.basename(outside)),
          Path.join(dir, "link.ogg")
        ] do
      assert {_, {:error, {:artifact_ingest_failed, "audio", :artifact_path_invalid}}} =
               deliver.(src, {:local, dir})
    end

    assert {_, {:error, {:artifact_ingest_failed, "audio", :no_origin_env}}} =
             deliver.(audio, nil)
  end

  test "an ambiguous workspace commit retains prepared bodies until a late commit is reconciled",
       %{
         tenant_id: tenant_id,
         group_id: group_id
       } do
    with_noop_storage_authorization(fn ->
      previous_runtime = SystemsRuntime.get_env(:salix_meet, :agent_runtime_mod)
      previous_pid = SystemsRuntime.get_env(:salix_meet, :runtime_late_commit_test_pid)
      SystemsRuntime.put_env(:salix_meet, :agent_runtime_mod, LateAmbiguousCommitAgentRuntime)

      SystemsRuntime.put_env(
        :salix_meet,
        :runtime_late_commit_test_pid,
        SystemsRuntime.Proc.self()
      )

      try do
        assert {:ok, meeting_agent} = Runtime.ensure_for_group(tenant_id, group_id)
        agent_id = meeting_agent["meeting_agent_id"]
        meeting_id = "mtg-late-commit-#{SystemsRuntime.Proc.unique_integer([:positive])}"
        source_path = temp_artifact!("late-commit", "late durable transcript")

        assert {:ok, _doc, _etag} =
                 Store.create_once(meeting_id,
                   state: %{
                     "tenant_id" => tenant_id,
                     "group_id" => group_id,
                     "status" => "active",
                     "artifact_root" => RuntimeEvents.artifact_root(meeting_id)
                   }
                 )

        event = artifact_event(meeting_id, "late-commit-event", source_path)

        assert {:error, {:ambiguous, :timeout}} =
                 Runtime.deliver_event(tenant_id, group_id, event, origin_env_id: "env-origin")

        settle_receive({:late_ambiguous_commit, request})
        assert {:ok, %{objects: [%{key: blob_key}]}} = S3.list("blobs/")
        assert {:ok, %{objects: [_intent]}} = S3.list(Keys.prepared_blob_cleanup_prefix())

        assert {:ok, :created} = SalixMeet.TestAgentRuntime.commit_event(request)
        assert {:ok, _} = S3.head(blob_key)
        assert {:ok, %{objects: []}} = S3.list(Keys.prepared_blob_cleanup_prefix())

        File.rm!(source_path)

        assert {:ok, %{"status" => "duplicate"}} =
                 Runtime.deliver_event(tenant_id, group_id, event, origin_env_id: "env-origin")

        artifact_path = RuntimeEvents.artifact_root(meeting_id) <> "/transcript.txt"
        assert {:ok, "late durable transcript"} = AgentWorkspace.read(agent_id, artifact_path)

        assert {:ok, state_doc, _etag} = Store.get(meeting_id)
        assert state_doc["state"]["artifacts"]["transcript"]["path"] == artifact_path
      after
        restore_env(:salix_meet, :agent_runtime_mod, previous_runtime)
        restore_env(:salix_meet, :runtime_late_commit_test_pid, previous_pid)
      end
    end)
  end

  test "artifact batch path conflicts and traversal are rejected before any source read", %{
    tenant_id: tenant_id,
    group_id: group_id
  } do
    with_noop_storage_authorization(fn ->
      assert {:ok, _meeting_agent} = Runtime.ensure_for_group(tenant_id, group_id)
      meeting_id = "mtg-path-admission-#{SystemsRuntime.Proc.unique_integer([:positive])}"
      transcript_path = temp_artifact!("path-transcript", "transcript bytes")
      audio_path = temp_artifact!("path-audio", "audio bytes")

      assert {:ok, _doc, _etag} =
               Store.create_once(meeting_id,
                 state: %{
                   "tenant_id" => tenant_id,
                   "group_id" => group_id,
                   "status" => "active",
                   "artifact_root" => RuntimeEvents.artifact_root(meeting_id)
                 }
               )

      conflicting = %{
        "type" => "meeting_runtime_update",
        "event_id" => "path-conflict",
        "meeting_id" => meeting_id,
        "status" => "done",
        "artifacts" => [
          %{
            "kind" => "transcript",
            "filename" => "recording.bin",
            "src_path" => transcript_path
          },
          %{"kind" => "audio", "filename" => "recording.bin", "src_path" => audio_path}
        ]
      }

      assert {:error, :artifact_batch_conflict} =
               Runtime.deliver_event(tenant_id, group_id, conflicting,
                 origin_env_id: "env-origin"
               )

      traversing = put_in(conflicting, ["event_id"], "path-traversal")
      traversing = put_in(traversing, ["artifacts", Access.at(1), "filename"], "../audio.mp3")

      assert {:error, :artifact_path_invalid} =
               Runtime.deliver_event(tenant_id, group_id, traversing, origin_env_id: "env-origin")

      assert {:ok, %{objects: []}} = S3.list("blobs/")
      assert {:ok, %{objects: []}} = S3.list(Keys.prepared_blob_cleanup_prefix())
    end)
  end

  test "ensure_for_group rejects an existing same-id agent record from another group", %{
    tenant_id: tenant_id,
    group_id: group_id
  } do
    agent_id = SalixStore.Ids.new_agent_id(group_id)
    session_id = Ids.new_session_id()
    other_group_id = SalixStore.Ids.new_group_id(tenant_id)
    put_group!(tenant_id, other_group_id)
    put_meeting_slot!(tenant_id, group_id, agent_id, session_id)

    put_agent_record!(tenant_id, other_group_id, agent_id, session_id)
    create_valid_meeting_state!(agent_id, session_id)

    assert {:error, {:invalid_meeting_agent, :agent_record_group_mismatch}} =
             Runtime.ensure_for_group(tenant_id, group_id)

    assert {:error, :not_found} = S3.get(Keys.meet_agent(group_id))
  end

  test "ensure_for_group rejects an existing same-id agent record from another tenant", %{
    tenant_id: tenant_id,
    group_id: group_id
  } do
    agent_id = SalixStore.Ids.new_agent_id(group_id)
    session_id = Ids.new_session_id()
    other_tenant_id = SalixStore.Ids.new_tenant_id()
    put_meeting_slot!(tenant_id, group_id, agent_id, session_id)

    put_agent_record!(other_tenant_id, group_id, agent_id, session_id)
    create_valid_meeting_state!(agent_id, session_id)

    assert {:error, {:invalid_meeting_agent, :agent_record_tenant_mismatch}} =
             Runtime.ensure_for_group(tenant_id, group_id)

    assert {:error, :not_found} = S3.get(Keys.meet_agent(group_id))
  end

  test "meeting outbound uses the provider boundary", %{tenant_id: tenant_id, group_id: group_id} do
    {:ok, meeting_agent} = Runtime.ensure_for_group(tenant_id, group_id)

    payload = %{
      "provider" => "slack",
      "connect_id" => "slack-1",
      "target" => %{"channel_id" => "C1", "thread_ts" => "111.222"},
      "kind" => "summary",
      "text" => "Meeting summary"
    }

    assert {:ok, %{"published" => true}} = Runtime.publish(meeting_agent, payload)
    assert [^payload] = FakeMeetingProvider.published()
  end

  test "Runtime.leave/2 dispatches leave for active meetings, cancels pre-dispatch, and enforces group scope" do
    prev_dispatch = SystemsRuntime.get_env(:salix_meet, :meeting_dispatch_mod)
    prev_leave_pid = SystemsRuntime.get_env(:salix_meet, :meeting_dispatch_leave_test_pid)
    SystemsRuntime.put_env(:salix_meet, :meeting_dispatch_mod, CaptureMeetingDispatch)
    SystemsRuntime.put_env(:salix_meet, :meeting_dispatch_leave_test_pid, self())

    on_exit(fn ->
      restore_env(:salix_meet, :meeting_dispatch_mod, prev_dispatch)
      restore_env(:salix_meet, :meeting_dispatch_leave_test_pid, prev_leave_pid)
    end)

    active_id = "mtg-leave-active-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    pre_id = "mtg-leave-pre-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    done_id = "mtg-leave-done-#{SystemsRuntime.Proc.unique_integer([:positive])}"

    {:ok, _, _} =
      SalixMeet.Store.create_once(active_id,
        state: %{
          "tenant_id" => "tnt_1",
          "group_id" => "grp_1",
          "status" => "active",
          "runtime_source" => "native_runtime",
          "runtime_target" => %{"source" => "native_runtime"}
        }
      )

    {:ok, _, _} =
      SalixMeet.Store.create_once(pre_id,
        state: %{
          "tenant_id" => "tnt_1",
          "group_id" => "grp_1",
          "status" => "provisioning",
          "runtime_source" => "automatic"
        }
      )

    {:ok, _, _} =
      SalixMeet.Store.create_once(done_id,
        state: %{
          "tenant_id" => "tnt_1",
          "group_id" => "grp_1",
          "status" => "done",
          "runtime_source" => "native_runtime"
        }
      )

    assert {:error, :not_found} = Runtime.leave("grp_other", active_id)

    assert {:ok, %{"meeting_id" => ^active_id, "status" => "leaving"}} =
             Runtime.leave("grp_1", active_id)

    assert_received {:leave, %{"meeting_id" => ^active_id, "group_id" => "grp_1"}}

    assert {:ok, %{"meeting_id" => ^pre_id, "status" => "cancelled"}} =
             Runtime.leave("grp_1", pre_id)

    assert {:ok, %{"state" => %{"status" => "cancelled"}}, _} = SalixMeet.Store.get(pre_id)

    assert {:ok, %{"meeting_id" => ^done_id, "status" => "already_ended"}} =
             Runtime.leave("grp_1", done_id)
  end

  test "leave reconciles native_runtime :not_found to done when recorded content exists, or cancelled otherwise" do
    prev_dispatch = SystemsRuntime.get_env(:salix_meet, :meeting_dispatch_mod)

    defmodule NotFoundLeaveDispatch do
      @behaviour SalixMeet.Ports.MeetingDispatch
      @impl true
      def join(_), do: {:error, :unused}
      @impl true
      def send_chat(_), do: {:error, :unused}
      @impl true
      def session_status(_), do: {:ok, :none}
      @impl true
      def leave(_payload), do: {:error, :not_found}
    end

    SystemsRuntime.put_env(:salix_meet, :meeting_dispatch_mod, NotFoundLeaveDispatch)
    on_exit(fn -> restore_env(:salix_meet, :meeting_dispatch_mod, prev_dispatch) end)

    recorded_id = "mtg-leave-rec-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    blank_id = "mtg-leave-blank-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    outgoing_id = "mtg-leave-out-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    unreadable_id = "mtg-leave-unread-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    denied_id = "mtg-leave-denied-#{SystemsRuntime.Proc.unique_integer([:positive])}"

    {:ok, _, _} =
      Store.create_once(recorded_id,
        state: %{
          "tenant_id" => "tnt_1",
          "group_id" => "grp_1",
          "status" => "joining",
          "runtime_source" => "native_runtime",
          "native_node" => "dead@node",
          "captions" => [
            %{"speaker" => "Alice", "text" => "Important decision", "timestamp" => 1_750_000_200}
          ]
        }
      )

    {:ok, _, _} =
      Store.create_once(blank_id,
        state: %{
          "tenant_id" => "tnt_1",
          "group_id" => "grp_1",
          "status" => "active",
          "runtime_source" => "native_runtime",
          "native_node" => "dead@node",
          "captions" => [%{"speaker" => "Alice", "text" => "   "}]
        }
      )

    {:ok, _, _} =
      Store.create_once(outgoing_id,
        state: %{
          "tenant_id" => "tnt_1",
          "group_id" => "grp_1",
          "status" => "active",
          "runtime_source" => "native_runtime",
          "native_node" => "dead@node",
          "chats" => [%{"direction" => "outgoing", "text" => "hello from bot"}]
        }
      )

    {:ok, _, _} =
      Store.create_once(unreadable_id,
        state: %{
          "tenant_id" => "tnt_1",
          "group_id" => "grp_1",
          "status" => "active",
          "runtime_source" => "native_runtime",
          "native_node" => "dead@node",
          "artifacts" => %{"transcript" => %{"url" => "https://example.com/t.txt"}}
        }
      )

    {:ok, _, _} =
      Store.create_once(denied_id,
        state: %{
          "tenant_id" => "tnt_1",
          "group_id" => "grp_1",
          "status" => "joining",
          "runtime_source" => "native_runtime",
          "native_node" => "dead@node",
          "reason_code" => "admission_denied",
          "captions" => [%{"speaker" => "Alice", "text" => "ignored"}]
        }
      )

    assert {:ok, %{"meeting_id" => ^recorded_id, "status" => "done"}} =
             Runtime.leave("grp_1", recorded_id)

    assert {:ok, rec_doc, _} = Store.get(recorded_id)
    assert rec_doc["state"]["status"] == "done"
    assert rec_doc["state"]["joined_at"] == 1_750_000_200
    assert is_integer(rec_doc["state"]["left_at"])
    refute Map.has_key?(rec_doc["state"], "native_node")

    for id <- [blank_id, outgoing_id, unreadable_id, denied_id] do
      assert {:ok, %{"meeting_id" => ^id, "status" => "cancelled"}} = Runtime.leave("grp_1", id)
      assert {:ok, doc, _} = Store.get(id)
      assert doc["state"]["status"] == "cancelled"
      refute Map.has_key?(doc["state"], "native_node")
    end
  end

  test "leave retries live dispatch when native_node changes concurrently after :not_found" do
    prev_dispatch = SystemsRuntime.get_env(:salix_meet, :meeting_dispatch_mod)
    meeting_id = "mtg-leave-reattach-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    SystemsRuntime.put_env(:salix_meet, :leave_race_meeting_id, meeting_id)

    defmodule ReattachingLeaveDispatch do
      @behaviour SalixMeet.Ports.MeetingDispatch
      @impl true
      def join(_), do: {:error, :unused}
      @impl true
      def send_chat(_), do: {:error, :unused}
      @impl true
      def session_status(_), do: {:ok, :live}

      @impl true
      def leave(%{"native_node" => "old@node"}) do
        id = SystemsRuntime.fetch_env!(:salix_meet, :leave_race_meeting_id)
        {:ok, _, _} = Store.update_state_retrying(id, &Map.put(&1, "native_node", "new@node"))
        {:error, :not_found}
      end

      def leave(%{"native_node" => "new@node"}), do: :ok
    end

    SystemsRuntime.put_env(:salix_meet, :meeting_dispatch_mod, ReattachingLeaveDispatch)

    on_exit(fn ->
      restore_env(:salix_meet, :meeting_dispatch_mod, prev_dispatch)
      SystemsRuntime.delete_env(:salix_meet, :leave_race_meeting_id)
    end)

    {:ok, _, _} =
      Store.create_once(meeting_id,
        state: %{
          "tenant_id" => "tnt_1",
          "group_id" => "grp_1",
          "status" => "active",
          "runtime_source" => "native_runtime",
          "native_node" => "old@node"
        }
      )

    assert {:ok, %{"meeting_id" => ^meeting_id, "status" => "leaving"}} =
             Runtime.leave("grp_1", meeting_id)
  end

  test "cancel_pre_dispatch propagates transient S3 errors without overwriting active state" do
    meeting_id = "mtg-leave-s3err-#{SystemsRuntime.Proc.unique_integer([:positive])}"

    {:ok, _, _} =
      Store.create_once(meeting_id,
        state: %{
          "tenant_id" => "tnt_1",
          "group_id" => "grp_1",
          "status" => "active",
          "runtime_source" => "automatic"
        }
      )

    :ok = SalixStore.S3.Fake.set_fault({:fail, 503, :put, Keys.meet_state(meeting_id)})
    assert {:error, {:http, 503}} = Runtime.leave("grp_1", meeting_id)
    assert {:ok, doc, _} = Store.get(meeting_id)
    assert doc["state"]["status"] == "active"
  end

  test "leave returns :join_in_progress without recursing when pre-dispatch join is dispatching without a target" do
    meeting_id = "mtg-leave-norecurse-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    now_ms = SystemsClock.system_time(:millisecond)

    {:ok, _, _} =
      Store.create_once(meeting_id,
        state: %{
          "tenant_id" => "tnt_1",
          "group_id" => "grp_1",
          "status" => "joining",
          "runtime_source" => "automatic",
          "join_dispatch" => %{
            "status" => "dispatching",
            "generation" => "gen-in-flight",
            "claimed_at" => now_ms
          }
        }
      )

    assert {:error, :join_in_progress} = Runtime.leave("grp_1", meeting_id)
    assert {:ok, doc, _} = Store.get(meeting_id)
    assert doc["state"]["status"] == "joining"
  end

  test "leave returns :join_in_progress instead of cancelling when native_runtime is mid-dispatch and returns :not_found" do
    meeting_id = "mtg-leave-mid-dispatch-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    now_ms = SystemsClock.system_time(:millisecond)

    {:ok, _, _} =
      Store.create_once(meeting_id,
        state: %{
          "tenant_id" => "tnt_1",
          "group_id" => "grp_1",
          "status" => "joining",
          "runtime_source" => "native_runtime",
          "join_dispatch" => %{
            "status" => "dispatching",
            "generation" => "gen-mid-1",
            "claimed_at" => now_ms
          }
        }
      )

    defmodule NotFoundMidDispatch do
      @behaviour SalixMeet.Ports.MeetingDispatch
      @impl true
      def join(_), do: {:error, :unused}
      @impl true
      def send_chat(_), do: {:error, :unused}
      @impl true
      def session_status(_), do: {:ok, :none}
      @impl true
      def leave(_), do: {:error, :not_found}
    end

    prev = SystemsRuntime.get_env(:salix_meet, :meeting_dispatch_mod)
    SystemsRuntime.put_env(:salix_meet, :meeting_dispatch_mod, NotFoundMidDispatch)
    on_exit(fn -> restore_env(:salix_meet, :meeting_dispatch_mod, prev) end)

    assert {:error, :join_in_progress} = Runtime.leave("grp_1", meeting_id)
    assert {:ok, doc, _} = Store.get(meeting_id)
    assert doc["state"]["status"] == "joining"
  end

  test "leave returns :leave_retry_exhausted when native_node keeps changing past retry budget" do
    meeting_id = "mtg-leave-exhaust-#{SystemsRuntime.Proc.unique_integer([:positive])}"

    {:ok, _, _} =
      Store.create_once(meeting_id,
        state: %{
          "tenant_id" => "tnt_1",
          "group_id" => "grp_1",
          "status" => "active",
          "runtime_source" => "native_runtime",
          "native_node" => "pod-0@10.0.0.1"
        }
      )

    defmodule AlwaysMovingNodeDispatch do
      @behaviour SalixMeet.Ports.MeetingDispatch
      @impl true
      def join(_), do: {:error, :unused}
      @impl true
      def send_chat(_), do: {:error, :unused}
      @impl true
      def session_status(_), do: {:ok, :none}
      @impl true
      def leave(%{"meeting_id" => id}) do
        n = SystemsRuntime.get_env(:salix_meet, :moving_node_seq, 0) + 1
        SystemsRuntime.put_env(:salix_meet, :moving_node_seq, n)

        {:ok, _, _} =
          Store.update_state_retrying(id, &Map.put(&1, "native_node", "pod-#{n}@10.0.0.1"))

        {:error, :not_found}
      end
    end

    prev = SystemsRuntime.get_env(:salix_meet, :meeting_dispatch_mod)
    SystemsRuntime.put_env(:salix_meet, :meeting_dispatch_mod, AlwaysMovingNodeDispatch)
    SystemsRuntime.put_env(:salix_meet, :moving_node_seq, 0)

    on_exit(fn ->
      restore_env(:salix_meet, :meeting_dispatch_mod, prev)
      SystemsRuntime.delete_env(:salix_meet, :moving_node_seq)
    end)

    assert {:error, :leave_retry_exhausted} = Runtime.leave("grp_1", meeting_id)
    assert {:ok, doc, _} = Store.get(meeting_id)
    assert doc["state"]["status"] == "active"
  end

  test "leave retries live dispatch instead of cancelling when same-node redispatch finishes before :not_found" do
    meeting_id = "mtg-leave-same-node-gen-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    now_ms = SystemsClock.system_time(:millisecond)

    {:ok, _, _} =
      Store.create_once(meeting_id,
        state: %{
          "tenant_id" => "tnt_1",
          "group_id" => "grp_1",
          "status" => "joining",
          "runtime_source" => "native_runtime",
          "native_node" => "pod-1@10.0.0.1",
          "join_dispatch" => %{
            "status" => "dispatched",
            "generation" => "gen-1",
            "claimed_at" => now_ms - 10_000,
            "completed_at" => now_ms - 9_000
          }
        }
      )

    defmodule SameNodeRedispatchLeave do
      @behaviour SalixMeet.Ports.MeetingDispatch
      @impl true
      def join(_), do: {:error, :unused}
      @impl true
      def send_chat(_), do: {:error, :unused}
      @impl true
      def session_status(_), do: {:ok, :live}

      @impl true
      def leave(%{"meeting_id" => id}) do
        n = SystemsRuntime.get_env(:salix_meet, :same_node_leave_calls, 0) + 1
        SystemsRuntime.put_env(:salix_meet, :same_node_leave_calls, n)

        if n == 1 do
          now = SystemsClock.system_time(:millisecond)

          {:ok, _, _} =
            Store.update_state_retrying(id, fn st ->
              Map.put(st, "join_dispatch", %{
                "status" => "dispatched",
                "generation" => "gen-2",
                "claimed_at" => now,
                "completed_at" => now
              })
            end)

          {:error, :not_found}
        else
          :ok
        end
      end
    end

    prev = SystemsRuntime.get_env(:salix_meet, :meeting_dispatch_mod)
    SystemsRuntime.put_env(:salix_meet, :meeting_dispatch_mod, SameNodeRedispatchLeave)
    SystemsRuntime.put_env(:salix_meet, :same_node_leave_calls, 0)

    on_exit(fn ->
      restore_env(:salix_meet, :meeting_dispatch_mod, prev)
      SystemsRuntime.delete_env(:salix_meet, :same_node_leave_calls)
    end)

    assert {:ok, %{"meeting_id" => ^meeting_id, "status" => "leaving"}} =
             Runtime.leave("grp_1", meeting_id)

    assert SystemsRuntime.get_env(:salix_meet, :same_node_leave_calls) == 2
    assert {:ok, doc, _} = Store.get(meeting_id)
    assert doc["state"]["status"] == "joining"
  end

  defp put_group!(tenant_id, group_id) do
    now = SystemsClock.system_time(:second)

    rec = %{
      "tenant_id" => tenant_id,
      "group_id" => group_id,
      "name" => "Meeting Group",
      "router_conversation_id" => SalixStore.Ids.new_conversation_id(),
      "billing_owner" => %{
        "billing_account_id" => "ba-meeting-" <> group_id,
        "surface" => "bridge",
        "product_owner_type" => "organization",
        "product_owner_id" => "org-meeting",
        "salix_tenant_id" => tenant_id,
        "salix_group_id" => group_id
      },
      "created_at" => now,
      "updated_at" => now
    }

    {:ok, _} = S3.put(Keys.ctl_group(group_id), Jason.encode!(rec), if_none_match: "*")
    rec
  end

  defp put_agent_record!(tenant_id, group_id, agent_id, _session_id, overrides \\ %{}) do
    now = SystemsClock.system_time(:second)

    rec =
      Map.merge(
        %{
          "agent_id" => agent_id,
          "tenant_id" => tenant_id,
          "group_id" => group_id,
          "role" => "meeting",
          "name" => "__internal_meeting_agent",
          "system_prompt" => "",
          "router_system_prompt" => "",
          "db_namespace" => "salix:" <> agent_id,
          "status" => "idle",
          "purpose" => "meeting",
          "hidden" => true,
          "created_at" => now,
          "heartbeat_schedule_id" => SalixStore.Ids.new_schedule_id(),
          "tool_router_enabled" => false
        },
        overrides
      )

    {:ok, _} = SalixStore.AgentPGStore.create(agent_id, to_string(node()), SalixAgent.State, rec)
    rec
  end

  defp put_meeting_slot!(tenant_id, group_id, agent_id, session_id \\ nil) do
    session_id = session_id || Ids.new_session_id()
    now = SystemsClock.system_time(:second)

    record = %{
      "tenant_id" => tenant_id,
      "group_id" => group_id,
      "meeting_agent_id" => agent_id,
      "meeting_session_id" => session_id,
      "status" => "idle",
      "billing_owner" => %{},
      "created_at" => now,
      "updated_at" => now
    }

    {:ok, _} = S3.put(Keys.meet_agent(group_id), Jason.encode!(record), if_none_match: "*")
  end

  defp create_valid_meeting_state!(agent_id, session_id) do
    {:ok, _} =
      SalixAgent.TestSupport.SessionFixture.create(agent_id, session_id, %{
        "name" => "__internal_meeting_agent",
        "hidden" => true
      })
  end

  defp read_json(key) do
    case S3.get(key) do
      {:ok, %{body: body}} -> Jason.decode(body)
      other -> other
    end
  end

  defp meeting_session_has?(meeting_agent, text) do
    case SalixAgent.InternalSessionStore.read(
           meeting_agent["meeting_agent_id"],
           meeting_agent["meeting_session_id"]
         ) do
      {:ok, session} ->
        session
        |> SalixAgent.InternalSession.get(:messages)
        |> Enum.any?(&(to_string(Map.get(&1, :content)) =~ text))

      _ ->
        false
    end
  end

  defp with_noop_storage_authorization(fun) do
    previous = SystemsRuntime.get_env(:salix_agent, :storage_authorization_mod)

    SystemsRuntime.put_env(
      :salix_agent,
      :storage_authorization_mod,
      SalixAgent.StorageAuthorization.Noop
    )

    try do
      fun.()
    after
      restore_env(:salix_agent, :storage_authorization_mod, previous)
    end
  end

  defp temp_artifact!(label, body) do
    path =
      Path.join(
        System.tmp_dir!(),
        "meeting-#{label}-#{SystemsRuntime.Proc.unique_integer([:positive])}.txt"
      )

    File.write!(path, body)
    on_exit(fn -> File.rm(path) end)
    path
  end

  defp artifact_event(meeting_id, event_id, source_path) do
    %{
      "type" => "meeting_runtime_update",
      "event_id" => event_id,
      "meeting_id" => meeting_id,
      "status" => "done",
      "artifacts" => [
        %{
          "kind" => "transcript",
          "filename" => "transcript.txt",
          "content_type" => "text/plain",
          "src_path" => source_path
        }
      ]
    }
  end

  defp ensure_fake_s3_started! do
    case SystemsRuntime.Proc.whereis(SalixStore.S3.Fake) do
      nil -> start_supervised!(SalixStore.S3.Fake)
      _pid -> :ok
    end
  end

  defp ensure_mock_llm_started! do
    case SystemsRuntime.Proc.whereis(SalixAgent.LLM.Mock) do
      nil -> start_supervised!(SalixAgent.LLM.Mock)
      _pid -> :ok
    end
  end

  defp ensure_fake_provider_started! do
    case SystemsRuntime.Proc.whereis(FakeMeetingProvider) do
      nil -> start_supervised!(FakeMeetingProvider)
      _pid -> :ok
    end
  end

  defp stop_all_agents do
    if SystemsRuntime.Proc.whereis(SalixAgent.Registry) do
      SalixAgent.Registry
      |> Registry.select([{{:"$1", :"$2", :"$3"}, [], [:"$1"]}])
      |> Enum.uniq()
      |> Enum.each(&SalixAgent.Fleet.stop/1)
    end

    :ok
  end

  defp restore_env(app, key, nil), do: SystemsRuntime.delete_env(app, key)
  defp restore_env(app, key, value), do: SystemsRuntime.put_env(app, key, value)
end
