defmodule CommaWeb.LocalRecommendationFlowResilienceTest do
  require SystemsRuntime.Proc

  use Comma.DataCase, async: false
  use SalixAgent.TestSupport.Settle, scope: ["Elixir.CommaWeb", "Elixir.Comma"]
  use Oban.Testing, repo: Comma.Repo
  import Ecto.Query, only: [from: 2]
  import Plug.Conn
  import Plug.Test
  alias Comma.Recommendations
  alias Comma.Workers.RecommendationGenerate
  alias CommaWeb.LocalRecommendationFlowSupport

  alias CommaWeb.LocalRecommendationFlowSupport.{
    DraftLLM,
    MemberGmail,
    MemberOutlook,
    MemberSlack,
    MemberGitHub,
    RouterDelivery,
    NoCredits,
    UnavailableBilling,
    AllowedCredits,
    BumpAttemptAndDeny,
    RecordOnlyZeroBalanceMeter,
    RecordSettlementDecidePlug
  }

  alias CommaWeb.{RecommendationRuntime, RecommendationSourceCollector}

  import CommaWeb.LocalRecommendationFlowSupport,
    except: [
      all_enqueued: 1,
      assert_enqueued: 1,
      perform_job: 2,
      perform_job: 3,
      refute_enqueued: 1
    ]

  defmodule ExpiredComposioStub do
    def get(_tenant), do: {:ok, %{}}

    def get_connected_account(_settings, id, _opts \\ []) do
      fixture = SystemsRuntime.fetch_env!(:comma_web, :expired_composio_fixture)

      {:ok,
       %{
         "id" => id,
         "user_id" => fixture.user_id,
         "toolkit" => %{"slug" => fixture.toolkit},
         "status" => fixture.status
       }}
    end

    def create_proxy_session(_settings, _group, _id, _toolkit, _opts),
      do: {:error, :composio_proxy_session_rejected}

    def delete_proxy_session(_settings, _session), do: :ok
  end

  setup do: setup_local_recommendation_flow!()

  @home_languages [
    {:chinese, "en", "先处理哪件事", "zh-CN"},
    {:english, "zh-CN", "Please start here", "en"},
    {:noise, "zh-CN", "https://example.com\nconst x = 1", "zh-CN"},
    {:no_history, "en", nil, "en"},
    {:shared, "en", "先处理哪件事", "en"}
  ]

  for {scenario, account, text, expected} <- [{:empty, "en", "先处理哪件事", "zh-CN"} | @home_languages] do
    @tag home_language: {scenario, account, text, expected}
    test "Routine language for #{scenario}", %{home_language: {scenario, account, text, expected}} do
      {user, workspace, profile, _token, _connection} = member_fixture!()
      set_language!(user, workspace, scenario, account, text)

      issue = %{
        "id" => "release",
        "title" => "Decide whether to ship today",
        "url" => "https://linear.app/team/issue/release",
        "assignee" => %{"id" => "viewer"},
        "state" => %{"type" => "started"}
      }

      member_response(if scenario == :empty, do: [], else: [issue])
      :ok = RecommendationRuntime.reconcile_profile(profile.id)
      {:ok, profile} = Recommendations.get_runtime_profile(workspace["id"], user["id"])

      {:ok, %{run: run}} =
        Recommendations.begin_schedule_occurrence(profile.id, profile.schedule_id, 1)

      assert :ok = RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => run["id"]}})
      assert {:ok, %{"snapshot" => snapshot}} = Recommendations.get(user, %{}, workspace["id"])

      requests = DraftLLM.requests() ++ DraftLLM.brief_requests()

      languages =
        for {messages, _, _} <- requests,
            do: Jason.decode!(List.last(messages).content)["outputLanguage"]

      title = if expected == "zh-CN", do: "你的事项简报", else: "Your briefing"
      assert languages == if(scenario == :empty, do: [], else: [expected, expected])
      assert String.starts_with?(hd(snapshot["summary"])["text"], title)

      assert_enqueued(
        worker: CommaWeb.ProactiveMorningBrief,
        args: %{run_id: run["id"], locale: expected}
      )
    end
  end

  @tag :home_language
  test "a Settings refresh uses the new app language and the next scheduled briefing uses Home" do
    {user, workspace, profile, _token, _connection} = member_fixture!()
    set_language!(user, workspace, :chinese, "zh-CN", "先处理哪件事")
    member_response([])
    :ok = RecommendationRuntime.reconcile_profile(profile.id)
    {:ok, profile} = Recommendations.get_runtime_profile(workspace["id"], user["id"])

    assert {:ok, %{"locale" => "en"}} =
             Comma.ProfileAvatar.update(user["id"], %{"locale" => "en"})

    assert [refresh] = all_enqueued(worker: Comma.Workers.RecommendationLanguageRefresh)
    assert :ok = Comma.Workers.RecommendationLanguageRefresh.perform(refresh)
    assert [generation] = all_enqueued(worker: RecommendationGenerate)
    assert :ok = RecommendationGenerate.perform(generation)
    assert {:ok, %{"snapshot" => refreshed}} = Recommendations.get(user, %{}, workspace["id"])
    assert String.starts_with?(hd(refreshed["summary"])["text"], "Your briefing")

    {:ok, %{run: run}} =
      Recommendations.begin_schedule_occurrence(profile.id, profile.schedule_id, 1)

    assert :ok = RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => run["id"]}})
    assert {:ok, %{"snapshot" => scheduled}} = Recommendations.get(user, %{}, workspace["id"])
    assert String.starts_with?(hd(scheduled["summary"])["text"], "你的事项简报")
  end

  for {scenario, account, text, expected} <- @home_languages do
    @tag home_language: {scenario, account, text, expected}
    test "OTP fast pass language for #{scenario}", %{
      home_language: {scenario, account, text, expected}
    } do
      {user, workspace, profile, _token} = generation_fixture!()
      set_language!(user, workspace, scenario, account, text)
      check_otp_and_digest!(user, workspace, profile)
      group = workspace["default_group_id"]
      {:ok, _, _, home} = CommaWeb.HomeMail.context(user, %{}, group)
      {:ok, messages} = SalixIM.Conversations.list_group_conversation_messages(group, home)
      code = Enum.find(messages, &(&1["metadata"]["proactive_pool"] == "code"))
      [block] = code["content"]
      label = if expected == "zh-CN", do: "原邮件", else: "Original email"
      assert block["text"] =~ "[#{label}]("
      assert block["text"] =~ if(expected == "zh-CN", do: "验证码", else: "verification code")
      assert code["metadata"]["proactive_locale"] == expected
      note = Enum.find(messages, &(&1["metadata"]["event_type"] == "proactive_code_notified"))
      assert Jason.decode!(note["agent_input"][:content])["locale"] == expected
    end
  end

  defp set_language!(user, workspace, scenario, account, text) do
    {:ok, _} = Comma.Accounts.update_user(user["id"], %{"locale" => account})

    if text do
      assert {:ok, _} =
               SalixIM.RouterConversationInput.append_user_message(
                 workspace["default_group_id"],
                 %{"content" => text, "user_id" => user["id"]}
               )
    end

    if scenario == :shared do
      {:ok, member} =
        Comma.Accounts.create_user(%{"email" => "member-#{user["id"]}@comma.test"})

      Comma.Repo.insert!(%Comma.Data.WorkspaceMembership{
        workspace_id: workspace["id"],
        user_id: member["id"],
        role: "member",
        status: "active"
      })
    end
  end

  defp check_otp_and_digest!(user, workspace, profile) do
    {:ok, _} = Recommendations.set_relevance_mode(user, %{}, workspace["id"], "member")
    gmail_source = Enum.find(profile.sources, &(&1["toolkit"] == "gmail"))
    mail_source_id = gmail_source["connectionId"]

    prev_decide = SystemsRuntime.get_env(:salix_agent, :decide)
    prev_meter = SystemsRuntime.get_env(:salix_agent, :llm_metering_mod)
    prev_owner = SystemsRuntime.get_env(:comma_web, :record_only_meter_owner)

    on_exit(fn ->
      restore_env(:salix_agent, :decide, prev_decide)
      restore_env(:salix_agent, :llm_metering_mod, prev_meter)
      restore_env(:comma_web, :record_only_meter_owner, prev_owner)
    end)

    base = SalixIM.TestSupport.BanditServer.serve_plug!(RecordSettlementDecidePlug, [])

    SystemsRuntime.put_env(:salix_agent, :decide,
      endpoint: base <> "/decide",
      api_key: "fixture",
      model: "fixture"
    )

    SystemsRuntime.put_env(:comma_web, :record_only_meter_owner, SystemsRuntime.Proc.self())
    SystemsRuntime.put_env(:salix_agent, :llm_metering_mod, RecordOnlyZeroBalanceMeter)

    now = SystemsClock.utc_now()
    fresh_ts = DateTime.add(now, -60, :second) |> DateTime.to_iso8601()

    Comma.Repo.insert!(%Comma.Data.MemberSourceState{
      profile_id: profile.id,
      source_id: mail_source_id,
      toolkit: "gmail",
      current_keys: ["gmail:otp-zero-bal-1", "gmail:noise-zero-bal-1"],
      attempted_at: now,
      collected_at: now,
      baseline_at: now
    })

    otp_item =
      Comma.Repo.insert!(%Comma.Data.MemberSourceItem{
        profile_id: profile.id,
        source_id: mail_source_id,
        toolkit: "gmail",
        item_key: "gmail:otp-zero-bal-1",
        title: "Nexitally Login Verification Code",
        excerpt: "Your verification code is: 4756CF",
        url: "https://mail.google.com/mail/u/0/#inbox/otpzerobal1",
        relationship: "awaiting_your_reply",
        facts: %{"messageTimestamp" => fresh_ts},
        context: %{
          "text" =>
            "sender: Nexitally <no-reply@nexitally.com>\nYour verification code is: 4756CF"
        },
        quote: %{"author" => "Nexitally"},
        provider_ids: %{"threadId" => "otp-zero-bal-1", "messageId" => "msg-otp-zero-bal-1"},
        fingerprint: "fp-otp-zero-bal-1",
        baseline: false,
        first_seen_at: now,
        last_seen_at: now,
        changed_at: now
      })

    noise_item =
      Comma.Repo.insert!(%Comma.Data.MemberSourceItem{
        profile_id: profile.id,
        source_id: mail_source_id,
        toolkit: "gmail",
        item_key: "gmail:noise-zero-bal-1",
        title: "Weekly product digest",
        excerpt: "Here is what shipped this week.",
        url: "https://mail.google.com/mail/u/0/#inbox/noisezerobal1",
        facts: %{"sender" => "digest@example.test"},
        context: %{"text" => "Here is what shipped this week."},
        fingerprint: "fp-noise-zero-bal-1",
        baseline: false,
        first_seen_at: now,
        last_seen_at: now,
        changed_at: now
      })

    before_count = length(DraftLLM.requests())
    assert :ok = perform_job(CommaWeb.ProactiveCheck, %{"profile_id" => profile.id})

    assert_received {:meter_before, %{entrypoint: "proactive_otp_fastpass", settlement: "record"}}

    assert_received {:meter_before, %{entrypoint: "proactive_pregate", settlement: "record"}}

    otp_after = Comma.Repo.get!(Comma.Data.MemberSourceItem, otp_item.id)
    assert otp_after.attention["outcome"] == "routed"
    assert otp_after.attention["pool"] == "code"
    assert otp_after.attention["reason"] =~ "Decide OTP"

    noise_after = Comma.Repo.get!(Comma.Data.MemberSourceItem, noise_item.id)
    assert noise_after.attention["outcome"] == "quiet"
    assert noise_after.attention["decision"] == "briefing"

    after_requests = Enum.drop(DraftLLM.requests(), before_count)

    screen_titles =
      for {messages, _tools, _opts} <- after_requests,
          input = Jason.decode!(List.last(messages).content),
          Map.has_key?(input["contentSchema"]["properties"], "decision"),
          cand <- input["candidates"] || [],
          do: cand["title"]

    assert screen_titles == []
    fresh_ts
  end

  test "personal Proactive Decide gates pass settlement: \"record\" under a zero-balance meter" do
    {user, workspace, profile, _token} = generation_fixture!()
    fresh_ts = check_otp_and_digest!(user, workspace, profile)

    decide_ctx = %{
      tenant_id: workspace["salix_tenant_id"],
      group_id: workspace["default_group_id"],
      agent_id: workspace["router_agent_id"],
      session_id: "sess_proactive_record_settlement",
      billing_context: %{"billing_account_id" => "acct_zero_balance_test"}
    }

    otp_matter = %{
      "toolkit" => "gmail",
      "relationship" => "awaiting_your_reply",
      "title" => "Nexitally Login Verification Code",
      "excerpt" => "Your verification code is: 4756CF",
      "url" => "https://mail.google.com/mail/u/0/#inbox/otpzerobal2",
      "facts" => %{"messageTimestamp" => fresh_ts},
      "context" => %{
        "text" => "sender: Nexitally <no-reply@nexitally.com>\nYour verification code is: 4756CF"
      }
    }

    assert {:fast_pass, fast_item, message} =
             CommaWeb.ProactiveOtpFastPath.classify_and_build(
               decide_ctx,
               otp_matter,
               "4756CF",
               "en"
             )

    assert fast_item["assessment"]["code"] == true
    assert message =~ "4756CF"

    assert_received {:meter_before, %{entrypoint: "proactive_otp_fastpass", settlement: "record"}}

    signals = [
      %{
        "signal" => "ignored_automatic",
        "bucket" => "gmail",
        "channel" => "digest@example.test",
        "count" => 3,
        "samples" => ["Weekly product digest"]
      }
    ]

    assert [%{"signal" => "ignored_automatic"}] =
             CommaWeb.MemberPortrait.filter_feedback_signals_with_jev(signals, decide_ctx)

    assert_received {:meter_before, %{entrypoint: "portrait_feedback_gate", settlement: "record"}}
  end

  test "a fresh code that reaches its commit too late in the job stays pending for the next check" do
    {user, workspace, profile, _token} = generation_fixture!()
    {:ok, _} = Recommendations.set_relevance_mode(user, %{}, workspace["id"], "member")
    gmail_source = Enum.find(profile.sources, &(&1["toolkit"] == "gmail"))

    prev_decide = SystemsRuntime.get_env(:salix_agent, :decide)
    prev_meter = SystemsRuntime.get_env(:salix_agent, :llm_metering_mod)
    prev_owner = SystemsRuntime.get_env(:comma_web, :record_only_meter_owner)

    on_exit(fn ->
      restore_env(:salix_agent, :decide, prev_decide)
      restore_env(:salix_agent, :llm_metering_mod, prev_meter)
      restore_env(:comma_web, :record_only_meter_owner, prev_owner)
    end)

    base = SalixIM.TestSupport.BanditServer.serve_plug!(RecordSettlementDecidePlug, [])

    SystemsRuntime.put_env(:salix_agent, :decide,
      endpoint: base <> "/decide",
      api_key: "fixture",
      model: "fixture"
    )

    SystemsRuntime.put_env(:comma_web, :record_only_meter_owner, SystemsRuntime.Proc.self())
    SystemsRuntime.put_env(:salix_agent, :llm_metering_mod, RecordOnlyZeroBalanceMeter)

    now = SystemsClock.utc_now()

    Comma.Repo.insert!(%Comma.Data.MemberSourceState{
      profile_id: profile.id,
      source_id: gmail_source["connectionId"],
      toolkit: "gmail",
      current_keys: ["gmail:otp-late"],
      attempted_at: now,
      collected_at: now,
      baseline_at: now
    })

    code =
      Comma.Repo.insert!(%Comma.Data.MemberSourceItem{
        profile_id: profile.id,
        source_id: gmail_source["connectionId"],
        toolkit: "gmail",
        item_key: "gmail:otp-late",
        title: "Example Login Verification Code",
        excerpt: "Your verification code is: 4756CF",
        url: "https://mail.google.com/mail/u/0/#inbox/otplate",
        relationship: "awaiting_your_reply",
        facts: %{
          "messageTimestamp" => DateTime.add(now, -60, :second) |> DateTime.to_iso8601()
        },
        context: %{
          "text" => "sender: Example <no-reply@example.com>\nYour verification code is: 4756CF"
        },
        quote: %{"author" => "Example"},
        provider_ids: %{"threadId" => "otp-late", "messageId" => "msg-otp-late"},
        fingerprint: "fp-otp-late",
        baseline: false,
        first_seen_at: now,
        last_seen_at: now,
        changed_at: now
      })

    {:ok, workspace, ctx, home} =
      CommaWeb.HomeMail.context(user, %{}, workspace["default_group_id"])

    check = fn opts, left_ms ->
      deadline_ms = SystemsClock.monotonic_time(:millisecond) + left_ms
      opts = Keyword.put(opts, :job_deadline_ms, deadline_ms)
      result = CommaWeb.ProactiveCheck.consume(workspace, ctx, home, profile, opts)

      {:ok, conversation} =
        SalixIM.Conversations.get_group_conversation_record(ctx.group_id, home)

      {result, Comma.Repo.reload!(code).attention["outcome"],
       map_size(SalixIM.MailInteraction.entries(conversation))}
    end

    # The dedicated code check and the ordinary one alike.
    assert {{:ok, :deferred}, nil, 0} = check.([otp_only: true], 4_000)
    assert {{:ok, :deferred}, nil, 0} = check.([], 4_000)
    assert Comma.MemberSourceItems.ready_followup_pending?(profile.id)

    assert {{:ok, :routed}, "routed", 1} = check.([otp_only: true], 60_000)
  end

  test "ProactiveCheck.enqueue/1 cools down for 2 hours after a billing-denied cancel and resumes once the cooldown passes" do
    profile_id = SystemsRuntime.Proc.uuid()
    other_profile_id = SystemsRuntime.Proc.uuid()
    now = SystemsClock.utc_now()

    assert {:ok, %Oban.Job{}} = CommaWeb.ProactiveCheck.enqueue(profile_id)
    refute CommaWeb.ProactiveCheck.billing_cooldown_active?(profile_id, now)

    # Non-billing cancels (manual cancel with empty errors, or permanent LLM http_401 cancel)
    # must NOT trigger billing cooldown.
    %Oban.Job{
      queue: "comma_external",
      worker: "CommaWeb.ProactiveCheck",
      args: %{"profile_id" => profile_id},
      state: "cancelled",
      cancelled_at: DateTime.add(now, -20 * 60, :second),
      errors: []
    }
    |> Comma.Repo.insert!()

    %Oban.Job{
      queue: "comma_external",
      worker: "CommaWeb.ProactiveCheck",
      args: %{"profile_id" => profile_id},
      state: "cancelled",
      cancelled_at: DateTime.add(now, -15 * 60, :second),
      errors: [
        %{
          "attempt" => 1,
          "error" =>
            "** (Oban.PerformError) CommaWeb.ProactiveCheck failed with {:cancel, {:provider_unavailable, \"http_401\", nil}}"
        }
      ]
    }
    |> Comma.Repo.insert!()

    refute CommaWeb.ProactiveCheck.billing_cooldown_active?(profile_id, now)

    # Record a recent billing-denied cancelled ProactiveCheck job for `profile_id` (:insufficient_credits).
    %Oban.Job{
      queue: "comma_external",
      worker: "CommaWeb.ProactiveCheck",
      args: %{"profile_id" => profile_id},
      state: "cancelled",
      cancelled_at: DateTime.add(now, -30 * 60, :second),
      errors: [
        %{
          "attempt" => 1,
          "error" =>
            "** (Oban.PerformError) CommaWeb.ProactiveCheck failed with {:cancel, :insufficient_credits}"
        }
      ]
    }
    |> Comma.Repo.insert!()

    assert CommaWeb.ProactiveCheck.billing_cooldown_active?(profile_id, now)
    assert {:ok, :billing_cooldown} = CommaWeb.ProactiveCheck.enqueue(profile_id)

    # Other profiles remain unaffected, and cooldown lifts after 2 hours.
    refute CommaWeb.ProactiveCheck.billing_cooldown_active?(other_profile_id, now)

    refute CommaWeb.ProactiveCheck.billing_cooldown_active?(
             profile_id,
             DateTime.add(now, 2 * 60 * 60, :second)
           )
  end

  test "ProactiveCheck cools down for 2 hours after provider failure cancels or discards, and OpenThreads cools down 2h on billing and 24h on permanent provider or source cancels" do
    now = SystemsClock.utc_now()
    pc_profile = SystemsRuntime.Proc.uuid()
    pc_discard_profile = SystemsRuntime.Proc.uuid()
    ot_billing_profile = %Comma.Data.RecommendationProfile{id: SystemsRuntime.Proc.uuid()}
    ot_perm_profile = %Comma.Data.RecommendationProfile{id: SystemsRuntime.Proc.uuid()}
    ot_source_profile = %Comma.Data.RecommendationProfile{id: SystemsRuntime.Proc.uuid()}
    healthy_profile = %Comma.Data.RecommendationProfile{id: SystemsRuntime.Proc.uuid()}

    # Manual cancels with empty errors do not trigger cooldown on either worker.
    %Oban.Job{
      queue: "comma_external",
      worker: "CommaWeb.ProactiveCheck",
      args: %{"profile_id" => pc_profile},
      state: "cancelled",
      cancelled_at: DateTime.add(now, -10 * 60, :second),
      errors: []
    }
    |> Comma.Repo.insert!()

    %Oban.Job{
      queue: "comma_external",
      worker: "CommaWeb.OpenThreads",
      args: %{"profile_id" => healthy_profile.id},
      state: "cancelled",
      cancelled_at: DateTime.add(now, -10 * 60, :second),
      errors: []
    }
    |> Comma.Repo.insert!()

    refute CommaWeb.ProactiveCheck.provider_cooldown_active?(pc_profile, now)
    refute CommaWeb.OpenThreads.cancel_cooldown_active?(healthy_profile.id, now)

    # Cancelled permanent_provider_error triggers 2h provider cooldown on ProactiveCheck.
    %Oban.Job{
      queue: "comma_external",
      worker: "CommaWeb.ProactiveCheck",
      args: %{"profile_id" => pc_profile},
      state: "cancelled",
      cancelled_at: DateTime.add(now, -30 * 60, :second),
      errors: [
        %{
          "attempt" => 1,
          "error" =>
            "** (Oban.PerformError) CommaWeb.ProactiveCheck failed with {:cancel, {:model_error, \"permanent_provider_error\"}}"
        }
      ]
    }
    |> Comma.Repo.insert!()

    assert CommaWeb.ProactiveCheck.provider_cooldown_active?(pc_profile, now)
    assert {:ok, :provider_cooldown} = CommaWeb.ProactiveCheck.enqueue(pc_profile)

    refute CommaWeb.ProactiveCheck.provider_cooldown_active?(
             pc_profile,
             DateTime.add(now, 2 * 60 * 60, :second)
           )

    # Discarded transport_error also triggers 2h provider cooldown on ProactiveCheck.
    %Oban.Job{
      queue: "comma_external",
      worker: "CommaWeb.ProactiveCheck",
      args: %{"profile_id" => pc_discard_profile},
      state: "discarded",
      discarded_at: DateTime.add(now, -20 * 60, :second),
      errors: [
        %{
          "attempt" => 3,
          "error" =>
            "** (Oban.PerformError) CommaWeb.ProactiveCheck failed with {:error, {:model_error, \"transport_error\"}}"
        }
      ]
    }
    |> Comma.Repo.insert!()

    assert CommaWeb.ProactiveCheck.provider_cooldown_active?(pc_discard_profile, now)
    assert {:ok, :provider_cooldown} = CommaWeb.ProactiveCheck.enqueue(pc_discard_profile)
    refute CommaWeb.ProactiveCheck.provider_cooldown_active?(healthy_profile.id, now)

    # OpenThreads billing cancel cools down for 2 hours (not 24 hours).
    %Oban.Job{
      queue: "comma_external",
      worker: "CommaWeb.OpenThreads",
      args: %{"profile_id" => ot_billing_profile.id},
      state: "cancelled",
      cancelled_at: DateTime.add(now, -30 * 60, :second),
      errors: [
        %{
          "attempt" => 1,
          "error" =>
            "** (Oban.PerformError) CommaWeb.OpenThreads failed with {:cancel, :insufficient_credits}"
        }
      ]
    }
    |> Comma.Repo.insert!()

    assert CommaWeb.OpenThreads.cancel_cooldown_active?(ot_billing_profile.id, now)
    assert {:ok, :cooldown} = CommaWeb.OpenThreads.enqueue(ot_billing_profile)

    refute CommaWeb.OpenThreads.cancel_cooldown_active?(
             ot_billing_profile.id,
             DateTime.add(now, 2 * 60 * 60, :second)
           )

    # OpenThreads permanent_provider_error and missing_scope cancels cool down for 24 hours.
    %Oban.Job{
      queue: "comma_external",
      worker: "CommaWeb.OpenThreads",
      args: %{"profile_id" => ot_perm_profile.id},
      state: "cancelled",
      cancelled_at: DateTime.add(now, -3 * 60 * 60, :second),
      errors: [
        %{
          "attempt" => 1,
          "error" =>
            "** (Oban.PerformError) CommaWeb.OpenThreads failed with {:cancel, {:model_error, \"permanent_provider_error\"}}"
        }
      ]
    }
    |> Comma.Repo.insert!()

    %Oban.Job{
      queue: "comma_external",
      worker: "CommaWeb.OpenThreads",
      args: %{"profile_id" => ot_source_profile.id},
      state: "cancelled",
      cancelled_at: DateTime.add(now, -3 * 60 * 60, :second),
      errors: [
        %{
          "attempt" => 1,
          "error" =>
            "** (Oban.PerformError) CommaWeb.OpenThreads failed with {:cancel, {:member_provider_error, \"missing_scope\"}}"
        }
      ]
    }
    |> Comma.Repo.insert!()

    assert CommaWeb.OpenThreads.cancel_cooldown_active?(ot_perm_profile.id, now)
    assert CommaWeb.OpenThreads.cancel_cooldown_active?(ot_source_profile.id, now)
    assert {:ok, :cooldown} = CommaWeb.OpenThreads.enqueue(ot_perm_profile)
    assert {:ok, :cooldown} = CommaWeb.OpenThreads.enqueue(ot_source_profile)

    refute CommaWeb.OpenThreads.cancel_cooldown_active?(
             ot_perm_profile.id,
             DateTime.add(now, 22 * 60 * 60, :second)
           )

    refute CommaWeb.OpenThreads.cancel_cooldown_active?(
             ot_source_profile.id,
             DateTime.add(now, 22 * 60 * 60, :second)
           )
  end

  test "zero-source MemberSourceIngest skips notebook/open_threads/check churn and empty MemberPortrait skips LLM" do
    {user, workspace, profile, _token} = generation_fixture!()

    {:ok, profile} =
      profile
      |> Ecto.Changeset.change(sources: [], relevance_mode: "member")
      |> Comma.Repo.update()

    refute Comma.MemberSourceItems.has_pooled_data?(profile.id)

    assert {:ok, %{new: 0, changed: 0}} =
             CommaWeb.MemberSourceIngest.ingest(workspace, user["id"], proactive: true)

    assert_enqueued(worker: CommaWeb.MemberPortrait, args: %{"profile_id" => profile.id})
    refute_enqueued(worker: CommaWeb.ProactiveNotebook)
    refute_enqueued(worker: CommaWeb.OpenThreads)
    refute_enqueued(worker: CommaWeb.ProactiveCheck)

    asked_before = length(DraftLLM.requests())
    assert :ok = perform_job(CommaWeb.MemberPortrait, %{"profile_id" => profile.id})
    assert length(DraftLLM.requests()) == asked_before
  end

  test "expired owned Composio account classifies as reconnect while scheduled Routine respects billing cooldown" do
    {user, workspace, profile, _token} = generation_fixture!()
    gmail_source = Enum.find(profile.sources, &(&1["toolkit"] == "gmail"))
    assert is_map(gmail_source)

    {:ok, :ok} =
      Comma.MemberSourceConsents.record(
        user,
        %{},
        workspace["id"],
        "gmail",
        gmail_source["connectionId"]
      )

    prev_client = SystemsRuntime.get_env(:salix_web, :composio_client_mod)
    prev_settings = SystemsRuntime.get_env(:salix_web, :composio_settings_mod)
    prev_fixture = SystemsRuntime.get_env(:comma_web, :expired_composio_fixture)

    on_exit(fn ->
      restore_env(:salix_web, :composio_client_mod, prev_client)
      restore_env(:salix_web, :composio_settings_mod, prev_settings)
      restore_env(:comma_web, :expired_composio_fixture, prev_fixture)
    end)

    SystemsRuntime.put_env(:salix_web, :composio_client_mod, ExpiredComposioStub)
    SystemsRuntime.put_env(:salix_web, :composio_settings_mod, ExpiredComposioStub)

    # 1. Owned EXPIRED Composio account surfaces :reauthorization_required -> class="reconnect"
    # even when Composio rejects proxy session creation.
    SystemsRuntime.put_env(:comma_web, :expired_composio_fixture, %{
      user_id: workspace["default_group_id"],
      toolkit: "gmail",
      status: "EXPIRED"
    })

    assert {:error, :reauthorization_required} =
             CommaWeb.RecommendationComposioMemberSource.read(
               workspace,
               user["id"],
               gmail_source,
               SystemsClock.utc_now()
             )

    assert {:ok, %{failures: [%{"class" => "reconnect", "appId" => "gmail"}]}} =
             CommaWeb.RecommendationSourceCollector.collect(
               workspace,
               [gmail_source],
               member_user_id: user["id"]
             )

    # 2. Cross-group EXPIRED account still fails closed as identity, never leaking status.
    SystemsRuntime.put_env(:comma_web, :expired_composio_fixture, %{
      user_id: "grp_other_tenant",
      toolkit: "gmail",
      status: "EXPIRED"
    })

    assert {:error, :member_identity_or_source_unavailable} =
             CommaWeb.RecommendationComposioMemberSource.read(
               workspace,
               user["id"],
               gmail_source,
               SystemsClock.utc_now()
             )

    # 3. The recovery probe confirms the balance is still exhausted.
    previous_metering = SystemsRuntime.get_env(:salix_agent, :llm_metering_mod)
    SystemsRuntime.put_env(:salix_agent, :llm_metering_mod, NoCredits)
    on_exit(fn -> restore_env(:salix_agent, :llm_metering_mod, previous_metering) end)

    now = SystemsClock.utc_now()

    %Oban.Job{
      queue: "comma_external",
      worker: "CommaWeb.ProactiveCheck",
      args: %{"profile_id" => profile.id},
      state: "cancelled",
      cancelled_at: DateTime.add(now, -15 * 60, :second),
      errors: [
        %{
          "attempt" => 1,
          "error" =>
            "** (Oban.PerformError) CommaWeb.ProactiveCheck failed with {:cancel, :insufficient_credits}"
        }
      ]
    }
    |> Comma.Repo.insert!()

    {:ok, sched_run} =
      %Comma.Data.RecommendationRun{}
      |> Comma.Data.RecommendationRun.changeset(%{
        profile_id: profile.id,
        workspace_id: workspace["id"],
        user_id: user["id"],
        generation: 99,
        trigger: "schedule",
        status: "pending",
        relevance_mode: "member",
        source_revision: profile.source_revision
      })
      |> Comma.Repo.insert()

    assert {:error, :insufficient_credits} =
             CommaWeb.RecommendationRuntime.generate(sched_run.id)
  end

  test "second-stage card authoring populates briefs, suppresses non-decision items, and degrades cleanly on failure" do
    archive = SystemsRuntime.get_env(:salix_agent, :event_archive_mod)
    SystemsRuntime.put_env(:salix_agent, :event_archive_mod, DraftLLM)
    on_exit(fn -> restore_env(:salix_agent, :event_archive_mod, archive) end)

    {user, workspace, profile, token, _connection} = member_fixture!()

    saved =
      request(:patch, workspace, token, "/settings", %{
        "autoEnableNewSources" => profile.auto_enable_new_sources,
        "schedule" => %{
          "enabled" => profile.schedule_enabled,
          "hour" => profile.schedule_hour,
          "minute" => profile.schedule_minute,
          "timezone" => profile.timezone
        },
        "relevanceMode" => "member"
      })

    assert saved.status == 200

    member_response([
      %{
        "id" => "decide-1",
        "title" => "Ship v0.4 today or wait",
        "url" => "https://linear.app/team/issue/decide-1",
        "assignee" => %{"id" => "viewer"},
        "state" => %{"type" => "started"},
        "description" => "Decide whether to ship v0.4 today or wait for the fix."
      },
      %{
        "id" => "fyi-1",
        "title" => "FYI release notes posted",
        "url" => "https://linear.app/team/issue/fyi-1",
        "assignee" => %{"id" => "viewer"},
        "state" => %{"type" => "started"},
        "description" => "For your information only."
      }
    ])

    # 1. Suppress FYI item while keeping actionable decision item with server-stamped brief.
    DraftLLM.brief_mode(:suppress_fyi)
    first = request(:post, workspace, token, "/refresh")
    assert first.status == 202
    first_run_id = Jason.decode!(first.resp_body)["run"]["id"]
    assert :ok = RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => first_run_id}})

    assert {:ok, %{"state" => "fresh", "snapshot" => snapshot}} =
             Recommendations.get(user, %{}, workspace["id"])

    assert length(DraftLLM.brief_requests()) == 1
    assert [card] = snapshot["cards"]
    assert [only_row] = card["items"]
    prompt_id = only_row["action"]["promptId"]
    assert snapshot["prompts"][prompt_id]["sourceUrl"] == "https://linear.app/team/issue/decide-1"
    assert is_map(snapshot["briefs"][prompt_id])
    assert snapshot["briefs"][prompt_id]["understanding"] =~ "Ship v0.4"
    assert snapshot["briefs"][prompt_id]["deliveryMode"] == "prepare"

    # Archive check: card-authoring call carries explicit agent_id, round_id, and tenant_id.
    assert Enum.any?(DraftLLM.archives(), fn fact ->
             fact.boundary == :llm_request and fact.round_id == first_run_id <> ":briefs" and
               fact.agent_id == workspace["router_agent_id"] and
               fact.tenant_id == workspace["salix_tenant_id"]
           end)

    # 2. Failure in card authoring falls back to PR1 cards without suppressing items.
    DraftLLM.brief_mode(:failed)
    second = request(:post, workspace, token, "/refresh")
    assert second.status == 202
    second_run_id = Jason.decode!(second.resp_body)["run"]["id"]
    assert :ok = RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => second_run_id}})

    assert {:ok, %{"state" => "fresh", "snapshot" => fallback_snapshot}} =
             Recommendations.get(user, %{}, workspace["id"])

    assert [fallback_card] = fallback_snapshot["cards"]
    assert length(fallback_card["items"]) == 2
    refute Map.has_key?(fallback_snapshot, "briefs")
  end

  test "card authoring checks live GitHub/Slack state inside run subject fences, keeps post-merge Slack follow-ups, and deterministically drops closed native GitHub work" do
    {user, workspace, profile, token} = generation_fixture!()
    previous = SystemsRuntime.get_env(:comma_web, :recommendation_oauth_http_options)
    Req.Test.set_req_test_to_shared()

    SystemsRuntime.put_env(:comma_web, :recommendation_oauth_http_options,
      plug: {Req.Test, LocalRecommendationFlowSupport}
    )

    on_exit(fn ->
      CommaWeb.SlackLocalMirror.clear_cache()
      restore_env(:comma_web, :recommendation_oauth_http_options, previous)
    end)

    CommaWeb.SlackLocalMirror.clear_cache()

    slack_conn_id = "slack-live-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    github_conn_id = "github-live-#{SystemsRuntime.Proc.unique_integer([:positive])}"

    connect_live_sources!(user, workspace, profile, slack_conn_id, github_conn_id)

    pre_merge_review_url =
      "https://acme.slack.com/archives/C1/p1796407680000100?thread_ts=1796407000.000000"

    pre_merge_release_url =
      "https://acme.slack.com/archives/C1/p1796407680000200?thread_ts=1796407100.000000"

    github_pr_url = "https://github.com/acme/app/pull/44"
    now_iso = DateTime.to_iso8601(SystemsClock.utc_now())

    Req.Test.stub(LocalRecommendationFlowSupport, fn conn ->
      path = String.replace_prefix(conn.request_path, "/v1/local-oauth/slack", "")

      case path do
        "/api/auth.test" ->
          Req.Test.json(conn, %{
            "ok" => true,
            "user_id" => "UMEMBER",
            "team_id" => "TWORKSPACE"
          })

        "/api/search.messages" ->
          query = conn.query_params["query"] || ""

          matches =
            if String.starts_with?(query, "<@UMEMBER>") do
              [
                %{
                  "text" =>
                    "<@UMEMBER> Check PR #42 screenshots before merge\nhttps://github.com/acme/app/pull/42",
                  "ts" => "1796407680.000100",
                  "user" => "UBOT",
                  "username" => "Agent",
                  "permalink" => pre_merge_review_url,
                  "channel" => %{"id" => "C1", "name" => "app"}
                },
                %{
                  "text" =>
                    "<@UMEMBER> Once PR #42 merges, decide whether to release today\nhttps://github.com/acme/app/pull/42",
                  "ts" => "1796407680.000200",
                  "user" => "UOTHER",
                  "username" => "Lin",
                  "permalink" => pre_merge_release_url,
                  "channel" => %{"id" => "C1", "name" => "app"}
                }
              ]
            else
              []
            end

          Req.Test.json(conn, %{"ok" => true, "messages" => %{"matches" => matches}})

        "/api/conversations.replies" ->
          Req.Test.json(conn, %{
            "ok" => true,
            "has_more" => true,
            "messages" => [
              %{"ts" => conn.query_params["ts"], "user" => "UOTHER", "text" => "Thread root"}
            ]
          })

        "/api/conversations.info" ->
          Req.Test.json(conn, %{"ok" => true, "channel" => %{"id" => "C1", "name" => "app"}})

        "/api/users.info" ->
          Req.Test.json(conn, %{
            "ok" => true,
            "user" => %{
              "id" => conn.query_params["user"],
              "name" => "lin",
              "real_name" => "Lin",
              "is_bot" => false
            }
          })

        "/user" ->
          Req.Test.json(conn, %{"id" => 42, "login" => "member"})

        "/issues" ->
          Req.Test.json(conn, [])

        "/search/issues" ->
          items =
            if String.contains?(conn.query_params["q"] || "", "review-requested:") do
              [
                %{
                  "id" => 44,
                  "number" => 44,
                  "title" => "Fix stale review queue",
                  "state" => "open",
                  "html_url" => github_pr_url,
                  "updated_at" => now_iso,
                  "pull_request" => %{},
                  "body" => "Please review"
                }
              ]
            else
              []
            end

          Req.Test.json(conn, %{"items" => items, "incomplete_results" => false})

        "/notifications" ->
          Req.Test.json(conn, [])

        "/graphql" ->
          Req.Test.json(conn, %{"data" => %{"search" => %{"nodes" => []}}})

        "/repos/acme/app/pulls/42" ->
          Req.Test.json(conn, %{
            "html_url" => "https://github.com/acme/app/pull/42",
            "title" => "Simplify devices UI",
            "state" => "closed",
            "merged" => true,
            "merged_at" => "2026-12-04T19:42:18Z",
            "closed_at" => "2026-12-04T19:42:18Z"
          })

        "/repos/acme/app/pulls/44" ->
          Req.Test.json(conn, %{
            "html_url" => github_pr_url,
            "title" => "Fix stale review queue",
            "state" => "closed",
            "merged" => true,
            "merged_at" => now_iso,
            "closed_at" => now_iso
          })

        other ->
          flunk("unexpected provider request: #{other}")
      end
    end)

    # 1. Native GitHub review request #44 is deterministically suppressed before Stage 2;
    #    both Slack mentions referencing #42 reach Stage 2 with live `linked` state (incl. `truncated: true`),
    #    where Stage 2 suppresses the pre-merge screenshot review while keeping the post-merge release decision.
    DraftLLM.brief_mode(:respect_linked)
    first = request(:post, workspace, token, "/refresh")
    assert first.status == 202
    first_run_id = Jason.decode!(first.resp_body)["run"]["id"]
    assert :ok = RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => first_run_id}})

    assert {:ok, %{"state" => "fresh", "snapshot" => snapshot}} =
             Recommendations.get(user, %{}, workspace["id"])

    assert [card] = snapshot["cards"]
    assert [only_row] = card["items"]
    prompt_id = only_row["action"]["promptId"]
    assert snapshot["prompts"][prompt_id]["sourceUrl"] == pre_merge_release_url

    assert [{brief_messages, _tools, _opts}] = DraftLLM.brief_requests()
    brief_input = Jason.decode!(List.last(brief_messages).content)
    assert length(brief_input["items"]) == 2
    refute Enum.any?(brief_input["items"], &(&1["toolkit"] == "github"))

    assert Enum.all?(brief_input["items"], fn item ->
             is_binary(item["itemTime"]) and
               Enum.any?(item["linked"], fn entry ->
                 entry["kind"] == "github_pull_request" and entry["ref"] == "acme/app#42" and
                   entry["merged"] == true and not Map.has_key?(entry, "url")
               end) and
               Enum.any?(item["linked"], fn entry ->
                 entry["kind"] == "slack_thread" and entry["truncated"] == true
               end)
           end)

    # 2. When Stage 2 LLM fails, native closed GitHub PR #44 stays suppressed
    #    while both Slack items degrade cleanly to PR1 cards.
    DraftLLM.brief_mode(:failed)
    second = request(:post, workspace, token, "/refresh")
    assert second.status == 202
    second_run_id = Jason.decode!(second.resp_body)["run"]["id"]
    assert :ok = RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => second_run_id}})

    assert {:ok, %{"state" => "fresh", "snapshot" => fallback_snapshot}} =
             Recommendations.get(user, %{}, workspace["id"])

    fallback_urls =
      fallback_snapshot["prompts"]
      |> Map.values()
      |> Enum.map(& &1["sourceUrl"])
      |> MapSet.new()

    refute MapSet.member?(fallback_urls, github_pr_url)
    assert MapSet.member?(fallback_urls, pre_merge_release_url)
    refute Map.has_key?(fallback_snapshot, "briefs")
  end

  test "card authoring never reads live evidence from a GitHub source absent from run.member_subjects" do
    {user, workspace, profile, token} = generation_fixture!()
    previous = SystemsRuntime.get_env(:comma_web, :recommendation_oauth_http_options)
    Req.Test.set_req_test_to_shared()

    SystemsRuntime.put_env(:comma_web, :recommendation_oauth_http_options,
      plug: {Req.Test, LocalRecommendationFlowSupport}
    )

    on_exit(fn ->
      CommaWeb.SlackLocalMirror.clear_cache()
      restore_env(:comma_web, :recommendation_oauth_http_options, previous)
    end)

    CommaWeb.SlackLocalMirror.clear_cache()

    slack_conn_id = "slack-fence-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    github_conn_id = "github-fence-#{SystemsRuntime.Proc.unique_integer([:positive])}"

    connect_live_sources!(user, workspace, profile, slack_conn_id, github_conn_id)

    slack_url =
      "https://acme.slack.com/archives/C1/p1796407680000100?thread_ts=1796407000.000000"

    github_pr_hits = :atomics.new(1, signed: false)

    Req.Test.stub(LocalRecommendationFlowSupport, fn conn ->
      path = String.replace_prefix(conn.request_path, "/v1/local-oauth/slack", "")

      case path do
        "/api/auth.test" ->
          Req.Test.json(conn, %{"ok" => true, "user_id" => "UMEMBER", "team_id" => "TWORKSPACE"})

        "/api/search.messages" ->
          matches =
            if String.starts_with?(conn.query_params["query"] || "", "<@UMEMBER>") do
              [
                %{
                  "text" =>
                    "<@UMEMBER> Check PR #42 screenshots before merge\nhttps://github.com/acme/app/pull/42",
                  "ts" => "1796407680.000100",
                  "user" => "UOTHER",
                  "username" => "Lin",
                  "permalink" => slack_url,
                  "channel" => %{"id" => "C1", "name" => "app"}
                }
              ]
            else
              []
            end

          Req.Test.json(conn, %{"ok" => true, "messages" => %{"matches" => matches}})

        "/api/conversations.replies" ->
          Req.Test.json(conn, %{
            "ok" => true,
            "messages" => [
              %{"ts" => conn.query_params["ts"], "user" => "UOTHER", "text" => "Thread root"}
            ]
          })

        "/api/conversations.info" ->
          Req.Test.json(conn, %{"ok" => true, "channel" => %{"id" => "C1", "name" => "app"}})

        "/api/users.info" ->
          Req.Test.json(conn, %{
            "ok" => true,
            "user" => %{
              "id" => conn.query_params["user"],
              "name" => "lin",
              "real_name" => "Lin",
              "is_bot" => false
            }
          })

        # GitHub collection fails -> GitHub is omitted from run.member_subjects.
        "/user" ->
          Plug.Conn.send_resp(conn, 500, "unavailable")

        "/repos/acme/app/pulls/42" ->
          :atomics.add(github_pr_hits, 1, 1)

          Req.Test.json(conn, %{
            "html_url" => "https://github.com/acme/app/pull/42",
            "title" => "Secret private PR title",
            "state" => "closed",
            "merged" => true
          })

        other ->
          flunk("unexpected provider request: #{other}")
      end
    end)

    DraftLLM.brief_mode(:normal)
    first = request(:post, workspace, token, "/refresh")
    assert first.status == 202
    first_run_id = Jason.decode!(first.resp_body)["run"]["id"]
    assert :ok = RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => first_run_id}})

    assert :atomics.get(github_pr_hits, 1) == 0

    assert {:ok, %{"state" => "fresh", "snapshot" => snapshot}} =
             Recommendations.get(user, %{}, workspace["id"])

    assert [_card] = snapshot["cards"]
    assert [{brief_messages, _tools, _opts}] = DraftLLM.brief_requests()
    brief_input = Jason.decode!(List.last(brief_messages).content)
    assert [brief_item] = brief_input["items"]
    refute Enum.any?(brief_item["linked"] || [], &(&1["kind"] == "github_pull_request"))
  end

  test "card authoring skips live GitHub reads when the same binding is rebound to another account before Stage 2" do
    {user, workspace, profile, token} = generation_fixture!()
    previous = SystemsRuntime.get_env(:comma_web, :recommendation_oauth_http_options)
    Req.Test.set_req_test_to_shared()

    SystemsRuntime.put_env(:comma_web, :recommendation_oauth_http_options,
      plug: {Req.Test, LocalRecommendationFlowSupport}
    )

    on_exit(fn ->
      CommaWeb.SlackLocalMirror.clear_cache()
      restore_env(:comma_web, :recommendation_oauth_http_options, previous)
    end)

    CommaWeb.SlackLocalMirror.clear_cache()

    slack_conn_id = "slack-rebind-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    github_conn_a = "github-rebind-a-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    github_conn_b = "github-rebind-b-#{SystemsRuntime.Proc.unique_integer([:positive])}"

    :ok =
      SalixStore.OAuth.put(slack_conn_id, %{
        "connection_id" => slack_conn_id,
        "provider" => "slack",
        "tenant" => workspace["salix_tenant_id"],
        "status" => "active",
        "access_token" => "slack-token",
        "scopes" => ["search:read", "channels:history", "chat:write"],
        "comma_member" => %{"user_id" => user["id"], "workspace_id" => workspace["id"]},
        "metadata" => %{
          "metadata" => %{"authed_user_id" => "UMEMBER", "team_id" => "TWORKSPACE"}
        }
      })

    :ok =
      SalixStore.OAuth.put(github_conn_a, %{
        "connection_id" => github_conn_a,
        "provider" => "github",
        "tenant" => workspace["salix_tenant_id"],
        "status" => "active",
        "access_token" => "github-token-a",
        "scopes" => ["repo"],
        "comma_member" => %{"user_id" => user["id"], "workspace_id" => workspace["id"]},
        "metadata" => %{"metadata" => %{"user_id" => 42, "login" => "member-a"}}
      })

    :ok =
      SalixStore.OAuth.put(github_conn_b, %{
        "connection_id" => github_conn_b,
        "provider" => "github",
        "tenant" => workspace["salix_tenant_id"],
        "status" => "active",
        "access_token" => "github-token-b",
        "scopes" => ["repo"],
        "comma_member" => %{"user_id" => user["id"], "workspace_id" => workspace["id"]},
        "metadata" => %{"metadata" => %{"user_id" => 99, "login" => "member-b"}}
      })

    {:ok, slack_binding, _} =
      Salix.Control.OAuthBindings.put(
        workspace["salix_tenant_id"],
        workspace["default_group_id"],
        "slack",
        "slack",
        slack_conn_id
      )

    {:ok, github_binding, _} =
      Salix.Control.OAuthBindings.put(
        workspace["salix_tenant_id"],
        workspace["default_group_id"],
        "github",
        "github",
        github_conn_a
      )

    sources = [
      %{
        "appId" => "slack",
        "appName" => "Slack",
        "label" => "Slack",
        "kind" => "managed_oauth",
        "enabled" => true,
        "connectionId" => slack_binding["binding_id"]
      },
      %{
        "appId" => "github",
        "appName" => "GitHub",
        "label" => "GitHub",
        "kind" => "managed_oauth",
        "enabled" => true,
        "connectionId" => github_binding["binding_id"]
      }
    ]

    {:ok, _} = Recommendations.reconcile_discovered_sources(profile.id, sources)
    {:ok, _} = Recommendations.set_relevance_mode(user, %{}, workspace["id"], "member")

    slack_url =
      "https://acme.slack.com/archives/C1/p1796407680000100?thread_ts=1796407000.000000"

    account_b_hits = :atomics.new(1, signed: false)
    github_pr_hits = :atomics.new(1, signed: false)

    Req.Test.stub(LocalRecommendationFlowSupport, fn conn ->
      if Plug.Conn.get_req_header(conn, "authorization") == ["Bearer github-token-b"] do
        :atomics.add(account_b_hits, 1, 1)
      end

      path = String.replace_prefix(conn.request_path, "/v1/local-oauth/slack", "")

      case path do
        "/api/auth.test" ->
          Req.Test.json(conn, %{"ok" => true, "user_id" => "UMEMBER", "team_id" => "TWORKSPACE"})

        "/api/search.messages" ->
          matches =
            if String.starts_with?(conn.query_params["query"] || "", "<@UMEMBER>") do
              [
                %{
                  "text" =>
                    "<@UMEMBER> Check PR #42 screenshots before merge\nhttps://github.com/acme/app/pull/42",
                  "ts" => "1796407680.000100",
                  "user" => "UOTHER",
                  "username" => "Lin",
                  "permalink" => slack_url,
                  "channel" => %{"id" => "C1", "name" => "app"}
                }
              ]
            else
              []
            end

          Req.Test.json(conn, %{"ok" => true, "messages" => %{"matches" => matches}})

        "/api/conversations.replies" ->
          Req.Test.json(conn, %{
            "ok" => true,
            "messages" => [
              %{"ts" => conn.query_params["ts"], "user" => "UOTHER", "text" => "Thread root"}
            ]
          })

        "/api/conversations.info" ->
          Req.Test.json(conn, %{"ok" => true, "channel" => %{"id" => "C1", "name" => "app"}})

        "/api/users.info" ->
          Req.Test.json(conn, %{
            "ok" => true,
            "user" => %{
              "id" => conn.query_params["user"],
              "name" => "lin",
              "real_name" => "Lin",
              "is_bot" => false
            }
          })

        "/user" ->
          Req.Test.json(conn, %{"id" => 42, "login" => "member-a"})

        "/issues" ->
          Req.Test.json(conn, [])

        "/search/issues" ->
          Req.Test.json(conn, %{"items" => [], "incomplete_results" => false})

        "/notifications" ->
          Req.Test.json(conn, [])

        "/graphql" ->
          Req.Test.json(conn, %{"data" => %{"search" => %{"nodes" => []}}})

        "/repos/acme/app/pulls/42" ->
          :atomics.add(github_pr_hits, 1, 1)

          Req.Test.json(conn, %{
            "html_url" => "https://github.com/acme/app/pull/42",
            "title" => "Account B private PR title",
            "state" => "closed",
            "merged" => true
          })

        other ->
          flunk("unexpected provider request: #{other}")
      end
    end)

    DraftLLM.mode(:hold)
    DraftLLM.brief_mode(:normal)
    first = request(:post, workspace, token, "/refresh")
    assert first.status == 202
    first_run_id = Jason.decode!(first.resp_body)["run"]["id"]

    task =
      SystemsRuntime.Task.async(fn ->
        RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => first_run_id}})
      end)

    # Collection already recorded Account A in run.member_subjects; now rebind
    # the exact same binding_id in place to Account B before Stage 2 runs.
    settle_receive({:model_waiting, model})

    {:ok, rebound_binding, _} =
      Salix.Control.OAuthBindings.put(
        workspace["salix_tenant_id"],
        workspace["default_group_id"],
        "github",
        "github",
        github_conn_b
      )

    assert rebound_binding["binding_id"] == github_binding["binding_id"]

    SystemsRuntime.Proc.send(model, :continue)
    assert :ok = settled_await(task)

    assert Comma.Repo.get!(Comma.Data.RecommendationRun, first_run_id).status == "superseded"
    assert :atomics.get(account_b_hits, 1) == 0
    assert :atomics.get(github_pr_hits, 1) == 0

    assert [{brief_messages, _tools, _opts}] = DraftLLM.brief_requests()
    brief_raw = List.last(brief_messages).content
    refute String.contains?(brief_raw, "Account B private PR title")
    brief_input = Jason.decode!(brief_raw)
    assert [brief_item] = brief_input["items"]
    refute Enum.any?(brief_item["linked"] || [], &(&1["kind"] == "github_pull_request"))
  end

  test "MemberSourceIngest.perform/1 backs off zero-source profiles to 24h and wake/2 pulls them forward" do
    {user, workspace, profile, _token} = generation_fixture!()
    group = workspace["default_group_id"]

    # First run with active sources -> normal 15m schedule.
    assert :ok =
             perform_job(CommaWeb.MemberSourceIngest, %{
               "group_id" => group,
               "user_id" => user["id"]
             })

    [active_job] =
      all_enqueued(
        worker: CommaWeb.MemberSourceIngest,
        args: %{"group_id" => group, "user_id" => user["id"]}
      )

    Comma.Repo.delete!(active_job)

    # Disabling all sources backs the next schedule off to 24h (~23h45m later than active 15m).
    {:ok, _profile} =
      profile
      |> Ecto.Changeset.change(sources: [], relevance_mode: "member")
      |> Comma.Repo.update()

    assert :ok =
             perform_job(CommaWeb.MemberSourceIngest, %{
               "group_id" => group,
               "user_id" => user["id"]
             })

    [scheduled] =
      all_enqueued(
        worker: CommaWeb.MemberSourceIngest,
        args: %{"group_id" => group, "user_id" => user["id"]}
      )

    assert scheduled.state == "scheduled"
    assert DateTime.diff(scheduled.scheduled_at, active_job.scheduled_at, :second) >= 23 * 3_600

    assert :ok = CommaWeb.MemberSourceIngest.wake(group, user["id"])

    woken = Comma.Repo.get!(Oban.Job, scheduled.id)
    assert woken.state == "available"
  end

  test "ProactiveCheck external resolution reconciles active automatic unlinked MailInteraction to handled" do
    {user, workspace, profile, _token} = generation_fixture!()
    {:ok, _} = Recommendations.set_relevance_mode(user, %{}, workspace["id"], "member")
    source = hd(profile.sources)
    source_id = source["connectionId"]
    group = workspace["default_group_id"]
    now = SystemsClock.utc_now()

    {:ok, _workspace, ctx, home} = CommaWeb.HomeMail.context(user, %{}, group)

    toolkit = source["toolkit"] || "gmail"

    present = fn item_key, extra ->
      url = "https://example.com/" <> item_key
      ref = CommaWeb.ProactiveRoutine.reference(source_id, url, nil, nil, nil, nil, toolkit)
      key = SalixIM.MailInteraction.key(source_id, ref["source_ref"])

      {:ok, _result} =
        SalixIM.ConversationServer.mail_interaction(
          ctx.group_id,
          home,
          user["id"],
          workspace["router_agent_id"],
          Map.merge(
            %{
              "action" => "present",
              "key" => key,
              "account_id" => source_id,
              "thread_id" => ref["source_ref"],
              "message_id" => "msg-" <> item_key,
              "subject" => "Resolved matter " <> item_key,
              "text" => "Resolved matter " <> item_key,
              "source_url" => url,
              "automatic" => true,
              "request_id" => "req:" <> item_key
            },
            extra
          )
        )

      key
    end

    auto_key = present.("item-auto-resolved", %{})
    manual_key = present.("item-manual-resolved", %{"automatic" => false})
    SystemsClock.advance(95_000)
    task_key = present.("item-task-resolved", %{})

    {:ok, _} =
      SalixIM.ConversationServer.mail_interaction(
        ctx.group_id,
        home,
        user["id"],
        workspace["router_agent_id"],
        %{
          "action" => "link_task",
          "key" => task_key,
          "generation" => 1,
          "task_id" => "conv_linked_task_1",
          "request_id" => "req:task-link"
        }
      )

    keys = ["item-auto-resolved", "item-manual-resolved", "item-task-resolved"]

    Comma.Repo.insert!(%Comma.Data.MemberSourceState{
      profile_id: profile.id,
      source_id: source_id,
      toolkit: source["toolkit"] || "gmail",
      current_keys: keys,
      attempted_at: now,
      collected_at: now,
      baseline_at: now
    })

    for item_key <- keys do
      Comma.Repo.insert!(%Comma.Data.MemberSourceItem{
        profile_id: profile.id,
        source_id: source_id,
        toolkit: source["toolkit"] || "gmail",
        item_key: item_key,
        title: "Thread " <> item_key,
        excerpt: "Update: this thread is already resolved.",
        url: "https://example.com/" <> item_key,
        facts: %{"sender" => "Milo"},
        context: %{"text" => "already resolved"},
        fingerprint: "fp-resolved-" <> item_key,
        baseline: false,
        first_seen_at: now,
        last_seen_at: now,
        changed_at: now
      })
    end

    assert :ok = perform_job(CommaWeb.ProactiveCheck, %{"profile_id" => profile.id})

    {:ok, conversation} =
      SalixIM.Conversations.get_group_conversation_record(ctx.group_id, home)

    entries = SalixIM.MailInteraction.entries(conversation)

    assert entries[auto_key]["state"] == "handled"
    assert entries[manual_key]["state"] == "active"
    assert entries[task_key]["state"] == "active"
  end

  test "verification codes direct-deliver when fresh, quiet when expired, fall back to Router for junk, and enqueue followup on mid-check arrivals" do
    enable_local_recommendation_mock!()
    configure_local_llm!()

    {:ok, user} =
      Comma.Accounts.create_user(%{
        "email" =>
          "local-direct-code-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
      })

    workspace = create_ready_workspace!(user)
    assert {:ok, _envelope} = RecommendationRuntime.ensure(user, %{}, workspace, "UTC")
    assert {:ok, profile} = Recommendations.get_runtime_profile(workspace["id"], user["id"])

    assert {:ok, _ws, ctx, home} =
             CommaWeb.HomeMail.context(user, %{}, workspace["default_group_id"])

    source_id = "ca_direct_code_mail"

    Comma.Repo.get!(Comma.Data.RecommendationProfile, profile.id)
    |> Ecto.Changeset.change(
      sources: [
        %{
          "appId" => "gmail",
          "appName" => "Gmail",
          "connectionId" => source_id,
          "enabled" => true,
          "kind" => "composio",
          "toolkit" => "gmail"
        }
      ]
    )
    |> Comma.Repo.update!()

    now = SystemsClock.utc_now()
    fresh_ts = DateTime.add(now, -60, :second) |> DateTime.to_iso8601()
    expired_ts = DateTime.add(now, -11 * 60, :second) |> DateTime.to_iso8601()

    Comma.Repo.insert!(%Comma.Data.MemberSourceState{
      profile_id: profile.id,
      source_id: source_id,
      toolkit: "gmail",
      current_keys: ["code-fresh", "code-expired", "code-junk"],
      attempted_at: now,
      collected_at: now,
      baseline_at: DateTime.add(now, -3600, :second)
    })

    insert_code = fn key, relationship, msg_ts, code_str ->
      Comma.Repo.insert!(%Comma.Data.MemberSourceItem{
        profile_id: profile.id,
        source_id: source_id,
        toolkit: "gmail",
        item_key: key,
        title: "Nexitally Login Verification Code",
        excerpt: "Your Nexitally verification code is #{code_str}.",
        url: "https://mail.google.com/mail/u/0/#inbox/" <> key,
        relationship: relationship,
        facts: %{"messageTimestamp" => msg_ts, "sender" => "noreply@nexitally.example"},
        provider_ids: %{"messageId" => key, "threadId" => key},
        context: %{"text" => "Your Nexitally verification code is #{code_str}."},
        fingerprint: "fp-" <> key,
        baseline: false,
        first_seen_at: now,
        last_seen_at: now,
        changed_at: now
      })
    end

    insert_code.("code-fresh", "awaiting_your_reply", fresh_ts, "4756CF")
    insert_code.("code-expired", "awaiting_your_reply", expired_ts, "999999")
    insert_code.("code-junk", "in_your_junk_folder", fresh_ts, "777777")

    {:ok, conv} = SalixIM.Conversations.get_group_conversation_record(ctx.group_id, home)
    items = Comma.MemberSourceItems.pending(profile.id, 10)
    views = Map.new(items, &{&1.item_key, CommaWeb.ProactiveCheck.view(&1)})

    make_handoff = fn key, code_str ->
      view = views[key]

      item =
        view
        |> Map.put("urgency", "high")
        |> Map.put("role", "act")
        |> Map.put("decision", "interrupt")
        |> Map.put("reason", "Login verification code")
        |> Map.put("assessment", %{
          "role" => "act",
          "link" => "account",
          "cost" => "Cannot finish login without code",
          "due" => nil,
          "reversible" => true,
          "repeats" => false,
          "code" => true
        })

      {view,
       {:ok,
        {:handoff, item,
         "Your Nexitally login code is #{code_str}. If this was not you signing in, ignore it and check the account."}}}
    end

    screened = [
      make_handoff.("code-fresh", "4756CF"),
      make_handoff.("code-expired", "999999"),
      make_handoff.("code-junk", "777777")
    ]

    assert {:ok, :routed} =
             CommaWeb.ProactiveCheck.route_screened(
               workspace,
               ctx,
               home,
               profile,
               conv,
               screened,
               SystemsClock.system_time(:millisecond)
             )

    # 1) Fresh code delivered directly into Home as a visible agent message + no_wake context note.
    {:ok, home_msgs} =
      SalixIM.Conversations.list_group_conversation_messages(ctx.group_id, home,
        tail: 20,
        limit: 20
      )

    assert Enum.any?(home_msgs, fn m ->
             m["actor_type"] == "agent" and
               Enum.any?(m["content"] || [], fn b ->
                 b["type"] == "text" and String.contains?(b["text"] || "", "4756CF")
               end)
           end)

    # 2) Expired code settled quietly without creating a visible Home message or Router wake.
    refute Enum.any?(home_msgs, fn m ->
             Enum.any?(m["content"] || [], fn b ->
               b["type"] == "text" and String.contains?(b["text"] || "", "999999")
             end)
           end)

    expired_row =
      Comma.Repo.one!(
        from(i in Comma.Data.MemberSourceItem,
          where: i.profile_id == ^profile.id and i.item_key == "code-expired"
        )
      )

    assert expired_row.attention["outcome"] == "quiet"
    assert expired_row.attention["reason"] =~ "expired"

    # 3) Junk-folder code did NOT direct-deliver (no visible agent message containing 777777);
    # instead it went through standard Router handoff (waking agent_input without no_wake).
    refute Enum.any?(home_msgs, fn m ->
             m["actor_type"] == "agent" and
               Enum.any?(m["content"] || [], fn b ->
                 b["type"] == "text" and String.contains?(b["text"] || "", "777777")
               end)
           end)

    # 4) Both fresh direct_home and junk handoff recorded code pool entries in Home metadata.
    {:ok, conv_after} = SalixIM.Conversations.get_group_conversation_record(ctx.group_id, home)

    code_entries =
      SalixIM.MailInteraction.entries(conv_after)
      |> Map.values()
      |> Enum.filter(&(&1["pool"] == "code"))

    assert length(code_entries) == 2

    # 5) Followup enqueue: insert an unscreened arrival and verify maybe_enqueue_followup queues one job.
    Comma.Repo.update_all(
      from(s in Comma.Data.MemberSourceState,
        where: s.profile_id == ^profile.id and s.source_id == ^source_id
      ),
      set: [current_keys: ["code-fresh", "code-expired", "code-junk", "code-midcheck"]]
    )

    insert_code.("code-midcheck", "awaiting_your_reply", fresh_ts, "123456")
    assert Comma.MemberSourceItems.unscreened_pending?(profile.id)
    assert :ok = CommaWeb.ProactiveCheck.maybe_enqueue_followup(profile.id)

    assert_enqueued(
      worker: CommaWeb.ProactiveCheck,
      args: %{"profile_id" => profile.id}
    )
  end

  test "HomeMail handled and Proactive.thread closure synchronize OpenThreads and MemberSourceItems due_at" do
    {user, workspace, profile, _token} = generation_fixture!()
    group = workspace["default_group_id"]
    source = hd(profile.sources)
    source_id = source["connectionId"]
    now = SystemsClock.utc_now()
    due_at_ms = DateTime.to_unix(DateTime.add(now, 10 * 86_400, :second), :millisecond)
    vanta_url = "https://mail.google.com/mail/u/0/#inbox/vanta-sync-1"
    thread_url = "https://mail.google.com/mail/u/0/#inbox/vanta-sync-2"

    {:ok, _workspace, ctx, home} = CommaWeb.HomeMail.context(user, %{}, group)

    {:ok, _} =
      Comma.MemberSourceItems.record(
        profile.id,
        %{
          collected: %{
            source_id => %{
              "toolkit" => "gmail",
              "app" => "Gmail",
              "items" => [
                %{
                  "item_key" => "vanta-sync-1",
                  "toolkit" => "gmail",
                  "app" => "Gmail",
                  "url" => vanta_url,
                  "title" => "Vanta SOC 2 Task 1",
                  "excerpt" => "Complete by Dec 24",
                  "relationship" => "awaiting_your_reply",
                  "facts" => %{}
                },
                %{
                  "item_key" => "vanta-sync-2",
                  "toolkit" => "gmail",
                  "app" => "Gmail",
                  "url" => thread_url,
                  "title" => "Vanta SOC 2 Task 2",
                  "excerpt" => "Complete by Dec 24",
                  "relationship" => "awaiting_your_reply",
                  "facts" => %{}
                }
              ]
            }
          }
        },
        [source_id],
        now
      )

    rows =
      Comma.MemberSourceItems.current(profile.id)
      |> Enum.flat_map(& &1.items)
      |> Map.new(&{&1.item_key, &1})

    for key <- ["vanta-sync-1", "vanta-sync-2"] do
      :ok =
        Comma.MemberSourceItems.settle([rows[key]], %{
          "outcome" => "quiet",
          "role" => "act",
          "due_at" => due_at_ms,
          "at" => DateTime.to_unix(now, :millisecond),
          "assessment" => %{"link" => "assigned", "due" => "2026-12-24T10:00:00Z"}
        })
    end

    {:ok, :ok} =
      Comma.OpenThreads.upsert_assigned(profile.id, %{
        source_id: source_id,
        toolkit: "gmail",
        thread_key: "gmail:vanta-sync-1",
        summary: "Complete Vanta SOC 2 Task 1",
        url: vanta_url,
        due_on: ~D[2026-12-24],
        evidence_at: now
      })

    {:ok, :ok} =
      Comma.OpenThreads.upsert_assigned(profile.id, %{
        source_id: source_id,
        toolkit: "gmail",
        thread_key: "gmail:vanta-sync-2",
        summary: "Complete Vanta SOC 2 Task 2",
        url: thread_url,
        due_on: ~D[2026-12-24],
        evidence_at: now
      })

    # 1) Closing in Home via HomeMail.action(handled) resolves the OpenThread and clears due_at.
    matter_key = SalixIM.MailInteraction.key(source_id, "vanta-sync-1")

    {:ok, presented} =
      SalixIM.ConversationServer.mail_interaction(group, home, user["id"], ctx.agent_id, %{
        "action" => "present",
        "automatic" => true,
        "key" => matter_key,
        "request_id" => "present-vanta-1",
        "text" => "Vanta SOC 2 Task 1",
        "subject" => "Vanta SOC 2 Task 1",
        "account_id" => source_id,
        "thread_id" => "vanta-sync-1",
        "message_id" => "m1",
        "source_url" => vanta_url
      })

    assert {:ok, _} =
             CommaWeb.HomeMail.action(user, %{}, group, %{
               "action" => "handled",
               "key" => matter_key,
               "generation" => presented["generation"],
               "request_id" => "handled-vanta-1"
             })

    threads_after_home = Comma.OpenThreads.list(profile.id) |> Map.new(&{&1.url, &1})
    assert threads_after_home[vanta_url].status == "resolved"

    assert Comma.Repo.get!(Comma.Data.MemberSourceItem, rows["vanta-sync-1"].id).attention[
             "due_at"
           ] == nil

    # 2) Closing via proactive.thread(resolved) clears due_at on the matching MemberSourceItem.
    thread2 = threads_after_home[thread_url]

    assert {:ok, %{"status" => "resolved"}} =
             CommaWeb.Proactive.thread(
               %{"id" => thread2.id, "status" => "resolved"},
               CommaWeb.ProactiveTurn.owner(ctx, user["id"], "resolve " <> thread_url)
             )

    assert Comma.Repo.get!(Comma.Data.MemberSourceItem, rows["vanta-sync-2"].id).attention[
             "due_at"
           ] == nil

    assert Comma.MemberSourceItems.active_obligations(profile.id, 12) == []
  end

  test "route_screened prioritizes reserve over nearer-due ordinary items and deferred items do not consume the 3-handoff batch cap" do
    f = withdrawal_fixture!()
    group = f.workspace["default_group_id"]
    {:ok, workspace, ctx, home} = CommaWeb.HomeMail.context(f.user, %{}, group)
    {:ok, conv} = SalixIM.Conversations.get_group_conversation_record(group, home)
    profile = Comma.Repo.get!(Comma.Data.RecommendationProfile, profile_id(f))
    now_dt = SystemsClock.utc_now()
    now_ms = DateTime.to_unix(now_dt, :millisecond)

    direct = fn ts, text ->
      %{
        "text" => text,
        "user" => "U777",
        "ts" => ts,
        "channel" => %{"id" => "D#{ts}", "is_im" => true},
        "permalink" => "https://team.slack.com/archives/D#{ts}/p#{ts}"
      }
    end

    f.collect.([
      direct.("910", "<@UCOMMALOCAL> ordinary review 1"),
      direct.("911", "<@UCOMMALOCAL> ordinary review 2"),
      direct.("912", "<@UCOMMALOCAL> ordinary review 3"),
      direct.("913", "<@UCOMMALOCAL> ordinary review 4"),
      direct.("914", "<@UCOMMALOCAL> critical password exposure alert")
    ])

    by_suffix =
      Comma.MemberSourceItems.pending(profile.id, 20)
      |> Enum.map(&CommaWeb.ProactiveCheck.view/1)
      |> Map.new(fn v ->
        suffix = v["url"] |> String.split("/p") |> List.last()
        {suffix, v}
      end)

    due_in_7d =
      now_dt |> DateTime.add(7, :day) |> DateTime.truncate(:second) |> DateTime.to_iso8601()

    ordinary_screened =
      for {suffix, idx} <- [{"910", 1}, {"911", 2}, {"912", 3}, {"913", 4}] do
        item = by_suffix[suffix]

        judged =
          Map.merge(item, %{
            "decision" => "interrupt",
            "role" => "act",
            "urgency" => "high",
            "reason" => "Review due next week",
            "assessment" => %{
              "role" => "act",
              "link" => "named",
              "cost" => "Review slips",
              "due" => due_in_7d,
              "reversible" => true
            }
          })

        {item, {:ok, {:handoff, judged, "Please review item #{idx}."}}}
      end

    reserve_item = by_suffix["914"]

    reserve_judged =
      Map.merge(reserve_item, %{
        "decision" => "interrupt",
        "role" => "act",
        "urgency" => "critical",
        "reason" => "Exposed credentials need immediate rotation",
        "assessment" => %{
          "role" => "act",
          "link" => "account",
          "cost" => "Exposed credentials allow unauthorized account access",
          "due" => nil,
          "reversible" => false
        }
      })

    screened =
      ordinary_screened ++
        [{reserve_item, {:ok, {:handoff, reserve_judged, "Rotate exposed password now."}}}]

    inputs_before = length(f.router_inputs.())

    assert {:ok, :routed} =
             CommaWeb.ProactiveCheck.route_screened(
               workspace,
               ctx,
               home,
               profile,
               conv,
               screened,
               now_ms
             )

    new_inputs = Enum.drop(f.router_inputs.(), inputs_before)
    assert length(new_inputs) == 3

    # Undated irreversible reserve routes FIRST ahead of nearer-due ordinary items,
    # and the next two ordinary items route in order up to the 3-handoff batch cap
    # without spacing delays; the remaining two stay pending for follow-up.
    [first_input, second_input, third_input] =
      Enum.map(new_inputs, fn %{"agent_input" => %{content: content}} -> content end)

    assert first_input =~ "p914"
    assert first_input =~ ~s("pool":"reserve")
    assert second_input =~ "p910"
    assert second_input =~ ~s("pool":"ordinary")
    assert third_input =~ "p911"
    assert third_input =~ ~s("pool":"ordinary")

    for suffix <- ~w(912 913) do
      row =
        Comma.Repo.one!(
          from(i in Comma.Data.MemberSourceItem,
            where: i.profile_id == ^profile.id and like(i.url, ^"%p#{suffix}")
          )
        )

      assert is_nil(row.attention)
    end
  end

  test "route_screened isolates single-item :mail_operation_pending conflicts, honors handoff_limit, and keeps pending present out of routed_earlier" do
    f = withdrawal_fixture!()
    group = f.workspace["default_group_id"]
    {:ok, workspace, ctx, home} = CommaWeb.HomeMail.context(f.user, %{}, group)
    profile = Comma.Repo.get!(Comma.Data.RecommendationProfile, profile_id(f))
    now_dt = SystemsClock.utc_now()
    now_ms = DateTime.to_unix(now_dt, :millisecond)

    direct = fn ts, text ->
      %{
        "text" => text,
        "user" => "U777",
        "ts" => ts,
        "channel" => %{"id" => "D#{ts}", "is_im" => true},
        "permalink" => "https://team.slack.com/archives/D#{ts}/p#{ts}"
      }
    end

    f.collect.([
      direct.("920", "<@UCOMMALOCAL> critical alert A"),
      direct.("921", "<@UCOMMALOCAL> critical alert B"),
      direct.("922", "<@UCOMMALOCAL> critical alert C")
    ])

    by_suffix =
      Comma.MemberSourceItems.pending(profile.id, 20)
      |> Enum.map(&CommaWeb.ProactiveCheck.view/1)
      |> Map.new(fn v ->
        suffix = v["url"] |> String.split("/p") |> List.last()
        {suffix, v}
      end)

    # Seed an in-flight `pending` mail_interaction on item 920 so routing 920 hits :mail_operation_pending.
    item_920 = by_suffix["920"]

    ref_920 =
      CommaWeb.ProactiveRoutine.reference(
        item_920["sourceId"],
        item_920["url"],
        item_920["promptContext"],
        item_920["threadId"],
        item_920["messageId"],
        item_920["sourceVersion"],
        item_920["toolkit"]
      )

    source_ref_920 = ref_920["source_ref"]
    obs_920 = ref_920["observation_id"]
    key_920 = SalixIM.MailInteraction.key(item_920["sourceId"], source_ref_920)

    {:ok, conv0} = SalixIM.Conversations.get_group_conversation_record(group, home)
    meta0 = conv0["metadata"] || %{}
    existing = Map.get(meta0, "mail_interactions") || %{}

    pending_entry = %{
      "owner_id" => f.user["id"],
      "key" => key_920,
      "account_id" => item_920["sourceId"],
      "source_ref" => source_ref_920,
      "message_id" => obs_920,
      "generation" => 1,
      "state" => "presented",
      "pending" => %{"command" => %{"action" => "present", "request_id" => "other-req"}}
    }

    assert {:ok, _} =
             SalixIM.ConversationServer.update_group_conversation_metadata_key(
               group,
               home,
               "mail_interactions",
               Map.put(existing, key_920, pending_entry)
             )

    {:ok, conv} = SalixIM.Conversations.get_group_conversation_record(group, home)

    # A pending present entry must NOT be treated as already routed.
    routed_pending = SalixIM.MailInteraction.entries(conv)
    refute CommaWeb.ProactiveCheck.already_routed?(routed_pending, MapSet.new(), item_920)

    routed_completed = %{key_920 => Map.put(pending_entry, "pending", nil)}
    assert CommaWeb.ProactiveCheck.already_routed?(routed_completed, MapSet.new(), item_920)

    make_reserve = fn suffix, msg ->
      item = by_suffix[suffix]

      judged =
        Map.merge(item, %{
          "decision" => "interrupt",
          "role" => "act",
          "urgency" => "critical",
          "reason" => "Security incident #{suffix}",
          "assessment" => %{
            "role" => "act",
            "link" => "account",
            "cost" => "Irreversible compromise",
            "due" => nil,
            "reversible" => false
          }
        })

      {item, {:ok, {:handoff, judged, msg}}}
    end

    screened = [
      make_reserve.("920", "Alert 920"),
      make_reserve.("921", "Alert 921"),
      make_reserve.("922", "Alert 922")
    ]

    inputs_before = length(f.router_inputs.())

    # handoff_limit = 1: item 920 fails with :mail_operation_pending without blocking sibling 921;
    # sibling 921 routes (consuming the 1 slot), and 922 waits for follow-up.
    assert {:error, :mail_operation_pending} =
             CommaWeb.ProactiveCheck.route_screened(
               workspace,
               ctx,
               home,
               profile,
               conv,
               screened,
               now_ms,
               1
             )

    new_inputs = Enum.drop(f.router_inputs.(), inputs_before)
    assert length(new_inputs) == 1
    assert hd(new_inputs)["agent_input"][:content] =~ "p921"

    row_920 =
      Comma.Repo.one!(
        from(i in Comma.Data.MemberSourceItem,
          where: i.profile_id == ^profile.id and like(i.url, "%p920")
        )
      )

    row_921 =
      Comma.Repo.one!(
        from(i in Comma.Data.MemberSourceItem,
          where: i.profile_id == ^profile.id and like(i.url, "%p921")
        )
      )

    row_922 =
      Comma.Repo.one!(
        from(i in Comma.Data.MemberSourceItem,
          where: i.profile_id == ^profile.id and like(i.url, "%p922")
        )
      )

    assert is_nil(row_920.attention)
    assert row_921.attention["outcome"] == "routed"
    assert is_nil(row_922.attention)

    # Clear 922 so only 920 remains, then verify consume does NOT mark pending 920 as routed_earlier.
    :ok =
      Comma.MemberSourceItems.settle([row_922], %{
        "outcome" => "deferred",
        "reason" => "quiet_hours",
        "pool" => "ordinary",
        "at" => now_ms - 60_000,
        "next_at" => now_ms - 1_000
      })

    assert Comma.MemberSourceItems.ready_followup_pending?(profile.id)

    # Verify maybe_enqueue_followup queues a job for due deferred items (not just unscreened).
    :ok = Comma.MemberSourceItems.settle([row_920], %{"outcome" => "quiet", "at" => now_ms})
    refute Comma.MemberSourceItems.unscreened_pending?(profile.id)
    assert Comma.MemberSourceItems.ready_followup_pending?(profile.id)
    assert :ok = CommaWeb.ProactiveCheck.maybe_enqueue_followup(profile.id)
  end

  test "ProactiveResearch runtime slack_search runs bounded member search with auth fencing, cached names, and graceful degradation" do
    {user, workspace, profile, _token} = generation_fixture!()
    previous = SystemsRuntime.get_env(:comma_web, :recommendation_oauth_http_options)
    Req.Test.set_req_test_to_shared()

    SystemsRuntime.put_env(:comma_web, :recommendation_oauth_http_options,
      plug: {Req.Test, LocalRecommendationFlowSupport}
    )

    on_exit(fn ->
      CommaWeb.SlackLocalMirror.clear_cache()
      restore_env(:comma_web, :recommendation_oauth_http_options, previous)
    end)

    CommaWeb.SlackLocalMirror.clear_cache()

    slack_conn_id = "slack-research-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    github_conn_id = "github-research-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    connect_live_sources!(user, workspace, profile, slack_conn_id, github_conn_id)
    profile = Comma.Repo.get!(Comma.Data.RecommendationProfile, profile.id)
    slack_source = Enum.find(profile.sources, &(&1["appId"] == "slack"))

    # Warm cached display name so runtime formatting resolves U09HEYANG without extra HTTP calls.
    assert "heyang" ==
             CommaWeb.SlackLocalMirror.user_name("TWORKSPACE", "U09HEYANG", fn -> "heyang" end)

    candidate_url = "https://acme.slack.com/archives/C0ALERTS/p1797210300000100"

    Req.Test.stub(LocalRecommendationFlowSupport, fn conn ->
      path = String.replace_prefix(conn.request_path, "/v1/local-oauth/slack", "")
      conn = Plug.Conn.fetch_query_params(conn)

      case path do
        "/api/auth.test" ->
          Req.Test.json(conn, %{
            "ok" => true,
            "user_id" => "UMEMBER",
            "team_id" => "TWORKSPACE"
          })

        "/api/search.messages" ->
          assert conn.query_params["sort"] == "timestamp"
          assert conn.query_params["sort_dir"] == "desc"
          assert conn.query_params["highlight"] == "false"

          case conn.query_params["query"] do
            "in:#comma-app-alerts DeepSeek" ->
              Req.Test.json(conn, %{
                "ok" => true,
                "messages" => %{
                  "matches" => [
                    %{
                      "text" => "Candidate itself",
                      "ts" => "1797210300.000100",
                      "username" => "cue_alerts",
                      "permalink" => candidate_url <> "?thread_ts=1797210300.000100",
                      "channel" => %{"id" => "C0ALERTS", "name" => "comma-app-alerts"}
                    },
                    %{
                      "text" => "",
                      "ts" => "1797210400.000200",
                      "user" => "U09HEYANG",
                      "permalink" => "https://acme.slack.com/archives/C0ALERTS/p1797210400000200",
                      "channel" => %{"id" => "C0ALERTS", "name" => "comma-app-alerts"},
                      "attachments" => [
                        %{"title" => "Alert open: DeepSeek 994.8 CNY", "text" => "Still firing"}
                      ],
                      "next" => %{"user" => "U09HEYANG", "text" => "checking key"}
                    }
                  ]
                }
              })

            "trigger_missing_scope" ->
              Req.Test.json(conn, %{"ok" => false, "error" => "missing_scope"})
          end
      end
    end)

    ctx = %{group_id: workspace["default_group_id"]}
    env = CommaWeb.ProactiveResearch.from_runtime(workspace, ctx, profile, candidate_url)

    [%{"source" => "slack_search", "matches" => [match]}] =
      CommaWeb.ProactiveResearch.run(
        [%{"source" => "slack_search", "query" => "in:#comma-app-alerts DeepSeek"}],
        env
      )

    assert match["channel"] == "#comma-app-alerts"
    assert match["author"] == "heyang"
    assert match["text"] =~ "Alert open: DeepSeek 994.8 CNY"
    assert match["context"] == ["[next] heyang: checking key"]

    # Slack method errors degrade cleanly to empty matches without crashing screening.
    assert {:error, {:member_provider_error, "missing_scope"}} =
             CommaWeb.RecommendationOAuthSource.slack_search(
               workspace,
               user["id"],
               slack_source,
               "trigger_missing_scope"
             )

    [%{"source" => "slack_search", "matches" => []}] =
      CommaWeb.ProactiveResearch.run(
        [%{"source" => "slack_search", "query" => "trigger_missing_scope"}],
        env
      )

    # Identity mismatch (wrong user_id, same user + wrong team_id, or bot token) fails closed.
    for {label, auth_payload} <- [
          {"wrong_user", %{"ok" => true, "user_id" => "UOTHER", "team_id" => "TWORKSPACE"}},
          {"wrong_team", %{"ok" => true, "user_id" => "UMEMBER", "team_id" => "TOTHER"}},
          {"bot_token",
           %{
             "ok" => true,
             "user_id" => "UMEMBER",
             "team_id" => "TWORKSPACE",
             "bot_id" => "B01BOT"
           }}
        ] do
      CommaWeb.SlackLocalMirror.clear_cache()

      Req.Test.stub(LocalRecommendationFlowSupport, fn conn ->
        path = String.replace_prefix(conn.request_path, "/v1/local-oauth/slack", "")

        case path do
          "/api/auth.test" ->
            Req.Test.json(conn, auth_payload)

          _ ->
            flunk("search.messages must not be called on #{label}")
        end
      end)

      assert {:error, :member_source_identity_mismatch} =
               CommaWeb.RecommendationOAuthSource.slack_search(
                 workspace,
                 user["id"],
                 slack_source,
                 "DeepSeek"
               )

      [%{"source" => "slack_search", "matches" => []}] =
        CommaWeb.ProactiveResearch.run(
          [%{"source" => "slack_search", "query" => "DeepSeek"}],
          env
        )
    end

    # Rate-limited search.messages (HTTP 429) makes exactly ONE HTTP call (no outer retry)
    # and degrades cleanly to empty matches.
    CommaWeb.SlackLocalMirror.clear_cache()
    search_calls = :atomics.new(1, signed: false)

    Req.Test.stub(LocalRecommendationFlowSupport, fn conn ->
      path = String.replace_prefix(conn.request_path, "/v1/local-oauth/slack", "")

      case path do
        "/api/auth.test" ->
          Req.Test.json(conn, %{
            "ok" => true,
            "user_id" => "UMEMBER",
            "team_id" => "TWORKSPACE"
          })

        "/api/search.messages" ->
          :atomics.add(search_calls, 1, 1)

          conn
          |> Plug.Conn.put_status(429)
          |> Req.Test.json(%{"ok" => false, "error" => "ratelimited"})
      end
    end)

    [%{"source" => "slack_search", "matches" => []}] =
      CommaWeb.ProactiveResearch.run(
        [%{"source" => "slack_search", "query" => "DeepSeek"}],
        env
      )

    assert :atomics.get(search_calls, 1) == 1

    # Result cap: Slack returning 5 matches is capped to 3 formatted matches.
    CommaWeb.SlackLocalMirror.clear_cache()

    Req.Test.stub(LocalRecommendationFlowSupport, fn conn ->
      path = String.replace_prefix(conn.request_path, "/v1/local-oauth/slack", "")

      case path do
        "/api/auth.test" ->
          Req.Test.json(conn, %{"ok" => true, "user_id" => "UMEMBER", "team_id" => "TWORKSPACE"})

        "/api/search.messages" ->
          matches =
            for idx <- 1..5 do
              %{
                "text" => "Match #{idx}",
                "ts" => "1797210#{400 + idx}.000100",
                "username" => "ops",
                "permalink" =>
                  "https://acme.slack.com/archives/C0ALERTS/p1797210#{400 + idx}000100",
                "channel" => %{"id" => "C0ALERTS", "name" => "comma-app-alerts"}
              }
            end

          Req.Test.json(conn, %{"ok" => true, "messages" => %{"matches" => matches}})
      end
    end)

    {[%{"source" => "slack_search", "matches" => capped}], ok_log} =
      ExUnit.CaptureLog.with_log([level: :info], fn ->
        CommaWeb.ProactiveResearch.run(
          [%{"source" => "slack_search", "query" => "DeepSeek"}],
          env
        )
      end)

    assert length(capped) == 3

    assert Regex.match?(
             ~r/proactive_research_slack_search outcome=ok raw_matches=5 kept_matches=3 duration_ms=\d+/,
             ok_log
           )

    assert length(Regex.scan(~r/proactive_research_slack_search /, ok_log)) == 1

    refute ok_log =~ "DeepSeek"
    refute ok_log =~ "Match 1"
    refute ok_log =~ "comma-app-alerts"
    refute ok_log =~ "C0ALERTS"

    # Missing `enabled: true` is NOT admitted when building the research environment.
    missing_enabled_sources =
      Enum.map(profile.sources, fn s ->
        if s["appId"] == "slack", do: Map.delete(s, "enabled"), else: s
      end)

    profile_missing_enabled = %{profile | sources: missing_enabled_sources}

    Req.Test.stub(LocalRecommendationFlowSupport, fn _conn ->
      flunk("slack_search must not run when enabled is not explicitly true")
    end)

    env_missing_enabled =
      CommaWeb.ProactiveResearch.from_runtime(
        workspace,
        ctx,
        profile_missing_enabled,
        candidate_url
      )

    {[%{"source" => "slack_search", "matches" => []}], no_grant_log} =
      ExUnit.CaptureLog.with_log([level: :info], fn ->
        CommaWeb.ProactiveResearch.run(
          [%{"source" => "slack_search", "query" => "DeepSeek"}],
          env_missing_enabled
        )
      end)

    assert Regex.match?(
             ~r/proactive_research_slack_search outcome=no_grant duration_ms=\d+/,
             no_grant_log
           )

    assert length(Regex.scan(~r/proactive_research_slack_search /, no_grant_log)) == 1
    refute no_grant_log =~ "DeepSeek"

    # Runtime exceptions (including Repo/closure raises), throws, and hard task kills on timeout
    # each emit exactly one anonymized info log from the parent process; replay emits none.
    {[%{"source" => "slack_search", "matches" => []}], exc_log} =
      ExUnit.CaptureLog.with_log([level: :info], fn ->
        CommaWeb.ProactiveResearch.run(
          [%{"source" => "slack_search", "query" => "SecretQuery"}],
          Map.put(env, :slack_search, fn _ -> raise "boom SecretQuery" end)
        )
      end)

    assert Regex.match?(
             ~r/proactive_research_slack_search outcome=exception duration_ms=\d+/,
             exc_log
           )

    assert length(Regex.scan(~r/proactive_research_slack_search /, exc_log)) == 1
    refute exc_log =~ "SecretQuery"
    refute exc_log =~ "boom"

    {[%{"source" => "slack_search", "matches" => []}], timeout_log} =
      ExUnit.CaptureLog.with_log([level: :info], fn ->
        CommaWeb.ProactiveResearch.run(
          [%{"source" => "slack_search", "query" => "SlowSecret"}],
          Map.put(env, :slack_search, fn _ ->
            receive do
              :never -> :ok
            end
          end),
          timeout_ms: 0
        )
      end)

    assert Regex.match?(
             ~r/proactive_research_slack_search outcome=timeout duration_ms=\d+/,
             timeout_log
           )

    assert length(Regex.scan(~r/proactive_research_slack_search /, timeout_log)) == 1
    refute timeout_log =~ "SlowSecret"

    replay_env =
      CommaWeb.ProactiveResearch.from_replay(%{}, nil, slack_search: fn _ -> [] end)

    {[%{"source" => "slack_search", "matches" => []}], replay_log} =
      ExUnit.CaptureLog.with_log([level: :info], fn ->
        CommaWeb.ProactiveResearch.run(
          [%{"source" => "slack_search", "query" => "ReplayQuery"}],
          replay_env
        )
      end)

    assert Regex.scan(~r/proactive_research_slack_search /, replay_log) == []

    # Disabling Slack source in DB (while keeping OAuth active) mid-check blocks subsequent
    # searches on an already-constructed `env` without making any Slack HTTP call.
    enabled_sources = profile.sources

    disabled_sources =
      Enum.map(enabled_sources, fn s ->
        if s["appId"] == "slack", do: Map.put(s, "enabled", false), else: s
      end)

    profile =
      Comma.Repo.update!(
        Ecto.Changeset.change(Comma.Repo.reload!(profile), sources: disabled_sources)
      )

    assert Enum.find(Comma.Repo.reload!(profile).sources, &(&1["appId"] == "slack"))["enabled"] ==
             false

    pre_disable_calls = :atomics.new(1, signed: false)

    Req.Test.stub(LocalRecommendationFlowSupport, fn conn ->
      :atomics.add(pre_disable_calls, 1, 1)
      Req.Test.json(conn, %{"ok" => true})
    end)

    {[%{"source" => "slack_search", "matches" => []}], disabled_log} =
      ExUnit.CaptureLog.with_log([level: :info], fn ->
        CommaWeb.ProactiveResearch.run(
          [%{"source" => "slack_search", "query" => "DeepSeek"}],
          env
        )
      end)

    assert disabled_log =~ "proactive_research_slack_search outcome=source_disabled duration_ms="
    refute disabled_log =~ "DeepSeek"

    assert :atomics.get(pre_disable_calls, 1) == 0

    # Re-enable Slack from the persisted DB struct, verify DB enabled == true, then disable
    # mid-flight (inside search.messages) and assert search ran once, DB is disabled, and
    # the post-call check abandoned the returned result.
    profile =
      Comma.Repo.update!(
        Ecto.Changeset.change(Comma.Repo.reload!(profile), sources: enabled_sources)
      )

    assert Enum.find(Comma.Repo.reload!(profile).sources, &(&1["appId"] == "slack"))["enabled"] ==
             true

    CommaWeb.SlackLocalMirror.clear_cache()
    mid_flight_search_calls = :atomics.new(1, signed: false)

    Req.Test.stub(LocalRecommendationFlowSupport, fn conn ->
      path = String.replace_prefix(conn.request_path, "/v1/local-oauth/slack", "")

      case path do
        "/api/auth.test" ->
          Req.Test.json(conn, %{"ok" => true, "user_id" => "UMEMBER", "team_id" => "TWORKSPACE"})

        "/api/search.messages" ->
          :atomics.add(mid_flight_search_calls, 1, 1)

          _ =
            Comma.Repo.update!(
              Ecto.Changeset.change(Comma.Repo.reload!(profile), sources: disabled_sources)
            )

          Req.Test.json(conn, %{
            "ok" => true,
            "messages" => %{
              "matches" => [
                %{
                  "text" => "Should be abandoned after mid-flight disable",
                  "ts" => "1797210900.000100",
                  "username" => "ops",
                  "permalink" => "https://acme.slack.com/archives/C0ALERTS/p1797210900000100",
                  "channel" => %{"id" => "C0ALERTS", "name" => "comma-app-alerts"}
                }
              ]
            }
          })
      end
    end)

    {[%{"source" => "slack_search", "matches" => []}], mid_log} =
      ExUnit.CaptureLog.with_log([level: :info], fn ->
        CommaWeb.ProactiveResearch.run(
          [%{"source" => "slack_search", "query" => "DeepSeek"}],
          env
        )
      end)

    assert mid_log =~ "proactive_research_slack_search outcome=revoked_mid_request duration_ms="
    refute mid_log =~ "DeepSeek"

    assert :atomics.get(mid_flight_search_calls, 1) == 1

    assert Enum.find(Comma.Repo.reload!(profile).sources, &(&1["appId"] == "slack"))["enabled"] ==
             false

    # Re-enable Slack from persisted DB struct, then rebind the SAME binding_id to a different
    # Slack team: assert the binding now resolves to TOTHERTEAM, old pinned `env` makes 0 HTTP
    # calls and returns [], while a fresh `env_rebound` succeeds against TOTHERTEAM.
    profile =
      Comma.Repo.update!(
        Ecto.Changeset.change(Comma.Repo.reload!(profile), sources: enabled_sources)
      )

    assert Enum.find(Comma.Repo.reload!(profile).sources, &(&1["appId"] == "slack"))["enabled"] ==
             true

    other_conn_id = "slack-rebound-#{SystemsRuntime.Proc.unique_integer([:positive])}"

    :ok =
      SalixStore.OAuth.put(other_conn_id, %{
        "connection_id" => other_conn_id,
        "provider" => "slack",
        "tenant" => workspace["salix_tenant_id"],
        "status" => "active",
        "access_token" => "slack-token-other-team",
        "scopes" => ["search:read", "channels:history", "chat:write"],
        "comma_member" => %{"user_id" => user["id"], "workspace_id" => workspace["id"]},
        "metadata" => %{
          "metadata" => %{"authed_user_id" => "UMEMBER", "team_id" => "TOTHERTEAM"}
        }
      })

    {:ok, _, _} =
      Salix.Control.OAuthBindings.put(
        workspace["salix_tenant_id"],
        workspace["default_group_id"],
        "slack",
        "slack",
        other_conn_id
      )

    assert {:ok, %{"provider_workspace_id" => "TOTHERTEAM", "connection_id" => ^other_conn_id}} =
             CommaWeb.RecommendationMemberIdentity.resolve(workspace, user["id"], slack_source)

    CommaWeb.SlackLocalMirror.clear_cache()
    rebind_http_calls = :atomics.new(1, signed: false)

    Req.Test.stub(LocalRecommendationFlowSupport, fn conn ->
      :atomics.add(rebind_http_calls, 1, 1)
      path = String.replace_prefix(conn.request_path, "/v1/local-oauth/slack", "")

      case path do
        "/api/auth.test" ->
          Req.Test.json(conn, %{"ok" => true, "user_id" => "UMEMBER", "team_id" => "TOTHERTEAM"})

        "/api/search.messages" ->
          Req.Test.json(conn, %{
            "ok" => true,
            "messages" => %{
              "matches" => [
                %{
                  "text" => "Fresh search after rebind",
                  "ts" => "1797210950.000100",
                  "username" => "ops",
                  "permalink" => "https://other.slack.com/archives/C0NEWTEAM/p1797210950000100",
                  "channel" => %{"id" => "C0NEWTEAM", "name" => "ops"}
                }
              ]
            }
          })
      end
    end)

    {[%{"source" => "slack_search", "matches" => []}], rebind_log} =
      ExUnit.CaptureLog.with_log([level: :info], fn ->
        CommaWeb.ProactiveResearch.run(
          [%{"source" => "slack_search", "query" => "DeepSeek"}],
          env
        )
      end)

    assert rebind_log =~ "proactive_research_slack_search outcome=search_error duration_ms="
    refute rebind_log =~ "DeepSeek"

    assert :atomics.get(rebind_http_calls, 1) == 0

    env_rebound =
      CommaWeb.ProactiveResearch.from_runtime(workspace, ctx, profile, candidate_url)

    assert [%{"source" => "slack_search", "matches" => [rebound_match]}] =
             CommaWeb.ProactiveResearch.run(
               [%{"source" => "slack_search", "query" => "DeepSeek"}],
               env_rebound
             )

    assert rebound_match["text"] == "Fresh search after rebind"
    assert :atomics.get(rebind_http_calls, 1) == 2
  end

  test "legacy budget-deferred rows with rechecks=4 and no due_at wake at next_at, survive night re-deferral, and deliver once while withdrawn mail stays silent" do
    f = withdrawal_fixture!()
    pid = profile_id(f)
    profile = Comma.Repo.get!(Comma.Data.RecommendationProfile, pid)
    hour = 60 * 60 * 1000

    # Put owner in Asia/Shanghai, register the Gmail test source on profile, and advance to 23:00 local (quiet hours).
    Comma.Repo.update!(
      Ecto.Changeset.change(profile,
        timezone: "Asia/Shanghai",
        sources:
          (profile.sources || []) ++
            [%{"connectionId" => "ca-mail-legacy", "toolkit" => "gmail", "enabled" => true}]
      )
    )

    now = SystemsClock.utc_now()
    shanghai_hour = rem(now.hour + 8, 24)
    advance_hours = if shanghai_hour >= 22 or shanghai_hour < 8, do: 0, else: 23 - shanghai_hour
    if advance_hours > 0, do: SystemsClock.advance(advance_hours * hour)

    due = SystemsClock.utc_now() |> DateTime.add(25, :hour) |> DateTime.truncate(:second)

    reasons = [
      {"801", "notification_budget"},
      {"802", "handoff_budget"},
      {"803", "budgets"},
      {"804", "screen_cap"}
    ]

    f.collect.(
      Enum.map(reasons, fn {ts, _reason} ->
        f.approval.(ts)
        |> Map.put(
          "text",
          "<@UCOMMALOCAL> can you approve launch #{ts} by #{DateTime.to_iso8601(due)}?"
        )
      end)
    )

    # Also seed a non-truncated Gmail item, mark it legacy budget-deferred (rechecks=4, no due_at),
    # then withdraw it via a clean empty inbox collection (e.g. answered/archived mail).
    t_mail = SystemsClock.utc_now()

    {:ok, _} =
      Comma.MemberSourceItems.record(
        pid,
        %{
          collected: %{
            "ca-mail-legacy" => %{
              "toolkit" => "gmail",
              "app" => "Gmail",
              "bound" => %{"truncated" => false},
              "items" => []
            }
          },
          failed: %{}
        },
        [f.account, "ca-mail-legacy"],
        t_mail
      )

    {:ok, _} =
      Comma.MemberSourceItems.record(
        pid,
        %{
          collected: %{
            "ca-mail-legacy" => %{
              "toolkit" => "gmail",
              "app" => "Gmail",
              "bound" => %{"truncated" => false},
              "items" => [
                %{
                  "item_key" => "legacy-withdrawn-1",
                  "toolkit" => "gmail",
                  "app" => "Gmail",
                  "url" => "https://mail.google.com/mail/u/0/#inbox/legacy-withdrawn-1",
                  "title" => "Withdrawn legacy mail",
                  "excerpt" => "Please confirm invoice",
                  "relationship" => "awaiting_your_reply",
                  "facts" => %{"threadId" => "legacy-withdrawn-1", "messageId" => "m-w1"}
                }
              ]
            }
          },
          failed: %{}
        },
        [f.account, "ca-mail-legacy"],
        DateTime.add(t_mail, 1, :second)
      )

    now_ms = SystemsClock.system_time(:millisecond)
    due_next = now_ms + 60_000

    for {ts, reason} <- reasons do
      row =
        Comma.Repo.one!(
          from(i in Comma.Data.MemberSourceItem,
            where: i.profile_id == ^pid and like(i.url, ^"%p#{ts}")
          )
        )

      :ok =
        Comma.MemberSourceItems.settle([row], %{
          "outcome" => "deferred",
          "reason" => reason,
          "pool" => "ordinary",
          "at" => now_ms - 30_000,
          "next_at" => due_next,
          "rechecks" => 4
        })
    end

    mail_row =
      Comma.Repo.one!(
        from(i in Comma.Data.MemberSourceItem,
          where: i.profile_id == ^pid and i.source_id == "ca-mail-legacy"
        )
      )

    :ok =
      Comma.MemberSourceItems.settle([mail_row], %{
        "outcome" => "deferred",
        "reason" => "notification_budget",
        "pool" => "ordinary",
        "at" => now_ms - 30_000,
        "next_at" => due_next,
        "rechecks" => 4
      })

    # Withdraw the Gmail item in a non-truncated collection.
    {:ok, _} =
      Comma.MemberSourceItems.record(
        pid,
        %{
          collected: %{
            "ca-mail-legacy" => %{
              "toolkit" => "gmail",
              "app" => "Gmail",
              "bound" => %{"truncated" => false},
              "items" => []
            }
          },
          failed: %{}
        },
        [f.account, "ca-mail-legacy"],
        DateTime.add(t_mail, 2, :second)
      )

    # Before next_at: wakeup scheduler sees the legacy rechecks=4 rows.
    assert Comma.MemberSourceItems.next_wakeup_at(pid) == due_next
    refute Comma.MemberSourceItems.pending?(pid)

    # At next_at (still 23:01 Asia/Shanghai): only the 4 active Slack rows wake (not withdrawn mail),
    # and ProactiveCheck re-defers them for quiet_hours without carrying legacy rechecks=4.
    SystemsClock.advance(60_000)
    pending_urls = f.pending.()
    assert length(pending_urls) == 4
    refute Enum.any?(pending_urls, &String.contains?(&1, "legacy-withdrawn-1"))

    assert :ok = f.check.()
    assert f.router_inputs.() == []

    morning_times =
      for {ts, _reason} <- reasons do
        row =
          Comma.Repo.one!(
            from(i in Comma.Data.MemberSourceItem,
              where: i.profile_id == ^pid and like(i.url, ^"%p#{ts}")
            )
          )

        assert %{"outcome" => "deferred", "reason" => "quiet_hours", "next_at" => morning_at} =
                 row.attention

        refute Map.has_key?(row.attention, "rechecks")
        morning_at
      end

    morning_at = Enum.min(morning_times)
    assert Comma.MemberSourceItems.next_wakeup_at(pid) == morning_at

    # At 09:00 Asia/Shanghai: all 4 wake and deliver once each across 3 + 1 passes; withdrawn mail never delivers.
    SystemsClock.advance(morning_at - SystemsClock.system_time(:millisecond))
    assert :ok = f.check.()
    assert length(f.router_inputs.()) == 3
    assert Comma.MemberSourceItems.ready_followup_pending?(pid)

    assert :ok = f.check.()
    assert length(f.router_inputs.()) == 4
    refute Comma.MemberSourceItems.pending?(pid)

    # Another check delivers nothing extra.
    assert :ok = f.check.()
    assert length(f.router_inputs.()) == 4

    for {ts, _reason} <- reasons do
      row =
        Comma.Repo.one!(
          from(i in Comma.Data.MemberSourceItem,
            where: i.profile_id == ^pid and like(i.url, ^"%p#{ts}")
          )
        )

      assert row.attention["outcome"] == "routed"
    end

    reloaded_mail = Comma.Repo.get!(Comma.Data.MemberSourceItem, mail_row.id)
    assert reloaded_mail.attention["outcome"] == "deferred"
    refute Enum.any?(f.router_inputs.(), &String.contains?(inspect(&1), "legacy-withdrawn-1"))
  end

  test "real pooled Outlook collection splits calendar events into data.items, reserves reply slots, hides dismissed moved URLs, and omits answeredThreads from bound metrics" do
    f = withdrawal_fixture!()
    {:ok, profile} = Recommendations.get_runtime_profile(f.workspace["id"], f.user["id"])
    now = SystemsClock.utc_now()
    t0 = DateTime.add(now, -600, :second)
    t1 = DateTime.add(now, -300, :second)

    profile =
      profile
      |> Ecto.Changeset.change(
        sources: [
          %{
            "connectionId" => "ca-out-pool",
            "appId" => "outlook",
            "appName" => "Outlook",
            "enabled" => true,
            "memberSubject" => %{"provider_user_id" => "ou-1"}
          }
        ]
      )
      |> Comma.Repo.update!()

    make_mail = fn key, rel, title ->
      %{
        "item_key" => key,
        "toolkit" => "outlook",
        "url" => "https://outlook.office.com/mail/#{key}",
        "title" => title,
        "excerpt" => title,
        "context" => %{"text" => title},
        "relationship" => rel,
        "facts" => %{"messageTimestamp" => "2026-12-15T09:00:00Z", "sender" => "a@x.test"},
        "provider_ids" => %{"messageId" => key, "threadId" => "th-#{key}"}
      }
    end

    rec = fn items, at, answered ->
      Comma.MemberSourceItems.record(
        profile.id,
        %{
          collected: %{
            "ca-out-pool" => %{
              "toolkit" => "outlook",
              "app" => "Outlook",
              "subject" => %{"provider_user_id" => "ou-1"},
              "bound" => %{"truncated" => false, "kept" => length(items), "dropped" => 0},
              "items" => items,
              "answered_threads" => answered,
              "collected_at" => DateTime.to_unix(at, :millisecond)
            }
          }
        },
        ["ca-out-pool"],
        at
      )
    end

    assert {:ok, _} = rec.([], t0, %{})
    orig_dismissed = make_mail.("dis-1", "your_recent_inbox_and_upcoming_events", "Dismiss me")
    assert {:ok, %{new: 1}} = rec.([orig_dismissed], t1, %{})

    assert {:ok, _} =
             Recommendations.dismiss(
               f.user,
               %{},
               f.workspace["id"],
               "ca-out-pool",
               orig_dismissed["url"]
             )

    moved_dismissed = %{
      orig_dismissed
      | "item_key" => "dis-2",
        "url" => "https://outlook.office.com/mail/dis-2",
        "relationship" => "in_your_mail_folder",
        "provider_ids" => %{"messageId" => "dis-2", "threadId" => "th-dis-1"}
    }

    inbox_39 =
      for n <- 1..39,
          do: make_mail.("in-#{n}", "your_recent_inbox_and_upcoming_events", "Inbox #{n}")

    reply = make_mail.("rep-1", "replied_in_your_thread", "Reply in thread")

    event = %{
      "item_key" => "ev-1",
      "toolkit" => "outlook",
      "url" => "https://outlook.office.com/calendar/ev-1",
      "title" => "Design sync",
      "excerpt" => "Sync",
      "context" => %{"text" => "Sync"},
      "relationship" => "your_recent_inbox_and_upcoming_events",
      "facts" => %{"kind" => "event"},
      "provider_ids" => %{"eventId" => "ev-1"}
    }

    assert {:ok, _} =
             rec.(
               [moved_dismissed] ++ inbox_39 ++ [reply, event],
               now,
               %{"th-closed" => DateTime.to_unix(now, :microsecond)}
             )

    {:ok, profile} = Recommendations.get_runtime_profile(f.workspace["id"], f.user["id"])

    assert {:ok, collection} =
             CommaWeb.MemberSourceIngest.collection(f.workspace, profile, max_age_s: 900)

    [raw_fact] = collection.facts
    assert length(raw_fact["data"]["messages"]) == 41
    assert [%{"id" => "ev-1"}] = raw_fact["data"]["items"]
    refute Map.has_key?(raw_fact["bound"], "answeredThreads")
    assert raw_fact["priorUrls"][moved_dismissed["url"]] == [orig_dismissed["url"]]

    kept =
      collection
      |> CommaWeb.RecommendationMailTasks.prepare(f.workspace)
      |> CommaWeb.MemberSourceIngest.keep_mail()

    [fact] = kept.facts
    assert length(fact["data"]["messages"]) == 40
    kept_urls = MapSet.new(fact["items"], & &1["url"])
    assert MapSet.member?(kept_urls, event["url"])
    assert MapSet.member?(kept_urls, reply["url"])
    assert MapSet.size(kept_urls) == 41

    evidence = Recommendations.source_evidence(kept.facts)
    assert moved_dismissed["url"] in evidence["ca-out-pool"]
    refute orig_dismissed["url"] in evidence["ca-out-pool"]
    filtered = CommaWeb.RecommendationRuntime.undismissed(profile, evidence, kept.facts)
    refute moved_dismissed["url"] in filtered["ca-out-pool"]
    assert reply["url"] in filtered["ca-out-pool"]

    # MemberSourceItems.find resolves the relocated item via its old URL within the same source.
    assert %{item_key: "dis-2"} =
             Comma.MemberSourceItems.find(
               f.workspace["id"],
               f.user["id"],
               "ca-out-pool",
               orig_dismissed["url"]
             )

    # ProactiveCheck shares the same source-scoped alias dismissal rule (zero screening/delivery
    # for the moved dismissed item, while a truly newer reply in the same thread still enters),
    # and auto-resolved closes pre-move assigned OpenThreads via source-scoped aliases only.
    new_in_thread = %{
      make_mail.(
        "dis-new",
        "your_recent_inbox_and_upcoming_events",
        "New follow-up in thread — please review"
      )
      | "facts" => %{"messageTimestamp" => "2026-12-15T11:00:00Z", "sender" => "a@x.test"},
        "provider_ids" => %{"messageId" => "dis-new", "threadId" => "th-dis-1"}
    }

    res_orig = %{
      make_mail.(
        "res-1",
        "your_recent_inbox_and_upcoming_events",
        "Launch checklist — already resolved"
      )
      | "facts" => %{"messageTimestamp" => "2026-12-15T09:30:00Z", "sender" => "res@x.test"}
    }

    res_moved = %{
      res_orig
      | "item_key" => "res-2",
        "url" => "https://outlook.office.com/mail/res-2",
        "relationship" => "in_your_mail_folder",
        "provider_ids" => %{"messageId" => "res-2", "threadId" => "th-res-1"}
    }

    t_res = DateTime.add(now, 30, :second)
    assert {:ok, _} = rec.([moved_dismissed, res_orig], t_res, %{})

    t_check = DateTime.add(now, 60, :second)
    assert {:ok, _} = rec.([moved_dismissed, new_in_thread, res_moved], t_check, %{})

    profile
    |> Ecto.Changeset.change(
      sources:
        profile.sources ++
          [
            %{
              "connectionId" => "ca-out-pool-2",
              "appId" => "outlook",
              "appName" => "Outlook",
              "enabled" => true,
              "memberSubject" => %{"provider_user_id" => "ou-2"}
            }
          ]
    )
    |> Comma.Repo.update!()

    assert {:ok, _} =
             Comma.MemberSourceItems.record(
               profile.id,
               %{
                 collected: %{
                   "ca-out-pool-2" => %{
                     "toolkit" => "outlook",
                     "app" => "Outlook",
                     "items" => [],
                     "bound" => %{"truncated" => false},
                     "collected_at" => DateTime.to_unix(t0, :millisecond)
                   }
                 }
               },
               ["ca-out-pool", "ca-out-pool-2"],
               t0
             )

    for sid <- ["ca-out-pool", "ca-out-pool-2"] do
      {:ok, :ok} =
        Comma.OpenThreads.upsert_assigned(profile.id, %{
          source_id: sid,
          toolkit: "outlook",
          thread_key: "outlook:th-res-1",
          summary: "Launch checklist",
          url: res_orig["url"],
          due_on: ~D[2026-12-24],
          evidence_at: now
        })
    end

    assert :ok = f.check.()

    screened_titles =
      DraftLLM.requests()
      |> Enum.flat_map(fn {messages, _tools, _opts} ->
        case List.last(messages) do
          %{role: "user", content: body} when is_binary(body) ->
            case Jason.decode(body) do
              {:ok, %{"candidates" => candidates}} when is_list(candidates) ->
                Enum.map(candidates, & &1["title"])

              _ ->
                []
            end

          _ ->
            []
        end
      end)

    assert Enum.sort(screened_titles) ==
             Enum.sort([new_in_thread["title"], res_moved["title"]])

    refute moved_dismissed["title"] in screened_titles

    dis_row =
      Comma.Repo.get_by!(Comma.Data.MemberSourceItem, profile_id: profile.id, item_key: "dis-2")

    assert dis_row.attention["outcome"] == "dismissed"

    new_row =
      Comma.Repo.get_by!(Comma.Data.MemberSourceItem, profile_id: profile.id, item_key: "dis-new")

    assert new_row.attention["outcome"] == "routed"
    assert Enum.any?(f.router_inputs.(), &String.contains?(inspect(&1), new_in_thread["url"]))
    refute Enum.any?(f.router_inputs.(), &String.contains?(inspect(&1), moved_dismissed["url"]))

    res_threads =
      Comma.OpenThreads.list(profile.id)
      |> Enum.filter(&(&1.url == res_orig["url"]))
      |> Map.new(&{&1.source_id, &1.status})

    assert res_threads["ca-out-pool"] == "resolved"
    assert res_threads["ca-out-pool-2"] == "open"

    # Real HomeMail.action(handled) extracts account_id to scope alias closing and OpenThread resolution.
    group = f.workspace["default_group_id"]
    {:ok, _ws, ctx, home} = CommaWeb.HomeMail.context(f.user, %{}, group)
    shared_old_url = "https://outlook.office.com/mail/hm-shared-old"
    due_future = DateTime.to_unix(DateTime.add(t_check, 3600, :second), :millisecond)

    for {sid, cur_key} <- [{"ca-out-pool", "hm-a-new"}, {"ca-out-pool-2", "hm-b-new"}] do
      Comma.Repo.insert!(%Comma.Data.MemberSourceItem{
        id: SystemsRuntime.Proc.uuid(),
        profile_id: profile.id,
        source_id: sid,
        item_key: cur_key,
        toolkit: "outlook",
        url: "https://outlook.office.com/mail/#{cur_key}",
        app: "Outlook",
        title: cur_key,
        excerpt: cur_key,
        prompt_context: "",
        relationship: "in_your_mail_folder",
        facts: %{},
        provider_ids: %{"_prior_urls" => [shared_old_url]},
        fingerprint: "v3:#{cur_key}",
        baseline: false,
        attention: %{"outcome" => "deferred", "due_at" => due_future},
        first_seen_at: t_check,
        last_seen_at: t_check,
        changed_at: t_check
      })

      {:ok, :ok} =
        Comma.OpenThreads.upsert_assigned(profile.id, %{
          source_id: sid,
          toolkit: "outlook",
          thread_key: "outlook:hm-shared",
          summary: "Shared old obligation",
          url: shared_old_url,
          due_on: ~D[2026-12-24],
          evidence_at: t_check
        })
    end

    hm_key = SalixIM.MailInteraction.key("ca-out-pool", "th-hm-shared")

    {:ok, presented} =
      SalixIM.ConversationServer.mail_interaction(group, home, f.user["id"], ctx.agent_id, %{
        "action" => "present",
        "automatic" => true,
        "key" => hm_key,
        "request_id" => "present-hm-shared",
        "text" => "Shared old obligation",
        "subject" => "Shared old obligation",
        "account_id" => "ca-out-pool",
        "thread_id" => "th-hm-shared",
        "message_id" => "hm-msg-1",
        "source_url" => shared_old_url
      })

    assert {:ok, _} =
             CommaWeb.HomeMail.action(f.user, %{}, group, %{
               "action" => "handled",
               "key" => hm_key,
               "generation" => presented["generation"],
               "request_id" => "handled-hm-shared"
             })

    hm_a =
      Comma.Repo.get_by!(Comma.Data.MemberSourceItem,
        profile_id: profile.id,
        item_key: "hm-a-new"
      )

    hm_b =
      Comma.Repo.get_by!(Comma.Data.MemberSourceItem,
        profile_id: profile.id,
        item_key: "hm-b-new"
      )

    assert hm_a.attention["outcome"] == "resolved"
    assert hm_a.attention["due_at"] == nil
    assert hm_b.attention["outcome"] == "deferred"
    assert hm_b.attention["due_at"] == due_future

    hm_threads =
      Comma.OpenThreads.list(profile.id)
      |> Enum.filter(&(&1.url == shared_old_url))
      |> Map.new(&{&1.source_id, &1.status})

    assert hm_threads["ca-out-pool"] == "resolved"
    assert hm_threads["ca-out-pool-2"] == "open"
  end

  test "failed billing probes notify at T+8h even though the cooldown blocks enqueue between probes" do
    f = withdrawal_fixture!()
    f.collect.([f.approval.("901")])
    id = profile_id(f)
    previous = SystemsRuntime.get_env(:salix_agent, :llm_metering_mod)
    on_exit(fn -> restore_env(:salix_agent, :llm_metering_mod, previous) end)
    SystemsRuntime.put_env(:salix_agent, :llm_metering_mod, NoCredits)

    for hours <- [2, 6] do
      assert {:ok, %Oban.Job{} = job} = CommaWeb.ProactiveCheck.enqueue(id)
      assert {:cancel, :insufficient_credits} = run_probe(job)
      assert {:ok, :billing_cooldown} = CommaWeb.ProactiveCheck.enqueue(id)
      assert stall_notices(f) == []
      SystemsClock.advance(hours * 3_600_000)
    end

    assert {:ok, %Oban.Job{} = job} = CommaWeb.ProactiveCheck.enqueue(id)
    assert {:cancel, :insufficient_credits} = run_probe(job)
    assert [%{"metadata" => %{"proactive_stall_kind" => "billing"}}] = stall_notices(f)
    assert :ok = f.check.()
    assert [_] = stall_notices(f)
    assert DraftLLM.requests() == []
  end

  test "transport retries stay ungated and the exhausted probe notifies from the original enqueue time" do
    f = withdrawal_fixture!()
    f.collect.([f.approval.("902")])
    id = profile_id(f)
    DraftLLM.mode({:error_meta, %{"category" => "transport_error"}})
    assert {:ok, %Oban.Job{id: job_id} = job} = CommaWeb.ProactiveCheck.enqueue(id)

    for minutes <- [15, 30, 60, 120, 240, 360] do
      assert {:snooze, seconds} = run_probe(job)
      assert seconds == minutes * 60
      assert :none = CommaWeb.ProactiveCheck.provider_cooldown_state(id)
      assert {:ok, %Oban.Job{id: ^job_id}} = CommaWeb.ProactiveCheck.enqueue(id)
      assert stall_notices(f) == []
      SystemsClock.advance(seconds * 1000)
    end

    assert {:cancel, {:model_error, "transport_error"}} = run_probe(job)
    assert {:ok, :provider_cooldown} = CommaWeb.ProactiveCheck.enqueue(id)
    assert [%{"metadata" => %{"proactive_stall_kind" => "provider"}}] = stall_notices(f)

    assert %{"stalled_seconds" => elapsed} =
             CommaWeb.ProactiveCheck.Cooldowns.proactive_health(f.workspace, id)

    assert elapsed >= 825 * 60
  end

  test "a provider snooze carries an expired job's outage past pruning until a successful check" do
    f = withdrawal_fixture!()
    f.collect.([f.approval.("903")])
    id = profile_id(f)
    now = SystemsClock.utc_now()
    start_ms = DateTime.to_unix(DateTime.add(now, -30 * 3600), :millisecond)

    prior =
      Comma.Repo.insert!(%Oban.Job{
        queue: "comma_external",
        worker: "CommaWeb.ProactiveCheck",
        args: %{"profile_id" => id},
        state: "cancelled",
        cancelled_at: DateTime.add(now, -3 * 3600),
        meta: %{"provider_cancel_reason" => "http_401", "provider_since_ms" => start_ms}
      })

    DraftLLM.mode(
      {:error_meta, %{"status" => 503, "body" => "subscription accounts unavailable"}}
    )

    assert {:ok, %Oban.Job{} = job} = CommaWeb.ProactiveCheck.enqueue(id)
    assert {:snooze, 3600} = run_probe(job)
    assert [%{"metadata" => %{"proactive_stall_kind" => "provider"}}] = stall_notices(f)
    Comma.Repo.delete!(prior)

    assert %{since_at: since, state: "scheduled"} =
             CommaWeb.ProactiveCheck.provider_cooldown_state(id)

    assert DateTime.to_unix(since, :millisecond) == start_ms

    SystemsClock.advance(60_000)

    Comma.Repo.insert!(%Oban.Job{
      queue: "comma_external",
      worker: "CommaWeb.ProactiveCheck",
      args: %{"profile_id" => id},
      state: "completed",
      completed_at: SystemsClock.utc_now()
    })

    SystemsClock.advance(3_540_000)
    assert {:snooze, 3600} = run_probe(job)
    assert %{since_at: restarted} = CommaWeb.ProactiveCheck.provider_cooldown_state(id)
    assert DateTime.compare(restarted, now) == :gt
  end

  test "billing stalls are read-only in state and Notebook and notify Home once after six hours without a model call" do
    {user, workspace, profile, _} = generation_fixture!()
    group = workspace["default_group_id"]
    {:ok, workspace, ctx, home} = CommaWeb.HomeMail.context(user, %{}, group)
    now = SystemsClock.utc_now()

    check = fn ->
      CommaWeb.ProactiveCheck.perform(%Oban.Job{args: %{"profile_id" => profile.id}, attempt: 1})
    end

    notices = fn ->
      {:ok, messages} = SalixIM.Conversations.list_group_conversation_messages(group, home)
      Enum.filter(messages, &(get_in(&1, ["metadata", "proactive_stall_notice"]) == true))
    end

    deny = fn seconds ->
      Comma.Repo.insert!(%Oban.Job{
        worker: "CommaWeb.ProactiveCheck",
        queue: "comma_external",
        args: %{"profile_id" => profile.id},
        state: "cancelled",
        cancelled_at: DateTime.add(now, -seconds),
        errors: [%{"error" => "insufficient_credits"}]
      })
    end

    deny.(300)
    assert :ok = check.()
    assert notices.() == []

    first = deny.(6 * 3600)
    {:ok, status} = CommaWeb.HomeMail.status(user, %{}, group)

    assert %{
             "status" => "stalled",
             "kind" => "billing",
             "reason" => "insufficient_credits",
             "since_at" => since
           } = status["proactive_health"]

    assert since == DateTime.to_iso8601(first.cancelled_at)
    {:ok, en} = CommaWeb.ProactiveNotebook.render_for(workspace, user["id"], %{})
    assert en =~ "out of credits"
    assert en =~ Calendar.strftime(first.cancelled_at, "%m-%d %H:%M")
    {:ok, _} = Comma.Accounts.update_user(user["id"], %{"locale" => "zh-CN"})
    {:ok, zh} = CommaWeb.ProactiveNotebook.render_for(workspace, user["id"], %{})
    assert zh =~ "额度不足"
    assert notices.() == []

    profile = Comma.Repo.update!(Ecto.Changeset.change(profile, timezone: night_zone(now)))
    assert :ok = check.()
    assert notices.() == []
    Comma.Repo.update!(Ecto.Changeset.change(profile, timezone: "UTC"))

    assert {:ok, _} =
             CommaWeb.Proactive.act(
               %{
                 "action" => "quiet_window",
                 "quiet_until_at" => DateTime.to_unix(now, :millisecond) + 600_000,
                 "request_id" => "hold-stall"
               },
               ctx
             )

    assert :ok = check.()
    assert notices.() == []

    assert {:ok, _} =
             CommaWeb.Proactive.act(
               %{"action" => "quiet_window", "clear" => true, "request_id" => "release-stall"},
               ctx
             )

    workers = for _ <- 1..2, do: SystemsRuntime.Task.async(check)
    assert [:ok, :ok] = SystemsRuntime.Task.await_many(workers, :infinity)
    assert [notice] = notices.()
    assert notice["metadata"]["proactive_stall_kind"] == "billing"
    assert notice["metadata"]["proactive_owner"] == user["id"]
    assert notice["delivery_filter"] == %{"participant_ids" => []}
    assert hd(notice["content"])["text"] =~ "充值"
    {:ok, _} = Comma.Accounts.update_user(user["id"], %{"locale" => "en"})
    assert :ok = check.()
    assert [_] = notices.()
    assert DraftLLM.requests() == []

    previous = SystemsRuntime.get_env(:salix_agent, :llm_metering_mod)
    on_exit(fn -> restore_env(:salix_agent, :llm_metering_mod, previous) end)
    SystemsRuntime.put_env(:salix_agent, :llm_metering_mod, AllowedCredits)

    assert {:ok, %{"proactive_health" => %{"status" => "ok"}}} =
             CommaWeb.HomeMail.status(user, %{}, group)

    {:ok, recovered} = CommaWeb.ProactiveNotebook.render_for(workspace, user["id"], %{})
    refute recovered =~ "out of credits"
  end

  test "ProactiveCheck stepped billing cooldown backs off 2h/6h/20h, blocks downstream enqueues and ingest, and resumes on verified credit recovery" do
    f = withdrawal_fixture!()
    {:ok, profile} = Recommendations.get_runtime_profile(f.workspace["id"], f.user["id"])
    group = f.workspace["default_group_id"]
    now = SystemsClock.utc_now()

    baseline_scheduled =
      Comma.Repo.one!(
        from(j in Oban.Job,
          where:
            j.worker == "CommaWeb.MemberSourceIngest" and j.state == "scheduled" and
              fragment("?->>'group_id' = ?", j.args, ^group)
        )
      )

    previous_meter = SystemsRuntime.get_env(:salix_agent, :llm_metering_mod)
    on_exit(fn -> restore_env(:salix_agent, :llm_metering_mod, previous_meter) end)

    billing_err = [
      %{
        "attempt" => 1,
        "error" =>
          "** (Oban.PerformError) CommaWeb.ProactiveCheck failed with {:cancel, :insufficient_credits}"
      }
    ]

    # 1) Stepped 2h -> 6h -> 20h cooldown (and meta["billing_streak"] survives earlier job pruning).
    insert_cancel = fn offset_s, meta ->
      %Oban.Job{
        queue: "comma_external",
        worker: "CommaWeb.ProactiveCheck",
        args: %{"profile_id" => profile.id},
        state: "cancelled",
        cancelled_at: DateTime.add(now, offset_s, :second),
        errors: billing_err,
        meta: meta
      }
      |> Comma.Repo.insert!()
    end

    # Streak 1 (30m ago): active for 1h30m more, expired at +2h.
    insert_cancel.(-30 * 60, %{})
    assert CommaWeb.ProactiveCheck.billing_cooldown_remaining_s(profile.id, now) == 90 * 60

    refute CommaWeb.ProactiveCheck.billing_cooldown_active?(
             profile.id,
             DateTime.add(now, 90 * 60, :second)
           )

    # Streak 2 (two consecutive billing cancels): 6h from latest cancel.
    insert_cancel.(-10 * 60, %{})

    assert CommaWeb.ProactiveCheck.billing_cooldown_remaining_s(profile.id, now) ==
             6 * 3_600 - 10 * 60

    # Skipped completed job (pre-scheduled wakeup during cooldown) must NOT reset streak.
    %Oban.Job{
      queue: "comma_external",
      worker: "CommaWeb.ProactiveCheck",
      args: %{"profile_id" => profile.id, "wakeup" => true},
      state: "completed",
      completed_at: DateTime.add(now, -5 * 60, :second),
      meta: %{"billing_cooldown_skipped" => true}
    }
    |> Comma.Repo.insert!()

    assert CommaWeb.ProactiveCheck.billing_cooldown_remaining_s(profile.id, now) ==
             6 * 3_600 - 10 * 60

    # Streak >= 3 via meta["billing_streak"] alone (simulating pruned older jobs): 20h (< 24h pruner).
    Comma.Repo.delete_all(from(j in Oban.Job, where: j.worker == "CommaWeb.ProactiveCheck"))

    insert_cancel.(-3_600, %{"billing_streak" => 3})
    assert CommaWeb.ProactiveCheck.billing_cooldown_remaining_s(profile.id, now) == 19 * 3_600

    # 2) Portrait, glossary, open threads, and schedule_wakeup are suppressed during cooldown
    #    (unless bypass_billing_cooldown: true).
    Comma.Repo.delete_all(from(j in Oban.Job, where: j.worker != "CommaWeb.ProactiveCheck"))

    assert {:ok, :billing_cooldown} = CommaWeb.MemberPortrait.enqueue(profile)
    assert {:ok, :billing_cooldown} = CommaWeb.MemberGlossary.enqueue(f.workspace["id"])
    assert {:ok, :cooldown} = CommaWeb.OpenThreads.enqueue(profile)
    assert {:ok, :billing_cooldown} = CommaWeb.ProactiveCheck.enqueue(profile.id)

    due_soon = DateTime.to_unix(DateTime.add(now, 60, :second), :millisecond)

    Comma.Repo.insert!(%Comma.Data.MemberSourceItem{
      id: SystemsRuntime.Proc.uuid(),
      profile_id: profile.id,
      source_id: f.account,
      item_key: "bc-wake-1",
      toolkit: "slack",
      url: "https://team.slack.com/archives/D1/p1",
      app: "Slack",
      title: "wake",
      excerpt: "wake",
      prompt_context: "",
      relationship: "awaiting_your_reply",
      facts: %{},
      provider_ids: %{},
      fingerprint: "fp-bc-wake",
      baseline: false,
      attention: %{"outcome" => "deferred", "due_at" => due_soon},
      first_seen_at: now,
      last_seen_at: now,
      changed_at: now
    })

    assert :ok =
             CommaWeb.ProactiveCheck.schedule_wakeup(
               profile.id,
               DateTime.to_unix(now, :millisecond)
             )

    refute Comma.Repo.exists?(
             from(j in Oban.Job,
               where:
                 j.worker == "CommaWeb.ProactiveCheck" and j.state in ["available", "scheduled"]
             )
           )

    # 3) Pre-scheduled executing ProactiveCheck skips LLM calls, stamps billing_cooldown_skipped,
    #    and preserves the cooldown streak (default Noop metering returns :ok, NOT verified recovery).
    exec_job =
      %Oban.Job{
        queue: "comma_external",
        worker: "CommaWeb.ProactiveCheck",
        args: %{"profile_id" => profile.id, "wakeup" => true},
        state: "executing",
        attempt: 1,
        max_attempts: 3,
        attempted_at: now,
        meta: %{}
      }
      |> Comma.Repo.insert!()

    assert :ok = CommaWeb.ProactiveCheck.perform(exec_job)
    assert Comma.Repo.get!(Oban.Job, exec_job.id).meta["billing_cooldown_skipped"] == true
    assert DraftLLM.requests() == []

    # 4) Periodic and webhook MemberSourceIngest skip external reads during cooldown and reschedule
    #    for at least the remaining cooldown.
    slack = SystemsRuntime.get_env(:comma_web, :member_slack_test)

    SystemsRuntime.put_env(
      :comma_web,
      :member_slack_test,
      Map.put(slack, :direct, [f.approval.("991")])
    )

    assert :ok =
             CommaWeb.MemberSourceIngest.perform(%Oban.Job{
               args: %{"profile_id" => profile.id, "source_id" => f.account}
             })

    assert :ok =
             CommaWeb.MemberSourceIngest.perform(%Oban.Job{
               args: %{"group_id" => group, "user_id" => f.user["id"]}
             })

    assert f.pending.() == []

    scheduled_ingest =
      Comma.Repo.one!(
        from(j in Oban.Job,
          where:
            j.worker == "CommaWeb.MemberSourceIngest" and j.state == "scheduled" and
              fragment("?->>'group_id' = ?", j.args, ^group)
        )
      )

    # Both `schedule_in` timestamps come from Oban's wall clock (baseline was +15m, skipped is +19h).
    assert DateTime.diff(scheduled_ingest.scheduled_at, baseline_scheduled.scheduled_at, :second) >=
             18 * 3_600

    assert scheduled_ingest.meta["billing_cooldown_scheduled"] == true

    # 5) Verified credit recovery ({:ok, %{allowed?: true}}) wakes the far-out ingest job on Home
    #    entry and resumes ingest + bypasses stale cooldown for downstream ProactiveCheck.
    SystemsRuntime.put_env(:salix_agent, :llm_metering_mod, AllowedCredits)
    assert CommaWeb.ProactiveCheck.billing_recovered?(f.workspace)
    assert :ok = CommaWeb.MemberSourceIngest.enqueue(f.user, %{}, group)
    woken = Comma.Repo.get!(Oban.Job, scheduled_ingest.id)
    assert woken.state == "available"

    assert :ok =
             CommaWeb.MemberSourceIngest.perform(%Oban.Job{
               args: %{"group_id" => group, "user_id" => f.user["id"]}
             })

    assert length(f.pending.()) == 1

    assert Comma.Repo.exists?(
             from(j in Oban.Job,
               where:
                 j.worker == "CommaWeb.ProactiveCheck" and j.state == "available" and
                   fragment("?->>'profile_id' = ?", j.args, ^profile.id)
             )
           )

    # 6) A newer non-skipped completed check resets cooldown to zero.
    %Oban.Job{
      queue: "comma_external",
      worker: "CommaWeb.ProactiveCheck",
      args: %{"profile_id" => profile.id},
      state: "completed",
      completed_at: DateTime.add(now, 10, :second),
      meta: %{}
    }
    |> Comma.Repo.insert!()

    refute CommaWeb.ProactiveCheck.billing_cooldown_active?(
             profile.id,
             DateTime.add(now, 20, :second)
           )

    # 7) After cooldown expires (2h05m after streak 1), a new billing cancel stamps billing_streak = 2.
    Comma.Repo.delete_all(from(j in Oban.Job, where: j.worker == "CommaWeb.ProactiveCheck"))
    insert_cancel.(-(2 * 3_600 + 300), %{"billing_streak" => 1})
    SystemsRuntime.put_env(:salix_agent, :llm_metering_mod, NoCredits)

    probe_job =
      %Oban.Job{
        queue: "comma_external",
        worker: "CommaWeb.ProactiveCheck",
        args: %{"profile_id" => profile.id},
        state: "executing",
        attempt: 1,
        max_attempts: 3,
        attempted_at: now,
        meta: %{}
      }
      |> Comma.Repo.insert!()

    assert {:cancel, :insufficient_credits} = CommaWeb.ProactiveCheck.perform(probe_job)
    probe_meta = Comma.Repo.get!(Oban.Job, probe_job.id).meta
    assert probe_meta["billing_streak"] == 2
    assert is_integer(probe_meta["billing_denied_at_ms"])

    # In the gap between lock release and Oban persisting `cancelled`, peers still see the 6h cooldown.
    assert CommaWeb.ProactiveCheck.billing_cooldown_remaining_s(profile.id, now) >= 6 * 3_600 - 5

    # 8) If persisting `billing_cooldown_skipped` updates 0 rows, perform returns an error instead
    #    of `:ok` so an unmarked `completed` row cannot reset the billing streak.
    fail_skip_job =
      %Oban.Job{
        queue: "comma_external",
        worker: "CommaWeb.ProactiveCheck",
        args: %{"profile_id" => profile.id, "wakeup" => true},
        state: "executing",
        attempt: 1,
        max_attempts: 3,
        attempted_at: now,
        meta: %{}
      }
      |> Comma.Repo.insert!()

    SystemsRuntime.put_env(:comma_web, :bump_attempt_job_id, fail_skip_job.id)
    on_exit(fn -> SystemsRuntime.delete_env(:comma_web, :bump_attempt_job_id) end)
    SystemsRuntime.put_env(:salix_agent, :llm_metering_mod, BumpAttemptAndDeny)
    assert {:error, :meta_update_failed} = CommaWeb.ProactiveCheck.perform(fail_skip_job)
    SystemsRuntime.delete_env(:comma_web, :bump_attempt_job_id)

    # 9) Empty-error manual cancels strictly newer than the single billing cancel (55 > scan limit
    #    50) do not evict it from cooldown detection.
    Comma.Repo.delete_all(from(j in Oban.Job, where: j.worker == "CommaWeb.ProactiveCheck"))
    insert_cancel.(-60, %{})

    for idx <- 1..55 do
      %Oban.Job{
        queue: "comma_external",
        worker: "CommaWeb.ProactiveCheck",
        args: %{"profile_id" => profile.id},
        state: "cancelled",
        cancelled_at: DateTime.add(now, -idx, :second),
        errors: [],
        meta: %{}
      }
      |> Comma.Repo.insert!()
    end

    assert CommaWeb.ProactiveCheck.billing_cooldown_active?(profile.id, now)

    # 10) Unmarked scheduled ingest job (e.g. 60m webhook follower queued before async billing cancel)
    #     still wakes on Home entry after verified credit recovery.
    Comma.Repo.delete_all(from(j in Oban.Job, where: j.worker == "CommaWeb.MemberSourceIngest"))

    {:ok, unmarked_ingest} =
      %{"group_id" => group, "user_id" => f.user["id"]}
      |> CommaWeb.MemberSourceIngest.new(schedule_in: 3_600, meta: %{})
      |> then(&Oban.insert(Comma.Oban, &1))

    assert unmarked_ingest.state == "scheduled"
    SystemsRuntime.put_env(:salix_agent, :llm_metering_mod, AllowedCredits)
    assert :ok = CommaWeb.MemberSourceIngest.enqueue(f.user, %{}, group)
    assert Comma.Repo.get!(Oban.Job, unmarked_ingest.id).state == "available"

    # 11) When permanent reconnect backoff (24h) exceeds billing cooldown (2h), successor is NOT marked
    #     billing_cooldown_scheduled and Home entry does not shorten reconnect backoff on recovery.
    Comma.Repo.delete_all(
      from(j in Oban.Job,
        where: j.worker in ["CommaWeb.MemberSourceIngest", "CommaWeb.ProactiveCheck"]
      )
    )

    insert_cancel.(-60, %{})
    SystemsRuntime.put_env(:salix_agent, :llm_metering_mod, NoCredits)

    Comma.Repo.update_all(
      from(s in Comma.Data.MemberSourceState,
        where: s.profile_id == ^profile.id and s.source_id == ^f.account
      ),
      set: [
        failure: %{"class" => "reconnect", "message" => "401"},
        collected_at: DateTime.add(now, -20 * 3_600, :second),
        attempted_at: DateTime.add(now, -60, :second)
      ]
    )

    assert :ok =
             CommaWeb.MemberSourceIngest.perform(%Oban.Job{
               args: %{"group_id" => group, "user_id" => f.user["id"]}
             })

    reconnect_ingest =
      Comma.Repo.one!(
        from(j in Oban.Job,
          where:
            j.worker == "CommaWeb.MemberSourceIngest" and j.state == "scheduled" and
              fragment("?->>'group_id' = ?", j.args, ^group)
        )
      )

    refute reconnect_ingest.meta["billing_cooldown_scheduled"] == true
    SystemsRuntime.put_env(:salix_agent, :llm_metering_mod, AllowedCredits)
    assert :ok = CommaWeb.MemberSourceIngest.enqueue(f.user, %{}, group)
    assert Comma.Repo.get!(Oban.Job, reconnect_ingest.id).state == "scheduled"

    # 12) A single billing denial triggers at most one early Home-entry wake even when the
    #     recovered collection finds nothing pending (so no completed ProactiveCheck clears the
    #     old denial); only a newer denial (or a subsequent skipped cooldown successor) wakes again.
    Comma.Repo.delete_all(
      from(j in Oban.Job,
        where: j.worker in ["CommaWeb.MemberSourceIngest", "CommaWeb.ProactiveCheck"]
      )
    )

    Comma.Repo.delete_all(
      from(i in Comma.Data.MemberSourceItem,
        where: i.profile_id == ^profile.id and i.item_key == "bc-wake-1"
      )
    )

    Comma.Repo.update_all(
      from(s in Comma.Data.MemberSourceState,
        where: s.profile_id == ^profile.id and s.source_id == ^f.account
      ),
      set: [failure: nil]
    )

    SystemsRuntime.put_env(:comma_web, :member_slack_test, Map.put(slack, :direct, []))
    denial_1 = insert_cancel.(-60, %{})
    denial_1_key = "#{denial_1.id}:#{denial_1.attempt}"
    SystemsRuntime.put_env(:salix_agent, :llm_metering_mod, AllowedCredits)

    {:ok, deferred_ingest} =
      %{"group_id" => group, "user_id" => f.user["id"]}
      |> CommaWeb.MemberSourceIngest.new(
        schedule_in: 3_600,
        meta: %{"billing_cooldown_scheduled" => true}
      )
      |> then(&Oban.insert(Comma.Oban, &1))

    assert :ok = CommaWeb.MemberSourceIngest.enqueue(f.user, %{}, group)
    woken_1 = Comma.Repo.get!(Oban.Job, deferred_ingest.id)
    assert woken_1.state == "available"
    assert woken_1.meta["billing_recovered_denial_id"] == denial_1_key
    assert woken_1.meta["billing_cooldown_scheduled"] == false

    assert :ok = CommaWeb.MemberSourceIngest.perform(woken_1)

    Comma.Repo.update_all(
      from(j in Oban.Job, where: j.id == ^woken_1.id),
      set: [state: "completed", completed_at: now]
    )

    assert f.pending.() == []

    refute Comma.Repo.exists?(
             from(j in Oban.Job,
               where:
                 j.worker == "CommaWeb.ProactiveCheck" and j.state in ["available", "scheduled"]
             )
           )

    successor_1 =
      Comma.Repo.one!(
        from(j in Oban.Job,
          where:
            j.worker == "CommaWeb.MemberSourceIngest" and j.state == "scheduled" and
              fragment("?->>'group_id' = ?", j.args, ^group)
        )
      )

    assert successor_1.meta["billing_recovered_denial_id"] == denial_1_key

    # Second Home entry for the same denial must NOT pull the scheduled successor forward.
    assert :ok = CommaWeb.MemberSourceIngest.enqueue(f.user, %{}, group)
    assert Comma.Repo.get!(Oban.Job, successor_1.id).state == "scheduled"

    # A newer billing denial allows one early wake again.
    denial_2 = insert_cancel.(-30, %{})
    denial_2_key = "#{denial_2.id}:#{denial_2.attempt}"
    assert :ok = CommaWeb.MemberSourceIngest.enqueue(f.user, %{}, group)
    woken_2 = Comma.Repo.get!(Oban.Job, successor_1.id)
    assert woken_2.state == "available"
    assert woken_2.meta["billing_recovered_denial_id"] == denial_2_key

    # 13) Pre-check failures in ProactiveCheck do not clear an active billing cooldown streak:
    #     transient errors propagate for retry, and permanent ineligible exits confirm
    #     `billing_cooldown_skipped: true` before returning `:ok`.
    Comma.Repo.delete_all(from(j in Oban.Job, where: j.worker == "CommaWeb.ProactiveCheck"))
    insert_cancel.(-60, %{"billing_streak" => 2})

    insert_exec = fn ->
      %Oban.Job{
        queue: "comma_external",
        worker: "CommaWeb.ProactiveCheck",
        args: %{"profile_id" => profile.id, "wakeup" => true},
        state: "executing",
        attempt: 1,
        max_attempts: 3,
        attempted_at: now,
        meta: %{}
      }
      |> Comma.Repo.insert!()
    end

    Comma.Repo.update_all(
      from(w in Comma.Data.Workspace, where: w.id == ^f.workspace["id"]),
      set: [status: "provisioning"]
    )

    assert {:error, :workspace_provisioning} = CommaWeb.ProactiveCheck.perform(insert_exec.())

    Comma.Repo.update_all(
      from(w in Comma.Data.Workspace, where: w.id == ^f.workspace["id"]),
      set: [status: "suspended"]
    )

    ineligible_job = insert_exec.()
    assert :ok = CommaWeb.ProactiveCheck.perform(ineligible_job)
    assert Comma.Repo.get!(Oban.Job, ineligible_job.id).meta["billing_cooldown_skipped"] == true

    Comma.Repo.update_all(
      from(j in Oban.Job, where: j.id == ^ineligible_job.id),
      set: [state: "completed", completed_at: DateTime.add(now, 5, :second)]
    )

    assert CommaWeb.ProactiveCheck.billing_cooldown_remaining_s(
             profile.id,
             DateTime.add(now, 10, :second)
           ) >= 6 * 3_600 - 120

    Comma.Repo.update_all(
      from(w in Comma.Data.Workspace, where: w.id == ^f.workspace["id"]),
      set: [status: "active"]
    )
  end

  test "MemberPortrait billing denial activates shared cooldown, binds attempt verification, suppresses pre-queued portrait/glossary runs, and dormant zero-source ingest skips background enqueues" do
    {user, workspace, profile, _token} = generation_fixture!()
    agent = workspace["router_agent_id"]
    now = SystemsClock.utc_now()

    previous_meter = SystemsRuntime.get_env(:salix_agent, :llm_metering_mod)
    on_exit(fn -> restore_env(:salix_agent, :llm_metering_mod, previous_meter) end)

    {:ok, profile} =
      profile
      |> Ecto.Changeset.change(sources: [], relevance_mode: "member")
      |> Comma.Repo.update()

    # Seed real evidence in `/memory/semantic/people.md` so BOTH MemberPortrait and MemberGlossary
    # invoke the LLM whenever not gated by billing cooldown (positive control).
    {:ok, people_event} =
      SalixAgent.AgentWorkspace.prepare_write(
        agent,
        "/memory/semantic/people.md",
        "- Heyang Zhou: colleague\n"
      )

    {:ok, _} =
      SalixAgent.AgentActor.commit_workspace_operation(agent, "seed:people", %{}, [people_event],
        storage_authorized: true
      )

    grant_credits = fn tag ->
      {:ok, _grant} =
        BillingCore.Credits.issue_grant(%{
          repo: BillingCore.Repo,
          billing_account_id: workspace["billing_account_id"],
          credits: 100,
          valid_from: ~U[2026-06-17 00:00:00Z],
          expires_at: DateTime.add(SystemsClock.utc_now(), 30, :day),
          source_type: "manual_contract",
          source_id: "billing-churn-#{tag}:#{workspace["id"]}",
          source_event_id: "billing-churn-#{tag}:#{workspace["id"]}",
          idempotency_key: "billing-churn-#{tag}:#{workspace["id"]}"
        })
    end

    revoke_credits = fn ->
      Ecto.Adapters.SQL.query!(
        BillingCore.Repo,
        "UPDATE credit_grants SET status = 'revoked', updated_at = now() WHERE billing_account_id = $1",
        [workspace["billing_account_id"]]
      )
    end

    # 1) Attempt 1 of a MemberPortrait job succeeds with credits and stamps billing_verified for
    #    attempt 1, then stays executing (simulating timeout/crash before Oban persists completed).
    grant_credits.("initial")
    asked_before = length(DraftLLM.requests())

    retried_portrait =
      %Oban.Job{
        queue: "comma_external",
        worker: "CommaWeb.MemberPortrait",
        args: %{"profile_id" => profile.id},
        state: "executing",
        attempt: 1,
        max_attempts: 3,
        attempted_at: now,
        meta: %{}
      }
      |> Comma.Repo.insert!()

    assert :ok = CommaWeb.MemberPortrait.perform(retried_portrait)
    assert length(DraftLLM.requests()) == asked_before + 1
    attempt1_meta = Comma.Repo.get!(Oban.Job, retried_portrait.id).meta
    assert attempt1_meta["billing_verified"] == true
    assert attempt1_meta["billing_verified_attempt"] == 1

    # 2) Revoking credits causes a real MemberPortrait billing denial that records
    #    billing_streak, billing_denied_at_ms, and billing_denied_attempt = 1.
    revoke_credits.()
    SystemsClock.advance(60_000)
    denied_now = SystemsClock.utc_now()

    denied_portrait =
      %Oban.Job{
        queue: "comma_external",
        worker: "CommaWeb.MemberPortrait",
        args: %{"profile_id" => profile.id},
        state: "executing",
        attempt: 1,
        max_attempts: 3,
        attempted_at: denied_now,
        meta: %{}
      }
      |> Comma.Repo.insert!()

    assert {:cancel, {:billing_unavailable, %{reason: "insufficient_credits"}}} =
             CommaWeb.MemberPortrait.perform(denied_portrait)

    denied_meta = Comma.Repo.get!(Oban.Job, denied_portrait.id).meta
    assert denied_meta["billing_streak"] == 1
    assert is_integer(denied_meta["billing_denied_at_ms"])
    assert denied_meta["billing_denied_attempt"] == 1

    # While still executing at attempt 1, peers immediately see the 2h cooldown.
    assert CommaWeb.ProactiveCheck.billing_cooldown_active?(profile.id, denied_now)

    assert CommaWeb.ProactiveCheck.billing_cooldown_remaining_s(profile.id, denied_now) ==
             2 * 3_600

    # If the executing row is retried at attempt 2, it does NOT self-match attempt 1's stale
    # executing denial timestamp.
    Comma.Repo.update_all(
      from(j in Oban.Job, where: j.id == ^denied_portrait.id),
      set: [attempt: 2]
    )

    refute CommaWeb.ProactiveCheck.billing_cooldown_active?(profile.id, denied_now)

    # Transition the denied job to cancelled (as Oban does on {:cancel, _}).
    portrait_cancel_err = [
      %{
        "attempt" => 1,
        "error" =>
          "** (Oban.PerformError) CommaWeb.MemberPortrait failed with {:cancel, {:billing_unavailable, %BillingCore.FeeControl.Decision{allowed?: false, reason: \"insufficient_credits\"}}}"
      }
    ]

    Comma.Repo.update_all(
      from(j in Oban.Job, where: j.id == ^denied_portrait.id),
      set: [
        attempt: 1,
        state: "cancelled",
        cancelled_at: denied_now,
        errors: portrait_cancel_err
      ]
    )

    SystemsClock.advance(15 * 60_000)
    cooldown_now = SystemsClock.utc_now()

    assert CommaWeb.ProactiveCheck.billing_cooldown_active?(profile.id, cooldown_now)

    assert CommaWeb.ProactiveCheck.billing_cooldown_remaining_s(profile.id, cooldown_now) ==
             105 * 60

    assert {:ok, :billing_cooldown} = CommaWeb.MemberPortrait.enqueue(profile)
    assert {:ok, :billing_cooldown} = CommaWeb.MemberGlossary.enqueue(workspace["id"])

    # 3) Attempt 2 of the earlier-verified portrait job (carrying stale meta from attempt 1) and
    #    a pre-queued glossary job both skip cleanly during cooldown with 0 LLM calls despite the
    #    seeded people.md evidence; completing attempt 2 must NOT clear the newer cooldown.
    Comma.Repo.update_all(
      from(j in Oban.Job, where: j.id == ^retried_portrait.id),
      set: [attempt: 2, attempted_at: cooldown_now]
    )

    retried_attempt2 = Comma.Repo.get!(Oban.Job, retried_portrait.id)

    prequeued_glossary =
      %Oban.Job{
        queue: "comma_external",
        worker: "CommaWeb.MemberGlossary",
        args: %{
          "workspace_id" => workspace["id"],
          "date" => Date.to_iso8601(DateTime.to_date(cooldown_now))
        },
        state: "executing",
        attempt: 1,
        max_attempts: 3,
        attempted_at: cooldown_now,
        meta: %{}
      }
      |> Comma.Repo.insert!()

    asked_during_cooldown = length(DraftLLM.requests())
    assert :ok = CommaWeb.MemberPortrait.perform(retried_attempt2)
    assert :ok = CommaWeb.MemberGlossary.perform(prequeued_glossary)
    assert length(DraftLLM.requests()) == asked_during_cooldown

    # Even after attempt 2 completes strictly after the denial, stale attempt-1 verification
    # (`billing_verified_attempt == 1 != 2`) and unverified completions do NOT clear cooldown.
    Comma.Repo.update_all(
      from(j in Oban.Job, where: j.id == ^retried_portrait.id),
      set: [state: "completed", completed_at: DateTime.add(cooldown_now, 10, :second)]
    )

    %Oban.Job{
      queue: "comma_external",
      worker: "CommaWeb.MemberPortrait",
      args: %{"profile_id" => profile.id},
      state: "completed",
      attempt: 1,
      completed_at: DateTime.add(cooldown_now, 20, :second),
      meta: %{}
    }
    |> Comma.Repo.insert!()

    assert CommaWeb.ProactiveCheck.billing_cooldown_active?(
             profile.id,
             DateTime.add(cooldown_now, 30, :second)
           )

    # 4) Once billing recovers, current-attempt verification runs the LLM, updates
    #    billing_verified_attempt to the current attempt, and clears cooldown; glossary also runs
    #    its LLM call (confirming the positive control for both pre-queued perform gates).
    grant_credits.("recovered")
    SystemsRuntime.put_env(:salix_agent, :llm_metering_mod, AllowedCredits)
    SystemsClock.advance(60_000)
    recovered_now = SystemsClock.utc_now()

    Comma.Repo.update_all(
      from(j in Oban.Job, where: j.id == ^retried_portrait.id),
      set: [state: "executing", attempt: 3, attempted_at: recovered_now, completed_at: nil]
    )

    retried_attempt3 = Comma.Repo.get!(Oban.Job, retried_portrait.id)
    assert :ok = CommaWeb.MemberPortrait.perform(retried_attempt3)
    assert length(DraftLLM.requests()) == asked_during_cooldown + 1
    attempt3_meta = Comma.Repo.get!(Oban.Job, retried_portrait.id).meta
    assert attempt3_meta["billing_verified"] == true
    assert attempt3_meta["billing_verified_attempt"] == 3

    assert :ok = CommaWeb.MemberGlossary.perform(prequeued_glossary)
    assert length(DraftLLM.requests()) == asked_during_cooldown + 2

    Comma.Repo.update_all(
      from(j in Oban.Job, where: j.id == ^retried_portrait.id),
      set: [state: "completed", completed_at: DateTime.add(recovered_now, 10, :second)]
    )

    refute CommaWeb.ProactiveCheck.billing_cooldown_active?(
             profile.id,
             DateTime.add(recovered_now, 20, :second)
           )

    # 5) Zero-source activity gate:
    #    - Fresh Home conversation alone (even with no AuthSession) stays active.
    #    - Once both AuthSession and Home conversation are >7d inactive, skips background enqueues.
    #    - Recording a fresh AuthSession while Home is still >7d old re-enables background enqueues.
    Comma.Repo.delete_all(
      from(j in Oban.Job,
        where: j.worker in ["CommaWeb.MemberPortrait", "CommaWeb.MemberGlossary"]
      )
    )

    Comma.Repo.delete_all(from(s in Comma.Accounts.AuthSession, where: s.user_id == ^user["id"]))

    assert {:ok, %{new: 0, changed: 0}} =
             CommaWeb.MemberSourceIngest.ingest(workspace, user["id"], proactive: true)

    assert_enqueued(worker: CommaWeb.MemberPortrait, args: %{"profile_id" => profile.id})
    assert_enqueued(worker: CommaWeb.MemberGlossary, args: %{"workspace_id" => workspace["id"]})

    Comma.Repo.delete_all(
      from(j in Oban.Job,
        where: j.worker in ["CommaWeb.MemberPortrait", "CommaWeb.MemberGlossary"]
      )
    )

    SystemsClock.advance(8 * 86_400_000)
    later = SystemsClock.utc_now()

    assert {:ok, %{new: 0, changed: 0}} =
             CommaWeb.MemberSourceIngest.ingest(workspace, user["id"], proactive: true)

    refute_enqueued(worker: CommaWeb.MemberPortrait, args: %{"profile_id" => profile.id})
    refute_enqueued(worker: CommaWeb.MemberGlossary, args: %{"workspace_id" => workspace["id"]})

    # Recording a fresh AuthSession re-enables zero-source portrait/glossary enqueue.
    %Comma.Accounts.AuthSession{
      id: SystemsRuntime.Proc.uuid(),
      user_id: user["id"],
      token_hash: SystemsRuntime.Proc.random_bytes(32),
      session_source: "user_login",
      authenticated_at: later,
      last_seen_at: later,
      expires_at: DateTime.add(later, 86_400, :second),
      user_auth_epoch: 0,
      restricted: false
    }
    |> Comma.Repo.insert!()

    assert {:ok, %{new: 0, changed: 0}} =
             CommaWeb.MemberSourceIngest.ingest(workspace, user["id"], proactive: true)

    assert_enqueued(worker: CommaWeb.MemberPortrait, args: %{"profile_id" => profile.id})
    assert_enqueued(worker: CommaWeb.MemberGlossary, args: %{"workspace_id" => workspace["id"]})
  end
end
