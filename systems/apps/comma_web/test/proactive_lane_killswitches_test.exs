defmodule CommaWeb.ProactiveLaneKillswitchesTest do
  use SystemsClock.Case, async: false
  @moduletag :capture_log

  alias Comma.Data.{
    EphemeralProactiveDraft,
    RecommendationProfile,
    Workspace,
    WorkspaceMembership
  }

  alias Comma.Repo
  alias CommaWeb.{ProactiveDraftWorker, ProactiveTr}
  alias SalixIM.{Conversations, MailInteraction}
  alias SalixStore.Ids

  @root_key "slack:acme/C0KILL0001/1796900000.000100"
  @t0 1_796_910_000_000

  defmodule Fake do
    use Agent
    def start_link(state), do: Agent.start_link(fn -> state end, name: __MODULE__)
    def get(k), do: Agent.get(__MODULE__, &Map.get(&1, k))
    def put(k, v), do: Agent.update(__MODULE__, &Map.put(&1, k, v))
    def log(k, v), do: Agent.update(__MODULE__, &Map.update!(&1, :log, fn l -> [{k, v} | l] end))

    def calls(k),
      do:
        get(:log) |> Enum.filter(&(elem(&1, 0) == k)) |> Enum.map(&elem(&1, 1)) |> Enum.reverse()
  end

  defmodule FakeLLM do
    def complete_stream(messages, tools, _on_delta, opts) do
      Fake.log(:real_llm, %{messages: messages, tools: tools, opts: opts})
      {:final, Jason.encode!(%{"abstain" => true}), %{}}
    end
  end

  setup do
    owner = CommaWeb.TestRepoSandbox.start_owner!(:transaction)
    on_exit(fn -> CommaWeb.TestRepoSandbox.stop_owner(owner) end)

    saved =
      for {app, key} <- [
            {:salix_store, :s3_backend},
            {:comma_web, :proactive_tr_ports},
            {:comma_core, :proactivity_enabled},
            {:comma_core, :proactivity_user_ids},
            {:comma_core, :proactivity_lane_f_enabled},
            {:comma_core, :proactivity_lane_tr_enabled},
            {:comma_core, :proactive_image_enabled},
            {:comma_core, :proactive_demo_enabled},
            {:salix_agent, :llm}
          ],
          do: {app, key, SystemsRuntime.get_env(app, key)}

    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)

    if SystemsRuntime.Proc.whereis(SalixStore.S3.Fake),
      do: SalixStore.S3.Fake.reset(),
      else: start_supervised!(SalixStore.S3.Fake)

    SalixAgent.TestSupport.configure_control_fixtures!()

    on_exit(fn ->
      Enum.each(saved, fn {app, key, val} ->
        if is_nil(val),
          do: SystemsRuntime.delete_env(app, key),
          else: SystemsRuntime.put_env(app, key, val)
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

    SalixAgent.TestSupport.create_control_group!(group, %{
      "router_agent_id" => router["agent_id"],
      "billing_owner" => %{"billing_account_id" => "acct_kill_#{tenant}", "surface" => "comma"}
    })

    {:ok, user} =
      Comma.Accounts.create_user(%{
        "email" => "kill-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
      })

    {:ok, session} = Comma.Accounts.create_session(user["id"])

    SystemsRuntime.put_env(:comma_core, :proactivity_enabled, true)
    SystemsRuntime.delete_env(:comma_core, :proactivity_lane_f_enabled)
    SystemsRuntime.delete_env(:comma_core, :proactivity_lane_tr_enabled)
    SystemsRuntime.put_env(:comma_core, :proactive_image_enabled, true)
    SystemsRuntime.put_env(:comma_core, :proactive_demo_enabled, true)

    workspace =
      Repo.insert!(%Workspace{
        id: "wsp_kill_#{SystemsRuntime.Proc.unique_integer([:positive])}",
        owner_user_id: user["id"],
        salix_tenant_id: tenant,
        salix_group_id: group,
        group_generation: "test",
        salix_router_agent_id: router["agent_id"],
        salix_worker_agent_id: Ids.new_agent_id(group),
        billing_owner_id: "acct_kill_#{tenant}",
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
        timezone: "UTC"
      })
      |> Repo.insert!()
      |> Ecto.Changeset.change(
        sources: [
          %{
            "connectionId" => "ca_slack",
            "appId" => "slack",
            "kind" => "managed_oauth",
            "enabled" => true
          }
        ]
      )
      |> Repo.update!()

    start_supervised!(
      {Fake,
       %{
         now: @t0,
         log: [],
         decide: %{r: 8_500, t: 5_000, image: 5_000, demo: 5_000, reopen: 0},
         task_create_ok: true,
         tasks: %{}
       }}
    )

    SystemsRuntime.put_env(:comma_web, :proactive_tr_ports, ports())

    server =
      start_supervised!(
        {Bandit, plug: CommaWeb.Router, ip: {127, 0, 0, 1}, port: 0, startup_log: false}
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)

    %{
      user: user,
      session: session,
      workspace: workspace,
      profile: profile,
      tenant: tenant,
      group: group,
      router: router,
      base: "http://127.0.0.1:#{port}"
    }
  end

  test "Config.Reader wires lane kill switches; explicit false isolates Lane F and Lane T/R independently",
       ctx do
    tmp =
      Path.join(
        System.tmp_dir!(),
        "salix-lane-kill-#{SystemsRuntime.Proc.unique_integer([:positive])}.json"
      )

    on_exit(fn -> File.rm(tmp) end)

    prev = System.get_env("SALIX_CONFIG_PATH")
    System.put_env("SALIX_CONFIG_PATH", tmp)

    on_exit(fn ->
      if prev,
        do: System.put_env("SALIX_CONFIG_PATH", prev),
        else: System.delete_env("SALIX_CONFIG_PATH")
    end)

    runtime_path = Path.expand("../../../config/runtime.exs", __DIR__)

    # 1. Default (keys absent) -> nil, both lanes follow master proactivity_enabled.
    File.write!(tmp, Jason.encode!(%{"comma" => %{"proactivity_enabled" => true}}))
    cfg_default = Config.Reader.read!(runtime_path, env: :test) |> Keyword.fetch!(:comma_core)
    assert cfg_default[:proactivity_lane_f_enabled] == nil
    assert cfg_default[:proactivity_lane_tr_enabled] == nil
    assert Comma.Proactivity.Availability.lane_f_enabled_for?(ctx.user)
    assert Comma.Proactivity.Availability.lane_tr_enabled_for?(ctx.user)

    # 2. Explicit Lane F false -> Lane F returns 403; Lane T/R stays unaffected.
    File.write!(
      tmp,
      Jason.encode!(%{
        "comma" => %{
          "proactivity_enabled" => true,
          "proactivity_lane_f_enabled" => false
        }
      })
    )

    cfg_f = Config.Reader.read!(runtime_path, env: :test) |> Keyword.fetch!(:comma_core)
    assert cfg_f[:proactivity_lane_f_enabled] == false
    assert cfg_f[:proactivity_lane_tr_enabled] == nil

    SystemsRuntime.put_env(:comma_core, :proactivity_lane_f_enabled, false)
    SystemsRuntime.delete_env(:comma_core, :proactivity_lane_tr_enabled)

    refute Comma.Proactivity.Availability.lane_f_enabled_for?(ctx.user)
    assert Comma.Proactivity.Availability.lane_tr_enabled_for?(ctx.user)

    {403, %{"error" => "proactivity_unavailable"}} =
      post_json(ctx, "/v1/comma/proactive/file-decide", %{})

    {200, %{"ok" => true, "lane" => "R"}} =
      post_json(ctx, "/v1/comma/proactive/anchor-trigger", trigger_body(ctx, "tab_switch"))

    # 3. Explicit Lane T/R false -> Lane T/R, image, demo all false; Lane F stays unaffected.
    File.write!(
      tmp,
      Jason.encode!(%{
        "comma" => %{
          "proactivity_enabled" => true,
          "proactivity_lane_tr_enabled" => false
        }
      })
    )

    cfg_tr = Config.Reader.read!(runtime_path, env: :test) |> Keyword.fetch!(:comma_core)
    assert cfg_tr[:proactivity_lane_f_enabled] == nil
    assert cfg_tr[:proactivity_lane_tr_enabled] == false

    SystemsRuntime.delete_env(:comma_core, :proactivity_lane_f_enabled)
    SystemsRuntime.put_env(:comma_core, :proactivity_lane_tr_enabled, false)

    assert Comma.Proactivity.Availability.lane_f_enabled_for?(ctx.user)
    refute Comma.Proactivity.Availability.lane_tr_enabled_for?(ctx.user)
    refute Comma.Proactivity.Availability.image_enabled_for?(ctx.user)
    refute Comma.Proactivity.Availability.demo_enabled_for?(ctx.user)

    # Lane F gets past the kill switch (400 invalid on empty body, not 403 proactivity_unavailable).
    {400, %{"error" => "invalid"}} =
      post_json(ctx, "/v1/comma/proactive/file-decide", %{})

    # Lane T/R trigger/claim/list/preview all return 403 proactivity_unavailable.
    {403, %{"error" => "proactivity_unavailable"}} =
      post_json(ctx, "/v1/comma/proactive/anchor-trigger", trigger_body(ctx, "tab_switch"))

    {403, %{"error" => "proactivity_unavailable"}} =
      post_json(ctx, "/v1/comma/proactive/proposals/claim", claim_body(ctx))

    {403, %{"error" => "proactivity_unavailable"}} =
      get_json(ctx, "/v1/comma/proactive/drafts?workspace_id=#{ctx.workspace.id}")

    {403, %{"error" => "proactivity_unavailable"}} =
      get_json(ctx, "/v1/comma/proactive/drafts/pdr_any/preview?workspace_id=#{ctx.workspace.id}")

    # Queued PRD / Image / Demo workers do 0 model calls when Lane T/R is killed.
    [job] = Fake.calls(:enqueue)

    for kind <- ~w(prd image demo) do
      args = Map.put(job.changes.args, "artifact_kind", kind)
      assert :ok = ProactiveDraftWorker.perform(%Oban.Job{args: args, attempt: 1})
    end

    assert Fake.calls(:llm) == []
    assert Fake.calls(:image_brief) == []
    assert Fake.calls(:image_gen) == []
    assert Fake.calls(:demo) == []
    assert Repo.all(EphemeralProactiveDraft) == []
  end

  test "Lane T/R kill switch preserves idempotent Task recovery on existing receipt, and already_accepted returns task coordinates only when task_id exists",
       ctx do
    # 1. Trigger + draft a PRD while Lane T/R is enabled.
    {200, %{"ok" => true, "lane" => "R"}} =
      post_json(ctx, "/v1/comma/proactive/anchor-trigger", trigger_body(ctx, "tab_switch"))

    [job] = Fake.calls(:enqueue)
    assert :ok = ProactiveDraftWorker.perform(%Oban.Job{args: job.changes.args, attempt: 1})
    [draft] = Repo.all(EphemeralProactiveDraft)

    {200, %{"ok" => true, "proposal" => prop}} =
      post_json(ctx, "/v1/comma/proactive/anchor-trigger", trigger_body(ctx, "idle_pause"))

    encoded_key = URI.encode_www_form(prop["key"])

    apply_body = %{
      "workspace_id" => ctx.workspace.id,
      "mode" => "task",
      "lane" => "R",
      "intent_epoch" => prop["intent_epoch"],
      "draft_id" => draft.id,
      "draft_rev" => 1
    }

    # 2. Simulate Task create failure so receipt exists without task_id yet.
    Fake.put(:task_create_ok, false)

    {503, _} = post_json(ctx, "/v1/comma/proactive/proposals/#{encoded_key}/apply", apply_body)

    # Mismatched apply (different draft_rev) hits already_accepted with NO task_id -> exact 1-key body.
    mismatched_body = Map.put(apply_body, "draft_rev", 2)

    {409, body_no_task} =
      post_json(ctx, "/v1/comma/proactive/proposals/#{encoded_key}/apply", mismatched_body)

    assert body_no_task == %{"error" => "already_accepted"}

    # 3. Record pre-created Task for receipt's request_id and kill Lane T/R.
    {:ok, conv} = Conversations.get_group_conversation_record(ctx.group, home_id(ctx))
    entry = MailInteraction.tr_entries(conv)[prop["key"]]
    req_id = entry["acceptance_receipt"]["delegate_request_id"]
    task_id = "cnv_task_recovered_killswitch"
    Fake.put(:tasks, %{req_id => task_id})

    SystemsRuntime.put_env(:comma_core, :proactivity_lane_tr_enabled, false)

    # Forward recovery via existing receipt STILL succeeds with Lane T/R killed!
    {200, %{"ok" => true, "task_id" => ^task_id, "recovered" => true}} =
      post_json(ctx, "/v1/comma/proactive/proposals/#{encoded_key}/apply", apply_body)

    # 4. Now entry has task_id linked: mismatched apply hits already_accepted WITH task coordinates!
    {409, body_with_task} =
      post_json(ctx, "/v1/comma/proactive/proposals/#{encoded_key}/apply", mismatched_body)

    assert body_with_task == %{
             "error" => "already_accepted",
             "task_id" => task_id,
             "group_id" => ctx.group,
             "conversation_id" => task_id
           }
  end

  test "B1: Lane T/R kill switch blocks first-time Task creation and attachment writes on existing receipt when no Task exists yet",
       ctx do
    {200, %{"ok" => true, "lane" => "R"}} =
      post_json(ctx, "/v1/comma/proactive/anchor-trigger", trigger_body(ctx, "tab_switch"))

    [job] = Fake.calls(:enqueue)
    assert :ok = ProactiveDraftWorker.perform(%Oban.Job{args: job.changes.args, attempt: 1})
    [draft] = Repo.all(EphemeralProactiveDraft)

    {200, %{"ok" => true, "proposal" => prop}} =
      post_json(ctx, "/v1/comma/proactive/anchor-trigger", trigger_body(ctx, "idle_pause"))

    encoded_key = URI.encode_www_form(prop["key"])

    apply_body = %{
      "workspace_id" => ctx.workspace.id,
      "mode" => "task",
      "lane" => "R",
      "intent_epoch" => prop["intent_epoch"],
      "draft_id" => draft.id,
      "draft_rev" => 1
    }

    # First apply writes receipt, fails on tasks.create (so lookup returns not_created).
    Fake.put(:task_create_ok, false)
    {503, _} = post_json(ctx, "/v1/comma/proactive/proposals/#{encoded_key}/apply", apply_body)

    attach_before = length(Fake.calls(:attach))
    create_before = length(Fake.calls(:task_create))

    # Now kill Lane T/R and re-enable fake task creation: retrying same receipt must NOT attach or create!
    Fake.put(:task_create_ok, true)
    SystemsRuntime.put_env(:comma_core, :proactivity_lane_tr_enabled, false)

    {403, %{"error" => "proactivity_unavailable"}} =
      post_json(ctx, "/v1/comma/proactive/proposals/#{encoded_key}/apply", apply_body)

    assert length(Fake.calls(:attach)) == attach_before
    assert length(Fake.calls(:task_create)) == create_before
  end

  test "B2: closing Lane T/R during source read or inside RecommendationRenderer.proactive_prd makes 0 LLM calls, spends 0 draft budget, and does not write tr_draft_failed",
       ctx do
    # 1. Worker enters with Lane T/R ON; source read flips Lane T/R OFF -> 0 LLM calls, 0 budget, no tr_draft_failed.
    {200, %{"ok" => true, "lane" => "R"}} =
      post_json(ctx, "/v1/comma/proactive/anchor-trigger", trigger_body(ctx, "tab_switch"))

    [job] = Fake.calls(:enqueue)
    Fake.put(:kill_tr_on_read, true)

    assert {:error, :proactivity_unavailable} = ProactiveTr.draft(job.changes.args)
    assert Fake.calls(:llm) == []
    assert Repo.all(EphemeralProactiveDraft) == []

    # Verify tr_draft_failed was NOT recorded on Home entry.
    {:ok, conv} = Conversations.get_group_conversation_record(ctx.group, home_id(ctx))
    [entry] = Map.values(MailInteraction.tr_entries(conv))
    refute entry["tr"]["r_failed"]

    # Verify draft budget was NOT consumed (all 5 slots still available for this owner).
    now = DateTime.from_unix!(@t0 * 1000, :microsecond)

    for n <- 1..5 do
      assert :ok =
               Comma.ProactiveTrUsage.admit(
                 ctx.user["id"],
                 ctx.workspace.id,
                 :draft,
                 "rk1:b2_#{n}",
                 now
               )
    end

    # 2. Direct RecommendationRenderer.proactive_prd/6 with owner_id when Lane T/R is OFF -> 0 real LLM calls.
    SalixAgent.TestSupport.configure_platform_models!()
    SystemsRuntime.put_env(:salix_agent, :llm, FakeLLM)

    assert {:error, :proactivity_unavailable} =
             CommaWeb.RecommendationRenderer.proactive_prd(
               %{
                 "salix_tenant_id" => ctx.tenant,
                 "default_group_id" => ctx.group,
                 "router_agent_id" => ctx.router["agent_id"]
               },
               %{"kind" => "platform", "tier" => "router"},
               %{"title" => "PRD", "messages" => []},
               1_024,
               10_000,
               ctx.user["id"]
             )

    assert Fake.calls(:real_llm) == []
  end

  test "S3: concurrent apply race hitting :tr_already_accepted returns task coordinates if linked, or single-field 409 if only receipt exists",
       ctx do
    # 1. Winner A already linked a Task while B's live access probe was in flight.
    {200, %{"ok" => true, "lane" => "R"}} =
      post_json(ctx, "/v1/comma/proactive/anchor-trigger", trigger_body(ctx, "tab_switch"))

    [job] = Fake.calls(:enqueue)
    assert :ok = ProactiveDraftWorker.perform(%Oban.Job{args: job.changes.args, attempt: 1})
    [draft] = Repo.all(EphemeralProactiveDraft)

    {200, %{"ok" => true, "proposal" => prop}} =
      post_json(ctx, "/v1/comma/proactive/anchor-trigger", trigger_body(ctx, "idle_pause"))

    encoded_key = URI.encode_www_form(prop["key"])

    # Trigger A's tr_accept + tr_link_task during B's live access probe (inside sources.read)
    # so B passes apply_task's initial receipt check, then hits {:error, :tr_already_accepted} on mail_tr!
    home = home_id(ctx)
    winner_task_id = "cnv_task_race_winner"

    Fake.put(:on_read_once, fn ->
      {:ok, accepted} =
        SalixIM.ConversationServer.mail_tr(ctx.group, home, ctx.user["id"], %{
          "action" => "tr_accept",
          "key" => prop["key"],
          "lane" => "R",
          "intent_epoch" => prop["intent_epoch"],
          "draft_id" => draft.id,
          "draft_rev" => 1,
          "artifact_kind" => "prd",
          "target" => "station-winner"
        })

      {:ok, _} =
        SalixIM.ConversationServer.mail_tr(ctx.group, home, ctx.user["id"], %{
          "action" => "tr_link_task",
          "key" => prop["key"],
          "task_id" => winner_task_id,
          "intent_epoch" => prop["intent_epoch"],
          "delegate_request_id" => accepted["acceptance_receipt"]["delegate_request_id"]
        })
    end)

    apply_body = %{
      "workspace_id" => ctx.workspace.id,
      "mode" => "task",
      "lane" => "R",
      "intent_epoch" => prop["intent_epoch"],
      "draft_id" => draft.id,
      "draft_rev" => 1,
      "target" => %{"kind" => "sandbox"}
    }

    {409, race_with_task} =
      post_json(ctx, "/v1/comma/proactive/proposals/#{encoded_key}/apply", apply_body)

    assert race_with_task == %{
             "error" => "already_accepted",
             "task_id" => winner_task_id,
             "group_id" => ctx.group,
             "conversation_id" => winner_task_id
           }

    # 2. Race on a second root where Winner A only wrote receipt (no task_id yet) -> single-field 409.
    key2 = "slack:acme/C0KILL0001/1796900002.000100"
    Fake.put(:now, @t0 + 400_000)

    {200, %{"ok" => true, "lane" => "R"}} =
      post_json(ctx, "/v1/comma/proactive/anchor-trigger", trigger_body(ctx, "tab_switch", key2))

    job2 = List.last(Fake.calls(:enqueue))
    assert :ok = ProactiveDraftWorker.perform(%Oban.Job{args: job2.changes.args, attempt: 1})
    draft2 = Repo.all(EphemeralProactiveDraft) |> Enum.find(&(&1.id != draft.id))

    Fake.put(:on_read_once, fn ->
      {:ok, _} =
        SalixIM.ConversationServer.mail_tr(ctx.group, home, ctx.user["id"], %{
          "action" => "tr_accept",
          "key" => draft2.mail_key,
          "lane" => "R",
          "intent_epoch" => draft2.intent_epoch,
          "draft_id" => draft2.id,
          "draft_rev" => 1,
          "artifact_kind" => "prd",
          "target" => "station-winner"
        })
    end)

    encoded_key2 = URI.encode_www_form(draft2.mail_key)

    {409, race_no_task} =
      post_json(
        ctx,
        "/v1/comma/proactive/proposals/#{encoded_key2}/apply",
        %{
          "workspace_id" => ctx.workspace.id,
          "mode" => "task",
          "lane" => "R",
          "intent_epoch" => draft2.intent_epoch,
          "draft_id" => draft2.id,
          "draft_rev" => 1,
          "target" => %{"kind" => "sandbox"}
        }
      )

    assert race_no_task == %{"error" => "already_accepted"}
  end

  test "R2 #1: T proposal with receipt + not_created blocks tasks.create when Lane T/R closes during source recheck",
       ctx do
    Fake.put(:decide, %{r: 5_000, t: 8_500, image: 5_000, demo: 5_000, reopen: 0})

    {200, %{"ok" => true, "lane" => "T", "proposal" => prop}} =
      post_json(ctx, "/v1/comma/proactive/anchor-trigger", trigger_body(ctx, "idle_pause"))

    encoded_key = URI.encode_www_form(prop["key"])

    apply_body = %{
      "workspace_id" => ctx.workspace.id,
      "mode" => "task",
      "lane" => "T",
      "intent_epoch" => prop["intent_epoch"]
    }

    # First apply writes T receipt, fails on tasks.create.
    Fake.put(:task_create_ok, false)
    {503, _} = post_json(ctx, "/v1/comma/proactive/proposals/#{encoded_key}/apply", apply_body)

    # Retry with same receipt; flip Lane T/R OFF during recheck's source read -> 403, 0 tasks.create.
    Fake.put(:task_create_ok, true)
    create_before = length(Fake.calls(:task_create))
    Fake.put(:kill_tr_on_read, true)

    {403, %{"error" => "proactivity_unavailable"}} =
      post_json(ctx, "/v1/comma/proactive/proposals/#{encoded_key}/apply", apply_body)

    assert length(Fake.calls(:task_create)) == create_before
  end

  test "R2 #1: R proposal with receipt + not_created blocks attach/create on recheck kill and blocks create on attach-callback kill",
       ctx do
    {200, %{"ok" => true, "lane" => "R"}} =
      post_json(ctx, "/v1/comma/proactive/anchor-trigger", trigger_body(ctx, "tab_switch"))

    [job] = Fake.calls(:enqueue)
    assert :ok = ProactiveDraftWorker.perform(%Oban.Job{args: job.changes.args, attempt: 1})
    [draft] = Repo.all(EphemeralProactiveDraft)

    {200, %{"ok" => true, "proposal" => prop}} =
      post_json(ctx, "/v1/comma/proactive/anchor-trigger", trigger_body(ctx, "idle_pause"))

    encoded_key = URI.encode_www_form(prop["key"])

    apply_body = %{
      "workspace_id" => ctx.workspace.id,
      "mode" => "task",
      "lane" => "R",
      "intent_epoch" => prop["intent_epoch"],
      "draft_id" => draft.id,
      "draft_rev" => 1
    }

    # First apply writes R receipt, fails on tasks.create.
    Fake.put(:task_create_ok, false)
    {503, _} = post_json(ctx, "/v1/comma/proactive/proposals/#{encoded_key}/apply", apply_body)
    Fake.put(:task_create_ok, true)

    # (a) Kill Lane T/R during recheck -> 0 attach, 0 tasks.create, 403 proactivity_unavailable.
    attach_before = length(Fake.calls(:attach))
    create_before = length(Fake.calls(:task_create))
    Fake.put(:kill_tr_on_read, true)

    {403, %{"error" => "proactivity_unavailable"}} =
      post_json(ctx, "/v1/comma/proactive/proposals/#{encoded_key}/apply", apply_body)

    assert length(Fake.calls(:attach)) == attach_before
    assert length(Fake.calls(:task_create)) == create_before

    # (b) Re-enable Lane T/R, kill during tasks.attach callback -> 0 tasks.create, 403 proactivity_unavailable.
    SystemsRuntime.delete_env(:comma_core, :proactivity_lane_tr_enabled)
    create_before2 = length(Fake.calls(:task_create))

    Fake.put(:on_attach_once, fn ->
      SystemsRuntime.put_env(:comma_core, :proactivity_lane_tr_enabled, false)
    end)

    {403, %{"error" => "proactivity_unavailable"}} =
      post_json(ctx, "/v1/comma/proactive/proposals/#{encoded_key}/apply", apply_body)

    assert length(Fake.calls(:task_create)) == create_before2
  end

  test "R2 #2: proactive_image_brief/6, proactive_demo/6, and ProactiveImage.dispatch_image_gen/3 return :proactivity_unavailable with 0 calls when Lane T/R is off",
       ctx do
    SalixAgent.TestSupport.configure_platform_models!()
    SystemsRuntime.put_env(:salix_agent, :llm, FakeLLM)
    SystemsRuntime.put_env(:comma_core, :proactivity_lane_tr_enabled, false)

    ws_map = %{
      "salix_tenant_id" => ctx.tenant,
      "default_group_id" => ctx.group,
      "router_agent_id" => ctx.router["agent_id"]
    }

    model = %{"kind" => "platform", "tier" => "router"}

    assert {:error, :proactivity_unavailable} =
             CommaWeb.RecommendationRenderer.proactive_image_brief(
               ws_map,
               model,
               %{"title" => "Img", "messages" => []},
               1_024,
               10_000,
               ctx.user["id"]
             )

    assert {:error, :proactivity_unavailable} =
             CommaWeb.RecommendationRenderer.proactive_demo(
               ws_map,
               model,
               %{"title" => "Demo", "messages" => []},
               1_024,
               10_000,
               ctx.user["id"]
             )

    assert Fake.calls(:real_llm) == []

    # dispatch_image_gen/3 returns :proactivity_unavailable with 0 HTTP calls.
    img_hits = start_supervised!({Agent, fn -> 0 end}, id: :r2_img_hits)

    defmodule R2ImgPlug do
      def init(h), do: h

      def call(conn, h) do
        Agent.update(h, &(&1 + 1))
        Plug.Conn.send_resp(conn, 200, "{}")
      end
    end

    srv =
      start_supervised!(
        {Bandit, plug: {R2ImgPlug, img_hits}, port: 0, ip: :loopback, startup_log: false},
        id: :r2_img_srv
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(srv)

    scope = %{owner_id: ctx.user["id"], workspace_id: ctx.workspace.id, workspace: ws_map}

    cfg = %{
      "provider" => "openai",
      "model" => "gpt-image-1",
      "credential_scope" => "platform",
      "provider_config" => %{"base_url" => "http://127.0.0.1:#{port}", "api_key" => "sk-x"}
    }

    assert {:error, :proactivity_unavailable} =
             CommaWeb.ProactiveImage.dispatch_image_gen("box", cfg, scope)

    assert Agent.get(img_hits, & &1) == 0
  end

  test "R2 #3: Demo worker and Image worker closed during source read exit with :proactivity_unavailable, 0 model calls, and 0 tr_draft_failed",
       ctx do
    # 1. Demo worker: enabled at entry, Lane T/R killed during source read.
    key_demo = "slack:acme/C0KILL0001/1796900021.000100"
    Fake.put(:decide, %{r: 6_000, t: 5_000, image: 5_000, demo: 9_200, reopen: 0})

    {200, %{"ok" => true, "lane" => "R"}} =
      post_json(
        ctx,
        "/v1/comma/proactive/anchor-trigger",
        trigger_body(ctx, "tab_switch", key_demo)
      )

    job_demo = List.last(Fake.calls(:enqueue))
    assert job_demo.changes.args["artifact_kind"] == "demo"

    Fake.put(:kill_tr_on_read, true)
    assert {:error, :proactivity_unavailable} = ProactiveTr.draft(job_demo.changes.args)
    assert Fake.calls(:demo) == []

    {:ok, conv1} = Conversations.get_group_conversation_record(ctx.group, home_id(ctx))

    assert Enum.all?(
             Map.values(MailInteraction.tr_entries(conv1)),
             &(not (&1["tr"]["r_failed"] || false))
           )

    # 2. Image worker: re-enable Lane T/R, trigger image job, kill during source read.
    SystemsRuntime.delete_env(:comma_core, :proactivity_lane_tr_enabled)
    key_img = "slack:acme/C0KILL0001/1796900022.000100"
    Fake.put(:now, @t0 + 400_000)
    Fake.put(:decide, %{r: 6_000, t: 5_000, image: 9_200, demo: 5_000, reopen: 0})

    {200, %{"ok" => true, "lane" => "R"}} =
      post_json(
        ctx,
        "/v1/comma/proactive/anchor-trigger",
        trigger_body(ctx, "tab_switch", key_img)
      )

    job_img = List.last(Fake.calls(:enqueue))
    assert job_img.changes.args["artifact_kind"] == "image"

    Fake.put(:kill_tr_on_read, true)
    assert {:error, :proactivity_unavailable} = ProactiveTr.draft(job_img.changes.args)
    assert Fake.calls(:image_brief) == []
    assert Fake.calls(:image_gen) == []

    {:ok, conv2} = Conversations.get_group_conversation_record(ctx.group, home_id(ctx))

    assert Enum.all?(
             Map.values(MailInteraction.tr_entries(conv2)),
             &(not (&1["tr"]["r_failed"] || false))
           )
  end

  test "R3 #1: trigger where Lane T/R closes during pregate or evaluate spends 0 eval budget, 0 enqueue, and 0 T proposal",
       ctx do
    # (a) Close Lane T/R during pregate -> admit callback returns :proactivity_unavailable, 0 eval budget spent, 0 enqueue.
    k1 = "slack:acme/C0KILL0001/1796900031.000100"
    Fake.put(:decide, %{r: 9_000, t: 9_000, image: 5_000, demo: 5_000, reopen: 0})

    Fake.put(:on_pregate_once, fn ->
      SystemsRuntime.put_env(:comma_core, :proactivity_lane_tr_enabled, false)
    end)

    {200, %{"ok" => false, "skipped_reason" => "proactivity_unavailable", "proposal" => nil}} =
      post_json(ctx, "/v1/comma/proactive/anchor-trigger", trigger_body(ctx, "idle_pause", k1))

    assert Fake.calls(:enqueue) == []

    # Verify evaluation budget was NOT spent (all 30 daily evaluation slots still available).
    now = DateTime.from_unix!(@t0 * 1000, :microsecond)

    for n <- 1..30 do
      assert :ok =
               Comma.ProactiveTrUsage.admit_evaluation(
                 ctx.user["id"],
                 ctx.workspace.id,
                 "rk1:r3_eval_#{n}",
                 "ev1:#{n}",
                 now
               )
    end

    # (b) Re-enable Lane T/R on a new day, close Lane T/R during evaluate -> arbitrate blocked: 0 enqueue, 0 T proposal.
    SystemsRuntime.delete_env(:comma_core, :proactivity_lane_tr_enabled)
    Fake.put(:now, @t0 + 90_000_000)
    k2 = "slack:acme/C0KILL0001/1796900032.000100"

    Fake.put(:on_evaluate_once, fn ->
      SystemsRuntime.put_env(:comma_core, :proactivity_lane_tr_enabled, false)
    end)

    {200, %{"ok" => false, "skipped_reason" => "proactivity_unavailable", "proposal" => nil}} =
      post_json(ctx, "/v1/comma/proactive/anchor-trigger", trigger_body(ctx, "idle_pause", k2))

    assert Fake.calls(:enqueue) == []
  end

  test "R3 #2: ProactiveImage.dispatch_image_gen/3 returns :proactivity_unavailable with 0 HTTP calls when Lane T/R closes during GroupContext.get/2",
       ctx do
    img_hits = start_supervised!({Agent, fn -> 0 end}, id: :r3_img_hits)

    defmodule R3ImgPlug do
      def init(h), do: h

      def call(conn, h) do
        Agent.update(h, &(&1 + 1))
        Plug.Conn.send_resp(conn, 200, "{}")
      end
    end

    defmodule KillOnGroupContext do
      @behaviour SalixAgent.GroupContext
      def list(_tid), do: []

      def get(_gid, _tid) do
        SystemsRuntime.put_env(:comma_core, :proactivity_lane_tr_enabled, false)
        {:ok, %{"billing_owner" => %{"billing_account_id" => "ba_r3_real", "surface" => "comma"}}}
      end
    end

    old_gc = SystemsRuntime.get_env(:salix_agent, :group_context_mod)
    SystemsRuntime.put_env(:salix_agent, :group_context_mod, KillOnGroupContext)

    on_exit(fn ->
      if old_gc,
        do: SystemsRuntime.put_env(:salix_agent, :group_context_mod, old_gc),
        else: SystemsRuntime.delete_env(:salix_agent, :group_context_mod)
    end)

    srv =
      start_supervised!(
        {Bandit, plug: {R3ImgPlug, img_hits}, port: 0, ip: :loopback, startup_log: false},
        id: :r3_img_srv
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(srv)

    scope = %{
      owner_id: ctx.user["id"],
      workspace_id: ctx.workspace.id,
      workspace: %{
        "salix_tenant_id" => ctx.tenant,
        "default_group_id" => ctx.group,
        "router_agent_id" => ctx.router["agent_id"]
      }
    }

    cfg = %{
      "provider" => "openai",
      "model" => "gpt-image-1",
      "credential_scope" => "platform",
      "provider_config" => %{"base_url" => "http://127.0.0.1:#{port}", "api_key" => "sk-x"}
    }

    assert {:error, :proactivity_unavailable} =
             CommaWeb.ProactiveImage.dispatch_image_gen("box", cfg, scope)

    assert Agent.get(img_hits, & &1) == 0
  end

  test "R3 #3: write_draft rolls back when Lane T/R closes before locked commit_handle (0 tr_draft, 0 PG rows, 0 tr_draft_failed)",
       ctx do
    k = "slack:acme/C0KILL0001/1796900033.000100"
    Fake.put(:decide, %{r: 8_500, t: 5_000, image: 5_000, demo: 5_000, reopen: 0})

    {200, %{"ok" => true, "lane" => "R"}} =
      post_json(ctx, "/v1/comma/proactive/anchor-trigger", trigger_body(ctx, "tab_switch", k))

    job = List.last(Fake.calls(:enqueue))

    # Arm one-shot clock kill right after generate_draft returns (so draft_root's pre-write check passes,
    # and write_draft's now(ports) flips Lane T/R OFF before commit_handle runs inside the FOR UPDATE transaction).
    Fake.put(:on_llm_once, fn ->
      Fake.put(:on_clock_once, fn ->
        SystemsRuntime.put_env(:comma_core, :proactivity_lane_tr_enabled, false)
      end)
    end)

    assert {:error, :proactivity_unavailable} = ProactiveTr.draft(job.changes.args)
    assert Repo.all(EphemeralProactiveDraft) == []

    {:ok, conv} = Conversations.get_group_conversation_record(ctx.group, home_id(ctx))
    [entry] = Map.values(MailInteraction.tr_entries(conv))
    assert is_nil(entry["tr"]["draft"])
    refute entry["tr"]["r_failed"]
  end

  test "R4: ready R draft idle_pause checks Lane T/R before claim_row and before tr_claim (0 lease, 0 tr_claim), and claims normally when enabled",
       ctx do
    k = "slack:acme/C0KILL0001/1796900041.000100"
    Fake.put(:decide, %{r: 8_500, t: 5_000, image: 5_000, demo: 5_000, reopen: 0})

    {200, %{"ok" => true, "lane" => "R"}} =
      post_json(ctx, "/v1/comma/proactive/anchor-trigger", trigger_body(ctx, "tab_switch", k))

    job = List.last(Fake.calls(:enqueue))
    assert :ok = ProactiveDraftWorker.perform(%Oban.Job{args: job.changes.args, attempt: 1})
    [draft] = Repo.all(EphemeralProactiveDraft)

    # (a) Lane T/R closes right after ready_draft read, before deliver_claim -> 0 lease, 0 tr_claim.
    Fake.put(:on_clock_once, fn ->
      SystemsRuntime.put_env(:comma_core, :proactivity_lane_tr_enabled, false)
    end)

    {200,
     %{
       "ok" => false,
       "claimed" => false,
       "skipped_reason" => "proactivity_unavailable",
       "proposal" => nil
     }} =
      post_json(ctx, "/v1/comma/proactive/anchor-trigger", trigger_body(ctx, "idle_pause", k))

    assert is_nil(Repo.get!(EphemeralProactiveDraft, draft.id).claimed_device_id)
    {:ok, conv1} = Conversations.get_group_conversation_record(ctx.group, home_id(ctx))
    [entry1] = Map.values(MailInteraction.tr_entries(conv1))
    assert is_nil(entry1["tr"]["delivered"])

    # (b) Re-enable Lane T/R, close during reread inside deliver_claim -> 0 tr_claim.
    SystemsRuntime.delete_env(:comma_core, :proactivity_lane_tr_enabled)
    Fake.put(:kill_tr_on_read, true)

    {200,
     %{
       "ok" => false,
       "claimed" => false,
       "skipped_reason" => "proactivity_unavailable",
       "proposal" => nil
     }} =
      post_json(ctx, "/v1/comma/proactive/anchor-trigger", trigger_body(ctx, "idle_pause", k))

    {:ok, conv2} = Conversations.get_group_conversation_record(ctx.group, home_id(ctx))
    [entry2] = Map.values(MailInteraction.tr_entries(conv2))
    assert is_nil(entry2["tr"]["delivered"])

    # (c) Keep Lane T/R enabled -> claims normally!
    SystemsRuntime.delete_env(:comma_core, :proactivity_lane_tr_enabled)

    {200, %{"ok" => true, "claimed" => true, "proposal" => %{"draft_id" => draft_id}}} =
      post_json(ctx, "/v1/comma/proactive/anchor-trigger", trigger_body(ctx, "idle_pause", k))

    assert draft_id == draft.id
  end

  defp trigger_body(ctx, breakpoint, anchor_key \\ @root_key) do
    %{
      "workspace_id" => ctx.workspace.id,
      "anchor_type" => "slack",
      "anchor_key" => anchor_key,
      "breakpoint_kind" => breakpoint,
      "device_id" => "mac-kill-1",
      "auth_epoch" => 1,
      "client_ts" => Fake.get(:now)
    }
  end

  defp claim_body(ctx) do
    %{
      "workspace_id" => ctx.workspace.id,
      "anchor_type" => "slack",
      "anchor_key" => @root_key,
      "device_id" => "mac-kill-1",
      "auth_epoch" => 1,
      "client_ts" => Fake.get(:now)
    }
  end

  defp home_id(ctx) do
    {:ok, %{home: home}} = ProactiveTr.load(ctx.user, ctx.session, ctx.workspace.id)
    home
  end

  defp ports do
    %{
      clock: fn ->
        if fun = Fake.get(:on_clock_once) do
          Fake.put(:on_clock_once, nil)
          fun.()
        end

        %{now_ms: Fake.get(:now)}
      end,
      sources: %{
        grants: fn _, _, _ ->
          %{
            "slack" => %{
              source: %{
                "connectionId" => "ca_slack",
                "appId" => "slack",
                "kind" => "managed_oauth",
                "enabled" => true
              },
              identity: %{"provider_user_id" => "UOWNER01", "provider_workspace_id" => "TACME001"},
              subject: "slack:TACME001:UOWNER01"
            }
          }
        end,
        read: fn _op, %{"key" => "slack:acme/C0KILL0001/" <> _}, _scope ->
          if Fake.get(:kill_tr_on_read) do
            Fake.put(:kill_tr_on_read, false)
            SystemsRuntime.put_env(:comma_core, :proactivity_lane_tr_enabled, false)
          end

          if fun = Fake.get(:on_read_once) do
            Fake.put(:on_read_once, nil)
            fun.()
          end

          {:ok,
           %{
             "title" => "Kill switch test",
             "complete" => true,
             "subject" => "slack:TACME001:UOWNER01",
             "content" => "Let's ship the kill switch.",
             "refs" => [],
             "messages" => [
               %{
                 "id" => "1796900000.000100",
                 "ts" => "1796900000.000100",
                 "author_id" => "UOWNER01",
                 "text" => "Let's ship the kill switch."
               }
             ]
           }}
        end
      },
      decide: fn _args, ep, _dl ->
        d = Fake.get(:decide)

        case ep do
          "proactive_tr_pregate" ->
            if fun = Fake.get(:on_pregate_once) do
              Fake.put(:on_pregate_once, nil)
              fun.()
            end

            {:ok,
             %{
               "answers" => %{
                 "gate" => %{"choice" => "escalate", "probabilities_bp" => %{"escalate" => 6_000}}
               }
             }}

          "proactive_tr_evaluate" ->
            if fun = Fake.get(:on_evaluate_once) do
              Fake.put(:on_evaluate_once, nil)
              fun.()
            end

            {:ok,
             %{
               "answers" => %{
                 "r" => %{"probability_bp" => d.r},
                 "t" => %{"probability_bp" => d.t},
                 "image" => %{"probability_bp" => d.image},
                 "demo" => %{"probability_bp" => d.demo},
                 "reopen" => %{"probability_bp" => d.reopen}
               }
             }}
        end
      end,
      llm: fn input, opts ->
        if fun = Fake.get(:on_llm_once) do
          Fake.put(:on_llm_once, nil)
          fun.()
        end

        Fake.log(:llm, {input, opts})

        {:ok,
         %{
           "abstain" => false,
           "title" => "Kill switch PRD",
           "verbatim_facts" => [
             %{"text" => "Owner requested kill switches.", "cites" => ["root#1796900000.000100"]}
           ],
           "agreed_scope" => [
             %{"text" => "Add per-lane flags.", "cites" => ["root#1796900000.000100"]}
           ],
           "deferred" => [],
           "open_questions" => []
         }}
      end,
      media_resolver: fn _rid ->
        {:ok,
         %{
           "image_config" => %{
             "provider" => "openai",
             "model" => "gpt-image-1",
             "credential_scope" => "platform",
             "provider_config" => %{"base_url" => "https://img.example", "api_key" => "sk-x"}
           }
         }}
      end,
      image_brief: fn input, opts ->
        Fake.log(:image_brief, {input, opts})
        {:error, :should_not_run}
      end,
      image_gen: fn prompt, cfg, scope ->
        Fake.log(:image_gen, {prompt, cfg, scope})
        {:error, :should_not_run}
      end,
      demo: fn input, opts ->
        Fake.log(:demo, {input, opts})
        {:error, :should_not_run}
      end,
      tasks: %{
        lookup: fn _group, req_id ->
          case Fake.get(:tasks)[req_id] do
            nil -> {:ok, %{"disposition" => "not_created"}}
            id -> {:ok, %{"conversation_id" => id}}
          end
        end,
        create: fn _group, _router, attrs, _opts ->
          Fake.log(:task_create, attrs)

          if Fake.get(:task_create_ok) do
            id = "cnv_task_#{SystemsRuntime.Proc.unique_integer([:positive])}"
            Fake.put(:tasks, Map.put(Fake.get(:tasks), attrs["client_request_id"], id))
            {:ok, %{"conversation_id" => id}}
          else
            {:error, :down}
          end
        end,
        attach: fn router, id, rev, payload ->
          if fun = Fake.get(:on_attach_once) do
            Fake.put(:on_attach_once, nil)
            fun.()
          end

          Fake.log(:attach, {router, id, rev, payload})
          {:ok, [%{"type" => "file", "file_name" => "prd.md"}]}
        end
      },
      enqueue: fn job ->
        Fake.log(:enqueue, job)
        {:ok, job}
      end,
      worker_anchors: fn _group -> [] end
    }
  end

  defp auth_headers(ctx), do: [{"authorization", "Bearer " <> ctx.session["token"]}]

  defp post_json(ctx, path, body) do
    {:ok, resp} = Req.post(ctx.base <> path, json: body, headers: auth_headers(ctx), retry: false)
    {resp.status, resp.body}
  end

  defp get_json(ctx, path) do
    {:ok, resp} = Req.get(ctx.base <> path, headers: auth_headers(ctx), retry: false)
    {resp.status, resp.body}
  end
end
