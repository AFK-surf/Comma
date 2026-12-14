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
      {:ok, raw, conn} = read_body(conn, length: 1_000_000)

      Agent.update(__MODULE__, fn state ->
        request = %{
          method: conn.method,
          path: conn.request_path,
          query: URI.decode_query(conn.query_string),
          body: if(raw == "", do: nil, else: Jason.decode!(raw)),
          authorization: conn |> get_req_header("authorization") |> List.first()
        }

        %{state | requests: [request | state.requests]}
      end)

      case Agent.get(__MODULE__, &Map.get(&1.routes, {conn.method, conn.request_path})) do
        {:raw, content_type, bytes} ->
          conn
          |> put_resp_content_type(content_type)
          |> send_resp(200, bytes)

        nil when conn.request_path == "/open-apis/auth/v3/tenant_access_token/internal" ->
          conn
          |> put_resp_content_type("application/json")
          |> send_resp(
            200,
            Jason.encode!(%{"code" => 0, "tenant_access_token" => "t-org-app", "expire" => 7200})
          )

        nil ->
          conn
          |> put_resp_content_type("application/json")
          |> send_resp(200, Jason.encode!(%{"code" => 1_770_002, "msg" => "not found"}))

        body ->
          conn
          |> put_resp_content_type("application/json")
          |> send_resp(200, Jason.encode!(body))
      end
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
    port = BanditServer.start_plug!(FakeOpenApi)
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
        assert {:error, _} = api.get(connect, "/drive/v1/files", %{})
        assert FakeOpenApi.requests() == []

        # `resource_ref_signing_key` uses `SalixStore.Crypto.derived_key/1` rather than
        # `app_secret`, produces a distinct key from a bot connect, and fails closed when
        # the deployment secret is missing/short or any scope ID is blank.
        assert {:ok, member_key} = api.resource_ref_signing_key(connect)
        assert is_binary(member_key) and byte_size(member_key) == 32

        bot_connect = Map.delete(connect, "member_only")
        assert {:ok, bot_key} = api.resource_ref_signing_key(bot_connect)
        refute member_key == bot_key

        for blank_field <- ["tenant_id", "group_id", "connect_id"] do
          assert {:error, _} = api.resource_ref_signing_key(Map.put(connect, blank_field, ""))
          assert {:error, _} = api.resource_ref_signing_key(Map.delete(connect, blank_field))
        end

        prev_workload_secret =
          SystemsRuntime.get_env(:salix_store, :compute_workload_credential_secret)

        try do
          SystemsRuntime.put_env(:salix_store, :compute_workload_credential_secret, "too-short")
          assert {:error, _} = api.resource_ref_signing_key(connect)
          SystemsRuntime.delete_env(:salix_store, :compute_workload_credential_secret)
          assert {:error, _} = api.resource_ref_signing_key(connect)
        after
          if prev_workload_secret,
            do:
              SystemsRuntime.put_env(
                :salix_store,
                :compute_workload_credential_secret,
                prev_workload_secret
              ),
            else: SystemsRuntime.delete_env(:salix_store, :compute_workload_credential_secret)
        end

        # The member's own token is used as it is.
        assert {:ok, "u-owner"} =
                 connect |> api.as_user("u-owner") |> api.tenant_access_token()
      end

      test "operations outside the member's are not listed and are refused", %{a: a} do
        provider = @provider

        {:ok, manual} = Provider.provider_manual(provider, a.router_id)
        names = Enum.map(manual["apis"], & &1["name"])

        refused =
          ~w(send_message search_messages list_observed_chats list_observed_users
             get_user lookup_users list_departments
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

      test "native personal IM reads run as the member and enforce resource_ref boundaries", %{
        a: a,
        b: b
      } do
        provider = @provider
        domain = if provider == "lark", do: "larksuite.com", else: "feishu.cn"

        file_msg = %{
          "message_id" => "om_file_1",
          "chat_id" => "oc_team",
          "msg_type" => "file",
          "create_time" => "1760000000000",
          "sender" => %{"id" => "ou_colleague", "sender_type" => "user"},
          "body" => %{
            "content" => Jason.encode!(%{"file_key" => "file_k1", "file_name" => "spec.txt"})
          }
        }

        FakeOpenApi.route(
          "GET",
          "/open-apis/im/v1/chats",
          ok(%{"items" => [%{"chat_id" => "oc_team", "name" => "Core"}], "has_more" => false})
        )

        FakeOpenApi.route(
          "POST",
          "/open-apis/im/v2/chats/search",
          ok(%{
            "items" => [%{"meta_data" => %{"chat_id" => "oc_team", "name" => "Core"}}],
            "has_more" => false
          })
        )

        FakeOpenApi.route(
          "GET",
          "/open-apis/im/v1/chats/oc_team",
          ok(%{"chat_id" => "oc_team", "name" => "Core"})
        )

        FakeOpenApi.route(
          "GET",
          "/open-apis/im/v1/chats/oc_team/members",
          ok(%{
            "items" => [%{"member_id" => "ou_owner", "name" => "Owner"}],
            "has_more" => false
          })
        )

        FakeOpenApi.route(
          "GET",
          "/open-apis/im/v1/messages",
          ok(%{"items" => [file_msg], "has_more" => false})
        )

        FakeOpenApi.route(
          "GET",
          "/open-apis/im/v1/messages/om_file_1",
          ok(%{"items" => [file_msg]})
        )

        FakeOpenApi.route(
          "GET",
          "/open-apis/im/v1/messages/om_file_1/resources/file_k1",
          {:raw, "text/plain", "hello member"}
        )

        FakeOpenApi.route(
          "POST",
          "/open-apis/im/v1/message_links/query",
          ok(%{"messages" => [file_msg]})
        )

        FakeOpenApi.route(
          "GET",
          "/open-apis/im/v1/messages/om_file_1/reactions",
          ok(%{"items" => [%{"reaction_id" => "rx_1"}], "has_more" => false})
        )

        FakeOpenApi.route(
          "GET",
          "/open-apis/im/v1/pins",
          ok(%{"items" => [%{"message_id" => "om_file_1"}], "has_more" => false})
        )

        FakeOpenApi.route(
          "POST",
          "/open-apis/search/v2/message",
          ok(%{"items" => ["om_file_1"], "has_more" => false})
        )

        assert {:ok, %{"chats" => [%{"chat_id" => "oc_team"}]}} =
                 call(a.router_id, provider, "list_chats", %{})

        assert {:ok, %{"chats" => [%{"chat_id" => "oc_team"}]}} =
                 call(a.router_id, provider, "search_chats", %{"query" => "Core"})

        assert {:ok, %{"name" => "Core"}} =
                 call(a.router_id, provider, "get_chat", %{"chat_id" => "oc_team"})

        assert {:ok, %{"members" => [%{"member_id" => "ou_owner"}]}} =
                 call(a.router_id, provider, "list_chat_members", %{"chat_id" => "oc_team"})

        assert {:ok, %{"messages" => [%{"attachments" => [%{"resource_ref" => ref}]}]}} =
                 call(a.router_id, provider, "get_chat_history", %{"chat_id" => "oc_team"})

        assert is_binary(ref) and ref != ""

        assert {:ok, %{"messages" => [_]}} =
                 call(a.router_id, provider, "get_thread_replies", %{"thread_id" => "omt_1"})

        assert {:ok, %{"message" => %{"message_id" => "om_file_1"}}} =
                 call(a.router_id, provider, "get_message", %{"message_id" => "om_file_1"})

        assert {:ok, %{"files" => [%{"resource_ref" => ^ref}]}} =
                 call(a.router_id, provider, "list_chat_files", %{"chat_id" => "oc_team"})

        assert {:ok, %{"message_id" => "om_file_1", "resource_ref" => ^ref}} =
                 call(a.router_id, provider, "fetch_message_resource", %{"resource_ref" => ref})

        assert {:ok, %{"messages" => [_]}} =
                 call(a.router_id, provider, "read_message_link", %{
                   "url" => "https://applink.#{domain}/client/message/link/open?token=tok_1"
                 })

        assert {:ok, %{"reactions" => [%{"reaction_id" => "rx_1"}]}} =
                 call(a.router_id, provider, "list_reactions", %{"message_id" => "om_file_1"})

        assert {:ok, %{"pins" => [%{"message_id" => "om_file_1"}]}} =
                 call(a.router_id, provider, "list_pins", %{"chat_id" => "oc_team"})

        assert {:ok, %{"message_ids" => ["om_file_1"], "has_more" => false}} =
                 call(a.router_id, provider, "search_user_messages", %{
                   "query" => "spec",
                   "chat_type" => "group_chat"
                 })

        # Filter-only search still sends required `"query" => ""` in POST /search/v2/message body.
        assert {:ok, %{"message_ids" => ["om_file_1"], "has_more" => false}} =
                 call(a.router_id, provider, "search_user_messages", %{
                   "chat_type" => "group_chat"
                 })

        search_reqs =
          Enum.filter(FakeOpenApi.requests(), &(&1.path == "/open-apis/search/v2/message"))

        assert [
                 %{body: %{"query" => "spec"}},
                 %{body: %{"query" => "", "chat_type" => "group_chat"}}
               ] = search_reqs

        assert {:error, reason} = call(a.router_id, provider, "search_user_messages", %{})
        assert reason =~ "pass query or at least one filter"

        # Cross-group / cross-user / bot-vs-member `resource_ref` reuse is refused.
        ref_mod = Module.concat(SalixIM.Provider, "#{String.capitalize(provider)}.ResourceRef")
        api_mod = Module.concat(SalixIM.Provider, "#{String.capitalize(provider)}.API")

        other_group_connect = member_connect(provider, b) |> Map.put("member_owner", "ou_owner")
        {:ok, other_group_key} = api_mod.resource_ref_signing_key(other_group_connect)

        assert {:error, _} =
                 ref_mod.decode(
                   ref,
                   Enum.join(
                     [provider, "member", b.tenant, b.group_id, "#{provider}-member", "ou_owner"],
                     <<0>>
                   ),
                   other_group_key
                 )

        same_group_connect = member_connect(provider, a)
        {:ok, same_group_key} = api_mod.resource_ref_signing_key(same_group_connect)

        assert {:error, _} =
                 ref_mod.decode(
                   ref,
                   Enum.join(
                     [provider, "member", a.tenant, a.group_id, "#{provider}-member", "ou_other"],
                     <<0>>
                   ),
                   same_group_key
                 )

        bot_connect = %{
          "tenant_id" => a.tenant,
          "group_id" => a.group_id,
          "connect_id" => "cnx_bot",
          "provider" => provider,
          "status" => "connected",
          "app_id" => "cli_bot",
          "app_secret" => "bot-secret",
          "tenant_access_token" => "t-bot"
        }

        {:ok, _} =
          SalixStore.CasRecord.create(Keys.ctl_im_connect(a.group_id, "cnx_bot"), bot_connect)

        assert {:error, _} =
                 Provider.call_api(a.router_id, provider, "#{provider}.fetch_message_resource", %{
                   "connect_id" => "cnx_bot",
                   "params" => %{"resource_ref" => ref}
                 })

        # `search_user_messages` on a bot connect refuses app identity.
        assert {:error, app_err} =
                 Provider.call_api(a.router_id, provider, "#{provider}.search_user_messages", %{
                   "connect_id" => "cnx_bot",
                   "params" => %{"query" => "spec"}
                 })

        assert app_err =~ "cannot run as the app"

        assert FakeOpenApi.requests() != []
        assert Enum.all?(FakeOpenApi.requests(), &(&1.authorization == "Bearer u-owner"))
        assert app_token_requests() == []
      end

      test "member_only get_chat_history never falls back to local mirror on external chat error",
           %{a: a} do
        provider = @provider

        FakeOpenApi.route(
          "GET",
          "/open-apis/im/v1/messages",
          %{"code" => 230_027, "msg" => "external chat not allowed"}
        )

        assert {:error, reason} =
                 call(a.router_id, provider, "get_chat_history", %{"chat_id" => "oc_ext"})

        assert reason =~ "230027"
        assert app_token_requests() == []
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

      test "a Group with a bot coexists with its member connect and keeps its full manual", %{
        a: a
      } do
        provider = @provider
        route_reads()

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
        connect_ids = Enum.map(connects, & &1["connect_id"])
        assert "cnx_bot" in connect_ids
        assert "#{provider}-member" in connect_ids

        {:ok, full} = SalixIM.Provider.Manuals.manual(provider)
        {:ok, manual} = Provider.provider_manual(provider, a.router_id)
        assert length(manual["apis"]) == length(full["apis"])
        refute Map.has_key?(manual, "member_connect")

        assert {:ok, %{manuals: %{^provider => catalog}}} =
                 Provider.discovery_catalog(a.router_id, %{})

        assert length(catalog["apis"]) == length(full["apis"])
        refute Map.has_key?(catalog, "member_connect")

        # Member operations run on `<provider>-member`, while bot-only writes stay refused.
        assert {:ok, %{"content" => "Plan"}} =
                 call(a.router_id, provider, "fetch_doc", %{"doc" => "DocxTok00001"})

        assert {:error, reason} =
                 call(a.router_id, provider, "send_message", %{
                   "chat_id" => "oc_team",
                   "text" => "hi"
                 })

        assert reason == "#{provider}.send_message is not available through #{provider}-member"
      end
    end
  end

  test "declarative Operations metadata keeps Feishu and Lark 100% symmetric" do
    feishu_member =
      OperationRegistry.member_api_names("feishu")
      |> Enum.map(&String.replace_prefix(&1, "feishu.", ""))
      |> Enum.sort()

    lark_member =
      OperationRegistry.member_api_names("lark")
      |> Enum.map(&String.replace_prefix(&1, "lark.", ""))
      |> Enum.sort()

    assert feishu_member == lark_member

    feishu_im =
      SalixIM.Provider.LarkSuite.Operations.personal_im_api_names("feishu")
      |> Enum.map(&String.replace_prefix(&1, "feishu.", ""))
      |> Enum.sort()

    lark_im =
      SalixIM.Provider.LarkSuite.Operations.personal_im_api_names("lark")
      |> Enum.map(&String.replace_prefix(&1, "lark.", ""))
      |> Enum.sort()

    assert feishu_im == lark_im
    assert length(feishu_im) == 13
  end
end
