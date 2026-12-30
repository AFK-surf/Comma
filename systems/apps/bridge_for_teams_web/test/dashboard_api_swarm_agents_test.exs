defmodule BridgeForTeamsWeb.DashboardAPISwarmAgentsTest do
  @moduledoc """
  The Agents API behind the React Agents page: the paged list with its role
  badges, one agent's detail (model, binding, Triage use, Router session),
  new internal agents and agents bound to a station with the station picker,
  model and prompt configuration, station rebind, archive with its Triage confirmation, and the
  Router session switch. Swarm admins write; a swarm member's write is refused
  with a denied audit; someone outside the swarm gets 404.
  """
  use BridgeForTeamsWeb.DashboardCase, async: false

  use SystemsClock.Test,
    scope: ["Elixir.SalixStore", "Elixir.BridgeForTeamsWeb", "Elixir.BridgeForTeams"]

  import Ecto.Query, only: [from: 2]

  alias BridgeForTeams.{Agents, Memberships, Observability, Projects, Repo}
  alias BridgeForTeams.Salix.Reconciler
  alias BridgeForTeams.Schema.{Agent, Project, ReconcileOutbox}

  setup %{conn: conn} do
    SalixStore.S3.Fake.reset()
    SalixAgent.TestSupport.configure_platform_models!()
    %{conn: conn, user: user, org: org} = register_and_log_in_user(%{conn: conn})
    # The swarm model pickers offer only models an account serves.
    serve_models!(org)
    {:ok, project} = Projects.create_project(org.id, %{"name" => "Acme", "slug" => "acme"})
    drain_all()
    %{conn: conn, user: user, org: org, project: project}
  end

  describe "list" do
    test "lists the Router; a Worker made before is not listed", %{
      conn: conn,
      org: org,
      project: project
    } do
      {:ok, router} = Agents.current_router(project)
      {:ok, _worker} = create_agent(project, %{"name" => "triage", "role" => "worker"})

      data = conn |> get(agents_path(org, project)) |> json_response(200) |> data()

      assert data["status"] == "ok"
      assert data["project"] == %{"id" => project.id, "name" => "Acme", "role" => "admin"}
      assert data["next_cursor"] == nil
      assert data["triage_href"] == "/orgs/#{org.slug}/triage"

      assert [%{"id" => id, "role" => "router", "lifecycle" => "active"}] = data["agents"]
      assert id == router.id
    end

    test "a Router's Task without a Worker runs on the swarm's Task agent, which no list shows",
         %{conn: conn, org: org, project: project} do
      {:ok, router} = Agents.current_router(project)
      group_id = project.salix_group_id

      assert {:ok, %{"created" => true, "conversation_id" => conversation_id}} =
               SalixIM.Provider.call_api(
                 router.salix_agent_id,
                 "internal",
                 "internal.task.create",
                 %{
                   "connect_id" => "internal",
                   "params" => %{
                     "runs_on" => %{"kind" => "default"},
                     "content" => "Summarize this week's notes."
                   }
                 }
               )

      task_agent = SalixAgent.TaskAgent.id(group_id)
      assert {:ok, ^task_agent} = SalixAgent.TaskAgent.get(group_id)

      assert {:ok, %{"participants" => participants}} =
               SalixIM.Conversations.list_group_conversation_participants(
                 group_id,
                 conversation_id
               )

      assert Enum.any?(participants, &(&1["agent_id"] == task_agent))

      data = conn |> get(agents_path(org, project)) |> json_response(200) |> data()
      assert Enum.map(data["agents"], & &1["id"]) == [router.id]
      assert {:ok, %{items: items}} = Agents.page_agents(project)
      refute Enum.any?(items, &(&1.salix_agent_id == task_agent))
    end
  end

  describe "detail" do
    test "shows a Worker made before as read-only history", %{
      conn: conn,
      org: org,
      project: project
    } do
      {:ok, agent} =
        create_agent(project, %{
          "name" => "worker-detail",
          "role" => "worker",
          "model" => %{"kind" => "catalog", "model" => "gpt-5.6-sol", "allow_paid" => false},
          "system_prompt" => "Summarize tickets."
        })

      data = conn |> get(agent_path(org, project, agent)) |> json_response(200) |> data()

      assert %{
               "id" => id,
               "name" => "worker-detail",
               "model" => "GPT-5.6 Sol",
               "system_prompt" => "Summarize tickets.",
               "runtime_id" => runtime_id,
               "read_only" => true
             } = data["agent"]

      assert id == agent.id
      assert runtime_id == agent.salix_agent_id
      assert data["router_session"] == nil
      assert data["triage_href"] == nil
    end

    test "an agent of another swarm, or an unknown one, is not found", %{
      conn: conn,
      org: org,
      project: project
    } do
      {:ok, other} = Projects.create_project(org.id, %{"name" => "Other", "slug" => "other"})
      drain_all()
      {:ok, foreign} = create_agent(other, %{"name" => "foreign", "role" => "worker"})

      for agent_id <- [foreign.id, SystemsRuntime.Proc.uuid(), "not-an-id"] do
        assert %{"error" => %{"code" => "agent_not_found"}} =
                 conn
                 |> get(agents_path(org, project, "/#{agent_id}"))
                 |> json_response(404)
      end
    end
  end

  describe "CMFT model" do
    test "a bound Monoid workspace shows the runtime and model the swarm names", %{
      conn: conn,
      org: org,
      project: project
    } do
      put_platform_router!(org.salix_tenant_id, "gpt-6.1-sol")
      {:ok, router} = Agents.current_router(project)

      assert %{"model" => "GPT-6.1 Sol", "model_platform_provided" => true} =
               agent_detail(conn, org, project, router)

      for {config, shown} <- [
            {%{}, "Workspace or station default"},
            {%{"runtime" => "codex"}, "codex (workspace or station default)"},
            {%{"runtime" => "agy"}, "agy (workspace or station default)"},
            {%{"model" => "gpt-6.2-sol"}, "gpt-6.2-sol"},
            {%{"runtime" => "codex", "model" => "gpt-6.2-sol"}, "codex / gpt-6.2-sol"},
            {%{"runtime" => "agy", "model" => "gemini-4-neon"}, "agy / gemini-4-neon"}
          ] do
        cmft!(project, config, "full")

        assert %{"model" => ^shown, "model_platform_provided" => false} =
                 agent_detail(conn, org, project, router)
      end
    end

    test "a workspace that runs Workers only keeps the Router in the cloud, not its Workers", %{
      conn: conn,
      org: org,
      project: project
    } do
      put_platform_router!(org.salix_tenant_id, "gpt-6.1-sol")
      {:ok, router} = Agents.current_router(project)
      {:ok, worker} = create_agent(project, %{"name" => "free", "role" => "worker"})
      cmft!(project, %{}, "workers_only")

      assert %{"model" => "GPT-6.1 Sol", "model_platform_provided" => true} =
               agent_detail(conn, org, project, router)

      assert %{"model" => "Workspace or station default", "model_platform_provided" => false} =
               agent_detail(conn, org, project, worker)
    end

    test "a managed station runs claude unless the swarm names a model", %{
      conn: conn,
      org: org,
      project: project
    } do
      {:ok, router} = Agents.current_router(project)
      project = cmft!(project, %{})

      assert %{"model" => "claude (station default)", "model_platform_provided" => false} =
               agent_detail(conn, org, project, router)

      cmft!(project, %{"model" => "claude-opus-5-5"})

      assert %{"model" => "claude / claude-opus-5-5", "model_platform_provided" => false} =
               agent_detail(conn, org, project, router)
    end

    test "only the swarm's canonical Router runs on CMFT", %{
      conn: conn,
      org: org,
      project: project
    } do
      put_platform_router!(org.salix_tenant_id, "gpt-6.1-sol")
      {:ok, router} = Agents.current_router(project)
      {:ok, second} = create_agent(project, %{"name" => "router-2", "role" => "router"})
      project = cmft!(project, %{})

      assert %{"model" => "claude (station default)"} = agent_detail(conn, org, project, router)

      assert %{"model" => "GPT-6.1 Sol", "model_platform_provided" => true} =
               agent_detail(conn, org, project, second)
    end

    test "a project that is not active keeps the cloud model", %{
      conn: conn,
      org: org,
      project: project
    } do
      put_platform_router!(org.salix_tenant_id, "gpt-6.1-sol")
      {:ok, router} = Agents.current_router(project)
      project |> cmft!(%{}) |> Ecto.Changeset.change(status: "paused") |> Repo.update!()

      assert %{"model" => "GPT-6.1 Sol", "model_platform_provided" => true} =
               agent_detail(conn, org, project, router)
    end

    test "a Worker made before runs on CMFT unless archived or bound to its own station", %{
      conn: conn,
      org: org,
      project: project
    } do
      model = %{"kind" => "catalog", "model" => "gpt-5.6-sol", "allow_paid" => false}

      {:ok, free} =
        create_agent(project, %{"name" => "free", "role" => "worker", "model" => model})

      {:ok, archived} =
        create_agent(project, %{"name" => "archived", "role" => "worker", "model" => model})

      {:ok, bound} =
        create_agent(project, %{
          "name" => "bound",
          "role" => "worker",
          "model" => model,
          "station_binding" => %{
            "runs_on" => %{"kind" => "station", "device_id" => "dev-own"},
            "model" => %{"kind" => "runtime", "provider" => "codex"}
          }
        })

      _ = SalixAgent.AgentControl.archive_any(archived.salix_agent_id, org.salix_tenant_id)
      assert %{"lifecycle" => "archived"} = agent_detail(conn, org, project, archived)
      cloud = %{"model" => "GPT-5.6 Sol", "model_platform_provided" => false}
      assert cloud == Map.take(agent_detail(conn, org, project, bound), Map.keys(cloud))
      project = cmft!(project, %{})

      assert %{"model" => "claude (station default)"} = agent_detail(conn, org, project, free)

      for agent <- [archived, bound],
          do: assert(cloud == Map.take(agent_detail(conn, org, project, agent), Map.keys(cloud)))
    end
  end

  describe "Router session" do
    test "an admin starts a fresh canonical session; a stale one is refused", %{
      conn: conn,
      org: org,
      project: project
    } do
      {:ok, router} = create_agent(project, %{"name" => "router-detail", "role" => "router"})
      {:ok, before} = SalixAgent.Control.get(router.salix_agent_id, org.salix_tenant_id)
      old = before["router_session_id"]

      assert %{"router_session" => %{"status" => "ok", "id" => ^old}} =
               conn |> get(agent_path(org, project, router)) |> json_response(200) |> data()

      assert %{"router_session_id" => new, "notice" => "Started a new canonical Router session."} =
               SystemsRuntime.Task.async(fn ->
                 post(conn, agent_path(org, project, router, "/router-session"), %{
                   "expected_session_id" => old
                 })
               end)
               |> settled_await()
               |> json_response(200)
               |> data()

      assert new != old
      {:ok, after_switch} = SalixAgent.Control.get(router.salix_agent_id, org.salix_tenant_id)
      assert after_switch["router_session_id"] == new

      assert [audit] =
               Observability.list_audit_logs(org.id,
                 action: "agent.router_session_switched",
                 result: "ok"
               )

      assert audit.resource_id == router.id
      assert audit.redacted_diff["router_session_id"] == %{"from" => old, "to" => new}

      assert %{"error" => %{"code" => "stale_router_session", "details" => details}} =
               SystemsRuntime.Task.async(fn ->
                 post(conn, agent_path(org, project, router, "/router-session"), %{
                   "expected_session_id" => old
                 })
               end)
               |> settled_await()
               |> json_response(409)

      assert details["router_session_id"] == new
    end

    test "a swarm member cannot switch it; the attempt is audited", %{
      org: org,
      project: project
    } do
      {:ok, router} = create_agent(project, %{"name" => "router-read-only", "role" => "router"})
      {:ok, before} = SalixAgent.Control.get(router.salix_agent_id, org.salix_tenant_id)
      {member_conn, member} = member_conn(org, project)

      assert %{"error" => %{"code" => "forbidden"}} =
               member_conn
               |> post(agent_path(org, project, router, "/router-session"), %{
                 "expected_session_id" => before["router_session_id"]
               })
               |> json_response(403)

      {:ok, unchanged} = SalixAgent.Control.get(router.salix_agent_id, org.salix_tenant_id)
      assert unchanged["router_session_id"] == before["router_session_id"]

      assert [audit] =
               Observability.list_audit_logs(org.id,
                 action: "agent.router_session_switched",
                 result: "denied"
               )

      assert audit.actor_user_id == member.id
    end
  end

  describe "new agent" do
    test "creating, moving, changing or archiving a Worker answers 410 workers_retired", %{
      conn: conn,
      org: org,
      project: project
    } do
      {:ok, router} = Agents.current_router(project)
      {:ok, worker} = create_agent(project, %{"name" => "kept", "role" => "worker"})

      writes = [
        {:post, agents_path(org, project),
         %{"name" => "New", "target" => %{"kind" => "cloud_vm"}}},
        {:put, agent_path(org, project, worker, "/runtime"),
         %{"expected_binding_revision" => 0, "target" => %{"kind" => "cloud_vm"}}},
        {:patch, agent_path(org, project, worker), %{"system_prompt" => "Changed."}},
        {:post, agent_path(org, project, worker, "/archive"), %{}},
        {:post, agent_path(org, project, router, "/archive"), %{}}
      ]

      for {method, path, body} <- writes do
        assert %{"error" => %{"code" => "workers_retired"}} =
                 conn |> dispatch(@endpoint, method, path, body) |> json_response(410)
      end

      ids = Enum.map(Agents.list_agents(project.id), & &1.id)
      assert router.id in ids
      assert worker.id in ids
    end

    test "a swarm member reads the list but cannot create or open the pickers", %{
      org: org,
      project: project
    } do
      {member_conn, member} = member_conn(org, project)

      assert %{"project" => %{"role" => "user"}, "agents" => [_router]} =
               member_conn |> get(agents_path(org, project)) |> json_response(200) |> data()

      assert %{"error" => %{"message" => "Only Agent Swarm admins can manage agents."}} =
               member_conn
               |> post(agents_path(org, project), %{"type" => "internal", "name" => "forged"})
               |> json_response(403)

      assert member_conn |> get(agents_path(org, project, "/targets")) |> json_response(403)

      refute Enum.any?(Agents.list_agents(project.id), &(&1.salix["name"] == "forged"))

      assert [audit] = Observability.list_audit_logs(org.id, action: "agent.created")
      assert audit.actor_user_id == member.id
      assert audit.result == "denied"
      assert audit.reason_class == "forbidden"
      assert audit.resource_type == "agent"
      assert is_nil(audit.resource_id)
      assert audit.metadata["project_id"] == project.id
    end
  end

  describe "configure" do
    test "saves a catalog model and prompt with an audit that keeps the prompt out", %{
      conn: conn,
      org: org,
      project: project,
      user: admin
    } do
      anthropic =
        Enum.find(
          SalixAgent.Models.listed(),
          &(&1["vendor"] == "anthropic" and Map.has_key?(&1["routes"], "claude"))
        ) || raise("no listed anthropic model with claude route found")

      opus_id = anthropic["id"]
      opus_key = "catalog:#{opus_id}"
      opus = %{"kind" => "catalog", "model" => opus_id, "allow_paid" => false}
      {:ok, agent} = Agents.current_router(project)

      config =
        conn |> get(agent_path(org, project, agent, "/config")) |> json_response(200) |> data()

      assert config["available"] == true
      assert config["model_key"] == ""
      assert config["prompt_editable"] == true

      assert %{"key" => "", "choice" => nil, "label" => "Default (" <> _} =
               hd(config["models"])

      assert %{"key" => ^opus_key, "group" => "Anthropic"} =
               Enum.find(config["models"], &(&1["choice"] == opus))

      assert %{"notice" => "Agent configuration saved."} =
               conn
               |> patch(agent_path(org, project, agent), %{
                 "model" => opus,
                 "system_prompt" => "Be helpful."
               })
               |> json_response(200)
               |> data()

      {:ok, reloaded} = Agents.get_agent(agent.id)
      assert reloaded.role == "router"
      assert reloaded.salix["model"] == opus
      assert reloaded.salix["router_system_prompt"] == "Be helpful."

      assert %{"model_key" => ^opus_key, "system_prompt" => "Be helpful."} =
               conn
               |> get(agent_path(org, project, agent, "/config"))
               |> json_response(200)
               |> data()

      refute Repo.exists?(
               from(o in ReconcileOutbox,
                 where:
                   o.aggregate == "agent" and o.aggregate_id == ^reloaded.id and
                     o.op == "update_agent"
               )
             )

      assert [audit] = Observability.list_audit_logs(org.id, action: "agent.config_updated")
      assert audit.actor_user_id == admin.id
      assert audit.resource_id == agent.id
      refute Map.has_key?(audit.redacted_diff, "role")
      refute Repo.get!(Agent, agent.id).salix["system_prompt"]

      assert audit.redacted_diff["instructions_configured"] == %{
               "from" => "false",
               "to" => "true"
             }

      refute inspect(audit) =~ "Be helpful."
    end

    test "names a current allowed choice that no enabled account serves", %{
      conn: conn,
      org: org,
      project: project
    } do
      anthropic =
        Enum.find(
          SalixAgent.Models.listed(),
          &(&1["vendor"] == "anthropic" and Map.has_key?(&1["routes"], "claude"))
        ) || raise("no listed anthropic model with claude route found")

      opus = %{"kind" => "catalog", "model" => anthropic["id"], "allow_paid" => false}

      {:ok, agent} =
        create_agent(project, %{"name" => "Router", "role" => "router", "model" => opus})

      tenant = org.salix_tenant_id
      {:ok, %{"accounts" => accounts}} = SalixAgent.AccountPool.list(tenant)
      claude = Enum.find(accounts, &((&1["source"] || &1["provider"]) == "claude"))
      assert {:ok, _} = SalixAgent.AccountPool.delete(tenant, claude["id"], claude["version"])

      config =
        conn |> get(agent_path(org, project, agent, "/config")) |> json_response(200) |> data()

      assert [%{"disabled" => true, "label" => label}] =
               Enum.filter(config["models"], &(&1["choice"] == opus))

      assert label =~ "(current; no enabled account serves it)"
    end

    test "shows a choice the allowed models exclude without letting it be chosen again", %{
      conn: conn,
      org: org,
      project: project
    } do
      current = %{"kind" => "catalog", "model" => "deepseek-chat-v3.1", "allow_paid" => false}
      # The picker offers an allowed model only while an account serves it.
      allowed = %{"kind" => "catalog", "model" => "gpt-5.6-sol", "allow_paid" => false}

      {:ok, agent} =
        create_agent(project, %{"name" => "Router", "role" => "router", "model" => current})

      {:ok, org} = BridgeForTeams.Orgs.update_org(org, %{"allowed_models" => [allowed]})

      config =
        conn |> get(agent_path(org, project, agent, "/config")) |> json_response(200) |> data()

      assert Enum.map(config["models"], & &1["choice"]) == [nil, current, allowed]

      assert %{
               "disabled" => true,
               "label" => "DeepSeek V3.1 (current; unavailable for selection)"
             } = Enum.at(config["models"], 1)

      # Saving the prompt alone keeps the model; the excluded choice is refused.
      assert conn
             |> patch(agent_path(org, project, agent), %{"system_prompt" => "Route politely."})
             |> json_response(200)

      assert %{"error" => %{"message" => "Choose a model from the list before saving."}} =
               conn
               |> patch(agent_path(org, project, agent), %{"model" => current})
               |> json_response(422)

      {:ok, unchanged} = Agents.get_agent(agent.id)
      assert unchanged.salix["model"] == current

      assert conn
             |> patch(agent_path(org, project, agent), %{"model" => allowed})
             |> json_response(200)

      {:ok, changed} = Agents.get_agent(agent.id)
      assert changed.salix["model"] == allowed

      # `null` follows the platform model of the role again.
      assert conn
             |> patch(agent_path(org, project, agent), %{"model" => nil})
             |> json_response(200)

      {:ok, following} = Agents.get_agent(agent.id)
      refute following.salix["model"]
    end

    test "a Router on the platform Router keeps it until an admin picks another model, for good",
         %{conn: conn, org: org, project: project} do
      codex =
        Enum.find(SalixAgent.Models.listed(), &Map.has_key?(&1["routes"], "codex")) ||
          raise("no listed codex model found")

      sol_id = codex["id"]
      sol_name = codex["name"] || sol_id
      sol_key = "catalog:#{sol_id}"
      sol_platform_key = "catalog:#{sol_id}+platform"
      sol_platform_label = "#{sol_name} (provided by the platform)"
      tenant = org.salix_tenant_id
      put_platform_router!(tenant, sol_id)
      marked = %{"kind" => "catalog", "model" => sol_id, "platform" => true}
      {:ok, agent} = Agents.current_router(project)
      assert agent.salix["model"] == marked

      assert %{"agent" => %{"model" => ^sol_name, "model_platform_provided" => true}} =
               conn |> get(agent_path(org, project, agent)) |> json_response(200) |> data()

      config =
        conn |> get(agent_path(org, project, agent, "/config")) |> json_response(200) |> data()

      assert config["platform_provided"] == true
      assert config["model_key"] == sol_platform_key

      assert %{
               "disabled" => true,
               "group" => "Platform",
               "label" => ^sol_platform_label
             } = Enum.find(config["models"], &(&1["key"] == config["model_key"]))

      assert %{"choice" => plain} =
               Enum.find(config["models"], &(&1["key"] == sol_key))

      # Saving with the model untouched keeps the mark.
      assert conn
             |> patch(agent_path(org, project, agent), %{"system_prompt" => "Route politely."})
             |> json_response(200)

      assert {:ok, %{"model" => ^marked}} = SalixAgent.Control.get(agent.salix_agent_id, tenant)

      # A request that carries the mark is refused.
      assert %{"error" => %{"code" => "invalid_model"}} =
               conn
               |> patch(agent_path(org, project, agent), %{"model" => marked})
               |> json_response(422)

      # Another model leaves the platform Router, and the org cannot go back.
      assert %{"agent" => %{"model_platform_provided" => false}} =
               conn
               |> patch(agent_path(org, project, agent), %{"model" => plain})
               |> json_response(200)
               |> data()

      assert {:ok, %{"model" => ^plain}} = SalixAgent.Control.get(agent.salix_agent_id, tenant)

      assert conn
             |> patch(agent_path(org, project, agent), %{"model" => marked})
             |> json_response(422)

      assert %{"platform_provided" => false, "model_key" => ^sol_key} =
               conn
               |> get(agent_path(org, project, agent, "/config"))
               |> json_response(200)
               |> data()
    end

    test "a platform Router that allows pay-per-use is still only the platform's row",
         %{conn: conn, org: org, project: project} do
      put_platform_router!(org.salix_tenant_id, "gpt-5.6-sol", %{"allow_paid" => true})

      marked = %{
        "kind" => "catalog",
        "model" => "gpt-5.6-sol",
        "platform" => true,
        "allow_paid" => true
      }

      {:ok, agent} = Agents.current_router(project)
      assert agent.salix["model"] == marked

      config =
        conn |> get(agent_path(org, project, agent, "/config")) |> json_response(200) |> data()

      assert config["model_key"] == "catalog:gpt-5.6-sol+paid+platform"

      # Only the disabled Platform row carries the mark; no offered row does.
      assert [%{"disabled" => true, "group" => "Platform"}] =
               Enum.filter(config["models"], &(&1["choice"]["platform"] == true))

      assert %{"error" => %{"code" => "invalid_model"}} =
               conn
               |> patch(agent_path(org, project, agent), %{"model" => marked})
               |> json_response(422)
    end

    test "a swarm member cannot read the catalog or configure; the attempt is audited", %{
      org: org,
      project: project
    } do
      {:ok, agent} = create_agent(project, %{"name" => "cfg3", "role" => "worker"})
      {member_conn, member} = member_conn(org, project)

      assert member_conn |> get(agent_path(org, project, agent, "/config")) |> json_response(403)

      assert member_conn
             |> patch(agent_path(org, project, agent), %{"system_prompt" => "forged"})
             |> json_response(403)

      assert [audit] =
               Observability.list_audit_logs(org.id,
                 action: "agent.config_updated",
                 result: "denied"
               )

      assert audit.actor_user_id == member.id
    end
  end

  describe "instructions" do
    test "the Router's own instructions win over the shared prompt and replace it when saved", %{
      conn: conn,
      org: org,
      project: project
    } do
      {:ok, agent} =
        create_agent(project, %{
          "name" => "Router",
          "role" => "router",
          "system_prompt" => "Shared rules."
        })

      {:ok, _record} =
        BridgeForTeams.Salix.Client.impl().configure_agent(
          agent.salix_agent_id,
          org.salix_tenant_id,
          %{"router_system_prompt" => "Imported rules."}
        )

      assert %{"system_prompt" => "Imported rules."} =
               conn
               |> get(agent_path(org, project, agent, "/config"))
               |> json_response(200)
               |> data()

      assert %{"agent" => %{"system_prompt" => "Edited rules."}} =
               conn
               |> patch(agent_path(org, project, agent), %{"system_prompt" => "Edited rules."})
               |> json_response(200)
               |> data()

      {:ok, reloaded} = Agents.get_agent(agent.id)
      assert reloaded.salix["router_system_prompt"] == "Edited rules."
      assert reloaded.salix["system_prompt"] == "Shared rules."

      # Clearing them would only bring the shared prompt back.
      assert %{"error" => %{"details" => %{"fields" => %{"system_prompt" => [_message]}}}} =
               conn
               |> patch(agent_path(org, project, agent), %{"system_prompt" => ""})
               |> json_response(422)
    end

    test "an org admin who is not an owner changes the model but not the instructions", %{
      org: org,
      project: project
    } do
      gpt5 = %{"kind" => "catalog", "model" => "gpt-5", "allow_paid" => false}
      {:ok, agent} = Agents.current_router(project)
      admin = user_fixture()
      {:ok, _} = Memberships.put_org_member(org.id, admin.id, "admin")
      admin_conn = log_in_user(build_conn(), admin)

      config =
        admin_conn
        |> get(agent_path(org, project, agent, "/config"))
        |> json_response(200)
        |> data()

      assert config["prompt_editable"] == false

      # The form sends the prompt it showed; unchanged, it is not a change.
      assert admin_conn
             |> patch(agent_path(org, project, agent), %{
               "model" => gpt5,
               "system_prompt" => config["system_prompt"]
             })
             |> json_response(200)

      assert admin_conn
             |> patch(agent_path(org, project, agent), %{"system_prompt" => "Forged."})
             |> json_response(403)

      {:ok, reloaded} = Agents.get_agent(agent.id)
      assert reloaded.salix["model"] == gpt5
      refute reloaded.salix["router_system_prompt"] == "Forged."

      assert [audit] =
               Observability.list_audit_logs(org.id,
                 action: "agent.config_updated",
                 result: "denied"
               )

      assert audit.actor_user_id == admin.id
    end
  end

  describe "archive" do
    test "a swarm member cannot archive; the attempt is audited", %{org: org, project: project} do
      {:ok, agent} = create_agent(project, %{"name" => "kept", "role" => "worker"})
      {member_conn, member} = member_conn(org, project)

      assert member_conn
             |> post(agent_path(org, project, agent, "/archive"))
             |> json_response(403)

      assert Enum.any?(Agents.list_agents(project.id), &(&1.id == agent.id))

      assert [audit] =
               Observability.list_audit_logs(org.id, action: "agent.archived", result: "denied")

      assert audit.actor_user_id == member.id
    end
  end

  describe "visibility" do
    test "an admin cannot write to an agent of another swarm in the org", %{
      conn: conn,
      org: org,
      project: project
    } do
      {:ok, other} = Projects.create_project(org.id, %{"name" => "Other", "slug" => "other"})
      drain_all()
      {:ok, foreign} = create_agent(other, %{"name" => "foreign", "role" => "worker"})
      {:ok, router} = Agents.current_router(other)
      {:ok, before} = SalixAgent.Control.get(router.salix_agent_id, org.salix_tenant_id)

      writes = [
        {:patch, agent_path(org, project, router), %{"system_prompt" => "Hijacked."}},
        {:post, agent_path(org, project, router, "/router-session"),
         %{"expected_session_id" => before["router_session_id"]}}
      ]

      for {method, path, body} <- writes do
        assert %{"error" => %{"code" => "agent_not_found"}} =
                 conn
                 |> dispatch(@endpoint, method, path, body)
                 |> json_response(404)
      end

      {:ok, kept} = SalixAgent.Control.get(router.salix_agent_id, org.salix_tenant_id)
      refute kept["system_prompt"] == "Hijacked."
      assert Enum.any?(Agents.list_agents(other.id), &(&1.id == foreign.id))
      {:ok, after_writes} = SalixAgent.Control.get(router.salix_agent_id, org.salix_tenant_id)
      assert after_writes["router_session_id"] == before["router_session_id"]

      for action <-
            ~w(agent.config_updated agent.router_session_switched) do
        assert Observability.list_audit_logs(org.id, action: action) == []
      end
    end

    test "an org member without a grant, or an outsider, gets 404", %{org: org, project: project} do
      {:ok, agent} = create_agent(project, %{"name" => "private", "role" => "worker"})
      plain = user_fixture()
      {:ok, _} = Memberships.put_org_member(org.id, plain.id, "member")

      for path <- [agents_path(org, project), agent_path(org, project, agent)] do
        assert %{"error" => %{"code" => "project_not_found"}} =
                 build_conn() |> log_in_user(plain) |> get(path) |> json_response(404)

        assert %{"error" => %{"code" => "org_not_found"}} =
                 build_conn() |> log_in_user(user_fixture()) |> get(path) |> json_response(404)
      end
    end
  end

  # The platform admin's save (`SalixAgent.PlatformRouter`): a platform API
  # key that serves the model, the record, and the tenant's Routers marked.
  defp put_platform_router!(tenant, model, attrs \\ %{}) do
    {:ok, key} =
      SalixAgent.AccountPool.create(SalixAgent.AccountPool.platform_tenant(), %{
        "credential_kind" => "provider_api_key",
        "source" => "openrouter",
        "api_key" => "sk-or-v1-platform-router-0000"
      })

    on_exit(fn ->
      SalixAgent.SubscriptionStore.query("DELETE FROM subscription_accounts WHERE id=$1", [
        key["id"]
      ])

      SalixAgent.PlatformRouter.delete(tenant)
    end)

    {:ok, _} =
      SalixAgent.PlatformRouter.put(
        tenant,
        Map.merge(%{"model" => model, "billing" => "record"}, attrs)
      )

    {:ok, _count} = SalixAgent.PlatformRouter.apply(tenant)
    :ok
  end

  defp agent_detail(conn, org, project, agent),
    do:
      conn
      |> get(agent_path(org, project, agent))
      |> json_response(200)
      |> data()
      |> Map.fetch!("agent")

  # The swarm runs on CMFT: on a bound Monoid workspace in `workspace_mode`,
  # or on a managed station without one.
  defp cmft!(project, config, workspace_mode \\ nil) do
    {:ok, project} =
      project
      |> Project.cmft_changeset(%{"execution_mode" => "cmft", "cmft_config" => config})
      |> Repo.update()

    if workspace_mode do
      {:ok, project} =
        project
        |> Project.cmft_workspace_changeset(%{
          "cmft_workspace_device_id" => "dev-workspace",
          "cmft_workspace_mode" => workspace_mode
        })
        |> Repo.update()

      project
    else
      project
    end
  end

  defp agents_path(org, project, rest \\ ""),
    do: "/dashboard/api/v1/orgs/#{org.slug}/projects/#{project.id}/agents#{rest}"

  defp agent_path(org, project, agent, rest \\ ""),
    do: agents_path(org, project, "/#{agent.id}#{rest}")

  defp data(%{"data" => data}), do: data

  defp member_conn(org, project) do
    member = user_fixture()
    {:ok, _} = Memberships.put_org_member(org.id, member.id, "member")
    {:ok, _} = Memberships.put_project_member(project.id, member.id, "user")
    {log_in_user(build_conn(), member), member}
  end

  defp create_agent(project, attrs) do
    create =
      if attrs["role"] == "worker",
        do: &BridgeForTeams.TestSupport.LegacyWorker.create/2,
        else: &Agents.create_agent/2

    with {:ok, agent} <- create.(project.id, attrs) do
      drain_all()
      Agents.get_agent(agent.id)
    end
  end

  defp drain_all do
    case Reconciler.drain_once() do
      {:ok, 0} -> :ok
      {:ok, _} -> drain_all()
    end
  end
end
