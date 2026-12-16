defmodule CommaWeb.ProactiveAttentionV2Test do
  use SystemsClock.Case, async: false
  use Oban.Testing, repo: Comma.Repo

  @moduletag :capture_log

  import Ecto.Query, only: [from: 2]

  alias Comma.Data.{
    MemberSourceItem,
    ProactiveV2Note,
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
      {:comma_core, :proactive_v2_mode},
      {:comma_core, :proactive_v2_user_ids},
      {:comma_core, :proactive_v2_notes_enabled},
      {:comma_core, :proactive_v2_dream_enabled},
      {:comma_core, :proactive_v2_dream_interval_hours},
      {:comma_core, :proactive_v2_dream_min_dirty},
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

  defp enable_shadow!(user_id, opts) do
    SystemsRuntime.put_env(:comma_core, :proactive_v2_mode, "shadow")
    SystemsRuntime.put_env(:comma_core, :proactive_v2_user_ids, [user_id])

    SystemsRuntime.put_env(
      :comma_core,
      :proactive_v2_notes_enabled,
      Keyword.get(opts, :notes, true)
    )

    SystemsRuntime.put_env(
      :comma_core,
      :proactive_v2_dream_enabled,
      Keyword.get(opts, :dream, true)
    )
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
      assert {:error, :invalid_response_shape} = Guards.decode_wake_response(%{}, false)

      assert {:error, :invalid_response_shape} =
               Guards.decode_wake_response(%{"notifications" => []}, true)

      assert {:ok, %{notifications: [], note_ops: []}} =
               Guards.decode_wake_response(%{"notifications" => []}, false)

      assert {:ok, %{notifications: [], note_ops: []}} =
               Guards.decode_wake_response(%{"notifications" => [], "note_ops" => []}, true)

      assert {:error, :invalid_response_shape} =
               Guards.decode_wake_response(%{"notifications" => [nil]}, false)

      assert {:error, :invalid_response_shape} =
               Guards.decode_wake_response(%{"notifications" => [], "note_ops" => [nil]}, true)

      assert {:error, :invalid_response_shape} = Guards.decode_dream_response(%{})

      assert {:error, :invalid_response_shape} =
               Guards.decode_dream_response(%{"note_ops" => [nil]})

      assert {:ok, %{note_ops: []}} = Guards.decode_dream_response(%{"note_ops" => []})
    end
  end

  test "maybe_enqueue is an O(1) no-op when off or not allowlisted", %{profile: profile} do
    assert :ok = ProactiveAttentionV2.maybe_enqueue(profile)
    assert all_enqueued(worker: ProactiveAttentionV2) == []

    SystemsRuntime.put_env(:comma_core, :proactive_v2_mode, "shadow")
    SystemsRuntime.put_env(:comma_core, :proactive_v2_user_ids, ["someone_else"])
    assert :ok = ProactiveAttentionV2.maybe_enqueue(profile)
    assert all_enqueued(worker: ProactiveAttentionV2) == []
  end

  test "maybe_enqueue coalesces active hours to the top of the hour and schedules dream in quiet hours",
       %{
         profile: profile,
         user: user
       } do
    enable_shadow!(user["id"], notes: true, dream: true)
    # 11:30 Asia/Shanghai -> next hour 12:00 Asia/Shanghai (04:00Z).
    assert {:ok, _} = ProactiveAttentionV2.maybe_enqueue(profile)
    assert {:ok, _} = ProactiveAttentionV2.maybe_enqueue(profile)

    assert [job] = all_enqueued(worker: ProactiveAttentionV2)
    assert job.queue == "comma_recommendations"
    assert job.args == %{"profile_id" => profile.id}
    assert job.scheduled_at == ~U[2026-12-16 04:00:00.000000Z]

    # Advance to 22:30 Asia/Shanghai (14:30Z): quiet hours with dream enabled -> 03:00 Asia/Shanghai (19:00Z).
    SystemsClock.advance(DateTime.diff(~U[2026-12-16 14:30:00Z], @active_utc, :millisecond))
    assert {:ok, _} = ProactiveAttentionV2.maybe_enqueue(profile)

    jobs = all_enqueued(worker: ProactiveAttentionV2)
    dream_job = Enum.find(jobs, &(&1.args["phase"] == "dream"))
    assert dream_job.scheduled_at == ~U[2026-12-16 19:00:00.000000Z]
  end

  test "shadow wake writes shadow decisions only, leaving Home, MailInteraction, and item.attention untouched",
       %{
         profile: profile,
         user: user,
         workspace: workspace,
         group: group
       } do
    enable_shadow!(user["id"], notes: true, dream: true)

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

  test "notes_enabled false keeps 0 notes and billing cooldown skips shadow run", %{
    profile: profile,
    user: user
  } do
    enable_shadow!(user["id"], notes: false, dream: true)
    insert_item!(profile, excerpt: "New PR comment")

    test_pid = self()

    SystemsRuntime.put_env(:comma_web, :proactive_v2_runner, fn _ws, _msgs, _mt, ep ->
      send(test_pid, {:llm_called, ep})

      {:ok,
       %{
         "notifications" => [],
         "note_ops" => [
           %{"op" => "add", "lane" => "hot", "text" => "ignored", "cite_ids" => ["e1"]}
         ]
       }}
    end)

    assert :ok = ProactiveAttentionV2.perform(%Oban.Job{args: %{"profile_id" => profile.id}})
    assert_received {:llm_called, "comma_proactive_v2_shadow"}
    assert Repo.all(from(n in ProactiveV2Note, where: n.profile_id == ^profile.id)) == []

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
         profile: profile,
         user: user
       } do
    enable_shadow!(user["id"], notes: true, dream: true)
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
         workspace: workspace,
         user: user
       } do
    enable_shadow!(user["id"], notes: true, dream: true)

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
end
