defmodule SalixIM.SlackOnboardingTest do
  use SystemsClock.Case, async: false

  alias SalixIM.{ProviderConnects, ProviderHTTP, SlackChecks, SlackOnboarding}
  alias SalixIM.Provider.Slack.PersonalMessages
  alias SalixStore.{CasRecord, Ids, Keys, Repo}

  defmodule MockSlackAPI do
    @moduledoc false
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, opts) do
      conn = fetch_query_params(conn)
      {:ok, raw, conn} = read_body(conn)
      handler = Keyword.fetch!(opts, :handler)
      params = Map.merge(conn.query_params || %{}, parse_params(conn, raw))

      {status, resp_headers, body} =
        case handler.(conn.request_path, params) do
          {s, h, b} when is_list(h) -> {s, h, b}
          {s, b} -> {s, [], b}
        end

      conn =
        Enum.reduce(resp_headers, conn, fn {k, v}, acc ->
          put_resp_header(acc, k, v)
        end)

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(status, Jason.encode!(body))
    end

    defp parse_params(conn, raw) do
      case get_req_header(conn, "content-type") do
        ["application/json" <> _] ->
          case Jason.decode(raw) do
            {:ok, map} when is_map(map) -> map
            _ -> %{}
          end

        _ ->
          URI.decode_query(raw)
      end
    end
  end

  setup do
    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
    :ok = SalixStore.S3.Fake.reset()

    Repo.query!(
      "WITH _b AS (DELETE FROM slack_group_triage_batches), _c AS (DELETE FROM slack_group_triage_chats) DELETE FROM slack_group_triage_sources"
    )

    tenant_id = SalixAgent.TestSupport.new_tenant_id()
    group_id = Ids.new_group_id(tenant_id)

    router =
      SalixAgent.TestSupport.create_control_agent_in_group!(tenant_id, group_id, %{
        "role" => "router",
        "name" => "Router"
      })

    router_id = router["agent_id"]

    {:ok, _group} =
      CasRecord.update(Keys.ctl_group(group_id), fn existing ->
        existing = existing || %{}

        Map.merge(existing, %{
          "group_id" => group_id,
          "tenant_id" => tenant_id,
          "name" => "Onboarding Team",
          "router_agent_id" => router_id,
          "router_conversation_id" =>
            existing["router_conversation_id"] || Ids.new_conversation_id()
        })
      end)

    SalixAgent.LLM.Mock.script([{:final, "ack"}, {:final, "ack"}])

    {:ok, tenant_id: tenant_id, group_id: group_id, router_id: router_id}
  end

  defp start_mock_slack!(handler) do
    previous = SystemsRuntime.get_env(:salix_im, :slack_api_base_url)

    server =
      start_supervised!(
        {Bandit,
         plug: {MockSlackAPI, handler: handler}, ip: {127, 0, 0, 1}, port: 0, startup_log: false}
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
    SystemsRuntime.put_env(:salix_im, :slack_api_base_url, "http://127.0.0.1:#{port}/api")

    on_exit(fn ->
      if previous,
        do: SystemsRuntime.put_env(:salix_im, :slack_api_base_url, previous),
        else: SystemsRuntime.delete_env(:salix_im, :slack_api_base_url)
    end)
  end

  defp put_slack_connect(ctx, connect_id, overrides \\ %{}) do
    connect =
      Map.merge(
        %{
          "connect_id" => connect_id,
          "tenant_id" => ctx.tenant_id,
          "group_id" => ctx.group_id,
          "provider" => "slack",
          "app_name" => "Comma",
          "app_id" => "A01234567",
          "client_id" => "client_1",
          "client_secret" => "secret_1",
          "signing_secret" => "signing_1",
          "inbound_agent_id" => ctx.router_id,
          "bot_token" => "xoxb-test-token",
          "bot_id" => "B01BOT",
          "bot_user_id" => "U01BOT",
          "bot_username" => "comma",
          "workspace_id" => "T01WS",
          "workspace_name" => "Acme Workspace",
          "owner_user_id" => "U01INSTALLER",
          "oauth_completed_at" => 1_700_000_000_000,
          "connect_generation" => SalixStore.ULID.generate(),
          "triage_enabled" => false,
          "created_at" => 1,
          "updated_at" => 1
        },
        overrides
      )

    {:ok, _} = CasRecord.create(Keys.ctl_im_connect(ctx.group_id, connect_id), connect)
    connect
  end

  defp signed_member_joined_event(connect, channel_id, event_id) do
    envelope = %{
      "type" => "event_callback",
      "api_app_id" => connect["app_id"],
      "team_id" => connect["workspace_id"],
      "event_id" => event_id,
      "event" => %{
        "type" => "member_joined_channel",
        "user" => connect["bot_user_id"],
        "channel" => channel_id,
        "channel_type" => "C"
      }
    }

    raw_body = Jason.encode!(envelope)
    ts = Integer.to_string(SystemsClock.system_time(:second))
    base = "v0:" <> ts <> ":" <> raw_body

    sig =
      "v0=" <>
        (:crypto.mac(:hmac, :sha256, connect["signing_secret"], base)
         |> Base.encode16(case: :lower))

    headers = [{"x-slack-request-timestamp", ts}, {"x-slack-signature", sig}]
    {envelope, headers, raw_body}
  end

  describe "SlackChecks.bot_health/1" do
    test "walks up to 2 pages of users.conversations and preserves truncation on empty first page",
         ctx do
      put_slack_connect(ctx, "con_health_1")

      start_mock_slack!(fn
        "/api/auth.test", _params ->
          {200,
           %{
             "ok" => true,
             "bot_id" => "B01BOT",
             "user_id" => "U01BOT",
             "team_id" => "T01WS"
           }}

        "/api/users.conversations", %{"cursor" => "p2"} ->
          {200,
           %{
             "ok" => true,
             "channels" => [
               %{"id" => "C01ENG", "name" => "eng", "is_archived" => false}
             ],
             "response_metadata" => %{"next_cursor" => "p3_more"}
           }}

        "/api/users.conversations", _params ->
          {200,
           %{
             "ok" => true,
             "channels" => [],
             "response_metadata" => %{"next_cursor" => "p2"}
           }}
      end)

      assert {:ok, health} =
               SlackChecks.bot_health(%{
                 "tenant_id" => ctx.tenant_id,
                 "group_id" => ctx.group_id,
                 "connect_id" => "con_health_1"
               })

      assert health["token_live"] == true
      assert health["channels_joined"] == 1
      assert health["channels_truncated"] == true
    end

    test "returns :token_invalid on invalid_auth and :unavailable on HTTP 503", ctx do
      put_slack_connect(ctx, "con_health_bad")

      start_mock_slack!(fn
        "/api/auth.test", _params ->
          {200, %{"ok" => false, "error" => "invalid_auth"}}
      end)

      assert {:error, :token_invalid} =
               SlackChecks.bot_health(%{
                 "tenant_id" => ctx.tenant_id,
                 "group_id" => ctx.group_id,
                 "connect_id" => "con_health_bad"
               })

      put_slack_connect(ctx, "con_health_503")

      start_mock_slack!(fn
        "/api/auth.test", _params ->
          {503, %{"ok" => false, "error" => "service_unavailable"}}
      end)

      assert {:error, :unavailable} =
               SlackChecks.bot_health(%{
                 "tenant_id" => ctx.tenant_id,
                 "group_id" => ctx.group_id,
                 "connect_id" => "con_health_503"
               })
    end
  end

  describe "list_public_channels/1 and join_channels/1" do
    test "list_public_channels bounds pagination to 2 pages and returns projected fields", ctx do
      put_slack_connect(ctx, "con_pub_1")
      page_counter = :atomics.new(1, [])

      start_mock_slack!(fn
        "/api/conversations.list", params ->
          :atomics.add(page_counter, 1, 1)

          case params["cursor"] do
            nil ->
              {200,
               %{
                 "ok" => true,
                 "channels" => [
                   %{
                     "id" => "C01ENG",
                     "name" => "engineering",
                     "is_member" => false,
                     "num_members" => 42,
                     "is_ext_shared" => false,
                     "is_archived" => false
                   },
                   %{"id" => "C02ARCH", "name" => "old", "is_archived" => true}
                 ],
                 "response_metadata" => %{"next_cursor" => "cursor_page_2"}
               }}

            "cursor_page_2" ->
              {200,
               %{
                 "ok" => true,
                 "channels" => [
                   %{
                     "id" => "C03EXT",
                     "name" => "partner-shared",
                     "is_member" => true,
                     "num_members" => 12,
                     "is_ext_shared" => true,
                     "is_archived" => false
                   }
                 ],
                 "response_metadata" => %{"next_cursor" => "cursor_page_3_ignored"}
               }}
          end
      end)

      assert {:ok, result} =
               SlackOnboarding.list_public_channels(%{
                 "tenant_id" => ctx.tenant_id,
                 "group_id" => ctx.group_id,
                 "connect_id" => "con_pub_1"
               })

      assert :atomics.get(page_counter, 1) == 2
      assert result["truncated"] == true
      assert length(result["channels"]) == 2
    end

    test "join_channels rejects batches over 10 channels", ctx do
      put_slack_connect(ctx, "con_join_cap")
      eleven = Enum.map(1..11, &"C000000#{String.pad_leading(Integer.to_string(&1), 2, "0")}")

      assert {:error, :too_many_channels} =
               SlackOnboarding.join_channels(%{
                 "tenant_id" => ctx.tenant_id,
                 "group_id" => ctx.group_id,
                 "connect_id" => "con_join_cap",
                 "channel_ids" => eleven,
                 "enable_triage" => false
               })
    end

    test "suppression handles human invite bypass, single-use consumption, op_id fencing, ambiguous join retention, and 64-entry eviction",
         ctx do
      connect = put_slack_connect(ctx, "con_sup_edge")
      gen = connect["connect_generation"]

      # 1. Multi-op suppression: A writes op_a, B writes op_b then fails and deletes op_b -> op_a remains suppressed!
      assert :ok =
               ProviderConnects.put_slack_onboarding_join_suppression(
                 ctx.group_id,
                 "con_sup_edge",
                 "C01RACE",
                 gen,
                 "op_a"
               )

      assert :ok =
               ProviderConnects.put_slack_onboarding_join_suppression(
                 ctx.group_id,
                 "con_sup_edge",
                 "C01RACE",
                 gen,
                 "op_b"
               )

      assert :ok =
               ProviderConnects.delete_slack_onboarding_join_suppression(
                 ctx.group_id,
                 "con_sup_edge",
                 "C01RACE",
                 "op_b"
               )

      {:ok, after_b_del} =
        ProviderConnects.get_active_connect_by_id(ctx.group_id, "con_sup_edge", "slack")

      assert ProviderConnects.slack_onboarding_join_suppressed?(after_b_del, "C01RACE")

      # 2. Human /invite on the SAME channel bypasses suppression and actually enqueues greeting ({:ok, :accepted}).
      {human_env, _hdrs, _raw} = signed_member_joined_event(after_b_del, "C01RACE", "EvHuman")
      human_env = put_in(human_env, ["event", "inviter"], "U09HUMAN")
      human_raw = Jason.encode!(human_env)
      ts = Integer.to_string(SystemsClock.system_time(:second))

      sig =
        "v0=" <>
          (:crypto.mac(:hmac, :sha256, after_b_del["signing_secret"], "v0:#{ts}:#{human_raw}")
           |> Base.encode16(case: :lower))

      human_hdrs = [{"x-slack-request-timestamp", ts}, {"x-slack-signature", sig}]

      assert {:ok, :accepted} =
               ProviderHTTP.handle_slack_event(after_b_del, human_env, human_hdrs, human_raw)

      # 3. Same event_id delivered twice: 1st consumes suppression -> {:error, :ignored};
      # 2nd hits retained event receipt -> {:ok, :duplicate} (0 greetings!).
      {api_env1, api_hdrs1, api_raw1} =
        signed_member_joined_event(after_b_del, "C01RACE", "EvApiDup1")

      assert {:error, :ignored} =
               ProviderHTTP.handle_slack_event(after_b_del, api_env1, api_hdrs1, api_raw1)

      {:ok, after_consume} =
        ProviderConnects.get_active_connect_by_id(ctx.group_id, "con_sup_edge", "slack")

      refute ProviderConnects.slack_onboarding_join_suppressed?(after_consume, "C01RACE")

      assert {:ok, :duplicate} =
               ProviderHTTP.handle_slack_event(after_consume, api_env1, api_hdrs1, api_raw1)

      # 3b. consume_slack_onboarding_join_suppression returns {:error, :not_found} when connect missing (never falls through as not_suppressed).
      missing_connect =
        Map.merge(after_b_del, %{
          "connect_id" => "con_nonexistent_for_consume"
        })

      assert {:error, :not_found} =
               ProviderConnects.consume_slack_onboarding_join_suppression(
                 missing_connect,
                 "C01RACE"
               )

      # 4. Ambiguous HTTP 503 join error retains suppression marker.
      start_mock_slack!(fn
        "/api/conversations.join", %{"channel" => "C02AMBIG"} ->
          {503, %{"ok" => false, "error" => "service_unavailable"}}
      end)

      assert {:ok, %{"results" => [%{"channel_id" => "C02AMBIG", "ok" => false}]}} =
               SlackOnboarding.join_channels(%{
                 "tenant_id" => ctx.tenant_id,
                 "group_id" => ctx.group_id,
                 "connect_id" => "con_sup_edge",
                 "channel_ids" => ["C02AMBIG"],
                 "enable_triage" => false
               })

      {:ok, after_ambig} =
        ProviderConnects.get_active_connect_by_id(ctx.group_id, "con_sup_edge", "slack")

      assert ProviderConnects.slack_onboarding_join_suppressed?(after_ambig, "C02AMBIG")

      # 5. 65 entries evict oldest and cap map at 64.
      for i <- 1..65 do
        ch = "C65#{String.pad_leading(Integer.to_string(i), 3, "0")}"

        assert :ok =
                 ProviderConnects.put_slack_onboarding_join_suppression(
                   ctx.group_id,
                   "con_sup_edge",
                   ch,
                   gen,
                   "op_#{i}",
                   60_000 + i * 1_000
                 )
      end

      {:ok, capped} =
        ProviderConnects.get_active_connect_by_id(ctx.group_id, "con_sup_edge", "slack")

      assert map_size(capped["onboarding_join_suppressions"]) == 64
      refute Map.has_key?(capped["onboarding_join_suppressions"], "C65001")
      assert Map.has_key?(capped["onboarding_join_suppressions"], "C65065")
    end

    test "missing is_pending_ext_shared skips triage and GroupTriage.Admin is sole authority",
         ctx do
      # 1. Missing is_pending_ext_shared alone is treated as channel_sharing_unknown.
      put_slack_connect(ctx, "con_pending_missing")

      start_mock_slack!(fn
        "/api/conversations.join", %{"channel" => "C01P"} ->
          {200,
           %{
             "ok" => true,
             "channel" => %{
               "id" => "C01P",
               "name" => "eng",
               "is_shared" => false,
               "is_ext_shared" => false,
               "is_org_shared" => false
             }
           }}

        "/api/conversations.info", %{"channel" => "C01P"} ->
          {200,
           %{
             "ok" => true,
             "channel" => %{
               "id" => "C01P",
               "name" => "eng",
               "is_shared" => false,
               "is_ext_shared" => false,
               "is_org_shared" => false
             }
           }}
      end)

      assert {:ok, res} =
               SlackOnboarding.join_channels(%{
                 "tenant_id" => ctx.tenant_id,
                 "group_id" => ctx.group_id,
                 "connect_id" => "con_pending_missing",
                 "channel_ids" => ["C01P"],
                 "enable_triage" => true,
                 "updated_by" => "admin@example.com"
               })

      assert res["triage_enabled"] == false
      assert [%{"triage_skipped_reason" => "channel_sharing_unknown"}] = res["results"]

      # 2. Existing enabled chat + source disabled + set_source failure -> source stays disabled,
      # GroupTriage.Slack.observe_slack does not ingest messages, and triage_enabled returns false.
      disabled_src_connect = put_slack_connect(ctx, "con_src_disabled")

      assert {:ok, _chat} =
               SalixIM.GroupTriage.Admin.add_or_enable_chat(%{
                 tenant_id: ctx.tenant_id,
                 group_id: ctx.group_id,
                 connect_id: "con_src_disabled",
                 chat_id: "C01RB",
                 chat_name: "eng",
                 updated_by: "admin@example.com"
               })

      assert {:ok, %{enabled: false}} =
               SalixIM.GroupTriage.Admin.set_source(%{
                 tenant_id: ctx.tenant_id,
                 group_id: ctx.group_id,
                 connect_id: "con_src_disabled",
                 enabled: false,
                 updated_by: "admin@example.com"
               })

      # Remove bot_user_id so Admin.set_source(enabled: true) fails with :bot_identity_missing.
      {:ok, _} =
        CasRecord.update(Keys.ctl_im_connect(ctx.group_id, "con_src_disabled"), fn rec ->
          Map.put(rec, "bot_user_id", "")
        end)

      start_mock_slack!(fn
        "/api/conversations.join", %{"channel" => "C01RB"} ->
          {200,
           %{
             "ok" => true,
             "channel" => %{
               "id" => "C01RB",
               "name" => "eng",
               "is_shared" => false,
               "is_ext_shared" => false,
               "is_org_shared" => false,
               "is_pending_ext_shared" => false
             }
           }}
      end)

      assert {:ok, rb_res} =
               SlackOnboarding.join_channels(%{
                 "tenant_id" => ctx.tenant_id,
                 "group_id" => ctx.group_id,
                 "connect_id" => "con_src_disabled",
                 "channel_ids" => ["C01RB"],
                 "enable_triage" => true,
                 "updated_by" => "admin@example.com"
               })

      assert rb_res["triage_enabled"] == false
      assert [%{"triage_skipped_reason" => "triage_source_unavailable"}] = rb_res["results"]

      {:ok, sources} =
        SalixIM.GroupTriage.store("slack").list_group_sources(ctx.tenant_id, ctx.group_id)

      src = Enum.find(sources, &(&1.connect_id == "con_src_disabled"))
      assert src != nil and src.enabled == false

      # Verify GroupTriage.Slack.observe_slack does NOT ingest a message while source is disabled
      # (querying slack_group_triage_batches directly across all states including `collecting`).
      assert :ok =
               SalixIM.GroupTriage.Slack.observe_slack(disabled_src_connect, %{
                 "type" => "message",
                 "channel" => "C01RB",
                 "channel_type" => "channel",
                 "user" => "U09HUMAN",
                 "text" => "deploy failed on prod",
                 "ts" => "1700000001.000100"
               })

      assert [[0]] =
               Repo.query!(
                 "SELECT count(*) FROM slack_group_triage_batches WHERE tenant_id = $1 AND connect_id = $2 AND chat_id = $3",
                 [ctx.tenant_id, "con_src_disabled", "C01RB"]
               ).rows

      # Positive control: re-enable source and observe a new message ts -> 1 batch stored.
      {:ok, _} =
        CasRecord.update(Keys.ctl_im_connect(ctx.group_id, "con_src_disabled"), fn rec ->
          Map.put(rec, "bot_user_id", disabled_src_connect["bot_user_id"])
        end)

      assert {:ok, %{enabled: true}} =
               SalixIM.GroupTriage.Admin.set_source(%{
                 tenant_id: ctx.tenant_id,
                 group_id: ctx.group_id,
                 connect_id: "con_src_disabled",
                 enabled: true,
                 updated_by: "admin@example.com"
               })

      assert :ok =
               SalixIM.GroupTriage.Slack.observe_slack(disabled_src_connect, %{
                 "type" => "message",
                 "channel" => "C01RB",
                 "channel_type" => "channel",
                 "user" => "U09HUMAN",
                 "text" => "deploy failed on prod again",
                 "ts" => "1700000001.000200"
               })

      assert [[1]] =
               Repo.query!(
                 "SELECT count(*) FROM slack_group_triage_batches WHERE tenant_id = $1 AND connect_id = $2 AND chat_id = $3",
                 [ctx.tenant_id, "con_src_disabled", "C01RB"]
               ).rows

      # 3. Concurrent B already enabled GroupTriage source; A's set_source failure preserves source enabled=true!
      conc_connect = put_slack_connect(ctx, "con_triage_conc")

      assert {:ok, %{enabled: true}} =
               SalixIM.GroupTriage.Admin.set_source(%{
                 tenant_id: ctx.tenant_id,
                 group_id: ctx.group_id,
                 connect_id: "con_triage_conc",
                 enabled: true,
                 updated_by: "admin@example.com"
               })

      {:ok, _} =
        CasRecord.update(Keys.ctl_im_connect(ctx.group_id, "con_triage_conc"), fn rec ->
          Map.put(rec, "bot_user_id", "")
        end)

      assert {:ok, conc_res} =
               SlackOnboarding.join_channels(%{
                 "tenant_id" => ctx.tenant_id,
                 "group_id" => ctx.group_id,
                 "connect_id" => "con_triage_conc",
                 "channel_ids" => ["C01RB"],
                 "enable_triage" => true,
                 "updated_by" => "admin@example.com"
               })

      assert conc_res["triage_enabled"] == true

      {:ok, conc_sources} =
        SalixIM.GroupTriage.store("slack").list_group_sources(ctx.tenant_id, ctx.group_id)

      conc_src = Enum.find(conc_sources, &(&1.connect_id == "con_triage_conc"))
      assert conc_src != nil and conc_src.enabled == true

      # 4. Cross-generation Admin.set_source and Admin.add_or_enable_chat return :stale_connect_generation.
      assert {:error, :stale_connect_generation} =
               SalixIM.GroupTriage.Admin.set_source(%{
                 tenant_id: ctx.tenant_id,
                 group_id: ctx.group_id,
                 connect_id: conc_connect["connect_id"],
                 enabled: true,
                 updated_by: "admin@example.com",
                 expected_generation: "01STALEGEN0000000000000000"
               })

      assert {:error, :stale_connect_generation} =
               SalixIM.GroupTriage.Admin.add_or_enable_chat(%{
                 tenant_id: ctx.tenant_id,
                 group_id: ctx.group_id,
                 connect_id: conc_connect["connect_id"],
                 chat_id: "C01RB",
                 chat_name: "eng",
                 updated_by: "admin@example.com",
                 expected_generation: "01STALEGEN0000000000000000"
               })
    end

    test "join_channels verifies internal flags, gates triage, and suppresses greetings cross-replica",
         ctx do
      put_slack_connect(ctx, "con_join_ext_only")

      start_mock_slack!(fn
        "/api/conversations.join", %{"channel" => "C01EXT"} ->
          {200,
           %{
             "ok" => true,
             "channel" => %{
               "id" => "C01EXT",
               "name" => "partner",
               "is_shared" => true,
               "is_ext_shared" => true,
               "is_org_shared" => false
             }
           }}

        "/api/conversations.join", %{"channel" => "C02MISSING"} ->
          {200, %{"ok" => true, "channel" => %{"id" => "C02MISSING", "name" => "unknown-flags"}}}

        "/api/conversations.info", %{"channel" => "C02MISSING"} ->
          {200, %{"ok" => true, "channel" => %{"id" => "C02MISSING", "name" => "unknown-flags"}}}
      end)

      assert {:ok, ext_res} =
               SlackOnboarding.join_channels(%{
                 "tenant_id" => ctx.tenant_id,
                 "group_id" => ctx.group_id,
                 "connect_id" => "con_join_ext_only",
                 "channel_ids" => ["C01EXT", "C02MISSING"],
                 "enable_triage" => true,
                 "updated_by" => "admin@example.com"
               })

      # Neither channel is verified internal -> triage_enabled MUST stay false!
      assert ext_res["triage_enabled"] == false
      ext_by_id = Map.new(ext_res["results"], &{&1["channel_id"], &1})
      assert ext_by_id["C01EXT"]["triage_skipped_reason"] == "external_shared_channel"
      assert ext_by_id["C02MISSING"]["triage_skipped_reason"] == "channel_sharing_unknown"

      assert {:ok, ext_sources} =
               SalixIM.GroupTriage.store("slack").list_group_sources(ctx.tenant_id, ctx.group_id)

      refute Enum.any?(ext_sources, &(&1.connect_id == "con_join_ext_only" and &1.enabled))

      # Now test mixed batch: verified internal + external + failed join.
      put_slack_connect(ctx, "con_join_mix")

      start_mock_slack!(fn
        "/api/conversations.join", %{"channel" => "C01INT"} ->
          # Omit flags on join so conversations.info fallback is exercised.
          {200, %{"ok" => true, "channel" => %{"id" => "C01INT", "name" => "eng"}}}

        "/api/conversations.info", %{"channel" => "C01INT"} ->
          {200,
           %{
             "ok" => true,
             "channel" => %{
               "id" => "C01INT",
               "name" => "eng",
               "is_shared" => false,
               "is_ext_shared" => false,
               "is_org_shared" => false,
               "is_pending_ext_shared" => false
             }
           }}

        "/api/conversations.join", %{"channel" => "C02EXT"} ->
          {200,
           %{
             "ok" => true,
             "channel" => %{
               "id" => "C02EXT",
               "name" => "ext-partner",
               "is_shared" => true,
               "is_ext_shared" => true,
               "is_org_shared" => false
             }
           }}

        "/api/conversations.join", %{"channel" => "C03FAIL"} ->
          {200, %{"ok" => false, "error" => "channel_not_found"}}
      end)

      assert {:ok, res} =
               SlackOnboarding.join_channels(%{
                 "tenant_id" => ctx.tenant_id,
                 "group_id" => ctx.group_id,
                 "connect_id" => "con_join_mix",
                 "channel_ids" => ["C01INT", "C02EXT", "C03FAIL"],
                 "enable_triage" => true,
                 "updated_by" => "admin@example.com"
               })

      assert res["triage_enabled"] == true
      by_id = Map.new(res["results"], &{&1["channel_id"], &1})
      assert by_id["C01INT"]["triage_enabled"] == true
      assert by_id["C02EXT"]["triage_enabled"] == false
      assert by_id["C02EXT"]["triage_skipped_reason"] == "external_shared_channel"
      assert by_id["C03FAIL"]["ok"] == false

      assert {:ok, mix_sources} =
               SalixIM.GroupTriage.store("slack").list_group_sources(ctx.tenant_id, ctx.group_id)

      assert Enum.any?(mix_sources, &(&1.connect_id == "con_join_mix" and &1.enabled))

      assert {:ok, reloaded} =
               ProviderConnects.get_active_connect_by_id(ctx.group_id, "con_join_mix", "slack")

      # Cross-replica suppression lives on the connect record (no ETS).
      assert ProviderConnects.slack_onboarding_join_suppressed?(reloaded, "C01INT")
      # Failed join rolled back its suppression marker.
      refute ProviderConnects.slack_onboarding_join_suppressed?(reloaded, "C03FAIL")
      # Unrelated channel (normal user /invite) is NOT suppressed.
      refute ProviderConnects.slack_onboarding_join_suppressed?(reloaded, "C99INVITE")

      {sup_env, sup_hdrs, sup_raw} = signed_member_joined_event(reloaded, "C01INT", "Ev01SUP")

      assert {:error, :ignored} =
               ProviderHTTP.handle_slack_event(reloaded, sup_env, sup_hdrs, sup_raw)

      {inv_env, inv_hdrs, inv_raw} = signed_member_joined_event(reloaded, "C99INVITE", "Ev02INV")

      # Normal /invite is NOT suppressed by batch-join suppression (proceeds past suppression).
      refute match?(
               {:error, :ignored},
               ProviderHTTP.handle_slack_event(reloaded, inv_env, inv_hdrs, inv_raw)
             )
    end
  end

  describe "dispatch_oauth_welcome/2" do
    test "enforces full workspace-member check and leaves unknown lookup retryable",
         ctx do
      put_slack_connect(ctx, "con_welcome_member", %{"owner_user_id" => "U01GUEST"})

      start_mock_slack!(fn
        "/api/users.info", %{"user" => "U01GUEST"} ->
          {200,
           %{
             "ok" => true,
             "user" => %{
               "id" => "U01GUEST",
               "team_id" => "T01WS",
               "is_restricted" => true,
               "is_bot" => false
             }
           }}

        "/api/users.info", %{"user" => "U02STRANGER"} ->
          {200,
           %{
             "ok" => true,
             "user" => %{
               "id" => "U02STRANGER",
               "team_id" => "T99OTHER",
               "is_stranger" => true
             }
           }}

        "/api/users.info", %{"user" => "U03TEMPERR"} ->
          {503, %{"ok" => false, "error" => "service_unavailable"}}
      end)

      sent_log = Agent.start_link(fn -> [] end) |> elem(1)

      send_dm = fn _t, _c, u, _txt, _b, _o ->
        Agent.update(sent_log, &[u | &1])
        {:ok, %{"ts" => "1"}}
      end

      # Guest is rejected.
      assert {:ok, %{sent: [], failed: []}} =
               SlackOnboarding.dispatch_oauth_welcome(
                 %{"group_id" => ctx.group_id, "connect_id" => "con_welcome_member"},
                 send_dm_fn: send_dm
               )

      assert Agent.get(sent_log, & &1) == []

      # Stranger from another workspace is rejected.
      put_slack_connect(ctx, "con_welcome_stranger", %{"owner_user_id" => "U02STRANGER"})

      assert {:ok, %{sent: [], failed: []}} =
               SlackOnboarding.dispatch_oauth_welcome(
                 %{"group_id" => ctx.group_id, "connect_id" => "con_welcome_stranger"},
                 send_dm_fn: send_dm
               )

      assert Agent.get(sent_log, & &1) == []

      # Transient users.info error returns identity_unknown failure and does NOT mark sent.
      put_slack_connect(ctx, "con_welcome_err", %{"owner_user_id" => "U03TEMPERR"})

      assert {:ok, %{sent: [], failed: [{"U03TEMPERR", {:identity_unknown, _}}]}} =
               SlackOnboarding.dispatch_oauth_welcome(
                 %{"group_id" => ctx.group_id, "connect_id" => "con_welcome_err"},
                 send_dm_fn: send_dm
               )

      assert {:ok, err_rec} =
               ProviderConnects.get_active_connect_by_id(ctx.group_id, "con_welcome_err", "slack")

      assert err_rec["onboarding_welcome_receipts"] in [nil, %{}]
    end

    test "retries definite failure, reconciles ambiguous delivery, and fences concurrent sends",
         ctx do
      put_slack_connect(ctx, "con_welcome_state", %{"owner_user_id" => "U01OWNER"})
      calls = :atomics.new(1, [])

      # 1. Definite failure -> settles failed_definite -> next call retries after next_retry_at and succeeds.
      fail_then_ok = fn _t, _c, _u, _txt, _b, _o ->
        if :atomics.add_get(calls, 1, 1) == 1 do
          {:error, {:retry_after, 1_000, "rate_limited"}}
        else
          {:ok, %{"channel" => "D01", "ts" => "1700000000.000100"}}
        end
      end

      t_start = 1_700_000_000_000

      assert {:ok, %{sent: [], failed: [{"U01OWNER", {:retry_after, 1_000, "rate_limited"}}]}} =
               SlackOnboarding.dispatch_oauth_welcome(
                 %{"group_id" => ctx.group_id, "connect_id" => "con_welcome_state"},
                 now_ms: t_start,
                 send_dm_fn: fail_then_ok,
                 recipient_check_fn: fn _c, _u -> {:ok, :eligible} end
               )

      assert {:ok, %{sent: [{"U01OWNER", :business_lead_welcome}]}} =
               SlackOnboarding.dispatch_oauth_welcome(
                 %{"group_id" => ctx.group_id, "connect_id" => "con_welcome_state"},
                 now_ms: t_start + 1_500,
                 send_dm_fn: fail_then_ok,
                 recipient_check_fn: fn _c, _u -> {:ok, :eligible} end
               )

      assert {:ok, %{sent: [], skipped: [{"U01OWNER", :already_sent}]}} =
               SlackOnboarding.dispatch_oauth_welcome(
                 %{"group_id" => ctx.group_id, "connect_id" => "con_welcome_state"},
                 now_ms: t_start + 2_000,
                 send_dm_fn: fail_then_ok,
                 recipient_check_fn: fn _c, _u -> {:ok, :eligible} end
               )

      # 1b. Bounded auto-retry helper respects Retry-After with virtual clock and succeeds with zero sleep.
      put_slack_connect(ctx, "con_welcome_auto", %{"owner_user_id" => "U01AUTO"})
      auto_calls = :atomics.new(1, [])
      vclock = :atomics.new(1, [])
      :atomics.put(vclock, 1, t_start)
      delays_agent = Agent.start_link(fn -> [] end) |> elem(1)

      assert {:ok, %{sent: [{"U01AUTO", :business_lead_welcome}], failed: []}} =
               SlackOnboarding.run_welcome_with_bounded_retries(
                 %{"group_id" => ctx.group_id, "connect_id" => "con_welcome_auto"},
                 now_ms: fn -> :atomics.get(vclock, 1) end,
                 send_dm_fn: fn _t, _c, _u, _txt, _b, _o ->
                   if :atomics.add_get(auto_calls, 1, 1) == 1,
                     do: {:error, {:retry_after, 4_000, "rate_limited"}},
                     else: {:ok, %{"channel" => "D01", "ts" => "1700000000.000200"}}
                 end,
                 recipient_check_fn: fn _c, _u -> {:ok, :eligible} end,
                 retry_delay_fn: fn ms ->
                   Agent.update(delays_agent, &[ms | &1])
                   :atomics.add(vclock, 1, ms)
                 end
               )

      assert Agent.get(delays_agent, & &1) == [4_000]

      # 1b-2. Single run_welcome_with_bounded_retries call: request takes 10s then returns 60s 429;
      # next_retry_at MUST be anchored to response completion time (t0 + 70_000, not t0 + 60_000),
      # and after virtual clock advances 60s via retry_delay_fn it auto-recovers and delivers 1 DM.
      put_slack_connect(ctx, "con_welcome_60s", %{"owner_user_id" => "U0160S"})
      rl_calls = :atomics.new(1, [])
      rl_clock = :atomics.new(1, [])
      :atomics.put(rl_clock, 1, t_start)
      observed_retry_at = Agent.start_link(fn -> nil end) |> elem(1)
      rl_delays = Agent.start_link(fn -> [] end) |> elem(1)

      rl_sender = fn _t, _c, _u, _txt, _b, _o ->
        if :atomics.add_get(rl_calls, 1, 1) == 1 do
          # Simulate 10s in-flight request duration before receiving 60s 429.
          :atomics.add(rl_clock, 1, 10_000)
          {:error, {:retry_after, 60_000, "rate_limited"}}
        else
          {:ok, %{"channel" => "D60", "ts" => "1700000000.000600"}}
        end
      end

      assert {:ok, %{sent: [{"U0160S", :business_lead_welcome}], failed: []}} =
               SlackOnboarding.run_welcome_with_bounded_retries(
                 %{"group_id" => ctx.group_id, "connect_id" => "con_welcome_60s"},
                 now_ms: fn -> :atomics.get(rl_clock, 1) end,
                 send_dm_fn: rl_sender,
                 recipient_check_fn: fn _c, _u -> {:ok, :eligible} end,
                 retry_delay_fn: fn ms ->
                   {:ok, rec} =
                     ProviderConnects.get_active_connect_by_id(
                       ctx.group_id,
                       "con_welcome_60s",
                       "slack"
                     )

                   next_at =
                     get_in(rec, [
                       "onboarding_welcome_receipts",
                       "T01WS:U0160S:onboarding_welcome_v1",
                       "next_retry_at"
                     ])

                   Agent.update(observed_retry_at, fn _ -> next_at end)
                   Agent.update(rl_delays, &[ms | &1])
                   :atomics.add(rl_clock, 1, ms)
                 end
               )

      assert Agent.get(observed_retry_at, & &1) == t_start + 70_000
      assert Agent.get(rl_delays, & &1) == [60_000]
      assert :atomics.get(rl_calls, 1) == 2

      # 1b-2b. Single run_welcome_with_bounded_retries call: users.lookupByEmail returns HTTP 429
      # Retry-After: 60 -> waits 60s via retry_delay_fn and auto-recovers to deliver 1 DM.
      put_slack_connect(ctx, "con_welcome_email_429", %{
        "owner_user_id" => "U01LEAD429",
        "initiator_email" => "lead429@example.com"
      })

      email_429_calls = :atomics.new(1, [])
      email_429_delays = Agent.start_link(fn -> [] end) |> elem(1)

      start_mock_slack!(fn
        "/api/users.lookupByEmail", %{"email" => "lead429@example.com"} ->
          if :atomics.add_get(email_429_calls, 1, 1) == 1 do
            {429, [{"retry-after", "60"}], %{"ok" => false, "error" => "ratelimited"}}
          else
            {200, %{"ok" => true, "user" => %{"id" => "U01LEAD429"}}}
          end
      end)

      assert {:ok, %{sent: [{"U01LEAD429", :business_lead_welcome}], failed: []}} =
               SlackOnboarding.run_welcome_with_bounded_retries(
                 %{"group_id" => ctx.group_id, "connect_id" => "con_welcome_email_429"},
                 recipient_check_fn: fn _c, _u -> {:ok, :eligible} end,
                 send_dm_fn: fn _t, _c, _u, _txt, _b, _o ->
                   {:ok, %{"channel" => "D429", "ts" => "1700000000.000429"}}
                 end,
                 retry_delay_fn: fn ms -> Agent.update(email_429_delays, &[ms | &1]) end
               )

      assert Agent.get(email_429_delays, & &1) == [60_000]
      assert :atomics.get(email_429_calls, 1) == 2

      # 1b-3. Business lead users.info transient failure does NOT degrade to sending business welcome to IT installer.
      put_slack_connect(ctx, "con_welcome_lead_err", %{
        "owner_user_id" => "U01ITOK",
        "initiator_email" => "lead@example.com"
      })

      lead_err_sends = :atomics.new(1, [])

      assert {:ok,
              %{sent: [], failed: [{"U02LEADERR", {:identity_unknown, "service_unavailable"}}]}} =
               SlackOnboarding.dispatch_oauth_welcome(
                 %{"group_id" => ctx.group_id, "connect_id" => "con_welcome_lead_err"},
                 email_lookup_fn: fn _c, "lead@example.com" -> {:ok, "U02LEADERR"} end,
                 recipient_check_fn: fn
                   _c, "U01ITOK" -> {:ok, :eligible}
                   _c, "U02LEADERR" -> {:error, "service_unavailable"}
                 end,
                 send_dm_fn: fn _t, _c, _u, _txt, _b, _o ->
                   :atomics.add(lead_err_sends, 1, 1)
                   {:ok, %{"channel" => "D01", "ts" => "1.1"}}
                 end
               )

      assert :atomics.get(lead_err_sends, 1) == 0

      # 1c. Transient users.lookupByEmail error does NOT silently fall back to installer.
      put_slack_connect(ctx, "con_welcome_email_err", %{
        "owner_user_id" => "U01IT",
        "initiator_email" => "lead@example.com"
      })

      start_mock_slack!(fn
        "/api/users.lookupByEmail", _params ->
          {503, %{"ok" => false, "error" => "service_unavailable"}}
      end)

      email_err_sends = :atomics.new(1, [])

      assert {:ok, %{sent: [], failed: [{"lead@example.com", {:email_lookup_failed, _}}]}} =
               SlackOnboarding.dispatch_oauth_welcome(
                 %{"group_id" => ctx.group_id, "connect_id" => "con_welcome_email_err"},
                 send_dm_fn: fn _t, _c, _u, _txt, _b, _o ->
                   :atomics.add(email_err_sends, 1, 1)
                   {:ok, %{"channel" => "D01", "ts" => "1.1"}}
                 end,
                 recipient_check_fn: fn _c, _u -> {:ok, :eligible} end
               )

      assert :atomics.get(email_err_sends, 1) == 0

      # 2. Ambiguous failure -> next call reconciles via conversations.history (find_delivery_message) and does NOT post twice.
      put_slack_connect(ctx, "con_welcome_ambig", %{"owner_user_id" => "U02AMBIG"})

      expected_op_ref =
        PersonalMessages.operation_ref("onboarding_welcome_v1:con_welcome_ambig:T01WS:U02AMBIG")

      start_mock_slack!(fn
        "/api/conversations.open", %{"users" => "U02AMBIG"} ->
          {200, %{"ok" => true, "channel" => %{"id" => "D02AMBIG"}}}

        "/api/conversations.history", %{"channel" => "D02AMBIG"} ->
          {200,
           %{
             "ok" => true,
             "messages" => [
               %{
                 "ts" => "1700000000.000777",
                 "metadata" => %{
                   "event_type" => "comma_delivery",
                   "event_payload" => %{"operation_ref" => expected_op_ref}
                 }
               }
             ]
           }}
      end)

      ambig_send_count = :atomics.new(1, [])

      ambig_sender = fn _t, _c, _u, _txt, _b, _o ->
        :atomics.add(ambig_send_count, 1, 1)
        {:error, {:ambiguous, "timeout"}}
      end

      assert {:ok, %{failed: [{"U02AMBIG", {:ambiguous, "timeout"}}]}} =
               SlackOnboarding.dispatch_oauth_welcome(
                 %{"group_id" => ctx.group_id, "connect_id" => "con_welcome_ambig"},
                 send_dm_fn: ambig_sender,
                 recipient_check_fn: fn _c, _u -> {:ok, :eligible} end
               )

      assert :atomics.get(ambig_send_count, 1) == 1

      # Retry reconciles via real find_delivery_message against mock Slack history -> marks sent, 0 extra posts!
      assert {:ok, %{sent: [], skipped: [{"U02AMBIG", :already_sent}]}} =
               SlackOnboarding.dispatch_oauth_welcome(
                 %{"group_id" => ctx.group_id, "connect_id" => "con_welcome_ambig"},
                 now_ms: SystemsClock.system_time(:millisecond) + 10_000,
                 send_dm_fn: ambig_sender,
                 recipient_check_fn: fn _c, _u -> {:ok, :eligible} end
               )

      assert :atomics.get(ambig_send_count, 1) == 1

      # 2b. Truncated DM history (3 pages exhausted with next_cursor still non-empty) stays ambiguous and NEVER double-sends.
      put_slack_connect(ctx, "con_welcome_trunc", %{"owner_user_id" => "U02TRUNC"})

      start_mock_slack!(fn
        "/api/conversations.open", %{"users" => "U02TRUNC"} ->
          {200, %{"ok" => true, "channel" => %{"id" => "D02TRUNC"}}}

        "/api/conversations.history", %{"channel" => "D02TRUNC"} ->
          {200,
           %{
             "ok" => true,
             "messages" => [%{"ts" => "1700000000.000101", "text" => "unrelated"}],
             "response_metadata" => %{"next_cursor" => "more_pages"}
           }}
      end)

      trunc_sends = :atomics.new(1, [])

      assert {:ok, %{failed: [{"U02TRUNC", {:ambiguous, "timeout"}}]}} =
               SlackOnboarding.dispatch_oauth_welcome(
                 %{"group_id" => ctx.group_id, "connect_id" => "con_welcome_trunc"},
                 send_dm_fn: fn _t, _c, _u, _txt, _b, _o ->
                   :atomics.add(trunc_sends, 1, 1)
                   {:error, {:ambiguous, "timeout"}}
                 end,
                 recipient_check_fn: fn _c, _u -> {:ok, :eligible} end
               )

      assert {:ok, %{sent: [], failed: [{"U02TRUNC", {:ambiguous, :history_truncated}}]}} =
               SlackOnboarding.dispatch_oauth_welcome(
                 %{"group_id" => ctx.group_id, "connect_id" => "con_welcome_trunc"},
                 now_ms: SystemsClock.system_time(:millisecond) + 10_000,
                 send_dm_fn: fn _t, _c, _u, _txt, _b, _o ->
                   :atomics.add(trunc_sends, 1, 1)
                   {:ok, %{"channel" => "D02TRUNC", "ts" => "1.9"}}
                 end,
                 recipient_check_fn: fn _c, _u -> {:ok, :eligible} end
               )

      assert :atomics.get(trunc_sends, 1) == 1

      # 2c. Lease expiry takeover: worker B takes over after 120s lease and settles sent;
      # worker A's late failure gets :stale_claim and NEVER overwrites sent.
      lease_connect =
        put_slack_connect(ctx, "con_welcome_lease", %{"owner_user_id" => "U02LEASE"})

      gen = lease_connect["connect_generation"]
      rkey = "T01WS:U02LEASE:onboarding_welcome_v1"
      t0 = 1_700_000_000_000

      assert {:ok, {:send, %{"claim_id" => claim_a}}} =
               ProviderConnects.claim_slack_onboarding_welcome_receipt(
                 ctx.group_id,
                 "con_welcome_lease",
                 gen,
                 rkey,
                 "op_lease_1",
                 lease_ms: 120_000,
                 now_ms: t0
               )

      # Still within 120s lease -> rejected as :in_flight.
      assert {:error, :in_flight} =
               ProviderConnects.claim_slack_onboarding_welcome_receipt(
                 ctx.group_id,
                 "con_welcome_lease",
                 gen,
                 rkey,
                 "op_lease_1",
                 lease_ms: 120_000,
                 now_ms: t0 + 60_000
               )

      # Past 120s lease -> worker B takes over for reconciliation.
      assert {:ok, {:reconcile, %{"claim_id" => claim_b}}} =
               ProviderConnects.claim_slack_onboarding_welcome_receipt(
                 ctx.group_id,
                 "con_welcome_lease",
                 gen,
                 rkey,
                 "op_lease_1",
                 lease_ms: 120_000,
                 now_ms: t0 + 125_000
               )

      assert claim_b != claim_a

      assert :ok =
               ProviderConnects.settle_slack_onboarding_welcome_receipt(
                 ctx.group_id,
                 "con_welcome_lease",
                 gen,
                 rkey,
                 claim_b,
                 {:sent, "1700000000.000999", "D02LEASE"}
               )

      # Worker A's stale failure cannot overwrite sent.
      assert {:error, :stale_claim} =
               ProviderConnects.settle_slack_onboarding_welcome_receipt(
                 ctx.group_id,
                 "con_welcome_lease",
                 gen,
                 rkey,
                 claim_a,
                 {:failed_definite, "late_error", nil}
               )

      {:ok, lease_reloaded} =
        ProviderConnects.get_active_connect_by_id(ctx.group_id, "con_welcome_lease", "slack")

      assert get_in(lease_reloaded, ["onboarding_welcome_receipts", rkey, "status"]) == "sent"

      # 2d. Post-reconciliation resend counts against max_attempts.
      reconcile_cap = put_slack_connect(ctx, "con_welcome_rcap", %{"owner_user_id" => "U02RCAP"})
      rcap_gen = reconcile_cap["connect_generation"]
      rcap_key = "T01WS:U02RCAP:onboarding_welcome_v1"

      assert {:ok, {:send, %{"claim_id" => c1}}} =
               ProviderConnects.claim_slack_onboarding_welcome_receipt(
                 ctx.group_id,
                 "con_welcome_rcap",
                 rcap_gen,
                 rcap_key,
                 "op_rcap",
                 max_attempts: 1
               )

      assert :ok =
               ProviderConnects.settle_slack_onboarding_welcome_receipt(
                 ctx.group_id,
                 "con_welcome_rcap",
                 rcap_gen,
                 rcap_key,
                 c1,
                 {:ambiguous, "D02RCAP", "timeout", nil}
               )

      # Reconcile finds :not_found, but max_attempts: 1 is already reached -> skips resend!
      rcap_sends = :atomics.new(1, [])

      assert {:ok, %{sent: [], skipped: [{"U02RCAP", :max_attempts_reached}]}} =
               SlackOnboarding.dispatch_oauth_welcome(
                 %{"group_id" => ctx.group_id, "connect_id" => "con_welcome_rcap"},
                 max_attempts: 1,
                 reconcile_fn: fn _c, _u, _op, _entry -> :not_found end,
                 send_dm_fn: fn _t, _c, _u, _txt, _b, _o ->
                   :atomics.add(rcap_sends, 1, 1)
                   {:ok, %{"ts" => "1.1"}}
                 end,
                 recipient_check_fn: fn _c, _u -> {:ok, :eligible} end
               )

      assert :atomics.get(rcap_sends, 1) == 0

      # 2e. Pre-POST CAS sending fence sunk inside post_direct_surface (after conversations.open,
      # right before write_slack_message): A stalls INSIDE conversations.open past 120s lease,
      # B takes over and posts -> sent; when A returns from conversations.open, before_write_fn
      # hits :stale_claim BEFORE chat.postMessage, keeping raw chat.postMessage HTTP POSTs == 1.
      put_slack_connect(ctx, "con_welcome_prefence", %{"owner_user_id" => "U02FENCE"})
      http_posts = :atomics.new(1, [])
      open_calls = :atomics.new(1, [])
      t_fence = 1_700_000_000_000
      fence_clock = :atomics.new(1, [])
      :atomics.put(fence_clock, 1, t_fence)

      start_mock_slack!(fn
        "/api/users.info", %{"user" => "U02FENCE"} ->
          {200,
           %{
             "ok" => true,
             "user" => %{
               "id" => "U02FENCE",
               "team_id" => "T01WS",
               "is_bot" => false,
               "is_app_user" => false,
               "deleted" => false
             }
           }}

        "/api/conversations.open", %{"users" => "U02FENCE"} ->
          if :atomics.add_get(open_calls, 1, 1) == 1 do
            # Worker A stalls inside conversations.open past 120s lease; Worker B takes over and posts.
            :atomics.put(fence_clock, 1, t_fence + 125_000)

            assert {:ok, %{sent: [{"U02FENCE", :business_lead_welcome}]}} =
                     SlackOnboarding.dispatch_oauth_welcome(
                       %{"group_id" => ctx.group_id, "connect_id" => "con_welcome_prefence"},
                       now_ms: fn -> :atomics.get(fence_clock, 1) end,
                       lease_ms: 120_000
                     )
          end

          {200, %{"ok" => true, "channel" => %{"id" => "D02FENCE"}}}

        "/api/conversations.history", %{"channel" => "D02FENCE"} ->
          {200, %{"ok" => true, "messages" => [], "response_metadata" => %{"next_cursor" => ""}}}

        "/api/chat.postMessage", _params ->
          :atomics.add(http_posts, 1, 1)
          {200, %{"ok" => true, "channel" => "D02FENCE", "ts" => "1700000000.000888"}}
      end)

      assert {:ok, %{sent: [], skipped: [{"U02FENCE", :stale_claim}]}} =
               SlackOnboarding.dispatch_oauth_welcome(
                 %{"group_id" => ctx.group_id, "connect_id" => "con_welcome_prefence"},
                 now_ms: fn -> :atomics.get(fence_clock, 1) end,
                 lease_ms: 120_000
               )

      assert :atomics.get(http_posts, 1) == 1

      # 2f. Expired "sending" receipt (past sending_at + 120s) is locked to reconcile_only:
      # when DM history is empty, takeover stays ambiguous and NEVER double-sends.
      sending_exp =
        put_slack_connect(ctx, "con_welcome_send_exp", %{"owner_user_id" => "U02SEXP"})

      sexp_gen = sending_exp["connect_generation"]
      sexp_key = "T01WS:U02SEXP:onboarding_welcome_v1"

      assert {:ok, {:send, %{"claim_id" => sexp_c1}}} =
               ProviderConnects.claim_slack_onboarding_welcome_receipt(
                 ctx.group_id,
                 "con_welcome_send_exp",
                 sexp_gen,
                 sexp_key,
                 "op_sexp_1",
                 lease_ms: 120_000,
                 now_ms: t_fence
               )

      assert :ok =
               ProviderConnects.confirm_slack_onboarding_welcome_sending(
                 ctx.group_id,
                 "con_welcome_send_exp",
                 sexp_gen,
                 sexp_key,
                 sexp_c1,
                 lease_ms: 120_000,
                 channel_id: "D02SEXP",
                 now_ms: t_fence + 50_000
               )

      # At t_fence + 150_000 (past claimed_at+120s, but within sending_at+120s = t_fence+170_000): still :in_flight!
      assert {:error, :in_flight} =
               ProviderConnects.claim_slack_onboarding_welcome_receipt(
                 ctx.group_id,
                 "con_welcome_send_exp",
                 sexp_gen,
                 sexp_key,
                 "op_sexp_1",
                 lease_ms: 120_000,
                 now_ms: t_fence + 150_000
               )

      # Past sending_at + 120s (t_fence + 175_000): takeover is reconcile_only; empty history stays ambiguous (0 POSTs).
      sexp_posts = :atomics.new(1, [])

      assert {:ok,
              %{sent: [], failed: [{"U02SEXP", {:ambiguous, :sending_lease_expired_unconfirmed}}]}} =
               SlackOnboarding.dispatch_oauth_welcome(
                 %{"group_id" => ctx.group_id, "connect_id" => "con_welcome_send_exp"},
                 now_ms: t_fence + 175_000,
                 lease_ms: 120_000,
                 reconcile_fn: fn _c, _u, _op, _entry -> :not_found end,
                 send_dm_fn: fn _t, _c, _u, _txt, _b, _o ->
                   :atomics.add(sexp_posts, 1, 1)
                   {:ok, %{"channel" => "D02SEXP", "ts" => "1.9"}}
                 end,
                 recipient_check_fn: fn _c, _u -> {:ok, :eligible} end
               )

      assert :atomics.get(sexp_posts, 1) == 0

      {:ok, sexp_reloaded} =
        ProviderConnects.get_active_connect_by_id(ctx.group_id, "con_welcome_send_exp", "slack")

      assert get_in(sexp_reloaded, ["onboarding_welcome_receipts", sexp_key, "status"]) ==
               "ambiguous"

      assert get_in(sexp_reloaded, ["onboarding_welcome_receipts", sexp_key, "reconcile_only"]) ==
               true

      # 2g. Real Bandit post_direct_surface (with before_write_fn): chat.postMessage returns HTTP 504
      # after entering "sending" -> settles ambiguous with reconcile_only: true; 1st history poll
      # returns empty (0 extra POSTs); 2nd history poll returns matching operation_ref -> settles sent.
      put_slack_connect(ctx, "con_welcome_504", %{"owner_user_id" => "U02504"})

      op_ref_504 =
        PersonalMessages.operation_ref("onboarding_welcome_v1:con_welcome_504:T01WS:U02504")

      posts_504 = :atomics.new(1, [])
      hist_504 = :atomics.new(1, [])
      clock_504 = :atomics.new(1, [])
      :atomics.put(clock_504, 1, t_fence)

      start_mock_slack!(fn
        "/api/users.info", %{"user" => "U02504"} ->
          {200,
           %{
             "ok" => true,
             "user" => %{
               "id" => "U02504",
               "team_id" => "T01WS",
               "is_bot" => false,
               "is_app_user" => false,
               "deleted" => false
             }
           }}

        "/api/conversations.open", %{"users" => "U02504"} ->
          {200, %{"ok" => true, "channel" => %{"id" => "D02504"}}}

        "/api/chat.postMessage", _params ->
          :atomics.add(posts_504, 1, 1)
          {504, %{"ok" => false, "error" => "gateway_timeout"}}

        "/api/conversations.history", %{"channel" => "D02504"} ->
          if :atomics.add_get(hist_504, 1, 1) == 1 do
            {200,
             %{"ok" => true, "messages" => [], "response_metadata" => %{"next_cursor" => ""}}}
          else
            {200,
             %{
               "ok" => true,
               "messages" => [
                 %{
                   "ts" => "1700000000.000504",
                   "metadata" => %{
                     "event_type" => "comma_delivery",
                     "event_payload" => %{"operation_ref" => op_ref_504}
                   }
                 }
               ],
               "response_metadata" => %{"next_cursor" => ""}
             }}
          end
      end)

      assert {:ok, %{sent: [], skipped: [{"U02504", :already_sent}], failed: []}} =
               SlackOnboarding.run_welcome_with_bounded_retries(
                 %{"group_id" => ctx.group_id, "connect_id" => "con_welcome_504"},
                 now_ms: fn -> :atomics.get(clock_504, 1) end,
                 retry_delay_fn: fn ms -> :atomics.add(clock_504, 1, ms) end
               )

      assert :atomics.get(posts_504, 1) == 1
      assert :atomics.get(hist_504, 1) == 2

      {:ok, rec_504} =
        ProviderConnects.get_active_connect_by_id(ctx.group_id, "con_welcome_504", "slack")

      assert get_in(rec_504, [
               "onboarding_welcome_receipts",
               "T01WS:U02504:onboarding_welcome_v1",
               "status"
             ]) == "sent"

      # 3. Concurrent callers: while attempt #1 holds the CAS in_flight lease,
      # attempt #2 deterministically observes :in_flight and does NOT post.
      put_slack_connect(ctx, "con_welcome_race", %{"owner_user_id" => "U03RACE"})
      race_sends = :atomics.new(1, [])

      second_result_holder = Agent.start_link(fn -> nil end) |> elem(1)

      assert {:ok, %{sent: [{"U03RACE", :business_lead_welcome}]}} =
               SlackOnboarding.dispatch_oauth_welcome(
                 %{"group_id" => ctx.group_id, "connect_id" => "con_welcome_race"},
                 send_dm_fn: fn _t, _c, _u, _txt, _b, _o ->
                   :atomics.add(race_sends, 1, 1)

                   second_res =
                     SlackOnboarding.dispatch_oauth_welcome(
                       %{"group_id" => ctx.group_id, "connect_id" => "con_welcome_race"},
                       send_dm_fn: fn _t2, _c2, _u2, _txt2, _b2, _o2 ->
                         :atomics.add(race_sends, 1, 1)
                         {:ok, %{"channel" => "D03", "ts" => "1.4"}}
                       end,
                       recipient_check_fn: fn _c, _u -> {:ok, :eligible} end
                     )

                   Agent.update(second_result_holder, fn _ -> second_res end)
                   {:ok, %{"channel" => "D03", "ts" => "1.3"}}
                 end,
                 recipient_check_fn: fn _c, _u -> {:ok, :eligible} end
               )

      assert {:ok, %{sent: [], skipped: [{"U03RACE", :in_flight}]}} =
               Agent.get(second_result_holder, & &1)

      assert :atomics.get(race_sends, 1) == 1
    end

    test "dual-persona sends IT confirmation and lead welcome, and deduplicates same person",
         ctx do
      put_slack_connect(ctx, "con_welcome_dual", %{
        "owner_user_id" => "U01ITADMIN",
        "initiator_email" => "lead@example.com"
      })

      sent_log = Agent.start_link(fn -> [] end) |> elem(1)

      send_dm = fn _t, _c, user_id, text, _blocks, _opts ->
        Agent.update(sent_log, &[{user_id, text} | &1])
        {:ok, %{"channel" => "D01", "ts" => "1.1"}}
      end

      assert {:ok,
              %{
                sent: [
                  {"U01ITADMIN", :installer_confirmation},
                  {"U02BIZLEAD", :business_lead_welcome}
                ]
              }} =
               SlackOnboarding.dispatch_oauth_welcome(
                 %{"group_id" => ctx.group_id, "connect_id" => "con_welcome_dual"},
                 send_dm_fn: send_dm,
                 email_lookup_fn: fn _c, "lead@example.com" -> {:ok, "U02BIZLEAD"} end,
                 recipient_check_fn: fn _c, _u -> {:ok, :eligible} end
               )

      by_user = Map.new(Agent.get(sent_log, & &1))
      assert by_user["U01ITADMIN"] == "Comma is now connected to Acme Workspace."
      assert by_user["U02BIZLEAD"] =~ "/invite"

      # Same person (IT == business lead): deduplicate to 1 DM.
      put_slack_connect(ctx, "con_welcome_same", %{
        "owner_user_id" => "U01SAME",
        "initiator_email" => "same@example.com"
      })

      same_log = Agent.start_link(fn -> [] end) |> elem(1)

      send_same = fn _t, _c, user_id, _text, _blocks, _opts ->
        Agent.update(same_log, &[user_id | &1])
        {:ok, %{"channel" => "D01", "ts" => "1.2"}}
      end

      assert {:ok, %{sent: [{"U01SAME", :business_lead_welcome}]}} =
               SlackOnboarding.dispatch_oauth_welcome(
                 %{"group_id" => ctx.group_id, "connect_id" => "con_welcome_same"},
                 send_dm_fn: send_same,
                 email_lookup_fn: fn _c, "same@example.com" -> {:ok, "U01SAME"} end,
                 recipient_check_fn: fn _c, _u -> {:ok, :eligible} end
               )

      assert Agent.get(same_log, & &1) == ["U01SAME"]
    end
  end
end
