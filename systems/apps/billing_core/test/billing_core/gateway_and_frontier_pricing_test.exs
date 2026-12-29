defmodule BillingCore.GatewayAndFrontierPricingTest do
  use SystemsClock.Case, async: false

  use SystemsClock.Test, scope: ["Elixir.SalixStore", "Elixir.BillingCore"]

  alias BillingCore.{Credits, Pricing, Repo, RepoCharges, TeamWorkspacePools}
  alias BillingCore.Metering.PricingBackfill

  setup do
    unless SystemsRuntime.Proc.whereis(Repo), do: start_supervised!(Repo)
    owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(owner) end)
    :ok
  end

  test "GPT-6.1 Terra charges short and long context rates across direct and pass-through gateways" do
    at = ~U[2026-12-10 12:00:00Z]

    for {provider, sku} <- [
          {"openai", "gpt-6.1-terra"},
          {"openai", "openai/gpt-6.1-terra"},
          {"openrouter", "openai/gpt-6.1-terra"},
          {"cloudflare-ai-gateway", "gpt-6.1-terra"},
          {"vercel-ai-gateway", "openai/gpt-6.1-terra"}
        ] do
      # Short context boundary (<= 272_000): 272_000 * 1 + 100 * 5 = 272_500
      assert {:ok, %{charged_credits: 272_500}} =
               charge_repo(provider, sku, at, input: 272_000, output: 100)

      # Long context boundary (> 272_000): 272_001 * 2 + 100 * 7.5 = 544_752
      assert {:ok, %{charged_credits: 544_752}} =
               charge_repo(provider, sku, at, input: 272_001, output: 100)

      # Cached tokens: 200_000 * 0.05 + 1_000 * 1.25 + 100 * 5 = 11_750
      assert {:ok, %{charged_credits: 11_750}} =
               charge_repo(provider, sku, at,
                 cache_read: 200_000,
                 cache_write: 1_000,
                 output: 100
               )
    end

    # Before launch date is waived with zero credits even via pass-through gateway
    assert {:ok, %{status: "waived_missing_pricing", charged_credits: 0}} =
             charge_repo("openrouter", "openai/gpt-6.1-terra", ~U[2026-10-25 23:59:59Z],
               input: 1_000
             )
  end

  test "GPT-6.2 Sol, GPT-6.2 Astra, and GPT-6.3 Astra charge short and long context rates across all paid platform routes" do
    sol_launch = ~U[2026-11-17 00:00:00Z]
    astra63_launch = ~U[2026-12-11 00:00:00Z]

    sol_routes = [
      {"openai", "gpt-6.2-sol"},
      {"openai", "openai/gpt-6.2-sol"},
      {"openrouter", "openai/gpt-6.2-sol"},
      {"cloudflare-ai-gateway", "gpt-6.2-sol"},
      {"vercel-ai-gateway", "openai/gpt-6.2-sol"},
      {"opencode", "gpt-6.2-sol"},
      {"azure-openai", "gpt-6.2-sol"}
    ]

    for {provider, sku} <- sol_routes do
      assert Pricing.context_tiered?(provider, sku), "#{provider}:#{sku}"

      # Short context boundary at exact launch instant (<= 272_000): 272_000 * 2 + 100 * 10 = 545_000
      assert {:ok, %{charged_credits: 545_000}} =
               charge_repo(provider, sku, sol_launch, input: 272_000, output: 100)

      # Long context boundary (> 272_000): 272_001 * 4 + 100 * 15 = 1_089_504
      assert {:ok, %{charged_credits: 1_089_504}} =
               charge_repo(provider, sku, sol_launch, input: 272_001, output: 100)

      # Short-context cached tokens: 200_000 * 0.1 + 1_000 * 2.5 + 100 * 10 = 23_500
      assert {:ok, %{charged_credits: 23_500}} =
               charge_repo(provider, sku, sol_launch,
                 cache_read: 200_000,
                 cache_write: 1_000,
                 output: 100
               )

      # Long-context crossed via prompt + cache tokens (> 272_000) with long cache rates:
      # 270_001 * 4 + 1_000 * 0.2 + 1_000 * 5 + 100 * 15 = 1_086_704
      assert {:ok, %{charged_credits: 1_086_704}} =
               charge_repo(provider, sku, sol_launch,
                 input: 270_001,
                 cache_read: 1_000,
                 cache_write: 1_000,
                 output: 100
               )
    end

    # Same source_key replay on the exact launch boundary is idempotent (charged once)
    uniq = SystemsRuntime.Proc.unique_integer([:positive])
    replay_account = "acct_gpt62_replay_#{uniq}"
    replay_source = "src_gpt62_replay_#{uniq}"

    replay_opts = [
      account_id: replay_account,
      source_key: replay_source
    ]

    assert {:ok, %{charged_credits: 1_086_704, idempotent: false}} =
             charge_repo(
               "opencode",
               "gpt-6.2-sol",
               sol_launch,
               [input: 270_001, cache_read: 1_000, cache_write: 1_000, output: 100],
               replay_opts
             )

    assert {:ok, %{charged_credits: 1_086_704, idempotent: true}} =
             charge_repo(
               "opencode",
               "gpt-6.2-sol",
               sol_launch,
               [input: 270_001, cache_read: 1_000, cache_write: 1_000, output: 100],
               replay_opts
             )

    for {base, launch_at, before_launch, include_azure?} <- [
          {"gpt-6.2-astra", sol_launch, ~U[2026-11-16 23:59:59Z], true},
          {"gpt-6.3-astra", astra63_launch, ~U[2026-12-10 23:59:59Z], false}
        ] do
      routes =
        [
          {"openai", base},
          {"openai", "openai/" <> base},
          {"openrouter", "openai/" <> base},
          {"cloudflare-ai-gateway", base},
          {"vercel-ai-gateway", "openai/" <> base},
          {"opencode", base}
        ] ++ if(include_azure?, do: [{"azure-openai", base}], else: [])

      for {provider, sku} <- routes do
        assert Pricing.context_tiered?(provider, sku), "#{provider}:#{sku}"

        # Short context boundary at exact launch instant (<= 272_000): 272_000 * 8 + 100 * 40 = 2_180_000
        assert {:ok, %{charged_credits: 2_180_000}} =
                 charge_repo(provider, sku, launch_at, input: 272_000, output: 100)

        # Long context boundary (> 272_000): 272_001 * 16 + 100 * 60 = 4_358_016
        assert {:ok, %{charged_credits: 4_358_016}} =
                 charge_repo(provider, sku, launch_at, input: 272_001, output: 100)

        # Short-context cached tokens: 200_000 * 0.4 + 1_000 * 10 + 100 * 40 = 94_000
        assert {:ok, %{charged_credits: 94_000}} =
                 charge_repo(provider, sku, launch_at,
                   cache_read: 200_000,
                   cache_write: 1_000,
                   output: 100
                 )

        # Long-context cached tokens: 270_001 * 16 + 1_000 * 0.8 + 1_000 * 20 + 100 * 60 = 4_346_816
        assert {:ok, %{charged_credits: 4_346_816}} =
                 charge_repo(provider, sku, launch_at,
                   input: 270_001,
                   cache_read: 1_000,
                   cache_write: 1_000,
                   output: 100
                 )
      end

      assert {:ok, %{status: "waived_missing_pricing", charged_credits: 0}} =
               charge_repo("openrouter", "openai/" <> base, before_launch, input: 1_000)

      assert {:ok, %{status: "waived_missing_pricing", charged_credits: 0}} =
               charge_repo("opencode", base, before_launch, input: 1_000)
    end

    for {provider, sku} <- [
          {"openrouter", "openai/gpt-6.2-sol"},
          {"opencode", "gpt-6.2-sol"},
          {"azure-openai", "gpt-6.2-sol"}
        ] do
      assert {:ok, %{status: "waived_missing_pricing", charged_credits: 0}} =
               charge_repo(provider, sku, ~U[2026-11-16 23:59:59Z], input: 1_000)
    end
  end

  test "Claude Fable 5.1 and 5.2 (including 1h cache writes) charge across direct and gateway routes" do
    at = ~U[2026-12-10 12:00:00Z]

    usage = [
      input: 1_000,
      cache_read: 1_000,
      cache_write: 100,
      cache_write_1h: 100,
      output: 100
    ]

    # Fable 5.1: 1000*10 + 1000*0.25 + 100*12.5 + 100*20 + 100*50 = 18_500
    for {provider, sku} <- [
          {"anthropic", "claude-fable-5-1"},
          {"openrouter", "anthropic/claude-fable-5.1"},
          {"cloudflare-ai-gateway", "claude-fable-5-1"},
          {"vercel-ai-gateway", "anthropic/claude-fable-5.1"}
        ] do
      assert {:ok, %{charged_credits: 18_500}} = charge_repo(provider, sku, at, usage)
    end

    # Fable 5.2: 1000*8 + 1000*0.2 + 100*10 + 100*16 + 100*40 = 14_800
    for {provider, sku} <- [
          {"anthropic", "claude-fable-5-2"},
          {"openrouter", "anthropic/claude-fable-5.2"},
          {"cloudflare-ai-gateway", "claude-fable-5-2"},
          {"vercel-ai-gateway", "anthropic/claude-fable-5.2"}
        ] do
      assert {:ok, %{charged_credits: 14_800}} = charge_repo(provider, sku, at, usage)
    end

    assert {:ok, %{status: "waived_missing_pricing", charged_credits: 0}} =
             charge_repo("openrouter", "anthropic/claude-fable-5.2", ~U[2026-11-08 23:59:59Z],
               input: 100
             )
  end

  test "Grok 4.7 charges short and long context rates across x-ai, xai, and gateways" do
    at = ~U[2026-12-10 12:00:00Z]

    for {provider, sku} <- [
          {"x-ai", "grok-4.7"},
          {"xai", "grok-4.7"},
          {"openrouter", "x-ai/grok-4.7"},
          {"vercel-ai-gateway", "spacexai/grok-4.7"}
        ] do
      # Short (<= 200_000): 200_000*2 + 100*6 = 400_600
      assert {:ok, %{charged_credits: 400_600}} =
               charge_repo(provider, sku, at, input: 200_000, output: 100)

      # Long (> 200_000): 200_001*4 + 100*12 = 801_204
      assert {:ok, %{charged_credits: 801_204}} =
               charge_repo(provider, sku, at, input: 200_001, output: 100)
    end
  end

  test "existing vendor models resolve through OpenRouter, Cloudflare AI Gateway, and Vercel AI Gateway" do
    dec = ~U[2026-12-10 12:00:00Z]
    nov = ~U[2026-11-28 12:00:00Z]

    # OpenRouter Claude Opus 5.5 with 1h cache write: 1000*4 + 100*8 + 100*20 = 6_800
    assert {:ok, %{charged_credits: 6_800}} =
             charge_repo("openrouter", "anthropic/claude-opus-5.5", dec,
               input: 1_000,
               cache_write_1h: 100,
               output: 100
             )

    # OpenRouter Claude Haiku 5.5 respects 100K context threshold
    assert {:ok, %{charged_credits: 10_500}} =
             charge_repo("openrouter", "anthropic/claude-haiku-5.5", dec,
               input: 100_000,
               output: 1_000
             )

    assert {:ok, %{charged_credits: 52_500}} =
             charge_repo("openrouter", "anthropic/claude-haiku-5.5", dec,
               input: 100_001,
               output: 1_000
             )

    # OpenRouter Gemini 4 Argon respects Nov intro price vs Dec standard price
    assert {:ok, %{charged_credits: 3_100}} =
             charge_repo("openrouter", "google/gemini-4-argon", nov,
               input: 1_000,
               cache_read: 1_000,
               output: 100
             )

    assert {:ok, %{charged_credits: 6_200}} =
             charge_repo("openrouter", "google/gemini-4-argon", dec,
               input: 1_000,
               cache_read: 1_000,
               output: 100
             )

    # Cloudflare AI Gateway OpenAI GPT-6.1 Sol respects 272K threshold
    assert {:ok, %{charged_credits: 544_010}} =
             charge_repo("cloudflare-ai-gateway", "gpt-6.1-sol", dec, input: 272_000, output: 1)

    assert {:ok, %{charged_credits: 1_088_019}} =
             charge_repo("cloudflare-ai-gateway", "gpt-6.1-sol", dec, input: 272_001, output: 1)

    # OpenRouter Kimi / GLM / DeepSeek
    assert {:ok, %{charged_credits: 1_350}} =
             charge_repo("openrouter", "moonshotai/kimi-k2.7-code", dec,
               input: 1_000,
               output: 100
             )

    assert {:ok, %{charged_credits: 1_840}} =
             charge_repo("openrouter", "z-ai/glm-5.2", dec, input: 1_000, output: 100)

    assert {:ok, %{charged_credits: 380}} =
             charge_repo("openrouter", "deepseek/deepseek-chat", dec, input: 1_000, output: 100)

    # OpenRouter DeepSeek Flash (2027 peak weekday: $0.30 input, $1.20 output)
    # 1000 * 0.30 + 100 * 1.20 = 420
    assert {:ok, %{charged_credits: 420}} =
             charge_repo("openrouter", "deepseek/deepseek-flash", ~U[2027-01-04 02:00:00Z],
               input: 1_000,
               output: 100
             )

    # OpenRouter Jev 1.16 (2026 intro: $0.021 input, $0 output)
    # 1000 * 0.021 = 21
    assert {:ok, %{charged_credits: 21}} =
             charge_repo("openrouter", "typesafe/jev-1.16", ~U[2026-12-20 12:00:00Z],
               input: 1_000,
               output: 100
             )
  end

  test "explicit tiered gateway prices outrank tiered vendor prices" do
    at = ~U[2026-12-10 12:00:00Z]

    # Seeded OpenAI rates are 1 for short context and 2 for long context.
    # These OpenRouter fixtures live in this test's sandbox transaction.
    insert_override("input:short_context", 3)

    event = repo_event("openrouter", "openai/gpt-6.1-terra", at, input: 1_000)

    assert {:ok,
            %{
              id: id,
              status: "grace",
              charged_credits: 3_000,
              pricing_components: [%{component: :input, calculated_credits: 3_000}]
            }} = RepoCharges.charge_meter_event(event)

    assert {:ok, %{id: ^id, status: "grace", charged_credits: 3_000, idempotent: true}} =
             RepoCharges.charge_meter_event(event)
  end

  test "flat gateway prices outrank tiered vendor prices and non-pass-through SKUs do not fall back" do
    at = ~U[2026-12-10 12:00:00Z]

    insert_override("input", 3)
    insert_override("output", 9)

    # An explicit flat gateway price beats the tiered upstream price on both sides.
    for {quantity, input_credits} <- [{272_000, 816_000}, {272_001, 816_003}] do
      for usage <- [[input: quantity], [input: quantity, output: 100]] do
        expected = input_credits + 9 * Keyword.get(usage, :output, 0)
        event = repo_event("openrouter", "openai/gpt-6.1-terra", at, usage)

        assert {:ok,
                %{id: id, status: "grace", charged_credits: ^expected, pricing_components: priced}} =
                 RepoCharges.charge_meter_event(event)

        assert Enum.map(priced, &{&1.component, &1.quantity, &1.usd_micros_per_unit}) ==
                 Enum.map(usage, fn {component, quantity} ->
                   {component, quantity, %{input: 3, output: 9}[component]}
                 end)

        assert {:ok, %{id: ^id, status: "grace", charged_credits: ^expected, idempotent: true}} =
                 RepoCharges.charge_meter_event(event)
      end
    end

    # Workers AI, OpenRouter auto-aliases, and modifier-suffixed SKUs must be waived (unpriced)
    for {provider, sku} <- [
          {"openrouter", "openai/gpt-6.1-terra:free"},
          {"openrouter", "openai/gpt-6.1-terra:nitro"},
          {"openrouter", "~openai/gpt-terra-latest"},
          {"cloudflare-ai-gateway", "workers-ai/@cf/zai-org/glm-5.2"}
        ] do
      assert Pricing.catalog_identities(provider, sku) == [{provider, sku}]

      event = repo_event(provider, sku, at, input: 1_000)

      assert {:ok, %{status: "waived_missing_pricing", charged_credits: 0}} =
               RepoCharges.charge_meter_event(event)

      assert {:ok, %{status: "waived_missing_pricing", charged_credits: 0, idempotent: true}} =
               RepoCharges.charge_meter_event(event)
    end
  end

  test "pending OpenRouter GPT-6.1 Terra team workspace charge backfills into member monthly usage idempotently" do
    now = ~U[2026-12-11 05:00:00Z]
    w_start = ~U[2026-12-01 00:00:00Z]
    w_end = ~U[2027-01-01 00:00:00Z]
    metered_at = ~U[2026-12-10 12:00:00Z]
    uniq = SystemsRuntime.Proc.unique_integer([:positive])
    org_id = "org_gw_bf_#{uniq}"
    ws_id = "ws_gw_bf_#{uniq}"
    bft_user_id = "bft_gw_bf_#{uniq}"
    comma_user_id = "usr_gw_bf_#{uniq}"
    org_ba = "ba_teams_#{org_id}"
    pool_ba = "ba_team_pool_#{org_id}"
    member_ba = "ba_team_ws_#{ws_id}"

    assert {:ok, _pool} = TeamWorkspacePools.ensure_pool(org_id, org_ba, repo: Repo)

    window_id = "tpw_gw_bf_#{uniq}"

    Repo.query!(
      """
      INSERT INTO team_workspace_pool_windows (
        id, org_id, pool_billing_account_id, window_index, period_start, period_end, inserted_at
      ) VALUES ($1, $2, $3, 0, $4, $5, now())
      """,
      [window_id, org_id, pool_ba, w_start, w_end]
    )

    {:ok, _grant} =
      Credits.issue_grant(%{
        repo: Repo,
        billing_account_id: pool_ba,
        credits: 80_000_000,
        valid_from: w_start,
        expires_at: w_end,
        source_type: "team_workspace_pool",
        source_id: "grant_gw_bf_#{uniq}",
        source_event_id: "grant_gw_bf_#{uniq}",
        idempotency_key: "test:grant_gw_bf_#{uniq}",
        metadata: %{"team_workspace_pool_test" => true}
      })

    assert {:ok, _cap} =
             TeamWorkspacePools.upsert_member_cap(%{
               repo: Repo,
               org_id: org_id,
               bft_user_id: bft_user_id,
               comma_user_id: comma_user_id,
               workspace_id: ws_id,
               member_billing_account_id: member_ba,
               pool_billing_account_id: pool_ba,
               binding_id: "bind_gw_bf_#{uniq}",
               binding_version: 1,
               cap_credits: 80_000_000,
               actor_user_id: "admin_1",
               at: w_start
             })

    source_key = "llm:pending_openrouter_terra:#{uniq}"

    snapshot = %{
      "billing_account_id" => member_ba,
      "source_key" => source_key,
      "resource_kind" => "llm",
      "provider" => "openrouter",
      "sku" => "openai/gpt-6.1-terra",
      "metered_at" => DateTime.to_iso8601(metered_at),
      "authorized_at" => DateTime.to_iso8601(metered_at),
      "binding_version" => 1,
      "surface" => "comma",
      "product_owner_type" => "workspace",
      "product_owner_id" => ws_id,
      "pending_reason" => "pool_window_grant_pending",
      "meter_components" => [
        %{"component" => "input", "meter_unit" => "token", "quantity" => 10_000},
        %{"component" => "cache_read", "meter_unit" => "token", "quantity" => 20_000},
        %{"component" => "output", "meter_unit" => "token", "quantity" => 2_000}
      ]
    }

    # Simulate an existing pending_meter_charges row created before pricing landed
    Repo.query!(
      """
      INSERT INTO pending_meter_charges (
        id, billing_account_id, source_key, resource_kind, provider, sku,
        meter_snapshot, status, metered_at, expires_at, inserted_at
      ) VALUES ($1, $2, $3, 'llm', 'openrouter', 'openai/gpt-6.1-terra',
                $4, 'pending', $5, $6, now())
      """,
      [
        "pending_gw_bf_#{uniq}",
        member_ba,
        source_key,
        snapshot,
        metered_at,
        ~U[2027-01-10 12:00:00Z]
      ]
    )

    # Expected: 10_000*1 + 20_000*0.05 + 2_000*5 = 21_000 credits
    summary = PricingBackfill.run(%{repo: Repo, now: now, limit: 100})
    assert summary.charged_count >= 1

    assert [[21_000]] =
             Repo.query!(
               "SELECT used_credits FROM team_workspace_member_usage_windows WHERE org_id = $1 AND bft_user_id = $2 AND window_id = $3",
               [org_id, bft_user_id, window_id]
             ).rows

    assert [[0]] =
             Repo.query!(
               "SELECT count(*) FROM pending_meter_charges WHERE billing_account_id = $1 AND source_key = $2",
               [member_ba, source_key]
             ).rows

    # Re-sending the same source_key is idempotent and does not double-charge
    assert {:ok, %{idempotent: true, charged_credits: 21_000}} =
             RepoCharges.charge_meter_event(%{
               repo: Repo,
               billing_account_id: member_ba,
               source_key: source_key,
               resource_kind: "llm",
               provider: "openrouter",
               sku: "openai/gpt-6.1-terra",
               metered_at: metered_at,
               authorized_at: metered_at,
               binding_version: 1,
               surface: "comma",
               product_owner_type: "workspace",
               product_owner_id: ws_id,
               typed_sink: false,
               meter_components: [
                 %{component: :input, meter_unit: :token, quantity: 10_000},
                 %{component: :cache_read, meter_unit: :token, quantity: 20_000},
                 %{component: :output, meter_unit: :token, quantity: 2_000}
               ]
             })

    assert [[21_000]] =
             Repo.query!(
               "SELECT used_credits FROM team_workspace_member_usage_windows WHERE org_id = $1 AND bft_user_id = $2 AND window_id = $3",
               [org_id, bft_user_id, window_id]
             ).rows
  end

  defp insert_override(component, rate) do
    Repo.query!(
      """
      INSERT INTO meter_pricing_catalog
        (id, resource_kind, provider, sku, component, meter_unit, usd_micros_per_unit,
         credits_per_usd, effective_at, expires_at, version)
      VALUES
        ($1, 'llm', 'openrouter', 'openai/gpt-6.1-terra', $2, 'token', $3::integer, 1000000,
         TIMESTAMPTZ '2026-12-10 00:00:00Z', NULL, 'test-gateway-override')
      """,
      ["test-gateway-override:#{component}", component, rate]
    )
  end

  defp charge_repo(provider, sku, at, usage, opts \\ []) do
    provider
    |> repo_event(sku, at, usage, opts)
    |> RepoCharges.charge_meter_event()
  end

  defp repo_event(provider, sku, at, usage, opts \\ []) do
    uniq = SystemsRuntime.Proc.unique_integer([:positive])
    account_id = Keyword.get(opts, :account_id, "acct_gw_#{uniq}")
    source_key = Keyword.get(opts, :source_key, "src_gw_#{uniq}")

    %{
      repo: Repo,
      billing_account_id: account_id,
      source_key: source_key,
      resource_kind: "llm",
      provider: provider,
      sku: sku,
      metered_at: at,
      surface: "comma",
      product_owner_type: "workspace",
      product_owner_id: "ws_gw_#{uniq}",
      typed_sink: false,
      meter_components:
        Enum.map(usage, fn {component, qty} ->
          %{component: component, meter_unit: :token, quantity: qty}
        end)
    }
  end
end
