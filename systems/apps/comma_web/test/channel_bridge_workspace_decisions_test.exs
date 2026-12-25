defmodule CommaWeb.ChannelBridgeWorkspaceDecisionsTest do
  @moduledoc """
  Verifies `ChannelBridge` stateless per-frame `metadata["project_knowledge"]`
  injection from `SalixAgent.WorkspaceDecisionsContext`:
  - `dedupe_id` (`frame["id"]`) is invariant to `project_knowledge` presence/content
  - active decisions are attached on every frame (surviving station compaction)
  - empty or resolved decisions omit `metadata["project_knowledge"]`
  """
  use SystemsClock.Case, async: false

  alias Comma.Ports.CmftControl.Cache
  alias CommaWeb.ChannelBridge

  defmodule FakeCmftControl do
    def active_cmft_group_ids do
      cfg = SystemsRuntime.get_env(:comma_web, :cb_decisions_cfg)
      {:ok, MapSet.new([cfg.gid])}
    end

    def resolve_cmft_project(gid) do
      cfg = SystemsRuntime.get_env(:comma_web, :cb_decisions_cfg)

      {:ok,
       {:cmft,
        %{
          project_id: cfg.project_id,
          project_name: "Test Swarm",
          org_id: "org_cb_dec",
          salix_group_id: gid,
          salix_tenant_id: cfg.tid,
          execution_mode: "cmft",
          cmft_config: %{},
          mcp_revision: 1,
          cmft_workspace_device_id: "dev_cb_dec",
          cmft_workspace_mode: "full",
          router_agent_id: cfg.router_id
        }}}
    end

    def record_channel_thread(_key, _pid, _gid, _attrs), do: :ok
  end

  defmodule FakeAgentControl do
    def get_record(agent_id) do
      records = SystemsRuntime.get_env(:comma_web, :cb_decisions_agent_records, %{})

      case Map.fetch(records, agent_id) do
        {:ok, record} -> {:ok, record}
        :error -> {:error, :not_found}
      end
    end
  end

  defmodule FakeScope do
    @behaviour SalixAgent.Ports.WorkspaceKnowledgeScope

    @impl true
    def resolve_workspace_knowledge_scope(tid, gid, _aid) do
      cfg = SystemsRuntime.get_env(:comma_web, :cb_decisions_cfg)

      if SystemsRuntime.get_env(:salix_agent, :cb_decisions_scope, :ok) == :ok and
           (cfg && tid == cfg.tid) and gid == cfg.gid,
         do: {:ok, %{project_id: cfg.project_id, agent_id: "bft_agent_cb"}},
         else: :none
    end

    @impl true
    def resolve_workspace_knowledge_read_scope(tid, gid) do
      cfg = SystemsRuntime.get_env(:comma_web, :cb_decisions_cfg)

      if SystemsRuntime.get_env(:salix_agent, :cb_decisions_scope, :ok) == :ok and
           (cfg && tid == cfg.tid) and gid == cfg.gid,
         do: {:ok, %{project_id: cfg.project_id}},
         else: :none
    end
  end

  defmodule FakeStore do
    def list_active_context("prj_cb_dec_1", _opts),
      do: SystemsRuntime.get_env(:salix_agent, :cb_decisions_answer, {:ok, []})
  end

  defmodule CaptureWorkspace do
    def get_device(_tenant, group, _device_id) do
      {:ok,
       %{
         "status" => "connected",
         "connector_run_id" => "run-cb-dec",
         "group_id" => group,
         "meta" => %{
           "device_kind" => "stillfail",
           "capabilities" => %{"cmft_v2" => 1, "session_scoped_mcp" => 1}
         }
       }}
    end

    def request(_run_id, "cmft.dispatch", params, _opts) do
      if pid = SystemsRuntime.get_env(:comma_web, :cb_decisions_test_pid) do
        send(pid, {:dispatched_frame, params})
      end

      {:ok, %{"ok" => true, "chat_key" => "chat-" <> params["id"]}}
    end
  end

  @envs [
    {:comma_core, :cmft_control_target_mod},
    {:comma_core, :cmft_control_bft_repo},
    {:comma_web, :cmft_device_registry},
    {:comma_web, :cmft_connector},
    {:comma_web, :cmft_agent_control},
    {:comma_web, :cb_decisions_agent_records},
    {:comma_web, :cb_decisions_test_pid},
    {:comma_web, :cb_decisions_cfg},
    {:salix_agent, :workspace_knowledge_scope},
    {:salix_agent, :workspace_decisions_store},
    {:salix_agent, :cb_decisions_scope},
    {:salix_agent, :cb_decisions_answer}
  ]

  setup do
    saved = Map.new(@envs, fn {app, key} -> {{app, key}, SystemsRuntime.get_env(app, key)} end)

    tid = SalixStore.Ids.new_tenant_id()
    gid = SalixStore.Ids.new_group_id(tid)
    router_id = SalixStore.Ids.new_agent_id(gid)
    cfg = %{tid: tid, gid: gid, router_id: router_id, project_id: "prj_cb_dec_1"}

    SystemsRuntime.put_env(:comma_core, :cmft_control_target_mod, FakeCmftControl)
    SystemsRuntime.put_env(:comma_core, :cmft_control_bft_repo, Comma.TaskSupervisor)
    SystemsRuntime.put_env(:comma_web, :cmft_device_registry, CaptureWorkspace)
    SystemsRuntime.put_env(:comma_web, :cmft_connector, CaptureWorkspace)
    SystemsRuntime.put_env(:comma_web, :cmft_agent_control, FakeAgentControl)
    SystemsRuntime.put_env(:comma_web, :cb_decisions_agent_records, %{})
    SystemsRuntime.put_env(:comma_web, :cb_decisions_test_pid, self())
    SystemsRuntime.put_env(:comma_web, :cb_decisions_cfg, cfg)
    SystemsRuntime.put_env(:salix_agent, :workspace_knowledge_scope, FakeScope)
    SystemsRuntime.put_env(:salix_agent, :workspace_decisions_store, FakeStore)
    SystemsRuntime.put_env(:salix_agent, :cb_decisions_scope, :ok)
    SystemsRuntime.put_env(:salix_agent, :cb_decisions_answer, {:ok, []})
    Cache.reset_all()

    on_exit(fn ->
      Cache.reset_all()

      Enum.each(saved, fn
        {{app, key}, nil} -> SystemsRuntime.delete_env(app, key)
        {{app, key}, value} -> SystemsRuntime.put_env(app, key, value)
      end)
    end)

    {:ok, cfg}
  end

  test "injects stateless project_knowledge per frame without altering dedupe_id and omits when empty",
       %{router_id: router_id} do
    entry = %{
      source_message_id: "src_1",
      payload: %{
        session_id: "ses1_cb_dec",
        kind: "user",
        text: "Draft weekly comparison",
        conversation_id: "conv_1"
      }
    }

    # 1. Empty workspace -> no project_knowledge, record baseline dedupe_id.
    frame0 = dispatch_frame(router_id, entry)
    refute Map.has_key?(frame0["metadata"], "project_knowledge")
    baseline_dedupe_id = frame0["id"]

    # 2. Active decision added -> injected into metadata["project_knowledge"], same dedupe_id.
    set_decisions([
      %{
        entry_id: "dec_1",
        kind: "decision",
        updated_at: 100,
        payload: %{
          "subject" => "Comparison format",
          "value" => "Always use markdown tables",
          "source_refs" => []
        }
      }
    ])

    frame1 = dispatch_frame(router_id, entry)
    assert frame1["id"] == baseline_dedupe_id

    assert frame1["metadata"]["project_knowledge"] =~
             "- Comparison format: Always use markdown tables"

    # 3. Subsequent frame with same active decision -> still attached (stateless, compaction-safe).
    frame2 = dispatch_frame(router_id, entry)
    assert frame2["id"] == baseline_dedupe_id
    assert frame2["metadata"]["project_knowledge"] == frame1["metadata"]["project_knowledge"]

    # 4. All decisions resolved -> omitted again, still same dedupe_id.
    set_decisions([])
    frame3 = dispatch_frame(router_id, entry)
    assert frame3["id"] == baseline_dedupe_id
    refute Map.has_key?(frame3["metadata"], "project_knowledge")
  end

  test "ordinary worker receives project_knowledge; restricted/inspector workers, out-of-scope, and store errors omit it",
       %{gid: gid, router_id: router_id} do
    set_decisions([
      %{
        entry_id: "dec_1",
        kind: "decision",
        updated_at: 100,
        payload: %{
          "subject" => "Comparison format",
          "value" => "Always use markdown tables",
          "source_refs" => []
        }
      }
    ])

    ordinary_worker = SalixStore.Ids.new_agent_id(gid)
    cross_swarm_worker = SalixStore.Ids.new_agent_id(gid)
    inspector_worker = SalixStore.Ids.new_agent_id(gid)

    SystemsRuntime.put_env(:comma_web, :cb_decisions_agent_records, %{
      ordinary_worker => %{
        "role" => "worker",
        "group_id" => gid,
        "name" => "Ordinary Worker",
        "purpose" => nil
      },
      cross_swarm_worker => %{
        "role" => "worker",
        "group_id" => gid,
        "name" => "Cross Swarm Worker",
        "purpose" => "cross_swarm_ask_worker"
      },
      inspector_worker => %{
        "role" => "worker",
        "group_id" => gid,
        "name" => "Inspector Worker",
        "purpose" => nil,
        "inspector_policy" => %{"mode" => "read_only"}
      }
    })

    entry = %{
      source_message_id: "src_worker_1",
      payload: %{
        session_id: "ses1_cb_worker",
        kind: "user",
        text: "Check comparison",
        conversation_id: "conv_w1"
      }
    }

    # 1. Ordinary standard worker gets project_knowledge.
    ordinary_frame = dispatch_frame(ordinary_worker, entry)

    assert ordinary_frame["metadata"]["project_knowledge"] =~
             "- Comparison format: Always use markdown tables"

    # 2. Restricted worker (cross_swarm_ask_worker) and inspector worker omit project_knowledge.
    restricted_frame = dispatch_frame(cross_swarm_worker, entry)
    refute Map.has_key?(restricted_frame["metadata"], "project_knowledge")

    inspector_frame = dispatch_frame(inspector_worker, entry)
    refute Map.has_key?(inspector_frame["metadata"], "project_knowledge")

    # 3. Non-standard / :none scope omits project_knowledge.
    SystemsRuntime.put_env(:salix_agent, :cb_decisions_scope, :none)
    none_scope_frame = dispatch_frame(router_id, entry)
    refute Map.has_key?(none_scope_frame["metadata"], "project_knowledge")

    # 4. Store unavailable fails open and omits project_knowledge.
    SystemsRuntime.put_env(:salix_agent, :cb_decisions_scope, :ok)
    SystemsRuntime.put_env(:salix_agent, :cb_decisions_answer, {:error, :unavailable})
    unavailable_frame = dispatch_frame(router_id, entry)
    refute Map.has_key?(unavailable_frame["metadata"], "project_knowledge")
  end

  defp dispatch_frame(router_id, entry) do
    assert {:cmft_forward, fun} =
             ChannelBridge.maybe_dispatch_staged_delivery(router_id, entry,
               online_station_ids: [],
               queue_on_transient: false
             )

    assert {:ok, _ack} = fun.()
    assert_received {:dispatched_frame, frame}
    frame
  end

  defp set_decisions(rows),
    do: SystemsRuntime.put_env(:salix_agent, :cb_decisions_answer, {:ok, rows})
end
