defmodule Comma.Billing.PricingV1Test do
  use ExUnit.Case, async: false

  alias Comma.Billing.PricingV1

  test "the sale catalog includes four monthly plans and four permanent packs" do
    assert PricingV1.purchasable_keys() ==
             ~w(comma_personal_monthly_v2 comma_plus_monthly_2027_01 comma_pro_monthly_2027_01
                comma_ultra_monthly_2027_01 comma_credits_10_v1 comma_credits_50_v1
                comma_credits_100_v1 comma_credits_500_v1)

    plans =
      PricingV1.purchasable_keys()
      |> Enum.drop(1)
      |> Enum.map(&PricingV1.version_for_key/1)

    assert Enum.map(plans, &{&1.kind, &1.amount_minor, &1.grant_credits, &1.grant_period}) ==
             [
               {"subscription", 5_000, 50_000_000, "current_period"},
               {"subscription", 10_000, 100_000_000, "current_period"},
               {"subscription", 50_000, 500_000_000, "current_period"},
               {"one_time", 1_000, 10_000_000, "permanent"},
               {"one_time", 5_000, 50_000_000, "permanent"},
               {"one_time", 10_000, 100_000_000, "permanent"},
               {"one_time", 50_000, 500_000_000, "permanent"}
             ]

    assert Enum.map(plans, fn plan ->
             get_in(plan.usage_policy, ["usage_credits", "credit_multipliers", "llm:*"])
           end) == ~w(1 0.8 0.64 1 1 1 1)

    assert Enum.all?(plans, &get_in(&1.usage_policy, ["usage_credits", "external_api"]))
    assert Enum.all?(plans, &(&1.channels == [:stripe]))

    for plan <- plans do
      assert :ok =
               BillingCommerce.PackageCatalog.ensure_issuable(
                 Map.put_new(plan, :expires_at, nil),
                 ~U[2026-12-29 12:00:00Z]
               )
    end
  end

  test "changeable_keys includes purchasable and legacy monthly tiers only" do
    changeable = PricingV1.changeable_keys()

    expected_monthly =
      PricingV1.catalog().versions
      |> Enum.filter(&(&1.kind == "subscription" and &1.billing_period == "month"))
      |> Enum.map(& &1.provider_lookup_key)

    assert changeable == Enum.uniq(changeable)
    assert MapSet.new(changeable) == MapSet.new(expected_monthly)

    for key <- PricingV1.purchasable_keys(),
        PricingV1.version_for_key(key).kind == "subscription" do
      assert key in changeable
    end

    for legacy <-
          ~w(comma_personal_monthly_v1 comma_value_v1 comma_pro_v1 comma_pro_plus_v1 comma_max_v1) do
      assert legacy in changeable
    end

    for version <- PricingV1.catalog().versions,
        version.billing_period == "year" or version.kind == "one_time" do
      refute version.provider_lookup_key in changeable
    end
  end

  test "changeable_keys honors the configured stripe lookup key prefix" do
    old = SystemsRuntime.get_env(:comma_core, :stripe_lookup_key_prefix)

    on_exit(fn ->
      if is_nil(old) do
        SystemsRuntime.delete_env(:comma_core, :stripe_lookup_key_prefix)
      else
        SystemsRuntime.put_env(:comma_core, :stripe_lookup_key_prefix, old)
      end
    end)

    SystemsRuntime.put_env(:comma_core, :stripe_lookup_key_prefix, "staging")

    assert Enum.all?(PricingV1.purchasable_keys(), &String.starts_with?(&1, "staging_"))

    assert MapSet.new(PricingV1.changeable_keys()) ==
             MapSet.new(~w(
               staging_personal_monthly_v2
               staging_personal_monthly_v1
               staging_value_v1
               staging_pro_v1
               staging_pro_plus_v1
               staging_max_v1
               staging_plus_monthly_2027_01
               staging_pro_monthly_2027_01
               staging_ultra_monthly_2027_01
             ))
  end
end
