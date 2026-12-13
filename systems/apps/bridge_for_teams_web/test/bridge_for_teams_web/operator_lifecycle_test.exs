defmodule BridgeForTeamsWeb.OperatorLifecycleTest do
  @moduledoc """
  One AI colleague (`BridgeForTeams.Operators`) for 90 days and 30 more after
  it leaves, on a manual clock, through the dashboard API, the real
  reconciler and the in-process Salix schedule sweeper
  (`SalixCluster.Schedules.run_once/1`). The test plays the AI: it writes
  `/PLAN.md`, its memory files and a role skill through the same Salix calls the
  agent's tools commit through. No model runs: a fired schedule reaches the
  Router, whose scripted model ends the turn silently.

  The clock stops at each time something is due: each occurrence the
  schedules should have (computed here from the calendar, not from Salix) and
  each time Salix says a schedule fires next. The Salix run claims
  (`SalixStore.ScheduleRuns`, one row per fired window) are the record of
  what fired.

  Group chats: a Feishu chat's messages that do not mention the colleague go
  through group triage (`SalixIM.GroupTriage.process_batch/2`) with the real
  voice binding and the real Router intake. The evaluator is scripted: it
  answers `wake` (or, once, a reply the colleague may not get). What is
  checked is what group triage does with it: it only wakes the Router or
  keeps silent, writes nothing to the chat, and states the probation in the
  wake-up only while there is one.

  Each checkpoint is named. A failed one does not stop the run: at the end
  the test fails with every failed checkpoint and the timeline. Set
  `OPERATOR_LIFECYCLE_REPORT=1` to print the checkpoints and the timeline of
  a passing run too.

  Run it from `systems/`, with the operator overlap tests, on your own test
  database partition:

      export MIX_ENV=test MIX_TEST_PARTITION=<n>
      mix ecto.create && mix ecto.migrate
      OPERATOR_LIFECYCLE_REPORT=1 mix test \\
        apps/bridge_for_teams_web/test/bridge_for_teams_web/operator_lifecycle_test.exs \\
        apps/bridge_for_teams_web/test/bridge_for_teams_web/operator_overlap_test.exs

  A migration that a branch changed in place does not run again on a
  partition that ran its earlier version: run `mix ecto.drop` first.
  """
  use BridgeForTeamsWeb.DashboardCase, async: false

  # About a minute on an idle machine; the margin is for a loaded one.
  @moduletag timeout: 300_000
  # Its database connections may be held as long, or a loaded machine cuts
  # the run at the sandbox's default of 120 s.
  @moduletag ownership_timeout: 300_000

  alias BridgeForTeams.{Memberships, Operators, Repo}
  alias BridgeForTeams.Salix.{Erpc, Reconciler}
  alias BridgeForTeams.Schema.{Project, ReconcileOutbox}
  alias SalixCluster.Schedules
  alias SalixStore.ScheduleRuns

  import Ecto.Query

  # A Monday. 08:00 in Shanghai.
  @epoch ~U[2027-01-04 00:00:00Z]
  @tz "Asia/Shanghai"
  @day 86_400_000
  @hour 3_600_000
  @kinds ~w(beat digest probation day1 day1_report)
  @connect "imc_lifecycle"
  # The Feishu app whose group chat group triage hears.
  @group_connect "imc_lifecycle_group"
  @group_chat "oc_support"
  @probation_fact "Status from CFT at handoff: you are currently on probation"

  # Local Feishu OpenAPI stub for live audience reads (chat metadata & members).
  defmodule FeishuApiStub do
    @moduledoc false
    use Agent
    import Plug.Conn

    def start_link(_ \\ []), do: Agent.start_link(fn -> %{external: false} end, name: __MODULE__)
    def set_external(external?), do: Agent.update(__MODULE__, &%{&1 | external: external?})

    def init(opts), do: opts

    def call(conn, _opts) do
      external? = Agent.get(__MODULE__, & &1.external)

      body =
        cond do
          String.ends_with?(conn.request_path, "/auth/v3/tenant_access_token/internal") ->
            %{"code" => 0, "tenant_access_token" => "t-lifecycle", "expire" => 7200}

          String.ends_with?(conn.request_path, "/members") ->
            %{
              "code" => 0,
              "data" => %{
                "items" => [%{"member_id" => "ou_alice"}],
                "has_more" => false
              }
            }

          String.contains?(conn.request_path, "/contact/v3/users/") ->
            open_id = conn.request_path |> String.split("/") |> List.last()

            if open_id == "ou_outsider" do
              %{"code" => 41050, "msg" => "user not found"}
            else
              %{
                "code" => 0,
                "data" => %{
                  "user" => %{
                    "open_id" => open_id,
                    "status" => %{"is_activated" => true, "is_frozen" => false}
                  }
                }
              }
            end

          String.contains?(conn.request_path, "/im/v1/chats/") ->
            chat_id = conn.request_path |> String.split("/") |> List.last()

            if chat_id == "oc_lead_dm" do
              %{
                "code" => 0,
                "data" => %{"chat_id" => chat_id, "external" => false, "chat_mode" => "p2p"}
              }
            else
              %{
                "code" => 0,
                "data" => %{"chat_id" => chat_id, "external" => external?, "chat_mode" => "group"}
              }
            end

          true ->
            %{"code" => 0, "data" => %{}}
        end

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(200, Jason.encode!(body))
    end
  end

  # The chat directory finds the lead by email for the probation decision.
  defmodule DirectoryClient do
    use BridgeForTeams.TestSupport.CanonicalAgentClient
    @moduledoc false

    def data_policy_people(_tenant_id, _group_id, _connect_id, email) do
      case Map.get(Process.get(:directory, %{}), email) do
        nil -> {:ok, []}
        id -> {:ok, [%{"id" => id, "email" => email}]}
      end
    end
  end

  # Group triage's model call, scripted: the answer the test sets, and each
  # request kept to look at. It runs in the caller of `process_batch/2`.
  defmodule Evaluator do
    @moduledoc false
    def evaluate(request, _identity) do
      Process.put(:evaluated, [request | Process.get(:evaluated, [])])
      {:ok, Process.get(:evaluator_answer, %{"kind" => "wake"})}
    end
  end

  setup %{conn: conn} do
    # Schedules live in the node-global control Postgres, which no test
    # rolls back: the schedules test files run before this one left would
    # fire as this scenario moves the clock 120 days, and wake Routers whose
    # Groups are gone. This file truncates for a clean slate and stops those
    # Routers. Later files make their own schedules in their own setup.
    SalixStore.Repo.query!("WITH _a AS (DELETE FROM schedule_runs) DELETE FROM schedules")
    SalixAgent.TestSupport.stop_all_agents()

    # Driven: a delivery that waits on its deadline moves the clock itself.
    :ok = SystemsClock.manual(epoch: @epoch, drive: true)
    on_exit(&SystemsClock.reset/0)
    SalixStore.S3.Fake.reset()
    # The Router's turns run on the scripted model: an empty script ends
    # each turn silently.
    SalixAgent.TestSupport.configure_platform_models!()
    SalixAgent.LLM.Mock.script([])
    previous_llm = SystemsRuntime.get_env(:salix_agent, :llm)
    previous_feishu_base = SystemsRuntime.get_env(:salix_im, :feishu_api_base_url)
    SystemsRuntime.put_env(:salix_agent, :llm, SalixAgent.LLM.Mock)

    start_supervised!(FeishuApiStub)

    feishu_port =
      SalixIM.TestSupport.BanditServer.start_plug!(FeishuApiStub)

    SystemsRuntime.put_env(
      :salix_im,
      :feishu_api_base_url,
      "http://127.0.0.1:#{feishu_port}/open-apis"
    )

    on_exit(fn ->
      if previous_llm,
        do: SystemsRuntime.put_env(:salix_agent, :llm, previous_llm),
        else: SystemsRuntime.delete_env(:salix_agent, :llm)

      if previous_feishu_base,
        do: SystemsRuntime.put_env(:salix_im, :feishu_api_base_url, previous_feishu_base),
        else: SystemsRuntime.delete_env(:salix_im, :feishu_api_base_url)
    end)

    Process.put(:timeline, [])
    Process.put(:checks, [])
    Process.put(:loud, [])

    %{conn: conn, user: owner, org: org} = register_and_log_in_user(%{conn: conn})
    drain_all()

    [lead, lead2, lead3] =
      for name <- ["Lead One", "Lead Two", "Lead Three"] do
        user = user_fixture(%{name: name})
        {:ok, _} = Memberships.put_org_member(org.id, user.id, "member")
        user
      end

    %{conn: conn, owner: owner, org: org, lead: lead, lead2: lead2, lead3: lead3}
  end

  test "an AI colleague's 90 days, a leave and the month after", ctx do
    %{conn: owner_conn, owner: owner, org: org, lead: lead, lead2: lead2, lead3: lead3} = ctx
    t0 = now_ms()

    # ---- D0: hire ----
    note("D0 hire by the org owner; lead is another member; #{@tz}; default probation")

    %{"project" => %{"id" => id}} =
      owner_conn
      |> post(api(org, "/operators/hire"), %{
        "name" => "Support colleague",
        "role_template" => "customer_support",
        "charter" => "Answer tickets within a day. Never promise refunds.",
        "lead_user_id" => lead.id,
        "timezone" => @tz
      })
      |> json_response(201)
      |> data()

    drain_all()
    project = Repo.get!(Project, id)
    router = router(project)
    s = %{org: org, project: project, router: router, ids: ids(project)}

    check(
      "D0 beat, report and probation review scheduled",
      MapSet.subset?(MapSet.new(~w(beat digest probation)), live_kinds(s)),
      inspect(live_kinds(s))
    )

    [memory_doc, people_doc] = Operators.memory_docs()

    docs =
      for path <- ["/OPERATOR.md", "/PLAN.md", memory_doc],
          into: %{},
          do: {path, file(s, path)}

    check(
      "D0 profile, plan and memory documents",
      Enum.all?(docs, fn {_p, body} -> is_binary(body) end),
      inspect(Map.keys(docs))
    )

    check(
      "D0 the memory is the Router's own, with its heading",
      is_binary(docs[memory_doc]) and docs[memory_doc] =~ "Corrections and team habits" and
        match?({:ok, %{"exists" => true}}, memory_get(s, memory_doc)),
      inspect({docs[memory_doc], memory_get(s, memory_doc)})
    )

    check(
      "D0 no root memory file",
      file(s, "/MEMORY.md") == {:error, :not_found},
      inspect(file(s, "/MEMORY.md"))
    )

    check(
      "D0 no Day 1 before any chat connection",
      MapSet.disjoint?(MapSet.new(~w(day1 day1_report)), live_kinds(s)),
      inspect(live_kinds(s))
    )

    prompt = prompt(s)
    check("D0 prompt names the probation", prompt =~ "You are on probation", excerpt(prompt))
    check("D0 prompt names the lead", prompt =~ lead.email, excerpt(prompt))

    check(
      "D0 prompt points to the Router's own memory",
      prompt =~ memory_doc and not (prompt =~ "/MEMORY.md"),
      excerpt(prompt)
    )

    check(
      "D0 on probation group triage hears for a colleague on probation",
      voice(s) == {:ok, :lead},
      inspect(voice(s))
    )

    # ---- D0 -> D3: hired, no chat connected yet ----
    # The probation counts from Day 1: until then its end is tentative.
    check(
      "D0 tentative probation end is the hire plus 7 days",
      ends_ms(s) == t0 + 7 * @day,
      inspect(ends_ms(s))
    )

    note("D0 no chat is connected for three days")
    run_until(s, t0 + 3 * @day)
    check_claims(s, "D3 no Day 1 before any chat connection", "day1", 0)
    check_claims(s, "D3 no probation review before Day 1", "probation", 0)
    ledger(s, "D3 work beat on each working day before Day 1", "beat", beat_times(t0, 3))

    # ---- D3: first chat connection, Day 1, the AI's own files ----
    connect_chat(s)
    greeted = now_ms()

    check(
      "D3 probation runs 7 days from Day 1",
      ends_ms(s) == greeted + 7 * @day,
      "#{inspect(ends_ms(s))} vs Day 1 #{greeted}"
    )

    check(
      "D3 probation review moved to the new end",
      match?(
        {:ok, %{"run_at" => at}} when at == greeted + 7 * @day,
        Schedules.get(s.ids["probation"])
      ),
      inspect(Schedules.get(s.ids["probation"]))
    )

    new_end = format_end(greeted + 7 * @day)

    check(
      "D3 prompt and /OPERATOR.md give the new end",
      prompt(s) =~ new_end and file(s, "/OPERATOR.md") =~ new_end,
      new_end <> " | " <> excerpt(prompt(s))
    )

    # ---- D3: a group chat the colleague hears, on probation ----
    hear_group_chat(s)
    heard = hear(s, "om_d3")

    check(
      "D3 on probation group triage wakes the Router and writes nothing to the chat",
      woke?(heard),
      inspect(heard)
    )

    check(
      "D3 on probation the wake-up states the probation",
      Enum.any?(heard.inputs, &(&1 =~ @probation_fact)),
      inspect(heard.inputs)
    )

    check(
      "D3 group triage only asks whether to wake",
      Enum.map(heard.evaluated, & &1["mode"]) == ["operator_wake"],
      inspect(Enum.map(heard.evaluated, & &1["mode"]))
    )

    replied = hear(s, "om_d3_reply", %{"kind" => "reply", "text" => "Refunds go to Lin."})

    check(
      "D3 a reply from the evaluator fails the batch: nothing written, no wake-up",
      replied.result[:state] == "failed" and replied.result[:error_code] == "invalid_decision" and
        replied.inputs == [] and replied.writes == [],
      inspect(replied)
    )

    run_until(s, greeted + @day)
    check_claims(s, "D4 Day 1 fired once", "day1", 1)
    check_claims(s, "D4 Day 1 report fired once", "day1_report", 1)

    check(
      "D4 Day 1 report came 8 hours after Day 1",
      Enum.map(dispatch_times(s, "day1"), &(&1 + 8 * @hour)) == dispatch_times(s, "day1_report"),
      inspect({dispatch_times(s, "day1"), dispatch_times(s, "day1_report")})
    )

    plan =
      "# First-month plan\n\n## Plan\n\n1. Triage the ticket backlog.\n2. Weekly refund report.\n"

    memory =
      "# Corrections and team habits\n\n- 2027-01-05: Refunds over 500 need the lead's yes.\n"

    people = "# People\n\n- Finance (Lin): refunds over 500.\n"
    :ok = write(s, "/PLAN.md", plan)
    :ok = write(s, memory_doc, memory)
    :ok = write(s, people_doc, people)

    {:ok, _} =
      Erpc.create_agent_skill(router.salix_agent_id, org.salix_tenant_id, %{
        "skill_id" => "refund-triage",
        "name" => "Refund triage",
        "description" => "How this team handles refund tickets",
        "content" =>
          "---\nname: Refund triage\ndescription: How this team handles refund tickets\n---\n\nAsk the lead before any refund over 500.\n"
      })

    learned = learned(s)
    note("D4 the AI wrote its plan, its memory, who owns what and the skill refund-triage")

    replay_rows(s, :bootstrap)
    check("D4 replayed bootstrap leaves the AI's files", learned(s) == learned, "")

    # A replayed row may make the definition again; what counts is that
    # Day 1 is not delivered again.
    run_until(s, now_ms() + @hour)
    check_claims(s, "D4 replayed bootstrap does not deliver Day 1 again", "day1", 1)

    # ---- D4 -> D10: the work beat, the daily review, the probation review ----
    run_until(s, t0 + 7 * @day + @hour)
    check_claims(s, "D7 no probation review: it counts from Day 1", "probation", 0)

    run_until(s, greeted + 7 * @day + @hour)
    check_claims(s, "D10 probation review fired once at its end", "probation", 1)

    check(
      "D10 probation review fired at operator_probation_ends_at, 7 days from Day 1",
      claim_times(s, "probation") == [ends_ms(s)] and ends_ms(s) == greeted + 7 * @day,
      inspect(claim_times(s, "probation"))
    )

    note("D10 the lead extends the probation by 3 days")
    patch_operator(lead, s, %{"probation_days" => 3})
    extended = Repo.get!(Project, id).operator_probation_ends_at

    check(
      "D10 probation review moved to the new end",
      match?({:ok, %{"run_at" => _}}, Schedules.get(s.ids["probation"])) and
        elem(Schedules.get(s.ids["probation"]), 1)["run_at"] ==
          DateTime.to_unix(extended, :millisecond),
      inspect(Schedules.get(s.ids["probation"]))
    )

    run_until(s, t0 + 13 * @day + 2 * @hour)
    check_claims(s, "D13 probation review fired again after the extension", "probation", 2)

    # A review that has not fired yet moves with each change and goes when
    # the colleague is confirmed.
    note("D13 the lead extends the probation again, twice")
    patch_operator(lead, s, %{"probation_days" => 3})
    run_until(s, now_ms() + @hour)
    patch_operator(lead, s, %{"probation_days" => 5})
    extended = Repo.get!(Project, id).operator_probation_ends_at

    check(
      "D13 a pending review moves to the new end",
      match?({:ok, %{"run_at" => _}}, Schedules.get(s.ids["probation"])) and
        elem(Schedules.get(s.ids["probation"]), 1)["run_at"] ==
          DateTime.to_unix(extended, :millisecond),
      inspect(Schedules.get(s.ids["probation"]))
    )

    run_until(s, t0 + 14 * @day + 2 * @hour)
    note("D14 a member who is not the lead says confirm in a private chat")
    Process.put(:directory, %{lead.email => "ou_lead"})
    refused = decide_in_chat(s, "ou_someone", "p2p")

    check(
      "D14 only the lead decides the probation",
      match?({:refused, _}, refused),
      inspect(refused)
    )

    note("D14 the lead confirms the colleague in a group chat, then in a private chat")
    in_group = decide_in_chat(s, "ou_lead", "group")

    check(
      "D14 a group chat does not decide the probation",
      match?({:refused, _}, in_group),
      inspect(in_group)
    )

    confirmed = decide_in_chat(s, "ou_lead", "p2p")

    check(
      "D14 the lead confirms in a private chat",
      match?(%{"status" => "confirmed"}, confirmed),
      inspect(confirmed)
    )

    drain_all()

    check(
      "D14 probation review gone after confirmation",
      not MapSet.member?(live_kinds(s), "probation"),
      inspect(live_kinds(s))
    )

    reports = "# Reports\n\n## 2027-01-15\n1. 42 tickets. 2. Refund mails. 3. Need FAQ access.\n"
    :ok = write(s, "/REPORTS.md", reports)
    note("D14 the AI keeps its weekly reports in /REPORTS.md")

    prompt = prompt(s)

    check(
      "D14 prompt says confirmed",
      prompt =~ "You are confirmed in this role" and not (prompt =~ "You are on probation"),
      excerpt(prompt)
    )

    heard = hear(s, "om_d14")

    check(
      "D14 once confirmed group triage wakes the Router, with no probation fact",
      woke?(heard) and not Enum.any?(heard.inputs, &(&1 =~ @probation_fact)),
      inspect(heard)
    )

    mixed_internal = hear(s, "om_d14_mixed_internal", %{"kind" => "wake"}, true, false)

    check(
      "D14 in a mixed group (external: true) an internal colleague still wakes the Router",
      woke?(mixed_internal) and not Enum.any?(mixed_internal.inputs, &(&1 =~ @probation_fact)),
      inspect(mixed_internal)
    )

    outside = hear(s, "om_d14_outside", %{"kind" => "wake"}, true, true)

    check(
      "D14 in a mixed group an external sender is silenced before evaluation with zero Router inputs and zero writes",
      match?(
        %{state: "applied", decision_kind: "silence", reason_code: "external_chat"},
        outside.result
      ) and outside.evaluated == [] and outside.inputs == [] and outside.writes == [],
      inspect(outside)
    )

    # ---- D30: the lead rewrites the charter ----
    run_until(s, t0 + 30 * @day + 2 * @hour)
    note("D30 the lead rewrites the charter")
    new_charter = "Answer tickets within four hours. Escalate outages to on-call."
    patch_operator(lead, s, %{"charter" => new_charter})

    check("D30 /OPERATOR.md has the new charter", file(s, "/OPERATOR.md") =~ new_charter, "")
    check("D30 prompt has the new charter", prompt(s) =~ new_charter, excerpt(prompt(s)))
    check("D30 the AI's plan, memory and skill unchanged", learned(s) == learned, "")

    # ---- D45: paused for 7 days ----
    pause_at = local_ms(t0, 45, ~T[12:00:00])
    resume_at = local_ms(t0, 52, ~T[12:00:00])
    run_until(s, pause_at)
    note("D45 the lead pauses the colleague")
    pause(lead, s, true)

    paused_heard = hear(s, "om_d45")

    check(
      "D45 paused group triage evaluates nothing and wakes nothing",
      match?(
        %{state: "applied", decision_kind: "silence", reason_code: "paused"},
        paused_heard.result
      ) and
        paused_heard.evaluated == [] and paused_heard.inputs == [] and paused_heard.writes == [],
      inspect(paused_heard)
    )

    check(
      "D45 paused a private message starts no turn",
      inbound(s, "om_paused") == {:error, {:ignored, :swarm_paused}},
      inspect(inbound(s, "om_paused"))
    )

    run_until(s, resume_at)

    paused_dispatches =
      for kind <- ~w(beat digest),
          claim <- claims(s, kind),
          claim["scheduled_for_ms"] > pause_at and claim["scheduled_for_ms"] <= resume_at,
          claim["disposition"] == "dispatch",
          do: {kind, claim["scheduled_for_ms"]}

    check(
      "D45-D52 nothing fires while paused",
      paused_dispatches == [],
      inspect(paused_dispatches)
    )

    note("D52 the lead resumes the colleague")
    pause(lead, s, false)
    drain_all()
    resumed = hear(s, "om_d52")

    check(
      "D52 resumed group triage wakes the Router again",
      woke?(resumed) and not Enum.any?(resumed.inputs, &(&1 =~ @probation_fact)),
      inspect(resumed)
    )

    check(
      "D52 resumed a private message reaches the Router",
      match?({:ok, _}, inbound(s, "om_resumed")),
      inspect(inbound(s, "om_resumed"))
    )

    sweep(s)

    # A missed cron occurrence is not run late: the resumed sweep records it
    # `skipped_stale` and the next occurrence fires on time.
    missed =
      for kind <- ~w(beat digest),
          claim <- claims(s, kind),
          claim["scheduled_for_ms"] > pause_at and claim["scheduled_for_ms"] <= resume_at,
          do: {kind, claim["disposition"]}

    check(
      "D52 missed occurrences are not run on resume",
      Enum.all?(missed, fn {_kind, disposition} -> disposition != "dispatch" end),
      inspect(missed)
    )

    next_beat = Enum.find(beat_times(t0, 90), &(&1 > resume_at))
    run_until(s, next_beat)

    check(
      "D53 the next beat after resume fires on time",
      next_beat in dispatch_times(s, "beat"),
      fmt(next_beat)
    )

    # ---- D60: a new lead, whose account is then deleted ----
    run_until(s, t0 + 60 * @day + 2 * @hour)
    note("D60 the lead hands the colleague to Lead Two")
    patch_operator(lead, s, %{"lead_user_id" => lead2.id})
    check("D60 prompt names Lead Two", prompt(s) =~ lead2.email, excerpt(prompt(s)))

    run_until(s, t0 + 60 * @day + 3 * @hour)
    note("D60 Lead Two's account is deleted")
    Repo.delete!(lead2)

    run_until(s, t0 + 63 * @day + 2 * @hour)

    check(
      "D60-D63 schedules keep firing without a lead",
      Enum.any?(dispatch_times(s, "beat"), &(&1 > t0 + 60 * @day + 3 * @hour)),
      ""
    )

    note("D63 the org owner names Lead Three")

    owner_patch =
      as(owner)
      |> patch(api(org, "/projects/#{id}/operator"), %{"lead_user_id" => lead3.id})

    check(
      "D63 the org owner can name a new lead",
      owner_patch.status == 200,
      owner_patch.resp_body
    )

    drain_all()
    check("D63 /OPERATOR.md names Lead Three", file(s, "/OPERATOR.md") =~ lead3.email, "")
    check("D63 prompt names Lead Three", prompt(s) =~ lead3.email, excerpt(prompt(s)))

    # ---- D90: the ledger ----
    d90 = t0 + 90 * @day
    run_until(s, d90)
    paused = fn ms -> ms > pause_at and ms <= resume_at end
    expected_beats = beat_times(t0, 90) |> Enum.reject(paused)
    expected_digests = digest_times(t0, 90) |> Enum.reject(paused)

    ledger(s, "D90 beat on each working day not paused", "beat", expected_beats)
    ledger(s, "D90 daily review on each working day not paused", "digest", expected_digests)
    check_claims(s, "D90 Day 1 fired once in all", "day1", 1)
    check_claims(s, "D90 Day 1 report fired once in all", "day1_report", 1)

    check(
      "D90 every queued row that ran later changed nothing",
      Process.get(:loud, []) == [],
      inspect(Enum.map(Process.get(:loud, []), fn {at, keys} -> {fmt(at), keys} end))
    )

    check_claims(s, "D90 probation review fired twice in all (D10, D13)", "probation", 2)
    check("D90 the AI's plan, memory and skill unchanged", learned(s) == learned, "")

    # ---- Leave: archive with changes still queued ----
    # Archiving asks for every IM connection to be disabled first.
    note("D90 the Feishu app of the group chat is disabled")

    {:ok, _} =
      BridgeForTeams.ProjectIMConnects.disable_project_connect(org.id, id, @group_connect)

    note("D90 the lead edits the charter, then archives before the queue runs")

    as(owner)
    |> patch(api(org, "/projects/#{id}/operator"), %{"charter" => "Last charter."})
    |> json_response(200)

    archive = as(lead) |> post(api(org, "/projects/#{id}/archive"), %{})
    check("Leave the lead can archive in the dashboard", archive.status == 200, archive.resp_body)

    drain_all()

    check("Leave no schedule left", live_kinds(s) == MapSet.new(), inspect(live_kinds(s)))
    check("Leave no failed outbox row", failed_rows(s) == [], inspect(failed_rows(s)))

    # The profile as the colleague last had it: the edit still queued at the
    # archive never reaches it.
    profile_at_leave = file(s, "/OPERATOR.md")
    before_claims = all_claims(s)
    sessions = sessions(s)
    run_until(s, d90 + 30 * @day)

    check("Leave +30d nothing fires", all_claims(s) == before_claims, "")

    check(
      "Leave the retire row's verify ran",
      Repo.all(from(r in rows_query(s), where: r.status == "pending", select: r.op)) == [],
      ""
    )

    check("Leave +30d no new session", sessions(s) == sessions, inspect({sessions, sessions(s)}))
    check("Leave +30d the AI's plan, memory and skill still readable", learned(s) == learned, "")

    replay_rows(s, :all)
    run_until(s, d90 + 31 * @day)

    check(
      "Leave replayed outbox makes no schedule",
      live_kinds(s) == MapSet.new(),
      inspect(live_kinds(s))
    )

    check("Leave replayed outbox fires nothing", all_claims(s) == before_claims, "")

    check(
      "Leave replayed outbox leaves no failed row",
      failed_rows(s) == [],
      inspect(failed_rows(s))
    )

    check("Leave replay starts no session", sessions(s) == sessions, "")

    # ---- Handover: the lead reads it, a successor takes it over ----
    note("handover: the lead and the org owner read the archived colleague's badge")

    for {who, user} <- [{"lead", lead}, {"org owner", owner}] do
      badge = as(user) |> get(api(org, "/projects/#{id}/operator"))
      body = if badge.status == 200, do: json_response(badge, 200)["data"]["operator"], else: %{}

      check(
        "Handover the #{who} reads plan, memory and skills after the leave",
        get_in(body, ["plan", "content"]) == learned.plan and
          [
            get_in(body, ["handover", "memory", "content"]),
            get_in(body, ["handover", "people", "content"])
          ] ==
            learned.memory and
          get_in(body, ["report", "content"]) == reports and
          Enum.map(get_in(body, ["handover", "skills", "items"]) || [], & &1["skill_id"]) ==
            Map.keys(learned.skills),
        "#{badge.status} #{inspect(Map.take(body, ["plan", "handover"]))}"
      )
    end

    note("handover: a member who never led it reads its badge, then tries to take it over")
    bystander = user_fixture(%{name: "Bystander"})
    {:ok, _} = Memberships.put_org_member(org.id, bystander.id, "member")
    {:ok, _} = Memberships.put_project_member(id, bystander.id, "user")
    seen = as(bystander) |> get(api(org, "/projects/#{id}/operator"))
    seen_body = if seen.status == 200, do: json_response(seen, 200)["data"]["operator"], else: %{}

    check(
      "Handover a member who may not take it over reads none of it",
      seen.status == 200 and seen_body["handover"] == %{"status" => "forbidden"},
      "#{seen.status} #{inspect(seen_body["handover"])}"
    )

    hire =
      as(bystander)
      |> post(api(org, "/operators/hire"), %{
        "name" => "Support colleague 2",
        "role_template" => "customer_support",
        "charter" => "Answer tickets within four hours.",
        "lead_user_id" => lead3.id,
        "timezone" => @tz,
        "handover_from_project_id" => id
      })

    check(
      "Handover a member who did not lead it cannot take it over",
      hire.status == 422,
      hire.resp_body
    )

    note("handover: Lead Three hires a successor that takes over")

    %{"project" => %{"id" => next_id}} =
      as(lead3)
      |> post(api(org, "/operators/hire"), %{
        "name" => "Support colleague 2",
        "role_template" => "customer_support",
        "charter" => "Answer tickets within four hours.",
        "lead_user_id" => lead3.id,
        "timezone" => @tz,
        "handover_from_project_id" => id
      })
      |> json_response(201)
      |> data()

    drain_all()
    successor = Repo.get!(Project, next_id)
    n = %{s | project: successor, router: router(successor), ids: ids(successor)}
    inherited = learned(n)

    [own_memory, _own_people] = inherited.memory

    check(
      "Handover the successor's memory is its own",
      is_binary(own_memory) and own_memory =~ "Corrections and team habits" and
        own_memory != hd(learned.memory),
      inspect(inherited.memory)
    )

    check(
      "Handover the predecessor's skills stay with its Swarm",
      inherited.skills == %{},
      inspect(inherited.skills)
    )

    handover = file(n, "/HANDOVER.md")

    check(
      "Handover /HANDOVER.md quotes the predecessor's profile, plan and notes",
      is_binary(handover) and handover =~ profile_at_leave and handover =~ learned.plan and
        Enum.all?(learned.memory, &(is_binary(&1) and handover =~ &1)) and
        handover =~ memory_doc and
        not (handover =~ "/MEMORY.md"),
      inspect(handover)
    )

    check(
      "Handover the successor keeps its own plan template",
      is_binary(inherited.plan) and inherited.plan == docs["/PLAN.md"],
      ""
    )

    :ok =
      Salix.Bindings.Operators.connect_ready(
        org.salix_tenant_id,
        successor.salix_group_id,
        "slack"
      )

    drain_all()

    day1 =
      case Schedules.get(n.ids["day1"]) do
        {:ok, sched} -> sched["prompt"] || get_in(sched, ["payload", "prompt"]) || ""
        _ -> ""
      end

    check("Handover Day 1 asks to read the handover first", day1 =~ "/HANDOVER.md", day1)

    # The successor's own edits, then a replay of its rows: nothing reverts.
    :ok = write(n, memory_doc, "The successor owns this refund rule now.")
    :ok = write(n, people_doc, "Lin handed off to Maya.")
    :ok = write(n, "/HANDOVER.md", "All predecessor items have been reviewed.")
    successor_files = learned(n)
    successor_handover = file(n, "/HANDOVER.md")
    replay_rows(n, :bootstrap)

    check(
      "Handover replayed bootstrap changes nothing",
      learned(n) == successor_files and file(n, "/HANDOVER.md") == successor_handover,
      ""
    )

    report!(t0)
  end

  # A Swarm with its chats already in place, made an AI colleague and paused
  # before any of its rows runs: the pause marks the Group first, so chat
  # intake reads it and a person's message starts no turn.
  test "a Swarm made an AI colleague and paused at once takes no chat turn", ctx do
    %{org: org, owner: owner} = ctx

    {:ok, project} =
      BridgeForTeams.Projects.create_project(org.id, %{"name" => "Support desk"},
        creator_user_id: owner.id
      )

    drain_all()

    as(owner)
    |> patch(api(org, "/projects/#{project.id}/operator"), %{
      "role_template" => "custom",
      "charter" => "Answer tickets."
    })
    |> json_response(200)

    paused =
      as(owner) |> post(api(org, "/projects/#{project.id}/operator/pause"), %{"paused" => true})

    assert paused.status == 200, paused.resp_body
    seed_inbound_connect(org.salix_tenant_id, project.salix_group_id)
    assert inbound(%{project: project}, "om_upgraded") == {:error, {:ignored, :swarm_paused}}
  end

  # ---- clock and sweeper ----

  defp now_ms, do: SystemsClock.system_time(:millisecond)

  # Moves the clock to `target`, stopping at each calendar occurrence of the
  # beat and the report and at each time Salix says one of this colleague's
  # schedules fires next, and sweeps at each stop.
  defp run_until(s, target) do
    now = now_ms()

    if now < target do
      calendar = Enum.min(beat_times(now, 4) ++ digest_times(now, 8), fn -> nil end)

      salix =
        for {_kind, id} <- s.ids,
            {:ok, sched} <- [Schedules.get(id)],
            sched["status"] != "paused",
            at = Schedules.next_fire_ms(sched),
            at > now,
            do: at

      next = Enum.min([target | List.wrap(calendar) ++ salix ++ pending_rows_due(s, now)])
      SystemsClock.advance(next - now)
      converge_quietly(s)
      sweep(s)
      run_until(s, target)
    else
      :ok
    end
  end

  # The times this colleague's queued outbox rows (the verify row of each
  # change) may run.
  defp pending_rows_due(s, now) do
    from(r in rows_query(s),
      where: r.status == "pending",
      select: fragment("COALESCE((?->>'not_before_ms')::bigint, 0)", r.payload)
    )
    |> Repo.all()
    |> Enum.filter(&(&1 > now))
  end

  # Rows that run with no change in between (a verify row, a retry) find
  # the colleague converged already: the Router's instructions, its
  # documents and its schedules stay as they were.
  defp converge_quietly(s) do
    now = now_ms()

    due? =
      Repo.exists?(
        from(r in rows_query(s),
          where:
            r.status == "pending" and
              fragment("COALESCE((?->>'not_before_ms')::bigint, 0) <= ?", r.payload, ^now)
        )
      )

    if due? do
      before = converged_state(s)
      drain_all()
      later = converged_state(s)

      if later != before do
        changed = for {k, v} <- before, later[k] != v, do: k
        Process.put(:loud, [{now, changed} | Process.get(:loud, [])])
        note("a queued row changed #{inspect(changed)}")
      end
    end
  end

  defp converged_state(s) do
    # A one-shot schedule that fired may be made again and then dropped
    # by the sweep (`:already_fired`): its deliveries are counted instead.
    schedules =
      for {kind, id} <- Map.take(s.ids, ~w(beat digest)),
          {:ok, sched} <- [Schedules.get(id)],
          into: %{} do
        {kind, Map.take(sched, ~w(cron timezone run_at status prompt))}
      end

    %{
      prompt: prompt(s),
      operator: file(s, "/OPERATOR.md"),
      plan: file(s, "/PLAN.md"),
      memory: Enum.map(Operators.memory_docs(), &file(s, &1)),
      schedules: schedules
    }
  end

  defp sweep(s) do
    {:ok, result} = Schedules.run_once()
    ours = Map.new(s.ids, fn {kind, id} -> {id, kind} end)

    for {outcome, entries} <- result, entry <- entries do
      {id, detail} = if is_tuple(entry), do: entry, else: {entry, nil}
      if kind = ours[id], do: note("#{kind} #{outcome}#{if detail, do: " #{inspect(detail)}"}")
    end

    :ok
  end

  # ---- the colleague ----

  # The colleague's first usable chat connection: Day 1 starts here, and so
  # does the probation.
  defp connect_chat(s) do
    note("D3 a Slack install completes: the first chat connection")

    :ok =
      Salix.Bindings.Operators.connect_ready(
        s.org.salix_tenant_id,
        s.project.salix_group_id,
        "slack"
      )

    drain_all()

    check(
      "D3 Day 1 and its report scheduled on the first connection",
      MapSet.subset?(MapSet.new(~w(day1 day1_report)), live_kinds(s)),
      inspect(live_kinds(s))
    )

    note("D3 a Feishu app connects too")
    :ok = Operators.Reachability.connect_ready(Repo.get!(Project, s.project.id), "feishu")
    drain_all()
  end

  # How group triage may speak for this Swarm (`TriageDelegation.triage_voice/1`).
  defp voice(s), do: BridgeForTeams.TriageDelegation.triage_voice(s.project.salix_group_id)

  # A Feishu app of the colleague's Group with one group chat group triage
  # hears.
  defp hear_group_chat(s) do
    tenant = s.org.salix_tenant_id
    group_id = s.project.salix_group_id

    SalixIM.TestSupport.ProviderFixture.seed_connect(group_id, @group_connect, "feishu", %{
      "tenant_id" => tenant,
      "app_id" => "cli_lifecycle",
      "app_name" => "Support colleague",
      "app_secret" => "secret",
      "tenant_access_token" => "t-lifecycle",
      "bot_open_id" => "ou_bot",
      "events" => "socket",
      "status" => "connected"
    })

    {:ok, _source} =
      SalixStore.GroupTriage.upsert_source(%{
        tenant_id: tenant,
        provider: "feishu",
        connect_id: @group_connect,
        group_id: group_id,
        router_agent_id: s.router.salix_agent_id,
        enabled: true
      })

    {:ok, _chat} =
      SalixStore.GroupTriage.add_or_enable_chat(%{
        tenant_id: tenant,
        provider: "feishu",
        connect_id: @group_connect,
        group_id: group_id,
        chat_id: @group_chat,
        chat_name: "Support"
      })

    note("D3 group triage hears the Feishu chat Support")

    # The new connect is a change /OPERATOR.md lists: a sync converges it,
    # and later rows find nothing to change.
    {:ok, _} = Operators.enqueue_prompt_refresh(org_id: s.org.id)
    drain_all()
  end

  # A message in the group chat that does not mention the colleague, heard
  # and settled as the group triage worker would: what group triage decided,
  # each evaluator request, each write to the chat and each Router input it
  # made.
  defp hear(
         s,
         message_id,
         answer \\ %{"kind" => "wake"},
         outside? \\ false,
         external_sender? \\ false
       ) do
    Process.put(:evaluator_answer, answer)
    Process.put(:evaluated, [])
    Process.put(:chat_writes, [])
    # A minute after whatever came before: two Feishu messages of one
    # millisecond each count as the newer one (`superseded?/2`).
    SystemsClock.advance(60_000)
    at = Integer.to_string(now_ms())
    {:ok, connect} = connect_record(s)

    # Admit the ambient message while internal so a real triage batch exists,
    # then flip the live chat/sender audience before `process_batch/2`.
    FeishuApiStub.set_external(false)

    {:ok, _} =
      SalixIM.ProviderHTTP.handle_feishu_socket_event(connect, envelope(message_id, at))

    FeishuApiStub.set_external(outside?)

    now = DateTime.add(SystemsClock.utc_now(), 60, :second)
    {:ok, batches} = SalixStore.GroupTriage.claim_due_batches("lifecycle", 8, now: now)
    batch = Enum.find(batches, &(&1.target_message_id == message_id))

    result =
      SalixIM.GroupTriage.process_batch(batch,
        now: now,
        evaluator: Evaluator,
        provider_call: chat_api(message_id, at, outside?, external_sender?)
      )

    :ok = SalixStore.GroupTriage.complete_batch(batch.id, "lifecycle", result, now: now)
    source_id = "im_provider:feishu:#{@group_connect}:triage:#{batch.id}"
    settle_router(s)

    note(
      "group message #{message_id}: #{result[:state]} #{result[:reason_code] || result[:error_code]}"
    )

    %{
      result: Map.drop(result, [:messages_json]),
      evaluated: Enum.reverse(Process.get(:evaluated)),
      writes: Enum.reverse(Process.get(:chat_writes)),
      inputs: router_inputs(s, source_id)
    }
  end

  # A wake-up starts a Router turn: it ends (silently, on the scripted model)
  # before the scenario moves on, as a person's message would have.
  defp settle_router(s) do
    {:ok, agent} = Erpc.get_agent(s.router.salix_agent_id, s.org.salix_tenant_id)

    SalixAgent.TestSupport.await_session_quiet(
      s.router.salix_agent_id,
      agent["router_session_id"]
    )
  end

  defp woke?(heard),
    do:
      match?(%{state: "applied", reason_code: "operator_wake"}, heard.result) and
        length(heard.inputs) == 1 and heard.writes == []

  defp connect_record(s),
    do:
      SalixIM.ProviderConnects.get_active_connect_by_id(
        s.project.salix_group_id,
        @group_connect,
        "feishu"
      )

  # The Feishu open platform as group triage reads it: the chat's history
  # ends with the message, and the chat is inside or has outsiders. Any
  # other call would write to the chat: it is kept and refused.
  defp chat_api(message_id, at, outside?, external_sender?) do
    fn _provider, _agent, _connect, op, params ->
      case op do
        op when op in ["get_chat_history", "get_thread_replies"] ->
          {:ok,
           %{"messages" => [SalixIM.Provider.LarkSuite.Message.normalize(listed(message_id, at))]}}

        "get_chat" ->
          {:ok, %{"chat_id" => @group_chat, "external" => outside?, "chat_mode" => "group"}}

        "get_user" ->
          if external_sender? do
            {:error, :external}
          else
            {:ok,
             %{
               "user" => %{
                 "open_id" => params["user_id"],
                 "status" => %{"is_activated" => true, "is_frozen" => false}
               }
             }}
          end

        "list_chat_members" ->
          {:ok, %{"items" => [%{"member_id" => "ou_alice"}]}}

        "get_" <> _read ->
          {:error, :unavailable}

        _write ->
          Process.put(:chat_writes, [{op, params} | Process.get(:chat_writes)])
          {:error, :unavailable}
      end
    end
  end

  defp router_inputs(s, source_id) do
    {:ok, conversation} = SalixIM.RouterConversationInput.ensure(s.project.salix_group_id)

    {:ok, messages} =
      SalixIM.Conversations.list_group_conversation_messages(
        s.project.salix_group_id,
        conversation["conversation_id"],
        limit: 200
      )

    for m <- messages, m["source_message_id"] == source_id, do: input_text(m["content"])
  end

  # A Router input's text: its text parts, joined.
  defp input_text(parts) when is_list(parts),
    do: Enum.map_join(parts, "\n", &(&1["text"] || ""))

  defp input_text(text) when is_binary(text), do: text

  @group_text "Does anyone know why the refund of order 1042 failed?"

  defp envelope(id, at) do
    %{
      "schema" => "2.0",
      "header" => %{
        "event_id" => "ev_" <> id,
        "event_type" => "im.message.receive_v1",
        "tenant_key" => "tk",
        "app_id" => "cli_lifecycle"
      },
      "event" => %{
        "sender" => %{
          "sender_id" => %{"open_id" => "ou_alice"},
          "sender_type" => "user",
          "tenant_key" => "tk"
        },
        "message" => %{
          "message_id" => id,
          "chat_id" => @group_chat,
          "chat_type" => "group",
          "message_type" => "text",
          "create_time" => at,
          "content" => Jason.encode!(%{"text" => @group_text}),
          "mentions" => []
        }
      }
    }
  end

  defp listed(id, at),
    do: %{
      "message_id" => id,
      "chat_id" => @group_chat,
      "msg_type" => "text",
      "create_time" => at,
      "sender" => %{"id" => "ou_alice", "id_type" => "open_id", "sender_type" => "user"},
      "body" => %{"content" => Jason.encode!(%{"text" => @group_text})}
    }

  defp seed_inbound_connect(tenant, group_id) do
    SalixIM.TestSupport.ProviderFixture.seed_connect(group_id, @connect, "feishu", %{
      "tenant_id" => tenant,
      "app_id" => "cli_inbound",
      "app_name" => "Support colleague",
      "app_secret" => "secret",
      "tenant_key" => "tk",
      "tenant_access_token" => "t-lifecycle",
      "bot_open_id" => "ou_bot",
      "events" => "socket",
      "status" => "connected"
    })
  end

  # A person's private message through the one funnel every provider's
  # inbound crosses.
  defp inbound(s, message_id) do
    connect_id =
      case SalixIM.ProviderConnects.get_active_connect_by_id(
             s.project.salix_group_id,
             @group_connect,
             "feishu"
           ) do
        {:ok, _} -> @group_connect
        _missing -> @connect
      end

    SalixIM.ProviderConnects.enqueue_group_router_im_provider_message(
      s.project.salix_group_id,
      "Are refunds over 500 fine?",
      %{
        "provider" => "feishu",
        "connect_id" => connect_id,
        "chat_id" => "oc_lead_dm",
        "chat_type" => "p2p",
        "tenant_key" => "tk",
        "sender_tenant_key" => "tk",
        "sender_open_id" => "ou_customer"
      },
      message_id
    )
  end

  # The lead's word in a chat, as the Router's probation tool receives it.
  defp decide_in_chat(s, open_id, chat_type) do
    origin = %{
      "provider" => "feishu",
      "source_actor_type" => "provider_user",
      "source_message_id" => "om_decide",
      "principal_ref" => %{"connect_id" => @connect, "subject_id" => open_id},
      "provider_context" => %{
        "connect_id" => @connect,
        "chat_id" => "oc_#{chat_type}",
        "chat_type" => chat_type,
        "message_id" => "om_decide"
      }
    }

    ctx = %{
      role: "router",
      agent_id: s.router.salix_agent_id,
      tenant_id: s.org.salix_tenant_id,
      group_id: s.project.salix_group_id,
      source_message_ids: ["om_decide"],
      trusted_origin: origin,
      trusted_origins: [origin]
    }

    previous = SystemsRuntime.get_env(:bridge_for_teams_core, :salix_client)
    SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, DirectoryClient)

    try do
      Jason.decode!(SalixAgent.Tools.OperatorProbation.decide(%{"decision" => "confirm"}, ctx))
    rescue
      error -> {:refused, Exception.message(error)}
    after
      if previous,
        do: SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, previous),
        else: SystemsRuntime.delete_env(:bridge_for_teams_core, :salix_client)
    end
  end

  defp ids(project), do: Map.new(@kinds, &{&1, Operators.schedule_id(project, &1)})

  defp router(project),
    do: Enum.find(Repo.preload(project, :agents).agents, &(&1.role == "router"))

  defp live_kinds(s) do
    {:ok, schedules} = Erpc.list_schedules_for_owners([s.router.salix_agent_id], nil)
    live = MapSet.new(schedules, & &1["id"])
    for {kind, id} <- s.ids, MapSet.member?(live, id), into: MapSet.new(), do: kind
  end

  defp claims(s, kind) do
    {:ok, claims} = ScheduleRuns.list_for(s.ids[kind])
    Enum.sort_by(claims, & &1["scheduled_for_ms"])
  end

  defp all_claims(s), do: Map.new(@kinds, &{&1, claims(s, &1)})

  defp dispatch_times(s, kind),
    do: for(c <- claims(s, kind), c["disposition"] == "dispatch", do: c["scheduled_for_ms"])

  defp ends_ms(s) do
    case Repo.get!(Project, s.project.id).operator_probation_ends_at do
      nil -> nil
      at -> DateTime.to_unix(at, :millisecond)
    end
  end

  # How the prompt and `/OPERATOR.md` write the planned end.
  defp format_end(ms),
    do: ms |> DateTime.from_unix!(:millisecond) |> Calendar.strftime("%Y-%m-%d %H:%M UTC")

  defp claim_times(s, kind), do: Enum.map(claims(s, kind), & &1["scheduled_for_ms"])

  defp check_claims(s, name, kind, count) do
    times = dispatch_times(s, kind)

    check(
      name,
      length(times) == count,
      "#{length(times)} fired: #{Enum.map_join(times, ", ", &fmt/1)}"
    )
  end

  defp ledger(s, name, kind, expected) do
    actual = dispatch_times(s, kind)
    missing = expected -- actual
    extra = actual -- expected

    check(
      name,
      missing == [] and extra == [],
      "expected #{length(expected)}, fired #{length(actual)}; missing #{Enum.map_join(missing, ", ", &fmt/1)}; extra #{Enum.map_join(extra, ", ", &fmt/1)}"
    )
  end

  defp file(s, path) do
    case Erpc.read_agent_file(s.router.salix_agent_id, path) do
      {:ok, body} -> body
      other -> other
    end
  end

  defp write(s, path, body) do
    case Erpc.write_agent_file(s.router.salix_agent_id, path, body) do
      {:ok, _} -> :ok
      other -> other
    end
  end

  # What the AI learned: its plan, its memory and its skills, byte for byte.
  defp learned(s) do
    {:ok, %{"skills" => skills}} =
      Erpc.list_agent_skills(s.router.salix_agent_id, s.org.salix_tenant_id)

    %{
      plan: file(s, "/PLAN.md"),
      memory: Enum.map(Operators.memory_docs(), &file(s, &1)),
      skills:
        for(
          skill <- skills,
          skill["created_by_agent_id"] == s.router.salix_agent_id or
            skill["skill_id"] == "refund-triage",
          into: %{},
          do: {skill["skill_id"], {skill["name"], skill["description"], skill["content"]}}
        )
    }
  end

  # The Router's own read of a memory file (`memory.get`).
  defp memory_get(s, path) do
    {:ok,
     Jason.decode!(
       SalixAgent.Tools.Memory.memory_get(%{"path" => path}, %{agent_id: s.router.salix_agent_id})
     )}
  rescue
    error -> {:error, Exception.message(error)}
  end

  defp prompt(s) do
    {:ok, agent} = Erpc.get_agent(s.router.salix_agent_id, s.org.salix_tenant_id)
    agent["system_prompt"] || ""
  end

  defp sessions(s) do
    {:ok, sessions} = Erpc.list_sessions(s.router.salix_agent_id, include_hidden: true)
    sessions |> Enum.map(& &1["session_id"]) |> Enum.sort()
  end

  # A fresh sign-in each time: a dashboard session does not last 90 days.
  defp as(user), do: log_in_user(build_conn(), user)

  defp patch_operator(user, s, params) do
    as(user)
    |> patch(api(s.org, "/projects/#{s.project.id}/operator"), params)
    |> json_response(200)

    drain_all()
  end

  defp pause(user, s, paused?) do
    as(user)
    |> post(api(s.org, "/projects/#{s.project.id}/operator/pause"), %{"paused" => paused?})
    |> json_response(200)
  end

  defp rows_query(s) do
    from(r in ReconcileOutbox,
      where:
        (r.aggregate == "project" and r.aggregate_id == ^s.project.id) or
          (r.aggregate == "agent" and r.aggregate_id == ^s.router.id)
    )
  end

  defp failed_rows(s) do
    from(r in rows_query(s), where: r.status == "failed", select: {r.op, r.last_error})
    |> Repo.all()
  end

  # Run each old row again, one at a time, as a redelivery or a retry of
  # that row would: the other rows keep their state.
  defp replay_rows(s, which) do
    query =
      case which do
        :bootstrap -> from(r in rows_query(s), where: r.op == ^Operators.op())
        :all -> rows_query(s)
      end

    rows = Repo.all(from(r in query, order_by: [asc: r.created_at, asc: r.id]))
    note("replay #{length(rows)} outbox rows (#{which}), one at a time")

    for row <- rows do
      row
      |> Ecto.Changeset.change(status: "pending", attempts: 0, last_error: nil)
      |> Repo.update!()

      drain_all()
    end
  end

  defp drain_all do
    case Reconciler.drain_once() do
      {:ok, 0} -> :ok
      {:ok, _} -> drain_all()
    end
  end

  # ---- the calendar, computed apart from Salix ----

  # 09:00 in Shanghai on each working day, after `from` and within `days`.
  defp beat_times(from, days),
    do: local_times(from, days, ~T[09:00:00], &(Date.day_of_week(&1) in 1..5))

  # 20:00 in Shanghai on each working day (the daily review; Fridays add the report).
  defp digest_times(from, days),
    do: local_times(from, days, ~T[20:00:00], &(Date.day_of_week(&1) in 1..5))

  defp local_times(from, days, time, day?) do
    first =
      from |> DateTime.from_unix!(:millisecond) |> DateTime.shift_zone!(@tz) |> DateTime.to_date()

    until = from + days * @day

    for offset <- 0..(days + 1),
        date = Date.add(first, offset),
        day?.(date),
        ms = date |> DateTime.new!(time, @tz) |> DateTime.to_unix(:millisecond),
        ms > from and ms <= until,
        do: ms
  end

  # `time` in Shanghai on day `n` counted from `t0`.
  defp local_ms(t0, n, time) do
    t0
    |> DateTime.from_unix!(:millisecond)
    |> DateTime.shift_zone!(@tz)
    |> DateTime.to_date()
    |> Date.add(n)
    |> DateTime.new!(time, @tz)
    |> DateTime.to_unix(:millisecond)
  end

  # ---- checkpoints and the timeline ----

  defp note(text), do: Process.put(:timeline, [{now_ms(), text} | Process.get(:timeline)])

  defp check(name, ok?, detail) do
    Process.put(:checks, [{name, ok?, detail} | Process.get(:checks)])
    note("#{if ok?, do: "PASS", else: "FAIL"} #{name}")
  end

  defp report!(t0) do
    checks = Enum.reverse(Process.get(:checks))
    failed = Enum.reject(checks, fn {_name, ok?, _detail} -> ok? end)

    timeline =
      Process.get(:timeline)
      |> Enum.reverse()
      |> Enum.map_join("\n", fn {at, text} ->
        "  D#{div(at - t0, @day)} #{fmt(at)}  #{text}"
      end)

    summary =
      Enum.map_join(checks, "\n", fn {name, ok?, detail} ->
        "  #{if ok?, do: "PASS", else: "FAIL"} #{name}#{if ok? or detail == "", do: "", else: "\n       " <> detail}"
      end)

    if failed != [] or System.get_env("OPERATOR_LIFECYCLE_REPORT") do
      IO.puts(
        "\nCheckpoints (#{length(checks) - length(failed)}/#{length(checks)} pass):\n#{summary}\n\nTimeline:\n#{timeline}"
      )
    end

    if failed != [] do
      flunk(
        "#{length(failed)} of #{length(checks)} checkpoints failed:\n" <>
          Enum.map_join(failed, "\n", &elem(&1, 0))
      )
    end
  end

  defp fmt(ms) when is_integer(ms) do
    ms
    |> DateTime.from_unix!(:millisecond)
    |> DateTime.shift_zone!(@tz)
    |> Calendar.strftime("%Y-%m-%d %a %H:%M %Z")
  end

  defp excerpt(prompt), do: prompt |> String.slice(0, 600) |> inspect()

  defp api(org, rest), do: "/dashboard/api/v1/orgs/#{org.slug}#{rest}"
  defp data(%{"data" => data}), do: data
end
