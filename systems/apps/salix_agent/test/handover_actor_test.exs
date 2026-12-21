defmodule SalixAgent.HandoverActorTest do
  # A handover through the Session's owner: a person's request, the automatic
  # check before an activation, and the Session's own cold-cache choice. No
  # handover makes a model call; the scripted model answers rounds only.
  use SystemsClock.Case, async: false
  require SystemsClock

  use SalixAgent.TestSupport.Settle
  alias SalixAgent.{InternalSession, InternalSessionActor, InternalSessionFleet}
  alias SalixAgent.InternalSessionStore
  alias SalixAgent.LLM.Mock

  @session "ses1_0000000000000000951"

  defmodule ControlTemplateResolver do
    @behaviour SalixAgent.LlmResolver

    @impl true
    def resolve(agent_id), do: SalixAgent.AgentModel.resolve_llm_for_agent(agent_id)
  end

  setup do
    SalixAgent.TestSupport.stop_all_agents()
    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)

    if SystemsRuntime.Proc.whereis(SalixStore.S3.Fake),
      do: SalixStore.S3.Fake.reset(),
      else: start_supervised!(SalixStore.S3.Fake)

    prev_llm = SystemsRuntime.get_env(:salix_agent, :llm)
    prev_resolver = SystemsRuntime.get_env(:salix_agent, :llm_resolver)
    SystemsRuntime.put_env(:salix_agent, :llm, Mock)
    SystemsRuntime.put_env(:salix_agent, :llm_resolver, ControlTemplateResolver)
    start_supervised!(Mock)
    Mock.script([])

    agent_id = SalixAgent.TestSupport.new_agent_id()
    SalixAgent.TestSupport.create_control_agent!(agent_id)
    {:ok, _} = SalixAgent.Placement.ensure_started(agent_id, process_on_init: false)
    assert {:parked, _} = SalixAgent.Server.info(agent_id)

    on_exit(fn ->
      :ok = SalixAgent.TestSupport.await_session_quiet(agent_id, @session)
      SalixAgent.TestSupport.stop_all_agents()
      restore(:llm, prev_llm)
      restore(:llm_resolver, prev_resolver)
    end)

    {:ok, agent_id: agent_id}
  end

  defp restore(key, nil), do: SystemsRuntime.delete_env(:salix_agent, key)
  defp restore(key, value), do: SystemsRuntime.put_env(:salix_agent, key, value)

  defp seed!(agent_id, events) do
    {:ok, _} =
      InternalSessionStore.prepare_commit(
        agent_id,
        @session,
        [%{"type" => "session_created", "session_id" => @session, "name" => "Handover"} | events]
      )

    :ok
  end

  # A settled exchange whose newest request used `tokens` prompt tokens.
  defp settled(tokens) do
    [
      %{
        "type" => "delivery",
        "from_queue" => true,
        "session_id" => @session,
        "message_id" => 1,
        "content" => "build the report"
      },
      %{
        "type" => "assistant",
        "session_id" => @session,
        "message_id" => 2,
        "content" => "Wrote /report.md.",
        "input_tokens" => tokens,
        "request_summary_sequence" => 0,
        "request_compacted_through" => 0,
        "created_at" => SystemsClock.system_time(:second)
      },
      %{"type" => "ack", "session_id" => @session, "last_ack_message_id" => 2}
    ]
  end

  defp read!(agent_id) do
    {:ok, session} = InternalSessionStore.read(agent_id, @session)
    InternalSession.export(session)
  end

  defp passive_actor_pid(agent_id) do
    {:ok, _} = InternalSessionFleet.ensure_started(agent_id, @session, process_on_init: false)

    [{pid, _}] =
      Registry.lookup(SalixAgent.Registry, InternalSessionActor.key(agent_id, @session))

    pid
  end

  defp results(session) do
    session.events
    |> Enum.filter(&(&1["kind"] == "session_compact_result"))
    |> Enum.map(& &1["status"])
  end

  test "a person's handover keeps the Session and starts a new generation", %{agent_id: agent_id} do
    :ok = seed!(agent_id, settled(1_000))

    assert {:ok, %{"status" => "handed_over", "reason" => "manual"}} =
             SalixAgent.Runtime.handover_session(agent_id, @session, "afresh")

    session = read!(agent_id)
    assert session.session_id == @session
    assert session.summary_sequence == 1 and session.compacted_through == 2
    assert session.summary == nil
    assert session.handover["mode"] == "afresh"
    assert length(session.messages) == 2
    assert results(session) == ["handed_over"]

    assert {:ok, %{"status" => "noop", "reason" => "no_new_live_messages"}} =
             SalixAgent.Runtime.handover_session(agent_id, @session, "clear")

    # `compact` is the former name: it runs a handover, never a summary.
    assert {:ok, %{"status" => "noop"}} = SalixAgent.Runtime.compact_session(agent_id, @session)
    assert results(read!(agent_id)) == ["handed_over", "noop", "noop"]
  end

  test "a handover the store refuses binds a hard failure to its request", %{agent_id: agent_id} do
    :ok = seed!(agent_id, settled(1_000))
    quoted = String.replace(agent_id, "'", "''")

    SalixStore.Repo.query!(
      "ALTER TABLE salix_sessions ADD CONSTRAINT handover_reject CHECK (agent_id <> '#{quoted}' OR session_id <> '#{@session}' OR compacted_seq = 0) NOT VALID"
    )

    on_exit(fn ->
      SalixStore.Repo.query!(
        "ALTER TABLE salix_sessions DROP CONSTRAINT IF EXISTS handover_reject"
      )
    end)

    assert {:error, {:compact_failed_hard, reason}} =
             SalixAgent.Runtime.handover_session(agent_id, @session, "afresh")

    assert is_binary(reason) and reason != ""
    session = read!(agent_id)
    assert session.summary_sequence == 0
    assert results(session) == ["failed_hard"]
  end

  test "clear starts a generation that does not read earlier work back", %{agent_id: agent_id} do
    :ok = seed!(agent_id, settled(1_000))

    assert {:ok, %{"status" => "handed_over", "reason" => "manual_clear"}} =
             SalixAgent.Runtime.handover_session(agent_id, @session, "clear")

    session = read!(agent_id)
    assert session.handover["mode"] == "clear"

    assert [%{role: "summary", content: text}] =
             SalixAgent.Handover.context(InternalSession.open(session))

    assert is_binary(text) and text != ""
  end

  test "an activation past the window hands over before its round", %{agent_id: agent_id} do
    # 120,000 tokens is past 90% of the default 128,000 window. The new input
    # arrives after the settled exchange and stays in the new generation.
    :ok =
      seed!(
        agent_id,
        settled(120_000) ++
          [
            %{
              "type" => "delivery",
              "from_queue" => true,
              "session_id" => @session,
              "message_id" => 3,
              "content" => "and now the summary slide"
            }
          ]
      )

    # One scripted answer: a summary call would take it and leave the round
    # with the default answer.
    Mock.script([{:final, "slide drafted"}])
    _pid = passive_actor_pid(agent_id)
    :ok = InternalSessionFleet.wake(agent_id, @session)

    assert settle_until(fn ->
             Enum.any?(
               read!(agent_id).messages,
               &((&1[:content] || &1["content"]) == "slide drafted")
             )
           end)

    session = read!(agent_id)
    assert session.summary_sequence == 1
    assert session.compacted_through == 2
    assert session.handover["reason"] == "context_limit"
    # The provider states start again in the new generation.
    refute Map.has_key?(session.compacted_provider_states || %{}, "time_context")

    assert Enum.any?(
             SalixAgent.Handover.context(InternalSession.open(session)),
             &(&1[:content] == "and now the summary slide")
           )
  end

  test "a handover control resumes a durable tool continuation", %{agent_id: agent_id} do
    :ok =
      seed!(agent_id, [
        %{
          "type" => "delivery",
          "from_queue" => true,
          "session_id" => @session,
          "message_id" => 1,
          "content" => "inspect the workspace"
        },
        %{
          "type" => "assistant",
          "session_id" => @session,
          "message_id" => 2,
          "content" => "",
          "tool_calls" => [
            %{
              "id" => "call-handover",
              "name" => "call",
              "args" => %{"tool" => "fs.list", "params" => %{"path" => "/"}}
            }
          ]
        },
        %{
          "type" => "tool_result",
          "session_id" => @session,
          "message_id" => 3,
          "tool_call_id" => "call-handover",
          "content" => ~s({"entries":["notes.md"]})
        },
        %{"type" => "ack", "session_id" => @session, "last_ack_message_id" => 1}
      ])

    _pid = passive_actor_pid(agent_id)
    Mock.script([{:final, "resumed after handover"}])
    source = "src-handover-#{SystemsRuntime.Proc.unique_integer([:positive])}"

    assert {:ok, :committed} =
             InternalSessionFleet.stage_control(agent_id, @session, %{
               "kind" => "session_compact",
               "payload" => %{"kind" => "session_compact", "session_id" => @session},
               "source_message_id" => source
             })

    assert settle_until(fn ->
             Enum.any?(
               read!(agent_id).messages,
               &((&1[:content] || &1["content"]) == "resumed after handover")
             )
           end)

    session = read!(agent_id)
    assert get_in(session.compact_results, [source, "status"]) == "handed_over"
    # The call and its result stay together in the new generation.
    assert session.compacted_through == 1
    assert session.handover["pending_source_message_ids"] != []
  end

  test "a Session's own cold-cache choice wins over the Group default", %{agent_id: agent_id} do
    :ok = seed!(agent_id, settled(60_000))

    assert {:ok, %{"handover_cold_cache" => false}} =
             SalixAgent.InternalAgentRuntime.set_handover_cold_cache(agent_id, @session, false)

    assert settle_until(fn -> read!(agent_id).handover_cold_cache == false end)

    session = InternalSession.open(read!(agent_id))

    facts =
      SalixAgent.Handover.facts(session, %{"model" => "claude-x", "protocol" => "anthropic"})

    assert facts["cold_override"] == false
    cold = %{facts | "now_ms" => facts["now_ms"] + 10 * 3_600_000}
    assert SalixAgent.Handover.pending_reason(session, cold) == nil

    assert {:ok, _} =
             SalixAgent.InternalAgentRuntime.set_handover_cold_cache(agent_id, @session, nil)

    assert settle_until(fn -> read!(agent_id).handover_cold_cache == nil end)
    session = InternalSession.open(read!(agent_id))

    facts =
      SalixAgent.Handover.facts(session, %{"model" => "claude-x", "protocol" => "anthropic"})

    cold = %{facts | "now_ms" => facts["now_ms"] + 10 * 3_600_000}
    assert SalixAgent.Handover.pending_reason(session, cold) == "cold_cache"
  end

  test "a handover generation skips baseline migration notices and runtime guidance replay", %{
    agent_id: agent_id
  } do
    :ok = seed!(agent_id, settled(1_000))

    assert {:ok, %{"status" => "handed_over", "reason" => "manual"}} =
             SalixAgent.Runtime.handover_session(agent_id, @session, "afresh")

    {:ok, session} = InternalSessionStore.read(agent_id, @session)
    assert InternalSession.get(session, :context_provider_states) == %{}
    refute InternalSession.adopted_llm_context?(session)

    session_config = %{
      tool_disclosure_revision: "rev-current",
      tool_disclosure: %{
        "revision" => "rev-current",
        "tools" => [%{"name" => "im_api.internal.task.list", "callable" => true}]
      }
    }

    assert {:delta, delta} =
             SalixAgent.ContextProviders.prepare_activation_delta(session, session_config)

    types = Enum.map(delta.messages, & &1["runtime_message_type"])
    refute "migration_notice" in types
    refute "runtime_guidance" in types
    assert "time_context" in types

    adopted = SalixAgent.ContextProviders.adopted_provider_state(delta)
    assert adopted["model_context"] == %{"version" => 1}
    assert adopted["migration_notice"] == %{"version" => SalixAgent.MigrationNotice.version()}
  end

  defmodule MarginalClaudeResolver do
    @behaviour SalixAgent.LlmResolver

    @impl true
    def resolve(_agent_id) do
      marginal? = SystemsRuntime.get_env(:salix_agent, :test_marginal_mode, true)

      {:ok,
       %{
         "model" => "claude-fable-latest",
         "protocol" => "anthropic",
         "profile_id" => "prf_a",
         "context_tokens" => 1_000_000,
         "handover" => %{"cold_marginal_mode" => marginal?}
       }}
    end
  end

  describe "activation shadow telemetry through InternalSessionActor" do
    setup do
      prev_resolver = SystemsRuntime.get_env(:salix_agent, :llm_resolver)
      prev_marginal = SystemsRuntime.get_env(:salix_agent, :test_marginal_mode)
      prev_log_path = CommaLog.path()

      log_path =
        Path.join(
          System.tmp_dir!(),
          "handover_actor_shadow_#{SystemsRuntime.Proc.unique_integer([:positive])}.jsonl"
        )

      SystemsRuntime.put_env(:salix_agent, :llm_resolver, MarginalClaudeResolver)
      SystemsRuntime.put_env(:salix_agent, :test_marginal_mode, true)
      :ok = CommaLog.enable(log_path)

      on_exit(fn ->
        if prev_log_path, do: CommaLog.enable(prev_log_path), else: CommaLog.disable()
        File.rm(log_path)
        restore(:llm_resolver, prev_resolver)
        restore(:test_marginal_mode, prev_marginal)
      end)

      {:ok, log_path: log_path}
    end

    defp seed_for_activation!(agent_id, tokens, created_at_s, prompt_bytes \\ 80_000) do
      seed!(agent_id, [
        %{
          "type" => "session_system_prompt",
          "session_id" => @session,
          "system_prompt" => String.duplicate("a", prompt_bytes)
        },
        %{
          "type" => "delivery",
          "from_queue" => true,
          "session_id" => @session,
          "message_id" => 1,
          "content" => "build the report"
        },
        %{
          "type" => "assistant",
          "session_id" => @session,
          "message_id" => 2,
          "content" => "Wrote /report.md.",
          "model" => "claude-fable-latest",
          "profile_id" => "prf_a",
          "protocol" => "anthropic",
          "input_tokens" => tokens,
          "request_summary_sequence" => 0,
          "request_compacted_through" => 0,
          "created_at" => created_at_s
        },
        %{"type" => "ack", "session_id" => @session, "last_ack_message_id" => 2},
        %{
          "type" => "delivery",
          "from_queue" => true,
          "session_id" => @session,
          "message_id" => 3,
          "content" => "next step"
        }
      ])
    end

    defp read_log_events(log_path, event_name) do
      :ok = CommaLog.flush()

      case File.read(log_path) do
        {:ok, body} ->
          body
          |> String.split("\n", trim: true)
          |> Enum.map(&Jason.decode!/1)
          |> Enum.filter(&(&1["event"] == event_name))

        _ ->
          []
      end
    end

    defp wake_and_wait!(agent_id, expected_reply) do
      Mock.script([{:final, expected_reply}])
      _pid = passive_actor_pid(agent_id)
      :ok = InternalSessionFleet.wake(agent_id, @session)

      assert settle_until(fn ->
               Enum.any?(
                 read!(agent_id).messages,
                 &((&1[:content] || &1["content"]) == expected_reply)
               )
             end)
    end

    test "expired both-retain emits exactly one policy eval and no handover", %{
      agent_id: agent_id,
      log_path: log_path
    } do
      expired_at = max(1, SystemsClock.system_time(:second) - 4_000)
      :ok = seed_for_activation!(agent_id, 10_000, expired_at)
      wake_and_wait!(agent_id, "retained reply")

      session = read!(agent_id)
      assert session.summary_sequence == 0

      assert [eval] = read_log_events(log_path, "session_handover_policy_eval")
      assert eval["legacy_reason"] == nil
      assert eval["marginal_reason"] == nil
      assert eval["disagree"] == false
      assert read_log_events(log_path, "session_handover") == []
    end

    test "expired disagree (75k/20k marginal retains) emits one eval without compact_round", %{
      agent_id: agent_id,
      log_path: log_path
    } do
      expired_at = max(1, SystemsClock.system_time(:second) - 4_000)
      :ok = seed_for_activation!(agent_id, 75_000, expired_at)
      wake_and_wait!(agent_id, "marginal retained reply")

      session = read!(agent_id)
      assert session.summary_sequence == 0

      assert [eval] = read_log_events(log_path, "session_handover_policy_eval")
      assert eval["legacy_reason"] == "cold_cache"
      assert eval["marginal_reason"] == nil
      assert eval["disagree"] == true
      assert eval["evictable_tok"] == 55_004
      assert read_log_events(log_path, "session_handover") == []
    end

    test "expired both-cut (120k/20k) enters compact_round and logs eval once without double-count",
         %{agent_id: agent_id, log_path: log_path} do
      expired_at = max(1, SystemsClock.system_time(:second) - 4_000)
      :ok = seed_for_activation!(agent_id, 120_000, expired_at)
      wake_and_wait!(agent_id, "handed over reply")

      session = read!(agent_id)
      assert session.summary_sequence == 1
      assert session.handover["reason"] == "cold_cache"

      assert [eval] = read_log_events(log_path, "session_handover_policy_eval")
      assert eval["legacy_reason"] == "cold_cache"
      assert eval["marginal_reason"] == "cold_cache"
      assert eval["disagree"] == false
      assert eval["evictable_tok"] == 100_004

      assert [handover_log] = read_log_events(log_path, "session_handover")
      assert handover_log["reason"] == "cold_cache"
      assert handover_log["evictable_tok"] == 100_004
    end

    test "warm cache activation and Handover.facts/2 status query emit zero policy eval logs", %{
      agent_id: agent_id,
      log_path: log_path
    } do
      warm_at = SystemsClock.system_time(:second)
      :ok = seed_for_activation!(agent_id, 120_000, warm_at)

      # Pure status query on warm or expired session must never log.
      {:ok, session_before} = InternalSessionStore.read(agent_id, @session)

      _facts =
        SalixAgent.Handover.facts(session_before, %{
          "model" => "claude-fable-latest",
          "protocol" => "anthropic",
          "profile_id" => "prf_a",
          "context_tokens" => 1_000_000,
          "handover" => %{"cold_marginal_mode" => true}
        })

      wake_and_wait!(agent_id, "warm reply")

      session = read!(agent_id)
      assert session.summary_sequence == 0
      assert read_log_events(log_path, "session_handover_policy_eval") == []
      assert read_log_events(log_path, "session_handover") == []
    end

    defp seed_settled_for_stage!(agent_id, tokens, created_at_s, prompt_bytes) do
      prompt_events =
        if is_integer(prompt_bytes) and prompt_bytes > 0 do
          [
            %{
              "type" => "session_system_prompt",
              "session_id" => @session,
              "system_prompt" => String.duplicate("a", prompt_bytes)
            }
          ]
        else
          []
        end

      seed!(
        agent_id,
        prompt_events ++
          [
            %{
              "type" => "delivery",
              "from_queue" => true,
              "session_id" => @session,
              "message_id" => 1,
              "content" => "build the report"
            },
            %{
              "type" => "assistant",
              "session_id" => @session,
              "message_id" => 2,
              "content" => "Wrote /report.md.",
              "model" => "claude-fable-latest",
              "profile_id" => "prf_a",
              "protocol" => "anthropic",
              "input_tokens" => tokens,
              "request_summary_sequence" => 0,
              "request_compacted_through" => 0,
              "created_at" => created_at_s
            },
            %{"type" => "ack", "session_id" => @session, "last_ack_message_id" => 2}
          ]
      )
    end

    defp stage_and_wait!(agent_id, source_id, expected_reply) do
      Mock.script([{:final, expected_reply}])

      assert {:ok, :committed, _targets} =
               SalixAgent.AgentActor.SessionDelivery.stage(agent_id, %{
                 source_message_id: source_id,
                 payload: %{
                   content: "next staged step",
                   role: "user",
                   session_id: @session
                 },
                 conversation_source: %{
                   "conversation_id" => "conv-#{source_id}",
                   "participant_id" => "part-1",
                   "generation" => @session,
                   "start_seq" => 0,
                   "seq" => 1
                 },
                 activate_on_admission: true
               })

      assert settle_until(fn ->
               Enum.any?(
                 read!(agent_id).messages,
                 &((&1[:content] || &1["content"]) == expected_reply)
               )
             end)
    end

    test "SessionDelivery.stage (activate_fast -> fallback -> full -> compact_round) logs eval exactly once",
         %{agent_id: agent_id, log_path: log_path} do
      expired_at = max(1, SystemsClock.system_time(:second) - 4_000)
      :ok = seed_settled_for_stage!(agent_id, 120_000, expired_at, 80_000)
      stage_and_wait!(agent_id, "stage-both-cut-1", "staged cut reply")

      session = read!(agent_id)
      assert session.summary_sequence == 1
      assert session.handover["reason"] == "cold_cache"

      assert [eval] = read_log_events(log_path, "session_handover_policy_eval")
      assert eval["legacy_reason"] == "cold_cache"
      assert eval["marginal_reason"] == "cold_cache"
      assert eval["disagree"] == false
      assert eval["evictable_tok"] == 100_004

      assert [handover_log] = read_log_events(log_path, "session_handover")
      assert handover_log["reason"] == "cold_cache"
      assert handover_log["static_prefix_tok"] == 20_000
      assert handover_log["evictable_tok"] == 100_004
    end

    test "SessionDelivery.stage disagree (75k/20k) emits equal 1:1 eval denominators in legacy cut vs marginal fast-path retain",
         %{agent_id: agent_id, log_path: log_path} do
      expired_at = max(1, SystemsClock.system_time(:second) - 4_000)

      # Arm 1: marginal mode enabled -> fast-path retains (1 eval, 0 handover).
      SystemsRuntime.put_env(:salix_agent, :test_marginal_mode, true)
      :ok = seed_settled_for_stage!(agent_id, 75_000, expired_at, 80_000)
      stage_and_wait!(agent_id, "stage-disagree-marginal", "marginal fast reply")

      assert read!(agent_id).summary_sequence == 0
      assert [eval_m] = read_log_events(log_path, "session_handover_policy_eval")
      assert eval_m["legacy_reason"] == "cold_cache"
      assert eval_m["marginal_reason"] == nil
      assert eval_m["disagree"] == true
      assert read_log_events(log_path, "session_handover") == []

      # Arm 2: fresh agent with legacy mode -> activate_fast falls back to full -> compact_round cuts (1 eval, 1 handover).
      legacy_agent = SalixAgent.TestSupport.new_agent_id()
      SalixAgent.TestSupport.create_control_agent!(legacy_agent)
      {:ok, _} = SalixAgent.Placement.ensure_started(legacy_agent, process_on_init: false)
      assert {:parked, _} = SalixAgent.Server.info(legacy_agent)

      on_exit(fn ->
        :ok = SalixAgent.TestSupport.await_session_quiet(legacy_agent, @session)
      end)

      SystemsRuntime.put_env(:salix_agent, :test_marginal_mode, false)
      :ok = seed_settled_for_stage!(legacy_agent, 75_000, expired_at, 80_000)
      stage_and_wait!(legacy_agent, "stage-disagree-legacy", "legacy cut reply")

      assert read!(legacy_agent).summary_sequence == 1
      assert read!(legacy_agent).handover["reason"] == "cold_cache"

      evals = read_log_events(log_path, "session_handover_policy_eval")
      assert length(evals) == 2
      legacy_eval = Enum.find(evals, &(&1["agent_id"] == legacy_agent))
      assert legacy_eval["legacy_reason"] == "cold_cache"
      assert legacy_eval["marginal_reason"] == nil
      assert legacy_eval["disagree"] == true

      handovers = read_log_events(log_path, "session_handover")
      assert [legacy_handover] = Enum.filter(handovers, &(&1["agent_id"] == legacy_agent))
      assert legacy_handover["reason"] == "cold_cache"
      assert legacy_handover["static_prefix_tok"] == 20_000
    end

    test "missing stored system_prompt preserves activation config static_prefix_tok across compact_round",
         %{agent_id: agent_id, log_path: log_path} do
      expired_at = max(1, SystemsClock.system_time(:second) - 4_000)

      # No `session_system_prompt` event stored on session; activation config supplies the live prompt.
      :ok = seed_settled_for_stage!(agent_id, 120_000, expired_at, nil)
      stage_and_wait!(agent_id, "stage-fallback-prompt", "fallback prompt reply")

      session = read!(agent_id)
      assert session.summary_sequence == 1
      assert session.handover["reason"] == "cold_cache"

      assert [eval] = read_log_events(log_path, "session_handover_policy_eval")
      assert [handover_log] = read_log_events(log_path, "session_handover")
      assert eval["static_prefix_tok"] > 0
      assert handover_log["static_prefix_tok"] == eval["static_prefix_tok"]
    end

    test "context_overflow recovery after marginal retain does not emit a second policy eval", %{
      agent_id: agent_id,
      log_path: log_path
    } do
      expired_at = max(1, SystemsClock.system_time(:second) - 4_000)
      :ok = seed_for_activation!(agent_id, 75_000, expired_at)

      Mock.script([
        SalixAgent.LLM.Error.context_overflow("mock", "context_length_exceeded"),
        {:final, "recovered"}
      ])

      _pid = passive_actor_pid(agent_id)
      :ok = InternalSessionFleet.wake(agent_id, @session)

      assert settle_until(fn ->
               Enum.any?(
                 read!(agent_id).messages,
                 &((&1[:content] || &1["content"]) == "recovered")
               )
             end)

      session = read!(agent_id)
      assert session.summary_sequence == 1
      assert session.handover["reason"] == "context_overflow"

      assert [eval] = read_log_events(log_path, "session_handover_policy_eval")
      assert eval["legacy_reason"] == "cold_cache"
      assert eval["marginal_reason"] == nil
      assert eval["disagree"] == true

      assert [handover_log] = read_log_events(log_path, "session_handover")
      assert handover_log["reason"] == "context_overflow"
    end
  end
end
