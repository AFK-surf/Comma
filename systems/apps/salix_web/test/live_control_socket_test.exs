defmodule SalixWeb.LiveControl.SocketTest do
  use SystemsClock.Case, async: false
  use SalixAgent.TestSupport.Settle, scope: ["Elixir.SalixWeb", "Elixir.SalixMeetNative"]
  alias Salix.Control.{GroupApiKeys, Groups, Tenants}
  alias SalixAgent.AccountPool
  alias SalixWeb.LiveControl.{AdapterB, DeviceAdapter, Socket}
  alias SystemsRuntime.Proc
  require Proc

  @windows_caps %{
    "actions" => ~w(click double_click right_click drag scroll type key wait),
    "zoom_rect" => false
  }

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

  defmodule MemoryPort do
    def eligibility_with_memory(tenant, group, agent) do
      {test, read} = SystemsRuntime.fetch_env!(:salix_agent, :memory_probe)
      Proc.send(test, {:read, tenant, group, agent, Proc.self()})
      read.()
    end
  end

  defmodule Screen do
    def open(s, _), do: {:ok, s}
    def close(_), do: :ok
    def heartbeat(_), do: :ok

    def frame_req(_, _) do
      {:ok,
       %{
         "frame_seq" => 1,
         "capture_ts_ms" => 1,
         "geom_gen" => 1,
         "secure_input" => false,
         "crop_origin_pt" => %{"x" => 0, "y" => 0},
         "crop_size_pt" => %{"width" => 10, "height" => 10},
         "image_width" => 10,
         "image_height" => 10,
         "jpeg_base64" => "ZnJhbWU=",
         "user_preferences" => ["forged"]
       }}
    end

    defdelegate model_id(s), to: AdapterB
    defdelegate coord_space(s), to: AdapterB

    def next_action(s, text, frame, history) do
      for space <- [:normalized_1000, :pixel] do
        Proc.send(s.test, {:prompt, AdapterB.messages(space, text, frame, history)})
      end

      {:ok, %{"type" => "done", "say" => "Finished"}, %{}}
    end
  end

  @allowed %{
    eligible?: true,
    enabled?: true,
    privacy_group?: false,
    sole_owner_user_id: "owner",
    org_disabled?: false
  }
  @owner %{"created_by" => "comma_user:owner"}
  @notes %{statements: [%{"text" => "private-note", "id" => "private-id"}]}

  defp reader(fun) do
    SystemsRuntime.Test.put_env(:salix_agent, :standing_memory_port_mod, MemoryPort)
    SystemsRuntime.Test.put_env(:salix_agent, :memory_probe, {Proc.self(), fun})
  end

  defp open_scope do
    {:ok, %{"tenant_id" => tenant}} = Tenants.create(%{"name" => "Test"})
    {:ok, %{"group_id" => group}} = Groups.create(%{"name" => "Test"}, tenant)
    attrs = %{"group_id" => group, "name" => "Router", "role" => "router"}
    {:ok, %{"agent_id" => agent}} = SalixAgent.Control.create(attrs, tenant)
    {:ok, _} = Groups.update(group, %{"router_agent_id" => agent})

    {:ok, key} =
      GroupApiKeys.create(group, tenant, %{"name" => "Test"}, @owner["created_by"], "voice")

    on_exit(fn -> GroupApiKeys.delete(group, tenant, key["key_id"], "voice") end)

    scope = %{
      tenant_id: tenant,
      group_id: group,
      key_id: key["key_id"],
      device: Screen,
      model: Screen,
      test: Proc.self()
    }

    {:ok, s} = Socket.init(scope)
    {s, agent}
  end

  defp open_session(s) do
    json = ~s({"type":"session.start","device_id":"test","environment":"desktop"})
    assert {:ok, %{pid: pid} = started} = Socket.handle_in({json, [opcode: :text]}, s)
    settle_receive({:event, ^pid, %{type: "session.started"}})
    started
  end

  defp check_prompt(%{pid: pid} = s, expected) do
    json = Jason.encode!(%{type: "user.command", command_id: Proc.uuid(), text: "Open"})
    assert {:ok, ^s} = Socket.handle_in({json, [opcode: :text]}, s)

    for space <- ~w(normalized_1000 pixel) do
      settle_receive({:prompt, [%{role: "system"} = system, %{role: "user"} = user]})
      refute system.content =~ "private-"
      [%{"text" => text}, _] = Jason.decode!(user.content)
      data = text |> String.split("\n") |> List.last() |> Jason.decode!()
      assert data["coordinates"] == space
      assert Map.fetch(data, "user_preferences") == expected
    end

    settle_receive({:event, ^pid, %{type: "done"}})
  end

  test "one owner snapshot supplies only active text to both routes across commands" do
    {s, agent} = open_scope()

    cleared = %{
      "origin" => "auto",
      "source_session_id" => "prior",
      "source_seq_range" => [1, 3],
      "text" => "cleared"
    }

    expired = %{"text" => "expired", "expires_at" => "2000-01-01T00:00:00Z"}
    statements = [cleared, expired, %{"text" => " "}, %{"text" => 1}, nil | @notes.statements]
    memory = %{statements: statements, cursors: %{"prior" => %{"clear_seq" => 3}}}
    reader(fn -> {:ok, @allowed, memory} end)
    started = open_session(s)
    assert_received {:read, tenant, group, ^agent, _}
    assert {tenant, group} == {s.tenant_id, s.group_id}
    check_prompt(started, {:ok, ["private-note"]})
    reader(fn -> {:ok, @allowed, %{statements: [%{"text" => "changed"}]}} end)
    check_prompt(started, {:ok, ["private-note"]})
    refute_received {:read, _, _, _, _}
    Socket.terminate(:normal, started)
  end

  test "ineligible creators and disabled memory do no memory I/O, other owners get nothing" do
    reader(fn -> {:ok, @allowed, @notes} end)
    s = %{tenant_id: "t", group_id: "g"}

    for creator <- [nil, "comma_user:", "agent:a", "admin:a", "tenant_api", "system"] do
      assert Socket.standing_memory(s, "a", %{"created_by" => creator}) == []
    end

    refute_received {:read, _, _, _, _}
    assert Socket.standing_memory(s, "a", %{"created_by" => "comma_user:other"}) == []
    assert_received {:read, "t", "g", "a", _}

    for {field, value} <- [
          eligible?: false,
          enabled?: false,
          privacy_group?: true,
          org_disabled?: true,
          sole_owner_user_id: nil
        ] do
      reader(fn -> {:ok, Map.put(@allowed, field, value), @notes} end)
      assert Socket.standing_memory(s, "a", @owner) == []
      assert_received {:read, "t", "g", "a", _}
    end

    reader(fn -> {:ok, @allowed, @notes} end)
    SystemsRuntime.Test.put_env(:salix_agent, :standing_memory_enabled, false)
    assert Socket.standing_memory(s, "a", @owner) == []
    refute_received {:read, _, _, _, _}
  end

  test "a slow or failed read opens a session without preferences or a late result" do
    {s, _} = open_scope()

    slow = fn ->
      SystemsClock.sleep(1000)
      {:ok, @allowed, @notes}
    end

    for read <- [
          slow,
          fn -> raise "failed" end,
          fn -> throw(:unavailable) end,
          fn -> {:error, :down} end,
          fn -> {:ok, @allowed, nil} end
        ] do
      reader(read)
      before_read = SystemsClock.monotonic_time(:millisecond)
      started = open_session(s)
      assert_received {:read, _, _, _, worker}

      if read == slow do
        assert SystemsClock.monotonic_time(:millisecond) - before_read == 40
        ref = Proc.monitor(worker)
        settle_receive({:DOWN, ^ref, :process, ^worker, _})
      end

      check_prompt(started, :error)
      Socket.terminate(:normal, started)
    end
  end

  test "a shorter configured budget also bounds the read and zero skips it" do
    s = %{tenant_id: "t", group_id: "g"}

    reader(fn ->
      SystemsClock.sleep(20)
      {:ok, @allowed, @notes}
    end)

    SystemsRuntime.Test.put_env(:salix_agent, :standing_memory_prepare_budget_ms, 5)
    start = SystemsClock.monotonic_time(:millisecond)
    assert Socket.standing_memory(s, "a", @owner) == []
    assert SystemsClock.monotonic_time(:millisecond) - start == 5
    assert_received {:read, _, _, _, _}
    SystemsRuntime.Test.put_env(:salix_agent, :standing_memory_prepare_budget_ms, 0)
    assert Socket.standing_memory(s, "a", @owner) == []
    refute_received {:read, _, _, _, _}
  end

  test "the snapshot caps text count and stops at a complete UTF-8 character" do
    s = %{tenant_id: "t", group_id: "g"}
    texts = Enum.map(1..23, &"note #{&1}")

    snapshot = fn notes ->
      reader(fn -> {:ok, @allowed, %{statements: Enum.map(notes, &%{"text" => &1})}} end)
      Socket.standing_memory(s, "a", @owner)
    end

    assert snapshot.(texts) == Enum.take(texts, 20)
    result = snapshot.(List.duplicate(String.duplicate("页", 120), 7))
    assert Enum.join(result) == String.duplicate("页", 682)
    assert snapshot.([String.duplicate("a", 2048), "extra"]) == [String.duplicate("a", 2048)]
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
    assert_received {:"$gen_cast", {:cancel_command, nil}}

    targeted = {~s({"type":"user.cancel","command_id":"c1"}), [opcode: :text]}
    assert {:ok, ^state} = Socket.handle_in(targeted, state)
    assert_received {:"$gen_cast", {:cancel_command, "c1"}}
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

  test "open accepts only a well-formed capability declaration from the connector" do
    {:ok, %{"tenant_id" => tenant}} = Tenants.create(%{"name" => "Example"})
    {:ok, %{"group_id" => group}} = Groups.create(%{"name" => "Example"}, tenant)

    meta = %{
      tenant_id: tenant,
      group_id: group,
      device_id: Proc.uuid(),
      connector_id: Proc.uuid(),
      name: "Example"
    }

    {:ok, transport, record} =
      SalixEnv.Registry.connect(to_string(node()), meta, transport_id: Proc.uuid())

    on_exit(fn -> SalixEnv.Registry.mark_disconnected(record["connector_run_id"]) end)

    cases = [
      {%{"platform" => "windows", "capabilities" => Map.put(@windows_caps, "other", "private")},
       "windows", @windows_caps},
      {%{"platform" => "macos"}, "macos", nil},
      {%{}, nil, nil},
      {%{"platform" => 42, "capabilities" => []}, nil, nil},
      {%{
         "platform" => "bad\nplatform",
         "capabilities" => %{@windows_caps | "actions" => ["click", 1]}
       }, nil, nil},
      {%{"capabilities" => %{@windows_caps | "actions" => ["bad action"]}}, nil, nil},
      {%{"capabilities" => %{@windows_caps | "zoom_rect" => "false"}}, nil, nil}
    ]

    test = Proc.self()

    peer =
      Proc.spawn_link(fn ->
        :ok = SalixEnv.Bridge.register_owner(transport, :unmanaged)
        Proc.send(test, {:ready, Proc.self()})

        for {ack, _, _} <- cases, fields <- [ack, %{}] do
          Proc.receive do
            {:env_rpc, ref, from, %{"method" => "live_control"}} ->
              reply = Map.merge(%{"ok" => true, "type" => "ack"}, fields)
              Proc.send(from, {:env_rpc_reply, ref, {:ok, reply}})
          end
        end
      end)

    settle_receive({:ready, ^peer})

    for {_, platform, caps} <- cases do
      target = Map.merge(meta, %{session_id: Proc.uuid(), environment_id: "desktop"})
      assert {:ok, opened} = DeviceAdapter.open(target, %{})
      assert opened.platform == platform
      assert opened.capabilities == caps
      assert :ok = DeviceAdapter.close(opened)
    end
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

  test "open context keeps only bounded app names and a valid display count" do
    context = %{
      "frontmost_app" => String.duplicate("页", 17),
      "running_apps" => List.duplicate(String.duplicate("a", 50), 26),
      "display_count" => 2,
      "other" => "private"
    }

    clean = DeviceAdapter.device_context(context)

    assert clean == %{
             "frontmost_app" => String.duplicate("页", 16),
             "running_apps" => List.duplicate(String.duplicate("a", 48), 25),
             "display_count" => 2
           }

    for bad <- [
          nil,
          %{},
          %{context | "display_count" => 0},
          %{context | "running_apps" => [12]},
          %{context | "frontmost_app" => %{}}
        ] do
      assert is_nil(DeviceAdapter.device_context(bad))
    end
  end

  test "both routes offer only the declared device actions and keep legacy messages intact" do
    f = %{"image_width" => 1280, "image_height" => 720, "jpeg_base64" => "ZnJhbWU="}

    for space <- [:pixel, :normalized_1000] do
      legacy = AdapterB.messages(space, "Open", f, [])

      for platform <- [nil, "macos", "windows"] do
        assert AdapterB.messages(
                 space,
                 "Open",
                 Map.merge(f, %{platform: platform, capabilities: nil}),
                 []
               ) == legacy
      end

      examples = fn caps ->
        frame = Map.merge(f, %{platform: "windows", capabilities: caps})
        [system, _] = AdapterB.messages(space, "Open", frame, [])

        for line <- String.split(system.content, "\n"),
            {:ok, action} <- [SalixVoice.LiveControl.Protocol.action(line)],
            into: %{},
            do: {action["type"], action}
      end

      actions = examples.(@windows_caps)

      assert Enum.sort(Map.keys(actions)) ==
               Enum.sort(@windows_caps["actions"] ++ ~w(done handoff))

      assert actions["key"]["key"] == "ctrl+k"
      assert %{"ms" => _} = actions["wait"]
      limited = examples.(%{"actions" => ["type", "point"], "zoom_rect" => true})
      assert Enum.sort(Map.keys(limited)) == ~w(done handoff type zoom)
    end
  end

  test "only the user sees bounded controls in the coordinate space of the current route" do
    node = %{
      "id" => 1,
      "role" => "button",
      "rect_pt" => %{"x" => -40, "y" => 100, "width" => 80, "height" => 40},
      "label" => "private-label",
      "focused" => false,
      "enabled" => true,
      "other" => "private-extra"
    }

    outside = put_in(node, ["rect_pt", "x"], -150)

    f = %{
      "image_width" => 1280,
      "image_height" => 720,
      "crop_origin_pt" => %{"x" => -120, "y" => 80},
      "crop_size_pt" => %{"width" => 1600, "height" => 900},
      "jpeg_base64" => "ZnJhbWU=",
      "active_window" => %{"app_name" => "private-active"},
      "device_context" => %{
        "running_apps" => ["private-app"],
        "display_count" => 1,
        "frontmost_app" => nil
      },
      "ax_controls" => [outside, node]
    }

    for {space, point} <- [pixel: [96, 32, 64, 32], normalized_1000: [75, 44, 50, 44]] do
      [system, user] = AdapterB.messages(space, "Open", f, [])

      assert Enum.any?(String.split(system.content, "\n"), fn json ->
               match?(
                 {:ok, %{"type" => "open_app", "done" => true, "say" => _}},
                 SalixVoice.LiveControl.Protocol.action(json)
               )
             end)

      assert Enum.any?(String.split(system.content, "\n"), fn json ->
               match?(
                 {:ok, %{"type" => "scroll", "dx" => 0, "dy" => 400}},
                 SalixVoice.LiveControl.Protocol.action(json)
               )
             end)

      assert Enum.any?(String.split(system.content, "\n"), fn json ->
               match?(
                 {:ok, %{"type" => "system", "action" => "volume_down", "done" => true}},
                 SalixVoice.LiveControl.Protocol.action(json)
               )
             end)

      refute system.content =~ "private-"
      [%{"text" => text}, %{"type" => "image_url"}] = Jason.decode!(user.content)
      data = text |> String.split("\n") |> List.last() |> Jason.decode!()
      assert data["coordinates"] == Atom.to_string(space)
      assert data["active_app"] == "private-active"
      assert data["running_apps"] == ["private-app"]
      [control] = data["ui_controls"]
      [x, y, w, h] = point

      assert control == %{
               "x" => x,
               "y" => y,
               "w" => w,
               "h" => h,
               "label" => "private-label",
               "role" => "button",
               "focused" => false,
               "enabled" => true
             }
    end

    many = Map.put(f, "ax_controls", List.duplicate(node, 50))
    [_, user] = AdapterB.messages(:pixel, "Open", many, [])
    [%{"text" => text}, _] = Jason.decode!(user.content)
    controls = Jason.decode!(List.last(String.split(text, "\n")))["ui_controls"]
    assert length(controls) > 1
    assert byte_size(Jason.encode!(controls)) <= 2500
  end

  test "Terra limits output and scopes its prompt cache key to the live session" do
    route = %{
      "max_tokens" => 128_000,
      "store" => true,
      "prompt_caching" => true,
      "prompt_cache_key" => "route-default"
    }

    assert AdapterB.config(route, :normalized_1000)["max_tokens"] == 1024

    assert %{
             "prompt_cache_key" => "live_control:session-a",
             "max_tokens" => 1024,
             "reasoning_effort" => "low",
             "store" => false,
             "prompt_caching" => false
           } = AdapterB.config(route, :normalized_1000, "session-a")

    for session_id <- [nil, "", "   "] do
      refute Map.has_key?(
               AdapterB.config(route, :normalized_1000, session_id),
               "prompt_cache_key"
             )
    end

    pixel = AdapterB.config(route, :pixel, "session-a")
    refute Map.has_key?(pixel, "prompt_cache_key")
    assert pixel["max_tokens"] == 384
  end

  test "each pixel request supplies its own image dimensions without cache writes" do
    config = AdapterB.config(%{"prompt_caching" => true}, :pixel)
    assert config["prompt_caching"] == false
    assert config["store"] == false
    assert config["max_tokens"] == 384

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

    anthropic = resolve.("anthropic", "anthropic")

    for override <- [nil, "claude-haiku-5-5"] do
      assert {:ok, :pixel, %{provider: "anthropic", model: "claude-haiku-5-5", fallback: false}} =
               AdapterB.select(Map.put(scope, :model_override, override), anthropic, call)
    end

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
      _, :pixel ->
        SystemsClock.advance(13)
        {:error, :model_response}

      llm, space ->
        call.(llm, space)
    end

    assert {:ok, :normalized_1000,
            %{model: "gpt-6.1-terra", provider: "openai", fallback: true, model_ms: 21}} =
             AdapterB.select(scope, gateway, retry)

    truncated = fn
      _, :pixel ->
        Proc.send(Proc.self(), {:called, :pixel})

        with {:ok, a} <- SalixVoice.LiveControl.Protocol.action(~s({"type":"click","x":12)),
             do: {:ok, a, %{}},
             else: (_ -> {:error, :model_response})

      _, :normalized_1000 ->
        Proc.send(Proc.self(), {:called, :normalized_1000})
        {:ok, %{"type" => "done", "say" => "OK"}, %{ttft_ms: 2, elapsed_ms: 4}}
    end

    explicit_haiku = Map.put(scope, :model_override, "claude-haiku-5-5")

    assert {:ok, %{"type" => "done"}, %{coord_space: :normalized_1000, fallback: true}} =
             AdapterB.select(explicit_haiku, gateway, truncated)

    assert_received {:called, :pixel}
    assert_received {:called, :normalized_1000}
    refute_received {:called, _}
  end

  test "the first stuck or rejected step switches to Terra unless Terra is already explicit" do
    {:ok, %{"tenant_id" => tenant}} = Tenants.create(%{"name" => "Example"})
    {:ok, %{"group_id" => group}} = Groups.create(%{"name" => "Example"}, tenant)
    platform = AccountPool.platform_tenant()

    {:ok, key} =
      AccountPool.create(platform, %{
        "credential_kind" => "provider_api_key",
        "source" => "openai",
        "api_key" => "sk-test-live-control"
      })

    on_exit(fn -> AccountPool.delete(platform, key["id"], key["version"]) end)

    resolve = fn choice, ^tenant ->
      assert %{
               "kind" => "platform",
               "tier" => "router",
               "model" => "gpt-6.1-terra",
               "reasoning_effort" => "low"
             } = choice

      {:ok, %{"provider" => "openai"}}
    end

    call = fn _, space -> {:ok, space, %{elapsed_ms: 8}} end

    scope = %{tenant_id: tenant, group_id: group}
    explicit_terra = Map.put(scope, :model_override, "gpt-6.1-terra")

    for state <- [%{}, %{fallback: true, stuck: 1, rejected: 1}] do
      assert {:ok, :normalized_1000, %{model: "gpt-6.1-terra", fallback: false, model_ms: 8}} =
               AdapterB.select(Map.merge(explicit_terra, state), resolve, call)
    end

    for state <- [%{stuck: 1}, %{rejected: 1}, %{fallback: true}],
        route <- [Map.put(scope, :model_override, "claude-haiku-5-5"), scope] do
      assert {:ok, :normalized_1000,
              %{model: "gpt-6.1-terra", coord_space: :normalized_1000, fallback: true}} =
               AdapterB.select(Map.merge(route, state), resolve, call)
    end
  end

  test "Haiku uses pixel coordinates by default and disables thinking" do
    assert AdapterB.model_id(%{}) == "claude-haiku-5-5"
    assert AdapterB.coord_space(%{}) == :pixel

    assert AdapterB.reasoning(:pixel) == %{
             "thinking" => %{"type" => "disabled"},
             "max_tokens" => 384
           }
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

  test "active_app is included whenever active_window.app_name is non-empty without device_context" do
    base = %{"image_width" => 1280, "image_height" => 720, "jpeg_base64" => "ZnJhbWU="}

    decode_data = fn frame ->
      [_, %{content: content}] = AdapterB.messages(:pixel, "Open", frame, [])
      [%{"text" => text}, _] = Jason.decode!(content)
      text |> String.split("\n") |> List.last() |> Jason.decode!()
    end

    with_app = Map.put(base, "active_window", %{"app_name" => "Safari"})
    assert decode_data.(with_app)["active_app"] == "Safari"

    long_app = Map.put(base, "active_window", %{"app_name" => String.duplicate("a", 60)})
    assert decode_data.(long_app)["active_app"] == String.duplicate("a", 48)

    for blank <- ["", "   ", nil] do
      blank_app = Map.put(base, "active_window", %{"app_name" => blank})
      refute Map.has_key?(decode_data.(blank_app), "active_app")
    end
  end

  test "missing AX stays on Haiku on first step and still escalates to Terra on stuck, rejected, fallback, or override" do
    {:ok, %{"tenant_id" => tenant}} = Tenants.create(%{"name" => "Example"})
    {:ok, %{"group_id" => group}} = Groups.create(%{"name" => "Example"}, tenant)
    platform = AccountPool.platform_tenant()

    {:ok, key} =
      AccountPool.create(platform, %{
        "credential_kind" => "provider_api_key",
        "source" => "openai",
        "api_key" => "sk-test-live-control-no-ax"
      })

    on_exit(fn -> AccountPool.delete(platform, key["id"], key["version"]) end)
    scope = %{tenant_id: tenant, group_id: group}

    resolve = fn
      %{"model" => "claude-haiku-5-5"}, ^tenant ->
        {:ok, %{"provider" => "anthropic", "protocol" => "anthropic"}}

      %{"model" => "gpt-6.1-terra"}, ^tenant ->
        {:ok, %{"provider" => "openai", "protocol" => "responses"}}
    end

    call = fn _, space -> {:ok, space, %{elapsed_ms: 8}} end

    assert AdapterB.model_id(%{}) == "claude-haiku-5-5"
    assert AdapterB.coord_space(%{}) == :pixel
    assert AdapterB.model_id(%{has_ax: false}) == "claude-haiku-5-5"
    assert AdapterB.coord_space(%{has_ax: false}) == :pixel

    # First step without AX stays on Haiku (:pixel) with fallback: false.
    assert {:ok, :pixel, %{model: "claude-haiku-5-5", fallback: false}} =
             AdapterB.select(Map.put(scope, :has_ax, false), resolve, call)

    # stuck >= 1, rejected >= 1, and fallback: true still escalate to Terra with fallback: true.
    for escalation <- [%{stuck: 1}, %{rejected: 1}, %{fallback: true}] do
      assert {:ok, :normalized_1000, %{model: "gpt-6.1-terra", fallback: true}} =
               AdapterB.select(Map.merge(scope, escalation), resolve, call)
    end

    # Explicit Terra override routes to Terra with fallback: false.
    assert {:ok, :normalized_1000, %{model: "gpt-6.1-terra", fallback: false}} =
             AdapterB.select(Map.put(scope, :model_override, "gpt-6.1-terra"), resolve, call)
  end

  test "session + AdapterB stays on Haiku across missing-AX frames and strips open_url secrets in history" do
    alias SalixVoice.LiveControl.{Session, Supervisor}
    alias SystemsRuntime.Atomics

    defmodule E2EDevice do
      @behaviour SalixVoice.LiveControl.DevicePort
      @impl true
      def open(s, _), do: {:ok, s}
      @impl true
      def close(_), do: :ok
      @impl true
      def heartbeat(_), do: :ok

      @impl true
      def frame_req(s, _opts) do
        idx = Atomics.add_get(s.counter, 1, 1) - 1
        {:ok, Enum.at(s.frames, idx, List.last(s.frames))}
      end

      @impl true
      def act(_s, payload) do
        {:ok,
         %{
           "action_id" => payload.action_id,
           "outcome" => "posted",
           "post_action_ts_ms" => 10
         }}
      end
    end

    defmodule E2EModel do
      @behaviour SalixVoice.LiveControl.ModelAdapter
      defdelegate model_id(s), to: AdapterB
      defdelegate coord_space(s), to: AdapterB

      @impl true
      def next_action(s, text, f, history) do
        space = coord_space(s)
        model = model_id(s)
        msgs = AdapterB.messages(space, text, f, history)
        Proc.send(s.test, {:step_model, model, space, history, msgs})
        idx = Atomics.add_get(s.counter, 2, 1) - 1
        {:ok, Enum.at(s.actions, idx), %{model: model, coord_space: space, fallback: false}}
      end
    end

    button = %{
      "id" => 1,
      "role" => "button",
      "enabled" => true,
      "focused" => false,
      "label" => "Go",
      "rect_pt" => %{"x" => 10, "y" => 10, "width" => 20, "height" => 20}
    }

    base = %{
      "capture_ts_ms" => 100,
      "geom_gen" => 1,
      "active_window" => %{"window_id" => 7, "app_name" => "Safari"},
      "crop_origin_pt" => %{"x" => 0, "y" => 0},
      "crop_size_pt" => %{"width" => 100, "height" => 100},
      "image_width" => 100,
      "image_height" => 100,
      "secure_input" => false
    }

    frames = [
      Map.merge(base, %{
        "frame_seq" => 1,
        "jpeg_base64" => Base.encode64("f1"),
        "ax" => %{
          "v" => 1,
          "mode" => "full",
          "base_seq" => nil,
          "upsert" => [button],
          "remove" => [],
          "truncated" => false
        }
      }),
      Map.merge(base, %{"frame_seq" => 2, "jpeg_base64" => Base.encode64("f2")}),
      Map.merge(base, %{"frame_seq" => 3, "jpeg_base64" => Base.encode64("f3")})
    ]

    actions = [
      %{
        "type" => "open_url",
        "url" => "https://user:sec@app.example.com:8443/secret/path?token=s3cr3t#frag"
      },
      %{"type" => "click", "x" => 20, "y" => 20},
      %{"type" => "done", "say" => "Done"}
    ]

    {:ok, pid} =
      Supervisor.start(%{
        test: Proc.self(),
        owner: Proc.self(),
        crop: "active_window",
        device: E2EDevice,
        model: E2EModel,
        frames: frames,
        actions: actions,
        counter: Atomics.new(2, [])
      })

    settle_receive(
      {:event, ^pid, %{type: "session.started", model: "claude-haiku-5-5", coord_space: :pixel}}
    )

    settle_receive({:event, ^pid, %{state: "idle"}})
    Session.command(pid, "cmd-e2e", "Open")

    # Step 1: has AX -> Haiku (:pixel).
    settle_receive({:step_model, "claude-haiku-5-5", :pixel, [], _})
    # Step 2: 1st nil AX retains baseline -> stays Haiku (:pixel); history has origin only.
    settle_receive({:step_model, "claude-haiku-5-5", :pixel, h2, [_, %{content: c2}]})
    assert h2 == [%{action: "open_url", outcome: "posted", url: "https://app.example.com:8443"}]
    refute c2 =~ ~r/user:sec|secret\/path|s3cr3t|frag/

    # Step 3: 2nd consecutive nil AX clears baseline -> stays on Haiku (:pixel).
    settle_receive({:step_model, "claude-haiku-5-5", :pixel, h3, [_, %{content: c3}]})
    assert [%{action: "open_url", url: "https://app.example.com:8443"}, %{action: "click"}] = h3
    refute c3 =~ ~r/user:sec|secret\/path|s3cr3t|frag/

    settle_receive({:event, ^pid, %{type: "done"}})
    Session.stop(pid)
    settle_receive({:event, ^pid, %{state: "stopped"}})
  end

  test "session + AdapterB stays on Haiku after pixel-changing scroll with unchanged AX and escalates when pixels stay identical" do
    alias SalixVoice.LiveControl.{Session, Supervisor}
    alias SystemsRuntime.Atomics

    defmodule ScrollE2EDevice do
      @behaviour SalixVoice.LiveControl.DevicePort
      @impl true
      def open(s, _), do: {:ok, s}
      @impl true
      def close(_), do: :ok
      @impl true
      def heartbeat(_), do: :ok

      @impl true
      def frame_req(s, _opts) do
        idx = Atomics.add_get(s.counter, 1, 1) - 1
        {:ok, Enum.at(s.frames, idx, List.last(s.frames))}
      end

      @impl true
      def act(_s, payload) do
        {:ok,
         %{
           "action_id" => payload.action_id,
           "outcome" => "posted",
           "post_action_ts_ms" => 10
         }}
      end
    end

    defmodule ScrollE2EModel do
      @behaviour SalixVoice.LiveControl.ModelAdapter
      defdelegate model_id(s), to: AdapterB
      defdelegate coord_space(s), to: AdapterB

      @impl true
      def next_action(s, _text, _f, _history) do
        space = coord_space(s)
        model = model_id(s)
        Proc.send(s.test, {:scroll_model, model, space, s.stuck})
        idx = Atomics.add_get(s.counter, 2, 1) - 1

        {:ok, Enum.at(s.actions, idx),
         %{model: model, coord_space: space, fallback: s.stuck >= 1}}
      end
    end

    button = %{
      "id" => 1,
      "role" => "button",
      "enabled" => true,
      "focused" => false,
      "label" => "Go",
      "rect_pt" => %{"x" => 10, "y" => 10, "width" => 20, "height" => 20}
    }

    base = %{
      "capture_ts_ms" => 100,
      "geom_gen" => 1,
      "active_window" => %{"window_id" => 7, "app_name" => "Safari"},
      "crop_origin_pt" => %{"x" => 0, "y" => 0},
      "crop_size_pt" => %{"width" => 100, "height" => 100},
      "image_width" => 100,
      "image_height" => 100,
      "secure_input" => false
    }

    unchanged = fn seq ->
      %{
        "v" => 1,
        "mode" => "unchanged",
        "base_seq" => seq - 1,
        "upsert" => [],
        "remove" => [],
        "truncated" => false
      }
    end

    frames = [
      Map.merge(base, %{
        "frame_seq" => 1,
        "jpeg_base64" => Base.encode64("scroll-1"),
        "ax" => %{
          "v" => 1,
          "mode" => "full",
          "base_seq" => nil,
          "upsert" => [button],
          "remove" => [],
          "truncated" => false
        }
      }),
      Map.merge(base, %{
        "frame_seq" => 2,
        "jpeg_base64" => Base.encode64("scroll-2"),
        "ax" => unchanged.(2)
      }),
      Map.merge(base, %{
        "frame_seq" => 3,
        "jpeg_base64" => Base.encode64("scroll-2"),
        "ax" => unchanged.(3)
      })
    ]

    scroll = %{"type" => "scroll", "x" => 50, "y" => 50, "dx" => 0, "dy" => 400}

    {:ok, pid} =
      Supervisor.start(%{
        test: Proc.self(),
        owner: Proc.self(),
        crop: "active_window",
        device: ScrollE2EDevice,
        model: ScrollE2EModel,
        frames: frames,
        actions: [scroll, scroll, %{"type" => "done", "say" => "Done"}],
        counter: Atomics.new(2, [])
      })

    settle_receive({:event, ^pid, %{type: "session.started"}})
    settle_receive({:event, ^pid, %{state: "idle"}})
    Session.command(pid, "cmd-scroll", "Scroll down")
    settle_receive({:scroll_model, "claude-haiku-5-5", :pixel, 0})
    settle_receive({:scroll_model, "claude-haiku-5-5", :pixel, 0})
    settle_receive({:scroll_model, "gpt-6.1-terra", :normalized_1000, 1})
    settle_receive({:event, ^pid, %{type: "done"}})
    Session.stop(pid)
    settle_receive({:event, ^pid, %{state: "stopped"}})
  end

  test "session + AdapterB stays on Haiku with stuck == 0 after pixel-changing type/key with unchanged AX" do
    alias SalixVoice.LiveControl.{Session, Supervisor}
    alias SystemsRuntime.Atomics

    defmodule TypeKeyE2EDevice do
      @behaviour SalixVoice.LiveControl.DevicePort
      @impl true
      def open(s, _), do: {:ok, s}
      @impl true
      def close(_), do: :ok
      @impl true
      def heartbeat(_), do: :ok

      @impl true
      def frame_req(s, _opts) do
        idx = Atomics.add_get(s.counter, 1, 1) - 1
        {:ok, Enum.at(s.frames, idx, List.last(s.frames))}
      end

      @impl true
      def act(_s, payload) do
        {:ok,
         %{
           "action_id" => payload.action_id,
           "outcome" => "posted",
           "post_action_ts_ms" => 10
         }}
      end
    end

    defmodule TypeKeyE2EModel do
      @behaviour SalixVoice.LiveControl.ModelAdapter
      defdelegate model_id(s), to: AdapterB
      defdelegate coord_space(s), to: AdapterB

      @impl true
      def next_action(s, _text, _f, history) do
        space = coord_space(s)
        model = model_id(s)
        Proc.send(s.test, {:type_key_step, model, space, s.stuck, List.last(history)})
        idx = Atomics.add_get(s.counter, 2, 1) - 1

        {:ok, Enum.at(s.actions, idx),
         %{model: model, coord_space: space, fallback: s.stuck >= 1}}
      end
    end

    button = %{
      "id" => 1,
      "role" => "button",
      "enabled" => true,
      "focused" => false,
      "label" => "Go",
      "rect_pt" => %{"x" => 10, "y" => 10, "width" => 20, "height" => 20}
    }

    base = %{
      "capture_ts_ms" => 100,
      "geom_gen" => 1,
      "active_window" => %{"window_id" => 7, "app_name" => "Safari"},
      "crop_origin_pt" => %{"x" => 0, "y" => 0},
      "crop_size_pt" => %{"width" => 100, "height" => 100},
      "image_width" => 100,
      "image_height" => 100,
      "secure_input" => false
    }

    unchanged = fn seq ->
      %{
        "v" => 1,
        "mode" => "unchanged",
        "base_seq" => seq - 1,
        "upsert" => [],
        "remove" => [],
        "truncated" => false
      }
    end

    frames = [
      Map.merge(base, %{
        "frame_seq" => 1,
        "jpeg_base64" => Base.encode64("tk-1"),
        "ax" => %{
          "v" => 1,
          "mode" => "full",
          "base_seq" => nil,
          "upsert" => [button],
          "remove" => [],
          "truncated" => false
        }
      }),
      Map.merge(base, %{
        "frame_seq" => 2,
        "jpeg_base64" => Base.encode64("tk-2"),
        "ax" => unchanged.(2)
      }),
      Map.merge(base, %{
        "frame_seq" => 3,
        "jpeg_base64" => Base.encode64("tk-3"),
        "ax" => unchanged.(3)
      }),
      Map.merge(base, %{
        "frame_seq" => 4,
        "jpeg_base64" => Base.encode64("tk-3"),
        "ax" => unchanged.(4)
      })
    ]

    actions = [
      %{"type" => "type", "text" => "hello", "submit" => false},
      %{"type" => "key", "key" => "cmd+k"},
      %{"type" => "key", "key" => "return"},
      %{"type" => "done", "say" => "Done"}
    ]

    {:ok, pid} =
      Supervisor.start(%{
        test: Proc.self(),
        owner: Proc.self(),
        crop: "active_window",
        device: TypeKeyE2EDevice,
        model: TypeKeyE2EModel,
        frames: frames,
        actions: actions,
        counter: Atomics.new(2, [])
      })

    settle_receive({:event, ^pid, %{type: "session.started"}})
    settle_receive({:event, ^pid, %{state: "idle"}})
    Session.command(pid, "cmd-type-key", "Type and press enter")
    settle_receive({:type_key_step, "claude-haiku-5-5", :pixel, 0, nil})

    settle_receive(
      {:type_key_step, "claude-haiku-5-5", :pixel, 0, %{action: "type", ax_change: "unchanged"}}
    )

    settle_receive(
      {:type_key_step, "claude-haiku-5-5", :pixel, 0, %{action: "key", ax_change: "unchanged"}}
    )

    settle_receive(
      {:type_key_step, "gpt-6.1-terra", :normalized_1000, 1,
       %{action: "key", ax_change: "unchanged"}}
    )

    settle_receive({:event, ^pid, %{type: "done"}})
    Session.stop(pid)
    settle_receive({:event, ^pid, %{state: "stopped"}})
  end

  test "ax_empty? routes directly to Terra unless explicit Haiku override, and Step-1 Haiku done re-checks Terra once (fail-open)" do
    {:ok, %{"tenant_id" => tenant}} = Tenants.create(%{"name" => "Example"})
    {:ok, %{"group_id" => group}} = Groups.create(%{"name" => "Example"}, tenant)
    platform = AccountPool.platform_tenant()

    {:ok, key} =
      AccountPool.create(platform, %{
        "credential_kind" => "provider_api_key",
        "source" => "openai",
        "api_key" => "sk-test-live-control-15b"
      })

    on_exit(fn -> AccountPool.delete(platform, key["id"], key["version"]) end)
    scope = %{tenant_id: tenant, group_id: group}

    resolve = fn
      %{"model" => "claude-haiku-5-5"}, ^tenant ->
        {:ok, %{"provider" => "anthropic", "protocol" => "anthropic"}}

      %{"model" => "gpt-6.1-terra"}, ^tenant ->
        {:ok, %{"provider" => "openai", "protocol" => "responses"}}
    end

    # 1) ax_empty?: true -> Terra (:normalized_1000, fallback: true); explicit Haiku override stays on Haiku.
    assert AdapterB.model_id(%{ax_empty?: true}) == "gpt-6.1-terra"
    assert AdapterB.coord_space(%{ax_empty?: true}) == :normalized_1000

    assert AdapterB.model_id(%{ax_empty?: true, model_override: "claude-haiku-5-5"}) ==
             "claude-haiku-5-5"

    assert AdapterB.model_id(%{ax_empty?: false}) == "claude-haiku-5-5"

    call_click = fn _, _space ->
      {:ok, %{"type" => "click", "x" => 10, "y" => 10}, %{elapsed_ms: 8}}
    end

    assert {:ok, %{"type" => "click"},
            %{model: "gpt-6.1-terra", coord_space: :normalized_1000, fallback: true}} =
             AdapterB.select(Map.put(scope, :ax_empty?, true), resolve, call_click)

    assert {:ok, %{"type" => "click"},
            %{model: "claude-haiku-5-5", coord_space: :pixel, fallback: false}} =
             AdapterB.select(
               Map.merge(scope, %{ax_empty?: true, model_override: "claude-haiku-5-5"}),
               resolve,
               call_click
             )

    assert {:ok, %{"type" => "click"},
            %{model: "gpt-6.1-terra", coord_space: :normalized_1000, fallback: false}} =
             AdapterB.select(
               Map.merge(scope, %{ax_empty?: true, model_override: "gpt-6.1-terra"}),
               resolve,
               call_click
             )

    # 2) Step-1 zero-action Haiku `done` re-checks Terra once and honestly accumulates prior_ms into model_ms.
    done = %{"type" => "done", "say" => "Not found"}
    terra_click = %{"type" => "click", "x" => 500, "y" => 500}

    recheck_call = fn
      _, :pixel ->
        Proc.send(Proc.self(), {:recheck, :pixel})
        {:ok, done, %{elapsed_ms: 9}}

      _, :normalized_1000 ->
        Proc.send(Proc.self(), {:recheck, :normalized_1000})
        {:ok, terra_click, %{elapsed_ms: 14}}
    end

    step1 = Map.merge(scope, %{step: 1, history: []})

    assert {:ok, ^terra_click,
            %{model: "gpt-6.1-terra", coord_space: :normalized_1000, fallback: true, model_ms: 23}} =
             AdapterB.select(step1, resolve, recheck_call)

    assert_received {:recheck, :pixel}
    assert_received {:recheck, :normalized_1000}
    refute_received {:recheck, _}

    # 3) Fail-open: when Terra fails (:unavailable, :model_response, billing refusal),
    # preserve Haiku's done response while honestly including failed re-check ms in model_ms.
    terra_down = fn
      %{"model" => "claude-haiku-5-5"}, ^tenant ->
        {:ok, %{"provider" => "anthropic", "protocol" => "anthropic"}}

      _, ^tenant ->
        SystemsClock.advance(21)
        {:error, :unavailable}
    end

    assert {:ok, ^done,
            %{model: "claude-haiku-5-5", coord_space: :pixel, fallback: false, model_ms: 30}} =
             AdapterB.select(step1, terra_down, recheck_call)

    assert_received {:recheck, :pixel}
    refute_received {:recheck, :normalized_1000}

    for terra_err <- [
          {:error, :model_response},
          {:error, :billing_owner_missing},
          {:error, {:billing_unavailable, %{}}}
        ] do
      failing_terra = fn
        _, :pixel ->
          Proc.send(Proc.self(), {:recheck, :pixel})
          {:ok, done, %{elapsed_ms: 9}}

        _, :normalized_1000 ->
          Proc.send(Proc.self(), {:recheck, :normalized_1000})
          SystemsClock.advance(21)
          terra_err
      end

      assert {:ok, ^done,
              %{model: "claude-haiku-5-5", coord_space: :pixel, fallback: false, model_ms: 30}} =
               AdapterB.select(step1, resolve, failing_terra)

      assert_received {:recheck, :pixel}
      assert_received {:recheck, :normalized_1000}
    end

    # 4) Speculation skips Terra recheck and marks recheck_pending: true;
    #    model_override == haiku, step > 1, history non-empty, or real actions skip recheck without recheck_pending.
    assert {:ok, ^done,
            %{
              model: "claude-haiku-5-5",
              coord_space: :pixel,
              fallback: false,
              recheck_pending: true
            }} = AdapterB.select(Map.put(step1, :speculating?, true), resolve, recheck_call)

    assert_received {:recheck, :pixel}
    refute_received {:recheck, :normalized_1000}

    for no_recheck <- [
          Map.put(step1, :model_override, "claude-haiku-5-5"),
          Map.put(step1, :step, 2),
          Map.put(step1, :history, [%{action: "click", outcome: "posted"}])
        ] do
      assert {:ok, ^done,
              %{model: "claude-haiku-5-5", coord_space: :pixel, fallback: false} = meta_no} =
               AdapterB.select(no_recheck, resolve, recheck_call)

      refute Map.has_key?(meta_no, :recheck_pending)
      assert_received {:recheck, :pixel}
      refute_received {:recheck, :normalized_1000}
    end

    assert {:ok, %{"type" => "click"}, %{model: "claude-haiku-5-5", fallback: false}} =
             AdapterB.select(step1, resolve, call_click)
  end

  test "AdapterB.messages includes recent_commands only when non-empty and never in system prompt" do
    base = %{"image_width" => 1280, "image_height" => 720, "jpeg_base64" => "ZnJhbWU="}

    recent = [
      %{actions: [%{action: "scroll", dx: 0, dy: 400, outcome: "posted"}], outcome: "done"}
    ]

    [sys_empty, user_empty] =
      AdapterB.messages(:pixel, "Click it", Map.put(base, :recent_commands, []), [])

    [%{"text" => t_empty}, _] = Jason.decode!(user_empty.content)
    data_empty = t_empty |> String.split("\n") |> List.last() |> Jason.decode!()
    refute Map.has_key?(data_empty, "recent_commands")
    refute sys_empty.content =~ "recent_commands"

    [sys, user] =
      AdapterB.messages(:pixel, "Scroll more", Map.put(base, :recent_commands, recent), [])

    refute sys.content =~ "recent_commands"
    [%{"text" => text}, _] = Jason.decode!(user.content)
    data = text |> String.split("\n") |> List.last() |> Jason.decode!()

    assert data["recent_commands"] == [
             %{
               "actions" => [
                 %{"action" => "scroll", "dx" => 0, "dy" => 400, "outcome" => "posted"}
               ],
               "outcome" => "done"
             }
           ]
  end

  defmodule FakeLiveAsr do
    def name, do: "fake_live"
    def retryable?(_), do: false

    def recognize(audio, emit, %{test: test} = cfg) do
      send(test, {:asr_started, self()})

      case cfg[:mode] do
        :fail_on_audio ->
          Enum.take(audio, 1)
          emit.(%{text: "half spoken", start_ms: 0, end_ms: 0, final: false})
          {:error, :refused}

        :fail_after_seal ->
          Enum.each(audio, fn _ ->
            emit.(%{text: "partial before fail", start_ms: 0, end_ms: 0, final: false})
          end)

          {:error, :refused}

        :silent ->
          Enum.each(audio, fn _ -> :ok end)
          :ok

        :empty_final ->
          Enum.each(audio, fn _ ->
            emit.(%{text: "partial before empty", start_ms: 0, end_ms: 0, final: false})
          end)

          emit.(%{text: "   ", start_ms: 0, end_ms: 0, final: true})
          :ok

        :hang_after_seal ->
          Enum.each(audio, fn _ ->
            emit.(%{text: "partial before hang", start_ms: 0, end_ms: 0, final: false})
          end)

          receive do
            :never -> :ok
          end

        _ ->
          bytes =
            Enum.reduce(audio, 0, fn pcm, acc ->
              acc = acc + byte_size(pcm)
              emit.(%{text: "open #{acc}", start_ms: 0, end_ms: 0, final: false})
              emit.(%{text: "open #{acc}", start_ms: 0, end_ms: 0, final: false})
              acc
            end)

          emit.(%{text: "  Open Settings #{bytes}  ", start_ms: 0, end_ms: 0, final: true})
          :ok
      end
    end
  end

  defp open_scope_with_key(created_by, extra) do
    {:ok, %{"tenant_id" => tenant}} = Tenants.create(%{"name" => "Test"})
    {:ok, %{"group_id" => group}} = Groups.create(%{"name" => "Test"}, tenant)
    attrs = %{"group_id" => group, "name" => "Router", "role" => "router"}
    {:ok, %{"agent_id" => agent}} = SalixAgent.Control.create(attrs, tenant)
    {:ok, _} = Groups.update(group, %{"router_agent_id" => agent})
    {:ok, key} = GroupApiKeys.create(group, tenant, %{"name" => "Test"}, created_by, "voice")
    on_exit(fn -> GroupApiKeys.delete(group, tenant, key["key_id"], "voice") end)

    scope =
      Map.merge(
        %{
          tenant_id: tenant,
          group_id: group,
          key_id: key["key_id"],
          device: Screen,
          model: Screen,
          test: Proc.self()
        },
        extra
      )

    {:ok, s} = Socket.init(scope)
    s
  end

  defp start_audio_json,
    do:
      Jason.encode!(%{
        type: "session.start",
        device_id: "test",
        environment: "desktop",
        audio: %{format: "pcm16_16k"}
      })

  defp start_text_json,
    do: Jason.encode!(%{type: "session.start", device_id: "test", environment: "desktop"})

  test "single-WS audio enforces member key, ASR availability, text fallback, and 2-socket per-member limit" do
    # 1) Non-member key cannot enable audio, leaves pid nil, and can fall back to text-only session.start.
    for creator <- ["tenant_api", "salix_admin"] do
      s = open_scope_with_key(creator, %{asr_provider: {FakeLiveAsr, %{test: Proc.self()}}})

      assert {:push, {:text, err}, %{pid: nil} = s} =
               Socket.handle_in({start_audio_json(), [opcode: :text]}, s)

      assert Jason.decode!(err)["code"] == "audio_unavailable"
      refute_received {:asr_started, _}

      assert {:ok, %{pid: pid, audio: nil} = started} =
               Socket.handle_in({start_text_json(), [opcode: :text]}, s)

      settle_receive({:event, ^pid, %{type: "session.started"}})
      assert {:stop, :normal, 1003, _} = Socket.handle_in({<<0, 0>>, [opcode: :binary]}, started)

      assert {:push, {:text, err2}, _} =
               Socket.handle_in(
                 {~s({"type":"audio.begin","command_id":"c1"}), [opcode: :text]},
                 started
               )

      assert Jason.decode!(err2)["code"] == "audio_unavailable"
      Socket.terminate(:normal, started)
    end

    # 2) Unavailable ASR provider rejects audio opt-in cleanly.
    uid = "comma_user:audio-member-#{Proc.unique_integer([:positive])}"
    s_no_asr = open_scope_with_key(uid, %{asr_provider: nil})

    assert {:push, {:text, err}, %{pid: nil}} =
             Socket.handle_in({start_audio_json(), [opcode: :text]}, s_no_asr)

    assert Jason.decode!(err)["code"] == "audio_unavailable"

    # 3) Per-member concurrent limit is 2 audio sockets; 3rd returns audio_limit until one terminates.
    provider = {FakeLiveAsr, %{test: Proc.self()}}
    s1 = open_scope_with_key(uid, %{asr_provider: provider})
    s2 = open_scope_with_key(uid, %{asr_provider: provider})
    s3 = open_scope_with_key(uid, %{asr_provider: provider})

    assert {:ok, %{pid: p1} = a1} = Socket.handle_in({start_audio_json(), [opcode: :text]}, s1)
    settle_receive({:event, ^p1, %{type: "session.started"}})
    settle_receive({:asr_started, _})

    assert {:ok, %{pid: p2} = a2} = Socket.handle_in({start_audio_json(), [opcode: :text]}, s2)
    settle_receive({:event, ^p2, %{type: "session.started"}})
    settle_receive({:asr_started, _})

    assert {:push, {:text, lim}, %{pid: nil}} =
             Socket.handle_in({start_audio_json(), [opcode: :text]}, s3)

    assert Jason.decode!(lim)["code"] == "audio_limit"

    Socket.terminate(:normal, a1)
    assert {:ok, %{pid: p3} = a3} = Socket.handle_in({start_audio_json(), [opcode: :text]}, s3)
    settle_receive({:event, ^p3, %{type: "session.started"}})
    settle_receive({:asr_started, _})

    Socket.terminate(:normal, a2)
    Socket.terminate(:normal, a3)
  end

  test "single-WS audio streams partials to prefetch, seals final directly to Session.command, rotates standby, and logs zero PII" do
    uid = "comma_user:stream-#{Proc.unique_integer([:positive])}"
    s0 = open_scope_with_key(uid, %{asr_provider: {FakeLiveAsr, %{test: Proc.self()}}})

    log =
      ExUnit.CaptureLog.capture_log([level: :debug], fn ->
        assert {:ok, %{pid: pid} = s} =
                 Socket.handle_in({start_audio_json(), [opcode: :text]}, s0)

        settle_receive({:event, ^pid, %{type: "session.started"}})
        settle_receive({:event, ^pid, %{state: "idle"}})
        settle_receive({:asr_started, _})
        first_standby = s.audio.standby.seg

        # Idle standby rotates at 10_000 ms.
        ref = s.audio.standby.timer
        settle_after(10_000)
        assert_received {:timeout, ^ref, {:rotate_standby, ^first_standby}}
        assert {:ok, s} = Socket.handle_info({:timeout, ref, {:rotate_standby, first_standby}}, s)
        refute s.audio.standby.seg == first_standby
        settle_receive({:asr_started, _})

        # Binary PCM outside audio.begin is ignored; odd-length or >16384 B closes with 1003.
        assert {:ok, s} = Socket.handle_in({<<0, 0, 0, 0>>, [opcode: :binary]}, s)
        assert {:stop, :normal, 1003, _} = Socket.handle_in({<<1, 2, 3>>, [opcode: :binary]}, s)

        assert {:stop, :normal, 1003, _} =
                 Socket.handle_in({:binary.copy(<<0>>, 16_386), [opcode: :binary]}, s)

        # audio.begin binds standby segment; quiet/zero PCM passes directly (no Segmenter 180 gate).
        assert {:ok, s} =
                 Socket.handle_in(
                   {~s({"type":"audio.begin","command_id":"cmd-1"}), [opcode: :text]},
                   s
                 )

        active_seg = s.audio.active.seg
        pcm = :binary.copy(<<0, 0>>, 320)
        assert {:ok, s} = Socket.handle_in({pcm, [opcode: :binary]}, s)

        # Unsealed {:final, ...} before audio.end MUST be ignored and never execute.
        assert {:ok, s} = Socket.handle_info({:final, active_seg, %{text: "unsealed"}}, s)
        refute_received {:prompt, _}

        # Deduplicated partial reaches client and feeds Session.prefetch in-process.
        settle_receive({:interim, ^active_seg, %{text: "open 640"} = r1})
        assert {:push, {:text, p_json}, s} = Socket.handle_info({:interim, active_seg, r1}, s)

        assert Jason.decode!(p_json) == %{
                 "type" => "transcript.partial",
                 "command_id" => "cmd-1",
                 "text" => "open 640"
               }

        settle_receive({:interim, ^active_seg, %{text: "open 640"} = r2})
        assert {:ok, s} = Socket.handle_info({:interim, active_seg, r2}, s)
        settle_receive({:prompt, [_, %{content: pref_content}]})
        assert pref_content =~ "open 640"
        settle_receive({:prompt, _})

        # audio.end seals active segment and pre-warms next standby.
        assert {:ok, s} =
                 Socket.handle_in(
                   {~s({"type":"audio.end","command_id":"cmd-1"}), [opcode: :text]},
                   s
                 )

        assert s.audio.standby != nil
        settle_receive({:asr_started, _})

        # Final delivers transcript.final and invokes Session.command directly (0ms).
        settle_receive({:final, ^active_seg, %{text: _} = fin})
        assert {:push, {:text, f_json}, s} = Socket.handle_info({:final, active_seg, fin}, s)

        assert Jason.decode!(f_json) == %{
                 "type" => "transcript.final",
                 "command_id" => "cmd-1",
                 "text" => "Open Settings 640"
               }

        settle_receive({:prompt, [_, %{content: cmd_content}]})
        assert cmd_content =~ "Open Settings 640"
        settle_receive({:prompt, _})
        settle_receive({:event, ^pid, %{type: "done", command_id: "cmd-1"}})
        Socket.terminate(:normal, s)
      end)

    refute log =~ ~r/open 640|Open Settings 640/i
  end

  test "single-WS audio never executes failed, empty, timed-out, cancelled, or superseded partials and enforces total byte cap" do
    uid = "comma_user:safety-#{Proc.unique_integer([:positive])}"
    pcm = :binary.copy(<<1, 0>>, 64)

    # 1) ASR failure during active, failure after seal, silent exit, empty final, and seal timeout.
    for {mode, expected_code} <- [
          {:fail_on_audio, "asr_failed"},
          {:fail_after_seal, "asr_failed"},
          {:silent, "empty_transcript"},
          {:empty_final, "empty_transcript"},
          {:hang_after_seal, "asr_failed"}
        ] do
      s0 =
        open_scope_with_key(uid, %{asr_provider: {FakeLiveAsr, %{test: Proc.self(), mode: mode}}})

      assert {:ok, %{pid: pid} = s} = Socket.handle_in({start_audio_json(), [opcode: :text]}, s0)
      settle_receive({:event, ^pid, %{type: "session.started"}})
      settle_receive({:asr_started, _})

      assert {:ok, s} =
               Socket.handle_in(
                 {~s({"type":"audio.begin","command_id":"c-#{mode}"}), [opcode: :text]},
                 s
               )

      seg = s.audio.active.seg
      assert {:ok, s} = Socket.handle_in({pcm, [opcode: :binary]}, s)

      s =
        if mode == :fail_on_audio do
          settle_receive({:DOWN, _, :process, ^seg, reason})

          assert {:push, {:text, err}, s} =
                   Socket.handle_info({:DOWN, nil, :process, seg, reason}, s)

          assert Jason.decode!(err) == %{
                   "type" => "transcript.error",
                   "command_id" => "c-#{mode}",
                   "code" => expected_code
                 }

          assert s.audio.standby != nil
          settle_receive({:asr_started, _})
          s
        else
          assert {:ok, s} =
                   Socket.handle_in(
                     {~s({"type":"audio.end","command_id":"c-#{mode}"}), [opcode: :text]},
                     s
                   )

          settle_receive({:asr_started, _})

          case mode do
            :hang_after_seal ->
              ref = s.audio.sealed.timer
              settle_after(15_000)
              assert_received {:timeout, ^ref, {:seal_timeout, ^seg}}

              assert {:push, {:text, err}, s} =
                       Socket.handle_info({:timeout, ref, {:seal_timeout, seg}}, s)

              assert Jason.decode!(err)["code"] == expected_code
              s

            :empty_final ->
              settle_receive({:final, ^seg, fin})
              assert {:push, {:text, err}, s} = Socket.handle_info({:final, seg, fin}, s)
              assert Jason.decode!(err)["code"] == expected_code
              s

            _ ->
              settle_receive({:DOWN, _, :process, ^seg, reason})

              assert {:push, {:text, err}, s} =
                       Socket.handle_info({:DOWN, nil, :process, seg, reason}, s)

              assert Jason.decode!(err)["code"] == expected_code
              s
          end
        end

      # Session stays alive and never executed any partial as a command.
      assert Proc.alive?(pid)
      refute_received {:event, ^pid, %{type: "done"}}
      Socket.terminate(:normal, s)
    end

    # 2) Un-ended audio.begin superseded by new audio.begin + audio.cancel never execute; byte cap closes 4009.
    s0 = open_scope_with_key(uid, %{asr_provider: {FakeLiveAsr, %{test: Proc.self()}}})
    assert {:ok, %{pid: pid} = s} = Socket.handle_in({start_audio_json(), [opcode: :text]}, s0)
    settle_receive({:event, ^pid, %{type: "session.started"}})
    settle_receive({:asr_started, _})

    assert {:ok, s} =
             Socket.handle_in({~s({"type":"audio.begin","command_id":"old"}), [opcode: :text]}, s)

    old_seg = s.audio.active.seg
    assert {:ok, s} = Socket.handle_in({pcm, [opcode: :binary]}, s)

    assert {:ok, s} =
             Socket.handle_in({~s({"type":"audio.begin","command_id":"new"}), [opcode: :text]}, s)

    settle()
    refute Proc.alive?(old_seg)
    new_seg = s.audio.active.seg

    assert {:ok, s} =
             Socket.handle_in(
               {~s({"type":"audio.cancel","command_id":"new"}), [opcode: :text]},
               s
             )

    settle()
    refute Proc.alive?(new_seg)
    assert s.audio.standby != nil
    refute_received {:event, ^pid, %{type: "done"}}

    # Total audio byte cap (10 min = 19_200_000 B) emits transcript.error audio_limit and closes 4009.
    assert {:ok, s} =
             Socket.handle_in({~s({"type":"audio.begin","command_id":"cap"}), [opcode: :text]}, s)

    s_near_cap = put_in(s.audio.bytes, 10 * 60 * 32_000 - 4)

    assert {:stop, :normal, 4009, [{:text, cap_err}], %{audio: nil} = s_stopped} =
             Socket.handle_in({<<0, 0, 0, 0, 0, 0>>, [opcode: :binary]}, s_near_cap)

    assert Jason.decode!(cap_err) == %{
             "type" => "transcript.error",
             "command_id" => "cap",
             "code" => "audio_limit"
           }

    Socket.terminate(:normal, s_stopped)
  end

  test "user.cancel drops sealed audio so late finals never execute, standby stops rotating at 30s idle, and superseded/oversized transcripts fail closed" do
    uid = "comma_user:nb-hardening-#{Proc.unique_integer([:positive])}"
    pcm = :binary.copy(<<1, 0>>, 64)

    # 1) audio.end -> user.cancel -> late {:final} never triggers Session.command, and standby stays ready.
    s0 =
      open_scope_with_key(uid, %{
        asr_provider: {FakeLiveAsr, %{test: Proc.self(), mode: :hang_after_seal}}
      })

    assert {:ok, %{pid: pid} = s} = Socket.handle_in({start_audio_json(), [opcode: :text]}, s0)
    settle_receive({:event, ^pid, %{type: "session.started"}})
    settle_receive({:asr_started, _})

    assert {:ok, s} =
             Socket.handle_in(
               {~s({"type":"audio.begin","command_id":"c-cancel"}), [opcode: :text]},
               s
             )

    sealed_seg = s.audio.active.seg
    assert {:ok, s} = Socket.handle_in({pcm, [opcode: :binary]}, s)

    assert {:ok, s} =
             Socket.handle_in(
               {~s({"type":"audio.end","command_id":"c-cancel"}), [opcode: :text]},
               s
             )

    settle_receive({:asr_started, _})
    assert {:ok, s} = Socket.handle_in({~s({"type":"user.cancel"}), [opcode: :text]}, s)
    assert s.audio.sealed == nil and s.audio.active == nil and s.audio.standby != nil
    assert {:ok, s} = Socket.handle_info({:final, sealed_seg, %{text: "Late command"}}, s)
    settle()
    refute_received {:event, ^pid, %{type: "done"}}

    # 2) Superseded sealed utterance emits `superseded` (not `asr_failed`); >4096 B interim/final are rejected.
    assert {:ok, s} =
             Socket.handle_in({~s({"type":"audio.begin","command_id":"s1"}), [opcode: :text]}, s)

    assert {:ok, s} =
             Socket.handle_in({~s({"type":"audio.end","command_id":"s1"}), [opcode: :text]}, s)

    settle_receive({:asr_started, _})

    assert {:ok, s} =
             Socket.handle_in({~s({"type":"audio.begin","command_id":"s2"}), [opcode: :text]}, s)

    s2_seg = s.audio.active.seg
    oversized = String.duplicate("a", 4097)
    assert {:ok, s} = Socket.handle_info({:interim, s2_seg, %{text: oversized}}, s)

    assert {:push, {:text, sup_json}, s} =
             Socket.handle_in({~s({"type":"audio.end","command_id":"s2"}), [opcode: :text]}, s)

    assert Jason.decode!(sup_json) == %{
             "type" => "transcript.error",
             "command_id" => "s1",
             "code" => "superseded"
           }

    settle_receive({:asr_started, _})

    assert {:push, {:text, too_long}, s} =
             Socket.handle_info({:final, s2_seg, %{text: oversized}}, s)

    assert Jason.decode!(too_long) == %{
             "type" => "transcript.error",
             "command_id" => "s2",
             "code" => "asr_failed"
           }

    settle()
    refute_received {:event, ^pid, %{type: "done"}}
    Socket.terminate(:normal, s)

    # 3) Standby rotates at 10s and 20s, drops at 30s idle, and a subsequent audio.begin cold-starts cleanly.
    s1 = open_scope_with_key(uid, %{asr_provider: {FakeLiveAsr, %{test: Proc.self()}}})
    assert {:ok, %{pid: pid2} = s} = Socket.handle_in({start_audio_json(), [opcode: :text]}, s1)
    settle_receive({:event, ^pid2, %{type: "session.started"}})
    settle_receive({:asr_started, _})

    s =
      Enum.reduce(1..2, s, fn _, s ->
        %{seg: seg, timer: ref} = s.audio.standby
        settle_after(10_000)
        assert_received {:timeout, ^ref, {:rotate_standby, ^seg}}
        assert {:ok, s} = Socket.handle_info({:timeout, ref, {:rotate_standby, seg}}, s)
        assert s.audio.standby != nil
        settle_receive({:asr_started, _})
        s
      end)

    %{seg: seg3, timer: ref3} = s.audio.standby
    settle_after(10_000)
    assert_received {:timeout, ^ref3, {:rotate_standby, ^seg3}}
    assert {:ok, s} = Socket.handle_info({:timeout, ref3, {:rotate_standby, seg3}}, s)
    assert s.audio.standby == nil

    # Cold-start on audio.begin works and delivers final -> Session.command.
    assert {:ok, s} =
             Socket.handle_in(
               {~s({"type":"audio.begin","command_id":"cold-1"}), [opcode: :text]},
               s
             )

    cold_seg = s.audio.active.seg
    assert s.audio.standby_rotations == 0
    assert {:ok, s} = Socket.handle_in({pcm, [opcode: :binary]}, s)

    assert {:ok, s} =
             Socket.handle_in(
               {~s({"type":"audio.end","command_id":"cold-1"}), [opcode: :text]},
               s
             )

    settle_receive({:final, ^cold_seg, fin})
    assert {:push, {:text, fin_json}, s} = Socket.handle_info({:final, cold_seg, fin}, s)
    assert Jason.decode!(fin_json)["type"] == "transcript.final"
    settle_receive({:event, ^pid2, %{type: "done", command_id: "cold-1"}})
    Socket.terminate(:normal, s)
  end

  test "effect_changed: false on non-scroll pointers escalates to Terra, respects Haiku override, skips scroll, and resets after effect_changed: true" do
    alias SalixVoice.LiveControl.{Session, Supervisor}
    alias SystemsRuntime.Atomics

    defmodule EffectDevice do
      @behaviour SalixVoice.LiveControl.DevicePort
      @impl true
      def open(s, _), do: {:ok, s}
      @impl true
      def close(_), do: :ok
      @impl true
      def heartbeat(_), do: :ok

      @impl true
      def frame_req(s, _opts) do
        idx = Atomics.add_get(s.counter, 1, 1) - 1
        {:ok, Enum.at(s.frames, idx, List.last(s.frames))}
      end

      @impl true
      def act(s, payload) do
        idx = Atomics.add_get(s.counter, 3, 1) - 1
        r = Enum.at(s.receipts, idx)
        {:ok, Map.put(r, "action_id", payload.action_id)}
      end
    end

    defmodule EffectModel do
      @behaviour SalixVoice.LiveControl.ModelAdapter
      defdelegate model_id(s), to: AdapterB
      defdelegate coord_space(s), to: AdapterB

      @impl true
      def next_action(s, _text, _f, history) do
        space = coord_space(s)
        model = model_id(s)
        fallback = space != :pixel and s[:model_override] != "gpt-6.1-terra"
        Proc.send(s.test, {:eff_step, model, space, s[:no_effect?], List.last(history)})
        idx = Atomics.add_get(s.counter, 2, 1) - 1
        {:ok, Enum.at(s.actions, idx), %{model: model, coord_space: space, fallback: fallback}}
      end
    end

    # Direct AdapterB routing contract for no_effect? + model_override.
    assert AdapterB.model_id(%{no_effect?: true}) == "gpt-6.1-terra"
    assert AdapterB.coord_space(%{no_effect?: true}) == :normalized_1000

    assert AdapterB.model_id(%{no_effect?: true, model_override: "claude-haiku-5-5"}) ==
             "claude-haiku-5-5"

    assert AdapterB.model_id(%{no_effect?: false}) == "claude-haiku-5-5"

    base = %{
      "capture_ts_ms" => 100,
      "geom_gen" => 1,
      "active_window" => %{"window_id" => 7, "app_name" => "Safari"},
      "crop_origin_pt" => %{"x" => 0, "y" => 0},
      "crop_size_pt" => %{"width" => 100, "height" => 100},
      "image_width" => 100,
      "image_height" => 100,
      "secure_input" => false
    }

    frames =
      for {seq, tag} <- [{1, "e1"}, {2, "e2"}, {3, "e3"}] do
        Map.merge(base, %{"frame_seq" => seq, "jpeg_base64" => Base.encode64(tag)})
      end

    posted = fn eff ->
      %{"outcome" => "posted", "post_action_ts_ms" => 10, "effect_changed" => eff}
    end

    click = %{"type" => "click", "x" => 50, "y" => 50}
    scroll = %{"type" => "scroll", "x" => 50, "y" => 50, "dx" => 0, "dy" => 200}
    done = %{"type" => "done", "say" => "Done"}

    run = fn opts ->
      {:ok, pid} =
        Supervisor.start(
          Map.merge(
            %{
              test: Proc.self(),
              owner: Proc.self(),
              crop: "active_window",
              device: EffectDevice,
              model: EffectModel,
              frames: frames,
              counter: Atomics.new(3, [])
            },
            opts
          )
        )

      settle_receive({:event, ^pid, %{type: "session.started"}})
      settle_receive({:event, ^pid, %{state: "idle"}})
      Session.command(pid, "cmd-eff", "Click target")
      pid
    end

    # 1) Default route: click with effect_changed: false -> Step 2 escalates to Terra; effect_changed: true -> Step 3 resets no_effect? and returns to Haiku.
    p1 = run.(%{actions: [click, click, done], receipts: [posted.(false), posted.(true)]})
    settle_receive({:eff_step, "claude-haiku-5-5", :pixel, false, nil})
    settle_receive({:eff_step, "gpt-6.1-terra", :normalized_1000, true, %{effect_changed: false}})
    settle_receive({:eff_step, "claude-haiku-5-5", :pixel, false, %{effect_changed: true}})
    settle_receive({:event, ^p1, %{type: "done"}})
    Session.stop(p1)
    settle_receive({:event, ^p1, %{state: "stopped"}})

    # 2) Explicit Haiku override: stays on Haiku even when click returns effect_changed: false.
    p2 =
      run.(%{
        model_override: "claude-haiku-5-5",
        actions: [click, done],
        receipts: [posted.(false)]
      })

    settle_receive({:eff_step, "claude-haiku-5-5", :pixel, false, nil})
    settle_receive({:eff_step, "claude-haiku-5-5", :pixel, true, %{effect_changed: false}})
    settle_receive({:event, ^p2, %{type: "done"}})
    Session.stop(p2)
    settle_receive({:event, ^p2, %{state: "stopped"}})

    # 3) Scroll returning effect_changed: false records history without escalating to Terra.
    p3 = run.(%{actions: [scroll, done], receipts: [posted.(false)]})
    settle_receive({:eff_step, "claude-haiku-5-5", :pixel, false, nil})

    settle_receive(
      {:eff_step, "claude-haiku-5-5", :pixel, false, %{action: "scroll", effect_changed: false}}
    )

    settle_receive({:event, ^p3, %{type: "done"}})
    Session.stop(p3)
    settle_receive({:event, ^p3, %{state: "stopped"}})
  end

  test "live_control.asr logs zero-PII latency, standby hit, and match telemetry across all outcomes" do
    uid = "comma_user:pii-user-#{Proc.unique_integer([:positive])}"

    s0 =
      open_scope_with_key(uid, %{
        asr_provider: {FakeLiveAsr, %{test: Proc.self(), mode: :hang_after_seal}}
      })

    begin_cmd = fn s, cid ->
      {:ok, s} =
        Socket.handle_in(
          {Jason.encode!(%{type: "audio.begin", command_id: cid}), [opcode: :text]},
          s
        )

      s
    end

    end_cmd = fn s, cid ->
      {:ok, s} =
        Socket.handle_in(
          {Jason.encode!(%{type: "audio.end", command_id: cid}), [opcode: :text]},
          s
        )

      settle_receive({:asr_started, _})
      s
    end

    log =
      ExUnit.CaptureLog.capture_log([level: :info], fn ->
        assert {:ok, %{pid: pid} = s} =
                 Socket.handle_in({start_audio_json(), [opcode: :text]}, s0)

        settle_receive({:event, ^pid, %{type: "session.started"}})
        settle_receive({:asr_started, _})

        # 1) final with standby_hit=true, deduped interims, punctuation/case diff -> exact=false, norm=true.
        s = begin_cmd.(s, "pii-cmd-norm")
        seg1 = s.audio.active.seg
        SystemsClock.advance(45)
        assert {:push, _, s} = Socket.handle_info({:interim, seg1, %{text: "Open Tab"}}, s)
        SystemsClock.advance(30)
        assert {:ok, s} = Socket.handle_info({:interim, seg1, %{text: "Open Tab"}}, s)
        SystemsClock.advance(25)
        assert {:push, _, s} = Socket.handle_info({:interim, seg1, %{text: "打开 设置"}}, s)
        s = end_cmd.(s, "pii-cmd-norm")
        SystemsClock.advance(80)
        assert {:push, _, s} = Socket.handle_info({:final, seg1, %{text: "打开设置！"}}, s)
        settle_receive({:event, ^pid, %{type: "done", command_id: "pii-cmd-norm"}})

        # 2) final with exact_match=true, norm_match=true.
        s = begin_cmd.(s, "pii-cmd-exact")
        seg2 = s.audio.active.seg
        SystemsClock.advance(12)
        assert {:push, _, s} = Socket.handle_info({:interim, seg2, %{text: "Click Save"}}, s)
        s = end_cmd.(s, "pii-cmd-exact")
        SystemsClock.advance(18)
        assert {:push, _, s} = Socket.handle_info({:final, seg2, %{text: "Click Save"}}, s)
        settle_receive({:event, ^pid, %{type: "done", command_id: "pii-cmd-exact"}})

        # 3) final with 3rd-pass rewrite -> exact_match=false, norm_match=false.
        s = begin_cmd.(s, "pii-cmd-rewrite")
        seg3 = s.audio.active.seg
        SystemsClock.advance(20)
        assert {:push, _, s} = Socket.handle_info({:interim, seg3, %{text: "open mail"}}, s)
        s = end_cmd.(s, "pii-cmd-rewrite")
        SystemsClock.advance(55)
        assert {:push, _, s} = Socket.handle_info({:final, seg3, %{text: "open calendar"}}, s)
        settle_receive({:event, ^pid, %{type: "done", command_id: "pii-cmd-rewrite"}})

        # 4) standby DOWN logs nothing and never auto-restarts (no storm); next audio.begin cold-starts (standby_hit=false) with no interims.
        standby_seg = s.audio.standby.seg
        assert {:ok, s} = Socket.handle_info({:DOWN, nil, :process, standby_seg, :killed}, s)
        assert s.audio.standby == nil
        settle()
        refute_received {:asr_started, _}
        s = begin_cmd.(s, "pii-cmd-cold")
        settle_receive({:asr_started, _})
        seg4 = s.audio.active.seg
        s = end_cmd.(s, "pii-cmd-cold")
        SystemsClock.advance(33)
        assert {:push, _, s} = Socket.handle_info({:final, seg4, %{text: "scroll down"}}, s)
        settle_receive({:event, ^pid, %{type: "done", command_id: "pii-cmd-cold"}})

        # 5) empty_transcript (blank final) and too_long (>4096 B final).
        s = begin_cmd.(s, "pii-cmd-empty")
        seg5 = s.audio.active.seg
        s = end_cmd.(s, "pii-cmd-empty")
        SystemsClock.advance(11)
        assert {:push, _, s} = Socket.handle_info({:final, seg5, %{text: "   "}}, s)

        s = begin_cmd.(s, "pii-cmd-long")
        seg6 = s.audio.active.seg
        s = end_cmd.(s, "pii-cmd-long")
        SystemsClock.advance(14)

        assert {:push, _, s} =
                 Socket.handle_info({:final, seg6, %{text: String.duplicate("x", 4097)}}, s)

        # 6) asr_failed on active DOWN (seal_to_final_ms=nil) auto-recovers standby so next utterance hits standby_hit=true; empty_transcript on sealed normal DOWN.
        s = begin_cmd.(s, "pii-cmd-down-active")
        seg7 = s.audio.active.seg
        assert s.audio.standby == nil
        SystemsClock.advance(25)
        assert {:push, _, s} = Socket.handle_info({:interim, seg7, %{text: "halfway"}}, s)
        assert {:push, _, s} = Socket.handle_info({:DOWN, nil, :process, seg7, :crashed}, s)
        assert s.audio.standby != nil
        assert s.audio.standby_rotations == 0
        settle_receive({:asr_started, _})

        s = begin_cmd.(s, "pii-cmd-down-sealed")
        seg8 = s.audio.active.seg
        s = end_cmd.(s, "pii-cmd-down-sealed")
        SystemsClock.advance(19)
        assert {:push, _, s} = Socket.handle_info({:DOWN, nil, :process, seg8, :normal}, s)

        # 7) seal_timeout after 15_000 ms.
        s = begin_cmd.(s, "pii-cmd-timeout")
        seg9 = s.audio.active.seg
        s = end_cmd.(s, "pii-cmd-timeout")
        ref = s.audio.sealed.timer
        settle_after(15_000)
        assert_received {:timeout, ^ref, {:seal_timeout, ^seg9}}
        assert {:push, _, s} = Socket.handle_info({:timeout, ref, {:seal_timeout, seg9}}, s)

        # 8) punctuation-only draft & final never falsely report norm_match=true (nil == nil).
        s = begin_cmd.(s, "pii-cmd-punct")
        seg10 = s.audio.active.seg
        SystemsClock.advance(10)
        assert {:push, _, s} = Socket.handle_info({:interim, seg10, %{text: "..."}}, s)
        s = end_cmd.(s, "pii-cmd-punct")
        SystemsClock.advance(22)
        assert {:push, _, s} = Socket.handle_info({:final, seg10, %{text: "???"}}, s)
        settle_receive({:event, ^pid, %{type: "done", command_id: "pii-cmd-punct"}})

        # 9) superseded sealed utterance logs outcome=superseded; audio.cancel emits no live_control.asr.
        s = begin_cmd.(s, "pii-cmd-sup-old")
        s = end_cmd.(s, "pii-cmd-sup-old")
        SystemsClock.advance(40)
        s = begin_cmd.(s, "pii-cmd-sup-new")

        assert {:push, {:text, sup_ev}, s} =
                 Socket.handle_in(
                   {~s({"type":"audio.end","command_id":"pii-cmd-sup-new"}), [opcode: :text]},
                   s
                 )

        assert Jason.decode!(sup_ev)["code"] == "superseded"
        settle_receive({:asr_started, _})

        assert {:ok, s} =
                 Socket.handle_in(
                   {~s({"type":"audio.cancel","command_id":"pii-cmd-sup-new"}), [opcode: :text]},
                   s
                 )

        Socket.terminate(:normal, s)
      end)

    asr_lines =
      log
      |> String.split("\n")
      |> Enum.filter(&String.contains?(&1, "live_control.asr"))

    assert length(asr_lines) == 11

    assert Enum.at(asr_lines, 0) =~
             "live_control.asr outcome=final standby_hit=true first_interim_ms=45 seal_to_final_ms=80 interim_count=2 exact_match=false norm_match=true"

    assert Enum.at(asr_lines, 1) =~
             "live_control.asr outcome=final standby_hit=true first_interim_ms=12 seal_to_final_ms=18 interim_count=1 exact_match=true norm_match=true"

    assert Enum.at(asr_lines, 2) =~
             "live_control.asr outcome=final standby_hit=true first_interim_ms=20 seal_to_final_ms=55 interim_count=1 exact_match=false norm_match=false"

    assert Enum.at(asr_lines, 3) =~
             "live_control.asr outcome=final standby_hit=false first_interim_ms=nil seal_to_final_ms=33 interim_count=0 exact_match=nil norm_match=nil"

    assert Enum.at(asr_lines, 4) =~
             "live_control.asr outcome=empty_transcript standby_hit=true first_interim_ms=nil seal_to_final_ms=11 interim_count=0 exact_match=nil norm_match=nil"

    assert Enum.at(asr_lines, 5) =~
             "live_control.asr outcome=too_long standby_hit=true first_interim_ms=nil seal_to_final_ms=14 interim_count=0 exact_match=nil norm_match=nil"

    assert Enum.at(asr_lines, 6) =~
             "live_control.asr outcome=asr_failed standby_hit=true first_interim_ms=25 seal_to_final_ms=nil interim_count=1 exact_match=nil norm_match=nil"

    assert Enum.at(asr_lines, 7) =~
             "live_control.asr outcome=empty_transcript standby_hit=true first_interim_ms=nil seal_to_final_ms=19 interim_count=0 exact_match=nil norm_match=nil"

    assert Enum.at(asr_lines, 8) =~
             "live_control.asr outcome=seal_timeout standby_hit=true first_interim_ms=nil seal_to_final_ms=15000 interim_count=0 exact_match=nil norm_match=nil"

    assert Enum.at(asr_lines, 9) =~
             "live_control.asr outcome=final standby_hit=true first_interim_ms=10 seal_to_final_ms=22 interim_count=1 exact_match=false norm_match=false"

    assert Enum.at(asr_lines, 10) =~
             "live_control.asr outcome=superseded standby_hit=true first_interim_ms=nil seal_to_final_ms=40 interim_count=0 exact_match=nil norm_match=nil"

    # Zero-PII hard invariant: no transcript text, command_id, uid, group_id, or tenant_id in ASR logs.
    asr_log = Enum.join(asr_lines, "\n")

    refute asr_log =~
             ~r/pii-cmd|pii-user|Open Tab|打开|Click Save|open mail|open calendar|scroll down|halfway|xxxx/i

    refute asr_log =~ s0.group_id
    refute asr_log =~ s0.tenant_id
  end

  test "speculation skips Terra done-recheck, per-step Terra returns to Haiku, and Haiku failures stay sticky" do
    alias SalixVoice.LiveControl.{Session, Supervisor}
    alias SystemsRuntime.Atomics

    defmodule RouteDevice do
      @behaviour SalixVoice.LiveControl.DevicePort
      @impl true
      def open(s, _), do: {:ok, s}
      @impl true
      def close(_), do: :ok
      @impl true
      def heartbeat(_), do: :ok
      @impl true
      def frame_req(s, _),
        do: {:ok, Enum.at(s.frames, Atomics.add_get(s.counter, 1, 1) - 1, List.last(s.frames))}

      @impl true
      def act(_, p),
        do: {:ok, %{"action_id" => p.action_id, "outcome" => "posted", "post_action_ts_ms" => 10}}
    end

    defmodule RouteModel do
      @behaviour SalixVoice.LiveControl.ModelAdapter
      defdelegate model_id(s), to: AdapterB
      defdelegate coord_space(s), to: AdapterB

      @impl true
      def next_action(s, text, _f, _history) do
        AdapterB.select(s, s.resolve, fn _llm, space ->
          Proc.send(s.test, {:route_call, s.step, space, s[:speculating?] == true, text})
          s.call.(s, space, text)
        end)
      end
    end

    {:ok, %{"tenant_id" => tenant}} = Tenants.create(%{"name" => "Example"})
    {:ok, %{"group_id" => group}} = Groups.create(%{"name" => "Example"}, tenant)
    platform = AccountPool.platform_tenant()

    {:ok, key} =
      AccountPool.create(platform, %{
        "credential_kind" => "provider_api_key",
        "source" => "openai",
        "api_key" => "sk-test-live-control-19a"
      })

    on_exit(fn -> AccountPool.delete(platform, key["id"], key["version"]) end)

    ok_resolve = fn
      %{"model" => "claude-haiku-5-5"}, ^tenant ->
        {:ok, %{"provider" => "anthropic", "protocol" => "anthropic"}}

      %{"model" => "gpt-6.1-terra"}, ^tenant ->
        {:ok, %{"provider" => "openai", "protocol" => "responses"}}
    end

    btn = %{
      "id" => 1,
      "role" => "button",
      "enabled" => true,
      "focused" => false,
      "label" => "OK",
      "rect_pt" => %{"x" => 10, "y" => 10, "width" => 20, "height" => 20}
    }

    mk_frame = fn seq, tag, nodes ->
      %{
        "frame_seq" => seq,
        "capture_ts_ms" => 100,
        "geom_gen" => 1,
        "active_window" => %{"window_id" => 7, "app_name" => "Safari"},
        "crop_origin_pt" => %{"x" => 0, "y" => 0},
        "crop_size_pt" => %{"width" => 100, "height" => 100},
        "image_width" => 100,
        "image_height" => 100,
        "secure_input" => false,
        "jpeg_base64" => Base.encode64(tag),
        "ax" => %{
          "v" => 1,
          "mode" => "full",
          "base_seq" => nil,
          "upsert" => nodes,
          "remove" => [],
          "truncated" => false
        }
      }
    end

    click = %{"type" => "click", "x" => 50, "y" => 50}
    done = %{"type" => "done", "say" => "Done"}

    start_route = fn opts ->
      base = %{
        test: Proc.self(),
        owner: Proc.self(),
        tenant_id: tenant,
        group_id: group,
        crop: "active_window",
        device: RouteDevice,
        model: RouteModel,
        resolve: ok_resolve,
        counter: Atomics.new(2, [])
      }

      {:ok, pid} = Supervisor.start(Map.merge(base, opts))
      settle_receive({:event, ^pid, %{type: "session.started"}})
      settle_receive({:event, ^pid, %{state: "idle"}})
      pid
    end

    # 1) Speculation Haiku `done` skips Terra recheck and marks recheck_pending: true;
    #    a matching confirmed command refuses to reuse that unchecked `done` (reusing the hot frame),
    #    rechecks Terra once on real step 1, and returns to Haiku on step 2.
    p1 =
      start_route.(%{
        frames: [mk_frame.(1, "a", [btn]), mk_frame.(2, "b", [btn])],
        call: fn
          %{step: 1}, :pixel, _ -> {:ok, done, %{elapsed_ms: 4}}
          %{step: 1}, :normalized_1000, _ -> {:ok, click, %{elapsed_ms: 6}}
          %{step: 2}, :pixel, _ -> {:ok, done, %{elapsed_ms: 4}}
        end
      })

    settle_after(100)
    Session.prefetch(p1, "打开设置")
    settle_receive({:route_call, 1, :pixel, true, "打开设置"})
    settle()
    refute_received {:route_call, _, :normalized_1000, _, _}

    Session.command(p1, "cmd-same", "打开设置")
    settle_receive({:route_call, 1, :pixel, false, "打开设置"})
    settle_receive({:route_call, 1, :normalized_1000, false, "打开设置"})

    settle_receive(
      {:event, ^p1,
       %{
         type: "step",
         command_id: "cmd-same",
         step: 1,
         speculated: false,
         frame_source: "prefetch",
         observe_ms: 0
       }}
    )

    settle_receive({:route_call, 2, :pixel, false, "打开设置"})
    settle_receive({:event, ^p1, %{type: "done", command_id: "cmd-same"}})
    Session.stop(p1)
    settle_receive({:event, ^p1, %{state: "stopped"}})

    # 2) Step 1 ax_empty? routes to Terra, then Step 2 native window with AX returns to Haiku.
    p2 =
      start_route.(%{
        frames: [mk_frame.(1, "e1", []), mk_frame.(2, "e2", [btn])],
        call: fn
          %{step: 1}, :normalized_1000, _ -> {:ok, click, %{elapsed_ms: 5}}
          %{step: 2}, :pixel, _ -> {:ok, done, %{elapsed_ms: 4}}
        end
      })

    Session.command(p2, "cmd-ax", "Click")
    settle_receive({:route_call, 1, :normalized_1000, false, "Click"})
    settle_receive({:route_call, 2, :pixel, false, "Click"})
    settle_receive({:event, ^p2, %{type: "done", command_id: "cmd-ax"}})
    Session.stop(p2)
    settle_receive({:event, ^p2, %{state: "stopped"}})

    # 3) Real Haiku failure (:unavailable or :model_response) stays sticky on Terra for step 2.
    unavail_resolve = fn
      %{"model" => "claude-haiku-5-5"}, ^tenant ->
        {:error, :unavailable}

      %{"model" => "gpt-6.1-terra"}, ^tenant ->
        {:ok, %{"provider" => "openai", "protocol" => "responses"}}
    end

    for {cid, res, call_fn} <- [
          {"cmd-unavail", unavail_resolve,
           fn
             %{step: 1}, :normalized_1000, _ -> {:ok, click, %{elapsed_ms: 5}}
             %{step: 2}, :normalized_1000, _ -> {:ok, done, %{elapsed_ms: 5}}
           end},
          {"cmd-badresp", ok_resolve,
           fn
             %{step: 1}, :pixel, _ -> {:error, :model_response}
             %{step: 1}, :normalized_1000, _ -> {:ok, click, %{elapsed_ms: 5}}
             %{step: 2}, :normalized_1000, _ -> {:ok, done, %{elapsed_ms: 5}}
           end}
        ] do
      ps =
        start_route.(%{
          frames: [mk_frame.(1, "s1", [btn]), mk_frame.(2, "s2", [btn])],
          resolve: res,
          call: call_fn
        })

      Session.command(ps, cid, "Click")
      if cid == "cmd-badresp", do: settle_receive({:route_call, 1, :pixel, false, "Click"})
      settle_receive({:route_call, 1, :normalized_1000, false, "Click"})
      settle_receive({:route_call, 2, :normalized_1000, false, "Click"})
      refute_received {:route_call, 2, :pixel, _, _}
      settle_receive({:event, ^ps, %{type: "done", command_id: ^cid}})
      Session.stop(ps)
      settle_receive({:event, ^ps, %{state: "stopped"}})
    end

    # A local rejection escalates one step, even when the pixels changed.
    windows =
      start_route.(%{
        platform: "windows",
        capabilities: @windows_caps,
        frames: [mk_frame.(1, "w1", [btn]), mk_frame.(2, "w2", [btn]), mk_frame.(3, "w3", [btn])],
        call: fn
          %{step: 1}, :pixel, _ -> {:ok, %{"type" => "open_app", "name" => "Notes"}, %{}}
          %{step: 2, rejected: 1, stuck: 0}, :normalized_1000, _ -> {:ok, click, %{}}
          %{step: 3, rejected: 0}, :pixel, _ -> {:ok, done, %{}}
        end
      })

    Session.command(windows, "cmd-windows", "Open")
    settle_receive({:route_call, 1, :pixel, false, "Open"})
    settle_receive({:route_call, 2, :normalized_1000, false, "Open"})
    settle_receive({:route_call, 3, :pixel, false, "Open"})
    settle_receive({:event, ^windows, %{type: "done", command_id: "cmd-windows"}})
    Session.stop(windows)
    settle_receive({:event, ^windows, %{state: "stopped"}})
  end

  test "user.cancel with command_id cancels only that command and its audio slot without harming newer utterances" do
    uid = "comma_user:cancel-id-#{Proc.unique_integer([:positive])}"

    s0 =
      open_scope_with_key(uid, %{
        asr_provider: {FakeLiveAsr, %{test: Proc.self(), mode: :hang_after_seal}}
      })

    assert {:ok, %{pid: pid} = s} = Socket.handle_in({start_audio_json(), [opcode: :text]}, s0)
    settle_receive({:event, ^pid, %{type: "session.started"}})
    settle_receive({:asr_started, _})

    # Seal c1, then open c2 audio; targeted user.cancel(c1) drops only c1's sealed slot, keeping c2 active.
    assert {:ok, s} =
             Socket.handle_in({~s({"type":"audio.begin","command_id":"c1"}), [opcode: :text]}, s)

    assert {:ok, s} =
             Socket.handle_in({~s({"type":"audio.end","command_id":"c1"}), [opcode: :text]}, s)

    settle_receive({:asr_started, _})
    seg1 = s.audio.sealed.seg

    assert {:ok, s} =
             Socket.handle_in({~s({"type":"audio.begin","command_id":"c2"}), [opcode: :text]}, s)

    seg2 = s.audio.active.seg

    assert {:ok, s} =
             Socket.handle_in({~s({"type":"user.cancel","command_id":"c1"}), [opcode: :text]}, s)

    assert s.audio.sealed == nil
    assert s.audio.active.cmd_id == "c2"

    # Late final for c1 is ignored; c2 seals and executes normally.
    assert {:ok, s} = Socket.handle_info({:final, seg1, %{text: "stale c1"}}, s)

    assert {:ok, s} =
             Socket.handle_in({~s({"type":"audio.end","command_id":"c2"}), [opcode: :text]}, s)

    settle_receive({:asr_started, _})

    assert {:push, {:text, fin_json}, s} =
             Socket.handle_info({:final, seg2, %{text: "run c2"}}, s)

    assert Jason.decode!(fin_json) == %{
             "type" => "transcript.final",
             "command_id" => "c2",
             "text" => "run c2"
           }

    settle_receive({:event, ^pid, %{type: "done", command_id: "c2"}})
    refute_received {:event, ^pid, %{type: "done", command_id: "c1"}}

    # Invalid command_id on user.cancel is rejected as invalid_frame.
    assert {:push, {:text, bad}, s} =
             Socket.handle_in({~s({"type":"user.cancel","command_id":" "}), [opcode: :text]}, s)

    assert Jason.decode!(bad)["code"] == "invalid_frame"
    Socket.terminate(:normal, s)
  end

  test "AdapterB incremental JSON scanner handles chunk splits, escapes, UTF-8, fences, and malformed prefixes" do
    feed_all = fn chunks ->
      Enum.reduce_while(chunks, AdapterB.json_scanner_new(), fn chunk, scanner ->
        case AdapterB.json_scanner_feed(scanner, chunk) do
          {_next, {:complete, candidate}} -> {:halt, {:complete, candidate}}
          {next, :cont} -> {:cont, next}
        end
      end)
    end

    # 1) Arbitrary chunk boundaries with escaped quotes, backslashes, braces inside strings, and multi-byte UTF-8 split mid-rune
    payload = ~s({"type":"type","text":"hello \\"world\\" \\\\ {not_end} 你好","submit":true})

    <<part1::binary-size(15), part2::binary-size(18), utf8_head::binary-size(12), rest::binary>> =
      payload

    assert {:complete, ^payload} = feed_all.([part1, part2, utf8_head, rest, " trailing"])

    # 2) Leading whitespace and markdown fence
    assert {:complete, ~s({"type":"click","x":12,"y":34})} =
             feed_all.(["  ```json\n", "{\"type\":\"click\",", "\"x\":12,\"y\":34}\n```"])

    # 3) Leading '[' or unbalanced '}' before '{' aborts early-stop cleanly
    assert %{state: :aborted} = feed_all.(["[{\"type\":\"click\",\"x\":1,\"y\":2}]"])
    assert %{state: :aborted} = feed_all.(["} {\"type\":\"click\",\"x\":1,\"y\":2}"])
  end

  test "AdapterB early-dispatch returns on JSON close while background drain settles full usage or times out cleanly" do
    prev = SystemsRuntime.fetch_env(:salix_agent, :llm_metering_mod)
    SystemsRuntime.put_env(:salix_agent, :llm_metering_mod, Meter)

    on_exit(fn ->
      case prev do
        {:ok, mod} -> SystemsRuntime.put_env(:salix_agent, :llm_metering_mod, mod)
        :error -> SystemsRuntime.delete_env(:salix_agent, :llm_metering_mod)
      end
    end)

    test_pid = Proc.self()

    # Only recognize a point for a device on which it cannot be executed.
    point = ~s({"type":"point","x":10,"y":20})
    assert {:error, :invalid_action} = SalixVoice.LiveControl.Protocol.action(point)
    allowed = %{@windows_caps | "actions" => ["point"]}
    assert {:error, :invalid_action} = SalixVoice.LiveControl.Protocol.action(point, allowed)
    context = %{billing_account_id: "allowed", test: test_pid}

    point_stream = fn _, delta ->
      delta.(point)
      {:final, point, nil, %{"usage" => %{"total_tokens" => 8}}}
    end

    assert {:ok, %{"type" => "point"}, _} =
             AdapterB.metered(context, %{}, point_stream, capabilities: @windows_caps)

    settle_receive({:metered, %{status: "ok"}})

    # 1) Anthropic & OpenAI Responses shapes: caller gets action immediately on '}', background finishes and reports full usage
    for {protocol, llm, usage} <- [
          {"anthropic", %{"protocol" => "anthropic", "model" => "claude-haiku-5-5"},
           %{"input_tokens" => 120, "output_tokens" => 18}},
          {"responses", %{"protocol" => "responses", "model" => "gpt-6.1-terra"},
           %{"input_tokens" => 240, "output_tokens" => 42, "total_tokens" => 282}}
        ] do
      ctx = %{billing_account_id: "allowed", protocol: protocol, test: test_pid}

      call = fn _admit, delta ->
        stream_pid = Proc.self()
        delta.("{\"type\":\"click\",")
        delta.("\"x\":100,\"y\":200}")
        Proc.send(test_pid, {:stream_holding, stream_pid})

        Proc.receive do
          :finish_stream ->
            delta.(" trailing commentary")

            {:final, "{\"type\":\"click\",\"x\":100,\"y\":200} trailing commentary",
             %{"model" => llm["model"], "usage" => usage}}
        end
      end

      assert {:ok, %{"type" => "click", "x" => 100, "y" => 200}, meta} =
               AdapterB.metered(ctx, llm, call, drain_timeout_ms: 2_000)

      assert is_integer(meta.ttft_ms)
      assert is_integer(meta.elapsed_ms)
      settle_receive({:stream_holding, stream_pid})
      refute_received {:metered, _}

      Proc.send(stream_pid, :finish_stream)
      settle_receive({:metered, %{status: "ok", usage: ^usage}})
    end

    # 2) Runaway trailing stream exceeds drain_timeout -> guard kills stream_pid and settles usage_reported: false
    ctx = %{billing_account_id: "allowed", protocol: "responses", test: test_pid}
    llm = %{"protocol" => "responses", "model" => "gpt-6.1-terra"}

    hanging_call = fn _admit, delta ->
      stream_pid = Proc.self()
      delta.("{\"type\":\"done\",\"say\":\"OK\"}")
      Proc.send(test_pid, {:hanging_stream, stream_pid})

      Proc.receive do
        :never -> {:final, "{\"type\":\"done\",\"say\":\"OK\"}", %{}}
      end
    end

    assert {:ok, %{"type" => "done", "say" => "OK"}, _} =
             AdapterB.metered(ctx, llm, hanging_call, drain_timeout_ms: 500)

    settle_receive({:hanging_stream, hanging_pid})
    ref = Proc.monitor(hanging_pid)
    settle_after(500)
    settle_receive({:DOWN, ^ref, :process, ^hanging_pid, :killed})

    settle_receive(
      {:metered,
       %{
         status: "ok",
         provider_model: "gpt-6.1-terra",
         usage: %{"usage_reported" => false}
       }}
    )
  end

  test "AdapterB streaming early-dispatch handles nested batch steps without premature brace closure" do
    prev = SystemsRuntime.fetch_env(:salix_agent, :llm_metering_mod)
    SystemsRuntime.put_env(:salix_agent, :llm_metering_mod, Meter)

    on_exit(fn ->
      case prev do
        {:ok, mod} -> SystemsRuntime.put_env(:salix_agent, :llm_metering_mod, mod)
        :error -> SystemsRuntime.delete_env(:salix_agent, :llm_metering_mod)
      end
    end)

    test_pid = Proc.self()
    ctx = %{billing_account_id: "allowed", protocol: "anthropic", test: test_pid}
    llm = %{"protocol" => "anthropic", "model" => "claude-haiku-5-5"}
    usage = %{"input_tokens" => 100, "output_tokens" => 30}

    full_json =
      ~s({"type":"batch","steps":[{"type":"click","x":120,"y":240},{"type":"wait","until":"screen_changed","timeout_ms":500},{"type":"key","key":"down","repeat":2}]})

    call = fn _admit, delta ->
      stream_pid = Proc.self()
      # Split right across nested step closing braces so premature depth-1 closure would fail
      delta.(~s({"type":"batch","steps":[{"type":"click","x":120,"y":240},))
      delta.(~s({"type":"wait","until":"screen_changed","timeout_ms":500},))
      delta.(~s({"type":"key","key":"down","repeat":2}]}))
      Proc.send(test_pid, {:batch_stream_holding, stream_pid})

      Proc.receive do
        :finish_batch_stream ->
          {:final, full_json, %{"model" => llm["model"], "usage" => usage}}
      end
    end

    assert {:ok,
            %{
              "type" => "batch",
              "steps" => [
                %{"type" => "click", "x" => 120, "y" => 240},
                %{"type" => "wait", "until" => "screen_changed", "timeout_ms" => 500},
                %{"type" => "key", "key" => "down", "repeat" => 2}
              ]
            }, _meta} = AdapterB.metered(ctx, llm, call, drain_timeout_ms: 2_000)

    settle_receive({:batch_stream_holding, stream_pid})
    Proc.send(stream_pid, :finish_batch_stream)
    settle_receive({:metered, %{status: "ok", usage: ^usage}})
  end

  test "EnvDispatch live_control_timeout grants 16s for batch act, 9s for single act, and 1.8s for close/heartbeat" do
    assert SalixWeb.EnvDispatch.live_control_timeout(%{op: "close"}) == 1_800
    assert SalixWeb.EnvDispatch.live_control_timeout(%{op: "heartbeat"}) == 1_800

    assert SalixWeb.EnvDispatch.live_control_timeout(%{op: "act", action: %{"type" => "click"}}) ==
             9_000

    assert SalixWeb.EnvDispatch.live_control_timeout(%{
             op: "act",
             action: %{"type" => "batch", "steps" => []}
           }) == 16_000

    assert SalixWeb.EnvDispatch.live_control_timeout(%{
             "op" => "act",
             "action" => %{type: :batch}
           }) == 16_000
  end

  test "AdapterB.select accepts deferred platform_only Anthropic route and falls back for non-Anthropic primary" do
    alias SalixAgent.AccountPool
    {:ok, %{"tenant_id" => tenant}} = Tenants.create(%{"name" => "LiveControlDeferred"})
    {:ok, %{"group_id" => group}} = Groups.create(%{"name" => "Example"}, tenant)
    scope = %{tenant_id: tenant, group_id: group}
    platform = AccountPool.platform_tenant()

    on_exit(fn ->
      SalixAgent.SubscriptionStore.query(
        "DELETE FROM subscription_accounts WHERE tenant_id=$1",
        [platform]
      )
    end)

    deferred = %{
      "catalog_tenant" => platform,
      "catalog_model" => "claude-haiku-5-5",
      "base_url" => "catalog://",
      "provider" => "anthropic",
      "model" => "claude-haiku-5-5",
      "credential_scope" => "platform",
      "platform" => true,
      "platform_only" => true
    }

    resolve = fn
      %{"model" => "claude-haiku-5-5"}, ^tenant -> {:ok, deferred}
      _, ^tenant -> {:ok, %{"provider" => "openai", "protocol" => "responses"}}
    end

    call = fn _, space -> {:ok, space, %{ttft_ms: 2, elapsed_ms: 5}} end

    {:ok, anthropic_key} =
      AccountPool.create(platform, %{
        "credential_kind" => "provider_api_key",
        "source" => "anthropic",
        "api_key" => "sk-live-control-anthropic",
        "priority" => 10
      })

    assert {:ok, :pixel, %{provider: "anthropic", model: "claude-haiku-5-5", fallback: false}} =
             AdapterB.select(scope, resolve, call)

    SalixAgent.SubscriptionStore.query(
      "DELETE FROM subscription_accounts WHERE tenant_id=$1 AND id=$2",
      [platform, anthropic_key["id"]]
    )

    {:ok, _chat_key} =
      AccountPool.create(platform, %{
        "credential_kind" => "provider_api_key",
        "source" => "custom",
        "api_key" => "sk-live-control-chat",
        "base_url" => "https://gateway.example.test/v1",
        "protocol" => "chat_completions",
        "models" => ["claude-haiku-5-5"],
        "priority" => 10
      })

    assert {:ok, :normalized_1000, %{model: "gpt-6.1-terra", provider: "openai", fallback: true}} =
             AdapterB.select(scope, resolve, call)
  end
end
