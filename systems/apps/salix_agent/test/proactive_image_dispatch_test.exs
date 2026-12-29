defmodule SalixAgent.ProactiveImageDispatchTest do
  use SystemsClock.Case, async: false

  alias SalixAgent.SubscriptionStore, as: Store

  defmodule Worker do
    use GenServer
    def start_link(fun), do: GenServer.start_link(__MODULE__, fun)
    def init(fun), do: {:ok, fun}

    def handle_call({:start, id, data, reply_to}, _from, fun) do
      SystemsRuntime.Task.start(fn ->
        cmd = Jason.decode!(data)

        case fun.(cmd) do
          {:error, status, code} ->
            SystemsRuntime.Proc.send(
              reply_to,
              {:subscription, id, %{"type" => "error", "status" => status, "code" => code}}
            )

          result ->
            SystemsRuntime.Proc.send(
              reply_to,
              {:subscription, id,
               %{"type" => "data", "data" => Base.encode64(Jason.encode!(result))}}
            )

            SystemsRuntime.Proc.send(reply_to, {:subscription, id, %{"type" => "done"}})
        end
      end)

      {:reply, :ok, fun}
    end

    def handle_cast(_, state), do: {:noreply, state}
  end

  defmodule CaptureMetering do
    def before_llm_call(ctx) do
      Agent.update(:proactive_img_meter_log, &[Map.put(ctx, :phase, :before) | &1])
      %{allowed: true, settlement: ctx[:settlement]}
    end

    def after_llm_call(ctx) do
      Agent.update(:proactive_img_meter_log, &[Map.put(ctx, :phase, :after) | &1])
      :ok
    end
  end

  defmodule CaptureArchive do
    def record(fact) do
      Agent.update(:proactive_img_archive_log, &[fact | &1])
      :ok
    end
  end

  setup do
    saved =
      for {app, key} <- [
            {:salix_store, :s3_backend},
            {:salix_agent, :llm_metering_mod},
            {:salix_agent, :event_archive_mod},
            {:salix_agent, :subscription_worker},
            {:salix_agent, :subscription_encryption_key}
          ],
          do: {app, key, SystemsRuntime.get_env(app, key)}

    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)

    if SystemsRuntime.Proc.whereis(SalixStore.S3.Fake),
      do: SalixStore.S3.Fake.reset(),
      else: start_supervised!(SalixStore.S3.Fake)

    SystemsRuntime.put_env(
      :salix_agent,
      :subscription_encryption_key,
      Base.encode64(:binary.copy(<<7>>, 32))
    )

    SystemsRuntime.put_env(:salix_agent, :llm_metering_mod, CaptureMetering)

    start_supervised!({Agent, fn -> [] end}, id: :meter_log, restart: :temporary)
    |> then(fn pid -> Process.register(pid, :proactive_img_meter_log) end)

    on_exit(fn ->
      Enum.each(saved, fn {app, key, val} ->
        if is_nil(val),
          do: SystemsRuntime.delete_env(app, key),
          else: SystemsRuntime.put_env(app, key, val)
      end)
    end)

    {:ok, tenant: SalixStore.Ids.new_tenant_id()}
  end

  test "Codex two-account timeout with max_account_attempts: 1 sends 0 requests to 2nd account and meters settlement: record",
       %{tenant: tenant} do
    add_codex_account!(tenant, "acct_1")
    add_codex_account!(tenant, "acct_2")

    calls = start_supervised!({Agent, fn -> [] end}, id: :codex_calls)

    worker =
      start_supervised!({Worker,
       fn
         %{"op" => "/prepare"} ->
           %{"ok" => true}

         %{"op" => "/v1/images/generations"} = cmd ->
           token = get_in(cmd, ["credential", "credentials", "access_token"])
           Agent.update(calls, &[token | &1])
           # First account times out before first byte.
           {:error, 504, "timeout"}
       end})

    SystemsRuntime.put_env(:salix_agent, :subscription_worker, worker)

    cfg = %{
      "provider" => "openai",
      "model" => "gpt-image-2",
      "provider_config" => %{"account_pool" => "codex"},
      "account_pool_tenant" => tenant
    }

    billing = %{
      "salix_tenant_id" => tenant,
      "billing_owner_id" => "org_owner_1",
      "entrypoint" => "proactive_tr_image",
      "owner_user_id" => "usr_1",
      "workspace_id" => "wsp_1"
    }

    assert {:error, _} =
             SalixAgent.LLM.generate_image(
               "architecture diagram",
               [
                 config: cfg,
                 format: "webp",
                 retry: false,
                 max_account_attempts: 1,
                 max_response_bytes: 4_194_304,
                 redact_logs: true,
                 settlement: "record",
                 entrypoint: "proactive_tr_image",
                 actor_type: "system"
               ],
               agent_id: "agt_router_1",
               tenant_id: tenant,
               round_id: "proactive_image:r1",
               billing_context: billing
             )

    # Exactly 1 account attempted; second account received 0 requests.
    attempted = Agent.get(calls, & &1)
    assert length(attempted) == 1

    # Final metering event carries tenant, billing_owner, top-level settlement=="record", entrypoint.
    events = Agent.get(:proactive_img_meter_log, &Enum.reverse/1)
    after_ev = Enum.find(events, &(&1.phase == :after))
    assert after_ev.settlement == "record"
    assert after_ev.entrypoint == "proactive_tr_image"
    assert after_ev.billing_context["salix_tenant_id"] == tenant
    assert after_ev.billing_context["billing_owner_id"] == "org_owner_1"
    assert after_ev.salix_agent_id == "agt_router_1"
  end

  test "API key image path enforces retry: false (1 attempt on 503), max_response_bytes (4 MiB), and settlement: record",
       %{tenant: tenant} do
    hits = start_supervised!({Agent, fn -> 0 end}, id: :http_hits)
    mode = start_supervised!({Agent, fn -> :err503 end}, id: :http_mode)

    plug = fn conn, _ ->
      Agent.update(hits, &(&1 + 1))

      case Agent.get(mode, & &1) do
        :err503 ->
          Plug.Conn.send_resp(conn, 503, ~s({"error":"overloaded"}))

        :redirect307 ->
          conn
          |> Plug.Conn.put_resp_header("location", "/redirected")
          |> Plug.Conn.send_resp(307, "")

        :oversized ->
          # > 4 MiB raw body triggers bounded streaming abort before JSON decode
          body = ~s({"data":[{"b64_json":") <> :binary.copy("A", 4_200_000) <> ~s("}]})

          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(200, body)
      end
    end

    server_pid =
      start_supervised!(
        {Bandit,
         plug: {__MODULE__.FunctionPlug, plug}, port: 0, ip: :loopback, startup_log: false}
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(server_pid)

    cfg = %{
      "provider" => "openai",
      "model" => "gpt-image-1",
      "credential_scope" => "platform",
      "provider_config" => %{"base_url" => "http://127.0.0.1:#{port}", "api_key" => "sk-test"}
    }

    opts = [
      config: cfg,
      format: "webp",
      retry: false,
      redirect: false,
      max_response_bytes: 4_194_304,
      redact_logs: true,
      allow_api_key: true,
      settlement: "record",
      entrypoint: "proactive_tr_image",
      actor_type: "system"
    ]

    identity = [
      agent_id: "agt_router_2",
      tenant_id: tenant,
      billing_context: %{"salix_tenant_id" => tenant, "billing_owner_id" => "org_2"}
    ]

    assert {:error, {:http, 503, :redacted}} =
             SalixAgent.LLM.generate_image("box", opts, identity)

    assert Agent.get(hits, & &1) == 1

    # B3: 307 redirect is not followed (1 POST only).
    Agent.update(mode, fn _ -> :redirect307 end)

    assert {:error, {:http, 307, :redacted}} =
             SalixAgent.LLM.generate_image("box", opts, identity)

    assert Agent.get(hits, & &1) == 2

    Agent.update(mode, fn _ -> :oversized end)
    assert {:error, :response_too_large} = SalixAgent.LLM.generate_image("box", opts, identity)

    after_ev = Agent.get(:proactive_img_meter_log, &Enum.find(&1, fn e -> e.phase == :after end))
    assert after_ev.settlement == "record"
    assert after_ev.entrypoint == "proactive_tr_image"
    assert after_ev.billing_context["billing_owner_id"] == "org_2"
  end

  defmodule ThreeFrameWorker do
    use GenServer
    def start_link(st), do: GenServer.start_link(__MODULE__, st)
    def init(st), do: {:ok, st}

    def handle_call({:start, id, data, reply_to}, _from, st) do
      case Jason.decode!(data) do
        %{"op" => "/prepare"} ->
          SystemsRuntime.Proc.send(
            reply_to,
            {:subscription, id, %{"type" => "data", "data" => Base.encode64(~s({"ok":true}))}}
          )

          SystemsRuntime.Proc.send(reply_to, {:subscription, id, %{"type" => "done"}})
          {:reply, :ok, st}

        %{"op" => "/v1/images/generations"} ->
          chunk1 = :binary.copy("A", 2_097_152)

          SystemsRuntime.Proc.send(
            reply_to,
            {:subscription, id, %{"type" => "data", "data" => Base.encode64(chunk1)}}
          )

          {:reply, :ok, Map.put(st, :inflight, {id, reply_to, 1})}
      end
    end

    def handle_cast({:ack, id, _from}, %{inflight: {id, reply_to, 1}} = st) do
      Agent.update(st.acks, &(&1 + 1))
      chunk2 = :binary.copy("B", 2_097_252)

      SystemsRuntime.Proc.send(
        reply_to,
        {:subscription, id, %{"type" => "data", "data" => Base.encode64(chunk2)}}
      )

      {:noreply, Map.put(st, :inflight, {id, reply_to, 2})}
    end

    def handle_cast({:ack, id, _from}, %{inflight: {id, reply_to, 2}} = st) do
      Agent.update(st.acks, &(&1 + 1))
      Agent.update(st.tail_sent, fn _ -> true end)

      SystemsRuntime.Proc.send(
        reply_to,
        {:subscription, id, %{"type" => "data", "data" => Base.encode64("TAIL")}}
      )

      SystemsRuntime.Proc.send(reply_to, {:subscription, id, %{"type" => "done"}})
      {:noreply, st}
    end

    def handle_cast(_, st), do: {:noreply, st}
  end

  test "S1: Codex 3-frame response exceeding 4 MiB halts frame consumption before tail frame", %{
    tenant: tenant
  } do
    add_codex_account!(tenant, "acct_stream")
    acks = start_supervised!({Agent, fn -> 0 end}, id: :stream_acks)
    tail_sent = start_supervised!({Agent, fn -> false end}, id: :tail_sent)

    worker = start_supervised!({__MODULE__.ThreeFrameWorker, %{acks: acks, tail_sent: tail_sent}})
    SystemsRuntime.put_env(:salix_agent, :subscription_worker, worker)

    cfg = %{
      "provider" => "openai",
      "model" => "gpt-image-2",
      "provider_config" => %{"account_pool" => "codex"},
      "account_pool_tenant" => tenant
    }

    assert {:error, :response_too_large} =
             SalixAgent.LLM.generate_image(
               "diagram",
               [
                 config: cfg,
                 format: "webp",
                 retry: false,
                 max_account_attempts: 1,
                 max_response_bytes: 4_194_304,
                 settlement: "record",
                 entrypoint: "proactive_tr_image"
               ],
               agent_id: "agt_s1",
               tenant_id: tenant,
               billing_context: %{"salix_tenant_id" => tenant}
             )

    assert Agent.get(acks, & &1) == 1
    assert Agent.get(tail_sent, & &1) == false
  end

  test "R2 Blocker 2: SalixMedia.HTTP.post handles 3-tuple transport error without raising or leaking partial frame" do
    transport = fn _path, opts ->
      into = Keyword.fetch!(opts, :into)

      {:cont, {_req, partial_resp}} =
        into.(
          {:data, "SENSITIVE_FRAME_BYTES"},
          {Req.new(), Req.Response.new(status: 200, body: "")}
        )

      {:error, :worker_down, partial_resp}
    end

    result =
      SalixMedia.HTTP.post("/v1/images/generations", %{"prompt" => "box"},
        max_response_bytes: 4_194_304,
        transport: transport
      )

    assert result == {:error, {:transport, :worker_down}}
    refute inspect(result) =~ "SENSITIVE_FRAME_BYTES"
  end

  test "generate_image filters model-unsupported options consistently between EventArchive and wire payload",
       %{tenant: tenant} do
    add_codex_account!(tenant, "acct_cap")

    start_supervised!({Agent, fn -> [] end}, id: :archive_log, restart: :temporary)
    |> then(fn pid -> Process.register(pid, :proactive_img_archive_log) end)

    SystemsRuntime.put_env(:salix_agent, :event_archive_mod, CaptureArchive)

    codex_bodies = start_supervised!({Agent, fn -> [] end}, id: :codex_edit_bodies)

    worker =
      start_supervised!(
        {Worker,
         fn
           %{"op" => "/prepare"} ->
             %{"ok" => true}

           %{"op" => "/v1/images/edits"} = cmd ->
             Agent.update(codex_bodies, &[cmd["body"] | &1])
             %{"data" => [%{"b64_json" => Base.encode64("edited-2")}], "output_format" => "png"}
         end}
      )

    SystemsRuntime.put_env(:salix_agent, :subscription_worker, worker)

    gpt2_cfg = %{
      "provider" => "openai",
      "model" => "gpt-image-2",
      "provider_config" => %{"account_pool" => "codex"},
      "account_pool_tenant" => tenant
    }

    input_images = [%{mime_type: "image/png", filename: "src.png", data: "raw-png"}]

    assert {:ok, %{b64: _, mime_type: "image/png"}} =
             SalixAgent.LLM.generate_image(
               "remove background",
               [
                 config: gpt2_cfg,
                 format: "png",
                 size: "1024x1536",
                 background: "transparent",
                 input_fidelity: "high",
                 input_images: input_images,
                 retry: false,
                 settlement: "record",
                 entrypoint: "whiteboard_image_op"
               ],
               agent_id: "agt_wb_1",
               tenant_id: tenant,
               round_id: "wb:gpt2",
               billing_context: %{"salix_tenant_id" => tenant}
             )

    assert [gpt2_wire] = Agent.get(codex_bodies, & &1)
    assert gpt2_wire["model"] == "gpt-image-2"
    refute Map.has_key?(gpt2_wire, "background")
    assert gpt2_wire["output_format"] == "png"
    assert gpt2_wire["size"] == "1024x1536"
    refute Map.has_key?(gpt2_wire, "input_fidelity")

    gpt2_archived =
      Agent.get(:proactive_img_archive_log, &Enum.reverse/1)
      |> Enum.find(&(&1.boundary == :llm_request and &1.round_id == "wb:gpt2"))

    gpt2_opts = gpt2_archived.payload["options"]["image_options"]
    refute Map.has_key?(gpt2_opts, "background")
    assert gpt2_opts["format"] == "png"
    assert gpt2_opts["size"] == "1024x1536"
    refute Map.has_key?(gpt2_opts, "input_fidelity")

    # gpt-image-1 retains input_fidelity in both archived image_options and multipart wire payload
    captured_multipart = start_supervised!({Agent, fn -> nil end}, id: :gpt1_multipart)

    plug = fn conn, _ ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      Agent.update(captured_multipart, fn _ -> raw end)

      body =
        Jason.encode!(%{
          "data" => [%{"b64_json" => Base.encode64("edited-1")}],
          "output_format" => "png"
        })

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, body)
    end

    server_pid =
      start_supervised!(
        {Bandit,
         plug: {__MODULE__.FunctionPlug, plug}, port: 0, ip: :loopback, startup_log: false}
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(server_pid)

    gpt1_cfg = %{
      "provider" => "openai",
      "model" => "gpt-image-1",
      "credential_scope" => "platform",
      "provider_config" => %{"base_url" => "http://127.0.0.1:#{port}/v1", "api_key" => "sk-test"}
    }

    assert {:ok, %{b64: _, mime_type: "image/png"}} =
             SalixAgent.LLM.generate_image(
               "remove background",
               [
                 config: gpt1_cfg,
                 format: "png",
                 size: "1024x1536",
                 background: "transparent",
                 input_fidelity: "high",
                 input_images: input_images,
                 allow_api_key: true,
                 retry: false,
                 settlement: "record",
                 entrypoint: "whiteboard_image_op"
               ],
               agent_id: "agt_wb_1",
               tenant_id: tenant,
               round_id: "wb:gpt1",
               billing_context: %{"salix_tenant_id" => tenant}
             )

    raw_multipart = Agent.get(captured_multipart, & &1)
    assert raw_multipart =~ ~s(name="input_fidelity"\r\n\r\nhigh\r\n)
    assert raw_multipart =~ ~s(name="background"\r\n\r\ntransparent\r\n)

    gpt1_archived =
      Agent.get(:proactive_img_archive_log, &Enum.reverse/1)
      |> Enum.find(&(&1.boundary == :llm_request and &1.round_id == "wb:gpt1"))

    gpt1_opts = gpt1_archived.payload["options"]["image_options"]
    assert gpt1_opts["input_fidelity"] == "high"
    assert gpt1_opts["background"] == "transparent"
  end

  defp add_codex_account!(tenant, label) do
    id = Store.id()

    {:ok, cipher} =
      Store.seal(tenant, id, %{
        "access_token" => "tok_#{label}",
        "refresh_token" => "ref_#{label}",
        "expires_at" => SystemsClock.system_time(:millisecond) + 3_600_000,
        "account_id" => "acc_#{label}"
      })

    {:ok, _} =
      Store.create(tenant, %{
        "id" => id,
        "credential" => "subscription",
        "source" => "codex",
        "name" => label,
        "disabled" => false,
        "status" => "ok",
        "credentials" => cipher,
        "prepared" => true
      })
  end

  defmodule FunctionPlug do
    def init(fun), do: fun
    def call(conn, fun), do: fun.(conn, [])
  end
end
