defmodule SalixAgent.CrossSwarmAskPolicyTest do
  @moduledoc """
  The tool boundary of the Worker that answers cross-Swarm asks
  (`SalixAgent.CrossSwarmAskPolicy`): it reads and answers in its Task, and
  every write, message, web call, Task, Loop, sandbox, credential or ask is refused at
  dispatch, while the Group's other Workers keep their tools.
  """

  use SystemsClock.Case, async: false

  alias SalixAgent.{CrossSwarmAskPolicy, RoundConfig, SessionToolDispatch}
  alias SalixStore.Ids

  setup do
    previous_store = SystemsRuntime.get_env(:salix_store, :s3_backend)
    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
    start_supervised!(SalixStore.S3.Fake)

    on_exit(fn ->
      SalixAgent.TestSupport.stop_all_agents()

      if previous_store,
        do: SystemsRuntime.put_env(:salix_store, :s3_backend, previous_store),
        else: SystemsRuntime.delete_env(:salix_store, :s3_backend)
    end)

    tenant_id = SalixAgent.TestSupport.new_tenant_id()
    group_id = Ids.new_group_id(tenant_id)
    SalixAgent.TestSupport.create_control_group!(group_id)

    ask_worker =
      SalixAgent.TestSupport.create_control_agent_in_group!(tenant_id, group_id, %{
        role: "worker",
        purpose: CrossSwarmAskPolicy.purpose()
      })

    plain =
      SalixAgent.TestSupport.create_control_agent_in_group!(tenant_id, group_id, %{
        role: "worker"
      })

    %{ask_worker: ask_worker, plain: plain}
  end

  @refused [
    {"memory.write", %{"path" => "/memory/MEMORY.md", "content" => "x"}},
    {"fs.write_file", %{"path" => "/notes.md", "content" => "x"}},
    {"fs.edit_file", %{"path" => "/notes.md", "old" => "a", "new" => "b"}},
    {"fs.delete_file", %{"path" => "/notes.md"}},
    {"skill.create", %{"name" => "x"}},
    {"im_api.feishu.send_message", %{"chat_id" => "oc_1", "text" => "x"}},
    {"im_api.internal.task.create", %{"content" => "x"}},
    {"loop.build", %{}},
    {"schedule.create", %{}},
    {"cloud_vm.start", %{}},
    {"station.list", %{}},
    {"oauth.list_credentials", %{}},
    {"oauth.request_authorization", %{}},
    {"mcp_manager.definition_create", %{}},
    {"web.http_request", %{"url" => "https://example.com", "method" => "POST"}},
    {"web.search", %{"query" => "secret"}},
    {"web.read_pages", %{"urls" => ["https://example.com/?q=secret"]}},
    {"swarm.ask_department", %{"project_id" => "p", "question" => "q"}}
  ]

  test "the ask Worker is offered and runs only reads and its answer", ctx do
    {:ok, config} =
      RoundConfig.build_runtime_session_config(ctx.ask_worker["agent_id"], "worker", %{})

    assert config.tool_disclosure["cross_swarm_ask_policy"] == "read_only"
    names = Enum.map(config.tool_disclosure["tools"], & &1["name"])
    assert "fs.read_file" in names

    allowed = ~w(help tool_call.get_result tool_call.get_status tool_call.cancel
                 fs.read_file fs.list_files fs.stat_file fs.glob fs.grep
                 im_api.internal.send_message)

    assert names -- allowed == []

    # Each refused call is stopped at dispatch, whatever the model sends.
    call_ctx = round_ctx(ctx.ask_worker, config)

    for {{name, args}, index} <- Enum.with_index(@refused) do
      [result] =
        SessionToolDispatch.execute(
          [%{"id" => "call_#{index}", "name" => name, "args" => args}],
          call_ctx
        )

      assert result.error, name
      assert {:error, :blocked} = CrossSwarmAskPolicy.authorize_call(call_ctx, name, args)
    end

    assert :ok = CrossSwarmAskPolicy.authorize_call(call_ctx, "fs.read_file", %{"path" => "/a"})

    # A policy value that cannot be read allows nothing.
    refute CrossSwarmAskPolicy.allowed_tool?(%{cross_swarm_ask_policy: "bogus"}, "web.search")
  end

  test "the Group's other Workers keep their tools", ctx do
    {:ok, config} =
      RoundConfig.build_runtime_session_config(ctx.plain["agent_id"], "worker", %{})

    assert config.tool_disclosure["cross_swarm_ask_policy"] == "ordinary"
    names = Enum.map(config.tool_disclosure["tools"], & &1["name"])
    assert "fs.write_file" in names

    assert :ok =
             CrossSwarmAskPolicy.authorize_call(
               round_ctx(ctx.plain, config),
               "fs.write_file",
               %{}
             )
  end

  test "the purpose and the settings that widen tools stay fixed", ctx do
    agent_id = ctx.ask_worker["agent_id"]

    for attrs <- [%{"purpose" => "general"}, %{"disabled_tools" => []}] do
      assert {:error, {:bad_request, _}} = SalixAgent.AgentControl.configure(agent_id, attrs)
    end
  end

  defp round_ctx(agent, config) do
    %{
      agent_id: agent["agent_id"],
      session_id: "ses_cross_swarm_ask",
      role: "worker",
      runtime_kind: :internal,
      tool_disclosure: config.tool_disclosure,
      cross_swarm_ask_policy: config.tool_disclosure["cross_swarm_ask_policy"],
      visible_reply_guard: :clean,
      visible_reply_phase: :clean
    }
  end
end
