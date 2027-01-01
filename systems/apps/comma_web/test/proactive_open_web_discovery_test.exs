defmodule CommaWeb.ProactiveOpenWebDiscoveryTest do
  use SystemsClock.Case, async: false
  use SalixAgent.TestSupport.Settle, scope: ["Elixir.CommaWeb", "Elixir.Comma"]

  import Comma.WorkspaceTestSupport

  alias Comma.{MemberSourceItems, Recommendations}

  alias CommaWeb.{
    HomeMail,
    Proactive,
    ProactiveCheck,
    ProactiveDirectHome,
    ProactiveDreamer,
    ProactiveMoment,
    ProactiveNotebook,
    ProactiveUnreadFallback
  }

  alias CommaWeb.ProactiveCheck.{Closure, Pipeline}
  alias SalixAgent.{AgentActor, AgentWorkspace}
  alias SalixIM.{ConversationServer, MailInteraction}

  setup_all do
    unless SystemsRuntime.Proc.whereis(BillingCore.Repo), do: start_supervised!(BillingCore.Repo)
    Ecto.Adapters.SQL.Sandbox.mode(BillingCore.Repo, :manual)
    :ok
  end

  setup do
    comma = CommaWeb.TestRepoSandbox.start_owner!(:transaction)
    billing = Ecto.Adapters.SQL.Sandbox.start_owner!(BillingCore.Repo, shared: true)

    on_exit(fn ->
      CommaWeb.TestRepoSandbox.stop_owner(comma)
      Ecto.Adapters.SQL.Sandbox.stop_owner(billing)
    end)

    user = user!()
    workspace = create_ready_workspace!(user)
    group = workspace["default_group_id"]
    {:ok, ws, ctx, home} = HomeMail.context(user, %{}, group)
    {:ok, profile} = Recommendations.ensure_runtime_profile(ws["id"], user["id"])

    {:ok, profile} =
      profile
      |> Ecto.Changeset.change(timezone: "Asia/Shanghai", sources: [])
      |> Comma.Repo.update()

    %{
      user: user,
      ws: ws,
      ctx: ctx,
      group: group,
      agent: ctx.agent_id,
      home: home,
      profile: profile
    }
  end

  defp user! do
    {:ok, user} =
      Comma.Accounts.create_user(%{
        "email" => "openweb-#{SystemsRuntime.Proc.unique_integer([:positive])}@example.com"
      })

    user
  end

  defp write_closed_portrait(c, body) do
    op_key = "test:portrait:#{SystemsRuntime.Proc.unique_integer([:positive])}"
    {:ok, event} = AgentWorkspace.prepare_write(c.agent, CommaWeb.MemberPortrait.path(), body)
    {:ok, _} = AgentActor.commit_workspace_operation(c.agent, op_key, %{}, [event])
  end

  test "zero-source Dreamer discovers FGO Shanghai eve exhibition, isolates signal pool, bypasses Stage 1.5 LLM, and enforces read-page write gate",
       c do
    write_closed_portrait(
      c,
      """
      <!-- comma:portrait -->
      - 关于你 · 常驻地: 常驻上海 · 2026-10-01
      - 关于你 · 兴趣: 喜欢 Fate/Grand Order (FGO) 与艾蕾 · 2026-10-01 · source: persona · watch: term:FGO
      <!-- /comma:portrait -->
      """
    )

    eve_now = ~U[2026-12-30 11:49:00Z]
    exhibition_url = "https://events.example.com/shanghai/fgo-fes-2027"
    expected_item_key = Base.encode16(:crypto.hash(:sha256, exhibition_url), case: :lower)

    enqueued_parent = self()

    # Stage 1: pure read-only Dreamer runs for zero-source user.
    assert {:ok, {:recorded, item}} =
             ProactiveDreamer.run(c.ws, c.profile,
               now: eve_now,
               search_fn: fn _query ->
                 {:ok,
                  [
                    %{
                      "url" => exhibition_url,
                      "title" => "FGO 2027 元旦上海特展（12/31-1/3 免费预约）",
                      "text" => "2026年12月31日至2027年1月3日 上海静安大悦城北座3F 免费预约入场"
                    }
                  ]}
               end,
               select_fn: fn input ->
                 assert input["location"] =~ "上海"
                 assert input["localDate"] == "2026-12-30"

                 {:ok,
                  %{
                    "candidate" => %{
                      "url" => exhibition_url,
                      "title" => "FGO 2027 元旦上海特展",
                      "interest_term" => "FGO",
                      "moment_key" => "元旦特展",
                      "event_date" => "2026-12-31",
                      "event_end_date" => "2027-01-03",
                      "why_now" => "元旦假期前夜开放免费公众号预约，明起开展"
                    }
                  }}
               end,
               enqueue_check_fn: fn pid -> send(enqueued_parent, {:check_enqueued, pid}) end
             )

    assert_received {:check_enqueued, pid}
    assert pid == c.profile.id
    # CJK-only moment_key becomes stable non-empty ASCII slug.
    assert item["facts"]["momentKey"] =~ ~r/\Aweb_[0-9a-f]{10}\z/

    # Pool isolation invariants:
    # 1. retain_sources(profile_id, []) keeps internal:open_web intact.
    assert :ok = MemberSourceItems.retain_sources(c.profile.id, [])

    # 2. current/1, current_recent/2, and Notebook unscreened/source_health exclude unverified open_web.
    assert MemberSourceItems.current(c.profile.id) == []
    assert MemberSourceItems.current_recent(c.profile.id, 10) == []
    assert {:ok, notebook} = ProactiveNotebook.render_for(c.ws, c.user["id"])
    refute notebook =~ exhibition_url

    assert ProactiveNotebook.source_health([MemberSourceItems.discovery_state(c.profile.id)]) ==
             []

    # 3. pending/proactive_work DO see it, with baseline: false and SHA-256 item_key.
    assert {true, false} = MemberSourceItems.proactive_work(c.profile, eve_now)
    [pending_row] = MemberSourceItems.pending(c.profile.id, 10)
    assert pending_row.source_id == "internal:open_web"
    assert pending_row.item_key == expected_item_key
    assert pending_row.baseline == false

    # 4. Stage 1.5 Pipeline evaluates in pure Elixir with ZERO LLM calls.
    matter = ProactiveCheck.view(pending_row, DateTime.to_unix(eve_now, :millisecond))
    statements = CommaWeb.StandingMemoryAdapter.closed_portrait_statements(c.ws)
    portrait_terms = CommaWeb.MemberPortrait.targets(statements)["terms"]

    raising_ports = %{
      clock: %{
        now_ms: DateTime.to_unix(eve_now, :millisecond),
        monotonic_ms: fn -> 1_000 end
      },
      decide: fn _, _, _ -> raise "Stage 1.5 must not call Jev Decide LLM!" end,
      llm: fn _, _ -> raise "Stage 1.5 must not call Attention LLM!" end
    }

    {{_m, {:ok, {:handoff, handoff_item, _msg}}}, meta} =
      Pipeline.screen_one(
        matter,
        %{
          statements: statements,
          closed_statements: statements,
          timezone: "Asia/Shanghai",
          scope_rules: %{}
        },
        raising_ports,
        portrait_terms,
        false
      )

    assert meta.stage == :open_web_discovery
    assert handoff_item["assessment"]["moment"] == "delight"
    assert handoff_item["assessment"]["open_web"] == true
    assert handoff_item["assessment"]["event_date"] == "2026-12-31"
    assert handoff_item["assessment"]["event_end_date"] == "2027-01-03"

    # Reference binds web.read_pages on candidate URL, DirectHome forces Router, UnreadFallback rejects it.
    ref = Closure.reference(handoff_item)

    assert ref["read"] == %{
             "tool" => "web.read_pages",
             "arguments" => %{"urls" => [exhibition_url]}
           }

    assert ref["source_ref"] == expected_item_key

    assert {:router, :human_moment} =
             ProactiveDirectHome.delivery_mode(%{
               direct_code?: false,
               item: handoff_item,
               message: "FGO 展",
               evidence: %{},
               conversation: %{},
               current: nil,
               continues: nil,
               group_id: c.group,
               home: c.home,
               snapshot_tail_seq: 1
             })

    refute ProactiveUnreadFallback.eligible?(%{
             "automatic" => true,
             "account_id" => "internal:open_web",
             "pool" => "ordinary",
             "decision" => %{"decision" => "notify"},
             "state" => "active"
           })

    # 5. Stage 2 write-gate in CommaWeb.Proactive.act/2:
    # Present the handoff into Home MailInteraction, then attempt notify without web.read_pages.
    matter_key = MailInteraction.key("internal:open_web", expected_item_key)

    {:ok, _entry} =
      ConversationServer.mail_interaction(c.group, c.home, c.user["id"], c.agent, %{
        "action" => "present",
        "automatic" => true,
        "key" => matter_key,
        "request_id" => "check:open_web_1",
        "account_id" => "internal:open_web",
        "thread_id" => expected_item_key,
        "message_id" => "open_web",
        "subject" => "FGO 2027 元旦上海特展",
        "source_url" => exhibition_url,
        "read" => ref["read"],
        "text" => "FGO 2027 元旦上海特展",
        "pool" => "ordinary",
        "assessment" => handoff_item["assessment"]
      })

    handoff_origin = %{
      "provider" => "internal",
      "source_actor_type" => "system",
      "conversation_id" => c.home,
      "proactive_handoff" => true,
      "proactive_handoff_key" => matter_key,
      "proactive_handoff_generation" => 1
    }

    router_ctx =
      c.ctx
      |> Map.put(:role, "router")
      |> Map.put(:trusted_origins, [handoff_origin])
      |> Map.put(:source_message_ids, ["src_1"])

    # Unverified notify (empty activation_read_page_urls) -> deterministically rejected.
    assert {:error, :unverified_open_web_discovery} =
             Proactive.act(
               %{
                 "action" => "notify",
                 "key" => matter_key,
                 "generation" => 1,
                 "request_id" => "act:unverified:1"
               },
               Map.put(router_ctx, :activation_read_page_urls, [])
             )

    # Reading an unrelated host OR a different URL on the SAME host does NOT satisfy verification.
    assert {:error, :unverified_open_web_discovery} =
             Proactive.act(
               %{
                 "action" => "notify",
                 "key" => matter_key,
                 "generation" => 1,
                 "request_id" => "act:wrong_host:1"
               },
               Map.put(router_ctx, :activation_read_page_urls, [
                 "https://unrelated.example.org/page"
               ])
             )

    assert {:error, :unverified_open_web_discovery} =
             Proactive.act(
               %{
                 "action" => "notify",
                 "key" => matter_key,
                 "generation" => 1,
                 "request_id" => "act:same_host_other_url:1"
               },
               Map.put(router_ctx, :activation_read_page_urls, [
                 "https://events.example.com/shanghai/other-event"
               ])
             )

    # Notebook hides the presented pending open-web matter before notify.
    assert {:ok, notebook_presented} = ProactiveNotebook.render_for(c.ws, c.user["id"])
    refute notebook_presented =~ "FGO 2027 元旦上海特展"

    # Verified web.read_pages on exact candidate URL -> notify succeeds.
    assert {:ok, _} =
             Proactive.act(
               %{
                 "action" => "notify",
                 "key" => matter_key,
                 "generation" => 1,
                 "request_id" => "act:verified:1"
               },
               Map.put(router_ctx, :activation_read_page_urls, [exhibition_url])
             )

    # After verified notify, Notebook may show the notified open-web matter.
    assert {:ok, notebook_notified} = ProactiveNotebook.render_for(c.ws, c.user["id"])
    assert notebook_notified =~ "FGO 2027 元旦上海特展"

    # Reset deletes internal:open_web cleanly.
    assert :ok = MemberSourceItems.reset(c.profile.id)
    assert is_nil(MemberSourceItems.discovery_state(c.profile.id))
  end

  test "B1: Notebook hides unnotified internal:open_web across judged briefing, quiet, and snooze",
       c do
    url = "https://events.example.com/shanghai/hidden-open-web"
    digest = Base.encode16(:crypto.hash(:sha256, url), case: :lower)
    now = ~U[2026-12-30 11:49:00Z]

    {:ok, _} =
      MemberSourceItems.record_discovery(
        c.profile.id,
        [
          %{
            "source_id" => "internal:open_web",
            "toolkit" => "open_web",
            "app" => "Open Web",
            "url" => url,
            "title" => "Hidden Open Web Event",
            "excerpt" => "Should stay out of Notebook until notified",
            "relationship" => "open_web_discovery",
            "facts" => %{
              "eventDate" => "2027-01-05",
              "momentKey" => "hidden_ow",
              "interestTerm" => "FGO",
              "whyNow" => "Future candidate"
            }
          }
        ],
        %{"last_dream_at_ms" => DateTime.to_unix(now, :millisecond)},
        now
      )

    # Even if settled into judged as briefing/later, judged/2 and Notebook MUST hide it.
    [pending_row] = MemberSourceItems.pending(c.profile.id, 10)

    :ok =
      MemberSourceItems.settle(
        [pending_row],
        %{
          "outcome" => "briefing",
          "subject" => "Hidden Open Web Event",
          "reason" => "future",
          "at" => DateTime.to_unix(now, :millisecond)
        }
      )

    assert MemberSourceItems.judged(c.profile.id, 10) == []
    assert {:ok, nb_briefing} = ProactiveNotebook.render_for(c.ws, c.user["id"])
    refute nb_briefing =~ "Hidden Open Web Event"

    # Quiet and snooze MailInteraction entries on internal:open_web also stay hidden.
    key = MailInteraction.key("internal:open_web", digest)

    {:ok, _} =
      ConversationServer.mail_interaction(c.group, c.home, c.user["id"], c.agent, %{
        "action" => "present",
        "automatic" => true,
        "key" => key,
        "request_id" => "check:ow_hide",
        "account_id" => "internal:open_web",
        "thread_id" => digest,
        "message_id" => "open_web",
        "subject" => "Hidden Open Web Event",
        "source_url" => url,
        "text" => "Hidden Open Web Event",
        "pool" => "ordinary",
        "assessment" => %{"moment" => "delight", "open_web" => true}
      })

    handoff_origin = %{
      "provider" => "internal",
      "source_actor_type" => "system",
      "conversation_id" => c.home,
      "proactive_handoff" => true,
      "proactive_handoff_key" => key,
      "proactive_handoff_generation" => 1
    }

    router_ctx =
      c.ctx
      |> Map.put(:role, "router")
      |> Map.put(:trusted_origins, [handoff_origin])
      |> Map.put(:source_message_ids, ["src_h"])
      |> Map.put(:activation_read_page_urls, [])

    assert {:ok, _} =
             Proactive.act(
               %{
                 "action" => "snooze",
                 "key" => key,
                 "generation" => 1,
                 "run_at" => SystemsClock.system_time(:millisecond) + 3_600_000,
                 "request_id" => "act:ow_snooze:1"
               },
               router_ctx
             )

    assert {:ok, nb_snooze} = ProactiveNotebook.render_for(c.ws, c.user["id"])
    refute nb_snooze =~ "Hidden Open Web Event"

    # Separate quiet entry on internal:open_web also stays hidden alongside snoozed entry.
    quiet_url = "https://events.example.com/shanghai/hidden-open-web-quiet"
    quiet_digest = Base.encode16(:crypto.hash(:sha256, quiet_url), case: :lower)
    quiet_key = MailInteraction.key("internal:open_web", quiet_digest)

    {:ok, _} =
      ConversationServer.mail_interaction(c.group, c.home, c.user["id"], c.agent, %{
        "action" => "present",
        "automatic" => true,
        "key" => quiet_key,
        "request_id" => "check:ow_hide_quiet",
        "account_id" => "internal:open_web",
        "thread_id" => quiet_digest,
        "message_id" => "open_web",
        "subject" => "Hidden Open Web Quiet Event",
        "source_url" => quiet_url,
        "text" => "Hidden Open Web Quiet Event",
        "pool" => "ordinary",
        "assessment" => %{"moment" => "delight", "open_web" => true}
      })

    quiet_ctx =
      router_ctx
      |> Map.put(:trusted_origins, [
        Map.put(handoff_origin, "proactive_handoff_key", quiet_key)
      ])

    assert {:ok, _} =
             Proactive.act(
               %{
                 "action" => "quiet",
                 "key" => quiet_key,
                 "generation" => 1,
                 "reason" => "already_sold_out",
                 "request_id" => "act:ow_quiet:1"
               },
               quiet_ctx
             )

    assert {:ok, nb_quiet} = ProactiveNotebook.render_for(c.ws, c.user["id"])
    refute nb_quiet =~ "Hidden Open Web Event"
    refute nb_quiet =~ "Hidden Open Web Quiet Event"
  end

  test "B2: Dreamer crossing proactive reset generation writes zero rows and skips ProactiveCheck",
       c do
    write_closed_portrait(
      c,
      """
      <!-- comma:portrait -->
      - 关于你 · 常驻地: 上海 · 2026-10-01
      - 关于你 · 兴趣: 喜欢 FGO · 2026-10-01 · watch: term:FGO
      <!-- /comma:portrait -->
      """
    )

    now = ~U[2026-12-30 11:49:00Z]
    url = "https://events.example.com/shanghai/fgo-reset-race"
    enqueued_parent = self()

    assert {:ok, :stale_generation} =
             ProactiveDreamer.run(c.ws, c.profile,
               now: now,
               search_fn: fn _q ->
                 {:ok, [%{"url" => url, "title" => "FGO Reset Race", "text" => "12/31 开展"}]}
               end,
               select_fn: fn _input ->
                 # Simulate concurrent proactive reset advancing proactive_reset_generation.
                 :ok = MemberSourceItems.reset(c.profile.id)

                 {:ok,
                  %{
                    "candidate" => %{
                      "url" => url,
                      "title" => "FGO Reset Race",
                      "interest_term" => "FGO",
                      "moment_key" => "fgo_race",
                      "event_date" => "2026-12-31",
                      "why_now" => "明起开展"
                    }
                  }}
               end,
               enqueue_check_fn: fn pid -> send(enqueued_parent, {:check_enqueued, pid}) end
             )

    refute_received {:check_enqueued, _}
    assert MemberSourceItems.pending(c.profile.id, 10) == []
    assert is_nil(MemberSourceItems.discovery_state(c.profile.id))
  end

  test "B3: long 200-CJK whyNow and location preserve envelope facts across DB round-trip and Stage 1.5 routing",
       c do
    write_closed_portrait(
      c,
      """
      <!-- comma:portrait -->
      - 关于你 · 常驻地: #{String.duplicate("上海市静安区核心商圈", 6)} · 2026-10-01
      - 关于你 · 兴趣: 喜欢 FGO · 2026-10-01 · watch: term:FGO
      <!-- /comma:portrait -->
      """
    )

    now = ~U[2026-12-30 11:49:00Z]
    url = "https://events.example.com/shanghai/fgo-cjk-budget"
    long_why_now = String.duplicate("元旦假期前夜开放免费公众号预约并且限时开放现场互动展区与周边贩售", 8)
    assert byte_size(long_why_now) > 600

    assert {:ok, {:recorded, recorded_item}} =
             ProactiveDreamer.run(c.ws, c.profile,
               now: now,
               search_fn: fn _q ->
                 {:ok, [%{"url" => url, "title" => "FGO 长文案测试展", "text" => "12/31 开展"}]}
               end,
               select_fn: fn _input ->
                 {:ok,
                  %{
                    "candidate" => %{
                      "url" => url,
                      "title" => "FGO 长文案测试展",
                      "interest_term" => "FGO",
                      "moment_key" => "长文案展",
                      "event_date" => "2026-12-31",
                      "event_end_date" => "2027-01-03",
                      "why_now" => long_why_now
                    }
                  }}
               end,
               enqueue_check_fn: fn _pid -> :ok end
             )

    assert byte_size(Jason.encode!(recorded_item["facts"])) < 550
    [row] = MemberSourceItems.pending(c.profile.id, 10)
    assert row.facts["eventDate"] == "2026-12-31"
    assert row.facts["eventEndDate"] == "2027-01-03"
    assert row.facts["interestTerm"] == "FGO"

    assert is_binary(row.facts["momentKey"]) and
             row.facts["momentKey"] != ""

    matter = ProactiveCheck.view(row, DateTime.to_unix(now, :millisecond))
    statements = CommaWeb.StandingMemoryAdapter.closed_portrait_statements(c.ws)
    portrait_terms = CommaWeb.MemberPortrait.targets(statements)["terms"]

    raising_ports = %{
      clock: %{now_ms: DateTime.to_unix(now, :millisecond), monotonic_ms: fn -> 1_000 end},
      decide: fn _, _, _ -> raise "no decide LLM" end,
      llm: fn _, _ -> raise "no attention LLM" end
    }

    {{_m, {:ok, {:handoff, handoff, _msg}}}, %{stage: :open_web_discovery}} =
      Pipeline.screen_one(
        matter,
        %{
          statements: statements,
          closed_statements: statements,
          timezone: "Asia/Shanghai",
          scope_rules: %{}
        },
        raising_ports,
        portrait_terms,
        false
      )

    assert handoff["assessment"]["event_date"] == "2026-12-31"
    assert handoff["assessment"]["event_end_date"] == "2027-01-03"
  end

  test "B6/B7/B8: rejects inverted and >30d dates, preserves cooldown on search failure, keeps unselected URLs retryable, and drops withdrawn interests",
       c do
    now = ~U[2026-12-30 11:49:00Z]
    today = ~D[2026-12-30]
    tz = "Asia/Shanghai"

    # B6: Inverted date range and >30d horizon rejected by Dreamer & ProactiveMoment.
    interest = %{"kind" => "interest", "text" => "FGO", "watch" => ["term:FGO"]}
    url = "https://events.example.com/shanghai/fgo-dates"
    results = [%{"url" => url, "title" => "FGO Dates", "excerpt" => "Details"}]

    assert :none ==
             ProactiveDreamer.validate_candidate(
               %{
                 "candidate" => %{
                   "url" => url,
                   "title" => "FGO Inverted",
                   "interest_term" => "FGO",
                   "event_date" => "2027-01-05",
                   "event_end_date" => "2027-01-02",
                   "why_now" => "Inverted"
                 }
               },
               results,
               interest,
               "上海",
               today
             )

    assert :none ==
             ProactiveDreamer.validate_candidate(
               %{
                 "candidate" => %{
                   "url" => url,
                   "title" => "FGO Far Future",
                   "interest_term" => "FGO",
                   "event_date" => "2027-03-15",
                   "why_now" => "Too far away"
                 }
               },
               results,
               interest,
               "上海",
               today
             )

    matter = %{"toolkit" => "open_web", "matchedPortraitTerms" => ["FGO"]}

    assert :stale ==
             ProactiveMoment.classify_timing(
               "delight",
               matter,
               %{"eventDate" => "2027-01-05", "eventEndDate" => "2027-01-02"},
               now,
               tz
             )

    assert ProactiveMoment.expired?(
             %{
               "moment" => "delight",
               "event_date" => "2026-12-20",
               "event_end_date" => "2026-12-10"
             },
             DateTime.to_unix(now, :millisecond),
             tz
           )

    # B8: Interest without term: watch is skipped by Dreamer.
    write_closed_portrait(
      c,
      """
      <!-- comma:portrait -->
      - 关于你 · 兴趣: 偶尔看动漫 · 2026-10-01
      <!-- /comma:portrait -->
      """
    )

    assert {:ok, :no_interests} =
             ProactiveDreamer.run(c.ws, c.profile,
               now: now,
               search_fn: fn _q -> raise "must not search without term: watch" end
             )

    # Write a valid interest with term:FGO.
    write_closed_portrait(
      c,
      """
      <!-- comma:portrait -->
      - 关于你 · 常驻地: 上海 · 2026-10-01
      - 关于你 · 兴趣: 喜欢 FGO · 2026-10-01 · watch: term:FGO
      <!-- /comma:portrait -->
      """
    )

    # B7: Total search failure returns error WITHOUT consuming 24h cooldown.
    assert {:error, :search_unavailable} =
             ProactiveDreamer.run(c.ws, c.profile,
               now: now,
               search_fn: fn _q -> {:error, :timeout} end
             )

    assert is_nil(MemberSourceItems.discovery_state(c.profile.id))

    # B7: Unselected teaser URL is NOT burned into seen_url_hashes; once updated it can be selected.
    teaser_url = "https://events.example.com/shanghai/fgo-teaser"

    assert {:ok, :silent_filtered} =
             ProactiveDreamer.run(c.ws, c.profile,
               now: now,
               search_fn: fn _q ->
                 {:ok, [%{"url" => teaser_url, "title" => "FGO 预热页", "text" => "敬请期待"}]}
               end,
               select_fn: fn _input -> {:ok, %{"candidate" => nil}} end
             )

    state_after_teaser = MemberSourceItems.discovery_state(c.profile.id)
    assert state_after_teaser.bound["seen_url_hashes"] == []

    # 25 hours later, the same URL now has concrete dates and gets selected & recorded.
    later = DateTime.add(now, 25 * 3_600, :second)

    assert {:ok, {:recorded, _}} =
             ProactiveDreamer.run(c.ws, c.profile,
               now: later,
               search_fn: fn _q ->
                 {:ok, [%{"url" => teaser_url, "title" => "FGO 正式定档", "text" => "1/1 开展"}]}
               end,
               select_fn: fn _input ->
                 {:ok,
                  %{
                    "candidate" => %{
                      "url" => teaser_url,
                      "title" => "FGO 正式定档",
                      "interest_term" => "FGO",
                      "moment_key" => "fgo_confirmed",
                      "event_date" => "2027-01-01",
                      "why_now" => "已正式公布预约入口"
                    }
                  }}
               end,
               enqueue_check_fn: fn _pid -> :ok end
             )

    # B8: If the user withdraws FGO before Stage 2 screening, Pipeline drops it silently.
    [pending_row] = MemberSourceItems.pending(c.profile.id, 10)
    matter_pending = ProactiveCheck.view(pending_row, DateTime.to_unix(later, :millisecond))

    raising_ports = %{
      clock: %{now_ms: DateTime.to_unix(later, :millisecond), monotonic_ms: fn -> 1_000 end},
      decide: fn _, _, _ -> raise "no decide LLM" end,
      llm: fn _, _ -> raise "no attention LLM" end
    }

    {{_m, {:ok, {:settle_local, "briefing", dropped_assessment}}}, %{stage: :open_web_discovery}} =
      Pipeline.screen_one(
        matter_pending,
        %{
          statements: [%{"text" => "关于你 · 兴趣: 喜欢 FGO · 2026-10-01 · watch: term:FGO"}],
          closed_statements: [],
          timezone: tz,
          scope_rules: %{}
        },
        raising_ports,
        [],
        false
      )

    assert dropped_assessment["reason"] ==
             "open_web_discovery_dropped_ungrounded_or_missing_facts"

    # B8: mismatched interest_term returns :none (never silently rewrites to hd(terms)),
    # and >10 closed interest terms flow cleanly through Stage 1 & Stage 1.5 without 10-term cap truncation.
    assert :none ==
             ProactiveDreamer.validate_candidate(
               %{
                 "candidate" => %{
                   "url" => url,
                   "title" => "Wrong Term Event",
                   "interest_term" => "UnrelatedHobby",
                   "event_date" => "2027-01-01",
                   "why_now" => "Should reject mismatched term"
                 }
               },
               results,
               %{text: "FGO", terms: ["FGO"]},
               "上海",
               today
             )

    many_closed =
      for i <- 1..12 do
        %{"text" => "关于你 · 兴趣: 喜欢 Hobby#{i} · 2026-10-01 · watch: term:Hobby#{i}"}
      end

    assert length(CommaWeb.MemberPortrait.closed_discovery_interest_terms(many_closed)) == 12
    assert "Hobby12" in CommaWeb.MemberPortrait.closed_discovery_interest_terms(many_closed)

    # B4: fragment & uppercase host URL normalizes identically across record_discovery, Closure, and Proactive.act.
    frag_url = "HTTPS://EVENTS.EXAMPLE.COM/shanghai/fgo-frag#booking"
    canon_url = "https://events.example.com/shanghai/fgo-frag"
    canon_digest = Base.encode16(:crypto.hash(:sha256, canon_url), case: :lower)

    {:ok, _} =
      MemberSourceItems.record_discovery(
        c.profile.id,
        [
          %{
            "url" => frag_url,
            "title" => "FGO Fragment Event",
            "excerpt" => "12/31 开展",
            "facts" => %{
              "eventDate" => "2026-12-31",
              "momentKey" => "fgo_frag",
              "interestTerm" => "Hobby12",
              "whyNow" => "明日开展"
            }
          }
        ],
        %{},
        now
      )

    frag_row =
      c.profile.id
      |> MemberSourceItems.pending(20)
      |> Enum.find(&(&1.item_key == canon_digest))

    assert frag_row.url == canon_url
    frag_matter = ProactiveCheck.view(frag_row, DateTime.to_unix(now, :millisecond))

    {{_, {:ok, {:handoff, frag_handoff, _}}}, %{stage: :open_web_discovery}} =
      Pipeline.screen_one(
        frag_matter,
        %{closed_statements: many_closed, timezone: tz, scope_rules: %{}},
        raising_ports,
        [],
        false
      )

    frag_ref = Closure.reference(frag_handoff)
    assert frag_ref["source_ref"] == canon_digest
    assert frag_ref["read"]["arguments"]["urls"] == [canon_url]

    # B2: disabling automatic messages via Proactive.configure advances generation and purges virtual discovery.
    assert {:ok, %{"enabled" => false}} =
             Proactive.configure(c.user, %{}, c.group, %{
               "enabled" => false,
               "request_id" => "cfg:disable:b2"
             })

    reloaded_after_disable = Comma.Repo.reload!(c.profile)

    assert reloaded_after_disable.proactive_reset_generation >
             c.profile.proactive_reset_generation

    assert MemberSourceItems.pending(c.profile.id, 10) == []
  end

  test "ProactiveMoment handles multi-day ongoing exhibitions, 3-day open_web advance window, and past expiry" do
    tz = "Asia/Shanghai"
    now = ~U[2026-12-30 11:49:00Z]
    now_ms = DateTime.to_unix(now, :millisecond)

    matter = %{"toolkit" => "open_web", "matchedPortraitTerms" => ["FGO"]}

    # Ongoing multi-day exhibition (12/18..01/17) on 12/30 -> :now, not expired.
    ongoing_ans = %{
      "moment" => "delight",
      "momentKey" => "fgo_ongoing",
      "eventDate" => "2026-12-18",
      "eventEndDate" => "2027-01-17"
    }

    assert {:now, ~D[2026-12-18], nil} =
             ProactiveMoment.classify_timing("delight", matter, ongoing_ans, now, tz)

    applied =
      ProactiveMoment.apply_assessment(%{}, "delight", {:now, ~D[2026-12-18], nil}, ongoing_ans)

    refute ProactiveMoment.expired?(applied, now_ms, tz)

    # Eve-of-holiday bookable exhibition (12/31..01/03) on 12/30 -> :now (within 3-day lead).
    eve_ans = %{
      "moment" => "delight",
      "momentKey" => "fgo_eve",
      "eventDate" => "2026-12-31",
      "eventEndDate" => "2027-01-03"
    }

    assert {:now, ~D[2026-12-31], nil} =
             ProactiveMoment.classify_timing("delight", matter, eve_ans, now, tz)

    # Far future (10 days away) -> :future.
    far_ans = %{
      "moment" => "delight",
      "momentKey" => "fgo_far",
      "eventDate" => "2027-01-10",
      "eventEndDate" => "2027-01-12"
    }

    assert {:future, ~D[2027-01-10], nil} =
             ProactiveMoment.classify_timing("delight", matter, far_ans, now, tz)

    # Past exhibition (12/01..12/20) -> :stale and expired.
    past_ans = %{
      "moment" => "delight",
      "momentKey" => "fgo_past",
      "eventDate" => "2026-12-01",
      "eventEndDate" => "2026-12-20"
    }

    assert :stale = ProactiveMoment.classify_timing("delight", matter, past_ans, now, tz)

    assert ProactiveMoment.expired?(
             %{
               "moment" => "delight",
               "event_date" => "2026-12-01",
               "event_end_date" => "2026-12-20"
             },
             now_ms,
             tz
           )
  end

  test "Dreamer stays silent when 90% filter returns null and respects 24h cooldown and quiet act without web.read_pages",
       c do
    write_closed_portrait(
      c,
      """
      <!-- comma:portrait -->
      - 关于你 · 兴趣: 喜欢 FGO · 2026-10-01 · watch: term:FGO
      <!-- /comma:portrait -->
      """
    )

    now = ~U[2026-12-30 11:49:00Z]

    assert {:ok, :silent_filtered} =
             ProactiveDreamer.run(c.ws, c.profile,
               now: now,
               search_fn: fn _q ->
                 {:ok,
                  [
                    %{
                      "url" => "https://wiki.example.com/fgo-guide",
                      "title" => "Generic FGO Wiki",
                      "text" => "Old guide"
                    }
                  ]}
               end,
               select_fn: fn _input -> {:ok, %{"candidate" => nil}} end
             )

    assert MemberSourceItems.pending(c.profile.id, 10) == []

    # Second run within 24h hits cooldown without searching again.
    assert {:ok, :cooldown} =
             ProactiveDreamer.run(c.ws, c.profile,
               now: DateTime.add(now, 3_600, :second),
               search_fn: fn _q -> raise "should not search during cooldown" end
             )

    # quiet action on internal:open_web requires zero web.read_pages.
    url = "https://events.example.com/shanghai/fgo-soldout"
    digest = Base.encode16(:crypto.hash(:sha256, url), case: :lower)
    key = MailInteraction.key("internal:open_web", digest)

    {:ok, _} =
      ConversationServer.mail_interaction(c.group, c.home, c.user["id"], c.agent, %{
        "action" => "present",
        "automatic" => true,
        "key" => key,
        "request_id" => "check:open_web_quiet",
        "account_id" => "internal:open_web",
        "thread_id" => digest,
        "message_id" => "open_web",
        "subject" => "FGO Sold Out",
        "source_url" => url,
        "read" => %{"tool" => "web.read_pages", "arguments" => %{"urls" => [url]}},
        "text" => "FGO Sold Out",
        "pool" => "ordinary",
        "assessment" => %{"moment" => "delight", "open_web" => true}
      })

    handoff_origin = %{
      "provider" => "internal",
      "source_actor_type" => "system",
      "conversation_id" => c.home,
      "proactive_handoff" => true,
      "proactive_handoff_key" => key,
      "proactive_handoff_generation" => 1
    }

    router_ctx =
      c.ctx
      |> Map.put(:role, "router")
      |> Map.put(:trusted_origins, [handoff_origin])
      |> Map.put(:source_message_ids, ["src_q"])
      |> Map.put(:activation_read_page_urls, [])

    assert {:ok, _} =
             Proactive.act(
               %{
                 "action" => "quiet",
                 "key" => key,
                 "generation" => 1,
                 "reason" => "sold_out",
                 "request_id" => "act:quiet:1"
               },
               router_ctx
             )
  end

  test "Dreamer enforces strict personal standard owner and fail-closed privacy group lookup",
       c do
    write_closed_portrait(
      c,
      """
      ## 主人档案
      - 常驻城市：上海
      - 长期兴趣：FGO

      <!-- comma:portrait -->
      - 关于你 · 常驻地: 上海 · 2026-10-01 · source: facts
      - 关于你 · 兴趣: 喜欢 FGO · 2026-10-01 · source: facts · watch: term:FGO
      <!-- /comma:portrait -->
      """
    )

    now = ~U[2026-12-30 11:49:00Z]
    never_search = fn _q -> raise "ineligible workspace must not call search" end

    # Single-owner team workspace is rejected.
    team_ws = Map.put(c.ws, "kind", "team")

    assert {:ok, :ineligible} =
             ProactiveDreamer.run(team_ws, c.profile, now: now, search_fn: never_search)

    # Missing/unreadable Salix group fails closed rather than assuming non-privacy.
    missing_group_ws = Map.put(c.ws, "default_group_id", "grp1_999999999_999999999")

    assert {:ok, :ineligible} =
             ProactiveDreamer.run(missing_group_ws, c.profile, now: now, search_fn: never_search)

    # Privacy group is rejected.
    {:ok, orig_group} = Salix.Control.Groups.get(c.group)

    {:ok, _} =
      Salix.Control.Store.upsert_record(
        SalixStore.Keys.ctl_group(c.group),
        Map.put(orig_group, "project_kind", "privacy"),
        fn rec -> Map.put(rec, "project_kind", "privacy") end
      )

    try do
      assert {:ok, :ineligible} =
               ProactiveDreamer.run(c.ws, c.profile, now: now, search_fn: never_search)
    after
      _ =
        Salix.Control.Store.upsert_record(
          SalixStore.Keys.ctl_group(c.group),
          orig_group,
          fn _ -> orig_group end
        )
    end
  end

  test "Stage-2 preserves location across bound_facts and drops candidates whose city no longer matches closed portrait",
       c do
    now = ~U[2026-12-30 11:49:00Z]
    url = "https://events.example.com/shanghai/fgo-relocation"

    # Even with oversized whyNow AND oversized non-droppable payload forcing Map.take(@envelope_fact_keys),
    # bound_facts preserves `location` in envelope facts.
    {:ok, _} =
      MemberSourceItems.record_discovery(
        c.profile.id,
        [
          %{
            "url" => url,
            "title" => "FGO 上海线下展",
            "excerpt" => "12/31 开展",
            "facts" => %{
              "eventDate" => "2026-12-31",
              "momentKey" => "fgo_shanghai_reloc",
              "interestTerm" => "FGO",
              "whyNow" => String.duplicate("超长推荐理由", 400),
              "extraNonDroppableBlob" => String.duplicate("z", 6_000),
              "location" => "上海"
            }
          }
        ],
        %{},
        now
      )

    [pending_row] = MemberSourceItems.pending(c.profile.id, 10)
    assert pending_row.facts["location"] == "上海"
    refute Map.has_key?(pending_row.facts, "extraNonDroppableBlob")

    matter = ProactiveCheck.view(pending_row, DateTime.to_unix(now, :millisecond))

    raising_ports = %{
      clock: %{now_ms: DateTime.to_unix(now, :millisecond), monotonic_ms: fn -> 1_000 end},
      decide: fn _, _, _ -> raise "no decide LLM" end,
      llm: fn _, _ -> raise "no attention LLM" end
    }

    # Matching city ("上海市" matches "上海") -> handoff.
    same_city_closed = [
      %{"text" => "关于你 · 常驻地: 上海市 · 2026-12-30 · source: facts"},
      %{"text" => "关于你 · 兴趣: 喜欢 FGO · 2026-12-30 · source: facts · watch: term:FGO"}
    ]

    {{_, {:ok, {:handoff, _, _}}}, %{stage: :open_web_discovery}} =
      Pipeline.screen_one(
        matter,
        %{closed_statements: same_city_closed, timezone: "Asia/Shanghai", scope_rules: %{}},
        raising_ports,
        [],
        false
      )

    # Relocated city ("北京") -> dropped to briefing.
    relocated_closed = [
      %{"text" => "关于你 · 常驻地: 北京 · 2026-12-30 · source: facts"},
      %{"text" => "关于你 · 兴趣: 喜欢 FGO · 2026-12-30 · source: facts · watch: term:FGO"}
    ]

    {{_, {:ok, {:settle_local, "briefing", reloc_assessment}}}, %{stage: :open_web_discovery}} =
      Pipeline.screen_one(
        matter,
        %{closed_statements: relocated_closed, timezone: "Asia/Shanghai", scope_rules: %{}},
        raising_ports,
        [],
        false
      )

    assert reloc_assessment["reason"] == "open_web_discovery_dropped_ungrounded_or_missing_facts"

    # Deleted city -> dropped to briefing.
    deleted_city_closed = [
      %{"text" => "关于你 · 兴趣: 喜欢 FGO · 2026-12-30 · source: facts · watch: term:FGO"}
    ]

    {{_, {:ok, {:settle_local, "briefing", del_assessment}}}, %{stage: :open_web_discovery}} =
      Pipeline.screen_one(
        matter,
        %{closed_statements: deleted_city_closed, timezone: "Asia/Shanghai", scope_rules: %{}},
        raising_ports,
        [],
        false
      )

    assert del_assessment["reason"] == "open_web_discovery_dropped_ungrounded_or_missing_facts"

    # Excluded city -> dropped to briefing.
    excluded_city_closed = [
      %{"text" => "关于你 · 常驻地: 上海 · 2026-12-30 · source: facts"},
      %{"text" => "关于你 · 不归你: 已搬离上海 · 2026-12-30"},
      %{"text" => "关于你 · 兴趣: 喜欢 FGO · 2026-12-30 · source: facts · watch: term:FGO"}
    ]

    {{_, {:ok, {:settle_local, "briefing", excl_assessment}}}, %{stage: :open_web_discovery}} =
      Pipeline.screen_one(
        matter,
        %{closed_statements: excluded_city_closed, timezone: "Asia/Shanghai", scope_rules: %{}},
        raising_ports,
        [],
        false
      )

    assert excl_assessment["reason"] == "open_web_discovery_dropped_ungrounded_or_missing_facts"

    # Candidate without location still passes when closed portrait has a city (documented no-city semantics).
    no_city_matter = update_in(matter, ["facts"], &Map.delete(&1, "location"))

    {{_, {:ok, {:handoff, _, _}}}, %{stage: :open_web_discovery}} =
      Pipeline.screen_one(
        no_city_matter,
        %{closed_statements: relocated_closed, timezone: "Asia/Shanghai", scope_rules: %{}},
        raising_ports,
        [],
        false
      )
  end

  test "R1 P1-1 & P1-2: deleting or pausing outside facts immediately stops Dreamer and Stage-2 without waiting for refresh, and dirty closed entries never leak to search",
       c do
    now = ~U[2026-12-30 11:49:00Z]
    url = "https://events.example.com/shanghai/fgo-realtime"

    # 1. Start with active outside facts + matching closed `source: facts` entries, record a pending candidate.
    write_closed_portrait(
      c,
      """
      ## 主人档案
      - 常驻城市：上海
      - 长期兴趣：FGO

      <!-- comma:portrait -->
      - 关于你 · 常驻地: 上海 · 2026-12-30 · source: facts
      - 关于你 · 兴趣: 喜欢 FGO · 2026-12-30 · source: facts · watch: term:FGO
      <!-- /comma:portrait -->
      """
    )

    {:ok, _} =
      MemberSourceItems.record_discovery(
        c.profile.id,
        [
          %{
            "url" => url,
            "title" => "FGO 上海线下展",
            "excerpt" => "12/31 开展",
            "facts" => %{
              "eventDate" => "2026-12-31",
              "momentKey" => "fgo_realtime_withdraw",
              "interestTerm" => "FGO",
              "whyNow" => "明起开展",
              "location" => "上海"
            }
          }
        ],
        %{},
        now
      )

    # 2. User moves outside facts under a paused heading WITHOUT running MemberPortrait refresh yet.
    write_closed_portrait(
      c,
      """
      ### 主人档案（已暂停）
      - 常驻城市：上海
      - 长期兴趣：FGO

      <!-- comma:portrait -->
      - 关于你 · 常驻地: 上海 · 2026-12-30 · source: facts
      - 关于你 · 兴趣: 喜欢 FGO · 2026-12-30 · source: facts · watch: term:FGO
      <!-- /comma:portrait -->
      """
    )

    # Dreamer makes ZERO search calls immediately.
    assert {:ok, :no_interests} =
             ProactiveDreamer.run(c.ws, c.profile,
               now: now,
               bypass_cooldown: true,
               search_fn: fn _q -> raise "withdrawn outside facts must not call search_fn" end
             )

    # Stage-2 using StandingMemoryAdapter.closed_portrait_statements(ws) immediately drops the pending candidate.
    [pending_row] = MemberSourceItems.pending(c.profile.id, 10)
    matter = ProactiveCheck.view(pending_row, DateTime.to_unix(now, :millisecond))
    live_closed = CommaWeb.StandingMemoryAdapter.closed_portrait_statements(c.ws)

    raising_ports = %{
      clock: %{now_ms: DateTime.to_unix(now, :millisecond), monotonic_ms: fn -> 1_000 end},
      decide: fn _, _, _ -> raise "no decide LLM" end,
      llm: fn _, _ -> raise "no attention LLM" end
    }

    {{_, {:ok, {:settle_local, "briefing", dropped}}}, %{stage: :open_web_discovery}} =
      Pipeline.screen_one(
        matter,
        %{closed_statements: live_closed, timezone: "Asia/Shanghai", scope_rules: %{}},
        raising_ports,
        [],
        false
      )

    assert dropped["reason"] == "open_web_discovery_dropped_ungrounded_or_missing_facts"

    # 3. Text-only exclusion without watch blocks FGO consistently at discovery read boundary.
    write_closed_portrait(
      c,
      """
      <!-- comma:portrait -->
      - 关于你 · 不归你: 不要再推 FGO · 2026-12-30
      - 关于你 · 兴趣: 喜欢 FGO · 2026-12-30 · watch: term:FGO
      <!-- /comma:portrait -->
      """
    )

    assert {:ok, :no_interests} =
             ProactiveDreamer.run(c.ws, c.profile,
               now: now,
               bypass_cooldown: true,
               search_fn: fn _q -> raise "text-excluded FGO must not call search_fn" end
             )

    # 4. Legacy/hand-edited closed portrait with email watch & street location never leaks PII to search_fn.
    write_closed_portrait(
      c,
      """
      <!-- comma:portrait -->
      - 关于你 · 常驻地: 上海市漕溪北路88号 · 2026-10-01
      - 关于你 · 兴趣: 联系与爱好 · 2026-10-01 · watch: term:owner@example.com, term:sk-test-abcdefghijklmnop, term:FGO
      <!-- /comma:portrait -->
      """
    )

    captured_queries = Agent.start_link(fn -> [] end) |> elem(1)

    assert {:ok, :silent_no_results} =
             ProactiveDreamer.run(c.ws, c.profile,
               now: now,
               bypass_cooldown: true,
               search_fn: fn query ->
                 Agent.update(captured_queries, &[query | &1])
                 {:ok, []}
               end
             )

    queries = Agent.get(captured_queries, & &1)
    assert queries != []
    assert Enum.all?(queries, &(&1 =~ "FGO"))
    refute Enum.any?(queries, &(&1 =~ "owner@example.com"))
    refute Enum.any?(queries, &(&1 =~ "sk-test"))
    refute Enum.any?(queries, &(&1 =~ "漕溪北路"))
  end

  test "R2 P1-1, P1-3, P1-4: truncated outside facts fail closed for Dreamer/Stage-2/Gmail, short exclusion blocks longer interest, and dot-phones/addresses stay out of Exa queries",
       c do
    now = ~U[2026-12-30 11:49:00Z]
    url = "https://events.example.com/shanghai/fgo-trunc"

    # 1. Record a pending FGO/Shanghai open-web candidate.
    {:ok, _} =
      MemberSourceItems.record_discovery(
        c.profile.id,
        [
          %{
            "url" => url,
            "title" => "FGO 上海线下展",
            "excerpt" => "12/31 开展",
            "facts" => %{
              "eventDate" => "2026-12-31",
              "momentKey" => "fgo_trunc_failclosed",
              "interestTerm" => "FGO",
              "whyNow" => "明起开展",
              "location" => "上海"
            }
          }
        ],
        %{},
        now
      )

    # 2. Prepend 16,384 ASCII bytes pushing outside facts over budget, with FGO and 上海 deleted.
    #    Keep Switch 2 visible BEFORE the 16 KiB line to verify confirmed visible entries still work.
    write_closed_portrait(
      c,
      """
      ## 现行爱好
      - Switch 2
      #{String.duplicate("x", 16_384)}

      <!-- comma:portrait -->
      - 关于你 · 常驻地: 上海 · 2026-12-30 · source: facts
      - 关于你 · 兴趣: 喜欢 FGO · 2026-12-30 · source: facts · watch: term:FGO
      - 关于你 · 兴趣: 关注 Switch 2 · 2026-12-30 · source: facts · watch: term:Switch 2
      <!-- /comma:portrait -->
      """
    )

    # Gmail targets path (`MemberPortrait.statements/1 |> MemberPortrait.targets/1`) drops unconfirmed FGO, keeps visible Switch 2.
    gmail_targets =
      c.ws |> CommaWeb.MemberPortrait.statements() |> CommaWeb.MemberPortrait.targets()

    refute "FGO" in gmail_targets["interest_terms"]
    refute "FGO" in gmail_targets["terms"]
    assert "Switch 2" in gmail_targets["interest_terms"]

    # Dreamer queries ONLY confirmed visible Switch 2 and NEVER FGO or 上海.
    {:ok, captured_trunc} = Agent.start_link(fn -> [] end)

    assert {:ok, :silent_no_results} =
             ProactiveDreamer.run(c.ws, c.profile,
               now: now,
               bypass_cooldown: true,
               search_fn: fn query ->
                 Agent.update(captured_trunc, &[query | &1])
                 {:ok, []}
               end
             )

    trunc_queries = Agent.get(captured_trunc, & &1)
    assert trunc_queries != []
    assert Enum.all?(trunc_queries, &(&1 =~ "Switch 2"))
    refute Enum.any?(trunc_queries, &(&1 =~ "FGO"))
    refute Enum.any?(trunc_queries, &(&1 =~ "上海"))

    # Stage-2 drops pending FGO/上海 candidate to briefing when outside facts truncated without confirming FGO/上海.
    [pending_row] = MemberSourceItems.pending(c.profile.id, 10)
    matter = ProactiveCheck.view(pending_row, DateTime.to_unix(now, :millisecond))
    live_closed = CommaWeb.StandingMemoryAdapter.closed_portrait_statements(c.ws)

    raising_ports = %{
      clock: %{now_ms: DateTime.to_unix(now, :millisecond), monotonic_ms: fn -> 1_000 end},
      decide: fn _, _, _ -> raise "no decide LLM" end,
      llm: fn _, _ -> raise "no attention LLM" end
    }

    {{_, {:ok, {:settle_local, "briefing", trunc_dropped}}}, %{stage: :open_web_discovery}} =
      Pipeline.screen_one(
        matter,
        %{closed_statements: live_closed, timezone: "Asia/Shanghai", scope_rules: %{}},
        raising_ports,
        [],
        false
      )

    assert trunc_dropped["reason"] == "open_web_discovery_dropped_ungrounded_or_missing_facts"

    # 3. P1-3 + P2-1: Short exclusion "FGO" (no watch) blocks longer interest "喜欢 FGO 日服" in Dreamer & Stage-2.
    #    Remove location from fgo_jp_matter and prove Stage-2 passes WITHOUT exclusion before asserting exclusion rejects it.
    fgo_jp_matter =
      matter
      |> put_in(["facts", "interestTerm"], "FGO 日服")
      |> update_in(["facts"], &Map.delete(&1, "location"))

    write_closed_portrait(
      c,
      """
      <!-- comma:portrait -->
      - 关于你 · 兴趣: 喜欢 FGO 日服 · 2026-12-30 · watch: term:FGO 日服
      <!-- /comma:portrait -->
      """
    )

    assert {{_, {:ok, {:handoff, _, _}}}, %{stage: :open_web_discovery}} =
             Pipeline.screen_one(
               fgo_jp_matter,
               %{
                 closed_statements:
                   CommaWeb.StandingMemoryAdapter.closed_portrait_statements(c.ws),
                 timezone: "Asia/Shanghai",
                 scope_rules: %{}
               },
               raising_ports,
               [],
               false
             )

    write_closed_portrait(
      c,
      """
      <!-- comma:portrait -->
      - 关于你 · 不归你: FGO · 2026-12-30
      - 关于你 · 兴趣: 喜欢 FGO 日服 · 2026-12-30 · watch: term:FGO 日服
      <!-- /comma:portrait -->
      """
    )

    assert {:ok, :no_interests} =
             ProactiveDreamer.run(c.ws, c.profile,
               now: now,
               bypass_cooldown: true,
               search_fn: fn _q -> raise "short exclusion FGO must block FGO 日服" end
             )

    {{_, {:ok, {:settle_local, "briefing", short_exc_dropped}}}, %{stage: :open_web_discovery}} =
      Pipeline.screen_one(
        fgo_jp_matter,
        %{
          closed_statements: CommaWeb.StandingMemoryAdapter.closed_portrait_statements(c.ws),
          timezone: "Asia/Shanghai",
          scope_rules: %{}
        },
        raising_ports,
        [],
        false
      )

    assert short_exc_dropped["reason"] == "open_web_discovery_dropped_ungrounded_or_missing_facts"

    # 4. P1-4 + R3 P1-2: Dot-separated phones & Ct/Way/Chinese-numeral addresses (incl. 中山路八十八号院 location) never reach search_fn.
    write_closed_portrait(
      c,
      """
      <!-- comma:portrait -->
      - 关于你 · 常驻地: St. Louis · 2026-10-01
      - 关于你 · 兴趣: 混合项 · 2026-10-01 · watch: term:Tel 202.555.0123, term:123 Main Ct, term:123 Maple Way, term:中山路八十八号, term:FGO
      <!-- /comma:portrait -->
      """
    )

    {:ok, captured_p14} = Agent.start_link(fn -> [] end)

    assert {:ok, :silent_no_results} =
             ProactiveDreamer.run(c.ws, c.profile,
               now: now,
               bypass_cooldown: true,
               search_fn: fn query ->
                 Agent.update(captured_p14, &[query | &1])
                 {:ok, []}
               end
             )

    p14_queries = Agent.get(captured_p14, & &1)
    assert p14_queries != []
    assert Enum.all?(p14_queries, &(&1 =~ "FGO" and &1 =~ "St. Louis"))

    for leak <- ["202.555.0123", "123 Main Ct", "123 Maple Way", "中山路八十八号"] do
      refute Enum.any?(p14_queries, &(&1 =~ leak))
    end

    # Legacy closed location "中山路八十八号院" is stripped while FGO still searches cleanly.
    write_closed_portrait(
      c,
      """
      <!-- comma:portrait -->
      - 关于你 · 常驻地: 中山路八十八号院 · 2026-10-01
      - 关于你 · 兴趣: 喜欢 FGO · 2026-10-01 · watch: term:FGO
      <!-- /comma:portrait -->
      """
    )

    {:ok, captured_addr_loc} = Agent.start_link(fn -> [] end)

    assert {:ok, :silent_no_results} =
             ProactiveDreamer.run(c.ws, c.profile,
               now: now,
               bypass_cooldown: true,
               search_fn: fn query ->
                 Agent.update(captured_addr_loc, &[query | &1])
                 {:ok, []}
               end
             )

    addr_loc_queries = Agent.get(captured_addr_loc, & &1)
    assert addr_loc_queries != []
    assert Enum.all?(addr_loc_queries, &(&1 =~ "FGO"))
    refute Enum.any?(addr_loc_queries, &(&1 =~ "中山路八十八号院"))

    # 5. R3 P1-1: merged facts("FGO")+persona("Switch 2") never escapes source: "facts" revocation.
    merged_input = %{
      "facts" => ["[主人档案] 喜欢 FGO"],
      "factsChecked" => true,
      "persona" => [%{"text" => "喜欢 Switch 2"}],
      "personaChecked" => true,
      "previous" => []
    }

    assert {:ok, []} =
             CommaWeb.MemberPortrait.build(
               %{
                 "entries" => [
                   %{
                     "kind" => "interest",
                     "text" => "喜欢 FGO 和 Switch 2",
                     "evidence" => ["facts", "persona"],
                     "watch" => ["term:FGO", "term:Switch 2"]
                   }
                 ]
               },
               merged_input,
               ~D[2026-12-30]
             )

    assert {:ok, [merged_entry]} =
             CommaWeb.MemberPortrait.build(
               %{
                 "entries" => [
                   %{
                     "kind" => "interest",
                     "text" => "个人游戏兴趣",
                     "evidence" => ["facts", "persona"],
                     "watch" => ["term:FGO", "term:Switch 2"]
                   }
                 ]
               },
               merged_input,
               ~D[2026-12-30]
             )

    assert merged_entry["source"] == "facts"
    assert merged_entry["watch"] == ["term:FGO"]

    rendered_merged =
      CommaWeb.MemberPortrait.render_note("## 主人档案\n- 喜欢 FGO\n", [merged_entry], "zh-CN")

    write_closed_portrait(c, String.replace(rendered_merged, "- 喜欢 FGO\n", ""))

    assert {:ok, :no_interests} =
             ProactiveDreamer.run(c.ws, c.profile,
               now: now,
               bypass_cooldown: true,
               search_fn: fn _q -> raise "deleted merged facts FGO must not call search_fn" end
             )

    merged_gmail =
      c.ws |> CommaWeb.MemberPortrait.statements() |> CommaWeb.MemberPortrait.targets()

    refute "FGO" in merged_gmail["interest_terms"]
    refute "FGO" in merged_gmail["terms"]

    fgo_no_loc_matter = update_in(matter, ["facts"], &Map.delete(&1, "location"))

    {{_, {:ok, {:settle_local, "briefing", merged_dropped}}}, %{stage: :open_web_discovery}} =
      Pipeline.screen_one(
        fgo_no_loc_matter,
        %{
          closed_statements: CommaWeb.StandingMemoryAdapter.closed_portrait_statements(c.ws),
          timezone: "Asia/Shanghai",
          scope_rules: %{}
        },
        raising_ports,
        [],
        false
      )

    assert merged_dropped["reason"] == "open_web_discovery_dropped_ungrounded_or_missing_facts"
  end
end
