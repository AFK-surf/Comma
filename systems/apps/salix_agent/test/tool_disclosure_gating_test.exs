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

  defmodule HomeSpacesAlwaysOn do
    def enabled_for_ctx?(_ctx), do: true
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

  test "image.generate is disclosed only when image_config is configured and fails open on resolver error" do
    SystemsRuntime.put_env(:salix_agent, :media_resolver, MediaStubResolver)

    base_ctx =
      SalixAgent.TestSupport.with_plugin_projection(%{
        agent_id: "agent-img-1",
        tenant_id: "tenant-1",
        session_id: "s-img-1",
        role: "router",
        runtime_kind: :internal,
        visible_reply_guard: :clean,
        visible_reply_phase: :clean
      })

    # Restricted / unconfigured agent (empty media config): image.generate is hidden and refused.
    SystemsRuntime.put_env(:salix_agent, :gating_media_stub, {:ok, %{}})
    denied_disclosure = ToolDisclosure.materialize("router", :internal, base_ctx)
    denied_ctx = Map.put(base_ctx, :tool_disclosure, denied_disclosure)
    refute ToolDisclosure.callable?(denied_ctx, "image.generate")
    refute ToolDisclosure.callable?(denied_ctx, "video.generate")

    [denied_result] =
      SalixAgent.SessionToolDispatch.execute(
        [%{"id" => "img1", "name" => "image.generate", "args" => %{"prompt" => "birthday card"}}],
        denied_ctx
      )

    assert %{"status" => "guidance", "error" => "tool is not callable in this session"} =
             Jason.decode!(denied_result.content)

    # Configured platform image_config (provider_config.base_url) without video_config:
    # image.generate is callable while video.generate stays unavailable.
    SystemsRuntime.put_env(
      :salix_agent,
      :gating_media_stub,
      {:ok,
       %{
         "image_config" => %{
           "provider" => "openai",
           "model" => "gpt-image-2",
           "provider_config" => %{"base_url" => "https://image.example.test/v1"}
         }
       }}
    )

    image_only_disclosure = ToolDisclosure.materialize("router", :internal, base_ctx)
    image_only_ctx = Map.put(base_ctx, :tool_disclosure, image_only_disclosure)
    assert ToolDisclosure.callable?(image_only_ctx, "image.generate")
    refute ToolDisclosure.callable?(image_only_ctx, "video.generate")

    # Configured tenant Codex subscription image_config: image.generate stays callable.
    tenant_id = SalixStore.Ids.new_tenant_id()

    SystemsRuntime.put_env(
      :salix_agent,
      :gating_media_stub,
      {:ok,
       %{
         "image_config" => %{
           "provider" => "openai",
           "model" => "gpt-image-2",
           "credential_scope" => "tenant",
           "provider_config" => %{"account_pool" => "codex"},
           "account_pool_tenant" => tenant_id
         }
       }}
    )

    codex_disclosure = ToolDisclosure.materialize("router", :internal, base_ctx)
    codex_ctx = Map.put(base_ctx, :tool_disclosure, codex_disclosure)
    assert ToolDisclosure.callable?(codex_ctx, "image.generate")
    refute ToolDisclosure.callable?(codex_ctx, "video.generate")

    # Resolver error fails open so transient store failures do not strip configured media tools.
    SystemsRuntime.put_env(:salix_agent, :gating_media_stub, {:error, :unavailable})
    fallback_disclosure = ToolDisclosure.materialize("router", :internal, base_ctx)
    fallback_ctx = Map.put(base_ctx, :tool_disclosure, fallback_disclosure)
    assert ToolDisclosure.callable?(fallback_ctx, "image.generate")
    assert ToolDisclosure.callable?(fallback_ctx, "video.generate")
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

    for name <-
          triage_manual ++ ["im_api.internal.station_task.list", "im_api.slack.post_message"] do
      assert ordinary_vis[name] == "hidden", name
    end

    for name <- triage_summary -- ["im_api.internal.station_task.list"] do
      assert ordinary_vis[name] == "summary", name
    end

    ordinary_prompt =
      SalixAgent.ToolPolicy.session_prompt("worker", %{}, nil, :internal, ordinary_worker, %{})

    refute ordinary_prompt == prompt_1

    # Router even with triage_origins in ctx never gets worker triage pre-disclosure
    router_disclosure =
      ToolDisclosure.materialize_prepared("router", :internal, triage_ctx_1, im_entries, [])

    refute Map.has_key?(router_disclosure, "triage_investigation")

    router_vis = Map.new(router_disclosure["tools"], &{&1["name"], &1["prompt_visibility"]})

    for name <-
          triage_manual ++ ["im_api.internal.station_task.list", "im_api.slack.post_message"] do
      assert router_vis[name] == "hidden", name
    end

    for name <- triage_summary -- ["im_api.internal.station_task.list"] do
      assert router_vis[name] == "summary", name
    end
  end

  test "ordinary Routers pre-disclose core internal Task and connected Slack send tools at summary visibility while Workers keep them hidden" do
    router_core = ~w(
      im_api.internal.task.create
      im_api.internal.task.list
      im_api.internal.search_conversations
      im_api.internal.read_conversation
      im_api.slack.reply_message
      im_api.slack.post_channel_message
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

    # When Slack is not connected, Slack send tools occupy zero slots.
    internal_only_entries =
      Enum.reject(im_entries, &String.starts_with?(&1["name"], "im_api.slack."))

    unconnected_disclosure =
      ToolDisclosure.materialize_prepared("router", :internal, ctx, internal_only_entries, [])

    unconnected_names = MapSet.new(unconnected_disclosure["tools"], & &1["name"])
    refute MapSet.member?(unconnected_names, "im_api.slack.reply_message")
    refute MapSet.member?(unconnected_names, "im_api.slack.post_channel_message")
    assert MapSet.member?(unconnected_names, "im_api.internal.task.list")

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

  defmodule DynamicLabelTaskCreateIMProvider do
    def discovery_catalog(_agent_id, _ctx) do
      label_catalog =
        SystemsRuntime.PersistentTerm.get({__MODULE__, :label_catalog}, "label_alpha")

      {:ok,
       %{
         connects: [%{"provider" => "internal", "connect_id" => "internal"}],
         manuals: %{
           "internal" => %{
             "apis" => [
               %{
                 "name" => "internal.task.create",
                 "safety" => "write",
                 "description" =>
                   "Create one distinct durable Task. Dynamic group labels: #{label_catalog}.",
                 "input_schema" => %{
                   "type" => "object",
                   "properties" => %{
                     "content" => %{"type" => "string"},
                     "label_ids" => %{
                       "type" => "array",
                       "description" => "Available labels: #{label_catalog}"
                     }
                   },
                   "required" => ["content"]
                 }
               }
             ]
           }
         }
       }}
    end
  end

  test "RoundConfig preserves identical non-nil static_router_prompt when im_api.internal.task.create is disclosed at summary visibility across distinct dynamic Group label catalogs" do
    alias SalixAgent.RoundConfig

    prev_im_provider = SystemsRuntime.get_env(:salix_agent, :im_provider_mod)
    SystemsRuntime.put_env(:salix_agent, :im_provider_mod, DynamicLabelTaskCreateIMProvider)

    on_exit(fn ->
      SystemsRuntime.PersistentTerm.erase({DynamicLabelTaskCreateIMProvider, :label_catalog})

      case prev_im_provider do
        nil -> SystemsRuntime.delete_env(:salix_agent, :im_provider_mod)
        val -> SystemsRuntime.put_env(:salix_agent, :im_provider_mod, val)
      end
    end)

    tenant_id = SalixAgent.TestSupport.new_tenant_id()
    group_id = SalixStore.Ids.new_group_id(tenant_id)
    SalixAgent.TestSupport.create_control_group!(group_id)

    %{"agent_id" => router_id} =
      SalixAgent.TestSupport.create_control_agent_in_group!(tenant_id, group_id, %{
        "role" => "router",
        "name" => "Router"
      })

    SystemsRuntime.PersistentTerm.put(
      {DynamicLabelTaskCreateIMProvider, :label_catalog},
      "lbl_ops_alpha_111"
    )

    assert {:ok, cfg_a} = RoundConfig.build_runtime_session_config(router_id, "router", %{})

    SystemsRuntime.PersistentTerm.put(
      {DynamicLabelTaskCreateIMProvider, :label_catalog},
      "lbl_sec_beta_222"
    )

    assert {:ok, cfg_b} = RoundConfig.build_runtime_session_config(router_id, "router", %{})

    entry_a =
      Enum.find(cfg_a[:tool_disclosure]["tools"], &(&1["name"] == "im_api.internal.task.create"))

    entry_b =
      Enum.find(cfg_b[:tool_disclosure]["tools"], &(&1["name"] == "im_api.internal.task.create"))

    assert entry_a["prompt_visibility"] == "summary"
    assert entry_b["prompt_visibility"] == "summary"
    assert ToolDisclosure.entry_schema(entry_a) != ToolDisclosure.entry_schema(entry_b)

    assert is_binary(cfg_a[:static_router_prompt])
    assert is_binary(cfg_b[:static_router_prompt])
    assert cfg_a[:static_router_prompt] == cfg_b[:static_router_prompt]
    refute cfg_a[:static_router_prompt] =~ "lbl_ops_alpha_111"
    refute cfg_b[:static_router_prompt] =~ "lbl_sec_beta_222"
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
             ~w(pin previous_ui_ref state summary view)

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
             ~w(pin previous_ui_ref state summary view)

    example_params = get_in(help_payload, ["examples", "internal_llm", "arguments", "params"])

    assert {:ok, %{"version" => 4}} =
             SalixAgent.Tools.DynamicUI.validate(example_params, declarative_only: true)

    # Worker disclosure keeps ui.create at summary visibility with declarative view schema
    # (legacy html/script writes are frozen in Intelligent UI PR 2).
    worker_ui = Enum.find(worker_disclosure["tools"], &(&1["name"] == "ui.create"))
    assert worker_ui["prompt_visibility"] == "summary"
    worker_schema = ToolDisclosure.entry_schema(worker_ui)
    refute Map.has_key?(worker_schema["properties"], "html")
    refute Map.has_key?(worker_schema["properties"], "script")
    assert Map.has_key?(worker_schema["properties"], "view")
    assert worker_schema["required"] |> Enum.sort() == ~w(summary view)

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

    # A guest prompt never names a tool that the guest cannot call.
    guest_prompt =
      SalixAgent.ToolPolicy.session_prompt("router", %{}, nil, :internal, guest_disclosure, %{})

    refute guest_prompt =~ "im_api.internal.task.create"

    for prompt <- [router_prompt, guest_prompt], do: refute(prompt =~ "{{")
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

  test "HomeSpaces widget intent promotes ui.create, home.widget.pin, and home.widget.update to manual visibility for zero tool.help round-trips" do
    base_ctx =
      SalixAgent.TestSupport.with_plugin_projection(%{
        runtime_kind: :internal,
        home_spaces_enabled: true
      })

    ordinary = ToolDisclosure.materialize_static("router", :internal, base_ctx)
    ordinary_vis = Map.new(ordinary["tools"], &{&1["name"], &1["prompt_visibility"]})
    assert ordinary_vis["ui.create"] == "summary"
    assert ordinary_vis["home.widget.pin"] == "summary"
    assert ordinary_vis["home.widget.update"] == "summary"

    for intent_ctx <- [
          Map.put(base_ctx, :home_widget_intent, true),
          Map.put(base_ctx, :user_message, "New widget for Home: Track design-dna stars"),
          Map.put(base_ctx, :trusted_origins, [
            %{"widget_id" => "hwg_11111111-1111-4111-8111-111111111111"}
          ])
        ] do
      assert ToolDisclosure.home_widget_intent?(intent_ctx)
      promoted = ToolDisclosure.materialize_static("router", :internal, intent_ctx)
      vis = Map.new(promoted["tools"], &{&1["name"], &1["prompt_visibility"]})

      assert vis["ui.create"] == "manual"
      assert vis["home.widget.pin"] == "manual"
      assert vis["home.widget.update"] == "manual"

      section = ToolDisclosure.prompt_section(promoted, :internal)
      assert section =~ "\"pin\""
      assert section =~ "home.widget.pin"
    end
  end

  test "production Router round path (InternalSession -> RoundConfig.round_session_context -> materialize_round_snapshot) auto-promotes widget tools without mutating cached snapshot" do
    alias SalixAgent.{InternalSession, RoundConfig}

    prev_home_spaces = SystemsRuntime.get_env(:salix_agent, :home_spaces_mod)
    SystemsRuntime.put_env(:salix_agent, :home_spaces_mod, HomeSpacesAlwaysOn)

    on_exit(fn ->
      case prev_home_spaces do
        nil -> SystemsRuntime.delete_env(:salix_agent, :home_spaces_mod)
        val -> SystemsRuntime.put_env(:salix_agent, :home_spaces_mod, val)
      end
    end)

    tenant_id = SalixAgent.TestSupport.new_tenant_id()
    group_id = SalixStore.Ids.new_group_id(tenant_id)
    SalixAgent.TestSupport.create_control_group!(group_id)

    %{"agent_id" => router_id} =
      SalixAgent.TestSupport.create_control_agent_in_group!(tenant_id, group_id, %{
        "role" => "router",
        "name" => "Router"
      })

    # Real InternalSession with a `/New widget` user message
    widget_session =
      InternalSession.new(router_id, "sess-widget-intent-1")
      |> InternalSession.apply_events([
        %{
          "type" => "delivery",
          "message_id" => 1,
          "from_queue" => true,
          "role" => "user",
          "content" => "New widget for Home: 帮我盯一下 design-dna 的 star 数变化",
          "source_message_id" => "msg-widget-1",
          "trusted_origin" => %{"provider" => "internal", "source_actor_type" => "user"},
          "created_at" => 1
        }
      ])

    widget_ctx = RoundConfig.round_session_context(widget_session)
    assert widget_ctx[:turn_text] =~ "New widget for Home:"
    assert ToolDisclosure.home_widget_intent?(widget_ctx)

    # Cached snapshot stays pure & summary-only (preserves prompt budget & cache stability)
    assert {:ok, snapshot} = RoundConfig.build_round_snapshot(router_id, widget_ctx)

    snap_vis =
      Map.new(
        snapshot.session_config.tool_disclosure["tools"],
        &{&1["name"], &1["prompt_visibility"]}
      )

    assert snap_vis["ui.create"] == "summary"
    assert snap_vis["home.widget.pin"] == "summary"
    assert snap_vis["home.widget.update"] == "summary"

    # Production materialize_round_snapshot promotes widget tools on widget-intent turn
    assert {:ok, %{session_config: promoted_cfg}} =
             RoundConfig.materialize_round_snapshot(router_id, snapshot, widget_ctx)

    promoted_vis =
      Map.new(promoted_cfg.tool_disclosure["tools"], &{&1["name"], &1["prompt_visibility"]})

    assert promoted_vis["ui.create"] == "manual"
    assert promoted_vis["home.widget.pin"] == "manual"
    assert promoted_vis["home.widget.update"] == "manual"
    assert promoted_cfg.system_prompt =~ "\"pin\""

    # Ordinary turn in a real session stays on the cached @summary snapshot
    plain_session =
      InternalSession.new(router_id, "sess-plain-1")
      |> InternalSession.apply_events([
        %{
          "type" => "delivery",
          "message_id" => 1,
          "from_queue" => true,
          "role" => "user",
          "content" => "今天天气怎么样？",
          "source_message_id" => "msg-plain-1",
          "trusted_origin" => %{"provider" => "internal", "source_actor_type" => "user"},
          "created_at" => 1
        }
      ])

    plain_ctx = RoundConfig.round_session_context(plain_session)
    refute ToolDisclosure.home_widget_intent?(plain_ctx)

    assert {:ok, %{session_config: plain_cfg}} =
             RoundConfig.materialize_round_snapshot(router_id, snapshot, plain_ctx)

    plain_vis =
      Map.new(plain_cfg.tool_disclosure["tools"], &{&1["name"], &1["prompt_visibility"]})

    assert plain_vis["ui.create"] == "summary"
    assert plain_vis["home.widget.pin"] == "summary"

    # Real InternalSession with a Widget Reply whose body text alone ("加个折线图")
    # has no widget keywords, carrying target_widget_id + widget_action: reply in attached text
    reply_widget_id = "hwg_55555555-5555-4555-8555-555555555555"

    reply_session =
      InternalSession.new(router_id, "sess-widget-reply-1")
      |> InternalSession.apply_events([
        %{
          "type" => "delivery",
          "message_id" => 1,
          "from_queue" => true,
          "role" => "user",
          "content" =>
            "Attached text from home_widget:\n> target_widget_id: #{reply_widget_id}\n> widget_action: reply\n> widget_title: Sales\n> widget_kind: custom_ui\n\n加个折线图",
          "source_message_id" => "msg-widget-reply-1",
          "trusted_origin" => %{"provider" => "internal", "source_actor_type" => "user"},
          "created_at" => 1
        }
      ])

    reply_ctx = RoundConfig.round_session_context(reply_session)
    assert reply_ctx[:target_widget_id] == reply_widget_id
    assert ToolDisclosure.home_widget_intent?(reply_ctx)

    assert {:ok, %{session_config: reply_cfg}} =
             RoundConfig.materialize_round_snapshot(router_id, snapshot, reply_ctx)

    reply_vis =
      Map.new(reply_cfg.tool_disclosure["tools"], &{&1["name"], &1["prompt_visibility"]})

    assert reply_vis["ui.create"] == "manual"
    assert reply_vis["home.widget.pin"] == "manual"
    assert reply_vis["home.widget.update"] == "manual"

    # Batched two user messages in the same activation: msg 1 carries target_widget_id,
    # msg 2 is a plain follow-up ("再加个柱状图") -> current activation still resolves target_widget_id.
    batched_session =
      reply_session
      |> InternalSession.apply_events([
        %{
          "type" => "delivery",
          "message_id" => 2,
          "from_queue" => true,
          "role" => "user",
          "content" => "再加个柱状图",
          "source_message_id" => "msg-widget-reply-2",
          "trusted_origin" => %{"provider" => "internal", "source_actor_type" => "user"},
          "created_at" => 2
        }
      ])

    batched_ctx = RoundConfig.round_session_context(batched_session)
    assert batched_ctx[:target_widget_id] == reply_widget_id
    assert RoundConfig.current_activation_target_widget_id(batched_session) == reply_widget_id
    assert ToolDisclosure.home_widget_intent?(batched_ctx)

    # Once that activation is acked, a subsequent unrelated runtime wakeup must NOT
    # inherit the old target_widget_id or falsely trigger home_widget_intent?.
    acked_runtime_session =
      batched_session
      |> InternalSession.apply_events([
        %{"type" => "ack", "session_id" => "sess-widget-reply-1", "last_ack_message_id" => 2},
        %{
          "type" => "delivery",
          "message_id" => 3,
          "from_queue" => true,
          "role" => "runtime",
          "content" => "Background timer tick",
          "source_message_id" => "msg-runtime-3",
          "created_at" => 3
        }
      ])

    acked_ctx = RoundConfig.round_session_context(acked_runtime_session)
    assert acked_ctx[:target_widget_id] == nil
    assert RoundConfig.current_activation_target_widget_id(acked_runtime_session) == nil
    refute ToolDisclosure.home_widget_intent?(acked_ctx)
  end

  test "home_widget_intent? matches trusted_origins widget IDs, legacy origin, Web/Pion target_widget_id markers, and Refresh/Reply phrases" do
    base_ctx =
      SalixAgent.TestSupport.with_plugin_projection(%{
        agent_id: "agent-widget-intent-2",
        tenant_id: "tenant-widget-intent-2",
        group_id: "grp1_widget_intent_2",
        session_id: "s-widget-intent-2",
        role: "router",
        runtime_kind: :internal,
        home_spaces_enabled: true
      })

    matching_contexts = [
      # RoundConfig.round_session_context/1 populates :trusted_origins (no :origin key)
      Map.put(base_ctx, :trusted_origins, [
        %{"provider" => "internal", "widget_id" => "hwg_11111111-1111-4111-8111-111111111111"}
      ]),
      Map.put(base_ctx, :trusted_origins, [
        %{
          "provider" => "internal",
          "home_widget_id" => "hwg_11111111-1111-4111-8111-111111111112"
        }
      ]),
      # Legacy :origin compatibility
      Map.put(base_ctx, :origin, %{
        "provider" => "internal",
        "widget_id" => "hwg_11111111-1111-4111-8111-111111111113"
      }),
      # Web New widget attachedTexts format
      Map.put(
        base_ctx,
        :turn_text,
        "Track daily signups\ntarget_widget_id: hwg_22222222-2222-4222-8222-222222222222"
      ),
      # Pion Starter bracketed marker format
      Map.put(
        base_ctx,
        :turn_text,
        "Show Tokyo weather\n[target_widget_id: hwg_33333333-3333-4333-8333-333333333333]"
      ),
      # Refresh / Reply / Remake phrases (EN & ZH)
      Map.put(base_ctx, :turn_text, "Refresh this widget with latest numbers"),
      Map.put(base_ctx, :turn_text, "Reply to widget: switch to compact mode"),
      Map.put(base_ctx, :turn_text, "刷新卡片数据"),
      Map.put(base_ctx, :turn_text, "帮我重做这个卡片"),
      Map.put(base_ctx, :turn_text, "重做卡片"),
      Map.put(base_ctx, :turn_text, "Please redesign this widget with a line chart"),
      # Widget Reply attached_texts with plain body text ("重做卡片" / "加个折线图")
      base_ctx
      |> Map.put(:turn_text, "加个折线图")
      |> Map.put(:attached_texts, [
        %{
          "source" => "home_widget",
          "text" =>
            "target_widget_id: hwg_44444444-4444-4444-8444-444444444444\nwidget_action: reply"
        }
      ]),
      base_ctx
      |> Map.put(:turn_text, "换个配色")
      |> Map.put(:attached_texts, [
        "Attached text from home_widget:\n> target_widget_id: hwg_0123456789abcdef0123\n> widget_action: reply"
      ]),
      # widget_action: reply marker alone (even without UUID)
      base_ctx
      |> Map.put(:turn_text, "加个折线图")
      |> Map.put(:attached_texts, ["widget_action: reply"])
    ]

    for ctx <- matching_contexts do
      assert ToolDisclosure.home_widget_intent?(ctx), "expected widget intent for #{inspect(ctx)}"
      promoted = ToolDisclosure.materialize_static("router", :internal, ctx)
      vis = Map.new(promoted["tools"], &{&1["name"], &1["prompt_visibility"]})

      assert vis["ui.create"] == "manual"
      assert vis["home.widget.pin"] == "manual"
      assert vis["home.widget.update"] == "manual"
    end

    refute ToolDisclosure.home_widget_intent?(
             Map.put(base_ctx, :turn_text, "Summarize this thread")
           )
  end

  test "preset_reflection worker pre-discloses read_conversation and search_conversations at summary while ordinary worker keeps them hidden" do
    im_entries =
      Enum.map(
        ~w(
          im_api.internal.read_conversation
          im_api.internal.search_conversations
          im_api.slack.post_message
        ),
        fn name ->
          %{
            "name" => name,
            "summary" => "Summary for #{name}.",
            "manual" => "Manual for #{name}.",
            "input_schema" => %{"type" => "object"}
          }
        end
      )

    base_ctx = SalixAgent.TestSupport.with_plugin_projection(%{runtime_kind: :internal})

    reflection_ctx =
      Map.put(base_ctx, :trusted_origins, [%{"preset_reflection" => true}])

    reflection_disc =
      ToolDisclosure.materialize_prepared("worker", :internal, reflection_ctx, im_entries, [])

    assert reflection_disc["preset_reflection"] == true
    r_vis = Map.new(reflection_disc["tools"], &{&1["name"], &1["prompt_visibility"]})
    assert r_vis["im_api.internal.read_conversation"] == "summary"
    assert r_vis["im_api.internal.search_conversations"] == "summary"
    assert r_vis["im_api.slack.post_message"] == "hidden"

    ordinary_disc =
      ToolDisclosure.materialize_prepared("worker", :internal, base_ctx, im_entries, [])

    refute Map.has_key?(ordinary_disc, "preset_reflection")
    o_vis = Map.new(ordinary_disc["tools"], &{&1["name"], &1["prompt_visibility"]})
    assert o_vis["im_api.internal.read_conversation"] == "hidden"
    assert o_vis["im_api.internal.search_conversations"] == "hidden"

    # Untrusted top-level ctx flag without trusted_origins does not trigger preset_reflection.
    for untrusted <- [
          Map.put(base_ctx, :preset_reflection, true),
          Map.put(base_ctx, "preset_reflection", true)
        ] do
      untrusted_disc =
        ToolDisclosure.materialize_prepared("worker", :internal, untrusted, im_entries, [])

      refute Map.has_key?(untrusted_disc, "preset_reflection")
      u_vis = Map.new(untrusted_disc["tools"], &{&1["name"], &1["prompt_visibility"]})
      assert u_vis["im_api.internal.read_conversation"] == "hidden"
      assert u_vis["im_api.internal.search_conversations"] == "hidden"
    end

    # Router role never activates worker preset_reflection branch even with trusted_origins.
    router_disc =
      ToolDisclosure.materialize_prepared("router", :internal, reflection_ctx, im_entries, [])

    refute Map.has_key?(router_disc, "preset_reflection")
  end

  test "standard Router and ordinary Worker disclose connected read-only IM tools at summary without unconnected noise or policy bypass" do
    slack_reads = ~w(
      im_api.slack.search
      im_api.slack.get_channel_history
      im_api.slack.get_thread_replies
      im_api.slack.list_channels
      im_api.slack.get_user_info
      im_api.slack.message_search
    )

    feishu_reads = ~w(
      im_api.feishu.search_messages
      im_api.feishu.get_chat_history
      im_api.feishu.get_thread_replies
      im_api.feishu.list_chats
      im_api.feishu.get_user
    )

    lark_reads = ~w(
      im_api.lark.search_messages
      im_api.lark.get_chat_history
      im_api.lark.get_thread_replies
      im_api.lark.list_chats
      im_api.lark.get_user
    )

    qq_reads = ~w(im_api.qq.search_messages)

    all_reads = slack_reads ++ feishu_reads ++ lark_reads ++ qq_reads

    write_ops = ~w(
      im_api.slack.post_message
      im_api.feishu.send_text
      im_api.lark.send_message
      im_api.qq.send_message
    )

    mk_entry = fn name ->
      %{
        "name" => name,
        "summary" => "Summary for #{name}.",
        "manual" => "Manual for #{name}.",
        "input_schema" => %{"type" => "object"}
      }
    end

    base_ctx = SalixAgent.TestSupport.with_plugin_projection(%{runtime_kind: :external})

    # 1. Zero connected IM platforms -> zero IM read tool noise.
    for role <- ["router", "worker"] do
      empty_disc = ToolDisclosure.materialize_prepared(role, :external, base_ctx, [], [])
      names = MapSet.new(empty_disc["tools"], & &1["name"])

      for op <- all_reads do
        refute MapSet.member?(names, op), "#{role} should not include unconnected #{op}"
      end
    end

    # 2. All platforms connected -> standard IM read tools are "summary" (never "manual"),
    #    while write tools stay "hidden" for both Router and ordinary Worker.
    all_entries = Enum.map(all_reads ++ write_ops, mk_entry)

    for role <- ["router", "worker"] do
      disc = ToolDisclosure.materialize_prepared(role, :external, base_ctx, all_entries, [])
      vis = Map.new(disc["tools"], &{&1["name"], &1["prompt_visibility"]})

      for op <- all_reads do
        assert vis[op] == "summary",
               "#{role} expected #{op} to be summary, got #{inspect(vis[op])}"
      end

      for op <- write_ops do
        assert vis[op] == "hidden",
               "#{role} expected #{op} to remain hidden, got #{inspect(vis[op])}"
      end
    end

    # 3. Prod (no slack.message_search in catalog) vs Staging (with slack.message_search):
    #    unlisted message_search occupies 0 slots.
    prod_slack_entries =
      slack_reads
      |> Enum.reject(&(&1 == "im_api.slack.message_search"))
      |> Enum.map(mk_entry)

    prod_disc =
      ToolDisclosure.materialize_prepared("router", :external, base_ctx, prod_slack_entries, [])

    prod_vis = Map.new(prod_disc["tools"], &{&1["name"], &1["prompt_visibility"]})
    refute Map.has_key?(prod_vis, "im_api.slack.message_search")
    assert prod_vis["im_api.slack.search"] == "summary"

    # 4. Disabled policy still strips disabled IM read tools.
    disabled_ctx = Map.put(base_ctx, :disabled_tools, ["im_api.slack.search"])

    disabled_disc =
      ToolDisclosure.materialize_prepared("router", :external, disabled_ctx, all_entries, [])

    refute ToolDisclosure.callable?(%{tool_disclosure: disabled_disc}, "im_api.slack.search")

    # 5. Triage worker keeps its own visibility rules (non-triage Feishu/Lark/QQ read tools stay hidden).
    triage_ctx =
      base_ctx
      |> Map.put(:runtime_kind, :internal)
      |> Map.put(:trusted_origins, [
        %{"triage_investigation" => %{"conversation_id" => "conv_triage_1"}}
      ])

    triage_disc =
      ToolDisclosure.materialize_prepared("worker", :internal, triage_ctx, all_entries, [])

    triage_vis = Map.new(triage_disc["tools"], &{&1["name"], &1["prompt_visibility"]})
    assert triage_vis["im_api.feishu.search_messages"] == "hidden"
    assert triage_vis["im_api.lark.search_messages"] == "hidden"
    assert triage_vis["im_api.qq.search_messages"] == "hidden"

    # 6. Dynamic IM connections never mutate the internal LLM tool-schema prefix,
    #    and external vs internal runtime disclosure sections diverge cleanly.
    for role <- ["router", "worker"] do
      empty_int = ToolDisclosure.materialize_prepared(role, :internal, base_ctx, [], [])

      with_im_int =
        ToolDisclosure.materialize_prepared(role, :internal, base_ctx, all_entries, [])

      assert ToolDisclosure.internal_llm_specs(role, empty_int) ==
               ToolDisclosure.internal_llm_specs(role, with_im_int)
    end

    ext_disc = ToolDisclosure.materialize_prepared("router", :external, base_ctx, all_entries, [])
    int_disc = ToolDisclosure.materialize_prepared("router", :internal, base_ctx, all_entries, [])

    assert ToolDisclosure.prompt_section(ext_disc, :external) !=
             ToolDisclosure.prompt_section(int_disc, :internal)
  end

  test "internal Router discloses reply_message at summary visibility and keeps other IM writes hidden yet helpable" do
    base_ctx = SalixAgent.TestSupport.with_plugin_projection(%{runtime_kind: :internal})

    im_entries = [
      %{
        "name" => "im_api.slack.reply_message",
        "summary" => "Reply in a Slack thread.",
        "manual" => "Manual for im_api.slack.reply_message.",
        "input_schema" => %{"type" => "object"}
      },
      %{
        "name" => "im_api.slack.send_dm",
        "summary" => "Send a Slack DM.",
        "manual" => "Manual for im_api.slack.send_dm.",
        "input_schema" => %{"type" => "object"}
      }
    ]

    int_disc = ToolDisclosure.materialize_prepared("router", :internal, base_ctx, im_entries, [])
    listed_names = Enum.map(ToolDisclosure.listed_tools(int_disc), & &1["name"])
    assert "im_api.slack.reply_message" in listed_names
    refute "im_api.slack.send_dm" in listed_names

    disc_ctx = %{tool_disclosure: int_disc}
    assert ToolDisclosure.callable?(disc_ctx, "im_api.slack.reply_message")
    assert ToolDisclosure.helpable?(disc_ctx, "im_api.slack.reply_message")
    assert ToolDisclosure.callable?(disc_ctx, "im_api.slack.send_dm")
    assert ToolDisclosure.helpable?(disc_ctx, "im_api.slack.send_dm")

    assert %{
             "name" => "im_api.slack.send_dm",
             "prompt_visibility" => "hidden",
             "manual" => "Manual for im_api.slack.send_dm."
           } = ToolDisclosure.find_disclosure_entry(disc_ctx, "im_api.slack.send_dm")

    {[internal_msg], _state} =
      SalixAgent.RouterGuidanceContext.prepare(%{}, %{role: "router"}, %{})

    internal_body = internal_msg["content"]
    cmft_section = SalixAgent.RouterGuidanceContext.cmft_section("router", %{})

    assert is_binary(internal_body) and byte_size(internal_body) > 0
    assert is_binary(cmft_section) and byte_size(cmft_section) > 0

    cmft_body = String.replace_prefix(cmft_section, "## Router Guidance\n\n", "")
    assert internal_body != cmft_body
  end

  test "home widget intent disclosure promotes real Home widget tools and never nonexistent ui.update" do
    ctx =
      SalixAgent.TestSupport.with_plugin_projection(%{
        runtime_kind: :internal,
        home_widget_intent: true
      })

    disc = ToolDisclosure.materialize("router", :internal, ctx)
    names = MapSet.new(disc["tools"], & &1["name"])
    refute MapSet.member?(names, "ui.update")

    vis = Map.new(disc["tools"], &{&1["name"], &1["prompt_visibility"]})
    assert vis["ui.create"] == "manual"
    assert vis["home.widget.pin"] == "manual"
    assert vis["home.widget.update"] == "manual"
  end

  test "fingerprint changes on listed Slack send tools emit full view schema in activation delta and keep <=100-char summaries untruncated" do
    alias SalixAgent.{ContextProviders, MigrationNotice}

    base_ctx = SalixAgent.TestSupport.with_plugin_projection(%{runtime_kind: :internal})

    post_first_v2 = String.duplicate("a", 99) <> "."
    reply_first_v2 = String.duplicate("b", 99) <> "."
    assert String.length(post_first_v2) == 100
    assert String.length(reply_first_v2) == 100

    post_schema = %{
      "type" => "object",
      "properties" => %{
        "channel" => %{"type" => "string"},
        "text" => %{"type" => "string"},
        "view" => %{"type" => "object"},
        "state" => %{"type" => "object"}
      }
    }

    reply_schema = %{
      "type" => "object",
      "properties" => %{
        "channel" => %{"type" => "string"},
        "thread_ts" => %{"type" => "string"},
        "text" => %{"type" => "string"},
        "view" => %{"type" => "object"},
        "state" => %{"type" => "object"}
      }
    }

    entry_from_description = fn name, description, schema ->
      %{
        "name" => name,
        "summary" => description,
        "manual" => description <> "\nParameters: unchanged",
        "input_schema" => schema
      }
    end

    entries_v1 = [
      entry_from_description.(
        "im_api.slack.post_channel_message",
        "Old channel summary. Second sentence stays out of summary.",
        post_schema
      ),
      entry_from_description.(
        "im_api.slack.reply_message",
        "Old thread summary. Second sentence stays out of summary.",
        reply_schema
      )
    ]

    entries_v2 = [
      entry_from_description.(
        "im_api.slack.post_channel_message",
        post_first_v2 <> " Second sentence stays out of summary.",
        post_schema
      ),
      entry_from_description.(
        "im_api.slack.reply_message",
        reply_first_v2 <> " Second sentence stays out of summary.",
        reply_schema
      )
    ]

    disc_v1 = ToolDisclosure.materialize_prepared("router", :internal, base_ctx, entries_v1, [])
    disc_v2 = ToolDisclosure.materialize_prepared("router", :internal, base_ctx, entries_v2, [])

    # Changing summary alone (with manual and input_schema unchanged) also updates listed_fingerprints.
    summary_only_entries =
      Enum.map(entries_v1, fn
        %{"name" => "im_api.slack.post_channel_message"} = entry ->
          Map.put(entry, "summary", post_first_v2 <> " Second sentence stays out of summary.")

        entry ->
          entry
      end)

    disc_summary_only =
      ToolDisclosure.materialize_prepared("router", :internal, base_ctx, summary_only_entries, [])

    assert ToolDisclosure.listed_fingerprints(disc_summary_only) !=
             ToolDisclosure.listed_fingerprints(disc_v1)

    slack_v2_entries =
      disc_v2
      |> ToolDisclosure.listed_tools()
      |> Enum.filter(
        &(&1["name"] in ~w(im_api.slack.post_channel_message im_api.slack.reply_message))
      )

    assert length(slack_v2_entries) == 2

    rendered_lines =
      slack_v2_entries
      |> ToolDisclosure.render_entries(:internal)
      |> String.split("\n", trim: true)
      |> MapSet.new()

    assert rendered_lines ==
             MapSet.new([
               "- im_api.slack.post_channel_message: #{post_first_v2}",
               "- im_api.slack.reply_message: #{reply_first_v2}"
             ])

    config_for = fn disclosure ->
      %{
        role: "router",
        agent_id: "agt1_router_slack_view_delta",
        tenant_id: "ten1",
        group_id: "grp1",
        tool_disclosure: disclosure,
        migration_notice_version: MigrationNotice.version()
      }
    end

    assert {:delta, initial_delta} =
             ContextProviders.prepare_activation_delta(%{}, config_for.(disc_v1))

    adopted_v1 = %{
      "context_provider_states" => ContextProviders.adopted_provider_state(initial_delta),
      "messages" => [%{"role" => "assistant", "content" => "earlier reply"}]
    }

    assert :none = ContextProviders.prepare_activation_delta(adopted_v1, config_for.(disc_v1))

    assert {:delta, update_delta} =
             ContextProviders.prepare_activation_delta(adopted_v1, config_for.(disc_v2))

    tool_update_messages =
      Enum.filter(update_delta.messages, fn msg ->
        "tool_disclosure" in List.wrap(get_in(msg, ["source_refs", "providers"]))
      end)

    assert [tool_msg] = tool_update_messages

    tool_blocks =
      tool_msg["content"]
      |> String.split(~r/\n(?=- )/)
      |> Enum.filter(&String.starts_with?(&1, "- "))

    for {tool_name, expected_schema} <- [
          {"im_api.slack.post_channel_message", post_schema},
          {"im_api.slack.reply_message", reply_schema}
        ] do
      block = Enum.find(tool_blocks, &String.starts_with?(&1, "- #{tool_name}"))
      assert is_binary(block), "expected rendered block for #{tool_name}"

      [_, schema_json] = Regex.run(~r/^\s+schema:\s+(\{.*\})$/m, block)
      decoded_schema = Jason.decode!(schema_json)
      assert decoded_schema == expected_schema
    end

    adopted_v2 = %{
      "context_provider_states" => ContextProviders.adopted_provider_state(update_delta),
      "messages" => [%{"role" => "assistant", "content" => "earlier reply"}]
    }

    assert :none = ContextProviders.prepare_activation_delta(adopted_v2, config_for.(disc_v2))
  end

  test "proactive.* tools stay disclosed to Comma Home Routers (bare/standard/guest/team) and are hidden from Workers and CFT Swarm / CMFT contexts" do
    proactive_tools = ~w(proactive.state proactive.watch proactive.act proactive.thread)

    # 1. Bare Router context (no group_id/adapter) and Comma Home workspace kinds keep proactive.*.
    for extra <- [
          %{},
          %{workspace_kind: "standard"},
          %{workspace_kind: "guest"},
          %{workspace_kind: "team"}
        ] do
      ctx = SalixAgent.TestSupport.with_plugin_projection(extra)
      disc = ToolDisclosure.materialize_static("router", :internal, ctx)
      disc_ctx = Map.put(ctx, :tool_disclosure, disc)
      names = Enum.map(disc["tools"], & &1["name"])

      for name <- proactive_tools do
        assert name in names, "expected #{name} in Home Router disclosure for #{inspect(extra)}"
        assert ToolDisclosure.callable?(disc_ctx, name)
        assert ToolDisclosure.helpable?(disc_ctx, name)
        entry = Enum.find(disc["tools"], &(&1["name"] == name))
        assert entry["router_only"] == true
      end
    end

    # 2. Workers (internal and external) never see or call proactive.*.
    for runtime_kind <- [:internal, :external] do
      ctx = SalixAgent.TestSupport.with_plugin_projection(%{runtime_kind: runtime_kind})
      disc = ToolDisclosure.materialize_static("worker", runtime_kind, ctx)
      disc_ctx = Map.put(ctx, :tool_disclosure, disc)
      names = Enum.map(disc["tools"], & &1["name"])

      for name <- proactive_tools do
        refute name in names, "worker (#{runtime_kind}) must not disclose #{name}"
        refute ToolDisclosure.callable?(disc_ctx, name)
        refute ToolDisclosure.helpable?(disc_ctx, name)
      end
    end

    # 3. CFT Swarm Routers (standard / cxo / privacy) and cmft_workspace Routers/Workers reject proactive.*.
    for {role, extra} <- [
          {"router", %{cft_swarm: true}},
          {"router", %{standard_cft_swarm: true}},
          {"router", %{cmft_workspace: true}},
          {"worker", %{cmft_workspace: true}},
          {"router", %{privacy_cft_policy: :unbound}},
          {"router", %{collaboration_policy: :restricted}}
        ] do
      ctx = SalixAgent.TestSupport.with_plugin_projection(extra)
      disc = ToolDisclosure.materialize_static(role, :external, ctx)
      disc_ctx = Map.put(ctx, :tool_disclosure, disc)
      names = Enum.map(disc["tools"], & &1["name"])

      for name <- proactive_tools do
        refute name in names, "#{role} with #{inspect(extra)} must not disclose #{name}"
        refute ToolDisclosure.callable?(disc_ctx, name)
        refute ToolDisclosure.helpable?(disc_ctx, name)
      end
    end

    # 4. RoundConfig flags bridge-owned CFT Swarm Groups (standard, cxo, privacy) so proactive.* is excluded.
    for project_kind <- [nil, "standard", "cxo", "privacy"] do
      tenant_id = SalixAgent.TestSupport.new_tenant_id()
      group_id = SalixStore.Ids.new_group_id(tenant_id)

      group_attrs =
        %{"billing_owner" => %{"surface" => "bridge"}}
        |> then(&if(project_kind, do: Map.put(&1, "project_kind", project_kind), else: &1))

      SalixAgent.TestSupport.create_control_group!(group_id, group_attrs)

      %{"agent_id" => router_id} =
        SalixAgent.TestSupport.create_control_agent_in_group!(tenant_id, group_id, %{
          "role" => "router",
          "name" => "Swarm Router"
        })

      assert {:ok, cfg} =
               SalixAgent.RoundConfig.build_runtime_session_config(router_id, "router", %{})

      disc = cfg[:tool_disclosure]
      disc_ctx = %{tool_disclosure: disc}
      names = Enum.map(disc["tools"], & &1["name"])

      for name <- proactive_tools do
        refute name in names,
               "CFT Swarm (#{inspect(project_kind)}) Router must not disclose #{name}"

        refute ToolDisclosure.callable?(disc_ctx, name)
        refute ToolDisclosure.helpable?(disc_ctx, name)
      end

      # Direct ToolDisclosure without pre-populated cft_swarm flag falls back to GroupContext.
      direct_ctx =
        SalixAgent.TestSupport.with_plugin_projection(%{
          tenant_id: tenant_id,
          group_id: group_id
        })

      direct_disc = ToolDisclosure.materialize_static("router", :external, direct_ctx)
      direct_disc_ctx = Map.put(direct_ctx, :tool_disclosure, direct_disc)

      for name <- proactive_tools do
        refute ToolDisclosure.callable?(direct_disc_ctx, name)
        refute ToolDisclosure.helpable?(direct_disc_ctx, name)
      end
    end

    # 5a. Restricted guest policy still blocks all proactive.* tools via GuestPolicy.
    restricted_guest_ctx =
      SalixAgent.PolicyDecoder.with_ordinary_defaults(%{
        guest_policy: :restricted,
        workspace_kind: "guest"
      })
      |> SalixAgent.TestSupport.with_plugin_projection()

    restricted_guest_disc =
      ToolDisclosure.materialize_static("router", :internal, restricted_guest_ctx)

    restricted_guest_disc_ctx =
      Map.put(restricted_guest_ctx, :tool_disclosure, restricted_guest_disc)

    restricted_guest_names = Enum.map(restricted_guest_disc["tools"], & &1["name"])

    for name <- proactive_tools do
      refute name in restricted_guest_names
      refute ToolDisclosure.callable?(restricted_guest_disc_ctx, name)
      refute ToolDisclosure.helpable?(restricted_guest_disc_ctx, name)
    end

    # 5b. CFT Swarm bridge Group under an isolation policy (e.g. cxo_dreaming_policy: :read_only)
    # retains cft_swarm: true so direct Proactive.disclosed?/1 calls stay false.
    iso_tenant_id = SalixAgent.TestSupport.new_tenant_id()
    iso_group_id = SalixStore.Ids.new_group_id(iso_tenant_id)

    SalixAgent.TestSupport.create_control_group!(iso_group_id, %{
      "billing_owner" => %{"surface" => "bridge"},
      "project_kind" => "cxo"
    })

    %{"agent_id" => dreaming_agent_id} =
      SalixAgent.TestSupport.create_control_agent_in_group!(iso_tenant_id, iso_group_id, %{
        "role" => "worker",
        "purpose" => "cxo_dreaming_worker",
        "name" => "Dreaming Worker"
      })

    assert {:ok, iso_cfg} =
             SalixAgent.RoundConfig.build_runtime_session_config(
               dreaming_agent_id,
               "worker",
               %{retain_round_inputs: true}
             )

    isolated_group_flags = iso_cfg[:round_inputs][:group_flags]
    assert isolated_group_flags[:cft_swarm] == true
    refute SalixAgent.Tools.Proactive.disclosed?(Map.put(isolated_group_flags, :role, "router"))
  end

  test "Salix internal help and provider_apis_list scope internal manual by role with SalixIM.Provider" do
    prev_im_provider = SystemsRuntime.get_env(:salix_agent, :im_provider_mod)
    SystemsRuntime.put_env(:salix_agent, :im_provider_mod, SalixIM.Provider)

    on_exit(fn ->
      case prev_im_provider do
        nil -> SystemsRuntime.delete_env(:salix_agent, :im_provider_mod)
        val -> SystemsRuntime.put_env(:salix_agent, :im_provider_mod, val)
      end
    end)

    tenant_id = SalixAgent.TestSupport.new_tenant_id()
    group_id = SalixStore.Ids.new_group_id(tenant_id)
    SalixAgent.TestSupport.create_control_group!(group_id, %{"name" => "Help Scoping Group"})

    %{"agent_id" => router_id} =
      SalixAgent.TestSupport.create_control_agent_in_group!(tenant_id, group_id, %{
        "role" => "router",
        "name" => "Router"
      })

    %{"agent_id" => worker_id} =
      SalixAgent.TestSupport.create_control_agent_in_group!(tenant_id, group_id, %{
        "role" => "worker",
        "name" => "Worker"
      })

    assert {:ok, router_cfg} =
             SalixAgent.RoundConfig.build_runtime_session_config(router_id, "router", %{})

    assert {:ok, worker_cfg} =
             SalixAgent.RoundConfig.build_runtime_session_config(worker_id, "worker", %{})

    router_ctx = %{
      agent_id: router_id,
      tenant_id: tenant_id,
      group_id: group_id,
      role: "router",
      runtime_kind: :internal,
      tool_disclosure: router_cfg[:tool_disclosure]
    }

    worker_ctx = %{
      agent_id: worker_id,
      tenant_id: tenant_id,
      group_id: group_id,
      role: "worker",
      runtime_kind: :internal,
      tool_disclosure: worker_cfg[:tool_disclosure]
    }

    router_help =
      SalixAgent.Tools.help(%{"tool" => "im_api.internal.task.create"}, router_ctx)
      |> Jason.decode!()

    assert router_help["input_schema"]["required"] == ["connect_id", "content", "runs_on"]
    refute Map.has_key?(router_help["input_schema"]["properties"], "dedup_key")
    refute Map.has_key?(router_help["input_schema"]["properties"], "report_to")

    worker_help =
      SalixAgent.Tools.help(%{"tool" => "im_api.internal.task.create"}, worker_ctx)
      |> Jason.decode!()

    assert worker_help["input_schema"]["required"] == ["connect_id", "content"]

    assert Enum.sort(Map.keys(worker_help["input_schema"]["properties"])) ==
             Enum.sort(~w(connect_id content title runs_on repo model files dedup_key report_to))

    assert get_in(worker_help, [
             "input_schema",
             "properties",
             "runs_on",
             "properties"
           ]) == %{"kind" => %{"type" => "string", "enum" => ["sandbox", "salix"]}}

    worker_listed =
      SalixAgent.Tools.ImRouter.provider_apis_list(%{"provider" => "internal"}, worker_ctx)
      |> Jason.decode!()

    worker_op_ids = Enum.map(worker_listed["apis"], & &1["operation_id"])
    refute "im_api.internal.apps.create" in worker_op_ids
    refute "im_api.internal.task.update" in worker_op_ids
    assert "im_api.internal.task.create" in worker_op_ids
    assert "im_api.internal.task.keepalive" in worker_op_ids

    router_listed =
      SalixAgent.Tools.ImRouter.provider_apis_list(%{"provider" => "internal"}, router_ctx)
      |> Jason.decode!()

    router_ops_by_id = Map.new(router_listed["apis"], &{&1["operation_id"], &1})
    assert Map.has_key?(router_ops_by_id, "im_api.internal.apps.create")
    assert router_ops_by_id["im_api.internal.task.update"]["router_only"] == true
    refute Map.has_key?(router_ops_by_id, "im_api.internal.task.keepalive")

    # 1. Agent-scoped router ctx without explicit :role must not be re-filtered as worker.
    assert is_map(
             SalixAgent.Tools.ImRouter.builtin_help_entry("im_api.internal.task.update", %{
               agent_id: router_id
             })
           )

    router_help_no_role =
      SalixAgent.Tools.help(%{"tool" => "im_api.internal.task.update"}, %{
        agent_id: router_id,
        tool_disclosure: router_cfg[:tool_disclosure]
      })
      |> Jason.decode!()

    assert is_map(router_help_no_role["input_schema"])

    router_listed_no_role =
      SalixAgent.Tools.ImRouter.provider_apis_list(%{"provider" => "internal"}, %{
        agent_id: router_id
      })
      |> Jason.decode!()

    router_no_role_ops_by_id = Map.new(router_listed_no_role["apis"], &{&1["operation_id"], &1})
    assert router_no_role_ops_by_id["im_api.internal.task.update"]["router_only"] == true
    assert Map.has_key?(router_no_role_ops_by_id, "im_api.internal.apps.create")
    refute Map.has_key?(router_no_role_ops_by_id, "im_api.internal.task.keepalive")

    # 2. Agent-scoped worker ctx without explicit :role hides router-only and disallowed ops.
    assert is_nil(
             SalixAgent.Tools.ImRouter.builtin_help_entry("im_api.internal.task.update", %{
               agent_id: worker_id
             })
           )

    assert is_nil(
             SalixAgent.Tools.ImRouter.builtin_help_entry("im_api.internal.apps.create", %{
               agent_id: worker_id
             })
           )

    worker_listed_no_role =
      SalixAgent.Tools.ImRouter.provider_apis_list(%{"provider" => "internal"}, %{
        agent_id: worker_id
      })
      |> Jason.decode!()

    worker_no_role_op_ids = Enum.map(worker_listed_no_role["apis"], & &1["operation_id"])
    refute "im_api.internal.task.update" in worker_no_role_op_ids
    refute "im_api.internal.apps.create" in worker_no_role_op_ids

    # 3. Padded " internal " provider input trims to canonical "internal" without leaking router ops.
    worker_listed_padded =
      SalixAgent.Tools.ImRouter.provider_apis_list(%{"provider" => " internal "}, worker_ctx)
      |> Jason.decode!()

    assert worker_listed_padded == worker_listed
    assert worker_listed_padded["provider"] == "internal"

    assert is_nil(
             SalixAgent.Tools.ImRouter.builtin_help_entry(
               "im_api. internal .task.update",
               router_ctx
             )
           )
  end
end
