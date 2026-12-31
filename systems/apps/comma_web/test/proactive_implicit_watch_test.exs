defmodule CommaWeb.ProactiveImplicitWatchTest do
  use Comma.DataCase, async: false

  alias Comma.Data.{Workspace, WorkspaceMembership}
  alias CommaWeb.{HomeMail, ProactiveEvidence, ProactiveNotebook, ProactiveWatch}
  alias SalixIM.{ConversationServer, Conversations, MailInteraction}
  alias SalixStore.{Ids, Loops}

  @day_ms 86_400_000

  setup do
    old =
      for {app, key} <- [
            {:salix_store, :s3_backend},
            {:salix_agent, :llm},
            {:salix_agent, :loop_authorization_adapter},
            {:salix_agent, :proactive_adapter},
            {:salix_agent, :schedules_mod}
          ],
          do: {app, key, SystemsRuntime.get_env(app, key)}

    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
    SystemsRuntime.put_env(:salix_agent, :llm, SalixAgent.LLM.Mock)
    SalixAgent.LLM.Mock.script([])
    SystemsRuntime.put_env(:salix_agent, :loop_authorization_adapter, ProactiveWatch)
    SystemsRuntime.put_env(:salix_agent, :proactive_adapter, CommaWeb.Proactive)
    SystemsRuntime.put_env(:salix_agent, :schedules_mod, SalixCluster.Schedules)

    if SystemsRuntime.Proc.whereis(SalixStore.S3.Fake),
      do: SalixStore.S3.Fake.reset(),
      else: start_supervised!(SalixStore.S3.Fake)

    SalixAgent.TestSupport.configure_control_fixtures!()

    on_exit(fn ->
      SalixAgent.TestSupport.stop_all_agents()

      Enum.each(old, fn {app, key, value} ->
        if is_nil(value),
          do: SystemsRuntime.delete_env(app, key),
          else: SystemsRuntime.put_env(app, key, value)
      end)
    end)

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
        "email" => "implicit-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
      })

    workspace =
      Comma.Repo.insert!(
        Workspace.changeset(%Workspace{}, %{
          id: "wsp_imp_#{SystemsRuntime.Proc.unique_integer([:positive])}",
          owner_user_id: user["id"],
          salix_tenant_id: tenant,
          salix_group_id: group,
          group_generation: "test",
          salix_router_agent_id: router["agent_id"],
          salix_worker_agent_id: Ids.new_agent_id(group),
          billing_owner_id: "implicit-test-#{tenant}",
          name: "Implicit",
          status: "active"
        })
      )

    Comma.Repo.insert!(
      WorkspaceMembership.changeset(%WorkspaceMembership{}, %{
        workspace_id: workspace.id,
        user_id: user["id"],
        role: "owner",
        status: "active"
      })
    )

    {:ok, %{"conversation_id" => home}} = SalixIM.RouterConversationInput.ensure(group)

    ctx = %{
      agent_id: router["agent_id"],
      session_id: router["router_session_id"],
      tenant_id: tenant,
      group_id: group,
      billing_context: %{},
      tool_call_id: "tc_#{SystemsRuntime.Proc.unique_integer([:positive])}",
      acting:
        {:person,
         %{
           "provider" => "internal",
           "participant_id" => user["id"],
           "source_actor_type" => "user"
         }, nil}
    }

    {:ok, %{user: user, workspace: workspace, home: home, ctx: ctx}}
  end

  defp router_inputs(f) do
    {:ok, messages} =
      Conversations.list_group_conversation_messages(f.ctx.group_id, f.home, limit: 1_000)

    Enum.filter(messages, &is_map(&1["agent_input"]))
  end

  defp insert_watch!(f, key, opts) do
    implicit? = Keyword.get(opts, :implicit, true)
    status = Keyword.get(opts, :status, "active")
    now = SystemsClock.system_time(:millisecond)
    ends_at = Keyword.get(opts, :ends_at, if(implicit?, do: now + 30 * @day_ms, else: nil))
    max_runs = Keyword.get(opts, :max_runs, if(implicit?, do: 6, else: nil))
    intent = Keyword.get(opts, :intent, "关注河昱雅颂府与同华玥府官方公示进展")
    source_ref = Keyword.get(opts, :source_ref, "hz-housing:#{key}")

    source =
      Keyword.get(opts, :source, %{
        "tool" => "web.search",
        "arguments" => %{"query" => "杭州 河昱雅颂府 公示 补件"}
      })

    binding =
      %{
        "user_id" => f.user["id"],
        "workspace_id" => f.workspace.id,
        "toolkit" => "web",
        "connection_id" => "web",
        "consent_revision" => "public"
      }
      |> then(&if(implicit?, do: Map.put(&1, "implicit", true), else: &1))

    {:ok, row} =
      Loops.create(%{
        "id" => Ids.new_loop_id(),
        "tenant_id" => f.ctx.tenant_id,
        "group_id" => f.ctx.group_id,
        "agent_id" => f.ctx.agent_id,
        "session_id" => f.ctx.session_id,
        "name" => intent,
        "elf_path" => "/loops/proactive/#{key}.elf",
        "elf_sha256" => "fixture",
        "ifc" => %{"creator" => "comma_user|" <> f.user["id"]},
        "created_at" => now,
        "status" => status,
        "ends_at" => ends_at,
        "max_runs" => max_runs,
        "config" => %{
          "comma_proactive" => binding,
          "watch_id" => key,
          "source" => source,
          "source_ref" => source_ref,
          "intent" => intent,
          "poll_interval_ms" => @day_ms
        }
      })

    row
  end

  test "watch previews, loop checks and research keep Exa when the Agent uses Google", f do
    owner = self()

    base =
      SalixIM.TestSupport.BanditServer.serve_plug!(fn conn, _ ->
        send(owner, :exa)

        Req.Test.json(conn, %{
          results: [%{title: "News", url: "https://example.org", text: "update"}]
        })
      end)

    SystemsRuntime.Test.shared()
    SystemsRuntime.Test.put_env(:salix_agent, :web_search_provider, :vertex_grounding)
    SystemsRuntime.Test.put_env(:salix_agent, :exa_base_url, base)
    SystemsRuntime.Test.put_env(:salix_agent, :exa_api_key, "test-exa-key")
    row = insert_watch!(f, "search", [])
    source = row["config"]["source"]
    assert {:ok, preview} = ProactiveWatch.read(source, f.ctx)
    assert_received :exa

    loop = Map.merge(f.ctx, %{loop_id: row["id"], incarnation: row["incarnation"] || 0})

    assert {:ok, %{"content" => content}} =
             SalixAgent.Loops.Capabilities.call(loop, "web.search", source["arguments"])

    assert content == ProactiveWatch.project_result(row, "web.search", preview["text"])
    assert_received :exa

    snap = %{pool_docs: [], station_docs: [], memory_docs: [], slack_grant: nil}
    env = CommaWeb.ProactiveResearch.from_runtime(f.workspace, f.ctx, %{sources: []}, nil, snap)
    assert [%{"url" => "https://example.org"}] = env.web_search.("news")
    assert_received :exa
  end

  describe "official host verification and safe query sanitization" do
    test "classifies official primary portals vs secondary repost hosts" do
      assert ProactiveWatch.official_source_url?("https://www.hzsc.com.cn/detail?id=20261130")

      assert ProactiveWatch.official_source_url?(
               "https://zjj.hangzhou.gov.cn/art/2026/11/30/art_1229.html"
             )

      assert ProactiveWatch.official_source_url?("https://travel.state.gov/content/visas.html")
      assert ProactiveWatch.official_source_url?("https://admission.tsinghua.edu.cn/notice")

      refute ProactiveWatch.official_source_url?("https://www.zhihu.com/question/123456")
      refute ProactiveWatch.official_source_url?("https://www.xiaohongshu.com/explore/abc123")
      refute ProactiveWatch.official_source_url?("https://mp.weixin.qq.com/s/abcdefg")
      refute ProactiveWatch.official_source_url?("https://bit.ly/official-notice")
      refute ProactiveWatch.official_source_url?("http://www.hzsc.com.cn/detail")
      refute ProactiveWatch.official_source_url?("https://127.0.0.1/notice")

      assert ProactiveWatch.secondary_repost_host?("zhihu.com")
      assert ProactiveWatch.secondary_repost_host?("www.xiaohongshu.com")
      assert ProactiveWatch.secondary_repost_host?("mp.weixin.qq.com")
      refute ProactiveWatch.secondary_repost_host?("www.hzsc.com.cn")
    end

    test "sanitize_public_fetch_url/2 preserves default strictness and allows safe official locator queries only when opted in" do
      official_with_query = "https://www.hzsc.com.cn/news/detail?id=20261130&page=1"
      assert :error == ProactiveEvidence.sanitize_public_fetch_url(official_with_query)

      assert {:ok, ^official_with_query} =
               ProactiveEvidence.sanitize_public_fetch_url(official_with_query,
                 allow_safe_query: true
               )

      assert {:ok, "https://zjj.hangzhou.gov.cn/?id=12345"} =
               ProactiveEvidence.sanitize_public_fetch_url(
                 "https://zjj.hangzhou.gov.cn/?id=12345#top",
                 allow_safe_query: true
               )

      assert :error ==
               ProactiveEvidence.sanitize_public_fetch_url(
                 "https://www.hzsc.com.cn/news/detail?token=secret123",
                 allow_safe_query: true
               )

      assert :error ==
               ProactiveEvidence.sanitize_public_fetch_url(
                 "https://www.hzsc.com.cn/news/detail?utm_source=wechat",
                 allow_safe_query: true
               )

      assert :error ==
               ProactiveEvidence.sanitize_public_fetch_url(
                 "https://example.com/news/detail?id=12345",
                 allow_safe_query: true
               )

      assert :error ==
               ProactiveEvidence.sanitize_public_fetch_url(
                 "https://www.zhihu.com/question?id=12345",
                 allow_safe_query: true
               )
    end
  end

  describe "implicit watch enrollment guardrails" do
    test "rejects non-daily intervals, PII queries, secondary repost URLs, invalid limits, and >5 active implicit watches",
         f do
      base = %{
        "key" => "hz-housing",
        "source_ref" => "hz-housing:heyuyasongfu",
        "intent" => "关注河昱雅颂府官方公示与补件通知",
        "implicit" => true,
        "poll_interval_ms" => @day_ms,
        "source" => %{
          "tool" => "web.search",
          "arguments" => %{"query" => "杭州 河昱雅颂府 公示 补件"}
        }
      }

      assert {:error, :invalid_implicit_watch} =
               ProactiveWatch.install(Map.put(base, "poll_interval_ms", 900_000), f.ctx)

      assert {:error, :invalid_implicit_watch} =
               ProactiveWatch.install(
                 put_in(base, ["source", "arguments", "query"], "peng@example.com 河昱雅颂府"),
                 f.ctx
               )

      assert {:error, :invalid_implicit_watch} =
               ProactiveWatch.install(
                 put_in(base, ["source", "arguments", "query"], "河昱雅颂府 13812345678"),
                 f.ctx
               )

      assert {:error, :invalid_implicit_watch} =
               ProactiveWatch.install(
                 Map.put(base, "source", %{
                   "tool" => "web.read_pages",
                   "arguments" => %{"urls" => ["https://www.zhihu.com/question/123"]}
                 }),
                 f.ctx
               )

      assert {:error, :invalid_implicit_watch} =
               ProactiveWatch.install(
                 Map.put(base, "source", %{
                   "tool" => "web.read_pages",
                   "arguments" => %{"urls" => ["https://www.xiaohongshu.com/explore/abc"]}
                 }),
                 f.ctx
               )

      now = SystemsClock.system_time(:millisecond)

      assert {:error, :invalid_implicit_watch} =
               ProactiveWatch.install(Map.put(base, "ends_at_ms", now + 120 * @day_ms), f.ctx)

      assert {:error, :invalid_implicit_watch} =
               ProactiveWatch.install(Map.put(base, "max_runs", 15), f.ctx)

      assert {:error, :invalid_implicit_watch} =
               ProactiveWatch.install(
                 Map.put(base, "source", %{
                   "tool" => "im_api.internal.read_conversation",
                   "arguments" => %{
                     "connect_id" => "internal",
                     "conversation_id" => f.home,
                     "tail" => 5
                   }
                 }),
                 f.ctx
               )

      for i <- 1..5 do
        insert_watch!(f, "implicit-slot-#{i}", implicit: true, status: "active")
      end

      assert {:error, :implicit_watch_limit_reached} =
               ProactiveWatch.install(Map.put(base, "key", "implicit-slot-6"), f.ctx)
    end
  end

  describe "implicit watch delivery, kill-switch, and Benchmark A lifecycle" do
    for deferred <- [false, true] do
      @tag :slice2_r1
      test "first verified web watch respects a muted repo, deferred=#{deferred}", f do
        source = %{
          "tool" => "web.read_pages",
          "arguments" => %{
            "urls" => [
              "https://github.com/example/other",
              "https://github.com/example/alpha/pull/1"
            ]
          }
        }

        assert {:ok, _} =
                 ProactiveWatch.source_binding(source, %{"id" => f.workspace.id}, f.user["id"])

        row = insert_watch!(f, "repo-watch", source: source)
        before = router_inputs(f)
        now = SystemsClock.system_time(:millisecond)

        mute = fn ->
          ConversationServer.configure_proactive_scope_rule(
            f.ctx.group_id,
            f.home,
            f.user["id"],
            "github_repo:example/alpha",
            "muted",
            "alpha",
            "mute",
            ack: false
          )
        end

        if unquote(deferred) do
          assert {:ok, _} =
                   ConversationServer.configure_proactive_quiet_window(
                     f.ctx.group_id,
                     f.home,
                     f.user["id"],
                     %{"from_ms" => now - 1, "until_ms" => now + 60000, "request_id" => "window"}
                   )
        else
          assert {:ok, _} = mute.()
        end

        assert {:ok, _} =
                 SalixAgent.Loops.Capabilities.deliver_notification(row, "New revision", "first")

        if unquote(deferred) do
          import Ecto.Query

          [job] =
            Comma.Repo.all(
              from(j in Oban.Job,
                where:
                  j.worker == "CommaWeb.ProactiveDeferredDelivery" and
                    fragment("?->>'group_id' = ?", j.args, ^f.ctx.group_id)
              )
            )

          assert {:ok, _} = mute.()
          assert :ok = CommaWeb.ProactiveDeferredDelivery.perform(job)
        end

        assert router_inputs(f) == before
      end
    end

    test "hands off with automatic: true and proactive_handoff: true and respects kill-switch",
         f do
      implicit_row = insert_watch!(f, "hz-housing-watch", implicit: true)
      explicit_row = insert_watch!(f, "explicit-watch", implicit: false, source_ref: "explicit-1")

      {:ok, status_before} = HomeMail.status(f.user, %{}, f.ctx.group_id)
      assert status_before["automatic_enabled"] == true
      refute Map.has_key?(status_before, "automatic_budget")

      monitor = Enum.find(status_before["monitors"], &(&1["key"] == "hz-housing-watch"))
      assert monitor["implicit"] == true
      assert is_integer(monitor["ends_at"])
      assert monitor["max_runs"] == 6

      explicit_monitor = Enum.find(status_before["monitors"], &(&1["key"] == "explicit-watch"))
      assert explicit_monitor["implicit"] == false
      assert is_nil(explicit_monitor["ends_at"])

      inputs_before = length(router_inputs(f))

      assert {:ok, %{"status" => "queued"}} =
               SalixAgent.Loops.Capabilities.deliver_notification(
                 implicit_row,
                 "杭州住保房管官网公示：河昱雅颂府摇号报名登记及补件截止 12 月 10 日 17:00 https://www.hzsc.com.cn/detail?id=20261130",
                 "notice-2026-11-30"
               )

      assert [%{"agent_input" => input}] = Enum.drop(router_inputs(f), inputs_before)
      assert input[:trusted_origin]["provider"] == "loop"
      assert input[:trusted_origin]["proactive_handoff"] == true

      {:ok, status_after} = HomeMail.status(f.user, %{}, f.ctx.group_id)

      key = MailInteraction.key("web", "hz-housing:hz-housing-watch")
      entry = Enum.find(status_after["sources"], &(&1["key"] == key))
      assert entry["automatic"] == true
      assert get_in(entry, ["assessment", "implicit_watch"]) == true

      # Turning automatic proactive messages off suppresses implicit watch wakes
      # cleanly without faulting the Loop, while explicit user watches still wake.
      assert {:ok, _} =
               ConversationServer.configure_proactive(
                 f.ctx.group_id,
                 f.home,
                 f.user["id"],
                 false,
                 "req-disable-auto"
               )

      inputs_while_off = length(router_inputs(f))

      assert {:ok, _} =
               SalixAgent.Loops.Capabilities.deliver_notification(
                 implicit_row,
                 "后续公示更新",
                 "notice-2026-12-01"
               )

      assert length(router_inputs(f)) == inputs_while_off

      assert {:ok, %{"status" => "queued"}} =
               SalixAgent.Loops.Capabilities.deliver_notification(
                 explicit_row,
                 "Explicit watch update",
                 "explicit-wake-1"
               )

      assert [%{"agent_input" => explicit_input}] = Enum.drop(router_inputs(f), inputs_while_off)
      refute explicit_input[:trusted_origin]["proactive_handoff"] == true
    end

    @tag :slice2_r2
    test "a verified Loop handoff can schedule a milestone after notifying", f do
      row = insert_watch!(f, "milestone", implicit: true)

      assert {:ok, _} =
               SalixAgent.Loops.Capabilities.deliver_notification(row, "Deadline posted", "wake")

      key = MailInteraction.key("web", "hz-housing:milestone")
      ctx = CommaWeb.ProactiveTurn.handoff(f.ctx, key)

      assert {:ok, entry} =
               CommaWeb.Proactive.act(
                 %{"action" => "notify", "key" => key, "request_id" => "notify"},
                 ctx
               )

      at = SystemsClock.system_time(:millisecond) + @day_ms

      args = %{
        "action" => "snooze",
        "key" => key,
        "generation" => entry["generation"],
        "run_at" => at,
        "request_id" => "later"
      }

      user = CommaWeb.ProactiveTurn.owner(f.ctx, f.user["id"], "别推 Monoid 任务了")
      assert {:error, :proactive_target_required} = CommaWeb.Proactive.act(args, user)

      assert {:ok, %{"state" => "snoozed", "run_at" => ^at, "schedule_id" => schedule}} =
               CommaWeb.Proactive.act(args, ctx)

      assert is_binary(schedule)
    end

    test "renders implicit watches distinctly with expiry in Notebook.md and supports milestone remind + user cancellation",
         f do
      now = SystemsClock.system_time(:millisecond)
      row = insert_watch!(f, "hz-housing-bench-a", implicit: true, ends_at: now + 30 * @day_ms)
      explicit_row = insert_watch!(f, "pr-123", implicit: false, intent: "Watch PR #123")

      zh_notebook =
        ProactiveNotebook.render(%{
          now: now,
          locale: "zh-CN",
          timezone: "Asia/Shanghai",
          automatic: true,
          notifications: {:open, 5},
          urgent: {:open, 5},
          matters: [],
          monitors: [row, explicit_row],
          sources: [],
          judged: [],
          briefing: nil
        })

      assert zh_notebook =~ "自动留意：关注河昱雅颂府与同华玥府官方公示进展 — 进行中；至 "
      assert zh_notebook =~ "- 盯着：Watch PR #123 — 进行中\n"

      en_notebook =
        ProactiveNotebook.render(%{
          now: now,
          locale: "en",
          timezone: "Asia/Shanghai",
          automatic: true,
          notifications: {:open, 5},
          urgent: {:open, 5},
          matters: [],
          monitors: [row, explicit_row],
          sources: [],
          judged: [],
          briefing: nil
        })

      assert en_notebook =~ "Auto-watch: 关注河昱雅颂府与同华玥府官方公示进展 — active; until "
      assert en_notebook =~ "- Watch: Watch PR #123 — active\n"

      # Benchmark A flow: official notice wakes implicit watch -> Router notifies ->
      # schedules Dec 8 08:30 milestone check ahead of Dec 10 17:00 supplement cutoff.
      assert {:ok, %{"status" => "queued"}} =
               SalixAgent.Loops.Capabilities.deliver_notification(
                 row,
                 "杭州住保房管官网公示：河昱雅颂府摇号报名登记及补件截止 12 月 10 日 17:00 https://www.hzsc.com.cn/detail?id=20261130",
                 "notice-2026-11-30"
               )

      key = MailInteraction.key("web", "hz-housing:hz-housing-bench-a")
      {:ok, status_woken} = HomeMail.status(f.user, %{}, f.ctx.group_id)
      entry = Enum.find(status_woken["sources"], &(&1["key"] == key))
      assert entry["automatic"] == true

      assert {:ok, notified} =
               HomeMail.action(f.user, %{}, f.ctx.group_id, %{
                 "action" => "notify",
                 "key" => key,
                 "generation" => entry["generation"],
                 "request_id" => "req-notify-bench-a"
               })

      milestone_run_at = now + 8 * @day_ms

      assert {:ok, reminder} =
               HomeMail.action(f.user, %{}, f.ctx.group_id, %{
                 "action" => "snooze",
                 "key" => key,
                 "generation" => notified["generation"],
                 "run_at" => milestone_run_at,
                 "reason" => "河昱雅颂府补件截止前提醒（12月10日17:00截止）",
                 "request_id" => "req-milestone-1"
               })

      assert reminder["state"] == "snoozed"
      assert reminder["run_at"] == milestone_run_at
      assert is_binary(reminder["schedule_id"])

      # User cancels the implicit watch in one sentence (Router calls Loops.delete).
      assert :ok = SalixAgent.Loops.delete(f.ctx.agent_id, row["id"])
      {:ok, status} = HomeMail.status(f.user, %{}, f.ctx.group_id)
      refute Enum.any?(status["monitors"], &(&1["key"] == "hz-housing-bench-a"))

      {:ok, conversation} = Conversations.get_group_conversation_record(f.ctx.group_id, f.home)
      assert MailInteraction.entries(conversation)[key]["run_at"] == milestone_run_at
    end
  end

  test "proactive.watch tool schema exposes implicit, ends_at_ms, and max_runs" do
    {_name, _desc, schema, _fun, _timeout, _opts} =
      Enum.find(SalixAgent.Tools.Proactive.defs(), fn {name, _, _, _, _, _} ->
        name == "proactive.watch"
      end)

    props = schema["properties"]
    assert props["implicit"]["type"] == "boolean"
    assert props["ends_at_ms"]["type"] == "integer"
    assert props["max_runs"]["type"] == "integer"
  end
end
