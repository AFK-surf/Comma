defmodule Comma.Synchronicity.HTTPTest do
  use SystemsClock.Case, async: false
  import Plug.Conn

  alias Comma.Synchronicity.HTTP

  @secret String.duplicate("x", 40)

  @result %{
    "org_id" => "org",
    "network_id" => "net",
    "sync_user_id" => "su",
    "created" => true
  }

  @owner %{subject: "usr_alice", email: "a@comma.test", name: "Alice"}

  describe "classify/2" do
  end

  @device %{
    "device_id" => "dev",
    "network" => "default",
    "domain" => "default.comma-x.sync.test",
    "created" => true
  }

  describe "classify_device/2" do
  end

  describe "provision_workspace/3 over the transport" do
    setup :configure_transport

    test "PUTs to the workspace path with the bearer + owner, maps success" do
      Req.Test.stub(Comma.Synchronicity.HTTP, fn conn ->
        assert conn.method == "PUT"
        assert conn.request_path == "/internal/v1/integrations/comma/workspaces/wsp_1"
        assert get_req_header(conn, "authorization") == ["Bearer " <> @secret]
        {:ok, raw, conn} = read_body(conn)

        assert Jason.decode!(raw) == %{
                 "name" => "WS One",
                 "owner" => %{
                   "subject" => "usr_alice",
                   "email" => "a@comma.test",
                   "name" => "Alice"
                 }
               }

        Req.Test.json(conn, %{"ok" => true, "soa_serial" => 1, "result" => @result})
      end)

      assert {:ok, %{sync_org_id: "org", sync_network_id: "net", created: true}} =
               HTTP.provision_workspace("wsp_1", "WS One", @owner)
    end

    test "a transport error is retryable" do
      Req.Test.stub(Comma.Synchronicity.HTTP, fn conn ->
        Req.Test.transport_error(conn, :timeout)
      end)

      assert {:error, {:retryable, _}} =
               HTTP.provision_workspace("wsp_3", "WS", @owner)
    end
  end

  describe "enroll_device/4 over the transport" do
    setup :configure_transport

    test "POSTs to the workspace devices path with the bearer + nk/label/owner" do
      Req.Test.stub(Comma.Synchronicity.HTTP, fn conn ->
        assert conn.method == "POST"
        assert conn.request_path == "/internal/v1/integrations/comma/workspaces/wsp_1/devices"
        assert get_req_header(conn, "authorization") == ["Bearer " <> @secret]
        {:ok, raw, conn} = read_body(conn)

        assert Jason.decode!(raw) == %{
                 "nk" => "nk-z32",
                 "label" => "laptop",
                 "owner" => %{
                   "subject" => "usr_alice",
                   "email" => "a@comma.test",
                   "name" => "Alice"
                 }
               }

        Req.Test.json(conn, %{"ok" => true, "soa_serial" => 1, "result" => @device})
      end)

      assert {:ok, %{device_id: "dev", domain: "default.comma-x.sync.test", created: true}} =
               HTTP.enroll_device("wsp_1", "nk-z32", "laptop", @owner)
    end

    test "a transport error is retryable" do
      Req.Test.stub(Comma.Synchronicity.HTTP, fn conn ->
        Req.Test.transport_error(conn, :timeout)
      end)

      assert {:error, {:retryable, _}} =
               HTTP.enroll_device("wsp_2", "nk-z32", "laptop", @owner)
    end
  end

  @key %{
    "key_id" => "key_1",
    "name" => "comma-agent",
    "role" => "member",
    "prefix" => "synch_abcdefgh",
    "expires_at" => 0,
    "token" => "synch_abcdefgh0123456789",
    "org_id" => "org",
    "org_slug" => "comma-x",
    "network" => "default"
  }

  describe "classify/2 with an org slug" do
  end

  describe "classify_key/2" do
  end

  describe "classify_revoke/2" do
  end

  describe "non-success classification" do
  end

  describe "mint_api_key/3 and revoke_api_key/2 over the transport" do
    setup :configure_transport

    test "POSTs to the workspace api-keys path with the bearer, name and owner" do
      Req.Test.stub(Comma.Synchronicity.HTTP, fn conn ->
        assert conn.method == "POST"
        assert conn.request_path == "/internal/v1/integrations/comma/workspaces/wsp_1/api-keys"
        assert get_req_header(conn, "authorization") == ["Bearer " <> @secret]
        {:ok, raw, conn} = read_body(conn)

        assert Jason.decode!(raw) == %{
                 "name" => "comma-agent",
                 "owner" => %{
                   "subject" => "usr_alice",
                   "email" => "a@comma.test",
                   "name" => "Alice"
                 }
               }

        Req.Test.json(conn, %{"result" => @key})
      end)

      assert {:ok, %{key_id: "key_1", token: "synch_" <> _, org_slug: "comma-x"}} =
               HTTP.mint_api_key("wsp_1", @owner, "comma-agent")
    end

    test "DELETEs the key path with the bearer" do
      Req.Test.stub(Comma.Synchronicity.HTTP, fn conn ->
        assert conn.method == "DELETE"

        assert conn.request_path ==
                 "/internal/v1/integrations/comma/workspaces/wsp_1/api-keys/key_1"

        assert get_req_header(conn, "authorization") == ["Bearer " <> @secret]
        Req.Test.json(conn, %{"result" => %{"revoked" => true}})
      end)

      assert :ok = HTTP.revoke_api_key("wsp_1", "key_1")
    end

    test "a transport error is retryable" do
      Req.Test.stub(Comma.Synchronicity.HTTP, fn conn ->
        Req.Test.transport_error(conn, :econnrefused)
      end)

      assert {:error, {:retryable, _}} = HTTP.mint_api_key("wsp_1", @owner, "comma-agent")
      assert {:error, {:retryable, _}} = HTTP.revoke_api_key("wsp_1", "key_1")
    end
  end

  describe "connect timeout and bounded transient retries" do
    setup :configure_transport

    test "enroll_device/4 and provision_workspace/3 retry 500 and transport timeout with virtual backoff and succeed on attempt 3" do
      for {label, call_fun, ok_body} <- [
            {"enroll_device", fn -> HTTP.enroll_device("wsp_1", "nk-z32", "laptop", @owner) end,
             %{"ok" => true, "soa_serial" => 1, "result" => @device}},
            {"provision_workspace", fn -> HTTP.provision_workspace("wsp_1", "WS One", @owner) end,
             %{"ok" => true, "soa_serial" => 1, "result" => @result}}
          ] do
        attempts = :atomics.new(1, [])

        Req.Test.stub(Comma.Synchronicity.HTTP, fn conn ->
          case :atomics.add_get(attempts, 1, 1) do
            1 ->
              conn
              |> put_status(500)
              |> Req.Test.json(%{
                "error" => %{"code" => "internal", "message" => "transaction failed"}
              })

            2 ->
              Req.Test.transport_error(conn, :timeout)

            3 ->
              Req.Test.json(conn, ok_body)
          end
        end)

        t0 = SystemsClock.monotonic_time(:millisecond)
        assert {:ok, _} = call_fun.(), "#{label} should succeed on attempt 3"
        t1 = SystemsClock.monotonic_time(:millisecond)

        assert :atomics.get(attempts, 1) == 3
        assert t1 - t0 == 1_000
      end
    end

    test "exhausting 3 transient attempts returns the retryable error after 1_000ms virtual backoff" do
      for {mode, call_fun, expected_error} <- [
            {:status_503, fn -> HTTP.enroll_device("wsp_1", "nk-z32", "laptop", @owner) end,
             {:error, {:retryable, {:status, 503}}}},
            {:timeout, fn -> HTTP.provision_workspace("wsp_1", "WS One", @owner) end,
             {:error, {:retryable, {Req.TransportError, :timeout}}}}
          ] do
        attempts = :atomics.new(1, [])

        Req.Test.stub(Comma.Synchronicity.HTTP, fn conn ->
          :atomics.add(attempts, 1, 1)

          case mode do
            :status_503 ->
              conn
              |> put_status(503)
              |> Req.Test.json(%{"error" => %{"code" => "unavailable"}})

            :timeout ->
              Req.Test.transport_error(conn, :timeout)
          end
        end)

        t0 = SystemsClock.monotonic_time(:millisecond)
        assert call_fun.() == expected_error
        t1 = SystemsClock.monotonic_time(:millisecond)

        assert :atomics.get(attempts, 1) == 3
        assert t1 - t0 == 1_000
      end
    end

    test "503 provisioning_not_configured and non-retryable 4xx statuses fail immediately without retrying" do
      cases = [
        {503, %{"error" => %{"code" => "provisioning_not_configured"}},
         {:error, {:retryable, {:status, 503}}}},
        {401, %{"error" => %{"code" => "unauthorized"}}, {:error, :auth}},
        {404, %{"error" => %{"code" => "not_found"}}, {:error, :not_provisioned}},
        {409, %{"error" => %{"code" => "device_conflict"}},
         {:error, {:invalid, {:conflict, "device_conflict"}}}}
      ]

      for {status, body, expected} <- cases do
        attempts = :atomics.new(1, [])

        Req.Test.stub(Comma.Synchronicity.HTTP, fn conn ->
          :atomics.add(attempts, 1, 1)

          conn
          |> put_status(status)
          |> Req.Test.json(body)
        end)

        t0 = SystemsClock.monotonic_time(:millisecond)
        assert HTTP.enroll_device("wsp_1", "nk-z32", "laptop", @owner) == expected
        t1 = SystemsClock.monotonic_time(:millisecond)

        assert :atomics.get(attempts, 1) == 1
        assert t1 - t0 == 0
      end

      # Also verify provision_workspace skips retries on 503 provisioning_not_configured
      attempts = :atomics.new(1, [])

      Req.Test.stub(Comma.Synchronicity.HTTP, fn conn ->
        :atomics.add(attempts, 1, 1)

        conn
        |> put_status(503)
        |> Req.Test.json(%{"error" => %{"code" => "provisioning_not_configured"}})
      end)

      t0 = SystemsClock.monotonic_time(:millisecond)

      assert {:error, {:retryable, {:status, 503}}} =
               HTTP.provision_workspace("wsp_1", "WS One", @owner)

      assert :atomics.get(attempts, 1) == 1
      assert SystemsClock.monotonic_time(:millisecond) - t0 == 0
    end

    test "mint_api_key/3 never retries on 500 or transport errors" do
      for {mode, expected} <- [
            {:status_500, {:error, {:retryable, {:status, 500}}}},
            {:transport, {:error, {:retryable, {Req.TransportError, :timeout}}}}
          ] do
        attempts = :atomics.new(1, [])

        Req.Test.stub(Comma.Synchronicity.HTTP, fn conn ->
          :atomics.add(attempts, 1, 1)

          case mode do
            :status_500 ->
              conn
              |> put_status(500)
              |> Req.Test.json(%{"error" => %{"code" => "internal"}})

            :transport ->
              Req.Test.transport_error(conn, :timeout)
          end
        end)

        t0 = SystemsClock.monotonic_time(:millisecond)
        assert HTTP.mint_api_key("wsp_1", @owner, "comma-agent") == expected
        assert :atomics.get(attempts, 1) == 1
        assert SystemsClock.monotonic_time(:millisecond) - t0 == 0
      end
    end

    test "revoke_api_key/2 retries transient 502 and converges on both 200 and 404" do
      for {second_status, second_body, expected} <- [
            {200, %{"result" => %{"revoked" => true}}, :ok},
            {404, %{"error" => %{"code" => "not_found"}}, {:error, :not_found}}
          ] do
        attempts = :atomics.new(1, [])

        Req.Test.stub(Comma.Synchronicity.HTTP, fn conn ->
          case :atomics.add_get(attempts, 1, 1) do
            1 ->
              conn
              |> put_status(502)
              |> Req.Test.json(%{"error" => %{"code" => "bad_gateway"}})

            2 ->
              conn
              |> put_status(second_status)
              |> Req.Test.json(second_body)
          end
        end)

        t0 = SystemsClock.monotonic_time(:millisecond)
        assert HTTP.revoke_api_key("wsp_1", "key_1") == expected
        assert :atomics.get(attempts, 1) == 2
        assert SystemsClock.monotonic_time(:millisecond) - t0 == 250
      end
    end

    test "sets default connect_options timeout of 5_000ms, uses 8_000ms/15_000ms receive timeouts, merges partial connect_options, and forces retry: false" do
      test_pid = SystemsRuntime.Proc.self()

      adapter = fn req ->
        SystemsRuntime.Proc.send(
          test_pid,
          {:req_opts, req.options[:connect_options], req.options[:receive_timeout],
           req.options[:retry]}
        )

        body =
          if String.ends_with?(req.url.path, "/api-keys"),
            do: %{"result" => @key},
            else: %{"ok" => true, "soa_serial" => 1, "result" => @device}

        {req, Req.Response.json(body)}
      end

      SystemsRuntime.put_env(:comma_core, :synchronicity,
        base_url: "http://sync.test",
        provisioning_secret: @secret,
        req_options: [adapter: adapter]
      )

      assert {:ok, _} = HTTP.enroll_device("wsp_1", "nk-z32", "laptop", @owner)
      assert_received {:req_opts, [timeout: 5_000], 8_000, false}

      assert {:ok, _} = HTTP.mint_api_key("wsp_1", @owner, "comma-agent")
      assert_received {:req_opts, [timeout: 5_000], 15_000, false}

      SystemsRuntime.put_env(:comma_core, :synchronicity,
        base_url: "http://sync.test",
        provisioning_secret: @secret,
        req_options: [
          adapter: adapter,
          connect_options: [protocols: [:http1]],
          retry: :transient
        ]
      )

      assert {:ok, _} = HTTP.enroll_device("wsp_1", "nk-z32", "laptop", @owner)
      assert_received {:req_opts, [timeout: 5_000, protocols: [:http1]], 8_000, false}

      SystemsRuntime.put_env(:comma_core, :synchronicity,
        base_url: "http://sync.test",
        provisioning_secret: @secret,
        req_options: [adapter: adapter, connect_options: [timeout: 1_234]]
      )

      assert {:ok, _} = HTTP.enroll_device("wsp_1", "nk-z32", "laptop", @owner)
      assert_received {:req_opts, [timeout: 1_234], 8_000, false}

      # Even if config.req_options passes retry: :transient, mint_api_key/3 stays forced retry: false
      attempts = :atomics.new(1, [])

      SystemsRuntime.put_env(:comma_core, :synchronicity,
        base_url: "http://sync.test",
        provisioning_secret: @secret,
        req_options: [plug: {Req.Test, Comma.Synchronicity.HTTP}, retry: :transient]
      )

      Req.Test.stub(Comma.Synchronicity.HTTP, fn conn ->
        :atomics.add(attempts, 1, 1)

        conn
        |> put_status(500)
        |> Req.Test.json(%{"error" => %{"code" => "internal"}})
      end)

      assert {:error, {:retryable, {:status, 500}}} =
               HTTP.mint_api_key("wsp_1", @owner, "comma-agent")

      assert :atomics.get(attempts, 1) == 1
    end

    test "retries 429 and does not retry 400 or 403" do
      attempts = :atomics.new(1, [])

      Req.Test.stub(Comma.Synchronicity.HTTP, fn conn ->
        case :atomics.add_get(attempts, 1, 1) do
          1 ->
            conn
            |> put_status(429)
            |> Req.Test.json(%{"error" => %{"code" => "rate_limited"}})

          2 ->
            Req.Test.json(conn, %{"ok" => true, "soa_serial" => 1, "result" => @device})
        end
      end)

      t0 = SystemsClock.monotonic_time(:millisecond)
      assert {:ok, %{device_id: "dev"}} = HTTP.enroll_device("wsp_1", "nk-z32", "laptop", @owner)
      assert :atomics.get(attempts, 1) == 2
      assert SystemsClock.monotonic_time(:millisecond) - t0 == 250

      for {status, body, expected} <- [
            {400, %{"error" => %{"code" => "bad_request"}},
             {:error, {:invalid, {:bad_request, "bad_request"}}}},
            {403, %{"error" => %{"code" => "forbidden"}}, {:error, :auth}}
          ] do
        single = :atomics.new(1, [])

        Req.Test.stub(Comma.Synchronicity.HTTP, fn conn ->
          :atomics.add(single, 1, 1)

          conn
          |> put_status(status)
          |> Req.Test.json(body)
        end)

        t0 = SystemsClock.monotonic_time(:millisecond)
        assert HTTP.enroll_device("wsp_1", "nk-z32", "laptop", @owner) == expected
        assert :atomics.get(single, 1) == 1
        assert SystemsClock.monotonic_time(:millisecond) - t0 == 0
      end
    end

    test "clamps attempt receive_timeout to remaining 24s total budget and stops retrying when budget is exhausted" do
      test_pid = SystemsRuntime.Proc.self()
      attempts = :atomics.new(1, [])

      adapter = fn req ->
        n = :atomics.add_get(attempts, 1, 1)

        SystemsRuntime.Proc.send(
          test_pid,
          {:attempt, n, req.options[:receive_timeout], req.options[:connect_options]}
        )

        if n <= 2 do
          SystemsClock.sleep(10_000)
          {req, %Req.TransportError{reason: :timeout}}
        else
          {req, Req.Response.json(%{"ok" => true, "soa_serial" => 1, "result" => @device})}
        end
      end

      SystemsRuntime.put_env(:comma_core, :synchronicity,
        base_url: "http://sync.test",
        provisioning_secret: @secret,
        req_options: [adapter: adapter]
      )

      t0 = SystemsClock.monotonic_time(:millisecond)
      assert {:ok, %{device_id: "dev"}} = HTTP.enroll_device("wsp_1", "nk-z32", "laptop", @owner)
      assert SystemsClock.monotonic_time(:millisecond) - t0 == 21_000
      assert_received {:attempt, 1, 8_000, [timeout: 5_000]}
      assert_received {:attempt, 2, 8_000, [timeout: 5_000]}
      assert_received {:attempt, 3, 3_000, [timeout: 5_000]}

      # When attempts 1 and 2 consume 11_500ms each (+ 250ms sleep = 23_250ms), remaining 750ms <= 750 + 250
      # so attempt 3 is skipped and total elapsed stays <= 24_000ms.
      :atomics.put(attempts, 1, 0)

      exhaust_adapter = fn req ->
        :atomics.add(attempts, 1, 1)
        SystemsClock.sleep(11_500)
        {req, %Req.TransportError{reason: :timeout}}
      end

      SystemsRuntime.put_env(:comma_core, :synchronicity,
        base_url: "http://sync.test",
        provisioning_secret: @secret,
        req_options: [adapter: exhaust_adapter]
      )

      t0 = SystemsClock.monotonic_time(:millisecond)

      assert {:error, {:retryable, {Req.TransportError, :timeout}}} =
               HTTP.enroll_device("wsp_1", "nk-z32", "laptop", @owner)

      elapsed = SystemsClock.monotonic_time(:millisecond) - t0
      assert :atomics.get(attempts, 1) == 2
      assert elapsed == 23_250
      assert elapsed <= 24_000

      # When attempt 3 itself blocks for 12_000ms (simulating pool + connect + receive stall)
      # after 21_000ms already elapsed, SystemsClock.run_bounded hard-cuts it at exact +3_000ms (24_000ms total).
      :atomics.put(attempts, 1, 0)

      stalled_third_adapter = fn req ->
        n = :atomics.add_get(attempts, 1, 1)

        if n <= 2 do
          SystemsClock.sleep(10_000)
          {req, %Req.TransportError{reason: :timeout}}
        else
          SystemsClock.sleep(12_000)
          {req, Req.Response.json(%{"ok" => true, "soa_serial" => 1, "result" => @device})}
        end
      end

      SystemsRuntime.put_env(:comma_core, :synchronicity,
        base_url: "http://sync.test",
        provisioning_secret: @secret,
        req_options: [adapter: stalled_third_adapter]
      )

      t0 = SystemsClock.monotonic_time(:millisecond)

      assert {:error, {:retryable, {Req.TransportError, :timeout}}} =
               HTTP.enroll_device("wsp_1", "nk-z32", "laptop", @owner)

      assert :atomics.get(attempts, 1) == 3
      assert SystemsClock.monotonic_time(:millisecond) - t0 == 24_000
    end

    test "honors integer Retry-After on 429/503 within total budget, fails fast when exceeding budget, and falls back on non-integer headers" do
      # 1) 429 with retry-after: 2 sleeps exact 2_000ms virtual time and succeeds on attempt 2.
      attempts = :atomics.new(1, [])

      Req.Test.stub(Comma.Synchronicity.HTTP, fn conn ->
        case :atomics.add_get(attempts, 1, 1) do
          1 ->
            conn
            |> put_status(429)
            |> put_resp_header("retry-after", "2")
            |> Req.Test.json(%{"error" => %{"code" => "rate_limited"}})

          2 ->
            Req.Test.json(conn, %{"ok" => true, "soa_serial" => 1, "result" => @device})
        end
      end)

      t0 = SystemsClock.monotonic_time(:millisecond)
      assert {:ok, %{device_id: "dev"}} = HTTP.enroll_device("wsp_1", "nk-z32", "laptop", @owner)
      assert :atomics.get(attempts, 1) == 2
      assert SystemsClock.monotonic_time(:millisecond) - t0 == 2_000

      # 2) 503 with retry-after: 0 retries immediately without advancing virtual clock.
      :atomics.put(attempts, 1, 0)

      Req.Test.stub(Comma.Synchronicity.HTTP, fn conn ->
        case :atomics.add_get(attempts, 1, 1) do
          1 ->
            conn
            |> put_status(503)
            |> put_resp_header("retry-after", "0")
            |> Req.Test.json(%{"error" => %{"code" => "unavailable"}})

          2 ->
            Req.Test.json(conn, %{"ok" => true, "soa_serial" => 1, "result" => @device})
        end
      end)

      t0 = SystemsClock.monotonic_time(:millisecond)
      assert {:ok, %{device_id: "dev"}} = HTTP.enroll_device("wsp_1", "nk-z32", "laptop", @owner)
      assert :atomics.get(attempts, 1) == 2
      assert SystemsClock.monotonic_time(:millisecond) - t0 == 0

      # 3) 429 with retry-after: 30 exceeds 24s total budget -> fails immediately after 1 attempt.
      :atomics.put(attempts, 1, 0)

      Req.Test.stub(Comma.Synchronicity.HTTP, fn conn ->
        :atomics.add(attempts, 1, 1)

        conn
        |> put_status(429)
        |> put_resp_header("retry-after", "30")
        |> Req.Test.json(%{"error" => %{"code" => "rate_limited"}})
      end)

      t0 = SystemsClock.monotonic_time(:millisecond)

      assert {:error, {:retryable, {:status, 429}}} =
               HTTP.enroll_device("wsp_1", "nk-z32", "laptop", @owner)

      assert :atomics.get(attempts, 1) == 1
      assert SystemsClock.monotonic_time(:millisecond) - t0 == 0

      # 4) Oversized all-digit retry-after (>10 significant digits) is treated as over-budget
      #    and fails fast after 1 attempt; non-digit (HTTP-date) falls back to 250ms backoff.
      :atomics.put(attempts, 1, 0)

      Req.Test.stub(Comma.Synchronicity.HTTP, fn conn ->
        :atomics.add(attempts, 1, 1)

        conn
        |> put_status(429)
        |> put_resp_header("retry-after", String.duplicate("9", 25))
        |> Req.Test.json(%{"error" => %{"code" => "rate_limited"}})
      end)

      t0 = SystemsClock.monotonic_time(:millisecond)

      assert {:error, {:retryable, {:status, 429}}} =
               HTTP.enroll_device("wsp_1", "nk-z32", "laptop", @owner)

      assert :atomics.get(attempts, 1) == 1
      assert SystemsClock.monotonic_time(:millisecond) - t0 == 0

      :atomics.put(attempts, 1, 0)

      Req.Test.stub(Comma.Synchronicity.HTTP, fn conn ->
        case :atomics.add_get(attempts, 1, 1) do
          1 ->
            conn
            |> put_status(429)
            |> put_resp_header("retry-after", "Wed, 21 Oct 2026 07:28:00 GMT")
            |> Req.Test.json(%{"error" => %{"code" => "rate_limited"}})

          2 ->
            Req.Test.json(conn, %{"ok" => true, "soa_serial" => 1, "result" => @device})
        end
      end)

      t0 = SystemsClock.monotonic_time(:millisecond)

      assert {:ok, %{device_id: "dev"}} =
               HTTP.enroll_device("wsp_1", "nk-z32", "laptop", @owner)

      assert :atomics.get(attempts, 1) == 2
      assert SystemsClock.monotonic_time(:millisecond) - t0 == 250
    end

    test "classify_device treats structured 404 workspace_not_provisioned/not_found as :not_provisioned and plain-text/proxy 404 as retryable 404" do
      assert HTTP.classify_device(404, %{"error" => %{"code" => "workspace_not_provisioned"}}) ==
               {:error, :not_provisioned}

      assert HTTP.classify_device(404, %{"error" => %{"code" => "not_found"}}) ==
               {:error, :not_provisioned}

      assert HTTP.classify_device(404, "Not found") == {:error, {:retryable, {:status, 404}}}

      assert HTTP.classify_device(404, %{"error" => %{"code" => "route_missing"}}) ==
               {:error, {:retryable, {:status, 404}}}

      Req.Test.stub(Comma.Synchronicity.HTTP, fn conn ->
        send_resp(conn, 404, "Not found")
      end)

      assert {:error, {:retryable, {:status, 404}}} =
               HTTP.enroll_device("wsp_1", "nk-z32", "laptop", @owner)
    end

    test "classify_key preserves key_id on malformed 2xx payloads (non-string/missing/nil/blank org_id) and rejects without key_id" do
      for bad_result <- [
            Map.put(@key, "org_id", 123),
            Map.delete(@key, "org_id"),
            Map.put(@key, "org_id", nil),
            Map.put(@key, "org_id", "   "),
            Map.put(@key, "token", ""),
            Map.put(@key, "network", 123),
            Map.put(@key, "prefix", nil),
            Map.put(@key, "expires_at", -1)
          ] do
        assert HTTP.classify_key(201, %{"result" => bad_result}) ==
                 {:error, {:invalid, {:malformed_success_body, "key_1"}}}
      end

      assert HTTP.classify_key(201, %{"result" => Map.delete(@key, "key_id")}) ==
               {:error, {:invalid, :malformed_success_body}}

      assert HTTP.classify_key(201, %{"result" => Map.put(@key, "key_id", "  ")}) ==
               {:error, {:invalid, :malformed_success_body}}

      assert {:ok, %{key_id: "key_1", org_id: "org_1", network: "default"}} =
               HTTP.classify_key(201, %{
                 "result" =>
                   @key |> Map.put("org_id", " org_1 ") |> Map.put("network", " default ")
               })
    end

    test "mint_api_key honors :synchronicity_http_deadline_ms by clamping receive_timeout or short-circuiting when expired" do
      test_pid = SystemsRuntime.Proc.self()

      adapter = fn req ->
        SystemsRuntime.Proc.send(test_pid, {:mint_receive_timeout, req.options[:receive_timeout]})
        {req, Req.Response.json(%{"result" => @key})}
      end

      SystemsRuntime.put_env(:comma_core, :synchronicity,
        base_url: "http://sync.test",
        provisioning_secret: @secret,
        req_options: [adapter: adapter]
      )

      now_ms = SystemsClock.monotonic_time(:millisecond)
      prev = Process.put(:synchronicity_http_deadline_ms, now_ms + 3_500)

      try do
        assert {:ok, %{key_id: "key_1"}} = HTTP.mint_api_key("wsp_1", @owner, "comma-agent")
        assert_received {:mint_receive_timeout, 3_500}

        Process.put(:synchronicity_http_deadline_ms, now_ms)

        assert {:error, {:retryable, {Req.TransportError, :timeout}}} =
                 HTTP.mint_api_key("wsp_1", @owner, "comma-agent")

        refute_received {:mint_receive_timeout, _}
      after
        if is_nil(prev),
          do: Process.delete(:synchronicity_http_deadline_ms),
          else: Process.put(:synchronicity_http_deadline_ms, prev)
      end
    end
  end

  defp configure_transport(_context) do
    SystemsClock.manual(drive: true)

    SystemsRuntime.put_env(:comma_core, :synchronicity,
      base_url: "http://sync.test",
      provisioning_secret: @secret,
      req_options: [plug: {Req.Test, Comma.Synchronicity.HTTP}]
    )

    on_exit(fn ->
      SystemsRuntime.delete_env(:comma_core, :synchronicity)
      SystemsClock.reset()
    end)

    :ok
  end
end
