defmodule BridgeForTeams.AgentsTest do
  use BridgeForTeams.DataCase, async: false

  alias BillingCore.LLMMetering
  alias BillingCore.TeamWorkspacePools
  alias BridgeForTeams.{Agents, Billing, Orgs, Projects}
  alias BridgeForTeams.Schema.{Agent, ReconcileOutbox}
  alias BridgeForTeams.TestSupport.LegacyWorker

  defmodule RaisingFeeSink do
    def insert(_rows), do: raise("fee sink down")
  end

  defmodule TypedSinkFake do
    def insert(rows) do
      SystemsRuntime.Proc.send(SystemsRuntime.Proc.self(), {:bridge_typed_rows, rows})
      {:ok, length(rows)}
    end
  end

  defmodule BYOKProvider do
    def complete(_messages, _tools, %{"base_url" => base_url}) do
      {:final, base_url, %{"usage" => %{"prompt_tokens" => 10}}}
    end
  end

  defmodule SyncBillingMetering do
    alias BillingCore.LLMMetering

    defdelegate before_llm_call(fact), to: LLMMetering

    def after_llm_call(fact) do
      LLMMetering.deliver(LLMMetering.usage_row(fact), Map.put(fact, :typed_sink, TypedSinkFake))
    end
  end

  setup do
    ensure_billing_repo_started()
    prev_fee_sink = SystemsRuntime.get_env(:billing_core, :fee_control_typed_sink)
    prev_observer = SystemsRuntime.get_env(:bridge_for_teams_core, :fee_control_observer)
    SalixStore.S3.Fake.reset()
    {:ok, org} = Orgs.create_org(%{name: "Acme", slug: "acme"})
    {:ok, project} = Projects.create_project(org.id, %{name: "P", slug: "p"})
    drain_all()

    on_exit(fn ->
      restore_env(:billing_core, :fee_control_typed_sink, prev_fee_sink)
      restore_env(:bridge_for_teams_core, :fee_control_observer, prev_observer)
    end)

    %{org: org, project: project}
  end

  defp drain_all do
    case BridgeForTeams.Salix.Reconciler.drain_once() do
      {:ok, 0} -> :ok
      {:ok, _} -> drain_all()
    end
  end

  test "create_agent assigns salix id and enqueues config", %{project: project} do
    assert {:ok, %Agent{} = agent} =
             Agents.create_agent(project.id, %{
               "role" => "router",
               "name" => "Router"
             })

    assert SalixStore.Ids.valid_agent_id_for_group?(agent.salix_agent_id, project.salix_group_id)

    ops =
      Repo.all(ReconcileOutbox)
      |> Enum.filter(&(&1.aggregate == "agent" and &1.aggregate_id == agent.id))
      |> Enum.map(& &1.op)
      |> Enum.sort()

    assert ops == ["create_owned_agent"]
  end

  test "Workers are retired: a new one is refused and nothing is queued", %{project: project} do
    before = Repo.aggregate(ReconcileOutbox, :count)

    assert {:error, :workers_retired} =
             Agents.create_agent(project.id, %{"role" => "worker", "name" => "W"})

    assert {:error, :workers_retired} = Agents.create_agent(project.id, %{"name" => "W"})
    assert Repo.aggregate(ReconcileOutbox, :count) == before
    refute Repo.get_by(Agent, project_id: project.id, role: "worker")
  end

  test "a Worker queued before the release still drains and stays read-only", %{
    org: org,
    project: project
  } do
    {:ok, other_project} = Projects.create_project(org.id, %{name: "Q", slug: "q"})
    {:ok, worker} = LegacyWorker.create(project, %{"name" => "A"})
    {:ok, foreign} = LegacyWorker.create(other_project, %{"name" => "B"})
    drain_all()

    assert {:ok, %{"role" => "worker", "name" => "A"}} =
             SalixAgent.Control.get(worker.salix_agent_id)

    assert {:ok, page} = Agents.page_agents(project, limit: 50)
    assert worker.id in Enum.map(page.items, & &1.id)
    refute foreign.id in Enum.map(page.items, & &1.id)

    assert {:ok, worker} = Agents.get_agent(worker.id)
    assert {:error, :workers_retired} = Agents.update_agent(worker, %{"system_prompt" => "hi"})
    assert {:ok, record} = SalixAgent.Control.get(worker.salix_agent_id)
    assert record["system_prompt"] in [nil, ""]
  end

  test "update_agent applies through Salix without another BFT config row", %{project: project} do
    router = router(project)
    before = Repo.aggregate(ReconcileOutbox, :count)
    assert {:ok, updated} = Agents.update_agent(router, %{"system_prompt" => "hi"})
    assert updated.salix["system_prompt"] == "hi"
    assert Repo.aggregate(ReconcileOutbox, :count) == before
    refute Repo.get!(Agent, router.id).salix["system_prompt"]
  end

  test "inline credentials cannot masquerade as an applied model configuration", %{
    project: project
  } do
    assert {:error, :use_model_choice} =
             Agents.create_agent(
               project.id,
               %{
                 "role" => "router",
                 "llm_config" => %{"model" => "ignored", "api_key" => "private"}
               }
             )

    router = router(project)

    assert {:error, :use_model_choice} =
             Agents.update_agent(
               router,
               %{"llm_config" => %{"model" => "ignored", "api_key" => "private"}}
             )

    assert {:ok, record} = SalixAgent.Control.get(router.salix_agent_id)
    refute Map.has_key?(record, "llm_config")
  end

  test "create_agent copies the org default Router model only at creation", %{
    org: org,
    project: project
  } do
    default = %{"kind" => "catalog", "model" => "gpt-5.5", "allow_paid" => false}
    {:ok, org} = Orgs.update_org(org, %{"default_router_model" => default})

    assert {:ok, agent} = Agents.create_agent(project.id, %{"role" => "router"})

    row =
      Repo.one(
        from(r in ReconcileOutbox,
          where:
            r.aggregate == "agent" and r.aggregate_id == ^agent.id and
              r.op == "create_owned_agent"
        )
      )

    assert row.payload["attrs"]["model"] == default
    drain_all()

    assert {:ok, %{"model" => ^default}} = SalixAgent.Control.get(agent.salix_agent_id)

    # A later org default applies to new Agents only.
    next_default = %{"kind" => "catalog", "model" => "claude-opus-4-8", "allow_paid" => false}
    {:ok, _} = Orgs.update_org(org, %{"default_router_model" => next_default})

    assert {:ok, %{"model" => ^default}} = SalixAgent.Control.get(agent.salix_agent_id)
  end

  test "update_agent sends the model choice to Salix; nil follows the platform model", %{
    project: project
  } do
    choice = %{"kind" => "catalog", "model" => "claude-haiku-4-5", "allow_paid" => false}
    router = router(project)

    assert {:ok, updated} = Agents.update_agent(router, %{"model" => choice})
    assert updated.salix["model"] == choice
    assert {:ok, %{"model" => ^choice}} = SalixAgent.Control.get(router.salix_agent_id)

    assert {:ok, cleared} = Agents.update_agent(updated, %{"model" => nil})
    assert cleared.salix["model"] == nil
    assert {:ok, record} = SalixAgent.Control.get(router.salix_agent_id)
    assert record["model"] == nil
  end

  defp router(project), do: Enum.find(Agents.list_agents(project.id), &(&1.role == "router"))

  test "deliver stamps server-side billing context through Salix erpc", %{
    org: org,
    project: project
  } do
    assert {:ok, %{entitlement_mode: "unlimited_metered", current_credits: 0}} =
             Billing.org_billing_summary(org.id)

    {:ok, agent} = Agents.create_agent(project.id, %{"role" => "router"})
    drain_all()

    assert {:ok, status} =
             Agents.deliver(
               agent,
               %{
                 "content" => "hello",
                 "billing_context" => %{
                   "billing_account_id" => "spoofed",
                   "product_owner_type" => "workspace",
                   "product_owner_id" => "spoofed",
                   "actor_type" => "agent"
                 }
               },
               source_message_id: "bft-agents-test:billing-context:#{agent.id}"
             )

    # Fresh per-test source id against the permanent session ledger:
    # deterministically :created (staged-era timing slack removed, A2).
    assert status == :created

    {:ok, router_record} = SalixAgent.Control.get(agent.salix_agent_id, org.salix_tenant_id)
    {:ok, router_session_id} = SalixStore.RuntimeIds.persisted_router_session_id(router_record)

    assert {:ok, session} =
             eventually_session(agent.salix_agent_id, router_session_id, fn session ->
               SalixAgent.InternalSession.get(session, :billing_context)["billing_account_id"] ==
                 org.billing_account_id
             end)

    account_id = org.billing_account_id
    org_id = org.id
    group_id = project.salix_group_id

    assert %{
             "billing_account_id" => ^account_id,
             "product_owner_type" => "organization",
             "product_owner_id" => ^org_id,
             "actor_type" => "external_user",
             "entrypoint" => "direct_deliver",
             "salix_group_id" => ^group_id
           } = context = SalixAgent.InternalSession.get(session, :billing_context)

    fact = direct_llm_fact(context, "bridge-direct-unlimited")
    row = LLMMetering.usage_row(fact)

    assert {:ok, %{status: "unlimited_metered", charged_credits: 0, calculated_credits: 20}} =
             LLMMetering.deliver(row, fact)

    assert_received {:bridge_typed_rows,
                     [
                       %{
                         "source_key" => "bridge-direct-unlimited",
                         "entrypoint" => "direct_deliver",
                         "billing_account_id" => ^account_id,
                         "product_owner_id" => ^org_id,
                         "actor_type" => "external_user",
                         "prompt_tokens" => 10
                       }
                     ]}

    assert {:ok, %{idempotent: true}} = LLMMetering.deliver(row, fact)

    assert direct_ledger_rows("bridge-direct-unlimited") ==
             [[account_id, org_id, group_id, "unlimited_metered", 0]]

    assert {:ok, %{current_credits: 0}} = Billing.org_billing_summary(org.id)
  end

  test "direct delivery debits a paid organization's shared pool once" do
    {:ok, org} = Orgs.create_org(%{name: "Paid", slug: "paid"}, billing_tier: :paid_teams)
    {:ok, project} = Projects.create_project(org.id, %{name: "P", slug: "p"})
    {:ok, agent} = Agents.create_agent(project.id, %{"role" => "router"})
    drain_all()

    assert {:ok, %{pool_billing_account_id: pool_id}} =
             TeamWorkspacePools.ensure_pool(org.id, org.billing_account_id)

    issue_credits(pool_id)

    assert {:ok, %{entitlement_mode: "metered", cft_shares_pool: true, current_credits: 100}} =
             Billing.org_billing_summary(org.id)

    SystemsRuntime.put_env(
      :bridge_for_teams_core,
      :fee_control_observer,
      SystemsRuntime.Proc.self()
    )

    account_id = org.billing_account_id

    assert {:ok, :created} =
             Agents.deliver(agent, %{"content" => "hello"},
               source_message_id: "bft-agents-test:metered:#{agent.id}"
             )

    assert_received {:bridge_fee_control_check, %{allowed?: true, entitlement_mode: :metered},
                     %{"billing_account_id" => ^account_id, "entrypoint" => "direct_deliver"} =
                       context}

    fact = direct_llm_fact(context, "bridge-direct-metered")
    row = LLMMetering.usage_row(fact)

    assert {:ok, %{status: "charged", charged_credits: 20}} = LLMMetering.deliver(row, fact)
    assert {:ok, %{idempotent: true}} = LLMMetering.deliver(row, fact)

    assert direct_ledger_rows("bridge-direct-metered") ==
             [[account_id, org.id, project.salix_group_id, "charged", 20]]

    assert {:ok, %{pool_billing_account_id: ^pool_id, current_credits: 80}} =
             Billing.org_billing_summary(org.id)
  end

  test "deliver allows the default unlimited entitlement with zero credits", %{
    org: _org,
    project: project
  } do
    SystemsRuntime.put_env(
      :bridge_for_teams_core,
      :fee_control_observer,
      SystemsRuntime.Proc.self()
    )

    {:ok, agent} = Agents.create_agent(project.id, %{"role" => "router"})
    drain_all()

    assert {:ok, status} =
             Agents.deliver(
               agent,
               %{"content" => "hello"},
               source_message_id: "bft-agents-test:zero-credit:#{agent.id}"
             )

    # Fresh per-test source id against the permanent session ledger:
    # deterministically :created (staged-era timing slack removed, A2).
    assert status == :created

    assert_received {:bridge_fee_control_check,
                     %BillingCore.FeeControl.Decision{
                       allowed?: true,
                       reason: "allowed_unlimited",
                       entitlement_mode: :unlimited_metered,
                       balance_snapshot: 0
                     }, %{"entrypoint" => "direct_deliver"}}
  end

  test "deliver blocks when the default unlimited entitlement is revoked and no credits remain",
       %{
         org: org,
         project: project
       } do
    SystemsRuntime.put_env(
      :bridge_for_teams_core,
      :fee_control_observer,
      SystemsRuntime.Proc.self()
    )

    {:ok, agent} = Agents.create_agent(project.id, %{"role" => "router"})
    drain_all()

    assert {:ok, status} =
             Agents.deliver(agent, %{"content" => "hello"},
               source_message_id: "bft-agents-test:inline-1:#{agent.id}"
             )

    # Fresh per-test source id against the permanent session ledger:
    # deterministically :created (staged-era timing slack removed, A2).
    assert status == :created

    assert_received {:bridge_fee_control_check,
                     %BillingCore.FeeControl.Decision{
                       allowed?: true,
                       reason: "allowed_unlimited"
                     }, %{"entrypoint" => "direct_deliver"}}

    revoke_default_entitlement(org.billing_account_id)

    {:ok, blocked_agent} = Agents.create_agent(project.id, %{"role" => "router"})
    drain_all()

    assert {:error, {:billing_unavailable, decision}} =
             Agents.deliver(
               blocked_agent,
               %{"content" => "hello"},
               []
             )

    assert decision.allowed? == false
    assert decision.reason == "insufficient_credits"
    assert decision.entitlement_mode == :metered

    assert_received {:bridge_fee_control_check,
                     %BillingCore.FeeControl.Decision{
                       allowed?: false,
                       reason: "insufficient_credits",
                       entitlement_mode: :metered
                     }, %{"entrypoint" => "direct_deliver"}}
  end

  test "an Agent on a catalog model can deliver with revoked credits", %{
    org: org,
    project: project
  } do
    revoke_default_entitlement(org.billing_account_id)

    {:ok, agent} = Agents.create_agent(project.id, %{"role" => "router"})
    drain_all()

    assert {:error, {:billing_unavailable, _}} =
             Agents.deliver(agent, %{"content" => "blocked"}, [])

    # Only the org's own Profiles serve a catalog model; the platform does not pay.
    {:ok, agent} =
      Agents.update_agent(agent, %{
        "model" => %{"kind" => "catalog", "model" => "gpt-5", "allow_paid" => false}
      })

    assert {:ok, :created} =
             Agents.deliver(agent, %{"content" => "subscription"},
               source_message_id: "pool-no-credits:#{agent.id}"
             )
  end

  @tag :byok
  test "CFT Swarm dispatch uses the organization's API key and OpenRouter at zero pool balance",
       %{org: org, project: project} do
    alias SalixAgent.{AccountPool, AgentModel, Control, LLM}

    revoke_default_entitlement(org.billing_account_id)

    assert {:ok, %{pool_billing_account_id: pool_id}} =
             TeamWorkspacePools.ensure_pool(org.id, org.billing_account_id)

    assert {:ok, %{current_credits: 0, cft_shares_pool: true}} =
             BridgeForTeams.Billing.org_billing_summary(org.id)

    previous_llm = SystemsRuntime.get_env(:salix_agent, :llm)
    previous_metering = SystemsRuntime.get_env(:salix_agent, :llm_metering_mod)
    SystemsRuntime.put_env(:salix_agent, :llm, BYOKProvider)
    SystemsRuntime.put_env(:salix_agent, :llm_metering_mod, SyncBillingMetering)

    on_exit(fn ->
      restore_env(:salix_agent, :llm, previous_llm)
      restore_env(:salix_agent, :llm_metering_mod, previous_metering)
    end)

    assert {:ok, agent} = Agents.create_agent(project.id, %{"role" => "router"})
    drain_all()

    assert {:error, {:billing_unavailable, _}} =
             Agents.deliver(agent, %{"content" => "platform call"}, [])

    billing_context = %{
      "billing_account_id" => org.billing_account_id,
      "surface" => "bridge",
      "product_owner_type" => "organization",
      "product_owner_id" => org.id
    }

    for {source, provider_key, model, endpoint} <- [
          {"openai", "sk-proj-example-0123456789abcdef", "gpt-5.5", "https://api.openai.com/v1"},
          {"openrouter", "sk-or-v1-example-0123456789abcdef", "gpt-5.5",
           "https://openrouter.ai/api/v1"}
        ] do
      assert {:ok, profile} =
               AccountPool.create(org.salix_tenant_id, %{
                 "credential_kind" => "provider_api_key",
                 "source" => source,
                 "api_key" => provider_key
               })

      assert {:ok, agent} =
               Agents.update_agent(agent, %{
                 "model" => %{
                   "kind" => "catalog",
                   "model" => model,
                   "profile_id" => profile["id"]
                 }
               })

      assert {:ok, :created} =
               Agents.deliver(agent, %{"content" => "BYOK call"},
                 source_message_id: "org-byok:#{agent.id}:#{source}"
               )

      assert {:ok, agent_record} = Control.get(agent.salix_agent_id, org.salix_tenant_id)
      assert {:ok, opts} = AgentModel.resolve_llm(agent_record)

      assert {:final, ^endpoint, _meta} =
               LLM.complete([], [], Map.put(opts, "billing_context", billing_context),
                 agent_id: agent.salix_agent_id
               )

      assert_received {:bridge_typed_rows,
                       [%{"charge_status" => "not_billable", "prompt_tokens" => 10}]}
    end

    assert %{rows: []} =
             BillingCore.Repo.query!(
               "SELECT id FROM credit_ledger WHERE billing_account_id = ANY($1::text[])",
               [[org.billing_account_id, pool_id]]
             )

    assert %{rows: []} =
             BillingCore.Repo.query!(
               "SELECT id FROM pending_meter_charges WHERE billing_account_id = ANY($1::text[])",
               [[org.billing_account_id, pool_id]]
             )

    assert {:ok, %{current_credits: 0}} = BridgeForTeams.Billing.org_billing_summary(org.id)
  end

  test "deliver allows active credits when fee-control projection sink fails", %{
    org: org,
    project: project
  } do
    issue_billing_grant(org.billing_account_id)
    SystemsRuntime.put_env(:billing_core, :fee_control_typed_sink, RaisingFeeSink)

    SystemsRuntime.put_env(
      :bridge_for_teams_core,
      :fee_control_observer,
      SystemsRuntime.Proc.self()
    )

    {:ok, agent} = Agents.create_agent(project.id, %{"role" => "router"})
    drain_all()

    assert {:ok, status} =
             Agents.deliver(agent, %{"content" => "hello"},
               source_message_id: "bft-agents-test:inline-2:#{agent.id}"
             )

    # Fresh per-test source id against the permanent session ledger:
    # deterministically :created (staged-era timing slack removed, A2).
    assert status == :created

    assert_received {:bridge_fee_control_check,
                     %{
                       allowed?: true,
                       mode: :enforce,
                       query_performed: true,
                       balance_snapshot: 100
                     }, _context}
  end

  test "set_router_agent enqueues update_group and assigns the group router", %{project: project} do
    {:ok, agent} = Agents.create_agent(project.id, %{"role" => "router", "name" => "Router"})
    before_ids = Repo.all(from(r in ReconcileOutbox, select: r.id))

    assert {:ok, ^agent} = Agents.set_router_agent(agent)

    row =
      Repo.one(
        from(r in ReconcileOutbox,
          where:
            r.aggregate == "project" and r.aggregate_id == ^project.id and
              r.op == "update_group" and r.id not in ^before_ids
        )
      )

    assert row
    assert row.payload["group_id"] == project.salix_group_id
    assert row.payload["attrs"]["router_agent_id"] == agent.salix_agent_id
    assert row.payload["attrs"]["billing_owner"]["billing_account_id"]
    assert row.payload["attrs"]["billing_owner"]["salix_group_id"] == project.salix_group_id
    assert row.payload["attrs"]["billing_owner"]["router_agent_id"] == agent.salix_agent_id

    drain_all()

    assert {:ok, group} = Salix.Control.Groups.get(project.salix_group_id)
    assert group["router_agent_id"] == agent.salix_agent_id
    assert group["billing_owner"]["billing_account_id"]
  end

  defp eventually_session(agent_id, session_id, predicate) when is_function(predicate, 1),
    do: eventually_session(agent_id, session_id, predicate, 50)

  defp eventually_session(agent_id, session_id, predicate, attempts) when attempts > 0 do
    case SalixAgent.InternalSessionStore.read(agent_id, session_id) do
      {:ok, session} ->
        if predicate.(session) do
          {:ok, session}
        else
          SystemsRuntime.Proc.sleep(10)
          eventually_session(agent_id, session_id, predicate, attempts - 1)
        end

      {:error, :not_found} ->
        SystemsRuntime.Proc.sleep(10)
        eventually_session(agent_id, session_id, predicate, attempts - 1)

      other ->
        other
    end
  end

  defp eventually_session(_agent_id, _session_id, _predicate, 0), do: {:error, :not_found}

  defp issue_billing_grant(account_id) do
    ensure_billing_repo_started()

    :ok =
      BillingCore.Accounts.ensure_account(%{
        repo: BillingCore.Repo,
        billing_account_id: account_id,
        surface: "bridge",
        product_owner_type: "organization",
        product_owner_id: account_id
      })

    issue_credits(account_id)
  end

  defp issue_credits(account_id) do
    assert {:ok, _grant} =
             BillingCore.Credits.issue_grant(%{
               repo: BillingCore.Repo,
               billing_account_id: account_id,
               credits: 100,
               valid_from: ~U[2026-06-17 00:00:00Z],
               expires_at: future_expiry(),
               source_type: "manual_contract",
               source_id: "test:#{account_id}",
               source_event_id: "test:#{account_id}",
               idempotency_key: "test:#{account_id}:2026-06"
             })

    :ok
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

  defp restore_env(app, key, nil), do: SystemsRuntime.delete_env(app, key)
  defp restore_env(app, key, value), do: SystemsRuntime.put_env(app, key, value)

  defp direct_llm_fact(context, source_key) do
    BillingCore.Repo.query!("""
    INSERT INTO meter_pricing_catalog (
      id, resource_kind, provider, sku, component, meter_unit,
      usd_micros_per_unit, version, effective_at, inserted_at
    ) VALUES ('arch6-bridge-input', 'llm', 'openai', 'gpt-x', 'input', 'token', 2, 1,
              '2026-01-01T00:00:00Z', now())
    """)

    %{
      repo: BillingCore.Repo,
      typed_sink: TypedSinkFake,
      billing_context: context,
      source_key: source_key,
      provider: "openai",
      model: "gpt-x",
      usage: %{prompt_tokens: 10}
    }
  end

  defp direct_ledger_rows(source_key) do
    BillingCore.Repo.query!(
      """
      SELECT billing_account_id, org_id::text, group_id, status, charged_credits
      FROM credit_ledger WHERE source_key = $1
      """,
      [source_key]
    ).rows
  end
end
