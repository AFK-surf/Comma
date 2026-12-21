defmodule CommaWeb.PersonalMeetingPortTest do
  @moduledoc """
  Integration coverage for `CommaWeb.PersonalMeetingPort`:
  - `ensure_meeting_task/2` creates a personal Meeting Task with `cloud_meeting` metadata
  - `post/5` attaches an empty `delivery_filter` so status and notes never wake the Task Worker
  - `sync_live_status/3` updates both `Comma.LiveStatuses` and the Task's `cloud_meeting.phase`
    and closes the Task on terminal phases (`done` -> `completed`, `failed`, `cancelled`)
  """
  use Comma.DataCase, async: false

  alias Comma.{Accounts, LiveStatuses, Repo}
  alias Comma.Data.{Workspace, WorkspaceMembership}
  alias CommaWeb.PersonalMeetingPort
  alias SalixIM.Conversations
  alias SalixStore.Ids

  setup do
    prev_s3 = SystemsRuntime.get_env(:salix_store, :s3_backend)
    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)

    case SystemsRuntime.Proc.whereis(SalixStore.S3.Fake) do
      nil -> start_supervised!(SalixStore.S3.Fake)
      _pid -> SalixStore.S3.Fake.reset()
    end

    SalixAgent.TestSupport.configure_control_fixtures!()
    SalixAgent.TestSupport.stop_all_agents()

    on_exit(fn ->
      SalixAgent.TestSupport.stop_all_agents()
      SystemsRuntime.put_env(:salix_store, :s3_backend, prev_s3)
    end)

    suffix = SystemsRuntime.Proc.unique_integer([:positive])

    {:ok, user} =
      Accounts.create_user(%{
        "email" => "pm-port-#{suffix}@example.test",
        "name" => "Lin",
        "locale" => "en"
      })

    tenant = Ids.new_tenant_id()
    group = Ids.new_group_id(tenant)
    router_id = Ids.new_agent_id(group)
    worker_id = Ids.new_agent_id(group)

    SalixAgent.TestSupport.create_control_agent!(router_id, %{
      "tenant_id" => tenant,
      "group_id" => group,
      "name" => "Router",
      "role" => "router"
    })

    SalixAgent.TestSupport.create_control_agent!(worker_id, %{
      "tenant_id" => tenant,
      "group_id" => group,
      "name" => "Worker",
      "role" => "worker"
    })

    SalixAgent.TestSupport.create_control_group!(group, %{
      "tenant_id" => tenant,
      "router_agent_id" => router_id,
      "name" => "Personal Port Test"
    })

    ws =
      Repo.insert!(%Workspace{
        id: "wsp_pmp_#{suffix}",
        owner_user_id: user["id"],
        kind: "standard",
        salix_tenant_id: tenant,
        salix_group_id: group,
        group_generation: "pmp-test",
        salix_router_agent_id: router_id,
        salix_worker_agent_id: worker_id,
        billing_owner_id: "pmp-test",
        name: "PM Port Workspace",
        status: "active"
      })

    Repo.insert!(%WorkspaceMembership{
      workspace_id: ws.id,
      user_id: user["id"],
      role: "owner",
      status: "active"
    })

    %{
      user: user,
      workspace: ws,
      group_id: group,
      router_id: router_id,
      worker_id: worker_id
    }
  end

  test "creates Meeting Task, posts with empty delivery_filter, updates phase, and closes Task on done",
       %{user: user, group_id: group_id, router_id: router_id} do
    meeting_id = "mtg-port-1"

    assert {:ok, task_id} =
             PersonalMeetingPort.ensure_meeting_task(group_id, %{
               "meeting_id" => meeting_id,
               "meet_url" => "https://meet.google.com/abc-defg-hij",
               "title" => "Architecture Review",
               "bot_name" => "Lin's Comma",
               "origin" => "direct_ui",
               "user_id" => user["id"],
               "agent_id" => router_id,
               "language" => "en"
             })

    assert is_binary(task_id) and task_id != ""

    assert {:ok, %{"status" => "active", "metadata" => %{"cloud_meeting" => cloud}}} =
             Conversations.get_group_conversation(group_id, task_id)

    assert cloud["meeting_id"] == meeting_id
    assert cloud["phase"] == "joining"

    # Posting a status update sets delivery_filter to empty participant_ids so Worker is never woken.
    assert {:ok, _posted} =
             PersonalMeetingPort.post(
               group_id,
               task_id,
               router_id,
               "meeting:#{meeting_id}:status:in_meeting:task",
               "Joined the meeting."
             )

    assert {:ok, messages} = Conversations.list_group_conversation_messages(group_id, task_id)

    status_msg =
      Enum.find(messages, fn msg ->
        msg["client_request_id"] == "meeting:#{meeting_id}:status:in_meeting:task"
      end)

    assert status_msg != nil
    assert status_msg["delivery_filter"] == %{"participant_ids" => []}

    state = %{
      "meeting_id" => meeting_id,
      "title" => "Architecture Review",
      "bot_name" => "Lin's Comma",
      "comma_ref" => %{
        "task_conversation_id" => task_id,
        "language" => "en"
      }
    }

    assert :ok = PersonalMeetingPort.sync_live_status(group_id, state, "in_meeting")

    assert {:ok,
            %{
              "status" => "active",
              "metadata" => %{"cloud_meeting" => %{"phase" => "in_meeting"}}
            }} =
             Conversations.get_group_conversation(group_id, task_id)

    assert Enum.any?(
             LiveStatuses.list_active(group_id),
             &(&1["key"] == "meeting:#{meeting_id}" and &1["conversation_id"] == task_id)
           )

    assert :ok = PersonalMeetingPort.sync_live_status(group_id, state, "done")

    assert {:ok,
            %{
              "status" => "completed",
              "metadata" => %{"cloud_meeting" => %{"phase" => "done"}}
            }} =
             Conversations.get_group_conversation(group_id, task_id)

    refute Enum.any?(LiveStatuses.list_active(group_id), &(&1["key"] == "meeting:#{meeting_id}"))
  end

  test "publish_artifacts isolates audio into fresh blob, treats missing audio as ok, and returns error on transient copy failure",
       %{workspace: ws, group_id: group_id, router_id: router_id} do
    meeting_agent_id = Ids.new_agent_id(group_id)

    SalixAgent.TestSupport.create_control_agent!(meeting_agent_id, %{
      "tenant_id" => ws.salix_tenant_id,
      "group_id" => group_id,
      "name" => "Meeting Agent",
      "role" => "worker"
    })

    {:ok, audio_event} =
      SalixAgent.AgentWorkspace.prepare_write(meeting_agent_id, "/meeting/audio.ogg", "ogg-bytes")

    {:ok, _} =
      SalixAgent.AgentWorkspace.seed_operation(
        meeting_agent_id,
        "seed-meeting-audio",
        %{"ok" => true},
        [audio_event]
      )

    {:ok, src_audio_entry} =
      SalixAgent.AgentWorkspace.entry(meeting_agent_id, "/meeting/audio.ogg")

    src_audio_uuid = src_audio_entry["ref"]["uuid"]

    state = %{
      "meeting_id" => "mtg-art-1",
      "title" => "Sync Notes",
      "meeting_agent_id" => meeting_agent_id,
      "comma_ref" => %{"agent_id" => router_id},
      "artifacts" => %{"audio" => %{"path" => "/meeting/audio.ogg"}}
    }

    # 1. Transient S3 error during audio copy returns {:error, _} (retryable by CommaProvider).
    SalixStore.S3.Fake.set_fault({:fail, 503, :head, SalixStore.Keys.blob(src_audio_uuid)})

    assert {:error, _reason} =
             PersonalMeetingPort.publish_artifacts("mtg-art-1", state, %{
               "summary_md" => "# Summary",
               "retain_audio" => true
             })

    SalixStore.S3.Fake.set_fault(nil)

    # 2. Retry succeeds with a fresh isolated blob UUID in Router's workspace.
    assert {:ok, blocks} =
             PersonalMeetingPort.publish_artifacts("mtg-art-1", state, %{
               "summary_md" => "# Summary",
               "retain_audio" => true
             })

    audio_block = Enum.find(blocks, &String.ends_with?(&1["path"], ".ogg"))
    assert audio_block != nil

    {:ok, dst_audio_entry} = SalixAgent.AgentWorkspace.entry(router_id, audio_block["path"])
    assert dst_audio_entry["ref"]["uuid"] != src_audio_uuid

    # Deleting original meeting blob leaves Router's isolated copy readable.
    assert :ok = SalixStore.S3.delete(SalixStore.Keys.blob(src_audio_uuid))
    assert {:ok, "ogg-bytes"} = SalixAgent.AgentWorkspace.read(router_id, audio_block["path"])

    # 3. Missing audio (:not_found) is treated as "no audio" and succeeds with text artifacts only.
    missing_state = put_in(state, ["artifacts", "audio", "path"], "/meeting/absent.ogg")

    assert {:ok, text_only_blocks} =
             PersonalMeetingPort.publish_artifacts("mtg-art-2", missing_state, %{
               "summary_md" => "# Text Only",
               "retain_audio" => true
             })

    assert length(text_only_blocks) == 1
    assert hd(text_only_blocks)["file_name"] == "sync-notes.summary.md"

    # 4. Audio manifest entry exists, but S3 blob object returns 404 :not_found -> treated as no audio.
    {:ok, dangling_event} =
      SalixAgent.AgentWorkspace.prepare_write(meeting_agent_id, "/meeting/dangling.ogg", "gone")

    {:ok, _} =
      SalixAgent.AgentWorkspace.seed_operation(
        meeting_agent_id,
        "seed-dangling-audio",
        %{"ok" => true},
        [dangling_event]
      )

    {:ok, dangling_entry} =
      SalixAgent.AgentWorkspace.entry(meeting_agent_id, "/meeting/dangling.ogg")

    assert :ok = SalixStore.S3.delete(SalixStore.Keys.blob(dangling_entry["ref"]["uuid"]))

    dangling_state = put_in(state, ["artifacts", "audio", "path"], "/meeting/dangling.ogg")

    assert {:ok, dangling_blocks} =
             PersonalMeetingPort.publish_artifacts("mtg-art-dangling", dangling_state, %{
               "summary_md" => "# Dangling Audio Fallback",
               "retain_audio" => true
             })

    assert length(dangling_blocks) == 1
    assert hd(dangling_blocks)["file_name"] == "sync-notes.summary.md"

    # 5. Ambiguous commit error (manifest PUT succeeds/lands late after ack error) must NOT discard
    #    prepared blobs so retry hits operation idempotency with both summary and audio readable.
    {:ok, amb_audio_event} =
      SalixAgent.AgentWorkspace.prepare_write(
        meeting_agent_id,
        "/meeting/ambiguous.ogg",
        "amb-ogg-bytes"
      )

    {:ok, _} =
      SalixAgent.AgentWorkspace.seed_operation(
        meeting_agent_id,
        "seed-ambiguous-audio",
        %{"ok" => true},
        [amb_audio_event]
      )

    amb_state = %{
      "meeting_id" => "mtg-art-ambiguous",
      "title" => "Ambiguous Notes",
      "meeting_agent_id" => meeting_agent_id,
      "comma_ref" => %{"agent_id" => router_id},
      "artifacts" => %{"audio" => %{"path" => "/meeting/ambiguous.ogg"}}
    }

    router_manifest_key = SalixStore.Keys.agent_workspace_state(router_id)
    SalixStore.S3.Fake.set_fault({:ambiguous_after, :put, router_manifest_key})

    assert {:error, _reason} =
             PersonalMeetingPort.publish_artifacts("mtg-art-ambiguous", amb_state, %{
               "summary_md" => "# Ambiguous Summary",
               "retain_audio" => true
             })

    SalixStore.S3.Fake.set_fault(nil)

    assert {:ok, retry_blocks} =
             PersonalMeetingPort.publish_artifacts("mtg-art-ambiguous", amb_state, %{
               "summary_md" => "# Ambiguous Summary",
               "retain_audio" => true
             })

    summary_block = Enum.find(retry_blocks, &String.ends_with?(&1["path"], ".summary.md"))
    retry_audio_block = Enum.find(retry_blocks, &String.ends_with?(&1["path"], ".ogg"))
    assert summary_block != nil
    assert retry_audio_block != nil

    assert {:ok, "# Ambiguous Summary"} =
             SalixAgent.AgentWorkspace.read(router_id, summary_block["path"])

    assert {:ok, "amb-ogg-bytes"} =
             SalixAgent.AgentWorkspace.read(router_id, retry_audio_block["path"])
  end
end
