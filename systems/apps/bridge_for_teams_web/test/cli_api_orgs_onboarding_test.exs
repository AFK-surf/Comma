defmodule BridgeForTeamsWeb.CLIAPIOrgsOnboardingTest do
  @moduledoc """
  FDE CLI endpoints regression tests covering:
  - `POST /v1/cli/orgs/invites`: operator auth boundaries (missing grant, revoked grant,
    missing config, non-operator), explicit slug 409 collision, auto-derived duplicate-name
    distinct slugs, expired invite re-issue, real `OrgCreationInvites.redeem_invite_code/2`
    + double-redeem rejection
  - `GET /v1/cli/orgs/onboarding-status`:
    - P1-1: Slack channel count across synced/Feishu-only/other-connect/pending-0/pending-2/
      failed/unavailable/connects-timeout (never falsely ready or known/0)
    - P1-2: Salix `slack_activity_status/3` contract (known true/false, truncated unknown,
      unavailable) and zero `ObservabilityEvent` / `ReconcileOutbox` writes
    - P1-3: Default 5s absolute deadline on single-org HTTP GET without budget override
    - P1-6: Slack `oauth_bot_scopes` missing / unknown / disabled / multi-connect
    - P1-7: slow-dependency multi-org batch deadline + honest `waiting_on: "unknown"`
    - P2-1: O(1) batched SQL query count via `:telemetry` (1 org vs 6 orgs), billing parity
      with `Billing.org_billing_summary/1`, and bounded peak remote concurrency (`<= 5`)
    - P2-2: `monoid_connected` (`ProjectDeviceProjection.status == "connected"`) vs
      `monoid_bound` (`cmft_workspace_device_id`), and `composio_connected: nil`
    - P2-4: `:group_not_ready` -> `default_swarm_ready.remote_ready == false`
  """
  use BridgeForTeamsWeb.DashboardCase, async: false

  import Ecto.Query

  alias BridgeForTeams.Auth.Sessions

  alias BridgeForTeams.{
    Accounts,
    Billing,
    CLI.Login,
    Memberships,
    OnboardingStatus,
    OrgCreationInvites,
    Orgs,
    Projects,
    Repo
  }

  alias BridgeForTeams.Schema.{
    ObservabilityEvent,
    Organization,
    OrgCreationInvite,
    ProjectDeviceProjection,
    ReconcileOutbox
  }

  defmodule OnboardingCLISalixClient do
    use BridgeForTeams.TestSupport.CanonicalAgentClient

    @moduledoc false

    def list_group_im_connects(group_id, "slack") do
      increment_counter({__MODULE__, :im_connects_calls, group_id})

      with_concurrency_gate(group_id, fn ->
        maybe_delay(group_id)
        :persistent_term.get({__MODULE__, :slack_connects, group_id}, {:ok, []})
      end)
    end

    def list_group_im_connects(_group_id, _provider), do: {:ok, []}

    def group_coverage(_tenant_id, :connections, [group_id]) do
      increment_counter({__MODULE__, :cov_calls, group_id})
      maybe_delay(group_id)
      :persistent_term.get({__MODULE__, :coverage_connections, group_id}, {:ok, %{}})
    end

    def group_coverage(_tenant_id, _op, _args), do: {:ok, %{}}

    def slack_activity_status(group_id, _connect_id, _opts) do
      increment_counter({__MODULE__, :activity_calls, group_id})
      maybe_delay(group_id)

      :persistent_term.get(
        {__MODULE__, :slack_activity, group_id},
        {:ok, %{"status" => "known", "seen" => false, "source" => "none"}}
      )
    end

    def list_group_oauth_bindings(group_id) do
      increment_counter({__MODULE__, :oauth_calls, group_id})
      maybe_delay(group_id)
      :persistent_term.get({__MODULE__, :oauth_bindings, group_id}, [])
    end

    def list_oauth_providers(_tenant_id), do: {:ok, []}

    defp with_concurrency_gate(group_id, fun) do
      case :persistent_term.get({__MODULE__, :concurrency_gate}, nil) do
        {coordinator, in_flight_ref, max_ref} ->
          cur = :atomics.add_get(in_flight_ref, 1, 1)
          update_max(max_ref, cur)
          send(coordinator, {:entered, group_id, self()})

          receive do
            :release -> :ok
          end

          try do
            fun.()
          after
            :atomics.sub(in_flight_ref, 1, 1)
          end

        nil ->
          fun.()
      end
    end

    defp update_max(max_ref, val) do
      prev = :atomics.get(max_ref, 1)

      if val > prev do
        case :atomics.compare_exchange(max_ref, 1, prev, val) do
          :ok -> :ok
          _ -> update_max(max_ref, val)
        end
      end
    end

    defp maybe_delay(group_id) do
      if :persistent_term.get({__MODULE__, :block_forever, group_id}, false) do
        receive do
          :never_sent -> :ok
        end
      else
        :ok
      end
    end

    defp increment_counter(key) do
      case :persistent_term.get(key, nil) do
        nil -> :ok
        ref -> :atomics.add(ref, 1, 1)
      end
    end
  end

  setup do
    prev_client = SystemsRuntime.get_env(:bridge_for_teams_core, :salix_client)
    prev_op_slug = SystemsRuntime.get_env(:bridge_for_teams_web, :impersonator_org_slug)
    prev_op_org_slug = SystemsRuntime.get_env(:bridge_for_teams_web, :operator_org_slug)
    SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, OnboardingCLISalixClient)

    on_exit(fn ->
      :persistent_term.erase({OnboardingCLISalixClient, :concurrency_gate})
      restore_env(:bridge_for_teams_core, :salix_client, prev_client)
      restore_env(:bridge_for_teams_web, :impersonator_org_slug, prev_op_slug)
      restore_env(:bridge_for_teams_web, :operator_org_slug, prev_op_org_slug)
    end)

    :ok
  end

  defp restore_env(app, key, nil), do: SystemsRuntime.delete_env(app, key)
  defp restore_env(app, key, val), do: SystemsRuntime.put_env(app, key, val)

  defp put_mock(kind, group_id, val) do
    key = {OnboardingCLISalixClient, kind, group_id}
    :persistent_term.put(key, val)
    on_exit(fn -> :persistent_term.erase(key) end)
  end

  defp track_calls(kind, group_id) do
    key = {OnboardingCLISalixClient, kind, group_id}
    ref = :atomics.new(1, [])
    :persistent_term.put(key, ref)
    on_exit(fn -> :persistent_term.erase(key) end)
    ref
  end

  defp cli_token_for(user, orgs) do
    {:ok, %{token: token, session: session}} = Sessions.create(user, device: "bft-cli")

    if orgs != [] do
      {:ok, _grants} = Login.grant_cli_session_orgs(session, Enum.map(orgs, & &1.id), user.id)
    end

    {token, session}
  end

  defp authed_cli(conn, token) do
    put_req_header(conn, "authorization", "Bearer " <> token)
  end

  defp issue_grant(org, operator_id, opts \\ []) do
    uniq = Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))
    now = SystemsClock.utc_now() |> DateTime.truncate(:second)
    pkg_code = "cli_onb_pkg_#{uniq}"
    grant_credits = Keyword.get(opts, :grant_credits, 1000)
    usage_policy = Keyword.get(opts, :usage_policy, %{})
    valid_from = Keyword.get(opts, :valid_from, DateTime.add(now, -60, :second))
    expires_at = Keyword.get(opts, :expires_at, DateTime.add(now, 86_400, :second))

    {:ok, _} =
      BillingCommerce.PackageCatalog.create_package(%{
        code: pkg_code,
        surface: "bridge",
        name: pkg_code
      })

    {:ok, _} =
      BillingCommerce.PackageCatalog.create_package_version(%{
        package_code: pkg_code,
        version: "2026-06",
        surface: "bridge",
        kind: "manual",
        billing_period: "month",
        grant_credits: grant_credits,
        grant_period: "current_period",
        currency: "usd",
        amount_minor: 0,
        usage_policy: usage_policy,
        effective_at: ~U[2026-06-01 00:00:00Z],
        status: "active"
      })

    {:ok, _grant} =
      Billing.issue_manual_contract_grant(org.id, %{
        package_code: pkg_code,
        package_version: "2026-06",
        valid_from: valid_from,
        expires_at: expires_at,
        idempotency_key: "cli-onb-grant-#{uniq}",
        source_id: "manual-#{uniq}",
        source_event_id: "manual-evt-#{uniq}",
        operator: %{id: "op_#{operator_id}", reason: "test_grant"}
      })
  end

  defp complete_slack_connect(connect_id \\ "cn_slack_main") do
    %{
      "connect_id" => connect_id,
      "app_id" => "A_MAIN",
      "workspace_name" => "Alpha Slack",
      "oauth_completed_at" => 1_782_000_000,
      "disabled_at" => nil,
      "oauth_bot_scopes" => %{
        "status" => "known",
        "scopes" => OnboardingStatus.required_slack_bot_scopes()
      }
    }
  end

  defp count_sql_queries(fun) do
    handler_id = "onb-sql-count-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    counter = :atomics.new(1, [])

    :ok =
      :telemetry.attach_many(
        handler_id,
        [
          [:bridge_for_teams, :repo, :query],
          [:billing_core, :repo, :query]
        ],
        fn _event, _measurements, _metadata, ref ->
          :atomics.add(ref, 1, 1)
        end,
        counter
      )

    try do
      result = fun.()
      {result, :atomics.get(counter, 1)}
    after
      :telemetry.detach(handler_id)
    end
  end

  describe "POST /v1/cli/orgs/invites (auth, dedup, expiry, real redemption)" do
    test "enforces operator auth boundaries: non-operator, missing config, missing/revoked grant",
         %{
           conn: conn
         } do
      uniq = Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))
      {:ok, op_org} = Orgs.create_org(%{"name" => "AFK Ops", "slug" => "afk-ops-#{uniq}"})
      {:ok, cust_org} = Orgs.create_org(%{"name" => "Cust", "slug" => "cust-#{uniq}"})

      {:ok, fde} = Accounts.create_user(%{"email" => "fde-#{uniq}@example.com", "name" => "FDE"})

      {:ok, cust} =
        Accounts.create_user(%{"email" => "cust-#{uniq}@example.com", "name" => "Cust"})

      {:ok, _} = Memberships.put_org_member(op_org.id, fde.id, "admin")
      {:ok, _} = Memberships.put_org_member(cust_org.id, cust.id, "owner")

      # Missing server config -> 403
      SystemsRuntime.delete_env(:bridge_for_teams_web, :impersonator_org_slug)
      SystemsRuntime.delete_env(:bridge_for_teams_web, :operator_org_slug)
      {fde_token, fde_session} = cli_token_for(fde, [op_org])

      assert conn
             |> authed_cli(fde_token)
             |> post("/v1/cli/orgs/invites", %{"name" => "No Config Co"})
             |> json_response(403)
             |> get_in(["error", "code"]) == "operator_forbidden"

      # Configure operator org
      SystemsRuntime.put_env(:bridge_for_teams_web, :impersonator_org_slug, op_org.slug)

      # Customer owner -> 403
      {cust_token, _} = cli_token_for(cust, [cust_org])

      assert conn
             |> authed_cli(cust_token)
             |> post("/v1/cli/orgs/invites", %{"name" => "Blocked Co"})
             |> json_response(403)
             |> get_in(["error", "code"]) == "operator_forbidden"

      # Operator without CLI grant to operator org -> 403
      {ungranted_fde_token, _} = cli_token_for(fde, [])

      assert conn
             |> authed_cli(ungranted_fde_token)
             |> post("/v1/cli/orgs/invites", %{"name" => "No Grant Co"})
             |> json_response(403)
             |> get_in(["error", "code"]) == "operator_forbidden"

      # Revoke operator grant -> 403
      {:ok, _} = Login.revoke_cli_session_org(fde_session, op_org.id, fde.id)

      assert conn
             |> authed_cli(fde_token)
             |> post("/v1/cli/orgs/invites", %{"name" => "Revoked Grant Co"})
             |> json_response(403)
             |> get_in(["error", "code"]) == "operator_forbidden"
    end

    test "prevents slug collisions (409), deduplicates auto-derived slugs, allows expired re-issue, and redeems once",
         %{conn: conn} do
      uniq = Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))
      {:ok, op_org} = Orgs.create_org(%{"name" => "Ops", "slug" => "ops-inv-#{uniq}"})
      {:ok, existing_org} = Orgs.create_org(%{"name" => "Taken Co", "slug" => "taken-#{uniq}"})

      {:ok, fde} =
        Accounts.create_user(%{"email" => "fde-inv-#{uniq}@example.com", "name" => "FDE"})

      {:ok, _} = Memberships.put_org_member(op_org.id, fde.id, "admin")
      SystemsRuntime.put_env(:bridge_for_teams_web, :impersonator_org_slug, op_org.slug)
      {fde_token, _} = cli_token_for(fde, [op_org])

      # 1. Explicit slug colliding with existing org -> 409
      conflict_org =
        conn
        |> authed_cli(fde_token)
        |> post("/v1/cli/orgs/invites", %{"name" => "Duplicate", "slug" => existing_org.slug})
        |> json_response(409)

      assert conflict_org["error"]["code"] == "org_slug_taken"

      # 2. Explicit slug succeeds first time, 409 on active duplicate
      target_slug = "fresh-pilot-#{uniq}"

      first =
        conn
        |> authed_cli(fde_token)
        |> post("/v1/cli/orgs/invites", %{"name" => "Fresh Pilot", "slug" => target_slug})
        |> json_response(200)

      code1 = first["data"]["code"]
      invite1_id = first["data"]["invite"]["id"]
      assert String.starts_with?(code1, "bft_")

      dup_active =
        conn
        |> authed_cli(fde_token)
        |> post("/v1/cli/orgs/invites", %{"name" => "Fresh Pilot 2", "slug" => target_slug})
        |> json_response(409)

      assert dup_active["error"]["code"] == "org_slug_taken"

      # 3. Expire the first invite -> same slug is allowed again
      past = DateTime.add(SystemsClock.utc_now(), -3600, :second)

      Repo.update_all(
        from(i in OrgCreationInvite, where: i.id == ^invite1_id),
        set: [expires_at: past]
      )

      reissued =
        conn
        |> authed_cli(fde_token)
        |> post("/v1/cli/orgs/invites", %{"name" => "Fresh Pilot Reissued", "slug" => target_slug})
        |> json_response(200)

      reissued_code = reissued["data"]["code"]
      assert reissued["data"]["invite"]["org_slug"] == target_slug

      # 4. Auto-derived same name twice produces two distinct valid slugs
      auto1 =
        conn
        |> authed_cli(fde_token)
        |> post("/v1/cli/orgs/invites", %{"name" => "Acme Same #{uniq}"})
        |> json_response(200)

      auto2 =
        conn
        |> authed_cli(fde_token)
        |> post("/v1/cli/orgs/invites", %{"name" => "Acme Same #{uniq}"})
        |> json_response(200)

      assert auto1["data"]["invite"]["org_slug"] != auto2["data"]["invite"]["org_slug"]

      # 5. Real redemption via OrgCreationInvites.redeem_invite_code/2 succeeds once and rejects second use
      assert {:ok, redeemed} =
               OrgCreationInvites.redeem_invite_code(reissued_code, %{
                 "email" => "founder-#{uniq}@example.com",
                 "name" => "Founder"
               })

      assert redeemed.org.slug == target_slug
      assert redeemed.membership.role == "owner"

      assert {:error, :invite_already_used} =
               OrgCreationInvites.redeem_invite_code(reissued_code, %{
                 "email" => "founder2-#{uniq}@example.com",
                 "name" => "Founder 2"
               })
    end
  end

  describe "GET /v1/cli/orgs/onboarding-status (7 milestones, P1-1..P1-7, P2-1..P2-4)" do
    test "P1-1: counts only synced primary Slack connect channels; pending/failed/unavailable/connects-timeout all report unknown",
         %{conn: conn} do
      uniq = Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))
      {:ok, op_org} = Orgs.create_org(%{"name" => "Ops", "slug" => "ops-cov-#{uniq}"})
      {:ok, org} = Orgs.create_org(%{"name" => "CovCo", "slug" => "cov-#{uniq}"})

      {:ok, fde} =
        Accounts.create_user(%{"email" => "fde-cov-#{uniq}@example.com", "name" => "FDE"})

      {:ok, _} = Memberships.put_org_member(op_org.id, fde.id, "owner")
      SystemsRuntime.put_env(:bridge_for_teams_web, :impersonator_org_slug, op_org.slug)

      issue_grant(org, fde.id, grant_credits: 500)
      {:ok, project} = Projects.create_project(org.id, %{"name" => "Core", "slug" => "core"})

      put_mock(
        :slack_connects,
        project.salix_group_id,
        {:ok, [complete_slack_connect("cn_slack_1")]}
      )

      put_mock(
        :slack_activity,
        project.salix_group_id,
        {:ok, %{"status" => "known", "seen" => true, "source" => "router_status_window"}}
      )

      {fde_token, _} = cli_token_for(fde, [op_org])

      # Scenario 1: Primary Slack connect synced with 2 channels -> ready=true, count=2
      put_mock(
        :coverage_connections,
        project.salix_group_id,
        {:ok,
         %{
           "cn_slack_1" => %{provider: "slack", count: 2, state: "synced"}
         }}
      )

      r1 =
        conn
        |> authed_cli(fde_token)
        |> get("/v1/cli/orgs/onboarding-status?org=#{org.slug}")
        |> json_response(200)
        |> get_in(["data", "orgs", Access.at(0)])

      assert r1["milestones"]["bot_joined_channel"]["ready"] == true
      assert r1["milestones"]["bot_joined_channel"]["status"] == "known"
      assert r1["milestones"]["bot_joined_channel"]["channel_count"] == 2
      assert r1["waiting_on"] == "ready"

      # Scenario 2: Only Feishu has 2 channels -> Slack count MUST be 0, blocked at bot_joined_channel
      put_mock(
        :coverage_connections,
        project.salix_group_id,
        {:ok,
         %{
           "cn_feishu_1" => %{provider: "feishu", count: 2, state: "synced"}
         }}
      )

      r2 =
        conn
        |> authed_cli(fde_token)
        |> get("/v1/cli/orgs/onboarding-status?org=#{org.slug}")
        |> json_response(200)
        |> get_in(["data", "orgs", Access.at(0)])

      assert r2["milestones"]["bot_joined_channel"]["ready"] == false
      assert r2["milestones"]["bot_joined_channel"]["channel_count"] == 0
      assert r2["blocked_stage"] == "bot_joined_channel"
      assert r2["waiting_on"] == "customer"

      # Scenario 3: Another Slack connect has 2 channels -> primary connect count MUST be 0
      put_mock(
        :coverage_connections,
        project.salix_group_id,
        {:ok,
         %{
           "cn_slack_other" => %{provider: "slack", count: 2, state: "synced"}
         }}
      )

      r3 =
        conn
        |> authed_cli(fde_token)
        |> get("/v1/cli/orgs/onboarding-status?org=#{org.slug}")
        |> json_response(200)
        |> get_in(["data", "orgs", Access.at(0)])

      assert r3["milestones"]["bot_joined_channel"]["ready"] == false
      assert r3["milestones"]["bot_joined_channel"]["channel_count"] == 0
      assert r3["blocked_stage"] == "bot_joined_channel"

      # Scenario 4: pending + count 0, pending + count 2, failed + count 2 -> ALL unknown
      for bad_entry <- [
            %{provider: "slack", count: 0, state: "pending"},
            %{provider: "slack", count: 2, state: "pending"},
            %{provider: "slack", count: 2, state: "failed"}
          ] do
        put_mock(
          :coverage_connections,
          project.salix_group_id,
          {:ok, %{"cn_slack_1" => bad_entry}}
        )

        r_bad =
          conn
          |> authed_cli(fde_token)
          |> get("/v1/cli/orgs/onboarding-status?org=#{org.slug}")
          |> json_response(200)
          |> get_in(["data", "orgs", Access.at(0)])

        assert r_bad["milestones"]["bot_joined_channel"]["ready"] == false
        assert r_bad["milestones"]["bot_joined_channel"]["status"] == "unknown"
        assert r_bad["milestones"]["bot_joined_channel"]["channel_count"] == nil
        assert r_bad["waiting_on"] == "unknown"
        assert r_bad["next_action"] == "retry_status_check"
      end

      # Scenario 5: Coverage unavailable -> status="unknown", waiting_on="unknown"
      put_mock(:coverage_connections, project.salix_group_id, {:error, :unavailable})

      r5 =
        conn
        |> authed_cli(fde_token)
        |> get("/v1/cli/orgs/onboarding-status?org=#{org.slug}")
        |> json_response(200)
        |> get_in(["data", "orgs", Access.at(0)])

      assert r5["milestones"]["bot_joined_channel"]["ready"] == false
      assert r5["milestones"]["bot_joined_channel"]["status"] == "unknown"
      assert r5["milestones"]["bot_joined_channel"]["channel_count"] == nil
      assert r5["waiting_on"] == "unknown"

      # Scenario 6: Upstream connects timeout -> bot_joined_channel MUST be unknown (never known/0)
      put_mock(:slack_connects, project.salix_group_id, {:error, :timeout})

      r6 =
        conn
        |> authed_cli(fde_token)
        |> get("/v1/cli/orgs/onboarding-status?org=#{org.slug}")
        |> json_response(200)
        |> get_in(["data", "orgs", Access.at(0)])

      assert r6["milestones"]["slack_app_configured"]["status"] == "unknown"
      assert r6["milestones"]["slack_oauth_installed"]["status"] == "unknown"
      assert r6["milestones"]["bot_joined_channel"]["ready"] == false
      assert r6["milestones"]["bot_joined_channel"]["status"] == "unknown"
      assert r6["milestones"]["bot_joined_channel"]["channel_count"] == nil
      assert r6["waiting_on"] == "unknown"
    end

    test "P1-2: zero ObservabilityEvent / Outbox writes on :timeout and :unavailable", %{
      conn: conn
    } do
      uniq = Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))
      {:ok, op_org} = Orgs.create_org(%{"name" => "Ops", "slug" => "ops-ro-#{uniq}"})
      {:ok, org} = Orgs.create_org(%{"name" => "RoCo", "slug" => "roco-#{uniq}"})

      {:ok, fde} =
        Accounts.create_user(%{"email" => "fde-ro-#{uniq}@example.com", "name" => "FDE"})

      {:ok, _} = Memberships.put_org_member(op_org.id, fde.id, "owner")
      SystemsRuntime.put_env(:bridge_for_teams_web, :impersonator_org_slug, op_org.slug)

      issue_grant(org, fde.id, grant_credits: 500)
      {:ok, project} = Projects.create_project(org.id, %{"name" => "Core", "slug" => "core"})
      put_mock(:slack_connects, project.salix_group_id, {:ok, [complete_slack_connect()]})

      put_mock(
        :coverage_connections,
        project.salix_group_id,
        {:ok,
         %{
           "cn_slack_main" => %{provider: "slack", count: 1, state: "synced"}
         }}
      )

      {fde_token, _} = cli_token_for(fde, [op_org])

      for err <- [:timeout, :unavailable] do
        put_mock(:oauth_bindings, project.salix_group_id, {:error, err})
        put_mock(:slack_activity, project.salix_group_id, {:error, err})

        before_events =
          Repo.aggregate(from(e in ObservabilityEvent, where: e.org_id == ^org.id), :count)

        before_outbox = Repo.aggregate(ReconcileOutbox, :count)

        entry =
          conn
          |> authed_cli(fde_token)
          |> get("/v1/cli/orgs/onboarding-status?org=#{org.slug}")
          |> json_response(200)
          |> get_in(["data", "orgs", Access.at(0)])

        assert entry["milestones"]["first_activity_seen"]["status"] == "unknown"
        assert entry["milestones"]["first_activity_seen"]["slack_activity_seen"] == nil
        assert entry["waiting_on"] == "unknown"

        assert Repo.aggregate(from(e in ObservabilityEvent, where: e.org_id == ^org.id), :count) ==
                 before_events

        assert Repo.aggregate(ReconcileOutbox, :count) == before_outbox
      end
    end

    test "P1-3: enforces default 5s deadline on single-org HTTP GET without budget override", %{
      conn: conn
    } do
      uniq = Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))
      {:ok, op_org} = Orgs.create_org(%{"name" => "Ops", "slug" => "ops-dl-#{uniq}"})
      {:ok, org} = Orgs.create_org(%{"name" => "SlowSingle", "slug" => "slow-single-org-#{uniq}"})

      {:ok, fde} =
        Accounts.create_user(%{"email" => "fde-dl-#{uniq}@example.com", "name" => "FDE"})

      {:ok, _} = Memberships.put_org_member(op_org.id, fde.id, "owner")
      SystemsRuntime.put_env(:bridge_for_teams_web, :impersonator_org_slug, op_org.slug)

      issue_grant(org, fde.id, grant_credits: 500)
      {:ok, project} = Projects.create_project(org.id, %{"name" => "Core", "slug" => "core"})
      put_mock(:block_forever, project.salix_group_id, true)

      {fde_token, _} = cli_token_for(fde, [op_org])

      before_events =
        Repo.aggregate(from(e in ObservabilityEvent, where: e.org_id == ^org.id), :count)

      before_outbox = Repo.aggregate(ReconcileOutbox, :count)
      t0 = SystemsClock.monotonic_time(:millisecond)

      entry =
        conn
        |> authed_cli(fde_token)
        |> get("/v1/cli/orgs/onboarding-status?org=#{org.slug}")
        |> json_response(200)
        |> get_in(["data", "orgs", Access.at(0)])

      elapsed_ms = SystemsClock.monotonic_time(:millisecond) - t0
      assert elapsed_ms < 10_000

      assert entry["milestones"]["slack_app_configured"]["status"] == "unknown"
      assert entry["milestones"]["bot_joined_channel"]["status"] == "unknown"
      assert entry["milestones"]["bot_joined_channel"]["channel_count"] == nil
      assert entry["waiting_on"] == "unknown"
      assert entry["next_action"] == "retry_status_check"

      assert Repo.aggregate(from(e in ObservabilityEvent, where: e.org_id == ^org.id), :count) ==
               before_events

      assert Repo.aggregate(ReconcileOutbox, :count) == before_outbox
    end

    test "P1-3 (visibility): enforces visibility, billing redaction, and dual-org grant isolation on CLI single & list",
         %{conn: conn} do
      uniq = Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))
      {:ok, org_a} = Orgs.create_org(%{"name" => "OrgA", "slug" => "orga-#{uniq}"})
      {:ok, org_b} = Orgs.create_org(%{"name" => "OrgB", "slug" => "orgb-#{uniq}"})

      {:ok, owner} =
        Accounts.create_user(%{"email" => "own-#{uniq}@example.com", "name" => "Own"})

      {:ok, member} =
        Accounts.create_user(%{"email" => "mem-#{uniq}@example.com", "name" => "Mem"})

      {:ok, admin} =
        Accounts.create_user(%{"email" => "adm-#{uniq}@example.com", "name" => "Adm"})

      {:ok, _} = Memberships.put_org_member(org_a.id, owner.id, "owner")
      {:ok, _} = Memberships.put_org_member(org_a.id, member.id, "member")
      {:ok, _} = Memberships.put_org_member(org_b.id, member.id, "member")
      {:ok, _} = Memberships.put_org_member(org_a.id, admin.id, "admin")

      issue_grant(org_a, owner.id, grant_credits: 750)

      {:ok, proj_a} =
        Projects.create_project(org_a.id, %{"name" => "SwarmA", "slug" => "swarma"},
          creator_user_id: owner.id
        )

      im_calls = track_calls(:im_connects_calls, proj_a.salix_group_id)

      # Member has CLI grant ONLY to org_a (not org_b), and NO project grant on proj_a
      {mem_token, _} = cli_token_for(member, [org_a])

      # Single-org on ungranted org_b -> 403
      assert conn
             |> authed_cli(mem_token)
             |> get("/v1/cli/orgs/onboarding-status?org=#{org_b.slug}")
             |> json_response(403)
             |> Map.get("ok") == false

      # List returns ONLY org_a, project=nil, ZERO Salix calls, billing amounts omitted
      list_resp =
        conn
        |> authed_cli(mem_token)
        |> get("/v1/cli/orgs/onboarding-status")
        |> json_response(200)

      assert list_resp["data"]["count"] == 1
      [mem_entry] = list_resp["data"]["orgs"]
      assert mem_entry["org"]["slug"] == org_a.slug
      assert mem_entry["project"] == nil
      assert :atomics.get(im_calls, 1) == 0
      refute Map.has_key?(mem_entry["milestones"]["org_and_billing_ready"], "current_credits")

      # Strict-governance admin without project grant: project=nil, ZERO Salix calls, billing visible
      Repo.update_all(
        from(o in Organization, where: o.id == ^org_a.id),
        set: [strict_swarm_governance: true]
      )

      {adm_token, _} = cli_token_for(admin, [org_a])

      adm_entry =
        conn
        |> authed_cli(adm_token)
        |> get("/v1/cli/orgs/onboarding-status?org=#{org_a.slug}")
        |> json_response(200)
        |> get_in(["data", "orgs", Access.at(0)])

      assert adm_entry["project"] == nil
      assert :atomics.get(im_calls, 1) == 0
      assert adm_entry["milestones"]["org_and_billing_ready"]["current_credits"] == 750

      # Grant member access to proj_a: sees project, billing amounts STILL hidden
      {:ok, _} = Memberships.put_project_member(proj_a.id, member.id, "user")

      mem_single =
        conn
        |> authed_cli(mem_token)
        |> get("/v1/cli/orgs/onboarding-status?org=#{org_a.slug}")
        |> json_response(200)
        |> get_in(["data", "orgs", Access.at(0)])

      assert mem_single["project"]["id"] == proj_a.id
      assert :atomics.get(im_calls, 1) == 1
      refute Map.has_key?(mem_single["milestones"]["org_and_billing_ready"], "current_credits")

      # Owner sees project AND billing amounts
      {own_token, _} = cli_token_for(owner, [org_a])

      own_single =
        conn
        |> authed_cli(own_token)
        |> get("/v1/cli/orgs/onboarding-status?org=#{org_a.slug}")
        |> json_response(200)
        |> get_in(["data", "orgs", Access.at(0)])

      assert own_single["project"]["id"] == proj_a.id
      assert own_single["milestones"]["org_and_billing_ready"]["current_credits"] == 750
    end

    test "P1-6, P2-2, P2-4 & slack_activity_status: scopes, monoid_bound vs monoid_connected, composio nil, group_not_ready, billing modes" do
      uniq = Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))

      {:ok, org} =
        Orgs.create_org(%{"name" => "DeepCo", "slug" => "deep-#{uniq}"},
          billing_tier: :self_serve
        )

      {:ok, other_org} = Orgs.create_org(%{"name" => "OtherCo", "slug" => "other-#{uniq}"})

      {:ok, owner} =
        Accounts.create_user(%{"email" => "deep-#{uniq}@example.com", "name" => "Deep"})

      {:ok, _} = Memberships.put_org_member(org.id, owner.id, "owner")
      {:ok, project} = Projects.create_project(org.id, %{"name" => "Core", "slug" => "core"})

      {:ok, other_project} =
        Projects.create_project(other_org.id, %{"name" => "Other", "slug" => "other"})

      # Billing combination 1: expired grant -> ready=false
      now = SystemsClock.utc_now() |> DateTime.truncate(:second)

      issue_grant(org, owner.id,
        grant_credits: 500,
        valid_from: DateTime.add(now, -7200, :second),
        expires_at: DateTime.add(now, -3600, :second)
      )

      assert %{"ready" => false} =
               OnboardingStatus.project_org(org)["milestones"]["org_and_billing_ready"]

      # Billing combination 2: zero-credit metered -> ready=false
      issue_grant(org, owner.id,
        grant_credits: 0,
        usage_policy: %{"usage_credits" => %{"mode" => "metered"}}
      )

      assert %{"ready" => false} =
               OnboardingStatus.project_org(org)["milestones"]["org_and_billing_ready"]

      # Billing combination 3: unlimited_metered with 0 credits -> ready=true
      {:ok, unlim_org} =
        Orgs.create_org(%{"name" => "Unlim", "slug" => "unlim-#{uniq}"},
          billing_tier: :self_serve
        )

      issue_grant(unlim_org, owner.id,
        grant_credits: 0,
        usage_policy: %{"usage_credits" => %{"mode" => "unlimited_metered"}}
      )

      unlim_billing =
        OnboardingStatus.project_org(unlim_org)["milestones"]["org_and_billing_ready"]

      assert unlim_billing["ready"] == true
      assert unlim_billing["entitlement_mode"] == "unlimited_metered"

      # Billing combination 4: positive credits -> ready=true
      issue_grant(org, owner.id, grant_credits: 200)

      assert OnboardingStatus.project_org(org)["milestones"]["org_and_billing_ready"]["ready"] ==
               true

      # P2-4 & P2-1 (remote_ready 3-state): :group_not_ready -> remote_ready=false;
      # :timeout / :unavailable / exhausted budget -> remote_ready=nil, status="unknown";
      # {:ok, _} -> remote_ready=true, ready=true.
      put_mock(:slack_connects, project.salix_group_id, {:error, :group_not_ready})
      gnr_proj = OnboardingStatus.project_org(org)
      assert gnr_proj["milestones"]["default_swarm_ready"]["ready"] == false
      assert gnr_proj["milestones"]["default_swarm_ready"]["status"] == "unknown"
      assert gnr_proj["milestones"]["default_swarm_ready"]["remote_ready"] == false
      assert gnr_proj["waiting_on"] == "unknown"
      assert gnr_proj["next_action"] == "retry_status_check"

      for err <- [:timeout, :unavailable] do
        put_mock(:slack_connects, project.salix_group_id, {:error, err})
        err_proj = OnboardingStatus.project_org(org)
        assert err_proj["milestones"]["default_swarm_ready"]["ready"] == false
        assert err_proj["milestones"]["default_swarm_ready"]["status"] == "unknown"
        assert err_proj["milestones"]["default_swarm_ready"]["remote_ready"] == nil
        assert err_proj["waiting_on"] == "unknown"
      end

      # Exhausted deadline (budget_ms: 0) WITHOUT pre-passing project:
      # must distinguish :unknown lookup from empty org {:ok, nil} on both single & batch
      exhausted_single = OnboardingStatus.project_org(org, budget_ms: 0)
      assert exhausted_single["milestones"]["org_and_billing_ready"]["status"] == "unknown"
      assert exhausted_single["milestones"]["default_swarm_ready"]["ready"] == false
      assert exhausted_single["milestones"]["default_swarm_ready"]["status"] == "unknown"
      assert exhausted_single["milestones"]["default_swarm_ready"]["remote_ready"] == nil
      assert exhausted_single["waiting_on"] == "unknown"

      [exhausted_batch] = OnboardingStatus.project_orgs([org], budget_ms: 0)
      assert exhausted_batch["milestones"]["org_and_billing_ready"]["status"] == "unknown"
      assert exhausted_batch["milestones"]["default_swarm_ready"]["ready"] == false
      assert exhausted_batch["milestones"]["default_swarm_ready"]["status"] == "unknown"
      assert exhausted_batch["milestones"]["default_swarm_ready"]["remote_ready"] == nil
      assert exhausted_batch["waiting_on"] == "unknown"

      # Expired absolute deadline_ms passed directly to Billing.batch_org_billing_summaries/2 skips SQL
      assert {:error, :timeout} =
               Billing.batch_org_billing_summaries([org],
                 deadline_ms: SystemsClock.monotonic_time(:millisecond) - 1
               )

      # Contrast: healthy org with genuinely no standard project -> status="known", remote_ready=false
      {:ok, empty_org} = Orgs.create_org(%{"name" => "EmptyCo", "slug" => "empty-co-#{uniq}"})
      empty_single = OnboardingStatus.project_org(empty_org)
      assert empty_single["milestones"]["default_swarm_ready"]["ready"] == false
      assert empty_single["milestones"]["default_swarm_ready"]["status"] == "known"
      assert empty_single["milestones"]["default_swarm_ready"]["remote_ready"] == false

      [empty_batch] = OnboardingStatus.project_orgs([empty_org])
      assert empty_batch["milestones"]["default_swarm_ready"]["ready"] == false
      assert empty_batch["milestones"]["default_swarm_ready"]["status"] == "known"
      assert empty_batch["milestones"]["default_swarm_ready"]["remote_ready"] == false

      # P1-6: missing scopes -> ready=false, missing_scopes non-empty
      put_mock(
        :slack_connects,
        project.salix_group_id,
        {:ok,
         [
           %{
             "connect_id" => "cn_miss",
             "app_id" => "A_MISS",
             "oauth_completed_at" => 1_782_000_000,
             "disabled_at" => nil,
             "oauth_bot_scopes" => %{"status" => "known", "scopes" => ["app_mentions:read"]}
           }
         ]}
      )

      miss_proj = OnboardingStatus.project_org(org)
      assert miss_proj["milestones"]["default_swarm_ready"]["ready"] == true
      assert miss_proj["milestones"]["default_swarm_ready"]["remote_ready"] == true
      assert miss_proj["milestones"]["slack_oauth_installed"]["ready"] == false
      assert "chat:write" in miss_proj["milestones"]["slack_oauth_installed"]["missing_scopes"]
      assert miss_proj["blocked_stage"] == "slack_oauth_installed"

      # P1-6: unknown scope status -> status="unknown", waiting_on="unknown"
      put_mock(
        :slack_connects,
        project.salix_group_id,
        {:ok,
         [
           %{
             "connect_id" => "cn_unk",
             "app_id" => "A_UNK",
             "oauth_completed_at" => 1_782_000_000,
             "disabled_at" => nil,
             "oauth_bot_scopes" => %{"status" => "unknown"}
           }
         ]}
      )

      unk_proj = OnboardingStatus.project_org(org)
      assert unk_proj["milestones"]["slack_oauth_installed"]["ready"] == false
      assert unk_proj["milestones"]["slack_oauth_installed"]["status"] == "unknown"
      assert unk_proj["waiting_on"] == "unknown"

      # Restore complete Slack connect + 1 channel
      put_mock(:slack_connects, project.salix_group_id, {:ok, [complete_slack_connect()]})

      put_mock(
        :coverage_connections,
        project.salix_group_id,
        {:ok,
         %{
           "cn_slack_main" => %{provider: "slack", count: 1, state: "synced"}
         }}
      )

      # P2-2: ProjectDeviceProjection disconnected + other project connected -> monoid_connected=false
      {:ok, _} =
        %ProjectDeviceProjection{}
        |> ProjectDeviceProjection.changeset(%{
          project_id: project.id,
          device_id: "dev-disc-#{uniq}",
          status: "disconnected",
          observed_generation: 1
        })
        |> Repo.insert()

      {:ok, _} =
        %ProjectDeviceProjection{}
        |> ProjectDeviceProjection.changeset(%{
          project_id: other_project.id,
          device_id: "dev-other-#{uniq}",
          status: "connected",
          observed_generation: 1
        })
        |> Repo.insert()

      # Disabled OAuth binding -> oauth_connected=false, composio_connected=nil
      put_mock(:oauth_bindings, project.salix_group_id, [
        %{"provider" => "google", "enabled" => false, "status" => "active"}
      ])

      t1 = OnboardingStatus.project_org(org)["milestones"]["tool_or_monoid_connected"]
      assert t1["monoid_connected"] == false
      assert t1["monoid_bound"] == false
      assert t1["oauth_connected"] == false
      assert t1["composio_connected"] == nil
      assert t1["ready"] == false

      # Connected device on this project + enabled OAuth -> both true, composio_connected still nil
      {:ok, _} =
        %ProjectDeviceProjection{}
        |> ProjectDeviceProjection.changeset(%{
          project_id: project.id,
          device_id: "dev-conn-#{uniq}",
          status: "connected",
          observed_generation: 2
        })
        |> Repo.insert()

      put_mock(:oauth_bindings, project.salix_group_id, [
        %{"provider" => "google", "enabled" => true, "status" => "active"}
      ])

      t2 = OnboardingStatus.project_org(org)["milestones"]["tool_or_monoid_connected"]
      assert t2["monoid_connected"] == true
      assert t2["oauth_connected"] == true
      assert t2["composio_connected"] == nil
      assert t2["ready"] == true

      # P2-2: Workspace device binding alone (no connected projection, or disconnected projection)
      # -> monoid_bound=true, monoid_connected=false, ready=false!
      {:ok, bound_org} = Orgs.create_org(%{"name" => "BoundCo", "slug" => "bound-#{uniq}"})

      {:ok, bound_proj} =
        Projects.create_project(bound_org.id, %{"name" => "Bound", "slug" => "bound"})

      Repo.update_all(
        from(p in BridgeForTeams.Schema.Project, where: p.id == ^bound_proj.id),
        set: [cmft_workspace_device_id: "ws-dev-#{uniq}", cmft_workspace_mode: "workers_only"]
      )

      t_bound_no_proj =
        OnboardingStatus.project_org(bound_org)["milestones"]["tool_or_monoid_connected"]

      assert t_bound_no_proj["monoid_bound"] == true
      assert t_bound_no_proj["monoid_connected"] == false
      assert t_bound_no_proj["composio_connected"] == nil
      assert t_bound_no_proj["ready"] == false

      {:ok, _} =
        %ProjectDeviceProjection{}
        |> ProjectDeviceProjection.changeset(%{
          project_id: bound_proj.id,
          device_id: "ws-dev-#{uniq}",
          status: "disconnected",
          observed_generation: 1
        })
        |> Repo.insert()

      t_bound_disc =
        OnboardingStatus.project_org(bound_org)["milestones"]["tool_or_monoid_connected"]

      assert t_bound_disc["monoid_bound"] == true
      assert t_bound_disc["monoid_connected"] == false
      assert t_bound_disc["ready"] == false

      # P1-2: first_activity_seen via Salix slack_activity_status/3 contract
      put_mock(
        :slack_activity,
        project.salix_group_id,
        {:ok, %{"status" => "known", "seen" => false, "source" => "none"}}
      )

      a1 = OnboardingStatus.project_org(org)["milestones"]["first_activity_seen"]
      assert a1["ready"] == false
      assert a1["status"] == "known"
      assert a1["slack_activity_seen"] == false

      put_mock(
        :slack_activity,
        project.salix_group_id,
        {:ok, %{"status" => "known", "seen" => true, "source" => "router_user_chat"}}
      )

      a2 = OnboardingStatus.project_org(org)["milestones"]["first_activity_seen"]
      assert a2["ready"] == true
      assert a2["status"] == "known"
      assert a2["slack_activity_seen"] == true

      put_mock(
        :slack_activity,
        project.salix_group_id,
        {:ok, %{"status" => "unknown", "seen" => false, "source" => "router_user_chat_truncated"}}
      )

      a3_proj = OnboardingStatus.project_org(org)
      assert a3_proj["milestones"]["first_activity_seen"]["ready"] == false
      assert a3_proj["milestones"]["first_activity_seen"]["status"] == "unknown"
      assert a3_proj["milestones"]["first_activity_seen"]["slack_activity_seen"] == nil
      assert a3_proj["waiting_on"] == "unknown"
      assert a3_proj["next_action"] == "retry_status_check"
    end

    test "P2-1: batch projection uses O(1) SQL queries (1 org vs 6 orgs), matches Billing.org_billing_summary, and caps concurrency <= 5" do
      uniq = Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))

      {:ok, owner} =
        Accounts.create_user(%{"email" => "scale-#{uniq}@example.com", "name" => "S"})

      orgs =
        for i <- 1..6 do
          {:ok, org} =
            Orgs.create_org(
              %{"name" => "Scale #{i}", "slug" => "scale-#{i}-#{uniq}"},
              billing_tier: :self_serve
            )

          {:ok, _} = Memberships.put_org_member(org.id, owner.id, "owner")
          issue_grant(org, owner.id, grant_credits: i * 100)
          issue_grant(org, owner.id, grant_credits: 50)

          {:ok, p1} =
            Projects.create_project(org.id, %{"name" => "S1", "slug" => "s1-#{i}"},
              creator_user_id: owner.id
            )

          {:ok, _p2} =
            Projects.create_project(org.id, %{"name" => "S2", "slug" => "s2-#{i}"},
              creator_user_id: owner.id
            )

          put_mock(:slack_connects, p1.salix_group_id, {:ok, [complete_slack_connect("cn_#{i}")]})

          put_mock(
            :coverage_connections,
            p1.salix_group_id,
            {:ok,
             %{
               "cn_#{i}" => %{provider: "slack", count: 1, state: "synced"}
             }}
          )

          put_mock(
            :slack_activity,
            p1.salix_group_id,
            {:ok, %{"status" => "known", "seen" => true, "source" => "router_status_window"}}
          )

          org
        end

      # 1. SQL query count for 1 org vs 6 orgs must be O(1) (no linear scaling)
      {[single_res], q1} = count_sql_queries(fn -> OnboardingStatus.project_orgs([hd(orgs)]) end)
      {six_res, q6} = count_sql_queries(fn -> OnboardingStatus.project_orgs(orgs) end)

      assert length(six_res) == 6
      assert q6 <= q1 + 2, "expected O(1) batched SQL queries, got q1=#{q1}, q6=#{q6}"

      # 2. Batched billing summary matches single-org Billing.org_billing_summary/1 for every org
      Enum.zip(orgs, six_res)
      |> Enum.each(fn {org, proj} ->
        {:ok, single_billing} = Billing.org_billing_summary(org.id)
        m = proj["milestones"]["org_and_billing_ready"]
        assert m["current_credits"] == single_billing.current_credits
        assert m["entitlement_mode"] == single_billing.entitlement_mode
        assert m["ready"] == true
      end)

      assert single_res["org"]["slug"] == hd(orgs).slug

      # 3. Bounded remote concurrency <= 5 across 6 orgs (deterministic barrier, zero sleep)
      parent = self()
      in_flight_ref = :atomics.new(1, [])
      max_ref = :atomics.new(1, [])

      :persistent_term.put(
        {OnboardingCLISalixClient, :concurrency_gate},
        {parent, in_flight_ref, max_ref}
      )

      {worker_pid, worker_ref} =
        spawn_monitor(fn ->
          res = OnboardingStatus.project_orgs(orgs)
          send(parent, {:batch_done, res})
        end)

      # Wait for first chunk of 5 orgs to enter
      first_five =
        for _ <- 1..5 do
          receive do
            {:entered, _gid, pid} -> pid
          end
        end

      # No 6th org should have entered before the first chunk finishes
      assert :atomics.get(max_ref, 1) == 5
      Enum.each(first_five, &send(&1, :release))

      # Now the 6th org enters
      receive do
        {:entered, _gid, pid6} -> send(pid6, :release)
      end

      receive do
        {:batch_done, res} -> assert length(res) == 6
      end

      receive do
        {:DOWN, ^worker_ref, :process, ^worker_pid, _} -> :ok
      end

      assert :atomics.get(max_ref, 1) <= 5
    end

    test "P1-7: batch projection enforces shared total deadline with slow dependency and never blames customer" do
      uniq = Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))
      {:ok, fast_org} = Orgs.create_org(%{"name" => "Fast", "slug" => "fast-#{uniq}"})
      {:ok, slow_org} = Orgs.create_org(%{"name" => "Slow", "slug" => "slow-#{uniq}"})

      {:ok, owner} =
        Accounts.create_user(%{"email" => "batch-#{uniq}@example.com", "name" => "B"})

      issue_grant(fast_org, owner.id, grant_credits: 500)
      issue_grant(slow_org, owner.id, grant_credits: 500)

      {:ok, fast_proj} =
        Projects.create_project(fast_org.id, %{"name" => "FastS", "slug" => "fasts"})

      {:ok, slow_proj} =
        Projects.create_project(slow_org.id, %{"name" => "SlowS", "slug" => "slows"})

      put_mock(
        :slack_connects,
        fast_proj.salix_group_id,
        {:ok, [complete_slack_connect("cn_fast")]}
      )

      put_mock(
        :coverage_connections,
        fast_proj.salix_group_id,
        {:ok,
         %{
           "cn_fast" => %{provider: "slack", count: 1, state: "synced"}
         }}
      )

      put_mock(
        :slack_activity,
        fast_proj.salix_group_id,
        {:ok, %{"status" => "known", "seen" => true, "source" => "router_status_window"}}
      )

      put_mock(:block_forever, slow_proj.salix_group_id, true)

      results = OnboardingStatus.project_orgs([fast_org, slow_org], budget_ms: 80)

      assert length(results) == 2

      [fast_res, slow_res] = results
      assert fast_res["waiting_on"] == "ready"
      assert slow_res["waiting_on"] == "unknown"
      assert slow_res["milestones"]["slack_app_configured"]["status"] == "unknown"
      assert slow_res["milestones"]["bot_joined_channel"]["status"] == "unknown"
      assert slow_res["milestones"]["bot_joined_channel"]["channel_count"] == nil
      assert slow_res["next_action"] == "retry_status_check"
    end
  end
end
