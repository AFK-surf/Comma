defmodule Comma.Billing.HostedModelsTest do
  use SystemsClock.Case, async: false

  import ExUnit.CaptureLog

  alias BillingCore.HostedModels, as: Policies
  alias Comma.Billing.{HostedModels, PricingV1}

  @restricted "ba_hosted_personal"
  @legacy "ba_hosted_legacy"

  # (provider, outbound model) routes from the model catalog.
  @allowed [
    {"deepseek", "deepseek-flash"},
    {"openrouter", "~deepseek/deepseek-flash-latest"},
    {"openrouter", "deepseek/deepseek-v4.1-flash-1214"},
    {"mistral", "deepseek-v4-1-flash-1017"},
    {"qwen", "deepseek-v4.1-flash"}
  ]
  @excluded [
    {"deepseek", "deepseek-v4-flash"},
    {"qwen", "deepseek-v4-flash-0731"},
    {"deepseek", "deepseek-v4-flash-vision-exp"},
    {"fireworks", "accounts/fireworks/routers/deepseek-v4p1-flash-1017-ultrafast"}
  ]

  defmodule FailingSQL do
    def query!(_repo, _sql, _params, _opts), do: raise(DBConnection.ConnectionError, "down")
  end

  setup do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(BillingCore.Repo)
    Ecto.Adapters.SQL.Sandbox.mode(BillingCore.Repo, {:shared, SystemsRuntime.Proc.self()})
    for code <- ~w(comma_personal comma_pro), do: seed_package!(code)
    account!(@restricted, "comma_personal")
    account!(@legacy, "comma_pro")
    :ok
  end

  test "the personal allowlist admits the four V4.1 Flash models and refuses the rest" do
    for {provider, model} <- @allowed do
      assert :ok = admit(@restricted, provider, model), "#{provider} #{model}"
    end

    # A request that names the catalog id at its own vendor maps to it.
    assert :ok = admit(@restricted, "deepseek", "deepseek-v4.1-flash")

    capture_log(fn ->
      for {provider, model} <-
            @excluded ++
              [
                {"openai", "gpt-5.5"},
                {"custom", "my-model"},
                {"openai", "deepseek-v4.1-flash"}
              ] do
        assert {:error, :model_not_in_plan} = admit(@restricted, provider, model),
               "#{provider} #{model}"
      end
    end)
  end

  test "catalog model resolves DeepSeek Flash failover routes" do
    assert HostedModels.catalog_model("openrouter", "~deepseek/deepseek-flash-latest") ==
             "deepseek-flash"

    assert HostedModels.catalog_model(
             "fireworks",
             "accounts/fireworks/routers/deepseek-flash-latest"
           ) == "deepseek-flash"

    assert HostedModels.catalog_model("fireworks", "unknown-model") == nil
  end

  test "both Personal catalog versions use the required DeepSeek Flash allowlist" do
    assert {:ok, _} = BillingCommerce.sync_local_pricing_catalog(PricingV1.catalog())

    for version <- ["2026-12-monthly", "2026-12-29-monthly"] do
      account = "ba_personal_" <> version
      account!(account, "comma_personal", version)
      assert :ok = admit(account, "deepseek", "deepseek-flash")
      assert {:error, :model_not_in_plan} = admit(account, "openai", "gpt-5.5")
    end

    account!("ba_personal_conflict", "comma_personal", "2026-12-29-monthly")
    put_subscription!("ba_personal_conflict", "comma_pro", "hosted-test-v1")

    capture_log(fn ->
      assert {:error, :hosted_model_policy_conflict} =
               admit("ba_personal_conflict", "deepseek", "deepseek-flash")
    end)

    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      "DELETE FROM billing_hosted_model_policies WHERE key = 'package:comma_personal'",
      []
    )

    capture_log(fn ->
      for version <- ["2026-12-monthly", "2026-12-29-monthly"],
          {provider, model} <- [{"deepseek", "deepseek-flash"}, {"openai", "gpt-5.5"}] do
        assert {:error, :hosted_model_policy_missing} =
                 admit("ba_personal_" <> version, provider, model)
      end
    end)
  end

  test "a family entry admits every catalog model of that exact vendor and family" do
    {:ok, %{revision: revision}} = Policies.get("package:comma_personal")

    {:ok, _} =
      Policies.put(
        "package:comma_personal",
        %{
          "mode" => "allowlist",
          "models" => [],
          "families" => [%{"vendor" => "deepseek", "family" => "DeepSeek Flash"}],
          "default_model" => "deepseek-flash"
        },
        revision
      )

    assert :ok = admit(@restricted, "deepseek", "deepseek-v4-flash")
    assert :ok = admit(@restricted, "qwen", "deepseek-v4-flash-0731")

    assert {:error, :model_not_in_plan} =
             admit(@restricted, "deepseek", "deepseek-v4-flash-vision-exp")
  end

  test "unrestricted accounts and explicit platform purposes are not checked" do
    assert :ok = admit(@legacy, "openai", "gpt-5.5")
    assert :ok = admit(@legacy, "custom", "unknown-model")

    for purpose <- [:decision, :billing_probe] do
      assert :ok = admit(@restricted, "typesafe", "jev-1.13.0", model_purpose: purpose)
    end

    # The Proactive image is exempt only while the platform records it at no charge.
    assert :ok =
             admit(@restricted, "openai", "gpt-image-2",
               model_purpose: :proactive_image,
               settlement: "record"
             )

    for extra <- [
          [model_purpose: :proactive_image],
          [model_purpose: :proactive_image, settlement: "deduct"],
          [model_purpose: :proactive],
          [model_purpose: :image_generation],
          [model_purpose: :agent_main]
        ] do
      assert {:error, :model_not_in_plan} = admit(@restricted, "openai", "gpt-image-2", extra),
             inspect(extra)
    end
  end

  test "a policy that cannot be read refuses the call" do
    capture_log(fn ->
      assert {:error, :hosted_model_policy_unavailable} =
               admit(@legacy, "deepseek", "deepseek-flash", sql_runner: FailingSQL)
    end)
  end

  test "metering refuses a model outside the plan before the fee check and skips tenant credentials" do
    refused = fact(@restricted, "deepseek", "deepseek-v4-flash")

    assert {:error, {:billing_unavailable, %{reason: "model_not_in_plan"} = decision}} =
             BillingCore.LLMMetering.before_llm_call(refused)

    assert SalixAgent.BillingAvailability.denied?({:billing_unavailable, decision})

    assert %{"reason" => "model_not_in_plan", "retryable" => false} =
             SalixAgent.BillingAvailability.error(decision)

    # The same model on the Tenant's own credentials is not a hosted call.
    assert :ok =
             BillingCore.LLMMetering.before_llm_call(
               Map.put(refused, :credential_scope, "tenant")
             )

    # An allowed model passes the hosted model check: the fee check then
    # refuses it because the account has no credits.
    assert {:error, {:billing_unavailable, %{reason: "insufficient_credits"}}} =
             BillingCore.LLMMetering.before_llm_call(
               fact(@restricted, "deepseek", "deepseek-flash")
             )

    # An unrestricted account gets the fee check result for any model.
    assert {:error, {:billing_unavailable, %{reason: "insufficient_credits"}}} =
             BillingCore.LLMMetering.before_llm_call(
               fact(@legacy, "deepseek", "deepseek-v4-flash")
             )
  end

  defp admit(account_id, provider, model, extra \\ []) do
    HostedModels.admit_model(
      Map.merge(
        %{billing_account_id: account_id, provider: provider, model: model, model_purpose: nil},
        Map.new(extra)
      )
    )
  end

  defp fact(account_id, provider, model) do
    %{
      billing_account_id: account_id,
      surface: "comma",
      provider: provider,
      model: model,
      source_key: "hosted:#{account_id}:#{model}",
      estimated_credits: 1
    }
  end

  defp seed_package!(code) do
    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      """
      INSERT INTO billing_packages (code, surface, name, status, inserted_at, updated_at)
      VALUES ($1, 'comma', $1, 'active', now(), now())
      ON CONFLICT (code) DO NOTHING
      """,
      [code]
    )

    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      """
      INSERT INTO billing_package_versions (
        id, package_code, version, surface, kind, billing_period, grant_credits,
        grant_period, currency, amount_minor, usage_policy, effective_at, status,
        inserted_at
      ) VALUES (
        'pkgv_hosted_' || $1, $1, 'hosted-test-v1', 'comma', 'subscription', 'month', 0,
        'current_period', 'usd', 990, '{}'::jsonb, '2026-01-01 00:00:00Z'::timestamptz,
        'active', now()
      )
      ON CONFLICT (package_code, version) DO NOTHING
      """,
      [code]
    )
  end

  defp account!(account_id, package_code, version \\ "hosted-test-v1") do
    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      """
      INSERT INTO billing_accounts (id, surface, product_owner_type, product_owner_id, status)
      VALUES ($1, 'comma', 'workspace', $1, 'active')
      """,
      [account_id]
    )

    put_subscription!(account_id, package_code, version)
  end

  defp put_subscription!(account_id, package_code, version) do
    id = "sub_" <> account_id <> "_" <> package_code

    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      """
      INSERT INTO billing_subscriptions (
        id, billing_account_id, surface, product_owner_type, product_owner_id,
        package_code, package_version, source_type, source_id, source_event_id,
        idempotency_key, status
      ) VALUES ($4, $1, 'comma', 'workspace', $1, $2, $3,
        'stripe_subscription', $4, $4, $4, 'active')
      """,
      [account_id, package_code, version, id]
    )
  end
end
