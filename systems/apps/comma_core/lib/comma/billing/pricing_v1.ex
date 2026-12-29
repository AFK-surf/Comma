defmodule Comma.Billing.PricingV1 do
  @moduledoc "First Comma billing catalog shipped with the 2026-06 billing launch."

  @effective_at ~U[2026-06-01 00:00:00Z]
  @annual_effective_at ~U[2026-09-01 00:00:00Z]
  @pro_plus_effective_at ~U[2026-09-30 00:00:00Z]
  @personal_effective_at ~U[2026-12-01 00:00:00Z]
  @personal_lookup_suffix "personal_monthly_v1"
  @personal_v2_effective_at ~U[2026-12-29 00:00:00Z]
  @personal_v2_lookup_suffix "personal_monthly_v2"
  @policy %{"llm_models" => %{"mode" => "unrestricted", "models" => []}}

  @spec catalog() :: map()
  def catalog do
    %{
      name: "comma_pricing_v1",
      provider: "stripe",
      packages: [
        package("comma_personal", "Comma Personal", "Comma monthly personal subscription."),
        package("comma_value", "Comma Value", "Comma subscription for regular personal usage."),
        package("comma_plus", "Comma Plus", "Comma monthly subscription."),
        package("comma_ultra", "Comma Ultra", "Comma monthly subscription."),
        package("comma_credits", "Comma Credits", "One-time credits with no expiration."),
        package("comma_pro", "Comma Pro", "Comma subscription for heavier personal usage."),
        package(
          "comma_pro_plus",
          "Comma Pro Plus",
          "Comma subscription with 80M credits per month."
        ),
        package("comma_max", "Comma Max", "Comma subscription for high-volume personal usage."),
        package(
          "comma_addon_4m",
          "Comma 4M Credit Pack",
          "One-time Comma credits until the end of the UTC month in which payment completes."
        ),
        package(
          "comma_addon_8m",
          "Comma 8M Credit Pack",
          "One-time Comma credits until the end of the UTC month in which payment completes."
        ),
        package(
          "comma_addon_20m",
          "Comma 20M Credit Pack",
          "One-time Comma credits until the end of the UTC month in which payment completes."
        )
      ],
      versions: [
        version(
          "comma_personal",
          "Comma Personal",
          lookup_key(@personal_lookup_suffix),
          "subscription",
          "month",
          80_000_000,
          "current_period",
          990,
          "Comma Personal: 80,000 credits per paid monthly period."
        )
        |> Map.merge(%{
          version: "2026-12-monthly",
          effective_at: @personal_effective_at,
          tax_behavior: "exclusive",
          channels: [:stripe]
        }),
        version(
          "comma_personal",
          "Comma Personal",
          lookup_key(@personal_v2_lookup_suffix),
          "subscription",
          "month",
          10_000_000,
          "current_period",
          990,
          "Comma Personal: 10,000 credits per paid monthly period."
        )
        |> Map.merge(%{
          version: "2026-12-29-monthly",
          effective_at: @personal_v2_effective_at,
          tax_behavior: "exclusive",
          channels: [:stripe]
        })
        |> put_in([:usage_policy, "usage_credits"], %{
          "mode" => "metered",
          "credit_multipliers" =>
            Map.new(
              BillingCore.HostedModels.default_dsf_4_1_policy()["models"],
              &{"llm:" <> &1, "0.125"}
            )
        }),
        version(
          "comma_value",
          "Comma Value",
          lookup_key("value_v1"),
          "subscription",
          "month",
          20_000_000,
          "current_period",
          2_000,
          "Comma Value monthly plan: 20M credits per month."
        ),
        version(
          "comma_pro",
          "Comma Pro",
          lookup_key("pro_v1"),
          "subscription",
          "month",
          60_000_000,
          "current_period",
          6_000,
          "Comma Pro monthly plan: 60M credits per month."
        ),
        version(
          "comma_pro_plus",
          "Comma Pro Plus",
          lookup_key("pro_plus_v1"),
          "subscription",
          "month",
          80_000_000,
          "current_period",
          8_000,
          "Comma Pro Plus monthly plan: 80M credits per month."
        )
        |> Map.merge(%{version: "2026-09-30", effective_at: @pro_plus_effective_at}),
        version(
          "comma_max",
          "Comma Max",
          lookup_key("max_v1"),
          "subscription",
          "month",
          500_000_000,
          "current_period",
          20_000,
          "Comma Max monthly plan: 500M credits per month."
        ),
        version(
          "comma_value",
          "Comma Value",
          lookup_key("value_annual_v1"),
          "subscription",
          "year",
          20_000_000,
          "current_period",
          20_000,
          "Comma Value annual plan: billed yearly with 20M credits granted per month."
        )
        |> annual_version(),
        version(
          "comma_pro",
          "Comma Pro",
          lookup_key("pro_annual_v1"),
          "subscription",
          "year",
          60_000_000,
          "current_period",
          60_000,
          "Comma Pro annual plan: billed yearly with 60M credits granted per month."
        )
        |> annual_version(),
        version(
          "comma_pro_plus",
          "Comma Pro Plus",
          lookup_key("pro_plus_annual_v1"),
          "subscription",
          "year",
          80_000_000,
          "current_period",
          80_000,
          "Comma Pro Plus annual plan: billed yearly with 80M credits granted per month."
        )
        |> Map.merge(%{version: "2026-09-30-annual", effective_at: @pro_plus_effective_at}),
        version(
          "comma_max",
          "Comma Max",
          lookup_key("max_annual_v1"),
          "subscription",
          "year",
          500_000_000,
          "current_period",
          200_000,
          "Comma Max annual plan: billed yearly with 500M credits granted per month."
        )
        |> annual_version(),
        version(
          "comma_addon_4m",
          "Comma 4M Credit Pack",
          lookup_key("addon_4m_v1"),
          "one_time",
          "once",
          4_000_000,
          "current_month",
          499,
          "Comma 4M one-time credit pack until the end of the UTC month in which payment completes."
        ),
        version(
          "comma_addon_8m",
          "Comma 8M Credit Pack",
          lookup_key("addon_8m_v1"),
          "one_time",
          "once",
          8_000_000,
          "current_month",
          999,
          "Comma 8M one-time credit pack until the end of the UTC month in which payment completes."
        ),
        version(
          "comma_addon_20m",
          "Comma 20M Credit Pack",
          lookup_key("addon_20m_v1"),
          "one_time",
          "once",
          20_000_000,
          "current_month",
          1_999,
          "Comma 20M one-time credit pack until the end of the UTC month in which payment completes."
        )
      ]
    }
    |> Map.update!(:versions, &(&1 ++ commercial_versions()))
  end

  @doc "Lookup keys eligible for new purchases after their Stripe prices are enabled."
  def purchasable_keys do
    monthly_purchase_keys() ++ Enum.map(permanent_packs(), & &1.provider_lookup_key)
  end

  defp monthly_purchase_keys do
    [
      lookup_key(@personal_v2_lookup_suffix)
      | Enum.map(commercial_monthlies(), & &1.provider_lookup_key)
    ]
  end

  @doc """
  Lookup keys eligible to initiate an in-place subscription change into a
  currently purchasable plan: current purchasable keys plus historical monthly
  personal tiers (excluding annual subscriptions and one-time credit packs).
  """
  def changeable_keys do
    (monthly_purchase_keys() ++
       [
         lookup_key(@personal_lookup_suffix),
         lookup_key("value_v1"),
         lookup_key("pro_v1"),
         lookup_key("pro_plus_v1"),
         lookup_key("max_v1")
       ])
    |> Enum.uniq()
  end

  defp commercial_versions, do: commercial_monthlies() ++ permanent_packs()

  defp commercial_monthlies do
    [
      commercial_monthly("plus", "Comma Plus", 5_000, 50_000_000, "1"),
      commercial_monthly("pro", "Comma Pro", 10_000, 100_000_000, "0.8"),
      commercial_monthly("ultra", "Comma Ultra", 50_000, 500_000_000, "0.64")
    ]
  end

  defp commercial_monthly(code, name, cents, credits, multiplier) do
    version(
      "comma_" <> code,
      name,
      lookup_key(code <> "_monthly_2027_01"),
      "subscription",
      "month",
      credits,
      "current_period",
      cents,
      name <> " monthly subscription."
    )
    |> commercial_terms("2027-01-monthly", multiplier)
  end

  defp permanent_packs do
    Enum.map([10, 50, 100, 500], fn dollars ->
      version(
        "comma_credits",
        "Comma Credits",
        lookup_key("credits_#{dollars}_v1"),
        "one_time",
        "once",
        dollars * 1_000_000,
        "permanent",
        dollars * 100,
        "One-time credits with no expiration."
      )
      |> commercial_terms("2027-01-#{dollars}", "1")
    end)
  end

  defp commercial_terms(version, revision, multiplier) do
    policy =
      Map.put(version.usage_policy, "usage_credits", %{
        "external_api" => true,
        "credit_multipliers" => %{"llm:*" => multiplier}
      })

    Map.merge(version, %{
      version: revision,
      effective_at: @personal_v2_effective_at,
      tax_behavior: "exclusive",
      channels: [:stripe],
      usage_policy: policy
    })
  end

  @doc "Find a version for a current or historical lookup key."
  def version_for_key(key) when is_binary(key) do
    Enum.find(catalog().versions, &(&1.provider_lookup_key == key))
  end

  def version_for_key(_key), do: nil

  @doc "Whether the catalog version supports the given payment channel."
  def supports_channel?(%{package_code: package, package_version: version}, channel) do
    Enum.any?(catalog().versions, fn entry ->
      entry.package_code == package and entry.version == version and channel in entry.channels
    end)
  end

  # Stripe price lookup keys are provider-registered names. The prefix is
  # deploy-time configuration (`:comma_core, :stripe_lookup_key_prefix`).
  defp lookup_key(suffix) do
    prefix = SystemsRuntime.get_env(:comma_core, :stripe_lookup_key_prefix, "comma")
    prefix <> "_" <> suffix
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

  defp annual_version(version) do
    %{version | version: "2026-09-annual", effective_at: @annual_effective_at}
  end

  defp version(
         package_code,
         name,
         lookup_key,
         kind,
         billing_period,
         credits,
         grant_period,
         amount,
         description
       ) do
    %{
      package_code: package_code,
      name: name,
      version: "2026-06",
      surface: "comma",
      kind: kind,
      billing_period: billing_period,
      grant_credits: credits,
      grant_period: grant_period,
      currency: "usd",
      amount_minor: amount,
      usage_policy:
        Map.merge(@policy, %{"stripe_lookup_key" => lookup_key, "description" => description}),
      effective_at: @effective_at,
      status: "active",
      channels: [:stripe, :apple],
      provider_lookup_key: lookup_key
    }
  end
end
