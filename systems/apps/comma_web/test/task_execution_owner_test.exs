defmodule CommaWeb.TaskExecutionOwnerTest do
  use SystemsClock.Case, async: false

  alias Comma.Data.{Workspace, WorkspaceMembership}
  alias SalixStore.{CasRecord, Ids, Keys}
  alias CommaWeb.TaskExecutionOwner

  setup do
    owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Comma.Repo, shared: true)
    SalixStore.RepoTestSetup.ensure!()
    start_supervised!(SalixStore.S3.Fake)
    SalixAgent.TestSupport.configure_control_fixtures!()
    old_backend = SystemsRuntime.get_env(:salix_store, :s3_backend)
    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)

    on_exit(fn ->
      Ecto.Adapters.SQL.Sandbox.stop_owner(owner)
      SystemsRuntime.put_env(:salix_store, :s3_backend, old_backend)
    end)

    tenant = SalixAgent.TestSupport.new_tenant_id()
    group = Ids.new_group_id(tenant)

    router =
      SalixAgent.TestSupport.create_control_agent!(Ids.new_agent_id(group), %{
        "tenant_id" => tenant,
        "group_id" => group,
        "name" => "Router",
        "role" => "router"
      })

    {:ok, _group} =
      CasRecord.update(
        Keys.ctl_group(group),
        &Map.merge(&1, %{"router_agent_id" => router["agent_id"]})
      )

    {:ok, user} =
      Comma.Accounts.create_user(%{
        "email" => "task-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
      })

    workspace =
      Comma.Repo.insert!(
        Workspace.changeset(%Workspace{}, %{
          id: "wsp_task_#{SystemsRuntime.Proc.unique_integer([:positive])}",
          owner_user_id: user["id"],
          salix_tenant_id: tenant,
          salix_group_id: group,
          group_generation: "test",
          salix_router_agent_id: router["agent_id"],
          salix_worker_agent_id: Ids.new_agent_id(group),
          billing_owner_id: "task-test",
          name: "Task",
          status: "active"
        })
      )

    membership =
      Comma.Repo.insert!(
        WorkspaceMembership.changeset(%WorkspaceMembership{}, %{
          workspace_id: workspace.id,
          user_id: user["id"],
          role: "owner",
          status: "active"
        })
      )

    %{group: group, user: user, membership: membership}
  end

  test "only a current member of the Group's Workspace owns its Task executions", f do
    assert :ok = TaskExecutionOwner.authorize_owner(f.group, f.user["id"])
    Comma.Repo.delete!(f.membership)
    assert {:error, _} = TaskExecutionOwner.authorize_owner(f.group, f.user["id"])
  end
end
