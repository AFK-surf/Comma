defmodule SalixWeb.StillfailWorkspaceConnectTest do
  @moduledoc """
  A still.fail station's connect names its still.fail workspace as it
  connects (`stillfail_workspace`); a Group takes one device of a workspace,
  so that workspace's usage and chats count once. Another device of the same
  workspace is refused until the first is removed; a device of another
  workspace connects.
  """
  use SystemsClock.Case, async: false
  use SalixAgent.TestSupport.Settle, scope: ["Elixir.SalixWeb", "Elixir.SalixEnv"]

  alias SalixEnv.StillfailDevices

  defmodule Client do
    @moduledoc "A still.fail station's connect: it reports `connected` to the test."
    use WebSockex

    def start(token, workspace, test_pid) do
      ws = String.replace(SalixWeb.Application.base_url(), "http://", "ws://")

      query =
        URI.encode_query(%{
          "name" => "WS · mac",
          "os" => "darwin",
          "stillfail_workspace" => workspace
        })

      WebSockex.start(ws <> "/v1/connect?" <> query, __MODULE__, test_pid,
        extra_headers: [{"authorization", "Bearer " <> token}]
      )
    end

    @impl true
    def handle_frame({:text, raw}, test_pid) do
      case Jason.decode!(raw) do
        %{"type" => "connected"} = connected ->
          SystemsRuntime.Proc.send(test_pid, {:connected, connected})
          {:ok, test_pid}

        %{"type" => "heartbeat"} ->
          {:reply, {:text, Jason.encode!(%{"type" => "heartbeat"})}, test_pid}

        _ ->
          {:ok, test_pid}
      end
    end
  end

  setup do
    {:ok, tenant} = Salix.Control.Tenants.create(%{"name" => "still.fail workspaces"})
    tenant_id = tenant["tenant_id"]
    {:ok, group} = Salix.Control.Groups.create(%{"name" => "Comma WS"}, tenant_id)
    {:ok, tenant_id: tenant_id, group_id: group["group_id"]}
  end

  defp token(group_id, tenant_id, meta \\ %{}) do
    {:ok, "comma " <> rest} = StillfailDevices.connect_line(group_id, tenant_id, meta)
    [_server, token] = String.split(rest, " ")
    token
  end

  defp connect(token, workspace) do
    case Client.start(token, workspace, SystemsRuntime.Proc.self()) do
      {:ok, pid} ->
        on_exit(fn ->
          if SystemsRuntime.Proc.alive?(pid), do: SystemsRuntime.Proc.exit(pid, :kill)
        end)

        settle_receive({:connected, connected})
        {:ok, Map.put(connected, "client", pid)}

      {:error, error} ->
        {:error, error}
    end
  end

  test "a Group takes one still.fail device of a workspace", %{tenant_id: tenant, group_id: group} do
    first = token(group, tenant)
    second = token(group, tenant)

    assert {:ok, %{"device_id" => first_device}} = connect(first, "ws_one")

    assert {:error, %WebSockex.RequestError{code: 409}} = connect(second, "ws_one")

    # The same station connecting again is its own device, not another.
    assert {:ok, %{"device_id" => ^first_device}} = connect(first, "ws_one")

    # Another workspace connects; the first workspace's device removed, the second takes it.
    assert {:ok, _} = connect(token(group, tenant), "ws_two")
    assert :ok = StillfailDevices.remove(group, first_device)
    assert {:ok, %{"device_id" => second_device}} = connect(second, "ws_one")

    # An agent's tool reads them within one bounded read, as the plugin lists them.
    {:ok, listed} = StillfailDevices.list(group)
    assert {:ok, paged, false} = StillfailDevices.first_page(group)
    assert Enum.sort_by(paged, & &1["id"]) == Enum.sort_by(listed, & &1["id"])

    assert %{"connected" => true, "name" => "WS · mac", "workspace" => nil} =
             Enum.find(paged, &(&1["id"] == second_device))
  end

  defmodule MentorWorkspaceObserver do
    @moduledoc "Stands in for CFT's `BridgeForTeams.Operators`: tells the test."
    def mentor_workspace_ready(tenant_id, group_id) do
      if pid = SystemsRuntime.get_env(:salix_web, :mentor_workspace_test_pid),
        do: SystemsRuntime.Proc.send(pid, {:mentor_workspace_ready, tenant_id, group_id})

      :ok
    end
  end

  test "only a workspace's first claim for a Group tells an AI colleague of a new mentor",
       %{tenant_id: tenant, group_id: group} do
    SystemsRuntime.put_env(:salix_web, :mentor_workspace_test_pid, SystemsRuntime.Proc.self())
    SystemsRuntime.put_env(:salix_web, :operators_module, MentorWorkspaceObserver)

    on_exit(fn ->
      SystemsRuntime.delete_env(:salix_web, :mentor_workspace_test_pid)
      SystemsRuntime.delete_env(:salix_web, :operators_module)
    end)

    first = token(group, tenant)

    # The first claim of the workspace, once the connect is verified.
    assert {:ok, _} = connect(first, "ws_mentor")
    settle_receive({:mentor_workspace_ready, ^tenant, ^group})

    # The same station connecting again claims nothing new.
    assert {:ok, _} = connect(first, "ws_mentor")

    # Another device of the same workspace is refused before it registers.
    assert {:error, %WebSockex.RequestError{code: 409}} =
             connect(token(group, tenant), "ws_mentor")

    refute_received {:mentor_workspace_ready, _, _}
  end

  test "a CFT Swarm's Group takes one Monoid line until its station is removed",
       %{tenant_id: tenant, group_id: group} do
    assert {:ok, "comma " <> _line} = StillfailDevices.connect_swarm_line(group, tenant, %{})

    # The first line is refused another even before its station ever connects.
    assert {:error, :too_many_stillfail_stations} =
             StillfailDevices.connect_swarm_line(group, tenant, %{})

    assert {:ok, [%{"id" => device, "connected" => false}]} = StillfailDevices.list(group)
    assert :ok = StillfailDevices.remove(group, device)
    assert {:ok, "comma " <> _line} = StillfailDevices.connect_swarm_line(group, tenant, %{})
  end

  test "stillfail_owner_email metadata is exposed on StillfailDevices and wakes station_task_index_observer",
       %{tenant_id: tenant, group_id: group} do
    test_pid = SystemsRuntime.Proc.self()
    prev_observer = SystemsRuntime.get_env(:salix_web, :station_task_index_observer)

    defmodule OwnerEmailObserver do
      def station_tasks_changed(group_id) do
        if pid = SystemsRuntime.get_env(:salix_web, :stillfail_owner_email_test_pid) do
          SystemsRuntime.Proc.send(pid, {:station_tasks_changed, group_id})
        end

        :ok
      end
    end

    SystemsRuntime.put_env(:salix_web, :stillfail_owner_email_test_pid, test_pid)
    SystemsRuntime.put_env(:salix_web, :station_task_index_observer, OwnerEmailObserver)

    on_exit(fn ->
      SystemsRuntime.delete_env(:salix_web, :stillfail_owner_email_test_pid)

      if prev_observer do
        SystemsRuntime.put_env(:salix_web, :station_task_index_observer, prev_observer)
      else
        SystemsRuntime.delete_env(:salix_web, :station_task_index_observer)
      end
    end)

    assert {:ok, %{"device_id" => device_id, "client" => client}} =
             connect(token(group, tenant), "ws_owner")

    :ok =
      WebSockex.send_frame(
        client,
        {:text,
         Jason.encode!(%{
           "type" => "metadata",
           "capabilities" => %{
             "tasks" => 2,
             "stillfail_owner_email" => "  Owner@Stillfail.Test "
           }
         })}
      )

    settle_receive({:station_tasks_changed, ^group})

    assert %{^device_id => "owner@stillfail.test"} =
             StillfailDevices.owner_emails_by_device(group)

    assert {:ok, [shown]} = StillfailDevices.list(group)
    assert shown["owner_email"] == "owner@stillfail.test"

    # A subsequent metadata update carrying an updated stillfail_owner_active_at
    # (with the same stillfail_owner_email) updates StillfailDevices without
    # re-triggering station_tasks_changed.
    active_ts = 1_795_200_000_000

    :ok =
      WebSockex.send_frame(
        client,
        {:text,
         Jason.encode!(%{
           "type" => "metadata",
           "capabilities" => %{
             "tasks" => 2,
             "stillfail_owner_email" => "  Owner@Stillfail.Test ",
             "stillfail_owner_active_at" => active_ts
           }
         })}
      )

    settle_until(fn ->
      match?(%{^device_id => ^active_ts}, StillfailDevices.owner_active_at_by_device(group))
    end)

    refute_received {:station_tasks_changed, ^group}

    assert {:ok, [shown_after]} = StillfailDevices.list(group)
    assert shown_after["owner_active_at"] == active_ts
  end

  test "the station's metadata says its workspace, and the list shows it",
       %{tenant_id: tenant, group_id: group} do
    assert {:ok, %{"device_id" => device, "client" => client}} =
             connect(token(group, tenant), "ws_one")

    metadata = fn workspace ->
      WebSockex.send_frame(
        client,
        {:text,
         Jason.encode!(%{
           "type" => "metadata",
           "capabilities" => %{"tasks" => 2, "stillfail_workspace" => workspace}
         })}
      )
    end

    shown = fn ->
      {:ok, listed} = StillfailDevices.list(group)
      Enum.find(listed, &(&1["id"] == device))["workspace"]
    end

    :ok =
      metadata.(%{
        "id" => "ws_one",
        "name" => "Acme",
        "emoji" => "🦊",
        "icon" => "https://example.com/acme.png",
        "station" => "mac",
        "stations" => [%{"id" => "s1", "name" => "mac"}, %{"id" => "s2", "name" => "studio"}]
      })

    settle()

    assert shown.() == %{
             "name" => "Acme",
             "emoji" => "🦊",
             "station" => "mac",
             "station_count" => 2,
             "stations" => [%{"id" => "s1", "name" => "mac"}, %{"id" => "s2", "name" => "studio"}]
           }

    # Said again as it changes (a rename, a station gone), the list follows.
    :ok =
      metadata.(%{
        "id" => "ws_one",
        "name" => "Acme Labs",
        "station" => "mac",
        "stations" => [%{"id" => "s1"}]
      })

    settle()

    assert shown.() == %{
             "name" => "Acme Labs",
             "emoji" => nil,
             "station" => "mac",
             "station_count" => 1,
             "stations" => []
           }

    # A station is listed once, by its first id, trimmed; what is not one is left out.
    :ok =
      metadata.(%{
        "id" => "ws_one",
        "name" => "Acme Labs",
        "station" => "mac",
        "stations" => [
          %{"id" => " s1 ", "name" => " mac "},
          %{"id" => "s1", "name" => "again"},
          %{"id" => "s3", "name" => " "},
          "studio"
        ]
      })

    settle()

    assert %{"station_count" => 4, "stations" => [%{"id" => "s1", "name" => "mac"}]} =
             shown.()

    # A station that names no list says no stations.
    :ok = metadata.(%{"id" => "ws_one", "name" => "Acme Labs", "station" => "mac"})
    settle()
    refute Map.has_key?(shown.(), "stations")
  end

  test "connected frame reports product, tenant_name, and group_name for CFT and personal Comma" do
    {:ok, cft_tenant} =
      Salix.Control.Tenants.create_preallocated(
        %{"name" => "Acme Org", "product" => "cft"},
        SalixStore.Ids.new_tenant_id()
      )

    {:ok, cft_group} =
      Salix.Control.Groups.create(%{"name" => "Core Swarm"}, cft_tenant["tenant_id"])

    assert {:ok, cft_connected} =
             connect(
               token(cft_group["group_id"], cft_tenant["tenant_id"], %{"product" => "cft"}),
               "ws_cft_meta"
             )

    assert cft_connected["product"] == "cft"
    assert cft_connected["tenant_name"] == "Acme Org"
    assert cft_connected["group_name"] == "Core Swarm"
    assert cft_connected["owner_user_id"] == nil

    {:ok, personal_tenant} =
      Salix.Control.Tenants.create_preallocated(
        %{"name" => "Lin's Workspace", "product" => "comma"},
        SalixStore.Ids.new_tenant_id()
      )

    {:ok, personal_group} =
      Salix.Control.Groups.create(%{"name" => "Default"}, personal_tenant["tenant_id"])

    assert {:ok, personal_connected} =
             connect(
               token(personal_group["group_id"], personal_tenant["tenant_id"], %{
                 "owner_user_id" => "usr_lin",
                 "workspace_id" => "ws_lin"
               }),
               "ws_personal_meta"
             )

    assert personal_connected["product"] == "comma"
    assert personal_connected["tenant_name"] == "Lin's Workspace"
    assert personal_connected["group_name"] == "Default"
    assert personal_connected["owner_user_id"] == "usr_lin"
  end

  test "still.fail station stays visible when >100 dev-sbx-* coding sandboxes precede it in S3",
       %{tenant_id: tenant, group_id: group} do
    # Seed 105 coding sandbox devices (`dev-sbx-*` sorts before `dev_*` because '-' < '_').
    for idx <- 1..105 do
      conv_id = "cnv1_#{String.pad_leading(Integer.to_string(idx), 4, "0")}"
      device_id = SalixStore.CodingSandboxes.device_id(conv_id)
      key = SalixStore.Keys.ctl_group_device(tenant, group, device_id)

      record = %{
        "device_id" => device_id,
        "tenant_id" => tenant,
        "group_id" => group,
        "status" => "disconnected",
        "meta" => %{"kind" => "coding_sandbox"}
      }

      {:ok, _} = SalixStore.S3.put(key, Jason.encode!(record))
    end

    sf_token = token(group, tenant)
    assert {:ok, %{"device_id" => sf_device}} = connect(sf_token, "ws_past_100")

    assert {:ok, true} = StillfailDevices.exists?(group)
    assert {:ok, [%{"id" => ^sf_device, "connected" => true}]} = StillfailDevices.list(group)

    assert {:ok, [%{"id" => ^sf_device, "connected" => true}], false} =
             StillfailDevices.first_page(group)

    assert {:ok, %{"id" => ^sf_device}} = StillfailDevices.get(group, sf_device)
  end

  test "concurrent workspace claims allow exactly one device per workspace in a Group",
       %{tenant_id: tenant, group_id: group} do
    _t1 = token(group, tenant)
    _t2 = token(group, tenant)
    {:ok, [d1, d2]} = SalixStore.StillfailStations.list_device_ids(tenant, group)

    results =
      [d1, d2]
      |> Task.async_stream(
        fn dev -> StillfailDevices.claim_workspace(tenant, group, dev, "ws_race") end,
        max_concurrency: 2,
        ordered: false
      )
      |> Enum.map(fn {:ok, res} -> res end)

    assert Enum.count(results, &match?({:ok, _}, &1)) == 1
    assert Enum.count(results, &match?({:error, {:workspace_held, _}}, &1)) == 1
  end

  test "link_swarm_station shares an owned station across same-tenant groups, unlinks safely, and cascades on owner disconnect",
       %{tenant_id: tenant, group_id: owner_group} do
    borrower_group = SalixStore.Ids.new_group_id(tenant)
    third_group = SalixStore.Ids.new_group_id(tenant)
    other_tenant = SalixStore.Ids.new_tenant_id()
    other_group = SalixStore.Ids.new_group_id(other_tenant)

    owner_token = token(owner_group, tenant)
    assert {:ok, %{"device_id" => device_id}} = connect(owner_token, "ws_org_shared")

    # A never-connected pending token in another group is excluded from list_tenant_owned.
    {:ok, %{"group_id" => pending_group}} =
      Salix.Control.Groups.create(%{"name" => "Pending"}, tenant)

    assert {:ok, "comma " <> _} = StillfailDevices.connect_swarm_line(pending_group, tenant, %{})

    # Tenant-wide owned listing returns only the connected/paired owner station, never the pending shell.
    assert {:ok, [owned_item]} = StillfailDevices.list_tenant_owned(tenant)
    assert owned_item["group_id"] == owner_group
    assert owned_item["device_id"] == device_id
    assert owned_item["workspace_id"] == "ws_org_shared"
    assert owned_item["connected"] == true

    # Cross-tenant reuse rejected.
    assert {:error, :cross_tenant} =
             StillfailDevices.link_swarm_station(tenant, other_group, owner_group, device_id)

    # Link into borrower_group succeeds.
    assert {:ok, linked} =
             StillfailDevices.link_swarm_station(tenant, borrower_group, owner_group, device_id)

    assert linked["id"] == device_id
    assert linked["connected"] == true
    assert linked["shared"] == true
    assert linked["source_group_id"] == owner_group

    # Borrower sees the shared station via exists?/list/get and resolves owner_group.
    assert {:ok, true} = StillfailDevices.exists?(borrower_group)

    assert {:ok,
            [
              %{
                "id" => ^device_id,
                "shared" => true,
                "source_group_id" => ^owner_group,
                "connected" => true
              }
            ]} =
             StillfailDevices.list(borrower_group)

    assert {:ok, %{"id" => ^device_id, "shared" => true}} =
             StillfailDevices.get(borrower_group, device_id)

    assert StillfailDevices.owner_group(tenant, borrower_group, device_id) == owner_group

    # Chained borrowing (owner -> borrower -> third) is rejected.
    assert {:error, :source_not_owned} =
             StillfailDevices.link_swarm_station(tenant, third_group, borrower_group, device_id)

    # Unlinking borrower removes ONLY borrower's link; owner's Device stays intact and connected.
    assert :ok = StillfailDevices.remove(borrower_group, device_id)
    assert {:ok, false} = StillfailDevices.exists?(borrower_group)
    assert {:ok, []} = StillfailDevices.list(borrower_group)

    assert {:ok, [%{"id" => ^device_id, "shared" => false, "connected" => true}]} =
             StillfailDevices.list(owner_group)

    assert {:ok, %{"status" => "connected"}} =
             SalixEnv.Registry.get_device(tenant, owner_group, device_id)

    # Re-link borrower and third_group, then disconnect owner -> cascades to all borrowers.
    assert {:ok, _} =
             StillfailDevices.link_swarm_station(tenant, borrower_group, owner_group, device_id)

    assert {:ok, _} =
             StillfailDevices.link_swarm_station(tenant, third_group, owner_group, device_id)

    assert :ok = StillfailDevices.remove(owner_group, device_id)
    assert {:ok, []} = StillfailDevices.list(owner_group)
    assert {:ok, []} = StillfailDevices.list(borrower_group)
    assert {:ok, []} = StillfailDevices.list(third_group)
    assert {:error, :not_found} = SalixEnv.Registry.get_device(tenant, owner_group, device_id)
  end
end
