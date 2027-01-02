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

  defp default_plan_fn(input) do
    terms = get_in(input, ["anchor", "terms"]) || []

    q =
      Enum.reject([List.first(terms), input["location"], "update"], &(&1 in [nil, ""]))
      |> Enum.join(" ")

    {:ok, %{"queries" => [q]}}
  end

  defp default_read_fn(urls, _timeout_ms) do
    {:ok, Enum.map(urls, &%{"url" => &1, "text" => "Verified primary page evidence for #{&1}"})}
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
               plan_fn: &default_plan_fn/1,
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
               read_fn: &default_read_fn/2,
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
    url = "https://events.example.com/shanghai/fgo-gen-race"
    enqueued_parent = self()

    assert {:ok, :stale_generation} =
             ProactiveDreamer.run(c.ws, c.profile,
               now: now,
               plan_fn: &default_plan_fn/1,
               search_fn: fn _q ->
                 {:ok, [%{"url" => url, "title" => "FGO Reset Race", "text" => "12/31 开展"}]}
               end,
               read_fn: &default_read_fn/2,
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
               plan_fn: &default_plan_fn/1,
               search_fn: fn _q ->
                 {:ok, [%{"url" => url, "title" => "FGO 长文案测试展", "text" => "12/31 开展"}]}
               end,
               read_fn: &default_read_fn/2,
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
               plan_fn: &default_plan_fn/1,
               search_fn: fn _q -> {:error, :timeout} end
             )

    assert is_nil(MemberSourceItems.discovery_state(c.profile.id))

    # B7: Unselected teaser URL is NOT burned into seen_fact_fps; once updated it can be selected.
    teaser_url = "https://events.example.com/shanghai/fgo-teaser"

    assert {:ok, :silent_filtered} =
             ProactiveDreamer.run(c.ws, c.profile,
               now: now,
               plan_fn: &default_plan_fn/1,
               search_fn: fn _q ->
                 {:ok, [%{"url" => teaser_url, "title" => "FGO 预热页", "text" => "敬请期待"}]}
               end,
               read_fn: &default_read_fn/2,
               select_fn: fn _input -> {:ok, %{"candidate" => nil}} end
             )

    state_after_teaser = MemberSourceItems.discovery_state(c.profile.id)
    assert state_after_teaser.bound["seen_fact_fps"] == []

    # 25 hours later, the same URL now has concrete dates and gets selected & recorded.
    later = DateTime.add(now, 25 * 3_600, :second)

    assert {:ok, {:recorded, _}} =
             ProactiveDreamer.run(c.ws, c.profile,
               now: later,
               plan_fn: &default_plan_fn/1,
               search_fn: fn _q ->
                 {:ok, [%{"url" => teaser_url, "title" => "FGO 正式定档", "text" => "1/1 开展"}]}
               end,
               read_fn: &default_read_fn/2,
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
               plan_fn: &default_plan_fn/1,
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
               read_fn: &default_read_fn/2,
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
               plan_fn: &default_plan_fn/1,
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
               plan_fn: &default_plan_fn/1,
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
               plan_fn: &default_plan_fn/1,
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
               plan_fn: &default_plan_fn/1,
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

  test "PR-2 v2: exclusion subject stripping keeps topic blocks while sparing unrelated matter-level sentences",
       _c do
    statements = [
      %{"text" => "关于你 · 不归你: 不要再推 FGO。 · 2026-12-30"},
      %{"text" => "关于你 · 不归你: Cobalt · 2026-12-30"},
      %{"text" => "关于你 · 不归你: HackerNews · 2026-12-30"},
      %{"text" => "关于你 · 不归你: 已搬离 Newport News · 2026-12-30"},
      %{"text" => "关于你 · 不归你: AcmeApp iOS 历史提交问题已处理 · 2026-12-30"},
      %{"text" => "关于你 · 常驻地: 常驻 Newport News · 2026-12-30"},
      %{"text" => "关于你 · 兴趣: 喜欢 FGO 日服 · 2026-12-30 · watch: term:FGO 日服"},
      %{"text" => "关于你 · 兴趣: 喜欢 Cobalt 日服 · 2026-12-30 · watch: term:Cobalt 日服"},
      %{"text" => "关于你 · 兴趣: 喜欢 HackerNews · 2026-12-30 · watch: term:HackerNews"},
      %{"text" => "关于你 · 兴趣: 喜欢 Hacker · 2026-12-30 · watch: term:Hacker"},
      %{"text" => "关于你 · 进行中: 推进 AcmeApp 版本迭代 · 2026-12-30 · watch: term:AcmeApp"}
    ]

    anchor_terms = CommaWeb.MemberPortrait.closed_discovery_anchor_terms(statements)
    refute "FGO 日服" in anchor_terms
    refute "Cobalt 日服" in anchor_terms
    refute "HackerNews" in anchor_terms
    assert "Hacker" in anchor_terms
    assert "AcmeApp" in anchor_terms
    assert is_nil(CommaWeb.MemberPortrait.closed_discovery_location(statements))
  end

  test "PR-2 v2: zero-interest user with ongoing/duty or active owner Loop unlocks discovery while skipping private/proactive Loops",
       c do
    now = ~U[2026-12-30 11:49:00Z]
    owner_principal = SalixAgent.Principal.encode!({:comma_user, c.user["id"]})

    # 1. Ongoing portrait anchor (0 interests) unlocks discovery_anchors and Dreamer.
    write_closed_portrait(
      c,
      """
      <!-- comma:portrait -->
      - 关于你 · 进行中: 推进 AcmeApp 版本发布 · 2026-12-30 · watch: term:AcmeApp
      <!-- /comma:portrait -->
      """
    )

    assert CommaWeb.StandingMemoryAdapter.has_discovery_anchors?(c.ws)

    assert [%{kind: "ongoing", terms: ["AcmeApp"], context: "推进 AcmeApp 版本发布"}] =
             CommaWeb.StandingMemoryAdapter.discovery_anchors(c.ws)

    # 2. Clear portrait completely -> add active owner Loops (clean + private + proactive + paused).
    write_closed_portrait(c, "<!-- comma:portrait -->\n<!-- /comma:portrait -->\n")
    refute CommaWeb.StandingMemoryAdapter.has_discovery_anchors?(c.ws)

    create_loop = fn name, extra ->
      base = %{
        "id" => "loop-#{SystemsRuntime.Proc.unique_integer([:positive])}",
        "tenant_id" => c.ws["salix_tenant_id"],
        "group_id" => c.group,
        "agent_id" => c.agent,
        "session_id" => c.ctx.session_id,
        "name" => name,
        "trigger" => %{"type" => "interval"},
        "status" => "active",
        "elf_sha256" => String.duplicate("a", 64),
        "elf_path" => "/loops/test.elf",
        "config" => %{},
        "ifc" => %{"creator" => owner_principal},
        "created_at" => DateTime.to_unix(now, :millisecond)
      }

      {:ok, _} = SalixStore.Loops.create(Map.merge(base, extra))
    end

    # Clean owner Loop -> admitted.
    create_loop.("Nimbus App Store 评论监控", %{})

    # Private Loops (email, Unix/Unicode/quoted paths, tilde path, Windows path, credential) -> skipped entirely.
    create_loop.("alice@example.com AcmeApp monitor", %{})
    create_loop.("/Users/alice/work/SecretProj watcher", %{})
    create_loop.("Nimbus /tmp/client-alpha/notes", %{})
    create_loop.("Nimbus /Users/小明/文档", %{})
    create_loop.("Nimbus \"/Users/alice/work\"", %{})
    create_loop.("Nimbus /Users/alice/项目/notes", %{})
    create_loop.("~/notes/PrivateDoc tracker", %{})
    create_loop.("C:\\Users\\alice\\HiddenProj sync", %{})
    create_loop.("sk-proj-abcdefghijklmnop123456 TokenProj monitor", %{})

    # Loop with repo: reference -> repo:org/PrivateProject stripped before topic_terms and context.
    create_loop.("Cobalt repo:org/PrivateProject", %{})

    # Loop ownership negative cases: foreign creator, and owner creator bound to foreign Task requester -> skipped.
    other_principal = SalixAgent.Principal.encode!({:comma_user, "other-user-999"})
    create_loop.("ForeignOwnerApp monitor", %{"ifc" => %{"creator" => other_principal}})

    worker_id = c.ws["worker_agent_id"] || SalixStore.Ids.new_agent_id(c.group)
    foreign_task_id = SalixStore.Ids.new_conversation_id()
    now_ms = DateTime.to_unix(now, :millisecond)

    {:ok, _} =
      ConversationServer.create_task(c.group, foreign_task_id, %{
        "conversation" => %{
          "conversation_id" => foreign_task_id,
          "group_id" => c.group,
          "kind" => "agent_task",
          "title" => "Foreign requester task",
          "status" => "active",
          "task_worker_agent_id" => worker_id,
          "created_by_agent_id" => c.agent,
          "source_refs" => %{"ifc_requester" => other_principal},
          "created_at" => now_ms,
          "updated_at" => now_ms,
          "participants" => [
            %{
              "actor_type" => "agent",
              "agent_id" => c.agent,
              "role_label" => "router",
              "state" => "active",
              "payload" => %{"session_id" => SalixStore.Ids.new_session_id()},
              "notification_filter" => %{"messages" => "all", "statuses" => "all"},
              "joined_at" => now_ms,
              "updated_at" => now_ms
            },
            %{
              "actor_type" => "agent",
              "agent_id" => worker_id,
              "role_label" => "worker",
              "state" => "active",
              "payload" => %{"session_id" => SalixStore.Ids.new_session_id()},
              "notification_filter" => %{"messages" => "none", "statuses" => "none"},
              "joined_at" => now_ms,
              "updated_at" => now_ms
            }
          ]
        },
        "worker_agent_id" => worker_id
      })

    create_loop.("ForeignTaskApp monitor", %{"task_conversation_id" => foreign_task_id})
    # Internal proactive Loop and paused Loop -> skipped.
    create_loop.("InternalWatch monitor", %{"config" => %{"comma_proactive" => %{}}})
    create_loop.("PausedProj monitor", %{"status" => "paused"})

    anchors = CommaWeb.StandingMemoryAdapter.discovery_anchors(c.ws)
    assert CommaWeb.StandingMemoryAdapter.has_discovery_anchors?(c.ws)

    assert Enum.sort_by(anchors, & &1.terms) == [
             %{kind: "loop", terms: ["Cobalt"], context: "Cobalt"},
             %{kind: "loop", terms: ["Nimbus"], context: "Nimbus App Store 评论监控"}
           ]

    # Dreamer explores Loop anchor and strips private/credentialed/overlong-tail planned queries before search.
    nimbus_url = "https://apps.apple.com/us/app/nimbus/id999001"
    cn_url = "https://apps.apple.com/cn/app/nimbus/id999001"
    {:ok, seen_queries} = Agent.start_link(fn -> [] end)

    assert {:ok, {:recorded, item}} =
             ProactiveDreamer.run(c.ws, c.profile,
               now: now,
               plan_fn: fn input ->
                 assert input["anchor"]["kind"] == "loop"
                 assert input["anchor"]["terms"] in [["Nimbus"], ["Cobalt"]]
                 assert is_binary(input["anchor"]["context"])

                 {:ok,
                  %{
                    "queries" => [
                      "alice@example.com Nimbus",
                      "/Users/alice/Nimbus",
                      "Nimbus /Users/小明/文档",
                      "Nimbus \"/Users/alice/work\"",
                      "Nimbus /Users/alice/项目/notes",
                      "Nimbus repo:org/PrivateProject",
                      "Nimbus " <> String.duplicate("x", 190) <> " /tmp/client-alpha/notes",
                      "Nimbus App Store pricing"
                    ]
                  }}
               end,
               search_fn: fn q ->
                 Agent.update(seen_queries, &[q | &1])

                 {:ok,
                  [
                    %{"url" => nimbus_url, "title" => "Nimbus US", "text" => "US pricing"},
                    %{"url" => cn_url, "title" => "Nimbus CN", "text" => "CN pricing"}
                  ]}
               end,
               read_fn: fn _urls, _timeout ->
                 # Return in reverse order + include an empty-text entry to prove canonical URL matching.
                 {:ok,
                  [
                    %{"url" => cn_url, "text" => "CN store lists ¥68/yr"},
                    %{"url" => nimbus_url, "text" => "US store lists $3.99/yr"},
                    %{"url" => "https://other.example.com/ignored", "text" => "Unrelated"}
                  ]}
               end,
               select_fn: fn input ->
                 by_url = Map.new(input["candidates"], &{&1["url"], &1["pageText"]})
                 assert by_url[nimbus_url] =~ "$3.99/yr"
                 assert by_url[cn_url] =~ "¥68/yr"
                 assert map_size(by_url) == 2

                 {:ok,
                  %{
                    "candidate" => %{
                      "url" => nimbus_url,
                      "title" => "Nimbus 美区与国区订阅定价差异",
                      "interest_term" => hd(input["anchor"]["terms"]),
                      "moment_key" => "nimbus:cn-us-price-mismatch",
                      "event_date" => nil,
                      "supporting_urls" => [cn_url, "http://127.0.0.1/blocked"],
                      "why_now" => "美区与国区年费定价比显著倒挂"
                    }
                  }}
               end,
               enqueue_check_fn: fn _pid -> :ok end
             )

    assert Agent.get(seen_queries, & &1) == ["Nimbus App Store pricing"]
    refute Map.has_key?(item["facts"], "eventDate")
    assert item["facts"]["supportingUrls"] == [cn_url]

    # Pipeline passes undated blind-spot discovery through native ProactiveMoment fresh_arrival? -> handoff.
    [pending_row] = MemberSourceItems.pending(c.profile.id, 10)
    matter = ProactiveCheck.view(pending_row, DateTime.to_unix(now, :millisecond))

    raising_ports = %{
      clock: %{now_ms: DateTime.to_unix(now, :millisecond), monotonic_ms: fn -> 1_000 end},
      decide: fn _, _, _ -> raise "no decide LLM" end,
      llm: fn _, _ -> raise "no attention LLM" end
    }

    {{_, {:ok, {:handoff, handoff, _}}}, %{stage: :open_web_discovery}} =
      Pipeline.screen_one(
        matter,
        %{
          closed_statements: [],
          discovery_anchors: anchors,
          timezone: "Asia/Shanghai",
          scope_rules: %{}
        },
        raising_ports,
        [],
        false
      )

    assert handoff["assessment"]["moment"] == "delight"
    assert handoff["assessment"]["open_web"] == true

    # Closure binds primary + up to 2 valid supportingUrls in read.arguments.urls while locking source_ref to primary.
    ref = Closure.reference(handoff)
    assert ref["source_ref"] == Base.encode16(:crypto.hash(:sha256, nimbus_url), case: :lower)
    assert ref["read"]["arguments"]["urls"] == [nimbus_url, cn_url]
    assert ref["live_read"]["arguments"]["urls"] == [nimbus_url, cn_url]

    # Illegal/non-string eventDate & eventEndDate (false, "", 123) are rejected (never downgraded to immediate).
    for bad <- [
          %{"event_date" => "not-a-date"},
          %{"event_date" => false},
          %{"event_date" => ""},
          %{"event_date" => "2026-12-31", "event_end_date" => 123},
          %{"event_date" => "2026-12-31", "event_end_date" => false},
          %{"event_date" => "2026-12-31", "event_end_date" => ""}
        ] do
      assert :none ==
               ProactiveDreamer.validate_candidate(
                 %{
                   "candidate" =>
                     Map.merge(
                       %{
                         "url" => nimbus_url,
                         "title" => "Bad Date",
                         "interest_term" => "Nimbus",
                         "why_now" => "Invalid"
                       },
                       bad
                     )
                 },
                 [%{"url" => nimbus_url, "title" => "Nimbus US", "excerpt" => "x"}],
                 %{kind: "loop", terms: ["Nimbus"]},
                 nil,
                 ~D[2026-12-30]
               )
    end

    for bad_facts <- [
          %{"eventDate" => "not-a-date"},
          %{"eventDate" => false},
          %{"eventDate" => ""},
          %{"eventDate" => "2026-12-31", "eventEndDate" => 123}
        ] do
      bad_date_matter = update_in(matter, ["facts"], &Map.merge(&1, bad_facts))

      {{_, {:ok, {:settle_local, "briefing", bad_date_drop}}}, %{stage: :open_web_discovery}} =
        Pipeline.screen_one(
          bad_date_matter,
          %{
            closed_statements: [],
            discovery_anchors: anchors,
            timezone: "Asia/Shanghai",
            scope_rules: %{}
          },
          raising_ports,
          [],
          false
        )

      assert bad_date_drop["reason"] == "open_web_discovery_dropped_ungrounded_or_missing_facts"
    end
  end

  test "PR-2 v2: evergreen URL skips unchanged fact next window, updates in place on new fact with refreshed changed_at, and stays isolated from matter grouping",
       c do
    write_closed_portrait(
      c,
      """
      <!-- comma:portrait -->
      - 关于你 · 进行中: 负责 AcmeApp 产品发布 · 2026-12-30 · watch: term:AcmeApp
      <!-- /comma:portrait -->
      """
    )

    day1 = ~U[2026-12-30 10:00:00Z]
    day2 = DateTime.add(day1, 25 * 3_600, :second)
    day3 = DateTime.add(day1, 50 * 3_600, :second)
    evergreen_url = "https://status.example.com/acmeapp/overview"
    parent = self()

    # Day 1: record initial fact A.
    assert {:ok, {:recorded, _}} =
             ProactiveDreamer.run(c.ws, c.profile,
               now: day1,
               plan_fn: &default_plan_fn/1,
               search_fn: fn _q ->
                 {:ok,
                  [%{"url" => evergreen_url, "title" => "AcmeApp Overview", "text" => "Fact A"}]}
               end,
               read_fn: &default_read_fn/2,
               select_fn: fn _ ->
                 {:ok,
                  %{
                    "candidate" => %{
                      "url" => evergreen_url,
                      "title" => "AcmeApp Fact A",
                      "interest_term" => "AcmeApp",
                      "moment_key" => "acme_fact_a",
                      "event_date" => nil,
                      "why_now" => "Initial issue detected"
                    }
                  }}
               end,
               enqueue_check_fn: fn pid -> send(parent, {:enqueued, :day1, pid}) end
             )

    assert_received {:enqueued, :day1, _}
    [row1] = MemberSourceItems.pending(c.profile.id, 10)

    :ok =
      MemberSourceItems.settle([row1], %{
        "outcome" => "routed",
        "at" => DateTime.to_unix(day1, :millisecond)
      })

    # Direct record_discovery with identical content returns changed: 0.
    assert {:ok, %{new: 0, changed: 0}} =
             MemberSourceItems.record_discovery(
               c.profile.id,
               [
                 %{
                   "url" => evergreen_url,
                   "title" => row1.title,
                   "excerpt" => row1.excerpt,
                   "relationship" => row1.relationship,
                   "facts" => row1.facts
                 }
               ],
               %{},
               day2
             )

    # Day 2 (25h later): same evergreen URL + same moment_key -> silent duplicate, 0 re-enqueue.
    assert {:ok, :silent_duplicate} =
             ProactiveDreamer.run(c.ws, c.profile,
               now: day2,
               plan_fn: &default_plan_fn/1,
               search_fn: fn _q ->
                 {:ok,
                  [%{"url" => evergreen_url, "title" => "AcmeApp Overview", "text" => "Fact A"}]}
               end,
               read_fn: &default_read_fn/2,
               select_fn: fn _ ->
                 {:ok,
                  %{
                    "candidate" => %{
                      "url" => evergreen_url,
                      "title" => "AcmeApp Fact A",
                      "interest_term" => "AcmeApp",
                      "moment_key" => "acme_fact_a",
                      "event_date" => nil,
                      "why_now" => "Paraphrased same issue"
                    }
                  }}
               end,
               enqueue_check_fn: fn pid -> send(parent, {:enqueued, :day2, pid}) end
             )

    refute_received {:enqueued, :day2, _}

    # Day 3 (50h later, >24h past first_seen_at): NEW fact B on same evergreen URL updates in place.
    assert {:ok, {:recorded, _}} =
             ProactiveDreamer.run(c.ws, c.profile,
               now: day3,
               plan_fn: &default_plan_fn/1,
               search_fn: fn _q ->
                 {:ok,
                  [%{"url" => evergreen_url, "title" => "AcmeApp Overview", "text" => "Fact B"}]}
               end,
               read_fn: &default_read_fn/2,
               select_fn: fn _ ->
                 {:ok,
                  %{
                    "candidate" => %{
                      "url" => evergreen_url,
                      "title" => "AcmeApp Fact B",
                      "interest_term" => "AcmeApp",
                      "moment_key" => "acme_fact_b",
                      "event_date" => nil,
                      "why_now" => "New policy change detected"
                    }
                  }}
               end,
               enqueue_check_fn: fn pid -> send(parent, {:enqueued, :day3, pid}) end
             )

    assert_received {:enqueued, :day3, _}
    [row3] = MemberSourceItems.pending(c.profile.id, 10)
    assert row3.id == row1.id
    assert row3.fingerprint != row1.fingerprint
    assert row3.attention == nil
    assert row3.first_seen_at == row1.first_seen_at
    assert DateTime.compare(row3.changed_at, day3) == :eq
    refute Map.has_key?(row3.provider_ids || %{}, "_prior_fps")

    # delivery.ex uses changed_at for open_web arrivedAt -> passes native 24h fresh_arrival? on Day 3!
    matter3 = ProactiveCheck.view(row3, DateTime.to_unix(day3, :millisecond))
    assert matter3["arrivedAt"] == row3.changed_at

    raising_ports = %{
      clock: %{now_ms: DateTime.to_unix(day3, :millisecond), monotonic_ms: fn -> 1_000 end},
      decide: fn _, _, _ -> raise "no decide LLM" end,
      llm: fn _, _ -> raise "no attention LLM" end
    }

    {{_, {:ok, {:handoff, _, _}}}, %{stage: :open_web_discovery}} =
      Pipeline.screen_one(
        matter3,
        %{
          closed_statements: CommaWeb.StandingMemoryAdapter.closed_portrait_statements(c.ws),
          timezone: "Asia/Shanghai",
          scope_rules: %{}
        },
        raising_ports,
        [],
        false
      )

    # P1-4 regression: (a) settling row3 to routed removes it from pending, then record_discovery with a new
    # fingerprint updates fingerprint, clears attention to nil, and returns it to pending/2;
    # (b) even when old.attention == nil in memory, record_discovery locks FOR UPDATE and forces SQL SET attention = NULL.
    :ok =
      MemberSourceItems.settle([row3], %{
        "outcome" => "routed",
        "at" => DateTime.to_unix(day3, :millisecond)
      })

    assert MemberSourceItems.pending(c.profile.id, 10) == []

    day4 = DateTime.add(day3, 3_600, :second)

    assert {:ok, %{new: 0, changed: 1}} =
             MemberSourceItems.record_discovery(
               c.profile.id,
               [
                 %{
                   "url" => evergreen_url,
                   "title" => "AcmeApp Fact C",
                   "excerpt" => "Fact C",
                   "relationship" => "open_web_discovery",
                   "facts" => %{
                     "momentKey" => "acme_fact_c",
                     "interestTerm" => "AcmeApp",
                     "whyNow" => "New release after prior routed settle"
                   }
                 }
               ],
               %{},
               day4
             )

    assert [row4] = MemberSourceItems.pending(c.profile.id, 10)
    assert row4.id == row1.id
    assert row4.fingerprint != row3.fingerprint
    assert row4.attention == nil

    day5 = DateTime.add(day4, 3_600, :second)
    {:ok, sql_log} = Agent.start_link(fn -> [] end)
    handler_id = "open-web-sql-#{SystemsRuntime.Proc.unique_integer([:positive])}"

    :telemetry.attach(
      handler_id,
      [:comma, :repo, :query],
      fn _ev, _meas, meta, _cfg -> Agent.update(sql_log, &[meta.query | &1]) end,
      nil
    )

    try do
      assert {:ok, %{new: 0, changed: 1}} =
               MemberSourceItems.record_discovery(
                 c.profile.id,
                 [
                   %{
                     "url" => evergreen_url,
                     "title" => "AcmeApp Fact D",
                     "excerpt" => "Fact D",
                     "relationship" => "open_web_discovery",
                     "facts" => %{
                       "momentKey" => "acme_fact_d",
                       "interestTerm" => "AcmeApp",
                       "whyNow" => "Updated while still pending"
                     }
                   }
                 ],
                 %{},
                 day5
               )
    after
      :telemetry.detach(handler_id)
    end

    queries = Agent.get(sql_log, & &1)
    assert Enum.any?(queries, &(&1 =~ "comma_member_source_items" and &1 =~ "FOR UPDATE"))
    assert Enum.any?(queries, &(&1 =~ ~r/UPDATE "comma_member_source_items".*"attention" = \$/s))
    assert [row5] = MemberSourceItems.pending(c.profile.id, 10)
    assert row5.fingerprint != row4.fingerprint
    assert row5.attention == nil

    # P2-3 Grouping isolation: prove ProactiveMatters.group merges items sharing a real GitHub issue URL,
    # while production ProactiveCheck.group_fresh_matters/1 keeps internal:open_web separate.
    shared_issue_url = "https://github.com/acme-org/acme-app/issues/42"

    normal_item = %{
      "id" => "i_norm",
      "sourceId" => "src_gmail_1",
      "toolkit" => "gmail",
      "url" => shared_issue_url,
      "title" => "Regular AcmeApp Issue #42",
      "excerpt" => "See #{shared_issue_url}"
    }

    open_web_shared = %{
      matter3
      | "url" => shared_issue_url,
        "title" => "Open Web AcmeApp Issue #42",
        "excerpt" => "Public note on #{shared_issue_url}"
    }

    assert length(CommaWeb.ProactiveMatters.group([normal_item, open_web_shared])) == 1
    isolated = ProactiveCheck.group_fresh_matters([normal_item, open_web_shared])
    assert length(isolated) == 2
    assert Enum.any?(isolated, &(&1["sourceId"] == "internal:open_web"))
  end

  test "PR-2 v2 live-eval fixes: sanitized context disambiguation, balanced CJK/Latin Loop terms, cross-query round-robin reads, and select exclusions",
       c do
    now = ~U[2026-12-30 11:49:00Z]
    owner_principal = SalixAgent.Principal.encode!({:comma_user, c.user["id"]})

    # 1. Portrait anchor attaches sanitized context (stripping email, Unicode/quoted paths, repo, URL)
    #    and filters email-only and path-only exclusions from select LLM while keeping iPad/iPhone & HTTPS intact.
    refute CommaWeb.StandingMemoryAdapter.contains_private_path_or_email?("Nimbus iPad/iPhone")

    refute CommaWeb.StandingMemoryAdapter.contains_private_path_or_email?(
             "https://apps.apple.com/cn/app/id123"
           )

    write_closed_portrait(
      c,
      """
      <!-- comma:portrait -->
      - 关于你 · 不归你: AcmeApp iOS 历史提交问题已处理 · 2026-12-30
      - 关于你 · 不归你: bob@example.com · 2026-12-30
      - 关于你 · 不归你: /Users/小红/机密 · 2026-12-30
      - 关于你 · 不归你: "/tmp/client-alpha/notes" · 2026-12-30
      - 关于你 · 职责: 负责 AcmeApp 书法工具发布 alice@example.com /Users/alice/项目/notes "/Users/alice/work" /Users/小明/文档 repo:org/priv https://int.example/a · 2026-12-30 · watch: term:AcmeApp
      <!-- /comma:portrait -->
      """
    )

    [duty_anchor] = CommaWeb.StandingMemoryAdapter.discovery_anchors(c.ws)
    assert duty_anchor.context =~ "AcmeApp 书法工具发布"
    refute duty_anchor.context =~ "alice@example.com"
    refute duty_anchor.context =~ "/Users/alice"
    refute duty_anchor.context =~ "/项目/notes"
    refute duty_anchor.context =~ "小明"
    refute duty_anchor.context =~ "repo:org/priv"
    refute duty_anchor.context =~ "https://int.example"

    # 2. Long CJK-heavy Loop name preserves Latin product name alongside CJK terms & keeps iPad/iPhone in context.
    {:ok, _} =
      SalixStore.Loops.create(%{
        "id" => "loop-bal-#{SystemsRuntime.Proc.unique_integer([:positive])}",
        "tenant_id" => c.ws["salix_tenant_id"],
        "group_id" => c.group,
        "agent_id" => c.agent,
        "session_id" => c.ctx.session_id,
        "name" => "墨韵碑帖与毛笔临摹工具及字帖练习 Nimbus（iPad/iPhone 书法软件）反馈",
        "trigger" => %{"type" => "interval"},
        "status" => "active",
        "elf_sha256" => String.duplicate("a", 64),
        "elf_path" => "/loops/bal.elf",
        "config" => %{},
        "ifc" => %{"creator" => owner_principal},
        "created_at" => DateTime.to_unix(now, :millisecond)
      })

    loop_anchor =
      c.ws
      |> CommaWeb.StandingMemoryAdapter.discovery_anchors()
      |> Enum.find(&(&1.kind == "loop"))

    assert "Nimbus" in loop_anchor.terms
    assert length(loop_anchor.terms) <= 4
    assert loop_anchor.context =~ "iPad/iPhone"

    # 3 & 4. Cross-query round-robin reads 1 URL from each of 3 planned queries, and select receives anchor.context + safe exclusions only.
    {:ok, read_urls_agent} = Agent.start_link(fn -> [] end)

    assert {:ok, :silent_filtered} =
             ProactiveDreamer.run(c.ws, c.profile,
               now: now,
               plan_fn: fn input ->
                 assert is_binary(get_in(input, ["anchor", "context"]))
                 {:ok, %{"queries" => ["q1", "q2", "q3"]}}
               end,
               search_fn: fn q ->
                 {:ok,
                  for(
                    i <- 1..3,
                    do: %{
                      "url" => "https://news.example.com/#{q}/item-#{i}",
                      "title" => "#{q} title #{i}",
                      "text" => "#{q} excerpt #{i}"
                    }
                  )}
               end,
               read_fn: fn urls, _timeout ->
                 Agent.update(read_urls_agent, fn _ -> urls end)
                 {:ok, Enum.map(urls, &%{"url" => &1, "text" => "Page body for #{&1}"})}
               end,
               select_fn: fn input ->
                 assert is_binary(get_in(input, ["anchor", "context"]))
                 assert "acmeapp ios 历史提交问题已处理" in input["exclusions"]
                 refute Enum.any?(input["exclusions"], &(&1 =~ "bob@example.com"))
                 refute Enum.any?(input["exclusions"], &(&1 =~ "/users/小红/机密"))
                 refute Enum.any?(input["exclusions"], &(&1 =~ "/tmp/client-alpha/notes"))
                 {:ok, %{"candidate" => nil}}
               end
             )

    assert Agent.get(read_urls_agent, & &1) == [
             "https://news.example.com/q1/item-1",
             "https://news.example.com/q2/item-1",
             "https://news.example.com/q3/item-1"
           ]
  end

  test "PR-3: 8,000-char page preservation, activeLoops in plan, and bounded 2-hop follow_up with sanitization, dedup, merged evidence, and anti-loop guard",
       c do
    now = ~U[2027-01-02 09:00:00Z]
    owner_principal = SalixAgent.Principal.encode!({:comma_user, c.user["id"]})

    create_loop = fn name ->
      {:ok, _} =
        SalixStore.Loops.create(%{
          "id" => "loop-pr3-#{SystemsRuntime.Proc.unique_integer([:positive])}",
          "tenant_id" => c.ws["salix_tenant_id"],
          "group_id" => c.group,
          "agent_id" => c.agent,
          "session_id" => c.ctx.session_id,
          "name" => name,
          "trigger" => %{"type" => "interval"},
          "status" => "active",
          "elf_sha256" => String.duplicate("b", 64),
          "elf_path" => "/loops/pr3.elf",
          "config" => %{},
          "ifc" => %{"creator" => owner_principal},
          "created_at" => DateTime.to_unix(now, :millisecond)
        })
    end

    for i <- 1..5, do: create_loop.("Nimbus 监控项#{i} App Store 评论")
    create_loop.("alice@example.com /Users/alice/secret Nimbus")

    cn_url = "https://apps.apple.com/cn/app/nimbus/id999001"
    hop1_extra_url = "https://blog.example.com/nimbus-overview"
    us_url = "https://apps.apple.com/us/app/nimbus/id999001"
    jp_url = "https://apps.apple.com/jp/app/nimbus/id999001"
    gb_url = "https://apps.apple.com/gb/app/nimbus/id999001"
    hop2_search_url = "https://news.example.com/nimbus-pricing-note"

    long_cn_body =
      String.duplicate("A", 4_200) <> " IAP_TABLE_CN: ¥128/yr " <> String.duplicate("B", 800)

    oversized_body = String.duplicate("Z", 9_200)

    {:ok, log} = Agent.start_link(fn -> %{searches: [], reads: [], selects: []} end)
    parent = self()

    assert {:ok, {:recorded, item}} =
             ProactiveDreamer.run(c.ws, c.profile,
               now: now,
               plan_fn: fn input ->
                 assert length(input["activeLoops"]) == 4
                 refute Enum.any?(input["activeLoops"], &(&1 =~ "alice@example.com"))
                 {:ok, %{"queries" => ["Nimbus App Store"]}}
               end,
               search_fn: fn q ->
                 Agent.update(log, &Map.update!(&1, :searches, fn s -> s ++ [q] end))

                 if q == "Nimbus App Store" do
                   {:ok,
                    [
                      %{"url" => cn_url, "title" => "Nimbus CN", "text" => "CN store"},
                      %{"url" => hop1_extra_url, "title" => "Nimbus Blog", "text" => "Overview"}
                    ]}
                 else
                   {:ok,
                    [
                      %{"url" => cn_url, "title" => "Nimbus CN dup", "text" => "Already read"},
                      %{
                        "url" => hop2_search_url,
                        "title" => "Nimbus Pricing Note",
                        "text" => "Note"
                      }
                    ]}
                 end
               end,
               read_fn: fn urls, _timeout ->
                 Agent.update(log, &Map.update!(&1, :reads, fn r -> r ++ [urls] end))

                 {:ok,
                  Enum.map(urls, fn
                    ^cn_url -> %{"url" => cn_url, "text" => long_cn_body}
                    ^hop1_extra_url -> %{"url" => hop1_extra_url, "text" => oversized_body}
                    ^us_url -> %{"url" => us_url, "text" => "US App Store lists $1.99/yr"}
                    ^jp_url -> %{"url" => jp_url, "text" => "JP App Store lists ¥300/yr"}
                    other -> %{"url" => other, "text" => "Verified note for #{other}"}
                  end)}
               end,
               select_fn: fn input ->
                 call_no =
                   Agent.get_and_update(log, fn st ->
                     n = length(st.selects) + 1
                     {n, Map.update!(st, :selects, &(&1 ++ [input]))}
                   end)

                 if call_no == 1 do
                   assert input["canFollowUp"] == true
                   by_url = Map.new(input["candidates"], &{&1["url"], &1["pageText"]})
                   assert by_url[cn_url] =~ "IAP_TABLE_CN: ¥128/yr"
                   assert String.length(by_url[hop1_extra_url]) == 8_000

                   {:ok,
                    %{
                      "follow_up" => %{
                        "queries" => [
                          "nimbus app store",
                          "alice@example.com Nimbus",
                          "/Users/alice/secret Nimbus",
                          "Nimbus US pricing",
                          "Nimbus JP pricing",
                          "Nimbus third query ignored"
                        ],
                        "urls" => [
                          cn_url,
                          "http://127.0.0.1/blocked",
                          "https://slack.com/archives/C123",
                          us_url,
                          jp_url,
                          gb_url
                        ]
                      }
                    }}
                 else
                   assert input["canFollowUp"] == false
                   urls = Enum.map(input["candidates"], & &1["url"])
                   assert urls == [cn_url, hop1_extra_url, us_url, jp_url, hop2_search_url]

                   {:ok,
                    %{
                      "candidate" => %{
                        "url" => us_url,
                        "title" => "Nimbus 美区与国区年费定价倒挂",
                        "interest_term" => hd(input["anchor"]["terms"]),
                        "moment_key" => "nimbus_us_cn_iap",
                        "event_date" => nil,
                        "supporting_urls" => [cn_url],
                        "why_now" => "国区年费 ¥128 而美区仅 $1.99"
                      }
                    }}
                 end
               end,
               enqueue_check_fn: fn pid -> send(parent, {:pr3_enqueued, pid}) end
             )

    assert_received {:pr3_enqueued, _}
    st = Agent.get(log, & &1)
    [hop1_q | hop2_qs] = st.searches
    assert hop1_q == "Nimbus App Store"
    assert length(hop2_qs) == 2
    assert Enum.sort(hop2_qs) == ["Nimbus JP pricing", "Nimbus US pricing"]
    assert st.reads == [[cn_url, hop1_extra_url], [us_url, jp_url, hop2_search_url]]
    assert length(st.selects) == 2
    assert item["url"] == us_url
    assert item["facts"]["supportingUrls"] == [cn_url]
    assert item["excerpt"] =~ "$1.99/yr"
    refute Map.has_key?(item["facts"], "eventDate")

    # Anti-infinite-loop: a second follow_up returned when canFollowUp == false stops after 2 selects.
    next_day = DateTime.add(now, 25 * 3_600, :second)
    select_calls = :counters.new(1, [])

    assert {:ok, :silent_filtered} =
             ProactiveDreamer.run(c.ws, c.profile,
               now: next_day,
               plan_fn: fn _ -> {:ok, %{"queries" => ["Nimbus loop check"]}} end,
               search_fn: fn _ ->
                 {:ok, [%{"url" => cn_url, "title" => "Nimbus CN", "text" => "CN"}]}
               end,
               read_fn: &default_read_fn/2,
               select_fn: fn input ->
                 n = :counters.get(select_calls, 1) + 1
                 :counters.add(select_calls, 1, 1)
                 assert input["canFollowUp"] == (n == 1)
                 {:ok, %{"follow_up" => %{"urls" => [us_url]}}}
               end
             )

    assert :counters.get(select_calls, 1) == 2
  end

  test "PR-3: follow_up containing only private paths, credentials, or illegal URLs is deterministically blocked, and low budget skips Hop 2 without timeout",
       c do
    write_closed_portrait(
      c,
      """
      <!-- comma:portrait -->
      - 关于你 · 职责: 维护 Nimbus 书法应用 · 2027-01-01 · watch: term:Nimbus
      <!-- /comma:portrait -->
      """
    )

    now = ~U[2027-01-02 09:00:00Z]
    cn_url = "https://apps.apple.com/cn/app/nimbus/id999001"
    us_url = "https://apps.apple.com/us/app/nimbus/id999001"
    searches = :counters.new(1, [])
    reads = :counters.new(1, [])
    selects = :counters.new(1, [])

    # 1. All-unsafe follow_up queries & URLs -> blocked before any Hop 2 search/read/select.
    assert {:ok, :silent_filtered} =
             ProactiveDreamer.run(c.ws, c.profile,
               now: now,
               plan_fn: fn _ -> {:ok, %{"queries" => ["Nimbus pricing"]}} end,
               search_fn: fn _ ->
                 :counters.add(searches, 1, 1)
                 {:ok, [%{"url" => cn_url, "title" => "Nimbus CN", "text" => "CN"}]}
               end,
               read_fn: fn urls, _ ->
                 :counters.add(reads, 1, 1)
                 default_read_fn(urls, 5_000)
               end,
               select_fn: fn _ ->
                 :counters.add(selects, 1, 1)

                 {:ok,
                  %{
                    "follow_up" => %{
                      "queries" => [
                        "/Users/alice/secret Nimbus",
                        "alice@example.com Nimbus",
                        "Nimbus repo:org/PrivateRepo",
                        "sk-proj-abcdefghijklmnop123456 Nimbus"
                      ],
                      "urls" => [
                        "/Users/alice/secret.txt",
                        "file:///etc/passwd",
                        "http://127.0.0.1/admin",
                        "https://127.0.0.1/admin",
                        "https://user@example.com/private",
                        "https://news.example.com/people/alice@example.com",
                        "https://news.example.com/people/alice%40example.com",
                        "https://news.example.com/key/sk-proj-abcdefghijklmnop123456",
                        "https://slack.com/archives/C123",
                        "https://example.com/auth/login",
                        "https://example.com/page?token=abc",
                        cn_url
                      ]
                    }
                  }}
               end
             )

    assert :counters.get(searches, 1) == 1
    assert :counters.get(reads, 1) == 1
    assert :counters.get(selects, 1) == 1

    # 2. Remaining budget < 20s before first select -> canFollowUp is false and Hop 2 is skipped.
    day2 = DateTime.add(now, 25 * 3_600, :second)
    s2 = :counters.new(1, [])
    r2 = :counters.new(1, [])
    sel2 = :counters.new(1, [])

    assert {:ok, :silent_filtered} =
             ProactiveDreamer.run(c.ws, c.profile,
               now: day2,
               plan_fn: fn _ -> {:ok, %{"queries" => ["Nimbus pricing"]}} end,
               search_fn: fn _ ->
                 :counters.add(s2, 1, 1)
                 {:ok, [%{"url" => cn_url, "title" => "Nimbus CN", "text" => "CN"}]}
               end,
               read_fn: fn urls, _ ->
                 :counters.add(r2, 1, 1)
                 SystemsClock.advance(70_000)
                 default_read_fn(urls, 5_000)
               end,
               select_fn: fn input ->
                 :counters.add(sel2, 1, 1)
                 assert input["canFollowUp"] == false
                 {:ok, %{"follow_up" => %{"queries" => ["Nimbus US"], "urls" => [us_url]}}}
               end
             )

    assert :counters.get(s2, 1) == 1
    assert :counters.get(r2, 1) == 1
    assert :counters.get(sel2, 1) == 1

    # 3. Budget drops below 20s during first select -> Hop 2 is still skipped without extra calls.
    day3 = DateTime.add(day2, 25 * 3_600, :second)
    s3 = :counters.new(1, [])
    r3 = :counters.new(1, [])
    sel3 = :counters.new(1, [])

    assert {:ok, :silent_filtered} =
             ProactiveDreamer.run(c.ws, c.profile,
               now: day3,
               plan_fn: fn _ -> {:ok, %{"queries" => ["Nimbus pricing"]}} end,
               search_fn: fn _ ->
                 :counters.add(s3, 1, 1)
                 {:ok, [%{"url" => cn_url, "title" => "Nimbus CN", "text" => "CN"}]}
               end,
               read_fn: fn urls, _ ->
                 :counters.add(r3, 1, 1)
                 default_read_fn(urls, 5_000)
               end,
               select_fn: fn input ->
                 :counters.add(sel3, 1, 1)
                 assert input["canFollowUp"] == true
                 SystemsClock.advance(70_000)
                 {:ok, %{"follow_up" => %{"queries" => ["Nimbus US"], "urls" => [us_url]}}}
               end
             )

    assert :counters.get(s3, 1) == 1
    assert :counters.get(r3, 1) == 1
    assert :counters.get(sel3, 1) == 1

    # 4. Strict date validation stays unchanged: past release date as event_date is rejected, nil passes.
    results = [%{"url" => cn_url, "title" => "Nimbus v2.1", "excerpt" => "Shipped yesterday"}]
    anchor = %{kind: "duty", terms: ["Nimbus"]}

    assert :none ==
             ProactiveDreamer.validate_candidate(
               %{
                 "candidate" => %{
                   "url" => cn_url,
                   "title" => "Nimbus v2.1",
                   "interest_term" => "Nimbus",
                   "event_date" => "2027-01-01",
                   "why_now" => "Yesterday release"
                 }
               },
               results,
               anchor,
               nil,
               ~D[2027-01-02]
             )

    assert {:ok, _} =
             ProactiveDreamer.validate_candidate(
               %{
                 "candidate" => %{
                   "url" => cn_url,
                   "title" => "Nimbus v2.1",
                   "interest_term" => "Nimbus",
                   "event_date" => nil,
                   "why_now" => "Recent release"
                 }
               },
               results,
               anchor,
               nil,
               ~D[2027-01-02]
             )
  end

  test "PR-3 R1 fixes: exclusions filter activeLoops/context/decoded URLs/fallback excerpts, empty-string excerpt falls back to pageText, and empty or expired Hop 2 skips second select",
       c do
    now = ~U[2027-01-02 09:00:00Z]
    owner_principal = SalixAgent.Principal.encode!({:comma_user, c.user["id"]})

    write_closed_portrait(
      c,
      """
      <!-- comma:portrait -->
      - 关于你 · 不归你: FGO · 2027-01-01
      - 关于你 · 职责: 维护 Nimbus 书法软件 · 2027-01-01 · watch: term:Nimbus
      <!-- /comma:portrait -->
      """
    )

    {:ok, _} =
      SalixStore.Loops.create(%{
        "id" => "loop-excl-#{SystemsRuntime.Proc.unique_integer([:positive])}",
        "tenant_id" => c.ws["salix_tenant_id"],
        "group_id" => c.group,
        "agent_id" => c.agent,
        "session_id" => c.ctx.session_id,
        "name" => "Nimbus 与 FGO 联动活动监控",
        "trigger" => %{"type" => "interval"},
        "status" => "active",
        "elf_sha256" => String.duplicate("c", 64),
        "elf_path" => "/loops/excl.elf",
        "config" => %{},
        "ifc" => %{"creator" => owner_principal},
        "created_at" => DateTime.to_unix(now, :millisecond)
      })

    cn_url = "https://apps.apple.com/cn/app/nimbus/id999001"
    us_url = "https://apps.apple.com/us/app/nimbus/id999001"
    encoded_excl_url = "https://news.example.com/topics/%46%47%4F/update"

    # 1. Exclusions strip FGO from activeLoops and chosen.context, drop percent-encoded excluded URLs
    #    in both search & follow_up, and block neutral-URL fallback excerpts containing FGO
    #    (paired with a clean control proving only the excerpt exclusion blocks recording).
    read_seen = Agent.start_link(fn -> [] end) |> elem(1)

    run_excerpt_case = fn run_now, us_page_text ->
      ProactiveDreamer.run(c.ws, c.profile,
        now: run_now,
        plan_fn: fn input ->
          refute Enum.any?(input["activeLoops"] || [], &(&1 =~ "FGO"))
          refute to_string(get_in(input, ["anchor", "context"]) || "") =~ "FGO"
          {:ok, %{"queries" => ["Nimbus update"]}}
        end,
        search_fn: fn _ ->
          {:ok,
           [
             %{"url" => encoded_excl_url, "title" => "Nimbus Note", "text" => "Clean"},
             %{"url" => cn_url, "title" => "Nimbus CN", "text" => ""}
           ]}
        end,
        read_fn: fn urls, _ ->
          Agent.update(read_seen, &(&1 ++ urls))

          {:ok,
           Enum.map(urls, fn
             ^cn_url -> %{"url" => cn_url, "text" => "CN page body without exclusion"}
             ^us_url -> %{"url" => us_url, "text" => us_page_text}
           end)}
        end,
        select_fn: fn input ->
          if input["canFollowUp"] do
            {:ok, %{"follow_up" => %{"urls" => [encoded_excl_url, us_url]}}}
          else
            {:ok,
             %{
               "candidate" => %{
                 "url" => us_url,
                 "title" => "Nimbus US Update",
                 "interest_term" => hd(input["anchor"]["terms"]),
                 "moment_key" => "nimbus_us_clean_title",
                 "event_date" => nil,
                 "why_now" => "Clean whyNow"
               }
             }}
          end
        end,
        enqueue_check_fn: fn _ -> :ok end
      )
    end

    assert {:ok, :silent_filtered} =
             run_excerpt_case.(now, "FGO spoiler at start of US page")

    assert Agent.get(read_seen, & &1) == [cn_url, us_url]

    control_day = DateTime.add(now, 25 * 3_600, :second)

    assert {:ok, {:recorded, recorded_item}} =
             run_excerpt_case.(control_day, "US pricing lists $1.99/yr")

    assert recorded_item["url"] == us_url
    assert recorded_item["excerpt"] =~ "$1.99/yr"

    # 1b. Percent-encoded email in follow_up.queries alone (urls: []) is blocked with 0 Hop 2 search.
    enc_q_day = DateTime.add(control_day, 25 * 3_600, :second)
    enc_searches = :counters.new(1, [])
    enc_selects = :counters.new(1, [])

    assert {:ok, :silent_filtered} =
             ProactiveDreamer.run(c.ws, c.profile,
               now: enc_q_day,
               plan_fn: fn _ -> {:ok, %{"queries" => ["Nimbus pricing"]}} end,
               search_fn: fn _ ->
                 :counters.add(enc_searches, 1, 1)
                 {:ok, [%{"url" => cn_url, "title" => "Nimbus CN", "text" => "CN"}]}
               end,
               read_fn: &default_read_fn/2,
               select_fn: fn _ ->
                 :counters.add(enc_selects, 1, 1)

                 {:ok,
                  %{"follow_up" => %{"queries" => ["alice%40example.com Nimbus"], "urls" => []}}}
               end
             )

    assert :counters.get(enc_searches, 1) == 1
    assert :counters.get(enc_selects, 1) == 1

    # Empty-string excerpt ("") falls back to pageText (600-char bounded).
    assert {:ok, item} =
             ProactiveDreamer.validate_candidate(
               %{
                 "candidate" => %{
                   "url" => cn_url,
                   "title" => "Nimbus CN",
                   "interest_term" => "Nimbus",
                   "event_date" => nil,
                   "why_now" => "Pricing mismatch"
                 }
               },
               [
                 %{
                   "url" => cn_url,
                   "title" => "Nimbus CN",
                   "excerpt" => "",
                   "pageText" => "Fallback body"
                 }
               ],
               %{kind: "duty", terms: ["Nimbus"]},
               nil,
               ~D[2027-01-02]
             )

    assert item["excerpt"] == "Fallback body"

    # 2. Hop 2 yielding 0 readable pages (more == []) skips redundant 2nd select call.
    day2 = DateTime.add(enc_q_day, 25 * 3_600, :second)
    sel_empty = :counters.new(1, [])

    assert {:ok, :silent_filtered} =
             ProactiveDreamer.run(c.ws, c.profile,
               now: day2,
               plan_fn: fn _ -> {:ok, %{"queries" => ["Nimbus empty hop2"]}} end,
               search_fn: fn _ ->
                 {:ok, [%{"url" => cn_url, "title" => "Nimbus CN", "text" => "CN"}]}
               end,
               read_fn: fn
                 [^cn_url], _ -> {:ok, [%{"url" => cn_url, "text" => "Hop 1 body"}]}
                 [^us_url], _ -> {:ok, []}
               end,
               select_fn: fn _ ->
                 :counters.add(sel_empty, 1, 1)
                 {:ok, %{"follow_up" => %{"urls" => [us_url]}}}
               end
             )

    assert :counters.get(sel_empty, 1) == 1

    # 3. Hop 2 exhausting remaining budget (<= 0ms) during extra read skips redundant 2nd select call.
    day3 = DateTime.add(day2, 25 * 3_600, :second)
    sel_expired = :counters.new(1, [])

    assert {:ok, :silent_filtered} =
             ProactiveDreamer.run(c.ws, c.profile,
               now: day3,
               plan_fn: fn _ -> {:ok, %{"queries" => ["Nimbus expired hop2"]}} end,
               search_fn: fn _ ->
                 {:ok, [%{"url" => cn_url, "title" => "Nimbus CN", "text" => "CN"}]}
               end,
               read_fn: fn
                 [^cn_url], _ ->
                   {:ok, [%{"url" => cn_url, "text" => "Hop 1 body"}]}

                 [^us_url], _ ->
                   SystemsClock.advance(90_000)
                   {:ok, [%{"url" => us_url, "text" => "Late Hop 2 body"}]}
               end,
               select_fn: fn _ ->
                 :counters.add(sel_expired, 1, 1)
                 {:ok, %{"follow_up" => %{"urls" => [us_url]}}}
               end
             )

    assert :counters.get(sel_expired, 1) == 1
  end

  test "PR-4: Jev threshold 1_499/1_500 short-circuits all-low-score runs with 0 reads, 0 selects, and 24h cooldown",
       c do
    write_closed_portrait(
      c,
      """
      <!-- comma:portrait -->
      - 关于你 · 职责: 维护 Nimbus 书法应用 · 2027-01-01 · watch: term:Nimbus
      <!-- /comma:portrait -->
      """
    )

    now = ~U[2027-01-02 10:00:00Z]
    u1 = "https://news.example.com/nimbus-spam-1"
    u2 = "https://news.example.com/nimbus-spam-2"
    u3 = "https://news.example.com/nimbus-good-3"
    u4 = "https://news.example.com/nimbus-top-4"
    reads = :counters.new(1, [])
    selects = :counters.new(1, [])

    # 1. All candidates < 1_500 (including boundary 1_499): 0 reads, 0 selects, writes 24h cooldown.
    assert {:ok, :silent_no_results} =
             ProactiveDreamer.run(c.ws, c.profile,
               now: now,
               decide_ctx: c.ctx,
               plan_fn: fn _ -> {:ok, %{"queries" => ["Nimbus release"]}} end,
               search_fn: fn _ ->
                 {:ok,
                  [
                    %{"url" => u1, "title" => "Noise 1", "text" => "Aggregator"},
                    %{"url" => u2, "title" => "Noise 2", "text" => "Borderline"}
                  ]}
               end,
               decide_fn: fn args ->
                 assert :ok = SalixAgent.Decide.validate(args)

                 {:ok,
                  %{
                    "answers" => %{
                      "c0" => %{"type" => "score", "score_milli" => 800},
                      "c1" => %{"type" => "score", "score_milli" => 1_499}
                    }
                  }}
               end,
               read_fn: fn _urls, _ms ->
                 :counters.add(reads, 1, 1)
                 {:ok, []}
               end,
               select_fn: fn _ ->
                 :counters.add(selects, 1, 1)
                 {:ok, %{"candidate" => nil}}
               end
             )

    assert :counters.get(reads, 1) == 0
    assert :counters.get(selects, 1) == 0

    # Cooldown was written by the all-low-score short-circuit.
    assert {:ok, :cooldown} =
             ProactiveDreamer.run(c.ws, c.profile,
               now: DateTime.add(now, 3_600, :second),
               decide_ctx: c.ctx,
               plan_fn: fn _ -> raise "must not plan during cooldown" end
             )

    # 2. Boundary 1_500 passes while 1_499 is dropped; Top-2 sorted by {-score_milli, idx}.
    next_day = DateTime.add(now, 25 * 3_600, :second)
    {:ok, read_log} = Agent.start_link(fn -> [] end)

    assert {:ok, :silent_filtered} =
             ProactiveDreamer.run(c.ws, c.profile,
               now: next_day,
               decide_ctx: c.ctx,
               plan_fn: fn _ -> {:ok, %{"queries" => ["Nimbus boundary"]}} end,
               search_fn: fn _ ->
                 {:ok,
                  [
                    %{"url" => u1, "title" => "Low 1499", "text" => "Drop"},
                    %{"url" => u3, "title" => "Exact 1500", "text" => "Keep"},
                    %{"url" => u4, "title" => "Top 2700", "text" => "Best"}
                  ]}
               end,
               decide_fn: fn _ ->
                 {:ok,
                  %{
                    "answers" => %{
                      "c0" => %{"type" => "score", "score_milli" => 1_499},
                      "c1" => %{"type" => "score", "score_milli" => 1_500},
                      "c2" => %{"type" => "score", "score_milli" => 2_700}
                    }
                  }}
               end,
               read_fn: fn urls, _ms, chars ->
                 Agent.update(read_log, &(&1 ++ [{urls, chars}]))
                 default_read_fn(urls, 5_000)
               end,
               select_fn: fn _ -> {:ok, %{"candidate" => nil}} end
             )

    assert Agent.get(read_log, & &1) == [{[u4, u3], 32_000}]
  end

  test "PR-4: Top-2 32k deep read digs out 27.5k facts, Hop-2 shares 3-page deep budget (2+1 and 1+2), blocks Hop-1 rejected URLs, inherits 32k for follow_up.urls, and drops mixed-batch low scores",
       c do
    write_closed_portrait(
      c,
      """
      <!-- comma:portrait -->
      - 关于你 · 职责: 维护 Nimbus 书法应用 · 2027-01-01 · watch: term:Nimbus
      <!-- /comma:portrait -->
      """
    )

    now = ~U[2027-01-02 10:00:00Z]
    rej_url = "https://spam.example.com/nimbus-low"
    main_url = "https://docs.example.com/nimbus-main"
    second_url = "https://docs.example.com/nimbus-second"
    third_url = "https://docs.example.com/nimbus-third"
    direct_url = "https://docs.example.com/nimbus-direct-hop2"
    direct2_url = "https://docs.example.com/nimbus-direct-extra"
    q_good_url = "https://docs.example.com/nimbus-q-good"
    mixed_bad_url = "https://docs.example.com/nimbus-mixed-bad"

    deep_body =
      String.duplicate("A", 27_507) <>
        " DEEP_FACT_27507: v4.2 GA " <> String.duplicate("B", 6_000)

    direct_deep_body =
      String.duplicate("C", 27_507) <> " DIRECT_32K_FACT " <> String.duplicate("D", 5_000)

    # 1. 2+1 shared 3-page deep budget, 27.5k preservation, Hop-1 rejected URL blocked in both
    #    follow_up.urls and follow_up.queries, follow_up.urls inherits 32k without Jev.
    {:ok, log1} = Agent.start_link(fn -> %{reads: [], decides: [], selects: []} end)

    assert {:ok, {:recorded, item1}} =
             ProactiveDreamer.run(c.ws, c.profile,
               now: now,
               decide_ctx: c.ctx,
               plan_fn: fn _ -> {:ok, %{"queries" => ["Nimbus deep"]}} end,
               search_fn: fn
                 "Nimbus deep" ->
                   {:ok,
                    [
                      %{"url" => rej_url, "title" => "Low", "text" => "Noise"},
                      %{"url" => main_url, "title" => "Main", "text" => "Official"},
                      %{"url" => second_url, "title" => "Second", "text" => "Notes"},
                      %{"url" => third_url, "title" => "Third", "text" => "Extra"}
                    ]}

                 _ ->
                   {:ok,
                    [
                      %{"url" => rej_url, "title" => "Low Again", "text" => "Sneak"},
                      %{"url" => q_good_url, "title" => "Hop2 Good", "text" => "Fresh"}
                    ]}
               end,
               decide_fn: fn args ->
                 Agent.update(log1, &Map.update!(&1, :decides, fn d -> d ++ [args] end))
                 qs = args["questions"]

                 answers =
                   Map.new(qs, fn {k, %{"instructions" => ins}} ->
                     score =
                       cond do
                         String.contains?(ins, rej_url) -> 900
                         String.contains?(ins, main_url) -> 2_900
                         String.contains?(ins, second_url) -> 2_200
                         String.contains?(ins, third_url) -> 1_600
                         String.contains?(ins, q_good_url) -> 2_400
                       end

                     {k, %{"type" => "score", "score_milli" => score}}
                   end)

                 {:ok, %{"answers" => answers}}
               end,
               read_fn: fn urls, _ms, chars ->
                 Agent.update(log1, &Map.update!(&1, :reads, fn r -> r ++ [{urls, chars}] end))

                 {:ok,
                  Enum.map(urls, fn
                    ^main_url -> %{"url" => main_url, "text" => deep_body}
                    ^direct_url -> %{"url" => direct_url, "text" => direct_deep_body}
                    u -> %{"url" => u, "text" => "Body for #{u}"}
                  end)}
               end,
               select_fn: fn input ->
                 n =
                   Agent.get_and_update(log1, fn st ->
                     {length(st.selects) + 1, Map.update!(st, :selects, &(&1 ++ [input]))}
                   end)

                 by_url = Map.new(input["candidates"], &{&1["url"], &1["pageText"]})
                 assert by_url[main_url] =~ "DEEP_FACT_27507: v4.2 GA"
                 assert String.length(by_url[main_url]) == 32_000

                 if n == 1 do
                   {:ok,
                    %{
                      "follow_up" => %{
                        "urls" => [rej_url, direct_url, direct2_url],
                        "queries" => ["Nimbus hop2 query"]
                      }
                    }}
                 else
                   assert Enum.map(input["candidates"], & &1["url"]) == [
                            main_url,
                            second_url,
                            direct_url
                          ]

                   assert by_url[direct_url] =~ "DIRECT_32K_FACT"
                   assert String.length(by_url[direct_url]) == 32_000

                   {:ok,
                    %{
                      "candidate" => %{
                        "url" => main_url,
                        "title" => "Nimbus v4.2 GA",
                        "interest_term" => "Nimbus",
                        "event_date" => nil,
                        "supporting_urls" => [direct_url],
                        "why_now" => "Found deep fact at 27.5k"
                      }
                    }}
                 end
               end,
               enqueue_check_fn: fn _ -> :ok end
             )

    assert item1["url"] == main_url
    st1 = Agent.get(log1, & &1)
    assert st1.reads == [{[main_url, second_url], 32_000}, {[direct_url], 32_000}]
    assert length(st1.decides) == 2

    refute Enum.any?(
             Map.values(Enum.at(st1.decides, 1)["questions"]),
             &String.contains?(&1["instructions"], rej_url)
           )

    # 2. 1+2 shared 3-page budget + mixed-batch low-score URL excluded from direct follow_up.urls.
    day2 = DateTime.add(now, 25 * 3_600, :second)
    {:ok, log2} = Agent.start_link(fn -> [] end)

    assert {:ok, :silent_filtered} =
             ProactiveDreamer.run(c.ws, c.profile,
               now: day2,
               decide_ctx: c.ctx,
               plan_fn: fn _ -> {:ok, %{"queries" => ["Nimbus 1+2"]}} end,
               search_fn: fn
                 "Nimbus 1+2" ->
                   {:ok,
                    [
                      %{"url" => main_url, "title" => "Main", "text" => "Only keeper"},
                      %{"url" => rej_url, "title" => "Noise", "text" => "Drop"}
                    ]}

                 _ ->
                   {:ok,
                    [
                      %{"url" => mixed_bad_url, "title" => "Mixed Bad", "text" => "Spam"},
                      %{"url" => q_good_url, "title" => "Query Good", "text" => "Credible"},
                      %{"url" => third_url, "title" => "Query Extra", "text" => "Overflow"}
                    ]}
               end,
               decide_fn: fn args ->
                 answers =
                   Map.new(args["questions"], fn {k, %{"instructions" => ins}} ->
                     score =
                       cond do
                         String.contains?(ins, main_url) -> 2_800
                         String.contains?(ins, rej_url) -> 500
                         String.contains?(ins, mixed_bad_url) -> 700
                         String.contains?(ins, q_good_url) -> 2_500
                         String.contains?(ins, third_url) -> 1_900
                       end

                     {k, %{"type" => "score", "score_milli" => score}}
                   end)

                 {:ok, %{"answers" => answers}}
               end,
               read_fn: fn urls, _ms, chars ->
                 Agent.update(log2, &(&1 ++ [{urls, chars}]))
                 default_read_fn(urls, 5_000)
               end,
               select_fn: fn input ->
                 if input["canFollowUp"] do
                   {:ok,
                    %{
                      "follow_up" => %{
                        "urls" => [mixed_bad_url, direct_url],
                        "queries" => ["Nimbus mixed check"]
                      }
                    }}
                 else
                   assert Enum.map(input["candidates"], & &1["url"]) == [
                            main_url,
                            direct_url,
                            q_good_url
                          ]

                   {:ok, %{"candidate" => nil}}
                 end
               end
             )

    assert Agent.get(log2, & &1) == [{[main_url], 32_000}, {[direct_url, q_good_url], 32_000}]
  end

  test "PR-4: 8 oversized URL + CJK candidates and JSON-escape overflow auto-pop tail and strictly pass Decide.validate/1",
       c do
    write_closed_portrait(
      c,
      """
      <!-- comma:portrait -->
      - 关于你 · 职责: 维护 Nimbus 书法应用 · 2027-01-01 · watch: term:Nimbus
      <!-- /comma:portrait -->
      """
    )

    now = ~U[2027-01-02 10:00:00Z]
    {:ok, seen_args} = Agent.start_link(fn -> [] end)

    # 1. End-to-end Dreamer run with 9 candidates across 3 queries -> capped to 8 & passes Decide.validate/1.
    batch_cands =
      for q_idx <- 1..3, into: %{} do
        rows =
          for j <- 1..3 do
            i = (q_idx - 1) * 3 + j

            %{
              "url" => "https://docs.example.com/guide/#{i}/nimbus-release",
              "title" => "长标题#{i} 墨韵更新",
              "excerpt" => "长摘要#{i} " <> String.duplicate("碑", 40)
            }
          end

        {"Nimbus cjk #{q_idx}", rows}
      end

    assert {:ok, :silent_filtered} =
             ProactiveDreamer.run(c.ws, c.profile,
               now: now,
               decide_ctx: c.ctx,
               plan_fn: fn _ ->
                 {:ok, %{"queries" => ["Nimbus cjk 1", "Nimbus cjk 2", "Nimbus cjk 3"]}}
               end,
               search_fn: fn q -> {:ok, Map.fetch!(batch_cands, q)} end,
               decide_fn: fn args ->
                 Agent.update(seen_args, &(&1 ++ [args]))
                 qs = args["questions"]

                 answers =
                   Map.new(qs, fn {k, _} -> {k, %{"type" => "score", "score_milli" => 2_000}} end)

                 {:ok, %{"answers" => answers}}
               end,
               read_fn: &default_read_fn/2,
               select_fn: fn _ -> {:ok, %{"candidate" => nil}} end
             )

    assert [args1] = Agent.get(seen_args, & &1)
    assert :ok = SalixAgent.Decide.validate(args1)
    assert byte_size(Jason.encode!(args1)) <= 12 * 1024
    assert Map.keys(args1["state"]) == ["anchor"]
    assert map_size(args1["questions"]) == 8

    # 2. 8 oversized URL (>320B) + CJK title (>160B) + CJK excerpt (>360B) candidates are UTF-8 sliced & pass validate/1.
    anchor = %{"kind" => "duty", "terms" => ["Nimbus"], "context" => "维护 Nimbus 书法应用"}

    oversized_cjk =
      for i <- 1..8 do
        %{
          "url" =>
            "https://docs.example.com/guide/#{i}/" <> String.duplicate("release-notes-", 26),
          "title" => "长标题#{i}" <> String.duplicate("墨", 100),
          "excerpt" => "长摘要#{i}" <> String.duplicate("碑", 200)
        }
      end

    {:ok, cap_box} = Agent.start_link(fn -> nil end)

    assert {:jev_ok, kept_cjk, _rej} =
             ProactiveDreamer.prescreen_candidates(oversized_cjk, anchor, {:ok, c.ctx}, fn args ->
               Agent.update(cap_box, fn _ -> args end)
               qs = args["questions"]

               {:ok,
                %{
                  "answers" =>
                    Map.new(qs, fn {k, _} -> {k, %{"type" => "score", "score_milli" => 2_000}} end)
                }}
             end)

    cjk_args = Agent.get(cap_box, & &1)
    assert :ok = SalixAgent.Decide.validate(cjk_args)
    assert byte_size(Jason.encode!(cjk_args)) <= 12 * 1024
    assert Map.keys(cjk_args["state"]) == ["anchor"]
    assert map_size(cjk_args["questions"]) in 6..8
    assert length(kept_cjk) == map_size(cjk_args["questions"])

    for {_k, %{"instructions" => ins}} <- cjk_args["questions"] do
      assert String.valid?(ins)
      refute String.contains?(ins, String.duplicate("墨", 60))
      refute String.contains?(ins, String.duplicate("碑", 130))
    end

    # 3. 8 heavily JSON-escaped candidates exceed 12 KiB -> pops tail & rebuilds questions until Decide.validate/1 passes.
    escaped_cands =
      for i <- 1..8 do
        %{
          "url" => "https://docs.example.com/esc/#{i}/" <> String.duplicate("release-notes-", 26),
          "title" => String.duplicate("\"", 160),
          "excerpt" => String.duplicate("\"", 360)
        }
      end

    assert {:jev_ok, kept_esc, _rej} =
             ProactiveDreamer.prescreen_candidates(escaped_cands, anchor, {:ok, c.ctx}, fn args ->
               Agent.update(cap_box, fn _ -> args end)
               qs = args["questions"]

               {:ok,
                %{
                  "answers" =>
                    Map.new(qs, fn {k, _} -> {k, %{"type" => "score", "score_milli" => 2_000}} end)
                }}
             end)

    esc_args = Agent.get(cap_box, & &1)
    assert :ok = SalixAgent.Decide.validate(esc_args)
    assert byte_size(Jason.encode!(esc_args)) <= 12 * 1024
    assert Map.keys(esc_args["state"]) == ["anchor"]
    assert map_size(esc_args["questions"]) in 1..7
    assert length(kept_esc) == map_size(esc_args["questions"])

    # 4. Impossible anchor (> 12 KiB by itself) pops to empty and fails open without calling decide_fn.
    huge_anchor = %{
      "kind" => "duty",
      "terms" => ["Nimbus"],
      "context" => String.duplicate("x", 13_000)
    }

    huge_calls = :counters.new(1, [])

    assert {:fallback, ^oversized_cjk, _} =
             ProactiveDreamer.prescreen_candidates(
               oversized_cjk,
               huge_anchor,
               {:ok, c.ctx},
               fn _ ->
                 :counters.add(huge_calls, 1, 1)
                 {:ok, %{}}
               end
             )

    assert :counters.get(huge_calls, 1) == 0
  end

  test "PR-4: Jev 429, timeout, bad payload, and missing ctx degrade to shallow 8k and send maxCharacters=8_000 to Web.contents",
       c do
    write_closed_portrait(
      c,
      """
      <!-- comma:portrait -->
      - 关于你 · 职责: 维护 Nimbus 书法应用 · 2027-01-01 · watch: term:Nimbus
      <!-- /comma:portrait -->
      """
    )

    now = ~U[2027-01-02 10:00:00Z]

    urls =
      for i <- 1..4, do: "https://docs.example.com/fallback-#{i}"

    search_hits = Enum.map(urls, &%{"url" => &1, "title" => "Doc #{&1}", "text" => "Summary"})
    long_12k = String.duplicate("X", 12_000)

    # 1. 429, timeout, malformed payload, and missing ctx all fail open to 3 URLs @ 8,000 chars.
    missing_ctx_calls = :counters.new(1, [])

    cases = [
      {:rate_limited, c.ctx, fn _ -> {:error, "rate_limited"} end},
      {:timeout, c.ctx, fn _ -> {:error, "timeout"} end},
      {:malformed, c.ctx,
       fn _ -> {:ok, %{"answers" => %{"c0" => %{"score_milli" => "bad"}}}} end},
      {:missing_ctx, nil,
       fn _ ->
         :counters.add(missing_ctx_calls, 1, 1)
         {:ok, %{}}
       end}
    ]

    for {{_label, d_ctx, d_fn}, idx} <- Enum.with_index(cases) do
      run_now = DateTime.add(now, idx * 25 * 3_600, :second)

      assert {:ok, :silent_filtered} =
               ProactiveDreamer.run(c.ws, c.profile,
                 now: run_now,
                 decide_ctx: d_ctx,
                 decide_fn: d_fn,
                 plan_fn: fn _ -> {:ok, %{"queries" => ["Nimbus fallback"]}} end,
                 search_fn: fn _ -> {:ok, search_hits} end,
                 read_fn: fn req_urls, _ms, chars ->
                   assert length(req_urls) == 3
                   assert chars == 8_000
                   {:ok, Enum.map(req_urls, &%{"url" => &1, "text" => long_12k})}
                 end,
                 select_fn: fn input ->
                   assert length(input["candidates"]) == 3

                   assert Enum.all?(
                            input["candidates"],
                            &(String.length(&1["pageText"]) == 8_000)
                          )

                   {:ok, %{"candidate" => nil}}
                 end
               )
    end

    assert :counters.get(missing_ctx_calls, 1) == 0

    # 2. Default read_fn hits real Web.contents -> sends maxCharacters=8_000 on 429 and 32_000 on Jev ok.
    {:ok, exa_reqs} = Agent.start_link(fn -> [] end)

    exa_plug = fn conn, _opts ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      body = Jason.decode!(raw)
      Agent.update(exa_reqs, &[body | &1])

      results =
        Enum.map(
          body["urls"],
          &%{"url" => &1, "title" => "Mock", "text" => String.duplicate("M", 9_000)}
        )

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, Jason.encode!(%{"results" => results}))
    end

    port =
      Enum.find_value(1..10, fn _ ->
        p = 42_000 + :erlang.phash2(SystemsRuntime.Proc.make_ref(), 18_000)

        case start_supervised(
               {Bandit, plug: exa_plug, port: p, thousand_island_options: [num_acceptors: 2]},
               id: {:pr4_bandit, p}
             ) do
          {:ok, _} -> p
          {:error, _} -> nil
        end
      end)

    prev_base = SystemsRuntime.get_env(:salix_agent, :exa_base_url)
    prev_key = SystemsRuntime.get_env(:salix_agent, :exa_api_key)
    SystemsRuntime.put_env(:salix_agent, :exa_base_url, "http://127.0.0.1:#{port}")
    SystemsRuntime.put_env(:salix_agent, :exa_api_key, "pr4-test-key")

    on_exit(fn ->
      if prev_base,
        do: SystemsRuntime.put_env(:salix_agent, :exa_base_url, prev_base),
        else: SystemsRuntime.delete_env(:salix_agent, :exa_base_url)

      if prev_key,
        do: SystemsRuntime.put_env(:salix_agent, :exa_api_key, prev_key),
        else: SystemsRuntime.delete_env(:salix_agent, :exa_api_key)
    end)

    hit = [
      %{
        "url" => "https://docs.example.com/live-default-read",
        "title" => "Live",
        "text" => "Summary"
      }
    ]

    assert {:ok, :silent_filtered} =
             ProactiveDreamer.run(c.ws, c.profile,
               now: DateTime.add(now, 5 * 25 * 3_600, :second),
               decide_ctx: c.ctx,
               decide_fn: fn _ -> {:error, "rate_limited"} end,
               plan_fn: fn _ -> {:ok, %{"queries" => ["Nimbus real contents fallback"]}} end,
               search_fn: fn _ -> {:ok, hit} end,
               select_fn: fn input ->
                 assert String.length(hd(input["candidates"])["pageText"]) == 8_000
                 {:ok, %{"candidate" => nil}}
               end
             )

    assert hd(Agent.get(exa_reqs, & &1))["text"]["maxCharacters"] == 8_000

    assert {:ok, :silent_filtered} =
             ProactiveDreamer.run(c.ws, c.profile,
               now: DateTime.add(now, 6 * 25 * 3_600, :second),
               decide_ctx: c.ctx,
               decide_fn: fn _ ->
                 {:ok, %{"answers" => %{"c0" => %{"type" => "score", "score_milli" => 2_500}}}}
               end,
               plan_fn: fn _ -> {:ok, %{"queries" => ["Nimbus real contents deep"]}} end,
               search_fn: fn _ -> {:ok, hit} end,
               select_fn: fn input ->
                 assert String.length(hd(input["candidates"])["pageText"]) == 9_000
                 {:ok, %{"candidate" => nil}}
               end
             )

    assert hd(Agent.get(exa_reqs, & &1))["text"]["maxCharacters"] == 32_000
  end

  test "PR-4: safe_ctx blocks percent-encoded email while public tech results with /v1/projects/... and @google-cloud/vertexai are preserved",
       c do
    now = ~U[2027-01-02 10:00:00Z]
    owner_principal = SalixAgent.Principal.encode!({:comma_user, c.user["id"]})

    write_closed_portrait(
      c,
      """
      <!-- comma:portrait -->
      - 关于你 · 职责: 维护 Nimbus SDK alice%40example.com 内部跟进 · 2027-01-01 · watch: term:Nimbus
      <!-- /comma:portrait -->
      """
    )

    {:ok, _} =
      SalixStore.Loops.create(%{
        "id" => "loop-enc-#{SystemsRuntime.Proc.unique_integer([:positive])}",
        "tenant_id" => c.ws["salix_tenant_id"],
        "group_id" => c.group,
        "agent_id" => c.agent,
        "session_id" => c.ctx.session_id,
        "name" => "alice%40example.com Nimbus 监控",
        "trigger" => %{"type" => "interval"},
        "status" => "active",
        "elf_sha256" => String.duplicate("d", 64),
        "elf_path" => "/loops/enc.elf",
        "config" => %{},
        "ifc" => %{"creator" => owner_principal},
        "created_at" => DateTime.to_unix(now, :millisecond)
      })

    tech_url = "https://cloud.example.com/vertex/v1/projects/changelog"

    assert {:ok, {:recorded, item}} =
             ProactiveDreamer.run(c.ws, c.profile,
               now: now,
               decide_ctx: c.ctx,
               plan_fn: fn input ->
                 refute to_string(get_in(input, ["anchor", "context"]) || "") =~ "alice"
                 refute Map.has_key?(input, "activeLoops")
                 {:ok, %{"queries" => ["Nimbus vertexai sdk"]}}
               end,
               search_fn: fn _ ->
                 {:ok,
                  [
                    %{
                      "url" => tech_url,
                      "title" => "@google-cloud/vertexai v1.9 release",
                      "text" => "Supports POST /v1/projects/acme/locations/global batch API"
                    }
                  ]}
               end,
               decide_fn: fn args ->
                 refute to_string(get_in(args, ["state", "anchor", "context"]) || "") =~ "alice"
                 ins = args["questions"]["c0"]["instructions"]
                 assert ins =~ "@google-cloud/vertexai"
                 assert ins =~ "/v1/projects/acme/locations/global"
                 {:ok, %{"answers" => %{"c0" => %{"type" => "score", "score_milli" => 2_600}}}}
               end,
               read_fn: fn [^tech_url], _ms, 32_000 ->
                 {:ok,
                  [
                    %{
                      "url" => tech_url,
                      "text" =>
                        "@google-cloud/vertexai v1.9 adds /v1/projects/acme/locations/global"
                    }
                  ]}
               end,
               select_fn: fn input ->
                 assert [cand] = input["candidates"]
                 assert cand["url"] == tech_url

                 {:ok,
                  %{
                    "candidate" => %{
                      "url" => tech_url,
                      "title" => "@google-cloud/vertexai v1.9 release",
                      "interest_term" => "Nimbus",
                      "event_date" => nil,
                      "why_now" => "New /v1/projects endpoint in @google-cloud/vertexai"
                    }
                  }}
               end,
               enqueue_check_fn: fn _ -> :ok end
             )

    assert item["url"] == tech_url
    assert item["title"] =~ "@google-cloud/vertexai"
    assert item["excerpt"] =~ "/v1/projects/acme/locations/global"
  end

  test "PR-4 R1: single/double percent-encoded private loop identifiers never leak into anchor terms, context, or Jev",
       c do
    now = ~U[2027-01-02 10:00:00Z]
    owner_principal = SalixAgent.Principal.encode!({:comma_user, c.user["id"]})

    for {suffix, name} <- [
          {"single", "alice%40corp-priv.invalid Nimbus 监控"},
          {"double", "alice%2540corp-priv.invalid Nimbus 监控"},
          {"path", "%2FUsers%2FOrchid%2FClientZ Nimbus 监控"},
          {"cjk_path", "监控%2FUsers%2FOrchid%2FClientZ Nimbus"},
          {"cjk_colon_path", "Nimbus 监控:%2FUsers%2FOrchid%2FClientZ"},
          {"cjk_double", "监控%252FUsers%252FOrchid%252FClientZ Nimbus"},
          {"file_uri", "file%3A%2F%2F%2FUsers%2FOrchid%2FClientZ Nimbus"}
        ] do
      {:ok, _} =
        SalixStore.Loops.create(%{
          "id" => "loop-r1-#{suffix}-#{SystemsRuntime.Proc.unique_integer([:positive])}",
          "tenant_id" => c.ws["salix_tenant_id"],
          "group_id" => c.group,
          "agent_id" => c.agent,
          "session_id" => c.ctx.session_id,
          "name" => name,
          "trigger" => %{"type" => "interval"},
          "status" => "active",
          "elf_sha256" => String.duplicate("e", 64),
          "elf_path" => "/loops/r1.elf",
          "config" => %{},
          "ifc" => %{"creator" => owner_principal},
          "created_at" => DateTime.to_unix(now, :millisecond)
        })
    end

    # Public slash & HTTPS URLs (including CJK / percent-encoded paths) remain allowed,
    # while colon-prefixed paths and emails embedded in URLs are blocked.
    refute CommaWeb.StandingMemoryAdapter.contains_private_path_or_email?("Nimbus iPad/iPhone")

    refute CommaWeb.StandingMemoryAdapter.contains_private_path_or_email?(
             "https://apps.apple.com/cn/app/id999001"
           )

    refute CommaWeb.StandingMemoryAdapter.contains_private_path_or_email?(
             "Nimbus https://docs.example.com/文档/api/path"
           )

    refute CommaWeb.StandingMemoryAdapter.contains_private_path_or_email?(
             "Nimbus https://docs.example.com/%E6%96%87%E6%A1%A3/api/path"
           )

    assert CommaWeb.StandingMemoryAdapter.contains_private_path_or_email?(
             "logs:/Users/alice/work"
           )

    assert CommaWeb.StandingMemoryAdapter.contains_private_path_or_email?(
             "https://news.example.com/people/alice@example.com"
           )

    # With ONLY encoded-private Loops and no clean anchors, Dreamer produces 0 anchors & 0 outbound calls.
    assert CommaWeb.StandingMemoryAdapter.discovery_anchors(c.ws) == []
    plan_calls = :counters.new(1, [])

    assert {:ok, :no_interests} =
             ProactiveDreamer.run(c.ws, c.profile,
               now: now,
               decide_ctx: c.ctx,
               plan_fn: fn _ ->
                 :counters.add(plan_calls, 1, 1)
                 {:ok, %{"queries" => []}}
               end
             )

    assert :counters.get(plan_calls, 1) == 0

    # Even with a clean portrait anchor, encoded-private Loops, portrait fragments, and sanitize_queries never leak.
    write_closed_portrait(
      c,
      """
      <!-- comma:portrait -->
      - 关于你 · 职责: 维护 Nimbus 监控%2FUsers%2FOrchid%2FClientZ 监控%252FUsers%252FOrchid%252FClientZ file%3A%2F%2F%2FUsers%2FOrchid%2FClientZ alice%2540corp-priv.invalid · 2027-01-01 · watch: term:Nimbus, term:alice%40corp-priv.invalid
      <!-- /comma:portrait -->
      """
    )

    {:ok, outbound} = Agent.start_link(fn -> [] end)

    assert {:ok, :silent_filtered} =
             ProactiveDreamer.run(c.ws, c.profile,
               now: now,
               decide_ctx: c.ctx,
               plan_fn: fn input ->
                 Agent.update(outbound, &[input | &1])

                 {:ok,
                  %{
                    "queries" => [
                      "监控%2FUsers%2FOrchid%2FClientZ Nimbus",
                      "Nimbus 监控:%2FUsers%2FOrchid%2FClientZ",
                      "监控%252FUsers%252FOrchid%252FClientZ Nimbus",
                      "file%3A%2F%2F%2FUsers%2FOrchid%2FClientZ Nimbus",
                      "Nimbus iPad/iPhone release",
                      "Nimbus https://docs.example.com/%E6%96%87%E6%A1%A3/api/path"
                    ]
                  }}
               end,
               search_fn: fn q ->
                 Agent.update(outbound, &[%{query: q} | &1])

                 {:ok,
                  [
                    %{
                      "url" => "https://docs.nimbus.example/release",
                      "title" => "Nimbus",
                      "text" => "OK"
                    }
                  ]}
               end,
               decide_fn: fn args ->
                 Agent.update(outbound, &[args | &1])
                 {:ok, %{"answers" => %{"c0" => %{"type" => "score", "score_milli" => 2_500}}}}
               end,
               read_fn: &default_read_fn/2,
               select_fn: fn _ -> {:ok, %{"candidate" => nil}} end
             )

    items = Agent.get(outbound, &Enum.reverse/1)

    assert Enum.filter(items, &Map.has_key?(&1, :query)) == [
             %{query: "Nimbus iPad/iPhone release"},
             %{query: "Nimbus https://docs.example.com/%E6%96%87%E6%A1%A3/api/path"}
           ]

    payloads = Jason.encode!(items)

    for leak <- ["alice", "40corp", "corp-priv", "Orchid", "ClientZ", "Users", "file://"] do
      refute payloads =~ leak
    end
  end

  test "PR-4 R3: colon-prefixed encoded path loop is blocked while CJK HTTPS URL loops enter plan stripped cleanly",
       c do
    now = ~U[2027-01-02 10:00:00Z]
    owner_principal = SalixAgent.Principal.encode!({:comma_user, c.user["id"]})

    # Single active loop with colon + percent-encoded local path yields 0 anchors and 0 plan/Jev calls.
    {:ok, _} =
      SalixStore.Loops.create(%{
        "id" => "loop-r3-colon-#{SystemsRuntime.Proc.unique_integer([:positive])}",
        "tenant_id" => c.ws["salix_tenant_id"],
        "group_id" => c.group,
        "agent_id" => c.agent,
        "session_id" => c.ctx.session_id,
        "name" => "Nimbus 监控:%2FUsers%2FOrchid%2FClientZ",
        "trigger" => %{"type" => "interval"},
        "status" => "active",
        "elf_sha256" => String.duplicate("f", 64),
        "elf_path" => "/loops/r3-colon.elf",
        "config" => %{},
        "ifc" => %{"creator" => owner_principal},
        "created_at" => DateTime.to_unix(now, :millisecond)
      })

    assert CommaWeb.StandingMemoryAdapter.discovery_anchors(c.ws) == []
    plan_calls = :counters.new(1, [])
    jev_calls = :counters.new(1, [])

    assert {:ok, :no_interests} =
             ProactiveDreamer.run(c.ws, c.profile,
               now: now,
               decide_ctx: c.ctx,
               plan_fn: fn _ ->
                 :counters.add(plan_calls, 1, 1)
                 {:ok, %{"queries" => []}}
               end,
               decide_fn: fn _ ->
                 :counters.add(jev_calls, 1, 1)
                 {:ok, %{"answers" => %{}}}
               end
             )

    assert :counters.get(plan_calls, 1) == 0
    assert :counters.get(jev_calls, 1) == 0

    # Active loops with CJK and percent-encoded HTTPS URLs pass and strip URL refs before plan
    # while the colon-prefixed encoded path loop stays filtered out.
    for {suffix, name} <- [
          {"zh_url", "Nimbus https://docs.example.com/文档/api/path"},
          {"pct_url", "Nimbus https://docs.example.com/%E6%96%87%E6%A1%A3/api/path"}
        ] do
      {:ok, _} =
        SalixStore.Loops.create(%{
          "id" => "loop-r3-#{suffix}-#{SystemsRuntime.Proc.unique_integer([:positive])}",
          "tenant_id" => c.ws["salix_tenant_id"],
          "group_id" => c.group,
          "agent_id" => c.agent,
          "session_id" => c.ctx.session_id,
          "name" => name,
          "trigger" => %{"type" => "interval"},
          "status" => "active",
          "elf_sha256" => String.duplicate("a", 64),
          "elf_path" => "/loops/r3-ok.elf",
          "config" => %{},
          "ifc" => %{"creator" => owner_principal},
          "created_at" => DateTime.to_unix(now, :millisecond)
        })
    end

    anchors = CommaWeb.StandingMemoryAdapter.discovery_anchors(c.ws)
    assert length(anchors) == 2

    for a <- anchors do
      assert a.terms == ["Nimbus"]
      refute to_string(a.context) =~ "https://"
      refute to_string(a.context) =~ "docs.example.com"
    end

    {:ok, seen_plan} = Agent.start_link(fn -> nil end)

    assert {:ok, :silent_no_results} =
             ProactiveDreamer.run(c.ws, c.profile,
               now: now,
               decide_ctx: c.ctx,
               plan_fn: fn input ->
                 Agent.update(seen_plan, fn _ -> input end)

                 {:ok,
                  %{
                    "queries" => [
                      "Nimbus 监控:%2FUsers%2FOrchid%2FClientZ",
                      "Nimbus https://docs.example.com/文档/api/path"
                    ]
                  }}
               end,
               search_fn: fn q ->
                 assert q == "Nimbus https://docs.example.com/文档/api/path"
                 {:ok, []}
               end
             )

    plan_input = Agent.get(seen_plan, & &1)
    assert plan_input["anchor"]["terms"] == ["Nimbus"]
    refute Jason.encode!(plan_input) =~ "docs.example.com"
  end

  test "PR-4 R1: Hop-1 failed read still consumes deep-read slot and skips retry, and Hop-2 mixed fallback degrades batch to 8k",
       c do
    write_closed_portrait(
      c,
      """
      <!-- comma:portrait -->
      - 关于你 · 职责: 维护 Nimbus 书法应用 · 2027-01-01 · watch: term:Nimbus
      <!-- /comma:portrait -->
      """
    )

    now = ~U[2027-01-02 10:00:00Z]
    url_a = "https://docs.example.com/hop1-a"
    url_b = "https://docs.example.com/hop1-b-fails"
    url_c = "https://docs.example.com/hop2-c"
    url_d = "https://docs.example.com/hop2-d"

    # 1. Hop-1 requests [A, B], only A returns body -> rem_slots = 3 - 2 = 1 (not 2),
    #    and failed B is skipped in Hop-2 even if requested in follow_up.urls or returned by search.
    {:ok, req_log} = Agent.start_link(fn -> [] end)

    assert {:ok, :silent_filtered} =
             ProactiveDreamer.run(c.ws, c.profile,
               now: now,
               decide_ctx: c.ctx,
               plan_fn: fn _ -> {:ok, %{"queries" => ["Nimbus hop1 fail"]}} end,
               search_fn: fn
                 "Nimbus hop1 fail" ->
                   {:ok,
                    [
                      %{"url" => url_a, "title" => "A", "text" => "Good A"},
                      %{"url" => url_b, "title" => "B", "text" => "Good B"}
                    ]}

                 _ ->
                   {:ok,
                    [
                      %{"url" => url_b, "title" => "B retry", "text" => "Failed earlier"},
                      %{"url" => url_d, "title" => "D", "text" => "Extra D"}
                    ]}
               end,
               decide_fn: fn args ->
                 qs = args["questions"]

                 {:ok,
                  %{
                    "answers" =>
                      Map.new(qs, fn {k, _} ->
                        {k, %{"type" => "score", "score_milli" => 2_500}}
                      end)
                  }}
               end,
               read_fn: fn urls, _ms, chars ->
                 Agent.update(req_log, &(&1 ++ [{urls, chars}]))

                 {:ok,
                  Enum.reject(urls, &(&1 == url_b))
                  |> Enum.map(&%{"url" => &1, "text" => "Body #{&1}"})}
               end,
               select_fn: fn input ->
                 if input["canFollowUp"] do
                   {:ok,
                    %{
                      "follow_up" => %{
                        "urls" => [url_b, url_c, url_d],
                        "queries" => ["Nimbus hop2"]
                      }
                    }}
                 else
                   {:ok, %{"candidate" => nil}}
                 end
               end
             )

    reads = Agent.get(req_log, & &1)
    assert reads == [{[url_a, url_b], 32_000}, {[url_c], 32_000}]
    all_requested = Enum.flat_map(reads, &elem(&1, 0))
    assert length(all_requested) == 3
    assert Enum.count(all_requested, &(&1 == url_b)) == 1

    # 2. Hop-2 mixed batch (direct C + search extra D) when Hop-2 Jev times out -> whole batch reads at 8,000 chars.
    day2 = DateTime.add(now, 25 * 3_600, :second)
    {:ok, mix_log} = Agent.start_link(fn -> [] end)
    jev_calls = :counters.new(1, [])

    assert {:ok, :silent_filtered} =
             ProactiveDreamer.run(c.ws, c.profile,
               now: day2,
               decide_ctx: c.ctx,
               plan_fn: fn _ -> {:ok, %{"queries" => ["Nimbus mix fallback"]}} end,
               search_fn: fn
                 "Nimbus mix fallback" ->
                   {:ok, [%{"url" => url_a, "title" => "A", "text" => "Good A"}]}

                 _ ->
                   {:ok, [%{"url" => url_d, "title" => "D unscreened", "text" => "Search hit D"}]}
               end,
               decide_fn: fn args ->
                 n = :counters.get(jev_calls, 1) + 1
                 :counters.add(jev_calls, 1, 1)

                 if n == 1 do
                   qs = args["questions"]

                   {:ok,
                    %{
                      "answers" =>
                        Map.new(qs, fn {k, _} ->
                          {k, %{"type" => "score", "score_milli" => 2_700}}
                        end)
                    }}
                 else
                   {:error, "timeout"}
                 end
               end,
               read_fn: fn urls, _ms, chars ->
                 Agent.update(mix_log, &(&1 ++ [{urls, chars}]))
                 {:ok, Enum.map(urls, &%{"url" => &1, "text" => String.duplicate("Z", 12_000)})}
               end,
               select_fn: fn input ->
                 if input["canFollowUp"] do
                   {:ok,
                    %{"follow_up" => %{"urls" => [url_c], "queries" => ["Nimbus hop2 timeout"]}}}
                 else
                   by_url = Map.new(input["candidates"], &{&1["url"], &1["pageText"]})
                   assert String.length(by_url[url_c]) == 8_000
                   assert String.length(by_url[url_d]) == 8_000
                   {:ok, %{"candidate" => nil}}
                 end
               end
             )

    assert Agent.get(mix_log, & &1) == [{[url_a], 32_000}, {[url_c, url_d], 8_000}]
  end
end
