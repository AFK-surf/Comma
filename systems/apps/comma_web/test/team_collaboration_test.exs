defmodule CommaWeb.TeamCollaborationTest do
  use Comma.DataCase, async: false

  @moduletag :capture_log

  alias BillingCore.{Credits, LLMMetering, RepoCharges, TeamWorkspacePools}
  alias CommaWeb.{AgentManagement, SalixClient}
  alias SalixAgent.CollaborationPolicy

  # Two catalog models a platform key serves: the org allows only the first.
  @allowed %{"kind" => "catalog", "model" => "gpt-5.2", "allow_paid" => false}
  @other %{"kind" => "catalog", "model" => "gpt-5.5", "allow_paid" => false}

  setup do
    unless SystemsRuntime.Proc.whereis(BillingCore.Repo), do: start_supervised!(BillingCore.Repo)
    billing_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(BillingCore.Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(billing_owner) end)

    if SystemsRuntime.Proc.whereis(SalixStore.S3.Fake),
      do: SalixStore.S3.Fake.reset(),
      else: start_supervised!(SalixStore.S3.Fake)

    SalixAgent.TestSupport.stop_all_agents()

    previous =
      for {app, key} <- [
            {:salix_store, :s3_backend},
            {:comma_core, :salix_client},
            {:salix_agent, :agent_management_ports}
          ],
          do: {app, key, SystemsRuntime.get_env(app, key)}

    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
    SystemsRuntime.put_env(:comma_core, :salix_client, CommaWeb.SalixClient)
    # What `CommaWeb.Application` installs, whatever an earlier suite left.
    SystemsRuntime.put_env(:salix_agent, :agent_management_ports, CommaWeb.AgentManagement)
    SalixAgent.TestSupport.configure_platform_models!()

    {:ok, key} =
      SalixAgent.AccountPool.create(SalixAgent.AccountPool.platform_tenant(), %{
        "credential_kind" => "provider_api_key",
        "source" => "openai",
        "api_key" => "sk-test-team-collab-0123456789"
      })

    on_exit(fn ->
      SalixAgent.TestSupport.stop_all_agents()

      SalixAgent.SubscriptionStore.query("DELETE FROM subscription_accounts WHERE id=$1", [
        key["id"]
      ])

      for {app, key, value} <- previous do
        if is_nil(value),
          do: SystemsRuntime.delete_env(app, key),
          else: SystemsRuntime.put_env(app, key, value)
      end
    end)

    :ok
  end

  test "a Team Workspace collaboration spends the host member cap and runs the org model policy" do
    org_id = "7c0d8f5e-1b1a-4c3e-9d55-0a1b2c3d4e01"
    shared_pool!(org_id, 1_000)
    policy = %{"allowed_models" => [@allowed], "default_task_model" => @allowed}

    assert {:ok, %{"tenant_id" => tenant_id}} =
             Salix.Control.Tenants.create(%{"name" => "Team", "product" => "cft"})

    host = provision_member!("team-host", org_id, tenant_id, policy, 300)
    other = provision_member!("team-other", org_id, tenant_id, policy, 400)
    member = other["owner_user_id"]
    host_id = host["id"]
    account = TeamWorkspacePools.member_billing_account_id(host_id)

    assert {:ok, %{"group_id" => group_id, "conversation_id" => task_id}} =
             SalixClient.create_collaborative_task(host, started(host, member, "team-1"))

    {:ok, group} = Salix.Control.Groups.get(group_id)
    owner = group["billing_owner"]

    assert %{
             "surface" => "comma",
             "product_owner_type" => "workspace",
             "product_owner_id" => ^host_id,
             "billing_account_id" => ^account,
             "home_group_id" => home_group_id
           } = owner

    assert home_group_id == host["default_group_id"]
    assert {:ok, ^host_id} = SalixClient.collaboration_group_workspace_id(group_id)

    assert {:ok, %{charged_credits: 300, pool_debit: 300, balance_after: 700}} =
             RepoCharges.charge_meter_event(meter_event(owner, "team-collab-1", 300))

    assert {:error, {:billing_unavailable, %{exhaustion_scope: :team_member_cap}}} =
             LLMMetering.before_llm_call(meter_event(owner, "exhausted-round", 1))

    exhausted = started(host, member, "exhausted")

    assert {:error, {:billing_unavailable, %{exhaustion_scope: :team_member_cap}}} =
             SalixClient.create_collaborative_task(host, exhausted)

    assert {:error, :not_found} =
             Salix.Control.Groups.get(preallocated_group_id(host, exhausted))

    assert {:ok, %{"group_id" => ^group_id, "conversation_id" => ^task_id}} =
             SalixClient.create_collaborative_task(host, started(host, member, "team-1"))

    assert {:ok, _} =
             BillingCore.OrgBillingControls.update(org_id, %{"daily_spend_cap_credits" => 300})

    assert {:error, {:billing_unavailable, %{exhaustion_scope: :org_spend_cap_exceeded}}} =
             SalixClient.create_collaborative_task(
               other,
               started(other, host["owner_user_id"], "org-capped")
             )

    assert {:ok, _} =
             BillingCore.OrgBillingControls.update(org_id, %{
               "daily_spend_cap_credits" => nil,
               "monthly_spend_cap_credits" => 300
             })

    assert {:error, {:billing_unavailable, %{cap_period: :monthly}}} =
             SalixClient.create_collaborative_task(
               other,
               started(other, host["owner_user_id"], "org-monthly-capped")
             )

    assert {:ok, _} =
             BillingCore.OrgBillingControls.update(org_id, %{"monthly_spend_cap_credits" => nil})

    assert :ok =
             TeamWorkspacePools.suspend_member_cap(%{
               org_id: org_id,
               workspace_id: host_id,
               bft_user_id: host["owner_user_id"],
               binding_id: host["owner_user_id"],
               binding_version: 2
             })

    assert {:error, {:billing_unavailable, %{reason: "account_inactive"}}} =
             SalixClient.create_collaborative_task(host, started(host, member, "paused"))

    assert {:ok, _} =
             SalixClient.create_collaborative_task(
               other,
               started(other, host["owner_user_id"], "other-member")
             )

    # Its Worker is the Team Collaborative Task Worker.
    {:ok, task} = SalixIM.Conversations.get_group_conversation_record(group_id, task_id)
    worker = task["task_worker_agent_id"]
    {:ok, worker_record} = SalixAgent.Control.get_record(worker)
    assert worker_record["purpose"] == CollaborationPolicy.team_purpose()
    assert CollaborationPolicy.policy_for_purpose(worker_record["purpose"]) == :team_restricted

    # It starts on the org's default Task model, and each round applies the
    # org's policy again: a model the org no longer allows gives way.
    {:ok, participants} =
      SalixIM.ConversationParticipantProjection.list_bounded(group_id, task_id)

    session = Enum.find(participants, &(&1["agent_id"] == worker))
    assert %{"model" => "gpt-5.2"} = session["payload"]["session_model"]

    scope = %{tenant_id: host["salix_tenant_id"], group_id: group_id}
    execution = %{role: "worker", source: :session, purpose: :execution}

    assert {:ok, %{"kind" => "platform", "tier" => "worker", "model" => "gpt-5.2"}} =
             AgentManagement.govern_model(scope, @allowed, execution)

    assert {:ok, %{"kind" => "platform", "model" => "gpt-5.2"}} =
             AgentManagement.govern_model(scope, @other, execution)

    {:ok, filter} = AgentManagement.model_filter(scope)
    assert filter.([%{"id" => "gpt-5.5", "served_by" => "subscription"}]) == []

    # Its real round runs the Team policy with no Workspace kind or org
    # grants, and offers nothing personal and no Mini App creation.
    {:ok, config} = SalixAgent.RoundConfig.build_runtime_session_config(worker, "worker", %{})
    disclosure = config.tool_disclosure
    assert disclosure["collaboration_policy"] == "team_restricted"
    assert is_nil(disclosure["workspace_kind"]) and is_nil(disclosure["org_id"])
    names = Enum.map(disclosure["tools"], & &1["name"])
    assert "fs.read_file" in names
    refute "im_api.internal.apps.create" in names

    refute Enum.any?(
             names,
             &String.starts_with?(&1, ~w(memory. drive. station. device. env. team_workspace.))
           )

    # The host's own command uses no GitHub account here: no repository or
    # Mini App sub-task, and no Mini App.
    host_ctx = host_command_context(group_id, task_id, host["owner_user_id"])

    for params <- [
          %{"repo" => %{"owner" => "acme", "name" => "site"}},
          %{"mini_app" => %{"app_id" => "app_1"}}
        ] do
      assert {:error, message} =
               SalixIM.Provider.call_api(worker, "internal", "internal.task.create", %{
                 "connect_id" => "internal",
                 "params" =>
                   Map.merge(
                     %{"content" => "Fix the site", "runs_on" => %{"kind" => "sandbox"}},
                     params
                   ),
                 "tool_context" => host_ctx
               })

      assert message =~ "GitHub"
    end

    assert {:error, _refused} =
             SalixIM.Provider.call_api(worker, "internal", "internal.apps.create", %{
               "connect_id" => "internal",
               "params" => %{"name" => "Trip Planner"},
               "tool_context" => host_ctx
             })

    Repo.update_all(from(w in Comma.Data.Workspace, where: w.id == ^host_id),
      set: [org_model_policy: %{"allowed_models" => [@other], "default_task_model" => @other}]
    )

    assert {:ok, %{"kind" => "platform", "model" => "gpt-5.5"}} =
             AgentManagement.govern_model(scope, @allowed, execution)

    # A suspended host Workspace also blocks model selection for an existing Task.
    Repo.update_all(from(w in Comma.Data.Workspace, where: w.id == ^host["id"]),
      set: [status: "suspended"]
    )

    assert {:error, :host_workspace_inactive} =
             AgentManagement.govern_model(scope, @allowed, execution)
  end

  test "a Team Workspace without a provisioned member cap cannot start a collaboration" do
    host = team_workspace!("team-nopool", "7c0d8f5e-1b1a-4c3e-9d55-0a1b2c3d4e02", %{})

    unprovisioned = started(host, "usr_team_collab_member", "no-cap")

    assert {:error, {:billing_unavailable, %{reason: "missing_account"}}} =
             SalixClient.create_collaborative_task(host, unprovisioned)

    assert {:error, :not_found} =
             Salix.Control.Groups.get(preallocated_group_id(host, unprovisioned))
  end

  test "a personal Workspace's Task together keeps its host's account, Worker and built-in model" do
    host = personal_workspace!("personal-host")

    assert {:ok, %{"group_id" => group_id, "conversation_id" => task_id}} =
             SalixClient.create_collaborative_task(
               host,
               started(host, "usr_team_collab_member", "personal-1")
             )

    {:ok, group} = Salix.Control.Groups.get(group_id)

    assert group["billing_owner"] == %{
             "surface" => "comma",
             "vm_profile_key" => "cf-standard-1",
             "product_owner_type" => "workspace",
             "product_owner_id" => host["id"],
             "billing_account_id" => host["billing_account_id"],
             "salix_tenant_id" => host["salix_tenant_id"],
             "salix_group_id" => group_id,
             "home_group_id" => host["default_group_id"],
             "router_agent_id" => nil,
             "charge_policy" => "platform_paid"
           }

    {:ok, task} = SalixIM.Conversations.get_group_conversation_record(group_id, task_id)
    worker = task["task_worker_agent_id"]
    {:ok, worker_record} = SalixAgent.Control.get_record(worker)
    assert worker_record["purpose"] == CollaborationPolicy.purpose()

    {:ok, participants} =
      SalixIM.ConversationParticipantProjection.list_bounded(group_id, task_id)

    session = Enum.find(participants, &(&1["agent_id"] == worker))
    assert session["payload"]["session_model"] == SalixIM.TaskModelSelection.builtin()
  end

  test "an existing organization-paid collaboration resolves its host and keeps its model policy" do
    org_id = "7c0d8f5e-1b1a-4c3e-9d55-0a1b2c3d4e03"
    host = team_workspace!("team-legacy", org_id, %{"allowed_models" => [@allowed]})
    group_id = SalixStore.Ids.new_group_id(host["salix_tenant_id"])

    assert {:ok, _group} =
             Salix.Control.Groups.create_preallocated(
               %{
                 "name" => "Task together",
                 "purpose" => "collaboration",
                 "hidden" => true,
                 "router_agent_id" => nil,
                 "billing_owner" => %{
                   "surface" => "bridge",
                   "product_owner_type" => "organization",
                   "product_owner_id" => org_id,
                   "billing_account_id" => TeamWorkspacePools.org_billing_account_id(org_id),
                   "host_workspace_id" => host["id"],
                   "salix_tenant_id" => host["salix_tenant_id"],
                   "salix_group_id" => group_id,
                   "home_group_id" => host["default_group_id"],
                   "router_agent_id" => nil,
                   "charge_policy" => "platform_paid"
                 }
               },
               host["salix_tenant_id"],
               group_id
             )

    host_id = host["id"]
    assert {:ok, ^host_id} = SalixClient.collaboration_group_workspace_id(group_id)

    scope = %{tenant_id: host["salix_tenant_id"], group_id: group_id}

    assert {:ok, %{"model" => "gpt-5.2"}} =
             AgentManagement.govern_model(scope, @other, %{role: "worker", source: :session})
  end

  # The tool context of a Worker round that the host's opening command woke.
  defp host_command_context(group_id, task_id, host_user_id) do
    {:ok, messages} = SalixIM.Conversations.list_group_conversation_messages(group_id, task_id)
    opening = Enum.find(messages, &(&1["user_id"] == host_user_id))
    assert get_in(opening, ["metadata", "task_command"]) == true

    %{
      "group_id" => group_id,
      "task_conversation_id" => task_id,
      "trusted_origin" => %{
        "provider" => "internal",
        "conversation_kind" => "agent_task",
        "conversation_id" => task_id,
        "message_id" => opening["message_id"]
      }
    }
  end

  defp started(host, member, request_id),
    do: %{
      "title" => "Plan the offsite",
      "content" => "Venue, budget and agenda",
      "client_request_id" => "comma-collaboration:#{host["owner_user_id"]}:#{request_id}",
      "owner_user_id" => host["owner_user_id"],
      "collaboration" => %{"host_user_id" => host["owner_user_id"], "members" => [member]}
    }

  defp preallocated_group_id(host, %{"client_request_id" => request_id}) do
    <<number::unsigned-64, _::binary>> =
      :crypto.hash(:sha256, "collaboration-group:" <> request_id)

    suffix = number |> rem(1_000_000_000_000_000_000) |> Integer.to_string()
    prefix = SalixStore.Ids.group_id_prefix_for_tenant!(host["salix_tenant_id"])
    prefix <> "9" <> String.pad_leading(suffix, 18, "0")
  end

  defp personal_workspace!(name) do
    {:ok, user} = Comma.Accounts.create_user(%{"email" => "#{name}-#{unique()}@example.com"})
    workspace = create_ready_workspace!(user["id"], %{"name" => name})
    :ok = CommaWeb.TestConvergence.workspace!(workspace["id"])
    CommaWeb.TestWorkers.with_default_worker!(workspace)
  end

  # A ready Workspace made a Team Workspace of `org_id`, billed to its member
  # account as Team Workspaces are.
  defp team_workspace!(name, org_id, policy) do
    workspace = personal_workspace!(name)
    member_account = TeamWorkspacePools.member_billing_account_id(workspace["id"])

    Repo.update_all(from(w in Comma.Data.Workspace, where: w.id == ^workspace["id"]),
      set: [
        kind: "team",
        org_id: org_id,
        org_model_policy: policy,
        billing_owner_id: member_account
      ]
    )

    {:ok, workspace} = Comma.Workspaces.get(workspace["id"])
    workspace
  end

  defp provision_member!(name, org_id, tenant_id, policy, cap) do
    {:ok, user} = Comma.Accounts.create_user(%{"email" => "#{name}-#{unique()}@example.com"})

    assert {:ok, workspace} =
             Comma.TeamWorkspaces.provision_for_member(%{
               org_id: org_id,
               org_name: "Team",
               org_salix_tenant_id: tenant_id,
               bft_user_id: user["id"],
               comma_user_id: user["id"],
               binding_id: user["id"],
               binding_version: 1,
               org_model_policy: policy,
               cap_credits: cap
             })

    :ok = CommaWeb.TestConvergence.workspace!(workspace["id"])
    {:ok, workspace} = Comma.Workspaces.get(workspace["id"])
    workspace
  end

  # The org's own account and its shared pool, as a CFT org with Team
  # Workspaces has them, with `credits` in the current window.
  defp shared_pool!(org_id, credits) do
    org_account = TeamWorkspacePools.org_billing_account_id(org_id)
    now = SystemsClock.utc_now() |> DateTime.truncate(:second)
    window_start = DateTime.add(now, -3600, :second)
    window_end = DateTime.add(now, 30 * 86_400, :second)

    :ok =
      BillingCore.Accounts.ensure_account(%{
        repo: BillingCore.Repo,
        billing_account_id: org_account,
        surface: "bridge",
        product_owner_type: "organization",
        product_owner_id: org_id
      })

    {:ok, pool} = TeamWorkspacePools.ensure_pool(org_id, org_account, repo: BillingCore.Repo)

    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      """
      INSERT INTO meter_pricing_catalog (
        id, resource_kind, provider, sku, component, meter_unit,
        usd_micros_per_unit, version, effective_at, inserted_at
      ) VALUES ('price_team_collab_llm', 'llm', 'test_provider', 'test_sku', 'input', 'token',
        1, 1, '2026-01-01T00:00:00Z', now())
      ON CONFLICT DO NOTHING
      """
    )

    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      """
      INSERT INTO team_workspace_pool_windows (
        id, org_id, pool_billing_account_id, window_index, period_start, period_end, inserted_at
      ) VALUES ($1, $2, $3, 0, $4, $5, now())
      """,
      ["tpw_" <> org_id, org_id, pool.pool_billing_account_id, window_start, window_end]
    )

    {:ok, _grant} =
      Credits.issue_grant(%{
        repo: BillingCore.Repo,
        billing_account_id: pool.pool_billing_account_id,
        credits: credits,
        valid_from: window_start,
        expires_at: window_end,
        source_type: "team_workspace_pool",
        source_id: "team-collab-" <> org_id,
        source_event_id: "team-collab-" <> org_id,
        idempotency_key: "team-collab:" <> org_id
      })

    org_account
  end

  defp meter_event(owner, key, tokens),
    do: %{
      repo: BillingCore.Repo,
      billing_account_id: owner["billing_account_id"],
      surface: owner["surface"],
      product_owner_type: owner["product_owner_type"],
      product_owner_id: owner["product_owner_id"],
      group_id: owner["salix_group_id"],
      source_key: key,
      resource_kind: "llm",
      provider: "test_provider",
      sku: "test_sku",
      metered_at: SystemsClock.utc_now() |> DateTime.truncate(:second),
      meter_components: [%{component: :input, meter_unit: :token, quantity: tokens}]
    }

  defp unique, do: SystemsRuntime.Proc.unique_integer([:positive])
end
