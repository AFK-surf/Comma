defmodule BridgeForTeams.ModelsHostedTest do
  @moduledoc """
  A CFT organization's platform models under its hosted model allowance
  (docs/billing-models.md#hosted-model-allowance): without an override nothing
  changes; with `account:ba_teams_<org_id>` the org may store and is offered
  only the platform models the override allows. Its own Profiles are not
  limited.
  """
  use BridgeForTeams.DataCase, async: false

  alias BridgeForTeams.{Models, Orgs}
  alias SalixAgent.{AccountPool, SubscriptionStore}

  setup do
    platform = AccountPool.platform_tenant()
    SubscriptionStore.query("DELETE FROM subscription_accounts WHERE tenant_id=$1", [platform])

    on_exit(fn ->
      SubscriptionStore.query("DELETE FROM subscription_accounts WHERE tenant_id=$1", [platform])
    end)

    for {source, key} <- [
          {"deepseek", "sk-platform-ds-0123456789"},
          {"openai", "sk-platform-oa-0123456789"}
        ] do
      {:ok, _} =
        AccountPool.create(platform, %{
          "credential_kind" => "provider_api_key",
          "source" => source,
          "api_key" => key
        })
    end

    {:ok, org} =
      Orgs.create_org(
        %{name: "Hosted", slug: "hosted-#{SystemsRuntime.Proc.unique_integer([:positive])}"},
        billing_tier: :paid_teams
      )

    %{org: org}
  end

  test "an override narrows the platform models; the org's own models stay", %{org: org} do
    # Without an override the CFT class is unrestricted: behavior is unchanged.
    assert {:ok, %{"mode" => "unrestricted"}} = Models.hosted_policy(org)
    {:ok, all} = Models.platform_catalog()
    assert {:ok, ^all} = Models.platform_catalog(org)

    other_id =
      all
      |> Enum.map(& &1["id"])
      |> Enum.find(&(&1 != "deepseek-flash"))

    assert is_binary(other_id)

    other = %{"kind" => "platform", "tier" => "worker", "model" => other_id}
    dsf = %{"kind" => "platform", "tier" => "worker", "model" => "deepseek-flash"}
    byo = %{"kind" => "catalog", "model" => other_id, "allow_paid" => true}

    assert {:ok, ^other} = Models.choose(org, other, {:ok, []})

    {:ok, _row} =
      BillingCore.HostedModels.put(
        "account:ba_teams_" <> org.id,
        BillingCore.HostedModels.default_dsf_4_1_policy(),
        nil
      )

    assert {:ok, offered} = Models.platform_catalog(org)
    assert Enum.map(offered, & &1["id"]) == ["deepseek-flash"]

    # A platform model outside the override cannot be stored; one inside can.
    assert {:error, :model_not_in_plan} = Models.choose(org, other, {:ok, []})
    assert {:ok, ^dsf} = Models.choose(org, dsf, {:ok, []})

    # The org's own pay-per-use catalog choice is not a platform model.
    refute match?({:error, :model_not_in_plan}, Models.choose(org, byo, {:ok, []}))
  end
end
