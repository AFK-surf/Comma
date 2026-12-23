defmodule CommaWeb.TeamModelPolicyTest do
  use ExUnit.Case, async: false
  import Plug.Test
  import Plug.Conn

  alias Comma.Data.ExternalOperation
  alias Comma.{Repo, TeamWorkspaces, Workspaces}
  alias CommaWeb.Router
  alias SalixAgent.{AccountPool, AgentModel, Control, LlmResolver, SubscriptionStore, TaskModel}
  alias SalixIM.{Conversations, TaskCardProjection}

  # Two catalog models: the org first allows A, then only B.
  @a %{"kind" => "catalog", "model" => "gpt-5.5", "allow_paid" => false}
  @b %{"kind" => "catalog", "model" => "gpt-5.2", "allow_paid" => false}

  setup do
    comma_owner = CommaWeb.TestRepoSandbox.start_owner!(:transaction)
    unless SystemsRuntime.Proc.whereis(BillingCore.Repo), do: start_supervised!(BillingCore.Repo)
    billing_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(BillingCore.Repo, shared: true)

    prev_backend = SystemsRuntime.get_env(:salix_store, :s3_backend)
    prev_client = SystemsRuntime.get_env(:comma_core, :salix_client)
    prev_ports = SystemsRuntime.get_env(:salix_agent, :agent_management_ports)
    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
    SystemsRuntime.put_env(:comma_core, :salix_client, CommaWeb.SalixClient)
    # What `CommaWeb.Application` installs, whatever an earlier suite left.
    SystemsRuntime.put_env(:salix_agent, :agent_management_ports, CommaWeb.AgentManagement)

    if SystemsRuntime.Proc.whereis(SalixStore.S3.Fake),
      do: SalixStore.S3.Fake.reset(),
      else: start_supervised!(SalixStore.S3.Fake)

    SalixAgent.TestSupport.configure_platform_models!()

    {:ok, profile} =
      AccountPool.create(AccountPool.platform_tenant(), %{
        "credential_kind" => "provider_api_key",
        "source" => "openai",
        "api_key" => "sk-test-team-cloud-0123456789"
      })

    on_exit(fn ->
      SubscriptionStore.query("DELETE FROM subscription_accounts WHERE id=$1", [profile["id"]])
      restore(:salix_store, :s3_backend, prev_backend)
      restore(:comma_core, :salix_client, prev_client)
      restore(:salix_agent, :agent_management_ports, prev_ports)
      Ecto.Adapters.SQL.Sandbox.stop_owner(billing_owner)

      if SystemsRuntime.Proc.whereis(BillingCore.Repo),
        do: Ecto.Adapters.SQL.Sandbox.mode(BillingCore.Repo, :auto)

      CommaWeb.TestRepoSandbox.stop_owner(comma_owner)
    end)

    {user, token} = create_user_and_token!("policy")
    org_id = unique("org_policy")
    workspace = ready_team_workspace!(user, org_id)
    %{user: user, token: token, org_id: org_id, workspace: workspace}
  end

  test "a cloud Task uses the org choice and platform credentials without a personal profile",
       ctx do
    choice = Map.put(@b, "reasoning_effort", "high")
    project!(ctx.org_id, 2, %{"allowed_models" => [choice], "default_task_model" => choice})
    base = "/v1/comma/workspaces/#{ctx.workspace["id"]}"

    assert %{"accounts" => []} =
             call(:get, base <> "/subscription-accounts?view=profiles", ctx.token) |> json(200)

    assert %{"task_model" => %{"selection" => %{"model" => "gpt-5.2"}}} =
             call(:get, base <> "/agent-models", ctx.token) |> json(200)

    assert %{"cloud_task_model_ids" => ["gpt-5.2"]} =
             call(:get, base <> "/agent-models", ctx.token) |> json(200)

    start_task = fn key, model ->
      call(:post, base <> "/tasks", ctx.token, %{
        "client_request_id" => key,
        "text" => "Plan the offsite",
        "model" => model
      })
    end

    assert %{"error" => "model_not_allowed_by_org"} =
             start_task.("disallowed-model", %{"id" => @a["model"]}) |> json(403)

    assert %{"error" => "model_not_allowed_by_org"} =
             start_task.("disallowed-effort", %{"id" => @b["model"], "effort" => "low"})
             |> json(403)

    assert %{"task_id" => task_id, "group_id" => group_id} =
             start_task.("org-model", %{"id" => @b["model"]}) |> json(201)

    assert {:ok, task} = Conversations.get_group_conversation(group_id, task_id)
    assert TaskCardProjection.task_session_model(task) == choice

    worker = %{
      "role" => "worker",
      "group_id" => group_id,
      "tenant_id" => ctx.workspace["salix_tenant_id"]
    }

    assert {:ok,
            %{
              "model" => "gpt-5.2",
              "reasoning_effort" => "high",
              "credential_scope" => "platform"
            }} =
             LlmResolver.session_llm(choice, worker)

    assert %{"task_id" => builtin_id} =
             start_task.("builtin-model", %{"kind" => "platform"}) |> json(201)

    assert {:ok, builtin} = Conversations.get_group_conversation(group_id, builtin_id)

    assert TaskCardProjection.task_session_model(builtin) == %{
             "kind" => "platform",
             "tier" => "worker"
           }
  end

  test "the org's allowed list limits what a Team Workspace lists and stores", ctx do
    project!(ctx.org_id, 2, %{"allowed_models" => [@b, Map.put(@a, "profile_id", "prf_org")]})
    base = "/v1/comma/workspaces/#{ctx.workspace["id"]}"

    models = call(:get, base <> "/agent-models", ctx.token) |> json(200)

    # A choice that pins a Profile is never the Team Workspace's to run.
    assert models["org_model_policy"] == %{
             "restricted" => true,
             "allowed_models" => [@b],
             "default_router_model" => nil,
             "default_task_model" => nil
           }

    catalog =
      call(:get, "/v1/comma/model-catalog?workspace_id=#{ctx.workspace["id"]}", ctx.token)
      |> json(200)

    assert Enum.map(catalog["models"], & &1["id"]) == ["gpt-5.2"]

    router = base <> "/agents/#{ctx.workspace["router_agent_id"]}/model"

    for selection <- [@a, Map.put(@b, "profile_id", "prf_personal")] do
      assert %{"error" => "model_not_allowed_by_org"} =
               call(:put, router, ctx.token, %{"selection" => selection}) |> json(403)

      assert %{"error" => "model_not_allowed_by_org"} =
               call(:put, base <> "/task-model", ctx.token, %{"selection" => selection})
               |> json(403)
    end

    assert {:ok, record} = router_record(ctx.workspace)
    refute record["model"]
    assert {:ok, nil} = TaskModel.get(ctx.workspace["default_group_id"])

    # An allowed model at any effort, and Comma's built-in model, are stored.
    high = Map.put(@b, "reasoning_effort", "high")

    assert %{"selection" => %{"model" => "gpt-5.2"}} =
             call(:put, router, ctx.token, %{"selection" => high}) |> json(200)

    assert {:ok, %{"model" => ^high}} = router_record(ctx.workspace)

    assert %{"selection" => %{"kind" => "builtin"}} =
             call(:put, base <> "/task-model", ctx.token, %{"selection" => %{"kind" => "builtin"}})
             |> json(200)
  end

  test "a standard Workspace is not governed", ctx do
    standard = Comma.WorkspaceTestSupport.create_ready_workspace!(ctx.user)

    own_id =
      SalixAgent.Models.listed()
      |> Enum.find(&Map.has_key?(&1["routes"], "codex"))
      |> Map.fetch!("id")

    own = %{"kind" => "catalog", "model" => own_id, "allow_paid" => false}
    router = "/v1/comma/workspaces/#{standard["id"]}/agents/#{standard["router_agent_id"]}/model"

    # A standard Workspace's choices run on its own Profiles: without one
    # that serves the model, the setting is refused, not stored.
    assert %{"error" => "model_not_served"} =
             call(:put, router, ctx.token, %{"selection" => own}) |> json(400)

    SalixAgent.TestSupport.subscription!(standard["salix_tenant_id"], "codex")
    project!(ctx.org_id, 2, %{"allowed_models" => [@b]})
    base = "/v1/comma/workspaces/#{standard["id"]}"

    models = call(:get, base <> "/agent-models", ctx.token) |> json(200)
    refute Map.has_key?(models, "org_model_policy")

    catalog =
      call(:get, "/v1/comma/model-catalog?workspace_id=#{standard["id"]}", ctx.token)
      |> json(200)

    assert length(catalog["models"]) == length(SalixAgent.Models.list())
    assert Enum.find(catalog["models"], &(&1["id"] == own_id))["listed"] == true
    assert Enum.find(catalog["models"], &(&1["id"] == "gpt-4o"))["listed"] == false

    unscoped = call(:get, "/v1/comma/model-catalog", ctx.token) |> json(200)
    assert length(unscoped["models"]) == length(SalixAgent.Models.list())
    assert Enum.find(unscoped["models"], &(&1["id"] == own_id))["listed"] == true
    assert Enum.find(unscoped["models"], &(&1["id"] == "gpt-4o"))["listed"] == false

    assert call(:put, router, ctx.token, %{"selection" => own}) |> json(200)
    {:ok, record} = router_record(standard)
    assert {:ok, ^own, :pinned} = AgentModel.choice(record)
  end

  test "a model the org takes out of its allowed list stops running at the next round", ctx do
    base = "/v1/comma/workspaces/#{ctx.workspace["id"]}"
    group_id = ctx.workspace["default_group_id"]
    router = base <> "/agents/#{ctx.workspace["router_agent_id"]}/model"

    # No org limit yet: the member picks A for the Router and for Tasks.
    project!(ctx.org_id, 2, %{})
    call(:put, router, ctx.token, %{"selection" => @a}) |> json(200)
    call(:put, base <> "/task-model", ctx.token, %{"selection" => @a}) |> json(200)
    {:ok, record} = router_record(ctx.workspace)
    assert {:ok, @a, :pinned} = AgentModel.choice(record)

    # The org allows only B and makes it its defaults. The stored choices stay.
    project!(ctx.org_id, 3, %{
      "allowed_models" => [@b],
      "default_router_model" => @b,
      "default_task_model" => @b
    })

    assert {:ok, %{"model" => @a}} = router_record(ctx.workspace)
    assert {:ok, @a} = TaskModel.get(group_id)

    # The Router's next round runs B, never A.
    assert {:ok, @b, :org_policy} = AgentModel.choice(record)
    assert {:ok, llm} = LlmResolver.resolve_runtime(record["agent_id"], record)
    assert llm["model"] == "gpt-5.2"

    # A Task Session that took A before runs B too.
    worker = %{"tenant_id" => record["tenant_id"], "group_id" => group_id, "role" => "worker"}
    assert {:ok, %{"model" => "gpt-5.2"}} = LlmResolver.session_llm(@a, worker)

    # Settings shows what runs.
    models = call(:get, base <> "/agent-models", ctx.token) |> json(200)
    assert get_in(models, ["agents", "router", "selection", "model"]) == "gpt-5.2"
    assert get_in(models, ["agents", "router", "source"]) == "org_policy"

    # Without a usable default the first allowed choice runs, and without any
    # allowed choice the Workspace can run, the platform model of the role.
    project!(ctx.org_id, 4, %{"allowed_models" => [@b]})
    assert {:ok, @b, :org_policy} = AgentModel.choice(record)

    project!(ctx.org_id, 5, %{"allowed_models" => [Map.put(@b, "profile_id", "prf_org")]})

    assert {:ok, %{"kind" => "platform", "tier" => "router"}, :org_policy} =
             AgentModel.choice(record)
  end

  test "org defaults apply where nothing is chosen, and a pinned Profile never runs", ctx do
    group_id = ctx.workspace["default_group_id"]
    {:ok, record} = router_record(ctx.workspace)
    scope = %{tenant_id: record["tenant_id"], group_id: group_id}

    # No allowed list: every model is allowed, and the org defaults apply.
    project!(ctx.org_id, 2, %{"default_router_model" => @b, "default_task_model" => @a})
    assert {:ok, @b, :org_policy} = AgentModel.choice(record)
    assert {:ok, @a} = CommaWeb.AgentManagement.default_task_model(scope)

    # Unrestricted Team catalog hides models older than 3 months while keeping configured defaults.
    recent_openai_id =
      SalixAgent.Models.listed()
      |> Enum.find(&Map.has_key?(&1["routes"], "openai"))
      |> Map.fetch!("id")

    base = "/v1/comma/workspaces/#{ctx.workspace["id"]}"
    models = call(:get, base <> "/agent-models", ctx.token) |> json(200)
    ids = models["cloud_task_model_ids"]
    assert recent_openai_id in ids
    assert "gpt-5.5" in ids
    assert "gpt-5.2" in ids
    refute "gpt-4o" in ids

    assert {:ok, %{"model" => "gpt-5.2", "credential_scope" => "platform"}} =
             LlmResolver.resolve_runtime(record["agent_id"], record)

    assert {:ok, rec_model} = CommaWeb.RecommendationRuntime.model(record["agent_id"])

    assert {:ok, %{"model" => "gpt-5.2", "credential_scope" => "platform"}} =
             SalixAgent.ModelChoice.resolve_llm(rec_model, record["tenant_id"])

    assert {:ok, worker} = CommaWeb.AgentManagement.task_worker(scope)
    assert {:ok, worker_record} = Control.get_record(worker)

    assert {:ok, %{"model" => "gpt-5.5", "credential_scope" => "platform"}} =
             LlmResolver.resolve_runtime(worker, worker_record)

    # A Router choice that pins an API key the member added before Team
    # Workspaces refused personal accounts is not run.
    {:ok, %{"id" => personal}} =
      SalixAgent.AccountPool.create(record["tenant_id"], %{
        "credential_kind" => "provider_api_key",
        "source" => "openai",
        "api_key" => "sk-personal-legacy"
      })

    pinned = Map.merge(@a, %{"profile_id" => personal, "allow_paid" => true})

    assert {:ok, _} =
             Control.update(record["agent_id"], %{"model" => pinned}, record["tenant_id"])

    {:ok, pinned_record} = router_record(ctx.workspace)
    assert {:ok, @b, :org_policy} = AgentModel.choice(pinned_record)

    worker = %{"tenant_id" => record["tenant_id"], "group_id" => group_id, "role" => "worker"}
    assert {:ok, %{"model" => "gpt-5.5"}} = LlmResolver.session_llm(pinned, worker)

    assert {:error, :model_not_allowed_by_org} =
             CommaWeb.AgentManagement.session_model(scope, pinned)
  end

  test "session_model routes explicit allow_paid through TeamModelPolicy.task_choice", ctx do
    choice = Map.put(@b, "reasoning_effort", "high")

    scope = %{
      tenant_id: ctx.workspace["salix_tenant_id"],
      group_id: ctx.workspace["default_group_id"]
    }

    project!(ctx.org_id, 2, %{"allowed_models" => [choice], "default_task_model" => choice})

    assert {:ok, ^choice} =
             CommaWeb.AgentManagement.session_model(scope, %{
               "kind" => "catalog",
               "model" => @b["model"],
               "allow_paid" => false
             })

    assert {:error, :model_not_allowed_by_org} =
             CommaWeb.AgentManagement.session_model(scope, %{
               "kind" => "catalog",
               "model" => @b["model"],
               "allow_paid" => true
             })

    assert {:error, :invalid_model_configuration} =
             CommaWeb.AgentManagement.session_model(scope, %{
               "kind" => "catalog",
               "model" => @b["model"],
               "allow_paid" => nil
             })

    project!(ctx.org_id, 3, %{"allowed_models" => [], "default_task_model" => choice})

    assert {:ok, ^choice} =
             CommaWeb.AgentManagement.session_model(scope, %{
               "kind" => "catalog",
               "model" => @b["model"],
               "allow_paid" => false
             })
  end

  test "personal and team workspace members cannot write arbitrary platform models", ctx do
    platform_router = %{"kind" => "platform", "tier" => "router", "model" => "gpt-5.2"}
    platform_worker = %{"kind" => "platform", "tier" => "worker", "model" => "gpt-5.2"}

    # Team Workspace: TeamModelPolicy.check/2 allows platform choices for
    # runtime governance, but every member write path still rejects
    # platform+model through ModelChoice.choose/3.
    project!(ctx.org_id, 2, %{})
    assert :ok = Comma.TeamModelPolicy.check(ctx.workspace, platform_router)

    assert {:error, :invalid_model_configuration} =
             CommaWeb.SalixClient.update_workspace_agent_model(
               ctx.workspace,
               "router",
               platform_router
             )

    base = "/v1/comma/workspaces/#{ctx.workspace["id"]}"
    router_path = base <> "/agents/#{ctx.workspace["router_agent_id"]}/model"
    assert call(:put, router_path, ctx.token, %{"selection" => platform_router}).status == 400

    assert call(:put, base <> "/task-model", ctx.token, %{"selection" => platform_worker}).status ==
             400

    scope = %{
      tenant_id: ctx.workspace["salix_tenant_id"],
      group_id: ctx.workspace["default_group_id"]
    }

    assert {:error, :invalid_model_configuration} =
             CommaWeb.AgentManagement.session_model(scope, platform_worker)

    # Personal (standard) Workspace: member write paths also reject platform+model.
    {personal_user, personal_token} = create_user_and_token!("personal_platform_reject")
    {:ok, personal_ws} = Workspaces.create_for_user(personal_user["id"], %{})
    personal_ws = converge!(personal_ws["id"])

    assert {:error, :invalid_model_configuration} =
             CommaWeb.SalixClient.update_workspace_agent_model(
               personal_ws,
               "router",
               platform_router
             )

    personal_router_path =
      "/v1/comma/workspaces/#{personal_ws["id"]}/agents/#{personal_ws["router_agent_id"]}/model"

    assert call(:put, personal_router_path, personal_token, %{"selection" => platform_router}).status ==
             400
  end

  defp project!(org_id, version, policy) do
    policy =
      Map.merge(
        %{"allowed_models" => [], "default_router_model" => nil, "default_task_model" => nil},
        policy
      )

    assert {:ok, %{org_rows: 1}} =
             TeamWorkspaces.apply_org_projection(%{
               org_id: org_id,
               version: version,
               org: %{"name" => "Policy Co", "status" => "active", "model_policy" => policy}
             })
  end

  defp ready_team_workspace!(user, org_id) do
    assert {:ok, %{"tenant_id" => tenant_id}} =
             Salix.Control.Tenants.create(%{"name" => "Policy Co", "product" => "cft"})

    {:ok, ws} =
      TeamWorkspaces.provision_for_member(%{
        org_id: org_id,
        org_name: "Policy Co",
        org_salix_tenant_id: tenant_id,
        bft_user_id: unique("bft"),
        comma_user_id: user["id"],
        binding_id: unique("bnd"),
        binding_version: 1
      })

    converge!(ws["id"])
  end

  defp converge!(workspace_id) do
    operation =
      Repo.get_by!(ExternalOperation,
        operation_type: "workspace_convergence",
        owner_id: workspace_id,
        generation: 1
      )

    assert {:ok, %{status: "succeeded"}} =
             Comma.Workers.WorkspaceConvergence.run(operation.operation_id)

    {:ok, workspace} = Workspaces.get(workspace_id)
    workspace
  end

  defp router_record(workspace),
    do: Control.get_record(workspace["router_agent_id"])

  defp create_user_and_token!(prefix) do
    {:ok, user} = Comma.Accounts.create_user(%{"email" => "#{unique(prefix)}@comma.test"})
    {:ok, session} = Comma.Accounts.create_session(user["id"], [])
    {user, session["token"]}
  end

  defp call(method, path, token, body \\ nil) do
    conn(method, path, if(body, do: Jason.encode!(body), else: ""))
    |> put_req_header("authorization", "Bearer " <> token)
    |> put_req_header("content-type", "application/json")
    |> Router.call(Router.init([]))
  end

  defp json(conn, status) do
    assert conn.status == status, "expected #{status}, got #{conn.status}: #{conn.resp_body}"
    Jason.decode!(conn.resp_body)
  end

  defp unique(prefix), do: "#{prefix}_#{SystemsRuntime.Proc.unique_integer([:positive])}"

  defp restore(app, key, nil), do: SystemsRuntime.delete_env(app, key)
  defp restore(app, key, value), do: SystemsRuntime.put_env(app, key, value)
end
