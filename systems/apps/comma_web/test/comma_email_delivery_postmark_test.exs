defmodule CommaWeb.EmailDeliveryPostmarkTest do
  use Comma.DataCase, async: false
  setup {Comma.AuthAbuseTestSupport, :setup}

  use SalixAgent.TestSupport.Settle, scope: ["Elixir.CommaWeb", "Elixir.Comma"]
  import Plug.Conn
  import Plug.Test
  import ExUnit.CaptureLog

  alias Comma.AuthChallengeStore.Redis
  alias Comma.EmailDelivery.Postmark

  @redis_url System.get_env("COMMA_TEST_REDIS_URL", "redis://127.0.0.1:6379/0")
  @router_opts CommaWeb.Router.init([])

  defmodule MockPostmark do
    @behaviour Plug
    import Plug.Conn

    def start_link(_opts), do: Agent.start_link(fn -> [] end, name: __MODULE__)
    def child_spec(_opts), do: %{id: __MODULE__, start: {__MODULE__, :start_link, [[]]}}
    def requests, do: __MODULE__ |> Agent.get(& &1) |> Enum.reverse()

    @impl true
    def init(opts), do: opts

    @impl true
    def call(%{method: "POST", request_path: "/email"} = conn, _opts) do
      {:ok, raw_body, conn} = read_body(conn)
      body = Jason.decode!(raw_body)
      token = conn |> get_req_header("x-postmark-server-token") |> List.first()
      Agent.update(__MODULE__, &[%{body: body, token: token} | &1])

      {status, response} = response_for(body["To"])

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(status, Jason.encode!(response))
    end

    def call(conn, _opts), do: send_resp(conn, 404, "not found")

    defp response_for("inactive-200@example.com"), do: {200, %{"ErrorCode" => 406}}
    defp response_for("inactive-401@example.com"), do: {401, %{"ErrorCode" => 406}}
    defp response_for("inactive-503@example.com"), do: {503, %{"ErrorCode" => 406}}
    defp response_for("inactive-other@example.com"), do: {418, %{"ErrorCode" => 406}}
    defp response_for("inactive-" <> _rest), do: {422, %{"ErrorCode" => 406}}
    defp response_for("provider-503-406-" <> _rest), do: {503, %{"ErrorCode" => 406}}
    defp response_for("invalid-request@example.com"), do: {422, %{"ErrorCode" => 300}}
    defp response_for("unauthorized@example.com"), do: {401, %{"ErrorCode" => 10}}
    defp response_for("unknown-error@example.com"), do: {418, %{"ErrorCode" => 9999}}
    defp response_for("unavailable-" <> _rest), do: {503, %{"ErrorCode" => 0}}
    defp response_for("unavailable@example.com"), do: {503, %{"ErrorCode" => 0}}

    defp response_for(recipient) do
      if String.contains?(recipient, "..") or String.contains?(recipient, "?") do
        {422, %{"ErrorCode" => 300}}
      else
        {200, %{"ErrorCode" => 0}}
      end
    end
  end

  setup do
    start_supervised!(MockPostmark)

    port = SalixIM.TestSupport.BanditServer.start_plug!(MockPostmark)

    assert is_integer(port)

    previous = %{
      base_url: SystemsRuntime.get_env(:salix_store, :postmark_base_url),
      token: SystemsRuntime.get_env(:salix_store, :postmark_server_token),
      mail: SystemsRuntime.get_env(:comma_core, :mail),
      auth: SystemsRuntime.get_env(:comma_core, :auth)
    }

    SystemsRuntime.put_env(:salix_store, :postmark_base_url, "http://127.0.0.1:#{port}")
    SystemsRuntime.put_env(:salix_store, :postmark_server_token, "comma-postmark-token")
    SystemsRuntime.put_env(:comma_core, :mail, from: "login@comma.test")

    on_exit(fn ->
      restore_env(:salix_store, :postmark_base_url, previous.base_url)
      restore_env(:salix_store, :postmark_server_token, previous.token)
      restore_env(:comma_core, :mail, previous.mail)
      restore_env(:comma_core, :auth, previous.auth)
      Comma.AuthChallengeStore.Memory.reset!()
    end)

    :ok
  end

  test "Postmark sends the selected locale in both alternatives" do
    assert :ok =
             Postmark.send_login_code("lin@example.com", "123456", %{
               "locale" => "zh",
               "purpose" => "google_link"
             })

    assert [%{body: mail}] = MockPostmark.requests()
    assert mail["Subject"] =~ "关联 Google"
    assert mail["TextBody"] =~ "验证码"
    assert mail["HtmlBody"] =~ ~s(lang="zh-Hans")
  end

  test "sends distinct login and Google-link OTP messages through the shared Postmark adapter" do
    assert :ok = Postmark.send_login_code("person@example.com", "123456", %{})

    assert :ok =
             Postmark.send_login_code("link@example.com", "654321", %{purpose: "google_link"})

    assert [
             %{token: "comma-postmark-token", body: login_body},
             %{token: "comma-postmark-token", body: link_body}
           ] = MockPostmark.requests()

    assert login_body["From"] == "login@comma.test"
    assert login_body["To"] == "person@example.com"
    assert login_body["Subject"] == "Your Comma login code"
    assert login_body["TextBody"] =~ "login verification code is 123456"
    assert login_body["MessageStream"] == "outbound"
    assert login_body["HtmlBody"] =~ "123456"
    origin = SystemsRuntime.fetch_env!(:comma_web, :web_cookie_origin)
    assert login_body["HtmlBody"] =~ ~s(src="#{origin}/brand/comma/icon.png")
    assert Map.get(login_body, "Attachments", []) == []
    assert Map.get(link_body, "Attachments", []) == []

    assert link_body["From"] == "login@comma.test"
    assert link_body["To"] == "link@example.com"
    assert link_body["Subject"] == "Confirm your Google account link"
    assert link_body["TextBody"] =~ "Google account linking code is 654321"
    assert link_body["TextBody"] =~ "only if you started linking Google"
    assert link_body["MessageStream"] == "outbound"
    assert link_body["HtmlBody"] =~ "654321"
    assert link_body["HtmlBody"] =~ "only if you started linking Google"
  end

  test "logs only classifications for rejected and unavailable login deliveries" do
    for {email, status, code, outcome} <- [
          {"inactive-user@example.com", 422, 406, :recipient_rejected},
          {"invalid-request@example.com", 422, 300, :provider_unavailable},
          {"unauthorized@example.com", 401, 10, :provider_unavailable}
        ] do
      log =
        delivery_log(email, fn ->
          assert {:error, ^outcome} = Postmark.send_login_code(email, "654321", %{})
        end)

      assert log =~ "operation=login_code"
      assert log =~ "outcome=#{outcome}"
      assert log =~ "http_status=#{status}"
      assert log =~ "postmark_error_code=#{code}"
    end
  end

  test "logs transport and configuration failures without notice content" do
    email = "notice@example.com"

    send_notice = fn ->
      Postmark.send_notice(email, "private-subject", "private-text", "private-html")
    end

    SystemsRuntime.put_env(:salix_store, :postmark_base_url, "http://127.0.0.1:1")

    log =
      delivery_log(email, fn ->
        assert {:error, {:transport, _}} = send_notice.()
      end)

    assert log =~ "operation=notice"
    assert log =~ "outcome=transport_error"
    assert log =~ "transport_reason=econnrefused"

    SystemsRuntime.put_env(:salix_store, :postmark_server_token, "")

    log =
      delivery_log(email, fn ->
        assert {:error, :provider_unavailable} = send_notice.()
      end)

    assert log =~ "operation=notice"
    assert log =~ "outcome=not_configured"
  end

  defp delivery_log(email, fun) do
    log = capture_log([level: :warning, format: "$metadata$message", metadata: :all], fun)
    assert log =~ "event=email_delivery_failed"

    refute String.contains?(log, [
             email,
             "login@comma.test",
             "comma-postmark-token",
             "654321",
             "Your Comma login code",
             "login verification code",
             "private-",
             "127.0.0.1"
           ])

    log
  end

  test "recipient rejections bypass and 503/406 failures open the shared Redis circuit" do
    prefix =
      "comma:test:postmark-circuit:#{SystemsRuntime.Proc.unique_integer([:positive, :monotonic])}"

    SystemsRuntime.put_env(:comma_core, :auth,
      challenge_store: Redis,
      email_delivery: Postmark,
      secret: "postmark-circuit-auth-secret",
      rate_limit_secret: "postmark-circuit-rate-secret",
      redis_url: @redis_url,
      redis_key_prefix: prefix,
      resend_cooldown_seconds: 0,
      email_request_limit: 100,
      ip_request_limit: 100,
      provider_failure_threshold: 5,
      provider_failure_window_seconds: 60,
      provider_circuit_open_seconds: 60,
      expose_codes: false
    )

    start_supervised!({Redix, {@redis_url, [name: Redis.connection_name(), sync_connect: true]}})
    on_exit(fn -> delete_redis_keys(prefix) end)

    for index <- 1..5 do
      rejected = request_email_login("inactive-#{index}@example.com")
      assert rejected.status == 503
      assert Jason.decode!(rejected.resp_body) == %{"error" => "email_delivery_unavailable"}
      assert get_resp_header(rejected, "retry-after") == []
    end

    accepted = request_email_login("accepted@example.com")
    assert accepted.status == 200
    assert %{"challenge_id" => challenge_id} = Jason.decode!(accepted.resp_body)
    assert is_binary(challenge_id)

    for index <- 1..5 do
      unavailable = request_email_login("provider-503-406-#{index}@example.com")
      assert unavailable.status == 503
      assert Jason.decode!(unavailable.resp_body) == %{"error" => "email_delivery_unavailable"}
    end

    {blocked, log} =
      with_log([format: "$metadata$message", metadata: :all], fn ->
        request_email_login("blocked-valid@example.com")
      end)

    assert log =~ "outcome=circuit_open"
    refute log =~ "blocked-valid@example.com"
    assert blocked.status == 503
    assert Jason.decode!(blocked.resp_body) == %{"error" => "email_delivery_unavailable"}
    assert [_retry_after] = get_resp_header(blocked, "retry-after")

    requests = MockPostmark.requests()
    assert Enum.count(requests, &String.starts_with?(&1.body["To"], "inactive-")) == 5
    assert Enum.count(requests, &(&1.body["To"] == "accepted@example.com")) == 1
    assert Enum.count(requests, &String.starts_with?(&1.body["To"], "provider-503-406-")) == 5
    refute Enum.any?(requests, &(&1.body["To"] == "blocked-valid@example.com"))
  end

  def handle_telemetry(_event, _measurements, metadata, pid) do
    SystemsRuntime.Proc.send(pid, {:postmark_telemetry, metadata})
  end

  defp request_email_login(email) do
    :post
    |> conn("/v1/comma/auth/email/login", Jason.encode!(%{"email" => email}))
    |> put_req_header("content-type", "application/json")
    |> put_req_header("x-comma-session-transport", "bearer")
    |> CommaWeb.Router.call(@router_opts)
    |> CommaWeb.AuthAbuseTestSupport.continue_http()
  end

  defp delete_redis_keys(prefix) do
    {:ok, connection} = Redix.start_link(@redis_url)

    try do
      case scan_redis_keys(connection, prefix) do
        [] -> :ok
        keys -> Redix.command(connection, ["UNLINK" | keys])
      end
    after
      GenServer.stop(connection)
    end
  end

  defp scan_redis_keys(connection, prefix, cursor \\ "0", acc \\ []) do
    {:ok, [next_cursor, keys]} =
      Redix.command(connection, ["SCAN", cursor, "MATCH", "#{prefix}:*", "COUNT", "100"])

    acc = keys ++ acc
    if next_cursor == "0", do: acc, else: scan_redis_keys(connection, prefix, next_cursor, acc)
  end

  defp restore_env(app, key, nil), do: SystemsRuntime.delete_env(app, key)
  defp restore_env(app, key, value), do: SystemsRuntime.put_env(app, key, value)
end
