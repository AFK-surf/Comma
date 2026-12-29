defmodule BillingCore.CreditsTest do
  use SystemsClock.Case, async: false

  alias BillingCore.{Accounts, Credits, Repo}
  alias BillingCore.Entitlements.Policy

  @now ~U[2026-06-17 00:00:00Z]

  setup_all do
    unless SystemsRuntime.Proc.whereis(Repo), do: start_supervised!(Repo)
    Ecto.Migrator.run(Repo, :up, all: true)
    Ecto.Adapters.SQL.Sandbox.mode(Repo, :manual)
    :ok
  end

  describe "persisted grants" do
    setup do
      :ok = Ecto.Adapters.SQL.Sandbox.checkout(Repo)
      account = "credits-test"

      :ok =
        Accounts.ensure_account(%{
          repo: Repo,
          billing_account_id: account,
          surface: "comma",
          product_owner_type: "workspace",
          product_owner_id: account
        })

      %{account: account}
    end

    test "issue_grant/1 is idempotent by billing account and idempotency key", %{account: account} do
      attrs = %{
        repo: Repo,
        billing_account_id: account,
        credits: 100,
        valid_from: @now,
        expires_at: ~U[2026-07-17 00:00:00Z],
        source_type: "manual_contract",
        source_id: "manual_1",
        source_event_id: "operator_1",
        idempotency_key: "manual:2026-06",
        package_code: "bridge_contract",
        package_version: "2026-06",
        package_snapshot: %{"credits" => 100}
      }

      assert {:ok, %{id: id, status: "active", remaining_credits: 100, idempotent: false}} =
               Credits.issue_grant(attrs)

      assert {:ok, %{id: ^id, remaining_credits: 100, idempotent: true}} =
               Credits.issue_grant(%{attrs | credits: 999, package_snapshot: %{"credits" => 999}})

      policy = Policy.default()
      package = %{"credits" => 100}

      assert [[^id, 100, 100, ^policy, ^package]] =
               rows(
                 """
                 SELECT id, original_credits, remaining_credits, policy_snapshot, package_snapshot
                 FROM credit_grants WHERE billing_account_id = $1
                 """,
                 [account]
               )

      assert [
               [
                 ^id,
                 "issued",
                 "operator_1",
                 100,
                 %{"policy_snapshot" => ^policy, "package_snapshot" => ^package}
               ]
             ] =
               rows(
                 """
                 SELECT credit_grant_id, event_type, source_event_id, credits_delta, snapshot
                 FROM credit_grant_events WHERE billing_account_id = $1
                 """,
                 [account]
               )
    end

    test "grants without expiry remain available after a paid billing period", %{account: account} do
      assert {:ok, %{id: id, remaining_credits: 100}} =
               Credits.issue_grant(%{
                 repo: Repo,
                 billing_account_id: account,
                 credits: 100,
                 valid_from: @now,
                 source_type: "comma_signup",
                 source_id: "user_1",
                 source_event_id: "user_1",
                 idempotency_key: "comma_signup:user_1"
               })

      policy = Policy.default()

      assert [[^id, nil, 100, ^policy]] =
               rows(
                 """
                 SELECT id, expires_at, remaining_credits, policy_snapshot
                 FROM credit_grants
                 WHERE billing_account_id = $1 AND status = 'active' AND valid_from <= $2
                   AND (expires_at IS NULL OR expires_at > $2)
                 """,
                 [account, ~U[2027-06-17 00:00:00Z]]
               )
    end
  end

  test "policy normalizer rejects invalid persisted shapes" do
    assert {:ok,
            %{
              "usage_credits" => %{"mode" => "metered"},
              "llm_models" => %{"mode" => "unrestricted"}
            }} = Policy.normalize(nil)

    assert {:ok, %{"llm_models" => %{"mode" => "allowlist", "models" => ["gpt-x"]}}} =
             Policy.normalize(%{"llm_models" => %{"mode" => "allowlist", "models" => ["gpt-x"]}})

    assert {:error, {:invalid_llm_models, _}} =
             Policy.normalize(%{"llm_models" => %{"mode" => "allowlist", "models" => [nil]}})

    assert {:error, {:invalid_usage_credits, _}} =
             Policy.normalize(%{"usage_credits" => %{"mode" => "free_for_all"}})
  end

  test "policy normalizer keeps valid credit multipliers and rejects the rest" do
    policy = fn multipliers -> %{"usage_credits" => %{"credit_multipliers" => multipliers}} end

    assert {:ok, %{"usage_credits" => usage_credits} = normalized} =
             Policy.normalize(
               policy.(%{"llm:a" => "0.1250", "llm:b/c:free" => "2", "llm:d" => "1.0"})
             )

    assert usage_credits == %{
             "mode" => "metered",
             "credit_multipliers" => %{"llm:a" => "0.125", "llm:b/c:free" => "2", "llm:d" => "1"}
           }

    for valid <- ~w(0.1 0.2 0.25 0.32 0.5 1.25 10 0.000000000001 244140625 1000000000000) do
      assert {:ok, normalized} = Policy.normalize(policy.(%{"llm:a" => valid}))
      assert Policy.normalize(normalized) == {:ok, normalized}
      assert Decimal.equal?(Policy.credit_multiplier(normalized, "llm", "a"), valid)
    end

    assert Policy.normalize(normalized) == {:ok, normalized}
    refute Map.has_key?(Policy.default()["usage_credits"], "credit_multipliers")

    for invalid <- [
          %{},
          [],
          false,
          nil,
          "0.125",
          %{"llm:a" => 0.125},
          %{"llm:a" => "0"},
          %{"llm:a" => "-0.125"},
          %{"llm:a" => "NaN"},
          %{"llm:a" => "Infinity"},
          %{"llm:a" => "0.125x"},
          %{"llm:a" => ""},
          # The reciprocal has no finite decimal form.
          %{"llm:a" => "0.3"},
          %{"llm:a" => "0.7"},
          %{"llm:a" => "3"},
          # Out of range.
          %{"llm:a" => "99e6144"},
          %{"llm:a" => "1e6144"},
          %{"llm:a" => "1e13"},
          %{"llm:a" => "1e-13"},
          %{"llm:a" => "1073741824"},
          %{"llm:a" => String.duplicate("0", 100) <> "1"},
          %{" " => "0.125"},
          %{"llm" => "0.125"},
          %{"llm:" => "0.125"},
          %{":a" => "0.125"},
          %{"llm: a" => "0.125"},
          %{"llm:a " => "0.125"},
          %{"llm:a\n" => "0.125"},
          %{<<"llm:", 255>> => "0.125"},
          # `*` is only the whole target.
          %{"*" => "0.125"},
          %{"*:*" => "0.125"},
          %{"*:a" => "0.125"},
          %{"llm*:a" => "0.125"},
          %{"llm:deepseek-*" => "0.125"},
          %{"llm:*-flash" => "0.125"},
          %{"llm:**" => "0.125"},
          %{"llm:*" => "0.3"},
          %{"llm:a" => "0.125", "llm:b" => nil}
        ] do
      assert {:error, {:invalid_credit_multipliers, _}} = Policy.normalize(policy.(invalid)),
             inspect(invalid)
    end

    # An atom key configures it too.
    assert {:error, {:invalid_credit_multipliers, _}} =
             Policy.normalize(%{usage_credits: %{credit_multipliers: false}})
  end

  test "credit_multiplier/4 matches the catalog model, then the sku, else costs 1" do
    policy = %{
      "usage_credits" => %{
        "mode" => "metered",
        "credit_multipliers" => %{"llm:model" => "0.125", "llm:sku" => "0.5"}
      }
    }

    multiplier = fn args -> Policy |> apply(:credit_multiplier, args) |> Decimal.to_string() end

    assert multiplier.([policy, :llm, "sku", "model"]) == "0.125"
    assert multiplier.([policy, "llm", "sku", "unlisted"]) == "0.5"
    assert multiplier.([policy, "llm", "sku"]) == "0.5"
    assert multiplier.([policy, "llm", "unlisted"]) == "1"
    assert multiplier.([policy, "vm", "sku", "model"]) == "1"
    assert multiplier.([Policy.default(), "llm", "sku", "model"]) == "1"
    assert multiplier.([nil, "llm", "sku", "model"]) == "1"

    # A missing model or sku matches no entry, not even a malformed stored one.
    malformed = %{
      "usage_credits" => %{"credit_multipliers" => %{"llm:" => "0.125", "llm:sku" => "0.5"}}
    }

    for missing <- [nil, ""] do
      assert multiplier.([malformed, "llm", "sku", missing]) == "0.5"
      assert multiplier.([malformed, "llm", missing, missing]) == "1"
    end
  end

  test "credit_multiplier matches the whole kind last, and never for external API calls" do
    assert {:ok, policy} =
             Policy.normalize(%{
               "usage_credits" => %{
                 "credit_multipliers" => %{
                   "llm:model" => "0.125",
                   "llm:sku" => "0.25",
                   "llm:*" => "0.5"
                 }
               }
             })

    multiplier = fn args -> Policy |> apply(:credit_multiplier, args) |> Decimal.to_string() end

    for channel <- [[], [channel: nil], [channel: "comma"]] do
      assert multiplier.([policy, "llm", "sku", "model", channel]) == "0.125"
      assert multiplier.([policy, "llm", "sku", "unlisted", channel]) == "0.25"
      assert multiplier.([policy, "llm", "unlisted", "unlisted", channel]) == "0.5"
      assert multiplier.([policy, "llm", "unlisted", nil, channel]) == "0.5"
      assert multiplier.([policy, "vm", "sku", "model", channel]) == "1"
    end

    assert multiplier.([policy, "llm", "unlisted"]) == "0.5"

    for channel <- ["external_api", :external_api] do
      assert multiplier.([policy, "llm", "sku", "model", [channel: channel]]) == "0.125"
      assert multiplier.([policy, "llm", "sku", "unlisted", [channel: channel]]) == "0.25"
      assert multiplier.([policy, "llm", "unlisted", "unlisted", [channel: channel]]) == "1"
      # A caller cannot name the wildcard as its model.
      assert multiplier.([policy, "llm", "*", "*", [channel: channel]]) == "1"
    end
  end

  test "policy normalizer keeps a boolean external_api and rejects the rest" do
    for mode <- ["metered", "unlimited_metered"], value <- [true, false] do
      usage_credits = %{"mode" => mode, "external_api" => value}

      assert {:ok, %{"usage_credits" => ^usage_credits} = normalized} =
               Policy.normalize(%{"usage_credits" => usage_credits})

      assert Policy.normalize(normalized) == {:ok, normalized}

      assert {:ok, ^normalized} =
               Policy.normalize(%{usage_credits: %{mode: mode, external_api: value}})
    end

    for mode <- ["metered", "unlimited_metered"], invalid <- [nil, "true", 1, %{}] do
      assert {:error, {:invalid_usage_credits, _}} =
               Policy.normalize(%{
                 "usage_credits" => %{"mode" => mode, "external_api" => invalid}
               })
    end

    # An absent key stays absent, so older snapshots keep their shape.
    refute Map.has_key?(Policy.default()["usage_credits"], "external_api")

    assert {:ok, %{"usage_credits" => %{"mode" => "metered"} = usage_credits}} =
             Policy.normalize(%{"usage_credits" => %{"mode" => "metered"}})

    assert map_size(usage_credits) == 1
  end

  test "active usage mode treats unlimited as an entitlement expansion" do
    metered = %{"usage_credits" => %{"mode" => "metered"}}
    unlimited = %{"usage_credits" => %{"mode" => "unlimited_metered"}}

    assert Policy.active_usage_mode([metered]) == :metered
    assert Policy.active_usage_mode([metered, unlimited]) == :unlimited_metered

    assert Policy.merge_active([metered, unlimited])["usage_credits"]["mode"] ==
             "unlimited_metered"
  end

  test "merge_active/1 preserves non-credit entitlement dimensions" do
    merged =
      Policy.merge_active([
        %{
          "usage_credits" => %{"mode" => "metered"},
          "llm_models" => %{"mode" => "allowlist", "models" => ["gpt-a"]},
          "vm_concurrency" => %{"mode" => "limit", "limit" => 2},
          "storage_hard_cap" => %{"mode" => "limit", "bytes" => 100}
        },
        %{
          "usage_credits" => %{"mode" => "unlimited_metered"},
          "llm_models" => %{"mode" => "allowlist", "models" => ["gpt-b"]},
          "vm_concurrency" => %{"mode" => "limit", "limit" => 4},
          "storage_hard_cap" => %{"mode" => "limit", "bytes" => 50}
        }
      ])

    assert merged["usage_credits"]["mode"] == "unlimited_metered"
    assert merged["llm_models"] == %{"mode" => "allowlist", "models" => ["gpt-a", "gpt-b"]}
    assert merged["vm_concurrency"] == %{"mode" => "limit", "limit" => 4}
    assert merged["storage_hard_cap"] == %{"mode" => "limit", "bytes" => 100}
  end

  defp rows(sql, params), do: Ecto.Adapters.SQL.query!(Repo, sql, params).rows
end
