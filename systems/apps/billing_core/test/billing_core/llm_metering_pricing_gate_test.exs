defmodule BillingCore.LLMMeteringPricingGateTest do
  use SystemsClock.Case, async: false

  use SystemsClock.Test, scope: ["Elixir.SalixStore", "Elixir.BillingCore"]

  alias BillingCore.{LLMMetering, Repo}

  defmodule FailingPricingSQL do
    def query!(_repo, _sql, _params, _opts), do: raise(DBConnection.ConnectionError, "down")
  end

  defmodule FreeRouterPolicy do
    def free_call?(_attrs), do: {:ok, true}
  end

  setup_all do
    unless SystemsRuntime.Proc.whereis(Repo), do: start_supervised!(Repo)
    Ecto.Migrator.run(Repo, :up, all: true)
    Ecto.Adapters.SQL.Sandbox.mode(Repo, :manual)
    :ok
  end

  setup do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(Repo)
    Ecto.Adapters.SQL.Sandbox.mode(Repo, {:shared, self()})
    BillingCore.PricingCoverage.Cache.clear()

    on_exit(fn ->
      Ecto.Adapters.SQL.Sandbox.mode(Repo, :manual)
    end)

    :ok
  end

  describe "check_route_pricing/1" do
    test "refuses unpriced route with pricing_unavailable and missing_components" do
      assert {:error, {:billing_unavailable, decision}} =
               LLMMetering.check_route_pricing(%{
                 provider: "openai",
                 sku: "unpriced-test-model-xyz",
                 billing_account_id: "acct_pricing_gate"
               })

      assert decision.allowed? == false
      assert decision.reason == "pricing_unavailable"
      assert decision.resource_kind == :llm
      assert decision.provider == "openai"
      assert decision.sku == "unpriced-test-model-xyz"
      assert decision.missing_components == ["input", "output"]
    end

    test "refuses Anthropic route missing cache_write_1h" do
      now = SystemsClock.utc_now()
      effective_at = DateTime.add(now, -60, :second)
      sku = "claude-test-no-1h-#{SystemsRuntime.Proc.unique_integer([:positive])}"

      for comp <- ~w(input output cache_read cache_write) do
        insert_price!("anthropic", sku, comp, effective_at)
      end

      assert {:error, {:billing_unavailable, decision}} =
               LLMMetering.check_route_pricing(%{
                 provider: "anthropic",
                 sku: sku
               })

      assert decision.reason == "pricing_unavailable"
      assert decision.missing_components == ["cache_write_1h"]
    end

    test "refuses context-tiered model missing :long_context rows" do
      # gpt-6-astra is context-tiered; use an in-memory catalog with only short_context.
      now = SystemsClock.utc_now()
      effective_at = DateTime.add(now, -60, :second)

      short_only_catalog =
        for comp <- ~w(input:short_context output:short_context) do
          %{
            resource_kind: "llm",
            provider: "openai",
            sku: "gpt-6-astra",
            component: comp,
            meter_unit: "token",
            effective_at: effective_at,
            expires_at: nil,
            usd_micros_per_unit: Decimal.new("1.0")
          }
        end

      assert {:error, {:billing_unavailable, decision}} =
               LLMMetering.check_route_pricing(%{
                 provider: "openai",
                 sku: "gpt-6-astra",
                 catalog: short_only_catalog
               })

      assert decision.reason == "pricing_unavailable"
      assert "input:long_context" in decision.missing_components
      assert "output:long_context" in decision.missing_components
    end

    test "allows priced direct routes including gateway passthrough and complete Claude" do
      assert :ok ==
               LLMMetering.check_route_pricing(%{
                 provider: "openrouter",
                 sku: "openai/gpt-6.1-terra"
               })

      assert :ok ==
               LLMMetering.check_route_pricing(%{
                 provider: "anthropic",
                 sku: "claude-opus-5-6"
               })
    end

    test "fails closed with pricing_lookup_unavailable on DB error" do
      assert {:error, {:billing_unavailable, decision}} =
               LLMMetering.check_route_pricing(%{
                 provider: "openai",
                 sku: "gpt-5.6-sol",
                 sql_runner: FailingPricingSQL
               })

      assert decision.allowed? == false
      assert decision.reason == "pricing_lookup_unavailable"
      refute Map.has_key?(decision, :missing_components)
    end
  end

  describe "before_llm_call/1 direct route pricing gate" do
    test "blocks unpriced direct route and allows priced direct routes" do
      account_id = create_funded_account!()

      base = %{
        billing_account_id: account_id,
        surface: "comma",
        product_owner_type: "workspace",
        product_owner_id: "ws_#{account_id}",
        credential_scope: "platform",
        force_refresh: true
      }

      assert {:error, {:billing_unavailable, decision}} =
               LLMMetering.before_llm_call(
                 Map.merge(base, %{provider: "openai", model: "unpriced-direct-model-1"})
               )

      assert decision.reason == "pricing_unavailable"
      assert decision.missing_components == ["input", "output"]

      assert {:ok, %{allowed?: true}} =
               LLMMetering.before_llm_call(
                 Map.merge(base, %{provider: "openrouter", model: "openai/gpt-6.1-terra"})
               )

      assert {:ok, %{allowed?: true}} =
               LLMMetering.before_llm_call(
                 Map.merge(base, %{provider: "anthropic", model: "claude-opus-5-6"})
               )
    end

    test "paid calls estimate input plus output unless an explicit estimate is supplied" do
      account_id = create_funded_account!()
      sku = "estimated-token-model"
      effective_at = DateTime.add(SystemsClock.utc_now(), -60)

      for component <- ~w(input output), do: insert_price!("openai", sku, component, effective_at)

      fact = %{
        billing_account_id: account_id,
        provider: "openai",
        sku: sku,
        input_tokens: 700_000,
        max_output_tokens: 300_000
      }

      assert {:ok, %{allowed?: true}} = LLMMetering.before_llm_call(fact)

      assert {:error, {:billing_unavailable, %{reason: "insufficient_credits"}}} =
               LLMMetering.before_llm_call(%{fact | max_output_tokens: 300_001})

      assert {:ok, %{allowed?: true}} =
               LLMMetering.before_llm_call(
                 Map.merge(fact, %{max_output_tokens: 300_001, estimated_credits: 1})
               )

      assert {:ok, %{allowed?: true}} =
               LLMMetering.before_llm_call(
                 Map.merge(fact, %{sku: "unpriced-estimate", platform_route: true})
               )
    end

    test "exempt paths bypass direct route pricing check" do
      account_id = create_funded_account!()

      unpriced = %{
        billing_account_id: account_id,
        surface: "comma",
        product_owner_type: "workspace",
        product_owner_id: "ws_#{account_id}",
        provider: "openai",
        model: "unpriced-exempt-model",
        credential_scope: "platform",
        force_refresh: true
      }

      # 1. BYOK / tenant_funded?
      assert :ok ==
               LLMMetering.before_llm_call(Map.put(unpriced, :tenant_account_pool, true))

      assert :ok ==
               LLMMetering.before_llm_call(Map.put(unpriced, :credential_scope, "tenant"))

      # 2. settlement: "record"
      assert {:ok, %{allowed?: true}} =
               LLMMetering.before_llm_call(Map.put(unpriced, :settlement, "record"))

      # 3. platform_route: true (checked per outbound key in AccountPool.platform_attempts)
      assert {:ok, %{allowed?: true}} =
               LLMMetering.before_llm_call(Map.put(unpriced, :platform_route, true))

      # 4. model_purpose: :decision and :billing_probe
      assert {:ok, %{allowed?: true}} =
               LLMMetering.before_llm_call(Map.put(unpriced, :model_purpose, :decision))

      assert {:ok, %{allowed?: true}} =
               LLMMetering.before_llm_call(Map.put(unpriced, :model_purpose, :billing_probe))

      # 5. free_router_model
      prev_policy = SystemsRuntime.get_env(:billing_core, :llm_billing_policy)

      on_exit(fn ->
        if is_nil(prev_policy),
          do: SystemsRuntime.delete_env(:billing_core, :llm_billing_policy),
          else: SystemsRuntime.put_env(:billing_core, :llm_billing_policy, prev_policy)
      end)

      SystemsRuntime.put_env(:billing_core, :llm_billing_policy, FreeRouterPolicy)

      assert {:ok, %{allowed?: true, billing_exemption: "free_router_model"}} =
               LLMMetering.before_llm_call(unpriced)

      if is_nil(prev_policy),
        do: SystemsRuntime.delete_env(:billing_core, :llm_billing_policy),
        else: SystemsRuntime.put_env(:billing_core, :llm_billing_policy, prev_policy)

      # 6. allowed_unlimited
      unlimited_account = create_unlimited_account!()

      assert {:ok, %{allowed?: true, reason: "allowed_unlimited"}} =
               LLMMetering.before_llm_call(%{
                 unpriced
                 | billing_account_id: unlimited_account,
                   product_owner_id: "ws_#{unlimited_account}"
               })

      # 7. placeholder SKUs used by preflight/runtime checks
      assert {:ok, %{allowed?: true}} =
               LLMMetering.before_llm_call(
                 unpriced
                 |> Map.delete(:model)
                 |> Map.merge(%{provider: "runtime", sku: "llm"})
               )

      assert {:ok, %{allowed?: true}} =
               LLMMetering.before_llm_call(
                 unpriced
                 |> Map.delete(:sku)
                 |> Map.merge(%{provider: "runtime", model: "llm"})
               )

      assert {:ok, %{allowed?: true}} =
               LLMMetering.before_llm_call(
                 unpriced
                 |> Map.delete(:model)
                 |> Map.merge(%{provider: "runtime", sku: "runtime-minimum"})
               )
    end
  end

  test "one logical model uses one public price and remainder across provider deployments" do
    alias BillingCore.PriceCatalog

    %{"entries" => entries} = manifest = JSON.decode!(PriceCatalog.contents!())
    cutoff = "2027-01-04T10:00:00Z"

    flash =
      Enum.filter(entries, fn row ->
        row["sku"] == "deepseek-flash" and row["effective_at"] <= cutoff
      end)

    assert :ok = PriceCatalog.project(Repo, JSON.encode!(%{manifest | "entries" => flash}))

    account_id = create_funded_account!()
    off_peak = ~U[2027-01-04 04:00:00Z]
    peak = ~U[2027-01-04 01:00:00Z]

    for {at, rate} <- [{off_peak, "0.15"}, {peak, "0.30"}] do
      assert %{rows: [[amount]]} =
               Repo.query!(
                 """
                 SELECT usd_micros_per_unit FROM meter_pricing_catalog
                 WHERE resource_kind = 'llm' AND provider = 'catalog'
                   AND sku = 'deepseek-flash' AND component = 'input'
                   AND effective_at <= $1 AND (expires_at IS NULL OR expires_at > $1)
                 ORDER BY effective_at DESC LIMIT 1
                 """,
                 [at]
               )

      assert Decimal.equal?(amount, Decimal.new(rate))
    end

    for {provider, sku, expected} <- [
          {"cloudflare-ai-gateway", "override-primary", 0},
          {"openrouter", "override-fallback", 1}
        ] do
      fact = %{
        billing_account_id: account_id,
        surface: "comma",
        product_owner_type: "workspace",
        product_owner_id: "ws_#{account_id}",
        catalog_id: "deepseek-flash",
        provider: provider,
        sku: sku,
        source_key: "catalog-#{provider}",
        metered_at: off_peak,
        usage: %{prompt_tokens: 4}
      }

      assert :ok = LLMMetering.check_route_pricing(Map.put(fact, :at, off_peak))
      assert {:ok, %{charged_credits: ^expected}} = LLMMetering.deliver_charge(fact)
    end

    assert %{rows: [["catalog", "deepseek-flash", remainder]]} =
             Repo.query!(
               """
               SELECT provider, sku, remainder_credits FROM meter_rounding_remainders
               WHERE billing_account_id = $1
               """,
               [account_id]
             )

    assert Decimal.equal?(remainder, Decimal.new("0.2"))

    assert %{rows: [["deepseek", "deepseek-flash"], ["deepseek", "deepseek-flash"]]} =
             Repo.query!(
               "SELECT provider, sku FROM credit_ledger WHERE billing_account_id = $1",
               [account_id]
             )

    insert_price!("openrouter", "legacy-event", "input", DateTime.add(off_peak, -1))

    assert {:ok, %{charged_credits: 4}} =
             LLMMetering.deliver_charge(%{
               billing_account_id: account_id,
               surface: "comma",
               product_owner_type: "workspace",
               product_owner_id: "ws_#{account_id}",
               provider: "openrouter",
               sku: "legacy-event",
               source_key: "legacy-event",
               metered_at: off_peak,
               usage: %{prompt_tokens: 4}
             })
  end

  defp insert_price!(provider, sku, component, effective_at) do
    id =
      "gate-test:#{provider}:#{sku}:#{component}:#{SystemsRuntime.Proc.unique_integer([:positive])}"

    Ecto.Adapters.SQL.query!(
      Repo,
      """
      INSERT INTO meter_pricing_catalog
        (id, resource_kind, provider, sku, component, meter_unit, usd_micros_per_unit,
         credits_per_usd, effective_at, expires_at, version)
      VALUES ($1, 'llm', $2, $3, $4, 'token', 1.0, 1000000, $5, NULL, 'gate-test')
      """,
      [id, provider, sku, component, effective_at]
    )
  end

  defp create_funded_account! do
    uniq = SystemsRuntime.Proc.unique_integer([:positive])
    account_id = "ba_gate_#{uniq}"
    now = SystemsClock.utc_now()

    :ok =
      BillingCore.Accounts.ensure_account(%{
        repo: Repo,
        billing_account_id: account_id,
        surface: "comma",
        product_owner_type: "workspace",
        product_owner_id: "ws_#{account_id}"
      })

    {:ok, _} =
      BillingCore.Credits.issue_grant(%{
        repo: Repo,
        billing_account_id: account_id,
        idempotency_key: "grant_gate_#{uniq}",
        credits: 1_000_000,
        valid_from: DateTime.add(now, -60, :second),
        source_type: "test",
        source_id: "src_#{uniq}",
        source_event_id: "evt_#{uniq}",
        package_code: "test_metered",
        package_version: "1",
        policy_snapshot: %{"entitlement_mode" => "metered"},
        priority: 10
      })

    account_id
  end

  defp create_unlimited_account! do
    uniq = SystemsRuntime.Proc.unique_integer([:positive])
    account_id = "ba_gate_unlim_#{uniq}"
    now = SystemsClock.utc_now()

    :ok =
      BillingCore.Accounts.ensure_account(%{
        repo: Repo,
        billing_account_id: account_id,
        surface: "comma",
        product_owner_type: "workspace",
        product_owner_id: "ws_#{account_id}"
      })

    {:ok, _} =
      BillingCore.Credits.issue_grant(%{
        repo: Repo,
        billing_account_id: account_id,
        idempotency_key: "grant_gate_unlim_#{uniq}",
        credits: 0,
        valid_from: DateTime.add(now, -60, :second),
        source_type: "test",
        source_id: "src_unlim_#{uniq}",
        source_event_id: "evt_unlim_#{uniq}",
        package_code: "test_unlimited",
        package_version: "1",
        policy_snapshot: %{"usage_credits" => %{"mode" => "unlimited_metered"}},
        priority: 1
      })

    account_id
  end
end
