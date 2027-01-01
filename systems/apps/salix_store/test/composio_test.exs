defmodule SalixStore.ComposioTest do
  @moduledoc """
  Composio v3/v3.1 REST client: auth-config resolution (existing vs created
  managed), connect-link creation, connected-account list/get/delete, tool
  catalog search, tool execution, and authenticated provider proxying — driven through a Bandit/Plug mock API
  via the `:composio_base_url_override` seam. Covers header/body wire shapes,
  error-envelope mapping, and 404 handling.
  """
  use SystemsClock.Case, async: false

  alias SalixStore.Composio
  alias __MODULE__.MockComposio

  @settings %{"api_key" => "ck_test", "base_url" => ""}

  test "trigger discovery, scoped pagination and management use the provider wire contract" do
    MockComposio.stub("GET", "/api/v3.1/triggers_types", %{
      "items" => [%{"slug" => "GMAIL_NEW_GMAIL_MESSAGE"}],
      "next_cursor" => "next"
    })

    MockComposio.stub("GET", "/api/v3.1/triggers_types/GMAIL_NEW_GMAIL_MESSAGE", %{
      "config" => %{},
      "payload" => %{}
    })

    MockComposio.stub("GET", "/api/v3.1/trigger_instances/active", %{
      "items" => [],
      "next_cursor" => "page2"
    })

    MockComposio.stub("PATCH", "/api/v3.1/trigger_instances/manage/ti_test", %{
      "status" => "success"
    })

    MockComposio.stub("DELETE", "/api/v3.1/trigger_instances/manage/ti_test", %{
      "status" => "success"
    })

    assert {:ok, %{"next_cursor" => "next"}} = Composio.list_trigger_types(@settings, "gmail")

    assert {:ok, %{"config" => %{}}} =
             Composio.get_trigger_type(@settings, "GMAIL_NEW_GMAIL_MESSAGE")

    assert {:ok, %{"next_cursor" => "page2"}} =
             Composio.list_triggers(@settings, "group-1", cursor: "page1", trigger_id: "ti_test")

    assert [%{query: query}] = MockComposio.requests("/api/v3.1/trigger_instances/active")

    assert query == %{
             "user_ids" => "group-1",
             "limit" => "50",
             "cursor" => "page1",
             "trigger_ids" => "ti_test",
             "show_disabled" => "true"
           }

    for action <- ["enable", "disable", "delete"],
        do: assert({:ok, _} = Composio.manage_trigger(@settings, "group-1", "ti_test", action))

    assert [
             %{body: %{"status" => "enable", "user_id" => "group-1"}},
             %{body: %{"status" => "disable"}},
             %{method: "DELETE"}
           ] = MockComposio.requests("/api/v3.1/trigger_instances/manage/ti_test")
  end

  # ---- mock Composio server ----

  defmodule MockComposio do
    @moduledoc "Plug impersonating the Composio API; canned responses keyed by {method, path}."
    use Agent
    import Plug.Conn

    def start_link(_opts \\ []),
      do: Agent.start_link(fn -> %{responses: %{}, requests: []} end, name: __MODULE__)

    def stub(method, path, body, status \\ 200) do
      Agent.update(__MODULE__, fn st ->
        put_in(st, [:responses, {method, path}], {status, body, []})
      end)
    end

    def stub_with_headers(method, path, body, status, headers) when is_list(headers) do
      Agent.update(__MODULE__, fn st ->
        put_in(st, [:responses, {method, path}], {status, body, headers})
      end)
    end

    def stub_query(method, path, query, body, status \\ 200) do
      Agent.update(__MODULE__, fn st ->
        put_in(st, [:responses, {method, path, query}], {status, body, []})
      end)
    end

    def requests(path),
      do: Agent.get(__MODULE__, & &1.requests) |> Enum.filter(&(&1.path == path))

    def init(opts), do: opts

    def call(conn, _opts) do
      {:ok, raw, conn} = read_body(conn)
      conn = fetch_query_params(conn)

      body_params =
        case raw do
          "" -> %{}
          _ -> Jason.decode!(raw)
        end

      Agent.update(__MODULE__, fn st ->
        req = %{
          path: conn.request_path,
          method: conn.method,
          query: conn.query_params,
          body: body_params,
          headers: conn.req_headers
        }

        %{st | requests: st.requests ++ [req]}
      end)

      {status, body, resp_headers} =
        Agent.get(__MODULE__, fn st ->
          st.responses[{conn.method, conn.request_path, conn.query_params}] ||
            st.responses[{conn.method, conn.request_path}]
        end) ||
          {404, %{"error" => %{"message" => "no stub for #{conn.method} #{conn.request_path}"}},
           []}

      body =
        case body do
          {:delay, milliseconds, value} ->
            SystemsClock.sleep(milliseconds)
            value

          value ->
            value
        end

      conn
      |> put_resp_content_type("application/json")
      |> then(fn c ->
        Enum.reduce(resp_headers, c, fn {k, v}, acc -> put_resp_header(acc, k, v) end)
      end)
      |> send_resp(status, Jason.encode!(body))
    end
  end

  defp start_bandit_retry! do
    server =
      ExUnit.Callbacks.start_supervised!(
        {Bandit,
         plug: MockComposio,
         port: 0,
         ip: {127, 0, 0, 1},
         startup_log: false,
         thousand_island_options: [num_acceptors: 2]},
        id: {:bandit_retry, SystemsRuntime.Proc.make_ref()}
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
    port
  end

  setup do
    start_supervised!(MockComposio)
    port = start_bandit_retry!()

    prev = SystemsRuntime.get_env(:salix_store, :composio_base_url_override)
    SystemsRuntime.put_env(:salix_store, :composio_base_url_override, "http://127.0.0.1:#{port}")

    on_exit(fn ->
      case prev do
        nil -> SystemsRuntime.delete_env(:salix_store, :composio_base_url_override)
        val -> SystemsRuntime.put_env(:salix_store, :composio_base_url_override, val)
      end
    end)

    :ok
  end

  # ---- auth configs ----

  test "ensure_auth_config returns the first usable existing config" do
    MockComposio.stub("GET", "/api/v3/auth_configs", %{
      "items" => [
        %{"id" => "ac_disabled", "is_disabled" => true},
        %{"id" => "ac_live", "is_disabled" => false}
      ]
    })

    assert {:ok, "ac_live"} = Composio.ensure_auth_config(@settings, "gmail")

    [req] = MockComposio.requests("/api/v3/auth_configs")
    assert req.query == %{"toolkit_slug" => "gmail"}
    assert {"x-api-key", "ck_test"} in req.headers
  end

  test "Google Admin requires a configured custom OAuth app" do
    MockComposio.stub("GET", "/api/v3/auth_configs", %{"items" => []})

    assert {:error, :google_admin_custom_oauth_required} =
             Composio.ensure_auth_config(@settings, "google_admin")

    assert Enum.map(MockComposio.requests("/api/v3/auth_configs"), & &1.method) == ["GET"]
  end

  # ---- connect links ----

  test "create_connect_link posts auth_config_id/user_id/callback_url" do
    MockComposio.stub(
      "POST",
      "/api/v3/connected_accounts/link",
      %{
        "redirect_url" => "https://connect.composio.dev/link/ln_1",
        "connected_account_id" => "ca_1",
        "expires_at" => "2026-07-05T00:00:00Z"
      },
      201
    )

    assert {:ok, %{"redirect_url" => "https://connect.composio.dev/link/ln_1"}} =
             Composio.create_connect_link(@settings, "ac_live", "grp_1",
               callback_url: "https://comma.example/done"
             )

    [req] = MockComposio.requests("/api/v3/connected_accounts/link")

    assert req.body == %{
             "auth_config_id" => "ac_live",
             "user_id" => "grp_1",
             "callback_url" => "https://comma.example/done"
           }
  end

  # ---- connected accounts ----

  test "list_connected_accounts filters by user id and unwraps items" do
    MockComposio.stub("GET", "/api/v3/connected_accounts", %{
      "items" => [%{"id" => "ca_1", "status" => "ACTIVE"}]
    })

    assert {:ok, [%{"id" => "ca_1"}]} = Composio.list_connected_accounts(@settings, "grp_1")

    [req] = MockComposio.requests("/api/v3/connected_accounts")
    assert req.query == %{"user_ids" => "grp_1"}
  end

  # ---- tools ----

  test "execute_tool posts user_id + arguments and returns the raw envelope" do
    MockComposio.stub("POST", "/api/v3/tools/execute/GMAIL_FETCH_EMAILS", %{
      "data" => %{"messages" => []},
      "successful" => true,
      "error" => nil,
      "log_id" => "log_1"
    })

    assert {:ok, %{"successful" => true, "data" => %{"messages" => []}}} =
             Composio.execute_tool(
               @settings,
               "GMAIL_FETCH_EMAILS",
               "grp_1",
               %{"max_results" => 5},
               connected_account_id: "ca_1",
               version: "20260915_00"
             )

    [req] = MockComposio.requests("/api/v3/tools/execute/GMAIL_FETCH_EMAILS")

    assert req.body == %{
             "user_id" => "grp_1",
             "arguments" => %{"max_results" => 5},
             "connected_account_id" => "ca_1",
             "version" => "20260915_00"
           }
  end

  # ---- authenticated proxy ----

  test "create_proxy_session pins the Google toolkit and connected account" do
    MockComposio.stub(
      "POST",
      "/api/v3.1/tool_router/session",
      %{"session_id" => "trs_1", "config" => %{}},
      201
    )

    assert {:ok, "trs_1"} =
             Composio.create_proxy_session(@settings, "grp_1", "ca_calendar")

    [request] = MockComposio.requests("/api/v3.1/tool_router/session")

    assert request.body == %{
             "user_id" => "grp_1",
             "toolkits" => %{"enable" => ["googlecalendar"]},
             "connected_accounts" => %{"googlecalendar" => ["ca_calendar"]},
             "manage_connections" => %{"enable" => false},
             "workbench" => %{"enable" => false}
           }
  end

  # ---- error mapping ----

  test "structured 429 parses Retry-After only when include_retry_after: true" do
    # 1. Delta-seconds header
    MockComposio.stub_with_headers(
      "GET",
      "/api/v3/connected_accounts/ca_delta",
      %{"error" => %{"message" => "Rate limited"}},
      429,
      [{"retry-after", "3"}]
    )

    assert {:error, {:http, 429, 3_000}} =
             Composio.get_connected_account(@settings, "ca_delta",
               error_mode: :structured,
               include_retry_after: true
             )

    # Without include_retry_after: true, keeps 2-tuple unchanged
    assert {:error, {:http, 429}} =
             Composio.get_connected_account(@settings, "ca_delta", error_mode: :structured)

    # 2. RFC 7231 HTTP-date header
    future_dt = DateTime.add(SystemsClock.utc_now(), 12, :second)
    http_date = format_http_date(future_dt)

    MockComposio.stub_with_headers(
      "GET",
      "/api/v3/connected_accounts/ca_date",
      %{"error" => %{"message" => "Rate limited"}},
      429,
      [{"retry-after", http_date}]
    )

    assert {:error, {:http, 429, date_ms}} =
             Composio.get_connected_account(@settings, "ca_date",
               error_mode: :structured,
               include_retry_after: true
             )

    assert date_ms in 10_000..13_000

    # 3. Body fallback "Retry after <N>s" when header is missing
    MockComposio.stub(
      "GET",
      "/api/v3/connected_accounts/ca_body",
      %{"error" => %{"message" => "Rate limit exceeded. Retry after 5s"}},
      429
    )

    assert {:error, {:http, 429, 5_000}} =
             Composio.get_connected_account(@settings, "ca_body",
               error_mode: :structured,
               include_retry_after: true
             )

    # 4. Clamping > 60s to 60_000 ms
    MockComposio.stub_with_headers(
      "POST",
      "/api/v3.1/tool_router/session",
      %{"error" => %{"message" => "Too many requests"}},
      429,
      [{"retry-after", "120"}]
    )

    assert {:error, {:http, 429, 60_000}} =
             Composio.create_proxy_session(@settings, "grp_1", "ca_1", "gmail",
               error_mode: :structured,
               include_retry_after: true
             )

    # 5. Zero, negative, or unparseable Retry-After without body fallback stays 2-tuple
    for bad <- ["0", "-5", "not-a-date"] do
      MockComposio.stub_with_headers(
        "GET",
        "/api/v3/connected_accounts/ca_bad",
        %{"error" => %{"message" => "Too many requests"}},
        429,
        [{"retry-after", bad}]
      )

      assert {:error, {:http, 429}} =
               Composio.get_connected_account(@settings, "ca_bad",
                 error_mode: :structured,
                 include_retry_after: true
               )
    end

    # 6. String "error" field (e.g. Slack {"ok": false, "error": "ratelimited"}) never crashes.
    MockComposio.stub(
      "GET",
      "/api/v3/connected_accounts/ca_str_err",
      %{"ok" => false, "error" => "ratelimited"},
      429
    )

    assert {:error, {:http, 429}} =
             Composio.get_connected_account(@settings, "ca_str_err",
               error_mode: :structured,
               include_retry_after: true
             )

    MockComposio.stub_with_headers(
      "GET",
      "/api/v3/connected_accounts/ca_str_err_hdr",
      %{"ok" => false, "error" => "ratelimited"},
      429,
      [{"retry-after", "4"}]
    )

    assert {:error, {:http, 429, 4_000}} =
             Composio.get_connected_account(@settings, "ca_str_err_hdr",
               error_mode: :structured,
               include_retry_after: true
             )
  end

  defp format_http_date(%DateTime{} = dt) do
    days = %{1 => "Mon", 2 => "Tue", 3 => "Wed", 4 => "Thu", 5 => "Fri", 6 => "Sat", 7 => "Sun"}

    months = %{
      1 => "Jan",
      2 => "Feb",
      3 => "Mar",
      4 => "Apr",
      5 => "May",
      6 => "Jun",
      7 => "Jul",
      8 => "Aug",
      9 => "Sep",
      10 => "Oct",
      11 => "Nov",
      12 => "Dec"
    }

    dow = days[Date.day_of_week(DateTime.to_date(dt))]
    mon = months[dt.month]

    "#{dow}, #{pad2(dt.day)} #{mon} #{dt.year} #{pad2(dt.hour)}:#{pad2(dt.minute)}:#{pad2(dt.second)} GMT"
  end

  defp pad2(n), do: n |> Integer.to_string() |> String.pad_leading(2, "0")
end
