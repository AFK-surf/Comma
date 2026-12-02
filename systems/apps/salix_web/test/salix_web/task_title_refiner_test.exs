defmodule SalixWeb.TaskTitleRefinerTest do
  use ExUnit.Case, async: false

  alias SalixWeb.TaskTitleRefiner

  defmodule StubAnalyzeLLM do
    def resolve(_agent_id), do: {:ok, %{provider: "mock", model: "mock-model"}}
  end

  describe "parse_decision/1" do
    test "parses keep and update JSON payloads including markdown fences and CJK quotes" do
      assert {:ok, :keep} =
               TaskTitleRefiner.parse_decision(~s({"should_update": false, "title": ""}))

      assert {:ok, {:update, "修复 OAuth 登录超时"}} =
               TaskTitleRefiner.parse_decision("""
               ```json
               {"should_update": true, "title": "「修复 OAuth 登录超时」。"}
               ```
               """)

      assert {:ok, :keep} =
               TaskTitleRefiner.parse_decision(~s({"should_update": true}))

      assert {:ok, :keep} =
               TaskTitleRefiner.parse_decision(~s({"should_update": true, "title": "Untitled"}))

      assert {:error, :invalid_response} = TaskTitleRefiner.parse_decision("not json")
    end
  end

  describe "refine/3 with SalixAgent.LLM.Mock" do
    test "resolves model, calls LLM, and returns sanitized refined title" do
      start_supervised!(SalixAgent.LLM.Mock)
      prev_llm = SystemsRuntime.get_env(:salix_agent, :llm)
      on_exit(fn -> SystemsRuntime.put_env(:salix_agent, :llm, prev_llm) end)
      SystemsRuntime.put_env(:salix_agent, :llm, SalixAgent.LLM.Mock)

      SalixAgent.LLM.Mock.script([
        {:final, ~s({"should_update": true, "title": "标题：修复 iOS 登录超时。"})}
      ])

      request = %{
        current_title: "Draft task",
        transcript: "User: iOS sign-in keeps timing out on staging",
        refinements: 0
      }

      identity = %{
        tenant_id: "tnt_test",
        agent_id: "agt_test",
        conversation_id: "cnv_test"
      }

      assert {:ok, {:update, "修复 iOS 登录超时"}} =
               TaskTitleRefiner.refine(request, identity, analyze_llm: StubAnalyzeLLM)
    end
  end
end
