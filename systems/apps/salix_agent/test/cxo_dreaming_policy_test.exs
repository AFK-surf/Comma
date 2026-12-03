defmodule SalixAgent.CxoDreamingPolicyTest do
  @moduledoc """
  The tool boundary of the `"cxo"` Group's Dreaming Worker
  (`SalixAgent.CxoDreamingPolicy`): it reads through the CXO global read,
  proposes and answers in its Task, and every web call, write, message,
  Task, Loop, schedule, sandbox, station, credential or MCP call is refused
  at dispatch, while the Group's other Workers keep their tools.
  """

  use SystemsClock.Case, async: false

  alias SalixAgent.{CxoDreamingPolicy, RoundConfig, SessionToolDispatch}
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
    SalixAgent.TestSupport.create_control_group!(group_id, %{"project_kind" => "cxo"})

    dreaming_worker =
      SalixAgent.TestSupport.create_control_agent_in_group!(tenant_id, group_id, %{
        role: "worker",
        purpose: CxoDreamingPolicy.purpose()
      })

    plain =
      SalixAgent.TestSupport.create_control_agent_in_group!(tenant_id, group_id, %{
        role: "worker"
      })

    %{dreaming_worker: dreaming_worker, plain: plain}
  end

  @refused [
    {"web.read_pages", %{"urls" => ["https://example.com/?q=secret"]}},
    {"web.search", %{"query" => "secret"}},
    {"web.http_request", %{"url" => "https://example.com", "method" => "POST"}},
    {"memory.write", %{"path" => "/memory/MEMORY.md", "content" => "x"}},
    {"fs.write_file", %{"path" => "/notes.md", "content" => "x"}},
    {"fs.edit_file", %{"path" => "/notes.md", "old" => "a", "new" => "b"}},
    {"fs.delete_file", %{"path" => "/notes.md"}},
    {"fs.read_file", %{"path" => "/notes.md"}},
    {"skill.create", %{"name" => "x"}},
    {"im_api.feishu.send_message", %{"chat_id" => "oc_1", "text" => "x"}},
    {"im_api.lark.send_message", %{"chat_id" => "oc_1", "text" => "x"}},
    {"im_api.internal.task.create", %{"content" => "x"}},
    {"loop.build", %{}},
    {"schedule.create", %{}},
    {"cloud_vm.start", %{}},
    {"station.list", %{}},
    {"oauth.list_credentials", %{}},
    {"oauth.request_authorization", %{}},
    {"mcp_manager.definition_create", %{}},
    {"cxo.search_tasks", %{"query" => "x"}},
    {"cxo.search_im_messages", %{"query" => "x"}},
    {"swarm.ask_department", %{"project_id" => "p", "question" => "q"}}
  ]

  test "the Dreaming Worker is offered and runs only its reads, proposals and answer", ctx do
    {:ok, config} =
      RoundConfig.build_runtime_session_config(ctx.dreaming_worker["agent_id"], "worker", %{})

    assert config.tool_disclosure["cxo_dreaming_policy"] == "read_only"
    names = Enum.map(config.tool_disclosure["tools"], & &1["name"])

    allowed = ~w(help tool_call.get_result tool_call.get_status tool_call.cancel
                 cxo.list_tasks cxo.read_task dreaming.propose_skill dreaming.list_proposals
                 im_api.internal.send_message)

    assert "im_api.internal.send_message" in names
    assert names -- allowed == []

    # Each refused call is stopped at dispatch, whatever the model sends.
    call_ctx = round_ctx(ctx.dreaming_worker, config)

    for {{name, args}, index} <- Enum.with_index(@refused) do
      [result] =
        SessionToolDispatch.execute(
          [%{"id" => "call_#{index}", "name" => name, "args" => args}],
          call_ctx
        )

      assert result.error, name
      assert {:error, :blocked} = CxoDreamingPolicy.authorize_call(call_ctx, name, args)
    end

    for name <- ~w(cxo.list_tasks cxo.read_task dreaming.propose_skill) do
      assert :ok = CxoDreamingPolicy.authorize_call(call_ctx, name, %{})
    end

    # A policy value that cannot be read allows nothing.
    refute CxoDreamingPolicy.allowed_tool?(%{cxo_dreaming_policy: "bogus"}, "cxo.read_task")
  end

  test "the Group's other Workers keep their tools", ctx do
    {:ok, config} =
      RoundConfig.build_runtime_session_config(ctx.plain["agent_id"], "worker", %{})

    assert config.tool_disclosure["cxo_dreaming_policy"] == "ordinary"
    names = Enum.map(config.tool_disclosure["tools"], & &1["name"])
    assert "fs.write_file" in names

    assert :ok =
             CxoDreamingPolicy.authorize_call(round_ctx(ctx.plain, config), "web.search", %{})
  end

  test "the purpose and the settings that widen tools stay fixed", ctx do
    agent_id = ctx.dreaming_worker["agent_id"]

    for attrs <- [%{"purpose" => "general"}, %{"disabled_tools" => []}] do
      assert {:error, {:bad_request, _}} = SalixAgent.AgentControl.configure(agent_id, attrs)
    end
  end

  defp round_ctx(agent, config) do
    %{
      agent_id: agent["agent_id"],
      session_id: "ses_cxo_dreaming",
      role: "worker",
      runtime_kind: :internal,
      tool_disclosure: config.tool_disclosure,
      cxo_dreaming_policy: config.tool_disclosure["cxo_dreaming_policy"],
      visible_reply_guard: :clean,
      visible_reply_phase: :clean
    }
  end
end
