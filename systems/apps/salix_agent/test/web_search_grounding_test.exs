defmodule SalixAgent.WebSearchGroundingTest do
  use SystemsClock.Case, async: false
  alias SalixAgent.{AccountPool, Tools}
  alias SalixAgent.Tools.{Web, HttpRequest}

  @base "https://gateway.ai.cloudflare.com/v1/acct/gw/google-vertex-ai/v1/projects/example/locations/global"
  @uri "https://vertexaisearch.cloud.google.com/grounding-api-redirect/abc"
  @metadata %{
    "groundingChunks" => [
      %{"web" => %{"title" => "example.org", "uri" => @uri}},
      %{"web" => %{"title" => "other.org", "uri" => @uri <> "2"}}
    ],
    "groundingSupports" => [%{"groundingChunkIndices" => [0, 1], "segment" => %{"text" => "書道"}}],
    "webSearchQueries" => ["書道"],
    "searchEntryPoint" => %{"renderedContent" => "<div>書道</div>"}
  }

  setup do
    tenant = AccountPool.platform_tenant()

    {:ok, p} =
      AccountPool.create(tenant, %{
        "credential_kind" => "provider_api_key",
        "source" => "cloudflare-ai-gateway",
        "api_key" => "cf-grounding-test-000000",
        "base_url" => @base,
        "protocol" => "anthropic"
      })

    on_exit(fn -> AccountPool.delete(tenant, p["id"], p["version"]) end)
    owner = self()
    pid = start_supervised!({Bandit, port: 0, ip: {127, 0, 0, 1}, plug: {__MODULE__.Page, owner}})
    {:ok, {_, port}} = ThousandIsland.listener_info(pid)
    base = "http://127.0.0.1:#{port}"
    SystemsRuntime.Test.shared()
    env(:exa_base_url, base)
    env(:exa_api_key, "exa-test")
    env(:web_grounding_plug, {Req.Test, __MODULE__})
    {:ok, page: base <> "/page", profile: p}
  end

  defmodule Page do
    import Plug.Conn
    def init(owner), do: owner

    def call(conn, owner) do
      send(owner, {conn.method, conn.request_path})

      case {conn.method, conn.request_path} do
        {"POST", "/search"} ->
          Req.Test.json(conn, %{
            results: [%{title: "Exa", url: "https://example.org", text: "news"}]
          })

        {"GET", "/page"} ->
          conn |> put_resp_content_type("text/plain") |> send_resp(200, "Page body")

        {"GET", _} ->
          send_resp(conn, 404, "missing")

        _ ->
          send_resp(conn, 400, "unexpected Exa")
      end
    end
  end

  defp env(key, value), do: SystemsRuntime.Test.put_env(:salix_agent, key, value)

  defp success do
    owner = self()

    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn)

      send(
        owner,
        {:vertex, Plug.Conn.request_url(conn),
         Plug.Conn.get_req_header(conn, "cf-aig-authorization"), Jason.decode!(raw)}
      )

      Req.Test.json(conn, %{
        "candidates" => [
          %{
            "finishReason" => "STOP",
            "content" => %{
              "parts" => [
                %{"thought" => true, "text" => "hidden"},
                %{"text" => "書道"},
                %{"text" => " アプリ"}
              ]
            },
            "groundingMetadata" => @metadata
          }
        ]
      })
    end)
  end

  test "every environment defaults to Exa and an explicit deployment setting wins" do
    keys = ~w(COMMA_ENVIRONMENT SALIX_WEB_SEARCH_PROVIDER COMMA_SUBSYSTEMS)
    previous = Map.new(keys, &{&1, System.get_env(&1)})
    on_exit(fn -> System.put_env(previous) end)
    System.put_env("COMMA_SUBSYSTEMS", "salix")

    for {environment, override, expected} <- [
          {"staging", nil, :exa},
          {"staging", "vertex_grounding", :vertex_grounding},
          {"production", nil, :exa},
          {"prod", "vertex_grounding", :vertex_grounding},
          {"staging", "exa", :exa}
        ] do
      System.put_env("COMMA_ENVIRONMENT", environment)
      System.put_env(%{"SALIX_WEB_SEARCH_PROVIDER" => override})

      config =
        Config.Reader.read!(Path.expand("../../../config/runtime.exs", __DIR__),
          env: :test,
          target: :host
        )

      assert config[:salix_agent][:web_search_provider] == expected
    end
  end

  test "Exa stays the default with a Vertex profile and overrides a Google default" do
    success()
    assert {:ok, [%{"title" => "Exa"}]} = Web.search("q")
    assert_received {"POST", "/search"}
    env(:web_search_provider, :vertex_grounding)
    assert Tools.web_search(%{"query" => "q", "provider" => "exa"}, %{}) =~ "https://example.org"
    assert_received {"POST", "/search"}
    refute_received {:vertex, _, _, _}

    assert %{"groundingMetadata" => @metadata} =
             Tools.web_search(%{"query" => "q"}, %{}) |> Jason.decode!()

    assert_received {:vertex, _, _, _}
    refute_received {"POST", _}
  end

  test "explicit and default Google searches reject every Exa option before HTTP" do
    success()

    for {default, args} <- [{:exa, %{"provider" => "google"}}, {:vertex_grounding, %{}}],
        {key, value} <- [type: "deep", include_text: ["word"], max_age_hours: 0, type: nil] do
      env(:web_search_provider, default)
      params = Map.merge(args, %{"query" => "q", Atom.to_string(key) => value})

      error = ~s(web.search: type, include_text, and max_age_hours require provider "exa")
      assert {:error, ^error} = Tools.validate_tool_params("web.search", params, tool_context())
      assert_raise RuntimeError, error, fn -> Tools.web_search(params, %{}) end
    end

    refute_received {:vertex, _, _, _}
    refute_received {"POST", _}
  end

  test "invalid providers and missing Exa credentials never start Google Search" do
    success()
    assert {:error, :invalid_provider} = Web.search("q", provider: :unknown)
    reject = fn conn -> Plug.Conn.send_resp(conn, 503, "") end
    assert {:error, {:http, 503}} = Web.search("q", provider: :exa, plug: reject, retry: false)
    SystemsRuntime.Test.delete_env(:salix_agent, :exa_api_key)
    assert {:error, :not_configured} = Web.search("q", provider: :exa)
    refute_received {:vertex, _, _, _}
    refute_received {"POST", _}
  end

  test "native request returns one intact response and all citation mappings without Exa" do
    success()
    args = %{"query" => "書道", "limit" => 1, "provider" => "google"}
    ctx = tool_context()

    assert :ok = Tools.validate_tool_params("web.search", args, ctx)

    assert {:error, _} =
             Tools.validate_tool_params("web.search", %{args | "provider" => "invalid"}, ctx)

    output = Tools.web_search(args, ctx)
    assert %{"text" => "書道 アプリ", "groundingMetadata" => @metadata} = Jason.decode!(output)
    url = @base <> "/publishers/google/models/gemini-helium:generateContent"

    assert_received {:vertex, ^url, ["Bearer cf-grounding-test-000000"],
                     %{
                       "tools" => [%{"google_search" => %{}}],
                       "generationConfig" => %{"thinkingConfig" => %{"thinkingLevel" => "low"}}
                     }}

    refute_received {"POST", _}
    refute_received {"GET", _}
  end

  test "Google Search stays off Exa without a native profile", %{profile: p} do
    AccountPool.delete(AccountPool.platform_tenant(), p["id"], p["version"])
    assert {:error, {:grounding, :not_configured}} = Web.search("q", provider: :vertex_grounding)
    refute_received {"POST", _}
  end

  test "operators apply only after validated inputs" do
    success()

    env(:web_search_provider, :vertex_grounding)

    assert {:error, :conflicting_domain_filters} =
             Web.search("q", include_domains: ["a.org"], exclude_domains: ["b.org"])

    assert {:error, :invalid_start_published_date} =
             Web.search("q", start_published_date: "2026-02-30")

    assert {:error, :invalid_include_domains} = Web.search("q", include_domains: ["a.org junk"])
    assert {:error, :invalid_exclude_domains} = Web.search("q", exclude_domains: ["a.org/"])
    refute_received {:vertex, _, _, _}

    assert {:ok,
            [%{"title" => _, "url" => @uri, "text" => "書道 アプリ", "groundingMetadata" => @metadata}]} =
             Web.search("q",
               provider: :vertex_grounding,
               include_domains: ["a.org", "b.org"],
               start_published_date: "2026-03-03T01:00:00+08:00"
             )

    assert_received {:vertex, _, _, %{"contents" => [%{"parts" => [%{"text" => query}]}]}}
    assert sites(query) == MapSet.new([{"site", "a.org"}, {"site", "b.org"}])
    assert [[date]] = Regex.scan(~r/after:(\d{4}-\d\d-\d\d)/, query, capture: :all_but_first)
    assert Date.from_iso8601!(date) == ~D[2026-03-02]

    assert {:ok, [_]} =
             Web.search("q", provider: :vertex_grounding, exclude_domains: ["a.org", "b.org"])

    assert_received {:vertex, _, _, %{"contents" => [%{"parts" => [%{"text" => excluded}]}]}}
    assert sites(excluded) == MapSet.new([{"-site", "a.org"}, {"-site", "b.org"}])
  end

  defp sites(query) do
    for [op, host] <- Regex.scan(~r/(-?site):([a-z0-9.-]+)/i, query, capture: :all_but_first),
        into: MapSet.new(),
        do: {op, host}
  end

  test "gateway redirects cannot forward authorization or trigger another request" do
    owner = self()

    Req.Test.stub(__MODULE__, fn conn ->
      send(owner, :called)
      conn |> Plug.Conn.put_resp_header("location", @uri) |> Plug.Conn.send_resp(302, "")
    end)

    assert {:error, {:grounding, {:http, 302}}} = Web.search("q", provider: :vertex_grounding)
    assert_received :called
    refute_received :called
    refute_received {"POST", _}
  end

  test "provider failure, missing citations and timeout do not retry or switch to Exa" do
    owner = self()

    Req.Test.stub(__MODULE__, fn conn ->
      send(owner, :called)
      Plug.Conn.send_resp(conn, 500, "do not expose")
    end)

    assert_raise RuntimeError, ~r/Grounding.*500/, fn ->
      Tools.web_search(%{"query" => "q", "provider" => "google"}, %{})
    end

    assert_received :called
    refute_received :called

    Req.Test.stub(__MODULE__, fn conn ->
      Req.Test.json(conn, %{"candidates" => [%{"finishReason" => "STOP"}]})
    end)

    assert {:error, {:grounding, :invalid_response}} =
             Web.search("q", provider: :vertex_grounding)

    Req.Test.stub(__MODULE__, fn conn -> Req.Test.transport_error(conn, :timeout) end)
    assert {:error, {:grounding, :timeout}} = Web.search("q", provider: :vertex_grounding)
    refute_received {"POST", _}
  end

  test "nearby DNS labels are ordinary page hosts" do
    for host <-
          ~w(notvertexaisearch.cloud.google.com vertexaisearch.cloud.google.com.example.org example.org) do
      assert Web.public_url?("https://#{host}/page")
    end
  end

  for status <- [200, 503] do
    test "the response budget also applies to HTTP #{status}" do
      Req.Test.stub(__MODULE__, fn conn ->
        Plug.Conn.send_resp(conn, unquote(status), String.duplicate("x", 512 * 1024 + 1))
      end)

      assert {:error, {:grounding, :response_too_large}} =
               Web.search("q", provider: :vertex_grounding)

      refute_received {"POST", _}
    end
  end

  defp tool_context do
    ctx =
      SalixAgent.TestSupport.with_plugin_projection(%{
        agent_id: "grounding-agent",
        session_id: "grounding-session",
        role: "worker",
        runtime_kind: :script
      })

    Map.put(
      ctx,
      :tool_disclosure,
      SalixAgent.ToolDisclosure.materialize_static("worker", :script, ctx)
    )
  end

  test "cancelling during profile lookup stops the worker before any POST" do
    owner = self()
    handler = {__MODULE__, make_ref()}
    tenant = AccountPool.platform_tenant()

    :ok =
      :telemetry.attach(
        handler,
        [:salix_store, :repo, :query],
        fn _, _, meta, _ ->
          if meta.params == [tenant] and meta.query =~ "subscription_accounts",
            do: pause_worker(owner)
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler) end)

    env(:web_grounding_plug, fn conn ->
      send(owner, :post)
      Plug.Conn.send_resp(conn, 500, "")
    end)

    cancel_search()
  end

  test "cancelling an in-flight Vertex POST stops the request worker" do
    owner = self()

    env(:web_grounding_plug, fn conn ->
      pause_worker(owner)
      Plug.Conn.send_resp(conn, 500, "")
    end)

    cancel_search()
  end

  defp pause_worker(owner) do
    send(owner, {:paused, self()})

    receive do
      :release -> :ok
    end
  end

  defp cancel_search do
    require SystemsClock.Assertions

    SystemsClock.manual(
      scope: SalixAgent.TestSupport.Settle.scope(),
      io: SalixAgent.TestSupport.Settle.io()
    )

    on_exit(&SystemsClock.reset/0)
    ctx = tool_context()
    call = %{id: "google", name: "web.search", args: %{"query" => "q", "provider" => "google"}}
    assert {_, [_] = pending} = Tools.execute_with_async_window([call], ctx)
    SystemsClock.Assertions.settle_receive({:paused, worker})
    monitor = Process.monitor(worker)
    Tools.cancel_speculative_reads(ctx.agent_id, pending)
    SystemsClock.settle()
    stopped = not Process.alive?(worker)
    send(worker, :release)
    SystemsClock.settle()
    refute_received :post
    assert stopped
    assert_received {:DOWN, ^monitor, :process, ^worker, :killed}
  end

  test "expired search does not contact a provider" do
    success()
    now = SystemsClock.monotonic_time(:millisecond)

    assert {:error, {:transport, :timeout}} = Web.search("q", deadline_ms: now)

    assert_raise RuntimeError, ~r/timeout/, fn ->
      Tools.web_search(%{"query" => "q", "provider" => "google"}, %{tool_deadline_ms: now})
    end

    refute_received {:vertex, _, _, _}
    refute_received {"POST", _}
  end

  for {opts, budget_ms} <- [
        {[], 30_000},
        {[deadline_ms: nil], 30_000},
        {[receive_timeout: 60_000], 30_000},
        {[receive_timeout: 8_000, retry: false], 8_000},
        {[deadline_ms: 500], 500},
        {[deadline_ms: 60_000], 30_000},
        {[deadline_ms: 60_000, receive_timeout: 8_000], 8_000}
      ] do
    test "Exa stops at #{budget_ms} ms with #{inspect(opts)}" do
      SystemsClock.manual()
      on_exit(fn -> SystemsClock.reset() end)
      now = SystemsClock.monotonic_time(:millisecond)
      owner = self()

      slow = fn conn ->
        send(owner, :exa_started)
        SystemsClock.sleep(40_000)
        Req.Test.json(conn, %{results: []})
      end

      opts = unquote(opts)

      opts =
        if opts[:deadline_ms], do: Keyword.update!(opts, :deadline_ms, &(&1 + now)), else: opts

      task = Task.async(fn -> Web.search("q", [provider: :exa, plug: slow] ++ opts) end)

      SystemsClock.run_for(unquote(budget_ms) - 1, io: [])
      assert_received :exa_started
      refute Task.yield(task, 0)
      SystemsClock.run_for(1, io: [])
      assert {:ok, {:error, {:transport, :timeout}}} = Task.yield(task, 0)
    end
  end

  test "an Exa retry shares the original 30 second budget" do
    SystemsClock.manual()
    on_exit(fn -> SystemsClock.reset() end)
    owner = self()

    Req.Test.expect(__MODULE__, fn conn ->
      SystemsClock.sleep(18_000)
      conn |> Plug.Conn.put_resp_header("retry-after", "0") |> Plug.Conn.send_resp(503, "")
    end)

    Req.Test.expect(__MODULE__, fn conn ->
      send(owner, :retry_started)
      SystemsClock.sleep(18_000)
      Req.Test.json(conn, %{results: []})
    end)

    task = Task.async(fn -> Web.search("q", provider: :exa, plug: {Req.Test, __MODULE__}) end)
    SystemsClock.run_for(29_999, io: [])
    assert_received :retry_started
    refute Task.yield(task, 0)
    SystemsClock.run_for(1, io: [])
    assert {:ok, {:error, {:transport, :timeout}}} = Task.yield(task, 0)
  end

  for {caller_ms, budget_ms} <- [{500, 500}, {30_000, 15_000}] do
    test "a caller with #{caller_ms} ms left stops at #{budget_ms} ms" do
      SystemsClock.manual()
      on_exit(fn -> SystemsClock.reset() end)
      owner = self()

      Req.Test.stub(__MODULE__, fn conn ->
        send(owner, :started)
        SystemsClock.sleep(40_000)
        Plug.Conn.send_resp(conn, 500, "late")
      end)

      now = SystemsClock.monotonic_time(:millisecond)

      task =
        Task.async(fn ->
          assert_raise RuntimeError, ~r/timeout/, fn ->
            Tools.web_search(%{"query" => "q", "provider" => "google"}, %{
              tool_deadline_ms: now + unquote(caller_ms)
            })
          end
        end)

      SystemsClock.await_timers(2)
      assert_received :started
      SystemsClock.advance(unquote(budget_ms) - 1)
      refute Task.yield(task, 0)
      SystemsClock.advance(1)
      assert %RuntimeError{} = SystemsClock.Test.settled_await(task)
      assert SystemsClock.monotonic_time(:millisecond) == now + unquote(budget_ms)
    end
  end

  test "a failed direct read is distinct from missing configuration and partial success", %{
    page: page
  } do
    env(:http_request_allow_private_hosts, true)
    SystemsRuntime.Test.delete_env(:salix_agent, :exa_api_key)
    url = page <> "/missing"
    assert {:error, :not_configured} = Web.contents(url)
    refute_received {"GET", _}

    assert_raise RuntimeError, ~r/direct_fetch_failed/, fn ->
      Web.exa_contents(%{"url" => url}, %{})
    end

    assert_received {"GET", "/page/missing"}

    assert %{"count" => 1, "results" => [%{"url" => ^page}]} =
             Web.exa_contents(%{"urls" => [url, page]}, %{}) |> Jason.decode!()
  end

  test "citation hosts cannot be read through any page reader", %{page: page} do
    env(:http_request_allow_private_hosts, true)

    for url <- [
          @uri,
          "  https://a.b.VERTEXAISEARCH.cloud.google.com.:8443/abc  ",
          "https://VertexAiSearch.Cloud.Google.Com.:443/x",
          "https://%76ertexaisearch.cloud.google.com/x"
        ] do
      refute Web.public_url?(url)
      assert {:error, :invalid} = Web.contents(url)
      assert {:error, :invalid_url} = HttpRequest.public_get(url)
      assert_raise RuntimeError, ~r/citation/, fn -> Web.exa_contents(%{"url" => url}, %{}) end
      assert_raise RuntimeError, ~r/citation/, fn -> HttpRequest.request(%{"url" => url}, %{}) end
    end

    refute_received {"POST", _}
    reject = fn conn -> Plug.Conn.send_resp(conn, 503, "") end
    assert {:error, {:http, 503}} = Web.search("q", provider: :exa, plug: reject, retry: false)
    SystemsRuntime.Test.delete_env(:salix_agent, :exa_api_key)
    assert {:error, :not_configured} = Web.contents([@uri, page])

    assert %{"results" => [%{"url" => ^page, "text" => "Page body"}]} =
             Web.exa_contents(%{"urls" => [@uri, page]}, %{}) |> Jason.decode!()

    assert_received {"GET", "/page"}
    refute_received {"GET", _}
    refute_received {"POST", _}
  end
end
