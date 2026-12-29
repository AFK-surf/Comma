defmodule SalixAgent.DecideTest do
  use SystemsClock.Case, async: false
  require SystemsRuntime.Proc
  use SalixAgent.TestSupport.Settle
  alias SalixAgent.{Decide, DecideFixture, SessionToolDispatch, ToolDisclosure}

  defmodule StartingPool do
    require SystemsRuntime.Proc

    def child_spec(args) do
      Finch.HTTP1.Pool.child_spec(args)
      |> Map.put(:start, {__MODULE__, :start_link, [args]})
    end

    def start_link({_pool, _name, registry, _config, _index} = args) do
      {:ok, owner} = Registry.meta(registry, :startup_owner)
      monitor = SystemsRuntime.Proc.monitor(owner)

      try do
        SystemsRuntime.Proc.send(owner, {:pool_starting, SystemsRuntime.Proc.self()})

        SystemsRuntime.Proc.receive do
          :start_pool -> Finch.HTTP1.Pool.start_link(args)
          {:DOWN, ^monitor, :process, ^owner, _} -> {:error, :test_finished}
        end
      after
        SystemsRuntime.Proc.demonitor(monitor, [:flush])
      end
    end
  end

  setup do
    endpoint = DecideFixture.start_provider()
    DecideFixture.put_env(:llm_metering_mod, DecideFixture.Meter)
    DecideFixture.put_env(:event_archive_mod, DecideFixture.Archive)
    DecideFixture.put_env(:decide_test_pid, SystemsRuntime.Proc.self())
    DecideFixture.put_env(:decide_test_deny, false)
    agent = SalixAgent.TestSupport.new_agent_id()
    group = SalixStore.Ids.group_id_from_agent!(agent)

    ctx = %{
      agent_id: agent,
      group_id: group,
      tenant_id: SalixStore.Ids.tenant_id_from_group!(group),
      session_id: SalixStore.Ids.new_session_id(),
      round_id: "decide-test",
      role: "worker",
      runtime_kind: :internal,
      billing_context: %{"billing_account_id" => "decision-account"}
    }

    ctx = SalixAgent.PolicyDecoder.with_ordinary_defaults(ctx)

    ctx =
      Map.put(ctx, :tool_disclosure, ToolDisclosure.materialize_static("worker", :internal, ctx))

    %{ctx: ctx, endpoint: endpoint}
  end

  test "one HTTP request answers mixed questions and retains attribution and usage", %{ctx: ctx} do
    args = DecideFixture.args()
    [result] = SessionToolDispatch.execute([%{id: "decide-1", name: "decide", args: args}], ctx)
    refute result[:error]
    out = Jason.decode!(result.content)
    assert out["usage"] == %{"input_tokens" => 123, "output_tokens" => 7}
    assert out["answers"]["source"]["choice"] == "meetings"
    assert out["answers"]["source"]["confidence_bp"] == 8123
    assert out["answers"]["relevant"]["probability_bp"] == 9234
    assert out["answers"]["priority"]["score_milli"] == 800
    refute Map.has_key?(out["answers"]["relevant"], "confidence_bp")
    settle_receive({:decision_request, "/v1/systemone", ["Bearer test-decide-secret"], request})
    assert request == Map.put(args, "model", "jev-fixture")
    settle_receive({:decision_meter_before, before})
    assert before.billing_context["billing_account_id"] == "decision-account"
    assert before.salix_agent_id == ctx.agent_id
    assert before.session_id == ctx.session_id

    settle_receive(
      {:decision_meter_after, %{usage: %{"prompt_tokens" => 123, "completion_tokens" => 7}}}
    )

    settle_receive({:decision_archive, %{boundary: :llm_request} = archived})
    assert archived.agent_id == ctx.agent_id
    assert archived.session_id == ctx.session_id
    assert archived.round_id == "decide-test"
    assert Jason.decode!(archived.payload["request_body"]) == request
    refute Jason.encode!(archived.payload) =~ "test-decide-secret"
    settle_receive({:decision_archive, %{boundary: :llm_response} = response})
    assert Jason.encode!(response.payload) =~ "provider_response"
    settle_refute_receive({:decision_request, _, _, _})
  end

  test "refused admission and disabled configuration do not contact the provider", %{ctx: ctx} do
    SystemsRuntime.put_env(:salix_agent, :decide_test_deny, true)
    assert error(Decide.call(DecideFixture.args(), ctx)) == "billing_unavailable"
    settle_refute_receive({:decision_request, _, _, _})
    SystemsRuntime.put_env(:salix_agent, :decide, [])
    assert error(Decide.call(DecideFixture.args(), ctx)) == "not_configured"
    settle_refute_receive({:decision_request, _, _, _})
  end

  test "invalid arguments cannot override routing or exceed the input bound", %{ctx: ctx} do
    assert error(Decide.call(Map.put(DecideFixture.args(), "endpoint", "http://attacker"), ctx)) ==
             "invalid_request"

    assert error(Decide.call(DecideFixture.args(String.duplicate("x", 12_288)), ctx)) ==
             "invalid_request"

    assert error(
             Decide.call(
               put_in(DecideFixture.args(), ["questions", "source", "criteria"], %{
                 "only" => "one"
               }),
               ctx
             )
           ) == "invalid_request"

    settle_refute_receive({:decision_request, _, _, _})
  end

  test "Task routing accepts its bounded configuration and full command without expanding the public tool",
       %{ctx: ctx} do
    args = DecideFixture.args(String.duplicate("x", 16_000))
    assert {:error, :invalid_request} = Decide.validate(args)
    assert {:ok, _} = Decide.task_model_selection_call(args, ctx)
    settle_receive({:decision_request, _, _, request})
    assert request["state"] == args["state"]
    settle_receive({:decision_meter_before, before})
    assert before.entrypoint == "task_model_selection"
    assert before.settlement == "record"

    assert {:error, "input_too_large"} =
             Decide.task_model_selection_call(
               DecideFixture.args(String.duplicate("x", 65_536)),
               ctx
             )

    settle_refute_receive({:decision_request, _, _, _})
  end

  test "Task routing refusal keeps the decision's exhaustion scope", %{ctx: ctx} do
    DecideFixture.put_env(:decide_test_deny, %{
      reason: "insufficient_credits",
      exhaustion_scope: :team_pool_exhausted
    })

    assert {:error, {:billing_unavailable, "insufficient_credits", "team_pool_exhausted"}} =
             Decide.task_model_selection_call(DecideFixture.args(), ctx)

    DecideFixture.put_env(:decide_test_deny, %{reason: "account_inactive", exhaustion_scope: nil})

    assert {:error, {:billing_unavailable, "account_inactive"}} =
             Decide.task_model_selection_call(DecideFixture.args(), ctx)

    settle_refute_receive({:decision_request, _, _, _})
  end

  test "failures count by entrypoint and error code; successes do not", %{ctx: ctx} do
    handler = "decide-failure-#{inspect(SystemsRuntime.Proc.self())}"
    test_pid = SystemsRuntime.Proc.self()

    :ok =
      :telemetry.attach(handler, [:salix, :decide, :failure], &__MODULE__.forward/4, test_pid)

    on_exit(fn -> :telemetry.detach(handler) end)

    assert {:ok, _} = Decide.system_call(DecideFixture.args(), ctx, entrypoint: "decide")
    refute_received {:decide_failure, _}

    assert error(Decide.call(Map.put(DecideFixture.args(), "endpoint", "x"), ctx)) ==
             "invalid_request"

    assert_received {:decide_failure, %{entrypoint: "decide", reason: "invalid_request"}}

    DecideFixture.put_env(:decide_test_deny, %{reason: "insufficient_credits"})

    assert {:error, {:billing_unavailable, "insufficient_credits"}} =
             Decide.task_model_selection_call(DecideFixture.args(), ctx)

    assert_received {:decide_failure,
                     %{entrypoint: "task_model_selection", reason: "billing_unavailable"}}

    assert error(Decide.call(DecideFixture.args(), ctx)) == "billing_unavailable"
    assert_received {:decide_failure, %{entrypoint: "decide", reason: "billing_unavailable"}}
    SystemsRuntime.put_env(:salix_agent, :decide, [])
    assert error(Decide.call(DecideFixture.args(), ctx)) == "not_configured"
    assert_received {:decide_failure, %{entrypoint: "decide", reason: "not_configured"}}

    metric =
      Enum.find(Salix.Telemetry.metrics(), &(&1.name == [:salix, :decide, :failures, :total]))

    assert metric.tags == [:operation, :reason]

    assert metric.tag_values.(%{entrypoint: "proactive_file", reason: "timeout"}) ==
             %{operation: "proactive_file", reason: "timeout"}

    assert metric.tag_values.(%{entrypoint: "home_mail_followup_recheck", reason: "timeout"}) ==
             %{operation: "home_mail_followup_recheck", reason: "timeout"}

    assert metric.tag_values.(%{entrypoint: "user-42", reason: {:billing_unavailable, "x"}}) ==
             %{operation: "other", reason: "other"}
  end

  def forward(_event, _measurements, metadata, pid),
    do: SystemsRuntime.Proc.send(pid, {:decide_failure, metadata})

  test "tool disclosure refusal prevents provider dispatch", %{ctx: ctx} do
    ctx = put_in(ctx, [:tool_disclosure, "tools"], [])

    [result] =
      SessionToolDispatch.execute(
        [%{id: "denied", name: "decide", args: DecideFixture.args()}],
        ctx
      )

    assert result[:guidance_reason] == "not_callable"
    settle_refute_receive({:decision_request, _, _, _})
  end

  test "miniskill_call records settlement=record with system attribution", %{ctx: ctx} do
    args = DecideFixture.args()
    deadline = SystemsClock.monotonic_time(:millisecond) + 3_000
    assert {:ok, _} = Decide.miniskill_call(args, ctx, deadline)
    settle_receive({:decision_request, _, _, _})
    settle_receive({:decision_meter_before, before})
    assert before.entrypoint == "miniskill"
    assert before.actor_type == "system"
    assert before.settlement == "record"
    assert before.billing_context["billing_account_id"] == "decision-account"
  end

  test "collaboration_wake_gate_call records settlement=record with system attribution", %{
    ctx: ctx
  } do
    args = DecideFixture.args()
    deadline = SystemsClock.monotonic_time(:millisecond) + 3_000
    assert {:ok, _} = Decide.collaboration_wake_gate_call(args, ctx, deadline)
    settle_receive({:decision_request, _, _, _})
    settle_receive({:decision_meter_before, before})
    assert before.entrypoint == "collaboration_wake_gate"
    assert before.actor_type == "system"
    assert before.settlement == "record"
    assert before.billing_context["billing_account_id"] == "decision-account"
  end

  test "triage_intake_gate_call charges the Group with slack_triage_gate attribution", %{
    ctx: ctx
  } do
    args = DecideFixture.args()
    deadline = SystemsClock.monotonic_time(:millisecond) + 3_000
    assert {:ok, _} = Decide.triage_intake_gate_call(args, ctx, deadline)
    settle_receive({:decision_request, _, _, _})
    settle_receive({:decision_meter_before, before})
    assert before.entrypoint == "slack_triage_gate"
    assert before.actor_type == "system"
    refute Map.get(before, :settlement) == "record"
    assert before.billing_context["billing_account_id"] == "decision-account"
  end

  test "group_triage_intake_gate_call charges the Group with group_triage_gate attribution",
       %{ctx: ctx} do
    args = DecideFixture.args()
    deadline = SystemsClock.monotonic_time(:millisecond) + 3_000
    assert {:ok, _} = Decide.group_triage_intake_gate_call(args, ctx, deadline)
    settle_receive({:decision_request, _, _, _})
    settle_receive({:decision_meter_before, before})
    assert before.entrypoint == "group_triage_gate"
    assert before.actor_type == "system"
    refute Map.get(before, :settlement) == "record"
    assert before.billing_context["billing_account_id"] == "decision-account"
  end

  test "score answers accept two-decimal rounding drift and reject a larger mismatch" do
    criteria = %{
      "fit" => {["no", "yes"], %{"0" => 0.5, "1" => 0.5}},
      "wear" => {["new", "light", "heavy"], %{"0" => 0.1, "1" => 0.3, "2" => 0.6}},
      "rank" => {["a", "b", "c", "d"], %{"0" => 0.1, "1" => 0.2, "2" => 0.3, "3" => 0.4}}
    }

    questions =
      Map.new(criteria, fn {k, {c, _}} -> {k, %{"type" => "score", "criteria" => c}} end)

    decode = fn scores ->
      answers =
        Map.new(criteria, fn {k, {_, p}} ->
          {k,
           %{"type" => "score", "score" => scores[k], "confidence" => 0.5, "probabilities" => p}}
        end)

      Decide.decode(
        %{
          "model" => "jev-1.16.0",
          "usage" => %{"input_tokens" => 10, "output_tokens" => 0},
          "answers" => answers
        },
        questions
      )
    end

    # Means 0.5, 1.5 and 2.0; bounds 0.01, 0.02 and 0.035.
    assert {:ok, %{"answers" => answers}, _} =
             decode.(%{"fit" => 0.51, "wear" => 1.52, "rank" => 2.035})

    assert answers["wear"]["score_milli"] == 1520
    assert {:ok, _, _} = decode.(%{"fit" => 0.49, "wear" => 1.48, "rank" => 1.965})

    for over <- [
          %{"fit" => 0.515, "wear" => 1.5, "rank" => 2.0},
          %{"fit" => 0.5, "wear" => 1.53, "rank" => 2.0},
          %{"fit" => 0.5, "wear" => 1.5, "rank" => 2.04}
        ] do
      assert {:error, :invalid_response} = decode.(over)
    end
  end

  defp error(encoded), do: Jason.decode!(encoded)["error"]["code"]
end
