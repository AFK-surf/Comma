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

  test "SystemPromptDump aligns router disabled tools and unrendered skills_chars with RoundConfig" do
    router =
      SalixAgent.SystemPromptDump.describe(
        role: "router",
        cloud_vm_retired: true,
        with_screens: true,
        builtin_skills: true,
        agent_prompt: nil
      )

    base_ctx =
      SalixAgent.PolicyDecoder.ordinary_defaults()
      |> Map.merge(%{
        disabled_tools: [],
        recommendation_policy: :ordinary,
        cloud_vm_retired: true
      })

    unfiltered_disclosure = ToolDisclosure.materialize_static("router", :internal, base_ctx)

    expected_disclosure =
      ToolDisclosure.materialize_static(
        "router",
        :internal,
        %{base_ctx | disabled_tools: ToolPolicy.role_disabled_tools("router")}
      )

    assert router["sections"]["listed_tools"] ==
             length(ToolDisclosure.listed_tools(expected_disclosure))

    assert router["sections"]["tool_disclosure_chars"] ==
             String.length(ToolDisclosure.prompt_section(expected_disclosure, :internal))

    assert router["sections"]["listed_tools"] <
             length(ToolDisclosure.listed_tools(unfiltered_disclosure))

    triage =
      SalixAgent.SystemPromptDump.describe(
        role: "worker",
        cloud_vm_retired: true,
        triage: true,
        builtin_skills: true,
        agent_prompt: nil
      )

    assert triage["sections"]["skills_chars"] == 0

    assert triage["sections"]["prose_chars"] ==
             triage["chars"] - triage["sections"]["tool_disclosure_chars"]

    meeting =
      SalixAgent.SystemPromptDump.describe(
        role: "meeting",
        include_skill: true,
        builtin_skills: true,
        agent_prompt: nil
      )

    assert meeting["sections"]["skills_chars"] == 0
  end

  test "team workspaces omit compatibility checks while personal workspaces keep them" do
    ctx = SalixAgent.TestSupport.with_plugin_projection(%{agent_id: "worker-agent"})
    disclosure = ToolDisclosure.materialize_static("worker", :internal, ctx)
    marker = "UNIQUE_AGENT_INSTRUCTIONS_MARKER"
    prompts = %{"system_prompt" => marker}

    personal =
      ToolPolicy.compose_session_prompt(
        "worker",
        prompts,
        nil,
        :internal,
        Map.put(disclosure, "workspace_kind", "personal"),
        nil
      )

    team =
      ToolPolicy.compose_session_prompt(
        "worker",
        prompts,
        nil,
        :internal,
        Map.put(disclosure, "workspace_kind", "team"),
        nil
      )

    [_, personal_tail] = String.split(personal, marker, parts: 2)
    [_, team_tail] = String.split(team, marker, parts: 2)
    assert byte_size(team_tail) < byte_size(personal_tail)
  end

  test "router task requests sub-sections gate independently on callable report, sender, and collaboration tools" do
    base_disclosure = %{
      "tools" => [],
      "cloud_vm_retired" => true
    }

    tool = fn name ->
      %{"name" => name, "callable" => true, "prompt_visibility" => "hidden"}
    end

    base_prompt =
      ToolPolicy.compose_session_prompt("router", %{}, nil, :internal, base_disclosure, nil)

    # task.request_create alone does not inject report/sender/collaboration rules.
    create_only_prompt =
      ToolPolicy.compose_session_prompt(
        "router",
        %{},
        nil,
        :internal,
        Map.put(base_disclosure, "tools", [tool.("task.request_create")]),
        nil
      )

    assert create_only_prompt == base_prompt

    # Disabling task.request_create while keeping task_request.report preserves report rules.
    report_prompt =
      ToolPolicy.compose_session_prompt(
        "router",
        %{},
        nil,
        :internal,
        Map.put(base_disclosure, "tools", [tool.("task_request.report")]),
        nil
      )

    assert byte_size(report_prompt) > byte_size(base_prompt)
    assert String.contains?(report_prompt, "task_request.report")
    refute String.contains?(report_prompt, "task_request.list")
    refute String.contains?(report_prompt, "collaboration.list")

    sender_prompt =
      ToolPolicy.compose_session_prompt(
        "router",
        %{},
        nil,
        :internal,
        Map.put(base_disclosure, "tools", [tool.("task_request.list")]),
        nil
      )

    assert byte_size(sender_prompt) > byte_size(base_prompt)
    assert String.contains?(sender_prompt, "task_request.list")
    refute String.contains?(sender_prompt, "task_request.report")
    refute String.contains?(sender_prompt, "collaboration.list")

    collab_prompt =
      ToolPolicy.compose_session_prompt(
        "router",
        %{},
        nil,
        :internal,
        Map.put(base_disclosure, "tools", [tool.("collaboration.list")]),
        nil
      )

    assert byte_size(collab_prompt) > byte_size(base_prompt)
    assert String.contains?(collab_prompt, "collaboration.list")
    refute String.contains?(collab_prompt, "task_request.report")
    refute String.contains?(collab_prompt, "task_request.list")

    # Stillfail lookup and cmft_workspace coding placement hooks.
    station_prompt =
      ToolPolicy.compose_session_prompt(
        "router",
        %{},
        nil,
        :internal,
        Map.put(base_disclosure, "tools", [tool.("station.list")]),
        nil
      )

    cmft_prompt =
      ToolPolicy.compose_session_prompt(
        "router",
        %{},
        nil,
        :internal,
        Map.put(base_disclosure, "cmft_workspace", true),
        nil
      )

    assert byte_size(station_prompt) > byte_size(base_prompt)
    assert cmft_prompt != base_prompt
    assert cmft_prompt != station_prompt
  end

  test "external worker full session prompt omits internal wait_for and end_turn controls while internal keeps them" do
    ctx = SalixAgent.TestSupport.with_plugin_projection(%{agent_id: "worker-agent"})
    internal_disclosure = ToolDisclosure.materialize_static("worker", :internal, ctx)
    external_disclosure = ToolDisclosure.materialize_static("worker", :external, ctx)

    internal_prompt =
      ToolPolicy.compose_session_prompt("worker", %{}, nil, :internal, internal_disclosure, nil)

    external_prompt =
      ToolPolicy.compose_session_prompt("worker", %{}, nil, :external, external_disclosure, nil)

    assert String.contains?(internal_prompt, "wait_for")
    assert String.contains?(internal_prompt, "end_turn")
    refute String.contains?(external_prompt, "wait_for")
    refute String.contains?(external_prompt, "end_turn")
  end

  test "bound cmft_workspace external Worker omits cloud_vm_retired and child-task sections without affecting internal Workers" do
    base_disclosure = %{
      "tools" => [],
      "cloud_vm_retired" => true
    }

    cloud_or_station_worker =
      ToolPolicy.compose_session_prompt("worker", %{}, nil, :external, base_disclosure, nil)

    explicit_false_worker =
      ToolPolicy.compose_session_prompt(
        "worker",
        %{},
        nil,
        :external,
        Map.put(base_disclosure, "cmft_workspace", false),
        nil
      )

    bound_workspace_worker =
      ToolPolicy.compose_session_prompt(
        "worker",
        %{},
        nil,
        :external,
        Map.put(base_disclosure, "cmft_workspace", true),
        nil
      )

    bound_workspace_non_retired_worker =
      ToolPolicy.compose_session_prompt(
        "worker",
        %{},
        nil,
        :external,
        %{"tools" => [], "cloud_vm_retired" => false, "cmft_workspace" => true},
        nil
      )

    non_retired_worker =
      ToolPolicy.compose_session_prompt(
        "worker",
        %{},
        nil,
        :external,
        %{"tools" => [], "cloud_vm_retired" => false},
        nil
      )

    internal_default_worker =
      ToolPolicy.compose_session_prompt("worker", %{}, nil, :internal, base_disclosure, nil)

    internal_cmft_flag_worker =
      ToolPolicy.compose_session_prompt(
        "worker",
        %{},
        nil,
        :internal,
        Map.put(base_disclosure, "cmft_workspace", true),
        nil
      )

    assert cloud_or_station_worker == explicit_false_worker
    assert bound_workspace_worker == bound_workspace_non_retired_worker
    assert byte_size(bound_workspace_worker) < byte_size(non_retired_worker)
    assert byte_size(non_retired_worker) < byte_size(cloud_or_station_worker)
    assert internal_cmft_flag_worker == internal_default_worker
  end

  test "ToolDisclosure propagates intelligent_ui_enabled and aligns ui.create schema with Router Home Spaces prompt" do
    base_ctx =
      %{
        agent_id: "policy-iui-gate",
        home_spaces_enabled: true
      }
      |> SalixAgent.TestSupport.with_plugin_projection()

    disc_off =
      ToolDisclosure.materialize(
        "router",
        :internal,
        Map.put(base_ctx, :intelligent_ui_enabled, false)
      )

    disc_on =
      ToolDisclosure.materialize(
        "router",
        :internal,
        Map.put(base_ctx, :intelligent_ui_enabled, true)
      )

    assert disc_off["intelligent_ui_enabled"] == false
    assert disc_on["intelligent_ui_enabled"] == true

    ui_off = Enum.find(disc_off["tools"], &(&1["name"] == "ui.create"))
    ui_on = Enum.find(disc_on["tools"], &(&1["name"] == "ui.create"))
    props_off = ToolDisclosure.entry_schema(ui_off)["properties"]
    props_on = ToolDisclosure.entry_schema(ui_on)["properties"]

    refute Map.has_key?(props_off, "code")
    assert Map.has_key?(props_off, "view")
    assert Map.has_key?(props_on, "code")

    off_prompt = ToolPolicy.compose_session_prompt("router", %{}, nil, :internal, disc_off, nil)
    on_prompt = ToolPolicy.compose_session_prompt("router", %{}, nil, :internal, disc_on, nil)
    assert off_prompt != on_prompt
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
