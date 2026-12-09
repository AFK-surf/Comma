defmodule CommaWeb.MeetingTaskUploadTest do
  use Comma.DataCase, async: false
  use SalixAgent.TestSupport.Settle, scope: ["Elixir.CommaWeb", "Elixir.Comma"]

  import Plug.Test
  import Plug.Conn

  @moduletag :capture_log

  @admin_token "test-token"

  setup do
    unless SystemsRuntime.Proc.whereis(BillingCore.Repo), do: start_supervised!(BillingCore.Repo)
    billing_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(BillingCore.Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(billing_owner) end)

    if SystemsRuntime.Proc.whereis(SalixStore.S3.Fake),
      do: SalixStore.S3.Fake.reset(),
      else: start_supervised!(SalixStore.S3.Fake)

    SalixAgent.TestSupport.stop_all_agents()

    previous =
      for {app, key} <- [
            {:salix_store, :s3_backend},
            {:salix_agent, :agent_management_ports},
            {:salix_agent, :llm},
            {:comma_core, :salix_client},
            {:comma_web, :api_token}
          ],
          do: {app, key, SystemsRuntime.get_env(app, key)}

    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
    SystemsRuntime.put_env(:salix_agent, :agent_management_ports, CommaWeb.AgentManagement)
    SystemsRuntime.put_env(:salix_agent, :llm, SalixAgent.LLM.Mock)
    SalixAgent.LLM.Mock.script([])
    SalixAgent.TestSupport.configure_platform_models!()
    SystemsRuntime.put_env(:comma_core, :salix_client, CommaWeb.SalixClient)
    SystemsRuntime.put_env(:comma_web, :api_token, @admin_token)

    on_exit(fn ->
      SalixAgent.TestSupport.stop_all_agents()

      for {app, key, value} <- previous do
        if is_nil(value),
          do: SystemsRuntime.delete_env(app, key),
          else: SystemsRuntime.put_env(app, key, value)
      end
    end)

    {user, workspace, token} = create_user_workspace!("meeting-upload")
    %{user: user, workspace: workspace, token: token}
  end

  defp admin_req(method, path, opts) do
    Req.request!(
      [
        method: method,
        url: CommaWeb.Application.base_url() <> path,
        headers: [{"authorization", "Bearer " <> @admin_token}],
        retry: false
      ] ++ opts
    )
  end

  defp expect_status(resp, status) do
    assert resp.status == status, inspect(resp.body)
    resp
  end

  defp fund!(%{"billing_account_id" => account_id, "id" => workspace_id}) do
    :ok =
      BillingCore.Accounts.ensure_account(%{
        repo: BillingCore.Repo,
        billing_account_id: account_id,
        surface: "comma",
        product_owner_type: "workspace",
        product_owner_id: workspace_id
      })

    {:ok, _grant} =
      BillingCore.Credits.issue_grant(%{
        repo: BillingCore.Repo,
        billing_account_id: account_id,
        credits: 100,
        valid_from: ~U[2026-06-17 00:00:00Z],
        expires_at:
          SystemsClock.utc_now() |> DateTime.add(30, :day) |> DateTime.truncate(:second),
        source_type: "manual_contract",
        source_id: "meeting-upload-test:#{workspace_id}",
        source_event_id: "meeting-upload-test:#{workspace_id}",
        idempotency_key: "meeting-upload-test:#{workspace_id}"
      })
  end

  defp create_user_workspace!(prefix) do
    user =
      admin_req(:post, "/v1/comma/admin/users",
        json: %{
          "email" => "#{prefix}-#{SystemsRuntime.Proc.unique_integer([:positive])}@example.com"
        }
      )
      |> expect_status(201)
      |> Map.fetch!(:body)

    workspace = create_ready_workspace!(user["id"], %{"name" => "Atelier"})
    fund!(workspace)

    session =
      admin_req(:post, "/v1/comma/admin/users/#{user["id"]}/sessions", json: %{})
      |> expect_status(201)
      |> Map.fetch!(:body)

    {user, workspace, session["token"]}
  end

  defp api_call(token, method, path, body \\ nil) do
    headers = []

    conn =
      case body do
        nil ->
          conn(method, path)

        bin when is_binary(bin) ->
          conn(method, path, bin)
          |> put_req_header("content-type", "application/octet-stream")

        map when is_map(map) ->
          conn(method, path, Jason.encode!(map))
          |> put_req_header("content-type", "application/json")
      end

    conn = put_req_header(conn, "authorization", "Bearer " <> token)

    conn =
      Enum.reduce(headers, conn, fn {k, v}, acc ->
        put_req_header(acc, k, v)
      end)

    resp = CommaWeb.Router.call(conn, CommaWeb.Router.init([]))
    decoded = if resp.resp_body != "", do: Jason.decode!(resp.resp_body), else: nil
    {resp.status, decoded}
  end

  defp multipart_upload!(token, group_id, name, payload) when is_binary(payload) do
    total_size = byte_size(payload)

    {201, %{"upload_id" => upload_id, "part_size" => part_size}} =
      api_call(token, :post, "/v1/comma/groups/#{group_id}/uploads", %{"size" => total_size})

    parts = chunk_binary(payload, part_size)

    etags =
      parts
      |> Enum.with_index(1)
      |> Enum.map(fn {chunk, part_num} ->
        {200, %{"etag" => etag}} =
          api_call(
            token,
            :put,
            "/v1/comma/groups/#{group_id}/uploads/#{upload_id}/parts/#{part_num}",
            chunk
          )

        etag
      end)

    {201, file} =
      api_call(token, :post, "/v1/comma/groups/#{group_id}/uploads/#{upload_id}/complete", %{
        "name" => name,
        "etags" => etags
      })

    Map.put(file, "part_count", length(parts))
  end

  defp chunk_binary(<<>>, _size), do: []
  defp chunk_binary(bin, size) when byte_size(bin) <= size, do: [bin]

  defp chunk_binary(bin, size) do
    <<head::binary-size(^size), rest::binary>> = bin
    [head | chunk_binary(rest, size)]
  end

  defp enter_meeting!(token, group_id, occurrence_id) do
    {200, task} =
      api_call(token, :post, "/v1/comma/groups/#{group_id}/meeting-tasks", %{
        "occurrence_id" => occurrence_id,
        "name" => "Design Sync",
        "started_at" => 1_790_000_000_000,
        "archive_date" => "2026-12-02"
      })

    task
  end

  defp finalize_payload(version, recording_id, file, smart_summary \\ true) do
    %{
      "action" => "finalize",
      "version" => version,
      "smart_summary" => smart_summary,
      "recording" => %{
        "recording_id" => recording_id,
        "durationMs" => 45_000,
        "driveFile" => %{"space" => "comma-drive", "path" => "recording/2026-12-02/meeting.m4a"}
      },
      "file" => file
    }
  end

  test "multipart upload finalize binds immutable blob_ref and zero-copy projects into Worker VFS",
       c do
    group_id = c.workspace["default_group_id"]
    router_id = c.workspace["router_agent_id"]
    part_size = SalixStore.Blob.upload_part_size()
    part1 = :binary.copy(<<1, 2, 3, 4>>, div(part_size, 4))
    part2 = :binary.copy(<<5, 6, 7, 8>>, 250)
    full_bytes = part1 <> part2

    uploaded = multipart_upload!(c.token, group_id, "meeting.m4a", full_bytes)
    assert uploaded["part_count"] == 2
    assert uploaded["size"] == byte_size(full_bytes)
    assert String.starts_with?(uploaded["path"], "/uploads/")

    occ = "occurrence-upload0001"
    rec_id = "recording-upload0001"
    entered = enter_meeting!(c.token, group_id, occ)
    task_id = entered["task_id"]

    cmd =
      finalize_payload(1, rec_id, %{
        "uploadedPath" => uploaded["path"],
        "name" => "meeting.m4a",
        "mediaType" => "audio/mp4",
        "size" => byte_size(full_bytes)
      })

    assert {200, receipt} =
             api_call(c.token, :post, "/v1/comma/groups/#{group_id}/meeting-tasks/#{occ}", cmd)

    assert receipt["meeting"]["phase"] == "processing"
    assert receipt["meeting"]["version"] == 1

    # Acceptance pinned the immutable blob_ref and cleaned up the temporary staging entry
    # from Router VFS without breaking idempotent retries or Worker delivery projection.
    assert {:error, :not_found} = SalixIM.Ports.AgentWorkspace.list(router_id, uploaded["path"])

    assert {200, retry_receipt} =
             api_call(c.token, :post, "/v1/comma/groups/#{group_id}/meeting-tasks/#{occ}", cmd)

    assert retry_receipt["meeting"]["phase"] == "processing"
    assert retry_receipt["meeting"]["version"] == 1

    # Fetch committed conversation, worker participant, and meeting_recording message.
    {:ok, conv} = SalixIM.Conversations.get_group_conversation(group_id, task_id)
    worker_id = conv["task_worker_agent_id"]

    {:ok, %{"participants" => participants}} =
      SalixIM.Conversations.list_group_conversation_participants(group_id, task_id)

    worker_participant = Enum.find(participants, &(&1["agent_id"] == worker_id))
    assert is_map(worker_participant)

    {:ok, messages} =
      SalixIM.Conversations.list_group_conversation_messages(group_id, task_id, limit: 10)

    msg =
      Enum.find(messages, &(get_in(&1, ["metadata", "message_type"]) == "meeting_recording"))

    assert is_map(msg)
    assert get_in(msg, ["owner_uploads", "agent_id"]) == router_id

    # Materialize for Worker without any Connector/LocalFileImport involvement.
    delivery_rec =
      SalixIM.ConversationMessage.delivery_record(
        conv,
        msg,
        worker_participant,
        SystemsClock.system_time(:millisecond)
      )
      |> Map.put("participant_agent_id", worker_id)
      |> Map.put(
        "participant_payload",
        worker_participant["payload"] || %{"session_id" => "main"}
      )

    assert {:ok, ^worker_id, payload, _opts} =
             SalixIM.ConversationDelivery.materialize_agent(delivery_rec)

    blocks = Jason.decode!(payload.content)
    file_block = Enum.find(blocks, &(&1["type"] == "file"))
    assert is_map(file_block)
    assert String.starts_with?(file_block["path"], "/.conversation-attachments/")
    assert file_block["file_name"] == "meeting.m4a"
    assert file_block["mime_type"] == "audio/mp4"
    assert file_block["size"] == byte_size(full_bytes)
    refute Map.has_key?(file_block, "blob_ref")

    assert Enum.any?(
             payload.trusted_attachment_refs || [],
             &(&1["type"] == "file" and &1["path"] == file_block["path"])
           )

    assert {:ok, worker_ref} =
             SalixIM.Ports.AgentWorkspace.file_ref(worker_id, file_block["path"])

    assert worker_ref["size"] == byte_size(full_bytes)

    assert {:ok, stream, actual_size, _} =
             SalixIM.Ports.AgentWorkspace.read_ref_stream(worker_id, worker_ref, "meeting.m4a")

    assert actual_size == byte_size(full_bytes)
    assert IO.iodata_to_binary(Enum.to_list(stream)) == full_bytes

    assert {:ok, [read_msg]} =
             SalixIM.ConversationAttachments.materialize_messages(worker_id, [msg])

    read_file = Enum.find(read_msg["content"], &(&1["type"] == "file"))
    assert read_file["path"] == file_block["path"]
  end

  test "smart_summary false saves uploaded recording without waking Worker", c do
    group_id = c.workspace["default_group_id"]
    bytes = :binary.copy(<<9>>, 512)
    uploaded = multipart_upload!(c.token, group_id, "notes.m4a", bytes)

    occ = "occurrence-nosum0001"
    enter_meeting!(c.token, group_id, occ)

    cmd =
      finalize_payload(
        1,
        "recording-nosum0001",
        %{
          "uploadedPath" => uploaded["path"],
          "name" => "notes.m4a",
          "mediaType" => "audio/mp4",
          "size" => byte_size(bytes)
        },
        false
      )

    assert {200, receipt} =
             api_call(c.token, :post, "/v1/comma/groups/#{group_id}/meeting-tasks/#{occ}", cmd)

    assert receipt["meeting"]["phase"] == "saved"
    assert receipt["status"] == "completed"
  end

  test "a WAV recording (the Pion desktop app's) finalizes like an M4A one; another media type is refused",
       c do
    group_id = c.workspace["default_group_id"]
    bytes = :binary.copy(<<0>>, 2048)
    uploaded = multipart_upload!(c.token, group_id, "recording-1.wav", bytes)

    occ = "occurrence-wav000001"
    enter_meeting!(c.token, group_id, occ)

    file = %{
      "uploadedPath" => uploaded["path"],
      "name" => "recording-1.wav",
      "mediaType" => "audio/ogg",
      "size" => byte_size(bytes)
    }

    assert {400, _} =
             api_call(
               c.token,
               :post,
               "/v1/comma/groups/#{group_id}/meeting-tasks/#{occ}",
               finalize_payload(1, "recording-wav000001", file, false)
             )

    assert {200, receipt} =
             api_call(
               c.token,
               :post,
               "/v1/comma/groups/#{group_id}/meeting-tasks/#{occ}",
               finalize_payload(
                 1,
                 "recording-wav000001",
                 %{file | "mediaType" => "audio/wav"},
                 false
               )
             )

    assert receipt["meeting"]["phase"] == "saved"
  end

  test "missing upload returns 404 task_upload_unavailable without wedging Task in saving", c do
    group_id = c.workspace["default_group_id"]
    occ = "occurrence-miss00001"
    entered = enter_meeting!(c.token, group_id, occ)
    task_id = entered["task_id"]

    missing_path = "/uploads/" <> String.duplicate("A", 22) <> "-missing.m4a"

    missing_cmd =
      finalize_payload(1, "recording-miss00001", %{
        "uploadedPath" => missing_path,
        "name" => "missing.m4a",
        "mediaType" => "audio/mp4",
        "size" => 1024
      })

    assert {404, %{"error" => "task_upload_unavailable"}} =
             api_call(
               c.token,
               :post,
               "/v1/comma/groups/#{group_id}/meeting-tasks/#{occ}",
               missing_cmd
             )

    # Task must NOT be wedged in "saving" with pending_finalize.
    {:ok, conv} = SalixIM.Conversations.get_group_conversation(group_id, task_id)
    assert get_in(conv, ["metadata", "desktop_meeting", "phase"]) == "awaiting_recording"
    assert is_nil(get_in(conv, ["metadata", "desktop_meeting", "pending_finalize"]))

    # Re-uploading and finalizing with the real path succeeds cleanly.
    bytes = :binary.copy(<<7>>, 1024)
    uploaded = multipart_upload!(c.token, group_id, "real.m4a", bytes)

    real_cmd =
      finalize_payload(1, "recording-miss00001", %{
        "uploadedPath" => uploaded["path"],
        "name" => "real.m4a",
        "mediaType" => "audio/mp4",
        "size" => byte_size(bytes)
      })

    assert {200, receipt} =
             api_call(
               c.token,
               :post,
               "/v1/comma/groups/#{group_id}/meeting-tasks/#{occ}",
               real_cmd
             )

    assert receipt["meeting"]["phase"] == "processing"
  end

  test "size mismatch, invalid paths, mixed file keys, cross-workspace upload, and discarded task are rejected",
       c do
    group_id = c.workspace["default_group_id"]
    bytes = :binary.copy(<<3>>, 300)
    uploaded = multipart_upload!(c.token, group_id, "size.m4a", bytes)

    occ = "occurrence-sec000001"
    entered = enter_meeting!(c.token, group_id, occ)
    task_id = entered["task_id"]

    # 1. Size mismatch -> 400 and Task not wedged in saving
    mismatch_cmd =
      finalize_payload(1, "recording-sec000001", %{
        "uploadedPath" => uploaded["path"],
        "name" => "size.m4a",
        "mediaType" => "audio/mp4",
        "size" => 999
      })

    assert {400, _} =
             api_call(
               c.token,
               :post,
               "/v1/comma/groups/#{group_id}/meeting-tasks/#{occ}",
               mismatch_cmd
             )

    {:ok, conv} = SalixIM.Conversations.get_group_conversation(group_id, task_id)
    assert get_in(conv, ["metadata", "desktop_meeting", "phase"]) == "awaiting_recording"

    # 2. Traversal path -> 400
    traversal_cmd =
      finalize_payload(1, "recording-sec000002", %{
        "uploadedPath" => "/uploads/../../../etc/passwd",
        "name" => "size.m4a",
        "mediaType" => "audio/mp4",
        "size" => 300
      })

    assert {400, _} =
             api_call(
               c.token,
               :post,
               "/v1/comma/groups/#{group_id}/meeting-tasks/#{occ}",
               traversal_cmd
             )

    # 3. Both uploadedPath and localFileRef -> 400
    mixed_cmd =
      finalize_payload(1, "recording-sec000003", %{
        "uploadedPath" => uploaded["path"],
        "localFileRef" => "lfi1_" <> String.duplicate("a", 43),
        "name" => "size.m4a",
        "mediaType" => "audio/mp4",
        "size" => 300
      })

    assert {400, _} =
             api_call(
               c.token,
               :post,
               "/v1/comma/groups/#{group_id}/meeting-tasks/#{occ}",
               mixed_cmd
             )

    # 4. Cross-workspace upload path -> 404 task_upload_unavailable
    {_other_user, other_ws, other_token} = create_user_workspace!("meeting-other")
    other_group = other_ws["default_group_id"]
    other_upload = multipart_upload!(other_token, other_group, "other.m4a", bytes)

    cross_cmd =
      finalize_payload(1, "recording-sec000004", %{
        "uploadedPath" => other_upload["path"],
        "name" => "other.m4a",
        "mediaType" => "audio/mp4",
        "size" => byte_size(bytes)
      })

    assert {404, %{"error" => "task_upload_unavailable"}} =
             api_call(
               c.token,
               :post,
               "/v1/comma/groups/#{group_id}/meeting-tasks/#{occ}",
               cross_cmd
             )

    # 5. Discarded task rejects finalize with 409
    assert {200, %{"meeting" => %{"phase" => "discarded"}}} =
             api_call(c.token, :post, "/v1/comma/groups/#{group_id}/meeting-tasks/#{occ}", %{
               "action" => "discard",
               "version" => 1
             })

    valid_cmd =
      finalize_payload(2, "recording-sec000005", %{
        "uploadedPath" => uploaded["path"],
        "name" => "size.m4a",
        "mediaType" => "audio/mp4",
        "size" => byte_size(bytes)
      })

    assert {409, _} =
             api_call(
               c.token,
               :post,
               "/v1/comma/groups/#{group_id}/meeting-tasks/#{occ}",
               valid_cmd
             )
  end

  test "legacy localFileRef finalize stays backward compatible and permanent rejection settles Task visibly",
       c do
    group_id = c.workspace["default_group_id"]
    occ = "occurrence-leg000001"
    rec_id = "recording-leg000001"
    entered = enter_meeting!(c.token, group_id, occ)
    task_id = entered["task_id"]

    legacy_ref = "lfi1_" <> String.duplicate("b", 43)
    now_ms = SystemsClock.system_time(:millisecond)

    assert {:ok, _reg} =
             SalixStore.LocalFileRefs.insert_registration(%{
               "local_file_ref" => legacy_ref,
               "version" => 2,
               "tenant_id" => c.workspace["salix_tenant_id"],
               "group_id" => group_id,
               "owner_user_id" => c.user["id"],
               "stable_device_id" => "dev_legacy_test_1",
               "state" => "registered",
               "created_at" => now_ms,
               "expires_at" => now_ms + 86_400_000
             })

    legacy_cmd =
      finalize_payload(1, rec_id, %{
        "localFileRef" => legacy_ref,
        "name" => "legacy.m4a",
        "mediaType" => "audio/mp4",
        "size" => 4096
      })

    assert {200, receipt} =
             api_call(
               c.token,
               :post,
               "/v1/comma/groups/#{group_id}/meeting-tasks/#{occ}",
               legacy_cmd
             )

    assert receipt["meeting"]["phase"] == "processing"

    {:ok, conv} = SalixIM.Conversations.get_group_conversation(group_id, task_id)
    worker_id = conv["task_worker_agent_id"]

    {:ok, %{"participants" => participants}} =
      SalixIM.Conversations.list_group_conversation_participants(group_id, task_id)

    worker_participant = Enum.find(participants, &(&1["agent_id"] == worker_id))

    {:ok, messages} =
      SalixIM.Conversations.list_group_conversation_messages(group_id, task_id, limit: 10)

    msg =
      Enum.find(messages, &(get_in(&1, ["metadata", "message_type"]) == "meeting_recording"))

    assert Enum.any?(
             msg["content"],
             &(&1["type"] == "local_file" and &1["local_file_ref"] == legacy_ref)
           )

    # Simulate permanent rejection by ConversationSource.reject/3 after holding window expires.
    {:ok, group} = SalixIM.GroupDirectory.get_group(group_id)

    binding = %{
      group: group,
      conversation: conv,
      participant: worker_participant,
      agent: %{"agent_id" => worker_id},
      session_id: get_in(worker_participant, ["payload", "session_id"]) || "main",
      start_seq: 0
    }

    assert {:ok, _scan} =
             SalixIM.ConversationSource.reject(
               binding,
               msg,
               {:error, :local_file_unavailable, true}
             )

    {:ok, settled} = SalixIM.Conversations.get_group_conversation(group_id, task_id)
    assert settled["status"] == "escalated"
    assert get_in(settled, ["metadata", "desktop_meeting", "phase"]) == "saved"

    {:ok, after_messages} =
      SalixIM.Conversations.list_group_conversation_messages(group_id, task_id, limit: 20)

    failure_notices =
      Enum.filter(
        after_messages,
        &(get_in(&1, ["metadata", "message_type"]) == "meeting_recording_failed")
      )

    assert [failure_notice] = failure_notices
    assert get_in(failure_notice, ["metadata", "reason"]) == "local_file_unavailable"

    # Repeated rejection is idempotent (no duplicate notice).
    assert {:ok, _scan} =
             SalixIM.ConversationSource.reject(
               binding,
               msg,
               {:error, :local_file_unavailable, true}
             )

    {:ok, after_retry_messages} =
      SalixIM.Conversations.list_group_conversation_messages(group_id, task_id, limit: 20)

    assert Enum.count(
             after_retry_messages,
             &(get_in(&1, ["metadata", "message_type"]) == "meeting_recording_failed")
           ) == 1
  end

  test "DesktopMeeting.plan permits refreshed uploadedPath on saving retry and ConversationSource holds transient attachment failures" do
    now = 1_700_000_000_000

    pending_cmd = %{
      "action" => "finalize",
      "version" => 2,
      "smart_summary" => true,
      "recording" => %{"recording_id" => "rec_1", "durationMs" => 12_000},
      "file" => %{
        "uploadedPath" => "/uploads/AAAAAAAAAAAAAAAAAAAAAA-meeting.m4a",
        "name" => "meeting.m4a",
        "mediaType" => "audio/mp4",
        "size" => 4096
      }
    }

    conversation = %{
      "kind" => "task",
      "status" => "active",
      "metadata" => %{
        "desktop_meeting" => %{
          "occurrence_id" => "occ_1",
          "owner_user_id" => "user_1",
          "version" => 2,
          "phase" => "saving",
          "pending_finalize" => pending_cmd
        }
      }
    }

    refreshed_cmd =
      put_in(
        pending_cmd,
        ["file", "uploadedPath"],
        "/uploads/BBBBBBBBBBBBBBBBBBBBBB-meeting.m4a"
      )

    assert {:ok, %{"phase" => "processing"}} =
             SalixIM.DesktopMeeting.plan(conversation, "user_1", refreshed_cmd)

    upgraded_cmd =
      put_in(pending_cmd, ["file"], %{
        "localFileRef" => "lf_ref_1",
        "name" => "meeting.m4a",
        "mediaType" => "audio/mp4",
        "size" => 4096
      })

    assert {:ok, %{"phase" => "processing"}} =
             SalixIM.DesktopMeeting.plan(conversation, "user_1", upgraded_cmd)

    conflicting_cmd = put_in(pending_cmd, ["file", "size"], 9999)

    assert {:error, {:conflict, _}} =
             SalixIM.DesktopMeeting.plan(conversation, "user_1", conflicting_cmd)

    msg = %{
      "metadata" => %{"message_type" => "meeting_recording"},
      "created_at" => now
    }

    attachment_err =
      SalixIM.ConversationAttachments.error_message("/uploads/x.m4a", {:http, 503})

    assert SalixIM.ConversationSource.recording_held?(msg, attachment_err, now + 60_000)
    refute SalixIM.ConversationSource.recording_held?(msg, attachment_err, now + 30 * 60_000)
    refute SalixIM.ConversationSource.recording_held?(msg, :unexpected_error, now + 60_000)
  end
end
