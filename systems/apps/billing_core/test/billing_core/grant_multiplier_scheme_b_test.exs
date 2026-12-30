defmodule BillingCore.GrantMultiplierSchemeBTest do
  use SystemsClock.Case, async: false

  alias BillingCore.{Accounts, Credits, FeeControl, LLMMetering, Repo, RepoCharges}
  alias BillingCore.Metering.{LLMUsageSink, PricingBackfill}
  alias Ecto.Adapters.SQL
  alias SalixAnalytics.TypedSinkWorker

  @start ~U[2026-06-17 00:00:00.000000Z]
  @now ~U[2026-06-17 01:00:00.000000Z]
  @expiry ~U[2026-06-18 00:00:00.000000Z]
  @model "deepseek-flash"
  @discount %{("llm:" <> @model) => "0.125"}
  @failover [
    {"openrouter", "~deepseek/deepseek-flash-latest"},
    {"fireworks", "accounts/fireworks/routers/deepseek-flash-latest"}
  ]

  # Maps the failover routes to the catalog model, as `Comma.Billing.HostedModels` does.
  defmodule RoutePolicy do
    def free_call?(_fact), do: {:ok, false}

    def catalog_model(provider, model) do
      if String.contains?(model, "deepseek-flash-latest") and
           provider in ["openrouter", "fireworks"],
         do: "deepseek-flash"
    end
  end

  # Hands the queued entries to the test instead of delivering them.
  defmodule CaptureSink do
    def insert(entries) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.fetch_env!(:billing_core, :multiplier_test_pid),
        {:queued, entries}
      )

      {:ok, length(entries)}
    end
  end

  setup_all do
    unless SystemsRuntime.Proc.whereis(Repo), do: start_supervised!(Repo)
    :ok
  end

  setup do
    owner = SQL.Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> SQL.Sandbox.stop_owner(owner) end)

    account = "ba_multiplier_#{SystemsRuntime.Proc.unique_integer([:positive])}"

    event = %{
      repo: Repo,
      billing_account_id: account,
      resource_kind: "llm",
      provider: "multiplier-test",
      sku: @model,
      metered_at: @now,
      surface: "comma",
      product_owner_type: "workspace",
      product_owner_id: account,
      typed_sink: false
    }

    assert :ok = Accounts.ensure_account(event)
    price!("llm", "multiplier-test", @model)
    %{event: event}
  end

  test "eight calls of one list credit spend one credit and keep the balance", %{event: event} do
    grant!(event, "monthly", 100, @discount)

    for n <- 1..7 do
      assert %{
               calculated_credits: 1,
               charged_credits: 0,
               grace_credits: 0,
               grant_debits: [],
               balance_after: 100,
               status: "charged"
             } = charge!(event, "call-#{n}", 1)

      assert_remainder(event, Decimal.mult(n, Decimal.new("0.125")))
      assert balance(event) == 100
    end

    assert %{charged_credits: 1, grace_credits: 0, balance_after: 99} =
             charge!(event, "call-8", 1)

    assert_remainder(event, 0)
    assert balance(event) == 99
    assert grants(event) == %{"monthly" => 99}
  end

  test "usage of nothing keeps the balance", %{event: event} do
    grant!(event, "monthly", 100, @discount)

    assert %{charged_credits: 0, balance_after: 100} = charge!(event, "nothing", 0)
    assert balance(event) == 100
  end

  test "one call spans two multipliers and the ledger explains each debit", %{event: event} do
    grant!(event, "monthly", 10, @discount, @expiry)
    grant!(event, "gift", 1_000, nil)

    # Ten credits pay 80 of the list price; 23.6 is left for the gift.
    assert %{charged_credits: 33, calculated_credits: 103, grace_credits: 0, balance_after: 977} =
             charge!(event, "span", "103.6")

    assert grants(event) == %{"monthly" => 0, "gift" => 977}
    assert_remainder(event, "0.6")

    assert ledger_debits(event, "span") == [
             %{
               "grant_id" => grant_id(event, "monthly"),
               "credits" => 10,
               "multiplier" => "0.125",
               "list_credits" => "80"
             },
             %{"grant_id" => grant_id(event, "gift"), "credits" => 23}
           ]
  end

  test "a fraction the first grant can still pay does not reach the next grant", %{event: event} do
    grant!(event, "monthly", 10, @discount, @expiry)
    grant!(event, "gift", 1_000, nil)

    assert %{charged_credits: 1, grace_credits: 0} = charge!(event, "within", 13)
    assert grants(event) == %{"monthly" => 9, "gift" => 1_000}
    assert_remainder(event, "0.625")
  end

  test "a carried fraction keeps its value when the grant expires", %{event: event} do
    grant!(event, "monthly", 10, @discount, @expiry)
    grant!(event, "gift", 1_000, nil)

    for n <- 1..7, do: assert(%{charged_credits: 0} = charge!(event, "early-#{n}", 1))
    assert_remainder(event, "0.875")

    # 0.875 + 1.0, not 7 + 1.
    later = %{event | metered_at: DateTime.add(@expiry, 1, :second)}
    assert %{charged_credits: 1, balance_after: 999} = charge!(later, "late", 1)
    assert grants(event) == %{"monthly" => 10, "gift" => 999}
    assert_remainder(event, "0.875")
  end

  test "a grant pays the carried fraction before new usage when it runs out", %{event: event} do
    grant!(event, "monthly", 1, @discount, @expiry)
    grant!(event, "gift", 1_000, nil)

    assert %{charged_credits: 0} = charge!(event, "carry", 4)
    assert_remainder(event, "0.5")

    # The last half credit pays 4 of 10; the gift pays 6.
    assert %{charged_credits: 7, grant_debits: [%{list_credits: "4"}, %{credits: 6}]} =
             charge!(event, "rest", 10)

    assert grants(event) == %{"monthly" => 0, "gift" => 994}
    assert_remainder(event, 0)
  end

  test "usage beyond every grant is grace at list price", %{event: event} do
    grant!(event, "monthly", 10, @discount)

    assert %{charged_credits: 33, grace_credits: 23, balance_after: 0, status: "grace"} =
             charge!(event, "grace", "103.6")

    assert_remainder(event, "0.6")
  end

  test "a remainder stays exact across charges and grants", %{event: event} do
    grant!(event, "monthly", 10, %{("llm:" <> @model) => "0.32"}, @expiry)
    grant!(event, "gift", 1_000, %{("llm:" <> @model) => "0.2"})

    # 20 * 0.32 = 6.4.
    assert %{charged_credits: 6} = charge!(event, "first", 20)
    assert_remainder(event, "0.4")

    # The last 4 credits pay the carried 0.4 and 11.25 of the list price. The
    # gift pays the other 8.75 at 0.2: 1.75.
    assert %{charged_credits: 5, grant_debits: [%{list_credits: "11.25"}, %{credits: 1}]} =
             charge!(event, "second", 20)

    assert_remainder(event, "0.75")

    # 0.75 + 1.25 * 0.2 = 1.
    assert %{charged_credits: 1, grace_credits: 0} = charge!(event, "third", "1.25")
    assert_remainder(event, 0)
    assert grants(event) == %{"monthly" => 0, "gift" => 998}
  end

  test "a grant with a multiplier that is not exact is refused", %{event: event} do
    assert_raise ArgumentError, ~r/invalid_credit_multipliers/, fn ->
      issue(event, "thirds", 10, %{("llm:" <> @model) => "0.3"}, nil)
    end

    assert grants(event) == %{}
  end

  test "a discounted charge spans the 512-grant page", %{event: event} do
    single_credit_grants!(event, 513)

    assert %{charged_credits: 513, grace_credits: 0, balance_after: 0} =
             charge!(event, "pages", 513 * 8)

    assert balance(event) == 0
    assert_remainder(event, 0)
  end

  for {name, list, charged, left} <- [
        {"pays nothing yet", 1, 0, 513},
        {"spends exactly the first page", 4_096, 512, 1}
      ] do
    test "the balance counts the grants after a page that #{name}", %{event: event} do
      single_credit_grants!(event, 513)

      assert %{
               charged_credits: unquote(charged),
               grace_credits: 0,
               balance_after: unquote(left),
               balance_after_snapshot: %{available_credits: unquote(left)}
             } = charge!(event, "page", unquote(list))

      assert balance(event) == unquote(left)

      assert [[unquote(left), snapshot]] =
               rows(
                 """
                 SELECT balance_after, balance_after_snapshot FROM credit_ledger
                 WHERE billing_account_id = $1
                 """,
                 [event.billing_account_id]
               )

      assert %{"available_credits" => unquote(left)} = Jason.decode!(snapshot)
    end
  end

  test "a failover route costs the same as the model; other usage pays list price", %{
    event: event
  } do
    previous = SystemsRuntime.fetch_env(:billing_core, :llm_billing_policy)
    SystemsRuntime.put_env(:billing_core, :llm_billing_policy, RoutePolicy)
    SystemsRuntime.put_env(:billing_core, :multiplier_test_pid, self())

    on_exit(fn ->
      SystemsRuntime.delete_env(:billing_core, :multiplier_test_pid)

      case previous do
        {:ok, policy} -> SystemsRuntime.put_env(:billing_core, :llm_billing_policy, policy)
        :error -> SystemsRuntime.delete_env(:billing_core, :llm_billing_policy)
      end
    end)

    worker =
      start_supervised!(
        {TypedSinkWorker,
         name: BillingCore.Metering.LLMUsageWorker,
         sink: CaptureSink,
         sink_name: "llm_usage",
         max_buffer: 4,
         flush_ms: 60_000}
      )

    grant!(event, "monthly", 1_000, @discount)

    for {{provider, model}, index} <- Enum.with_index(@failover) do
      price!("llm", provider, model)

      fact = %{
        repo: Repo,
        billing_account_id: event.billing_account_id,
        surface: "comma",
        product_owner_type: "workspace",
        product_owner_id: event.billing_account_id,
        provider: provider,
        model: model,
        source_key: "failover-#{index}",
        metered_at: @now,
        typed_sink: false,
        charge_typed_sink: false,
        fee_control_typed_sink: false,
        usage: %{"prompt_tokens" => 800}
      }

      # 1_000 credits, less those already spent, pay a list price of over 2_000.
      assert {:ok, %{allowed?: true}} =
               LLMMetering.before_llm_call(Map.put(fact, :estimated_credits, 2_000))

      # The queue drops the outbound model, so the entry carries the catalog id.
      assert :ok = LLMMetering.after_llm_call(fact)
      assert {:ok, 1} = TypedSinkWorker.flush(worker)
      assert_received {:queued, [%{fact: %{catalog_model: @model}} = entry]}
      assert {:ok, 1} = LLMUsageSink.insert([entry])

      assert [%{"credits" => 100, "multiplier" => "0.125"}] =
               ledger_debits(event, "failover-#{index}")
    end

    assert grants(event) == %{"monthly" => 800}

    for kind <- ["vm", "voice"] do
      price!(kind, "multiplier-test", @model)

      assert %{charged_credits: 100, grant_debits: [debit]} =
               charge!(%{event | resource_kind: kind}, kind, 100)

      refute Map.has_key?(debit, :multiplier)
    end

    assert grants(event) == %{"monthly" => 600}
  end

  test "an external call that the queue refuses is charged at once, and only once", %{
    event: event
  } do
    SystemsRuntime.put_env(:billing_core, :multiplier_test_pid, self())
    on_exit(fn -> SystemsRuntime.delete_env(:billing_core, :multiplier_test_pid) end)
    usage_grant!(event, "monthly", 1_000, %{"external_api" => true})

    fact = fn source_key, channel ->
      %{
        billing_account_id: event.billing_account_id,
        surface: "comma",
        product_owner_type: "workspace",
        product_owner_id: event.billing_account_id,
        provider: "multiplier-test",
        model: @model,
        source_key: source_key,
        channel: channel,
        metered_at: @now,
        usage: %{"prompt_tokens" => 100}
      }
    end

    # No queue runs.
    assert {:ok, _} = LLMMetering.after_llm_call(fact.("no-queue", "external_api"))
    assert {:error, :unavailable} = LLMMetering.after_llm_call(fact.("inside", nil))
    assert balance(event) == 900

    worker =
      start_supervised!(
        {TypedSinkWorker,
         name: BillingCore.Metering.LLMUsageWorker,
         sink: CaptureSink,
         sink_name: "llm_usage",
         max_buffer: 1,
         flush_ms: 60_000}
      )

    assert :ok = LLMMetering.after_llm_call(fact.("first", nil))
    assert {:ok, _} = LLMMetering.after_llm_call(fact.("full-queue", "external_api"))
    assert {:error, :queue_full} = LLMMetering.after_llm_call(fact.("inside", nil))
    assert balance(event) == 800

    # The queue takes the same call later: the ledger already has it.
    for source_key <- ["no-queue", "full-queue"] do
      assert {:ok, 1} = TypedSinkWorker.flush(worker)
      assert_received {:queued, [_entry]}
      assert :ok = LLMMetering.after_llm_call(fact.(source_key, "external_api"))
      assert {:ok, 1} = TypedSinkWorker.flush(worker)
      assert_received {:queued, [entry]}
      assert {:ok, 1} = LLMUsageSink.insert([entry])
      assert :ok = LLMMetering.after_llm_call(fact.("next", nil))
    end

    assert balance(event) == 800

    assert [["full-queue"], ["no-queue"]] =
             rows(
               "SELECT source_key FROM credit_ledger WHERE billing_account_id = $1 ORDER BY 1",
               [event.billing_account_id]
             )
  end

  test "fee control compares an estimate with what the grants can pay for", %{event: event} do
    grant!(event, "monthly", 500_000, @discount)

    # 500_000 / 0.125 = 4_000_000 of list price.
    assert %{allowed?: true, balance_snapshot: 500_000} = authorize!(event, :llm, 2_000_000)
    assert %{allowed?: true} = authorize!(event, :llm, 4_000_000)

    assert %{allowed?: false, reason: "insufficient_credits"} =
             authorize!(event, :llm, 4_000_001)

    assert %{allowed?: false, reason: "insufficient_credits"} =
             authorize!(event, :vm, 2_000_000)

    assert %{allowed?: false} = authorize!(%{event | sku: "other-model"}, :llm, 2_000_000)

    failover = Map.merge(event, %{sku: "routed-sku", catalog_model: @model})
    assert %{allowed?: true} = authorize!(failover, :llm, 2_000_000)

    # An ordinary grant adds its credits at list price.
    grant!(event, "gift", 100, nil)
    assert %{allowed?: true, balance_snapshot: 500_100} = authorize!(event, :llm, 4_000_100)
    assert %{allowed?: false} = authorize!(event, :llm, 4_000_101)
  end

  test "fee control divides a large balance exactly", %{event: event} do
    credits = 1_234_567_890_123_456_789
    grant!(event, "monthly", credits, %{("llm:" <> @model) => "0.000000000001"})

    payable = credits * 1_000_000_000_000
    assert %{allowed?: true} = authorize!(event, :llm, payable)
    assert %{allowed?: false} = authorize!(event, :llm, payable + 1)
  end

  test "an exact entry decides before the entry for the whole kind", %{event: event} do
    grant!(event, "monthly", 1_000, %{("llm:" <> @model) => "0.125", "llm:*" => "0.5"})

    assert %{charged_credits: 10, grant_debits: [%{multiplier: "0.125"}]} =
             charge!(event, "exact", 80)

    other = %{event | sku: "other-model"}
    price!("llm", "multiplier-test", "other-model")

    assert %{charged_credits: 40, grant_debits: [%{multiplier: "0.5"}]} =
             charge!(other, "whole-kind", 80)

    external = Map.put(event, :channel, "external_api")

    usage_grant!(event, "api", 1_000, %{
      "external_api" => true,
      "credit_multipliers" => %{"llm:*" => "0.5"}
    })

    assert %{charged_credits: 80, grant_debits: [debit]} = charge!(external, "api", 80)
    refute Map.has_key?(debit, :multiplier)
    assert grants(event) == %{"monthly" => 950, "api" => 920}
  end

  test "an external API call keeps the exact entries", %{event: event} do
    usage_grant!(event, "api", 1_000, %{
      "external_api" => true,
      "credit_multipliers" => %{("llm:" <> @model) => "0.125", "llm:*" => "0.5"}
    })

    assert %{charged_credits: 10, grant_debits: [%{multiplier: "0.125"}]} =
             charge!(Map.put(event, :channel, "external_api"), "exact", 80)
  end

  test "only a grant that allows external API calls pays for one", %{event: event} do
    external = Map.put(event, :channel, "external_api")

    usage_grant!(event, "absent", 100, %{}, @expiry)
    usage_grant!(event, "refused", 100, %{"external_api" => false}, @expiry)

    # Neither grant pays, and the account keeps its balance.
    assert %{charged_credits: 10, grace_credits: 10, grant_debits: [], status: "grace"} =
             charge!(external, "refused", 10)

    assert grants(event) == %{"absent" => 100, "refused" => 100}
    assert balance(event) == 200

    usage_grant!(event, "allowed", 100, %{"external_api" => true})

    assert %{charged_credits: 10, grace_credits: 0, balance_after: 290} =
             charge!(external, "allowed", 10)

    assert grants(event) == %{"absent" => 100, "refused" => 100, "allowed" => 90}
    assert balance(event) == 290

    # `resource_kinds` still limits a grant that allows external API calls.
    usage_grant!(
      event,
      "vm-only",
      100,
      %{"external_api" => true, "resource_kinds" => ["vm"]},
      @expiry
    )

    assert %{charged_credits: 1} = charge!(external, "vm-only", 1)
    assert %{"vm-only" => 100, "allowed" => 89} = grants(event)
    # The balance still counts the grant for another resource kind.
    assert balance(event) == 389

    # Usage without a channel spends the grants in their usual order.
    assert %{charged_credits: 250, grace_credits: 0} = charge!(event, "in-product", 250)
    assert %{"absent" => 0, "refused" => 0, "allowed" => 39} = grants(event)
  end

  test "an unlimited grant covers external API calls only when it allows them", %{event: event} do
    external = Map.put(event, :channel, "external_api")
    usage_grant!(event, "unlimited", 0, %{"mode" => "unlimited_metered"})
    usage_grant!(event, "gift", 100, %{})
    usage_grant!(event, "vm-only", 100, %{"resource_kinds" => ["vm"]})

    assert %{status: "unlimited_metered"} = charge!(event, "in-product", 10)
    assert %{status: "grace", grace_credits: 10} = charge!(external, "refused", 10)

    usage_grant!(event, "unlimited-api", 0, %{
      "mode" => "unlimited_metered",
      "external_api" => true
    })

    assert %{status: "unlimited_metered", charged_credits: 0, balance_after: 200} =
             charge!(external, "allowed", 10)

    assert balance(event) == 200
  end

  test "a stored external_api that is not the boolean true allows no external API call", %{
    event: event
  } do
    external = Map.put(event, :channel, "external_api")
    usage_grant!(event, "stored", 100, %{"external_api" => true})

    for {value, index} <- Enum.with_index(["true", "invalid", 1, nil, %{}, [true]]) do
      SQL.query!(
        Repo,
        """
        UPDATE credit_grants
        SET policy_snapshot = jsonb_set(policy_snapshot, '{usage_credits,external_api}', $2::text::jsonb)
        WHERE id = $1
        """,
        [grant_id(event, "stored"), Jason.encode!(value)]
      )

      assert %{status: "grace", grace_credits: 10, grant_debits: []} =
               charge!(external, "stored-#{index}", 10),
             inspect(value)
    end

    assert grants(event) == %{"stored" => 100}
  end

  test "a pending charge keeps its channel for the replay", %{event: event} do
    pending =
      event
      |> Map.take([:billing_account_id, :resource_kind, :provider, :sku, :metered_at])
      |> Map.put(:source_key, "pending")

    snapshot = pending |> Map.put(:channel, "external_api") |> PricingBackfill.meter_snapshot()

    assert %{channel: "external_api"} =
             pending
             |> Map.put(:meter_snapshot, Jason.encode!(snapshot))
             |> PricingBackfill.pending_event(%{repo: Repo})
  end

  defp grant!(event, name, credits, multipliers, expires_at \\ nil),
    do: assert({:ok, _} = issue(event, name, credits, multipliers, expires_at))

  defp usage_grant!(event, name, credits, usage_credits, expires_at \\ nil) do
    policy = %{"usage_credits" => usage_credits}
    assert {:ok, _} = issue_policy(event, name, credits, policy, expires_at)
  end

  defp issue(event, name, credits, multipliers, expires_at),
    do: issue_policy(event, name, credits, policy(multipliers), expires_at)

  defp issue_policy(event, name, credits, policy, expires_at) do
    Credits.issue_grant(%{
      repo: Repo,
      id: grant_id(event, name),
      billing_account_id: event.billing_account_id,
      credits: credits,
      valid_from: @start,
      expires_at: expires_at,
      source_type: "test",
      source_id: name,
      idempotency_key: name,
      policy_snapshot: policy
    })
  end

  defp single_credit_grants!(event, count) do
    SQL.query!(
      Repo,
      """
      INSERT INTO credit_grants (
        id, billing_account_id, original_credits, remaining_credits, valid_from,
        source_type, source_id, idempotency_key, status, priority, policy_snapshot
      )
      SELECT $1 || '_' || n, $1, 1, 1, $2, 'test', 'page', 'page_' || n, 'active', 0, $3
      FROM generate_series(1, $4::integer) n
      """,
      [event.billing_account_id, @start, policy(@discount), count]
    )
  end

  defp grant_id(event, name), do: event.billing_account_id <> "_" <> name

  defp policy(nil), do: nil

  defp policy(multipliers),
    do: %{"usage_credits" => %{"mode" => "metered", "credit_multipliers" => multipliers}}

  # One credit of list price for each token.
  defp price!(kind, provider, sku) do
    SQL.query!(
      Repo,
      """
      INSERT INTO meter_pricing_catalog
        (id, resource_kind, provider, sku, component, meter_unit,
         usd_micros_per_unit, effective_at, version)
      SELECT 'multiplier:' || $1 || ':' || $2 || ':' || $3 || ':' || component,
             $1, $2, $3, component, 'token', 1, $4, 'zz-multiplier-test'
      FROM unnest(ARRAY['input', 'output', 'cache_read', 'cache_write']) component
      """,
      [kind, provider, sku, @start]
    )
  end

  defp charge!(event, source_key, quantity) do
    assert {:ok, charge} =
             event
             |> Map.merge(%{
               source_key: source_key,
               meter_components: [
                 %{component: :input, meter_unit: :token, quantity: Decimal.new(quantity)}
               ]
             })
             |> RepoCharges.charge_meter_event()

    charge
  end

  defp authorize!(event, kind, estimated) do
    assert {:ok, decision} =
             FeeControl.authorize(%{
               repo: Repo,
               billing_account_id: event.billing_account_id,
               resource_kind: kind,
               action: :start,
               provider: event.provider,
               sku: event.sku,
               catalog_model: event[:catalog_model],
               checked_at: @now,
               estimated_credits: estimated
             })

    decision
  end

  defp grants(event) do
    for [name, remaining] <-
          rows(
            "SELECT source_id, remaining_credits FROM credit_grants WHERE billing_account_id = $1",
            [event.billing_account_id]
          ),
        into: %{},
        do: {name, remaining}
  end

  defp balance(event) do
    [[balance]] =
      rows("SELECT balance_credits FROM credit_balances WHERE billing_account_id = $1", [
        event.billing_account_id
      ])

    balance
  end

  defp assert_remainder(event, expected) do
    [[remainder]] =
      rows(
        """
        SELECT remainder_credits FROM meter_rounding_remainders
        WHERE billing_account_id = $1 AND resource_kind = $2 AND provider = $3 AND sku = $4
        """,
        [event.billing_account_id, event.resource_kind, event.provider, event.sku]
      )

    assert Decimal.equal?(remainder, Decimal.new(expected)),
           "expected a remainder of #{expected}, got #{remainder}"
  end

  defp ledger_debits(event, source_key) do
    [[debits]] =
      rows(
        "SELECT grant_debits FROM credit_ledger WHERE billing_account_id = $1 AND source_key = $2",
        [event.billing_account_id, source_key]
      )

    if is_binary(debits), do: Jason.decode!(debits), else: debits
  end

  defp rows(query, params), do: SQL.query!(Repo, query, params).rows
end
