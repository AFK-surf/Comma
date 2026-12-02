defmodule SalixAgent.ModelChoiceTest do
  @moduledoc "The check a model choice passes before an Agent, Session or default stores it."
  use SystemsClock.Case, async: false

  alias SalixAgent.{AccountPool, ModelChoice}
  alias SalixAgent.SubscriptionStore, as: Store
  alias SalixStore.S3

  setup do
    start_supervised!(S3.Fake)
    %{tenant: SalixAgent.TestSupport.new_tenant_id()}
  end

  test "a catalog model with one of its efforts is stored without unset fields", %{tenant: tenant} do
    subscription(tenant, "codex")

    assert {:ok,
            %{"kind" => "catalog", "model" => "gpt-6.1-sol", "reasoning_effort" => "high"} =
              value} =
             ModelChoice.choose(
               %{"kind" => "catalog", "model" => "gpt-6.1-sol", "reasoning_effort" => "high"},
               tenant
             )

    assert value["allow_paid"] == false
    refute Map.has_key?(value, "profile_id")
  end

  test "pinning an API-key Profile is choosing to pay for it", %{tenant: tenant} do
    profile = openrouter_key(tenant)

    assert {:ok, %{"allow_paid" => true, "profile_id" => id}} =
             ModelChoice.choose(
               %{"kind" => "catalog", "model" => "gpt-6.1-sol", "profile_id" => profile["id"]},
               tenant
             )

    assert id == profile["id"]
  end

  # 698e, 2026-11-21: Tasks named a model no account of the workspace
  # served, and each stopped at its first round.
  test "a choice no enabled account serves is not stored", %{tenant: tenant} do
    assert {:error, :model_not_served} =
             ModelChoice.choose(%{"kind" => "catalog", "model" => "gpt-6.1-sol"}, tenant,
               served: true
             )

    subscription(tenant, "codex", %{"disabled" => true})

    assert {:error, :model_not_served} =
             ModelChoice.choose(%{"kind" => "catalog", "model" => "gpt-6.1-sol"}, tenant,
               served: true
             )
  end

  # 25df, 2026-11-18: the default Task model named a model only the
  # workspace's API key served, without pay-per-use, and the Task stopped.
  test "a model only API keys serve is stored only with pay-per-use", %{tenant: tenant} do
    openrouter_key(tenant)

    assert {:error, :pay_per_use_required} =
             ModelChoice.choose(%{"kind" => "catalog", "model" => "gpt-6.1-sol"}, tenant,
               served: true
             )

    assert {:ok, %{"allow_paid" => true}} =
             ModelChoice.choose(
               %{"kind" => "catalog", "model" => "gpt-6.1-sol", "allow_paid" => true},
               tenant,
               served: true
             )
  end

  test "a subscription that must sign in again still serves a choice", %{tenant: tenant} do
    subscription(tenant, "codex", %{"status" => "login"})

    assert {:ok, %{"model" => "gpt-6.1-sol", "allow_paid" => false}} =
             ModelChoice.choose(%{"kind" => "catalog", "model" => "gpt-6.1-sol"}, tenant,
               served: true
             )
  end

  # A Team Workspace's choices run on platform keys and a migration keeps
  # what was stored: callers that do not ask for the check store as before.
  test "a caller that does not ask for the check stores a choice no account serves", %{
    tenant: tenant
  } do
    assert {:ok, %{"model" => "gpt-6.1-sol"}} =
             ModelChoice.choose(%{"kind" => "catalog", "model" => "gpt-6.1-sol"}, tenant)
  end

  defp subscription(tenant, provider, extra \\ %{}) do
    {:ok, record} =
      Store.create(
        tenant,
        Map.merge(
          %{
            "id" => Store.id(),
            "credential" => "subscription",
            "source" => provider,
            "email" => "member@example.com",
            "disabled" => false,
            "status" => "ok"
          },
          extra
        )
      )

    record
  end

  defp openrouter_key(tenant) do
    {:ok, profile} =
      AccountPool.create(tenant, %{
        "credential_kind" => "provider_api_key",
        "source" => "openrouter",
        "api_key" => "sk-or-v1-0123456789abcdef"
      })

    profile
  end
end
