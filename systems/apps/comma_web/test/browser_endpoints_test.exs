defmodule CommaWeb.BrowserEndpointsTest do
  require SystemsRuntime.Proc
  use SystemsClock.Case, async: false
  use SalixAgent.TestSupport.Settle, scope: ["Elixir.CommaWeb", "Elixir.Comma"]
  setup {Comma.AuthAbuseTestSupport, :setup}

  import Plug.Conn
  import Plug.Test
  import Comma.WorkspaceTestSupport

  alias SalixAgent.Browser.Driver
  alias SalixStore.{BrowserBindings, BrowserSettings}

  @opts CommaWeb.Router.init([])

  defmodule FakeSocket do
    def init(owner), do: {:ok, %{owner: owner, hold_methods: MapSet.new(), held: []}}

    def handle_in({data, _}, state) do
      msg = Jason.decode!(data)
      SystemsRuntime.Proc.send(state.owner, {:cdp, SystemsRuntime.Proc.self(), msg})

      if MapSet.member?(state.hold_methods, msg["method"]) do
        {:ok, %{state | held: state.held ++ [msg]}}
      else
        reply_for(msg, state)
      end
    end

    defp reply_for(msg, state) do
      case msg["method"] do
        "Target.getTargets" ->
          {:push,
           {:text,
            Jason.encode!(%{
              id: msg["id"],
              result: %{
                targetInfos: [
                  %{
                    targetId: "tab-1",
                    type: "page",
                    title: "Example",
                    url: "https://example.test"
                  }
                ]
              }
            })}, state}

        "Target.attachToTarget" ->
          {:push, {:text, Jason.encode!(%{id: msg["id"], result: %{sessionId: "sess-1"}})}, state}

        "Page.handleJavaScriptDialog" ->
          {:push,
           [
             {:text, Jason.encode!(%{id: msg["id"], result: %{}})},
             {:text,
              Jason.encode!(%{
                method: "Page.javascriptDialogClosed",
                sessionId: msg["sessionId"],
                params: %{result: true}
              })}
           ], state}

        "Target.getTargetInfo" ->
          {:push,
           {:text,
            Jason.encode!(%{
              id: msg["id"],
              result: %{targetInfo: %{url: "https://example.test"}}
            })}, state}

        "Page.getFrameTree" ->
          {:push,
           {:text,
            Jason.encode!(%{
              id: msg["id"],
              result: %{frameTree: %{frame: %{id: "frame-1"}}}
            })}, state}

        "Page.createIsolatedWorld" ->
          {:push,
           {:text,
            Jason.encode!(%{
              id: msg["id"],
              result: %{executionContextId: 1}
            })}, state}

        "Runtime.evaluate" ->
          {:push,
           {:text,
            Jason.encode!(%{
              id: msg["id"],
              result: %{
                result: %{
                  value: %{
                    url: "https://example.test",
                    title: "Example",
                    text: "ok",
                    truncated: false,
                    next: 1
                  }
                }
              }
            })}, state}

        _ ->
          {:push, {:text, Jason.encode!(%{id: msg["id"], result: %{}})}, state}
      end
    end

    def handle_info({:hold_method, method}, state),
      do: {:ok, %{state | hold_methods: MapSet.put(state.hold_methods, method)}}

    def handle_info({:clear_hold, method}, state) do
      remaining = Enum.reject(state.held, &(&1["method"] == method))
      {:ok, %{state | hold_methods: MapSet.delete(state.hold_methods, method), held: remaining}}
    end

    def handle_info({:release_method, method}, state) do
      {to_release, remaining} = Enum.split_with(state.held, &(&1["method"] == method))
      state = %{state | hold_methods: MapSet.delete(state.hold_methods, method), held: remaining}

      frames =
        Enum.flat_map(to_release, fn msg ->
          case reply_for(msg, state) do
            {:push, list, _} when is_list(list) -> list
            {:push, item, _} -> [item]
          end
        end)

      if frames == [], do: {:ok, state}, else: {:push, frames, state}
    end

    def handle_info({:push_event, event}, state),
      do: {:push, {:text, Jason.encode!(event)}, state}

    def handle_info({:push_events, events}, state) when is_list(events),
      do: {:push, Enum.map(events, &{:text, Jason.encode!(&1)}), state}

    def handle_info(_, state), do: {:ok, state}
  end

  defmodule FakeCdpPlug do
    def init(owner), do: owner
    def call(conn, owner), do: WebSockAdapter.upgrade(conn, FakeSocket, owner, [])
  end

  defmodule FakeProvider do
    use GenServer

    def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)
    def create(_, _), do: {:ok, %{"sessionId" => "prov-1"}}
    def close(_, _), do: {:ok, %{}}
    def status(_, _), do: {:ok, :active}
    def connection(_, _), do: [url: "ws://127.0.0.1:#{GenServer.call(__MODULE__, :port)}/live"]

    @impl true
    def init(opts), do: {:ok, %{port: Keyword.fetch!(opts, :port)}}

    @impl true
    def handle_call(:port, _, state), do: {:reply, state.port, state}
  end

  setup do
    unless SystemsRuntime.Proc.whereis(BillingCore.Repo) do
      start_supervised!(BillingCore.Repo)
    end

    billing_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(BillingCore.Repo, shared: true)
    comma_owner = CommaWeb.TestRepoSandbox.start_owner!(:multi_connection)

    server =
      start_supervised!(
        {Bandit,
         plug: {FakeCdpPlug, SystemsRuntime.Proc.self()},
         ip: {127, 0, 0, 1},
         port: 0,
         startup_log: false,
         thousand_island_options: [num_acceptors: 2]}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    start_supervised!({FakeProvider, port: port})

    prev_auth = SystemsRuntime.get_env(:comma_core, :auth)
    prev_salix_client = SystemsRuntime.get_env(:comma_core, :salix_client)
    prev_provider = SystemsRuntime.get_env(:salix_agent, :browser_provider)
    prev_key = SystemsRuntime.get_env(:salix_store, :compute_workload_credential_secret)

    SystemsRuntime.put_env(
      :salix_store,
      :compute_workload_credential_secret,
      Base.encode64(String.duplicate("k", 32))
    )

    SystemsRuntime.put_env(:salix_agent, :browser_provider, FakeProvider)
    SystemsRuntime.put_env(:comma_core, :salix_client, CommaWeb.SalixClient)

    SystemsRuntime.put_env(:comma_core, :auth,
      challenge_store: Comma.AuthChallengeStore.Memory,
      email_delivery: Comma.EmailDelivery.Logger,
      secret: "comma-web-test-secret",
      rate_limit_secret: "comma-web-test-rate-limit-secret",
      challenge_ttl_seconds: 900,
      max_attempts: 5,
      session_ttl_seconds: 3600,
      auto_create_users: true,
      resend_cooldown_seconds: 0,
      email_request_limit: 1_000_000,
      ip_request_limit: 1_000_000,
      verification_failure_limit: 1_000_000,
      provider_failure_threshold: 1_000_000,
      expose_codes: true
    )

    Comma.AuthChallengeStore.Memory.reset!()

    on_exit(fn ->
      restore_env(:comma_core, :auth, prev_auth)
      restore_env(:comma_core, :salix_client, prev_salix_client)
      restore_env(:salix_agent, :browser_provider, prev_provider)
      restore_env(:salix_store, :compute_workload_credential_secret, prev_key)
      Comma.AuthChallengeStore.Memory.reset!()
      CommaWeb.TestRepoSandbox.stop_owner(comma_owner)
      Ecto.Adapters.SQL.Sandbox.stop_owner(billing_owner)
    end)

    :ok
  end

  def telemetry_handler(_event, _meas, meta, parent) do
    query = meta[:query] || ""

    if String.contains?(query, "UPDATE") and String.contains?(query, "browser_bindings") and
         String.contains?(query, "controller_expires_at") do
      SystemsRuntime.Proc.send(parent, :browser_heartbeat_updated)
    end
  end

  test "SSE stream is event-driven when idle, pushes new frames immediately, and passive viewers do not write heartbeat" do
    session = email_login!("browser-sse-owner@example.com")
    workspace = create_ready_workspace!(session["user"]["id"], "BrowserSSE")

    owner =
      SalixAgent.Browser.owner(%{
        agent_id: workspace["router_agent_id"],
        session_id: "browser-sse-test"
      })

    assert {:ok, _} =
             BrowserSettings.put(owner.tenant_id, %{
               "mode" => "override",
               "account_id" => String.duplicate("a", 32),
               "api_token" => "local"
             })

    {:ok, settings} = BrowserSettings.resolve(owner.tenant_id)
    {:ok, reserved} = BrowserBindings.reserve(owner, settings)
    {:ok, restoring} = BrowserBindings.record_provider(reserved, "prov-1")
    {:ok, ready} = BrowserBindings.finish(restoring, %{status: "ready"})

    on_exit(fn ->
      Driver.stop(ready)
      SalixStore.Repo.delete_all(BrowserBindings.query(owner))
    end)

    # Start driver and attach tab-1.
    assert {:ok, %{"tabs" => [%{"tab_id" => "tab-1"}]}} =
             SalixAgent.Browser.execute(owner, "tabs", %{}, :agent)

    settle_receive({:cdp, socket, %{"method" => "Target.attachToTarget"}})

    # Count DB UPDATEs on browser_bindings during passive stream observation.
    parent = SystemsRuntime.Proc.self()
    handler_id = "browser-heartbeat-count-#{SystemsRuntime.Proc.unique_integer([:positive])}"

    :telemetry.attach(
      handler_id,
      [:salix_store, :repo, :query],
      &__MODULE__.telemetry_handler/4,
      parent
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    viewer_id = SystemsRuntime.Proc.uuid()

    stream_path =
      "/v1/comma/workspaces/#{workspace["id"]}/browsers/#{owner.agent_id}/#{owner.session_id}/events?tab_id=tab-1&viewer_id=#{viewer_id}"

    stream_task =
      SystemsRuntime.Task.async(fn ->
        :get
        |> conn(stream_path)
        |> put_req_header("authorization", "Bearer " <> session["token"])
        |> CommaWeb.Router.call(@opts)
      end)

    # Wait for stream_start CDP command and initial SSE chunk.
    settle_receive({:cdp, ^socket, %{"method" => "Page.startScreencast"}})
    settle()

    # Advance 11 seconds with zero new frames (old 100ms poller would emit ~110 chunks).
    settle_after(11_000)

    # Now push a new frame; stream should push it immediately.
    SystemsRuntime.Proc.send(
      socket,
      {:push_event,
       %{
         "method" => "Page.screencastFrame",
         "sessionId" => "sess-1",
         "params" => %{"data" => "pushed-jpeg", "sessionId" => 1, "metadata" => %{}}
       }}
    )

    settle_receive({:cdp, ^socket, %{"method" => "Page.screencastFrameAck"}})
    settle()

    # End the stream deterministically via draining notice.
    SystemsRuntime.Proc.send(stream_task.pid, {SalixWeb.EventStream, :draining})
    resp = settled_await(stream_task)
    assert resp.status == 200

    events =
      resp.resp_body
      |> String.split("\n\n", trim: true)
      |> Enum.map(fn chunk ->
        chunk |> String.replace_prefix("data: ", "") |> Jason.decode!()
      end)

    # 1 initial + 1 keepalive at 10s + 1 pushed frame = 3 events (not 150+).
    assert length(events) == 3
    assert Enum.at(events, 0)["frame"] == nil
    assert Enum.at(events, 1)["frame"] == nil
    assert Enum.at(events, 2)["frame"]["data"] == "pushed-jpeg"

    # Passive viewer must never trigger heartbeat UPDATE writes on browser_bindings.
    refute_received :browser_heartbeat_updated
  end

  test "command endpoint allows dialog operation for active human controller" do
    session = email_login!("browser-dialog-owner@example.com")
    workspace = create_ready_workspace!(session["user"]["id"], "BrowserDialog")

    owner =
      SalixAgent.Browser.owner(%{
        agent_id: workspace["router_agent_id"],
        session_id: "browser-dialog-test"
      })

    assert {:ok, _} =
             BrowserSettings.put(owner.tenant_id, %{
               "mode" => "override",
               "account_id" => String.duplicate("a", 32),
               "api_token" => "local"
             })

    {:ok, settings} = BrowserSettings.resolve(owner.tenant_id)
    {:ok, reserved} = BrowserBindings.reserve(owner, settings)
    {:ok, restoring} = BrowserBindings.record_provider(reserved, "prov-1")
    {:ok, ready} = BrowserBindings.finish(restoring, %{status: "ready"})

    on_exit(fn ->
      Driver.stop(ready)
      SalixStore.Repo.delete_all(BrowserBindings.query(owner))
    end)

    viewer_id = SystemsRuntime.Proc.uuid()

    cmd_path =
      "/v1/comma/workspaces/#{workspace["id"]}/browsers/#{owner.agent_id}/#{owner.session_id}"

    assert %{"control" => "human"} =
             :post
             |> json_conn(cmd_path, %{"operation" => "take_control", "viewer_id" => viewer_id})
             |> put_req_header("authorization", "Bearer " <> session["token"])
             |> CommaWeb.Router.call(@opts)
             |> expect_json(200)

    assert %{"tabs" => [%{"tab_id" => "tab-1"}]} =
             :post
             |> json_conn(cmd_path, %{"operation" => "tabs", "viewer_id" => viewer_id})
             |> put_req_header("authorization", "Bearer " <> session["token"])
             |> CommaWeb.Router.call(@opts)
             |> expect_json(200)

    settle_receive({:cdp, socket, %{"method" => "Target.attachToTarget"}})
    {:ok, driver} = Driver.observe(ready)

    SystemsRuntime.Proc.send(
      socket,
      {:push_event,
       %{
         "method" => "Page.javascriptDialogOpening",
         "sessionId" => "sess-1",
         "params" => %{"type" => "confirm", "message" => "Proceed?", "defaultPrompt" => ""}
       }}
    )

    settle_until(fn -> match?({:ok, %{"type" => "confirm"}}, Driver.dialog(driver, "tab-1")) end)
    {:ok, %{"id" => dialog_id}} = Driver.dialog(driver, "tab-1")

    # Missing or non-string dialog_id is rejected at BrowserEndpoints with 409 invalid_input.
    assert %{"error" => "invalid_input"} =
             :post
             |> json_conn(cmd_path, %{
               "operation" => "dialog",
               "viewer_id" => viewer_id,
               "args" => %{"tab_id" => "tab-1", "action" => "accept"}
             })
             |> put_req_header("authorization", "Bearer " <> session["token"])
             |> CommaWeb.Router.call(@opts)
             |> expect_json(409)

    assert %{"error" => "invalid_input"} =
             :post
             |> json_conn(cmd_path, %{
               "operation" => "dialog",
               "viewer_id" => viewer_id,
               "args" => %{"tab_id" => "tab-1", "action" => "accept", "dialog_id" => 123}
             })
             |> put_req_header("authorization", "Bearer " <> session["token"])
             |> CommaWeb.Router.call(@opts)
             |> expect_json(409)

    assert %{"handled_dialog" => %{"type" => "confirm", "message" => "Proceed?"}} =
             :post
             |> json_conn(cmd_path, %{
               "operation" => "dialog",
               "viewer_id" => viewer_id,
               "args" => %{"tab_id" => "tab-1", "action" => "accept", "dialog_id" => dialog_id}
             })
             |> put_req_header("authorization", "Bearer " <> session["token"])
             |> CommaWeb.Router.call(@opts)
             |> expect_json(200)
  end

  test "first viewer opening SSE while a JS dialog is open gets 200 with dialog and resumes screencast when closed" do
    session = email_login!("browser-dialog-sse@example.com")
    workspace = create_ready_workspace!(session["user"]["id"], "BrowserDialogSSE")

    owner =
      SalixAgent.Browser.owner(%{
        agent_id: workspace["router_agent_id"],
        session_id: "browser-dialog-sse-test"
      })

    assert {:ok, _} =
             BrowserSettings.put(owner.tenant_id, %{
               "mode" => "override",
               "account_id" => String.duplicate("a", 32),
               "api_token" => "local"
             })

    {:ok, settings} = BrowserSettings.resolve(owner.tenant_id)
    {:ok, reserved} = BrowserBindings.reserve(owner, settings)
    {:ok, restoring} = BrowserBindings.record_provider(reserved, "prov-1")
    {:ok, ready} = BrowserBindings.finish(restoring, %{status: "ready"})

    on_exit(fn ->
      Driver.stop(ready)
      SalixStore.Repo.delete_all(BrowserBindings.query(owner))
    end)

    assert {:ok, %{"tabs" => [%{"tab_id" => "tab-1"}]}} =
             SalixAgent.Browser.execute(owner, "tabs", %{}, :agent)

    settle_receive({:cdp, socket, %{"method" => "Target.attachToTarget"}})
    {:ok, driver} = Driver.observe(ready)

    # Open JS dialog BEFORE any viewer starts streaming.
    SystemsRuntime.Proc.send(
      socket,
      {:push_event,
       %{
         "method" => "Page.javascriptDialogOpening",
         "sessionId" => "sess-1",
         "params" => %{"type" => "alert", "message" => "Hello", "defaultPrompt" => ""}
       }}
    )

    settle_until(fn -> match?({:ok, %{"type" => "alert"}}, Driver.dialog(driver, "tab-1")) end)

    viewer_id = SystemsRuntime.Proc.uuid()

    stream_path =
      "/v1/comma/workspaces/#{workspace["id"]}/browsers/#{owner.agent_id}/#{owner.session_id}/events?tab_id=tab-1&viewer_id=#{viewer_id}"

    stream_task =
      SystemsRuntime.Task.async(fn ->
        :get
        |> conn(stream_path)
        |> put_req_header("authorization", "Bearer " <> session["token"])
        |> CommaWeb.Router.call(@opts)
      end)

    settle()

    # Now close the dialog; Driver should automatically resume Page.startScreencast!
    SystemsRuntime.Proc.send(
      socket,
      {:push_event,
       %{
         "method" => "Page.javascriptDialogClosed",
         "sessionId" => "sess-1",
         "params" => %{"result" => true}
       }}
    )

    settle_receive({:cdp, ^socket, %{"method" => "Page.startScreencast"}})

    # Push a frame after screencast resumes.
    SystemsRuntime.Proc.send(
      socket,
      {:push_event,
       %{
         "method" => "Page.screencastFrame",
         "sessionId" => "sess-1",
         "params" => %{"data" => "resumed-frame", "sessionId" => 1, "metadata" => %{}}
       }}
    )

    settle_receive({:cdp, ^socket, %{"method" => "Page.screencastFrameAck"}})
    settle()

    SystemsRuntime.Proc.send(stream_task.pid, {SalixWeb.EventStream, :draining})
    resp = settled_await(stream_task)
    assert resp.status == 200

    events = parse_sse_events(resp.resp_body)
    assert Enum.at(events, 0)["dialog"]["message"] == "Hello"
    assert Enum.any?(events, &(&1["frame"] && &1["frame"]["data"] == "resumed-frame"))
  end

  test "SSE stream closes promptly on Target detach, Driver stop, and subscriber kill cleans up viewer" do
    session = email_login!("browser-lifecycle@example.com")
    workspace = create_ready_workspace!(session["user"]["id"], "BrowserLifecycle")

    owner =
      SalixAgent.Browser.owner(%{
        agent_id: workspace["router_agent_id"],
        session_id: "browser-lifecycle-test"
      })

    assert {:ok, _} =
             BrowserSettings.put(owner.tenant_id, %{
               "mode" => "override",
               "account_id" => String.duplicate("a", 32),
               "api_token" => "local"
             })

    {:ok, settings} = BrowserSettings.resolve(owner.tenant_id)
    {:ok, reserved} = BrowserBindings.reserve(owner, settings)
    {:ok, restoring} = BrowserBindings.record_provider(reserved, "prov-1")
    {:ok, ready} = BrowserBindings.finish(restoring, %{status: "ready"})

    on_exit(fn ->
      Driver.stop(ready)
      SalixStore.Repo.delete_all(BrowserBindings.query(owner))
    end)

    assert {:ok, %{"tabs" => [%{"tab_id" => "tab-1"}]}} =
             SalixAgent.Browser.execute(owner, "tabs", %{}, :agent)

    settle_receive({:cdp, socket, %{"method" => "Target.attachToTarget"}})
    {:ok, driver} = Driver.observe(ready)

    # 1. Subscriber abnormal crash triggers automatic stream_stop (Page.stopScreencast).
    parent = SystemsRuntime.Proc.self()

    doomed =
      SystemsRuntime.Proc.spawn(fn ->
        stream_id = SystemsRuntime.Proc.uuid()

        {:ok, _} =
          Driver.request(driver, "stream_start", %{"tab_id" => "tab-1", "viewer_id" => stream_id})

        {:ok, _} = Driver.subscribe_frames(driver, "tab-1", stream_id, SystemsRuntime.Proc.self())
        SystemsRuntime.Proc.send(parent, :subscriber_ready)

        SystemsRuntime.Proc.receive do
          :never -> :ok
        end
      end)

    settle_receive({:cdp, ^socket, %{"method" => "Page.startScreencast"}})
    settle_receive(:subscriber_ready)
    SystemsRuntime.Proc.exit(doomed, :kill)
    settle_receive({:cdp, ^socket, %{"method" => "Page.stopScreencast"}})

    # 2. Target.detachedFromTarget immediately closes SSE stream (without waiting 30s).
    viewer_id = SystemsRuntime.Proc.uuid()

    stream_path =
      "/v1/comma/workspaces/#{workspace["id"]}/browsers/#{owner.agent_id}/#{owner.session_id}/events?tab_id=tab-1&viewer_id=#{viewer_id}"

    stream_task =
      SystemsRuntime.Task.async(fn ->
        :get
        |> conn(stream_path)
        |> put_req_header("authorization", "Bearer " <> session["token"])
        |> CommaWeb.Router.call(@opts)
      end)

    settle_receive({:cdp, ^socket, %{"method" => "Page.startScreencast"}})
    settle()

    SystemsRuntime.Proc.send(
      socket,
      {:push_event,
       %{
         "method" => "Target.detachedFromTarget",
         "params" => %{"sessionId" => "sess-1"}
       }}
    )

    resp = settled_await(stream_task)
    assert resp.status == 200

    # 3. Stopping the Driver process also immediately closes an open SSE stream.
    Driver.stop(ready)

    assert {:ok, %{"tabs" => [%{"tab_id" => "tab-1"}]}} =
             SalixAgent.Browser.execute(owner, "tabs", %{}, :agent)

    settle_receive({:cdp, socket2, %{"method" => "Target.attachToTarget"}})

    stream_task2 =
      SystemsRuntime.Task.async(fn ->
        :get
        |> conn(stream_path)
        |> put_req_header("authorization", "Bearer " <> session["token"])
        |> CommaWeb.Router.call(@opts)
      end)

    settle_receive({:cdp, ^socket2, %{"method" => "Page.startScreencast"}})
    settle()

    Driver.stop(ready)
    resp2 = settled_await(stream_task2)
    assert resp2.status == 200
  end

  test "active controller reconnect renews lease immediately and sends : ping probe on 2s validation" do
    session = email_login!("browser-ctrl-sse@example.com")
    workspace = create_ready_workspace!(session["user"]["id"], "BrowserCtrlSSE")

    owner =
      SalixAgent.Browser.owner(%{
        agent_id: workspace["router_agent_id"],
        session_id: "browser-ctrl-sse-test"
      })

    assert {:ok, _} =
             BrowserSettings.put(owner.tenant_id, %{
               "mode" => "override",
               "account_id" => String.duplicate("a", 32),
               "api_token" => "local"
             })

    {:ok, settings} = BrowserSettings.resolve(owner.tenant_id)
    {:ok, reserved} = BrowserBindings.reserve(owner, settings)
    {:ok, restoring} = BrowserBindings.record_provider(reserved, "prov-1")
    {:ok, ready} = BrowserBindings.finish(restoring, %{status: "ready"})

    on_exit(fn ->
      Driver.stop(ready)
      SalixStore.Repo.delete_all(BrowserBindings.query(owner))
    end)

    viewer_id = SystemsRuntime.Proc.uuid()

    cmd_path =
      "/v1/comma/workspaces/#{workspace["id"]}/browsers/#{owner.agent_id}/#{owner.session_id}"

    assert %{"control" => "human"} =
             :post
             |> json_conn(cmd_path, %{"operation" => "take_control", "viewer_id" => viewer_id})
             |> put_req_header("authorization", "Bearer " <> session["token"])
             |> CommaWeb.Router.call(@opts)
             |> expect_json(200)

    assert %{"tabs" => [%{"tab_id" => "tab-1"}]} =
             :post
             |> json_conn(cmd_path, %{"operation" => "tabs", "viewer_id" => viewer_id})
             |> put_req_header("authorization", "Bearer " <> session["token"])
             |> CommaWeb.Router.call(@opts)
             |> expect_json(200)

    settle_receive({:cdp, socket, %{"method" => "Target.attachToTarget"}})

    # Set lease to expire in 1 second (simulating reconnect near expiry).
    near_expiry = DateTime.add(SystemsClock.utc_now(), 1, :second)

    SalixStore.Repo.update_all(BrowserBindings.query(owner),
      set: [controller_expires_at: near_expiry]
    )

    stream_path =
      "/v1/comma/workspaces/#{workspace["id"]}/browsers/#{owner.agent_id}/#{owner.session_id}/events?tab_id=tab-1&viewer_id=#{viewer_id}"

    stream_task =
      SystemsRuntime.Task.async(fn ->
        :get
        |> conn(stream_path)
        |> put_req_header("authorization", "Bearer " <> session["token"])
        |> CommaWeb.Router.call(@opts)
      end)

    settle_receive({:cdp, ^socket, %{"method" => "Page.startScreencast"}})
    settle()

    # Initial connect must have immediately renewed the lease past near_expiry.
    renewed_initial = BrowserBindings.get(owner).controller_expires_at
    assert DateTime.compare(renewed_initial, near_expiry) == :gt

    # Advance 2.5s so 2s validate_stream fires and sends ": ping\n\n" + renews lease again.
    settle_after(2_500)
    renewed_after_2s = BrowserBindings.get(owner).controller_expires_at
    assert DateTime.compare(renewed_after_2s, renewed_initial) == :gt

    SystemsRuntime.Proc.send(stream_task.pid, {SalixWeb.EventStream, :draining})
    resp = settled_await(stream_task)
    assert resp.status == 200
    assert resp.resp_body =~ ": ping\n\n"
  end

  test "33ms tail-frame wakeup matching prev_seq never wedges subsequent frames" do
    session = email_login!("browser-tail-unwedged@example.com")
    workspace = create_ready_workspace!(session["user"]["id"], "BrowserTailUnwedged")

    owner =
      SalixAgent.Browser.owner(%{
        agent_id: workspace["router_agent_id"],
        session_id: "browser-tail-unwedged-test"
      })

    assert {:ok, _} =
             BrowserSettings.put(owner.tenant_id, %{
               "mode" => "override",
               "account_id" => String.duplicate("a", 32),
               "api_token" => "local"
             })

    {:ok, settings} = BrowserSettings.resolve(owner.tenant_id)
    {:ok, reserved} = BrowserBindings.reserve(owner, settings)
    {:ok, restoring} = BrowserBindings.record_provider(reserved, "prov-1")
    {:ok, ready} = BrowserBindings.finish(restoring, %{status: "ready"})

    on_exit(fn ->
      Driver.stop(ready)
      SalixStore.Repo.delete_all(BrowserBindings.query(owner))
    end)

    assert {:ok, %{"tabs" => [%{"tab_id" => "tab-1"}]}} =
             SalixAgent.Browser.execute(owner, "tabs", %{}, :agent)

    settle_receive({:cdp, socket, %{"method" => "Target.attachToTarget"}})

    viewer_id = SystemsRuntime.Proc.uuid()

    stream_path =
      "/v1/comma/workspaces/#{workspace["id"]}/browsers/#{owner.agent_id}/#{owner.session_id}/events?tab_id=tab-1&viewer_id=#{viewer_id}"

    stream_task =
      SystemsRuntime.Task.async(fn ->
        :get
        |> conn(stream_path)
        |> put_req_header("authorization", "Bearer " <> session["token"])
        |> CommaWeb.Router.call(@opts)
      end)

    settle_receive({:cdp, ^socket, %{"method" => "Page.startScreencast"}})
    settle()

    # Reproduce the real Connection 33ms tail-frame race:
    # Pause Driver so stream_task cannot read frame-1 before frame-2 arrives and schedules
    # Connection's real 33ms :flush_frame_notify timer.
    {:ok, driver} = Driver.observe(ready)
    :sys.suspend(driver)

    # t=0: frame-1 arrives -> Connection sends {:browser_frame, "sess-1", 1} (pending=true).
    SystemsRuntime.Proc.send(
      socket,
      {:push_event,
       %{
         "method" => "Page.screencastFrame",
         "sessionId" => "sess-1",
         "params" => %{"data" => "frame-1", "sessionId" => 1, "metadata" => %{}}
       }}
    )

    settle_receive({:cdp, ^socket, %{"method" => "Page.screencastFrameAck"}})

    # t=10: frame-2 arrives while frame-1 wakeup is unread -> Connection caches frame-2 (seq=2)
    # and schedules the real 33ms tail flush timer.
    settle_after(10)

    SystemsRuntime.Proc.send(
      socket,
      {:push_event,
       %{
         "method" => "Page.screencastFrame",
         "sessionId" => "sess-1",
         "params" => %{"data" => "frame-2", "sessionId" => 2, "metadata" => %{}}
       }}
    )

    settle_receive({:cdp, ^socket, %{"method" => "Page.screencastFrameAck"}})

    # t=10: Resume Driver -> stream_task consumes frame-1's wakeup, reads frame-2 (seq=2),
    # sets prev_seq=2, and resets Connection pending=false BEFORE the 33ms tail timer fires.
    :sys.resume(driver)
    settle()

    # t=35: Real 33ms tail flush timer fires -> Connection sees pending=false and sends
    # {:browser_frame, "sess-1", 2} (setting pending=true). stream_task MUST still call
    # Driver.frame/3 to reset pending=false even though seq == prev_seq.
    settle_after(25)
    settle()

    # t=75: frame-3 arrives; subscriber MUST receive frame-3 (proving pending was not wedged).
    settle_after(40)

    SystemsRuntime.Proc.send(
      socket,
      {:push_event,
       %{
         "method" => "Page.screencastFrame",
         "sessionId" => "sess-1",
         "params" => %{"data" => "frame-3", "sessionId" => 3, "metadata" => %{}}
       }}
    )

    settle_receive({:cdp, ^socket, %{"method" => "Page.screencastFrameAck"}})
    settle()

    SystemsRuntime.Proc.send(stream_task.pid, {SalixWeb.EventStream, :draining})
    resp = settled_await(stream_task)
    assert resp.status == 200

    frames =
      resp.resp_body
      |> parse_sse_events()
      |> Enum.map(& &1["frame"])
      |> Enum.reject(&is_nil/1)
      |> Enum.map(& &1["data"])

    assert "frame-2" in frames
    assert "frame-3" in frames
  end

  test "stream_start caller exiting before subscribe_frames cleans up viewer, and expired lease reports can_control false" do
    session = email_login!("browser-r2-edge@example.com")
    workspace = create_ready_workspace!(session["user"]["id"], "BrowserR2Edge")

    owner =
      SalixAgent.Browser.owner(%{
        agent_id: workspace["router_agent_id"],
        session_id: "browser-r2-edge-test"
      })

    assert {:ok, _} =
             BrowserSettings.put(owner.tenant_id, %{
               "mode" => "override",
               "account_id" => String.duplicate("a", 32),
               "api_token" => "local"
             })

    {:ok, settings} = BrowserSettings.resolve(owner.tenant_id)
    {:ok, reserved} = BrowserBindings.reserve(owner, settings)
    {:ok, restoring} = BrowserBindings.record_provider(reserved, "prov-1")
    {:ok, ready} = BrowserBindings.finish(restoring, %{status: "ready"})

    on_exit(fn ->
      Driver.stop(ready)
      SalixStore.Repo.delete_all(BrowserBindings.query(owner))
    end)

    assert {:ok, %{"tabs" => [%{"tab_id" => "tab-1"}]}} =
             SalixAgent.Browser.execute(owner, "tabs", %{}, :agent)

    settle_receive({:cdp, socket, %{"method" => "Target.attachToTarget"}})
    {:ok, driver} = Driver.observe(ready)

    # 1. Caller dies right after stream_start WITHOUT ever calling subscribe_frames.
    parent = SystemsRuntime.Proc.self()

    short_lived =
      SystemsRuntime.Proc.spawn(fn ->
        {:ok, _} =
          Driver.request(driver, "stream_start", %{
            "tab_id" => "tab-1",
            "viewer_id" => "ephemeral-viewer"
          })

        SystemsRuntime.Proc.send(parent, :started_only)
      end)

    settle_receive({:cdp, ^socket, %{"method" => "Page.startScreencast"}})
    settle_receive(:started_only)
    ref = SystemsRuntime.Proc.monitor(short_lived)
    settle_receive({:DOWN, ^ref, :process, ^short_lived, _})
    settle_receive({:cdp, ^socket, %{"method" => "Page.stopScreencast"}})

    # 2. Failed stream_start immediately demonitors caller, and 40 concurrent/duplicate
    # stop_stream casts dedup via pending_stops without overflowing queue or stopping Driver.
    assert {:error, "tab_not_found"} =
             Driver.request(driver, "stream_start", %{
               "tab_id" => "missing-tab",
               "viewer_id" => "bad-viewer"
             })

    assert map_size(:sys.get_state(driver).stream_monitors) == 0

    SystemsRuntime.Proc.send(socket, {:hold_method, "Page.startScreencast"})

    holder =
      SystemsRuntime.Task.async(fn ->
        Driver.request(driver, "stream_start", %{"tab_id" => "tab-1", "viewer_id" => "hold-v"})
      end)

    settle_receive({:cdp, ^socket, %{"method" => "Page.startScreencast"}})

    for i <- 1..40 do
      GenServer.cast(driver, {:stop_stream, "tab-1", "flood-#{i}"})
      GenServer.cast(driver, {:stop_stream, "tab-1", "flood-#{i}"})
    end

    # :sys.get_state/1 acts as a synchronous barrier for the 80 casts without blocking on
    # SystemsClock.awaiting (which is waiting for the intentionally held Page.startScreencast).
    driver_state = :sys.get_state(driver)
    assert SystemsRuntime.Proc.alive?(driver)
    assert MapSet.size(driver_state.pending_stops) == 40

    SystemsRuntime.Proc.send(socket, {:release_method, "Page.startScreencast"})
    assert {:ok, %{"streaming" => true}} = settled_await(holder)
    GenServer.cast(driver, {:stop_stream, "tab-1", "hold-v"})
    settle_receive({:cdp, ^socket, %{"method" => "Page.stopScreencast"}})
    settle()
    assert SystemsRuntime.Proc.alive?(driver)
    assert MapSet.size(:sys.get_state(driver).pending_stops) == 0

    # 3. Controller with valid future lease connects to SSE; control is revoked/replaced in DB
    # AFTER BrowserBindings.get(owner) reads old row and BEFORE heartbeat -> first SSE reports
    # can_control: false.
    viewer_id = SystemsRuntime.Proc.uuid()

    command_path =
      "/v1/comma/workspaces/#{workspace["id"]}/browsers/#{owner.agent_id}/#{owner.session_id}"

    :post
    |> json_conn(command_path, %{
      "operation" => "take_control",
      "viewer_id" => viewer_id,
      "args" => %{}
    })
    |> put_req_header("authorization", "Bearer " <> session["token"])
    |> CommaWeb.Router.call(@opts)
    |> expect_json(200)

    SystemsRuntime.Proc.send(socket, {:hold_method, "Page.startScreencast"})

    stream_path =
      "/v1/comma/workspaces/#{workspace["id"]}/browsers/#{owner.agent_id}/#{owner.session_id}/events?tab_id=tab-1&viewer_id=#{viewer_id}"

    stream_task =
      SystemsRuntime.Task.async(fn ->
        :get
        |> conn(stream_path)
        |> put_req_header("authorization", "Bearer " <> session["token"])
        |> CommaWeb.Router.call(@opts)
      end)

    # stream_task has already loaded the valid future row and is paused in stream_start.
    settle_receive({:cdp, ^socket, %{"method" => "Page.startScreencast"}})

    # Revoke control in DB before stream_start completes and run_stream calls heartbeat.
    SalixStore.Repo.update_all(BrowserBindings.query(owner),
      set: [control: "agent", controller: nil, controller_expires_at: nil]
    )

    SystemsRuntime.Proc.send(socket, {:release_method, "Page.startScreencast"})
    settle()

    SystemsRuntime.Proc.send(stream_task.pid, {SalixWeb.EventStream, :draining})
    resp = settled_await(stream_task)
    assert resp.status == 200
    [first | _] = parse_sse_events(resp.resp_body)
    assert first["can_control"] == false
    settle_receive({:cdp, ^socket, %{"method" => "Page.stopScreencast"}})

    # 4. :dialog_closed deterministically arriving BEFORE worker :completed still reconciles
    # screencast_pending via pending_reconciles.
    SystemsRuntime.Proc.send(socket, {:hold_method, "Page.startScreencast"})

    start_task =
      SystemsRuntime.Task.async(fn ->
        Driver.request(driver, "stream_start", %{
          "tab_id" => "tab-1",
          "viewer_id" => "race-viewer"
        })
      end)

    settle_receive({:cdp, ^socket, %{"method" => "Page.startScreencast"}})
    SystemsRuntime.Proc.send(socket, {:clear_hold, "Page.startScreencast"})

    # Suspend the in-flight worker so {:dialog_closed, "sess-1"} is guaranteed to be processed
    # by Driver BEFORE the worker can deliver {:completed, ...}.
    %{pending: {worker_pid, _, _}, commands: %{conn: conn_pid}} = :sys.get_state(driver)
    :erlang.suspend_process(worker_pid)

    try do
      SystemsRuntime.Proc.send(
        socket,
        {:push_event,
         %{
           "method" => "Page.javascriptDialogOpening",
           "sessionId" => "sess-1",
           "params" => %{"type" => "alert", "message" => "Brief", "defaultPrompt" => ""}
         }}
      )

      settle_until(fn -> not is_nil(SalixAgent.Browser.Connection.dialog(conn_pid, "sess-1")) end)

      SystemsRuntime.Proc.send(
        socket,
        {:push_event,
         %{"method" => "Page.javascriptDialogClosed", "sessionId" => "sess-1", "params" => %{}}}
      )

      settle_until(fn -> is_nil(SalixAgent.Browser.Connection.dialog(conn_pid, "sess-1")) end)

      # Synchronous barrier on Driver proves :dialog_closed was already processed while
      # worker_pid is still pending (before :completed arrives).
      pre_state = :sys.get_state(driver)
      assert match?({^worker_pid, _, _}, pre_state.pending)
    after
      :erlang.resume_process(worker_pid)
    end

    assert {:ok, %{"streaming" => true}} = settled_await(start_task)
    settle_receive({:cdp, ^socket, %{"method" => "Page.startScreencast"}})

    # 5. Full 32-slot queue + multiple stream_stop + multiple :dialog_closed deduplicates
    # pending_reconciles by tab, keeps Driver alive, and reconciles screencast cleanly.
    GenServer.cast(driver, {:stop_stream, "tab-1", "race-viewer"})
    settle_receive({:cdp, ^socket, %{"method" => "Page.stopScreencast"}})
    settle()

    # Open a dialog so stream_start marks screencast_pending for tab-1.
    SystemsRuntime.Proc.send(
      socket,
      {:push_event,
       %{
         "method" => "Page.javascriptDialogOpening",
         "sessionId" => "sess-1",
         "params" => %{"type" => "alert", "message" => "QueueFull", "defaultPrompt" => ""}
       }}
    )

    settle_until(fn -> match?({:ok, %{"type" => "alert"}}, Driver.dialog(driver, "tab-1")) end)

    assert {:ok, %{"streaming" => true}} =
             Driver.request(driver, "stream_start", %{
               "tab_id" => "tab-1",
               "viewer_id" => "q-viewer-0"
             })

    # Hold a tabs command so Driver.pending != nil, then fill all 32 slots of Driver.queue.
    SystemsRuntime.Proc.send(socket, {:hold_method, "Target.getTargets"})

    blocker =
      SystemsRuntime.Task.async(fn ->
        Driver.request(driver, "tabs", %{})
      end)

    settle_receive({:cdp, ^socket, %{"method" => "Target.getTargets"}})

    queued_tasks =
      for i <- 1..32 do
        SystemsRuntime.Task.async(fn ->
          Driver.request(driver, "stream_start", %{
            "tab_id" => "tab-1",
            "viewer_id" => "q-fill-#{i}"
          })
        end)
      end

    # Wait until all 32 queue slots are full, then flood stream_stop and :dialog_closed.
    wait_full = fn wait_full ->
      if :queue.len(:sys.get_state(driver).queue) == 32,
        do: :ok,
        else: wait_full.(wait_full)
    end

    wait_full.(wait_full)

    for i <- 1..10 do
      GenServer.cast(driver, {:stop_stream, "tab-1", "extra-stop-#{i}"})
      SystemsRuntime.Proc.send(driver, {:dialog_closed, "sess-1"})
    end

    full_state = :sys.get_state(driver)
    assert SystemsRuntime.Proc.alive?(driver)
    assert :queue.len(full_state.queue) == 32
    assert MapSet.size(full_state.pending_stops) == 10
    assert MapSet.equal?(full_state.pending_reconciles, MapSet.new(["tab-1"]))

    # Close dialog and release blocker -> Driver drains pending_stops -> pending_reconciles -> queue
    # and auto-restarts Page.startScreencast without ever crashing.
    SystemsRuntime.Proc.send(
      socket,
      {:push_event,
       %{"method" => "Page.javascriptDialogClosed", "sessionId" => "sess-1", "params" => %{}}}
    )

    SystemsRuntime.Proc.send(socket, {:release_method, "Target.getTargets"})
    assert {:ok, _} = settled_await(blocker)
    settle_receive({:cdp, ^socket, %{"method" => "Page.startScreencast"}})

    for t <- queued_tasks do
      _ = settled_await(t)
    end

    assert SystemsRuntime.Proc.alive?(driver)
    assert MapSet.size(:sys.get_state(driver).pending_reconciles) == 0

    # 6. Dialog B opening and closing while dialog_closed_hook from Dialog A is in flight
    # still records pending_reconciles and auto-restarts Page.startScreencast with no other commands.
    for v <- ["q-viewer-0" | Enum.map(1..32, &"q-fill-#{&1}")] do
      GenServer.cast(driver, {:stop_stream, "tab-1", v})
    end

    settle_receive({:cdp, ^socket, %{"method" => "Page.stopScreencast"}})
    settle()

    # Open Dialog A, start stream -> screencast_pending has tab-1.
    SystemsRuntime.Proc.send(
      socket,
      {:push_event,
       %{
         "method" => "Page.javascriptDialogOpening",
         "sessionId" => "sess-1",
         "params" => %{"type" => "alert", "message" => "Dialog A", "defaultPrompt" => ""}
       }}
    )

    settle_until(fn -> match?({:ok, %{"type" => "alert"}}, Driver.dialog(driver, "tab-1")) end)

    assert {:ok, %{"streaming" => true}} =
             Driver.request(driver, "stream_start", %{
               "tab_id" => "tab-1",
               "viewer_id" => "hook-reentry-v"
             })

    # Hold Page.startScreencast so dialog_closed_hook from Dialog A stays in flight.
    SystemsRuntime.Proc.send(socket, {:hold_method, "Page.startScreencast"})

    SystemsRuntime.Proc.send(
      socket,
      {:push_event,
       %{"method" => "Page.javascriptDialogClosed", "sessionId" => "sess-1", "params" => %{}}}
    )

    settle_receive({:cdp, ^socket, %{"method" => "Page.startScreencast"}})
    SystemsRuntime.Proc.send(socket, {:clear_hold, "Page.startScreencast"})

    # Suspend the in-flight dialog_closed_hook worker, open & close Dialog B so
    # {:dialog_closed, "sess-1"} arrives at Driver while dialog_closed_hook is still running.
    %{pending: {hook_worker, _, _}, pending_op: "dialog_closed_hook"} = :sys.get_state(driver)
    :erlang.suspend_process(hook_worker)

    try do
      SystemsRuntime.Proc.send(
        socket,
        {:push_event,
         %{
           "method" => "Page.javascriptDialogOpening",
           "sessionId" => "sess-1",
           "params" => %{"type" => "alert", "message" => "Dialog B", "defaultPrompt" => ""}
         }}
      )

      settle_until(fn -> not is_nil(SalixAgent.Browser.Connection.dialog(conn_pid, "sess-1")) end)

      SystemsRuntime.Proc.send(
        socket,
        {:push_event,
         %{"method" => "Page.javascriptDialogClosed", "sessionId" => "sess-1", "params" => %{}}}
      )

      settle_until(fn -> is_nil(SalixAgent.Browser.Connection.dialog(conn_pid, "sess-1")) end)

      mid_state = :sys.get_state(driver)
      assert mid_state.pending_op == "dialog_closed_hook"
      assert MapSet.member?(mid_state.pending_reconciles, "tab-1")
    after
      :erlang.resume_process(hook_worker)
    end

    # With NO other Driver commands, the queued pending_reconciles runs a follow-up
    # dialog_closed_hook -> Page.startScreencast and clears screencast_pending.
    settle_receive({:cdp, ^socket, %{"method" => "Page.startScreencast"}})
    settle()
    final_state = :sys.get_state(driver)
    refute MapSet.member?(final_state.commands.screencast_pending, "tab-1")
    assert MapSet.size(final_state.pending_reconciles) == 0
  end

  defp parse_sse_events(body) do
    body
    |> String.split("\n\n", trim: true)
    |> Enum.filter(&String.starts_with?(&1, "data: "))
    |> Enum.map(fn chunk ->
      chunk |> String.replace_prefix("data: ", "") |> Jason.decode!()
    end)
  end

  defp email_login!(email) do
    login =
      :post
      |> json_conn("/v1/comma/auth/email/login", %{"email" => email})
      |> put_req_header("x-comma-session-transport", "bearer")
      |> CommaWeb.Router.call(@opts)
      |> CommaWeb.AuthAbuseTestSupport.continue_http()
      |> expect_json(200)

    :post
    |> json_conn("/v1/comma/auth/email/verify", %{
      "challenge_id" => login["challenge_id"],
      "code" => login["code"]
    })
    |> put_req_header("x-comma-session-transport", "bearer")
    |> CommaWeb.Router.call(@opts)
    |> CommaWeb.AuthAbuseTestSupport.continue_http()
    |> expect_json(200)
  end

  defp json_conn(method, path, body) do
    method
    |> conn(path, Jason.encode!(body))
    |> put_req_header("content-type", "application/json")
  end

  defp expect_json(conn, status) do
    assert conn.status == status, "expected #{status}, got #{conn.status}: #{conn.resp_body}"
    Jason.decode!(conn.resp_body)
  end

  defp restore_env(app, key, nil), do: SystemsRuntime.delete_env(app, key)
  defp restore_env(app, key, value), do: SystemsRuntime.put_env(app, key, value)
end
