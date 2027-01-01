defmodule CommaWeb.DriveBindingConvergenceTest do
  @moduledoc """
  Comma's agent-key convergence against the real Salix binding store, through
  `CommaWeb.SalixClient`: the lookup Comma writes from is the row as stored, not
  the enabled handle the agent mount uses, so a binding an operator disabled
  is never replaced.
  """
  use SystemsClock.Case, async: false

  use SalixAgent.TestSupport.Settle, scope: ["Elixir.CommaWeb", "Elixir.Comma"]
  import Ecto.Query

  alias Comma.Data.Workspace
  alias Comma.Repo
  alias Comma.Synchronicity
  alias Salix.Control.DriveBindings

  @secret String.duplicate("x", 32)

  defmodule ControlPlane do
    @behaviour Comma.Synchronicity.Client

    @impl true
    def provision_workspace(workspace_id, _name, _owner) do
      {:ok,
       %{
         sync_org_id: "org-" <> workspace_id,
         sync_org_slug: "comma-" <> workspace_id,
         sync_network_id: "net-" <> workspace_id,
         sync_user_id: "su",
         created: false
       }}
    end

    @impl true
    def enroll_device(_workspace_id, _nk, _label, _owner), do: {:error, :not_provisioned}

    @impl true
    def mint_api_key(workspace_id, _owner, _name) do
      notify_test({:mint, workspace_id})
      key_id = "key-" <> Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))

      {:ok,
       %{
         key_id: key_id,
         token: "synch_" <> key_id,
         prefix: "synch_" <> String.slice(key_id, 0, 8),
         org_id: "org-" <> workspace_id,
         org_slug: "comma-" <> workspace_id,
         network: "default",
         expires_at: 0
       }}
    end

    @impl true
    def revoke_api_key(workspace_id, key_id) do
      notify_test({:revoke, workspace_id, key_id})

      case SystemsRuntime.get_env(:comma_core, :drive_binding_test_revoke_fn) do
        fun when is_function(fun, 2) -> fun.(workspace_id, key_id)
        _ -> SystemsRuntime.get_env(:comma_core, :drive_binding_test_revoke, :ok)
      end
    end

    defp notify_test(msg) do
      pid =
        SystemsRuntime.get_env(:comma_core, :drive_binding_test_pid) || SystemsRuntime.Proc.self()

      SystemsRuntime.Proc.send(pid, msg)
    end
  end

  setup do
    owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(owner) end)

    previous = SystemsRuntime.get_env(:comma_core, :synchronicity)
    previous_client = SystemsRuntime.get_env(:comma_core, :synchronicity_client)

    SystemsRuntime.put_env(:comma_core, :synchronicity,
      base_url: "https://sync.test",
      provisioning_secret: @secret
    )

    SystemsRuntime.put_env(:comma_core, :synchronicity_client, ControlPlane)
    SystemsRuntime.put_env(:comma_core, :drive_binding_test_pid, SystemsRuntime.Proc.self())

    on_exit(fn ->
      restore(:synchronicity, previous)
      restore(:synchronicity_client, previous_client)
      SystemsRuntime.delete_env(:comma_core, :drive_binding_test_pid)
      SystemsRuntime.delete_env(:comma_core, :drive_binding_test_revoke)
      SystemsRuntime.delete_env(:comma_core, :drive_binding_test_revoke_fn)
    end)

    {:ok, user} =
      Comma.Accounts.create_user(%{
        "email" => "drive-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
      })

    workspace_id = "wsp-drive-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    {:ok, _} = Comma.Workspaces.create_for_user(user["id"], %{"workspace_id" => workspace_id})

    Repo.update_all(
      from(w in Workspace, where: w.id == ^workspace_id),
      set: [sync_org_id: "org-" <> workspace_id, sync_network_id: "net-" <> workspace_id]
    )

    workspace = Repo.get!(Workspace, workspace_id)
    on_exit(fn -> DriveBindings.delete(workspace.salix_group_id) end)

    {:ok, workspace: workspace, group_id: workspace.salix_group_id}
  end

  defp restore(key, nil), do: SystemsRuntime.delete_env(:comma_core, key)
  defp restore(key, value), do: SystemsRuntime.put_env(:comma_core, key, value)

  test "a disabled operator binding is preserved, not reminted over", %{
    workspace: workspace,
    group_id: group_id
  } do
    assert {:ok, _} =
             DriveBindings.put(group_id, %{
               "org_slug" => "manual-org",
               "api_key" => "synch_operator",
               "source" => "manual",
               "enabled" => false
             })

    # The mount sees no usable binding; convergence still sees the row.
    assert {:error, :not_configured} = DriveBindings.get(group_id)
    assert {:ok, %{"source" => "manual", "enabled" => false}} = DriveBindings.stored(group_id)

    assert {:ok, :manual} = Synchronicity.ensure_agent_key(workspace)
    assert {:ok, :manual} = Synchronicity.rotate_agent_key(workspace.id)
    refute_received {:mint, _}
    refute_received {:revoke, _, _}

    assert {:ok,
            %{
              "source" => "manual",
              "org_slug" => "manual-org",
              "api_key" => "synch_operator",
              "enabled" => false
            }} = DriveBindings.stored(group_id)
  end

  test "a group without a row gets a Comma binding the mount can use", %{
    workspace: workspace,
    group_id: group_id
  } do
    assert {:error, :not_found} = DriveBindings.stored(group_id)
    assert {:ok, :minted} = Synchronicity.ensure_agent_key(workspace)
    assert_received {:mint, _}

    assert {:ok, %{"source" => "comma", "enabled" => true, "retired_key_ids" => []} = row} =
             DriveBindings.stored(group_id)

    assert row["org_slug"] == "comma-" <> workspace.id
    assert {:ok, %{"org_slug" => org_slug}} = DriveBindings.get(group_id)
    assert org_slug == row["org_slug"]

    # Saving in the dashboard hands the row to the operator; Comma then leaves it.
    assert {:ok, _} = DriveBindings.put(group_id, %{"source" => "manual", "enabled" => false})
    assert {:ok, :manual} = Synchronicity.ensure_agent_key(workspace)
    assert {:ok, %{"source" => "manual", "api_key_id" => key_id}} = DriveBindings.stored(group_id)
    assert key_id == row["api_key_id"]
  end

  test "ensure_enqueued_for_group converges a missing binding against Salix but skips disabled bindings",
       %{workspace: workspace, group_id: group_id} do
    Repo.update_all(
      from(w in Workspace, where: w.id == ^workspace.id),
      set: [status: "active"]
    )

    assert {:error, :not_found} = DriveBindings.stored(group_id)
    assert {:ok, %Oban.Job{}} = Synchronicity.ensure_enqueued_for_group(group_id)
    assert %{success: 1} = Oban.drain_queue(Comma.Oban, queue: :comma_drive)
    assert_received {:mint, _}

    assert {:ok, %{"source" => "comma", "enabled" => true}} = DriveBindings.stored(group_id)
    assert {:ok, %{"org_slug" => _}} = DriveBindings.get(group_id)

    # Disabling the binding prevents automatic re-enqueuing.
    assert {:ok, _} = DriveBindings.put(group_id, %{"source" => "manual", "enabled" => false})
    assert {:ok, :skipped} = Synchronicity.ensure_enqueued_for_group(group_id)

    assert %{success: 0, failure: 0, cancelled: 0} =
             Oban.drain_queue(Comma.Oban, queue: :comma_drive)
  end

  test "AgentDrive.status triggers self-heal for a missing binding and respects disabled bindings",
       %{workspace: workspace, group_id: group_id} do
    Repo.update_all(
      from(w in Workspace, where: w.id == ^workspace.id),
      set: [status: "active"]
    )

    assert {:error, :not_found} = DriveBindings.stored(group_id)

    assert {:ok, %{available: false, writable: false, detail: detail}} =
             Salix.Bindings.AgentDrive.status(group_id)

    assert detail == SalixAgent.DriveMount.describe(:not_provisioned)
    assert %{success: 1} = Oban.drain_queue(Comma.Oban, queue: :comma_drive)
    assert_received {:mint, _}
    assert {:ok, %{"source" => "comma", "enabled" => true}} = DriveBindings.stored(group_id)

    # Disabling the binding prevents automatic re-enqueuing from AgentDrive.status,
    # even if sync_org_id/sync_network_id are nil on the workspace.
    assert {:ok, _} = DriveBindings.put(group_id, %{"source" => "manual", "enabled" => false})

    Repo.update_all(
      from(w in Workspace, where: w.id == ^workspace.id),
      set: [sync_org_id: nil, sync_network_id: nil]
    )

    assert {:ok, :skipped} = Synchronicity.ensure_enqueued_for_group(group_id)

    assert {:ok, %{available: false, writable: false, detail: disabled_detail}} =
             Salix.Bindings.AgentDrive.status(group_id)

    assert disabled_detail =~ "no Drive binding"

    assert %{success: 0, failure: 0, cancelled: 0} =
             Oban.drain_queue(Comma.Oban, queue: :comma_drive)
  end

  test "AgentDrive.status self-heals an incomplete comma binding missing base_url", %{
    workspace: workspace,
    group_id: group_id
  } do
    Repo.update_all(
      from(w in Workspace, where: w.id == ^workspace.id),
      set: [status: "active"]
    )

    Salix.Control.DriveSettings.delete_default()

    assert {:ok, _} =
             DriveBindings.put(group_id, %{
               "org_slug" => "comma-" <> workspace.id,
               "api_key" => "synch_existing",
               "api_key_id" => "key-existing",
               "base_url" => "",
               "source" => "comma",
               "enabled" => true
             })

    assert {:error, :not_configured} = DriveBindings.handle(group_id)

    assert {:ok, %{available: false, writable: false, detail: detail}} =
             Salix.Bindings.AgentDrive.status(group_id)

    assert detail == SalixAgent.DriveMount.describe(:not_provisioned)
    assert %{success: 1} = Oban.drain_queue(Comma.Oban, queue: :comma_drive)

    assert {:ok, %Salix.Drive.Handle{base_url: "https://sync.test"}} =
             DriveBindings.handle(group_id)
  end

  test "empty base_url inheriting DriveSettings is not overwritten and operator takeover blocks repair",
       %{workspace: workspace, group_id: group_id} do
    Repo.update_all(
      from(w in Workspace, where: w.id == ^workspace.id),
      set: [status: "active"]
    )

    {:ok, _} =
      Salix.Control.DriveSettings.put_default(%{"base_url" => "https://tenant-sync.test"})

    on_exit(fn -> Salix.Control.DriveSettings.delete_default() end)

    assert {:ok, _} =
             DriveBindings.put(group_id, %{
               "org_slug" => "comma-" <> workspace.id,
               "api_key" => "synch_existing",
               "api_key_id" => "key-existing",
               "base_url" => "",
               "source" => "comma",
               "enabled" => true
             })

    # Inherited DriveSettings makes the handle valid, so convergence preserves empty base_url.
    assert {:ok, :present} = Synchronicity.ensure_agent_key(workspace)
    assert {:ok, %{"base_url" => ""}} = DriveBindings.stored(group_id)

    # Conditional guard refuses to overwrite a manual enabled row, a disabled comma row,
    # or a row concurrently inserted before a first-time Comma insert.
    assert {:ok, _} = DriveBindings.put(group_id, %{"source" => "manual", "enabled" => true})

    assert {:error, :operator_owned} =
             DriveBindings.put(group_id, %{
               "base_url" => "https://sync.test",
               "source" => "comma",
               "enabled" => true,
               "if_comma_enabled" => true
             })

    assert {:ok, %{"source" => "manual", "enabled" => true, "base_url" => ""}} =
             DriveBindings.stored(group_id)

    # Disabled comma row blocks if_comma_enabled, but allows if_comma_source to settle retired_key_ids
    # while preserving enabled: false.
    assert {:ok, _} =
             DriveBindings.put(group_id, %{
               "source" => "comma",
               "enabled" => false,
               "retired_key_ids" => ["key-old"]
             })

    assert {:error, :operator_owned} =
             DriveBindings.put(group_id, %{
               "base_url" => "https://sync.test",
               "source" => "comma",
               "enabled" => true,
               "if_comma_enabled" => true
             })

    assert {:ok, _} =
             DriveBindings.put(group_id, %{
               "retired_key_ids" => [],
               "source" => "comma",
               "if_comma_source" => true
             })

    assert {:ok, %{"source" => "comma", "enabled" => false, "retired_key_ids" => []}} =
             DriveBindings.stored(group_id)

    # Incomplete comma row (empty space) with inherited DriveSettings repairs space and keeps base_url == "".
    assert {:ok, _} =
             SalixStore.DriveBindings.put(group_id, %{
               "base_url" => "",
               "org_slug" => "comma-" <> workspace.id,
               "network" => "default",
               "space" => "",
               "api_key" => "synch_existing",
               "api_key_id" => "key-existing",
               "retired_key_ids" => [],
               "source" => "comma",
               "enabled" => true,
               "updated_at" => Salix.Control.Store.now()
             })

    assert {:ok, :present} = Synchronicity.ensure_agent_key(workspace)
    assert {:ok, %{"space" => "comma-drive", "base_url" => ""}} = DriveBindings.stored(group_id)

    # First-insert concurrency race: if an operator inserts a manual row before insert_all lands,
    # transact_comma_put rolls back with :operator_owned and preserves the manual row.
    DriveBindings.delete(group_id)

    assert {:error, :operator_owned} =
             SalixStore.DriveBindings.transact_comma_put(
               group_id,
               :comma_enabled,
               fn current ->
                 assert current == %{}

                 # Simulate a concurrent operator transaction on a separate DB connection.
                 {:ok, {:ok, _}} =
                   SystemsRuntime.Task.async(fn ->
                     SalixStore.DriveBindings.put(group_id, %{
                       "base_url" => "https://manual.test",
                       "org_slug" => "manual-org",
                       "network" => "default",
                       "space" => "comma-drive",
                       "api_key" => "synch_manual",
                       "api_key_id" => "",
                       "retired_key_ids" => [],
                       "source" => "manual",
                       "enabled" => true,
                       "updated_at" => Salix.Control.Store.now()
                     })
                   end)
                   |> SystemsClock.yield(5_000)

                 {:ok,
                  %{
                    "base_url" => "https://sync.test",
                    "org_slug" => "comma-" <> workspace.id,
                    "network" => "default",
                    "space" => "comma-drive",
                    "api_key" => "synch_comma",
                    "api_key_id" => "key-comma",
                    "retired_key_ids" => [],
                    "source" => "comma",
                    "enabled" => true,
                    "updated_at" => Salix.Control.Store.now()
                  }}
               end
             )

    assert {:ok, %{"source" => "manual", "org_slug" => "manual-org", "api_key" => "synch_manual"}} =
             DriveBindings.stored(group_id)

    # Real SalixClient path: tenant-level DriveSettings (no default) + Groups.get/1 S3 failure
    # must return retryable :unavailable without overwriting base_url: ""; once S3 recovers,
    # ensure_agent_key repairs missing space while preserving inherited base_url: "".
    {:ok, _} =
      SalixStore.S3.put(
        SalixStore.Keys.ctl_group(group_id),
        Jason.encode!(%{
          "group_id" => group_id,
          "tenant_id" => workspace.salix_tenant_id,
          "router_conversation_id" => "conv-drive-test"
        })
      )

    Salix.Control.DriveSettings.delete_default()

    {:ok, _} =
      Salix.Control.DriveSettings.put(workspace.salix_tenant_id, %{
        "base_url" => "https://tenant-only.test"
      })

    on_exit(fn -> Salix.Control.DriveSettings.delete(workspace.salix_tenant_id) end)

    assert {:ok, _} =
             SalixStore.DriveBindings.put(group_id, %{
               "base_url" => "",
               "org_slug" => "comma-" <> workspace.id,
               "network" => "default",
               "space" => "",
               "api_key" => "synch_existing",
               "api_key_id" => "key-existing",
               "retired_key_ids" => [],
               "source" => "comma",
               "enabled" => true,
               "updated_at" => Salix.Control.Store.now()
             })

    :ok =
      SalixStore.S3.Fake.set_fault({:fail, 503, :get, SalixStore.Keys.ctl_group(group_id)})

    on_exit(fn -> SalixStore.S3.Fake.clear_blackhole() end)

    assert {:error, {:retryable, {:drive_binding, :unavailable}}} =
             Synchronicity.ensure_agent_key(workspace)

    assert {:ok, %{"base_url" => "", "space" => ""}} = DriveBindings.stored(group_id)

    # Fault was consumed; next call succeeds and repairs space while preserving inherited base_url: "".
    assert {:ok, :present} = Synchronicity.ensure_agent_key(workspace)
    assert {:ok, %{"space" => "comma-drive", "base_url" => ""}} = DriveBindings.stored(group_id)

    # Real Synchronicity interleaved retirement + rotation:
    # A starts ensure_agent_key to revoke "key-x"; while A is in revoke_api_key("key-x"),
    # B runs rotate_agent_key which mints key_z and fails to revoke "key-y" (leaving "key-y" retired);
    # A then finishes settle_retired_keys with remove_retired_key_ids: ["key-x"] and must preserve key_z and ["key-y"].
    assert {:ok, _} =
             DriveBindings.put(group_id, %{
               "api_key" => "synch_y",
               "api_key_id" => "key-y",
               "retired_key_ids" => ["key-x"],
               "source" => "comma",
               "enabled" => true
             })

    rotated_flag = :atomics.new(1, [])

    SystemsRuntime.put_env(:comma_core, :drive_binding_test_revoke_fn, fn _ws_id, key_id ->
      case key_id do
        "key-x" ->
          if :atomics.exchange(rotated_flag, 1, 1) == 0 do
            assert {:error, {:retryable, {:revoke_pending, %{key_ids: ["key-y"]}}}} =
                     Synchronicity.rotate_agent_key(workspace.id)
          end

          :ok

        "key-y" ->
          {:error, :upstream_503}
      end
    end)

    assert {:ok, :present} = Synchronicity.ensure_agent_key(workspace)
    SystemsRuntime.delete_env(:comma_core, :drive_binding_test_revoke_fn)

    assert {:ok, %{"api_key_id" => key_z, "retired_key_ids" => ["key-y"]}} =
             DriveBindings.stored(group_id)

    assert is_binary(key_z) and key_z != "" and key_z != "key-y"

    # Lock-internal rotated key auto-inclusion: even when caller omits current key_z from
    # add_retired_key_ids, replacing api_key_id under the lock automatically retains key_z.
    assert {:ok, _} =
             DriveBindings.put(group_id, %{
               "retired_key_ids" => [],
               "source" => "comma",
               "enabled" => true
             })

    assert {:ok, _} =
             DriveBindings.put(group_id, %{
               "api_key" => "synch_z2",
               "api_key_id" => "key-z2",
               "add_retired_key_ids" => [],
               "source" => "comma",
               "if_comma_enabled" => true
             })

    assert {:ok, %{"api_key_id" => "key-z2", "retired_key_ids" => [^key_z]}} =
             DriveBindings.stored(group_id)
  end

  test "incomplete comma binding during 600s failure cooldown reports cooldown then re-enqueues after expiry",
       %{workspace: workspace, group_id: group_id} do
    Repo.update_all(
      from(w in Workspace, where: w.id == ^workspace.id),
      set: [status: "active"]
    )

    Salix.Control.DriveSettings.delete_default()
    Salix.Control.DriveSettings.delete(workspace.salix_tenant_id)

    assert {:ok, _} =
             DriveBindings.put(group_id, %{
               "org_slug" => "comma-" <> workspace.id,
               "api_key" => "synch_existing",
               "api_key_id" => "key-existing",
               "base_url" => "",
               "source" => "comma",
               "enabled" => true
             })

    # Seed a recent cancelled Oban job within the 600s cooldown window.
    {:ok, job} =
      Oban.insert(
        Comma.Oban,
        Comma.Workers.SynchronicityProvision.new(%{"workspace_id" => workspace.id})
      )

    Repo.update_all(
      from(j in Oban.Job, where: j.id == ^job.id),
      set: [state: "cancelled"]
    )

    assert {:ok, %{available: false, writable: false, detail: cooldown_detail}} =
             Salix.Bindings.AgentDrive.status(group_id)

    assert cooldown_detail =~ "cooling down"

    # Once past the 600s cooldown window, status re-enqueues and reports provisioning.
    expired_at = DateTime.add(SystemsClock.timestamp(:utc_datetime_usec), -601, :second)

    Repo.update_all(
      from(j in Oban.Job, where: j.id == ^job.id),
      set: [scheduled_at: expired_at]
    )

    assert {:ok, %{available: false, writable: false, detail: retrying_detail}} =
             Salix.Bindings.AgentDrive.status(group_id)

    assert retrying_detail == SalixAgent.DriveMount.describe(:not_provisioned)
  end
end
