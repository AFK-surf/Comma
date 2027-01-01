defmodule Comma.Synchronicity.AgentKeyTest do
  @moduledoc """
  Comma mints one member org key per Workspace and hands it to Salix as the
  Workspace group's Drive binding. The control plane and the Salix binding
  store are both stubbed: what is asserted is the contract between the two.
  """
  use SystemsClock.Case, async: false

  use SalixAgent.TestSupport.Settle, scope: ["Elixir.Comma"]
  import Ecto.Query

  alias Comma.Data.Workspace
  alias Comma.Repo
  alias Comma.Synchronicity

  @secret String.duplicate("x", 32)

  defmodule Stub do
    @behaviour Comma.Synchronicity.Client

    @impl true
    def provision_workspace(workspace_id, _name, _owner) do
      {:ok,
       %{
         sync_org_id: "org-" <> workspace_id,
         sync_org_slug: "comma-" <> workspace_id,
         sync_network_id: "net-" <> workspace_id,
         sync_user_id: "su",
         created: true
       }}
    end

    @impl true
    def enroll_device(_workspace_id, _nk, _label, _owner), do: {:error, :not_provisioned}

    @impl true
    def mint_api_key(workspace_id, owner, name) do
      notify_test({:mint, workspace_id, owner, name})

      case SystemsRuntime.get_env(:comma_core, :agent_key_test_mint, :ok) do
        :ok ->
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

        other ->
          other
      end
    end

    @impl true
    def revoke_api_key(workspace_id, key_id) do
      notify_test({:revoke, workspace_id, key_id})
      SystemsRuntime.get_env(:comma_core, :agent_key_test_revoke, :ok)
    end

    defp notify_test(msg) do
      pid = SystemsRuntime.get_env(:comma_core, :agent_key_test_pid) || SystemsRuntime.Proc.self()
      SystemsRuntime.Proc.send(pid, msg)
    end
  end

  # The Salix side, as `Comma.Salix.Client` reaches it: one binding per group,
  # kept in the application environment, with the lookup semantics of
  # `Salix.Control.DriveBindings.stored/1` (a disabled row is a row) and the
  # merge semantics of its `put/2` (a field left out keeps its value).
  defmodule SalixStub do
    @behaviour Comma.Salix.Client

    @impl true
    def provision_workspace_scope(_workspace), do: :ok
    @impl true
    def resolve_workspace_scope(workspace), do: {:ok, workspace}
    @impl true
    def get_workspace_agent_models(_workspace), do: {:error, :unused}
    @impl true
    def update_workspace_agent_model(_workspace, _role, _model), do: {:error, :unused}
    @impl true
    def update_workspace_vm(_workspace, _vm), do: {:error, :unused}
    @impl true
    def create_group_conversation(_workspace, _attrs), do: {:error, :unused}
    @impl true
    def ensure_group_router_conversation(_workspace), do: {:error, :unused}
    @impl true
    def append_group_router_conversation_message(_workspace, _attrs), do: {:error, :unused}
    @impl true
    def list_group_conversations(_workspace, _opts), do: {:error, :unused}
    @impl true
    def search_group_tasks(_workspace, _query, _opts), do: {:error, :unused}
    @impl true
    def get_group_conversation(_workspace, _conversation_id), do: {:error, :unused}
    @impl true
    def list_group_conversation_pins(_workspace), do: {:error, :unused}
    @impl true
    def pin_group_conversation(_workspace, _conversation_id), do: {:error, :unused}
    @impl true
    def unpin_group_conversation(_workspace, _conversation_id), do: {:error, :unused}
    @impl true
    def get_group_task_order(_workspace), do: {:error, :unused}
    @impl true
    def put_group_task_order(_workspace, _bucket, _ids), do: {:error, :unused}
    @impl true
    def conversation_activity_context(_workspace, _conversation_id), do: {:error, :unused}
    @impl true
    def list_agent_skills(_workspace), do: {:error, :unused}
    @impl true
    def append_group_conversation_message(_workspace, _conversation_id, _attrs),
      do: {:error, :unused}

    @impl true
    def get_group_conversation_messages(_workspace, _conversation_id), do: {:error, :unused}
    @impl true
    def read_agent_blob(_workspace, _agent_id, _ref, _max_bytes), do: {:error, :unused}
    @impl true
    def read_agent_file(_workspace, _path, _max_bytes), do: {:error, :unused}
    @impl true
    def write_agent_file(_workspace, _path, _body), do: {:error, :unused}

    @impl true
    def drive_binding(%{"default_group_id" => group_id}) do
      case bindings()[group_id] do
        nil -> {:error, :not_found}
        binding -> {:ok, binding}
      end
    end

    @impl true
    def put_drive_binding(%{"default_group_id" => group_id}, attrs) do
      case SystemsRuntime.get_env(:comma_core, :agent_key_test_binding_put, :ok) do
        :ok ->
          current = bindings()[group_id] || %{"enabled" => true, "retired_key_ids" => []}

          retired =
            cond do
              Map.has_key?(attrs, "retired_key_ids") ->
                List.wrap(attrs["retired_key_ids"])

              true ->
                added = List.wrap(attrs["add_retired_key_ids"])
                removed = MapSet.new(List.wrap(attrs["remove_retired_key_ids"]))
                deferred = MapSet.new(List.wrap(attrs["defer_retired_key_ids"]))

                base =
                  (List.wrap(current["retired_key_ids"]) ++ added)
                  |> Enum.uniq()
                  |> Enum.reject(&MapSet.member?(removed, &1))

                if MapSet.size(deferred) == 0 do
                  base
                else
                  {to_back, keep_front} = Enum.split_with(base, &MapSet.member?(deferred, &1))
                  keep_front ++ to_back
                end
            end

          patch =
            if attrs["fill_defaults"] == true do
              base_url =
                if is_binary(current["base_url"]) and current["base_url"] != "",
                  do: current["base_url"],
                  else: attrs["default_base_url"] || ""

              network =
                if is_binary(current["network"]) and current["network"] != "",
                  do: current["network"],
                  else: "default"

              space =
                if is_binary(current["space"]) and current["space"] != "",
                  do: current["space"],
                  else: "comma-drive"

              attrs
              |> Map.drop(["fill_defaults", "default_base_url"])
              |> Map.merge(%{"base_url" => base_url, "network" => network, "space" => space})
            else
              attrs
            end

          merged =
            current
            |> Map.merge(
              Map.drop(patch, [
                "add_retired_key_ids",
                "remove_retired_key_ids",
                "defer_retired_key_ids",
                "if_comma_enabled",
                "if_comma_source",
                "if_api_key",
                "if_not_exists",
                "if_prev_api_key_id",
                "if_prev_sync_org_id",
                "if_prev_org_slug"
              ])
            )
            |> Map.put("retired_key_ids", retired)
            |> Map.put("group_id", group_id)

          SystemsRuntime.put_env(
            :comma_core,
            :agent_key_test_bindings,
            Map.put(bindings(), group_id, merged)
          )

          {:ok, Map.delete(merged, "api_key")}

        other ->
          other
      end
    end

    def seed(group_id, binding) do
      SystemsRuntime.put_env(
        :comma_core,
        :agent_key_test_bindings,
        Map.put(bindings(), group_id, binding)
      )
    end

    def bindings, do: SystemsRuntime.get_env(:comma_core, :agent_key_test_bindings, %{})
  end

  setup do
    owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(owner) end)

    previous_salix = SystemsRuntime.get_env(:comma_core, :salix_client)

    SystemsRuntime.put_env(:comma_core, :synchronicity,
      base_url: "http://sync.test",
      provisioning_secret: @secret
    )

    SystemsRuntime.put_env(:comma_core, :synchronicity_client, Stub)
    SystemsRuntime.put_env(:comma_core, :salix_client, SalixStub)
    SystemsRuntime.put_env(:comma_core, :agent_key_test_pid, SystemsRuntime.Proc.self())

    on_exit(fn ->
      SystemsRuntime.delete_env(:comma_core, :synchronicity)
      SystemsRuntime.delete_env(:comma_core, :synchronicity_client)
      SystemsRuntime.delete_env(:comma_core, :agent_key_test_pid)
      SystemsRuntime.delete_env(:comma_core, :agent_key_test_mint)
      SystemsRuntime.delete_env(:comma_core, :agent_key_test_revoke)
      SystemsRuntime.delete_env(:comma_core, :agent_key_test_bindings)
      SystemsRuntime.delete_env(:comma_core, :agent_key_test_binding_put)

      case previous_salix do
        nil -> SystemsRuntime.delete_env(:comma_core, :salix_client)
        value -> SystemsRuntime.put_env(:comma_core, :salix_client, value)
      end
    end)

    :ok
  end

  defp unique(prefix),
    do: prefix <> "-" <> Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))

  defp workspace do
    {:ok, user} = Comma.Accounts.create_user(%{"email" => unique("owner") <> "@comma.test"})
    workspace_id = unique("wsp")
    {:ok, _} = Comma.Workspaces.create_for_user(user["id"], %{"workspace_id" => workspace_id})

    Repo.update_all(
      from(w in Workspace, where: w.id == ^workspace_id),
      set: [sync_org_id: "org-" <> workspace_id, sync_network_id: "net-" <> workspace_id]
    )

    {Repo.get!(Workspace, workspace_id), user["id"]}
  end

  defp binding_of(%Workspace{salix_group_id: group_id}), do: SalixStub.bindings()[group_id]

  test "the first call mints a member key and stores it as the group's Drive binding" do
    {workspace, user_id} = workspace()

    assert {:ok, :minted} = Synchronicity.ensure_agent_key(workspace)
    assert_received {:mint, workspace_id, %{subject: ^user_id}, "comma-agent"}
    assert workspace_id == workspace.id

    assert %{
             "base_url" => "http://sync.test",
             "org_slug" => org_slug,
             "network" => "default",
             "space" => "comma-drive",
             "api_key" => "synch_" <> _,
             "api_key_id" => "key-" <> _,
             "source" => "comma",
             "enabled" => true
           } = binding_of(workspace)

    assert org_slug == "comma-" <> workspace.id
  end

  test "a binding an operator entered by hand is never replaced" do
    {workspace, _user_id} = workspace()

    SalixStub.seed(workspace.salix_group_id, %{
      "source" => "manual",
      "api_key" => "synch_operator",
      "api_key_id" => ""
    })

    assert {:ok, :manual} = Synchronicity.ensure_agent_key(workspace)
    assert {:ok, :manual} = Synchronicity.rotate_agent_key(workspace.id)
    refute_received {:mint, _, _, _}
    refute_received {:revoke, _, _}
    assert binding_of(workspace)["api_key"] == "synch_operator"
  end

  test "rotation mints a new key, stores it and revokes the current one" do
    {workspace, _user_id} = workspace()
    assert {:ok, :minted} = Synchronicity.ensure_agent_key(workspace)
    old_key_id = binding_of(workspace)["api_key_id"]

    assert {:ok, :minted} = Synchronicity.rotate_agent_key(workspace.id)
    assert_received {:revoke, _workspace_id, ^old_key_id}
    assert binding_of(workspace)["api_key_id"] != old_key_id
    assert binding_of(workspace)["retired_key_ids"] == []
  end

  test "a rotation whose revocation is not confirmed says so and retries it later" do
    {workspace, _user_id} = workspace()
    assert {:ok, :minted} = Synchronicity.ensure_agent_key(workspace)
    assert_received {:mint, _, _, _}
    old_key_id = binding_of(workspace)["api_key_id"]

    SystemsRuntime.put_env(:comma_core, :agent_key_test_revoke, {:error, {:retryable, :timeout}})

    assert {:error, {:retryable, {:revoke_pending, %{key_ids: [^old_key_id], reason: reason}}}} =
             Synchronicity.rotate_agent_key(workspace.id)

    assert reason == {:retryable, :timeout}
    assert_received {:mint, _, _, _}
    assert_received {:revoke, _workspace_id, ^old_key_id}

    # The agent is already on the new key; the old one is on record as live.
    new_key_id = binding_of(workspace)["api_key_id"]
    assert new_key_id != old_key_id
    assert binding_of(workspace)["retired_key_ids"] == [old_key_id]

    # Convergence retries the revocation and is not done until it lands.
    assert {:error, {:retryable, {:revoke_pending, %{key_ids: [^old_key_id]}}}} =
             Synchronicity.ensure_agent_key(workspace)

    assert_received {:revoke, _workspace_id, ^old_key_id}
    refute_received {:mint, _, _, _}

    SystemsRuntime.put_env(:comma_core, :agent_key_test_revoke, :ok)
    assert {:ok, :present} = Synchronicity.ensure_agent_key(workspace)
    assert_received {:revoke, _workspace_id, ^old_key_id}
    assert binding_of(workspace)["api_key_id"] == new_key_id
    assert binding_of(workspace)["retired_key_ids"] == []
  end

  test "a key the binding store cannot keep is revoked, not orphaned" do
    {workspace, _user_id} = workspace()
    SystemsRuntime.put_env(:comma_core, :agent_key_test_binding_put, {:error, :unavailable})

    assert {:error, {:retryable, {:drive_binding, :unavailable}}} =
             Synchronicity.ensure_agent_key(workspace)

    assert_received {:mint, _, _, _}
    assert_received {:revoke, _workspace_id, "key-" <> _}
    assert binding_of(workspace) == nil
  end

  test "status self-heals a legacy active Workspace missing Synchronicity ids" do
    {workspace, user_id} = workspace()

    Repo.update_all(
      from(w in Workspace, where: w.id == ^workspace.id),
      set: [status: "active", sync_org_id: nil, sync_network_id: nil]
    )

    assert {:ok,
            %{configured: true, provisioned: false, status: "provisioning", agent_access: false}} =
             Synchronicity.status(user_id)

    assert %{success: 1} = Oban.drain_queue(Comma.Oban, queue: :comma_drive)
    assert_received {:mint, workspace_id, %{subject: ^user_id}, "comma-agent"}
    assert workspace_id == workspace.id

    assert {:ok, %{configured: true, provisioned: true, status: "ready", agent_access: true}} =
             Synchronicity.status(user_id)
  end

  test "status self-heals a Workspace with Synchronicity ids but no Drive binding row" do
    {workspace, user_id} = workspace()

    Repo.update_all(
      from(w in Workspace, where: w.id == ^workspace.id),
      set: [status: "active"]
    )

    assert {:ok, %{configured: true, provisioned: true, status: "ready", agent_access: false}} =
             Synchronicity.status(user_id)

    assert %{success: 1} = Oban.drain_queue(Comma.Oban, queue: :comma_drive)
    assert_received {:mint, workspace_id, %{subject: ^user_id}, "comma-agent"}
    assert workspace_id == workspace.id

    assert {:ok, %{configured: true, provisioned: true, status: "ready", agent_access: true}} =
             Synchronicity.status(user_id)
  end

  test "status and group self-heal do not enqueue over a disabled operator binding" do
    {workspace, user_id} = workspace()

    Repo.update_all(
      from(w in Workspace, where: w.id == ^workspace.id),
      set: [status: "active"]
    )

    SalixStub.seed(workspace.salix_group_id, %{
      "source" => "manual",
      "api_key" => "synch_operator",
      "api_key_id" => "",
      "enabled" => false
    })

    assert {:ok, %{provisioned: true, agent_access: false}} = Synchronicity.status(user_id)
    assert {:ok, :skipped} = Synchronicity.ensure_enqueued_for_group(workspace.salix_group_id)

    assert %{success: 0, failure: 0, cancelled: 0} =
             Oban.drain_queue(Comma.Oban, queue: :comma_drive)

    refute_received {:mint, _, _, _}
  end

  test "status cools down after a cancelled Drive job while explicit enqueue still retries" do
    {workspace, user_id} = workspace()

    Repo.update_all(
      from(w in Workspace, where: w.id == ^workspace.id),
      set: [status: "active"]
    )

    SystemsRuntime.put_env(:comma_core, :agent_key_test_mint, {:error, :auth})

    assert {:ok, %{agent_access: false}} = Synchronicity.status(user_id)
    assert %{cancelled: 1} = Oban.drain_queue(Comma.Oban, queue: :comma_drive)

    # Repeated status reads within the cooldown window do not enqueue a storm.
    assert {:ok, %{agent_access: false}} = Synchronicity.status(user_id)

    assert %{success: 0, failure: 0, cancelled: 0} =
             Oban.drain_queue(Comma.Oban, queue: :comma_drive)

    # Explicit operator retry still runs immediately.
    SystemsRuntime.put_env(:comma_core, :agent_key_test_mint, :ok)
    assert {:ok, _job} = Synchronicity.enqueue(workspace.id)
    assert %{success: 1} = Oban.drain_queue(Comma.Oban, queue: :comma_drive)
    assert {:ok, %{agent_access: true}} = Synchronicity.status(user_id)
  end

  test "provision_workspace_by_id also ensures the Salix Drive binding" do
    {workspace, user_id} = workspace()

    Repo.update_all(
      from(w in Workspace, where: w.id == ^workspace.id),
      set: [status: "active", sync_org_id: nil, sync_network_id: nil]
    )

    assert {:ok, %{sync_org_id: "org-" <> _, sync_network_id: "net-" <> _}} =
             Synchronicity.provision_workspace_by_id(workspace.id)

    assert_received {:mint, workspace_id, %{subject: ^user_id}, "comma-agent"}
    assert workspace_id == workspace.id
    assert binding_of(workspace)["source"] == "comma"
  end

  test "incomplete comma binding is repaired by ensure_agent_key, status, and ensure_enqueued_for_group" do
    {workspace, user_id} = workspace()

    Repo.update_all(
      from(w in Workspace, where: w.id == ^workspace.id),
      set: [status: "active"]
    )

    # A comma row missing base_url (incomplete) should not be treated as ready/skipped.
    SalixStub.seed(workspace.salix_group_id, %{
      "source" => "comma",
      "enabled" => true,
      "base_url" => "",
      "org_slug" => "comma-" <> workspace.id,
      "network" => "default",
      "space" => "comma-drive",
      "api_key" => "synch_existing",
      "api_key_id" => "key-existing"
    })

    assert {:ok, %{agent_access: false}} = Synchronicity.status(user_id)
    assert %{success: 1} = Oban.drain_queue(Comma.Oban, queue: :comma_drive)
    assert binding_of(workspace)["base_url"] == "http://sync.test"
    assert {:ok, %{agent_access: true}} = Synchronicity.status(user_id)

    # A comma row missing api_key triggers ensure_enqueued_for_group and re-mints.
    SalixStub.seed(workspace.salix_group_id, %{
      "source" => "comma",
      "enabled" => true,
      "base_url" => "http://sync.test",
      "org_slug" => "",
      "network" => "default",
      "space" => "comma-drive",
      "api_key" => "",
      "api_key_id" => ""
    })

    assert {:ok, %Oban.Job{}} = Synchronicity.ensure_enqueued_for_group(workspace.salix_group_id)
    assert %{success: 1} = Oban.drain_queue(Comma.Oban, queue: :comma_drive)
    assert_received {:mint, _, _, "comma-agent"}
    assert binding_of(workspace)["org_slug"] == "comma-" <> workspace.id
  end

  test "ensure_enqueued does not cool down after a completed job if the binding later disappears" do
    {workspace, user_id} = workspace()

    Repo.update_all(
      from(w in Workspace, where: w.id == ^workspace.id),
      set: [status: "active"]
    )

    assert {:ok, %{agent_access: false}} = Synchronicity.status(user_id)
    assert %{success: 1} = Oban.drain_queue(Comma.Oban, queue: :comma_drive)
    assert_received {:mint, _, _, "comma-agent"}
    assert {:ok, %{agent_access: true}} = Synchronicity.status(user_id)

    # Binding disappears shortly after the completed job; self-heal must re-enqueue immediately.
    SystemsRuntime.put_env(
      :comma_core,
      :agent_key_test_bindings,
      Map.delete(SalixStub.bindings(), workspace.salix_group_id)
    )

    assert {:ok, %{agent_access: false}} = Synchronicity.status(user_id)
    assert %{success: 1} = Oban.drain_queue(Comma.Oban, queue: :comma_drive)
    assert_received {:mint, _, _, "comma-agent"}
    assert {:ok, %{agent_access: true}} = Synchronicity.status(user_id)
  end
end
