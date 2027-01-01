defmodule SalixIM.VoiceCuaTaskModelTest do
  use SystemsClock.Case, async: false

  alias SalixIM.{
    ConversationParticipantProjection,
    ConversationServer,
    Provider,
    TaskConversationInput
  }

  alias SalixStore.{ActingPerson, CasRecord, Ids, Keys, S3}

  defmodule FakeTaskCreate do
    @moduledoc false
    @behaviour SalixIM.Ports.TaskCreate

    def set_owner(pid), do: SystemsRuntime.PersistentTerm.put({__MODULE__, :owner}, pid)

    def set_voice_cua_model(model),
      do: SystemsRuntime.PersistentTerm.put({__MODULE__, :voice_cua_model}, model)

    def set_platform_routing(policy),
      do: SystemsRuntime.PersistentTerm.put({__MODULE__, :platform_routing}, policy)

    def reset do
      for key <- [:owner, :voice_cua_model, :platform_routing] do
        SystemsRuntime.PersistentTerm.erase({__MODULE__, key})
      end
    end

    @impl true
    def create_task_conversation(group_id, delegator_agent_id, target_agent_id, attrs) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.PersistentTerm.get({__MODULE__, :owner}),
        {:task_create, group_id, delegator_agent_id, target_agent_id, attrs}
      )

      with {:ok, conversation_id, attrs} <-
             ConversationServer.reserve_task_conversation(
               group_id,
               delegator_agent_id,
               target_agent_id,
               attrs
             ) do
        initial_message = %{
          "kind" => "message",
          "actor_type" => "agent",
          "agent_id" => delegator_agent_id,
          "content" => attrs["content"]
        }

        TaskConversationInput.create_with_id(
          group_id,
          conversation_id,
          delegator_agent_id,
          target_agent_id,
          attrs
          |> Map.put("schedule", %{
            "schedule_id" => nil,
            "command" => String.trim(attrs["content"])
          })
          |> Map.put("initial_message_attrs", initial_message)
        )
      end
    end

    @impl true
    def session_model(_scope, choice), do: {:ok, choice}

    @impl true
    def voice_cua_task_model(_scope),
      do: {:ok, SystemsRuntime.PersistentTerm.get({__MODULE__, :voice_cua_model}, nil)}

    @impl true
    def platform_routing,
      do: SystemsRuntime.PersistentTerm.get({__MODULE__, :platform_routing}, nil)

    @impl true
    def select_model(_context, _policy, _content) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.PersistentTerm.get({__MODULE__, :owner}),
        :select_model_called
      )

      {:ok, %{"kind" => "platform", "tier" => "worker", "model" => "gpt-6-sol"}, %{}}
    end
  end

  setup do
    previous_mod = SystemsRuntime.fetch_env(:salix_im, :task_create_mod)
    if SystemsRuntime.Proc.whereis(S3.Fake), do: S3.Fake.reset(), else: start_supervised!(S3.Fake)

    SystemsRuntime.put_env(:salix_im, :task_create_mod, FakeTaskCreate)
    FakeTaskCreate.set_owner(SystemsRuntime.Proc.self())

    on_exit(fn ->
      FakeTaskCreate.reset()
      SalixAgent.TestSupport.stop_all_agents()

      case previous_mod do
        {:ok, mod} -> SystemsRuntime.put_env(:salix_im, :task_create_mod, mod)
        :error -> SystemsRuntime.delete_env(:salix_im, :task_create_mod)
      end
    end)

    router_id = SalixAgent.TestSupport.new_agent_id()
    router = SalixAgent.TestSupport.create_control_agent!(router_id, %{role: "router"})
    group_id = router["group_id"]
    tenant_id = router["tenant_id"]

    worker_id = Ids.new_agent_id(group_id)

    _worker =
      SalixAgent.TestSupport.create_control_agent!(worker_id, %{
        role: "worker",
        group_id: group_id,
        tenant_id: tenant_id
      })

    {:ok, _} =
      CasRecord.update(Keys.ctl_group(group_id), fn g ->
        g
        |> Map.put("router_agent_id", router_id)
        |> Map.put("task_agent_id", worker_id)
      end)

    {:ok, tenant_id: tenant_id, group_id: group_id, router_id: router_id, worker_id: worker_id}
  end

  test "QCC voice_cua_mode locks gpt-6.1-terra low after reservation, skips platform Jev, and replays idempotently after key change",
       %{
         group_id: group_id,
         router_id: router_id,
         worker_id: worker_id
       } do
    terra_choice = %{
      "kind" => "platform",
      "tier" => "worker",
      "model" => "gpt-6.1-terra",
      "reasoning_effort" => "low"
    }

    FakeTaskCreate.set_voice_cua_model(terra_choice)
    FakeTaskCreate.set_platform_routing(routes_policy())

    origin = voice_origin(group_id, "del1", %{"voice_cua_mode" => true})
    params = %{"agent_id" => worker_id, "content" => "Click Submit on the desktop browser"}
    call_opts = [session_id: Ids.new_session_id(), tool_call_id: "tc-replay-1"]

    assert {:ok, %{"conversation_id" => conv_id}} =
             call_create_task(router_id, params, origin, call_opts)

    # Provider.Internal keeps reservation attrs free of dynamic default session_model.
    assert_received {:task_create, _, _, ^worker_id, attrs}
    assert attrs["conversation_metadata"]["voice_cua_mode"] == true
    refute Map.has_key?(attrs, "session_model")

    # Worker participant receives gpt-6.1-terra low and platform Jev routing is skipped.
    assert worker_session_model(group_id, conv_id, worker_id) == terra_choice
    refute_received :select_model_called

    # Replaying the exact same command after platform key availability changes reuses the Task without conflict.
    FakeTaskCreate.set_voice_cua_model(nil)

    assert {:ok, %{"conversation_id" => ^conv_id}} =
             call_create_task(router_id, params, origin, call_opts)

    assert_received {:task_create, _, _, ^worker_id, _replay_attrs}
    assert worker_session_model(group_id, conv_id, worker_id) == terra_choice
  end

  test "Group routes and jev never route a CUA Task; plain Tasks still route", %{
    tenant_id: tenant_id,
    group_id: group_id,
    router_id: router_id,
    worker_id: worker_id
  } do
    FakeTaskCreate.set_voice_cua_model(terra_choice())

    for {policy, n} <- [{routes_policy(), 1}, {jev_policy(), 2}] do
      {:ok, _} =
        Salix.Control.Groups.update(group_id, %{"task_model_selection" => policy}, tenant_id)

      qcc = voice_origin(group_id, "del-qcc-#{n}", %{"voice_cua_mode" => true})

      assert {:ok, %{"conversation_id" => qcc_conv}} =
               call_create_task(router_id, %{"agent_id" => worker_id, "content" => "Click"}, qcc)

      assert {:ok, %{"conversation_id" => cu_conv}} =
               call_create_task(
                 router_id,
                 %{"agent_id" => worker_id, "content" => "Fill form", "computer_use" => true},
                 slack_origin(group_id, "cu#{n}")
               )

      assert worker_session_model(group_id, qcc_conv, worker_id) == terra_choice()
      assert worker_session_model(group_id, cu_conv, worker_id) == terra_choice()
      refute_received :select_model_called

      assert {:ok, %{"conversation_id" => plain_conv}} =
               call_create_task(
                 router_id,
                 %{"agent_id" => worker_id, "content" => "Summarize"},
                 slack_origin(group_id, "plain#{n}")
               )

      assert_received :select_model_called
      assert worker_session_model(group_id, plain_conv, worker_id)["model"] == "gpt-6-sol"
    end

    # Group explicit policy still rejects omitted model instead of injecting QCC default.
    explicit_policy = %{
      "mode" => "explicit",
      "actions" => [%{"model" => "gpt-6.1-sol", "reasoning_effort" => "high"}]
    }

    {:ok, _} =
      Salix.Control.Groups.update(
        group_id,
        %{"task_model_selection" => explicit_policy},
        tenant_id
      )

    for {params, origin} <- [
          {%{}, voice_origin(group_id, "del-explicit", %{"voice_cua_mode" => true})},
          {%{"computer_use" => true}, slack_origin(group_id, "explicit")}
        ] do
      assert {:error, msg} =
               call_create_task(
                 router_id,
                 Map.merge(params, %{"agent_id" => worker_id, "content" => "Omitted model"}),
                 origin
               )

      assert msg =~ "choose an allowed model"
    end
  end

  test "explicit model overrides QCC default", %{
    group_id: group_id,
    router_id: router_id,
    worker_id: worker_id
  } do
    FakeTaskCreate.set_voice_cua_model(%{
      "kind" => "platform",
      "tier" => "worker",
      "model" => "gpt-6.1-terra",
      "reasoning_effort" => "low"
    })

    explicit = %{"kind" => "catalog", "model" => "gpt-6.1-sol", "reasoning_effort" => "high"}
    origin = voice_origin(group_id, "del2", %{"voice_cua_mode" => true})

    assert {:ok, %{"conversation_id" => conv_id}} =
             call_create_task(
               router_id,
               %{
                 "agent_id" => worker_id,
                 "content" => "Inspect browser with explicit model",
                 "model" => explicit
               },
               origin
             )

    assert_received {:task_create, _, _, ^worker_id, attrs}
    assert attrs["conversation_metadata"]["voice_cua_mode"] == true
    assert attrs["session_model"] == explicit
    assert worker_session_model(group_id, conv_id, worker_id) == explicit
  end

  test "normal voice calls and non-voice chats are unaffected", %{
    group_id: group_id,
    router_id: router_id,
    worker_id: worker_id
  } do
    FakeTaskCreate.set_voice_cua_model(%{
      "kind" => "platform",
      "tier" => "worker",
      "model" => "gpt-6.1-terra",
      "reasoning_effort" => "low"
    })

    assert {:ok, %{"conversation_id" => voice_conv}} =
             call_create_task(
               router_id,
               %{"agent_id" => worker_id, "content" => "Summarize my calendar"},
               voice_origin(group_id, "del3", %{})
             )

    assert_received {:task_create, _, _, ^worker_id, voice_attrs}
    refute Map.has_key?(voice_attrs["conversation_metadata"], "voice_cua_mode")
    assert worker_session_model(group_id, voice_conv, worker_id) == nil

    slack_origin = %{
      "provider" => "slack",
      "agent_group_id" => group_id,
      "source_actor_type" => "provider_user",
      "source_message_id" => "im_provider:slack:cnt:ch:ts1",
      "provider_context" => %{"voice_cua_mode" => true}
    }

    assert {:ok, %{"conversation_id" => slack_conv}} =
             call_create_task(
               router_id,
               %{"agent_id" => worker_id, "content" => "Normal slack task"},
               slack_origin
             )

    assert_received {:task_create, _, _, ^worker_id, slack_attrs}
    refute Map.has_key?(slack_attrs["conversation_metadata"], "voice_cua_mode")
    assert worker_session_model(group_id, slack_conv, worker_id) == nil
  end

  test "unavailable gpt-6.1-terra falls back to the static default without routing", %{
    tenant_id: tenant_id,
    group_id: group_id,
    router_id: router_id,
    worker_id: worker_id
  } do
    FakeTaskCreate.set_voice_cua_model(nil)
    FakeTaskCreate.set_platform_routing(routes_policy())

    assert {:ok, %{"conversation_id" => conv_id}} =
             call_create_task(
               router_id,
               %{"agent_id" => worker_id, "content" => "Click settings button"},
               voice_origin(group_id, "del4", %{"voice_cua_mode" => true})
             )

    assert_received {:task_create, _, _, ^worker_id, attrs}
    assert attrs["conversation_metadata"]["voice_cua_mode"] == true
    assert worker_session_model(group_id, conv_id, worker_id) == nil

    {:ok, _} =
      Salix.Control.Groups.update(
        group_id,
        %{"task_model_selection" => routes_policy()},
        tenant_id
      )

    assert {:ok, %{"conversation_id" => cu_conv}} =
             call_create_task(
               router_id,
               %{"agent_id" => worker_id, "content" => "Open the app", "computer_use" => true},
               slack_origin(group_id, "fb")
             )

    assert worker_session_model(group_id, cu_conv, worker_id) == nil

    assert {:ok, %{"conversation_id" => multi_conv}} =
             call_create_task(
               router_id,
               %{
                 "agent_id" => worker_id,
                 "content" => "Drive two windows",
                 "computer_use" => true,
                 "sessions" => [%{"slot" => "lead", "primary" => true}]
               },
               slack_origin(group_id, "fb-multi")
             )

    assert worker_session_model(group_id, multi_conv, worker_id) == nil

    default = %{"kind" => "catalog", "model" => "gpt-6-sol", "reasoning_effort" => "high"}

    {:ok, _} =
      CasRecord.update(Keys.ctl_group(group_id), &Map.put(&1, "default_task_model", default))

    assert {:ok, %{"conversation_id" => default_conv}} =
             call_create_task(
               router_id,
               %{"agent_id" => worker_id, "content" => "Open settings", "computer_use" => true},
               slack_origin(group_id, "fb-default")
             )

    assert worker_session_model(group_id, default_conv, worker_id) == nil
    assert {:ok, worker} = SalixIM.GroupDirectory.get_agent(worker_id)

    assert {:ok, ^default, :pinned} =
             SalixAgent.AgentModel.worker_session_choice(worker, :execution)

    refute_received :select_model_called
  end

  test "computer_use is a strict boolean and keeps the voice device denial", %{
    group_id: group_id,
    router_id: router_id,
    worker_id: worker_id
  } do
    FakeTaskCreate.set_voice_cua_model(terra_choice())

    for bad <- ["true", nil] do
      assert {:error, "computer_use must be a boolean"} =
               call_create_task(
                 router_id,
                 %{"agent_id" => worker_id, "content" => "Click", "computer_use" => bad},
                 slack_origin(group_id, "bad")
               )
    end

    chat = slack_origin(group_id, "chat-cu")

    assert {:ok, _} =
             call_create_task(
               router_id,
               %{"agent_id" => worker_id, "content" => "Click Save", "computer_use" => true},
               chat
             )

    assert_received {:task_create, _, _, ^worker_id, chat_attrs}
    refute Map.has_key?(chat_attrs["conversation_metadata"], "voice_cua_mode")
    refute Map.has_key?(chat_attrs["conversation_metadata"], "voice_caller_user_id")

    refute SalixStore.VoiceDevicePolicy.direct_screen(%{
             "trusted_origins" => [Map.merge(chat, chat_attrs["conversation_metadata"])]
           })

    phone =
      voice_origin(group_id, "del-phone", %{})
      |> put_in(["provider_context", "voice_carrier"], "twilio")

    assert {:ok, %{"conversation_id" => _}} =
             call_create_task(
               router_id,
               %{"agent_id" => worker_id, "content" => "Click Save", "computer_use" => true},
               phone
             )

    assert_received {:task_create, _, _, ^worker_id, attrs}
    assert attrs["conversation_metadata"]["computer_use"] == true
    assert attrs["conversation_metadata"]["voice_device_access_denied"] == true
  end

  test "a trusted QCC device reaches the Worker as a target hint; other origins carry none", %{
    group_id: group_id,
    router_id: router_id,
    worker_id: worker_id
  } do
    FakeTaskCreate.set_voice_cua_model(terra_choice())
    cua = %{"voice_cua_mode" => true, "voice_cua_device_id" => "dev_mac_1"}

    assert {:ok, %{"conversation_id" => conv_id}} =
             call_create_task(
               router_id,
               %{"agent_id" => worker_id, "content" => "Click Save"},
               voice_origin(group_id, "del-dev", cua)
             )

    assert_received {:task_create, _, _, ^worker_id, attrs}
    assert attrs["conversation_metadata"]["voice_cua_device_id"] == "dev_mac_1"
    assert worker_context(group_id, conv_id, worker_id) =~ "- voice_cua_device_id: dev_mac_1 ("

    phone =
      voice_origin(group_id, "del-dev-phone", cua)
      |> put_in(["provider_context", "voice_carrier"], "twilio")

    wrong_principal =
      voice_origin(group_id, "del-dev-key", cua)
      |> put_in(["provider_context", "api_key_principal"], "api_key|key1|system")

    chat = slack_origin(group_id, "dev") |> Map.put("provider_context", cua)

    for origin <- [phone, wrong_principal, chat] do
      assert {:ok, %{"conversation_id" => conv}} =
               call_create_task(
                 router_id,
                 %{"agent_id" => worker_id, "content" => "Click Save"},
                 origin
               )

      assert_received {:task_create, _, _, ^worker_id, other}
      refute Map.has_key?(other["conversation_metadata"], "voice_cua_device_id")
      refute worker_context(group_id, conv, worker_id) =~ "voice_cua_device_id"
    end

    # A batch naming a second source is not the lone trusted call.
    mixed = %{
      "trusted_origins" => [
        voice_origin(group_id, "m1", cua),
        voice_origin(group_id, "m2", %{cua | "voice_cua_device_id" => "dev_mac_2"})
      ]
    }

    refute SalixStore.VoiceDevicePolicy.cua_device_id(mixed)

    refute SalixStore.VoiceDevicePolicy.cua_device_id(%{
             "trusted_origins" => [voice_origin(group_id, "m3", cua), chat]
           })
  end

  defp terra_choice do
    %{
      "kind" => "platform",
      "tier" => "worker",
      "model" => "gpt-6.1-terra",
      "reasoning_effort" => "low"
    }
  end

  defp jev_policy do
    %{
      "mode" => "jev",
      "instructions" => "Pick a model.",
      "candidates" =>
        for model <- ["gpt-6-sol", "gpt-6.1-sol"] do
          %{"model" => model, "reasoning_effort" => nil, "description" => model}
        end
    }
  end

  defp slack_origin(group_id, ts) do
    %{
      "provider" => "slack",
      "agent_group_id" => group_id,
      "source_actor_type" => "provider_user",
      "source_message_id" => "im_provider:slack:cnt:ch:#{ts}"
    }
  end

  defp routes_policy do
    %{
      "mode" => "routes",
      "schema_version" => 2,
      "revision" => "rev-1",
      "enabled" => true,
      "entries" => [
        %{
          "key" => "general",
          "description" => "General tasks",
          "model" => %{"kind" => "platform", "tier" => "worker", "model" => "gpt-6-sol"}
        },
        %{
          "key" => "coding",
          "description" => "Coding tasks",
          "model" => %{"kind" => "platform", "tier" => "worker", "model" => "gpt-6.1-sol"}
        }
      ]
    }
  end

  # The Worker's first delivery as it reaches the model: its source context.
  defp worker_context(group_id, conversation_id, worker_id) do
    {:ok, conversation} = SalixIM.Conversations.get_group_conversation(group_id, conversation_id)

    {:ok, [message | _]} =
      SalixIM.Conversations.list_group_conversation_messages(group_id, conversation_id)

    {:ok, participants} =
      ConversationParticipantProjection.list_bounded(group_id, conversation_id)

    worker = Enum.find(participants, &(&1["agent_id"] == worker_id))

    rec =
      conversation
      |> SalixIM.ConversationMessage.delivery_record(message, worker, 1_700_000_000_001)
      |> Map.merge(%{"participant_actor_type" => "agent", "participant_agent_id" => worker_id})

    {:ok, _agent_id, payload, _opts} = SalixIM.ConversationDelivery.materialize_agent(rec)
    hd(payload.pre_deliveries).content
  end

  defp worker_session_model(group_id, conversation_id, worker_id) do
    {:ok, participants} =
      ConversationParticipantProjection.list_bounded(group_id, conversation_id)

    participants
    |> Enum.find(&(&1["agent_id"] == worker_id))
    |> get_in(["payload", "session_model"])
  end

  defp voice_origin(group_id, del_id, extra_ctx) do
    %{
      "provider" => "voice",
      "agent_group_id" => group_id,
      "source_actor_type" => "provider_user",
      "source_message_id" => "im_provider:voice:cnt:call:#{del_id}",
      "provider_context" =>
        Map.merge(
          %{
            "voice_carrier" => "websocket",
            "voice_caller_kind" => "api_key",
            "api_key_principal" => "api_key|key1|comma_user|usr_1"
          },
          extra_ctx
        )
    }
  end

  defp call_create_task(router_id, params, trusted_origin, opts \\ []) do
    src_id = trusted_origin["source_message_id"]

    args = %{
      "connect_id" => "internal",
      "params" => Map.put_new(params, "runs_on", %{"kind" => "default"}),
      "tool_call_id" => Keyword.get(opts, :tool_call_id, "tc-" <> Ids.new_message_id()),
      "tool_context" => %{
        "acting" => ActingPerson.encode({:person, trusted_origin, src_id}),
        "session_id" => Keyword.get(opts, :session_id, Ids.new_session_id()),
        "source_message_ids" => [src_id]
      }
    }

    Provider.call_api(router_id, "internal", "internal.task.create", args)
  end
end
