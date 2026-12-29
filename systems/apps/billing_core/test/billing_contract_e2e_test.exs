defmodule BillingContractE2ETest do
  use SystemsClock.Case, async: false

  use SystemsClock.Test, scope: ["Elixir.SalixStore", "Elixir.BillingCore"]
  alias BillingCore.{Accounts, Credits, LLMMetering, Repo, RepoCharges, ResourceMetering}
  alias BillingCore.Metering.PricingBackfill
  alias SalixAnalytics.LLMCallEvent

  @now ~U[2026-06-17 12:00:00Z]

  defmodule TypedSinkFake do
    def enqueue(rows, _opts), do: insert(rows) |> then(fn _ -> :ok end)

    def insert(rows) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.fetch_env!(:billing_core, :contract_test_pid),
        {:typed_rows, rows}
      )

      {:ok, length(rows)}
    end
  end

  setup do
    previous = SystemsRuntime.get_env(:billing_core, :contract_test_pid)
    SystemsRuntime.put_env(:billing_core, :contract_test_pid, SystemsRuntime.Proc.self())

    on_exit(fn ->
      if previous do
        SystemsRuntime.put_env(:billing_core, :contract_test_pid, previous)
      else
        SystemsRuntime.delete_env(:billing_core, :contract_test_pid)
      end
    end)

    :ok
  end

  setup context do
    if context[:repo] do
      unless SystemsRuntime.Proc.whereis(Repo), do: start_supervised!(Repo)
      owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
      on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(owner) end)
    end

    :ok
  end

  @tag :repo
  test "billing migrations retain VM and OpenRouter Claude prices" do
    rows =
      Repo.query!(
        "SELECT sku, usd_micros_per_unit FROM meter_pricing_catalog " <>
          "WHERE resource_kind = 'vm' AND provider = 'cloudflare' " <>
          "AND sku IN ('runtime-minimum', 'runtime-standard-1')"
      ).rows

    prices = Map.new(rows, fn [sku, rate] -> {sku, rate} end)
    assert map_size(prices) == 2
    assert Decimal.eq?(prices["runtime-minimum"], Decimal.new("35.84"))
    assert Decimal.eq?(prices["runtime-standard-1"], Decimal.new("20.56"))

    claude_rows =
      Repo.query!(
        "SELECT sku, usd_micros_per_unit FROM meter_pricing_catalog " <>
          "WHERE resource_kind = 'llm' AND provider = 'anthropic' AND component = 'input' " <>
          "AND sku IN ('anthropic/claude-opus-5.5', 'anthropic/claude-sonnet-5.5')"
      ).rows

    claude_prices = Map.new(claude_rows, fn [sku, rate] -> {sku, rate} end)
    assert map_size(claude_prices) == 2
    assert Decimal.eq?(claude_prices["anthropic/claude-opus-5.5"], Decimal.new("4"))
    assert Decimal.eq?(claude_prices["anthropic/claude-sonnet-5.5"], Decimal.new("2"))
  end

  @tag :repo
  test "every Claude input price has a one-hour cache write price of twice its amount" do
    [[inputs, unmatched]] =
      Repo.query!("""
      SELECT count(*), count(*) FILTER (WHERE hour.id IS NULL)
      FROM meter_pricing_catalog input
      LEFT JOIN meter_pricing_catalog hour
        ON hour.resource_kind = input.resource_kind AND hour.provider = input.provider
       AND hour.sku = input.sku AND hour.effective_at = input.effective_at
       AND hour.component = replace(input.component, 'input', 'cache_write_1h')
       AND hour.usd_micros_per_unit = input.usd_micros_per_unit * 2
      WHERE input.resource_kind = 'llm' AND input.sku ILIKE '%claude%'
        AND input.component IN ('input', 'input:short_context', 'input:long_context')
      """).rows

    assert inputs > 0
    assert unmatched == 0

    [[rate]] =
      Repo.query!(
        "SELECT usd_micros_per_unit FROM meter_pricing_catalog WHERE resource_kind = 'llm' " <>
          "AND provider = 'anthropic' AND sku = 'claude-sonnet-5-5' AND component = 'cache_write_1h'"
      ).rows

    assert Decimal.eq?(rate, Decimal.new("4"))
  end

  @tag :byok
  @tag :repo
  test "Comma tenant credentials preserve usage without model admission or ledger charges" do
    insert_price("llm", "input", "openai", "gpt-x", 2)
    comma_grant = issue_grant("comma_ba", 100, owner("comma", "comma_ba", "agent_round"))
    issue_grant("bridge_ba", 100, owner("bridge", "bridge_ba", "agent_round"))

    fact = %{
      repo: Repo,
      typed_sink: TypedSinkFake,
      billing_context: owner("comma", "comma_ba", "agent_round"),
      source_key: "byok:1",
      provider: "openai",
      model: "gpt-x",
      credential_scope: "tenant",
      metered_at: @now,
      usage: %{prompt_tokens: 10}
    }

    assert :ok = LLMMetering.before_llm_call(fact)
    assert :ok = deliver_llm(fact)

    settle_receive(
      {:typed_rows,
       [
         %{
           "charge_status" => "not_billable",
           "prompt_tokens" => 10,
           "billing_account_id" => "comma_ba"
         }
       ]}
    )

    assert ledger("comma_ba") == []
    assert remaining(comma_grant) == 100

    assert {:ok, charge} =
             deliver_llm(%{
               fact
               | credential_scope: "platform",
                 source_key: "platform:1"
             })

    assert charge.charged_credits == 20
    assert remaining(comma_grant) == 80

    assert {:ok, bridge_charge} =
             deliver_llm(%{
               fact
               | billing_context: owner("bridge", "bridge_ba", "agent_round"),
                 source_key: "bridge-private:1"
             })

    assert bridge_charge.charged_credits == 20
  end

  @tag :repo
  test "one-hour cache writes are charged at their own price" do
    insert_price("llm", "input", "anthropic", "claude-x", 2)
    insert_price("llm", "cache_write", "anthropic", "claude-x", 3)
    insert_price("llm", "cache_write_1h", "anthropic", "claude-x", 4)
    issue_grant("comma_ba", 1_000, owner("comma", "comma_ba", "agent_round"))

    # 100 prompt tokens: 60 written to the cache, 50 of them for an hour.
    assert {:ok, charge} =
             deliver_llm(%{
               repo: Repo,
               typed_sink: TypedSinkFake,
               billing_context: owner("comma", "comma_ba", "agent_round"),
               source_key: "claude:1h",
               provider: "anthropic",
               model: "claude-x",
               credential_scope: "platform",
               metered_at: @now,
               usage: %{
                 prompt_tokens: 100,
                 cache_write_input_tokens: 60,
                 cache_write_1h_input_tokens: 50
               }
             })

    assert charge.charged_credits == 40 * 2 + 10 * 3 + 50 * 4

    settle_receive({:typed_rows, [%{"prompt_tokens" => 100, "cache_write_input_tokens" => 60}]})
  end

  test "a Claude model on a direct Vertex AI URL bills as Anthropic" do
    vertex = "https://us-east5-aiplatform.googleapis.com/v1/projects/p/locations/us-east5"

    provider = fn base_url, model ->
      LLMMetering.usage_row(%{base_url: base_url, model: model, usage: %{prompt_tokens: 1}})[
        "provider"
      ]
    end

    assert provider.(vertex, "claude-sonnet-5-5") == "anthropic"
    assert provider.(vertex, "gemini-4-pro") == "gemini"

    assert provider.("https://generativelanguage.googleapis.com/v1beta", "gemini-4-pro") ==
             "gemini"
  end

  @tag :repo
  test "Comma and Bridge LLM metering writes typed rows and decrements the ledger" do
    comma = owner("comma", "comma_ba", "conversation_send")
    bridge = owner("bridge", "bridge_ba", "direct_deliver")
    insert_price("llm", "input", "openai", "gpt-x", 2)
    comma_grant = issue_grant("comma_ba", 100, comma)
    bridge_grant = issue_grant("bridge_ba", 100, bridge)

    assert meter_llm(comma, "comma:llm:1").charged_credits == 20
    assert meter_llm(bridge, "bridge:llm:1").charged_credits == 20
    assert remaining(comma_grant) == 80
    assert remaining(bridge_grant) == 80
    assert ledger("comma_ba") == [["comma:llm:1", "openai", "gpt-x", 20]]
    assert ledger("bridge_ba") == [["bridge:llm:1", "openai", "gpt-x", 20]]

    settle_receive(
      {:typed_rows,
       [
         %{
           "source" => "salix_agent.llm",
           "source_key" => "comma:llm:1",
           "entrypoint" => "conversation_send",
           "billing_account_id" => "comma_ba",
           "prompt_tokens" => 10
         }
       ]}
    )

    settle_receive(
      {:typed_rows,
       [
         %{
           "source" => "salix_agent.llm",
           "source_key" => "bridge:llm:1",
           "entrypoint" => "direct_deliver",
           "billing_account_id" => "bridge_ba",
           "prompt_tokens" => 10
         }
       ]}
    )
  end

  test "IM router and meeting actors keep entrypoint and actor attribution" do
    im = LLMCallEvent.build(llm_attrs(owner("bridge", "bridge_ba", "im_router"), "bridge:im:1"))

    meeting =
      LLMCallEvent.build(
        llm_attrs(owner("bridge", "bridge_ba", "meeting_runtime"), "meet:llm:1")
        |> Map.put(:actor_type, "system")
      )

    assert im["entrypoint"] == "im_router"
    assert im["product_owner_type"] == "organization"
    assert meeting["entrypoint"] == "meeting_runtime"
    assert meeting["actor_type"] == "system"
  end

  @tag :repo
  test "VM and storage contracts write typed rows and charge or waive" do
    insert_price("vm", "runtime", "fly", "shared", 5)
    grant = issue_grant("bridge_ba", 100, owner("bridge", "bridge_ba", "cloud_vm_sweeper"))

    assert {:ok, vm_charge} =
             ResourceMetering.meter_vm_interval(%{
               repo: Repo,
               typed_sink: TypedSinkFake,
               billing_account_id: "bridge_ba",
               source_key: "vm:1",
               provider: "fly",
               sku: "shared",
               quantity: 10,
               metered_at: @now,
               owner_snapshot: owner("bridge", "bridge_ba", "cloud_vm_sweeper")
             })

    assert vm_charge.charged_credits == 50
    settle_receive({:typed_rows, [%{"resource_kind" => "vm"}]})

    assert {:ok, waived} =
             ResourceMetering.meter_storage_sample(%{
               repo: Repo,
               typed_sink: TypedSinkFake,
               billing_account_id: "bridge_ba",
               source_key: "storage:1",
               provider: "aws",
               sku: "standard",
               quantity: 99,
               metered_at: @now,
               owner_snapshot: owner("bridge", "bridge_ba", "storage_snapshot")
             })

    assert waived.status == "waived_missing_pricing"
    assert waived.charged_credits == 0
    assert remaining(grant) == 50
    assert ledger("bridge_ba") == [["vm:1", "fly", "shared", 50]]
    settle_receive({:typed_rows, [%{"resource_kind" => "storage"}]})
  end

  @tag :repo
  test "unpriced usage stays waived after its price arrives" do
    grant = issue_grant("ba_1", 3)

    event = %{
      repo: Repo,
      typed_sink: false,
      billing_account_id: "ba_1",
      source_key: "missing:1",
      resource_kind: "storage",
      component: :byte_second,
      provider: "aws",
      sku: "standard",
      quantity: 5,
      metered_at: @now
    }

    assert {:ok, %{status: "waived_missing_pricing", charged_credits: 0, idempotent: false}} =
             RepoCharges.charge_meter_event(event)

    insert_price("storage", "byte_second", "aws", "standard", 1)
    assert %{selected_count: 0, charged_count: 0} = PricingBackfill.run(%{repo: Repo, now: @now})

    assert {:ok, %{status: "waived_missing_pricing", charged_credits: 0, idempotent: true}} =
             RepoCharges.charge_meter_event(event)

    assert ledger("ba_1") == []
    assert remaining(grant) == 3
  end

  defp meter_llm(owner, source_key) do
    assert {:ok, charge} =
             deliver_llm(%{
               repo: Repo,
               typed_sink: TypedSinkFake,
               billing_context: owner,
               source_key: source_key,
               provider: "openai",
               model: "gpt-x",
               metered_at: @now,
               usage: %{prompt_tokens: 10}
             })

    charge
  end

  defp llm_attrs(owner, source_key) do
    %{
      source: "e2e",
      source_key: source_key,
      entrypoint: owner["entrypoint"],
      surface: owner["surface"],
      billing_account_id: owner["billing_account_id"],
      product_owner_type: owner["product_owner_type"],
      product_owner_id: owner["product_owner_id"],
      tenant_id: owner["salix_tenant_id"],
      group_id: owner["salix_group_id"],
      actor_type: "user",
      provider: "openai",
      sku: "gpt-x",
      usage: %{prompt_tokens: 10}
    }
  end

  defp owner(surface, billing_account_id, entrypoint) do
    %{
      "surface" => surface,
      "billing_account_id" => billing_account_id,
      "product_owner_type" => if(surface == "bridge", do: "organization", else: "workspace"),
      "product_owner_id" => "#{surface}_owner",
      "salix_tenant_id" => "#{surface}_tenant",
      "salix_group_id" => "#{surface}_group",
      "entrypoint" => entrypoint
    }
  end

  defp insert_price(kind, component, provider, sku, usd_micros_per_unit) do
    Repo.query!(
      """
      INSERT INTO meter_pricing_catalog
        (id, resource_kind, provider, sku, component, meter_unit, usd_micros_per_unit,
         effective_at, version)
      VALUES ($1, $2, $3, $4, $5, 'unit', $6, $7, 'contract-test')
      """,
      [
        Enum.join(["contract-test", kind, provider, sku, component], ":"),
        kind,
        provider,
        sku,
        component,
        usd_micros_per_unit,
        @now
      ]
    )
  end

  # The account's surface and owner are those of the usage that it pays for.
  defp issue_grant(account_id, credits, owner \\ %{}) do
    :ok = Accounts.ensure_account(Map.merge(owner, %{repo: Repo, billing_account_id: account_id}))

    {:ok, %{id: id}} =
      Credits.issue_grant(%{
        repo: Repo,
        billing_account_id: account_id,
        credits: credits,
        valid_from: ~U[2026-06-01 00:00:00Z],
        expires_at: ~U[2027-01-01 00:00:00Z],
        source_type: "manual_contract",
        idempotency_key: "contract-test:#{account_id}"
      })

    id
  end

  defp remaining(grant_id) do
    [[remaining]] =
      Repo.query!("SELECT remaining_credits FROM credit_grants WHERE id = $1", [grant_id]).rows

    remaining
  end

  defp ledger(account_id) do
    Repo.query!(
      """
      SELECT source_key, provider, sku, charged_credits
      FROM credit_ledger WHERE billing_account_id = $1 ORDER BY source_key
      """,
      [account_id]
    ).rows
  end

  # Pricing and row-projection assertions run at the delivery boundary.
  # LLMUsageSinkTest covers the production hook's asynchronous handoff.
  defp deliver_llm(fact), do: LLMMetering.deliver(LLMMetering.usage_row(fact), fact)
end
