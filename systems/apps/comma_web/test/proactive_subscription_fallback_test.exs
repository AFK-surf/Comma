defmodule CommaWeb.ProactiveSubscriptionFallbackTest do
  use SystemsClock.Case, async: false

  use SalixAgent.TestSupport.Settle,
    scope: ["Elixir.CommaWeb", "Elixir.Comma", "Elixir.SalixAgent"]

  import Comma.WorkspaceTestSupport
  import Ecto.Query, only: [from: 2]

  alias Comma.{Accounts, MemberSourceItems, Recommendations, Repo}
  alias Comma.Data.{MemberSourceItem, MemberSourceState}
  alias CommaWeb.{HomeMail, ProactiveCheck}
  alias CommaWeb.ProactiveCheck.{Cooldowns, Delivery}
  alias SalixAgent.{AccountPool, Control}
  alias SalixAgent.SubscriptionStore, as: Store
  alias SalixIM.Conversations

  @storage_key :binary.copy(<<7>>, 32)

  setup_all do
    unless SystemsRuntime.Proc.whereis(BillingCore.Repo), do: start_supervised!(BillingCore.Repo)
    Ecto.Adapters.SQL.Sandbox.mode(BillingCore.Repo, :manual)
    :ok
  end

  setup do
    comma_owner = CommaWeb.TestRepoSandbox.start_owner!(:transaction)
    billing_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(BillingCore.Repo, shared: true)

    old_key = SystemsRuntime.get_env(:salix_agent, :subscription_storage_key)
    SystemsRuntime.put_env(:salix_agent, :subscription_storage_key, @storage_key)

    on_exit(fn ->
      if old_key,
        do: SystemsRuntime.put_env(:salix_agent, :subscription_storage_key, old_key),
        else: SystemsRuntime.delete_env(:salix_agent, :subscription_storage_key)

      CommaWeb.TestRepoSandbox.stop_owner(comma_owner)
      Ecto.Adapters.SQL.Sandbox.stop_owner(billing_owner)
    end)

    :ok
  end

  test "a completed check cuts both streaks and a skipped check preserves the new provider outage" do
    {owner, workspace, profile, ctx, home} = setup_owner_with_source("gmail", "src_stall")
    now = SystemsClock.utc_now()
    since = DateTime.add(now, -6 * 3600)
    denied = [%{"error" => "insufficient_credits"}]
    failed = [%{"error" => "provider_unavailable"}]

    for errors <- [denied, failed] do
      insert_proactive_job!(profile.id, "cancelled", %{
        cancelled_at: DateTime.add(now, -10 * 3600),
        errors: errors
      })
    end

    insert_proactive_job!(profile.id, "completed", %{completed_at: DateTime.add(now, -9 * 3600)})
    insert_proactive_job!(profile.id, "discarded", %{discarded_at: since, errors: failed})
    assert :none = ProactiveCheck.provider_cooldown_state(profile.id, now)

    insert_proactive_job!(profile.id, "completed", %{
      completed_at: DateTime.add(now, -3600),
      meta: %{"provider_cooldown_skipped" => true, "billing_cooldown_skipped" => true}
    })

    insert_proactive_job!(profile.id, "cancelled", %{
      cancelled_at: DateTime.add(now, -60),
      meta: %{"provider_cancel_reason" => "http_403"}
    })

    assert %{
             "kind" => "provider",
             "reason" => "http_403",
             "stalled_seconds" => 21600,
             "remaining_s" => 7140
           } =
             Cooldowns.proactive_health(workspace, profile.id, now)

    assert {:ok, %{"proactive_health" => %{"kind" => "provider"}}} =
             HomeMail.status(owner, %{}, ctx.group_id)

    {:ok, notebook} = CommaWeb.ProactiveNotebook.render_for(workspace, owner["id"], %{})
    assert notebook =~ "current model is unavailable"
    refute notebook =~ "http_403"

    {:ok, _} =
      CommaWeb.Proactive.configure(owner, %{}, ctx.group_id, %{
        "enabled" => false,
        "request_id" => "disable-stall"
      })

    assert :ok =
             ProactiveCheck.perform(%Oban.Job{args: %{"profile_id" => profile.id}, attempt: 1})

    {:ok, messages} = Conversations.list_group_conversation_messages(ctx.group_id, home)
    refute Enum.any?(messages, &(get_in(&1, ["metadata", "proactive_stall_notice"]) == true))

    {:ok, _} =
      CommaWeb.Proactive.configure(owner, %{}, ctx.group_id, %{
        "enabled" => true,
        "request_id" => "enable-stall"
      })

    Repo.update!(Ecto.Changeset.change(profile, timezone: "UTC"))

    assert :ok =
             ProactiveCheck.perform(%Oban.Job{args: %{"profile_id" => profile.id}, attempt: 1})

    {:ok, messages} = Conversations.list_group_conversation_messages(ctx.group_id, home)

    assert [notice] =
             Enum.filter(messages, &(get_in(&1, ["metadata", "proactive_stall_notice"]) == true))

    assert hd(notice["content"])["text"] =~ "switch to an available model"

    latest = DateTime.add(now, -30)
    insert_proactive_job!(profile.id, "cancelled", %{cancelled_at: latest, errors: denied})

    assert %{since_at: ^latest, streak: 1} =
             ProactiveCheck.billing_cooldown_state(profile.id, now)

    assert %{"kind" => "billing", "stalled_seconds" => 30} =
             Cooldowns.proactive_health(%{}, profile.id, now)

    insert_proactive_job!(profile.id, "completed", %{completed_at: now})
    assert %{"status" => "ok"} = Cooldowns.proactive_health(workspace, profile.id, now)
  end

  test "health distinguishes an unavailable repo from a recovered profile" do
    previous = Repo.put_dynamic_repo(:unavailable_for_health_test)

    try do
      assert %{"status" => "unknown"} = Cooldowns.proactive_health(%{}, "unavailable")
    after
      Repo.put_dynamic_repo(previous)
    end
  end

  test "pre-flight fallback respects cooldown_ms, disabled_models, explicit pins, and never uses API keys or platform keys" do
    {_owner, workspace, _profile, _ctx, _home} = setup_owner_with_source("gmail", "src_gmail_1")
    tenant = workspace["salix_tenant_id"]
    now_ms = SystemsClock.system_time(:millisecond)

    claude = insert_subscription!(tenant, "claude", "login")

    _codex =
      insert_subscription!(tenant, "codex", "ok", %{"disabled_models" => ["gpt-6.3-astra"]})

    _api_key = insert_api_key!(tenant, "anthropic")

    primary = %{"kind" => "catalog", "model" => "claude-sonnet-5-5", "allow_paid" => false}

    assert {:fallback, %{"kind" => "catalog", "model" => fallback_id, "allow_paid" => false},
            "claude-sonnet-5-5"} = ProactiveCheck.resolve_screening_model(workspace, primary)

    refute fallback_id == "claude-sonnet-5-5"
    refute fallback_id == "gpt-6.3-astra"
    assert AccountPool.dispatchable_catalog?(tenant, fallback_id, false)

    # A cooling primary subscription is not dispatchable, so pre-flight selects the healthy Codex fallback.
    {:ok, cur_claude} = Store.get(tenant, claude["id"])

    {:ok, _cooling_claude} =
      Store.update(
        tenant,
        Map.merge(cur_claude, %{"status" => "ok", "cooldown_until" => now_ms + 20_000}),
        cur_claude["version"]
      )

    refute AccountPool.subscription_dispatchable?(tenant, "claude-sonnet-5-5")
    refute AccountPool.dispatchable_catalog?(tenant, "claude-sonnet-5-5", false)

    assert {:fallback, %{"kind" => "catalog", "model" => ^fallback_id, "allow_paid" => false},
            "claude-sonnet-5-5"} = ProactiveCheck.resolve_screening_model(workspace, primary)

    # Explicit profile pin and platform catalog choices are never overridden.
    pinned = Map.put(primary, "profile_id", claude["id"])
    assert {:primary, ^pinned} = ProactiveCheck.resolve_screening_model(workspace, pinned)

    platform_choice = Map.put(primary, "platform", true)

    assert {:primary, ^platform_choice} =
             ProactiveCheck.resolve_screening_model(workspace, platform_choice)
  end

  test "never falls back to paid API keys when allow_paid is false, and skips cooling or disabled subscriptions" do
    {_owner, workspace, _profile, _ctx, _home} = setup_owner_with_source("gmail", "src_gmail_2")
    tenant = workspace["salix_tenant_id"]
    now_ms = SystemsClock.system_time(:millisecond)

    _claude = insert_subscription!(tenant, "claude", "login")
    _api_key = insert_api_key!(tenant, "anthropic")

    _cooling_codex =
      insert_subscription!(tenant, "codex", "ok", %{"cooldown_until" => now_ms + 60_000})

    _disabled_codex = insert_subscription!(tenant, "codex", "ok", %{"disabled" => true})

    primary = %{"kind" => "catalog", "model" => "claude-sonnet-5-5", "allow_paid" => false}

    assert :none == AccountPool.fallback_subscription_model(tenant, ["claude-sonnet-5-5"])
    assert {:primary, ^primary} = ProactiveCheck.resolve_screening_model(workspace, primary)
  end

  test "real funding attribution: subscription 402 triggers fallback & recovery; API key 402 (even after disabled) and platform model_unavailable never do" do
    {_owner, workspace, _profile, _ctx, _home} =
      setup_owner_with_source("gmail", "src_gmail_quota")

    tenant = workspace["salix_tenant_id"]
    now = SystemsClock.utc_now()

    sub_only_choice = %{
      "kind" => "catalog",
      "model" => "claude-sonnet-5-5",
      "allow_paid" => false
    }

    paid_choice = %{"kind" => "catalog", "model" => "claude-sonnet-5-5", "allow_paid" => true}
    fallback_choice = %{"kind" => "catalog", "model" => "gpt-6.2-astra", "allow_paid" => false}

    # Real LLM.Error classification for subscription pool vs API key vs platform funding.
    {:error, raw_402} =
      SalixAgent.LLM.Error.http("anthropic", 402, %{"error" => %{"message" => "Payment required"}})

    {:error, stopped_quota} = SalixAgent.LLM.Error.provider_quota({:error, raw_402})

    {:ok, sub_reason, nil} =
      SalixAgent.LLM.Error.account_provider_error(
        Map.put(stopped_quota, "funding", %{"source" => "claude"})
      )

    {:ok, key_reason, nil} =
      SalixAgent.LLM.Error.account_provider_error(
        Map.put(stopped_quota, "funding", %{
          "source" => "anthropic",
          "profile_id" => "sub_key_1",
          "profile_name" => "Anthropic Key"
        })
      )

    {:error, stopped_platform} = SalixAgent.LLM.Error.platform_provider_quota({:error, raw_402})

    {:ok, platform_reason, nil} =
      SalixAgent.LLM.Error.account_provider_error(
        Map.put(stopped_platform, "funding", %{"source" => "platform"})
      )

    assert sub_reason == "subscription_quota_exhausted"
    assert key_reason == "provider_quota_exhausted"
    assert platform_reason == "platform_model_unavailable"

    sub_err = {:provider_unavailable, sub_reason, nil}
    key_err = {:provider_unavailable, key_reason, nil}
    platform_err = {:provider_unavailable, platform_reason, nil}

    assert Cooldowns.subscription_fallback_reason?(sub_err)
    refute Cooldowns.subscription_fallback_reason?(key_err)
    refute Cooldowns.subscription_fallback_reason?(platform_err)

    matter = sample_matter("m_quota", "Invoice due")

    ports_builder = fn err ->
      fn active_model ->
        %{
          clock: %{now_ms: DateTime.to_unix(now, :millisecond), at: now},
          decide: :skip,
          sources: %{with_evidence: & &1},
          llm: fn _input, _opts ->
            if active_model["model"] == "claude-sonnet-5-5" do
              {:error, err}
            else
              assert active_model["allow_paid"] == false
              {:ok, quiet_answer("m_quota")}
            end
          end,
          screen_concurrency: 1
        }
      end
    end

    # Subscription-funded 402 falls back reactively to healthy Codex (with allow_paid: false).
    assert {:ok, [{_m, {:ok, {:settle, "briefing", _}}}], ^fallback_choice} =
             ProactiveCheck.screen_batch_with_fallback(
               [matter],
               %{},
               ports_builder.(sub_err),
               paid_choice,
               fn -> {:ok, fallback_choice} end
             )

    # API-key-funded 402 does NOT trigger reactive subscription fallback (even with no keys left).
    assert {:fatal, {:error, ^key_err}, ^paid_choice, nil} =
             ProactiveCheck.screen_batch_with_fallback(
               [matter],
               %{},
               ports_builder.(key_err),
               paid_choice,
               fn -> {:ok, fallback_choice} end
             )

    # Recovery check: healthy Codex lifts subscription_quota_exhausted cooldown...
    _codex = insert_subscription!(tenant, "codex", "ok")
    set_router_model!(workspace, sub_only_choice)

    sub_state = %{
      job_id: 101,
      at: now,
      meta: %{
        "provider_cancel_reason" => "subscription_quota_exhausted",
        "provider_cancel_model" => Cooldowns.model_choice_identifier(sub_only_choice)
      },
      errors: []
    }

    assert ProactiveCheck.provider_recovered?(workspace, sub_state)

    # ...but NEVER lifts cooldown for API-key provider_quota_exhausted (even with key disabled)...
    api_key = insert_api_key!(tenant, "anthropic")
    {:ok, cur_key} = Store.get(tenant, api_key["id"])
    {:ok, _} = Store.update(tenant, Map.put(cur_key, "disabled", true), cur_key["version"])
    set_router_model!(workspace, paid_choice)

    key_state = %{
      job_id: 102,
      at: now,
      meta: %{
        "provider_cancel_reason" => "provider_quota_exhausted",
        "provider_cancel_model" => Cooldowns.model_choice_identifier(paid_choice)
      },
      errors: []
    }

    refute ProactiveCheck.provider_recovered?(workspace, key_state)

    # ...and NEVER lifts cooldown for platform_model_unavailable via a tenant subscription.
    _claude = insert_subscription!(tenant, "claude", "ok")

    platform_state = %{
      job_id: 103,
      at: now,
      meta: %{
        "provider_cancel_reason" => "platform_model_unavailable",
        "provider_cancel_model" => Cooldowns.model_choice_identifier(paid_choice)
      },
      errors: []
    }

    refute ProactiveCheck.provider_recovered?(workspace, platform_state)
  end

  test "cross-pass #8285 [RESOLVED] anchor survives when [ALERT] retries alone on pass 2" do
    now = SystemsClock.utc_now()
    alert_ts = DateTime.add(now, -300, :second)
    resolved_ts = DateTime.add(now, -60, :second)

    alert_matter = %{
      "id" => "m_alert",
      "sourceId" => "src_mail_1",
      "toolkit" => "gmail",
      "title" => "[ALERT] DB CPU high on prod-1",
      "excerpt" => "CPU exceeded 95%",
      "url" => "https://mail.google.com/mail/u/0/#inbox/alert_1",
      "relationship" => "awaiting_your_reply",
      "facts" => %{
        "from" => "alerts@datadoghq.com",
        "messageTimestamp" => DateTime.to_iso8601(alert_ts)
      },
      "context" => %{"text" => "CPU exceeded 95%"}
    }

    resolved_matter = %{
      "id" => "m_resolved",
      "sourceId" => "src_mail_1",
      "toolkit" => "gmail",
      "title" => "[RESOLVED] DB CPU high on prod-1",
      "excerpt" => "Recovered to 18%",
      "url" => "https://mail.google.com/mail/u/0/#inbox/resolved_1",
      "relationship" => "awaiting_your_reply",
      "facts" => %{
        "from" => "alerts@datadoghq.com",
        "messageTimestamp" => DateTime.to_iso8601(resolved_ts)
      },
      "context" => %{"text" => "Recovered to 18%"}
    }

    primary = %{"kind" => "catalog", "model" => "claude-sonnet-5-5", "allow_paid" => false}
    fallback = %{"kind" => "catalog", "model" => "gpt-6.2-astra", "allow_paid" => false}
    llm_calls = :ets.new(:llm_calls_8285, [:bag, :public])

    ports_builder = fn active_model ->
      abort = :atomics.new(1, signed: false)

      %{
        clock: %{now_ms: DateTime.to_unix(now, :millisecond), at: now},
        decide: :skip,
        sources: %{with_evidence: & &1},
        llm: fn input, _opts ->
          id = hd(input["candidates"])["id"]
          :ets.insert(llm_calls, {active_model["model"], id})

          if active_model["model"] == "claude-sonnet-5-5" do
            {:error, {:provider_unavailable, "subscription_authentication_required", nil}}
          else
            {:ok, quiet_answer(id)}
          end
        end,
        screen_concurrency: 1,
        abort_ref: abort,
        abort_on_error?: &Cooldowns.abort_batch_error?/1
      }
    end

    # Pass 1 hits [RESOLVED] first (fails with subscription error and trips abort),
    # so [ALERT] is :batch_aborted and retries in pass 2 without [RESOLVED] in aborted_matters.
    assert {:ok, screened, ^fallback} =
             ProactiveCheck.screen_batch_with_fallback(
               [resolved_matter, alert_matter],
               %{},
               ports_builder,
               primary,
               fn -> {:ok, fallback} end
             )

    alert_result =
      Enum.find_value(screened, fn
        {%{"id" => "m_alert"}, res} -> res
        _ -> nil
      end)

    # [ALERT] must settle locally as resolved on pass 2 without calling the fallback LLM.
    assert {:ok, {:settle_local, "resolved", %{"alert_already_resolved" => true}}} = alert_result
    refute Enum.any?(:ets.tab2list(llm_calls), &(&1 == {"gpt-6.2-astra", "m_alert"}))
    :ets.delete(llm_calls)
  end

  test "pre-flight and reactive fallback http_403 preserve primary recovery without re-picking the failed fallback, and model_choice_identifier distinguishes platform: true" do
    {_owner, workspace, profile, _ctx, _home} = setup_owner_with_source("gmail", "src_gmail_403")
    tenant = workspace["salix_tenant_id"]
    now = SystemsClock.utc_now()

    primary = %{"kind" => "catalog", "model" => "claude-sonnet-5-5", "allow_paid" => false}
    platform_same = %{"kind" => "catalog", "model" => "claude-sonnet-5-5", "platform" => true}
    kimi = insert_subscription!(tenant, "kimi-code", "ok")
    {:ok, kimi_model_id} = AccountPool.fallback_subscription_model(tenant, ["claude-sonnet-5-5"])

    other_models =
      SalixAgent.Models.list()
      |> Enum.map(& &1["id"])
      |> Enum.reject(&(&1 == kimi_model_id))

    {:ok, cur_kimi} = Store.get(tenant, kimi["id"])

    {:ok, _} =
      Store.update(
        tenant,
        Map.put(cur_kimi, "disabled_models", other_models),
        cur_kimi["version"]
      )

    fallback = %{"kind" => "catalog", "model" => kimi_model_id, "allow_paid" => false}

    assert Cooldowns.model_choice_identifier(primary) == "catalog:claude-sonnet-5-5"

    assert Cooldowns.model_choice_identifier(platform_same) ==
             "catalog:claude-sonnet-5-5:platform"

    refute Cooldowns.model_choice_identifier(primary) ==
             Cooldowns.model_choice_identifier(platform_same)

    matter = sample_matter("m_403", "Need your approval")

    # Pre-flight fallback already selected `fallback`, which then fails with http_403.
    preflight_ports = fn _active_model ->
      %{
        clock: %{now_ms: DateTime.to_unix(now, :millisecond), at: now},
        decide: :skip,
        sources: %{with_evidence: & &1},
        llm: fn _input, _opts -> {:error, {:provider_unavailable, "http_403", nil}} end,
        screen_concurrency: 1
      }
    end

    assert {:fatal, {:error, {:provider_unavailable, "http_403", nil}}, ^fallback,
            "subscription_accounts_unavailable"} =
             ProactiveCheck.screen_batch_with_fallback(
               [matter],
               %{},
               preflight_ports,
               fallback,
               fn -> :none end,
               "subscription_accounts_unavailable"
             )

    # Persist cancel metadata with fallback's http_403, primary reason, and failed fallback model.
    job = insert_proactive_job!(profile.id, "executing", %{meta: %{}})

    assert %DateTime{} =
             since =
             Cooldowns.record_provider_cancel_meta(
               job,
               workspace,
               primary,
               {:provider_unavailable, "http_403", nil},
               "subscription_accounts_unavailable",
               fallback
             )

    saved = Repo.get!(Oban.Job, job.id)
    assert saved.meta["provider_since_ms"] == DateTime.to_unix(since, :millisecond)
    assert saved.meta["provider_cancel_reason"] == "http_403"
    assert saved.meta["provider_primary_reason"] == "subscription_accounts_unavailable"
    assert saved.meta["provider_cancel_model"] == "catalog:claude-sonnet-5-5"
    assert saved.meta["provider_failed_fallback_model"] == kimi_model_id

    set_router_model!(workspace, primary)
    state = %{job_id: job.id, at: now, meta: saved.meta, errors: []}

    # The same failed fallback (kimi-code) MUST NOT trigger false recovery!
    refute ProactiveCheck.provider_recovered?(workspace, state)

    # Adding a third healthy fallback (codex) DOES trigger recovery.
    codex = insert_subscription!(tenant, "codex", "ok")
    assert ProactiveCheck.provider_recovered?(workspace, state)

    # Removing codex returns to cooldown; re-authenticating primary Claude lifts cooldown.
    {:ok, cur_codex} = Store.get(tenant, codex["id"])
    {:ok, _} = Store.update(tenant, Map.put(cur_codex, "disabled", true), cur_codex["version"])
    refute ProactiveCheck.provider_recovered?(workspace, state)

    _claude = insert_subscription!(tenant, "claude", "ok")
    assert ProactiveCheck.provider_recovered?(workspace, state)

    # Switching from broken subscription catalog model to platform model also lifts cooldown.
    set_router_model!(workspace, %{"kind" => "platform", "tier" => "router"})
    assert ProactiveCheck.provider_recovered?(workspace, state)
  end

  test "one matter's transport errors or crash leave its peers delivered and back off alone" do
    {_owner, workspace, profile, ctx, home} =
      setup_owner_with_source("gmail", "src_gmail_mixed")

    now = SystemsClock.utc_now()
    now_ms = DateTime.to_unix(now, :millisecond)
    keys = ~w(ok_a flaky crash ok_b)

    records =
      Map.new(keys, fn key ->
        {key,
         insert_pending_item!(profile.id, "src_gmail_mixed", key, %{
           url: "https://mail.google.com/mail/u/0/#inbox/#{key}",
           title: "Approval request #{key}",
           excerpt: "Please approve request #{key}.",
           context: %{"text" => "Please approve request #{key}."},
           changed_at: DateTime.add(now, -60, :second)
         })}
      end)

    insert_state!(profile.id, "src_gmail_mixed", keys, now)
    primary = %{"kind" => "catalog", "model" => "claude-sonnet-5-5", "allow_paid" => false}
    flaky_id = ProactiveCheck.view(records["flaky"])["id"]
    crash_id = ProactiveCheck.view(records["crash"])["id"]
    calls = :counters.new(1, [])

    ports_builder = fn _model ->
      %{
        clock: %{now_ms: now_ms, at: now},
        decide: :skip,
        sources: %{with_evidence: & &1},
        llm: fn input, _opts ->
          case hd(input["candidates"])["id"] do
            ^flaky_id ->
              :counters.add(calls, 1, 1)
              {:error, {:model_error, "transport_error"}}

            ^crash_id ->
              exit(:boom)

            id ->
              {:ok, interrupt_answer(id)}
          end
        end,
        screen_concurrency: 4,
        abort_ref: :atomics.new(1, signed: false),
        abort_on_error?: &Cooldowns.abort_batch_error?/1
      }
    end

    assert {:ok, screened, ^primary} =
             ProactiveCheck.screen_batch_with_fallback(
               Enum.map(keys, &ProactiveCheck.view(records[&1])),
               %{},
               ports_builder,
               primary,
               fn -> flunk("a partial failure must not switch the model") end
             )

    # One retry in place, then the matter fails alone.
    assert :counters.get(calls, 1) == 2

    {:ok, conversation} = Conversations.get_group_conversation_record(ctx.group_id, home)

    assert {:ok, :routed} =
             ProactiveCheck.route_screened(
               workspace,
               ctx,
               home,
               profile,
               conversation,
               screened,
               now_ms
             )

    attention = Map.new(records, fn {key, r} -> {key, Repo.reload!(r).attention} end)
    assert %{"outcome" => "routed"} = attention["ok_a"]
    assert %{"outcome" => "routed"} = attention["ok_b"]
    assert %{"outcome" => "retry", "failures" => 1, "isolated" => false} = attention["flaky"]
    assert %{"outcome" => "retry", "failures" => 1, "isolated" => false} = attention["crash"]
  end

  test "a transient model error recovers on its one retry" do
    calls = :counters.new(1, [])

    ports = %{
      decide: :skip,
      llm: fn input, _opts ->
        :counters.add(calls, 1, 1)

        if :counters.get(calls, 1) == 1,
          do: {:error, {:model_error, "retryable_provider_error"}},
          else: {:ok, quiet_answer(hd(input["candidates"])["id"])}
      end
    }

    assert {[{_matter, {:ok, {:settle, "briefing", _assessment}}}], _meta} =
             CommaWeb.ProactiveCheck.Pipeline.screen_batch(
               [sample_matter("m_retry", "Weekly notes")],
               %{},
               ports
             )

    assert :counters.get(calls, 1) == 2
  end

  test "handing over fits the job's time: late matters skip the briefing, then stay pending" do
    {_owner, workspace, profile, ctx, home} =
      setup_owner_with_source("gmail", "src_gmail_deadline")

    test_pid = self()

    # Hands over three fresh matters with `left_ms` of the job left, while each
    # briefing takes `brief_ms`. Returns the outcomes of the matters in order.
    hand_over = fn round, left_ms, brief_ms ->
      now = SystemsClock.utc_now()
      keys = for n <- 1..3, do: "#{round}_#{n}"

      records =
        for {key, n} <- Enum.with_index(keys) do
          insert_pending_item!(profile.id, "src_gmail_deadline", key, %{
            url: "https://mail.google.com/mail/u/0/#inbox/#{key}",
            title: "Approval request #{key}",
            excerpt: "Please approve request #{key}.",
            context: %{"text" => "Please approve request #{key}."},
            facts: %{"sender" => "Lin <lin@example.com>"},
            changed_at: DateTime.add(now, n - 60, :second)
          })
        end

      insert_state!(profile.id, "src_gmail_deadline", keys, now)
      {:ok, conversation} = Conversations.get_group_conversation_record(ctx.group_id, home)

      {:ok, _history, tail_seq} =
        CommaWeb.ProactiveDirectHome.snapshot_history(ctx.group_id, home)

      screened =
        for record <- records do
          matter = Map.put(ProactiveCheck.view(record), "linked", [])
          {matter, ProactiveCheck.decide(interrupt_answer(matter["id"]), matter, now)}
        end

      result =
        ProactiveCheck.route_screened(
          workspace,
          ctx,
          home,
          profile,
          conversation,
          screened,
          DateTime.to_unix(now, :millisecond),
          3,
          snapshot_tail_seq: tail_seq,
          job_deadline_ms: SystemsClock.monotonic_time(:millisecond) + left_ms,
          gather_fn: fn _item, _evidence ->
            %{thread: [], research: [%{"source" => "pool", "query" => "q", "matches" => ["m"]}]}
          end,
          brief_fn: fn _input, _locale, _now ->
            send(test_pid, {:briefed, round})
            SystemsClock.advance(brief_ms)
            {:error, :unused}
          end
        )

      {result, for(record <- records, do: Repo.reload!(record).attention["outcome"])}
    end

    # 29 s: the first briefing takes 12 s, which leaves the next two no time for
    # theirs, but time to be sent with the screening's message.
    assert {{:ok, :routed}, ["routed", "routed", "routed"]} = hand_over.("a", 29_000, 12_000)
    assert_received {:briefed, "a"}
    refute_received {:briefed, "a"}

    # 21 s: after the first only 9 s are left, too little to start another.
    assert {{:ok, :routed}, ["routed", nil, nil]} = hand_over.("b", 21_000, 12_000)

    # Too little time to commit after the reads: nothing is sent or settled.
    assert {{:ok, :deferred}, [nil, nil, nil]} = hand_over.("c", 21_000, 17_000)
    assert {{:ok, :deferred}, [nil, nil, nil]} = hand_over.("d", 9_000, 0)
    assert MemberSourceItems.ready_followup_pending?(profile.id)
  end

  test "no Home commit starts late: neither after the item lock nor instead of a refused direct one" do
    {_owner, workspace, profile, ctx, home} =
      setup_owner_with_source("gmail", "src_gmail_late")

    test_pid = self()

    # Hands over one matter while the owner writes in Home, so the direct
    # delivery is refused. `burn_ms` passes at `moment`: while the item is being
    # locked, or once the commit has started.
    hand_over = fn key, moment, burn_ms ->
      now = SystemsClock.utc_now()

      record =
        insert_pending_item!(profile.id, "src_gmail_late", key, %{
          url: "https://mail.google.com/mail/u/0/#inbox/#{key}",
          title: "Approval request #{key}",
          excerpt: "Please approve request #{key}.",
          context: %{"text" => "Please approve request #{key}."},
          facts: %{"sender" => "Lin <lin@example.com>"},
          changed_at: DateTime.add(now, -60, :second)
        })

      insert_state!(profile.id, "src_gmail_late", [key], now)
      {:ok, conversation} = Conversations.get_group_conversation_record(ctx.group_id, home)

      {:ok, _history, tail_seq} =
        CommaWeb.ProactiveDirectHome.snapshot_history(ctx.group_id, home)

      matter = Map.put(ProactiveCheck.view(record), "linked", [])
      left = :atomics.new(1, signed: false)

      handler = fn _event, _measurements, %{query: query}, _config ->
        if self() == test_pid and burn_ms > 0 do
          now? =
            case {moment, :atomics.get(left, 1)} do
              {:lock, 0} -> query =~ "FOR SHARE"
              {:commit, 1} -> true
              _ -> false
            end

          if query =~ "FOR SHARE" or now?, do: :atomics.add(left, 1, 1)
          if now?, do: SystemsClock.advance(burn_ms)
        end
      end

      :ok = :telemetry.attach({__MODULE__, key}, [:comma, :repo, :query], handler, nil)

      result =
        ProactiveCheck.route_screened(
          workspace,
          ctx,
          home,
          profile,
          conversation,
          [{matter, ProactiveCheck.decide(interrupt_answer(matter["id"]), matter, now)}],
          DateTime.to_unix(now, :millisecond),
          3,
          snapshot_tail_seq: tail_seq,
          job_deadline_ms: SystemsClock.monotonic_time(:millisecond) + 30_000,
          gather_fn: fn _item, _evidence ->
            %{thread: [], research: [%{"source" => "pool", "query" => "q", "matches" => ["m"]}]}
          end,
          brief_fn: fn _input, _locale, _now ->
            {:ok, _} =
              SalixIM.RouterConversationInput.append_user_message(ctx.group_id, %{
                "content" => "On it"
              })

            {:error, :unused}
          end
        )

      :telemetry.detach({__MODULE__, key})
      if burn_ms > 0, do: assert(:atomics.get(left, 1) >= 1)
      {:ok, after_conv} = Conversations.get_group_conversation_record(ctx.group_id, home)

      committed? =
        after_conv
        |> SalixIM.MailInteraction.entries()
        |> Map.values()
        |> Enum.any?(&(&1["subject"] == "Approval request #{key}"))

      {result, Repo.reload!(record).attention["outcome"], committed?}
    end

    # With time left the refused direct delivery goes to the Router.
    assert {{:ok, :routed}, "routed", true} = hand_over.("early", :commit, 0)
    assert {{:ok, :deferred}, nil, false} = hand_over.("late_escalation", :commit, 26_000)
    assert {{:ok, :deferred}, nil, false} = hand_over.("late_lock", :lock, 26_000)
  end

  test "the fallback's answers survive item failures around them" do
    primary = %{"kind" => "catalog", "model" => "claude-sonnet-5-5", "allow_paid" => false}
    fallback = %{"kind" => "catalog", "model" => "gpt-6.2-astra", "allow_paid" => false}
    matters = for id <- ~w(a b c), do: sample_matter(id, "Request #{id}")
    signed_out = {:error, {:provider_unavailable, "subscription_authentication_required", nil}}
    permanent = {:error, {:model_error, "permanent_provider_error"}}
    transient = {:error, {:model_error, "transport_error"}}

    screen = fn llm ->
      ProactiveCheck.screen_batch_with_fallback(
        matters,
        %{},
        fn model ->
          primary? = model == primary

          %{
            decide: :skip,
            llm: fn input, _opts -> llm.(primary?, hd(input["candidates"])["id"]) end,
            abort_ref: :atomics.new(1, signed: false),
            abort_on_error?: &Cooldowns.abort_batch_error?/1
          }
        end,
        primary,
        fn -> {:ok, fallback} end
      )
    end

    # Two item failures kept from the primary are not its outage.
    assert {:ok, [{_a, ^permanent}, {_b, ^permanent}, {_c, {:ok, {:settle, _, _}}}], ^fallback} =
             screen.(fn
               true, "c" -> signed_out
               true, _id -> permanent
               false, id -> {:ok, quiet_answer(id)}
             end)

    # The fallback's transient failure on the first matter does not keep the
    # ones the primary never started from it.
    assert {:ok, [{_, ^transient}, {_, {:ok, {:settle, _, _}}}, {_, {:ok, {:settle, _, _}}}],
            ^fallback} =
             screen.(fn
               true, _id -> signed_out
               false, "a" -> transient
               false, id -> {:ok, quiet_answer(id)}
             end)

    # A fallback without its account, or without any answer, still ends the batch.
    assert {:fatal, ^signed_out, ^fallback, "subscription_authentication_required"} =
             screen.(fn _primary?, _id -> signed_out end)

    assert {:fatal, ^transient, ^fallback, "subscription_authentication_required"} =
             screen.(fn
               true, _id -> signed_out
               false, _id -> transient
             end)
  end

  test "a batch without time for any matter fails instead of checking again at once" do
    primary = %{"kind" => "catalog", "model" => "claude-sonnet-5-5", "allow_paid" => false}

    assert {:fatal, {:error, :screen_budget_exhausted}, ^primary, nil} =
             ProactiveCheck.screen_batch_with_fallback(
               [sample_matter("late", "Request")],
               %{},
               fn _model ->
                 %{
                   decide: :skip,
                   llm: fn _input, _opts -> flunk("no time is left for a call") end,
                   screen_concurrency: 8,
                   batch_deadline_ms: SystemsClock.monotonic_time(:millisecond) + 1_000
                 }
               end,
               primary,
               fn -> :none end
             )
  end

  test "a batch in which every matter fails still snoozes, and still falls back once" do
    matters = for n <- 1..3, do: sample_matter("m_down_#{n}", "Request #{n}")
    primary = %{"kind" => "catalog", "model" => "claude-sonnet-5-5", "allow_paid" => false}
    fallback = %{"kind" => "catalog", "model" => "gpt-6.2-astra", "allow_paid" => false}

    screen = fn llm, lookup ->
      ProactiveCheck.screen_batch_with_fallback(
        matters,
        %{},
        fn model ->
          %{
            decide: :skip,
            llm: fn input, _opts -> llm.(model["model"], hd(input["candidates"])["id"]) end,
            screen_concurrency: 3,
            abort_ref: :atomics.new(1, signed: false),
            abort_on_error?: &Cooldowns.abort_batch_error?/1
          }
        end,
        primary,
        lookup
      )
    end

    transient = {:model_error, "transport_error"}

    assert {:fatal, {:error, ^transient}, ^primary, nil} =
             screen.(fn _model, _id -> {:error, transient} end, fn -> :none end)

    assert {:snooze, _seconds} = Cooldowns.job_error_disposition(transient, 1)

    # The subscription is out for every matter: the fallback answers them all,
    # except one that crashed on the primary and fails alone.
    assert {:ok, screened, ^fallback} =
             screen.(
               fn
                 "claude-sonnet-5-5", "m_down_1" ->
                   exit(:boom)

                 "claude-sonnet-5-5", _id ->
                   {:error, {:provider_unavailable, "subscription_authentication_required", nil}}

                 _fallback, id ->
                   {:ok, quiet_answer(id)}
               end,
               fn -> {:ok, fallback} end
             )

    assert [
             {%{"id" => "m_down_1"}, {:error, :screen_task_crashed}},
             {%{"id" => "m_down_2"}, {:ok, {:settle, "briefing", _}}},
             {%{"id" => "m_down_3"}, {:ok, {:settle, "briefing", _}}}
           ] = screened
  end

  test "contended 5s lock snooze clears stale provider_cancel_* metadata" do
    {_owner, _workspace, profile, _ctx, _home} =
      setup_owner_with_source("gmail", "src_gmail_lock")

    now = SystemsClock.utc_now()
    now_ms = DateTime.to_unix(now, :millisecond)

    # Another job currently holds the profile execution lock.
    _holder =
      insert_proactive_job!(profile.id, "executing", %{
        meta: %{
          "proactive_lock_until_ms" => now_ms + 60_000,
          "proactive_lock_token" => "holder:1:#{now_ms}"
        }
      })

    # Waking job still carries stale provider_cancel_* metadata from an earlier provider snooze.
    contended =
      insert_proactive_job!(profile.id, "executing", %{
        meta: %{
          "provider_cancel_reason" => "quota_exhausted",
          "provider_cancel_model" => "catalog:claude-sonnet-5-5",
          "provider_cancel_at_ms" => now_ms - 60_000,
          "provider_primary_reason" => "subscription_authentication_required"
        }
      })

    assert {:snooze, 5} == ProactiveCheck.perform(contended)

    reloaded = Repo.get!(Oban.Job, contended.id)
    assert is_nil(reloaded.meta["provider_cancel_reason"])
    assert is_nil(reloaded.meta["provider_cancel_model"])
    assert is_nil(reloaded.meta["provider_cancel_at_ms"])
    assert is_nil(reloaded.meta["provider_primary_reason"])
  end

  test "batch-wide permanent_provider_error preserves 1-hour snooze instead of immediate cancel" do
    m1 = sample_matter("m_perm_1", "First")
    m2 = sample_matter("m_perm_2", "Second")

    pairs = [
      {m1, {:error, {:model_error, "permanent_provider_error"}}},
      {m2, {:error, {:model_error, "permanent_provider_error"}}}
    ]

    assert {:error, {:provider_unavailable, "permanent_provider_error", nil}} ==
             Cooldowns.pass_batch_fatal(pairs)

    assert {:snooze, 3600} ==
             Cooldowns.job_error_disposition(
               {:provider_unavailable, "permanent_provider_error", nil},
               1
             )
  end

  test "normal future-scheduled backoff does not block fresh OTP delivery and keeps its backoff untouched" do
    {_owner, _workspace, profile, _ctx, _home} =
      setup_owner_with_source("gmail", "src_gmail_backoff")

    now = SystemsClock.utc_now()
    backoff_at = DateTime.add(now, 900, :second)

    # Normal job in 15m transient backoff (NO provider_cancel_reason).
    normal =
      insert_proactive_job!(profile.id, "scheduled", %{
        scheduled_at: backoff_at,
        meta: %{}
      })

    refute ProactiveCheck.provider_cooldown_active?(profile.id, now)

    # Without a fresh OTP, enqueue conflicts on the scheduled normal job without creating otp_only.
    assert {:ok, %Oban.Job{id: existing_id}} = ProactiveCheck.enqueue(profile.id)
    assert existing_id == normal.id

    # A fresh OTP arrives behind 24 older emails.
    old_keys =
      for idx <- 1..24 do
        key = "k_old_#{idx}"
        ts = DateTime.add(now, -3_600 - idx * 60, :second)

        insert_pending_item!(profile.id, "src_gmail_backoff", key, %{
          url: "https://mail.google.com/mail/u/0/#inbox/old_#{idx}",
          title: "Older message #{idx}",
          excerpt: "Routine #{idx}",
          facts: %{"messageTimestamp" => DateTime.to_iso8601(ts)},
          changed_at: ts
        })

        key
      end

    otp_ts = DateTime.add(now, -60, :second)

    insert_pending_item!(profile.id, "src_gmail_backoff", "k_fresh_otp", %{
      url: "https://mail.google.com/mail/u/0/#inbox/fresh_otp",
      title: "Your sign-in verification code",
      excerpt: "Use verification code 482910 to sign in.",
      context: %{"text" => "Your sign-in verification code is 482910."},
      facts: %{"messageTimestamp" => DateTime.to_iso8601(otp_ts)},
      changed_at: otp_ts
    })

    insert_state!(profile.id, "src_gmail_backoff", old_keys ++ ["k_fresh_otp"], now)

    # pending_fresh_mail puts the 25th fresh OTP first.
    fresh_mail =
      MemberSourceItems.pending_fresh_mail(profile.id, DateTime.add(now, -900, :second), 24)

    assert hd(fresh_mail).item_key == "k_fresh_otp"

    # Enqueue spawns an independent otp_only job while leaving the normal 15m backoff untouched!
    assert {:ok, %Oban.Job{args: %{"profile_id" => pid, "otp_only" => true}}} =
             ProactiveCheck.enqueue(profile.id)

    assert pid == profile.id

    reloaded_normal = Repo.get!(Oban.Job, normal.id)
    assert reloaded_normal.state == "scheduled"
    assert DateTime.compare(reloaded_normal.scheduled_at, backoff_at) == :eq
  end

  test "queued otp_only job resumes snoozed normal job when subscription has recovered before execution" do
    {_owner, workspace, profile, _ctx, _home} =
      setup_owner_with_source("gmail", "src_gmail_resume")

    tenant = workspace["salix_tenant_id"]
    now = SystemsClock.utc_now()
    now_ms = DateTime.to_unix(now, :millisecond)

    _claude = insert_subscription!(tenant, "claude", "login")
    primary = %{"kind" => "catalog", "model" => "claude-sonnet-5-5", "allow_paid" => false}
    set_router_model!(workspace, primary)

    snoozed =
      insert_proactive_job!(profile.id, "scheduled", %{
        scheduled_at: DateTime.add(now, 7_200, :second),
        meta: %{
          "provider_cancel_reason" => "quota_exhausted",
          "provider_cancel_model" => "catalog:claude-sonnet-5-5",
          "provider_cancel_at_ms" => now_ms - 60_000
        }
      })

    otp_ts = DateTime.add(now, -60, :second)

    insert_pending_item!(profile.id, "src_gmail_resume", "k_otp_resume", %{
      url: "https://mail.google.com/mail/u/0/#inbox/otp_resume",
      title: "Your login verification code",
      excerpt: "Use verification code 739201 to sign in.",
      context: %{"text" => "Your login verification code is 739201."},
      facts: %{"messageTimestamp" => DateTime.to_iso8601(otp_ts)},
      changed_at: otp_ts
    })

    insert_state!(profile.id, "src_gmail_resume", ["k_otp_resume"], now)

    assert {:ok, %Oban.Job{id: otp_job_id, args: %{"otp_only" => true}}} =
             ProactiveCheck.enqueue(profile.id)

    # Before otp_only executes, a healthy Codex subscription becomes available!
    _healthy_codex = insert_subscription!(tenant, "codex", "ok")

    otp_job =
      Repo.get!(Oban.Job, otp_job_id)
      |> Ecto.Changeset.change(state: "executing", attempt: 1, attempted_at: now)
      |> Repo.update!()

    assert :ok == ProactiveCheck.perform(otp_job)

    # The snoozed normal job is immediately pulled forward to available!
    resumed = Repo.get!(Oban.Job, snoozed.id)
    assert resumed.state == "available"
    assert is_nil(resumed.meta["provider_cancel_reason"])
  end

  test "OTP arriving at 9:50 and finishing screening at 10:15 is vetoed by live clock in both Screening.decide and Delivery.dispose" do
    {_owner, workspace, profile, ctx, home} =
      setup_owner_with_source("gmail", "src_gmail_otp_exp")

    batch_start = SystemsClock.utc_now()
    batch_start_ms = DateTime.to_unix(batch_start, :millisecond)
    # Received 9m50s before batch start -> fresh at batch start!
    otp_ts = DateTime.add(batch_start, -590, :second)

    record =
      insert_pending_item!(profile.id, "src_gmail_otp_exp", "k_otp_950", %{
        url: "https://mail.google.com/mail/u/0/#inbox/otp_950",
        title: "Your sign-in code",
        excerpt: "Use code 918273 to sign in.",
        context: %{"text" => "Use code 918273 to sign in."},
        facts: %{"messageTimestamp" => DateTime.to_iso8601(otp_ts)},
        changed_at: otp_ts
      })

    insert_state!(profile.id, "src_gmail_otp_exp", ["k_otp_950"], batch_start)

    matter = ProactiveCheck.view(record)

    answer = %{
      "id" => matter["id"],
      "repeats" => false,
      "code" => true,
      "role" => "act",
      "link" => "account",
      "cost" => "Sign-in expires",
      "due" => nil,
      "reversible" => true,
      "decision" => "interrupt",
      "reason" => "Fresh login code",
      "message" => "Your sign-in code is 918273."
    }

    # At 9m50s, code is still fresh and produces a handoff.
    assert {:ok, {:handoff, handoff_item, handoff_msg}} =
             ProactiveCheck.decide(answer, matter, batch_start)

    # Simulate 25 seconds elapsing across two screening passes (now 10m15s old!).
    # Pipeline with live clock vetoes inside Screening.decide even though batch_start was 9m50s.
    {[
       {_m, {:ok, {:settle, "briefing", %{"veto" => "expired_code", "code" => true}}}}
     ], _meta} =
      CommaWeb.ProactiveCheck.Pipeline.screen_batch(
        [matter],
        %{},
        %{
          clock: %{now_ms: batch_start_ms, at: batch_start, live: true},
          decide: :skip,
          sources: %{with_evidence: & &1},
          llm: fn _input, _opts ->
            SystemsClock.advance(25_000)
            {:ok, answer}
          end,
          screen_concurrency: 1
        }
      )

    # Delivery.dispose also vetoes an already-built handoff via live SystemsClock (even with pinned batch_start_ms).
    {:ok, conv} = Conversations.get_group_conversation_record(ctx.group_id, home)

    assert {:ok, :quiet} ==
             Delivery.dispose(
               workspace,
               ctx,
               home,
               profile,
               conv,
               handoff_item,
               handoff_msg,
               batch_start_ms,
               :free
             )

    reloaded = Repo.get!(MemberSourceItem, record.id)
    assert reloaded.attention["outcome"] == "quiet"
    assert reloaded.attention["reason"] =~ "expired"
  end

  test "signal carrying code: true and direct code both settle quietly when crossing 10m before delivery" do
    {_owner, workspace, profile, ctx, home} =
      setup_owner_with_source("gmail", "src_gmail_sig_exp")

    batch_start = SystemsClock.utc_now()
    batch_start_ms = DateTime.to_unix(batch_start, :millisecond)
    otp_ts = DateTime.add(batch_start, -590, :second)

    record =
      insert_pending_item!(profile.id, "src_gmail_sig_exp", "k_sig_code_950", %{
        url: "https://mail.google.com/mail/u/0/#inbox/sig_code_950",
        title: "Security login code",
        excerpt: "Your verification code is 615243.",
        context: %{"text" => "Your verification code is 615243."},
        facts: %{"messageTimestamp" => DateTime.to_iso8601(otp_ts)},
        changed_at: otp_ts
      })

    insert_state!(profile.id, "src_gmail_sig_exp", ["k_sig_code_950"], batch_start)
    matter = ProactiveCheck.view(record)

    signal_answer = %{
      "id" => matter["id"],
      "repeats" => false,
      "code" => true,
      "role" => "act",
      "link" => "account",
      "cost" => "",
      "due" => nil,
      "reversible" => true,
      "decision" => "signal",
      "reason" => "Security code notification",
      "message" => "Your verification code is 615243."
    }

    assert {:ok, {:handoff, signal_item, signal_msg}} =
             ProactiveCheck.decide(signal_answer, matter, batch_start)

    assert signal_item["assessment"]["code"] == false
    assert signal_item["assessment"]["code_expiry_guard"] == true

    # Advance 25s past the 10m expiry window before Delivery.dispose.
    SystemsClock.advance(25_000)
    {:ok, conv} = Conversations.get_group_conversation_record(ctx.group_id, home)

    assert {:ok, :quiet} ==
             Delivery.dispose(
               workspace,
               ctx,
               home,
               profile,
               conv,
               signal_item,
               signal_msg,
               batch_start_ms,
               :free
             )

    reloaded = Repo.get!(MemberSourceItem, record.id)
    assert reloaded.attention["outcome"] == "quiet"
    assert reloaded.attention["reason"] =~ "expired"
  end

  test "normal job failing on provider error enqueues otp_only when a fresh OTP is pending" do
    {_owner, workspace, profile, _ctx, _home} =
      setup_owner_with_source("gmail", "src_gmail_fail_otp")

    tenant = workspace["salix_tenant_id"]
    now = SystemsClock.utc_now()
    otp_ts = DateTime.add(now, -60, :second)

    _claude = insert_subscription!(tenant, "claude", "login")

    set_router_model!(workspace, %{
      "kind" => "catalog",
      "model" => "claude-sonnet-5-5",
      "allow_paid" => false
    })

    insert_pending_item!(profile.id, "src_gmail_fail_otp", "k_fresh_otp_fail", %{
      url: "https://mail.google.com/mail/u/0/#inbox/fresh_otp_fail",
      title: "Your login verification code",
      excerpt: "Use verification code 509182 to sign in.",
      context: %{"text" => "Your login verification code is 509182."},
      facts: %{"messageTimestamp" => DateTime.to_iso8601(otp_ts)},
      changed_at: otp_ts
    })

    insert_state!(profile.id, "src_gmail_fail_otp", ["k_fresh_otp_fail"], now)

    normal_job = insert_proactive_job!(profile.id, "executing", %{meta: %{}})

    result = ProactiveCheck.perform(normal_job)
    assert match?({:snooze, _}, result) or match?({:cancel, _}, result)

    otp_jobs =
      Repo.all(
        from(j in Oban.Job,
          where:
            j.worker == "CommaWeb.ProactiveCheck" and
              j.args == ^%{"profile_id" => profile.id, "otp_only" => true}
        )
      )

    assert length(otp_jobs) == 1
  end

  test "three-model recovery excludes provider_failed_fallback_model across cancelled and resumed scheduled jobs and routes to model C" do
    {_owner, workspace, profile, _ctx, _home} =
      setup_owner_with_source("gmail", "src_gmail_3model")

    tenant = workspace["salix_tenant_id"]
    now = SystemsClock.utc_now()
    now_ms = DateTime.to_unix(now, :millisecond)

    # Primary A (claude-sonnet-5-5) is unavailable; higher-priority fallback B (codex)
    # is restricted to a single model that fails with 403; fallback C (kimi-code) is healthy.
    _claude = insert_subscription!(tenant, "claude", "login")
    codex = insert_subscription!(tenant, "codex", "ok")
    {:ok, model_b} = AccountPool.fallback_subscription_model(tenant, ["claude-sonnet-5-5"])

    other_for_b =
      SalixAgent.Models.list()
      |> Enum.map(& &1["id"])
      |> Enum.reject(&(&1 == model_b))

    {:ok, cur_codex} = Store.get(tenant, codex["id"])

    {:ok, _} =
      Store.update(
        tenant,
        Map.put(cur_codex, "disabled_models", other_for_b),
        cur_codex["version"]
      )

    _kimi = insert_subscription!(tenant, "kimi-code", "ok")

    primary = %{"kind" => "catalog", "model" => "claude-sonnet-5-5", "allow_paid" => false}
    set_router_model!(workspace, primary)

    # Without exclusion, pre-flight picks B first (higher priority / newer release than C).
    assert {:fallback, %{"model" => ^model_b}, "claude-sonnet-5-5"} =
             ProactiveCheck.resolve_screening_model(workspace, primary)

    # Path 1: cancelled job carrying provider_failed_fallback_model = B.
    cancelled_job =
      insert_proactive_job!(profile.id, "cancelled", %{
        cancelled_at: now,
        meta: %{
          "provider_cancel_reason" => "http_403",
          "provider_cancel_model" => "catalog:claude-sonnet-5-5",
          "provider_cancel_at_ms" => now_ms - 10_000,
          "provider_primary_reason" => "subscription_accounts_unavailable",
          "provider_failed_fallback_model" => model_b
        }
      })

    state = ProactiveCheck.provider_cooldown_state(profile.id, now)
    assert state.job_id == cancelled_job.id
    assert ProactiveCheck.provider_recovered?(workspace, state)

    # Actual selection with excluded failed fallback skips B and picks C.
    exclude = [state.meta["provider_failed_fallback_model"]]

    assert {:fallback, %{"model" => model_c, "allow_paid" => false} = choice_c,
            "claude-sonnet-5-5"} =
             ProactiveCheck.resolve_screening_model(workspace, primary, exclude)

    refute model_c == model_b
    refute model_c == "claude-sonnet-5-5"

    # Screening with choice_c settles without ever touching model_b.
    matter = sample_matter("m_3model", "Please review")
    called = :ets.new(:called_3model, [:bag, :public])

    ports_builder = fn active_model ->
      %{
        clock: %{now_ms: now_ms, at: now},
        decide: :skip,
        sources: %{with_evidence: & &1},
        llm: fn _input, _opts ->
          :ets.insert(called, {active_model["model"]})
          assert active_model["model"] == model_c
          {:ok, quiet_answer("m_3model")}
        end,
        screen_concurrency: 1
      }
    end

    assert {:ok, [{_m, {:ok, {:settle, "briefing", _}}}], ^choice_c} =
             ProactiveCheck.screen_batch_with_fallback(
               [matter],
               %{},
               ports_builder,
               choice_c,
               fn -> :none end,
               "subscription_accounts_unavailable"
             )

    assert :ets.tab2list(called) == [{model_c}]
    :ets.delete(called)

    # Path 2: scheduled job resumed early via resume_provider_snoozed_normal preserves
    # provider_failed_fallback_model on job.meta while clearing the 4 cancel fields.
    scheduled_job =
      insert_proactive_job!(profile.id, "scheduled", %{
        scheduled_at: DateTime.add(now, 3_600, :second),
        meta: %{
          "provider_cancel_reason" => "http_403",
          "provider_cancel_model" => "catalog:claude-sonnet-5-5",
          "provider_cancel_at_ms" => now_ms - 5_000,
          "provider_primary_reason" => "subscription_accounts_unavailable",
          "provider_failed_fallback_model" => model_b
        }
      })

    assert {:ok, resumed} = Cooldowns.resume_provider_snoozed_normal(profile.id, now, now)
    assert resumed.id == scheduled_job.id
    assert resumed.state == "available"
    assert is_nil(resumed.meta["provider_cancel_reason"])
    assert is_nil(resumed.meta["provider_primary_reason"])
    assert resumed.meta["provider_failed_fallback_model"] == model_b

    assert {:fallback, %{"model" => ^model_c, "allow_paid" => false}, "claude-sonnet-5-5"} =
             ProactiveCheck.resolve_screening_model(workspace, primary, [
               resumed.meta["provider_failed_fallback_model"]
             ])
  end

  defp sample_matter(id, title) do
    %{
      "id" => id,
      "sourceId" => "src_mail_1",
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

  defp interrupt_answer(id) do
    %{
      "id" => id,
      "repeats" => false,
      "code" => false,
      "role" => "act",
      "link" => "named",
      "cost" => "The request waits for approval",
      "due" => nil,
      "reversible" => true,
      "decision" => "interrupt",
      "reason" => "Lin waits for the owner's approval",
      "message" => "Lin is waiting for your approval."
    }
  end

  defp setup_owner_with_source(toolkit, source_id) do
    {:ok, owner} =
      Accounts.create_user(%{
        "email" => "sub-fallback-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
      })

    workspace = create_ready_workspace!(owner, %{"name" => "Sub Fallback Test"})
    {:ok, profile} = Recommendations.ensure_runtime_profile(workspace["id"], owner["id"])

    {:ok, profile} =
      profile
      |> Ecto.Changeset.change(%{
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

  defp set_router_model!(workspace, choice) do
    tenant = workspace["salix_tenant_id"]
    agent_id = workspace["router_agent_id"]
    {:ok, _} = Control.update(agent_id, %{"model" => choice}, tenant)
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

  defp insert_api_key!(tenant, source) do
    id = Store.id()
    {:ok, cipher} = Store.seal(tenant, id, %{"api_key" => "sk-test-12345678901234567890"})

    {:ok, record} =
      Store.create(
        tenant,
        %{
          "id" => id,
          "credential" => "api_key",
          "source" => source,
          "name" => "Test API Key",
          "disabled" => false,
          "status" => "ok",
          "endpoints" => %{"anthropic" => "https://api.anthropic.com/v1"},
          "credentials" => cipher,
          "disabled_models" => []
        }
      )

    record
  end

  defp insert_proactive_job!(profile_id, state, attrs) do
    now = SystemsClock.utc_now()

    Repo.insert!(%Oban.Job{
      queue: "comma_external",
      worker: "CommaWeb.ProactiveCheck",
      args: %{"profile_id" => profile_id},
      state: state,
      attempt: 1,
      max_attempts: 3,
      inserted_at: now,
      scheduled_at: Map.get(attrs, :scheduled_at, now),
      completed_at: Map.get(attrs, :completed_at),
      cancelled_at: Map.get(attrs, :cancelled_at),
      discarded_at: Map.get(attrs, :discarded_at),
      errors: Map.get(attrs, :errors, []),
      meta: Map.get(attrs, :meta, %{})
    })
  end

  defp insert_pending_item!(profile_id, source_id, key, attrs) do
    Repo.insert!(%MemberSourceItem{
      profile_id: profile_id,
      source_id: source_id,
      toolkit: "gmail",
      item_key: key,
      url: attrs.url,
      app: "Gmail",
      title: attrs.title,
      excerpt: attrs.excerpt,
      relationship: "awaiting_your_reply",
      facts: Map.get(attrs, :facts, %{}),
      context: Map.get(attrs, :context, %{}),
      attention: nil,
      fingerprint: "v3:" <> key,
      baseline: false,
      first_seen_at: attrs.changed_at,
      last_seen_at: attrs.changed_at,
      changed_at: attrs.changed_at
    })
  end

  defp insert_state!(profile_id, source_id, keys, now) do
    Repo.insert!(
      %MemberSourceState{
        profile_id: profile_id,
        source_id: source_id,
        toolkit: "gmail",
        app: "Gmail",
        current_keys: keys,
        collected_at: now,
        baseline_at: now,
        attempted_at: now
      },
      on_conflict: {:replace, [:current_keys, :collected_at, :attempted_at]},
      conflict_target: [:profile_id, :source_id]
    )
  end
end
