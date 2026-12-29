defmodule SalixIM.Provider.InternalReadConversationCompactTest do
  use SystemsClock.Case, async: false

  alias SalixAgent.Tools.ImRouter
  alias SalixIM.{ConversationInput, ConversationServer, Conversations, Provider}
  alias SalixStore.{CasRecord, Ids, Keys, Repo}

  @tool "im_api.internal.read_conversation"
  @source_path "/artifacts/compact-fixture.txt"
  @attachment %{"type" => "file", "path" => @source_path, "file_name" => "report.txt"}

  setup do
    start_supervised!(SalixStore.S3.Fake)
    start_supervised!(SalixIM.TestSupport.Fleet.Cleanup)

    for {app, key, value} <- [
          {:salix_store, :s3_backend, SalixStore.S3.Fake},
          {:salix_im, :agent_workspace_mod, SalixIM.TestSupport.AgentWorkspace},
          {:salix_agent, :im_provider_mod, Provider}
        ] do
      previous = SystemsRuntime.get_env(app, key)
      SystemsRuntime.put_env(app, key, value)

      on_exit(fn ->
        if previous == nil,
          do: SystemsRuntime.delete_env(app, key),
          else: SystemsRuntime.put_env(app, key, previous)
      end)
    end

    tenant = SalixAgent.TestSupport.new_tenant_id()
    group = Ids.new_group_id(tenant)

    router =
      SalixAgent.TestSupport.create_control_agent_in_group!(tenant, group, %{"role" => "router"})

    worker =
      SalixAgent.TestSupport.create_control_agent_in_group!(tenant, group, %{"role" => "worker"})

    assert {:ok, _} =
             CasRecord.update(Keys.ctl_group(group), fn record ->
               record
               |> Map.put("router_agent_id", router["agent_id"])
               |> Map.put("task_agent_id", worker["agent_id"])
               |> Map.put("owner_user_id", "fixture-user")
             end)

    %{group: group, router: router["agent_id"], worker: worker["agent_id"]}
  end

  test "tail returns a bounded business projection and false or null use the default wire format",
       ctx do
    chat = conversation!(ctx)
    for text <- ["one", "two", "three"], do: append!(ctx, chat, text)

    assert {:ok, page} = compact_read(ctx.router, chat, %{"tail" => 2})
    assert page["conversation_id"] == chat
    assert page["bounds"] == %{"head_seq" => 1, "tail_seq" => 3}
    assert page["covered"] == %{"first_seq" => 2, "last_seq" => 3}
    assert page["has_older"]
    refute page["has_newer"]
    assert Enum.map(page["messages"], & &1["seq"]) == [2, 3]
    refute Map.has_key?(page, "state")
    refute Map.has_key?(page, "participants")

    assert {:ok, original} = read(ctx.router, chat, %{"tail" => 2})
    assert {:ok, ^original} = read(ctx.router, chat, %{"tail" => 2, "compact" => false})
    assert {:ok, ^original} = read(ctx.router, chat, %{"tail" => 2, "compact" => nil})
    assert %{"participants" => [_ | _], "state" => %{}} = original
    assert [%{"request_fingerprint" => fingerprint} | _] = original["messages"]
    assert is_binary(fingerprint)

    assert [%{"seq" => 2, "content" => [%{"text" => "two"}]} = message | _] = page["messages"]

    for field <-
          ~w(request_identity request_fingerprint idempotency_key client_request_id delivery_filter provider_effect provider_status) do
      refute Map.has_key?(message, field)
    end
  end

  test "zero starts at the retained head, and a stale cursor or hole returns range_gap", ctx do
    chat = conversation!(ctx)
    for seq <- 1..7, do: append!(ctx, chat, "message #{seq}")

    Repo.query!(
      "UPDATE salix_conversations SET message_head_seq = 4 WHERE group_id = $1 AND conversation_id = $2",
      [ctx.group, chat]
    )

    assert {:ok, %{"covered" => %{"first_seq" => 4, "last_seq" => 5}} = start} =
             compact_read(ctx.router, chat, %{"after_seq" => 0, "limit" => 2})

    refute start["has_older"]
    assert start["has_newer"]
    assert {:ok, ^start} = compact_read(ctx.router, chat, %{"after_seq" => 3, "limit" => 2})

    gap = %{"error" => %{"code" => "range_gap", "bounds" => %{"head_seq" => 4, "tail_seq" => 7}}}
    assert {:ok, ^gap} = compact_read(ctx.router, chat, %{"after_seq" => 2})
    assert {:ok, ^gap} = compact_read(ctx.router, chat, %{"after_seq" => 8})

    Repo.query!(
      "DELETE FROM salix_conversation_messages WHERE group_id = $1 AND conversation_id = $2 AND seq = 7",
      [ctx.group, chat]
    )

    assert {:ok, ^gap} = compact_read(ctx.router, chat, %{"after_seq" => 6, "limit" => 1})
    assert {:ok, ^gap} = compact_read(ctx.router, chat, %{"tail" => 1})
  end

  test "tombstones occupy sequence slots in forward and tail pages", ctx do
    chat = conversation!(ctx)
    for seq <- 1..4, do: append!(ctx, chat, "message #{seq}")

    Repo.query!(
      "UPDATE salix_conversation_messages SET tombstone = true WHERE group_id = $1 AND conversation_id = $2 AND seq IN (2, 4)",
      [ctx.group, chat]
    )

    assert {:ok, %{"covered" => %{"first_seq" => 1, "last_seq" => 3}, "messages" => messages}} =
             compact_read(ctx.router, chat, %{"after_seq" => 0, "limit" => 3})

    assert Enum.map(messages, & &1["seq"]) == [1, 3]

    assert {:ok,
            %{
              "covered" => %{"first_seq" => 3, "last_seq" => 4},
              "messages" => [%{"seq" => 3}],
              "has_newer" => false
            }} =
             compact_read(ctx.router, chat, %{"tail" => 2})

    assert {:ok, %{"covered" => %{"first_seq" => 4, "last_seq" => 4}, "messages" => []}} =
             compact_read(ctx.router, chat, %{"after_seq" => 3})
  end

  test "an empty conversation and a cursor at its tail have no covered sequences", ctx do
    chat = conversation!(ctx)

    assert {:ok, %{"bounds" => nil, "covered" => nil, "messages" => [], "has_newer" => false}} =
             compact_read(ctx.router, chat, %{"after_seq" => 0})

    append!(ctx, chat, "one")

    assert {:ok, %{"covered" => nil, "messages" => [], "has_newer" => false, "has_older" => true}} =
             compact_read(ctx.router, chat, %{"after_seq" => 1})
  end

  test "invalid compact arguments and Station reads return inner JSON errors", ctx do
    chat = conversation!(ctx)

    assert {:error, {:bad_request, message}} =
             Conversations.list_group_conversation_message_page(ctx.group, chat,
               before: 1,
               after_seq: 0
             )

    assert message =~ "after_seq"

    for params <- [
          %{},
          %{"tail" => 1, "after_seq" => 0},
          %{"tail" => 1, "message_id" => ""},
          %{"tail" => 201},
          %{"after_seq" => -1},
          %{"after_seq" => 0, "limit" => 0}
        ] do
      assert {:ok, %{"error" => %{"code" => "invalid_arguments", "message" => message}} = error} =
               compact_read(ctx.router, chat, params)

      assert map_size(error) == 1
      assert byte_size(message) > 0
    end

    station_task = "station:#{String.duplicate("ab", 32)}:fixture"

    assert %{"error" => %{"code" => "compact_unsupported"}} ==
             ctx.router
             |> tool_read(station_task, %{"compact" => true, "tail" => 1})
             |> Jason.decode!()
  end

  test "multi-session reads advance over hidden sequences and leave attachments in the sender VFS",
       ctx do
    chat =
      task!(ctx, %{
        "sessions" => [
          %{"slot" => "lead", "label" => "Lead", "role" => "Implement", "primary" => true},
          %{"slot" => "reviewer", "label" => "Reviewer", "role" => "Review"}
        ]
      })

    assert {:ok, %{"participants" => participants}} =
             Conversations.list_group_conversation_participants(ctx.group, chat)

    lead = Enum.find(participants, &SalixIM.TaskSessionSlots.primary_worker?/1)
    reviewer = Enum.find(participants, &SalixIM.TaskSessionSlots.secondary_worker?/1)
    reviewer_session = get_in(reviewer, ["payload", "session_id"])
    assert is_binary(reviewer_session)

    assert {:ok, _} = SalixIM.Ports.AgentWorkspace.write(ctx.router, @source_path, "fixture file")

    assert {:ok, [attachment]} =
             SalixIM.ConversationAttachments.bind_sender_files(ctx.router, [@attachment])

    private =
      append!(ctx, chat, [attachment, %{"type" => "text", "text" => "private fixture"}], %{
        "mentions" => %{"participant_ids" => [lead["participant_id"]]}
      })

    public = append!(ctx, chat, [attachment, %{"type" => "text", "text" => "public fixture"}])
    private_seq = private["seq"]
    public_seq = public["seq"]
    public_id = public["message_id"]

    # This fixture simulates a record written before the multi_session flag.
    %{rows: [[metadata]]} =
      Repo.query!(
        "SELECT metadata FROM salix_conversations WHERE group_id = $1 AND conversation_id = $2",
        [ctx.group, chat]
      )

    legacy_metadata =
      metadata
      |> :erlang.binary_to_term()
      |> Map.delete("multi_session")
      |> :erlang.term_to_binary()

    Repo.query!(
      "UPDATE salix_conversations SET metadata = $3 WHERE group_id = $1 AND conversation_id = $2",
      [ctx.group, chat, legacy_metadata]
    )

    assert {:ok,
            %{
              "messages" => [],
              "covered" => %{"first_seq" => ^private_seq, "last_seq" => ^private_seq},
              "has_newer" => true
            }} =
             compact_read(
               ctx.worker,
               chat,
               %{"after_seq" => private_seq - 1, "limit" => 1},
               reviewer_session
             )

    assert {:ok,
            %{
              "messages" => [
                %{
                  "message_id" => ^public_id,
                  "content" => [%{"type" => "file", "file_name" => "report.txt"} = file | _]
                }
              ],
              "covered" => %{"last_seq" => ^public_seq}
            }} =
             compact_read(ctx.worker, chat, %{"after_seq" => private_seq}, reviewer_session)

    refute Map.has_key?(file, "path")
    refute Map.has_key?(file, "blob_ref")
    refute Map.has_key?(file, "file_ref")

    assert {:ok, []} =
             SalixIM.Ports.AgentWorkspace.entries(ctx.worker, "/.conversation-attachments")

    assert {:error, "session is not an active worker in this multi-session task"} =
             compact_read(ctx.worker, chat, %{"tail" => 2})
  end

  test "closed collaborations keep compact reads private to their Worker", ctx do
    chat = task!(ctx)

    # Simulate the authority flag on the stored record without an external Group.
    %{rows: [[metadata]]} =
      Repo.query!(
        "SELECT metadata FROM salix_conversations WHERE group_id = $1 AND conversation_id = $2",
        [ctx.group, chat]
      )

    metadata =
      metadata
      |> :erlang.binary_to_term()
      |> Map.update(
        "metadata",
        %{"collaboration" => %{"kind" => "fixture"}},
        &Map.put(&1, "collaboration", %{"kind" => "fixture"})
      )
      |> :erlang.term_to_binary()

    Repo.query!(
      "UPDATE salix_conversations SET metadata = $3 WHERE group_id = $1 AND conversation_id = $2",
      [ctx.group, chat, metadata]
    )

    assert {:error, error} = compact_read(ctx.router, chat, %{"tail" => 1})
    assert error =~ "private to the people in it and its own Worker"
  end

  test "Guest encoding stops before a full page and resumes without skips", ctx do
    chat = conversation!(ctx)
    text = String.duplicate("中文\"\\\n", 250)
    for _ <- 1..8, do: append!(ctx, chat, text)

    page = tool_read(ctx.router, chat, %{"compact" => true, "after_seq" => 0}) |> guest_page!()
    last = page["covered"]["last_seq"]
    assert last in 1..7
    assert page["has_newer"]
    assert Enum.map(page["messages"], & &1["seq"]) == Enum.to_list(1..last)

    next = tool_read(ctx.router, chat, %{"compact" => true, "after_seq" => last}) |> guest_page!()
    assert next["covered"]["first_seq"] == last + 1

    tail = tool_read(ctx.router, chat, %{"compact" => true, "tail" => 8}) |> guest_page!()
    assert %{"first_seq" => first_kept, "last_seq" => 8} = tail["covered"]
    assert first_kept in 2..8
    assert tail["has_older"]
    refute tail["has_newer"]
    assert Enum.map(tail["messages"], & &1["seq"]) == Enum.to_list(first_kept..8)
  end

  test "a 40 KiB message returns a detail locator without advancing over its body", ctx do
    chat = conversation!(ctx)
    append!(ctx, chat, "small")
    large = append!(ctx, chat, String.duplicate("x", 40 * 1024))
    append!(ctx, chat, "after")

    large_id = large["message_id"]
    page = tool_read(ctx.router, chat, %{"compact" => true, "after_seq" => 0}) |> guest_page!()
    assert page["covered"] == %{"first_seq" => 1, "last_seq" => 1}
    assert page["has_newer"]

    assert [_, %{"seq" => 2, "message_id" => ^large_id, "detail_required" => true}] =
             page["messages"]

    next = tool_read(ctx.router, chat, %{"compact" => true, "after_seq" => 1}) |> guest_page!()
    assert next["covered"] == nil
    assert next["has_newer"]

    assert [%{"seq" => 2, "message_id" => ^large_id, "detail_required" => true}] =
             next["messages"]

    tail = tool_read(ctx.router, chat, %{"compact" => true, "tail" => 3}) |> guest_page!()
    assert tail["covered"] == %{"first_seq" => 3, "last_seq" => 3}
    assert tail["has_older"]
    refute tail["has_newer"]

    assert [%{"seq" => 2, "message_id" => ^large_id, "detail_required" => true}, %{"seq" => 3}] =
             tail["messages"]

    newest = append!(ctx, chat, String.duplicate("z", 40 * 1024))
    newest_id = newest["message_id"]
    tail = tool_read(ctx.router, chat, %{"compact" => true, "tail" => 4}) |> guest_page!()
    assert tail["covered"] == nil
    assert tail["has_older"]
    refute tail["has_newer"]

    assert [%{"seq" => 4, "message_id" => ^newest_id, "detail_required" => true}] =
             tail["messages"]

    assert {:ok,
            %{"messages" => [%{"message_id" => ^large_id, "content" => [%{"text" => full}]}]}} =
             read(ctx.router, chat, %{"message_id" => large_id})

    assert byte_size(full) == 40 * 1024
  end

  test "user_chat hides voice provider-input deliveries, preserves non-voice router context, and strips agent_input",
       ctx do
    chat = conversation!(ctx)

    assert {:ok, %{"participants" => [router_part | _]}} =
             Conversations.list_group_conversation_participants(ctx.group, chat)

    first = append!(ctx, chat, "visible first")

    assert {:ok, hidden} =
             ConversationServer.append_provider_input(
               ctx.group,
               chat,
               router_part["participant_id"],
               "im_provider:voice:call-1",
               %{
                 content:
                   String.duplicate("<system-reminder>private voice prompt</system-reminder>", 40),
                 trusted_origin: %{
                   "provider" => "voice",
                   "source_actor_type" => "system"
                 }
               },
               %{"provider" => "voice"}
             )

    assert {:ok, router_notice} =
             ConversationServer.append_provider_input(
               ctx.group,
               chat,
               router_part["participant_id"],
               "model-task:1",
               %{content: "Task context update", role: "user", no_wake: true},
               %{"provider" => "comma", "event_type" => "model_task"}
             )

    last = append!(ctx, chat, "visible latest")

    expected_ids = [first["message_id"], router_notice["message_id"], last["message_id"]]

    assert {:ok, page} = read(ctx.router, chat, %{"tail" => 10})
    assert Enum.map(page["messages"], & &1["message_id"]) == expected_ids
    assert page["hidden_message_count"] == 1
    assert Enum.all?(page["messages"], &(not Map.has_key?(&1, "agent_input")))
    refute Map.has_key?(page, "messages_truncated")

    assert {:ok, compact} = compact_read(ctx.router, chat, %{"tail" => 10})
    assert Enum.map(compact["messages"], & &1["message_id"]) == expected_ids

    assert {:ok, %{"messages" => [explicit]}} =
             read(ctx.router, chat, %{"message_id" => hidden["message_id"]})

    assert explicit["message_id"] == hidden["message_id"]
    refute Map.has_key?(explicit, "agent_input")
  end

  test "default tail read drops oldest messages first within double-encoded notification budget",
       ctx do
    chat = conversation!(ctx)
    chunk = String.duplicate(~s("quoted"\nline ), 35)

    msgs =
      for idx <- 1..25 do
        append!(ctx, chat, "msg-#{idx}-" <> chunk)
      end

    newest = List.last(msgs)

    assert {:ok, page} = read(ctx.router, chat, %{"tail" => 25})
    assert page["messages_truncated"] == true
    assert length(page["messages"]) < 25
    assert List.last(page["messages"])["message_id"] == newest["message_id"]

    envelope = %{"tool" => @tool, "error" => false, "content" => Jason.encode!(page)}

    assert %{"result" => _} =
             SalixAgent.AsyncToolResults.notification_result_payload(envelope)
  end

  defp conversation!(ctx) do
    assert {:ok, conversation} =
             ConversationInput.create_group_conversation(ctx.group, %{
               "kind" => "user_chat",
               "title" => "Compact paging",
               "participants" => [
                 %{"actor_type" => "agent", "agent_id" => ctx.router, "role_label" => "router"}
               ]
             })

    conversation["conversation_id"]
  end

  defp task!(ctx, attrs \\ %{}) do
    assert {:ok, task} =
             SalixCluster.TaskSchedules.create_task_conversation(
               ctx.group,
               ctx.router,
               ctx.worker,
               Map.merge(%{"title" => "Compact task", "content" => "Check the fixture."}, attrs)
             )

    task["conversation_id"]
  end

  test "internal.read_conversation validates and reads both without query and with query", ctx do
    chat = conversation!(ctx)
    append!(ctx, chat, "hello from internal chat")

    dispatch_ctx =
      %{
        agent_id: ctx.router,
        group_id: ctx.group,
        role: "router",
        runtime_kind: :internal,
        visible_reply_guard: :clean,
        visible_reply_phase: :clean
      }
      |> SalixAgent.TestSupport.with_plugin_projection()

    dispatch_ctx =
      Map.put(
        dispatch_ctx,
        :tool_disclosure,
        SalixAgent.ToolDisclosure.materialize("router", :internal, dispatch_ctx)
      )

    for args <- [
          %{"conversation_id" => chat},
          %{"connect_id" => "internal", "conversation_id" => chat, "query" => "legacy caller"}
        ] do
      assert [%{error: false, content: content}] =
               SalixAgent.SessionToolDispatch.execute(
                 [%{id: "read-1", name: @tool, args: args}],
                 dispatch_ctx
               )

      body = Jason.decode!(content)
      assert body["conversation_id"] == chat

      assert Enum.any?(body["messages"], fn msg ->
               msg["content"] == [%{"text" => "hello from internal chat", "type" => "text"}]
             end)
    end
  end

  test "materializing a long video attachment from Router to Worker preserves its .mov extension and lets Worker read keyframes",
       ctx do
    long_name = String.duplicate("a", 130) <> ".mov"
    source_path = "/imessage/attachments/" <> long_name

    ffmpeg_available? =
      not is_nil(System.find_executable("ffmpeg")) and
        not is_nil(System.find_executable("ffprobe"))

    video_bytes =
      if ffmpeg_available? do
        dir =
          Path.join(
            System.tmp_dir!(),
            "router-worker-mov-#{Base.url_encode64(SystemsRuntime.Proc.random_bytes(12), padding: false)}"
          )

        File.mkdir_p!(dir)
        on_exit(fn -> File.rm_rf(dir) end)
        mov_path = Path.join(dir, "handoff.mov")

        {_, 0} =
          System.cmd(
            "ffmpeg",
            [
              "-y",
              "-loglevel",
              "error",
              "-f",
              "lavfi",
              "-i",
              "testsrc=duration=4:size=160x120:rate=5",
              "-c:v",
              "mpeg4",
              "-an",
              "-f",
              "mov",
              mov_path
            ],
            stderr_to_stdout: true
          )

        File.read!(mov_path)
      else
        "mov-bytes"
      end

    assert {:ok, _} = SalixIM.Ports.AgentWorkspace.write(ctx.router, source_path, video_bytes)

    assert {:ok, [bound]} =
             SalixIM.ConversationAttachments.bind_sender_files(ctx.router, [
               %{"type" => "file", "path" => source_path, "file_name" => long_name}
             ])

    assert {:ok, [materialized]} =
             SalixIM.ConversationAttachments.materialize_messages(ctx.worker, [
               %{
                 "actor_type" => "agent",
                 "agent_id" => ctx.router,
                 "message_id" => "msg-long-video",
                 "content" => [bound]
               }
             ])

    assert [%{"path" => worker_path}] = materialized["content"]
    assert String.ends_with?(worker_path, ".mov")
    assert SalixMedia.VideoInput.video_path?(worker_path)

    if ffmpeg_available? do
      worker_ctx =
        %{
          agent_id: ctx.worker,
          group_id: ctx.group,
          role: "worker",
          runtime_kind: :internal,
          model_supports_images: true
        }
        |> SalixAgent.TestSupport.with_plugin_projection()

      worker_ctx =
        Map.put(
          worker_ctx,
          :tool_disclosure,
          SalixAgent.ToolDisclosure.materialize("worker", :internal, worker_ctx)
        )

      [read_result] =
        SalixAgent.Tools.execute(
          [%{id: "worker-read-vid", name: "fs.read_file", args: %{"path" => worker_path}}],
          worker_ctx
        )

      assert read_result.error == false

      assert [
               %{
                 "type" => "image",
                 "file_ref" => %{"environment_id" => "vfs", "path" => ^worker_path},
                 "mime_type" => "video/quicktime"
               }
               | _
             ] = Jason.decode!(read_result.content)

      tool_msg = %{
        role: "tool",
        tool_name: "fs.read_file",
        tool_call_id: "worker-read-vid",
        content: read_result.content
      }

      assert [inlined] = SalixAgent.ImageRefs.inline([tool_msg], worker_ctx)
      assert inlined.native_content_trusted == true

      images =
        inlined.content
        |> Jason.decode!()
        |> Enum.filter(&(&1["type"] == "image_url"))

      assert length(images) == 4

      assert Enum.all?(
               images,
               &String.starts_with?(&1["image_url"]["url"], "data:image/jpeg;base64,")
             )
    end
  end

  defp append!(ctx, conversation, content, attrs \\ %{}) do
    assert {:ok, message} =
             ConversationServer.append_group_conversation_message(
               ctx.group,
               conversation,
               Map.merge(
                 %{"actor_type" => "agent", "agent_id" => ctx.router, "content" => content},
                 attrs
               )
             )

    message
  end

  defp compact_read(agent, conversation, params, session \\ nil),
    do: read(agent, conversation, Map.put(params, "compact", true), session)

  defp read(agent, conversation, params, session \\ nil) do
    Provider.call_api(agent, "internal", "internal.read_conversation", %{
      "connect_id" => "internal",
      "tool_context" => %{"session_id" => session},
      "params" => Map.put(params, "conversation_id", conversation)
    })
  end

  defp tool_read(agent, conversation, params) do
    args =
      Map.merge(
        %{
          "connect_id" => "internal",
          "query" => "Read fixture.",
          "conversation_id" => conversation
        },
        params
      )

    ImRouter.call_dynamic_operation(@tool, args, %{agent_id: agent, role: "router"})
  end

  defp guest_page!(content) do
    page = Jason.decode!(content)
    loop_envelope = Jason.encode!(%{"tool" => @tool, "error" => false, "content" => content})
    script_envelope = Jason.encode!(%{"ok" => true, "value" => page})
    assert byte_size(loop_envelope) <= 16_384
    assert byte_size(script_envelope) <= 16_128
    page
  end
end
