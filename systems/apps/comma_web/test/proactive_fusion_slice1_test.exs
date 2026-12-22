defmodule CommaWeb.ProactiveFusionSlice1Test do
  @moduledoc """
  Regression tests for Proactive Backend Organic Fusion Slice 1 (R1 + R2):
  1. Entry-level T/R quiet gate (including `#8464` multi-segment `quiet_window`),
     mid-evaluation live `quiet_window` actor refusal, and 21:59:59 -> 22:00:01
     pre-`queue_draft` recheck (P1-5).
  2. Cross-source canonical-identity-key "say it once":
     - Feishu/Lark `oc_*` chat links never silence sibling messages; explicit `om_*`/`omt_*` do (P1-1).
     - Prose mentions in title/excerpt and different Linear workspaces never collide (P1-2).
     - Home handled with no newer activity -> `:home_handled` (0 evals); handled with newer reply
       re-enters T/R; older handled + newer active follows newer active (P1-3).
     - Desktop `tr_dismiss` within 24h -> cloud ordinary/signal settles `quiet`; desktop active
       proposal strictly within 10m (`tr.delivered_at`) + present owner -> defers (`desktop_proposed`),
       owner away or exact 10m boundary -> does not defer (P2-2); real `interrupt` (`urgency: "high"`)
       and `direct_code` are NEVER intercepted (P1-4).
  3. One-way read-only cloud background (`MemberPortrait` + `standing_memory`) into `Pipeline.run_tr`
     and `ProactivePrd.input/2`: primary evidence bounded first so ~11 KB messages never drop or
     flip `complete` and ~47.5 KB draft input never fails; quote-heavy JSON <= 1,600 B; fail-open on
     portrait read error (P1-6, P2-3).
  4. Shared `HomeMail.idempotent_create_task/4` recovery, creation, and error mapping.
  """

  use SystemsClock.Case, async: false

  @moduletag :capture_log

  import Ecto.Query, only: [from: 2]

  alias Comma.Accounts.AuthSession

  alias Comma.Data.{
    MemberSourceItem,
    RecommendationProfile,
    Workspace,
    WorkspaceMembership
  }

  alias Comma.{Accounts, Repo}
  alias CommaWeb.{HomeMail, ProactiveOwnerContext, ProactivePrd, ProactiveTr}
  alias CommaWeb.ProactiveCheck.{Delivery, Pipeline}
  alias SalixIM.{ConversationServer, Conversations, MailInteraction}
  alias SalixStore.Ids

  @t0 1_796_910_000_000
  @slack_url "https://acme.slack.com/archives/C0FUSION1/p1796900000000100"
  @slack_key "slack:acme/C0FUSION1/1796900000.000100"
  @github_url "https://github.com/acme/billing/pull/88"
  @github_key "github:acme/billing/pull/88"

  setup do
    owner = CommaWeb.TestRepoSandbox.start_owner!(:transaction)
    on_exit(fn -> CommaWeb.TestRepoSandbox.stop_owner(owner) end)

    old_ports = SystemsRuntime.get_env(:comma_web, :proactive_tr_ports)
    old_enabled = SystemsRuntime.get_env(:comma_core, :proactivity_enabled)
    old_user_ids = SystemsRuntime.get_env(:comma_core, :proactivity_user_ids)

    SalixAgent.TestSupport.configure_control_fixtures!()

    on_exit(fn ->
      if is_nil(old_ports),
        do: SystemsRuntime.delete_env(:comma_web, :proactive_tr_ports),
        else: SystemsRuntime.put_env(:comma_web, :proactive_tr_ports, old_ports)

      if is_nil(old_enabled),
        do: SystemsRuntime.delete_env(:comma_core, :proactivity_enabled),
        else: SystemsRuntime.put_env(:comma_core, :proactivity_enabled, old_enabled)

      if is_nil(old_user_ids),
        do: SystemsRuntime.delete_env(:comma_core, :proactivity_user_ids),
        else: SystemsRuntime.put_env(:comma_core, :proactivity_user_ids, old_user_ids)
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
      Accounts.create_user(%{
        "email" => "fusion-#{SystemsRuntime.Proc.unique_integer([:positive])}@example.com",
        "name" => "Fusion Owner"
      })

    {:ok, session} = Accounts.create_session(user["id"])

    Repo.update_all(
      from(s in AuthSession, where: s.id == ^session["id"]),
      set: [client_kind: "electron", active_at: SystemsClock.utc_now()]
    )

    SystemsRuntime.put_env(:comma_core, :proactivity_enabled, false)
    SystemsRuntime.put_env(:comma_core, :proactivity_user_ids, [user["id"]])

    workspace =
      Repo.insert!(%Workspace{
        id: "wsp_fusion_#{SystemsRuntime.Proc.unique_integer([:positive])}",
        owner_user_id: user["id"],
        salix_tenant_id: tenant,
        salix_group_id: group,
        group_generation: "test",
        salix_router_agent_id: router["agent_id"],
        salix_worker_agent_id: Ids.new_agent_id(group),
        billing_owner_id: "acct_fusion_#{tenant}",
        name: "Personal",
        status: "active"
      })

    Repo.insert!(%WorkspaceMembership{
      workspace_id: workspace.id,
      user_id: user["id"],
      role: "owner"
    })

    profile =
      %RecommendationProfile{}
      |> RecommendationProfile.create_changeset(%{
        workspace_id: workspace.id,
        user_id: user["id"],
        relevance_mode: "member",
        timezone: "UTC"
      })
      |> Repo.insert!()
      |> Ecto.Changeset.change(
        sources: [
          %{
            "id" => "ca_slack",
            "connectionId" => "ca_slack",
            "kind" => "managed_oauth",
            "appId" => "slack",
            "toolkit" => "slack",
            "enabled" => true
          },
          %{
            "id" => "ca_github",
            "connectionId" => "ca_github",
            "kind" => "managed_oauth",
            "appId" => "github",
            "toolkit" => "github",
            "enabled" => true
          }
        ]
      )
      |> Repo.update!()

    {:ok, home} =
      SalixIM.ConversationIds.group_router(elem(SalixIM.GroupDirectory.get_group(group), 1))

    {:ok, ws_map, home_ctx, ^home} = HomeMail.context(user, session, group)

    %{
      user: user,
      session: session,
      workspace: workspace,
      ws_map: ws_map,
      home_ctx: home_ctx,
      group: group,
      home: home,
      profile: profile
    }
  end

  defp install_tr_ports(opts) do
    counter =
      start_supervised!(
        Supervisor.child_spec(
          {Agent, fn -> %{reads: 0, decides: 0, enqueues: 0, states: []} end},
          id: make_ref()
        )
      )

    now_ms = Keyword.get(opts, :now_ms, @t0)
    clock_fn = Keyword.get(opts, :clock, fn -> %{now_ms: now_ms} end)
    r_bp = Keyword.get(opts, :r_bp, 8_500)
    t_bp = Keyword.get(opts, :t_bp, 8_500)
    msg_ts = Keyword.get(opts, :msg_ts, "2026-12-10T10:05:00Z")
    msg_suffix = Keyword.get(opts, :msg_suffix, "")
    extra_read = Keyword.get(opts, :extra_read, %{})
    owner_bg = Keyword.get(opts, :owner_background, %{})
    on_decide = Keyword.get(opts, :on_decide)

    ports = %{
      clock: clock_fn,
      sources: %{
        grants: fn _ws, _owner, _profile ->
          %{
            "slack" => %{
              source: %{"id" => "ca_slack", "kind" => "managed_oauth", "appId" => "slack"},
              identity: %{
                "team_id" => "T1",
                "user_id" => "U_OWNER",
                "provider_user_id" => "U_OWNER"
              },
              subject: "T1:U_OWNER"
            },
            "github" => %{
              source: %{"id" => "ca_github", "kind" => "managed_oauth", "appId" => "github"},
              identity: %{
                "provider_user_id" => "fusion-owner",
                "login" => "fusion-owner",
                "id" => 101
              },
              subject: "101"
            },
            "gmail" => %{
              source: %{"id" => "ca_gmail", "kind" => "managed_oauth", "appId" => "gmail"},
              identity: %{
                "email" => "owner@example.com",
                "provider_user_id" => "owner@example.com"
              },
              subject: "owner@example.com"
            },
            "feishu" => %{
              source: %{"id" => "ca_feishu", "kind" => "managed_oauth", "appId" => "feishu"},
              identity: %{
                "open_id" => "ou_owner",
                "provider_user_id" => "ou_owner"
              },
              subject: "ou_owner"
            }
          }
        end,
        read: fn _op, _grant, _anchor ->
          Agent.update(counter, &Map.update!(&1, :reads, fn n -> n + 1 end))

          {:ok,
           Map.merge(
             %{
               "title" => "Billing PR #88",
               "url" => @github_url,
               "state" => "open",
               "subject" => "101",
               "complete" => true,
               "owner_ids" => ["U_OWNER", "fusion-owner", "owner@example.com", "ou_owner"],
               "assignees" => ["fusion-owner"],
               "messages" => [
                 %{
                   "id" => "m1",
                   "author_id" => "U_OTHER",
                   "text" => "Can you draft the migration plan for PR #88?",
                   "ts" => "2026-12-10T10:00:00Z"
                 },
                 %{
                   "id" => "m2",
                   "author_id" => "fusion-owner",
                   "text" => "Yes, I own this and will ship it today." <> msg_suffix,
                   "ts" => msg_ts
                 }
               ],
               "edges" => []
             },
             extra_read
           )}
        end
      },
      decide: fn args, entrypoint, _deadline ->
        Agent.update(counter, fn s ->
          %{s | decides: s.decides + 1, states: [args["state"] | s.states]}
        end)

        if is_function(on_decide, 1), do: on_decide.(entrypoint)

        case entrypoint do
          "proactive_tr_pregate" ->
            {:ok,
             %{
               "answers" => %{
                 "gate" => %{
                   "choice" => "escalate",
                   "probabilities_bp" => %{"escalate" => 9_000, "quiet" => 1_000}
                 }
               }
             }}

          "proactive_tr_evaluate" ->
            {:ok,
             %{
               "answers" => %{
                 "r" => %{"probability_bp" => r_bp},
                 "t" => %{"probability_bp" => t_bp},
                 "reopen" => %{"probability_bp" => 0}
               }
             }}
        end
      end,
      enqueue: fn _job ->
        Agent.update(counter, &Map.update!(&1, :enqueues, fn n -> n + 1 end))
        {:ok, %{conflict?: false}}
      end,
      worker_anchors: fn _group -> [] end,
      owner_background: owner_bg
    }

    SystemsRuntime.put_env(:comma_web, :proactive_tr_ports, ports)
    counter
  end

  defp trigger_req(workspace_id, anchor_type, anchor_key) do
    %{
      "workspace_id" => workspace_id,
      "anchor_type" => anchor_type,
      "anchor_key" => anchor_key,
      "breakpoint_kind" => "idle_pause",
      "device_id" => "mac-fusion"
    }
  end

  describe "1. Quiet gate at entry, mid-evaluation actor check, and pre-queue_draft recheck (P1-5)" do
    test "quiet_window at entry returns :quiet_hours with 0 reads, 0 evals, 0 draft enqueues",
         ctx do
      now_ms = SystemsClock.system_time(:millisecond)

      {:ok, _} =
        ConversationServer.configure_proactive_quiet_window(
          ctx.group,
          ctx.home,
          ctx.user["id"],
          %{
            "from_ms" => now_ms - 60_000,
            "until_ms" => now_ms + 1_800_000,
            "reason" => "focus 1",
            "request_id" => "qw-multi-1"
          }
        )

      {:ok, _} =
        ConversationServer.configure_proactive_quiet_window(
          ctx.group,
          ctx.home,
          ctx.user["id"],
          %{
            "from_ms" => now_ms + 7_200_000,
            "until_ms" => now_ms + 10_800_000,
            "reason" => "focus 2",
            "request_id" => "qw-multi-2"
          }
        )

      counter = install_tr_ports(now_ms: now_ms, r_bp: 9_000, t_bp: 9_000)

      assert {:ok, %{ok: false, skipped_reason: :quiet_hours}} =
               ProactiveTr.trigger(
                 ctx.user,
                 ctx.session,
                 trigger_req(ctx.workspace.id, "github", @github_key)
               )

      assert %{reads: 0, decides: 0, enqueues: 0} =
               Agent.get(counter, &Map.take(&1, [:reads, :decides, :enqueues]))
    end

    test "P1-5: mid-evaluation quiet_window causes Home actor to refuse tr_propose with :quiet_hours",
         ctx do
      now_ms = SystemsClock.system_time(:millisecond)

      _counter =
        install_tr_ports(
          now_ms: now_ms,
          r_bp: 1_000,
          t_bp: 9_000,
          on_decide: fn
            "proactive_tr_evaluate" ->
              {:ok, _} =
                ConversationServer.configure_proactive_quiet_window(
                  ctx.group,
                  ctx.home,
                  ctx.user["id"],
                  %{
                    "from_ms" => now_ms - 1_000,
                    "until_ms" => now_ms + 3_600_000,
                    "reason" => "mid-eval focus",
                    "request_id" => "qw-mid-eval-1"
                  }
                )

            _ ->
              :ok
          end
        )

      assert {:ok, %{ok: false, skipped_reason: :quiet_hours}} =
               ProactiveTr.trigger(
                 ctx.user,
                 ctx.session,
                 trigger_req(ctx.workspace.id, "github", @github_key)
               )
    end

    test "P1-5: crossing 22:00 local between entry and queue_draft stops enqueue with :quiet_hours",
         ctx do
      # Set profile timezone to Asia/Tokyo.
      ctx.profile
      |> Ecto.Changeset.change(timezone: "Asia/Tokyo")
      |> Repo.update!()

      # 2026-12-10 12:59:59 UTC == 2026-12-10 21:59:59 Asia/Tokyo (1s before quiet).
      before_22 = DateTime.to_unix(~U[2026-12-10 12:59:59Z], :millisecond)
      after_22 = DateTime.to_unix(~U[2026-12-10 13:00:01Z], :millisecond)
      # Next morning 2026-12-11 00:05:00 UTC == 2026-12-11 09:05:00 Asia/Tokyo.
      next_morning = DateTime.to_unix(~U[2026-12-11 00:05:00Z], :millisecond)

      clock_agent =
        start_supervised!(Supervisor.child_spec({Agent, fn -> before_22 end}, id: make_ref()))

      counter =
        install_tr_ports(
          clock: fn -> %{now_ms: Agent.get(clock_agent, & &1)} end,
          r_bp: 9_000,
          t_bp: 1_000,
          on_decide: fn
            "proactive_tr_evaluate" -> Agent.update(clock_agent, fn _ -> after_22 end)
            _ -> :ok
          end
        )

      assert {:ok, %{ok: false, skipped_reason: :quiet_hours}} =
               ProactiveTr.trigger(
                 ctx.user,
                 ctx.session,
                 trigger_req(ctx.workspace.id, "github", @github_key)
               )

      assert Agent.get(counter, & &1.enqueues) == 0
      decides_night = Agent.get(counter, & &1.decides)
      assert decides_night == 2

      # P1-3: Next morning 09:05 Tokyo, the SAME evidence_rev reuses cached tr.eval
      # (0 additional decide calls) and enqueues the draft instead of being blocked 24h by seen?.
      Agent.update(clock_agent, fn _ -> next_morning end)

      assert {:ok, %{ok: true, lane: "R"}} =
               ProactiveTr.trigger(
                 ctx.user,
                 ctx.session,
                 trigger_req(ctx.workspace.id, "github", @github_key)
               )

      assert Agent.get(counter, & &1.enqueues) == 1
      assert Agent.get(counter, & &1.decides) == decides_night
    end
  end

  describe "2. Cross-source canonical-identity-key say-it-once (P1-1..P1-4, P2-2)" do
    test "P1-3: Home handled with no newer activity skips :home_handled (0 evals), while newer reply re-enters T/R",
         ctx do
      mail_key = MailInteraction.key("github", "acme/billing/88")

      {:ok, _} =
        ConversationServer.mail_interaction(
          ctx.group,
          ctx.home,
          ctx.user["id"],
          ctx.home_ctx.agent_id,
          %{
            "action" => "present",
            "key" => mail_key,
            "account_id" => "github",
            "thread_id" => "acme/billing/88",
            "message_id" => "msg-gh-88",
            "subject" => "Billing PR #88",
            "source_url" => @github_url,
            "text" => "Billing PR #88 needs review",
            "automatic" => true,
            "request_id" => "req-gh-present-1"
          }
        )

      {:ok, conv} = Conversations.get_group_conversation_record(ctx.group, ctx.home)
      gen = MailInteraction.entries(conv)[mail_key]["generation"]

      {:ok, _} =
        ConversationServer.mail_interaction(
          ctx.group,
          ctx.home,
          ctx.user["id"],
          ctx.home_ctx.agent_id,
          %{
            "action" => "handled",
            "key" => mail_key,
            "generation" => gen,
            "request_id" => "req-gh-handled-1"
          }
        )

      {:ok, conv_handled} = Conversations.get_group_conversation_record(ctx.group, ctx.home)
      handled_at_ms = MailInteraction.entries(conv_handled)[mail_key]["changed_at"]

      # Subcase A: latest thread message is OLDER than handled_at_ms -> :home_handled with 0 evals.
      old_ts = DateTime.from_unix!(handled_at_ms - 60_000, :millisecond) |> DateTime.to_iso8601()
      counter_old = install_tr_ports(now_ms: handled_at_ms + 10_000, msg_ts: old_ts, r_bp: 9_000)

      assert {:ok, %{ok: false, skipped_reason: :home_handled}} =
               ProactiveTr.trigger(
                 ctx.user,
                 ctx.session,
                 trigger_req(ctx.workspace.id, "github", @github_key)
               )

      assert %{decides: 0, enqueues: 0} =
               Agent.get(counter_old, &Map.take(&1, [:decides, :enqueues]))

      # Subcase B: thread receives a NEWER reply after handled_at_ms -> re-enters T/R and enqueues R.
      new_ts = DateTime.from_unix!(handled_at_ms + 30_000, :millisecond) |> DateTime.to_iso8601()

      counter_new =
        install_tr_ports(
          now_ms: handled_at_ms + 600_000,
          msg_ts: new_ts,
          msg_suffix: " New requirement added.",
          r_bp: 9_000,
          t_bp: 1_000
        )

      assert {:ok, %{ok: true, lane: "R"}} =
               ProactiveTr.trigger(
                 ctx.user,
                 ctx.session,
                 trigger_req(ctx.workspace.id, "github", @github_key)
               )

      assert Agent.get(counter_new, & &1.enqueues) == 1
    end

    test "P1-1: deliver_claim refuses with :home_handled when Home handled the root after draft was queued",
         ctx do
      now_ms = SystemsClock.system_time(:millisecond)
      owner = ctx.user["id"]

      old_ts = DateTime.from_unix!(now_ms - 120_000, :millisecond) |> DateTime.to_iso8601()
      _counter = install_tr_ports(now_ms: now_ms, msg_ts: old_ts, r_bp: 9_000, t_bp: 1_000)

      assert {:ok, %{ok: true, lane: "R", root_key: root_key}} =
               ProactiveTr.trigger(
                 ctx.user,
                 ctx.session,
                 trigger_req(ctx.workspace.id, "github", @github_key)
               )

      {:ok, conv} = Conversations.get_group_conversation_record(ctx.group, ctx.home)
      mail_key = MailInteraction.tr_key(root_key)
      tr_entry = MailInteraction.tr_entries(conv)[mail_key]
      rev = get_in(tr_entry, ["tr", "rev"])
      epoch = tr_entry["message_id"]

      draft =
        Repo.insert!(%Comma.Data.EphemeralProactiveDraft{
          id: "dr_fusion_claim_1",
          profile_id: ctx.profile.id,
          owner_user_id: owner,
          workspace_id: ctx.workspace.id,
          root_key: root_key,
          mail_key: mail_key,
          intent_epoch: epoch,
          draft_rev: 1,
          row_generation: 1,
          evidence_rev: rev,
          title: "Billing PR #88 PRD",
          body_markdown: "# PRD\n- Ship cutover",
          artifact_kind: "prd",
          contributing_sources: [
            %{"anchor_type" => "github", "anchor_key" => @github_key, "url" => @github_url}
          ],
          expires_at: DateTime.from_unix!((now_ms + 3_600_000) * 1_000, :microsecond)
        })

      {:ok, _} =
        ConversationServer.mail_tr(ctx.group, ctx.home, owner, %{
          "action" => "tr_draft",
          "key" => mail_key,
          "intent_epoch" => epoch,
          "draft_id" => draft.id,
          "draft_rev" => 1,
          "evidence_rev" => rev
        })

      home_key = MailInteraction.key("github", "acme/billing/88")

      {:ok, _} =
        ConversationServer.mail_interaction(
          ctx.group,
          ctx.home,
          owner,
          ctx.home_ctx.agent_id,
          %{
            "action" => "present",
            "key" => home_key,
            "account_id" => "github",
            "thread_id" => "acme/billing/88",
            "message_id" => "m-claim-1",
            "subject" => "Billing PR #88",
            "source_url" => @github_url,
            "text" => "Billing PR #88",
            "automatic" => true,
            "request_id" => "req-claim-p1"
          }
        )

      {:ok, c_pres} = Conversations.get_group_conversation_record(ctx.group, ctx.home)
      gen = MailInteraction.entries(c_pres)[home_key]["generation"]

      {:ok, _} =
        ConversationServer.mail_interaction(
          ctx.group,
          ctx.home,
          owner,
          ctx.home_ctx.agent_id,
          %{
            "action" => "handled",
            "key" => home_key,
            "generation" => gen,
            "request_id" => "req-claim-h1"
          }
        )

      assert {:ok, %{ok: false, skipped_reason: :home_handled, claimed: false}} =
               ProactiveTr.trigger(
                 ctx.user,
                 ctx.session,
                 trigger_req(ctx.workspace.id, "github", @github_key)
               )
    end

    test "P2-2: home_handled parses 13-digit ms strings accurately and fails open on newer activity",
         ctx do
      mail_key = MailInteraction.key("github", "acme/billing/88")
      owner = ctx.user["id"]

      {:ok, _} =
        ConversationServer.mail_interaction(
          ctx.group,
          ctx.home,
          owner,
          ctx.home_ctx.agent_id,
          %{
            "action" => "present",
            "key" => mail_key,
            "account_id" => "github",
            "thread_id" => "acme/billing/88",
            "message_id" => "m-ts-1",
            "subject" => "Billing PR #88",
            "source_url" => @github_url,
            "text" => "Billing PR #88",
            "automatic" => true,
            "request_id" => "req-ts-p1"
          }
        )

      {:ok, c1} = Conversations.get_group_conversation_record(ctx.group, ctx.home)
      gen = MailInteraction.entries(c1)[mail_key]["generation"]

      {:ok, _} =
        ConversationServer.mail_interaction(
          ctx.group,
          ctx.home,
          owner,
          ctx.home_ctx.agent_id,
          %{
            "action" => "handled",
            "key" => mail_key,
            "generation" => gen,
            "request_id" => "req-ts-h1"
          }
        )

      {:ok, c2} = Conversations.get_group_conversation_record(ctx.group, ctx.home)
      handled_at = MailInteraction.entries(c2)[mail_key]["changed_at"]

      # 13-digit ms string older than handled_at -> parsed as ms (NOT * 1000) -> :home_handled.
      older_ms_str = Integer.to_string(handled_at - 30_000)

      _c_ms =
        install_tr_ports(
          now_ms: handled_at + 10_000,
          msg_ts: older_ms_str,
          r_bp: 9_000,
          t_bp: 1_000
        )

      assert {:ok, %{ok: false, skipped_reason: :home_handled}} =
               ProactiveTr.trigger(
                 ctx.user,
                 ctx.session,
                 trigger_req(ctx.workspace.id, "github", @github_key)
               )

      # 13-digit ms string NEWER than handled_at -> re-enters T/R and enqueues R.
      newer_ms_str = Integer.to_string(handled_at + 30_000)

      counter_newer =
        install_tr_ports(
          now_ms: handled_at + 600_000,
          msg_ts: newer_ms_str,
          msg_suffix: " Edited at newer 13-digit ms",
          r_bp: 9_000,
          t_bp: 1_000
        )

      assert {:ok, %{ok: true, lane: "R"}} =
               ProactiveTr.trigger(
                 ctx.user,
                 ctx.session,
                 trigger_req(ctx.workspace.id, "github", @github_key)
               )

      assert Agent.get(counter_newer, & &1.enqueues) == 1
    end

    test "P1-3: older handled Home entry does NOT shadow a newer active entry (suppresses T, allows R)",
         ctx do
      old_key = MailInteraction.key("github", "acme/billing/88-old")
      new_key = MailInteraction.key("github", "acme/billing/88-new")

      {:ok, _} =
        ConversationServer.mail_interaction(
          ctx.group,
          ctx.home,
          ctx.user["id"],
          ctx.home_ctx.agent_id,
          %{
            "action" => "present",
            "key" => old_key,
            "account_id" => "github",
            "thread_id" => "acme/billing/88-old",
            "message_id" => "msg-old",
            "subject" => "Billing PR #88",
            "source_url" => @github_url,
            "text" => "Old notice",
            "automatic" => true,
            "request_id" => "req-old-1"
          }
        )

      {:ok, c1} = Conversations.get_group_conversation_record(ctx.group, ctx.home)
      old_gen = MailInteraction.entries(c1)[old_key]["generation"]

      {:ok, _} =
        ConversationServer.mail_interaction(
          ctx.group,
          ctx.home,
          ctx.user["id"],
          ctx.home_ctx.agent_id,
          %{
            "action" => "handled",
            "key" => old_key,
            "generation" => old_gen,
            "request_id" => "req-old-handled"
          }
        )

      {:ok, _} =
        ConversationServer.mail_interaction(
          ctx.group,
          ctx.home,
          ctx.user["id"],
          ctx.home_ctx.agent_id,
          %{
            "action" => "present",
            "key" => new_key,
            "account_id" => "github",
            "thread_id" => "acme/billing/88-new",
            "message_id" => "msg-new",
            "subject" => "Billing PR #88",
            "source_url" => @github_url,
            "text" => "New active reminder",
            "automatic" => true,
            "request_id" => "req-new-active"
          }
        )

      # Only T passes -> suppressed by active Home reminder (:abstain, NOT :home_handled).
      _counter_t = install_tr_ports(now_ms: @t0, r_bp: 1_000, t_bp: 9_000)

      assert {:ok, %{ok: false, skipped_reason: :abstain}} =
               ProactiveTr.trigger(
                 ctx.user,
                 ctx.session,
                 trigger_req(ctx.workspace.id, "github", @github_key)
               )

      # R passes on a new evidence_rev -> allowed and enqueues draft.
      counter_r =
        install_tr_ports(
          now_ms: @t0 + 600_000,
          r_bp: 9_000,
          t_bp: 9_000,
          msg_suffix: " Ready to draft spec."
        )

      assert {:ok, %{ok: true, lane: "R"}} =
               ProactiveTr.trigger(
                 ctx.user,
                 ctx.session,
                 trigger_req(ctx.workspace.id, "github", @github_key)
               )

      assert Agent.get(counter_r, & &1.enqueues) == 1
    end

    test "P1-1, P1-4, P2-2: Delivery respects om_* dismissal, never suppresses oc_* siblings, never intercepts interrupt/direct_code, and uses strict delivered_at < 10m",
         ctx do
      now_ms = SystemsClock.system_time(:millisecond)
      owner = ctx.user["id"]

      insert_item = fn ext_id, url, toolkit, extra ->
        seen_at = DateTime.from_unix!((now_ms - 60_000) * 1_000, :microsecond)

        record =
          Repo.insert!(%MemberSourceItem{
            profile_id: ctx.profile.id,
            source_id: "ca_" <> toolkit,
            toolkit: toolkit,
            app: toolkit,
            item_key: ext_id,
            title: "Item #{ext_id}",
            url: url,
            excerpt: "Please review #{url}",
            fingerprint: "fp_#{ext_id}",
            first_seen_at: seen_at,
            last_seen_at: seen_at,
            changed_at: seen_at,
            facts: %{},
            attention: %{"outcome" => "pending"}
          })

        Map.merge(
          %{
            "id" => record.id,
            "record" => record,
            "sourceId" => record.source_id,
            "toolkit" => toolkit,
            "title" => record.title,
            "url" => url,
            "excerpt" => record.excerpt,
            "decision" => "ask",
            "role" => "act",
            "urgency" => "ask",
            "assessment" => %{"role" => "act", "reversible" => true},
            "arrivedAt" => seen_at
          },
          extra
        )
      end

      # Case A (P1-1): Desktop dismissed Feishu message `om_dismiss_1` -> cloud settles quietly.
      feishu_msg_url = "https://applink.feishu.cn/client/message/open?id=om_dismiss_1"
      feishu_chat_url = "https://applink.feishu.cn/client/chat/open?openChatId=oc_shared_group_1"
      rk_msg = "rk1:" <> String.duplicate("a", 32)
      mk_msg = MailInteraction.tr_key(rk_msg)
      rk_chat = "rk1:" <> String.duplicate("c", 32)
      mk_chat = MailInteraction.tr_key(rk_chat)

      conv_dismissed =
        %{"metadata" => %{"proactive" => %{owner => %{"enabled" => true}}}}
        |> MailInteraction.tr_apply(
          owner,
          %{
            "action" => "tr_observe",
            "key" => mk_msg,
            "root_key" => rk_msg,
            "anchor" => "feishu:om_dismiss_1",
            "title" => "Feishu msg 1",
            "source_url" => feishu_msg_url,
            "evidence_rev" => "ev1:1",
            "edges" => [],
            "reopen" => false
          },
          now_ms - 600_000,
          "t1"
        )
        |> then(fn c ->
          epoch = MailInteraction.tr_entries(c)[mk_msg]["message_id"]

          MailInteraction.tr_apply(
            c,
            owner,
            %{"action" => "tr_dismiss", "key" => mk_msg, "intent_epoch" => epoch},
            now_ms - 300_000,
            "t2"
          )
        end)
        # Also dismiss a chat-level `oc_shared_group_1` entry to verify it NEVER silences sibling messages.
        |> MailInteraction.tr_apply(
          owner,
          %{
            "action" => "tr_observe",
            "key" => mk_chat,
            "root_key" => rk_chat,
            "anchor" => "feishu:oc_shared_group_1",
            "title" => "Feishu group chat",
            "source_url" => feishu_chat_url,
            "evidence_rev" => "ev1:chat",
            "edges" => [],
            "reopen" => false
          },
          now_ms - 600_000,
          "t1c"
        )
        |> then(fn c ->
          epoch = MailInteraction.tr_entries(c)[mk_chat]["message_id"]

          MailInteraction.tr_apply(
            c,
            owner,
            %{"action" => "tr_dismiss", "key" => mk_chat, "intent_epoch" => epoch},
            now_ms - 300_000,
            "t2c"
          )
        end)

      item_feishu_msg = insert_item.("feishu_msg_1", feishu_msg_url, "feishu", %{})

      assert {:ok, :quiet} =
               Delivery.dispose(
                 ctx.ws_map,
                 ctx.home_ctx,
                 ctx.home,
                 ctx.profile,
                 conv_dismissed,
                 item_feishu_msg,
                 "Feishu update",
                 now_ms,
                 :free
               )

      assert Repo.get!(MemberSourceItem, item_feishu_msg["id"]).attention["outcome"] == "quiet"

      # Sibling message in the SAME chat `oc_shared_group_1` is NOT silenced by `oc_*` dismissal:
      # adding a quiet_window proves it reaches quiet_hours instead of desktop_dismissed!
      qw_dismissed =
        MailInteraction.configure_quiet_window(
          conv_dismissed,
          owner,
          %{
            "from_ms" => now_ms - 1_000,
            "until_ms" => now_ms + 3_600_000,
            "request_id" => "qw-oc-check"
          },
          now_ms,
          "t_qw_oc"
        )

      item_feishu_sibling = insert_item.("feishu_sibling", feishu_chat_url, "feishu", %{})

      assert {:ok, :deferred} =
               Delivery.dispose(
                 ctx.ws_map,
                 ctx.home_ctx,
                 ctx.home,
                 ctx.profile,
                 qw_dismissed,
                 item_feishu_sibling,
                 "Unrelated message in same Feishu chat",
                 now_ms,
                 :free
               )

      assert Repo.get!(MemberSourceItem, item_feishu_sibling["id"]).attention["reason"] ==
               "quiet_hours"

      # Case B (P1-4): Real production `interrupt` (`urgency: "high"`, `decision: "interrupt"`)
      # on the SAME dismissed `om_dismiss_1` is NEVER intercepted by desktop_dismissed.
      interrupt_item =
        insert_item.("feishu_interrupt", feishu_msg_url, "feishu", %{
          "decision" => "interrupt",
          "urgency" => "high",
          "assessment" => %{
            "role" => "act",
            "reversible" => true,
            "due" =>
              DateTime.from_unix!(now_ms + 30 * 60_000, :millisecond) |> DateTime.to_iso8601()
          }
        })

      assert {:ok, :deferred} =
               Delivery.dispose(
                 ctx.ws_map,
                 ctx.home_ctx,
                 ctx.home,
                 ctx.profile,
                 # In-meeting busy forces a clean deterministic :deferred("in_meeting") ONLY if
                 # desktop_dismissed did NOT intercept it first!
                 conv_dismissed,
                 interrupt_item,
                 "Urgent production incident",
                 now_ms,
                 {:busy, now_ms + 900_000}
               )

      assert Repo.get!(MemberSourceItem, interrupt_item["id"]).attention["reason"] == "in_meeting"

      # Case C (P2-2): Desktop proposed within 10m (`tr.delivered_at`) + present owner -> defers.
      # Exact 10m boundary (`now_ms - delivered_at == 10m`) does NOT defer.
      assert Accounts.present?(owner)
      rk_prop = "rk1:" <> String.duplicate("b", 32)
      mk_prop = MailInteraction.tr_key(rk_prop)
      proposed_at = now_ms - 120_000

      conv_proposed =
        %{"metadata" => %{"proactive" => %{owner => %{"enabled" => true}}}}
        |> MailInteraction.tr_apply(
          owner,
          %{
            "action" => "tr_observe",
            "key" => mk_prop,
            "root_key" => rk_prop,
            "anchor" => @slack_key,
            "title" => "Slack thread",
            "source_url" => @slack_url,
            "evidence_rev" => "ev1:2",
            "edges" => [],
            "reopen" => false
          },
          proposed_at - 1_000,
          "t3"
        )
        |> then(fn c ->
          epoch = MailInteraction.tr_entries(c)[mk_prop]["message_id"]

          MailInteraction.tr_apply(
            c,
            owner,
            %{"action" => "tr_propose", "key" => mk_prop, "intent_epoch" => epoch},
            proposed_at,
            "t4"
          )
        end)

      assert get_in(MailInteraction.tr_entries(conv_proposed), [mk_prop, "tr", "delivered_at"]) ==
               proposed_at

      item_slack = insert_item.("slack_1", @slack_url, "slack", %{})

      assert {:ok, :deferred} =
               Delivery.dispose(
                 ctx.ws_map,
                 ctx.home_ctx,
                 ctx.home,
                 ctx.profile,
                 conv_proposed,
                 item_slack,
                 "Slack update",
                 now_ms,
                 :free
               )

      deferred_att = Repo.get!(MemberSourceItem, item_slack["id"]).attention
      assert deferred_att["outcome"] == "deferred"
      assert deferred_att["reason"] == "desktop_proposed"
      assert deferred_att["next_at"] == proposed_at + 10 * 60 * 1_000

      # Exact 10m boundary (`proposed_at + 10m`) does NOT defer as `desktop_proposed`!
      at_boundary = proposed_at + 10 * 60 * 1_000
      item_boundary = insert_item.("slack_boundary", @slack_url, "slack", %{})

      assert {:ok, :deferred} =
               Delivery.dispose(
                 ctx.ws_map,
                 ctx.home_ctx,
                 ctx.home,
                 ctx.profile,
                 conv_proposed,
                 item_boundary,
                 "Slack update",
                 at_boundary,
                 {:busy, at_boundary + 900_000}
               )

      assert Repo.get!(MemberSourceItem, item_boundary["id"]).attention["reason"] == "in_meeting"

      # Owner away -> does NOT defer as desktop_proposed.
      assert :ok = Accounts.revoke_session(owner, ctx.session["id"])
      refute Accounts.present?(owner)

      item_slack_away = insert_item.("slack_away", @slack_url, "slack", %{})

      assert {:ok, :deferred} =
               Delivery.dispose(
                 ctx.ws_map,
                 ctx.home_ctx,
                 ctx.home,
                 ctx.profile,
                 conv_proposed,
                 item_slack_away,
                 "Slack update",
                 now_ms,
                 {:busy, now_ms + 900_000}
               )

      assert Repo.get!(MemberSourceItem, item_slack_away["id"]).attention["reason"] ==
               "in_meeting"

      # Case D (P1-2): Mixed grouped matter (Slack message mentioning PR #88 + GitHub PR #88)
      # must NOT silence the unrelated Slack member when PR #88 was dismissed on desktop!
      rk_pr = "rk1:" <> String.duplicate("d", 32)
      mk_pr = MailInteraction.tr_key(rk_pr)

      conv_pr_dismissed =
        %{"metadata" => %{"proactive" => %{owner => %{"enabled" => true}}}}
        |> MailInteraction.tr_apply(
          owner,
          %{
            "action" => "tr_observe",
            "key" => mk_pr,
            "root_key" => rk_pr,
            "anchor" => @github_key,
            "title" => "Billing PR #88",
            "source_url" => @github_url,
            "evidence_rev" => "ev1:pr",
            "edges" => [],
            "reopen" => false
          },
          now_ms - 600_000,
          "tp1"
        )
        |> then(fn c ->
          epoch = MailInteraction.tr_entries(c)[mk_pr]["message_id"]

          MailInteraction.tr_apply(
            c,
            owner,
            %{"action" => "tr_dismiss", "key" => mk_pr, "intent_epoch" => epoch},
            now_ms - 300_000,
            "tp2"
          )
        end)

      slack_other_url = "https://acme.slack.com/archives/C0FUSION1/p1796900000000999"

      item_slack_mention =
        insert_item.("slack_mention_pr88", slack_other_url, "slack", %{
          "title" => "Need sign-off alongside #{@github_url}",
          "excerpt" => "Separate Slack ask mentioning #{@github_url}"
        })

      item_gh_pr88 = insert_item.("gh_pr88", @github_url, "github", %{})
      mixed_group = Map.put(item_gh_pr88, "members", [item_gh_pr88, item_slack_mention])

      assert {:ok, :deferred} =
               Delivery.dispose(
                 ctx.ws_map,
                 ctx.home_ctx,
                 ctx.home,
                 ctx.profile,
                 conv_pr_dismissed,
                 mixed_group,
                 "Grouped Slack + GitHub PR #88",
                 now_ms,
                 {:busy, now_ms + 900_000}
               )

      assert Repo.get!(MemberSourceItem, item_gh_pr88["id"]).attention["reason"] == "in_meeting"

      assert Repo.get!(MemberSourceItem, item_slack_mention["id"]).attention["reason"] ==
               "in_meeting"

      # Case E (P2-3): Accepted desktop proposal (has acceptance_receipt, no task_id yet)
      # must NOT trigger 10m deferral even when owner is present.
      {:ok, session2} = Accounts.create_session(owner)

      Repo.update_all(
        from(s in AuthSession, where: s.id == ^session2["id"]),
        set: [client_kind: "electron", active_at: SystemsClock.utc_now()]
      )

      assert Accounts.present?(owner)

      conv_accepted =
        conv_proposed
        |> then(fn c ->
          epoch = MailInteraction.tr_entries(c)[mk_prop]["message_id"]

          MailInteraction.tr_apply(
            c,
            owner,
            %{
              "action" => "tr_accept",
              "key" => mk_prop,
              "lane" => "T",
              "intent_epoch" => epoch,
              "target" => "sandbox"
            },
            now_ms - 60_000,
            "t_acc"
          )
        end)

      item_slack_acc = insert_item.("slack_acc", @slack_url, "slack", %{})

      assert {:ok, :deferred} =
               Delivery.dispose(
                 ctx.ws_map,
                 ctx.home_ctx,
                 ctx.home,
                 ctx.profile,
                 conv_accepted,
                 item_slack_acc,
                 "Slack update",
                 now_ms,
                 {:busy, now_ms + 900_000}
               )

      assert Repo.get!(MemberSourceItem, item_slack_acc["id"]).attention["reason"] == "in_meeting"

      # Case F (real OTP): Real `direct_code` verification code is NEVER intercepted by
      # desktop_dismissed or desktop_proposed.
      otp_item =
        insert_item.("feishu_real_otp", feishu_msg_url, "feishu", %{
          "decision" => "interrupt",
          "urgency" => "high",
          "title" => "Your login verification code is 482910",
          "excerpt" => "Enter 482910 within 5 minutes.",
          "assessment" => %{"role" => "act", "code" => true, "reversible" => true}
        })

      assert CommaWeb.ProactiveCheck.QuietHours.pool_for(otp_item) == "code"

      assert CommaWeb.ProactiveCheck.QuietHours.direct_code_eligible?(
               Map.put(otp_item, "pool", "code"),
               "Verification code: 482910",
               now_ms
             )

      assert CommaWeb.ProactiveCheck.QuietHours.urgent_or_pierce?(otp_item, "code", now_ms)

      # Case G (P1-4): Real collector path (`MemberSourceIngest.provider_ids/2`) propagates
      # Feishu `om_*` messageId so message A is silenced while sibling B in the same `oc_*` chat passes.
      fact = %{
        "toolkit" => "feishu",
        "data" => %{
          "messages" => %{
            "matches" => [
              %{
                "permalink" => feishu_chat_url,
                "messageId" => "om_dismiss_1",
                "text" => "Message A in group"
              }
            ]
          }
        }
      }

      collected_pids = CommaWeb.MemberSourceIngest.provider_ids(fact, feishu_chat_url)
      assert collected_pids == %{"messageId" => "om_dismiss_1"}

      item_collected_a =
        insert_item.("feishu_collected_a", feishu_chat_url, "feishu", %{
          "messageId" => collected_pids["messageId"]
        })

      assert {:ok, :quiet} =
               Delivery.dispose(
                 ctx.ws_map,
                 ctx.home_ctx,
                 ctx.home,
                 ctx.profile,
                 conv_dismissed,
                 item_collected_a,
                 "Collected Feishu msg A",
                 now_ms,
                 :free
               )

      assert Repo.get!(MemberSourceItem, item_collected_a["id"]).attention["outcome"] == "quiet"

      item_collected_b =
        insert_item.("feishu_collected_b", feishu_chat_url, "feishu", %{
          "messageId" => "om_sibling_2"
        })

      assert {:ok, :deferred} =
               Delivery.dispose(
                 ctx.ws_map,
                 ctx.home_ctx,
                 ctx.home,
                 ctx.profile,
                 conv_dismissed,
                 item_collected_b,
                 "Collected Feishu sibling msg B",
                 now_ms,
                 {:busy, now_ms + 900_000}
               )

      assert Repo.get!(MemberSourceItem, item_collected_b["id"]).attention["reason"] ==
               "in_meeting"
    end

    test "R4-1/2/3: historical Home Gmail entry (no provider_ids) matches desktop read_root thread_id",
         ctx do
      owner = ctx.user["id"]
      mail_key = MailInteraction.key("ca_gmail", "18c4a1234567890a")

      {:ok, _} =
        ConversationServer.mail_interaction(
          ctx.group,
          ctx.home,
          owner,
          ctx.home_ctx.agent_id,
          %{
            "action" => "present",
            "key" => mail_key,
            "account_id" => "ca_gmail",
            "thread_id" => "18c4a1234567890a",
            "message_id" => "18c4a2222222222b",
            "subject" => "Q4 budget sign-off",
            "source_url" =>
              "https://mail.google.com/mail/?authuser=owner@example.com#inbox/18c4a2222222222b",
            "text" => "Q4 budget sign-off",
            "automatic" => true,
            "request_id" => "req-hist-gmail-present"
          }
        )

      {:ok, conv} = Conversations.get_group_conversation_record(ctx.group, ctx.home)
      gen = MailInteraction.entries(conv)[mail_key]["generation"]

      {:ok, _} =
        ConversationServer.mail_interaction(
          ctx.group,
          ctx.home,
          owner,
          ctx.home_ctx.agent_id,
          %{
            "action" => "handled",
            "key" => mail_key,
            "generation" => gen,
            "request_id" => "req-hist-gmail-handled"
          }
        )

      {:ok, conv_handled} = Conversations.get_group_conversation_record(ctx.group, ctx.home)
      handled_at_ms = MailInteraction.entries(conv_handled)[mail_key]["changed_at"]
      old_ts = DateTime.from_unix!(handled_at_ms - 60_000, :millisecond) |> DateTime.to_iso8601()

      # Desktop anchor is message M1 (different from M2 in Home), while read_root resolves
      # thread_id T = "18c4a1234567890a" and message_id M1 = "18c4a1111111111a".
      counter =
        install_tr_ports(
          now_ms: handled_at_ms + 10_000,
          msg_ts: old_ts,
          r_bp: 9_000,
          extra_read: %{
            "subject" => "owner@example.com",
            "url" =>
              "https://mail.google.com/mail/?authuser=owner@example.com#inbox/18c4a1111111111a",
            "thread_id" => "18c4a1234567890a",
            "message_id" => "18c4a1111111111a"
          }
        )

      assert {:ok, %{ok: false, skipped_reason: :home_handled}} =
               ProactiveTr.trigger(
                 ctx.user,
                 ctx.session,
                 trigger_req(ctx.workspace.id, "gmail", "gmail:18c4a1111111111a")
               )

      assert %{decides: 0, enqueues: 0} =
               Agent.get(counter, &Map.take(&1, [:decides, :enqueues]))
    end

    test "R4-1: Feishu cloud Delivery persists provider_ids in Home MailInteraction so desktop matches om_A without affecting sibling om_B",
         ctx do
      now_ms = SystemsClock.system_time(:millisecond)
      owner = ctx.user["id"]
      seen_at = DateTime.from_unix!((now_ms - 60_000) * 1_000, :microsecond)
      chat_url = "https://applink.feishu.cn/client/chat/open?openChatId=oc_shared_chat_r4"

      Repo.insert!(%Comma.Data.MemberSourceState{
        profile_id: ctx.profile.id,
        source_id: "ca_feishu",
        toolkit: "feishu",
        collected_at: seen_at,
        attempted_at: seen_at,
        current_keys: ["feishu_r4_a"]
      })

      record =
        Repo.insert!(%MemberSourceItem{
          profile_id: ctx.profile.id,
          source_id: "ca_feishu",
          toolkit: "feishu",
          item_key: "feishu_r4_a",
          title: "Feishu R4 Message A",
          url: chat_url,
          excerpt: "Please review message A",
          fingerprint: "fp_feishu_r4_a",
          first_seen_at: seen_at,
          last_seen_at: seen_at,
          changed_at: seen_at,
          facts: %{},
          attention: %{}
        })

      item = %{
        "id" => record.id,
        "record" => record,
        "sourceId" => "ca_feishu",
        "toolkit" => "feishu",
        "title" => record.title,
        "url" => chat_url,
        "excerpt" => record.excerpt,
        "messageId" => "om_home_handled_1",
        "decision" => "ask",
        "role" => "act",
        "urgency" => "ask",
        "assessment" => %{"role" => "act", "reversible" => true},
        "arrivedAt" => seen_at
      }

      {:ok, conv0} = Conversations.get_group_conversation_record(ctx.group, ctx.home)

      assert {:ok, :routed} =
               Delivery.dispose(
                 ctx.ws_map,
                 ctx.home_ctx,
                 ctx.home,
                 ctx.profile,
                 conv0,
                 item,
                 "Feishu R4 Message A",
                 now_ms,
                 :free
               )

      {:ok, conv_routed} = Conversations.get_group_conversation_record(ctx.group, ctx.home)

      {home_key, entry} =
        conv_routed
        |> MailInteraction.entries()
        |> Enum.find(fn {_k, e} ->
          get_in(e, ["provider_ids", "messageId"]) == "om_home_handled_1"
        end)

      assert entry["source_url"] == chat_url
      assert entry["provider_ids"] == %{"messageId" => "om_home_handled_1"}

      {:ok, _} =
        ConversationServer.mail_interaction(
          ctx.group,
          ctx.home,
          owner,
          ctx.home_ctx.agent_id,
          %{
            "action" => "handled",
            "key" => home_key,
            "generation" => entry["generation"],
            "request_id" => "req-feishu-r4-handled"
          }
        )

      {:ok, conv_handled} = Conversations.get_group_conversation_record(ctx.group, ctx.home)
      handled_entry = MailInteraction.entries(conv_handled)[home_key]
      assert handled_entry["provider_ids"] == %{"messageId" => "om_home_handled_1"}
      handled_at_ms = handled_entry["changed_at"]
      old_ts = DateTime.from_unix!(handled_at_ms - 60_000, :millisecond) |> DateTime.to_iso8601()

      counter_a =
        install_tr_ports(
          now_ms: handled_at_ms + 10_000,
          msg_ts: old_ts,
          r_bp: 9_000,
          extra_read: %{"subject" => "ou_owner", "url" => chat_url}
        )

      assert {:ok, %{ok: false, skipped_reason: :home_handled}} =
               ProactiveTr.trigger(
                 ctx.user,
                 ctx.session,
                 trigger_req(ctx.workspace.id, "feishu", "feishu:om_home_handled_1")
               )

      assert %{decides: 0, enqueues: 0} =
               Agent.get(counter_a, &Map.take(&1, [:decides, :enqueues]))

      # Sibling message om_home_sibling_2 in the SAME chat oc_shared_chat_r4 is NOT intercepted.
      counter_b =
        install_tr_ports(
          now_ms: handled_at_ms + 10_000,
          msg_ts: old_ts,
          r_bp: 9_000,
          t_bp: 1_000,
          extra_read: %{
            "subject" => "ou_owner",
            "url" => chat_url,
            "messages" => [
              %{
                "id" => "m1",
                "author_id" => "ou_other",
                "text" => "Can you draft the rollout plan for sibling msg B?",
                "ts" => "2026-12-10T10:00:00Z"
              },
              %{
                "id" => "m2",
                "author_id" => "ou_owner",
                "text" => "Yes, I own this and will ship it today.",
                "ts" => old_ts
              }
            ]
          }
        )

      assert {:ok, %{ok: true, lane: "R"}} =
               ProactiveTr.trigger(
                 ctx.user,
                 ctx.session,
                 trigger_req(ctx.workspace.id, "feishu", "feishu:om_home_sibling_2")
               )

      assert Agent.get(counter_b, & &1.enqueues) == 1
    end

    test "R4-4: MemberSourceIngest.provider_ids matches same-chat Lark messages by timestamp/excerpt and never steals a sibling om_*" do
      chat_url = "https://applink.feishu.cn/client/chat/open?openChatId=oc_multi_match_chat"

      fact = %{
        "toolkit" => "feishu",
        "data" => %{
          "messages" => %{
            "matches" => [
              %{
                "permalink" => chat_url,
                "messageId" => "om_old",
                "messageTimestamp" => "2026-12-22T10:00:00Z",
                "text" => "Older filtered message in same group"
              },
              %{
                "permalink" => chat_url,
                "messageId" => "om_new",
                "messageTimestamp" => "2026-12-22T10:01:00Z",
                "text" => "Newer candidate message in same group"
              }
            ]
          }
        }
      }

      candidate_new = %{
        "url" => chat_url,
        "excerpt" => "Newer candidate message in same group",
        "facts" => %{"messageTimestamp" => "2026-12-22T10:01:00Z"}
      }

      assert CommaWeb.MemberSourceIngest.provider_ids(fact, candidate_new) == %{
               "messageId" => "om_new"
             }

      # Ambiguous candidate with no matching timestamp/excerpt (and bare URL) returns %{} instead of stealing om_old.
      ambiguous_candidate = %{
        "url" => chat_url,
        "excerpt" => "Different unindexed text",
        "facts" => %{}
      }

      assert CommaWeb.MemberSourceIngest.provider_ids(fact, ambiguous_candidate) == %{}
      assert CommaWeb.MemberSourceIngest.provider_ids(fact, chat_url) == %{}
    end

    test "R5-1: Gmail M!=T desktop observe->propose->dismiss matches cloud Delivery & MorningBrief, and Home present clears stale provider_ids",
         ctx do
      owner = ctx.user["id"]
      now_ms = @t0
      seen_at = DateTime.from_unix!(now_ms * 1_000, :microsecond)
      gmail_t = "18c4a9999999999t"
      gmail_m = "18c4a1111111111a"
      gmail_url = "https://mail.google.com/mail/?authuser=owner@example.com#inbox/#{gmail_m}"

      # 1. Desktop triggers on message-ID anchor `gmail:M`; read_root resolves thread_id T & message_id M.
      _counter =
        install_tr_ports(
          now_ms: now_ms,
          r_bp: 1_000,
          t_bp: 9_000,
          extra_read: %{
            "subject" => "owner@example.com",
            "url" => gmail_url,
            "thread_id" => gmail_t,
            "message_id" => gmail_m,
            "messages" => [
              %{
                "id" => "m1",
                "author_id" => "other@example.com",
                "text" => "Can you sign off on the Q4 budget?",
                "ts" => "2026-12-10T10:00:00Z"
              },
              %{
                "id" => "m2",
                "author_id" => "owner@example.com",
                "text" => "On it.",
                "ts" => "2026-12-10T10:05:00Z"
              }
            ]
          }
        )

      assert {:ok, %{ok: true, lane: "T", root_key: root_key}} =
               ProactiveTr.trigger(
                 ctx.user,
                 ctx.session,
                 trigger_req(ctx.workspace.id, "gmail", "gmail:#{gmail_m}")
               )

      {:ok, conv_proposed} = Conversations.get_group_conversation_record(ctx.group, ctx.home)
      tr_mk = MailInteraction.tr_key(root_key)
      tr_entry = MailInteraction.tr_entries(conv_proposed)[tr_mk]
      assert tr_entry["provider_ids"] == %{"threadId" => gmail_t, "messageId" => gmail_m}

      # 2. Cloud Delivery sees Gmail item with threadId T + messageId M + #inbox/M while proposal is active (<10m).
      item_proposed_rec =
        Repo.insert!(%MemberSourceItem{
          profile_id: ctx.profile.id,
          source_id: "ca_gmail",
          toolkit: "gmail",
          item_key: "gmail_r5_prop",
          title: "Q4 budget",
          url: gmail_url,
          excerpt: "Sign off needed",
          fingerprint: "fp_gmail_r5_prop",
          first_seen_at: seen_at,
          last_seen_at: seen_at,
          changed_at: seen_at,
          facts: %{},
          provider_ids: %{"threadId" => gmail_t, "messageId" => gmail_m},
          attention: %{}
        })

      cloud_item_prop = %{
        "id" => item_proposed_rec.id,
        "record" => item_proposed_rec,
        "sourceId" => "ca_gmail",
        "toolkit" => "gmail",
        "title" => item_proposed_rec.title,
        "url" => gmail_url,
        "excerpt" => item_proposed_rec.excerpt,
        "provider_ids" => %{"threadId" => gmail_t, "messageId" => gmail_m},
        "decision" => "ask",
        "role" => "act",
        "urgency" => "ask",
        "assessment" => %{"role" => "act", "reversible" => true},
        "arrivedAt" => seen_at
      }

      delivered_at = get_in(tr_entry, ["tr", "delivered_at"])

      assert {:ok, :deferred} =
               Delivery.dispose(
                 ctx.ws_map,
                 ctx.home_ctx,
                 ctx.home,
                 ctx.profile,
                 conv_proposed,
                 cloud_item_prop,
                 "Q4 budget email",
                 delivered_at + 60_000,
                 :free
               )

      assert Repo.get!(MemberSourceItem, item_proposed_rec.id).attention["reason"] ==
               "desktop_proposed"

      # 3. Desktop dismisses the TR entry -> cloud Delivery settles quiet AND MorningBrief excludes it!
      {:ok, _} =
        ConversationServer.mail_tr(ctx.group, ctx.home, owner, %{
          "action" => "tr_dismiss",
          "key" => tr_mk,
          "intent_epoch" => tr_entry["message_id"]
        })

      {:ok, conv_dismissed} = Conversations.get_group_conversation_record(ctx.group, ctx.home)

      item_dismissed_rec =
        Repo.insert!(%MemberSourceItem{
          profile_id: ctx.profile.id,
          source_id: "ca_gmail",
          toolkit: "gmail",
          item_key: "gmail_r5_dism",
          title: "Q4 budget",
          url: gmail_url,
          excerpt: "Sign off needed",
          fingerprint: "fp_gmail_r5_dism",
          first_seen_at: seen_at,
          last_seen_at: seen_at,
          changed_at: seen_at,
          facts: %{},
          provider_ids: %{"threadId" => gmail_t, "messageId" => gmail_m},
          attention: %{}
        })

      cloud_item_dism = %{
        cloud_item_prop
        | "id" => item_dismissed_rec.id,
          "record" => item_dismissed_rec
      }

      assert {:ok, :quiet} =
               Delivery.dispose(
                 ctx.ws_map,
                 ctx.home_ctx,
                 ctx.home,
                 ctx.profile,
                 conv_dismissed,
                 cloud_item_dism,
                 "Q4 budget email",
                 delivered_at + 120_000,
                 :free
               )

      assert Repo.get!(MemberSourceItem, item_dismissed_rec.id).attention["outcome"] == "quiet"

      # MorningBrief filter uses canonical_identity_match? against tr_entries:
      # verify dismissed TR entry matches cloud item carrying only threadId T (even different message M2).
      cloud_other_msg_in_thread = %{
        "toolkit" => "gmail",
        "url" =>
          "https://mail.google.com/mail/?authuser=owner@example.com#inbox/18c4a2222222222b",
        "provider_ids" => %{"threadId" => gmail_t, "messageId" => "18c4a2222222222b"}
      }

      assert SalixStore.ProactiveKernel.canonical_identity_match?(
               MailInteraction.tr_entries(conv_dismissed)[tr_mk],
               cloud_other_msg_in_thread
             )

      # 4. Home `present` without provider_ids clears stale om_A, while `handled` preserves om_A.
      home_mk = MailInteraction.key("ca_feishu", "oc_clear_test")

      {:ok, e1} =
        ConversationServer.mail_interaction(
          ctx.group,
          ctx.home,
          owner,
          ctx.home_ctx.agent_id,
          %{
            "action" => "present",
            "key" => home_mk,
            "account_id" => "ca_feishu",
            "thread_id" => "oc_clear_test",
            "message_id" => "obs_1",
            "subject" => "Feishu group",
            "source_url" => "https://applink.feishu.cn/client/chat/open?openChatId=oc_clear_test",
            "provider_ids" => %{"messageId" => "om_A"},
            "text" => "Msg A",
            "automatic" => true,
            "request_id" => "req-r5-p1"
          }
        )

      assert e1["provider_ids"] == %{"messageId" => "om_A"}

      {:ok, e2} =
        ConversationServer.mail_interaction(
          ctx.group,
          ctx.home,
          owner,
          ctx.home_ctx.agent_id,
          %{
            "action" => "handled",
            "key" => home_mk,
            "generation" => e1["generation"],
            "request_id" => "req-r5-h1"
          }
        )

      assert e2["provider_ids"] == %{"messageId" => "om_A"}

      {:ok, e3} =
        ConversationServer.mail_interaction(
          ctx.group,
          ctx.home,
          owner,
          ctx.home_ctx.agent_id,
          %{
            "action" => "present",
            "key" => home_mk,
            "generation" => e2["generation"],
            "account_id" => "ca_feishu",
            "thread_id" => "oc_clear_test",
            "message_id" => "obs_2",
            "subject" => "Feishu group",
            "source_url" => "https://applink.feishu.cn/client/chat/open?openChatId=oc_clear_test",
            "text" => "Msg without om id",
            "automatic" => true,
            "request_id" => "req-r5-p2"
          }
        )

      assert is_nil(e3["provider_ids"])
    end

    test "R5-3 (P1-3): crossing quiet hours after pregate stops before admit/Decide (0 evals, seen? == false) and stops before edge reads",
         ctx do
      ctx.profile
      |> Ecto.Changeset.change(timezone: "Asia/Tokyo")
      |> Repo.update!()

      # 2026-12-10 12:59:59 UTC == 21:59:59 Asia/Tokyo -> 22:00:01 Asia/Tokyo
      t_before = DateTime.to_unix(~U[2026-12-10 12:59:59Z], :millisecond)
      t_after = DateTime.to_unix(~U[2026-12-10 13:00:01Z], :millisecond)

      clock_state =
        start_supervised!(Supervisor.child_spec({Agent, fn -> t_before end}, id: make_ref()))

      eval_calls =
        start_supervised!(Supervisor.child_spec({Agent, fn -> 0 end}, id: make_ref()))

      _counter =
        install_tr_ports(
          clock: fn -> %{now_ms: Agent.get(clock_state, & &1)} end,
          r_bp: 9_000,
          t_bp: 1_000,
          on_decide: fn entrypoint ->
            if entrypoint == "proactive_tr_pregate" do
              # Advance clock past 22:00 right as pregate finishes (before admit/evaluate).
              Agent.update(clock_state, fn _ -> t_after end)
            end

            if entrypoint == "proactive_tr_evaluate" do
              Agent.update(eval_calls, &(&1 + 1))
            end
          end
        )

      assert {:ok, %{ok: false, skipped_reason: :quiet_hours, root_key: root_key}} =
               ProactiveTr.trigger(
                 ctx.user,
                 ctx.session,
                 trigger_req(ctx.workspace.id, "github", @github_key)
               )

      assert Agent.get(eval_calls, & &1) == 0

      assert [] ==
               Repo.all(
                 from(u in Comma.Data.ProactiveTrUsage,
                   where:
                     u.owner_user_id == ^ctx.user["id"] and u.root_key == ^root_key and
                       u.kind in ["evaluate", "quiet"]
                 )
               )

      # Subcase B: crossing quiet hours right after root read stops before reading any linked edge!
      edge_clock =
        start_supervised!(Supervisor.child_spec({Agent, fn -> t_before end}, id: make_ref()))

      edge_reads =
        start_supervised!(Supervisor.child_spec({Agent, fn -> 0 end}, id: make_ref()))

      read_ports = %{
        clock: fn -> %{now_ms: Agent.get(edge_clock, & &1)} end,
        sources: %{
          grants: fn _ws, _owner, _profile ->
            %{
              "github" => %{
                source: %{"id" => "ca_github", "kind" => "managed_oauth", "appId" => "github"},
                identity: %{
                  "provider_user_id" => "fusion-owner",
                  "login" => "fusion-owner",
                  "id" => 101
                },
                subject: "101"
              },
              "slack" => %{
                source: %{"id" => "ca_slack", "kind" => "managed_oauth", "appId" => "slack"},
                identity: %{
                  "team_id" => "T1",
                  "user_id" => "U_OWNER",
                  "provider_user_id" => "U_OWNER"
                },
                subject: "T1:U_OWNER"
              }
            }
          end,
          read: fn op, _grant, _anchor ->
            if op == :edge do
              Agent.update(edge_reads, &(&1 + 1))
            else
              # Root read completes right as quiet hours starts!
              Agent.update(edge_clock, fn _ -> t_after end)
            end

            {:ok,
             %{
               "title" => "Billing PR #88",
               "url" => @github_url,
               "state" => "open",
               "subject" => "101",
               "complete" => true,
               "owner_ids" => ["fusion-owner"],
               "assignees" => ["fusion-owner"],
               "messages" => [
                 %{
                   "id" => "m1",
                   "author_id" => "U_OTHER",
                   "text" => "See linked Slack thread #{@slack_url}",
                   "ts" => "2026-12-10T10:00:00Z"
                 }
               ],
               "edges" => []
             }}
          end
        },
        decide: fn _args, _ep, _dl -> flunk("must not run decide when quiet hours began") end,
        enqueue: fn _job -> flunk("must not enqueue") end,
        owner_background: fn _scope -> %{} end
      }

      SystemsRuntime.put_env(:comma_web, :proactive_tr_ports, read_ports)

      assert {:ok, %{ok: false, skipped_reason: :quiet_hours}} =
               ProactiveTr.trigger(
                 ctx.user,
                 ctx.session,
                 trigger_req(ctx.workspace.id, "github", "github:acme/billing/pull/89")
               )

      assert Agent.get(edge_reads, & &1) == 0
    end

    test "R5-4 (P2-1): home_handled_stale? fails open when any message lacks a timestamp", ctx do
      owner = ctx.user["id"]
      mail_key = MailInteraction.key("github", "acme/billing/88")

      {:ok, e1} =
        ConversationServer.mail_interaction(
          ctx.group,
          ctx.home,
          owner,
          ctx.home_ctx.agent_id,
          %{
            "action" => "present",
            "key" => mail_key,
            "account_id" => "github",
            "thread_id" => "acme/billing/88",
            "message_id" => "m-p2-1",
            "subject" => "Billing PR #88",
            "source_url" => @github_url,
            "text" => "Billing PR #88",
            "automatic" => true,
            "request_id" => "req-p2-1-p"
          }
        )

      {:ok, e2} =
        ConversationServer.mail_interaction(
          ctx.group,
          ctx.home,
          owner,
          ctx.home_ctx.agent_id,
          %{
            "action" => "handled",
            "key" => mail_key,
            "generation" => e1["generation"],
            "request_id" => "req-p2-1-h"
          }
        )

      handled_at_ms = e2["changed_at"]
      old_ts = DateTime.from_unix!(handled_at_ms - 60_000, :millisecond) |> DateTime.to_iso8601()

      # Message 1 is older than handled_at, message 2 has NO timestamp -> must fail open!
      counter =
        install_tr_ports(
          now_ms: handled_at_ms + 10_000,
          r_bp: 9_000,
          t_bp: 1_000,
          extra_read: %{
            "messages" => [
              %{
                "id" => "m1",
                "author_id" => "U_OTHER",
                "text" => "Old message",
                "ts" => old_ts
              },
              %{
                "id" => "m2",
                "author_id" => "fusion-owner",
                "text" => "Newer message missing timestamp"
              }
            ]
          }
        )

      assert {:ok, %{ok: true, lane: "R"}} =
               ProactiveTr.trigger(
                 ctx.user,
                 ctx.session,
                 trigger_req(ctx.workspace.id, "github", @github_key)
               )

      assert Agent.get(counter, & &1.enqueues) == 1
    end

    test "R5-5: real direct_code OTP item on a desktop-dismissed anchor is NOT intercepted and routes via Delivery",
         ctx do
      owner = ctx.user["id"]
      now_ms = SystemsClock.system_time(:millisecond)
      seen_at = DateTime.from_unix!((now_ms - 5_000) * 1_000, :microsecond)
      feishu_msg_url = "https://applink.feishu.cn/client/message/open?id=om_otp_dismissed_1"

      # Dismiss om_otp_dismissed_1 on desktop first.
      rk = "rk1:" <> String.duplicate("f", 32)
      mk = MailInteraction.tr_key(rk)

      {:ok, obs} =
        ConversationServer.mail_tr(ctx.group, ctx.home, owner, %{
          "action" => "tr_observe",
          "key" => mk,
          "root_key" => rk,
          "anchor" => "feishu:om_otp_dismissed_1",
          "title" => "Verification code",
          "source_url" => feishu_msg_url,
          "evidence_rev" => "ev1:otp",
          "edges" => [],
          "reopen" => false
        })

      {:ok, _} =
        ConversationServer.mail_tr(ctx.group, ctx.home, owner, %{
          "action" => "tr_dismiss",
          "key" => mk,
          "intent_epoch" => obs["message_id"]
        })

      {:ok, conv_dismissed} = Conversations.get_group_conversation_record(ctx.group, ctx.home)

      Repo.insert!(%Comma.Data.MemberSourceState{
        profile_id: ctx.profile.id,
        source_id: "ca_feishu",
        toolkit: "feishu",
        collected_at: seen_at,
        attempted_at: seen_at,
        current_keys: ["feishu_real_otp_e2e"]
      })

      otp_rec =
        Repo.insert!(%MemberSourceItem{
          profile_id: ctx.profile.id,
          source_id: "ca_feishu",
          toolkit: "feishu",
          item_key: "feishu_real_otp_e2e",
          title: "Your login verification code is 482910",
          url: feishu_msg_url,
          excerpt: "Enter 482910 within 5 minutes.",
          fingerprint: "fp_feishu_real_otp_e2e",
          first_seen_at: seen_at,
          last_seen_at: seen_at,
          changed_at: seen_at,
          facts: %{},
          provider_ids: %{"messageId" => "om_otp_dismissed_1"},
          attention: %{}
        })

      otp_item = %{
        "id" => otp_rec.id,
        "record" => otp_rec,
        "sourceId" => "ca_feishu",
        "toolkit" => "feishu",
        "title" => otp_rec.title,
        "url" => feishu_msg_url,
        "excerpt" => otp_rec.excerpt,
        "messageId" => "om_otp_dismissed_1",
        "decision" => "interrupt",
        "role" => "act",
        "urgency" => "high",
        "pool" => "code",
        "assessment" => %{"role" => "act", "code" => true, "reversible" => true},
        "arrivedAt" => seen_at
      }

      assert {:ok, :routed} =
               Delivery.dispose(
                 ctx.ws_map,
                 ctx.home_ctx,
                 ctx.home,
                 ctx.profile,
                 conv_dismissed,
                 otp_item,
                 "Your verification code is 482910",
                 now_ms,
                 :free
               )

      assert Repo.get!(MemberSourceItem, otp_rec.id).attention["outcome"] == "routed"

      {:ok, raw_msgs} =
        Conversations.list_group_conversation_messages(ctx.group, ctx.home)

      direct_code_msg =
        Enum.find(raw_msgs, fn msg ->
          meta = msg["metadata"] || %{}
          meta["proactive_direct"] == true and meta["proactive_pool"] == "code"
        end)

      assert is_map(direct_code_msg)
    end

    test "R6 P1-1: MorningBrief.gather_sections excludes dismissed Gmail M!=T OpenThread",
         ctx do
      owner = ctx.user["id"]
      now = ~U[2026-12-22 08:00:00Z]
      now_ms = DateTime.to_unix(now, :millisecond)
      gmail_m = "18c4a1111111111a"
      gmail_t = "18c4a9999999999t"
      gmail_other = "18c4a7777777777c"
      url_m = "https://mail.google.com/mail/?authuser=owner@example.com#inbox/#{gmail_m}"
      url_other = "https://mail.google.com/mail/?authuser=owner@example.com#inbox/#{gmail_other}"

      profile =
        ctx.profile
        |> Ecto.Changeset.change(
          sources:
            ctx.profile.sources ++
              [
                %{
                  "id" => "ca_gmail",
                  "connectionId" => "ca_gmail",
                  "kind" => "managed_oauth",
                  "appId" => "gmail",
                  "toolkit" => "gmail",
                  "enabled" => true
                }
              ]
        )
        |> Repo.update!()

      # Insert two open assigned %OpenThread{} rows (no provider_ids column on OpenThread).
      ev_at = DateTime.from_unix!((now_ms - 3_600_000) * 1_000, :microsecond)

      ot_m =
        Repo.insert!(%Comma.Data.OpenThread{
          profile_id: profile.id,
          source_id: "ca_gmail",
          toolkit: "gmail",
          thread_key: "tk_r6_m",
          kind: "assigned",
          status: "open",
          summary: "Sign off Q4 budget (dismissed on desktop)",
          counterpart: "Alex",
          url: url_m,
          evidence_at: ev_at,
          changed_at: ev_at,
          first_seen_at: ev_at
        })

      ot_other =
        Repo.insert!(%Comma.Data.OpenThread{
          profile_id: profile.id,
          source_id: "ca_gmail",
          toolkit: "gmail",
          thread_key: "tk_r6_other",
          kind: "assigned",
          status: "open",
          summary: "Unrelated Gmail thread that must stay",
          counterpart: "Pat",
          url: url_other,
          evidence_at: ev_at,
          changed_at: ev_at,
          first_seen_at: ev_at
        })

      # Insert MemberSourceItem pool row for url_m carrying threadId T + messageId M.
      pool_row =
        Repo.insert!(%MemberSourceItem{
          profile_id: profile.id,
          source_id: "ca_gmail",
          toolkit: "gmail",
          item_key: :crypto.hash(:sha256, url_m) |> Base.encode16(case: :lower),
          title: "Sign off Q4 budget",
          url: url_m,
          excerpt: "Budget sign-off",
          fingerprint: "fp_r6_m",
          first_seen_at: ev_at,
          last_seen_at: ev_at,
          changed_at: ev_at,
          facts: %{},
          provider_ids: %{"threadId" => gmail_t, "messageId" => gmail_m},
          attention: %{}
        })

      # Build conversation with a desktop-dismissed TR entry carrying threadId T + messageId M.
      rk = "rk1:" <> String.duplicate("9", 32)
      mk = MailInteraction.tr_key(rk)

      conv =
        %{"metadata" => %{"proactive" => %{owner => %{"enabled" => true}}}}
        |> MailInteraction.tr_apply(
          owner,
          %{
            "action" => "tr_observe",
            "key" => mk,
            "root_key" => rk,
            "anchor" => "gmail:#{gmail_m}",
            "title" => "Sign off Q4 budget",
            "source_url" => url_m,
            "provider_ids" => %{"threadId" => gmail_t, "messageId" => gmail_m},
            "evidence_rev" => "ev1:r6",
            "edges" => [],
            "reopen" => false
          },
          now_ms - 120_000,
          "tr_r6_1"
        )
        |> then(fn c ->
          epoch = MailInteraction.tr_entries(c)[mk]["message_id"]

          MailInteraction.tr_apply(
            c,
            owner,
            %{"action" => "tr_dismiss", "key" => mk, "intent_epoch" => epoch},
            now_ms - 60_000,
            "tr_r6_2"
          )
        end)

      # Case A: Pool row exists -> url_m excluded, url_other retained.
      sections_with_pool =
        CommaWeb.ProactiveMorningBrief.gather_sections(profile, conv, now, now_ms, now, "UTC")

      ids_with_pool = Enum.map(sections_with_pool.open_threads, & &1["id"])
      refute ot_m.id in ids_with_pool
      assert ot_other.id in ids_with_pool

      # Case B: Pool row pruned -> gmail:message:<id> fallback still excludes url_m, keeps url_other.
      Repo.delete!(pool_row)

      sections_without_pool =
        CommaWeb.ProactiveMorningBrief.gather_sections(profile, conv, now, now_ms, now, "UTC")

      ids_without_pool = Enum.map(sections_without_pool.open_threads, & &1["id"])
      refute ot_m.id in ids_without_pool
      assert ot_other.id in ids_without_pool

      # Case C (R7 P1): Feishu group URL `openChatId=oc_brief_shared` OpenThread A must NOT
      # inherit `provider_ids` from the pool row overwritten by newer message B (`om_B`):
      # dismissing `feishu:om_B` on desktop must keep A in `open_threads`!
      feishu_chat_url = "https://applink.feishu.cn/client/chat/open?openChatId=oc_brief_shared"

      profile_with_feishu =
        profile
        |> Ecto.Changeset.change(
          sources:
            profile.sources ++
              [
                %{
                  "id" => "ca_feishu",
                  "connectionId" => "ca_feishu",
                  "kind" => "managed_oauth",
                  "appId" => "feishu",
                  "toolkit" => "feishu",
                  "enabled" => true
                }
              ]
        )
        |> Repo.update!()

      ot_feishu_a =
        Repo.insert!(%Comma.Data.OpenThread{
          profile_id: profile_with_feishu.id,
          source_id: "ca_feishu",
          toolkit: "feishu",
          thread_key: "tk_r7_feishu_a",
          kind: "assigned",
          status: "open",
          summary: "Earlier Feishu ask A in shared group",
          counterpart: "Lin",
          url: feishu_chat_url,
          evidence_at: ev_at,
          changed_at: ev_at,
          first_seen_at: ev_at
        })

      # Pool row for the same chat URL was overwritten in-place by newer message B (`om_B`).
      Repo.insert!(%MemberSourceItem{
        profile_id: profile_with_feishu.id,
        source_id: "ca_feishu",
        toolkit: "feishu",
        item_key: :crypto.hash(:sha256, feishu_chat_url) |> Base.encode16(case: :lower),
        title: "Newer Feishu msg B",
        url: feishu_chat_url,
        excerpt: "Message B in same group",
        fingerprint: "fp_r7_feishu_b",
        first_seen_at: ev_at,
        last_seen_at: ev_at,
        changed_at: ev_at,
        facts: %{},
        provider_ids: %{"messageId" => "om_B"},
        attention: %{}
      })

      rk_feishu_b = "rk1:" <> String.duplicate("8", 32)
      mk_feishu_b = MailInteraction.tr_key(rk_feishu_b)

      conv_feishu =
        conv
        |> MailInteraction.tr_apply(
          owner,
          %{
            "action" => "tr_observe",
            "key" => mk_feishu_b,
            "root_key" => rk_feishu_b,
            "anchor" => "feishu:om_B",
            "title" => "Newer Feishu msg B",
            "source_url" => feishu_chat_url,
            "provider_ids" => %{"messageId" => "om_B"},
            "evidence_rev" => "ev1:r7b",
            "edges" => [],
            "reopen" => false
          },
          now_ms - 120_000,
          "tr_r7_1"
        )
        |> then(fn c ->
          epoch = MailInteraction.tr_entries(c)[mk_feishu_b]["message_id"]

          MailInteraction.tr_apply(
            c,
            owner,
            %{"action" => "tr_dismiss", "key" => mk_feishu_b, "intent_epoch" => epoch},
            now_ms - 60_000,
            "tr_r7_2"
          )
        end)

      sections_feishu =
        CommaWeb.ProactiveMorningBrief.gather_sections(
          profile_with_feishu,
          conv_feishu,
          now,
          now_ms,
          now,
          "UTC"
        )

      ids_feishu = Enum.map(sections_feishu.open_threads, & &1["id"])
      assert ot_feishu_a.id in ids_feishu
      refute ot_m.id in ids_feishu
      assert ot_other.id in ids_feishu

      # Case D (R8 + R9): Outlook OWA webLink (`?ItemID=...&exvsurl=1`) OpenThread matches
      # dismissed Outlook TR both WITH the `MemberSourceItem` pool row AND AFTER the pool row
      # is pruned (5-day retention vs 14-day OpenThread), while unrelated OWA mail, calendar-only
      # (`eventId`) row, and Feishu group A all remain in the unclipped `review_open_threads`.
      owa_msg_id = "AAMkAGI2TG93AAA="
      owa_url_dismissed = "https://outlook.live.com/owa/?ItemID=AAMkAGI2TG93AAA%3D&exvsurl=1"
      owa_url_other = "https://outlook.live.com/owa/?ItemID=AAMkAGI2OTHER99%3D&exvsurl=1"
      owa_cal_url = "https://outlook.live.com/owa/?itemid=AAMkCalEvent123%3D&exvsurl=1"

      profile_with_outlook =
        profile_with_feishu
        |> Ecto.Changeset.change(
          sources:
            profile_with_feishu.sources ++
              [
                %{
                  "id" => "ca_outlook",
                  "connectionId" => "ca_outlook",
                  "kind" => "managed_oauth",
                  "appId" => "outlook",
                  "toolkit" => "outlook",
                  "enabled" => true
                }
              ]
        )
        |> Repo.update!()

      ot_owa_dismissed =
        Repo.insert!(%Comma.Data.OpenThread{
          profile_id: profile_with_outlook.id,
          source_id: "ca_outlook",
          toolkit: "outlook",
          thread_key: "tk_r8_owa_dism",
          kind: "assigned",
          status: "open",
          summary: "Outlook OWA email dismissed on desktop",
          counterpart: "Morgan",
          url: owa_url_dismissed,
          evidence_at: ev_at,
          changed_at: ev_at,
          first_seen_at: ev_at
        })

      ot_owa_other =
        Repo.insert!(%Comma.Data.OpenThread{
          profile_id: profile_with_outlook.id,
          source_id: "ca_outlook",
          toolkit: "outlook",
          thread_key: "tk_r8_owa_other",
          kind: "assigned",
          status: "open",
          summary: "Unrelated Outlook OWA email",
          counterpart: "Taylor",
          url: owa_url_other,
          evidence_at: ev_at,
          changed_at: ev_at,
          first_seen_at: ev_at
        })

      ot_owa_cal =
        Repo.insert!(%Comma.Data.OpenThread{
          profile_id: profile_with_outlook.id,
          source_id: "ca_outlook",
          toolkit: "outlook",
          thread_key: "tk_r8_owa_cal",
          kind: "assigned",
          status: "open",
          summary: "Outlook calendar follow-up (eventId only)",
          counterpart: "Casey",
          url: owa_cal_url,
          evidence_at: ev_at,
          changed_at: ev_at,
          first_seen_at: ev_at
        })

      owa_pool_row =
        Repo.insert!(%MemberSourceItem{
          profile_id: profile_with_outlook.id,
          source_id: "ca_outlook",
          toolkit: "outlook",
          item_key: :crypto.hash(:sha256, owa_url_dismissed) |> Base.encode16(case: :lower),
          title: "Outlook OWA email dismissed on desktop",
          url: owa_url_dismissed,
          excerpt: "Please review",
          fingerprint: "fp_r8_owa_dism",
          first_seen_at: ev_at,
          last_seen_at: ev_at,
          changed_at: ev_at,
          facts: %{},
          provider_ids: %{"messageId" => owa_msg_id, "threadId" => "AAQkThreadOwa1"},
          attention: %{}
        })

      Repo.insert!(%MemberSourceItem{
        profile_id: profile_with_outlook.id,
        source_id: "ca_outlook",
        toolkit: "outlook",
        item_key: :crypto.hash(:sha256, owa_url_other) |> Base.encode16(case: :lower),
        title: "Unrelated Outlook OWA email",
        url: owa_url_other,
        excerpt: "Different mail",
        fingerprint: "fp_r8_owa_other",
        first_seen_at: ev_at,
        last_seen_at: ev_at,
        changed_at: ev_at,
        facts: %{},
        provider_ids: %{"messageId" => "AAMkAGI2OTHER99=", "threadId" => "AAQkThreadOwa2"},
        attention: %{}
      })

      Repo.insert!(%MemberSourceItem{
        profile_id: profile_with_outlook.id,
        source_id: "ca_outlook",
        toolkit: "outlook",
        item_key: :crypto.hash(:sha256, owa_cal_url) |> Base.encode16(case: :lower),
        title: "Outlook calendar event",
        url: owa_cal_url,
        excerpt: "Calendar invite",
        fingerprint: "fp_r8_owa_cal",
        first_seen_at: ev_at,
        last_seen_at: ev_at,
        changed_at: ev_at,
        facts: %{},
        provider_ids: %{"eventId" => "AAMkCalEvent123="},
        attention: %{}
      })

      rk_owa = "rk1:" <> String.duplicate("7", 32)
      mk_owa = MailInteraction.tr_key(rk_owa)

      conv_outlook =
        conv_feishu
        |> MailInteraction.tr_apply(
          owner,
          %{
            "action" => "tr_observe",
            "key" => mk_owa,
            "root_key" => rk_owa,
            "anchor" => "outlook:#{owa_msg_id}",
            "title" => "Outlook OWA email dismissed on desktop",
            "source_url" => owa_url_dismissed,
            "provider_ids" => %{"messageId" => owa_msg_id, "threadId" => "AAQkThreadOwa1"},
            "evidence_rev" => "ev1:r8owa",
            "edges" => [],
            "reopen" => false
          },
          now_ms - 120_000,
          "tr_r8_1"
        )
        |> then(fn c ->
          epoch = MailInteraction.tr_entries(c)[mk_owa]["message_id"]

          MailInteraction.tr_apply(
            c,
            owner,
            %{"action" => "tr_dismiss", "key" => mk_owa, "intent_epoch" => epoch},
            now_ms - 60_000,
            "tr_r8_2"
          )
        end)

      # With pool row present: check full `review_open_threads` (not truncated top-3).
      sections_outlook =
        CommaWeb.ProactiveMorningBrief.gather_sections(
          profile_with_outlook,
          conv_outlook,
          now,
          now_ms,
          now,
          "UTC"
        )

      review_ids_with_pool = Enum.map(sections_outlook.review_open_threads, & &1["id"])
      refute ot_owa_dismissed.id in review_ids_with_pool
      assert ot_owa_other.id in review_ids_with_pool
      assert ot_owa_cal.id in review_ids_with_pool
      assert ot_feishu_a.id in review_ids_with_pool

      # After 5-day MemberSourceItem pool row is pruned: exact dismissed mail URL fallback
      # still excludes `ot_owa_dismissed` while keeping unrelated OWA mail, calendar, and Feishu A.
      Repo.delete!(owa_pool_row)

      sections_outlook_pruned =
        CommaWeb.ProactiveMorningBrief.gather_sections(
          profile_with_outlook,
          conv_outlook,
          now,
          now_ms,
          now,
          "UTC"
        )

      review_ids_pruned = Enum.map(sections_outlook_pruned.review_open_threads, & &1["id"])
      refute ot_owa_dismissed.id in review_ids_pruned
      assert ot_owa_other.id in review_ids_pruned
      assert ot_owa_cal.id in review_ids_pruned
      assert ot_feishu_a.id in review_ids_pruned
    end

    test "R6 P1-2: reread & owner_background stop on quiet hours with 0 edge reads/pregate",
         ctx do
      owner = ctx.user["id"]

      ctx.profile
      |> Ecto.Changeset.change(timezone: "Asia/Tokyo")
      |> Repo.update!()

      # 2026-12-10 12:59:59 UTC == 21:59:59 Asia/Tokyo -> 22:00:01 Asia/Tokyo
      t_before = DateTime.to_unix(~U[2026-12-10 12:59:59Z], :millisecond)
      t_after = DateTime.to_unix(~U[2026-12-10 13:00:01Z], :millisecond)

      # Part A: owner_background callback advances clock past 22:00 -> 0 pregate/Decide calls, seen? == false.
      bg_clock =
        start_supervised!(Supervisor.child_spec({Agent, fn -> t_before end}, id: make_ref()))

      bg_decides =
        start_supervised!(Supervisor.child_spec({Agent, fn -> 0 end}, id: make_ref()))

      bg_ports = %{
        clock: fn -> %{now_ms: Agent.get(bg_clock, & &1)} end,
        sources: %{
          grants: fn _ws, _owner, _profile ->
            %{
              "github" => %{
                source: %{"id" => "ca_github", "kind" => "managed_oauth", "appId" => "github"},
                identity: %{
                  "provider_user_id" => "fusion-owner",
                  "login" => "fusion-owner",
                  "id" => 101
                },
                subject: "101"
              }
            }
          end,
          read: fn _op, _grant, _anchor ->
            {:ok,
             %{
               "title" => "Billing PR #90",
               "url" => "https://github.com/acme/billing/pull/90",
               "state" => "open",
               "subject" => "101",
               "complete" => true,
               "owner_ids" => ["fusion-owner"],
               "assignees" => ["fusion-owner"],
               "messages" => [
                 %{
                   "id" => "m1",
                   "author_id" => "fusion-owner",
                   "text" => "Shipping PR #90.",
                   "ts" => "2026-12-10T10:00:00Z"
                 }
               ],
               "edges" => []
             }}
          end
        },
        owner_background: fn ->
          Agent.update(bg_clock, fn _ -> t_after end)
          %{"portrait" => ["Prefers concise PRDs"]}
        end,
        decide: fn _args, _ep, _dl ->
          Agent.update(bg_decides, &(&1 + 1))
          {:error, :unexpected}
        end,
        enqueue: fn _job -> flunk("must not enqueue") end
      }

      SystemsRuntime.put_env(:comma_web, :proactive_tr_ports, bg_ports)

      assert {:ok, %{ok: false, skipped_reason: :quiet_hours, root_key: bg_rk}} =
               ProactiveTr.trigger(
                 ctx.user,
                 ctx.session,
                 trigger_req(ctx.workspace.id, "github", "github:acme/billing/pull/90")
               )

      assert Agent.get(bg_decides, & &1) == 0

      assert [] ==
               Repo.all(
                 from(u in Comma.Data.ProactiveTrUsage,
                   where:
                     u.owner_user_id == ^owner and u.root_key == ^bg_rk and
                       u.kind in ["evaluate", "quiet"]
                 )
               )

      # Part B: Ready draft on PR #91 (linking @slack_url); claim triggers reread at 21:59:59,
      # clock advances to 22:00:01 when root read returns -> :quiet_hours (not :read_failed), 0 edge reads!
      pr91_key = "github:acme/billing/pull/91"
      pr91_url = "https://github.com/acme/billing/pull/91"

      _c0 =
        install_tr_ports(
          now_ms: t_before - 60_000,
          r_bp: 9_000,
          t_bp: 1_000,
          extra_read: %{"url" => pr91_url}
        )

      assert {:ok, %{ok: true, lane: "R", root_key: rk91}} =
               ProactiveTr.trigger(
                 ctx.user,
                 ctx.session,
                 trigger_req(ctx.workspace.id, "github", pr91_key)
               )

      {:ok, conv91} = Conversations.get_group_conversation_record(ctx.group, ctx.home)
      mk91 = MailInteraction.tr_key(rk91)
      tr91 = MailInteraction.tr_entries(conv91)[mk91]
      rev91 = get_in(tr91, ["tr", "rev"])
      epoch91 = tr91["message_id"]

      draft91 =
        Repo.insert!(%Comma.Data.EphemeralProactiveDraft{
          id: "dr_fusion_r6_reread_1",
          profile_id: ctx.profile.id,
          owner_user_id: owner,
          workspace_id: ctx.workspace.id,
          root_key: rk91,
          mail_key: mk91,
          intent_epoch: epoch91,
          draft_rev: 1,
          row_generation: 1,
          evidence_rev: rev91,
          title: "Billing PR #91 PRD",
          body_markdown: "# PRD\n- Ship PR #91",
          artifact_kind: "prd",
          contributing_sources: [
            %{"anchor_type" => "github", "anchor_key" => pr91_key, "url" => pr91_url}
          ],
          expires_at: DateTime.from_unix!((t_before + 3_600_000) * 1_000, :microsecond)
        })

      {:ok, _} =
        ConversationServer.mail_tr(ctx.group, ctx.home, owner, %{
          "action" => "tr_draft",
          "key" => mk91,
          "intent_epoch" => epoch91,
          "draft_id" => draft91.id,
          "draft_rev" => 1,
          "evidence_rev" => rev91
        })

      reread_clock =
        start_supervised!(Supervisor.child_spec({Agent, fn -> t_before end}, id: make_ref()))

      reread_edges =
        start_supervised!(Supervisor.child_spec({Agent, fn -> 0 end}, id: make_ref()))

      reread_ports = %{
        clock: fn -> %{now_ms: Agent.get(reread_clock, & &1)} end,
        sources: %{
          grants: fn _ws, _owner, _profile ->
            %{
              "github" => %{
                source: %{"id" => "ca_github", "kind" => "managed_oauth", "appId" => "github"},
                identity: %{
                  "provider_user_id" => "fusion-owner",
                  "login" => "fusion-owner",
                  "id" => 101
                },
                subject: "101"
              },
              "slack" => %{
                source: %{"id" => "ca_slack", "kind" => "managed_oauth", "appId" => "slack"},
                identity: %{
                  "team_id" => "T1",
                  "user_id" => "U_OWNER",
                  "provider_user_id" => "U_OWNER"
                },
                subject: "T1:U_OWNER"
              }
            }
          end,
          read: fn op, _grant, _anchor ->
            if op == :edge do
              Agent.update(reread_edges, &(&1 + 1))
            else
              Agent.update(reread_clock, fn _ -> t_after end)
            end

            {:ok,
             %{
               "title" => "Billing PR #91",
               "url" => pr91_url,
               "state" => "open",
               "subject" => "101",
               "complete" => true,
               "owner_ids" => ["fusion-owner"],
               "assignees" => ["fusion-owner"],
               "messages" => [
                 %{
                   "id" => "m1",
                   "author_id" => "U_OTHER",
                   "text" => "See linked Slack #{@slack_url}",
                   "ts" => "2026-12-10T10:00:00Z"
                 }
               ],
               "edges" => []
             }}
          end
        },
        decide: fn _args, _ep, _dl -> flunk("must not run decide during claim reread") end,
        enqueue: fn _job -> flunk("must not enqueue") end,
        owner_background: fn _scope -> %{} end
      }

      SystemsRuntime.put_env(:comma_web, :proactive_tr_ports, reread_ports)

      assert {:ok, %{ok: false, skipped_reason: :quiet_hours, claimed: false}} =
               ProactiveTr.trigger(
                 ctx.user,
                 ctx.session,
                 trigger_req(ctx.workspace.id, "github", pr91_key)
               )

      assert Agent.get(reread_edges, & &1) == 0
    end
  end

  describe "3. Read-only cloud background budgeting, fail-open, and prompt separation (P1-6, P2-3)" do
    test "P1-6: ~11 KB primary messages + 1.6 KB background never drops messages or flips complete in Pipeline.run_tr" do
      bg = %{
        "portrait" => [String.duplicate("p", 700)],
        "standing_memory" => [%{"kind" => "preference", "text" => String.duplicate("s", 700)}]
      }

      # 8 messages of ~1,300 bytes each (~10.8 KB total JSON): fits 12,000 B alone, would exceed with 1.6 KB bg.
      messages =
        for i <- 1..8 do
          %{
            "id" => "m#{i}",
            "author_id" => "u1",
            "text" => "msg #{i}: " <> String.duplicate("x", 1_280)
          }
        end

      read = %{
        "title" => "Billing PR #88",
        "owner_ids" => ["u1"],
        "complete" => true,
        "messages" => messages,
        "edges" => []
      }

      parent = self()

      ports = %{
        clock: %{monotonic_ms: 1_000},
        decide: fn args, entrypoint, _deadline ->
          send(parent, {:decide_state, entrypoint, args["state"]})

          case entrypoint do
            "proactive_tr_pregate" ->
              {:ok,
               %{
                 "answers" => %{
                   "gate" => %{
                     "choice" => "escalate",
                     "probabilities_bp" => %{"escalate" => 8_000, "quiet" => 2_000}
                   }
                 }
               }}

            "proactive_tr_evaluate" ->
              {:ok,
               %{
                 "answers" => %{
                   "r" => %{"probability_bp" => 8_500},
                   "t" => %{"probability_bp" => 3_000}
                 }
               }}
          end
        end
      }

      assert {:ok, %{r_bp: 8_500, t_bp: 3_000}} =
               Pipeline.run_tr(read, %{owner_background: bg}, ports)

      assert_received {:decide_state, "proactive_tr_pregate", state}
      assert length(state["messages"]) == 8
      assert state["complete"] == true
      assert byte_size(Jason.encode!(state)) <= 12_000
    end

    test "P1-6: ~47.5 KB primary PRD input + background never fails :input_too_large and stays <= 48 KB" do
      bg = %{
        "portrait" => [String.duplicate("\"", 400)],
        "standing_memory" => [%{"kind" => "preference", "text" => String.duplicate("\"", 400)}]
      }

      read = %{
        "title" => "Large spec",
        "owner_ids" => ["u1"],
        "messages" => [
          %{"id" => "m1", "author_id" => "u1", "text" => String.duplicate("a", 45_500)}
        ],
        "edges" => [],
        "owner_background" => bg
      }

      assert {:ok, prd_input} = ProactivePrd.input(read, "en")
      assert byte_size(Jason.encode!(prd_input)) <= 48_000
      assert length(prd_input["root"]) == 1

      # Citations to ownerBackground are rejected.
      bad_answer = %{
        "title" => "Large spec",
        "abstain" => false,
        "verbatim_facts" => [%{"text" => "Fact", "cites" => ["ownerBackground#1"]}],
        "agreed_scope" => [%{"text" => "Ship", "cites" => ["root#m1"]}],
        "deferred" => [],
        "open_questions" => []
      }

      assert {:error, :invalid_citation} = ProactivePrd.validate(bad_answer, read)
    end

    test "P1-6: tr_owner_background enforces encoded JSON <= 1,600 bytes (even with quotes) and fails open on error",
         ctx do
      # Attach quote-heavy background via attach_owner_background to verify encoded JSON bound.
      quote_bg = %{
        "portrait" => [String.duplicate("\"", 800)],
        "standing_memory" => [%{"kind" => "preference", "text" => String.duplicate("\"", 800)}]
      }

      attached =
        ProactiveOwnerContext.attach_owner_background(%{}, quote_bg, 1_600, "ownerBackground")

      assert byte_size(Jason.encode!(attached)) <= 1_600

      # Fail-open when router workspace / portrait lookup fails.
      bg =
        ProactiveOwnerContext.tr_owner_background(
          %{"router_agent_id" => "nonexistent_agent"},
          ctx.home_ctx,
          ctx.profile,
          DateTime.from_unix!(@t0, :millisecond)
        )

      assert is_map(bg)
      assert byte_size(Jason.encode!(bg)) <= 1_600
    end
  end

  describe "4. Shared HomeMail.idempotent_create_task/4" do
    test "recovers existing task without calling create_fn, creates when not_created, and maps errors" do
      called =
        start_supervised!(Supervisor.child_spec({Agent, fn -> 0 end}, id: make_ref()))

      assert {:ok, {:recovered, "cnv_existing_1"}} =
               HomeMail.idempotent_create_task(
                 "grp_1",
                 "req_1",
                 fn ->
                   Agent.update(called, &(&1 + 1))
                   {:ok, %{"conversation_id" => "cnv_new"}}
                 end,
                 lookup: fn "grp_1", "req_1" ->
                   {:ok, %{"conversation_id" => "cnv_existing_1"}}
                 end
               )

      assert Agent.get(called, & &1) == 0

      assert {:create, {:ok, %{"conversation_id" => "cnv_new_2"}}} =
               HomeMail.idempotent_create_task(
                 "grp_1",
                 "req_2",
                 fn ->
                   Agent.update(called, &(&1 + 1))
                   {:ok, %{"conversation_id" => "cnv_new_2"}}
                 end,
                 lookup: fn "grp_1", "req_2" -> {:ok, %{"disposition" => "not_created"}} end
               )

      assert Agent.get(called, & &1) == 1

      assert {:error, :reserved_task_unavailable} =
               HomeMail.idempotent_create_task(
                 "grp_1",
                 "req_3",
                 fn -> flunk("must not create") end,
                 lookup: fn _, _ -> {:ok, %{"disposition" => "reserved_task_unavailable"}} end
               )

      assert {:error, {:lookup, {:error, :timeout}}} =
               HomeMail.idempotent_create_task(
                 "grp_1",
                 "req_4",
                 fn -> flunk("must not create") end,
                 lookup: fn _, _ -> {:error, :timeout} end
               )
    end
  end
end
