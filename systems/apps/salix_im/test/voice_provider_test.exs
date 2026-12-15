defmodule SalixIM.VoiceProviderTest do
  require SystemsRuntime.Proc

  @moduledoc """
  The voice provider (`docs/messaging-voice.md`): Router operations reach the
  live call process through `:pg`, voice connects bind caller numbers under a
  global reservation, and caller PINs lock out after repeated failures.
  """
  use SystemsClock.Case, async: false

  use SalixAgent.TestSupport.Settle
  alias SalixIM.{AgentDeliveryPayload, Provider, ProviderConnects}
  alias SalixIM.TestSupport.RouterFixture
  alias SalixStore.{CasRecord, Ids, Keys, S3}

  @line "+15550001111"
  @caller "+15551234567"

  setup do
    previous = SystemsRuntime.get_env(:salix_store, :s3_backend)
    SystemsRuntime.put_env(:salix_store, :s3_backend, S3.Fake)
    start_supervised!(S3.Fake)
    SalixAgent.TestSupport.configure_control_fixtures!()

    unless SystemsRuntime.Proc.whereis(SalixVoice.PG) do
      start_supervised!(%{id: :voice_pg, start: {:pg, :start_link, [SalixVoice.PG]}})
    end

    on_exit(fn ->
      if previous,
        do: SystemsRuntime.put_env(:salix_store, :s3_backend, previous),
        else: SystemsRuntime.delete_env(:salix_store, :s3_backend)
    end)

    tenant = SalixAgent.TestSupport.new_tenant_id()
    {group_id, router_id} = RouterFixture.group_with_router(tenant)
    %{tenant: tenant, group_id: group_id, router_id: router_id}
  end

  # A stand-in CallActor: joins the call's group and answers provider calls.
  defp fake_call(call_id, reply) do
    test = SystemsRuntime.Proc.self()

    pid =
      SystemsRuntime.Proc.spawn_link(fn ->
        :ok = :pg.join(SalixVoice.PG, {:call, call_id}, SystemsRuntime.Proc.self())
        SystemsRuntime.Proc.send(test, {:joined, SystemsRuntime.Proc.self()})
        call_loop(test, reply)
      end)

    settle_receive({:joined, ^pid})
    pid
  end

  defp call_loop(test, reply) do
    SystemsRuntime.Proc.receive do
      {:"$gen_call", from, message} ->
        SystemsRuntime.Proc.send(test, {:call_received, message})
        GenServer.reply(from, reply)
        call_loop(test, reply)
    end
  end

  defp voice_origin(connect_id, call_id, delegation_id) do
    %{
      "provider" => "voice",
      "source_actor_type" => "provider_user",
      "provider_context" => %{
        "connect_id" => connect_id,
        "chat_id" => call_id,
        "message_id" => delegation_id,
        "from_user_id" => @caller
      }
    }
  end

  describe "voice operations" do
    test "voice.say reaches the call with the source's call and delegation", ctx do
      {:ok, connect} = ProviderConnects.ensure_voice_im_connect(ctx.tenant, ctx.group_id)
      call_id = "vc_" <> Ids.new_connect_id()
      fake_call(call_id, {:ok, %{"delivered" => true, "chunks" => 1}})

      assert {:ok, %{"delivered" => true, "chunks" => 1, "call_id" => ^call_id}} =
               Provider.call_api(ctx.router_id, "voice", "voice.say", %{
                 "connect_id" => connect["connect_id"],
                 "params" => %{"text" => "It is sunny today."},
                 "tool_context" => %{
                   "acting" =>
                     SalixStore.ActingPerson.encode(
                       {:person, voice_origin(connect["connect_id"], call_id, "dlg_1"), nil}
                     )
                 }
               })

      settle_receive({:call_received, {:voice_provider, :say, request}})

      assert request == %{
               "group_id" => ctx.group_id,
               "connect_id" => connect["connect_id"],
               "agent_id" => ctx.router_id,
               "delegation_id" => "dlg_1",
               "delegation_implicit" => true,
               "text" => "It is sunny today."
             }

      # Explicit parameters name another call and no delegation default applies.
      other_call = "vc_" <> Ids.new_connect_id()
      fake_call(other_call, {:ok, %{"ended" => true}})

      assert {:ok, %{"ended" => true}} =
               Provider.call_api(ctx.router_id, "voice", "voice.hang_up", %{
                 "connect_id" => connect["connect_id"],
                 "params" => %{"call_id" => other_call},
                 "tool_context" => %{
                   "acting" =>
                     SalixStore.ActingPerson.encode(
                       {:person, voice_origin(connect["connect_id"], call_id, "dlg_1"), nil}
                     )
                 }
               })

      settle_receive(
        {:call_received, {:voice_provider, :hang_up, %{"delegation_id" => nil, "text" => nil}}}
      )
    end

    test "voice.say and voice.note carry the Worker Task to the call; bad Task fields are refused",
         ctx do
      {:ok, connect} = ProviderConnects.ensure_voice_im_connect(ctx.tenant, ctx.group_id)
      call_id = "vc_" <> Ids.new_connect_id()
      fake_call(call_id, {:ok, %{"delivered" => true}})

      for api <- ["voice.say", "voice.note"] do
        assert {:ok, _} =
                 Provider.call_api(ctx.router_id, "voice", api, %{
                   "connect_id" => connect["connect_id"],
                   "params" => %{
                     "text" => "A Task is fixing it.",
                     "call_id" => call_id,
                     "task_id" => " tsk_1 ",
                     "task_title" => "Fix the login timeout"
                   }
                 })

        settle_receive(
          {:call_received,
           {:voice_provider, _op,
            %{"task_id" => "tsk_1", "task_title" => "Fix the login timeout"}}}
        )
      end

      for bad <- [%{"task_id" => 7}, %{"task_title" => String.duplicate("t", 257)}] do
        assert {:error, message} =
                 Provider.call_api(ctx.router_id, "voice", "voice.say", %{
                   "connect_id" => connect["connect_id"],
                   "params" => Map.merge(%{"text" => "Hi", "call_id" => call_id}, bad)
                 })

        assert message =~ "task_"
      end

      settle_refute_receive({:call_received, _})
    end

    test "voice.present_file reaches the call only for an authenticated Comma app caller", ctx do
      {:ok, connect} = ProviderConnects.ensure_voice_im_connect(ctx.tenant, ctx.group_id)
      call_id = "vc_" <> Ids.new_connect_id()
      fake_call(call_id, {:ok, %{"ok" => true, "presented" => "desktop_card"}})

      origin = fn carrier, kind, principal ->
        %{
          "provider" => "voice",
          "provider_context" => %{
            "chat_id" => call_id,
            "voice_carrier" => carrier,
            "voice_caller_kind" => kind,
            "api_key_principal" => principal
          }
        }
      end

      app = origin.("websocket", "api_key", "api_key|key_1|comma_user|usr_1")
      pstn = origin.("twilio", "e164", nil)

      present = fn origins, params ->
        Provider.call_api(ctx.router_id, "voice", "voice.present_file", %{
          "connect_id" => connect["connect_id"],
          "tool_context" => %{"trusted_origins" => origins},
          "params" =>
            Map.merge(
              %{"call_id" => call_id, "device_id" => "dev_mac", "path" => "~/a.zip"},
              params
            )
        })
      end

      assert {:ok, %{"presented" => "desktop_card", "call_id" => ^call_id}} =
               present.([app], %{"label" => "a.zip"})

      settle_receive({:call_received, {:voice_provider, :present_file, request}})

      assert request == %{
               "group_id" => ctx.group_id,
               "connect_id" => connect["connect_id"],
               "agent_id" => ctx.router_id,
               "caller_user_id" => "usr_1",
               "device_id" => "dev_mac",
               "path" => "~/a.zip",
               "label" => "a.zip"
             }

      denied = SalixStore.VoiceDevicePolicy.denied_message()
      assert {:error, ^denied} = present.([pstn], %{})
      assert {:error, ^denied} = present.([app, pstn], %{})
      assert {:error, ^denied} = present.([], %{})

      for bad <- [
            %{"path" => "/a\0b"},
            %{"path" => "/a\nb"},
            %{"path" => "/a\rb"},
            %{"path" => "Desktop/a.zip"},
            %{"path" => "/" <> String.duplicate("a", 4_096)},
            %{"path" => nil},
            %{"device_id" => "dev mac"},
            %{"device_id" => nil},
            %{"label" => String.duplicate("l", 161)},
            %{"label" => false}
          ] do
        assert {:error, message} = present.([app], bad)
        assert is_binary(message) and message != denied
      end

      settle_refute_receive({:call_received, _})

      assert {:error, %{"error_class" => "voice_call_ended"}} =
               present.([app], %{"call_id" => "vc_gone"})

      # The call's own fence (another user, a phone call) comes back as the denial.
      denying = "vc_" <> Ids.new_connect_id()
      fake_call(denying, {:error, :voice_device_access_denied})
      assert {:error, ^denied} = present.([app], %{"call_id" => denying})
    end

    test "calls speak as the Router unless the Group turned it off", ctx do
      {:ok, connect} = ProviderConnects.ensure_voice_im_connect(ctx.tenant, ctx.group_id)
      connect_id = connect["connect_id"]

      assert %{"router_calls" => true} =
               SalixIM.VoiceConnects.voice_preferences(ctx.group_id, connect_id)

      assert {:ok, _} =
               SalixIM.VoiceConnects.update_voice_preferences(ctx.tenant, ctx.group_id, %{
                 "router_calls" => false
               })

      assert %{"router_calls" => false} =
               SalixIM.VoiceConnects.voice_preferences(ctx.group_id, connect_id)

      # A later change of the voice keeps the choice.
      assert {:ok, _} =
               SalixIM.VoiceConnects.update_voice_preferences(ctx.tenant, ctx.group_id, %{
                 "voice" => nil
               })

      assert %{"router_calls" => false} =
               SalixIM.VoiceConnects.voice_preferences(ctx.group_id, connect_id)
    end

    test "a disabled voice connect cannot reach a call", ctx do
      {:ok, connect} = ProviderConnects.ensure_voice_im_connect(ctx.tenant, ctx.group_id)
      call_id = "vc_" <> Ids.new_connect_id()
      fake_call(call_id, {:ok, %{}})

      :ok = ProviderConnects.disable_im_connect(ctx.tenant, ctx.group_id, connect["connect_id"])

      assert {:error, "connect not found"} =
               Provider.call_api(ctx.router_id, "voice", "voice.say", %{
                 "connect_id" => connect["connect_id"],
                 "params" => %{"text" => "Hello", "call_id" => call_id}
               })

      settle_refute_receive({:call_received, _})
    end
  end

  describe "voice connect and numbers" do
    test "one connect per Group; a number routes to exactly one Group until released", ctx do
      assert {:ok, first} = ProviderConnects.ensure_voice_im_connect(ctx.tenant, ctx.group_id)
      assert {:ok, ^first} = ProviderConnects.ensure_voice_im_connect(ctx.tenant, ctx.group_id)

      assert :ok =
               ProviderConnects.check_voice_number_available(
                 ctx.tenant,
                 ctx.group_id,
                 "twilio",
                 @line,
                 @caller
               )

      assert {:ok, %{"numbers" => [%{"e164" => @caller, "pin_configured" => false}]}} =
               ProviderConnects.confirm_voice_number(
                 ctx.tenant,
                 ctx.group_id,
                 "twilio",
                 @line,
                 @caller
               )

      assert {:ok, %{"group_id" => group_id, "connect_id" => connect_id, "number" => number}} =
               ProviderConnects.find_voice_connect("twilio", @line, @caller)

      assert {group_id, connect_id} == {ctx.group_id, first["connect_id"]}
      assert number["line"] == @line

      # A different line is a different binding.
      assert {:error, :not_found} =
               ProviderConnects.find_voice_connect("twilio", "+15550002222", @caller)

      {other_group, _router} = RouterFixture.group_with_router(ctx.tenant)

      assert {:error, :voice_number_in_use} =
               ProviderConnects.check_voice_number_available(
                 ctx.tenant,
                 other_group,
                 "twilio",
                 @line,
                 @caller
               )

      assert {:error, :voice_number_in_use} =
               ProviderConnects.confirm_voice_number(
                 ctx.tenant,
                 other_group,
                 "twilio",
                 @line,
                 @caller
               )

      assert {:error, {:bad_request, _}} =
               ProviderConnects.confirm_voice_number(
                 ctx.tenant,
                 other_group,
                 "twilio",
                 @line,
                 "15551234567"
               )

      # Deleting the connect releases its Group election and its numbers.
      :ok = ProviderConnects.delete_im_connect(ctx.tenant, ctx.group_id, first["connect_id"])
      assert {:error, :not_found} = ProviderConnects.find_voice_connect("twilio", @line, @caller)

      assert {:ok, %{"group_id" => ^other_group}} =
               ProviderConnects.confirm_voice_number(
                 ctx.tenant,
                 other_group,
                 "twilio",
                 @line,
                 @caller
               )

      assert {:ok, %{"group_id" => ^other_group}} =
               ProviderConnects.find_voice_connect("twilio", @line, @caller)

      assert {:ok, second} = ProviderConnects.ensure_voice_im_connect(ctx.tenant, ctx.group_id)
      refute second["connect_id"] == first["connect_id"]
    end

    test "removing a number releases it to another Group", ctx do
      {:ok, _} =
        ProviderConnects.confirm_voice_number(ctx.tenant, ctx.group_id, "twilio", @line, @caller)

      assert {:ok, %{"numbers" => []}} =
               ProviderConnects.remove_voice_number(ctx.tenant, ctx.group_id, @caller)

      assert {:error, :not_found} = ProviderConnects.find_voice_connect("twilio", @line, @caller)

      assert {:error, :not_found} =
               ProviderConnects.remove_voice_number(ctx.tenant, ctx.group_id, @caller)

      {other_group, _router} = RouterFixture.group_with_router(ctx.tenant)

      assert {:ok, %{"group_id" => ^other_group}} =
               ProviderConnects.confirm_voice_number(
                 ctx.tenant,
                 other_group,
                 "twilio",
                 @line,
                 @caller
               )
    end
  end

  describe "caller PIN" do
    test "the PIN is stored hashed, locks after repeated failures, and a success clears failures",
         ctx do
      {:ok, _} =
        ProviderConnects.confirm_voice_number(ctx.tenant, ctx.group_id, "twilio", @line, @caller)

      assert {:error, {:bad_request, _}} =
               ProviderConnects.set_voice_number_pin(ctx.tenant, ctx.group_id, @caller, "12a4")

      assert {:ok, %{"numbers" => [public]}} =
               ProviderConnects.set_voice_number_pin(ctx.tenant, ctx.group_id, @caller, "4821")

      assert public["pin_configured"] == true
      refute Map.has_key?(public, "pin_hash")

      {:ok, %{"connect_id" => connect_id}} =
        ProviderConnects.get_voice_im_connect(ctx.tenant, ctx.group_id)

      {:ok, stored} = CasRecord.get(Keys.ctl_im_connect(ctx.group_id, connect_id))
      [%{"pin_hash" => hash}] = stored["voice_numbers"]
      refute hash =~ "4821"

      {:ok, listed} = ProviderConnects.list_group_im_connects(ctx.group_id, "voice")
      refute inspect(listed) =~ "pbkdf2"

      verify = fn pin, now ->
        ProviderConnects.verify_voice_pin(
          ctx.group_id,
          connect_id,
          "twilio",
          @line,
          @caller,
          pin,
          max_failures: 3,
          lockout_seconds: 60,
          now_ms: now
        )
      end

      now = SystemsClock.system_time(:millisecond)
      assert {:error, {:invalid_pin, 2}} = verify.("0000", now)
      assert :ok = verify.("4821", now)
      assert {:error, {:invalid_pin, 2}} = verify.("0000", now)
      assert {:error, {:invalid_pin, 1}} = verify.("1111", now)
      assert {:error, {:locked, until}} = verify.("2222", now)
      assert until == now + 60_000

      # The correct PIN is refused while locked.
      assert {:error, {:locked, ^until}} = verify.("4821", now + 1_000)
      assert :ok = verify.("4821", until + 1)

      assert {:ok, %{"numbers" => [%{"pin_configured" => false}]}} =
               ProviderConnects.set_voice_number_pin(ctx.tenant, ctx.group_id, @caller, "")

      assert {:error, :pin_not_configured} = verify.("4821", until + 2)
    end
  end

  describe "Router delivery" do
    test "voice delegation metadata stays in the trusted origin with a caller principal" do
      group_id = Ids.new_group_id(Ids.new_tenant_id())
      router_id = Ids.new_agent_id(group_id)
      home_id = Ids.new_conversation_id()

      group = %{
        "group_id" => group_id,
        "router_agent_id" => router_id,
        "router_conversation_id" => home_id
      }

      router = %{
        "agent_id" => router_id,
        "role" => "router",
        "router_session_id" => Ids.new_session_id()
      }

      metadata = %{
        "provider" => "voice",
        "connect_id" => "cnx_voice",
        "chat_id" => "vc_call",
        "chat_type" => "private",
        "message_id" => "dlg_1",
        "from_user_id" => @caller,
        "from_username" => "Ada",
        "voice_carrier" => "twilio",
        "voice_caller_kind" => "e164",
        "event_type" => "voice.delegation",
        "event_id" => "dlg_1",
        "source_sent_at_ms" => 1_700_000_000_000,
        "source_actor_type" => "provider_user"
      }

      assert {:ok, delivery} =
               AgentDeliveryPayload.provider_router_delivery(
                 group,
                 router,
                 "What is on my calendar?",
                 metadata,
                 source_message_id: "im_provider:voice:cnx_voice:vc_call:dlg_1",
                 trusted_source_text: "What is on my calendar?",
                 session_name: "Voice call"
               )

      origin = delivery["trusted_origin"]
      assert origin["provider"] == "voice"
      assert origin["source_actor_type"] == "provider_user"
      assert origin["source_text"] == "What is on my calendar?"

      assert Map.take(
               origin["provider_context"],
               ~w(chat_id message_id from_user_id connect_id voice_carrier voice_caller_kind)
             ) ==
               %{
                 "chat_id" => "vc_call",
                 "message_id" => "dlg_1",
                 "from_user_id" => @caller,
                 "connect_id" => "cnx_voice",
                 "voice_carrier" => "twilio",
                 "voice_caller_kind" => "e164"
               }

      assert origin["principal_ref"] == %{
               "namespace" => "voice_user",
               "tenant_id" => Ids.tenant_id_from_group!(group_id),
               "subject_id" => @caller,
               "connect_id" => "cnx_voice"
             }

      # A WebSocket call acts with its voice key: no caller principal is sealed.
      ws_metadata =
        Map.merge(metadata, %{
          "from_user_id" => "api_key:gak_v1",
          "voice_carrier" => "websocket",
          "voice_caller_kind" => "api_key",
          "api_key_id" => "gak_v1",
          "api_key_name" => "Kiosk",
          "api_key_principal" => "api_key|gak_v1|comma_user|u1",
          "voice_cua_mode" => true,
          "voice_cua_device_id" => "dev_mac_1",
          "voice_local_device_id" => "dev_desk",
          "source_actor_type" => "provider_system"
        })

      assert {:ok, ws_delivery} =
               AgentDeliveryPayload.provider_router_delivery(
                 group,
                 router,
                 "Hello",
                 ws_metadata,
                 source_message_id: "im_provider:voice:cnx_voice:vc_call:dlg_2"
               )

      ws_origin = ws_delivery["trusted_origin"]
      assert ws_origin["source_actor_type"] == "provider_system"
      refute Map.has_key?(ws_origin, "principal_ref")
      assert ws_origin["provider_context"]["api_key_id"] == "gak_v1"
      assert ws_origin["provider_context"]["voice_carrier"] == "websocket"
      assert ws_origin["provider_context"]["voice_caller_kind"] == "api_key"
      assert ws_origin["provider_context"]["api_key_principal"] == "api_key|gak_v1|comma_user|u1"
      assert ws_origin["provider_context"]["voice_cua_mode"] == true
      assert ws_origin["provider_context"]["voice_cua_device_id"] == "dev_mac_1"
      assert ws_origin["provider_context"]["voice_local_device_id"] == "dev_desk"
      # The Router sees the desktop's device; another provider never renders it.
      assert ws_delivery["content"] =~ "voice_local_device_id=dev_desk"

      assert {:ok, api_delivery} =
               AgentDeliveryPayload.provider_router_delivery(
                 group,
                 router,
                 "Hello",
                 Map.merge(ws_metadata, %{"provider" => "api", "chat_id" => "chat_api"}),
                 source_message_id: "im_provider:api:cnx_api:chat_api:m1"
               )

      assert api_delivery["content"] =~ "chat_id=chat_api"
      refute api_delivery["content"] =~ "voice_local_device_id"

      assert delivery["delivery_session_name"] == "Voice call"
      assert delivery["source_sent_at_ms"] == 1_700_000_000_000
      assert delivery["content"] =~ "chat_id=vc_call"
      assert is_nil(delivery["provider_reply_obligation"])

      assert {:ok, ^home_id} = SalixIM.ConversationIds.group_router(group)
      assert ws_delivery["content"] =~ home_id

      # Quick Control Computer's text-only channel stays marked in the trusted origin, Home still named.
      assert {:ok, text_only_delivery} =
               AgentDeliveryPayload.provider_router_delivery(
                 group,
                 router,
                 "Open Mail",
                 Map.put(ws_metadata, "voice_text_only", true),
                 source_message_id: "im_provider:voice:cnx_voice:vc_call:dlg_3"
               )

      assert text_only_delivery["trusted_origin"]["provider_context"]["voice_text_only"] == true
      assert text_only_delivery["content"] =~ home_id

      assert {:ok, ended_delivery} =
               AgentDeliveryPayload.provider_router_delivery(
                 group,
                 router,
                 "Call ended.",
                 Map.put(ws_metadata, "event_type", "voice.call_ended"),
                 source_message_id: "im_provider:voice:cnx_voice:vc_call:ended"
               )

      refute ended_delivery["content"] =~ home_id

      # Non-voice providers do not expose api_key_principal in provider_context.
      api_metadata =
        Map.merge(ws_metadata, %{
          "provider" => "api",
          "event_type" => "api.message"
        })

      assert {:ok, api_delivery} =
               AgentDeliveryPayload.provider_router_delivery(
                 group,
                 router,
                 "Ping",
                 api_metadata,
                 source_message_id: "im_provider:api:cnx_api:msg_1"
               )

      refute Map.has_key?(api_delivery["trusted_origin"]["provider_context"], "api_key_principal")
      refute Map.has_key?(api_delivery["trusted_origin"]["provider_context"], "voice_cua_mode")

      refute Map.has_key?(
               api_delivery["trusted_origin"]["provider_context"],
               "voice_cua_device_id"
             )
    end

    test "PSTN voice origin refuses station Tasks and marks Salix Tasks as voice_device_access_denied",
         ctx do
      worker =
        SalixAgent.TestSupport.create_control_agent_in_group!(ctx.tenant, ctx.group_id, %{
          "name" => "Worker",
          "role" => "worker"
        })

      worker_id = worker["agent_id"]

      {:ok, _} =
        CasRecord.update(Keys.ctl_group(ctx.group_id), fn g ->
          Map.put(g, "task_agent_id", worker_id)
        end)

      pstn_origin = %{
        "provider" => "voice",
        "source_actor_type" => "provider_user",
        "provider_context" => %{
          "connect_id" => "cnx_voice",
          "chat_id" => "vc_pstn",
          "voice_carrier" => "twilio",
          "voice_caller_kind" => "e164"
        }
      }

      ws_origin = %{
        "provider" => "voice",
        "source_actor_type" => "provider_system",
        "provider_context" => %{
          "connect_id" => "cnx_voice",
          "chat_id" => "vc_ws",
          "voice_carrier" => "websocket",
          "voice_caller_kind" => "api_key",
          "api_key_principal" => "api_key|gak_v1|comma_user|usr_1"
        }
      }

      assert {:error, err} =
               Provider.call_api(ctx.router_id, "internal", "internal.task.create", %{
                 "connect_id" => "internal",
                 "tool_call_id" => "tc_pstn_station",
                 "tool_context" => %{
                   "session_id" => Ids.new_session_id(),
                   "trusted_origins" => [pstn_origin]
                 },
                 "params" => %{
                   "agent_id" => worker_id,
                   "title" => "Run on Mac",
                   "content" => "Open Safari",
                   "runs_on" => %{"kind" => "station", "station_id" => "st_mac"}
                 }
               })

      assert err =~ "voice_device_access_denied"

      assert {:ok, %{"conversation_id" => pstn_task_id}} =
               Provider.call_api(ctx.router_id, "internal", "internal.task.create", %{
                 "connect_id" => "internal",
                 "tool_call_id" => "tc_pstn_salix",
                 "tool_context" => %{
                   "session_id" => Ids.new_session_id(),
                   "trusted_origins" => [pstn_origin]
                 },
                 "params" => %{
                   "agent_id" => worker_id,
                   "title" => "Check weather",
                   "content" => "Check weather in Tokyo",
                   "runs_on" => %{"kind" => "salix"}
                 }
               })

      assert {:ok, pstn_task} =
               SalixIM.Conversations.get_group_conversation_record(ctx.group_id, pstn_task_id)

      assert get_in(pstn_task, ["metadata", "voice_device_access_denied"]) == true
      assert is_nil(get_in(pstn_task, ["metadata", "voice_caller_user_id"]))

      assert {:ok, %{"conversation_id" => ws_task_id}} =
               Provider.call_api(ctx.router_id, "internal", "internal.task.create", %{
                 "connect_id" => "internal",
                 "tool_call_id" => "tc_ws_salix",
                 "tool_context" => %{
                   "session_id" => Ids.new_session_id(),
                   "trusted_origins" => [ws_origin]
                 },
                 "params" => %{
                   "agent_id" => worker_id,
                   "title" => "Control Mac",
                   "content" => "Run CUA on device-laptop",
                   "runs_on" => %{"kind" => "salix"}
                 }
               })

      assert {:ok, ws_task} =
               SalixIM.Conversations.get_group_conversation_record(ctx.group_id, ws_task_id)

      refute get_in(ws_task, ["metadata", "voice_device_access_denied"]) == true
      assert get_in(ws_task, ["metadata", "voice_caller_user_id"]) == "usr_1"
    end
  end

  describe "Home message voice_call_id stamping" do
    defp ws_voice_origin(call_id, overrides \\ %{}) do
      provider_ctx =
        Map.merge(
          %{
            "connect_id" => "cnx_voice",
            "chat_id" => call_id,
            "message_id" => "dlg_1",
            "voice_carrier" => "websocket",
            "voice_caller_kind" => "api_key",
            "api_key_principal" => "api_key|gak_v1|comma_user|usr_1"
          },
          overrides
        )

      %{
        "provider" => "voice",
        "source_actor_type" => "provider_system",
        "provider_context" => provider_ctx
      }
    end

    defp send_internal(router_id, conversation_id, text, tool_context, extra_params \\ %{}) do
      Provider.call_api(router_id, "internal", "internal.send_message", %{
        "connect_id" => "internal",
        "tool_call_id" => "tc_" <> Ids.new_connect_id(),
        "tool_context" => tool_context,
        "params" =>
          Map.merge(
            %{
              "conversation_id" => conversation_id,
              "content" => [%{"type" => "text", "text" => text}]
            },
            extra_params
          )
      })
    end

    test "stamps metadata.voice_call_id only on Home messages from a unique authenticated WebSocket voice origin",
         ctx do
      {:ok, %{"conversation_id" => home_id}} =
        SalixIM.RouterConversationInput.ensure(ctx.group_id)

      call_id = "vc_ws_home_1"
      origin = ws_voice_origin(call_id)

      # 1. Authenticated Comma App WebSocket voice turn -> Home message gets stamped and is readable by clients.
      assert {:ok, %{"sent" => true, "message_id" => message_id}} =
               send_internal(ctx.router_id, home_id, "Here is budget.pdf", %{
                 "acting" => SalixStore.ActingPerson.encode({:source, origin, "src_1"}),
                 "trusted_origins" => [origin]
               })

      assert {:ok, stored} =
               SalixIM.Conversations.get_group_conversation_message(
                 ctx.group_id,
                 home_id,
                 message_id
               )

      assert get_in(stored, ["metadata", "voice_call_id"]) == call_id

      assert {:ok, %{"messages" => page_messages}} =
               SalixIM.Conversations.list_group_conversation_message_page(ctx.group_id, home_id)

      page_msg = Enum.find(page_messages, &(&1["message_id"] == message_id))
      assert get_in(page_msg, ["metadata", "voice_call_id"]) == call_id

      # Same call_id repeated across multiple utterances in one batch still stamps cleanly.
      origin_turn_2 = ws_voice_origin(call_id, %{"message_id" => "dlg_2"})

      assert {:ok, %{"sent" => true, "message_id" => batch_msg_id}} =
               send_internal(ctx.router_id, home_id, "Second file", %{
                 "acting" => SalixStore.ActingPerson.encode({:source, origin, "src_1"}),
                 "trusted_origins" => [origin, origin_turn_2]
               })

      assert {:ok, batch_msg} =
               SalixIM.Conversations.get_group_conversation_message(
                 ctx.group_id,
                 home_id,
                 batch_msg_id
               )

      assert get_in(batch_msg, ["metadata", "voice_call_id"]) == call_id

      # 2. Non-Home conversation (agent_task) does NOT get stamped.
      {:ok, task_conv} =
        SalixIM.ConversationInput.create_group_conversation(ctx.group_id, %{
          "kind" => "agent_task",
          "title" => "Worker Task",
          "participants" => [
            %{"actor_type" => "agent", "agent_id" => ctx.router_id, "role_label" => "router"}
          ]
        })

      assert {:ok, %{"sent" => true, "message_id" => task_msg_id}} =
               send_internal(ctx.router_id, task_conv["conversation_id"], "Task update", %{
                 "acting" => SalixStore.ActingPerson.encode({:source, origin, "src_1"}),
                 "trusted_origins" => [origin]
               })

      assert {:ok, task_msg} =
               SalixIM.Conversations.get_group_conversation_message(
                 ctx.group_id,
                 task_conv["conversation_id"],
                 task_msg_id
               )

      assert is_nil(get_in(task_msg, ["metadata", "voice_call_id"]))

      # 3. Non-Home user_chat conversation also does NOT get stamped.
      {:ok, other_chat} =
        SalixIM.ConversationInput.create_group_conversation(ctx.group_id, %{
          "kind" => "user_chat",
          "title" => "Side Chat",
          "participants" => [
            %{"actor_type" => "agent", "agent_id" => ctx.router_id, "role_label" => "router"}
          ]
        })

      assert {:ok, %{"sent" => true, "message_id" => other_msg_id}} =
               send_internal(ctx.router_id, other_chat["conversation_id"], "Side update", %{
                 "acting" => SalixStore.ActingPerson.encode({:source, origin, "src_1"}),
                 "trusted_origins" => [origin]
               })

      assert {:ok, other_msg} =
               SalixIM.Conversations.get_group_conversation_message(
                 ctx.group_id,
                 other_chat["conversation_id"],
                 other_msg_id
               )

      assert is_nil(get_in(other_msg, ["metadata", "voice_call_id"]))
    end

    test "fails closed for untrusted, mixed, multi-call, or non-voice origins and rejects model injection",
         ctx do
      {:ok, %{"conversation_id" => home_id}} =
        SalixIM.RouterConversationInput.ensure(ctx.group_id)

      ws_origin_a = ws_voice_origin("vc_ws_a")
      ws_origin_b = ws_voice_origin("vc_ws_b")

      pstn_origin =
        ws_voice_origin("vc_pstn", %{
          "voice_carrier" => "twilio",
          "voice_caller_kind" => "e164",
          "api_key_principal" => nil
        })

      signal_origin =
        ws_voice_origin("vc_signal", %{
          "voice_carrier" => "signal",
          "voice_caller_kind" => "signal_uuid",
          "api_key_principal" => nil
        })

      system_key_origin =
        ws_voice_origin("vc_sys", %{
          "api_key_principal" => "api_key|gak_sys|system|sys_1"
        })

      blank_call_id_origin = ws_voice_origin("   ")

      slack_origin = %{
        "provider" => "slack",
        "source_actor_type" => "provider_user",
        "provider_context" => %{"channel_id" => "C123", "chat_id" => "C123"}
      }

      fail_closed_contexts = [
        {"pstn", %{"trusted_origins" => [pstn_origin]}},
        {"signal", %{"trusted_origins" => [signal_origin]}},
        {"system_key", %{"trusted_origins" => [system_key_origin]}},
        {"blank_call_id", %{"trusted_origins" => [blank_call_id_origin]}},
        {"non_voice", %{"trusted_origins" => [slack_origin]}},
        {"mixed_with_slack", %{"trusted_origins" => [ws_origin_a, slack_origin]}},
        {"mixed_with_pstn", %{"trusted_origins" => [ws_origin_a, pstn_origin]}},
        {"multiple_call_ids", %{"trusted_origins" => [ws_origin_a, ws_origin_b]}},
        {"unnamed_acting",
         %{
           "acting" => SalixStore.ActingPerson.encode(:unnamed),
           "trusted_origins" => [ws_origin_a]
         }}
      ]

      for {label, tool_context} <- fail_closed_contexts do
        assert {:ok, %{"sent" => true, "message_id" => msg_id}} =
                 send_internal(ctx.router_id, home_id, "Case: #{label}", tool_context)

        assert {:ok, stored} =
                 SalixIM.Conversations.get_group_conversation_message(
                   ctx.group_id,
                   home_id,
                   msg_id
                 )

        assert is_nil(get_in(stored, ["metadata", "voice_call_id"])),
               "expected #{label} not to stamp metadata.voice_call_id"
      end

      # Model cannot inject voice_call_id or metadata through send_message params.
      assert {:error, err_call_id} =
               send_internal(ctx.router_id, home_id, "Forged", %{}, %{
                 "voice_call_id" => "vc_forged"
               })

      assert err_call_id =~ "accepts only"

      assert {:error, err_meta} =
               send_internal(ctx.router_id, home_id, "Forged meta", %{}, %{
                 "metadata" => %{"voice_call_id" => "vc_forged"}
               })

      assert err_meta =~ "accepts only"
    end
  end
end
