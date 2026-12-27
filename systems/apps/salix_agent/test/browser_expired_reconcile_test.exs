defmodule SalixAgent.BrowserExpiredReconcileTest do
  use SystemsClock.Case, async: false

  alias SalixAgent.Browser
  alias SalixAgent.Browser.Driver
  alias SalixStore.{BrowserBindings, BrowserSettings}

  defmodule DropSocket do
    def init(owner), do: {:ok, owner}

    def handle_in({data, _}, owner) do
      msg = Jason.decode!(data)
      SystemsRuntime.Proc.send(owner, {:cdp, SystemsRuntime.Proc.self(), msg})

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
            })}, owner}

        "Target.attachToTarget" ->
          {:push, {:text, Jason.encode!(%{id: msg["id"], result: %{sessionId: "sess-1"}})}, owner}

        "Page.navigate" ->
          # Drop the socket after receiving a mutating command so outcome is genuinely unknown.
          {:stop, :normal, owner}

        _ ->
          {:push, {:text, Jason.encode!(%{id: msg["id"], result: %{}})}, owner}
      end
    end

    def handle_info(_, owner), do: {:ok, owner}
  end

  defmodule FakeCdpPlug do
    import Plug.Conn

    def init(owner), do: owner

    def call(%Plug.Conn{request_path: "/expired"} = conn, _owner) do
      send_resp(conn, 404, ~s({"error":"Session not found"}))
    end

    def call(%Plug.Conn{request_path: "/live"} = conn, owner) do
      WebSockAdapter.upgrade(conn, DropSocket, owner, [])
    end
  end

  defmodule FakeProvider do
    use GenServer

    def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

    def set_mode(mode), do: GenServer.call(__MODULE__, {:set_mode, mode})

    def create(_, _), do: {:ok, %{"sessionId" => "prov-1"}}
    def close(_, _), do: {:ok, %{}}
    def status(row, _), do: GenServer.call(__MODULE__, {:status, row.provider_id})
    def connection(row, _), do: GenServer.call(__MODULE__, {:connection, row.provider_id})

    @impl true
    def init(opts) do
      {:ok, %{port: Keyword.fetch!(opts, :port), mode: :live}}
    end

    @impl true
    def handle_call({:set_mode, mode}, _, state), do: {:reply, :ok, %{state | mode: mode}}

    def handle_call({:status, _}, _, %{mode: :expired} = state),
      do: {:reply, {:ok, :expired}, state}

    def handle_call({:status, _}, _, %{mode: :fail_status} = state),
      do: {:reply, {:error, :browser_provider_unavailable}, state}

    def handle_call({:status, _}, _, %{mode: :crash_status} = _state),
      do: raise("simulated provider crash")

    def handle_call({:status, _}, _, state), do: {:reply, {:ok, :active}, state}

    def handle_call({:connection, _}, _, %{mode: mode, port: port} = state)
        when mode in [:expired, :fail_status] do
      {:reply, [url: "ws://127.0.0.1:#{port}/expired"], state}
    end

    def handle_call({:connection, _}, _, %{port: port} = state) do
      {:reply, [url: "ws://127.0.0.1:#{port}/live"], state}
    end
  end

  setup do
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

    old_key = SystemsRuntime.get_env(:salix_store, :compute_workload_credential_secret)
    old_provider = SystemsRuntime.get_env(:salix_agent, :browser_provider)

    SystemsRuntime.put_env(
      :salix_store,
      :compute_workload_credential_secret,
      Base.encode64(String.duplicate("k", 32))
    )

    SystemsRuntime.put_env(:salix_agent, :browser_provider, FakeProvider)

    on_exit(fn ->
      if old_key,
        do: SystemsRuntime.put_env(:salix_store, :compute_workload_credential_secret, old_key),
        else: SystemsRuntime.delete_env(:salix_store, :compute_workload_credential_secret)

      if old_provider,
        do: SystemsRuntime.put_env(:salix_agent, :browser_provider, old_provider),
        else: SystemsRuntime.delete_env(:salix_agent, :browser_provider)
    end)

    :ok
  end

  defp fresh_owner do
    id = SystemsRuntime.Proc.unique_integer([:positive])
    tenant = "tnt_exp_#{id}"

    assert {:ok, _} =
             BrowserSettings.put(tenant, %{
               "mode" => "override",
               "account_id" => String.duplicate("a", 32),
               "api_token" => "local"
             })

    %{
      tenant_id: tenant,
      group_id: "grp_exp_#{id}",
      agent_id: "ag_exp_#{id}",
      session_id: "ses_exp_#{id}"
    }
  end

  defp seed_ready_binding(owner, provider_id \\ "prov-1") do
    {:ok, settings} = BrowserSettings.resolve(owner.tenant_id)
    {:ok, row} = BrowserBindings.reserve(owner, settings)
    {:ok, restoring} = BrowserBindings.record_provider(row, provider_id)
    {:ok, ready} = BrowserBindings.finish(restoring, %{status: "ready"})
    ready
  end

  test "HTTP 404 on WebSocket upgrade expires the binding for tabs, snapshot, take_control and request_control" do
    FakeProvider.set_mode(:expired)

    for {op, args, principal} <- [
          {"tabs", %{}, "human"},
          {"snapshot", %{"tab_id" => "tab-1"}, "human"},
          {"take_control", %{}, "human"},
          {"request_control", %{}, :agent}
        ] do
      owner = fresh_owner()
      seed_ready_binding(owner)

      assert {:error, :browser_not_ready} = Browser.execute(owner, op, args, principal)
      closed = BrowserBindings.get(owner)
      assert closed.status == "closed"
      assert is_nil(closed.pending)
    end
  end

  test "transient status failure with unreachable driver releases pending on tabs without closing binding" do
    owner = fresh_owner()
    seed_ready_binding(owner)
    FakeProvider.set_mode(:fail_status)

    assert {:error, :browser_driver_unavailable} = Browser.execute(owner, "tabs", %{}, "human")
    row = BrowserBindings.get(owner)
    assert row.status == "ready"
    assert is_nil(row.pending)
  end

  test "mutating command that disconnects after WebSocket upgrade retains pending lock" do
    owner = fresh_owner()
    row = seed_ready_binding(owner)
    on_exit(fn -> Driver.stop(row) end)
    FakeProvider.set_mode(:live)

    assert {:ok, %{"tabs" => [%{"tab_id" => tab}]}} = Browser.execute(owner, "tabs", %{}, "human")

    assert {:error, :browser_outcome_unknown} =
             Browser.execute(
               owner,
               "navigate",
               %{"tab_id" => tab, "url" => "https://example.test"},
               :agent
             )

    current = BrowserBindings.get(owner)
    assert current.status == "ready"
    assert is_binary(current.pending)
    assert {:error, :browser_outcome_pending} = Browser.execute(owner, "tabs", %{}, "human")
  end

  test "reconcile_expired closes stranded expired bindings, handles superseded close, and fails open on errors" do
    owner = fresh_owner()
    row = seed_ready_binding(owner)
    FakeProvider.set_mode(:expired)

    # Stranded pending lock on an expired session is cleaned up.
    {:ok, claimed} = BrowserBindings.claim(owner, "human", "tabs")
    assert is_binary(claimed.pending)
    assert {:ok, :expired} = Browser.reconcile_expired(claimed)
    closed = BrowserBindings.get(owner)
    assert closed.status == "closed"
    assert is_nil(closed.pending)

    # Concurrent stale snapshot after another caller closed the row still returns {:ok, :expired}.
    assert {:ok, :expired} = Browser.reconcile_expired(row)

    # Concurrent stale snapshot after the same session reopened a newer browser (prov-2)
    # returns {:error, :browser_operation_superseded} and does not close prov-2.
    reopened = seed_ready_binding(owner, "prov-2")
    assert {:error, :browser_operation_superseded} = Browser.reconcile_expired(row)
    current = BrowserBindings.get(owner)
    assert current.status == "ready"
    assert current.provider_id == reopened.provider_id

    # Provider crash fails open without raising into GET /browsers.
    owner2 = fresh_owner()
    fresh = seed_ready_binding(owner2)
    FakeProvider.set_mode(:crash_status)
    assert {:error, _} = Browser.reconcile_expired(fresh)
    assert BrowserBindings.get(owner2).status == "ready"
  end
end
