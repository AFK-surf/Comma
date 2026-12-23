defmodule Comma.IMGuestTest do
  use SystemsClock.Case, async: false
  import Comma.WorkspaceTestSupport

  alias Comma.{Accounts, Billing.RouterModels, GuestMode, IMGuest, Repo}
  alias Comma.Data.{IMGuestClaim, IMGuestPeer}

  setup do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(Comma.Repo)
    Ecto.Adapters.SQL.Sandbox.mode(Comma.Repo, {:shared, self()})
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(BillingCore.Repo)
    Ecto.Adapters.SQL.Sandbox.mode(BillingCore.Repo, {:shared, self()})

    previous_store = SystemsRuntime.get_env(:salix_store, :s3_backend)
    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
    start_supervised!(SalixStore.S3.Fake)

    on_exit(fn ->
      SalixAgent.TestSupport.stop_all_agents()

      if previous_store,
        do: SystemsRuntime.put_env(:salix_store, :s3_backend, previous_store),
        else: SystemsRuntime.delete_env(:salix_store, :s3_backend)
    end)

    reset_im_guest_state!()
    :ok
  end

  test "admitting an IM guest creates one metered guest Workspace, isolates Web guest quota, and exempts only Web guests from free_router_models" do
    {:ok, policy} = GuestMode.get_policy()
    assert policy["im_enabled"] == false

    assert {:error, :guest_tenant_required} =
             GuestMode.update_policy(%{"im_enabled" => true, "revision" => policy["revision"]})

    enable_im_guest_mode!(im_trial_credits: 500_000, im_daily_creation_limit: 1)

    {:ok, admitted} =
      IMGuest.admit_or_get_peer("imessage", "+15550199", %{
        "transport" => "photon",
        "chat_guid" => "pho_spc_guest_1",
        "agent_user_id" => "usr_agent_1",
        "peer_label" => "Alice"
      })

    assert admitted.created? == true
    assert admitted.user["kind"] == "guest"
    assert admitted.workspace["kind"] == "guest"
    assert admitted.workspace["status"] == "active"
    assert admitted.peer.agent_user_id == "usr_agent_1"
    assert {:ok, 500_000} = IMGuest.check_budget(admitted.peer, admitted.workspace)

    # IM guests must not consume Web guest daily creation quota.
    {:ok, after_policy} = GuestMode.get_policy()
    assert after_policy["created_today"] == 0
    assert after_policy["im_created_today"] == 1

    # Repeating admission for the same peer is idempotent and does not consume daily quota.
    {:ok, reused} = IMGuest.admit_or_get_peer("imessage", "+15550199")
    assert reused.created? == false
    assert reused.user["id"] == admitted.user["id"]
    assert reused.workspace["id"] == admitted.workspace["id"]

    # Daily creation limit blocks a second distinct peer.
    assert {:error, :im_guest_daily_limit} = IMGuest.admit_or_get_peer("telegram", "999001")

    # Metered IM guest workspaces do NOT get the free_router_models exemption so
    # BillingCore meters and deducts their trial grant.
    {:ok, router_policy} = RouterModels.get()

    {:ok, _} =
      RouterModels.update(%{
        "models" => [%{"provider" => "openai", "sku" => "gpt-4o-mini"}],
        "revision" => router_policy.revision
      })

    fact = %{
      model_purpose: :agent_main,
      surface: "comma",
      product_owner_type: "workspace",
      product_owner_id: admitted.workspace["id"],
      salix_agent_id: admitted.workspace["router_agent_id"],
      tenant_id: admitted.workspace["salix_tenant_id"],
      billing_account_id: admitted.workspace["billing_account_id"],
      provider: "openai",
      sku: "gpt-4o-mini"
    }

    assert {:ok, false} = RouterModels.free_call?(fact)
    assert {:ok, false} = RouterModels.free_call?(Map.put(fact, :model_purpose, :proactive))
  end

  test "zero trial credits refuse admission and never turn into unlimited free access" do
    enable_im_guest_mode!(im_trial_credits: 0, telegram_trial_credits: 0)

    assert {:error, :im_guest_disabled} = IMGuest.admit_or_get_peer("imessage", "+15550200")
    assert {:error, :im_guest_disabled} = IMGuest.admit_or_get_peer("telegram", "999002")

    # Even if a peer row has trial_credits_granted == 0, check_budget refuses and
    # metered_guest_workspace? stays true (never exempt from free_router_models).
    enable_im_guest_mode!(im_trial_credits: 500_000)
    {:ok, admitted} = IMGuest.admit_or_get_peer("imessage", "+15550201")

    Repo.query!(
      "UPDATE comma_im_guest_peers SET trial_credits_granted = 0 WHERE provider = 'imessage' AND peer_id = '+15550201'",
      []
    )

    zero_peer = IMGuest.get_peer("imessage", "+15550201")

    assert {:error, :im_guest_credits_exhausted} =
             IMGuest.check_budget(zero_peer, admitted.workspace)

    assert IMGuest.metered_guest_workspace?(admitted.workspace["id"]) == true
  end

  test "per-channel and verified Telegram daily budgets isolate organic Telegram bots from landing-page Telegram and iMessage" do
    enable_im_guest_mode!(
      im_trial_credits: 2_000_000,
      telegram_trial_credits: 500_000,
      telegram_verified_trial_credits: 1_000_000,
      imessage_daily_budget_credits: 2_000_000,
      telegram_daily_budget_credits: 500_000,
      telegram_verified_daily_budget_credits: 1_000_000
    )

    # First organic Telegram guest consumes the entire organic TG daily budget ($0.50).
    {:ok, organic} = IMGuest.admit_or_get_peer("telegram", "777001")
    assert organic.peer.trial_credits_granted == 500_000
    assert organic.peer.entry_verified == false

    # Second organic Telegram guest is blocked by organic TG daily budget.
    assert {:error, :im_guest_daily_budget_exceeded} =
             IMGuest.admit_or_get_peer("telegram", "777002")

    # Landing-page verified Telegram guest uses its reserved pool and higher $1.00 tier.
    {:ok, %{"token" => entry_token}} = IMGuest.issue_telegram_entry_token()
    assert :ok = IMGuest.claim_telegram_entry_token(entry_token, "777003")
    {:ok, verified} = IMGuest.admit_or_get_peer("telegram", "777003")
    assert verified.peer.trial_credits_granted == 1_000_000
    assert verified.peer.entry_verified == true

    # iMessage has its own independent daily budget and is unaffected by Telegram saturation.
    {:ok, imsg} = IMGuest.admit_or_get_peer("imessage", "+15550300")
    assert imsg.peer.trial_credits_granted == 2_000_000
  end

  test "reusable Magic Link stays valid across >10 messages, rate-limits notices, and prevents fresh trial after conversion" do
    enable_im_guest_mode!(im_trial_credits: 100_000, telegram_trial_credits: 100_000)

    {:ok, admitted} =
      IMGuest.admit_or_get_peer("telegram", "888001", %{"peer_label" => "bob_tg"})

    assert {:ok, 100_000} = IMGuest.check_budget(admitted.peer, admitted.workspace)

    # Issuing claim tokens across 10 messages reuses the same active link so earlier links never break.
    tokens =
      for _ <- 1..10 do
        {:ok, %{"token" => t}} = IMGuest.issue_claim_token("telegram", "888001")
        t
      end

    assert length(Enum.uniq(tokens)) == 1
    first_token = hd(tokens)
    assert {:ok, preview} = IMGuest.preview_claim(first_token)
    assert preview["provider"] == "telegram"
    assert preview["peer_hint"] == "@bob_tg"
    assert preview["status"] == "valid"

    # Preview is strictly read-only: calling it twice never consumes the token.
    assert {:ok, ^preview} = IMGuest.preview_claim(first_token)

    # Spend the entire trial grant in BillingCore.
    {:ok, _} =
      BillingCore.Credits.reduce_grant(%{
        repo: BillingCore.Repo,
        billing_account_id: admitted.workspace["billing_account_id"],
        credit_grant_id: "grant_comma_im_guest_" <> admitted.user["id"],
        credits: 100_000,
        idempotency_key: "test:spend_all:#{admitted.user["id"]}",
        source_type: "test_spend",
        source_event_id: "evt_1",
        reason: "test_spend"
      })

    assert {:error, :im_guest_credits_exhausted} =
             IMGuest.check_budget(admitted.peer, admitted.workspace)

    # Exhausted notice is sent immediately, suppressed within 10 min, then allowed once cutoff passes.
    assert IMGuest.take_exhausted_notice?("telegram", "888001") == true
    assert IMGuest.take_exhausted_notice?("telegram", "888001") == false

    old = DateTime.add(SystemsClock.utc_now(), -11 * 60, :second)

    Repo.query!(
      "UPDATE comma_im_guest_peers SET exhausted_notified_at = $1 WHERE provider = 'telegram' AND peer_id = '888001'",
      [old]
    )

    assert IMGuest.take_exhausted_notice?("telegram", "888001") == true

    # Convert to a registered account.
    {:ok, account} = Accounts.get_or_create_user_by_email("im-guest-conv-#{unique()}@comma.test")
    {:ok, other} = Accounts.get_or_create_user_by_email("im-guest-other-#{unique()}@comma.test")
    _ws = create_ready_workspace!(account["id"])

    assert {:ok, %{"import_id" => import_id}} =
             IMGuest.complete_conversion("telegram", "888001", account)

    # Repeating conversion for the same account is idempotent; another user is rejected.
    assert {:ok, %{"import_id" => ^import_id}} =
             IMGuest.complete_conversion("telegram", "888001", account)

    assert {:already_redeemed, _peer, %{"import_id" => ^import_id}} =
             IMGuest.resolve_claim_for_redemption(first_token, account)

    assert {:error, :im_guest_claim_invalid} =
             IMGuest.resolve_claim_for_redemption(first_token, other)

    assert {:error, :im_guest_claim_invalid} = IMGuest.preview_claim(first_token)

    # Converted peer can never start a second free trial.
    assert {:error, :im_guest_already_converted} = IMGuest.admit_or_get_peer("telegram", "888001")

    # Physical deletion of the target user nilifies converted_user_id/consumed_by_user_id without CHECK error.
    Repo.query!("DELETE FROM comma_workspaces WHERE owner_user_id = $1", [account["id"]])
    Repo.query!("DELETE FROM comma_users WHERE id = $1", [account["id"]])
    nilified_peer = IMGuest.get_peer("telegram", "888001")
    assert nilified_peer.converted_user_id == nil
    assert nilified_peer.converted_at != nil
  end

  test "IM guest telemetry metrics pass SystemsObservability validation and Comma.Analytics exports IM conversion properties" do
    metrics = SystemsObservability.Metrics.enabled_metrics([:comma_product])
    names = Enum.map(metrics, &Enum.join(&1.name, "."))

    for expected <- [
          "comma.product.im_guest.entry.total",
          "comma.product.im_guest.admissions.total",
          "comma.product.im_guest.inbound.total",
          "comma.product.im_guest.claims.total"
        ] do
      assert expected in names
    end

    prev_analytics = SystemsRuntime.get_env(:comma_core, :analytics)
    status = start_supervised!({Agent, fn -> 200 end})

    server =
      start_supervised!(
        {Bandit,
         plug: {Comma.AnalyticsTestSupport.Collector, owner: self(), status: status},
         port: 0,
         startup_log: false,
         thousand_island_options: [num_acceptors: 2]}
      )

    {:ok, {_address, port}} = ThousandIsland.listener_info(server)

    on_exit(fn ->
      if prev_analytics,
        do: SystemsRuntime.put_env(:comma_core, :analytics, prev_analytics),
        else: SystemsRuntime.delete_env(:comma_core, :analytics)
    end)

    SystemsRuntime.put_env(:comma_core, :analytics,
      api_key: "phc_test",
      host: "http://127.0.0.1:#{port}",
      environment: "test"
    )

    {:ok, user} = Accounts.get_or_create_user_by_email("im-analytics-#{unique()}@comma.test")
    worker = start_supervised!({Comma.Analytics.Worker, flush_ms: 60_000})

    assert :ok =
             Comma.Analytics.capture(
               user["id"],
               "comma_integration_connected",
               "wsp_123:telegram:conn_1",
               %{
                 "workspace_id" => "wsp_123",
                 "integration" => "telegram",
                 "initiator_kind" => "human",
                 "source" => "im_guest_claim",
                 "entry_verified" => true,
                 "replaced_existing" => false,
                 "peer_hint" => "@should_be_stripped"
               }
             )

    SystemsRuntime.Proc.send(worker, :flush)
    _ = :sys.get_state(worker)
    assert_received {:posthog, "/batch/", %{"batch" => events}}
    exported = Enum.find(events, &(&1["event"] == "comma_integration_connected"))
    assert exported != nil

    props = exported["properties"]
    assert props["integration"] == "telegram"
    assert props["source"] == "im_guest_claim"
    assert props["entry_verified"] == true
    assert props["replaced_existing"] == false
    refute Map.has_key?(props, "peer_hint")
  end

  defp enable_im_guest_mode!(opts) do
    {:ok, policy} = GuestMode.get_policy()

    policy =
      if is_nil(policy["salix_tenant_id"]) do
        {:ok, created} = GuestMode.create_tenant(%{"revision" => policy["revision"]})
        created
      else
        policy
      end

    credits = Keyword.get(opts, :im_trial_credits, 2_000_000)

    {:ok, _policy} =
      GuestMode.update_policy(%{
        "im_enabled" => true,
        "im_trial_credits" => credits,
        "telegram_trial_credits" => Keyword.get(opts, :telegram_trial_credits, credits),
        "telegram_verified_trial_credits" =>
          Keyword.get(opts, :telegram_verified_trial_credits, max(credits, 1_000_000)),
        "imessage_daily_budget_credits" =>
          Keyword.get(opts, :imessage_daily_budget_credits, 100_000_000),
        "telegram_daily_budget_credits" =>
          Keyword.get(opts, :telegram_daily_budget_credits, 50_000_000),
        "telegram_verified_daily_budget_credits" =>
          Keyword.get(opts, :telegram_verified_daily_budget_credits, 50_000_000),
        "im_daily_creation_limit" => Keyword.get(opts, :im_daily_creation_limit, 1000),
        "revision" => policy["revision"]
      })
  end

  defp reset_im_guest_state! do
    Repo.delete_all(Comma.Data.IMGuestEntryToken)
    Repo.delete_all(IMGuestClaim)
    Repo.delete_all(IMGuestPeer)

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

  defp unique, do: SystemsRuntime.Proc.unique_integer([:positive])
end
