defmodule SalixAgent.ToolPolicyTest do
  @moduledoc """
  Role tool assembly for router and worker agents: static registry role
  eligibility, global IM provider tools, and role system-prompt selection.
  Pure — no S3, no rounds.
  """
  use SystemsClock.Case, async: false

  alias SalixAgent.{ToolDisclosure, ToolPolicy, Tools}

  # ---- exclusion tables ----

  # ---- static role eligibility ----

  @memory_names ["memory.get", "memory.search", "memory.write", "memory.ask_worker"]

  test "router-only registry tools are selected by role eligibility" do
    worker_names = callable_names("worker")
    router_names = callable_names("router")

    assert @memory_names -- router_names == []
    assert "agent.list" in router_names
    refute "task.list" in router_names
    refute "task.create" in router_names
    refute "task.update" in router_names
    refute "task.cancel" in router_names
    refute "task.resolve_block" in router_names
    assert "agent.create_worker" in router_names

    assert Enum.all?(@memory_names, &(&1 not in worker_names))
    refute "agent.list" in worker_names
    refute "task.list" in worker_names
    refute "task.create" in worker_names
    refute "task.update" in worker_names
    refute "task.cancel" in worker_names
    refute "task.resolve_block" in worker_names
    refute "task.complete_gate" in worker_names
    refute "task.complete_gate" in router_names
    refute "agent.create_worker" in worker_names
  end

  test "unknown names still return disclosure guidance" do
    agent_id = SalixAgent.TestSupport.new_agent_id()
    ctx = tool_ctx(agent_id, "worker", :internal)

    for name <- [
          "no_such_tool",
          "task.create",
          "task.update",
          "task.complete_gate",
          "task.cancel",
          "task.resolve_block"
        ] do
      [res] = Tools.execute([%{"id" => "u1", "name" => name, "args" => %{}}], ctx)
      assert res.status == "guidance"
      assert res.error == false
      assert Jason.decode!(res.content)["error"] == "tool is not callable in this session"
    end
  end

  # ---- role system prompt ----

  test "prepend_prompt: configured prompt joins the FIRST summary-role message" do
    messages = [
      %{id: 0, role: "summary", content: "old summary"},
      %{id: 5, role: "user", content: "hi"}
    ]

    prompts = %{"router_system_prompt" => "route!", "system_prompt" => "base"}

    router_prompt = session_prompt("router", prompts)

    assert [%{role: "summary", content: router_content} | ^messages] =
             ToolPolicy.prepend_prompt_snapshot(messages, router_prompt)

    assert router_content == router_prompt
    assert router_content =~ "route!"

    worker_prompt = session_prompt("worker", prompts)

    assert [%{role: "summary", content: worker_content} | ^messages] =
             ToolPolicy.prepend_prompt_snapshot(messages, worker_prompt)

    assert worker_content == worker_prompt
    assert worker_content =~ "base"
  end

  test "proactive watch and act read schema admits web.search and web.read_pages alongside connected sources" do
    {"proactive.watch", _desc, schema, _fun, _timeout, _opts} =
      Enum.find(SalixAgent.Tools.Proactive.defs(), &(elem(&1, 0) == "proactive.watch"))

    pattern = get_in(schema, ["properties", "source", "properties", "tool", "pattern"])
    re = Regex.compile!(pattern)

    for allowed <- [
          "composio.execute",
          "im_api.internal.read_conversation",
          "recommendation.read",
          "web.search",
          "web.read_pages",
          "mcp.slack.conversations_replies",
          "mcp.github.get_pull_request"
        ] do
      assert Regex.match?(re, allowed), "expected #{allowed} to match proactive read schema"
    end

    for rejected <- ["bash", "web.fetch", "mcp.unknown.read"] do
      refute Regex.match?(re, rejected),
             "expected #{rejected} to be rejected by proactive read schema"
    end
  end

  # `SalixAgent.SwarmGovernance`: a Router of a Group under strict Swarm
  # governance gets one more section, after its agent instructions, so they
  # cannot override it; any other Router's prompt is unchanged.
  test "a governed Router's added identity section comes after its instructions" do
    ctx = SalixAgent.TestSupport.with_plugin_projection(%{agent_id: "router-agent"})
    disclosure = ToolDisclosure.materialize("router", :internal, ctx)
    instructions = "You are Ada, the sales assistant."
    prompts = %{"router_system_prompt" => instructions}

    plain = ToolPolicy.session_prompt("router", prompts, nil, :internal, disclosure)

    governed =
      ToolPolicy.session_prompt(
        "router",
        prompts,
        nil,
        :internal,
        Map.put(disclosure, "strict_governance", true)
      )

    assert plain ==
             ToolPolicy.session_prompt(
               "router",
               prompts,
               nil,
               :internal,
               Map.put(disclosure, "strict_governance", false)
             )

    # The governed prompt is the plain one with one block inserted.
    prefix = :binary.longest_common_prefix([plain, governed])
    suffix = :binary.longest_common_suffix([plain, governed])
    assert prefix + suffix >= byte_size(plain)
    assert byte_size(governed) > byte_size(plain)

    {at, _} = :binary.match(governed, instructions)
    assert at + byte_size(instructions) <= prefix
  end

  test "meeting role has no tools, preserves its custom system prompt, and ignores skill sections" do
    ctx = SalixAgent.TestSupport.with_plugin_projection(%{agent_id: "meeting-agent"})
    disclosure = ToolDisclosure.materialize("meeting", :internal, ctx)

    assert disclosure["tools"] == []
    assert ToolPolicy.specs_for("meeting") == []

    with_skills =
      ToolPolicy.compose_session_prompt(
        "meeting",
        %{"system_prompt" => "Summarize the meeting."},
        "meeting-agent",
        :internal,
        disclosure,
        "Available skills:\n- example"
      )

    without_skills =
      ToolPolicy.compose_session_prompt(
        "meeting",
        %{"system_prompt" => "Summarize the meeting."},
        "meeting-agent",
        :internal,
        disclosure,
        nil
      )

    assert with_skills =~ "Summarize the meeting."
    assert with_skills == without_skills
  end

  test "guest Router restricts tool disclosure to guest-allowed capabilities" do
    im_entries =
      Enum.map(~w(im_api.internal.task.create im_api.internal.read_conversation), fn name ->
        %{
          "name" => name,
          "summary" => "Summary for #{name}.",
          "input_schema" => %{"type" => "object"}
        }
      end)

    guest_ctx =
      SalixAgent.TestSupport.with_plugin_projection(%{
        agent_id: "guest-agent",
        guest_policy: :restricted
      })

    ordinary_ctx =
      SalixAgent.TestSupport.with_plugin_projection(%{
        agent_id: "ordinary-agent",
        guest_policy: :ordinary
      })

    guest_disclosure =
      ToolDisclosure.materialize_prepared("router", :internal, guest_ctx, im_entries, [])

    ordinary_disclosure =
      ToolDisclosure.materialize_prepared("router", :internal, ordinary_ctx, im_entries, [])

    guest_callable =
      for %{"callable" => true, "name" => name} <- guest_disclosure["tools"], do: name

    ordinary_callable =
      for %{"callable" => true, "name" => name} <- ordinary_disclosure["tools"], do: name

    for restricted <-
          ~w(im_api.internal.task.create device.list skill.create plugin.request_install) do
      assert restricted in ordinary_callable, restricted
      refute restricted in guest_callable, restricted
    end

    for allowed <- ~w(history.search memory.search im_api.internal.read_conversation) do
      assert allowed in guest_callable, allowed
    end
  end

  test "router_sandbox static system prompt stays within size budget" do
    desc =
      SalixAgent.SystemPromptDump.describe(
        role: "router",
        cloud_vm_retired: true,
        with_screens: true,
        builtin_skills: true,
        agent_prompt: nil
      )

    # Guardrail against static prompt prose bloat (ToolDisclosure + BuiltinSkills are ~35.5 KB
    # including inline declarative ui.create).
    assert desc["sections"]["prose_chars"] <= 34_000
    assert desc["bytes"] <= 71_680
  end

  defp callable_names(role) do
    ctx = SalixAgent.TestSupport.with_plugin_projection(%{agent_id: "policy-agent"})
    disclosure = ToolDisclosure.materialize(role, :internal, ctx)

    for %{"callable" => true, "name" => name} <- disclosure["tools"], do: name
  end

  defp session_prompt(role, prompts) do
    ctx = SalixAgent.TestSupport.with_plugin_projection(%{agent_id: "policy-agent"})
    disclosure = ToolDisclosure.materialize(role, :internal, ctx)
    ToolPolicy.session_prompt(role, prompts, nil, :internal, disclosure)
  end

  defp tool_ctx(agent_id, role, runtime_kind) do
    ctx =
      %{agent_id: agent_id, session_id: "s1", role: role, runtime_kind: runtime_kind}
      |> SalixAgent.TestSupport.with_plugin_projection()

    disclosure = ToolDisclosure.materialize(role, runtime_kind, ctx)
    Map.put(ctx, :tool_disclosure, disclosure)
  end
end
