defmodule Comma.Billing.RouterModelsTest do
  use SystemsClock.Case, async: false

  alias Comma.{Accounts, Billing.RouterModels, Data.Workspace, Repo}
  alias SalixStore.Ids

  test "the free Router exemption follows the catalog model across provider deployments" do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(Repo)
    {:ok, user} = Accounts.create_user(%{"email" => "router-policy@example.test"})
    tenant = Ids.new_tenant_id()
    group = Ids.new_group_id(tenant)

    workspace =
      Repo.insert!(%Workspace{
        id: "wsp_free_router_policy",
        owner_user_id: user["id"],
        salix_tenant_id: tenant,
        salix_group_id: group,
        group_generation: "free-router-policy",
        salix_router_agent_id: Ids.new_agent_id(group),
        salix_worker_agent_id: Ids.new_agent_id(group),
        billing_owner_id: "free-router-policy",
        name: "Free Router Policy",
        status: "active"
      })

    fact = %{
      model_purpose: :agent_main,
      surface: "comma",
      product_owner_type: "workspace",
      product_owner_id: workspace.id,
      salix_agent_id: workspace.salix_router_agent_id,
      tenant_id: tenant,
      billing_account_id: workspace.billing_owner_id,
      catalog_id: "gpt-6.2-sol",
      provider: "cloudflare-ai-gateway",
      sku: "openai/override-deployment"
    }

    assert {:ok, %{revision: revision}} = RouterModels.get()

    assert {:ok, %{revision: revision}} =
             RouterModels.update(%{
               "revision" => revision,
               "models" => [%{"provider" => "openai", "sku" => "gpt-6.2-sol"}]
             })

    assert {:ok, true} = RouterModels.free_call?(fact)

    assert {:ok, _} =
             RouterModels.update(%{
               "revision" => revision,
               "models" => [%{"catalog_id" => "gpt-6.2-sol"}]
             })

    assert {:ok, true} =
             RouterModels.free_call?(%{fact | provider: "openrouter", sku: "fallback-deployment"})

    assert {:ok, false} = RouterModels.free_call?(%{fact | catalog_id: "gpt-6.2-astra"})
  end
end
