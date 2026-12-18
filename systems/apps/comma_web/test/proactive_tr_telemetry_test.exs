defmodule CommaWeb.ProactiveTrTelemetryTest do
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

  setup do
    owner = CommaWeb.TestRepoSandbox.start_owner!(:transaction)
    on_exit(fn -> CommaWeb.TestRepoSandbox.stop_owner(owner) end)

    saved =
      for {app, key} <- [
            {:salix_store, :s3_backend},
            {:comma_web, :proactive_tr_ports},
            {:comma_core, :proactivity_enabled},
            {:comma_core, :proactivity_lane_tr_enabled},
            {:comma_core, :proactive_demo_enabled}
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
      "billing_owner" => %{"billing_account_id" => "acct_tel_#{tenant}", "surface" => "comma"}
    })

    {:ok, user} =
      Comma.Accounts.create_user(%{
        "email" => "tel-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
      })

    {:ok, session} = Comma.Accounts.create_session(user["id"])

    SystemsRuntime.put_env(:comma_core, :proactivity_enabled, true)
    SystemsRuntime.delete_env(:comma_core, :proactivity_lane_tr_enabled)
    SystemsRuntime.put_env(:comma_core, :proactive_demo_enabled, true)

    workspace =
      Repo.insert!(%Workspace{
        id: "wsp_tel_#{SystemsRuntime.Proc.unique_integer([:positive])}",
        owner_user_id: user["id"],
        salix_tenant_id: tenant,
        salix_group_id: group,
        group_generation: "test",
        salix_router_agent_id: router["agent_id"],
        salix_worker_agent_id: Ids.new_agent_id(group),
        billing_owner_id: "acct_tel_#{tenant}",
        name: "Personal",
        status: "active"
      })

    Repo.insert!(%WorkspaceMembership{
      workspace_id: workspace.id,
      user_id: user["id"],
      role: "owner",
      status: "active"
    })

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
         decide: %{r: 5_000, t: 8_500, image: 5_000, demo: 5_000, reopen: 0},
         tasks: %{}
       }}
    )

    SystemsRuntime.put_env(:comma_web, :proactive_tr_ports, ports())

    port = SalixIM.TestSupport.BanditServer.start_plug!(CommaWeb.Router)

    events = start_supervised!({Agent, fn -> [] end}, id: :tr_telemetry_events)
    handler_id = "proactive-tr-telemetry-test-#{SystemsRuntime.Proc.unique_integer([:positive])}"

    :ok =
      :telemetry.attach(
        handler_id,
        [:comma_product, :proactive_tr, :outcome],
        fn _event, meas, meta, agent ->
          Agent.update(agent, fn list -> list ++ [{meas, meta}] end)
        end,
        events
      )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    %{
      user: user,
      session: session,
      workspace: workspace,
      group: group,
      events: events,
      base: "http://127.0.0.1:#{port}"
    }
  end

  test "CommaProduct.Telemetry exports proactive_tr outcome counter with closed-enum tags" do
    metric =
      Enum.find(CommaProduct.Telemetry.metrics(), fn m ->
        m.event_name == [:comma_product, :proactive_tr, :outcome]
      end)

    assert metric != nil
    assert metric.name == [:comma, :product, :proactive_tr, :outcomes, :total]
    assert metric.tags == [:lane, :outcome]

    assert metric.tag_values.(%{lane: "t", outcome: "delivered"}) == %{
             lane: "t",
             outcome: "delivered"
           }

    assert metric.tag_values.(%{lane: "r_demo", outcome: "accepted"}) == %{
             lane: "r_demo",
             outcome: "accepted"
           }

    assert metric.tag_values.(%{lane: "usr_secret_123", outcome: "bogus"}) == %{
             lane: "other",
             outcome: "other"
           }
  end

  test "emits delivered and dismissed for T proposal without double-emitting on duplicate dismiss",
       ctx do
    k_t = "slack:acme/C0TEL0001/1796900001.000100"
    Fake.put(:decide, %{r: 5_000, t: 8_500, image: 5_000, demo: 5_000, reopen: 0})

    {200, %{"ok" => true, "lane" => "T", "proposal" => prop_t}} =
      post_json(
        ctx,
        "/v1/comma/proactive/anchor-trigger",
        trigger_body(ctx, "idle_pause", k_t),
        []
      )

    encoded_t = URI.encode_www_form(prop_t["key"])

    {200, %{"ok" => true}} =
      post_json(
        ctx,
        "/v1/comma/proactive/proposals/#{encoded_t}/dismiss",
        %{"workspace_id" => ctx.workspace.id, "intent_epoch" => prop_t["intent_epoch"]},
        []
      )

    # Duplicate dismiss on already-dismissed epoch -> must NOT emit another dismissed event.
    {200, %{"ok" => true}} =
      post_json(
        ctx,
        "/v1/comma/proactive/proposals/#{encoded_t}/dismiss",
        %{"workspace_id" => ctx.workspace.id, "intent_epoch" => prop_t["intent_epoch"]},
        []
      )

    emitted = Agent.get(ctx.events, &Enum.map(&1, fn {_m, meta} -> {meta.lane, meta.outcome} end))
    assert emitted == [{"t", "delivered"}, {"t", "dismissed"}]
  end

  test "emits delivered and discarded for R PRD draft", ctx do
    k_prd = "slack:acme/C0TEL0001/1796900002.000100"
    Fake.put(:decide, %{r: 8_500, t: 5_000, image: 5_000, demo: 5_000, reopen: 0})

    {200, %{"ok" => true, "lane" => "R"}} =
      post_json(
        ctx,
        "/v1/comma/proactive/anchor-trigger",
        trigger_body(ctx, "tab_switch", k_prd),
        []
      )

    job_prd = List.last(Fake.calls(:enqueue))
    assert :ok = ProactiveDraftWorker.perform(%Oban.Job{args: job_prd.changes.args, attempt: 1})
    [draft_prd] = Repo.all(EphemeralProactiveDraft)

    {200, %{"ok" => true, "claimed" => true}} =
      post_json(
        ctx,
        "/v1/comma/proactive/anchor-trigger",
        trigger_body(ctx, "idle_pause", k_prd),
        []
      )

    {200, %{"ok" => true}} =
      post_json(
        ctx,
        "/v1/comma/proactive/drafts/#{draft_prd.id}/discard",
        %{"workspace_id" => ctx.workspace.id, "draft_rev" => 1},
        []
      )

    emitted = Agent.get(ctx.events, &Enum.map(&1, fn {_m, meta} -> {meta.lane, meta.outcome} end))
    assert emitted == [{"r_prd", "delivered"}, {"r_prd", "discarded"}]
  end

  test "emits delivered and accepted once for R Demo (idempotent recovery does not double-count)",
       ctx do
    k_demo = "slack:acme/C0TEL0001/1796900003.000100"
    Fake.put(:decide, %{r: 6_000, t: 5_000, image: 5_000, demo: 9_200, reopen: 0})

    {200, %{"ok" => true, "lane" => "R"}} =
      post_json(
        ctx,
        "/v1/comma/proactive/anchor-trigger",
        trigger_body(ctx, "tab_switch", k_demo),
        ["proactive-demo"]
      )

    job_demo = List.last(Fake.calls(:enqueue))
    assert :ok = ProactiveDraftWorker.perform(%Oban.Job{args: job_demo.changes.args, attempt: 1})
    [draft_demo] = Repo.all(EphemeralProactiveDraft)

    {200, %{"ok" => true, "claimed" => true, "proposal" => prop_demo}} =
      post_json(
        ctx,
        "/v1/comma/proactive/anchor-trigger",
        trigger_body(ctx, "idle_pause", k_demo),
        ["proactive-demo"]
      )

    encoded_demo = URI.encode_www_form(prop_demo["key"])

    apply_body = %{
      "workspace_id" => ctx.workspace.id,
      "mode" => "task",
      "lane" => "R",
      "intent_epoch" => prop_demo["intent_epoch"],
      "draft_id" => draft_demo.id,
      "draft_rev" => 1
    }

    {200, %{"ok" => true, "recovered" => false}} =
      post_json(
        ctx,
        "/v1/comma/proactive/proposals/#{encoded_demo}/apply",
        apply_body,
        ["proactive-demo"]
      )

    # Idempotent replay (recovered=true) must NOT emit a second accepted event!
    {200, %{"ok" => true, "recovered" => true}} =
      post_json(
        ctx,
        "/v1/comma/proactive/proposals/#{encoded_demo}/apply",
        apply_body,
        ["proactive-demo"]
      )

    {:ok, conv} = Conversations.get_group_conversation_record(ctx.group, home_id(ctx))
    assert map_size(MailInteraction.tr_entries(conv)) == 1

    emitted = Agent.get(ctx.events, &Enum.map(&1, fn {_m, meta} -> {meta.lane, meta.outcome} end))
    assert emitted == [{"r_demo", "delivered"}, {"r_demo", "accepted"}]
  end

  test "emits accepted on save_local_ack only when burn_after_save is true", ctx do
    k_demo = "slack:acme/C0TEL0001/1796900004.000100"
    Fake.put(:decide, %{r: 6_000, t: 5_000, image: 5_000, demo: 9_200, reopen: 0})

    {200, %{"ok" => true, "lane" => "R"}} =
      post_json(
        ctx,
        "/v1/comma/proactive/anchor-trigger",
        trigger_body(ctx, "tab_switch", k_demo),
        ["proactive-demo"]
      )

    job_demo = List.last(Fake.calls(:enqueue))
    assert :ok = ProactiveDraftWorker.perform(%Oban.Job{args: job_demo.changes.args, attempt: 1})
    [draft_demo] = Repo.all(EphemeralProactiveDraft)

    {200, %{"ok" => true, "claimed" => true, "proposal" => prop_demo}} =
      post_json(
        ctx,
        "/v1/comma/proactive/anchor-trigger",
        trigger_body(ctx, "idle_pause", k_demo),
        ["proactive-demo"]
      )

    encoded_demo = URI.encode_www_form(prop_demo["key"])

    base_ack = %{
      "workspace_id" => ctx.workspace.id,
      "mode" => "save_local_ack",
      "lane" => "R",
      "intent_epoch" => prop_demo["intent_epoch"],
      "draft_id" => draft_demo.id,
      "draft_rev" => 1
    }

    # burn_after_save: false -> does NOT emit accepted
    {200, %{"ok" => true, "burned" => false}} =
      post_json(
        ctx,
        "/v1/comma/proactive/proposals/#{encoded_demo}/apply",
        Map.put(base_ack, "burn_after_save", false),
        ["proactive-demo"]
      )

    assert Agent.get(ctx.events, &Enum.map(&1, fn {_m, meta} -> {meta.lane, meta.outcome} end)) ==
             [
               {"r_demo", "delivered"}
             ]

    # burn_after_save: true -> emits accepted exactly once
    {200, %{"ok" => true, "burned" => true}} =
      post_json(
        ctx,
        "/v1/comma/proactive/proposals/#{encoded_demo}/apply",
        Map.put(base_ack, "burn_after_save", true),
        ["proactive-demo"]
      )

    assert Agent.get(ctx.events, &Enum.map(&1, fn {_m, meta} -> {meta.lane, meta.outcome} end)) ==
             [
               {"r_demo", "delivered"},
               {"r_demo", "accepted"}
             ]
  end

  test "emits accepted exactly once when accept_r tasks.create fails first and recover succeeds",
       ctx do
    k_demo = "slack:acme/C0TEL0001/1796900005.000100"
    Fake.put(:decide, %{r: 6_000, t: 5_000, image: 5_000, demo: 9_200, reopen: 0})
    Fake.put(:fail_create_once, true)

    {200, %{"ok" => true, "lane" => "R"}} =
      post_json(
        ctx,
        "/v1/comma/proactive/anchor-trigger",
        trigger_body(ctx, "tab_switch", k_demo),
        ["proactive-demo"]
      )

    job_demo = List.last(Fake.calls(:enqueue))
    assert :ok = ProactiveDraftWorker.perform(%Oban.Job{args: job_demo.changes.args, attempt: 1})
    [draft_demo] = Repo.all(EphemeralProactiveDraft)

    {200, %{"ok" => true, "claimed" => true, "proposal" => prop_demo}} =
      post_json(
        ctx,
        "/v1/comma/proactive/anchor-trigger",
        trigger_body(ctx, "idle_pause", k_demo),
        ["proactive-demo"]
      )

    encoded_demo = URI.encode_www_form(prop_demo["key"])

    apply_body = %{
      "workspace_id" => ctx.workspace.id,
      "mode" => "task",
      "lane" => "R",
      "intent_epoch" => prop_demo["intent_epoch"],
      "draft_id" => draft_demo.id,
      "draft_rev" => 1
    }

    # First apply: tr_accept commits receipt, then tasks.create fails transiently.
    {503, %{"error" => "task_unavailable"}} =
      post_json(
        ctx,
        "/v1/comma/proactive/proposals/#{encoded_demo}/apply",
        apply_body,
        ["proactive-demo"]
      )

    # Retry hits recover/6 and creates the Task -> must not lose or double-count accepted.
    {200, %{"ok" => true, "recovered" => true, "task_id" => task_id}} =
      post_json(
        ctx,
        "/v1/comma/proactive/proposals/#{encoded_demo}/apply",
        apply_body,
        ["proactive-demo"]
      )

    assert is_binary(task_id)

    emitted = Agent.get(ctx.events, &Enum.map(&1, fn {_m, meta} -> {meta.lane, meta.outcome} end))
    assert emitted == [{"r_demo", "delivered"}, {"r_demo", "accepted"}]
  end

  test "discard replay within 10s burn window emits discarded exactly once", ctx do
    k_prd = "slack:acme/C0TEL0001/1796900006.000100"
    Fake.put(:decide, %{r: 8_500, t: 5_000, image: 5_000, demo: 5_000, reopen: 0})

    {200, %{"ok" => true, "lane" => "R"}} =
      post_json(
        ctx,
        "/v1/comma/proactive/anchor-trigger",
        trigger_body(ctx, "tab_switch", k_prd),
        []
      )

    job_prd = List.last(Fake.calls(:enqueue))
    assert :ok = ProactiveDraftWorker.perform(%Oban.Job{args: job_prd.changes.args, attempt: 1})
    [draft_prd] = Repo.all(EphemeralProactiveDraft)

    {200, %{"ok" => true, "claimed" => true}} =
      post_json(
        ctx,
        "/v1/comma/proactive/anchor-trigger",
        trigger_body(ctx, "idle_pause", k_prd),
        []
      )

    body = %{"workspace_id" => ctx.workspace.id, "draft_rev" => 1}

    {200, %{"ok" => true}} =
      post_json(ctx, "/v1/comma/proactive/drafts/#{draft_prd.id}/discard", body, [])

    {200, %{"ok" => true}} =
      post_json(ctx, "/v1/comma/proactive/drafts/#{draft_prd.id}/discard", body, [])

    emitted = Agent.get(ctx.events, &Enum.map(&1, fn {_m, meta} -> {meta.lane, meta.outcome} end))
    assert emitted == [{"r_prd", "delivered"}, {"r_prd", "discarded"}]
  end

  test "concurrent dismiss on same T proposal emits dismissed strictly once", ctx do
    k_t = "slack:acme/C0TEL0001/1796900007.000100"
    Fake.put(:decide, %{r: 5_000, t: 8_500, image: 5_000, demo: 5_000, reopen: 0})

    {200, %{"ok" => true, "lane" => "T", "proposal" => prop_t}} =
      post_json(
        ctx,
        "/v1/comma/proactive/anchor-trigger",
        trigger_body(ctx, "idle_pause", k_t),
        []
      )

    encoded_t = URI.encode_www_form(prop_t["key"])
    body = %{"workspace_id" => ctx.workspace.id, "intent_epoch" => prop_t["intent_epoch"]}

    tasks =
      Enum.map([1, 2], fn _ ->
        Task.async(fn ->
          post_json(ctx, "/v1/comma/proactive/proposals/#{encoded_t}/dismiss", body, [])
        end)
      end)

    results = Task.await_many(tasks, :infinity)

    assert Enum.all?(results, &match?({200, %{"ok" => true}}, &1))

    emitted = Agent.get(ctx.events, &Enum.map(&1, fn {_m, meta} -> {meta.lane, meta.outcome} end))
    assert emitted == [{"t", "delivered"}, {"t", "dismissed"}]
  end

  test "concurrent apply on same T proposal emits accepted strictly once", ctx do
    k_t = "slack:acme/C0TEL0001/1796900008.000100"
    Fake.put(:decide, %{r: 5_000, t: 8_500, image: 5_000, demo: 5_000, reopen: 0})

    {200, %{"ok" => true, "lane" => "T", "proposal" => prop_t}} =
      post_json(
        ctx,
        "/v1/comma/proactive/anchor-trigger",
        trigger_body(ctx, "idle_pause", k_t),
        []
      )

    encoded_t = URI.encode_www_form(prop_t["key"])

    apply_body = %{
      "workspace_id" => ctx.workspace.id,
      "mode" => "task",
      "lane" => "T",
      "intent_epoch" => prop_t["intent_epoch"]
    }

    tasks =
      Enum.map([1, 2], fn _ ->
        Task.async(fn ->
          post_json(ctx, "/v1/comma/proactive/proposals/#{encoded_t}/apply", apply_body, [])
        end)
      end)

    results = Task.await_many(tasks, :infinity)

    assert Enum.all?(results, &match?({200, %{"ok" => true}}, &1))

    emitted = Agent.get(ctx.events, &Enum.map(&1, fn {_m, meta} -> {meta.lane, meta.outcome} end))
    assert emitted == [{"t", "delivered"}, {"t", "accepted"}]
  end

  test "concurrent tr_accept on same R proposal transitions strictly once and emits accepted once",
       ctx do
    k_demo = "slack:acme/C0TEL0001/1796900009.000100"
    Fake.put(:decide, %{r: 6_000, t: 5_000, image: 5_000, demo: 9_200, reopen: 0})

    {200, %{"ok" => true, "lane" => "R"}} =
      post_json(
        ctx,
        "/v1/comma/proactive/anchor-trigger",
        trigger_body(ctx, "tab_switch", k_demo),
        ["proactive-demo"]
      )

    job_demo = List.last(Fake.calls(:enqueue))
    assert :ok = ProactiveDraftWorker.perform(%Oban.Job{args: job_demo.changes.args, attempt: 1})
    [draft_demo] = Repo.all(EphemeralProactiveDraft)

    {200, %{"ok" => true, "claimed" => true, "proposal" => prop_demo}} =
      post_json(
        ctx,
        "/v1/comma/proactive/anchor-trigger",
        trigger_body(ctx, "idle_pause", k_demo),
        ["proactive-demo"]
      )

    cmd = %{
      "action" => "tr_accept",
      "key" => prop_demo["key"],
      "lane" => "R",
      "intent_epoch" => prop_demo["intent_epoch"],
      "draft_id" => draft_demo.id,
      "draft_rev" => 1,
      "artifact_kind" => "demo",
      "target" => "sandbox"
    }

    home = home_id(ctx)

    tasks =
      Enum.map([1, 2], fn _ ->
        Task.async(fn ->
          SalixIM.ConversationServer.mail_tr(ctx.group, home, ctx.user["id"], cmd)
        end)
      end)

    tr_results = Task.await_many(tasks, :infinity)

    assert Enum.all?(tr_results, &match?({:ok, %{"acceptance_receipt" => %{}}}, &1))

    assert Enum.sort(Enum.map(tr_results, fn {:ok, v} -> v["transitioned"] end)) == [false, true]

    # Subsequent apply recovers the existing receipt with 200 and emits no extra accepted event.
    encoded_demo = URI.encode_www_form(prop_demo["key"])

    apply_body = %{
      "workspace_id" => ctx.workspace.id,
      "mode" => "task",
      "lane" => "R",
      "intent_epoch" => prop_demo["intent_epoch"],
      "draft_id" => draft_demo.id,
      "draft_rev" => 1
    }

    {200, %{"ok" => true, "recovered" => true}} =
      post_json(
        ctx,
        "/v1/comma/proactive/proposals/#{encoded_demo}/apply",
        apply_body,
        ["proactive-demo"]
      )

    emitted = Agent.get(ctx.events, &Enum.map(&1, fn {_m, meta} -> {meta.lane, meta.outcome} end))
    assert emitted == [{"r_demo", "delivered"}]
  end

  defp trigger_body(ctx, breakpoint, anchor_key) do
    %{
      "workspace_id" => ctx.workspace.id,
      "anchor_type" => "slack",
      "anchor_key" => anchor_key,
      "breakpoint_kind" => breakpoint,
      "device_id" => "mac-tel-1",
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
      clock: fn -> %{now_ms: Fake.get(:now)} end,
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
        read: fn _op, %{"key" => "slack:acme/C0TEL0001/" <> _}, _scope ->
          {:ok,
           %{
             "title" => "Telemetry test",
             "complete" => true,
             "subject" => "slack:TACME001:UOWNER01",
             "content" => "Let's ship telemetry.",
             "refs" => [],
             "messages" => [
               %{
                 "id" => "1796900000.000100",
                 "ts" => "1796900000.000100",
                 "author_id" => "UOWNER01",
                 "text" => "Let's ship telemetry."
               }
             ]
           }}
        end
      },
      decide: fn _args, ep, _dl ->
        d = Fake.get(:decide)

        case ep do
          "proactive_tr_pregate" ->
            {:ok,
             %{
               "answers" => %{
                 "gate" => %{"choice" => "escalate", "probabilities_bp" => %{"escalate" => 6_000}}
               }
             }}

          "proactive_tr_evaluate" ->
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
      llm: fn _input, _opts ->
        {:ok,
         %{
           "abstain" => false,
           "title" => "Telemetry PRD",
           "verbatim_facts" => [
             %{"text" => "Owner requested telemetry.", "cites" => ["root#1796900000.000100"]}
           ],
           "agreed_scope" => [
             %{"text" => "Add outcome counter.", "cites" => ["root#1796900000.000100"]}
           ],
           "deferred" => [],
           "open_questions" => []
         }}
      end,
      demo: fn _input, _opts ->
        {:ok,
         %{
           "abstain" => false,
           "title" => "Telemetry Demo",
           "caption_markdown" => "Demo caption.",
           "demo_html" => "<!doctype html><html><body><p>hi</p></body></html>"
         }}
      end,
      tasks: %{
        lookup: fn _group, req_id ->
          case Fake.get(:tasks)[req_id] do
            nil -> {:ok, %{"disposition" => "not_created"}}
            id -> {:ok, %{"conversation_id" => id}}
          end
        end,
        create: fn _group, _router, attrs, _opts ->
          if Fake.get(:fail_create_once) do
            Fake.put(:fail_create_once, false)
            {:error, :transient_create_failure}
          else
            req_id = attrs["client_request_id"]

            id =
              Agent.get_and_update(Fake, fn state ->
                case state.tasks[req_id] do
                  nil ->
                    new_id = "cnv_task_#{SystemsRuntime.Proc.unique_integer([:positive])}"
                    {new_id, put_in(state, [:tasks, req_id], new_id)}

                  existing ->
                    {existing, state}
                end
              end)

            {:ok, %{"conversation_id" => id}}
          end
        end,
        attach: fn _router, _id, _rev, _payload ->
          {:ok, [%{"type" => "file", "file_name" => "draft.txt"}]}
        end
      },
      enqueue: fn job ->
        Fake.log(:enqueue, job)
        {:ok, job}
      end,
      worker_anchors: fn _group -> [] end
    }
  end

  defp auth_headers(ctx, caps) do
    base = [{"authorization", "Bearer " <> ctx.session["token"]}]
    if caps == [], do: base, else: [{"x-comma-client-capabilities", Enum.join(caps, ",")} | base]
  end

  defp post_json(ctx, path, body, caps) do
    {:ok, resp} =
      Req.post(ctx.base <> path, json: body, headers: auth_headers(ctx, caps), retry: false)

    {resp.status, resp.body}
  end
end
