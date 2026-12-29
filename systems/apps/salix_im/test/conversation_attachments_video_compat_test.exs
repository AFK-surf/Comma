defmodule SalixIM.ConversationAttachmentsVideoCompatTest do
  use SystemsClock.Case, async: false

  alias SalixIM.ConversationAttachments
  alias SalixIM.Provider.{Feishu, Lark}

  defmodule FilenameProbeWorkspace do
    @behaviour SalixIM.Ports.AgentWorkspace

    @impl true
    def read_upload(_agent_id, _path, _title), do: {:error, :unused}
    @impl true
    def list(_agent_id, _path), do: {:error, :unused}
    @impl true
    def write(_agent_id, _path, _body), do: {:error, :unused}
    @impl true
    def put_ref(_agent_id, _path, _ref), do: {:error, :unused}
    @impl true
    def file_ref(_agent_id, _path), do: {:error, :unused}
    @impl true
    def read_stream(_agent_id, _path), do: {:error, :unused}

    @impl true
    def read_ref_stream(_agent_id, _ref, filename) do
      if pid = Process.get(:filename_probe_pid) do
        send(pid, {:read_ref_filename, filename})
      end

      {:error, "probe_recorded"}
    end
  end

  test "normalizes transcoded video into sender workspace manifest, syncs file_name/title, and reuses cached ref on retry" do
    original_ref = %{
      "kind" => "blob",
      "uuid" => "orig-uuid-12345678",
      "size" => 128,
      "hash" => "0123456789abcdef0123456789abcdef"
    }

    expected_cache_path =
      "/.conversation-attachments/normalized/0123456789abcdef0123456789abcdef.mp4"

    block = %{
      "type" => "file",
      "path" => "/downloads/reel.webm",
      "file_name" => "reel.webm",
      "title" => "reel.webm",
      "size" => 128,
      "blob_ref" => original_ref
    }

    text_block = %{"type" => "text", "text" => "Here is the video"}
    stored_ref = %{"kind" => "blob", "uuid" => "new-uuid", "size" => 19, "hash" => "new-hash"}

    read_stream = fn "agt1_test", ^original_ref, "reel.webm" ->
      {:ok, ["fake-webm-bytes"], 128, "reel.webm"}
    end

    write_stream = fn "agt1_test", path, stream ->
      assert path == expected_cache_path
      body = Enum.into(stream, <<>>)
      assert body == "transcoded-h264-mp4"
      {:ok, stored_ref}
    end

    ensure_playable = fn {:stream, _stream, 128}, "video/webm", store_fun, opts ->
      assert is_integer(opts[:deadline_ms])

      tmp =
        Path.join(
          System.tmp_dir!(),
          "compat-block-#{SystemsRuntime.Proc.unique_integer([:positive])}.mp4"
        )

      File.write!(tmp, "transcoded-h264-mp4")

      try do
        {:ok, ref} = store_fun.(%{path: tmp, size: 19, mime: "video/mp4"})
        {:ok, {:transcoded, ref}}
      after
        File.rm(tmp)
      end
    end

    assert {:ok, [^text_block, updated]} =
             ConversationAttachments.normalize_video_attachments("agt1_test", [text_block, block],
               file_ref: fn "agt1_test", ^expected_cache_path -> {:error, :not_found} end,
               read_ref_stream: read_stream,
               write_stream: write_stream,
               ensure_playable: ensure_playable
             )

    assert updated["file_name"] == "reel.mp4"
    assert updated["title"] == "reel.mp4"
    assert updated["mime_type"] == "video/mp4"
    assert updated["size"] == 19
    assert updated["blob_ref"] == stored_ref

    # Retry / resend hits sender workspace cache without re-reading or re-transcoding.
    assert {:ok, [reused]} =
             ConversationAttachments.normalize_video_attachments("agt1_test", [block],
               file_ref: fn "agt1_test", ^expected_cache_path -> {:ok, stored_ref} end,
               read_ref_stream: fn _, _, _ -> flunk("cache hit must skip reading source") end,
               write_stream: fn _, _, _ -> flunk("cache hit must skip writing") end,
               ensure_playable: fn _, _, _, _ -> flunk("cache hit must skip transcoding") end
             )

    assert reused == updated
  end

  test "keeps compatible videos, non-video files, and fail-open errors unchanged" do
    ref = %{"kind" => "blob", "uuid" => "u1-12345678", "size" => 64, "hash" => "abcdef0123456789"}

    pdf_block = %{
      "type" => "file",
      "path" => "/doc.pdf",
      "file_name" => "doc.pdf",
      "blob_ref" => ref
    }

    mp4_block = %{
      "type" => "file",
      "path" => "/clip.mp4",
      "file_name" => "clip.mp4",
      "blob_ref" => ref
    }

    miss = fn "agt1_test", _path -> {:error, :not_found} end
    read_stream = fn "agt1_test", ^ref, "clip.mp4" -> {:ok, ["ok"], 64, "clip.mp4"} end

    # Compatible video stays untouched.
    assert {:ok, [^pdf_block, ^mp4_block]} =
             ConversationAttachments.normalize_video_attachments(
               "agt1_test",
               [pdf_block, mp4_block],
               file_ref: miss,
               read_ref_stream: read_stream,
               write_stream: fn _, _, _ -> flunk("must not upload unchanged video") end,
               ensure_playable: fn _, "video/mp4", _, _ -> {:ok, :unchanged} end
             )

    # Transcode failure fails open without blocking delivery.
    assert {:ok, [^mp4_block]} =
             ConversationAttachments.normalize_video_attachments("agt1_test", [mp4_block],
               file_ref: miss,
               read_ref_stream: read_stream,
               write_stream: fn _, _, _ -> flunk("must not upload on error") end,
               ensure_playable: fn _, "video/mp4", _, _ -> {:error, :video_compat_timeout} end
             )

    # Workspace write failure fails open without blocking delivery.
    assert {:ok, [^mp4_block]} =
             ConversationAttachments.normalize_video_attachments("agt1_test", [mp4_block],
               file_ref: miss,
               read_ref_stream: read_stream,
               write_stream: fn _, _, _ -> {:error, :storage_quota_exceeded} end,
               ensure_playable: fn _, "video/mp4", store_fun, _ ->
                 tmp =
                   Path.join(
                     System.tmp_dir!(),
                     "compat-fail-#{SystemsRuntime.Proc.unique_integer([:positive])}.mp4"
                   )

                 File.write!(tmp, "mp4")

                 try do
                   store_fun.(%{path: tmp, size: 3, mime: "video/mp4"})
                 after
                   File.rm(tmp)
                 end
               end
             )
  end

  test "Feishu and Lark outbound file uploads prefer explicit normalized file_name over raw path basename" do
    prev_mod = SystemsRuntime.get_env(:salix_im, :agent_workspace_mod)
    SystemsRuntime.put_env(:salix_im, :agent_workspace_mod, FilenameProbeWorkspace)
    Process.put(:filename_probe_pid, self())

    on_exit(fn ->
      if is_nil(prev_mod),
        do: SystemsRuntime.delete_env(:salix_im, :agent_workspace_mod),
        else: SystemsRuntime.put_env(:salix_im, :agent_workspace_mod, prev_mod)
    end)

    ref = %{"kind" => "blob", "uuid" => "u-mp4", "size" => 19, "hash" => "h-mp4"}

    connect = %{
      "connect_id" => "con_test",
      "provider" => "feishu",
      "status" => "connected",
      "config" => %{}
    }

    assert {:error, "probe_recorded"} =
             Feishu.call("agt1_test", connect, "feishu.send_file", %{
               "receive_id" => "oc_chat",
               "receive_id_type" => "chat_id",
               "path" => "/downloads/reel.webm",
               "file_name" => "reel.mp4",
               "blob_ref" => ref
             })

    assert_received {:read_ref_filename, "reel.mp4"}

    assert {:error, "probe_recorded"} =
             Lark.call("agt1_test", Map.put(connect, "provider", "lark"), "lark.send_message", %{
               "chat_id" => "oc_chat",
               "path" => "/downloads/reel.webm",
               "file_name" => "reel.mp4",
               "blob_ref" => ref
             })

    assert_received {:read_ref_filename, "reel.mp4"}
  end
end
