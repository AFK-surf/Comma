defmodule CommaWeb.ClientRelaySocketTest do
  @moduledoc """
  What the station mesh and client relay counters say of a real client: from the
  ticket it asks for with its session to the end of its relay socket, read from
  `/metrics` as Prometheus reads it.
  """
  use SystemsClock.Case, async: false

  require SystemsRuntime.Proc

  alias Comma.{Accounts, Repo}
  alias Comma.Auth.OneTimeCredentials
  alias Comma.Data.{Workspace, WorkspaceMembership}
  alias CommaWeb.ClientRelaySocket
  alias CommaWeb.TestSupport.RouterClient
  alias SalixStore.Ids
  alias SalixWeb.StationRelay

  @pion "electron/macos/2.0.0-pion.9"
  @requests "comma_product_station_mesh_requests_total"
  @sessions "comma_product_client_relay_sessions_total"
  @drops "comma_product_client_relay_drops_total"

  defmodule RelayClient do
    use WebSockex

    def start(url), do: WebSockex.start(url, __MODULE__, SystemsRuntime.Proc.self())

    @impl true
    def handle_frame({:text, text}, test) do
      SystemsRuntime.Proc.send(test, {:frame, Jason.decode!(text)})
      {:ok, test}
    end

    @impl true
    def handle_cast({:send, frame}, test), do: {:reply, frame, test}
    def handle_cast(:close, test), do: {:close, test}
  end

  setup do
    owner = CommaWeb.TestRepoSandbox.start_owner!(:transaction)
    Comma.AuthChallengeStore.Memory.reset!()
    prior = SystemsRuntime.get_env(:comma_core, :stations)
    prior_salix = SystemsRuntime.get_env(:salix_store, :stations)
    # Salix keeps the keys outside this test's transaction.
    SalixStore.Repo.delete_all(SalixStore.Stations.SigningKeys.Key)
    SystemsRuntime.put_env(:salix_store, :stations, kek: SystemsRuntime.Proc.random_bytes(32))

    SystemsRuntime.put_env(:comma_core, :stations,
      origin: "https://api.comma.test",
      relay_urls: ["https://relay.comma.test"]
    )

    on_exit(fn ->
      SystemsRuntime.put_env(:comma_core, :stations, prior || [])
      SystemsRuntime.put_env(:salix_store, :stations, prior_salix || [])
      SystemsRuntime.delete_env(:salix_web, :station_relay_node_budget)
      CommaWeb.TestRepoSandbox.stop_owner(owner)
    end)

    {user, session} = user!("relay-metrics")
    %{user: user, session: session, workspace: workspace!(user)}
  end

  test "a client's mesh requests are counted by kind, client and answer", ctx do
    path = "/v1/comma/workspaces/#{ctx.workspace.id}"
    device = %{"device" => keypair().id}

    counted =
      deltas(fn ->
        assert %{status: 200} = http(:get, "/v1/comma/stations/me", ctx.session, @pion)

        assert %{status: 200} =
                 http(:post, path <> "/station-credential", ctx.session, @pion, device)

        assert %{status: 400} =
                 http(:post, path <> "/station-credential", ctx.session, @pion, %{
                   "device" => "not-a-key"
                 })

        assert %{status: 200} = ticket(ctx, "web/macos/1.0.0")
        assert %{status: 200} = ticket(ctx, "tenant-secret/evil-os/1.0-pion")
        assert %{status: 200} = ticket(ctx, nil)
      end)

    assert counted == %{
             request("stations_me", "ok", "pion", "macos") => 1,
             request("credential", "ok", "pion", "macos") => 1,
             request("credential", "error", "pion", "macos") => 1,
             request("relay_ticket", "ok", "other", "web") => 1,
             request("relay_ticket", "ok", "other", "other") => 1,
             request("relay_ticket", "ok", "unknown", "unknown") => 1
           }

    refute metrics() =~ ~r/tenant-secret|evil-os/
  end

  test "a limited and an unavailable ticket are told apart", ctx do
    # Fifty tickets a person in a window.
    for _ <- 1..50, do: assert(%{status: 200} = ticket(ctx, @pion))

    assert deltas(fn -> assert %{status: 429} = ticket(ctx, @pion) end) ==
             %{request("relay_ticket", "rate_limited", "pion", "macos") => 1}

    unavailable_tickets!()

    assert deltas(fn -> assert %{status: 503} = ticket(ctx, @pion) end) ==
             %{request("relay_ticket", "unavailable", "pion", "macos") => 1}
  end

  test "a client registers over a real socket and closes it, once per ticket", ctx do
    base = SalixIM.TestSupport.BanditServer.serve_shared!(CommaWeb.Router)
    %{status: 200, body: %{"ticket" => ticket}} = ticket(ctx, @pion)

    # The client the socket claims in its URL is not the one that is counted.
    url =
      String.replace(base, "http", "ws") <>
        "/v1/comma/station-relay?variant=electron&platform=linux&ticket=" <>
        URI.encode_www_form(ticket)

    counted =
      deltas(fn ->
        {:ok, client} = RelayClient.start(url)

        challenge =
          SystemsRuntime.Proc.receive do
            {:frame, %{"type" => "challenge", "challenge" => challenge}} -> challenge
          end

        device = keypair()
        register = register(ticket, challenge, device)
        WebSockex.cast(client, {:send, {:text, register}})

        SystemsRuntime.Proc.receive do
          {:frame, %{"type" => "registered"}} -> :ok
        end

        # The server's process of this socket, which has counted the end once it is gone.
        scope = {ctx.workspace.salix_tenant_id, ctx.workspace.salix_group_id}
        key = Base.decode16!(device.id, case: :lower)
        [socket] = :pg.get_members(StationRelay.PG, {:endpoint, scope, key})
        ref = SystemsRuntime.Proc.monitor(socket)
        WebSockex.cast(client, :close)

        SystemsRuntime.Proc.receive do
          {:DOWN, ^ref, :process, ^socket, _reason} -> :ok
        end

        # The ticket was for one socket.
        assert {:error, %WebSockex.RequestError{code: 401}} = RelayClient.start(url)
      end)

    assert counted == %{
             session("registered", "pion", "macos") => 1,
             session("closed_peer", "pion", "macos") => 1,
             session("invalid_ticket", "unknown", "unknown") => 1
           }
  end

  test "each limit's lost packets are counted by reason", ctx do
    state = registered(ctx, @pion)
    scope = {ctx.workspace.salix_tenant_id, ctx.workspace.salix_group_id}
    station = SystemsRuntime.Proc.random_bytes(32)
    test = SystemsRuntime.Proc.self()

    # A station's socket that reads nothing from its mailbox.
    stalled =
      SystemsRuntime.Proc.spawn_link(fn ->
        :ok = :pg.join(StationRelay.PG, {:endpoint, scope, station}, SystemsRuntime.Proc.self())
        SystemsRuntime.Proc.send(test, :stalled)

        SystemsRuntime.Proc.receive do
          :let_go -> :ok
        end
      end)

    SystemsRuntime.Proc.receive do
      :stalled -> :ok
    end

    send_packet = fn state ->
      {:ok, state} =
        ClientRelaySocket.handle_in({<<1, station::binary, "p">>, opcode: :binary}, state)

      state
    end

    unlimited = {1_000_000_000, 1_000_000_000}
    SystemsRuntime.put_env(:salix_web, :station_relay_node_budget, unlimited)
    state = Enum.reduce(1..128, state, fn _, state -> send_packet.(state) end)

    assert deltas(fn -> send_packet.(send_packet.(state)) end) == %{
             drop("mailbox_full") => 2
           }

    SystemsRuntime.put_env(:salix_web, :station_relay_node_budget, {0, 0})
    assert deltas(fn -> send_packet.(state) end) == %{drop("node_budget") => 1}

    # A window that opened this moment and has carried all it may.
    spent = %{
      state.relay
      | window_start: SystemsClock.monotonic_time(:millisecond) + 60_000,
        window_packets: 4096
    }

    assert deltas(fn -> send_packet.(%{state | relay: spent}) end) == %{drop("rate_limit") => 1}
    SystemsRuntime.Proc.send(stalled, :let_go)
  end

  test "each way a socket ends is counted once, for the client its ticket was given to", ctx do
    electron = "electron/windows/1.0.8"
    silent = 180_001

    # {what ends it, the close frame, the outcome}
    ends = [
      {&ClientRelaySocket.handle_info(:check, %{&1 | last_heard: &1.last_heard - silent}),
       {4008, "silent"}, "closed_silent"},
      {&ClientRelaySocket.handle_info(:lifetime, &1), {4010, "renew"}, "closed_renew"},
      {&ClientRelaySocket.handle_info(:check, %{&1 | user_id: "left"}), {4004, "not_a_member"},
       "closed_not_member"}
    ]

    for {ending, close, outcome} <- ends do
      state = registered(ctx, electron)

      counted =
        deltas(fn ->
          assert {:stop, :normal, ^close, state} = ending.(state)
          ClientRelaySocket.terminate(:normal, state)
        end)

      assert counted == %{session(outcome, "electron", "windows") => 1}
    end

    # What the server's own socket says when the socket did not decide it.
    for {reason, outcome} <- [
          {:remote, "closed_peer"},
          {{:error, :closed}, "closed_peer"},
          {{:error, :econnreset}, "closed_peer"},
          {{:error, :client_frame_without_mask}, "other"},
          {{:error, :max_frame_size_exceeded}, "other"},
          {{:error, {:deserializing, :unreadable}}, "other"},
          {:timeout, "closed_silent"},
          {:shutdown, "other"}
        ] do
      state = registered(ctx, electron)

      assert deltas(fn -> ClientRelaySocket.terminate(reason, state) end) ==
               %{session(outcome, "electron", "windows") => 1}
    end

    {state, _challenge, ticket} = opened(ctx, electron)
    refused = register(ticket, "another challenge", keypair())

    counted =
      deltas(fn ->
        assert {:stop, :normal, {4003, "registration_refused"}, state} =
                 ClientRelaySocket.handle_in({refused, opcode: :text}, state)

        ClientRelaySocket.terminate(:normal, state)
      end)

    assert counted == %{session("registration_refused", "electron", "windows") => 1}
  end

  test "a ticket from before it named its client counts as unknown", ctx do
    {:ok, grant} =
      OneTimeCredentials.issue(
        "station_relay",
        %{
          "tenant_id" => ctx.workspace.salix_tenant_id,
          "group_id" => ctx.workspace.salix_group_id,
          "user_id" => ctx.user["id"]
        },
        60,
        ctx.user["id"]
      )

    {:ok, member} = Comma.Stations.redeem_relay_ticket(grant.id <> "." <> grant.secret)
    {:push, {:text, _challenge}, state} = ClientRelaySocket.init(member)

    assert deltas(fn -> ClientRelaySocket.terminate(:remote, state) end) ==
             %{session("closed_peer", "unknown", "unknown") => 1}
  end

  test "an upgrade while tickets cannot be read is unavailable, not a bad ticket" do
    unavailable_tickets!()

    conn =
      Plug.Test.conn(:get, "/v1/comma/station-relay?ticket=station_relay_x.y")
      |> Plug.Conn.put_req_header("upgrade", "websocket")

    assert deltas(fn -> assert %{status: 503} = ClientRelaySocket.upgrade(conn) end) ==
             %{session("unavailable", "unknown", "unknown") => 1}
  end

  defmodule UnavailableStore do
    def reserve_attempt(_challenge, _ttl_seconds, _opts), do: {:error, :redis_unavailable}
    def verify(_id, _digest, _attempts), do: {:error, :redis_unavailable}
  end

  defp unavailable_tickets! do
    auth = SystemsRuntime.get_env(:comma_core, :auth, [])
    on_exit(fn -> SystemsRuntime.put_env(:comma_core, :auth, auth) end)
    broken = Keyword.put(auth, :challenge_store, __MODULE__.UnavailableStore)
    SystemsRuntime.put_env(:comma_core, :auth, broken)
  end

  # ── a client ───────────────────────────────────────────────────────────

  defp ticket(ctx, client),
    do:
      http(
        :post,
        "/v1/comma/workspaces/#{ctx.workspace.id}/station-relay",
        ctx.session,
        client,
        %{}
      )

  defp http(method, path, session, client, body \\ nil) do
    headers = [{"authorization", "Bearer " <> session["token"]}]
    headers = if client, do: [{"x-comma-client", client} | headers], else: headers
    json = if body, do: [json: body], else: []
    RouterClient.request!(method, path, [headers: headers, retry: false] ++ json)
  end

  # The socket as its process, from a ticket asked for over HTTP.
  defp opened(ctx, client) do
    %{status: 200, body: %{"ticket" => ticket}} = ticket(ctx, client)
    {:ok, member} = Comma.Stations.redeem_relay_ticket(ticket)
    {:push, {:text, text}, state} = ClientRelaySocket.init(member)
    {state, Jason.decode!(text)["challenge"], ticket}
  end

  defp registered(ctx, client) do
    {state, challenge, ticket} = opened(ctx, client)
    register = register(ticket, challenge, keypair())

    assert {:push, {:text, ~s({"type":"registered"})}, state} =
             ClientRelaySocket.handle_in({register, opcode: :text}, state)

    state
  end

  defp register(ticket, challenge, device) do
    [ticket_id, _secret] = String.split(ticket, ".", parts: 2)

    signature =
      SystemsRuntime.Proc.sign(:eddsa, :none, "comma-salix-relay-v1:#{ticket_id}:#{challenge}", [
        device.seed,
        :ed25519
      ])

    Jason.encode!(%{
      "type" => "register",
      "endpoint_id" => device.id,
      "signature" => Base.encode64(signature)
    })
  end

  defp keypair do
    {public, seed} = SystemsRuntime.Proc.generate_key(:eddsa, :ed25519)
    %{id: Base.encode16(public, case: :lower), seed: seed}
  end

  # ── /metrics ───────────────────────────────────────────────────────────

  defp request(kind, outcome, variant, platform),
    do: ~s(#{@requests}{kind="#{kind}",outcome="#{outcome}",) <> client(variant, platform)

  defp session(outcome, variant, platform),
    do: ~s(#{@sessions}{outcome="#{outcome}",) <> client(variant, platform)

  defp client(variant, platform), do: ~s(platform="#{platform}",variant="#{variant}"})

  defp drop(reason), do: ~s(#{@drops}{reason="#{reason}"})

  # Every series of the three counters that `fun` moved, and by how much.
  defp deltas(fun) do
    before = series()
    fun.()

    for {name, value} <- series(),
        moved = value - Map.get(before, name, 0),
        moved != 0,
        into: %{} do
      {name, moved}
    end
  end

  defp series do
    for line <- String.split(metrics(), "\n"),
        String.starts_with?(line, [@requests <> "{", @sessions <> "{", @drops <> "{"]),
        into: %{} do
      [name, value] = String.split(line, " ")
      {name, String.to_integer(value)}
    end
  end

  defp metrics do
    conn = SystemsObservability.Router.call(Plug.Test.conn(:get, "/metrics"), [])
    assert conn.status == 200
    conn.resp_body
  end

  # ── a Workspace ────────────────────────────────────────────────────────

  defp user!(name) do
    {:ok, user} =
      Accounts.create_user(%{
        "email" => "#{name}-#{SystemsRuntime.Proc.unique_integer([:positive])}@example.test"
      })

    {:ok, session} = Accounts.create_session(user["id"], client_kind: "electron")
    {user, session}
  end

  defp workspace!(user) do
    {:ok, %{"tenant_id" => tenant}} = Salix.Control.Tenants.create(%{"name" => "Relay"})
    {:ok, %{"group_id" => group}} = Salix.Control.Groups.create(%{"name" => "Relay"}, tenant)

    workspace =
      Repo.insert!(%Workspace{
        id: "wsp_relay_metrics_#{SystemsRuntime.Proc.unique_integer([:positive])}",
        owner_user_id: user["id"],
        salix_tenant_id: tenant,
        salix_group_id: group,
        group_generation: "relay-test",
        salix_router_agent_id: Ids.new_agent_id(group),
        salix_worker_agent_id: Ids.new_agent_id(group),
        billing_owner_id: "relay-test",
        name: "Relay",
        status: "active"
      })

    Repo.insert!(%WorkspaceMembership{
      workspace_id: workspace.id,
      user_id: user["id"],
      role: "owner",
      status: "active"
    })

    workspace
  end
end
