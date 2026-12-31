defmodule CommaWeb.ProactiveFreeRouterBillingTest do
  use SystemsClock.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Comma.{
    Accounts,
    Billing.HostedModels,
    Billing.RouterModels,
    RecommendationDraft,
    Recommendations,
    Repo
  }

  alias Comma.Data.{IMGuestPeer, MemberSourceState, Workspace}

  alias CommaWeb.{
    HomeMail,
    LocalRecommendationFlowSupport,
    MemberSourceIngest,
    ProactiveCheck,
    ProactiveFirstAudit,
    RecommendationCardAuthor,
    RecommendationRenderer
  }

  alias SalixAgent.{AgentControl, LLM, PlatformRouter}
  alias SalixStore.Ids

  defmodule StubLLM do
    @behaviour SalixAgent.LLM

    @impl true
    def complete(_messages, _tools), do: {:final, ~s({"decision":"skip"})}

    @impl true
    def complete_stream(_messages, _tools, _on_delta, llm_opts) do
      body =
        case llm_opts["entrypoint"] do
          "comma_recommendation" ->
            ~s({"selected":[]})

          "comma_recommendation_briefs" ->
            ~s({"briefs":[{"id":"s1r1","decisionNeeded":true,"understanding":"Decide release timing today.","options":[{"label":"Ship today","effect":"reply","draft":"Ship today."}]}]})

          _ ->
            ~s({"decision":"skip"})
        end

      {:final, body, %{"usage" => %{"prompt_tokens" => 12, "completion_tokens" => 4}}}
    end
  end

  defmodule StubGroupContext do
    @behaviour SalixAgent.GroupContext

    @impl true
    def get(group_id, _tenant_id) do
      {:ok,
       %{
         "id" => group_id,
         "group_id" => group_id,
         "billing_owner" => SystemsRuntime.get_env(:comma_web, :proactive_billing_test_owner)
       }}
    end

    @impl true
    def list(_tenant_id), do: {:ok, []}
  end

  defmodule RecordingMetering do
    @behaviour SalixAgent.LLMMetering

    @impl true
    def before_llm_call(fact) do
      result = BillingCore.LLMMetering.before_llm_call(fact)

      if pid = SystemsRuntime.get_env(:comma_web, :proactive_billing_test_pid) do
        send(pid, {:before_llm_call, fact, result})
      end

      result
    end

    @impl true
    def after_llm_call(fact) do
      if pid = SystemsRuntime.get_env(:comma_web, :proactive_billing_test_pid) do
        send(pid, {:after_llm_call, fact})
      end

      :ok
    end

    @impl true
    def admit_model(fact) do
      result = BillingCore.LLMMetering.admit_model(fact)

      if pid = SystemsRuntime.get_env(:comma_web, :proactive_billing_test_pid) do
        send(pid, {:admit_model, fact, result})
      end

      result
    end
  end

  setup do
    unless SystemsRuntime.Proc.whereis(BillingCore.Repo), do: start_supervised!(BillingCore.Repo)
    Ecto.Adapters.SQL.Sandbox.mode(BillingCore.Repo, :manual)

    comma_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Comma.Repo, shared: true)
    billing_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(BillingCore.Repo, shared: true)

    prev_llm = SystemsRuntime.get_env(:salix_agent, :llm)
    prev_metering = SystemsRuntime.get_env(:salix_agent, :llm_metering_mod)
    prev_policy = SystemsRuntime.get_env(:billing_core, :llm_billing_policy)
    prev_group_ctx = SystemsRuntime.get_env(:salix_agent, :group_context_mod)
    prev_pid = SystemsRuntime.get_env(:comma_web, :proactive_billing_test_pid)
    prev_owner = SystemsRuntime.get_env(:comma_web, :proactive_billing_test_owner)
    {:ok, prev_router_policy} = RouterModels.get()

    SystemsRuntime.put_env(:salix_agent, :llm, StubLLM)
    SystemsRuntime.put_env(:salix_agent, :llm_metering_mod, RecordingMetering)
    SystemsRuntime.put_env(:billing_core, :llm_billing_policy, HostedModels)
    SystemsRuntime.put_env(:comma_web, :proactive_billing_test_pid, self())

    on_exit(fn ->
      restore_env(:salix_agent, :llm, prev_llm)
      restore_env(:salix_agent, :llm_metering_mod, prev_metering)
      restore_env(:billing_core, :llm_billing_policy, prev_policy)
      restore_env(:salix_agent, :group_context_mod, prev_group_ctx)
      restore_env(:comma_web, :proactive_billing_test_pid, prev_pid)
      restore_env(:comma_web, :proactive_billing_test_owner, prev_owner)

      Repo.query!(
        "UPDATE comma_billing_policy SET models = $1, revision = $2 WHERE id = 1",
        [prev_router_policy.models, prev_router_policy.revision]
      )

      Ecto.Adapters.SQL.Sandbox.stop_owner(billing_owner)

      if SystemsRuntime.Proc.whereis(BillingCore.Repo),
        do: Ecto.Adapters.SQL.Sandbox.mode(BillingCore.Repo, :auto)

      Ecto.Adapters.SQL.Sandbox.stop_owner(comma_owner)
    end)

    id = SystemsRuntime.Proc.unique_integer([:positive])

    {:ok, user} =
      Accounts.create_user(%{"email" => "proactive-free-#{id}@example.com", "name" => "Lin"})

    workspace_id = "ws_proactive_free_#{id}"
    tenant_id = Ids.new_tenant_id()
    group_id = Ids.new_group_id(tenant_id)
    router_agent_id = Ids.new_agent_id(group_id)
    worker_agent_id = Ids.new_agent_id(group_id)
    account_id = "ba_proactive_free_#{id}"

    %Workspace{}
    |> Ecto.Changeset.change(%{
      id: workspace_id,
      name: "Proactive Free Test",
      owner_user_id: user["id"],
      salix_tenant_id: tenant_id,
      salix_group_id: group_id,
      group_generation: "1",
      salix_router_agent_id: router_agent_id,
      salix_worker_agent_id: worker_agent_id,
      billing_owner_id: account_id,
      status: "active",
      kind: "standard"
    })
    |> Repo.insert!()

    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      """
      INSERT INTO billing_accounts (id, surface, product_owner_type, product_owner_id, status)
      VALUES ($1, 'comma', 'workspace', $2, 'active')
      """,
      [account_id, workspace_id]
    )

    Repo.query!(
      "UPDATE comma_billing_policy SET models = $1 WHERE id = 1",
      [[%{"provider" => "deepseek", "sku" => "deepseek-flash"}]]
    )

    workspace = %{
      "id" => workspace_id,
      "salix_tenant_id" => tenant_id,
      "default_group_id" => group_id,
      "router_agent_id" => router_agent_id,
      "worker_agent_id" => worker_agent_id,
      "billing_account_id" => account_id
    }

    billing_owner_map = %{
      "surface" => "comma",
      "product_owner_type" => "workspace",
      "product_owner_id" => workspace_id,
      "billing_account_id" => account_id,
      "salix_tenant_id" => tenant_id,
      "salix_group_id" => group_id
    }

    {:ok, user: user, workspace: workspace, billing_owner: billing_owner_map}
  end

  test "judgment_llm_opts -> dispatch_meter_context -> before_llm_call -> RouterModels.free_call? grants free_router_model exemption",
       %{workspace: workspace, billing_owner: billing_owner} do
    llm_opts =
      RecommendationRenderer.judgment_llm_opts(
        1_024,
        %{"provider" => "deepseek", "model" => "deepseek-flash"},
        billing_owner
      )

    assert llm_opts["model_purpose"] == :proactive
    assert llm_opts["entrypoint"] == "comma_proactive"
    refute Map.has_key?(llm_opts, "settlement")

    identity = [
      agent_id: workspace["router_agent_id"],
      round_id: "proactive:test-1",
      tenant_id: workspace["salix_tenant_id"]
    ]

    assert {:final, ~s({"decision":"skip"}), _meta} =
             LLM.complete_stream(
               [%{role: "user", content: "screen"}],
               [],
               fn _delta -> :ok end,
               llm_opts,
               identity
             )

    assert_received {:before_llm_call, before_fact,
                     {:ok, %{allowed?: true, billing_exemption: "free_router_model"}}}

    assert before_fact.model_purpose == :proactive
    assert before_fact.salix_agent_id == workspace["router_agent_id"]
    assert before_fact.billing_context["salix_tenant_id"] == workspace["salix_tenant_id"]

    assert_received {:after_llm_call, after_fact}
    assert after_fact.billing_exemption == "free_router_model"
    assert BillingCore.LLMMetering.usage_row(after_fact)["charge_status"] == "free_router_model"
  end

  test "run_json_judgment backfills salix_tenant_id into billing_context when group billing_owner omits it",
       %{workspace: workspace, billing_owner: billing_owner} do
    setup_platform_models!()
    SystemsRuntime.put_env(:salix_agent, :group_context_mod, StubGroupContext)

    SystemsRuntime.put_env(
      :comma_web,
      :proactive_billing_test_owner,
      Map.delete(billing_owner, "salix_tenant_id")
    )

    assert {:ok, %{"decision" => "skip"}} =
             RecommendationRenderer.run_json_judgment(
               workspace,
               %{"kind" => "platform", "tier" => "router"},
               [%{role: "user", content: "screen"}],
               1_024,
               5_000
             )

    assert_received {:before_llm_call, before_fact,
                     {:ok, %{allowed?: true, billing_exemption: "free_router_model"}}}

    assert before_fact.model_purpose == :proactive
    assert before_fact.billing_context["salix_tenant_id"] == workspace["salix_tenant_id"]

    # Does not overwrite an existing salix_tenant_id in billing_owner.
    SystemsRuntime.put_env(
      :comma_web,
      :proactive_billing_test_owner,
      Map.put(billing_owner, "salix_tenant_id", "tnt_other")
    )

    assert {:error, :insufficient_credits} =
             RecommendationRenderer.run_json_judgment(
               workspace,
               %{"kind" => "platform", "tier" => "router"},
               [%{role: "user", content: "screen"}],
               1_024,
               5_000
             )

    assert_received {:before_llm_call, mismatched_fact,
                     {:error, {:billing_unavailable, %{reason: "insufficient_credits"}}}}

    assert mismatched_fact.billing_context["salix_tenant_id"] == "tnt_other"

    # Does not shadow an existing foreign tenant_id when salix_tenant_id is absent.
    SystemsRuntime.put_env(
      :comma_web,
      :proactive_billing_test_owner,
      billing_owner
      |> Map.delete("salix_tenant_id")
      |> Map.put("tenant_id", "tnt_other")
    )

    assert {:error, :insufficient_credits} =
             RecommendationRenderer.run_json_judgment(
               workspace,
               %{"kind" => "platform", "tier" => "router"},
               [%{role: "user", content: "screen"}],
               1_024,
               5_000
             )

    assert_received {:before_llm_call, foreign_tenant_fact,
                     {:error, {:billing_unavailable, %{reason: "insufficient_credits"}}}}

    refute Map.has_key?(foreign_tenant_fact.billing_context, "salix_tenant_id")
    assert foreign_tenant_fact.billing_context["tenant_id"] == "tnt_other"
  end

  test "security invariants: paid models, non-router agents, and :imessage_group_reply stay non-exempt",
       %{workspace: workspace, billing_owner: billing_owner} do
    # 1. Paid model (not listed in comma_billing_policy) is refused at 0 credits.
    paid_opts =
      RecommendationRenderer.judgment_llm_opts(
        1_024,
        %{"provider" => "openai", "model" => "gpt-5.4"},
        billing_owner
      )

    identity = [
      agent_id: workspace["router_agent_id"],
      round_id: "proactive:paid",
      tenant_id: workspace["salix_tenant_id"]
    ]

    assert {:error, {:billing_unavailable, %{allowed?: false, reason: "insufficient_credits"}}} =
             LLM.complete_stream(
               [%{role: "user", content: "paid"}],
               [],
               fn _ -> :ok end,
               paid_opts,
               identity
             )

    assert_received {:before_llm_call, _fact, {:error, {:billing_unavailable, _}}}

    # 2. Non-router agent is not exempt even on a listed free model.
    free_opts =
      RecommendationRenderer.judgment_llm_opts(
        1_024,
        %{"provider" => "deepseek", "model" => "deepseek-flash"},
        billing_owner
      )

    worker_identity = Keyword.put(identity, :agent_id, workspace["worker_agent_id"])

    assert {:error, {:billing_unavailable, %{allowed?: false, reason: "insufficient_credits"}}} =
             LLM.complete_stream(
               [%{role: "user", content: "worker"}],
               [],
               fn _ -> :ok end,
               free_opts,
               worker_identity
             )

    assert_received {:before_llm_call, _fact, {:error, {:billing_unavailable, _}}}

    # 3. :imessage_group_reply remains strictly non-exempt.
    base_fact = %{
      model_purpose: :proactive,
      surface: "comma",
      product_owner_type: "workspace",
      product_owner_id: workspace["id"],
      salix_agent_id: workspace["router_agent_id"],
      tenant_id: workspace["salix_tenant_id"],
      billing_account_id: workspace["billing_account_id"],
      provider: "deepseek",
      sku: "deepseek-flash"
    }

    assert {:ok, true} = RouterModels.free_call?(base_fact)

    assert {:ok, false} =
             RouterModels.free_call?(Map.put(base_fact, :model_purpose, :imessage_group_reply))

    # 4. Cross-workspace product_owner_id mismatch and billing_account_id mismatch are refused.
    other_account_id = "ba_other_#{SystemsRuntime.Proc.unique_integer([:positive])}"

    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      """
      INSERT INTO billing_accounts (id, surface, product_owner_type, product_owner_id, status)
      VALUES ($1, 'comma', 'workspace', 'ws_other', 'active')
      """,
      [other_account_id]
    )

    for {label, mismatched_billing} <- [
          {"product_owner_id", Map.put(billing_owner, "product_owner_id", "ws_other")},
          {"billing_account_id", Map.put(billing_owner, "billing_account_id", other_account_id)}
        ] do
      mismatched_opts =
        RecommendationRenderer.judgment_llm_opts(
          1_024,
          %{"provider" => "deepseek", "model" => "deepseek-flash"},
          mismatched_billing
        )

      assert {:error, {:billing_unavailable, %{allowed?: false, reason: "insufficient_credits"}}} =
               LLM.complete_stream(
                 [%{role: "user", content: label}],
                 [],
                 fn _ -> :ok end,
                 mismatched_opts,
                 identity
               )

      assert_received {:before_llm_call, _fact,
                       {:error, {:billing_unavailable, %{reason: "insufficient_credits"}}}}
    end
  end

  test "RecommendationRenderer.render grants free_router_model exemption on free router model and refuses paid model at 0 credits",
       %{user: user, workspace: workspace, billing_owner: billing_owner} do
    setup_platform_models!()
    SystemsRuntime.put_env(:salix_agent, :group_context_mod, StubGroupContext)
    SystemsRuntime.put_env(:comma_web, :proactive_billing_test_owner, billing_owner)

    profile = %{id: "prof_render_1", user_id: user["id"], timezone: "UTC"}
    run = %{id: "run_render_1"}
    collection = %{failures: []}
    context = RecommendationDraft.prepare([], %{}, "member")

    assert {:ok, %{"selected" => []}, _meta} =
             RecommendationRenderer.render(
               workspace,
               %{"kind" => "platform", "tier" => "router"},
               profile,
               run,
               collection,
               context,
               5_000
             )

    assert_received {:before_llm_call, before_fact,
                     {:ok, %{allowed?: true, billing_exemption: "free_router_model"}}}

    assert before_fact.model_purpose == :proactive
    assert before_fact.entrypoint == "comma_recommendation"
    assert before_fact.salix_agent_id == workspace["router_agent_id"]

    assert_received {:after_llm_call, after_fact}
    assert after_fact.billing_exemption == "free_router_model"

    assert {:error, :insufficient_credits} =
             RecommendationRenderer.render(
               workspace,
               %{"kind" => "platform", "tier" => "worker"},
               profile,
               run,
               collection,
               context,
               5_000
             )

    assert_received {:before_llm_call, paid_fact,
                     {:error, {:billing_unavailable, %{reason: "insufficient_credits"}}}}

    assert paid_fact.model_purpose == :proactive
    assert paid_fact.entrypoint == "comma_recommendation"
  end

  test "RecommendationCardAuthor.author grants free_router_model exemption, backfills salix_tenant_id, preserves foreign tenant_id, and refuses paid model",
       %{user: user, workspace: workspace, billing_owner: billing_owner} do
    setup_platform_models!()
    SystemsRuntime.put_env(:salix_agent, :group_context_mod, StubGroupContext)

    slack_url = "https://acme.slack.com/archives/C12345678/p1796376540000100"

    facts = [
      %{
        "sourceId" => "slack-1",
        "appName" => "Slack",
        "toolkit" => "slack",
        "data" => %{
          "messages" => %{
            "matches" => [
              %{
                "text" => "Ship today or wait?",
                "permalink" => slack_url,
                "channelName" => "app",
                "ts" => "1796376540.000100"
              }
            ]
          }
        }
      }
    ]

    evidence = %{"slack-1" => [slack_url]}
    context = RecommendationDraft.prepare(facts, evidence, "member")
    draft = %{"selected" => [%{"id" => "s1r1", "recommendation" => "Decide release timing"}]}
    delivery_modes = %{"slack-1" => "send"}
    profile = %{user_id: user["id"], sources: []}
    run = %{id: "run_card_author_free", member_subjects: %{}}

    # 1. Free Router model with billing_owner missing salix_tenant_id succeeds via backfill.
    SystemsRuntime.put_env(
      :comma_web,
      :proactive_billing_test_owner,
      Map.delete(billing_owner, "salix_tenant_id")
    )

    assert {:ok, %{briefs: %{"s1r1" => _}}, _meta} =
             RecommendationCardAuthor.author(
               workspace,
               %{"kind" => "platform", "tier" => "router"},
               profile,
               run,
               context,
               draft,
               delivery_modes,
               evidence,
               15_000
             )

    assert_received {:before_llm_call, free_fact,
                     {:ok, %{allowed?: true, billing_exemption: "free_router_model"}}}

    assert free_fact.model_purpose == :proactive
    assert free_fact.entrypoint == "comma_recommendation_briefs"
    assert free_fact.billing_context["salix_tenant_id"] == workspace["salix_tenant_id"]

    assert_received {:after_llm_call, after_fact}
    assert after_fact.billing_exemption == "free_router_model"

    # 2. Paid model is refused at 0 credits.
    assert {:error, :insufficient_credits} =
             RecommendationCardAuthor.author(
               workspace,
               %{"kind" => "platform", "tier" => "worker"},
               profile,
               run,
               context,
               draft,
               delivery_modes,
               evidence,
               15_000
             )

    assert_received {:before_llm_call, paid_fact,
                     {:error, {:billing_unavailable, %{reason: "insufficient_credits"}}}}

    assert paid_fact.model_purpose == :proactive
    assert paid_fact.entrypoint == "comma_recommendation_briefs"

    # 3. Foreign tenant_id is never shadowed by ensure_billing_tenant_id and is refused.
    SystemsRuntime.put_env(
      :comma_web,
      :proactive_billing_test_owner,
      billing_owner
      |> Map.delete("salix_tenant_id")
      |> Map.put("tenant_id", "tnt_other")
    )

    assert {:error, :insufficient_credits} =
             RecommendationCardAuthor.author(
               workspace,
               %{"kind" => "platform", "tier" => "router"},
               profile,
               run,
               context,
               draft,
               delivery_modes,
               evidence,
               15_000
             )

    assert_received {:before_llm_call, foreign_fact,
                     {:error, {:billing_unavailable, %{reason: "insufficient_credits"}}}}

    refute Map.has_key?(foreign_fact.billing_context, "salix_tenant_id")
    assert foreign_fact.billing_context["tenant_id"] == "tnt_other"
  end

  test "ProactiveCheck.billing_recovered? admits free router model at 0 credits and enforces paid/tenant/agent/guest/suspended/fallback invariants",
       %{user: user, workspace: workspace, billing_owner: billing_owner} do
    setup_platform_models!()
    SystemsRuntime.put_env(:salix_agent, :group_context_mod, StubGroupContext)

    # 1. Unresolved router model falls back to :billing_probe (provider: "runtime", sku: "llm").
    SystemsRuntime.put_env(:comma_web, :proactive_billing_test_owner, billing_owner)
    refute ProactiveCheck.billing_recovered?(workspace)

    assert_received {:before_llm_call, probe_fact,
                     {:error, {:billing_unavailable, %{reason: "insufficient_credits"}}}}

    assert probe_fact.model_purpose == :billing_probe
    assert probe_fact.provider == "runtime"
    assert probe_fact.sku == "llm"

    # 2. Free Router model with billing_owner missing salix_tenant_id recovers at 0 credits.
    seed_agent_model!(workspace, workspace["router_agent_id"], %{
      "kind" => "platform",
      "tier" => "router"
    })

    SystemsRuntime.put_env(
      :comma_web,
      :proactive_billing_test_owner,
      Map.delete(billing_owner, "salix_tenant_id")
    )

    assert ProactiveCheck.billing_recovered?(workspace)

    assert_received {:before_llm_call, free_fact,
                     {:ok, %{allowed?: true, billing_exemption: "free_router_model"}}}

    assert free_fact.model_purpose == :proactive
    assert free_fact.provider == "deepseek"
    assert free_fact.sku == "deepseek-flash"
    assert free_fact.billing_context["salix_tenant_id"] == workspace["salix_tenant_id"]

    # 3. Foreign tenant_id is not shadowed and stays false.
    SystemsRuntime.put_env(
      :comma_web,
      :proactive_billing_test_owner,
      billing_owner
      |> Map.delete("salix_tenant_id")
      |> Map.put("tenant_id", "tnt_other")
    )

    refute ProactiveCheck.billing_recovered?(workspace)

    assert_received {:before_llm_call, foreign_fact,
                     {:error, {:billing_unavailable, %{reason: "insufficient_credits"}}}}

    refute Map.has_key?(foreign_fact.billing_context, "salix_tenant_id")
    assert foreign_fact.billing_context["tenant_id"] == "tnt_other"

    # 4. Wrong agent (worker_agent_id with free router model) stays false.
    SystemsRuntime.put_env(:comma_web, :proactive_billing_test_owner, billing_owner)

    seed_agent_model!(workspace, workspace["worker_agent_id"], %{
      "kind" => "platform",
      "tier" => "router"
    })

    refute ProactiveCheck.billing_recovered?(
             Map.put(workspace, "router_agent_id", workspace["worker_agent_id"])
           )

    assert_received {:before_llm_call, _wrong_agent_fact,
                     {:error, {:billing_unavailable, %{reason: "insufficient_credits"}}}}

    # 5. Paid Router model stays false at 0 credits.
    seed_agent_model!(workspace, workspace["router_agent_id"], %{
      "kind" => "platform",
      "tier" => "worker"
    })

    refute ProactiveCheck.billing_recovered?(workspace)

    assert_received {:before_llm_call, paid_fact,
                     {:error, {:billing_unavailable, %{reason: "insufficient_credits"}}}}

    assert paid_fact.model_purpose == :proactive
    assert paid_fact.provider == "openai"
    assert paid_fact.sku == "gpt-5.4"

    # Restore free Router model for guest and suspended account checks.
    seed_agent_model!(workspace, workspace["router_agent_id"], %{
      "kind" => "platform",
      "tier" => "router"
    })

    # 6. Metered IM guest workspace stays false.
    guest_id = SystemsRuntime.Proc.unique_integer([:positive])

    from(w in Workspace, where: w.id == ^workspace["id"])
    |> Repo.update_all(set: [kind: "guest", salix_worker_agent_id: nil])

    %IMGuestPeer{}
    |> Ecto.Changeset.change(%{
      provider: "imessage",
      peer_id: "peer_free_#{guest_id}",
      guest_user_id: user["id"],
      guest_workspace_id: workspace["id"],
      transport: "imessage"
    })
    |> Repo.insert!()

    refute ProactiveCheck.billing_recovered?(workspace)

    assert_received {:before_llm_call, _guest_fact,
                     {:error, {:billing_unavailable, %{reason: "insufficient_credits"}}}}

    from(p in IMGuestPeer, where: p.guest_workspace_id == ^workspace["id"]) |> Repo.delete_all()

    from(w in Workspace, where: w.id == ^workspace["id"])
    |> Repo.update_all(
      set: [kind: "standard", salix_worker_agent_id: workspace["worker_agent_id"]]
    )

    # 7. Suspended billing account stays false even on a free Router model.
    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      "UPDATE billing_accounts SET status = 'suspended' WHERE id = $1",
      [workspace["billing_account_id"]]
    )

    refute ProactiveCheck.billing_recovered?(workspace)
    assert_received {:before_llm_call, _suspended_fact, {:error, {:billing_unavailable, _}}}
  end

  test "active billing_cooldown does not stall ProactiveFirstAudit or proactive_health for a 0-credit free Router workspace" do
    setup_platform_models!()

    {:ok, owner} =
      Accounts.create_user(%{
        "email" =>
          "cooldown-recover-#{SystemsRuntime.Proc.unique_integer([:positive])}@example.com",
        "name" => "Lin"
      })

    workspace =
      Comma.WorkspaceTestSupport.create_ready_workspace!(owner, %{"name" => "Cooldown Recovery"})

    group_id = workspace["default_group_id"]

    %{rows: [[account_id]]} =
      Ecto.Adapters.SQL.query!(
        BillingCore.Repo,
        """
        SELECT id FROM billing_accounts
        WHERE surface = 'comma' AND product_owner_type = 'workspace' AND product_owner_id = $1
        """,
        [workspace["id"]]
      )

    from(w in Workspace, where: w.id == ^workspace["id"])
    |> Repo.update_all(set: [billing_owner_id: account_id])

    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      "UPDATE billing_accounts SET status = 'active' WHERE id = $1",
      [account_id]
    )

    {:ok, profile} = Recommendations.ensure_runtime_profile(workspace["id"], owner["id"])

    {:ok, profile} =
      profile
      |> Ecto.Changeset.change(%{
        sources: [
          %{
            "connectionId" => "src_gmail_1",
            "toolkit" => "gmail",
            "appId" => "gmail",
            "enabled" => true
          }
        ]
      })
      |> Repo.update()

    {:ok, workspace, _ctx, _home} = HomeMail.context(owner, %{}, group_id)

    SystemsRuntime.put_env(:salix_agent, :group_context_mod, StubGroupContext)

    SystemsRuntime.put_env(:comma_web, :proactive_billing_test_owner, %{
      "surface" => "comma",
      "product_owner_type" => "workspace",
      "product_owner_id" => workspace["id"],
      "billing_account_id" => account_id,
      "salix_group_id" => group_id
    })

    now = SystemsClock.utc_now()

    Repo.insert!(%MemberSourceState{
      profile_id: profile.id,
      source_id: "src_gmail_1",
      toolkit: "gmail",
      app: "Gmail",
      current_keys: [],
      collected_at: now,
      baseline_at: DateTime.add(now, -60, :second),
      attempted_at: now
    })

    # Seed an active 20h billing cooldown from a prior insufficient_credits cancel.
    %Oban.Job{
      queue: "comma_external",
      worker: "CommaWeb.ProactiveCheck",
      state: "cancelled",
      args: %{"profile_id" => profile.id},
      errors: [%{"at" => DateTime.to_iso8601(now), "error" => "insufficient_credits"}],
      meta: %{"billing_streak" => 3},
      cancelled_at: DateTime.add(now, -60, :second)
    }
    |> Repo.insert!()

    assert ProactiveCheck.billing_cooldown_active?(profile.id, now)

    # Paid Router model at 0 credits stays blocked by cooldown.
    seed_agent_model!(workspace, workspace["router_agent_id"], %{
      "kind" => "platform",
      "tier" => "worker"
    })

    assert %{"status" => "stalled", "kind" => "billing"} =
             ProactiveCheck.Cooldowns.proactive_health(workspace, profile.id, now)

    assert {:cancel, :billing_cooldown} =
             ProactiveFirstAudit.run(profile.id, "src_gmail_1",
               now: now,
               automatic_fn: fn _group, _uid -> {:ok, true} end
             )

    # Switching to the free Router model unblocks both proactive_health and ProactiveFirstAudit.
    seed_agent_model!(workspace, workspace["router_agent_id"], %{
      "kind" => "platform",
      "tier" => "router"
    })

    assert %{"status" => "ok"} =
             ProactiveCheck.Cooldowns.proactive_health(workspace, profile.id, now)

    assert {:ok, :empty} =
             ProactiveFirstAudit.run(profile.id, "src_gmail_1",
               now: now,
               automatic_fn: fn _group, _uid -> {:ok, true} end
             )
  end

  test "ProactiveCheck.billing_recovered? enforces PlatformRouter billing mode (deduct vs record + hosted model policy) and fail-closed on unserved platform routes",
       %{workspace: workspace, billing_owner: billing_owner} do
    setup_platform_models!()
    SystemsRuntime.put_env(:salix_agent, :group_context_mod, StubGroupContext)
    SystemsRuntime.put_env(:comma_web, :proactive_billing_test_owner, billing_owner)

    tenant_id = workspace["salix_tenant_id"]
    account_id = workspace["billing_account_id"]

    platform = SalixAgent.AccountPool.platform_tenant()

    {:ok, or_key} =
      SalixAgent.AccountPool.create(platform, %{
        "credential_kind" => "provider_api_key",
        "source" => "openrouter",
        "api_key" => "sk-or-v1-platform-router-proactive-test"
      })

    on_exit(fn ->
      PlatformRouter.delete(tenant_id)

      SalixAgent.SubscriptionStore.query(
        "DELETE FROM subscription_accounts WHERE tenant_id = $1 AND id = ANY($2)",
        [platform, [or_key["id"]]]
      )
    end)

    # Seed comma_personal hosted-model policy: allows deepseek-v4.1-flash, restricts gpt-5.6-sol.
    seed_personal_subscription!(account_id, workspace["id"])

    # Put the catalog SKUs in comma_billing_policy to prove PlatformRouter `deduct` never gets free exemption.
    Repo.query!(
      "UPDATE comma_billing_policy SET models = $1 WHERE id = 1",
      [
        [
          %{"provider" => "deepseek", "sku" => "deepseek-flash"},
          %{"provider" => "deepseek", "sku" => "deepseek-v4.1-flash"},
          %{"provider" => "openrouter", "sku" => "deepseek/deepseek-v4.1-flash-1214"},
          %{"provider" => "openai", "sku" => "gpt-5.6-sol"},
          %{"provider" => "openrouter", "sku" => "openai/gpt-5.6-sol"}
        ]
      ]
    )

    seed_agent_model!(workspace, workspace["router_agent_id"], %{
      "kind" => "platform",
      "tier" => "router"
    })

    # 1. platform: true + PlatformRouter billing: "deduct" refuses at 0 credits when no tenant fallback exists.
    {:ok, _} =
      PlatformRouter.put(tenant_id, %{
        "model" => "deepseek-v4.1-flash",
        "billing" => "deduct",
        "allow_paid" => false
      })

    assert {:ok, 1} = PlatformRouter.apply(tenant_id)

    assert {:error, :insufficient_credits} =
             ProactiveCheck.Cooldowns.billing_recovery(workspace)

    assert_received {:before_llm_call, deduct_fact_1,
                     {:error, {:billing_unavailable, %{reason: "insufficient_credits"}}}}

    assert deduct_fact_1.settlement == "deduct"

    assert is_binary(deduct_fact_1.request_id) and
             String.starts_with?(deduct_fact_1.request_id, "req-")

    # 1b. With a tenant API key for openrouter: allow_paid: false still returns false; allow_paid: true recovers via tenant fallback.
    {:ok, tenant_key} =
      SalixAgent.AccountPool.create(tenant_id, %{
        "credential_kind" => "provider_api_key",
        "source" => "openrouter",
        "api_key" => "sk-or-v1-tenant-fallback-test"
      })

    on_exit(fn ->
      SalixAgent.SubscriptionStore.query(
        "DELETE FROM subscription_accounts WHERE tenant_id = $1 AND id = ANY($2)",
        [tenant_id, [tenant_key["id"]]]
      )
    end)

    refute ProactiveCheck.billing_recovered?(workspace)

    assert_received {:before_llm_call, deduct_fact_2,
                     {:error, {:billing_unavailable, %{reason: "insufficient_credits"}}}}

    assert is_binary(deduct_fact_2.request_id) and
             String.starts_with?(deduct_fact_2.request_id, "req-")

    refute deduct_fact_1.request_id == deduct_fact_2.request_id

    {:ok, _} =
      PlatformRouter.put(tenant_id, %{
        "model" => "deepseek-v4.1-flash",
        "billing" => "deduct",
        "allow_paid" => true
      })

    assert {:ok, 1} = PlatformRouter.apply(tenant_id)
    assert ProactiveCheck.billing_recovered?(workspace)

    assert_received {:before_llm_call, _deduct_fallback_fact,
                     {:error, {:billing_unavailable, %{reason: "insufficient_credits"}}}}

    # 1c. PlatformRouter.serving == nil falls back to tenant catalog dispatchability (true with allow_paid + tenant key, false without).
    :ok = PlatformRouter.delete(tenant_id)
    assert ProactiveCheck.billing_recovered?(workspace)

    SalixAgent.SubscriptionStore.query(
      "DELETE FROM subscription_accounts WHERE tenant_id = $1 AND id = ANY($2)",
      [tenant_id, [tenant_key["id"]]]
    )

    refute ProactiveCheck.billing_recovered?(workspace)

    # 2. platform: true + PlatformRouter billing: "record" on a policy-allowed model recovers.
    {:ok, _} =
      PlatformRouter.put(tenant_id, %{"model" => "deepseek-v4.1-flash", "billing" => "record"})

    assert {:ok, 1} = PlatformRouter.apply(tenant_id)

    assert ProactiveCheck.billing_recovered?(workspace)
    assert_received {:admit_model, allowed_fact, :ok}
    assert allowed_fact.settlement == "record"

    # 3. platform: true + PlatformRouter billing: "record" on a policy-restricted model is refused.
    {:ok, _} = PlatformRouter.put(tenant_id, %{"model" => "gpt-5.6-sol", "billing" => "record"})
    assert {:ok, 1} = PlatformRouter.apply(tenant_id)

    assert {:error, {:billing_unavailable, "model_not_in_plan"}} =
             ProactiveCheck.Cooldowns.billing_recovery(workspace)

    assert_received {:admit_model, restricted_fact,
                     {:error, {:billing_unavailable, %{reason: "model_not_in_plan"}}}}

    assert restricted_fact.settlement == "record"
    assert restricted_fact.sku == "gpt-5.6-sol"

    # 4. Ordinary free platform tier (non-catalog) still recovers at 0 credits.
    seed_agent_model!(workspace, workspace["router_agent_id"], %{
      "kind" => "platform",
      "tier" => "router"
    })

    assert ProactiveCheck.billing_recovered?(workspace)

    assert_received {:before_llm_call, tier_fact,
                     {:ok, %{allowed?: true, billing_exemption: "free_router_model"}}}

    assert tier_fact.model_purpose == :proactive
    assert tier_fact.provider == "deepseek"
    assert tier_fact.sku == "deepseek-flash"
  end

  test "ProactiveCheck.billing_recovered? checks PlatformRouter.serving even when LLMProvider.provider/1 returns nil (grok-4.3)",
       %{workspace: workspace, billing_owner: billing_owner} do
    setup_platform_models!()
    SystemsRuntime.put_env(:salix_agent, :group_context_mod, StubGroupContext)
    SystemsRuntime.put_env(:comma_web, :proactive_billing_test_owner, billing_owner)

    assert is_nil(SalixAgent.LLMProvider.provider(%{"model" => "grok-4.3"}))

    tenant_id = workspace["salix_tenant_id"]
    account_id = workspace["billing_account_id"]
    platform = SalixAgent.AccountPool.platform_tenant()

    {:ok, or_key} =
      SalixAgent.AccountPool.create(platform, %{
        "credential_kind" => "provider_api_key",
        "source" => "openrouter",
        "api_key" => "sk-or-v1-platform-router-grok-test"
      })

    on_exit(fn ->
      PlatformRouter.delete(tenant_id)

      SalixAgent.SubscriptionStore.query(
        "DELETE FROM subscription_accounts WHERE tenant_id = $1 AND id = ANY($2)",
        [platform, [or_key["id"]]]
      )
    end)

    seed_agent_model!(workspace, workspace["router_agent_id"], %{
      "kind" => "platform",
      "tier" => "router"
    })

    {:ok, _} = PlatformRouter.put(tenant_id, %{"model" => "grok-4.3", "billing" => "record"})
    assert {:ok, 1} = PlatformRouter.apply(tenant_id)

    # Unrestricted policy at 0 credits recovers via PlatformRouter record admission (not :billing_probe).
    assert ProactiveCheck.billing_recovered?(workspace)
    assert_received {:admit_model, grok_fact_1, :ok}
    assert grok_fact_1.settlement == "record"
    assert grok_fact_1.provider == nil
    assert grok_fact_1.sku == "grok-4.3"

    assert is_binary(grok_fact_1.request_id) and
             String.starts_with?(grok_fact_1.request_id, "req-")

    # Restricted comma_personal policy refuses grok-4.3 even in PlatformRouter record mode.
    seed_personal_subscription!(account_id, workspace["id"])
    refute ProactiveCheck.billing_recovered?(workspace)

    assert_received {:admit_model, grok_fact_2,
                     {:error, {:billing_unavailable, %{reason: "model_not_in_plan"}}}}

    assert is_binary(grok_fact_2.request_id) and
             String.starts_with?(grok_fact_2.request_id, "req-")

    refute grok_fact_1.request_id == grok_fact_2.request_id
  end

  test "MemberSourceIngest single-source webhook stays blocked on paid Router model during billing_cooldown and recovers with bypass_billing_cooldown on free Router model" do
    f = LocalRecommendationFlowSupport.withdrawal_fixture!()
    setup_platform_models!()
    {:ok, profile} = Recommendations.get_runtime_profile(f.workspace["id"], f.user["id"])

    %{rows: [[account_id]]} =
      Ecto.Adapters.SQL.query!(
        BillingCore.Repo,
        """
        SELECT id FROM billing_accounts
        WHERE surface = 'comma' AND product_owner_type = 'workspace' AND product_owner_id = $1
        """,
        [f.workspace["id"]]
      )

    from(w in Workspace, where: w.id == ^f.workspace["id"])
    |> Repo.update_all(set: [billing_owner_id: account_id])

    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      "UPDATE billing_accounts SET status = 'active' WHERE id = $1",
      [account_id]
    )

    now = SystemsClock.utc_now()

    %Oban.Job{
      queue: "comma_external",
      worker: "CommaWeb.ProactiveCheck",
      state: "cancelled",
      args: %{"profile_id" => profile.id},
      errors: [%{"at" => DateTime.to_iso8601(now), "error" => "insufficient_credits"}],
      meta: %{"billing_streak" => 3},
      cancelled_at: DateTime.add(now, -60, :second)
    }
    |> Repo.insert!()

    assert ProactiveCheck.billing_cooldown_active?(profile.id, now)

    slack = SystemsRuntime.get_env(:comma_web, :member_slack_test)

    SystemsRuntime.put_env(
      :comma_web,
      :member_slack_test,
      Map.put(slack, :direct, [f.approval.("992")])
    )

    # 1. Paid Router model at 0 credits: single-source webhook is skipped by cooldown.
    seed_agent_model!(f.workspace, f.workspace["router_agent_id"], %{
      "kind" => "platform",
      "tier" => "worker"
    })

    refute ProactiveCheck.billing_recovered?(f.workspace)

    assert :ok =
             MemberSourceIngest.perform(%Oban.Job{
               args: %{"profile_id" => profile.id, "source_id" => f.account}
             })

    assert f.pending.() == []

    refute Repo.exists?(
             from(j in Oban.Job,
               where:
                 j.worker == "CommaWeb.ProactiveCheck" and j.state == "available" and
                   fragment("?->>'profile_id' = ?", j.args, ^profile.id)
             )
           )

    # 2. Free Router model at 0 credits: webhook ingests and passes bypass_billing_cooldown to ProactiveCheck.
    seed_agent_model!(f.workspace, f.workspace["router_agent_id"], %{
      "kind" => "platform",
      "tier" => "router"
    })

    assert ProactiveCheck.billing_recovered?(f.workspace)

    assert :ok =
             MemberSourceIngest.perform(%Oban.Job{
               args: %{"profile_id" => profile.id, "source_id" => f.account}
             })

    assert length(f.pending.()) == 1

    assert Repo.exists?(
             from(j in Oban.Job,
               where:
                 j.worker == "CommaWeb.ProactiveCheck" and j.state == "available" and
                   fragment("?->>'profile_id' = ?", j.args, ^profile.id)
             )
           )
  end

  defp setup_platform_models! do
    platform = SalixAgent.AccountPool.platform_tenant()
    key = SalixStore.Keys.ctl_system_platform_models()
    prev_platform_models = SalixStore.S3.get(key)

    {:ok, free_profile} =
      SalixAgent.AccountPool.create(platform, %{
        "credential_kind" => "provider_api_key",
        "source" => "custom",
        "api_key" => "sk-platform-deepseek-test",
        "base_url" => "https://api.deepseek.com/v1",
        "protocol" => "chat_completions",
        "models" => ["deepseek-flash"]
      })

    {:ok, paid_profile} =
      SalixAgent.AccountPool.create(platform, %{
        "credential_kind" => "provider_api_key",
        "source" => "custom",
        "api_key" => "sk-platform-openai-test",
        "base_url" => "https://api.openai.com/v1",
        "protocol" => "chat_completions",
        "models" => ["gpt-5.4"]
      })

    created_ids = [free_profile["id"], paid_profile["id"]]

    on_exit(fn ->
      case prev_platform_models do
        {:ok, %{body: bytes}} when is_binary(bytes) -> SalixStore.S3.put(key, bytes)
        _ -> SalixStore.S3.delete(key)
      end

      SalixAgent.SubscriptionStore.query(
        "DELETE FROM subscription_accounts WHERE tenant_id = $1 AND id = ANY($2)",
        [platform, created_ids]
      )
    end)

    {:ok, _} =
      SalixAgent.PlatformModels.put(%{
        "tiers" => %{
          "router" => %{"profile_id" => free_profile["id"], "model" => "deepseek-flash"},
          "worker" => %{"profile_id" => paid_profile["id"], "model" => "gpt-5.4"}
        }
      })

    :ok
  end

  defp seed_personal_subscription!(account_id, workspace_id) do
    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      """
      INSERT INTO billing_packages (code, surface, name, status, inserted_at, updated_at)
      VALUES ('comma_personal', 'comma', 'comma_personal', 'active', now(), now())
      ON CONFLICT (code) DO NOTHING
      """,
      []
    )

    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      """
      INSERT INTO billing_package_versions (
        id, package_code, version, surface, kind, billing_period, grant_credits,
        grant_period, currency, amount_minor, usage_policy, effective_at, status,
        inserted_at
      ) VALUES (
        'pkgv_proactive_personal', 'comma_personal', 'proactive-test-v1', 'comma', 'subscription',
        'month', 0, 'current_period', 'usd', 990, '{}'::jsonb,
        '2026-01-01 00:00:00Z'::timestamptz, 'active', now()
      )
      ON CONFLICT (package_code, version) DO NOTHING
      """,
      []
    )

    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      """
      INSERT INTO billing_subscriptions (
        id, billing_account_id, surface, product_owner_type, product_owner_id,
        package_code, package_version, source_type, source_id, source_event_id,
        idempotency_key, status
      ) VALUES (
        'sub_' || $1, $1, 'comma', 'workspace', $2, 'comma_personal', 'proactive-test-v1',
        'stripe_subscription', 'sub_' || $1, 'sub_' || $1, 'sub_' || $1, 'active'
      )
      """,
      [account_id, workspace_id]
    )

    :ok
  end

  defp seed_agent_model!(workspace, agent_id, model_choice) do
    case AgentControl.get_record(agent_id) do
      {:ok, _record} ->
        {:ok, _} = AgentControl.update(agent_id, %{"model" => model_choice})

      _ ->
        {:ok, _} =
          AgentControl.create_preallocated(
            %{
              "group_id" => workspace["default_group_id"],
              "name" => "Proactive Test Agent",
              "role" => "router",
              "model" => model_choice
            },
            workspace["salix_tenant_id"],
            agent_id
          )
    end

    :ok
  end

  defp restore_env(app, key, nil), do: SystemsRuntime.delete_env(app, key)
  defp restore_env(app, key, value), do: SystemsRuntime.put_env(app, key, value)
end
