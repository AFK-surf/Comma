defmodule Salix.Bindings.AgentMeetingTest do
  use SystemsClock.Case, async: false

  alias Salix.Bindings.AgentMeeting
  alias Salix.Control
  alias SalixAgent.AgentControl
  alias SalixStore.{CasRecord, Keys}

  alias SalixIM.{
    ConversationServer,
    Conversations,
    ProviderConversationInput,
    RouterConversationInput
  }

  setup do
    SalixAgent.TestSupport.stop_all_agents()
    previous_s3 = SystemsRuntime.get_env(:salix_store, :s3_backend)
    previous_runtime_driver = SystemsRuntime.get_env(:salix_meet, :runtime_driver)
    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
    SystemsRuntime.delete_env(:salix_meet, :runtime_driver)

    if SystemsRuntime.Proc.whereis(SalixStore.S3.Fake) do
      SalixStore.S3.Fake.reset()
    else
      start_supervised!(SalixStore.S3.Fake)
    end

    assert {:ok, %{"tenant_id" => tenant_id}} =
             Control.create_tenant(%{"name" => "Agent meeting source tenant"})

    assert {:ok, %{"group_id" => group_id}} =
             Control.create_group(%{"name" => "Agent meeting source group"}, tenant_id)

    assert {:ok, %{"agent_id" => router_id}} =
             AgentControl.create(
               %{"group_id" => group_id, "name" => "Router", "role" => "router"},
               tenant_id
             )

    assert {:ok, _group} =
             Control.update_group(group_id, %{"router_agent_id" => router_id}, tenant_id)

    on_exit(fn ->
      SalixAgent.TestSupport.stop_all_agents()

      if previous_s3,
        do: SystemsRuntime.put_env(:salix_store, :s3_backend, previous_s3),
        else: SystemsRuntime.delete_env(:salix_store, :s3_backend)

      if previous_runtime_driver,
        do: SystemsRuntime.put_env(:salix_meet, :runtime_driver, previous_runtime_driver),
        else: SystemsRuntime.delete_env(:salix_meet, :runtime_driver)
    end)

    {:ok, tenant_id: tenant_id, group_id: group_id, router_id: router_id}
  end

  test "a Worker reads its own Group's meeting with its label and never another Group's", %{
    tenant_id: tenant_id,
    group_id: group_id
  } do
    for {key, value} <- [
          meeting_mod: Salix.Bindings.AgentMeeting,
          oauth_store_mod: Salix.Bindings.AgentOAuthStore
        ] do
      previous = SystemsRuntime.fetch_env(:salix_agent, key)
      SystemsRuntime.put_env(:salix_agent, key, value)

      on_exit(fn ->
        case previous do
          {:ok, old} -> SystemsRuntime.put_env(:salix_agent, key, old)
          :error -> SystemsRuntime.delete_env(:salix_agent, key)
        end
      end)
    end

    :ok = SalixStore.MeetingGroupProjections.mark_ready(%{"mode" => "test"})
    :ok = SalixStore.MeetingGroupProjectionReadiness.refresh()

    assert {:ok, %{"group_id" => other_group}} =
             Control.create_group(%{"name" => "Another group"}, tenant_id)

    assert {:ok, %{"agent_id" => worker_id}} =
             AgentControl.create(
               %{"group_id" => group_id, "name" => "Worker", "role" => "worker"},
               tenant_id
             )

    own = "mtg-worker-own-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    foreign = "mtg-worker-foreign-#{SystemsRuntime.Proc.unique_integer([:positive])}"

    for {id, group} <- [{own, group_id}, {foreign, other_group}] do
      {:ok, _doc, _etag} =
        SalixMeet.Store.create_once(id,
          state: %{
            "tenant_id" => tenant_id,
            "group_id" => group,
            "provider" => "slack",
            "status" => "done"
          }
        )
    end

    ctx =
      %{agent_id: worker_id, group_id: group_id, role: "worker", runtime_kind: :internal}
      |> SalixAgent.TestSupport.with_plugin_projection()

    ctx =
      Map.put(
        ctx,
        :tool_disclosure,
        SalixAgent.ToolDisclosure.materialize("worker", :internal, ctx)
      )

    call = fn id -> %{id: "t-#{id}", name: "meeting.get", args: %{"meeting_id" => id}} end

    assert [%{error: false, content: content}] =
             SalixAgent.Tools.execute([call.(own)], ctx)

    assert Jason.decode!(content)["meeting_id"] == own

    assert [%{error: true, content: refused}] = SalixAgent.Tools.execute([call.(foreign)], ctx)
    assert refused =~ "not_found"
  end

  test "direct Feishu human origin reaches the provider meeting boundary", %{
    tenant_id: tenant_id,
    group_id: group_id,
    router_id: router_id
  } do
    connect_id = "feishu-direct-human"

    assert {:ok, _connect} =
             CasRecord.create(Keys.ctl_im_connect(group_id, connect_id), %{
               "tenant_id" => tenant_id,
               "group_id" => group_id,
               "connect_id" => connect_id,
               "provider" => "feishu",
               "status" => "connected"
             })

    source_message_id = "im_provider:feishu:#{connect_id}:om_direct_human"

    assert {:error, :meeting_runtime_not_configured} =
             AgentMeeting.join(group_id, %{}, %{
               "agent_id" => router_id,
               "group_id" => group_id,
               "role" => "router",
               "acting" =>
                 SalixStore.ActingPerson.encode(
                   {:person,
                    %{
                      "provider" => "feishu",
                      "agent_group_id" => group_id,
                      "source_actor_type" => "provider_user",
                      "source_message_id" => source_message_id,
                      "source_text" => "加入会议 https://meet.google.com/abc-defg-hij",
                      "provider_context" => %{
                        "connect_id" => connect_id,
                        "chat_id" => "oc_direct_human",
                        "chat_type" => "group",
                        "message_id" => "om_direct_human",
                        "sender_type" => "user",
                        "sender_open_id" => "ou_direct_human"
                      }
                    }, source_message_id}
                 )
             })
  end

  # A CMFT machine's `meeting.join` (`SalixAgent.ExternalToolCall`) reads the
  # person's whole message: a long one's dispatch token carries no origin, and
  # the input's dedupe row gives it whole, without reading the Session.
  defmodule CmftDispatcher do
    def maybe_dispatch_staged_delivery(_agent_id, _entry, _opts),
      do: {:cmft_forward, fn -> {:ok, %{"ok" => true}} end}
  end

  test "a CMFT meeting.join finds the Meet link at the end of a long message", %{
    tenant_id: tenant_id,
    group_id: group_id,
    router_id: router_id
  } do
    previous = SystemsRuntime.get_env(:salix_agent, :cmft_inbound_dispatcher)
    SystemsRuntime.put_env(:salix_agent, :cmft_inbound_dispatcher, CmftDispatcher)

    on_exit(fn ->
      if previous,
        do: SystemsRuntime.put_env(:salix_agent, :cmft_inbound_dispatcher, previous),
        else: SystemsRuntime.delete_env(:salix_agent, :cmft_inbound_dispatcher)
    end)

    connect_id = "feishu-cmft-long"

    assert {:ok, _connect} =
             CasRecord.create(Keys.ctl_im_connect(group_id, connect_id), %{
               "tenant_id" => tenant_id,
               "group_id" => group_id,
               "connect_id" => connect_id,
               "provider" => "feishu",
               "status" => "connected"
             })

    {:ok, router} = AgentControl.get_record(router_id)
    {:ok, session_id} = SalixStore.RuntimeIds.persisted_router_session_id(router)
    source_message_id = "im_provider:feishu:#{connect_id}:om_long"
    text = String.duplicate("会", 1_070) <> " https://meet.google.com/abc-defg-hij"
    assert byte_size(text) > 3_200

    origin = %{
      "provider" => "feishu",
      "agent_group_id" => group_id,
      "source_actor_type" => "provider_user",
      "source_message_id" => source_message_id,
      "source_text" => text,
      "provider_context" => %{
        "connect_id" => connect_id,
        "chat_id" => "oc_long",
        "chat_type" => "group",
        "message_id" => "om_long",
        "sender_type" => "user",
        "sender_open_id" => "ou_long"
      }
    }

    assert {:ok, :committed, []} =
             SalixAgent.AgentActor.SessionDelivery.stage(
               router_id,
               %{
                 source_message_id: source_message_id,
                 payload: %{
                   session_id: session_id,
                   kind: "user",
                   role: "user",
                   content: text,
                   trusted_origin: origin
                 }
               },
               cmft_check: true
             )

    join = fn inline ->
      {:ok, result} =
        SalixAgent.ExternalToolCall.execute(router_id, session_id, "meeting.join", %{},
          role: "router",
          source_message_ids: [source_message_id],
          requester_source_message_ids: [source_message_id],
          origins: inline
        )

      to_string(result[:content])
    end

    # A meeting runtime is configured, so the join reaches the link check
    # (it stops later, at the Feishu app this test has none of).
    SystemsRuntime.put_env(:salix_meet, :runtime_driver, fn _doc -> {:error, :test_runtime} end)

    session_reads = :counters.new(1, [])
    handler = {__MODULE__, :session_reads}

    :telemetry.attach(
      handler,
      [:salix_store, :repo, :query],
      fn _event, _measurements, metadata, counter ->
        if (metadata.query || "") =~ ~r/\bsalix_session(s|_records)\b/ and
             session_id in List.wrap(metadata[:params]),
           do: :counters.add(counter, 1, 1)
      end,
      session_reads
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    # A token without the origin: the whole message, from the dedupe row,
    # without reading the Session. The link at its end is found.
    whole = join.(%{})
    assert :counters.get(session_reads, 1) == 0
    refute whole =~ "meet_url_not_in_current_source"
    refute whole =~ "meeting_source_not_unique"
    assert %{"status" => "joining", "provider" => "feishu"} = Jason.decode!(whole)

    # The same message cut short loses the link.
    cut = SalixAgent.ExternalToolCall.compact_origin(origin, 512)
    assert join.(%{source_message_id => cut}) =~ "meeting_source_not_unique"
  end

  # A CMFT machine that calls `meeting.join` as soon as it holds the frame,
  # before it acks: its token carries no origin for a long message.
  defmodule EagerJoinDispatcher do
    def maybe_dispatch_staged_delivery(agent_id, entry, _opts) do
      case SystemsRuntime.get_env(:salix_web, :eager_join_mode, :join) do
        :cloud ->
          :passthrough

        :reject ->
          {:cmft_forward, fn -> {:error, {:cmft_inbound_rejected, :station_full}} end}

        :join ->
          {:cmft_forward,
           fn ->
             source = entry.source_message_id

             {:ok, result} =
               SalixAgent.ExternalToolCall.execute(
                 agent_id,
                 entry.payload.session_id,
                 "meeting.join",
                 %{},
                 role: "router",
                 source_message_ids: [source],
                 requester_source_message_ids: [source],
                 origins: %{}
               )

             SystemsRuntime.Proc.send(SystemsRuntime.Proc.self(), {:joined_before_ack, result})
             {:ok, %{"ok" => true}}
           end}
      end
    end
  end

  test "a CMFT meeting.join made before the ack finds a long Telegram message's person, and a refused frame stays stageable",
       %{tenant_id: tenant_id, group_id: group_id, router_id: router_id} do
    previous = SystemsRuntime.get_env(:salix_agent, :cmft_inbound_dispatcher)
    SystemsRuntime.put_env(:salix_agent, :cmft_inbound_dispatcher, EagerJoinDispatcher)
    SystemsRuntime.put_env(:salix_meet, :runtime_driver, fn _doc -> {:error, :test_runtime} end)

    on_exit(fn ->
      SystemsRuntime.delete_env(:salix_web, :eager_join_mode)

      if previous,
        do: SystemsRuntime.put_env(:salix_agent, :cmft_inbound_dispatcher, previous),
        else: SystemsRuntime.delete_env(:salix_agent, :cmft_inbound_dispatcher)
    end)

    connect_id = "telegram-cmft-long"

    assert {:ok, _connect} =
             CasRecord.create(Keys.ctl_im_connect(group_id, connect_id), %{
               "tenant_id" => tenant_id,
               "group_id" => group_id,
               "connect_id" => connect_id,
               "provider" => "telegram",
               "status" => "connected"
             })

    {:ok, router} = AgentControl.get_record(router_id)
    {:ok, session_id} = SalixStore.RuntimeIds.persisted_router_session_id(router)

    entry = fn message_id ->
      source_message_id = "im_provider:telegram:#{connect_id}:#{message_id}"
      text = String.duplicate("会", 1_070) <> " https://meet.google.com/abc-defg-hij"

      origin = %{
        "provider" => "telegram",
        "agent_group_id" => group_id,
        "source_actor_type" => "provider_user",
        "source_message_id" => source_message_id,
        "source_text" => text,
        "provider_context" => %{
          "connect_id" => connect_id,
          "chat_id" => "tg_chat_1",
          "chat_type" => "private",
          "message_id" => message_id,
          "from_user_id" => "tg_user_1"
        }
      }

      %{
        source_message_id: source_message_id,
        payload: %{
          session_id: session_id,
          kind: "user",
          role: "user",
          content: text,
          trusted_origin: origin
        }
      }
    end

    stage = &SalixAgent.AgentActor.SessionDelivery.stage(router_id, &1, cmft_check: true)

    # The machine joins before it acks, with a token that carries no origin
    # (the message is past the token's 4 KiB): the input's dedupe row
    # already names its person.
    long = entry.("1001")
    assert byte_size(long.payload.content) > 3_200
    assert {:ok, :committed, []} = stage.(long)
    assert_received {:joined_before_ack, result}
    content = to_string(result[:content])
    refute content =~ "router_current_human_request_required"
    refute content =~ "meet_url_not_in_current_source"

    # A frame the machine refuses is no duplicate: its retry, here after the
    # Swarm returned to the cloud, stages it once.
    refused = entry.("1002")
    SystemsRuntime.put_env(:salix_web, :eager_join_mode, :reject)
    assert {:error, {:cmft_inbound_rejected, :station_full}} = stage.(refused)
    assert {:error, {:cmft_inbound_rejected, :station_full}} = stage.(refused)

    assert {:ok, false} =
             SalixAgent.InternalSessionStore.input_committed?(
               router_id,
               session_id,
               refused.source_message_id
             )

    SystemsRuntime.put_env(:salix_web, :eager_join_mode, :cloud)
    assert {:ok, :committed, _wake} = stage.(refused)
    assert {:ok, :duplicate} = stage.(refused)

    assert {:ok, true} =
             SalixAgent.InternalSessionStore.input_committed?(
               router_id,
               session_id,
               refused.source_message_id
             )
  end

  test "direct Feishu app origin cannot authorize Router meeting join", %{
    group_id: group_id,
    router_id: router_id
  } do
    source_message_id = "im_provider:feishu:app-direct:om_app_direct"

    assert {:error, :router_current_human_request_required} =
             AgentMeeting.join(group_id, %{}, %{
               "agent_id" => router_id,
               "group_id" => group_id,
               "role" => "router",
               "acting" =>
                 SalixStore.ActingPerson.encode(
                   {:person,
                    %{
                      "provider" => "feishu",
                      "agent_group_id" => group_id,
                      "source_actor_type" => "provider_user",
                      "source_message_id" => source_message_id,
                      "source_text" => "加入会议 https://meet.google.com/abc-defg-hij",
                      "provider_context" => %{
                        "connect_id" => "app-direct",
                        "chat_id" => "oc_app_direct",
                        "chat_type" => "group",
                        "message_id" => "om_app_direct",
                        "sender_type" => "app",
                        "sender_open_id" => "cli_untrusted_relay"
                      }
                    }, source_message_id}
                 )
             })
  end

  test "stored Feishu app sender cannot authorize Router meeting join", %{
    group_id: group_id,
    router_id: router_id
  } do
    assert {:ok, %{"conversation_id" => conversation_id}} =
             RouterConversationInput.ensure(group_id)

    assert {:ok, %{"participants" => participants}} =
             Conversations.list_group_conversation_participants(group_id, conversation_id)

    router_participant =
      Enum.find(participants, &(&1["actor_type"] == "agent" and &1["agent_id"] == router_id))

    metadata = %{
      "provider" => "feishu",
      "connect_id" => "feishu-app-source",
      "chat_id" => "oc_app_source",
      "chat_type" => "group",
      "message_id" => "om_app_source",
      "trigger_message_id" => "om_app_source",
      "sender_type" => "app",
      "sender_open_id" => "cli_untrusted_relay"
    }

    assert {:ok, participant_attrs} =
             ProviderConversationInput.participant_attrs(%{"metadata" => metadata})

    assert {:ok, provider_participant} =
             ConversationServer.ensure_group_conversation_provider_participant(
               group_id,
               conversation_id,
               participant_attrs
             )

    source_message_id = "im_provider:feishu:app-source"

    assert {:ok, message_attrs} =
             ProviderConversationInput.provider_message_attrs(
               %{
                 "metadata" => metadata,
                 "content" => "https://meet.google.com/abc-defg-hij",
                 "source_message_id" => source_message_id,
                 "created_at" => SystemsClock.system_time(:millisecond)
               },
               provider_participant["participant_id"],
               router_participant["participant_id"],
               [],
               []
             )

    # The general projection still calls this `provider_user`; the final
    # meeting authority gate must use Feishu's sender_type instead.
    assert message_attrs["actor_type"] == "provider_user"

    assert {:ok, %{"message_id" => message_id}} =
             ConversationServer.append_group_conversation_message(
               group_id,
               conversation_id,
               message_attrs
             )

    assert {:error, :router_current_human_request_required} =
             AgentMeeting.join(group_id, %{}, %{
               "agent_id" => router_id,
               "group_id" => group_id,
               "role" => "router",
               "acting" =>
                 SalixStore.ActingPerson.encode(
                   {:person,
                    %{
                      "provider" => "internal",
                      "agent_group_id" => group_id,
                      "conversation_kind" => "user_chat",
                      "source_actor_type" => "provider_user",
                      "conversation_id" => conversation_id,
                      "message_id" => message_id
                    }, source_message_id}
                 )
             })
  end

  test "Round 4 P1-4: Feishu create_once :exists race appends reuse trigger", %{
    tenant_id: tenant_id,
    group_id: group_id,
    router_id: router_id
  } do
    connect_id = "feishu-exists-race"
    meet_url = "https://meet.google.com/abc-defg-hij"

    assert {:ok, _connect} =
             CasRecord.create(Keys.ctl_im_connect(group_id, connect_id), %{
               "tenant_id" => tenant_id,
               "group_id" => group_id,
               "connect_id" => connect_id,
               "provider" => "feishu",
               "status" => "connected"
             })

    meeting_id =
      "mtg-" <>
        (SalixStore.Crypto.hex([
           "comma30-feishu-meeting-v1",
           <<0>>,
           tenant_id,
           <<0>>,
           group_id,
           <<0>>,
           connect_id,
           <<0>>,
           "oc_exists_race",
           <<0>>,
           "om_exists_race",
           <<0>>,
           meet_url
         ])
         |> binary_part(0, 24))

    assert {:ok, _doc, _etag} =
             SalixMeet.Store.create_once(meeting_id,
               state: %{
                 "provider" => "feishu",
                 "tenant_id" => tenant_id,
                 "group_id" => group_id,
                 "connect_id" => connect_id,
                 "feishu_ref" => %{
                   "chat_id" => "oc_heal_index",
                   "chat_type" => "group",
                   "root_message_id" => "om_root_heal",
                   "trigger_message_id" => "om_root_heal"
                 },
                 "meet_url" => meet_url,
                 "status" => "provisioning",
                 "pending_triggers" => [
                   %{"type" => "meeting_trigger", "event_id" => "ev-existing"}
                 ]
               }
             )

    SystemsRuntime.put_env(:salix_meet, :runtime_driver, fn _doc -> {:error, :test_runtime} end)
    source_message_id = "im_provider:feishu:#{connect_id}:om_exists_race"

    assert {:ok,
            %{"meeting_id" => ^meeting_id, "status" => "already_active", "provider" => "feishu"}} =
             AgentMeeting.join(group_id, %{}, %{
               "agent_id" => router_id,
               "group_id" => group_id,
               "role" => "router",
               "acting" =>
                 SalixStore.ActingPerson.encode(
                   {:person,
                    %{
                      "provider" => "feishu",
                      "agent_group_id" => group_id,
                      "source_actor_type" => "provider_user",
                      "source_message_id" => source_message_id,
                      "source_text" => "加入会议 #{meet_url}",
                      "provider_context" => %{
                        "connect_id" => connect_id,
                        "chat_id" => "oc_exists_race",
                        "chat_type" => "group",
                        "message_id" => "om_exists_race",
                        "sender_type" => "user",
                        "sender_open_id" => "ou_exists_race"
                      }
                    }, source_message_id}
                 )
             })

    assert {:ok, %{"state" => state}, _etag} = SalixMeet.Store.get(meeting_id)
    event_ids = Enum.map(SalixMeet.Meeting.pending_triggers(state), & &1["event_id"])
    assert "ev-existing" in event_ids
    assert length(event_ids) == 2
  end

  test "Round 5 P1-4: Feishu same-thread active google meet heals source index and appends reuse trigger",
       %{
         tenant_id: tenant_id,
         group_id: group_id,
         router_id: router_id
       } do
    connect_id = "feishu-heal-index"
    meet_url = "https://meet.google.com/abc-defg-hij"

    assert {:ok, _connect} =
             CasRecord.create(Keys.ctl_im_connect(group_id, connect_id), %{
               "tenant_id" => tenant_id,
               "group_id" => group_id,
               "connect_id" => connect_id,
               "provider" => "feishu",
               "status" => "connected"
             })

    meeting_id =
      "mtg-" <>
        (SalixStore.Crypto.hex([
           "comma30-feishu-meeting-v1",
           <<0>>,
           tenant_id,
           <<0>>,
           group_id,
           <<0>>,
           connect_id,
           <<0>>,
           "oc_heal_index",
           <<0>>,
           "om_root_heal",
           <<0>>,
           meet_url
         ])
         |> binary_part(0, 24))

    assert {:ok, _doc, _etag} =
             SalixMeet.Store.create_once(meeting_id,
               state: %{
                 "provider" => "feishu",
                 "tenant_id" => tenant_id,
                 "group_id" => group_id,
                 "connect_id" => connect_id,
                 "feishu_ref" => %{
                   "chat_id" => "oc_heal_index",
                   "chat_type" => "group",
                   "root_message_id" => "om_root_heal",
                   "trigger_message_id" => "om_root_heal"
                 },
                 "meet_url" => meet_url,
                 "status" => "provisioning",
                 "pending_immediate_join" => true,
                 "pending_triggers" => [%{"type" => "meeting_trigger", "event_id" => "ev-first"}]
               }
             )

    assert {:ok, ^meeting_id, _} = SalixMeet.Store.find_active_google_meet(group_id, meet_url)

    test_pid = self()

    SystemsRuntime.put_env(:salix_meet, :runtime_driver, fn _doc ->
      send(test_pid, {:join_worker, self()})

      receive do
        :release_feishu_heal -> {:ok, %{"status" => "joining"}}
      end
    end)

    source_message_id = "im_provider:feishu:#{connect_id}:om_second_heal"

    assert {:ok,
            %{"meeting_id" => ^meeting_id, "status" => "already_active", "provider" => "feishu"}} =
             AgentMeeting.join(group_id, %{}, %{
               "agent_id" => router_id,
               "group_id" => group_id,
               "role" => "router",
               "acting" =>
                 SalixStore.ActingPerson.encode(
                   {:person,
                    %{
                      "provider" => "feishu",
                      "agent_group_id" => group_id,
                      "source_actor_type" => "provider_user",
                      "source_message_id" => source_message_id,
                      "source_text" => "加入会议 #{meet_url}",
                      "provider_context" => %{
                        "connect_id" => connect_id,
                        "chat_id" => "oc_heal_index",
                        "chat_type" => "group",
                        "root_message_id" => "om_root_heal",
                        "message_id" => "om_second_heal",
                        "sender_type" => "user",
                        "sender_open_id" => "ou_heal"
                      }
                    }, source_message_id}
                 )
             })

    worker_pid =
      receive do
        {:join_worker, pid} -> pid
      end

    try do
      assert {:ok, %{"state" => state}, _etag} = SalixMeet.Store.get(meeting_id)
      event_ids = Enum.map(SalixMeet.Meeting.pending_triggers(state), & &1["event_id"])
      assert "ev-first" in event_ids
      assert length(event_ids) == 2

      # Source index is now healed: a different Meet URL in the same thread is rejected.
      other_source_id = "im_provider:feishu:#{connect_id}:om_third_heal"

      assert {:error, :meeting_thread_has_different_meeting} =
               AgentMeeting.join(group_id, %{}, %{
                 "agent_id" => router_id,
                 "group_id" => group_id,
                 "role" => "router",
                 "acting" =>
                   SalixStore.ActingPerson.encode(
                     {:person,
                      %{
                        "provider" => "feishu",
                        "agent_group_id" => group_id,
                        "source_actor_type" => "provider_user",
                        "source_message_id" => other_source_id,
                        "source_text" => "加入会议 https://meet.google.com/xyz-uvwx-rst",
                        "provider_context" => %{
                          "connect_id" => connect_id,
                          "chat_id" => "oc_heal_index",
                          "chat_type" => "group",
                          "root_message_id" => "om_root_heal",
                          "message_id" => "om_third_heal",
                          "sender_type" => "user",
                          "sender_open_id" => "ou_heal"
                        }
                      }, other_source_id}
                   )
               })
    after
      ref = Process.monitor(worker_pid)
      send(worker_pid, :release_feishu_heal)

      receive do
        {:DOWN, ^ref, :process, ^worker_pid, _} -> :ok
      end
    end
  end
end
