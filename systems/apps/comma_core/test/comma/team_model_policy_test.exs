defmodule Comma.TeamModelPolicyTest do
  use ExUnit.Case, async: true

  alias Comma.TeamModelPolicy

  @policy %{
    "allowed_models" => [
      %{"kind" => "catalog", "model" => "m-any"},
      %{"kind" => "catalog", "model" => "m-high", "reasoning_effort" => "high"},
      %{"kind" => "catalog", "model" => "m-paid", "allow_paid" => true},
      %{"kind" => "catalog", "model" => "m-pinned", "profile_id" => "prf_org"}
    ]
  }

  test "an allowed choice matches by model, effort and payment, never by a pinned Profile" do
    allowed = [
      %{"kind" => "catalog", "model" => "m-any", "reasoning_effort" => "low"},
      %{"kind" => "catalog", "model" => "m-high", "reasoning_effort" => "high"},
      %{"kind" => "catalog", "model" => "m-paid", "allow_paid" => true},
      %{"kind" => "platform", "tier" => "worker"},
      %{"kind" => "runtime", "provider" => "codex", "model" => "gpt-5.5"}
    ]

    refused = [
      %{"kind" => "catalog", "model" => "m-high", "reasoning_effort" => "low"},
      %{"kind" => "catalog", "model" => "m-any", "allow_paid" => true},
      %{"kind" => "catalog", "model" => "m-paid"},
      %{"kind" => "catalog", "model" => "m-pinned", "profile_id" => "prf_org"},
      %{"kind" => "catalog", "model" => "m-any", "profile_id" => "prf_personal"},
      %{"kind" => "catalog", "model" => "m-any", "platform" => true},
      %{"kind" => "catalog", "model" => "m-other"}
    ]

    for choice <- allowed, do: assert(TeamModelPolicy.allows?(@policy, choice), inspect(choice))
    for choice <- refused, do: refute(TeamModelPolicy.allows?(@policy, choice), inspect(choice))

    # Without an allowed list every catalog model runs, but still no pin.
    assert TeamModelPolicy.allows?(nil, %{"kind" => "catalog", "model" => "m-other"})

    refute TeamModelPolicy.allows?(%{"allowed_models" => []}, %{
             "kind" => "catalog",
             "model" => "m-other",
             "profile_id" => "prf_personal"
           })
  end

  test "a refused choice runs the org default, the first allowed choice or the platform model" do
    other = %{"kind" => "catalog", "model" => "m-other"}
    default = %{"kind" => "catalog", "model" => "m-any"}
    router = %{role: "router", source: :pinned}

    assert TeamModelPolicy.govern(
             Map.put(@policy, "default_router_model", default),
             other,
             router
           ) ==
             {:ok, Map.put(default, "allow_paid", false)}

    assert {:ok, %{"model" => "m-any"}} = TeamModelPolicy.govern(@policy, other, router)

    pinned_only = %{"allowed_models" => [Enum.at(@policy["allowed_models"], 3)]}
    assert TeamModelPolicy.govern(pinned_only, other, router) == {:ok, nil}

    # The platform admin's Router model runs as the platform model does.
    marked = Map.put(other, "platform", true)
    assert TeamModelPolicy.govern(@policy, marked, router) == {:ok, marked}
  end

  test "lists keep only allowed models and efforts" do
    catalog = [
      %{"id" => "m-any", "efforts" => ["low", "high"]},
      %{"id" => "m-high", "efforts" => ["low", "high"]},
      %{"id" => "m-pinned", "efforts" => []},
      %{"id" => "m-other", "efforts" => []}
    ]

    assert TeamModelPolicy.catalog_models(@policy, catalog) == [
             %{"id" => "m-any", "efforts" => ["low", "high"]},
             %{"id" => "m-high", "efforts" => ["high"]}
           ]

    assert TeamModelPolicy.catalog_models(nil, catalog) == catalog

    # A Router lists a model only when the Workspace's accounts can serve an
    # allowed choice of it: a plain choice needs a subscription.
    servable = [
      %{"id" => "m-any", "efforts" => [], "served_by" => "api_key"},
      %{"id" => "m-paid", "efforts" => [], "served_by" => "api_key"}
    ]

    assert [%{"id" => "m-paid", "requires_allow_paid" => true}] =
             TeamModelPolicy.model_filter(@policy).(servable)
  end

  test "task_choice matches explicit allow_paid, rejects non-booleans, and ignores platform defaults" do
    restricted = %{
      "default_task_model" => %{"kind" => "platform", "tier" => "worker", "model" => "gpt-5.2"},
      "allowed_models" => [
        %{"kind" => "catalog", "model" => "gpt-5.2", "reasoning_effort" => "high"}
      ]
    }

    assert {:ok,
            %{
              "kind" => "catalog",
              "model" => "gpt-5.2",
              "reasoning_effort" => "high",
              "allow_paid" => false
            }} =
             TeamModelPolicy.task_choice(restricted, %{
               "kind" => "catalog",
               "model" => "gpt-5.2",
               "allow_paid" => false
             })

    assert {:error, :model_not_allowed_by_org} =
             TeamModelPolicy.task_choice(restricted, %{
               "kind" => "catalog",
               "model" => "gpt-5.2",
               "allow_paid" => true
             })

    for bad <- [nil, "false", 1] do
      assert {:error, :invalid_model_configuration} =
               TeamModelPolicy.task_choice(restricted, %{
                 "kind" => "catalog",
                 "model" => "gpt-5.2",
                 "allow_paid" => bad
               })
    end

    unrestricted = %{
      "allowed_models" => [],
      "default_task_model" => %{
        "kind" => "catalog",
        "model" => "gpt-5.2",
        "reasoning_effort" => "high"
      }
    }

    assert {:ok,
            %{
              "kind" => "catalog",
              "model" => "gpt-5.2",
              "reasoning_effort" => "high",
              "allow_paid" => false
            }} =
             TeamModelPolicy.task_choice(unrestricted, %{
               "kind" => "catalog",
               "model" => "gpt-5.2",
               "allow_paid" => false
             })

    assert {:ok, %{"kind" => "catalog", "model" => "gpt-5.2", "allow_paid" => true}} =
             TeamModelPolicy.task_choice(unrestricted, %{
               "kind" => "catalog",
               "model" => "gpt-5.2",
               "allow_paid" => true
             })
  end
end
