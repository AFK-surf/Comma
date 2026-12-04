defmodule SalixIM.LarkSuiteMemberConnectTest do
  @moduledoc """
  The member connect (`feishu-member`, `lark-member`) of a Group without a
  bot whose member signed in with the organization's app: what the Router
  and Workers discover, what runs as the member, and what never runs as the
  app. A local Plug stands in for the Feishu and Lark Open Platforms.
  """

  use SystemsClock.Case, async: false

  alias SalixIM.Provider
  alias SalixIM.Provider.OperationRegistry
  alias SalixIM.TestSupport.BanditServer
  alias SalixStore.Keys

  defmodule FakeOpenApi do
    @moduledoc false
    use Agent
    import Plug.Conn

    def start_link(_ \\ []),
      do: Agent.start_link(fn -> %{routes: %{}, requests: []} end, name: __MODULE__)

    def route(method, path, body),
      do: Agent.update(__MODULE__, &put_in(&1, [:routes, {method, path}], body))

    def requests, do: Agent.get(__MODULE__, &Enum.reverse(&1.requests))

    def init(opts), do: opts

    def call(conn, _opts) do
      {:ok, _raw, conn} = read_body(conn, length: 1_000_000)

      Agent.update(__MODULE__, fn state ->
        request = %{
          method: conn.method,
          path: conn.request_path,
          authorization: conn |> get_req_header("authorization") |> List.first()
        }

        %{state | requests: [request | state.requests]}
      end)

      response =
        case Agent.get(__MODULE__, &Map.get(&1.routes, {conn.method, conn.request_path})) do
          nil when conn.request_path == "/open-apis/auth/v3/tenant_access_token/internal" ->
            %{"code" => 0, "tenant_access_token" => "t-org-app", "expire" => 7200}

          nil ->
            %{"code" => 1_770_002, "msg" => "not found"}

          body ->
            body
        end

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(200, Jason.encode!(response))
    end
  end

  # The organization's Feishu app: what an app-identity fallback would take.
  defmodule OrgAppStore do
    @moduledoc false
    def get_feishu_tenant_app(_tenant_id),
      do: {:ok, %{"app_id" => "cli_org", "app_secret" => "org-secret"}}

    def get_feishu_tenant_app(_tenant_id, _app_id),
      do: {:ok, %{"app_id" => "cli_org", "app_secret" => "org-secret"}}
  end

  # The Group's signed-in people: the member's own sign-in, there only for a
  # read for its owner, and a colleague's sign-in every read sees.
  for {provider, port} <- [
        {"feishu", SalixIM.Ports.FeishuUserAccounts},
        {"lark", SalixIM.Ports.LarkUserAccounts}
      ] do
    defmodule Module.concat(__MODULE__, "#{String.capitalize(provider)}Accounts") do
      @moduledoc false
      @behaviour port
      @provider provider

      @impl true
      def list(group_id, acting) do
        ray = %{
          "alias" => "#{@provider}-ray",
          "open_id" => "ou_ray",
          "name" => "Ray",
          "status" => "active"
        }

        member = %{
          "alias" => "#{@provider}-member",
          "open_id" => "ou_owner",
          "name" => "Owner",
          "status" => "active"
        }

        {:ok, if(owner?(group_id, acting), do: [ray, member], else: [ray])}
      end

      @impl true
      def access_token(_agent_id, alias_name, acting) do
        cond do
          alias_name == "#{@provider}-member" and owner?(acting["group_id"], acting) ->
            {:ok, "u-owner"}

          alias_name == "#{@provider}-member" ->
            {:error, :not_found}

          true ->
            {:ok, "u-ray"}
        end
      end

      @impl true
      def member_connect?(group_id),
        do: group_id in SystemsRuntime.get_env(:salix_im, :test_member_groups, [])

      defp owner?(group_id, acting) do
        get_in(acting, ["trusted_origin", "principal_ref", "subject_id"]) == "owner" and
          acting["connect_id"] == "#{@provider}-member" and acting["group_id"] == group_id
      end
    end
  end

  @owner %{"subject_id" => "owner"}

  setup do
    keys = [
      {:salix_store, :s3_backend},
      {:salix_im, :feishu_api_base_url},
      {:salix_im, :lark_api_base_url},
      {:salix_im, :provider_app_store_mod},
      {:salix_im, :feishu_user_accounts_mod},
      {:salix_im, :lark_user_accounts_mod},
      {:salix_im, :test_member_groups}
    ]

    previous = for {app, key} <- keys, do: {app, key, SystemsRuntime.get_env(app, key)}

    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)

    if SystemsRuntime.Proc.whereis(SalixStore.S3.Fake),
      do: SalixStore.S3.Fake.reset(),
      else: start_supervised!(SalixStore.S3.Fake)

    SalixAgent.TestSupport.configure_control_fixtures!()
    start_supervised!(FakeOpenApi)
    port = BanditServer.start!(fn p -> {Bandit, plug: FakeOpenApi, port: p} end)
    base = "http://127.0.0.1:#{port}/open-apis"

    SystemsRuntime.put_env(:salix_im, :feishu_api_base_url, base)
    SystemsRuntime.put_env(:salix_im, :lark_api_base_url, base)
    SystemsRuntime.put_env(:salix_im, :provider_app_store_mod, OrgAppStore)
    SystemsRuntime.put_env(:salix_im, :feishu_user_accounts_mod, __MODULE__.FeishuAccounts)
    SystemsRuntime.put_env(:salix_im, :lark_user_accounts_mod, __MODULE__.LarkAccounts)
    SalixIM.Provider.Feishu.API.reset_token_cache()
    SalixIM.Provider.Lark.API.reset_token_cache()

    on_exit(fn ->
      for {app, key, value} <- previous do
        if is_nil(value),
          do: SystemsRuntime.delete_env(app, key),
          else: SystemsRuntime.put_env(app, key, value)
      end
    end)

    a = group!()
    b = group!()
    SystemsRuntime.put_env(:salix_im, :test_member_groups, [a.group_id])
    {:ok, a: a, b: b}
  end

  defp group! do
    tenant = SalixAgent.TestSupport.new_tenant_id()
    group_id = SalixStore.Ids.new_group_id(tenant)
    router_id = SalixStore.Ids.new_agent_id(group_id)
    worker_id = SalixStore.Ids.new_agent_id(group_id)

    for {id, role} <- [{router_id, "router"}, {worker_id, "worker"}] do
      SalixAgent.TestSupport.create_control_agent!(id, %{
        "tenant_id" => tenant,
        "group_id" => group_id,
        "name" => role,
        "role" => role
      })
    end

    {:ok, _group} =
      SalixStore.CasRecord.update(
        Keys.ctl_group(group_id),
        &Map.put(&1, "router_agent_id", router_id)
      )

    %{tenant: tenant, group_id: group_id, router_id: router_id, worker_id: worker_id}
  end

  defp ok(data), do: %{"code" => 0, "msg" => "success", "data" => data}

  # The call acts for the person `principal_ref` names, or for nobody.
  defp call(agent_id, provider, api, params, principal_ref \\ @owner) do
    acting =
      if principal_ref,
        do: SalixStore.ActingPerson.encode({:person, %{"principal_ref" => principal_ref}, nil}),
        else: nil

    Provider.call_api(agent_id, provider, "#{provider}.#{api}", %{
      "connect_id" => "#{provider}-member",
      "params" => params,
      "tool_context" => if(acting, do: %{"acting" => acting}, else: %{})
    })
  end

  defp app_token_requests,
    do:
      Enum.filter(
        FakeOpenApi.requests(),
        &(&1.path == "/open-apis/auth/v3/tenant_access_token/internal")
      )

  defp member_connect(provider, group),
    do: %{
      "connect_id" => "#{provider}-member",
      "provider" => provider,
      "group_id" => group.group_id,
      "tenant_id" => group.tenant,
      "status" => "connected",
      "member_only" => true
    }

  defp route_reads do
    FakeOpenApi.route(
      "POST",
      "/open-apis/docs_ai/v1/documents/DocxTok00001/fetch",
      ok(%{"document" => %{"content" => "Plan"}})
    )

    FakeOpenApi.route(
      "POST",
      "/open-apis/search/v2/doc_wiki/search",
      ok(%{
        "res_units" => [
          %{"title" => "Plan", "result_meta" => %{"token" => "DocxTok00001"}}
        ],
        "has_more" => false
      })
    )

    FakeOpenApi.route(
      "GET",
      "/open-apis/drive/v1/files",
      ok(%{"files" => [%{"name" => "Plans", "token" => "fld1"}], "has_more" => false})
    )

    FakeOpenApi.route(
      "GET",
      "/open-apis/sheets/v3/spreadsheets/Sheet0000001",
      ok(%{"spreadsheet" => %{"title" => "AR"}})
    )

    FakeOpenApi.route(
      "GET",
      "/open-apis/sheets/v3/spreadsheets/Sheet0000001/sheets/query",
      ok(%{
        "sheets" => [
          %{
            "sheet_id" => "sh01",
            "title" => "2026",
            "index" => 0,
            "grid_properties" => %{"row_count" => 2, "column_count" => 2}
          }
        ]
      })
    )

    FakeOpenApi.route(
      "GET",
      "/open-apis/minutes/v1/minutes/obcnminute001",
      ok(%{"minute" => %{"title" => "Weekly", "token" => "obcnminute001"}})
    )

    FakeOpenApi.route(
      "POST",
      "/open-apis/vc/v1/meetings/search",
      ok(%{"items" => [%{"id" => "7001", "display_info" => "Daily"}], "has_more" => false})
    )
  end

  for provider <- ["feishu", "lark"] do
    @provider provider

    describe "#{provider}: a Group without a bot, with a member's sign-in by the organization's app" do
      test "the Router and a Worker discover the member connect and only the member's operations",
           %{a: a} do
        provider = @provider
        member_apis = Enum.sort(OperationRegistry.member_api_names(provider))

        for agent_id <- [a.router_id, a.worker_id] do
          assert {:ok, connects} = Provider.list_connects(agent_id)

          assert %{"provider" => ^provider, "member_only" => true} =
                   Enum.find(connects, &(&1["connect_id"] == "#{provider}-member"))

          assert {:ok, manual} = Provider.provider_manual(provider, agent_id)
          assert manual["apis"] |> Enum.map(& &1["name"]) |> Enum.sort() == member_apis

          assert {:ok, %{manuals: %{^provider => catalog}}} =
                   Provider.discovery_catalog(agent_id, %{})

          assert catalog["apis"] |> Enum.map(& &1["name"]) |> Enum.sort() == member_apis
        end
      end

      test "documents, search, the cloud space, tables, Minutes and meetings run as the member",
           %{a: a} do
        provider = @provider
        route_reads()

        for agent_id <- [a.router_id, a.worker_id] do
          assert {:ok, %{"content" => "Plan"}} =
                   call(agent_id, provider, "fetch_doc", %{"doc" => "DocxTok00001"})

          assert {:ok, %{"documents" => [%{"account" => member}]}} =
                   call(agent_id, provider, "search_docs", %{"query" => "Plan"})

          assert member == "#{provider}-member"

          assert {:ok, %{"files" => [_]}} = call(agent_id, provider, "list_drive_files", %{})

          assert {:ok, %{"title" => "AR"}} =
                   call(agent_id, provider, "get_sheet", %{"sheet" => "Sheet0000001"})

          assert {:ok, %{"title" => "Weekly"}} =
                   call(agent_id, provider, "get_minute", %{"minute" => "obcnminute001"})

          assert {:ok, %{"meetings" => [%{"account" => ^member}]}} =
                   call(agent_id, provider, "search_meetings", %{
                     "query" => "Daily",
                     "start" => "2026-10-19"
                   })

          assert {:ok, %{"accounts" => [%{"account" => ^member}]}} =
                   call(agent_id, provider, "list_accounts", %{})
        end

        assert FakeOpenApi.requests() != []
        assert Enum.all?(FakeOpenApi.requests(), &(&1.authorization == "Bearer u-owner"))
      end

      test "any account the call names runs as the member", %{a: a} do
        provider = @provider
        route_reads()

        for account <- ["app", "#{provider}-ray", "ou_ray"] do
          assert {:ok, %{"content" => "Plan"}} =
                   call(a.router_id, provider, "fetch_doc", %{
                     "doc" => "DocxTok00001",
                     "account" => account
                   })

          assert {:ok, %{"meetings" => [%{"account" => member}]}} =
                   call(a.router_id, provider, "search_meetings", %{
                     "query" => "Daily",
                     "start" => "2026-10-19",
                     "account" => account
                   })

          assert member == "#{provider}-member"
        end

        assert Enum.all?(FakeOpenApi.requests(), &(&1.authorization == "Bearer u-owner"))
      end

      test "a document only the app may open is refused, and no app token is asked", %{a: a} do
        provider = @provider

        FakeOpenApi.route(
          "POST",
          "/open-apis/docs_ai/v1/documents/DocxApp00001/fetch",
          %{"code" => 1_770_032, "msg" => "forbidden"}
        )

        assert {:error, reason} =
                 call(a.router_id, provider, "fetch_doc", %{"doc" => "DocxApp00001"})

        assert reason =~ "1770032"
        assert reason =~ "request_doc_access"

        assert [%{authorization: "Bearer u-owner"}] = FakeOpenApi.requests()
        assert app_token_requests() == []
      end

      test "the member connect has no app identity, even where the tenant has an app", %{a: a} do
        api = Module.concat(SalixIM.Provider, "#{String.capitalize(@provider)}.API")

        # Even a member connect that named the organization's app and its
        # secret would not act as it.
        connect =
          member_connect(@provider, a)
          |> Map.merge(%{"app_id" => "cli_org", "app_secret" => "org-secret"})

        assert {:error, _} = api.tenant_access_token(connect)
        assert {:error, _} = api.app_id(connect)
        assert {:error, _} = api.resource_ref_signing_key(connect)
        assert {:error, _} = api.get(connect, "/drive/v1/files", %{})
        assert FakeOpenApi.requests() == []

        # The member's own token is used as it is.
        assert {:ok, "u-owner"} =
                 connect |> api.as_user("u-owner") |> api.tenant_access_token()
      end

      test "operations outside the member's are not listed and are refused", %{a: a} do
        provider = @provider

        {:ok, manual} = Provider.provider_manual(provider, a.router_id)
        names = Enum.map(manual["apis"], & &1["name"])

        refused =
          ~w(send_message get_chat_history get_thread_replies get_message search_messages
             read_message_link get_user lookup_users list_departments list_chats
             create_doc share_doc list_doc_members remove_doc_member update_doc_link_share
             delete_doc request_minute_access post_task_card)

        for api <- refused do
          refute "#{provider}.#{api}" in names

          assert {:error, reason} =
                   call(a.router_id, provider, api, %{
                     "chat_id" => "oc_team",
                     "doc" => "DocxTok00001",
                     "user_id" => "ou_ray",
                     "text" => "hi"
                   })

          assert reason == "#{provider}.#{api} is not available through #{provider}-member"
        end

        assert FakeOpenApi.requests() == []
      end

      test "a read for another person or for nobody does not run", %{a: a} do
        provider = @provider
        route_reads()

        for context <- [%{"subject_id" => "someone-else"}, nil] do
          assert {:error, reason} =
                   call(a.router_id, provider, "fetch_doc", %{"doc" => "DocxTok00001"}, context)

          assert reason =~ "#{provider}-member"

          assert {:ok, %{"accounts" => []}} =
                   call(a.router_id, provider, "list_accounts", %{}, context)
        end

        assert FakeOpenApi.requests() == []
      end
    end

    describe "#{provider}: where there is no member connect" do
      test "another Group's agents neither see nor reach it", %{b: b} do
        provider = @provider

        for agent_id <- [b.router_id, b.worker_id] do
          assert {:ok, connects} = Provider.list_connects(agent_id)
          refute Enum.any?(connects, &(&1["provider"] == provider))

          assert {:error, "connect not found"} =
                   call(agent_id, provider, "fetch_doc", %{"doc" => "DocxTok00001"})
        end
      end

      test "a Group with a bot keeps its bot and its full manual", %{a: a} do
        provider = @provider

        bot = %{
          "tenant_id" => a.tenant,
          "group_id" => a.group_id,
          "connect_id" => "cnx_bot",
          "provider" => provider,
          "status" => "connected",
          "app_id" => "cli_bot",
          "app_secret" => "s",
          "tenant_access_token" => "t-bot"
        }

        {:ok, _} = SalixStore.CasRecord.create(Keys.ctl_im_connect(a.group_id, "cnx_bot"), bot)

        assert {:ok, connects} = Provider.list_connects(a.router_id)
        assert "cnx_bot" in Enum.map(connects, & &1["connect_id"])
        refute Enum.any?(connects, &(&1["connect_id"] == "#{provider}-member"))

        {:ok, full} = SalixIM.Provider.Manuals.manual(provider)
        {:ok, manual} = Provider.provider_manual(provider, a.router_id)
        assert length(manual["apis"]) == length(full["apis"])
        refute Map.has_key?(manual, "member_connect")

        assert {:error, "connect not found"} =
                 call(a.router_id, provider, "fetch_doc", %{"doc" => "DocxTok00001"})
      end
    end
  end
end
