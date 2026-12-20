defmodule SalixWeb.StationToolCallsTest do
  @moduledoc """
  A sandbox Task's Session lists and calls Salix tools as the Task's Worker
  (`task.tools`, `task.tool_call`; `SalixWeb.StationTasks.tool_call/2`):
  only from the Task's current sandbox, the tools the Worker may call in
  Salix, with a real effect in the Worker's VFS. L4ES, the station
  and the Task are fakes; the sandbox Workload is real.
  """
  use SystemsClock.Case, async: false
  use SalixAgent.TestSupport.Settle, scope: ["Elixir.SalixWeb", "Elixir.SalixEnv"]

  alias SalixEnv.Registry
  alias SalixStore.CodingSandboxes, as: Store
  alias SalixStore.StationTaskSessions
  alias SalixWeb.{CodingSandboxes, StationTasks}

  defmodule GitHub do
    @moduledoc false
    def token(_tenant, _group), do: {:ok, %{token: "ghu_group_token", expires_at: nil}}

    def user("ghu_group_token"),
      do: {:ok, %{login: "octo", id: 7, email: "7+octo@users.noreply.github.com"}}

    def repo(_token, owner, name),
      do:
        {:ok, %{full_name: "#{owner}/#{name}", default_branch: "main", private: true, push: true}}
  end

  defmodule Signer do
    @moduledoc false
    def sign(claims), do: {:ok, "assertion-for-" <> claims.workspace_id}
  end

  defmodule Task do
    @moduledoc "The Task: its record, Worker and Messages."
    def last(_group, _conversation), do: {:ok, %{"message_id" => "msg_latest"}}

    use Agent

    def start_link(state), do: SystemsRuntime.Agent.start_link(fn -> state end, name: __MODULE__)
    def messages, do: SystemsRuntime.Agent.get(__MODULE__, & &1.messages)

    def task(_group, _conversation), do: {:ok, SystemsRuntime.Agent.get(__MODULE__, & &1.record)}

    def owner(_group, _conversation) do
      case SystemsRuntime.Agent.get(__MODULE__, &Map.get(&1, :owner, "usr_owner")) do
        nil -> {:error, :no_owner}
        owner -> {:ok, owner}
      end
    end

    def status(_group, _conversation), do: {:ok, "active"}

    def participants(_group, _conversation),
      do: {:ok, SystemsRuntime.Agent.get(__MODULE__, & &1.participants)}

    def task_loop_worker(_group, _conversation, agent_id) do
      case SystemsRuntime.Agent.get(__MODULE__, & &1.participants)
           |> Enum.find(fn p ->
             p["actor_type"] == "agent" and p["agent_id"] == agent_id and
               p["state"] == "active" and SalixIM.TaskSessionSlots.primary_worker?(p)
           end) do
        %{"payload" => %{"session_id" => sid}} when is_binary(sid) and sid != "" -> {:ok, sid}
        _ -> {:error, :task_worker_missing}
      end
    end

    def append(_group, _conversation, _agent, attrs) do
      SystemsRuntime.Agent.get_and_update(__MODULE__, fn state ->
        message = Map.put(attrs, "seq", length(state.messages) + 1)
        {{:ok, message}, %{state | messages: state.messages ++ [message]}}
      end)
    end

    def messages_after(_group, _conversation, after_seq, limit),
      do: {:ok, messages() |> Enum.filter(&(&1["seq"] > after_seq)) |> Enum.take(limit)}
  end

  defmodule Station do
    @moduledoc "The sandbox's station: it joins the Task."
    def request(_run_id, method, params, _opts) do
      case method do
        "task.invite" -> {:ok, %{"session" => "ember:c-1"}}
        "task.put" -> {:ok, %{"through" => params["through"]}}
      end
    end
  end

  setup do
    SalixWeb.TestSupport.CodingSandboxes.park_left!()

    {:ok, tenant} = Salix.Control.Tenants.create(%{"name" => "Tool calls"})
    {:ok, group} = Salix.Control.Groups.create(%{"name" => "Tool calls"}, tenant["tenant_id"])

    {:ok, worker} =
      SalixAgent.Control.create(
        %{"group_id" => group["group_id"], "name" => "Worker", "role" => "worker"},
        tenant["tenant_id"]
      )

    repo = %{"owner" => "ann", "name" => "api", "base_ref" => "main", "branch" => "comma/code"}

    start_supervised!(
      {Task,
       %{
         record: %{"repo" => repo},
         messages: [],
         participants: [
           %{
             "participant_id" => "ptp_worker",
             "actor_type" => "agent",
             "agent_id" => worker["agent_id"],
             "role_label" => "worker",
             "state" => "active"
           }
         ]
       }}
    )

    Req.Test.stub(__MODULE__, fn conn ->
      case conn.method do
        "POST" -> Req.Test.json(Plug.Conn.put_status(conn, 201), %{"state" => "scheduled"})
        "GET" -> Req.Test.json(conn, %{"state" => "running"})
        _ -> Req.Test.json(conn, %{})
      end
    end)

    Req.Test.set_req_test_to_shared()

    for {key, value} <- [
          l4es: [url: "https://l4es.test", req_options: [plug: {Req.Test, __MODULE__}]],
          l4es_assertion_signer: Signer,
          coding_github: GitHub,
          station_tasks: [conversations: Task, connector: Station]
        ],
        do: SystemsRuntime.put_env(:salix_web, key, value)

    # The Cloud VM is retired here: a sandbox's Worker creates sandbox Tasks.
    sandboxes_mod = SystemsRuntime.get_env(:salix_agent, :sandboxes_mod)
    SystemsRuntime.put_env(:salix_agent, :sandboxes_mod, SalixWeb.L4ES)
    SystemsRuntime.put_env(:salix_agent, :cloud_vm_retired, true)

    previous = SystemsRuntime.get_env(:salix_store, :compute_workload_credential_secret)

    SystemsRuntime.put_env(
      :salix_store,
      :compute_workload_credential_secret,
      String.duplicate("s", 32)
    )

    on_exit(fn ->
      for key <- [:l4es, :l4es_assertion_signer, :coding_github, :station_tasks],
          do: SystemsRuntime.delete_env(:salix_web, key)

      SystemsRuntime.delete_env(:salix_agent, :cloud_vm_retired)

      if sandboxes_mod,
        do: SystemsRuntime.put_env(:salix_agent, :sandboxes_mod, sandboxes_mod),
        else: SystemsRuntime.delete_env(:salix_agent, :sandboxes_mod)

      if previous,
        do: SystemsRuntime.put_env(:salix_store, :compute_workload_credential_secret, previous),
        else: SystemsRuntime.delete_env(:salix_store, :compute_workload_credential_secret)
    end)

    r = %{
      tenant_id: tenant["tenant_id"],
      group_id: group["group_id"],
      conversation_id: "cnv_tools",
      device_id: Store.device_id("cnv_tools"),
      agent_id: worker["agent_id"],
      start: %{
        "requester" => worker["agent_id"] <> "@agents.salix",
        "runtime" => "claude",
        "repo" => repo
      },
      repo: repo
    }

    start_supervised!(SalixWeb.L4ESRecent)
    SalixWeb.L4ESRecent.forget(r.group_id)

    # The sandbox is made, its station connects with this generation and takes
    # part in the Task.
    :ok = CodingSandboxes.reserve(r)
    {:ok, w} = Store.get_by_conversation(r.tenant_id, r.conversation_id)
    {:ok, _} = Store.update(w.id, fn w -> {:ok, Map.put(w.spec, "next_check_at", "0")} end)
    CodingSandboxes.check_due()
    view = connect!(r)

    assert {:ok, [%{session: "ember:c-1"}]} =
             StationTaskSessions.of_task(r.group_id, r.conversation_id)

    {:ok, r: r, view: view}
  end

  defp connect!(r) do
    {:ok, w} = Store.get_by_conversation(r.tenant_id, r.conversation_id)
    transport = Store.transport_id(r.conversation_id)

    {:ok, ^transport, record} =
      Registry.connect(
        "test-node",
        %{
          "tenant_id" => r.tenant_id,
          "group_id" => r.group_id,
          "device_id" => r.device_id,
          "connector_id" => Store.connector_id(r.conversation_id),
          "workload_id" => w.id,
          "workload_generation" => w.generation,
          "name" => "Coding sandbox"
        },
        transport_id: transport
      )

    view = %{
      tenant_id: r.tenant_id,
      group_id: r.group_id,
      device_id: r.device_id,
      connector_run_id: record["connector_run_id"],
      workload_id: w.id,
      workload_generation: w.generation
    }

    CodingSandboxes.connected(view)
    view
  end

  defp params(more), do: Map.merge(%{"task" => "cnv_tools", "session" => "ember:c-1"}, more)

  test "a Team Workspace sandbox reaches its Organization Drive as the Task owner",
       %{r: r, view: view} do
    alias BridgeForTeams.Schema.{Organization, OrgMemberCommaBinding, OrgMembership, Project}
    alias Ecto.Adapters.SQL.Sandbox
    alias SalixStore.Ids

    bft_owner = Sandbox.start_owner!(BridgeForTeams.Repo, shared: true)
    comma_owner = Sandbox.start_owner!(Comma.Repo, shared: true)

    on_exit(fn ->
      Sandbox.stop_owner(bft_owner)
      Sandbox.mode(BridgeForTeams.Repo, :auto)
      Sandbox.stop_owner(comma_owner)
      Sandbox.mode(Comma.Repo, :auto)
    end)

    org_tenant = Ids.new_tenant_id()

    org =
      %Organization{}
      |> Organization.changeset(%{
        name: "Acme",
        slug: "acme-sandbox",
        billing_account_id: "ba_org_sandbox",
        salix_tenant_id: org_tenant
      })
      |> BridgeForTeams.Repo.insert!()

    {:ok, person} = Comma.Accounts.create_user(%{"email" => "sandbox-owner@example.com"})
    {:ok, member} = BridgeForTeams.Accounts.create_user(%{email: person["email"], name: "Member"})

    %OrgMembership{}
    |> OrgMembership.changeset(%{org_id: org.id, user_id: member.id, role: "member"})
    |> BridgeForTeams.Repo.insert!()

    binding =
      %OrgMemberCommaBinding{}
      |> OrgMemberCommaBinding.changeset(%{
        org_id: org.id,
        user_id: member.id,
        comma_email: person["email"],
        comma_user_id: person["id"],
        status: "provisioning"
      })
      |> BridgeForTeams.Repo.insert!()

    workspace =
      Comma.Repo.insert!(%Comma.Data.Workspace{
        id: "wsp_sandbox_org_drive",
        name: "Acme",
        kind: "team",
        status: "active",
        owner_user_id: person["id"],
        billing_owner_id: "ba_team_ws_sandbox_org_drive",
        salix_tenant_id: r.tenant_id,
        salix_group_id: r.group_id,
        group_generation: "test-generation",
        salix_router_agent_id: r.agent_id,
        org_id: org.id,
        org_salix_tenant_id: org_tenant,
        bft_user_id: member.id,
        binding_id: binding.id,
        binding_version: 1
      })

    binding =
      binding
      |> Ecto.Changeset.change(team_workspace_id: workspace.id, status: "active")
      |> BridgeForTeams.Repo.update!()

    SystemsRuntime.Agent.update(Task, &Map.put(&1, :owner, person["id"]))

    path = "/org/sandbox.md"

    assert {:ok, %{"error" => false}} =
             StationTasks.tool_call(
               view,
               params(%{
                 "tool" => "fs.write_file",
                 "args" => %{"path" => path, "content" => "from the sandbox"}
               })
             )

    swarm_group = Ids.new_group_id(org_tenant)

    %Project{}
    |> Project.changeset(%{
      name: "Operations",
      slug: "ops",
      org_id: org.id,
      salix_group_id: swarm_group
    })
    |> BridgeForTeams.Repo.insert!()

    swarm =
      SalixAgent.PolicyDecoder.with_ordinary_defaults(%{agent_id: Ids.new_agent_id(swarm_group)})

    assert {:ok, "from the sandbox", false} = SalixAgent.FileBackend.read(swarm, path)

    binding
    |> Ecto.Changeset.change(status: "suspended")
    |> BridgeForTeams.Repo.update!()

    assert {:ok, %{"error" => true, "content" => content}} =
             StationTasks.tool_call(
               view,
               params(%{
                 "tool" => "fs.read_file",
                 "args" => %{"path" => path}
               })
             )

    assert content =~ "forbidden"
  end

  test "the current sandbox lists the Worker's tools, and calls one with an effect in the Worker's VFS",
       %{view: view} do
    assert {:ok, %{"tools" => tools}} = StationTasks.tools(view, params(%{}))
    names = Enum.map(tools, & &1["name"])
    assert "fs.write_file" in names
    assert "fs.read_file" in names
    assert "help" in names
    # What a Worker on the Cloud VM or a Station calls, a sandbox calls too.
    assert "env.exec" in names
    assert "preview.publish_html" in names
    # One sandbox Task of its own, where sandboxes are set up (they are here).
    assert "im_api.internal.task.create" in names

    write = Enum.find(tools, &(&1["name"] == "fs.write_file"))
    assert is_binary(write["description"]) and write["description"] != ""
    assert %{"type" => "object"} = write["input_schema"]

    assert {:ok, %{"tool" => "fs.write_file", "error" => false, "content" => wrote}} =
             StationTasks.tool_call(
               view,
               params(%{
                 "tool" => "fs.write_file",
                 "args" => %{
                   "path" => "/from-sandbox.md",
                   "content" => "written from the sandbox"
                 }
               })
             )

    assert wrote =~ "/from-sandbox.md"

    assert {:ok, %{"error" => false, "content" => read}} =
             StationTasks.tool_call(
               view,
               params(%{"tool" => "fs.read_file", "args" => %{"path" => "/from-sandbox.md"}})
             )

    assert read =~ "written from the sandbox"

    # The Worker's skills, as its own round sees them.
    assert {:ok, %{"error" => false, "content" => index}} =
             StationTasks.tool_call(
               view,
               params(%{
                 "tool" => "fs.read_file",
                 "args" => %{"path" => "/.runtime/skills/index.md"}
               })
             )

    assert index =~ "website-manager"
    refute index =~ "No skills are visible"
    # Nothing is written into the Task by a call.
    assert Task.messages() == []
  end

  test "a sandbox call acts for the Task's owner: their credential is usable, another's is not",
       %{view: view} do
    bind = fn alias_name, owner ->
      connection = "conn-#{alias_name}"

      :ok =
        SalixStore.OAuth.put(connection, %{
          "provider" => "github",
          "access_token" => "tok-#{alias_name}",
          "status" => "active",
          "owner" => owner
        })

      {:ok, _binding, _previous} =
        Salix.Control.OAuthBindings.put(
          view.tenant_id,
          view.group_id,
          "github",
          alias_name,
          connection
        )
    end

    {:ok, _app} =
      Salix.Control.OAuthApps.put(view.tenant_id, "github", %{
        "client_id" => "cid",
        "client_secret" => "secret"
      })

    bind.("mine", "comma_user|usr_owner")
    bind.("theirs", "comma_user|usr_other")

    assert {:ok, %{"error" => false, "content" => listed}} =
             StationTasks.tool_call(
               view,
               params(%{"tool" => "oauth.list_credentials", "args" => %{}})
             )

    usable =
      for entry <- Jason.decode!(listed)["credentials"],
          into: %{},
          do: {entry["alias"], entry["usable"]}

    assert usable == %{"mine" => true, "theirs" => false}
  end

  test "a sandbox asks its person for a secret: the card is in the Task, and the call returns with their answer",
       %{view: view} do
    call =
      SystemsRuntime.Task.async(fn ->
        StationTasks.tool_call(
          view,
          params(%{
            "tool" => "oauth.request_authorization",
            "args" => %{
              "provider" => "secret",
              "alias" => "openai",
              "reason" => "The script needs it.",
              "label" => "OpenAI API Key"
            }
          })
        )
      end)

    request = eventually_pending_request(view)
    oauth = request["request_payload"]["oauth_authorization"]
    assert oauth["input"] == %{"kind" => "secret", "label" => "OpenAI API Key"}

    SalixWeb.OAuthFlow.submit_secret(oauth["state"], "sk-typed")

    assert {:ok, %{"error" => false, "content" => content}} =
             SystemsRuntime.Task.await(call, :infinity)

    assert %{"status" => "completed", "provider" => "secret", "alias" => "openai"} =
             Jason.decode!(content)

    refute content =~ "sk-typed"
  end

  test "a Task with no owner acts for the Comma person who asked for it", %{view: view} do
    SystemsRuntime.Agent.update(Task, fn state ->
      state
      |> Map.put(:owner, nil)
      |> put_in([:record, "source_refs"], %{"ifc_requester" => "comma_user|usr_asker"})
    end)

    assert {:ok, %{"kept" => true}} =
             StationTasks.login_keep(view, params(%{"program" => "gh", "archive" => "dGFy"}))

    assert {:ok, "dGFy"} =
             SalixWeb.OAuthFlow.kept_login(
               view.tenant_id,
               view.group_id,
               "comma_user|usr_asker",
               "gh"
             )
  end

  test "a sandbox's CLI login has a card in the Task, and its files are kept for that person alone",
       %{view: view} do
    card = fn args ->
      assert {:ok, %{"error" => false}} =
               StationTasks.tool_call(
                 view,
                 params(%{"tool" => "oauth.login_card", "args" => args})
               )
    end

    card.(%{
      "login" => "login-1",
      "program" => "gh",
      "reason" => "Push the branch.",
      "url" => "https://github.com/login/device",
      "code" => "ABCD-1234"
    })

    request = eventually_pending_request(view)
    oauth = request["request_payload"]["oauth_authorization"]
    assert oauth["provider"] == "cli"
    assert oauth["input"] == %{"kind" => "device", "code" => "ABCD-1234"}
    assert oauth["authorization_url"] == "https://github.com/login/device"
    # Its receipt stays under the reply to the Task's latest message.
    assert request["surface_ref"]["message_id"] == "msg_latest"

    card.(%{"login" => "login-1", "program" => "gh", "ended" => "done"})

    assert {:ok, %{"status" => "completed", "response_payload" => %{"status" => "connected"}}} =
             SalixAgent.CapabilityRequests.get(
               view.group_id,
               request["request_id"],
               view.tenant_id
             )

    assert {:ok, %{}} = StationTasks.login_restore(view, params(%{"program" => "gh"}))

    assert {:ok, %{"kept" => true}} =
             StationTasks.login_keep(view, params(%{"program" => "gh", "archive" => "dGFy"}))

    assert {:ok, %{"archive" => "dGFy"}} =
             StationTasks.login_restore(view, params(%{"program" => "gh"}))

    # Another person's sandbox has nothing of it.
    assert :none =
             SalixWeb.OAuthFlow.kept_login(
               view.tenant_id,
               view.group_id,
               "comma_user|usr_other",
               "gh"
             )
  end

  defp eventually_pending_request(view) do
    settle()

    {:ok, [request]} =
      SalixAgent.CapabilityRequests.list_conversation(view.group_id, view.tenant_id, "cnv_tools")

    request
  end

  test "a malformed request is a bad request", %{view: view} do
    assert {:error, :bad_request} = StationTasks.tool_call(view, params(%{"tool" => ""}))

    assert {:error, :bad_request} =
             StationTasks.tool_call(view, params(%{"tool" => "help", "args" => "x"}))

    assert {:error, :bad_request} = StationTasks.tool_call(view, params(%{}))
  end

  test "another device or Session, or a replaced sandbox generation, has no authority", %{
    r: r,
    view: view
  } do
    call = params(%{"tool" => "fs.read_file", "args" => %{"path" => "/none"}})

    assert {:error, :not_taking_part} =
             StationTasks.tool_call(%{view | device_id: "laptop"}, call)

    assert {:error, :not_taking_part} =
             StationTasks.tools(view, params(%{"session" => "ember:x"}))

    {:ok, w} = Store.get_by_conversation(r.tenant_id, r.conversation_id)

    {:ok, _} =
      Store.update(w.id, fn current -> {:ok, Map.merge(current.spec, %{"state" => "stopped"})} end)

    {:ok, _next} = Store.advance(w.id)

    assert {:error, :station_connection_changed} = StationTasks.tool_call(view, call)
    assert {:error, :station_connection_changed} = StationTasks.tools(view, params(%{}))
  end

  test "the sandbox lists and runs loop.sdk -> loop.build -> loop.create -> loop.webhook -> loop.get",
       %{r: r, view: view} do
    session_id = SalixStore.Ids.new_session_id()
    set_worker_session_id!(r.agent_id, session_id)

    previous_builder = SystemsRuntime.get_env(:salix_agent, :loop_webhook_url_builder)

    SystemsRuntime.put_env(:salix_agent, :loop_webhook_url_builder, fn token ->
      "https://hooks.test/loops/" <> token
    end)

    on_exit(fn ->
      if previous_builder,
        do: SystemsRuntime.put_env(:salix_agent, :loop_webhook_url_builder, previous_builder),
        else: SystemsRuntime.delete_env(:salix_agent, :loop_webhook_url_builder)
    end)

    assert {:ok, %{"tools" => tools}} = StationTasks.tools(view, params(%{}))
    names = MapSet.new(tools, & &1["name"])

    for tool <-
          ~w(loop.sdk loop.build loop.create loop.list loop.get loop.webhook loop.pause loop.resume loop.delete) do
      assert MapSet.member?(names, tool)
    end

    # Pre-create a pending requested Loop for this Task to verify loop.create binds to it.
    {:ok, pending} =
      SalixAgent.Loops.request_task_loop(%{
        "tenant_id" => r.tenant_id,
        "group_id" => r.group_id,
        "agent_id" => r.agent_id,
        "task_conversation_id" => r.conversation_id,
        "trigger" => %{"events" => "PR review comments"}
      })

    assert {:ok, %{"error" => false, "content" => sdk_doc}} =
             StationTasks.tool_call(view, params(%{"tool" => "loop.sdk", "args" => %{}}))

    assert sdk_doc =~ "spinfoam.h"

    source = """
    #include "spinfoam.h"
    SF_MAIN sf_i64 main(void) { return 0; }
    """

    assert {:ok, %{"error" => false, "content" => build_json}} =
             StationTasks.tool_call(
               view,
               params(%{
                 "tool" => "loop.build",
                 "args" => %{"source" => source, "path" => "/loops/main.elf"}
               })
             )

    assert %{"state" => "succeeded", "path" => "/loops/main.elf"} = Jason.decode!(build_json)

    assert {:ok, %{"error" => false, "content" => create_json}} =
             StationTasks.tool_call(
               view,
               params(%{
                 "tool" => "loop.create",
                 "args" => %{"path" => "/loops/main.elf", "name" => "pr-watcher"}
               })
             )

    created = Jason.decode!(create_json)
    assert created["loop_id"] == pending["loop_id"]
    assert created["status"] == "active"

    assert {:ok, %{"error" => false, "content" => webhook_json}} =
             StationTasks.tool_call(
               view,
               params(%{
                 "tool" => "loop.webhook",
                 "args" => %{"loop_id" => pending["loop_id"], "action" => "enable"}
               })
             )

    webhooked = Jason.decode!(webhook_json)
    assert String.starts_with?(webhooked["webhook_url"], "https://hooks.test/loops/")

    assert {:ok, %{"error" => false, "content" => get_json}} =
             StationTasks.tool_call(
               view,
               params(%{"tool" => "loop.get", "args" => %{"loop_id" => pending["loop_id"]}})
             )

    got = Jason.decode!(get_json)
    assert got["loop_id"] == pending["loop_id"]
    assert got["webhook_url"] == webhooked["webhook_url"]

    assert {:ok, %{"error" => false, "content" => list_json}} =
             StationTasks.tool_call(view, params(%{"tool" => "loop.list", "args" => %{}}))

    assert [%{"loop_id" => loop_id}] = Jason.decode!(list_json)
    assert loop_id == pending["loop_id"]

    # Clean up the loop so no background loop lingers after test exit.
    assert {:ok, %{"error" => false}} =
             StationTasks.tool_call(
               view,
               params(%{"tool" => "loop.delete", "args" => %{"loop_id" => pending["loop_id"]}})
             )
  end

  test "sandbox tool calls do not expose session_id to schedule.create and refuse secondary slots calling loop.create",
       %{r: r, view: view} do
    session_id = SalixStore.Ids.new_session_id()
    set_worker_session_id!(r.agent_id, session_id)

    # Non-loop tools must NOT receive ctx.session_id even when the primary worker has one.
    assert {:ok, %{"tool" => "schedule.create", "error" => true, "content" => content}} =
             StationTasks.tool_call(
               view,
               params(%{
                 "tool" => "schedule.create",
                 "args" => %{
                   "prompt" => "should not schedule",
                   "run_at" => "2030-01-01T00:00:00Z"
                 }
               })
             )

    assert content =~ "session_id"

    # A secondary slot on a multi-session Task is refused from calling loop.* tools.
    assert :ok =
             StationTaskSessions.join(%{
               tenant_id: r.tenant_id,
               group_id: r.group_id,
               conversation_id: r.conversation_id,
               agent_id: r.agent_id,
               device_id: r.device_id,
               session: "ember:c-secondary",
               start: %{"slot" => "reviewer", "is_primary" => false}
             })

    assert {:ok, %{"error" => "forbidden", "message" => msg}} =
             StationTasks.tool_call(
               view,
               %{
                 "task" => r.conversation_id,
                 "session" => "ember:c-secondary",
                 "tool" => "loop.create",
                 "args" => %{"path" => "/loops/main.elf"}
               }
             )

    assert msg =~ "primary worker slot"
  end

  defp set_worker_session_id!(agent_id, session_id) do
    SystemsRuntime.Agent.update(Task, fn state ->
      participants =
        Enum.map(state.participants, fn
          %{"agent_id" => ^agent_id} = p ->
            Map.put(p, "payload", %{"session_id" => session_id})

          p ->
            p
        end)

      %{state | participants: participants}
    end)
  end
end
