defmodule SalixIM.ProviderRoleManualTest do
  use SystemsClock.Case, async: false

  alias SalixIM.Provider
  alias SalixStore.Ids

  setup do
    tenant_id = SalixAgent.TestSupport.new_tenant_id()
    group_id = Ids.new_group_id(tenant_id)
    SalixAgent.TestSupport.create_control_group!(group_id, %{"name" => "Role Scoping Group"})

    router =
      SalixAgent.TestSupport.create_control_agent_in_group!(tenant_id, group_id, %{
        "name" => "Router",
        "role" => "router"
      })

    worker =
      SalixAgent.TestSupport.create_control_agent_in_group!(tenant_id, group_id, %{
        "name" => "Worker",
        "role" => "worker"
      })

    collab_worker =
      SalixAgent.TestSupport.create_control_agent_in_group!(tenant_id, group_id, %{
        "name" => "Collab Worker",
        "role" => "worker",
        "purpose" => "collaboration_worker"
      })

    team_collab_worker =
      SalixAgent.TestSupport.create_control_agent_in_group!(tenant_id, group_id, %{
        "name" => "Team Collab Worker",
        "role" => "worker",
        "purpose" => "team_collaboration_worker"
      })

    {:ok,
     tenant_id: tenant_id,
     group_id: group_id,
     router_id: router["agent_id"],
     worker_id: worker["agent_id"],
     collab_worker_id: collab_worker["agent_id"],
     team_collab_worker_id: team_collab_worker["agent_id"]}
  end

  test "router internal manual excludes worker-only ops and strips worker-only task.create fields",
       %{router_id: router_id} do
    assert {:ok, %{"apis" => apis}} = Provider.provider_manual("internal", router_id)
    names = Enum.map(apis, & &1["name"])

    refute "internal.task.keepalive" in names
    assert "internal.apps.create" in names
    assert "internal.task.create" in names
    assert "internal.task.update" in names
    assert "internal.label.assign" in names
    assert "internal.send_message" in names

    create = Enum.find(apis, &(&1["name"] == "internal.task.create"))
    props = create["input_schema"]["properties"]

    refute Map.has_key?(props, "dedup_key")
    refute Map.has_key?(props, "report_to")
    assert Map.has_key?(props, "label_ids")
    assert Map.has_key?(props, "parent_task_id")
    assert Map.has_key?(props, "sessions")
    assert Map.has_key?(props, "loop")
    assert Map.has_key?(props, "schedule")
    assert create["input_schema"]["required"] == ["content", "runs_on"]
    assert create["required_params"] == ["content", "runs_on"]
    assert get_in(props, ["runs_on", "properties", "device_id"]) != nil
    assert "default" in get_in(props, ["runs_on", "properties", "kind", "enum"])
    assert get_in(create, ["call", "arguments", "params", "runs_on"]) == %{"kind" => "default"}
  end

  test "router internal manual still scopes when group record is absent", %{tenant_id: tenant_id} do
    missing_group_id = Ids.new_group_id(tenant_id)

    router =
      SalixAgent.TestSupport.create_control_agent_in_group!(tenant_id, missing_group_id, %{
        "name" => "Orphan Router",
        "role" => "router"
      })

    assert {:ok, %{"apis" => apis}} = Provider.provider_manual("internal", router["agent_id"])
    names = Enum.map(apis, & &1["name"])

    refute "internal.task.keepalive" in names
    assert "internal.apps.create" in names
    create = Enum.find(apis, &(&1["name"] == "internal.task.create"))
    props = create["input_schema"]["properties"]
    refute Map.has_key?(props, "dedup_key")
    refute Map.has_key?(props, "report_to")
    assert Map.has_key?(props, "content")
    assert create["input_schema"]["required"] == ["content", "runs_on"]
    assert create["required_params"] == ["content", "runs_on"]
  end

  test "standard worker internal manual exposes only worker operations and whitelisted task.create schema",
       %{worker_id: worker_id} do
    assert {:ok, %{"apis" => apis}} = Provider.provider_manual("internal", worker_id)
    names = Enum.map(apis, & &1["name"])

    assert "internal.task.keepalive" in names
    assert "internal.task.create" in names
    assert "internal.send_message" in names
    assert "internal.read_conversation" in names
    refute "internal.apps.create" in names

    for router_only <- ~w(
          internal.task.update
          internal.task.list
          internal.task.dismiss
          internal.task.archive
          internal.task.unarchive
          internal.task.add_session
          internal.label.list
          internal.label.assign
          internal.label.propose
          internal.apps.list
          internal.apps.get
          internal.apps.publish
          internal.update_conversation
          internal.add_agent_participant
        ) do
      refute router_only in names, "router-only op #{router_only} leaked into worker manual"
    end

    create = Enum.find(apis, &(&1["name"] == "internal.task.create"))
    props = create["input_schema"]["properties"]

    assert Enum.sort(Map.keys(props)) ==
             Enum.sort(~w(content title runs_on repo model files dedup_key report_to))

    assert create["input_schema"]["required"] == ["content"]
    assert create["required_params"] == ["content"]

    assert get_in(props, ["runs_on", "properties"]) == %{
             "kind" => %{"type" => "string", "enum" => ["sandbox", "salix"]}
           }

    assert get_in(create, ["call", "arguments", "params", "runs_on"]) == %{"kind" => "sandbox"}
  end

  test "collaboration worker internal manual exposes collaboration task.create whitelist and sandbox runs_on",
       %{collab_worker_id: collab_worker_id} do
    assert {:ok, %{"apis" => apis}} = Provider.provider_manual("internal", collab_worker_id)
    names = Enum.map(apis, & &1["name"])
    assert "internal.apps.create" in names
    create = Enum.find(apis, &(&1["name"] == "internal.task.create"))
    props = create["input_schema"]["properties"]

    assert Enum.sort(Map.keys(props)) ==
             Enum.sort(~w(content title runs_on repo mini_app model files))

    assert create["input_schema"]["required"] == ["content", "runs_on"]
    assert create["required_params"] == ["content", "runs_on"]

    assert get_in(props, ["runs_on", "properties"]) == %{
             "kind" => %{"type" => "string", "enum" => ["sandbox"]}
           }

    assert get_in(create, ["call", "arguments", "params", "runs_on"]) == %{"kind" => "sandbox"}
  end

  test "team collaboration worker internal manual omits repo and mini_app and enforces sandbox runs_on",
       %{team_collab_worker_id: team_collab_worker_id} do
    assert {:ok, %{"apis" => apis}} = Provider.provider_manual("internal", team_collab_worker_id)
    names = Enum.map(apis, & &1["name"])
    refute "internal.apps.create" in names
    create = Enum.find(apis, &(&1["name"] == "internal.task.create"))
    props = create["input_schema"]["properties"]

    assert Enum.sort(Map.keys(props)) == Enum.sort(~w(content title runs_on model files))
    assert create["input_schema"]["required"] == ["content", "runs_on"]
    assert create["required_params"] == ["content", "runs_on"]

    assert get_in(props, ["runs_on", "properties"]) == %{
             "kind" => %{"type" => "string", "enum" => ["sandbox"]}
           }

    assert get_in(create, ["call", "arguments", "params", "runs_on"]) == %{"kind" => "sandbox"}
  end

  test "builtin_provider_manual/2 scopes internal manual statically by role and purpose" do
    assert {:ok, %{"apis" => router_apis}} =
             Provider.builtin_provider_manual("internal", %{role: "router"})

    router_names = Enum.map(router_apis, & &1["name"])
    assert "internal.apps.create" in router_names
    refute "internal.task.keepalive" in router_names

    router_create = Enum.find(router_apis, &(&1["name"] == "internal.task.create"))
    refute Map.has_key?(router_create["input_schema"]["properties"], "dedup_key")
    refute Map.has_key?(router_create["input_schema"]["properties"], "report_to")
    assert router_create["input_schema"]["required"] == ["content", "runs_on"]
    assert router_create["required_params"] == ["content", "runs_on"]

    assert {:ok, %{"apis" => worker_apis}} =
             Provider.builtin_provider_manual("internal", %{role: "worker"})

    worker_names = Enum.map(worker_apis, & &1["name"])
    assert "internal.task.keepalive" in worker_names
    refute "internal.apps.create" in worker_names
    refute "internal.task.update" in worker_names

    worker_create = Enum.find(worker_apis, &(&1["name"] == "internal.task.create"))

    assert Enum.sort(Map.keys(worker_create["input_schema"]["properties"])) ==
             Enum.sort(~w(content title runs_on repo model files dedup_key report_to))

    assert worker_create["input_schema"]["required"] == ["content"]
    assert worker_create["required_params"] == ["content"]

    assert get_in(worker_create, ["input_schema", "properties", "runs_on", "properties"]) == %{
             "kind" => %{"type" => "string", "enum" => ["sandbox", "salix"]}
           }

    assert {:ok, %{"apis" => collab_apis}} =
             Provider.builtin_provider_manual("internal", %{
               role: "worker",
               purpose: "collaboration_worker"
             })

    collab_names = Enum.map(collab_apis, & &1["name"])
    assert "internal.apps.create" in collab_names
    refute "internal.task.update" in collab_names

    collab_create = Enum.find(collab_apis, &(&1["name"] == "internal.task.create"))

    assert Enum.sort(Map.keys(collab_create["input_schema"]["properties"])) ==
             Enum.sort(~w(content title runs_on repo mini_app model files))

    assert collab_create["input_schema"]["required"] == ["content", "runs_on"]
    assert collab_create["required_params"] == ["content", "runs_on"]

    assert get_in(collab_create, ["input_schema", "properties", "runs_on", "properties"]) == %{
             "kind" => %{"type" => "string", "enum" => ["sandbox"]}
           }
  end

  test "builtin_provider_manual and unscoped provider_manual keep the full internal contract" do
    assert {:ok, %{"apis" => builtin_apis}} = Provider.builtin_provider_manual("internal")
    assert {:ok, %{"apis" => provider_apis}} = Provider.provider_manual("internal")

    for apis <- [builtin_apis, provider_apis] do
      names = Enum.map(apis, & &1["name"])
      assert "internal.task.keepalive" in names
      assert "internal.apps.create" in names
      assert "internal.task.create" in names
      assert "internal.task.update" in names

      create = Enum.find(apis, &(&1["name"] == "internal.task.create"))
      props = create["input_schema"]["properties"]
      assert Map.has_key?(props, "dedup_key")
      assert Map.has_key?(props, "report_to")
      assert Map.has_key?(props, "parent_task_id")
      assert Map.has_key?(props, "label_ids")
      assert Map.has_key?(get_in(props, ["runs_on", "properties"]), "device_id")
    end
  end
end
