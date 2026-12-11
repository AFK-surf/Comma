defmodule CommaWeb.IMGuestFlowTest do
  use SystemsClock.Case, async: false
  use SalixAgent.TestSupport.Settle, scope: ["Elixir.CommaWeb", "Elixir.Comma"]
  import Comma.WorkspaceTestSupport
  import Plug.Conn
  import Plug.Test

  alias Comma.{Accounts, GuestMode, IMessageLinks, IMGuest, Repo, TelegramLinks}
  alias Comma.Accounts.SessionIssuer
  alias Comma.Data.{IMGuestClaim, IMGuestPeer}
  alias CommaWeb.{IMessageIntegration, TelegramIntegration}
  alias SalixIM.ProviderConnects

  @project "pho_prj_00000000000000000000000099"
  @alice "+15550199"
  @line "+15559990000"
  @agent_user "pho_usr_0000000000000000000000agent"
  @space "pho_spc_000000000000000000000000099"

  defmodule PhotonStub do
    import Plug.Conn
    def init(opts), do: opts

    def call(conn, _) do
      prefix = "/v1/projects/pho_prj_00000000000000000000000099"
      {:ok, body, conn} = read_body(conn)
      path = String.replace_prefix(conn.request_path, prefix, "")

      case {conn.method, path} do
        {"GET", "/platforms/imessage"} ->
          json(conn, 200, %{
            "mode" => SystemsRuntime.get_env(:comma_web, :im_guest_photon_mode, "dedicated")
          })

        {"GET", "/platforms/resources"} ->
          json(conn, 200, %{
            "resources" => [
              %{"id" => "r1", "state" => "active", "detail" => %{"phoneNumber" => "+15559990000"}}
            ]
          })

        {"POST", "/messages"} ->
          decoded = Jason.decode!(body)

          if pid = SystemsRuntime.get_env(:comma_web, :im_guest_test_pid) do
            send(pid, {:photon_sent, decoded})
          end

          json(conn, 201, %{
            "id" => "pho_msg_out_#{SystemsRuntime.Proc.unique_integer([:positive])}"
          })

        _ ->
          json(conn, 200, %{"items" => []})
      end
    end

    defp json(conn, status, body) do
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(status, Jason.encode!(body))
    end
  end

  defmodule TelegramStub do
    import Plug.Conn
    def init(opts), do: opts

    def call(conn, _) do
      {:ok, body, conn} = read_body(conn)
      decoded = if body == "", do: %{}, else: Jason.decode!(body)

      case {conn.method, conn.path_info} do
        {"GET", ["bot" <> _token, "getMe"]} ->
          conn
          |> put_resp_content_type("application/json")
          |> send_resp(
            200,
            Jason.encode!(%{
              "ok" => true,
              "result" => %{
                "id" => 900,
                "is_bot" => true,
                "first_name" => "Comma",
                "username" => "CommaTestBot"
              }
            })
          )

        _ ->
          if pid = SystemsRuntime.get_env(:comma_web, :im_guest_test_pid) do
            send(pid, {:telegram_sent, conn.request_path, decoded})
          end

          conn
          |> put_resp_content_type("application/json")
          |> send_resp(200, Jason.encode!(%{"ok" => true, "result" => %{"message_id" => 1}}))
      end
    end
  end

  defmodule Delivery do
    def notify_conversation(agent, source),
      do: SalixIM.TestSupport.ConversationDelivery.notify(__MODULE__, agent, source)

    def deliver(agent, payload, opts) do
      if pid = SystemsRuntime.get_env(:comma_web, :im_guest_test_pid) do
        send(pid, {:router_input, agent, payload, opts})
      end

      {:ok, :created}
    end
  end

  setup_all do
    unless SystemsRuntime.Proc.whereis(BillingCore.Repo), do: start_supervised!(BillingCore.Repo)
    Ecto.Adapters.SQL.Sandbox.mode(BillingCore.Repo, :manual)
    :ok
  end

  setup do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(Comma.Repo)
    Ecto.Adapters.SQL.Sandbox.mode(Comma.Repo, {:shared, self()})
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(BillingCore.Repo)
    Ecto.Adapters.SQL.Sandbox.mode(BillingCore.Repo, {:shared, self()})

    previous_store = SystemsRuntime.get_env(:salix_store, :s3_backend)
    previous_photon = SystemsRuntime.get_env(:salix_im, :imessage_photon)
    previous_tg = SystemsRuntime.get_env(:comma_web, :telegram)
    previous_tg_api = SystemsRuntime.get_env(:salix_im, :telegram_api_base_url)
    previous_delivery = SystemsRuntime.get_env(:salix_im, :agent_delivery_mod)
    previous_origin = SystemsRuntime.get_env(:comma_web, :web_cookie_origin)

    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)

    if SystemsRuntime.Proc.whereis(SalixStore.S3.Fake),
      do: SalixStore.S3.Fake.reset(),
      else: start_supervised!(SalixStore.S3.Fake)

    photon_port = free_port()
    tg_port = free_port()

    start_supervised!(
      {Bandit,
       plug: PhotonStub,
       ip: {127, 0, 0, 1},
       port: photon_port,
       startup_log: false,
       thousand_island_options: [num_acceptors: 2]},
      id: :im_guest_photon_stub
    )

    start_supervised!(
      {Bandit,
       plug: TelegramStub,
       ip: {127, 0, 0, 1},
       port: tg_port,
       startup_log: false,
       thousand_island_options: [num_acceptors: 2]},
      id: :im_guest_telegram_stub
    )

    SystemsRuntime.put_env(:comma_web, :im_guest_test_pid, self())
    SystemsRuntime.put_env(:comma_web, :im_guest_photon_mode, "dedicated")
    SystemsRuntime.put_env(:comma_web, :web_cookie_origin, "https://app.comma.test")
    SystemsRuntime.put_env(:salix_im, :agent_delivery_mod, Delivery)
    SystemsRuntime.put_env(:salix_im, :telegram_api_base_url, "http://127.0.0.1:#{tg_port}")

    SystemsRuntime.put_env(:salix_im, :imessage_photon,
      enabled: true,
      base_url: "http://127.0.0.1:#{photon_port}",
      project_id: @project,
      api_key: "pho_sk_test",
      webhook_secret: "whsec_" <> Base.encode64("test secret"),
      identity: "Comma"
    )

    SystemsRuntime.put_env(:comma_web, :telegram,
      enabled: true,
      bot_token: "tg-test-token",
      bot_username: "CommaTestBot",
      api_base_url: "http://127.0.0.1:#{tg_port}",
      public_base_url: "https://salix.comma.test",
      webhook_secret: "tg-test-webhook-secret"
    )

    on_exit(fn ->
      SalixIM.TestSupport.Fleet.stop_all!()
      SalixAgent.TestSupport.stop_all_agents()
      SystemsRuntime.delete_env(:comma_web, :im_guest_test_pid)
      SystemsRuntime.delete_env(:comma_web, :im_guest_photon_mode)

      restore_env(:salix_store, :s3_backend, previous_store)
      restore_env(:salix_im, :imessage_photon, previous_photon)
      restore_env(:comma_web, :telegram, previous_tg)
      restore_env(:salix_im, :telegram_api_base_url, previous_tg_api)
      restore_env(:salix_im, :agent_delivery_mod, previous_delivery)
      restore_env(:comma_web, :web_cookie_origin, previous_origin)
    end)

    reset_state!()
    enable_im_guest_mode!(im_trial_credits: 200_000)
    :ok
  end

  test "unbound iMessage Photon dedicated flow: guest admission, status, exhaustion Magic Link, read-only preview, and claim conversion with history import" do
    # 1. Unbound sender texts dedicated line -> auto-admitted as IM Guest.
    assert :ok = IMessageIntegration.handle_event(photon_event("msg_1", "Plan a trip to Tokyo"))

    assert {:ok, %{user: guest_user, workspace: guest_ws, link: guest_link}} =
             IMessageLinks.resolve_sender(@alice)

    assert guest_user["kind"] == "guest"
    assert guest_ws["kind"] == "guest"
    assert guest_link.transport == "photon"

    # Verify the guest Router received the inbound payload WITH guest_trial=true and Magic Link URL.
    router_agent_id = guest_ws["router_agent_id"]
    settle_receive({:router_input, ^router_agent_id, router_payload, _opts})
    assert router_payload[:content] =~ "Plan a trip to Tokyo"
    assert router_payload[:content] =~ "guest_trial=true"
    assert router_payload[:content] =~ "https://app.comma.test/im-claim/cimc_"

    # 2. `bridgebot status` reports not signed in + Magic Link (without flashing raw dollar balance).
    assert :ok = IMessageIntegration.handle_event(photon_event("msg_2", "bridgebot status"))
    settle_receive({:photon_sent, %{"content" => %{"text" => status_text}}})
    assert status_text =~ "Not signed in to Comma"
    refute status_text =~ "$"
    assert status_text =~ "https://app.comma.test/im-claim/cimc_"

    # 3. Exhaust guest trial credits -> next message is intercepted with Magic Link (not "Add credits" / money talk).
    {:ok, _} =
      BillingCore.Credits.reduce_grant(%{
        repo: BillingCore.Repo,
        billing_account_id: guest_ws["billing_account_id"],
        credit_grant_id: "grant_comma_im_guest_" <> guest_user["id"],
        credits: 200_000,
        idempotency_key: "test:exhaust_im:#{guest_user["id"]}",
        source_type: "test_spend",
        source_event_id: "evt_exhaust",
        reason: "test_spend"
      })

    assert :ok = IMessageIntegration.handle_event(photon_event("msg_3", "Another question"))
    settle_receive({:photon_sent, %{"content" => %{"text" => exhausted_text}}})
    assert exhausted_text =~ "create a free Comma account"
    refute exhausted_text =~ "Add credits"
    refute exhausted_text =~ "credits"

    [_, claim_token] = Regex.run(~r{/im-claim/(cimc_[A-Za-z0-9_-]+)}, exhausted_text)

    # 4. Public GET preview works without auth and does NOT consume the token.
    preview_conn =
      conn(:get, "/v1/comma/public/im-guest/claims/#{claim_token}")
      |> CommaWeb.Router.call(CommaWeb.Router.init([]))

    assert preview_conn.status == 200
    preview = Jason.decode!(preview_conn.resp_body)
    assert preview["status"] == "valid"
    assert preview["provider"] == "imessage"
    assert preview["peer_hint"] =~ "0199"

    # 5. Registered user claims the Magic Link via authenticated POST.
    {:ok, account} = Accounts.get_or_create_user_by_email("im-alice-#{unique()}@comma.test")
    account_ws = create_ready_workspace!(account["id"])
    {:ok, session} = SessionIssuer.issue(account, auth_method: "email_otp", client_kind: "web")

    claim_conn =
      conn(
        :post,
        "/v1/comma/integrations/im-guest/claim",
        Jason.encode!(%{"token" => claim_token})
      )
      |> put_req_header("content-type", "application/json")
      |> put_req_header("authorization", "Bearer " <> session["token"])
      |> CommaWeb.Router.call(CommaWeb.Router.init([]))

    assert claim_conn.status == 200
    claimed = Jason.decode!(claim_conn.resp_body)
    assert claimed["provider"] == "imessage"
    assert claimed["workspace_id"] == account_ws["id"]
    assert claimed["already_redeemed"] == false
    assert claimed["return_url"] == "sms:#{@line}"
    import_id = claimed["import"]["import_id"]
    assert is_binary(import_id)

    # Idempotent replay by the same user preserves return_url for the success screen.
    replay_conn =
      conn(
        :post,
        "/v1/comma/integrations/im-guest/claim",
        Jason.encode!(%{"token" => claim_token})
      )
      |> put_req_header("content-type", "application/json")
      |> put_req_header("authorization", "Bearer " <> session["token"])
      |> CommaWeb.Router.call(CommaWeb.Router.init([]))

    assert replay_conn.status == 200
    replayed = Jason.decode!(replay_conn.resp_body)
    assert replayed["already_redeemed"] == true
    assert replayed["return_url"] == "sms:#{@line}"

    # iMessage confirmation sent to user (in English, matching their conversation language).
    settle_receive({:photon_sent, %{"content" => %{"text" => confirm_text}}})
    assert confirm_text =~ "Connected to Comma"

    # Sender now resolves directly to the registered user's Workspace.
    assert {:ok, %{user: resolved_user, workspace: resolved_ws}} =
             IMessageLinks.resolve_sender(@alice)

    assert resolved_user["id"] == account["id"]
    assert resolved_ws["id"] == account_ws["id"]

    # 6. Run GuestImport worker -> IM guest transcript is imported into registered Router chat!
    assert {:ok, %{status: "succeeded"}} = Comma.Workers.GuestImport.run(import_id)

    {:ok, chat} = Comma.AssistantChats.ensure_chat(account, %{}, account_ws["default_group_id"])

    {:ok, page} =
      Comma.Conversations.message_page(account, %{}, account_ws["default_group_id"], chat["id"],
        limit: 50
      )

    [imported] =
      Enum.filter(
        page["messages"],
        &(&1["actor_type"] == "user" and &1["user_id"] == account["id"])
      )

    [%{"text" => imported_text}] = imported["content"]
    [_, path] = Regex.run(~r{workspace file: (/uploads/guest-chat-[^)]+\.md)}, imported_text)

    {:ok, transcript} = Comma.Salix.Client.impl().read_agent_file(account_ws, path, 1_000_000)
    assert transcript =~ "Plan a trip to Tokyo"
    refute transcript =~ "<system-reminder>"
  end

  test "unbound Telegram flow: /start welcome, guest chat, /tasks gate, exhaustion Magic Link, conflict 409 guard, and conversion" do
    tg_id = 77_001

    # 1. /start gives short warm greeting without creating a guest row yet.
    assert :ok = TelegramIntegration.handle_webhook(tg_update(1, tg_id, "/start", "zh-CN"))
    settle_receive({:telegram_sent, _path, %{"text" => start_text}})
    assert start_text =~ "嗨，我是 Comma"
    assert IMGuest.get_peer("telegram", Integer.to_string(tg_id)) == nil

    # 2. First normal message admits as Telegram IM Guest with Telegram-specific organic credits ($0.50 default).
    assert :ok = TelegramIntegration.handle_webhook(tg_update(2, tg_id, "帮我查一下今天天气", "en"))

    assert {:ok, %{user: guest_user, workspace: guest_ws}} =
             TelegramLinks.resolve_sender(Integer.to_string(tg_id))

    assert guest_user["kind"] == "guest"
    assert guest_ws["kind"] == "guest"
    tg_peer = IMGuest.get_peer("telegram", Integer.to_string(tg_id))
    assert tg_peer.trial_credits_granted == 500_000
    # Text-first language detection: Chinese text overrides English Telegram UI language_code.
    assert tg_peer.locale == "zh"

    # Pure emoji message does not overwrite remembered Chinese locale.
    assert :ok = TelegramIntegration.handle_webhook(tg_update(201, tg_id, "👍", "en"))
    assert IMGuest.get_peer("telegram", Integer.to_string(tg_id)).locale == "zh"

    # 3. /tasks in guest mode refuses and sends Magic Link in Chinese (matching remembered locale).
    assert :ok = TelegramIntegration.handle_webhook(tg_update(3, tg_id, "/tasks", "en"))
    settle_receive({:telegram_sent, _path, %{"text" => tasks_text}})
    assert tasks_text =~ "Comma 账号"
    assert tasks_text =~ "https://app.comma.test/im-claim/cimc_"

    [_, claim_token] = Regex.run(~r{/im-claim/(cimc_[A-Za-z0-9_-]+)}, tasks_text)

    # 4. Target workspace already linked to a different Telegram peer -> 409 unless replace_existing: true.
    {:ok, account} = Accounts.get_or_create_user_by_email("tg-bob-#{unique()}@comma.test")
    account_ws = create_ready_workspace!(account["id"])
    {:ok, session} = SessionIssuer.issue(account, auth_method: "email_otp", client_kind: "web")

    {:ok, existing_connect} =
      ProviderConnects.ensure_managed_telegram_im_connect(
        account_ws["salix_tenant_id"],
        account_ws["default_group_id"],
        %{"bot_token" => "tg-test-token", "telegram_user_id" => "999999"}
      )

    {:ok, _} =
      TelegramLinks.put_managed_link(
        account["id"],
        account_ws["id"],
        %{"id" => "999999", "username" => "old_tg"},
        existing_connect["connect_id"]
      )

    conflict_conn =
      conn(
        :post,
        "/v1/comma/integrations/im-guest/claim",
        Jason.encode!(%{"token" => claim_token})
      )
      |> put_req_header("content-type", "application/json")
      |> put_req_header("authorization", "Bearer " <> session["token"])
      |> CommaWeb.Router.call(CommaWeb.Router.init([]))

    assert conflict_conn.status == 409
    assert Jason.decode!(conflict_conn.resp_body)["error"] == "channel_already_linked"

    # Token is still valid after 409; passing replace_existing: true completes conversion!
    ok_conn =
      conn(
        :post,
        "/v1/comma/integrations/im-guest/claim",
        Jason.encode!(%{"token" => claim_token, "replace_existing" => true})
      )
      |> put_req_header("content-type", "application/json")
      |> put_req_header("authorization", "Bearer " <> session["token"])
      |> CommaWeb.Router.call(CommaWeb.Router.init([]))

    assert ok_conn.status == 200
    body = Jason.decode!(ok_conn.resp_body)
    assert body["provider"] == "telegram"
    assert body["workspace_id"] == account_ws["id"]
    assert body["return_url"] == "https://t.me/CommaTestBot"

    # Telegram user spoke Chinese -> conversion confirmation arrives in Chinese!
    settle_receive({:telegram_sent, _path, %{"text" => confirm_text}})
    assert confirm_text =~ "已连上 Comma"

    assert {:ok, %{user: resolved_user}} = TelegramLinks.resolve_sender(Integer.to_string(tg_id))
    assert resolved_user["id"] == account["id"]
  end

  test "Telegram anti-abuse: CORS preflight, fail-closed Turnstile, tiered landing-page entry, rate limit, per-pool budget, and kill-switch pause" do
    prev_abuse = SystemsRuntime.get_env(:comma_core, :auth_abuse)
    prev_entry_origins = SystemsRuntime.get_env(:comma_web, :im_guest_entry_origins)

    on_exit(fn ->
      restore_env(:comma_core, :auth_abuse, prev_abuse)
      restore_env(:comma_web, :im_guest_entry_origins, prev_entry_origins)
    end)

    # 0. CORS preflight allows POST + content-type for cross-origin landing page.
    cors_conn =
      conn(:options, "/v1/comma/public/im-guest/telegram-entry")
      |> put_req_header("origin", "https://comma.surf")
      |> put_req_header("access-control-request-method", "POST")
      |> put_req_header("access-control-request-headers", "content-type")
      |> CommaWeb.CORS.call(CommaWeb.CORS.init([]))

    assert cors_conn.status == 204
    assert get_resp_header(cors_conn, "access-control-allow-methods") == ["GET,POST,OPTIONS"]
    assert get_resp_header(cors_conn, "access-control-allow-headers") == ["content-type"]

    # 1. Fail closed (403, avoiding 5xx P1 alert noise) when Turnstile is unconfigured.
    SystemsRuntime.put_env(:comma_core, :auth_abuse, turnstile: [])

    unconfigured_conn =
      conn(:post, "/v1/comma/public/im-guest/telegram-entry", Jason.encode!(%{"pow" => %{}}))
      |> put_req_header("content-type", "application/json")
      |> CommaWeb.Router.call(CommaWeb.Router.init([]))

    assert unconfigured_conn.status == 403
    assert Jason.decode!(unconfigured_conn.resp_body)["error"] == "captcha_unavailable"

    # Configure Turnstile stub validating server-owned action/cdata and allowlisted landing hostname.
    SystemsRuntime.put_env(:comma_web, :im_guest_entry_origins, ["https://comma.surf"])

    SystemsRuntime.put_env(
      :comma_core,
      :auth_abuse,
      turnstile: [
        site_key: "site-key-test",
        secret: "secret-test",
        request_options: [
          plug: fn plug_conn ->
            {:ok, raw, plug_conn} = Plug.Conn.read_body(plug_conn)
            params = URI.decode_query(raw)

            body =
              if params["response"] == "valid-turnstile-token" do
                %{
                  "success" => true,
                  "action" => "im_guest_telegram_entry",
                  "cdata" => "im_guest_tg_entry",
                  "hostname" => "comma.surf"
                }
              else
                %{"success" => false}
              end

            plug_conn
            |> Plug.Conn.put_resp_content_type("application/json")
            |> Plug.Conn.send_resp(200, Jason.encode!(body))
          end
        ]
      ]
    )

    # Untrusted Origin is rejected with 403.
    evil_origin_conn =
      conn(
        :post,
        "/v1/comma/public/im-guest/telegram-entry",
        Jason.encode!(%{"turnstile_token" => "valid-turnstile-token"})
      )
      |> put_req_header("content-type", "application/json")
      |> put_req_header("origin", "https://evil.example")
      |> CommaWeb.Router.call(CommaWeb.Router.init([]))

    assert evil_origin_conn.status == 403

    {:ok, policy} = GuestMode.get_policy()

    {:ok, _} =
      GuestMode.update_policy(%{
        "telegram_require_entry_token" => true,
        "telegram_trial_credits" => 500_000,
        "telegram_verified_trial_credits" => 1_000_000,
        "telegram_premium_trial_credits" => 1_000_000,
        "telegram_verified_daily_budget_credits" => 2_000_000,
        "revision" => policy["revision"]
      })

    # 2. Direct bot-username spammer without landing-page entry token is rejected with zero guest row created.
    spammer_id = 88_001

    assert :ok =
             TelegramIntegration.handle_webhook(
               tg_update(10, spammer_id, "Free API please", "en")
             )

    settle_receive({:telegram_sent, _path, %{"text" => blocked_text}})
    assert blocked_text =~ "https://app.comma.test"
    assert IMGuest.get_peer("telegram", Integer.to_string(spammer_id)) == nil

    # 3. Landing page (https://comma.surf) passes Turnstile -> gets single-use g_<token> deep link.
    entry_conn =
      conn(
        :post,
        "/v1/comma/public/im-guest/telegram-entry",
        Jason.encode!(%{"turnstile_token" => "valid-turnstile-token"})
      )
      |> put_req_header("content-type", "application/json")
      |> put_req_header("origin", "https://comma.surf")
      |> CommaWeb.Router.call(CommaWeb.Router.init([]))

    assert entry_conn.status == 200
    %{"token" => entry_token, "telegram_url" => tg_url} = Jason.decode!(entry_conn.resp_body)
    assert String.starts_with?(entry_token, "g_")
    assert String.length(entry_token) <= 64
    assert tg_url == "https://t.me/CommaTestBot?start=#{entry_token}"

    # 4. Real user arrives via /start g_<token> -> greeted without creating workspace yet, then admitted with verified $1.00 tier!
    real_id = 88_002

    assert :ok =
             TelegramIntegration.handle_webhook(
               tg_update(11, real_id, "/start #{entry_token}", "zh-CN")
             )

    settle_receive({:telegram_sent, _path, %{"text" => greet}})
    assert greet =~ "嗨，我是 Comma"
    assert IMGuest.get_peer("telegram", Integer.to_string(real_id)) == nil

    assert :ok = TelegramIntegration.handle_webhook(tg_update(12, real_id, "你好", "zh-CN"))
    real_peer = IMGuest.get_peer("telegram", Integer.to_string(real_id))
    assert real_peer.trial_credits_granted == 1_000_000
    assert real_peer.entry_verified == true

    # 5. Replay of the same single-use entry token by another account fails!
    other_id = 88_003

    assert :ok =
             TelegramIntegration.handle_webhook(
               tg_update(13, other_id, "/start #{entry_token}", "en")
             )

    settle_receive({:telegram_sent, _path, %{"text" => replay_blocked}})
    assert replay_blocked =~ "https://app.comma.test"

    # 6. Per-peer rate limit kicks in after 5 messages/minute (1 already sent above + 4 more = 5, 6th blocked).
    for seq <- 14..17 do
      assert :ok =
               TelegramIntegration.handle_webhook(tg_update(seq, real_id, "msg #{seq}", "zh-CN"))
    end

    assert :ok =
             TelegramIntegration.handle_webhook(tg_update(18, real_id, "消息 18 连发", "zh-CN"))

    settle_receive({:telegram_sent, _path, %{"text" => rate_msg}})
    assert rate_msg =~ "发得有点快"

    # 7. Second verified TG user consumes remaining verified pool ($1.00 + $1.00 = $2.00).
    entry2 =
      conn(
        :post,
        "/v1/comma/public/im-guest/telegram-entry",
        Jason.encode!(%{"turnstile_token" => "valid-turnstile-token"})
      )
      |> put_req_header("content-type", "application/json")
      |> put_req_header("origin", "https://comma.surf")
      |> CommaWeb.Router.call(CommaWeb.Router.init([]))
      |> then(&Jason.decode!(&1.resp_body))

    prem_id = 88_004

    assert :ok =
             TelegramIntegration.handle_webhook(
               tg_update(19, prem_id, "/start #{entry2["token"]}", "en", is_premium: true)
             )

    settle_receive({:telegram_sent, _path, %{"text" => _}})

    assert :ok =
             TelegramIntegration.handle_webhook(
               tg_update(20, prem_id, "Hello premium", "en", is_premium: true)
             )

    assert IMGuest.get_peer("telegram", Integer.to_string(prem_id)).trial_credits_granted ==
             1_000_000

    # 8. Verified TG daily budget ($2.00) is now full -> 3rd verified user gets friendly signup link, not dead-end Settings copy!
    entry3 =
      conn(
        :post,
        "/v1/comma/public/im-guest/telegram-entry",
        Jason.encode!(%{"turnstile_token" => "valid-turnstile-token"})
      )
      |> put_req_header("content-type", "application/json")
      |> put_req_header("origin", "https://comma.surf")
      |> CommaWeb.Router.call(CommaWeb.Router.init([]))
      |> then(&Jason.decode!(&1.resp_body))

    cap_id = 88_005

    assert :ok =
             TelegramIntegration.handle_webhook(
               tg_update(21, cap_id, "/start #{entry3["token"]}", "en")
             )

    settle_receive({:telegram_sent, _path, %{"text" => _}})

    assert :ok =
             TelegramIntegration.handle_webhook(tg_update(22, cap_id, "Over daily budget", "en"))

    settle_receive({:telegram_sent, _path, %{"text" => cap_msg}})
    assert cap_msg =~ "https://app.comma.test"
    assert IMGuest.get_peer("telegram", Integer.to_string(cap_id)) == nil

    # 9. Kill switch (im_enabled=false with im_pause_existing_when_disabled=true) pauses existing unconverted guests.
    {:ok, policy2} = GuestMode.get_policy()

    {:ok, _} =
      GuestMode.update_policy(%{
        "im_enabled" => false,
        "im_pause_existing_when_disabled" => true,
        "revision" => policy2["revision"]
      })

    assert :ok = TelegramIntegration.handle_webhook(tg_update(23, prem_id, "Still here?", "en"))
    settle_receive({:telegram_sent, _path, %{"text" => paused_msg}})
    assert paused_msg =~ "https://app.comma.test"
  end

  test "IM Guest Router calls are metered by BillingCore while Web Guest Router calls stay on free RouterModels policy" do
    # Configure a listed free Router model.
    {:ok, %{revision: rev}} = Comma.Billing.RouterModels.get()

    {:ok, _} =
      Comma.Billing.RouterModels.update(%{
        "models" => [%{"provider" => "anthropic", "sku" => "claude-sonnet-4-5"}],
        "revision" => rev
      })

    # Admit an IM Guest peer via iMessage.
    assert :ok = IMessageIntegration.handle_event(photon_event("msg_meter", "Hello"))
    assert {:ok, %{workspace: im_ws}} = IMessageLinks.resolve_sender(@alice)

    im_fact = %{
      model_purpose: :agent_main,
      surface: "comma",
      product_owner_type: "workspace",
      product_owner_id: im_ws["id"],
      salix_agent_id: im_ws["router_agent_id"],
      tenant_id: im_ws["salix_tenant_id"],
      billing_account_id: im_ws["billing_account_id"],
      provider: "anthropic",
      sku: "claude-sonnet-4-5"
    }

    assert {:ok, false} = Comma.Billing.RouterModels.free_call?(im_fact)

    # Create a Web Guest workspace (not in comma_im_guest_peers) -> remains eligible for free_call?.
    web_guest = GuestMode.insert_im_guest_user!()
    web_ws = create_ready_workspace!(web_guest.id, %{"kind" => "guest"})

    web_fact = %{
      im_fact
      | product_owner_id: web_ws["id"],
        salix_agent_id: web_ws["router_agent_id"],
        tenant_id: web_ws["salix_tenant_id"],
        billing_account_id: web_ws["billing_account_id"]
    }

    assert {:ok, true} = Comma.Billing.RouterModels.free_call?(web_fact)

    # Verify SalixAgent billing exhaustion notice for guest sessions points to free signup, not "Add credits".
    guest_notice =
      SalixAgent.BillingAvailability.error(%{reason: "insufficient_credits"}, guest?: true)[
        "message"
      ]

    assert guest_notice =~ "free Comma account"
    refute guest_notice =~ "Add credits"
  end

  defp photon_event(id, text) do
    %{
      "event_id" => "evt_#{id}",
      "type" => "message",
      "transport" => "photon",
      "message" => %{
        "message_id" => id,
        "sender_handle" => @alice,
        "sender_display_name" => "Alice",
        "chat_guid" => @space,
        "agent_user_id" => @agent_user,
        "line_handle" => @line,
        "text" => text,
        "is_group" => false,
        "is_from_me" => false
      }
    }
  end

  defp tg_update(update_id, user_id, text, lang, opts \\ []) do
    %{
      "update_id" => update_id,
      "message" => %{
        "message_id" => update_id,
        "text" => text,
        "chat" => %{"id" => user_id, "type" => "private"},
        "from" => %{
          "id" => user_id,
          "is_bot" => false,
          "is_premium" => Keyword.get(opts, :is_premium, false),
          "username" => "bob_tg",
          "language_code" => lang
        }
      }
    }
  end

  defp enable_im_guest_mode!(opts) do
    {:ok, policy} = GuestMode.get_policy()
    {:ok, policy} = GuestMode.create_tenant(%{"revision" => policy["revision"]})

    {:ok, _policy} =
      GuestMode.update_policy(%{
        "im_enabled" => true,
        "im_trial_credits" => Keyword.get(opts, :im_trial_credits, 2_000_000),
        "revision" => policy["revision"]
      })
  end

  defp reset_state! do
    Repo.delete_all(Comma.Data.IMGuestEntryToken)
    Repo.delete_all(IMGuestClaim)
    Repo.delete_all(IMGuestPeer)
    Repo.delete_all(Comma.Data.IMessageDMLink)
    Repo.delete_all(Comma.Data.TelegramDMLink)

    Ecto.Adapters.SQL.query!(
      Repo,
      """
      UPDATE comma_guest_policy
      SET enabled = false, im_enabled = false, imessage_guest_enabled = true,
          telegram_guest_enabled = true, im_pause_existing_when_disabled = true,
          salix_tenant_id = NULL,
          daily_creation_limit = 1000, im_daily_creation_limit = 1000,
          im_hourly_creation_limit = 100, im_trial_credits = 2000000,
          telegram_trial_credits = 500000, telegram_verified_trial_credits = 1000000,
          telegram_premium_trial_credits = 1000000,
          imessage_daily_budget_credits = 100000000,
          telegram_daily_budget_credits = 50000000,
          telegram_verified_daily_budget_credits = 50000000,
          telegram_require_entry_token = false,
          tenant_concurrency = 32, session_ttl_seconds = 604800, pow_difficulty = 12
      WHERE id = 1
      """,
      []
    )
  end

  defp restore_env(app, key, nil), do: SystemsRuntime.delete_env(app, key)
  defp restore_env(app, key, val), do: SystemsRuntime.put_env(app, key, val)

  defp free_port do
    {:ok, sock} = :gen_tcp.listen(0, [:binary, {:ip, {127, 0, 0, 1}}, {:reuseaddr, true}])
    {:ok, port} = :inet.port(sock)
    :gen_tcp.close(sock)
    port
  end

  defp unique, do: SystemsRuntime.Proc.unique_integer([:positive])
end
