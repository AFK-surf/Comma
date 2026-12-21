defmodule SalixAgent.ExplicitTurnOutcomeTest do
  require SystemsRuntime.Proc

  use SystemsClock.Case, async: false
  use SalixAgent.TestSupport.Settle

  alias SalixAgent.{InternalSessionStore, LLM}
  alias SalixStore.S3

  @session_id "ses1_0000000000000000960"

  defmodule ScriptLLM do
    @moduledoc false
    @behaviour LLM
    @owner_key {__MODULE__, :owner}

    def set_owner(owner), do: SystemsRuntime.PersistentTerm.put(@owner_key, owner)
    def clear_owner, do: SystemsRuntime.PersistentTerm.erase(@owner_key)

    @impl true
    def complete(messages, tools), do: request(messages, tools)

    defp request(messages, tools) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.PersistentTerm.get(@owner_key),
        {:explicit_turn_llm_request, SystemsRuntime.Proc.self(), messages, tools}
      )

      SystemsRuntime.Proc.receive do
        {:explicit_turn_llm_response, response} -> response
      end
    end
  end

  defmodule QuietOwner do
    @moduledoc false
    @behaviour SalixAgent.Loops.TaskOwner

    @impl true
    def loop_wake(_loop, _payload, _source_id), do: {:error, :task_owner_unavailable}

    @impl true
    def loop_ended(_loop, _fact), do: :ok

    @impl true
    def loop_worker(_loop), do: {:error, :task_owner_unavailable}

    @impl true
    def loop_quiet(loop, agent_id, session_id, source_ids) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.PersistentTerm.get({__MODULE__, :owner}),
        {:task_loop_quiet, loop, agent_id, session_id, source_ids}
      )

      {:ok, 1}
    end
  end

  setup do
    SalixAgent.TestSupport.stop_all_agents()
    SalixAgent.TestSupport.reset_session_work!()

    previous_store = SystemsRuntime.get_env(:salix_store, :s3_backend)
    previous_llm = SystemsRuntime.get_env(:salix_agent, :llm)
    previous_idle_ms = SystemsRuntime.get_env(:salix_agent, :session_actor_idle_ms)
    previous_runaway_cap = SystemsRuntime.get_env(:salix_agent, :runaway_unsettled_round_cap)
    previous_round_cap = SystemsRuntime.get_env(:salix_agent, :input_round_cap)

    SystemsRuntime.put_env(:salix_store, :s3_backend, S3.Fake)

    if SystemsRuntime.Proc.whereis(S3.Fake), do: S3.Fake.reset(), else: start_supervised!(S3.Fake)

    ScriptLLM.set_owner(SystemsRuntime.Proc.self())
    SystemsRuntime.put_env(:salix_agent, :llm, ScriptLLM)
    SystemsRuntime.put_env(:salix_agent, :session_actor_idle_ms, 5_000)

    agent_id = SalixAgent.TestSupport.new_agent_id()
    SalixAgent.TestSupport.create_control_agent!(agent_id)

    on_exit(fn ->
      SalixAgent.TestSupport.stop_all_agents()
      ScriptLLM.clear_owner()
      put_or_delete_env(:salix_store, :s3_backend, previous_store)
      put_or_delete_env(:salix_agent, :llm, previous_llm)
      put_or_delete_env(:salix_agent, :session_actor_idle_ms, previous_idle_ms)
      put_or_delete_env(:salix_agent, :runaway_unsettled_round_cap, previous_runaway_cap)
      put_or_delete_env(:salix_agent, :input_round_cap, previous_round_cap)
    end)

    {:ok, agent_id: agent_id}
  end

  test "no-tool prose stays unacknowledged, then standalone end_turn settles", %{
    agent_id: agent_id
  } do
    deliver!(agent_id, "turn-outcome:no-tool", "investigate the runtime")

    respond!(no_tool("I will investigate the runtime next."))
    {llm_pid, messages, tools} = await_request!()

    assert %{role: "runtime", type: "unsettled_reply"} = List.last(messages)
    assert Enum.any?(tools, &(&1["name"] == "end_turn"))

    pending = read_session!(agent_id)

    assert %{content: "I will investigate the runtime next.", id: attempt_id} =
             List.last(SalixAgent.InternalSession.get(pending, :messages))

    assert SalixAgent.InternalSession.last_ack_message_id(pending) < attempt_id

    terminal_response = responses_end_turn("finish-after-reminder")

    SystemsRuntime.Proc.send(llm_pid, {:explicit_turn_llm_response, terminal_response})

    settled = await_settled!(agent_id)

    refute Enum.any?(SalixAgent.InternalSession.get(settled, :events), fn event ->
             (event[:type] || event["type"]) in ["completion_decision", "turn_outcome"]
           end)

    terminal_meta = List.last(SalixAgent.InternalSession.get(settled, :messages)).provider_meta

    assert [
             %{"type" => "reasoning"},
             %{"type" => "function_call", "call_id" => "finish-after-reminder"},
             %{
               "type" => "function_call_output",
               "call_id" => "finish-after-reminder",
               "output" => output
             }
           ] = terminal_meta["responses_items"]

    assert Jason.decode!(output) == %{"outcome" => "done", "status" => "accepted"}

    refute Enum.any?(
             SalixAgent.InternalSession.get(settled, :messages),
             &(&1.role == "tool" and &1.tool_call_id == "finish-after-reminder")
           )

    deliver!(agent_id, "turn-outcome:follow-up", "handle the next request")

    {next_llm_pid, next_messages, _tools} = await_request!()
    replay_items = SalixLlm.ConvertOpenAI.to_responses(next_messages)

    assert call_index =
             Enum.find_index(replay_items, fn item ->
               item["type"] == "function_call" and item["call_id"] == "finish-after-reminder"
             end)

    assert %{"type" => "function_call_output", "call_id" => "finish-after-reminder"} =
             Enum.at(replay_items, call_index + 1)

    assert Enum.count(replay_items, fn item ->
             item["type"] == "function_call_output" and
               item["call_id"] == "finish-after-reminder"
           end) == 1

    SystemsRuntime.Proc.send(
      next_llm_pid,
      {:explicit_turn_llm_response, end_turn("finish-follow-up")}
    )

    await_settled!(agent_id)
  end

  # A settled end_turn record keeps no calls. Without its call in later
  # requests a model saw only runtime-written get_runtime_message calls in its
  # history, imitated them and never ended its turns (M² Square, 2026-11-04).
  test "an end_turn with no_reply reports its sources, and a plain one does not", %{
    agent_id: agent_id
  } do
    handler = {__MODULE__, :no_reply}

    SystemsRuntime.Telemetry.attach(
      handler,
      [:salix, :turn, :no_reply],
      &__MODULE__.forward_no_reply/4,
      SystemsRuntime.Proc.self()
    )

    on_exit(fn -> SystemsRuntime.Telemetry.detach(handler) end)

    deliver!(agent_id, "turn-outcome:plain", "first")
    respond!(end_turn("finish-plain"))
    await_settled!(agent_id)
    refute_received {:no_reply, _source_ids}

    deliver!(agent_id, "turn-outcome:silence", "please be quiet")

    respond!(
      {:assistant, "",
       [
         %{
           id: "finish-silent",
           name: "end_turn",
           args: %{"outcome" => "done", "no_reply" => true}
         }
       ]}
    )

    await_settled!(agent_id)

    # The Round reports before it ends, so the next activation's request follows it.
    deliver!(agent_id, "turn-outcome:after-silence", "next")
    {llm_pid, _messages, _tools} = await_request!()
    assert_received {:no_reply, ["turn-outcome:silence"]}
    SystemsRuntime.Proc.send(llm_pid, {:explicit_turn_llm_response, end_turn("finish-after")})
    await_settled!(agent_id)
  end

  # A Worker that checked a Loop run and had nothing to report settles the
  # wake silently, and the Task's owner records it through the Loop's port
  # (`SalixAgent.Loops.TaskOwner.quiet/4`), not through telemetry. Only an
  # activation that held nothing but one Task's Messages reaches it.
  test "a silent end_turn reports a quiet run only for an activation of one Task's Messages", %{
    agent_id: agent_id
  } do
    previous_owner = SystemsRuntime.get_env(:salix_agent, :loop_task_owner_mod)
    SystemsRuntime.put_env(:salix_agent, :loop_task_owner_mod, QuietOwner)
    SystemsRuntime.PersistentTerm.put({QuietOwner, :owner}, SystemsRuntime.Proc.self())

    on_exit(fn ->
      SystemsRuntime.PersistentTerm.erase({QuietOwner, :owner})
      put_or_delete_env(:salix_agent, :loop_task_owner_mod, previous_owner)
    end)

    origin = %{
      "provider" => "loop",
      "loop_id" => "lop1_quiet",
      "conversation_kind" => "agent_task",
      "conversation_id" => "cnv1_quiet_task",
      "agent_group_id" => "grp1_quiet_task"
    }

    assert {:ok, :created} =
             SalixAgent.deliver(
               agent_id,
               %{
                 content: "Background loop run",
                 session_id: @session_id,
                 role: "user",
                 trusted_origin: origin,
                 created_at: SystemsClock.system_time(:second)
               },
               source_message_id: "loop:lop1_quiet:run-1"
             )

    respond!(silent_end_turn("finish-quiet-run"))
    await_settled!(agent_id)

    deliver!(agent_id, "turn-outcome:quiet-person", "nothing to add")
    respond!(silent_end_turn("finish-quiet-person"))
    await_settled!(agent_id)

    # A Message in the same Task (a Router follow-up) goes to the Task's owner
    # too, which decides whether it may be settled silently.
    follow_up_source = "groupconv:cnv1_quiet_task:msg1_follow_up:ptp1_quiet_worker"

    assert {:ok, :created} =
             SalixAgent.deliver(
               agent_id,
               %{
                 content: "Thanks, looks good.",
                 session_id: @session_id,
                 role: "user",
                 trusted_origin: %{
                   "provider" => "internal",
                   "conversation_kind" => "agent_task",
                   "conversation_id" => "cnv1_quiet_task",
                   "agent_group_id" => "grp1_quiet_task",
                   "source_message_id" => follow_up_source
                 },
                 created_at: SystemsClock.system_time(:second)
               },
               source_message_id: follow_up_source
             )

    respond!(silent_end_turn("finish-follow-up"))
    await_settled!(agent_id)

    # The Round reports before it ends, so the next activation's request follows it.
    deliver!(agent_id, "turn-outcome:after-quiet", "next")
    {llm_pid, _messages, _tools} = await_request!()

    assert_received {:task_loop_quiet,
                     %{"group_id" => "grp1_quiet_task", "conversation_id" => "cnv1_quiet_task"},
                     ^agent_id, @session_id, ["loop:lop1_quiet:run-1"]}

    assert_received {:task_loop_quiet,
                     %{"group_id" => "grp1_quiet_task", "conversation_id" => "cnv1_quiet_task"},
                     ^agent_id, @session_id, [^follow_up_source]}

    refute_received {:task_loop_quiet, _loop, _agent_id, _session_id, _source_ids}

    SystemsRuntime.Proc.send(llm_pid, {:explicit_turn_llm_response, end_turn("finish-after")})
    await_settled!(agent_id)
  end

  # A Router's reply to a withdrawn Lark message failed, so its next end_turn
  # with no_reply was refused for a reply repair. It then answered in the chat,
  # but its mention had already been counted as silence (2026-11-16).
  test "an end_turn with no_reply that the runtime refuses reports no silence", %{
    agent_id: agent_id
  } do
    handler = {__MODULE__, :refused_no_reply}

    SystemsRuntime.Telemetry.attach(
      handler,
      [:salix, :turn, :no_reply],
      &__MODULE__.forward_no_reply/4,
      SystemsRuntime.Proc.self()
    )

    on_exit(fn -> SystemsRuntime.Telemetry.detach(handler) end)

    deliver!(agent_id, "turn-outcome:refused-silence", "answer me")

    respond!(
      {:assistant, "malformed envelope",
       [%{id: "missing-tool-refused", name: "call", args: %{"params" => %{}}}]}
    )

    projection_wake!(agent_id)
    {repair_llm_pid, repair_messages, _tools} = await_request!()
    assert_repair_contract!(repair_messages)

    SystemsRuntime.Proc.send(
      repair_llm_pid,
      {:explicit_turn_llm_response,
       {:assistant, "",
        [
          %{
            id: "finish-refused-silent",
            name: "end_turn",
            args: %{"outcome" => "done", "no_reply" => true}
          }
        ]}}
    )

    # The refused end_turn keeps the activation going.
    {cleanup_llm_pid, _messages, _tools} = await_request!()
    refute_received {:no_reply, _source_ids}

    SystemsRuntime.Proc.send(
      cleanup_llm_pid,
      {:explicit_turn_llm_response, end_turn("finish-refused-cleanup")}
    )

    await_settled!(agent_id)
    refute_received {:no_reply, _source_ids}
  end

  # A tool failure opens a visible-reply repair. Only a wake that no person,
  # agent or Task waits on may close it with a silent end_turn.
  for {label, origin} <- [
        {"Loop", %{"provider" => "loop", "loop_id" => "lop1_bg"}},
        {"schedule", %{"provider" => "schedule", "schedule_id" => "sch1_bg"}}
      ] do
    test "a #{label} wake settles on a silent end_turn after a failed tool call", %{
      agent_id: agent_id
    } do
      silent_after_failed_tool!(agent_id, unquote(Macro.escape(origin)), %{
        "outcome" => "done",
        "no_reply" => true
      })

      session = await_settled!(agent_id)
      refute SalixAgent.InternalSession.visible_reply_repair_exhausted?(session)

      activity = SalixAgent.InternalAgentRuntime.project_session_activity(agent_id, session)
      assert activity["state"] == "stopped"
      refute Map.has_key?(activity, "issue")
    end
  end

  for {label, origin, args, expect_exhausted?} <- [
        {"a Worker Task input",
         %{
           "provider" => "internal",
           "conversation_kind" => "agent_task",
           "source_actor_type" => "agent"
         }, %{"outcome" => "done", "no_reply" => true}, true},
        {"a Worker report to its Router",
         %{
           "provider" => "internal",
           "conversation_kind" => "user_chat",
           "source_actor_type" => "agent"
         }, %{"outcome" => "done", "no_reply" => true}, true},
        {"a Loop wake that ends blocked", %{"provider" => "loop", "loop_id" => "lop1_bg"},
         %{"outcome" => "blocked", "reason" => "source unavailable", "no_reply" => true}, false}
      ] do
    test "#{label} keeps its repair on a silent end_turn after a failed tool call", %{
      agent_id: agent_id
    } do
      silent_after_failed_tool!(
        agent_id,
        unquote(Macro.escape(origin)),
        unquote(Macro.escape(args))
      )

      # The refused end_turn keeps the activation going.
      {cleanup_llm_pid, messages, _tools} = await_request!()
      assert inspect(messages) =~ "repair_required"

      SystemsRuntime.Proc.send(
        cleanup_llm_pid,
        {:explicit_turn_llm_response, end_turn("finish-repair-cleanup")}
      )

      settled = await_settled!(agent_id)

      if unquote(expect_exhausted?) do
        assert SalixAgent.InternalSession.visible_reply_repair_exhausted?(settled)
      else
        refute SalixAgent.InternalSession.visible_reply_repair_exhausted?(settled)
        activity = SalixAgent.InternalAgentRuntime.project_session_activity(agent_id, settled)
        assert activity["state"] == "stopped"
        refute Map.has_key?(activity, "issue")
      end
    end
  end

  test "a pure background internal system wakeup that exhausts repair aborts quietly without chat issue",
       %{agent_id: agent_id} do
    origin = %{
      "provider" => "internal",
      "conversation_id" => "cnv_home_bg",
      "source_actor_type" => "system",
      "proactive_handoff" => true,
      "proactive_handoff_kind" => "close_advice"
    }

    silent_after_failed_tool!(agent_id, origin, %{
      "outcome" => "blocked",
      "reason" => "missing tool",
      "no_reply" => true
    })

    {cleanup_llm_pid, messages, _tools} = await_request!()
    assert inspect(messages) =~ "repair_required"

    SystemsRuntime.Proc.send(
      cleanup_llm_pid,
      {:explicit_turn_llm_response, end_turn("finish-bg-exhausted")}
    )

    settled = await_settled!(agent_id)
    refute SalixAgent.InternalSession.visible_reply_repair_exhausted?(settled)

    activity = SalixAgent.InternalAgentRuntime.project_session_activity(agent_id, settled)
    assert activity["state"] == "stopped"
    refute Map.has_key?(activity, "issue")
  end

  @doc false
  def forward_no_reply(_event, _measurements, %{source_ids: source_ids}, owner),
    do: SystemsRuntime.Proc.send(owner, {:no_reply, source_ids})

  test "later requests show a settled end_turn and its result", %{agent_id: agent_id} do
    deliver!(agent_id, "turn-outcome:settled-call", "say hello")

    respond!(end_turn("finish-first"))
    await_settled!(agent_id)

    deliver!(agent_id, "turn-outcome:after-settled", "handle the next request")
    {llm_pid, messages, _tools} = await_request!()

    for chat <- [
          SalixLlm.ConvertOpenAI.to_chat(messages),
          SalixLlm.Convert.to_anthropic(messages, nil) |> elem(1)
        ] do
      assert call_index = Enum.find_index(chat, &settled_call?/1)
      assert settled_result?(Enum.at(chat, call_index + 1))
    end

    SystemsRuntime.Proc.send(llm_pid, {:explicit_turn_llm_response, end_turn("finish-second")})
    await_settled!(agent_id)
  end

  for recovery <- [:operator, :sweep, :record_only, :foreign_sweep, :cancelled_prefetch] do
    test "#{recovery} recovers a stored guard and processes the first queued input", %{
      agent_id: agent_id
    } do
      SystemsRuntime.put_env(:salix_agent, :runaway_unsettled_round_cap, 3)
      seed_guarded_queue!(agent_id, unquote(recovery) == :foreign_sweep)

      case unquote(recovery) do
        recovery when recovery in [:operator, :cancelled_prefetch] ->
          if recovery == :cancelled_prefetch do
            # A failed speculative fence cancels its provider process, but the
            # fixture notification it already sent remains in this mailbox.
            owner = SystemsRuntime.Proc.self()

            {cancelled, ref} =
              spawn_monitor(fn ->
                SystemsRuntime.Proc.send(
                  owner,
                  {:explicit_turn_llm_request, SystemsRuntime.Proc.self(), [], []}
                )

                SystemsRuntime.Proc.receive do
                  :never -> :ok
                end
              end)

            settle_receive({:explicit_turn_llm_request, ^cancelled, [], []})
            SystemsRuntime.Proc.exit(cancelled, :kill)
            settle_receive({:DOWN, ^ref, :process, ^cancelled, :killed})

            SystemsRuntime.Proc.send(
              SystemsRuntime.Proc.self(),
              {:explicit_turn_llm_request, cancelled, [], []}
            )
          end

          assert {:ok, %{"sessions" => [result]}} =
                   SalixAgent.force_recover(agent_id, session_id: @session_id)

          assert result["recovery"]["state"] == "command_recorded"
          refute result["recovery"]["processing_observed"]

        sweep when sweep in [:sweep, :foreign_sweep] ->
          recover_due_work!(agent_id)

        :record_only ->
          assert {:ok, %{"sessions" => [result]}} =
                   SalixAgent.force_recover(agent_id, session_id: @session_id, wake: false)

          assert result["recovery"]["state"] == "command_recorded"
          recover_due_work!(agent_id)
      end

      {first_pid, messages, _, started} = await_recovery_request!(agent_id)

      stopped_entry =
        if unquote(recovery) == :foreign_sweep do
          # The stopped activation's Telegram person can be told, so nothing
          # retires them locally: their entry stays open and fences the ACK
          # while the queued requests join the same activation.
          assert SalixAgent.InternalSession.last_ack_message_id(started) == 0

          assert [entry] =
                   started
                   |> SalixAgent.ProviderReplyObligation.pending()
                   |> Enum.filter(&("stopped-bot" in (&1["source_message_ids"] || [])))

          entry
        else
          # Nobody of the stopped activation can be told: it settles locally.
          assert SalixAgent.InternalSession.last_ack_message_id(started) == 2
          nil
        end

      # Every queued input joins the recovered activation.
      text = Enum.map_join(messages, "\n", &to_string(&1[:content] || &1["content"] || ""))
      assert text =~ "FIRST_QUEUED_REQUEST"
      assert text =~ "SECOND_QUEUED_REQUEST"
      refute text =~ "force-recovered by an operator"
      settle_refute_receive({:explicit_turn_llm_request, _, _, _}, 100)

      # Both people wait in it: a deliberate silence names each of them.
      SystemsRuntime.Proc.send(
        first_pid,
        {:explicit_turn_llm_response,
         {:assistant, "",
          [
            %{
              id: "recover-both",
              name: "end_turn",
              args: %{
                "outcome" => "done",
                "no_reply" => true,
                "declined_source_message_ids" => ["queued-1", "queued-2"]
              }
            }
          ]}}
      )

      if stopped_entry do
        # The foreign call keeps its own lifecycle. The stopped person is never
        # dropped: their entry is still open or holds a reserved notice.
        observed = read_session!(agent_id)
        attempt = SalixAgent.InternalSession.get(observed, :runtime_failure_reply) || %{}
        noticed = Enum.map(attempt["notices"] || [], & &1["key"])

        open =
          observed
          |> SalixAgent.ProviderReplyObligation.pending()
          |> Enum.map(& &1["key"])

        assert stopped_entry["key"] in (open ++ noticed)
      else
        observed = await_settled!(agent_id)

        assert Enum.any?(
                 SalixAgent.InternalSession.get(observed, :events),
                 &(&1["kind"] == "runtime_runaway_retired")
               )
      end
    end
  end

  # A malformed call is refused with guidance that the model corrects in its
  # next round. Two such rounds in a row are not a runaway turn.
  test "two refused-call rounds do not fail the current turn", %{agent_id: agent_id} do
    SystemsRuntime.delete_env(:salix_agent, :runaway_unsettled_round_cap)
    deliver!(agent_id, "turn-outcome:refused", "create the Task")
    respond!(refused_call("refused-one"))
    respond!(refused_call("refused-two"))

    {pid, messages, _tools} = await_request!()
    assert inspect(messages) =~ "cannot be nested"
    SystemsRuntime.Proc.send(pid, {:explicit_turn_llm_response, end_turn("finish-refused")})
    state = await_settled!(agent_id)

    refute Enum.any?(
             SalixAgent.InternalSession.get(state, :events),
             &(&1["kind"] == "runtime_runaway_retired")
           )
  end

  # A model that imitates the runtime's `get_runtime_message` calls names a new
  # runtime message each round. The repeated-result guard still ends the loop.
  test "refused get_runtime_message calls with different ids end at the repeated-result cap",
       %{agent_id: agent_id} do
    deliver!(agent_id, "turn-outcome:imitation", "create the Task")
    {pid, _messages, _tools} = await_request!()
    deliver!(agent_id, "turn-outcome:queued-behind", "process this after the loop")

    SystemsRuntime.Proc.send(
      pid,
      {:explicit_turn_llm_response, runtime_message_call("imitation-1", "queue-pressure:1")}
    )

    for round <- 2..5 do
      respond!(runtime_message_call("imitation-#{round}", "queue-pressure:#{round}"))
    end

    {next_pid, messages, _tools} = await_request!()
    assert inspect(messages) =~ "process this after the loop"
    SystemsRuntime.Proc.send(next_pid, {:explicit_turn_llm_response, end_turn("finish-queued")})
    await_settled!(agent_id)
  end

  test "two no-tool rounds fail the current turn and admit a queued request", %{
    agent_id: agent_id
  } do
    SystemsRuntime.delete_env(:salix_agent, :runaway_unsettled_round_cap)
    deliver!(agent_id, "turn-outcome:runaway", "do not spin forever")
    respond!(no_tool("loop one"))
    {llm_pid, _messages, _tools} = await_request!()
    deliver!(agent_id, "turn-outcome:queued", "process this after the failed turn")
    SystemsRuntime.Proc.send(llm_pid, {:explicit_turn_llm_response, no_tool("loop two")})

    {next_pid, messages, _tools} = await_request!()
    assert inspect(messages) =~ "process this after the failed turn"
    state = read_session!(agent_id)

    assert Enum.any?(SalixAgent.InternalSession.get(state, :events), fn event ->
             event["kind"] == "runtime_runaway_retired" and
               event["event"]["outcome"] == "blocked" and
               event["event"]["consecutive_unsettled_rounds"] == 2
           end)

    SystemsRuntime.Proc.send(next_pid, {:explicit_turn_llm_response, end_turn("finish-queued")})
    await_settled!(agent_id)
    settle_refute_receive({:explicit_turn_llm_request, _pid, _messages, _tools}, 200)
  end

  test "the round budget releases input whose every round calls a tool", %{agent_id: agent_id} do
    SystemsRuntime.put_env(:salix_agent, :input_round_cap, 3)

    deliver!(agent_id, "turn-outcome:budget", "keep looking until something changes")

    respond!(business_tool("budget-1"))
    respond!(business_tool("budget-2"))
    respond!(business_tool("budget-3"))

    # The already accepted tool's completion is still work after the failed
    # activation is released. It must reach the model rather than be dropped.
    respond!(end_turn("finish-accepted-tool-result"))
    parked = await_settled!(agent_id)

    assert SalixAgent.InternalSession.rounds_since_fresh_input(parked) == 0
    assert SalixAgent.InternalSession.consecutive_unsettled_rounds(parked) == 0
    refute SalixAgent.InternalSession.has_unprocessed_stable_work?(parked)
    settle_refute_receive({:explicit_turn_llm_request, _pid, _messages, _tools}, 200)

    deliver!(agent_id, "turn-outcome:budget-fresh", "new input resumes the parked session")
    respond!(end_turn("budget-finish"))
    settled = await_settled!(agent_id)
    assert SalixAgent.InternalSession.rounds_since_fresh_input(settled) == 0
  end

  test "an old session uses current configured instructions during repair",
       %{
         agent_id: agent_id
       } do
    old_prompt = "Call business tools through the single outer LLM tool named call."
    current_instructions = "Current repair instructions."

    {:ok, _agent} =
      SalixAgent.Control.configure(agent_id, %{"system_prompt" => current_instructions})

    {:ok, _session} =
      SalixAgent.TestSupport.SessionFixture.commit(agent_id, @session_id, [
        %{"type" => "session_created", "session_id" => @session_id},
        %{
          "type" => "session_system_prompt",
          "session_id" => @session_id,
          "system_prompt" => old_prompt
        }
      ])

    deliver!(agent_id, "turn-outcome:repair-legacy", "recover on an old prompt")

    respond!(
      {:assistant, "malformed envelope",
       [%{id: "missing-tool-legacy", name: "call", args: %{"params" => %{}}}]}
    )

    projection_wake!(agent_id)
    {repair_llm_pid, repair_messages, _tools} = await_request!()
    current_prompt = hd(repair_messages).content
    assert current_prompt =~ current_instructions
    assert_repair_contract!(repair_messages)

    assert SalixAgent.InternalSession.get(read_session!(agent_id), :system_prompt) ==
             current_prompt

    SystemsRuntime.Proc.send(
      repair_llm_pid,
      {:explicit_turn_llm_response, end_turn("finish-legacy-during-repair")}
    )

    {cleanup_llm_pid, _messages, _tools} = await_request!()

    SystemsRuntime.Proc.send(
      cleanup_llm_pid,
      {:explicit_turn_llm_response, end_turn("finish-legacy-repair-cleanup")}
    )

    await_settled!(agent_id)
  end

  defp settled_call?(%{"tool_calls" => [%{"id" => "finish-first", "function" => function}]}),
    do: function["name"] == "end_turn"

  defp settled_call?(%{"role" => "assistant", "content" => blocks}) when is_list(blocks),
    do:
      Enum.any?(
        blocks,
        &match?(%{"type" => "tool_use", "id" => "finish-first", "name" => "end_turn"}, &1)
      )

  defp settled_call?(_message), do: false

  defp settled_result?(%{
         "role" => "tool",
         "tool_call_id" => "finish-first",
         "content" => content
       }),
       do: Jason.decode!(content) == %{"outcome" => "done", "status" => "accepted"}

  defp settled_result?(%{
         "role" => "user",
         "content" => [%{"type" => "tool_result"} = block | _]
       }),
       do: block["tool_use_id"] == "finish-first"

  defp settled_result?(_message), do: false

  defp no_tool(content), do: {:assistant, content, []}

  # The runtime refuses a nested call envelope with guidance before dispatch.
  defp refused_call(id) do
    {:assistant, "",
     [
       %{
         id: id,
         name: "call",
         args: %{"tool" => "call", "params" => %{"tool" => "help", "params" => %{}}}
       }
     ]}
  end

  defp runtime_message_call(id, runtime_message_id) do
    {:assistant, "",
     [
       %{
         id: id,
         name: "get_runtime_message",
         args: %{"runtime_message_id" => runtime_message_id}
       }
     ]}
  end

  defp business_tool(id, tool \\ "fs.read_file") do
    {:assistant, "working",
     [%{id: id, name: "call", args: %{"tool" => "help", "params" => %{"tool" => tool}}}]}
  end

  defp end_turn(id),
    do: {:assistant, "", [%{id: id, name: "end_turn", args: %{"outcome" => "done"}}]}

  defp silent_end_turn(id),
    do:
      {:assistant, "",
       [%{id: id, name: "end_turn", args: %{"outcome" => "done", "no_reply" => true}}]}

  defp responses_end_turn(id) do
    end_turn(id)
    |> with_provider_meta(%{
      "response_id" => "response-#{id}",
      "responses_items" => [
        %{"type" => "reasoning", "id" => "reasoning-#{id}"},
        %{
          "type" => "function_call",
          "call_id" => id,
          "name" => "end_turn",
          "arguments" => ~s({"outcome":"done"})
        }
      ]
    })
  end

  defp with_provider_meta({:assistant, content, calls}, provider_meta),
    do: {:assistant, content, calls, provider_meta}

  # The failed call's result opened repair. The request shows it to the model
  # as a private diagnostic.
  defp assert_repair_contract!(messages) do
    assert Enum.any?(messages, fn message ->
             content = to_string(message[:content] || message["content"] || "")

             (message[:role] || message["role"]) in [:tool, "tool"] and
               String.starts_with?(content, "[private diagnostic]\n")
           end)
  end

  # After a failed round (e.g. a malformed LLM envelope classified for
  # repair), the next activation is owned by the session work projection —
  # the rpc path's deferred-wake fallback. salix_cluster is disabled in
  # tests, so drive that one wake explicitly, the way the recovery sweep
  # would. (The staged-era Server absorb loop used to chain this round as a
  # side effect; that path retired in A2 §3.2 step 4.)
  defp projection_wake!(agent_id) do
    {:ok, pid} = SalixAgent.Placement.ensure_started(agent_id, create: true)
    SalixAgent.Server.wake(pid)
  end

  defp await_request! do
    settle_receive({:explicit_turn_llm_request, pid, messages, tools})
    {pid, messages, tools}
  end

  # A provider notification can precede its activation CAS. Joining the owner
  # observes that fence: a rejected speculative call has been cancelled and
  # cannot consume a response. Ignore only dead calls, never another live
  # provider request; the recovery test still forbids a second live request
  # until it answers the first and checks the exact queued-input ordering.
  defp await_recovery_request!(agent_id, attempts \\ 10)

  defp await_recovery_request!(_agent_id, 0),
    do: flunk("recovery never retained a provider request")

  defp await_recovery_request!(agent_id, attempts) do
    {pid, messages, tools} = await_request!()
    session = read_session!(agent_id)

    if SystemsRuntime.Proc.alive?(pid) do
      {pid, messages, tools, session}
    else
      await_recovery_request!(agent_id, attempts - 1)
    end
  end

  defp silent_after_failed_tool!(agent_id, origin, args) do
    assert {:ok, :created} =
             SalixAgent.deliver(
               agent_id,
               %{
                 content: "background wake",
                 session_id: @session_id,
                 role: "user",
                 trusted_origin: origin,
                 created_at: SystemsClock.system_time(:second)
               },
               source_message_id: "turn-outcome:silent-after-failure"
             )

    respond!(
      {:assistant, "malformed envelope",
       [%{id: "silent-missing-tool", name: "call", args: %{"params" => %{}}}]}
    )

    projection_wake!(agent_id)
    {repair_llm_pid, repair_messages, _tools} = await_request!()
    assert_repair_contract!(repair_messages)

    SystemsRuntime.Proc.send(
      repair_llm_pid,
      {:explicit_turn_llm_response,
       {:assistant, "", [%{id: "finish-silent-repair", name: "end_turn", args: args}]}}
    )
  end

  defp respond!(response) do
    {pid, _messages, _tools} = await_request!()
    SystemsRuntime.Proc.send(pid, {:explicit_turn_llm_response, response})
  end

  defp deliver!(agent_id, source_message_id, content) do
    assert {:ok, :created} =
             SalixAgent.deliver(
               agent_id,
               %{
                 content: content,
                 session_id: @session_id,
                 role: "user",
                 created_at: SystemsClock.system_time(:second)
               },
               source_message_id: source_message_id
             )
  end

  defp recover_due_work!(agent_id) do
    # This test runs one sweep, with no periodic recovery worker. Make its
    # existing work due on the database clock that the sweep reads, even if
    # the application clock that wrote next_run_at is slightly ahead.
    assert %{num_rows: 1} =
             SalixStore.Repo.query!(
               """
               UPDATE salix_sessions SET next_run_at=clock_timestamp()-interval '1 second'
               WHERE agent_id=$1 AND session_id=$2 AND next_run_at IS NOT NULL
               """,
               [agent_id, @session_id]
             )

    assert %{rewoken: [^agent_id], scanned: 1, failed: 0} =
             SalixAgent.SessionWorkRecovery.sweep()
  end

  defp seed_guarded_queue!(agent_id, foreign?) do
    events =
      [
        %{"type" => "session_created", "session_id" => @session_id},
        %{
          "type" => "delivery",
          "session_id" => @session_id,
          "message_id" => 1,
          "from_queue" => true,
          "source_message_id" => "stopped-bot",
          "role" => "user",
          "content" => "old bot notice"
        },
        %{
          "type" => "assistant",
          "session_id" => @session_id,
          "message_id" => 2,
          "content" => "<end_turn />",
          "tool_calls" => []
        }
      ] ++
        List.duplicate(
          %{
            "type" => "session_event",
            "session_id" => @session_id,
            "kind" => "runaway_unsettled_round",
            "event" => %{}
          },
          3
        ) ++
        Enum.map([{1, "FIRST_QUEUED_REQUEST"}, {2, "SECOND_QUEUED_REQUEST"}], fn {id, content} ->
          source = "queued-#{id}"

          %{
            "type" => "queue_append",
            "session_id" => @session_id,
            "kind" => "user_message",
            "queue_id" => id,
            "wake" => true,
            "dedupe_key" => source,
            "payload" => %{
              "source_message_id" => source,
              "role" => "user",
              "content" => content,
              "trusted_origin" => %{
                "provider" => "slack",
                "source_actor_type" => "provider_user",
                "source_message_id" => source,
                "provider_context" => %{
                  "connect_id" => "fixture-slack",
                  "channel_id" => "fixture-channel",
                  "thread_ts" => source
                }
              }
            }
          }
        end)

    events =
      if foreign? do
        foreign = %{
          "type" => "async_tool_call_started",
          "tool_call_id" => "foreign-work",
          "tool_name" => "env.exec",
          "status" => "running",
          "trusted_origin" => %{"source_message_id" => "foreign"},
          "trusted_origin_source_message_ids" => ["foreign"]
        }

        Enum.map(events, fn event ->
          if event["type"] == "delivery" do
            Map.put(event, "trusted_origin", %{
              "provider" => "telegram",
              "source_actor_type" => "provider_user",
              "source_message_id" => "stopped-bot",
              "provider_context" => %{"connect_id" => "fixture", "chat_id" => "42"}
            })
          else
            event
          end
        end) ++ [foreign]
      else
        events
      end

    assert {:ok, _session} =
             SalixAgent.TestSupport.SessionFixture.commit(agent_id, @session_id, events)
  end

  # A provider request can be observed before the owner's fence lands; join
  # the owner so the read sees the settled transcript.
  defp read_session!(agent_id) do
    :ok = SalixAgent.TestSupport.join_session_owner(agent_id, @session_id)
    {:ok, session} = InternalSessionStore.read(agent_id, @session_id)
    session
  end

  defp await_settled!(agent_id) do
    settle_until(fn ->
      session = read_session!(agent_id)

      if SalixAgent.InternalSession.last_ack_message_id(session) ==
           List.last(SalixAgent.InternalSession.get(session, :messages)).id do
        session
      end
    end) || flunk("session did not settle")
  end

  defp put_or_delete_env(app, key, nil), do: SystemsRuntime.delete_env(app, key)
  defp put_or_delete_env(app, key, value), do: SystemsRuntime.put_env(app, key, value)
end
