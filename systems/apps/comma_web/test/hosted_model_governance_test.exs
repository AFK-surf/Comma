defmodule CommaWeb.HostedModelGovernanceTest do
  @moduledoc """
  A Comma Workspace whose billing account has a `comma_personal`
  subscription runs platform credentials only on its hosted model allowance
  (docs/billing-models.md#hosted-model-allowance), through the real
  composition (`CommaWeb.AgentManagement`) and the real policy rows.
  """
  use Comma.DataCase, async: false

  @moduletag :capture_log

  alias CommaWeb.AgentManagement
  alias SalixAgent.{AccountPool, SubscriptionStore}

  setup do
    unless SystemsRuntime.Proc.whereis(BillingCore.Repo), do: start_supervised!(BillingCore.Repo)
    billing_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(BillingCore.Repo, shared: true)

    if SystemsRuntime.Proc.whereis(SalixStore.S3.Fake),
      do: SalixStore.S3.Fake.reset(),
      else: start_supervised!(SalixStore.S3.Fake)

    previous =
      for {app, key} <- [
            {:salix_store, :s3_backend},
            {:salix_agent, :agent_management_ports},
            {:salix_agent, :hosted_model_policy_mod}
          ],
          do: {app, key, SystemsRuntime.get_env(app, key)}

    platform = AccountPool.platform_tenant()
    SubscriptionStore.query("DELETE FROM subscription_accounts WHERE tenant_id=$1", [platform])

    on_exit(fn ->
      SubscriptionStore.query("DELETE FROM subscription_accounts WHERE tenant_id=$1", [platform])
      Ecto.Adapters.SQL.Sandbox.stop_owner(billing_owner)

      for {app, key, value} <- previous do
        if is_nil(value),
          do: SystemsRuntime.delete_env(app, key),
          else: SystemsRuntime.put_env(app, key, value)
      end
    end)

    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
    SystemsRuntime.put_env(:salix_agent, :agent_management_ports, AgentManagement)
    SystemsRuntime.put_env(:salix_agent, :hosted_model_policy_mod, Comma.Billing.HostedModels)
    # "Comma", the platform model of each tier, is a model outside the allowance.
    SalixAgent.TestSupport.configure_platform_models!()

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

    {:ok, user} =
      Comma.Accounts.create_user(%{
        "email" => "hosted-#{SystemsRuntime.Proc.unique_integer([:positive])}@example.com"
      })

    workspace = create_ready_workspace!(user["id"], %{"name" => "Hosted"})

    :ok =
      BillingCore.Accounts.ensure_account(%{
        repo: BillingCore.Repo,
        billing_account_id: workspace["billing_account_id"],
        surface: "comma",
        product_owner_type: "workspace",
        product_owner_id: workspace["id"]
      })

    %{
      workspace: workspace,
      scope: %{tenant_id: workspace["salix_tenant_id"], group_id: workspace["default_group_id"]}
    }
  end

  @dsf_worker %{"kind" => "platform", "tier" => "worker", "model" => "deepseek-flash"}
  @sol %{"kind" => "platform", "tier" => "worker", "model" => "gpt-6.1-sol"}

  test "a Personal plan runs Comma, kept and Session platform choices on deepseek-flash",
       %{workspace: workspace, scope: scope} do
    follower = %{"kind" => "platform", "tier" => "worker"}
    byo = %{"kind" => "catalog", "model" => "gpt-6.1-sol", "allow_paid" => true}
    execution = %{role: "worker", purpose: :execution}

    # A free account (no live subscription) stays unrestricted.
    assert {:ok, ^follower} =
             AgentManagement.govern_model(
               scope,
               follower,
               Map.put(execution, :source, :platform_default)
             )

    subscribe!(workspace["billing_account_id"], "comma_personal")

    # The default "Comma", a kept choice and a Session's choice all run deepseek-flash.
    for {choice, source} <- [{follower, :platform_default}, {@sol, :pinned}, {@sol, :session}] do
      assert {:ok, @dsf_worker} =
               AgentManagement.govern_model(scope, choice, Map.put(execution, :source, source))
    end

    assert {:ok, %{"kind" => "platform", "tier" => "router", "model" => "deepseek-flash"}} =
             AgentManagement.govern_model(scope, %{"kind" => "platform", "tier" => "router"}, %{
               role: "router",
               source: :platform_default,
               purpose: :execution
             })

    # The member's own Profiles (BYOK / BYOA) are not limited.
    assert {:ok, ^byo} =
             AgentManagement.govern_model(scope, byo, Map.put(execution, :source, :pinned))

    # A new Session choice of a platform model outside the allowance is refused.
    assert {:error, :model_not_in_plan} = AgentManagement.session_model(scope, @sol)

    # The Router lists no platform model outside the allowance.
    assert {:ok, filter} = AgentManagement.model_filter(scope)

    listed =
      filter.([
        %{"id" => "gpt-6.1-terra", "served_by" => "platform"},
        %{"id" => "deepseek-flash", "served_by" => "platform"},
        %{"id" => "gpt-6.1-sol", "served_by" => "subscription"}
      ])

    assert Enum.map(listed, & &1["id"]) == ["deepseek-flash", "gpt-6.1-sol"]
  end

  test "an unreadable allowance stops an execution and leaves the Tenant's own Profiles",
       %{workspace: workspace, scope: scope} do
    subscribe!(workspace["billing_account_id"], "comma_personal")
    # Remove the required row: the plan's calls fail closed.
    {:ok, %{revision: revision}} = BillingCore.HostedModels.get("package:comma_personal")

    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      "DELETE FROM billing_hosted_model_policies WHERE key = $1 AND revision = $2",
      ["package:comma_personal", revision]
    )

    assert {:error, :hosted_model_policy_missing} =
             AgentManagement.govern_model(scope, @sol, %{
               role: "worker",
               source: :pinned,
               purpose: :execution
             })

    byo = %{"kind" => "catalog", "model" => "gpt-6.1-sol", "allow_paid" => true}

    assert {:ok, ^byo} =
             AgentManagement.govern_model(scope, byo, %{
               role: "worker",
               source: :pinned,
               purpose: :execution
             })
  end

  test "admin agent-models projection names the hosted allowance default model",
       %{workspace: workspace} do
    subscribe!(workspace["billing_account_id"], "comma_personal")

    assert {:ok,
            %{
              "agents" => %{
                "router" => %{"source" => "org_policy", "selection" => %{"kind" => "builtin"}}
              },
              "platform_defaults" => %{
                "router" => %{"model" => "deepseek-flash"},
                "worker" => %{"model" => "deepseek-flash"}
              }
            }} = Comma.Admin.get_user_workspace_agent_models(workspace["owner_user_id"])
  end

  defp subscribe!(account_id, package_code) do
    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      """
      INSERT INTO billing_packages (code, surface, name, status, inserted_at, updated_at)
      VALUES ($1, 'comma', $1, 'active', now(), now())
      ON CONFLICT (code) DO NOTHING
      """,
      [package_code]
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
      [package_code]
    )

    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      """
      INSERT INTO billing_subscriptions (
        id, billing_account_id, surface, product_owner_type, product_owner_id,
        package_code, package_version, source_type, source_id, source_event_id,
        idempotency_key, status
      ) VALUES ('sub_' || $1, $1, 'comma', 'workspace', $1, $2, 'hosted-test-v1',
        'stripe_subscription', 'sub_' || $1, 'sub_' || $1, 'sub_' || $1, 'active')
      """,
      [account_id, package_code]
    )
  end
end
