defmodule SalixAgent.ToolsMediaTest do
  @moduledoc """
  Media generation tools (`SalixAgent.Tools.Media`, willow's image.generate /
  video.generate): against a mock Bandit media provider (same canned response
  shapes as `SalixMedia.MockMedia`), a base64 image payload is decoded and
  written into the VFS via a `vfs_write` event (applied + read back), a
  url-only response returns plain text with no events, and provider failures
  raise willow's error texts. Direct tool-fun unit tests with the Fake S3
  backend.
  """
  use SystemsClock.Case, async: false

  alias SalixAgent.{AgentWorkspace, Tools}
  alias SalixAgent.Tools.Media

  defmodule MockAudioTranscriber do
    @behaviour SalixAgent.AudioTranscriber

    @impl true
    def transcribe(agent_id, path) do
      owner = SystemsRuntime.fetch_env!(:salix_agent, :tools_media_test_pid)
      SystemsRuntime.Proc.send(owner, {:audio_transcribe, agent_id, path})
      transcribe_result(path)
    end

    @impl true
    def transcribe(agent_id, path, opts) do
      owner = SystemsRuntime.fetch_env!(:salix_agent, :tools_media_test_pid)
      public_opts = Keyword.delete(opts, :media_billing_context)

      if public_opts != [],
        do: SystemsRuntime.Proc.send(owner, {:audio_transcribe_opts, public_opts})

      case transcribe(agent_id, path) do
        {:ok, result} -> {:ok, Map.put(result, :media_job, :exempt)}
        error -> error
      end
    end

    defp transcribe_result("/uploads/silence.mp4"), do: {:error, :asr_empty_transcript}
    defp transcribe_result("/uploads/long.m4a"), do: {:error, {:asr_audio_too_long, 300, 120}}
    defp transcribe_result("/uploads/huge.wav"), do: {:error, :asr_audio_too_large}
    defp transcribe_result("/uploads/slow.m4a"), do: {:error, :asr_batch_timeout}

    defp transcribe_result("/uploads/looping.m4a"),
      do:
        {:error,
         {:asr_chunk_failed, 3,
          {:asr_part_failed, 1, {:asr_http, 503, "provider text the log leaves out"}}}}

    defp transcribe_result(_path) do
      {:ok,
       %{
         transcript: "[00:00:01] Speaker: complete",
         duration_seconds: 7,
         chunks: [
           %{index: 0, offset_seconds: 0, transcript: "[00:00:01] Speaker: complete"}
         ]
       }}
    end
  end

  defmodule LegacyAudioTranscriber do
    def transcribe(_agent_id, _path), do: raise("paid audio invoked the two-argument adapter")
  end

  defmodule BillingAwareAudioTranscriber do
    def transcribe(_agent_id, _path), do: raise("paid audio invoked the two-argument adapter")

    def transcribe(agent_id, path, opts) do
      owner = SystemsRuntime.fetch_env!(:salix_agent, :tools_media_test_pid)
      SystemsRuntime.Proc.send(owner, {:paid_audio, agent_id, path, opts[:media_billing_context]})
      {:ok, %{transcript: "words", duration_seconds: 1, chunks: []}}
    end
  end

  defmodule MockResolver do
    @behaviour SalixAgent.MediaResolver

    def set(config), do: SystemsRuntime.PersistentTerm.put({__MODULE__, :config}, config)

    @impl true
    def resolve(_agent_id),
      do: {:ok, SystemsRuntime.PersistentTerm.get({__MODULE__, :config}, nil)}
  end

  defmodule MediaPolicy do
    @behaviour SalixAgent.HostedModelPolicy

    @impl true
    def policy("media-test-account") do
      {:ok, %{"mode" => "allowlist", "models" => ["gpt-6.1-terra"], "families" => []}}
    end

    def get(_group_id, _tenant_id) do
      {:ok, %{"billing_owner" => %{"billing_account_id" => "media-test-account"}}}
    end
  end

  defmodule MockMedia do
    @moduledoc """
    Tiny Plug impersonating the media provider API — same canned response
    shapes as `SalixMedia.MockMedia`, plus an optional status code so 4xx
    provider errors can be exercised. Canned `{status, body}` is keyed by
    request path; the last decoded request is recorded for shape assertions.
    """
    import Plug.Conn

    use Agent

    def start_link(_ \\ []),
      do:
        Agent.start_link(fn -> %{responses: %{}, last_request: nil, last_path: nil} end,
          name: __MODULE__
        )

    def set(path, resp, status \\ 200),
      do: Agent.update(__MODULE__, fn s -> put_in(s, [:responses, path], {status, resp}) end)

    def last_request, do: Agent.get(__MODULE__, & &1.last_request)
    def last_path, do: Agent.get(__MODULE__, & &1.last_path)

    def init(opts), do: opts

    def call(conn, _opts) do
      {:ok, raw, conn} = read_body(conn)
      req = Jason.decode!(raw)
      path = conn.request_path

      Agent.update(__MODULE__, fn s -> %{s | last_request: req, last_path: path} end)
      {status, resp} = Agent.get(__MODULE__, fn s -> s.responses[path] || {200, %{}} end)

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(status, Jason.encode!(resp))
    end
  end

  setup do
    prev_backend = SystemsRuntime.get_env(:salix_store, :s3_backend)
    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
    start_supervised!(SalixStore.S3.Fake)
    start_supervised!(MockMedia)

    # Retry on port collisions (randomized ports can collide across suites).
    port =
      Enum.find_value(1..10, fn _ ->
        p = 40000 + :erlang.phash2(SystemsRuntime.Proc.make_ref(), 20000)

        case start_supervised(
               {Bandit, plug: MockMedia, port: p, thousand_island_options: [num_acceptors: 2]},
               id: {:bandit, p}
             ) do
          {:ok, _pid} -> p
          {:error, _} -> nil
        end
      end)

    prev_url = SystemsRuntime.get_env(:salix_media, :base_url)
    prev_key = SystemsRuntime.get_env(:salix_media, :api_key)
    prev_resolver = SystemsRuntime.get_env(:salix_agent, :media_resolver)
    prev_audio_transcriber = SystemsRuntime.get_env(:salix_agent, :audio_transcriber_mod)
    prev_test_pid = SystemsRuntime.get_env(:salix_agent, :tools_media_test_pid)
    SystemsRuntime.put_env(:salix_media, :base_url, "http://127.0.0.1:#{port}")
    SystemsRuntime.put_env(:salix_media, :api_key, "test-key")
    SystemsRuntime.put_env(:salix_agent, :media_resolver, MockResolver)
    SystemsRuntime.put_env(:salix_agent, :audio_transcriber_mod, MockAudioTranscriber)
    SystemsRuntime.put_env(:salix_agent, :tools_media_test_pid, SystemsRuntime.Proc.self())

    MockResolver.set(%{
      "image_config" => %{
        "provider" => "openai",
        "credential_scope" => "tenant",
        "model" => "mock-image",
        "provider_config" => %{
          "base_url" => "http://127.0.0.1:#{port}/v1",
          "api_key" => "test-key"
        }
      },
      "video_config" => %{
        "provider" => "legacy",
        "credential_scope" => "tenant",
        "model" => "mock-video",
        "provider_config" => %{"base_url" => "http://127.0.0.1:#{port}", "api_key" => "test-key"}
      }
    })

    on_exit(fn ->
      SystemsRuntime.put_env(:salix_store, :s3_backend, prev_backend)
      SystemsRuntime.put_env(:salix_media, :base_url, prev_url)
      SystemsRuntime.put_env(:salix_media, :api_key, prev_key)
      restore_env(:media_resolver, prev_resolver)
      restore_env(:audio_transcriber_mod, prev_audio_transcriber)
      restore_env(:tools_media_test_pid, prev_test_pid)
      SystemsRuntime.PersistentTerm.erase({MockResolver, :config})
    end)

    agent = SalixAgent.TestSupport.new_agent_id()
    {:ok, agent: agent, ctx: %{agent_id: agent}, port: port}
  end

  describe "image.generate" do
    test "decodes a b64 payload, writes it to the VFS, and round-trips", %{agent: agent, ctx: ctx} do
      bytes = "fake-png-bytes-#{SystemsRuntime.Proc.unique_integer([:positive])}"

      MockMedia.set("/v1/images/generations", %{"data" => [%{"b64_json" => Base.encode64(bytes)}]})

      assert {content, [event]} =
               Media.generate_image(%{"prompt" => "a red fox", "path" => "/images/fox.png"}, ctx)

      assert content =~ "[Generated image: /images/fox.png, #{byte_size(bytes)} bytes"
      assert content =~ "Generation prompt: a red fox"
      assert %{"type" => "vfs_write", "path" => "/images/fox.png"} = event

      # Commit the workspace event and read the body back through AgentWorkspace.
      commit_workspace!(agent, "image-fox", [event])
      assert {:ok, ^bytes} = AgentWorkspace.read(agent, "/images/fox.png")

      # The prompt is forwarded to the provider unchanged.
      assert MockMedia.last_path() == "/v1/images/generations"
      assert MockMedia.last_request()["prompt"] == "a red fox"
    end

    test "a url-only response returns the URL as text with no events", %{ctx: ctx} do
      MockMedia.set("/v1/images/generations", %{"data" => [%{"url" => "https://cdn/img-1.png"}]})

      assert "[Generated image available at: https://cdn/img-1.png]" =
               Media.generate_image(%{"prompt" => "a red fox"}, ctx)
    end

    test "defs set extended auto_wait_seconds for image and video generation" do
      waits =
        Map.new(Media.defs(), fn
          {name, _desc, _fun, wait} -> {name, wait}
          {name, _desc, _fun, wait, _opts} -> {name, wait}
        end)

      assert waits["image.generate"] == 60
      assert waits["video.generate"] == 120
    end

    test "maps 400 errors to closed local messages without echoing upstream text and keeps 401/quota masked",
         %{ctx: ctx} do
      MockMedia.set(
        "/v1/images/generations",
        %{
          "error" => %{
            "code" => "invalid_value",
            "param" => "size",
            "message" => "Invalid size 512x512 for sk-proj-secret123456"
          }
        },
        400
      )

      err =
        assert_raise RuntimeError, fn ->
          Media.generate_image(%{"prompt" => "a red fox"}, ctx)
        end

      assert err.message =~ "invalid image dimensions or aspect ratio (HTTP 400)"
      refute err.message =~ "sk-proj-secret123456"
      refute err.message =~ "512x512"

      MockMedia.set(
        "/v1/images/generations",
        %{
          "error" => %{
            "code" => "insufficient_quota",
            "message" => "Account org-secret exceeded billing limit"
          }
        },
        400
      )

      err_quota =
        assert_raise RuntimeError, fn ->
          Media.generate_image(%{"prompt" => "a red fox"}, ctx)
        end

      assert err_quota.message == "image generation failed"

      MockMedia.set(
        "/v1/images/generations",
        %{"error" => %{"message" => "Incorrect API key provided: sk-proj-secret123456"}},
        401
      )

      err401 =
        assert_raise RuntimeError, fn ->
          Media.generate_image(%{"prompt" => "a red fox"}, ctx)
        end

      assert err401.message == "image generation failed"
    end
  end

  test "platform media requires allowance membership and tenant credentials pass through",
       %{ctx: ctx, port: port} do
    for key <- [:hosted_model_policy_mod, :group_context_mod] do
      previous = SystemsRuntime.get_env(:salix_agent, key)
      on_exit(fn -> restore_env(key, previous) end)
      SystemsRuntime.put_env(:salix_agent, key, MediaPolicy)
    end

    config = %{
      "provider" => "openai",
      "model" => "gpt-6.1-terra",
      "provider_config" => %{"base_url" => "http://127.0.0.1:#{port}/v1", "api_key" => "test-key"}
    }

    args = %{"prompt" => "a red fox"}
    denied = Map.put(config, "model", "gpt-image-2")
    MockResolver.set(%{"image_config" => denied, "video_config" => denied})

    assert_raise RuntimeError, ~r/image generation is not included/, fn ->
      Media.generate_image(args, ctx)
    end

    assert_raise RuntimeError, ~r/video generation is not included/, fn ->
      Media.generate_video(args, ctx)
    end

    assert MockMedia.last_path() == nil

    MockMedia.set("/v1/images/generations", %{
      "data" => [%{"url" => "https://example.test/fox.png"}]
    })

    MockResolver.set(%{"image_config" => config})

    assert_raise RuntimeError, ~r/platform image billing is unavailable/, fn ->
      Media.generate_image(args, ctx)
    end

    assert MockMedia.last_path() == nil

    MockResolver.set(%{"image_config" => Map.put(denied, "credential_scope", "tenant")})

    assert Media.generate_image(args, ctx) ==
             "[Generated image available at: https://example.test/fox.png]"

    assert MockMedia.last_request()["model"] == "gpt-image-2"
  end

  defp restore_env(key, nil), do: SystemsRuntime.delete_env(:salix_agent, key)
  defp restore_env(key, value), do: SystemsRuntime.put_env(:salix_agent, key, value)

  defp commit_workspace!(agent, operation_id, events) do
    assert {:ok, _} =
             AgentWorkspace.seed_operation(agent, "media-test:" <> operation_id, %{}, events)

    :ok
  end

  describe "video.generate" do
    test "does not call a platform provider when billing is unavailable", %{ctx: ctx} do
      {:ok, config} = MockResolver.resolve(ctx.agent_id)
      MockResolver.set(update_in(config, ["video_config"], &Map.delete(&1, "credential_scope")))

      assert_raise RuntimeError, ~r/platform video billing is unavailable/, fn ->
        Media.generate_video(%{"prompt" => "waves at dusk"}, ctx)
      end

      assert MockMedia.last_path() == nil
    end
  end

  describe "audio.transcribe" do
    test "requires the billing-aware adapter and rejects success with no billing result", %{
      agent: agent,
      ctx: ctx
    } do
      path = "/uploads/interview.m4a"
      SystemsRuntime.put_env(:salix_agent, :audio_transcriber_mod, LegacyAudioTranscriber)

      assert {:error, {:asr_billing, :unsupported_transcriber}} =
               SalixAgent.AudioTranscriber.transcribe(agent, path, media_billing_context: ctx)

      SystemsRuntime.put_env(:salix_agent, :audio_transcriber_mod, BillingAwareAudioTranscriber)

      assert_raise RuntimeError, ~r/did not return a billing result/, fn ->
        Media.transcribe_audio(%{"path" => path, "output_path" => "/transcript.txt"}, ctx)
      end

      assert_received {:paid_audio, ^agent, ^path, ^ctx}
      assert {:error, :not_found} = AgentWorkspace.read(agent, "/transcript.txt")
    end

    test "uses the current agent scope and writes the complete transcript to VFS", %{
      agent: agent,
      ctx: ctx
    } do
      assert {content, [event]} =
               Media.transcribe_audio(%{"path" => "/uploads/interview.m4a"}, ctx)

      assert_received {:audio_transcribe, ^agent, "/uploads/interview.m4a"}
      assert %{"type" => "vfs_write", "path" => transcript_path} = event
      assert transcript_path =~ ~r{^/artifacts/transcripts/audio-transcript-\d+\.txt$}

      assert %{
               "source_path" => "/uploads/interview.m4a",
               "transcript_path" => ^transcript_path,
               "duration_seconds" => 7,
               "chunk_count" => 1
             } = Jason.decode!(content)

      commit_workspace!(agent, "audio-transcript", [event])

      assert {:ok, "[00:00:01] Speaker: complete"} =
               AgentWorkspace.read(agent, transcript_path)
    end

    test "reads a Drive recording in place and writes the transcript to the workspace", %{
      agent: agent,
      ctx: ctx
    } do
      assert {content, [%{"type" => "vfs_write"}]} =
               Media.transcribe_audio(%{"path" => "/drive/Meetings/customer.m4a"}, ctx)

      assert_received {:audio_transcribe, ^agent, "/drive/Meetings/customer.m4a"}
      assert %{"source_path" => "/drive/Meetings/customer.m4a"} = Jason.decode!(content)

      assert_raise RuntimeError, "path must be a normal visible file path", fn ->
        Media.transcribe_audio(
          %{"path" => "/uploads/interview.m4a", "output_path" => "/drive/t.txt"},
          ctx
        )
      end
    end

    test "asks with the calling agent's Group so the team's glossary spells the names", %{
      agent: agent,
      ctx: ctx
    } do
      ctx = Map.merge(ctx, %{group_id: "group-1", tenant_id: "tenant-1"})

      assert {_content, [_event]} =
               Media.transcribe_audio(%{"path" => "/uploads/interview.m4a"}, ctx)

      assert_received {:audio_transcribe_opts, [glossary_of: {"group-1", "tenant-1"}]}
      assert_received {:audio_transcribe, ^agent, "/uploads/interview.m4a"}
    end

    test "passes the requester's locale on, for the script of spoken Chinese", %{ctx: ctx} do
      assert {_content, [_event]} =
               Media.transcribe_audio(
                 %{"path" => "/uploads/interview.m4a", "locale" => "zh-TW"},
                 ctx
               )

      assert_received {:audio_transcribe_opts, [locale: "zh-TW"]}
    end

    test "reports a file without speech as such instead of a failure", %{
      agent: agent,
      ctx: ctx
    } do
      assert {content, []} = Media.transcribe_audio(%{"path" => "/uploads/silence.mp4"}, ctx)

      assert_received {:audio_transcribe, ^agent, "/uploads/silence.mp4"}

      assert %{"source_path" => "/uploads/silence.mp4", "speech_detected" => false} ==
               Jason.decode!(content)
    end

    test "logs which chunk failed and why, while the agent sees one sentence", %{ctx: ctx} do
      owner = SystemsRuntime.Proc.self()
      id = {__MODULE__, SystemsRuntime.Proc.make_ref()}

      :ok =
        SystemsRuntime.Telemetry.attach(
          id,
          [:salix, :asr, :failure],
          fn _event, _measurements, metadata, _ ->
            if SystemsRuntime.Proc.self() == owner,
              do: SystemsRuntime.Proc.send(owner, {:asr_failed, metadata})
          end,
          nil
        )

      on_exit(fn -> SystemsRuntime.Telemetry.detach(id) end)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert_raise RuntimeError, "audio transcription failed", fn ->
            Media.transcribe_audio(%{"path" => "/uploads/looping.m4a"}, ctx)
          end
        end)

      assert log =~ "asr_chunk_failed index=3 cause=part_1_asr_http_503"
      refute log =~ "provider text"
      refute log =~ "looping.m4a"
      assert_received {:asr_failed, %{operation: "audio_transcribe", reason: "provider_5xx"}}
    end

    test "caps Router direct transcription to short audio and directs long audio to a Worker Task",
         %{ctx: ctx} do
      owner = SystemsRuntime.Proc.self()
      id = {__MODULE__, SystemsRuntime.Proc.make_ref()}

      :ok =
        SystemsRuntime.Telemetry.attach(
          id,
          [:salix, :asr, :failure],
          fn _event, _measurements, metadata, _ ->
            if SystemsRuntime.Proc.self() == owner,
              do: SystemsRuntime.Proc.send(owner, {:asr_failed, metadata})
          end,
          nil
        )

      on_exit(fn -> SystemsRuntime.Telemetry.detach(id) end)

      router_ctx = Map.put(ctx, :role, "router")
      worker_ctx = Map.put(ctx, :role, "worker")

      guest_router_ctx =
        Map.merge(ctx, %{role: "router", tool_disclosure: %{"guest_policy" => "restricted"}})

      assert Tools.tool_timeout_ms("audio.transcribe", %{}, router_ctx) ==
               Media.router_audio_dispatch_timeout_ms()

      assert Tools.tool_timeout_ms("audio.transcribe", %{}, worker_ctx) == 615_000
      assert Tools.tool_timeout_ms("audio.transcribe", %{}, guest_router_ctx) == 615_000

      assert {_content, [_event]} =
               Media.transcribe_audio(%{"path" => "/uploads/short.ogg"}, router_ctx)

      assert_received {:audio_transcribe_opts, router_opts}
      assert router_opts[:max_duration_seconds] == 120
      assert router_opts[:max_audio_bytes] == 25 * 1024 * 1024
      assert router_opts[:batch_timeout_ms] == 45_000

      # A guest trial Router has no Workers and keeps the uncapped path.
      assert {_content, [_event]} =
               Media.transcribe_audio(%{"path" => "/uploads/short.ogg"}, guest_router_ctx)

      refute_received {:audio_transcribe_opts, _}

      # Intentional Router short-audio guardrails guide delegation without
      # firing ASR-failure telemetry.
      assert_raise RuntimeError, ~r/im_api\.internal\.task\.create.*salix/s, fn ->
        Media.transcribe_audio(%{"path" => "/uploads/long.m4a"}, router_ctx)
      end

      refute_received {:asr_failed, _}

      assert_raise RuntimeError, ~r/im_api\.internal\.task\.create.*salix/s, fn ->
        Media.transcribe_audio(%{"path" => "/uploads/huge.wav"}, router_ctx)
      end

      refute_received {:asr_failed, _}

      # Router timeout still emits telemetry and guides delegation to a Worker Task.
      assert_raise RuntimeError,
                   ~r/timed out on the Router.*im_api\.internal\.task\.create/s,
                   fn ->
                     Media.transcribe_audio(%{"path" => "/uploads/slow.m4a"}, router_ctx)
                   end

      assert_received {:asr_failed, %{operation: "audio_transcribe", reason: "timeout"}}
    end
  end

  describe "proactive image billing gate" do
    test "blocks unapproved tenant subscription pools during background proactive_handoff turns while allowing platform, opted-in, and human turns",
         %{ctx: ctx} do
      base_url = SystemsRuntime.get_env(:salix_media, :base_url)
      tenant_id = SalixStore.Ids.new_tenant_id()

      tenant_codex_cfg = %{
        "provider" => "openai",
        "model" => "gpt-image-2",
        "credential_scope" => "tenant",
        "provider_config" => %{"account_pool" => "codex"},
        "account_pool_tenant" => tenant_id
      }

      MockResolver.set(%{"image_config" => tenant_codex_cfg})

      proactive_ctx =
        Map.put(ctx, :trusted_origins, [
          %{
            "provider" => "internal",
            "source_actor_type" => "system",
            "proactive_handoff" => true
          }
        ])

      assert_raise RuntimeError,
                   ~r/proactive image generation is not enabled for tenant subscription pools/,
                   fn ->
                     Media.generate_image(%{"prompt" => "Warm birthday card"}, proactive_ctx)
                   end

      # Platform credentials remain allowed on background proactive handoff turns.
      MockResolver.set(%{
        "image_config" => %{
          "provider" => "legacy",
          "model" => "mock-image",
          "credential_scope" => "platform",
          "provider_config" => %{
            "base_url" => base_url,
            "api_key" => "test-key"
          }
        }
      })

      MockMedia.set("/v1/images/generations", %{
        "data" => [%{"url" => "https://cdn.example.test/birthday-card.jpg"}]
      })

      assert_raise RuntimeError, ~r/platform image billing is unavailable/, fn ->
        Media.generate_image(%{"prompt" => "Warm birthday card"}, proactive_ctx)
      end

      # Server-sealed proactive_image_allowed on trusted_origin also permits generation,
      # and a real human user origin in the batch is never blocked.
      tenant_http_cfg = %{
        "provider" => "openai",
        "model" => "gpt-image-1",
        "credential_scope" => "tenant",
        "provider_config" => %{
          "base_url" => base_url,
          "api_key" => "test-key"
        }
      }

      MockMedia.set("/images/generations", %{
        "data" => [%{"url" => "https://cdn.example.test/birthday-card.jpg"}]
      })

      MockResolver.set(%{"image_config" => tenant_http_cfg})

      assert_raise RuntimeError,
                   ~r/proactive image generation is not enabled for tenant subscription pools/,
                   fn ->
                     Media.generate_image(%{"prompt" => "Warm birthday card"}, proactive_ctx)
                   end

      approved_origin_ctx =
        Map.put(ctx, :trusted_origins, [
          %{
            "provider" => "internal",
            "source_actor_type" => "system",
            "proactive_handoff" => true,
            "proactive_image_allowed" => true
          }
        ])

      assert "[Generated image available at: https://cdn.example.test/birthday-card.jpg]" ==
               Media.generate_image(%{"prompt" => "Warm birthday card"}, approved_origin_ctx)

      human_batched_ctx =
        Map.put(ctx, :trusted_origins, [
          %{
            "provider" => "internal",
            "source_actor_type" => "system",
            "proactive_handoff" => true
          },
          %{
            "provider" => "internal",
            "source_actor_type" => "user"
          }
        ])

      assert "[Generated image available at: https://cdn.example.test/birthday-card.jpg]" ==
               Media.generate_image(%{"prompt" => "Draw me a birthday card"}, human_batched_ctx)
    end
  end
end
