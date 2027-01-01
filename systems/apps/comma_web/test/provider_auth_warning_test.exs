defmodule CommaWeb.ProviderAuthWarningTest do
  require SystemsRuntime.Proc

  use SystemsClock.Case, async: false

  use SalixAgent.TestSupport.Settle,
    scope: ["Elixir.CommaWeb", "Elixir.Comma", "Elixir.SalixAgent"]

  import Comma.WorkspaceTestSupport
  import Ecto.Query
  import Plug.Conn
  import Plug.Test

  alias Comma.{Accounts, Recommendations, Repo, TeamWorkspaces}
  alias Comma.Data.Workspace
  alias CommaWeb.{HomeMail, ProactiveCheck, ProviderAuthWarning, Router, StationPresence}
  alias SalixAgent.{Control, TaskAgent, TaskModel}
  alias SalixAgent.SubscriptionStore, as: Store
  alias SalixEnv.Registry, as: EnvRegistry
  alias SalixIM.Conversations
  alias SalixStore.{AgentPGStore, Ids, Keys, Loops}
  alias SalixStore.S3.Fake, as: S3Fake
  alias SalixStore.Stations.{Events, Station}

  @opts Router.init([])
  @storage_key :binary.copy(<<11>>, 32)

  setup_all do
    unless SystemsRuntime.Proc.whereis(BillingCore.Repo), do: start_supervised!(BillingCore.Repo)
    Ecto.Adapters.SQL.Sandbox.mode(BillingCore.Repo, :manual)
    :ok
  end

  setup do
    comma_owner = CommaWeb.TestRepoSandbox.start_owner!(:transaction)
    billing_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(BillingCore.Repo, shared: true)

    old_key = SystemsRuntime.get_env(:salix_agent, :subscription_storage_key)
    old_salix_client = SystemsRuntime.get_env(:comma_core, :salix_client)
    SystemsRuntime.put_env(:salix_agent, :subscription_storage_key, @storage_key)
    SystemsRuntime.put_env(:comma_core, :salix_client, CommaWeb.SalixClient)

    on_exit(fn ->
      if old_key,
        do: SystemsRuntime.put_env(:salix_agent, :subscription_storage_key, old_key),
        else: SystemsRuntime.delete_env(:salix_agent, :subscription_storage_key)

      if old_salix_client,
        do: SystemsRuntime.put_env(:comma_core, :salix_client, old_salix_client),
        else: SystemsRuntime.delete_env(:comma_core, :salix_client)

      CommaWeb.TestRepoSandbox.stop_owner(comma_owner)
      Ecto.Adapters.SQL.Sandbox.stop_owner(billing_owner)
    end)

    :ok
  end

  test "router, worker, active loop, and station bindings surface warning in strict priority order" do
    {_user, token, workspace} = create_personal_workspace!("priority")
    tenant = workspace["salix_tenant_id"]
    group_id = workspace["default_group_id"]

    # Idle signed-out subscription with no usage stays silent.
    claude = insert_subscription!(tenant, "claude", "login", %{"email" => "lin@example.com"})
    codex = insert_subscription!(tenant, "codex", "login", %{"email" => "sam@example.com"})

    assert %{"warning" => nil} = get_warning(workspace["id"], token)

    # Priority 4a: direct runtime_subscription_bindings row for an ONLINE device hits codex.
    online_device_id = Ids.new_device_id()

    {:ok, run_id, _device} =
      connect_env_device!(tenant, group_id, online_device_id, [])

    on_exit(fn -> _ = EnvRegistry.mark_disconnected(run_id) end)

    {:ok, _} =
      Store.query(
        """
        INSERT INTO runtime_subscription_bindings
          (tenant_id,group_id,device_id,device_runtime_id,identity_material,account_id,enabled,status,failures,next_delivery_at)
        VALUES
          ($1,$2,$3,'rt_1','id_mat_1',$4,true,'ready',0,now())
        """,
        [tenant, group_id, online_device_id, codex["id"]]
      )

    assert %{
             "warning" => %{"profile_id" => codex_id, "provider" => "codex", "dismissed" => false}
           } =
             get_warning(workspace["id"], token)

    assert codex_id == codex["id"]

    # Priority 3: active Loop agent using Claude beats Priority 4 Station binding.
    {:ok, loop_agent} =
      Control.create(
        %{
          "group_id" => group_id,
          "role" => "worker",
          "name" => "Loop Worker",
          "model" => %{"kind" => "catalog", "model" => "claude-sonnet-5-5", "allow_paid" => false}
        },
        tenant
      )

    now_ms = SystemsClock.system_time(:millisecond)

    {:ok, paused_loop} =
      Loops.create(%{
        "id" => "loop_paused_#{SystemsRuntime.Proc.unique_integer([:positive])}",
        "tenant_id" => tenant,
        "group_id" => group_id,
        "agent_id" => loop_agent["agent_id"],
        "name" => "Paused Loop",
        "status" => "paused",
        "created_at" => now_ms,
        "updated_at" => now_ms
      })

    assert is_map(paused_loop)
    # Paused loop does not override Station binding.
    assert %{"warning" => %{"profile_id" => ^codex_id}} = get_warning(workspace["id"], token)

    {:ok, _active_loop} =
      Loops.create(%{
        "id" => "loop_active_#{SystemsRuntime.Proc.unique_integer([:positive])}",
        "tenant_id" => tenant,
        "group_id" => group_id,
        "agent_id" => loop_agent["agent_id"],
        "name" => "Active Loop",
        "status" => "active",
        "created_at" => now_ms,
        "updated_at" => now_ms
      })

    assert %{"warning" => %{"profile_id" => claude_id, "provider" => "claude"}} =
             get_warning(workspace["id"], token)

    assert claude_id == claude["id"]

    # Priority 2: default TaskModel / Worker using Codex beats Priority 3 Active Loop.
    {:ok, _} =
      TaskModel.put_new(
        tenant,
        group_id,
        %{"kind" => "catalog", "model" => "gpt-6.2-astra", "allow_paid" => false}
      )

    assert %{"warning" => %{"profile_id" => ^codex_id}} = get_warning(workspace["id"], token)

    # Priority 1: default Router using Claude beats Priority 2 Worker.
    {:ok, _} =
      Control.update(
        workspace["router_agent_id"],
        %{
          "model" => %{"kind" => "catalog", "model" => "claude-sonnet-5-5", "allow_paid" => false}
        },
        tenant
      )

    assert %{
             "warning" => %{
               "profile_id" => ^claude_id,
               "provider" => "claude",
               "account_label" => "lin@example.com",
               "dismissed" => false
             }
           } = get_warning(workspace["id"], token)
  end

  test "default_task_model overrides stale worker rec.model while nil default_task_model preserves legacy task_agent fallback" do
    {_user, token, workspace} = create_personal_workspace!("worker_ssot")
    tenant = workspace["salix_tenant_id"]
    group_id = workspace["default_group_id"]

    claude = insert_subscription!(tenant, "claude", "login", %{"email" => "lin@example.com"})
    _codex = insert_subscription!(tenant, "codex", "ok", %{"email" => "sam@example.com"})

    claude_choice = %{"kind" => "catalog", "model" => "claude-sonnet-5-5", "allow_paid" => false}
    codex_choice = %{"kind" => "catalog", "model" => "gpt-6.2-astra", "allow_paid" => false}

    # Router moved away from Claude onto healthy Codex.
    {:ok, _} = Control.update(workspace["router_agent_id"], %{"model" => codex_choice}, tenant)

    # Even with no worker_ids yet, a catalog default_task_model pointing to signed-out Claude warns.
    from(w in Workspace, where: w.id == ^workspace["id"])
    |> Repo.update_all(set: [salix_worker_agent_id: nil])

    assert {:ok, nil} = TaskAgent.get(group_id)
    assert {:ok, _} = TaskModel.put_new(tenant, group_id, claude_choice)
    claude_id = claude["id"]
    assert %{"warning" => %{"profile_id" => ^claude_id}} = get_warning(workspace["id"], token)

    # Legacy workspace: both task_agent_id and default_worker_agent_id retain stale catalog:claude rec["model"].
    assert {:ok, task_agent_id} = TaskAgent.ensure(%{tenant_id: tenant, group_id: group_id})
    {:ok, current_task_agent} = AgentPGStore.read_config(task_agent_id)

    {:ok, _} =
      AgentPGStore.put_config(
        task_agent_id,
        Map.put(current_task_agent.record, "model", claude_choice),
        current_task_agent.revision
      )

    {:ok, legacy_worker} =
      Control.create(
        %{
          "group_id" => group_id,
          "role" => "worker",
          "name" => "Legacy Default Worker",
          "model" => claude_choice
        },
        tenant
      )

    from(w in Workspace, where: w.id == ^workspace["id"])
    |> Repo.update_all(set: [salix_worker_agent_id: legacy_worker["agent_id"]])

    # Switching default_task_model to healthy catalog:codex masks stale worker rec["model"].
    assert {:ok, _} = TaskModel.put(tenant, group_id, codex_choice)
    assert %{"warning" => nil} = get_warning(workspace["id"], token)

    # Transient S3 500 reading ctl_group fails closed and never falls back to stale Claude rec["model"].
    S3Fake.set_fault({:fail, 500, :get, Keys.ctl_group(group_id)})
    assert %{"warning" => nil} = get_warning(workspace["id"], token)

    # Switching default_task_model to platform:worker also masks stale worker rec["model"].
    assert {:ok, _} = TaskModel.put(tenant, group_id, TaskModel.platform())
    assert %{"warning" => nil} = get_warning(workspace["id"], token)

    # Clearing default_task_model to nil with only task_agent_id retaining stale Claude still warns.
    from(w in Workspace, where: w.id == ^workspace["id"])
    |> Repo.update_all(set: [salix_worker_agent_id: nil])

    assert {:ok, nil} = TaskModel.put(tenant, group_id, nil)

    assert %{"warning" => %{"profile_id" => ^claude_id, "provider" => "claude"}} =
             get_warning(workspace["id"], token)
  end

  test "active loop worker follows group default_task_model SSOT instead of stale rec.model" do
    {_user, token, workspace} = create_personal_workspace!("loop_ssot")
    tenant = workspace["salix_tenant_id"]
    group_id = workspace["default_group_id"]

    claude = insert_subscription!(tenant, "claude", "login", %{"email" => "lin@example.com"})
    _codex = insert_subscription!(tenant, "codex", "ok", %{"email" => "sam@example.com"})

    claude_choice = %{"kind" => "catalog", "model" => "claude-sonnet-5-5", "allow_paid" => false}
    codex_choice = %{"kind" => "catalog", "model" => "gpt-6.2-astra", "allow_paid" => false}

    {:ok, loop_agent} =
      Control.create(
        %{
          "group_id" => group_id,
          "role" => "worker",
          "name" => "Custom Loop Worker",
          "model" => claude_choice
        },
        tenant
      )

    now_ms = SystemsClock.system_time(:millisecond)

    {:ok, _active_loop} =
      Loops.create(%{
        "id" => "loop_ssot_#{SystemsRuntime.Proc.unique_integer([:positive])}",
        "tenant_id" => tenant,
        "group_id" => group_id,
        "agent_id" => loop_agent["agent_id"],
        "name" => "SSOT Loop",
        "status" => "active",
        "created_at" => now_ms,
        "updated_at" => now_ms
      })

    claude_id = claude["id"]

    # default_task_model is nil -> custom Loop Worker's own catalog:claude warns.
    assert %{"warning" => %{"profile_id" => ^claude_id, "provider" => "claude"}} =
             get_warning(workspace["id"], token)

    # default_task_model set to healthy catalog:codex -> Loop Worker follows it, no Claude warning.
    assert {:ok, _} = TaskModel.put(tenant, group_id, codex_choice)
    assert %{"warning" => nil} = get_warning(workspace["id"], token)

    # Transient S3 500 reading ctl_group fails closed for active Loop Workers too.
    S3Fake.set_fault({:fail, 500, :get, Keys.ctl_group(group_id)})
    assert %{"warning" => nil} = get_warning(workspace["id"], token)

    # default_task_model set to platform:worker -> Loop Worker follows it, no Claude warning.
    assert {:ok, _} = TaskModel.put(tenant, group_id, TaskModel.platform())
    assert %{"warning" => nil} = get_warning(workspace["id"], token)

    # Clearing default_task_model back to nil restores the custom Loop Worker's Claude warning.
    assert {:ok, nil} = TaskModel.put(tenant, group_id, nil)

    assert %{"warning" => %{"profile_id" => ^claude_id, "provider" => "claude"}} =
             get_warning(workspace["id"], token)
  end

  test "station warning requires online direct runtime subscription binding in same group (never offline, unbound, or cross-group devices)" do
    {_user, token, workspace} = create_personal_workspace!("station_online")
    tenant = workspace["salix_tenant_id"]
    group_id = workspace["default_group_id"]
    other_group_id = Ids.new_group_id(tenant)

    _claude = insert_subscription!(tenant, "claude", "login", %{"email" => "lin@example.com"})
    codex = insert_subscription!(tenant, "codex", "login", %{"email" => "sam@example.com"})
    assert %{"warning" => nil} = get_warning(workspace["id"], token)

    # 1) Offline enrolled station in salix_stations MUST NOT trigger a warning.
    offline_station_id = String.duplicate("a", 64)

    SalixStore.Repo.insert!(%Station{
      id: offline_station_id,
      tenant_id: tenant,
      group_id: group_id,
      name: "Offline Workstation",
      version: "1.0.0",
      kind: "device",
      enrolled_at: SystemsClock.utc_now()
    })

    assert %{"warning" => nil} = get_warning(workspace["id"], token)

    # 2) Online presence station with NO bindings MUST NOT trigger a warning.
    {:ok, _} =
      StationPresence.track(SystemsRuntime.Proc.self(), group_id, offline_station_id, %{})

    on_exit(fn ->
      _ = StationPresence.untrack(SystemsRuntime.Proc.self(), group_id, offline_station_id)
    end)

    assert %{"warning" => nil} = get_warning(workspace["id"], token)

    # 3) Online connected device in THIS group without a direct binding MUST NOT trigger a warning.
    online_device_id = Ids.new_device_id()

    {:ok, run_id, _} =
      connect_env_device!(tenant, group_id, online_device_id, [
        %{"provider" => "claude", "runtime_id" => "claude-local"}
      ])

    on_exit(fn -> _ = EnvRegistry.mark_disconnected(run_id) end)

    assert %{"warning" => nil} = get_warning(workspace["id"], token)

    # 4) Direct binding on an OFFLINE device in same group MUST NOT trigger a warning.
    offline_device_id = Ids.new_device_id()

    {:ok, _} =
      Store.query(
        """
        INSERT INTO runtime_subscription_bindings
          (tenant_id,group_id,device_id,device_runtime_id,identity_material,account_id,enabled,status,failures,next_delivery_at)
        VALUES
          ($1,$2,$3,'rt_off','id_mat_off',$4,true,'ready',0,now())
        """,
        [tenant, group_id, offline_device_id, codex["id"]]
      )

    assert %{"warning" => nil} = get_warning(workspace["id"], token)

    # 5) Direct binding on an ONLINE device in a DIFFERENT group MUST NOT leak into this workspace.
    other_group_device_id = Ids.new_device_id()

    {:ok, other_run_id, _} =
      connect_env_device!(tenant, other_group_id, other_group_device_id, [
        %{"provider" => "codex", "runtime_id" => "codex-other"}
      ])

    on_exit(fn -> _ = EnvRegistry.mark_disconnected(other_run_id) end)

    {:ok, _} =
      Store.query(
        """
        INSERT INTO runtime_subscription_bindings
          (tenant_id,group_id,device_id,device_runtime_id,identity_material,account_id,enabled,status,failures,next_delivery_at)
        VALUES
          ($1,$2,$3,'rt_other','id_mat_other',$4,true,'ready',0,now())
        """,
        [tenant, other_group_id, other_group_device_id, codex["id"]]
      )

    assert %{"warning" => nil} = get_warning(workspace["id"], token)

    # 6) Direct binding on the ONLINE device in THIS group hits codex.
    {:ok, _} =
      Store.query(
        """
        INSERT INTO runtime_subscription_bindings
          (tenant_id,group_id,device_id,device_runtime_id,identity_material,account_id,enabled,status,failures,next_delivery_at)
        VALUES
          ($1,$2,$3,'rt_on','id_mat_on',$4,true,'ready',0,now())
        """,
        [tenant, group_id, online_device_id, codex["id"]]
      )

    codex_id = codex["id"]

    assert %{"warning" => %{"profile_id" => ^codex_id, "provider" => "codex"}} =
             get_warning(workspace["id"], token)

    # Disconnecting the device clears the warning immediately.
    assert {:ok, _} = EnvRegistry.mark_disconnected(run_id)
    assert %{"warning" => nil} = get_warning(workspace["id"], token)
  end

  test "GET /provider-warning never scans historical offline devices and isolates per-device read failures on direct bindings" do
    {_user, token, workspace} = create_personal_workspace!("station_bounded")
    tenant = workspace["salix_tenant_id"]
    group_id = workspace["default_group_id"]

    claude = insert_subscription!(tenant, "claude", "login", %{"email" => "a@example.com"})
    codex = insert_subscription!(tenant, "codex", "login", %{"email" => "b@example.com"})

    # Baseline S3 calls for Router / Worker / TaskModel lookups with zero devices in the group.
    {res_empty, s3_baseline} =
      count_s3_ops(fn -> get_warning(workspace["id"], token) end)

    assert %{"warning" => nil} = res_empty
    assert s3_baseline.list == 0
    assert s3_baseline.get <= 2

    # Seed 25 historical disconnected devices in the group.
    for idx <- 1..25 do
      dev_id = "dev_hist_" <> String.pad_leading(Integer.to_string(idx), 3, "0")

      {:ok, hist_run, _} =
        connect_env_device!(tenant, group_id, dev_id, [
          %{"provider" => "claude", "runtime_id" => "claude-hist-#{idx}"}
        ])

      assert {:ok, _} = EnvRegistry.mark_disconnected(hist_run)
    end

    # 1) With 25 historical offline devices and 0 direct bindings, GET /provider-warning
    # returns nil with 0 S3 list calls and 0 device S3 get calls above baseline.
    {res_offline, s3_offline} =
      count_s3_ops(fn -> get_warning(workspace["id"], token) end)

    assert %{"warning" => nil} = res_offline
    assert s3_offline.list == 0
    assert s3_offline.get == s3_baseline.get

    # 2) Bind 2 devices in this group: one whose S3 device GET fails (500) and one healthy
    # online device bound to codex.
    broken_dev_id = "dev_z_broken_001"
    online_dev_id = "dev_z_online_999"

    {:ok, online_run, _} =
      connect_env_device!(tenant, group_id, online_dev_id, [
        %{"provider" => "codex", "runtime_id" => "codex-tail"}
      ])

    on_exit(fn -> _ = EnvRegistry.mark_disconnected(online_run) end)

    {:ok, _} =
      Store.query(
        """
        INSERT INTO runtime_subscription_bindings
          (tenant_id,group_id,device_id,device_runtime_id,identity_material,account_id,enabled,status,failures,next_delivery_at)
        VALUES
          ($1,$2,$3,'rt_broken','id_mat_broken',$4,true,'ready',0,now()),
          ($1,$2,$5,'rt_healthy','id_mat_healthy',$6,true,'ready',0,now())
        """,
        [tenant, group_id, broken_dev_id, claude["id"], online_dev_id, codex["id"]]
      )

    # Inject a one-shot 500 GET fault on the broken bound device; it must NOT poison the healthy peer.
    S3Fake.set_fault({:fail, 500, :get, Keys.ctl_group_device(tenant, group_id, broken_dev_id)})

    {res_online, s3_online} =
      count_s3_ops(fn -> get_warning(workspace["id"], token) end)

    codex_id = codex["id"]
    assert %{"warning" => %{"profile_id" => ^codex_id, "provider" => "codex"}} = res_online
    assert s3_online.list == 0

    # Exactly 2 device S3 GETs (only the 2 directly bound devices), never touching the 25 historical offline devices.
    assert s3_online.get == s3_baseline.get + 2

    # Disconnecting the healthy bound device clears the warning immediately.
    assert {:ok, _} = EnvRegistry.mark_disconnected(online_run)
    assert %{"warning" => nil} = get_warning(workspace["id"], token)
  end

  test "active loops beyond the 50th distinct agent are still evaluated via batch agent lookup" do
    {_user, token, workspace} = create_personal_workspace!("loop_51")
    tenant = workspace["salix_tenant_id"]
    group_id = workspace["default_group_id"]
    now_ms = SystemsClock.system_time(:millisecond)

    claude = insert_subscription!(tenant, "claude", "login", %{"email" => "loop51@example.com"})

    neutral_agents =
      for idx <- 1..50 do
        {:ok, agent} =
          Control.create(
            %{
              "group_id" => group_id,
              "role" => "worker",
              "name" => "Loop Worker #{idx}"
            },
            tenant
          )

        agent
      end

    # Created last so its monotonic agent_id sorts 51st; any 50-agent truncation would miss it.
    {:ok, agent_51} =
      Control.create(
        %{
          "group_id" => group_id,
          "role" => "worker",
          "name" => "Loop Worker 51",
          "model" => %{"kind" => "catalog", "model" => "claude-sonnet-5-5", "allow_paid" => false}
        },
        tenant
      )

    agents = neutral_agents ++ [agent_51]
    assert agent_51["agent_id"] == agents |> Enum.map(& &1["agent_id"]) |> Enum.max()

    for {agent, idx} <- Enum.with_index(agents, 1) do
      {:ok, _loop} =
        Loops.create(%{
          "id" => "loop_scale_#{idx}_#{SystemsRuntime.Proc.unique_integer([:positive])}",
          "tenant_id" => tenant,
          "group_id" => group_id,
          "agent_id" => agent["agent_id"],
          "name" => "Loop #{idx}",
          "status" => "active",
          "created_at" => now_ms,
          "updated_at" => now_ms
        })
    end

    claude_id = claude["id"]

    {res, s3} = count_s3_ops(fn -> get_warning(workspace["id"], token) end)

    assert %{
             "warning" => %{
               "profile_id" => ^claude_id,
               "provider" => "claude",
               "account_label" => "loop51@example.com",
               "dismissed" => false
             }
           } = res

    assert s3.list == 0
    assert s3.get <= 2
  end

  test "healthy, cooling, and actively refreshing backups suppress unpinned warnings, while explicit pins and allow_paid API keys still warn" do
    {_user, token, workspace} = create_personal_workspace!("backups")
    tenant = workspace["salix_tenant_id"]
    now_s = SystemsClock.system_time(:second)
    now_ms = SystemsClock.system_time(:millisecond)

    expired = insert_subscription!(tenant, "claude", "login", %{"email" => "lin@example.com"})

    # Even with allow_paid: true + active Anthropic API key AND a healthy Codex subscription
    # enabling #9909 proactive fallback, the expired primary Claude subscription still warns.
    _api_key = insert_api_key!(tenant, "anthropic")

    _codex_fallback =
      insert_subscription!(tenant, "codex", "ok", %{"email" => "codex@example.com"})

    primary = %{"kind" => "catalog", "model" => "claude-sonnet-5-5", "allow_paid" => true}

    {:ok, _} = Control.update(workspace["router_agent_id"], %{"model" => primary}, tenant)

    # Confirm #9909 proactive preflight fallback is active for the unpinned primary choice.
    assert {:fallback, %{"kind" => "catalog"}, "claude-sonnet-5-5"} =
             ProactiveCheck.resolve_screening_model(
               workspace,
               Map.put(primary, "allow_paid", false)
             )

    assert %{"warning" => %{"profile_id" => expired_id}} = get_warning(workspace["id"], token)
    assert expired_id == expired["id"]

    # A second healthy "ok" subscription of the same source suppresses the unpinned warning.
    backup = insert_subscription!(tenant, "claude", "ok", %{"email" => "sam@example.com"})
    assert %{"warning" => nil} = get_warning(workspace["id"], token)

    # A rate-limited/cooling "ok" backup ALSO suppresses the unpinned warning.
    {:ok, backup_cur} = Store.get(tenant, backup["id"])

    {:ok, backup_cooling} =
      Store.update(
        tenant,
        Map.put(backup_cur, "cooldown_until", now_ms + 60_000),
        backup_cur["version"]
      )

    assert %{"warning" => nil} = get_warning(workspace["id"], token)

    # An actively refreshing backup (future refresh_deadline) ALSO suppresses the unpinned warning.
    {:ok, backup_refreshing} =
      Store.update(
        tenant,
        Map.merge(backup_cooling, %{
          "status" => "login",
          "cooldown_until" => nil,
          "refresh_deadline" => now_s + 60
        }),
        backup_cooling["version"]
      )

    assert %{"warning" => nil} = get_warning(workspace["id"], token)

    # Explicit profile_id pin to the expired account MUST warn even while a healthy backup exists!
    {:ok, _backup_ok} =
      Store.update(
        tenant,
        Map.merge(backup_refreshing, %{"status" => "ok", "refresh_deadline" => nil}),
        backup_refreshing["version"]
      )

    {:ok, _} =
      Control.update(
        workspace["router_agent_id"],
        %{
          "model" => %{
            "kind" => "catalog",
            "model" => "claude-sonnet-5-5",
            "allow_paid" => false,
            "profile_id" => expired["id"]
          }
        },
        tenant
      )

    assert %{"warning" => %{"profile_id" => ^expired_id}} = get_warning(workspace["id"], token)
  end

  test "dismiss persists across reads, broadcasts profiles_changed, clears on reconnect, and resurfaces on next outage" do
    {_user, token, workspace} = create_personal_workspace!("dismiss")
    tenant = workspace["salix_tenant_id"]

    expired = insert_subscription!(tenant, "claude", "login", %{"email" => "lin@example.com"})

    {:ok, _} =
      Control.update(
        workspace["router_agent_id"],
        %{
          "model" => %{"kind" => "catalog", "model" => "claude-sonnet-5-5", "allow_paid" => false}
        },
        tenant
      )

    assert %{
             "warning" => %{
               "profile_id" => profile_id,
               "provider" => "claude",
               "account_label" => "lin@example.com",
               "epoch" => epoch1,
               "dismissed" => false
             }
           } = get_warning(workspace["id"], token)

    assert profile_id == expired["id"]
    assert epoch1 == ProviderAuthWarning.epoch(tenant, expired)

    # Invalid dismiss payload fails with 400.
    assert call_router(
             :post,
             "/v1/comma/workspaces/#{workspace["id"]}/provider-warning/dismiss",
             token,
             %{"profile_id" => "", "epoch" => epoch1}
           ).status == 400

    # Stale epoch does not dismiss the current outage.
    assert %{"warning" => %{"epoch" => ^epoch1, "dismissed" => false}} =
             post_dismiss(workspace["id"], token, profile_id, "stale_epoch")

    :ok = Events.subscribe_profiles(tenant)

    assert %{"warning" => %{"profile_id" => ^profile_id, "epoch" => ^epoch1, "dismissed" => true}} =
             post_dismiss(workspace["id"], token, profile_id, epoch1)

    settle_receive({:comma_station_profiles, :changed})

    # GET still returns the warning with dismissed: true so the avatar menu keeps re-auth entry.
    assert %{"warning" => %{"profile_id" => ^profile_id, "epoch" => ^epoch1, "dismissed" => true}} =
             get_warning(workspace["id"], token)

    # Repeat dismiss is idempotent.
    assert %{"warning" => %{"profile_id" => ^profile_id, "epoch" => ^epoch1, "dismissed" => true}} =
             post_dismiss(workspace["id"], token, profile_id, epoch1)

    # subscription-accounts public view must not leak outage_dismissed_epoch.
    accounts_conn =
      call_router(
        :get,
        "/v1/comma/workspaces/#{workspace["id"]}/subscription-accounts?view=profiles",
        token
      )

    assert accounts_conn.status == 200
    [listed] = Jason.decode!(accounts_conn.resp_body)["accounts"]
    refute Map.has_key?(listed, "outage_dismissed_epoch")

    # Reconnecting restores status "ok" and clears the warning.
    {:ok, reconnected} =
      Store.connect(tenant, "claude", "lin@example.com", %{
        "access_token" => "fresh-tok",
        "refresh_token" => "fresh-ref"
      })

    assert %{"warning" => nil} = get_warning(workspace["id"], token)

    # Signing out again after reconnect has a fresh credential_revision -> fresh epoch -> dismissed: false.
    {:ok, _re_expired} =
      Store.update(
        tenant,
        Map.merge(reconnected, %{"status" => "login", "refresh_deadline" => nil}),
        reconnected["version"]
      )

    assert %{"warning" => %{"profile_id" => ^profile_id, "epoch" => epoch2, "dismissed" => false}} =
             get_warning(workspace["id"], token)

    assert epoch2 != epoch1
  end

  test "fail-closed on disabled, cmft_station, Team workspaces, and Guest workspaces" do
    {user, token, workspace} = create_personal_workspace!("scope")
    tenant = workspace["salix_tenant_id"]

    {:ok, _} =
      Control.update(
        workspace["router_agent_id"],
        %{
          "model" => %{"kind" => "catalog", "model" => "claude-sonnet-5-5", "allow_paid" => false}
        },
        tenant
      )

    _disabled =
      insert_subscription!(tenant, "claude", "login", %{
        "disabled" => true,
        "email" => "disabled@example.com"
      })

    _cmft =
      insert_subscription!(tenant, "claude", "login", %{
        "managed_by" => "cmft_station",
        "email" => "cmft@example.com"
      })

    assert %{"warning" => nil} = get_warning(workspace["id"], token)

    # Guest workspace returns nil even when tenant has a confirmed signed-out subscription.
    guest_workspace = Map.put(workspace, "kind", "guest")
    _signed_out = insert_subscription!(tenant, "claude", "login", %{"email" => "lin@example.com"})
    assert {:ok, %{"warning" => nil}} = ProviderAuthWarning.get(guest_workspace)

    # Team workspace: GET returns nil; POST /dismiss is rejected with 403 forbidden.
    team_tenant = Ids.new_tenant_id()

    {:ok, team_ws} =
      TeamWorkspaces.provision_for_member(%{
        org_id: "org_warn_#{SystemsRuntime.Proc.unique_integer([:positive])}",
        org_name: "Warn Org",
        org_salix_tenant_id: team_tenant,
        bft_user_id: "bft_warn_#{SystemsRuntime.Proc.unique_integer([:positive])}",
        comma_user_id: user["id"],
        binding_id: "bnd_warn_#{SystemsRuntime.Proc.unique_integer([:positive])}",
        binding_version: 1
      })

    from(w in Workspace, where: w.id == ^team_ws["id"])
    |> Repo.update_all(set: [status: "active"])

    _team_signed_out =
      insert_subscription!(team_tenant, "claude", "login", %{"email" => "team@example.com"})

    assert %{"warning" => nil} = get_warning(team_ws["id"], token)

    dismiss_team =
      call_router(
        :post,
        "/v1/comma/workspaces/#{team_ws["id"]}/provider-warning/dismiss",
        token,
        %{"profile_id" => "pf_1", "epoch" => "e1"}
      )

    assert dismiss_team.status == 403
  end

  test "ProactiveCheck suppresses 6h Home proactive_stall_notice only for subscription_authentication_required and preserves notices for unrelated http_403 stalls" do
    # Workspace A: router stalled for 7h on subscription_authentication_required -> 0 Home stall notices.
    {owner_a, workspace_a, profile_a, ctx_a, home_a} =
      setup_proactive_workspace!("proactive-auth")

    tenant_a = workspace_a["salix_tenant_id"]

    _expired_a =
      insert_subscription!(tenant_a, "claude", "login", %{"email" => "lin@example.com"})

    {:ok, _} =
      Control.update(
        workspace_a["router_agent_id"],
        %{
          "model" => %{"kind" => "catalog", "model" => "claude-sonnet-5-5", "allow_paid" => false}
        },
        tenant_a
      )

    now = SystemsClock.utc_now()
    since = DateTime.add(now, -7 * 3600)

    Repo.insert!(%Oban.Job{
      queue: "comma_external",
      worker: "CommaWeb.ProactiveCheck",
      args: %{"profile_id" => profile_a.id},
      state: "cancelled",
      attempt: 1,
      max_attempts: 3,
      inserted_at: since,
      scheduled_at: since,
      cancelled_at: DateTime.add(now, -60),
      errors: [%{"error" => "subscription_authentication_required"}],
      meta: %{
        "provider_cancel_reason" => "subscription_authentication_required",
        "provider_since_ms" => DateTime.to_unix(since, :millisecond)
      }
    })

    assert :ok =
             ProactiveCheck.perform(%Oban.Job{args: %{"profile_id" => profile_a.id}, attempt: 1})

    {:ok, messages_a} = Conversations.list_group_conversation_messages(ctx_a.group_id, home_a)
    refute Enum.any?(messages_a, &(get_in(&1, ["metadata", "proactive_stall_notice"]) == true))
    assert is_map(owner_a)

    # Workspace B: router stalled for 7h on unrelated http_403 while an unrelated active Loop
    # has a confirmed signed-out Claude subscription (even dismissed or active warning) ->
    # Home chat MUST STILL receive 1 proactive_stall_notice!
    {_owner_b, workspace_b, profile_b, ctx_b, home_b} =
      setup_proactive_workspace!("proactive-http403")

    tenant_b = workspace_b["salix_tenant_id"]
    group_b = workspace_b["default_group_id"]

    _expired_b =
      insert_subscription!(tenant_b, "claude", "login", %{"email" => "sam@example.com"})

    {:ok, unrelated_loop_agent} =
      Control.create(
        %{
          "group_id" => group_b,
          "role" => "worker",
          "name" => "Unrelated Loop Worker",
          "model" => %{"kind" => "catalog", "model" => "claude-sonnet-5-5", "allow_paid" => false}
        },
        tenant_b
      )

    now_ms = SystemsClock.system_time(:millisecond)

    {:ok, _loop} =
      Loops.create(%{
        "id" => "loop_unrelated_#{SystemsRuntime.Proc.unique_integer([:positive])}",
        "tenant_id" => tenant_b,
        "group_id" => group_b,
        "agent_id" => unrelated_loop_agent["agent_id"],
        "name" => "Unrelated Loop",
        "status" => "active",
        "created_at" => now_ms,
        "updated_at" => now_ms
      })

    # Confirm workspace B does have an active provider warning from the unrelated Loop.
    assert {:ok, %{"warning" => %{"provider" => "claude"}}} =
             ProviderAuthWarning.get(workspace_b)

    Repo.insert!(%Oban.Job{
      queue: "comma_external",
      worker: "CommaWeb.ProactiveCheck",
      args: %{"profile_id" => profile_b.id},
      state: "cancelled",
      attempt: 1,
      max_attempts: 3,
      inserted_at: since,
      scheduled_at: since,
      cancelled_at: DateTime.add(now, -60),
      errors: [%{"error" => "http_403"}],
      meta: %{
        "provider_cancel_reason" => "http_403",
        "provider_since_ms" => DateTime.to_unix(since, :millisecond)
      }
    })

    assert :ok =
             ProactiveCheck.perform(%Oban.Job{args: %{"profile_id" => profile_b.id}, attempt: 1})

    {:ok, messages_b} = Conversations.list_group_conversation_messages(ctx_b.group_id, home_b)

    stall_notices_b =
      Enum.filter(messages_b, &(get_in(&1, ["metadata", "proactive_stall_notice"]) == true))

    assert length(stall_notices_b) == 1
  end

  defp setup_proactive_workspace!(prefix) do
    {:ok, owner} =
      Accounts.create_user(%{
        "email" => "#{prefix}-#{SystemsRuntime.Proc.unique_integer([:positive])}@example.com"
      })

    workspace = create_ready_workspace!(owner, %{"name" => "Proactive #{prefix}"})
    {:ok, profile} = Recommendations.ensure_runtime_profile(workspace["id"], owner["id"])

    {:ok, profile} =
      profile
      |> Ecto.Changeset.change(%{
        timezone: "UTC",
        sources: [
          %{
            "connectionId" => "src_#{prefix}_1",
            "toolkit" => "gmail",
            "appId" => "gmail",
            "enabled" => true
          }
        ]
      })
      |> Repo.update()

    {:ok, _workspace, ctx, home} = HomeMail.context(owner, %{}, workspace["default_group_id"])

    {:ok, _} =
      CommaWeb.Proactive.configure(owner, %{}, ctx.group_id, %{
        "enabled" => true,
        "request_id" => "enable-stall-check-#{prefix}"
      })

    {owner, workspace, profile, ctx, home}
  end

  defp count_s3_ops(fun) do
    counters = :atomics.new(2, [])
    s3_id = {:provider_warning_s3_count, SystemsRuntime.Proc.unique_integer([:positive])}

    :ok =
      SystemsRuntime.Telemetry.attach(
        s3_id,
        [:salix, :operation, :stop],
        fn _event, _meas, meta, ref ->
          case {meta[:component], meta[:operation]} do
            {"salix_store", "store_list"} -> :atomics.add(ref, 1, 1)
            {"salix_store", "store_get"} -> :atomics.add(ref, 2, 1)
            _ -> :ok
          end
        end,
        counters
      )

    try do
      result = fun.()
      {result, %{list: :atomics.get(counters, 1), get: :atomics.get(counters, 2)}}
    after
      SystemsRuntime.Telemetry.detach(s3_id)
    end
  end

  defp connect_env_device!(tenant, group_id, device_id, agent_runtimes) do
    normalized_runtimes =
      Enum.map(agent_runtimes, fn rt ->
        Map.put_new(
          rt,
          "device_runtime_id",
          "drt_#{device_id}_#{rt["provider"]}_#{rt["runtime_id"]}"
        )
      end)

    EnvRegistry.connect(
      to_string(node()),
      %{
        "tenant_id" => tenant,
        "group_id" => group_id,
        "device_id" => device_id,
        "connector_id" => "connector-#{SystemsRuntime.Proc.unique_integer([:positive])}",
        "alias" => "workstation",
        "agent_runtimes" => normalized_runtimes
      }
    )
  end

  defp create_personal_workspace!(prefix) do
    {:ok, user} =
      Accounts.create_user(%{
        "email" => "#{prefix}-#{SystemsRuntime.Proc.unique_integer([:positive])}@example.com"
      })

    {:ok, session} = Accounts.create_session(user["id"], [])
    workspace = create_ready_workspace!(user, %{"name" => "Workspace #{prefix}"})
    {user, session["token"], workspace}
  end

  defp get_warning(workspace_id, token) do
    conn = call_router(:get, "/v1/comma/workspaces/#{workspace_id}/provider-warning", token)
    assert conn.status == 200, "expected 200, got #{conn.status}: #{conn.resp_body}"
    Jason.decode!(conn.resp_body)
  end

  defp post_dismiss(workspace_id, token, profile_id, epoch) do
    conn =
      call_router(
        :post,
        "/v1/comma/workspaces/#{workspace_id}/provider-warning/dismiss",
        token,
        %{"profile_id" => profile_id, "epoch" => epoch}
      )

    assert conn.status == 200, "expected 200, got #{conn.status}: #{conn.resp_body}"
    Jason.decode!(conn.resp_body)
  end

  defp call_router(method, path, token, body \\ nil) do
    conn =
      case body do
        nil ->
          conn(method, path)

        map ->
          conn(method, path, Jason.encode!(map))
          |> put_req_header("content-type", "application/json")
      end

    conn
    |> put_req_header("authorization", "Bearer " <> token)
    |> Router.call(@opts)
  end

  defp insert_subscription!(tenant, source, status, extra) do
    id = Store.id()

    {:ok, cipher} =
      Store.seal(tenant, id, %{"access_token" => "tok", "refresh_token" => "ref"})

    {:ok, record} =
      Store.create(
        tenant,
        Map.merge(
          %{
            "id" => id,
            "credential" => "subscription",
            "source" => source,
            "email" => "lin-#{SystemsRuntime.Proc.unique_integer([:positive])}@example.com",
            "disabled" => false,
            "status" => status,
            "credential_revision" => Store.id(),
            "credentials" => cipher,
            "prepared" => true,
            "disabled_models" => []
          },
          extra
        )
      )

    record
  end

  defp insert_api_key!(tenant, source) do
    id = Store.id()
    {:ok, cipher} = Store.seal(tenant, id, %{"api_key" => "sk-test-12345678901234567890"})

    {:ok, record} =
      Store.create(
        tenant,
        %{
          "id" => id,
          "credential" => "api_key",
          "source" => source,
          "name" => "Test API Key",
          "disabled" => false,
          "status" => "ok",
          "endpoints" => %{"anthropic" => "https://api.anthropic.com/v1"},
          "credentials" => cipher,
          "disabled_models" => []
        }
      )

    record
  end
end
