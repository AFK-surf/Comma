defmodule BridgeForTeams.TriageEngineAcceptanceTest do
  require SystemsRuntime.Proc

  @moduledoc """
  Native Triage intake and Worker completion against a local project fixture.

  ClickHouse reads use an in-BEAM corpus. Ordinary assignment makes no model
  request. Scheduled evaluation uses a deterministic provider. Admission, trailing debounce, fences, PostgreSQL
  project context, identity projection, ledger and replay use production code.
  Ordinary intake uses its domain-owned internal Worker and leaves participation pending.

  The fixture includes twelve meetings, three project members and scoped Worker
  identities. Authorized meeting links and contact details remain in the frozen
  context. Credential values still fail the privacy check before evaluation.

  Selected cases create a canonical Task and submit a scripted Worker completion
  through the real provider APIs. Worker delivery uses no_wake, so it cannot call
  a model. Context settles through the result participant before later retrieval
  or scheduled reminder checks. Scheduled rechecks retain their own contract.
  """

  use BridgeForTeams.DataCase, async: false
  use SalixStore.QueueCase, queues: [:triage_product_effects]

  alias BridgeForTeams.Meetings
  alias BridgeForTeams.TriageEngineFixture, as: Fixture
  alias BridgeForTeams.TriageEngineLiveHarness, as: Harness
  alias SalixIM.{ProviderReceipts, Triage}

  alias SalixIM.Triage.{
    AuditSink,
    Bucketing,
    ClickHousePatrol,
    IdentityContract,
    Ledger,
    ProductEffectWorker,
    RunFence
  }

  alias SalixStore.{CasRecord, Ids, Repo, TriagePatrolScanState, TriageProductRuntime, ULID}

  defmodule StubProvider do
    def complete(_messages, _tools, _opts),
      do: raise("ordinary intake must not call a selection model")
  end

  defmodule SilenceIntakeGate do
    @behaviour SalixIM.Ports.TriageIntakeGate

    @impl true
    def evaluate(snapshot, identity, _opts) do
      owner = SystemsRuntime.fetch_env!(:bridge_for_teams_core, :triage_acceptance_owner)
      SystemsRuntime.Proc.send(owner, {:intake_gate_called, snapshot, identity})

      {:silence, "no_actionable_request",
       "Stage-1 intake gate classified ambient chatter with no actionable request (silence_bp=9600, confidence_bp=9200).",
       %{"provider" => "typesafe", "model" => "jev-1.13.0"}}
    end
  end

  defmodule FullCmftStub do
    def resolve_cmft_project(group_id) do
      {:ok, {:cmft, %{salix_group_id: group_id, cmft_workspace_mode: "full"}}}
    end
  end

  defmodule CrashingIntakeGate do
    @behaviour SalixIM.Ports.TriageIntakeGate

    @impl true
    def evaluate(_snapshot, _identity, _opts), do: raise("transient gate outage")
  end

  defmodule BlockingIntakeGate do
    @behaviour SalixIM.Ports.TriageIntakeGate

    @impl true
    def evaluate(_snapshot, _identity, _opts) do
      tracker = SystemsRuntime.fetch_env!(:bridge_for_teams_core, :triage_blocking_gate_tracker)
      worker = SystemsRuntime.Proc.self()
      Agent.update(tracker, fn workers -> workers ++ [worker] end)

      SystemsRuntime.Proc.receive do
        :release_blocking_gate ->
          {:silence, "no_actionable_request", "Released by concurrency cap test.",
           %{"provider" => "typesafe", "model" => "jev-1.13.0"}}
      end
    end
  end

  defmodule RecordingAdjacentContextGate do
    @behaviour SalixIM.Ports.TriageIntakeGate

    @impl true
    def evaluate(snapshot, _identity, _opts) do
      collector =
        SystemsRuntime.fetch_env!(:bridge_for_teams_core, :triage_adjacent_context_collector)

      Agent.update(collector, fn calls -> calls ++ [snapshot] end)

      {:silence, "no_actionable_request", "Recorded adjacent channel context.",
       %{"provider" => "typesafe", "model" => "jev-1.13.0"}}
    end
  end

  defmodule NoWakeWorkerDelivery do
    def notify_conversation(agent, source),
      do: SalixIM.TestSupport.ConversationDelivery.notify(__MODULE__, agent, source)

    def deliver(agent, payload, opts) do
      owner = SystemsRuntime.fetch_env!(:bridge_for_teams_core, :triage_acceptance_owner)
      SystemsRuntime.Proc.send(owner, {:worker_command, agent, payload})

      SystemsRuntime.Proc.send(
        owner,
        {:worker_delivery, agent}
      )

      SalixAgent.deliver(agent, payload, Keyword.put(opts, :no_wake, true))
    end
  end

  # The provider checks that later evidence reaches the actual request.
  # Ordinary intake assigns a Worker. Scheduled rechecks retain their decision contract.
  defmodule LaterEvidenceProvider do
    import ExUnit.Assertions

    def complete(messages, tools, opts) do
      payload =
        Jason.encode!(%{"messages" => messages, "model" => opts["model"], "tools" => tools})

      :ok = opts[:before_send].(payload)
      assert payload =~ Map.get(opts, "expected_evidence", "恢复仍未确认，下一步检查公网探测")
      SystemsRuntime.Proc.send(opts["test_pid"], {:stub_provider_called, tools})

      schema = opts["response_format"]["schema"]

      if get_in(schema, ["properties", "communication", "properties", "reason", "enum"]) ==
           ["worker_pending"] do
        snapshot =
          messages |> Enum.find(&(&1.role == "user")) |> Map.fetch!(:content) |> Jason.decode!()

        source = snapshot["slack_context"]["decision_target"]["source_ref"]
        {:final, Jason.encode!(Harness.assignment_decision(schema, [source]))}
      else
        product_decision(messages, opts)
      end
    end

    defp product_decision(messages, opts) do
      silence =
        case opts["response_format"]["schema"]["properties"]["communication"] do
          %{"anyOf" => variants} ->
            Enum.find(variants, &(get_in(&1, ["properties", "kind", "enum"]) == ["silence"]))

          %{} = direct ->
            direct
        end

      snapshot =
        messages |> Enum.find(&(&1.role == "user")) |> Map.fetch!(:content) |> Jason.decode!()

      source = List.last(snapshot["slack_context"]["messages"])["source_ref"]
      assert source in silence["properties"]["source_refs"]["items"]["enum"]

      reason =
        silence
        |> get_in(["properties", "reason", "enum"])
        |> List.wrap()
        |> List.first()
        |> Kernel.||("no_actionable_request")

      {:final,
       Jason.encode!(%{
         "schema" => "comma.triage-product-decision.v2",
         "communication" => %{
           "kind" => "silence",
           "reason" => reason,
           "source_refs" => [source]
         },
         "companion_reaction" => nil,
         "context_candidates" => [],
         "delegations" => [],
         "identity_interpretation" => %{"topic" => "none", "referenced_principal_refs" => []}
       })}
    end
  end

  setup context do
    SalixStore.S3.Fake.reset()
    unless SystemsRuntime.Proc.whereis(Ids), do: start_supervised!(Ids)

    :ok = Fixture.install_clickhouse_reader!(SystemsRuntime.Proc.self())

    authority = Fixture.seed_authority!()
    project = Fixture.seed_project!(authority)
    Harness.seed_worker!(authority, project)
    Fixture.seed_meetings!(authority["group_id"])

    if context[:worker_context_completion] || context[:worker_effect],
      do: install_no_wake_worker_delivery!()

    %{authority: authority, project: project}
  end

  @tag :worker_effect
  test "one mirrored CH row drives the Runtime and assigns a Worker without a Slack write", ctx do
    %{authority: authority, project: project} = ctx

    namespace = "triage-ch-row-acceptance-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    server = start_engine!(namespace, debounce_ms: 100)

    # The deployment's review Runtime, which the patrol admits to: the test node runs none of its own.
    start_supervised!(
      {Triage.Runtime,
       name: Salix.Bindings.TriageReviewRuntime,
       mode: :review,
       namespace: SalixStore.TriageKeys.default_namespace()}
    )

    Fixture.put_thread([
      Fixture.mirrored_message(Fixture.root_ts(), "U_LIN", "谁在跟进 Atlas 登录事故？")
    ])

    assert {:ok, scan_state} =
             TriagePatrolScanState.initial(%{
               "ingest_at" => "2026-09-01T00:00:00.000Z",
               "message_ts_us" => 0,
               "version" => 0
             })

    assert {:ok, %{created: 1, settled: 1, ineligible: 0, has_more?: false}} =
             ClickHousePatrol.scan(authority, scan_state,
               reader: Fixture.ClickHouseReader,
               cursor_revision: 7,
               limit: 50,
               authority_verifier: fn current -> if current == authority, do: :ok end
             )

    {:ok, message_ts_us} =
      SalixIM.SlackMessageMirror.Row.slack_ts_micros(Fixture.root_ts())

    event_id = clickhouse_event_id(authority, message_ts_us)
    assert {:ok, receipt} = ProviderReceipts.fetch_slack(authority["connect_id"], event_id)
    assert receipt["schema"] == "comma.slack-triage-event-receipt.v3"
    assert receipt["triage_event"]["source_mode"] == "clickhouse_etl"
    assert {:ok, :accepted} = Triage.Runtime.accept_current(server, authority, receipt)

    run = Fixture.await_run!(server)
    assert run["authoritative"] == true
    assert run["status"] == "evaluated"
    Harness.assert_worker_assignment!(run)

    assert %{rows: [[payload]]} =
             Repo.query!(
               "SELECT payload FROM triage_product_obligations WHERE run_id = $1",
               [run["run_id"]]
             )

    assert payload["ordinary_worker_assignment"] == true
    assert SalixIM.Triage.ProductObligation.valid?(payload)
    assert {:ok, ^run} = Triage.replay(server, run["run_id"])

    assert {:ok, %{claimed: claimed, applied: applied, failed: 0}} =
             ProductEffectWorker.process_once(
               adapter: AuditSink,
               holder: "triage-ch-row-acceptance",
               batch_size: 50
             )

    assert claimed >= 1
    assert applied == claimed

    assert {:ok, [outcome]} = TriageProductRuntime.recent_outcomes(project.id)
    assert outcome.state == :applied
    assert outcome.result["adapter"] == "audit_sink"
    assert outcome.result["external_writes"] == 0
    assert outcome.result["communication"]["status"] == "recorded"
    assert outcome.result["communication"]["reason"] == "worker_pending"
    assert [%{"status" => "created"}] = outcome.result["metadata"]["delegations"]
    refute_received {:slack_reply_posted, _}

    # Freeze reads channel context once; per-thread task admission checks the
    # target thread twice around preparation without competing for channel budget.
    assert Fixture.collected_source_reads() |> Enum.map(&elem(&1, 0)) == [
             "clickhouse.tail",
             "clickhouse.list_changes",
             "clickhouse.latest_states",
             "clickhouse.channel_current",
             "clickhouse.thread_current",
             "clickhouse.thread_current"
           ]
  end

  test "a fresh runtime recovers a pending channel batch and rejects the old timer", ctx do
    namespace = "triage-channel-restart-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    original = start_engine!(namespace, debounce_ms: 1_000)
    text = "Atlas follow-up needs a current owner"
    Fixture.put_thread([Fixture.mirrored_message(Fixture.root_ts(), "U_LIN", text)])
    receipt = Fixture.admit_root!(original, ctx.authority, "Ev-channel-restart", text)
    :ok = :sys.suspend(original)
    on_exit(fn -> if SystemsRuntime.Proc.alive?(original), do: :sys.resume(original) end)

    recovered = start_engine!(namespace, debounce_ms: 50)

    start_supervised!(
      {SalixIM.Triage.ReceiptRecovery,
       name: nil,
       runtime: recovered,
       interval_ms: 5,
       full_ring_idle_ms: 50,
       held_poll_ms: 5,
       lease_key:
         "ctl/test/triage-channel-restart/#{SystemsRuntime.Proc.unique_integer([:positive])}",
       lease_ttl_ms: 1_000},
      id: SystemsRuntime.Proc.make_ref()
    )

    run = Fixture.await_run!(recovered)
    assert run["status"] == "evaluated"
    assert run["evaluator"]["request_count"] == 0
    assert Bucketing.load!(namespace, Bucketing.scope_key(receipt))["sealed_generations"] == []
    :ok = :sys.resume(original)
    assert {:ok, ^run} = Triage.replay(original, run["run_id"])
    refute_receive {:stub_provider_called, _tools}, 1_100
    assert Triage.ledger_records(original) == [run]
  end

  for credential <- [
        "OPENAI_API_KEY = opaque-fixture-secret",
        "api_key: `opaque-fixture-secret`",
        "`OPENAI_API_KEY` = `opaque-fixture-secret`"
      ] do
    @tag :credential_terminology
    test "credential material #{credential} is rejected before the model is called", ctx do
      server =
        start_engine!("triage-credential-#{SystemsRuntime.Proc.unique_integer([:positive])}",
          debounce_ms: 20
        )

      text = "Atlas 登录还是失败，帮忙看一下？ #{unquote(credential)}"
      Fixture.put_thread([Fixture.mirrored_message(Fixture.root_ts(), "U_LIN", text)])
      Fixture.admit_root!(server, ctx.authority, "Ev-credential", text)

      run = Fixture.await_run!(server)
      assert run["status"] == "failed"
      assert run["decision"]["reason"] == "identity_projection_privacy_rejected"
      assert run["evaluator"] == %{}
      refute_received {:stub_provider_called, _tools}
    end
  end

  test "settles one authoritative evaluated run over a realistic project and replays it", ctx do
    %{authority: authority, project: project} = ctx

    # The bounded meeting source answers for a twelve-meeting group inside its
    # own deadline; anything else surfaces as `:triage_meeting_source_*` here
    # and the freeze below would never see a fact at all.
    assert {:ok, meetings} = Meetings.list_triage_meetings(project, limit: 25)
    assert length(meetings) == 12

    namespace = "triage-acceptance-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    server = start_engine!(namespace)

    Fixture.put_thread(unanswered_thread(authority))

    first = Fixture.admit_root!(server, authority, "Ev-acceptance-1", "Atlas 登录事故还需要确认处理人")

    second =
      Fixture.admit_reply!(server, authority, "Ev-acceptance-2", ts(2), "我记得周会里讨论过这件事")

    third =
      Fixture.admit_reply!(
        server,
        authority,
        "Ev-acceptance-3",
        ts(3),
        "谁在跟进 Atlas 登录事故？"
      )

    refute third["triage_event"]["fast_path"]
    refute first["triage_event"]["fast_path"]
    refute second["triage_event"]["fast_path"]

    run = Fixture.await_run!(server)

    ## 1. One valid authoritative terminal, with the expected status/decision.

    assert run["authoritative"] == true
    assert run["status"] == "evaluated"
    Harness.assert_worker_assignment!(run)

    assert [decision_source_ref] =
             hd(run["decision"]["delegations"])["source_refs"]

    # All three receipts reached the one run. The ledger projection replaces raw
    # receipt refs with stable per-run ordinals, so membership is asserted as the
    # ordered projection.
    assert run["input_receipt_refs"] ==
             ["receipt://run/r001", "receipt://run/r002", "receipt://run/r003"]

    fence = load_fence!(namespace, scope(authority), run["generation"])
    assert RunFence.valid_terminal?(fence["terminal"])
    assert fence["terminal"]["status"] == "evaluated"
    assert fence["terminal"]["decision"] == run["decision"]
    assert ULID.valid?(fence["terminal"]["terminal_id"])

    # The sealed generation the run was cut from is durable and closed.
    assert {:ok, bucket} = Bucketing.load(namespace, scope(authority))
    assert bucket["open_receipts"] == []
    assert bucket["sealed_generations"] == []

    assert {:ok, %{"receipts" => sealed}} =
             Bucketing.load_sealed_generation(
               namespace,
               bucket["bucket_scope"],
               run["generation"]
             )

    assert Enum.map(sealed, & &1["receipt_ref"]) ==
             Enum.map([first, second, third], & &1["receipt_ref"])

    ## 2. Ledger fetch, listing, and offline replay all agree on the same run.

    assert {:ok, ^run} = Ledger.fetch(namespace, run["run_id"])
    assert {:ok, ^run} = Triage.replay(server, run["run_id"])
    assert {:ok, listed} = Ledger.list(namespace)
    assert Enum.filter(listed, &(&1["run_id"] == run["run_id"])) == [run]

    # A fresh runtime reads the same durable record with no local state.
    fresh = start_engine!(namespace)
    assert Triage.ledger_records(fresh) == [run]
    assert {:ok, ^run} = Triage.replay(fresh, run["run_id"])

    ## 3. Ordinary intake skips unused enrichment (meetings, trajectory,
    ##    sourced context) while preserving project, members, Worker, and
    ##    any bounded retained context.

    raw_memory = raw_product_memory!(fence)

    assert Enum.map(raw_memory["facts"], & &1["kind"]) == ["available_investigation_worker"]
    assert Enum.filter(raw_memory["source_refs"], &String.starts_with?(&1, "meeting://")) == []

    ## 4. The B3 agreement: the freeze's own memory source_refs match what
    ##    the verifier rebuilds from the facts.

    assert raw_memory["source_refs"] ==
             IdentityContract.raw_memory_source_refs(
               get_in(raw_memory, ["project", "source_ref"]),
               Enum.map(raw_memory["members"], & &1["source_ref"]),
               raw_memory["facts"]
             )

    assert IdentityContract.valid_raw_memory?(raw_memory, %{"project_status" => "active"})
    assert length(raw_memory["members"]) == 3

    projected_memory = get_in(run, ["input_snapshot", "snapshot", "team_project_memory"])
    assert length(projected_memory["members"]) == 3
    assert Enum.map(projected_memory["facts"], & &1["kind"]) == ["available_investigation_worker"]

    ## 5. Zero external effects.

    # The only Slack method this whole chain reached is the authorized read.
    assert Fixture.collected_source_reads() |> Enum.map(&elem(&1, 0)) == [
             "clickhouse.channel_current"
           ]

    assert Fixture.collected_slack_calls() == ["api/emoji.list"]

    # Ordinary assignment reaches no model or tool dispatch.
    assert run["evaluator"]["request_count"] == 0

    # The product projection publishes durable obligations only after the
    # authoritative fence commits. The evaluator itself performs no effect.
    artifact = run["evaluator"]["review_artifact"]
    assert artifact["delivery_mode"] == "authoritative_obligations"
    assert artifact["executed_actions"] == []
    assert artifact["communication"]["source_refs"] == []
    assert hd(artifact["delegations"])["source_refs"] == [decision_source_ref]

    assert artifact["readback"] == %{
             "status" => "authoritative_obligations_pending",
             "slack_writes" => 0,
             "worker_starts" => 0,
             "context_writes" => 0
           }

    # No agent worker was ever claimed or started for this run's Router. The
    # agent id is minted per test, so this is a statement about THIS run rather
    # than about whatever else the suite left running.
    refute SalixAgent.Fleet.running?(authority["inbound_agent_id"])

    # And nothing keeps happening after the terminal settles.
    SystemsRuntime.Proc.sleep(200)
    assert Fixture.collected_source_reads() == []
    assert Triage.ledger_records(server) == [run]
  end

  test "non-intake evaluator run freezes authorized meeting facts and resolves member owner aliases",
       ctx do
    %{authority: authority, project: project} = ctx

    assert {:ok, meetings} = Meetings.list_triage_meetings(project, limit: 25)
    assert length(meetings) == 12

    namespace = "triage-non-intake-meetings-#{SystemsRuntime.Proc.unique_integer([:positive])}"

    server =
      start_engine!(
        namespace,
        [debounce_ms: 20],
        LaterEvidenceProvider,
        %{"expected_evidence" => hd(Fixture.raw_meeting_literals())}
      )

    other_directed_text = "<@U_PENG> 谁在跟进 Atlas 登录事故？"

    Fixture.put_thread([
      Fixture.mirrored_message(Fixture.root_ts(), "U_LIN", "Atlas 登录事故还需要确认处理人"),
      Fixture.mirrored_message(ts(2), "U_LIN", other_directed_text)
    ])

    Fixture.admit_reply!(server, authority, "Ev-other-directed", ts(2), other_directed_text)

    run = Fixture.await_run!(server)
    assert run["authoritative"] == true
    assert run["status"] == "evaluated"
    assert run["evaluator"]["request_count"] == 1
    assert_received {:stub_provider_called, _tools}

    fence = load_fence!(namespace, scope(authority), run["generation"])
    projected_bytes = run["input_snapshot"]["canonical_snapshot_bytes"]
    ledger_bytes = Jason.encode!(run)
    raw_memory = raw_product_memory!(fence)
    raw_memory_text = Enum.map_join(raw_memory["facts"], "\n", & &1["text"])

    assert raw_memory_text =~ Fixture.raw_meeting_url()
    assert raw_memory_text =~ Fixture.raw_meeting_path()
    assert Enum.any?(raw_memory["facts"], &(&1["text"] =~ Fixture.raw_meeting_email()))

    for literal <- Fixture.raw_meeting_literals() do
      assert projected_bytes =~ literal
      assert ledger_bytes =~ literal
    end

    assert raw_memory["source_refs"] ==
             IdentityContract.raw_memory_source_refs(
               get_in(raw_memory, ["project", "source_ref"]),
               Enum.map(raw_memory["members"], & &1["source_ref"]),
               raw_memory["facts"]
             )

    assert IdentityContract.valid_raw_memory?(raw_memory, %{"project_status" => "active"})

    projected_memory = get_in(run, ["input_snapshot", "snapshot", "team_project_memory"])
    member_refs = Enum.map(projected_memory["members"], & &1["entity_ref"])
    assert length(member_refs) == 3

    owner_refs =
      projected_memory["facts"]
      |> Enum.map(& &1["owner_ref"])
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    assert length(owner_refs) == 3
    assert Enum.all?(owner_refs, &(&1 in member_refs))

    meeting_refs = Enum.filter(raw_memory["source_refs"], &String.starts_with?(&1, "meeting://"))
    assert length(meeting_refs) == 6
    assert Enum.uniq(meeting_refs) == meeting_refs
  end

  @tag :worker_context_completion
  test "ordinary intake preserves retained follow-up context for Worker read_context and follow-up updates",
       %{authority: authority, project: project} do
    first_namespace = "intake-follow-up-create-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    first = start_engine!(first_namespace, debounce_ms: 20)

    first_text = "明天提醒我跟进 Atlas 登录事故"
    Fixture.put_thread([Fixture.mirrored_message(Fixture.root_ts(), "U_LIN", first_text)])
    Fixture.admit_root!(first, authority, "Ev-followup-create", first_text)
    first_run = Fixture.await_run!(first)

    complete_worker_context!(first_namespace, first_run, authority, %{
      "kind" => "follow_up",
      "subject" => "Atlas 登录事故跟进",
      "value" => "明天跟进 Atlas 登录事故",
      "confidence" => "explicit",
      "recheck_after_hours" => 12,
      "follow_up_basis" => "reminder_confirmed"
    })

    assert {:ok, [created]} = TriageProductRuntime.list_context(project.id)
    assert created.state == :active
    original_schedule_id = created.payload["schedule_id"]
    assert is_binary(original_schedule_id) and original_schedule_id != ""
    context_ref = "triage-context://" <> created.entry_id

    second_namespace =
      "intake-follow-up-update-#{SystemsRuntime.Proc.unique_integer([:positive])}"

    second = start_engine!(second_namespace, debounce_ms: 20)

    second_text = "Atlas 登录事故改为后天再跟进"

    Fixture.put_thread([
      Fixture.mirrored_message(Fixture.root_ts(), "U_LIN", first_text),
      Fixture.mirrored_message(ts(2), "U_LIN", second_text)
    ])

    Fixture.admit_reply!(second, authority, "Ev-followup-update", ts(2), second_text)
    second_run = Fixture.await_run!(second)

    second_fence = load_fence!(second_namespace, scope(authority), second_run["generation"])
    second_raw_memory = raw_product_memory!(second_fence)

    assert Enum.filter(second_raw_memory["source_refs"], &String.starts_with?(&1, "meeting://")) ==
             []

    assert Enum.any?(second_raw_memory["facts"], fn fact ->
             fact["kind"] == "retained_follow_up" and fact["source_ref"] == context_ref
           end)

    entries =
      complete_worker_context!(second_namespace, second_run, authority, fn read_entries ->
        assert Enum.any?(read_entries, &(&1["source_ref"] == context_ref))

        [
          %{
            "kind" => "follow_up",
            "subject" => "Atlas 登录事故跟进",
            "value" => "后天跟进 Atlas 登录事故",
            "confidence" => "explicit",
            "recheck_after_hours" => 48,
            "follow_up_action" => "update",
            "follow_up_ref" => context_ref,
            "follow_up_basis" => "reminder_confirmed"
          }
        ]
      end)

    assert Enum.any?(entries, &(&1["source_ref"] == context_ref))

    assert {:ok, [updated]} = TriageProductRuntime.list_context(project.id)
    assert updated.entry_id == created.entry_id
    assert updated.state == :active
    assert updated.payload["schedule_id"] == original_schedule_id
    assert updated.payload["value"] == "后天跟进 Atlas 登录事故"
  end

  @tag :worker_context_completion
  test "two scheduled reminders for one message settle without losing either occurrence", ctx do
    %{authority: authority, project: project} = ctx

    first_namespace = "reminder-confirm-#{SystemsRuntime.Proc.unique_integer([:positive])}"

    first =
      start_engine!(
        first_namespace,
        [debounce_ms: 20],
        LaterEvidenceProvider,
        %{"expected_evidence" => "好"}
      )

    # The Worker decision is a fixture. This test proves that the accepted
    # reminder's next occurrence reaches the model-input boundary.
    Fixture.put_thread([Fixture.mirrored_message(Fixture.root_ts(), "U_LIN", "好")])
    Fixture.admit_root!(first, authority, "Ev-reminder-confirm", "好")
    first_run = Fixture.await_run!(first)

    complete_worker_context!(
      first_namespace,
      first_run,
      authority,
      for {subject, value} <- [{"Weekly report", "提醒发送周报"}, {"Expense report", "提醒提交报销"}] do
        %{
          "kind" => "follow_up",
          "subject" => subject,
          "value" => value,
          "confidence" => "explicit",
          "recheck_after_hours" => 12,
          "follow_up_basis" => "reminder_confirmed"
        }
      end
    )

    assert {:ok, [_, _] = entries} = TriageProductRuntime.list_context(project.id)
    assert Enum.all?(entries, &(&1.state == :active))
    assert {:ok, []} = TriageProductRuntime.list_active_context(project.id, query: "好")

    second =
      start_engine!(
        "reminder-due-#{SystemsRuntime.Proc.unique_integer([:positive])}",
        [debounce_ms: 1_000, evaluation_timeout_ms: 10_000],
        LaterEvidenceProvider,
        %{"expected_evidence" => "triggered the current scheduled recheck"}
      )

    message = %{
      "workspace_id" => authority["workspace_id"],
      "channel_id" => authority["approved_channel_id"],
      "root_thread_ts" => Fixture.root_ts(),
      "message_ts" => Fixture.root_ts(),
      "actor_id" => "U_LIN",
      "actor_kind" => "human",
      "text" => "好"
    }

    event_ids =
      for entry <- entries do
        due_ms = DateTime.to_unix(entry.next_check_at, :millisecond)

        occurrence = %{
          "entry_id" => entry.entry_id,
          "schedule_id" => entry.payload["schedule_id"],
          "scheduled_for_ms" => due_ms
        }

        assert {:ok, :rescheduled} =
                 TriageProductRuntime.admit_follow_up_wakeup(
                   entry.entry_id,
                   entry.payload["authority_generation"],
                   occurrence["schedule_id"],
                   due_ms,
                   fn ->
                     {:ok, _, receipt} =
                       ProviderReceipts.record_slack_triage_recheck(
                         authority,
                         message,
                         occurrence
                       )

                     assert {:ok, :accepted} = Triage.accept_current(second, authority, receipt)

                     SystemsRuntime.Proc.send(
                       SystemsRuntime.Proc.self(),
                       {:accepted_recheck, receipt["event_id"]}
                     )

                     {:ok, receipt["event_id"]}
                   end
                 )

        assert_received {:accepted_recheck, event_id}
        event_id
      end

    run = Fixture.await_run!(second)
    assert run["status"] == "evaluated"
    assert run["input_snapshot"]["canonical_snapshot_bytes"] =~ "提醒发送周报"

    assert [[obligation]] =
             Repo.query!("SELECT payload FROM triage_product_obligations WHERE run_id = $1", [
               run["run_id"]
             ]).rows

    assert Enum.sort(obligation["recheck_context_refs"]) ==
             Enum.sort(Enum.map(entries, &("triage-context://" <> &1.entry_id)))

    assert Enum.sort(obligation["recheck_event_ids"]) == Enum.sort(event_ids)
    assert obligation["target_cutoff"] == %{"event_message_timestamps" => [Fixture.root_ts()]}
    assert SalixIM.Triage.ProductObligation.valid?(obligation)

    assert run["input_snapshot"]["snapshot"]["identity_context"]["source_mode"] ==
             "scheduled_recheck"

    assert run["decision"]["delegations"] == []
    assert run["decision"]["communication"]["reason"] == "no_actionable_request"
    assert RunFence.valid_model_proof?(run["evaluator"])
    assert {:ok, ^run} = Triage.replay(second, run["run_id"])
  end

  @tag :triage_continuous
  # Staging shape: the decision target itself names the Bearer scheme.
  test "a Bearer span in the decision target is withheld and the run proceeds", ctx do
    %{authority: authority} = ctx
    namespace = "triage-bearer-target-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    server = start_engine!(namespace, [debounce_ms: 20], StubProvider)
    text = "请 review PR #2642，接入要求 Bearer Token，且仅公开只读工具"
    Fixture.put_thread([Fixture.mirrored_message(Fixture.root_ts(), "U_LIN", text)])
    receipt = Fixture.admit_root!(server, authority, "Ev-bearer-target", text)

    assert receipt["triage_event"]["text"] ==
             "请 review PR #2642，接入要求 [Bearer-credential withheld]"

    run = Fixture.await_run!(server)
    assert run["status"] == "evaluated", inspect(Map.take(run, ~w(status decision)))
    Harness.assert_worker_assignment!(run)

    fence = load_fence!(namespace, scope(authority), run["generation"])
    projection = fence["identity_observation"]["private_projection"]
    assert {:ok, recomputed} = IdentityContract.recompute_projected_context(projection)

    assert [%{"text" => target}] =
             recomputed.projected_context["slack_context"]["messages"]

    assert target =~ "[Bearer-credential withheld]"
    refute Jason.encode!(fence) =~ "Token，且仅公开只读工具"
    refute Jason.encode!(run) =~ "Token，且仅公开只读工具"
    assert {:ok, ^run} = Triage.replay(server, run["run_id"])
  end

  for {bearer, secret} <- [
        {"接入要求：Bearer Token，且仅公开只读工具", "Token，且仅公开只读工具"},
        {"临时凭据 Bearer QUJDREVGRw 已过期", "QUJDREVGRw"}
      ] do
  end

  # BRI-1659: the addressed bot remains an explicit principal in the context
  # handed to the Worker. Intake does not make the participation decision.
  test "an agent that @-mentions this bot reaches Worker assignment with its principal identity",
       ctx do
    %{authority: authority} = ctx

    namespace = "triage-acceptance-agent-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    # The ambient root opens its own channel bucket. Keep that bucket open for
    # the test so only the immediate mention bucket can settle a run.
    server = start_engine!(namespace, debounce_ms: 60_000, max_wait_ms: 120_000)

    Fixture.put_thread([
      Fixture.mirrored_message(Fixture.root_ts(), "U_LIN", "Atlas 登录事故还需要确认处理人"),
      # Context, not a trigger: this line ends in a question mark and is still
      # not allowed to arm anything by itself.
      Fixture.mirrored_agent_message(ts(2), "U_REVIEWER", "静态检查发现两个可疑改动，要我贴出来吗？"),
      Fixture.mirrored_agent_message(
        ts(3),
        "U_REVIEWER",
        "<@#{authority["bot_user_id"]}> 谁在跟进 Atlas 登录事故？"
      )
    ])

    root = Fixture.admit_root!(server, authority, "Ev-agent-1", "Atlas 登录事故还需要确认处理人")

    addressed =
      Fixture.admit_reply!(
        server,
        authority,
        "Ev-agent-3",
        ts(3),
        "<@#{authority["bot_user_id"]}> 谁在跟进 Atlas 登录事故？",
        actor_id: "U_REVIEWER",
        actor_kind: "agent",
        event_type: "app_mention"
      )

    # The unaddressed agent message is CH context only. The addressed agent
    # message is the one CH row allowed to trigger this bucket.
    refute root["triage_event"]["fast_path"]
    assert addressed["triage_event"]["fast_path"]
    assert addressed["triage_event"]["actor_kind"] == "agent"
    assert addressed["triage_event"]["source_mode"] == "clickhouse_etl"

    run = Fixture.await_run!(server)

    assert run["authoritative"] == true
    assert run["status"] == "evaluated"
    Harness.assert_worker_assignment!(run)
    assert [] == Bucketing.load!(namespace, Bucketing.scope_key(root))["open_receipts"]

    assert %Postgrex.Result{rows: [[0]]} =
             Repo.query!(
               "SELECT count(*) FROM triage_companion_reaction_obligations WHERE run_id = $1",
               [run["run_id"]]
             )

    # The ambient root and directed agent reply share the same thread bucket,
    # so the explicit mention seals both receipts together in one run.
    assert run["input_receipt_refs"] == ["receipt://run/r001", "receipt://run/r002"]
    context_messages = run["input_snapshot"]["snapshot"]["slack_context"]["messages"]
    assert length(context_messages) == 3
    assert Enum.at(context_messages, 1)["text"] == "静态检查发现两个可疑改动，要我贴出来吗？"

    # The freeze registered the peer bot as a principal — projected under the
    # `@agent:` alias namespace, carrying its bot_profile display name. The
    # Worker can use this identity when deciding whether to participate.
    identity = run["input_snapshot"]["snapshot"]["identity_context"]

    peer =
      Enum.find(identity["observed_principals"], &(&1["relation_to_self"] == "other"))

    assert peer["kind"] == "agent"
    assert peer["evidence_tier"] == "thread_authorship"
    assert hd(peer["display_aliases"]) =~ ~r{\A@agent:p\d+\z}
    assert "codex-review" in peer["display_aliases"]

    assert run["decision"]["identity_interpretation"] == %{
             "topic" => "none",
             "referenced_principal_refs" => []
           }

    # Review mode still has zero egress, so no agent round was ever spent.
    assert run["evaluator"]["review_artifact"]["executed_actions"] == []
    refute SalixAgent.Fleet.running?(authority["inbound_agent_id"])
  end

  defp install_no_wake_worker_delivery! do
    previous = SystemsRuntime.fetch_env(:salix_im, :agent_delivery_mod)
    SystemsRuntime.put_env(:salix_im, :agent_delivery_mod, NoWakeWorkerDelivery)

    on_exit(fn ->
      SalixIM.TestSupport.Fleet.stop_all!()
      SalixAgent.TestSupport.stop_all_agents()

      case previous do
        {:ok, value} -> SystemsRuntime.put_env(:salix_im, :agent_delivery_mod, value)
        :error -> SystemsRuntime.delete_env(:salix_im, :agent_delivery_mod)
      end
    end)
  end

  # Use the same Task entry and completion APIs as the roster-selection case.
  # The scripted Worker never calls a model. Context settles through its real
  # result participant before the next intake or scheduled recheck starts.
  defp complete_worker_context!(namespace, run, authority, candidate) do
    assert run["status"] == "evaluated"
    Harness.assert_worker_assignment!(run)
    {:ok, [claim]} = Fixture.claim_round!(%{namespace: namespace, run: run}, "context-worker")

    claim_triage_route!(authority, claim.payload["target"])

    [delegation] = claim.payload["delegations"]
    request = "triage-delegation:#{claim.obligation_id}:0"
    assert {:ok, prepared} = BridgeForTeams.TriageDelegation.prepare(claim, delegation, request)
    assert {:ok, result} = BridgeForTeams.TriageDelegation.commit(prepared)
    worker_id = result["worker_agent_id"]
    task_id = result["conversation_id"]

    command =
      SystemsRuntime.Proc.receive do
        {:worker_command, ^worker_id,
         %{trusted_origin: %{"conversation_id" => ^task_id}} = command} ->
          command
      end

    tool_context = %{
      "session_id" => command.session_id,
      "acting" => SalixStore.ActingPerson.encode({:person, command.trusted_origin, nil})
    }

    call = fn tool, params ->
      SalixIM.Provider.call_api(worker_id, "internal", tool, %{
        "connect_id" => "internal",
        "params" => params,
        "tool_context" => tool_context
      })
    end

    assert {:ok, source} = call.("internal.triage.read_source", %{})
    assert {:ok, context} = call.("internal.triage.read_context", %{})

    refs =
      Enum.map(context["entries"], & &1["source_ref"]) ++
        [List.last(source["messages"])["source_ref"]]

    candidates =
      if is_function(candidate, 1),
        do: candidate.(context["entries"]),
        else: List.wrap(candidate)

    assert {:ok, %{"accepted" => true}} =
             call.("internal.triage.complete", %{
               "source_snapshot" => source["source_snapshot"],
               "decision" => %{
                 "kind" => "silence",
                 "reason" => "The evidence only changes retained context.",
                 "source_refs" => [],
                 "context_candidates" => Enum.map(candidates, &Map.put(&1, "source_refs", refs))
               }
             })

    assert true ==
             SalixAgent.LiveLlmTestSupport.eventually(fn ->
               case SalixIM.Conversations.get_group_conversation(authority["group_id"], task_id) do
                 {:ok, %{"status" => "ready_for_review"}} -> {:ok, true}
                 _ -> :retry
               end
             end)

    refute_received {:slack_reply_posted, _}
    context["entries"]
  end

  test "Stage-1 intake gate silences ambient chatter without creating a Worker Task or waking CMFT Router, and fails open on error",
       %{authority: authority, project: project} do
    previous_gate = SystemsRuntime.get_env(:salix_im, :triage_intake_gate)
    previous_cmft = SystemsRuntime.get_env(:bridge_for_teams_core, :triage_cmft_mod)

    on_exit(fn ->
      SystemsRuntime.put_env(:salix_im, :triage_intake_gate, previous_gate)

      if is_nil(previous_cmft),
        do: SystemsRuntime.delete_env(:bridge_for_teams_core, :triage_cmft_mod),
        else: SystemsRuntime.put_env(:bridge_for_teams_core, :triage_cmft_mod, previous_cmft)
    end)

    # 1. Ambient chatter silenced by Stage-1 gate: 0 Tasks created, 0 CMFT Router wakes, replay valid.
    SystemsRuntime.put_env(:salix_im, :triage_intake_gate, SilenceIntakeGate)
    SystemsRuntime.put_env(:bridge_for_teams_core, :triage_cmft_mod, FullCmftStub)
    namespace = "triage-gate-silence-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    server = start_engine!(namespace, debounce_ms: 50)
    Fixture.put_thread([Fixture.mirrored_message(Fixture.root_ts(), "U_LIN", "thanks everyone!")])
    _receipt = Fixture.admit_root!(server, authority, "Ev-gate-silence", "thanks everyone!")

    run = Fixture.await_run!(server)
    assert run["status"] == "evaluated"
    assert run["evaluator"]["schema"] == "comma.triage-intake-gate.v1"
    assert run["evaluator"]["request_count"] == 1
    assert run["model_request_count"] == 1
    assert run["model"] == "jev-1.13.0"
    assert {:ok, ^run} = Triage.replay(server, run["run_id"])
    assert_received {:intake_gate_called, gate_snapshot, gate_identity}
    assert gate_identity.agent_id == authority["inbound_agent_id"]

    # Confirm the real TriageContext snapshot carries actor_ref and FileAttachments catalogue map.
    [projected_msg] = get_in(gate_snapshot, ["slack_context", "messages"])
    assert is_binary(projected_msg["actor_ref"])

    assert %{"items" => [], "total_count" => 0, "truncated" => false} =
             projected_msg["file_attachments"]

    refute Map.has_key?(gate_snapshot["slack_context"], "channel_name")

    assert {:ok, %{claimed: claimed, applied: applied, failed: 0}} =
             ProductEffectWorker.process_once(
               adapter: AuditSink,
               holder: "triage-gate-silence",
               batch_size: 50
             )

    assert claimed >= 1
    assert applied == claimed

    assert {:ok, [outcome]} = TriageProductRuntime.recent_outcomes(project.id)
    assert outcome.state == :applied
    assert outcome.result["external_writes"] == 0
    assert outcome.result["communication"]["reason"] == "no_actionable_request"
    assert outcome.result["metadata"]["delegations"] == []
    refute_received {:worker_delivery, _}

    # 2. Gate crash fails open and hands off to the single CMFT Router on CMFT full swarms.
    SystemsRuntime.put_env(:salix_im, :triage_intake_gate, CrashingIntakeGate)
    namespace2 = "triage-gate-failopen-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    server2 = start_engine!(namespace2, debounce_ms: 50)
    text2 = "Did the staging deploy finish?"
    Fixture.put_thread([Fixture.mirrored_message(ts(10), "U_LIN", text2)])

    _receipt2 =
      Fixture.admit_root!(server2, authority, "Ev-gate-failopen", text2, root_ts: ts(10))

    run2 = Fixture.await_run!(server2)
    assert run2["status"] == "evaluated"
    assert run2["evaluator"]["schema"] == "comma.triage-worker-assignment.v1"
    assert {:ok, ^run2} = Triage.replay(server2, run2["run_id"])

    {:ok, [claim2]} = Fixture.claim_round!(%{namespace: namespace2, run: run2}, "cmft-failopen")
    [delegation2] = claim2.payload["delegations"]
    req2 = "triage-delegation:#{claim2.obligation_id}:0"
    assert {:ok, prepared2} = BridgeForTeams.TriageDelegation.prepare(claim2, delegation2, req2)
    assert is_map(prepared2.handoff)
    refute Map.has_key?(prepared2, :worker_agent_id)
  end

  test "Runtime caps concurrent evaluations and immediately resumes deferred scopes when a slot frees",
       %{authority: authority} do
    previous_gate = SystemsRuntime.get_env(:salix_im, :triage_intake_gate)

    previous_tracker =
      SystemsRuntime.get_env(:bridge_for_teams_core, :triage_blocking_gate_tracker)

    {:ok, tracker} = Agent.start_link(fn -> [] end)

    on_exit(fn ->
      if SystemsRuntime.Proc.alive?(tracker) do
        Enum.each(Agent.get(tracker, & &1), &SystemsRuntime.Proc.send(&1, :release_blocking_gate))
        Agent.stop(tracker)
      end

      SystemsRuntime.put_env(:salix_im, :triage_intake_gate, previous_gate)

      if is_nil(previous_tracker),
        do: SystemsRuntime.delete_env(:bridge_for_teams_core, :triage_blocking_gate_tracker),
        else:
          SystemsRuntime.put_env(
            :bridge_for_teams_core,
            :triage_blocking_gate_tracker,
            previous_tracker
          )
    end)

    SystemsRuntime.put_env(:salix_im, :triage_intake_gate, BlockingIntakeGate)
    SystemsRuntime.put_env(:bridge_for_teams_core, :triage_blocking_gate_tracker, tracker)

    namespace = "triage-concurrency-cap-#{SystemsRuntime.Proc.unique_integer([:positive])}"

    server =
      start_engine!(namespace,
        debounce_ms: 0,
        max_wait_ms: 1,
        max_concurrent_evaluations: 1,
        recovery_idle_ms: 60_000
      )

    root_a = ts(20)
    root_b = ts(21)
    directed_b = "<@#{authority["bot_user_id"]}> second concurrent thread"

    Fixture.put_thread([
      Fixture.mirrored_message(root_a, "U_LIN", "first concurrent thread"),
      Fixture.mirrored_agent_message(root_b, "U_REVIEWER", directed_b)
    ])

    _receipt_a =
      Fixture.admit_root!(server, authority, "Ev-cap-a", "first concurrent thread",
        root_ts: root_a
      )

    worker_a =
      SalixAgent.LiveLlmTestSupport.eventually(fn ->
        case Agent.get(tracker, & &1) do
          [pid] -> {:ok, pid}
          _ -> :retry
        end
      end)

    _receipt_b =
      Fixture.admit_root!(server, authority, "Ev-cap-b", directed_b,
        root_ts: root_b,
        actor_id: "U_REVIEWER",
        actor_kind: "agent",
        event_type: "app_mention"
      )

    scope_b = Fixture.scope(authority, root_b)

    gen_b =
      SalixAgent.LiveLlmTestSupport.eventually(fn ->
        with {:ok, %{"sealed_generations" => [%{"generation" => generation}]}} <-
               Bucketing.load(namespace, scope_b),
             state when state.deferred_concurrency? == true <- :sys.get_state(server, :infinity) do
          {:ok, generation}
        else
          _ -> :retry
        end
      end)

    state = :sys.get_state(server, :infinity)
    assert map_size(state.active) == 1
    assert Agent.get(tracker, & &1) == [worker_a]
    assert RunFence.generation_status(namespace, scope_b, gen_b) == :missing

    SystemsRuntime.Proc.send(worker_a, :release_blocking_gate)

    worker_b =
      SalixAgent.LiveLlmTestSupport.eventually(fn ->
        case Agent.get(tracker, & &1) do
          [^worker_a, pid] -> {:ok, pid}
          _ -> :retry
        end
      end)

    SystemsRuntime.Proc.send(worker_b, :release_blocking_gate)

    runs =
      SalixAgent.LiveLlmTestSupport.eventually(fn ->
        case Triage.ledger_records(server) do
          [_, _] = two -> {:ok, two}
          _ -> :retry
        end
      end)

    assert length(runs) == 2
    assert Enum.all?(runs, &(&1["status"] == "evaluated"))
    assert RunFence.generation_status(namespace, scope_b, gen_b) == :present
  end

  test "ambient ClickHouse threads bucket independently without swallowing while preserving adjacent channel context",
       %{authority: authority} do
    previous_gate = SystemsRuntime.get_env(:salix_im, :triage_intake_gate)

    previous_collector =
      SystemsRuntime.get_env(:bridge_for_teams_core, :triage_adjacent_context_collector)

    {:ok, gate_calls} = Agent.start_link(fn -> [] end)

    on_exit(fn ->
      if SystemsRuntime.Proc.alive?(gate_calls), do: Agent.stop(gate_calls)
      SystemsRuntime.put_env(:salix_im, :triage_intake_gate, previous_gate)

      if is_nil(previous_collector),
        do: SystemsRuntime.delete_env(:bridge_for_teams_core, :triage_adjacent_context_collector),
        else:
          SystemsRuntime.put_env(
            :bridge_for_teams_core,
            :triage_adjacent_context_collector,
            previous_collector
          )
    end)

    SystemsRuntime.put_env(:salix_im, :triage_intake_gate, RecordingAdjacentContextGate)
    SystemsRuntime.put_env(:bridge_for_teams_core, :triage_adjacent_context_collector, gate_calls)

    namespace = "triage-per-thread-context-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    server = start_engine!(namespace, debounce_ms: 20, max_wait_ms: 100)

    root_a = ts(30)
    root_b = ts(31)
    text_a = "谁在跟进 Atlas 登录事故？"
    text_b = "午饭吃啥"

    Fixture.put_thread([
      Fixture.mirrored_message(root_a, "U_LIN", text_a) |> Map.put("thread_ts", ""),
      Fixture.mirrored_message(root_b, "U_PENG", text_b) |> Map.put("thread_ts", "")
    ])

    receipt_a = Fixture.admit_root!(server, authority, "Ev-ctx-a", text_a, root_ts: root_a)
    receipt_b = Fixture.admit_root!(server, authority, "Ev-ctx-b", text_b, root_ts: root_b)

    scope_a = Fixture.scope(authority, root_a)
    scope_b = Fixture.scope(authority, root_b)
    assert Bucketing.scope_key(receipt_a) == scope_a
    assert Bucketing.scope_key(receipt_b) == scope_b
    refute scope_a == scope_b

    runs =
      SalixAgent.LiveLlmTestSupport.eventually(fn ->
        case Triage.ledger_records(server) do
          [_, _] = two -> {:ok, two}
          _ -> :retry
        end
      end)

    assert Enum.all?(runs, &(&1["status"] == "evaluated"))
    assert Enum.all?(runs, &match?({:ok, ^&1}, Triage.replay(server, &1["run_id"])))

    snapshots = Agent.get(gate_calls, & &1)
    assert length(snapshots) == 2

    target_texts =
      Enum.map(snapshots, fn snapshot ->
        ref = get_in(snapshot, ["slack_context", "decision_target", "source_ref"])

        msg =
          Enum.find(get_in(snapshot, ["slack_context", "messages"]), &(&1["source_ref"] == ref))

        msg["text"]
      end)

    assert Enum.sort(target_texts) == Enum.sort([text_a, text_b])

    # Every per-thread evaluation still sees the adjacent top-level channel message
    # with a distinct thread_ref so Stage-1 keeps full prior/after channel context.
    Enum.each(snapshots, fn snapshot ->
      messages = get_in(snapshot, ["slack_context", "messages"])
      assert Enum.map(messages, & &1["text"]) == [text_a, text_b]
      assert length(Enum.uniq(Enum.map(messages, & &1["thread_ref"]))) == 2
    end)

    reads = Fixture.collected_source_reads()

    assert Enum.map(reads, &elem(&1, 0)) == [
             "clickhouse.channel_current",
             "clickhouse.channel_current"
           ]
  end

  defp claim_triage_route!(authority, target) do
    route =
      authority
      |> Map.take(~w(tenant_id group_id connect_id connect_generation workspace_id))
      |> Map.merge(%{
        "channel_id" => target["channel_id"],
        "root_thread_ts" => target["thread_ts"]
      })

    assert {:ok, root_us} =
             SalixIM.SlackMessageMirror.Row.slack_ts_micros(route["root_thread_ts"])

    assert {:ok, route_identity} =
             SalixIM.Provider.Slack.ThreadRouteOwner.clickhouse_root_claim_identity(
               route,
               root_us
             )

    assert {:ok, :triage} =
             SalixIM.Provider.Slack.ThreadRouteOwner.claim_triage(route, route_identity)
  end

  ## Engine

  defp clickhouse_event_id(authority, message_ts_us) do
    [
      "slack-clickhouse-etl-v1",
      authority["connect_id"],
      authority["approved_channel_id"],
      Integer.to_string(message_ts_us)
    ]
    |> Enum.join(<<0>>)
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  defp start_engine!(namespace, overrides \\ [], provider \\ StubProvider, provider_opts \\ %{}) do
    test_pid = SystemsRuntime.Proc.self()

    # Keep every synchronously admitted fixture event inside one open window.
    # PostgreSQL admission is intentionally heavier than the former in-memory
    # fake, so a millisecond-scale debounce turns this acceptance test into a
    # scheduler race. This short test window preserves trailing debounce while
    # avoiding the production three-minute wait.
    engine_overrides =
      Keyword.merge([debounce_ms: 2_000, max_wait_ms: 30_000], overrides)

    Fixture.start_engine!(
      namespace,
      {Salix.Bindings.TriageEvaluator,
       [
         provider: provider,
         provider_opts:
           provider_opts
           |> Map.put("test_pid", test_pid)
           |> Map.put_new("protocol", "responses"),
         transport_receipt: fn payload_bytes ->
           %{payload_sha256: Fixture.sha256(payload_bytes), request_count: 1}
         end
       ]},
      engine_overrides
    )
  end

  defp load_fence!(namespace, scope, generation) do
    assert {:ok, fence} =
             CasRecord.get(
               SalixStore.TriageKeys.ctl_im_triage_bucket_seal(namespace, scope, generation)
             )

    fence
  end

  defp raw_product_memory!(fence) do
    bytes =
      get_in(fence, ["identity_observation", "private_projection", "raw_source_bundle_bytes"])

    assert is_binary(bytes)
    assert {:ok, raw_bundle} = Jason.decode(bytes)
    raw_bundle["product_context"]
  end

  ## Slack thread

  defp unanswered_thread(_authority) do
    [
      Fixture.mirrored_message(Fixture.root_ts(), "U_LIN", "Atlas 登录事故还需要确认处理人"),
      Fixture.mirrored_message(ts(2), "U_PENG", "我记得周会里讨论过这件事"),
      Fixture.mirrored_message(
        ts(3),
        "U_LIN",
        "谁在跟进 Atlas 登录事故？"
      )
    ]
  end

  ## Small helpers

  defp scope(authority), do: Fixture.scope(authority, Fixture.root_ts())

  defp ts(n), do: Fixture.ts(n)
end
