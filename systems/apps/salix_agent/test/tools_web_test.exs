defmodule SalixAgent.ToolsWebTest do
  @moduledoc """
  Web/script/skill tool ports (`SalixAgent.Tools.Web`): `web.read_pages`
  against a Bandit mock of the Exa /contents endpoint, `script.run_file`
  against the real spinfoam child with VFS-seeded C programs (skipped without
  the pinned binary). Against the Fake S3 backend.
  """
  use SystemsClock.Case, async: false

  alias SalixAgent.Tools.Web
  alias SalixAgent.{AgentWorkspace, SpinfoamFixture, ToolDisclosure}

  defmodule MockExa do
    @moduledoc "Mock Exa /search and /contents endpoints; records requests for assertions."
    @behaviour Plug
    import Plug.Conn

    def start_link(_), do: Agent.start_link(fn -> [] end, name: __MODULE__)
    def child_spec(_), do: %{id: __MODULE__, start: {__MODULE__, :start_link, [[]]}}
    def requests, do: Agent.get(__MODULE__, & &1)
    def last_request, do: __MODULE__ |> Agent.get(& &1) |> List.first()
    def reply_with(results), do: Agent.update(__MODULE__, &[%{response: results} | &1])

    @impl true
    def init(opts), do: opts

    @impl true
    def call(%{method: "POST", request_path: "/search"} = conn, _opts) do
      {:ok, raw, conn} = read_body(conn)
      req = Jason.decode!(raw)
      api_key = conn |> get_req_header("x-api-key") |> List.first()
      Agent.update(__MODULE__, &[%{body: req, api_key: api_key} | &1])

      case req["query"] do
        "402" ->
          send_resp(conn, 402, "credits exhausted")

        "429" ->
          send_resp(conn, 429, "rate limited")

        "empty" ->
          Req.Test.json(conn, %{"results" => []})

        "dates" ->
          results =
            for date <- [nil, 0, %{}, "  ", " 2026-01-01 ", String.duplicate("x", 80)] do
              %{"url" => "https://example.org", "publishedDate" => date}
            end

          Req.Test.json(conn, %{"results" => results})

        "long" ->
          Req.Test.json(conn, %{"results" => [%{"url" => String.duplicate("x", 4097)}]})

        _ ->
          results =
            for n <- 1..11 do
              item = %{"title" => "T#{n}", "url" => "https://example.org/#{n}", "text" => "Body"}
              if n == 1, do: Map.put(item, "publishedDate", "2026-02-20T17:00:00Z"), else: item
            end

          Req.Test.json(conn, %{"results" => results})
      end
    end

    def call(%{method: "POST", request_path: "/contents"} = conn, _opts) do
      {:ok, raw, conn} = read_body(conn)
      req = Jason.decode!(raw)
      api_key = conn |> get_req_header("x-api-key") |> List.first()
      Agent.update(__MODULE__, &[%{body: req, api_key: api_key} | &1])

      urls = req["urls"] || []

      cond do
        results = Enum.find_value(requests(), & &1[:response]) ->
          Req.Test.json(conn, %{results: results})

        Enum.any?(urls, &String.contains?(&1, "exa-402")) ->
          send_resp(conn, 402, "credits exhausted")

        Enum.any?(urls, &String.contains?(&1, "/partial/")) ->
          results =
            for url <- Enum.reverse(urls),
                path = URI.parse(url).path,
                path in ~w(/partial/ok /partial/blank /partial/shell /partial/footer /partial/down) do
              text =
                case path do
                  "/partial/ok" -> "OK"
                  "/partial/blank" -> "   "
                  "/partial/shell" -> "You need to enable JavaScript to run this app."
                  "/partial/footer" -> "© 2026 Google LLC"
                  "/partial/down" -> ""
                end

              %{url: url, title: "Original", text: text, highlights: ["source"]}
            end

          Req.Test.json(conn, %{
            requestId: "partial",
            costDollars: %{total: 0.01},
            results: results
          })

        Enum.any?(urls, &String.contains?(&1, "exa-429")) ->
          send_resp(conn, 429, "rate limited")

        Enum.any?(urls, &String.contains?(&1, "exa-500")) ->
          send_resp(conn, 500, "upstream error")

        Enum.any?(urls, &String.contains?(&1, "fail")) ->
          send_resp(conn, 404, "no such page")

        true ->
          results =
            Enum.map(urls, fn u ->
              %{
                "title" => "  Title #{u}  ",
                "url" => u,
                "author" => "",
                "publishedDate" => "2026-01-01",
                "text" => "text for #{u}",
                "highlights" => []
              }
            end)

          resp = %{
            "requestId" => "req-1",
            "results" => results,
            "costDollars" => %{"total" => 0.001}
          }

          conn
          |> put_resp_content_type("application/json")
          |> send_resp(200, Jason.encode!(resp))
      end
    end

    def call(%{method: "GET", request_path: "/exa-402-html"} = conn, _opts) do
      Agent.update(__MODULE__, &[%{direct_get: conn.request_path} | &1])

      html = """
      <!doctype html>
      <html>
        <head>
          <title>  Release &amp; Status  </title>
          <style>.hidden { display: none; }</style>
        </head>
        <body>
          <script>window.__secret = "skip-me";</script>
          <h1>Service Healthy</h1>
          <p>All &lt;core&gt; endpoints are up.</p>
          <!-- hidden comment -->
        </body>
      </html>
      """

      conn
      |> put_resp_content_type("text/html; charset=utf-8")
      |> send_resp(200, html)
    end

    def call(%{method: "GET", request_path: "/exa-402-long"} = conn, _opts) do
      Agent.update(__MODULE__, &[%{direct_get: conn.request_path} | &1])

      body =
        "<html><head><title>Long</title></head><body>" <>
          String.duplicate("a", 800) <> "</body></html>"

      conn
      |> put_resp_content_type("text/html")
      |> send_resp(200, body)
    end

    def call(%{method: "GET", request_path: "/exa-402-down"} = conn, _opts) do
      Agent.update(__MODULE__, &[%{direct_get: conn.request_path} | &1])
      send_resp(conn, 503, "origin unavailable")
    end

    def call(%{method: "GET", request_path: "/exa-402-unclosed-only"} = conn, _opts) do
      Agent.update(__MODULE__, &[%{direct_get: conn.request_path} | &1])

      conn
      |> put_resp_content_type("text/html")
      |> send_resp(200, "<html><body><script>var secret_only = 1; // truncated")
    end

    def call(%{method: "GET", request_path: "/exa-402-unclosed-tail"} = conn, _opts) do
      Agent.update(__MODULE__, &[%{direct_get: conn.request_path} | &1])

      html =
        "<html><head><title>Safe &amp;lt;Title&amp;gt;</title></head>" <>
          "<body><p>Visible &amp;lt;ok&amp;gt;</p><script>secret_js_leak();"

      conn
      |> put_resp_content_type("text/html")
      |> send_resp(200, html)
    end

    def call(%{method: "GET", request_path: "/exa-402-utf8-trunc"} = conn, _opts) do
      Agent.update(__MODULE__, &[%{direct_get: conn.request_path} | &1])
      # 131_071 ASCII bytes + 3-byte UTF-8 char ("中") so 131_072 byte cap splits mid-codepoint.
      body = "prefix " <> String.duplicate("a", 131_064) <> "中"

      conn
      |> put_resp_content_type("text/plain; charset=utf-8")
      |> send_resp(200, body)
    end

    def call(%{method: "GET", request_path: "/exa-402-bad-utf8-mid"} = conn, _opts) do
      Agent.update(__MODULE__, &[%{direct_get: conn.request_path} | &1])
      body = "hello " <> <<0xFF, 0xFE>> <> " world"

      conn
      |> put_resp_content_type("text/plain")
      |> send_resp(200, body)
    end

    def call(%{method: "GET", request_path: "/exa-402-gzip"} = conn, _opts) do
      Agent.update(__MODULE__, &[%{direct_get: conn.request_path} | &1])

      conn
      |> put_resp_header("content-encoding", "gzip")
      |> put_resp_content_type("text/html")
      |> send_resp(200, "<html><body>compressed</body></html>")
    end

    def call(%{method: "GET", request_path: "/exa-402-upper-html"} = conn, _opts) do
      Agent.update(__MODULE__, &[%{direct_get: conn.request_path} | &1])
      # Intentionally omit Content-Type header to test case-insensitive <HTML> sniffing.
      conn
      |> delete_resp_header("content-type")
      |> send_resp(
        200,
        "<HTML><HEAD><TITLE>Upper Title</TITLE></HEAD><BODY><p>Upper Body</p></BODY></HTML>"
      )
    end

    def call(%{method: "GET", request_path: "/exa-402-unclosed-fake-title"} = conn, _opts) do
      Agent.update(__MODULE__, &[%{direct_get: conn.request_path} | &1])

      conn
      |> put_resp_content_type("text/html")
      |> send_resp(200, "<script>const tpl = \"<title>Demo</title>\"")
    end

    def call(%{method: "GET", request_path: "/exa-402-mismatched-close"} = conn, _opts) do
      Agent.update(__MODULE__, &[%{direct_get: conn.request_path} | &1])

      html =
        "<script>const x = \"</style>\"; const secret = \"LEAK\";</script><p>Real body</p>"

      conn
      |> put_resp_content_type("text/html")
      |> send_resp(200, html)
    end

    def call(%{method: "GET", request_path: "/exa-402-bad-utf8-trunc"} = conn, _opts) do
      Agent.update(__MODULE__, &[%{direct_get: conn.request_path} | &1])
      # Truncated at 131_072 bytes with an invalid 0xFF byte followed by ASCII 'a' at the tail.
      body = String.duplicate("a", 131_070) <> <<0xFF, ?a>> <> "tail"

      conn
      |> put_resp_content_type("text/plain")
      |> send_resp(200, body)
    end

    def call(%{method: "GET", request_path: "/exa-402-budget-1"} = conn, _opts) do
      Agent.update(__MODULE__, &[%{direct_get: conn.request_path} | &1])

      conn
      |> put_resp_content_type("text/plain")
      |> send_resp(200, "first page ok")
    end

    def call(%{method: "GET", request_path: "/exa-402-budget-2"} = conn, _opts) do
      Agent.update(__MODULE__, &[%{direct_get: conn.request_path} | &1])
      SystemsClock.advance(20_000)

      conn
      |> put_resp_content_type("text/plain")
      |> send_resp(200, "timed out second page")
    end

    def call(%{method: "GET", request_path: "/exa-402-budget-3"} = conn, _opts) do
      Agent.update(__MODULE__, &[%{direct_get: conn.request_path} | &1])

      conn
      |> put_resp_content_type("text/plain")
      |> send_resp(200, "should not be fetched")
    end

    def call(%{method: "GET", request_path: "/exa-402-budget-slow"} = conn, _opts) do
      Agent.update(__MODULE__, &[%{direct_get: conn.request_path} | &1])
      SystemsClock.advance(5_001)

      conn
      |> put_resp_content_type("text/plain")
      |> send_resp(200, "exceeded per-url timeout")
    end

    def call(%{method: "GET", request_path: "/exa-429-html"} = conn, _opts) do
      Agent.update(__MODULE__, &[%{direct_get: conn.request_path} | &1])

      conn
      |> put_resp_content_type("text/html")
      |> send_resp(200, "<html><body>nope</body></html>")
    end

    def call(%{method: "GET", request_path: "/exa-500-html"} = conn, _opts) do
      Agent.update(__MODULE__, &[%{direct_get: conn.request_path} | &1])

      conn
      |> put_resp_content_type("text/html")
      |> send_resp(200, "<html><body>nope</body></html>")
    end

    def call(%{method: "GET", request_path: "/partial/" <> path} = conn, _opts) do
      Agent.update(__MODULE__, &[%{direct_get: conn.request_path} | &1])
      html = put_resp_content_type(conn, "text/html")

      case path do
        "title" ->
          send_resp(html, 200, "<title>Site</title>")

        "delay" ->
          SystemsClock.advance(4_600)
          send_resp(html, 200, "<p>finished</p>")

        "article" ->
          send_resp(html, 200, """
          <title>Site</title><meta property="og:title" content="  ">
          <script type="application/ld+json">
          {"@graph":[{"@type":"Organization","name":"Publisher","description":"Company history"},
          {"@type":"Article","headline":"  ","name":"Launch","description":"Mission","articleBody":"Success"}]}
          </script>
          <script type="application/ld+json">{"@type":"WebPage","author":"Wrong author"}</script>
          """)

        "empty-meta" ->
          send_resp(html, 200, """
          <title>Visible</title><meta property="og:title" content=""><p>Body</p>
          """)

        "player" ->
          send_resp(html, 200, """
          <script>var ytInitialPlayerResponse = {};
          ytInitialPlayerResponse = {"videoDetails":{"title":"  "}};
          ytInitialPlayerResponse = {"videoDetails":{"title":"Clip","viewCount":" "},
            "microformat":{"playerMicroformatRenderer":{"viewCount":"42"}}};
          ytInitialPlayerResponse = {"videoDetails":{"title":"Later"}};</script><p>Summary</p>
          """)

        "micro" ->
          send_resp(html, 200, """
          <script>ytInitialPlayerResponse = {"microformat":{"playerMicroformatRenderer":
            {"title":{"simpleText":"Only micro"},"viewCount":"91"}}};</script>
          """)

        "player-limit" ->
          send_resp(html, 200, """
          <script>#{String.duplicate("ytInitialPlayerResponse = {};", 4)}
          ytInitialPlayerResponse = {"videoDetails":{"title":"Too late"}};</script><p>Summary</p>
          """)

        "down" ->
          send_resp(conn, 503, "")

        "slow" ->
          SystemsClock.advance(5_001)
          send_resp(html, 200, "too late")

        "budget" ->
          SystemsClock.advance(20_000)
          send_resp(html, 200, "too late")

        "binary" ->
          conn
          |> put_resp_content_type("application/octet-stream")
          |> send_resp(200, String.duplicate("x", 3 * 1024 * 1024))

        "over" ->
          prefix = "<p>visible</p><script>"
          padding = String.duplicate("x", 2 * 1024 * 1024 - byte_size(prefix) - 1)
          send_resp(html, 200, prefix <> padding <> "中</script><p>outside</p>")

        "metadata" ->
          send_resp(html, 200, """
          <meta content="OG &amp; title" property="og:title">
          <meta property="og:description" content="OG summary">
          <meta name="description" content="Other &#x26; details">
          <script type="application/ld+json">{malformed}</script>
          <script type="application/ld+json">
          {"@graph":[{"headline":"Article","author":[{"name":"Reporter"}],
          "datePublished":"2026-03-04","articleBody":"First paragraph","description":"Abstract"}]}
          </script>
          <noscript>hidden</noscript><a style="display: none;">hidden link</a>
          <div hidden>hidden block</div><p>Static &amp; text</p>
          """)

        video when video in ["watch", "shorts"] ->
          details = %{
            title: "A short film",
            author: "Director",
            viewCount: "3240000",
            shortDescription:
              "Quoted \"; }\" line\n" <>
                String.duplicate("景", 4500) <>
                " https://studio.example/?v=1&lang=zh"
          }

          micro = %{publishDate: "2026-02-01"}

          {details, micro} =
            if video == "shorts" do
              {Map.delete(details, :viewCount), Map.put(micro, :viewCount, details.viewCount)}
            else
              {details, micro}
            end

          player = %{
            videoDetails: details,
            microformat: %{playerMicroformatRenderer: micro},
            streamingData: %{url: "hidden-stream"}
          }

          send_resp(html, 200, """
          <title>Generic</title><script>#{String.duplicate("x", 832 * 1024)}</script>
          <script>var ytInitialPlayerResponse = #{Jason.encode!(player)}; hidden_js();</script>
          <p>#{String.duplicate("尾", 30_000)}</p>
          """)

        _ ->
          send_resp(html, 200, "<p>direct #{path}</p>")
      end
    end

    def call(%{method: "GET", request_path: path} = conn, _opts)
        when path in ["/", "/news", "/news/"] do
      Agent.update(__MODULE__, &[%{direct_get: path} | &1])
      send_resp(conn, 200, "direct #{path}")
    end

    def call(conn, _opts), do: send_resp(conn, 404, "not found")
  end

  defmodule SuccessfulInternalSendIMProvider do
    @behaviour SalixAgent.Tools.ImRouter

    def set_owner(pid), do: SystemsRuntime.PersistentTerm.put({__MODULE__, :owner}, pid)

    @impl true
    def list_connects(_agent_id),
      do: {:ok, [%{"connect_id" => "internal", "provider" => "internal"}]}

    @impl true
    def provider_manual("internal") do
      {:ok,
       %{
         "provider" => "internal",
         "apis" => [
           %{
             "name" => "internal.send_message",
             "safety" => "write",
             "required_params" => ["conversation_id", "content"],
             "parameters" => %{
               "conversation_id" => "target conversation",
               "content" => "visible content"
             }
           }
         ]
       }}
    end

    def provider_manual(_provider), do: {:error, :unsupported}

    @impl true
    def call_api(agent_id, "internal", "internal.send_message", args) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.PersistentTerm.get({__MODULE__, :owner}),
        {:nested_file_send, agent_id, args}
      )

      {:ok, %{"ok" => true}}
    end
  end

  setup do
    prev = SystemsRuntime.get_env(:salix_store, :s3_backend)
    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
    start_supervised!(SalixStore.S3.Fake)

    on_exit(fn ->
      SystemsRuntime.put_env(:salix_store, :s3_backend, prev)
    end)

    agent = SalixAgent.TestSupport.new_agent_id()

    read_call =
      Jason.encode!(%{"tool" => "fs.read_file", "args" => %{"path" => "/notes/source.txt"}})

    send_call =
      Jason.encode!(%{
        "tool" => "im_api.internal.send_message",
        "args" => %{
          "connect_id" => "internal",
          "conversation_id" => "conversation-source",
          "content" => [%{"type" => "text", "text" => "from file"}]
        }
      })

    workspace_events = [
      write_event(agent, "/scripts/add.c", SpinfoamFixture.script_result_program("3")),
      write_event(agent, "/scripts/env.c", SpinfoamFixture.script_env_program()),
      write_event(
        agent,
        "/scripts/read-via-host.c",
        SpinfoamFixture.script_call_program(read_call, pick: "content")
      ),
      write_event(
        agent,
        "/scripts/nested-send.c",
        SpinfoamFixture.script_call_program(send_call, pick: "ok")
      ),
      write_event(agent, "/notes/source.txt", "alpha from vfs"),
      write_event(agent, "/notes/skillish.md", "terraform mentioned outside skill roots")
    ]

    commit_workspace!(agent, "tools-web-seed", workspace_events)

    ctx =
      %{agent_id: agent, role: "worker", runtime_kind: :script}
      |> SalixAgent.TestSupport.with_plugin_projection()

    disclosure = ToolDisclosure.materialize("worker", :script, ctx)

    {:ok, agent: agent, ctx: Map.put(ctx, :tool_disclosure, disclosure)}
  end

  describe "defs/0" do
  end

  describe "Exa (Bandit mock)" do
    setup do
      start_supervised!(MockExa)

      # Retry on port collisions (randomized ports can collide across suites).
      port =
        Enum.find_value(1..10, fn _ ->
          p = 40000 + :erlang.phash2(SystemsRuntime.Proc.make_ref(), 20000)

          case start_supervised(
                 {Bandit, plug: MockExa, port: p, thousand_island_options: [num_acceptors: 2]},
                 id: {:bandit, p}
               ) do
            {:ok, _pid} -> p
            {:error, _} -> nil
          end
        end)

      prev_base = SystemsRuntime.get_env(:salix_agent, :exa_base_url)
      prev_key = SystemsRuntime.get_env(:salix_agent, :exa_api_key)
      SystemsRuntime.put_env(:salix_agent, :exa_base_url, "http://127.0.0.1:#{port}")
      SystemsRuntime.put_env(:salix_agent, :exa_api_key, "test-key")

      on_exit(fn ->
        restore_env(:exa_base_url, prev_base)
        restore_env(:exa_api_key, prev_key)
      end)

      {:ok, port: port}
    end

    test "an expired search does not send a request" do
      now = SystemsClock.monotonic_time(:millisecond)
      assert {:error, {:transport, :timeout}} = Web.search("q", deadline_ms: now)

      assert_raise RuntimeError, ~r/timeout/, fn ->
        SalixAgent.Tools.web_search(%{"query" => "q"}, %{tool_deadline_ms: now})
      end

      assert MockExa.requests() == []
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

        task = Task.async(fn -> Web.search("q", [plug: slow] ++ opts) end)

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

      task = Task.async(fn -> Web.search("q", plug: {Req.Test, __MODULE__}) end)
      SystemsClock.run_for(29_999, io: [])
      assert_received :retry_started
      refute Task.yield(task, 0)
      SystemsClock.run_for(1, io: [])
      assert {:ok, {:error, {:transport, :timeout}}} = Task.yield(task, 0)
    end

    test "without an Exa key, read_pages reports failed GETs and returns successful pages", %{
      port: port
    } do
      allow_local_pages(true)
      SystemsRuntime.delete_env(:salix_agent, :exa_api_key)
      base = "http://127.0.0.1:#{port}/partial/"
      missing = base <> "down"
      page = base <> "page"
      assert {:error, :not_configured} = Web.contents(missing)
      assert MockExa.requests() == []

      assert_raise RuntimeError, ~r/direct_fetch_failed/, fn ->
        Web.exa_contents(%{"url" => missing}, %{})
      end

      assert [%{direct_get: "/partial/down"}] = MockExa.requests()

      assert %{"count" => 1, "results" => [%{"url" => ^page, "text" => "direct page"}]} =
               Web.exa_contents(%{"urls" => [missing, page]}, %{}) |> Jason.decode!()
    end

    test "query-only searches include available dates and default to five results", %{ctx: ctx} do
      output = SalixAgent.Tools.web_search(%{"query" => "news"}, ctx)
      assert [first, second | _] = String.split(output, "\n\n")
      assert first == "### T1\nhttps://example.org/1\nPublished: 2026-02-20T17:00:00Z\nBody"
      assert second == "### T2\nhttps://example.org/2\nBody"
      assert {:ok, items} = Web.search("news")
      assert length(items) == 5
      assert hd(items)["publishedDate"] == "2026-02-20T17:00:00Z"

      assert MockExa.last_request().body == %{
               "query" => "news",
               "numResults" => 5,
               "contents" => %{"text" => %{"maxCharacters" => 1500}}
             }
    end

    test "search sends Exa options at the correct level", %{ctx: ctx} do
      term = String.duplicate("字", 33) <> "x"

      for {type, age} <- [{"auto", -1}, {"deep", 24}, {"deep-lite", 0}, {"fast", 8760}] do
        args = %{
          "query" => "news",
          "type" => type,
          "include_text" => ["  #{term}  "],
          "max_age_hours" => age,
          "exclude_domains" => ["example.org"]
        }

        assert :ok = SalixAgent.Tools.validate_tool_params("web.search", args, ctx)
        assert SalixAgent.Tools.web_search(args, ctx) =~ "https://example.org/1"

        assert MockExa.last_request().body == %{
                 "query" => "news",
                 "numResults" => 5,
                 "type" => type,
                 "includeText" => [term],
                 "excludeDomains" => ["example.org"],
                 "contents" => %{"text" => %{"maxCharacters" => 1500}, "maxAgeHours" => age}
               }
      end
    end

    test "the search schema rejects unknown modes, malformed phrases and invalid ages" do
      schema = SalixAgent.Tools.Schemas.schema("web.search")

      for {key, value} <- [
            {"type", "other"},
            {"include_text", []},
            {"include_text", [42]},
            {"include_text", [""]},
            {"max_age_hours", -2},
            {"max_age_hours", 8761},
            {"max_age_hours", 1.5}
          ] do
        assert {:error, _} =
                 SalixAgent.Tools.validate_schema(%{"query" => "news", key => value}, schema)
      end
    end

    test "invalid Exa options fail before HTTP", %{ctx: ctx} do
      for {key, reason, values} <- [
            {:type, :invalid_search_type, ["other", " deep ", :deep, nil]},
            {:include_text, :invalid_include_text,
             [
               "word",
               [],
               ["a", "b"],
               [1],
               ["  "],
               [<<0>>],
               ["a\nb"],
               [<<127>>],
               [String.duplicate("字", 34)],
               nil
             ]},
            {:max_age_hours, :invalid_max_age_hours, [-2, 8761, 1.0, "24", nil]}
          ],
          value <- values do
        args = %{"query" => "news", Atom.to_string(key) => value}
        assert {:error, ^reason} = Web.search("news", [{key, value}])
        assert {:error, _} = SalixAgent.Tools.validate_tool_params("web.search", args, ctx)
      end

      assert MockExa.requests() == []
    end

    test "search filters domains and dates, caps results and includes dates", %{ctx: ctx} do
      args = %{
        "query" => "news",
        "limit" => 8,
        "include_domains" => ["example.org", "news-2.example.co.jp"],
        "start_published_date" => "2026-02-01"
      }

      assert :ok = SalixAgent.Tools.validate_tool_params("web.search", args, ctx)

      output =
        SalixAgent.Tools.web_search(Map.merge(args, %{"headers" => [], "json" => %{}}), ctx)

      assert %{api_key: "test-key", body: body} = MockExa.last_request()

      assert body == %{
               "query" => "news",
               "numResults" => 8,
               "includeDomains" => args["include_domains"],
               "startPublishedDate" => "2026-02-01",
               "contents" => %{"text" => %{"maxCharacters" => 1500}}
             }

      items = String.split(output, "\n\n")
      assert [first, second | _] = items
      assert length(items) == 8
      assert first =~ "Published: 2026-02-20T17:00:00Z"
      assert second == "### T2\nhttps://example.org/2\nBody"

      date = "2026-02-01T05:00:00+09:00"
      assert {:ok, [one]} = Web.search("news", limit: 1, start_published_date: date)
      assert one["publishedDate"] == "2026-02-20T17:00:00Z"
      assert MockExa.last_request().body["startPublishedDate"] == date
      assert {:ok, ten} = Web.search("news", limit: 10)
      assert length(ten) == 10
    end

    test "search passes excluded hosts and rejects conflicting filters before HTTP", %{ctx: ctx} do
      args = %{"query" => "news", "exclude_domains" => ["spam.example", "news.example.org"]}
      assert :ok = SalixAgent.Tools.validate_tool_params("web.search", args, ctx)
      assert SalixAgent.Tools.web_search(args, ctx) =~ "https://example.org/1"
      assert MockExa.last_request().body["excludeDomains"] == args["exclude_domains"]

      assert_raise RuntimeError, "web.search: conflicting_domain_filters", fn ->
        SalixAgent.Tools.web_search(Map.put(args, "include_domains", ["example.org"]), ctx)
      end

      assert length(MockExa.requests()) == 1
    end

    test "search omits blank and non-string dates and bounds the remaining dates" do
      assert {:ok, items} = Web.search("dates", limit: 6)
      {invalid, [trimmed, long]} = Enum.split(items, 4)
      refute Enum.any?(invalid, &Map.has_key?(&1, "publishedDate"))
      assert trimmed["publishedDate"] == "2026-01-01"
      assert long["publishedDate"] == String.duplicate("x", 64)
    end

    test "invalid search filters never reach Exa", %{ctx: ctx} do
      bad_hosts = [
        "example.org",
        [],
        [nil],
        ["localhost"],
        ["127.0.0.1"],
        ["example.org", "example.org/path"],
        ["*.example.org"],
        ["https://example.org"],
        ["example.org:80"],
        ["a..org"],
        ["-a.org"],
        ["a-.org"],
        ["a.org\n"],
        [String.duplicate("x", 64) <> ".org"],
        [Enum.join(List.duplicate(String.duplicate("a", 63), 4), ".")],
        List.duplicate("example.org", 11)
      ]

      for {key, values} <- [
            {"limit", [0, 11, 2.5, false, nil, "5"]},
            {"include_domains", bad_hosts},
            {"exclude_domains", bad_hosts},
            {"start_published_date",
             [nil, "", "2025-02-29", "2026-02-20T25:00:00Z", "2026-02-20T00:00:00", "today"]}
          ],
          value <- values do
        assert_raise RuntimeError, "web.search: invalid_#{key}", fn ->
          SalixAgent.Tools.web_search(%{"query" => "news", key => value}, ctx)
        end
      end

      assert MockExa.requests() == []
    end

    test "search distinguishes empty results, refusals and request failures", %{ctx: ctx} do
      assert SalixAgent.Tools.web_search(%{"query" => "empty"}, ctx) == ""
      assert {:error, :invalid_response} = Web.search("long")
      assert {:error, {:http, 402}} = Web.search("402", retry: false)
      assert {:error, {:http, 429}} = Web.search("429", retry: false)

      assert {:error, {:transport, %Req.TransportError{reason: :timeout}}} =
               Web.search("timeout", plug: &Req.Test.transport_error(&1, :timeout), retry: false)

      SystemsRuntime.delete_env(:salix_agent, :exa_api_key)
      assert {:error, :not_configured} = Web.search("news")
      assert length(MockExa.requests()) == 4
    end

    test "fetches contents for comma-separated urls and formats the Go payload shape", %{ctx: ctx} do
      out = Web.exa_contents(%{"urls" => "http://x/a, http://x/b ,"}, ctx)
      decoded = Jason.decode!(out)

      assert decoded["count"] == 2
      assert decoded["requestId"] == "req-1"
      assert decoded["costDollars"] == %{"total" => 0.001}

      assert [r1, r2] = decoded["results"]
      assert r1["url"] == "http://x/a"
      assert r2["url"] == "http://x/b"
      # trimmed title, empty/omitempty fields dropped
      assert r1["title"] == "Title http://x/a"
      assert r1["text"] == "text for http://x/a"
      assert r1["publishedDate"] == "2026-01-01"
      refute Map.has_key?(r1, "author")
      refute Map.has_key?(r1, "highlights")

      # request carried the trimmed url list, the text cap, and the api key
      assert %{body: body, api_key: "test-key"} = MockExa.last_request()
      assert body["urls"] == ["http://x/a", "http://x/b"]
      assert body["text"] == %{"maxCharacters" => 32_000}
    end

    test "single url containing commas is sent intact without splitting, and empty urls fall back to url",
         %{ctx: ctx} do
      comma_url = "https://example.org/items?ids=1,2"

      assert :ok =
               SalixAgent.Tools.validate_tool_params("web.read_pages", %{"url" => comma_url}, ctx)

      out = Web.exa_contents(%{"url" => comma_url}, ctx)
      decoded = Jason.decode!(out)
      assert decoded["count"] == 1
      assert %{body: %{"urls" => [^comma_url]}} = MockExa.last_request()

      fallback_url = "https://example.org/a?ids=1,2"

      for empty_urls <- [[], "   ", " , "] do
        args = %{"urls" => empty_urls, "url" => fallback_url}
        assert :ok = SalixAgent.Tools.validate_tool_params("web.read_pages", args, ctx)
        out_fb = Web.exa_contents(args, ctx)
        assert Jason.decode!(out_fb)["count"] == 1
        assert %{body: %{"urls" => [^fallback_url]}} = MockExa.last_request()
      end

      before_count = length(MockExa.requests())

      for empty_args <- [
            %{"urls" => []},
            %{"urls" => [" "]},
            %{"urls" => " , "},
            %{"urls" => [], "url" => "   "}
          ] do
        assert {:error, err} =
                 SalixAgent.Tools.validate_tool_params("web.read_pages", empty_args, ctx)

        assert err =~ "invalid params:"
      end

      assert length(MockExa.requests()) == before_count
    end

    test "web.read_pages schema accepts url, urls array, comma-separated urls, and rejects missing or invalid params",
         %{ctx: ctx} do
      schema = SalixAgent.Tools.Schemas.schema("web.read_pages")

      assert :ok =
               SalixAgent.Tools.validate_tool_params(
                 "web.read_pages",
                 %{"url" => "https://example.com"},
                 ctx
               )

      assert :ok =
               SalixAgent.Tools.validate_tool_params(
                 "web.read_pages",
                 %{"urls" => ["https://example.com"]},
                 ctx
               )

      assert :ok =
               SalixAgent.Tools.validate_tool_params(
                 "web.read_pages",
                 %{"urls" => "https://a.example.com, https://b.example.com"},
                 ctx
               )

      assert :ok =
               SalixAgent.Tools.validate_tool_params(
                 "web.read_pages",
                 %{"url" => "https://a.example.com", "urls" => ["https://b.example.com"]},
                 ctx
               )

      for invalid <- [%{}, %{"url" => ""}, %{"url" => "   "}, %{"url" => nil}, %{"urls" => "   "}] do
        assert {:error, msg} =
                 SalixAgent.Tools.validate_tool_params("web.read_pages", invalid, ctx)

        assert msg =~ "must match at least one schema alternative"
      end

      for bad_items <- [
            %{"urls" => [123]},
            %{"urls" => [%{}]},
            %{"urls" => [123], "url" => "https://example.org"}
          ] do
        assert {:error, item_err} =
                 SalixAgent.Tools.validate_tool_params("web.read_pages", bad_items, ctx)

        assert item_err =~ "urls[0] must be string"
      end

      assert {:error, url_err} =
               SalixAgent.Tools.validate_tool_params("web.read_pages", %{"url" => 123}, ctx)

      assert url_err =~ "url must be string"

      assert {:error, urls_err} =
               SalixAgent.Tools.validate_tool_params("web.read_pages", %{"urls" => 123}, ctx)

      assert urls_err =~ "urls must be array or string"

      # Generic minItems validation remains strictly enforced for schemas that declare it.
      min_items_schema = %{
        "type" => "object",
        "properties" => %{
          "tags" => %{"type" => "array", "items" => %{"type" => "string"}, "minItems" => 1}
        },
        "required" => ["tags"]
      }

      assert {:error, min_err} =
               SalixAgent.Tools.validate_schema(%{"tags" => []}, min_items_schema)

      assert min_err =~ "tags must have at least 1 item"
      assert :ok = SalixAgent.Tools.validate_schema(%{"tags" => ["a"]}, min_items_schema)

      list_type_schema = %{
        "type" => "object",
        "properties" => %{"id" => %{"type" => ["string", "integer"]}},
        "required" => ["id"]
      }

      assert :ok = SalixAgent.Tools.validate_schema(%{"id" => "abc"}, list_type_schema)
      assert :ok = SalixAgent.Tools.validate_schema(%{"id" => 42}, list_type_schema)

      assert {:error, id_err} =
               SalixAgent.Tools.validate_schema(%{"id" => true}, list_type_schema)

      assert id_err =~ "id must be string or integer"

      # Nullable union types exempt explicit nil only; blank strings and missing keys are rejected.
      nullable_root = %{
        "type" => "object",
        "properties" => %{"x" => %{"type" => ["integer", "null"]}},
        "required" => ["x"]
      }

      nullable_one_of = %{
        "type" => "object",
        "properties" => %{"x" => %{"type" => ["integer", "null"]}},
        "oneOf" => [%{"required" => ["x"]}]
      }

      nullable_any_of = %{
        "type" => "object",
        "properties" => %{"x" => %{"type" => ["integer", "null"]}},
        "anyOf" => [%{"required" => ["x"]}]
      }

      for nullable_schema <- [nullable_root, nullable_one_of, nullable_any_of] do
        assert :ok = SalixAgent.Tools.validate_schema(%{"x" => nil}, nullable_schema)
        assert :ok = SalixAgent.Tools.validate_schema(%{"x" => 42}, nullable_schema)
        assert {:error, _} = SalixAgent.Tools.validate_schema(%{}, nullable_schema)
        assert {:error, _} = SalixAgent.Tools.validate_schema(%{"x" => ""}, nullable_schema)
        assert {:error, _} = SalixAgent.Tools.validate_schema(%{"x" => " "}, nullable_schema)
      end

      nullable_optional = %{
        "type" => "object",
        "properties" => %{"x" => %{"type" => ["integer", "null"]}}
      }

      assert :ok = SalixAgent.Tools.validate_schema(%{}, nullable_optional)
      assert :ok = SalixAgent.Tools.validate_schema(%{"x" => nil}, nullable_optional)
      assert {:error, _} = SalixAgent.Tools.validate_schema(%{"x" => ""}, nullable_optional)
      assert {:error, _} = SalixAgent.Tools.validate_schema(%{"x" => " "}, nullable_optional)

      # Preserve XOR conflict semantics for blank conflicting keys in schedule.create & loop.build.
      schedule_schema = SalixAgent.Tools.Schemas.schema("schedule.create")

      assert {:error, _} =
               SalixAgent.Tools.validate_schema(
                 %{"prompt" => "p", "interval_minutes" => 5, "cron" => " "},
                 schedule_schema
               )

      assert {:error, _} =
               SalixAgent.Tools.validate_schema(
                 %{"prompt" => "p", "cron" => "   "},
                 schedule_schema
               )

      {"loop.build", _desc, loop_build_schema, _fun, _timeout, _opts} =
        Enum.find(SalixAgent.Tools.Loops.defs(), &(elem(&1, 0) == "loop.build"))

      assert {:error, _} =
               SalixAgent.Tools.validate_schema(
                 %{"source" => "int x;", "source_path" => " "},
                 loop_build_schema
               )

      examples = SalixAgent.Tools.help_examples("web.read_pages", schema)

      assert %{"internal_llm" => %{"arguments" => %{"params" => params}}} = examples
      assert params == %{"urls" => ["https://example.com"]}
      assert :ok = SalixAgent.Tools.validate_tool_params("web.read_pages", params, ctx)
      assert Web.parse_urls(params) == ["https://example.com"]

      # Null-only type list produces nil example.
      null_only_schema = %{
        "type" => "object",
        "properties" => %{"x" => %{"type" => ["null"]}},
        "required" => ["x"]
      }

      assert %{"internal_llm" => %{"arguments" => %{"params" => %{"x" => nil}}}} =
               SalixAgent.Tools.help_examples("test.null_only", null_only_schema)

      # Combined oneOf + anyOf selects a valid candidate rather than concatenating conflicting branches.
      combined_schema = %{
        "type" => "object",
        "properties" => %{
          "a" => %{"type" => "string"},
          "b" => %{"type" => "string"}
        },
        "oneOf" => [%{"required" => ["a"]}, %{"required" => ["b"]}],
        "anyOf" => [%{"required" => ["b"]}]
      }

      assert %{"internal_llm" => %{"arguments" => %{"params" => combined_params}}} =
               SalixAgent.Tools.help_examples("test.combined", combined_schema)

      assert Map.keys(combined_params) == ["b"]
      assert :ok = SalixAgent.Tools.validate_schema(combined_params, combined_schema)
    end

    test "matches IDs and equivalent URLs before direct reads without changing result order", %{
      ctx: ctx,
      port: port
    } do
      allow_local_pages(true)
      first = "http://localhost:#{port}/partial/title?q=1#section"
      second = "http://localhost:#{port}/partial/down"
      alias_url = "HTTP://LOCALHOST:#{port}/partial/title?q=1"

      article = %{
        url: alias_url,
        title: "News",
        text: "Report",
        author: "Ada",
        publishedDate: "2026-12-01",
        highlights: ["important"]
      }

      MockExa.reply_with([%{url: first, id: second, text: "Second"}, article])

      response = Web.exa_contents(%{"urls" => [first, second]}, ctx) |> Jason.decode!()
      assert [news, %{"text" => "Second"}] = response["results"]
      assert news == Jason.decode!(Jason.encode!(article))
      assert {:ok, [%{"text" => "Report"}, %{"text" => "Second"}]} = Web.contents([first, second])
      assert direct_paths() == []
    end

    test "matches empty and slash root paths both ways without a GET", %{ctx: ctx, port: port} do
      allow_local_pages(true)

      for scheme <- ~w(http https), {request, reply} <- [{"", "/"}, {"/", ""}] do
        base = "#{scheme}://127.0.0.1:#{port}"
        urls = [base <> request, base <> "/about"]
        about = %{"url" => base <> "/about", "text" => "About"}

        home = %{
          "url" => base <> reply,
          "title" => "Home",
          "text" => "Report",
          "author" => "Ada",
          "publishedDate" => "2026-12-01",
          "highlights" => ["important"]
        }

        MockExa.reply_with([about, home])
        response = Web.exa_contents(%{"urls" => urls}, ctx) |> Jason.decode!()
        assert {:ok, pages} = Web.contents(urls)
        assert direct_paths() == []
        assert response["results"] == [home, about]
        assert pages == [Map.take(home, ~w(url title text)), about]
      end
    end

    test "keeps trailing slashes distinct away from the root", %{ctx: ctx, port: port} do
      allow_local_pages(true)
      base = "http://127.0.0.1:#{port}"

      for {path, other} <- [{"/news", "/news/"}, {"/news/", "/news"}] do
        url = base <> path
        MockExa.reply_with([%{url: base <> other, text: "Other page"}])
        expected = [%{"url" => url, "text" => "direct #{path}"}]
        assert {:ok, ^expected} = Web.contents(url)

        assert %{"results" => ^expected} =
                 Web.exa_contents(%{"url" => url}, ctx) |> Jason.decode!()
      end

      assert direct_paths() == ["/news", "/news", "/news/", "/news/"]
    end

    test "reserves exact matches before assigning equivalent URLs", %{port: port} do
      allow_local_pages(true)
      base = "http://127.0.0.1:#{port}/partial/down"
      first = base <> "#one"
      second = base <> "#two"
      MockExa.reply_with([%{url: base, text: "Other"}, %{url: first, text: "Exact"}])

      assert {:ok, [%{"text" => "Exact"}, %{"text" => "Other"}]} = Web.contents([first, second])
      assert direct_paths() == []
    end

    test "matches default ports and fragments without a direct read", %{ctx: ctx} do
      allow_local_pages(false)
      urls = ["https://localhost/a", "http://localhost/b"]

      MockExa.reply_with([
        %{url: "http://LOCALHOST:80/b", text: "B"},
        %{url: "https://LOCALHOST:443/a#ref", text: "A"}
      ])

      assert %{"results" => [%{"text" => "A"}, %{"text" => "B"}]} =
               Web.exa_contents(%{"urls" => urls}, ctx) |> Jason.decode!()

      assert direct_paths() == []
    end

    test "does not equate different query, path or port, or lose unmatched text to a title", %{
      ctx: ctx,
      port: port
    } do
      allow_local_pages(true)
      url = "http://127.0.0.1:#{port}/partial/title"

      for other <- [url <> "?a=1", url <> "/more", "http://127.0.0.1:1/partial/title"] do
        MockExa.reply_with([%{url: other, text: "Original report"}])

        assert %{"results" => [%{"url" => ^other, "text" => "Original report"}]} =
                 Web.exa_contents(%{"url" => url}, ctx) |> Jason.decode!()
      end

      assert direct_paths() == List.duplicate("/partial/title", 3)
    end

    test "merges complementary records before the output cap in both orders", %{
      ctx: ctx,
      port: port
    } do
      allow_local_pages(true)
      url = "http://127.0.0.1:#{port}/partial/down"

      meta = %{
        url: url,
        author: "Ada",
        publishedDate: "2026-12-01",
        highlights: ["important"],
        text: "  "
      }

      body = %{url: url, title: "Launch", text: "Report", author: "", highlights: []}

      for records <- [[meta, body], [body, meta]] do
        MockExa.reply_with(records)
        assert {:ok, [%{"title" => "Launch", "text" => "Report"}]} = Web.contents(url)

        assert %{
                 "results" => [
                   %{
                     "author" => "Ada",
                     "publishedDate" => "2026-12-01",
                     "highlights" => ["important"],
                     "title" => "Launch",
                     "text" => "Report"
                   }
                 ]
               } =
                 Web.exa_contents(%{"url" => url}, ctx) |> Jason.decode!()
      end

      assert direct_paths() == []
    end

    test "ignores malformed provider URLs and keeps valid siblings", %{ctx: ctx, port: port} do
      allow_local_pages(true)
      url = "http://127.0.0.1:#{port}/partial/down"

      malformed = [
        %{url: %{href: url}, text: "bad"},
        %{id: url, url: %{href: url}, text: "bad"},
        %{url: 1},
        %{url: nil}
      ]

      MockExa.reply_with(malformed ++ [%{url: url, text: "OK"}])
      assert {:ok, [%{"text" => "OK"}]} = Web.contents(url)

      assert %{"results" => [%{"text" => "OK"}]} =
               Web.exa_contents(%{"url" => url}, ctx) |> Jason.decode!()

      assert direct_paths() == []

      MockExa.reply_with(malformed)
      assert {:ok, []} = Web.contents(url)
      assert direct_paths() == ["/partial/down"]
    end

    test "keeps one JSON-LD entity and skips empty title candidates", %{port: port} do
      allow_local_pages(true)
      base = "http://127.0.0.1:#{port}/partial/"
      assert {:ok, [article, other]} = Web.contents([base <> "article", base <> "empty-meta"])
      assert article["title"] == "Launch"
      assert article["text"] == "Mission\nSuccess"
      assert other["title"] == "Visible"
      assert other["text"] == "Body"
    end

    test "uses the first populated player within four assignments, including microformat alone",
         %{port: port} do
      allow_local_pages(true)

      urls =
        for path <- ~w(player micro player-limit), do: "http://127.0.0.1:#{port}/partial/#{path}"

      assert {:ok, [clip, micro, limited]} = Web.contents(urls, max_urls: 3)
      assert clip["title"] == "Clip"
      assert clip["text"] == "Views: 42\nSummary"
      assert micro["title"] == "Only micro"
      assert micro["text"] == "Views: 91"
      assert limited["text"] == "Summary"
      refute Map.has_key?(limited, "title")
    end

    test "keeps Exa results if the caller cannot wait for a direct read", %{ctx: ctx, port: port} do
      allow_local_pages(true)
      SystemsClock.manual()
      on_exit(fn -> SystemsClock.reset() end)
      url = "http://127.0.0.1:#{port}/partial/delay"
      MockExa.reply_with([%{url: url, title: "Exa title"}])
      now = SystemsClock.monotonic_time(:millisecond)
      ctx = Map.put(ctx, :tool_deadline_ms, now + 700)

      assert %{"results" => [%{"title" => "Exa title"}]} =
               Web.exa_contents(%{"url" => url}, ctx) |> Jason.decode!()

      assert direct_paths() == []

      plug = fn conn ->
        SystemsClock.advance(7_700)
        Req.Test.json(conn, %{results: [%{url: url, title: "Exa title"}]})
      end

      assert {:ok, [late]} = Web.contents(url, deadline_ms: now + 12_000, plug: plug)
      assert late == %{"title" => "Exa title", "url" => url}
      deadline = SystemsClock.monotonic_time(:millisecond) + 13_000

      assert {:ok, [%{"text" => "finished"}]} =
               Web.contents(url, deadline_ms: deadline, plug: plug)

      assert direct_paths() == ~w(/partial/delay /partial/delay)
    end

    test "repairs only missing, blank and exact shell results in request order", %{
      ctx: ctx,
      port: port
    } do
      allow_local_pages(true)

      urls =
        for path <- ~w(missing ok blank shell down),
            do: "http://127.0.0.1:#{port}/partial/#{path}"

      response = Web.exa_contents(%{"urls" => urls}, ctx) |> Jason.decode!()

      assert response["requestId"] == "partial"
      assert response["costDollars"] == %{"total" => 0.01}
      assert response["count"] == 5
      assert Enum.map(response["results"], & &1["url"]) == urls

      assert [
               %{"text" => "direct missing"},
               %{"text" => "OK"},
               %{"text" => "direct blank", "highlights" => ["source"]},
               %{"text" => "direct shell"},
               %{"title" => "Original"}
             ] = response["results"]

      assert direct_paths() == ~w(/partial/missing /partial/blank /partial/shell /partial/down)

      assert {:ok, [item]} = Web.contents(hd(urls))
      assert item["text"] == "direct missing"

      assert {:ok, [short]} = Web.contents(Enum.at(urls, 1))
      assert short["text"] == "OK"
    end

    test "reads a repeated missing URL once and preserves both positions", %{ctx: ctx, port: port} do
      allow_local_pages(true)
      url = "http://127.0.0.1:#{port}/partial/missing"
      footer = "http://127.0.0.1:#{port}/partial/footer"
      response = Web.exa_contents(%{"urls" => [url, footer, url]}, ctx) |> Jason.decode!()

      assert Enum.map(response["results"], & &1["text"]) ==
               ["direct missing", "direct footer", "direct missing"]

      assert direct_paths() == ~w(/partial/missing /partial/footer)
    end

    test "reads player metadata after 256 KiB without returning scripts", %{ctx: ctx, port: port} do
      allow_local_pages(true)

      for path <- ["watch", "shorts"] do
        suffix = if path == "watch", do: "?exa-402", else: ""
        url = "http://127.0.0.1:#{port}/partial/#{path}#{suffix}"
        response = Web.exa_contents(%{"url" => url}, ctx) |> Jason.decode!()
        assert [%{"title" => "A short film", "text" => text}] = response["results"]
        assert text =~ "Director"
        assert text =~ "3240000"
        assert text =~ "2026-02-01"

        assert text =~
                 "Quoted \"; }\" line " <>
                   String.duplicate("景", 4500) <> " https://studio.example/?v=1&lang=zh"

        assert String.valid?(text)
        assert String.length(text) == 32_000
        refute text =~ "hidden"
      end
    end

    test "combines JSON-LD, Open Graph, description and visible text", %{port: port} do
      allow_local_pages(true)
      assert {:ok, [item]} = Web.contents("http://127.0.0.1:#{port}/partial/metadata")
      assert item["title"] == "OG & title"

      for part <- [
            "Reporter",
            "2026-03-04",
            "First paragraph",
            "Abstract",
            "OG summary",
            "Other & details",
            "Static & text"
          ] do
        assert item["text"] =~ part
      end

      refute item["text"] =~ "hidden"
      refute item["text"] =~ "malformed"
    end

    test "caps only HTML at 2 MiB and rejects binary responses", %{ctx: ctx, port: port} do
      allow_local_pages(true)
      base = "http://127.0.0.1:#{port}/partial/"
      urls = [base <> "binary", base <> "over"]
      response = Web.exa_contents(%{"urls" => urls}, ctx) |> Jason.decode!()
      assert [%{"url" => url, "text" => "visible"}] = response["results"]
      assert url == base <> "over"

      assert {:error, :unsupported_content} =
               SalixAgent.Tools.HttpRequest.public_get(base <> "binary",
                 body_limit: &SalixAgent.Tools.WebPage.body_limit/1
               )

      assert {:ok, %{body: prefix, truncated: true}} =
               SalixAgent.Tools.HttpRequest.public_get(url, max_bytes: 3 * 1024 * 1024)

      assert byte_size(prefix) == 256 * 1024
    end

    test "WebPage allows +xml and +json structured text types at 128 KiB while rejecting binary, compressed, and invalid UTF-8" do
      for type <- [
            "application/atom+xml; charset=utf-8",
            "application/rss+xml",
            "application/ld+json"
          ] do
        assert SalixAgent.Tools.WebPage.body_limit([{"content-type", type}]) == 128 * 1024
      end

      assert SalixAgent.Tools.WebPage.body_limit([{"content-type", "application/xhtml+xml"}]) ==
               2 * 1024 * 1024

      assert SalixAgent.Tools.WebPage.body_limit([
               {"content-type", "application/atom+xml"},
               {"content-encoding", "gzip"}
             ]) == 0

      assert SalixAgent.Tools.WebPage.body_limit([{"content-type", "application/octet-stream"}]) ==
               0

      assert {:ok, %{"text" => text}} =
               SalixAgent.Tools.WebPage.extract(
                 %{
                   body: "<feed><title>AcmeApp Feed</title></feed>",
                   headers: [{"content-type", "application/atom+xml"}],
                   truncated: false
                 },
                 500,
                 2_000
               )

      assert text =~ "AcmeApp Feed"

      assert {:ok, nil} =
               SalixAgent.Tools.WebPage.extract(
                 %{
                   body: <<0xFF, 0xFE, 0x00>>,
                   headers: [{"content-type", "application/ld+json"}],
                   truncated: false
                 },
                 500,
                 2_000
               )
    end

    test "does not GET private, localhost, credentialed or non-HTTP URLs missing from Exa", %{
      ctx: ctx,
      port: port
    } do
      allow_local_pages(false)

      urls = [
        "http://127.0.0.1:#{port}/partial/local",
        "http://localhost:#{port}/partial/local",
        "http://[::1]:#{port}/partial/local",
        "http://169.254.169.254/partial/local",
        "https://user:pass@example.org/partial/secret",
        "file:///partial/file"
      ]

      assert %{"count" => 0} = Web.exa_contents(%{"urls" => urls}, ctx) |> Jason.decode!()
      assert direct_paths() == []
    end

    test "shares a single direct GET budget across Exa omissions", %{ctx: ctx, port: port} do
      allow_local_pages(true)
      SystemsClock.manual()
      on_exit(fn -> SystemsClock.reset() end)

      urls =
        for path <- ~w(slow first budget last ok), do: "http://127.0.0.1:#{port}/partial/#{path}"

      response = Web.exa_contents(%{"urls" => urls}, ctx) |> Jason.decode!()
      assert [%{"text" => "direct first"}, %{"text" => "OK"}] = response["results"]
      assert direct_paths() == ~w(/partial/slow /partial/first /partial/budget)
    end

    test "falls back to SSRF-safe direct GET on Exa 402 for both contents/2 and web.read_pages, respecting max_characters",
         %{ctx: ctx, port: port} do
      prev_allow = SystemsRuntime.get_env(:salix_agent, :http_request_allow_private_hosts)
      SystemsRuntime.put_env(:salix_agent, :http_request_allow_private_hosts, true)

      on_exit(fn ->
        restore_env(:http_request_allow_private_hosts, prev_allow)
      end)

      html_url = "http://127.0.0.1:#{port}/exa-402-html"
      long_url = "http://127.0.0.1:#{port}/exa-402-long"

      assert {:ok, [item]} = Web.contents([html_url], max_characters: 500)
      assert item["url"] == html_url
      assert item["title"] == "Release & Status"
      assert item["text"] =~ "Service Healthy"
      assert item["text"] =~ "All <core> endpoints are up."
      refute item["text"] =~ "skip-me"
      refute item["text"] =~ "hidden comment"

      assert {:ok, [long_item]} = Web.contents([long_url], max_characters: 200)
      assert String.length(long_item["text"]) <= 200

      decoded = Web.exa_contents(%{"urls" => [html_url]}, ctx) |> Jason.decode!()
      assert decoded["count"] == 1
      assert [r] = decoded["results"]
      assert r["url"] == html_url
      assert r["title"] == "Release & Status"
      assert r["text"] =~ "Service Healthy"
    end

    test "contents/2 and web.read_pages forward max_characters up to 32,000, preserve 27,507-char sentinel, and cap overflow at 32,000",
         %{ctx: ctx} do
      url = "https://apps.apple.com/cn/app/nimbus/id999001"

      long_text =
        String.duplicate("A", 27_507) <> " SENTINEL_27507_FACT " <> String.duplicate("B", 7_000)

      MockExa.reply_with([%{"url" => url, "title" => "Nimbus", "text" => long_text}])

      assert {:ok, [item]} = Web.contents([url], max_characters: 32_000)
      assert MockExa.last_request().body["text"]["maxCharacters"] == 32_000
      assert item["text"] =~ "SENTINEL_27507_FACT"
      assert String.length(item["text"]) == 32_000

      assert {:ok, [capped]} = Web.contents([url], max_characters: 50_000)
      assert MockExa.last_request().body["text"]["maxCharacters"] == 32_000
      assert String.length(capped["text"]) == 32_000

      out = Web.exa_contents(%{"urls" => [url]}, ctx)
      assert MockExa.last_request().body["text"]["maxCharacters"] == 32_000
      assert %{"count" => 1, "results" => [r]} = Jason.decode!(out)
      assert r["text"] =~ "SENTINEL_27507_FACT"
      assert String.length(r["text"]) == 32_000
    end

    test "format_contents preserves lossless 32k CJK single page, keeps double-encoded JSON <= 105 KB on multi-page CJK and 32k backslash escape bursts, and stays valid for ProactiveHandoffGuard",
         %{ctx: ctx} do
      primary_url = "https://docs.example.com/primary-long"
      aux1_url = "https://docs.example.com/aux-1"
      aux2_url = "https://docs.example.com/aux-2"

      cjk_primary =
        String.duplicate("字", 27_507) <> "深读哨兵事实" <> String.duplicate("文", 4_487)

      assert String.length(cjk_primary) == 32_000

      # 1. Single 32k CJK page (~96 KB) is 100% lossless and under 105 KB double-encoded.
      MockExa.reply_with([%{"url" => primary_url, "title" => "主文档", "text" => cjk_primary}])
      single_out = Web.exa_contents(%{"urls" => [primary_url]}, ctx)
      assert byte_size(Jason.encode!(single_out)) <= 105_000

      assert %{"results" => [%{"url" => ^primary_url, "text" => ^cjk_primary}]} =
               Jason.decode!(single_out)

      # 2. 3 x 32k CJK pages (~288 KB raw): shrinks auxiliary pages first while keeping primary 32k intact.
      cjk_aux = String.duplicate("辅", 32_000)

      MockExa.reply_with([
        %{"url" => primary_url, "title" => "主文档", "text" => cjk_primary},
        %{"url" => aux1_url, "title" => "佐证1", "text" => cjk_aux},
        %{"url" => aux2_url, "title" => "佐证2", "text" => cjk_aux}
      ])

      multi_out = Web.exa_contents(%{"urls" => [primary_url, aux1_url, aux2_url]}, ctx)
      assert byte_size(Jason.encode!(multi_out)) <= 105_000

      assert byte_size(Jason.encode!(multi_out)) <
               SalixAgent.ToolResultProjection.model_envelope_max_bytes()

      assert %{"count" => 3, "results" => [p_res, a1_res, a2_res]} = Jason.decode!(multi_out)
      assert p_res["url"] == primary_url
      assert p_res["text"] == cjk_primary
      assert p_res["text"] =~ "深读哨兵事实"
      assert String.valid?(a1_res["text"] || "")
      assert String.valid?(a2_res["text"] || "")
      assert String.length(a1_res["text"] || "") < 32_000

      # Verify ProactiveHandoffGuard extracts the primary URL from the budgeted JSON payload.
      base_session =
        SalixAgent.InternalSession.export(SalixAgent.InternalSession.new("agent", "ses-pr4"))

      session =
        SalixAgent.InternalSession.open(%{
          base_session
          | last_ack_message_id: 0,
            compacted_through: 0,
            messages: [
              %{
                id: 1,
                role: "assistant",
                tool_calls: [
                  %{id: "tc-read-1", name: "web.read_pages", args: %{"urls" => [primary_url]}}
                ]
              },
              %{id: 2, role: "tool", tool_call_id: "tc-read-1", content: multi_out}
            ]
        })

      assert primary_url in SalixAgent.ProactiveHandoffGuard.activation_read_page_urls(session)

      # 3. Single 32k backslash page (128 KB after double JSON escaping) shrinks primary safely <= 105 KB.
      bs_url = "https://docs.example.com/backslashes"

      MockExa.reply_with([
        %{"url" => bs_url, "title" => "Escapes", "text" => String.duplicate("\\", 32_000)}
      ])

      bs_out = Web.exa_contents(%{"urls" => [bs_url]}, ctx)
      assert byte_size(Jason.encode!(bs_out)) <= 105_000

      assert %{"count" => 1, "results" => [%{"url" => ^bs_url, "text" => bs_text}]} =
               Jason.decode!(bs_out)

      assert String.valid?(bs_text)
      assert String.length(bs_text) > 20_000
      assert String.length(bs_text) < 32_000

      # 4. Adversarial metadata (105k title, 121k highlights, empty results + 120k requestId,
      #    and aux pages loaded with highlights) stay <= 105 KB and keep primary text for Guard.
      adv_url = "https://docs.example.com/adv-meta"
      body_fact = "Primary body survives adversarial metadata"

      MockExa.reply_with([
        %{
          "url" => adv_url,
          "title" => String.duplicate("T", 105_000),
          "text" => body_fact
        }
      ])

      adv_title_out = Web.exa_contents(%{"urls" => [adv_url]}, ctx)
      assert byte_size(Jason.encode!(adv_title_out)) <= 105_000

      assert %{"results" => [%{"url" => ^adv_url, "title" => t_cap, "text" => ^body_fact}]} =
               Jason.decode!(adv_title_out)

      assert String.length(t_cap) == 256

      MockExa.reply_with([
        %{
          "url" => adv_url,
          "title" => "Highlights Attack",
          "highlights" => [String.duplicate("H", 121_000)],
          "text" => body_fact
        }
      ])

      adv_hl_out = Web.exa_contents(%{"urls" => [adv_url]}, ctx)
      assert byte_size(Jason.encode!(adv_hl_out)) <= 105_000

      assert %{"results" => [%{"url" => ^adv_url, "text" => ^body_fact, "highlights" => [h_cap]}]} =
               Jason.decode!(adv_hl_out)

      assert String.length(h_cap) == 512

      for out_json <- [adv_title_out, adv_hl_out] do
        adv_session =
          SalixAgent.InternalSession.open(%{
            base_session
            | last_ack_message_id: 0,
              compacted_through: 0,
              messages: [
                %{
                  id: 1,
                  role: "assistant",
                  tool_calls: [
                    %{id: "tc-adv", name: "web.read_pages", args: %{"urls" => [adv_url]}}
                  ]
                },
                %{id: 2, role: "tool", tool_call_id: "tc-adv", content: out_json}
              ]
          })

        assert adv_url in SalixAgent.ProactiveHandoffGuard.activation_read_page_urls(adv_session)
      end

      # Empty results + 120k requestId + oversized costDollars still <= 105 KB.
      huge_req_plug = fn conn, _opts ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(
          200,
          Jason.encode!(%{
            "requestId" => String.duplicate("R", 120_000),
            "costDollars" => %{"blob" => String.duplicate("C", 120_000)},
            "results" => []
          })
        )
      end

      adv_port =
        Enum.find_value(1..10, fn _ ->
          p = 43_000 + :erlang.phash2(SystemsRuntime.Proc.make_ref(), 16_000)

          case start_supervised(
                 {Bandit,
                  plug: huge_req_plug, port: p, thousand_island_options: [num_acceptors: 2]},
                 id: {:adv_bandit, p}
               ) do
            {:ok, _} -> p
            {:error, _} -> nil
          end
        end)

      prev_url = SystemsRuntime.get_env(:salix_agent, :exa_base_url)
      SystemsRuntime.put_env(:salix_agent, :exa_base_url, "http://127.0.0.1:#{adv_port}")
      on_exit(fn -> restore_env(:exa_base_url, prev_url) end)

      empty_out = Web.exa_contents(%{"urls" => [adv_url]}, ctx)
      assert byte_size(Jason.encode!(empty_out)) <= 105_000
      assert %{"count" => 0, "results" => []} = Jason.decode!(empty_out)

      # 5. Combining-mark 1-grapheme title (A + 52k U+0301 = 104 KB) + 32k CJK body:
      #    drops title so full 32k CJK body survives <= 105 KB and Guard still recognizes primary URL.
      restore_env(:exa_base_url, prev_url)
      combining_title = "A" <> String.duplicate(<<0xCC, 0x81>>, 52_000)

      MockExa.reply_with([
        %{"url" => adv_url, "title" => combining_title, "text" => cjk_primary}
      ])

      comb_out = Web.exa_contents(%{"urls" => [adv_url]}, ctx)
      assert byte_size(Jason.encode!(comb_out)) <= 105_000
      assert %{"count" => 1, "results" => [comb_res]} = Jason.decode!(comb_out)
      assert comb_res["url"] == adv_url
      assert comb_res["text"] == cjk_primary
      refute Map.has_key?(comb_res, "title")

      comb_session =
        SalixAgent.InternalSession.open(%{
          base_session
          | last_ack_message_id: 0,
            compacted_through: 0,
            messages: [
              %{
                id: 1,
                role: "assistant",
                tool_calls: [
                  %{id: "tc-comb", name: "web.read_pages", args: %{"urls" => [adv_url]}}
                ]
              },
              %{id: 2, role: "tool", tool_call_id: "tc-comb", content: comb_out}
            ]
        })

      assert adv_url in SalixAgent.ProactiveHandoffGuard.activation_read_page_urls(comb_session)

      # 6. Non-list results payload (e.g. single map bypassing complete_results) raises unexpected payload.
      bad_results_plug = fn conn, _opts ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(
          200,
          Jason.encode!(%{"results" => %{"url" => adv_url, "text" => "bypass"}})
        )
      end

      bad_port =
        Enum.find_value(1..10, fn _ ->
          p = 44_000 + :erlang.phash2(SystemsRuntime.Proc.make_ref(), 15_000)

          case start_supervised(
                 {Bandit,
                  plug: bad_results_plug, port: p, thousand_island_options: [num_acceptors: 2]},
                 id: {:bad_res_bandit, p}
               ) do
            {:ok, _} -> p
            {:error, _} -> nil
          end
        end)

      SystemsRuntime.put_env(:salix_agent, :exa_base_url, "http://127.0.0.1:#{bad_port}")

      assert_raise RuntimeError, ~r/unexpected payload/, fn ->
        Web.exa_contents(%{"urls" => [adv_url]}, ctx)
      end
    end

    test "does not fall back on Exa 429 or 500", %{ctx: ctx, port: port} do
      prev_allow = SystemsRuntime.get_env(:salix_agent, :http_request_allow_private_hosts)
      SystemsRuntime.put_env(:salix_agent, :http_request_allow_private_hosts, true)

      on_exit(fn ->
        restore_env(:http_request_allow_private_hosts, prev_allow)
      end)

      url_429 = "http://127.0.0.1:#{port}/exa-429-html"
      url_500 = "http://127.0.0.1:#{port}/exa-500-html"

      assert {:error, {:http, 429}} = Web.contents([url_429])
      assert {:error, {:http, 500}} = Web.contents([url_500])

      read_once_ctx = Map.put(ctx, :triage_read_once, true)

      assert_raise RuntimeError, ~r/http 429/, fn ->
        Web.exa_contents(%{"urls" => [url_429]}, read_once_ctx)
      end

      assert_raise RuntimeError, ~r/http 500/, fn ->
        Web.exa_contents(%{"urls" => [url_500]}, read_once_ctx)
      end

      refute Enum.any?(MockExa.requests(), &Map.has_key?(&1, :direct_get))
    end

    test "rejects private or invalid URLs during Exa 402 fallback (SSRF protection)", %{
      ctx: ctx,
      port: port
    } do
      prev_allow = SystemsRuntime.get_env(:salix_agent, :http_request_allow_private_hosts)
      SystemsRuntime.put_env(:salix_agent, :http_request_allow_private_hosts, false)

      on_exit(fn ->
        restore_env(:http_request_allow_private_hosts, prev_allow)
      end)

      private_url = "http://127.0.0.1:#{port}/exa-402-html"

      assert {:error, :invalid} = Web.contents([private_url, "file:///etc/passwd"])

      assert_raise RuntimeError, ~r/http 402/, fn ->
        Web.exa_contents(%{"urls" => [private_url, "http://169.254.169.254/exa-402"]}, ctx)
      end

      assert {:error, {:blocked_address, _, _}} =
               SalixAgent.Tools.HttpRequest.public_get(private_url)

      assert {:error, :invalid_url} =
               SalixAgent.Tools.HttpRequest.public_get("file:///etc/passwd")

      refute Enum.any?(MockExa.requests(), &Map.has_key?(&1, :direct_get))
    end

    test "preserves original 402 error when direct fallback fails", %{ctx: ctx, port: port} do
      prev_allow = SystemsRuntime.get_env(:salix_agent, :http_request_allow_private_hosts)
      SystemsRuntime.put_env(:salix_agent, :http_request_allow_private_hosts, true)

      on_exit(fn ->
        restore_env(:http_request_allow_private_hosts, prev_allow)
      end)

      down_url = "http://127.0.0.1:#{port}/exa-402-down"

      assert {:error, {:http, 402}} = Web.contents([down_url])
      assert Enum.count(MockExa.requests(), &(&1 == %{direct_get: "/exa-402-down"})) == 1

      assert_raise RuntimeError, ~r/http 402/, fn ->
        Web.exa_contents(%{"urls" => [down_url]}, ctx)
      end

      assert Enum.count(MockExa.requests(), &(&1 == %{direct_get: "/exa-402-down"})) == 2
    end

    test "drops unclosed script/style/comment blocks, single-pass decodes entities, trims truncated UTF-8 tail, skips gzip/invalid UTF-8, sniffs uppercase HTML, preserves mixed order, and honors total clock budget",
         %{ctx: ctx, port: port} do
      prev_allow = SystemsRuntime.get_env(:salix_agent, :http_request_allow_private_hosts)
      SystemsRuntime.put_env(:salix_agent, :http_request_allow_private_hosts, true)

      on_exit(fn ->
        restore_env(:http_request_allow_private_hosts, prev_allow)
      end)

      # 1. Unclosed <script> only (including fake <title> inside script) -> skipped, preserves 402;
      #    mismatched </style> inside <script> does not prematurely close script stripping.
      unclosed_only = "http://127.0.0.1:#{port}/exa-402-unclosed-only"
      unclosed_fake_title = "http://127.0.0.1:#{port}/exa-402-unclosed-fake-title"
      mismatched_close = "http://127.0.0.1:#{port}/exa-402-mismatched-close"
      assert {:error, {:http, 402}} = Web.contents([unclosed_only])
      assert {:error, {:http, 402}} = Web.contents([unclosed_fake_title])
      assert {:ok, [mismatched_item]} = Web.contents([mismatched_close])
      assert mismatched_item["text"] == "Real body"
      refute mismatched_item["text"] =~ "LEAK"

      # 2. Visible text + unclosed <script> + single-pass entity decoding (&amp;lt; -> &lt;).
      unclosed_tail = "http://127.0.0.1:#{port}/exa-402-unclosed-tail"
      assert {:ok, [tail_item]} = Web.contents([unclosed_tail])
      assert tail_item["title"] == "Safe &lt;Title&gt;"
      assert tail_item["text"] =~ "Visible &lt;ok&gt;"
      refute tail_item["text"] =~ "secret_js_leak"

      # 3. Truncated mid-UTF-8 codepoint at 131_072 bytes keeps valid prefix;
      #    mid-body or truncated-tail invalid UTF-8 (<<0xFF, ?a>>) is skipped.
      utf8_trunc = "http://127.0.0.1:#{port}/exa-402-utf8-trunc"
      bad_utf8 = "http://127.0.0.1:#{port}/exa-402-bad-utf8-mid"
      bad_utf8_trunc = "http://127.0.0.1:#{port}/exa-402-bad-utf8-trunc"
      assert {:ok, [trunc_item]} = Web.contents([utf8_trunc, bad_utf8], max_characters: 200)
      assert trunc_item["url"] == utf8_trunc
      assert String.starts_with?(trunc_item["text"], "prefix aaaaa")
      assert {:error, {:http, 402}} = Web.contents([bad_utf8_trunc])

      # 4. Non-identity content-encoding (gzip) is skipped; uppercase <HTML> without Content-Type is parsed as HTML.
      gzip_url = "http://127.0.0.1:#{port}/exa-402-gzip"
      upper_url = "http://127.0.0.1:#{port}/exa-402-upper-html"
      assert {:error, {:http, 402}} = Web.contents([gzip_url])
      assert {:ok, [upper_item]} = Web.contents([upper_url])
      assert upper_item["title"] == "Upper Title"
      assert upper_item["text"] =~ "Upper Body"
      refute upper_item["text"] =~ "<BODY>"

      # 5. Mixed success + failure preserves input order.
      html_url = "http://127.0.0.1:#{port}/exa-402-html"
      down_url = "http://127.0.0.1:#{port}/exa-402-down"

      decoded =
        Web.exa_contents(%{"urls" => [html_url, down_url, upper_url]}, ctx) |> Jason.decode!()

      assert Enum.map(decoded["results"], & &1["url"]) == [html_url, upper_url]

      # 6. Total SystemsClock budget rejects timed-out pages, stops before subsequent URLs,
      #    keeps only on-time pages, and preserves 402 when a single page exceeds per-URL timeout.
      SystemsClock.manual()
      on_exit(fn -> SystemsClock.reset() end)

      b1 = "http://127.0.0.1:#{port}/exa-402-budget-1"
      b2 = "http://127.0.0.1:#{port}/exa-402-budget-2"
      b3 = "http://127.0.0.1:#{port}/exa-402-budget-3"
      slow = "http://127.0.0.1:#{port}/exa-402-budget-slow"

      assert {:error, :timeout} =
               SalixAgent.Tools.HttpRequest.public_get(b3,
                 deadline_ms: SystemsClock.monotonic_time(:millisecond)
               )

      assert {:ok, [b1_item]} = Web.contents([b1, b2, b3], max_urls: 3)
      assert b1_item["url"] == b1
      assert b1_item["text"] == "first page ok"
      refute Enum.any?(MockExa.requests(), &(&1 == %{direct_get: "/exa-402-budget-3"}))

      assert {:error, {:http, 402}} = Web.contents([slow], max_urls: 1)
    end
  end

  describe "script_run_file (real spinfoam child)" do
    @describetag :spinfoam
    @describetag skip:
                   if(SpinfoamFixture.available?(),
                     do: false,
                     else: "spinfoam binary unavailable"
                   )

    test "script.run_file preserves a successful nested source-send execution fact", %{ctx: ctx} do
      previous_provider = SystemsRuntime.get_env(:salix_agent, :im_provider_mod)
      SystemsRuntime.put_env(:salix_agent, :im_provider_mod, SuccessfulInternalSendIMProvider)
      SuccessfulInternalSendIMProvider.set_owner(SystemsRuntime.Proc.self())

      on_exit(fn ->
        if previous_provider,
          do: SystemsRuntime.put_env(:salix_agent, :im_provider_mod, previous_provider),
          else: SystemsRuntime.delete_env(:salix_agent, :im_provider_mod)
      end)

      ctx =
        ctx
        |> Map.merge(%{
          group_id: "group-source",
          session_id: "session-source",
          source_message_id: "source-2",
          source_message_ids: ["source-1", "source-2"],
          tool_call_id: "outer-run-file",
          visible_reply_phase: :clean,
          visible_reply_guard: :clean
        })
        |> then(&Map.put(&1, :tool_disclosure, ToolDisclosure.materialize("worker", :script, &1)))

      assert {:tool_observations, content, events, observations} =
               Web.script_run_file(%{"path" => "/scripts/nested-send.c"}, ctx)

      assert Jason.decode!(content) == true
      assert [%{tool_name: "im_api.internal.send_message", status: "completed"}] = observations

      assert_received {:nested_file_send, _,
                       %{"params" => %{"conversation_id" => "conversation-source"}}}

      assert [egress] = Enum.filter(events, &(&1["kind"] == "visible_reply_egress"))
      assert egress["method"] == "im_api.internal.send_message"
      assert get_in(egress, ["event", "agent_group_id"]) == "group-source"
      assert get_in(egress, ["event", "conversation_id"]) == "conversation-source"
      assert get_in(egress, ["event", "source_message_ids"]) == ["source-1", "source-2"]
      assert get_in(egress, ["event", "outer_tool_call_id"]) == "outer-run-file"
    end
  end

  defp write_event(agent, path, body) do
    {:ok, ev} = AgentWorkspace.prepare_write(agent, path, body)
    ev
  end

  defp commit_workspace!(agent, operation_id, events) do
    assert {:ok, _} = AgentWorkspace.seed_operation(agent, operation_id, %{}, events)
  end

  defp allow_local_pages(allow) do
    prev = SystemsRuntime.get_env(:salix_agent, :http_request_allow_private_hosts)
    SystemsRuntime.put_env(:salix_agent, :http_request_allow_private_hosts, allow)
    on_exit(fn -> restore_env(:http_request_allow_private_hosts, prev) end)
  end

  defp direct_paths do
    for %{direct_get: path} <- Enum.reverse(MockExa.requests()), do: path
  end

  defp restore_env(key, nil), do: SystemsRuntime.delete_env(:salix_agent, key)
  defp restore_env(key, value), do: SystemsRuntime.put_env(:salix_agent, key, value)
end
