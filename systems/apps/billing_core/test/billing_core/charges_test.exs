defmodule BillingCore.ChargesTest do
  use SystemsClock.Case, async: false

  alias BillingCore.{Accounts, Credits, Repo, RepoCharges}
  alias BillingCore.Metering.PricingBackfill

  @now ~U[2026-06-17 00:00:00Z]
  @valid_from ~U[2026-06-01 00:00:00Z]
  @expires_at ~U[2026-06-18 00:00:00Z]
  @account "single-charge-test"
  @sku "single-charge-test-tokens"

  setup_all do
    unless SystemsRuntime.Proc.whereis(Repo), do: start_supervised!(Repo)
    Ecto.Migrator.run(Repo, :up, all: true)
    Ecto.Adapters.SQL.Sandbox.mode(Repo, :manual)
    :ok
  end

  setup do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(Repo)
    :ok = Accounts.ensure_account(event())
    :ok
  end

  test "charge_meter_event/1 is idempotent by billing account and source key" do
    insert_price("llm")
    grant = issue_grant("first", 100)

    assert {:ok, %{id: id, status: "charged", charged_credits: 10, grant_debits: debits}} =
             RepoCharges.charge_meter_event(event())

    assert debits == [%{grant_id: grant, credits: 10}]

    assert {:ok, %{id: ^id, idempotent: true, charged_credits: 10, balance_after: 90}} =
             RepoCharges.charge_meter_event(event(quantity: 99))

    assert remaining(grant) == 90

    assert [[90]] =
             rows("SELECT balance_credits FROM credit_balances WHERE billing_account_id = $1", [
               @account
             ])

    assert [[^id, 10, snapshot, grant_debits]] =
             rows(
               """
               SELECT id, charged_credits, balance_after_snapshot, grant_debits
               FROM credit_ledger WHERE billing_account_id = $1
               """,
               [@account]
             )

    assert %{"available_credits" => 90, "entitlement_mode" => "metered"} =
             BillingCore.Metadata.object(snapshot)

    debits = if is_binary(grant_debits), do: Jason.decode!(grant_debits), else: grant_debits
    assert debits == [%{"grant_id" => grant, "credits" => 10}]
  end

  test "a grant with resource kinds pays only for those kinds" do
    insert_price("llm")
    insert_price("vm")

    grant =
      issue_grant("restricted", 100,
        policy_snapshot: %{
          "usage_credits" => %{"mode" => "metered", "resource_kinds" => ["vm", "storage"]}
        }
      )

    assert {:ok, %{status: "grace", grant_debits: [], balance_after: 0}} =
             RepoCharges.charge_meter_event(event())

    assert remaining(grant) == 100

    assert {:ok,
            %{
              status: "charged",
              balance_after: 90,
              grant_debits: [%{grant_id: ^grant, credits: 10}]
            }} =
             RepoCharges.charge_meter_event(event(resource_kind: "vm", source_key: "usage_2"))

    assert remaining(grant) == 90
  end

  test "debits grant lots in expiry order and records uncovered credits as grace" do
    insert_price("llm")
    later = issue_grant("later", 4, expires_at: ~U[2026-06-19 00:00:00Z])
    earlier = issue_grant("earlier", 6)

    assert {:ok,
            %{
              status: "charged",
              balance_after: 2,
              grant_debits: [
                %{grant_id: ^earlier, credits: 6},
                %{grant_id: ^later, credits: 2}
              ]
            }} = RepoCharges.charge_meter_event(event(quantity: 0.8))

    assert {:ok,
            %{
              status: "grace",
              charged_credits: 10,
              grace_credits: 8,
              balance_after: 0,
              grant_debits: [%{grant_id: ^later, credits: 2}]
            }} =
             RepoCharges.charge_meter_event(event(source_key: "usage_2"))

    assert remaining(earlier) == 0
    assert remaining(later) == 0
  end

  test "does not consume expired or revoked grants" do
    insert_price("llm")
    expired = issue_grant("expired", 100, expires_at: @now)
    revoked = issue_grant("revoked", 100)
    active = issue_grant("active", 25)

    assert {:ok, %{status: "revoked"}} =
             Credits.reduce_grant(%{
               repo: Repo,
               billing_account_id: @account,
               credit_grant_id: revoked,
               credits: 100,
               idempotency_key: "revoke",
               source_type: "manual_contract"
             })

    assert {:ok, %{charged_credits: 20, grant_debits: [%{grant_id: ^active, credits: 20}]}} =
             RepoCharges.charge_meter_event(event(quantity: 2))

    assert remaining(active) == 5
    assert remaining(expired) == 100

    assert [[0, "revoked"]] =
             rows("SELECT remaining_credits, status FROM credit_grants WHERE id = $1", [revoked])
  end

  test "unlimited metered charge records cost without consuming credits or grace" do
    insert_price("llm")

    grant =
      issue_grant("unlimited", 10,
        policy_snapshot: %{"usage_credits" => %{"mode" => "unlimited_metered"}}
      )

    assert {:ok,
            %{
              status: "unlimited_metered",
              entitlement_mode: :unlimited_metered,
              calculated_credits: 20,
              charged_credits: 0,
              grace_credits: 0,
              grant_debits: []
            }} =
             RepoCharges.charge_meter_event(event(quantity: 2))

    assert remaining(grant) == 10

    assert [["unlimited_metered", 20, 0, 0, []]] =
             rows(
               """
               SELECT status, calculated_credits, charged_credits, grace_credits, grant_debits
               FROM credit_ledger WHERE billing_account_id = $1
               """,
               [@account]
             )
  end

  test "carries fractional meter rounding remainders" do
    insert_price("llm")
    grant = issue_grant("fractional", 100)

    assert {:ok, %{charged_credits: 2}} = RepoCharges.charge_meter_event(event(quantity: 0.25))
    assert Decimal.equal?(remainder(), Decimal.new("0.5"))

    assert {:ok, %{charged_credits: 3}} =
             RepoCharges.charge_meter_event(event(source_key: "usage_2", quantity: 0.25))

    assert Decimal.equal?(remainder(), Decimal.new("0"))
    assert remaining(grant) == 95
  end

  test "waives missing pricing with zero credits and stays idempotent on retry" do
    assert {:ok, %{status: "waived_missing_pricing", charged_credits: 0, idempotent: false}} =
             RepoCharges.charge_meter_event(event())

    insert_price("llm")

    assert {:ok,
            %{id: id, status: "waived_missing_pricing", charged_credits: 0, idempotent: true}} =
             RepoCharges.charge_meter_event(event())

    assert [[^id, "waived_missing_pricing"]] =
             rows("SELECT id, status FROM pending_meter_charges WHERE billing_account_id = $1", [
               @account
             ])

    assert [] = rows("SELECT id FROM credit_ledger WHERE billing_account_id = $1", [@account])
  end

  test "live retry waives legacy non-grant pending and preserves expired sources" do
    insert_price("llm")
    insert_price("vm", "l4es")
    grant = issue_grant("legacy", 1_000)

    for {key, kind, provider, status, expected} <- [
          {"legacy_llm", "llm", "openai", "pending", "waived_missing_pricing"},
          {"legacy_l4es", "vm", "l4es", "pending", "waived_missing_pricing"},
          {"expired_llm", "llm", "openai", "expired_unpriced", "expired_unpriced"}
        ] do
      original = event(source_key: key, resource_kind: kind, provider: provider, quantity: 10)

      rows(
        """
        INSERT INTO pending_meter_charges
          (id, billing_account_id, source_key, resource_kind, provider, sku, meter_snapshot,
           status, metered_at, expires_at)
        VALUES ($1, $2, $1, $3, $4, $5, $6, $7, $8, $9)
        """,
        [
          key,
          @account,
          kind,
          provider,
          @sku,
          PricingBackfill.meter_snapshot(original),
          status,
          @now,
          BillingCore.Time.add_one_month(@now)
        ]
      )

      assert {:ok, %{id: ^key, status: ^expected, charged_credits: 0, idempotent: true}} =
               RepoCharges.charge_meter_event(original)

      assert [[^expected]] =
               rows(
                 "SELECT status FROM pending_meter_charges WHERE billing_account_id = $1 AND source_key = $2",
                 [@account, key]
               )
    end

    assert [] = rows("SELECT id FROM credit_ledger WHERE billing_account_id = $1", [@account])
    assert remaining(grant) == 1_000
  end

  defp event(attrs \\ []) do
    Map.merge(
      %{
        repo: Repo,
        billing_account_id: @account,
        source_key: "usage_1",
        resource_kind: "llm",
        provider: "openai",
        sku: @sku,
        component: :runtime,
        meter_unit: :token,
        quantity: 1,
        metered_at: @now,
        surface: "comma",
        product_owner_type: "workspace",
        product_owner_id: @account,
        typed_sink: false
      },
      Map.new(attrs)
    )
  end

  defp issue_grant(key, credits, attrs \\ []) do
    {:ok, %{id: id}} =
      Credits.issue_grant(
        Map.merge(
          %{
            repo: Repo,
            billing_account_id: @account,
            idempotency_key: key,
            source_type: "manual_contract",
            credits: credits,
            valid_from: @valid_from,
            expires_at: @expires_at
          },
          Map.new(attrs)
        )
      )

    id
  end

  defp insert_price(kind, provider \\ "openai") do
    rows(
      """
      INSERT INTO meter_pricing_catalog
        (id, resource_kind, provider, sku, component, meter_unit, usd_micros_per_unit,
         effective_at, version)
      VALUES ($1, $2, $3, $4, 'runtime', 'token', 10, $5, 'single-charge-test')
      """,
      ["#{@sku}-#{kind}", kind, provider, @sku, @valid_from]
    )
  end

  defp remaining(id) do
    [[remaining]] = rows("SELECT remaining_credits FROM credit_grants WHERE id = $1", [id])
    remaining
  end

  defp remainder do
    [[remainder]] =
      rows(
        """
        SELECT remainder_credits FROM meter_rounding_remainders
        WHERE billing_account_id = $1 AND resource_kind = 'llm' AND provider = 'openai' AND sku = $2
        """,
        [@account, @sku]
      )

    remainder
  end

  defp rows(sql, params), do: Ecto.Adapters.SQL.query!(Repo, sql, params).rows
end
