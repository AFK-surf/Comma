defmodule CommaWeb.AdminOrganizationsTest do
  @moduledoc """
  Comma Admin organization operations end to end: the HTTP routes, the real
  `:erpc` CFT port into BridgeForTeams, BillingCore, and BillingCommerce.
  Nothing in the chain is stubbed.
  """
  use SystemsClock.Case, async: false
  import Ecto.Query
  import Plug.Conn
  import Plug.Test

  alias BridgeForTeams.{Accounts, Memberships, Orgs}
  alias BridgeForTeams.Schema.OrgMemberCommaBinding
  alias BillingCommerce.PackageCatalog
  alias Comma.Admin.AuditEvent

  @opts CommaWeb.Router.init([])
  @ops_token "test-token"
  @admin_origin "http://127.0.0.1:4175"
  @now ~U[2027-01-15 10:00:00Z]

  setup do
    SystemsClock.manual(epoch: @now)
    comma_owner = CommaWeb.TestRepoSandbox.start_owner!(:transaction)
    unless SystemsRuntime.Proc.whereis(BillingCore.Repo), do: start_supervised!(BillingCore.Repo)
    billing_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(BillingCore.Repo, shared: true)
    bft_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(BridgeForTeams.Repo, shared: true)

    keys = [
      {:comma_core, :cft_bridge_mod},
      {:comma_core, :team_workspaces_enabled},
      {:comma_core, :team_workspaces_org_ids},
      {:comma_web, :api_token},
      {:comma_web, :admin_org_pool}
    ]

    previous = Enum.map(keys, fn {app, key} -> {app, key, SystemsRuntime.get_env(app, key)} end)

    on_exit(fn ->
      Ecto.Adapters.SQL.Sandbox.stop_owner(bft_owner)
      # The other CommaWeb suites use BridgeForTeams.Repo in the Sandbox's :auto mode.
      Ecto.Adapters.SQL.Sandbox.mode(BridgeForTeams.Repo, :auto)
      Ecto.Adapters.SQL.Sandbox.stop_owner(billing_owner)
      CommaWeb.TestRepoSandbox.stop_owner(comma_owner)

      for {app, key, value} <- previous do
        if is_nil(value),
          do: SystemsRuntime.delete_env(app, key),
          else: SystemsRuntime.put_env(app, key, value)
      end

      SystemsClock.reset()
    end)

    SystemsRuntime.put_env(:comma_core, :cft_bridge_mod, Comma.Ports.CftBridge.Erpc)
    SystemsRuntime.put_env(:comma_core, :team_workspaces_enabled, false)
    SystemsRuntime.put_env(:comma_core, :team_workspaces_org_ids, [])
    SystemsRuntime.put_env(:comma_web, :api_token, @ops_token)

    %{
      admin: session!("operator-#{n()}@comma.surf"),
      member: session!("member-#{n()}@example.com")
    }
  end

  test "list pages newest first, searches, counts, flag, billing; CFT unreachable fails closed",
       %{admin: admin, member: member} do
    {:ok, legacy} = Orgs.create_org(%{name: "Acme Legacy", slug: "acme-legacy-#{n()}"})

    {:ok, self_serve} =
      Orgs.create_org(%{name: "Beta Team", slug: "beta-#{n()}"}, billing_tier: :self_serve)

    {:ok, paid} =
      Orgs.create_org(%{name: "Gamma Paid", slug: "gamma-#{n()}"}, billing_tier: :paid_teams)

    for {org, offset} <- [{legacy, 1}, {self_serve, 2}, {paid, 3}] do
      BridgeForTeams.Repo.update_all(
        from(o in BridgeForTeams.Schema.Organization, where: o.id == ^org.id),
        set: [created_at: DateTime.add(@now, offset, :second)]
      )
    end

    member!(legacy, "owner", "active")
    member!(legacy, "member", "active")
    member!(legacy, "member", "pending_acceptance")
    member!(legacy, "member", "provisioning")
    member!(legacy, "member", nil)
    # A binding whose member left the org does not count.
    binding_without_member!(legacy)
    SystemsRuntime.put_env(:comma_core, :team_workspaces_org_ids, [self_serve.id])

    page1 = get!(admin, "/v1/comma/admin/organizations?limit=2")
    assert length(page1["data"]) == 2
    assert page1["has_more"] == true

    page2 =
      get!(admin, "/v1/comma/admin/organizations?limit=2&cursor=#{page1["next_cursor"]}")

    listed = Enum.map(page1["data"] ++ page2["data"], & &1["id"])
    assert Enum.take(listed, 3) == [paid.id, self_serve.id, legacy.id]
    assert Enum.uniq(listed) == listed

    # The cursor is bound to its search.
    assert %{"error" => "invalid_cursor"} =
             get!(
               admin,
               "/v1/comma/admin/organizations?q=acme&cursor=#{page1["next_cursor"]}",
               400
             )

    rows = Map.new(page1["data"] ++ page2["data"], &{&1["id"], &1})

    assert %{
             "slug" => _,
             "salix_tenant_id" => tenant_id,
             "billing_account_id" => "bridge-ba-" <> _,
             "counts" => %{"members" => 5, "active_bindings" => 2, "pending_bindings" => 2},
             "team_workspaces_visibility" => %{
               "enabled" => false,
               "source" => "hidden",
               "config_managed" => true
             },
             "billing" => %{
               "billing_unavailable" => false,
               "org_billing_account_id" => legacy_account,
               "managed" => false,
               "purchased_seats" => 0
             },
             "pool" => %{"exists" => false, "granted_credits" => 0}
           } = rows[legacy.id]

    assert legacy_account == legacy.billing_account_id
    assert tenant_id == legacy.salix_tenant_id

    assert %{"enabled" => true, "source" => "org_allowlisted"} =
             rows[self_serve.id]["team_workspaces_visibility"]

    assert rows[self_serve.id]["billing"]["mode"] == "self_serve"

    # A long multibyte search (318 bytes) still pages: the cursor carries a digest.
    prefix = String.duplicate("汉", 106)

    long =
      for suffix <- ["甲", "乙", "丙"] do
        {:ok, org} = Orgs.create_org(%{name: "Long #{suffix}", slug: "long-#{n()}"})

        BridgeForTeams.Repo.update_all(
          from(o in BridgeForTeams.Schema.Organization, where: o.id == ^org.id),
          set: [name: prefix <> suffix]
        )

        org.id
      end

    long_q = URI.encode_www_form(prefix)
    first = get!(admin, "/v1/comma/admin/organizations?q=#{long_q}&limit=2")
    assert byte_size(prefix) == 318 and first["has_more"]

    rest =
      get!(
        admin,
        "/v1/comma/admin/organizations?q=#{long_q}&limit=2&cursor=#{first["next_cursor"]}"
      )

    assert Enum.sort(Enum.map(first["data"] ++ rest["data"], & &1["id"])) == Enum.sort(long)

    for {q, expected} <- [
          {String.upcase("acme legacy"), legacy.id},
          {String.slice(paid.slug, 0, 7), paid.id},
          {legacy.billing_account_id, legacy.id},
          {self_serve.salix_tenant_id, self_serve.id},
          {paid.id, paid.id}
        ] do
      assert [%{"id" => ^expected}] =
               get!(admin, "/v1/comma/admin/organizations?q=#{URI.encode_www_form(q)}")["data"]
               |> Enum.filter(&(&1["id"] in [legacy.id, self_serve.id, paid.id]))
    end

    assert %{"organizations" => [%{"id" => id}], "organizations_unavailable" => false} =
             get!(admin, "/v1/comma/admin/lookup?q=#{legacy.slug}")

    assert id == legacy.id

    SystemsRuntime.put_env(:comma_core, :team_workspaces_enabled, true)

    assert %{"source" => "global", "enabled" => true} =
             get!(admin, "/v1/comma/admin/organizations?q=#{legacy.slug}")["data"]
             |> hd()
             |> Map.fetch!("team_workspaces_visibility")

    # Reads accept the deployment bearer like the other Admin reads; a member cannot read.
    assert %{"data" => [_ | _]} = ops_get("/v1/comma/admin/organizations", 200)
    get!(member, "/v1/comma/admin/organizations", 403)

    SystemsRuntime.delete_env(:comma_core, :cft_bridge_mod)

    assert %{"error" => "bft_subsystem_unavailable"} =
             get!(admin, "/v1/comma/admin/organizations", 503)

    assert %{"error" => "bft_subsystem_unavailable"} =
             get!(admin, "/v1/comma/admin/organizations/#{legacy.id}", 503)

    assert %{"organizations" => [], "organizations_unavailable" => true} =
             get!(admin, "/v1/comma/admin/lookup?q=#{legacy.slug}")
  end

  test "a human admin grants monthly pool credits, replays, voids future months, and audits",
       %{admin: admin, member: member} do
    {:ok, org} = Orgs.create_org(%{name: "Legacy Pool", slug: "legacy-pool-#{n()}"})
    "bridge-ba-" <> _ = org.billing_account_id
    path = "/v1/comma/admin/organizations/#{org.id}/pool-grants"
    key = "grant-#{SystemsRuntime.Proc.uuid()}"

    body = %{
      "seats" => 2,
      "start_month" => "2027-01",
      "months" => 12,
      "reason" => "Pilot pool for the operator demo",
      "idempotency_key" => key,
      "confirmation" => "grant-org-monthly-pool:#{org.slug}:2027-01:12:2"
    }

    # Only a signed-in human admin writes.
    assert %{"error" => "forbidden"} = ops_post(path, body, 403)
    assert %{"error" => "forbidden"} = post!(member, path, body, 403)

    # The request names only the business intent.
    for spoof <- [%{"credits" => 1}, %{"org_billing_account_id" => "ba_teams_spoof"}] do
      assert %{"error" => "invalid_org_pool_grant"} =
               post!(admin, path, Map.merge(body, spoof), 400)
    end

    assert %{"error" => "invalid_admin_confirmation"} =
             post!(admin, path, Map.put(body, "confirmation", "grant-org-monthly-pool:x"), 400)

    granted = post!(admin, path, body, 201)
    command_id = granted["command_id"]
    credits = 2 * BillingCore.TeamWorkspacePools.default_credits_per_seat()

    assert %{
             "org_id" => org_id,
             "org_billing_account_id" => org_account,
             "credits_per_month" => ^credits,
             "idempotent" => false,
             "manual_ref_prefix" => prefix,
             "allocations" => [first | later]
           } = granted

    assert org_id == org.id
    assert org_account == org.billing_account_id
    assert prefix == "comma_admin:" <> command_id
    assert %{"month" => "2027-01", "status" => "active", "grant_id" => "" <> _} = first
    assert length(later) == 11
    assert Enum.all?(later, &(&1["status"] == "planned" and is_nil(&1["grant_id"])))

    # The same key replays the receipt; other parameters under it conflict.
    assert %{"command_id" => ^command_id, "idempotent" => true} = post!(admin, path, body, 201)

    assert %{"error" => "admin_idempotency_key_conflict"} =
             post!(
               admin,
               path,
               Map.merge(body, %{
                 "seats" => 3,
                 "confirmation" => "grant-org-monthly-pool:#{org.slug}:2027-01:12:3"
               }),
               409
             )

    fresh = fn overrides ->
      merged =
        Map.merge(body, Map.put(overrides, "idempotency_key", "k-#{SystemsRuntime.Proc.uuid()}"))

      Map.put(
        merged,
        "confirmation",
        "grant-org-monthly-pool:#{org.slug}:#{merged["start_month"]}:#{merged["months"]}:#{merged["seats"]}"
      )
    end

    assert %{"error" => "month_already_funded"} =
             post!(admin, path, fresh.(%{"start_month" => "2027-06", "months" => 1}), 409)

    assert %{"error" => "start_month_in_past"} =
             post!(admin, path, fresh.(%{"start_month" => "2026-12", "months" => 1}), 422)

    assert %{"error" => "start_month_too_far"} =
             post!(admin, path, fresh.(%{"start_month" => "2029-02", "months" => 1}), 422)

    assert %{"error" => "invalid_seats"} = post!(admin, path, fresh.(%{"seats" => 0}), 422)

    # The detail shows the pool on the org's own legacy account, the months,
    # and the grant batch with its audit.
    detail = get!(admin, "/v1/comma/admin/organizations/#{org.id}")

    assert %{
             "organization" => %{"id" => ^org_id, "cft_console_url" => _},
             "counts" => %{"swarms" => 0},
             "billing" => %{
               "billing_unavailable" => false,
               "org_billing_account_id" => ^org_account
             },
             "pool" => %{
               "exists" => true,
               "org_billing_account_id" => ^org_account,
               "granted_credits" => ^credits,
               "remaining_credits" => ^credits,
               "credits_per_seat" => _,
               "default_member_cap_credits" => _
             },
             "monthly_pool_grant_eligibility" => %{"allowed" => true, "blocked_reason" => nil},
             "pool_windows" => windows,
             "pool_grant_batches" => [batch]
           } = detail

    assert length(windows) == 12

    assert %{
             "command_id" => ^command_id,
             "months_count" => 12,
             "first_month" => "2027-01",
             "last_month" => "2027-12",
             "voidable_months_count" => 11,
             "audit" => %{"reason" => "Pilot pool for the operator demo", "actor_email" => email}
           } = batch

    assert email == admin.email

    assert %{"data" => events} =
             get!(
               admin,
               "/v1/comma/admin/audit-events?target_type=organization&target_id=#{org.id}"
             )

    assert Enum.any?(
             events,
             &(&1["id"] == command_id and &1["action"] == "grant_org_monthly_pool" and
                 &1["outcome"] == "succeeded")
           )

    # Void the future months: the issued month stays.
    void_path = "#{path}/#{command_id}/void"

    void_body = %{
      "reason" => "Pilot ended early",
      "idempotency_key" => "void-#{SystemsRuntime.Proc.uuid()}",
      "confirmation" => "void-org-monthly-pool:#{org.slug}:#{command_id}"
    }

    assert %{"error" => "forbidden"} = ops_post(void_path, void_body, 403)

    assert %{"error" => "not_found"} =
             post!(admin, "#{path}/#{SystemsRuntime.Proc.uuid()}/void", void_body, 404)

    voided = post!(admin, void_path, void_body, 200)
    assert %{"grant_command_id" => ^command_id, "newly_voided" => 11} = voided
    assert length(voided["voided"]) == 11

    assert [%{"month" => "2027-01", "status" => "active", "grant_id" => "" <> _}] =
             voided["preserved_active"]

    assert %{"newly_voided" => 0, "voided" => again} = post!(admin, void_path, void_body, 200)
    assert length(again) == 11

    # A planned manual month that Comma Admin did not grant is never voidable here.
    assert {:ok, _} =
             BillingCommerce.TeamWorkspacePool.grant_monthly_manual_pool(%{
               org_id: org.id,
               seats: 1,
               start_month: "2027-03",
               months: 1,
               manual_ref_prefix: "support:contract-7"
             })

    march =
      get!(admin, "/v1/comma/admin/organizations/#{org.id}")["pool_windows"]
      |> Enum.find(&String.starts_with?(&1["period_start"], "2027-03"))

    assert %{"command_id" => nil, "status" => "planned", "voidable" => false} =
             Enum.find(march["allocations"], &(&1["payment_key"] == "support:contract-7:2027-03"))

    assert [%{"voidable_months_count" => 0, "status_counts" => %{"revoked" => 11, "active" => 1}}] =
             get!(admin, "/v1/comma/admin/organizations/#{org.id}")["pool_grant_batches"]

    assert Comma.Repo.exists?(
             from(event in AuditEvent,
               where:
                 event.action == "void_org_monthly_pool" and event.target_type == "organization" and
                   event.target_id == ^org.id and event.outcome == "succeeded"
             )
           )
  end

  test "paid Teams coverage blocks a monthly grant; an unknown org is 404", %{admin: admin} do
    {:ok, org} =
      Orgs.create_org(%{name: "Paid Org", slug: "paid-org-#{n()}"}, billing_tier: :paid_teams)

    seed_stripe_subscription!(org)

    assert %{
             "monthly_pool_grant_eligibility" => %{
               "allowed" => false,
               "blocked_reason" => "org_has_paid_coverage"
             },
             "billing" => %{
               "coverage" => %{"managed" => true, "has_active_stripe_subscription" => true}
             }
           } = get!(admin, "/v1/comma/admin/organizations/#{org.id}")

    body = %{
      "seats" => 1,
      "start_month" => "2027-02",
      "months" => 1,
      "reason" => "Should be refused",
      "idempotency_key" => "paid-#{SystemsRuntime.Proc.uuid()}",
      "confirmation" => "grant-org-monthly-pool:#{org.slug}:2027-02:1:1"
    }

    assert %{"error" => "org_has_paid_coverage"} =
             post!(admin, "/v1/comma/admin/organizations/#{org.id}/pool-grants", body, 409)

    # CFT records an account the org does not own in billing: no grant.
    BridgeForTeams.Repo.update_all(
      from(o in BridgeForTeams.Schema.Organization, where: o.id == ^org.id),
      set: [billing_account_id: "bridge-ba-foreign-#{n()}"]
    )

    assert %{
             "billing" => %{
               "org_billing_account_id" => nil,
               "account_error" => "org_billing_account_mismatch"
             },
             "monthly_pool_grant_eligibility" => %{
               "allowed" => false,
               "blocked_reason" => "org_billing_account_mismatch"
             }
           } = get!(admin, "/v1/comma/admin/organizations/#{org.id}")

    missing = SystemsRuntime.Proc.uuid()
    get!(admin, "/v1/comma/admin/organizations/#{missing}", 404)

    assert %{"error" => "not_found"} =
             post!(admin, "/v1/comma/admin/organizations/#{missing}/pool-grants", body, 404)
  end

  test "self-serve paid seat increments are reflected in the list and detail after a refund",
       %{admin: admin} do
    assert {:ok, org} =
             Orgs.create_org(%{name: "Paid self-serve", slug: "paid-self-serve-#{n()}"},
               billing_tier: :self_serve
             )

    assert {:ok, _} =
             BillingCommerce.sync_local_pricing_catalog(
               BridgeForTeams.TeamWorkspaceSeats.catalog()
             )

    {package_code, version, _} = BillingCore.TeamsAccess.self_serve_seat_product()
    starts = ~U[2027-01-01 00:00:00Z]
    ends = ~U[2027-02-01 00:00:00Z]

    {:ok, package} =
      PackageCatalog.get_package_version(%{package_code: package_code, version: version})

    assert {:ok, %{subscription: subscription, cycles: [cycle]}} =
             BillingCommerce.Subscriptions.create_subscription(%{
               surface: "bridge",
               billing_account_id: org.billing_account_id,
               product_owner_type: "organization",
               product_owner_id: org.id,
               package_code: package_code,
               package_version: version,
               source_type: "stripe_subscription",
               source_id: "sub_self_serve",
               source_event_id: "evt_self_serve_subscription",
               idempotency_key: "self-serve-coverage",
               periods: [
                 %{cycle_key: "self-serve-coverage", valid_from: starts, expires_at: ends}
               ]
             })

    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      "UPDATE billing_subscription_cycles SET source_metadata = $2 WHERE id = $1",
      [cycle.id, %{"team_seat_invoice_quantities" => %{"in_base" => 1, "in_increase" => 2}}]
    )

    for {invoice, payment, seats, effective} <- [
          {"in_base", "pi_admin_base", 1, starts},
          {"in_increase", "pi_admin_increase", 3, @now}
        ] do
      assert {:ok, _} =
               BillingCommerce.PaidCycles.record_invoice(
                 subscription,
                 package,
                 invoice,
                 %{
                   provider: "stripe",
                   payment_intent_id: payment,
                   valid_from: effective,
                   expires_at: ends,
                   fully_refunded: false,
                   disputes: %{},
                   teams_seats: seats
                 },
                 @now
               )
    end

    assert {:ok, _} =
             BillingCommerce.PaymentRights.apply("pi_admin_base", "evt_admin_base_refund", fn ->
               {:ok, %{type: :refund, full: true, amount: 8_000}}
             end)

    assert %{"data" => [%{"billing" => %{"purchased_seats" => 2}}]} =
             get!(admin, "/v1/comma/admin/organizations?q=#{org.id}")

    assert %{
             "billing" => %{"coverage" => %{"purchased_seats" => 2}},
             "monthly_pool_grant_eligibility" => %{
               "allowed" => false,
               "blocked_reason" => "org_has_paid_coverage"
             }
           } = get!(admin, "/v1/comma/admin/organizations/#{org.id}")
  end

  test "grant batches count every month, past the listed windows", %{admin: admin} do
    {:ok, org} = Orgs.create_org(%{name: "Long Pool", slug: "long-pool-#{n()}"})

    ids =
      for start <- ["2027-01", "2029-01"] do
        post!(
          admin,
          "/v1/comma/admin/organizations/#{org.id}/pool-grants",
          %{
            "seats" => 1,
            "start_month" => start,
            "months" => 24,
            "reason" => "Two-year contract",
            "idempotency_key" => "long-#{SystemsRuntime.Proc.uuid()}",
            "confirmation" => "grant-org-monthly-pool:#{org.slug}:#{start}:24:1"
          },
          201
        )["command_id"]
      end

    detail = get!(admin, "/v1/comma/admin/organizations/#{org.id}")
    assert length(detail["pool_windows"]) == 36

    batches = Map.new(detail["pool_grant_batches"], &{&1["command_id"], &1})
    assert map_size(batches) == 2

    assert %{
             "months_count" => 24,
             "first_month" => "2027-01",
             "last_month" => "2028-12",
             "voidable_months_count" => 23
           } = batches[Enum.at(ids, 0)]

    assert %{
             "months_count" => 24,
             "first_month" => "2029-01",
             "last_month" => "2030-12",
             "voidable_months_count" => 24,
             "status_counts" => %{"planned" => 24}
           } = batches[Enum.at(ids, 1)]
  end

  test "a legacy account billing does not know yet reads as CFT records it; CFT down is 503",
       %{admin: admin} do
    account = "bridge-ba-unmaterialized-#{n()}"

    org =
      %BridgeForTeams.Schema.Organization{}
      |> BridgeForTeams.Schema.Organization.changeset(%{
        name: "Unmaterialized",
        slug: "unmat-#{n()}",
        billing_account_id: account,
        salix_tenant_id: "ten_unmat_#{n()}"
      })
      |> BridgeForTeams.Repo.insert!()

    assert [%{"billing" => %{"org_billing_account_id" => ^account, "account_error" => nil}}] =
             get!(admin, "/v1/comma/admin/organizations?q=#{org.slug}")["data"]

    assert %{
             "billing" => %{"org_billing_account_id" => ^account},
             "pool" => %{
               "exists" => false,
               "org_billing_account_id" => ^account,
               "window_used_credits" => nil
             },
             "monthly_pool_grant_eligibility" => %{"allowed" => true}
           } = get!(admin, "/v1/comma/admin/organizations/#{org.id}")

    body = %{
      "seats" => 1,
      "start_month" => "2027-01",
      "months" => 1,
      "reason" => "First grant creates the account",
      "idempotency_key" => "unmat-#{SystemsRuntime.Proc.uuid()}",
      "confirmation" => "grant-org-monthly-pool:#{org.slug}:2027-01:1:1"
    }

    path = "/v1/comma/admin/organizations/#{org.id}/pool-grants"
    assert %{"org_billing_account_id" => ^account} = post!(admin, path, body, 201)

    assert %{"pool" => %{"org_billing_account_id" => ^account}} =
             get!(admin, "/v1/comma/admin/organizations/#{org.id}")

    SystemsRuntime.delete_env(:comma_core, :cft_bridge_mod)

    assert %{"error" => "bft_subsystem_unavailable"} =
             post!(
               admin,
               path,
               Map.put(body, "idempotency_key", "down-#{SystemsRuntime.Proc.uuid()}"),
               503
             )
  end

  test "a grant whose billing commit lost its answer stays started and the same key finishes it",
       %{admin: admin} do
    {:ok, org} = Orgs.create_org(%{name: "Lost Ack", slug: "lost-ack-#{n()}"})
    path = "/v1/comma/admin/organizations/#{org.id}/pool-grants"
    key = "lost-#{SystemsRuntime.Proc.uuid()}"

    body = %{
      "seats" => 1,
      "start_month" => "2027-01",
      "months" => 3,
      "reason" => "Grant across a dropped connection",
      "idempotency_key" => key,
      "confirmation" => "grant-org-monthly-pool:#{org.slug}:2027-01:3:1"
    }

    SystemsRuntime.put_env(:comma_web, :admin_org_pool, __MODULE__.LostAckPool)
    assert %{"error" => "billing_unavailable"} = post!(admin, path, body, 503)

    event =
      Comma.Repo.one!(
        from(e in AuditEvent, where: e.idempotency_key == ^key and e.target_id == ^org.id)
      )

    assert event.outcome == "started"

    SystemsRuntime.delete_env(:comma_web, :admin_org_pool)
    assert %{"error" => "admin_command_in_progress"} = post!(admin, path, body, 409)

    SystemsClock.advance(121_000)

    command_id = event.id

    assert %{"command_id" => ^command_id, "idempotent" => true, "allocations" => [_, _, _]} =
             post!(admin, path, body, 201)

    assert Comma.Repo.get!(AuditEvent, command_id).outcome == "succeeded"

    assert %{"newly_voided" => 2} =
             post!(
               admin,
               "#{path}/#{command_id}/void",
               %{
                 "reason" => "Void after recovery",
                 "idempotency_key" => "void-#{SystemsRuntime.Proc.uuid()}",
                 "confirmation" => "void-org-monthly-pool:#{org.slug}:#{command_id}"
               },
               200
             )
  end

  test "a pool on another account blocks reads and writes alike; only succeeded Admin grants void",
       %{admin: admin} do
    {:ok, org} = Orgs.create_org(%{name: "Moved Pool", slug: "moved-pool-#{n()}"})

    {:ok, _pool} =
      BillingCore.TeamWorkspacePools.ensure_pool(org.id, org.billing_account_id)

    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      "UPDATE team_workspace_pools SET org_billing_account_id = $2 WHERE org_id = $1",
      [org.id, "bridge-ba-elsewhere-#{n()}"]
    )

    assert %{
             "billing" => %{"account_error" => "org_billing_account_mismatch"},
             "monthly_pool_grant_eligibility" => %{
               "allowed" => false,
               "blocked_reason" => "org_billing_account_mismatch"
             }
           } = get!(admin, "/v1/comma/admin/organizations/#{org.id}")

    assert %{"error" => "org_billing_account_mismatch"} =
             post!(
               admin,
               "/v1/comma/admin/organizations/#{org.id}/pool-grants",
               %{
                 "seats" => 1,
                 "start_month" => "2027-02",
                 "months" => 1,
                 "reason" => "Refused on a moved pool",
                 "idempotency_key" => "moved-#{SystemsRuntime.Proc.uuid()}",
                 "confirmation" => "grant-org-monthly-pool:#{org.slug}:2027-02:1:1"
               },
               409
             )

    # An Admin-looking key with no succeeded Admin grant behind it.
    {:ok, plain} = Orgs.create_org(%{name: "Plain", slug: "plain-#{n()}"})
    forged = SystemsRuntime.Proc.uuid()

    assert {:ok, _} =
             BillingCommerce.TeamWorkspacePool.grant_monthly_manual_pool(%{
               org_id: plain.id,
               seats: 1,
               start_month: "2027-02",
               months: 2,
               manual_ref_prefix: "comma_admin:" <> forged
             })

    detail = get!(admin, "/v1/comma/admin/organizations/#{plain.id}")

    assert [%{"command_id" => ^forged, "voidable_months_count" => 0, "audit" => nil}] =
             detail["pool_grant_batches"]

    assert detail["pool_windows"]
           |> Enum.flat_map(& &1["allocations"])
           |> Enum.all?(&(&1["voidable"] == false))

    assert %{"error" => "not_found"} =
             post!(
               admin,
               "/v1/comma/admin/organizations/#{plain.id}/pool-grants/#{forged}/void",
               %{
                 "reason" => "No such Admin grant",
                 "idempotency_key" => "forged-#{SystemsRuntime.Proc.uuid()}",
                 "confirmation" => "void-org-monthly-pool:#{plain.slug}:#{forged}"
               },
               404
             )
  end

  test "reads and writes share one account decision: no foreign account, no pool off placeholder",
       %{admin: admin} do
    # Another org's paid account that CFT wrongly records for X.
    foreign = "bridge-ba-foreign-#{n()}"

    assert :ok =
             BillingCore.Accounts.ensure_account(%{
               billing_account_id: foreign,
               surface: "bridge",
               product_owner_type: "organization",
               product_owner_id: SystemsRuntime.Proc.uuid()
             })

    seed_stripe_subscription!(%{id: SystemsRuntime.Proc.uuid(), billing_account_id: foreign})

    x =
      %BridgeForTeams.Schema.Organization{}
      |> BridgeForTeams.Schema.Organization.changeset(%{
        name: "Foreign Account",
        slug: "foreign-#{n()}",
        billing_account_id: foreign,
        salix_tenant_id: "ten_foreign_#{n()}"
      })
      |> BridgeForTeams.Repo.insert!()

    # Y's only account is B, CFT names the placeholder, the pool is on A.
    {:ok, y} = Orgs.create_org(%{name: "Pool Elsewhere", slug: "pool-elsewhere-#{n()}"})
    {:ok, _pool} = BillingCore.TeamWorkspacePools.ensure_pool(y.id, y.billing_account_id)
    placeholder = BillingCore.TeamWorkspacePools.org_billing_account_id(y.id)

    BridgeForTeams.Repo.update_all(
      from(o in BridgeForTeams.Schema.Organization, where: o.id == ^y.id),
      set: [billing_account_id: placeholder]
    )

    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      "UPDATE team_workspace_pools SET org_billing_account_id = $2 WHERE org_id = $1",
      [y.id, "bridge-ba-elsewhere-#{n()}"]
    )

    # Z names its placeholder, owns nothing, and billing gives that id to
    # another org (with a paid subscription).
    z_id = SystemsRuntime.Proc.uuid()
    taken = BillingCore.TeamWorkspacePools.org_billing_account_id(z_id)

    assert :ok =
             BillingCore.Accounts.ensure_account(%{
               billing_account_id: taken,
               surface: "bridge",
               product_owner_type: "organization",
               product_owner_id: SystemsRuntime.Proc.uuid()
             })

    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      """
      INSERT INTO billing_subscriptions (
        id, billing_account_id, surface, product_owner_type, product_owner_id,
        package_code, package_version, source_type, source_id, source_event_id,
        idempotency_key, source_metadata, status, inserted_at, updated_at
      ) VALUES ($1, $2, 'bridge', 'organization', $3, 'teams_seat_qtr', 'v1',
                'stripe_subscription', $4, $5, $6, '{}'::jsonb, 'active', now(), now())
      """,
      ["sub_#{n()}", taken, SystemsRuntime.Proc.uuid(), "src_#{n()}", "evt_#{n()}", "idem_#{n()}"]
    )

    z =
      %BridgeForTeams.Schema.Organization{}
      |> BridgeForTeams.Schema.Organization.changeset(%{
        name: "Taken Placeholder",
        slug: "taken-#{n()}",
        billing_account_id: taken,
        salix_tenant_id: "ten_taken_#{n()}"
      })
      |> Ecto.Changeset.put_change(:id, z_id)
      |> BridgeForTeams.Repo.insert!()

    for org <- [x, y, z] do
      assert [
               %{
                 "billing" => %{
                   "org_billing_account_id" => nil,
                   "account_error" => "org_billing_account_mismatch",
                   "managed" => false,
                   "purchased_seats" => 0,
                   "legacy_unlimited" => false
                 }
               }
             ] = get!(admin, "/v1/comma/admin/organizations?q=#{org.slug}")["data"]

      assert %{
               "billing" => %{
                 "org_billing_account_id" => nil,
                 "account_error" => "org_billing_account_mismatch",
                 "coverage" => nil,
                 "legacy_unlimited" => false
               },
               "monthly_pool_grant_eligibility" => %{
                 "allowed" => false,
                 "blocked_reason" => "org_billing_account_mismatch"
               }
             } = get!(admin, "/v1/comma/admin/organizations/#{org.id}")

      assert %{"error" => "org_billing_account_mismatch"} =
               post!(
                 admin,
                 "/v1/comma/admin/organizations/#{org.id}/pool-grants",
                 %{
                   "seats" => 1,
                   "start_month" => "2027-02",
                   "months" => 1,
                   "reason" => "Refused account",
                   "idempotency_key" => "acct-#{SystemsRuntime.Proc.uuid()}",
                   "confirmation" => "grant-org-monthly-pool:#{org.slug}:2027-02:1:1"
                 },
                 409
               )
    end
  end

  defmodule LostAckPool do
    @moduledoc "Commits the grant in billing, then loses the answer."
    def grant_monthly_manual_pool(attrs) do
      {:ok, _} = BillingCommerce.TeamWorkspacePool.grant_monthly_manual_pool(attrs)
      raise DBConnection.ConnectionError, "connection lost after commit"
    end

    defdelegate void_planned_manual_allocations(attrs), to: BillingCommerce.TeamWorkspacePool
  end

  defp n, do: SystemsRuntime.Proc.unique_integer([:positive])

  defp binding_without_member!(org) do
    {:ok, bft_user} = Accounts.create_user(%{email: "gone-#{n()}@example.com"})

    %OrgMemberCommaBinding{}
    |> OrgMemberCommaBinding.changeset(%{
      org_id: org.id,
      user_id: bft_user.id,
      comma_email: bft_user.email,
      comma_user_id: "usr_#{n()}",
      binding_version: 1,
      status: "active"
    })
    |> BridgeForTeams.Repo.insert!()
  end

  defp session!(email) do
    {:ok, user} = Comma.Accounts.create_user(%{"email" => email})
    {:ok, session} = Comma.Accounts.create_session(user["id"], [])
    %{email: user["email"], token: session["token"], session_id: session["id"]}
  end

  defp member!(org, role, binding_status) do
    {:ok, bft_user} = Accounts.create_user(%{email: "m-#{n()}@example.com"})
    {:ok, _} = Memberships.put_org_member(org.id, bft_user.id, role)

    if binding_status do
      %OrgMemberCommaBinding{}
      |> OrgMemberCommaBinding.changeset(%{
        org_id: org.id,
        user_id: bft_user.id,
        comma_email: bft_user.email,
        comma_user_id: if(binding_status == "active", do: "usr_#{n()}"),
        binding_version: 1,
        status: binding_status
      })
      |> BridgeForTeams.Repo.insert!()
    end
  end

  # A managed org account with an active Stripe Teams subscription.
  defp seed_stripe_subscription!(org) do
    account = org.billing_account_id

    {:ok, _} =
      PackageCatalog.create_package(%{code: "teams_seat_qtr", surface: "bridge", name: "Teams"})

    {:ok, _} =
      PackageCatalog.create_package_version(%{
        package_code: "teams_seat_qtr",
        version: "v1",
        surface: "bridge",
        kind: "subscription",
        billing_period: "quarter",
        grant_credits: 0,
        grant_period: "current_period",
        currency: "usd",
        amount_minor: 24_000,
        usage_policy: %{},
        effective_at: ~U[2026-01-01 00:00:00Z],
        status: "active"
      })

    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      "UPDATE billing_accounts SET teams_subscription_required = true WHERE id = $1",
      [account]
    )

    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      """
      INSERT INTO billing_subscriptions (
        id, billing_account_id, surface, product_owner_type, product_owner_id,
        package_code, package_version, source_type, source_id, source_event_id,
        idempotency_key, source_metadata, status, inserted_at, updated_at
      ) VALUES ($1, $2, 'bridge', 'organization', $3, 'teams_seat_qtr', 'v1',
                'stripe_subscription', $4, $5, $6, '{}'::jsonb, 'active', now(), now())
      """,
      ["sub_#{n()}", account, org.id, "src_#{n()}", "evt_#{n()}", "idem_#{n()}"]
    )
  end

  defp cookie(conn, %{token: token, session_id: session_id}) do
    conn
    |> put_req_header("cookie", "#{CommaWeb.SessionCookie.cookie_name()}=#{token}")
    |> put_req_header("origin", @admin_origin)
    |> put_req_header("x-comma-session-transport", "cookie")
    |> put_req_header("x-comma-session-lifecycle-version", "1")
    |> put_req_header("x-comma-expected-auth-session-id", session_id)
  end

  defp get!(session, path, status \\ 200) do
    conn(:get, path) |> cookie(session) |> call() |> json(status)
  end

  defp post!(session, path, body, status) do
    conn(:post, path, Jason.encode!(body))
    |> put_req_header("content-type", "application/json")
    |> cookie(session)
    |> call()
    |> json(status)
  end

  defp ops_get(path, status) do
    conn(:get, path)
    |> put_req_header("authorization", "Bearer #{@ops_token}")
    |> call()
    |> json(status)
  end

  defp ops_post(path, body, status) do
    conn(:post, path, Jason.encode!(body))
    |> put_req_header("content-type", "application/json")
    |> put_req_header("authorization", "Bearer #{@ops_token}")
    |> call()
    |> json(status)
  end

  defp call(conn), do: CommaWeb.Router.call(conn, @opts)

  defp json(conn, status) do
    assert {conn.status, conn.resp_body} |> elem(0) == status, conn.resp_body
    Jason.decode!(conn.resp_body)
  end
end
