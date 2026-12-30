defmodule BridgeForTeamsWeb.DashboardAPITeamOnboardingTest do
  @moduledoc """
  Slimmed `/onboarding/team` API regression tests covering:
  - Strictly read-only `GET /dashboard/api/v1/orgs/:org/onboarding/team` (zero writes
    including zero `ObservabilityEvent` and `ReconcileOutbox` writes under `:timeout`
    and `:unavailable`)
  - Exact response keys (zero dead fields)
  - Default 5s absolute deadline covering both connects and `slack_manifest_create_url`
    with zero diagnostic/outbox side effects (P1-3)
  - Single read-only Slack connects fetch + consistent `oauth_bot_scopes` / multi-connect selection
  - `:group_not_ready` propagation to `default_swarm_ready.remote_ready == false` (P2-4)
  - Visibility & billing redaction matrix (member without grant, strict-governance admin,
    member with grant, owner, cross-tenant 404)
  - Safe `OrgBillingControls.get/1` degradation (no pool & billing error)
  - Explicit idempotent `POST /ensure-swarm` (unified permission predicate, `cxo` slug
    coexistence, Chinese display name with ASCII org slug, concurrent requests)
  """
  use BridgeForTeamsWeb.DashboardCase, async: false

  import Ecto.Query

  alias BridgeForTeams.{
    Accounts,
    Billing,
    Memberships,
    OnboardingStatus,
    Orgs,
    Projects,
    Repo
  }

  alias BridgeForTeams.Schema.{
    ObservabilityEvent,
    Organization,
    Project,
    ReconcileOutbox,
    UserOnboarding
  }

  alias BridgeForTeamsWeb.DashboardTeamOnboarding

  defmodule TeamOnboardingSalixClient do
    use BridgeForTeams.TestSupport.CanonicalAgentClient

    @moduledoc false

    def slack_manifest(app_name) do
      if :persistent_term.get({__MODULE__, :block_manifest}, false) do
        receive do
          :never_sent -> :ok
        end
      end

      %{
        "redirect_url" => "https://salix.example.test/v1/im/slack/oauth/callback",
        "events_url" => "https://salix.example.test/v1/im/slack/events",
        "interactions_url" => "https://salix.example.test/v1/im/slack/interactions",
        "manifest" => %{
          "display_information" => %{"name" => app_name},
          "oauth_config" => %{
            "scopes" => %{"bot" => OnboardingStatus.required_slack_bot_scopes()}
          }
        }
      }
    end

    def list_group_im_connects(group_id, "slack") do
      increment_counter({__MODULE__, :im_connects_calls, group_id})
      maybe_block(group_id)
      :persistent_term.get({__MODULE__, :slack_connects, group_id}, {:ok, []})
    end

    def list_group_im_connects(_group_id, _provider), do: {:ok, []}

    def group_coverage(_tenant_id, :connections, [group_id]) do
      increment_counter({__MODULE__, :coverage_calls, group_id})
      maybe_block(group_id)
      :persistent_term.get({__MODULE__, :coverage_connections, group_id}, {:ok, %{}})
    end

    def group_coverage(_tenant_id, _op, _args), do: {:ok, %{}}

    def slack_activity_status(group_id, _connect_id, _opts) do
      increment_counter({__MODULE__, :activity_calls, group_id})
      maybe_block(group_id)

      :persistent_term.get(
        {__MODULE__, :slack_activity, group_id},
        {:ok, %{"status" => "known", "seen" => false, "source" => "none"}}
      )
    end

    def list_group_oauth_bindings(group_id) do
      increment_counter({__MODULE__, :oauth_calls, group_id})
      maybe_block(group_id)
      :persistent_term.get({__MODULE__, :oauth_bindings, group_id}, [])
    end

    def list_oauth_providers(_tenant_id), do: {:ok, []}

    defp maybe_block(group_id) do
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

  defmodule FailingBillingRepo do
    @moduledoc false
    def query!(_sql, _params, _opts \\ []), do: raise("simulated billing db unavailable")
  end

  setup do
    prev_client = SystemsRuntime.get_env(:bridge_for_teams_core, :salix_client)
    prev_billing_repo = SystemsRuntime.get_env(:billing_core, :repo)
    SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, TeamOnboardingSalixClient)

    on_exit(fn ->
      :persistent_term.erase({TeamOnboardingSalixClient, :block_manifest})

      if prev_client do
        SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, prev_client)
      else
        SystemsRuntime.delete_env(:bridge_for_teams_core, :salix_client)
      end

      if prev_billing_repo do
        SystemsRuntime.put_env(:billing_core, :repo, prev_billing_repo)
      else
        SystemsRuntime.delete_env(:billing_core, :repo)
      end
    end)

    :ok
  end

  defp put_mock(kind, group_id, val) do
    key = {TeamOnboardingSalixClient, kind, group_id}
    :persistent_term.put(key, val)
    on_exit(fn -> :persistent_term.erase(key) end)
  end

  defp track_calls(kind, group_id) do
    key = {TeamOnboardingSalixClient, kind, group_id}
    ref = :atomics.new(1, [])
    :persistent_term.put(key, ref)
    on_exit(fn -> :persistent_term.erase(key) end)
    ref
  end

  defp create_org_and_user(role, name \\ "Acme Onboarding", slug \\ nil) do
    uniq = Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))
    slug = slug || "acme-onb-#{uniq}"
    {:ok, org} = Orgs.create_org(%{"name" => name, "slug" => slug})

    {:ok, user} =
      Accounts.create_user(%{
        "email" => "user-#{uniq}@example.com",
        "name" => "User #{uniq}"
      })

    {:ok, _membership} = Memberships.put_org_member(org.id, user.id, role)
    {org, user}
  end

  defp provision_credits(org, operator_id, credits) do
    uniq = Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))
    now = SystemsClock.utc_now() |> DateTime.truncate(:second)
    pkg_code = "team_onb_pkg_#{uniq}"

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
        grant_credits: credits,
        grant_period: "current_period",
        currency: "usd",
        amount_minor: 0,
        usage_policy: %{},
        effective_at: ~U[2026-06-01 00:00:00Z],
        status: "active"
      })

    {:ok, _grant} =
      Billing.issue_manual_contract_grant(org.id, %{
        package_code: pkg_code,
        package_version: "2026-06",
        valid_from: DateTime.add(now, -60, :second),
        expires_at: DateTime.add(now, 86_400, :second),
        idempotency_key: "team-onb-grant-#{uniq}",
        source_id: "manual-#{uniq}",
        source_event_id: "manual-evt-#{uniq}",
        operator: %{id: "op_#{operator_id}", reason: "test_grant"}
      })
  end

  describe "GET /dashboard/api/v1/orgs/:org/onboarding/team (strictly read-only & exact keys)" do
    test "returns exact keys, zero writes, and safe no_pool billing controls", %{conn: conn} do
      {org, owner} = create_org_and_user("owner")
      conn = log_in_user(conn, owner)

      before_onb =
        Repo.aggregate(from(u in UserOnboarding, where: u.user_id == ^owner.id), :count)

      before_events =
        Repo.aggregate(from(e in ObservabilityEvent, where: e.org_id == ^org.id), :count)

      before_outbox = Repo.aggregate(ReconcileOutbox, :count)

      resp =
        conn
        |> get("/dashboard/api/v1/orgs/#{org.slug}/onboarding/team")
        |> json_response(200)

      assert resp["ok"] == true
      data = resp["data"]

      assert MapSet.new(Map.keys(data)) ==
               MapSet.new(~w(
                 org
                 project
                 can_create_project
                 billing
                 slack
                 milestones
                 blocked_stage
                 waiting_on
                 next_action
               ))

      assert data["org"]["slug"] == org.slug
      assert data["project"] == nil
      assert data["can_create_project"] == true
      assert data["slack"]["status"] == "not_connected"
      assert data["slack"]["bot_name"] == nil
      assert data["billing"]["controls_status"] == "no_pool"
      assert data["billing"]["daily_spend_cap_credits"] == nil
      assert data["milestones"]["default_swarm_ready"]["ready"] == false
      assert data["milestones"]["default_swarm_ready"]["remote_ready"] == false
      assert data["milestones"]["tool_or_monoid_connected"]["composio_connected"] == nil
      assert data["milestones"]["tool_or_monoid_connected"]["monoid_bound"] == false
      assert data["milestones"]["tool_or_monoid_connected"]["monoid_connected"] == false

      assert Repo.aggregate(from(p in Project, where: p.org_id == ^org.id), :count) == 0

      assert Repo.aggregate(from(u in UserOnboarding, where: u.user_id == ^owner.id), :count) ==
               before_onb

      assert Repo.aggregate(from(e in ObservabilityEvent, where: e.org_id == ^org.id), :count) ==
               before_events

      assert Repo.aggregate(ReconcileOutbox, :count) == before_outbox
    end

    test "resolves slack.bot_name with app_name priority, bot_username fallback, and nil when absent",
         %{conn: conn} do
      {org, owner} = create_org_and_user("owner")
      provision_credits(org, owner.id, 1000)

      {:ok, project} =
        Projects.create_project(org.id, %{"name" => "Core", "slug" => "core"},
          creator_user_id: owner.id
        )

      conn = log_in_user(conn, owner)

      # 1. app_name takes priority over bot_username
      put_mock(
        :slack_connects,
        project.salix_group_id,
        {:ok,
         [
           %{
             "connect_id" => "cn_1",
             "app_id" => "A_1",
             "app_name" => "Northstar AI",
             "bot_username" => "northstar_bot",
             "oauth_completed_at" => 1_782_000_000,
             "disabled_at" => nil,
             "oauth_bot_scopes" => %{
               "status" => "known",
               "scopes" => OnboardingStatus.required_slack_bot_scopes()
             }
           }
         ]}
      )

      resp1 =
        conn
        |> get("/dashboard/api/v1/orgs/#{org.slug}/onboarding/team")
        |> json_response(200)

      assert resp1["data"]["slack"]["bot_name"] == "Northstar AI"

      # 2. Falls back to bot_username when app_name is blank
      put_mock(
        :slack_connects,
        project.salix_group_id,
        {:ok,
         [
           %{
             "connect_id" => "cn_1",
             "app_id" => "A_1",
             "app_name" => "   ",
             "bot_username" => "northstar_bot",
             "oauth_completed_at" => 1_782_000_000,
             "disabled_at" => nil,
             "oauth_bot_scopes" => %{
               "status" => "known",
               "scopes" => OnboardingStatus.required_slack_bot_scopes()
             }
           }
         ]}
      )

      resp2 =
        conn
        |> get("/dashboard/api/v1/orgs/#{org.slug}/onboarding/team")
        |> json_response(200)

      assert resp2["data"]["slack"]["bot_name"] == "northstar_bot"

      # 3. Returns nil when both app_name and bot_username are absent/blank
      put_mock(
        :slack_connects,
        project.salix_group_id,
        {:ok,
         [
           %{
             "connect_id" => "cn_1",
             "app_id" => "A_1",
             "app_name" => nil,
             "bot_username" => "",
             "oauth_completed_at" => 1_782_000_000,
             "disabled_at" => nil,
             "oauth_bot_scopes" => %{
               "status" => "known",
               "scopes" => OnboardingStatus.required_slack_bot_scopes()
             }
           }
         ]}
      )

      resp3 =
        conn
        |> get("/dashboard/api/v1/orgs/#{org.slug}/onboarding/team")
        |> json_response(200)

      assert resp3["data"]["slack"]["bot_name"] == nil
    end

    test "degrades gracefully when OrgBillingControls query fails instead of returning 500", %{
      conn: conn
    } do
      {org, owner} = create_org_and_user("owner")
      conn = log_in_user(conn, owner)

      SystemsRuntime.put_env(:billing_core, :repo, FailingBillingRepo)

      resp =
        conn
        |> get("/dashboard/api/v1/orgs/#{org.slug}/onboarding/team")
        |> json_response(200)

      assert resp["ok"] == true
      assert resp["data"]["billing"]["controls_status"] == "unavailable"
      assert resp["data"]["billing"]["daily_spend_cap_credits"] == nil
    end

    test "performs zero ObservabilityEvent / Outbox / Project writes on :timeout and :unavailable",
         %{conn: conn} do
      {org, owner} = create_org_and_user("owner")
      provision_credits(org, owner.id, 1000)

      {:ok, project} =
        Projects.create_project(org.id, %{"name" => "Core", "slug" => "core"},
          creator_user_id: owner.id
        )

      put_mock(
        :slack_connects,
        project.salix_group_id,
        {:ok,
         [
           %{
             "connect_id" => "cn_ok",
             "app_id" => "A_OK",
             "oauth_completed_at" => 1_782_000_000,
             "disabled_at" => nil,
             "oauth_bot_scopes" => %{
               "status" => "known",
               "scopes" => OnboardingStatus.required_slack_bot_scopes()
             }
           }
         ]}
      )

      put_mock(
        :coverage_connections,
        project.salix_group_id,
        {:ok,
         %{
           "cn_ok" => %{provider: "slack", count: 2, state: "synced"}
         }}
      )

      conn = log_in_user(conn, owner)

      for err <- [:timeout, :unavailable] do
        put_mock(:oauth_bindings, project.salix_group_id, {:error, err})
        put_mock(:slack_activity, project.salix_group_id, {:error, err})

        before_events =
          Repo.aggregate(from(e in ObservabilityEvent, where: e.org_id == ^org.id), :count)

        before_outbox = Repo.aggregate(ReconcileOutbox, :count)
        before_projects = Repo.aggregate(from(p in Project, where: p.org_id == ^org.id), :count)

        resp =
          conn
          |> get("/dashboard/api/v1/orgs/#{org.slug}/onboarding/team")
          |> json_response(200)

        data = resp["data"]
        assert data["milestones"]["first_activity_seen"]["status"] == "unknown"
        assert data["milestones"]["first_activity_seen"]["slack_activity_seen"] == nil
        assert data["milestones"]["tool_or_monoid_connected"]["status"] == "unknown"
        assert data["milestones"]["tool_or_monoid_connected"]["composio_connected"] == nil
        assert data["waiting_on"] == "unknown"
        assert data["next_action"] == "retry_status_check"

        assert Repo.aggregate(from(e in ObservabilityEvent, where: e.org_id == ^org.id), :count) ==
                 before_events

        assert Repo.aggregate(ReconcileOutbox, :count) == before_outbox

        assert Repo.aggregate(from(p in Project, where: p.org_id == ^org.id), :count) ==
                 before_projects
      end
    end

    test "P1-3: enforces default 5s deadline on blocking connects and manifest_create_url without budget override",
         %{conn: conn} do
      {org, owner} = create_org_and_user("owner")
      provision_credits(org, owner.id, 1000)

      {:ok, project} =
        Projects.create_project(org.id, %{"name" => "Core", "slug" => "core"},
          creator_user_id: owner.id
        )

      conn = log_in_user(conn, owner)

      # Case 1: connects & manifest both block -> bounded 200 within default 5s budget,
      # manifest_create_url degraded to nil, status="unknown", zero diagnostic/outbox writes.
      put_mock(:block_forever, project.salix_group_id, true)
      :persistent_term.put({TeamOnboardingSalixClient, :block_manifest}, true)

      before_events =
        Repo.aggregate(from(e in ObservabilityEvent, where: e.org_id == ^org.id), :count)

      before_outbox = Repo.aggregate(ReconcileOutbox, :count)
      t0 = SystemsClock.monotonic_time(:millisecond)

      resp =
        conn
        |> get("/dashboard/api/v1/orgs/#{org.slug}/onboarding/team")
        |> json_response(200)

      elapsed_ms = SystemsClock.monotonic_time(:millisecond) - t0
      assert elapsed_ms < 10_000

      data = resp["data"]
      assert data["slack"]["manifest_create_url"] == nil
      assert data["billing"]["controls_status"] == "unavailable"
      assert data["milestones"]["default_swarm_ready"]["ready"] == false
      assert data["milestones"]["default_swarm_ready"]["status"] == "unknown"
      assert data["milestones"]["default_swarm_ready"]["remote_ready"] == nil
      assert data["milestones"]["slack_app_configured"]["status"] == "unknown"
      assert data["milestones"]["bot_joined_channel"]["status"] == "unknown"
      assert data["milestones"]["bot_joined_channel"]["channel_count"] == nil
      assert data["waiting_on"] == "unknown"
      assert data["next_action"] == "retry_status_check"

      assert Repo.aggregate(from(e in ObservabilityEvent, where: e.org_id == ^org.id), :count) ==
               before_events

      assert Repo.aggregate(ReconcileOutbox, :count) == before_outbox

      # Case 2: connects fast, ONLY slack_manifest blocks -> bounded 200,
      # manifest_create_url == nil, while connects/swarm stay ready & known.
      put_mock(:block_forever, project.salix_group_id, false)

      put_mock(
        :slack_connects,
        project.salix_group_id,
        {:ok,
         [
           %{
             "connect_id" => "cn_fast",
             "app_id" => "A_FAST",
             "oauth_completed_at" => 1_782_000_000,
             "disabled_at" => nil,
             "oauth_bot_scopes" => %{
               "status" => "known",
               "scopes" => OnboardingStatus.required_slack_bot_scopes()
             }
           }
         ]}
      )

      t1 = SystemsClock.monotonic_time(:millisecond)

      resp2 =
        conn
        |> get("/dashboard/api/v1/orgs/#{org.slug}/onboarding/team")
        |> json_response(200)

      assert SystemsClock.monotonic_time(:millisecond) - t1 < 10_000
      d2 = resp2["data"]
      assert d2["slack"]["manifest_create_url"] == nil
      assert d2["slack"]["installed"] == true
      assert d2["milestones"]["default_swarm_ready"]["ready"] == true
      assert d2["milestones"]["default_swarm_ready"]["remote_ready"] == true

      # Case 3: already-exhausted absolute deadline_ms skips SQL & OrgBillingControls cleanly
      expired_deadline = SystemsClock.monotonic_time(:millisecond) - 1

      assert {:ok, d3} =
               DashboardTeamOnboarding.show(org, owner, "owner", deadline_ms: expired_deadline)

      assert d3["billing"]["controls_status"] == "unavailable"
      assert d3["milestones"]["org_and_billing_ready"]["status"] == "unknown"
      assert d3["milestones"]["default_swarm_ready"]["status"] == "unknown"
      assert d3["milestones"]["default_swarm_ready"]["remote_ready"] == nil
      assert d3["waiting_on"] == "unknown"
    end

    test "P2-4: propagates :group_not_ready to default_swarm_ready.remote_ready == false and flips to true once ready",
         %{conn: conn} do
      {org, owner} = create_org_and_user("owner")
      provision_credits(org, owner.id, 1000)

      {:ok, project} =
        Projects.create_project(org.id, %{"name" => "Core", "slug" => "core"},
          creator_user_id: owner.id
        )

      put_mock(:slack_connects, project.salix_group_id, {:error, :group_not_ready})

      conn = log_in_user(conn, owner)

      resp1 =
        conn
        |> get("/dashboard/api/v1/orgs/#{org.slug}/onboarding/team")
        |> json_response(200)

      d1 = resp1["data"]
      assert d1["milestones"]["default_swarm_ready"]["ready"] == false
      assert d1["milestones"]["default_swarm_ready"]["status"] == "unknown"
      assert d1["milestones"]["default_swarm_ready"]["remote_ready"] == false
      assert d1["waiting_on"] == "unknown"
      assert d1["next_action"] == "retry_status_check"

      put_mock(:slack_connects, project.salix_group_id, {:ok, []})

      resp2 =
        conn
        |> get("/dashboard/api/v1/orgs/#{org.slug}/onboarding/team")
        |> json_response(200)

      d2 = resp2["data"]
      assert d2["milestones"]["default_swarm_ready"]["ready"] == true
      assert d2["milestones"]["default_swarm_ready"]["status"] == "known"
      assert d2["milestones"]["default_swarm_ready"]["remote_ready"] == true
    end

    test "queries Slack connects only once and unifies scope evaluation across multiple connects",
         %{conn: conn} do
      {org, owner} = create_org_and_user("owner")
      provision_credits(org, owner.id, 1000)

      {:ok, project} =
        Projects.create_project(org.id, %{"name" => "Core", "slug" => "core"},
          creator_user_id: owner.id
        )

      im_calls = track_calls(:im_connects_calls, project.salix_group_id)

      # First connect disabled, second missing scopes, third complete -> must pick third!
      put_mock(
        :slack_connects,
        project.salix_group_id,
        {:ok,
         [
           %{
             "connect_id" => "cn_disabled",
             "app_id" => "A_DIS",
             "oauth_completed_at" => 1_782_000_000,
             "disabled_at" => 1_782_000_100,
             "oauth_bot_scopes" => %{
               "status" => "known",
               "scopes" => OnboardingStatus.required_slack_bot_scopes()
             }
           },
           %{
             "connect_id" => "cn_partial",
             "app_id" => "A_PART",
             "oauth_completed_at" => 1_782_000_000,
             "disabled_at" => nil,
             "oauth_bot_scopes" => %{"status" => "known", "scopes" => ["app_mentions:read"]}
           },
           %{
             "connect_id" => "cn_complete",
             "app_id" => "A_FULL",
             "workspace_name" => "Acme Slack",
             "oauth_completed_at" => 1_782_000_000,
             "disabled_at" => nil,
             "oauth_bot_scopes" => %{
               "status" => "known",
               "scopes" => OnboardingStatus.required_slack_bot_scopes()
             }
           }
         ]}
      )

      put_mock(
        :coverage_connections,
        project.salix_group_id,
        {:ok,
         %{
           "cn_complete" => %{provider: "slack", count: 2, state: "synced"}
         }}
      )

      conn = log_in_user(conn, owner)

      resp =
        conn
        |> get("/dashboard/api/v1/orgs/#{org.slug}/onboarding/team")
        |> json_response(200)

      data = resp["data"]
      assert :atomics.get(im_calls, 1) == 1
      assert data["slack"]["connect_id"] == "cn_complete"
      assert data["slack"]["installed"] == true
      assert data["slack"]["missing_scopes"] == []
      assert data["milestones"]["slack_app_configured"]["connect_id"] == "cn_complete"
      assert data["milestones"]["slack_oauth_installed"]["ready"] == true
      assert data["milestones"]["bot_joined_channel"]["channel_count"] == 2
      assert data["blocked_stage"] == "first_activity_seen"
      assert data["next_action"] == "open_org"
    end

    test "enforces visibility & billing redaction across member, strict admin, and cross-tenant",
         %{
           conn: conn
         } do
      {org, owner} = create_org_and_user("owner")
      {other_org, _other_owner} = create_org_and_user("owner", "Other Co")
      provision_credits(org, owner.id, 1000)

      {:ok, project} =
        Projects.create_project(org.id, %{"name" => "Secret Swarm", "slug" => "secret-swarm"},
          creator_user_id: owner.id
        )

      uniq = Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))

      {:ok, member} =
        Accounts.create_user(%{"email" => "mem-#{uniq}@example.com", "name" => "Mem"})

      {:ok, admin} =
        Accounts.create_user(%{"email" => "adm-#{uniq}@example.com", "name" => "Adm"})

      {:ok, _} = Memberships.put_org_member(org.id, member.id, "member")
      {:ok, _} = Memberships.put_org_member(org.id, admin.id, "admin")

      im_calls = track_calls(:im_connects_calls, project.salix_group_id)

      # 1. Member without project grant: sees project=nil, ZERO Salix calls, billing amounts hidden
      member_resp =
        conn
        |> log_in_user(member)
        |> get("/dashboard/api/v1/orgs/#{org.slug}/onboarding/team")
        |> json_response(200)

      assert member_resp["data"]["project"] == nil
      assert :atomics.get(im_calls, 1) == 0
      refute Map.has_key?(member_resp["data"]["billing"], "current_credits")
      refute Map.has_key?(member_resp["data"]["billing"], "daily_spend_cap_credits")

      refute Map.has_key?(
               member_resp["data"]["milestones"]["org_and_billing_ready"],
               "current_credits"
             )

      # 2. Strict-governance admin without project grant: sees project=nil, ZERO Salix calls,
      #    can_create_project=false (matches POST 403), billing amounts visible
      Repo.update_all(
        from(o in Organization, where: o.id == ^org.id),
        set: [strict_swarm_governance: true]
      )

      strict_admin_resp =
        conn
        |> log_in_user(admin)
        |> get("/dashboard/api/v1/orgs/#{org.slug}/onboarding/team")
        |> json_response(200)

      assert strict_admin_resp["data"]["project"] == nil
      assert strict_admin_resp["data"]["can_create_project"] == false
      assert :atomics.get(im_calls, 1) == 0
      assert strict_admin_resp["data"]["billing"]["current_credits"] == 1000

      strict_admin_post =
        conn
        |> log_in_user(admin)
        |> post("/dashboard/api/v1/orgs/#{org.slug}/onboarding/team/ensure-swarm")
        |> json_response(403)

      assert strict_admin_post["ok"] == false

      # 3. Member WITH project grant: sees project, billing amounts STILL hidden
      {:ok, _} = Memberships.put_project_member(project.id, member.id, "user")

      granted_member_resp =
        conn
        |> log_in_user(member)
        |> get("/dashboard/api/v1/orgs/#{org.slug}/onboarding/team")
        |> json_response(200)

      assert granted_member_resp["data"]["project"]["id"] == project.id
      assert :atomics.get(im_calls, 1) == 1
      refute Map.has_key?(granted_member_resp["data"]["billing"], "current_credits")

      # 4. Cross-tenant org returns 404
      cross_resp =
        conn
        |> log_in_user(member)
        |> get("/dashboard/api/v1/orgs/#{other_org.slug}/onboarding/team")
        |> json_response(404)

      assert cross_resp["ok"] == false
    end
  end

  describe "POST /dashboard/api/v1/orgs/:org/onboarding/team/ensure-swarm" do
    test "creates default Swarm for Chinese display name with ASCII org slug and handles cxo slug collision",
         %{conn: conn} do
      uniq = Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))
      org_slug = "xingchen-#{uniq}"
      {org, owner} = create_org_and_user("owner", "星辰科技", org_slug)

      # Pre-occupy org_slug with a restricted `cxo` project so ensure-swarm must pick fallback slug
      {:ok, cxo_project} =
        Projects.create_project(org.id, %{"name" => "CXO", "slug" => org_slug},
          creator_user_id: owner.id,
          kind: "cxo"
        )

      conn = log_in_user(conn, owner)

      first =
        conn
        |> post("/dashboard/api/v1/orgs/#{org.slug}/onboarding/team/ensure-swarm")
        |> json_response(200)

      assert first["ok"] == true
      assert first["data"]["created"] == true
      assert first["data"]["project"]["id"] != cxo_project.id
      assert first["data"]["project"]["name"] == "星辰科技"
      assert first["data"]["project"]["slug"] == "#{org_slug}-swarm"

      second =
        conn
        |> post("/dashboard/api/v1/orgs/#{org.slug}/onboarding/team/ensure-swarm")
        |> json_response(200)

      assert second["ok"] == true
      assert second["data"]["created"] == false
      assert second["data"]["project"]["id"] == first["data"]["project"]["id"]

      assert Repo.aggregate(
               from(p in Project, where: p.org_id == ^org.id and p.kind == "standard"),
               :count
             ) == 1
    end

    test "two concurrent ensure-swarm calls create exactly one standard project and return the same ID" do
      {org, owner} = create_org_and_user("owner", "Concurrent Co")

      parent = self()

      run_async = fn tag ->
        spawn_monitor(fn ->
          send(
            parent,
            {:ensure_result, tag, DashboardTeamOnboarding.ensure_swarm(org, owner, "owner")}
          )
        end)
      end

      {pid1, ref1} = run_async.(:first)
      {pid2, ref2} = run_async.(:second)

      r1 =
        receive do
          {:ensure_result, :first, res} -> res
        end

      r2 =
        receive do
          {:ensure_result, :second, res} -> res
        end

      receive do
        {:DOWN, ^ref1, :process, ^pid1, _} -> :ok
      end

      receive do
        {:DOWN, ^ref2, :process, ^pid2, _} -> :ok
      end

      results = [r1, r2]

      assert Enum.all?(results, &match?({:ok, %{"project" => %{"id" => _}}}, &1))

      ids = Enum.map(results, fn {:ok, %{"project" => %{"id" => id}}} -> id end) |> Enum.uniq()
      assert length(ids) == 1

      created_flags = Enum.map(results, fn {:ok, %{"created" => c}} -> c end) |> Enum.sort()
      assert created_flags == [false, true]

      assert Repo.aggregate(
               from(p in Project, where: p.org_id == ^org.id and p.kind == "standard"),
               :count
             ) == 1
    end

    test "rejects regular member with 403", %{conn: conn} do
      {org, _owner} = create_org_and_user("owner")
      uniq = Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))

      {:ok, member} =
        Accounts.create_user(%{"email" => "mem-#{uniq}@example.com", "name" => "Mem"})

      {:ok, _} = Memberships.put_org_member(org.id, member.id, "member")

      resp =
        conn
        |> log_in_user(member)
        |> post("/dashboard/api/v1/orgs/#{org.slug}/onboarding/team/ensure-swarm")
        |> json_response(403)

      assert resp["ok"] == false
      assert resp["error"]["code"] == "forbidden"
    end
  end
end
