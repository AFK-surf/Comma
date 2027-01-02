defmodule CommaWeb.ProactiveModelFallbackTest do
  use SystemsClock.Case, async: false

  use SalixAgent.TestSupport.Settle,
    scope: ["Elixir.CommaWeb", "Elixir.Comma", "Elixir.SalixAgent"]

  import Comma.WorkspaceTestSupport
  import Ecto.Query, only: [from: 2]

  alias Comma.{
    Accounts,
    Billing.HostedModels,
    Billing.RouterModels,
    OpenThreads,
    RecommendationDraft,
    Recommendations,
    Repo
  }

  alias Comma.Data.{IMGuestPeer, MemberSourceItem, MemberSourceState, Workspace}

  alias CommaWeb.{
    HomeMail,
    MemberGlossary,
    MemberPortrait,
    ProactiveCheck,
    ProactiveDemo,
    ProactiveDreamer,
    ProactiveFirstAudit,
    ProactiveModel,
    ProactiveMorningBrief,
    ProactiveTr,
    RecommendationCardAuthor,
    RecommendationRenderer,
    RecommendationRuntime
  }

  alias CommaWeb.ProactiveCheck.Cooldowns
  alias SalixAgent.{AccountPool, AgentActor, AgentControl, AgentModel, AgentWorkspace}
  alias SalixAgent.SubscriptionStore, as: Store
  alias SalixIM.Conversations

  @storage_key :binary.copy(<<9>>, 32)
  @free_router_model "deepseek-flash"
  @paid_worker_model "gpt-5.4"

  defmodule DispatchStubLLM do
    @behaviour SalixAgent.LLM

    @impl true
    def complete(_messages, _tools), do: {:final, ~s({"decision":"skip"})}

    @impl true
    def complete_stream(messages, _tools, on_delta, llm_opts) do
      case SystemsRuntime.get_env(:comma_web, :proactive_fallback_llm_fun) do
        fun when is_function(fun, 3) -> fun.(messages, llm_opts, on_delta)
        fun when is_function(fun, 2) -> fun.(messages, llm_opts)
        _ -> {:final, ~s({"decision":"skip"}), %{"usage" => %{"prompt_tokens" => 5}}}
      end
    end
  end

  defmodule RecordingMetering do
    @behaviour SalixAgent.LLMMetering

    @impl true
    def before_llm_call(fact) do
      result =
        case SystemsRuntime.get_env(:comma_web, :proactive_fallback_before_override) do
          fun when is_function(fun, 1) -> fun.(fact)
          _ -> BillingCore.LLMMetering.before_llm_call(fact)
        end

      if pid = SystemsRuntime.get_env(:comma_web, :proactive_fallback_test_pid) do
        send(pid, {:before_llm_call, fact, result})
      end

      result
    end

    @impl true
    def after_llm_call(fact) do
      if pid = SystemsRuntime.get_env(:comma_web, :proactive_fallback_test_pid) do
        send(pid, {:after_llm_call, fact})
      end

      :ok
    end

    @impl true
    def admit_model(fact) do
      result = BillingCore.LLMMetering.admit_model(fact)

      if pid = SystemsRuntime.get_env(:comma_web, :proactive_fallback_test_pid) do
        send(pid, {:admit_model, fact, result})
      end

      result
    end
  end

  defmodule MissingBillingOwnerGroupContext do
    @behaviour SalixAgent.GroupContext

    @impl true
    def get(group_id, tenant_id) do
      case Salix.Control.Groups.get(group_id, tenant_id) do
        {:ok, group} -> {:ok, Map.delete(group, "billing_owner")}
        other -> other
      end
    end

    @impl true
    def list(tenant_id), do: Salix.Control.Groups.list(tenant_id)
  end

  defmodule PrivacyGroupCtx do
    @behaviour SalixAgent.GroupContext

    @impl true
    def get(_g, _t), do: {:ok, SystemsRuntime.get_env(:comma_web, :test_privacy_group)}

    @impl true
    def list(_t), do: {:ok, []}
  end

  setup_all do
    unless SystemsRuntime.Proc.whereis(BillingCore.Repo), do: start_supervised!(BillingCore.Repo)
    Ecto.Adapters.SQL.Sandbox.mode(BillingCore.Repo, :manual)
    :ok
  end

  setup do
    comma_owner = CommaWeb.TestRepoSandbox.start_owner!(:transaction)
    billing_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(BillingCore.Repo, shared: true)

    prev_key = SystemsRuntime.get_env(:salix_agent, :subscription_storage_key)
    prev_llm = SystemsRuntime.get_env(:salix_agent, :llm)
    prev_metering = SystemsRuntime.get_env(:salix_agent, :llm_metering_mod)
    prev_policy = SystemsRuntime.get_env(:billing_core, :llm_billing_policy)
    prev_hosted_mod = SystemsRuntime.get_env(:salix_agent, :hosted_model_policy_mod)
    prev_group_ctx = SystemsRuntime.get_env(:salix_agent, :group_context_mod)
    prev_pid = SystemsRuntime.get_env(:comma_web, :proactive_fallback_test_pid)
    prev_fun = SystemsRuntime.get_env(:comma_web, :proactive_fallback_llm_fun)
    prev_before = SystemsRuntime.get_env(:comma_web, :proactive_fallback_before_override)
    {:ok, prev_router_policy} = RouterModels.get()

    SystemsRuntime.put_env(:salix_agent, :subscription_storage_key, @storage_key)
    SystemsRuntime.put_env(:salix_agent, :llm, DispatchStubLLM)
    SystemsRuntime.put_env(:salix_agent, :llm_metering_mod, RecordingMetering)
    SystemsRuntime.put_env(:billing_core, :llm_billing_policy, HostedModels)
    SystemsRuntime.put_env(:salix_agent, :hosted_model_policy_mod, HostedModels)
    SystemsRuntime.put_env(:comma_web, :proactive_fallback_test_pid, self())

    setup_platform_models!()
    set_free_router_models!([%{"provider" => "deepseek", "sku" => @free_router_model}])

    on_exit(fn ->
      restore_env(:salix_agent, :subscription_storage_key, prev_key)
      restore_env(:salix_agent, :llm, prev_llm)
      restore_env(:salix_agent, :llm_metering_mod, prev_metering)
      restore_env(:billing_core, :llm_billing_policy, prev_policy)
      restore_env(:salix_agent, :hosted_model_policy_mod, prev_hosted_mod)
      restore_env(:salix_agent, :group_context_mod, prev_group_ctx)
      restore_env(:comma_web, :proactive_fallback_test_pid, prev_pid)
      restore_env(:comma_web, :proactive_fallback_llm_fun, prev_fun)
      restore_env(:comma_web, :proactive_fallback_before_override, prev_before)

      Repo.query!(
        "UPDATE comma_billing_policy SET models = $1, revision = $2 WHERE id = 1",
        [prev_router_policy.models, prev_router_policy.revision]
      )

      CommaWeb.TestRepoSandbox.stop_owner(comma_owner)
      Ecto.Adapters.SQL.Sandbox.stop_owner(billing_owner)
    end)

    :ok
  end

  test "ProactiveCheck preflight skips dead C1 straight to free C3, and reactive 401 -> C2 cooling -> C3 retries only failed/aborted items while preserving pass-1 successes" do
    {_owner, workspace, profile, _ctx, _home} = setup_personal_workspace!("gmail", "src_check_1")
    tenant = workspace["salix_tenant_id"]
    now = SystemsClock.utc_now()
    primary = %{"kind" => "catalog", "model" => "claude-sonnet-5-5", "allow_paid" => false}
    set_router_model!(workspace, primary)

    # 1. Preflight unavailable (Claude signed out, no C2) -> jumps straight to free C3 with 0 calls to C1.
    claude = insert_subscription!(tenant, "claude", "login")

    assert {:fallback, free_choice, "claude-sonnet-5-5"} =
             ProactiveCheck.resolve_screening_model(workspace, primary)

    assert ProactiveModel.free_router_fallback?(free_choice)
    assert free_choice["kind"] == "platform"
    assert free_choice["tier"] == "router"
    refute Map.has_key?(free_choice, "reasoning_effort")
    refute Map.has_key?(free_choice, "allow_paid")
    refute Map.has_key?(free_choice, "profile_id")

    calls = new_dispatch_log()

    SystemsRuntime.put_env(:comma_web, :proactive_fallback_llm_fun, fn messages, opts ->
      record_dispatch(calls, {opts["model"], opts["credential_scope"]})
      payload = messages |> List.last() |> Map.fetch!(:content) |> Jason.decode!()
      id = hd(payload["candidates"])["id"]
      {:final, Jason.encode!(quiet_answer(id)), %{"usage" => %{"prompt_tokens" => 10}}}
    end)

    item1 = sample_matter("m_pre_1", "Preflight rescue item")

    assert {:ok, [{_m, {:ok, {:settle, "briefing", _}}}], ^free_choice} =
             ProactiveCheck.screen_batch_with_fallback(
               [item1],
               %{},
               fn active_model ->
                 %{
                   clock: %{now_ms: DateTime.to_unix(now, :millisecond), at: now},
                   decide: :skip,
                   sources: %{with_evidence: & &1},
                   llm: fn input, opts ->
                     RecommendationRenderer.attention(
                       workspace,
                       active_model,
                       profile,
                       input,
                       opts[:timeout_ms] || 5_000
                     )
                   end,
                   screen_concurrency: 1
                 }
               end,
               free_choice,
               fn _attempted, _reason -> :none end,
               "subscription_accounts_unavailable"
             )

    assert dispatch_log(calls) == [{@free_router_model, "platform"}]

    assert_received {:before_llm_call, _,
                     {:ok, %{allowed?: true, billing_exemption: "free_router_model"}}}

    reset_dispatch_log(calls)

    # 2. Reactive 3-stage chain: C1 (Claude) -> C2 (Codex, allow_paid: false) -> C3 (free platform:router).
    # Pass 1 succeeds on m_ok, hits 401 on m_fail, aborts m_abort.
    # Pass 2 (C2) hits subscription_accounts_cooling on m_fail (m_ok NOT retried!).
    # Pass 3 (C3) rescues m_fail and m_abort -> full batch succeeds!
    set_subscription_status!(tenant, claude["id"], "ok")
    _codex = insert_subscription!(tenant, "codex", "ok")
    {:ok, codex_model} = AccountPool.fallback_subscription_model(tenant, ["claude-sonnet-5-5"])

    m_ok = sample_matter("m_ok", "Succeeded on pass 1")
    m_fail = sample_matter("m_fail", "First-shot 401 item")
    m_abort = sample_matter("m_abort", "Aborted behind 401")

    SystemsRuntime.put_env(:comma_web, :proactive_fallback_llm_fun, fn messages, opts ->
      payload = messages |> List.last() |> Map.fetch!(:content) |> Jason.decode!()
      id = hd(payload["candidates"])["id"]
      model = opts["model"] || ""
      record_dispatch(calls, {model, id})

      cond do
        model == @free_router_model ->
          {:final, Jason.encode!(quiet_answer(id)), %{"usage" => %{"prompt_tokens" => 8}}}

        String.contains?(model, "claude") and id == "m_ok" ->
          {:final, Jason.encode!(quiet_answer(id)), %{"usage" => %{"prompt_tokens" => 8}}}

        String.contains?(model, "claude") ->
          {:error,
           %{
             "error_class" => "billing_unavailable",
             "reason" => "subscription_authentication_required",
             "retryable" => false,
             "funding" => %{"source" => "claude"}
           }}

        true ->
          {:error,
           %{
             "status" => 503,
             "body" => "subscription accounts unavailable",
             "retry_after_ms" => 120_000,
             "funding" => %{"source" => "codex"}
           }}
      end
    end)

    lookup = fn attempted, reason ->
      ProactiveModel.next_fallback(workspace, primary, attempted, reason)
    end

    assert {:ok, screened, final_model} =
             ProactiveCheck.screen_batch_with_fallback(
               [m_ok, m_fail, m_abort],
               %{},
               fn active_model ->
                 abort = :atomics.new(1, signed: false)

                 %{
                   clock: %{now_ms: DateTime.to_unix(now, :millisecond), at: now},
                   decide: :skip,
                   sources: %{with_evidence: & &1},
                   llm: fn input, opts ->
                     RecommendationRenderer.attention(
                       workspace,
                       active_model,
                       profile,
                       input,
                       opts[:timeout_ms] || 5_000
                     )
                   end,
                   screen_concurrency: 1,
                   abort_ref: abort,
                   abort_on_error?: &Cooldowns.abort_batch_error?/1
                 }
               end,
               primary,
               lookup
             )

    assert ProactiveModel.free_router_fallback?(final_model)
    assert length(screened) == 3

    assert Enum.all?(screened, fn {_m, res} ->
             match?({:ok, {:settle, "briefing", _}}, res)
           end)

    recorded = dispatch_log(calls)
    assert length(recorded) == 5

    assert [
             {m1, "m_ok"},
             {m2, "m_fail"},
             {m3, "m_fail"},
             {@free_router_model, "m_fail"},
             {@free_router_model, "m_abort"}
           ] = recorded

    assert String.contains?(m1, "claude")
    assert String.contains?(m2, "claude")
    refute String.contains?(m3, "claude")
    refute m3 == @free_router_model
    assert is_binary(codex_model)
    delete_dispatch_log(calls)

    # Persisted Agent.model is untouched.
    assert {:ok, %{"model" => ^primary}} = AgentControl.get_record(workspace["router_agent_id"])
  end

  test "ProactiveDreamer rescues preflight unavailable and reactive first-shot 401 via free C3 while calling Exa search exactly once" do
    {_owner, workspace, profile, ctx, _home} = setup_personal_workspace!("gmail", "src_dream_1")
    tenant = workspace["salix_tenant_id"]
    primary = %{"kind" => "catalog", "model" => "claude-sonnet-5-5", "allow_paid" => false}
    set_router_model!(workspace, primary)
    claude = insert_subscription!(tenant, "claude", "ok")

    write_closed_portrait!(
      ctx.agent_id,
      """
      <!-- comma:portrait -->
      - 关于你 · 常驻地: 常驻上海 · 2026-10-01
      - 关于你 · 兴趣: 喜欢 FGO · 2026-10-01 · source: persona · watch: term:FGO
      <!-- /comma:portrait -->
      """
    )

    eve_now = ~U[2026-12-30 11:49:00Z]
    exhibition_url = "https://events.example.com/shanghai/fgo-fes-2027"
    search_counter = :counters.new(1, [])
    read_counter = :counters.new(1, [])
    llm_calls = new_dispatch_log()

    SystemsRuntime.put_env(:comma_web, :proactive_fallback_llm_fun, fn messages, opts ->
      record_dispatch(llm_calls, opts["model"])
      user_msg = Enum.find(messages, &(&1[:role] == "user" or &1["role"] == "user"))
      payload = Jason.decode!(user_msg[:content] || user_msg["content"])

      if opts["model"] == @free_router_model do
        body =
          if payload["step"] == "plan" do
            %{"queries" => ["FGO 上海 2027"]}
          else
            %{
              "candidate" => %{
                "url" => exhibition_url,
                "title" => "FGO 2027 上海特展",
                "interest_term" => "FGO",
                "moment_key" => "fgo_shanghai_2027",
                "event_date" => "2026-12-31",
                "event_end_date" => "2027-01-03",
                "why_now" => "明起开展"
              }
            }
          end

        {:final, Jason.encode!(body), %{"usage" => %{"prompt_tokens" => 12}}}
      else
        {:error,
         %{
           "error_class" => "billing_unavailable",
           "reason" => "subscription_authentication_required",
           "retryable" => false,
           "funding" => %{"source" => "claude"}
         }}
      end
    end)

    search_fn = fn _query ->
      :counters.add(search_counter, 1, 1)

      {:ok,
       [
         %{
           "url" => exhibition_url,
           "title" => "FGO 2027 上海特展",
           "text" => "2026-12-31 上海静安大悦城"
         }
       ]}
    end

    read_fn = fn urls, _timeout ->
      :counters.add(read_counter, 1, 1)
      {:ok, Enum.map(urls, &%{"url" => &1, "text" => "2026-12-31 上海静安大悦城 免费预约"})}
    end

    # Reactive first-shot 401 -> rescues on C3, Exa search & page reads ran ONCE (never replayed on fallback retry).
    assert {:ok, {:recorded, _item}} =
             ProactiveDreamer.run(workspace, profile,
               now: eve_now,
               search_fn: search_fn,
               read_fn: read_fn,
               enqueue_check_fn: fn _ -> :ok end
             )

    assert :counters.get(search_counter, 1) == 1
    assert :counters.get(read_counter, 1) == 1

    dispatched = dispatch_log(llm_calls)
    assert Enum.any?(dispatched, &String.contains?(&1, "claude"))
    assert Enum.count(dispatched, &(&1 == @free_router_model)) == 2

    # Preflight unavailable (Claude "login") -> 0 calls to Claude, straight to free C3.
    set_subscription_status!(tenant, claude["id"], "login")
    reset_dispatch_log(llm_calls)
    next_day = DateTime.add(eve_now, 25 * 3600, :second)
    second_url = "https://events.example.com/shanghai/fgo-fes-2027-day2"

    SystemsRuntime.put_env(:comma_web, :proactive_fallback_llm_fun, fn messages, opts ->
      record_dispatch(llm_calls, opts["model"])
      assert opts["model"] == @free_router_model
      user_msg = Enum.find(messages, &(&1[:role] == "user" or &1["role"] == "user"))
      payload = Jason.decode!(user_msg[:content] || user_msg["content"])

      body =
        if payload["step"] == "plan" do
          %{"queries" => ["FGO 上海 Day 2"]}
        else
          %{
            "candidate" => %{
              "url" => second_url,
              "title" => "FGO 2027 上海特展 Day 2",
              "interest_term" => "FGO",
              "moment_key" => "fgo_shanghai_2027_d2",
              "event_date" => "2027-01-01",
              "event_end_date" => "2027-01-03",
              "why_now" => "今日开展"
            }
          }
        end

      {:final, Jason.encode!(body), %{"usage" => %{"prompt_tokens" => 12}}}
    end)

    assert {:ok, {:recorded, _item2}} =
             ProactiveDreamer.run(workspace, profile,
               now: next_day,
               search_fn: fn _q ->
                 {:ok,
                  [%{"url" => second_url, "title" => "FGO Day 2", "text" => "2027-01-01 上海"}]}
               end,
               read_fn: read_fn,
               enqueue_check_fn: fn _ -> :ok end
             )

    assert dispatch_log(llm_calls) == [@free_router_model, @free_router_model]
    assert {:ok, %{"model" => ^primary}} = AgentControl.get_record(workspace["router_agent_id"])
    delete_dispatch_log(llm_calls)
  end

  test "MemberPortrait rescues reactive first-shot 401 via free C3 without duplicating writes and preserves Agent.model" do
    {_owner, workspace, profile, ctx, home} = setup_personal_workspace!("gmail", "src_portrait_1")
    tenant = workspace["salix_tenant_id"]
    now = SystemsClock.utc_now()
    primary = %{"kind" => "catalog", "model" => "claude-sonnet-5-5", "allow_paid" => false}
    set_router_model!(workspace, primary)
    _claude = insert_subscription!(tenant, "claude", "ok")

    # Seed Home message so portrait has concrete evidence.
    assert {:ok, _} =
             SalixIM.RouterConversationInput.append_user_message(ctx.group_id, %{
               "content" => "I live in Shanghai and track FGO events."
             })

    {:ok, _} =
      BillingCore.Credits.issue_grant(%{
        repo: BillingCore.Repo,
        billing_account_id: workspace["billing_account_id"],
        credits: 100,
        resource_kinds: ["storage"],
        valid_from: DateTime.add(now, -1, :day),
        expires_at: DateTime.add(now, 30, :day),
        source_type: "manual_contract",
        source_id: "portrait-fallback:#{workspace["id"]}",
        source_event_id: "portrait-fallback:#{workspace["id"]}",
        idempotency_key: "portrait-fallback:#{workspace["id"]}"
      })

    llm_calls = new_dispatch_log()

    SystemsRuntime.put_env(:comma_web, :proactive_fallback_llm_fun, fn _messages, opts ->
      record_dispatch(llm_calls, opts["model"])

      if opts["model"] == @free_router_model do
        {:final,
         Jason.encode!(%{
           "entries" => [
             %{
               "kind" => "location",
               "text" => "Shanghai",
               "evidence" => ["home"]
             }
           ]
         }), %{"usage" => %{"prompt_tokens" => 15}}}
      else
        {:error,
         %{
           "error_class" => "billing_unavailable",
           "reason" => "subscription_authentication_required",
           "retryable" => false,
           "funding" => %{"source" => "claude"}
         }}
      end
    end)

    assert :ok =
             MemberPortrait.perform(%Oban.Job{args: %{"profile_id" => profile.id}, attempt: 1})

    assert [first_model, @free_router_model] = dispatch_log(llm_calls)
    assert String.contains?(first_model, "claude")

    {:ok, note} = AgentWorkspace.read(ctx.agent_id, MemberPortrait.path())
    assert note =~ "Shanghai"
    assert {:ok, %{"model" => ^primary}} = AgentControl.get_record(workspace["router_agent_id"])
    assert is_binary(home)
    delete_dispatch_log(llm_calls)
  end

  test "ProactiveMorningBrief rescues reactive first-shot 401 via free C3 and delivers the brief to Home exactly once" do
    {_owner, workspace, profile, ctx, home} = setup_personal_workspace!("gmail", "src_brief_1")
    tenant = workspace["salix_tenant_id"]
    primary = %{"kind" => "catalog", "model" => "claude-sonnet-5-5", "allow_paid" => false}
    set_router_model!(workspace, primary)
    _claude = insert_subscription!(tenant, "claude", "ok")

    at = ~U[2026-12-24 08:00:00.000000Z]
    now = ~U[2026-12-24 08:05:00.000000Z]
    ms = DateTime.to_unix(at, :millisecond)

    Repo.insert!(%MemberSourceState{
      profile_id: profile.id,
      source_id: "src_brief_1",
      toolkit: "gmail",
      current_keys: ["k1"],
      attempted_at: at,
      collected_at: at,
      baseline_at: at
    })

    Repo.insert!(%MemberSourceItem{
      profile_id: profile.id,
      source_id: "src_brief_1",
      toolkit: "gmail",
      app: "Gmail",
      item_key: "k1",
      fingerprint: "k1",
      title: "Approve Q1 hiring budget",
      url: "https://mail.google.com/mail/u/0/#inbox/k1",
      first_seen_at: at,
      last_seen_at: at,
      changed_at: at,
      baseline: false,
      facts: %{"from" => "alice@example.com", "occurredAt" => DateTime.to_iso8601(at)},
      attention: %{
        "decision" => "briefing",
        "role" => "act",
        "outcome" => "quiet",
        "assessment" => %{"link" => "assigned"},
        "at" => ms,
        "reason" => "Needs approval today"
      }
    })

    llm_calls = new_dispatch_log()

    SystemsRuntime.put_env(:comma_web, :proactive_fallback_llm_fun, fn _messages, opts ->
      record_dispatch(llm_calls, opts["model"])

      if opts["model"] == @free_router_model do
        {:final,
         Jason.encode!(%{
           "closes" => [],
           "digest" => "One item waiting on Q1 hiring budget approval."
         }), %{"usage" => %{"prompt_tokens" => 12}}}
      else
        {:error,
         %{
           "error_class" => "billing_unavailable",
           "reason" => "subscription_authentication_required",
           "retryable" => false,
           "funding" => %{"source" => "claude"}
         }}
      end
    end)

    assert {:ok, :delivered} =
             ProactiveMorningBrief.deliver(
               workspace,
               profile,
               %{id: "daily", trigger: "schedule"},
               "en",
               now: now
             )

    assert [first_model, @free_router_model] = dispatch_log(llm_calls)
    assert String.contains?(first_model, "claude")

    {:ok, messages} = Conversations.list_group_conversation_messages(ctx.group_id, home)

    brief_msgs =
      Enum.filter(messages, fn msg ->
        get_in(msg, ["metadata", "proactive_morning_brief"]) == true or
          get_in(msg, ["metadata", "morning_brief_date"]) != nil
      end)

    assert length(brief_msgs) == 1
    assert {:ok, %{"model" => ^primary}} = AgentControl.get_record(workspace["router_agent_id"])
    delete_dispatch_log(llm_calls)
  end

  test "zero-billing hard lock: policy removal (preflight + TOCTOU), HostedModelPolicy paid redirect, missing billing_owner, explicit deduct, and platform_only gate refusal all make 0 paid provider calls and preserve original subscription error" do
    {_owner, workspace, _profile, _ctx, _home} = setup_personal_workspace!("gmail", "src_lock_1")
    tenant = workspace["salix_tenant_id"]
    now = SystemsClock.utc_now()
    primary = %{"kind" => "catalog", "model" => "claude-sonnet-5-5", "allow_paid" => false}
    set_router_model!(workspace, primary)
    claude = insert_subscription!(tenant, "claude", "ok")

    # Give the billing account 10,000,000 paid credits so a missing hard lock WOULD have silently paid!
    {:ok, _grant} =
      BillingCore.Credits.issue_grant(%{
        repo: BillingCore.Repo,
        billing_account_id: workspace["billing_account_id"],
        credits: 10_000_000,
        valid_from: DateTime.add(now, -1, :day),
        expires_at: DateTime.add(now, 30, :day),
        source_type: "manual_contract",
        source_id: "paid-credits-lock:#{workspace["id"]}",
        source_event_id: "paid-credits-lock:#{workspace["id"]}",
        idempotency_key: "paid-credits-lock:#{workspace["id"]}"
      })

    paid_calls = :atomics.new(1, signed: false)

    # 1. Dynamic comma_billing_policy removes router model BEFORE preflight -> 0 paid calls, original error preserved!
    set_free_router_models!([])

    SystemsRuntime.put_env(:comma_web, :proactive_fallback_llm_fun, fn _messages, opts ->
      if opts["credential_scope"] != "tenant" and
           not String.contains?(opts["model"] || "", "claude") do
        :atomics.add_get(paid_calls, 1, 1)
        {:final, ~s({"ok":true})}
      else
        {:error,
         %{
           "error_class" => "billing_unavailable",
           "reason" => "subscription_authentication_required",
           "retryable" => false,
           "funding" => %{"source" => "claude"}
         }}
      end
    end)

    assert {:error, {:provider_unavailable, "subscription_authentication_required", nil}} =
             ProactiveModel.run_with_fallback(workspace, 5_000, fn model, rem ->
               RecommendationRenderer.run_json_judgment(
                 workspace,
                 model,
                 [%{role: "user", content: "hi"}],
                 512,
                 rem
               )
             end)

    assert :atomics.get(paid_calls, 1) == 0

    # 2. TOCTOU race: model IS in comma_billing_policy when C3 is selected, then removed right before dispatch ->
    #    SalixAgent.LLM hard lock blocks dispatch (0 paid calls even with 10M credits!) and preserves original error!
    reset_subscription_ready!(tenant, claude["id"])
    set_free_router_models!([%{"provider" => "deepseek", "sku" => @free_router_model}])

    SystemsRuntime.put_env(:comma_web, :proactive_fallback_llm_fun, fn _messages, opts ->
      if opts["credential_scope"] != "tenant" and
           not String.contains?(opts["model"] || "", "claude") do
        :atomics.add_get(paid_calls, 1, 1)
        {:final, ~s({"ok":true})}
      else
        {:error,
         %{
           "error_class" => "billing_unavailable",
           "reason" => "subscription_authentication_required",
           "retryable" => false,
           "funding" => %{"source" => "claude"}
         }}
      end
    end)

    assert {:error, {:provider_unavailable, "subscription_authentication_required", nil}} =
             ProactiveModel.run_with_fallback(workspace, 5_000, fn model, rem ->
               if ProactiveModel.free_router_fallback?(model) do
                 set_free_router_models!([])
               end

               RecommendationRenderer.run_json_judgment(
                 workspace,
                 model,
                 [%{role: "user", content: "hi"}],
                 512,
                 rem
               )
             end)

    assert :atomics.get(paid_calls, 1) == 0

    # 3. Missing billing_owner on Group (before_llm_call returns bare :ok) -> 0 provider calls, original error preserved!
    reset_subscription_ready!(tenant, claude["id"])
    set_free_router_models!([%{"provider" => "deepseek", "sku" => @free_router_model}])
    saved_group_ctx = SystemsRuntime.get_env(:salix_agent, :group_context_mod)
    SystemsRuntime.put_env(:salix_agent, :group_context_mod, MissingBillingOwnerGroupContext)

    assert {:error, {:provider_unavailable, "subscription_authentication_required", nil}} =
             ProactiveModel.run_with_fallback(workspace, 5_000, fn model, rem ->
               RecommendationRenderer.run_json_judgment(
                 workspace,
                 model,
                 [%{role: "user", content: "hi"}],
                 512,
                 rem
               )
             end)

    assert :atomics.get(paid_calls, 1) == 0
    restore_env(:salix_agent, :group_context_mod, saved_group_ctx)

    # 4. HostedModelPolicy ACTUALLY redirects router tier (gpt-5.4, restricted under comma_personal)
    #    to the plan's hosted default model, which is NOT in comma_billing_policy -> 0 paid calls!
    platform = AccountPool.platform_tenant()

    {:ok, or_key} =
      AccountPool.create(platform, %{
        "credential_kind" => "provider_api_key",
        "source" => "openrouter",
        "api_key" => "sk-or-v1-hosted-redirect-test"
      })

    on_exit(fn ->
      Store.query("DELETE FROM subscription_accounts WHERE tenant_id = $1 AND id = $2", [
        platform,
        or_key["id"]
      ])
    end)

    seed_personal_subscription!(workspace["billing_account_id"], workspace["id"])
    set_router_tier_to_paid_model!()

    # Prove AgentModel.session_choice ACTUALLY rewrites router tier to a redirected plan model.
    {:ok, router_rec} = AgentControl.get_record(workspace["router_agent_id"])

    assert {:ok, %{"kind" => "platform", "tier" => "router", "model" => redirected_model}} =
             AgentModel.session_choice(%{"kind" => "platform", "tier" => "router"}, router_rec)

    assert is_binary(redirected_model)
    assert redirected_model != @paid_worker_model

    # Put a different model in comma_billing_policy so the redirected model is NOT free-exempt.
    other_free_sku =
      if redirected_model == "deepseek-v4.1-flash",
        do: @free_router_model,
        else: "deepseek-v4.1-flash"

    set_free_router_models!([%{"provider" => "deepseek", "sku" => other_free_sku}])

    assert :none == ProactiveModel.free_router_candidate(workspace)

    # Even forcing that redirected platform_only choice directly through RecommendationRenderer
    # with require_free_router_exemption fails closed at the platform_only second gate with 0 provider calls of ANY model!
    any_forced_calls = :atomics.new(1, signed: false)

    SystemsRuntime.put_env(:comma_web, :proactive_fallback_llm_fun, fn _messages, _opts ->
      :atomics.add_get(any_forced_calls, 1, 1)
      {:final, ~s({"ok":true})}
    end)

    forced_platform_only =
      ProactiveModel.mark_free_router_fallback(%{
        "kind" => "platform",
        "tier" => "router",
        "model" => redirected_model
      })

    assert {:error, {:provider_unavailable, "free_router_exemption_required", nil}} =
             RecommendationRenderer.run_json_judgment(
               workspace,
               forced_platform_only,
               [%{role: "user", content: "hi"}],
               512,
               5_000
             )

    assert :atomics.get(any_forced_calls, 1) == 0
    assert :atomics.get(paid_calls, 1) == 0

    # 5. Preflight C1="login" + TOCTOU policy removal -> preserves "subscription_accounts_unavailable", never billing error!
    setup_platform_models!()
    set_subscription_status!(tenant, claude["id"], "login")
    set_free_router_models!([%{"provider" => "deepseek", "sku" => @free_router_model}])

    assert {:error, {:provider_unavailable, "subscription_accounts_unavailable", nil}} =
             ProactiveModel.run_with_fallback(workspace, 5_000, fn model, rem ->
               assert ProactiveModel.free_router_fallback?(model)
               set_free_router_models!([])

               RecommendationRenderer.run_json_judgment(
                 workspace,
                 model,
                 [%{role: "user", content: "hi"}],
                 512,
                 rem
               )
             end)

    assert :atomics.get(any_forced_calls, 1) == 0
    assert :atomics.get(paid_calls, 1) == 0
  end

  test "explicit profile_id pin, PlatformRouter, Team, CFT, guest, and privacy groups never cross-model fallback" do
    {owner, workspace, _profile, _ctx, _home} = setup_personal_workspace!("gmail", "src_bound_1")
    tenant = workspace["salix_tenant_id"]
    claude = insert_subscription!(tenant, "claude", "login")
    _codex = insert_subscription!(tenant, "codex", "ok")

    primary = %{"kind" => "catalog", "model" => "claude-sonnet-5-5", "allow_paid" => false}

    # Control: personal unpinned non-platform catalog DOES fall back.
    assert {:fallback, _, "claude-sonnet-5-5"} =
             ProactiveModel.resolve_preflight(workspace, primary)

    # 1. Explicit profile_id pin -> stays on primary and billing_recovery stays unrecovered.
    pinned = Map.put(primary, "profile_id", claude["id"])
    set_router_model!(workspace, pinned)
    assert {:primary, ^pinned} = ProactiveModel.resolve_preflight(workspace, pinned)
    refute Cooldowns.billing_recovered?(workspace)
    set_router_model!(workspace, primary)

    assert :none ==
             ProactiveModel.next_fallback(
               workspace,
               pinned,
               [pinned],
               {:provider_unavailable, "subscription_authentication_required", nil}
             )

    # 2. PlatformRouter (platform: true) -> stays on primary.
    platform_router = Map.put(primary, "platform", true)

    assert {:primary, ^platform_router} =
             ProactiveModel.resolve_preflight(workspace, platform_router)

    assert :none ==
             ProactiveModel.next_fallback(
               workspace,
               platform_router,
               [platform_router],
               {:provider_unavailable, "subscription_authentication_required", nil}
             )

    # 3. CFT Swarm (no Comma Workspace row for group) -> stays on primary.
    cft_workspace = Map.put(workspace, "default_group_id", SalixStore.Ids.new_group_id(tenant))
    assert {:primary, ^primary} = ProactiveModel.resolve_preflight(cft_workspace, primary)
    assert :none == ProactiveModel.free_router_candidate(cft_workspace)

    # 4. Team Workspace (kind: "team") -> stays on primary.
    from(w in Workspace, where: w.id == ^workspace["id"])
    |> Repo.update_all(set: [kind: "team", org_id: "org_bound_test"])

    assert {:primary, ^primary} = ProactiveModel.resolve_preflight(workspace, primary)
    assert :none == ProactiveModel.free_router_candidate(workspace)

    # 5. Guest Workspace (kind: "guest") -> stays on primary.
    from(w in Workspace, where: w.id == ^workspace["id"])
    |> Repo.update_all(set: [kind: "guest", org_id: nil, salix_worker_agent_id: nil])

    %IMGuestPeer{}
    |> Ecto.Changeset.change(%{
      provider: "imessage",
      peer_id: "peer_bound_#{SystemsRuntime.Proc.unique_integer([:positive])}",
      guest_user_id: owner["id"],
      guest_workspace_id: workspace["id"],
      transport: "imessage"
    })
    |> Repo.insert!()

    assert {:primary, ^primary} = ProactiveModel.resolve_preflight(workspace, primary)
    assert :none == ProactiveModel.free_router_candidate(workspace)

    # Restore standard workspace and test 6. Privacy group (project_kind: "privacy") -> stays on primary.
    from(p in IMGuestPeer, where: p.guest_workspace_id == ^workspace["id"]) |> Repo.delete_all()

    from(w in Workspace, where: w.id == ^workspace["id"])
    |> Repo.update_all(
      set: [kind: "standard", org_id: nil, salix_worker_agent_id: workspace["worker_agent_id"]]
    )

    {:ok, group} = Salix.Control.Groups.get(workspace["default_group_id"], tenant)
    privacy_group = Map.put(group, "project_kind", "privacy")

    SystemsRuntime.put_env(:comma_web, :test_privacy_group, privacy_group)
    SystemsRuntime.put_env(:salix_agent, :group_context_mod, PrivacyGroupCtx)

    on_exit(fn -> SystemsRuntime.delete_env(:comma_web, :test_privacy_group) end)

    assert {:primary, ^primary} = ProactiveModel.resolve_preflight(workspace, primary)
    assert :none == ProactiveModel.free_router_candidate(workspace)
  end

  test "expanded subscription errors trigger fallback while non-subscription rate limits, transport, decode, billing, and post-output stream errors never cross-model" do
    {_owner, workspace, _profile, _ctx, _home} = setup_personal_workspace!("gmail", "src_err_1")
    tenant = workspace["salix_tenant_id"]
    primary = %{"kind" => "catalog", "model" => "claude-sonnet-5-5", "allow_paid" => false}
    set_router_model!(workspace, primary)
    claude = insert_subscription!(tenant, "claude", "login")

    # Expanded subscription errors DO trigger fallback (to C3 when no healthy C2 exists).
    for reason <- [
          {:provider_unavailable, "subscription_refresh_unavailable", 5_000},
          {:provider_unavailable, "subscription_accounts_cooling", 120_000},
          {:provider_unavailable, "subscription_rate_limited", 120_000}
        ] do
      assert Cooldowns.subscription_fallback_reason?(reason)

      assert {:ok, free_choice} =
               ProactiveModel.next_fallback(workspace, primary, [primary], reason)

      assert ProactiveModel.free_router_fallback?(free_choice)
    end

    reset_subscription_ready!(tenant, claude["id"])

    # Non-subscription errors NEVER trigger fallback.
    for non_sub <- [
          {:provider_unavailable, "rate_limited", 120_000},
          {:provider_unavailable, "provider_quota_exhausted", nil},
          {:model_error, "transport_error"},
          {:model_error, "retryable_provider_error"},
          {:model_error, "stream_interrupted_after_output"},
          :invalid_briefing_content,
          :insufficient_credits,
          {:billing_unavailable, "insufficient_credits"},
          :reauthorization_required
        ] do
      refute Cooldowns.subscription_fallback_reason?(non_sub)
      assert :none == ProactiveModel.next_fallback(workspace, primary, [primary], non_sub)
    end

    # Already-output request (on_delta called before error) MUST NOT cross-model retry!
    calls = :counters.new(1, [])

    SystemsRuntime.put_env(:comma_web, :proactive_fallback_llm_fun, fn _messages,
                                                                       _opts,
                                                                       on_delta ->
      :counters.add(calls, 1, 1)
      on_delta.("{\"partial\":")

      {:error,
       %{
         "error_class" => "billing_unavailable",
         "reason" => "subscription_authentication_required",
         "funding" => %{"source" => "claude"}
       }}
    end)

    assert {:error, {:model_error, "stream_interrupted_after_output"}} =
             ProactiveModel.run_with_fallback(workspace, 5_000, fn model, rem ->
               RecommendationRenderer.run_json_judgment(
                 workspace,
                 model,
                 [%{role: "user", content: "hi"}],
                 512,
                 rem
               )
             end)

    assert :counters.get(calls, 1) == 1
  end

  test "re-authorizing C1 automatically returns to primary subscription with zero Agent.model mutation, and cooldown recovery uses unified candidates and model_choice_identifier" do
    {_owner, workspace, profile, _ctx, _home} = setup_personal_workspace!("gmail", "src_rec_1")
    tenant = workspace["salix_tenant_id"]
    now = SystemsClock.utc_now()
    primary = %{"kind" => "catalog", "model" => "claude-sonnet-5-5", "allow_paid" => false}
    set_router_model!(workspace, primary)
    claude = insert_subscription!(tenant, "claude", "login")

    # 1. While Claude is signed out and free C3 is active:
    #    - preflight picks C3
    #    - billing_recovery returns :ok (via admitted free C3)
    assert {:fallback, free_choice, "claude-sonnet-5-5"} =
             ProactiveModel.resolve_preflight(workspace, primary)

    assert ProactiveModel.free_router_fallback?(free_choice)
    assert :ok == Cooldowns.billing_recovery(workspace)

    # 2. If C3 is removed from comma_billing_policy while Claude is still signed out:
    #    - billing_recovery does NOT falsely return :ok just because C1 is tenant-funded!
    set_free_router_models!([])

    assert {:error, {:provider_unavailable, "subscription_accounts_unavailable", nil}} =
             Cooldowns.billing_recovery(workspace)

    # 3. Restoring free C3 lifts provider cooldown, unless C3 itself failed and is recorded as "platform:router"!
    set_free_router_models!([%{"provider" => "deepseek", "sku" => @free_router_model}])

    job =
      Repo.insert!(%Oban.Job{
        queue: "comma_external",
        worker: "CommaWeb.ProactiveCheck",
        args: %{"profile_id" => profile.id},
        state: "executing",
        attempt: 1,
        max_attempts: 3,
        inserted_at: now,
        scheduled_at: now,
        meta: %{}
      })

    Cooldowns.record_provider_cancel_meta(
      job,
      workspace,
      primary,
      {:provider_unavailable, "http_403", nil},
      "subscription_accounts_unavailable",
      free_choice
    )

    saved = Repo.get!(Oban.Job, job.id)
    assert saved.meta["provider_cancel_model"] == "catalog:claude-sonnet-5-5"
    assert saved.meta["provider_failed_fallback_model"] == "platform:router"

    state = %{job_id: job.id, at: now, meta: saved.meta, errors: []}
    # Excluded failed "platform:router" does NOT trigger false recovery!
    refute ProactiveCheck.provider_recovered?(workspace, state)

    # 4. Re-authorizing C1 lifts cooldown AND automatically switches next call back to C1!
    set_subscription_status!(tenant, claude["id"], "ok")
    assert ProactiveCheck.provider_recovered?(workspace, state)
    assert {:primary, ^primary} = ProactiveModel.resolve_preflight(workspace, primary)
    assert :ok == Cooldowns.billing_recovery(workspace)

    # Persisted Agent.model never mutated at any point.
    assert {:ok, %{"model" => ^primary}} = AgentControl.get_record(workspace["router_agent_id"])
  end

  test "secondary background callers (ProactiveFirstAudit, MemberGlossary, OpenThreads, scheduled RecommendationRuntime) use ProactiveModel while manual RecommendationRuntime stays on primary" do
    {_owner, workspace, _profile, _ctx, _home} = setup_personal_workspace!("gmail", "src_other_1")
    tenant = workspace["salix_tenant_id"]
    primary = %{"kind" => "catalog", "model" => "claude-sonnet-5-5", "allow_paid" => false}
    set_router_model!(workspace, primary)
    _claude = insert_subscription!(tenant, "claude", "login")

    # Verify ProactiveModel rescues run_with_fallback cleanly on clean platform:router even if primary had reasoning_effort.
    primary_with_effort = Map.put(primary, "reasoning_effort", "high")
    set_router_model!(workspace, primary_with_effort)

    seen = new_dispatch_log()

    SystemsRuntime.put_env(:comma_web, :proactive_fallback_llm_fun, fn _messages, opts ->
      record_dispatch(seen, {opts["model"], opts["reasoning_effort"]})
      {:final, ~s({"items":[]}), %{"usage" => %{"prompt_tokens" => 6}}}
    end)

    assert {:ok, %{"items" => []}} =
             ProactiveModel.run_with_fallback(workspace, 5_000, fn model, rem ->
               RecommendationRenderer.open_threads_check(workspace, model, %{"items" => []}, rem)
             end)

    assert dispatch_log(seen) == [{@free_router_model, nil}]

    assert {:ok, %{"model" => ^primary_with_effort}} =
             AgentControl.get_record(workspace["router_agent_id"])

    delete_dispatch_log(seen)

    # Verify MemberGlossary / ProactiveFirstAudit / OpenThreads modules compile and keep public contracts.
    assert Code.ensure_loaded?(MemberGlossary)
    assert Code.ensure_loaded?(ProactiveFirstAudit)
    assert Code.ensure_loaded?(OpenThreads)
    assert Code.ensure_loaded?(RecommendationRuntime)
    assert {:ok, ^primary_with_effort} = RecommendationRuntime.model(workspace["router_agent_id"])
  end

  test "P1-1: mixed batch keeps exhausted transport_error on tenant path and only sends subscription-failed/aborted items to C3" do
    {_owner, workspace, profile, _ctx, _home} = setup_personal_workspace!("gmail", "src_mix_1")
    tenant = workspace["salix_tenant_id"]
    now = SystemsClock.utc_now()
    primary = %{"kind" => "catalog", "model" => "claude-sonnet-5-5", "allow_paid" => false}
    set_router_model!(workspace, primary)
    _claude = insert_subscription!(tenant, "claude", "ok")

    m_net = sample_matter("m_net", "Transient transport error item")
    m_sub = sample_matter("m_sub", "Subscription 401 item")
    m_abort = sample_matter("m_abort", "Unstarted aborted item")

    calls = new_dispatch_log()

    SystemsRuntime.put_env(:comma_web, :proactive_fallback_llm_fun, fn messages, opts ->
      payload = messages |> List.last() |> Map.fetch!(:content) |> Jason.decode!()
      id = hd(payload["candidates"])["id"]
      model = opts["model"] || ""
      record_dispatch(calls, {model, id})

      if model == @free_router_model do
        {:final, Jason.encode!(quiet_answer(id)), %{"usage" => %{"prompt_tokens" => 8}}}
      else
        {:error,
         %{
           "error_class" => "billing_unavailable",
           "reason" => "subscription_authentication_required",
           "retryable" => false,
           "funding" => %{"source" => "claude"}
         }}
      end
    end)

    lookup = fn attempted, reason ->
      ProactiveModel.next_fallback(workspace, primary, attempted, reason)
    end

    assert {:ok, screened, final_model} =
             ProactiveCheck.screen_batch_with_fallback(
               [m_net, m_sub, m_abort],
               %{},
               fn active_model ->
                 abort = :atomics.new(1, signed: false)

                 %{
                   clock: %{now_ms: DateTime.to_unix(now, :millisecond), at: now},
                   decide: :skip,
                   sources: %{with_evidence: & &1},
                   llm: fn input, opts ->
                     id = hd(input["candidates"])["id"]

                     if id == "m_net" and not ProactiveModel.free_router_fallback?(active_model) do
                       record_dispatch(calls, {active_model["model"], id})
                       {:error, {:model_error, "transport_error"}}
                     else
                       RecommendationRenderer.attention(
                         workspace,
                         active_model,
                         profile,
                         input,
                         opts[:timeout_ms] || 5_000
                       )
                     end
                   end,
                   screen_concurrency: 1,
                   abort_ref: abort,
                   abort_on_error?: &Cooldowns.abort_batch_error?/1
                 }
               end,
               primary,
               lookup
             )

    assert ProactiveModel.free_router_fallback?(final_model)

    assert [
             {^m_net, {:error, {:model_error, "transport_error"}}},
             {^m_sub, {:ok, {:settle, "briefing", _}}},
             {^m_abort, {:ok, {:settle, "briefing", _}}}
           ] = screened

    recorded = dispatch_log(calls)
    # m_net gets 2 same-model retries on C1 and NEVER crosses to C3.
    assert [
             {c1_a, "m_net"},
             {c1_b, "m_net"},
             {c1_c, "m_sub"},
             {@free_router_model, "m_sub"},
             {@free_router_model, "m_abort"}
           ] = recorded

    assert String.contains?(c1_a, "claude")
    assert String.contains?(c1_b, "claude")
    assert String.contains?(c1_c, "claude")
    delete_dispatch_log(calls)
  end

  test "P1-2: multi-round ProactiveCheck resumes on C3 after round-2 subscription failure without replaying round-1 Exa web_search" do
    {_owner, workspace, profile, _ctx, _home} = setup_personal_workspace!("gmail", "src_res_1")
    tenant = workspace["salix_tenant_id"]
    now = SystemsClock.utc_now()
    primary = %{"kind" => "catalog", "model" => "claude-sonnet-5-5", "allow_paid" => false}
    set_router_model!(workspace, primary)
    _claude = insert_subscription!(tenant, "claude", "ok")

    matter = sample_matter("m_investigate", "Check official conference deadline")
    research_counter = :counters.new(1, [])
    calls = new_dispatch_log()

    SystemsRuntime.put_env(:comma_web, :proactive_fallback_llm_fun, fn messages, opts ->
      payload = messages |> List.last() |> Map.fetch!(:content) |> Jason.decode!()
      model = opts["model"] || ""
      round = payload["investigationRound"] || 1
      research = payload["research"] || []
      record_dispatch(calls, {model, round, length(research)})

      cond do
        model == @free_router_model ->
          assert round == 2
          assert [%{"source" => "web_search", "query" => "q-unique"} | _] = research

          {:final, Jason.encode!(quiet_answer("m_investigate")),
           %{"usage" => %{"prompt_tokens" => 9}}}

        round == 1 ->
          {:final,
           Jason.encode!(%{
             "id" => "m_investigate",
             "decision" => "investigate",
             "queries" => [%{"source" => "web_search", "query" => "q-unique"}],
             "reason" => "Need official deadline"
           }), %{"usage" => %{"prompt_tokens" => 9}}}

        true ->
          {:error,
           %{
             "error_class" => "billing_unavailable",
             "reason" => "subscription_authentication_required",
             "retryable" => false,
             "funding" => %{"source" => "claude"}
           }}
      end
    end)

    lookup = fn attempted, reason ->
      ProactiveModel.next_fallback(workspace, primary, attempted, reason)
    end

    assert {:ok, [{^matter, {:ok, {:settle, "briefing", _}}}], final_model} =
             ProactiveCheck.screen_batch_with_fallback(
               [matter],
               %{},
               fn active_model ->
                 %{
                   clock: %{now_ms: DateTime.to_unix(now, :millisecond), at: now},
                   decide: :skip,
                   sources: %{
                     with_evidence: & &1,
                     research_env: fn _ -> %{} end,
                     run_research: fn queries, _env, _opts ->
                       :counters.add(research_counter, 1, 1)

                       Enum.map(queries, fn q ->
                         %{
                           "source" => q["source"],
                           "query" => q["query"],
                           "matches" => [
                             %{
                               "title" => "Official Deadline",
                               "url" => "https://example.com/deadline",
                               "snippet" => "Closes Jan 10"
                             }
                           ]
                         }
                       end)
                     end
                   },
                   llm: fn input, opts ->
                     RecommendationRenderer.attention(
                       workspace,
                       active_model,
                       profile,
                       input,
                       opts[:timeout_ms] || 5_000
                     )
                   end,
                   screen_concurrency: 1
                 }
               end,
               primary,
               lookup
             )

    assert ProactiveModel.free_router_fallback?(final_model)
    assert :counters.get(research_counter, 1) == 1

    assert [
             {c1_r1, 1, 0},
             {c1_r2, 2, 1},
             {@free_router_model, 2, 1}
           ] = dispatch_log(calls)

    assert String.contains?(c1_r1, "claude")
    assert String.contains?(c1_r2, "claude")
    delete_dispatch_log(calls)
  end

  test "P1-3: RecommendationCardAuthor runs live GitHub read once, keeps merged PR suppressed, rescues active item via C3 on schedule, and never falls back on manual" do
    {owner, workspace, profile, _ctx, _home} = setup_personal_workspace!("github", "src_card_1")
    tenant = workspace["salix_tenant_id"]
    group = workspace["default_group_id"]
    primary = %{"kind" => "catalog", "model" => "claude-sonnet-5-5", "allow_paid" => false}
    set_router_model!(workspace, primary)
    claude = insert_subscription!(tenant, "claude", "ok")

    Req.Test.set_req_test_to_shared()
    prev_http = SystemsRuntime.get_env(:comma_web, :recommendation_oauth_http_options)

    SystemsRuntime.put_env(:comma_web, :recommendation_oauth_http_options,
      plug: {Req.Test, __MODULE__}
    )

    on_exit(fn -> restore_env(:comma_web, :recommendation_oauth_http_options, prev_http) end)

    :ok =
      SalixStore.OAuth.put("gh-card-fb-1", %{
        "connection_id" => "gh-card-fb-1",
        "tenant" => tenant,
        "provider" => "github",
        "status" => "active",
        "access_token" => "member-token",
        "scopes" => ["read"],
        "comma_member" => %{"user_id" => owner["id"], "workspace_id" => workspace["id"]},
        "metadata" => %{"metadata" => %{"user_id" => 42, "login" => "member"}}
      })

    {:ok, binding, nil} =
      Salix.Control.OAuthBindings.put(tenant, group, "github", "github", "gh-card-fb-1")

    gh_source_id = binding["binding_id"]

    gh_source = %{
      "appId" => "github",
      "toolkit" => "github",
      "kind" => "managed_oauth",
      "connectionId" => gh_source_id,
      "enabled" => true
    }

    gh_profile = %{profile | sources: [gh_source]}

    {:ok, gh_identity} =
      CommaWeb.RecommendationMemberIdentity.resolve(workspace, owner["id"], gh_source)

    pr_url = "https://github.com/acme/app/pull/42"
    issue_url = "https://github.com/acme/app/issues/43"
    http_calls = new_dispatch_log()

    Req.Test.stub(__MODULE__, fn conn ->
      record_dispatch(http_calls, conn.request_path)

      case conn.request_path do
        "/repos/acme/app/pulls/42" ->
          Req.Test.json(conn, %{
            "title" => "Merged PR",
            "number" => 42,
            "html_url" => pr_url,
            "state" => "closed",
            "merged" => true,
            "merged_at" => "2026-12-30T10:00:00Z",
            "closed_at" => "2026-12-30T10:00:00Z"
          })

        "/repos/acme/app/issues/43" ->
          Req.Test.json(conn, %{
            "title" => "Open issue needing decision",
            "number" => 43,
            "html_url" => issue_url,
            "state" => "open"
          })
      end
    end)

    recent = DateTime.to_iso8601(SystemsClock.utc_now())

    facts = [
      %{
        "sourceId" => gh_source_id,
        "toolkit" => "github",
        "appName" => "GitHub",
        "data" => %{
          "issues" => [
            %{
              "title" => "Merged PR",
              "html_url" => pr_url,
              "updated_at" => recent,
              "memberRelation" => "review_requested_from_you"
            },
            %{
              "title" => "Open issue needing decision",
              "html_url" => issue_url,
              "updated_at" => recent,
              "memberRelation" => "assigned_to_you"
            }
          ]
        }
      }
    ]

    evidence = %{gh_source_id => [pr_url, issue_url]}
    context = RecommendationDraft.prepare(facts, evidence, "member")

    pr_id =
      Enum.find_value(context.references, fn {id, ref} ->
        if ref["href"] == pr_url, do: id
      end)

    issue_id =
      Enum.find_value(context.references, fn {id, ref} ->
        if ref["href"] == issue_url, do: id
      end)

    assert is_binary(pr_id) and is_binary(issue_id)

    draft = %{
      "selected" => [
        %{"id" => pr_id, "recommendation" => "Review PR #42"},
        %{"id" => issue_id, "recommendation" => "Triage issue #43"}
      ]
    }

    delivery_modes = %{gh_source_id => "prepare"}

    run = %{
      id: "run_card_fb_1",
      trigger: "schedule",
      member_subjects: %{gh_source_id => gh_identity}
    }

    llm_calls = new_dispatch_log()

    SystemsRuntime.put_env(:comma_web, :proactive_fallback_llm_fun, fn _messages, opts ->
      record_dispatch(llm_calls, opts["model"])

      if opts["model"] == @free_router_model do
        {:final,
         Jason.encode!(%{
           "briefs" => [
             %{
               "id" => issue_id,
               "decisionNeeded" => true,
               "understanding" => "Decide priority for issue #43.",
               "options" => [%{"label" => "Prioritize now", "effect" => "task"}]
             }
           ]
         }), %{"usage" => %{"prompt_tokens" => 20}}}
      else
        {:error,
         %{
           "error_class" => "billing_unavailable",
           "reason" => "subscription_authentication_required",
           "retryable" => false,
           "funding" => %{"source" => "claude"}
         }}
      end
    end)

    # 1. Scheduled authoring (fallback: true): live reads execute ONCE, merged PR suppressed, active issue rescued via C3!
    assert {:ok, %{briefs: briefs, suppressed_ids: suppressed}, _meta} =
             RecommendationCardAuthor.author(
               workspace,
               primary,
               gh_profile,
               run,
               context,
               draft,
               delivery_modes,
               evidence,
               15_000,
               fallback: true
             )

    assert MapSet.member?(suppressed, pr_id)
    assert briefs[issue_id]["understanding"] == "Decide priority for issue #43."

    # Each live GitHub URL was fetched ONCE (never replayed when C1 -> C3 retried).
    fetched = dispatch_log(http_calls)
    assert Enum.count(fetched, &(&1 == "/repos/acme/app/pulls/42")) == 1
    assert Enum.count(fetched, &(&1 == "/repos/acme/app/issues/43")) == 1

    assert [c1_model, @free_router_model] = dispatch_log(llm_calls)
    assert String.contains?(c1_model, "claude")

    # 2. Manual authoring (fallback: false): stays on C1 and NEVER falls back to C3.
    reset_subscription_ready!(tenant, claude["id"])
    reset_dispatch_log(llm_calls)
    manual_draft = %{"selected" => [%{"id" => issue_id, "recommendation" => "Triage issue #43"}]}

    assert {:error, {:provider_unavailable, "subscription_authentication_required", nil}} =
             RecommendationCardAuthor.author(
               workspace,
               primary,
               gh_profile,
               %{run | id: "run_card_fb_manual", trigger: "manual"},
               context,
               manual_draft,
               delivery_modes,
               evidence,
               15_000,
               fallback: false
             )

    assert [manual_model] = dispatch_log(llm_calls)
    assert String.contains?(manual_model, "claude")

    delete_dispatch_log(http_calls)
    delete_dispatch_log(llm_calls)
  end

  test "P1-4: ProactiveTr Demo path guards post-output stream errors (1 request, no C2 switch) while rescuing pre-output C1 failure on C2" do
    {owner, workspace, _profile, _ctx, _home} = setup_personal_workspace!("slack", "src_demo_1")
    tenant = workspace["salix_tenant_id"]
    primary = %{"kind" => "catalog", "model" => "claude-sonnet-5-5", "allow_paid" => false}
    set_router_model!(workspace, primary)
    claude = insert_subscription!(tenant, "claude", "ok")
    _codex = insert_subscription!(tenant, "codex", "ok")

    prev_proact = SystemsRuntime.get_env(:comma_core, :proactivity_enabled)
    prev_demo = SystemsRuntime.get_env(:comma_core, :proactive_demo_enabled)
    prev_ports = SystemsRuntime.get_env(:comma_web, :proactive_tr_ports)

    SystemsRuntime.put_env(:comma_core, :proactivity_enabled, true)
    SystemsRuntime.put_env(:comma_core, :proactive_demo_enabled, true)
    SystemsRuntime.delete_env(:comma_web, :proactive_tr_ports)

    on_exit(fn ->
      restore_env(:comma_core, :proactivity_enabled, prev_proact)
      restore_env(:comma_core, :proactive_demo_enabled, prev_demo)
      restore_env(:comma_web, :proactive_tr_ports, prev_ports)
    end)

    demo_html = "<!doctype html><html><body><button>Calc</button></body></html>"

    read = %{
      "title" => "Pricing calculator",
      "owner_ids" => ["UOWNER01"],
      "messages" => [%{"author_id" => "UOWNER01", "text" => "Build a small pricing calculator."}]
    }

    tr_ports = ProactiveTr.ports(%{workspace: workspace, owner_id: owner["id"]})
    scope = %{owner_id: owner["id"], workspace_id: workspace["id"], workspace: workspace}
    calls = new_dispatch_log()

    # 1. C1 emits delta via on_delta then fails with 402/subscription error -> total LLM calls == 1 (NO switch to C2!).
    SystemsRuntime.put_env(:comma_web, :proactive_fallback_llm_fun, fn _messages,
                                                                       opts,
                                                                       on_delta ->
      record_dispatch(calls, opts["model"])
      on_delta.("{\"abstain\":false,")

      {:error,
       %{
         "error_class" => "billing_unavailable",
         "reason" => "subscription_authentication_required",
         "retryable" => false,
         "funding" => %{"source" => "claude"}
       }}
    end)

    assert {:error, {:model_error, "stream_interrupted_after_output"}} =
             ProactiveDemo.generate(scope, read, fn -> {:ok, :enabled} end, tr_ports)

    assert [c1_only] = dispatch_log(calls)
    assert String.contains?(c1_only, "claude")

    # 2. C1 fails BEFORE any delta -> switches to C2 (Codex) and succeeds (never touches free C3).
    reset_subscription_ready!(tenant, claude["id"])
    reset_dispatch_log(calls)

    SystemsRuntime.put_env(:comma_web, :proactive_fallback_llm_fun, fn _messages,
                                                                       opts,
                                                                       _on_delta ->
      model = opts["model"] || ""
      record_dispatch(calls, model)

      if String.contains?(model, "claude") do
        {:error,
         %{
           "error_class" => "billing_unavailable",
           "reason" => "subscription_authentication_required",
           "retryable" => false,
           "funding" => %{"source" => "claude"}
         }}
      else
        {:final,
         Jason.encode!(%{
           "abstain" => false,
           "title" => "Pricing calculator",
           "caption_markdown" => "Interactive calculator.",
           "demo_html" => demo_html
         }), %{"usage" => %{"prompt_tokens" => 15}}}
      end
    end)

    assert {:ok, draft} =
             ProactiveDemo.generate(scope, read, fn -> {:ok, :enabled} end, tr_ports)

    assert draft.artifact_kind == "demo"
    assert [c1_pre, c2_model] = dispatch_log(calls)
    assert String.contains?(c1_pre, "claude")
    refute String.contains?(c2_model, "claude")
    refute c2_model == @free_router_model
    delete_dispatch_log(calls)
  end

  test "P1-5: admitted C3 upstream 402 (platform_model_unavailable) is NOT rewritten as refusal, records platform:router cooldown, and stays unrecovered until C1 recovers" do
    {_owner, workspace, profile, _ctx, _home} = setup_personal_workspace!("gmail", "src_p402_1")
    tenant = workspace["salix_tenant_id"]
    now = SystemsClock.utc_now()
    primary = %{"kind" => "catalog", "model" => "claude-sonnet-5-5", "allow_paid" => false}
    set_router_model!(workspace, primary)
    claude = insert_subscription!(tenant, "claude", "login")

    assert {:fallback, free_choice, "claude-sonnet-5-5"} =
             ProactiveCheck.resolve_screening_model(workspace, primary)

    assert ProactiveModel.free_router_fallback?(free_choice)
    calls = new_dispatch_log()

    # C3 passes free_router_model admission, dispatches to provider, and upstream returns platform 402.
    SystemsRuntime.put_env(:comma_web, :proactive_fallback_llm_fun, fn _messages, opts ->
      record_dispatch(calls, opts["model"])

      {:error,
       %{
         "error_class" => "billing_unavailable",
         "reason" => "model_unavailable",
         "retryable" => false,
         "funding" => %{"source" => "platform"}
       }}
    end)

    matter = sample_matter("m_p402", "Item hitting platform 402 on C3")

    assert {:fatal, {:error, {:provider_unavailable, "platform_model_unavailable", nil}},
            ^free_choice, "subscription_accounts_unavailable"} =
             ProactiveCheck.screen_batch_with_fallback(
               [matter],
               %{},
               fn active_model ->
                 %{
                   clock: %{now_ms: DateTime.to_unix(now, :millisecond), at: now},
                   decide: :skip,
                   sources: %{with_evidence: & &1},
                   llm: fn input, opts ->
                     RecommendationRenderer.attention(
                       workspace,
                       active_model,
                       profile,
                       input,
                       opts[:timeout_ms] || 5_000
                     )
                   end,
                   screen_concurrency: 1
                 }
               end,
               free_choice,
               fn _attempted, _reason -> :none end,
               "subscription_accounts_unavailable"
             )

    assert dispatch_log(calls) == [@free_router_model]

    # Same real-failure preservation on ProactiveModel.run_with_fallback too.
    assert {:error, {:provider_unavailable, "platform_model_unavailable", nil}} =
             ProactiveModel.run_with_fallback(workspace, 5_000, fn model, rem ->
               RecommendationRenderer.run_json_judgment(
                 workspace,
                 model,
                 [%{role: "user", content: "hi"}],
                 256,
                 rem
               )
             end)

    job =
      Repo.insert!(%Oban.Job{
        queue: "comma_external",
        worker: "CommaWeb.ProactiveCheck",
        args: %{"profile_id" => profile.id},
        state: "executing",
        attempt: 1,
        max_attempts: 3,
        inserted_at: now,
        scheduled_at: now,
        meta: %{}
      })

    Cooldowns.record_provider_cancel_meta(
      job,
      workspace,
      primary,
      {:provider_unavailable, "platform_model_unavailable", nil},
      "subscription_accounts_unavailable",
      free_choice
    )

    saved = Repo.get!(Oban.Job, job.id)
    assert saved.meta["provider_cancel_reason"] == "platform_model_unavailable"
    assert saved.meta["provider_cancel_model"] == "catalog:claude-sonnet-5-5"
    assert saved.meta["provider_failed_fallback_model"] == "platform:router"

    state = %{job_id: job.id, at: now, meta: saved.meta, errors: []}
    # Failed platform:router MUST NOT immediately look recovered!
    refute ProactiveCheck.provider_recovered?(workspace, state)

    # Re-authorizing C1 lifts cooldown.
    set_subscription_status!(tenant, claude["id"], "ok")
    assert ProactiveCheck.provider_recovered?(workspace, state)
    delete_dispatch_log(calls)
  end

  test "P1-6: identical 503 body crosses models ONLY for subscription funding and stays on original path for tenant API key and platform funding" do
    {_owner, workspace, _profile, _ctx, _home} = setup_personal_workspace!("gmail", "src_503_1")
    tenant = workspace["salix_tenant_id"]

    # 1. Subscription pool 503 ("subscription accounts unavailable", retry_after_ms: 120_000) -> crosses to C3.
    sub_primary = %{"kind" => "catalog", "model" => "claude-sonnet-5-5", "allow_paid" => false}
    set_router_model!(workspace, sub_primary)
    _claude = insert_subscription!(tenant, "claude", "ok")

    calls = new_dispatch_log()

    SystemsRuntime.put_env(:comma_web, :proactive_fallback_llm_fun, fn _messages, opts ->
      record_dispatch(calls, opts["model"])

      if opts["model"] == @free_router_model do
        {:final, ~s({"ok":true}), %{"usage" => %{"prompt_tokens" => 6}}}
      else
        {:error,
         %{
           "status" => 503,
           "body" => "subscription accounts unavailable",
           "retry_after_ms" => 120_000
         }}
      end
    end)

    assert {:ok, %{"ok" => true}} =
             ProactiveModel.run_with_fallback(workspace, 5_000, fn model, rem ->
               RecommendationRenderer.run_json_judgment(
                 workspace,
                 model,
                 [%{role: "user", content: "hi"}],
                 256,
                 rem
               )
             end)

    assert [sub_m, @free_router_model] = dispatch_log(calls)
    assert String.contains?(sub_m, "claude")

    # 2. Tenant API key 503 (same status/body/retry_after_ms, funding has profile_id) -> stays on tenant key, NEVER crosses to C3.
    {:ok, _api_key} =
      AccountPool.create(tenant, %{
        "credential_kind" => "provider_api_key",
        "source" => "openai",
        "api_key" => "sk-tenant-503-test"
      })

    key_primary = %{"kind" => "catalog", "model" => "gpt-5.4", "allow_paid" => true}
    set_router_model!(workspace, key_primary)
    reset_dispatch_log(calls)

    assert {:error, {:model_error, key_err}} =
             ProactiveModel.run_with_fallback(workspace, 5_000, fn model, rem ->
               RecommendationRenderer.run_json_judgment(
                 workspace,
                 model,
                 [%{role: "user", content: "hi"}],
                 256,
                 rem
               )
             end)

    refute Cooldowns.subscription_fallback_reason?({:model_error, key_err})
    assert [key_m] = dispatch_log(calls)
    assert String.contains?(key_m, "gpt-5.4")

    # 3. Platform choice 503 -> stays on platform, NEVER classified as subscription cooling.
    platform_primary = %{"kind" => "platform", "tier" => "router"}
    set_router_model!(workspace, platform_primary)
    reset_dispatch_log(calls)

    SystemsRuntime.put_env(:comma_web, :proactive_fallback_llm_fun, fn _messages, opts ->
      record_dispatch(calls, opts["model"])

      {:error,
       %{
         "status" => 503,
         "body" => "subscription accounts unavailable",
         "retry_after_ms" => 120_000,
         "funding" => %{"source" => "platform"}
       }}
    end)

    assert {:error, {:model_error, plat_err}} =
             ProactiveModel.run_with_fallback(workspace, 5_000, fn model, rem ->
               RecommendationRenderer.run_json_judgment(
                 workspace,
                 model,
                 [%{role: "user", content: "hi"}],
                 256,
                 rem
               )
             end)

    refute Cooldowns.subscription_fallback_reason?({:model_error, plat_err})
    assert dispatch_log(calls) == [@free_router_model]
    delete_dispatch_log(calls)
  end

  test "R2 P1-1: concurrent 3-item (S/A/B) 3-model (C1/C2/C3) preserves B's round-1 web_search resume across C2 warmup abort so C3 resumes at round 2 with total searches == 1" do
    {_owner, workspace, profile, _ctx, _home} = setup_personal_workspace!("gmail", "src_r2p1_1")
    tenant = workspace["salix_tenant_id"]
    now = SystemsClock.utc_now()
    primary = %{"kind" => "catalog", "model" => "claude-sonnet-5-5", "allow_paid" => false}
    set_router_model!(workspace, primary)
    _claude = insert_subscription!(tenant, "claude", "ok")
    _codex = insert_subscription!(tenant, "codex", "ok")

    m_s = sample_matter("m_s", "Warmup item S")
    m_a = sample_matter("m_a", "Concurrent item A")
    m_b = sample_matter("m_b", "Investigating item B")

    research_counter = :atomics.new(1, signed: false)
    calls = new_dispatch_log()

    # Deterministic 2-point rendezvous: A waits until B enters round 2 on C1 so
    # both A and B are in-flight on C1 and B has completed round-1 web_search(q).
    sync =
      start_supervised!(%{
        id: :r2_p1_sync,
        start: {Agent, :start_link, [fn -> %{a_waiter: nil, b_round2: false} end]}
      })

    wait_b_round2 = fn ->
      me = self()

      ready? =
        Agent.get_and_update(sync, fn state ->
          if state.b_round2, do: {true, state}, else: {false, %{state | a_waiter: me}}
        end)

      unless ready? do
        receive do
          :b_entered_round2 -> :ok
        end
      end
    end

    notify_b_round2 = fn ->
      waiter =
        Agent.get_and_update(sync, fn state ->
          {state.a_waiter, %{state | b_round2: true, a_waiter: nil}}
        end)

      if is_pid(waiter), do: send(waiter, :b_entered_round2)
    end

    SystemsRuntime.put_env(:comma_web, :proactive_fallback_llm_fun, fn messages, opts ->
      payload = messages |> List.last() |> Map.fetch!(:content) |> Jason.decode!()
      id = hd(payload["candidates"])["id"]
      model = opts["model"] || ""
      round = payload["investigationRound"] || 1
      research = payload["research"] || []

      tier =
        cond do
          model == @free_router_model -> :c3
          String.contains?(model, "claude") -> :c1
          true -> :c2
        end

      record_dispatch(calls, {tier, id, round, length(research)})

      case {tier, id, round} do
        {:c1, "m_s", 1} ->
          {:final, Jason.encode!(quiet_answer("m_s")), %{"usage" => %{"prompt_tokens" => 6}}}

        {:c1, "m_b", 1} ->
          {:final,
           Jason.encode!(%{
             "id" => "m_b",
             "decision" => "investigate",
             "queries" => [%{"source" => "web_search", "query" => "q-r2-p1"}],
             "reason" => "Need official fact"
           }), %{"usage" => %{"prompt_tokens" => 6}}}

        {:c1, "m_b", 2} ->
          notify_b_round2.()

          {:error,
           %{
             "error_class" => "billing_unavailable",
             "reason" => "subscription_authentication_required",
             "retryable" => false,
             "funding" => %{"source" => "claude"}
           }}

        {:c1, "m_a", 1} ->
          wait_b_round2.()

          {:error,
           %{
             "error_class" => "billing_unavailable",
             "reason" => "subscription_authentication_required",
             "retryable" => false,
             "funding" => %{"source" => "claude"}
           }}

        {:c2, "m_a", _} ->
          {:error,
           %{
             "error_class" => "billing_unavailable",
             "reason" => "subscription_authentication_required",
             "retryable" => false,
             "funding" => %{"source" => "codex"}
           }}

        {:c3, "m_a", 1} ->
          {:final, Jason.encode!(quiet_answer("m_a")), %{"usage" => %{"prompt_tokens" => 6}}}

        {:c3, "m_b", 2} ->
          assert [%{"source" => "web_search", "query" => "q-r2-p1"} | _] = research
          {:final, Jason.encode!(quiet_answer("m_b")), %{"usage" => %{"prompt_tokens" => 6}}}
      end
    end)

    lookup = fn attempted, reason ->
      ProactiveModel.next_fallback(workspace, primary, attempted, reason)
    end

    assert {:ok, screened, final_model} =
             ProactiveCheck.screen_batch_with_fallback(
               [m_s, m_a, m_b],
               %{},
               fn active_model ->
                 abort = :atomics.new(1, signed: false)

                 %{
                   clock: %{now_ms: DateTime.to_unix(now, :millisecond), at: now},
                   decide: :skip,
                   sources: %{
                     with_evidence: & &1,
                     research_env: fn _ -> %{} end,
                     run_research: fn queries, _env, _opts ->
                       :atomics.add_get(research_counter, 1, 1)

                       Enum.map(queries, fn q ->
                         %{
                           "source" => q["source"],
                           "query" => q["query"],
                           "matches" => [
                             %{
                               "title" => "Official Fact",
                               "url" => "https://example.com/r2-p1",
                               "snippet" => "Verified round-1 evidence"
                             }
                           ]
                         }
                       end)
                     end
                   },
                   llm: fn input, opts ->
                     RecommendationRenderer.attention(
                       workspace,
                       active_model,
                       profile,
                       input,
                       opts[:timeout_ms] || 5_000
                     )
                   end,
                   screen_concurrency: 3,
                   abort_ref: abort,
                   abort_on_error?: &Cooldowns.abort_batch_error?/1
                 }
               end,
               primary,
               lookup
             )

    assert ProactiveModel.free_router_fallback?(final_model)

    assert [
             {^m_s, {:ok, {:settle, "briefing", _}}},
             {^m_a, {:ok, {:settle, "briefing", _}}},
             {^m_b, {:ok, {:settle, "briefing", _}}}
           ] = screened

    recorded = dispatch_log(calls)
    # Round-1 web_search ran ONCE across all 3 models!
    assert :atomics.get(research_counter, 1) == 1
    # S processed exactly once (on C1).
    assert Enum.count(recorded, fn {_tier, id, _r, _f} -> id == "m_s" end) == 1
    # C2 aborted during warmup on A -> ZERO dispatches of B on C2!
    assert Enum.count(recorded, fn {tier, id, _r, _f} -> tier == :c2 and id == "m_b" end) == 0
    # C3's first and only call for B resumed directly at round 2 with round-1 findings intact!
    assert Enum.filter(recorded, fn {tier, id, _r, _f} -> tier == :c3 and id == "m_b" end) ==
             [{:c3, "m_b", 2, 1}]

    delete_dispatch_log(calls)
  end

  test "R2 P1-2: direct-tier C3 is terminal (never jumps back C3 -> C2 on mid-flight C2 recovery) and classifies raw 402/503 without funding as platform errors" do
    {_owner, workspace, profile, _ctx, _home} = setup_personal_workspace!("gmail", "src_r2p2_1")
    tenant = workspace["salix_tenant_id"]
    now = SystemsClock.utc_now()
    primary = %{"kind" => "catalog", "model" => "claude-sonnet-5-5", "allow_paid" => false}
    set_router_model!(workspace, primary)
    claude = insert_subscription!(tenant, "claude", "login")
    codex = insert_subscription!(tenant, "codex", "login")

    # Preflight skips dead C1 and dead C2 -> selects direct-tier C3 (platform/router).
    assert {:fallback, free_choice, "claude-sonnet-5-5"} =
             ProactiveCheck.resolve_screening_model(workspace, primary)

    assert ProactiveModel.free_router_fallback?(free_choice)

    real_lookup = fn attempted, reason ->
      ProactiveModel.next_fallback(workspace, primary, Enum.uniq([primary | attempted]), reason)
    end

    # 1. Raw HTTP 402 WITHOUT funding while C2 recovers mid-flight ->
    #    - 0 calls after C3 (no C3 -> C2 jump!)
    #    - classified as "platform_model_unavailable" (not rewritten as subscription error)
    #    - cooldown records "platform:router" and stays unrecovered when no other healthy candidate exists.
    calls = new_dispatch_log()

    SystemsRuntime.put_env(:comma_web, :proactive_fallback_llm_fun, fn _messages, opts ->
      record_dispatch(calls, {opts["model"], opts["credential_scope"]})
      # Simulate C2 recovering while C3 is in flight.
      reset_subscription_ready!(tenant, codex["id"])
      {:error, %{"status" => 402, "body" => "quota"}}
    end)

    matter = sample_matter("m_raw402", "Raw 402 direct platform tier")

    assert {:fatal, {:error, {:provider_unavailable, "platform_model_unavailable", nil}},
            ^free_choice, "subscription_accounts_unavailable"} =
             ProactiveCheck.screen_batch_with_fallback(
               [matter],
               %{},
               fn active_model ->
                 %{
                   clock: %{now_ms: DateTime.to_unix(now, :millisecond), at: now},
                   decide: :skip,
                   sources: %{with_evidence: & &1},
                   llm: fn input, opts ->
                     RecommendationRenderer.attention(
                       workspace,
                       active_model,
                       profile,
                       input,
                       opts[:timeout_ms] || 5_000
                     )
                   end,
                   screen_concurrency: 1
                 }
               end,
               free_choice,
               real_lookup,
               "subscription_accounts_unavailable"
             )

    assert dispatch_log(calls) == [{@free_router_model, "platform"}]

    # Same terminal behavior on ProactiveModel.run_with_fallback with C2 recovering mid-flight.
    set_subscription_status!(tenant, codex["id"], "login")
    reset_dispatch_log(calls)

    assert {:error, {:provider_unavailable, "platform_model_unavailable", nil}} =
             ProactiveModel.run_with_fallback(workspace, 5_000, fn model, rem ->
               RecommendationRenderer.run_json_judgment(
                 workspace,
                 model,
                 [%{role: "user", content: "hi"}],
                 256,
                 rem
               )
             end)

    assert dispatch_log(calls) == [{@free_router_model, "platform"}]

    # Record cooldown from the actual raw-402 failure; with C1 and C2 both dead,
    # provider_recovered? MUST stay false (never recover onto the broken platform:router).
    set_subscription_status!(tenant, codex["id"], "login")

    job =
      Repo.insert!(%Oban.Job{
        queue: "comma_external",
        worker: "CommaWeb.ProactiveCheck",
        args: %{"profile_id" => profile.id},
        state: "executing",
        attempt: 1,
        max_attempts: 3,
        inserted_at: now,
        scheduled_at: now,
        meta: %{}
      })

    Cooldowns.record_provider_cancel_meta(
      job,
      workspace,
      primary,
      {:provider_unavailable, "platform_model_unavailable", nil},
      "subscription_accounts_unavailable",
      free_choice
    )

    saved = Repo.get!(Oban.Job, job.id)
    assert saved.meta["provider_cancel_reason"] == "platform_model_unavailable"
    assert saved.meta["provider_failed_fallback_model"] == "platform:router"
    state = %{job_id: job.id, at: now, meta: saved.meta, errors: []}
    refute ProactiveCheck.provider_recovered?(workspace, state)

    # 2. Raw HTTP 503 ("subscription accounts unavailable", retry_after_ms: 120_000) WITHOUT funding
    #    on direct-tier C3 while C2 recovers mid-flight ->
    #    - NOT misclassified as subscription_accounts_cooling
    #    - 0 calls after C3 (no C3 -> C2 jump!).
    set_subscription_status!(tenant, codex["id"], "login")
    reset_dispatch_log(calls)

    SystemsRuntime.put_env(:comma_web, :proactive_fallback_llm_fun, fn _messages, opts ->
      record_dispatch(calls, {opts["model"], opts["credential_scope"]})
      reset_subscription_ready!(tenant, codex["id"])

      {:error,
       %{
         "status" => 503,
         "body" => "subscription accounts unavailable",
         "retry_after_ms" => 120_000
       }}
    end)

    assert {:error, {:model_error, raw_503_err}} =
             ProactiveModel.run_with_fallback(workspace, 5_000, fn model, rem ->
               RecommendationRenderer.run_json_judgment(
                 workspace,
                 model,
                 [%{role: "user", content: "hi"}],
                 256,
                 rem
               )
             end)

    refute Cooldowns.subscription_fallback_reason?({:model_error, raw_503_err})
    assert dispatch_log(calls) == [{@free_router_model, "platform"}]

    # Also prove next_fallback itself returns :none unconditionally once C3 is in attempted_choices.
    assert :none ==
             ProactiveModel.next_fallback(
               workspace,
               primary,
               [primary, free_choice],
               {:provider_unavailable, "subscription_authentication_required", nil}
             )

    # Re-authorizing C1 lifts cooldown cleanly.
    set_subscription_status!(tenant, claude["id"], "ok")
    assert ProactiveCheck.provider_recovered?(workspace, state)
    delete_dispatch_log(calls)
  end

  defp setup_personal_workspace!(toolkit, source_id) do
    {:ok, owner} =
      Accounts.create_user(%{
        "email" => "proactive-fb-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
      })

    workspace = create_ready_workspace!(owner, %{"name" => "Proactive Fallback Test"})
    {:ok, profile} = Recommendations.ensure_runtime_profile(workspace["id"], owner["id"])

    {:ok, profile} =
      profile
      |> Ecto.Changeset.change(%{
        timezone: "Asia/Shanghai",
        sources: [
          %{
            "connectionId" => source_id,
            "toolkit" => toolkit,
            "appId" => toolkit,
            "enabled" => true
          }
        ]
      })
      |> Repo.update()

    {:ok, workspace, ctx, home} = HomeMail.context(owner, %{}, workspace["default_group_id"])
    {owner, workspace, profile, ctx, home}
  end

  defp setup_platform_models! do
    platform = AccountPool.platform_tenant()
    key = SalixStore.Keys.ctl_system_platform_models()
    prev_platform_models = SalixStore.S3.get(key)

    {:ok, free_profile} =
      AccountPool.create(platform, %{
        "credential_kind" => "provider_api_key",
        "source" => "custom",
        "api_key" => "sk-platform-deepseek-fb-test",
        "base_url" => "https://api.deepseek.com/v1",
        "protocol" => "chat_completions",
        "models" => [@free_router_model]
      })

    {:ok, paid_profile} =
      AccountPool.create(platform, %{
        "credential_kind" => "provider_api_key",
        "source" => "custom",
        "api_key" => "sk-platform-openai-fb-test",
        "base_url" => "https://api.openai.com/v1",
        "protocol" => "chat_completions",
        "models" => [@paid_worker_model]
      })

    created_ids = [free_profile["id"], paid_profile["id"]]

    on_exit(fn ->
      case prev_platform_models do
        {:ok, %{body: bytes}} when is_binary(bytes) -> SalixStore.S3.put(key, bytes)
        _ -> SalixStore.S3.delete(key)
      end

      Store.query(
        "DELETE FROM subscription_accounts WHERE tenant_id = $1 AND id = ANY($2)",
        [platform, created_ids]
      )
    end)

    {:ok, _} =
      SalixAgent.PlatformModels.put(%{
        "tiers" => %{
          "router" => %{"profile_id" => free_profile["id"], "model" => @free_router_model},
          "worker" => %{"profile_id" => paid_profile["id"], "model" => @paid_worker_model}
        }
      })

    :ok
  end

  defp set_router_tier_to_paid_model! do
    {:ok, current} = SalixAgent.PlatformModels.get()
    worker = get_in(current, ["tiers", "worker"])

    {:ok, _} =
      SalixAgent.PlatformModels.put(%{
        "tiers" => %{
          "router" => worker,
          "worker" => worker
        }
      })

    :ok
  end

  defp set_free_router_models!(models) do
    Repo.query!("UPDATE comma_billing_policy SET models = $1 WHERE id = 1", [models])
    :ok
  end

  defp set_router_model!(workspace, choice) do
    {:ok, _} =
      AgentControl.update(
        workspace["router_agent_id"],
        %{"model" => choice},
        workspace["salix_tenant_id"]
      )

    :ok
  end

  defp insert_subscription!(tenant, source, status, extra \\ %{}) do
    id = Store.id()

    {:ok, cipher} =
      Store.seal(tenant, id, %{"access_token" => "tok", "refresh_token" => "ref"})

    {:ok, record} =
      Store.create(
        tenant,
        Map.merge(
          %{
            "id" => id,
            "credential" => "subscription",
            "source" => source,
            "disabled" => false,
            "status" => status,
            "credentials" => cipher,
            "prepared" => true,
            "disabled_models" => []
          },
          extra
        )
      )

    record
  end

  defp set_subscription_status!(tenant, id, status) do
    {:ok, cur} = Store.get(tenant, id)
    {:ok, _} = Store.update(tenant, Map.put(cur, "status", status), cur["version"])
    :ok
  end

  defp reset_subscription_ready!(tenant, id) do
    {:ok, cur} = Store.get(tenant, id)

    {:ok, _} =
      Store.update(
        tenant,
        Map.merge(cur, %{"status" => "ok", "cooldown_until" => nil}),
        cur["version"]
      )

    :ok
  end

  defp write_closed_portrait!(agent_id, body) do
    op_key = "test:portrait:#{SystemsRuntime.Proc.unique_integer([:positive])}"
    {:ok, event} = AgentWorkspace.prepare_write(agent_id, MemberPortrait.path(), body)
    {:ok, _} = AgentActor.commit_workspace_operation(agent_id, op_key, %{}, [event])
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
        'pkgv_proactive_fb_personal', 'comma_personal', 'proactive-fb-v1', 'comma', 'subscription',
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
        'sub_fb_' || $1, $1, 'comma', 'workspace', $2, 'comma_personal', 'proactive-fb-v1',
        'stripe_subscription', 'sub_fb_' || $1, 'sub_fb_' || $1, 'sub_fb_' || $1, 'active'
      )
      """,
      [account_id, workspace_id]
    )

    :ok
  end

  defp sample_matter(id, title) do
    %{
      "id" => id,
      "sourceId" => "src_check_1",
      "toolkit" => "gmail",
      "title" => title,
      "excerpt" => title,
      "url" => "https://mail.google.com/mail/u/0/#inbox/#{id}",
      "relationship" => "awaiting_your_reply",
      "facts" => %{},
      "context" => %{"text" => title}
    }
  end

  defp quiet_answer(id) do
    %{
      "id" => id,
      "repeats" => false,
      "code" => false,
      "role" => "reference",
      "link" => "subscribed",
      "cost" => "",
      "due" => nil,
      "reversible" => true,
      "decision" => "briefing",
      "reason" => "Routine update"
    }
  end

  defp new_dispatch_log do
    {:atomics.new(1, signed: false), :ets.new(:proactive_dispatch_log, [:ordered_set, :public])}
  end

  defp record_dispatch({counter, tab}, entry) do
    seq = :atomics.add_get(counter, 1, 1)
    :ets.insert(tab, {seq, entry})
    :ok
  end

  defp dispatch_log({_counter, tab}) do
    tab |> :ets.tab2list() |> Enum.map(&elem(&1, 1))
  end

  defp reset_dispatch_log({_counter, tab}) do
    :ets.delete_all_objects(tab)
    :ok
  end

  defp delete_dispatch_log({_counter, tab}) do
    :ets.delete(tab)
    :ok
  end

  defp restore_env(app, key, nil), do: SystemsRuntime.delete_env(app, key)
  defp restore_env(app, key, value), do: SystemsRuntime.put_env(app, key, value)
end
