defmodule BillingCore.HostedModelsTest do
  use SystemsClock.Case, async: false

  import ExUnit.CaptureLog

  alias BillingCore.HostedModels

  @dsf HostedModels.default_dsf_4_1_policy()

  defmodule FailingSQL do
    def query!(_repo, _sql, _params, _opts), do: raise(DBConnection.ConnectionError, "down")
  end

  setup_all do
    unless SystemsRuntime.Proc.whereis(BillingCore.Repo), do: start_supervised!(BillingCore.Repo)

    Ecto.Migrator.run(BillingCore.Repo, :up, all: true)
    Ecto.Adapters.SQL.Sandbox.mode(BillingCore.Repo, :manual)
    :ok
  end

  setup do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(BillingCore.Repo)
    for code <- ~w(comma_personal comma_pro), do: seed_package!(code)
    :ok
  end

  test "the migration seeds the personal allowlist and unrestricted classes" do
    assert {:ok, %{policy: @dsf, revision: revision}} = HostedModels.get("package:comma_personal")
    assert is_integer(revision) and revision > 0

    for class <- ~w(team_workspace cft personal_free) do
      assert {:ok, %{policy: %{"mode" => "unrestricted"}}} = HostedModels.get("class:" <> class)
    end
  end

  test "writes compare and set on a revision that is never reused" do
    key = "account:ba_teams_org_cas"

    assert {:ok, %{revision: r1, policy: @dsf}} =
             HostedModels.put(key, @dsf, nil, command_id: "c1")

    assert {:error, :conflict} = HostedModels.put(key, @dsf, nil)

    assert {:ok, %{revision: r2, updated_by_command_id: "c2"}} =
             HostedModels.put(key, HostedModels.unrestricted(), r1, command_id: "c2")

    assert r2 > r1
    assert {:error, :conflict} = HostedModels.put(key, @dsf, r1)
    assert {:error, :conflict} = HostedModels.delete(key, r1)
    assert :ok = HostedModels.delete(key, r2)
    assert {:error, :not_found} = HostedModels.get(key)

    # Removed and created again: an old revision matches nothing.
    assert {:ok, %{revision: r3}} = HostedModels.put(key, @dsf, nil)
    assert r3 > r2

    for stale <- [r1, r2] do
      assert {:error, :conflict} = HostedModels.put(key, HostedModels.unrestricted(), stale)
      assert {:error, :conflict} = HostedModels.delete(key, stale)
    end

    assert {:ok, %{policy: @dsf, revision: ^r3}} = HostedModels.get(key)

    assert {:error, :invalid_key} = HostedModels.put("account:usr_1", @dsf, nil)
    assert {:error, :invalid_key} = HostedModels.delete("class:cft", r3)

    assert {:error, :invalid_hosted_model_policy} =
             HostedModels.put(
               key,
               %{"mode" => "allowlist", "models" => [], "families" => []},
               nil
             )

    assert {:error, :invalid_hosted_model_policy} =
             HostedModels.put(key, Map.delete(@dsf, "default_model"), nil)
  end

  test "an account resolves to its package, class, or organization override" do
    # Personal accounts.
    personal!("ba_personal_new")
    subscribe!("ba_personal_new", "comma_personal", "active")
    assert {:ok, %{key: "package:comma_personal", policy: @dsf}} = resolve("ba_personal_new")

    personal!("ba_personal_legacy")
    subscribe!("ba_personal_legacy", "comma_pro", "active")
    assert {:ok, %{policy: %{"mode" => "unrestricted"}}} = resolve("ba_personal_legacy")

    personal!("ba_personal_free")
    subscribe!("ba_personal_free", "comma_personal", "canceled")
    assert {:ok, %{key: "class:personal_free"}} = resolve("ba_personal_free")

    # Organizations: self-serve Team Workspace, CFT, and an override.
    org!("ba_teams_org_ss", "org_ss", true)
    assert {:ok, %{key: "class:team_workspace"}} = resolve("ba_teams_org_ss")

    org!("bridge-ba-legacy_cft", "org_cft", false)
    assert {:ok, %{key: "class:cft"}} = resolve("bridge-ba-legacy_cft")

    {:ok, _} = HostedModels.put("account:ba_teams_org_cft", @dsf, nil)

    assert {:ok, %{key: "account:ba_teams_org_cft", policy: @dsf}} =
             resolve("bridge-ba-legacy_cft")

    # A Team Workspace member account follows its organization.
    pool!("org_ss", "ba_teams_org_ss")
    member_cap!("ba_team_ws_member_1", "ba_team_pool_org_ss", "org_ss")
    assert {:ok, %{key: "class:team_workspace"}} = resolve("ba_team_ws_member_1")
    {:ok, _} = HostedModels.put("account:ba_teams_org_ss", @dsf, nil)
    assert {:ok, %{key: "account:ba_teams_org_ss"}} = resolve("ba_team_ws_member_1")

    # An organization that owns no account records the placeholder: not self-serve.
    pool!("org_placeholder", "ba_teams_org_placeholder")
    member_cap!("ba_team_ws_member_2", "ba_team_pool_org_placeholder", "org_placeholder")
    assert {:ok, %{key: "class:cft"}} = resolve("ba_team_ws_member_2")
  end

  test "a subscription without a payment channel is live only while a Cycle covers now" do
    now = SystemsClock.utc_now()
    past_start = DateTime.add(now, -60 * 86_400, :second)
    past_end = DateTime.add(now, -30 * 86_400, :second)
    current_end = DateTime.add(now, 30 * 86_400, :second)

    # An expired redeemed legacy term beside a paid Comma Personal subscription.
    personal!("ba_personal_redeemed_legacy")

    legacy =
      subscribe!("ba_personal_redeemed_legacy", "comma_pro", "active", "internal_subscription")

    cycle!(legacy, "ba_personal_redeemed_legacy", "comma_pro", past_start, past_end)
    subscribe!("ba_personal_redeemed_legacy", "comma_personal", "active")

    assert {:ok, %{key: "package:comma_personal"}} = resolve("ba_personal_redeemed_legacy")

    # An expired redeemed Comma Personal term.
    personal!("ba_personal_redeemed_expired")

    expired =
      subscribe!(
        "ba_personal_redeemed_expired",
        "comma_personal",
        "active",
        "internal_subscription"
      )

    cycle!(expired, "ba_personal_redeemed_expired", "comma_personal", past_start, past_end)
    assert {:ok, %{key: "class:personal_free"}} = resolve("ba_personal_redeemed_expired")

    # A current redeemed legacy term beside Comma Personal is a conflict.
    personal!("ba_personal_mixed")
    current = subscribe!("ba_personal_mixed", "comma_pro", "active", "internal_subscription")
    cycle!(current, "ba_personal_mixed", "comma_pro", past_start, current_end)
    subscribe!("ba_personal_mixed", "comma_personal", "active")

    capture_log(fn ->
      assert {:error, :hosted_model_policy_conflict} = resolve("ba_personal_mixed")
    end)
  end

  test "an undecidable policy fails closed" do
    capture_log(fn ->
      # A member account without a cap row has no organization.
      assert {:error, :hosted_model_owner_unresolved} = resolve("ba_team_ws_orphan")
      # A legacy organization account that names no organization.
      assert {:error, :hosted_model_owner_unresolved} = resolve("bridge-ba-unknown")

      # A member cap without its organization pool.
      member_cap_account!("ba_team_pool_org_nopool", "org_nopool")
      member_cap!("ba_team_ws_nopool", "ba_team_pool_org_nopool", "org_nopool")
      assert {:error, :hosted_model_owner_unresolved} = resolve("ba_team_ws_nopool")

      # A pool that records another organization's account.
      org!("ba_teams_org_other", "org_other", false)
      pool!("org_wrong", "ba_teams_org_other")
      member_cap!("ba_team_ws_wrong", "ba_team_pool_org_wrong", "org_wrong")
      assert {:error, :hosted_model_owner_unresolved} = resolve("ba_team_ws_wrong")
    end)

    # The new personal package without its row never becomes unrestricted.
    personal!("ba_personal_missing_row")
    subscribe!("ba_personal_missing_row", "comma_personal", "active")
    {:ok, %{revision: revision}} = HostedModels.get("package:comma_personal")
    delete_row!("package:comma_personal", revision)

    assert capture_log(fn ->
             assert {:error, :hosted_model_policy_missing} = resolve("ba_personal_missing_row")
           end) =~ "package:comma_personal"

    # A failed read.
    assert {:error, :hosted_model_policy_unavailable} =
             HostedModels.resolve("ba_personal_free", sql_runner: FailingSQL)
  end

  defp resolve(account_id), do: HostedModels.resolve(account_id)

  defp delete_row!(key, revision) do
    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      "DELETE FROM billing_hosted_model_policies WHERE key = $1 AND revision = $2",
      [key, revision]
    )
  end

  defp seed_package!(code) do
    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      """
      INSERT INTO billing_packages (code, surface, name, status, inserted_at, updated_at)
      VALUES ($1, 'comma', $1, 'active', now(), now())
      ON CONFLICT (code) DO NOTHING
      """,
      [code]
    )

    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      """
      INSERT INTO billing_package_versions (
        id, package_code, version, surface, kind, billing_period, grant_credits,
        grant_period, currency, amount_minor, usage_policy, effective_at, status,
        inserted_at
      ) VALUES (
        'pkgv_' || $1, $1, 'test-v1', 'comma', 'subscription', 'month', 0,
        'current_period', 'usd', 990, '{}'::jsonb, '2026-01-01 00:00:00Z'::timestamptz,
        'active', now()
      )
      ON CONFLICT (package_code, version) DO NOTHING
      """,
      [code]
    )
  end

  defp personal!(account_id) do
    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      """
      INSERT INTO billing_accounts (id, surface, product_owner_type, product_owner_id, status)
      VALUES ($1, 'comma', 'workspace', $1, 'active')
      """,
      [account_id]
    )
  end

  defp org!(account_id, org_id, self_serve?) do
    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      """
      INSERT INTO billing_accounts
        (id, surface, product_owner_type, product_owner_id, status, teams_self_serve)
      VALUES ($1, 'bridge', 'organization', $2, 'active', $3)
      """,
      [account_id, org_id, self_serve?]
    )
  end

  defp member_cap_account!(pool_account_id, org_id) do
    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      """
      INSERT INTO billing_accounts (id, surface, product_owner_type, product_owner_id, status)
      VALUES ($1, 'comma_team_pool', 'organization_team_pool', $2, 'active')
      """,
      [pool_account_id, org_id]
    )
  end

  defp pool!(org_id, org_account_id) do
    member_cap_account!("ba_team_pool_" <> org_id, org_id)

    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      """
      INSERT INTO team_workspace_pools (org_id, pool_billing_account_id, org_billing_account_id)
      VALUES ($1, 'ba_team_pool_' || $1, $2)
      """,
      [org_id, org_account_id]
    )
  end

  defp member_cap!(member_account_id, pool_account_id, org_id) do
    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      """
      INSERT INTO team_workspace_member_caps
        (member_billing_account_id, pool_billing_account_id, org_id, bft_user_id,
         comma_user_id, workspace_id, binding_id)
      VALUES ($1, $2, $3, 'bft_user_1', 'usr_1', 'ws_' || $1, 'binding_1')
      """,
      [member_account_id, pool_account_id, org_id]
    )
  end

  defp subscribe!(account_id, package_code, status, source_type \\ "stripe_subscription") do
    id = "sub_#{SystemsRuntime.Proc.unique_integer([:positive])}"

    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      """
      INSERT INTO billing_subscriptions (
        id, billing_account_id, surface, product_owner_type, product_owner_id,
        package_code, package_version, source_type, source_id, source_event_id,
        idempotency_key, status
      ) VALUES ($1, $2, 'comma', 'workspace', $2, $3, 'test-v1', $5, $1, $1, $1, $4)
      """,
      [id, account_id, package_code, status, source_type]
    )

    id
  end

  defp cycle!(subscription_id, account_id, package_code, starts, ends) do
    id = "cycle_#{SystemsRuntime.Proc.unique_integer([:positive])}"

    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      """
      INSERT INTO billing_subscription_cycles (
        id, subscription_id, billing_account_id, package_code, package_version,
        cycle_key, period_start, period_end, grant_idempotency_key, source_event_id, status
      ) VALUES ($1, $2, $3, $4, 'test-v1', $1, $5, $6, $1, $1, 'issued')
      """,
      [id, subscription_id, account_id, package_code, starts, ends]
    )
  end
end
