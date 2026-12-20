defmodule SalixAgent.StorageAuthorizationFailClosedTest do
  use SystemsClock.Case, async: false

  alias SalixAgent.StorageAuthorization
  alias SalixStore.Ids

  defmodule AllowingAuthorizer do
    @behaviour SalixAgent.StorageAuthorization

    @impl true
    def authorize_write(_attrs), do: :ok
  end

  defmodule FailingGroupContext do
    def get(_group_id, _tenant_id), do: {:error, :timeout}
  end

  defmodule RaisingGroupContext do
    def get(_group_id, _tenant_id), do: raise("db_down")
  end

  setup do
    prev_s3 = SystemsRuntime.get_env(:salix_store, :s3_backend)
    prev_auth = SystemsRuntime.get_env(:salix_agent, :storage_authorization_mod)
    prev_group = SystemsRuntime.get_env(:salix_agent, :group_context_mod)

    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
    start_supervised!(SalixStore.S3.Fake)
    :ok = SalixStore.S3.Fake.reset()
    SystemsRuntime.put_env(:salix_agent, :storage_authorization_mod, AllowingAuthorizer)

    tenant_id = SalixAgent.TestSupport.new_tenant_id()
    group_id = Ids.new_group_id(tenant_id)

    agent =
      SalixAgent.TestSupport.create_control_agent_in_group!(tenant_id, group_id, %{
        "role" => "worker"
      })

    on_exit(fn ->
      for {app, key, prev} <- [
            {:salix_store, :s3_backend, prev_s3},
            {:salix_agent, :storage_authorization_mod, prev_auth},
            {:salix_agent, :group_context_mod, prev_group}
          ] do
        if is_nil(prev),
          do: SystemsRuntime.delete_env(app, key),
          else: SystemsRuntime.put_env(app, key, prev)
      end
    end)

    %{agent_id: agent["agent_id"]}
  end

  test "fails closed when billing context lookup errors or raises", %{agent_id: agent_id} do
    attrs = %{
      agent_id: agent_id,
      events: [%{"type" => "vfs_write", "path" => "/task/t1/out.txt"}]
    }

    SystemsRuntime.put_env(:salix_agent, :group_context_mod, FailingGroupContext)

    assert {:error, {:billing_context_unavailable, :timeout}} =
             StorageAuthorization.authorize_write(attrs)

    SystemsRuntime.put_env(:salix_agent, :group_context_mod, RaisingGroupContext)

    assert {:error, {RuntimeError, "db_down"}} = StorageAuthorization.authorize_write(attrs)
  end

  test "allows legitimate non-billed system writes without agent_id and groups without billing_owner",
       %{agent_id: agent_id} do
    assert :ok =
             StorageAuthorization.authorize_write(%{
               events: [%{"type" => "vfs_write", "path" => "/system/file.txt"}]
             })

    assert :ok =
             StorageAuthorization.authorize_write(%{
               agent_id: agent_id,
               events: [%{"type" => "vfs_write", "path" => "/task/t1/out.txt"}]
             })
  end
end
