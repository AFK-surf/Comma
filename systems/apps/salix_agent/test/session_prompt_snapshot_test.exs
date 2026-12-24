defmodule SalixAgent.SessionPromptSnapshotTest do
  require SystemsRuntime.Proc

  @moduledoc """
  Activation records the current configuration prompt without replacing history.
  """
  use SystemsClock.Case, async: false
  use SalixAgent.TestSupport.Settle

  alias SalixAgent.{Fleet, InternalSessionStore}

  @session_id "ses1_0000000000000000102"

  defmodule CaptureLLM do
    @behaviour SalixAgent.LLM

    use Elixir.Agent

    def start_link(_opts \\ []), do: Elixir.Agent.start_link(fn -> [] end)

    def script(responses) when is_list(responses) do
      Elixir.Agent.update(agent_pid!(), fn _ -> responses end)
    end

    @impl true
    def complete(messages, tools) do
      if pid = SystemsRuntime.PersistentTerm.get({__MODULE__, :test_pid}, nil) do
        SystemsRuntime.Proc.send(pid, {:llm_request, messages, tools})
      end

      Elixir.Agent.get_and_update(agent_pid!(), fn
        [next | rest] -> {next, rest}
        [] -> {{:final, "done"}, []}
      end)
    end

    @impl true
    def complete_stream(messages, tools, _on_delta), do: complete(messages, tools)

    defp agent_pid! do
      case SystemsRuntime.PersistentTerm.get({__MODULE__, :agent_pid}, nil) do
        pid when SystemsRuntime.Proc.is_process(pid) -> pid
        nil -> raise "CaptureLLM is not started for this test"
      end
    end
  end

  setup do
    SalixAgent.TestSupport.stop_all_agents()
    prev_backend = SystemsRuntime.get_env(:salix_store, :s3_backend)
    prev_llm = SystemsRuntime.get_env(:salix_agent, :llm)
    prev_group_context = SystemsRuntime.get_env(:salix_agent, :group_context_mod)

    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
    start_supervised!(SalixStore.S3.Fake)
    capture_llm = start_supervised!(CaptureLLM)
    SystemsRuntime.PersistentTerm.put({CaptureLLM, :agent_pid}, capture_llm)
    SystemsRuntime.put_env(:salix_agent, :llm, CaptureLLM)
    SystemsRuntime.PersistentTerm.put({CaptureLLM, :test_pid}, SystemsRuntime.Proc.self())
    CaptureLLM.script([])

    agent = SalixAgent.TestSupport.new_agent_id()

    on_exit(fn ->
      # A prompt snapshot test may have already observed the LLM request while
      # the per-session actor is still committing the response. Let that work
      # finish before restoring global LLM config; otherwise the actor can
      # retry against the next test's `SalixAgent.LLM.Mock` script.
      settle_until(fn -> agent_sessions_settled?(agent) end)
      SalixAgent.TestSupport.stop_all_agents()
      SystemsRuntime.PersistentTerm.erase({CaptureLLM, :agent_pid})
      SystemsRuntime.PersistentTerm.erase({CaptureLLM, :test_pid})
      restore(:salix_store, :s3_backend, prev_backend)
      restore(:salix_agent, :llm, prev_llm)
      restore(:salix_agent, :group_context_mod, prev_group_context)
    end)

    {:ok, agent: agent}
  end

  test "only the current platform Router prompt can enter the Codex prefix", %{agent: agent} do
    record = SalixAgent.TestSupport.create_control_agent!(agent, %{"role" => "router"})
    {:ok, id} = SalixStore.RuntimeIds.persisted_router_session_id(record)
    {:ok, _} = Fleet.ensure_started(agent, create: false)

    deliver = fn source ->
      billing = %{"surface" => "comma", "entrypoint" => "im_router", "router_agent_id" => agent}
      payload = %{content: "hello", session_id: id, billing_context: billing}
      CaptureLLM.script([done_response("done")])
      {:ok, _} = SalixAgent.deliver(agent, payload, source_message_id: source)
      assert_agent_sessions_settled!(agent)
      assert_received {:llm_request, [head | _], [_ | _]}
      head
    end

    head = deliver.("initial")
    assert head[:static_router_instructions] == true
    assert head.content == read_session!(agent, id).system_prompt
    {:ok, config} = SalixAgent.RoundConfig.build_runtime_session_config(agent, "router", %{})
    runtime = SalixAgent.AgentRuntimeConfig.from_control(record)

    assert head.content ==
             SalixAgent.ToolPolicy.session_prompt(
               "router",
               runtime.prompts,
               agent,
               :internal,
               config.tool_disclosure,
               config
             )

    {:ok, _} = SalixAgent.Control.configure(agent, %{"router_system_prompt" => "Custom"})
    refute deliver.("custom")[:static_router_instructions]
    {:ok, _} = SalixAgent.Control.configure(agent, %{"router_system_prompt" => ""})

    assert deliver.("reset")[:static_router_instructions]
    ctx = %{agent_id: agent, tenant_id: record["tenant_id"], group_id: record["group_id"]}

    {:ok, event} =
      SalixAgent.SkillStore.prepare_group_create(ctx, %{
        "skill_id" => "custom",
        "name" => "custom",
        "description" => "Group text",
        "content" => "Custom"
      })

    {:ok, :created} =
      SalixAgent.SkillStore.commit_operation("create-" <> agent, :created, [event])

    refute deliver.("skill")[:static_router_instructions]
  end

  test "fallback agent instructions and guest policy exclude a Router", %{agent: agent} do
    record = SalixAgent.TestSupport.create_control_agent!(agent, %{"role" => "router"})
    runtime = SalixAgent.AgentRuntimeConfig.from_control(record)

    for override <- [
          %{prompts: %{"system_prompt" => "Custom"}},
          %{purpose: SalixStore.TenantProfiles.guest_router_purpose()}
        ] do
      {:ok, config} =
        SalixAgent.RoundConfig.build_runtime_session_config(agent, "router", %{
          control_record: Map.merge(runtime, override)
        })

      refute config[:static_router_prompt]
    end
  end

  test "a Group search manual with editable target names stays in instructions", %{agent: agent} do
    record = SalixAgent.TestSupport.create_control_agent!(agent, %{"role" => "router"})
    target = SalixStore.Ids.new_group_id(record["tenant_id"])
    SalixAgent.TestSupport.create_control_group!(target, %{"name" => "Editable"})

    SalixAgent.TestSupport.create_control_group!(record["group_id"], %{
      "search_group_ids" => [target]
    })

    {:ok, config} = SalixAgent.RoundConfig.build_runtime_session_config(agent, "router", %{})

    assert Enum.any?(
             config.tool_disclosure["tools"],
             &(&1["name"] == "group.search_conversations")
           )

    refute config[:static_router_prompt]
  end

  @route %{
    base_url: "subscription://worker/v1",
    model: "gpt-6.2-sol",
    prompt_cache_key: "key",
    reasoning: %{"effort" => "high"}
  }
  @tools [%{"name" => "read", "input_schema" => %{"type" => "object"}}]
  @billing %{"surface" => "comma", "entrypoint" => "im_router", "router_agent_id" => "agent"}
  @im_input %{
    id: 1,
    role: "user",
    content: "Question",
    source_message_id: "im",
    accepted_input:
      {1, "user_message", "im", %{"source_message_id" => "im", "billing_context" => @billing}}
  }
  @prompt "  Fixed instructions\n"
  @config %{
    "role" => "router",
    "canonical_router" => true,
    "restricted" => false,
    "tools" => @tools,
    "protocol" => :neutral,
    "mode" => "stream",
    static_router_prompt: @prompt
  }

  defp request(config, patch \\ %{}) do
    session =
      SalixVerifiedKernel.Session.new("agent", @session_id)
      |> SalixVerifiedKernel.Session.export()
      |> Map.merge(%{
        status: :idle,
        system_prompt: @prompt,
        billing_context: @billing,
        messages: [@im_input],
        next_message_id: 2
      })
      |> Map.merge(patch)
      |> SalixVerifiedKernel.Session.open()

    {:ok, result, _} = SalixVerifiedKernel.Session.query(session, :round_request, config)
    result
  end

  for context <- [:absent, :empty] do
    test "a schedule with #{context} billing after an IM turn keeps ordinary instructions", %{
      agent: agent
    } do
      record = SalixAgent.TestSupport.create_control_agent!(agent, %{"role" => "router"})
      {:ok, id} = SalixStore.RuntimeIds.persisted_router_session_id(record)
      {:ok, _} = Fleet.ensure_started(agent, create: false)

      help = %{
        id: "lookup",
        name: "call",
        args: %{"tool" => "help", "params" => %{"tool" => "fs.read_file"}}
      }

      CaptureLLM.script([{:assistant, "", [help]}, done_response("done")])
      billing = %{@billing | "router_agent_id" => agent}
      payload = %{content: "hello", session_id: id, billing_context: billing}
      {:ok, _} = SalixAgent.deliver(agent, payload, source_message_id: "im")
      assert_agent_sessions_settled!(agent)
      assert_received {:llm_request, [initial | _], [_ | _]}
      assert_received {:llm_request, [continued | history], [_ | _]}
      assert initial[:static_router_instructions]
      assert continued[:static_router_instructions]
      assert Enum.any?(history, &(&1[:tool_call_id] == "lookup"))

      schedule = %{content: "run", session_id: id, kind: "schedule", role: "user"}

      schedule =
        if unquote(context) == :empty,
          do: Map.put(schedule, :billing_context, %{}),
          else: schedule

      CaptureLLM.script([done_response("done")])

      {:ok, _} =
        SalixAgent.deliver(agent, schedule,
          source_message_id: "schedule:1:1",
          surface: "schedule"
        )

      assert_agent_sessions_settled!(agent)
      assert_received {:llm_request, [next | _] = messages, tools}
      assert read_session!(agent, id).billing_context == billing
      refute next[:static_router_instructions]

      assert :json.decode(encode(@route, messages, tools, "stream"))["instructions"] ==
               String.trim(next.content)
    end
  end

  test "an inherited billing context cannot qualify an empty or mixed activation" do
    other = %{
      id: 2,
      role: "user",
      content: "schedule",
      source_message_id: "other",
      accepted_input: {2, "user_message", "other", %{"source_message_id" => "other"}}
    }

    foreign = %{@billing | "router_agent_id" => "other"}

    wrong = %{
      other
      | accepted_input:
          {2, "user_message", "other",
           %{"source_message_id" => "other", "billing_context" => foreign}}
    }

    for messages <- [
          [],
          [Map.delete(@im_input, :accepted_input)],
          [%{@im_input | source_message_id: "different"}],
          [%{other | id: 1}, %{@im_input | id: 2}],
          [@im_input, other],
          [@im_input, wrong],
          [@im_input, %{id: 2, role: "runtime", content: "wake"}]
        ] do
      refute hd(request(@config, %{messages: messages, next_message_id: 3}))[
               :static_router_instructions
             ]
    end
  end

  test "a tool wake must match a call from the current IM activation" do
    assistant = %{
      id: 2,
      role: "assistant",
      content: "",
      tool_calls: [%{id: "a", name: "read", args: %{}}]
    }

    result = %{id: 3, role: "tool", tool_call_id: "a", content: "ok"}
    payload = %{"type" => "tool_call_completed", "source_tool_call_id" => "a"}

    wake = %{
      id: 5,
      role: "runtime",
      type: payload["type"],
      source_tool_call_id: "a",
      content: "done",
      accepted_input: {3, "runtime_message", "result", payload}
    }

    call = [@im_input, assistant, result]

    current = %{
      @im_input
      | id: 4,
        source_message_id: "new",
        accepted_input:
          {2, "user_message", "new",
           %{"source_message_id" => "new", "billing_context" => @billing}}
    }

    eligible = fn messages, ack ->
      hd(request(@config, %{messages: messages, last_ack_message_id: ack, next_message_id: 6}))[
        :static_router_instructions
      ]
    end

    assert eligible.(call ++ [wake], 0)
    refute eligible.(call ++ [wake], 3)
    refute eligible.(call ++ [current, wake], 3)
    refute eligible.([@im_input, wake], 0)
    refute eligible.(call ++ [Map.put(wake, :trusted_origin_source_message_ids, ["other"])], 0)
  end

  test "defaulted modes never authorize the Router prefix" do
    config = Map.merge(@config, %{"protocol" => "responses", "cfg" => @route})

    for candidate <- [
          Map.delete(config, "mode"),
          %{config | "mode" => nil},
          %{config | "mode" => false}
        ] do
      assert request(candidate) == request(Map.delete(candidate, :static_router_prompt))
    end
  end

  test "the kernel binds the marker to the current canonical Comma IM Router snapshot" do
    [head | _] = request(@config)

    assert %{role: "summary", system_part: "static_prompt", static_router_instructions: true} =
             head

    for change <- [
          %{"role" => "worker"},
          %{"role" => "guest"},
          %{"restricted" => true},
          %{"canonical_router" => false},
          %{static_router_prompt: "other"}
        ] do
      refute hd(request(Map.merge(@config, change)))[:static_router_instructions]
    end

    for key <- ["role", "restricted", "canonical_router", :static_router_prompt] do
      refute hd(request(Map.delete(@config, key)))[:static_router_instructions]
    end

    for billing <- [
          %{@billing | "surface" => "bridge"},
          %{@billing | "entrypoint" => "conversation_message"},
          %{@billing | "router_agent_id" => "other"}
          | Enum.map(Map.keys(@billing), &Map.delete(@billing, &1))
        ] do
      refute hd(request(@config, %{billing_context: billing}))[:static_router_instructions]
    end
  end

  test "both request paths preserve tool calls, reverse results and Codex options" do
    call = fn id -> %{id: id, name: "read", args: %{}} end

    history = [
      @im_input,
      %{id: 2, role: "assistant", content: "", tool_calls: [call.("a"), call.("b")]},
      %{id: 3, role: "tool", tool_call_id: "b", content: "second"},
      %{id: 4, role: "tool", tool_call_id: "a", content: "first"},
      %{id: 5, role: "assistant", content: "", tool_calls: [call.("c")]},
      %{id: 6, role: "tool", tool_call_id: "c", content: "third"}
    ]

    state = %{messages: history, next_message_id: 7}

    for mode <- ["complete", "stream"], model <- ["gpt-6.2-sol", "gpt-6.3-astra"] do
      route = %{@route | model: model}
      config = Map.merge(@config, %{"protocol" => "responses", "cfg" => route, "mode" => mode})
      plain = :json.decode(request(Map.delete(config, :static_router_prompt), state))
      encoded = request(config, state)
      assert encoded == encode(route, request(@config, state), @tools, mode)
      body = :json.decode(encoded)
      assert byte_size(body["instructions"]) == 47
      assert plain["instructions"] == String.trim(@prompt)

      developer = %{
        "role" => "developer",
        "content" => [%{"type" => "input_text", "text" => plain["instructions"]}]
      }

      assert body == %{
               plain
               | "instructions" => body["instructions"],
                 "input" => [developer | plain["input"]]
             }

      assert Enum.flat_map(body["input"], &List.wrap(&1["call_id"])) == ~w(a b b a c c)
      assert [_ | _] = body["tools"]
      assert body["prompt_cache_key"] == route.prompt_cache_key
      assert body["reasoning"] == route.reasoning
    end
  end

  defp encode(route, messages, tools, mode),
    do:
      SalixVerifiedKernel.Provider.call(
        :encoded_body,
        {"responses", route, messages, tools, mode}
      )

  test "other routes, compacted history and mixed instructions keep the original bytes" do
    for patch <- [
          %{handover: %{"generation" => 1}},
          %{summary: "History"},
          %{
            provider_compaction: %{
              "protocol" => "responses",
              "items" => [%{"type" => "compaction"}]
            }
          }
        ] do
      config =
        Map.merge(@config, %{"protocol" => "responses", "cfg" => @route, "mode" => "stream"})

      assert request(config, patch) == request(Map.delete(config, :static_router_prompt), patch)
    end

    [head, user] = request(@config)

    replay = %{
      role: "assistant",
      provider_meta: %{"responses_items" => [%{"type" => "compaction"}]}
    }

    for {route, first, tail, tools, mode} <- [
          {%{@route | model: "gpt-6.1-sol"}, head, [user], @tools, "stream"},
          {%{@route | base_url: "https://api.openai.com/v1"}, head, [user], @tools, "complete"},
          {@route, head, [user], [], "stream"},
          {@route, head, [user], @tools, "compact"},
          {@route, %{head | content: " "}, [user], @tools, "stream"},
          {@route, %{head | system_part: "handover_preamble"}, [user], @tools, "stream"},
          {@route, head, [%{role: "provider_context", content: ""}, user], @tools, "stream"},
          {@route, head, [%{role: "summary", content: ""}, user], @tools, "stream"},
          {@route, head, [%{role: "system", content: "Other"}, user], @tools, "stream"},
          {@route, head, [user, head], @tools, "stream"},
          {@route, head, [user, replay], @tools, "stream"}
        ] do
      plain = Map.delete(first, :static_router_instructions)

      assert encode(route, [first | tail], tools, mode) ==
               encode(route, [plain | tail], tools, mode)
    end

    plain = Map.delete(head, :static_router_instructions)
    forged = Map.put(plain, "static_router_instructions", true)

    assert encode(@route, [forged, user], @tools, "stream") ==
             encode(@route, [plain, user], @tools, "stream")
  end

  test "normal activations apply configured instructions and retain earlier messages", %{
    agent: agent
  } do
    SalixAgent.TestSupport.create_control_agent!(agent, %{
      "role" => "worker",
      "system_prompt" => "first prompt"
    })

    {:ok, _pid} = Fleet.ensure_started(agent, create: false)

    CaptureLLM.script([done_response("first reply")])

    {:ok, _} =
      SalixAgent.deliver(agent, %{content: "hello", session_id: @session_id},
        source_message_id: "u1"
      )

    assert_agent_sessions_settled!(agent)
    assert_received {:llm_request, first_messages, _tools}

    first_prompt = prompt_from(first_messages)
    assert first_prompt =~ "first prompt"

    first_session = read_session!(agent, @session_id)
    assert first_session.system_prompt == first_prompt
    assert List.last(first_session.messages).content == "first reply"

    {:ok, _agent} = SalixAgent.Control.configure(agent, %{"system_prompt" => "second prompt"})

    CaptureLLM.script([done_response("second reply")])

    {:ok, _} =
      SalixAgent.deliver(agent, %{content: "again", session_id: @session_id},
        source_message_id: "u2"
      )

    assert_agent_sessions_settled!(agent)
    assert_received {:llm_request, second_messages, _tools}

    second_prompt = prompt_from(second_messages)
    refute second_prompt == first_prompt
    assert second_prompt =~ "second prompt"
    refute second_prompt =~ "first prompt"
    assert Enum.any?(second_messages, &(&1[:content] == "first reply"))
    second_session = read_session!(agent, @session_id)
    assert second_session.system_prompt == second_prompt
    assert List.last(second_session.messages).content == "second reply"
  end

  test "old sessions use current configuration and preserve history through replay", %{
    agent: agent
  } do
    SalixAgent.TestSupport.create_control_agent!(agent, %{
      "role" => "worker",
      "system_prompt" => "Current configured instructions."
    })

    old_prompt = "current_date: 2026-09-05"

    custom =
      "\n\nAvailable skills are exposed as session runtime files.\nSkill index: /.runtime/skills/index.md" <>
        "\n\n## Agent Instructions\n\nKeep the stored custom instructions."

    old_snapshot =
      old_prompt <>
        "\n\nSend first, then finish separately.\n\n## Turn reminders\n\n- final_reply=on: obsolete runtime rule" <>
        custom

    {:ok, _} =
      SalixAgent.TestSupport.SessionFixture.commit(agent, @session_id, [
        %{"type" => "session_created", "session_id" => @session_id},
        %{
          "type" => "session_system_prompt",
          "session_id" => @session_id,
          "system_prompt" => old_snapshot
        },
        %{
          "type" => "runtime_message",
          "session_id" => @session_id,
          "from_context_provider" => true,
          "no_wake" => true,
          "message_id" => 1,
          "runtime_message_id" => "legacy-notice",
          "runtime_message_type" => "runtime_guidance",
          "summary" => "old summary",
          "content" => "legacy hidden body"
        },
        %{
          "type" => "assistant",
          "session_id" => @session_id,
          "message_id" => 2,
          "content" => "previous response",
          "do_not_send_to_llm" => %{
            "context_provider_states" => %{
              "migration_notice" => %{"version" => SalixAgent.MigrationNotice.version()}
            }
          }
        },
        %{
          "type" => "ack",
          "session_id" => @session_id,
          "last_ack_message_id" => 2
        }
      ])

    {:ok, _} = Fleet.ensure_started(agent, create: false)
    CaptureLLM.script([done_response("first"), done_response("second")])

    {:ok, _} =
      SalixAgent.deliver(
        agent,
        %{content: "Yesterday's updates, using UTC.", session_id: @session_id},
        source_message_id: "date-request-1"
      )

    assert_agent_sessions_settled!(agent)
    assert_received {:llm_request, first, _}
    migrated = prompt_from(first)
    assert migrated =~ "Current configured instructions."
    refute migrated =~ "Keep the stored custom instructions."
    refute migrated =~ "Send first, then finish separately."
    refute migrated =~ "obsolete runtime rule"
    assert Enum.any?(first, &(&1[:content] == "previous response"))
    today = DateTime.to_date(SystemsClock.utc_now())
    time = Enum.find(first, &(&1[:type] == "time_context"))
    assert time.content =~ Date.to_iso8601(today)
    input = Enum.find(first, &(&1[:source_message_id] == "date-request-1"))
    assert input.input_time["received_at"] =~ Date.to_iso8601(today)

    for {module, function} <- [
          {SalixLlm.Convert, :to_anthropic},
          {SalixLlm.ConvertOpenAI, :to_chat},
          {SalixLlm.ConvertOpenAI, :to_responses_parts}
        ] do
      rendered = apply(module, function, [first]) |> inspect(limit: :infinity)
      assert rendered =~ "/.runtime/skills/index.md"
      refute rendered =~ "legacy hidden body"
    end

    stored = read_session!(agent, @session_id)
    assert stored.system_prompt == migrated

    assert Enum.find(stored.messages, &(&1[:type] == "time_context"))[:content_kind] ==
             "model_context"

    {:ok, _} =
      SalixAgent.deliver(
        agent,
        %{content: "Continue with today's updates, UTC.", session_id: @session_id},
        source_message_id: "date-request-2"
      )

    assert_agent_sessions_settled!(agent)
    assert_received {:llm_request, second, _}
    # The migration happened once: the second request replays the same prompt.
    assert prompt_from(second) == migrated
    assert read_session!(agent, @session_id).system_prompt == migrated
    assert Enum.count(second, &(&1[:type] == "runtime_guidance")) == 2
    assert Enum.count(second, &(&1[:type] == "time_context")) == 2
    # The exact previously prepared notification survives the commit/rebuild.
    assert Enum.find(second, &(&1[:runtime_message_id] == time.runtime_message_id)).content ==
             time.content

    assert Enum.find(second, &(&1[:runtime_message_id] == time.runtime_message_id)).content_kind ==
             "model_context"
  end

  defp prompt_from([%{role: "summary", content: prompt} | _]), do: prompt
  defp prompt_from([%{"role" => "summary", "content" => prompt} | _]), do: prompt

  defp done_response(content) do
    {:assistant, content,
     [
       %{
         id:
           "prompt_snapshot_end_turn_#{SystemsRuntime.Proc.unique_integer([:positive, :monotonic])}",
         name: "end_turn",
         args: %{"outcome" => "done"}
       }
     ]}
  end

  defp read_session!(agent_id, session_id) do
    {:ok, session} = read_state(agent_id, session_id)
    session
  end

  defp assert_agent_sessions_settled!(agent) do
    assert settle_until(fn -> agent_sessions_settled?(agent) end)
  end

  defp agent_sessions_settled?(agent) do
    case InternalSessionStore.list(agent) do
      {:ok, sessions} ->
        Enum.all?(
          sessions,
          &(SalixAgent.InternalSession.derived_state(&1) not in [:queued, :active])
        )

      {:error, :not_found} ->
        true

      {:error, _} ->
        false
    end
  end

  defp restore(app, key, nil), do: SystemsRuntime.delete_env(app, key)
  defp restore(app, key, value), do: SystemsRuntime.put_env(app, key, value)

  # The store hands back an opaque handle; these fixtures assert over the
  # exported state and re-open it whenever a handle is required.
  defp read_state(agent_id, session_id) do
    with {:ok, session} <- SalixAgent.InternalSessionStore.read(agent_id, session_id) do
      {:ok, SalixAgent.InternalSession.export(session)}
    end
  end
end
