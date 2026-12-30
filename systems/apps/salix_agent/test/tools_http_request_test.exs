defmodule SalixAgent.ToolsHttpRequestTest do
  @moduledoc """
  `web.http_request` (`SalixAgent.Tools.HttpRequest`) against a Bandit mock
  API: the request the caller shapes (method, headers, query, body,
  credential placeholders) is what leaves; the response comes back as one
  JSON result; the destination policy refuses non-public hosts; and the same
  tool is reachable from the JavaScript host through `salix.call`.
  """
  use SystemsClock.Case, async: false

  alias SalixAgent.Tools.HttpRequest

  defmodule MockApi do
    @moduledoc "Echo API; records what it saw for assertions."
    @behaviour Plug
    import Plug.Conn

    def start_link(_), do: Agent.start_link(fn -> [] end, name: __MODULE__)
    def child_spec(_), do: %{id: __MODULE__, start: {__MODULE__, :start_link, [[]]}}
    def last_request, do: __MODULE__ |> Agent.get(& &1) |> List.first()

    @impl true
    def init(opts), do: opts

    @impl true
    def call(conn, _opts) do
      {:ok, raw, conn} = read_body(conn)
      conn = fetch_query_params(conn)

      Agent.update(
        __MODULE__,
        &[
          %{
            method: conn.method,
            path: conn.request_path,
            query: conn.query_params,
            headers: Map.new(conn.req_headers),
            body: raw
          }
          | &1
        ]
      )

      case conn.request_path do
        "/echo" ->
          json(conn, 200, %{
            "method" => conn.method,
            "query" => conn.query_params,
            "headers" => conn.req_headers |> Map.new() |> Map.delete("authorization"),
            "json" => decode(raw),
            "raw" => raw
          })

        "/fail" ->
          json(conn, 503, %{"error" => "down"})

        "/api/users.list" ->
          json(conn, 200, %{"ok" => false, "error" => "token_revoked"})

        "/github/user" ->
          json(conn, 401, %{"message" => "Bad credentials"})

        "/redirect" ->
          conn |> put_resp_header("location", "/echo") |> send_resp(302, "")

        "/text" ->
          conn |> put_resp_content_type("text/plain") |> send_resp(200, "plain words")

        "/big" ->
          conn
          |> put_resp_content_type("application/json")
          |> send_resp(200, Jason.encode!(%{"blob" => String.duplicate("x", 300 * 1024)}))

        "/page/" <> size ->
          # A page whose head stays while its tail grows and shrinks. The
          # head ends inside a three-byte character at byte 4096.
          tail = String.duplicate("t", String.to_integer(size) - byte_size(page_head()))

          conn
          |> put_resp_content_type("text/html")
          |> send_resp(200, page_head() <> tail)

        "/repeat" ->
          conn
          |> prepend_resp_headers([{"x-many", "one"}, {"x-many", "two"}])
          |> send_resp(204, "")

        _ ->
          json(conn, 404, %{"error" => "not found"})
      end
    end

    def page_head, do: "<h1>release v42</h1>" <> String.duplicate("a", 4_095 - 20) <> "中"

    defp json(conn, status, payload) do
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(status, Jason.encode!(payload))
    end

    defp decode(""), do: nil

    defp decode(raw) do
      case Jason.decode(raw) do
        {:ok, decoded} -> decoded
        _ -> nil
      end
    end
  end

  defmodule OAuthStore do
    @moduledoc "One bound GitHub and one bound Slack credential for the calling agent's group."
    def agent_oauth_context(_agent_id), do: {:ok, %{tenant: "tenant", group_id: "group"}}

    def bindings_for_group("group") do
      {:ok,
       [
         %{"provider" => "github", "alias" => "github", "connection_id" => "http-request-oauth"},
         %{"provider" => "slack", "alias" => "slack", "connection_id" => "http-request-slack"}
       ]}
    end
  end

  setup do
    prev_backend = SystemsRuntime.get_env(:salix_store, :s3_backend)
    prev_private = SystemsRuntime.get_env(:salix_agent, :http_request_allow_private_hosts)
    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
    start_supervised!(SalixStore.S3.Fake)
    # The mock listens on loopback, which the destination policy refuses.
    SystemsRuntime.put_env(:salix_agent, :http_request_allow_private_hosts, true)
    start_supervised!(MockApi)

    port =
      Enum.find_value(1..10, fn _ ->
        p = 40000 + :erlang.phash2(SystemsRuntime.Proc.make_ref(), 20000)

        case start_supervised(
               {Bandit,
                plug: MockApi,
                port: p,
                startup_log: false,
                thousand_island_options: [num_acceptors: 2]},
               id: {:bandit, p}
             ) do
          {:ok, _pid} -> p
          {:error, _} -> nil
        end
      end)

    on_exit(fn ->
      restore(:salix_store, :s3_backend, prev_backend)
      restore(:salix_agent, :http_request_allow_private_hosts, prev_private)
    end)

    # The tool itself needs only the calling Agent; the dispatcher context
    # (disclosure, runtime) is built where a test goes through dispatch.
    {:ok,
     base: "http://127.0.0.1:#{port}", ctx: %{agent_id: SalixAgent.TestSupport.new_agent_id()}}
  end

  defp restore(app, key, nil), do: SystemsRuntime.delete_env(app, key)
  defp restore(app, key, value), do: SystemsRuntime.put_env(app, key, value)

  defp call(args, ctx), do: args |> HttpRequest.request(ctx) |> Jason.decode!()

  describe "registry" do
  end

  describe "request shape" do
    test "GET sends query and headers, defaults accept and user-agent, parses JSON", %{
      base: base,
      ctx: ctx
    } do
      result =
        call(
          %{
            "url" => base <> "/echo?fixed=1",
            "query" => %{"page" => 2, "verbose" => true},
            "headers" => %{"X-Trace" => "abc"}
          },
          ctx
        )

      assert %{"status" => 200, "ok" => true, "truncated" => false} = result
      assert is_integer(result["duration_ms"])
      assert result["headers"]["content-type"] =~ "application/json"

      body = result["body"]
      assert body["method"] == "GET"
      assert body["query"] == %{"fixed" => "1", "page" => "2", "verbose" => "true"}
      assert body["headers"]["x-trace"] == "abc"
      assert body["headers"]["accept"] == "application/json"
      assert body["headers"]["user-agent"] =~ "web.http_request"
      assert body["json"] == nil
    end
  end

  describe "response shape" do
    test "redirects are not followed", %{base: base, ctx: ctx} do
      result = call(%{"url" => base <> "/redirect"}, ctx)
      assert result["status"] == 302
      assert result["headers"]["location"] == "/echo"
      # Only the redirect itself was requested.
      assert %{path: "/redirect"} = MockApi.last_request()
    end
  end

  describe "read cap" do
    test "a small cap reads the head of a page, the same while only its tail changes", %{
      base: base,
      ctx: ctx
    } do
      results =
        for size <- [71_695, 71_686, 71_688],
            do: call(%{"url" => base <> "/page/#{size}", "max_response_bytes" => 4_096}, ctx)

      seen = Enum.map(results, &Map.drop(&1, ["duration_ms", "headers"]))
      assert [result] = Enum.uniq(seen)
      assert %{"status" => 200, "ok" => true, "truncated" => true} = result

      # The character the cap split is left out, never replaced.
      head = MockApi.page_head()
      assert result["body_text"] == binary_part(head, 0, byte_size(head) - 3)
      refute Map.has_key?(result, "body")
      assert Enum.all?(results, &(byte_size(Jason.encode!(&1)) < 8 * 1024))
    end

    test "a cap outside 256 to 262144 bytes is refused before anything is sent", %{
      base: base,
      ctx: ctx
    } do
      for cap <- [255, 262_145, "4096", 4_096.0] do
        assert_raise RuntimeError,
                     ~r/max_response_bytes must be an integer from 256 to 262144/,
                     fn ->
                       HttpRequest.request(
                         %{"url" => base <> "/echo", "max_response_bytes" => cap},
                         ctx
                       )
                     end
      end

      assert MockApi.last_request() == nil
    end
  end

  describe "destination policy" do
    test "each address gets only the time left after earlier attempts" do
      SystemsClock.manual()
      on_exit(fn -> SystemsClock.reset() end)

      dial = fn address, timeout ->
        send(self(), {:dial, address, timeout})
        SystemsClock.advance(800)
        {:error, :closed}
      end

      deadline = SystemsClock.monotonic_time(:millisecond) + 1_200

      assert {:error, %Mint.TransportError{reason: :timeout}} =
               HttpRequest.connect_addresses([:first, :second, :third], deadline, dial)

      assert_received {:dial, :first, 1_200}
      assert_received {:dial, :second, 400}
      refute_received {:dial, :third, _}

      deadline = SystemsClock.monotonic_time(:millisecond) + 30_000

      assert {:ok, :first} =
               HttpRequest.connect_addresses([:first, :second], deadline, fn address, 10_000 ->
                 {:ok, address}
               end)
    end

    test "loopback and internal names are refused before any connection", %{base: base, ctx: ctx} do
      SystemsRuntime.put_env(:salix_agent, :http_request_allow_private_hosts, false)

      assert_raise RuntimeError, ~r/127\.0\.0\.1, which is not a public address/, fn ->
        HttpRequest.request(%{"url" => base <> "/echo"}, ctx)
      end

      for host <- [
            "localhost",
            "db.svc",
            "api.internal",
            "metadata.google.internal",
            "node.local",
            "x.cluster.local"
          ] do
        assert_raise RuntimeError, ~r/is not a public destination/, fn ->
          HttpRequest.request(%{"url" => "http://#{host}/"}, ctx)
        end
      end

      assert_raise RuntimeError, ~r/not a public address/, fn ->
        HttpRequest.request(%{"url" => "http://[::1]:9/"}, ctx)
      end

      assert_raise RuntimeError, ~r/not a public address/, fn ->
        HttpRequest.request(%{"url" => "http://169.254.169.254/latest/meta-data"}, ctx)
      end

      # Nothing reached the mock.
      assert MockApi.last_request() == nil
    end
  end

  describe "credential_env placeholders" do
    setup do
      previous = SystemsRuntime.get_env(:salix_agent, :oauth_store_mod)
      previous_endpoints = SystemsRuntime.get_env(:salix_store, :oauth_endpoint_overrides)
      SystemsRuntime.put_env(:salix_agent, :oauth_store_mod, OAuthStore)

      # The mock stands in for the providers' own API hosts.
      SystemsRuntime.put_env(:salix_store, :oauth_endpoint_overrides, %{
        "github" => %{"api_host" => "127.0.0.1"},
        "slack" => %{"api_host" => "127.0.0.1"}
      })

      on_exit(fn ->
        restore(:salix_agent, :oauth_store_mod, previous)
        restore(:salix_store, :oauth_endpoint_overrides, previous_endpoints)
      end)

      :ok =
        SalixStore.OAuth.put("http-request-oauth", %{
          "access_token" => "test-oauth-token",
          "status" => "active"
        })

      :ok
    end

    @ref %{
      "env_var" => "GH_TOKEN",
      "provider" => "github",
      "alias" => "github",
      "value" => "access_token"
    }

    test "a header placeholder resolves to the bound credential without exposing it", %{
      base: base,
      ctx: ctx
    } do
      result =
        call(
          %{
            "url" => base <> "/echo",
            "headers" => %{"Authorization" => "Bearer ${GH_TOKEN}"},
            "query" => %{"token" => "${GH_TOKEN}"},
            "credential_env" => [@ref]
          },
          ctx
        )

      assert result["ok"]

      assert %{
               headers: %{"authorization" => "Bearer test-oauth-token"},
               query: %{"token" => "test-oauth-token"}
             } = MockApi.last_request()
    end

    test "a placeholder without an entry, and an unbound credential, are refused before sending",
         %{
           base: base,
           ctx: ctx
         } do
      assert_raise RuntimeError,
                   ~r/references \$\{API_KEY\} but credential_env has no entry/,
                   fn ->
                     HttpRequest.request(
                       %{"url" => base <> "/echo", "headers" => %{"x-api-key" => "${API_KEY}"}},
                       ctx
                     )
                   end

      assert_raise RuntimeError, ~r/not bound to this agent group/, fn ->
        HttpRequest.request(
          %{
            "url" => base <> "/echo",
            "headers" => %{"authorization" => "Bearer ${GH_TOKEN}"},
            "credential_env" => [%{@ref | "alias" => "elsewhere"}]
          },
          ctx
        )
      end

      assert MockApi.last_request() == nil
    end

    test "a token Slack reports revoked is marked for reauthorization and not used again", %{
      base: base,
      ctx: ctx
    } do
      :ok =
        SalixStore.OAuth.put("http-request-slack", %{
          "access_token" => "xoxp-revoked",
          "slack_user_token" => "xoxp-revoked",
          "status" => "active"
        })

      request = %{
        "url" => base <> "/api/users.list",
        "headers" => %{"Authorization" => "Bearer ${SLACK_TOKEN}"},
        "credential_env" => [
          %{
            "env_var" => "SLACK_TOKEN",
            "provider" => "slack",
            "alias" => "slack",
            "value" => "access_token"
          }
        ]
      }

      assert %{"status" => 200, "body" => %{"error" => "token_revoked"}} = call(request, ctx)

      assert {:ok, %{"status" => "reauthorization_required"}} =
               SalixStore.OAuth.get("http-request-slack")

      assert_raise RuntimeError, ~r/requires reauthorization/, fn ->
        HttpRequest.request(request, ctx)
      end
    end

    test "a refusal marks only a credential the request carried, and only from the provider's host",
         %{base: base, ctx: ctx} do
      :ok =
        SalixStore.OAuth.put("http-request-slack", %{
          "access_token" => "xoxp-live",
          "status" => "active"
        })

      slack = %{
        "env_var" => "SLACK_TOKEN",
        "provider" => "slack",
        "alias" => "slack",
        "value" => "access_token"
      }

      # Only GH_TOKEN is in the request; the Slack entry rides along unused.
      call(
        %{
          "url" => base <> "/api/users.list",
          "headers" => %{"Authorization" => "Bearer ${GH_TOKEN}"},
          "credential_env" => [@ref, slack]
        },
        ctx
      )

      assert {:ok, %{"status" => "active"}} = SalixStore.OAuth.get("http-request-slack")

      # A host that is not Slack's official API is refused by 2A host binding and leaves the connection active.
      SystemsRuntime.put_env(:salix_store, :oauth_endpoint_overrides, %{})

      assert_raise RuntimeError, ~r/cannot be sent to host 127\.0\.0\.1/, fn ->
        call(
          %{
            "url" => base <> "/api/users.list",
            "headers" => %{"Authorization" => "Bearer ${SLACK_TOKEN}"},
            "credential_env" => [slack]
          },
          ctx
        )
      end

      assert {:ok, %{"status" => "active"}} = SalixStore.OAuth.get("http-request-slack")
    end

    test "a GitHub token answered with Bad credentials is marked for reauthorization", %{
      base: base,
      ctx: ctx
    } do
      assert %{"status" => 401} =
               call(
                 %{
                   "url" => base <> "/github/user",
                   "headers" => %{"Authorization" => "Bearer ${GH_TOKEN}"},
                   "credential_env" => [@ref]
                 },
                 ctx
               )

      assert {:ok, %{"status" => "reauthorization_required"}} =
               SalixStore.OAuth.get("http-request-oauth")
    end
  end

  describe "through the script host" do
    @describetag :spinfoam
    @describetag skip:
                   if(SalixAgent.SpinfoamFixture.available?(),
                     do: false,
                     else: "spinfoam binary unavailable"
                   )
  end

  test "a credential reaches only the hosts its provider names", %{base: base, ctx: ctx} do
    # The host check runs on the raw entries, before any resolution: a provider
    # with an allowlist refuses a host it never named, and a provider without
    # one (or one no adapter knows) sends its credential nowhere. The adapter
    # and endpoint seams are pinned, so no other test file's leftover decides
    # where this request's credential may go.
    prev_adapters = SystemsRuntime.get_env(:salix_agent, :oauth_adapters_fn)
    SystemsRuntime.delete_env(:salix_agent, :oauth_adapters_fn)
    prev_endpoints = SystemsRuntime.get_env(:salix_store, :oauth_endpoint_overrides)
    SystemsRuntime.delete_env(:salix_store, :oauth_endpoint_overrides)

    on_exit(fn ->
      restore(:salix_agent, :oauth_adapters_fn, prev_adapters)
      restore(:salix_store, :oauth_endpoint_overrides, prev_endpoints)
    end)

    linear = %{
      "env_var" => "LINEAR_TOKEN",
      "provider" => "linear",
      "alias" => "linear",
      "value" => "access_token"
    }

    assert_raise RuntimeError, ~r/cannot be sent to host/, fn ->
      call(
        %{
          "url" => base <> "/anything",
          "headers" => %{"Authorization" => "Bearer ${LINEAR_TOKEN}"},
          "credential_env" => [linear]
        },
        ctx
      )
    end

    unknown = %{
      "env_var" => "NOPE_TOKEN",
      "provider" => "nope",
      "alias" => "nope",
      "value" => "access_token"
    }

    assert_raise RuntimeError, ~r/has no allowed hosts/, fn ->
      call(
        %{
          "url" => base <> "/anything",
          "headers" => %{"Authorization" => "Bearer ${NOPE_TOKEN}"},
          "credential_env" => [unknown]
        },
        ctx
      )
    end
  end
end
