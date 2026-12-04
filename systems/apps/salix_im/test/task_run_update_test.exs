defmodule SalixIM.TaskRunUpdateTest do
  @moduledoc """
  End-to-end Router `im_api.internal.task.update` in-place model/place switching
  through `SalixIM.Provider.call` -> `SalixIM.Provider.Internal` -> `SalixIM.TaskRun` ->
  `SalixIM.ConversationServer`.
  """
  use SystemsClock.Case, async: false
  use SalixAgent.TestSupport.Settle

  alias SalixIM.{
    ConversationServer,
    ConversationSource,
    Conversations,
    Provider,
    TaskConversationInput,
    TaskRun
  }

  alias SalixStore.{Ids, Keys}

  defmodule Stations do
    @behaviour SalixIM.Ports.TaskStations
    use Agent

    def start_link(_),
      do:
        SystemsRuntime.Agent.start_link(
          fn -> %{invite: {:ok, "ember:c-1"}, sessions: %{}, asked: []} end,
          name: __MODULE__
        )

    def answer(key, value), do: SystemsRuntime.Agent.update(__MODULE__, &Map.put(&1, key, value))
    def asked, do: SystemsRuntime.Agent.get(__MODULE__, &Enum.reverse(&1.asked))

    defp ask(request, answer),
      do:
        SystemsRuntime.Agent.get_and_update(__MODULE__, fn state ->
          {answer.(state), %{state | asked: [request | state.asked]}}
        end)

    @impl true
    def invite(invitation), do: ask({:invite, invitation}, & &1.invite)

    @impl true
    def joined(row), do: ask({:joined, row}, fn _ -> :ok end)

    @impl true
    def moved(move), do: ask({:moved, move}, fn _ -> :ok end)

    @impl true
    def sessions(_group_id, _conversation_id),
      do: {:ok, SystemsRuntime.Agent.get(__MODULE__, & &1.sessions)}

    @impl true
    def sandbox(reservation), do: ask({:sandbox, reservation}, fn _ -> :ok end)

    @impl true
    def task_status(_group_id, _conversation_id, _status), do: :ok

    @impl true
    def appended(_group_id, _conversation_id), do: :ok

    @impl true
    def standing(_group_id, _conversation_id), do: :not_station

    @impl true
    def session_status(_group_id, _conversation_id), do: :unknown
  end

  defmodule BusyWorker do
    @behaviour SalixIM.Ports.SessionActivity

    @impl true
    def get(_agent_id, _session_id), do: {:ok, %{"state" => "active", "status" => "is working"}}

    @impl true
    def subscribe(_agent_id, _session_id), do: :ok

    @impl true
    def unsubscribe(_agent_id, _session_id), do: :ok
  end

  defmodule Product do
    @behaviour SalixIM.Ports.TaskCreate
    use Agent

    def start_link(_),
      do: SystemsRuntime.Agent.start_link(fn -> %{computers: []} end, name: __MODULE__)

    def set_computers(list),
      do: SystemsRuntime.Agent.update(__MODULE__, &Map.put(&1, :computers, list))

    @impl true
    def create_task_conversation(_group_id, _delegator, _target, _attrs), do: {:error, :unused}

    @impl true
    def runs_on(_scope, %{"kind" => "cloud_vm"}),
      do: {:ok, %{"kind" => "cloud_vm", "device_id" => "dev-cloud-vm"}}

    def runs_on(_scope, request), do: {:ok, request}

    @impl true
    def session_model(_scope, choice), do: {:ok, choice}

    @impl true
    def personal_computers(_scope),
      do: {:ok, SystemsRuntime.Agent.get(__MODULE__, & &1.computers)}
  end

  @catalog %{
    "kind" => "catalog",
    "model" => "claude-opus-5-5",
    "reasoning_effort" => "xhigh",
    "allow_paid" => true
  }

  setup do
    SalixAgent.TestSupport.stop_all_agents()
    SalixIM.TestSupport.Fleet.stop_all!()

    keys = [
      {:salix_store, :s3_backend, SalixStore.S3.Fake},
      {:salix_agent, :llm, SalixAgent.LLM.Mock},
      {:salix_im, :agent_delivery_mod, SalixIM.TestSupport.AgentDelivery},
      {:salix_im, :session_activity_mod, SalixIM.TestSupport.SessionActivity},
      {:salix_im, :task_stations_mod, Stations},
      {:salix_im, :task_create_mod, Product}
    ]

    previous =
      Enum.map(keys, fn {app, key, _value} -> {app, key, SystemsRuntime.get_env(app, key)} end)

    Enum.each(keys, fn {app, key, value} -> SystemsRuntime.put_env(app, key, value) end)

    start_supervised!(SalixStore.S3.Fake)
    start_supervised!(SalixAgent.LLM.Mock)
    start_supervised!(Stations)
    start_supervised!(Product)

    on_exit(fn ->
      try do
        SalixAgent.TestSupport.stop_all_agents()
        SalixIM.TestSupport.Fleet.stop_all!()
      after
        Enum.each(previous, fn
          {app, key, nil} -> SystemsRuntime.delete_env(app, key)
          {app, key, value} -> SystemsRuntime.put_env(app, key, value)
        end)
      end
    end)

    tenant_id = SalixAgent.TestSupport.new_tenant_id()
    group_id = Ids.new_group_id(tenant_id)
    SalixAgent.TestSupport.create_control_group!(group_id, %{"name" => "Task run update"})

    router =
      SalixAgent.TestSupport.create_control_agent_in_group!(tenant_id, group_id, %{
        "name" => "Router",
        "role" => "router"
      })

    other_router =
      SalixAgent.TestSupport.create_control_agent_in_group!(tenant_id, group_id, %{
        "name" => "OtherRouter",
        "role" => "router"
      })

    worker =
      SalixAgent.TestSupport.create_control_agent_in_group!(tenant_id, group_id, %{
        "name" => "Worker",
        "role" => "worker"
      })

    {:ok, _group} =
      SalixStore.CasRecord.update(Keys.ctl_group(group_id), fn group ->
        Map.put(group, "router_agent_id", router["agent_id"])
      end)

    {:ok,
     group_id: group_id,
     router_id: router["agent_id"],
     other_router_id: other_router["agent_id"],
     worker_id: worker["agent_id"]}
  end

  test "Router switches an inside-Salix Task model in place by passing model alone", ctx do
    {task_id, before_worker} = start_task(ctx, "salix-model-only", nil)
    old_session = before_worker["payload"]["session_id"]

    assert {:ok,
            %{
              "conversation_id" => ^task_id,
              "conversation_kind" => "agent_task",
              "status" => "active",
              "runs_on" => %{"kind" => "salix"},
              "model" => @catalog,
              "updated" => true,
              "next_action" => next_action
            }} =
             call_update(ctx.router_id, %{"conversation_id" => task_id, "model" => @catalog})

    assert next_action =~ "Do not create a replacement Task"
    refute next_action =~ "status=active"

    after_worker = worker(ctx, task_id)
    assert %{"session_id" => new_session, "session_model" => @catalog} = after_worker["payload"]
    refute new_session == old_session

    assert [notice] = switched_notices(ctx, task_id)
    assert notice["metadata"][TaskRun.message_type()]["by_agent_id"] == ctx.router_id
  end

  test "Router switches a failed Task to another place and model and gets status=active reminder",
       ctx do
    {task_id, _worker} = start_task(ctx, "station-to-salix", %{"device_id" => "dev-a"})
    Stations.answer(:sessions, %{"dev-a" => "ember:c-1"})

    assert {:ok, %{"status" => "failed"}} =
             ConversationServer.update_group_conversation(ctx.group_id, task_id, %{
               "status" => "failed",
               router_agent_id: ctx.router_id
             })

    assert {:ok,
            %{
              "status" => "failed",
              "runs_on" => %{"kind" => "salix"},
              "model" => @catalog,
              "updated" => true,
              "next_action" => next_action
            }} =
             call_update(ctx.router_id, %{
               "conversation_id" => task_id,
               "runs_on" => %{"kind" => "salix"},
               "model" => @catalog
             })

    assert next_action =~ "status=active"
    assert next_action =~ "Do not create a replacement Task"

    assert [
             {:moved, %{group_id: ctx.group_id, conversation_id: task_id, to: nil}}
           ] == Stations.asked()

    # Reopening the switched Task lets the new inside-Salix Worker read history + switch notice.
    assert {:ok, %{"status" => "active"}} =
             ConversationServer.update_group_conversation(ctx.group_id, task_id, %{
               "status" => "active",
               router_agent_id: ctx.router_id
             })

    {:ok, conversation} = Conversations.get_group_conversation(ctx.group_id, task_id)
    w = worker(ctx, task_id)
    source = ConversationSource.agent_source(conversation, w)
    assert {:ok, binding} = ConversationSource.binding(ctx.worker_id, source)
    assert {:ok, _binding, messages} = ConversationSource.batch(binding, nil)

    targeted = Enum.filter(messages, &ConversationSource.target?(binding.participant, &1))

    assert Enum.any?(
             targeted,
             &(get_in(&1, ["metadata", "message_type"]) == TaskRun.message_type())
           )

    assert Enum.any?(targeted, &(get_in(&1, ["metadata", "message_type"]) == "task_command"))
  end

  test "Router switches a plain sandbox Task model + reasoning_effort by passing model alone",
       ctx do
    {task_id, _worker} =
      start_task(ctx, "plain-sandbox-update", nil, %{"runs_on" => %{"kind" => "sandbox"}})

    device = SalixStore.CodingSandboxes.device_id(task_id)
    Stations.answer(:sessions, %{device => "ember:c-1"})
    Stations.answer(:invite, {:ok, "ember:c-2"})

    model = %{
      "kind" => "runtime",
      "provider" => "claude",
      "model" => "claude-opus-5-5",
      "reasoning_effort" => "xhigh"
    }

    assert {:ok,
            %{
              "runs_on" => %{"kind" => "sandbox", "device_id" => ^device},
              "model" => ^model,
              "updated" => true
            }} = call_update(ctx.router_id, %{"conversation_id" => task_id, "model" => model})

    assert [
             {:invite,
              %{
                device_id: ^device,
                start: %{"runtime" => "claude", "model" => "claude-opus-5-5", "effort" => "xhigh"},
                replace: true
              }},
             {:moved, %{to: %{device_id: ^device, session: "ember:c-2"}}}
           ] = Stations.asked()

    # If a failed plain sandbox is stopped, the refusal tells the Router to set status=active first.
    assert {:ok, %{"status" => "failed"}} =
             ConversationServer.update_group_conversation(ctx.group_id, task_id, %{
               "status" => "failed",
               router_agent_id: ctx.router_id
             })

    Stations.answer(:sessions, %{device => "ember:c-2"})
    Stations.answer(:invite, {:error, :device_offline})

    assert {:error, msg} =
             call_update(ctx.router_id, %{
               "conversation_id" => task_id,
               "model" => %{"kind" => "runtime", "provider" => "codex"}
             })

    assert msg =~ "status=active"
    assert msg =~ "start the sandbox"
  end

  test "Router resets a Task to its place default model with model: nil or runs_on alone", ctx do
    default_model = %{"kind" => "catalog", "model" => "gpt-5.4"}

    {:ok, _group} =
      SalixStore.CasRecord.update(Keys.ctl_group(ctx.group_id), fn group ->
        Map.put(group, "default_task_model", default_model)
      end)

    {task_id, _worker} = start_task(ctx, "reset-default", nil)

    assert {:ok,
            %{"runs_on" => %{"kind" => "salix"}, "model" => ^default_model, "updated" => true}} =
             call_update(ctx.router_id, %{"conversation_id" => task_id, "model" => nil})

    settle()

    place = %{"kind" => "station", "device_id" => "dev-b"}

    assert {:ok, %{"runs_on" => ^place, "model" => nil, "updated" => true}} =
             call_update(ctx.router_id, %{"conversation_id" => task_id, "runs_on" => place})

    assert [
             {:invite, %{device_id: "dev-b", replace: false}},
             {:moved, %{to: %{device_id: "dev-b"}}}
           ] =
             Stations.asked()
  end

  test "refuses coding Tasks with repo, completed/cancelled/archived Tasks, mid-turn Salix Worker, unauthorized callers, and mixed params",
       ctx do
    {coding_id, _} =
      start_task(ctx, "coding-refused", nil, %{
        "runs_on" => %{"kind" => "sandbox"},
        "repo" => %{"owner" => "acme", "name" => "repo"}
      })

    assert {:error, "a coding Task runs on its own sandbox" <> _} =
             call_update(ctx.router_id, %{
               "conversation_id" => coding_id,
               "model" => %{"kind" => "runtime", "provider" => "claude"}
             })

    {task_id, _} = start_task(ctx, "guards", nil)

    # Non-participant router refused.
    assert {:error, "current Agent is not a Conversation participant"} =
             call_update(ctx.other_router_id, %{"conversation_id" => task_id, "model" => @catalog})

    # Worker role refused.
    assert {:error, _} =
             call_update(ctx.worker_id, %{"conversation_id" => task_id, "model" => @catalog})

    # Mixed keys refused.
    assert {:error, "im_api.internal.task.update accepts only conversation_id, runs_on, model"} =
             call_update(ctx.router_id, %{
               "conversation_id" => task_id,
               "model" => @catalog,
               "command" => "cannot mix"
             })

    # Explicit runs_on: default or nil refused.
    assert {:error, "runs_on must be" <> _} =
             call_update(ctx.router_id, %{
               "conversation_id" => task_id,
               "runs_on" => %{"kind" => "default"}
             })

    assert {:error, "runs_on must be" <> _} =
             call_update(ctx.router_id, %{
               "conversation_id" => task_id,
               "runs_on" => nil,
               "model" => @catalog
             })

    # Invalid model type refused.
    assert {:error, "model must be a Model Choice object or null"} =
             call_update(ctx.router_id, %{
               "conversation_id" => task_id,
               "model" => "claude-opus-5-5"
             })

    # Mid-turn inside-Salix Worker refused with clear message.
    SystemsRuntime.put_env(:salix_im, :session_activity_mod, BusyWorker)

    assert {:error,
            "the Task's model is in the middle of a turn; retry this switch once it ends instead of creating a replacement Task"} =
             call_update(ctx.router_id, %{"conversation_id" => task_id, "model" => @catalog})

    SystemsRuntime.put_env(:salix_im, :session_activity_mod, SalixIM.TestSupport.SessionActivity)

    # Cancelled Task refused.
    assert {:ok, %{"status" => "cancelled"}} =
             ConversationServer.update_group_conversation(ctx.group_id, task_id, %{
               "status" => "cancelled",
               router_agent_id: ctx.router_id
             })

    assert {:error, "cannot switch model or place on a cancelled Task" <> _} =
             call_update(ctx.router_id, %{"conversation_id" => task_id, "model" => @catalog})

    # Archived Task refused.
    assert {:ok, %{"archived_count" => 1}} =
             Provider.call_api(ctx.router_id, "internal", "internal.task.archive", %{
               "connect_id" => "internal",
               "params" => %{"conversation_ids" => [task_id]}
             })

    assert {:error, "cannot switch model or place on an archived Task" <> _} =
             call_update(ctx.router_id, %{"conversation_id" => task_id, "model" => @catalog})

    # Collaborative Task refused.
    {collab_id, _} = start_task(ctx, "collab-refused", nil)

    assert {:ok, _} =
             ConversationServer.update_group_conversation(ctx.group_id, collab_id, %{
               "metadata" => %{"collaboration" => %{"host_user_id" => "usr_ann"}}
             })

    assert {:error, "This is a Task together" <> _} =
             call_update(ctx.router_id, %{"conversation_id" => collab_id, "model" => @catalog})
  end

  test "ComputerChoice gates moving to a different computer but allows switching models on the same computer",
       ctx do
    Product.set_computers([
      %{"device_id" => "dev-mac", "name" => "Office Mac", "os" => "darwin"},
      %{"device_id" => "dev-linux", "name" => "Build Box", "os" => "linux"}
    ])

    {task_id, _} = start_task(ctx, "same-computer-switch", %{"device_id" => "dev-mac"})
    Stations.answer(:sessions, %{"dev-mac" => "ember:c-1"})
    Stations.answer(:invite, {:ok, "ember:c-2"})

    {:ok, %{"participant_id" => user_pid}} =
      ConversationServer.ensure_group_conversation_user_participant(ctx.group_id, task_id, %{
        "actor_type" => "user",
        "user_id" => "usr_ann",
        "role_label" => "member",
        "state" => "active"
      })

    {:ok, %{"message_id" => user_msg_id}} =
      ConversationServer.append_group_conversation_message(ctx.group_id, task_id, %{
        "kind" => "message",
        "actor_type" => "user",
        "participant_id" => user_pid,
        "user_id" => "usr_ann",
        "content" => "Switch to Claude please"
      })

    origin = %{
      "provider" => "internal",
      "conversation_id" => task_id,
      "message_id" => user_msg_id
    }

    tool_context = %{
      "acting" =>
        SalixStore.ActingPerson.encode(
          {:person, origin, "groupconv:#{task_id}:#{user_msg_id}:#{user_pid}"}
        )
    }

    # Staying on dev-mac (model switch alone): succeeds without asking which computer.
    assert {:ok, %{"runs_on" => %{"kind" => "station", "device_id" => "dev-mac"}}} =
             call_update(
               ctx.router_id,
               %{
                 "conversation_id" => task_id,
                 "model" => %{"kind" => "runtime", "provider" => "claude"}
               },
               tool_context
             )

    # Moving to dev-linux when the person never chose dev-linux: refused by ComputerChoice.
    assert {:error, reason} =
             call_update(
               ctx.router_id,
               %{
                 "conversation_id" => task_id,
                 "runs_on" => %{"kind" => "station", "device_id" => "dev-linux"},
                 "model" => %{"kind" => "runtime", "provider" => "codex"}
               },
               tool_context
             )

    assert reason =~ "Office Mac"
    assert reason =~ "Build Box"
  end

  defp call_update(agent_id, params, tool_context \\ %{}) do
    Provider.call_api(agent_id, "internal", "internal.task.update", %{
      "connect_id" => "internal",
      "params" => params,
      "tool_context" => tool_context
    })
  end

  defp start_task(ctx, request_id, station, extra \\ %{}) do
    command = "Optimize the UI."

    attrs =
      %{
        "content" => command,
        "client_request_id" => request_id,
        "schedule" => %{"schedule_id" => nil, "command" => command},
        "initial_message_attrs" => %{
          "kind" => "message",
          "actor_type" => "agent",
          "agent_id" => ctx.router_id,
          "content" => command,
          "metadata" => %{"message_type" => "task_command"},
          "client_request_id" => "delegate-" <> request_id
        }
      }
      |> then(fn attrs ->
        if station,
          do: Map.put(attrs, "runs_on", Map.put(station, "kind", "station")),
          else: attrs
      end)
      |> Map.merge(extra)

    assert {:ok, conversation_id} =
             ConversationServer.reserve_task_conversation_id(
               ctx.group_id,
               ctx.router_id,
               ctx.worker_id,
               attrs
             )

    assert {:ok, %{"conversation_id" => ^conversation_id}} =
             TaskConversationInput.create_with_id(
               ctx.group_id,
               conversation_id,
               ctx.router_id,
               ctx.worker_id,
               attrs
             )

    settle()
    Stations.answer(:asked, [])
    {conversation_id, worker(ctx, conversation_id)}
  end

  defp worker(ctx, conversation_id) do
    assert {:ok, %{"participants" => participants}} =
             Conversations.list_group_conversation_participants(ctx.group_id, conversation_id)

    Enum.find(participants, &(&1["agent_id"] == ctx.worker_id))
  end

  defp switched_notices(ctx, conversation_id) do
    assert {:ok, messages} =
             Conversations.list_group_conversation_messages(ctx.group_id, conversation_id,
               limit: 20
             )

    Enum.filter(messages, &(get_in(&1, ["metadata", "message_type"]) == TaskRun.message_type()))
  end
end
