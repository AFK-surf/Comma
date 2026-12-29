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
    @moduledoc "Mock Exa /contents endpoint; records requests for assertions."
    @behaviour Plug
    import Plug.Conn

    def start_link(_), do: Agent.start_link(fn -> [] end, name: __MODULE__)
    def child_spec(_), do: %{id: __MODULE__, start: {__MODULE__, :start_link, [[]]}}
    def requests, do: Agent.get(__MODULE__, & &1)
    def last_request, do: __MODULE__ |> Agent.get(& &1) |> List.first()

    @impl true
    def init(opts), do: opts

    @impl true
    def call(%{method: "POST", request_path: "/contents"} = conn, _opts) do
      {:ok, raw, conn} = read_body(conn)
      req = Jason.decode!(raw)
      api_key = conn |> get_req_header("x-api-key") |> List.first()
      Agent.update(__MODULE__, &[%{body: req, api_key: api_key} | &1])

      urls = req["urls"] || []

      cond do
        Enum.any?(urls, &String.contains?(&1, "exa-402")) ->
          send_resp(conn, 402, "credits exhausted")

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

  describe "web.read_pages (Bandit mock)" do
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
      assert body["text"] == %{"maxCharacters" => 10_000}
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

      assert_raise RuntimeError, ~r/http 429/, fn ->
        Web.exa_contents(%{"urls" => [url_429]}, ctx)
      end

      assert_raise RuntimeError, ~r/http 500/, fn ->
        Web.exa_contents(%{"urls" => [url_500]}, ctx)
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

  defp restore_env(key, nil), do: SystemsRuntime.delete_env(:salix_agent, key)
  defp restore_env(key, value), do: SystemsRuntime.put_env(:salix_agent, key, value)
end
