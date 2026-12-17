defmodule CommaWeb.ProactiveAttentionV2Test do
  use SystemsClock.Case, async: false
  use Oban.Testing, repo: Comma.Repo

  @moduletag :capture_log

  import Ecto.Query, only: [from: 2]

  alias Comma.Data.{
    MemberSourceItem,
    ProactiveV2Note,
    ProactiveV2State,
    RecommendationProfile,
    Workspace,
    WorkspaceMembership
  }

  alias Comma.{ProactiveV2, Repo}
  alias CommaWeb.ProactiveAttentionV2
  alias CommaWeb.ProactiveAttentionV2.Guards
  alias SalixIM.{Conversations, MailInteraction}
  alias SalixStore.Ids

  # 2026-12-16 03:30:00Z = 11:30:00 Asia/Shanghai (active hours)
  @active_utc ~U[2026-12-16 03:30:00.000000Z]
  # 2026-12-16 19:15:00Z = 2026-12-17 03:15:00 Asia/Shanghai (quiet hours, past 03:00 dream slot)
  @dream_utc ~U[2026-12-16 19:15:00.000000Z]

  setup do
    owner = CommaWeb.TestRepoSandbox.start_owner!(:transaction)
    on_exit(fn -> CommaWeb.TestRepoSandbox.stop_owner(owner) end)

    env_keys = [
      {:salix_store, :s3_backend},
      {:comma_web, :proactive_v2_runner}
    ]

    old = Enum.map(env_keys, fn {a, k} -> {a, k, SystemsRuntime.get_env(a, k)} end)

    on_exit(fn ->
      Enum.each(old, fn {a, k, v} ->
        if is_nil(v),
          do: SystemsRuntime.delete_env(a, k),
          else: SystemsRuntime.put_env(a, k, v)
      end)
    end)

    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)

    if SystemsRuntime.Proc.whereis(SalixStore.S3.Fake),
      do: SalixStore.S3.Fake.reset(),
      else: start_supervised!(SalixStore.S3.Fake)

    SystemsClock.manual(epoch: @active_utc)
    on_exit(fn -> SystemsClock.reset() end)

    SalixAgent.TestSupport.configure_control_fixtures!()
    {:ok, fixture} = build_fixture!()
    fixture
  end

  defp build_fixture! do
    tenant = SalixAgent.TestSupport.new_tenant_id()
    group = Ids.new_group_id(tenant)

    router =
      SalixAgent.TestSupport.create_control_agent!(Ids.new_agent_id(group), %{
        "tenant_id" => tenant,
        "group_id" => group,
        "role" => "router"
      })

    SalixAgent.TestSupport.create_control_group!(group, %{"router_agent_id" => router["agent_id"]})

    {:ok, user} =
      Comma.Accounts.create_user(%{
        "email" => "pv2-web-#{SystemsRuntime.Proc.unique_integer([:positive])}@example.test"
      })

    workspace =
      Repo.insert!(%Workspace{
        id: "wsp_pv2_#{SystemsRuntime.Proc.unique_integer([:positive])}",
        owner_user_id: user["id"],
        salix_tenant_id: tenant,
        salix_group_id: group,
        group_generation: "test",
        salix_router_agent_id: router["agent_id"],
        salix_worker_agent_id: Ids.new_agent_id(group),
        billing_owner_id: "acct_pv2_#{tenant}",
        name: "Personal",
        status: "active"
      })

    Repo.insert!(%WorkspaceMembership{
      workspace_id: workspace.id,
      user_id: user["id"],
      role: "owner",
      status: "active"
    })

    profile =
      %RecommendationProfile{}
      |> RecommendationProfile.create_changeset(%{
        workspace_id: workspace.id,
        user_id: user["id"],
        relevance_mode: "member",
        timezone: "Asia/Shanghai"
      })
      |> Repo.insert!()
      |> Ecto.Changeset.change(
        sources: [
          %{
            "connectionId" => "src_slack",
            "appId" => "slack",
            "kind" => "managed_oauth",
            "enabled" => true
          }
        ]
      )
      |> Repo.update!()

    {:ok, %{user: user, workspace: workspace, group: group, profile: profile}}
  end

  defp insert_item!(profile, opts) do
    at = Keyword.get(opts, :at, @active_utc)

    Repo.insert!(%MemberSourceItem{
      profile_id: profile.id,
      source_id: Keyword.get(opts, :source_id, "src_slack"),
      toolkit: Keyword.get(opts, :toolkit, "slack"),
      item_key: Keyword.get(opts, :key, "k_#{SystemsRuntime.Proc.unique_integer([:positive])}"),
      url: Keyword.get(opts, :url, "https://example.slack.com/archives/C1/p1"),
      app: "slack",
      title: Keyword.get(opts, :title, ""),
      excerpt: Keyword.get(opts, :excerpt, "hello"),
      relationship: Keyword.get(opts, :relationship, "mentioned_you"),
      facts: Keyword.get(opts, :facts, %{"author" => "Alice", "channel" => "#eng"}),
      fingerprint: "fp_#{SystemsRuntime.Proc.unique_integer([:positive])}",
      baseline: Keyword.get(opts, :baseline, false),
      attention: nil,
      first_seen_at: at,
      last_seen_at: at,
      changed_at: at
    })
  end

  describe "Guards.validate_notification/2 (B1-B5)" do
    defp base_ctx(events, notes \\ [], extra \\ %{}) do
      am = Guards.build_alias_map(events)

      Map.merge(
        %{
          events_by_alias: am.by_alias,
          notes_by_id: Map.new(notes, &{&1.id, &1}),
          allowed_sources: MapSet.new(["src_slack", "station_task"]),
          sent_digests: [],
          today: ~D[2026-12-16],
          timezone: "Asia/Shanghai",
          now_ms: DateTime.to_unix(@active_utc, :millisecond),
          today_accepted_count: 0
        },
        extra
      )
    end

    defp ev(id, opts) do
      %{
        id: id,
        source_id: Keyword.get(opts, :source_id, "src_slack"),
        toolkit: "slack",
        channel: "#eng",
        speaker: if(Keyword.get(opts, :owner, false), do: "Peng", else: "Alice"),
        owner: Keyword.get(opts, :owner, false),
        trust: Keyword.get(opts, :trust, "trusted"),
        public: Keyword.get(opts, :public, false),
        ts_ms: Keyword.get(opts, :ts_ms, DateTime.to_unix(@active_utc, :millisecond)),
        url: Keyword.get(opts, :url, "https://example.slack.com/archives/C1/p#{id}"),
        text: Keyword.get(opts, :text, "update")
      }
    end

    test "enforces owner attribution regex and owner_said subset rules" do
      other = ev("1", owner: false, text: "Bob uses OldTool")
      owner = ev("2", owner: true, text: "I am still using OldTool")

      for phrase <- [
            "你此前提到要用 OldTool",
            "你还在用 OldTool 吗",
            "you previously said OldTool",
            "you are still using OldTool"
          ] do
        assert {:reject, :ungrounded_owner_attribution} =
                 Guards.validate_notification(
                   %{"message" => phrase, "cite_ids" => ["e1"]},
                   base_ctx([other])
                 )
      end

      assert {:reject, :ungrounded_owner_attribution} =
               Guards.validate_notification(
                 %{"title" => "你此前提到要用 OldTool", "message" => "请查看", "cite_ids" => ["e1"]},
                 base_ctx([other])
               )

      assert {:reject, :ungrounded_date} =
               Guards.validate_notification(
                 %{"title" => "2031-05-09 截止", "message" => "请查看", "cite_ids" => ["e1"]},
                 base_ctx([other])
               )

      assert {:reject, :invalid_owner_said} =
               Guards.validate_notification(
                 %{"message" => "Check update", "cite_ids" => ["e1"], "owner_said" => ["e1"]},
                 base_ctx([other])
               )

      assert {:reject, :invalid_owner_said} =
               Guards.validate_notification(
                 %{"message" => "你还在用 OldTool", "cite_ids" => ["e1"], "owner_said" => ["e2"]},
                 base_ctx([other, owner])
               )

      assert {:ok, decision, _digest} =
               Guards.validate_notification(
                 %{
                   "message" => "你还在用 OldTool，刚有更新",
                   "cite_ids" => ["e1", "e2"],
                   "owner_said" => ["e2"]
                 },
                 base_ctx([other, owner])
               )

      assert decision["urls"] == [other.url, owner.url]
    end

    test "blocks untrusted-only, public-only, tainted_note+public, and revoked sources" do
      junk = ev("1", trust: "external_untrusted", text: "spam")
      pub = ev("2", trust: "trusted", public: true, text: "release notes")
      revoked = ev("3", source_id: "src_revoked", text: "secret")

      tainted_note = %ProactiveV2Note{
        id: "pv2n_t",
        status: "open",
        trust: "external_untrusted",
        visibility: "public",
        speaker_tag: "BY_OTHER",
        source_ids: ["src_slack"],
        toolkits: ["slack"],
        text: "tainted",
        anchor: %{"owner" => false, "quote" => "x"}
      }

      public_note = %ProactiveV2Note{
        id: "pv2n_p",
        status: "open",
        trust: "trusted",
        visibility: "public",
        speaker_tag: "BY_OTHER",
        source_ids: ["src_slack"],
        toolkits: ["slack"],
        text: "watched channel post",
        anchor: %{"owner" => false, "quote" => "x"}
      }

      assert {:reject, :untrusted_or_public_only} =
               Guards.validate_notification(
                 %{"message" => "hi", "cite_ids" => ["e1"]},
                 base_ctx([junk])
               )

      assert {:reject, :untrusted_or_public_only} =
               Guards.validate_notification(
                 %{"message" => "hi", "cite_ids" => ["e1"]},
                 base_ctx([pub])
               )

      assert {:reject, :untrusted_or_public_only} =
               Guards.validate_notification(
                 %{"message" => "hi", "cite_ids" => ["e1"], "note_ids" => ["pv2n_t"]},
                 base_ctx([pub], [tainted_note])
               )

      assert {:reject, :untrusted_or_public_only} =
               Guards.validate_notification(
                 %{"message" => "hi", "note_ids" => ["pv2n_p"]},
                 base_ctx([], [public_note])
               )

      assert {:reject, :revoked_source} =
               Guards.validate_notification(
                 %{"message" => "hi", "cite_ids" => ["e1"]},
                 base_ctx([revoked])
               )
    end

    test "strips model URLs, grounds Chinese and ISO dates, dedupes within 7d, and enforces daily cap" do
      e1 = ev("1", text: "Deadline is 12月20日 and 2026-12-22")
      ctx = base_ctx([e1])

      assert {:reject, :ungrounded_date} =
               Guards.validate_notification(
                 %{"message" => "请在12月28日前提交", "cite_ids" => ["e1"]},
                 ctx
               )

      assert {:reject, :ungrounded_date} =
               Guards.validate_notification(
                 %{"message" => "Due 2026-12-29", "cite_ids" => ["e1"]},
                 ctx
               )

      assert {:reject, :ungrounded_date} =
               Guards.validate_notification(
                 %{"message" => "Due 2031-12-22", "cite_ids" => ["e1"]},
                 ctx
               )

      assert {:ok, d, digest} =
               Guards.validate_notification(
                 %{"message" => "12月20日截止，见 https://evil.example/phish", "cite_ids" => ["e1"]},
                 ctx
               )

      refute String.contains?(d["message"], "evil.example")
      assert d["urls"] == [e1.url]

      assert {:reject, :duplicate_7d} =
               Guards.validate_notification(
                 %{"message" => "12月20日截止，见 https://evil.example/phish", "cite_ids" => ["e1"]},
                 Map.put(ctx, :sent_digests, [digest])
               )

      assert {:reject, :daily_cap} =
               Guards.validate_notification(
                 %{"message" => "12月20日截止", "cite_ids" => ["e1"]},
                 Map.put(ctx, :today_accepted_count, 15)
               )
    end

    test "format_events bounds each burst message independently so a 500-byte first message never drops the second" do
      e1 =
        ev("1",
          text: String.duplicate("a", 600),
          ts_ms: DateTime.to_unix(@active_utc, :millisecond)
        )

      e2 =
        ev("2",
          text: "URGENT_SECOND_BODY",
          ts_ms: DateTime.to_unix(DateTime.add(@active_utc, 60, :second), :millisecond)
        )

      am = Guards.build_alias_map([e1, e2])
      formatted = Guards.format_events(am.ordered, "Asia/Shanghai")

      assert String.contains?(formatted, "e1")
      assert String.contains?(formatted, "e2")
      assert String.contains?(formatted, "URGENT_SECOND_BODY")
      assert String.contains?(formatted, "11:31")
    end

    test "decode_wake_response and decode_dream_response reject missing or non-list required keys" do
      assert {:error, :invalid_response_shape} = Guards.decode_wake_response(%{})

      assert {:error, :invalid_response_shape} =
               Guards.decode_wake_response(%{"notifications" => []})

      assert {:ok, %{notifications: [], note_ops: []}} =
               Guards.decode_wake_response(%{"notifications" => [], "note_ops" => []})

      assert {:error, :invalid_response_shape} =
               Guards.decode_wake_response(%{"notifications" => [nil], "note_ops" => []})

      assert {:error, :invalid_response_shape} =
               Guards.decode_wake_response(%{"notifications" => [], "note_ops" => [nil]})

      assert {:error, :invalid_response_shape} = Guards.decode_dream_response(%{})

      assert {:error, :invalid_response_shape} =
               Guards.decode_dream_response(%{"note_ops" => [nil]})

      assert {:ok, %{note_ops: []}} = Guards.decode_dream_response(%{"note_ops" => []})
    end
  end

  test "maybe_enqueue skips empty sources and non-personal workspaces without enqueueing", %{
    profile: profile,
    user: user
  } do
    empty = Map.put(profile, :sources, [])
    assert {:ok, :no_sources} = ProactiveAttentionV2.maybe_enqueue(empty)
    assert all_enqueued(worker: ProactiveAttentionV2) == []

    team_ws = %{
      "owner_user_id" => user["id"],
      "kind" => "team",
      "members" => [%{"user_id" => user["id"]}]
    }

    multi_ws = %{
      "owner_user_id" => user["id"],
      "kind" => "standard",
      "members" => [%{"user_id" => user["id"]}, %{"user_id" => "other_member"}]
    }

    personal_ws = %{
      "owner_user_id" => user["id"],
      "kind" => "standard",
      "members" => [%{"user_id" => user["id"]}]
    }

    assert {:ok, :not_personal_owner} =
             ProactiveAttentionV2.maybe_enqueue(profile, workspace: team_ws)

    assert {:ok, :not_personal_owner} =
             ProactiveAttentionV2.maybe_enqueue(profile, workspace: multi_ws)

    assert all_enqueued(worker: ProactiveAttentionV2) == []

    assert {:ok, %Oban.Job{conflict?: false}} =
             ProactiveAttentionV2.maybe_enqueue(profile, workspace: personal_ws)
  end

  test "maybe_enqueue coalesces active hours with low priority and deterministic stagger and schedules dream in quiet hours",
       %{
         profile: profile
       } do
    stagger = ProactiveAttentionV2.stagger_ms(profile.id)
    assert stagger >= 0 and stagger < 600_000
    assert ProactiveAttentionV2.stagger_ms(profile.id) == stagger

    # 11:30 Asia/Shanghai -> next hour 12:00 Asia/Shanghai (04:00Z) + stagger.
    assert {:ok, _} = ProactiveAttentionV2.maybe_enqueue(profile)
    assert {:ok, _} = ProactiveAttentionV2.maybe_enqueue(profile)

    assert [job] = all_enqueued(worker: ProactiveAttentionV2)
    assert job.queue == "comma_recommendations"
    assert job.priority == 3
    assert job.args == %{"profile_id" => profile.id}

    assert job.scheduled_at ==
             DateTime.add(~U[2026-12-16 04:00:00.000000Z], stagger, :millisecond)

    # Advance to 22:30 Asia/Shanghai (14:30Z): quiet hours -> 03:00 Asia/Shanghai (19:00Z) + stagger.
    SystemsClock.advance(DateTime.diff(~U[2026-12-16 14:30:00Z], @active_utc, :millisecond))
    assert {:ok, _} = ProactiveAttentionV2.maybe_enqueue(profile)

    jobs = all_enqueued(worker: ProactiveAttentionV2)
    dream_job = Enum.find(jobs, &(&1.args["phase"] == "dream"))
    assert dream_job.priority == 3

    assert dream_job.scheduled_at ==
             DateTime.add(~U[2026-12-16 19:00:00.000000Z], stagger, :millisecond)
  end

  test "dream scheduling stays anchored to fixed 03:00 plus stagger across days, 1s drift, and late quiet hours",
       %{profile: profile, user: user, workspace: workspace} do
    high_id =
      Stream.iterate(1, &(&1 + 1))
      |> Stream.map(fn n ->
        suffix = n |> Integer.to_string(16) |> String.downcase() |> String.pad_leading(12, "0")
        "00000000-0000-4000-8000-" <> suffix
      end)
      |> Enum.find(&(ProactiveAttentionV2.stagger_ms(&1) >= 300_000))

    Repo.update_all(
      from(p in RecommendationProfile, where: p.id == ^profile.id),
      set: [id: high_id]
    )

    profile = Repo.get!(RecommendationProfile, high_id)
    stagger = ProactiveAttentionV2.stagger_ms(profile.id)
    assert stagger >= 300_000 and stagger < 600_000

    # Day 1 & Day 2 fixed 03:00 Asia/Shanghai + stagger (UTC = CST - 8h).
    base_day1 = DateTime.add(~U[2026-12-15 19:00:00.000000Z], stagger, :millisecond)
    base_day2 = DateTime.add(~U[2026-12-16 19:00:00.000000Z], stagger, :millisecond)

    set_state = fn last_dream_at, dirty ->
      Repo.delete_all(from(s in ProactiveV2State, where: s.profile_id == ^profile.id))

      Repo.insert!(%ProactiveV2State{
        profile_id: profile.id,
        workspace_id: workspace.id,
        user_id: user["id"],
        last_dream_at: last_dream_at,
        dirty_notes_count: dirty
      })
    end

    clear_jobs = fn -> Repo.delete_all(Oban.Job) end
    dream_jobs = fn -> all_enqueued(worker: ProactiveAttentionV2, args: %{"phase" => "dream"}) end

    advance_to = fn dt ->
      SystemsClock.advance(DateTime.diff(dt, SystemsClock.utc_now(), :millisecond))
    end

    test_pid = self()

    SystemsRuntime.put_env(:comma_web, :proactive_v2_runner, fn _ws, _msgs, _mt, ep ->
      send(test_pid, {:llm_called, ep})
      {:ok, %{"notifications" => [], "note_ops" => []}}
    end)

    # 1. Cross-day exact stagger: daytime wake (11:30 CST) schedules tonight's 03:00 + stagger.
    set_state.(base_day1, 1)
    insert_item!(profile, excerpt: "cross-day ping")
    assert :ok = ProactiveAttentionV2.perform(%Oban.Job{args: %{"profile_id" => profile.id}})
    assert_received {:llm_called, "comma_proactive_v2_shadow"}
    assert [%{scheduled_at: ^base_day2}] = dream_jobs.()

    # Delayed regular wake landing at 22:05 CST also hands off to 03:00 + stagger.
    clear_jobs.()
    advance_to.(~U[2026-12-16 14:05:00.000000Z])
    assert :ok = ProactiveAttentionV2.perform(%Oban.Job{args: %{"profile_id" => profile.id}})
    assert [%{scheduled_at: ^base_day2}] = dream_jobs.()

    # 2. Yesterday delayed by 1s: enqueue & handoff shift to base_day2 + 1s; early arrival snoozes 1s.
    delayed_day1 = DateTime.add(base_day1, 1_000, :millisecond)
    delayed_day2 = DateTime.add(base_day2, 1_000, :millisecond)
    set_state.(delayed_day1, 1)
    clear_jobs.()

    assert {:ok, %Oban.Job{}} = ProactiveAttentionV2.maybe_enqueue(profile)
    assert [%{scheduled_at: ^delayed_day2}] = dream_jobs.()

    clear_jobs.()
    assert :ok = ProactiveAttentionV2.perform(%Oban.Job{args: %{"profile_id" => profile.id}})
    assert [%{scheduled_at: ^delayed_day2}] = dream_jobs.()

    # force_dream before 24h elapsed skips without reserving or calling LLM.
    handler_id = {:pv2_dream_schedule_test, SystemsRuntime.Proc.unique_integer([:positive])}
    on_exit(fn -> :telemetry.detach(handler_id) end)

    :telemetry.attach(
      handler_id,
      [:comma_product, :proactive_v2, :outcome],
      fn _ev, _meas, %{outcome: outcome}, pid -> send(pid, {:pv2_outcome, outcome}) end,
      test_pid
    )

    assert :ok =
             ProactiveAttentionV2.perform(%Oban.Job{
               args: %{"profile_id" => profile.id, "phase" => "dream", "force_dream" => true}
             })

    refute_received {:llm_called, _}
    assert_received {:pv2_outcome, "skipped_gate"}
    refute_received {:pv2_outcome, "dream_started"}

    # Arriving on the old 03:00 + stagger slot (1s early) snoozes 1s, then runs at delayed_day2.
    advance_to.(base_day2)

    assert {:snooze, 1} =
             ProactiveAttentionV2.perform(%Oban.Job{
               args: %{"profile_id" => profile.id, "phase" => "dream"}
             })

    refute_received {:llm_called, _}

    advance_to.(delayed_day2)

    assert :ok =
             ProactiveAttentionV2.perform(%Oban.Job{
               args: %{"profile_id" => profile.id, "phase" => "dream"}
             })

    assert_received {:llm_called, "comma_proactive_v2_dream"}

    # Already ran tonight -> next due is tomorrow (outside tonight's window), so enqueue skips.
    clear_jobs.()
    assert {:ok, :outside_dream_window} = ProactiveAttentionV2.maybe_enqueue(profile)
    assert dream_jobs.() == []

    # 3. 08:55 CST (00:55Z) with stagger >= 300s schedules at 00:55Z, NOT 09:00 CST (01:00Z).
    late_quiet = ~U[2026-12-17 00:55:00.000000Z]
    advance_to.(late_quiet)
    set_state.(nil, 1)
    clear_jobs.()

    assert {:ok, %Oban.Job{}} = ProactiveAttentionV2.maybe_enqueue(profile)
    assert [%{scheduled_at: ^late_quiet}] = dream_jobs.()

    # Sub-millisecond last_dream_at rounds up so dream_due?/2 holds at the scheduled instant.
    set_state.(~U[2026-12-16 00:58:00.000123Z], 1)
    clear_jobs.()
    expected_ceil = ~U[2026-12-17 00:58:00.001000Z]
    assert {:ok, %Oban.Job{}} = ProactiveAttentionV2.maybe_enqueue(profile)
    assert [%{scheduled_at: ^expected_ceil}] = dream_jobs.()
    assert ProactiveV2.dream_due?(ProactiveV2.get_state(profile.id), expected_ceil)

    # Due exactly at 09:00 CST (open-ended quiet boundary) is outside tonight's window.
    set_state.(~U[2026-12-16 01:00:00.000000Z], 1)
    clear_jobs.()
    assert {:ok, :outside_dream_window} = ProactiveAttentionV2.maybe_enqueue(profile)
    assert dream_jobs.() == []

    assert :ok =
             ProactiveAttentionV2.perform(%Oban.Job{
               args: %{"profile_id" => profile.id, "phase" => "dream"}
             })

    refute_received {:llm_called, _}

    # Within the final second before 09:00 CST, do not snooze across the boundary.
    set_state.(~U[2026-12-16 00:59:59.900000Z], 1)
    advance_to.(~U[2026-12-17 00:59:59.500000Z])

    assert :ok =
             ProactiveAttentionV2.perform(%Oban.Job{
               args: %{"profile_id" => profile.id, "phase" => "dream"}
             })

    refute_received {:llm_called, _}
  end

  test "shadow wake writes shadow decisions only, leaving Home, MailInteraction, and item.attention untouched",
       %{
         profile: profile,
         user: user,
         workspace: workspace,
         group: group
       } do
    item =
      insert_item!(profile,
        relationship: "authored_by_you",
        facts: %{"author" => "Peng", "channel" => "#eng"},
        excerpt: "I use TraceBox for notes; deadline 2026-12-20"
      )

    {:ok, _ws, ctx, home} = CommaWeb.HomeMail.context(user, %{}, workspace.salix_group_id)
    {:ok, conv_before} = Conversations.get_group_conversation_record(ctx.group_id, home)
    entries_before = MailInteraction.entries(conv_before)
    msgs_before = Conversations.list_group_conversation_messages(group, home, limit: 20)

    test_pid = self()

    SystemsRuntime.put_env(:comma_web, :proactive_v2_runner, fn _ws,
                                                                _msgs,
                                                                max_tokens,
                                                                entrypoint ->
      send(test_pid, {:llm_called, entrypoint, max_tokens})

      {:ok,
       %{
         "notifications" => [
           %{
             "urgency" => "normal",
             "title" => "TraceBox",
             "message" => "你此前提到在用 TraceBox，截止 2026-12-20 https://evil.test/x",
             "cite_ids" => ["e1"],
             "owner_said" => ["e1"]
           }
         ],
         "note_ops" => [
           %{
             "op" => "add",
             "lane" => "pref",
             "text" => "Owner uses TraceBox",
             "cite_ids" => ["e1"]
           }
         ]
       }}
    end)

    assert :ok = ProactiveAttentionV2.perform(%Oban.Job{args: %{"profile_id" => profile.id}})
    assert_received {:llm_called, "comma_proactive_v2_shadow", 8_192}

    # Shadow decision recorded with stripped URL and canonical URL resolved.
    [decision] = ProactiveV2.shadow_decisions(profile.id)
    refute String.contains?(decision["message"], "evil.test")
    assert decision["urls"] == [item.url]

    # Note recorded in pref lane and dirty_notes_count incremented.
    state = ProactiveV2.get_state(profile.id)
    assert state.dirty_notes_count == 1
    assert ProactiveV2.notes_summary(profile.id)["open"]["pref"] == 1

    # Zero side effects on Home messages, MailInteraction, proactive_tr, or item.attention.
    assert Repo.get!(MemberSourceItem, item.id).attention == nil
    {:ok, conv_after} = Conversations.get_group_conversation_record(ctx.group_id, home)
    assert MailInteraction.entries(conv_after) == entries_before
    assert Conversations.list_group_conversation_messages(group, home, limit: 20) == msgs_before
    assert Map.get(conv_after["metadata"] || %{}, "proactive_tr") == nil

    # Second run with no new items skips at 0 LLM calls.
    assert :ok = ProactiveAttentionV2.perform(%Oban.Job{args: %{"profile_id" => profile.id}})
    refute_received {:llm_called, _, _}

    # Quiet-hours Dreaming runs only in dedicated phase: "dream" job; a delayed regular wake skips LLM.
    SystemsClock.advance(DateTime.diff(@dream_utc, @active_utc, :millisecond))

    SystemsRuntime.put_env(:comma_web, :proactive_v2_runner, fn _ws,
                                                                _msgs,
                                                                max_tokens,
                                                                entrypoint ->
      send(test_pid, {:llm_called, entrypoint, max_tokens})
      {:ok, %{"note_ops" => []}}
    end)

    assert :ok = ProactiveAttentionV2.perform(%Oban.Job{args: %{"profile_id" => profile.id}})
    refute_received {:llm_called, _, _}

    assert :ok =
             ProactiveAttentionV2.perform(%Oban.Job{
               args: %{"profile_id" => profile.id, "phase" => "dream"}
             })

    assert_received {:llm_called, "comma_proactive_v2_dream", 16_384}
    assert ProactiveV2.get_state(profile.id).dirty_notes_count == 0

    # Within 24h, even if dirty is bumped to 1, Dreaming skips (interval gate).
    ProactiveV2.get_state(profile.id)
    |> Ecto.Changeset.change(dirty_notes_count: 1)
    |> Repo.update!()

    assert :ok =
             ProactiveAttentionV2.perform(%Oban.Job{
               args: %{"profile_id" => profile.id, "phase" => "dream"}
             })

    refute_received {:llm_called, _, _}

    # Past 24h, when clean (dirty == 0), Dreaming skips (dirty gate).
    SystemsClock.advance(25 * 3_600 * 1_000)

    ProactiveV2.get_state(profile.id)
    |> Ecto.Changeset.change(dirty_notes_count: 0)
    |> Repo.update!()

    assert :ok =
             ProactiveAttentionV2.perform(%Oban.Job{
               args: %{"profile_id" => profile.id, "phase" => "dream"}
             })

    refute_received {:llm_called, _, _}
  end

  test "always records notes on wake and billing cooldown skips shadow run", %{
    profile: profile
  } do
    insert_item!(profile, excerpt: "New PR comment")

    test_pid = self()

    SystemsRuntime.put_env(:comma_web, :proactive_v2_runner, fn _ws, _msgs, _mt, ep ->
      send(test_pid, {:llm_called, ep})

      {:ok,
       %{
         "notifications" => [],
         "note_ops" => [
           %{"op" => "add", "lane" => "hot", "text" => "recorded", "cite_ids" => ["e1"]}
         ]
       }}
    end)

    assert :ok = ProactiveAttentionV2.perform(%Oban.Job{args: %{"profile_id" => profile.id}})
    assert_received {:llm_called, "comma_proactive_v2_shadow"}
    assert length(Repo.all(from(n in ProactiveV2Note, where: n.profile_id == ^profile.id))) == 1

    # Active billing cooldown from ProactiveCheck blocks both enqueue and perform.
    Repo.insert!(%Oban.Job{
      state: "cancelled",
      queue: "comma_external",
      worker: "CommaWeb.ProactiveCheck",
      args: %{"profile_id" => profile.id},
      attempt: 1,
      max_attempts: 3,
      errors: [
        %{
          "at" => DateTime.to_iso8601(@active_utc),
          "attempt" => 1,
          "error" => "insufficient_credits"
        }
      ],
      meta: %{"billing_streak" => 1},
      cancelled_at: @active_utc,
      inserted_at: @active_utc,
      scheduled_at: @active_utc
    })

    insert_item!(profile, at: DateTime.add(@active_utc, 60, :second), excerpt: "During cooldown")
    assert {:ok, :billing_cooldown} = ProactiveAttentionV2.maybe_enqueue(profile)
    assert :ok = ProactiveAttentionV2.perform(%Oban.Job{args: %{"profile_id" => profile.id}})
    refute_received {:llm_called, _}
  end

  test "empty {} JSON does not advance cursor or reset dirty, pre-reserves 30/day cap across failures, and skips delayed daytime dream",
       %{
         profile: profile
       } do
    insert_item!(profile, excerpt: "Needs review")
    test_pid = self()

    SystemsRuntime.put_env(:comma_web, :proactive_v2_runner, fn _ws, _msgs, _mt, ep ->
      send(test_pid, {:llm_called, ep})
      {:ok, %{}}
    end)

    for _ <- 1..30 do
      assert :ok = ProactiveAttentionV2.perform(%Oban.Job{args: %{"profile_id" => profile.id}})
      assert_received {:llm_called, "comma_proactive_v2_shadow"}
    end

    state = ProactiveV2.get_state(profile.id)
    assert state.daily_calls == 30
    assert state.cursor_at == nil

    assert :ok = ProactiveAttentionV2.perform(%Oban.Job{args: %{"profile_id" => profile.id}})
    refute_received {:llm_called, _}

    # Next day in Asia/Shanghai daytime (11:30): delayed phase "dream" skips even when dirty.
    SystemsClock.advance(24 * 3_600 * 1_000)

    state
    |> Ecto.Changeset.change(dirty_notes_count: 2)
    |> Repo.update!()

    assert :ok =
             ProactiveAttentionV2.perform(%Oban.Job{
               args: %{"profile_id" => profile.id, "phase" => "dream"}
             })

    refute_received {:llm_called, _}

    # Quiet hours Dream returning {} keeps dirty_notes_count and sets 1h backoff.
    SystemsClock.advance(16 * 3_600 * 1_000)

    assert :ok =
             ProactiveAttentionV2.perform(%Oban.Job{
               args: %{"profile_id" => profile.id, "phase" => "dream"}
             })

    assert_received {:llm_called, "comma_proactive_v2_dream"}
    after_fail = ProactiveV2.get_state(profile.id)
    assert after_fail.dirty_notes_count == 2
    assert after_fail.last_dream_at == nil

    # 15 minutes later during backoff, Dream skips with 0 LLM calls.
    SystemsClock.advance(900 * 1_000)

    assert :ok =
             ProactiveAttentionV2.perform(%Oban.Job{
               args: %{"profile_id" => profile.id, "phase" => "dream"}
             })

    refute_received {:llm_called, _}
  end

  test "concurrent Dream reservation, posted_where_your_work_is public visibility, half-hour timezone, and multi-member rejection",
       %{
         profile: profile,
         workspace: workspace
       } do
    item =
      insert_item!(profile,
        relationship: "posted_where_your_work_is",
        title: "Same text",
        excerpt: "Same text",
        facts: %{
          "sender" => "Bob",
          "channelName" => "general",
          "occurredAt" => "2026-12-16T01:00:00Z"
        }
      )

    ev = ProactiveAttentionV2.item_to_event(item)
    assert ev.public == true
    assert ev.text == "Same text"
    assert ev.ts_ms == DateTime.to_unix(~U[2026-12-16 01:00:00Z], :millisecond)

    SystemsClock.advance(DateTime.diff(@dream_utc, @active_utc, :millisecond))

    assert {:ok, _} =
             ProactiveV2.commit_wake(
               profile.id,
               %{
                 note_ops: [
                   %{"op" => "add", "lane" => "hot", "text" => "watched", "cite_ids" => ["e1"]}
                 ],
                 events_by_alias: %{"e1" => ev}
               },
               @active_utc
             )

    assert [note] = Repo.all(from(n in ProactiveV2Note, where: n.profile_id == ^profile.id))
    assert note.visibility == "public"

    assert {:ok, res} =
             ProactiveV2.reserve_call(
               profile.id,
               :dream,
               %{local_date: ~D[2026-12-17]},
               @dream_utc
             )

    assert {:error, :already_reserved} =
             ProactiveV2.reserve_call(
               profile.id,
               :dream,
               %{local_date: ~D[2026-12-17]},
               @dream_utc
             )

    assert :ok =
             ProactiveV2.release_reservation(profile.id, :dream, res.lease_until, @dream_utc,
               failed: true
             )

    assert {:error, :already_reserved} =
             ProactiveV2.reserve_call(
               profile.id,
               :dream,
               %{local_date: ~D[2026-12-17]},
               DateTime.add(@dream_utc, 1_800, :second)
             )

    # Half-hour timezone (Asia/Kolkata +05:30): 05:40Z = 11:10 IST -> 12:00 IST = 06:30Z.
    ist_ms = DateTime.to_unix(~U[2026-12-16 05:40:00Z], :millisecond)

    assert ProactiveAttentionV2.next_hour_ms(ist_ms, "Asia/Kolkata") ==
             DateTime.to_unix(~U[2026-12-16 06:30:00Z], :millisecond)

    # Advance past the 1-hour Dream failure backoff (04:20 Asia/Shanghai) so Dream is genuinely eligible.
    SystemsClock.advance(3_900 * 1_000)

    # Adding a second member to the workspace blocks shadow perform.
    {:ok, other_user} =
      Comma.Accounts.create_user(%{
        "email" => "other-#{SystemsRuntime.Proc.unique_integer([:positive])}@example.test"
      })

    extra_member =
      Repo.insert!(%WorkspaceMembership{
        workspace_id: workspace.id,
        user_id: other_user["id"],
        role: "member",
        status: "active"
      })

    test_pid = self()

    SystemsRuntime.put_env(:comma_web, :proactive_v2_runner, fn _ws, _msgs, _mt, ep ->
      send(test_pid, {:llm_called, ep})
      {:ok, %{"notifications" => [], "note_ops" => []}}
    end)

    assert :ok =
             ProactiveAttentionV2.perform(%Oban.Job{
               args: %{"profile_id" => profile.id, "phase" => "dream"}
             })

    refute_received {:llm_called, _}

    # Removing the second member immediately allows the exact same Dream call to execute.
    Repo.delete!(extra_member)

    assert :ok =
             ProactiveAttentionV2.perform(%Oban.Job{
               args: %{"profile_id" => profile.id, "phase" => "dream"}
             })

    assert_received {:llm_called, "comma_proactive_v2_dream"}
  end

  test "redacts credentials before truncation/persistence while allowing ordinary password mentions",
       %{profile: profile} do
    secret_item =
      insert_item!(profile,
        title: "Tokyo CI",
        excerpt: String.duplicate("x", 900) <> " password: s3cr3tValue",
        url: "https://example.test/file?token=tok_secret_123",
        facts: %{"author" => "密码：Admin123!", "channelName" => "密码：ChanSecret"}
      )

    ev_secret = ProactiveAttentionV2.item_to_event(secret_item)
    refute String.contains?(ev_secret.text, "s3cr3tValue")
    assert String.contains?(ev_secret.text, "Tokyo CI")
    refute String.contains?(ev_secret.speaker, "Admin123")
    refute String.contains?(ev_secret.channel, "ChanSecret")
    assert ev_secret.url == nil

    # Defensive redaction of channel and speaker during format_events even on raw events.
    raw_am =
      Guards.build_alias_map([%{ev_secret | channel: "密码：RawChan", speaker: "passwd=RawSpk"}])

    formatted_raw = Guards.format_events(raw_am.ordered, "Asia/Shanghai")
    refute String.contains?(formatted_raw, "RawChan")
    refute String.contains?(formatted_raw, "RawSpk")

    benign_item =
      insert_item!(profile,
        title: "Security",
        excerpt: "Please remember to reset your password soon",
        url: "https://example.test/docs/security"
      )

    ev_benign = ProactiveAttentionV2.item_to_event(benign_item)
    assert String.contains?(ev_benign.text, "reset your password")
    assert ev_benign.url == "https://example.test/docs/security"

    clean_ev = %{ev_benign | id: "e_clean", owner: true}
    am = Guards.build_alias_map([clean_ev])

    ctx = %{
      events_by_alias: am.by_alias,
      notes_by_id: %{},
      allowed_sources: MapSet.new(["src_slack"]),
      allowed_toolkits: MapSet.new(["slack"]),
      sent_digests: [],
      today: ~D[2026-12-16],
      timezone: "Asia/Shanghai",
      now_ms: DateTime.to_unix(@active_utc, :millisecond),
      today_accepted_count: 0
    }

    for bad <- [
          %{
            "message" => String.duplicate("a", 1_100) <> " sk-live-secret12345",
            "cite_ids" => ["e1"]
          },
          %{"message" => "See https://user:pass@example.test/x", "cite_ids" => ["e1"]},
          %{"title" => "密码：Admin123!", "message" => "check host", "cite_ids" => ["e1"]},
          %{"message" => "check host", "why" => "passwd=topsecret", "cite_ids" => ["e1"]}
        ] do
      assert {:reject, :credential_detected} = Guards.validate_notification(bad, ctx)
    end

    # Signed URL in note anchor is dropped from resolved_trusted_urls.
    note_with_signed_url = %ProactiveV2Note{
      id: "pv2n_url",
      lane: "hot",
      status: "open",
      trust: "trusted",
      visibility: "private",
      speaker_tag: "BY_OWNER",
      source_ids: ["src_slack"],
      toolkits: ["slack"],
      text: "Check report",
      anchor: %{
        "url" => "https://example.test/dl?signature=sig123",
        "quote" => "密码：LegacySecret",
        "owner" => true
      }
    }

    assert {:ok, decision, _} =
             Guards.validate_notification(
               %{"message" => "Check report", "note_ids" => ["pv2n_url"]},
               Map.put(ctx, :notes_by_id, %{"pv2n_url" => note_with_signed_url})
             )

    assert decision["urls"] == []

    {kept_ops, dropped} =
      Guards.sanitize_note_ops([
        %{"op" => "add", "lane" => "hot", "text" => "password=secret", "cite_ids" => ["e1"]},
        %{
          "op" => "add",
          "lane" => "hot",
          "text" => "ok",
          "when_to_act" => "Bearer abc.def",
          "cite_ids" => ["e1"]
        },
        %{"op" => "close", "id" => "pv2n_1", "reason" => "密码：xyz"},
        %{
          "op" => "add",
          "lane" => "hot",
          "text" => "Rotate the deploy token",
          "cite_ids" => ["e1"]
        }
      ])

    assert dropped == 3
    assert length(kept_ops) == 1

    # Defensive redaction when rendering legacy credential-bearing note quotes and recent decisions.
    [_sys, user_msg] =
      Guards.wake_messages(%{
        locale: "en-US",
        timezone: "Asia/Shanghai",
        now: @active_utc,
        local_date: ~D[2026-12-16],
        new_events: [],
        open_notes: [note_with_signed_url],
        recalled_archived: [],
        recalled_invalidated: [],
        recent_decisions: [
          %{
            "at_ms" => DateTime.to_unix(@active_utc, :millisecond),
            "title" => "passwd=leak",
            "message" => "safe"
          }
        ]
      })

    refute String.contains?(user_msg.content, "LegacySecret")
    refute String.contains?(user_msg.content, "passwd=leak")
  end

  test "excludes current event version from rendered anchors and date grounding, separates context_note_ids, and bounds recent decisions" do
    now_ms = DateTime.to_unix(@active_utc, :millisecond)

    current_ev = %{
      id: "msi:cur_1",
      source_id: "src_slack",
      toolkit: "slack",
      channel: "#eng",
      speaker: "Alice",
      owner: false,
      trust: "trusted",
      public: false,
      ts_ms: now_ms,
      url: "https://example.test/cur",
      text: "Moved to 2026-12-28"
    }

    note = %ProactiveV2Note{
      id: "pv2n_hist",
      lane: "hot",
      status: "open",
      trust: "trusted",
      visibility: "private",
      speaker_tag: "BY_OTHER",
      source_ids: ["src_slack"],
      toolkits: ["slack"],
      text: "Release milestone",
      anchor: %{
        "event_id" => "msi:old_1",
        "ts_ms" => now_ms - 86_400_000,
        "speaker" => "Bob",
        "owner" => false,
        "quote" => "Originally 2026-12-20",
        "updates" => [
          %{
            "event_id" => "msi:old_2",
            "ts_ms" => now_ms - 3_600_000,
            "speaker" => "Carol",
            "owner" => false,
            "quote" => "Shifted to 2026-12-24"
          },
          %{
            "event_id" => "msi:cur_1",
            "ts_ms" => now_ms,
            "speaker" => "Alice",
            "owner" => false,
            "quote" => "CURRENT_SECRET_DATE 2026-12-28"
          }
        ]
      }
    }

    ctx_note = %{note | id: "pv2n_ctx", anchor: %{"quote" => "background", "owner" => false}}
    current_versions = MapSet.new([{"msi:cur_1", now_ms}])
    am = Guards.build_alias_map([current_ev])

    ctx = %{
      events_by_alias: am.by_alias,
      notes_by_id: %{"pv2n_hist" => note, "pv2n_ctx" => ctx_note},
      allowed_sources: MapSet.new(["src_slack"]),
      allowed_toolkits: MapSet.new(["slack"]),
      sent_digests: [],
      current_event_versions: current_versions,
      today: ~D[2026-12-16],
      timezone: "Asia/Shanghai",
      now_ms: now_ms,
      today_accepted_count: 0
    }

    # Uncited current event's date in anchor.updates cannot ground the notification.
    assert {:reject, :ungrounded_date} =
             Guards.validate_notification(
               %{"message" => "Release is 2026-12-28", "note_ids" => ["pv2n_hist"]},
               ctx
             )

    # Historical update date DOES ground it, and context_note_ids is kept separate from cite_note_ids.
    assert {:ok, decision, _} =
             Guards.validate_notification(
               %{
                 "message" => "Release is 2026-12-24",
                 "note_ids" => ["pv2n_hist"],
                 "context_note_ids" => ["pv2n_ctx", "pv2n_hist"]
               },
               ctx
             )

    assert decision["cite_note_ids"] == ["pv2n_hist"]
    assert decision["context_note_ids"] == ["pv2n_ctx"]

    # Rendered wake message excludes the current event version from updates and caps recent decisions to 2048 bytes.
    many_decisions =
      for i <- 1..10 do
        %{
          "at_ms" => now_ms,
          "title" => "T#{i} " <> String.duplicate("x", 90),
          "message" => "M#{i} " <> String.duplicate("y", 200),
          "cite_note_ids" => ["pv2n_hist"]
        }
      end

    [_sys, user_msg] =
      Guards.wake_messages(%{
        locale: "en-US",
        timezone: "Asia/Shanghai",
        now: @active_utc,
        local_date: ~D[2026-12-16],
        new_events: [],
        recent_decisions: many_decisions,
        current_event_versions: current_versions,
        open_notes: [note],
        recalled_archived: [],
        recalled_invalidated: []
      })

    assert String.contains?(user_msg.content, "Shifted to 2026-12-24")
    refute String.contains?(user_msg.content, "CURRENT_SECRET_DATE")
    assert String.contains?(user_msg.content, "[occ=once]")

    recent_section = Guards.format_recent_decisions(many_decisions, "Asia/Shanghai")
    assert byte_size(recent_section) <= 2_048
    assert String.contains?(recent_section, "T1 ")
    refute String.contains?(recent_section, "T10 ")
  end

  test "Dream merge redacts legacy 214-byte credential URL before 200-byte update truncation",
       %{profile: profile, user: user} do
    legacy_quote = String.duplicate("a", 185) <> " https://u:DEMO@host.example"
    assert byte_size(legacy_quote) > 200 and byte_size(legacy_quote) <= 240

    target =
      Repo.insert!(%ProactiveV2Note{
        id: "pv2n_leg_t",
        profile_id: profile.id,
        workspace_id: profile.workspace_id,
        user_id: user["id"],
        lane: "hot",
        kind: "observation",
        status: "open",
        text: "target note",
        speaker_tag: "BY_OTHER",
        trust: "trusted",
        visibility: "private",
        cite_ids: ["e_t"],
        source_ids: ["src_slack"],
        toolkits: ["slack"],
        anchor: %{"event_id" => "e_t", "ts_ms" => 1_000, "quote" => "safe", "owner" => false},
        valid_at: @active_utc,
        inserted_at: @active_utc,
        updated_at: @active_utc
      })

    absorbed =
      Repo.insert!(%ProactiveV2Note{
        id: "pv2n_leg_a",
        profile_id: profile.id,
        workspace_id: profile.workspace_id,
        user_id: user["id"],
        lane: "hot",
        kind: "observation",
        status: "open",
        text: "absorbed note",
        speaker_tag: "BY_OTHER",
        trust: "trusted",
        visibility: "private",
        cite_ids: ["e_a"],
        source_ids: ["src_slack"],
        toolkits: ["slack"],
        anchor: %{
          "event_id" => "e_a",
          "ts_ms" => 2_000,
          "speaker" => "密码：SpkSec",
          "quote" => legacy_quote,
          "owner" => false
        },
        valid_at: @active_utc,
        inserted_at: @active_utc,
        updated_at: @active_utc
      })

    assert {:ok, _} =
             ProactiveV2.commit_dream(
               profile.id,
               %{
                 redact_text: &Guards.redact_text/1,
                 redact_url: &Guards.redact_url/1,
                 note_ops: [
                   %{
                     "op" => "merge",
                     "target_id" => target.id,
                     "merge_ids" => [absorbed.id]
                   }
                 ]
               },
               @active_utc
             )

    [upd] = Repo.get!(ProactiveV2Note, target.id).anchor["updates"]
    refute String.contains?(upd["quote"], "DEMO")
    refute String.contains?(upd["speaker"], "SpkSec")
  end

  test "maps shadow route ineligibility and plan-policy rejections cleanly and releases leases on skip",
       %{profile: profile} do
    assert {:error, {:shadow_route_ineligible, :non_platform_route}} =
             CommaWeb.RecommendationRenderer.content(
               {:error,
                %{"error_class" => "billing_unavailable", "reason" => "non_platform_route"}}
             )

    assert {:error, {:shadow_route_ineligible, :platform_deduct_route}} =
             CommaWeb.RecommendationRenderer.content(
               {:error,
                %{"error_class" => "billing_unavailable", "reason" => "platform_deduct_route"}}
             )

    assert {:error, {:shadow_route_ineligible, :platform_record_unavailable}} =
             CommaWeb.RecommendationRenderer.content(
               {:error,
                %{
                  "error_class" => "billing_unavailable",
                  "reason" => "platform_record_unavailable"
                }}
             )

    assert ProactiveAttentionV2.error_tag({:shadow_route_ineligible, :non_platform_route}) ==
             "non_platform_route"

    assert ProactiveAttentionV2.error_tag({:shadow_route_ineligible, :platform_deduct_route}) ==
             "platform_deduct_route"

    assert ProactiveAttentionV2.error_tag(
             {:shadow_route_ineligible, :platform_record_unavailable}
           ) ==
             "platform_record_unavailable"

    assert ProactiveAttentionV2.error_tag({:billing_unavailable, "model_not_in_plan"}) ==
             "model_not_in_plan"

    assert ProactiveAttentionV2.error_tag({:provider_unavailable, "model_not_in_plan", nil}) ==
             "model_not_in_plan"

    assert ProactiveAttentionV2.error_tag(
             {:provider_unavailable, "hosted_model_policy_conflict", nil}
           ) == "hosted_model_policy_conflict"

    assert ProactiveAttentionV2.error_tag(
             {:provider_unavailable, "hosted_model_policy_unavailable", nil}
           ) == "hosted_model_policy_unavailable"

    assert ProactiveAttentionV2.error_tag({:billing_unavailable, "account_inactive"}) ==
             "account_inactive"

    assert ProactiveAttentionV2.error_tag({:billing_unavailable, "missing_account"}) ==
             "missing_account"

    assert ProactiveAttentionV2.error_tag({:billing_unavailable, "sandbox_restricted"}) ==
             "sandbox_restricted"

    insert_item!(profile, excerpt: "ping")

    SystemsRuntime.put_env(:comma_web, :proactive_v2_runner, fn _ws, _msgs, _mt, _ep ->
      {:error, {:shadow_route_ineligible, :platform_deduct_route}}
    end)

    assert :ok = ProactiveAttentionV2.perform(%Oban.Job{args: %{"profile_id" => profile.id}})
    st = ProactiveV2.get_state(profile.id)
    assert st.wake_locked_until == nil
    assert st.cursor_at == nil

    # Dream skip sets the 1-hour backoff lease.
    st |> Ecto.Changeset.change(dirty_notes_count: 1) |> Repo.update!()
    SystemsClock.advance(DateTime.diff(@dream_utc, @active_utc, :millisecond))

    SystemsRuntime.put_env(:comma_web, :proactive_v2_runner, fn _ws, _msgs, _mt, _ep ->
      {:error, {:billing_unavailable, "model_not_in_plan"}}
    end)

    assert :ok =
             ProactiveAttentionV2.perform(%Oban.Job{
               args: %{"profile_id" => profile.id, "phase" => "dream"}
             })

    assert ProactiveV2.get_state(profile.id).dream_locked_until != nil
  end

  defmodule ShadowBillingStubLLM do
    def complete_stream(_messages, _tools, _on_delta, _opts) do
      {:final, ~s({"notifications": [], "note_ops": []}), %{}}
    end
  end

  def record_v2_outcome(_event, measurements, metadata, _config) do
    Process.put(
      :pv2_telemetry_events,
      [{measurements, metadata} | Process.get(:pv2_telemetry_events, [])]
    )
  end

  def fail_v2_outcome(_event, _measurements, _metadata, _config) do
    Process.put(:pv2_telemetry_failed, true)
    raise "telemetry handler boom"
  end

  defp take_outcomes do
    :pv2_telemetry_events
    |> Process.delete()
    |> List.wrap()
    |> Enum.reverse()
    |> Enum.map(fn {%{count: 1}, %{outcome: outcome}} -> outcome end)
  end

  describe "Proactive V2 outcome telemetry" do
    @v2_event [:comma_product, :proactive_v2, :outcome]
    @expected_zero_outcomes ~w(
      entry_no_sources
      enqueue_disabled
      enqueue_skipped
      enqueued
      coalesced
      enqueue_failed
      skipped_gate
      wake_started
      wake_skipped_idle
      wake_skipped_policy
      wake_committed_empty
      wake_committed_all_rejected
      wake_committed_accepted
      wake_failed
      dream_started
      dream_skipped
      dream_committed
      dream_failed
      discarded
    )

    setup do
      handler_id = {__MODULE__, :v2_outcomes, SystemsRuntime.Proc.unique_integer([:positive])}

      :ok =
        SystemsRuntime.Telemetry.attach(
          handler_id,
          @v2_event,
          &__MODULE__.record_v2_outcome/4,
          nil
        )

      on_exit(fn -> SystemsRuntime.Telemetry.detach(handler_id) end)
      Process.delete(:pv2_telemetry_events)
      Process.delete(:pv2_telemetry_failed)
      :ok
    end

    test "metric passes observability allowlist, seeds 19 zero_series, stays within 20 series, and collapses hostile inputs" do
      metrics = SystemsObservability.Metrics.enabled_metrics([:comma_product])

      metric =
        Enum.find(metrics, fn m ->
          m.name == [:comma, :product, :proactive_v2, :outcomes, :total]
        end)

      assert %Telemetry.Metrics.Counter{} = metric
      assert metric.event_name == @v2_event
      assert metric.tags == [:outcome]

      zero_series = Keyword.fetch!(metric.reporter_options, :zero_series)
      assert Enum.sort(Enum.map(zero_series, & &1.outcome)) == Enum.sort(@expected_zero_outcomes)
      assert length(zero_series) == 19
      refute Enum.any?(zero_series, &(&1.outcome == "other"))

      reporter =
        Module.concat(__MODULE__, "PV2Prom#{SystemsRuntime.Proc.unique_integer([:positive])}")

      start_supervised!(%{
        id: {:pv2_prom, reporter},
        start:
          {SystemsObservability.Runtime, :start_prometheus, [[name: reporter, metrics: [metric]]]}
      })

      initial_scrape = TelemetryMetricsPrometheus.Core.scrape(reporter)

      for outcome <- @expected_zero_outcomes do
        assert initial_scrape =~
                 ~s(comma_product_proactive_v2_outcomes_total{outcome="#{outcome}"} 0)
      end

      CommaProduct.Telemetry.emit_proactive_v2_outcome(:wake_committed_accepted)
      CommaProduct.Telemetry.emit_proactive_v2_outcome("usr_secret_123?token=xyz")
      CommaProduct.Telemetry.emit_proactive_v2_outcome(nil)

      assert take_outcomes() == ["wake_committed_accepted", "other", "other"]

      after_scrape = TelemetryMetricsPrometheus.Core.scrape(reporter)

      assert after_scrape =~
               ~s(comma_product_proactive_v2_outcomes_total{outcome="wake_committed_accepted"} 1)

      assert after_scrape =~ ~s(comma_product_proactive_v2_outcomes_total{outcome="other"} 2)
      refute after_scrape =~ "usr_secret_123"
      refute after_scrape =~ "token=xyz"

      scraped_outcomes =
        Regex.scan(
          ~r/comma_product_proactive_v2_outcomes_total\{outcome="([^"]+)"\}/,
          after_scrape
        )
        |> Enum.map(fn [_, value] -> value end)
        |> Enum.uniq()

      assert length(scraped_outcomes) == 20
    end

    test "does not enqueue or emit from MemberSourceIngest and emits enqueued, coalesced, and enqueue_skipped",
         %{
           profile: profile,
           user: user,
           workspace: workspace
         } do
      empty_profile = profile |> Ecto.Changeset.change(sources: []) |> Repo.update!()

      assert {:ok, %{new: 0, changed: 0}} =
               CommaWeb.MemberSourceIngest.ingest(%{"id" => workspace.id}, user["id"],
                 proactive: true
               )

      assert take_outcomes() == []
      assert all_enqueued(worker: ProactiveAttentionV2) == []

      assert {:ok, :no_sources} = ProactiveAttentionV2.maybe_enqueue(empty_profile)
      assert take_outcomes() == ["enqueue_skipped"]

      _ =
        empty_profile
        |> Ecto.Changeset.change(sources: profile.sources)
        |> Repo.update!()

      assert {:ok, %{new: 0, changed: 0}} =
               CommaWeb.MemberSourceIngest.ingest(
                 %{
                   "id" => workspace.id,
                   "owner_user_id" => user["id"],
                   "kind" => "standard",
                   "members" => []
                 },
                 user["id"],
                 proactive: true,
                 source_ids: []
               )

      assert take_outcomes() == []
      assert all_enqueued(worker: ProactiveAttentionV2) == []

      assert {:ok, :not_personal_owner} =
               ProactiveAttentionV2.maybe_enqueue(profile,
                 workspace: %{"owner_user_id" => user["id"], "kind" => "team", "members" => []}
               )

      assert take_outcomes() == ["enqueue_skipped"]

      assert {:ok, %Oban.Job{conflict?: false}} = ProactiveAttentionV2.maybe_enqueue(profile)
      assert {:ok, %Oban.Job{conflict?: true}} = ProactiveAttentionV2.maybe_enqueue(profile)
      assert take_outcomes() == ["enqueued", "coalesced"]

      Repo.insert!(%Oban.Job{
        state: "cancelled",
        queue: "comma_external",
        worker: "CommaWeb.ProactiveCheck",
        args: %{"profile_id" => profile.id},
        attempt: 1,
        max_attempts: 3,
        errors: [
          %{
            "at" => DateTime.to_iso8601(@active_utc),
            "attempt" => 1,
            "error" => "insufficient_credits"
          }
        ],
        meta: %{"billing_streak" => 1},
        cancelled_at: @active_utc,
        inserted_at: @active_utc,
        scheduled_at: @active_utc
      })

      assert {:ok, :billing_cooldown} = ProactiveAttentionV2.maybe_enqueue(profile)
      assert take_outcomes() == ["enqueue_skipped"]
    end

    test "emits wake and dream lifecycle outcomes only after commit and keeps failing handlers isolated",
         %{profile: profile} do
      # Missing profile, empty-source profile, and invalid args -> skipped_gate.
      assert :ok =
               ProactiveAttentionV2.perform(%Oban.Job{
                 args: %{"profile_id" => SystemsRuntime.Proc.uuid()}
               })

      empty_profile = profile |> Ecto.Changeset.change(sources: []) |> Repo.update!()
      assert :ok = ProactiveAttentionV2.perform(%Oban.Job{args: %{"profile_id" => profile.id}})
      empty_profile |> Ecto.Changeset.change(sources: profile.sources) |> Repo.update!()
      assert :ok = ProactiveAttentionV2.perform(%Oban.Job{args: %{}})
      assert take_outcomes() == ["skipped_gate", "skipped_gate", "skipped_gate"]

      # Delayed daytime dream -> skipped_gate.
      assert :ok =
               ProactiveAttentionV2.perform(%Oban.Job{
                 args: %{"profile_id" => profile.id, "phase" => "dream"}
               })

      assert take_outcomes() == ["skipped_gate"]

      # Idle wake.
      assert :ok = ProactiveAttentionV2.perform(%Oban.Job{args: %{"profile_id" => profile.id}})
      assert take_outcomes() == ["wake_started", "wake_skipped_idle"]

      # Empty commit.
      insert_item!(profile, excerpt: "First item")

      SystemsRuntime.put_env(:comma_web, :proactive_v2_runner, fn _ws, _msgs, _mt, _ep ->
        {:ok, %{"notifications" => [], "note_ops" => []}}
      end)

      assert :ok = ProactiveAttentionV2.perform(%Oban.Job{args: %{"profile_id" => profile.id}})
      assert take_outcomes() == ["wake_started", "wake_committed_empty"]

      # All rejected commit (unknown alias).
      insert_item!(profile, at: DateTime.add(@active_utc, 10, :second), excerpt: "Second item")

      SystemsRuntime.put_env(:comma_web, :proactive_v2_runner, fn _ws, _msgs, _mt, _ep ->
        {:ok,
         %{
           "notifications" => [
             %{
               "urgency" => "normal",
               "title" => "Bad cite",
               "message" => "Unreferenced item",
               "cite_ids" => ["e999"]
             }
           ],
           "note_ops" => []
         }}
      end)

      assert :ok = ProactiveAttentionV2.perform(%Oban.Job{args: %{"profile_id" => profile.id}})
      assert take_outcomes() == ["wake_started", "wake_committed_all_rejected"]

      # Accepted commit + failing telemetry handler leaves return value and commit intact.
      insert_item!(profile,
        at: DateTime.add(@active_utc, 20, :second),
        relationship: "authored_by_you",
        facts: %{"author" => "Peng", "channel" => "#eng"},
        excerpt: "Using TraceBox; deadline 2026-12-20"
      )

      SystemsRuntime.put_env(:comma_web, :proactive_v2_runner, fn _ws, _msgs, _mt, _ep ->
        {:ok,
         %{
           "notifications" => [
             %{
               "urgency" => "normal",
               "title" => "TraceBox",
               "message" => "你此前提到在用 TraceBox，截止 2026-12-20",
               "cite_ids" => ["e1"],
               "owner_said" => ["e1"]
             }
           ],
           "note_ops" => [
             %{
               "op" => "add",
               "lane" => "hot",
               "text" => "TraceBox deadline 2026-12-20",
               "cite_ids" => ["e1"]
             }
           ]
         }}
      end)

      fail_id = {__MODULE__, :v2_fail, SystemsRuntime.Proc.unique_integer([:positive])}

      :ok =
        SystemsRuntime.Telemetry.attach(fail_id, @v2_event, &__MODULE__.fail_v2_outcome/4, nil)

      on_exit(fn -> SystemsRuntime.Telemetry.detach(fail_id) end)

      assert :ok = ProactiveAttentionV2.perform(%Oban.Job{args: %{"profile_id" => profile.id}})
      assert Process.get(:pv2_telemetry_failed)
      assert length(ProactiveV2.shadow_decisions(profile.id)) == 1
      # Note op dirtied state, so tonight's dream is enqueued after wake_committed_accepted.
      assert take_outcomes() == ["wake_started", "wake_committed_accepted", "enqueued"]

      # Fencing discard must NOT emit wake_committed_*.
      insert_item!(profile, at: DateTime.add(@active_utc, 30, :second), excerpt: "Third item")

      SystemsRuntime.put_env(:comma_web, :proactive_v2_runner, fn _ws, _msgs, _mt, _ep ->
        Repo.get!(RecommendationProfile, profile.id)
        |> Ecto.Changeset.change(proactive_reset_generation: 99)
        |> Repo.update!()

        {:ok, %{"notifications" => [], "note_ops" => []}}
      end)

      assert :ok = ProactiveAttentionV2.perform(%Oban.Job{args: %{"profile_id" => profile.id}})
      assert take_outcomes() == ["wake_started", "discarded"]

      # Policy skip (shadow route ineligible).
      SystemsRuntime.put_env(:comma_web, :proactive_v2_runner, fn _ws, _msgs, _mt, _ep ->
        {:error, {:shadow_route_ineligible, :non_platform_route}}
      end)

      assert :ok = ProactiveAttentionV2.perform(%Oban.Job{args: %{"profile_id" => profile.id}})
      assert take_outcomes() == ["wake_started", "wake_skipped_policy"]

      # Explicit error and raised exception -> wake_failed.
      SystemsRuntime.put_env(:comma_web, :proactive_v2_runner, fn _ws, _msgs, _mt, _ep ->
        {:error, :model_timed_out}
      end)

      assert :ok = ProactiveAttentionV2.perform(%Oban.Job{args: %{"profile_id" => profile.id}})

      SystemsRuntime.put_env(:comma_web, :proactive_v2_runner, fn _ws, _msgs, _mt, _ep ->
        raise "unexpected runner crash"
      end)

      assert :ok = ProactiveAttentionV2.perform(%Oban.Job{args: %{"profile_id" => profile.id}})
      assert take_outcomes() == ["wake_started", "wake_failed", "wake_started", "wake_failed"]

      # Quiet hours: delayed wake handoff (already queued -> coalesced) + snooze -> skipped_gate.
      SystemsClock.advance(DateTime.diff(~U[2026-12-16 14:30:00Z], @active_utc, :millisecond))
      assert :ok = ProactiveAttentionV2.perform(%Oban.Job{args: %{"profile_id" => profile.id}})

      assert {:snooze, _} =
               ProactiveAttentionV2.perform(%Oban.Job{
                 args: %{"profile_id" => profile.id, "phase" => "dream"}
               })

      assert take_outcomes() == ["coalesced", "skipped_gate", "skipped_gate"]

      # Dream slot: failed, backoff dream_skipped, then committed, then not_due skipped_gate.
      SystemsClock.advance(DateTime.diff(@dream_utc, ~U[2026-12-16 14:30:00Z], :millisecond))

      SystemsRuntime.put_env(:comma_web, :proactive_v2_runner, fn _ws, _msgs, _mt, _ep ->
        {:error, :model_request_failed}
      end)

      assert :ok =
               ProactiveAttentionV2.perform(%Oban.Job{
                 args: %{"profile_id" => profile.id, "phase" => "dream"}
               })

      assert :ok =
               ProactiveAttentionV2.perform(%Oban.Job{
                 args: %{"profile_id" => profile.id, "phase" => "dream"}
               })

      assert take_outcomes() == [
               "dream_started",
               "dream_failed",
               "dream_started",
               "dream_skipped"
             ]

      # Advance past 1h dream backoff and commit dream.
      SystemsClock.advance(3_700 * 1_000)

      SystemsRuntime.put_env(:comma_web, :proactive_v2_runner, fn _ws, _msgs, _mt, _ep ->
        {:ok, %{"note_ops" => []}}
      end)

      assert :ok =
               ProactiveAttentionV2.perform(%Oban.Job{
                 args: %{"profile_id" => profile.id, "phase" => "dream"}
               })

      assert :ok =
               ProactiveAttentionV2.perform(%Oban.Job{
                 args: %{"profile_id" => profile.id, "phase" => "dream"}
               })

      assert take_outcomes() == ["dream_started", "dream_committed", "skipped_gate"]
    end

    test "post-commit dream scheduling exception keeps commit intact, emits no wake_failed, and emits enqueue_failed once",
         %{profile: profile} do
      Repo.query!("""
      CREATE OR REPLACE FUNCTION pg_temp.pv2_fail_dream_insert()
      RETURNS trigger AS $$
      BEGIN
        IF NEW.worker = 'CommaWeb.ProactiveAttentionV2'
           AND NEW.args->>'phase' = 'dream' THEN
          RAISE EXCEPTION 'simulated oban dream insert failure';
        END IF;
        RETURN NEW;
      END;
      $$ LANGUAGE plpgsql;
      """)

      Repo.query!("""
      CREATE TRIGGER pv2_fail_dream_insert_trg
      BEFORE INSERT ON oban_jobs
      FOR EACH ROW EXECUTE FUNCTION pg_temp.pv2_fail_dream_insert();
      """)

      insert_item!(profile,
        relationship: "authored_by_you",
        facts: %{"author" => "Peng", "channel" => "#eng"},
        excerpt: "Using TraceBox; deadline 2026-12-20"
      )

      SystemsRuntime.put_env(:comma_web, :proactive_v2_runner, fn _ws, _msgs, _mt, _ep ->
        {:ok,
         %{
           "notifications" => [
             %{
               "urgency" => "normal",
               "title" => "TraceBox",
               "message" => "你此前提到在用 TraceBox，截止 2026-12-20",
               "cite_ids" => ["e1"],
               "owner_said" => ["e1"]
             }
           ],
           "note_ops" => [
             %{
               "op" => "add",
               "lane" => "hot",
               "text" => "TraceBox deadline 2026-12-20",
               "cite_ids" => ["e1"]
             }
           ]
         }}
      end)

      assert :ok = ProactiveAttentionV2.perform(%Oban.Job{args: %{"profile_id" => profile.id}})
      assert take_outcomes() == ["wake_started", "wake_committed_accepted", "enqueue_failed"]
      assert length(ProactiveV2.shadow_decisions(profile.id)) == 1
      assert ProactiveV2.get_state(profile.id).dirty_notes_count == 1
      assert ProactiveV2.get_state(profile.id).wake_locked_until == nil
      assert all_enqueued(worker: ProactiveAttentionV2) == []

      # Idle wake scheduling preserves raise semantics and still emits wake_skipped_idle + enqueue_failed without wake_failed.
      assert_raise Postgrex.Error, ~r/simulated oban dream insert failure/, fn ->
        ProactiveAttentionV2.perform(%Oban.Job{args: %{"profile_id" => profile.id}})
      end

      assert take_outcomes() == ["wake_started", "wake_skipped_idle", "enqueue_failed"]

      # Direct maybe_enqueue during quiet hours reraises and emits enqueue_failed once.
      SystemsClock.advance(DateTime.diff(~U[2026-12-16 14:30:00Z], @active_utc, :millisecond))

      assert_raise Postgrex.Error, ~r/simulated oban dream insert failure/, fn ->
        ProactiveAttentionV2.maybe_enqueue(profile)
      end

      assert take_outcomes() == ["enqueue_failed"]
    end

    test "preparation-stage DB exceptions before try emit paired failed outcomes and reraise", %{
      profile: profile
    } do
      Repo.transaction(fn ->
        Repo.query!("""
        ALTER TABLE comma_proactive_v2_states RENAME TO comma_proactive_v2_states_hidden
        """)

        assert_raise Postgrex.Error, fn ->
          ProactiveAttentionV2.perform(%Oban.Job{args: %{"profile_id" => profile.id}})
        end

        assert take_outcomes() == ["wake_started", "wake_failed"]
        Repo.rollback(:restored)
      end)

      # Seed dirty state and verify dream reserve_call preparation exception emits dream_started + dream_failed and reraises.
      ev = ProactiveAttentionV2.item_to_event(insert_item!(profile, excerpt: "dirty note"))

      assert {:ok, _} =
               ProactiveV2.commit_wake(
                 profile.id,
                 %{
                   note_ops: [
                     %{
                       "op" => "add",
                       "lane" => "hot",
                       "text" => "dirty note",
                       "cite_ids" => ["e1"]
                     }
                   ],
                   events_by_alias: %{"e1" => ev}
                 },
                 @active_utc
               )

      Repo.query!("""
      CREATE OR REPLACE FUNCTION pg_temp.pv2_fail_state_update()
      RETURNS trigger AS $$
      BEGIN
        RAISE EXCEPTION 'simulated state update failure';
      END;
      $$ LANGUAGE plpgsql;
      """)

      Repo.query!("""
      CREATE TRIGGER pv2_fail_state_update_trg
      BEFORE UPDATE ON comma_proactive_v2_states
      FOR EACH ROW EXECUTE FUNCTION pg_temp.pv2_fail_state_update();
      """)

      SystemsClock.advance(DateTime.diff(@dream_utc, @active_utc, :millisecond))

      assert_raise Postgrex.Error, ~r/simulated state update failure/, fn ->
        ProactiveAttentionV2.perform(%Oban.Job{
          args: %{"profile_id" => profile.id, "phase" => "dream"}
        })
      end

      assert take_outcomes() == ["dream_started", "dream_failed"]
    end

    test "skips legacy groups with missing or mismatched billing_owner before model dispatch", %{
      workspace: workspace,
      group: group,
      profile: profile
    } do
      SalixAgent.TestSupport.configure_platform_models!()
      model = %{"kind" => "platform", "tier" => "router"}

      ws_map = %{
        "id" => workspace.id,
        "billing_account_id" => workspace.billing_owner_id,
        "salix_tenant_id" => workspace.salix_tenant_id,
        "default_group_id" => group,
        "router_agent_id" => workspace.salix_router_agent_id
      }

      # Fixture group omits billing_owner -> billing_owner_missing.
      assert {:error, {:shadow_route_ineligible, :billing_owner_missing}} =
               CommaWeb.RecommendationRenderer.proactive_attention_v2(
                 ws_map,
                 model,
                 [],
                 1_024,
                 5_000
               )

      assert ProactiveAttentionV2.error_tag({:shadow_route_ineligible, :billing_owner_missing}) ==
               "billing_owner_missing"

      assert ProactiveAttentionV2.error_tag({:shadow_route_ineligible, :billing_owner_mismatch}) ==
               "billing_owner_mismatch"

      for bad_owner <- [
            %{"billing_account_id" => "acct_other"},
            %{
              "billing_account_id" => workspace.billing_owner_id,
              "product_owner_id" => "wsp_other"
            },
            %{
              "billing_account_id" => workspace.billing_owner_id,
              "product_owner_type" => "organization"
            },
            %{
              "billing_account_id" => workspace.billing_owner_id,
              "salix_tenant_id" => "tnt_other"
            },
            %{
              "billing_account_id" => workspace.billing_owner_id,
              "salix_group_id" => "grp_other"
            },
            %{"billing_account_id" => workspace.billing_owner_id, "surface" => "bft"},
            %{"billing_account_id" => workspace.billing_owner_id, "product_owner_id" => ""}
          ] do
        SalixAgent.TestSupport.create_control_group!(group, %{
          "router_agent_id" => workspace.salix_router_agent_id,
          "billing_owner" => bad_owner
        })

        assert {:error, {:shadow_route_ineligible, :billing_owner_mismatch}} =
                 CommaWeb.RecommendationRenderer.proactive_attention_v2(
                   ws_map,
                   model,
                   [],
                   1_024,
                   5_000
                 )
      end

      # Blank workspace billing_account_id also fails closed.
      SalixAgent.TestSupport.create_control_group!(group, %{
        "router_agent_id" => workspace.salix_router_agent_id,
        "billing_owner" => %{"billing_account_id" => workspace.billing_owner_id}
      })

      assert {:error, {:shadow_route_ineligible, :billing_owner_mismatch}} =
               CommaWeb.RecommendationRenderer.proactive_attention_v2(
                 Map.put(ws_map, "billing_account_id", ""),
                 model,
                 [],
                 1_024,
                 5_000
               )

      # Matching billing_owner passes the billing_owner gate (not rejected as missing/mismatch).
      SalixAgent.TestSupport.create_control_group!(group, %{
        "router_agent_id" => workspace.salix_router_agent_id,
        "billing_owner" => %{
          "billing_account_id" => workspace.billing_owner_id,
          "surface" => "comma",
          "product_owner_type" => "workspace",
          "product_owner_id" => workspace.id,
          "salix_tenant_id" => workspace.salix_tenant_id,
          "salix_group_id" => group
        }
      })

      old_llm = SystemsRuntime.get_env(:salix_agent, :llm)

      on_exit(fn ->
        if is_nil(old_llm),
          do: SystemsRuntime.delete_env(:salix_agent, :llm),
          else: SystemsRuntime.put_env(:salix_agent, :llm, old_llm)
      end)

      SystemsRuntime.put_env(:salix_agent, :llm, __MODULE__.ShadowBillingStubLLM)

      assert {:ok, %{"notifications" => [], "note_ops" => []}} =
               CommaWeb.RecommendationRenderer.proactive_attention_v2(
                 ws_map,
                 model,
                 [],
                 1_024,
                 5_000
               )

      # Runner returning billing_owner_missing emits wake_skipped_policy (not wake_failed).
      insert_item!(profile, excerpt: "legacy group ping")

      SystemsRuntime.put_env(:comma_web, :proactive_v2_runner, fn _ws, _msgs, _mt, _ep ->
        {:error, {:shadow_route_ineligible, :billing_owner_missing}}
      end)

      assert :ok = ProactiveAttentionV2.perform(%Oban.Job{args: %{"profile_id" => profile.id}})
      assert take_outcomes() == ["wake_started", "wake_skipped_policy"]
    end
  end
end
