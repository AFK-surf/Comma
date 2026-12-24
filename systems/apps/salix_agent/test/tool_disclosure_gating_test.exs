defmodule SalixAgent.ToolDisclosureGatingTest do
  @moduledoc """
  Tool disclosure behavior that the prompt and help depend on: the revision
  that refreshes a stored prompt, the size of what sessions copy, help for
  tools without prompt schemas, and prompt prefixes that discovery does not
  change.
  """
  use SystemsClock.Case, async: false

  alias SalixAgent.ToolDisclosure

  defmodule MediaStubResolver do
    @behaviour SalixAgent.MediaResolver
    @impl true
    def resolve(_agent), do: SystemsRuntime.get_env(:salix_agent, :gating_media_stub)
  end

  setup do
    prev =
      Map.new(
        [:media_resolver, :gating_media_stub],
        &{&1, SystemsRuntime.get_env(:salix_agent, &1)}
      )

    on_exit(fn ->
      Enum.each(prev, fn
        {key, nil} -> SystemsRuntime.delete_env(:salix_agent, key)
        {key, value} -> SystemsRuntime.put_env(:salix_agent, key, value)
      end)
    end)

    :ok
  end

  test "only a direct Task Worker gets the compact catalog and disabled tools stay unavailable" do
    origin = %{
      "provider" => "internal",
      "conversation_id" => "cnv1_task",
      "conversation_kind" => "agent_task",
      "quick_cua_direct" => true,
      "voice_cua_mode" => true
    }

    catalog = fn role, origins, disabled ->
      ToolDisclosure.materialize_static(
        role,
        :internal,
        SalixAgent.PolicyDecoder.with_ordinary_defaults(%{
          trusted_origins: origins,
          disabled_tools: disabled
        })
      )
    end

    regular = catalog.("worker", [], [])
    router = catalog.("router", [], [])
    assert catalog.("router", [origin], []) == router
    assert catalog.("worker", [Map.delete(origin, "quick_cua_direct")], []) == regular
    assert catalog.("worker", [origin, %{"provider" => "internal"}], []) == regular

    direct = catalog.("worker", [origin], [])
    assert ToolDisclosure.callable?(%{tool_disclosure: direct}, "env.exec")
    denied = catalog.("worker", [origin], ["env.exec"])
    refute ToolDisclosure.callable?(%{tool_disclosure: denied}, "env.exec")
    refute ToolDisclosure.prompt_section(denied) =~ "env.exec"
    assert ToolDisclosure.prompt_section(denied) =~ "env.computer_use"
    assert is_nil(ToolDisclosure.prompt_section(Map.put(direct, "tools", [])))
  end

  test "direct calls expose parameters without copying live provider data into the prompt" do
    params = %{
      "env.computer_use" => ~w(device_id action thinking args environment),
      "im_api.internal.send_message" => ~w(connect_id conversation_id content),
      "im_api.voice.present_file" => ~w(connect_id device_id path label),
      "tool_call.get_result" => ~w(result_ref tool_call_id offset limit)
    }

    tools =
      for name <- Map.keys(params) do
        %{"name" => name, "callable" => true, "summary" => "device_live_42"}
      end

    prompt = ToolDisclosure.prompt_section(%{"quick_cua" => true, "tools" => tools})
    refute prompt =~ "device_live_42"

    for {name, keys} <- params do
      line = Enum.find(String.split(prompt, "\n"), &String.starts_with?(&1, "- #{name}: Params:"))
      assert line
      for key <- keys, do: assert(line =~ key)
    end
  end

  test "a capability the tenant has not configured is refused at dispatch" do
    SystemsRuntime.put_env(:salix_agent, :media_resolver, MediaStubResolver)
    SystemsRuntime.put_env(:salix_agent, :gating_media_stub, {:ok, %{}})

    ctx =
      SalixAgent.TestSupport.with_plugin_projection(%{
        agent_id: "agent-1",
        tenant_id: "tenant-1",
        session_id: "s1",
        role: "worker",
        runtime_kind: :internal,
        visible_reply_guard: :clean,
        visible_reply_phase: :clean
      })

    ctx = Map.put(ctx, :tool_disclosure, ToolDisclosure.materialize("worker", :internal, ctx))

    [result] =
      SalixAgent.SessionToolDispatch.execute(
        [%{"id" => "v1", "name" => "video.generate", "args" => %{"prompt" => "a cat"}}],
        ctx
      )

    assert %{"status" => "guidance", "error" => "tool is not callable in this session"} =
             Jason.decode!(result.content)
  end

  test "management and label tools are discovered on demand without changing the prefix" do
    label = %{
      "name" => "im_api.internal.label.list",
      "summary" => "List labels",
      "input_schema" => %{"type" => "object"}
    }

    runtime = :internal
    ctx = SalixAgent.TestSupport.with_plugin_projection(%{runtime_kind: runtime})
    disclosure = ToolDisclosure.materialize_prepared("router", runtime, ctx, [label], [])
    ctx = Map.put(ctx, :tool_disclosure, disclosure)
    prompt = ToolDisclosure.prompt_section(disclosure, runtime)

    for namespace <- ToolDisclosure.discovery_namespaces() do
      result = SalixAgent.Tools.help(%{"tool" => namespace}, ctx) |> Jason.decode!()
      assert result["tools"] != [], "#{runtime}: #{namespace}"

      for entry <- result["tools"] do
        assert %{"input_schema" => schema} =
                 SalixAgent.Tools.help(%{"tool" => entry["name"]}, ctx) |> Jason.decode!()

        assert is_map(schema)
      end
    end

    assert ToolDisclosure.prompt_section(disclosure, runtime) == prompt
    denied = Map.put(ctx, :tool_disclosure, %{"tools" => []})

    assert %{"tools" => []} =
             SalixAgent.Tools.help(%{"tool" => "calendar"}, denied) |> Jason.decode!()
  end

  test "a Router discovers Comma plugin install and task requests at summary visibility; plugin management stays on demand" do
    ctx = SalixAgent.TestSupport.with_plugin_projection(%{runtime_kind: :internal})
    disclosure = ToolDisclosure.materialize_static("router", :internal, ctx)
    visibility = Map.new(disclosure["tools"], &{&1["name"], &1["prompt_visibility"]})

    assert visibility["plugin.request_install"] == "summary"
    assert visibility["task.request_create"] == "summary"

    for name <- ~w(plugin.request_install task.request_create) do
      assert %{"input_schema" => schema} =
               SalixAgent.Tools.help(
                 %{"tool" => name},
                 Map.put(ctx, :tool_disclosure, disclosure)
               )
               |> Jason.decode!()

      assert is_map(schema)
    end

    management =
      ~w(plugin.definitions_list plugin.definition_create plugin.definition_update plugin.definition_get plugin.refs_put plugin.enable plugin.disable plugin.projection_get)

    for name <- management, do: assert(visibility[name] == "hidden", name)

    help =
      SalixAgent.Tools.help(%{"tool" => "plugin"}, Map.put(ctx, :tool_disclosure, disclosure))
      |> Jason.decode!()

    listed = Enum.map(help["tools"], & &1["name"])
    for name <- management, do: assert(name in listed, name)

    worker = ToolDisclosure.materialize_static("worker", :internal, ctx)
    refute Enum.any?(worker["tools"], &(&1["name"] == "plugin.request_install"))
  end

  test "triage_investigation workers pre-disclose triage tools and share a byte-identical system prompt across tasks" do
    triage_manual = ~w(
      im_api.internal.triage.read_source
      im_api.internal.triage.read_context
      im_api.internal.triage.read_memory
      im_api.internal.triage.complete
    )

    triage_summary = ~w(
      im_api.slack.get_channel_history
      im_api.slack.get_thread_replies
      im_api.slack.get_user_info
      im_api.slack.search
      im_api.slack.message_search
      im_api.internal.station_task.list
    )

    im_entries =
      Enum.map(triage_manual ++ triage_summary ++ ["im_api.slack.post_message"], fn name ->
        %{
          "name" => name,
          "summary" => "Summary for #{name}.",
          "manual" => "Manual for #{name}.",
          "input_schema" => %{"type" => "object"}
        }
      end)

    base_ctx =
      SalixAgent.TestSupport.with_plugin_projection(%{
        runtime_kind: :internal,
        llm_tool_envelope: true
      })

    triage_ctx_1 =
      Map.put(base_ctx, :trusted_origins, [
        %{"triage_investigation" => %{"conversation_id" => "conv_triage_1"}}
      ])

    triage_ctx_2 =
      Map.put(base_ctx, :trusted_origins, [
        %{"triage_investigation" => %{"conversation_id" => "conv_triage_2"}}
      ])

    disclosure_1 =
      ToolDisclosure.materialize_prepared("worker", :internal, triage_ctx_1, im_entries, [])

    disclosure_2 =
      ToolDisclosure.materialize_prepared("worker", :internal, triage_ctx_2, im_entries, [])

    assert disclosure_1["triage_investigation"] == true
    assert disclosure_2["triage_investigation"] == true

    visibility_by_name = Map.new(disclosure_1["tools"], &{&1["name"], &1["prompt_visibility"]})

    for name <- triage_manual do
      assert visibility_by_name[name] == "manual", name
    end

    for name <- triage_summary do
      assert visibility_by_name[name] == "summary", name
    end

    for name <-
          ~w(composio.list_connections composio.list_tools composio.get_tool composio.execute) do
      assert visibility_by_name[name] == "summary", name
    end

    assert visibility_by_name["im_api.slack.post_message"] == "hidden"

    # Non-triage worker tools stay callable and helpable, but stay hidden from
    # the initial uncached prompt listing.
    env_exec = Enum.find(disclosure_1["tools"], &(&1["name"] == "env.exec"))
    assert env_exec["prompt_visibility"] == "hidden"
    assert env_exec["callable"] == true
    assert env_exec["helpable"] == true

    prompt_1 =
      SalixAgent.ToolPolicy.session_prompt("worker", %{}, nil, :internal, disclosure_1, %{})

    prompt_2 =
      SalixAgent.ToolPolicy.session_prompt("worker", %{}, nil, :internal, disclosure_2, %{})

    assert prompt_1 == prompt_2
    assert prompt_1 =~ "im_api.slack.message_search"

    # Where the message index does not run, the operation is not disclosed.
    without_index =
      ToolDisclosure.materialize_prepared(
        "worker",
        :internal,
        triage_ctx_1,
        Enum.reject(im_entries, &(&1["name"] == "im_api.slack.message_search")),
        []
      )

    prompt_without_index =
      SalixAgent.ToolPolicy.session_prompt("worker", %{}, nil, :internal, without_index, %{})

    refute prompt_without_index =~ "im_api.slack.message_search"

    # Ordinary worker without triage_investigation grant
    ordinary_worker =
      ToolDisclosure.materialize_prepared("worker", :internal, base_ctx, im_entries, [])

    refute Map.has_key?(ordinary_worker, "triage_investigation")

    ordinary_vis = Map.new(ordinary_worker["tools"], &{&1["name"], &1["prompt_visibility"]})

    for name <- triage_manual ++ triage_summary ++ ["im_api.slack.post_message"] do
      assert ordinary_vis[name] == "hidden", name
    end

    ordinary_prompt =
      SalixAgent.ToolPolicy.session_prompt("worker", %{}, nil, :internal, ordinary_worker, %{})

    refute ordinary_prompt == prompt_1

    # Router even with triage_origins in ctx never gets worker triage pre-disclosure
    router_disclosure =
      ToolDisclosure.materialize_prepared("router", :internal, triage_ctx_1, im_entries, [])

    refute Map.has_key?(router_disclosure, "triage_investigation")

    router_vis = Map.new(router_disclosure["tools"], &{&1["name"], &1["prompt_visibility"]})

    for name <- triage_manual ++ triage_summary ++ ["im_api.slack.post_message"] do
      assert router_vis[name] == "hidden", name
    end
  end

  test "ordinary Routers pre-disclose core internal Task lookup tools at summary visibility while Workers keep them hidden" do
    router_core = ~w(
      im_api.internal.task.list
      im_api.internal.search_conversations
      im_api.internal.read_conversation
    )

    other_im = ~w(
      im_api.internal.station_task.list
      im_api.slack.post_message
    )

    im_entries =
      Enum.map(router_core ++ other_im, fn name ->
        %{
          "name" => name,
          "summary" => "Summary for #{name}.",
          "manual" => "Manual for #{name}.",
          "input_schema" => %{"type" => "object"}
        }
      end)

    ctx = SalixAgent.TestSupport.with_plugin_projection(%{runtime_kind: :internal})

    router_disclosure =
      ToolDisclosure.materialize_prepared("router", :internal, ctx, im_entries, [])

    router_vis = Map.new(router_disclosure["tools"], &{&1["name"], &1["prompt_visibility"]})

    for name <- router_core do
      assert router_vis[name] == "summary", name
    end

    for name <- other_im do
      assert router_vis[name] == "hidden", name
    end

    section = ToolDisclosure.prompt_section(router_disclosure, :internal)

    for name <- router_core do
      assert section =~ name
    end

    for name <- other_im do
      refute section =~ name
    end

    router_prompt =
      SalixAgent.ToolPolicy.session_prompt("router", %{}, nil, :internal, router_disclosure, %{})

    assert router_prompt =~ "im_api.internal.task.list"

    worker_disclosure =
      ToolDisclosure.materialize_prepared("worker", :internal, ctx, im_entries, [])

    worker_vis = Map.new(worker_disclosure["tools"], &{&1["name"], &1["prompt_visibility"]})

    for name <- router_core ++ other_im do
      assert worker_vis[name] == "hidden", name
    end
  end

  test "Routers disclose declarative-only ui.create at summary visibility and via help, while Workers keep full summary disclosure" do
    ctx = SalixAgent.TestSupport.with_plugin_projection(%{runtime_kind: :internal})
    router_disclosure = ToolDisclosure.materialize_static("router", :internal, ctx)
    disabled_ctx = Map.put(ctx, :disabled_tools, ["ui.create"])
    disabled_disclosure = ToolDisclosure.materialize_static("router", :internal, disabled_ctx)
    worker_disclosure = ToolDisclosure.materialize_static("worker", :internal, ctx)

    router_ui = Enum.find(router_disclosure["tools"], &(&1["name"] == "ui.create"))
    assert router_ui["prompt_visibility"] == "summary"
    assert router_ui["callable"] == true
    router_schema = ToolDisclosure.entry_schema(router_ui)

    assert Map.keys(router_schema["properties"]) |> Enum.sort() ==
             ~w(previous_ui_ref state summary view)

    assert router_schema["required"] |> Enum.sort() == ~w(summary view)
    refute Map.has_key?(router_schema["properties"], "html")
    refute Map.has_key?(router_schema["properties"], "script")
    refute Map.has_key?(router_schema["properties"], "data")

    router_section = ToolDisclosure.prompt_section(router_disclosure, :internal)
    disabled_section = ToolDisclosure.prompt_section(disabled_disclosure, :internal)
    section_delta = byte_size(router_section) - byte_size(disabled_section)
    assert section_delta > 0 and section_delta < 6_000

    help_payload =
      SalixAgent.Tools.help(
        %{"tool" => "ui.create"},
        Map.put(ctx, :tool_disclosure, router_disclosure)
      )
      |> Jason.decode!()

    assert Map.keys(help_payload["input_schema"]["properties"]) |> Enum.sort() ==
             ~w(previous_ui_ref state summary view)

    example_params = get_in(help_payload, ["examples", "internal_llm", "arguments", "params"])

    assert {:ok, %{"version" => 4}} =
             SalixAgent.Tools.DynamicUI.validate(example_params, declarative_only: true)

    # Worker disclosure keeps ui.create at summary visibility with full legacy+view schema.
    worker_ui = Enum.find(worker_disclosure["tools"], &(&1["name"] == "ui.create"))
    assert worker_ui["prompt_visibility"] == "summary"
    worker_schema = ToolDisclosure.entry_schema(worker_ui)
    assert Map.has_key?(worker_schema["properties"], "html")
    assert Map.has_key?(worker_schema["properties"], "script")
    assert Map.has_key?(worker_schema["properties"], "data")
    assert Map.has_key?(worker_schema["properties"], "view")

    # Disabling ui.create removes disclosure, rejects help, and omits the Router UI prompt section.
    refute Enum.any?(disabled_disclosure["tools"], &(&1["name"] == "ui.create"))

    assert {:tool_status, "guidance", disabled_help_json, []} =
             SalixAgent.Tools.help(
               %{"tool" => "ui.create"},
               Map.put(disabled_ctx, :tool_disclosure, disabled_disclosure)
             )

    assert %{"guidance_reason" => "not_callable"} = Jason.decode!(disabled_help_json)

    router_prompt =
      SalixAgent.ToolPolicy.session_prompt("router", %{}, nil, :internal, router_disclosure, %{})

    disabled_prompt =
      SalixAgent.ToolPolicy.session_prompt(
        "router",
        %{},
        nil,
        :internal,
        disabled_disclosure,
        %{}
      )

    assert byte_size(router_prompt) - byte_size(disabled_prompt) > section_delta

    # Guest Router gets declarative-only ui.create without leaking denied tools.
    im_entries =
      Enum.map(~w(im_api.internal.task.create im_api.internal.read_conversation), fn name ->
        %{
          "name" => name,
          "summary" => "Summary for #{name}.",
          "input_schema" => %{"type" => "object"}
        }
      end)

    ordinary_ctx =
      SalixAgent.TestSupport.with_plugin_projection(%{
        runtime_kind: :internal,
        guest_policy: :ordinary
      })

    guest_ctx =
      SalixAgent.TestSupport.with_plugin_projection(%{
        runtime_kind: :internal,
        guest_policy: :restricted
      })

    ordinary_disclosure =
      ToolDisclosure.materialize_prepared("router", :internal, ordinary_ctx, im_entries, [])

    guest_disclosure =
      ToolDisclosure.materialize_prepared("router", :internal, guest_ctx, im_entries, [])
      |> Map.put("guest_policy", "restricted")

    ordinary_callable =
      for %{"callable" => true, "name" => name} <- ordinary_disclosure["tools"], do: name

    guest_callable =
      for %{"callable" => true, "name" => name} <- guest_disclosure["tools"], do: name

    assert "im_api.internal.task.create" in ordinary_callable
    refute "im_api.internal.task.create" in guest_callable
    refute "env.exec" in guest_callable
    assert "im_api.internal.read_conversation" in guest_callable

    guest_ui = Enum.find(guest_disclosure["tools"], &(&1["name"] == "ui.create"))
    assert guest_ui["prompt_visibility"] == "summary"
    assert guest_ui["callable"] == true

    assert Map.keys(ToolDisclosure.entry_schema(guest_ui)["properties"]) |> Enum.sort() ==
             ~w(previous_ui_ref state summary view)
  end

  test "router-only tools use a compact inline tag, omit duplicate manual notes on first screen, and handle empty disclosures safely" do
    ctx = SalixAgent.TestSupport.with_plugin_projection(%{runtime_kind: :internal})
    router_disclosure = ToolDisclosure.materialize_static("router", :internal, ctx)
    worker_disclosure = ToolDisclosure.materialize_static("worker", :internal, ctx)

    router_only_listed =
      router_disclosure
      |> ToolDisclosure.listed_tools()
      |> Enum.filter(&(&1["router_only"] == true))

    assert router_only_listed != []

    router_section = ToolDisclosure.prompt_section(router_disclosure, :internal)
    worker_section = ToolDisclosure.prompt_section(worker_disclosure, :internal)

    tagged_lines =
      router_section
      |> String.split("\n")
      |> Enum.filter(&(String.starts_with?(&1, "- ") and String.contains?(&1, " [router-only]:")))

    assert length(tagged_lines) == length(router_only_listed)
    refute String.contains?(worker_section, "[router-only]")

    # A manual + router_only entry strips the redundant note on first screen while
    # preserving it in default render_entries/help paths.
    manual_router_only = %{
      "name" => "knowledge.record",
      "prompt_visibility" => "manual",
      "callable" => true,
      "helpable" => true,
      "router_only" => true,
      "summary" => "Record a workspace knowledge entry.",
      "manual" => "Record a workspace knowledge entry.\n" <> ToolDisclosure.router_only_note(),
      "input_schema" => %{"type" => "object"}
    }

    manual_section = ToolDisclosure.prompt_section(%{"tools" => [manual_router_only]}, :internal)
    raw_rendered = ToolDisclosure.render_entries([manual_router_only], :internal)

    stripped_rendered =
      ToolDisclosure.render_entries([manual_router_only], :internal, strip_router_only_note: true)

    assert byte_size(stripped_rendered) < byte_size(raw_rendered)
    assert String.contains?(manual_section, "- knowledge.record [router-only]:")
    assert String.contains?(manual_section, stripped_rendered)
    refute String.contains?(manual_section, raw_rendered)

    assert is_nil(ToolDisclosure.prompt_section(nil))
    assert is_nil(ToolDisclosure.prompt_section(%{}))
  end
end
