defmodule SalixWeb.CollaborationWakeGateTest do
  use SystemsClock.Case, async: false

  alias SalixWeb.CollaborationWakeGate

  defmodule FakeGroups do
    def get("grp_collab", "ten_1") do
      {:ok,
       %{
         "group_id" => "grp_collab",
         "billing_owner" => %{
           "surface" => "comma",
           "billing_account_id" => "ba_host_1",
           "product_owner_type" => "workspace",
           "product_owner_id" => "ws_1"
         }
       }}
    end

    def get(_group_id, _tenant_id), do: {:error, :not_found}
  end

  defmodule FakeDecideWake do
    def config, do: {:ok, %{model: "jev-1.13.0"}}

    def collaboration_wake_gate_call(args, ctx, deadline) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.get_env(:salix_web, :wake_gate_test_pid),
        {:decide_called, args, ctx, deadline}
      )

      {:ok,
       %{
         "model" => "jev-1.13.0",
         "answers" => %{
           "wake_gate" => %{
             "choice" => "wake",
             "probabilities_bp" => %{"wake" => 8_800, "silence" => 1_200},
             "confidence_bp" => 8_800
           }
         }
       }}
    end
  end

  defmodule FakeDecideLowConfidence do
    def config, do: {:ok, %{model: "jev-1.13.0"}}

    def collaboration_wake_gate_call(_args, _ctx, _deadline) do
      {:ok,
       %{
         "model" => "jev-1.13.0",
         "answers" => %{
           "wake_gate" => %{
             "choice" => "wake",
             "probabilities_bp" => %{"wake" => 6_200, "silence" => 3_800},
             "confidence_bp" => 6_200
           }
         }
       }}
    end
  end

  defmodule FakeDecideMidConfidence do
    def config, do: {:ok, %{model: "jev-1.13.0"}}

    def collaboration_wake_gate_call(_args, _ctx, _deadline) do
      {:ok,
       %{
         "model" => "jev-1.13.0",
         "answers" => %{
           "wake_gate" => %{
             "choice" => "wake",
             "probabilities_bp" => %{"wake" => 6_800, "silence" => 3_200},
             "confidence_bp" => 6_800
           }
         }
       }}
    end
  end

  defmodule FakeDecideUnconfigured do
    def config, do: {:error, :not_configured}
  end

  setup do
    SystemsRuntime.put_env(:salix_web, :wake_gate_test_pid, SystemsRuntime.Proc.self())
    on_exit(fn -> SystemsRuntime.delete_env(:salix_web, :wake_gate_test_pid) end)
    :ok
  end

  defp sample_identity do
    %{
      tenant_id: "ten_1",
      group_id: "grp_collab",
      agent_id: "agt_worker_1",
      session_id: "sess_1",
      round_id: "collab-wake:conv_1:3"
    }
  end

  defp sample_request do
    %{
      "assistant" => %{"names" => ["Comma", "Worker"], "state" => "idle"},
      "task_title" => "Anthropic 更新调研",
      "participants" => [%{"id" => "p1", "role" => "member", "name" => "zanwei"}],
      "recent_context" => [],
      "new_messages" => [
        %{
          "from" => "p1",
          "age_s" => 2,
          "text" => "那你看看昨天 anthropic 的更新，写个文档",
          "attachments" => []
        }
      ]
    }
  end

  test "returns {:ok, :wake} when Jev chooses wake above threshold and validates Decide payload" do
    assert {:ok, :wake} =
             CollaborationWakeGate.evaluate(sample_request(), sample_identity(),
               decide_mod: FakeDecideWake,
               groups_mod: FakeGroups
             )

    assert_received {:decide_called, args, ctx, deadline}
    assert :ok = SalixAgent.Decide.validate(args)
    assert is_integer(deadline)
    assert ctx.billing_context["billing_account_id"] == "ba_host_1"
    assert ctx.agent_id == "agt_worker_1"
    assert ctx.session_id == "sess_1"
  end

  test "wakes at 6_800 under the default 6_500 threshold and fails closed below threshold" do
    assert {:ok, :wake} =
             CollaborationWakeGate.evaluate(sample_request(), sample_identity(),
               decide_mod: FakeDecideMidConfidence,
               groups_mod: FakeGroups
             )

    assert {:ok, :silence} =
             CollaborationWakeGate.evaluate(sample_request(), sample_identity(),
               decide_mod: FakeDecideMidConfidence,
               groups_mod: FakeGroups,
               wake_threshold_bp: 7_500
             )

    assert {:ok, :silence} =
             CollaborationWakeGate.evaluate(sample_request(), sample_identity(),
               decide_mod: FakeDecideLowConfidence,
               groups_mod: FakeGroups
             )
  end

  test "returns {:error, :not_configured} without falling back to main LLM when Decide is unconfigured" do
    assert {:error, :not_configured} =
             CollaborationWakeGate.evaluate(sample_request(), sample_identity(),
               decide_mod: FakeDecideUnconfigured,
               groups_mod: FakeGroups
             )
  end

  test "wakes without asking a model when a new line calls the Worker by name" do
    request = Map.put(sample_request(), "addressed_by_name", true)

    assert {:ok, :wake} =
             CollaborationWakeGate.evaluate(request, sample_identity(),
               decide_mod: FakeDecideUnconfigured,
               groups_mod: FakeGroups
             )
  end
end
