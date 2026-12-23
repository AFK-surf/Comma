defmodule SalixWeb.TaskTitleRefinerTest do
  use ExUnit.Case, async: false

  alias SalixWeb.TaskTitleRefiner

  @agent "agt1_2092243300810489856_2092243300810489857_2092243300810489858"

  defmodule StubAnalyzeLLM do
    def resolve(_agent_id), do: {:ok, %{provider: "mock", model: "mock-model"}}
  end

  defmodule TenantAnalyzeLLM do
    def resolve(_agent_id),
      do: {:ok, %{"provider" => "mock", "model" => "mock-model", "credential_scope" => "tenant"}}
  end

  defmodule OwnerGroups do
    def list(_tenant_id), do: []

    def get(group_id, _tenant_id) do
      case SystemsRuntime.get_env(:salix_agent, :task_title_refiner_test_owner) do
        nil ->
          {:error, :not_found}

        account ->
          {:ok, %{"group_id" => group_id, "billing_owner" => %{"billing_account_id" => account}}}
      end
    end
  end

  defmodule CapturingLLM do
    def complete(_messages, _tools, opts, _identity) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.get_env(:salix_agent, :task_title_refiner_test_pid),
        {:captured_opts, opts}
      )

      {:final, ~s({"should_update": true, "title": "标题：修复 iOS 登录超时。"})}
    end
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

  describe "refine/3 billing attribution and LLM call" do
    setup do
      prev_group_ctx = SystemsRuntime.fetch_env(:salix_agent, :group_context_mod)
      prev_owner = SystemsRuntime.fetch_env(:salix_agent, :task_title_refiner_test_owner)
      prev_pid = SystemsRuntime.fetch_env(:salix_agent, :task_title_refiner_test_pid)

      SystemsRuntime.put_env(:salix_agent, :group_context_mod, OwnerGroups)
      SystemsRuntime.put_env(:salix_agent, :task_title_refiner_test_owner, "ba-group-title")

      SystemsRuntime.put_env(
        :salix_agent,
        :task_title_refiner_test_pid,
        SystemsRuntime.Proc.self()
      )

      on_exit(fn ->
        for {key, prev} <- [
              {:group_context_mod, prev_group_ctx},
              {:task_title_refiner_test_owner, prev_owner},
              {:task_title_refiner_test_pid, prev_pid}
            ] do
          case prev do
            {:ok, value} -> SystemsRuntime.put_env(:salix_agent, key, value)
            :error -> SystemsRuntime.delete_env(:salix_agent, key)
          end
        end
      end)

      request = %{
        current_title: "Draft task",
        transcript: "User: iOS sign-in keeps timing out on staging",
        refinements: 0
      }

      identity = %{
        tenant_id: SalixStore.Ids.tenant_id_from_agent!(@agent),
        agent_id: @agent,
        conversation_id: "cnv_test"
      }

      {:ok, request: request, identity: identity}
    end

    test "resolves group billing_owner, calls LLM, and returns sanitized refined title", %{
      request: request,
      identity: identity
    } do
      assert {:ok, {:update, "修复 iOS 登录超时"}} =
               TaskTitleRefiner.refine(request, identity,
                 analyze_llm: StubAnalyzeLLM,
                 llm: CapturingLLM
               )

      assert_received {:captured_opts, opts}
      assert opts["billing_context"]["billing_account_id"] == "ba-group-title"
      assert opts["billing_context"]["salix_tenant_id"] == identity.tenant_id
      assert opts["billing_context"]["salix_agent_id"] == @agent
      assert opts["billing_context"]["conversation_id"] == "cnv_test"
      assert opts["entrypoint"] == "task_title_refinement"
      assert opts["actor_type"] == "system"
    end

    test "fails closed on platform route without billing_owner and allows tenant-funded route", %{
      request: request,
      identity: identity
    } do
      SystemsRuntime.delete_env(:salix_agent, :task_title_refiner_test_owner)

      assert {:error, :billing_owner_missing} =
               TaskTitleRefiner.refine(request, identity,
                 analyze_llm: StubAnalyzeLLM,
                 llm: CapturingLLM
               )

      refute_received {:captured_opts, _}

      assert {:ok, {:update, "修复 iOS 登录超时"}} =
               TaskTitleRefiner.refine(request, identity,
                 analyze_llm: TenantAnalyzeLLM,
                 llm: CapturingLLM
               )

      assert_received {:captured_opts, opts}
      refute Map.has_key?(opts["billing_context"], "billing_account_id")
    end
  end
end
