defmodule SalixWeb.StationTasksTest do
  @moduledoc """
  Salix as the Station a Task is kept on (`SalixWeb.StationTasks`), as between
  any two stations (`systems/station/docs/tasks.md`): the station is invited
  before the Task is made and answers at once; it is given every Message after
  what it had, however long that takes; it writes into the Task as the Worker,
  and only from its own device. The Task is a fake holding what the
  Conversation would; the station answers as the test says.
  """
  use SystemsClock.Case, async: false
  use SalixAgent.TestSupport.Settle, scope: ["Elixir.SalixWeb", "Elixir.SalixEnv"]

  import SystemsRuntime.Test, only: [capture_log: 1]

  alias SalixEnv.Registry
  alias SalixStore.Compute, as: GroupCompute
  alias SalixStore.StationTaskSessions
  alias SalixWeb.Migrations.StationTaskStarts
  alias SalixWeb.StationTasks

  defmodule FakeTask do
    @moduledoc false
    use Agent

    def start_link(state), do: SystemsRuntime.Agent.start_link(fn -> state end, name: __MODULE__)

    def messages, do: SystemsRuntime.Agent.get(__MODULE__, & &1.messages)

    def add(message) do
      message = Map.put_new(message, "kind", "message")

      SystemsRuntime.Agent.update(
        __MODULE__,
        &%{&1 | messages: &1.messages ++ [Map.put(message, "seq", length(&1.messages) + 1)]}
      )
    end

    def append(group_id, _conversation_id, _agent_id, attrs) do
      SystemsRuntime.Agent.get_and_update(__MODULE__, fn state ->
        case Enum.find(state.messages, &(&1["client_request_id"] == attrs["client_request_id"])) do
          nil ->
            message =
              attrs
              |> Map.put("seq", length(state.messages) + 1)
              |> Map.put("_group_id", group_id)

            {{:ok, Map.put(message, "inserted", true)},
             %{state | messages: state.messages ++ [message]}}

          message ->
            {{:ok, Map.put(message, "inserted", false)}, state}
        end
      end)
    end

    def messages_after(_group_id, _conversation_id, after_seq, limit),
      do: {:ok, messages() |> Enum.filter(&(&1["seq"] > after_seq)) |> Enum.take(limit)}

    # The turns that ended, by the Message that ended each.
    def turn_ended(_group_id, _conversation_id, seq) do
      SystemsRuntime.Agent.update(
        __MODULE__,
        &Map.update(&1, :turns, [seq], fn t -> t ++ [seq] end)
      )

      {:ok, "active"}
    end

    def turns, do: SystemsRuntime.Agent.get(__MODULE__, &Map.get(&1, :turns, []))

    # The Task's record, as the test sets it (`put_task/1`).
    def task(_group_id, conversation_id) do
      case SystemsRuntime.Agent.get(__MODULE__, &Map.get(&1, :task)) do
        nil -> {:error, :not_found}
        {:error, _reason} = error -> error
        task -> {:ok, Map.put(task, "conversation_id", conversation_id)}
      end
    end

    def put_task(task), do: SystemsRuntime.Agent.update(__MODULE__, &Map.put(&1, :task, task))

    def participants(_group_id, _conversation_id),
      do: {:ok, SystemsRuntime.Agent.get(__MODULE__, & &1.participants)}

    def message(group_id, _conversation_id, message_id) do
      SystemsRuntime.Agent.update(__MODULE__, &Map.put(&1, :last_message_group_id, group_id))

      case Enum.find(messages(), &(&1["message_id"] == message_id)) do
        nil -> {:error, :not_found}
        message -> {:ok, message}
      end
    end

    def last_message_group_id,
      do: SystemsRuntime.Agent.get(__MODULE__, &Map.get(&1, :last_message_group_id))

    # A blob's bytes are the test's `blob/1`, kept by its uuid.
    def blob(%{"uuid" => uuid}, bytes),
      do:
        SystemsRuntime.Agent.update(
          __MODULE__,
          &Map.update(&1, :blobs, %{uuid => bytes}, fn b -> Map.put(b, uuid, bytes) end)
        )

    # A file a station posts: its bytes kept as a blob, and placed in the Worker's VFS.
    def blob_init(agent_id), do: %{agent_id: agent_id, bytes: ""}
    def blob_step(state, chunk), do: {:ok, %{state | bytes: state.bytes <> chunk}}

    # A ref as `SalixStore.Blob` gives it: atom keys, a 32-hex uuid, the bytes' sha256.
    def blob_finish(state) do
      hash = SalixStore.Crypto.hex(state.bytes)

      ref = %{
        kind: "blob",
        uuid: binary_part(hash, 0, 32),
        size: byte_size(state.bytes),
        hash: hash
      }

      blob(%{"uuid" => ref.uuid}, state.bytes)
      {:ok, ref}
    end

    def blob_abort(state),
      do:
        SystemsRuntime.Agent.update(
          __MODULE__,
          &Map.update(&1, :aborted, [state], fn a -> a ++ [state] end)
        )

    def place(agent_id, path, %{uuid: uuid}),
      do:
        SystemsRuntime.Agent.update(
          __MODULE__,
          &Map.update(&1, :placed, %{path => {agent_id, uuid}}, fn p ->
            Map.put(p, path, {agent_id, uuid})
          end)
        )

    def placed, do: SystemsRuntime.Agent.get(__MODULE__, &Map.get(&1, :placed, %{}))
    def aborted, do: SystemsRuntime.Agent.get(__MODULE__, &Map.get(&1, :aborted, []))
    def bytes(uuid), do: SystemsRuntime.Agent.get(__MODULE__, &get_in(&1, [:blobs, uuid]))

    def read_part(_agent_id, %{"uuid" => uuid}, offset, length) do
      bytes = SystemsRuntime.Agent.get(__MODULE__, &get_in(&1, [:blobs, uuid]))

      {:ok,
       binary_part(
         bytes,
         min(offset, byte_size(bytes)),
         max(0, min(length, byte_size(bytes) - offset))
       )}
    end
  end

  defmodule Station do
    @moduledoc "The station on the other end: what it is asked, and how it answers (`answer/1`)."
    use Agent

    def start_link(_), do: SystemsRuntime.Agent.start_link(fn -> :ok end, name: __MODULE__)
    def answer(how), do: SystemsRuntime.Agent.update(__MODULE__, fn _ -> how end)

    def request(run_id, method, params, _opts) do
      # How it answers is set before the test hears it was asked: an answer the
      # test changes once it hears of a request is for the requests after it.
      how = SystemsRuntime.Agent.get(__MODULE__, & &1)

      SystemsRuntime.Proc.send(
        SystemsRuntime.fetch_env!(:salix_web, :station_tasks_test_pid),
        {:asked, run_id, method, params}
      )

      case {how, method} do
        # The files of the post it is making, as the test set them (by index).
        {_how, "task.posted_file"} ->
          files = SystemsRuntime.get_env(:salix_web, :station_tasks_posted_files, %{})

          case files[params["index"]] do
            nil ->
              {:ok, %{"missing" => "no longer on its station"}}

            bytes ->
              offset = params["offset"]
              part = binary_part(bytes, offset, min(256 * 1024, byte_size(bytes) - offset))
              {:ok, %{"offset" => offset, "data" => Base.encode64(part)}}
          end

        # It lost the Task: it knows nothing of it until invited again.
        {:lost, "task.put"} ->
          {:ok, %{"unknown" => true, "gone" => true}}

        {:lost, "task.invite"} ->
          SystemsRuntime.Agent.update(__MODULE__, fn _ -> :ok end)
          {:ok, %{"session" => "ember:c-2"}}

        {:ok, "task.invite"} ->
          {:ok, %{"session" => "ember:c-1"}}

        {:ok, "task.put"} ->
          {:ok, %{"through" => params["through"]}}

        {:ok, "task.leave"} ->
          {:ok, %{}}

        {:gone, "task.put"} ->
          {:ok, %{"gone" => true}}

        {:ok, "task.status"} ->
          {:ok,
           %{
             "state" => "cannot_start",
             "pending" => 2,
             "for_ms" => 12_000,
             "last_failure" => String.duplicate("x", 300)
           }}

        {{:status, payload}, "task.status"} ->
          {:ok, payload}

        # A station from before task.status.
        {:old, "task.status"} ->
          {:error, "unsupported task method: task.status"}

        {:old, "task.put"} ->
          {:ok, %{"through" => params["through"]}}

        {:refuse, _} ->
          {:error, "no profile runs gpt-5.4-mini"}

        {:silent, _} ->
          {:error, :timeout}
      end
    end
  end

  defmodule Links do
    @moduledoc "Where the product opens the test's Task (`SalixWeb.TaskLinks`); no other Task has links."
    @behaviour SalixWeb.TaskLinks

    @impl true
    def links(group, "cnv_task"),
      do: %{
        "web" => "https://app.example/#/tasks/ws_1/#{group}/cnv_task",
        "app" => "comma://task?workspace=ws_1&group=#{group}&task=cnv_task"
      }

    def links(_group, _task), do: nil
  end

  defmodule Billing do
    @moduledoc "What a wake of a Cloudflare Cloud VM asks billing: each time it is asked, and its answer (`answer/1`)."
    @behaviour SalixWeb.VMAuthorization
    use Agent

    def start_link(_), do: SystemsRuntime.Agent.start_link(fn -> :ok end, name: __MODULE__)
    def answer(how), do: SystemsRuntime.Agent.update(__MODULE__, fn _ -> how end)

    @impl true
    def authorize_vm(%{group_id: group}) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.fetch_env!(:salix_web, :station_tasks_test_pid),
        {:billing_asked, group}
      )

      SystemsRuntime.Agent.get(__MODULE__, & &1)
    end
  end

  setup do
    {:ok, tenant} = Salix.Control.Tenants.create(%{"name" => "Station tasks"})
    {:ok, group} = Salix.Control.Groups.create(%{"name" => "Station tasks"}, tenant["tenant_id"])

    {:ok, worker} =
      SalixAgent.Control.create(
        %{"group_id" => group["group_id"], "name" => "Worker", "role" => "worker"},
        tenant["tenant_id"]
      )

    device_id = "device-#{SystemsRuntime.Proc.unique_integer([:positive])}"

    start_supervised!(
      {FakeTask,
       %{
         participants: [
           %{
             "participant_id" => "ptp_worker",
             "actor_type" => "agent",
             "agent_id" => worker["agent_id"],
             "role_label" => "worker",
             "state" => "active",
             "notification_filter" => %{"messages" => "none", "statuses" => "none"}
           }
         ],
         messages: [
           %{
             "seq" => 1,
             "actor_type" => "agent",
             "agent_id" => "agt_router",
             "content" => "build it",
             "created_at" => 1
           },
           %{
             "seq" => 2,
             "actor_type" => "user",
             "user_id" => "usr_ann",
             "content" => [%{"type" => "text", "text" => "and test it"}],
             "created_at" => 2
           }
         ]
       }}
    )

    start_supervised!(Station)

    SystemsRuntime.put_env(:salix_web, :station_tasks,
      conversations: FakeTask,
      connector: Station
    )

    SystemsRuntime.put_env(:salix_web, :station_tasks_test_pid, SystemsRuntime.Proc.self())

    on_exit(fn ->
      SystemsRuntime.delete_env(:salix_web, :station_tasks)
      SystemsRuntime.delete_env(:salix_web, :station_tasks_test_pid)
    end)

    view = %{tenant_id: tenant["tenant_id"], group_id: group["group_id"], device_id: device_id}

    row = %{
      tenant_id: tenant["tenant_id"],
      group_id: group["group_id"],
      conversation_id: "cnv_task",
      device_id: device_id,
      session: "ember:c-1",
      agent_id: worker["agent_id"]
    }

    {:ok, view: view, row: row, worker: worker}
  end

  test "a station is invited at once: its Session, or why not", context do
    invitation = %{
      tenant_id: context.view.tenant_id,
      group_id: context.view.group_id,
      conversation_id: "cnv_task",
      device_id: context.view.device_id,
      start: %{
        "requester" => "ann",
        "runtime" => "codex",
        "model" => "gpt-5.4-mini",
        "station" => "st_linux"
      }
    }

    assert {:error, :device_offline} = StationTasks.invite(invitation)
    refute_received {:asked, _, _, _}

    run_id = connect!(context.view)
    assert {:ok, "ember:c-1"} = StationTasks.invite(invitation)

    assert_received {:asked, ^run_id, "task.invite",
                     %{"task" => "cnv_task", "start" => wire_start}}

    assert wire_start["model"] == "gpt-5.4-mini"
    # A Monoid workspace's station goes to its relay station as named.
    assert wire_start["station"] == "st_linux"
    refute Map.has_key?(wire_start, "memory")

    Station.answer(:refuse)

    assert {:error, {:station_refused, "no profile runs gpt-5.4-mini"}} =
             StationTasks.invite(invitation)
  end

  test "inviting a CFT still.fail station attaches comma-managed memory snapshot without episodes",
       context do
    {:ok, router} =
      SalixAgent.Control.create(
        %{"group_id" => context.view.group_id, "name" => "Router", "role" => "router"},
        context.view.tenant_id
      )

    {:ok, _} =
      Salix.Control.Groups.update(context.view.group_id, %{
        "router_agent_id" => router["agent_id"]
      })

    router_agent_id = router["agent_id"]

    {:ok, user_event} =
      SalixAgent.AgentWorkspace.prepare_write(
        router_agent_id,
        "/memory/semantic/user.md",
        "Team likes concise Chinese updates."
      )

    {:ok, episode_event} =
      SalixAgent.AgentWorkspace.prepare_write(
        router_agent_id,
        "/memory/episodes/2026-11-28.md",
        "Daily episode should not be forwarded."
      )

    {:ok, _} =
      SalixAgent.AgentActor.commit_workspace_operation(
        router_agent_id,
        "invite-mem-test:#{SystemsRuntime.Proc.unique_integer([:positive])}",
        %{"ok" => true},
        [user_event, episode_event],
        actor_type: "system"
      )

    sf_device = "sf-dev-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    sf_view = %{context.view | device_id: sf_device}

    run_id =
      connect!(sf_view, %{
        "device_kind" => "stillfail",
        "product" => "cft",
        "capabilities" => %{"execution_boundary" => "stillfail-connect"}
      })

    invitation = %{
      tenant_id: sf_view.tenant_id,
      group_id: sf_view.group_id,
      conversation_id: "cnv_task",
      device_id: sf_device,
      start: %{"requester" => "ann"}
    }

    assert {:ok, "ember:c-1"} = StationTasks.invite(invitation)

    assert_received {:asked, ^run_id, "task.invite",
                     %{
                       "task" => "cnv_task",
                       "start" => %{
                         "memory" => %{
                           "mode" => "comma",
                           "content" => memory_content
                         }
                       }
                     }}

    assert memory_content =~ "### /memory/semantic/user.md"
    assert memory_content =~ "Team likes concise Chinese updates."
    refute memory_content =~ "/memory/episodes/"
    refute memory_content =~ "Daily episode should not be forwarded."
  end

  test "inviting a personal Comma still.fail station omits start.memory on the wire", context do
    {:ok, router} =
      SalixAgent.Control.create(
        %{"group_id" => context.view.group_id, "name" => "Router", "role" => "router"},
        context.view.tenant_id
      )

    {:ok, _} =
      Salix.Control.Groups.update(context.view.group_id, %{
        "router_agent_id" => router["agent_id"]
      })

    router_agent_id = router["agent_id"]

    {:ok, event} =
      SalixAgent.AgentWorkspace.prepare_write(
        router_agent_id,
        "/memory/semantic/user.md",
        "Private personal preference."
      )

    {:ok, _} =
      SalixAgent.AgentActor.commit_workspace_operation(
        router_agent_id,
        "invite-personal-mem-test:#{SystemsRuntime.Proc.unique_integer([:positive])}",
        %{"ok" => true},
        [event],
        actor_type: "system"
      )

    sf_device = "sf-personal-dev-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    sf_view = %{context.view | device_id: sf_device}

    run_id =
      connect!(sf_view, %{
        "device_kind" => "stillfail",
        "owner_user_id" => "usr_ann",
        "workspace_id" => "ws_ann",
        "capabilities" => %{"execution_boundary" => "stillfail-connect"}
      })

    invitation = %{
      tenant_id: sf_view.tenant_id,
      group_id: sf_view.group_id,
      conversation_id: "cnv_task_personal",
      device_id: sf_device,
      start: %{"requester" => "ann"}
    }

    assert {:ok, "ember:c-1"} = StationTasks.invite(invitation)

    assert_received {:asked, ^run_id, "task.invite",
                     %{"task" => "cnv_task_personal", "start" => wire_start}}

    refute Map.has_key?(wire_start, "memory")
  end

  test "inviting a CFT still.fail station with empty router memory omits start.memory on the wire",
       context do
    sf_device = "sf-empty-dev-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    sf_view = %{context.view | device_id: sf_device}

    run_id =
      connect!(sf_view, %{
        "device_kind" => "stillfail",
        "product" => "cft",
        "capabilities" => %{"execution_boundary" => "stillfail-connect"}
      })

    invitation = %{
      tenant_id: sf_view.tenant_id,
      group_id: sf_view.group_id,
      conversation_id: "cnv_task_empty_mem",
      device_id: sf_device,
      start: %{"requester" => "ann"}
    }

    assert {:ok, "ember:c-1"} = StationTasks.invite(invitation)

    assert_received {:asked, ^run_id, "task.invite",
                     %{"task" => "cnv_task_empty_mem", "start" => wire_start}}

    refute Map.has_key?(wire_start, "memory")
  end

  test "a station taking part is given the Task from its start, then each Message added",
       context do
    run_id = connect!(context.view)
    assert :ok = StationTasks.joined(context.row)

    settle_receive(
      {:asked, ^run_id, "task.put",
       %{"task" => "cnv_task", "messages" => [first, second], "through" => 2}}
    )

    assert first["author"] == %{"kind" => "agent", "id" => "agt_router"}

    assert {second["author"], second["text"]} ==
             {%{"kind" => "person", "id" => "usr_ann"}, "and test it"}

    assert_sent(context.row, 2)

    FakeTask.add(%{
      "actor_type" => "user",
      "user_id" => "usr_ann",
      "content" => "ship it",
      "created_at" => 3
    })

    StationTasks.appended(context.row.group_id, "cnv_task")

    settle_receive(
      {:asked, ^run_id, "task.put", %{"messages" => [%{"text" => "ship it"}], "through" => 3}}
    )

    assert_sent(context.row, 3)
  end

  test "a Task made from a Task request tells its station's Worker, with each person's Message, whose request it is and where the reply goes",
       context do
    FakeTask.put_task(%{
      "kind" => "agent_task",
      "metadata" => %{
        "task_request" => %{"id" => "trq_1", "sender_name" => "Lin", "own_request" => false}
      }
    })

    run_id = connect!(context.view)
    assert :ok = StationTasks.joined(context.row)

    settle_receive(
      {:asked, ^run_id, "task.put", %{"messages" => [router, person], "through" => 2}}
    )

    # Only the person's Message carries it, never another Agent's.
    assert router["text"] == "build it"
    assert "and test it\n\n" <> other = person["text"]

    # Each later person's Message carries it as the Task's request says now.
    told = fn request ->
      FakeTask.put_task(%{"kind" => "agent_task", "metadata" => %{"task_request" => request}})
      seq = length(FakeTask.messages()) + 1

      FakeTask.add(%{
        "actor_type" => "user",
        "user_id" => "usr_ann",
        "content" => "more #{seq}",
        "created_at" => seq
      })

      StationTasks.appended(context.row.group_id, "cnv_task")

      settle_receive(
        {:asked, ^run_id, "task.put", %{"messages" => [%{"text" => text}], "through" => ^seq}}
      )

      words = "more #{seq}\n\n"
      assert String.starts_with?(text, words)
      String.replace_prefix(text, words, "")
    end

    own = told.(%{"id" => "trq_2", "own_request" => true, "cft_personal" => false})
    cft = told.(%{"id" => "trq_3", "own_request" => true, "cft_personal" => true})

    # A Task accepted before its request said where the reply goes.
    before = told.(%{"id" => "trq_4", "sender_name" => "Lin"})

    assert Enum.all?([other, own, cft, before], &(String.trim(&1) != ""))
    assert length(Enum.uniq([other, own, cft, before])) == 4
    assert other =~ "Lin"
    assert before =~ "Lin"
    refute own =~ "Lin"
  end

  test "a Task of no Task request gives its station's Worker the person's words alone",
       context do
    FakeTask.put_task(%{"kind" => "agent_task", "metadata" => %{}})
    run_id = connect!(context.view)
    assert :ok = StationTasks.joined(context.row)

    settle_receive(
      {:asked, ^run_id, "task.put", %{"messages" => [_, %{"text" => "and test it"}]}}
    )
  end

  test "a transient Task read error blocks task.put and does not advance sent", context do
    FakeTask.put_task({:error, :timeout})
    run_id = connect!(context.view)

    assert :ok = StationTasks.joined(context.row)
    settle_after(500)
    refute_received {:asked, ^run_id, "task.put", _}

    assert {:ok, [%{sent: 0}]} =
             StationTaskSessions.of_task(context.row.group_id, context.row.conversation_id)

    # Once the read recovers, the retry delivers the same messages with the request guidance.
    FakeTask.put_task(%{
      "kind" => "agent_task",
      "metadata" => %{
        "task_request" => %{"id" => "trq_retry", "sender_name" => "Lin", "own_request" => false}
      }
    })

    settle_after(2_500)

    settle_receive(
      {:asked, ^run_id, "task.put", %{"messages" => [_router, person], "through" => 2}}
    )

    assert "and test it\n\n" <> guidance = person["text"]
    assert String.trim(guidance) != ""
    assert guidance =~ "Lin"
  end

  test "a station is given where the Task opens, with its invite and each put, once the product has links",
       context do
    invitation = %{
      tenant_id: context.view.tenant_id,
      group_id: context.view.group_id,
      conversation_id: "cnv_task",
      device_id: context.view.device_id,
      start: %{"requester" => "ann"}
    }

    run_id = connect!(context.view)

    # Without the product's port, no links.
    assert {:ok, "ember:c-1"} = StationTasks.invite(invitation)
    assert_received {:asked, ^run_id, "task.invite", invite}
    refute Map.has_key?(invite, "links")

    SystemsRuntime.put_env(:salix_web, :task_links, Links)
    on_exit(fn -> SystemsRuntime.delete_env(:salix_web, :task_links) end)
    links = Links.links(context.view.group_id, "cnv_task")

    assert {:ok, "ember:c-1"} = StationTasks.invite(invitation)
    assert_received {:asked, ^run_id, "task.invite", %{"links" => ^links}}

    assert :ok = StationTasks.joined(context.row)
    settle_receive({:asked, ^run_id, "task.put", %{"through" => 2, "links" => ^links}})

    # A Task the product has no links for is given none.
    assert {:ok, "ember:c-1"} = StationTasks.invite(%{invitation | conversation_id: "cnv_other"})
    assert_received {:asked, ^run_id, "task.invite", %{"task" => "cnv_other"} = other}
    refute Map.has_key?(other, "links")
  end

  test "where the station stands, for the Task's stall watch", context do
    group = context.row.group_id
    assert :not_station = StationTasks.standing(group, "cnv_task")

    assert :ok = StationTasks.joined(context.row)

    # Not connected: it was given nothing yet.
    assert {:ok, %{place: :device, connected?: false, sent: 0, vm_status: nil}} =
             StationTasks.standing(group, "cnv_task")

    run_id = connect!(context.view)
    assert {:ok, %{}} = StationTasks.hello(context.view, %{})
    settle_receive({:asked, ^run_id, "task.put", %{"through" => 2}})
    assert_sent(context.row, 2)

    assert {:ok, %{place: :device, connected?: true, sent: 2, vm_status: nil}} =
             StationTasks.standing(group, "cnv_task")
  end

  test "where the station's Session stands, asked of the station; unknown when it cannot say",
       context do
    group = context.row.group_id
    assert :unknown = StationTasks.session_status(group, "cnv_task")

    assert :ok = StationTasks.joined(context.row)
    # Not connected: not asked.
    assert :unknown = StationTasks.session_status(group, "cnv_task")
    refute_received {:asked, _, "task.status", _}

    run_id = connect!(context.view)

    assert {:ok, %{state: :cannot_start, pending: 2, for_ms: 12_000, last_failure: why}} =
             StationTasks.session_status(group, "cnv_task")

    assert String.length(why) == 200

    settle_receive(
      {:asked, ^run_id, "task.status", %{"task" => "cnv_task", "session" => "ember:c-1"}}
    )

    # A station from before task.status, and one that does not answer in time.
    Station.answer(:old)
    assert :unknown = StationTasks.session_status(group, "cnv_task")
    Station.answer(:silent)
    assert :unknown = StationTasks.session_status(group, "cnv_task")
  end

  test "a station not connected is not asked again; once it says hello it is given what it missed",
       context do
    assert :ok = StationTasks.joined(context.row)

    FakeTask.add(%{
      "actor_type" => "user",
      "user_id" => "usr_ann",
      "content" => "said while away",
      "created_at" => 3
    })

    StationTasks.appended(context.row.group_id, "cnv_task")
    settle_refute_receive({:asked, _, _, _}, 300)

    run_id = connect!(context.view)
    assert {:ok, %{}} = StationTasks.hello(context.view, %{})

    settle_receive(
      {:asked, ^run_id, "task.put", %{"messages" => [_, _, %{"text" => "said while away"}]}}
    )

    assert_sent(context.row, 3)
  end

  test "a connected station that does not answer is given it again, backing off, until it has it",
       context do
    run_id = connect!(context.view)
    Station.answer(:silent)
    assert :ok = StationTasks.joined(context.row)
    settle_receive({:asked, ^run_id, "task.put", _})
    # Not before a second, then again; then not before two more.
    settle_refute_receive({:asked, _, _, _}, 999)
    settle_receive({:asked, ^run_id, "task.put", _})
    Station.answer(:ok)
    settle_refute_receive({:asked, _, _, _}, 1_999)
    settle_receive({:asked, ^run_id, "task.put", %{"through" => 2}})
    assert_sent(context.row, 2)
    settle_refute_receive({:asked, _, _, _}, 120_000)
  end

  test "a station whose Session is gone is given nothing more", context do
    run_id = connect!(context.view)
    Station.answer(:gone)
    assert :ok = StationTasks.joined(context.row)
    settle_receive({:asked, ^run_id, "task.put", _})

    settle_until(fn ->
      StationTaskSessions.of_task(context.row.group_id, "cnv_task") == {:ok, []}
    end)

    StationTasks.appended(context.row.group_id, "cnv_task")
    settle_refute_receive({:asked, _, _, _}, 300)
  end

  test "a station restored from before is given again what it lost", context do
    run_id = connect!(context.view)
    assert :ok = StationTasks.joined(context.row)
    settle_receive({:asked, ^run_id, "task.put", %{"through" => 2}})
    assert_sent(context.row, 2)

    # It has the Task only through the first Message now.
    hello = %{"tasks" => [%{"task" => "cnv_task", "fetched" => 1}]}
    assert {:ok, %{}} = StationTasks.hello(context.view, hello)

    settle_receive(
      {:asked, ^run_id, "task.put",
       %{"messages" => [%{"seq" => 2, "text" => "and test it"}], "through" => 2}}
    )

    assert_sent(context.row, 2)
  end

  test "a station that lost the Task is invited again as it was first, and given it from its start",
       context do
    start = %{"requester" => "worker@agents.salix", "runtime" => "codex", "model" => "gpt-5.4"}
    run_id = connect!(context.view)
    assert :ok = StationTasks.joined(Map.put(context.row, :start, start))
    settle_receive({:asked, ^run_id, "task.put", %{"through" => 2}})
    # The giver keeps what the station took only after the test hears it was
    # asked: a hello before that would be overtaken by it, and given nothing.
    assert_sent(context.row, 2)

    # It lost everything: its hello names no Task.
    Station.answer(:lost)
    assert {:ok, %{}} = StationTasks.hello(context.view, %{"tasks" => []})
    settle_receive({:asked, ^run_id, "task.put", %{"through" => 2}})

    settle_receive(
      {:asked, ^run_id, "task.invite", %{"task" => "cnv_task", "start" => ^start} = invite}
    )

    # None of its Sessions had answered: the invite says nothing of it.
    refute Map.has_key?(invite, "answered")
    settle_receive({:asked, ^run_id, "task.put", %{"messages" => [_, _], "through" => 2}})

    # Its new Session takes the old one's place, still taking part.
    settle_until(fn ->
      case StationTaskSessions.of_task(context.row.group_id, "cnv_task") do
        {:ok, [%{session: "ember:c-2", sent: 2, start: saved}]} when is_map(saved) ->
          Map.delete(saved, "connector_run_id") == start and
            saved["connector_run_id"] == run_id

        _ ->
          false
      end
    end)
  end

  test "a station that lost a Task it had answered in is given its answer as its own, and writes no second one",
       context do
    run_id = connect!(context.view)
    assert :ok = StationTasks.joined(context.row)
    settle_receive({:asked, ^run_id, "task.put", %{"through" => 2}})
    # A post that ends a turn answers what Salix had kept as given by then:
    # the station is asked before its answer is kept, and the giver, still
    # running, would give the post itself. It posts once the giving is done.
    assert_sent(context.row, 2)

    post = %{
      "task" => "cnv_task",
      "session" => "ember:c-1",
      "text" => "built and tested",
      "key" => "k1",
      "declared" => "all_done"
    }

    assert {:ok, %{"seq" => 3}} = StationTasks.post(context.view, post)
    StationTasks.appended(context.row.group_id, "cnv_task")
    settle_receive({:asked, ^run_id, "task.put", %{"through" => 3}})
    assert_sent(context.row, 3)

    # It lost everything: invited again, its new Session is given the Task from
    # its start, and the loss is counted by the kind of station.
    handler = "lost-thread-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    pid = SystemsRuntime.Proc.self()

    :ok =
      :telemetry.attach(
        handler,
        [:salix_web, :station_task, :lost_thread],
        fn _event, _measurements, metadata, pid ->
          SystemsRuntime.Proc.send(pid, {:lost_thread, metadata})
        end,
        pid
      )

    on_exit(fn -> :telemetry.detach(handler) end)
    Station.answer(:lost)
    assert {:ok, %{}} = StationTasks.hello(context.view, %{"tasks" => []})
    settle_receive({:asked, ^run_id, "task.put", %{"through" => 3}})
    settle_receive({:lost_thread, %{kind: :device}})
    # The invite says through which Message its Session answered already (what
    # it had been given when the Session ended its turn), as each put does: the
    # station hands its new Session nothing through it (station
    # `test/tasks.test.ts`).
    settle_receive({:asked, ^run_id, "task.invite", %{"task" => "cnv_task", "answered" => 2}})

    settle_receive(
      {:asked, ^run_id, "task.put",
       %{"messages" => [asked, also, answer], "through" => 3, "answered" => 2}}
    )

    # What the Session it had before answered is given as this station's own,
    # with what it declared.
    refute Map.has_key?(asked["author"], "session")
    refute Map.has_key?(also["author"], "session")

    assert %{
             "seq" => 3,
             "author" => %{"kind" => "agent", "session" => "ember:c-1"},
             "declared" => "all_done"
           } = answer

    settle_until(fn ->
      match?(
        {:ok, [%{session: "ember:c-2", sent: 3}]},
        StationTaskSessions.of_task(context.row.group_id, "cnv_task")
      )
    end)

    # Nothing more is written into the Task: only the new Session writes in it.
    settle_refute_receive({:asked, _, _, _}, 300)
    assert length(FakeTask.messages()) == 3
    assert {:error, :not_taking_part} = StationTasks.post(context.view, %{post | "key" => "k2"})
  end

  test "a station restored from before an exchange it answered is given it again, told it was answered",
       context do
    run_id = connect!(context.view)
    assert :ok = StationTasks.joined(context.row)
    settle_receive({:asked, ^run_id, "task.put", %{"through" => 2} = first})
    # Nothing answered yet: the put says nothing of it.
    refute Map.has_key?(first, "answered")
    assert_sent(context.row, 2)

    post = %{"task" => "cnv_task", "session" => "ember:c-1", "text" => "built", "key" => "k1"}
    done = Map.put(post, "declared", "all_done")
    assert {:ok, %{"seq" => 3}} = StationTasks.post(context.view, done)
    FakeTask.add(%{"actor_type" => "user", "user_id" => "usr_ann", "content" => "follow up"})
    StationTasks.appended(context.row.group_id, "cnv_task")
    assert_sent(context.row, 4)
    # A post that ends no turn answers nothing.
    assert {:ok, %{"seq" => 5}} = StationTasks.post(context.view, %{post | "key" => "k2"})
    assert_answered(context.row, 2)
    assert {:ok, %{"seq" => 6}} = StationTasks.post(context.view, %{done | "key" => "k3"})
    # Answered through what it had been given, not through what it had not.
    assert_answered(context.row, 4)
    # The Task hears of each turn that ended, with the Message that ended it.
    assert FakeTask.turns() == [3, 6]
    StationTasks.appended(context.row.group_id, "cnv_task")
    assert_sent(context.row, 6)

    # The station comes back as it was before the follow-up: it has the Task
    # (no invite), through its first answer only.
    hello = %{"tasks" => [%{"task" => "cnv_task", "fetched" => 3}]}
    assert {:ok, %{}} = StationTasks.hello(context.view, hello)

    settle_receive(
      {:asked, ^run_id, "task.put",
       %{"messages" => [%{"seq" => 4}, %{"seq" => 5}, %{"seq" => 6}], "answered" => 4}}
    )

    assert_sent(context.row, 6)
    settle_refute_receive({:asked, _, "task.invite", _}, 300)
    assert length(FakeTask.messages()) == 6
  end

  test "a turn that ends before its Session was given a follow-up is no end of the work",
       context do
    run_id = connect!(context.view)
    assert :ok = StationTasks.joined(context.row)
    settle_receive({:asked, ^run_id, "task.put", %{"through" => 2}})
    assert_sent(context.row, 2)

    # The follow-up is in the Task; the station has not been given it yet.
    FakeTask.add(%{"actor_type" => "user", "user_id" => "usr_ann", "content" => "follow up"})

    done = %{
      "task" => "cnv_task",
      "session" => "ember:c-1",
      "text" => "built",
      "key" => "k1",
      "declared" => "all_done"
    }

    assert {:ok, %{"seq" => 4}} = StationTasks.post(context.view, done)
    assert FakeTask.turns() == []

    # Given it, the Session's next turn that ends answers it.
    StationTasks.appended(context.row.group_id, "cnv_task")
    assert_sent(context.row, 4)
    assert {:ok, %{"seq" => 5}} = StationTasks.post(context.view, %{done | "key" => "k2"})
    assert FakeTask.turns() == [5]
  end

  test "Sessions taking part from before `answered` was kept: the Task is read for it once, wherever its last answer is",
       context do
    run_id = connect!(context.view)
    assert :ok = StationTasks.joined(context.row)
    settle_receive({:asked, ^run_id, "task.put", %{"through" => 2}})

    post = %{"task" => "cnv_task", "session" => "ember:c-1", "text" => "built", "key" => "k1"}
    done = Map.put(post, "declared", "all_done")
    assert {:ok, %{"seq" => 3}} = StationTasks.post(context.view, done)

    for i <- 1..150 do
      FakeTask.add(%{"actor_type" => "user", "user_id" => "usr_ann", "content" => "more #{i}"})
    end

    StationTasks.appended(context.row.group_id, "cnv_task")
    assert_sent(context.row, 153)
    assert {:ok, %{"seq" => 154}} = StationTasks.post(context.view, %{done | "key" => "k2"})
    # A post that ends no turn is no answer; another device's is not this one's.
    assert {:ok, %{"seq" => 155}} = StationTasks.post(context.view, %{post | "key" => "k3"})

    FakeTask.add(%{
      "actor_type" => "agent",
      "agent_id" => context.worker["agent_id"],
      "content" => "done elsewhere",
      "metadata" => %{"device_id" => "device-other", "session" => "s", "declared" => "all_done"}
    })

    StationTasks.appended(context.row.group_id, "cnv_task")
    assert_sent(context.row, 156)
    SalixStore.Repo.query!("UPDATE station_task_sessions SET answered = NULL")

    # It lost the Task: what it answered is read from the Task (its last post
    # that ended a turn, past the first part read), told, and kept.
    Station.answer(:lost)
    assert {:ok, %{}} = StationTasks.hello(context.view, %{"tasks" => []})
    settle_receive({:asked, ^run_id, "task.invite", %{"answered" => 154}})
    settle_receive({:asked, ^run_id, "task.put", %{"through" => 100, "answered" => 154}})
    assert_sent(%{context.row | session: "ember:c-2"}, 156)
    assert_answered(context.row, 154)
  end

  test "a station invited before its start was kept is invited again as its Worker was bound when the start was kept",
       context do
    worker = bound_worker!(context, "codex")
    row = %{context.row | agent_id: worker}
    run_id = connect!(context.view)
    assert :ok = StationTasks.joined(row)
    settle_receive({:asked, ^run_id, "task.put", %{"through" => 2}})

    # The release keeps the start it would be invited again with now; the
    # Worker is bound elsewhere after that.
    assert {:ok, %{kept: kept}} = StationTaskStarts.run()
    assert kept >= 1
    start = %{"requester" => worker <> "@agents.salix", "title" => worker, "runtime" => "codex"}

    assert {:ok, %{result: :applied}} =
             SalixAgent.AgentControl.rebind_station_worker(
               worker,
               context.view.tenant_id,
               %{
                 "runs_on" => %{"kind" => "cloud_vm"},
                 "model" => %{"kind" => "runtime", "provider" => "claude"}
               },
               1
             )

    # It lost the Task; it learns of it with the next Message.
    Station.answer(:lost)

    FakeTask.add(%{
      "actor_type" => "user",
      "user_id" => "usr_ann",
      "content" => "after the loss",
      "created_at" => 3
    })

    StationTasks.appended(row.group_id, "cnv_task")
    settle_receive({:asked, ^run_id, "task.put", %{"through" => 3}})
    settle_receive({:asked, ^run_id, "task.invite", %{"start" => ^start}})
    settle_receive({:asked, ^run_id, "task.put", %{"messages" => [_, _, _], "through" => 3}})
    assert_sent(row, 3)
  end

  test "the release keeps a start once for each Session without one, a page at a time",
       context do
    # Only this test's Sessions: those earlier tests left are not counted.
    SalixStore.Repo.query!("DELETE FROM station_task_sessions")
    bound = bound_worker!(context, "codex")

    {:ok, gone} =
      SalixAgent.Control.create(
        %{"group_id" => context.view.group_id, "name" => "Gone", "role" => "worker"},
        context.view.tenant_id
      )

    gone = gone["agent_id"]
    :ok = SalixStore.S3.delete(SalixStore.Keys.ctl_agent(gone))
    kept = %{"requester" => "ann", "runtime" => "claude"}

    rows =
      for {device, agent, start} <- [
            {"device-a", bound, nil},
            {"device-b", gone, nil},
            {"device-c", context.worker["agent_id"], nil},
            {"device-d", bound, kept}
          ] do
        row = Map.merge(context.row, %{device_id: device, agent_id: agent, start: start})
        assert :ok = StationTaskSessions.join(row)
        row
      end

    # Three without a start, read two at a time.
    assert {:ok, %{kept: 3, pages: 2}} = StationTaskStarts.run(page: 2)

    starts =
      for row <- rows, into: %{} do
        {:ok, sessions} =
          StationTaskSessions.of_device(row.tenant_id, row.group_id, row.device_id)

        [%{start: start}] = sessions
        {row.device_id, start}
      end

    asks = fn agent -> %{"requester" => agent <> "@agents.salix", "title" => agent} end
    worker = context.worker["agent_id"]

    # As the Worker is bound; one no longer there, and one not bound, name no
    # runtime or model; a start kept already stays.
    assert starts == %{
             "device-a" => Map.put(asks.(bound), "runtime", "codex"),
             "device-b" => asks.(gone),
             "device-c" => asks.(worker),
             "device-d" => kept
           }

    # Run again, it finds nothing to keep.
    assert {:ok, %{kept: 0, pages: 0}} = StationTaskStarts.run(page: 2)
  end

  test "a hello from a station from before `tasks` gives from what it was given, as before",
       context do
    run_id = connect!(context.view)
    assert :ok = StationTasks.joined(context.row)
    settle_receive({:asked, ^run_id, "task.put", %{"through" => 2}})
    assert_sent(context.row, 2)
    assert {:ok, %{}} = StationTasks.hello(context.view, %{})
    settle_refute_receive({:asked, _, _, _}, 300)
  end

  test "the station's Session writes into the Task as the Worker, once per key; another device writes nothing",
       context do
    run_id = connect!(context.view)
    assert :ok = StationTasks.joined(context.row)
    settle_receive({:asked, ^run_id, "task.put", %{"through" => 2}})

    post = %{
      "task" => "cnv_task",
      "session" => "ember:c-1",
      "text" => "built",
      "key" => "k1",
      "declared" => "all_done"
    }

    assert {:ok, %{"seq" => 3}} = StationTasks.post(context.view, post)
    assert {:ok, %{"seq" => 3}} = StationTasks.post(context.view, post)

    assert %{
             "participant_id" => "ptp_worker",
             "metadata" => %{"session" => "ember:c-1", "declared" => "all_done"}
           } =
             List.last(FakeTask.messages())

    # Given back as its own Session's.
    StationTasks.appended(context.row.group_id, "cnv_task")
    settle_receive({:asked, ^run_id, "task.put", %{"messages" => [own]}})

    assert own["author"] == %{
             "kind" => "agent",
             "id" => context.worker["agent_id"],
             "session" => "ember:c-1"
           }

    other = %{context.view | device_id: "device-other"}
    assert {:error, :not_taking_part} = StationTasks.post(other, %{post | "key" => "k2"})

    assert {:error, :not_taking_part} =
             StationTasks.post(context.view, %{post | "session" => "ember:c-2", "key" => "k3"})

    assert length(FakeTask.messages()) == 3
  end

  defmodule Members do
    @moduledoc false
    def role(_tenant, _group, "usr_ann"), do: {:ok, "member"}
    def role(_tenant, _group, _user), do: :none
    def manager_role?(_role), do: false
    def read_only_role?(_role), do: false
    def workspace_name(_tenant, _group), do: :none
    def workspace_active?(_tenant, _group), do: :none
    def requester(_tenant, _group, _connect, _subject), do: :none

    def member(_tenant, _group, "usr_ann"),
      do: {:ok, %{"name" => "Ann", "email" => "ann@example.test"}}

    def member(_tenant, _group, _user), do: :none
  end

  test "a station is told who said each Message, by name and email where the Group's product knows them",
       context do
    prior = SystemsRuntime.get_env(:salix_store, :station_members)
    SystemsRuntime.put_env(:salix_store, :station_members, [Members])

    on_exit(fn ->
      if prior,
        do: SystemsRuntime.put_env(:salix_store, :station_members, prior),
        else: SystemsRuntime.delete_env(:salix_store, :station_members)
    end)

    run_id = connect!(context.view)
    assert :ok = StationTasks.joined(context.row)

    settle_receive(
      {:asked, ^run_id, "task.put", %{"task" => "cnv_task", "messages" => [first, second]}}
    )

    assert first["author"] == %{"kind" => "agent", "id" => "agt_router"}

    assert second["author"] == %{
             "kind" => "person",
             "id" => "usr_ann",
             "name" => "Ann",
             "email" => "ann@example.test"
           }
  end

  test "the station's Session asks with Comma's question card; one that is no card leaves its words",
       context do
    run_id = connect!(context.view)
    assert :ok = StationTasks.joined(context.row)
    settle_receive({:asked, ^run_id, "task.put", %{"through" => 2}})

    post = %{
      "task" => "cnv_task",
      "session" => "ember:c-1",
      "text" => "Which branch?",
      "key" => "q1",
      "declared" => "need_help",
      "question" => %{
        "prompt" => "Which branch?",
        "choices" => [%{"id" => "o1", "label" => "main"}, %{"id" => "o2", "label" => "dev"}]
      }
    }

    assert {:ok, %{"seq" => 3}} = StationTasks.post(context.view, post)
    content = List.last(FakeTask.messages())["content"]

    assert %{"choices" => [%{"label" => "main"}, %{"label" => "dev"}]} =
             SalixIM.ConversationQuestion.question_block(content)

    assert %{"type" => "text", "text" => "Which branch?"} = hd(content)

    bad = %{post | "key" => "q2", "question" => %{"prompt" => "?", "choices" => []}}
    assert {:ok, %{"seq" => 4}} = StationTasks.post(context.view, bad)
    assert List.last(FakeTask.messages())["content"] == "Which branch?"
  end

  test "a Session whose turn cannot start says so: a task_run_blocked Message, with why",
       context do
    run_id = connect!(context.view)
    assert :ok = StationTasks.joined(context.row)
    settle_receive({:asked, ^run_id, "task.put", %{"through" => 2}})

    assert {:ok, %{"seq" => 3}} =
             StationTasks.post(context.view, %{
               "task" => "cnv_task",
               "session" => "ember:c-1",
               "text" => "⚠️ cannot start: no account",
               "key" => "k1",
               "cannot_start" => %{"error" => "no account is chosen to run Codex"}
             })

    assert %{
             "metadata" => %{
               "message_type" => "task_run_blocked",
               "task_run_blocked" => %{"error" => "no account is chosen to run Codex"},
               "session" => "ember:c-1"
             }
           } = List.last(FakeTask.messages())
  end

  test "a turn that ended without a result, and a sandbox that stopped, count the Task's interruption by where and why",
       context do
    run_id = connect!(context.view)
    assert :ok = StationTasks.joined(context.row)
    settle_receive({:asked, ^run_id, "task.put", %{"through" => 2}})

    handler = "interrupted-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    pid = SystemsRuntime.Proc.self()

    :ok =
      :telemetry.attach(
        handler,
        [:salix, :task, :interrupted],
        fn _event, _measurements, metadata, pid ->
          SystemsRuntime.Proc.send(pid, {:interrupted, metadata})
        end,
        pid
      )

    on_exit(fn -> :telemetry.detach(handler) end)
    post = %{"task" => "cnv_task", "session" => "ember:c-1", "text" => "done", "key" => "k1"}

    # The Worker's own Message is no interruption.
    assert {:ok, %{"seq" => 3}} = StationTasks.post(context.view, post)
    refute_received {:interrupted, _}

    failed = %{post | "key" => "k2", "text" => "⚠️ This turn failed"}
    assert {:ok, _} = StationTasks.post(context.view, Map.put(failed, "turn_failed", "exited"))
    assert_received {:interrupted, %{kind: :device, reason: :turn_exited}}

    assert %{
             "metadata" => %{
               "message_type" => "task_turn_failed",
               "task_turn_failed" => %{"reason" => "exited"}
             }
           } = List.last(FakeTask.messages())

    # The station asks again with the same key when no answer came: one Message, counted once.
    assert {:ok, _} = StationTasks.post(context.view, Map.put(failed, "turn_failed", "exited"))
    refute_received {:interrupted, _}

    # A reason this Salix does not know is counted, under no name of the station's.
    unknown = %{failed | "key" => "k3"}
    assert {:ok, _} = StationTasks.post(context.view, Map.put(unknown, "turn_failed", "cnv_task"))
    assert_received {:interrupted, %{kind: :device, reason: :other}}

    assert %{
             "metadata" => %{
               "message_type" => "task_turn_failed",
               "task_turn_failed" => %{"reason" => "other"}
             }
           } = List.last(FakeTask.messages())

    # Station notice: "stopped" marks task_turn_stopped without counting a fault interruption;
    # generic `true` marks station_notice: true without setting message_type.
    assert {:ok, _} =
             StationTasks.post(
               context.view,
               Map.merge(post, %{
                 "key" => "k-stopped",
                 "text" => "已停止当前任务",
                 "station_notice" => "stopped"
               })
             )

    refute_received {:interrupted, _}

    assert %{
             "metadata" => %{
               "message_type" => "task_turn_stopped",
               "station_notice" => "stopped"
             }
           } = List.last(FakeTask.messages())

    assert {:ok, _} =
             StationTasks.post(
               context.view,
               Map.merge(post, %{
                 "key" => "k-generic-notice",
                 "text" => "checkout failed",
                 "station_notice" => true
               })
             )

    refute_received {:interrupted, _}
    generic_meta = List.last(FakeTask.messages())["metadata"]
    assert generic_meta["station_notice"] == true
    refute Map.has_key?(generic_meta, "message_type")

    notice = fn key ->
      StationTasks.notice(
        context.row.group_id,
        context.row.conversation_id,
        context.row.agent_id,
        key,
        "The sandbox says so."
      )
    end

    assert {:ok, _} = notice.("lost:3")
    assert_received {:interrupted, %{kind: :sandbox, reason: :sandbox_lost}}

    # A notice said once per key (a refusal to pay, at each reply) is counted once.
    assert {:ok, _} = notice.("lost:3")
    refute_received {:interrupted, _}

    # A notice of something else (the keepalive's, say) is none.
    assert {:ok, _} = notice.("keepalive:1796000000")
    refute_received {:interrupted, _}
  end

  test "the Task moves: the station that ran it is told to leave, and the one that runs it now is given it from its start",
       context do
    run_a = connect!(context.view)
    assert :ok = StationTasks.joined(context.row)
    settle_receive({:asked, ^run_a, "task.put", %{"through" => 2}})
    assert {:ok, %{}} = sessions = StationTasks.sessions(context.row.group_id, "cnv_task")
    assert sessions == {:ok, %{context.view.device_id => "ember:c-1"}}

    # Another station, asked to replace what it had, says so in its invite.
    other = %{context.view | device_id: "device-other"}
    run_b = connect!(other)

    assert {:ok, "ember:c-1"} =
             StationTasks.invite(%{
               tenant_id: other.tenant_id,
               group_id: other.group_id,
               conversation_id: "cnv_task",
               device_id: other.device_id,
               start: %{"requester" => "ann", "runtime" => "claude"},
               replace: true
             })

    assert_received {:asked, ^run_b, "task.invite",
                     %{"replace" => true, "start" => %{"runtime" => "claude"}}}

    to = %{context.row | device_id: other.device_id, session: "ember:c-9"}
    assert :ok = StationTasks.moved(%{group_id: to.group_id, conversation_id: "cnv_task", to: to})
    assert_received {:asked, ^run_a, "task.leave", %{"task" => "cnv_task"}}
    settle_receive({:asked, ^run_b, "task.put", %{"through" => 2}})
    assert_sent(to, 2)

    assert StationTasks.sessions(to.group_id, "cnv_task") ==
             {:ok, %{other.device_id => "ember:c-9"}}

    # What the old Session still posts (a step it was in the middle of) is refused.
    assert {:error, :not_taking_part} =
             StationTasks.post(context.view, %{
               "task" => "cnv_task",
               "session" => "ember:c-1",
               "text" => "late",
               "key" => "late"
             })

    # Into Salix: no station takes part any more.
    assert :ok =
             StationTasks.moved(%{group_id: to.group_id, conversation_id: "cnv_task", to: nil})

    assert_received {:asked, ^run_b, "task.leave", %{"task" => "cnv_task"}}
    assert :not_station = StationTasks.standing(to.group_id, "cnv_task")
  end

  test "a station that was not connected when its Task moved is told to leave it when it says hello",
       context do
    run_id = connect!(context.view)

    # It names a Task it was given, which it no longer takes part in, and one
    # it was given nothing of yet (an invite not yet recorded).
    assert {:ok, %{}} =
             StationTasks.hello(context.view, %{
               "tasks" => [
                 %{"task" => "cnv_moved", "fetched" => 2},
                 %{"task" => "cnv_new", "fetched" => 0}
               ]
             })

    settle_receive({:asked, ^run_id, "task.leave", %{"task" => "cnv_moved"}})
    settle_refute_receive({:asked, ^run_id, "task.leave", %{"task" => "cnv_new"}}, 300)
  end

  test "the station's Session records milestones: blocks of its Message, alone without text, given back with it",
       context do
    run_id = connect!(context.view)
    assert :ok = StationTasks.joined(context.row)
    settle_receive({:asked, ^run_id, "task.put", %{"through" => 2}})
    post = %{"task" => "cnv_task", "session" => "ember:c-1", "key" => "k1"}

    assert {:ok, %{"seq" => 3}} =
             StationTasks.post(
               context.view,
               Map.merge(post, %{"text" => "", "milestones" => ["Built it"]})
             )

    # The giver may read between posts. Confirm the first delivery before
    # adding the next Message, rather than requiring both in one batch.
    StationTasks.appended(context.row.group_id, "cnv_task")
    assert_sent(context.row, 3)
    settle_receive({:asked, ^run_id, "task.put", %{"through" => 3, "messages" => [alone]}})

    assert {:ok, %{"seq" => 4}} =
             StationTasks.post(
               context.view,
               Map.merge(post, %{"key" => "k2", "text" => "built", "milestones" => ["Tested it"]})
             )

    assert [
             %{"content" => [%{"type" => "milestone", "title" => "Built it"}]},
             %{
               "content" => [
                 %{"type" => "milestone", "title" => "Tested it"},
                 %{"type" => "text", "text" => "built"}
               ]
             }
           ] = Enum.drop(FakeTask.messages(), 2)

    # Nothing at all is no Message.
    assert {:error, :bad_request} =
             StationTasks.post(context.view, Map.merge(post, %{"key" => "k3", "text" => ""}))

    # Given back as its own Session's, with their milestones.
    StationTasks.appended(context.row.group_id, "cnv_task")
    assert_sent(context.row, 4)
    settle_receive({:asked, ^run_id, "task.put", %{"through" => 4, "messages" => [built]}})
    assert %{"text" => "", "milestones" => ["Built it"]} = alone
    assert %{"text" => "built", "milestones" => ["Tested it"]} = built
    settle()
    refute_received {:asked, ^run_id, "task.put", _}
  end

  # Past the first steps of the giver's backoff (1 s, then 2 s): a wake asked
  # again on it would show. The clock walks through every timer of the running
  # applications, so a span of minutes costs tens of real seconds.
  @no_retry_ms 5_000

  test "a Workload's station its Workload no longer admits, not connected, is given nothing more until it says hello",
       context do
    # A Group Station whose Workload is gone: Compute refuses it
    # (`:vmm_station_not_authorized`), and it cannot connect to say hello.
    row = %{context.row | device_id: "dev-station-wl_gone", session: nil}
    key = {row.group_id, row.conversation_id, row.device_id}

    log =
      capture_log(fn ->
        assert :ok = StationTasks.joined(row)
        settle_refute_receive({:asked, _, _, _}, @no_retry_ms)
      end)

    refute log =~ "given again in"
    assert [] = SystemsRuntime.Registry.lookup(SalixWeb.StationTasks.Registry, key)
    assert {:ok, [expected]} = StationTaskSessions.of_task(row.group_id, row.conversation_id)
    assert StationTaskSessions.awaited?(expected)
  end

  describe "a station that is the Group's Cloud VM" do
    setup context do
      {:ok, group} =
        Salix.Control.Groups.create(
          %{
            "name" => "Station tasks, with a Cloud VM",
            "billing_owner" => %{
              "billing_account_id" => "ba-station-tasks",
              "surface" => "bridge"
            }
          },
          context.view.tenant_id
        )

      group = group["group_id"]
      device = SalixStore.RuntimeIds.cloud_vm_device_id(group)

      registration_id =
        "host-" <> Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))

      {:ok, registration} =
        SalixStore.AgentVMMFixtures.registration(%{
          id: registration_id,
          tenant_id: context.view.tenant_id,
          group_id: group,
          device_id: "host-device-#{registration_id}",
          credential: String.duplicate("h", 32)
        })

      {:ok, pool} =
        GroupCompute.create_pool(%{
          id: "host-pool-" <> registration_id,
          tenant_id: context.view.tenant_id,
          name: "Host",
          region: "local",
          provider_policy: %{"providers" => ["agent_vmm"]},
          capabilities: ["runtime_exec"]
        })

      {:ok, environment} =
        GroupCompute.create_environment(%{
          id: "host-project-" <> registration_id,
          tenant_id: context.view.tenant_id,
          owner_type: "project",
          owner_id: "project-" <> registration_id,
          pool_id: pool.id
        })

      {:ok, _binding} =
        GroupCompute.create_provider_binding(%{
          id: "host-binding-" <> registration_id,
          pool_id: pool.id,
          environment_id: environment.id,
          provider: "agent_vmm",
          provider_ref: registration_id
        })

      Ecto.Changeset.change(registration, status: "ready", desired_enabled: true)
      |> SalixStore.Repo.update!()

      assert {:ok, :ok} =
               SalixStore.AgentVMM.observe_registration(registration_id, "gateway-test", %{
                 "connectionEpoch" => "7",
                 "inventoryWatermark" => 0,
                 "inventory" => []
               })

      {:ok, vm, :created} =
        GroupCompute.ensure_group_workload(%{
          "tenant_id" => context.view.tenant_id,
          "group_id" => group,
          "provider" => "agent_vmm",
          "provider_resource_id" => registration_id,
          "provider_resource_name" =>
            SalixStore.RuntimeIds.cloud_vm_provider_resource_name(group),
          "env_id" => SalixStore.RuntimeIds.cloud_vm_env_id(group),
          "device_id" => device,
          "connector_id" => SalixStore.RuntimeIds.cloud_vm_connector_id(group),
          "alias" => "cloud-vm",
          "status" => "creating",
          "created_at" => SystemsClock.system_time(:millisecond)
        })

      workload = SalixStore.Repo.get!(GroupCompute.Workload, vm["workload_id"])

      SalixStore.Repo.get!(GroupCompute.Allocation, workload.allocation_id)
      |> Ecto.Changeset.change(status: "ready")
      |> SalixStore.Repo.update!()

      vm!(group, &Map.merge(&1, %{"status" => "archived", "archived_at" => 1}))

      start_supervised!(Billing)
      previous = SystemsRuntime.get_env(:salix_web, :vm_authorization_mod)
      SystemsRuntime.put_env(:salix_web, :vm_authorization_mod, Billing)

      on_exit(fn ->
        if previous,
          do: SystemsRuntime.put_env(:salix_web, :vm_authorization_mod, previous),
          else: SystemsRuntime.delete_env(:salix_web, :vm_authorization_mod)
      end)

      {:ok,
       group: group,
       view: %{context.view | group_id: group, device_id: device},
       row: %{context.row | group_id: group, device_id: device}}
    end

    test "where the Cloud VM's station stands: its Workload status", context do
      assert :ok = StationTasks.joined(context.row)

      assert {:ok, %{place: :cloud_vm, connected?: false, sent: 0, vm_status: "archived"}} =
               StationTasks.standing(context.group, "cnv_task")

      vm!(context.group, &Map.put(&1, "status", "ready"))

      assert {:ok, %{place: :cloud_vm, vm_status: "ready"}} =
               StationTasks.standing(context.group, "cnv_task")
    end

    test "a Message for it while its VM is archived asks for the VM's wake once, and is given when its station says hello",
         context do
      assert :ok = StationTasks.joined(context.row)

      # Not connected, so nothing is asked of it: its VM's wake is asked for.
      assert_wake_requested(context.group)

      # Asked once: nothing asks again while the VM is on its way.
      settle_refute_receive({:asked, _, _, _}, @no_retry_ms)
      assert_sent(context.row, 0)

      # The VM is up; its station connects and says hello.
      vm!(context.group, &(&1 |> Map.put("status", "ready") |> Map.delete("wake_requested_at")))
      run_id = connect!(context.view)
      assert {:ok, %{}} = StationTasks.hello(context.view, %{})

      settle_receive({:asked, ^run_id, "task.put", %{"messages" => [_, _], "through" => 2}})
      assert_sent(context.row, 2)
      refute_received {:billing_asked, _}
    end

    test "a Salix start wakes no archived VM whose station had all of the Task", context do
      vm!(context.group, &Map.put(&1, "status", "ready"))
      run_id = connect!(context.view)
      assert :ok = StationTasks.joined(context.row)
      settle_receive({:asked, ^run_id, "task.put", %{"through" => 2}})
      assert_sent(context.row, 2)

      # The VM is archived and its station goes.
      {:ok, _device} = Registry.mark_disconnected(run_id)
      vm!(context.group, &Map.merge(&1, %{"status" => "archived", "archived_at" => 1}))

      # give_all/0 sees every Session in the test database, including earlier fixtures.
      SalixStore.Repo.query!("DELETE FROM station_task_sessions WHERE group_id <> $1", [
        context.group
      ])

      # Salix starts: the station has nothing to take, so its VM is not woken.
      assert :ok = StationTasks.give_all()
      settle_refute_receive({:billing_asked, _}, @no_retry_ms)
      refute Map.has_key?(vm(context.group), "wake_requested_at")
    end

    test "where the Cloud VM is retired, a Message for it wakes its archived VM no more, and no VM is made for a Group without one",
         context do
      retire_cloud_vm!()

      {:ok, cf_group} =
        Salix.Control.Groups.create(
          %{"name" => "Station tasks, legacy CF"},
          context.view.tenant_id
        )

      cf_group = cf_group["group_id"]
      cf_device = SalixStore.RuntimeIds.cloud_vm_device_id(cf_group)

      {:ok, _vm, :created} =
        GroupCompute.ensure_group_workload(%{
          "tenant_id" => context.view.tenant_id,
          "group_id" => cf_group,
          "provider" => "cloudflare",
          "provider_resource_id" => "cf-retired-" <> cf_group,
          "provider_resource_name" =>
            SalixStore.RuntimeIds.cloud_vm_provider_resource_name(cf_group),
          "env_id" => SalixStore.RuntimeIds.cloud_vm_env_id(cf_group),
          "device_id" => cf_device,
          "connector_id" => SalixStore.RuntimeIds.cloud_vm_connector_id(cf_group),
          "alias" => "cloud-vm",
          "status" => "archived",
          "archived_at" => 1,
          "created_at" => SystemsClock.system_time(:millisecond)
        })

      cf_row = %{context.row | group_id: cf_group, device_id: cf_device}

      log =
        capture_log(fn ->
          assert :ok = StationTasks.joined(cf_row)
          settle_refute_receive({:billing_asked, _}, @no_retry_ms)
        end)

      # Legacy Cloudflare Cloud VMs are retired and never woken again.
      assert log =~ "was not woken"
      assert log =~ "cloud_vm_retired"
      assert %{"status" => "archived"} = vm = vm(cf_group)
      refute Map.has_key?(vm, "wake_requested_at")
      assert_sent(cf_row, 0)

      # A Group whose VM was never made: none is made.
      {:ok, group} =
        Salix.Control.Groups.create(%{"name" => "Station tasks, retired"}, context.view.tenant_id)

      group = group["group_id"]

      {:ok, worker} =
        SalixAgent.Control.create(
          %{"group_id" => group, "name" => "W", "role" => "worker"},
          context.view.tenant_id
        )

      invitation = %{
        tenant_id: context.view.tenant_id,
        group_id: group,
        conversation_id: "cnv_task",
        device_id: SalixStore.RuntimeIds.cloud_vm_device_id(group),
        agent_id: worker["agent_id"],
        start: %{"requester" => "ann"}
      }

      assert {:ok, :when_connected} = StationTasks.invite(invitation)

      log =
        capture_log(fn ->
          assert :ok = StationTasks.joined(Map.put(invitation, :session, nil))
          settle_refute_receive({:billing_asked, _}, @no_retry_ms)
        end)

      assert log =~ "cloud_vm_retired"
      assert {:error, :not_found} = GroupCompute.group_workload(group)
    end

    test "a second Message while the VM wakes is part of the same wake", context do
      assert :ok = StationTasks.joined(context.row)
      assert_wake_requested(context.group)

      # The wake is under way, as the Compute reconciler leaves it.
      vm!(context.group, fn vm ->
        vm
        |> Map.merge(%{
          "status" => "waking",
          "wake_operation_id" => "wake-1",
          "last_wake_at" => 2
        })
        |> Map.delete("wake_requested_at")
      end)

      waking = vm(context.group)

      FakeTask.add(%{
        "actor_type" => "user",
        "user_id" => "usr_ann",
        "content" => "said while it wakes",
        "created_at" => 3
      })

      StationTasks.appended(context.group, "cnv_task")
      settle_refute_receive({:asked, _, _, _}, @no_retry_ms)

      # The same wake: no second one was asked for.
      keys = ~w(status wake_operation_id last_wake_at wake_requested_at generation)
      assert Map.take(vm(context.group), keys) == Map.take(waking, keys)
      refute_received {:asked, _, _, _}

      vm!(context.group, &(&1 |> Map.put("status", "ready") |> Map.delete("wake_operation_id")))
      run_id = connect!(context.view)
      assert {:ok, %{}} = StationTasks.hello(context.view, %{})

      settle_receive(
        {:asked, ^run_id, "task.put", %{"messages" => [_, _, %{"text" => "said while it wakes"}]}}
      )

      assert_sent(context.row, 3)
    end

    test "a Task made while the VM is archived: its station is expected, the VM woken, and it is invited and given the Task when it says hello",
         context do
      invitation = %{
        tenant_id: context.view.tenant_id,
        group_id: context.group,
        conversation_id: "cnv_task",
        device_id: context.view.device_id,
        agent_id: context.worker["agent_id"],
        start: %{"requester" => "ann", "runtime" => "codex", "model" => "gpt-5.4-mini"}
      }

      # Not connected, the Cloud VM's station is not asked: the Task is made for it.
      assert {:ok, :when_connected} = StationTasks.invite(invitation)
      refute_received {:asked, _, _, _}
      assert :ok = StationTasks.joined(Map.put(invitation, :session, nil))

      # Expected in the Task, given nothing, with what it will be invited with;
      # the VM's wake is asked for.
      assert {:ok, [row]} = StationTaskSessions.of_task(context.group, "cnv_task")
      assert StationTaskSessions.awaited?(row)
      assert %{sent: 0, start: %{"model" => "gpt-5.4-mini"}} = row
      assert_wake_requested(context.group)

      assert {:ok, %{place: :cloud_vm, connected?: false, sent: 0, vm_status: "archived"}} =
               StationTasks.standing(context.group, "cnv_task")

      assert :unknown = StationTasks.session_status(context.group, "cnv_task")

      # The create asked again: expected once, the same wake.
      waking = vm(context.group)
      assert {:ok, :when_connected} = StationTasks.invite(invitation)
      assert :ok = StationTasks.joined(Map.put(invitation, :session, nil))
      assert {:ok, [^row]} = StationTaskSessions.of_task(context.group, "cnv_task")

      assert Map.take(vm(context.group), ~w(status wake_requested_at)) ==
               Map.take(waking, ~w(status wake_requested_at))

      refute_received {:asked, _, _, _}

      # The VM is up; its station connects and says hello: invited as the Task
      # was made, then given the Task from its start, once each.
      vm!(context.group, &(&1 |> Map.put("status", "ready") |> Map.delete("wake_requested_at")))
      run_id = connect!(context.view)
      assert {:ok, %{}} = StationTasks.hello(context.view, %{"tasks" => []})

      settle_receive(
        {:asked, ^run_id, "task.invite",
         %{"task" => "cnv_task", "start" => %{"model" => "gpt-5.4-mini", "requester" => "ann"}}}
      )

      settle_receive({:asked, ^run_id, "task.put", %{"messages" => [_, _], "through" => 2}})
      assert_sent(context.row, 2)

      assert {:ok, [%{session: "ember:c-1", sent: 2, answered: 0}]} =
               StationTaskSessions.of_task(context.group, "cnv_task")

      refute_received {:asked, _, "task.invite", _}
      refute_received {:asked, _, "task.put", _}

      # The station's Session takes part as any does: its status is asked of it.
      assert {:ok, %{state: :cannot_start}} =
               StationTasks.session_status(context.group, "cnv_task")

      # A person's station of the Group that is not connected is refused as before.
      laptop = "device-#{SystemsRuntime.Proc.unique_integer([:positive])}"
      assert {:error, :device_offline} = StationTasks.invite(%{invitation | device_id: laptop})
    end

    test "the Cloud VM's station connected while the VM wakes is not invited: it is once the VM is ready",
         context do
      invitation = %{
        tenant_id: context.view.tenant_id,
        group_id: context.group,
        conversation_id: "cnv_task",
        device_id: context.view.device_id,
        agent_id: context.worker["agent_id"],
        start: %{"requester" => "ann", "runtime" => "codex", "model" => "gpt-5.4-mini"}
      }

      assert {:ok, :when_connected} = StationTasks.invite(invitation)
      assert :ok = StationTasks.joined(Map.put(invitation, :session, nil))
      assert_wake_requested(context.group)

      # The wake is under way. A station connects and says hello (the Container
      # before, still shown connected; or the woken one, before Salix has its
      # restore receipt): not asked, the VM is not ready.
      waking =
        vm!(context.group, fn vm ->
          vm
          |> Map.merge(%{
            "status" => "waking",
            "wake_operation_id" => "wake-1",
            "last_wake_at" => 2
          })
          |> Map.delete("wake_requested_at")
        end)

      run_id = connect!(context.view)
      assert {:ok, %{}} = StationTasks.hello(context.view, %{"tasks" => []})
      settle_refute_receive({:asked, _, _, _}, @no_retry_ms)

      # A Task made now is made for it the same way, nothing asked of it.
      assert {:ok, :when_connected} = StationTasks.invite(invitation)
      refute_received {:asked, _, _, _}
      assert {:ok, [row]} = StationTaskSessions.of_task(context.group, "cnv_task")
      assert StationTaskSessions.awaited?(row)

      # The VM's provider commits ready: the station is invited and given the Task.
      ready =
        vm!(context.group, &(&1 |> Map.put("status", "ready") |> Map.delete("wake_operation_id")))

      assert :ok = StationTasks.vm_ready(waking, ready)
      settle_receive({:asked, ^run_id, "task.invite", %{"task" => "cnv_task"}})
      settle_receive({:asked, ^run_id, "task.put", %{"messages" => [_, _], "through" => 2}})
      assert_sent(context.row, 2)

      # A ready record written again is nothing to the station.
      assert :ok = StationTasks.vm_ready(ready, ready)
      settle_refute_receive({:asked, _, _, _}, @no_retry_ms)
    end

    test "a station expected in a Task that refuses it when invited is expected no more",
         context do
      invitation = %{
        tenant_id: context.view.tenant_id,
        group_id: context.group,
        conversation_id: "cnv_task",
        device_id: context.view.device_id,
        agent_id: context.worker["agent_id"],
        start: %{"requester" => "ann", "runtime" => "codex", "model" => "gpt-5.4-mini"}
      }

      assert {:ok, :when_connected} = StationTasks.invite(invitation)
      assert :ok = StationTasks.joined(Map.put(invitation, :session, nil))
      assert_wake_requested(context.group)

      vm!(context.group, &(&1 |> Map.put("status", "ready") |> Map.delete("wake_requested_at")))
      run_id = connect!(context.view)
      Station.answer(:refuse)

      log =
        capture_log(fn ->
          assert {:ok, %{}} = StationTasks.hello(context.view, %{"tasks" => []})
          settle_receive({:asked, ^run_id, "task.invite", %{"task" => "cnv_task"}})

          settle_until(fn ->
            StationTaskSessions.of_task(context.group, "cnv_task") == {:ok, []}
          end)
        end)

      assert log =~ "did not take it; it is expected no more"
      assert log =~ "no profile runs gpt-5.4-mini"
      refute_received {:asked, _, "task.put", _}
      assert :not_station = StationTasks.standing(context.group, "cnv_task")
    end

    test "a Task made for a Group whose VM cannot be made says so once, and leaves the station expected",
         context do
      {:ok, group} =
        Salix.Control.Groups.create(%{"name" => "Station tasks, no VM"}, context.view.tenant_id)

      group = group["group_id"]
      device = SalixStore.RuntimeIds.cloud_vm_device_id(group)

      invitation = %{
        tenant_id: context.view.tenant_id,
        group_id: group,
        conversation_id: "cnv_task",
        device_id: device,
        agent_id: context.worker["agent_id"],
        start: %{"requester" => "ann"}
      }

      assert {:ok, :when_connected} = StationTasks.invite(invitation)

      # The Task's Worker is of another Group: no VM is made for it.
      log =
        capture_log(fn ->
          assert :ok = StationTasks.joined(Map.put(invitation, :session, nil))
          settle_refute_receive({:billing_asked, _}, @no_retry_ms)
        end)

      assert log =~ "was not woken"
      assert {:error, :not_found} = GroupCompute.group_workload(group)
      assert {:ok, [row]} = StationTaskSessions.of_task(group, "cnv_task")
      assert StationTaskSessions.awaited?(row)
    end

    test "another station of the Group that is not connected wakes no VM", context do
      row = %{
        context.row
        | device_id: "device-#{SystemsRuntime.Proc.unique_integer([:positive])}"
      }

      assert :ok = StationTasks.joined(row)

      settle_refute_receive({:billing_asked, _}, @no_retry_ms)
      refute_received {:asked, _, _, _}
      refute Map.has_key?(vm(context.group), "wake_requested_at")
    end
  end

  defmodule SandboxesOn do
    @moduledoc "A deployment with Task sandboxes set up (`SalixAgent.Sandboxes`)."
    def enabled?, do: true
  end

  # The deployment retires every Group's Cloud VM (`SalixAgent.Sandboxes.cloud_vm_retired?/1`).
  defp retire_cloud_vm! do
    SystemsRuntime.put_env(:salix_agent, :sandboxes_mod, SandboxesOn)
    SystemsRuntime.put_env(:salix_agent, :cloud_vm_retired, true)

    on_exit(fn ->
      SystemsRuntime.delete_env(:salix_agent, :sandboxes_mod)
      SystemsRuntime.delete_env(:salix_agent, :cloud_vm_retired)
    end)
  end

  # As `SalixWeb.GroupStationLifecycle.wake/1` leaves an archived VM for the Compute reconciler.
  defp assert_wake_requested(group) do
    settle_until(fn ->
      match?(%{"status" => "archived", "wake_requested_at" => at} when is_integer(at), vm(group))
    end)
  end

  defp vm(group) do
    {:ok, vm} = GroupCompute.group_workload(group)
    vm
  end

  defp vm!(group, change) do
    {:ok, vm, _previous} = GroupCompute.update_group_workload(group, change)
    vm
  end

  defp assert_answered(row, seq) do
    assert {:ok, [%{answered: ^seq}]} =
             StationTaskSessions.of_task(row.group_id, row.conversation_id)
  end

  defp bound_worker!(context, provider) do
    {:ok, worker} =
      SalixAgent.Control.create(
        %{
          "group_id" => context.view.group_id,
          "name" => "Bound",
          "role" => "worker",
          "station_binding" => %{
            "runs_on" => %{"kind" => "cloud_vm"},
            "model" => %{"kind" => "runtime", "provider" => provider}
          }
        },
        context.view.tenant_id
      )

    worker["agent_id"]
  end

  defp assert_sent(row, seq) do
    settle_until(fn ->
      match?(
        {:ok, [%{sent: ^seq}]},
        StationTaskSessions.of_task(row.group_id, row.conversation_id)
      )
    end)
  end

  test "a station is told the files an Agent's Message brings and reads them a part at a time; nothing else",
       context do
    run_id = connect!(context.view)
    assert :ok = StationTasks.joined(context.row)
    settle_receive({:asked, ^run_id, "task.put", %{"through" => 2}})

    part = 256 * 1024
    bytes = :binary.copy(<<7>>, part + 10)
    ref = %{"kind" => "blob", "uuid" => "b1", "size" => byte_size(bytes)}
    FakeTask.blob(ref, bytes)

    FakeTask.add(%{
      "message_id" => "msg_file",
      "actor_type" => "agent",
      "agent_id" => "agt_router",
      "content" => [
        %{"type" => "text", "text" => "Source file for this Task:"},
        %{
          "type" => "file",
          "path" => "/uploads/demo.mp4",
          "file_name" => "demo.mp4",
          "blob_ref" => ref
        },
        # Not bound to a blob: not a file it can be given.
        %{"type" => "file", "path" => "/uploads/other.mp4"}
      ],
      "created_at" => 3
    })

    StationTasks.appended(context.row.group_id, "cnv_task")
    settle_receive({:asked, ^run_id, "task.put", %{"messages" => [given]}})

    assert given["id"] == "msg_file"
    assert given["text"] == "Source file for this Task:"
    assert given["files"] == [%{"index" => 1, "name" => "demo.mp4", "size" => byte_size(bytes)}]

    ask = %{"task" => "cnv_task", "session" => "ember:c-1", "id" => "msg_file", "index" => 1}

    assert {:ok, %{"name" => "demo.mp4", "size" => size, "offset" => 0, "data" => first}} =
             StationTasks.file(context.view, Map.put(ask, "offset", 0))

    assert {:ok, %{"offset" => ^part, "data" => rest}} =
             StationTasks.file(context.view, Map.put(ask, "offset", part))

    assert size == byte_size(bytes)
    assert Base.decode64!(first) <> Base.decode64!(rest) == bytes

    for missing <- [%{ask | "index" => 2}, %{ask | "index" => 0}, %{ask | "id" => "msg_none"}] do
      assert {:ok, %{"missing" => _}} =
               StationTasks.file(context.view, Map.put(missing, "offset", 0))
    end

    # A person's unbound file metadata grants no read, whatever its parts say.
    FakeTask.add(%{
      "message_id" => "msg_person",
      "actor_type" => "user",
      "user_id" => "usr_ann",
      "content" => [%{"type" => "file", "path" => "/x", "blob_ref" => ref}],
      "created_at" => 4
    })

    StationTasks.appended(context.row.group_id, "cnv_task")
    settle_receive({:asked, ^run_id, "task.put", %{"messages" => [person]}})
    refute Map.has_key?(person, "files")

    assert {:ok, %{"missing" => _}} =
             StationTasks.file(
               context.view,
               Map.merge(ask, %{"id" => "msg_person", "index" => 0, "offset" => 0})
             )

    other = %{context.view | device_id: "device-other"}
    assert {:error, :not_taking_part} = StationTasks.file(other, Map.put(ask, "offset", 0))
  end

  test "a Group Cloud VM's station at work in a Task restarts the VM's idle clock: given a Message, and posting one",
       context do
    group = context.view.group_id
    device = SalixStore.RuntimeIds.cloud_vm_device_id(group)
    view = %{context.view | device_id: device}
    row = %{context.row | device_id: device}

    {:ok, _rec, :created} =
      SalixStore.Compute.ensure_group_workload(%{
        "tenant_id" => view.tenant_id,
        "group_id" => group,
        "provider" => "cloudflare",
        "provider_resource_id" => "sandbox-" <> group,
        "provider_resource_name" => SalixStore.RuntimeIds.cloud_vm_provider_resource_name(group),
        "provider_spec" => %{"profile_key" => "cf-standard-2"},
        "env_id" => SalixStore.RuntimeIds.cloud_vm_env_id(group),
        "device_id" => device,
        "connector_id" => SalixStore.RuntimeIds.cloud_vm_connector_id(group),
        "alias" => "cloud-vm",
        "status" => "ready",
        "ready_at" => 1,
        "archive_retry_at" => 4_000_000_000_000,
        "archive_refusals" => 2,
        "created_at" => 1
      })

    run_id = connect!(view)
    assert :ok = StationTasks.joined(row)
    settle_receive({:asked, ^run_id, "task.put", %{"through" => 2}})

    # Given the Task: the wait after a refused idle archive is over.
    active =
      settle_until(fn ->
        case SalixStore.Compute.group_workload(group) do
          {:ok, %{"last_station_activity_at" => at} = rec} when is_integer(at) -> rec
          _ -> nil
        end
      end)

    given = active["last_station_activity_at"]
    refute Map.has_key?(active, "archive_retry_at")
    refute Map.has_key?(active, "archive_refusals")

    # A while later, its Session posts: the clock restarts at the post.
    {:ok, _, _} =
      SalixStore.Compute.update_group_workload(group, fn rec ->
        rec
        |> Map.put("last_station_activity_at", given - 60_000)
        |> Map.put("archive_retry_at", 4_000_000_000_000)
      end)

    assert {:ok, %{"seq" => 3}} =
             StationTasks.post(view, %{
               "task" => "cnv_task",
               "session" => "ember:c-1",
               "text" => "built",
               "key" => "k1"
             })

    assert {:ok, %{"last_station_activity_at" => posted} = rec} =
             SalixStore.Compute.group_workload(group)

    assert posted >= given
    refute Map.has_key?(rec, "archive_retry_at")
  end

  defp connect!(view, extra \\ %{}) do
    transport_id = "station-#{SystemsRuntime.Proc.unique_integer([:positive])}"

    proof =
      case GroupCompute.group_workload(view.group_id) do
        {:ok, %{"device_id" => device, "workload_id" => id, "generation" => generation}}
        when device == view.device_id ->
          %{"workload_id" => id, "workload_generation" => generation}

        _ ->
          %{}
      end

    {:ok, ^transport_id, record} =
      Registry.connect(
        "test-node",
        %{
          "tenant_id" => view.tenant_id,
          "group_id" => view.group_id,
          "device_id" => view.device_id,
          "connector_id" => "connector-" <> transport_id,
          "name" => "Laptop"
        }
        |> Map.merge(proof)
        |> Map.merge(extra),
        transport_id: transport_id
      )

    record["connector_run_id"]
  end

  test "a post's files are read from its station, part by part, and the Message brings them after its text",
       context do
    run_id = connect!(context.view)
    view = Map.put(context.view, :connector_run_id, run_id)
    assert :ok = StationTasks.joined(context.row)
    settle_receive({:asked, ^run_id, "task.put", %{"through" => 2}})
    big = SystemsRuntime.Proc.random_bytes(600 * 1024)
    small = "a short note\n"
    SystemsRuntime.put_env(:salix_web, :station_tasks_posted_files, %{0 => big, 1 => small})
    on_exit(fn -> SystemsRuntime.delete_env(:salix_web, :station_tasks_posted_files) end)

    post = %{
      "task" => "cnv_task",
      "session" => "ember:c-1",
      "text" => "the report and its notes",
      "key" => "k1",
      "files" => [
        %{"index" => 0, "name" => "report.bin", "size" => byte_size(big)},
        %{"index" => 1, "name" => "../notes.txt", "size" => byte_size(small)}
      ]
    }

    assert {:ok, %{"seq" => seq}} = StationTasks.post(view, post)

    # Asked over the post's own connection, 256 KiB at a time.
    for offset <- [0, 256 * 1024, 512 * 1024],
        do:
          assert_received(
            {:asked, ^run_id, "task.posted_file",
             %{"key" => "k1", "index" => 0, "offset" => ^offset}}
          )

    assert_received {:asked, ^run_id, "task.posted_file", %{"index" => 1, "offset" => 0}}

    message = Enum.find(FakeTask.messages(), &(&1["seq"] == seq))

    assert [
             %{"type" => "text", "text" => "the report and its notes"},
             %{"type" => "file", "path" => report, "file_name" => "report.bin"} = report_block,
             %{"type" => "file", "path" => notes, "file_name" => "notes.txt"} = notes_block
           ] = message["content"]

    # Each read back byte for byte, in the Worker's VFS under the Task.
    placed = FakeTask.placed()
    assert {agent, uuid} = placed[report]
    # The block names the blob it placed, with string keys as the Message is
    # read back, so a client reads it as an agent-sent file.
    assert report_block["blob_ref"] == %{
             "kind" => "blob",
             "uuid" => uuid,
             "size" => byte_size(big),
             "hash" => SalixStore.Crypto.hex(big)
           }

    assert notes_block["blob_ref"]["uuid"] == elem(placed[notes], 1)
    assert notes_block["blob_ref"]["size"] == byte_size(small)
    assert agent == context.row.agent_id
    assert FakeTask.bytes(uuid) == big
    assert FakeTask.bytes(elem(placed[notes], 1)) == small
    assert String.starts_with?(report, "/uploads/tasks/cnv_task/")
    assert String.ends_with?(notes, "/1-notes.txt")
  end

  test "a post whose file cannot be read fails, and nothing is written into the Task", context do
    run_id = connect!(context.view)
    view = Map.put(context.view, :connector_run_id, run_id)
    assert :ok = StationTasks.joined(context.row)
    settle_receive({:asked, ^run_id, "task.put", %{"through" => 2}})
    SystemsRuntime.put_env(:salix_web, :station_tasks_posted_files, %{})
    on_exit(fn -> SystemsRuntime.delete_env(:salix_web, :station_tasks_posted_files) end)
    before = length(FakeTask.messages())

    post = %{
      "task" => "cnv_task",
      "session" => "ember:c-1",
      "text" => "see the log",
      "key" => "k1",
      "files" => [%{"index" => 0, "name" => "run.log", "size" => 10}]
    }

    assert {:error, {:bad_request, why}} = StationTasks.post(view, post)
    assert why =~ "run.log"
    assert length(FakeTask.messages()) == before
    assert [_aborted] = FakeTask.aborted()
  end

  test "sandbox_notice and cloud_vm_notice messages serialize as platform ember/salix author",
       context do
    run_id = connect!(context.view)
    assert :ok = StationTasks.joined(context.row)
    settle_receive({:asked, ^run_id, "task.put", %{"through" => 2}})

    assert {:ok, _} =
             StationTasks.notice(
               context.row.group_id,
               context.row.conversation_id,
               context.row.agent_id,
               "notice-1",
               "Sandbox restarted after OOM.",
               "sandbox_notice"
             )

    assert {:ok, _} =
             StationTasks.notice(
               context.row.group_id,
               context.row.conversation_id,
               context.row.agent_id,
               "notice-2",
               "Cloud VM cutover complete.",
               "cloud_vm_notice"
             )

    assert :ok =
             StationTasks.give(
               context.row.group_id,
               context.row.conversation_id,
               context.row.device_id
             )

    settle_receive({:asked, ^run_id, "task.put", %{"messages" => delivered}})

    authors =
      delivered
      |> Enum.filter(
        &(&1["text"] in ["Sandbox restarted after OOM.", "Cloud VM cutover complete."])
      )
      |> Enum.map(& &1["author"])

    assert authors == [
             %{"kind" => "ember", "id" => "salix"},
             %{"kind" => "ember", "id" => "salix"}
           ]
  end

  test "shared stillfail station routes outbound give and inbound post/file/hello to borrower group_id and rejects unlinked groups",
       context do
    owner_view = context.view
    tenant = owner_view.tenant_id
    owner_group = owner_view.group_id
    device = owner_view.device_id
    borrower_group = SalixStore.Ids.new_group_id(tenant)
    unlinked_group = SalixStore.Ids.new_group_id(tenant)

    # Register owned station and link borrower_group (not unlinked_group).
    assert {:ok, _} = SalixStore.StillfailStations.register(tenant, owner_group, device)

    assert {:ok, _} =
             SalixStore.StillfailStations.link_shared(tenant, borrower_group, owner_group, device)

    run_id = connect!(owner_view)
    borrower_task = SalixStore.Ids.new_conversation_id()
    unlinked_task = SalixStore.Ids.new_conversation_id()

    borrower_row = %{
      context.row
      | group_id: borrower_group,
        conversation_id: borrower_task,
        session: "ember:borrow-1"
    }

    unlinked_row = %{
      context.row
      | group_id: unlinked_group,
        conversation_id: unlinked_task,
        session: "ember:unlinked-1"
    }

    # Outbound: borrower group's task dispatches over owner group's connected run.
    assert :ok = StationTasks.joined(borrower_row)
    settle_receive({:asked, ^run_id, "task.put", %{"task" => ^borrower_task, "through" => 2}})
    assert_sent(borrower_row, 2)

    # Inbound task.post from owner connector writes to borrower_group (row.group_id), not owner_group.
    assert {:ok, %{"seq" => 3}} =
             StationTasks.post(owner_view, %{
               "task" => borrower_task,
               "session" => "ember:borrow-1",
               "text" => "reply for borrower",
               "key" => "k-borrow-1",
               "declared" => "all_done"
             })

    posted = Enum.find(FakeTask.messages(), &(&1["seq"] == 3))
    assert posted["_group_id"] == borrower_group

    # Inbound task.file from owner connector reads message in borrower_group (row.group_id).
    ref = %{"kind" => "blob", "uuid" => "blob_borrow_1", "size" => 5}
    FakeTask.blob(ref, "hello")

    FakeTask.add(%{
      "message_id" => "msg_borrow_file",
      "actor_type" => "agent",
      "agent_id" => "agt_router",
      "content" => [
        %{
          "type" => "file",
          "path" => "/uploads/note.txt",
          "file_name" => "note.txt",
          "blob_ref" => ref
        }
      ]
    })

    assert {:ok, %{"name" => "note.txt", "data" => encoded}} =
             StationTasks.file(owner_view, %{
               "task" => borrower_task,
               "session" => "ember:borrow-1",
               "id" => "msg_borrow_file",
               "index" => 0,
               "offset" => 0
             })

    assert Base.decode64!(encoded) == "hello"
    assert FakeTask.last_message_group_id() == borrower_group

    # Unlinked group fails closed on inbound task.post even if a StationTaskSessions row exists.
    assert :ok = StationTaskSessions.join(unlinked_row)

    assert {:error, :not_taking_part} =
             StationTasks.post(owner_view, %{
               "task" => unlinked_task,
               "session" => "ember:unlinked-1",
               "text" => "should be rejected",
               "key" => "k-unlinked-1"
             })

    # Reconnect hello from owner connector recovers borrower_task without sending task.leave for it.
    assert {:ok, %{}} =
             StationTasks.hello(owner_view, %{
               "tasks" => [%{"task" => borrower_task, "fetched" => 2}]
             })

    settle_receive({:asked, ^run_id, "task.put", %{"task" => ^borrower_task}})
    refute_received {:asked, ^run_id, "task.leave", %{"task" => ^borrower_task}}

    # Transient DB failure reading a linked group's sessions fails closed without sending task.leave.
    failing_sessions =
      defmodule FailingLinkedSessions do
        def of_device(_tenant, _group, _device), do: {:error, :db_unavailable}
      end
      |> elem(1)

    previous_cfg = SystemsRuntime.get_env(:salix_web, :station_tasks, [])

    SystemsRuntime.put_env(
      :salix_web,
      :station_tasks,
      Keyword.put(previous_cfg, :task_sessions, failing_sessions)
    )

    on_exit(fn -> SystemsRuntime.put_env(:salix_web, :station_tasks, previous_cfg) end)

    assert {:error, :db_unavailable} =
             StationTasks.hello(owner_view, %{
               "tasks" => [%{"task" => borrower_task, "fetched" => 2}]
             })

    refute_received {:asked, ^run_id, "task.leave", %{"task" => ^borrower_task}}
  end

  test "session_status parses last_turn_outcome and omits the key for older stations", context do
    group = context.row.group_id
    assert :ok = StationTasks.joined(context.row)
    _run_id = connect!(context.view)

    for {raw, expected} <- [
          {"completed", :completed},
          {"failed", :failed},
          {"aborted", :aborted},
          {nil, :none},
          {"unexpected", :unknown}
        ] do
      Station.answer(
        {:status,
         %{
           "state" => "idle",
           "pending" => 0,
           "for_ms" => 1_000,
           "last_failure" => nil,
           "last_turn_outcome" => raw
         }}
      )

      assert {:ok, %{state: :idle, last_turn_outcome: ^expected}} =
               StationTasks.session_status(group, "cnv_task")
    end

    # Older station without last_turn_outcome key omits it for backwards compatibility.
    Station.answer(
      {:status,
       %{
         "state" => "idle",
         "pending" => 0,
         "for_ms" => 1_000,
         "last_failure" => nil
       }}
    )

    assert {:ok, legacy} = StationTasks.session_status(group, "cnv_task")
    assert legacy.state == :idle
    refute Map.has_key?(legacy, :last_turn_outcome)
  end
end
