defmodule SalixWeb.VMAuthorizationTest do
  use SystemsClock.Case, async: false

  setup do
    ensure_billing_repo_started()
    billing_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(BillingCore.Repo, shared: true)

    start_supervised!(%{
      id: __MODULE__.ProjectionLog,
      start: {Agent, :start_link, [fn -> [] end, [name: __MODULE__.ProjectionLog]]}
    })

    on_exit(fn ->
      Ecto.Adapters.SQL.Sandbox.stop_owner(billing_owner)
    end)

    :ok
  end

  test "paid LLM calls with omitted or zero estimates reject an exhausted account" do
    account = unique_account_id("ba_llm")

    assert :ok =
             BillingCore.Accounts.ensure_account(%{
               billing_account_id: account,
               surface: "comma",
               product_owner_type: "workspace",
               product_owner_id: account
             })

    fact = %{
      billing_account_id: account,
      provider: "openai",
      model: "gpt-4.1",
      surface: "comma",
      product_owner_type: "workspace",
      product_owner_id: account,
      fee_control_typed_sink: __MODULE__.ProjectionSink
    }

    for paid <- [fact, Map.put(fact, :estimated_credits, 0)] do
      assert {:error, {:billing_unavailable, %{reason: "insufficient_credits"}}} =
               BillingCore.LLMMetering.before_llm_call(paid)
    end

    assert :ok =
             BillingCore.LLMMetering.before_llm_call(Map.put(fact, :credential_scope, "tenant"))
  end

  test "voice admission uses account availability and keeps unattributed calls" do
    account = unique_account_id("ba_voice")

    assert :ok =
             BillingCore.Accounts.ensure_account(%{
               billing_account_id: account,
               surface: "comma",
               product_owner_type: "workspace",
               product_owner_id: account
             })

    assert {:error, {:billing_unavailable, %{reason: "insufficient_credits"}}} =
             BillingCore.VoiceMetering.authorize(%{
               group_id: "group_voice",
               owner_snapshot: %{"billing_account_id" => account, "surface" => "comma"}
             })

    assert :ok = BillingCore.VoiceMetering.authorize(%{owner_snapshot: %{}})
  end

  test "voice, VM and storage admission use the price of one metering step" do
    repo = BillingCore.Repo
    account = unique_account_id("ba_step")
    owner = vm_billing_owner(account, account)
    now = SystemsClock.utc_now()

    assert :ok =
             BillingCore.Accounts.ensure_account(%{
               billing_account_id: account,
               surface: "bridge",
               product_owner_type: "organization",
               product_owner_id: account
             })

    assert {:ok, _} =
             BillingCore.Credits.issue_grant(%{
               repo: repo,
               billing_account_id: account,
               credits: 900,
               valid_from: DateTime.add(now, -60),
               source_type: "test",
               source_id: account,
               source_event_id: account,
               idempotency_key: account
             })

    for {kind, provider, sku, component, unit, rate} <- [
          {"voice", "openai", "voice-step", "model_seconds", "second", 16},
          {"vm", "step-vm", "step", "runtime", "second", 2},
          {"storage", "step-store", "step", "byte_second", "byte_second", 2}
        ] do
      repo.query!(
        """
        INSERT INTO meter_pricing_catalog
          (id, resource_kind, provider, sku, component, meter_unit, usd_micros_per_unit,
           credits_per_usd, effective_at, version)
        VALUES ($1, $2, $3, $4, $5, $6, $7::integer, 1000000, $8, 'step')
        """,
        ["step-" <> kind, kind, provider, sku, component, unit, rate, DateTime.add(now, -60)]
      )
    end

    voice = %{repo: repo, sku: "voice-step", owner_snapshot: owner}
    vm = %{provider: "step-vm", sku: "step", billing_owner: owner}
    storage = %{provider: "step-store", sku: "step", byte_seconds: 451, billing_context: owner}

    for result <- [
          BillingCore.VoiceMetering.authorize(voice),
          SalixWeb.VMAuthorization.BillingCore.authorize_vm(vm),
          SalixAgent.StorageAuthorization.BillingCore.authorize_write(storage)
        ] do
      assert {:error, {:billing_unavailable, %{reason: "insufficient_credits"}}} = result
    end

    assert :ok = BillingCore.VoiceMetering.authorize(%{voice | sku: "unpriced-step"})
    assert :ok = SalixWeb.VMAuthorization.BillingCore.authorize_vm(%{vm | sku: "unpriced-step"})

    assert :ok =
             SalixAgent.StorageAuthorization.BillingCore.authorize_write(%{
               storage
               | byte_seconds: 450
             })

    assert :ok =
             SalixAgent.StorageAuthorization.BillingCore.authorize_write(
               Map.delete(storage, :byte_seconds)
             )
  end

  test "denied VM authorization emits observable fee-control projection rows" do
    assert {:error, {:billing_unavailable, decision}} =
             SalixWeb.VMAuthorization.BillingCore.authorize_vm(%{
               typed_sink: __MODULE__.ProjectionSink,
               source_key: "vm-denied-1",
               action: :resume,
               balance_snapshot: 0,
               billing_owner: %{
                 "billing_account_id" => "ba_vm_denied",
                 "surface" => "bridge",
                 "product_owner_type" => "organization",
                 "product_owner_id" => "org_vm_denied",
                 "salix_tenant_id" => "tenant_vm",
                 "salix_group_id" => "group_vm"
               }
             })

    assert decision.allowed? == false

    assert [
             %{
               "resource_kind" => "fee_control",
               "target_resource_kind" => :vm,
               "allowed" => false,
               "surface" => "bridge",
               "billing_account_id" => "ba_vm_denied"
             }
           ] = Agent.get(__MODULE__.ProjectionLog, & &1)
  end

  test "unlimited VM authorization is allowed with zero credits" do
    account_id = unique_account_id("ba_vm_unlimited")
    issue_unlimited_grant(account_id)

    assert :ok =
             SalixWeb.VMAuthorization.BillingCore.authorize_vm(%{
               typed_sink: __MODULE__.ProjectionSink,
               source_key: "vm-unlimited-1",
               action: :resume,
               balance_snapshot: 0,
               billing_owner: %{
                 "billing_account_id" => account_id,
                 "surface" => "bridge",
                 "product_owner_type" => "organization",
                 "product_owner_id" => "org_vm_unlimited",
                 "salix_tenant_id" => "tenant_vm",
                 "salix_group_id" => "group_vm"
               }
             })

    assert [
             %{
               "resource_kind" => "fee_control",
               "target_resource_kind" => :vm,
               "allowed" => true,
               "reason" => "allowed_unlimited",
               "surface" => "bridge",
               "billing_account_id" => ^account_id,
               "entitlement_mode" => "unlimited_metered"
             }
           ] = Agent.get(__MODULE__.ProjectionLog, & &1)
  end

  test "revoked unlimited VM authorization is blocked with zero credits" do
    account_id = unique_account_id("ba_vm_revoked")
    issue_unlimited_grant(account_id)

    assert :ok =
             SalixWeb.VMAuthorization.BillingCore.authorize_vm(%{
               typed_sink: __MODULE__.ProjectionSink,
               source_key: "vm-revoked-warm-1",
               action: :resume,
               balance_snapshot: 0,
               billing_owner: vm_billing_owner(account_id, "org_vm_revoked")
             })

    Agent.update(__MODULE__.ProjectionLog, fn _ -> [] end)
    revoke_default_entitlement(account_id)

    assert {:error, {:billing_unavailable, decision}} =
             SalixWeb.VMAuthorization.BillingCore.authorize_vm(%{
               typed_sink: __MODULE__.ProjectionSink,
               source_key: "vm-revoked-1",
               action: :resume,
               balance_snapshot: 0,
               billing_owner: vm_billing_owner(account_id, "org_vm_revoked")
             })

    assert decision.reason == "insufficient_credits"
    assert decision.entitlement_mode == :metered
  end

  test "a keepalive's VM time must be metered: a legacy unlimited org's Swarm is refused, its Team Workspace and a cut-over org pay from the pool" do
    now = SystemsClock.utc_now() |> DateTime.truncate(:second)
    org_id = unique_account_id("org_vm_keep")
    org_ba = "ba_teams_" <> org_id
    pool_ba = "ba_team_pool_" <> org_id
    member_ba = "ba_team_ws_ws_" <> org_id
    issue_unlimited_grant(org_ba)
    {:ok, _} = BillingCore.TeamWorkspacePools.ensure_pool(org_id, org_ba, repo: BillingCore.Repo)
    window = insert_window!(org_id, pool_ba, DateTime.add(now, -3600), DateTime.add(now, 86_400))
    pool_grant!(pool_ba, DateTime.add(now, -3600), DateTime.add(now, 86_400), "keep1")
    member_cap!(org_id, pool_ba, member_ba, now)

    keepalive = fn account, metered? ->
      SalixWeb.VMAuthorization.BillingCore.authorize_vm(%{
        typed_sink: __MODULE__.ProjectionSink,
        source_key: "vm-keep-#{account}-#{metered?}",
        action: :start,
        billing_owner: vm_billing_owner(account, org_id),
        require_metered: metered?
      })
    end

    # The unlimited Swarm route runs, but keeps nothing running.
    assert :ok = keepalive.(org_ba, false)

    assert {:error, {:billing_unavailable, %{reason: "keepalive_requires_metered_billing"}}} =
             keepalive.(org_ba, true)

    assert :ok = keepalive.(member_ba, true)

    # Cut over to the pool: the Swarm pays from it too.
    revoke_default_entitlement(org_ba)
    assert :ok = keepalive.(org_ba, true)

    # The month turns: the pool's grant expired and the next is planned, not yet given.
    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      "UPDATE credit_grants SET expires_at = $2 WHERE billing_account_id = $1",
      [pool_ba, DateTime.add(now, -1)]
    )

    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      "UPDATE team_workspace_pool_windows SET period_end = $2 WHERE id = $1",
      [window, DateTime.add(now, -1)]
    )

    next = insert_window!(org_id, pool_ba, DateTime.add(now, -1), DateTime.add(now, 86_400))

    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      """
      INSERT INTO team_workspace_pool_allocations (
        id, org_id, pool_billing_account_id, window_id, provider, payment_key,
        target_seats, delta_credits, status, inserted_at, updated_at
      ) VALUES ($1, $2, $3, $4, 'manual', $1, 10, 1000, 'planned', now(), now())
      """,
      ["tpa_" <> org_id, org_id, pool_ba, next]
    )

    # Undecided: a running sandbox's check keeps it; a new keepalive is not granted.
    for account <- [org_ba, member_ba], metered? <- [false, true] do
      assert {:error, :pool_grant_pending} = keepalive.(account, metered?)
    end
  end

  defmodule ProjectionSink do
    # Fee-control checks reach the sink through the nonblocking enqueue path
    # (BillingCore.FeeControl); its rescue would hide a missing clause.
    def enqueue(rows, _opts) do
      _ = insert(rows)
      :ok
    end

    def insert(rows) do
      Agent.update(SalixWeb.VMAuthorizationTest.ProjectionLog, &(rows ++ &1))
      {:ok, length(rows)}
    end
  end

  defp issue_unlimited_grant(account_id) do
    ensure_billing_repo_started()

    :ok =
      BillingCore.Accounts.ensure_account(%{
        repo: BillingCore.Repo,
        billing_account_id: account_id,
        surface: "bridge",
        product_owner_type: "organization",
        product_owner_id: account_id
      })

    {:ok, _grant} =
      BillingCore.Credits.issue_grant(%{
        repo: BillingCore.Repo,
        billing_account_id: account_id,
        credits: 0,
        valid_from: ~U[2026-06-17 00:00:00Z],
        expires_at: future_expiry(),
        source_type: "default_entitlement",
        source_id: "bridge_platform_unlimited",
        source_event_id: "vm-test:#{account_id}",
        idempotency_key: "vm-test:#{account_id}:default",
        policy_snapshot: %{"usage_credits" => %{"mode" => "unlimited_metered"}}
      })

    :ok
  end

  defp insert_window!(org_id, pool_ba, p_start, p_end) do
    id = unique_account_id("tpw_keep")

    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      """
      INSERT INTO team_workspace_pool_windows (
        id, org_id, pool_billing_account_id, window_index, period_start, period_end, inserted_at
      ) VALUES ($1, $2, $3, 0, $4, $5, now())
      """,
      [id, org_id, pool_ba, p_start, p_end]
    )

    id
  end

  defp pool_grant!(pool_ba, valid_from, expires_at, key) do
    {:ok, _grant} =
      BillingCore.Credits.issue_grant(%{
        repo: BillingCore.Repo,
        billing_account_id: pool_ba,
        credits: 100_000,
        valid_from: valid_from,
        expires_at: expires_at,
        source_type: "team_workspace_pool",
        source_id: key <> pool_ba,
        source_event_id: key <> pool_ba,
        idempotency_key: "vm-test:" <> key <> pool_ba
      })
  end

  defp member_cap!(org_id, pool_ba, member_ba, at) do
    {:ok, _} =
      BillingCore.TeamWorkspacePools.upsert_member_cap(%{
        repo: BillingCore.Repo,
        member_billing_account_id: member_ba,
        pool_billing_account_id: pool_ba,
        org_id: org_id,
        bft_user_id: "bft_" <> org_id,
        comma_user_id: "usr_" <> org_id,
        workspace_id: "ws_" <> org_id,
        binding_id: "bind_" <> org_id,
        binding_version: 1,
        cap_credits: 100_000,
        actor_user_id: "admin_1",
        at: DateTime.add(at, -3600)
      })
  end

  defp vm_billing_owner(account_id, owner_id) do
    %{
      "billing_account_id" => account_id,
      "surface" => "bridge",
      "product_owner_type" => "organization",
      "product_owner_id" => owner_id,
      "salix_tenant_id" => "tenant_vm",
      "salix_group_id" => "group_vm"
    }
  end

  defp revoke_default_entitlement(account_id) do
    ensure_billing_repo_started()

    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      """
      UPDATE credit_grants
      SET status = 'revoked', updated_at = now()
      WHERE billing_account_id = $1 AND source_type = 'default_entitlement'
      """,
      [account_id]
    )

    :ok
  end

  defp ensure_billing_repo_started do
    unless SystemsRuntime.Proc.whereis(BillingCore.Repo) do
      start_supervised!(BillingCore.Repo)
    end
  end

  defp future_expiry do
    SystemsClock.utc_now()
    |> DateTime.add(30, :day)
    |> DateTime.truncate(:second)
  end

  defp unique_account_id(prefix),
    do: "#{prefix}_#{SystemsRuntime.Proc.unique_integer([:positive])}"
end
