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

  test "a bare OpenAI GPT-6 record defaults to Responses unless it chose a protocol" do
    for model <- ["gpt-6.1-terra", "gpt-6-sol"] do
      record = %{"provider" => "openai", "model" => model, "provider_config" => %{}}
      assert {:ok, %{"protocol" => "responses"}} = ModelChoice.llm_config(record)

      chosen = put_in(record["provider_config"], %{"protocol" => "chat_completions"})
      assert {:ok, %{"protocol" => "chat_completions"}} = ModelChoice.llm_config(chosen)
    end

    record = %{"provider" => "openai", "model" => "gpt-60", "provider_config" => %{}}
    assert {:ok, config} = ModelChoice.llm_config(record)
    refute Map.has_key?(config, "protocol")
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

  test "a stored Claude choice keeps its model after losing its inferred effort", %{
    tenant: tenant
  } do
    for model <- ["claude-haiku-4-5", "claude-sonnet-4-5"] do
      choice = %{"kind" => "catalog", "model" => model, "reasoning_effort" => "low"}

      assert {:error, :invalid_model_configuration} = ModelChoice.choose(choice, tenant)
      assert {:ok, llm} = ModelChoice.resolve_llm(choice, tenant)
      assert llm["catalog_model"] == model
      assert llm["reasoning_effort"] == nil
    end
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

  # Antigravity CLI runs what the computer's own agy offers, which the catalog
  # need not list; the station refuses a model its agy does not offer.
  test "an Antigravity CLI runtime choice takes a model outside the catalog, with an agy thinking level",
       %{tenant: tenant} do
    choice = %{
      "kind" => "runtime",
      "provider" => "agy",
      "model" => "claude-opus-5-5",
      "reasoning_effort" => "high"
    }

    assert {:ok, ^choice} = ModelChoice.choose(choice, tenant)

    assert {:ok,
            %{
              "provider_config" => %{
                "runtime_provider" => "agy",
                "runtime_model" => "claude-opus-5-5"
              }
            }} =
             ModelChoice.record(choice, tenant)

    assert {:error, :invalid_model_configuration} =
             ModelChoice.choose(%{choice | "reasoning_effort" => "turbo"}, tenant)
  end

  test "station-local runtimes accept arbitrary model ids and valid efforts",
       %{tenant: tenant} do
    for {provider, model, effort} <- [
          {"grok", "grok-4", "high"},
          {"devin", "swe-2", "medium"},
          {"hermes", "hermes/custom-router-model", nil},
          {"kiro", "claude-sonnet-4", "high"},
          {"dsh", "deepseek-chat", "high"},
          {"pi", "anthropic/claude-sonnet-4", "medium"},
          {"cursor", "composer-1.5", nil},
          {"copilot", "gpt-5.4", "high"}
        ] do
      choice =
        %{"kind" => "runtime", "provider" => provider, "model" => model}
        |> then(fn map -> if effort, do: Map.put(map, "reasoning_effort", effort), else: map end)

      assert {:ok, ^choice} = ModelChoice.choose(choice, tenant)

      assert {:ok,
              %{
                "provider_config" => %{
                  "runtime_provider" => ^provider,
                  "runtime_model" => ^model
                }
              }} = ModelChoice.record(choice, tenant)
    end

    for unsupported <- ~w(none minimal) do
      assert {:error, :invalid_model_configuration} =
               ModelChoice.choose(
                 %{
                   "kind" => "runtime",
                   "provider" => "grok",
                   "model" => "grok-4",
                   "reasoning_effort" => unsupported
                 },
                 tenant
               )
    end

    for unsupported <- ~w(none minimal xhigh) do
      assert {:error, :invalid_model_configuration} =
               ModelChoice.choose(
                 %{
                   "kind" => "runtime",
                   "provider" => "dsh",
                   "model" => "deepseek-chat",
                   "reasoning_effort" => unsupported
                 },
                 tenant
               )
    end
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
