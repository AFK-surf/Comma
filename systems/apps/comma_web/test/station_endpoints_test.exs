defmodule CommaWeb.StationEndpointsTest do
  require SystemsRuntime.Proc

  use SystemsClock.Case, async: false

  alias Comma.{Accounts, Repo}
  alias Comma.Data.{Workspace, WorkspaceMembership}
  alias SalixStore.Ids

  @origin "https://api.comma.test"
  @sse_wait_ms 5_000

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

    server =
      start_supervised!(
        {Bandit, plug: CommaWeb.Router, ip: {127, 0, 0, 1}, port: 0, startup_log: false}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    %{user: user, session: session, workspace: workspace, base: "http://127.0.0.1:#{port}"}
  end

  test "a member's device relays its packets to the Group's stations through Comma, once per ticket",
       ctx do
    ticket = fn session ->
      Req.post!(ctx.base <> "/v1/comma/workspaces/#{ctx.workspace.id}/station-relay",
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

  test "install script and release manifest are public", ctx do
    assert %{status: 200, body: script} =
             Req.get!(ctx.base <> "/stations/install.sh", retry: false)

    assert script =~ ~s(origin="#{@origin}")
    assert script =~ ~s(token="${1:-}")
    assert script =~ ~s(station enroll "$origin" "$token" --provider comma)
    assert script =~ ~s(releases="https://cue-release.afk.surf/station-release")
    assert script =~ ~s(release_commit="#{String.duplicate("ab", 20)}")

    assert script =~
             ~s(artifact="https://cue-release.afk.surf/station-release/comma-station-darwin-arm64.tar.gz")

    assert %{status: 200, body: %{"version" => "0.1.42", "build" => 42}} =
             Req.get!(ctx.base <> "/stations/releases/station.json", retry: false)

    assert %{status: 404} =
             Req.get!(ctx.base <> "/stations/releases/station-beta.json", retry: false)

    # Without an inline manifest it follows the manifest URL (the latest Comma
    # one by default); an unreachable source answers 503.
    SystemsRuntime.put_env(
      :comma_core,
      :stations,
      SystemsRuntime.get_env(:comma_core, :stations)
      |> Keyword.delete(:release_manifest)
      |> Keyword.put(:release_manifest_url, "http://127.0.0.1:1/station.json")
    )

    assert %{status: 503} = Req.get!(ctx.base <> "/stations/releases/station.json", retry: false)
  end

  test "device tools ride the presence socket: sent, answered, unreachable and lost", ctx do
    token = enrollment_token(ctx)
    station = keypair()
    assert %{status: 200} = enroll(ctx, station, token)
    {:ok, socket} = Station.start(ctx.base, station)
    assert_receive {:frame, %{"type" => "state"}}, 5_000

    request = fn id ->
      %{"op" => "exec", "id" => id, "args" => %{"command" => "true"}, "context" => %{}}
    end

    call =
      SystemsRuntime.Task.async(fn -> CommaWeb.StationTools.call(station.id, request.("r1")) end)

    assert_receive {:frame, %{"type" => "tool", "id" => "r1", "request" => %{"op" => "exec"}}},
                   5_000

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

    assert_receive {:frame, %{"type" => "tool", "id" => "r2"}}, 5_000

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

    assert_receive {:frame, %{"type" => "tool", "id" => "r3"}}, 5_000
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
  test "install script leaves a station enrolled elsewhere untouched unless asked to move it",
       ctx do
    %{status: 200, body: script} = Req.get!(ctx.base <> "/stations/install.sh", retry: false)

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
  test "an update moves a Comma station out of ~/.stillfail, and leaves a still.fail station there",
       ctx do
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

    %{status: 200, body: script} = Req.get!(ctx.base <> "/stations/install.sh", retry: false)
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

  test "install script verifies the service is running, stops moved legacy services, and explains expired tokens",
       ctx do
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

    %{status: 200, body: script} = Req.get!(ctx.base <> "/stations/install.sh", retry: false)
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
  test "install script installs only the release the manifest pins", ctx do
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

      %{status: 200, body: script} = Req.get!(ctx.base <> "/stations/install.sh", retry: false)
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

    assert %{status: 503} = Req.get!(ctx.base <> "/stations/install.sh", retry: false)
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

    assert_receive {:frame, state}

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
    assert_receive :pong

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

    assert_receive {:frame, %{"type" => "state", "name" => "Desk"}}
    assert_sse(events, "stations", %{})

    # Signing out a Comma session revokes its credentials at the station.
    {:ok, other} = Accounts.create_session(ctx.user["id"])
    :ok = Accounts.revoke_session_token(other["token"])
    other_id = other["id"]

    assert_receive {:frame, %{"type" => "revoke", "kind" => "sid", "id" => ^other_id, "at" => _}}

    assert %{status: 200} =
             delete(ctx, "/v1/comma/workspaces/#{ctx.workspace.id}/stations/#{station.id}")

    assert_receive {:closed, {:remote, 4004, "station_removed"}}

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
    assert_receive {:frame, %{"type" => "state"}}
    {:ok, _second} = Station.start(ctx.base, station)
    assert_receive {:closed, {:remote, 4000, "replaced"}}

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
             Req.post!(ctx.base <> "/v1/comma/stations/notify",
               body: body,
               headers: headers.(signature),
               retry: false
             )

    assert %{status: 401} =
             Req.post!(ctx.base <> "/v1/comma/stations/notify",
               body: body,
               headers: headers.(sign(keypair(), "x")),
               retry: false
             )
  end

  # Owner decision, 2026-12-01: a Team Workspace runs only in the cloud, never
  # on a member's own computer. A token issued before is refused too.
  test "a Team Workspace enrolls, installs, meshes and places Tasks on no computer",
       ctx do
    ws = "/v1/comma/workspaces/#{ctx.workspace.id}"
    personal_token = enrollment_token(ctx)

    team!(ctx.workspace)

    # A token issued before is refused before it is consumed.
    assert %{status: 403, body: %{"error" => "forbidden"}} =
             enroll(ctx, keypair(), personal_token)

    assert %{status: 403} = post(ctx, ctx.session, ws <> "/stations/enrollments", %{})
    assert %{status: 403} = post(ctx, ctx.session, ws <> "/connector-token", %{})

    assert %{status: 403} =
             post(ctx, ctx.session, ws <> "/connector-token", %{"installation" => true})

    assert %{status: 403} =
             post(ctx, ctx.session, ws <> "/local-file-refs", %{
               "stable_device_id" => "dev-desktop",
               "local_file_ref" => "lfr_1"
             })

    assert %{status: 403} =
             post(ctx, ctx.session, ws <> "/compute-nodes/agent-vmm/registrations", %{})

    # The Router's install tool and a device's own mesh are refused as well.
    tenant = ctx.workspace.salix_tenant_id
    group = ctx.workspace.salix_group_id

    assert {:error, :team_workspace_cloud_only} =
             CommaWeb.Stations.DeviceInstall.station_command(tenant, group, "Mac", %{
               user_id: ctx.user["id"]
             })

    assert {:error, :forbidden} = Comma.Stations.device_mesh(tenant, group, ctx.user["id"])

    # A phone's scan of a nearby device is ignored: no offer, no Message.
    assert %{status: 202, body: %{"devices" => [%{"outcome" => "ignored"}]}} =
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

    # Tasks: a station, the Cloud VM or a Worker bound to either is refused;
    # automatic placement takes a sandbox and offers no computer.
    scope = %{tenant_id: tenant, group_id: group, agent_id: "agt_any"}

    for place <- [%{"kind" => "station", "device_id" => "dev-desktop"}, %{"kind" => "cloud_vm"}] do
      assert {:error, :team_workspace_cloud_only} =
               Salix.Bindings.AgentConversations.runs_on(scope, place)

      assert {:error, {:bad_request, "a Team Workspace runs only in the cloud" <> _}} =
               SalixAgent.StationBinding.runs_on(place, group)
    end

    assert {:error, :team_workspace_cloud_only} =
             SalixAgent.TaskPlace.put(tenant, group, %{
               "kind" => "station",
               "device_id" => "dev-desktop"
             })

    assert {:ok, []} = SalixWeb.TaskStations.personal_computers(scope)

    refute Salix.Bindings.AgentConversations.runs_on(scope, %{"kind" => "sandbox"}) ==
             {:error, :team_workspace_cloud_only}

    assert {:ok, %{"kind" => "sandbox"}} =
             SalixAgent.StationBinding.runs_on(%{"kind" => "sandbox"}, group)
  end

  test "a personal Workspace's Task may still name a computer", ctx do
    group = ctx.workspace.salix_group_id
    scope = %{tenant_id: ctx.workspace.salix_tenant_id, group_id: group, agent_id: "agt_any"}
    place = %{"kind" => "station", "device_id" => "dev-desktop"}

    refute SalixAgent.TeamWorkspace.cloud_only?(group)

    refute Salix.Bindings.AgentConversations.runs_on(scope, place) ==
             {:error, :team_workspace_cloud_only}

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

  defp assert_sse(resp, event, expected) do
    deadline = SystemsClock.monotonic_time(:millisecond) + @sse_wait_ms
    assert_sse(resp, event, expected, deadline, "")
  end

  defp assert_sse(resp, event, expected, deadline, buffer) do
    case String.split(buffer, "\n\n", parts: 2) do
      [frame, rest] ->
        if String.contains?(frame, "event: #{event}\n") do
          [_, data] = String.split(frame, "data: ", parts: 2)
          decoded = Jason.decode!(data)
          assert Map.take(decoded, Map.keys(expected)) == expected
        else
          assert_sse(resp, event, expected, deadline, rest)
        end

      [_partial] ->
        case next_sse_message(resp, deadline, "no SSE #{event} event") do
          {:ok, chunks} ->
            data = for {:data, d} <- chunks, into: "", do: d
            assert_sse(resp, event, expected, deadline, buffer <> data)

          :unknown ->
            assert_sse(resp, event, expected, deadline, buffer)
        end
    end
  end

  defp assert_sse_closed(resp) do
    deadline = SystemsClock.monotonic_time(:millisecond) + @sse_wait_ms
    assert_sse_closed(resp, deadline)
  end

  defp assert_sse_closed(resp, deadline) do
    case next_sse_message(resp, deadline, "SSE stream still open") do
      {:ok, chunks} -> if :done in chunks, do: :ok, else: assert_sse_closed(resp, deadline)
      {:error, _} -> :ok
      :unknown -> assert_sse_closed(resp, deadline)
    end
  end

  defp next_sse_message(resp, deadline, error) do
    remaining = deadline - SystemsClock.monotonic_time(:millisecond)
    if remaining <= 0, do: flunk(error)

    SystemsRuntime.Proc.receive do
      message
      when message != :pong and
             not (is_tuple(message) and elem(message, 0) in [:frame, :closed]) ->
        Req.parse_message(resp, message)
    after
      remaining -> flunk(error)
    end
  end

  defp auth(nil), do: []
  defp auth(session), do: [{"authorization", "Bearer " <> session["token"]}]

  defp post(ctx, session, path, body),
    do: Req.post!(ctx.base <> path, json: body, headers: auth(session), retry: false)

  defp get(ctx, path), do: Req.get!(ctx.base <> path, headers: auth(ctx.session), retry: false)

  defp patch(ctx, path, body),
    do: Req.patch!(ctx.base <> path, json: body, headers: auth(ctx.session), retry: false)

  defp delete(ctx, path),
    do: Req.delete!(ctx.base <> path, headers: auth(ctx.session), retry: false)

  defp keypair do
    {public, seed} = SystemsRuntime.Proc.generate_key(:eddsa, :ed25519)
    %{id: Base.encode16(public, case: :lower), seed: seed}
  end

  def sign(station, message),
    do:
      SystemsRuntime.Proc.sign(:eddsa, :none, message, [station.seed, :ed25519])
      |> Base.encode16(case: :lower)
end
