defmodule CommaWeb.StationEndpointsTest do
  require SystemsRuntime.Proc

  use SystemsClock.Case, async: false

  alias Comma.{Accounts, Repo}
  alias Comma.Data.{Workspace, WorkspaceMembership}
  alias SalixStore.Ids

  @origin "https://api.comma.test"

  defmodule Station do
    use WebSockex

    def start(base, station, opts \\ []) do
      ts = Keyword.get(opts, :ts, SystemsClock.system_time(:second))

      message =
        "comma-station-connect-v1:#{Keyword.get(opts, :origin, "https://api.comma.test")}:#{station.id}:#{ts}"

      WebSockex.start(
        String.replace(base, "http", "ws") <> "/v1/comma/stations/connect",
        __MODULE__,
        %{test: SystemsRuntime.Proc.self(), as: Keyword.get(opts, :as)},
        extra_headers: [
          {"x-comma-station-station", station.id},
          {"x-comma-station-ts", "#{ts}"},
          {"x-comma-station-signature", CommaWeb.StationEndpointsTest.sign(station, message)},
          {"x-comma-station-version", "0.1.9"}
        ]
      )
    end

    @impl true
    def handle_frame({:text, "pong"}, state) do
      SystemsRuntime.Proc.send(state.test, :pong)
      {:ok, state}
    end

    def handle_frame({:text, text}, %{as: nil} = state) do
      if String.contains?(text, ~s("type":"tool")),
        do: SystemsRuntime.Proc.send(state.test, {:tool_text, text})

      SystemsRuntime.Proc.send(state.test, {:frame, Jason.decode!(text)})
      {:ok, state}
    end

    # One of several stations of a test: its frames say which.
    def handle_frame({:text, text}, state) do
      SystemsRuntime.Proc.send(state.test, {:frame, state.as, Jason.decode!(text)})
      {:ok, state}
    end

    @impl true
    def handle_cast({:send, text}, state), do: {:reply, {:text, text}, state}

    @impl true
    def handle_disconnect(%{reason: reason}, state) do
      SystemsRuntime.Proc.send(state.test, {:closed, reason})
      {:ok, state}
    end
  end

  defmodule RelayClient do
    use WebSockex

    def start(url, headers \\ []),
      do: WebSockex.start(url, __MODULE__, %{}, extra_headers: headers)

    @impl true
    def handle_cast(:close, state), do: {:close, state}
  end

  setup do
    SalixStore.CutoverMarkers.record("group_ownership_markers_bft_v1", %{
      "phase" => "complete",
      "processed" => 0,
      "failed" => 0
    })

    SalixStore.CutoverMarkers.record("cmft_generation_protocol_v1", %{
      "phase" => "complete",
      "failed" => 0,
      "protocol_version" => 1
    })

    on_exit(fn ->
      import Ecto.Query, only: [from: 2]

      BridgeForTeams.Repo.delete_all(
        from(o in "organizations",
          where: like(o.billing_account_id, "ba_r%") or like(o.billing_account_id, "ba_cmft_%")
        )
      )
    end)

    owner = CommaWeb.TestRepoSandbox.start_owner!(:transaction)
    Comma.AuthChallengeStore.Memory.reset!()
    prior = SystemsRuntime.get_env(:comma_core, :stations)
    prior_salix = SystemsRuntime.get_env(:salix_store, :stations)
    # Salix keeps the roster and its keys outside this test's transaction.
    SalixStore.Repo.delete_all(SalixStore.Stations.SigningKeys.Key)
    SystemsRuntime.put_env(:salix_store, :stations, kek: SystemsRuntime.Proc.random_bytes(32))

    SystemsRuntime.put_env(:comma_core, :stations,
      origin: @origin,
      relay_urls: ["https://relay.comma.test"],
      gateway_keys: [String.duplicate("cd", 32)],
      release_manifest: %{
        "version" => "0.1.42",
        "build" => 42,
        "commit" => String.duplicate("ab", 20)
      }
    )

    on_exit(fn ->
      SystemsRuntime.put_env(:comma_core, :stations, prior || [])
      SystemsRuntime.put_env(:salix_store, :stations, prior_salix || [])
      CommaWeb.TestRepoSandbox.stop_owner(owner)
    end)

    {:ok, user} =
      Accounts.create_user(%{
        "email" => "station-#{SystemsRuntime.Proc.unique_integer([:positive])}@example.test"
      })

    {:ok, session} =
      Accounts.create_session(user["id"], client_kind: "ios", client_platform: "ios")

    workspace = workspace!(user)

    base = SalixIM.TestSupport.BanditServer.serve_shared!(CommaWeb.Router)
    %{user: user, session: session, workspace: workspace, base: base}
  end

  test "a member's device relays its packets to the Group's stations through Comma, once per ticket",
       ctx do
    ticket = fn session ->
      CommaWeb.TestSupport.RouterClient.request!(
        :post,
        "/v1/comma/workspaces/#{ctx.workspace.id}/station-relay",
        headers: auth(session),
        json: %{},
        retry: false
      )
    end

    assert %{status: 200, body: %{"ticket" => first, "url" => url}} = ticket.(ctx.session)
    assert url == "wss://api.comma.test/v1/comma/station-relay"
    local = String.replace(ctx.base, "http", "ws") <> "/v1/comma/station-relay?ticket="

    # A ticket opens one socket; another is refused before the upgrade.
    {:ok, opened} = RelayClient.start(local <> URI.encode_www_form(first))
    WebSockex.cast(opened, :close)

    assert {:error, %WebSockex.RequestError{code: 401}} =
             RelayClient.start(local <> URI.encode_www_form(first))

    # A page of the web app opens it too: a browser's WebSocket says its origin and carries no session header.
    %{status: 200, body: %{"ticket" => from_page}} = ticket.(ctx.session)
    origin = SystemsRuntime.get_env(:comma_web, :web_cookie_origin)

    {:ok, opened} =
      RelayClient.start(local <> URI.encode_www_form(from_page), [{"origin", origin}])

    WebSockex.cast(opened, :close)

    # The socket, as its process: the device proves its endpoint key, as a station's Connector does.
    %{status: 200, body: %{"ticket" => second}} = ticket.(ctx.session)
    {:ok, member} = Comma.Stations.redeem_relay_ticket(second)
    assert {:push, {:text, text}, state} = CommaWeb.ClientRelaySocket.init(member)
    %{"type" => "challenge", "challenge" => challenge} = Jason.decode!(text)

    device = keypair()
    [ticket_id, _secret] = String.split(second, ".", parts: 2)

    signature =
      SystemsRuntime.Proc.sign(
        :eddsa,
        :none,
        "comma-salix-relay-v1:#{ticket_id}:#{challenge}",
        [device.seed, :ed25519]
      )
      |> Base.encode64()

    register = %{"type" => "register", "endpoint_id" => device.id, "signature" => signature}

    assert {:push, {:text, ~s({"type":"registered"})}, state} =
             CommaWeb.ClientRelaySocket.handle_in({Jason.encode!(register), opcode: :text}, state)

    # A station of the Group carries its own endpoint: the device's packet reaches it, and its answer the device.
    scope = {ctx.workspace.salix_tenant_id, ctx.workspace.salix_group_id}
    station_key = Base.decode16!(keypair().id, case: :lower)
    device_key = Base.decode16!(device.id, case: :lower)

    :ok =
      :pg.join(
        SalixWeb.StationRelay.PG,
        {:endpoint, scope, station_key},
        SystemsRuntime.Proc.self()
      )

    assert {:ok, state} =
             CommaWeb.ClientRelaySocket.handle_in(
               {<<1, station_key::binary, "hello">>, opcode: :binary},
               state
             )

    assert_received {:station_relay_packet, ^device_key, ^scope, "hello"}

    assert {:push, {:binary, <<1, ^station_key::binary-size(32), "back">>}, _state} =
             CommaWeb.ClientRelaySocket.handle_info(
               {:station_relay_packet, station_key, scope, "back"},
               state
             )

    # A registration whose signature does not prove the key is refused.
    %{status: 200, body: %{"ticket" => third}} = ticket.(ctx.session)
    {:ok, member} = Comma.Stations.redeem_relay_ticket(third)
    {:push, _challenge, state} = CommaWeb.ClientRelaySocket.init(member)

    assert {:stop, :normal, {4003, "registration_refused"}, _state} =
             CommaWeb.ClientRelaySocket.handle_in({Jason.encode!(register), opcode: :text}, state)

    # Someone outside the Workspace gets no ticket.
    {:ok, stranger} =
      Accounts.create_user(%{
        "email" =>
          "relay-stranger-#{SystemsRuntime.Proc.unique_integer([:positive])}@example.test"
      })

    {:ok, stranger_session} =
      Accounts.create_session(stranger["id"], client_kind: "ios", client_platform: "ios")

    assert %{status: 404} = ticket.(stranger_session)
  end

  test "install script and release manifest are public" do
    assert %{status: 200, body: script} =
             CommaWeb.TestSupport.RouterClient.request!(:get, "/stations/install.sh",
               retry: false
             )

    assert script =~ ~s(origin="#{@origin}")
    assert script =~ ~s(token="${1:-}")
    assert script =~ ~s(station enroll "$origin" "$token" --provider comma)
    assert script =~ ~s(releases="https://cue-release.afk.surf/station-release")
    assert script =~ ~s(release_commit="#{String.duplicate("ab", 20)}")

    assert script =~
             ~s(artifact="https://cue-release.afk.surf/station-release/comma-station-darwin-arm64.tar.gz")

    assert %{status: 200, body: %{"version" => "0.1.42", "build" => 42}} =
             CommaWeb.TestSupport.RouterClient.request!(:get, "/stations/releases/station.json",
               retry: false
             )

    assert %{status: 404} =
             CommaWeb.TestSupport.RouterClient.request!(
               :get,
               "/stations/releases/station-beta.json",
               retry: false
             )

    # Without an inline manifest it follows the manifest URL (the latest Comma
    # one by default); an unreachable source answers 503.
    SystemsRuntime.put_env(
      :comma_core,
      :stations,
      SystemsRuntime.get_env(:comma_core, :stations)
      |> Keyword.delete(:release_manifest)
      |> Keyword.put(:release_manifest_url, "http://127.0.0.1:1/station.json")
    )

    assert %{status: 503} =
             CommaWeb.TestSupport.RouterClient.request!(:get, "/stations/releases/station.json",
               retry: false
             )
  end

  test "device tools ride the presence socket: sent, answered, unreachable and lost", ctx do
    token = enrollment_token(ctx)
    station = keypair()
    assert %{status: 200} = enroll(ctx, station, token)
    {:ok, socket} = Station.start(ctx.base, station)

    SystemsRuntime.Proc.receive do
      {:frame, %{"type" => "state"}} -> :ok
    end

    request = fn id ->
      %{"op" => "exec", "id" => id, "args" => %{"command" => "true"}, "context" => %{}}
    end

    call =
      SystemsRuntime.Task.async(fn -> CommaWeb.StationTools.call(station.id, request.("r1")) end)

    SystemsRuntime.Proc.receive do
      {:frame, %{"type" => "tool", "id" => "r1", "request" => %{"op" => "exec"}}} -> :ok
    end

    # Stations up to still.fail 0.1.8076 take a tool frame only when its text starts with its type (sent before the
    # decoded frame, so already here).
    assert_received {:tool_text, ~s({"type":"tool",) <> _}

    WebSockex.cast(
      socket,
      {:send,
       Jason.encode!(%{
         "type" => "tool_result",
         "id" => "r1",
         "response" => %{"ok" => true, "result" => %{"exit_code" => 0}}
       })}
    )

    assert SystemsRuntime.Task.await(call, :infinity) == {:ok, %{"exit_code" => 0}}

    # A tool error comes back as the station's own error.
    call =
      SystemsRuntime.Task.async(fn -> CommaWeb.StationTools.call(station.id, request.("r2")) end)

    SystemsRuntime.Proc.receive do
      {:frame, %{"type" => "tool", "id" => "r2"}} -> :ok
    end

    WebSockex.cast(
      socket,
      {:send,
       Jason.encode!(%{
         "type" => "tool_result",
         "id" => "r2",
         "response" => %{"ok" => false, "error" => %{"code" => "forbidden", "message" => "off"}}
       })}
    )

    assert SystemsRuntime.Task.await(call, :infinity) ==
             {:error, {:tool, %{"code" => "forbidden", "message" => "off"}}}

    # The socket ends while a call waits: the outcome is unknown.
    call =
      SystemsRuntime.Task.async(fn -> CommaWeb.StationTools.call(station.id, request.("r3")) end)

    SystemsRuntime.Proc.receive do
      {:frame, %{"type" => "tool", "id" => "r3"}} -> :ok
    end

    SystemsRuntime.Proc.exit(socket, :kill)

    assert {:error, {:gateway, "station_disconnected", _}} =
             SystemsRuntime.Task.await(call, :infinity)

    # No socket at all: nothing was sent.
    SystemsRuntime.put_env(:comma_web, :station_tools_ack_ms, 200)
    on_exit(fn -> SystemsRuntime.delete_env(:comma_web, :station_tools_ack_ms) end)

    assert {:error, {:gateway, "station_unreachable", _}} =
             CommaWeb.StationTools.call(keypair().id, request.("r4"))
  end

  # Runs only in a temporary HOME/COMMA_STATION_DATA with a fake curl first on PATH: never on the host's station.
  test "install script leaves a station enrolled elsewhere untouched unless asked to move it" do
    %{status: 200, body: script} =
      CommaWeb.TestSupport.RouterClient.request!(:get, "/stations/install.sh", retry: false)

    root =
      Path.join(
        System.tmp_dir!(),
        "station-install-#{SystemsRuntime.Proc.unique_integer([:positive])}"
      )

    on_exit(fn -> File.rm_rf!(root) end)
    data = Path.join(root, ".comma-station")
    bin = Path.join(root, "bin")
    File.mkdir_p!(Path.join(data, "mesh"))
    File.mkdir_p!(bin)
    File.write!(Path.join(root, "install.sh"), script)
    marker = Path.join(root, "curl-called")
    File.write!(Path.join(bin, "curl"), "#!/bin/sh\ntouch #{marker}\nexit 22\n")
    File.chmod!(Path.join(bin, "curl"), 0o755)

    run = fn args ->
      File.rm(marker)

      {output, status} =
        System.cmd("sh", [Path.join(root, "install.sh") | args],
          env: [
            {"HOME", root},
            {"COMMA_STATION_DATA", data},
            {"PATH", bin <> ":/usr/bin:/bin"}
          ],
          stderr_to_stdout: true
        )

      {status, output, File.exists?(marker)}
    end

    cloud = Path.join(data, "mesh/cloud.json")
    File.write!(cloud, ~s({"origin":"https://app.still.fail","station":"ab","workspace":"w"}))

    assert {3, output, false} = run.([])
    assert output =~ "Nothing was changed"
    assert {3, output, false} = run.(["tok_1.secret"])
    assert output =~ "--move-station"
    # Moving is explicit; it then goes on to download (the fake curl fails it here).
    assert {status, _output, true} = run.(["tok_1.secret", "--move-station"])
    assert status != 0

    # Another Comma origin is "elsewhere" too; this Comma's own station is updated.
    File.write!(cloud, ~s({"provider":"comma","origin":"https://other.comma.test"}))
    assert {3, _output, false} = run.([])
    File.write!(cloud, ~s({"provider": "comma", "origin": "#{@origin}"}))
    assert {status, _output, true} = run.([])
    assert status != 0
  end

  # Temporary HOME and fake curl, launchctl and systemctl: never the host's station or service manager.
  test "an update moves a Comma station out of ~/.stillfail, and leaves a still.fail station there" do
    root =
      Path.join(
        System.tmp_dir!(),
        "station-move-#{SystemsRuntime.Proc.unique_integer([:positive])}"
      )

    on_exit(fn -> File.rm_rf!(root) end)
    bin = Path.join(root, "bin")
    File.mkdir_p!(bin)
    File.mkdir_p!(Path.join(root, "bundle/comma-station/bin"))
    commit = String.duplicate("cd", 20)
    File.write!(Path.join(root, "bundle/comma-station/VERSION"), commit <> "\n")
    stub = Path.join(root, "bundle/comma-station/bin/comma-station")
    File.write!(stub, "#!/bin/sh\nexit 0\n")
    File.chmod!(stub, 0o755)
    bundle = Path.join(root, "bundle.tar.gz")
    {_, 0} = System.cmd("tar", ["-czf", bundle, "-C", Path.join(root, "bundle"), "comma-station"])
    calls = Path.join(root, "calls")

    File.write!(Path.join(bin, "curl"), """
    #!/bin/sh
    out=""
    while [ $# -gt 0 ]; do
      case "$1" in -o) out="$2"; shift ;; esac
      shift
    done
    cp #{bundle} "$out"
    """)

    File.write!(Path.join(bin, "launchctl"), """
    #!/bin/sh
    echo launchctl "$@" >> #{calls}
    case "$1" in
      bootout) rm -f "#{root}/move-loaded" ;;
      bootstrap) touch "#{root}/move-loaded" ;;
      print)
        [ -f "#{root}/move-loaded" ] || exit 1
        echo "  state = running"
        ;;
      *) exit 0 ;;
    esac
    """)

    File.write!(Path.join(bin, "systemctl"), """
    #!/bin/sh
    echo systemctl "$@" >> #{calls}
    case "$*" in
      *"show -p ActiveState"*) echo "${FAKE_SYSTEMD_STATE:-active}" ;;
      *"show -p SubState"*) echo "${FAKE_SYSTEMD_SUBSTATE:-running}" ;;
      *) exit 0 ;;
    esac
    """)

    File.write!(Path.join(bin, "loginctl"), "#!/bin/sh\necho loginctl \"$@\" >> #{calls}\n")

    for tool <- ~w(curl launchctl systemctl loginctl),
        do: File.chmod!(Path.join(bin, tool), 0o755)

    sha = :crypto.hash(:sha256, File.read!(bundle)) |> Base.encode16(case: :lower)

    artifacts =
      for platform <- ~w(darwin-arm64 linux-x64 linux-arm64), into: %{} do
        {platform, %{"url" => "https://mirror.comma.test/#{platform}.tar.gz", "sha256" => sha}}
      end

    SystemsRuntime.put_env(
      :comma_core,
      :stations,
      Keyword.put(SystemsRuntime.get_env(:comma_core, :stations), :release_manifest, %{
        "version" => "0.1.5",
        "commit" => commit,
        "artifacts" => artifacts
      })
    )

    %{status: 200, body: script} =
      CommaWeb.TestSupport.RouterClient.request!(:get, "/stations/install.sh", retry: false)

    [_, origin] = Regex.run(~r/^origin="([^"]*)"/m, script)
    File.write!(Path.join(root, "install.sh"), script)

    run = fn home ->
      System.cmd("sh", [Path.join(root, "install.sh")],
        env: [
          {"HOME", home},
          {"COMMA_STATION_DATA", nil},
          {"STILLFAIL_DATA", nil},
          {"PATH", bin <> ":/usr/bin:/bin"}
        ],
        stderr_to_stdout: true
      )
    end

    home = Path.join(root, "comma")
    File.mkdir_p!(Path.join(home, ".stillfail/mesh"))
    File.mkdir_p!(Path.join(home, "Library/LaunchAgents"))
    File.write!(Path.join(home, "Library/LaunchAgents/fail.still.station.plist"), "old")

    File.write!(
      Path.join(home, ".stillfail/mesh/cloud.json"),
      ~s({"provider":"comma","origin":"#{origin}","station":"ab","workspace":"w"})
    )

    File.write!(Path.join(home, ".stillfail/stillfail.db"), "kept")
    {output, status} = run.(home)
    assert status == 0, output
    assert output =~ "Log: #{Path.join(home, ".comma-station/station.log")}"
    assert File.read!(Path.join(home, ".comma-station/stillfail.db")) == "kept"
    assert File.exists?(Path.join(home, ".comma-station/app/bin/comma-station"))
    assert File.read_link!(Path.join(home, ".stillfail")) == Path.join(home, ".comma-station")

    if :os.type() == {:unix, :darwin} do
      assert File.read!(calls) =~
               "bootout gui/#{System.cmd("id", ["-u"]) |> elem(0) |> String.trim()}/fail.still.station"

      refute File.exists?(Path.join(home, "Library/LaunchAgents/fail.still.station.plist"))
      plist = File.read!(Path.join(home, "Library/LaunchAgents/surf.comma.station.plist"))
      assert plist =~ Path.join(home, ".comma-station/app/bin/comma-station")
    end

    # Updated again, it stays where it is now.
    assert {output, 0} = run.(home)
    refute output =~ "still.fail"
    assert File.read_link!(Path.join(home, ".stillfail")) == Path.join(home, ".comma-station")

    # A still.fail station is another product's: no token, nothing of it moves.
    other = Path.join(root, "stillfail")
    File.mkdir_p!(Path.join(other, ".stillfail/mesh"))

    File.write!(
      Path.join(other, ".stillfail/mesh/cloud.json"),
      ~s({"origin":"https://app.still.fail"})
    )

    assert {_, 2} = run.(other)
    assert File.dir?(Path.join(other, ".stillfail"))
    refute File.exists?(Path.join(other, ".comma-station"))

    # With a token, even run by one of its agents (STILLFAIL_DATA set), the Comma station installs beside it on the
    # same account: nothing of still.fail's changes.
    File.mkdir_p!(Path.join(other, "Library/LaunchAgents"))
    File.write!(Path.join(other, "Library/LaunchAgents/fail.still.station.plist"), "still.fail's")
    File.write!(Path.join(other, ".stillfail/stillfail.db"), "still.fail's")
    File.rm(calls)

    {output, status} =
      System.cmd("sh", [Path.join(root, "install.sh"), "ws.usr.tok.secret"],
        env: [
          {"HOME", other},
          {"COMMA_STATION_DATA", nil},
          {"STILLFAIL_DATA", Path.join(other, ".stillfail")},
          {"PATH", bin <> ":/usr/bin:/bin"}
        ],
        stderr_to_stdout: true
      )

    assert status == 0, output
    assert File.exists?(Path.join(other, ".comma-station/app/bin/comma-station"))
    assert File.read!(Path.join(other, ".stillfail/stillfail.db")) == "still.fail's"
    refute File.exists?(Path.join(other, ".stillfail/app"))

    assert File.read!(Path.join(other, "Library/LaunchAgents/fail.still.station.plist")) ==
             "still.fail's"

    refute File.read!(calls) =~ "fail.still.station"
  end

  test "install script verifies the service is running, stops moved legacy services, and explains expired tokens" do
    root =
      Path.join(
        System.tmp_dir!(),
        "station-verify-#{SystemsRuntime.Proc.unique_integer([:positive])}"
      )

    on_exit(fn -> File.rm_rf!(root) end)
    bin = Path.join(root, "bin")
    File.mkdir_p!(bin)
    File.mkdir_p!(Path.join(root, "bundle/comma-station/bin"))
    commit = String.duplicate("ef", 20)
    File.write!(Path.join(root, "bundle/comma-station/VERSION"), commit <> "\n")

    stub = Path.join(root, "bundle/comma-station/bin/comma-station")

    File.write!(stub, """
    #!/bin/sh
    if [ "${FAKE_ENROLL_FAIL:-}" = "410" ] && [ "$1" = "station" ] && [ "$2" = "enroll" ]; then
      echo 'Comma answered 410: {"error":"token_expired_or_used"}' >&2
      exit 1
    fi
    exit 0
    """)

    File.chmod!(stub, 0o755)
    bundle = Path.join(root, "bundle.tar.gz")
    {_, 0} = System.cmd("tar", ["-czf", bundle, "-C", Path.join(root, "bundle"), "comma-station"])
    calls = Path.join(root, "calls")

    File.write!(Path.join(bin, "curl"), """
    #!/bin/sh
    out=""
    while [ $# -gt 0 ]; do
      case "$1" in -o) out="$2"; shift ;; esac
      shift
    done
    cp #{bundle} "$out"
    """)

    File.write!(Path.join(bin, "launchctl"), """
    #!/bin/sh
    echo launchctl "$@" >> #{calls}
    case "$1" in
      bootout)
        rm -f "#{root}/loaded"
        exit 0
        ;;
      bootstrap)
        touch "#{root}/loaded"
        exit 0
        ;;
      print)
        [ -f "#{root}/loaded" ] || exit 1
        echo "  state = ${FAKE_LAUNCHD_STATE:-running}"
        ;;
      *) exit 0 ;;
    esac
    """)

    File.write!(Path.join(bin, "systemctl"), """
    #!/bin/sh
    echo systemctl "$@" >> #{calls}
    case "$*" in
      *"show -p ActiveState"*) echo "${FAKE_SYSTEMD_STATE:-active}" ;;
      *"show -p SubState"*) echo "${FAKE_SYSTEMD_SUBSTATE:-running}" ;;
      *) exit 0 ;;
    esac
    """)

    File.write!(Path.join(bin, "loginctl"), "#!/bin/sh\necho loginctl \"$@\" >> #{calls}\n")

    for tool <- ~w(curl launchctl systemctl loginctl),
        do: File.chmod!(Path.join(bin, tool), 0o755)

    sha = :crypto.hash(:sha256, File.read!(bundle)) |> Base.encode16(case: :lower)

    artifacts =
      for platform <- ~w(darwin-arm64 linux-x64 linux-arm64), into: %{} do
        {platform, %{"url" => "https://mirror.comma.test/#{platform}.tar.gz", "sha256" => sha}}
      end

    SystemsRuntime.put_env(
      :comma_core,
      :stations,
      Keyword.put(SystemsRuntime.get_env(:comma_core, :stations), :release_manifest, %{
        "version" => "0.1.6",
        "commit" => commit,
        "artifacts" => artifacts
      })
    )

    %{status: 200, body: script} =
      CommaWeb.TestSupport.RouterClient.request!(:get, "/stations/install.sh", retry: false)

    File.write!(Path.join(root, "install.sh"), script)

    run = fn home, args, extra_env ->
      System.cmd("sh", [Path.join(root, "install.sh") | args],
        env:
          [
            {"HOME", home},
            {"COMMA_STATION_DATA", nil},
            {"STILLFAIL_DATA", nil},
            {"COMMA_STATION_START_WAIT", "2"},
            {"PATH", bin <> ":/usr/bin:/bin"}
          ] ++ extra_env,
        stderr_to_stdout: true
      )
    end

    # 1. Loaded service that never enters running state fails instead of claiming success.
    stuck = Path.join(root, "stuck")
    File.mkdir_p!(stuck)

    {output, status} =
      run.(stuck, ["tok_1.secret"], [
        {"FAKE_LAUNCHD_STATE", "not running"},
        {"FAKE_SYSTEMD_STATE", "inactive"}
      ])

    assert status != 0
    refute output =~ "The station is installed and running."
    assert output =~ Path.join(stuck, ".comma-station/station.log")

    if :os.type() == {:unix, :darwin} do
      recorded = File.read!(calls)
      assert recorded =~ "launchctl enable"
      assert recorded =~ "launchctl kickstart"
    end

    # 2. --move-station stops a legacy service targeting the moved directory, while preserving an unrelated Monoid service.
    moved = Path.join(root, "moved")
    File.mkdir_p!(Path.join(moved, ".stillfail/mesh"))
    File.mkdir_p!(Path.join(moved, "Library/LaunchAgents"))
    File.mkdir_p!(Path.join(moved, ".config/systemd/user"))

    File.write!(
      Path.join(moved, ".stillfail/mesh/cloud.json"),
      ~s({"provider":"comma","origin":"http://127.0.0.1:4200","station":"ab","workspace":"w"})
    )

    File.write!(
      Path.join(moved, "Library/LaunchAgents/org.3720.ember.station.plist"),
      "targets #{Path.join(moved, ".stillfail")}"
    )

    File.write!(
      Path.join(moved, "Library/LaunchAgents/build.monoid.station.plist"),
      "targets #{Path.join(moved, ".monoid")}"
    )

    File.write!(
      Path.join(moved, ".config/systemd/user/monoid-station.service"),
      "Environment=STILLFAIL_DATA=#{Path.join(moved, ".monoid")}\n"
    )

    File.rm(calls)
    {refused_out, refused_status} = run.(moved, ["tok_2.secret"], [])
    assert refused_status == 3
    assert refused_out =~ "Error:"
    assert refused_out =~ "Aborted:"
    assert refused_out =~ "--move-station"

    {ok_out, ok_status} = run.(moved, ["tok_2.secret", "--move-station"], [])
    assert ok_status == 0, ok_out
    assert ok_out =~ "Log: #{Path.join(moved, ".comma-station/station.log")}"
    assert File.exists?(Path.join(moved, "Library/LaunchAgents/build.monoid.station.plist"))
    assert File.exists?(Path.join(moved, ".config/systemd/user/monoid-station.service"))

    if :os.type() == {:unix, :darwin} do
      refute File.exists?(Path.join(moved, "Library/LaunchAgents/org.3720.ember.station.plist"))
      refute File.read!(calls) =~ "build.monoid.station"
    end

    # 3. Single-use token 410 failure explains that a fresh install command must be generated.
    expired = Path.join(root, "expired")
    File.mkdir_p!(expired)
    {exp_out, exp_status} = run.(expired, ["tok_used.secret"], [{"FAKE_ENROLL_FAIL", "410"}])
    assert exp_status != 0
    assert exp_out =~ "token_expired_or_used"
    assert exp_out =~ "Generate a fresh install command"
  end

  # Temporary HOME/COMMA_STATION_DATA and a fake curl that serves a prepared bundle: never the host's station.
  test "install script installs only the release the manifest pins" do
    root =
      Path.join(
        System.tmp_dir!(),
        "station-pin-#{SystemsRuntime.Proc.unique_integer([:positive])}"
      )

    on_exit(fn -> File.rm_rf!(root) end)
    bin = Path.join(root, "bin")
    File.mkdir_p!(Path.join(root, "bundle/comma-station"))
    File.mkdir_p!(bin)

    File.write!(
      Path.join(root, "bundle/comma-station/VERSION"),
      String.duplicate("cd", 20) <> "\n"
    )

    bundle = Path.join(root, "bundle.tar.gz")
    {_, 0} = System.cmd("tar", ["-czf", bundle, "-C", Path.join(root, "bundle"), "comma-station"])
    urls = Path.join(root, "urls")

    File.write!(Path.join(bin, "curl"), """
    #!/bin/sh
    out=""; url=""
    while [ $# -gt 0 ]; do
      case "$1" in -o) out="$2"; shift ;; https://*) url="$1" ;; esac
      shift
    done
    echo "$url" >> #{urls}
    cp #{bundle} "$out"
    """)

    File.chmod!(Path.join(bin, "curl"), 0o755)

    run = fn manifest ->
      SystemsRuntime.put_env(
        :comma_core,
        :stations,
        Keyword.put(SystemsRuntime.get_env(:comma_core, :stations), :release_manifest, manifest)
      )

      %{status: 200, body: script} =
        CommaWeb.TestSupport.RouterClient.request!(:get, "/stations/install.sh", retry: false)

      data = Path.join(root, "data-#{SystemsRuntime.Proc.unique_integer([:positive])}")
      File.write!(Path.join(root, "install.sh"), script)
      File.rm(urls)

      {output, status} =
        System.cmd("sh", [Path.join(root, "install.sh"), "ws.usr.tok.secret"],
          env: [{"HOME", root}, {"COMMA_STATION_DATA", data}, {"PATH", bin <> ":/usr/bin:/bin"}],
          stderr_to_stdout: true
        )

      {status, output, File.read!(urls), File.exists?(Path.join(data, "app"))}
    end

    pinned = fn sha ->
      for platform <- ~w(darwin-arm64 linux-x64 linux-arm64), into: %{} do
        {platform, %{"url" => "https://mirror.comma.test/#{platform}.tar.gz", "sha256" => sha}}
      end
    end

    # The manifest's own artifact, checked against its sha256.
    {status, output, fetched, installed?} =
      run.(%{"version" => "0.1.5", "artifacts" => pinned.(String.duplicate("0", 64))})

    assert status == 1 and not installed?
    assert fetched =~ "https://mirror.comma.test/"
    assert output =~ "does not match the sha256"

    # The release base's bundle is taken only when it is built from the pinned commit.
    {status, output, fetched, installed?} =
      run.(%{"version" => "0.1.6", "commit" => String.duplicate("ef", 20)})

    assert status == 1 and not installed?
    assert fetched =~ "https://cue-release.afk.surf/station-release/comma-station-"
    assert output =~ "not the release Comma pins"

    # An unsafe manifest value is refused rather than written into the script.
    SystemsRuntime.put_env(
      :comma_core,
      :stations,
      Keyword.put(SystemsRuntime.get_env(:comma_core, :stations), :release_manifest, %{
        "version" => "0.1.7",
        "artifacts" => %{"linux-x64" => %{"url" => "https://x.test/a;rm -rf ~"}}
      })
    )

    assert %{status: 503} =
             CommaWeb.TestSupport.RouterClient.request!(:get, "/stations/install.sh",
               retry: false
             )
  end

  test "station events stop when the session is revoked, whatever the event traffic", ctx do
    events = sse(ctx)
    :ok = Accounts.revoke_session(ctx.user["id"], ctx.session["id"])
    assert_sse_closed(events)
  end

  test "an enrolled station gets its enroller's device credential and stays that device", ctx do
    station = keypair()

    assert %{status: 200, body: %{"connector" => first}} =
             enroll(ctx, station, enrollment_token(ctx))

    assert %{"token" => "salix_conn_" <> _, "workspace_id" => workspace} = first
    assert workspace == ctx.workspace.id
    {:ok, _tenant, rec} = SalixEnv.ConnectorTokens.validate_connector_token(first["token"])
    assert rec["meta"]["owner_user_id"] == ctx.user["id"]
    assert rec["expires_at"] == nil

    :ok =
      SalixStore.StationDeviceLookup.record(
        rec["tenant_id"],
        rec["group_id"],
        rec["device_id"],
        station.id,
        ctx.user["id"]
      )

    assert %{status: 200, body: %{"connector" => second}} =
             enroll(ctx, station, enrollment_token(ctx))

    {:ok, _tenant, again} = SalixEnv.ConnectorTokens.validate_connector_token(second["token"])
    assert again["device_id"] == rec["device_id"]
  end

  test "enrollment over HTTP is single use and checks the station's proof", ctx do
    assert %{status: 401} =
             post(ctx, nil, "/v1/comma/workspaces/#{ctx.workspace.id}/stations/enrollments", %{})

    token = enrollment_token(ctx)
    station = keypair()

    bad = %{
      "token" => token,
      "station" => station.id,
      "signature" => sign(keypair(), "x"),
      "version" => "1"
    }

    assert %{status: 401, body: %{"error" => "invalid_signature"}} =
             post(ctx, nil, "/v1/comma/stations/enroll", bad)

    assert %{status: 200, body: %{"provider" => "comma", "station" => id}} =
             enroll(ctx, station, token)

    assert id == station.id

    assert %{status: 410, body: %{"error" => "token_expired_or_used"}} =
             enroll(ctx, keypair(), token)

    assert %{status: 400} = post(ctx, nil, "/v1/comma/stations/enroll", %{"token" => 1})
  end

  test "presence socket: state, ping/pong, online, revoke frames, and 4004 on removal", ctx do
    station = keypair()
    %{status: 200} = enroll(ctx, station, enrollment_token(ctx))

    events = sse(ctx)
    {:ok, socket} = Station.start(ctx.base, station)

    state =
      SystemsRuntime.Proc.receive do
        {:frame, state} -> state
      end

    assert %{
             "type" => "state",
             "peers" => [%{"id" => peer, "name" => "Station", "version" => "0.1.9"}],
             "workspace" => workspace_id,
             "workspace_name" => "Station team",
             "name" => "Station",
             "origin" => @origin,
             "relay_urls" => ["https://relay.comma.test"],
             "grant_keys" => %{"keys" => [_ | _]},
             "gateway_keys" => [_],
             "revocations" => []
           } = state

    assert peer == station.id
    # The Group is the workspace a station is in.
    assert workspace_id == ctx.workspace.salix_group_id

    WebSockex.cast(socket, {:send, "ping"})

    SystemsRuntime.Proc.receive do
      :pong -> :ok
    end

    assert_sse(events, "station", %{"id" => station.id, "online" => true})

    assert %{
             status: 200,
             body: %{"stations" => [%{"id" => _, "online" => true, "enrolled_by" => by}]}
           } =
             get(ctx, "/v1/comma/workspaces/#{ctx.workspace.id}/stations")

    assert by == ctx.user["id"]

    # A rename is a state change.
    assert %{status: 200} =
             patch(ctx, "/v1/comma/workspaces/#{ctx.workspace.id}/stations/#{station.id}", %{
               "name" => "Desk"
             })

    SystemsRuntime.Proc.receive do
      {:frame, %{"type" => "state", "name" => "Desk"}} -> :ok
    end

    assert_sse(events, "stations", %{})

    # Signing out a Comma session revokes its credentials at the station.
    {:ok, other} = Accounts.create_session(ctx.user["id"])
    :ok = Accounts.revoke_session_token(other["token"])
    other_id = other["id"]

    SystemsRuntime.Proc.receive do
      {:frame, %{"type" => "revoke", "kind" => "sid", "id" => ^other_id, "at" => _}} -> :ok
    end

    assert %{status: 200} =
             delete(ctx, "/v1/comma/workspaces/#{ctx.workspace.id}/stations/#{station.id}")

    SystemsRuntime.Proc.receive do
      {:closed, {:remote, 4004, "station_removed"}} -> :ok
    end

    assert {:error, %WebSockex.RequestError{code: 404}} = Station.start(ctx.base, station)

    :ok = Accounts.revoke_session(ctx.user["id"], ctx.session["id"])
    assert_sse_closed(events)
  end

  test "offline cloud_vm stations are omitted from the workspace list while devices and online cloud_vm stations stay",
       ctx do
    device = keypair()
    cloud = keypair()
    %{status: 200} = enroll(ctx, device, enrollment_token(ctx))

    assert {:ok, _place} =
             Comma.Stations.admit_cloud_station(
               ctx.workspace.salix_tenant_id,
               ctx.workspace.salix_group_id,
               cloud.id,
               nil,
               "0.2.0"
             )

    # Both are offline: the enrolled device is listed; the offline cloud_vm is omitted.
    assert %{status: 200, body: %{"stations" => listed_offline}} =
             get(ctx, "/v1/comma/workspaces/#{ctx.workspace.id}/stations")

    assert Enum.map(listed_offline, & &1["id"]) == [device.id]

    # Once the cloud_vm connects, SSE triggers a roster refresh and GET lists it as online.
    events = sse(ctx)
    {:ok, socket} = Station.start(ctx.base, cloud, as: :cloud)
    state_frame(:cloud)
    assert_sse(events, "stations", %{})

    assert %{status: 200, body: %{"stations" => listed_online}} =
             get(ctx, "/v1/comma/workspaces/#{ctx.workspace.id}/stations")

    assert Enum.map(listed_online, & &1["id"]) == [device.id, cloud.id]
    assert Enum.find(listed_online, &(&1["id"] == cloud.id))["online"] == true

    # Closing the cloud_vm socket triggers another roster refresh and omits it again.
    Process.unlink(socket)
    Process.exit(socket, :shutdown)
    assert_sse(events, "stations", %{})

    assert %{status: 200, body: %{"stations" => listed_after}} =
             get(ctx, "/v1/comma/workspaces/#{ctx.workspace.id}/stations")

    assert Enum.map(listed_after, & &1["id"]) == [device.id]
  end

  test "where a station may be reached: told its peers and clients while it is online, never stored",
       ctx do
    a = keypair()
    b = keypair()
    %{status: 200} = enroll(ctx, a, enrollment_token(ctx))
    %{status: 200} = enroll(ctx, b, enrollment_token(ctx))
    {:ok, socket_a} = Station.start(ctx.base, a, as: :a)
    state_frame(:a)
    {:ok, _socket_b} = Station.start(ctx.base, b, as: :b)
    %{"peers" => peers} = state_frame(:b)
    # A station that said nothing has no hints.
    assert Enum.all?(peers, &(Map.keys(&1) == ["id", "name", "version"]))
    events = sse(ctx)

    reach = fn body ->
      WebSockex.cast(socket_a, {:send, Jason.encode!(Map.put(body, "type", "reach"))})
    end

    # What is not a relay URL or an `ip:port` is left out.
    reach.(%{
      "home_relay" => "https://relay.comma.test/",
      "addrs" => ["192.168.1.5:4770", "[fe80::1%3]:4770", "bogus", "10.0.0.1:0", 7]
    })

    told = %{
      "home_relay" => "https://relay.comma.test/",
      "addrs" => ["192.168.1.5:4770", "[fe80::1%3]:4770"]
    }

    assert peer_told(:b, a.id, told)
    assert_sse(events, "station", Map.put(told, "id", a.id))

    assert listed(ctx, a.id) |> Map.take(["online", "home_relay", "addrs"]) ==
             Map.put(told, "online", true)

    refute Map.has_key?(listed(ctx, b.id), "home_relay")

    # A new home relay is told again; a station that says nothing usable has none.
    reach.(%{"home_relay" => "https://relay2.comma.test/", "addrs" => ["192.168.1.5:4770"]})

    assert peer_told(:b, a.id, %{
             "home_relay" => "https://relay2.comma.test/",
             "addrs" => ["192.168.1.5:4770"]
           })

    reach.(%{"home_relay" => "ftp://relay.comma.test/", "addrs" => "192.168.1.5:4770"})
    assert peer_told(:b, a.id, %{})
    reach.(%{"addrs" => ["192.168.1.6:4770"]})
    assert peer_told(:b, a.id, %{"addrs" => ["192.168.1.6:4770"]})

    # Offline: the hints go with the socket.
    SystemsRuntime.Proc.exit(socket_a, :kill)
    assert peer_told(:b, a.id, %{})

    assert listed(ctx, a.id) |> Map.take(["online", "home_relay", "addrs"]) == %{
             "online" => false
           }

    :ok = Accounts.revoke_session(ctx.user["id"], ctx.session["id"])
    assert_sse_closed(events)
  end

  describe "while servers of the release before still run" do
    setup ctx do
      phase!("window")

      on_exit(fn ->
        phase!("complete")
        Comma.Stations.Window.forget()
      end)

      # As a server of the release before enrolls a station: a row in Comma's table only.
      enrolled = fn station ->
        Repo.insert!(%Comma.Stations.Station{
          id: station.id,
          workspace_id: ctx.workspace.id,
          name: "Enrolled there",
          version: "0.1.8",
          enrolled_by: ctx.user["id"],
          enrolled_at: ~U[2026-10-01 00:00:00.000000Z],
          last_seen_at: nil
        })
      end

      # A presence socket of this server, as its process: what it pushed first and its state.
      socket = fn station ->
        assert {:push, {:text, text}, state} =
                 CommaWeb.StationSocket.init(%{
                   station_id: station.id,
                   version: "0.1.9",
                   origin: @origin
                 })

        {Jason.decode!(text), state}
      end

      %{enrolled: enrolled, socket: socket, old_bus: CommaWeb.PubSub}
    end
  end

  test "a newer socket replaces the older one; bad or stale proofs are refused", ctx do
    station = keypair()
    %{status: 200} = enroll(ctx, station, enrollment_token(ctx))
    {:ok, _first} = Station.start(ctx.base, station)

    SystemsRuntime.Proc.receive do
      {:frame, %{"type" => "state"}} -> :ok
    end

    {:ok, _second} = Station.start(ctx.base, station)

    SystemsRuntime.Proc.receive do
      {:closed, {:remote, 4000, "replaced"}} -> :ok
    end

    assert {:error, %WebSockex.RequestError{code: 401}} =
             Station.start(ctx.base, station, origin: "https://elsewhere.test")

    assert {:error, %WebSockex.RequestError{code: 400}} =
             Station.start(ctx.base, station, ts: SystemsClock.system_time(:second) - 600)

    assert {:error, %WebSockex.RequestError{code: 404}} = Station.start(ctx.base, keypair())
  end

  test "a station of a suspended or deleted Workspace is refused with 404, as a removed one",
       ctx do
    import Ecto.Query
    station = keypair()
    %{status: 200} = enroll(ctx, station, enrollment_token(ctx))

    for status <- ~w(suspended deleted) do
      Repo.update_all(from(w in Workspace, where: w.id == ^ctx.workspace.id),
        set: [status: status]
      )

      assert {:error, %WebSockex.RequestError{code: 404}} = Station.start(ctx.base, station)
    end

    Repo.update_all(from(w in Workspace, where: w.id == ^ctx.workspace.id),
      set: [status: "active"]
    )

    # The row stayed: the active Workspace's station connects again.
    assert {:ok, _socket} = Station.start(ctx.base, station)
  end

  test "credential, me and notify endpoints", ctx do
    station = keypair()
    %{status: 200} = enroll(ctx, station, enrollment_token(ctx))

    assert %{status: 200, body: %{"credential" => credential, "relay_urls" => [_]}} =
             post(
               ctx,
               ctx.session,
               "/v1/comma/workspaces/#{ctx.workspace.id}/station-credential",
               %{
                 "device" => keypair().id
               }
             )

    assert [_, claims, _] = String.split(credential, ".")

    # The credential is for the Group, which is what the station holds as its workspace.
    assert %{"ws" => ws, "role" => "owner"} =
             claims |> Base.url_decode64!(padding: false) |> Jason.decode!()

    assert ws == ctx.workspace.salix_group_id

    # Clients still name their Comma Workspace.
    assert %{
             status: 200,
             body: %{
               "user" => %{"id" => uid},
               "workspaces" => [%{"id" => listed, "role" => "owner"}]
             }
           } =
             get(ctx, "/v1/comma/stations/me")

    assert listed == ctx.workspace.id

    assert uid == ctx.user["id"]

    body = Jason.encode!(%{"notices" => []})
    ts = SystemsClock.system_time(:second)
    digest = :crypto.hash(:sha256, body) |> Base.encode16(case: :lower)
    signature = sign(station, "comma-station-notify-v1:#{@origin}:#{station.id}:#{ts}:#{digest}")

    headers = fn sig ->
      [
        {"content-type", "application/json"},
        {"x-stillfail-station", station.id},
        {"x-stillfail-ts", "#{ts}"},
        {"x-stillfail-signature", sig}
      ]
    end

    assert %{status: 200, body: %{}} =
             CommaWeb.TestSupport.RouterClient.request!(:post, "/v1/comma/stations/notify",
               body: body,
               headers: headers.(signature),
               retry: false
             )

    assert %{status: 401} =
             CommaWeb.TestSupport.RouterClient.request!(:post, "/v1/comma/stations/notify",
               body: body,
               headers: headers.(sign(keypair(), "x")),
               retry: false
             )
  end

  # Owner decision, 2026-12-09: a Team Workspace connects a member's own
  # computers (`:local_computers`) while keeping the legacy Cloud VM retired.
  test "a Team Workspace allows local computers, stations, and meshes while keeping Cloud VM retired",
       ctx do
    ws = "/v1/comma/workspaces/#{ctx.workspace.id}"
    tenant = ctx.workspace.salix_tenant_id
    group = ctx.workspace.salix_group_id

    team!(ctx.workspace)
    {:ok, team_ws} = Comma.Workspaces.get(ctx.workspace.id)

    case Salix.Control.Tenants.create_preallocated(
           %{"name" => "Team Test", "product" => "cft"},
           tenant
         ) do
      {:ok, _} -> :ok
      {:error, :already_exists} -> :ok
    end

    assert :ok = CommaWeb.SalixClient.provision_workspace_scope(team_ws)

    assert %{status: 200, body: %{"token" => team_enroll_token, "command" => enroll_cmd}} =
             post(ctx, ctx.session, ws <> "/stations/enrollments", %{})

    assert is_binary(team_enroll_token) and team_enroll_token != ""
    assert String.contains?(enroll_cmd, team_enroll_token)

    assert %{status: 200, body: %{"connector" => %{"token" => station_conn_token}}} =
             enroll(ctx, keypair(), team_enroll_token)

    assert is_binary(station_conn_token) and station_conn_token != ""

    assert %{status: 201, body: %{"token" => desktop_token, "device_id" => desktop_device_id}} =
             post(ctx, ctx.session, ws <> "/connector-token", %{})

    assert is_binary(desktop_token) and desktop_token != ""
    assert is_binary(desktop_device_id) and desktop_device_id != ""

    assert %{
             status: 201,
             body: %{"install_command" => install_cmd, "kind" => "station"}
           } =
             post(ctx, ctx.session, ws <> "/connector-token", %{"installation" => true})

    assert is_binary(install_cmd) and String.contains?(install_cmd, "station_enroll_")

    assert {:ok, _tenant, token_rec} =
             SalixEnv.ConnectorTokens.validate_connector_token(desktop_token)

    assert {:ok, _run_id, _device} =
             SalixEnv.Registry.connect(
               to_string(node()),
               %{
                 "tenant_id" => tenant,
                 "group_id" => group,
                 "device_id" => desktop_device_id,
                 "connector_id" => token_rec["connector_id"],
                 "owner_user_id" => ctx.user["id"],
                 "workspace_id" => ctx.workspace.id,
                 "surface" => "comma",
                 "capabilities" => %{"local_file_import_v1" => true}
               },
               credential_generation: token_rec["credential_generation"],
               connection_generation: 1,
               transport_id: "team-local-file-ref-test"
             )

    valid_ref =
      "lfi1_" <> Base.url_encode64(SystemsRuntime.Proc.random_bytes(32), padding: false)

    assert %{status: 201, body: %{"local_file_ref" => ^valid_ref}} =
             post(ctx, ctx.session, ws <> "/local-file-refs", %{
               "stable_device_id" => desktop_device_id,
               "local_file_ref" => valid_ref
             })

    SystemsRuntime.Test.put_env(:salix_web, :public_base_url, ctx.base)

    assert %{
             status: 410,
             body: %{"error" => %{"code" => "client_upgrade_required"}}
           } =
             CommaWeb.TestSupport.RouterClient.request!(
               :post,
               ws <> "/compute-nodes/agent-vmm/registrations",
               json: %{},
               headers: auth(ctx.session) ++ [{"idempotency-key", "team-vmm-req-1"}],
               retry: false
             )

    assert {:ok, %{"command" => device_install_cmd}} =
             CommaWeb.Stations.DeviceInstall.station_command(tenant, group, "Mac", %{
               user_id: ctx.user["id"]
             })

    assert is_binary(device_install_cmd) and device_install_cmd != ""

    assert {:ok, _mesh} = Comma.Stations.device_mesh(tenant, group, ctx.user["id"])

    # A phone's scan of a nearby device is handled as in a personal Workspace.
    assert %{status: 202, body: %{"devices" => [%{"outcome" => outcome}]}} =
             post(ctx, ctx.session, ws <> "/nearby-devices", %{
               "request_id" => "req_team_scan",
               "reporter_device_id" => "phone_1",
               "devices" => [
                 %{
                   "name" => "Comma-ABCD",
                   "model" => "t-circle-s3",
                   "state" => "unprovisioned",
                   "short_id" => "ABCD"
                 }
               ]
             })

    refute outcome == "ignored"

    # Tasks: a station and sandbox are allowed; legacy Cloud VM remains retired.
    assert SalixAgent.TeamWorkspace.team_group?(group)
    assert SalixAgent.Sandboxes.cloud_vm_retired?(group)

    scope = %{tenant_id: tenant, group_id: group, agent_id: "agt_any"}
    station_place = %{"kind" => "station", "device_id" => "dev-desktop"}

    assert {:ok, ^station_place} = SalixAgent.StationBinding.runs_on(station_place, group)
    assert {:ok, ^station_place} = SalixAgent.TaskPlace.put(tenant, group, station_place)

    assert {:error, :cloud_vm_retired} =
             Salix.Bindings.AgentConversations.runs_on(scope, %{"kind" => "cloud_vm"})

    assert {:error, {:bad_request, _}} =
             SalixAgent.StationBinding.runs_on(%{"kind" => "cloud_vm"}, group)

    assert {:error, :cloud_vm_retired} =
             SalixAgent.TaskPlace.put(tenant, group, %{"kind" => "cloud_vm"})

    assert {:ok, %{"kind" => "sandbox"}} =
             SalixAgent.StationBinding.runs_on(%{"kind" => "sandbox"}, group)
  end

  test "a Team Workspace Station enrollment token issued before suspension cannot be redeemed after reactivation",
       ctx do
    ws = "/v1/comma/workspaces/#{ctx.workspace.id}"
    team!(ctx.workspace)

    Comma.Repo.get!(Comma.Data.Workspace, ctx.workspace.id)
    |> Ecto.Changeset.change(binding_version: 1)
    |> Comma.Repo.update!()

    assert %{status: 200, body: %{"token" => stale_token}} =
             post(ctx, ctx.session, ws <> "/stations/enrollments", %{})

    # Suspend (binding_version: 2) then reactivate (binding_version: 3)
    Comma.Repo.get!(Comma.Data.Workspace, ctx.workspace.id)
    |> Ecto.Changeset.change(status: "active", binding_version: 3)
    |> Comma.Repo.update!()

    assert %{status: 410, body: %{"error" => "token_expired_or_used"}} =
             enroll(ctx, keypair(), stale_token)

    # A fresh token issued at the reactivated binding_version enrolls cleanly.
    assert %{status: 200, body: %{"token" => fresh_token}} =
             post(ctx, ctx.session, ws <> "/stations/enrollments", %{})

    assert %{status: 200, body: %{"connector" => %{"token" => conn_token}}} =
             enroll(ctx, keypair(), fresh_token)

    assert is_binary(conn_token) and conn_token != ""
  end

  test "a personal Workspace's Task may still name a computer", ctx do
    group = ctx.workspace.salix_group_id
    scope = %{tenant_id: ctx.workspace.salix_tenant_id, group_id: group, agent_id: "agt_any"}
    place = %{"kind" => "station", "device_id" => "dev-desktop"}

    refute SalixAgent.TeamWorkspace.team_group?(group)

    refute Salix.Bindings.AgentConversations.runs_on(scope, place) ==
             {:error, :cloud_vm_retired}

    assert {:ok, ^place} = SalixAgent.StationBinding.runs_on(place, group)
  end

  test "a Team Workspace takes its organization's sandbox quotas; a personal one uses its own tenant; an inactive one is denied",
       ctx do
    quota = fn ws ->
      SalixStore.StationMembers.canonical_quota_tenant(ws.salix_tenant_id, ws.salix_group_id)
    end

    owner = ctx.user["id"]
    assert quota.(ctx.workspace) == {:ok, ctx.workspace.salix_tenant_id}

    # Made before 2026-12-01: its own tenant, its organization's quotas.
    team = team!(ctx.workspace)
    org = team.org_salix_tenant_id
    assert org != team.salix_tenant_id
    assert quota.(team) == {:ok, org}
    assert SalixStore.StationMembers.manager?(team.salix_tenant_id, team.salix_group_id, owner)

    {:ok, _} = SalixWeb.L4ES.put_sandbox_limit(org, 9)
    assert SalixWeb.L4ES.max_sandboxes(team.salix_tenant_id, team.salix_group_id) == 9
    assert SalixWeb.L4ES.max_sandboxes(team.salix_tenant_id) != 9

    suspended = team |> Ecto.Changeset.change(status: "suspended") |> Repo.update!()
    assert quota.(suspended) == {:denied, :keepalive_workspace_inactive}
  end

  # ── helpers ──────────────────────────────────────────────────────────────

  # Salix's marker is outside this test's transaction.
  defp phase!(phase) do
    SalixStore.Repo.query!(
      """
      INSERT INTO salix_cutover_markers (name, completed_at, evidence)
      VALUES ('station_roster_v1', TIMESTAMPTZ '2026-01-01 00:00:00Z', $1)
      ON CONFLICT (name) DO UPDATE SET evidence = EXCLUDED.evidence
      """,
      [%{"phase" => phase}]
    )

    Comma.Stations.Window.forget()
  end

  defp workspace!(user) do
    {:ok, %{"tenant_id" => tenant}} = Salix.Control.Tenants.create(%{"name" => "Stations"})
    {:ok, %{"group_id" => group}} = Salix.Control.Groups.create(%{"name" => "Stations"}, tenant)

    workspace =
      Repo.insert!(%Workspace{
        id: "wsp_station_web_#{SystemsRuntime.Proc.unique_integer([:positive])}",
        owner_user_id: user["id"],
        salix_tenant_id: tenant,
        salix_group_id: group,
        group_generation: "station-test",
        salix_router_agent_id: Ids.new_agent_id(group),
        salix_worker_agent_id: Ids.new_agent_id(group),
        billing_owner_id: "station-test",
        name: "Station team",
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

  defp team!(%Workspace{} = workspace) do
    org = "org_cloud_#{SystemsRuntime.Proc.unique_integer([:positive])}"

    workspace
    |> Ecto.Changeset.change(
      kind: "team",
      org_id: org,
      org_name: "Cloud Corp",
      org_salix_tenant_id: "tnt_" <> org,
      bft_user_id: "bft_" <> org,
      binding_id: "bnd_" <> org,
      binding_version: 1
    )
    |> Repo.update!()
  end

  defp enrollment_token(ctx) do
    %{status: 200, body: %{"token" => token, "command" => command}} =
      post(ctx, ctx.session, "/v1/comma/workspaces/#{ctx.workspace.id}/stations/enrollments", %{})

    assert command =~ "#{@origin}/stations/install.sh"
    token
  end

  defp enroll(ctx, station, token) do
    post(ctx, nil, "/v1/comma/stations/enroll", %{
      "token" => token,
      "station" => station.id,
      "signature" => sign(station, "comma-station-enroll-v1:#{@origin}:#{token}:#{station.id}"),
      "version" => "0.1.8"
    })
  end

  # The next `state` frame station `tag` is told in which peer `id` has the
  # hints `expected` (an exact match of what is beside its id, name and version).
  defp peer_told(tag, id, expected) do
    %{"peers" => peers} = state_frame(tag)
    peer = Enum.find(peers, &(&1["id"] == id))

    if Map.drop(peer, ["id", "name", "version"]) == expected,
      do: true,
      else: peer_told(tag, id, expected)
  end

  # The next `state` frame station `tag` is sent: waited for, not timed.
  defp state_frame(tag) do
    SystemsRuntime.Proc.receive do
      {:frame, ^tag, %{"type" => "state"} = frame} -> frame
    end
  end

  defp listed(ctx, id) do
    %{status: 200, body: %{"stations" => stations}} =
      get(ctx, "/v1/comma/workspaces/#{ctx.workspace.id}/stations")

    Enum.find(stations, &(&1["id"] == id))
  end

  defp sse(ctx) do
    SystemsRuntime.put_env(:comma_web, :station_events_heartbeat_ms, 200)
    on_exit(fn -> SystemsRuntime.delete_env(:comma_web, :station_events_heartbeat_ms) end)

    resp =
      Req.get!(ctx.base <> "/v1/comma/workspaces/#{ctx.workspace.id}/stations/events",
        headers: auth(ctx.session),
        into: :self,
        retry: false,
        receive_timeout: 10_000
      )

    assert resp.status == 200
    resp
  end

  defp assert_sse(resp, event, expected, buffer \\ "") do
    case String.split(buffer, "\n\n", parts: 2) do
      [frame, rest] ->
        if String.contains?(frame, "event: #{event}\n") do
          [_, data] = String.split(frame, "data: ", parts: 2)
          decoded = Jason.decode!(data)
          assert Map.take(decoded, Map.keys(expected)) == expected
        else
          assert_sse(resp, event, expected, rest)
        end

      [_partial] ->
        case next_sse_message(resp) do
          {:ok, chunks} ->
            data = for {:data, d} <- chunks, into: "", do: d
            assert_sse(resp, event, expected, buffer <> data)

          :unknown ->
            assert_sse(resp, event, expected, buffer)
        end
    end
  end

  defp assert_sse_closed(resp) do
    case next_sse_message(resp) do
      {:ok, chunks} -> if :done in chunks, do: :ok, else: assert_sse_closed(resp)
      {:error, _} -> :ok
      :unknown -> assert_sse_closed(resp)
    end
  end

  defp next_sse_message(resp) do
    SystemsRuntime.Proc.receive do
      message
      when message != :pong and
             not (is_tuple(message) and elem(message, 0) in [:frame, :closed]) ->
        Req.parse_message(resp, message)
    end
  end

  defp auth(nil), do: []
  defp auth(session), do: [{"authorization", "Bearer " <> session["token"]}]

  test "Team station re-enrollment and cross-group move roll back cleanly on connector failure without deleting Task/Stats indexes",
       ctx do
    import Ecto.Query

    team!(ctx.workspace)

    Comma.Repo.get!(Comma.Data.Workspace, ctx.workspace.id)
    |> Ecto.Changeset.change(binding_version: 1)
    |> Comma.Repo.update!()

    tenant = ctx.workspace.salix_tenant_id
    group = ctx.workspace.salix_group_id
    station = keypair()

    tenant_res =
      case Salix.Control.Tenants.create_preallocated(
             %{"name" => "Team Rollback", "product" => "cft"},
             tenant
           ) do
        {:ok, _} = ok -> ok
        {:error, :already_exists} -> {:ok, :existing}
        other -> other
      end

    assert {:ok, _} = tenant_res

    group_res =
      case Salix.Control.Groups.create_preallocated(
             %{"name" => "Team Rollback"},
             tenant,
             group
           ) do
        {:ok, _} = ok -> ok
        {:error, :already_exists} -> {:ok, :existing}
        other -> other
      end

    assert {:ok, _} = group_res

    assert {:ok, row, nil} =
             SalixStore.Stations.admit(tenant, group, station.id, %{
               name: "Mac Studio",
               version: "1.0.0",
               enrolled_by: ctx.user["id"]
             })

    assert row.group_id == group

    now_ms = SystemsClock.system_time(:millisecond)

    SalixStore.Repo.insert!(%SalixStore.StationTaskIndex.Row{
      station_id: station.id,
      thread: "thr_keep_1",
      tenant_id: tenant,
      group_id: group,
      device_id: "dev_keep_1",
      task: "tsk_keep_1",
      title: "Keep me",
      status: "in_progress",
      created_by: ctx.user["id"],
      created_at: now_ms,
      last_activity_at: now_ms,
      rev: 1
    })

    SalixStore.Repo.insert!(%SalixStore.StationStatsIndex.Row{
      station_id: station.id,
      key: "stat_keep_1",
      tenant_id: tenant,
      group_id: group,
      device_id: "dev_keep_1",
      source: "agent",
      kind: "usage",
      day: "2026-12-09",
      person: ctx.user["id"],
      model: "test-model",
      calls: 1,
      row: %{},
      rev: 1
    })

    # (a) Same-group re-enrollment with failing :on_admit (simulated connector mint failure)
    assert {:error, :connector_storage_down} =
             SalixStore.Stations.admit(tenant, group, station.id, %{
               name: "Mac Studio",
               version: "2.0.0",
               enrolled_by: ctx.user["id"],
               on_admit: fn _row -> {:error, :connector_storage_down} end
             })

    kept = SalixStore.Repo.get!(row.__struct__, station.id)
    assert is_nil(kept.removed_at)
    assert kept.group_id == group
    assert kept.version == "1.0.0"

    assert SalixStore.Repo.exists?(
             from(r in SalixStore.StationTaskIndex.Row,
               where: r.station_id == ^station.id and r.thread == "thr_keep_1"
             )
           )

    assert SalixStore.Repo.exists?(
             from(r in SalixStore.StationStatsIndex.Row,
               where: r.station_id == ^station.id and r.key == "stat_keep_1"
             )
           )

    # (b) Cross-group move with failing :on_admit MUST preserve prior group ownership and indexes
    other_group = SalixStore.Ids.new_group_id(tenant)

    assert {:error, :connector_storage_down} =
             SalixStore.Stations.admit(tenant, other_group, station.id, %{
               name: "Moved Mac",
               version: "2.0.0",
               enrolled_by: ctx.user["id"],
               on_admit: fn _row -> {:error, :connector_storage_down} end
             })

    still_original = SalixStore.Repo.get!(row.__struct__, station.id)
    assert is_nil(still_original.removed_at)
    assert still_original.tenant_id == tenant
    assert still_original.group_id == group

    assert SalixStore.Repo.exists?(
             from(r in SalixStore.StationTaskIndex.Row,
               where: r.station_id == ^station.id and r.thread == "thr_keep_1"
             )
           )

    assert SalixStore.Repo.exists?(
             from(r in SalixStore.StationStatsIndex.Row,
               where: r.station_id == ^station.id and r.key == "stat_keep_1"
             )
           )
  end

  test "moving a station across groups or removing it before first connect revokes its original connector while preserving independent desktop connectors",
       ctx do
    team_a = team!(ctx.workspace)

    # Create a second Team Workspace (Group B) owned by the same user
    team_b_row = workspace!(ctx.user) |> team!()
    team_b = %{"id" => team_b_row.id}

    # Independent Desktop Connector in Group A MUST survive station removal and move
    {:ok, desktop_a} =
      SalixEnv.ConnectorTokens.create_group_connector_token(
        team_a.salix_group_id,
        team_a.salix_tenant_id,
        %{
          "name" => "Independent Desktop A",
          "meta" => %{"owner_user_id" => ctx.user["id"], "workspace_id" => team_a.id}
        }
      )

    # 1) Enroll Station S2 in Group A and remove it BEFORE it ever connects
    station_s2 = keypair()

    resp_tok_s2 =
      post(ctx, ctx.session, "/v1/comma/workspaces/#{team_a.id}/stations/enrollments", %{
        "name" => "Unconnected S2"
      })

    assert resp_tok_s2.status == 200
    tok_s2 = resp_tok_s2.body["token"]

    sig_s2 =
      sign(
        station_s2,
        Comma.Stations.Signature.enroll_message(@origin, tok_s2, station_s2.id)
      )

    enroll_s2 =
      CommaWeb.TestSupport.RouterClient.request!(:post, "/v1/comma/stations/enroll",
        json: %{"token" => tok_s2, "station" => station_s2.id, "signature" => sig_s2},
        retry: false
      )

    assert enroll_s2.status == 200
    s2_conn_token = enroll_s2.body["connector"]["token"]
    s2_id = station_s2.id

    assert {:ok, _, %{"token_hash" => s2_hash, "meta" => %{"enrolled_station_id" => ^s2_id}}} =
             SalixEnv.ConnectorTokens.validate_connector_token(s2_conn_token)

    assert SalixEnv.ConnectorTokens.credential_active?(s2_hash)

    del_s2 = delete(ctx, "/v1/comma/workspaces/#{team_a.id}/stations/#{station_s2.id}")
    assert del_s2.status in [200, 204]

    # S2's unused connector token MUST be rejected immediately; independent Desktop A remains valid
    refute SalixEnv.ConnectorTokens.credential_active?(s2_hash)
    assert {:error, :unauthorized} = SalixEnv.ConnectorTokens.admit_registration(s2_hash)

    assert {:ok, _, %{"token_hash" => desktop_hash}} =
             SalixEnv.ConnectorTokens.validate_connector_token(desktop_a["token"])

    assert SalixEnv.ConnectorTokens.credential_active?(desktop_hash)

    # 2) Enroll Station S1 in Group A, then move it to Group B
    station_s1 = keypair()

    resp_tok_a =
      post(ctx, ctx.session, "/v1/comma/workspaces/#{team_a.id}/stations/enrollments", %{
        "name" => "Movable S1"
      })

    assert resp_tok_a.status == 200
    tok_a = resp_tok_a.body["token"]

    sig_a =
      sign(
        station_s1,
        Comma.Stations.Signature.enroll_message(@origin, tok_a, station_s1.id)
      )

    enroll_a =
      CommaWeb.TestSupport.RouterClient.request!(:post, "/v1/comma/stations/enroll",
        json: %{"token" => tok_a, "station" => station_s1.id, "signature" => sig_a},
        retry: false
      )

    assert enroll_a.status == 200
    s1_conn_a = enroll_a.body["connector"]["token"]

    assert {:ok, _, %{"token_hash" => s1_hash_a}} =
             SalixEnv.ConnectorTokens.validate_connector_token(s1_conn_a)

    assert SalixEnv.ConnectorTokens.credential_active?(s1_hash_a)

    resp_tok_b =
      post(ctx, ctx.session, "/v1/comma/workspaces/#{team_b["id"]}/stations/enrollments", %{
        "name" => "Movable S1 in B"
      })

    assert resp_tok_b.status == 200
    tok_b = resp_tok_b.body["token"]

    sig_b =
      sign(
        station_s1,
        Comma.Stations.Signature.enroll_message(@origin, tok_b, station_s1.id)
      )

    enroll_b =
      CommaWeb.TestSupport.RouterClient.request!(:post, "/v1/comma/stations/enroll",
        json: %{"token" => tok_b, "station" => station_s1.id, "signature" => sig_b},
        retry: false
      )

    assert enroll_b.status == 200
    s1_conn_b = enroll_b.body["connector"]["token"]

    # Group A token revoked; Group B token active; Independent Desktop A still active!
    refute SalixEnv.ConnectorTokens.credential_active?(s1_hash_a)
    assert {:error, :unauthorized} = SalixEnv.ConnectorTokens.admit_registration(s1_hash_a)

    assert {:ok, _, %{"token_hash" => s1_hash_b}} =
             SalixEnv.ConnectorTokens.validate_connector_token(s1_conn_b)

    assert SalixEnv.ConnectorTokens.credential_active?(s1_hash_b)
    assert SalixEnv.ConnectorTokens.credential_active?(desktop_hash)
  end

  test "CMFT enrollment failure (sandbox_deleted) rolls back without minting a dangling connector credential",
       _ctx do
    tenant_id = SalixStore.Ids.new_tenant_id()
    group_id = SalixStore.Ids.new_group_id(tenant_id)
    station = keypair()

    assert {:ok, _} =
             Salix.Control.Tenants.create_preallocated(
               %{"name" => "CMFT Tenant", "product" => "cft"},
               tenant_id
             )

    assert {:ok, _} =
             Salix.Control.Groups.create_preallocated(
               %{"name" => "CMFT Group"},
               tenant_id,
               group_id
             )

    org_id =
      Ecto.UUID.load!(
        <<0x44, 0x33, 0x22, 0x11, 0::32, SystemsRuntime.Proc.unique_integer([:positive])::64>>
      )

    project_id =
      Ecto.UUID.load!(
        <<0x44, 0x33, 0x22, 0x11, 0::32, SystemsRuntime.Proc.unique_integer([:positive])::64>>
      )

    sandbox_id =
      Ecto.UUID.load!(
        <<0x44, 0x33, 0x22, 0x11, 0::32, SystemsRuntime.Proc.unique_integer([:positive])::64>>
      )

    now = SystemsClock.timestamp(:utc_datetime_usec)

    BridgeForTeams.Repo.insert_all("organizations", [
      %{
        id: Ecto.UUID.dump!(org_id),
        name: "CMFT Deleted Sandbox Org",
        slug: "cmft-del-#{SystemsRuntime.Proc.unique_integer([:positive])}",
        status: "active",
        billing_account_id: "ba_cmft_del_#{SystemsRuntime.Proc.unique_integer([:positive])}",
        salix_tenant_id: tenant_id,
        created_at: now,
        updated_at: now
      }
    ])

    BridgeForTeams.Repo.insert_all("projects", [
      %{
        id: Ecto.UUID.dump!(project_id),
        org_id: Ecto.UUID.dump!(org_id),
        name: "CMFT Project",
        slug: "cmft-proj-#{SystemsRuntime.Proc.unique_integer([:positive])}",
        status: "active",
        salix_group_id: group_id,
        created_at: now,
        updated_at: now
      }
    ])

    BridgeForTeams.Repo.insert_all("cmft_sandboxes", [
      %{
        id: Ecto.UUID.dump!(sandbox_id),
        org_id: Ecto.UUID.dump!(org_id),
        project_id: Ecto.UUID.dump!(project_id),
        salix_tenant_id: tenant_id,
        salix_group_id: group_id,
        sandbox_name: "sbx-del-#{SystemsRuntime.Proc.unique_integer([:positive])}",
        image: "default",
        size: "standard",
        state: "deleted",
        desired_state: "running",
        created_at: now,
        updated_at: now
      }
    ])

    token_id =
      Ecto.UUID.load!(
        <<0x44, 0x33, 0x22, 0x11, 0::32, SystemsRuntime.Proc.unique_integer([:positive])::64>>
      )

    secret = "cmft_secret_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    expires_at = DateTime.add(now, 3600, :second)

    BridgeForTeams.Repo.insert_all("cmft_enroll_tokens", [
      %{
        id: Ecto.UUID.dump!(token_id),
        org_id: Ecto.UUID.dump!(org_id),
        project_id: Ecto.UUID.dump!(project_id),
        sandbox_id: Ecto.UUID.dump!(sandbox_id),
        tenant_id: tenant_id,
        group_id: group_id,
        enroller_user_id: SalixStore.StationMembers.group_enroller(),
        name: "CMFT Station",
        secret_hash: :crypto.hash(:sha256, secret),
        max_uses: 1,
        uses_count: 0,
        expires_at: expires_at,
        created_at: now
      }
    ])

    cmft_token = "cmft.#{tenant_id}.#{group_id}.#{token_id}.#{secret}"

    sig =
      sign(
        station,
        Comma.Stations.Signature.enroll_message(@origin, cmft_token, station.id)
      )

    assert {:error, :sandbox_deleted} =
             Comma.Stations.enroll(
               %{"token" => cmft_token, "station" => station.id, "signature" => sig},
               @origin
             )

    # Zero roster rows and zero minted connector devices in SalixEnv.Registry
    assert SalixStore.Stations.roster(tenant_id, group_id) == []
    assert {:ok, []} = SalixEnv.Registry.list_by_group(group_id)
  end

  test "never-connected Station Connector is invalidated on remove/CMFT-remove while relay-registered independent Desktop survives and re-enrollment generation is fenced",
       ctx do
    team_ws = workspace!(ctx.user) |> team!()
    tenant_id = team_ws.salix_tenant_id
    group_id = team_ws.salix_group_id

    # 1. Mint an independent Desktop Connector (enrolled_station_id == nil)
    {:ok, desktop_tok} =
      SalixEnv.ConnectorTokens.create_group_connector_token(group_id, tenant_id, %{
        "name" => "Independent Desktop",
        "meta" => %{
          "owner_user_id" => ctx.user["id"],
          "workspace_id" => team_ws.id,
          "workspace_binding_version" => team_ws.binding_version
        }
      })

    desktop_hash = :crypto.hash(:sha256, desktop_tok["token"]) |> Base.encode16(case: :lower)
    assert SalixEnv.ConnectorTokens.credential_active?(desktop_hash)

    # 2. Enroll Station S1 (never connects to relay -> no StationDeviceLookup row for S1's connector)
    s1 = keypair()

    tok1_resp =
      post(ctx, ctx.session, "/v1/comma/workspaces/#{team_ws.id}/stations/enrollments", %{
        "name" => "S1 Never Connected"
      })

    assert tok1_resp.status == 200
    tok1 = tok1_resp.body["token"]
    sig1 = sign(s1, Comma.Stations.Signature.enroll_message(@origin, tok1, s1.id))

    enroll1 =
      CommaWeb.TestSupport.RouterClient.request!(:post, "/v1/comma/stations/enroll",
        json: %{"token" => tok1, "station" => s1.id, "signature" => sig1},
        retry: false
      )

    assert enroll1.status == 200
    s1_raw_v1 = enroll1.body["connector"]["token"]
    s1_hash_v1 = :crypto.hash(:sha256, s1_raw_v1) |> Base.encode16(case: :lower)
    assert SalixEnv.ConnectorTokens.credential_active?(s1_hash_v1)

    # Simulate the independent Desktop Connector registering through S1's relay
    assert :ok =
             SalixStore.StationDeviceLookup.record(
               tenant_id,
               group_id,
               desktop_tok["device_id"],
               s1.id,
               ctx.user["id"]
             )

    # 3. Remove S1 via Comma API
    del_resp = delete(ctx, "/v1/comma/workspaces/#{team_ws.id}/stations/#{s1.id}")
    assert del_resp.status == 200

    # Never-connected S1 Connector is IMMEDIATELY rejected!
    s1_hash_v1 = :crypto.hash(:sha256, s1_raw_v1) |> Base.encode16(case: :lower)
    refute SalixEnv.ConnectorTokens.credential_active?(s1_hash_v1)
    assert {:error, :unauthorized} = SalixEnv.ConnectorTokens.admit_registration(s1_hash_v1)

    # Relay-registered independent Desktop Connector is 100% untouched!
    assert SalixEnv.ConnectorTokens.credential_active?(desktop_hash)
    assert :ok = SalixEnv.ConnectorTokens.admit_registration(desktop_hash)

    # 4. Re-enroll S1 in the SAME group under a frozen clock -> monotonic enrolled_at keeps v1 dead and v2 active

    tok2_resp =
      post(ctx, ctx.session, "/v1/comma/workspaces/#{team_ws.id}/stations/enrollments", %{
        "name" => "S1 Re-enrolled"
      })

    assert tok2_resp.status == 200
    tok2 = tok2_resp.body["token"]
    sig2 = sign(s1, Comma.Stations.Signature.enroll_message(@origin, tok2, s1.id))

    enroll2 =
      CommaWeb.TestSupport.RouterClient.request!(:post, "/v1/comma/stations/enroll",
        json: %{"token" => tok2, "station" => s1.id, "signature" => sig2},
        retry: false
      )

    assert enroll2.status == 200
    s1_raw_v2 = enroll2.body["connector"]["token"]
    s1_hash_v2 = :crypto.hash(:sha256, s1_raw_v2) |> Base.encode16(case: :lower)

    refute SalixEnv.ConnectorTokens.credential_active?(s1_hash_v1)
    assert SalixEnv.ConnectorTokens.credential_active?(s1_hash_v2)
    assert :ok = SalixEnv.ConnectorTokens.admit_registration(s1_hash_v2)

    # 5. Direct roster removal (CMFT sandbox deletion path) immediately invalidates v2 as well
    assert :ok = SalixStore.Stations.remove(tenant_id, group_id, s1.id)
    s1_hash_v2 = :crypto.hash(:sha256, s1_raw_v2) |> Base.encode16(case: :lower)
    refute SalixEnv.ConnectorTokens.credential_active?(s1_hash_v2)
    assert {:error, :unauthorized} = SalixEnv.ConnectorTokens.admit_registration(s1_hash_v2)
  end

  test "BFT group-enroller double enrollment reuses stable_device_id with nil owner_user_id, and CMFT rollback restores prior sandbox binding",
       ctx do
    # Part A: BFT group-enroller (owner_user_id: nil) reuses stable_device_id by enrolled_station_id
    team_ws = workspace!(ctx.user) |> team!()
    tenant_id = team_ws.salix_tenant_id
    group_id = team_ws.salix_group_id
    bft_station = keypair()

    assert {:ok, row, _moved} =
             SalixStore.Stations.admit(tenant_id, group_id, bft_station.id, %{
               name: "BFT Station",
               version: "0.1.0"
             })

    enrolled_at_us = DateTime.to_unix(row.enrolled_at, :microsecond)

    {:ok, first_tok} =
      SalixEnv.ConnectorTokens.create_group_connector_token(group_id, tenant_id, %{
        "name" => "BFT Station",
        "meta" => %{
          "enrolled_station_id" => bft_station.id,
          "enrolled_station_at" => enrolled_at_us,
          "workspace_id" => team_ws.id,
          "workspace_binding_version" => team_ws.binding_version
        }
      })

    {:ok, second_tok} =
      SalixEnv.ConnectorTokens.create_group_connector_token(group_id, tenant_id, %{
        "name" => "BFT Station",
        "stable_device_id" => first_tok["device_id"],
        "meta" => %{
          "enrolled_station_id" => bft_station.id,
          "enrolled_station_at" => enrolled_at_us,
          "workspace_id" => team_ws.id,
          "workspace_binding_version" => team_ws.binding_version
        }
      })

    assert second_tok["device_id"] == first_tok["device_id"]

    # Part B: CMFT register_managed_station_with_rollback + restore_managed_station preserves prior sandbox binding
    org_id =
      Ecto.UUID.load!(
        <<0x55, 0x33, 0x22, 0x11, 0::32, SystemsRuntime.Proc.unique_integer([:positive])::64>>
      )

    proj_id =
      Ecto.UUID.load!(
        <<0x55, 0x33, 0x22, 0x12, 0::32, SystemsRuntime.Proc.unique_integer([:positive])::64>>
      )

    sb1_id =
      Ecto.UUID.load!(
        <<0x55, 0x33, 0x22, 0x13, 0::32, SystemsRuntime.Proc.unique_integer([:positive])::64>>
      )

    sb2_id =
      Ecto.UUID.load!(
        <<0x55, 0x33, 0x22, 0x14, 0::32, SystemsRuntime.Proc.unique_integer([:positive])::64>>
      )

    now = SystemsClock.timestamp(:utc_datetime_usec)
    uniq = SystemsRuntime.Proc.unique_integer([:positive])

    BridgeForTeams.Repo.insert_all("organizations", [
      %{
        id: Ecto.UUID.dump!(org_id),
        name: "R5 CMFT Org #{uniq}",
        slug: "r5-cmft-org-#{uniq}",
        billing_account_id: "ba_r5_cmft_#{uniq}",
        salix_tenant_id: tenant_id,
        created_at: now,
        updated_at: now
      }
    ])

    BridgeForTeams.Repo.insert_all("projects", [
      %{
        id: Ecto.UUID.dump!(proj_id),
        org_id: Ecto.UUID.dump!(org_id),
        name: "R5 CMFT Proj #{uniq}",
        slug: "r5-cmft-proj-#{uniq}",
        status: "active",
        salix_group_id: group_id,
        created_at: now,
        updated_at: now
      }
    ])

    BridgeForTeams.Repo.insert_all("cmft_sandboxes", [
      %{
        id: Ecto.UUID.dump!(sb1_id),
        org_id: Ecto.UUID.dump!(org_id),
        project_id: Ecto.UUID.dump!(proj_id),
        salix_tenant_id: tenant_id,
        salix_group_id: group_id,
        sandbox_name: "r5-sb1-#{uniq}",
        image: "default",
        size: "standard",
        station_id: bft_station.id,
        state: "running",
        desired_state: "running",
        created_at: now,
        updated_at: now
      },
      %{
        id: Ecto.UUID.dump!(sb2_id),
        org_id: Ecto.UUID.dump!(org_id),
        project_id: Ecto.UUID.dump!(proj_id),
        salix_tenant_id: tenant_id,
        salix_group_id: group_id,
        sandbox_name: "r5-sb2-#{uniq}",
        image: "default",
        size: "standard",
        station_id: nil,
        state: "provisioning",
        desired_state: "running",
        created_at: now,
        updated_at: now
      }
    ])

    bft_station_row = SalixStore.Repo.get!(SalixStore.Stations.Station, bft_station.id)
    bft_station_us = DateTime.to_unix(bft_station_row.enrolled_at, :microsecond)

    assert {:ok, snapshot} =
             BridgeForTeams.Cmft.register_managed_station_with_rollback(
               sb2_id,
               bft_station.id,
               bft_station_us
             )

    read_sb = fn id ->
      [[station_id, state]] =
        BridgeForTeams.Repo.query!(
          "SELECT station_id, state FROM cmft_sandboxes WHERE id = $1",
          [Ecto.UUID.dump!(id)]
        ).rows

      {station_id, state}
    end

    # During enrollment: sb1 was temporarily cleared and sb2 temporarily bound + running
    assert {nil, "running"} == read_sb.(sb1_id)
    assert {bft_station.id, "running"} == read_sb.(sb2_id)

    # Rollback restores sb1's binding & state and reverts sb2 back to provisioning/nil
    assert :ok = BridgeForTeams.Cmft.restore_managed_station(snapshot)

    assert {bft_station.id, "running"} == read_sb.(sb1_id)
    assert {nil, "provisioning"} == read_sb.(sb2_id)

    # P2 #6: If cleared sb1 is concurrently deleted and target sb2 transitions to stopped,
    #        rollback MUST NOT re-attach station_id onto deleted sb1 or clobber stopped sb2!
    assert {:ok, snapshot2} =
             BridgeForTeams.Cmft.register_managed_station_with_rollback(
               sb2_id,
               bft_station.id,
               bft_station_us
             )

    BridgeForTeams.Repo.query!(
      "UPDATE cmft_sandboxes SET state = 'deleted', desired_state = 'deleted', updated_at = updated_at + interval '1 second' WHERE id = $1",
      [Ecto.UUID.dump!(sb1_id)]
    )

    BridgeForTeams.Repo.query!(
      "UPDATE cmft_sandboxes SET state = 'stopped', desired_state = 'stopped', updated_at = updated_at + interval '1 second' WHERE id = $1",
      [Ecto.UUID.dump!(sb2_id)]
    )

    assert :ok = BridgeForTeams.Cmft.restore_managed_station(snapshot2)
    assert {nil, "deleted"} == read_sb.(sb1_id)
    assert {nil, "stopped"} == read_sb.(sb2_id)
  end

  defp post(_ctx, session, path, body),
    do:
      CommaWeb.TestSupport.RouterClient.request!(
        :post,
        path,
        json: body,
        headers: auth(session),
        retry: false
      )

  defp get(ctx, path),
    do:
      CommaWeb.TestSupport.RouterClient.request!(
        :get,
        path,
        headers: auth(ctx.session),
        retry: false
      )

  defp patch(ctx, path, body),
    do:
      CommaWeb.TestSupport.RouterClient.request!(
        :patch,
        path,
        json: body,
        headers: auth(ctx.session),
        retry: false
      )

  defp delete(ctx, path),
    do:
      CommaWeb.TestSupport.RouterClient.request!(
        :delete,
        path,
        headers: auth(ctx.session),
        retry: false
      )

  defp keypair do
    {public, seed} = SystemsRuntime.Proc.generate_key(:eddsa, :ed25519)
    %{id: Base.encode16(public, case: :lower), seed: seed}
  end

  def sign(station, message),
    do:
      SystemsRuntime.Proc.sign(:eddsa, :none, message, [station.seed, :ed25519])
      |> Base.encode16(case: :lower)

  defmodule R11ToggleL4ESClient do
    def set_result(res), do: :persistent_term.put({__MODULE__, :res}, res)
    def clear_result, do: :persistent_term.erase({__MODULE__, :res})

    def delete_sandbox(_group_id, _sandbox_id) do
      :persistent_term.get({__MODULE__, :res}, :ok)
    end
  end

  defmodule R12FailingRoster do
    def active_station(station_id), do: SalixStore.Stations.active_station(station_id)
    def remove(_tenant_id, _group_id, _station_id), do: {:error, :roster_db_down}

    def remove_returning_enrolled_at(_tenant_id, _group_id, _station_id),
      do: {:error, :roster_db_down}

    def remove_returning_enrolled_at(_tenant_id, _group_id, _station_id, _expected_us),
      do: {:error, :roster_db_down}
  end

  defmodule R12FailingProfiles do
    def unassign_sandbox_accounts(_sandbox_id), do: {:error, :profiles_unavailable}
  end

  defmodule R12SyncRaceL4ESClient do
    def configure(sandbox_id, get_result) do
      :persistent_term.put({__MODULE__, :sandbox_id}, sandbox_id)
      :persistent_term.put({__MODULE__, :get_result}, get_result)
    end

    def clear do
      :persistent_term.erase({__MODULE__, :sandbox_id})
      :persistent_term.erase({__MODULE__, :get_result})
    end

    def get_sandbox(_group_id, _sandbox_name) do
      sb_id = :persistent_term.get({__MODULE__, :sandbox_id})
      # Simulate delete_sandbox claiming "deleting" while sync_sandbox's L4ES call is in flight.
      {:error, {:l4es_error, :l4es_down_during_sync}} =
        BridgeForTeams.Cmft.delete_sandbox(sb_id)

      :persistent_term.get({__MODULE__, :get_result})
    end

    def delete_sandbox(_group_id, _sandbox_name), do: {:error, :l4es_down_during_sync}
  end

  test "enrolled Station credentials invalidate deterministically on remove, move, re-enroll, and CMFT delete while sparing mixed-group legacy Desktops and sibling Stations",
       ctx do
    import Ecto.Query

    ws_a = workspace!(ctx.user)
    tenant_a = ws_a.salix_tenant_id
    group_a = ws_a.salix_group_id
    ws_a_id = ws_a.id
    owner_id = ctx.user["id"]

    ws_b = workspace!(ctx.user)
    tenant_b = ws_b.salix_tenant_id
    group_b = ws_b.salix_group_id

    enroll_station! = fn ws_id, kp, name ->
      resp =
        post(ctx, ctx.session, "/v1/comma/workspaces/#{ws_id}/stations/enrollments", %{
          "name" => name
        })

      assert resp.status == 200
      tok = resp.body["token"]
      sig = sign(kp, Comma.Stations.Signature.enroll_message(@origin, tok, kp.id))

      enroll =
        CommaWeb.TestSupport.RouterClient.request!(:post, "/v1/comma/stations/enroll",
          json: %{"token" => tok, "station" => kp.id, "signature" => sig},
          retry: false
        )

      assert enroll.status == 200
      enroll.body["connector"]["token"]
    end

    # 1. Plant a pre-upgrade untagged Desktop Connector in group_a (the SAME
    #    mixed group where Station s1 will be enrolled, moved, and removed).
    assert {:ok, legacy_desktop} =
             SalixEnv.ConnectorTokens.create_group_connector_token(group_a, tenant_a, %{
               "name" => "Pre-Upgrade Desktop in Mixed Group",
               "meta" => %{
                 "owner_user_id" => owner_id,
                 "workspace_id" => ws_a_id,
                 "surface" => "comma"
               }
             })

    legacy_desktop_hash =
      :crypto.hash(:sha256, legacy_desktop["token"]) |> Base.encode16(case: :lower)

    assert SalixEnv.ConnectorTokens.credential_active?(legacy_desktop_hash)

    # Tagged Personal Desktop Connector in group_a must also have live_authority_gated? == false.
    assert {:ok, tagged_desktop} =
             SalixEnv.ConnectorTokens.create_group_connector_token(group_a, tenant_a, %{
               "name" => "Tagged Personal Desktop",
               "meta" => %{
                 "owner_user_id" => owner_id,
                 "workspace_id" => ws_a_id,
                 "surface" => "comma",
                 "credential_origin" => "workspace_connector"
               }
             })

    assert {:ok, ^tenant_a, tagged_desktop_rec} =
             SalixEnv.ConnectorTokens.validate_connector_token(tagged_desktop["token"])

    refute SalixEnv.ConnectorTokens.live_authority_gated?(tagged_desktop_rec)

    # 2. Enroll Station s1 and sibling Station s2 in group_a through real enroll endpoint.
    s1 = keypair()
    s2 = keypair()

    s1_a_token = enroll_station!.(ws_a_id, s1, "Station 1")
    s1_a_hash = :crypto.hash(:sha256, s1_a_token) |> Base.encode16(case: :lower)

    assert {:ok, ^tenant_a, s1_a_rec} =
             SalixEnv.ConnectorTokens.validate_connector_token(s1_a_token)

    assert s1_a_rec["meta"]["enrolled_station_id"] == s1.id
    assert is_integer(s1_a_rec["meta"]["enrolled_station_at"])
    assert SalixEnv.ConnectorTokens.live_authority_gated?(s1_a_rec)

    s2_a_token = enroll_station!.(ws_a_id, s2, "Station 2")
    s2_a_hash = :crypto.hash(:sha256, s2_a_token) |> Base.encode16(case: :lower)

    # Live socket for s1 in group_a passes heartbeat while active.
    s1_a_sock = %SalixWeb.ConnectorSocket.State{
      env_id: "env_r10_s1_a",
      connector_run_id: "run_r10_s1_a",
      device_id: s1_a_rec["device_id"],
      connector_id: s1_a_rec["connector_id"],
      credential_generation: s1_a_rec["credential_generation"],
      credential_meta: s1_a_rec["meta"],
      live_authority_gated?: true,
      connection_generation: 1,
      tenant_id: tenant_a,
      group_id: group_a,
      managed_compute: false,
      last_peer_heartbeat_ms: SystemsClock.monotonic_time(:millisecond),
      connected_at_ms: SystemsClock.monotonic_time(:millisecond)
    }

    assert {:push, {:text, _}, _} = SalixWeb.ConnectorSocket.handle_info(:heartbeat, s1_a_sock)

    # P2 #1: Even if the pre-upgrade independent Desktop Connector previously
    # registered a relay for s1 (writing a StationDeviceLookup row pointing at s1.id),
    # moving or removing s1 MUST NOT collateral-revoke the Desktop Connector.
    assert :ok =
             SalixStore.StationDeviceLookup.record(
               tenant_a,
               group_a,
               legacy_desktop["device_id"],
               s1.id,
               ctx.user["id"]
             )

    # 3. Cross-group move: enroll s1 into ws_b -> s1's group_a token is IMMEDIATELY
    #    invalid in Postgres, live socket stops on {:comma_station, :changed} and
    #    heartbeat, while sibling s2 AND pre-upgrade untagged Desktop in group_a survive!
    s1_b_token = enroll_station!.(ws_b.id, s1, "Station 1 Moved")
    s1_b_hash = :crypto.hash(:sha256, s1_b_token) |> Base.encode16(case: :lower)

    refute SalixEnv.ConnectorTokens.credential_live_authorized?(s1_a_rec)
    refute SalixEnv.ConnectorTokens.credential_active?(s1_a_hash)

    assert {:stop, {:shutdown, :connector_token_revoked}, _} =
             SalixWeb.ConnectorSocket.handle_info({:comma_station, :changed}, s1_a_sock)

    assert {:stop, {:shutdown, :connector_token_revoked}, _} =
             SalixWeb.ConnectorSocket.handle_info(:heartbeat, s1_a_sock)

    assert SalixEnv.ConnectorTokens.credential_active?(s1_b_hash)
    assert SalixEnv.ConnectorTokens.credential_active?(s2_a_hash)
    # Mixed-group pre-upgrade untagged Desktop Connector survives completely intact!
    assert SalixEnv.ConnectorTokens.credential_active?(legacy_desktop_hash)

    # 4. Remove s1 from group_b, then re-enroll s1 into group_b -> old generation
    #    remains permanently rejected in Postgres, new generation is active, and
    #    zero "sid" rows are written to salix_station_revocations.
    assert {:ok, ^tenant_b, s1_b_rec} =
             SalixEnv.ConnectorTokens.validate_connector_token(s1_b_token)

    s1_b_sock = %{
      s1_a_sock
      | env_id: "env_r10_s1_b",
        connector_run_id: "run_r10_s1_b",
        tenant_id: tenant_b,
        group_id: group_b,
        device_id: s1_b_rec["device_id"],
        connector_id: s1_b_rec["connector_id"],
        credential_generation: s1_b_rec["credential_generation"],
        credential_meta: s1_b_rec["meta"]
    }

    assert :ok = Comma.Stations.remove(ctx.user, ctx.session, ws_b.id, s1.id)

    refute SalixEnv.ConnectorTokens.credential_live_authorized?(s1_b_rec)
    refute SalixEnv.ConnectorTokens.credential_active?(s1_b_hash)

    assert {:stop, {:shutdown, :connector_token_revoked}, _} =
             SalixWeb.ConnectorSocket.handle_info({:comma_station, :removed}, s1_b_sock)

    # Re-enroll s1 into group_b: monotonic enrolled_at keeps old s1_b_rec permanently dead.
    s1_b2_token = enroll_station!.(ws_b.id, s1, "Station 1 Re-enrolled")
    s1_b2_hash = :crypto.hash(:sha256, s1_b2_token) |> Base.encode16(case: :lower)

    assert SalixEnv.ConnectorTokens.credential_active?(s1_b2_hash)
    refute SalixEnv.ConnectorTokens.credential_live_authorized?(s1_b_rec)
    refute SalixEnv.ConnectorTokens.credential_active?(s1_b_hash)

    # Zero "sid" revocation rows written for group_a or group_b.
    assert 0 ==
             SalixStore.Repo.one(
               from(r in "salix_station_revocations",
                 where: r.kind == "sid" and r.group_id in ^[group_a, group_b],
                 select: count()
               )
             )

    # 5. CMFT sandbox delete removes managed station, broadcasts :removed, and
    #    invalidates its enrolled Station credential while sparing siblings.
    prev_l4es = SystemsRuntime.get_env(:bridge_for_teams_core, :cmft_l4es_client)

    SystemsRuntime.put_env(
      :bridge_for_teams_core,
      :cmft_l4es_client,
      CommaWeb.StationEndpointsTest.R11ToggleL4ESClient
    )

    on_exit(fn ->
      if is_nil(prev_l4es),
        do: SystemsRuntime.delete_env(:bridge_for_teams_core, :cmft_l4es_client),
        else: SystemsRuntime.put_env(:bridge_for_teams_core, :cmft_l4es_client, prev_l4es)
    end)

    cmft_org_id =
      Ecto.UUID.load!(
        <<0x66, 0x44, 0x22, 0x11, 0::32, SystemsRuntime.Proc.unique_integer([:positive])::64>>
      )

    cmft_proj_id =
      Ecto.UUID.load!(
        <<0x66, 0x44, 0x22, 0x13, 0::32, SystemsRuntime.Proc.unique_integer([:positive])::64>>
      )

    cmft_sb_id =
      Ecto.UUID.load!(
        <<0x66, 0x44, 0x22, 0x12, 0::32, SystemsRuntime.Proc.unique_integer([:positive])::64>>
      )

    cmft_uniq = SystemsRuntime.Proc.unique_integer([:positive])
    now_dt = SystemsClock.timestamp(:utc_datetime_usec)

    BridgeForTeams.Repo.insert_all("organizations", [
      %{
        id: Ecto.UUID.dump!(cmft_org_id),
        name: "R10 CMFT Delete Org",
        slug: "r10-cmft-del-#{cmft_uniq}",
        billing_account_id: "ba_r10_cmft_#{cmft_uniq}",
        salix_tenant_id: tenant_b,
        created_at: now_dt,
        updated_at: now_dt
      }
    ])

    BridgeForTeams.Repo.insert_all("projects", [
      %{
        id: Ecto.UUID.dump!(cmft_proj_id),
        org_id: Ecto.UUID.dump!(cmft_org_id),
        name: "R10 CMFT Proj #{cmft_uniq}",
        slug: "r10-cmft-proj-#{cmft_uniq}",
        status: "active",
        salix_group_id: group_b,
        created_at: now_dt,
        updated_at: now_dt
      }
    ])

    BridgeForTeams.Repo.insert_all("cmft_sandboxes", [
      %{
        id: Ecto.UUID.dump!(cmft_sb_id),
        org_id: Ecto.UUID.dump!(cmft_org_id),
        project_id: Ecto.UUID.dump!(cmft_proj_id),
        salix_tenant_id: tenant_b,
        salix_group_id: group_b,
        sandbox_name: "r10-cmft-del-sb-#{cmft_uniq}",
        image: "default",
        size: "standard",
        station_id: s1.id,
        state: "running",
        desired_state: "running",
        created_at: now_dt,
        updated_at: now_dt
      }
    ])

    # P2 #3: Partial enrolled_station_id without positive integer enrolled_station_at
    # is rejected at BOTH minting and validation.
    assert {:error, {:bad_request, _}} =
             SalixEnv.ConnectorTokens.create_group_connector_token(group_b, tenant_b, %{
               "name" => "Partial Station",
               "meta" => %{"enrolled_station_id" => s1.id}
             })

    refute SalixStore.Stations.active_enrollment?(tenant_b, group_b, s1.id, nil)

    refute SalixEnv.ConnectorTokens.credential_live_authorized?(%{
             "tenant_id" => tenant_b,
             "group_id" => group_b,
             "meta" => %{"enrolled_station_id" => s1.id}
           })

    # P2 #2 (Round 12): Reverse partial metadata — lone enrolled_station_at without
    # enrolled_station_id is ALSO rejected at minting, live-gated, and denied on read.
    assert {:error, {:bad_request, _}} =
             SalixEnv.ConnectorTokens.create_group_connector_token(group_b, tenant_b, %{
               "name" => "Partial EnrolledAt Only",
               "meta" => %{"enrolled_station_at" => 1_700_000_000_000_000}
             })

    lone_at_rec = %{
      "tenant_id" => tenant_b,
      "group_id" => group_b,
      "meta" => %{"enrolled_station_at" => 1_700_000_000_000_000}
    }

    assert SalixEnv.ConnectorTokens.live_authority_gated?(lone_at_rec) == true
    refute SalixEnv.ConnectorTokens.credential_live_authorized?(lone_at_rec)

    # P2 #2: Delayed cleanup for an older enrollment generation MUST NOT wipe the
    # StationDeviceLookup row of the newer re-enrollment, so stable device_id is preserved.
    s1_b2_row = SalixStore.Repo.get!(SalixStore.Stations.Station, s1.id)
    s1_b2_enrolled_us = DateTime.to_unix(s1_b2_row.enrolled_at, :microsecond)
    devices_before = SalixStore.StationDeviceLookup.devices_of_station(tenant_b, group_b, s1.id)
    assert devices_before != []

    assert :ok =
             SalixEnv.ConnectorTokens.revoke_station_devices(
               tenant_b,
               group_b,
               s1.id,
               s1_b2_enrolled_us - 1
             )

    assert SalixStore.StationDeviceLookup.devices_of_station(tenant_b, group_b, s1.id) ==
             devices_before

    assert SalixEnv.ConnectorTokens.credential_active?(s1_b2_hash)

    # P1 #3: Create an active CMFT enroll token before delete_sandbox, fail L4ES once so
    # sandbox remains in durable "deleting" state, verify concurrent consume & bind are
    # rejected under FOR UPDATE lock, then retry delete_sandbox and assert single :removed event.
    enroll_tok_id = SystemsRuntime.Proc.uuid()
    enroll_secret = "r11-cmft-enroll-secret"

    BridgeForTeams.Repo.insert_all("cmft_enroll_tokens", [
      %{
        id: Ecto.UUID.dump!(enroll_tok_id),
        org_id: Ecto.UUID.dump!(cmft_org_id),
        project_id: Ecto.UUID.dump!(cmft_proj_id),
        sandbox_id: Ecto.UUID.dump!(cmft_sb_id),
        tenant_id: tenant_b,
        group_id: group_b,
        enroller_user_id: ctx.user["id"],
        name: "R11 CMFT Enroll",
        secret_hash: :crypto.hash(:sha256, enroll_secret),
        max_uses: 5,
        uses_count: 0,
        expires_at: DateTime.add(now_dt, 3600, :second),
        created_at: now_dt
      }
    ])

    assert :ok =
             SalixStore.Stations.Events.subscribe(SalixStore.Stations.Events.station_topic(s1.id))

    # Assign a real CMFT-managed subscription account to cmft_sb_id so we verify P2 #3
    # (unassign failure keeps "deleting"; recovery unassigns the account and finishes delete).
    cmft_pool_tenant = SalixAgent.CmftProfiles.tenant_id()

    _ =
      Salix.Control.Tenants.create_preallocated(
        %{"name" => "CMFT Pool", "product" => "bft"},
        cmft_pool_tenant
      )

    assert {:ok, cmft_acct} =
             SalixAgent.AccountPool.create(cmft_pool_tenant, %{
               "credential_kind" => "provider_api_key",
               "source" => "anthropic",
               "api_key" => "sk-ant-cmft-r12-unassign",
               "name" => "R12 CMFT Assigned Account"
             })

    assert {:ok, _} =
             SalixAgent.SubscriptionStore.locked_account(
               cmft_pool_tenant,
               cmft_acct["id"],
               fn current ->
                 updated =
                   current
                   |> Map.drop(["version"])
                   |> Map.put("managed_by", "cmft_station")
                   |> Map.put("cmft_sandbox_id", cmft_sb_id)

                 SalixAgent.SubscriptionStore.update(
                   cmft_pool_tenant,
                   updated,
                   current["version"]
                 )
               end
             )

    prev_roster_mod = SystemsRuntime.get_env(:bridge_for_teams_core, :cmft_station_roster_mod)
    prev_profiles_mod = SystemsRuntime.get_env(:bridge_for_teams_core, :cmft_profiles_mod)

    on_exit(fn ->
      R11ToggleL4ESClient.clear_result()

      if is_nil(prev_roster_mod),
        do: SystemsRuntime.delete_env(:bridge_for_teams_core, :cmft_station_roster_mod),
        else:
          SystemsRuntime.put_env(
            :bridge_for_teams_core,
            :cmft_station_roster_mod,
            prev_roster_mod
          )

      if is_nil(prev_profiles_mod),
        do: SystemsRuntime.delete_env(:bridge_for_teams_core, :cmft_profiles_mod),
        else:
          SystemsRuntime.put_env(:bridge_for_teams_core, :cmft_profiles_mod, prev_profiles_mod)
    end)

    # P1 #4 & P1 #3: When roster removal fails transiently after claiming "deleting",
    # sandbox stays "deleting" with station_id still set and roster row still active,
    # YET project MCP, managed profiles, and start/stop/sync MUST ALL refuse it!
    {:ok, cmft_s1_active} = SalixStore.Stations.active_station(s1.id)

    from(s in BridgeForTeams.Schema.CmftSandbox, where: s.id == ^cmft_sb_id)
    |> BridgeForTeams.Repo.update_all(
      set: [
        bound_station_enrolled_at_us: DateTime.to_unix(cmft_s1_active.enrolled_at, :microsecond)
      ]
    )

    SystemsRuntime.put_env(:bridge_for_teams_core, :cmft_station_roster_mod, R12FailingRoster)

    assert {:error, {:roster_remove_failed, :roster_db_down}} =
             BridgeForTeams.Cmft.delete_sandbox(cmft_sb_id)

    deleting_after_roster_fail =
      BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftSandbox, cmft_sb_id)

    assert deleting_after_roster_fail.state == "deleting"
    assert deleting_after_roster_fail.station_id == s1.id

    assert BridgeForTeams.Cmft.managed_mcp_servers_frame(s1.id) == :not_managed
    assert BridgeForTeams.Cmft.station_mcp_context(s1.id) == {:error, :not_managed}
    assert BridgeForTeams.Cmft.Subscriptions.managed_profiles_frame(s1.id) == :not_managed

    assert {:error, :not_found} = BridgeForTeams.Cmft.start_sandbox(cmft_sb_id)
    assert {:error, :not_found} = BridgeForTeams.Cmft.stop_sandbox(cmft_sb_id)
    assert {:error, :not_found} = BridgeForTeams.Cmft.sync_sandbox(cmft_sb_id)

    assert BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftSandbox, cmft_sb_id).state ==
             "deleting"

    # Restore real roster module; fail L4ES once so roster is removed + station_id cleared
    # BEFORE L4ES fails.
    if is_nil(prev_roster_mod),
      do: SystemsRuntime.delete_env(:bridge_for_teams_core, :cmft_station_roster_mod),
      else:
        SystemsRuntime.put_env(:bridge_for_teams_core, :cmft_station_roster_mod, prev_roster_mod)

    R11ToggleL4ESClient.set_result({:error, :transient_l4es})

    assert {:error, {:l4es_error, :transient_l4es}} =
             BridgeForTeams.Cmft.delete_sandbox(cmft_sb_id)

    # Roster removed and station_removed emitted ONCE already; sandbox stays "deleting"
    # with station_id cleared to nil so retry can NEVER touch a re-enrolled generation.
    assert_received {:comma_station, :removed}
    refute_received {:comma_station, :removed}
    refute SalixEnv.ConnectorTokens.credential_active?(s1_b2_hash)

    deleting_row =
      BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftSandbox, cmft_sb_id)

    assert deleting_row.state == "deleting"
    assert is_nil(deleting_row.station_id)

    # Concurrent enrollment attempts during "deleting" MUST fail closed!
    assert {:error, :comma_upgrade_required} =
             BridgeForTeams.Cmft.consume_enroll_token(
               tenant_b,
               group_b,
               enroll_tok_id,
               enroll_secret
             )

    assert {:error, :token_expired_or_used} =
             BridgeForTeams.Cmft.validate_enroll_token_v2(
               tenant_b,
               group_b,
               enroll_tok_id,
               enroll_secret,
               "st_race_new"
             )

    assert {:error, :sandbox_deleted} =
             BridgeForTeams.Cmft.register_managed_station_with_rollback(cmft_sb_id, "st_race_new")

    # P1 #5: Re-enroll the SAME station s1 normally into the SAME group ws_b between
    # the two delete_sandbox calls -> new enrolled_at generation + fresh active credential.
    s1_b3_token = enroll_station!.(ws_b.id, s1, "Station 1 Re-enrolled Gen 3")
    s1_b3_hash = :crypto.hash(:sha256, s1_b3_token) |> Base.encode16(case: :lower)
    s1_b3_row = SalixStore.Repo.get!(SalixStore.Stations.Station, s1.id)
    assert is_nil(s1_b3_row.removed_at)
    assert DateTime.compare(s1_b3_row.enrolled_at, s1_b2_row.enrolled_at) == :gt
    assert SalixEnv.ConnectorTokens.credential_active?(s1_b3_hash)

    # P2 #3: When unassign_sandbox_accounts fails after L4ES delete succeeds, delete_sandbox
    # MUST return error and stay "deleting" (never claim deleted while account stays bound).
    R11ToggleL4ESClient.set_result(:ok)
    SystemsRuntime.put_env(:bridge_for_teams_core, :cmft_profiles_mod, R12FailingProfiles)

    assert {:error, {:unassign_accounts_failed, :profiles_unavailable}} =
             BridgeForTeams.Cmft.delete_sandbox(cmft_sb_id)

    assert BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftSandbox, cmft_sb_id).state ==
             "deleting"

    # Restore real CmftProfiles -> retry delete_sandbox completes, unassigns the real account,
    # and leaves s1's NEW generation in ws_b completely untouched!
    if is_nil(prev_profiles_mod),
      do: SystemsRuntime.delete_env(:bridge_for_teams_core, :cmft_profiles_mod),
      else: SystemsRuntime.put_env(:bridge_for_teams_core, :cmft_profiles_mod, prev_profiles_mod)

    assert {:ok, %{"state" => "deleted"}} = BridgeForTeams.Cmft.delete_sandbox(cmft_sb_id)
    refute_received {:comma_station, :removed}

    # Verify the real CMFT account is now unassigned.
    assert {:ok, unassigned_acct} =
             SalixAgent.SubscriptionStore.get(cmft_pool_tenant, cmft_acct["id"])

    assert is_nil(unassigned_acct["cmft_sandbox_id"])

    # Verify s1's new generation in ws_b survived delete retry completely intact!
    s1_b3_after = SalixStore.Repo.get!(SalixStore.Stations.Station, s1.id)
    assert is_nil(s1_b3_after.removed_at)
    assert s1_b3_after.enrolled_at == s1_b3_row.enrolled_at
    assert SalixEnv.ConnectorTokens.credential_active?(s1_b3_hash)

    refute SalixEnv.ConnectorTokens.credential_active?(s1_b2_hash)
    assert SalixEnv.ConnectorTokens.credential_active?(s2_a_hash)
    assert SalixEnv.ConnectorTokens.credential_active?(legacy_desktop_hash)
  end

  test "BFT open-enrollment (group enroller) re-enrollment through real enroll endpoint preserves stable device_id" do
    defmodule R7OpenEnrollmentMembers do
      def open_enrollment?(_tenant_id, _group_id), do: true
      def role(_tenant_id, _group_id, _user_id), do: :none
      def workspace_name(_tenant_id, _group_id), do: {:ok, "BFT Open Group"}
      def read_only_role?(_role), do: false
      def members(_tenant_id, _group_id), do: []
    end

    prev_members = SystemsRuntime.get_env(:salix_store, :station_members, [])

    SystemsRuntime.put_env(
      :salix_store,
      :station_members,
      List.wrap(prev_members) ++ [R7OpenEnrollmentMembers]
    )

    on_exit(fn -> SystemsRuntime.put_env(:salix_store, :station_members, prev_members) end)

    {:ok, %{"tenant_id" => tenant_id}} = Salix.Control.Tenants.create(%{"name" => "BFT Open"})

    {:ok, %{"group_id" => group_id}} =
      Salix.Control.Groups.create(%{"name" => "BFT Open"}, tenant_id)

    s1 = keypair()

    # Issue two valid group-enroller ("group") one-time enrollment grants through the real API.
    assert {:ok, grant1} =
             Comma.Stations.create_group_enrollment(
               tenant_id,
               group_id,
               "group",
               "BFT Open Host",
               @origin
             )

    sig1 = sign(s1, Comma.Stations.Signature.enroll_message(@origin, grant1["token"], s1.id))

    enroll1 =
      CommaWeb.TestSupport.RouterClient.request!(:post, "/v1/comma/stations/enroll",
        json: %{"token" => grant1["token"], "station" => s1.id, "signature" => sig1},
        retry: false
      )

    assert enroll1.status == 200
    tok1 = enroll1.body["connector"]["token"]
    assert {:ok, ^tenant_id, rec1} = SalixEnv.ConnectorTokens.validate_connector_token(tok1)
    assert is_binary(rec1["device_id"]) and rec1["device_id"] != ""
    assert is_nil(rec1["meta"]["owner_user_id"])

    assert {:ok, grant2} =
             Comma.Stations.create_group_enrollment(
               tenant_id,
               group_id,
               "group",
               "BFT Open Host",
               @origin
             )

    sig2 = sign(s1, Comma.Stations.Signature.enroll_message(@origin, grant2["token"], s1.id))

    enroll2 =
      CommaWeb.TestSupport.RouterClient.request!(:post, "/v1/comma/stations/enroll",
        json: %{"token" => grant2["token"], "station" => s1.id, "signature" => sig2},
        retry: false
      )

    assert enroll2.status == 200
    tok2 = enroll2.body["connector"]["token"]
    assert {:ok, ^tenant_id, rec2} = SalixEnv.ConnectorTokens.validate_connector_token(tok2)
    assert rec2["device_id"] == rec1["device_id"]
    assert is_nil(rec2["meta"]["owner_user_id"])
  end

  test "Station enrollment and Desktop Connector never share device_id even if StationDeviceLookup is polluted",
       ctx do
    ws = workspace!(ctx.user)
    tenant_id = ws.salix_tenant_id
    group_id = ws.salix_group_id
    ws_id = ws.id
    owner_id = ctx.user["id"]

    # 1. Mint an independent Desktop Connector (enrolled_station_id: nil).
    assert {:ok, desktop_tok} =
             SalixEnv.ConnectorTokens.create_group_connector_token(group_id, tenant_id, %{
               "name" => "Independent Desktop",
               "meta" => %{
                 "owner_user_id" => owner_id,
                 "workspace_id" => ws_id,
                 "surface" => "comma",
                 "credential_origin" => "workspace_connector"
               }
             })

    # 2. Pollute StationDeviceLookup so s1 points at desktop_tok's device_id BEFORE enrolling s1.
    s1 = keypair()

    assert :ok =
             SalixStore.StationDeviceLookup.record(
               tenant_id,
               group_id,
               desktop_tok["device_id"],
               s1.id,
               owner_id
             )

    # 3. Enroll s1 via /v1/comma/stations/enroll -> MUST allocate a fresh device_id,
    #    NOT reuse desktop_tok's device_id!
    tok1_resp =
      post(ctx, ctx.session, "/v1/comma/workspaces/#{ws_id}/stations/enrollments", %{
        "name" => "Dedicated Station"
      })

    assert tok1_resp.status == 200
    tok1 = tok1_resp.body["token"]
    sig1 = sign(s1, Comma.Stations.Signature.enroll_message(@origin, tok1, s1.id))

    enroll1 =
      CommaWeb.TestSupport.RouterClient.request!(:post, "/v1/comma/stations/enroll",
        json: %{"token" => tok1, "station" => s1.id, "signature" => sig1},
        retry: false
      )

    assert enroll1.status == 200
    station_tok = enroll1.body["connector"]["token"]

    assert {:ok, ^tenant_id, station_rec} =
             SalixEnv.ConnectorTokens.validate_connector_token(station_tok)

    assert station_rec["device_id"] != desktop_tok["device_id"]

    # 4. Direct call trying to reuse desktop_tok["device_id"] for a Station enrollment
    #    MUST fail closed with :stable_device_unavailable!
    assert {:error, :stable_device_unavailable} =
             SalixEnv.ConnectorTokens.create_group_connector_token(group_id, tenant_id, %{
               "name" => "Direct Station Mint",
               "stable_device_id" => desktop_tok["device_id"],
               "meta" => %{
                 "owner_user_id" => owner_id,
                 "workspace_id" => ws_id,
                 "surface" => "comma",
                 "enrolled_station_id" => s1.id,
                 "enrolled_station_at" =>
                   DateTime.to_unix(SystemsClock.timestamp(:utc_datetime_usec), :microsecond)
               }
             })

    # 5. Reverse direction: Desktop Connector trying to reuse Station's device_id MUST fail closed too!
    assert {:error, :stable_device_unavailable} =
             SalixEnv.ConnectorTokens.create_group_connector_token(group_id, tenant_id, %{
               "name" => "Direct Desktop Mint",
               "stable_device_id" => station_rec["device_id"],
               "meta" => %{
                 "owner_user_id" => owner_id,
                 "workspace_id" => ws_id,
                 "surface" => "comma",
                 "credential_origin" => "workspace_connector"
               }
             })

    # 6. Removing s1 revokes Station connector while Desktop Connector stays active.
    station_hash = :crypto.hash(:sha256, station_tok) |> Base.encode16(case: :lower)
    desktop_hash = :crypto.hash(:sha256, desktop_tok["token"]) |> Base.encode16(case: :lower)
    del_resp = delete(ctx, "/v1/comma/workspaces/#{ws_id}/stations/#{s1.id}")
    assert del_resp.status == 200
    refute SalixEnv.ConnectorTokens.credential_active?(station_hash)
    assert {:error, :unauthorized} = SalixEnv.ConnectorTokens.admit_registration(station_hash)
    assert SalixEnv.ConnectorTokens.credential_active?(desktop_hash)
    assert :ok = SalixEnv.ConnectorTokens.admit_registration(desktop_hash)
  end

  test "in-flight CMFT sync_sandbox returning after delete claim never overwrites deleting state",
       ctx do
    ws = workspace!(ctx.user)
    now_dt = SystemsClock.timestamp(:utc_datetime_usec)
    cmft_org_id = SystemsRuntime.Proc.uuid()
    cmft_proj_id = SystemsRuntime.Proc.uuid()
    sb_ok_id = SystemsRuntime.Proc.uuid()
    sb_err_id = SystemsRuntime.Proc.uuid()

    BridgeForTeams.Repo.insert_all("organizations", [
      %{
        id: Ecto.UUID.dump!(cmft_org_id),
        name: "R12 Sync Race Org",
        slug: "r12-sync-race-#{SystemsRuntime.Proc.unique_integer([:positive])}",
        status: "active",
        billing_account_id: "ba_r12_sync_#{SystemsRuntime.Proc.unique_integer([:positive])}",
        salix_tenant_id: ws.salix_tenant_id,
        created_at: now_dt,
        updated_at: now_dt
      }
    ])

    BridgeForTeams.Repo.insert_all("projects", [
      %{
        id: Ecto.UUID.dump!(cmft_proj_id),
        org_id: Ecto.UUID.dump!(cmft_org_id),
        name: "R12 Sync Race Project",
        slug: "r12-sync-proj-#{SystemsRuntime.Proc.unique_integer([:positive])}",
        status: "active",
        execution_mode: "cmft",
        salix_group_id: ws.salix_group_id,
        created_at: now_dt,
        updated_at: now_dt
      }
    ])

    BridgeForTeams.Repo.insert_all("cmft_sandboxes", [
      %{
        id: Ecto.UUID.dump!(sb_ok_id),
        org_id: Ecto.UUID.dump!(cmft_org_id),
        project_id: Ecto.UUID.dump!(cmft_proj_id),
        salix_tenant_id: ws.salix_tenant_id,
        salix_group_id: ws.salix_group_id,
        sandbox_name: "r12-race-ok-#{SystemsRuntime.Proc.unique_integer([:positive])}",
        image: "monoid:latest",
        size: "standard",
        state: "running",
        desired_state: "running",
        created_at: now_dt,
        updated_at: now_dt
      },
      %{
        id: Ecto.UUID.dump!(sb_err_id),
        org_id: Ecto.UUID.dump!(cmft_org_id),
        project_id: Ecto.UUID.dump!(cmft_proj_id),
        salix_tenant_id: ws.salix_tenant_id,
        salix_group_id: ws.salix_group_id,
        sandbox_name: "r12-race-err-#{SystemsRuntime.Proc.unique_integer([:positive])}",
        image: "monoid:latest",
        size: "standard",
        state: "running",
        desired_state: "running",
        created_at: now_dt,
        updated_at: now_dt
      }
    ])

    prev_l4es = SystemsRuntime.get_env(:bridge_for_teams_core, :cmft_l4es_client)
    SystemsRuntime.put_env(:bridge_for_teams_core, :cmft_l4es_client, R12SyncRaceL4ESClient)

    on_exit(fn ->
      R12SyncRaceL4ESClient.clear()

      if is_nil(prev_l4es),
        do: SystemsRuntime.delete_env(:bridge_for_teams_core, :cmft_l4es_client),
        else: SystemsRuntime.put_env(:bridge_for_teams_core, :cmft_l4es_client, prev_l4es)
    end)

    # Branch 1: sync_sandbox gets {:ok, running} AFTER delete_sandbox claimed "deleting".
    R12SyncRaceL4ESClient.configure(sb_ok_id, {:ok, %{"status" => "running"}})
    assert {:error, :not_found} = BridgeForTeams.Cmft.sync_sandbox(sb_ok_id)

    assert BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftSandbox, sb_ok_id).state ==
             "deleting"

    # Branch 2: sync_sandbox gets {:error, :timeout} AFTER delete_sandbox claimed "deleting".
    R12SyncRaceL4ESClient.configure(sb_err_id, {:error, :timeout})
    assert {:error, {:l4es_error, :timeout}} = BridgeForTeams.Cmft.sync_sandbox(sb_err_id)

    assert BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftSandbox, sb_err_id).state ==
             "deleting"
  end

  defmodule R13CreateStartRaceL4ESClient do
    def configure(opts) do
      :persistent_term.put({__MODULE__, :opts}, opts)
      :persistent_term.put({__MODULE__, :events}, [])
    end

    def events, do: :persistent_term.get({__MODULE__, :events}, [])

    def clear do
      :persistent_term.erase({__MODULE__, :opts})
      :persistent_term.erase({__MODULE__, :events})
    end

    defp record(event) do
      prev = :persistent_term.get({__MODULE__, :events}, [])
      :persistent_term.put({__MODULE__, :events}, prev ++ [event])
    end

    def create_sandbox(group_id, sandbox_name, _opts) do
      cfg = :persistent_term.get({__MODULE__, :opts})
      record({:create, group_id, sandbox_name})

      # Find the sandbox row by sandbox_name and run delete_sandbox while L4ES create is in flight!
      sb =
        BridgeForTeams.Repo.get_by!(BridgeForTeams.Schema.CmftSandbox, sandbox_name: sandbox_name)

      case cfg.delete_mode do
        :complete ->
          {:ok, _} = BridgeForTeams.Cmft.delete_sandbox(sb.id)

        :leave_deleting ->
          {:error, {:l4es_error, :simulated_delete_pause}} =
            BridgeForTeams.Cmft.delete_sandbox(sb.id)
      end

      cfg.create_result
    end

    def delete_sandbox(group_id, sandbox_name) do
      cfg = :persistent_term.get({__MODULE__, :opts})
      ev = :persistent_term.get({__MODULE__, :events}, [])
      delete_count = Enum.count(ev, fn e -> elem(e, 0) == :delete end)
      record({:delete, delete_count + 1, group_id, sandbox_name})

      if cfg.delete_mode == :leave_deleting and delete_count == 0 do
        {:error, :simulated_delete_pause}
      else
        :ok
      end
    end
  end

  defmodule R13FailingRosterMod do
    def reset do
      :persistent_term.put({__MODULE__, :unconditional_called}, false)
    end

    def unconditional_called?,
      do: :persistent_term.get({__MODULE__, :unconditional_called}, false)

    def clear do
      :persistent_term.erase({__MODULE__, :unconditional_called})
    end

    def active_station(_station_id), do: {:error, :db_unavailable}

    def remove_returning_enrolled_at(_tenant_id, _group_id, _station_id, _expected_us),
      do: {:error, :db_unavailable}

    def remove_returning_enrolled_at(_tenant_id, _group_id, _station_id) do
      :persistent_term.put({__MODULE__, :unconditional_called}, true)
      {:ok, nil}
    end
  end

  defmodule R13OkL4ESClient do
    def delete_sandbox(_group_id, _sandbox_name), do: :ok
  end

  test "CMFT create_sandbox and start_sandbox racing with delete_sandbox never overwrite deleting/deleted and compensate remote L4ES orphans",
       ctx do
    ws = workspace!(ctx.user)
    now_dt = SystemsClock.timestamp(:utc_datetime_usec)
    cmft_org_id = SystemsRuntime.Proc.uuid()
    cmft_proj_id = SystemsRuntime.Proc.uuid()

    BridgeForTeams.Repo.insert_all("organizations", [
      %{
        id: Ecto.UUID.dump!(cmft_org_id),
        name: "R13 Create Race Org",
        slug: "r13-create-race-#{SystemsRuntime.Proc.unique_integer([:positive])}",
        status: "active",
        billing_account_id: "ba_r13_create_#{SystemsRuntime.Proc.unique_integer([:positive])}",
        salix_tenant_id: ws.salix_tenant_id,
        created_at: now_dt,
        updated_at: now_dt
      }
    ])

    BridgeForTeams.Repo.insert_all("projects", [
      %{
        id: Ecto.UUID.dump!(cmft_proj_id),
        org_id: Ecto.UUID.dump!(cmft_org_id),
        name: "R13 Create Race Project",
        slug: "r13-create-proj-#{SystemsRuntime.Proc.unique_integer([:positive])}",
        status: "active",
        execution_mode: "cmft",
        salix_group_id: ws.salix_group_id,
        created_at: now_dt,
        updated_at: now_dt
      }
    ])

    prev_l4es = SystemsRuntime.get_env(:bridge_for_teams_core, :cmft_l4es_client)

    SystemsRuntime.put_env(
      :bridge_for_teams_core,
      :cmft_l4es_client,
      R13CreateStartRaceL4ESClient
    )

    on_exit(fn ->
      R13CreateStartRaceL4ESClient.clear()

      if is_nil(prev_l4es),
        do: SystemsRuntime.delete_env(:bridge_for_teams_core, :cmft_l4es_client),
        else: SystemsRuntime.put_env(:bridge_for_teams_core, :cmft_l4es_client, prev_l4es)
    end)

    # Case 1 (P1-4): create_sandbox L4ES returns {:ok, running} AFTER delete_sandbox completed ("deleted").
    # DB MUST remain "deleted" AND compensating L4ES.delete_sandbox MUST run so no remote orphan remains.
    R13CreateStartRaceL4ESClient.configure(%{
      delete_mode: :complete,
      create_result: {:ok, %{"status" => "running"}}
    })

    assert {:error, :not_found} =
             BridgeForTeams.Cmft.create_sandbox(cmft_proj_id, %{"image" => "monoid:latest"})

    events_1 = R13CreateStartRaceL4ESClient.events()

    assert [{:create, _, sb_name_1}, {:delete, 1, _, sb_name_1}, {:delete, 2, _, sb_name_1}] =
             events_1

    assert BridgeForTeams.Repo.get_by!(BridgeForTeams.Schema.CmftSandbox, sandbox_name: sb_name_1).state ==
             "deleted"

    # Case 2 (P1-4): create_sandbox L4ES returns {:error, :timeout} AFTER delete_sandbox claimed "deleting".
    # DB MUST remain "deleting" (NOT overwritten to "error") AND compensating L4ES.delete_sandbox MUST run.
    R13CreateStartRaceL4ESClient.configure(%{
      delete_mode: :leave_deleting,
      create_result: {:error, :timeout}
    })

    assert {:error, :not_found} =
             BridgeForTeams.Cmft.create_sandbox(cmft_proj_id, %{"image" => "monoid:latest"})

    events_2 = R13CreateStartRaceL4ESClient.events()

    assert [{:create, _, sb_name_2}, {:delete, 1, _, sb_name_2}, {:delete, 2, _, sb_name_2}] =
             events_2

    assert BridgeForTeams.Repo.get_by!(BridgeForTeams.Schema.CmftSandbox, sandbox_name: sb_name_2).state ==
             "deleting"

    # Case 3 (P1-4): start_sandbox L4ES returns {:ok, running} AFTER delete_sandbox completed ("deleted").
    # DB MUST remain "deleted" AND compensating L4ES.delete_sandbox MUST run!
    sb_start_id = SystemsRuntime.Proc.uuid()
    sb_start_name = "r13-start-race-#{SystemsRuntime.Proc.unique_integer([:positive])}"

    BridgeForTeams.Repo.insert_all("cmft_sandboxes", [
      %{
        id: Ecto.UUID.dump!(sb_start_id),
        org_id: Ecto.UUID.dump!(cmft_org_id),
        project_id: Ecto.UUID.dump!(cmft_proj_id),
        salix_tenant_id: ws.salix_tenant_id,
        salix_group_id: ws.salix_group_id,
        sandbox_name: sb_start_name,
        image: "monoid:latest",
        size: "standard",
        state: "stopped",
        desired_state: "stopped",
        created_at: now_dt,
        updated_at: now_dt
      }
    ])

    R13CreateStartRaceL4ESClient.configure(%{
      delete_mode: :complete,
      create_result: {:ok, %{"status" => "running"}}
    })

    assert {:error, :not_found} = BridgeForTeams.Cmft.start_sandbox(sb_start_id)

    events_3 = R13CreateStartRaceL4ESClient.events()

    assert [
             {:create, _, ^sb_start_name},
             {:delete, 1, _, ^sb_start_name},
             {:delete, 2, _, ^sb_start_name}
           ] =
             events_3

    assert BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftSandbox, sb_start_id).state ==
             "deleted"
  end

  test "CMFT delete fails closed when generation lookup fails, preserves re-enrolled G2 via persisted generation, and rejects Subscriptions on deleting sandboxes",
       ctx do
    import Ecto.Query

    ws = workspace!(ctx.user)
    tenant_id = ws.salix_tenant_id
    group_id = ws.salix_group_id
    now_dt = SystemsClock.timestamp(:utc_datetime_usec)
    cmft_org_id = SystemsRuntime.Proc.uuid()
    cmft_proj_id = SystemsRuntime.Proc.uuid()
    sb_unavail_id = SystemsRuntime.Proc.uuid()
    sb_gen_id = SystemsRuntime.Proc.uuid()

    BridgeForTeams.Repo.insert_all("organizations", [
      %{
        id: Ecto.UUID.dump!(cmft_org_id),
        name: "R13 Gen Guard Org",
        slug: "r13-gen-guard-#{SystemsRuntime.Proc.unique_integer([:positive])}",
        status: "active",
        billing_account_id: "ba_r13_gen_#{SystemsRuntime.Proc.unique_integer([:positive])}",
        salix_tenant_id: tenant_id,
        created_at: now_dt,
        updated_at: now_dt
      }
    ])

    BridgeForTeams.Repo.insert_all("projects", [
      %{
        id: Ecto.UUID.dump!(cmft_proj_id),
        org_id: Ecto.UUID.dump!(cmft_org_id),
        name: "R13 Gen Guard Project",
        slug: "r13-gen-proj-#{SystemsRuntime.Proc.unique_integer([:positive])}",
        status: "active",
        execution_mode: "cmft",
        salix_group_id: group_id,
        created_at: now_dt,
        updated_at: now_dt
      }
    ])

    s_unavail = keypair()

    BridgeForTeams.Repo.insert_all("cmft_sandboxes", [
      %{
        id: Ecto.UUID.dump!(sb_unavail_id),
        org_id: Ecto.UUID.dump!(cmft_org_id),
        project_id: Ecto.UUID.dump!(cmft_proj_id),
        salix_tenant_id: tenant_id,
        salix_group_id: group_id,
        sandbox_name: "r13-gen-unavail-#{SystemsRuntime.Proc.unique_integer([:positive])}",
        image: "monoid:latest",
        size: "standard",
        state: "running",
        desired_state: "running",
        station_id: s_unavail.id,
        created_at: now_dt,
        updated_at: now_dt
      },
      %{
        id: Ecto.UUID.dump!(sb_gen_id),
        org_id: Ecto.UUID.dump!(cmft_org_id),
        project_id: Ecto.UUID.dump!(cmft_proj_id),
        salix_tenant_id: tenant_id,
        salix_group_id: group_id,
        sandbox_name: "r13-gen-persist-#{SystemsRuntime.Proc.unique_integer([:positive])}",
        image: "monoid:latest",
        size: "standard",
        state: "running",
        desired_state: "running",
        created_at: now_dt,
        updated_at: now_dt
      }
    ])

    prev_l4es = SystemsRuntime.get_env(:bridge_for_teams_core, :cmft_l4es_client)
    prev_roster = SystemsRuntime.get_env(:bridge_for_teams_core, :cmft_station_roster_mod)

    on_exit(fn ->
      R13FailingRosterMod.clear()

      if is_nil(prev_l4es),
        do: SystemsRuntime.delete_env(:bridge_for_teams_core, :cmft_l4es_client),
        else: SystemsRuntime.put_env(:bridge_for_teams_core, :cmft_l4es_client, prev_l4es)

      if is_nil(prev_roster),
        do: SystemsRuntime.delete_env(:bridge_for_teams_core, :cmft_station_roster_mod),
        else:
          SystemsRuntime.put_env(:bridge_for_teams_core, :cmft_station_roster_mod, prev_roster)
    end)

    SystemsRuntime.put_env(:bridge_for_teams_core, :cmft_l4es_client, R13OkL4ESClient)

    # Part 1 (P1-5): If active_station/1 fails (and no persisted generation marker exists),
    # delete_sandbox MUST fail closed with {:error, {:roster_remove_failed, :db_unavailable}},
    # keep state "deleting", and NEVER degrade to unconditional 3-arg removal!

    from(s in BridgeForTeams.Schema.CmftSandbox, where: s.id == ^sb_unavail_id)
    |> BridgeForTeams.Repo.update_all(set: [bound_station_enrolled_at_us: 1_700_000_000_000_001])

    R13FailingRosterMod.reset()
    SystemsRuntime.put_env(:bridge_for_teams_core, :cmft_station_roster_mod, R13FailingRosterMod)

    assert {:error, {:roster_remove_failed, :db_unavailable}} =
             BridgeForTeams.Cmft.delete_sandbox(sb_unavail_id)

    assert R13FailingRosterMod.unconditional_called?() == false

    assert BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftSandbox, sb_unavail_id).state ==
             "deleting"

    # Part 2 (P2-2): Subscriptions.add_account and Subscriptions.assign_account MUST reject
    # targeting a "deleting" sandbox (atomic FOR UPDATE check) and leave ZERO accounts bound!
    assert {:ok, pool} =
             BridgeForTeams.Cmft.Subscriptions.create_pool(%{
               "tenant_id" => tenant_id,
               "provider" => "anthropic",
               "name" => "R13 Deleting Guard Pool"
             })

    assert {:error, :sandbox_not_found} =
             BridgeForTeams.Cmft.Subscriptions.add_account(pool["id"], %{
               "sandbox_id" => sb_unavail_id,
               "provider" => "anthropic",
               "credential" => "api_key",
               "api_key" => "sk-ant-r13-blocked",
               "label" => "Blocked Add"
             })

    assert {:ok, unassigned_acct} =
             BridgeForTeams.Cmft.Subscriptions.add_account(pool["id"], %{
               "provider" => "anthropic",
               "credential" => "api_key",
               "api_key" => "sk-ant-r13-unassigned",
               "label" => "Unassigned Acct"
             })

    assert {:error, :sandbox_not_found} =
             BridgeForTeams.Cmft.Subscriptions.assign_account(
               unassigned_acct["id"],
               sb_unavail_id
             )

    pools_resp =
      case BridgeForTeams.Cmft.Subscriptions.list_pools([]) do
        {:ok, m} when is_map(m) -> m
        m when is_map(m) -> m
      end

    pools_after = pools_resp["pools"] || pools_resp["items"] || []
    target_pool = Enum.find(pools_after, &(&1["id"] == pool["id"]))
    assert target_pool != nil

    bound_after =
      (target_pool["accounts"] || [])
      |> Enum.filter(&(&1["sandbox_id"] == sb_unavail_id))

    assert bound_after == []

    # Restore real SalixStore.Stations for Part 3 & Part 4.
    if is_nil(prev_roster),
      do: SystemsRuntime.delete_env(:bridge_for_teams_core, :cmft_station_roster_mod),
      else: SystemsRuntime.put_env(:bridge_for_teams_core, :cmft_station_roster_mod, prev_roster)

    # Part 3 (P1-5): Persisted generation marker G1 protects re-enrolled G2 in the SAME group
    # even when CmftSandbox.station_id was NOT yet cleared before G2 enrolled!
    s_gen = keypair()

    enroll_tok_id = SystemsRuntime.Proc.uuid()
    enroll_secret = "r13-cmft-gen-secret"

    BridgeForTeams.Repo.insert_all("cmft_enroll_tokens", [
      %{
        id: Ecto.UUID.dump!(enroll_tok_id),
        org_id: Ecto.UUID.dump!(cmft_org_id),
        project_id: Ecto.UUID.dump!(cmft_proj_id),
        sandbox_id: Ecto.UUID.dump!(sb_gen_id),
        tenant_id: tenant_id,
        group_id: group_id,
        enroller_user_id: ctx.user["id"],
        name: "R13 CMFT Gen Enroll",
        secret_hash: :crypto.hash(:sha256, enroll_secret),
        max_uses: 1,
        uses_count: 0,
        expires_at: DateTime.add(now_dt, 3600, :second),
        created_at: now_dt
      }
    ])

    enroll_tok_1 = "cmft.#{tenant_id}.#{group_id}.#{enroll_tok_id}.#{enroll_secret}"

    sig_cmft =
      sign(s_gen, Comma.Stations.Signature.enroll_message(@origin, enroll_tok_1, s_gen.id))

    resp_cmft =
      CommaWeb.TestSupport.RouterClient.request!(:post, "/v1/comma/stations/enroll",
        json: %{"token" => enroll_tok_1, "station" => s_gen.id, "signature" => sig_cmft},
        retry: false
      )

    assert resp_cmft.status == 200
    assert {:ok, active_g1} = SalixStore.Stations.active_station(s_gen.id)
    g1_us = DateTime.to_unix(active_g1.enrolled_at, :microsecond)

    sb_gen_after_enroll = BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftSandbox, sb_gen_id)
    s_gen_id = sb_gen_after_enroll.station_id
    assert sb_gen_after_enroll.bound_station_enrolled_at_us == g1_us

    assert s_gen_id == s_gen.id

    # Simulate crash after roster remove (before sandbox.station_id cleared) followed by
    # same-group re-enrollment at a newer generation G2:
    assert {:ok, _} =
             SalixStore.Stations.remove_returning_enrolled_at(
               tenant_id,
               group_id,
               s_gen.id,
               g1_us
             )

    std_tok_resp =
      post(ctx, ctx.session, "/v1/comma/workspaces/#{ws.id}/stations/enrollments", %{
        "name" => "Re-enrolled Standard G2"
      })

    assert std_tok_resp.status == 200
    std_tok = std_tok_resp.body["token"]
    sig_std = sign(s_gen, Comma.Stations.Signature.enroll_message(@origin, std_tok, s_gen.id))

    resp_std =
      CommaWeb.TestSupport.RouterClient.request!(:post, "/v1/comma/stations/enroll",
        json: %{"token" => std_tok, "station" => s_gen.id, "signature" => sig_std},
        retry: false
      )

    assert resp_std.status == 200
    g2_conn_tok = resp_std.body["connector"]["token"]
    g2_hash = :crypto.hash(:sha256, g2_conn_tok) |> Base.encode16(case: :lower)
    assert {:ok, active_g2} = SalixStore.Stations.active_station(s_gen.id)
    assert DateTime.to_unix(active_g2.enrolled_at, :microsecond) > g1_us

    # P2-1: Standard enrollment ran unregister_managed_station atomically inside Roster.admit,
    # so sb_gen_id.station_id was ALREADY cleared and generation marker removed!
    assert is_nil(
             BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftSandbox, sb_gen_id).station_id
           )

    assert is_nil(
             BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftSandbox, sb_gen_id).bound_station_enrolled_at_us
           )

    # Now re-inject stale station_id + G1 marker (simulating pre-clear crash state) and run
    # delete_sandbox -> MUST match ONLY G1, leave G2 roster row and G2 credential 100% intact!
    from(s in BridgeForTeams.Schema.CmftSandbox, where: s.id == ^sb_gen_id)
    |> BridgeForTeams.Repo.update_all(
      set: [station_id: s_gen.id, bound_station_enrolled_at_us: g1_us]
    )

    assert {:ok, _} = BridgeForTeams.Cmft.delete_sandbox(sb_gen_id)

    assert BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftSandbox, sb_gen_id).state ==
             "deleted"

    assert {:ok, %{id: ^s_gen_id, enrolled_at: g2_ea}} =
             SalixStore.Stations.active_station(s_gen.id)

    assert g2_ea == active_g2.enrolled_at
    assert SalixEnv.ConnectorTokens.credential_active?(g2_hash) == true
    assert :ok = SalixEnv.ConnectorTokens.admit_registration(g2_hash)
  end

  defmodule R14CompensateFailThenRecoverL4ESClient do
    def configure do
      :persistent_term.put({__MODULE__, :phase}, :fail_compensate)
      :persistent_term.put({__MODULE__, :events}, [])
    end

    def set_phase(phase), do: :persistent_term.put({__MODULE__, :phase}, phase)
    def events, do: :persistent_term.get({__MODULE__, :events}, [])

    def clear do
      :persistent_term.erase({__MODULE__, :phase})
      :persistent_term.erase({__MODULE__, :events})
    end

    defp record(ev) do
      prev = :persistent_term.get({__MODULE__, :events}, [])
      :persistent_term.put({__MODULE__, :events}, prev ++ [ev])
    end

    def create_sandbox(group_id, sandbox_name, _opts) do
      record({:create, group_id, sandbox_name})

      sb =
        BridgeForTeams.Repo.get_by!(BridgeForTeams.Schema.CmftSandbox, sandbox_name: sandbox_name)

      {:ok, _} = BridgeForTeams.Cmft.delete_sandbox(sb.id)
      {:ok, %{"status" => "running"}}
    end

    def delete_sandbox(group_id, sandbox_name) do
      ev = :persistent_term.get({__MODULE__, :events}, [])
      n = Enum.count(ev, &(elem(&1, 0) == :delete)) + 1
      phase = :persistent_term.get({__MODULE__, :phase}, :ok)
      record({:delete, n, phase, group_id, sandbox_name})

      cond do
        n == 1 -> :ok
        n == 2 and phase == :fail_compensate -> {:error, :l4es_compensate_timeout}
        true -> :ok
      end
    end
  end

  test "Round 14: same-group direct takeover advances generation, compensating L4ES failure re-opens deleting, generation-fenced unregister/MCP, and remote CmftProfiles tombstone",
       ctx do
    import Ecto.Query

    ws = workspace!(ctx.user)
    tenant_id = ws.salix_tenant_id
    group_id = ws.salix_group_id
    now_dt = SystemsClock.timestamp(:utc_datetime_usec)
    cmft_org_id = SystemsRuntime.Proc.uuid()
    cmft_proj_id = SystemsRuntime.Proc.uuid()
    sb_takeover_id = SystemsRuntime.Proc.uuid()
    sb_new_cmft_id = SystemsRuntime.Proc.uuid()

    BridgeForTeams.Repo.insert_all("organizations", [
      %{
        id: Ecto.UUID.dump!(cmft_org_id),
        name: "R14 Arch Org",
        slug: "r14-arch-#{SystemsRuntime.Proc.unique_integer([:positive])}",
        status: "active",
        billing_account_id: "ba_r14_arch_#{SystemsRuntime.Proc.unique_integer([:positive])}",
        salix_tenant_id: tenant_id,
        created_at: now_dt,
        updated_at: now_dt
      }
    ])

    BridgeForTeams.Repo.insert_all("projects", [
      %{
        id: Ecto.UUID.dump!(cmft_proj_id),
        org_id: Ecto.UUID.dump!(cmft_org_id),
        name: "R14 Arch Project",
        slug: "r14-proj-#{SystemsRuntime.Proc.unique_integer([:positive])}",
        status: "active",
        execution_mode: "cmft",
        salix_group_id: group_id,
        created_at: now_dt,
        updated_at: now_dt
      }
    ])

    BridgeForTeams.Repo.insert_all("cmft_sandboxes", [
      %{
        id: Ecto.UUID.dump!(sb_takeover_id),
        org_id: Ecto.UUID.dump!(cmft_org_id),
        project_id: Ecto.UUID.dump!(cmft_proj_id),
        salix_tenant_id: tenant_id,
        salix_group_id: group_id,
        sandbox_name: "r14-takeover-1-#{SystemsRuntime.Proc.unique_integer([:positive])}",
        image: "monoid:latest",
        size: "standard",
        state: "running",
        desired_state: "running",
        created_at: now_dt,
        updated_at: now_dt
      },
      %{
        id: Ecto.UUID.dump!(sb_new_cmft_id),
        org_id: Ecto.UUID.dump!(cmft_org_id),
        project_id: Ecto.UUID.dump!(cmft_proj_id),
        salix_tenant_id: tenant_id,
        salix_group_id: group_id,
        sandbox_name: "r14-takeover-2-#{SystemsRuntime.Proc.unique_integer([:positive])}",
        image: "monoid:latest",
        size: "standard",
        state: "running",
        desired_state: "running",
        created_at: now_dt,
        updated_at: now_dt
      }
    ])

    prev_l4es = SystemsRuntime.get_env(:bridge_for_teams_core, :cmft_l4es_client)

    on_exit(fn ->
      R14CompensateFailThenRecoverL4ESClient.clear()

      if is_nil(prev_l4es),
        do: SystemsRuntime.delete_env(:bridge_for_teams_core, :cmft_l4es_client),
        else: SystemsRuntime.put_env(:bridge_for_teams_core, :cmft_l4es_client, prev_l4es)
    end)

    # ── P1-3 + P1-4: Direct same-group takeover WITHOUT removing s_direct first ──
    s_direct = keypair()
    tok_id_1 = SystemsRuntime.Proc.uuid()
    secret_1 = "r14-cmft-secret-1"

    BridgeForTeams.Repo.insert_all("cmft_enroll_tokens", [
      %{
        id: Ecto.UUID.dump!(tok_id_1),
        org_id: Ecto.UUID.dump!(cmft_org_id),
        project_id: Ecto.UUID.dump!(cmft_proj_id),
        sandbox_id: Ecto.UUID.dump!(sb_takeover_id),
        tenant_id: tenant_id,
        group_id: group_id,
        enroller_user_id: ctx.user["id"],
        name: "R14 CMFT 1",
        secret_hash: :crypto.hash(:sha256, secret_1),
        max_uses: 1,
        uses_count: 0,
        expires_at: DateTime.add(now_dt, 3600, :second),
        created_at: now_dt
      }
    ])

    cmft_tok_1 = "cmft.#{tenant_id}.#{group_id}.#{tok_id_1}.#{secret_1}"

    sig_1 =
      sign(s_direct, Comma.Stations.Signature.enroll_message(@origin, cmft_tok_1, s_direct.id))

    resp_1 =
      CommaWeb.TestSupport.RouterClient.request!(:post, "/v1/comma/stations/enroll",
        json: %{"token" => cmft_tok_1, "station" => s_direct.id, "signature" => sig_1},
        retry: false
      )

    assert resp_1.status == 200
    assert {:ok, active_g1} = SalixStore.Stations.active_station(s_direct.id)
    g1_us = DateTime.to_unix(active_g1.enrolled_at, :microsecond)

    # Direct same-group standard re-enrollment (NO prior remove!):
    std_tok_resp =
      post(ctx, ctx.session, "/v1/comma/workspaces/#{ws.id}/stations/enrollments", %{
        "name" => "R14 Direct Same-Group Standard"
      })

    assert std_tok_resp.status == 200
    std_tok = std_tok_resp.body["token"]

    sig_std =
      sign(s_direct, Comma.Stations.Signature.enroll_message(@origin, std_tok, s_direct.id))

    resp_std =
      CommaWeb.TestSupport.RouterClient.request!(:post, "/v1/comma/stations/enroll",
        json: %{"token" => std_tok, "station" => s_direct.id, "signature" => sig_std},
        retry: false
      )

    assert resp_std.status == 200
    assert {:ok, active_g2} = SalixStore.Stations.active_station(s_direct.id)
    g2_us = DateTime.to_unix(active_g2.enrolled_at, :microsecond)
    # P1-3 invariant: monotonic enrolled_at advanced even on same-group direct takeover!
    assert g2_us > g1_us

    # Simulate stale BFT binding surviving (e.g. split-brain during BFT outage):
    # P1-4 defense-in-depth: MCP context & managed_mcp_servers_frame MUST reject G1 vs G2!
    from(s in BridgeForTeams.Schema.CmftSandbox, where: s.id == ^sb_takeover_id)
    |> BridgeForTeams.Repo.update_all(
      set: [station_id: s_direct.id, bound_station_enrolled_at_us: g1_us]
    )

    assert :not_managed = BridgeForTeams.Cmft.managed_mcp_servers_frame(s_direct.id)

    # P1-3 (Round 15): Managed model profiles frame AND status writeback MUST ALSO
    # verify bound_station_enrolled_at_us and reject stale-generation takeover!
    assert :not_managed =
             BridgeForTeams.Cmft.Subscriptions.managed_profiles_frame(s_direct.id)

    before_rev =
      BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftSandbox, sb_takeover_id).applied_profile_revision

    assert {:error, :station_generation_mismatch} =
             BridgeForTeams.Cmft.Subscriptions.record_managed_profiles_status(s_direct.id, %{
               "revision" => 999,
               "error" => "spoofed_by_takeover",
               "profiles" => []
             })

    assert BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftSandbox, sb_takeover_id).applied_profile_revision ==
             before_rev

    assert {:error, :station_generation_mismatch} =
             BridgeForTeams.Cmft.station_mcp_context(s_direct.id)

    # P1-3: Deleting old sb_takeover_id (bound to G1) MUST leave active_g2 untouched!
    SystemsRuntime.put_env(:bridge_for_teams_core, :cmft_l4es_client, R13OkL4ESClient)
    assert {:ok, _} = BridgeForTeams.Cmft.delete_sandbox(sb_takeover_id)
    assert {:ok, %{enrolled_at: ea_after}} = SalixStore.Stations.active_station(s_direct.id)
    assert DateTime.to_unix(ea_after, :microsecond) == g2_us

    # ── P2-1: Late unregister_managed_station(s_direct.id, g1_us) preserves newer CMFT G3! ──
    tok_id_3 = SystemsRuntime.Proc.uuid()
    secret_3 = "r14-cmft-secret-3"

    BridgeForTeams.Repo.insert_all("cmft_enroll_tokens", [
      %{
        id: Ecto.UUID.dump!(tok_id_3),
        org_id: Ecto.UUID.dump!(cmft_org_id),
        project_id: Ecto.UUID.dump!(cmft_proj_id),
        sandbox_id: Ecto.UUID.dump!(sb_new_cmft_id),
        tenant_id: tenant_id,
        group_id: group_id,
        enroller_user_id: ctx.user["id"],
        name: "R14 CMFT 3",
        secret_hash: :crypto.hash(:sha256, secret_3),
        max_uses: 1,
        uses_count: 0,
        expires_at: DateTime.add(now_dt, 3600, :second),
        created_at: now_dt
      }
    ])

    cmft_tok_3 = "cmft.#{tenant_id}.#{group_id}.#{tok_id_3}.#{secret_3}"

    sig_3 =
      sign(s_direct, Comma.Stations.Signature.enroll_message(@origin, cmft_tok_3, s_direct.id))

    resp_3 =
      CommaWeb.TestSupport.RouterClient.request!(:post, "/v1/comma/stations/enroll",
        json: %{"token" => cmft_tok_3, "station" => s_direct.id, "signature" => sig_3},
        retry: false
      )

    assert resp_3.status == 200
    assert {:ok, active_g3} = SalixStore.Stations.active_station(s_direct.id)
    g3_us = DateTime.to_unix(active_g3.enrolled_at, :microsecond)
    assert g3_us > g2_us

    # Late admin remove from G1/G2 calls unregister_managed_station(s_direct.id, g2_us):
    assert :ok = BridgeForTeams.Cmft.unregister_managed_station(s_direct.id, g2_us)
    # Newer G3 binding and generation marker MUST remain 100% intact!
    assert BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftSandbox, sb_new_cmft_id).station_id ==
             s_direct.id

    assert BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftSandbox, sb_new_cmft_id).bound_station_enrolled_at_us ==
             g3_us

    # ── P1-5: Failed compensating L4ES delete re-opens "deleted" -> "deleting" for retry! ──
    R14CompensateFailThenRecoverL4ESClient.configure()

    SystemsRuntime.put_env(
      :bridge_for_teams_core,
      :cmft_l4es_client,
      R14CompensateFailThenRecoverL4ESClient
    )

    assert {:error, :not_found} =
             BridgeForTeams.Cmft.create_sandbox(cmft_proj_id, %{"image" => "monoid:latest"})

    events = R14CompensateFailThenRecoverL4ESClient.events()

    assert [
             {:create, _, sb_comp_name},
             {:delete, 1, _, _, sb_comp_name},
             {:delete, 2, :fail_compensate, _, sb_comp_name}
           ] =
             events

    comp_sb =
      BridgeForTeams.Repo.get_by!(BridgeForTeams.Schema.CmftSandbox, sandbox_name: sb_comp_name)

    # Row was re-opened to "deleting" with error recorded (NOT stuck in "deleted" with an orphan!)
    assert comp_sb.state == "deleting"
    assert comp_sb.last_error =~ "compensating_l4es_delete_failed"

    # Now L4ES recovers -> retry delete_sandbox MUST actually invoke L4ES.delete_sandbox (#3)
    # and transition cleanly to "deleted"!
    R14CompensateFailThenRecoverL4ESClient.set_phase(:recovered)
    assert {:ok, _} = BridgeForTeams.Cmft.delete_sandbox(comp_sb.id)

    assert BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftSandbox, comp_sb.id).state ==
             "deleted"

    assert length(R14CompensateFailThenRecoverL4ESClient.events()) == 4

    # ── P2-3: Remote SalixAgent.CmftProfiles tombstone blocks late timed-out assign/add! ──
    assert {:ok, pool} =
             BridgeForTeams.Cmft.Subscriptions.create_pool(%{
               "tenant_id" => tenant_id,
               "provider" => "anthropic",
               "name" => "R14 Tombstone Pool"
             })

    assert {:ok, acct} =
             BridgeForTeams.Cmft.Subscriptions.add_account(pool["id"], %{
               "provider" => "anthropic",
               "credential" => "api_key",
               "api_key" => "sk-ant-r14-tombstone",
               "label" => "R14 Acct"
             })

    tombstone_sb_id = SystemsRuntime.Proc.uuid()
    assert :ok = SalixAgent.CmftProfiles.unassign_sandbox_accounts(tombstone_sb_id)

    # Simulate late remote RPC calls arriving directly on SalixAgent.CmftProfiles AFTER delete scan!
    assert {:error, :sandbox_not_found} =
             SalixAgent.CmftProfiles.assign_account(acct["id"], tombstone_sb_id)

    assert {:error, :sandbox_not_found} =
             SalixAgent.CmftProfiles.add_account(pool["id"], %{
               "sandbox_id" => tombstone_sb_id,
               "provider" => "anthropic",
               "credential" => "api_key",
               "api_key" => "sk-ant-r14-tombstone-late",
               "label" => "Late Add"
             })

    # Missing-marker acceptance: insert a second CMFT sandbox pointing at the
    # active station with NO durable bound_station_generation marker (simulating
    # a pre-upgrade/unmarked binding), and verify delete_sandbox fails safe and
    # does NOT read the live roster to delete the active station.
    {:ok, active_before_unmarked} = SalixStore.Stations.active_station(s_direct.id)
    prev_sbx = BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftSandbox, sb_takeover_id)
    unmarked_id = SystemsRuntime.Proc.uuid()
    unmarked_now = SystemsClock.timestamp(:utc_datetime_usec)

    unmarked_attrs =
      prev_sbx
      |> Map.from_struct()
      |> Map.drop([:__meta__])
      |> Map.merge(%{
        id: unmarked_id,
        sandbox_name: "r14-unmarked-sbx-#{SystemsRuntime.Proc.unique_integer([:positive])}",
        desired_state: "running",
        state: "running",
        station_id: s_direct.id,
        created_at: unmarked_now,
        updated_at: unmarked_now
      })

    from(s in BridgeForTeams.Schema.CmftSandbox, where: s.station_id == ^s_direct.id)
    |> BridgeForTeams.Repo.update_all(set: [station_id: nil])

    BridgeForTeams.Repo.insert!(
      struct!(
        BridgeForTeams.Schema.CmftSandbox,
        Map.put(unmarked_attrs, :bound_station_enrolled_at_us, nil)
      )
    )

    # P1-4 (Round 15): Pre-upgrade unmarked row with live station_id MUST fail closed on
    # delete_sandbox (never mark deleted while leaving active roster/credentials AND never
    # blindly delete a potentially taken-over station!).
    assert {:error, {:roster_remove_failed, :bound_generation_missing}} =
             BridgeForTeams.Cmft.delete_sandbox(unmarked_id)

    unmarked_after_fail = BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftSandbox, unmarked_id)
    assert unmarked_after_fail.state == "deleting"
    assert unmarked_after_fail.station_id == s_direct.id
    assert {:ok, still_active} = SalixStore.Stations.active_station(s_direct.id)
    assert still_active.enrolled_at == active_before_unmarked.enrolled_at

    # P2-2 (Round 15): Delayed unregister with an older generation MUST NOT clear an unmarked row!
    assert :ok =
             BridgeForTeams.Cmft.unregister_managed_station(
               s_direct.id,
               DateTime.to_unix(active_before_unmarked.enrolled_at, :microsecond) - 10_000
             )

    assert BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftSandbox, unmarked_id).station_id ==
             s_direct.id

    # P1-1 (Round 16): Upgrade backfill MUST NOT auto-stamp bound_station_enrolled_at_us
    # onto an unverified same-group binding (a pre-upgrade same-group ordinary re-enroll
    # could own that station). It remains pending claim, and delete_sandbox still refuses!
    assert {:ok, _backfilled} = BridgeForTeams.Cmft.backfill_bound_station_generations()

    assert BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftSandbox, unmarked_id).bound_station_enrolled_at_us ==
             nil

    assert BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftSandbox, unmarked_id).station_id ==
             s_direct.id

    assert {:error, {:roster_remove_failed, :bound_generation_missing}} =
             BridgeForTeams.Cmft.delete_sandbox(unmarked_id)

    assert {:ok, _still_alive} = SalixStore.Stations.active_station(s_direct.id)

    # Wrong generation evidence is rejected; exact independent evidence allows explicit claim
    # and subsequent clean deletion + roster removal!
    expected_backfilled_us = DateTime.to_unix(active_before_unmarked.enrolled_at, :microsecond)

    assert {:error, :station_generation_mismatch} =
             BridgeForTeams.Cmft.claim_legacy_station_binding(
               unmarked_id,
               s_direct.id,
               expected_backfilled_us - 1
             )

    assert :ok =
             BridgeForTeams.Cmft.claim_legacy_station_binding(
               unmarked_id,
               s_direct.id,
               expected_backfilled_us
             )

    assert BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftSandbox, unmarked_id).bound_station_enrolled_at_us ==
             expected_backfilled_us

    assert {:ok, _} = BridgeForTeams.Cmft.delete_sandbox(unmarked_id)

    assert BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftSandbox, unmarked_id).state ==
             "deleted"

    assert {:error, :station_removed} = SalixStore.Stations.active_station(s_direct.id)
  end

  defmodule R15LegacyBftModule do
    # Emulates an older BFT release node during rolling upgrade: exports legacy /2
    # registration but does NOT export register_managed_station_with_rollback/3.
    def register_managed_station(_sandbox_id, _station_id), do: :ok
    def consume_enroll_token(_tid, _gid, _id, _sec), do: {:error, :must_not_consume}
  end

  defmodule R15InterleavingL4ESClient do
    def configure(sandbox_id) do
      :persistent_term.put({__MODULE__, :target_id}, sandbox_id)
      :persistent_term.put({__MODULE__, :delete_calls}, 0)
    end

    def delete_calls, do: :persistent_term.get({__MODULE__, :delete_calls}, 0)

    def create_sandbox(_group_id, _name, _opts), do: {:ok, %{"status" => "running"}}
    def get_sandbox(_group_id, _name), do: {:ok, %{"status" => "running"}}
    def stop_sandbox(_group_id, _name), do: :ok
    def start_sandbox(_group_id, _name), do: :ok

    def delete_sandbox(_group_id, _name) do
      n = :persistent_term.get({__MODULE__, :delete_calls}, 0) + 1
      :persistent_term.put({__MODULE__, :delete_calls}, n)

      if n == 1 do
        # Simulate an in-flight create_sandbox's compensating L4ES delete failing
        # AFTER this earlier delete_sandbox got :ok from L4ES, BEFORE finalize commits!
        sbx_id = :persistent_term.get({__MODULE__, :target_id})
        now = SystemsClock.timestamp(:utc_datetime_usec)

        import Ecto.Query, only: [from: 2]

        from(s in BridgeForTeams.Schema.CmftSandbox, where: s.id == ^sbx_id)
        |> BridgeForTeams.Repo.update_all(
          inc: [delete_attempt_seq: 1],
          set: [
            state: "deleting",
            desired_state: "deleted",
            last_error: "compensating_l4es_delete_failed: simulated_late_create_race",
            last_synced_at: now,
            updated_at: now
          ]
        )
      end

      :ok
    end
  end

  test "Round 15: P1-2 BFT subsystem fail-closed, P1-5 delete_attempt_seq race, P2-2 socket generation check, P2-3 rolling-upgrade token preservation, P2-4 uppercase UUID canonicalization",
       ctx do
    import Ecto.Query, only: [from: 2]

    orig_subsystems = SystemsRuntime.get_env(:comma, :enabled_subsystems, nil)
    orig_bft_repo = SystemsRuntime.get_env(:comma_core, :cmft_control_bft_repo, nil)
    orig_bft_target = SystemsRuntime.get_env(:comma_core, :cmft_control_target_mod, nil)
    orig_l4es = SystemsRuntime.get_env(:bridge_for_teams_core, :cmft_l4es_client, nil)

    on_exit(fn ->
      if is_nil(orig_subsystems),
        do: SystemsRuntime.delete_env(:comma, :enabled_subsystems),
        else: SystemsRuntime.put_env(:comma, :enabled_subsystems, orig_subsystems)

      if is_nil(orig_bft_repo),
        do: SystemsRuntime.delete_env(:comma_core, :cmft_control_bft_repo),
        else: SystemsRuntime.put_env(:comma_core, :cmft_control_bft_repo, orig_bft_repo)

      if is_nil(orig_bft_target),
        do: SystemsRuntime.delete_env(:comma_core, :cmft_control_target_mod),
        else: SystemsRuntime.put_env(:comma_core, :cmft_control_target_mod, orig_bft_target)

      if is_nil(orig_l4es),
        do: SystemsRuntime.delete_env(:bridge_for_teams_core, :cmft_l4es_client),
        else: SystemsRuntime.put_env(:bridge_for_teams_core, :cmft_l4es_client, orig_l4es)
    end)

    ws = ctx.workspace
    tenant_id = ws.salix_tenant_id
    group_id = ws.salix_group_id

    # Seed BFT org + project for this group
    org_id =
      :crypto.hash(:sha256, "r15-org-#{SystemsRuntime.Proc.unique_integer([:positive])}")
      |> binary_part(0, 16)
      |> Ecto.UUID.load!()

    proj_id =
      :crypto.hash(:sha256, "r15-proj-#{SystemsRuntime.Proc.unique_integer([:positive])}")
      |> binary_part(0, 16)
      |> Ecto.UUID.load!()

    now = SystemsClock.timestamp(:utc_datetime_usec)

    BridgeForTeams.Repo.insert!(%BridgeForTeams.Schema.Organization{
      id: org_id,
      name: "R15 Org",
      slug: "r15-org-#{SystemsRuntime.Proc.unique_integer([:positive])}",
      billing_account_id: "ba_r15_#{SystemsRuntime.Proc.unique_integer([:positive])}",
      salix_tenant_id: tenant_id
    })

    BridgeForTeams.Repo.insert_all("projects", [
      %{
        id: Ecto.UUID.dump!(proj_id),
        org_id: Ecto.UUID.dump!(org_id),
        name: "R15 Project",
        slug: "r15-proj-#{SystemsRuntime.Proc.unique_integer([:positive])}",
        salix_group_id: group_id,
        created_at: now,
        updated_at: now
      }
    ])

    # ── P1-2: Standard enroll fails closed when BFT is unreachable in BOTH monolithic
    #    (Comma.known_subsystems() containing :bridge_for_teams) AND split deployments ──
    orig_r15_deployed = SystemsRuntime.get_env(:comma, :deployed_subsystems, nil)

    on_exit(fn ->
      if is_nil(orig_r15_deployed),
        do: SystemsRuntime.delete_env(:comma, :deployed_subsystems),
        else: SystemsRuntime.put_env(:comma, :deployed_subsystems, orig_r15_deployed)
    end)

    for subsystems <- [Comma.known_subsystems(), [:salix, :comma_product]] do
      assert :bridge_for_teams in Comma.known_subsystems()
      SystemsRuntime.put_env(:comma, :enabled_subsystems, subsystems)
      SystemsRuntime.put_env(:comma, :deployed_subsystems, Comma.known_subsystems())
      SystemsRuntime.put_env(:comma_core, :cmft_control_bft_repo, :r15_absent_bft_repo)

      tok_resp =
        post(ctx, ctx.session, "/v1/comma/workspaces/#{ws.id}/stations/enrollments", %{
          "name" => "P1-2 Fail Closed"
        })

      assert tok_resp.status == 200
      s_p12 = keypair()

      sig_p12 =
        sign(
          s_p12,
          Comma.Stations.Signature.enroll_message(@origin, tok_resp.body["token"], s_p12.id)
        )

      resp_p12 =
        CommaWeb.TestSupport.RouterClient.request!(:post, "/v1/comma/stations/enroll",
          json: %{
            "token" => tok_resp.body["token"],
            "station" => s_p12.id,
            "signature" => sig_p12
          },
          retry: false
        )

      assert resp_p12.status in [500, 502, 503]
      assert {:error, _} = SalixStore.Stations.active_station(s_p12.id)
    end

    # Restore BFT repo liveness and point target_mod to legacy BFT (missing /3)
    if is_nil(orig_bft_repo),
      do: SystemsRuntime.delete_env(:comma_core, :cmft_control_bft_repo),
      else: SystemsRuntime.put_env(:comma_core, :cmft_control_bft_repo, orig_bft_repo)

    SystemsRuntime.put_env(:comma_core, :cmft_control_target_mod, R15LegacyBftModule)
    assert Comma.Ports.CmftControl.snapshot_registration_supported?() == false

    # ── P2-3: Rolling-upgrade capability check rejects CMFT enroll BEFORE consuming single-use token ──
    sb_p23_id =
      :crypto.hash(:sha256, "r15-sb-p23-#{SystemsRuntime.Proc.unique_integer([:positive])}")
      |> binary_part(0, 16)
      |> Ecto.UUID.load!()

    tok_p23_id =
      :crypto.hash(:sha256, "r15-tok-p23-#{SystemsRuntime.Proc.unique_integer([:positive])}")
      |> binary_part(0, 16)
      |> Ecto.UUID.load!()

    tok_p23_secret =
      "r15_secret_" <> Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))

    tok_p23_hash = :crypto.hash(:sha256, tok_p23_secret)

    BridgeForTeams.Repo.insert!(%BridgeForTeams.Schema.CmftSandbox{
      id: sb_p23_id,
      org_id: org_id,
      project_id: proj_id,
      salix_tenant_id: tenant_id,
      salix_group_id: group_id,
      sandbox_name: "r15-p23-#{SystemsRuntime.Proc.unique_integer([:positive])}",
      image: "cmft/default:latest",
      size: "standard",
      state: "provisioning",
      desired_state: "running",
      created_at: now,
      updated_at: now
    })

    BridgeForTeams.Repo.insert!(%BridgeForTeams.Schema.CmftEnrollToken{
      id: tok_p23_id,
      sandbox_id: sb_p23_id,
      org_id: org_id,
      project_id: proj_id,
      tenant_id: tenant_id,
      group_id: group_id,
      enroller_user_id: "usr_r15_enroller",
      name: "r15-p23",
      secret_hash: tok_p23_hash,
      max_uses: 1,
      uses_count: 0,
      expires_at: DateTime.add(now, 3600, :second),
      created_at: now
    })

    cmft_tok_p23 = "cmft.#{tenant_id}.#{group_id}.#{tok_p23_id}.#{tok_p23_secret}"
    s_p23 = keypair()

    sig_p23 =
      sign(s_p23, Comma.Stations.Signature.enroll_message(@origin, cmft_tok_p23, s_p23.id))

    resp_p23 =
      CommaWeb.TestSupport.RouterClient.request!(:post, "/v1/comma/stations/enroll",
        json: %{"token" => cmft_tok_p23, "station" => s_p23.id, "signature" => sig_p23},
        retry: false
      )

    assert resp_p23.status in [500, 502, 503]
    # Single-use CMFT token MUST NOT have been consumed!
    assert BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftEnrollToken, tok_p23_id).uses_count ==
             0

    # Restore real CmftControl target for remaining assertions
    if is_nil(orig_bft_target),
      do: SystemsRuntime.delete_env(:comma_core, :cmft_control_target_mod),
      else: SystemsRuntime.put_env(:comma_core, :cmft_control_target_mod, orig_bft_target)

    # ── P2-2: StationSocket ignores stale delayed {:comma_station, :removed} for re-enrolled generation ──
    tok_s22 =
      post(ctx, ctx.session, "/v1/comma/workspaces/#{ws.id}/stations/enrollments", %{
        "name" => "P2-2 Socket Gen"
      })

    assert tok_s22.status == 200
    s_p22 = keypair()

    sig_p22 =
      sign(
        s_p22,
        Comma.Stations.Signature.enroll_message(@origin, tok_s22.body["token"], s_p22.id)
      )

    assert CommaWeb.TestSupport.RouterClient.request!(:post, "/v1/comma/stations/enroll",
             json: %{
               "token" => tok_s22.body["token"],
               "station" => s_p22.id,
               "signature" => sig_p22
             },
             retry: false
           ).status == 200

    assert {:ok, active_p22} = SalixStore.Stations.active_station(s_p22.id)
    active_p22_us = DateTime.to_unix(active_p22.enrolled_at, :microsecond)

    # Socket connected on the CURRENT active generation MUST survive a delayed :removed broadcast
    live_sock_state = %{station_id: s_p22.id, enrolled_at_us: active_p22_us}

    assert {:ok, ^live_sock_state} =
             CommaWeb.StationSocket.handle_info({:comma_station, :removed}, live_sock_state)

    # Socket connected on a STALE older generation MUST close 4004
    stale_sock_state = %{station_id: s_p22.id, enrolled_at_us: active_p22_us - 5_000}

    assert {:stop, :normal, {4000, "replaced"}, ^stale_sock_state} =
             CommaWeb.StationSocket.handle_info({:comma_station, :removed}, stale_sock_state)

    # ── P1-5: Earlier delete_sandbox finalization MUST NOT overwrite a later compensating L4ES failure ──
    sb_p15_id =
      :crypto.hash(:sha256, "r15-sb-p15-#{SystemsRuntime.Proc.unique_integer([:positive])}")
      |> binary_part(0, 16)
      |> Ecto.UUID.load!()

    BridgeForTeams.Repo.insert!(%BridgeForTeams.Schema.CmftSandbox{
      id: sb_p15_id,
      org_id: org_id,
      project_id: proj_id,
      salix_tenant_id: tenant_id,
      salix_group_id: group_id,
      sandbox_name: "r15-p15-#{SystemsRuntime.Proc.unique_integer([:positive])}",
      image: "cmft/default:latest",
      size: "standard",
      state: "running",
      desired_state: "running",
      created_at: now,
      updated_at: now
    })

    R15InterleavingL4ESClient.configure(sb_p15_id)
    SystemsRuntime.put_env(:bridge_for_teams_core, :cmft_l4es_client, R15InterleavingL4ESClient)

    assert {:error, {:l4es_error, :compensating_delete_pending}} =
             BridgeForTeams.Cmft.delete_sandbox(sb_p15_id)

    sb_p15_mid = BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftSandbox, sb_p15_id)
    assert sb_p15_mid.state == "deleting"
    assert sb_p15_mid.last_error =~ "compensating_l4es_delete_failed"
    assert R15InterleavingL4ESClient.delete_calls() == 1

    # Retrying delete_sandbox runs L4ES delete a second time and finalizes cleanly!
    assert {:ok, _} = BridgeForTeams.Cmft.delete_sandbox(sb_p15_id)
    assert R15InterleavingL4ESClient.delete_calls() == 2
    sb_p15_done = BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftSandbox, sb_p15_id)
    assert sb_p15_done.state == "deleted"
    assert is_nil(sb_p15_done.last_error)

    # ── P2-4: Uppercase UUID is canonicalized across BFT + SalixAgent (incl. pre-existing uppercase rows) ──
    sb_p24_id =
      :crypto.hash(:sha256, "r15-sb-p24-#{SystemsRuntime.Proc.unique_integer([:positive])}")
      |> binary_part(0, 16)
      |> Ecto.UUID.load!()

    sb_p24_upper = String.upcase(sb_p24_id)

    BridgeForTeams.Repo.insert!(%BridgeForTeams.Schema.CmftSandbox{
      id: sb_p24_id,
      org_id: org_id,
      project_id: proj_id,
      salix_tenant_id: tenant_id,
      salix_group_id: group_id,
      sandbox_name: "r15-p24-#{SystemsRuntime.Proc.unique_integer([:positive])}",
      image: "cmft/default:latest",
      size: "standard",
      state: "running",
      desired_state: "running",
      created_at: now,
      updated_at: now
    })

    {:ok, pool} =
      BridgeForTeams.Cmft.Subscriptions.create_pool(%{
        "name" => "R15 Upper UUID Pool #{SystemsRuntime.Proc.unique_integer([:positive])}",
        "provider" => "anthropic"
      })

    {:ok, acct} =
      BridgeForTeams.Cmft.Subscriptions.add_account(pool["id"], %{
        "credential" => "api_key",
        "api_key" => "sk-ant-r15-test-key",
        "label" => "R15 Upper UUID",
        "sandbox_id" => sb_p24_upper
      })

    assert acct["sandbox_id"] == sb_p24_id

    # Also test a legacy pre-existing uppercase cmft_sandbox_id stored directly in SubscriptionStore!
    assert %{num_rows: 1} =
             SalixStore.Repo.query!(
               """
               UPDATE subscription_accounts
               SET value = jsonb_set(value, '{cmft_sandbox_id}', to_jsonb($1::text))
               WHERE id = $2
               """,
               [sb_p24_upper, acct["id"]]
             )

    assert %{^sb_p24_id => 1} =
             SalixAgent.CmftProfiles.enabled_account_counts_by_sandbox([sb_p24_id])

    # Deleting the sandbox MUST unassign even the pre-existing uppercase-tagged account
    # AND block subsequent uppercase assign_account with :sandbox_deleted!
    assert {:ok, _} = BridgeForTeams.Cmft.delete_sandbox(sb_p24_id)
    assert {:ok, nil} = SalixAgent.CmftProfiles.get_account_sandbox_id(acct["id"])

    assert {:error, :sandbox_not_found} =
             SalixAgent.CmftProfiles.assign_account(acct["id"], sb_p24_upper)
  end

  test "Round 16: P1-1 same-group takeover protection & nil-gen fail-closed, P1-2 deactivated project preservation, P1-3 re-enroll failure preserves active S3 connector, P2-2 cold remote probe, P2-3 add_account uppercase UUID",
       ctx do
    import Ecto.Query, only: [from: 2]

    orig_bft_repo = SystemsRuntime.get_env(:comma_core, :cmft_control_bft_repo, nil)
    orig_l4es = SystemsRuntime.get_env(:bridge_for_teams_core, :cmft_l4es_client, nil)

    on_exit(fn ->
      if is_nil(orig_bft_repo),
        do: SystemsRuntime.delete_env(:comma_core, :cmft_control_bft_repo),
        else: SystemsRuntime.put_env(:comma_core, :cmft_control_bft_repo, orig_bft_repo)

      if is_nil(orig_l4es),
        do: SystemsRuntime.delete_env(:bridge_for_teams_core, :cmft_l4es_client),
        else: SystemsRuntime.put_env(:bridge_for_teams_core, :cmft_l4es_client, orig_l4es)
    end)

    ws = ctx.workspace
    tenant_id = ws.salix_tenant_id
    group_id = ws.salix_group_id
    now = SystemsClock.timestamp(:utc_datetime_usec)

    {org_id, proj_id} =
      cmft_org_project!(tenant_id, group_id, now,
        org: {"r16-org", "R16 Org", "ba_r16"},
        project: {"r16-proj", "R16 Project"}
      )

    # ── P1-1: Pre-upgrade same-group takeover station MUST NOT receive managed
    #    profiles/MCP or be deleted by stale unmarked CmftSandbox ──
    tok_sg =
      post(ctx, ctx.session, "/v1/comma/workspaces/#{ws.id}/stations/enrollments", %{
        "name" => "R16 Same-Group Takeover"
      })

    assert tok_sg.status == 200
    s_takeover = keypair()

    sig_sg =
      sign(
        s_takeover,
        Comma.Stations.Signature.enroll_message(@origin, tok_sg.body["token"], s_takeover.id)
      )

    enroll_sg =
      CommaWeb.TestSupport.RouterClient.request!(:post, "/v1/comma/stations/enroll",
        json: %{
          "token" => tok_sg.body["token"],
          "station" => s_takeover.id,
          "signature" => sig_sg
        },
        retry: false
      )

    assert enroll_sg.status == 200
    assert {:ok, active_sg} = SalixStore.Stations.active_station(s_takeover.id)

    stale_sb_id =
      :crypto.hash(:sha256, "r16-stale-sb-#{SystemsRuntime.Proc.unique_integer([:positive])}")
      |> binary_part(0, 16)
      |> Ecto.UUID.load!()

    BridgeForTeams.Repo.insert!(%BridgeForTeams.Schema.CmftSandbox{
      id: stale_sb_id,
      org_id: org_id,
      project_id: proj_id,
      salix_tenant_id: tenant_id,
      salix_group_id: group_id,
      sandbox_name: "r16-stale-#{SystemsRuntime.Proc.unique_integer([:positive])}",
      image: "cmft/default:latest",
      size: "standard",
      state: "running",
      desired_state: "running",
      station_id: s_takeover.id,
      bound_station_enrolled_at_us: nil,
      created_at: now,
      updated_at: now
    })

    # Managed profiles & MCP MUST fail closed while bound_station_enrolled_at_us is nil
    assert :not_managed = BridgeForTeams.Cmft.managed_profiles_frame(s_takeover.id)

    assert {:error, :bound_generation_missing} =
             BridgeForTeams.Cmft.Subscriptions.record_managed_profiles_status(s_takeover.id, %{
               "applied_revision" => 1,
               "profiles" => []
             })

    assert :not_managed =
             BridgeForTeams.Cmft.managed_mcp_servers_frame(
               s_takeover.id,
               "https://api.comma.test"
             )

    assert {:error, :bound_generation_missing} =
             BridgeForTeams.Cmft.station_mcp_context(s_takeover.id)

    # Backfill leaves same-group legacy binding pending claim (never auto-stamps)
    assert {:ok, %{pending_claim: pc}} =
             BridgeForTeams.Cmft.backfill_bound_station_generations_page(nil)

    assert pc >= 1

    assert BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftSandbox, stale_sb_id).bound_station_enrolled_at_us ==
             nil

    # Releasing the unowned legacy binding detaches the old sandbox and lets delete_sandbox
    # finish cleanly WITHOUT touching or revoking the same-group takeover station!
    SystemsRuntime.put_env(:bridge_for_teams_core, :cmft_l4es_client, R15InterleavingL4ESClient)
    R15InterleavingL4ESClient.configure(stale_sb_id)
    # Use a second dummy delete_calls value so n != 1 (clean :ok from L4ES)
    :persistent_term.put({R15InterleavingL4ESClient, :delete_calls}, 10)

    assert :ok = BridgeForTeams.Cmft.release_legacy_station_binding(stale_sb_id, s_takeover.id)
    assert {:ok, _} = BridgeForTeams.Cmft.delete_sandbox(stale_sb_id)

    assert BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftSandbox, stale_sb_id).state ==
             "deleted"

    assert {:ok, ^active_sg} = SalixStore.Stations.active_station(s_takeover.id)

    # ── P1-2: Temporarily deactivated project MUST keep legacy station_id through backfill ──
    deact_tenant_id = SalixStore.Ids.new_tenant_id()
    deact_group_id = SalixStore.Ids.new_group_id(deact_tenant_id)

    {:ok, _} =
      Salix.Control.Tenants.create_preallocated(
        %{"name" => "R16 Deact Tenant", "product" => "cft"},
        deact_tenant_id
      )

    {:ok, _} =
      Salix.Control.Groups.create_preallocated(
        %{"name" => "R16 Deact Group"},
        deact_tenant_id,
        deact_group_id
      )

    {deact_org_id, deact_proj_id} =
      cmft_org_project!(deact_tenant_id, deact_group_id, now,
        org: {"r16-dorg", "R16 Deact Org", "ba_r16d"},
        project: {"r16-dproj", "R16 Deact Project"}
      )

    s_deact = keypair()

    {:ok, deact_row, _} =
      SalixStore.Stations.admit(deact_tenant_id, deact_group_id, s_deact.id, %{
        name: "Deact Station"
      })

    deact_sb_id =
      :crypto.hash(:sha256, "r16-dsb-#{SystemsRuntime.Proc.unique_integer([:positive])}")
      |> binary_part(0, 16)
      |> Ecto.UUID.load!()

    BridgeForTeams.Repo.insert!(%BridgeForTeams.Schema.CmftSandbox{
      id: deact_sb_id,
      org_id: deact_org_id,
      project_id: deact_proj_id,
      salix_tenant_id: deact_tenant_id,
      salix_group_id: deact_group_id,
      sandbox_name: "r16-deact-#{SystemsRuntime.Proc.unique_integer([:positive])}",
      image: "cmft/default:latest",
      size: "standard",
      state: "running",
      desired_state: "running",
      station_id: s_deact.id,
      bound_station_enrolled_at_us: nil,
      created_at: now,
      updated_at: now
    })

    # Temporarily suspend the project: active_station/1 reports :station_removed!
    from(p in "projects", where: p.id == ^Ecto.UUID.dump!(deact_proj_id))
    |> BridgeForTeams.Repo.update_all(set: [status: "suspended"])

    assert {:error, :station_removed} = SalixStore.Stations.active_station(s_deact.id)
    assert {:ok, %{removed_at: nil}} = SalixStore.Stations.get_roster_row(s_deact.id)

    # Backfill while suspended MUST preserve station_id!
    assert {:ok, _} = BridgeForTeams.Cmft.backfill_bound_station_generations()

    assert BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftSandbox, deact_sb_id).station_id ==
             s_deact.id

    # Reactivate the project: original binding is STILL intact and claimable!
    from(p in "projects", where: p.id == ^Ecto.UUID.dump!(deact_proj_id))
    |> BridgeForTeams.Repo.update_all(set: [status: "active"])

    assert {:ok, %{id: deact_sid}} = SalixStore.Stations.active_station(s_deact.id)
    assert deact_sid == s_deact.id

    assert :ok =
             BridgeForTeams.Cmft.claim_legacy_station_binding(
               deact_sb_id,
               s_deact.id,
               DateTime.to_unix(deact_row.enrolled_at, :microsecond)
             )

    # ── P1-3: Ordinary re-enroll fails when BFT is unreachable -> original Connector
    #    MUST still pass SalixEnv.Registry.connect/3 with its original token! ──
    tok_p13_1 =
      post(ctx, ctx.session, "/v1/comma/workspaces/#{ws.id}/stations/enrollments", %{
        "name" => "R16 P1-3 Re-enroll"
      })

    assert tok_p13_1.status == 200
    s_p13 = keypair()

    sig_p13_1 =
      sign(
        s_p13,
        Comma.Stations.Signature.enroll_message(@origin, tok_p13_1.body["token"], s_p13.id)
      )

    resp_p13_1 =
      CommaWeb.TestSupport.RouterClient.request!(:post, "/v1/comma/stations/enroll",
        json: %{
          "token" => tok_p13_1.body["token"],
          "station" => s_p13.id,
          "signature" => sig_p13_1
        },
        retry: false
      )

    assert resp_p13_1.status == 200
    orig_conn_token = resp_p13_1.body["connector"]["token"]

    assert {:ok, _tid, orig_token_rec} =
             SalixEnv.ConnectorTokens.validate_connector_token(orig_conn_token)

    assert {:ok, _run1, _dev1} =
             SalixEnv.Registry.connect(
               to_string(node()),
               %{
                 "tenant_id" => tenant_id,
                 "group_id" => group_id,
                 "device_id" => orig_token_rec["device_id"],
                 "connector_id" => orig_token_rec["connector_id"],
                 "owner_user_id" => ctx.user["id"],
                 "workspace_id" => ws.id,
                 "surface" => "comma"
               },
               credential_generation: orig_token_rec["credential_generation"],
               connection_generation: 1,
               transport_id: "r16-p13-conn-1"
             )

    # Now BFT goes unreachable during a second re-enrollment of the SAME station!
    tok_p13_2 =
      post(ctx, ctx.session, "/v1/comma/workspaces/#{ws.id}/stations/enrollments", %{
        "name" => "R16 P1-3 Re-enroll Retry"
      })

    assert tok_p13_2.status == 200

    SystemsRuntime.put_env(:comma_core, :cmft_control_bft_repo, :r16_absent_bft_repo)

    sig_p13_2 =
      sign(
        s_p13,
        Comma.Stations.Signature.enroll_message(@origin, tok_p13_2.body["token"], s_p13.id)
      )

    resp_p13_2 =
      CommaWeb.TestSupport.RouterClient.request!(:post, "/v1/comma/stations/enroll",
        json: %{
          "token" => tok_p13_2.body["token"],
          "station" => s_p13.id,
          "signature" => sig_p13_2
        },
        retry: false
      )

    assert resp_p13_2.status in [500, 502, 503]

    # Restore BFT repo and verify the ORIGINAL connector token STILL reconnects cleanly!
    if is_nil(orig_bft_repo),
      do: SystemsRuntime.delete_env(:comma_core, :cmft_control_bft_repo),
      else: SystemsRuntime.put_env(:comma_core, :cmft_control_bft_repo, orig_bft_repo)

    assert {:ok, _tid, still_valid_rec} =
             SalixEnv.ConnectorTokens.validate_connector_token(orig_conn_token)

    assert {:ok, _run2, _dev2} =
             SalixEnv.Registry.connect(
               to_string(node()),
               %{
                 "tenant_id" => tenant_id,
                 "group_id" => group_id,
                 "device_id" => still_valid_rec["device_id"],
                 "connector_id" => still_valid_rec["connector_id"],
                 "owner_user_id" => ctx.user["id"],
                 "workspace_id" => ws.id,
                 "surface" => "comma"
               },
               credential_generation: still_valid_rec["credential_generation"],
               connection_generation: 2,
               transport_id: "r16-p13-conn-2"
             )

    # ── P2-2: Cold-started remote BFT node capability probe loads module before function_exported? ──
    cold_mod =
      Module.concat([
        CommaWeb,
        :"R16ColdBftProbe#{SystemsRuntime.Proc.unique_integer([:positive])}"
      ])

    tmp_dir =
      Path.join(
        System.tmp_dir!(),
        "r16_cold_beam_#{SystemsRuntime.Proc.unique_integer([:positive])}"
      )

    File.mkdir_p!(tmp_dir)

    on_exit(fn ->
      :code.purge(cold_mod)
      :code.delete(cold_mod)
      :code.del_path(String.to_charlist(tmp_dir))
      File.rm_rf!(tmp_dir)
    end)

    [{^cold_mod, bin}] =
      Code.compile_quoted(
        quote do
          defmodule unquote(cold_mod) do
            def register_managed_station_with_rollback(_a, _b, _c), do: {:ok, nil}
          end
        end
      )

    beam_path = Path.join(tmp_dir, "#{cold_mod}.beam")
    File.write!(beam_path, bin)
    true = :code.add_patha(String.to_charlist(tmp_dir))
    :code.purge(cold_mod)
    :code.delete(cold_mod)

    # Raw Kernel.function_exported? over :erpc returns false before module load!
    assert :erpc.call(Node.self(), Kernel, :function_exported?, [
             cold_mod,
             :register_managed_station_with_rollback,
             3
           ]) == false

    # CmftControl.remote_exported?/4 loads the module first and returns true!
    assert Comma.Ports.CmftControl.remote_exported?(
             Node.self(),
             cold_mod,
             :register_managed_station_with_rollback,
             3
           ) == true

    # ── P2-3: SalixAgent.CmftProfiles.add_account/2 canonicalizes uppercase UUID directly ──
    assert {:ok, pool} =
             BridgeForTeams.Cmft.Subscriptions.create_pool(%{
               "tenant_id" => tenant_id,
               "provider" => "anthropic",
               "name" => "R16 P2-3 Pool"
             })

    tomb_sb_lower =
      :crypto.hash(:sha256, "r16-p23-tomb-#{SystemsRuntime.Proc.unique_integer([:positive])}")
      |> binary_part(0, 16)
      |> Ecto.UUID.load!()

    assert :ok = SalixAgent.CmftProfiles.unassign_sandbox_accounts(tomb_sb_lower)

    # Old BFT caller passing uppercase UUID directly to SalixAgent.CmftProfiles.add_account/2
    # MUST hit the same canonical advisory lock & tombstone and reject!
    assert {:error, :sandbox_not_found} =
             SalixAgent.CmftProfiles.add_account(pool["id"], %{
               "sandbox_id" => String.upcase(tomb_sb_lower),
               "provider" => "anthropic",
               "credential" => "api_key",
               "api_key" => "sk-ant-r16-upper-tomb",
               "label" => "R16 Upper Tomb"
             })

    live_sb_lower =
      :crypto.hash(:sha256, "r16-p23-live-#{SystemsRuntime.Proc.unique_integer([:positive])}")
      |> binary_part(0, 16)
      |> Ecto.UUID.load!()

    assert {:ok, created_acct, [^live_sb_lower]} =
             SalixAgent.CmftProfiles.add_account(pool["id"], %{
               "sandbox_id" => String.upcase(live_sb_lower),
               "provider" => "anthropic",
               "credential" => "api_key",
               "api_key" => "sk-ant-r16-upper-live",
               "label" => "R16 Upper Live"
             })

    assert created_acct["sandbox_id"] == live_sb_lower
  end

  defmodule R17LegacyOldBftModule do
    # Emulates a pre-PR `main` BFT node during rolling upgrade: exports
    # `is_managed_station?/1` and legacy `unregister_managed_station/1`
    # without rollback-snapshot `unregister_managed_station_with_rollback/1`.
    def configure(managed_ids) do
      :persistent_term.put({__MODULE__, :managed_ids}, MapSet.new(managed_ids))
      :persistent_term.put({__MODULE__, :unregistered}, [])
    end

    def unregistered, do: :persistent_term.get({__MODULE__, :unregistered}, [])

    def is_managed_station?(station_id) do
      MapSet.member?(:persistent_term.get({__MODULE__, :managed_ids}, MapSet.new()), station_id)
    end

    def unregister_managed_station(station_id) do
      prev = :persistent_term.get({__MODULE__, :unregistered}, [])
      :persistent_term.put({__MODULE__, :unregistered}, [station_id | prev])
      :ok
    end
  end

  test "Round 17: P1-1 task dispatch & StationSocket delivery gate, P1-2 legacy 2-arg register_managed_station, P1-3 old BFT managed refuse, P1-4 deleting protection & sync-safe restore, P2-1 invite preserved on BFT outage",
       ctx do
    import Ecto.Query, only: [from: 2]

    orig_bft_repo = SystemsRuntime.get_env(:comma_core, :cmft_control_bft_repo, nil)
    orig_bft_target = SystemsRuntime.get_env(:comma_core, :cmft_control_target_mod, nil)
    orig_l4es = SystemsRuntime.get_env(:bridge_for_teams_core, :cmft_l4es_client, nil)

    on_exit(fn ->
      if is_nil(orig_bft_repo),
        do: SystemsRuntime.delete_env(:comma_core, :cmft_control_bft_repo),
        else: SystemsRuntime.put_env(:comma_core, :cmft_control_bft_repo, orig_bft_repo)

      if is_nil(orig_bft_target),
        do: SystemsRuntime.delete_env(:comma_core, :cmft_control_target_mod),
        else: SystemsRuntime.put_env(:comma_core, :cmft_control_target_mod, orig_bft_target)

      if is_nil(orig_l4es),
        do: SystemsRuntime.delete_env(:bridge_for_teams_core, :cmft_l4es_client),
        else: SystemsRuntime.put_env(:bridge_for_teams_core, :cmft_l4es_client, orig_l4es)
    end)

    ws = ctx.workspace
    tenant_id = ws.salix_tenant_id
    group_id = ws.salix_group_id
    now = SystemsClock.timestamp(:utc_datetime_usec)

    {org_id, proj_id} =
      cmft_org_project!(tenant_id, group_id, now,
        org: {"r17-org", "R17 Org", "ba_r17"},
        project: {"r17-proj", "R17 Project"}
      )

    assert {:ok, pool} =
             BridgeForTeams.Cmft.Subscriptions.create_pool(%{
               "tenant_id" => tenant_id,
               "provider" => "anthropic",
               "name" => "R17 Pool"
             })

    # ── P1-1: Unverified legacy sandbox MUST be excluded from eligible_station_ids/2
    #    AND blocked at StationSocket :comma_station_channel_inbound final delivery! ──
    s_p11 = keypair()

    {:ok, row_p11, _} =
      SalixStore.Stations.admit(tenant_id, group_id, s_p11.id, %{name: "R17 Ordinary Station"})

    row_p11_us = DateTime.to_unix(row_p11.enrolled_at, :microsecond)

    sb_p11_id =
      :crypto.hash(:sha256, "r17-sb-p11-#{SystemsRuntime.Proc.unique_integer([:positive])}")
      |> binary_part(0, 16)
      |> Ecto.UUID.load!()

    BridgeForTeams.Repo.insert!(%BridgeForTeams.Schema.CmftSandbox{
      id: sb_p11_id,
      org_id: org_id,
      project_id: proj_id,
      salix_tenant_id: tenant_id,
      salix_group_id: group_id,
      sandbox_name: "r17-p11-#{SystemsRuntime.Proc.unique_integer([:positive])}",
      image: "cmft/default:latest",
      size: "standard",
      state: "running",
      desired_state: "running",
      station_id: s_p11.id,
      bound_station_enrolled_at_us: nil,
      created_at: now,
      updated_at: now
    })

    assert {:ok, _acct_p11} =
             BridgeForTeams.Cmft.Subscriptions.add_account(pool["id"], %{
               "sandbox_id" => sb_p11_id,
               "provider" => "anthropic",
               "credential" => "api_key",
               "api_key" => "sk-ant-r17-p11",
               "label" => "R17 P1-1 Acct"
             })

    # Candidate selection MUST exclude unverified legacy binding even when online & funded!
    assert BridgeForTeams.Cmft.eligible_station_ids(proj_id, online_station_ids: [s_p11.id]) == []

    # Final StationSocket delivery MUST refuse org task frame and notify caller lost!
    sock_state_p11 = %{
      station_id: s_p11.id,
      enrolled_at_us: row_p11_us,
      origin: @origin,
      channels: %{}
    }

    task_frame = %{
      "type" => "channel_inbound",
      "id" => "r17-task-1",
      "text" => "confidential org task",
      "metadata" => %{"project_id" => proj_id, "group_id" => group_id}
    }

    ref_unclaimed = make_ref()

    assert {:ok, ^sock_state_p11} =
             CommaWeb.StationSocket.handle_info(
               {:comma_station_channel_inbound, ref_unclaimed, self(), task_frame},
               sock_state_p11
             )

    assert_received {:comma_station_channel_inbound_lost, ^ref_unclaimed}
    refute_received {:comma_station_channel_inbound_sent, ^ref_unclaimed}

    assert {:ok, ^sock_state_p11} =
             CommaWeb.StationSocket.handle_info(
               {:comma_station_cmft_profiles_refresh, ["prof-1"]},
               sock_state_p11
             )

    # Once explicitly claimed with exact generation, BOTH candidate list & current socket allow delivery,
    # while a stale-generation socket STILL refuses delivery!
    assert :ok = BridgeForTeams.Cmft.claim_legacy_station_binding(sb_p11_id, s_p11.id, row_p11_us)

    assert BridgeForTeams.Cmft.eligible_station_ids(proj_id, online_station_ids: [s_p11.id]) == [
             s_p11.id
           ]

    ref_claimed = make_ref()

    assert {:push, {:text, _encoded}, _next_sock} =
             CommaWeb.StationSocket.handle_info(
               {:comma_station_channel_inbound, ref_claimed, self(), task_frame},
               sock_state_p11
             )

    assert_received {:comma_station_channel_inbound_sent, ^ref_claimed}

    stale_sock_p11 = %{sock_state_p11 | enrolled_at_us: row_p11_us - 5_000}
    ref_stale = make_ref()

    assert {:ok, ^stale_sock_p11} =
             CommaWeb.StationSocket.handle_info(
               {:comma_station_channel_inbound, ref_stale, self(), task_frame},
               stale_sock_p11
             )

    assert_received {:comma_station_channel_inbound_lost, ^ref_stale}

    # ── P1-2: Old `main` Comma calling 2-arg register_managed_station/2 against new BFT
    #    stamps live enrolled_at_us from persistent salix_stations so profiles/MCP/dispatch work! ──
    s_p12 = keypair()

    {:ok, row_p12, _} =
      SalixStore.Stations.admit(tenant_id, group_id, s_p12.id, %{name: "R17 Main Comma Station"})

    row_p12_us = DateTime.to_unix(row_p12.enrolled_at, :microsecond)

    sb_p12_id =
      :crypto.hash(:sha256, "r17-sb-p12-#{SystemsRuntime.Proc.unique_integer([:positive])}")
      |> binary_part(0, 16)
      |> Ecto.UUID.load!()

    BridgeForTeams.Repo.insert!(%BridgeForTeams.Schema.CmftSandbox{
      id: sb_p12_id,
      org_id: org_id,
      project_id: proj_id,
      salix_tenant_id: tenant_id,
      salix_group_id: group_id,
      sandbox_name: "r17-p12-#{SystemsRuntime.Proc.unique_integer([:positive])}",
      image: "cmft/default:latest",
      size: "standard",
      state: "provisioning",
      desired_state: "running",
      created_at: now,
      updated_at: now
    })

    assert {:ok, _acct_p12} =
             BridgeForTeams.Cmft.Subscriptions.add_account(pool["id"], %{
               "sandbox_id" => sb_p12_id,
               "provider" => "anthropic",
               "credential" => "api_key",
               "api_key" => "sk-ant-r17-p12",
               "label" => "R17 P1-2 Acct"
             })

    # Round 18 P1-2: Legacy 2-arg register_managed_station/2 MUST fail closed on live
    # SalixStore.Stations so un-upgraded `main` Comma writers cannot stamp bindings that
    # survive a later same-group ordinary re-enrollment!
    assert {:error, :enrollment_generation_required} =
             BridgeForTeams.Cmft.register_managed_station(sb_p12_id, s_p12.id)

    assert is_nil(
             BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftSandbox, sb_p12_id).station_id
           )

    # Upgraded 3-arg generation-stamped registration binds and authorizes cleanly:
    assert {:ok, _} =
             BridgeForTeams.Cmft.register_managed_station_with_rollback(
               sb_p12_id,
               s_p12.id,
               row_p12_us
             )

    assert BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftSandbox, sb_p12_id).bound_station_enrolled_at_us ==
             row_p12_us

    # Round 19 P1-4: legacy nil-generation calls MUST fail closed on live roster!
    assert :not_managed = BridgeForTeams.Cmft.managed_profiles_frame(s_p12.id)
    assert :not_managed = BridgeForTeams.Cmft.managed_mcp_servers_frame(s_p12.id, @origin)

    assert {:ok, %{"type" => "managed_profiles", "profiles" => [_]}} =
             BridgeForTeams.Cmft.managed_profiles_frame(s_p12.id, row_p12_us)

    assert {:ok, %{"type" => "managed_mcp_servers"}} =
             BridgeForTeams.Cmft.managed_mcp_servers_frame(s_p12.id, @origin, row_p12_us)

    assert BridgeForTeams.Cmft.eligible_station_ids(proj_id, online_station_ids: [s_p12.id]) == [
             s_p12.id
           ]

    # ── P1-4: Ordinary unregister MUST NOT clear "deleting" sandbox's station_id, AND
    #    restore_managed_station/1 MUST survive concurrent sync_sandbox updated_at bump! ──
    s_p14_del = keypair()

    {:ok, row_p14_del, _} =
      SalixStore.Stations.admit(tenant_id, group_id, s_p14_del.id, %{name: "R17 Deleting Station"})

    row_p14_del_us = DateTime.to_unix(row_p14_del.enrolled_at, :microsecond)

    sb_p14_del_id =
      :crypto.hash(:sha256, "r17-sb-p14d-#{SystemsRuntime.Proc.unique_integer([:positive])}")
      |> binary_part(0, 16)
      |> Ecto.UUID.load!()

    BridgeForTeams.Repo.insert!(%BridgeForTeams.Schema.CmftSandbox{
      id: sb_p14_del_id,
      org_id: org_id,
      project_id: proj_id,
      salix_tenant_id: tenant_id,
      salix_group_id: group_id,
      sandbox_name: "r17-p14d-#{SystemsRuntime.Proc.unique_integer([:positive])}",
      image: "cmft/default:latest",
      size: "standard",
      state: "deleting",
      desired_state: "deleted",
      station_id: s_p14_del.id,
      bound_station_enrolled_at_us: row_p14_del_us,
      created_at: now,
      updated_at: now
    })

    # Ordinary re-enroll unregister MUST leave the "deleting" sandbox's station_id untouched!
    assert {:ok, nil} = BridgeForTeams.Cmft.unregister_managed_station_with_rollback(s_p14_del.id)

    assert BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftSandbox, sb_p14_del_id).station_id ==
             s_p14_del.id

    # Deleting retry now cleans up the roster properly instead of skipping!
    SystemsRuntime.put_env(:bridge_for_teams_core, :cmft_l4es_client, R15InterleavingL4ESClient)
    :persistent_term.put({R15InterleavingL4ESClient, :delete_calls}, 20)
    assert {:ok, _} = BridgeForTeams.Cmft.delete_sandbox(sb_p14_del_id)
    assert {:error, :station_removed} = SalixStore.Stations.active_station(s_p14_del.id)

    # Concurrent sync_sandbox updated_at bump MUST NOT block restoring a cleared live binding!
    assert {:ok, snap_p12} =
             BridgeForTeams.Cmft.unregister_managed_station_with_rollback(s_p12.id)

    assert is_map(snap_p12)

    assert BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftSandbox, sb_p12_id).station_id ==
             nil

    # Simulate concurrent background sync_sandbox touching updated_at / last_synced_at
    later = DateTime.add(now, 30, :second)

    from(s in BridgeForTeams.Schema.CmftSandbox, where: s.id == ^sb_p12_id)
    |> BridgeForTeams.Repo.update_all(set: [last_synced_at: later, updated_at: later])

    assert :ok = BridgeForTeams.Cmft.restore_managed_station(snap_p12)

    restored_p12 = BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftSandbox, sb_p12_id)
    assert restored_p12.station_id == s_p12.id
    assert restored_p12.bound_station_enrolled_at_us == row_p12_us

    # ── P1-3: Rolling-upgrade old BFT (no unregister_managed_station_with_rollback/1)
    #    refuses ordinary re-enroll of a managed station BEFORE touching BFT or invite! ──
    R17LegacyOldBftModule.configure([s_p12.id])
    SystemsRuntime.put_env(:comma_core, :cmft_control_target_mod, R17LegacyOldBftModule)

    assert {:error, :bft_subsystem_unavailable} =
             Comma.Ports.CmftControl.standard_unregister_supported?(s_p12.id)

    assert :ok = Comma.Ports.CmftControl.standard_unregister_supported?(keypair().id)

    tok_p13 =
      post(ctx, ctx.session, "/v1/comma/workspaces/#{ws.id}/stations/enrollments", %{
        "name" => "R17 Old BFT Managed"
      })

    assert tok_p13.status == 200

    sig_p13 =
      sign(
        s_p12,
        Comma.Stations.Signature.enroll_message(@origin, tok_p13.body["token"], s_p12.id)
      )

    resp_p13 =
      CommaWeb.TestSupport.RouterClient.request!(:post, "/v1/comma/stations/enroll",
        json: %{"token" => tok_p13.body["token"], "station" => s_p12.id, "signature" => sig_p13},
        retry: false
      )

    assert resp_p13.status in [500, 502, 503]
    # Old BFT unregister MUST NOT have been called!
    assert R17LegacyOldBftModule.unregistered() == []

    # Restore real target_mod: retrying the SAME single-use invite succeeds!
    if is_nil(orig_bft_target),
      do: SystemsRuntime.delete_env(:comma_core, :cmft_control_target_mod),
      else: SystemsRuntime.put_env(:comma_core, :cmft_control_target_mod, orig_bft_target)

    # ── P2-1: BFT outage during ordinary enroll preserves single-use invite for retry! ──
    tok_p21 =
      post(ctx, ctx.session, "/v1/comma/workspaces/#{ws.id}/stations/enrollments", %{
        "name" => "R17 P2-1 Retryable Invite"
      })

    assert tok_p21.status == 200
    s_p21 = keypair()

    sig_p21 =
      sign(
        s_p21,
        Comma.Stations.Signature.enroll_message(@origin, tok_p21.body["token"], s_p21.id)
      )

    SystemsRuntime.put_env(:comma_core, :cmft_control_bft_repo, :r17_absent_bft_repo)

    resp_p21_fail =
      CommaWeb.TestSupport.RouterClient.request!(:post, "/v1/comma/stations/enroll",
        json: %{"token" => tok_p21.body["token"], "station" => s_p21.id, "signature" => sig_p21},
        retry: false
      )

    assert resp_p21_fail.status in [500, 502, 503]

    # Recover BFT and retry with the EXACT SAME single-use invite token -> 200 OK!
    if is_nil(orig_bft_repo),
      do: SystemsRuntime.delete_env(:comma_core, :cmft_control_bft_repo),
      else: SystemsRuntime.put_env(:comma_core, :cmft_control_bft_repo, orig_bft_repo)

    resp_p21_ok =
      CommaWeb.TestSupport.RouterClient.request!(:post, "/v1/comma/stations/enroll",
        json: %{"token" => tok_p21.body["token"], "station" => s_p21.id, "signature" => sig_p21},
        retry: false
      )

    assert resp_p21_ok.status == 200
  end

  defmodule R18ConcurrentClaimRoster do
    import Ecto.Query, only: [from: 2]

    def configure(mode, target_sb_id, claimed_us, fail_station_id \\ nil) do
      :persistent_term.put({__MODULE__, :cfg}, %{
        mode: mode,
        target_sb_id: target_sb_id,
        claimed_us: claimed_us,
        fail_station_id: fail_station_id,
        failed_once: false
      })
    end

    def get_roster_row(station_id) do
      cfg = :persistent_term.get({__MODULE__, :cfg})

      cond do
        cfg.mode == :concurrent_claim ->
          # Simulate concurrent claim updating bound_station_enrolled_at_us right
          # after backfill_bound_station_generations_page reads the row!
          from(s in BridgeForTeams.Schema.CmftSandbox, where: s.id == ^cfg.target_sb_id)
          |> BridgeForTeams.Repo.update_all(set: [bound_station_enrolled_at_us: cfg.claimed_us])

          {:error, :not_found}

        cfg.mode == :mid_page_fail_once and station_id == cfg.fail_station_id and
            not cfg.failed_once ->
          :persistent_term.put({__MODULE__, :cfg}, %{cfg | failed_once: true})
          {:error, :roster_timeout}

        true ->
          SalixStore.Stations.get_roster_row(station_id)
      end
    end

    def active_station(station_id), do: SalixStore.Stations.active_station(station_id)
  end

  test "Round 18: StationSocket init/status guard, main re-enroll, deleting invite, admin ready, backfill counts",
       ctx do
    import Ecto.Query, only: [from: 2]

    orig_l4es = SystemsRuntime.get_env(:bridge_for_teams_core, :cmft_l4es_client, nil)
    orig_roster = SystemsRuntime.get_env(:bridge_for_teams_core, :cmft_station_roster_mod, nil)

    on_exit(fn ->
      if is_nil(orig_l4es),
        do: SystemsRuntime.delete_env(:bridge_for_teams_core, :cmft_l4es_client),
        else: SystemsRuntime.put_env(:bridge_for_teams_core, :cmft_l4es_client, orig_l4es)

      if is_nil(orig_roster),
        do: SystemsRuntime.delete_env(:bridge_for_teams_core, :cmft_station_roster_mod),
        else:
          SystemsRuntime.put_env(:bridge_for_teams_core, :cmft_station_roster_mod, orig_roster)

      :persistent_term.erase({R18ConcurrentClaimRoster, :cfg})
    end)

    now = SystemsClock.timestamp(:utc_datetime_usec)
    ws = ctx.workspace
    tenant_id = ws.salix_tenant_id
    group_id = ws.salix_group_id

    {org_id, proj_id} =
      cmft_org_project!(tenant_id, group_id, now,
        org: {"r18-org", "R18 Org", "ba_r18"},
        project: {"r18-proj", "R18 Project"}
      )

    {:ok, pool} =
      BridgeForTeams.Cmft.Subscriptions.create_pool(%{
        "tenant_id" => tenant_id,
        "name" => "R18 Pool #{SystemsRuntime.Proc.unique_integer([:positive])}",
        "provider" => "anthropic"
      })

    # ── P1-1: Re-enrollment between WebSocket handshake and init/1 MUST NOT push
    #    new binding's initial profiles/MCP to old socket, and stale managed_profiles_status
    #    MUST NOT mutate new binding! ──
    s_p11 = keypair()
    {:ok, row_g1, _} = SalixStore.Stations.admit(tenant_id, group_id, s_p11.id, %{name: "R18 G1"})
    g1_us = DateTime.to_unix(row_g1.enrolled_at, :microsecond)

    sb_p11_id =
      :crypto.hash(:sha256, "r18-sb-p11-#{SystemsRuntime.Proc.unique_integer([:positive])}")
      |> binary_part(0, 16)
      |> Ecto.UUID.load!()

    BridgeForTeams.Repo.insert!(%BridgeForTeams.Schema.CmftSandbox{
      id: sb_p11_id,
      org_id: org_id,
      project_id: proj_id,
      salix_tenant_id: tenant_id,
      salix_group_id: group_id,
      sandbox_name: "r18-p11-#{SystemsRuntime.Proc.unique_integer([:positive])}",
      image: "cmft/default:latest",
      size: "standard",
      state: "running",
      desired_state: "running",
      profile_revision: 7,
      created_at: now,
      updated_at: now
    })

    assert {:ok, _} =
             BridgeForTeams.Cmft.Subscriptions.add_account(pool["id"], %{
               "sandbox_id" => sb_p11_id,
               "provider" => "anthropic",
               "credential" => "api_key",
               "api_key" => "sk-ant-r18-p11",
               "label" => "R18 P1-1 Acct"
             })

    # Station re-enrolls into generation G2 BEFORE old handshake's init/1 runs:
    {:ok, row_g2, _} = SalixStore.Stations.admit(tenant_id, group_id, s_p11.id, %{name: "R18 G2"})
    g2_us = DateTime.to_unix(row_g2.enrolled_at, :microsecond)
    assert g2_us > g1_us

    assert {:ok, _} =
             BridgeForTeams.Cmft.register_managed_station_with_rollback(
               sb_p11_id,
               s_p11.id,
               g2_us
             )

    # Direct frame/status checks reject stale handshake generation g1_us and accept g2_us:
    assert :not_managed == BridgeForTeams.Cmft.managed_profiles_frame(s_p11.id, g1_us)
    assert :not_managed == BridgeForTeams.Cmft.managed_mcp_servers_frame(s_p11.id, @origin, g1_us)

    assert {:error, :station_generation_mismatch} =
             BridgeForTeams.Cmft.record_managed_profiles_status(
               s_p11.id,
               %{"applied_revision" => 7},
               g1_us
             )

    assert is_nil(
             BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftSandbox, sb_p11_id).applied_profile_revision
           )

    # Round 19 P1-1: Old handshake calling StationSocket.init/1 with stale enrolled_at_us
    # MUST close with retryable `4000 "replaced"` (NEVER `4004 "station_removed"`, which
    # pauses real Station clients for 10 min) and MUST NOT broadcast :replaced to kick live sockets!
    SalixStore.Stations.Events.subscribe(SalixStore.Stations.Events.station_topic(s_p11.id))

    assert {:stop, :normal, {4000, "replaced"}, %{connected: false}} =
             CommaWeb.StationSocket.init(%{
               station_id: s_p11.id,
               enrolled_at_us: g1_us,
               version: "1.0.0",
               origin: @origin
             })

    refute_received {:comma_station, :replaced, _}
    refute_received {:comma_station, :replaced, _, _}
    SalixStore.Stations.Events.unsubscribe(SalixStore.Stations.Events.station_topic(s_p11.id))

    # Stale socket sending managed_profiles_status via handle_in leaves new binding untouched:
    stale_sock = %{
      station_id: s_p11.id,
      enrolled_at_us: g1_us,
      group_id: group_id,
      origin: @origin,
      last_heard: 0,
      tools: %{},
      channels: %{},
      reach: nil
    }

    assert {:ok, _} =
             CommaWeb.StationSocket.handle_in(
               {Jason.encode!(%{"type" => "managed_profiles_status", "applied_revision" => 7}),
                opcode: :text},
               stale_sock
             )

    assert is_nil(
             BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftSandbox, sb_p11_id).applied_profile_revision
           )

    # Fresh socket with g2_us receives initial managed frames AND can record status:
    assert {:push, frames_g2, live_sock} =
             CommaWeb.StationSocket.init(%{
               station_id: s_p11.id,
               enrolled_at_us: g2_us,
               version: "1.0.0",
               origin: @origin
             })

    frame_types_g2 =
      frames_g2
      |> Enum.map(fn {:text, json} -> Jason.decode!(json)["type"] end)

    assert "managed_profiles" in frame_types_g2
    assert "managed_mcp_servers" in frame_types_g2

    assert {:ok, _} =
             CommaWeb.StationSocket.handle_in(
               {Jason.encode!(%{"type" => "managed_profiles_status", "applied_revision" => 7}),
                opcode: :text},
               live_sock
             )

    assert BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftSandbox, sb_p11_id).applied_profile_revision ==
             7

    # ── P1-2: Real `main` mixed-deployment sequential enrollments:
    #    1) old `main` Comma enrolls station as CMFT via 2-arg register_managed_station/2
    #    2) old `main` Comma re-enrolls same station as ordinary in same group keeping enrolled_at
    #       unchanged and skipping unregister (exact `main` 49223ba235 behavior).
    #    Because new BFT refuses legacy 2-arg on live roster, station NEVER gains CMFT access! ──
    s_p12 = keypair()

    {:ok, row_main_1, _} =
      SalixStore.Stations.admit(tenant_id, group_id, s_p12.id, %{name: "Main CMFT"})

    main_t1 = row_main_1.enrolled_at

    sb_p12_id =
      :crypto.hash(:sha256, "r18-sb-p12-#{SystemsRuntime.Proc.unique_integer([:positive])}")
      |> binary_part(0, 16)
      |> Ecto.UUID.load!()

    BridgeForTeams.Repo.insert!(%BridgeForTeams.Schema.CmftSandbox{
      id: sb_p12_id,
      org_id: org_id,
      project_id: proj_id,
      salix_tenant_id: tenant_id,
      salix_group_id: group_id,
      sandbox_name: "r18-p12-#{SystemsRuntime.Proc.unique_integer([:positive])}",
      image: "cmft/default:latest",
      size: "standard",
      state: "provisioning",
      desired_state: "running",
      created_at: now,
      updated_at: now
    })

    assert {:error, :enrollment_generation_required} =
             BridgeForTeams.Cmft.register_managed_station(sb_p12_id, s_p12.id)

    # Step 2: Simulate actual `main` same-group ordinary re-enroll (version update only,
    # keeping enrolled_at == main_t1 and NOT calling unregister_managed_station):
    from(st in SalixStore.Stations.Station, where: st.id == ^s_p12.id)
    |> SalixStore.Repo.update_all(set: [version: "main-ordinary-2", name: "Main Ordinary"])

    assert SalixStore.Repo.get!(SalixStore.Stations.Station, s_p12.id).enrolled_at == main_t1
    assert :not_managed == BridgeForTeams.Cmft.managed_profiles_frame(s_p12.id)
    assert :not_managed == BridgeForTeams.Cmft.managed_mcp_servers_frame(s_p12.id, @origin)
    assert {:error, :not_managed} = BridgeForTeams.Cmft.verify_managed_station(s_p12.id)

    refute s_p12.id in BridgeForTeams.Cmft.eligible_station_ids(proj_id,
             online_station_ids: [s_p12.id]
           )

    # ── P2-1: Deleting sandbox holding station_id unique key MUST NOT burn a
    #    single-use CMFT enroll token on replacement enrollment; once deletion finishes,
    #    retrying the EXACT SAME invite token succeeds! ──
    s_p21 = keypair()

    {:ok, row_p21, _} =
      SalixStore.Stations.admit(tenant_id, group_id, s_p21.id, %{name: "R18 Del"})

    p21_us = DateTime.to_unix(row_p21.enrolled_at, :microsecond)

    sb_p21_old_id =
      :crypto.hash(:sha256, "r18-sb-p21-old-#{SystemsRuntime.Proc.unique_integer([:positive])}")
      |> binary_part(0, 16)
      |> Ecto.UUID.load!()

    sb_p21_new_id =
      :crypto.hash(:sha256, "r18-sb-p21-new-#{SystemsRuntime.Proc.unique_integer([:positive])}")
      |> binary_part(0, 16)
      |> Ecto.UUID.load!()

    BridgeForTeams.Repo.insert!(%BridgeForTeams.Schema.CmftSandbox{
      id: sb_p21_old_id,
      org_id: org_id,
      project_id: proj_id,
      salix_tenant_id: tenant_id,
      salix_group_id: group_id,
      sandbox_name: "r18-p21-old-#{SystemsRuntime.Proc.unique_integer([:positive])}",
      image: "cmft/default:latest",
      size: "standard",
      state: "deleting",
      desired_state: "deleted",
      station_id: s_p21.id,
      bound_station_enrolled_at_us: p21_us,
      created_at: now,
      updated_at: now
    })

    BridgeForTeams.Repo.insert!(%BridgeForTeams.Schema.CmftSandbox{
      id: sb_p21_new_id,
      org_id: org_id,
      project_id: proj_id,
      salix_tenant_id: tenant_id,
      salix_group_id: group_id,
      sandbox_name: "r18-p21-new-#{SystemsRuntime.Proc.unique_integer([:positive])}",
      image: "cmft/default:latest",
      size: "standard",
      state: "provisioning",
      desired_state: "running",
      created_at: now,
      updated_at: now
    })

    # Direct register_managed_station_with_rollback returns retryable error cleanly (no crash!)
    assert {:error, :station_deletion_in_progress} =
             BridgeForTeams.Cmft.register_managed_station_with_rollback(
               sb_p21_new_id,
               s_p21.id,
               p21_us + 1000
             )

    # Single-use CMFT invite token (max_uses: 1):
    tok_p21_id =
      :crypto.hash(:sha256, "r18-tok-p21-#{SystemsRuntime.Proc.unique_integer([:positive])}")
      |> binary_part(0, 16)
      |> Ecto.UUID.load!()

    tok_p21_secret = "r18p21secret#{SystemsRuntime.Proc.unique_integer([:positive])}"
    tok_p21_hash = :crypto.hash(:sha256, tok_p21_secret)

    BridgeForTeams.Repo.insert!(%BridgeForTeams.Schema.CmftEnrollToken{
      id: tok_p21_id,
      org_id: org_id,
      project_id: proj_id,
      sandbox_id: sb_p21_new_id,
      tenant_id: tenant_id,
      group_id: group_id,
      enroller_user_id: "usr_r18_enroller",
      name: "r18-p21",
      secret_hash: tok_p21_hash,
      max_uses: 1,
      uses_count: 0,
      expires_at: DateTime.add(now, 3600, :second),
      created_at: now
    })

    cmft_tok_p21 = "cmft.#{tenant_id}.#{group_id}.#{tok_p21_id}.#{tok_p21_secret}"

    sig_p21 =
      sign(s_p21, Comma.Stations.Signature.enroll_message(@origin, cmft_tok_p21, s_p21.id))

    resp_p21_busy =
      CommaWeb.TestSupport.RouterClient.request!(:post, "/v1/comma/stations/enroll",
        json: %{"token" => cmft_tok_p21, "station" => s_p21.id, "signature" => sig_p21},
        retry: false
      )

    assert resp_p21_busy.status == 503
    assert resp_p21_busy.body["error"] == "station_deletion_in_progress"

    assert BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftEnrollToken, tok_p21_id).uses_count ==
             0

    assert BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftSandbox, sb_p21_old_id).station_id ==
             s_p21.id

    # Finish deleting old sandbox -> retrying the EXACT SAME single-use invite token succeeds!
    SystemsRuntime.put_env(:bridge_for_teams_core, :cmft_l4es_client, R15InterleavingL4ESClient)
    :persistent_term.put({R15InterleavingL4ESClient, :delete_calls}, 40)
    assert {:ok, _} = BridgeForTeams.Cmft.delete_sandbox(sb_p21_old_id)

    resp_p21_ok =
      CommaWeb.TestSupport.RouterClient.request!(:post, "/v1/comma/stations/enroll",
        json: %{"token" => cmft_tok_p21, "station" => s_p21.id, "signature" => sig_p21},
        retry: false
      )

    assert resp_p21_ok.status == 200

    assert BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftSandbox, sb_p21_new_id).station_id ==
             s_p21.id

    # ── P2-2: Admin get_project_status & list_projects ready_for_cmft MUST match
    #    actual dispatch eligibility (false when only online sandbox is pending claim)! ──
    p22_tid = SalixStore.Ids.new_tenant_id()
    p22_gid = SalixStore.Ids.new_group_id(p22_tid)

    {:ok, _} =
      Salix.Control.Tenants.create_preallocated(
        %{"name" => "R18 P2-2 Tenant", "product" => "cft"},
        p22_tid
      )

    {:ok, _} =
      Salix.Control.Groups.create_preallocated(%{"name" => "R18 P2-2 Group"}, p22_tid, p22_gid)

    ws_p22 = %{salix_tenant_id: p22_tid, salix_group_id: p22_gid}

    org_p22_id =
      :crypto.hash(:sha256, "r18-p22-org-#{SystemsRuntime.Proc.unique_integer([:positive])}")
      |> binary_part(0, 16)
      |> Ecto.UUID.load!()

    proj_p22_id =
      :crypto.hash(:sha256, "r18-p22-proj-#{SystemsRuntime.Proc.unique_integer([:positive])}")
      |> binary_part(0, 16)
      |> Ecto.UUID.load!()

    BridgeForTeams.Repo.insert!(%BridgeForTeams.Schema.Organization{
      id: org_p22_id,
      name: "R18 P2-2 Org",
      slug: "r18-p22-org-#{SystemsRuntime.Proc.unique_integer([:positive])}",
      billing_account_id: "ba_r18_p22_#{SystemsRuntime.Proc.unique_integer([:positive])}",
      salix_tenant_id: ws_p22.salix_tenant_id,
      status: "active"
    })

    BridgeForTeams.Repo.insert_all("projects", [
      %{
        id: Ecto.UUID.dump!(proj_p22_id),
        org_id: Ecto.UUID.dump!(org_p22_id),
        name: "R18 P2-2 Project",
        slug: "r18-p22-proj-#{SystemsRuntime.Proc.unique_integer([:positive])}",
        salix_group_id: ws_p22.salix_group_id,
        execution_mode: "cloud",
        status: "active",
        created_at: now,
        updated_at: now
      }
    ])

    s_p22 = keypair()

    {:ok, row_p22, _} =
      SalixStore.Stations.admit(ws_p22.salix_tenant_id, ws_p22.salix_group_id, s_p22.id, %{
        name: "R18 P2-2 Pending"
      })

    p22_us = DateTime.to_unix(row_p22.enrolled_at, :microsecond)

    sb_p22_id =
      :crypto.hash(:sha256, "r18-sb-p22-#{SystemsRuntime.Proc.unique_integer([:positive])}")
      |> binary_part(0, 16)
      |> Ecto.UUID.load!()

    BridgeForTeams.Repo.insert!(%BridgeForTeams.Schema.CmftSandbox{
      id: sb_p22_id,
      org_id: org_p22_id,
      project_id: proj_p22_id,
      salix_tenant_id: ws_p22.salix_tenant_id,
      salix_group_id: ws_p22.salix_group_id,
      sandbox_name: "r18-p22-#{SystemsRuntime.Proc.unique_integer([:positive])}",
      image: "cmft/default:latest",
      size: "standard",
      state: "running",
      desired_state: "running",
      station_id: s_p22.id,
      bound_station_enrolled_at_us: nil,
      created_at: now,
      updated_at: now
    })

    assert {:ok, _} =
             BridgeForTeams.Cmft.Subscriptions.add_account(pool["id"], %{
               "sandbox_id" => sb_p22_id,
               "provider" => "anthropic",
               "credential" => "api_key",
               "api_key" => "sk-ant-r18-p22",
               "label" => "R18 P2-2 Acct"
             })

    online_map = %{ws_p22.salix_group_id => [s_p22.id]}

    assert {:ok, status_before} =
             BridgeForTeams.Cmft.get_project_status(proj_p22_id, online_station_ids: [s_p22.id])

    listed_before =
      BridgeForTeams.Cmft.list_projects(online_by_group: online_map)["projects"]
      |> Enum.find(&(&1["project_id"] == proj_p22_id))

    assert listed_before["ready_for_cmft"] == false
    assert listed_before["eligible_station_ids"] == []

    assert status_before["ready_for_cmft"] == false
    assert status_before["eligible_station_ids"] == []

    assert [%{"id" => ^sb_p22_id, "station_online" => true, "eligible" => false}] =
             status_before["sandboxes"]

    assert {:error, :no_eligible_cmft_station} =
             BridgeForTeams.Cmft.set_execution_mode(proj_p22_id, "cmft",
               online_station_ids: [s_p22.id]
             )

    # After explicit operator claim, BOTH status API and set_execution_mode become ready:
    assert :ok = BridgeForTeams.Cmft.claim_legacy_station_binding(sb_p22_id, s_p22.id, p22_us)

    assert {:ok, status_after} =
             BridgeForTeams.Cmft.get_project_status(proj_p22_id, online_station_ids: [s_p22.id])

    assert status_after["ready_for_cmft"] == true
    assert status_after["eligible_station_ids"] == [s_p22.id]
    assert [%{"id" => ^sb_p22_id, "eligible" => true}] = status_after["sandboxes"]

    assert {:ok, %{"execution_mode" => "cmft"}} =
             BridgeForTeams.Cmft.set_execution_mode(proj_p22_id, "cmft",
               online_station_ids: [s_p22.id]
             )

    # ── P2-3: backfill_bound_station_generations_page accurate processed counts
    #    under (a) concurrent claim and (b) mid-page failure + retry! ──
    # (a) Concurrent claim during roster read -> conditional update hits 0 rows -> processed == 0:
    sb_p23_a =
      :crypto.hash(:sha256, "r18-sb-p23a-#{SystemsRuntime.Proc.unique_integer([:positive])}")
      |> binary_part(0, 16)
      |> Ecto.UUID.load!()

    st_p23_a = keypair().id

    BridgeForTeams.Repo.insert!(%BridgeForTeams.Schema.CmftSandbox{
      id: sb_p23_a,
      org_id: org_id,
      project_id: proj_id,
      salix_tenant_id: tenant_id,
      salix_group_id: group_id,
      sandbox_name: "r18-p23a-#{SystemsRuntime.Proc.unique_integer([:positive])}",
      image: "cmft/default:latest",
      size: "standard",
      state: "running",
      desired_state: "running",
      station_id: st_p23_a,
      bound_station_enrolled_at_us: nil,
      created_at: now,
      updated_at: now
    })

    R18ConcurrentClaimRoster.configure(:concurrent_claim, sb_p23_a, p22_us)

    SystemsRuntime.put_env(
      :bridge_for_teams_core,
      :cmft_station_roster_mod,
      R18ConcurrentClaimRoster
    )

    assert {:ok, %{processed: 0, cleared: 0}} =
             BridgeForTeams.Cmft.backfill_bound_station_generations_page(nil, limit: 100)

    assert BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftSandbox, sb_p23_a).station_id ==
             st_p23_a

    # (b) Mid-page roster error leaves earlier cleared candidates untouched so retry counts ALL rows!
    # Use deterministic ordered UUIDs so sb_b1 is strictly before sb_b2 on the same page.
    sb_p23_b1 = "00000000-0000-4000-8000-000000000001"
    sb_p23_b2 = "00000000-0000-4000-8000-000000000002"
    st_p23_b1 = keypair().id
    st_p23_b2 = keypair().id

    for {id, st, suf} <- [{sb_p23_b1, st_p23_b1, "b1"}, {sb_p23_b2, st_p23_b2, "b2"}] do
      BridgeForTeams.Repo.insert!(%BridgeForTeams.Schema.CmftSandbox{
        id: id,
        org_id: org_id,
        project_id: proj_id,
        salix_tenant_id: tenant_id,
        salix_group_id: group_id,
        sandbox_name: "r18-p23-#{suf}-#{SystemsRuntime.Proc.unique_integer([:positive])}",
        image: "cmft/default:latest",
        size: "standard",
        state: "running",
        desired_state: "running",
        station_id: st,
        bound_station_enrolled_at_us: nil,
        created_at: now,
        updated_at: now
      })
    end

    R18ConcurrentClaimRoster.configure(:mid_page_fail_once, sb_p23_b1, 0, st_p23_b2)
    marker_name = "r18_p23_test_marker_#{SystemsRuntime.Proc.unique_integer([:positive])}"

    assert {:error, :roster_timeout} =
             SalixStore.CutoverMarkers.page(marker_name, fn pos ->
               BridgeForTeams.Cmft.backfill_bound_station_generations_page(pos, limit: 2)
             end)

    # First row MUST STILL be intact because Phase 1 failed before any DB write!
    assert BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftSandbox, sb_p23_b1).station_id ==
             st_p23_b1

    # Reset durable counter before isolated Round 18 backfill count assertion:
    BridgeForTeams.Repo.query!(
      "DELETE FROM cmft_release_counters WHERE name = 'group_ownership_markers_bft_v1_cleared'"
    )

    # Retrying the same page now clears BOTH rows and records exact processed == 2:
    assert {:ok, %{processed: 2}} =
             SalixStore.CutoverMarkers.page(marker_name, fn pos ->
               BridgeForTeams.Cmft.backfill_bound_station_generations_page(pos, limit: 2)
             end)

    assert is_nil(
             BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftSandbox, sb_p23_b1).station_id
           )

    assert is_nil(
             BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftSandbox, sb_p23_b2).station_id
           )

    assert SalixStore.CutoverMarkers.get(marker_name)["processed"] == 2
  end

  test "Round 19: P1-1 4000-not-4004 refresh, P1-2/3/4 two-phase rollout gate & legacy refusal, P1-5 pure comma enroll, P2-1/2/3/4 atomicity & runtime events",
       ctx do
    import Ecto.Query, only: [from: 2]

    orig_enabled = SystemsRuntime.get_env(:comma, :enabled_subsystems, nil)
    orig_deployed = SystemsRuntime.get_env(:comma, :deployed_subsystems, nil)
    orig_bft_repo = SystemsRuntime.get_env(:comma_core, :cmft_control_bft_repo, nil)
    orig_l4es = SystemsRuntime.get_env(:bridge_for_teams_core, :cmft_l4es_client, nil)

    on_exit(fn ->
      if is_nil(orig_enabled),
        do: SystemsRuntime.delete_env(:comma, :enabled_subsystems),
        else: SystemsRuntime.put_env(:comma, :enabled_subsystems, orig_enabled)

      if is_nil(orig_deployed),
        do: SystemsRuntime.delete_env(:comma, :deployed_subsystems),
        else: SystemsRuntime.put_env(:comma, :deployed_subsystems, orig_deployed)

      if is_nil(orig_bft_repo),
        do: SystemsRuntime.delete_env(:comma_core, :cmft_control_bft_repo),
        else: SystemsRuntime.put_env(:comma_core, :cmft_control_bft_repo, orig_bft_repo)

      if is_nil(orig_l4es),
        do: SystemsRuntime.delete_env(:bridge_for_teams_core, :cmft_l4es_client),
        else: SystemsRuntime.put_env(:bridge_for_teams_core, :cmft_l4es_client, orig_l4es)

      SalixStore.CutoverMarkers.record("group_ownership_markers_bft_v1", %{"phase" => "complete"})
    end)

    now = SystemsClock.timestamp(:utc_datetime_usec)
    ws = ctx.workspace
    tenant_id = ws.salix_tenant_id
    group_id = ws.salix_group_id

    {org_id, proj_id} =
      cmft_org_project!(tenant_id, group_id, now,
        org: {"r19-org", "R19 Org", "ba_r19"},
        project: {"r19-proj", "R19 Project"}
      )

    {:ok, pool} =
      BridgeForTeams.Cmft.Subscriptions.create_pool(%{
        "tenant_id" => tenant_id,
        "name" => "R19 Pool #{SystemsRuntime.Proc.unique_integer([:positive])}",
        "provider" => "anthropic"
      })

    # ── P1-1: Normal re-enrollment sends 4000 "replaced" (NOT 4004) to existing socket,
    #    while genuine removal sends 4004 "station_removed"! ──
    s_p11 = keypair()
    {:ok, r_g1, _} = SalixStore.Stations.admit(tenant_id, group_id, s_p11.id, %{name: "R19 G1"})
    g1_us = DateTime.to_unix(r_g1.enrolled_at, :microsecond)

    assert {:push, _frames, sock_g1} =
             CommaWeb.StationSocket.init(%{
               station_id: s_p11.id,
               enrolled_at_us: g1_us,
               version: "1.0.0",
               origin: @origin
             })

    # Re-enroll same station into same group (advances enrolled_at -> g2_us):
    {:ok, r_g2, _} = SalixStore.Stations.admit(tenant_id, group_id, s_p11.id, %{name: "R19 G2"})
    g2_us = DateTime.to_unix(r_g2.enrolled_at, :microsecond)
    assert g2_us > g1_us

    # Existing g1 socket receiving roster/station refresh closes 4000 "replaced" (NOT 4004!):
    assert {:stop, :normal, {4000, "replaced"}, _} =
             CommaWeb.StationSocket.handle_info({:comma_station, :changed}, sock_g1)

    assert {:stop, :normal, {4000, "replaced"}, _} =
             CommaWeb.StationSocket.handle_info({:comma_station, :removed}, sock_g1)

    # Genuine removal closes 4004 "station_removed":
    assert :ok = SalixStore.Stations.remove(tenant_id, group_id, s_p11.id)

    assert {:stop, :normal, {4004, "station_removed"}, _} =
             CommaWeb.StationSocket.handle_info({:comma_station, :removed}, %{
               sock_g1
               | enrolled_at_us: g2_us
             })

    # ── P1-2 + P1-3 + P1-4: Two-phase rollout cutover gate & legacy caller protection ──
    s_roll = keypair()

    {:ok, r_roll, _} =
      SalixStore.Stations.admit(tenant_id, group_id, s_roll.id, %{name: "R19 Roll"})

    roll_us = DateTime.to_unix(r_roll.enrolled_at, :microsecond)

    sb_roll_id =
      :crypto.hash(:sha256, "r19-sb-roll-#{SystemsRuntime.Proc.unique_integer([:positive])}")
      |> binary_part(0, 16)
      |> Ecto.UUID.load!()

    BridgeForTeams.Repo.insert!(%BridgeForTeams.Schema.CmftSandbox{
      id: sb_roll_id,
      org_id: org_id,
      project_id: proj_id,
      salix_tenant_id: tenant_id,
      salix_group_id: group_id,
      sandbox_name: "r19-roll-#{SystemsRuntime.Proc.unique_integer([:positive])}",
      image: "cmft/default:latest",
      size: "standard",
      state: "running",
      desired_state: "running",
      station_id: s_roll.id,
      bound_station_enrolled_at_us: nil,
      created_at: now,
      updated_at: now
    })

    tok_roll_id =
      :crypto.hash(:sha256, "r19-tok-roll-#{SystemsRuntime.Proc.unique_integer([:positive])}")
      |> binary_part(0, 16)
      |> Ecto.UUID.load!()

    tok_roll_secret = "r19rollsec#{SystemsRuntime.Proc.unique_integer([:positive])}"

    BridgeForTeams.Repo.insert!(%BridgeForTeams.Schema.CmftEnrollToken{
      id: tok_roll_id,
      org_id: org_id,
      project_id: proj_id,
      sandbox_id: sb_roll_id,
      tenant_id: tenant_id,
      group_id: group_id,
      enroller_user_id: "usr_r19_enroller",
      name: "r19-roll",
      secret_hash: :crypto.hash(:sha256, tok_roll_secret),
      max_uses: 1,
      uses_count: 0,
      expires_at: DateTime.add(now, 3600, :second),
      created_at: now
    })

    # Phase 1: rollout in progress (`group_ownership_markers_bft_v1` NOT complete yet):
    SalixStore.Repo.query!(
      "DELETE FROM salix_cutover_markers WHERE name = $1",
      ["group_ownership_markers_bft_v1"]
    )

    # Old `main` Comma 4-arg consume_enroll_token fails BEFORE touching uses_count or salix_stations!
    assert {:error, :comma_upgrade_required} =
             BridgeForTeams.Cmft.consume_enroll_token(
               tenant_id,
               group_id,
               tok_roll_id,
               tok_roll_secret
             )

    assert BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftEnrollToken, tok_roll_id).uses_count ==
             0

    assert {:ok, %{id: sid}} = SalixStore.Stations.active_station(s_roll.id)
    assert sid == s_roll.id

    # New 3-arg bind & legacy claim MUST also wait until Phase 2 (all old writers drained):
    assert {:error, :cmft_rollout_pending} =
             BridgeForTeams.Cmft.validate_enroll_token_v2(
               tenant_id,
               group_id,
               tok_roll_id,
               tok_roll_secret,
               s_roll.id
             )

    assert {:error, :cmft_rollout_pending} =
             BridgeForTeams.Cmft.claim_legacy_station_binding(sb_roll_id, s_roll.id, roll_us)

    # Phase 2: post-rollout marker completes -> claim & generation-verified delivery activate:
    SalixStore.CutoverMarkers.record("group_ownership_markers_bft_v1", %{"phase" => "complete"})
    assert :ok = BridgeForTeams.Cmft.claim_legacy_station_binding(sb_roll_id, s_roll.id, roll_us)

    # P1-4: Legacy old StationSocket calls (no enrolled_at_us) STILL fail closed on live roster!
    assert :not_managed = BridgeForTeams.Cmft.managed_profiles_frame(s_roll.id)
    assert :not_managed = BridgeForTeams.Cmft.managed_mcp_servers_frame(s_roll.id, @origin)

    assert {:error, :station_generation_required} =
             BridgeForTeams.Cmft.record_managed_profiles_status(s_roll.id, %{
               "applied_revision" => 1
             })

    assert {:error, :station_generation_required} =
             BridgeForTeams.Cmft.station_mcp_context(s_roll.id)

    # Upgraded calls with roll_us succeed:
    assert {:ok, _} = BridgeForTeams.Cmft.managed_profiles_frame(s_roll.id, roll_us)
    assert {:ok, _} = BridgeForTeams.Cmft.managed_mcp_servers_frame(s_roll.id, @origin, roll_us)
    assert {:ok, _} = BridgeForTeams.Cmft.station_mcp_context(s_roll.id, roll_us)

    # ── P1-5: Pure `comma_product,salix` deployment (no BFT deployed) allows ordinary enroll;
    #    split deployment with `:bridge_for_teams` declared deployed fails closed 503! ──
    SystemsRuntime.put_env(:comma_core, :cmft_control_bft_repo, :r19_absent_bft_repo)
    SystemsRuntime.put_env(:comma, :enabled_subsystems, [:comma_product, :salix])
    SystemsRuntime.delete_env(:comma, :deployed_subsystems)

    tok_pure =
      post(ctx, ctx.session, "/v1/comma/workspaces/#{ws.id}/stations/enrollments", %{
        "name" => "R19 Pure Comma Station"
      })

    assert tok_pure.status == 200
    s_pure = keypair()

    sig_pure =
      sign(
        s_pure,
        Comma.Stations.Signature.enroll_message(@origin, tok_pure.body["token"], s_pure.id)
      )

    resp_pure =
      CommaWeb.TestSupport.RouterClient.request!(:post, "/v1/comma/stations/enroll",
        json: %{
          "token" => tok_pure.body["token"],
          "station" => s_pure.id,
          "signature" => sig_pure
        },
        retry: false
      )

    assert resp_pure.status == 200

    # Now declare split deployment where BFT IS deployed (`COMMA_DEPLOYED_SUBSYSTEMS`) but unreachable:
    SystemsRuntime.put_env(:comma, :deployed_subsystems, [
      :comma_product,
      :bridge_for_teams,
      :salix
    ])

    tok_split =
      post(ctx, ctx.session, "/v1/comma/workspaces/#{ws.id}/stations/enrollments", %{
        "name" => "R19 Split BFT Down"
      })

    assert tok_split.status == 200
    s_split = keypair()

    sig_split =
      sign(
        s_split,
        Comma.Stations.Signature.enroll_message(@origin, tok_split.body["token"], s_split.id)
      )

    resp_split_down =
      CommaWeb.TestSupport.RouterClient.request!(:post, "/v1/comma/stations/enroll",
        json: %{
          "token" => tok_split.body["token"],
          "station" => s_split.id,
          "signature" => sig_split
        },
        retry: false
      )

    assert resp_split_down.status == 503

    # Restore BFT repo & subsystems:
    if is_nil(orig_bft_repo),
      do: SystemsRuntime.delete_env(:comma_core, :cmft_control_bft_repo),
      else: SystemsRuntime.put_env(:comma_core, :cmft_control_bft_repo, orig_bft_repo)

    if is_nil(orig_enabled),
      do: SystemsRuntime.delete_env(:comma, :enabled_subsystems),
      else: SystemsRuntime.put_env(:comma, :enabled_subsystems, orig_enabled)

    if is_nil(orig_deployed),
      do: SystemsRuntime.delete_env(:comma, :deployed_subsystems),
      else: SystemsRuntime.put_env(:comma, :deployed_subsystems, orig_deployed)

    # ── P2-1 + P2-4: Monotonic CmftProfiles status generation & stale runtime events rejected! ──
    assert {:ok, acct_r19} =
             BridgeForTeams.Cmft.Subscriptions.add_account(pool["id"], %{
               "sandbox_id" => sb_roll_id,
               "provider" => "anthropic",
               "credential" => "api_key",
               "api_key" => "sk-ant-r19-p21",
               "label" => "R19 P2-1 Acct"
             })

    # Record status for newer generation (roll_us + 10_000), then attempt stale (roll_us) write:
    assert :ok =
             SalixAgent.CmftProfiles.record_profiles_status(
               sb_roll_id,
               [%{"id" => acct_r19["id"], "error" => nil}],
               roll_us + 10_000
             )

    assert :ok =
             SalixAgent.CmftProfiles.record_profiles_status(
               sb_roll_id,
               [%{"id" => acct_r19["id"], "error" => "stale-error"}],
               roll_us
             )

    {:ok, acct_after} =
      SalixAgent.SubscriptionStore.get(SalixStore.Ids.cmft_pool_tenant_id(), acct_r19["id"])

    assert acct_after["cmft_last_error"] == nil
    assert acct_after["cmft_status_binding_seq"] == roll_us + 10_000

    # P2-4: Stale handshake cmft_turn_usage & cmft_draft rejected!
    assert {:error, :station_generation_mismatch} =
             CommaWeb.CmftRuntimeEvents.usage(
               {:station, s_roll.id, roll_us - 5_000},
               %{"id" => "turn_stale_r19", "project_id" => proj_id, "input_tokens" => 10}
             )

    assert {:error, :station_generation_mismatch} =
             BridgeForTeams.Cmft.authorize_channel_outbound(
               s_roll.id,
               "any-thread",
               roll_us - 5_000
             )

    # ── P2-2: Concurrent deleting conflict inside register_managed_station_with_rollback/4
    #    rolls back BOTH sandbox bind and single-use enroll token in ONE transaction! ──
    s_atom = keypair()

    {:ok, r_atom, _} =
      SalixStore.Stations.admit(tenant_id, group_id, s_atom.id, %{name: "R19 Atom"})

    atom_us = DateTime.to_unix(r_atom.enrolled_at, :microsecond)

    sb_atom_del =
      :crypto.hash(:sha256, "r19-sb-adel-#{SystemsRuntime.Proc.unique_integer([:positive])}")
      |> binary_part(0, 16)
      |> Ecto.UUID.load!()

    sb_atom_new =
      :crypto.hash(:sha256, "r19-sb-anew-#{SystemsRuntime.Proc.unique_integer([:positive])}")
      |> binary_part(0, 16)
      |> Ecto.UUID.load!()

    BridgeForTeams.Repo.insert!(%BridgeForTeams.Schema.CmftSandbox{
      id: sb_atom_del,
      org_id: org_id,
      project_id: proj_id,
      salix_tenant_id: tenant_id,
      salix_group_id: group_id,
      sandbox_name: "r19-adel-#{SystemsRuntime.Proc.unique_integer([:positive])}",
      image: "cmft/default:latest",
      size: "standard",
      state: "deleting",
      desired_state: "deleted",
      station_id: s_atom.id,
      bound_station_enrolled_at_us: atom_us,
      created_at: now,
      updated_at: now
    })

    BridgeForTeams.Repo.insert!(%BridgeForTeams.Schema.CmftSandbox{
      id: sb_atom_new,
      org_id: org_id,
      project_id: proj_id,
      salix_tenant_id: tenant_id,
      salix_group_id: group_id,
      sandbox_name: "r19-anew-#{SystemsRuntime.Proc.unique_integer([:positive])}",
      image: "cmft/default:latest",
      size: "standard",
      state: "provisioning",
      desired_state: "running",
      created_at: now,
      updated_at: now
    })

    tok_atom_id =
      :crypto.hash(:sha256, "r19-tok-atom-#{SystemsRuntime.Proc.unique_integer([:positive])}")
      |> binary_part(0, 16)
      |> Ecto.UUID.load!()

    tok_atom_secret = "r19atomsec#{SystemsRuntime.Proc.unique_integer([:positive])}"

    BridgeForTeams.Repo.insert!(%BridgeForTeams.Schema.CmftEnrollToken{
      id: tok_atom_id,
      org_id: org_id,
      project_id: proj_id,
      sandbox_id: sb_atom_new,
      tenant_id: tenant_id,
      group_id: group_id,
      enroller_user_id: "usr_r19_enroller",
      name: "r19-atom",
      secret_hash: :crypto.hash(:sha256, tok_atom_secret),
      max_uses: 1,
      uses_count: 0,
      expires_at: DateTime.add(now, 3600, :second),
      created_at: now
    })

    # Even bypassing pre-check (simulating concurrent race!), single-TX rollback keeps uses_count == 0!
    assert {:error, :station_deletion_in_progress} =
             BridgeForTeams.Cmft.register_managed_station_with_rollback(
               sb_atom_new,
               s_atom.id,
               atom_us + 5_000,
               enroll_token: %{
                 tenant_id: tenant_id,
                 group_id: group_id,
                 token_id: tok_atom_id,
                 secret: tok_atom_secret
               }
             )

    assert BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftEnrollToken, tok_atom_id).uses_count ==
             0

    # ── P2-3: Crash between BFT commit and CutoverMarkers update recovers exact durable count! ──
    sb_crash =
      :crypto.hash(:sha256, "r19-sb-crash-#{SystemsRuntime.Proc.unique_integer([:positive])}")
      |> binary_part(0, 16)
      |> Ecto.UUID.load!()

    BridgeForTeams.Repo.insert!(%BridgeForTeams.Schema.CmftSandbox{
      id: sb_crash,
      org_id: org_id,
      project_id: proj_id,
      salix_tenant_id: tenant_id,
      salix_group_id: group_id,
      sandbox_name: "r19-crash-#{SystemsRuntime.Proc.unique_integer([:positive])}",
      image: "cmft/default:latest",
      size: "standard",
      state: "running",
      desired_state: "running",
      station_id: keypair().id,
      bound_station_enrolled_at_us: nil,
      created_at: now,
      updated_at: now
    })

    # Simulate BFT committing the clear, then crashing BEFORE CutoverMarkers.page records it:
    assert {:ok, %{processed: 1, durable_cleared_total: durable_n}} =
             BridgeForTeams.Cmft.backfill_bound_station_generations_page(nil, limit: 100)

    assert durable_n >= 1

    assert is_nil(
             BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftSandbox, sb_crash).bound_station_enrolled_at_us
           )

    # CutoverMarkers.page runs on retry (finds 0 new rows, but recovers durable_cleared_total!):
    crash_marker = "r19_p23_crash_marker_#{SystemsRuntime.Proc.unique_integer([:positive])}"

    assert {:ok, %{done: true}} =
             SalixStore.CutoverMarkers.page(crash_marker, fn pos ->
               BridgeForTeams.Cmft.backfill_bound_station_generations_page(pos, limit: 100)
             end)

    assert SalixStore.CutoverMarkers.get(crash_marker)["processed"] == durable_n
  end

  test "Round 20: P1-1 transient unavailable closes 1011 not 4004, P2-1 older-gen :replaced ignored",
       ctx do
    ws = ctx.workspace
    tenant_id = ws.salix_tenant_id
    group_id = ws.salix_group_id
    station_id = keypair().id

    {:ok, active, _} =
      SalixStore.Stations.admit(tenant_id, group_id, station_id, %{name: "r20-mac"})

    enrolled_at_us = DateTime.to_unix(active.enrolled_at, :microsecond)

    sock_state = %{
      station_id: station_id,
      origin: @origin,
      version: "1.0.0",
      enrolled_at_us: enrolled_at_us,
      connected: true,
      group_id: group_id,
      window_topic: nil,
      last_frame: nil,
      last_heard: SystemsClock.monotonic_time(:millisecond),
      tools: %{},
      channels: %{},
      reach: nil
    }

    # P2-1: Delayed :replaced broadcast from an older generation is ignored;
    # same or newer generation closes with 4000 "replaced".
    other_pid = :erlang.list_to_pid(~c"<0.999999.0>")

    assert {:ok, ^sock_state} =
             CommaWeb.StationSocket.handle_info(
               {:comma_station, :replaced, other_pid, enrolled_at_us - 10},
               sock_state
             )

    assert {:stop, :normal, {4000, "replaced"}, ^sock_state} =
             CommaWeb.StationSocket.handle_info(
               {:comma_station, :replaced, other_pid, enrolled_at_us},
               sock_state
             )

    # P1-1: Transient stations_unavailable (signing KEK unconfigured OR wrong KEK decrypt error)
    # MUST close with retryable 1011 "stations_unavailable", NEVER 4004 "station_removed".
    # Provision an active signing key under the valid KEK first so Case B tests real decrypt failure.
    assert {:ok, _} = SalixStore.Stations.SigningKeys.signer()

    prev_salix_stations = SystemsRuntime.get_env(:salix_store, :stations, nil)
    prev_sub_key = SystemsRuntime.get_env(:salix_agent, :subscription_storage_key, nil)

    try do
      # Case A: Signing KEK unavailable -> Config.enabled?() == false
      SystemsRuntime.put_env(:salix_store, :stations, [])
      SystemsRuntime.delete_env(:salix_agent, :subscription_storage_key)

      assert {:stop, :normal, {1011, "stations_unavailable"}, %{connected: false}} =
               CommaWeb.StationSocket.init(%{
                 station_id: station_id,
                 origin: @origin,
                 version: "1.0.0",
                 enrolled_at_us: enrolled_at_us
               })

      assert {:stop, :normal, {1011, "stations_unavailable"}, ^sock_state} =
               CommaWeb.StationSocket.handle_info({:comma_station, :changed}, sock_state)

      # Case B: Config.enabled?() == true, but SigningKeys.signer() fails to decrypt active key
      wrong_kek = :binary.copy(<<0x5A>>, 32)
      SystemsRuntime.put_env(:salix_store, :stations, kek: wrong_kek)

      assert {:stop, :normal, {1011, "stations_unavailable"}, ^sock_state} =
               CommaWeb.StationSocket.handle_info({:comma_station, :changed}, sock_state)
    after
      if is_nil(prev_salix_stations),
        do: SystemsRuntime.delete_env(:salix_store, :stations),
        else: SystemsRuntime.put_env(:salix_store, :stations, prev_salix_stations)

      if is_nil(prev_sub_key),
        do: SystemsRuntime.delete_env(:salix_agent, :subscription_storage_key),
        else: SystemsRuntime.put_env(:salix_agent, :subscription_storage_key, prev_sub_key)
    end

    # Genuine removal still closes with 4004 "station_removed".
    :ok = SalixStore.Stations.remove(tenant_id, group_id, station_id)

    assert {:stop, :normal, {4004, "station_removed"}, ^sock_state} =
             CommaWeb.StationSocket.handle_info({:comma_station, :changed}, sock_state)
  end

  test "Round 20: P1-2 two-layer gate, no-BFT to BFT upgrade, rollback close, legacy peer fence, P1-3 in-flight old Comma preserves station",
       ctx do
    prev_deployed = SystemsRuntime.get_env(:comma, :deployed_subsystems, nil)
    prev_bft_repo = SystemsRuntime.get_env(:comma_core, :cmft_control_bft_repo, nil)
    prev_bft_peer = SystemsRuntime.get_env(:comma, :group_ownership_markers_bft_peer_fn, nil)

    prev_peers_probe =
      SystemsRuntime.get_env(:bridge_for_teams_core, :cmft_connected_peers_probe_fn, nil)

    try do
      SalixStore.Repo.query!(
        "DELETE FROM salix_cutover_markers WHERE name IN ('group_ownership_markers_bft_v1', 'cmft_generation_protocol_v1')"
      )

      SystemsRuntime.put_env(:comma, :deployed_subsystems, [:comma_product, :salix])
      SystemsRuntime.put_env(:comma_core, :cmft_control_bft_repo, :r20_absent_bft_repo)
      SystemsRuntime.put_env(:comma, :group_ownership_markers_bft_peer_fn, fn -> nil end)

      # Drain any pages of cmft_sandboxes so backfill reaches done: true deterministically
      drain_bft_backfill = fn drain ->
        case Comma.Release.backfill_group_ownership_markers_local_page(:bridge_for_teams) do
          {:ok, %{done: true}} -> :ok
          {:ok, %{done: false}} -> drain.(drain)
          other -> flunk("unexpected backfill page result: #{inspect(other)}")
        end
      end

      assert :ok = drain_bft_backfill.(drain_bft_backfill)

      bft_ev = SalixStore.CutoverMarkers.get("group_ownership_markers_bft_v1")
      assert bft_ev["phase"] == "skipped_not_deployed"
      refute SalixStore.CutoverMarkers.completed_cleanly?("group_ownership_markers_bft_v1")
      refute BridgeForTeams.Cmft.cmft_generation_gate_open?()
      assert {:ok, :skipped_not_deployed} = Comma.Release.activate_cmft_generation_protocol([])

      # Later adding :bridge_for_teams re-evaluates skipped_not_deployed and refuses activation
      # until real BFT backfill completes!
      SystemsRuntime.put_env(:comma, :deployed_subsystems, [
        :comma_product,
        :bridge_for_teams,
        :salix
      ])

      assert {:error, :bft_backfill_incomplete} =
               Comma.Release.activate_cmft_generation_protocol([])

      # Restore real BFT repo and run real backfill -> now phase == "complete"
      if is_nil(prev_bft_repo),
        do: SystemsRuntime.delete_env(:comma_core, :cmft_control_bft_repo),
        else: SystemsRuntime.put_env(:comma_core, :cmft_control_bft_repo, prev_bft_repo)

      drain_bft_backfill = fn drain ->
        case Comma.Release.backfill_group_ownership_markers_local_page(:bridge_for_teams) do
          {:ok, %{done: true}} -> :ok
          {:ok, %{done: false}} -> drain.(drain)
          other -> flunk("unexpected backfill page result: #{inspect(other)}")
        end
      end

      assert :ok = drain_bft_backfill.(drain_bft_backfill)

      assert SalixStore.CutoverMarkers.completed_cleanly?("group_ownership_markers_bft_v1")
      # Still closed until cmft_generation_protocol_v1 is explicitly activated!
      refute BridgeForTeams.Cmft.cmft_generation_gate_open?()

      # Legacy BEAM peer connected -> activation refused and gate stays closed!
      SystemsRuntime.put_env(
        :bridge_for_teams_core,
        :cmft_connected_peers_probe_fn,
        fn -> false end
      )

      assert {:error, :legacy_comma_writer_connected} =
               Comma.Release.activate_cmft_generation_protocol(["comma-0"])

      refute BridgeForTeams.Cmft.cmft_generation_gate_open?()

      # All peers upgraded -> activation opens gate; rollback deactivation immediately closes it!
      SystemsRuntime.put_env(
        :bridge_for_teams_core,
        :cmft_connected_peers_probe_fn,
        fn -> true end
      )

      assert {:ok, :activated} =
               Comma.Release.activate_cmft_generation_protocol(["comma-0", "comma-1"])

      assert BridgeForTeams.Cmft.cmft_generation_gate_open?()

      # Partial manual rollback of a single BEAM peer immediately closes gate even with marker active!
      SystemsRuntime.put_env(
        :bridge_for_teams_core,
        :cmft_connected_peers_probe_fn,
        fn -> false end
      )

      refute BridgeForTeams.Cmft.cmft_generation_gate_open?()

      # Explicit rollback deactivation closes cmft_generation_protocol_v1 marker!
      SystemsRuntime.put_env(
        :bridge_for_teams_core,
        :cmft_connected_peers_probe_fn,
        fn -> true end
      )

      assert :ok = Comma.Release.deactivate_cmft_generation_protocol()
      refute BridgeForTeams.Cmft.cmft_generation_gate_open?()

      # 2. P1-3: In-flight old main Comma request straddling BFT cutover (gate closed):
      # Old BFT already consumed token, old Comma admitted station, then calls legacy 2-arg
      # register_managed_station/2 on NEW BFT. Old Comma's error handler runs Roster.remove on error.
      ws = ctx.workspace
      tenant_id = ws.salix_tenant_id
      group_id = ws.salix_group_id
      station_id = keypair().id
      now_dt = SystemsClock.timestamp(:utc_datetime_usec)

      {:ok, existing_row, _} =
        SalixStore.Stations.admit(tenant_id, group_id, station_id, %{name: "r20-existing-mac"})

      existing_us = DateTime.to_unix(existing_row.enrolled_at, :microsecond)

      # Seed a Task index entry proving Task/Stats indexes survive!
      now_ms = SystemsClock.system_time(:millisecond)

      SalixStore.Repo.query!(
        """
        INSERT INTO salix_station_task_index (station_id, thread, tenant_id, group_id, task, title, created_by, status, created_at, last_activity_at, rev, inserted_at, updated_at)
        VALUES ($1, $2, $3, $4, 'r20-task-preserve', 'R20 Preserve Task', 'r20-user', 'in_progress', $5, $5, 1, $6, $6)
        """,
        [station_id, "r20-thread-preserve", tenant_id, group_id, now_ms, now_dt]
      )

      uniq = SystemsRuntime.Proc.unique_integer([:positive])

      org_id =
        :crypto.hash(:sha256, "r20-p13-org-#{uniq}") |> binary_part(0, 16) |> Ecto.UUID.load!()

      proj_id =
        :crypto.hash(:sha256, "r20-p13-proj-#{uniq}") |> binary_part(0, 16) |> Ecto.UUID.load!()

      sbx_id =
        :crypto.hash(:sha256, "r20-p13-sbx-#{uniq}") |> binary_part(0, 16) |> Ecto.UUID.load!()

      BridgeForTeams.Repo.insert!(%BridgeForTeams.Schema.Organization{
        id: org_id,
        name: "R20 P1-3 Org",
        slug: "r20-p13-org-#{uniq}",
        billing_account_id: "ba_r20_p13_#{uniq}",
        salix_tenant_id: tenant_id,
        status: "active"
      })

      BridgeForTeams.Repo.insert_all("projects", [
        %{
          id: Ecto.UUID.dump!(proj_id),
          org_id: Ecto.UUID.dump!(org_id),
          name: "R20 P1-3 Proj",
          slug: "r20-p13-proj-#{uniq}",
          salix_group_id: group_id,
          execution_mode: "cmft",
          status: "active",
          created_at: now_dt,
          updated_at: now_dt
        }
      ])

      BridgeForTeams.Repo.insert!(%BridgeForTeams.Schema.CmftSandbox{
        id: sbx_id,
        org_id: org_id,
        project_id: proj_id,
        salix_tenant_id: tenant_id,
        salix_group_id: group_id,
        sandbox_name: "r20-p13-#{uniq}",
        image: "stillfail-station-pion:latest",
        state: "provisioning",
        desired_state: "running"
      })

      # Exact old main Comma (49223ba235) compensation handler after Roster.admit:
      old_comma_result =
        case BridgeForTeams.Cmft.register_managed_station(sbx_id, station_id) do
          :ok ->
            {:ok, existing_row}

          {:error, reason} ->
            _ = SalixStore.Stations.remove(tenant_id, group_id, station_id)
            {:error, reason}
        end

      assert {:ok, _} = old_comma_result
      # Station and Task index MUST still exist!
      assert {:ok, _still_active} = SalixStore.Stations.active_station(station_id)

      %{rows: [[idx_count]]} =
        SalixStore.Repo.query!(
          "SELECT COUNT(*) FROM salix_station_task_index WHERE station_id = $1 AND thread = $2",
          [station_id, "r20-thread-preserve"]
        )

      assert idx_count == 1

      # Binding MUST remain unstamped (bound_station_enrolled_at_us == nil) with ZERO CMFT privilege!
      sbx_after = BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftSandbox, sbx_id)
      assert sbx_after.station_id == station_id
      assert is_nil(sbx_after.bound_station_enrolled_at_us)
      assert :not_managed = BridgeForTeams.Cmft.managed_profiles_frame(station_id, existing_us)

      assert :not_managed =
               BridgeForTeams.Cmft.managed_mcp_servers_frame(station_id, @origin, existing_us)

      assert [] = BridgeForTeams.Cmft.eligible_station_ids(proj_id, [station_id])
    after
      if is_nil(prev_deployed),
        do: SystemsRuntime.delete_env(:comma, :deployed_subsystems),
        else: SystemsRuntime.put_env(:comma, :deployed_subsystems, prev_deployed)

      if is_nil(prev_bft_repo),
        do: SystemsRuntime.delete_env(:comma_core, :cmft_control_bft_repo),
        else: SystemsRuntime.put_env(:comma_core, :cmft_control_bft_repo, prev_bft_repo)

      if is_nil(prev_bft_peer),
        do: SystemsRuntime.delete_env(:comma, :group_ownership_markers_bft_peer_fn),
        else: SystemsRuntime.put_env(:comma, :group_ownership_markers_bft_peer_fn, prev_bft_peer)

      if is_nil(prev_peers_probe),
        do: SystemsRuntime.delete_env(:bridge_for_teams_core, :cmft_connected_peers_probe_fn),
        else:
          SystemsRuntime.put_env(
            :bridge_for_teams_core,
            :cmft_connected_peers_probe_fn,
            prev_peers_probe
          )

      SalixStore.CutoverMarkers.record("group_ownership_markers_bft_v1", %{
        "phase" => "complete",
        "processed" => 0,
        "failed" => 0
      })

      SalixStore.CutoverMarkers.record("cmft_generation_protocol_v1", %{
        "phase" => "complete",
        "failed" => 0,
        "protocol_version" => 1
      })
    end
  end

  test "Round 20: P2-2 bidirectional account status guard, P2-3 connector failure refunds invite token, P2-4 crash-safe backfill counter",
       _ctx do
    uniq = SystemsRuntime.Proc.unique_integer([:positive])
    now_dt = SystemsClock.timestamp(:utc_datetime_usec)
    tenant_id = "r20-p2-tenant-#{uniq}"
    group_id = "r20-p2-group-#{uniq}"

    org_id =
      :crypto.hash(:sha256, "r20-p2-org-#{uniq}") |> binary_part(0, 16) |> Ecto.UUID.load!()

    proj_id =
      :crypto.hash(:sha256, "r20-p2-proj-#{uniq}") |> binary_part(0, 16) |> Ecto.UUID.load!()

    sbx_a_id =
      :crypto.hash(:sha256, "r20-p2-sbxa-#{uniq}") |> binary_part(0, 16) |> Ecto.UUID.load!()

    sbx_b_id =
      :crypto.hash(:sha256, "r20-p2-sbxb-#{uniq}") |> binary_part(0, 16) |> Ecto.UUID.load!()

    BridgeForTeams.Repo.insert!(%BridgeForTeams.Schema.Organization{
      id: org_id,
      name: "R20 P2 Org",
      slug: "r20-p2-org-#{uniq}",
      billing_account_id: "ba_r20_p2_#{uniq}",
      salix_tenant_id: tenant_id,
      status: "active"
    })

    BridgeForTeams.Repo.insert_all("projects", [
      %{
        id: Ecto.UUID.dump!(proj_id),
        org_id: Ecto.UUID.dump!(org_id),
        name: "R20 P2 Proj",
        slug: "r20-p2-proj-#{uniq}",
        salix_group_id: group_id,
        execution_mode: "cmft",
        status: "active",
        created_at: now_dt,
        updated_at: now_dt
      }
    ])

    BridgeForTeams.Repo.insert!(%BridgeForTeams.Schema.CmftSandbox{
      id: sbx_a_id,
      org_id: org_id,
      project_id: proj_id,
      salix_tenant_id: tenant_id,
      salix_group_id: group_id,
      sandbox_name: "r20-sbx-a-#{uniq}",
      image: "stillfail-station-pion:latest",
      state: "running",
      desired_state: "running",
      station_id: "st-r20-a-#{uniq}",
      bound_station_enrolled_at_us: 200
    })

    BridgeForTeams.Repo.insert!(%BridgeForTeams.Schema.CmftSandbox{
      id: sbx_b_id,
      org_id: org_id,
      project_id: proj_id,
      salix_tenant_id: tenant_id,
      salix_group_id: group_id,
      sandbox_name: "r20-sbx-b-#{uniq}",
      image: "stillfail-station-pion:latest",
      state: "running",
      desired_state: "running",
      station_id: "st-r20-b-#{uniq}",
      bound_station_enrolled_at_us: 100
    })

    pool_tid = SalixStore.Ids.cmft_pool_tenant_id()

    {:ok, pool} =
      BridgeForTeams.Cmft.Subscriptions.create_pool(%{
        "tenant_id" => tenant_id,
        "name" => "R20 Pool #{uniq}",
        "provider" => "anthropic"
      })

    {:ok, created_acct} =
      BridgeForTeams.Cmft.Subscriptions.add_account(pool["id"], %{
        "sandbox_id" => sbx_a_id,
        "provider" => "anthropic",
        "credential" => "api_key",
        "api_key" => "sk-ant-r20-p22-#{uniq}",
        "label" => "R20 Pool Account"
      })

    acct_id = created_acct["id"]

    # Station A (binding_rev 20) reports error + rate limit
    future_rl = SystemsClock.system_time(:millisecond) + 600_000

    :ok =
      SalixAgent.CmftProfiles.record_profiles_status(
        sbx_a_id,
        [%{"id" => acct_id, "error" => "quota_exhausted", "rate_limit_until_ms" => future_rl}],
        20
      )

    {:ok, row_err} = SalixAgent.SubscriptionStore.get(pool_tid, acct_id)
    assert row_err["status"] == "error"
    assert row_err["cmft_status_binding_seq"] == 20

    # Reassign account to Sandbox B (binding_seq 0 < 20)
    {:ok, _serialized, _affected} = SalixAgent.CmftProfiles.assign_account(acct_id, sbx_b_id)

    sbx_b_seq1 =
      BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftSandbox, sbx_b_id).binding_seq

    # Station B (binding_seq 0) recovery report MUST be accepted after cross-sandbox reassignment!
    :ok =
      SalixAgent.CmftProfiles.record_profiles_status(
        sbx_b_id,
        [%{"id" => acct_id, "error" => nil, "rate_limit_until_ms" => nil}],
        {sbx_b_seq1, 1}
      )

    {:ok, row_recovered} = SalixAgent.SubscriptionStore.get(pool_tid, acct_id)
    assert row_recovered["status"] == "ok"
    assert is_nil(row_recovered["cmft_last_error"])
    assert row_recovered["cmft_status_binding_seq"] == sbx_b_seq1

    {:ok, counts} =
      SalixAgent.CmftProfiles.usable_account_counts_by_sandbox(
        [sbx_b_id],
        SystemsClock.system_time(:millisecond)
      )

    assert counts[String.downcase(sbx_b_id)] == 1

    # Reverse direction: Sandbox B re-binds to Station B gen 300 -> BFT bumps binding_seq;
    # fetching the new station's initial managed_profiles frame advances `cmft_status_binding_seq`,
    # rejecting delayed RPCs from the old binding BEFORE gen 300 sends any status report!
    {:ok, snap_rebind} =
      BridgeForTeams.Cmft.register_managed_station_with_rollback(
        sbx_b_id,
        "st-r20-b-#{uniq}",
        300
      )

    seq_after_b300 = snap_rebind.target.applied_binding_seq
    assert seq_after_b300 > sbx_b_seq1

    assert {:ok, %{"revision" => 1}} =
             SalixAgent.CmftProfiles.build_managed_profiles_frame(sbx_b_id, 1, seq_after_b300)

    :ok =
      SalixAgent.CmftProfiles.record_profiles_status(
        sbx_b_id,
        [%{"id" => acct_id, "error" => "stale_seq_error"}],
        {sbx_b_seq1, 1}
      )

    {:ok, row_after_stale} = SalixAgent.SubscriptionStore.get(pool_tid, acct_id)
    assert row_after_stale["status"] == "ok"
    assert row_after_stale["cmft_status_binding_seq"] == seq_after_b300

    # Re-bind Sandbox B to a DIFFERENT station (st-r20-c, gen 50 < 300):
    # binding_seq increases monotonically -> delayed RPC from seq_after_b300 is rejected
    # while fresh report at seq_after_c is accepted even though gen 50 < 300!
    {:ok, snap_rebind_c} =
      BridgeForTeams.Cmft.register_managed_station_with_rollback(sbx_b_id, "st-r20-c-#{uniq}", 50)

    seq_after_c = snap_rebind_c.target.applied_binding_seq
    assert seq_after_c > seq_after_b300

    assert {:ok, %{"revision" => 1}} =
             SalixAgent.CmftProfiles.build_managed_profiles_frame(sbx_b_id, 1, seq_after_c)

    :ok =
      SalixAgent.CmftProfiles.record_profiles_status(
        sbx_b_id,
        [%{"id" => acct_id, "error" => "stale_station_b_error"}],
        {seq_after_b300, 1}
      )

    {:ok, row_after_stale_b} = SalixAgent.SubscriptionStore.get(pool_tid, acct_id)
    assert row_after_stale_b["status"] == "ok"

    :ok =
      SalixAgent.CmftProfiles.record_profiles_status(
        sbx_b_id,
        [%{"id" => acct_id, "error" => "fresh_station_c_error"}],
        {seq_after_c, 1}
      )

    {:ok, row_after_c} = SalixAgent.SubscriptionStore.get(pool_tid, acct_id)
    assert row_after_c["status"] == "error"
    assert row_after_c["cmft_last_error"] == "fresh_station_c_error"
    assert row_after_c["cmft_status_binding_seq"] == seq_after_c

    # ── P2-3: Connector mint failure restores sandbox AND atomically refunds single-use invite token ──
    sbx_p23_id =
      :crypto.hash(:sha256, "r20-p23-sbx-#{uniq}") |> binary_part(0, 16) |> Ecto.UUID.load!()

    tok_p23_id =
      :crypto.hash(:sha256, "r20-p23-tok-#{uniq}") |> binary_part(0, 16) |> Ecto.UUID.load!()

    tok_p23_secret = "r20-p23-secret"
    tok_p23_hash = :crypto.hash(:sha256, tok_p23_secret)

    BridgeForTeams.Repo.insert!(%BridgeForTeams.Schema.CmftSandbox{
      id: sbx_p23_id,
      org_id: org_id,
      project_id: proj_id,
      salix_tenant_id: tenant_id,
      salix_group_id: group_id,
      sandbox_name: "r20-p23-#{uniq}",
      image: "stillfail-station-pion:latest",
      state: "provisioning",
      desired_state: "running"
    })

    BridgeForTeams.Repo.insert!(%BridgeForTeams.Schema.CmftEnrollToken{
      id: tok_p23_id,
      org_id: org_id,
      project_id: proj_id,
      sandbox_id: sbx_p23_id,
      tenant_id: tenant_id,
      group_id: group_id,
      enroller_user_id: "r20-enroller",
      name: "r20-p23-box",
      secret_hash: tok_p23_hash,
      max_uses: 1,
      uses_count: 0,
      expires_at: DateTime.add(now_dt, 3600, :second)
    })

    enroll_opt = %{
      tenant_id: tenant_id,
      group_id: group_id,
      token_id: tok_p23_id,
      secret: tok_p23_secret
    }

    assert {:ok, snap_p23} =
             BridgeForTeams.Cmft.register_managed_station_with_rollback(
               sbx_p23_id,
               "st-r20-p23-#{uniq}",
               123_456,
               enroll_token: enroll_opt
             )

    assert BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftEnrollToken, tok_p23_id).uses_count ==
             1

    # Simulate downstream Connector mint failure -> restore_managed_station refunds invite token!
    assert :ok = BridgeForTeams.Cmft.restore_managed_station(snap_p23)

    assert BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftEnrollToken, tok_p23_id).uses_count ==
             0

    assert is_nil(
             BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftSandbox, sbx_p23_id).station_id
           )

    # Idempotency: calling restore_managed_station a second time never underflows/double-refunds.
    assert :ok = BridgeForTeams.Cmft.restore_managed_station(snap_p23)

    assert BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftEnrollToken, tok_p23_id).uses_count ==
             0

    # Retrying the EXACT same single-use invite token succeeds!
    assert {:ok, _snap_retry} =
             BridgeForTeams.Cmft.register_managed_station_with_rollback(
               sbx_p23_id,
               "st-r20-p23-#{uniq}",
               123_457,
               enroll_token: enroll_opt
             )

    assert BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftEnrollToken, tok_p23_id).uses_count ==
             1

    # ── P2-4: Crash-safe backfill cleared counter survives subsequent delete AND re-bind ──
    sbx_del_id =
      :crypto.hash(:sha256, "r20-p24-del-#{uniq}") |> binary_part(0, 16) |> Ecto.UUID.load!()

    sbx_rebind_id =
      :crypto.hash(:sha256, "r20-p24-reb-#{uniq}") |> binary_part(0, 16) |> Ecto.UUID.load!()

    for {id, tag, st_id} <- [
          {sbx_del_id, "del", "st-r20-orphan-del-#{uniq}"},
          {sbx_rebind_id, "reb", "st-r20-orphan-reb-#{uniq}"}
        ] do
      BridgeForTeams.Repo.insert!(%BridgeForTeams.Schema.CmftSandbox{
        id: id,
        org_id: org_id,
        project_id: proj_id,
        salix_tenant_id: tenant_id,
        salix_group_id: group_id,
        sandbox_name: "r20-p24-#{tag}-#{uniq}",
        image: "stillfail-station-pion:latest",
        state: "running",
        desired_state: "running",
        station_id: st_id,
        bound_station_enrolled_at_us: nil
      })
    end

    try do
      BridgeForTeams.Repo.query!(
        "DELETE FROM cmft_release_counters WHERE name = 'group_ownership_markers_bft_v1_cleared'"
      )

      SalixStore.Repo.query!(
        "DELETE FROM salix_cutover_markers WHERE name = 'group_ownership_markers_bft_v1'"
      )

      # Step 1: BFT commits clear + counter increment, then process crashes BEFORE Salix records marker!
      assert {:ok, %{cleared: cleared_now, durable_cleared_total: durable_after_clear}} =
               BridgeForTeams.Cmft.backfill_bound_station_generations_page(nil, limit: 100)

      assert cleared_now >= 2
      assert durable_after_clear == cleared_now

      # Step 2: Before retry, one cleared sandbox is DELETED and the other is RE-BOUND!
      BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftSandbox, sbx_del_id)
      |> BridgeForTeams.Schema.CmftSandbox.changeset(%{
        state: "deleted",
        desired_state: "deleted"
      })
      |> BridgeForTeams.Repo.update!()

      BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftSandbox, sbx_rebind_id)
      |> BridgeForTeams.Schema.CmftSandbox.changeset(%{
        station_id: "st-r20-rebound-live-#{uniq}",
        bound_station_enrolled_at_us: 999_999
      })
      |> BridgeForTeams.Repo.update!()

      # Step 3: Retry CutoverMarkers.page -> MUST still account for all cleared rows via immutable counter!
      assert {:ok, %{done: true}} =
               SalixStore.CutoverMarkers.page(
                 "group_ownership_markers_bft_v1",
                 fn pos ->
                   BridgeForTeams.Cmft.backfill_bound_station_generations_page(pos, limit: 100)
                 end
               )

      ev = SalixStore.CutoverMarkers.get("group_ownership_markers_bft_v1")
      assert ev["phase"] == "complete"
      assert ev["processed"] == durable_after_clear
    after
      SalixStore.CutoverMarkers.record("group_ownership_markers_bft_v1", %{
        "phase" => "complete",
        "processed" => 0,
        "failed" => 0
      })
    end
  end

  test "Round 21: P1-1 deleting/unavailable in-flight, P1-2 deactivate raises, P1-4 BFT remove/re-add resets, P1-5 FIFO dual-emit :replaced, P2-1 sync_sandbox+restore, P2-2 ordinary rollback status, P2-4 counter read error" do
    uniq = SystemsRuntime.Proc.unique_integer([:positive])
    tenant_id = "t-r21-#{uniq}"
    group_id = "g-r21-#{uniq}"
    now_dt = SystemsClock.timestamp(:utc_datetime_usec)
    org_id = :crypto.hash(:sha256, "r21-org-#{uniq}") |> binary_part(0, 16) |> Ecto.UUID.load!()
    proj_id = :crypto.hash(:sha256, "r21-proj-#{uniq}") |> binary_part(0, 16) |> Ecto.UUID.load!()

    on_exit(fn ->
      delete_cmft_org!(org_id)
    end)

    BridgeForTeams.Repo.insert!(%BridgeForTeams.Schema.Organization{
      id: org_id,
      name: "R21 Org #{uniq}",
      slug: "r21-org-#{uniq}",
      billing_account_id: "ba_cmft_del_#{SystemsRuntime.Proc.unique_integer([:positive])}",
      salix_tenant_id: tenant_id,
      status: "active"
    })

    BridgeForTeams.Repo.insert_all("projects", [
      %{
        id: Ecto.UUID.dump!(proj_id),
        org_id: Ecto.UUID.dump!(org_id),
        name: "R21 Proj #{uniq}",
        slug: "r21-proj-#{uniq}",
        salix_group_id: group_id,
        execution_mode: "cmft",
        status: "active",
        created_at: now_dt,
        updated_at: now_dt
      }
    ])

    SalixStore.CutoverMarkers.record("group_ownership_markers_bft_v1", %{
      "phase" => "complete",
      "failed" => 0
    })

    SalixStore.CutoverMarkers.record("cmft_generation_protocol_v1", %{
      "phase" => "complete",
      "failed" => 0
    })

    # ── P1-1: Legacy main in-flight register_managed_station/2 during pre-cutover window
    #    MUST NOT return error (which would trigger old Comma's Roster.remove) when target
    #    sandbox enters "deleting" OR when Salix roster is unreadable, AND grants zero CMFT privilege.
    station_p11 = keypair().id

    {:ok, admitted_p11, _} =
      SalixStore.Stations.admit(tenant_id, group_id, station_p11, %{name: "R21 P1-1"})

    now_p11 = SystemsClock.timestamp(:utc_datetime_usec)

    SalixStore.Repo.query!(
      """
      INSERT INTO salix_station_task_index (station_id, thread, tenant_id, group_id, task, title, created_by, status, created_at, last_activity_at, rev, inserted_at, updated_at)
      VALUES ($1, $2, $3, $4, 'r20-task-preserve', 'R20 Preserve Task', 'r20-user', 'in_progress', $5, $5, 1, $6, $6)
      """,
      [
        station_p11,
        "th-r21-#{uniq}",
        tenant_id,
        group_id,
        SystemsClock.system_time(:millisecond),
        now_p11
      ]
    )

    sbx_deleting_id =
      :crypto.hash(:sha256, "r21-del-sbx-#{uniq}") |> binary_part(0, 16) |> Ecto.UUID.load!()

    BridgeForTeams.Repo.insert!(%BridgeForTeams.Schema.CmftSandbox{
      id: sbx_deleting_id,
      org_id: org_id,
      project_id: proj_id,
      salix_tenant_id: tenant_id,
      salix_group_id: group_id,
      sandbox_name: "r21-del-#{uniq}",
      state: "deleting",
      profile_revision: 1
    })

    sbx_active_id =
      :crypto.hash(:sha256, "r21-act-sbx-#{uniq}") |> binary_part(0, 16) |> Ecto.UUID.load!()

    BridgeForTeams.Repo.insert!(%BridgeForTeams.Schema.CmftSandbox{
      id: sbx_active_id,
      org_id: org_id,
      project_id: proj_id,
      salix_tenant_id: tenant_id,
      salix_group_id: group_id,
      sandbox_name: "r21-act-#{uniq}",
      state: "provisioning",
      profile_revision: 1
    })

    # Pre-cutover window (protocol gate closed)
    SalixStore.CutoverMarkers.record("cmft_generation_protocol_v1", %{
      "phase" => "closed",
      "failed" => 0
    })

    try do
      # Case A: target sandbox is "deleting" -> returns :ok (no Roster.remove!) and does NOT bind
      assert :ok == BridgeForTeams.Cmft.register_managed_station(sbx_deleting_id, station_p11)
      del_row = BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftSandbox, sbx_deleting_id)
      assert del_row.state == "deleting"
      assert is_nil(del_row.station_id)
      assert is_nil(del_row.bound_station_enrolled_at_us)

      # Case B: active target even without any salix_stations read -> returns :ok, writes nil gen (zero CMFT privilege)
      assert :ok == BridgeForTeams.Cmft.register_managed_station(sbx_active_id, station_p11)
      act_row = BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftSandbox, sbx_active_id)
      assert act_row.station_id == station_p11
      assert is_nil(act_row.bound_station_enrolled_at_us)

      # Existing station and its Task index are completely untouched
      assert {:ok, %{removed_at: nil}} = SalixStore.Stations.get_roster_row(station_p11)

      assert %{rows: [[1]]} =
               SalixStore.Repo.query!(
                 "SELECT COUNT(*) FROM salix_station_task_index WHERE station_id = $1",
                 [station_p11]
               )

      # Zero CMFT privilege while bound_station_enrolled_at_us is nil
      assert {:error, _} =
               BridgeForTeams.Cmft.verify_managed_station(
                 station_p11,
                 DateTime.to_unix(admitted_p11.enrolled_at, :microsecond)
               )
    after
      SalixStore.CutoverMarkers.record("cmft_generation_protocol_v1", %{
        "phase" => "complete",
        "failed" => 0
      })
    end

    # ── P1-2: deactivate_cmft_generation_protocol_rpc MUST raise if SalixStore is unavailable ──
    orig_salix_repo = SystemsRuntime.get_env(:comma, :salix_store_repo_process, nil)

    try do
      SystemsRuntime.put_env(:comma, :salix_store_repo_process, :r21_missing_salix_repo)

      assert_raise RuntimeError, ~r/salix_store_unavailable/, fn ->
        Comma.Release.deactivate_cmft_generation_protocol_rpc()
      end
    after
      if is_nil(orig_salix_repo),
        do: SystemsRuntime.delete_env(:comma, :salix_store_repo_process),
        else: SystemsRuntime.put_env(:comma, :salix_store_repo_process, orig_salix_repo)
    end

    # Verify happy path emits {"activated":false} and closes marker
    io_deact =
      ExUnit.CaptureIO.capture_io(fn ->
        assert :ok == Comma.Release.deactivate_cmft_generation_protocol_rpc()
      end)

    assert io_deact =~ ~s(COMMA_CMFT_PROTOCOL_DEACTIVATE:{"activated":false})
    refute SalixStore.CutoverMarkers.completed_cleanly?("cmft_generation_protocol_v1")

    # Restore complete marker for subsequent checks
    SalixStore.CutoverMarkers.record("cmft_generation_protocol_v1", %{
      "phase" => "complete",
      "failed" => 0
    })

    # ── P1-4: Removing BFT resets BOTH group_ownership_markers_bft_v1 AND cmft_generation_protocol_v1
    #    to `skipped_not_deployed` so re-adding BFT runs fresh backfill & requires fresh activation! ──
    orig_enabled = SystemsRuntime.get_env(:comma, :enabled_subsystems, nil)
    orig_deployed = SystemsRuntime.get_env(:comma, :deployed_subsystems, nil)

    try do
      # Confirm probe exports deployed_subsystems
      SystemsRuntime.put_env(:comma, :enabled_subsystems, [
        :comma_product,
        :bridge_for_teams,
        :salix
      ])

      SystemsRuntime.put_env(:comma, :deployed_subsystems, [
        :comma_product,
        :bridge_for_teams,
        :salix
      ])

      probe = Comma.Release.cmft_generation_protocol_probe()
      assert probe.supported == true
      assert probe.comma_product == true
      assert probe.bridge_for_teams == true

      assert Enum.sort(probe.deployed_subsystems) == [
               "bridge_for_teams",
               "comma_product",
               "salix"
             ]

      # Now remove BFT from deployed topology and run group_ownership_markers stage
      SystemsRuntime.put_env(:comma, :enabled_subsystems, [:comma_product, :salix])
      SystemsRuntime.put_env(:comma, :deployed_subsystems, [:comma_product, :salix])

      stage_cursor = Base.encode64(Jason.encode!(%{"stage" => "group_ownership_markers"}))

      _ =
        ExUnit.CaptureIO.capture_io(fn ->
          assert :ok = Comma.Release.transfer_agent_configuration_page(stage_cursor)
        end)

      refute SalixStore.CutoverMarkers.completed_cleanly?("group_ownership_markers_bft_v1")
      refute SalixStore.CutoverMarkers.completed_cleanly?("cmft_generation_protocol_v1")

      assert SalixStore.CutoverMarkers.get("group_ownership_markers_bft_v1")["phase"] ==
               "skipped_not_deployed"

      assert SalixStore.CutoverMarkers.get("cmft_generation_protocol_v1")["phase"] ==
               "skipped_not_deployed"

      # Re-adding BFT MUST fail closed (`cmft_generation_gate_open?() == false`) until backfill+activation!
      SystemsRuntime.put_env(:comma, :enabled_subsystems, [
        :comma_product,
        :bridge_for_teams,
        :salix
      ])

      SystemsRuntime.put_env(:comma, :deployed_subsystems, [
        :comma_product,
        :bridge_for_teams,
        :salix
      ])

      refute BridgeForTeams.Cmft.cmft_generation_gate_open?()
    after
      if is_nil(orig_enabled),
        do: SystemsRuntime.delete_env(:comma, :enabled_subsystems),
        else: SystemsRuntime.put_env(:comma, :enabled_subsystems, orig_enabled)

      if is_nil(orig_deployed),
        do: SystemsRuntime.delete_env(:comma, :deployed_subsystems),
        else: SystemsRuntime.put_env(:comma, :deployed_subsystems, orig_deployed)

      SalixStore.CutoverMarkers.record("group_ownership_markers_bft_v1", %{
        "phase" => "complete",
        "failed" => 0
      })

      SalixStore.CutoverMarkers.record("cmft_generation_protocol_v1", %{
        "phase" => "complete",
        "failed" => 0
      })
    end

    # ── P1-5: FIFO dual-emit `:replaced_v2` + legacy 3-tuple `:replaced` ──
    # 1. Verify Events.station_replaced emits :replaced_v2 FIRST, then 3-tuple :replaced SECOND!
    st_rep = keypair().id
    :ok = SalixStore.Stations.Events.subscribe(SalixStore.Stations.Events.station_topic(st_rep))
    other_pid = spawn(fn -> :ok end)
    :ok = SalixStore.Stations.Events.station_replaced(st_rep, other_pid, 100)
    assert_received {:comma_station, :replaced_v2, ^other_pid, 100}
    assert_received {:comma_station, :replaced, ^other_pid}

    # 2. New StationSocket (gen 200) ignores stale :replaced_v2 (100 < 200) AND its paired 3-tuple :replaced!
    sock_200 = %{station_id: st_rep, enrolled_at_us: 200}

    assert {:ok, sock_200_mid} =
             CommaWeb.StationSocket.handle_info(
               {:comma_station, :replaced_v2, other_pid, 100},
               sock_200
             )

    assert {:ok, sock_200_after} =
             CommaWeb.StationSocket.handle_info(
               {:comma_station, :replaced, other_pid},
               sock_200_mid
             )

    assert sock_200_after.ignored_replaced_pids == %{}

    # 3. Unpaired 3-tuple :replaced from a LIVE legacy node socket closes with 4000,
    #    while a delayed 3-tuple from a DEAD (already-closed) legacy socket is ignored!
    live_legacy_pid =
      spawn(fn ->
        receive do
          :stop -> :ok
        end
      end)

    prev_legacy_fn = SystemsRuntime.get_env(:comma_web, :cmft_legacy_replaced_sender_fn)

    try do
      # 3a. Unpaired 3-tuple :replaced from an upgraded node (local pid) MUST NOT
      #     disconnect a live gen-200 socket (upgraded nodes always send :replaced_v2 first)!
      assert {:ok, ^sock_200_after} =
               CommaWeb.StationSocket.handle_info(
                 {:comma_station, :replaced, live_legacy_pid},
                 sock_200_after
               )

      # 3b. Even pre-cutover with a genuinely live legacy-node pid, if `salix_stations`
      #     has NOT recorded a newer takeover (still-alive stale gen-100 socket whose
      #     delayed 3-tuple arrived after gen-200 connected), our gen-200 socket MUST
      #     stay open!
      SalixStore.Repo.query!(
        "DELETE FROM salix_cutover_markers WHERE name = 'cmft_generation_protocol_v1'",
        []
      )

      SystemsRuntime.put_env(:comma_web, :cmft_legacy_replaced_sender_fn, fn _pid -> true end)

      p23_uniq = SystemsRuntime.Proc.unique_integer([:positive])
      p23_tid = "t-r24-p2-#{p23_uniq}"
      p23_gid = "g-r24-p2-#{p23_uniq}"
      p23_st = keypair().id

      {:ok, admitted_p23, _} =
        SalixStore.Stations.admit(p23_tid, p23_gid, p23_st, %{name: "R24 P2 Socket Station"})

      :ok = SalixStore.Stations.connected(p23_st, "0.3.0")
      {:ok, row_p23} = SalixStore.Stations.get_roster_row(p23_st)
      gen_p23 = DateTime.to_unix(admitted_p23.enrolled_at, :microsecond)
      conn_up_p23 = DateTime.to_unix(row_p23.updated_at, :microsecond)
      conn_ls_p23 = DateTime.to_unix(row_p23.last_seen_at, :microsecond)

      sock_db_200 =
        Map.merge(sock_200_after, %{
          station_id: p23_st,
          enrolled_at_us: gen_p23,
          connected_at_us: conn_up_p23,
          connected_last_seen_us: conn_ls_p23
        })

      # Legacy node broadcasts :replaced BEFORE Stations.connected/2 -> keeps socket & schedules retry 5
      assert {:ok, ^sock_db_200} =
               CommaWeb.StationSocket.handle_info(
                 {:comma_station, :replaced, live_legacy_pid},
                 sock_db_200
               )

      receive do
        {:confirm_legacy_replaced, ^live_legacy_pid, 5} -> :ok
      end

      # Rename advances updated_at ONLY (NOT last_seen_at) -> MUST keep socket open & re-schedule retry 4!
      rename_res = SalixStore.Stations.rename(p23_tid, p23_gid, p23_st, "Renamed R26")

      assert rename_res == :ok or match?({:ok, _}, rename_res) or
               match?(%Postgrex.Result{}, rename_res)

      assert {:ok, ^sock_db_200} =
               CommaWeb.StationSocket.handle_info(
                 {:confirm_legacy_replaced, live_legacy_pid, 5},
                 sock_db_200
               )

      receive do
        {:confirm_legacy_replaced, ^live_legacy_pid, 4} -> :ok
      end

      # Unrelated disconnected/1 advances last_seen_at ONLY (NOT updated_at) -> if we refresh
      # connected_at_us to post-rename updated_at, disconnected/1 alone STILL keeps socket open!
      {:ok, row_after_rename} = SalixStore.Stations.get_roster_row(p23_st)

      sock_db_200_post_rename =
        Map.merge(sock_db_200, %{
          connected_at_us: DateTime.to_unix(row_after_rename.updated_at, :microsecond),
          connected_last_seen_us: conn_ls_p23
        })

      :ok = SalixStore.Stations.disconnected(p23_st)

      assert {:ok, ^sock_db_200_post_rename} =
               CommaWeb.StationSocket.handle_info(
                 {:confirm_legacy_replaced, live_legacy_pid, 4},
                 sock_db_200_post_rename
               )

      # Once the newer legacy socket commits `Stations.connected/2` (advancing BOTH
      # `last_seen_at` AND `updated_at`), bounded retry closes 4000!
      :ok = SalixStore.Stations.connected(p23_st, "0.2.9")

      assert {:stop, :normal, {4000, "replaced"}, ^sock_db_200_post_rename} =
               CommaWeb.StationSocket.handle_info(
                 {:confirm_legacy_replaced, live_legacy_pid, 3},
                 sock_db_200_post_rename
               )

      # 3c. Once cmft_generation_protocol_v1 is active, unpaired 3-tuple is ignored!
      SalixStore.CutoverMarkers.record("cmft_generation_protocol_v1", %{
        "phase" => "complete",
        "failed" => 0
      })

      assert {:ok, ^sock_db_200} =
               CommaWeb.StationSocket.handle_info(
                 {:comma_station, :replaced, live_legacy_pid},
                 sock_db_200
               )

      SalixStore.Repo.query!("DELETE FROM salix_stations WHERE tenant_id = $1", [p23_tid])

      # 4. Same-or-newer :replaced_v2 (200 >= 200) immediately closes with 4000!
      assert {:stop, :normal, {4000, "replaced"}, ^sock_200_after} =
               CommaWeb.StationSocket.handle_info(
                 {:comma_station, :replaced_v2, live_legacy_pid, 200},
                 sock_200_after
               )
    after
      if is_nil(prev_legacy_fn),
        do: SystemsRuntime.delete_env(:comma_web, :cmft_legacy_replaced_sender_fn),
        else: SystemsRuntime.put_env(:comma_web, :cmft_legacy_replaced_sender_fn, prev_legacy_fn)

      send(live_legacy_pid, :stop)
    end

    # Dead legacy pid (delayed stale broadcast after old socket already exited) MUST be ignored!
    dead_legacy_pid = spawn(fn -> :ok end)
    ref_dead = Process.monitor(dead_legacy_pid)

    receive do
      {:DOWN, ^ref_dead, :process, ^dead_legacy_pid, _} -> :ok
    end

    assert {:ok, ^sock_200_after} =
             CommaWeb.StationSocket.handle_info(
               {:comma_station, :replaced, dead_legacy_pid},
               sock_200_after
             )

    # ── P2-1 + P2-2: Concurrent last_synced_at update does NOT block restore_managed_station
    #    or invite refund; ordinary re-enroll rollback preserves status reporting! ──
    sbx_p21_id =
      :crypto.hash(:sha256, "r21-p21-sbx-#{uniq}") |> binary_part(0, 16) |> Ecto.UUID.load!()

    tok_p21_id =
      :crypto.hash(:sha256, "r21-p21-tok-#{uniq}") |> binary_part(0, 16) |> Ecto.UUID.load!()

    tok_p21_secret = "r21-p21-secret"

    BridgeForTeams.Repo.insert!(%BridgeForTeams.Schema.CmftSandbox{
      id: sbx_p21_id,
      org_id: org_id,
      project_id: proj_id,
      salix_tenant_id: tenant_id,
      salix_group_id: group_id,
      sandbox_name: "r21-p21-#{uniq}",
      state: "running",
      station_id: "st-r21-orig-#{uniq}",
      bound_station_enrolled_at_us: 111,
      profile_revision: 5
    })

    BridgeForTeams.Repo.insert!(%BridgeForTeams.Schema.CmftEnrollToken{
      id: tok_p21_id,
      sandbox_id: sbx_p21_id,
      org_id: org_id,
      project_id: proj_id,
      tenant_id: tenant_id,
      group_id: group_id,
      enroller_user_id: "usr_r15_enroller",
      name: "r15-p23",
      secret_hash: :crypto.hash(:sha256, tok_p21_secret),
      max_uses: 1,
      uses_count: 0,
      expires_at: DateTime.add(now_p11, 3600, :second),
      created_at: now_p11
    })

    {:ok, snap_p21} =
      BridgeForTeams.Cmft.register_managed_station_with_rollback(
        sbx_p21_id,
        "st-r21-new-#{uniq}",
        222,
        enroll_token: %{
          tenant_id: tenant_id,
          group_id: group_id,
          token_id: tok_p21_id,
          secret: tok_p21_secret
        }
      )

    # Simulate background sync_sandbox/1 updating last_synced_at BEFORE connector mint fails!
    later_sync = DateTime.add(now_p11, 5, :second)

    BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftSandbox, sbx_p21_id)
    |> Ecto.Changeset.change(last_synced_at: later_sync, updated_at: later_sync)
    |> BridgeForTeams.Repo.update!()

    assert :ok == BridgeForTeams.Cmft.restore_managed_station(snap_p21)
    restored_p21 = BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftSandbox, sbx_p21_id)
    assert restored_p21.station_id == "st-r21-orig-#{uniq}"
    assert restored_p21.bound_station_enrolled_at_us == 111
    assert restored_p21.binding_seq == 2
    # Single-use invite MUST be refunded to 0 despite intervening last_synced_at update!
    assert BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftEnrollToken, tok_p21_id).uses_count ==
             0

    # Calling restore_managed_station a second time is a safe idempotent no-op!
    assert :ok == BridgeForTeams.Cmft.restore_managed_station(snap_p21)

    assert BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftEnrollToken, tok_p21_id).uses_count ==
             0

    # P2-2: Ordinary re-enroll unbind -> rollback -> restored station status report ACCEPTED!
    {:ok, pool_r21} =
      BridgeForTeams.Cmft.Subscriptions.create_pool(%{
        "tenant_id" => tenant_id,
        "name" => "R21 Pool #{uniq}",
        "provider" => "anthropic"
      })

    {:ok, acct_r21} =
      BridgeForTeams.Cmft.Subscriptions.add_account(pool_r21["id"], %{
        "sandbox_id" => sbx_p21_id,
        "provider" => "anthropic",
        "credential" => "api_key",
        "api_key" => "sk-ant-r21-#{uniq}",
        "label" => "R21 Account"
      })

    {:ok, unbind_snap} =
      BridgeForTeams.Cmft.unregister_managed_station_with_rollback("st-r21-orig-#{uniq}")

    assert :ok == BridgeForTeams.Cmft.restore_managed_station(unbind_snap)
    sbx_after_ord_rb = BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftSandbox, sbx_p21_id)
    assert sbx_after_ord_rb.station_id == "st-r21-orig-#{uniq}"
    assert sbx_after_ord_rb.binding_seq > restored_p21.binding_seq

    assert :ok ==
             SalixAgent.CmftProfiles.record_profiles_status(
               sbx_p21_id,
               [%{"id" => acct_r21["id"], "error" => nil}],
               {sbx_after_ord_rb.binding_seq, sbx_after_ord_rb.profile_revision}
             )

    {:ok, acct_r21_after} =
      SalixAgent.SubscriptionStore.get(SalixStore.Ids.cmft_pool_tenant_id(), acct_r21["id"])

    assert acct_r21_after["status"] == "ok"
    assert acct_r21_after["cmft_status_binding_seq"] == sbx_after_ord_rb.binding_seq
  end

  test "Round 22: P1-1 admin profile edit preserves restore+refund, P1-3 lost RPC response rollback & retry reclaim, P2-2 legacy untagged status rejected on upgraded account, P2-3 stale applied_revision rejected within same binding" do
    uniq = SystemsRuntime.Proc.unique_integer([:positive])
    tenant_id = "t-r22-#{uniq}"
    group_id = "g-r22-#{uniq}"
    now_dt = SystemsClock.timestamp(:utc_datetime_usec)
    org_id = :crypto.hash(:sha256, "r22-org-#{uniq}") |> binary_part(0, 16) |> Ecto.UUID.load!()
    proj_id = :crypto.hash(:sha256, "r22-proj-#{uniq}") |> binary_part(0, 16) |> Ecto.UUID.load!()

    on_exit(fn ->
      delete_cmft_org!(org_id)
    end)

    BridgeForTeams.Repo.insert!(%BridgeForTeams.Schema.Organization{
      id: org_id,
      name: "R22 Org #{uniq}",
      slug: "r22-org-#{uniq}",
      billing_account_id: "acct-r22-#{uniq}",
      salix_tenant_id: tenant_id,
      status: "active"
    })

    BridgeForTeams.Repo.insert_all("projects", [
      %{
        id: Ecto.UUID.dump!(proj_id),
        org_id: Ecto.UUID.dump!(org_id),
        name: "R22 Proj #{uniq}",
        slug: "r22-proj-#{uniq}",
        salix_group_id: group_id,
        execution_mode: "cmft",
        status: "active",
        created_at: now_dt,
        updated_at: now_dt
      }
    ])

    SalixStore.CutoverMarkers.record("group_ownership_markers_bft_v1", %{
      "phase" => "complete",
      "failed" => 0
    })

    SalixStore.CutoverMarkers.record("cmft_generation_protocol_v1", %{
      "phase" => "complete",
      "failed" => 0
    })

    # ── P1-1: Admin account update bumps profile_revision ONLY (NOT binding_seq);
    #    restore_managed_station STILL restores prior binding & refunds single-use invite
    #    AND preserves the admin's profile_revision bump! ──
    sbx_id = :crypto.hash(:sha256, "r22-sbx-#{uniq}") |> binary_part(0, 16) |> Ecto.UUID.load!()
    tok_id = :crypto.hash(:sha256, "r22-tok-#{uniq}") |> binary_part(0, 16) |> Ecto.UUID.load!()
    tok_secret = "r22-secret-#{uniq}"
    st_old = keypair().id
    st_new = keypair().id

    BridgeForTeams.Repo.insert!(%BridgeForTeams.Schema.CmftSandbox{
      id: sbx_id,
      org_id: org_id,
      project_id: proj_id,
      salix_tenant_id: tenant_id,
      salix_group_id: group_id,
      sandbox_name: "r22-sbx-#{uniq}",
      state: "running",
      station_id: st_old,
      bound_station_enrolled_at_us: 100,
      profile_revision: 14,
      binding_seq: 3
    })

    BridgeForTeams.Repo.insert!(%BridgeForTeams.Schema.CmftEnrollToken{
      id: tok_id,
      org_id: org_id,
      project_id: proj_id,
      sandbox_id: sbx_id,
      tenant_id: tenant_id,
      group_id: group_id,
      enroller_user_id: "r22-enroller",
      name: "R22 Invite",
      secret_hash: :crypto.hash(:sha256, tok_secret),
      max_uses: 1,
      uses_count: 0,
      expires_at: DateTime.add(now_dt, 3600, :second),
      created_at: now_dt
    })

    {:ok, pool} =
      BridgeForTeams.Cmft.Subscriptions.create_pool(%{
        "tenant_id" => tenant_id,
        "name" => "R22 Pool #{uniq}",
        "provider" => "anthropic"
      })

    {:ok, acct} =
      BridgeForTeams.Cmft.Subscriptions.add_account(pool["id"], %{
        "sandbox_id" => sbx_id,
        "provider" => "anthropic",
        "credential" => "api_key",
        "api_key" => "sk-ant-r22-#{uniq}",
        "label" => "R22 Initial"
      })

    # Register new station (gen 200) consuming single-use invite
    {:ok, snap} =
      BridgeForTeams.Cmft.register_managed_station_with_rollback(
        sbx_id,
        st_new,
        200,
        enroll_token: %{
          tenant_id: tenant_id,
          group_id: group_id,
          token_id: tok_id,
          secret: tok_secret
        }
      )

    rev_before_admin =
      BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftSandbox, sbx_id).profile_revision

    # Intervening admin profile update bumps profile_revision via production path!
    assert {:ok, _updated_acct} =
             BridgeForTeams.Cmft.Subscriptions.update_account(acct["id"], %{
               "label" => "R22 Renamed"
             })

    rev_after_admin =
      BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftSandbox, sbx_id).profile_revision

    assert rev_after_admin == rev_before_admin + 1

    # Rollback MUST still restore old station (gen 100), refund invite to 0, AND keep rev_after_admin!
    assert :ok == BridgeForTeams.Cmft.restore_managed_station(snap)
    sbx_restored = BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftSandbox, sbx_id)
    assert sbx_restored.station_id == st_old
    assert sbx_restored.bound_station_enrolled_at_us == 100
    assert sbx_restored.profile_revision == rev_after_admin
    assert BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftEnrollToken, tok_id).uses_count == 0

    # ── P1-3: Lost RPC response after BFT commit:
    #    (A) Immediate rollback_managed_station_enrollment/3 restores prior binding & refunds invite;
    #    (B) Even if BOTH register response AND rollback RPC are dropped, retrying with the SAME
    #        single-use invite reclaims the uncommitted attempt (verified against salix_stations)!
    #    (C) Once attempt actually commits in salix_stations, retrying the single-use invite is REJECTED!
    {:ok, _lost_snap} =
      BridgeForTeams.Cmft.register_managed_station_with_rollback(
        sbx_id,
        st_new,
        300,
        enroll_token: %{
          tenant_id: tenant_id,
          group_id: group_id,
          token_id: tok_id,
          secret: tok_secret
        }
      )

    # (A) Caller lost the snapshot -> calls rollback_managed_station_enrollment by operation tuple
    assert :ok == BridgeForTeams.Cmft.rollback_managed_station_enrollment(sbx_id, st_new, 300)
    sbx_after_op_rb = BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftSandbox, sbx_id)
    assert sbx_after_op_rb.station_id == st_old
    assert sbx_after_op_rb.bound_station_enrolled_at_us == 100
    assert BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftEnrollToken, tok_id).uses_count == 0

    # (B) Now commit attempt at gen 400 and drop BOTH response AND rollback RPC!
    #     st_new is NOT admitted with gen 400 in salix_stations (Salix TX rolled back).
    {:ok, _dropped_both} =
      BridgeForTeams.Cmft.register_managed_station_with_rollback(
        sbx_id,
        st_new,
        400,
        enroll_token: %{
          tenant_id: tenant_id,
          group_id: group_id,
          token_id: tok_id,
          secret: tok_secret
        }
      )

    assert BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftEnrollToken, tok_id).uses_count == 1

    # Retrying with the SAME single-use invite MUST pass validate_enroll_token_v2 AND succeed!
    assert {:ok, %{"sandbox_id" => ^sbx_id}} =
             BridgeForTeams.Cmft.validate_enroll_token_v2(
               tenant_id,
               group_id,
               tok_id,
               tok_secret,
               st_new
             )

    # Now admit st_new in salix_stations using the exact production `on_admit` callback
    # inside Salix's uncommitted TX so BFT reconciles uncommitted gen 400 and binds committed_us!
    {:ok, admitted_new, _, :bound} =
      SalixStore.Stations.admit(tenant_id, group_id, st_new, %{
        name: "R22 Retry Win",
        on_admit: fn row ->
          row_us = DateTime.to_unix(row.enrolled_at, :microsecond)

          assert {:ok, _retry_snap} =
                   BridgeForTeams.Cmft.register_managed_station_with_rollback(
                     sbx_id,
                     st_new,
                     row_us,
                     enroll_token: %{
                       tenant_id: tenant_id,
                       group_id: group_id,
                       token_id: tok_id,
                       secret: tok_secret
                     }
                   )

          {:ok, :bound}
        end
      })

    committed_us = DateTime.to_unix(admitted_new.enrolled_at, :microsecond)

    # (C) Even WITHOUT calling confirm_managed_station_enrollment, salix_stations now has
    #     enrolled_at == committed_us -> retrying the single-use invite MUST be rejected!
    assert {:error, :token_expired_or_used} ==
             BridgeForTeams.Cmft.validate_enroll_token_v2(
               tenant_id,
               group_id,
               tok_id,
               tok_secret,
               st_new
             )

    assert :ok ==
             BridgeForTeams.Cmft.confirm_managed_station_enrollment(sbx_id, st_new, committed_us)

    # ── P2-2 + P2-3: Dual watermark `(binding_seq, applied_revision)` rejects:
    #    - stale `applied_revision` (14 < 15) within the SAME binding (even when DB profile_revision is 15!)
    #    - legacy untagged 2-arg `record_profiles_status` on an upgraded account! ──
    pool_tid = SalixStore.Ids.cmft_pool_tenant_id()
    sbx_live = BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftSandbox, sbx_id)
    live_rev = sbx_live.profile_revision

    # Deliver profiles frame at (binding_seq, live_rev) -> stamps watermark (live_seq, live_rev)
    assert {:ok, %{"revision" => ^live_rev}} =
             BridgeForTeams.Cmft.Subscriptions.managed_profiles_frame(st_new, committed_us)

    # Station reports status for live_rev -> accepted
    assert :ok ==
             BridgeForTeams.Cmft.Subscriptions.record_managed_profiles_status(
               st_new,
               %{
                 "applied_revision" => live_rev,
                 "profiles" => [%{"id" => acct["id"], "error" => nil}]
               },
               committed_us
             )

    # Delayed status report from the SAME binding with older `applied_revision` (live_rev - 1)
    # MUST NOT overwrite account status even though DB profile_revision is `live_rev`!
    assert :ok ==
             BridgeForTeams.Cmft.Subscriptions.record_managed_profiles_status(
               st_new,
               %{
                 "applied_revision" => live_rev - 1,
                 "profiles" => [%{"id" => acct["id"], "error" => "stale_rev_14_error"}]
               },
               committed_us
             )

    {:ok, acct_after_stale_rev} = SalixAgent.SubscriptionStore.get(pool_tid, acct["id"])
    assert acct_after_stale_rev["status"] == "ok"
    assert is_nil(acct_after_stale_rev["cmft_last_error"])

    # Legacy untagged 2-arg status report MUST be rejected once account has adopted binding_seq!
    assert :ok ==
             SalixAgent.CmftProfiles.record_profiles_status(
               sbx_id,
               [%{"id" => acct["id"], "error" => "legacy_untagged_overwrite"}]
             )

    {:ok, acct_after_legacy} = SalixAgent.SubscriptionStore.get(pool_tid, acct["id"])
    assert acct_after_legacy["status"] == "ok"
    assert is_nil(acct_after_legacy["cmft_last_error"])
  end

  test "Round 23: pending rollback reconcile, standard unregister retry, soft-delete commit check, monotonic revisions" do
    now = SystemsClock.timestamp(:utc_datetime_usec)
    uniq = SystemsRuntime.Proc.unique_integer([:positive])
    tenant_id = "t-r23-#{uniq}"
    group_id = "g-r23-#{uniq}"

    det_uuid = fn label ->
      :crypto.hash(:sha256, "r23-#{label}-#{uniq}") |> binary_part(0, 16) |> Ecto.UUID.load!()
    end

    org_id = det_uuid.("org")
    proj_id = det_uuid.("proj")

    SalixStore.CutoverMarkers.record("group_ownership_markers_bft_v1", %{
      "phase" => "complete",
      "failed" => 0,
      "pending_claim" => 0
    })

    SalixStore.CutoverMarkers.record("cmft_generation_protocol_v1", %{
      "phase" => "complete",
      "failed" => 0
    })

    on_exit(fn ->
      delete_cmft_org!(org_id)

      SalixStore.Repo.query!("DELETE FROM salix_stations WHERE tenant_id = $1", [tenant_id])
    end)

    BridgeForTeams.Repo.insert!(%BridgeForTeams.Schema.Organization{
      id: org_id,
      salix_tenant_id: tenant_id,
      slug: "r23-org-#{uniq}",
      name: "R23 Org #{uniq}",
      billing_account_id: "ba-r23-#{uniq}",
      created_at: now,
      updated_at: now
    })

    BridgeForTeams.Repo.insert_all("projects", [
      %{
        id: Ecto.UUID.dump!(proj_id),
        org_id: Ecto.UUID.dump!(org_id),
        slug: "r23-proj-#{uniq}",
        name: "R23 Proj #{uniq}",
        salix_group_id: group_id,
        execution_mode: "cmft",
        status: "active",
        created_at: now,
        updated_at: now
      }
    ])

    # ── P1-1: Two invites A then B failing in sequence MUST NOT overwrite A's baseline ──
    sbx_p11_id = det_uuid.("sbx-p11")
    st_orig = keypair().id
    st_a = keypair().id
    st_b = keypair().id
    tok_a_id = det_uuid.("tok-a")
    tok_b_id = det_uuid.("tok-b")
    tok_a_secret = "sec-r23-a-#{uniq}"
    tok_b_secret = "sec-r23-b-#{uniq}"

    BridgeForTeams.Repo.insert!(%BridgeForTeams.Schema.CmftSandbox{
      id: sbx_p11_id,
      org_id: org_id,
      project_id: proj_id,
      salix_tenant_id: tenant_id,
      salix_group_id: group_id,
      sandbox_name: "r23-p11-#{uniq}",
      state: "running",
      station_id: st_orig,
      bound_station_enrolled_at_us: 100,
      profile_revision: 1,
      binding_seq: 1
    })

    for {tid, sec, nm} <- [{tok_a_id, tok_a_secret, "R23 A"}, {tok_b_id, tok_b_secret, "R23 B"}] do
      BridgeForTeams.Repo.insert!(%BridgeForTeams.Schema.CmftEnrollToken{
        id: tid,
        org_id: org_id,
        project_id: proj_id,
        sandbox_id: sbx_p11_id,
        tenant_id: tenant_id,
        group_id: group_id,
        enroller_user_id: "r23-enroller",
        name: nm,
        secret_hash: :crypto.hash(:sha256, sec),
        max_uses: 1,
        uses_count: 0,
        expires_at: DateTime.add(now, 3600, :second),
        created_at: now
      })
    end

    # Invite A commits in BFT (gen 200) but reply is dropped & Salix never committed st_a!
    {:ok, snap_a} =
      BridgeForTeams.Cmft.register_managed_station_with_rollback(
        sbx_p11_id,
        st_a,
        200,
        enroll_token: %{
          tenant_id: tenant_id,
          group_id: group_id,
          token_id: tok_a_id,
          secret: tok_a_secret
        }
      )

    # Invite B arrives before A's rollback ran -> BFT reconciles A (uncommitted!) first,
    # restores gen 100 + refunds A, then binds B (gen 300) with baseline 100!
    {:ok, snap_b} =
      BridgeForTeams.Cmft.register_managed_station_with_rollback(
        sbx_p11_id,
        st_b,
        300,
        enroll_token: %{
          tenant_id: tenant_id,
          group_id: group_id,
          token_id: tok_b_id,
          secret: tok_b_secret
        }
      )

    assert BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftEnrollToken, tok_a_id).uses_count ==
             0

    assert BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftEnrollToken, tok_b_id).uses_count ==
             1

    # B fails and rolls back -> restores gen 100 & refunds B; late rollback of A is a no-op!
    assert :ok == BridgeForTeams.Cmft.restore_managed_station(snap_b)
    assert :ok == BridgeForTeams.Cmft.restore_managed_station(snap_a)

    sbx_p11_final = BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftSandbox, sbx_p11_id)
    assert sbx_p11_final.station_id == st_orig
    assert sbx_p11_final.bound_station_enrolled_at_us == 100
    assert sbx_p11_final.last_enroll_rollback == nil

    assert BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftEnrollToken, tok_a_id).uses_count ==
             0

    assert BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftEnrollToken, tok_b_id).uses_count ==
             0

    # ── P1-2: Ordinary enroll unregister_managed_station_with_rollback lost reply recovery ──
    target_std_us = 555_000

    # 1st call commits unbind in BFT and persists durable rollback record; simulate lost reply!
    {:ok, _dropped_reply} =
      BridgeForTeams.Cmft.unregister_managed_station_with_rollback(st_orig, target_std_us)

    assert BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftSandbox, sbx_p11_id).station_id ==
             nil

    # 2nd call (retry for same operation) MUST recover the persisted rollback snapshot (NOT nil)!
    assert {:ok, %{cleared: [%{id: ^sbx_p11_id, station_id: ^st_orig}]}} =
             BridgeForTeams.Cmft.unregister_managed_station_with_rollback(st_orig, target_std_us)

    # Calling rollback_standard_unregister restores st_orig at gen 100 cleanly!
    assert :ok == BridgeForTeams.Cmft.rollback_standard_unregister(st_orig, target_std_us)

    sbx_p12_restored = BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftSandbox, sbx_p11_id)
    assert sbx_p12_restored.station_id == st_orig
    assert sbx_p12_restored.bound_station_enrolled_at_us == 100
    assert sbx_p12_restored.last_enroll_rollback == nil

    # ── P1-4: Committed station later soft-deleted MUST NEVER be mistaken for uncommitted ──
    st_del = keypair().id

    {:ok, admitted_del, _} =
      SalixStore.Stations.admit(tenant_id, group_id, st_del, %{
        name: "R23 Del Station",
        version: "0.3.0",
        enrolled_by: "r23-enroller"
      })

    del_enrolled_us = DateTime.to_unix(admitted_del.enrolled_at, :microsecond)

    {:ok, _snap_del} =
      BridgeForTeams.Cmft.register_managed_station_with_rollback(
        sbx_p11_id,
        st_del,
        del_enrolled_us,
        enroll_token: %{
          tenant_id: tenant_id,
          group_id: group_id,
          token_id: tok_a_id,
          secret: tok_a_secret
        }
      )

    # Confirm RPC is NOT called (simulating lost confirm), AND station is removed in Salix
    # without BFT unregister succeeding!
    assert :ok == SalixStore.Stations.remove(tenant_id, group_id, st_del)

    # Token A MUST NOT be reclaimable (station DID commit at del_enrolled_us before removal)!
    assert {:error, :token_expired_or_used} =
             BridgeForTeams.Cmft.validate_enroll_token_v2(
               tenant_id,
               group_id,
               tok_a_id,
               tok_a_secret,
               st_del
             )

    # Admit st_b in salix_stations so subsequent profile status reports see st_b as active!
    {:ok, admitted_b, _} =
      SalixStore.Stations.admit(tenant_id, group_id, st_b, %{
        name: "R23 St B",
        version: "0.3.0",
        enrolled_by: "r23-enroller"
      })

    b_enrolled_us = DateTime.to_unix(admitted_b.enrolled_at, :microsecond)

    # A subsequent invite B reconciles pending rollback as :committed -> token A stays uses_count == 1!
    {:ok, _snap_after_del} =
      BridgeForTeams.Cmft.register_managed_station_with_rollback(
        sbx_p11_id,
        st_b,
        b_enrolled_us,
        enroll_token: %{
          tenant_id: tenant_id,
          group_id: group_id,
          token_id: tok_b_id,
          secret: tok_b_secret
        }
      )

    assert BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftEnrollToken, tok_a_id).uses_count ==
             1

    # ── P2-1 & P2-2: BFT applied_profile_revision monotonic guard & Salix {seq, nil} rejection ──
    {:ok, pool_r23} =
      BridgeForTeams.Cmft.Subscriptions.create_pool(%{
        "tenant_id" => tenant_id,
        "name" => "R23 Pool #{uniq}",
        "provider" => "anthropic"
      })

    {:ok, acct_r23} =
      BridgeForTeams.Cmft.Subscriptions.add_account(pool_r23["id"], %{
        "sandbox_id" => sbx_p11_id,
        "provider" => "anthropic",
        "credential" => "api_key",
        "api_key" => "sk-ant-r23-#{uniq}",
        "label" => "R23 Acct"
      })

    sbx_live = BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftSandbox, sbx_p11_id)
    cur_seq = sbx_live.binding_seq
    cur_gen = sbx_live.bound_station_enrolled_at_us

    assert :ok =
             BridgeForTeams.Cmft.Subscriptions.record_managed_profiles_status(
               st_b,
               %{
                 "applied_revision" => 15,
                 "error" => nil,
                 "profiles" => [%{"id" => acct_r23["id"], "error" => nil}]
               },
               cur_gen
             )

    assert BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftSandbox, sbx_p11_id).applied_profile_revision ==
             15

    # Late revision 14 MUST NOT regress BFT applied_profile_revision or overwrite error!
    assert :ok =
             BridgeForTeams.Cmft.Subscriptions.record_managed_profiles_status(
               st_b,
               %{
                 "applied_revision" => 14,
                 "error" => "stale-rev-14",
                 "profiles" => [%{"id" => acct_r23["id"], "error" => "stale-rev-14"}]
               },
               cur_gen
             )

    # Unversioned (applied_revision: nil) MUST NOT overwrite BFT error or Salix error!
    assert :ok =
             BridgeForTeams.Cmft.Subscriptions.record_managed_profiles_status(
               st_b,
               %{
                 "error" => "stale-unversioned",
                 "profiles" => [%{"id" => acct_r23["id"], "error" => "stale-unversioned"}]
               },
               cur_gen
             )

    sbx_after_stale = BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftSandbox, sbx_p11_id)
    assert sbx_after_stale.applied_profile_revision == 15
    assert sbx_after_stale.profile_sync_error == nil

    # Direct Salix call with `{cur_seq, nil}` MUST also be rejected once version 15 is recorded!
    assert :ok =
             SalixAgent.CmftProfiles.record_managed_profiles_status(
               sbx_p11_id,
               [%{"id" => acct_r23["id"], "error" => "direct-nil-overwrite"}],
               {cur_seq, nil}
             )

    {:ok, acct_row} =
      SalixAgent.SubscriptionStore.get(SalixStore.Ids.cmft_pool_tenant_id(), acct_r23["id"])

    assert acct_row["cmft_status_profile_rev"] == 15
    assert acct_row["status"] == "ok"
    assert is_nil(acct_row["cmft_last_error"])

    # ── P2-4: Brand-new station calling legacy register_managed_station/2 on deleting target
    #    returns {:error, :sandbox_deleted} (while indexed station still preserves indexes) ──
    sbx_del_id = det_uuid.("sbx-del")

    BridgeForTeams.Repo.insert!(%BridgeForTeams.Schema.CmftSandbox{
      id: sbx_del_id,
      org_id: org_id,
      project_id: proj_id,
      salix_tenant_id: tenant_id,
      salix_group_id: group_id,
      sandbox_name: "r23-del-#{uniq}",
      state: "deleting",
      profile_revision: 1
    })

    SalixStore.Repo.query!(
      "DELETE FROM salix_cutover_markers WHERE name = 'cmft_generation_protocol_v1'",
      []
    )

    try do
      brand_new_st = keypair().id

      assert :ok == BridgeForTeams.Cmft.register_managed_station(sbx_del_id, brand_new_st)

      assert BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftSandbox, sbx_del_id).station_id ==
               nil
    after
      SalixStore.CutoverMarkers.record("cmft_generation_protocol_v1", %{
        "phase" => "complete",
        "failed" => 0
      })
    end
  end

  test "Round 24: cross-sandbox reconcile order, gen-500 standard_unregister recovery, in-flight advisory lock, existing station without indexes" do
    import Ecto.Query, only: [from: 2]
    now = SystemsClock.timestamp(:utc_datetime_usec)
    uniq = SystemsRuntime.Proc.unique_integer([:positive])
    tenant_id = "t-r24-#{uniq}"
    group_id = "g-r24-#{uniq}"

    det_uuid = fn label ->
      :crypto.hash(:sha256, "r24-#{label}-#{uniq}") |> binary_part(0, 16) |> Ecto.UUID.load!()
    end

    org_id = det_uuid.("org")
    proj_id = det_uuid.("proj")

    on_exit(fn ->
      delete_cmft_org!(org_id)

      SalixStore.Repo.query!("DELETE FROM salix_stations WHERE tenant_id = $1", [tenant_id])
    end)

    BridgeForTeams.Repo.insert!(%BridgeForTeams.Schema.Organization{
      id: org_id,
      salix_tenant_id: tenant_id,
      slug: "r24-org-#{uniq}",
      name: "R24 Org #{uniq}",
      billing_account_id: "ba-r24-#{uniq}",
      created_at: now,
      updated_at: now
    })

    BridgeForTeams.Repo.insert_all("projects", [
      %{
        id: Ecto.UUID.dump!(proj_id),
        org_id: Ecto.UUID.dump!(org_id),
        slug: "r24-proj-#{uniq}",
        name: "R24 Proj #{uniq}",
        salix_group_id: group_id,
        execution_mode: "cmft",
        status: "active",
        created_at: now,
        updated_at: now
      }
    ])

    # ── P1-1: Cross-sandbox move rollback during auto-reconcile MUST NOT violate unique idx ──
    sbx_old_id = det_uuid.("sbx-old")
    sbx_tgt_id = det_uuid.("sbx-tgt")
    st_x = keypair().id
    st_y = keypair().id
    tok_x_id = det_uuid.("tok-x")
    tok_y_id = det_uuid.("tok-y")
    tok_x_sec = "sec-r24-x-#{uniq}"
    tok_y_sec = "sec-r24-y-#{uniq}"

    BridgeForTeams.Repo.insert!(%BridgeForTeams.Schema.CmftSandbox{
      id: sbx_old_id,
      org_id: org_id,
      project_id: proj_id,
      salix_tenant_id: tenant_id,
      salix_group_id: group_id,
      sandbox_name: "r24-old-#{uniq}",
      state: "running",
      station_id: st_x,
      bound_station_enrolled_at_us: 100,
      profile_revision: 1,
      binding_seq: 1
    })

    BridgeForTeams.Repo.insert!(%BridgeForTeams.Schema.CmftSandbox{
      id: sbx_tgt_id,
      org_id: org_id,
      project_id: proj_id,
      salix_tenant_id: tenant_id,
      salix_group_id: group_id,
      sandbox_name: "r24-tgt-#{uniq}",
      state: "running",
      station_id: nil,
      bound_station_enrolled_at_us: nil,
      profile_revision: 1,
      binding_seq: 1
    })

    for {tid, sec, nm} <- [{tok_x_id, tok_x_sec, "R24 X"}, {tok_y_id, tok_y_sec, "R24 Y"}] do
      BridgeForTeams.Repo.insert!(%BridgeForTeams.Schema.CmftEnrollToken{
        id: tid,
        org_id: org_id,
        project_id: proj_id,
        sandbox_id: sbx_tgt_id,
        tenant_id: tenant_id,
        group_id: group_id,
        enroller_user_id: "r24-enroller",
        name: nm,
        secret_hash: :crypto.hash(:sha256, sec),
        max_uses: 1,
        uses_count: 0,
        expires_at: DateTime.add(now, 3600, :second),
        created_at: now
      })
    end

    # Move st_x from sbx_old -> sbx_tgt in BFT, but Salix never commits gen 200 (lost rollback)
    {:ok, _snap_x} =
      BridgeForTeams.Cmft.register_managed_station_with_rollback(
        sbx_tgt_id,
        st_x,
        200,
        enroll_token: %{
          tenant_id: tenant_id,
          group_id: group_id,
          token_id: tok_x_id,
          secret: tok_x_sec
        }
      )

    assert BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftSandbox, sbx_old_id).station_id ==
             nil

    assert BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftSandbox, sbx_tgt_id).station_id ==
             st_x

    # Second invite registers st_y on sbx_tgt -> auto-reconcile releases sbx_tgt FIRST,
    # restores st_x back onto sbx_old (NO cmft_sandboxes_station_id_unique_idx error!),
    # refunds tok_x, and binds st_y onto sbx_tgt!
    {:ok, snap_y} =
      BridgeForTeams.Cmft.register_managed_station_with_rollback(
        sbx_tgt_id,
        st_y,
        300,
        enroll_token: %{
          tenant_id: tenant_id,
          group_id: group_id,
          token_id: tok_y_id,
          secret: tok_y_sec
        }
      )

    sbx_old_after = BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftSandbox, sbx_old_id)
    assert sbx_old_after.station_id == st_x
    assert sbx_old_after.bound_station_enrolled_at_us == 100

    assert BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftEnrollToken, tok_x_id).uses_count ==
             0

    assert BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftSandbox, sbx_tgt_id).station_id ==
             st_y

    # Roll back st_y -> sbx_tgt returns to nil, sbx_old still holds st_x at gen 100
    assert :ok == BridgeForTeams.Cmft.restore_managed_station(snap_y)

    assert BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftSandbox, sbx_tgt_id).station_id ==
             nil

    assert BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftSandbox, sbx_old_id).station_id ==
             st_x

    # ── P1-2: Ordinary enroll gen-400 unbind lost reply -> gen-500 retry recovers & rolls back ──
    {:ok, _dropped_400} =
      BridgeForTeams.Cmft.unregister_managed_station_with_rollback(st_x, 400)

    assert BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftSandbox, sbx_old_id).station_id ==
             nil

    # Retry with a NEW generation 500 MUST re-stamp & return the original baseline (NOT nil)!
    assert {:ok,
            %{cleared: [%{id: ^sbx_old_id, station_id: ^st_x, bound_station_enrolled_at_us: 100}]}} =
             BridgeForTeams.Cmft.unregister_managed_station_with_rollback(st_x, 500)

    # When gen 500 fails, rollback_standard_unregister(st_x, 500) restores st_x at gen 100!
    assert :ok == BridgeForTeams.Cmft.rollback_standard_unregister(st_x, 500)

    sbx_old_restored = BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftSandbox, sbx_old_id)
    assert sbx_old_restored.station_id == st_x
    assert sbx_old_restored.bound_station_enrolled_at_us == 100
    assert sbx_old_restored.last_enroll_rollback == nil

    # Bonus self-heal: aborted gen 600 unbind without retry heals on verify_managed_station!
    {:ok, st_x_row, _} = SalixStore.Stations.admit(tenant_id, group_id, st_x, %{name: "R24 X"})
    st_x_us = DateTime.to_unix(st_x_row.enrolled_at, :microsecond)

    BridgeForTeams.Repo.update_all(
      from(s in BridgeForTeams.Schema.CmftSandbox, where: s.id == ^sbx_old_id),
      set: [bound_station_enrolled_at_us: st_x_us]
    )

    {:ok, _dropped_600} =
      BridgeForTeams.Cmft.unregister_managed_station_with_rollback(st_x, st_x_us + 600)

    assert BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftSandbox, sbx_old_id).station_id ==
             nil

    assert :ok == BridgeForTeams.Cmft.verify_managed_station(st_x, st_x_us)

    sbx_old_healed = BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftSandbox, sbx_old_id)
    assert sbx_old_healed.station_id == st_x
    assert sbx_old_healed.bound_station_enrolled_at_us == st_x_us

    # ── P1-3: Concurrent in-flight enroll A (between BFT commit and Salix commit) MUST NOT be
    #    clobbered or rolled back by concurrent enroll B on the same sandbox! ──
    st_a = keypair().id
    st_b = keypair().id
    parent = SystemsRuntime.Proc.self()

    task_a =
      Task.async(fn ->
        SalixStore.Stations.admit(tenant_id, group_id, st_a, %{
          name: "R24 InFlight A",
          on_admit: fn row ->
            a_us = DateTime.to_unix(row.enrolled_at, :microsecond)

            {:ok, _snap_a} =
              BridgeForTeams.Cmft.register_managed_station_with_rollback(
                sbx_tgt_id,
                st_a,
                a_us,
                enroll_token: %{
                  tenant_id: tenant_id,
                  group_id: group_id,
                  token_id: tok_x_id,
                  secret: tok_x_sec
                }
              )

            SystemsRuntime.Proc.send(parent, {:r24_a_committed_bft, a_us})

            receive do
              :release_r24_a -> {:ok, :bound}
            end
          end
        })
      end)

    a_us =
      receive do
        {:r24_a_committed_bft, us} -> us
      end

    # While A is paused inside Salix TX (holding pg_advisory_xact_lock):
    assert {:ok, :in_flight} == SalixStore.Stations.enroll_attempt_status(st_a, a_us)

    # Concurrent B MUST fail closed with :enrollment_in_progress, NOT roll back A!
    assert {:error, :enrollment_in_progress} ==
             BridgeForTeams.Cmft.register_managed_station_with_rollback(
               sbx_tgt_id,
               st_b,
               a_us + 500,
               enroll_token: %{
                 tenant_id: tenant_id,
                 group_id: group_id,
                 token_id: tok_y_id,
                 secret: tok_y_sec
               }
             )

    assert BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftEnrollToken, tok_x_id).uses_count ==
             1

    assert BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftEnrollToken, tok_y_id).uses_count ==
             0

    assert BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftSandbox, sbx_tgt_id).station_id ==
             st_a

    # Unblock A -> A commits cleanly in Salix and owns sbx_tgt_id!
    SystemsRuntime.Proc.send(task_a.pid, :release_r24_a)
    assert {:ok, _admitted_a, _, :bound} = Task.await(task_a, :infinity)
    assert {:ok, :committed} == SalixStore.Stations.enroll_attempt_status(st_a, a_us)

    assert BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftSandbox, sbx_tgt_id).station_id ==
             st_a

    # ── P1-4: Existing station WITHOUT Task/Stats rows still protected on legacy deleting path,
    #    while brand-new station fails cleanly with {:error, :sandbox_deleted} ──
    sbx_del_id = det_uuid.("sbx-del")

    BridgeForTeams.Repo.insert!(%BridgeForTeams.Schema.CmftSandbox{
      id: sbx_del_id,
      org_id: org_id,
      project_id: proj_id,
      salix_tenant_id: tenant_id,
      salix_group_id: group_id,
      sandbox_name: "r24-del-#{uniq}",
      state: "deleting",
      profile_revision: 1
    })

    st_exist = keypair().id
    # First enroll + second re-enroll -> enrolled_at > inserted_at, ZERO Task/Stats rows!
    {:ok, _, _} = SalixStore.Stations.admit(tenant_id, group_id, st_exist, %{name: "R24 Exist"})
    {:ok, _, _} = SalixStore.Stations.admit(tenant_id, group_id, st_exist, %{name: "R24 Exist"})

    st_fresh = keypair().id
    {:ok, _, _} = SalixStore.Stations.admit(tenant_id, group_id, st_fresh, %{name: "R24 Fresh"})

    SalixStore.Repo.query!(
      "DELETE FROM salix_cutover_markers WHERE name = 'cmft_generation_protocol_v1'",
      []
    )

    try do
      # Pre-cutover legacy 2-arg calls NEVER return an error that would cause pre-upgrade
      # Comma to run Roster.remove/3—even for untouched same-group rows (`enrolled_at == inserted_at`).
      assert :ok == BridgeForTeams.Cmft.register_managed_station(sbx_del_id, st_exist)
      assert :ok == BridgeForTeams.Cmft.register_managed_station(sbx_del_id, st_fresh)

      assert BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftSandbox, sbx_del_id).station_id ==
               nil
    after
      SalixStore.CutoverMarkers.record("cmft_generation_protocol_v1", %{
        "phase" => "complete",
        "failed" => 0
      })
    end

    # Post-cutover transactional registration rejects deleting sandboxes cleanly with :sandbox_deleted!
    assert {:error, :sandbox_deleted} ==
             BridgeForTeams.Cmft.register_managed_station_with_rollback(sbx_del_id, st_fresh, 900)
  end

  defmodule R25TimeoutRosterStub do
    def enroll_attempt_status(_station_id, _enrolled_at_us, _enroll_xid),
      do: {:error, :timeout}

    def enroll_attempt_status(_station_id, _enrolled_at_us),
      do: {:error, :timeout}

    def get_roster_row(_station_id),
      do: {:error, :not_found}
  end

  test "Round 25: fail-closed on probe timeout, post-TX standard_unregister rollback, clock-skew xid separation, and MCP self-heal" do
    import Ecto.Query, only: [from: 2]
    now = SystemsClock.timestamp(:utc_datetime_usec)
    uniq = SystemsRuntime.Proc.unique_integer([:positive])
    tenant_id = "t-r25-#{uniq}"
    group_id = "g-r25-#{uniq}"

    det_uuid = fn label ->
      :crypto.hash(:sha256, "r25-#{label}-#{uniq}") |> binary_part(0, 16) |> Ecto.UUID.load!()
    end

    org_id = det_uuid.("org")
    proj_id = det_uuid.("proj")
    sbx_id = det_uuid.("sbx")
    tok_a_id = det_uuid.("tok-a")
    tok_b_id = det_uuid.("tok-b")
    tok_a_sec = "sec-r25-a-#{uniq}"
    tok_b_sec = "sec-r25-b-#{uniq}"

    prev_roster_mod = SystemsRuntime.get_env(:bridge_for_teams_core, :cmft_station_roster_mod)

    on_exit(fn ->
      if is_nil(prev_roster_mod),
        do: SystemsRuntime.delete_env(:bridge_for_teams_core, :cmft_station_roster_mod),
        else:
          SystemsRuntime.put_env(
            :bridge_for_teams_core,
            :cmft_station_roster_mod,
            prev_roster_mod
          )

      delete_cmft_org!(org_id)

      SalixStore.Repo.query!("DELETE FROM salix_stations WHERE tenant_id = $1", [tenant_id])
    end)

    BridgeForTeams.Repo.insert!(%BridgeForTeams.Schema.Organization{
      id: org_id,
      salix_tenant_id: tenant_id,
      slug: "r25-org-#{uniq}",
      name: "R25 Org #{uniq}",
      billing_account_id: "ba-r25-#{uniq}",
      created_at: now,
      updated_at: now
    })

    BridgeForTeams.Repo.insert_all("projects", [
      %{
        id: Ecto.UUID.dump!(proj_id),
        org_id: Ecto.UUID.dump!(org_id),
        slug: "r25-proj-#{uniq}",
        name: "R25 Proj #{uniq}",
        salix_group_id: group_id,
        execution_mode: "cmft",
        status: "active",
        created_at: now,
        updated_at: now
      }
    ])

    BridgeForTeams.Repo.insert!(%BridgeForTeams.Schema.CmftSandbox{
      id: sbx_id,
      org_id: org_id,
      project_id: proj_id,
      salix_tenant_id: tenant_id,
      salix_group_id: group_id,
      sandbox_name: "r25-sbx-#{uniq}",
      state: "running",
      station_id: nil,
      bound_station_enrolled_at_us: nil,
      profile_revision: 1,
      binding_seq: 1
    })

    for {tid, sec, nm} <- [{tok_a_id, tok_a_sec, "R25 A"}, {tok_b_id, tok_b_sec, "R25 B"}] do
      BridgeForTeams.Repo.insert!(%BridgeForTeams.Schema.CmftEnrollToken{
        id: tid,
        org_id: org_id,
        project_id: proj_id,
        sandbox_id: sbx_id,
        tenant_id: tenant_id,
        group_id: group_id,
        enroller_user_id: "r25-enroller",
        name: nm,
        secret_hash: :crypto.hash(:sha256, sec),
        max_uses: 1,
        uses_count: 0,
        expires_at: DateTime.add(now, 3600, :second),
        created_at: now
      })
    end

    # ── P1-2: Probe timeout MUST fail closed (:station_roster_unavailable) even if
    #    plain committed roster read returns :not_found — never clobber A! ──
    st_a = keypair().id
    st_b = keypair().id

    {:ok, _snap_a} =
      BridgeForTeams.Cmft.register_managed_station_with_rollback(
        sbx_id,
        st_a,
        1_000,
        enroll_token: %{
          tenant_id: tenant_id,
          group_id: group_id,
          token_id: tok_a_id,
          secret: tok_a_sec
        }
      )

    SystemsRuntime.put_env(:bridge_for_teams_core, :cmft_station_roster_mod, R25TimeoutRosterStub)

    try do
      assert {:error, :station_roster_unavailable} ==
               BridgeForTeams.Cmft.register_managed_station_with_rollback(
                 sbx_id,
                 st_b,
                 2_000,
                 enroll_token: %{
                   tenant_id: tenant_id,
                   group_id: group_id,
                   token_id: tok_b_id,
                   secret: tok_b_sec
                 }
               )

      assert BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftSandbox, sbx_id).station_id ==
               st_a

      assert BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftEnrollToken, tok_a_id).uses_count ==
               1

      assert BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftEnrollToken, tok_b_id).uses_count ==
               0
    after
      if is_nil(prev_roster_mod),
        do: SystemsRuntime.delete_env(:bridge_for_teams_core, :cmft_station_roster_mod),
        else:
          SystemsRuntime.put_env(
            :bridge_for_teams_core,
            :cmft_station_roster_mod,
            prev_roster_mod
          )
    end

    # ── P1-3a + P1-3b: Real arity-2 admit/4 with pg_current_xact_id(), in-TX rollback error vs
    #    post-TX immediate restore, +5s clock skew distinct xids, and station_mcp_context self-heal! ──
    {:ok, admitted_a, _} = SalixStore.Stations.admit(tenant_id, group_id, st_a, %{name: "R25 A"})
    # Simulate +5 seconds clock skew on persisted salix_stations.enrolled_at!
    future_enrolled_at = DateTime.add(admitted_a.enrolled_at, 5, :second)
    future_us = DateTime.to_unix(future_enrolled_at, :microsecond)

    SalixStore.Repo.query!(
      "UPDATE salix_stations SET enrolled_at = $1 WHERE id = $2",
      [future_enrolled_at, st_a]
    )

    BridgeForTeams.Repo.update_all(
      from(s in BridgeForTeams.Schema.CmftSandbox, where: s.id == ^sbx_id),
      set: [station_id: st_a, bound_station_enrolled_at_us: future_us, last_enroll_rollback: nil]
    )

    # Attempt 1: arity-2 on_admit gets xid_1; while TX is still open, rollback_standard_unregister
    # MUST return {:error, :enrollment_in_progress} (NOT :ok!).
    # After TX exits (rolled back), pg_xact_status(xid_1) is 'aborted' (:uncommitted)!
    {:error, {:attempt1_aborted, gen1, xid1}} =
      SalixStore.Stations.admit(tenant_id, group_id, st_a, %{
        name: "R25 A",
        on_admit: fn row, enroll_xid ->
          gen = DateTime.to_unix(row.enrolled_at, :microsecond)
          assert is_binary(enroll_xid)

          {:ok, _snap} =
            BridgeForTeams.Cmft.unregister_managed_station_with_rollback(st_a, gen,
              enroll_xid: enroll_xid
            )

          assert {:ok, :in_flight} ==
                   SalixStore.Stations.enroll_attempt_status(st_a, gen, enroll_xid)

          assert {:error, :enrollment_in_progress} ==
                   BridgeForTeams.Cmft.rollback_standard_unregister(st_a, gen,
                     enroll_xid: enroll_xid
                   )

          {:error, {:attempt1_aborted, gen, enroll_xid}}
        end
      })

    assert {:ok, :uncommitted} == SalixStore.Stations.enroll_attempt_status(st_a, gen1, xid1)

    # Attempt 2 immediately under the SAME +5s clock skew computes the EXACT SAME enrolled_at_us,
    # but gets a DISTINCT xid2 != xid1, so it recovers & re-stamps WITHOUT self-lockout!
    {:error, {:attempt2_aborted, gen2, xid2}} =
      SalixStore.Stations.admit(tenant_id, group_id, st_a, %{
        name: "R25 A",
        on_admit: fn row, enroll_xid ->
          gen = DateTime.to_unix(row.enrolled_at, :microsecond)
          assert gen == gen1
          assert enroll_xid != xid1

          {:ok, %{cleared: [%{id: ^sbx_id, station_id: ^st_a}]}} =
            BridgeForTeams.Cmft.unregister_managed_station_with_rollback(st_a, gen,
              enroll_xid: enroll_xid
            )

          {:error, {:attempt2_aborted, gen, enroll_xid}}
        end
      })

    assert xid2 != xid1
    assert {:ok, :uncommitted} == SalixStore.Stations.enroll_attempt_status(st_a, gen2, xid2)

    # Post-TX rollback IMMEDIATELY restores binding and returns :ok!
    assert :ok ==
             BridgeForTeams.Cmft.rollback_standard_unregister(st_a, gen2, enroll_xid: xid2)

    sbx_after_rb = BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftSandbox, sbx_id)
    assert sbx_after_rb.station_id == st_a
    assert sbx_after_rb.bound_station_enrolled_at_us == future_us
    assert sbx_after_rb.last_enroll_rollback == nil

    # And if a crash skips post-TX rollback completely, station_mcp_context/2 self-heals on read!
    {:error, :crash_before_post_tx_rb} =
      SalixStore.Stations.admit(tenant_id, group_id, st_a, %{
        name: "R25 A",
        on_admit: fn row, enroll_xid ->
          gen = DateTime.to_unix(row.enrolled_at, :microsecond)

          {:ok, _} =
            BridgeForTeams.Cmft.unregister_managed_station_with_rollback(st_a, gen,
              enroll_xid: enroll_xid
            )

          {:error, :crash_before_post_tx_rb}
        end
      })

    assert BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftSandbox, sbx_id).station_id == nil
    assert {:ok, _ctx} = BridgeForTeams.Cmft.station_mcp_context(st_a, future_us)
    assert BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftSandbox, sbx_id).station_id == st_a
  end

  defmodule R26InFlightRosterStub do
    def enroll_attempt_status(_station_id, _enrolled_at_us, _enroll_xid),
      do: {:ok, :in_flight}

    def enroll_attempt_status(_station_id, _enrolled_at_us),
      do: {:ok, :in_flight}

    def get_roster_row(_station_id),
      do: {:error, :not_found}
  end

  test "Round 26: delayed standard_unregister rollback A cannot undo confirmed retry B (even with +20s clock skew), and validate_enroll_token_v2 preserves retryable errors" do
    import Ecto.Query, only: [from: 2]
    now = SystemsClock.timestamp(:utc_datetime_usec)
    uniq = SystemsRuntime.Proc.unique_integer([:positive])
    tenant_id = "t-r26-#{uniq}"
    group_id = "g-r26-#{uniq}"

    det_uuid = fn label ->
      :crypto.hash(:sha256, "r26-#{label}-#{uniq}") |> binary_part(0, 16) |> Ecto.UUID.load!()
    end

    org_id = det_uuid.("org")
    proj_id = det_uuid.("proj")
    sbx_id = det_uuid.("sbx")
    tok_id = det_uuid.("tok")
    tok_sec = "sec-r26-#{uniq}"

    prev_roster_mod = SystemsRuntime.get_env(:bridge_for_teams_core, :cmft_station_roster_mod)

    on_exit(fn ->
      if is_nil(prev_roster_mod),
        do: SystemsRuntime.delete_env(:bridge_for_teams_core, :cmft_station_roster_mod),
        else:
          SystemsRuntime.put_env(
            :bridge_for_teams_core,
            :cmft_station_roster_mod,
            prev_roster_mod
          )

      delete_cmft_org!(org_id)

      SalixStore.Repo.query!("DELETE FROM salix_stations WHERE tenant_id = $1", [tenant_id])
    end)

    BridgeForTeams.Repo.insert!(%BridgeForTeams.Schema.Organization{
      id: org_id,
      salix_tenant_id: tenant_id,
      slug: "r26-org-#{uniq}",
      name: "R26 Org #{uniq}",
      billing_account_id: "ba-r26-#{uniq}",
      created_at: now,
      updated_at: now
    })

    BridgeForTeams.Repo.insert_all("projects", [
      %{
        id: Ecto.UUID.dump!(proj_id),
        org_id: Ecto.UUID.dump!(org_id),
        slug: "r26-proj-#{uniq}",
        name: "R26 Proj #{uniq}",
        salix_group_id: group_id,
        execution_mode: "cmft",
        status: "active",
        created_at: now,
        updated_at: now
      }
    ])

    st_x = keypair().id
    {:ok, admitted_x, _} = SalixStore.Stations.admit(tenant_id, group_id, st_x, %{name: "R26 X"})
    # Simulate +20s clock skew on salix_stations.enrolled_at!
    future_ea = DateTime.add(admitted_x.enrolled_at, 20, :second)
    future_us = DateTime.to_unix(future_ea, :microsecond)

    SalixStore.Repo.query!(
      "UPDATE salix_stations SET enrolled_at = $1 WHERE id = $2",
      [future_ea, st_x]
    )

    BridgeForTeams.Repo.insert!(%BridgeForTeams.Schema.CmftSandbox{
      id: sbx_id,
      org_id: org_id,
      project_id: proj_id,
      salix_tenant_id: tenant_id,
      salix_group_id: group_id,
      sandbox_name: "r26-sbx-#{uniq}",
      state: "running",
      station_id: st_x,
      bound_station_enrolled_at_us: future_us,
      profile_revision: 1,
      binding_seq: 1
    })

    # ── P1: Attempt A unbinds st_x, Salix TX aborts; BEFORE A's delayed rollback runs,
    #    Attempt B takes over, commits in Salix, and confirms unbind! ──
    {:error, {:a_aborted, snap_a, gen_a, xid_a}} =
      SalixStore.Stations.admit(tenant_id, group_id, st_x, %{
        name: "R26 X",
        on_admit: fn row, enroll_xid ->
          gen = DateTime.to_unix(row.enrolled_at, :microsecond)

          {:ok, snap} =
            BridgeForTeams.Cmft.unregister_managed_station_with_rollback(st_x, gen,
              enroll_xid: enroll_xid
            )

          {:error, {:a_aborted, snap, gen, enroll_xid}}
        end
      })

    assert {:ok, :uncommitted} == SalixStore.Stations.enroll_attempt_status(st_x, gen_a, xid_a)

    # Attempt B runs under the SAME +20s clock skew (same gen_b == gen_a, distinct xid_b != xid_a),
    # takes over (bumping binding_seq!), COMMITS in Salix, and confirms!
    {:ok, _row_b, _, {gen_b, xid_b}} =
      SalixStore.Stations.admit(tenant_id, group_id, st_x, %{
        name: "R26 X",
        on_admit: fn row, enroll_xid ->
          gen = DateTime.to_unix(row.enrolled_at, :microsecond)
          assert gen == gen_a
          assert enroll_xid != xid_a

          {:ok, _snap_b} =
            BridgeForTeams.Cmft.unregister_managed_station_with_rollback(st_x, gen,
              enroll_xid: enroll_xid
            )

          {:ok, {gen, enroll_xid}}
        end
      })

    assert {:ok, :committed} == SalixStore.Stations.enroll_attempt_status(st_x, gen_b, xid_b)
    assert :ok == BridgeForTeams.Cmft.confirm_standard_unregister(st_x, gen_b)
    assert BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftSandbox, sbx_id).station_id == nil

    # Replay A's delayed rollback via BOTH restore_managed_station(snap_a),
    # raw legacy map %{cleared: snap_a.cleared}, AND rollback_standard_unregister(st_x, gen_a, enroll_xid: xid_a)!
    assert :ok == BridgeForTeams.Cmft.restore_managed_station(snap_a)
    assert :ok == BridgeForTeams.Cmft.restore_managed_station(%{cleared: snap_a.cleared})

    assert :ok ==
             BridgeForTeams.Cmft.rollback_standard_unregister(st_x, gen_a, enroll_xid: xid_a)

    # Sandbox binding MUST STAY nil!
    sbx_final = BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftSandbox, sbx_id)
    assert sbx_final.station_id == nil
    assert sbx_final.bound_station_enrolled_at_us == nil

    # ── P2-1: validate_enroll_token_v2 MUST return retryable :enrollment_in_progress /
    #    :station_roster_unavailable (NOT :token_expired_or_used / HTTP 410) when probe is
    #    :in_flight or times out, and succeed once :uncommitted! ──
    BridgeForTeams.Repo.insert!(%BridgeForTeams.Schema.CmftEnrollToken{
      id: tok_id,
      org_id: org_id,
      project_id: proj_id,
      sandbox_id: sbx_id,
      tenant_id: tenant_id,
      group_id: group_id,
      enroller_user_id: "r26-enroller",
      name: "R26 Token",
      secret_hash: :crypto.hash(:sha256, tok_sec),
      max_uses: 1,
      uses_count: 0,
      expires_at: DateTime.add(now, 3600, :second),
      created_at: now
    })

    st_tok = keypair().id

    {:ok, _snap_tok} =
      BridgeForTeams.Cmft.register_managed_station_with_rollback(
        sbx_id,
        st_tok,
        future_us + 999,
        enroll_token: %{
          tenant_id: tenant_id,
          group_id: group_id,
          token_id: tok_id,
          secret: tok_sec
        }
      )

    # Probe timeout -> retryable :station_roster_unavailable (NOT :token_expired_or_used!)
    SystemsRuntime.put_env(:bridge_for_teams_core, :cmft_station_roster_mod, R25TimeoutRosterStub)

    assert {:error, :station_roster_unavailable} ==
             BridgeForTeams.Cmft.validate_enroll_token_v2(
               tenant_id,
               group_id,
               tok_id,
               tok_sec,
               st_tok
             )

    # Probe :in_flight -> retryable :enrollment_in_progress (NOT :token_expired_or_used!)
    SystemsRuntime.put_env(
      :bridge_for_teams_core,
      :cmft_station_roster_mod,
      R26InFlightRosterStub
    )

    assert {:error, :enrollment_in_progress} ==
             BridgeForTeams.Cmft.validate_enroll_token_v2(
               tenant_id,
               group_id,
               tok_id,
               tok_sec,
               st_tok
             )

    # Real Salix probe confirms :uncommitted -> SAME token validates cleanly!
    if is_nil(prev_roster_mod),
      do: SystemsRuntime.delete_env(:bridge_for_teams_core, :cmft_station_roster_mod),
      else:
        SystemsRuntime.put_env(:bridge_for_teams_core, :cmft_station_roster_mod, prev_roster_mod)

    assert {:ok, %{"sandbox_id" => ^sbx_id}} =
             BridgeForTeams.Cmft.validate_enroll_token_v2(
               tenant_id,
               group_id,
               tok_id,
               tok_sec,
               st_tok
             )
  end

  defp cmft_org_project!(tenant_id, group_id, now, opts) do
    {org_tag, org_name, billing_tag} = Keyword.fetch!(opts, :org)
    {proj_tag, proj_name} = Keyword.fetch!(opts, :project)
    org_id = hashed_uuid(org_tag)
    proj_id = hashed_uuid(proj_tag)

    BridgeForTeams.Repo.insert!(%BridgeForTeams.Schema.Organization{
      id: org_id,
      name: org_name,
      slug: "#{org_tag}-#{SystemsRuntime.Proc.unique_integer([:positive])}",
      billing_account_id: "#{billing_tag}_#{SystemsRuntime.Proc.unique_integer([:positive])}",
      salix_tenant_id: tenant_id,
      status: "active"
    })

    BridgeForTeams.Repo.insert_all("projects", [
      %{
        id: Ecto.UUID.dump!(proj_id),
        org_id: Ecto.UUID.dump!(org_id),
        name: proj_name,
        slug: "#{proj_tag}-#{SystemsRuntime.Proc.unique_integer([:positive])}",
        salix_group_id: group_id,
        execution_mode: "cmft",
        status: "active",
        created_at: now,
        updated_at: now
      }
    ])

    {org_id, proj_id}
  end

  defp hashed_uuid(tag) do
    :crypto.hash(:sha256, "#{tag}-#{SystemsRuntime.Proc.unique_integer([:positive])}")
    |> binary_part(0, 16)
    |> Ecto.UUID.load!()
  end

  defp delete_cmft_org!(org_id) do
    for sql <- [
          "DELETE FROM cmft_enroll_tokens WHERE org_id = $1",
          "DELETE FROM cmft_sandboxes WHERE org_id = $1",
          "DELETE FROM projects WHERE org_id = $1",
          "DELETE FROM organizations WHERE id = $1"
        ],
        do: BridgeForTeams.Repo.query!(sql, [Ecto.UUID.dump!(org_id)])
  end

  defp ready_workspace!(user) do
    ws = workspace!(user)

    router =
      SalixAgent.TestSupport.create_control_agent_in_group!(
        ws.salix_tenant_id,
        ws.salix_group_id,
        %{"name" => "Router", "role" => "router"}
      )

    {:ok, _} =
      Salix.Control.Groups.update(
        ws.salix_group_id,
        %{"router_agent_id" => router["agent_id"]},
        ws.salix_tenant_id
      )

    %{
      "id" => ws.id,
      "salix_tenant_id" => ws.salix_tenant_id,
      "default_group_id" => ws.salix_group_id
    }
  end

  test "deleting an enrolled station's device removes its station row and closes its presence socket with 4004",
       ctx do
    ws = ready_workspace!(ctx.user)
    ws_id = ws["id"]
    tenant_id = ws["salix_tenant_id"]
    station = keypair()

    tok_resp =
      post(ctx, ctx.session, "/v1/comma/workspaces/#{ws_id}/stations/enrollments", %{
        "name" => "Enrolled Mac"
      })

    assert tok_resp.status == 200
    enroll_tok = tok_resp.body["token"]
    sig = sign(station, Comma.Stations.Signature.enroll_message(@origin, enroll_tok, station.id))

    enrolled =
      CommaWeb.TestSupport.RouterClient.request!(:post, "/v1/comma/stations/enroll",
        json: %{"token" => enroll_tok, "station" => station.id, "signature" => sig},
        retry: false
      )

    assert enrolled.status == 200
    connector_tok = enrolled.body["connector"]["token"]

    assert {:ok, ^tenant_id, rec} =
             SalixEnv.ConnectorTokens.validate_connector_token(connector_tok)

    device_id = rec["device_id"]

    {:ok, _sock} = Station.start(ctx.base, station)

    SystemsRuntime.Proc.receive do
      {:frame, %{"type" => "state"}} -> :ok
    end

    listed_before = get(ctx, "/v1/comma/workspaces/#{ws_id}/stations")
    assert listed_before.status == 200
    assert Enum.any?(listed_before.body["stations"], &(&1["id"] == station.id and &1["online"]))

    del_resp = delete(ctx, "/v1/comma/workspaces/#{ws_id}/devices/#{device_id}")
    assert del_resp.status == 200
    assert del_resp.body["removed"] == true

    SystemsRuntime.Proc.receive do
      {:closed, {:remote, 4004, "station_removed"}} -> :ok
    end

    assert {:error, %WebSockex.RequestError{code: 404}} = Station.start(ctx.base, station)

    listed_after = get(ctx, "/v1/comma/workspaces/#{ws_id}/stations")
    assert listed_after.status == 200
    refute Enum.any?(listed_after.body["stations"], &(&1["id"] == station.id))
  end

  test "removing a stale enrolled device fences on enrolled_station_at and preserves a newer re-enrollment",
       ctx do
    ws = ready_workspace!(ctx.user)
    ws_id = ws["id"]
    tenant_id = ws["salix_tenant_id"]
    group_id = ws["default_group_id"]
    owner_id = ctx.user["id"]
    station = keypair()

    # Mint an older device claiming an earlier enrollment timestamp T1 for station.id.
    t1_us = 1_700_000_000_000_000

    assert {:ok, stale_tok} =
             SalixEnv.ConnectorTokens.create_group_connector_token(group_id, tenant_id, %{
               "name" => "Stale Enrolled Device",
               "meta" => %{
                 "owner_user_id" => owner_id,
                 "workspace_id" => ws_id,
                 "surface" => "comma",
                 "enrolled_station_id" => station.id,
                 "enrolled_station_at" => t1_us
               }
             })

    # Re-enroll station.id now (T2 > T1).
    tok_resp =
      post(ctx, ctx.session, "/v1/comma/workspaces/#{ws_id}/stations/enrollments", %{
        "name" => "Fresh Enrolled Mac"
      })

    assert tok_resp.status == 200
    enroll_tok = tok_resp.body["token"]
    sig = sign(station, Comma.Stations.Signature.enroll_message(@origin, enroll_tok, station.id))

    enrolled =
      CommaWeb.TestSupport.RouterClient.request!(:post, "/v1/comma/stations/enroll",
        json: %{"token" => enroll_tok, "station" => station.id, "signature" => sig},
        retry: false
      )

    assert enrolled.status == 200

    del_stale = delete(ctx, "/v1/comma/workspaces/#{ws_id}/devices/#{stale_tok["device_id"]}")
    assert del_stale.status == 200
    assert del_stale.body["removed"] == true

    listed = get(ctx, "/v1/comma/workspaces/#{ws_id}/stations")
    assert listed.status == 200
    assert Enum.any?(listed.body["stations"], &(&1["id"] == station.id))
  end

  test "deleting an independent desktop device preserves enrolled stations and pre-existing orphaned stations self-heal",
       ctx do
    ws = ready_workspace!(ctx.user)
    ws_id = ws["id"]
    tenant_id = ws["salix_tenant_id"]
    group_id = ws["default_group_id"]
    owner_id = ctx.user["id"]
    station = keypair()

    assert {:ok, desktop_tok} =
             SalixEnv.ConnectorTokens.create_group_connector_token(group_id, tenant_id, %{
               "name" => "Desktop Built-in",
               "meta" => %{
                 "owner_user_id" => owner_id,
                 "workspace_id" => ws_id,
                 "surface" => "comma",
                 "credential_origin" => "workspace_connector"
               }
             })

    tok_resp =
      post(ctx, ctx.session, "/v1/comma/workspaces/#{ws_id}/stations/enrollments", %{
        "name" => "CLI Station"
      })

    assert tok_resp.status == 200
    enroll_tok = tok_resp.body["token"]
    sig = sign(station, Comma.Stations.Signature.enroll_message(@origin, enroll_tok, station.id))

    enrolled =
      CommaWeb.TestSupport.RouterClient.request!(:post, "/v1/comma/stations/enroll",
        json: %{"token" => enroll_tok, "station" => station.id, "signature" => sig},
        retry: false
      )

    assert enrolled.status == 200
    connector_tok = enrolled.body["connector"]["token"]

    assert {:ok, ^tenant_id, rec} =
             SalixEnv.ConnectorTokens.validate_connector_token(connector_tok)

    # Deleting the independent desktop device leaves the enrolled station untouched.
    del_desktop = delete(ctx, "/v1/comma/workspaces/#{ws_id}/devices/#{desktop_tok["device_id"]}")
    assert del_desktop.status == 200

    listed = get(ctx, "/v1/comma/workspaces/#{ws_id}/stations")
    assert Enum.any?(listed.body["stations"], &(&1["id"] == station.id))

    # Simulate a pre-existing orphan created before coupled removal existed:
    # delete only the Registry device record while leaving SalixStore.Stations active.
    {:ok, _sock} = Station.start(ctx.base, station)

    SystemsRuntime.Proc.receive do
      {:frame, %{"type" => "state"}} -> :ok
    end

    assert {:ok, _} = SalixEnv.Registry.delete_device(tenant_id, group_id, rec["device_id"])

    meta = Map.put(rec["meta"] || %{}, "device_id", rec["device_id"])

    assert :ok =
             SalixEnv.ConnectorTokens.reconcile_deleted_device_station(tenant_id, group_id, meta)

    SystemsRuntime.Proc.receive do
      {:closed, {:remote, 4004, "station_removed"}} -> :ok
    end

    assert {:error, %WebSockex.RequestError{code: 404}} = Station.start(ctx.base, station)

    listed_healed = get(ctx, "/v1/comma/workspaces/#{ws_id}/stations")
    refute Enum.any?(listed_healed.body["stations"], &(&1["id"] == station.id))
  end

  test "removing or reconciling a legacy device with nil enrolled_station_at never clobbers a re-enrolled station",
       ctx do
    ws = ready_workspace!(ctx.user)
    ws_id = ws["id"]
    tenant_id = ws["salix_tenant_id"]
    group_id = ws["default_group_id"]
    owner_id = ctx.user["id"]
    station = keypair()

    assert {:error, {:bad_request, _}} =
             SalixEnv.ConnectorTokens.create_group_connector_token(group_id, tenant_id, %{
               "name" => "Rejected Nil Timestamp Device",
               "meta" => %{
                 "owner_user_id" => owner_id,
                 "workspace_id" => ws_id,
                 "surface" => "comma",
                 "enrolled_station_id" => station.id,
                 "enrolled_station_at" => nil
               }
             })

    assert {:ok, legacy_tok} =
             SalixEnv.ConnectorTokens.create_group_connector_token(group_id, tenant_id, %{
               "name" => "Legacy Nil Timestamp Device",
               "meta" => %{
                 "owner_user_id" => owner_id,
                 "workspace_id" => ws_id,
                 "surface" => "comma"
               }
             })

    device_key = SalixStore.Keys.ctl_group_device(tenant_id, group_id, legacy_tok["device_id"])

    assert {:ok, device_rec} =
             SalixEnv.Registry.get_device(tenant_id, group_id, legacy_tok["device_id"])

    corrupted_rec =
      Map.put(
        device_rec,
        "meta",
        Map.merge(device_rec["meta"] || %{}, %{
          "enrolled_station_id" => station.id,
          "enrolled_station_at" => nil
        })
      )

    assert {:ok, _} = SalixStore.S3.put(device_key, Jason.encode!(corrupted_rec))

    tok_resp =
      post(ctx, ctx.session, "/v1/comma/workspaces/#{ws_id}/stations/enrollments", %{
        "name" => "Re-enrolled Mac"
      })

    assert tok_resp.status == 200
    enroll_tok = tok_resp.body["token"]
    sig = sign(station, Comma.Stations.Signature.enroll_message(@origin, enroll_tok, station.id))

    enrolled =
      CommaWeb.TestSupport.RouterClient.request!(:post, "/v1/comma/stations/enroll",
        json: %{"token" => enroll_tok, "station" => station.id, "signature" => sig},
        retry: false
      )

    assert enrolled.status == 200

    del_legacy = delete(ctx, "/v1/comma/workspaces/#{ws_id}/devices/#{legacy_tok["device_id"]}")
    assert del_legacy.status == 200
    assert del_legacy.body["removed"] == true

    assert :ok =
             SalixEnv.ConnectorTokens.reconcile_deleted_device_station(tenant_id, group_id, %{
               "device_id" => legacy_tok["device_id"],
               "enrolled_station_id" => station.id,
               "enrolled_station_at" => nil
             })

    listed = get(ctx, "/v1/comma/workspaces/#{ws_id}/stations")
    assert listed.status == 200
    assert Enum.any?(listed.body["stations"], &(&1["id"] == station.id))
  end

  test "pre-6935 orphaned enrolled station without any Registry device is surfaced in Devices and removable with 4004 disconnect",
       ctx do
    ws = ready_workspace!(ctx.user)
    ws_id = ws["id"]
    tenant_id = ws["salix_tenant_id"]
    group_id = ws["default_group_id"]
    station = keypair()

    # Directly admit a pre-#6935 enrolled station row that never minted a Registry device or StationDeviceLookup entry.
    assert {:ok, _, _} =
             SalixStore.Stations.admit(tenant_id, group_id, station.id, %{
               name: "Legacy CLI Mac",
               enrolled_by: ctx.user["id"]
             })

    {:ok, _sock} = Station.start(ctx.base, station)

    SystemsRuntime.Proc.receive do
      {:frame, %{"type" => "state"}} -> :ok
    end

    orphan_device_id = "station_" <> station.id

    # Stale lookup entries whose S3 device record is already `:not_found` are self-healed on read.
    assert :ok =
             SalixStore.StationDeviceLookup.record(
               tenant_id,
               group_id,
               "dev_swept_stale",
               station.id,
               ctx.user["id"]
             )

    # A non-`:not_found` S3 read error in `check_orphan_enrolled_station` fails closed:
    # use a `dev-sbx-*` key so `page_owned_by_group` (`coding_sandboxes: :exclude`) skips it
    # and `check_orphan_enrolled_station` exercises `Registry.get_device/3` directly.
    corrupt_dev_id = "dev-sbx-s3-corrupt"
    corrupt_s3_key = SalixStore.Keys.ctl_group_device(tenant_id, group_id, corrupt_dev_id)

    on_exit(fn ->
      _ = SalixStore.S3.delete(corrupt_s3_key)
      _ = SalixStore.StationDeviceLookup.remove(tenant_id, group_id, corrupt_dev_id)
    end)

    assert {:ok, _} = SalixStore.S3.put(corrupt_s3_key, "[]")

    assert :ok =
             SalixStore.StationDeviceLookup.record(
               tenant_id,
               group_id,
               corrupt_dev_id,
               station.id,
               ctx.user["id"]
             )

    degraded_list = get(ctx, "/v1/comma/workspaces/#{ws_id}/devices")
    assert degraded_list.status == 200
    refute Enum.any?(degraded_list.body["devices"], &(&1["device_id"] == orphan_device_id))

    degraded_del = delete(ctx, "/v1/comma/workspaces/#{ws_id}/devices/#{orphan_device_id}")
    assert degraded_del.status == 503

    still_online = get(ctx, "/v1/comma/workspaces/#{ws_id}/stations")
    assert still_online.status == 200
    assert Enum.any?(still_online.body["stations"], &(&1["id"] == station.id and &1["online"]))

    assert :ok = SalixStore.S3.delete(corrupt_s3_key)

    # Once every lookup entry resolves to `:not_found`, stale lookup rows are pruned and `limit` is strictly respected.
    assert {:ok, live_tok} =
             SalixEnv.ConnectorTokens.create_group_connector_token(group_id, tenant_id, %{
               "name" => "Active Desktop Mac",
               "meta" => %{
                 "owner_user_id" => ctx.user["id"],
                 "workspace_id" => ws_id,
                 "surface" => "comma"
               }
             })

    assert {:ok, ^tenant_id, live_rec} =
             SalixEnv.ConnectorTokens.validate_connector_token(live_tok["token"])

    assert {:ok, _run_id, _device} =
             SalixEnv.Registry.connect(
               to_string(node()),
               %{
                 "tenant_id" => tenant_id,
                 "group_id" => group_id,
                 "device_id" => live_tok["device_id"],
                 "connector_id" => live_rec["connector_id"],
                 "owner_user_id" => ctx.user["id"],
                 "workspace_id" => ws_id,
                 "surface" => "comma"
               },
               credential_generation: live_rec["credential_generation"],
               connection_generation: 1,
               transport_id: "orphan-limit-cap-test"
             )

    capped_resp = get(ctx, "/v1/comma/workspaces/#{ws_id}/devices?limit=1")
    assert capped_resp.status == 200
    assert length(capped_resp.body["devices"]) == 1

    devices_resp = get(ctx, "/v1/comma/workspaces/#{ws_id}/devices?limit=2")
    assert devices_resp.status == 200
    assert length(devices_resp.body["devices"]) == 2

    assert SalixStore.StationDeviceLookup.devices_of_station(tenant_id, group_id, station.id) ==
             []

    orphan_entry =
      Enum.find(devices_resp.body["devices"], &(&1["device_id"] == orphan_device_id))

    assert orphan_entry != nil
    assert orphan_entry["name"] == "Legacy CLI Mac"
    assert orphan_entry["station_id"] == station.id
    assert orphan_entry["status"] == "disconnected"
    assert is_integer(orphan_entry["updated_at"])

    get_resp = get(ctx, "/v1/comma/workspaces/#{ws_id}/devices/#{orphan_device_id}")
    assert get_resp.status == 200
    assert get_resp.body["station_id"] == station.id

    rename_resp =
      CommaWeb.TestSupport.RouterClient.request!(
        :put,
        "/v1/comma/workspaces/#{ws_id}/devices/#{orphan_device_id}",
        json: %{"name" => "Old LaunchAgent Mac"},
        headers: auth(ctx.session),
        retry: false
      )

    assert rename_resp.status == 200
    assert rename_resp.body["name"] == "Old LaunchAgent Mac"

    del_resp = delete(ctx, "/v1/comma/workspaces/#{ws_id}/devices/#{orphan_device_id}")
    assert del_resp.status == 200
    assert del_resp.body["removed"] == true

    SystemsRuntime.Proc.receive do
      {:closed, {:remote, 4004, "station_removed"}} -> :ok
    end

    assert {:error, %WebSockex.RequestError{code: 404}} = Station.start(ctx.base, station)

    devices_after = get(ctx, "/v1/comma/workspaces/#{ws_id}/devices")
    refute Enum.any?(devices_after.body["devices"], &(&1["device_id"] == orphan_device_id))
  end
end
