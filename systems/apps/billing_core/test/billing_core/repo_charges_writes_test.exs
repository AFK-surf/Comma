defmodule BillingCore.RepoChargesWritesTest do
  use SystemsClock.Case, async: false

  alias BillingCore.{Accounts, Credits, Repo, RepoCharges, TeamWorkspacePools}
  alias Ecto.Adapters.SQL

  @deducting [:standard, :member, :organization]
  @recording [:member_record, :personal_unlimited]

  # Each runner fails after its write reached PostgreSQL.
  defmodule FailAfterRemainder do
    def query!(repo, query, params, opts \\ []) do
      result = SQL.query!(repo, query, params, opts)
      if query =~ "INSERT INTO meter_rounding_remainders", do: raise("remainder write failed")
      result
    end
  end

  defmodule FailAfterLedger do
    def query!(repo, query, params, opts \\ []) do
      result = SQL.query!(repo, query, params, opts)
      if query =~ "INSERT INTO credit_ledger", do: raise("ledger write failed")
      result
    end
  end

  # The Repo outlives each test, so `on_exit` can still delete committed rows.
  setup_all do
    unless SystemsRuntime.Proc.whereis(Repo), do: start_supervised!(Repo)
    :ok
  end

  setup do
    SQL.Sandbox.mode(Repo, :manual)
    :ok = SQL.Sandbox.checkout(Repo)
    SQL.Sandbox.mode(Repo, {:shared, self()})
    price!("llm", "input", "token")
    :ok
  end

  for route <- @deducting do
    test "#{route}: covered and short charges persist the split, attribution and remainder" do
      route = route!(unquote(route), 10)

      # 5 * 1.5 = 7.5: seven credits now, half a credit carried.
      assert {:ok, first} = charge(route, "covered", 5)
      assert %{status: "charged", calculated_credits: 7, charged_credits: 7} = first
      assert %{grace_credits: 0, balance_after: 3, idempotent: false} = first
      assert remainder(route) == [[Decimal.new("0.5")]]

      # 3 * 1.5 + 0.5 = 5, with three credits left.
      assert {:ok, short} = charge(route, "short", 3)
      assert %{status: "grace", calculated_credits: 4, charged_credits: 5} = short
      assert %{grace_credits: 2, balance_after: 0} = short
      assert [[carried]] = remainder(route)
      assert Decimal.equal?(carried, 0)

      assert grants(route) == [["grant_" <> route.payer, 0]]
      assert balance(route.payer) == 0

      for {charge, debit} <- [{first, 7}, {short, 3}] do
        row = ledger(route, charge.source_key)
        assert row.id == charge.id
        assert row.status == charge.status
        assert row.calculated_credits == charge.calculated_credits
        assert row.charged_credits == charge.charged_credits
        assert row.grace_credits == charge.grace_credits
        assert row.balance_after == charge.balance_after
        assert row.grant_debits == [%{"grant_id" => "grant_" <> route.payer, "credits" => debit}]
        assert row.charged_credits == debit + row.grace_credits
        assert row.snapshot["available_credits"] == charge.balance_after
        assert row.snapshot["entitlement_mode"] == "metered"
        assert row.attribution == route.attribution
        assert DateTime.compare(row.inserted_at, route.event.metered_at) == :eq
      end

      assert usage(route) == if(route.kind == :member, do: [[12, 10]], else: [])
    end

    test "#{route}: a replay returns the first ledger row and writes nothing" do
      route = route!(unquote(route), 10)
      assert {:ok, %{id: id, charged_credits: 7}} = charge(route, "same", 5)
      before = facts(route)

      assert {:ok, %{id: ^id, charged_credits: 7, idempotent: true}} = charge(route, "same", 50)
      assert facts(route) == before
    end

    test "#{route}: a failed write leaves no partial charge and the retry charges once" do
      route = route!(unquote(route), 10)
      before = facts(route)

      for runner <- [FailAfterRemainder, FailAfterLedger] do
        assert_raise RuntimeError, fn -> charge(route, "retry", 5, %{sql_runner: runner}) end
        assert facts(route) == before
      end

      assert {:ok, %{charged_credits: 7, balance_after: 3, idempotent: false}} =
               charge(route, "retry", 5)

      assert remainder(route) == [[Decimal.new("0.5")]]
    end

    test "#{route}: a charge spans the 512-grant page and only the shortfall is grace" do
      route = route!(unquote(route), 0)

      SQL.query!(
        Repo,
        """
        INSERT INTO credit_grants (
          id, billing_account_id, original_credits, remaining_credits, valid_from,
          source_type, source_id, idempotency_key, status, priority
        )
        SELECT 'page_' || n, $1, 1, 1, $2, 'test', 'page_' || n, 'page_' || n, 'active', 0
        FROM generate_series(1, 513) n
        """,
        [route.payer, route.start]
      )

      # 343 * 1.5 = 514.5.
      assert {:ok, %{charged_credits: 514, grace_credits: 1, status: "grace"}} =
               charge(route, "pages", 343)

      row = ledger(route, "pages")
      assert length(row.grant_debits) == 513
      assert Enum.sum(Enum.map(row.grant_debits, & &1["credits"])) + row.grace_credits == 514
      assert Enum.all?(grants(route), fn [_id, remaining] -> remaining == 0 end)
    end

    test "#{route}: concurrent deliveries of one source key charge once" do
      # Leave the sandbox so that each delivery has its own PostgreSQL connection.
      suffix = suffix(unquote(route))

      on_exit(fn ->
        try do
          SQL.Sandbox.mode(Repo, :auto)
          delete_committed!(suffix)
        after
          SQL.Sandbox.mode(Repo, :manual)
        end
      end)

      SQL.Sandbox.checkin(Repo)
      SQL.Sandbox.mode(Repo, :auto)
      price!("llm", "input", "token")
      route = route!(unquote(route), 10, suffix)

      results =
        1..4
        |> Enum.map(fn _ -> Task.async(fn -> charge(route, "race", 5) end) end)
        |> Enum.map(&Task.await(&1, :infinity))

      assert [%{charged_credits: 7}] = for({:ok, %{idempotent: false} = c} <- results, do: c)
      assert length(for({:ok, %{idempotent: true}} <- results, do: :replay)) == 3
      assert [[_id, 3]] = grants(route)
      assert remainder(route) == [[Decimal.new("0.5")]]
    end
  end

  for route <- @recording do
    test "#{route}: the ledger records the price and no credit moves" do
      route = route!(unquote(route), 10)

      SQL.query!(
        Repo,
        """
        INSERT INTO meter_rounding_remainders
          (billing_account_id, resource_kind, provider, sku, remainder_credits)
        VALUES ($1, 'llm', 'writes-test', 'writes-sku', 0.9)
        """,
        [route.event.billing_account_id]
      )

      before = Map.delete(facts(route), :ledger)

      assert_raise RuntimeError, fn ->
        charge(route, "record", 5, %{sql_runner: FailAfterLedger})
      end

      assert facts(route).ledger == []

      assert {:ok, %{status: "unlimited_metered", charged_credits: 0, idempotent: false} = charge} =
               charge(route, "record", 5)

      assert {:ok, %{idempotent: true}} = charge(route, "record", 5)

      row = ledger(route, "record")
      assert row.id == charge.id
      assert row.status == "unlimited_metered"
      assert row.calculated_credits == 7
      assert row.charged_credits == 0
      assert row.grace_credits == 0
      assert row.balance_after == 10
      assert row.grant_debits == []
      assert row.grant_debits_type == "array"

      assert row.snapshot == %{
               "available_credits" => 10,
               "entitlement_mode" => "unlimited_metered"
             }

      assert row.attribution == route.attribution

      after_charge = facts(route)
      assert [_one] = after_charge.ledger

      # The personal route projects its own unspent grants; the member route projects nothing.
      balances =
        if route.kind == :personal_unlimited, do: [[route.payer, 10]], else: before.balances

      assert Map.delete(after_charge, :ledger) == %{before | balances: balances}
    end
  end

  test "pending and waived usage inserts no ledger row and keeps the remainder" do
    for kind <- [:member, :organization] do
      route = route!(kind, 10)

      SQL.query!(
        Repo,
        """
        INSERT INTO team_workspace_pool_allocations (
          id, org_id, pool_billing_account_id, window_id, provider, payment_key,
          target_seats, delta_credits, status, inserted_at, updated_at
        ) VALUES ($1, $2, $3, $4, 'stripe', $1, 1, 100, 'planned', now(), now())
        """,
        ["planned_" <> route.org_id, route.org_id, route.payer, route.window_id]
      )

      before = facts(route)
      assert {:pending, %{status: "pending"}} = charge(route, "pending", 5)
      assert facts(route) == before
    end

    route = route!(:standard, 10)
    before = facts(route)

    assert {:ok, %{status: "waived_missing_pricing", charged_credits: 0}} =
             charge(route, "waived", 5, %{sku: "unpriced"})

    assert facts(route) == before
  end

  test "a component that has only :name is priced, or waived before its first price" do
    price!("voice", "model_seconds", "second")
    price!("voice", "model_seconds", "second", "l4es")
    route = route!(:standard, 10)

    usage = %{
      resource_kind: "voice",
      meter_components: [%{name: :model_seconds, meter_unit: :second, quantity: 4}]
    }

    assert {:ok, %{status: "charged", charged_credits: 6, pricing_components: [component]}} =
             charge(route, "named", 4, usage)

    assert to_string(component.component) == "model_seconds"
    assert %{charged_credits: 6, components: [stored]} = ledger(route, "named")
    assert stored["component"] == "model_seconds"

    # Only this provider is charged from its first price.
    early = Map.merge(usage, %{provider: "l4es", metered_at: ~U[2025-12-31 00:00:00Z]})

    assert {:ok, %{status: "waived_pre_pricing", charged_credits: 0}} =
             charge(route, "named-early", 4, early)
  end

  defp suffix(kind),
    do: "writes_#{kind}_#{SystemsRuntime.Proc.unique_integer([:positive])}"

  defp route!(kind, credits, suffix \\ nil) do
    suffix = suffix || suffix(kind)
    now = SystemsClock.utc_now() |> DateTime.truncate(:second)
    start = DateTime.add(now, -3600, :second)

    event = %{
      repo: Repo,
      resource_kind: "llm",
      provider: "writes-test",
      sku: "writes-sku",
      metered_at: now,
      typed_sink: false
    }

    route =
      if kind in [:standard, :personal_unlimited],
        do: personal_route!(suffix, event),
        else: pool_route!(kind, suffix, event, start)

    policy =
      if kind == :personal_unlimited,
        do: %{policy_snapshot: %{"usage_credits" => %{"mode" => "unlimited_metered"}}},
        else: %{}

    if credits > 0 do
      assert {:ok, _} =
               Credits.issue_grant(
                 Map.merge(policy, %{
                   repo: Repo,
                   id: "grant_" <> route.payer,
                   billing_account_id: route.payer,
                   credits: credits,
                   valid_from: start,
                   source_type: "test",
                   source_id: suffix,
                   idempotency_key: suffix
                 })
               )
    end

    Map.merge(route, %{kind: kind, start: start})
  end

  defp personal_route!(suffix, event) do
    account = "ba_" <> suffix

    event =
      Map.merge(event, %{
        billing_account_id: account,
        surface: "comma",
        product_owner_type: "workspace",
        product_owner_id: "ws_" <> suffix,
        group_id: "group_personal"
      })

    assert :ok = Accounts.ensure_account(event)
    %{event: event, payer: account, attribution: [nil, nil, nil]}
  end

  defp pool_route!(kind, suffix, event, start) do
    org_id = "org_" <> suffix
    org_account = "ba_teams_" <> org_id
    member_account = "ba_team_ws_ws_" <> suffix

    owner = %{
      billing_account_id: org_account,
      surface: "bridge",
      product_owner_type: "organization",
      product_owner_id: org_id
    }

    assert :ok = Accounts.ensure_account(Map.put(owner, :repo, Repo))
    assert {:ok, pool} = TeamWorkspacePools.ensure_pool(org_id, org_account, repo: Repo)
    window_id = "window_" <> suffix

    SQL.query!(
      Repo,
      """
      INSERT INTO team_workspace_pool_windows (
        id, org_id, pool_billing_account_id, window_index, period_start, period_end, inserted_at
      ) VALUES ($1, $2, $3, 0, $4, $5, now())
      """,
      [window_id, org_id, pool.pool_billing_account_id, start, DateTime.add(start, 30, :day)]
    )

    assert {:ok, _} =
             TeamWorkspacePools.upsert_member_cap(%{
               repo: Repo,
               member_billing_account_id: member_account,
               pool_billing_account_id: pool.pool_billing_account_id,
               org_id: org_id,
               bft_user_id: "member",
               comma_user_id: "usr_" <> suffix,
               workspace_id: "ws_" <> suffix,
               binding_id: "bind_" <> suffix,
               binding_version: 1,
               cap_credits: 1_000,
               actor_user_id: "admin",
               at: start
             })

    identity =
      case kind do
        :organization -> Map.put(owner, :bft_user_id, "member")
        :member -> %{billing_account_id: member_account}
        :member_record -> %{billing_account_id: member_account, settlement: "record"}
      end

    %{
      event: event |> Map.merge(identity) |> Map.put(:group_id, "group_pool"),
      payer: pool.pool_billing_account_id,
      org_id: org_id,
      window_id: window_id,
      attribution: [org_id, "group_pool", "member"]
    }
  end

  defp charge(route, source_key, quantity, overrides \\ %{}) do
    route.event
    |> Map.merge(%{
      source_key: source_key,
      meter_components: [%{component: :input, meter_unit: :token, quantity: quantity}]
    })
    |> Map.merge(overrides)
    |> RepoCharges.charge_meter_event()
  end

  defp price!(kind, component, unit, provider \\ "writes-test") do
    SQL.query!(
      Repo,
      """
      INSERT INTO meter_pricing_catalog
        (id, resource_kind, provider, sku, component, meter_unit,
         usd_micros_per_unit, effective_at, version)
      VALUES ($1, $2, $5, 'writes-sku', $3, $4, 1.5, '2026-01-01T00:00:00Z', 'test')
      """,
      ["price_#{provider}_#{kind}", kind, component, unit, provider]
    )
  end

  # Deletes the rows that a test committed outside the sandbox, by the exact
  # ids that `route!/3` derives from `suffix`.
  defp delete_committed!(suffix) do
    org_id = "org_" <> suffix

    accounts = [
      "ba_" <> suffix,
      "ba_teams_" <> org_id,
      "ba_team_pool_" <> org_id,
      "ba_team_ws_ws_" <> suffix
    ]

    {:ok, _} =
      Repo.transaction(fn ->
        SQL.query!(Repo, "SET LOCAL session_replication_role = 'replica'")
        SQL.query!(Repo, "DELETE FROM meter_pricing_catalog WHERE id = 'price_writes-test_llm'")

        for table <- ~w(team_workspace_member_usage_windows team_workspace_member_caps
                        team_workspace_binding_watermarks team_workspace_pool_windows
                        team_workspace_pools) do
          SQL.query!(Repo, "DELETE FROM #{table} WHERE org_id = $1", [org_id])
        end

        for table <- ~w(credit_ledger meter_rounding_remainders credit_grant_events
                        credit_grants credit_balances) do
          SQL.query!(Repo, "DELETE FROM #{table} WHERE billing_account_id = ANY($1)", [accounts])
        end

        SQL.query!(Repo, "DELETE FROM billing_accounts WHERE id = ANY($1)", [accounts])
      end)
  end

  defp ledger(route, source_key) do
    [
      [
        id,
        status,
        calculated,
        charged,
        grace,
        balance,
        type,
        debits,
        snapshot,
        components,
        at | attribution
      ]
    ] =
      SQL.query!(
        Repo,
        """
        SELECT id, status, calculated_credits, charged_credits, grace_credits, balance_after,
               jsonb_typeof(grant_debits), grant_debits, balance_after_snapshot, pricing_components, inserted_at,
               org_id, group_id, bft_user_id
        FROM credit_ledger WHERE billing_account_id = $1 AND source_key = $2
        """,
        [route.event.billing_account_id, source_key]
      ).rows

    %{
      id: id,
      status: status,
      calculated_credits: calculated,
      charged_credits: charged,
      grace_credits: grace,
      balance_after: balance,
      grant_debits_type: type,
      grant_debits: json(debits),
      snapshot: json(snapshot),
      components: json(components),
      inserted_at: at,
      attribution: attribution
    }
  end

  defp json(value) when is_binary(value), do: Jason.decode!(value)
  defp json(value), do: value

  defp facts(route) do
    account = route.event.billing_account_id

    %{
      ledger:
        rows("SELECT id FROM credit_ledger WHERE billing_account_id = $1 ORDER BY id", [account]),
      remainder: remainder(route),
      grants: grants(route),
      balances:
        rows(
          """
          SELECT billing_account_id, balance_credits FROM credit_balances
          WHERE billing_account_id = ANY($1) ORDER BY 1
          """,
          [[account, route.payer]]
        ),
      usage: usage(route)
    }
  end

  defp remainder(route) do
    rows(
      "SELECT remainder_credits FROM meter_rounding_remainders WHERE billing_account_id = $1",
      [route.event.billing_account_id]
    )
  end

  defp grants(route) do
    rows(
      """
      SELECT id, remaining_credits FROM credit_grants
      WHERE billing_account_id = $1 ORDER BY id
      """,
      [route.payer]
    )
  end

  defp balance(account) do
    [[balance]] =
      rows("SELECT balance_credits FROM credit_balances WHERE billing_account_id = $1", [account])

    balance
  end

  defp usage(route) do
    rows(
      """
      SELECT used_credits, pool_debited_credits FROM team_workspace_member_usage_windows
      WHERE member_billing_account_id = $1
      """,
      [route.event.billing_account_id]
    )
  end

  defp rows(query, params), do: SQL.query!(Repo, query, params).rows
end
