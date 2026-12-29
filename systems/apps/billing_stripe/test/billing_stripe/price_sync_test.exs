defmodule BillingStripe.PriceSyncTest do
  use SystemsClock.Case, async: false

  setup do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(BillingCore.Repo)
    prev_secret = SystemsRuntime.get_env(:billing_stripe, :secret_key)
    prev_api = SystemsRuntime.get_env(:billing_stripe, :stripe_api)

    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      "DELETE FROM billing_provider_prices WHERE provider_lookup_key LIKE 'test_%'",
      []
    )

    SystemsRuntime.put_env(:billing_stripe, :secret_key, "sk_test_secret")
    SystemsRuntime.put_env(:billing_stripe, :stripe_api, BillingStripe.TestAPI)

    start_supervised!(%{
      id: BillingStripe.TestAPI.Recorder,
      start: {Agent, :start_link, [fn -> [] end, [name: BillingStripe.TestAPI.Recorder]]}
    })

    on_exit(fn ->
      restore_env(:secret_key, prev_secret)
      restore_env(:stripe_api, prev_api)
    end)

    :ok
  end

  test "syncs a catalog to local package versions, creates missing Stripe prices, and stores mappings" do
    assert {:ok, summary} = BillingStripe.sync_prices(catalog())

    assert length(summary.local.versions) == 2
    assert length(summary.provider_prices) == 2

    calls = stripe_calls()

    assert Enum.count(calls, &match?({:list_prices, _, _}, &1)) == 4
    assert Enum.count(calls, &match?({:product, _, _}, &1)) == 2
    assert Enum.count(calls, &match?({:price, _, _}, &1)) == 2

    {:product, value_product, value_product_opts} =
      Enum.find(calls, fn
        {:product, %{metadata: %{provider_lookup_key: "test_value_v1"}}, _opts} -> true
        _ -> false
      end)

    assert value_product.name == "Test Value"
    assert value_product_opts[:idempotency_key] == "billing:stripe:product:comma:test_value"

    {:price, value_price, _opts} =
      Enum.find(calls, fn
        {:price, %{lookup_key: "test_value_v1"}, _opts} -> true
        _ -> false
      end)

    assert value_price.unit_amount == 2_000
    assert value_price.currency == "usd"
    assert value_price.nickname == "Test Value"
    assert value_price.recurring == %{interval: "month"}

    {:price, _value_price, value_price_opts} =
      Enum.find(calls, fn
        {:price, %{lookup_key: "test_value_v1"}, _opts} -> true
        _ -> false
      end)

    assert value_price_opts[:idempotency_key] == "billing:stripe:price:test_value_v1"

    assert {:ok, plan} =
             BillingCommerce.get_provider_plan(%{
               surface: "comma",
               provider: "stripe",
               provider_lookup_key: "test_value_v1"
             })

    assert plan.provider_price_id =~ "price_"
    assert plan.amount_minor == 2_000
  end

  test "permanent pack prices share a product and sync without a recurring interval" do
    package = Comma.Billing.PricingV1.catalog()
    versions = Enum.filter(package.versions, &(&1.package_code == "comma_credits"))

    packs = %{
      package
      | packages: Enum.filter(package.packages, &(&1.code == "comma_credits")),
        versions: versions
    }

    assert {:ok, first} = BillingStripe.sync_prices(packs)
    assert {:ok, second} = BillingStripe.sync_prices(packs)

    assert Enum.map(first.provider_prices, & &1.provider_price_id) ==
             Enum.map(second.provider_prices, & &1.provider_price_id)

    currencies_and_totals =
      for {:price, params, _opts} <- stripe_calls() do
        refute Map.has_key?(params, :recurring)
        {params.currency, params.unit_amount}
      end

    assert Enum.sort(currencies_and_totals) ==
             [{"usd", 1_000}, {"usd", 5_000}, {"usd", 10_000}, {"usd", 50_000}]

    assert Enum.count(stripe_calls(), &match?({:product, _, _}, &1)) == 1

    assert {:ok, _} = BillingCommerce.sync_local_pricing_catalog(package)
    assert {:ok, _} = BillingCommerce.sync_local_pricing_catalog(package)
  end

  test "explicit sync hides and restores prices without replacing historical mappings" do
    assert {:ok, first} = BillingStripe.sync_prices(catalog())
    price_ids = Enum.map(first.provider_prices, & &1.provider_price_id)

    for enabled <- ["false", "true"] do
      Agent.update(BillingStripe.TestAPI.Recorder, fn calls ->
        Enum.map(calls, fn
          {:price, params, opts} ->
            {:price, Map.put(params, :metadata, %{comma_purchasable: enabled}), opts}

          call ->
            call
        end)
      end)

      assert {:ok, synced} = BillingStripe.sync_prices(catalog())
      assert Enum.map(synced.provider_prices, & &1.provider_price_id) == price_ids

      assert Enum.all?(
               synced.provider_prices,
               &(&1.metadata["comma_purchasable"] == (enabled == "true"))
             )

      assert Enum.count(stripe_calls(), &match?({:price, _, _}, &1)) == 2
    end
  end

  test "monthly and annual prices share a product and reruns reuse both prices" do
    original = catalog()
    monthly = hd(original.versions)

    annual = %{
      monthly
      | version: "annual",
        billing_period: "year",
        amount_minor: 20_000,
        provider_lookup_key: "test_value_annual"
    }

    catalog = %{original | versions: [monthly, annual, List.last(original.versions)]}
    assert {:ok, result} = BillingStripe.sync_prices(catalog)
    [month, year, _] = result.provider_prices
    assert month.metadata["stripe_product_id"] == year.metadata["stripe_product_id"]
    assert {:ok, _} = BillingStripe.sync_prices(catalog)
    calls = stripe_calls()
    assert Enum.count(calls, &match?({:product, _, _}, &1)) == 2
    assert Enum.count(calls, &match?({:price, _, _}, &1)) == 3
  end

  test "pre-sync keeps the exclusive personal price closed until its sale flag is synchronized" do
    %{packages: packages} = catalog = Comma.Billing.PricingV1.catalog()
    key = "comma_personal_monthly_v2"
    personal = Comma.Billing.PricingV1.version_for_key(key)
    package = Enum.find(packages, &(&1.code == "comma_personal"))
    catalog = %{catalog | packages: [package], versions: [personal]}

    assert {:ok, %{provider_prices: [%{metadata: %{"comma_purchasable" => false}}]}} =
             BillingStripe.sync_prices(catalog)

    assert {:price,
            %{
              metadata: created_metadata,
              lookup_key: ^key,
              unit_amount: 990,
              recurring: %{interval: "month"},
              tax_behavior: "exclusive"
            }, _} =
             Enum.find(stripe_calls(), &match?({:price, _, _}, &1))

    refute Map.has_key?(created_metadata, :comma_purchasable)
    opts = [dry_run: true, verify_local_mapping: true]
    sale_check = [dry_run: true, require_purchasable: true]

    assert {:ok, %{provider_prices: [%{metadata: %{"comma_purchasable" => false}}]}} =
             BillingStripe.sync_prices(catalog, opts)

    assert {:error, {:provider_price_not_purchasable, ^key}} =
             BillingStripe.sync_prices(catalog, sale_check)

    Agent.update(BillingStripe.TestAPI.Recorder, fn calls ->
      Enum.map(calls, fn
        {:price, params, opts} ->
          {:price, put_in(params, [:metadata, :comma_purchasable], "true"), opts}

        call ->
          call
      end)
    end)

    assert {:error, {:provider_price_mapping_conflict, ^key}} =
             BillingStripe.sync_prices(catalog, sale_check)

    assert {:ok, _} = BillingStripe.sync_prices(catalog)

    assert {:ok, %{provider_prices: [%{metadata: %{"comma_purchasable" => true}}]}} =
             BillingStripe.sync_prices(catalog, sale_check)

    Agent.update(BillingStripe.TestAPI.Recorder, fn calls ->
      Enum.map(calls, fn
        {:price, params, opts} -> {:price, %{params | tax_behavior: "inclusive"}, opts}
        call -> call
      end)
    end)

    assert {:error, {:provider_price_drift, ^key, :tax_behavior}} =
             BillingStripe.sync_prices(catalog, opts)
  end

  test "local catalog sync accepts the existing Personal v1 terms and adds v2" do
    catalog = Comma.Billing.PricingV1.catalog()
    v1 = Comma.Billing.PricingV1.version_for_key("comma_personal_monthly_v1")
    previous = %{catalog | versions: [v1]}
    assert {:ok, _} = BillingCommerce.sync_local_pricing_catalog(previous)
    assert BillingCommerce.PricingSync.catalog_current?(previous)
    refute BillingCommerce.PricingSync.catalog_current?(catalog)

    assert {:ok, _} = BillingCommerce.sync_local_pricing_catalog(catalog)
    assert BillingCommerce.PricingSync.catalog_current?(previous)
    assert BillingCommerce.PricingSync.catalog_current?(catalog)
  end

  test "a bridge price must point at a product marked bridge" do
    %{packages: [package | _], versions: [version | _]} = catalog()
    package = %{package | surface: "bridge"}
    version = %{version | surface: "bridge"} |> Map.put(:tax_behavior, "exclusive")
    catalog = %{catalog() | packages: [package], versions: [version]}

    assert {:ok, _} = BillingStripe.sync_prices(catalog)

    assert {:ok, _} =
             BillingStripe.sync_prices(catalog, dry_run: true, verify_local_mapping: true)

    Agent.update(BillingStripe.TestAPI.Recorder, fn calls ->
      Enum.map(calls, fn
        {:product, params, opts} ->
          {:product, put_in(params, [:metadata, :surface], "comma"), opts}

        call ->
          call
      end)
    end)

    assert {:error, {:provider_product_drift, "test_value"}} =
             BillingStripe.sync_prices(catalog, dry_run: true)
  end

  test "fails fast when an existing Stripe lookup key points at incompatible terms" do
    SystemsRuntime.put_env(:billing_stripe, :stripe_api, __MODULE__.DriftAPI)

    assert {:error, {:provider_price_drift, "test_value_v1", :amount}} =
             BillingStripe.sync_prices(catalog())
  end

  test "release sync keeps local catalog when Stripe credentials are not configured" do
    SystemsRuntime.delete_env(:billing_stripe, :secret_key)

    assert [
             %{
               local: local,
               provider: "stripe",
               provider_prices: [],
               provider_sync: :skipped,
               reason: :stripe_not_configured
             }
           ] = BillingStripe.Release.sync_catalog(catalog())

    assert length(local.packages) == 2
    assert length(local.versions) == 2
    assert stripe_calls() == []
  end

  test "release provider sync fails closed when Stripe credentials are required" do
    SystemsRuntime.delete_env(:billing_stripe, :secret_key)

    assert_raise RuntimeError, ~r/:stripe_not_configured/, fn ->
      BillingStripe.Release.sync_catalog(catalog(), require_provider: true)
    end
  end

  test "dry run plans first rollout without creating products or prices" do
    assert {:ok, summary} = BillingStripe.sync_prices(catalog(), dry_run: true)

    assert Enum.map(summary.provider_plan, & &1.action) == [:create, :create]
    assert summary.provider_prices == []

    calls = stripe_calls()
    assert Enum.any?(calls, &match?({:list_prices, _, _}, &1))
    refute Enum.any?(calls, &match?({:product, _, _}, &1))
    refute Enum.any?(calls, &match?({:price, _, _}, &1))
  end

  test "dry run validates provider state without creating products or prices" do
    SystemsRuntime.put_env(:billing_stripe, :stripe_api, __MODULE__.ExistingPriceAPI)

    assert {:ok, summary} = BillingStripe.sync_prices(catalog(), dry_run: true)

    assert Enum.map(summary.provider_plan, & &1.action) == [:reuse, :reuse]

    assert Enum.map(summary.provider_prices, & &1.provider_lookup_key) == [
             "test_value_v1",
             "test_addon_v1"
           ]

    calls = stripe_calls()
    assert Enum.any?(calls, &match?({:list_prices, _, _}, &1))
    refute Enum.any?(calls, &match?({:product, _, _}, &1))
    refute Enum.any?(calls, &match?({:price, _, _}, &1))
  end

  test "dry run can require persisted local mappings for post-mutation verification" do
    SystemsRuntime.put_env(:billing_stripe, :stripe_api, __MODULE__.ExistingPriceAPI)

    assert {:error, {:provider_price_mapping_missing, "test_value_v1"}} =
             BillingStripe.sync_prices(catalog(),
               dry_run: true,
               verify_local_mapping: true
             )
  end

  defmodule DriftAPI do
    @behaviour BillingStripe.API

    def list_prices(%{lookup_keys: ["test_value_v1"]}, _opts) do
      {:ok,
       %{
         data: [
           %{
             id: "price_drift",
             lookup_key: "test_value_v1",
             currency: "usd",
             unit_amount: 1,
             type: "recurring",
             recurring: %{interval: "month"},
             product: "prod_drift"
           }
         ]
       }}
    end

    def list_prices(_params, _opts), do: {:ok, %{data: []}}
    def create_product(_params, _opts), do: {:ok, %{id: "prod_unused"}}
    def create_price(_params, _opts), do: {:ok, %{id: "price_unused"}}
    def create_customer(_params, _opts), do: {:error, :unused}
    def create_checkout_session(_params, _opts), do: {:error, :unused}
    def create_customer_portal(_params, _opts), do: {:error, :unused}
    def retrieve_subscription(_subscription_id, _params, _opts), do: {:error, :unused}
    def retrieve_payment_intent(_payment_intent_id, _params, _opts), do: {:error, :unused}

    def construct_webhook_event(_payload, _signature, _secret, _tolerance, _opts),
      do: {:error, :unused}
  end

  defmodule ExistingPriceAPI do
    @behaviour BillingStripe.API

    def list_prices(%{lookup_keys: [lookup_key]}, _opts) do
      Agent.update(
        BillingStripe.TestAPI.Recorder,
        &[
          {:list_prices, %{lookup_keys: [lookup_key]}, []} | &1
        ]
      )

      amount = if lookup_key == "test_value_v1", do: 2_000, else: 499
      recurring = if lookup_key == "test_value_v1", do: %{interval: "month"}, else: nil

      {:ok,
       %{
         data: [
           %{
             id: "price_existing_" <> lookup_key,
             lookup_key: lookup_key,
             currency: "usd",
             unit_amount: amount,
             type: if(recurring, do: "recurring", else: "one_time"),
             recurring: recurring,
             product: %{
               id: "prod_existing_" <> lookup_key,
               name: if(lookup_key == "test_value_v1", do: "Test Value", else: "Test Add-On"),
               metadata: %{
                 package_code:
                   if(lookup_key == "test_value_v1", do: "test_value", else: "test_addon"),
                 surface: "comma"
               }
             }
           }
         ]
       }}
    end

    def create_product(_params, _opts), do: {:error, :unexpected_mutation}
    def create_price(_params, _opts), do: {:error, :unexpected_mutation}
    def create_customer(_params, _opts), do: {:error, :unused}
    def create_checkout_session(_params, _opts), do: {:error, :unused}
    def create_customer_portal(_params, _opts), do: {:error, :unused}
    def retrieve_subscription(_subscription_id, _params, _opts), do: {:error, :unused}
    def retrieve_payment_intent(_payment_intent_id, _params, _opts), do: {:error, :unused}

    def construct_webhook_event(_payload, _signature, _secret, _tolerance, _opts),
      do: {:error, :unused}
  end

  defmodule TransientAPI do
    @behaviour BillingStripe.API

    def list_prices(params, opts) do
      attempts =
        Agent.get_and_update(__MODULE__.Counter, fn count ->
          {count, count + 1}
        end)

      if attempts < 1 do
        {:error,
         %Stripe.Error{
           source: :stripe,
           code: :rate_limit_error,
           extra: %{http_status: 429},
           message: "rate limited"
         }}
      else
        BillingStripe.TestAPI.list_prices(params, opts)
      end
    end

    def create_product(params, opts), do: BillingStripe.TestAPI.create_product(params, opts)
    def create_price(params, opts), do: BillingStripe.TestAPI.create_price(params, opts)
    def create_customer(params, opts), do: BillingStripe.TestAPI.create_customer(params, opts)

    def create_checkout_session(params, opts),
      do: BillingStripe.TestAPI.create_checkout_session(params, opts)

    def create_customer_portal(params, opts),
      do: BillingStripe.TestAPI.create_customer_portal(params, opts)

    def retrieve_subscription(subscription_id, params, opts),
      do: BillingStripe.TestAPI.retrieve_subscription(subscription_id, params, opts)

    def retrieve_payment_intent(payment_intent_id, params, opts),
      do: BillingStripe.TestAPI.retrieve_payment_intent(payment_intent_id, params, opts)

    def construct_webhook_event(payload, signature, secret, tolerance, opts),
      do:
        BillingStripe.TestAPI.construct_webhook_event(payload, signature, secret, tolerance, opts)
  end

  defp stripe_calls do
    BillingStripe.TestAPI.Recorder
    |> Agent.get(&Enum.reverse/1)
  end

  defp catalog do
    %{
      name: "stripe_price_sync_test",
      provider: "stripe",
      packages: [
        package("test_value", "Test Value", "Test monthly plan."),
        package("test_addon", "Test Add-On", "Test one-time credit pack.")
      ],
      versions: [
        version(
          "test_value",
          "Test Value",
          "test_value_v1",
          "subscription",
          "month",
          20_000_000,
          2_000
        ),
        version("test_addon", "Test Add-On", "test_addon_v1", "one_time", "once", 4_000_000, 499)
      ]
    }
  end

  defp package(code, name, description) do
    %{
      code: code,
      surface: "comma",
      name: name,
      status: "active",
      metadata: %{"description" => description}
    }
  end

  defp version(package_code, name, lookup_key, kind, billing_period, credits, amount_minor) do
    %{
      package_code: package_code,
      name: name,
      version: "2026-06",
      surface: "comma",
      kind: kind,
      billing_period: billing_period,
      grant_credits: credits,
      grant_period: "current_period",
      currency: "usd",
      amount_minor: amount_minor,
      usage_policy: %{
        "llm_models" => %{"mode" => "unrestricted", "models" => []},
        "stripe_lookup_key" => lookup_key,
        "description" => "#{name} test catalog entry."
      },
      effective_at: ~U[2026-06-01 00:00:00Z],
      status: "active",
      provider_lookup_key: lookup_key
    }
  end

  defp restore_env(key, nil), do: SystemsRuntime.delete_env(:billing_stripe, key)
  defp restore_env(key, value), do: SystemsRuntime.put_env(:billing_stripe, key, value)
end
