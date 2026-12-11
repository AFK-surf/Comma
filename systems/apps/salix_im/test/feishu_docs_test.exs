defmodule SalixIM.FeishuDocsTest do
  @moduledoc """
  Feishu cloud documents through the Group's Feishu connect: what the bot
  sends to Feishu and which agents may call the
  operations. A local Plug stands in for the Feishu Open Platform.
  """

  use SystemsClock.Case, async: false

  alias SalixIM.Provider.Feishu
  alias SalixIM.TestSupport.BanditServer
  alias SalixStore.Keys

  @connect_id "cnx_feishu_docs"

  defmodule FakeFeishu do
    @moduledoc false
    use Agent
    import Plug.Conn

    def start_link(_ \\ []),
      do: Agent.start_link(fn -> %{routes: %{}, requests: []} end, name: __MODULE__)

    def route(method, path, status \\ 200, body),
      do: Agent.update(__MODULE__, &put_in(&1, [:routes, {method, path}], {status, body}))

    def requests, do: Agent.get(__MODULE__, &Enum.reverse(&1.requests))

    def init(opts), do: opts

    def call(conn, _opts) do
      conn = fetch_query_params(conn)
      auth = conn |> get_req_header("authorization") |> List.first()
      {:ok, raw, conn} = read_body(conn, length: 30_000_000)

      body =
        case Jason.decode(raw) do
          {:ok, decoded} -> decoded
          _ -> raw
        end

      Agent.update(__MODULE__, fn state ->
        request = %{
          method: conn.method,
          path: conn.request_path,
          query: conn.query_params,
          body: body,
          authorization: conn |> get_req_header("authorization") |> List.first()
        }

        %{state | requests: [request | state.requests]}
      end)

      {status, response} =
        case Agent.get(__MODULE__, &Map.get(&1.routes, {conn.method, conn.request_path})) do
          # An answer that depends on the query, such as a page cursor.
          {status, answer} when is_function(answer, 1) ->
            {status, answer.(Map.put(conn.query_params, "__authorization", auth))}

          nil ->
            {404, %{"code" => 1_770_002, "msg" => "not found"}}

          route ->
            route
        end

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(status, Jason.encode!(response))
    end
  end

  defmodule FakeAppStore do
    @moduledoc false
    def get_feishu_tenant_app(_tenant_id),
      do: {:ok, %{"app_id" => "cli_docs", "app_secret" => "s"}}
  end

  defmodule FakeWorkspace do
    @moduledoc false
    use Agent

    def start_link(_ \\ []), do: Agent.start_link(fn -> %{} end, name: __MODULE__)
    def put(path, body), do: Agent.update(__MODULE__, &Map.put(&1, path, body))
    def get(path), do: Agent.get(__MODULE__, &Map.get(&1, path))

    def write(_agent_id, path, body) do
      put(path, body)
      {:ok, %{path: path, size: byte_size(body)}}
    end

    def read_stream(_agent_id, path) do
      case get(path) do
        nil -> {:error, :not_found}
        body -> {:ok, [body], byte_size(body), Path.basename(path)}
      end
    end

    def read_upload(_agent_id, _path, _title), do: {:error, "unused"}
    def list(_agent_id, _path), do: {:error, :not_found}
    def put_ref(_agent_id, _path, _ref), do: {:error, "unused"}
    def file_ref(_agent_id, _path), do: {:error, "unused"}
    def read_ref_stream(_agent_id, _ref, _filename), do: {:error, "unused"}
  end

  defmodule FakeAccounts do
    @moduledoc "Two Feishu people who signed in for the Group; a token names its account."
    @behaviour SalixIM.Ports.FeishuUserAccounts

    @impl true
    def list(_group_id, _acting) do
      {:ok,
       [
         %{"alias" => "feishu-ray", "open_id" => "ou_ray", "name" => "Ray", "status" => "active"},
         %{"alias" => "feishu-ann", "open_id" => "ou_ann", "name" => "Ann", "status" => "active"},
         %{"alias" => "feishu-bo", "open_id" => "ou_bo", "name" => "Bo", "status" => "expired"}
       ]}
    end

    @impl true
    def access_token(_agent_id, alias_name, _acting), do: {:ok, "u-" <> alias_name}
  end

  setup do
    previous =
      for {app, key} <- [
            {:salix_store, :s3_backend},
            {:salix_im, :feishu_api_base_url},
            {:salix_im, :agent_workspace_mod},
            {:salix_im, :provider_app_store_mod},
            {:salix_agent, :group_context_mod}
          ],
          do: {app, key, SystemsRuntime.get_env(app, key)}

    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)

    if SystemsRuntime.Proc.whereis(SalixStore.S3.Fake),
      do: SalixStore.S3.Fake.reset(),
      else: start_supervised!(SalixStore.S3.Fake)

    SalixAgent.TestSupport.configure_control_fixtures!()

    start_supervised!(FakeFeishu)
    start_supervised!(FakeWorkspace)
    SalixIM.Provider.Feishu.API.reset_token_cache()
    base_url = BanditServer.serve_shared_plug!(FakeFeishu)
    SystemsRuntime.put_env(:salix_im, :feishu_api_base_url, base_url <> "/open-apis")
    SystemsRuntime.put_env(:salix_im, :agent_workspace_mod, FakeWorkspace)
    SystemsRuntime.put_env(:salix_im, :provider_app_store_mod, FakeAppStore)

    on_exit(fn ->
      for {app, key, value} <- previous do
        if is_nil(value),
          do: SystemsRuntime.delete_env(app, key),
          else: SystemsRuntime.put_env(app, key, value)
      end
    end)

    tenant = SalixAgent.TestSupport.new_tenant_id()
    group_id = SalixStore.Ids.new_group_id(tenant)
    router_id = SalixStore.Ids.new_agent_id(group_id)
    worker_id = SalixStore.Ids.new_agent_id(group_id)

    SalixAgent.TestSupport.create_control_agent!(router_id, %{
      "tenant_id" => tenant,
      "group_id" => group_id,
      "name" => "Router",
      "role" => "router"
    })

    SalixAgent.TestSupport.create_control_agent!(worker_id, %{
      "tenant_id" => tenant,
      "group_id" => group_id,
      "name" => "Worker",
      "role" => "worker"
    })

    {:ok, _group} =
      SalixStore.CasRecord.update(
        Keys.ctl_group(group_id),
        &Map.put(&1, "router_agent_id", router_id)
      )

    connect = %{
      "tenant_id" => tenant,
      "group_id" => group_id,
      "connect_id" => @connect_id,
      "provider" => "feishu",
      "status" => "connected",
      "app_id" => "cli_docs",
      "tenant_access_token" => "t-docs"
    }

    {:ok, _} = SalixStore.CasRecord.create(Keys.ctl_im_connect(group_id, @connect_id), connect)

    {:ok, connect: connect, group_id: group_id, router_id: router_id, worker_id: worker_id}
  end

  defp ok(data), do: %{"code" => 0, "msg" => "success", "data" => data}

  defp requests(method, path),
    do: Enum.filter(FakeFeishu.requests(), &(&1.method == method and &1.path == path))

  describe "reading a document" do
    test "a wiki link is read as the bot", ctx do
      FakeFeishu.route(
        "POST",
        "/open-apis/docs_ai/v1/documents/WikiNode0001/fetch",
        ok(%{
          "document" => %{
            "document_id" => "WikiNode0001",
            "revision_id" => 7,
            "content" => "# Plan\n\nShip it."
          }
        })
      )

      FakeFeishu.route(
        "GET",
        "/open-apis/wiki/v2/spaces/get_node",
        ok(%{
          "node" => %{
            "obj_type" => "docx",
            "obj_token" => "DocxObj0001",
            "node_token" => "WikiNode0001"
          }
        })
      )

      assert {:ok, result} =
               Feishu.call(ctx.router_id, ctx.connect, "feishu.fetch_doc", %{
                 "doc" => "https://acme.feishu.cn/wiki/WikiNode0001?from=im",
                 "detail" => "with-ids",
                 "scope" => "outline",
                 "max_depth" => 2
               })

      assert result["content"] == "# Plan\n\nShip it."
      assert result["revision_id"] == 7

      assert [fetch] = requests("POST", "/open-apis/docs_ai/v1/documents/WikiNode0001/fetch")
      assert fetch.body["format"] == "markdown"
      assert fetch.body["export_option"] == %{"export_block_id" => true}
      assert fetch.body["read_option"] == %{"read_mode" => "outline", "max_depth" => "2"}

      # A bare node token names the same wiki page when doc_type says so.
      assert {:ok, %{"content" => "# Plan\n\nShip it."}} =
               Feishu.call(ctx.router_id, ctx.connect, "feishu.fetch_doc", %{
                 "doc" => "WikiNode0001",
                 "doc_type" => "wiki"
               })
    end
  end

  describe "reading Minutes" do
    test "a Minutes link returns the asked-for artifacts",
         ctx do
      FakeFeishu.route(
        "GET",
        "/open-apis/minutes/v1/minutes/obcnminute001",
        ok(%{"minute" => %{"title" => "周会", "token" => "obcnminute001"}})
      )

      FakeFeishu.route(
        "GET",
        "/open-apis/minutes/v1/minutes/obcnminute001/artifacts",
        ok(%{
          "summary" => "决定下周发布",
          "minute_todos" => [%{"content" => "写发布说明"}],
          "minute_chapters" => [%{"title" => "发布"}],
          "transcript" => "说话人 1: 我们下周发布。"
        })
      )

      assert {:ok, result} =
               Feishu.call(ctx.worker_id, ctx.connect, "feishu.get_minute", %{
                 "minute" => "https://acme.feishu.cn/minutes/obcnminute001?from=im",
                 "include" => "summary,todos,transcript"
               })

      assert result["title"] == "周会"

      assert result["artifacts"] == %{
               "summary" => "决定下周发布",
               "todos" => [%{"content" => "写发布说明"}],
               "transcript" => "说话人 1: 我们下周发布。"
             }
    end
  end

  describe "reading a Base and a spreadsheet" do
    test "a Base link is read as the bot, and its table and view are the defaults",
         ctx do
      FakeFeishu.route(
        "GET",
        "/open-apis/bitable/v1/apps/BaseApp0001",
        ok(%{"app" => %{"app_token" => "BaseApp0001", "name" => "销售数据", "is_advanced" => false}})
      )

      FakeFeishu.route(
        "GET",
        "/open-apis/bitable/v1/apps/BaseApp0001/tables",
        ok(%{
          "items" => [%{"table_id" => "tblOrders", "name" => "销售订单"}],
          "has_more" => false,
          "page_token" => ""
        })
      )

      FakeFeishu.route(
        "GET",
        "/open-apis/bitable/v1/apps/BaseApp0001/tables/tblOrders/fields",
        ok(%{
          "items" => [%{"field_id" => "fld1", "field_name" => "订单号", "type" => 1}],
          "has_more" => false
        })
      )

      FakeFeishu.route(
        "GET",
        "/open-apis/bitable/v1/apps/BaseApp0001/tables/tblOrders/views",
        ok(%{"items" => [%{"view_id" => "vew2026", "view_name" => "2026"}]})
      )

      FakeFeishu.route(
        "POST",
        "/open-apis/bitable/v1/apps/BaseApp0001/tables/tblOrders/records/search",
        ok(%{
          "items" => [%{"record_id" => "rec1", "fields" => %{"订单号" => "SO-2026-001"}}],
          "has_more" => true,
          "page_token" => "next1",
          "total" => 2
        })
      )

      link = "https://acme.feishu.cn/base/BaseApp0001?table=tblOrders&view=vew2026"

      assert {:ok, base} =
               Feishu.call(ctx.router_id, ctx.connect, "feishu.get_base", %{"base" => link})

      assert base["name"] == "销售数据"
      assert base["default_table_id"] == "tblOrders"
      assert base["default_view_id"] == "vew2026"
      assert [%{"table_id" => "tblOrders"}] = base["tables"]

      assert {:ok, fields} =
               Feishu.call(ctx.router_id, ctx.connect, "feishu.list_base_fields", %{
                 "base" => link
               })

      assert [%{"field_name" => "订单号"}] = fields["fields"]
      assert [%{"view_id" => "vew2026"}] = fields["views"]

      assert [list] =
               requests("GET", "/open-apis/bitable/v1/apps/BaseApp0001/tables/tblOrders/fields")

      assert list.query["view_id"] == "vew2026"

      # A Worker reads the rows; the link's view keeps the person's filter.
      assert {:ok, records} =
               SalixIM.Provider.call_api(ctx.worker_id, "feishu", "feishu.list_base_records", %{
                 "connect_id" => @connect_id,
                 "params" => %{"base" => link, "field_names" => ["订单号"]}
               })

      assert [%{"record_id" => "rec1"}] = records["records"]
      assert records["has_more"] == true
      assert records["next_page_token"] == "next1"
      assert records["total"] == 2

      assert [search] =
               requests(
                 "POST",
                 "/open-apis/bitable/v1/apps/BaseApp0001/tables/tblOrders/records/search"
               )

      assert search.query["page_size"] == "100"
      assert search.body["view_id"] == "vew2026"
      assert search.body["field_names"] == ["订单号"]
      refute Map.has_key?(search.body, "filter")

      # A search with filter or sort runs over the whole table and the view's
      # filter does not apply, so the two are never combined.
      assert {:error, "filter and sort search the whole table" <> _} =
               Feishu.call(ctx.worker_id, ctx.connect, "feishu.list_base_records", %{
                 "base" => link,
                 "filter" => ~s({"conjunction":"and","conditions":[]})
               })

      assert {:ok, _} =
               Feishu.call(ctx.worker_id, ctx.connect, "feishu.list_base_records", %{
                 "base" => "BaseApp0001",
                 "table_id" => "tblOrders",
                 "filter" => ~s({"conjunction":"and","conditions":[]})
               })

      assert [_, search] =
               requests(
                 "POST",
                 "/open-apis/bitable/v1/apps/BaseApp0001/tables/tblOrders/records/search"
               )

      refute Map.has_key?(search.body, "view_id")
      assert search.body["filter"] == %{"conjunction" => "and", "conditions" => []}

      # An empty view_id does not drop the link's view.
      assert {:ok, _} =
               Feishu.call(ctx.worker_id, ctx.connect, "feishu.list_base_records", %{
                 "base" => link,
                 "view_id" => ""
               })

      assert %{body: %{"view_id" => "vew2026"}} =
               requests(
                 "POST",
                 "/open-apis/bitable/v1/apps/BaseApp0001/tables/tblOrders/records/search"
               )
               |> List.last()

      # Without a table in the link or the call, there is nothing to read.
      assert {:error, "table_id is required" <> _} =
               Feishu.call(ctx.router_id, ctx.connect, "feishu.list_base_records", %{
                 "base" => "BaseApp0001"
               })
    end
  end

  describe "who may call the document operations" do
    test "a worker holds every read and document operation and no messaging write", ctx do
      FakeFeishu.route(
        "POST",
        "/open-apis/docs_ai/v1/documents/DocxTok00001/fetch",
        ok(%{"document" => %{"content" => "body"}})
      )

      FakeFeishu.route("GET", "/open-apis/im/v1/chats/oc_team", ok(%{"name" => "Team"}))

      assert {:ok, %{"content" => "body"}} =
               SalixIM.Provider.call_api(ctx.worker_id, "feishu", "feishu.fetch_doc", %{
                 "connect_id" => @connect_id,
                 "params" => %{"doc" => "DocxTok00001"}
               })

      assert {:error, "operation is not available to this agent role"} =
               SalixIM.Provider.call_api(ctx.worker_id, "feishu", "feishu.send_text", %{
                 "connect_id" => @connect_id,
                 "params" => %{"receive_id" => "oc_team", "text" => "hi"}
               })

      assert {:ok, %{"name" => "Team"}} =
               SalixIM.Provider.call_api(ctx.worker_id, "feishu", "feishu.get_chat", %{
                 "connect_id" => @connect_id,
                 "params" => %{"chat_id" => "oc_team"}
               })

      assert {:ok, manual} = SalixIM.Provider.provider_manual("feishu", ctx.worker_id)
      worker_apis = manual["apis"] |> Enum.map(& &1["name"]) |> Enum.sort()

      {:ok, full} = SalixIM.Provider.Manuals.manual("feishu")

      reads =
        for %{"name" => name, "safety" => "read"} <- full["apis"], do: name

      assert worker_apis ==
               Enum.sort(
                 Enum.uniq(
                   reads ++
                     ["feishu.fetch_message_resource"] ++
                     SalixIM.Provider.OperationRegistry.worker_api_names("feishu")
                 )
               )

      for api <-
            ~w(feishu.list_accounts feishu.search_meetings feishu.get_meeting feishu.get_note),
          do: assert(api in worker_apis)

      refute "feishu.send_text" in worker_apis
      refute "feishu.delete_message" in worker_apis

      assert {:ok, connects} = SalixIM.Provider.list_connects(ctx.worker_id)
      assert Enum.any?(connects, &(&1["connect_id"] == @connect_id))
    end
  end

  describe "meetings as a signed-in account" do
    setup do
      previous = SystemsRuntime.get_env(:salix_im, :feishu_user_accounts_mod)
      SystemsRuntime.put_env(:salix_im, :feishu_user_accounts_mod, FakeAccounts)

      on_exit(fn ->
        if previous,
          do: SystemsRuntime.put_env(:salix_im, :feishu_user_accounts_mod, previous),
          else: SystemsRuntime.delete_env(:salix_im, :feishu_user_accounts_mod)
      end)

      :ok
    end

    defp worker_call(ctx, api, params) do
      SalixIM.Provider.call_api(ctx.worker_id, "feishu", api, %{
        "connect_id" => @connect_id,
        "params" => params
      })
    end

    test "a search runs as the app and every active account and names who found each meeting",
         ctx do
      FakeFeishu.route(
        "POST",
        "/open-apis/vc/v1/meetings/search",
        ok(%{
          "items" => [%{"id" => "7001", "display_info" => "Ditto Daily"}],
          "has_more" => true,
          "page_token" => "p2"
        })
      )

      assert {:ok, %{"meetings" => meetings, "failed_accounts" => [], "next_pages" => pages}} =
               worker_call(ctx, "feishu.search_meetings", %{
                 "query" => "Daily",
                 "start" => "2026-10-19"
               })

      # The app searches first; the expired account is skipped.
      assert Enum.map(meetings, & &1["account"]) == ["app", "feishu-ray", "feishu-ann"]

      assert pages == [
               %{"account" => "app", "page_token" => "p2"},
               %{"account" => "feishu-ray", "page_token" => "p2"},
               %{"account" => "feishu-ann", "page_token" => "p2"}
             ]

      # A page token is one account's; the next page names that account.
      assert {:error, "a page_token belongs to one account" <> _} =
               worker_call(ctx, "feishu.search_meetings", %{
                 "query" => "Daily",
                 "page_token" => "p2"
               })

      [app, ray, ann] = requests("POST", "/open-apis/vc/v1/meetings/search")
      assert app.authorization == "Bearer t-docs"
      assert ray.authorization == "Bearer u-feishu-ray"
      assert ann.authorization == "Bearer u-feishu-ann"

      assert ray.body == %{
               "query" => "Daily",
               "meeting_filter" => %{"start_time" => %{"start_time" => "2026-10-19T00:00:00Z"}}
             }
    end
  end
end
