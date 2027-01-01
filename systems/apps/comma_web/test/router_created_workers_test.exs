defmodule CommaWeb.RouterCreatedWorkersTest do
  @moduledoc """
  A new Comma Workspace starts with its Router alone. Its Router's and
  product Tasks run on its Group's Task agent, and the Router creates Workers
  with a catalog model.
  """
  use Comma.DataCase, async: false
  use SalixAgent.TestSupport.Settle, scope: ["Elixir.CommaWeb", "Elixir.Comma"]

  @moduletag :capture_log

  alias SalixAgent.{AccountPool, AgentManagement}

  @admin_token "test-token"
  @effortful "gpt-6.1-sol"

  defmodule UploadStation do
    def request(_run, "task.put", params, _opts) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.fetch_env!(:comma_web, :upload_station_test),
        {:uploaded_task, params}
      )

      {:ok, %{"through" => params["through"]}}
    end
  end

  setup do
    unless SystemsRuntime.Proc.whereis(BillingCore.Repo), do: start_supervised!(BillingCore.Repo)
    billing_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(BillingCore.Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(billing_owner) end)

    if SystemsRuntime.Proc.whereis(SalixStore.S3.Fake),
      do: SalixStore.S3.Fake.reset(),
      else: start_supervised!(SalixStore.S3.Fake)

    SalixAgent.TestSupport.stop_all_agents()

    previous =
      for {app, key} <- [
            {:salix_store, :s3_backend},
            {:salix_agent, :agent_management_ports},
            {:salix_agent, :llm},
            {:comma_core, :salix_client},
            {:comma_web, :api_token}
          ],
          do: {app, key, SystemsRuntime.get_env(app, key)}

    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
    SystemsRuntime.put_env(:salix_agent, :agent_management_ports, CommaWeb.AgentManagement)
    SystemsRuntime.put_env(:salix_agent, :llm, SalixAgent.LLM.Mock)
    SalixAgent.LLM.Mock.script([])
    SalixAgent.TestSupport.configure_platform_models!()
    SystemsRuntime.put_env(:comma_core, :salix_client, CommaWeb.SalixClient)
    SystemsRuntime.put_env(:comma_web, :api_token, @admin_token)

    on_exit(fn ->
      SalixAgent.TestSupport.stop_all_agents()

      for {app, key, value} <- previous do
        if is_nil(value),
          do: SystemsRuntime.delete_env(app, key),
          else: SystemsRuntime.put_env(app, key, value)
      end
    end)

    user =
      admin_req(:post, "/v1/comma/admin/users",
        json: %{
          "email" => "workers-#{SystemsRuntime.Proc.unique_integer([:positive])}@example.com"
        }
      )
      |> expect_status(201)
      |> Map.fetch!(:body)

    workspace = create_ready_workspace!(user["id"], %{"name" => "Atelier"})
    fund!(workspace)

    session =
      admin_req(:post, "/v1/comma/admin/users/#{user["id"]}/sessions", json: %{})
      |> expect_status(201)
      |> Map.fetch!(:body)

    %{user: user, workspace: workspace, token: session["token"]}
  end

  test "the Router manages no Worker: a Task without agent_id runs on the Group's Task agent",
       c do
    router_id = c.workspace["router_agent_id"]

    assert {:ok, config} = SalixAgent.RoundConfig.build_round_config(router_id, "router", %{})
    tools = MapSet.new(config.session_config.tool_disclosure["tools"], & &1["name"])
    assert MapSet.member?(tools, "agent.models")
    refute MapSet.member?(tools, "agent.create_worker")
    refute MapSet.member?(tools, "agent.list")

    assert {:ok, %{"created" => true, "conversation_id" => conversation_id}} =
             SalixIM.Provider.call_api(router_id, "internal", "internal.task.create", %{
               "connect_id" => "internal",
               "params" => %{
                 "runs_on" => %{"kind" => "default"},
                 "content" => "Summarize this week's notes."
               }
             })

    # The Workspace had no Worker: the Task made its Group's Task agent.
    assert [worker] = workers(c.workspace)
    assert worker["agent_id"] == SalixAgent.TaskAgent.id(c.workspace["default_group_id"])

    assert {:ok, %{"participants" => participants}} =
             SalixIM.Conversations.list_group_conversation_participants(
               c.workspace["default_group_id"],
               conversation_id
             )

    assert Enum.any?(participants, &(&1["agent_id"] == worker["agent_id"]))
    # The Group records it.
    assert {:ok, worker["agent_id"]} == SalixAgent.TaskAgent.get(c.workspace["default_group_id"])
  end

  test "a Workspace's adopted Worker runs its Router's Tasks, under its own name", c do
    workspace = CommaWeb.TestWorkers.with_default_worker!(c.workspace)
    worker = workspace["default_worker_agent_id"]
    group = workspace["default_group_id"]
    {:ok, %{"name" => name}} = SalixAgent.Control.get_record(worker)

    assert {:ok, %{"created" => true, "conversation_id" => conversation_id}} =
             SalixIM.Provider.call_api(
               workspace["router_agent_id"],
               "internal",
               "internal.task.create",
               %{
                 "connect_id" => "internal",
                 "params" => %{
                   "runs_on" => %{"kind" => "default"},
                   "content" => "Draft the weekly update."
                 }
               }
             )

    assert {:ok, %{"participants" => participants}} =
             SalixIM.Conversations.list_group_conversation_participants(group, conversation_id)

    assert Enum.any?(participants, &(&1["agent_id"] == worker))
    assert {:ok, ^worker} = SalixAgent.TaskAgent.get(group)
    assert {:ok, %{"name" => ^name}} = SalixAgent.Control.get_record(worker)
    # Product Tasks run on it too.
    assert {:ok, ^worker} = CommaWeb.AgentManagement.workspace_task_agent(workspace)
    assert [%{"agent_id" => ^worker}] = workers(workspace)
    assert {:error, :not_found} = SalixAgent.Control.get_record(SalixAgent.TaskAgent.id(group))
  end

  test "a release records each Workspace's Task Worker as its Group's Task agent, once", c do
    workspace = CommaWeb.TestWorkers.with_default_worker!(c.workspace, adopt: false)
    worker = workspace["default_worker_agent_id"]
    group = workspace["default_group_id"]

    other_user =
      admin_req(:post, "/v1/comma/admin/users",
        json: %{
          "email" => "no-worker-#{SystemsRuntime.Proc.unique_integer([:positive])}@example.com"
        }
      )
      |> expect_status(201)
      |> Map.fetch!(:body)

    bare = create_ready_workspace!(other_user["id"], %{"name" => "Bare"})

    assert {:ok, _counts} = Comma.Migrations.GroupTaskAgents.run(Comma.Repo)
    assert {:ok, ^worker} = SalixAgent.TaskAgent.get(group)
    # A Workspace without a Worker gets none from the pass.
    assert {:ok, nil} = SalixAgent.TaskAgent.get(bare["default_group_id"])
    assert workers(bare) == []

    # A pass run again keeps what the Group has.
    assert {:ok, _counts} = Comma.Migrations.GroupTaskAgents.run(Comma.Repo)
    assert {:ok, ^worker} = SalixAgent.TaskAgent.get(group)
    assert [%{"agent_id" => ^worker}] = workers(workspace)
  end

  test "meeting entries without a Worker converge on the Group's Task agent", c do
    group = c.workspace["default_group_id"]

    entries =
      for n <- 1..3 do
        %{
          "occurrence_id" => "occurrence-000000#{n}",
          "name" => "Standup #{n}",
          "started_at" => 1_790_000_000_000 + n,
          "archive_date" => "2026-10-02"
        }
      end

    tasks =
      entries
      |> Task.async_stream(
        fn entry ->
          user_req(c.token, :post, "/v1/comma/groups/#{group}/meeting-tasks", json: entry)
          |> expect_status(200)
          |> Map.fetch!(:body)
        end,
        timeout: 60_000
      )
      |> Enum.map(fn {:ok, task} -> task end)

    task_workers =
      for task <- tasks do
        {:ok, record} =
          SalixIM.Conversations.get_group_conversation_record(group, task["task_id"])

        record["task_worker_agent_id"]
      end

    assert [worker] = Enum.uniq(task_workers)
    assert worker == SalixAgent.TaskAgent.id(group)
    assert [%{"agent_id" => ^worker}] = workers(c.workspace)

    # The Workspace's tenant has no VM provider: the Task agent has no Cloud VM either.
    {:ok, record} = SalixAgent.Control.get(worker, c.workspace["salix_tenant_id"])
    refute SalixAgent.CloudVM.allowed?(record)

    # A retried entry returns the same Task.
    retried =
      user_req(c.token, :post, "/v1/comma/groups/#{group}/meeting-tasks", json: hd(entries))
      |> expect_status(200)
      |> Map.fetch!(:body)

    assert retried["task_id"] == hd(tasks)["task_id"]

    # Later product Tasks use it instead of creating another.
    assert {:ok, ^worker} = CommaWeb.AgentManagement.workspace_task_agent(c.workspace)
    assert length(workers(c.workspace)) == 1
  end

  test "meeting-tasks routes an unfunded workspace and maps transient failures instead of 400",
       c do
    alias SalixAgent.DecideFixture

    DecideFixture.start_provider()
    DecideFixture.put_env(:llm_metering_mod, BillingCore.LLMMetering)
    DecideFixture.put_env(:decide_test_pid, SystemsRuntime.Proc.self())

    entry_model = %{"kind" => "platform", "tier" => "worker"}

    policy = %{
      "mode" => "routes",
      "schema_version" => 2,
      "revision" => "meeting-routing-test",
      "entries" => [
        %{"key" => "meeting", "description" => "Meeting recording", "model" => entry_model},
        %{"key" => "other", "description" => "Other task", "model" => entry_model}
      ]
    }

    # Unfunded workspace with routing enabled: the platform routing decision is
    # recorded, not charged, so an empty pool does not refuse the Task.
    unfunded_user =
      admin_req(:post, "/v1/comma/admin/users",
        json: %{
          "email" => "unfunded-#{SystemsRuntime.Proc.unique_integer([:positive])}@example.com"
        }
      )
      |> expect_status(201)
      |> Map.fetch!(:body)

    unfunded = create_ready_workspace!(unfunded_user["id"], %{"name" => "Unfunded Meeting"})

    unfunded_session =
      admin_req(:post, "/v1/comma/admin/users/#{unfunded_user["id"]}/sessions", json: %{})
      |> expect_status(201)
      |> Map.fetch!(:body)

    unfunded_token = unfunded_session["token"]

    :ok =
      BillingCore.Accounts.ensure_account(%{
        repo: BillingCore.Repo,
        billing_account_id: unfunded["billing_account_id"],
        surface: "comma",
        product_owner_type: "workspace",
        product_owner_id: unfunded["id"]
      })

    unfunded_group = unfunded["default_group_id"]

    assert {:ok, _} =
             Salix.Control.Groups.update(unfunded_group, %{"task_model_selection" => policy})

    meeting_entry = %{
      "occurrence_id" => "occurrence-billing-0001",
      "name" => "Standup billing",
      "started_at" => 1_790_000_000_100,
      "archive_date" => "2026-10-02"
    }

    routed =
      user_req(unfunded_token, :post, "/v1/comma/groups/#{unfunded_group}/meeting-tasks",
        json: meeting_entry
      )
      |> expect_status(200)
      |> Map.fetch!(:body)

    assert routed["group_id"] == unfunded_group
    assert is_binary(routed["task_id"])

    # Decision provider unconfigured/unavailable on a funded workspace -> HTTP 503, not 400.
    group = c.workspace["default_group_id"]
    assert {:ok, _} = Salix.Control.Groups.update(group, %{"task_model_selection" => policy})
    DecideFixture.put_env(:decide, [])

    unavailable_resp =
      user_req(c.token, :post, "/v1/comma/groups/#{group}/meeting-tasks",
        json: Map.put(meeting_entry, "occurrence_id", "occurrence-unavail-0001")
      )
      |> expect_status(503)

    assert unavailable_resp.body == %{"error" => "task_model_selection_failed"}
  end

  test "Quick Chat sends ordinary Home words and the Router can answer without a Task", c do
    group = c.workspace["default_group_id"]
    home = home(c.token, group)
    home_id = home["id"]
    request = quick_chat("quick-chat-0000000001", "What did I just ask?")

    SalixAgent.LLM.Mock.script([
      home_send(home_id, "You asked what you just asked."),
      {:final, "done"}
    ])

    accepted = send_words(c.token, group, home_id, request)
    message_id = accepted["accepted_message_id"]
    assert SalixStore.Ids.valid_message_id?(message_id)
    assert accepted["id"] == home_id
    # The Router's round may wait on the clock (its Session waits for the
    # Agent's ownership claim), so settle until it answered.
    settle_until(fn -> answered?(group, home_id, "You asked what you just asked.") end)

    assert [said] = Enum.filter(home_messages(group, home_id), &(&1["actor_type"] == "user"))
    assert said["message_id"] == message_id
    assert said["user_id"] == c.user["id"]
    assert said["content"] == [%{"type" => "text", "text" => "What did I just ask?"}]
    assert said["metadata"]["message_type"] == "quick_chat"

    assert answered?(group, home_id, "You asked what you just asked.")

    assert workers(c.workspace) == []

    # An unknown-outcome retry keeps the accepted Message even after the
    # Router replied. Reusing that id for different words fails closed.
    retried = send_words(c.token, group, home_id, request)
    assert retried["accepted_message_id"] == message_id

    user_req(c.token, :post, "/v1/comma/groups/#{group}/conversations/#{home_id}/messages",
      json: put_in(request, ["message", "text"], "changed")
    )
    |> expect_status(409)

    assert Enum.filter(home_messages(group, home_id), &(&1["actor_type"] == "user")) == [said]

    next = send_words(c.token, group, home_id, quick_chat("quick-chat-0000000002", "Thanks"))

    assert [first, second] =
             Enum.filter(home_messages(group, home_id), &(&1["actor_type"] == "user"))

    assert first["message_id"] == message_id
    assert second["message_id"] == next["accepted_message_id"]
    assert first["seq"] < second["seq"]
  end

  test "Home words naming a model start a Task with it, without the Router's turn", c do
    group = c.workspace["default_group_id"]
    home_id = home(c.token, group)["id"]
    {:ok, _key} = key(c.workspace["salix_tenant_id"], "openai", "sk-proj-0123456789abcdefgh")
    # The Router is never woken: nothing is scripted for it.
    SalixAgent.LLM.Mock.script([])

    request = %{
      "client_request_id" => "model-task-0000000001",
      "message" => %{
        "type" => "text",
        "text" =>
          "[GPT 5.5 · High](comma:model/#{@effortful}?effort=high) Draft the release notes.\nKeep it short."
      }
    }

    accepted = send_words(c.token, group, home_id, request)
    settle()

    assert [task] = tasks(c.token, group)
    assert task["title"] == "Draft the release notes."
    assert task["parent_message_id"] == accepted["accepted_message_id"]

    # The Group's Task agent runs it with the named model and effort.
    task_agent = SalixAgent.TaskAgent.id(group)

    {:ok, %{"participants" => participants}} =
      SalixIM.Conversations.list_group_conversation_participants(group, task["id"])

    # Naming a model chooses it as the menu lists it: an API key serves it when no subscription can.
    assert %{
             "payload" => %{
               "session_model" => %{
                 "model" => @effortful,
                 "reasoning_effort" => "high",
                 "allow_paid" => true
               }
             }
           } = Enum.find(participants, &(&1["agent_id"] == task_agent))

    # The person owns it and wrote its first Message: their words without the mention.
    {:ok, [first | _]} =
      SalixIM.Conversations.list_group_conversation_messages(group, task["id"], limit: 5)

    assert first["actor_type"] == "user"
    assert first["user_id"] == c.user["id"]

    assert first["content"] == [
             %{"type" => "text", "text" => "Draft the release notes.\nKeep it short."}
           ]

    # Home: the words, delivered to no one, then the Router's line naming the Task.
    assert [said, answer] = shown(group, home_id)
    assert said["message_id"] == accepted["accepted_message_id"]
    assert said["delivery_filter"] == %{"participant_ids" => []}
    assert answer["agent_id"] == c.workspace["router_agent_id"]

    assert [%{"type" => "text"}, %{"type" => "conversation_ref", "conversation_id" => id}] =
             answer["content"]

    assert id == task["id"]

    # The Router is told, without a round: its next one knows the Task.
    assert [told] =
             Enum.filter(home_messages(group, home_id), &(&1["actor_type"] == "system"))

    assert told["agent_input"][:no_wake] == true
    assert told["delivery_filter"]["participant_ids"] != []

    # Sent again, it is the same message: no second Task.
    assert send_words(c.token, group, home_id, request)["accepted_message_id"] ==
             accepted["accepted_message_id"]

    settle()
    assert [_one] = tasks(c.token, group)

    # An effort the model does not take starts none, and says why.
    send_words(c.token, group, home_id, %{
      "client_request_id" => "model-task-0000000002",
      "message" => %{
        "type" => "text",
        "text" => "[GPT 5.5](comma:model/#{@effortful}?effort=ultra) Draft it again."
      }
    })

    settle()
    assert [_one] = tasks(c.token, group)

    assert %{"content" => [%{"type" => "text", "text" => "Could not start a Task" <> _}]} =
             List.last(shown(group, home_id))

    # Naming a model and nothing else starts none, and says why.
    send_words(c.token, group, home_id, %{
      "client_request_id" => "model-task-0000000003",
      "message" => %{"type" => "text", "text" => "[GPT 5.5](comma:model/#{@effortful})"}
    })

    settle()

    assert %{"content" => [%{"type" => "text", "text" => "Write what the Task should do" <> _}]} =
             List.last(shown(group, home_id))
  end

  test "the files a person attaches to Home words naming a model reach the Task", c do
    group = c.workspace["default_group_id"]
    home_id = home(c.token, group)["id"]
    {:ok, _key} = key(c.workspace["salix_tenant_id"], "openai", "sk-proj-0123456789abcdefgh")
    SalixAgent.LLM.Mock.script([])

    # The composer uploaded it into the Router's VFS and names it in the words.
    path = "/uploads/AAAAAAAAAAAAAAAAAAAAAA-notes.txt"
    {:ok, _file} = SalixAgent.Workspace.write(c.workspace["router_agent_id"], path, "Q3: 42")

    send_words(c.token, group, home_id, %{
      "client_request_id" => "model-task-0000000004",
      "message" => %{
        "type" => "text",
        "text" =>
          "[GPT 5.5](comma:model/#{@effortful}) Summarize the notes.\n\n" <>
            "Attached files in your workspace:\n- notes.txt (workspace file: #{path})"
      }
    })

    settle()

    assert [_task] = tasks(c.token, group)
    # The Task agent reads it where the words say it is.
    assert {:ok, "Q3: 42"} = SalixAgent.Workspace.read(SalixAgent.TaskAgent.id(group), path)

    # An upload the Router's VFS does not have starts none, and says which.
    send_words(c.token, group, home_id, %{
      "client_request_id" => "model-task-0000000005",
      "message" => %{
        "type" => "text",
        "text" =>
          "[GPT 5.5](comma:model/#{@effortful}) Summarize these.\n\n" <>
            "Attached files in your workspace:\n" <>
            "- gone.txt (workspace file: /uploads/BBBBBBBBBBBBBBBBBBBBBB-gone.txt)"
      }
    })

    settle()
    assert [_one] = tasks(c.token, group)

    assert %{"content" => [%{"type" => "text", "text" => "Could not start a Task" <> refusal}]} =
             List.last(shown(group, home_id))

    assert refusal =~ "gone.txt"
  end

  test "the New task window makes a Task at once, once per request, and says why it refused one",
       c do
    group = c.workspace["default_group_id"]
    home_id = home(c.token, group)["id"]
    {:ok, _key} = key(c.workspace["salix_tenant_id"], "openai", "sk-proj-0123456789abcdefgh")
    SalixAgent.LLM.Mock.script([])

    path = "/uploads/AAAAAAAAAAAAAAAAAAAAAA-notes.txt"
    {:ok, _file} = SalixAgent.Workspace.write(c.workspace["router_agent_id"], path, "Q3: 42")

    request = %{
      "client_request_id" => "window-0000000001",
      "model" => %{"id" => @effortful, "effort" => "high"},
      "text" =>
        "Summarize the notes.\n\n" <>
          "Attached files in your workspace:\n- notes.txt (workspace file: #{path})"
    }

    made = window_task(c.token, c.workspace["id"], request) |> expect_status(201)
    assert %{"task_id" => task_id, "group_id" => ^group} = made.body

    # The answer is the Task, which the person owns, with the model and effort asked for.
    assert [%{"id" => ^task_id} = task] = tasks(c.token, group)
    assert task["title"] == "Summarize the notes."

    {:ok, %{"participants" => participants}} =
      SalixIM.Conversations.list_group_conversation_participants(group, task_id)

    assert %{
             "payload" => %{
               "session_model" => %{"model" => @effortful, "reasoning_effort" => "high"}
             }
           } =
             Enum.find(participants, &(&1["agent_id"] == SalixAgent.TaskAgent.id(group)))

    {:ok, [first | _]} =
      SalixIM.Conversations.list_group_conversation_messages(group, task_id, limit: 5)

    assert first["user_id"] == c.user["id"]
    assert {:ok, "Q3: 42"} = SalixAgent.Workspace.read(SalixAgent.TaskAgent.id(group), path)

    # Home shows nothing; the Router is told after, without a round.
    settle()
    assert shown(group, home_id) == []

    assert [told] =
             Enum.filter(home_messages(group, home_id), &(&1["actor_type"] == "system"))

    assert told["agent_input"][:no_wake] == true
    assert [%{"text" => note}] = told["content"]
    assert note =~ task_id

    # Asked again under the same id (an answer that never arrived), it is the same Task, told once.
    assert %{"task_id" => ^task_id} =
             window_task(c.token, c.workspace["id"], request)
             |> expect_status(201)
             |> Map.fetch!(:body)

    settle()
    assert [_one] = tasks(c.token, group)
    assert [_told] = Enum.filter(home_messages(group, home_id), &(&1["actor_type"] == "system"))

    # An effort the model does not take is refused, with why.
    assert %{"error" => "refused", "message" => effort} =
             window_task(c.token, c.workspace["id"], %{
               request
               | "client_request_id" => "window-0000000002",
                 "model" => %{"id" => @effortful, "effort" => "ultra"}
             })
             |> expect_status(409)
             |> Map.fetch!(:body)

    assert effort =~ "model is not usable"

    # A file the Router's VFS does not have is refused, naming it.
    assert %{"error" => "refused", "message" => gone} =
             window_task(c.token, c.workspace["id"], %{
               request
               | "client_request_id" => "window-0000000003",
                 "text" =>
                   "Summarize these.\n\nAttached files in your workspace:\n" <>
                     "- gone.txt (workspace file: /uploads/BBBBBBBBBBBBBBBBBBBBBB-gone.txt)"
             })
             |> expect_status(409)
             |> Map.fetch!(:body)

    assert gone =~ "gone.txt"
    assert [_one] = tasks(c.token, group)
  end

  test "a New task window Task without a model runs in Comma's cloud with the Workspace's Task model",
       c do
    group = c.workspace["default_group_id"]
    SalixAgent.LLM.Mock.script([])

    made =
      window_task(c.token, c.workspace["id"], %{
        "client_request_id" => "window-builtin-01",
        "text" => "Plan the offsite."
      })
      |> expect_status(201)

    assert %{"task_id" => task_id, "group_id" => ^group} = made.body
    assert [%{"id" => ^task_id, "title" => "Plan the offsite."}] = tasks(c.token, group)

    {:ok, %{"participants" => participants}} =
      SalixIM.Conversations.list_group_conversation_participants(group, task_id)

    worker = Enum.find(participants, &(&1["agent_id"] == SalixAgent.TaskAgent.id(group)))
    refute Map.has_key?(worker["payload"] || %{}, "session_model")
    refute Map.has_key?(worker["payload"] || %{}, "runs_on")
  end

  test "a failure the window's request may get past is not a refusal" do
    assert {:ok, _why} = SalixIM.ModelMentionTask.refusal_message(:invalid_model_configuration)
    assert {:ok, _why} = SalixIM.ModelMentionTask.refusal_message({:model, :not_in_catalog})

    assert {:ok, "a.txt could not" <> _} =
             SalixIM.ModelMentionTask.refusal_message(
               {:upload, "/uploads/AAAAAAAAAAAAAAAAAAAAAA-a.txt", :not_found}
             )

    for reason <- [:timeout, {:group, :not_found}, {:task_worker, :noproc}, :no_router] do
      assert SalixIM.ModelMentionTask.refusal_message(reason) == :error
    end
  end

  test "a person's uploaded image and file reach a Task station from the accepted Message", c do
    group = c.workspace["default_group_id"]
    router = c.workspace["router_agent_id"]

    assert {:ok, %{"conversation_id" => task}} =
             SalixIM.Provider.call_api(router, "internal", "internal.task.create", %{
               "connect_id" => "internal",
               "params" => %{
                 "runs_on" => %{"kind" => "default"},
                 "content" => "Review the attached files."
               }
             })

    image =
      Base.decode64!(
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jRZkAAAAASUVORK5CYII="
      )

    files = [{"screen.png", image}, {"notes.txt", :binary.copy("notes\n", 50_000)}]

    uploads = upload!(c, files)

    words =
      "Review these.\n\nAttached files in your workspace:\n" <>
        Enum.map_join(uploads, "\n", &"- #{&1["name"]} (workspace file: #{&1["path"]})")

    request = %{
      "client_request_id" => "task-upload-0000000001",
      "message" => %{"type" => "text", "text" => words}
    }

    accepted = send_words(c.token, group, task, request)["accepted_message_id"]

    # Acceptance fixes the bytes. A retry must work after the upload path changes or disappears.
    assert {:ok, _} = SalixAgent.Workspace.write(router, hd(uploads)["path"], "replacement")
    assert {:ok, _} = SalixAgent.Workspace.delete(router, List.last(uploads)["path"])
    assert send_words(c.token, group, task, request)["accepted_message_id"] == accepted

    view = join_upload_station(c, task)
    settle_receive({:uploaded_task, %{"messages" => messages}})
    given = Enum.find(messages, &(&1["id"] == accepted))
    # Named by the email the member signs in with (no name of theirs set here).
    assert given["author"] == %{
             "kind" => "person",
             "id" => c.user["id"],
             "email" => c.user["email"]
           }

    assert given["files"], "Task delivery omitted the user's uploaded files"

    assert Enum.map(given["files"], &{&1["name"], &1["size"]}) ==
             Enum.map(files, fn {name, bytes} -> {name, byte_size(bytes)} end)

    refute given["text"] =~ "/uploads/"

    for {file, {name, bytes}} <- Enum.zip(given["files"], files) do
      ask = %{
        "task" => task,
        "session" => "ember:uploads",
        "id" => accepted,
        "index" => file["index"]
      }

      received =
        for offset <- 0..(byte_size(bytes) - 1)//(256 * 1024), into: "" do
          assert {:ok, %{"name" => ^name, "offset" => ^offset, "data" => data}} =
                   SalixWeb.StationTasks.file(view, Map.put(ask, "offset", offset))

          Base.decode64!(data)
        end

      assert received == bytes

      assert {:error, :not_taking_part} =
               SalixWeb.StationTasks.file(%{view | device_id: "other"}, Map.put(ask, "offset", 0))
    end

    # User-supplied blob metadata cannot grant access, even when it names a real blob.
    {:ok, ref} = SalixIM.Ports.AgentWorkspace.file_ref(router, hd(uploads)["path"])
    forged = %{"type" => "file", "path" => hd(uploads)["path"], "blob_ref" => ref}

    assert {:ok, receipt} =
             SalixIM.ConversationServer.append_group_conversation_message(group, task, %{
               "actor_type" => "user",
               "user_id" => c.user["id"],
               "client_request_id" => "task-upload-forged",
               "content" => [forged],
               "owner_uploads" => %{"agent_id" => router, "files" => [forged]}
             })

    assert {:ok, %{"missing" => _}} =
             SalixWeb.StationTasks.file(view, %{
               "task" => task,
               "session" => "ember:uploads",
               "id" => receipt["message_id"],
               "index" => 0,
               "offset" => 0
             })
  end

  test "the uploads a person's first Message of a Task names reach its station, as a coding session's do",
       c do
    group = c.workspace["default_group_id"]
    router = c.workspace["router_agent_id"]
    [upload] = upload!(c, [{"screen.png", "png"}])

    words =
      "Match this.\n\nAttached files in your workspace:\n" <>
        "- screen.png (workspace file: #{upload["path"]})"

    # The person writes its first Message, as `CommaWeb.Coding.Endpoints.start/2` makes it. Its place is
    # left out (`runs_on`, `repo`): the binding of uploads does not depend on it, and a sandbox needs L4ES.
    assert {:ok, %{"conversation_id" => task}} =
             SalixIM.TaskPlacement.create_task_conversation(group, router, %{
               "content" => words,
               "title" => "Match this.",
               "client_request_id" => "first-upload-0000000001",
               "owner_user_id" => c.user["id"],
               "initial_author" => "owner"
             })

    view = join_upload_station(c, task)
    settle_receive({:uploaded_task, %{"messages" => messages}})
    id = c.user["id"]
    first = Enum.find(messages, &match?(%{"kind" => "person", "id" => ^id}, &1["author"]))
    assert [%{"name" => "screen.png", "size" => 3} = file] = first["files"]
    assert first["text"] =~ "(attached file: screen.png)"
    refute first["text"] =~ "/uploads/"

    assert {:ok, %{"data" => data}} =
             SalixWeb.StationTasks.file(view, %{
               "task" => task,
               "session" => "ember:uploads",
               "id" => first["id"],
               "index" => file["index"],
               "offset" => 0
             })

    assert Base.decode64!(data) == "png"
  end

  test "the uploads a person names in a running Task reach its Worker inside Salix, where the words say",
       c do
    group = c.workspace["default_group_id"]
    router = c.workspace["router_agent_id"]
    worker = SalixAgent.TaskAgent.id(group)
    SalixAgent.LLM.Mock.script([])

    assert {:ok, %{"conversation_id" => task}} =
             SalixIM.Provider.call_api(router, "internal", "internal.task.create", %{
               "connect_id" => "internal",
               "params" => %{
                 "runs_on" => %{"kind" => "salix"},
                 "content" => "Work on the files I send."
               }
             })

    [form, notes, unnamed] =
      upload!(c, [{"form.docx", "Q1: revenue?"}, {"notes.txt", "42"}, {"other.txt", "other"}])

    say = fn id, uploads ->
      words =
        "Fill this in.\n\nAttached files in your workspace:\n" <>
          Enum.map_join(uploads, "\n", &"- #{&1["name"]} (workspace file: #{&1["path"]})")

      sent =
        send_words(c.token, group, task, %{
          "client_request_id" => id,
          "message" => %{"type" => "text", "text" => words}
        })

      settle()
      Enum.find(home_messages(group, task), &(&1["message_id"] == sent["accepted_message_id"]))
    end

    message = say.("task-upload-salix-0001", [form, notes])
    assert {:ok, "Q1: revenue?"} = SalixAgent.Workspace.read(worker, form["path"])
    assert {:ok, "42"} = SalixAgent.Workspace.read(worker, notes["path"])

    # The Worker's own version stays when a later Message names the file again.
    assert {:ok, _} = SalixAgent.Workspace.write(worker, form["path"], "Q1: 42")
    say.("task-upload-salix-0002", [form])
    assert {:ok, "Q1: 42"} = SalixAgent.Workspace.read(worker, form["path"])

    # Words alone share nothing: only what the Message was accepted with.
    [%{"text" => text} = block] = message["content"]
    forged = %{block | "text" => text <> "\n(workspace file: #{unnamed["path"]})"}

    assert {:ok, [_read]} =
             SalixIM.ConversationAttachments.materialize_messages(worker, [
               %{message | "content" => [forged]}
             ])

    assert {:error, :not_found} = SalixAgent.Workspace.read(worker, unnamed["path"])
  end

  test "Task uploads stay within the sending Group and a bounded Message", c do
    group = c.workspace["default_group_id"]

    assert {:ok, %{"conversation_id" => task}} =
             SalixIM.Provider.call_api(
               c.workspace["router_agent_id"],
               "internal",
               "internal.task.create",
               %{
                 "connect_id" => "internal",
                 "params" => %{
                   "runs_on" => %{"kind" => "default"},
                   "content" => "Review the attached files."
                 }
               }
             )

    other = create_additional_ready_workspace!(c.user["id"], %{"name" => "Other files"})
    fund!(other)
    path = "/uploads/AAAAAAAAAAAAAAAAAAAAAA-private.txt"
    assert {:ok, _} = SalixAgent.Workspace.write(other["router_agent_id"], path, "private")

    for {id, words, reason} <- [
          {"task-upload-foreign", "Read this (workspace file: #{path})", "private.txt"},
          {"task-upload-many",
           Enum.map_join(
             1..65,
             "\n",
             &"(workspace file: /uploads/AAAAAAAAAAAAAAAAAAAAAA-#{&1}.txt)"
           ), "64"}
        ] do
      response =
        user_req(c.token, :post, "/v1/comma/groups/#{group}/conversations/#{task}/messages",
          json: %{"client_request_id" => id, "message" => %{"type" => "text", "text" => words}}
        )
        |> expect_status(400)

      assert response.body["error"] =~ reason
      refute Enum.any?(home_messages(group, task), &(&1["client_request_id"] == id))
    end
  end

  test "a model mention counts the files from the person's computer it cannot pass on" do
    content = [
      %{"type" => "text", "text" => "[GPT 5.5](comma:model/gpt-5.5) Read these."},
      %{"type" => "local_file", "local_file_ref" => "lfi1_" <> String.duplicate("a", 43)},
      %{"type" => "local_file", "local_file_ref" => "lfi1_" <> String.duplicate("b", 43)}
    ]

    assert {:ok, %{text: "Read these.", uploads: [], local_files: 2}} =
             SalixIM.ModelMentionTask.parse("[GPT 5.5](comma:model/gpt-5.5) Read these.", content)
  end

  test "a Task the Router makes from spoken words names their Message in the Task list", c do
    group = c.workspace["default_group_id"]
    home_id = home(c.token, group)["id"]

    SalixAgent.LLM.Mock.script([
      {:assistant, "",
       [
         %{
           id: "task-create-spoken",
           name: "call",
           args: %{
             "tool" => "im_api.internal.task.create",
             "params" => %{
               "runs_on" => %{"kind" => "default"},
               "connect_id" => "internal",
               "content" => "Book a table for four tonight.",
               "title" => "Book a table"
             }
           }
         }
       ]},
      {:final, "done"}
    ])

    accepted =
      send_words(
        c.token,
        group,
        home_id,
        quick_chat("quick-chat-0000000004", "Book a table for four tonight.")
      )

    settle_until(fn -> tasks(c.token, group) != [] end)

    # Desktop Quick Chat matches its sent words to the Task they became by this id.
    %{"data" => conversations} =
      user_req(c.token, :get, "/v1/comma/groups/#{group}/conversations", [])
      |> expect_status(200)
      |> Map.fetch!(:body)

    assert [task] = Enum.filter(conversations, &(&1["kind"] == "agent_task"))
    assert task["title"] == "Book a table"
    assert task["parent_message_id"] == accepted["accepted_message_id"]
    refute Enum.find(conversations, &(&1["id"] == home_id))["parent_message_id"]
  end

  test "a spoken follow-up reaches Home and the Router continues the existing Task", c do
    group = c.workspace["default_group_id"]
    router = c.workspace["router_agent_id"]
    home_id = home(c.token, group)["id"]

    assert {:ok, %{"conversation_id" => task_id}} =
             SalixIM.Provider.call_api(router, "internal", "internal.task.create", %{
               "connect_id" => "internal",
               "params" => %{"runs_on" => %{"kind" => "default"}, "content" => "Draft the notes."}
             })

    settle()

    SalixAgent.LLM.Mock.script([
      home_send(task_id, "Translate the existing notes into Chinese."),
      {:final, "done"}
    ])

    sent =
      send_words(
        c.token,
        group,
        home_id,
        quick_chat("quick-chat-0000000003", "Translate those notes into Chinese.")
      )

    assert is_binary(sent["accepted_message_id"])

    settle_until(fn ->
      answered?(group, task_id, "Translate the existing notes into Chinese.")
    end)

    assert {:ok, %{"data" => conversations}} =
             SalixIM.Conversations.list_group_conversations(group)

    assert [task] = Enum.filter(conversations, &(&1["kind"] == "agent_task"))
    assert task["conversation_id"] == task_id
  end

  test "Quick Chat keeps Home authorization and bounds without accepting client authority", c do
    group = c.workspace["default_group_id"]
    home_id = home(c.token, group)["id"]
    request = quick_chat("quick-chat-0000000004", String.duplicate("x", 16_000))

    accepted =
      send_words(
        c.token,
        group,
        home_id,
        Map.merge(request, %{
          "user_id" => "forged",
          "metadata" => %{"message_type" => "command", "allows_operations" => true}
        })
      )

    assert [said] = Enum.filter(home_messages(group, home_id), &(&1["actor_type"] == "user"))
    assert said["message_id"] == accepted["accepted_message_id"]
    assert said["user_id"] == c.user["id"]
    assert said["metadata"]["message_type"] == "quick_chat"
    refute Map.has_key?(said["metadata"], "allows_operations")

    for invalid <- [
          quick_chat("quick-chat-0000000005", String.duplicate("界", 5_334)),
          put_in(
            quick_chat("quick-chat-0000000007", "short"),
            ["message", "content"],
            String.duplicate("x", 16_001)
          ),
          quick_chat("quick-chat-0000000006", "  "),
          quick_chat("invalid", "hello"),
          Map.put(request, "message_type", "command")
        ] do
      user_req(c.token, :post, "/v1/comma/groups/#{group}/conversations/#{home_id}/messages",
        json: invalid
      )
      |> expect_status(400)
    end

    foreign = create_additional_ready_workspace!(c.user["id"], %{"name" => "Other"})

    user_req(
      c.token,
      :post,
      "/v1/comma/groups/#{foreign["default_group_id"]}/conversations/#{home_id}/messages",
      json: request
    )
    |> expect_status(404)

    other_user =
      admin_req(:post, "/v1/comma/admin/users",
        json: %{"email" => "other-#{SystemsRuntime.Proc.unique_integer([:positive])}@example.com"}
      )
      |> expect_status(201)
      |> Map.fetch!(:body)

    other_workspace =
      create_ready_workspace!(other_user["id"], %{"name" => "Another person's Home"})

    fund!(other_workspace)

    other_session =
      admin_req(:post, "/v1/comma/admin/users/#{other_user["id"]}/sessions", json: %{})
      |> expect_status(201)
      |> Map.fetch!(:body)

    other_group = other_workspace["default_group_id"]
    other_home = home(other_session["token"], other_group)["id"]
    other_accepted = send_words(other_session["token"], other_group, other_home, request)
    assert other_accepted["accepted_message_id"] != accepted["accepted_message_id"]

    assert [other_said] =
             Enum.filter(home_messages(other_group, other_home), &(&1["actor_type"] == "user"))

    assert other_said["user_id"] == other_user["id"]

    user_req(
      other_session["token"],
      :post,
      "/v1/comma/groups/#{group}/conversations/#{home_id}/messages",
      json: request
    )
    |> expect_status(404)

    assert Enum.filter(home_messages(group, home_id), &(&1["actor_type"] == "user")) == [said]
  end

  @tag :subscriptions
  test "the Router creates a Worker with a catalog model and effort", c do
    workspace = c.workspace
    tenant = workspace["salix_tenant_id"]
    {:ok, openai} = key(tenant, "openai", "sk-proj-0123456789abcdefgh")
    {:ok, anthropic} = key(tenant, "anthropic", "sk-ant-0123456789abcdefgh")

    Repo.update_all(from(u in Comma.Accounts.User, where: u.id == ^c.user["id"]),
      set: [locale: "zh-CN"]
    )

    Repo.insert!(%Comma.Data.RecommendationProfile{
      workspace_id: workspace["id"],
      user_id: c.user["id"],
      timezone: "Asia/Shanghai"
    })

    effortful =
      SalixAgent.Models.listed()
      |> Enum.find(
        &(Map.has_key?(&1["routes"], "openai") and "high" in List.wrap(&1["efforts"]) and
            "low" in List.wrap(&1["efforts"]))
      )
      |> Map.fetch!("id")

    assert {:ok, listed} = AgentManagement.run(:models, %{"query" => effortful}, ctx(c, "m"))
    assert listed["user"] == %{"locale" => "zh-CN", "timezone" => "Asia/Shanghai"}

    assert %{"served_by" => "api_key", "requires_allow_paid" => true} =
             Enum.find(listed["models"], &(&1["id"] == effortful))

    model = %{
      "kind" => "catalog",
      "model" => effortful,
      "reasoning_effort" => "high",
      "allow_paid" => true
    }

    assert {:ok, created} = AgentManagement.run(:create, create_args(model), ctx(c, "create"))
    worker = created["agent"]["agent_id"]
    assert created["agent"]["model"]["model_id"] == effortful

    # The Worker stores the choice itself.
    {:ok, record} = SalixAgent.Control.get(worker, tenant)
    assert record["model"] == model
    # The Workspace's tenant has no VM provider: the Worker has no Cloud VM.
    refute SalixAgent.CloudVM.allowed?(record)

    # A replay with another model is a different invocation.
    assert {:error, %{"code" => "invocation_conflict"}} =
             AgentManagement.run(
               :create,
               create_args(%{model | "reasoning_effort" => "low"}),
               ctx(c, "create")
             )

    # The settings path's validation: the model's efforts, and a pinned
    # Profile that serves the model.
    valid_efforts =
      effortful
      |> SalixAgent.Models.get()
      |> then(fn {:ok, entry} -> List.wrap(entry["efforts"]) end)

    bad_effort =
      Enum.find(
        ["minimal", "none", "ultra", "invalid_effort"],
        &(&1 not in valid_efforts)
      )

    for {bad, call} <- [
          {%{model | "reasoning_effort" => bad_effort}, "bad-effort"},
          {Map.put(model, "profile_id", anthropic["id"]), "bad-profile"}
        ] do
      assert {:error, %{"code" => "invalid_model_configuration"}} =
               AgentManagement.run(:create, create_args(bad), ctx(c, call))
    end

    assert [%{"agent_id" => ^worker}] = workers(workspace)

    # A pinned Profile that serves the model is accepted.
    assert {:ok, _} =
             AgentManagement.run(
               :create,
               create_args(Map.put(model, "profile_id", openai["id"])),
               ctx(c, "pinned")
             )
  end

  # The Router's send to Home, as an internal session calls a capability tool.
  defp home_send(conversation_id, text) do
    {:assistant, "",
     [
       %{
         id: "home-send-#{conversation_id}",
         name: "call",
         args: %{
           "tool" => "im_api.internal.send_message",
           "params" => %{
             "connect_id" => "internal",
             "conversation_id" => conversation_id,
             "content" => [%{"type" => "text", "text" => text}]
           }
         }
       }
     ]}
  end

  # Composer uploads to the Workspace's Router chat, as `chat.uploadTaskFile` makes them.
  defp upload!(c, files) do
    for {name, bytes} <- files do
      query = URI.encode_query(%{"name" => name, "size" => byte_size(bytes)})

      req(
        [{"authorization", "Bearer " <> c.token}, {"content-type", "application/octet-stream"}],
        :put,
        "/v1/comma/groups/#{c.workspace["default_group_id"]}/files?#{query}",
        body: bytes
      )
      |> expect_status(201)
      |> Map.fetch!(:body)
    end
  end

  # A station that takes part in `task` (`UploadStation`, which sends what it is given here); its view.
  defp join_upload_station(c, task) do
    group = c.workspace["default_group_id"]
    SystemsRuntime.put_env(:salix_web, :station_tasks, connector: UploadStation)
    SystemsRuntime.put_env(:comma_web, :upload_station_test, SystemsRuntime.Proc.self())

    on_exit(fn ->
      SystemsRuntime.delete_env(:salix_web, :station_tasks)
      SystemsRuntime.delete_env(:comma_web, :upload_station_test)
    end)

    device = "upload-station-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    view = %{tenant_id: c.workspace["salix_tenant_id"], group_id: group, device_id: device}

    assert {:ok, _, _} =
             SalixEnv.Registry.connect("test-node", %{
               "tenant_id" => view.tenant_id,
               "group_id" => group,
               "device_id" => device,
               "connector_id" => device,
               "name" => "Coding station"
             })

    assert :ok =
             SalixWeb.StationTasks.joined(
               Map.merge(view, %{
                 conversation_id: task,
                 session: "ember:uploads",
                 agent_id: SalixAgent.TaskAgent.id(group)
               })
             )

    view
  end

  defp create_args(model) do
    %{
      "name" => "Linnea",
      "purpose" => "General research and writing for this Workspace",
      "creation_reason" => "The Workspace has no Worker",
      "runtime" => %{"kind" => "internal"},
      "model" => model
    }
  end

  defp ctx(c, call) do
    %{
      agent_id: c.workspace["router_agent_id"],
      session_id: "router-session",
      tool_call_id: call
    }
  end

  # A test Workspace's model calls need a funded billing account.
  defp fund!(%{"billing_account_id" => account_id, "id" => workspace_id}) do
    :ok =
      BillingCore.Accounts.ensure_account(%{
        repo: BillingCore.Repo,
        billing_account_id: account_id,
        surface: "comma",
        product_owner_type: "workspace",
        product_owner_id: workspace_id
      })

    {:ok, _grant} =
      BillingCore.Credits.issue_grant(%{
        repo: BillingCore.Repo,
        billing_account_id: account_id,
        credits: 100,
        valid_from: ~U[2026-06-17 00:00:00Z],
        expires_at:
          SystemsClock.utc_now() |> DateTime.add(30, :day) |> DateTime.truncate(:second),
        source_type: "manual_contract",
        source_id: "router-created-workers-test:#{workspace_id}",
        source_event_id: "router-created-workers-test:#{workspace_id}",
        idempotency_key: "router-created-workers-test:#{workspace_id}:2026-06"
      })

    :ok
  end

  defp quick_chat(id, text),
    do: %{
      "client_request_id" => id,
      "message_type" => "quick_chat",
      "message" => %{"type" => "text", "text" => text}
    }

  defp home(token, group) do
    user_req(token, :post, "/v1/comma/groups/#{group}/assistant-chat", json: %{})
    |> expect_status(200)
    |> Map.fetch!(:body)
  end

  defp send_words(token, group, home, request) do
    user_req(token, :post, "/v1/comma/groups/#{group}/conversations/#{home}/messages",
      json: request
    )
    |> expect_status(202)
    |> Map.fetch!(:body)
  end

  defp window_task(token, workspace, request),
    do: user_req(token, :post, "/v1/comma/workspaces/#{workspace}/tasks", json: request)

  defp answered?(group, conversation, text) do
    Enum.any?(
      home_messages(group, conversation),
      &(&1["content"] == [%{"type" => "text", "text" => text}])
    )
  end

  defp home_messages(group, home) do
    {:ok, messages} =
      SalixIM.Conversations.list_group_conversation_messages(group, home, limit: 50)

    messages
  end

  # Home as people see it: no message only Agents read.
  defp shown(group, home),
    do: Enum.reject(home_messages(group, home), &(&1["actor_type"] == "system"))

  defp tasks(token, group) do
    user_req(token, :get, "/v1/comma/groups/#{group}/conversations", [])
    |> expect_status(200)
    |> get_in([Access.key(:body), "data"])
    |> Enum.filter(&(&1["kind"] == "agent_task"))
  end

  defp workers(workspace) do
    {:ok, page} =
      SalixAgent.Control.page_workers(
        workspace["salix_tenant_id"],
        workspace["default_group_id"],
        limit: 50
      )

    page.items
  end

  defp key(tenant, source, api_key) do
    AccountPool.create(tenant, %{
      "credential_kind" => "provider_api_key",
      "source" => source,
      "api_key" => api_key
    })
  end

  defp admin_req(method, path, opts),
    do: req([{"authorization", "Bearer " <> @admin_token}], method, path, opts)

  defp user_req(token, method, path, opts),
    do: req([{"authorization", "Bearer " <> token}], method, path, opts)

  defp req(headers, method, path, opts) do
    CommaWeb.TestSupport.RouterClient.request!(method, path, [headers: headers] ++ opts)
  end

  defp expect_status(resp, status) do
    assert resp.status == status, inspect(resp.body)
    resp
  end
end
