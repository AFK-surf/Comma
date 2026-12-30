defmodule SalixAgent.Tools.AppStoreConnectTest do
  use SystemsClock.Case, async: false

  alias SalixAgent.AppStoreConnect.Account
  alias SalixAgent.ToolDisclosure
  alias SalixAgent.Tools.AppStoreConnect, as: AscTools
  alias SalixStore.{Ids, Repo}

  @issuer_id "69a6de7e-1234-47e3-e053-5b8c7c11a4d1"
  @key_id "2X9R4HXF34"

  defmodule FakePluginStore do
    def plugin_enabled?(_tenant, _group, "app-store-connect") do
      Process.get(:fake_asc_plugin_enabled, false)
    end

    def plugin_enabled?(_, _, _), do: false
  end

  setup do
    tenant = Ids.new_tenant_id()
    group = Ids.new_group_id(tenant)
    prev_client = SystemsRuntime.get_env(:salix_agent, :asc_http_client)
    prev_store = SystemsRuntime.get_env(:salix_agent, :plugin_store_mod)
    SystemsRuntime.put_env(:salix_agent, :plugin_store_mod, FakePluginStore)

    on_exit(fn ->
      restore_env(:asc_http_client, prev_client)
      restore_env(:plugin_store_mod, prev_store)
      _ = Repo.query("DELETE FROM asc_plugin_accounts WHERE tenant_id = $1", [tenant])
      _ = Repo.query("DELETE FROM asc_aso_nudges WHERE tenant_id = $1", [tenant])
    end)

    key = :public_key.generate_key({:namedCurve, :secp256r1})
    pem = :public_key.pem_encode([:public_key.pem_entry_encode(:PrivateKeyInfo, key)])

    %{tenant: tenant, group: group, pem: pem}
  end

  defp restore_env(key, nil), do: SystemsRuntime.delete_env(:salix_agent, key)
  defp restore_env(key, val), do: SystemsRuntime.put_env(:salix_agent, key, val)

  defp tool_ctx(tenant, group, installed?) do
    Process.put(:fake_asc_plugin_enabled, installed?)

    projection =
      if installed? do
        SalixAgent.TestSupport.plugin_projection(
          tools: ["asc.list_apps", "asc.get_metadata", "asc.upload_screenshot"],
          tool_prefixes: ["asc."]
        )
        |> Map.put("enabled_plugin_ids", ["app-store-connect"])
      else
        SalixAgent.TestSupport.plugin_projection(tools: [], tool_prefixes: [])
        |> Map.put("enabled_plugin_ids", [])
      end

    SalixAgent.PolicyDecoder.with_ordinary_defaults(%{
      agent_id: "ag_asc_test",
      session_id: "sess_asc_test",
      tenant_id: tenant,
      group_id: group,
      role: "worker",
      runtime_kind: :internal,
      plugin_projection: projection
    })
  end

  test "zero-config public tools are always disclosed, connect_from_browser requires plugin, and credentialed tools require active account",
       %{tenant: tenant, group: group, pem: pem} do
    ctx = tool_ctx(tenant, group, false)
    uninstalled = ToolDisclosure.materialize("worker", :internal, ctx)
    names_off = for %{"callable" => true, "name" => n} <- uninstalled["tools"], do: n

    assert "asc.public_market" in names_off
    assert "asc.status" in names_off
    assert "asc.aso_nudge" in names_off
    refute "asc.connect_from_browser" in names_off
    refute "asc.list_apps" in names_off

    ctx = Map.put(ctx, :tool_disclosure, uninstalled)
    help = SalixAgent.Tools.help(%{"tool" => "asc.public_market"}, ctx) |> Jason.decode!()
    assert "category_rankings" in help["input_schema"]["properties"]["action"]["enum"]

    installed = ToolDisclosure.materialize("worker", :internal, tool_ctx(tenant, group, true))
    names_on = for %{"callable" => true, "name" => n} <- installed["tools"], do: n

    assert "asc.connect_from_browser" in names_on
    refute "asc.list_apps" in names_on

    SystemsRuntime.put_env(:salix_agent, :asc_http_client, fn _ ->
      {:ok, %{status: 200, headers: [], body: Jason.encode!(%{"data" => []})}}
    end)

    assert {:ok, _} =
             Account.connect(tenant, group, %{
               "issuer_id" => @issuer_id,
               "key_id" => @key_id,
               "private_key" => pem
             })

    connected = ToolDisclosure.materialize("worker", :internal, tool_ctx(tenant, group, true))
    names_conn = for %{"callable" => true, "name" => n} <- connected["tools"], do: n

    assert "asc.list_apps" in names_conn
    assert "asc.get_metadata" in names_conn
    assert "asc.upload_screenshot" in names_conn
  end

  test "the tool keeps the first rank when the remaining budget runs out", %{
    tenant: tenant,
    group: group
  } do
    ctx = tool_ctx(tenant, group, false)
    SystemsClock.manual()
    on_exit(&SystemsClock.reset/0)
    now = SystemsClock.monotonic_time(:millisecond)
    ctx = Map.put(ctx, :tool_deadline_ms, now + 2_000)
    caller = self()

    SystemsRuntime.put_env(:salix_agent, :asc_http_client, fn %{url: url, opts: opts} ->
      path = URI.parse(url).path
      send(caller, {:requested, path, opts[:deadline_ms], opts[:receive_timeout]})

      body =
        case path do
          "/lookup" ->
            SystemsClock.advance(250)
            %{"results" => [%{"trackId" => 42, "primaryGenreId" => 6007}]}

          "/jp/rss/topfreeapplications/limit=200/genre=6007/json" ->
            SystemsClock.advance(750)
            %{"feed" => %{"entry" => %{"id" => %{"attributes" => %{"im:id" => "42"}}}}}
        end

      {:ok, %{status: 200, headers: [], body: body}}
    end)

    args = %{"action" => "category_rankings", "app_id" => "42", "country" => "jp"}
    result = AscTools.public_market(args, ctx) |> Jason.decode!()
    deadline = now + 1_000
    assert_received {:requested, "/lookup", ^deadline, 1_000}

    assert_received {:requested, "/jp/rss/topfreeapplications/limit=200/genre=6007/json",
                     ^deadline, 750}

    refute_received {:requested, _, _, _}
    assert %{"rank" => 1, "status" => "ok"} = result["iphone"]
    assert %{"status" => "unavailable", "reason" => "request_failed"} = result["ipad"]

    expired = Map.put(ctx, :tool_deadline_ms, now)
    result = AscTools.public_market(Map.put(args, "genre_id", "6007"), expired) |> Jason.decode!()
    assert result["iphone"]["status"] == "unavailable"
    assert result["ipad"]["status"] == "unavailable"
    refute_received {:requested, _, _, _}
  end

  test "credentialed tool returns no_asc_account when plugin is enabled but no account is linked",
       %{tenant: tenant, group: group} do
    ctx = tool_ctx(tenant, group, true)
    assert {:tool_failure, msg, "no_asc_account", _, _, _} = AscTools.list_apps(%{}, ctx)
    assert msg =~ "browser.open"
  end

  test "401 trips account auth_failed circuit breaker while 403 preserves active status", %{
    tenant: tenant,
    group: group,
    pem: pem
  } do
    SystemsRuntime.put_env(:salix_agent, :asc_http_client, fn _req ->
      case Process.get(:fake_asc_mode, :ok) do
        :ok ->
          {:ok,
           %{
             status: 200,
             headers: [],
             body:
               Jason.encode!(%{
                 "data" => [
                   %{
                     "id" => "app1",
                     "attributes" => %{"name" => "Demo", "bundleId" => "com.demo"}
                   }
                 ]
               })
           }}

        :forbidden ->
          {:ok,
           %{
             status: 403,
             headers: [],
             body: Jason.encode!(%{"errors" => [%{"detail" => "Insufficient role"}]})
           }}

        :unauthorized ->
          {:ok,
           %{
             status: 401,
             headers: [],
             body: Jason.encode!(%{"errors" => [%{"detail" => "Key revoked"}]})
           }}
      end
    end)

    ctx = tool_ctx(tenant, group, true)

    assert {:ok, _} =
             Account.connect(tenant, group, %{
               "issuer_id" => @issuer_id,
               "key_id" => @key_id,
               "private_key" => pem
             })

    # 200 OK
    json = AscTools.list_apps(%{}, ctx)
    assert is_binary(json)
    assert [%{"id" => "app1"}] = Jason.decode!(json)["apps"]

    # 403 Forbidden must NOT flip account to auth_failed
    Process.put(:fake_asc_mode, :forbidden)
    assert {:tool_failure, _, "permission_denied", _, _, _} = AscTools.list_apps(%{}, ctx)
    assert Account.connection_state(tenant, group) == "connected"

    # 401 Unauthorized MUST flip account to auth_failed
    Process.put(:fake_asc_mode, :unauthorized)
    assert {:tool_failure, _, "invalid_credentials", _, _, _} = AscTools.list_apps(%{}, ctx)
    assert Account.connection_state(tenant, group) == "reauthorization_required"
  end

  test "asc.aso_nudge filters low-signal tasks and enforces 7-day cooldown", %{
    tenant: tenant,
    group: group
  } do
    ctx = tool_ctx(tenant, group, false)

    low_json =
      AscTools.aso_nudge(
        %{
          "repo" => "acme/ios-app",
          "title" => "Fix typo in README",
          "files_changed" => ["README.md"]
        },
        ctx
      )

    assert Jason.decode!(low_json)["should_nudge"] == false

    hi_json =
      AscTools.aso_nudge(
        %{
          "repo" => "acme/ios-app",
          "title" => "Submit iOS 2.1.0 build to App Store Connect for review",
          "files_changed" => ["App/Info.plist", "ExportOptions.plist"]
        },
        ctx
      )

    assert Jason.decode!(hi_json)["should_nudge"] == true

    # Second call within 7-day cooldown is suppressed
    cool_json =
      AscTools.aso_nudge(
        %{
          "repo" => "acme/ios-app",
          "title" => "Submit iOS 2.1.1 build to App Store Connect for review",
          "files_changed" => ["App/Info.plist", "ExportOptions.plist"]
        },
        ctx
      )

    assert Jason.decode!(cool_json)["should_nudge"] == false
  end

  test "external/irreversible write tools require user_confirmed: true and never hit upstream without it",
       %{tenant: tenant, group: group, pem: pem} do
    {:ok, calls} = Agent.start_link(fn -> 0 end)

    SystemsRuntime.put_env(:salix_agent, :asc_http_client, fn %{method: method, url: url} ->
      path = URI.parse(url).path

      if method == :get and String.ends_with?(path, "/apps") do
        {:ok,
         %{
           status: 200,
           headers: [],
           body:
             Jason.encode!(%{
               "data" => [
                 %{"id" => "app1", "attributes" => %{"name" => "Demo", "bundleId" => "com.demo"}}
               ]
             })
         }}
      else
        Agent.update(calls, &(&1 + 1))

        {:ok,
         %{
           status: 200,
           headers: [],
           body: Jason.encode!(%{"data" => %{"id" => "ok1", "attributes" => %{}}})
         }}
      end
    end)

    ctx = tool_ctx(tenant, group, true)

    assert {:ok, _} =
             Account.connect(tenant, group, %{
               "issuer_id" => @issuer_id,
               "key_id" => @key_id,
               "private_key" => pem
             })

    write_cases = [
      {&AscTools.manage_review_submission/2, %{"action" => "submit", "submission_id" => "sub1"}},
      {&AscTools.manage_testflight_build/2, %{"action" => "expire", "build_id" => "bld1"}},
      {&AscTools.manage_beta_group/2, %{"action" => "delete", "beta_group_id" => "bg1"}},
      {&AscTools.manage_beta_testers/2,
       %{"action" => "invite", "app_id" => "app1", "email" => "beta@example.com"}},
      {&AscTools.reply_review/2, %{"review_id" => "rev1", "response_body" => "Thanks!"}},
      {&AscTools.manage_ci_build/2, %{"action" => "start", "workflow_id" => "wf1"}}
    ]

    for {fun, args} <- write_cases do
      assert {:tool_failure, _, "confirmation_required", _, _, _} = fun.(args, ctx)

      assert {:tool_failure, _, "confirmation_required", _, _, _} =
               fun.(Map.put(args, "user_confirmed", false), ctx)
    end

    assert Agent.get(calls, & &1) == 0

    # Passing user_confirmed: true reaches upstream
    assert json =
             AscTools.reply_review(
               %{"review_id" => "rev1", "response_body" => "Thanks!", "user_confirmed" => true},
               ctx
             )

    assert is_binary(json)
    assert Agent.get(calls, & &1) >= 1

    # asc.status strips low-level credential identifiers from the account map returned to the LLM
    status_payload = AscTools.status(%{}, ctx) |> Jason.decode!()
    assert status_payload["connected"] == true
    refute Map.has_key?(status_payload["account"], "key_id")
    refute Map.has_key?(status_payload["account"], "issuer_id")
    refute Map.has_key?(status_payload["account"], "binding_id")
  end
end
