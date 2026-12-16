defmodule SalixWeb.LiveControl.SocketTest do
  use SystemsClock.Case, async: false
  use SalixAgent.TestSupport.Settle, scope: ["Elixir.SalixWeb"]
  alias Salix.Control.{GroupApiKeys, Groups, Tenants}
  alias SalixWeb.LiveControl.{AdapterB, DeviceAdapter, Socket}
  alias SystemsRuntime.Proc

  defmodule Meter do
    @behaviour SalixAgent.LLMMetering
    @impl true
    def before_llm_call(%{billing_account_id: "refused"}),
      do: {:error, {:billing_unavailable, %{}}}

    def before_llm_call(_), do: :ok
    @impl true
    def after_llm_call(fact) do
      Proc.send(fact.test, {:metered, fact})
      :ok
    end
  end

  test "only the path Group's voice key with comma.cua.v1 can upgrade" do
    {:ok, %{"tenant_id" => tenant}} = Tenants.create(%{"name" => "Test"})
    {:ok, %{"group_id" => id}} = Groups.create(%{"name" => "Test"}, tenant)
    {:ok, key} = GroupApiKeys.create(id, tenant, %{"name" => "Control"}, "tenant_api", "voice")
    on_exit(fn -> GroupApiKeys.delete(id, tenant, key["key_id"], "voice") end)

    request = fn group, token ->
      Plug.Test.conn(:get, "/v1/agent-groups/#{group}/live-control/sessions")
      |> Plug.Conn.put_req_header("sec-websocket-protocol", "comma.voice.v1")
      |> Plug.Conn.put_req_header("authorization", "Bearer " <> token)
      |> SalixWeb.Router.call(SalixWeb.Router.init([]))
    end

    assert request.(id, "").status == 401
    assert request.("other", key["key"]).status == 401
    response = request.(id, key["key"])
    assert response.status == 400
    assert Jason.decode!(response.resp_body)["subprotocol"] == "comma.cua.v1"
  end

  test "ping and invalid frames do not open a device" do
    {:ok, state} = Socket.init(%{group_id: Proc.uuid(), key_id: Proc.uuid()})

    assert {:push, {:text, pong}, ^state} =
             Socket.handle_in({~s({"type":"ping"}), [opcode: :text]}, state)

    assert Jason.decode!(pong) == %{"type" => "pong"}

    assert {:push, {:text, err}, ^state} =
             Socket.handle_in({~s({"type":"session.start"}), [opcode: :text]}, state)

    assert Jason.decode!(err)["code"] == "invalid_frame"
  end

  test "frame.prefetch requires a started session and sends no reply" do
    json = ~s({"type":"frame.prefetch"})
    assert {:ok, %{"type" => "frame.prefetch"}} = SalixVoice.LiveControl.Protocol.client(json)
    input = {json, [opcode: :text]}
    assert {:push, {:text, error}, _} = Socket.handle_in(input, %{pid: nil})
    assert Jason.decode!(error)["code"] == "invalid_frame"
    state = %{pid: Proc.self()}
    assert {:ok, ^state} = Socket.handle_in(input, state)
    assert_received {:"$gen_cast", {:prefetch, nil}}

    assert {:ok, ^state} =
             Socket.handle_in(
               {~s({"type":"frame.prefetch","draft":"Open"}), [opcode: :text]},
               state
             )

    assert_received {:"$gen_cast", {:prefetch, "Open"}}

    for bad <- [false, " ", String.duplicate("a", 4097)] do
      json = Jason.encode!(%{type: "frame.prefetch", draft: bad})
      assert {:push, {:text, error}, _} = Socket.handle_in({json, [opcode: :text]}, state)
      assert Jason.decode!(error)["code"] == "invalid_frame"
    end
  end

  test "user.cancel only reaches a started session" do
    input = {~s({"type":"user.cancel"}), [opcode: :text]}
    assert {:push, {:text, error}, _} = Socket.handle_in(input, %{pid: nil})
    assert Jason.decode!(error)["code"] == "invalid_frame"
    state = %{pid: Proc.self()}
    assert {:ok, ^state} = Socket.handle_in(input, state)
    assert_received {:"$gen_cast", :cancel_command}
  end

  test "renewal replaces the expiry timer and clearing expiry ignores queued timeouts" do
    key = Proc.uuid()
    {:ok, s} = Socket.init(%{group_id: Proc.uuid(), key_id: key})
    now = SystemsClock.system_time(:millisecond)
    {:ok, first} = Socket.handle_info({:voice_key_expiry, key, now + 1000}, s)
    {:ok, renewed} = Socket.handle_info({:voice_key_expiry, key, now + 3000}, first)
    refute SystemsClock.read_timer(first.expiry)
    assert SystemsClock.read_timer(renewed.expiry) == 3000
    assert {:ok, ^renewed} = Socket.handle_info({:timeout, first.expiry, :expired}, renewed)

    assert {:ok, %{expiry: nil} = cleared} =
             Socket.handle_info({:voice_key_expiry, key, nil}, renewed)

    refute SystemsClock.read_timer(renewed.expiry)
    assert {:ok, ^cleared} = Socket.handle_info({:timeout, renewed.expiry, :expired}, cleared)
    assert {:stop, :normal, 4401, _} = Socket.handle_info({:voice_key_expiry, key, now}, cleared)
    {:ok, final} = Socket.handle_info({:voice_key_expiry, key, now + 500}, cleared)
    ref = final.expiry
    settle_receive({:timeout, ^ref, :expired})
    assert {:stop, :normal, 4401, _} = Socket.handle_info({:timeout, ref, :expired}, final)
  end

  test "group deletion revokes the socket without occupying a call slot" do
    group = Proc.uuid()
    {:ok, s} = Socket.init(%{group_id: group, key_id: Proc.uuid()})
    refute SalixVoice.group_busy?(group)
    assert :ok = SalixVoice.revoke_group(group)
    settle_receive({:voice_group_revoked, ^group})
    assert {:stop, :normal, 4401, _} = Socket.handle_info({:voice_group_revoked, group}, s)
  end

  test "desktop selects the device's default connector environment only" do
    {:ok, %{"tenant_id" => tenant}} = Tenants.create(%{"name" => "Example"})
    {:ok, %{"group_id" => group}} = Groups.create(%{"name" => "Example"}, tenant)
    id = Proc.uuid()
    scope = %{tenant_id: tenant, group_id: group}
    meta = Map.merge(scope, %{device_id: id, connector_id: Proc.uuid(), name: "Example"})
    {:ok, _, record} = SalixEnv.Registry.connect("test-node", meta, transport_id: Proc.uuid())
    on_exit(fn -> SalixEnv.Registry.mark_disconnected(record["connector_run_id"]) end)
    default = SalixStore.RuntimeIds.device_environment_id(id, "connector", "default")
    params = %{op: "open", session_id: Proc.uuid()}
    open = &SalixWeb.EnvDispatch.live_control(scope, {id, &1}, params)

    # The registered connector has no socket owner. Only a resolved environment reaches dispatch.
    assert {:error, :disconnected} = open.(default)
    assert {:error, :disconnected} = open.("desktop")
    assert {:error, :no_environment} = open.("other")
  end

  test "an unavailable device immediately frees its physical screen lease" do
    alias SalixAgent.DirectScreenComputerUse, as: Lease
    id = Proc.uuid()

    target = %{
      device_id: id,
      session_id: Proc.uuid(),
      environment_id: "desktop",
      group_id: Proc.uuid(),
      tenant_id: Proc.uuid()
    }

    assert {:error, :transport_error} = DeviceAdapter.open(target, %{})
    assert :ok = Lease.live_control(id, :open)

    # A missing Station ACK still releases the local lease but cannot authorize a handoff.
    assert {:error, :transport_error} = DeviceAdapter.close(target)
    assert :ok = Lease.live_control(id, :open)
    assert :ok = Lease.live_control(id, :close)
  end

  test "Haiku choices exclude paid and profiled variants" do
    assert AdapterB.allowed?(%{"profile_id" => "", "reasoning_effort" => ""})
    refute AdapterB.allowed?(%{"allow_paid" => true})
    refute AdapterB.allowed?(%{"profile_id" => "custom"})
    refute AdapterB.allowed?(%{"reasoning_effort" => "high"})
  end

  test "each pixel request supplies its own image dimensions without cache writes" do
    config = AdapterB.config(%{"prompt_caching" => true}, :pixel)
    assert config["prompt_caching"] == false
    assert config["store"] == false

    for {w, h} <- [{1280, 720}, {540, 450}] do
      frame = %{"image_width" => w, "image_height" => h, "jpeg_base64" => "ZnJhbWU="}
      [_, %{content: content}] = AdapterB.messages(:pixel, "Open", frame, [])
      [%{"text" => text}, %{"type" => "image_url"}] = Jason.decode!(content)
      assert text =~ "#{w}x#{h}"
      assert text =~ "Open"
    end
  end

  test "only priced Anthropic routes get Haiku pixel requests" do
    {:ok, %{"tenant_id" => tenant}} = Tenants.create(%{"name" => "Example"})
    {:ok, %{"group_id" => group}} = Groups.create(%{"name" => "Example"}, tenant)
    scope = %{tenant_id: tenant, group_id: group}

    resolve = fn provider, protocol ->
      fn
        %{"model" => "claude-haiku-5-5"}, ^tenant ->
          {:ok, %{"provider" => provider, "protocol" => protocol}}

        _, ^tenant ->
          {:ok, %{"provider" => "openai", "protocol" => "responses"}}
      end
    end

    call = fn _, space -> {:ok, space, %{ttft_ms: 3, elapsed_ms: 8}} end

    gateway = resolve.("cloudflare-ai-gateway", "anthropic")
    assert {:ok, :pixel, meta} = AdapterB.select(scope, gateway, call)

    assert {:ok, :pixel, %{provider: "anthropic"}} =
             AdapterB.select(scope, resolve.("anthropic", "anthropic"), call)

    assert meta == %{
             coord_space: :pixel,
             fallback: false,
             model: "claude-haiku-5-5",
             provider: "cloudflare-ai-gateway",
             model_ms: 8,
             elapsed_ms: 8,
             ttft_ms: 3
           }

    for unpriced_or_incompatible <- [
          resolve.("openrouter", "anthropic"),
          resolve.("cloudflare-ai-gateway", "chat_completions")
        ] do
      assert {:ok, :normalized_1000,
              %{model: "gpt-6.1-terra", provider: "openai", fallback: true, model_ms: 8}} =
               AdapterB.select(scope, unpriced_or_incompatible, call)
    end

    denied = fn
      _, :pixel -> {:error, :billing_owner_missing}
      _, :normalized_1000 -> flunk("billing errors must not trigger a second request")
    end

    assert {:error, :model_unavailable} = AdapterB.select(scope, gateway, denied)

    retry = fn
      _, :pixel -> {:error, :model_response}
      llm, space -> call.(llm, space)
    end

    assert {:ok, :normalized_1000, %{model: "gpt-6.1-terra", provider: "openai", fallback: true}} =
             AdapterB.select(scope, gateway, retry)
  end

  test "Haiku is pixel based. Terra low is sticky after fallback" do
    assert AdapterB.model_id(%{}) == "claude-haiku-5-5"
    assert AdapterB.coord_space(%{}) == :pixel
    assert AdapterB.reasoning(:pixel) == %{"thinking" => %{"type" => "disabled"}}
    assert AdapterB.coord_space(%{stuck: 1, rejected: 1}) == :pixel

    for config <- [
          %{model_override: "gpt-6.1-terra"},
          %{rejected: 2},
          %{rejected: 3},
          %{stuck: 3},
          %{stuck: 2},
          %{fallback: true}
        ] do
      assert AdapterB.model_id(config) == "gpt-6.1-terra"
      assert AdapterB.coord_space(config) == :normalized_1000
      assert AdapterB.reasoning(AdapterB.coord_space(config)) == %{"reasoning_effort" => "low"}
    end
  end

  test "denied requests never dispatch and successful requests settle only usage" do
    old = SystemsRuntime.fetch_env(:salix_agent, :llm_metering_mod)
    SystemsRuntime.put_env(:salix_agent, :llm_metering_mod, Meter)

    on_exit(fn ->
      case old do
        {:ok, mod} -> SystemsRuntime.put_env(:salix_agent, :llm_metering_mod, mod)
        :error -> SystemsRuntime.delete_env(:salix_agent, :llm_metering_mod)
      end
    end)

    usage = %{"total_tokens" => 23}

    call = fn _ ->
      Proc.send(Proc.self(), :provider)
      {{:final, ~s({"type":"done","say":"OK"}), nil, %{"usage" => usage}}, 0}
    end

    assert {:error, :billing_owner_missing} = AdapterB.metered(%{}, %{}, call)

    assert {:error, {:billing_unavailable, _}} =
             AdapterB.metered(%{billing_account_id: "refused"}, %{}, call)

    refute_received :provider
    refute_received {:metered, _}

    assert {:ok, %{"type" => "done"}, _} =
             AdapterB.metered(%{billing_account_id: "allowed", test: Proc.self()}, %{}, call)

    assert_received :provider
    settle_receive({:metered, %{status: "ok", usage: ^usage}})

    llm = %{"credential_scope" => "tenant", "protocol" => "responses", "provider" => "openai"}
    ctx = SalixWeb.LLMProxy.meter_context(Proc.uuid(), llm, %{entrypoint: "live_control"})
    refute ctx[:billing_account_id]
    assert {:ok, _, _} = AdapterB.metered(Map.put(ctx, :test, Proc.self()), llm, call)
    assert_received :provider
    settle_receive({:metered, %{protocol: "responses", usage: ^usage}})
  end
end
