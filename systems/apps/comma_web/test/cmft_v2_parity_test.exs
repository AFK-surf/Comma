defmodule CommaWeb.CmftV2ParityTest do
  require SystemsRuntime.Proc

  use SystemsClock.Case, async: false
  import Ecto.Query
  import Plug.Test
  import Plug.Conn
  import SystemsClock.Assertions, only: [settle_receive: 1]

  alias BridgeForTeams.Cmft
  alias BridgeForTeams.Schema.{Agent, Organization, Project}
  alias Comma.Ports.CmftControl.Cache
  alias Comma.Stations
  alias Comma.Stations.Signature
  alias CommaWeb.{CmftMcpToken, CmftRuntimeEvents, Router, StationSocket}
  alias SalixAgent.AgentActor.SessionDelivery
  alias SalixCluster.TaskSchedules
  alias SalixIM.{ConversationServer, Conversations, TaskPlacement}

  @origin "https://api.comma.test"

  defmodule FakeL4ES do
    @behaviour BridgeForTeams.Cmft.L4ESClient

    @impl true
    def create_sandbox(_group_id, name, opts) do
      if pid = SystemsRuntime.get_env(:comma_web, :cmft_v2_test_pid) do
        send(pid, {:l4es_create, opts})
      end

      {:ok, %{"name" => name, "state" => "running"}}
    end

    @impl true
    def get_sandbox(_group_id, name), do: {:ok, %{"name" => name, "state" => "running"}}

    @impl true
    def stop_sandbox(_group_id, _name), do: :ok

    @impl true
    def delete_sandbox(_group_id, _name), do: :ok
  end

  # A bound Monoid workspace as `SalixEnv.Registry` and `SalixEnv.Connector` see it.
  defmodule FakeWorkspace do
    def get_device(_tenant, group, device_id) do
      if reads = SystemsRuntime.get_env(:comma_web, :cmft_v2_device_reads),
        do: :counters.add(reads, 1, 1)

      case SystemsRuntime.get_env(:comma_web, :cmft_v2_fake_devices, %{}) do
        %{^device_id => device} -> {:ok, Map.put(device, "group_id", group)}
        _ -> {:error, :not_found}
      end
    end

    def request(run_id, method, params, opts) do
      pid = SystemsRuntime.get_env(:comma_web, :cmft_v2_test_pid)
      send(pid, {:workspace_request, run_id, method, params, opts})

      case SystemsRuntime.get_env(:comma_web, :cmft_v2_workspace_answer) do
        nil -> {:ok, %{"ok" => true, "chat_key" => "chat-" <> params["id"]}}
        answer -> answer
      end
    end
  end

  defmodule Recorder do
    @moduledoc false
    @behaviour SalixAgent.EventArchive

    @impl true
    def record(fact) do
      SystemsRuntime.Proc.send(SystemsRuntime.Proc.self(), {:archived, fact})
      :ok
    end
  end

  # The IM seam for Task creation: records what a Task create and its card
  # would send.
  defmodule TaskIM do
    @moduledoc false
    @apis %{
      "internal" => [%{"name" => "internal.task.create", "connect_required" => false}],
      "slack" => [%{"name" => "slack.post_task_card"}, %{"name" => "slack.reply_message"}]
    }

    def provider_manual(provider) do
      case @apis[provider] do
        nil -> {:error, :unsupported}
        apis -> {:ok, %{"provider" => provider, "apis" => apis}}
      end
    end

    def provider_manual(provider, _agent_id), do: provider_manual(provider)
    def list_connects(agent_id, _context), do: list_connects(agent_id)

    def list_connects(_agent_id),
      do:
        {:ok,
         [
           %{"connect_id" => "internal", "provider" => "internal"},
           %{"connect_id" => "sl_1", "provider" => "slack"}
         ]}

    def call_api(_agent_id, _provider, api, args) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.get_env(:comma_web, :cmft_v2_test_pid),
        {:task_im, api, args}
      )

      case api do
        "internal.task.create" ->
          {:ok, %{"created" => true, "conversation_id" => "cnv_task_1", "status" => "active"}}

        _ ->
          {:ok, %{"delivery_status" => "queued", "conversation_id" => "cnv_task_1"}}
      end
    end
  end

  # Fails loudly if the cloud LLM loop ever runs on a CMFT-managed session.
  defmodule NoCloudLlm do
    @moduledoc false
    @behaviour SalixAgent.LLM

    @impl true
    def complete(messages, tools) do
      if pid = SystemsRuntime.get_env(:comma_web, :cmft_v2_test_pid) do
        SystemsRuntime.Proc.send(pid, {:unexpected_cloud_llm_call, messages, tools})
      end

      {:ok, %{content: "unexpected cloud reply", tool_calls: [], stop_reason: "end_turn"}}
    end
  end

  # An agent record store that cannot answer.
  defmodule UnavailableAgentControl do
    @moduledoc false
    def get_record(_agent_id), do: {:error, :timeout}
  end

  # Group credentials as `SalixAgent.OAuthStore` hands them to `oauth.*` tools.
  defmodule OAuthStub do
    @moduledoc false
    defp cfg, do: SystemsRuntime.get_env(:comma_web, :cmft_v2_oauth, %{})

    def agent_oauth_context(_agent_id), do: {:ok, cfg().context}
    def provider_app(_tenant, _provider), do: {:error, :not_configured}
    def bindings_for_group(_group_id), do: {:ok, cfg().bindings}
    def public_base_url, do: nil

    def delete_binding(_tenant, _group_id, _binding_id), do: :ok
  end

  @envs [
    {:bridge_for_teams_core, :cmft_l4es_client},
    {:bridge_for_teams_core, :cmft_device_registry},
    {:comma_web, :api_token},
    {:comma_core, :stations},
    {:salix_store, :stations},
    {:salix_agent, :subscription_storage_key},
    {:salix_agent, :cmft_inbound_dispatcher},
    {:comma_web, :station_mcp_executor},
    {:comma_web, :station_mcp_tools_fn},
    {:comma_web, :cmft_device_registry},
    {:comma_web, :cmft_connector},
    {:salix_agent, :event_archive_mod},
    {:comma_web, :cmft_v2_fake_devices},
    {:comma_web, :cmft_v2_device_reads},
    {:comma_web, :cmft_v2_workspace_answer},
    {:comma_web, :cmft_v2_test_pid},
    {:comma_web, :cmft_v2_oauth},
    {:salix_agent, :oauth_store_mod},
    {:salix_agent, :llm},
    {:salix_im, :slack_req_options},
    {:comma_web, :cmft_agent_control},
    {:salix_agent, :im_provider_mod}
  ]

  setup do
    comma_owner = CommaWeb.TestRepoSandbox.start_owner!(:transaction)
    saved = Map.new(@envs, fn {app, key} -> {{app, key}, SystemsRuntime.get_env(app, key)} end)

    SystemsRuntime.put_env(:bridge_for_teams_core, :cmft_l4es_client, FakeL4ES)
    SystemsRuntime.put_env(:bridge_for_teams_core, :cmft_device_registry, FakeWorkspace)
    SystemsRuntime.put_env(:comma_web, :cmft_device_registry, FakeWorkspace)
    SystemsRuntime.put_env(:comma_web, :cmft_connector, FakeWorkspace)
    SystemsRuntime.put_env(:comma_web, :api_token, "test-cmft-ops-token")
    SystemsRuntime.put_env(:salix_agent, :cmft_inbound_dispatcher, CommaWeb.ChannelBridge)
    SystemsRuntime.put_env(:comma_web, :cmft_v2_test_pid, self())

    SystemsRuntime.put_env(
      :salix_agent,
      :subscription_storage_key,
      SystemsRuntime.Proc.random_bytes(32)
    )

    SalixStore.Repo.delete_all(SalixStore.Stations.SigningKeys.Key)
    SystemsRuntime.put_env(:salix_store, :stations, kek: SystemsRuntime.Proc.random_bytes(32))

    SystemsRuntime.put_env(:comma_core, :stations,
      origin: @origin,
      relay_urls: ["https://relay.comma.test"],
      gateway_keys: [String.duplicate("cd", 32)]
    )

    cleanup_cmft_salix_store()
    Cache.reset_all()

    org = insert_org!("cft-v2")
    project = insert_project!(org, "swarm-v2")
    router = insert_router_agent!(org, project)

    on_exit(fn ->
      Enum.each(saved, fn
        {{app, key}, nil} -> SystemsRuntime.delete_env(app, key)
        {{app, key}, value} -> SystemsRuntime.put_env(app, key, value)
      end)

      cleanup_cmft_salix_store()
      Cache.reset_all()
      BridgeForTeams.Repo.delete(org)
      CommaWeb.TestRepoSandbox.stop_owner(comma_owner)
    end)

    {:ok, org: org, project: project, router: router}
  end

  test "every Router activation reaches one continuous mcp_only Swarm session with its context bundle, and each Worker Session runs isolated",
       %{org: org, project: project, router: router} do
    {station, sock} = setup_cmft_station!(project, "brain")
    router_id = router.salix_agent_id
    router_session = router_session!(router_id)

    slack_origin = %{
      "provider" => "slack",
      "source_message_id" => "slack_src_1",
      "provider_context" => %{
        "connect_id" => "sl_1",
        "channel_id" => "C_ENG",
        "thread_ts" => "1700000001.000100"
      }
    }

    entries = [
      {"slack_src_1",
       %{
         session_id: router_session,
         kind: "user",
         text: "question from slack",
         sender: %{"id" => "U1", "name" => "Lin"},
         trusted_origin: slack_origin
       }},
      # Attachments with no text are a message too: an image block names its
      # file in `file_ref`, a file block (`SalixIM.ConversationDelivery`) in `path`.
      {"img_src_1",
       %{
         session_id: router_session,
         kind: "user",
         text: "",
         trusted_origin: %{"conversation_id" => "cnv_home"},
         trusted_attachment_refs: [
           %{
             "type" => "image",
             "file_name" => "photo.png",
             "mime_type" => "image/png",
             "file_ref" => %{"path" => "/inbox/photo.png"}
           },
           %{
             "type" => "file",
             "file_name" => "spec.pdf",
             "mime_type" => "application/pdf",
             "path" => "/inbox/spec.pdf"
           }
         ]
       }},
      # A schedule fire carries no person's text.
      {"cron_src_1", %{session_id: router_session, kind: "cron", text: ""}}
    ]

    {sock, frames} =
      Enum.reduce(entries, {sock, []}, fn {source, payload}, {sock, acc} ->
        task =
          Task.async(fn ->
            SessionDelivery.stage(router_id, %{source_message_id: source, payload: payload},
              cmft_check: true,
              online_station_ids: [station.id]
            )
          end)

        {sock, frame} = accept_inbound_frame!(sock)
        assert {:ok, :committed, []} = Task.await(task, :infinity)
        {sock, acc ++ [frame]}
      end)

    [slack, image, cron] = frames
    brain = "cmft:router:" <> project.id
    assert Enum.all?(frames, &(&1["thread_key"] == brain))
    assert Enum.all?(frames, &(&1["outbound_mode"] == "mcp_only"))
    assert Enum.all?(frames, &(&1["metadata"]["role"] == "router"))
    assert Enum.all?(frames, &(&1["metadata"]["agent_id"] == router_id))
    assert Enum.all?(frames, &(&1["metadata"]["cft_session_id"] == router_session))

    assert slack["channel"] == "slack"
    assert slack["sender"] == "Lin"
    assert slack["metadata"]["event_kind"] == "user_message"
    assert slack["metadata"]["source_message_id"] == "slack_src_1"
    assert slack["metadata"]["reply_target"]["thread_ts"] == "1700000001.000100"

    # The bundle is the agent's real session prompt for an external runtime:
    # no cloud-loop turn rules, plus the CMFT delivery contract.
    assert slack["system_instructions"] =~ "## Comma Machine for Teams (CMFT) runtime"
    refute slack["system_instructions"] =~ "## Turn rules"
    refute slack["system_instructions"] =~ "outer LLM tool named `call`"
    assert is_integer(slack["context_rev"])
    assert slack["runtime"] == "claude"

    # The station's chat acts as exactly this agent and Session.
    assert %{
             "auth" => "station_ed25519",
             "url" => @origin <> "/v1/comma/stations/mcp",
             "headers" => %{"x-cmft-session-token" => router_token}
           } = slack["session_mcp"]["cft"]

    # It signs this input's source id.
    assert {:ok,
            %{
              station_id: station_id,
              agent_id: ^router_id,
              role: "router",
              source_message_ids: ["slack_src_1"]
            }} = CmftMcpToken.verify(router_token)

    assert station_id == station.id

    assert image["text"] == ""

    assert [
             %{"name" => "photo.png", "mime" => "image/png", "vfs_path" => "/inbox/photo.png"},
             %{"name" => "spec.pdf", "mime" => "application/pdf", "vfs_path" => "/inbox/spec.pdf"}
           ] = image["attachments"]

    assert cron["text"] == ""
    assert cron["metadata"]["event_kind"] == "cron"

    # Lifecycle control frames stay in Salix.
    _ =
      SessionDelivery.stage(
        router_id,
        %{
          source_message_id: "ctl_1",
          payload: %{kind: "session_update", session_id: router_session, name: "x"}
        },
        cmft_check: true,
        online_station_ids: [station.id]
      )

    refute_received {:comma_station_channel_inbound, _, _, _}

    # A re-delivered input the Session already took never reaches the station again.
    assert {:ok, :duplicate} =
             SessionDelivery.stage(
               router_id,
               %{
                 source_message_id: "slack_src_1",
                 payload: %{
                   session_id: router_session,
                   kind: "user",
                   text: "question from slack",
                   trusted_origin: slack_origin
                 }
               },
               cmft_check: true,
               online_station_ids: [station.id]
             )

    refute_received {:comma_station_channel_inbound, _, _, _}

    # A Worker of the Swarm, staged through its own agent owner, runs in its
    # own Session on the CMFT machine.
    worker_id = insert_worker!(org, project, "Research")
    worker_session = "ses1_0000000000000073001"

    worker_task =
      Task.async(fn ->
        SalixAgent.AgentActor.stage_delivery(worker_id, %{
          source_message_id: "task_src_1",
          payload: %{session_id: worker_session, kind: "user", text: "research this"}
        })
      end)

    {_sock, worker_frame} = accept_inbound_frame!(sock)
    assert {:ok, :committed, _} = Task.await(worker_task, :infinity)

    assert worker_frame["thread_key"] ==
             "cmft:worker:#{project.id}:#{worker_id}:#{worker_session}"

    assert worker_frame["metadata"]["role"] == "worker"
    assert worker_frame["metadata"]["agent_id"] == worker_id
    assert worker_frame["system_instructions"] =~ "You are a Worker"

    assert {:ok, %{agent_id: ^worker_id, cft_session_id: ^worker_session, role: "worker"}} =
             CmftMcpToken.verify(
               worker_frame["session_mcp"]["cft"]["headers"]["x-cmft-session-token"]
             )
  end

  test "extracts human-readable CMFT sender from provider context, provider header, agent origin, and channel fallback",
       %{project: project, router: router} do
    {station, sock} = setup_cmft_station!(project, "sender-extract")
    router_id = router.salix_agent_id
    router_session = router_session!(router_id)

    header_body =
      "<system-reminder>Internal note</system-reminder>\n\nSlack message from Bob in #eng:\nCan you review this?"

    entries = [
      {"snd_ctx_1",
       %{
         session_id: router_session,
         kind: "user",
         text: "hello from context",
         trusted_origin: %{
           "provider" => "slack",
           "provider_context" => %{
             "connect_id" => "sl_s1",
             "channel_id" => "C_S1",
             "thread_ts" => "1700000100.000100",
             "sender_name" => "Alice"
           }
         }
       }},
      {"snd_hdr_1",
       %{
         session_id: router_session,
         kind: "user",
         text: header_body,
         trusted_origin: %{
           "provider" => "slack",
           "provider_context" => %{
             "connect_id" => "sl_s1",
             "channel_id" => "C_S1",
             "thread_ts" => "1700000101.000100"
           }
         }
       }},
      {"snd_generic_1",
       %{
         session_id: router_session,
         kind: "user",
         sender: "user",
         text: "Slack message from a user in #eng:\nPing",
         trusted_origin: %{
           "provider" => "slack",
           "provider_context" => %{
             "connect_id" => "sl_s1",
             "channel_id" => "C_S1",
             "thread_ts" => "1700000102.000100"
           }
         }
       }},
      {"snd_agent_1",
       %{
         session_id: router_session,
         kind: "user",
         text: "delegated task",
         trusted_origin: %{
           "provider" => "internal",
           "source_actor_type" => "agent"
         }
       }},
      {"snd_cron_1",
       %{
         session_id: router_session,
         kind: "cron",
         text: ""
       }},
      {"snd_plain_1",
       %{
         session_id: router_session,
         kind: "user",
         text: "plain message"
       }}
    ]

    {_sock, frames} =
      Enum.reduce(entries, {sock, []}, fn {source, payload}, {sock, acc} ->
        task =
          Task.async(fn ->
            SessionDelivery.stage(router_id, %{source_message_id: source, payload: payload},
              cmft_check: true,
              online_station_ids: [station.id]
            )
          end)

        {sock, frame} = accept_inbound_frame!(sock)
        assert {:ok, :committed, []} = Task.await(task, :infinity)
        {sock, acc ++ [frame]}
      end)

    [ctx_frame, hdr_frame, generic_frame, agent_frame, cron_frame, plain_frame] = frames
    assert ctx_frame["sender"] == "Alice"
    assert hdr_frame["sender"] == "Bob"
    assert hdr_frame["text"] == header_body
    assert generic_frame["sender"] == "Slack"
    assert agent_frame["sender"] == "Router"
    assert cron_frame["sender"] == "Comma"
    assert plain_frame["sender"] == "Comma"
  end

  test "a Triage Worker's input stays in Salix cloud runtime instead of forwarding to CMFT, while a plain Worker input still forwards",
       %{org: org, project: project} do
    {station, sock} = setup_cmft_station!(project, "triage")
    worker_id = insert_worker!(org, project, "Triage")

    triage_origin = %{
      "provider" => "internal",
      "source_message_id" => "tri_src_1",
      "triage_investigation" => %{"source_id" => "src_slack_1", "scope" => "triage_investigation"}
    }

    triage_payload = %{
      session_id: "ses1_0000000000000073401",
      kind: "user",
      text: "look into this",
      trusted_origin: triage_origin
    }

    assert :passthrough =
             CommaWeb.ChannelBridge.maybe_dispatch_staged_delivery(
               worker_id,
               %{source_message_id: "tri_src_1", payload: triage_payload},
               online_station_ids: [station.id]
             )

    assert {:ok, :committed, [%{runtime: :internal, session_id: "ses1_0000000000000073401"}]} =
             SessionDelivery.stage(
               worker_id,
               %{source_message_id: "tri_src_1", payload: triage_payload},
               cmft_check: true,
               online_station_ids: [station.id]
             )

    # Already-queued CMFT retry jobs carrying a triage_investigation origin cancel cleanly.
    assert {:cancel, :triage_runs_in_cloud} =
             CommaWeb.CmftDispatchWorker.perform(%Oban.Job{
               args: %{
                 "project_id" => project.id,
                 "group_id" => project.salix_group_id,
                 "agent_id" => worker_id,
                 "cft_session_id" => "ses1_0000000000000073401",
                 "frame" => %{
                   "metadata" => %{"trusted_origin" => triage_origin}
                 }
               }
             })

    # A plain Worker input without triage_investigation still forwards to CMFT.
    plain_payload = %{
      session_id: "ses1_0000000000000073402",
      kind: "user",
      text: "look into this"
    }

    task =
      Task.async(fn ->
        SessionDelivery.stage(
          worker_id,
          %{source_message_id: "plain_src_1", payload: plain_payload},
          cmft_check: true,
          online_station_ids: [station.id]
        )
      end)

    {_sock, plain} = accept_inbound_frame!(sock)
    assert {:ok, :committed, []} = Task.await(task, :infinity)
    refute plain["system_instructions"] =~ "## Triage investigation protocol"
  end

  test "an ambient Triage signal and a later @mention in one thread reach the same Router brain: no Task agent Task and no cloud round",
       %{project: project, router: router} do
    {station, sock} = setup_cmft_station!(project, "one-voice")
    SystemsRuntime.put_env(:salix_agent, :llm, NoCloudLlm)
    router_id = router.salix_agent_id
    router_session = router_session!(router_id)
    thread_ts = "1796265640.631039"
    connect_id = SalixStore.Ids.new_connect_id()

    # The @mention in the thread goes to the Router, as every directed message does.
    mention_id = "im_provider:slack:" <> connect_id <> ":EvMention1"

    task =
      Task.async(fn ->
        SessionDelivery.stage(
          router_id,
          %{
            source_message_id: mention_id,
            payload: %{
              session_id: router_session,
              kind: "user",
              text: "<@UBOT> explain this",
              trusted_origin: %{
                "provider" => "slack",
                "source_actor_type" => "provider_user",
                "source_message_id" => mention_id,
                "provider_context" => %{
                  "connect_id" => connect_id,
                  "channel_id" => "C_ONE",
                  "thread_ts" => thread_ts
                }
              }
            }
          },
          cmft_check: true,
          online_station_ids: [station.id]
        )
      end)

    {sock, mention} = accept_inbound_frame!(sock)
    assert {:ok, :committed, []} = Task.await(task, :infinity)

    # Triage selected the Task agent for the ambient root message of that thread.
    {:ok, %{"agent_id" => task_agent_id}} = BridgeForTeams.TriageContext.task_agent(project)
    obligation_id = "triage-product-" <> String.duplicate("c", 64)
    request_id = "triage-delegation:#{obligation_id}:0"

    delegation = %{
      "task" => "Read the current source and decide whether to reply",
      "worker_ref" => "comma-agent://" <> task_agent_id,
      "source_refs" => ["slack://T_ONE/C_ONE/#{thread_ts}/#{thread_ts}"]
    }

    claim = %{
      namespace_key: String.duplicate("a", 64),
      obligation_id: obligation_id,
      payload: %{
        "product_identity" => %{
          "project_id" => project.id,
          "project_salix_group_id" => project.salix_group_id,
          "agent_id" => router.id,
          "salix_agent_id" => router_id
        },
        "target" => %{
          "connect_id" => connect_id,
          "connect_generation" => "generation-1",
          "workspace_id" => "T_ONE",
          "channel_id" => "C_ONE",
          "thread_ts" => thread_ts
        },
        "source_messages" => [
          %{"actor_kind" => "human", "message_ts" => thread_ts, "excerpt" => "a link"}
        ],
        "delegations" => [delegation]
      }
    }

    assert {:ok, prepared} =
             BridgeForTeams.TriageDelegation.prepare(claim, delegation, request_id)

    assert BridgeForTeams.TriageDelegation.commit(prepared) ==
             {:ok, %{"disposition" => "routed", "request_id" => request_id}}

    {_sock, signal} = accept_inbound_frame!(sock)

    brain = "cmft:router:" <> project.id
    assert mention["thread_key"] == brain
    assert signal["thread_key"] == brain
    assert signal["metadata"]["role"] == "router"
    assert signal["metadata"]["agent_id"] == router_id
    assert signal["metadata"]["source_message_id"] == request_id

    assert {:ok, %{"data" => [], "has_more" => false}} =
             SalixIM.Conversations.list_group_conversations(project.salix_group_id,
               kind: "agent_task",
               limit: 10
             )

    refute_received {:comma_station_channel_inbound, _, _, _}
    refute_received {:unexpected_cloud_llm_call, _, _}
  end

  test "a Worker delivery whose agent record cannot be read retries instead of running in the cloud",
       %{org: org, project: project} do
    {station, _sock} = setup_cmft_station!(project, "identity-down")
    worker_id = insert_worker!(org, project, "Worker")
    SystemsRuntime.put_env(:salix_agent, :llm, NoCloudLlm)
    SystemsRuntime.put_env(:comma_web, :cmft_agent_control, UnavailableAgentControl)
    session_id = "ses1_0000000000000073409"

    assert {:error, :cmft_identity_unavailable} =
             SessionDelivery.stage(
               worker_id,
               %{
                 source_message_id: "worker_src_down",
                 payload: %{session_id: session_id, kind: "user", text: "look into this"}
               },
               cmft_check: true,
               online_station_ids: [station.id]
             )

    refute_received {:comma_station_channel_inbound, _, _, _}
    refute_received {:unexpected_cloud_llm_call, _, _}

    assert {:ok, :new} =
             SalixAgent.AgentActor.SessionDelivery.session_birth_runtime(worker_id, session_id)
  end

  test "a target that never answers queues the frame durably; the retry moves it with affinity, and a refusal cancels it",
       %{project: project, router: router} do
    {station, sock} = setup_cmft_station!(project, "retry")
    router_id = router.salix_agent_id
    router_session = router_session!(router_id)

    # Nothing takes the frame off the station's socket: the send times out,
    # and the delivery is accepted with the frame queued, not dropped.
    assert {:ok, :committed, []} =
             SessionDelivery.stage(
               router_id,
               %{
                 source_message_id: "lost_src_1",
                 payload: %{session_id: router_session, kind: "user", text: "are you there"}
               },
               cmft_check: true,
               online_station_ids: [station.id],
               send_timeout_ms: 10,
               ack_timeout_ms: 10
             )

    assert_received {:comma_station_channel_inbound, _ref, _pid, %{"id" => lost_id}}

    assert [job] =
             Comma.Repo.all(from(j in Oban.Job, where: j.worker == "CommaWeb.CmftDispatchWorker"))

    assert job.args["thread_key"] == "cmft:router:" <> project.id
    refute Map.has_key?(job.args["frame"], "session_mcp")
    assert job.args["frame"]["text"] == "are you there"
    assert job.args["dedupe_id"] == lost_id

    retry =
      Task.async(fn ->
        CommaWeb.CmftDispatchWorker.perform(%Oban.Job{args: job.args, attempt: 2})
      end)

    {sock, frame} = accept_inbound_frame!(sock)
    assert :ok = Task.await(retry, :infinity)
    assert frame["id"] == job.args["dedupe_id"]
    assert frame["session_mcp"]["cft"]["auth"] == "station_ed25519"
    assert {:ok, station.id} == Cmft.thread_affinity("cmft:router:" <> project.id, project.id)
    assert CommaWeb.CmftDispatchWorker.backoff(%Oban.Job{attempt: 20}) == 300

    # A target that refuses the frame itself is not asked 40 more times.
    refused =
      Task.async(fn ->
        CommaWeb.CmftDispatchWorker.perform(%Oban.Job{args: job.args, attempt: 3})
      end)

    {ref, pid, frame} =
      SystemsRuntime.Proc.receive do
        {:comma_station_channel_inbound, r, p, f} -> {r, p, f}
      end

    {:push, {:text, _}, sock} =
      StationSocket.handle_info({:comma_station_channel_inbound, ref, pid, frame}, sock)

    {:ok, _sock} =
      StationSocket.handle_in(
        {Jason.encode!(%{
           "type" => "channel_inbound_ack",
           "id" => frame["id"],
           "ok" => false,
           "error" => "unsupported"
         }), opcode: :text},
        sock
      )

    assert {:cancel, "cmft_inbound_rejected:unsupported"} = Task.await(refused, :infinity)
  end

  test "a delegated Task opens a short-lived workspace session and follow-ups keep normal retention",
       %{org: org, project: project, router: router} do
    bind_retention_workspace!(project, "workers_only")
    SystemsClock.manual()
    on_exit(&SystemsClock.reset/0)
    group = project.salix_group_id
    router_id = router.salix_agent_id
    worker = insert_worker!(org, project, "Worker")

    assert {:ok, %{"conversation_id" => conversation}} =
             TaskSchedules.create_task_conversation(group, router_id, worker, %{
               "title" => "Summarize a fixture",
               "content" => "Summarize the example input.",
               "source_refs" => %{
                 "ifc_requester" => SalixAgent.Principal.encode!({:comma_user, "retention-owner"})
               }
             })

    params = retention_dispatch(conversation)
    metadata = params["metadata"]
    assert metadata["ephemeral"] == true
    refute Map.has_key?(metadata, "retention_days")
    origin = metadata["trusted_origin"]
    refute Map.has_key?(origin, "session_retention")
    "Bearer " <> token = params["session_mcp"]["cft"]["headers"]["Authorization"]
    assert {:ok, %{origin: ^origin, role: "worker"}} = CmftMcpToken.verify(token)

    assert {:ok, [opening]} = Conversations.list_group_conversation_messages(group, conversation)
    assert opening["seq"] == 1
    assert opening["actor_type"] == "agent"

    assert {:ok, _} =
             ConversationServer.append_group_conversation_agent_message(
               group,
               conversation,
               router_id,
               %{"content" => "Please check the conclusion.", "kind" => "message"}
             )

    follow_up = retention_dispatch(conversation)
    assert follow_up["thread_key"] == params["thread_key"]
    assert follow_up["metadata"]["ephemeral"] == false

    assert {:ok, _} =
             ConversationServer.redeliver_group_conversation_agent_message(group, conversation, %{
               "participant_id" => origin["participant_id"],
               "message_id" => opening["message_id"],
               "request_id" => "replay-opening"
             })

    replay = retention_dispatch(conversation)
    assert replay["id"] != params["id"]
    assert replay["metadata"]["ephemeral"] == false

    for kind <- ~w(schedule loop) do
      assert {:ok, :created} =
               SalixAgent.deliver(
                 worker,
                 %{session_id: metadata["cft_session_id"], kind: kind, content: "Run now."},
                 source_message_id: "fixture-" <> kind,
                 create: false
               )

      assert_received {:workspace_request, "run_retention", "cmft.dispatch",
                       %{"metadata" => %{"event_kind" => ^kind, "ephemeral" => false}}, _}
    end
  end

  test "task lifecycle exclusions and Router activations use normal workspace retention",
       %{org: org, project: project, router: router} do
    bind_retention_workspace!(project, "full")
    SystemsClock.manual()
    on_exit(&SystemsClock.reset/0)
    group = project.salix_group_id
    router_id = router.salix_agent_id
    worker = insert_worker!(org, project, "Worker")

    cases = [
      {"owner", %{"initial_author" => "owner", "owner_user_id" => "retention-owner"}},
      {"scheduled", %{"schedule" => %{"interval_minutes" => 5}}},
      {"loop", %{"loop" => %{"cadence" => %{"every_minutes" => 5}}}},
      {"multi", %{"sessions" => [%{"slot" => "lead", "primary" => true}, %{"slot" => "review"}]}},
      {"meeting preparation",
       %{
         "source_refs" => %{
           "meeting_plan_id" => "fixture-plan",
           "meeting_preparation" => %{
             "meeting_plan_id" => "fixture-plan",
             "source_policy" => "public_originals",
             "dispatch_revision" => 1
           }
         }
       }},
      {"cross-Swarm ask",
       %{"conversation_metadata" => %{"cross_swarm_ask" => %{"ask_id" => "fixture-ask"}}}},
      {"attachment",
       %{
         "initial_attachments" => [
           %{"type" => "file", "file_name" => "fixture.txt", "path" => "/inbox/fixture.txt"}
         ]
       }},
      {"collaboration",
       %{
         "initial_author" => "owner",
         "owner_user_id" => "retention-owner",
         "conversation_metadata" => %{"collaboration" => %{"mode" => "task"}}
       }}
    ]

    for {name, attrs} <- cases do
      attrs = Map.merge(attrs, %{"content" => "Process the #{name} fixture.", "title" => name})

      assert {:ok, %{"conversation_id" => conversation}} =
               TaskSchedules.create_task_conversation(group, router_id, worker, attrs)

      dispatch = retention_dispatch(conversation)
      assert dispatch["metadata"]["ephemeral"] == false, name
      refute Map.has_key?(dispatch["metadata"], "retention_days")

      if name == "scheduled" do
        assert {:ok, task} = Conversations.get_group_conversation_record(group, conversation)
        schedule_id = task["schedule"]["schedule_id"]
        assert {:ok, schedule} = SalixCluster.Schedules.get(schedule_id)
        due = SalixCluster.Schedules.next_fire_ms(schedule)

        assert {:ok, _} =
                 ConversationServer.notify_task_schedule(group, conversation, schedule_id, due,
                   now: due
                 )

        assert retention_dispatch(conversation)["metadata"]["ephemeral"] == false
      end
    end

    assert {:ok, %{"conversation_id" => dashboard_task}} =
             TaskPlacement.create_task_conversation(
               group,
               router_id,
               %{"content" => "Review the member's fixture.", "runs_on" => %{"kind" => "salix"}},
               %{requester_user_id: "retention-owner"}
             )

    assert {:ok, dashboard_record} =
             Conversations.get_group_conversation_record(group, dashboard_task)

    assert get_in(dashboard_record, ["source_refs", "requester_origin"]) == "member_ui"
    assert dashboard_record["runs_on"] == nil
    assert retention_dispatch(dashboard_task)["metadata"]["ephemeral"] == false

    assert {:ok, %{"conversation_id" => private_task}} =
             TaskSchedules.create_task_conversation(group, router_id, worker, %{
               "content" => "Private context.",
               "owner_user_id" => "retention-owner",
               "conversation_metadata" => %{"privacy_cft" => %{"mode" => "private"}}
             })

    assert {:ok, _} =
             ConversationServer.append_group_conversation_message(group, private_task, %{
               "actor_type" => "user",
               "user_id" => "retention-owner",
               "kind" => "message",
               "content" => "A private follow-up."
             })

    assert retention_dispatch(private_task)["metadata"]["ephemeral"] == false

    assert {:ok, :created} =
             SalixAgent.deliver(
               router_id,
               %{session_id: router_session!(router_id), content: "A Router input."},
               source_message_id: "router-without-retention"
             )

    assert_received {:workspace_request, "run_retention", "cmft.dispatch",
                     %{"metadata" => %{"role" => "router"} = metadata}, _}

    assert Map.take(metadata, ["ephemeral", "retention_days"]) == %{}
  end

  test "Oban keeps the workspace retention decision on retry",
       %{org: org, project: project, router: router} do
    bind_retention_workspace!(project, "workers_only")
    SystemsClock.manual()
    on_exit(&SystemsClock.reset/0)
    SystemsRuntime.put_env(:comma_web, :cmft_v2_workspace_answer, {:error, :disconnected})
    worker = insert_worker!(org, project, "Worker")

    assert {:ok, %{"conversation_id" => conversation}} =
             TaskSchedules.create_task_conversation(
               project.salix_group_id,
               router.salix_agent_id,
               worker,
               %{"content" => "Run an example command."}
             )

    initial = retention_dispatch(conversation)
    assert initial["metadata"]["ephemeral"] == true
    SystemsClock.settle()
    id = initial["id"]

    assert [job] =
             Comma.Repo.all(
               from(j in Oban.Job,
                 where:
                   j.worker == "CommaWeb.CmftDispatchWorker" and
                     fragment("?->>'dedupe_id'", j.args) == ^id
               )
             )

    assert job.args["frame"]["metadata"] == initial["metadata"]
    SystemsRuntime.delete_env(:comma_web, :cmft_v2_workspace_answer)

    assert :ok = CommaWeb.CmftDispatchWorker.perform(%{job | attempt: 2})
    retried = retention_dispatch(conversation)
    assert retried["id"] == id
    assert retried["metadata"] == initial["metadata"]
  end

  defp bind_retention_workspace!(project, mode) do
    device_id = "dvc_retention"

    SystemsRuntime.put_env(:comma_web, :cmft_v2_fake_devices, %{
      device_id => %{
        "status" => "connected",
        "connector_run_id" => "run_retention",
        "meta" => %{
          "device_kind" => "stillfail",
          "capabilities" => %{"cmft_v2" => 1, "session_scoped_mcp" => 1}
        }
      }
    })

    assert {:ok, _} = Cmft.bind_workspace(project.id, device_id, mode)
    assert {:ok, _} = Cmft.set_execution_mode(project.id, "cmft")
  end

  defp retention_dispatch(conversation) do
    settle_receive(
      {:workspace_request, "run_retention", "cmft.dispatch",
       %{"metadata" => %{"role" => "worker", "conversation_id" => ^conversation}} = params, _}
    )

    params
  end

  test "a bound Monoid workspace runs Workers only: the Router stays in the cloud everywhere, Workers dispatch over cmft.dispatch with a scoped bearer identity, and unbinding returns the Swarm to the cloud",
       %{org: org, project: project, router: router} do
    {:ok, status} = Cmft.get_project_status(project.id)
    refute status["ready_for_cmft"]

    # The Admin API mints the line a workspace connects with and lists the Group's workspaces.
    line_resp =
      admin_req(:post, "/v1/comma/admin/cmft/projects/#{project.id}/workspaces/connect_line", %{})

    assert line_resp.status == 201
    assert "comma " <> _ = Jason.decode!(line_resp.resp_body)["command"]

    list_resp = admin_req(:get, "/v1/comma/admin/cmft/projects/#{project.id}/workspaces")
    assert list_resp.status == 200

    assert [%{"id" => device_id, "bound" => false}] =
             Jason.decode!(list_resp.resp_body)["workspaces"]

    bad_bind =
      admin_req(:put, "/v1/comma/admin/cmft/projects/#{project.id}/workspace", %{
        "device_id" => "dev_not_in_group",
        "mode" => "workers_only"
      })

    assert bad_bind.status == 404

    bind =
      admin_req(:put, "/v1/comma/admin/cmft/projects/#{project.id}/workspace", %{
        "device_id" => device_id,
        "mode" => "workers_only"
      })

    assert bind.status == 200

    assert %{"device_id" => ^device_id, "mode" => "workers_only", "ready" => false} =
             Jason.decode!(bind.resp_body)["cmft_workspace"]

    connected = fn caps ->
      SystemsRuntime.put_env(:comma_web, :cmft_v2_fake_devices, %{
        device_id => %{
          "device_id" => device_id,
          "status" => "connected",
          "connector_run_id" => "run_ws_1",
          "meta" => %{"device_kind" => "stillfail", "capabilities" => caps}
        }
      })
    end

    # CMFT v2 without per-chat MCP is not enough.
    connected.(%{"cmft_v2" => 1})
    {:ok, status} = Cmft.get_project_status(project.id)
    refute status["ready_for_cmft"]

    # Ready without any managed station or Comma subscription pool.
    connected.(%{"cmft_v2" => 1, "session_scoped_mcp" => 1})
    {:ok, status} = Cmft.get_project_status(project.id)
    assert status["ready_for_cmft"]
    assert {:ok, _} = Cmft.set_execution_mode(project.id, "cmft")

    # Router: stays in the cloud.
    router_id = router.salix_agent_id
    router_session = router_session!(router_id)

    assert :passthrough =
             CommaWeb.ChannelBridge.maybe_dispatch_staged_delivery(
               router_id,
               %{
                 source_message_id: "r1",
                 payload: %{session_id: router_session, kind: "user", text: "hi"}
               },
               online_station_ids: []
             )

    # The group runs on CMFT, but its Router does not: a delivery to it
    # still builds its cloud round configuration ahead (`SalixAgent.deliver/3`),
    # decided from this node's cache alone.
    refute CommaWeb.ChannelBridge.runs_on_cmft?(router_id, router_session)
    queries = :counters.new(1, [])
    handler = {__MODULE__, :prewarm_queries}

    :telemetry.attach_many(
      handler,
      [[:salix_store, :repo, :query], [:bridge_for_teams, :repo, :query]],
      fn _event, _measurements, _metadata, counter -> :counters.add(counter, 1, 1) end,
      queries
    )

    refute CommaWeb.ChannelBridge.runs_on_cmft_cached?(project.salix_group_id, "router")
    assert CommaWeb.ChannelBridge.runs_on_cmft_cached?(project.salix_group_id, "worker")
    :telemetry.detach(handler)
    assert :counters.get(queries, 1) == 0

    # Worker: on the workspace.
    worker_id = insert_worker!(org, project, "Triage")
    worker_session = "ses1_0000000000000073101"
    assert CommaWeb.ChannelBridge.runs_on_cmft?(worker_id, worker_session)

    assert {:cmft_forward, forward} =
             CommaWeb.ChannelBridge.maybe_dispatch_staged_delivery(
               worker_id,
               %{
                 source_message_id: "w1",
                 payload: %{
                   session_id: worker_session,
                   kind: "task_request",
                   text: "triage",
                   pre_deliveries: [
                     %{"kind" => "source_context", "recipient_im_identity" => "U_BOT"}
                   ]
                 }
               },
               online_station_ids: []
             )

    reads = :counters.new(1, [])
    SystemsRuntime.put_env(:comma_web, :cmft_v2_device_reads, reads)
    assert {:ok, %{"ok" => true, "chat_key" => _}} = forward.()
    # Choosing the workspace and sending to it read its device once.
    assert :counters.get(reads, 1) == 1
    assert_received {:workspace_request, "run_ws_1", "cmft.dispatch", params, _opts}

    # A target built without its run still reaches the workspace's current run.
    :counters.put(reads, 1, 0)
    project_ctx = %{project_id: project.id, salix_group_id: project.salix_group_id}

    assert {:ok, %{"ok" => true}} =
             CommaWeb.CmftTransport.dispatch(
               %{kind: :workspace, id: device_id},
               %{"id" => "cft_bare_target", "type" => "channel_inbound"},
               project_ctx
             )

    assert :counters.get(reads, 1) == 1

    assert_received {:workspace_request, "run_ws_1", "cmft.dispatch",
                     %{"id" => "cft_bare_target"}, _}

    assert params["thread_key"] == "cmft:worker:#{project.id}:#{worker_id}:#{worker_session}"
    assert params["metadata"]["event_kind"] == "task_request"

    assert [%{"kind" => "source_context", "recipient_im_identity" => "U_BOT"}] =
             params["metadata"]["pre_deliveries"]

    assert params["system_instructions"] =~ "Monoid workspace"
    # The workspace keeps its own default runtime and model.
    assert params["runtime"] == nil

    assert %{"auth" => "bearer", "headers" => %{"Authorization" => "Bearer " <> token}} =
             params["session_mcp"]["cft"]

    # The token is the Worker's identity on the MCP endpoint, whatever the call names.
    test_pid = self()

    SystemsRuntime.put_env(:comma_web, :station_mcp_tools_fn, fn _ctx ->
      [%{"name" => "im_api.internal.triage.complete", "description" => "finish triage"}]
    end)

    SystemsRuntime.put_env(:comma_web, :station_mcp_executor, fn agent_id,
                                                                 sid,
                                                                 tool,
                                                                 args,
                                                                 opts ->
      send(test_pid, {:mcp_exec, agent_id, sid, tool, args, opts})
      {:ok, %{"status" => "ok"}}
    end)

    call =
      bearer_mcp(token, %{
        "jsonrpc" => "2.0",
        "id" => 1,
        "method" => "tools/call",
        "params" => %{
          "name" => "im_api__internal__triage__complete",
          "arguments" => %{"verdict" => "done"},
          "_meta" => %{
            "source_message_ids" => ["w1", "w0"],
            "metadata" => %{"agent_id" => router_id}
          }
        }
      })

    assert call.status == 200

    assert_received {:mcp_exec, ^worker_id, ^worker_session, "im_api.internal.triage.complete",
                     %{"verdict" => "done"},
                     [source_message_ids: ["w1", "w0"], requester_source_message_ids: ["w1"]]}

    list = fn token ->
      bearer_mcp(token, %{"jsonrpc" => "2.0", "id" => 2, "method" => "tools/list"}).status
    end

    sign = fn claims ->
      {:ok, signed, _} =
        CmftMcpToken.sign(
          Map.merge(
            %{
              tenant_id: org.salix_tenant_id,
              group_id: project.salix_group_id,
              project_id: project.id,
              agent_id: worker_id,
              cft_session_id: worker_session,
              role: "worker",
              device_id: device_id
            },
            claims
          )
        )

      signed
    end

    # A forged token, a foreign device, and the Router on a workers_only workspace get nothing.
    assert list.(token <> "x") == 401
    assert list.(sign.(%{device_id: "dev_other"})) == 403

    assert list.(sign.(%{agent_id: router_id, cft_session_id: router_session, role: "router"})) ==
             403

    # Task requests act for the sender of the input this dispatch carried: the
    # token signs `w1`, and `_meta` can only narrow that, never name another.
    assert {:ok, %{device_id: ^device_id, source_message_ids: ["w1"]}} =
             CmftMcpToken.verify(token)

    SystemsRuntime.put_env(:comma_web, :station_mcp_tools_fn, fn _ctx ->
      [%{"name" => "task_request.send", "description" => "send"}]
    end)

    send_request = fn token, meta ->
      bearer_mcp(token, %{
        "jsonrpc" => "2.0",
        "id" => 3,
        "method" => "tools/call",
        "params" => %{
          "name" => "task_request__send",
          "arguments" => %{"content" => "ship it", "source_message_id" => "w0"},
          "_meta" => meta
        }
      })
    end

    sent = send_request.(token, %{"source_message_ids" => ["w0", "w1"]})
    assert sent.status == 200
    refute Jason.decode!(sent.resp_body)["result"]["isError"]

    assert_received {:mcp_exec, ^worker_id, ^worker_session, "task_request.send", _args,
                     [source_message_ids: ["w1"], requester_source_message_ids: ["w1"]]}

    # A forged `_meta` id, a token without signed ids (signed before the claim
    # existed, or for an input without a source) or a token of no input: refused.
    for {bad_token, meta} <- [
          {token, %{"source_message_ids" => ["w0"]}},
          {token, %{"metadata" => %{"source_message_id" => "w0"}}},
          {legacy_token(%{
             tenant_id: org.salix_tenant_id,
             group_id: project.salix_group_id,
             project_id: project.id,
             agent_id: worker_id,
             cft_session_id: worker_session,
             role: "worker",
             device_id: device_id
           }), %{"source_message_ids" => ["w1"]}},
          {sign.(%{}), %{"source_message_ids" => ["w1"]}}
        ] do
      assert source_binding_refused?(send_request.(bad_token, meta))
    end

    # The signed source binds only its own Project and machine: replayed on
    # another Project, as a station's token, tampered or expired, it is refused.
    other_project = insert_project!(org, "swarm-v2-replay")

    assert send_request.(
             sign.(%{project_id: other_project.id, source_message_ids: ["w1"]}),
             %{}
           ).status == 403

    assert send_request.(
             sign.(%{device_id: nil, station_id: gen_station().id, source_message_ids: ["w1"]}),
             %{}
           ).status == 401

    assert send_request.(swap_payload(token, sign.(%{source_message_ids: ["w0"]})), %{}).status ==
             401

    {:ok, expired, _} =
      CmftMcpToken.sign(
        %{
          tenant_id: org.salix_tenant_id,
          group_id: project.salix_group_id,
          project_id: project.id,
          agent_id: worker_id,
          cft_session_id: worker_session,
          role: "worker",
          device_id: device_id,
          source_message_ids: ["w1"]
        },
        ttl_seconds: 0
      )

    assert send_request.(expired, %{}).status == 401
    refute_received {:mcp_exec, _, _, "task_request." <> _, _, _}

    # A queued Router frame is cancelled, not retried, while the Router stays in the cloud.
    assert {:cancel, :agent_not_on_cmft} =
             CommaWeb.CmftDispatchWorker.perform(%Oban.Job{
               attempt: 1,
               args: %{
                 "group_id" => project.salix_group_id,
                 "project_id" => project.id,
                 "agent_id" => router_id,
                 "role" => "router",
                 "cft_session_id" => router_session,
                 "thread_key" => "cmft:router:" <> project.id,
                 "frame" => %{"id" => "cft_x", "thread_key" => "cmft:router:" <> project.id}
               }
             })

    # The workspace refuses a frame: the delivery fails, the caller retries.
    SystemsRuntime.put_env(
      :comma_web,
      :cmft_v2_workspace_answer,
      {:ok, %{"ok" => false, "error" => "busy"}}
    )

    assert {:cmft_forward, refused} =
             CommaWeb.ChannelBridge.maybe_dispatch_staged_delivery(
               worker_id,
               %{
                 source_message_id: "w2",
                 payload: %{session_id: worker_session, kind: "user", text: "more"}
               },
               online_station_ids: []
             )

    assert {:error, {:cmft_inbound_rejected, "busy"}} = refused.()

    # Unbinding revokes the workspace's tokens at once; with no managed station
    # left the Swarm returns to the cloud.
    unbind = admin_req(:delete, "/v1/comma/admin/cmft/projects/#{project.id}/workspace")
    assert unbind.status == 200
    assert Jason.decode!(unbind.resp_body)["execution_mode"] == "cloud"
    assert list.(token) == 403
  end

  test "CFT MCP: a station's Worker chat is bound to its Worker by the session token; compact core, lossless search/help/call and real binary files",
       %{org: org, project: project, router: router} do
    {station, _sock} = setup_cmft_station!(project, "mcp")
    test_pid = self()

    many =
      for i <- 1..80,
          do: %{
            "name" => "calendar.op_#{i}",
            "summary" => "calendar operation #{i}",
            "input_schema" => %{
              "type" => "object",
              "properties" => %{"n#{i}" => %{"type" => "string"}}
            }
          }

    core = [
      %{"name" => "im_api.slack.reply_message", "description" => "reply in a Slack thread"},
      %{"name" => "im_api.feishu.reply_text", "description" => "reply in Feishu"},
      %{"name" => "im_api.internal.send_message", "description" => "send to a Comma chat"},
      %{"name" => "ui.create", "description" => "interactive card"},
      %{"name" => "oauth.request_authorization", "description" => "ask to sign in"},
      %{"name" => "fs.read_file", "description" => "read"},
      %{"name" => "fs.write_file", "description" => "write"},
      %{"name" => "agent.create_worker", "description" => "router may not"},
      %{"name" => "web.search", "description" => "search the web"}
    ]

    SystemsRuntime.put_env(:comma_web, :station_mcp_tools_fn, fn _ctx -> core ++ many end)

    SystemsRuntime.put_env(:comma_web, :station_mcp_executor, fn agent_id,
                                                                 sid,
                                                                 tool,
                                                                 args,
                                                                 opts ->
      send(test_pid, {:mcp_exec, agent_id, sid, tool, args, opts})
      {:ok, %{"status" => "ok"}}
    end)

    list = mcp_result!(station, "tools/list", %{})
    names = Enum.map(list["tools"], & &1["name"])
    assert length(names) <= 50
    assert "im_api__slack__reply_message" in names
    assert "im_api__feishu__reply_text" in names
    assert "ui__create" in names
    assert "oauth__request_authorization" in names
    assert "web__search" in names
    refute "agent__create_worker" in names

    assert Enum.all?(
             ~w(cft_tool_search cft_tool_help cft_tool_call cft_vfs_read cft_vfs_write),
             &(&1 in names)
           )

    refute "calendar__op_77" in names

    search = call!(station, "cft_tool_search", %{"query" => "operation 77"})
    assert %{"total" => 1, "tools" => [%{"name" => "calendar.op_77"}]} = search

    help =
      call!(station, "cft_tool_help", %{"names" => ["calendar.op_77", "agent.create_worker"]})

    assert [%{"inputSchema" => %{"properties" => %{"n77" => _}}}] = help["tools"]
    assert help["unavailable"] == ["agent.create_worker"]

    router_id = router.salix_agent_id
    router_session = router_session!(router_id)

    _ =
      mcp_result!(station, "tools/call", %{
        "name" => "cft_tool_call",
        "arguments" => %{
          "name" => "calendar.op_77",
          "arguments" => %{"n77" => "x"},
          "source_message_ids" => ["spoofed_model_id"]
        },
        "_meta" => %{"source_message_ids" => ["s1", "s2"]}
      })

    assert_received {:mcp_exec, ^router_id, ^router_session, "calendar.op_77", %{"n77" => "x"},
                     [source_message_ids: ["s1", "s2"], requester_source_message_ids: []]}

    denied =
      mcp_req(station, %{
        "jsonrpc" => "2.0",
        "id" => 9,
        "method" => "tools/call",
        "params" => %{"name" => "agent__create_worker", "arguments" => %{}}
      })

    assert Jason.decode!(denied.resp_body)["error"]["code"] == -32_602
    refute_received {:mcp_exec, _, _, "agent.create_worker", _, _}
    assert call(station, "cft_tool_call", %{"name" => "agent.create_worker"})["isError"]

    # Real binary files through the agent's workspace: a non-UTF-8 PNG, and a
    # 6 MiB file whose base64 body is larger than the JSON parser's default.
    png = <<137, 80, 78, 71, 13, 10, 26, 10, 0, 255, 254, 1>>

    assert %{"file_ref" => %{"path" => "/out/chart.png"}, "size" => 12} =
             call!(station, "cft_vfs_write", %{
               "path" => "/out/chart.png",
               "content" => Base.encode64(png),
               "encoding" => "base64"
             })

    image = call!(station, "cft_vfs_read", %{"path" => "/out/chart.png"})
    assert %{"encoding" => "base64", "mime" => "image/png", "size" => 12} = image
    assert Base.decode64!(image["content"]) == png

    big = SystemsRuntime.Proc.random_bytes(6 * 1024 * 1024)

    assert %{"size" => 6_291_456} =
             call!(station, "cft_vfs_write", %{
               "path" => "/out/big.bin",
               "content" => Base.encode64(big),
               "encoding" => "base64"
             })

    assert {:ok, ^big} = SalixAgent.AgentWorkspace.read(router_id, "/out/big.bin")
    assert call(station, "cft_vfs_read", %{"path" => "/../etc"})["isError"]

    # The Worker's chat on this station: every request carries its session
    # token, so even `tools/list` lists the Worker's catalog, not the Router's.
    worker_id = insert_worker!(org, project, "Daily Brief", ["web.search"])
    worker_session = "ses1_0000000000000073201"

    {:ok, worker_token, _} =
      CmftMcpToken.sign(%{
        tenant_id: org.salix_tenant_id,
        group_id: project.salix_group_id,
        project_id: project.id,
        agent_id: worker_id,
        cft_session_id: worker_session,
        role: "worker",
        station_id: station.id
      })

    worker_list =
      mcp_req(station, %{"jsonrpc" => "2.0", "id" => 11, "method" => "tools/list"},
        token: worker_token
      )

    worker_names =
      Enum.map(Jason.decode!(worker_list.resp_body)["result"]["tools"], & &1["name"])

    # A Worker may use tools only a Router may not; its own disabled tool is gone.
    assert "agent__create_worker" in worker_names
    refute "web__search" in worker_names

    _ =
      mcp_req(
        station,
        %{
          "jsonrpc" => "2.0",
          "id" => 12,
          "method" => "tools/call",
          "params" => %{
            "name" => "calendar__op_1",
            "arguments" => %{},
            "_meta" => %{"metadata" => %{"agent_id" => router_id}}
          }
        },
        token: worker_token
      )

    assert_received {:mcp_exec, ^worker_id, ^worker_session, "calendar.op_1", _, _}

    # Another station's token, or a token of another Swarm's agent, is refused.
    other_station = gen_station()

    {:ok, foreign_station_token, _} =
      CmftMcpToken.sign(%{
        tenant_id: org.salix_tenant_id,
        group_id: project.salix_group_id,
        project_id: project.id,
        agent_id: worker_id,
        cft_session_id: worker_session,
        role: "worker",
        station_id: other_station.id
      })

    assert mcp_req(station, %{"jsonrpc" => "2.0", "id" => 13, "method" => "tools/list"},
             token: foreign_station_token
           ).status == 401

    other_project = insert_project!(org, "swarm-v2-other")
    foreign_worker = insert_worker!(org, other_project, "Foreign")

    foreign =
      mcp_req(station, %{
        "jsonrpc" => "2.0",
        "id" => 14,
        "method" => "tools/list",
        "params" => %{
          "_meta" => %{
            "metadata" => %{"agent_id" => foreign_worker, "cft_session_id" => worker_session}
          }
        }
      })

    assert foreign.status == 403
    assert Jason.decode!(foreign.resp_body)["error"] == "agent_scope_forbidden"
  end

  test "an L4ES station runs task requests only for the source its dispatch token signs; unbound, tampered, expired and replayed calls fail closed",
       %{org: org, project: project, router: router} do
    {station, sock} = setup_cmft_station!(project, "bind")
    router_id = router.salix_agent_id
    router_session = router_session!(router_id)
    test_pid = self()

    SystemsRuntime.put_env(:comma_web, :station_mcp_tools_fn, fn _ctx ->
      [
        %{"name" => "task_request.targets", "description" => "targets"},
        %{"name" => "task_request.send", "description" => "send"},
        %{"name" => "web.search", "description" => "search"}
      ]
    end)

    SystemsRuntime.put_env(:comma_web, :station_mcp_executor, fn agent_id,
                                                                 sid,
                                                                 tool,
                                                                 args,
                                                                 opts ->
      send(test_pid, {:mcp_exec, agent_id, sid, tool, args, opts})
      {:ok, %{"status" => "ok"}}
    end)

    task =
      Task.async(fn ->
        SessionDelivery.stage(
          router_id,
          %{
            source_message_id: "src_a",
            payload: %{
              session_id: router_session,
              kind: "user",
              text: "ask the team",
              trusted_origin: %{"conversation_id" => "cnv_a"}
            }
          },
          cmft_check: true,
          online_station_ids: [station.id]
        )
      end)

    {_sock, frame} = accept_inbound_frame!(sock)
    assert {:ok, :committed, []} = Task.await(task, :infinity)
    token = frame["session_mcp"]["cft"]["headers"]["x-cmft-session-token"]
    station_id = station.id

    assert {:ok, %{station_id: ^station_id, source_message_ids: ["src_a"]}} =
             CmftMcpToken.verify(token)

    tool_call = fn name, arguments, meta, opts ->
      mcp_req(
        station,
        %{
          "jsonrpc" => "2.0",
          "id" => 1,
          "method" => "tools/call",
          "params" => %{"name" => name, "arguments" => arguments, "_meta" => meta}
        },
        opts
      )
    end

    listed = fn opts ->
      resp = mcp_req(station, %{"jsonrpc" => "2.0", "id" => 2, "method" => "tools/list"}, opts)
      Enum.map(Jason.decode!(resp.resp_body)["result"]["tools"], & &1["name"])
    end

    assert "task_request__send" in listed.(token: token)
    refute "task_request__send" in listed.([])

    # Search and help disclose task requests only for a bound call too: the
    # token signs `src_a`, so naming only `src_b` discloses none.
    discovered = fn meta ->
      text = fn resp ->
        [%{"text" => text}] = Jason.decode!(resp.resp_body)["result"]["content"]
        Jason.decode!(text)
      end

      search =
        text.(tool_call.("cft_tool_search", %{"query" => "task_request"}, meta, token: token))

      help =
        text.(tool_call.("cft_tool_help", %{"name" => "task_request.send"}, meta, token: token))

      Enum.map(search["tools"] ++ help["tools"], & &1["name"])
    end

    assert discovered.(%{}) == ["task_request.targets", "task_request.send", "task_request.send"]
    assert discovered.(%{"source_message_ids" => ["src_b"]}) == []

    # Bound: the requester is the signed input, whatever else `_meta` or the
    # model's arguments name; with no `_meta` it is the signed input itself.
    sent =
      tool_call.(
        "task_request__send",
        %{"content" => "ship it", "source_message_id" => "src_forged"},
        %{"source_message_ids" => ["src_forged", "src_a"]},
        token: token
      )

    refute Jason.decode!(sent.resp_body)["result"]["isError"]

    assert_received {:mcp_exec, ^router_id, ^router_session, "task_request.send", _,
                     [source_message_ids: ["src_a"], requester_source_message_ids: ["src_a"]]}

    _ = tool_call.("task_request.targets", %{}, %{}, token: token)

    assert_received {:mcp_exec, ^router_id, ^router_session, "task_request.targets", _,
                     [source_message_ids: ["src_a"], requester_source_message_ids: ["src_a"]]}

    _ =
      tool_call.(
        "cft_tool_call",
        %{"name" => "task_request.send", "arguments" => %{"content" => "ship"}},
        %{"metadata" => %{"source_message_id" => "src_a"}},
        token: token
      )

    assert_received {:mcp_exec, ^router_id, ^router_session, "task_request.send", _,
                     [source_message_ids: ["src_a"], requester_source_message_ids: ["src_a"]]}

    # Other tools keep the call's `_meta` ids to place replies; the person they
    # act for is the bound input only.
    _ = tool_call.("web.search", %{}, %{"source_message_ids" => ["src_b", "src_a"]}, token: token)

    assert_received {:mcp_exec, ^router_id, ^router_session, "web.search", _,
                     [
                       source_message_ids: ["src_b", "src_a"],
                       requester_source_message_ids: ["src_a"]
                     ]}

    claims = %{
      tenant_id: org.salix_tenant_id,
      group_id: project.salix_group_id,
      project_id: project.id,
      agent_id: router_id,
      cft_session_id: router_session,
      role: "router",
      station_id: station.id
    }

    sign = fn extra ->
      {:ok, signed, _} = CmftMcpToken.sign(Map.merge(claims, extra))
      signed
    end

    # Unbound: a forged `_meta` id, no token, a token signed before the claim
    # existed, or one whose input had no source.
    for {meta, opts} <- [
          {%{"source_message_ids" => ["src_b"]}, [token: token]},
          {%{"source_message_ids" => ["src_a"]}, []},
          {%{"metadata" => %{"source_message_id" => "src_a"}}, []},
          {%{"source_message_ids" => ["src_a"]}, [token: legacy_token(claims)]},
          {%{"source_message_ids" => ["src_a"]}, [token: sign.(%{})]}
        ] do
      assert source_binding_refused?(
               tool_call.("task_request__send", %{"content" => "ship"}, meta, opts)
             )
    end

    # Replayed or altered: a tampered claim, an expired token, another
    # station's token, a workspace device's token, or another Project's.
    other_project = insert_project!(org, "swarm-v2-bind-other")

    {:ok, expired, _} =
      CmftMcpToken.sign(Map.put(claims, :source_message_ids, ["src_a"]), ttl_seconds: 0)

    for {bad, status} <- [
          {swap_payload(token, sign.(%{source_message_ids: ["src_b"]})), 401},
          {expired, 401},
          {sign.(%{station_id: gen_station().id, source_message_ids: ["src_a"]}), 401},
          {sign.(%{station_id: nil, device_id: "dev_x", source_message_ids: ["src_a"]}), 401},
          {sign.(%{project_id: other_project.id, source_message_ids: ["src_a"]}), 403}
        ] do
      assert tool_call.("task_request__send", %{}, %{}, token: bad).status == status
    end

    refute_received {:mcp_exec, _, _, "task_request." <> _, _, _}

    # Over-cap `_meta.source_message_ids` (> 50 distinct ids) is truncated and
    # flagged so mixed-turn own_work fails closed.
    many_ids = ["src_a" | Enum.map(1..55, &"extra_src_#{&1}")]

    assert tool_call.("web__search", %{"query" => "ok"}, %{"source_message_ids" => many_ids},
             token: token
           ).status == 200

    assert_received {:mcp_exec, ^router_id, ^router_session, "web.search", %{"query" => "ok"},
                     truncated_opts}

    assert length(Keyword.fetch!(truncated_opts, :source_message_ids)) == 50
    assert Keyword.get(truncated_opts, :source_message_ids_truncated) == true
  end

  test "turn usage is stored and archived once per Project turn, and drafts drive the Session activity",
       %{org: org, project: project, router: router} do
    {station, sock} = setup_cmft_station!(project, "usage")
    SystemsRuntime.put_env(:salix_agent, :event_archive_mod, Recorder)
    router_id = router.salix_agent_id
    router_session = router_session!(router_id)

    usage =
      Jason.encode!(%{
        "type" => "cmft_turn_usage",
        "id" => "turn_1",
        "thread_key" => "cmft:router:" <> project.id,
        "project_id" => project.id,
        "agent_id" => router_id,
        "role" => "router",
        "runtime" => "claude",
        "model" => "claude-sonnet-4-5",
        "input_tokens" => 1200,
        "output_tokens" => 300,
        "cache_read_tokens" => 900,
        "cache_write_tokens" => 10,
        "duration_ms" => 4200,
        "tool_calls" => 3,
        "at_ms" => 1_796_180_000_000
      })

    assert {:ok, sock} = StationSocket.handle_in({usage, opcode: :text}, sock)
    assert {:ok, sock} = StationSocket.handle_in({usage, opcode: :text}, sock)

    {:ok, [row]} = Cmft.usage_summary(project.id, ~U[2026-01-01 00:00:00Z])

    assert %{
             "agent_id" => ^router_id,
             "role" => "router",
             "turns" => 1,
             "input_tokens" => 1200,
             "output_tokens" => 300,
             "cache_read_tokens" => 900,
             "tool_calls" => 3
           } = row

    assert %{input: 1200, output: 300, cache_read: 900, cache_write: 10, total: 2410} =
             Cmft.usage_totals(project.id)

    # The re-sent report is archived once, as the Router's own turn.
    assert_received {:archived,
                     %{
                       boundary: :llm_response,
                       agent_id: ^router_id,
                       session_id: ^router_session,
                       payload: %{"kind" => "external_usage", "usage" => %{"id" => "turn_1"}}
                     }}

    refute_received {:archived, %{boundary: :llm_response}}

    # Another Swarm's turn with the same id is its own row.
    other_project = insert_project!(org, "swarm-v2-usage-other")
    other_router = insert_router_agent!(org, other_project)

    assert {:ok, :inserted} =
             Comma.Ports.CmftControl.record_turn_usage(other_project.id, "station:other", %{
               "id" => "turn_1",
               "agent_id" => other_router.salix_agent_id,
               "role" => "router",
               "input_tokens" => 7
             })

    assert %{input: 1200} = Cmft.usage_totals(project.id)
    assert %{input: 7} = Cmft.usage_totals(other_project.id)

    # Another Swarm's Worker is not this station's to report.
    foreign = insert_worker!(org, other_project, "Foreign")

    st_row_x = SalixStore.Repo.get!(SalixStore.Stations.Station, station.id)
    st_us_x = DateTime.to_unix(st_row_x.enrolled_at, :microsecond)

    assert {:error, :cross_project_report} =
             CmftRuntimeEvents.usage({:station, station.id, st_us_x}, %{
               "id" => "turn_x",
               "agent_id" => foreign,
               "role" => "worker"
             })

    draft = fn status ->
      Jason.encode!(%{
        "type" => "cmft_draft",
        "thread_key" => "cmft:router:" <> project.id,
        "project_id" => project.id,
        "agent_id" => router_id,
        "status" => status,
        "preview" => "drafting an answer"
      })
    end

    assert {:ok, sock} = StationSocket.handle_in({draft.("working"), opcode: :text}, sock)

    assert %{"status" => "running"} =
             SalixAgent.ActivitySurface.get_session(router_id, router_session)

    assert {:ok, _sock} = StationSocket.handle_in({draft.("idle"), opcode: :text}, sock)
    assert SalixAgent.ActivitySurface.get_session(router_id, router_session) == nil
    assert SalixAgent.DraftSurface.get(router_id, router_session) == nil
  end

  test "a CMFT input's trusted origin reaches the real tool path from its dedupe row, and its Session keeps no state",
       %{org: org, project: project} do
    {station, sock} = setup_cmft_station!(project, "turn")
    worker_id = insert_worker!(org, project, "MeetingPrep")
    session_id = "ses1_0000000000000073501"

    origin = %{
      "provider" => "internal",
      "source_message_id" => "meet_src_9",
      "meeting_preparation" => %{"meeting_plan_id" => "mp_9"}
    }

    task =
      Task.async(fn ->
        SessionDelivery.stage(
          worker_id,
          %{
            source_message_id: "meet_src_9",
            payload: %{
              session_id: session_id,
              kind: "user",
              text: "look into this",
              trusted_origin: origin
            }
          },
          cmft_check: true,
          online_station_ids: [station.id]
        )
      end)

    {_sock, frame} = accept_inbound_frame!(sock)
    assert {:ok, :committed, []} = Task.await(task, :infinity)

    assert_no_session_state!(worker_id, session_id)

    assert {:ok, %{trusted_origins: [%{"meeting_preparation" => %{}}]}} =
             CommaWeb.StationMcp.session_context(
               %{agent_id: worker_id, session_id: session_id},
               ["meet_src_9"]
             )

    # The Worker's chat, with its session token, lists and calls through the
    # real catalog and executor.
    token = frame["session_mcp"]["cft"]["headers"]["x-cmft-session-token"]

    listed =
      mcp_req(station, %{"jsonrpc" => "2.0", "id" => 1, "method" => "tools/list"}, token: token)

    names = Enum.map(Jason.decode!(listed.resp_body)["result"]["tools"], & &1["name"])
    assert "fs__list_files" in names or "cft_tool_call" in names

    called =
      mcp_req(
        station,
        %{
          "jsonrpc" => "2.0",
          "id" => 2,
          "method" => "tools/call",
          "params" => %{
            "name" => "cft_tool_call",
            "arguments" => %{"name" => "fs.list_files", "arguments" => %{"prefix" => "/"}},
            "_meta" => %{"source_message_ids" => ["meet_src_9"]}
          }
        },
        token: token
      )

    assert %{
             "result" => %{
               "isError" => true,
               "content" => [%{"text" => meeting_refusal}]
             }
           } = Jason.decode!(called.resp_body)

    assert meeting_refusal =~ "meeting authorization"

    # A second, plain input in the same turn. Its dispatch token binds only it:
    # naming the scoped input in `_meta` binds nothing, so plain tool calls
    # remain unaffected by the earlier meeting_preparation origin.
    plain_task =
      Task.async(fn ->
        SessionDelivery.stage(
          worker_id,
          %{
            source_message_id: "plain_src_9",
            payload: %{
              session_id: session_id,
              kind: "user",
              text: "and this",
              trusted_origin: %{"provider" => "internal", "source_message_id" => "plain_src_9"}
            }
          },
          cmft_check: true,
          online_station_ids: [station.id]
        )
      end)

    {_sock, plain_frame} = accept_inbound_frame!(sock)
    assert {:ok, :committed, []} = Task.await(plain_task, :infinity)
    plain_token = plain_frame["session_mcp"]["cft"]["headers"]["x-cmft-session-token"]

    plain_called =
      mcp_req(
        station,
        %{
          "jsonrpc" => "2.0",
          "id" => 4,
          "method" => "tools/call",
          "params" => %{
            "name" => "cft_tool_call",
            "arguments" => %{"name" => "fs.list_files", "arguments" => %{"prefix" => "/"}},
            "_meta" => %{"source_message_ids" => ["meet_src_9"]}
          }
        },
        token: plain_token
      )

    assert %{"result" => %{"isError" => false, "content" => [%{"text" => plain_text}]}} =
             Jason.decode!(plain_called.resp_body)

    refute plain_text =~ "meeting authorization"
    refute plain_text =~ "async_running"
  end

  test "a CMFT tool acts for the person whose input its dispatch token signs: their credentials only, and nobody's for an unbound call",
       %{org: org, project: project, router: router} do
    {station, sock} = setup_cmft_station!(project, "person")
    router_id = router.salix_agent_id
    router_session = router_session!(router_id)

    person = fn subject, source ->
      %{
        "provider" => "slack",
        "source_message_id" => source,
        "source_actor_type" => "provider_user",
        "principal_ref" => %{"connect_id" => "c_person", "subject_id" => subject}
      }
    end

    # Two members' messages wait in the Router's one continuous turn.
    [ann_token, bob_token] =
      for {subject, source} <- [{"ann", "src_ann"}, {"bob", "src_bob"}] do
        task =
          Task.async(fn ->
            SessionDelivery.stage(
              router_id,
              %{
                source_message_id: source,
                payload: %{
                  session_id: router_session,
                  kind: "user",
                  text: "use my GitHub",
                  trusted_origin: person.(subject, source)
                }
              },
              cmft_check: true,
              online_station_ids: [station.id]
            )
          end)

        {_sock, frame} = accept_inbound_frame!(sock)
        assert {:ok, :committed, []} = Task.await(task, :infinity)
        frame["session_mcp"]["cft"]["headers"]["x-cmft-session-token"]
      end

    owner = fn subject ->
      SalixAgent.OAuthCredentials.origin_person(person.(subject, "x"))
    end

    binding = fn subject ->
      %{
        "binding_id" => "b_" <> subject,
        "provider" => "github",
        "alias" => subject,
        "connection_id" => "conn_" <> subject,
        "status" => "active",
        "owner" => owner.(subject)
      }
    end

    SystemsRuntime.put_env(:salix_agent, :oauth_store_mod, OAuthStub)

    SystemsRuntime.put_env(:comma_web, :cmft_v2_oauth, %{
      context: %{tenant: org.salix_tenant_id, group_id: project.salix_group_id},
      bindings: [binding.("ann"), binding.("bob")]
    })

    SystemsRuntime.put_env(:comma_web, :station_mcp_tools_fn, fn _ctx ->
      [
        %{"name" => "oauth.list_credentials", "description" => "list"},
        %{"name" => "oauth.delete_credential", "description" => "delete"}
      ]
    end)

    SystemsRuntime.delete_env(:comma_web, :station_mcp_executor)
    both = %{"source_message_ids" => ["src_ann", "src_bob"]}

    call = fn token, name, args, meta ->
      resp =
        mcp_req(
          station,
          %{
            "jsonrpc" => "2.0",
            "id" => 1,
            "method" => "tools/call",
            "params" => %{"name" => name, "arguments" => args, "_meta" => meta}
          },
          token: token
        )

      Jason.decode!(resp.resp_body)["result"]
    end

    # The person a call acts for, verified end-to-end from the settled tool result.
    usable_aliases = fn token, meta ->
      result = call.(token, "oauth__list_credentials", %{}, meta)
      refute result["isError"], inspect(result)
      [%{"text" => text}] = result["content"]

      text
      |> Jason.decode!()
      |> Map.fetch!("credentials")
      |> Enum.filter(& &1["usable"])
      |> Enum.map(& &1["alias"])
    end

    delete_ann_allowed? = fn token, meta ->
      result =
        call.(
          token,
          "oauth__delete_credential",
          %{"provider" => "github", "alias" => "ann"},
          meta
        )

      not result["isError"]
    end

    # The same `_meta` names both inputs; the token decides whose credentials.
    assert usable_aliases.(ann_token, both) == ["ann"]
    assert usable_aliases.(bob_token, both) == ["bob"]
    assert usable_aliases.(bob_token, %{}) == ["bob"]
    assert delete_ann_allowed?.(ann_token, both)
    refute delete_ann_allowed?.(bob_token, both)

    # Bound to no input (the token signs Bob's and `_meta` names Ann's, or a
    # token signed before the claim existed): nobody, so no personal
    # credential is usable or deletable.
    legacy =
      legacy_token(%{
        tenant_id: org.salix_tenant_id,
        group_id: project.salix_group_id,
        project_id: project.id,
        agent_id: router_id,
        cft_session_id: router_session,
        role: "router",
        station_id: station.id
      })

    for token <- [legacy, bob_token],
        meta <- [both, %{"source_message_ids" => ["src_ann"]}],
        token == legacy or meta != both do
      assert usable_aliases.(token, meta) == []
      refute delete_ann_allowed?.(token, meta)
    end

    no_token =
      mcp_req(station, %{
        "jsonrpc" => "2.0",
        "id" => 2,
        "method" => "tools/call",
        "params" => %{"name" => "oauth__list_credentials", "arguments" => %{}, "_meta" => both}
      })

    no_token_result = Jason.decode!(no_token.resp_body)["result"]
    refute no_token_result["isError"], inspect(no_token_result)
    [%{"text" => text}] = no_token_result["content"]

    assert text
           |> Jason.decode!()
           |> Map.fetch!("credentials")
           |> Enum.filter(& &1["usable"]) == []
  end

  test "model-supplied source_message_id arguments cannot spoof disclosure or execution provenance while transport _meta stays valid",
       %{project: project, router: router} do
    {station, sock} = setup_cmft_station!(project, "src-spoof")
    parent = self()
    router_id = router.salix_agent_id
    router_session = router_session!(router_id)

    sealed_origin = %{
      "provider" => "slack",
      "source_message_id" => "sealed_router_src_1",
      "channel_id" => "C1"
    }

    task =
      Task.async(fn ->
        SessionDelivery.stage(
          router_id,
          %{
            source_message_id: "sealed_router_src_1",
            payload: %{
              session_id: router_session,
              kind: "user",
              text: "hello from slack",
              trusted_origin: sealed_origin
            }
          },
          cmft_check: true,
          online_station_ids: [station.id]
        )
      end)

    {_sock, _frame} = accept_inbound_frame!(sock)
    assert {:ok, :committed, []} = Task.await(task, :infinity)

    prev_tools = SystemsRuntime.get_env(:comma_web, :station_mcp_tools_fn)
    prev_exec = SystemsRuntime.get_env(:comma_web, :station_mcp_executor)

    on_exit(fn ->
      if is_nil(prev_tools),
        do: SystemsRuntime.delete_env(:comma_web, :station_mcp_tools_fn),
        else: SystemsRuntime.put_env(:comma_web, :station_mcp_tools_fn, prev_tools)

      if is_nil(prev_exec),
        do: SystemsRuntime.delete_env(:comma_web, :station_mcp_executor),
        else: SystemsRuntime.put_env(:comma_web, :station_mcp_executor, prev_exec)
    end)

    SystemsRuntime.put_env(:comma_web, :station_mcp_tools_fn, fn ctx ->
      send(
        parent,
        {:mcp_catalog_provenance, Map.get(ctx.session_context, :source_message_ids, []),
         Map.get(ctx.session_context, :trusted_origins, [])}
      )

      [%{"name" => "im_api.slack.reply_message", "callable" => true, "summary" => "reply"}]
    end)

    SystemsRuntime.put_env(:comma_web, :station_mcp_executor, fn agent, sid, name, args, opts ->
      send(parent, {:mcp_exec, agent, sid, name, args, opts})
      {:ok, %{"ok" => true}}
    end)

    # 0. cft_tool_call schema must not advertise source_message_ids to the model.
    listed = mcp_result!(station, "tools/list", %{})
    cft_tool_call_spec = Enum.find(listed["tools"], &(&1["name"] == "cft_tool_call"))
    assert is_map(cft_tool_call_spec)
    refute Map.has_key?(cft_tool_call_spec["inputSchema"]["properties"], "source_message_ids")

    assert_received {:mcp_catalog_provenance, [], []}

    # 1. Direct tools/call with model-supplied source_message_id / _source_message_id and no _meta:
    #    a call bound to no input (no session token) discloses with no origin, and execution gets
    #    no source and no person.
    _ =
      mcp_result!(station, "tools/call", %{
        "name" => "im_api__slack__reply_message",
        "arguments" => %{
          "text" => "hi",
          "source_message_id" => "spoof_arg_1",
          "_source_message_id" => "spoof_arg_2"
        }
      })

    assert_received {:mcp_catalog_provenance, [], []}

    assert_received {:mcp_exec, ^router_id, ^router_session, "im_api.slack.reply_message",
                     %{
                       "text" => "hi",
                       "source_message_id" => "spoof_arg_1",
                       "_source_message_id" => "spoof_arg_2"
                     }, [requester_source_message_ids: []]}

    # 2. cft_tool_call with model-supplied source_message_ids and no _meta:
    #    both disclosure and execution must ignore model arguments.
    _ =
      mcp_result!(station, "tools/call", %{
        "name" => "cft_tool_call",
        "arguments" => %{
          "name" => "im_api.slack.reply_message",
          "arguments" => %{"text" => "via meta tool"},
          "source_message_ids" => ["spoof_cft_call_1"]
        }
      })

    assert_received {:mcp_catalog_provenance, [], []}

    assert_received {:mcp_exec, ^router_id, ^router_session, "im_api.slack.reply_message",
                     %{"text" => "via meta tool"}, [requester_source_message_ids: []]}

    # 3. Legacy single-id transport _meta.metadata.source_message_id still places the reply,
    #    but an unsigned id changes neither the catalog nor the person the tool acts for.
    _ =
      mcp_result!(station, "tools/call", %{
        "name" => "im_api__slack__reply_message",
        "arguments" => %{"text" => "legacy", "source_message_id" => "spoof_arg_3"},
        "_meta" => %{"metadata" => %{"source_message_id" => "legacy_transport_1"}}
      })

    assert_received {:mcp_catalog_provenance, [], []}

    assert_received {:mcp_exec, ^router_id, ^router_session, "im_api.slack.reply_message",
                     %{"text" => "legacy", "source_message_id" => "spoof_arg_3"},
                     [
                       source_message_ids: ["legacy_transport_1"],
                       requester_source_message_ids: []
                     ]}

    # 4. An unsigned transport id of a sealed turn still places the reply only.
    _ =
      mcp_result!(station, "tools/call", %{
        "name" => "im_api__slack__reply_message",
        "arguments" => %{"text" => "sealed", "source_message_id" => "spoof_arg_4"},
        "_meta" => %{"metadata" => %{"source_message_id" => "sealed_router_src_1"}}
      })

    assert_received {:mcp_catalog_provenance, [], []}

    assert_received {:mcp_exec, ^router_id, ^router_session, "im_api.slack.reply_message",
                     %{"text" => "sealed", "source_message_id" => "spoof_arg_4"},
                     [
                       source_message_ids: ["sealed_router_src_1"],
                       requester_source_message_ids: []
                     ]}
  end

  test "a draft from the station shows in the Router Session's draft surface for its CMFT input",
       %{project: project, router: router} do
    {station, sock} = setup_cmft_station!(project, "draft")
    router_id = router.salix_agent_id
    router_session = router_session!(router_id)

    router_participant = %{
      "actor_type" => "agent",
      "agent_id" => router_id,
      "payload" => %{"session_id" => router_session},
      "role_label" => "router",
      "state" => "active"
    }

    {:ok, conv} =
      SalixIM.ConversationServer.create_group_conversation(project.salix_group_id, %{
        "title" => "Draft chat",
        "kind" => "user_chat",
        "participants" => [router_participant]
      })

    conversation_id = conv["conversation_id"]

    task =
      Task.async(fn ->
        SessionDelivery.stage(
          router_id,
          %{
            source_message_id: "draft_src_1",
            activate_on_admission: true,
            conversation_source: %{
              "conversation_id" => conversation_id,
              "participant_id" => "part_draft",
              "generation" => router_session,
              "seq" => 1
            },
            payload: %{
              session_id: router_session,
              kind: "user",
              text: "write me a plan",
              sender: %{"id" => "usr_1", "name" => "Lin"},
              trusted_origin: %{
                "provider" => "internal",
                "conversation_kind" => "user_chat",
                "source_actor_type" => "user",
                "agent_group_id" => project.salix_group_id,
                "conversation_id" => conversation_id,
                "participant_id" => "part_draft",
                "message_id" => "msg_draft_1",
                "source_message_id" => "draft_src_1"
              }
            }
          },
          cmft_check: true,
          online_station_ids: [station.id]
        )
      end)

    {sock, _frame} = accept_inbound_frame!(sock)
    assert {:ok, :committed, []} = Task.await(task, :infinity)

    draft = fn status ->
      Jason.encode!(%{
        "type" => "cmft_draft",
        "thread_key" => "cmft:router:" <> project.id,
        "project_id" => project.id,
        "agent_id" => router_id,
        "conversation_id" => conversation_id,
        "status" => status,
        "preview" => "drafting an answer"
      })
    end

    assert {:ok, sock} = StationSocket.handle_in({draft.("working"), opcode: :text}, sock)

    assert %{"text" => "drafting an answer"} =
             SalixAgent.DraftSurface.get(router_id, router_session)

    # A tool the machine runs on its own is the turn's step, named as a
    # Comma tool.
    step =
      Jason.encode!(%{
        "type" => "cmft_draft",
        "thread_key" => "cmft:router:" <> project.id,
        "project_id" => project.id,
        "agent_id" => router_id,
        "status" => "working",
        "preview" => "",
        "step" => %{"name" => "Bash", "id" => "toolu_1"}
      })

    assert {:ok, sock} = StationSocket.handle_in({step, opcode: :text}, sock)

    assert %{
             "phase" => "execution",
             "tool_name" => "env.exec",
             "tool_call_id" => "toolu_1",
             "runtime_kind" => "external"
           } = SalixAgent.ActivitySurface.get_session(router_id, router_session)

    assert {:ok, _sock} = StationSocket.handle_in({draft.("idle"), opcode: :text}, sock)
    assert SalixAgent.DraftSurface.get(router_id, router_session) == nil
    assert SalixAgent.ActivitySurface.get_session(router_id, router_session) == nil
  end

  test "a refused input never moves a draft into its Conversation",
       %{project: project, router: router} do
    {station, sock} = setup_cmft_station!(project, "draft-refused")
    router_id = router.salix_agent_id
    router_session = router_session!(router_id)

    participant = %{
      "actor_type" => "agent",
      "agent_id" => router_id,
      "payload" => %{"session_id" => router_session},
      "role_label" => "router",
      "state" => "active"
    }

    [conv_a, conv_b] =
      for title <- ["Chat A", "Chat B"] do
        {:ok, conv} =
          SalixIM.ConversationServer.create_group_conversation(project.salix_group_id, %{
            "title" => title,
            "kind" => "user_chat",
            "participants" => [participant]
          })

        conv["conversation_id"]
      end

    stage = fn conversation_id, source ->
      Task.async(fn ->
        SessionDelivery.stage(
          router_id,
          %{
            source_message_id: source,
            payload: %{
              session_id: router_session,
              kind: "user",
              text: "hello " <> source,
              trusted_origin: %{
                "provider" => "internal",
                "conversation_kind" => "user_chat",
                "source_actor_type" => "user",
                "agent_group_id" => project.salix_group_id,
                "conversation_id" => conversation_id,
                "participant_id" => "part_" <> source,
                "message_id" => "msg_" <> source,
                "source_message_id" => source
              }
            }
          },
          cmft_check: true,
          online_station_ids: [station.id]
        )
      end)
    end

    # The station takes Chat A's input, then refuses Chat B's.
    task_a = stage.(conv_a, "src_chat_a")
    {sock, _frame} = accept_inbound_frame!(sock)
    assert {:ok, :committed, []} = Task.await(task_a, :infinity)

    task_b = stage.(conv_b, "src_chat_b")
    sock = refuse_inbound_frame!(sock)
    assert {:error, {:cmft_inbound_rejected, _}} = Task.await(task_b, :infinity)

    draft = fn conversation_id ->
      Jason.encode!(%{
        "type" => "cmft_draft",
        "thread_key" => "cmft:router:" <> project.id,
        "project_id" => project.id,
        "agent_id" => router_id,
        "conversation_id" => conversation_id,
        "status" => "working",
        "preview" => "answering A"
      })
    end

    # A's draft stays in Chat A.
    assert {:ok, sock} = StationSocket.handle_in({draft.(conv_a), opcode: :text}, sock)

    assert %{
             "text" => "answering A",
             "conversation_id" => ^conv_a,
             "participant_id" => "part_src_chat_a",
             "source_message_ids" => ["src_chat_a"]
           } = SalixAgent.DraftSurface.get(router_id, router_session)

    # A report for Chat B, whose input no machine took, shows no draft text
    # there.
    SalixAgent.DraftSurface.clear(router_id, router_session, %{
      "response_identity" =>
        SalixAgent.DraftSurface.get(router_id, router_session)["response_key"]
    })

    assert {:ok, _sock} = StationSocket.handle_in({draft.(conv_b), opcode: :text}, sock)
    assert SalixAgent.DraftSurface.get(router_id, router_session) == nil
  end

  test "a Router draft that names no Conversation shows no draft text",
       %{project: project, router: router} do
    {station, sock} = setup_cmft_station!(project, "draft-unnamed")
    router_id = router.salix_agent_id
    router_session = router_session!(router_id)

    participant = %{
      "actor_type" => "agent",
      "agent_id" => router_id,
      "payload" => %{"session_id" => router_session},
      "role_label" => "router",
      "state" => "active"
    }

    [conv_a, conv_b] =
      for title <- ["Chat C", "Chat D"] do
        {:ok, conv} =
          SalixIM.ConversationServer.create_group_conversation(project.salix_group_id, %{
            "title" => title,
            "kind" => "user_chat",
            "participants" => [participant]
          })

        conv["conversation_id"]
      end

    stage = fn conversation_id, source ->
      Task.async(fn ->
        SessionDelivery.stage(
          router_id,
          %{
            source_message_id: source,
            payload: %{
              session_id: router_session,
              kind: "user",
              text: "hello " <> source,
              trusted_origin: %{
                "provider" => "internal",
                "conversation_kind" => "user_chat",
                "source_actor_type" => "user",
                "agent_group_id" => project.salix_group_id,
                "conversation_id" => conversation_id,
                "participant_id" => "part_" <> source,
                "message_id" => "msg_" <> source,
                "source_message_id" => source
              }
            }
          },
          cmft_check: true,
          online_station_ids: [station.id]
        )
      end)
    end

    # The station takes Chat A's input, then Chat B's.
    task_a = stage.(conv_a, "src_chat_c")
    {sock, _frame} = accept_inbound_frame!(sock)
    assert {:ok, :committed, []} = Task.await(task_a, :infinity)

    task_b = stage.(conv_b, "src_chat_d")
    {sock, _frame} = accept_inbound_frame!(sock)
    assert {:ok, :committed, []} = Task.await(task_b, :infinity)

    draft = fn fields ->
      Jason.encode!(
        Map.merge(
          %{
            "type" => "cmft_draft",
            "thread_key" => "cmft:router:" <> project.id,
            "project_id" => project.id,
            "agent_id" => router_id,
            "status" => "working",
            "preview" => "answering"
          },
          fields
        )
      )
    end

    # A late draft of Chat A's turn that names no Conversation writes no
    # text into Chat B, the thread's latest input; the activity line still
    # shows the Router composing.
    assert {:ok, sock} = StationSocket.handle_in({draft.(%{}), opcode: :text}, sock)
    assert SalixAgent.DraftSurface.get(router_id, router_session) == nil

    assert %{"status" => "running"} =
             SalixAgent.ActivitySurface.get_session(router_id, router_session)

    # Named, Chat B's draft shows there.
    assert {:ok, _sock} =
             StationSocket.handle_in(
               {draft.(%{"conversation_id" => conv_b}), opcode: :text},
               sock
             )

    assert %{"conversation_id" => ^conv_b, "source_message_ids" => ["src_chat_d"]} =
             SalixAgent.DraftSurface.get(router_id, router_session)
  end

  test "a Router on CMFT never queues an input in its Session",
       %{project: project, router: router} do
    {station, sock} = setup_cmft_station!(project, "queue")
    previous = SystemsRuntime.get_env(:salix_agent, :session_input_queue_limit)
    SystemsRuntime.put_env(:salix_agent, :session_input_queue_limit, 3)

    on_exit(fn ->
      if previous,
        do: SystemsRuntime.put_env(:salix_agent, :session_input_queue_limit, previous),
        else: SystemsRuntime.delete_env(:salix_agent, :session_input_queue_limit)
    end)

    router_id = router.salix_agent_id
    router_session = router_session!(router_id)

    Enum.reduce(1..5, sock, fn n, sock ->
      task =
        Task.async(fn ->
          SessionDelivery.stage(
            router_id,
            %{
              source_message_id: "queue_src_#{n}",
              payload: %{session_id: router_session, kind: "user", text: "message #{n}"}
            },
            cmft_check: true,
            online_station_ids: [station.id]
          )
        end)

      {sock, _frame} = accept_inbound_frame!(sock)
      assert {:ok, :committed, []} = Task.await(task, :infinity)
      sock
    end)

    assert_no_session_state!(router_id, router_session)
  end

  test "CMFT-forwarded delivery drops provider_reply_obligation so the cloud Router is never woken",
       %{project: project, router: router} do
    {station, sock} = setup_cmft_station!(project, "obligation")
    router_id = router.salix_agent_id
    router_session = router_session!(router_id)
    source_id = "im_provider:slack:slack-ob-1:EvObligation1"

    task =
      Task.async(fn ->
        SessionDelivery.stage(
          router_id,
          %{
            source_message_id: source_id,
            payload: %{
              session_id: router_session,
              kind: "user",
              text: "hello from slack",
              trusted_origin: %{
                "provider" => "slack",
                "source_actor_type" => "provider_user",
                "source_message_id" => source_id,
                "provider_context" => %{
                  "connect_id" => "slack-ob-1",
                  "channel_id" => "C123",
                  "thread_ts" => "1796254220.706489"
                }
              },
              provider_reply_obligation: %{
                "key" => "slack:slack-ob-1:C123:1796254220.706489",
                "provider" => "slack",
                "connect_id" => "slack-ob-1",
                "channel_id" => "C123",
                "thread_ts" => "1796254220.706489",
                "source_message_id" => source_id
              }
            }
          },
          cmft_check: true,
          online_station_ids: [station.id]
        )
      end)

    {_sock, _frame} = accept_inbound_frame!(sock)
    assert {:ok, :committed, []} = Task.await(task, :infinity)

    # The Session holds no obligation, input or work for the cloud loop.
    assert_no_session_state!(router_id, router_session)
  end

  test "a StationMcp tool call answers with its settled result and never arms cloud auto_wait",
       %{project: project, router: router} do
    {station, sock} = setup_cmft_station!(project, "mcp-await")
    router_id = router.salix_agent_id
    router_session = router_session!(router_id)

    SystemsRuntime.delete_env(:comma_web, :station_mcp_executor)

    SystemsRuntime.put_env(:comma_web, :station_mcp_tools_fn, fn _ctx ->
      [
        %{"name" => "fs.list_files", "description" => "List files", "input_schema" => %{}},
        %{"name" => "fs.read_file", "description" => "Read file", "input_schema" => %{}}
      ]
    end)

    task =
      Task.async(fn ->
        SessionDelivery.stage(
          router_id,
          %{
            source_message_id: "src_mcp_await_1",
            payload: %{
              session_id: router_session,
              kind: "user",
              text: "check workspace files",
              trusted_origin: %{
                "provider" => "internal",
                "source_message_id" => "src_mcp_await_1"
              }
            }
          },
          cmft_check: true,
          online_station_ids: [station.id]
        )
      end)

    {_sock, frame} = accept_inbound_frame!(sock)
    assert {:ok, :committed, []} = Task.await(task, :infinity)
    token = frame["session_mcp"]["cft"]["headers"]["x-cmft-session-token"]

    ok_resp =
      mcp_req(
        station,
        %{
          "jsonrpc" => "2.0",
          "id" => 1,
          "method" => "tools/call",
          "params" => %{"name" => "fs__list_files", "arguments" => %{"prefix" => "/"}}
        },
        token: token
      )

    assert ok_resp.status == 200
    ok_result = Jason.decode!(ok_resp.resp_body)["result"]
    refute ok_result["isError"], inspect(ok_result)
    ok_text = ok_result |> Map.fetch!("content") |> hd() |> Map.fetch!("text")
    refute String.contains?(ok_text, "async_running"), inspect(ok_result)
    refute String.contains?(ok_text, "still running asynchronously"), inspect(ok_result)

    err_resp =
      mcp_req(
        station,
        %{
          "jsonrpc" => "2.0",
          "id" => 2,
          "method" => "tools/call",
          "params" => %{
            "name" => "fs__read_file",
            "arguments" => %{"path" => "/does-not-exist-cmft-await.txt"}
          }
        },
        token: token
      )

    assert err_resp.status == 200
    err_result = Jason.decode!(err_resp.resp_body)["result"]
    assert err_result["isError"] == true, inspect(err_result)
    err_text = err_result |> Map.fetch!("content") |> hd() |> Map.fetch!("text")
    refute String.contains?(err_text, "async_running"), inspect(err_result)

    assert_no_session_state!(router_id, router_session)
  end

  test "Slack inbound with provider_reply_obligation + real im_api.slack.reply_message via StationMcp sends exactly 1 reply and 0 cloud rounds past 20s auto_wait",
       %{org: org, project: project, router: router} do
    SystemsClock.manual()
    on_exit(&SystemsClock.reset/0)
    {station, sock} = setup_cmft_station!(project, "slack-e2e")
    router_id = router.salix_agent_id
    router_session = router_session!(router_id)

    SystemsRuntime.put_env(:salix_agent, :llm, NoCloudLlm)
    SystemsRuntime.delete_env(:comma_web, :station_mcp_executor)
    SystemsRuntime.delete_env(:comma_web, :station_mcp_tools_fn)

    connect_id =
      "sl_cmft_e2e_" <> Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))

    now_ms = SystemsClock.system_time(:millisecond)

    {:ok, _} =
      SalixStore.CasRecord.create(
        SalixStore.Keys.ctl_im_connect(project.salix_group_id, connect_id),
        %{
          "tenant_id" => org.salix_tenant_id,
          "group_id" => project.salix_group_id,
          "connect_id" => connect_id,
          "provider" => "slack",
          "workspace_id" => "T_CMFT_E2E",
          "workspace_name" => "CMFT E2E",
          "bot_token" => "xoxb-cmft-e2e",
          "granted_bot_scopes" => ["chat:write"],
          "oauth_completed_at" => now_ms,
          "created_at" => now_ms,
          "updated_at" => now_ms
        }
      )

    test_pid = SystemsRuntime.Proc.self()

    Req.Test.stub(:cmft_slack_parity_stub, fn conn ->
      {:ok, raw_body, conn} = Plug.Conn.read_body(conn)
      form = URI.decode_query(raw_body)
      SystemsRuntime.Proc.send(test_pid, {:slack_http_post, conn.request_path, form})

      Req.Test.json(conn, %{
        "ok" => true,
        "channel" => form["channel"],
        "ts" => "1700009999.000100"
      })
    end)

    Req.Test.set_req_test_to_shared()

    SystemsRuntime.put_env(:salix_im, :slack_req_options,
      plug: {Req.Test, :cmft_slack_parity_stub}
    )

    source_id = "im_provider:slack:" <> connect_id <> ":EvReplyOnce1"

    task =
      Task.async(fn ->
        SessionDelivery.stage(
          router_id,
          %{
            source_message_id: source_id,
            payload: %{
              session_id: router_session,
              kind: "user",
              text: "hello router from slack",
              trusted_origin: %{
                "provider" => "slack",
                "source_actor_type" => "provider_user",
                "source_message_id" => source_id,
                "provider_context" => %{
                  "connect_id" => connect_id,
                  "channel_id" => "C_CMFT_1",
                  "thread_ts" => "1796254220.706489"
                }
              },
              provider_reply_obligation: %{
                "key" => "slack:" <> connect_id <> ":C_CMFT_1:1796254220.706489",
                "provider" => "slack",
                "connect_id" => connect_id,
                "channel_id" => "C_CMFT_1",
                "thread_ts" => "1796254220.706489",
                "source_message_id" => source_id
              }
            }
          },
          cmft_check: true,
          online_station_ids: [station.id]
        )
      end)

    {_sock, frame} = accept_inbound_frame!(sock)
    assert {:ok, :committed, []} = Task.await(task, :infinity)
    token = frame["session_mcp"]["cft"]["headers"]["x-cmft-session-token"]

    resp =
      mcp_req(
        station,
        %{
          "jsonrpc" => "2.0",
          "id" => 1,
          "method" => "tools/call",
          "params" => %{
            "name" => "im_api__slack__reply_message",
            "arguments" => %{
              "connect_id" => connect_id,
              "channel" => "C_CMFT_1",
              "thread_ts" => "1796254220.706489",
              "text" => "hello from external runtime"
            }
          }
        },
        token: token
      )

    assert resp.status == 200
    result = Jason.decode!(resp.resp_body)["result"]
    refute result["isError"], inspect(result)
    text = result |> Map.fetch!("content") |> hd() |> Map.fetch!("text")
    refute String.contains?(text, "async_running"), inspect(result)
    assert text =~ "1700009999.000100"

    assert_received {:slack_http_post, "/api/chat.postMessage", form}
    assert form["channel"] == "C_CMFT_1"
    assert form["thread_ts"] == "1796254220.706489"
    assert form["text"] == "hello from external runtime"
    refute_received {:slack_http_post, _, _}
    refute_received {:unexpected_cloud_llm_call, _, _}

    # Advance past the 20s auto_wait window and verify no cloud round or second reply fires.
    SystemsClock.advance(25_000)

    case SystemsRuntime.Registry.lookup(
           SalixAgent.Registry,
           SalixAgent.InternalSessionActor.key(router_id, router_session)
         ) do
      [{pid, _}] -> _ = :sys.get_state(pid)
      [] -> :ok
    end

    refute_received {:unexpected_cloud_llm_call, _, _}
    refute_received {:slack_http_post, _, _}

    assert_no_session_state!(router_id, router_session)
  end

  test "a dispatch token's MCP calls read no Session and start no Session actor: sends, workspace writes and batches resolve from the token and the inputs' provenance",
       %{org: org, project: project, router: router} do
    {station, sock} = setup_cmft_station!(project, "direct")
    router_id = router.salix_agent_id
    router_session = router_session!(router_id)

    SystemsRuntime.put_env(:salix_agent, :llm, NoCloudLlm)
    SystemsRuntime.delete_env(:comma_web, :station_mcp_executor)
    SystemsRuntime.delete_env(:comma_web, :station_mcp_tools_fn)

    connect_id =
      "sl_cmft_direct_" <> Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))

    now_ms = SystemsClock.system_time(:millisecond)

    {:ok, _} =
      SalixStore.CasRecord.create(
        SalixStore.Keys.ctl_im_connect(project.salix_group_id, connect_id),
        %{
          "tenant_id" => org.salix_tenant_id,
          "group_id" => project.salix_group_id,
          "connect_id" => connect_id,
          "provider" => "slack",
          "workspace_id" => "T_CMFT_DIRECT",
          "workspace_name" => "CMFT direct",
          "bot_token" => "xoxb-cmft-direct",
          "granted_bot_scopes" => ["chat:write"],
          "oauth_completed_at" => now_ms,
          "created_at" => now_ms,
          "updated_at" => now_ms
        }
      )

    test_pid = SystemsRuntime.Proc.self()

    # The provider call runs in the tool's process: it sees the tool context
    # the send was made with (reply sources, `reply_origin`, the person).
    Req.Test.stub(:cmft_slack_direct_stub, fn conn ->
      {:ok, raw_body, conn} = Plug.Conn.read_body(conn)
      form = URI.decode_query(raw_body)
      context = SalixIM.Provider.current_tool_context()
      SystemsRuntime.Proc.send(test_pid, {:slack_post, form, context})
      Req.Test.json(conn, %{"ok" => true, "channel" => form["channel"], "ts" => "1700000001.1"})
    end)

    Req.Test.set_req_test_to_shared()

    SystemsRuntime.put_env(:salix_im, :slack_req_options,
      plug: {Req.Test, :cmft_slack_direct_stub}
    )

    origin = fn source, thread ->
      %{
        "provider" => "slack",
        "source_actor_type" => "provider_user",
        "source_message_id" => source,
        "provider_context" => %{
          "connect_id" => connect_id,
          "channel_id" => "C_DIRECT",
          "thread_ts" => thread
        }
      }
    end

    # Two inputs in one thread, one in another; each frame's token signs its own.
    [_token_a, token_b, _token_c] =
      for {source, thread} <- [{"src_da", "T1"}, {"src_db", "T1"}, {"src_dc", "T2"}] do
        task =
          Task.async(fn ->
            SessionDelivery.stage(
              router_id,
              %{
                source_message_id: source,
                payload: %{
                  session_id: router_session,
                  kind: "user",
                  text: "hello " <> source,
                  trusted_origin: origin.(source, thread)
                }
              },
              cmft_check: true,
              online_station_ids: [station.id]
            )
          end)

        {_sock, frame} = accept_inbound_frame!(sock)
        assert {:ok, :committed, []} = Task.await(task, :infinity)
        frame["session_mcp"]["cft"]["headers"]["x-cmft-session-token"]
      end

    {:ok, %{origin: signed_origin}} = CmftMcpToken.verify(token_b)
    assert signed_origin == origin.("src_db", "T1")

    # No Session actor runs: none may start for the calls below.
    actor_key = SalixAgent.InternalSessionActor.key(router_id, router_session)

    case SystemsRuntime.Registry.lookup(SalixAgent.Registry, actor_key) do
      [{pid, _}] -> :ok = GenServer.stop(pid, :normal)
      [] -> :ok
    end

    Enum.reduce_while(1..200, :ok, fn _, _ ->
      if SystemsRuntime.Registry.lookup(SalixAgent.Registry, actor_key) == [],
        do: {:halt, :ok},
        else: {:cont, :erlang.yield()}
    end)

    session_reads = :counters.new(1, [])
    handler = {__MODULE__, :session_reads}

    :telemetry.attach(
      handler,
      [:salix_store, :repo, :query],
      fn _event, _measurements, metadata, counter ->
        if (metadata.query || "") =~ ~r/\bsalix_session(s|_records)\b/ and
             router_session in List.wrap(metadata[:params]),
           do: :counters.add(counter, 1, 1)
      end,
      session_reads
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    rpc = fn token, id, method, params ->
      resp =
        mcp_req(
          station,
          %{"jsonrpc" => "2.0", "id" => id, "method" => method, "params" => params},
          token: token
        )

      assert resp.status == 200, resp.resp_body
      Jason.decode!(resp.resp_body)["result"]
    end

    call_ok = fn token, name, args, meta ->
      result =
        rpc.(token, 1, "tools/call", %{"name" => name, "arguments" => args, "_meta" => meta})

      refute result["isError"], inspect(result)
      [%{"text" => text}] = result["content"]
      text
    end

    listed = rpc.(token_b, 1, "tools/list", %{})
    names = Enum.map(listed["tools"], & &1["name"])
    assert "im_api__slack__reply_message" in names and "cft_vfs_write" in names

    # A call whose `_meta` names no input answers the one its token signs:
    # it acts for that input's sender, and a send without a destination goes
    # to that input's thread (`reply_origin`), whatever else waits in the
    # Router's Session (`src_dc`, another thread).
    reply = %{
      "connect_id" => connect_id,
      "channel" => "C_DIRECT",
      "thread_ts" => "T1",
      "text" => "answer"
    }

    assert call_ok.(token_b, "im_api__slack__reply_message", reply, %{}) =~ "1700000001.1"
    assert_received {:slack_post, %{"text" => "answer"}, context}
    assert SalixStore.ActingPerson.origin(context) == origin.("src_db", "T1")

    assert "src_db" in [
             SalixStore.ActingPerson.source_message_id(context)
             | List.wrap(context["source_message_ids"])
           ]

    assert context["reply_origin"] == origin.("src_db", "T1")

    # A workspace write commits through the tool path; the file reads back.
    write = %{"path" => "/notes/direct.md", "content" => "kept"}
    _ = call_ok.(token_b, "fs__write_file", write, %{})
    read = call_ok.(token_b, "cft_vfs_read", %{"path" => "/notes/direct.md"}, %{})
    assert %{"content" => "kept"} = Jason.decode!(read)

    # A batch the token signs one input of: the others' origins come from
    # their stored provenance. One thread places the reply in it, with the
    # latest origin; two threads place none; a foreign id adds nothing.
    for {meta_ids, expected} <- [
          {["src_da", "src_db"], origin.("src_db", "T1")},
          {["src_da", "src_db", "src_dc"], nil},
          {["src_db", "src_forged"], origin.("src_db", "T1")}
        ] do
      _ =
        call_ok.(token_b, "im_api__slack__reply_message", reply, %{
          "source_message_ids" => meta_ids
        })

      assert_received {:slack_post, _form, context}
      assert context["reply_origin"] == expected, inspect(meta_ids)
      assert SalixStore.ActingPerson.origin(context) == origin.("src_db", "T1")
    end

    assert :counters.get(session_reads, 1) == 0
    assert [] == SystemsRuntime.Registry.lookup(SalixAgent.Registry, actor_key)
    refute_received {:unexpected_cloud_llm_call, _, _}

    # A token signed without the origin (before it existed) for an input
    # whose row kept no provenance (accepted before it was kept): the
    # Session's current turn answers it, and this Session's is empty, so the
    # call acts for nobody.
    SalixStore.Repo.query!(
      "UPDATE salix_session_input_dedupe SET provenance = NULL WHERE agent_id = $1 AND session_id = $2",
      [router_id, router_session]
    )

    {:ok, v1_token, _} =
      CmftMcpToken.sign(%{
        tenant_id: org.salix_tenant_id,
        group_id: project.salix_group_id,
        project_id: project.id,
        agent_id: router_id,
        cft_session_id: router_session,
        role: "router",
        station_id: station.id,
        source_message_ids: ["src_dc"]
      })

    assert {:ok, %{origin: nil, source_message_ids: ["src_dc"]}} = CmftMcpToken.verify(v1_token)
    _ = call_ok.(v1_token, "im_api__slack__reply_message", reply, %{})
    assert_received {:slack_post, _form, context}
    assert SalixStore.ActingPerson.origin(context) == nil
    assert_no_session_state!(router_id, router_session)
  end

  test "a call whose provenance cannot be read is refused with provenance_unavailable and runs nothing",
       %{org: org, project: project} do
    {station, _sock} = setup_cmft_station!(project, "no-provenance")
    worker_id = insert_worker!(org, project, "NoSession")

    SystemsRuntime.delete_env(:comma_web, :station_mcp_executor)

    SystemsRuntime.put_env(:comma_web, :station_mcp_tools_fn, fn _ctx ->
      [%{"name" => "fs.write_file", "description" => "Write", "input_schema" => %{}}]
    end)

    # A station call without a token names no input: the Session's current
    # turn answers it, and this Session does not exist.
    resp =
      mcp_req(station, %{
        "jsonrpc" => "2.0",
        "id" => 7,
        "method" => "tools/call",
        "params" => %{
          "name" => "fs__write_file",
          "arguments" => %{"path" => "/refused.md", "content" => "x"},
          "_meta" => %{
            "metadata" => %{
              "agent_id" => worker_id,
              "cft_session_id" => "ses1_0000000000000093001"
            }
          }
        }
      })

    assert resp.status == 200

    assert %{"id" => 7, "error" => %{"code" => -32_603, "message" => message}} =
             Jason.decode!(resp.resp_body)

    assert message =~ "provenance_unavailable"
    assert {:error, _} = SalixAgent.FileBackend.stat(%{agent_id: worker_id}, "/refused.md")
  end

  # ── helpers ──────────────────────────────────────────────────────────

  # A CMFT-run Session holds no state beyond its empty shell (stored once at
  # its first accepted input): no message, queued input, wait, obligation or
  # work, no record, input or archive row, and no Session actor runs for it.
  test "a Router Task created while several people wait names its person; the card goes to that person's thread",
       %{project: project, router: router} do
    {station, sock} = setup_cmft_station!(project, "task-people")
    router_id = router.salix_agent_id
    router_session = router_session!(router_id)
    SystemsRuntime.put_env(:salix_agent, :im_provider_mod, TaskIM)

    origin = fn source, user, channel, thread ->
      %{
        "provider" => "slack",
        "source_message_id" => source,
        "source_actor_type" => "provider_user",
        "agent_group_id" => project.salix_group_id,
        "provider_context" => %{
          "connect_id" => "sl_1",
          "channel_id" => channel,
          "thread_ts" => thread,
          "message_ts" => thread,
          "user_id" => user,
          "event_type" => "app_mention"
        }
      }
    end

    # Two people mention the Router in different channels; the second input's
    # frame refreshes the station's token, which signs only that input.
    inputs = [
      {"src_a", origin.("src_a", "U_A", "C_A", "1700000100.000100")},
      {"src_b", origin.("src_b", "U_B", "C_B", "1700000200.000200")}
    ]

    {_sock, frames} =
      Enum.reduce(inputs, {sock, []}, fn {source, trusted}, {sock, acc} ->
        task =
          Task.async(fn ->
            SessionDelivery.stage(
              router_id,
              %{
                source_message_id: source,
                payload: %{
                  session_id: router_session,
                  kind: "user",
                  text: "please look at " <> source,
                  trusted_origin: trusted
                }
              },
              cmft_check: true,
              online_station_ids: [station.id]
            )
          end)

        {sock, frame} = accept_inbound_frame!(sock)
        assert {:ok, :committed, []} = Task.await(task, :infinity)
        {sock, acc ++ [frame]}
      end)

    token = List.last(frames)["session_mcp"]["cft"]["headers"]["x-cmft-session-token"]

    create = fn args ->
      resp =
        mcp_req(
          station,
          %{
            "jsonrpc" => "2.0",
            "id" => 1,
            "method" => "tools/call",
            "params" => %{
              "name" => "cft_tool_call",
              "arguments" => %{
                "name" => "im_api.internal.task.create",
                "arguments" =>
                  Map.merge(%{"connect_id" => "internal", "title" => "t", "content" => "c"}, args)
              },
              # The station names every input of its turn.
              "_meta" => %{"source_message_ids" => ["src_a", "src_b"]}
            }
          },
          token: token
        )

      Jason.decode!(resp.resp_body)["result"]
    end

    no_effect = fn ->
      refute_received {:task_im, "internal.task.create", _}
      refute_received {:task_im, "slack.post_task_card", _}
    end

    # Named for nobody while two people wait: refused, no Task, no card.
    assert %{"isError" => true, "content" => [%{"text" => refused}]} = create.(%{})
    assert refused =~ "acting_source_required"
    no_effect.()

    # The person the token does not sign, and an id the Session never got:
    # refused, nothing created or posted.
    for source <- ["src_a", "src_forged"] do
      assert %{"isError" => true} = create.(%{"source_message_id" => source}), source
      no_effect.()
    end

    # Named for the signed person: the Task is created and its card goes to
    # that person's thread, never to the other person's.
    assert %{"isError" => false} = create.(%{"source_message_id" => "src_b"})
    assert_received {:task_im, "internal.task.create", _}
    assert_received {:task_im, "slack.post_task_card", card}
    assert %{"channel" => "C_B", "thread_ts" => "1700000200.000200"} = card["params"]
    no_effect.()
  end

  defp assert_no_session_state!(agent_id, session_id) do
    {:ok, session} = SalixAgent.InternalSessionStore.read(agent_id, session_id)
    assert SalixAgent.InternalSession.get(session, :messages) == []
    assert SalixAgent.InternalSession.query(session, :input_queue_length) == 0
    assert SalixAgent.InternalSession.get(session, :wait) == nil
    refute SalixAgent.InternalSession.pending_obligations?(session)
    refute SalixAgent.InternalSession.has_unprocessed_stable_work?(session)
    assert SalixAgent.InternalSession.work_reasons(session) == []

    for table <- ~w(salix_session_records salix_session_archives salix_session_inputs) do
      assert %{rows: [[0]]} =
               SalixStore.Repo.query!(
                 "SELECT count(*) FROM #{table} WHERE agent_id = $1 AND session_id = $2",
                 [agent_id, session_id]
               )
    end

    refute SalixAgent.InternalSessionActor.running?(agent_id, session_id)
  end

  defp setup_cmft_station!(project, label) do
    {:ok, sbx} = Cmft.create_sandbox(project.id, %{"cloud_origin" => @origin})
    assert_received {:l4es_create, l4es_opts}
    enroll_token = l4es_opts[:secrets]["CMFT_ENROLL_TOKEN"]
    station = gen_station()
    sig = sign(station, Signature.enroll_message(@origin, enroll_token, station.id))

    assert {:ok, _} =
             Stations.enroll(
               %{
                 "token" => enroll_token,
                 "station" => station.id,
                 "signature" => sig,
                 "version" => "0.3.0"
               },
               @origin
             )

    {:ok, pool} = Cmft.create_pool(%{"name" => "Pool #{label}", "provider" => "anthropic"})

    {:ok, _acct} =
      Cmft.add_account(pool["id"], %{
        "label" => label,
        "auth_kind" => "api_key",
        "credential" => "sk-ant-" <> label,
        "sandbox_id" => sbx["id"]
      })

    {:ok, _} = Cmft.set_execution_mode(project.id, "cmft", force: true)

    {:push, _frames, sock} =
      StationSocket.init(%{station_id: station.id, version: "0.3.0", origin: @origin})

    {station, sock}
  end

  defp accept_inbound_frame!(sock) do
    {ref, pid, frame} =
      SystemsRuntime.Proc.receive do
        {:comma_station_channel_inbound, r, p, f} -> {r, p, f}
      end

    {:push, {:text, _}, sock} =
      StationSocket.handle_info({:comma_station_channel_inbound, ref, pid, frame}, sock)

    {:ok, sock} =
      StationSocket.handle_in(
        {Jason.encode!(%{"type" => "channel_inbound_ack", "id" => frame["id"], "ok" => true}),
         opcode: :text},
        sock
      )

    {sock, frame}
  end

  defp refuse_inbound_frame!(sock) do
    {ref, pid, frame} =
      SystemsRuntime.Proc.receive do
        {:comma_station_channel_inbound, r, p, f} -> {r, p, f}
      end

    {:push, {:text, _}, sock} =
      StationSocket.handle_info({:comma_station_channel_inbound, ref, pid, frame}, sock)

    {:ok, sock} =
      StationSocket.handle_in(
        {Jason.encode!(%{
           "type" => "channel_inbound_ack",
           "id" => frame["id"],
           "ok" => false,
           "error" => "busy"
         }), opcode: :text},
        sock
      )

    sock
  end

  defp call(station, name, args) do
    mcp_result!(station, "tools/call", %{"name" => name, "arguments" => args})
  end

  defp call!(station, name, args) do
    result = call(station, name, args)
    refute result["isError"], inspect(result)
    [%{"text" => text}] = result["content"]
    Jason.decode!(text)
  end

  defp mcp_result!(station, method, params) do
    resp =
      mcp_req(station, %{"jsonrpc" => "2.0", "id" => 1, "method" => method, "params" => params})

    assert resp.status == 200, resp.resp_body
    Jason.decode!(resp.resp_body)["result"]
  end

  defp admin_req(method, path, body \\ nil) do
    raw = if body, do: Jason.encode!(body), else: ""

    conn(method, path, raw)
    |> put_req_header("content-type", "application/json")
    |> put_req_header("authorization", "Bearer test-cmft-ops-token")
    |> Router.call(Router.init([]))
  end

  defp bearer_mcp(token, payload) do
    conn(:post, "/v1/comma/stations/mcp", Jason.encode!(payload))
    |> put_req_header("content-type", "application/json")
    |> put_req_header("authorization", "Bearer " <> token)
    |> Router.call(Router.init([]))
  end

  defp mcp_req(station, payload, opts \\ []) do
    raw = Jason.encode!(payload)
    ts = Integer.to_string(SystemsClock.system_time(:second))
    msg = Signature.request_message("comma-station-mcp-v1", @origin, station.id, ts, raw)

    conn(:post, "/v1/comma/stations/mcp", raw)
    |> put_req_header("content-type", "application/json")
    |> put_req_header("x-comma-station-station", station.id)
    |> put_req_header("x-comma-station-ts", ts)
    |> put_req_header("x-comma-station-signature", sign(station, msg))
    |> then(fn conn ->
      case opts[:token] do
        nil -> conn
        token -> put_req_header(conn, "x-cmft-session-token", token)
      end
    end)
    |> Router.call(Router.init([]))
  end

  defp source_binding_refused?(resp) do
    resp.status == 200 and
      Jason.decode!(resp.resp_body)["result"] == %{
        "isError" => true,
        "content" => [%{"type" => "text", "text" => "cmft_source_binding_required"}]
      }
  end

  # A session token as Comma signed it before tokens carried source ids.
  defp legacy_token(claims) do
    secret = SystemsRuntime.get_env(:comma_core, :auth, [])[:secret]
    key = :crypto.mac(:hmac, :sha256, secret, "comma-cmft-mcp-token-key-v1")
    now = SystemsClock.system_time(:second)

    Plug.Crypto.sign(key, "comma-cmft-mcp-token-v1", Map.put(claims, :exp, now + 3600),
      signed_at: now * 1000
    )
  end

  # `token`'s signature over `other`'s claims: a machine editing what it was given.
  defp swap_payload(token, other) do
    [prefix, _payload, signature] = String.split(token, ".")
    [_prefix, payload, _signature] = String.split(other, ".")
    Enum.join([prefix, payload, signature], ".")
  end

  defp router_session!(router_id) do
    {:ok, record} = SalixAgent.AgentControl.get_record(router_id)
    {:ok, session} = SalixStore.RuntimeIds.persisted_router_session_id(record)
    session
  end

  defp gen_station do
    {pub, priv} = SystemsRuntime.Proc.generate_key(:eddsa, :ed25519)
    %{id: Base.encode16(pub, case: :lower), pub: pub, priv: priv}
  end

  defp sign(%{priv: priv}, msg) do
    SystemsRuntime.Proc.sign(:eddsa, :none, msg, [priv, :ed25519]) |> Base.encode16(case: :lower)
  end

  defp cleanup_cmft_salix_store do
    tenant_id = SalixStore.Ids.cmft_pool_tenant_id()

    SalixStore.Repo.delete_all(
      from(a in "subscription_accounts", where: a.tenant_id == ^tenant_id)
    )

    SalixStore.Repo.delete_all(from(c in "tenant_configs", where: c.tenant_id == ^tenant_id))
  rescue
    _ -> :ok
  end

  defp insert_org!(slug) do
    {:ok, %{"tenant_id" => tenant_id}} = Salix.Control.Tenants.create(%{"name" => "Org #{slug}"})

    %Organization{}
    |> Organization.changeset(%{
      name: "Org #{slug}",
      slug: "#{slug}-#{SystemsRuntime.Proc.unique_integer([:positive])}",
      status: "active",
      billing_account_id: SystemsRuntime.Proc.uuid(),
      salix_tenant_id: tenant_id
    })
    |> BridgeForTeams.Repo.insert!()
  end

  defp insert_project!(org, slug) do
    {:ok, %{"group_id" => group_id}} =
      Salix.Control.Groups.create(%{"name" => "Swarm #{slug}"}, org.salix_tenant_id)

    %Project{}
    |> Project.changeset(%{
      org_id: org.id,
      name: "Swarm #{slug}",
      slug: "#{slug}-#{SystemsRuntime.Proc.unique_integer([:positive])}",
      status: "active",
      salix_group_id: group_id
    })
    |> BridgeForTeams.Repo.insert!()
  end

  defp insert_router_agent!(org, project) do
    {:ok, %{"agent_id" => salix_agent_id}} =
      SalixAgent.AgentControl.create(
        %{"name" => "Router", "role" => "router", "group_id" => project.salix_group_id},
        org.salix_tenant_id
      )

    {:ok, _} =
      SalixStore.CasRecord.update(SalixStore.Keys.ctl_group(project.salix_group_id), fn group ->
        Map.put(group, "router_agent_id", salix_agent_id)
      end)

    %Agent{}
    |> Agent.changeset(%{
      project_id: project.id,
      salix_agent_id: salix_agent_id,
      name: "Router",
      role: "router"
    })
    |> BridgeForTeams.Repo.insert!()
  end

  defp insert_worker!(org, project, name, disabled_tools \\ []) do
    {:ok, %{"agent_id" => agent_id}} =
      SalixAgent.AgentControl.create(
        %{
          "name" => name,
          "role" => "worker",
          "group_id" => project.salix_group_id,
          "disabled_tools" => disabled_tools
        },
        org.salix_tenant_id
      )

    %Agent{}
    |> Agent.changeset(%{
      project_id: project.id,
      salix_agent_id: agent_id,
      name: name,
      role: "worker"
    })
    |> BridgeForTeams.Repo.insert!()

    agent_id
  end
end
