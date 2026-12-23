defmodule Salix.Bindings.MeetingMemoryTest do
  use SystemsClock.Case, async: false

  import ExUnit.CaptureLog

  alias Salix.Bindings.{MeetingGlossary, MeetingMemory}
  alias Salix.Control.{Groups, Tenants}
  alias SalixAgent.{AgentActor, AgentWorkspace}
  alias SalixStore.{CasRecord, Keys, Repo, TriageProductRuntime}

  @now ~U[2026-12-10 10:00:00.000000Z]

  @public_slack_channel %{
    "id" => "C_PUBLIC",
    "is_private" => false,
    "is_member" => true,
    "is_archived" => false,
    "is_im" => false,
    "is_mpim" => false,
    "is_shared" => false,
    "is_ext_shared" => false,
    "is_org_shared" => false,
    "is_pending_ext_shared" => false
  }

  defmodule SlackChannelStubPlug do
    @behaviour Plug
    @impl true
    def init(opts), do: opts

    @impl true
    def call(conn, _opts) do
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      params = URI.decode_query(body)
      ch = params["channel"]
      payload = SystemsRuntime.get_env(:salix_web, :meeting_memory_slack_stub_channels, %{})[ch]

      resp =
        if payload,
          do: %{"ok" => true, "channel" => payload},
          else: %{"ok" => false, "error" => "channel_not_found"}

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, JSON.encode!(resp))
    end
  end

  defmodule TestScope do
    @behaviour SalixAgent.Ports.WorkspaceKnowledgeScope

    @impl true
    def resolve_workspace_knowledge_scope(tid, gid, aid) do
      case SystemsRuntime.get_env(:salix_web, :meeting_memory_test_scope) do
        fun when is_function(fun, 3) -> fun.(tid, gid, aid)
        other -> other || :none
      end
    end
  end

  setup do
    :ok = SystemsClock.manual(epoch: @now)
    on_exit(&SystemsClock.reset/0)

    Repo.query!("TRUNCATE triage_context_entries")

    prev_scope = SystemsRuntime.get_env(:salix_agent, :workspace_knowledge_scope)
    prev_test_scope = SystemsRuntime.get_env(:salix_web, :meeting_memory_test_scope)
    prev_checker = SystemsRuntime.get_env(:salix_web, :meeting_memory_public_channel_checker)
    prev_slack_url = SystemsRuntime.get_env(:salix_im, :slack_api_base_url)
    prev_stub_channels = SystemsRuntime.get_env(:salix_web, :meeting_memory_slack_stub_channels)
    SystemsRuntime.put_env(:salix_agent, :workspace_knowledge_scope, TestScope)

    on_exit(fn ->
      restore_env(:salix_agent, :workspace_knowledge_scope, prev_scope)
      restore_env(:salix_web, :meeting_memory_test_scope, prev_test_scope)
      restore_env(:salix_web, :meeting_memory_public_channel_checker, prev_checker)
      restore_env(:salix_im, :slack_api_base_url, prev_slack_url)
      restore_env(:salix_web, :meeting_memory_slack_stub_channels, prev_stub_channels)
    end)

    {:ok, tenant} = Tenants.create(%{"name" => "MeetingMem"})
    tenant_id = tenant["tenant_id"]
    {:ok, group} = Groups.create(%{"name" => "MeetingMem Group"}, tenant_id)
    group_id = group["group_id"]

    {:ok, router} =
      SalixAgent.Control.create(
        %{
          "name" => "Router",
          "group_id" => group_id,
          "role" => "router",
          "runtime_config" => %{"kind" => "internal"}
        },
        tenant_id
      )

    agent_id = router["agent_id"]
    {:ok, _} = Groups.update(group_id, %{"router_agent_id" => agent_id}, tenant_id)

    glossary = "- Noxing → Nothing\n- Cloud Code → Claude Code\n"
    {:ok, event} = AgentWorkspace.prepare_write(agent_id, MeetingGlossary.path(), glossary)

    {:ok, _} =
      AgentActor.commit_workspace_operation(agent_id, "seed-glossary", %{}, [event],
        storage_authorized: true,
        actor_type: "system",
        entrypoint: "meeting_memory_test"
      )

    slack_connect_id = seed_connect!(tenant_id, group_id, "slack")
    feishu_connect_id = seed_connect!(tenant_id, group_id, "feishu")
    project_id = "prj_meet_#{SystemsRuntime.Proc.unique_integer([:positive])}"

    SystemsRuntime.put_env(
      :salix_web,
      :meeting_memory_test_scope,
      {:ok, %{project_id: project_id, agent_id: "bft_agent_1"}}
    )

    SystemsRuntime.put_env(
      :salix_web,
      :meeting_memory_public_channel_checker,
      fn _conn, ch ->
        case ch do
          "C_PUBLIC" -> {:ok, @public_slack_channel}
          "oc_public" -> {:ok, %{"id" => "oc_public"}}
          _ -> {:error, :meeting_history_scope_unavailable}
        end
      end
    )

    %{
      tenant_id: tenant_id,
      group_id: group_id,
      agent_id: agent_id,
      project_id: project_id,
      slack_connect_id: slack_connect_id,
      feishu_connect_id: feishu_connect_id
    }
  end

  test "projects corrected, deduplicated, credential-free decisions (max 3) for public Slack/Feishu channels and replays idempotently",
       ctx do
    left_at = DateTime.to_unix(~U[2026-12-09 23:30:00Z])

    state =
      slack_state(ctx, "mtg_001", "C_PUBLIC", %{
        "title" => "Noxing Sync",
        "created_at" => DateTime.to_unix(~U[2026-12-09 23:00:00Z]),
        "left_at" => left_at,
        "summary" => %{
          "title" => "Noxing Weekly",
          "decisions" => [
            "Release cadence:Ship Noxing updates every Tuesday with Cloud Code",
            "release cadence: Duplicate subject should be ignored",
            "API secret: api_key=sk-live-secret1234567890",
            "QA gate：All PRs must pass staging smoke tests",
            "https://example.com is our status page",
            "Fourth decision should be dropped by max 3 cap"
          ]
        }
      })

    assert :ok = MeetingMemory.project(state)
    assert {:ok, note} = AgentWorkspace.read(ctx.agent_id, "/memory/meetings/mtg_001.md")
    assert note =~ "Nothing Weekly"

    assert {:ok, entries} =
             TriageProductRuntime.list_active_context(ctx.project_id,
               kinds: ["decision"],
               knowledge_scopes: ["project"]
             )

    assert length(entries) == 3
    by_subject = Map.new(entries, &{&1.payload["subject"], &1})

    assert Map.has_key?(by_subject, "Release cadence")
    assert Map.has_key?(by_subject, "QA gate")
    # URL with "https://" is NOT split at "https"
    assert Map.has_key?(by_subject, "https://example.com is our status page")

    release = by_subject["Release cadence"]
    assert release.kind == "decision"
    assert release.payload["confidence"] == "explicit"

    # Cross-day delayed delivery preserves actual meeting date (2026-12-09), not today (2026-12-10).
    assert release.payload["value"] =~ "[Nothing Weekly, 2026-12-09]"
    assert release.payload["value"] =~ "Ship Nothing updates every Tuesday with Claude Code"
    assert release.payload["source_refs"] == ["meeting://mtg_001"]

    assert [
             %{
               "source_ref" => "meeting://mtg_001",
               "actor_id" => "meeting:mtg_001",
               "message_ts" => "2026-12-09T23:30:00Z",
               "ts_verified" => true
             }
           ] = release.payload["source_attribution"]

    # Replay is idempotent and does not duplicate or mutate updated_at.
    SystemsClock.advance(60_000)
    assert :ok = MeetingMemory.project(state)

    assert {:ok, entries_after} =
             TriageProductRuntime.list_active_context(ctx.project_id,
               kinds: ["decision"],
               knowledge_scopes: ["project"]
             )

    assert length(entries_after) == 3

    assert Enum.find(entries_after, &(&1.entry_id == release.entry_id)).updated_at ==
             release.updated_at

    # Public Feishu group chat also projects decisions.
    feishu_state = %{
      "meeting_id" => "mtg_feishu_pub",
      "tenant_id" => ctx.tenant_id,
      "group_id" => ctx.group_id,
      "provider" => "feishu",
      "connect_id" => ctx.feishu_connect_id,
      "feishu_ref" => %{"chat_id" => "oc_public", "chat_type" => "group"},
      "left_at" => Integer.to_string(DateTime.to_unix(~U[2026-12-10 09:45:00Z], :millisecond)),
      "summary" => %{"title" => "Feishu Public", "decisions" => ["Owner: Bob owns release"]}
    }

    assert :ok = MeetingMemory.project(feishu_state)

    assert {:ok, all_entries} = TriageProductRuntime.list_active_context(ctx.project_id)
    assert Enum.any?(all_entries, &(&1.payload["subject"] == "Owner"))
  end

  test "blocks DM, private group, p2p, comma, unknown target, and :none scope while keeping markdown",
       ctx do
    cases = [
      {"mtg_slack_dm",
       slack_state(ctx, "mtg_slack_dm", "D12345", %{"left_at" => DateTime.to_unix(@now)})},
      {"mtg_slack_priv",
       slack_state(ctx, "mtg_slack_priv", "C_PRIVATE", %{"left_at" => DateTime.to_unix(@now)})},
      {"mtg_slack_g",
       slack_state(ctx, "mtg_slack_g", "G12345", %{"left_at" => DateTime.to_unix(@now)})},
      {"mtg_feishu_p2p",
       %{
         "meeting_id" => "mtg_feishu_p2p",
         "tenant_id" => ctx.tenant_id,
         "group_id" => ctx.group_id,
         "provider" => "feishu",
         "connect_id" => ctx.feishu_connect_id,
         "feishu_ref" => %{"chat_id" => "oc_public", "chat_type" => "p2p"},
         "left_at" => DateTime.to_unix(@now),
         "summary" => %{"title" => "Private 1:1", "decisions" => ["Budget: Keep Q1 cap flat"]}
       }},
      {"mtg_comma",
       %{
         "meeting_id" => "mtg_comma",
         "tenant_id" => ctx.tenant_id,
         "group_id" => ctx.group_id,
         "provider" => "comma",
         "left_at" => DateTime.to_unix(@now),
         "summary" => %{"title" => "Comma", "decisions" => ["Local: Do not share"]}
       }},
      {"mtg_no_connect",
       %{
         "meeting_id" => "mtg_no_connect",
         "tenant_id" => ctx.tenant_id,
         "group_id" => ctx.group_id,
         "left_at" => DateTime.to_unix(@now),
         "summary" => %{"title" => "Unknown", "decisions" => ["Unknown: Do not share"]}
       }}
    ]

    for {mid, st} <- cases do
      assert :ok = MeetingMemory.project(st)
      assert {:ok, _} = AgentWorkspace.read(ctx.agent_id, "/memory/meetings/#{mid}.md")
    end

    assert {:ok, []} = TriageProductRuntime.list_active_context(ctx.project_id)

    # Disabled/archived project (:none scope) skips knowledge write too.
    SystemsRuntime.put_env(:salix_web, :meeting_memory_test_scope, :none)

    assert :ok =
             MeetingMemory.project(
               slack_state(ctx, "mtg_none", "C_PUBLIC", %{"left_at" => DateTime.to_unix(@now)})
             )

    assert {:ok, _} = AgentWorkspace.read(ctx.agent_id, "/memory/meetings/mtg_none.md")
    assert {:ok, []} = TriageProductRuntime.list_active_context(ctx.project_id)
  end

  test "blocks externally shared or archived Slack channels and works end-to-end via real MeetingHistory.public_channel/2",
       ctx do
    for flag <- ~w(is_ext_shared is_shared is_org_shared is_pending_ext_shared is_archived) do
      SystemsRuntime.put_env(
        :salix_web,
        :meeting_memory_public_channel_checker,
        fn _conn, _ch -> {:ok, Map.put(@public_slack_channel, flag, true)} end
      )

      mid = "mtg_slack_#{flag}"

      assert :ok =
               MeetingMemory.project(
                 slack_state(ctx, mid, "C_PUBLIC", %{"left_at" => DateTime.to_unix(@now)})
               )

      assert {:ok, _} = AgentWorkspace.read(ctx.agent_id, "/memory/meetings/#{mid}.md")
    end

    assert {:ok, []} = TriageProductRuntime.list_active_context(ctx.project_id)

    # Real MeetingHistory.public_channel/2 path (no checker override) over local Bandit plug.
    SystemsRuntime.delete_env(:salix_web, :meeting_memory_public_channel_checker)
    base_url = SalixIM.TestSupport.BanditServer.serve_shared_plug!(SlackChannelStubPlug)
    SystemsRuntime.put_env(:salix_im, :slack_api_base_url, base_url <> "/api")

    SystemsRuntime.put_env(:salix_web, :meeting_memory_slack_stub_channels, %{
      "C_REAL_EXT" =>
        Map.merge(@public_slack_channel, %{"id" => "C_REAL_EXT", "is_ext_shared" => true}),
      "C_REAL_PUB" => Map.put(@public_slack_channel, "id", "C_REAL_PUB")
    })

    assert :ok =
             MeetingMemory.project(
               slack_state(ctx, "mtg_real_ext", "C_REAL_EXT", %{
                 "left_at" => DateTime.to_unix(@now),
                 "summary" => %{"title" => "Connect", "decisions" => ["Partner: Do not leak"]}
               })
             )

    assert {:ok, []} = TriageProductRuntime.list_active_context(ctx.project_id)

    assert :ok =
             MeetingMemory.project(
               slack_state(ctx, "mtg_real_pub", "C_REAL_PUB", %{
                 "left_at" => DateTime.to_unix(@now),
                 "summary" => %{
                   "title" => "Schedule",
                   "decisions" => ["14:00 发布", "14:30 复盘"]
                 }
               })
             )

    assert {:ok, entries} = TriageProductRuntime.list_active_context(ctx.project_id)
    subjects = Enum.map(entries, & &1.payload["subject"]) |> Enum.sort()
    assert subjects == ["14:00 发布", "14:30 复盘"]
  end

  test "enforces strict left_at/ended_at timestamps (+300s boundary, rejects scheduled end_at/created_at) and caps overlong titles",
       ctx do
    # Missing left_at/ended_at (even with scheduled end_at, updated_at, created_at) -> skips knowledge write.
    assert :ok =
             MeetingMemory.project(
               slack_state(ctx, "mtg_scheduled_only", "C_PUBLIC", %{
                 "created_at" => DateTime.to_unix(~U[2026-12-10 09:00:00Z]),
                 "end_at" => DateTime.to_unix(~U[2026-12-10 10:00:00Z]),
                 "updated_at" => DateTime.to_unix(@now),
                 "summary" => %{
                   "title" => "Scheduled Only",
                   "decisions" => ["Deploy window: Morning 09:00 UTC"]
                 }
               })
             )

    assert {:ok, []} = TriageProductRuntime.list_active_context(ctx.project_id)

    # Future +301s -> skipped; exact +300s via ended_at (skipping blank left_at) -> accepted.
    assert :ok =
             MeetingMemory.project(
               slack_state(ctx, "mtg_future_301s", "C_PUBLIC", %{
                 "left_at" => DateTime.to_unix(DateTime.add(@now, 301, :second)),
                 "summary" => %{"title" => "Future", "decisions" => ["Future: Too far"]}
               })
             )

    assert {:ok, []} = TriageProductRuntime.list_active_context(ctx.project_id)

    assert :ok =
             MeetingMemory.project(
               slack_state(ctx, "mtg_ended_300s", "C_PUBLIC", %{
                 "left_at" => "",
                 "ended_at" => DateTime.to_unix(DateTime.add(@now, 300, :second)),
                 "summary" => %{
                   "title" => String.duplicate("T", 2_500),
                   "decisions" => ["Deploy window: Afternoon 14:00 UTC"]
                 }
               })
             )

    assert {:ok, [afternoon]} = TriageProductRuntime.list_active_context(ctx.project_id)
    assert afternoon.payload["subject"] == "Deploy window"
    assert afternoon.payload["value"] =~ "Afternoon 14:00 UTC"

    # Astra reverse-order case: 09:00 meeting with scheduled end_at=10:00 and no left_at/ended_at
    # arriving at 10:01 must NEVER overwrite an existing 09:40 decision on the same subject.
    SystemsClock.advance(60_000)

    assert :ok =
             MeetingMemory.project(
               slack_state(ctx, "mtg_morning_sched_late", "C_PUBLIC", %{
                 "created_at" => DateTime.to_unix(~U[2026-12-10 09:00:00Z]),
                 "end_at" => DateTime.to_unix(~U[2026-12-10 10:00:00Z]),
                 "summary" => %{
                   "title" => "Morning Scheduled",
                   "decisions" => ["Deploy window: Stale 09:00 UTC"]
                 }
               })
             )

    # Late-arriving earlier morning meeting with real left_at must also NOT overwrite newer decision.
    assert :ok =
             MeetingMemory.project(
               slack_state(ctx, "mtg_morning_late", "C_PUBLIC", %{
                 "left_at" => DateTime.to_unix(DateTime.add(@now, -3_600, :second)),
                 "summary" => %{
                   "title" => "Morning Sync",
                   "decisions" => ["Deploy window: Morning 09:00 UTC"]
                 }
               })
             )

    assert {:ok, [still_afternoon]} = TriageProductRuntime.list_active_context(ctx.project_id)
    assert still_afternoon.entry_id == afternoon.entry_id
    assert still_afternoon.payload["value"] =~ "Afternoon 14:00 UTC"
  end

  test "returns :ok and logs warning when knowledge write fails, and writes nothing when markdown commit fails",
       ctx do
    # Whitespace-only bft_aid passes WorkspaceKnowledgeScope.resolve (a != "") and hits
    # TriageProductRuntime.record_group_triage_context -> {:error, :invalid} ({:error, r} branch).
    SystemsRuntime.put_env(
      :salix_web,
      :meeting_memory_test_scope,
      {:ok, %{project_id: ctx.project_id, agent_id: "   "}}
    )

    log =
      capture_log(fn ->
        assert :ok =
                 MeetingMemory.project(
                   slack_state(ctx, "mtg_err", "C_PUBLIC", %{"left_at" => DateTime.to_unix(@now)})
                 )
      end)

    assert log =~ "[meeting_memory] mtg_err knowledge failed: :invalid"
    assert {:ok, content} = AgentWorkspace.read(ctx.agent_id, "/memory/meetings/mtg_err.md")
    assert content =~ "Keep retries bounded"
    assert {:ok, []} = TriageProductRuntime.list_active_context(ctx.project_id)

    # Missing group -> router_agent fails before commit -> :skip and 0 knowledge rows.
    SystemsRuntime.put_env(
      :salix_web,
      :meeting_memory_test_scope,
      {:ok, %{project_id: ctx.project_id, agent_id: "bft_agent_1"}}
    )

    assert :skip =
             MeetingMemory.project(
               slack_state(ctx, "mtg_bad_group", "C_PUBLIC", %{
                 "group_id" => "grp_missing",
                 "left_at" => DateTime.to_unix(@now)
               })
             )

    assert {:ok, []} = TriageProductRuntime.list_active_context(ctx.project_id)
  end

  test "logs warning without crashing on transient scope unavailability and retries cleanly in the same ReadScope",
       ctx do
    SystemsRuntime.put_env(:salix_web, :meeting_memory_test_scope, {:error, :unavailable})

    state = slack_state(ctx, "mtg_unavail", "C_PUBLIC", %{"left_at" => DateTime.to_unix(@now)})

    SalixStore.ReadScope.run(fn ->
      log =
        capture_log(fn ->
          assert :ok = MeetingMemory.project(state)
        end)

      assert log =~ "[meeting_memory] mtg_unavail knowledge scope temporarily unavailable"
      assert {:ok, content} = AgentWorkspace.read(ctx.agent_id, "/memory/meetings/mtg_unavail.md")
      assert content =~ "Keep retries bounded"
      assert {:ok, []} = TriageProductRuntime.list_active_context(ctx.project_id)

      # Once storage recovers inside the same ReadScope, replay projects decisions cleanly.
      SystemsRuntime.put_env(
        :salix_web,
        :meeting_memory_test_scope,
        {:ok, %{project_id: ctx.project_id, agent_id: "bft_agent_1"}}
      )

      assert :ok = MeetingMemory.project(state)

      assert {:ok, [entry]} =
               TriageProductRuntime.list_active_context(ctx.project_id,
                 kinds: ["decision"],
                 knowledge_scopes: ["project"]
               )

      assert entry.payload["subject"] == "Policy"
    end)
  end

  defp slack_state(ctx, mid, channel_id, overrides) do
    Map.merge(
      %{
        "meeting_id" => mid,
        "tenant_id" => ctx.tenant_id,
        "group_id" => ctx.group_id,
        "provider" => "slack",
        "connect_id" => ctx.slack_connect_id,
        "slack_ref" => %{"channel_id" => channel_id},
        "summary" => %{"title" => "Sync", "decisions" => ["Policy: Keep retries bounded"]}
      },
      overrides
    )
  end

  defp seed_connect!(tenant_id, group_id, provider) do
    connect_id = "imc_#{provider}_#{SystemsRuntime.Proc.unique_integer([:positive])}"

    {:ok, _} =
      CasRecord.create(Keys.ctl_im_connect(group_id, connect_id), %{
        "connect_id" => connect_id,
        "tenant_id" => tenant_id,
        "group_id" => group_id,
        "provider" => provider,
        "workspace_id" => "T_MEET",
        "bot_token" => "xoxb-test-#{connect_id}",
        "status" => "connected",
        "deleted_at" => nil,
        "disabled_at" => nil
      })

    connect_id
  end

  defp restore_env(app, key, nil), do: SystemsRuntime.delete_env(app, key)
  defp restore_env(app, key, val), do: SystemsRuntime.put_env(app, key, val)
end
