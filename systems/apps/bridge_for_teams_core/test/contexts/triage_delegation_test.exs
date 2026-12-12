defmodule BridgeForTeams.TriageDelegationTest do
  @moduledoc """
  Retained Router-admission regressions for immutable legacy Triage handoffs,
  plus current project and Worker authority checks. New Worker-selected creation
  is composed through the real roster and native evaluator in
  triage_engine_acceptance_test.exs. Delivery suppresses model wakeup only.
  """

  use BridgeForTeams.DataCase, async: false

  use SalixAgent.TestSupport.Settle, scope: ["Elixir.BridgeForTeams"]

  alias BridgeForTeams.{Accounts, Orgs, TriageDelegation}
  alias BridgeForTeams.Schema.{Agent, Project}
  alias SalixAgent.InternalSessionStore
  alias SalixStore.{Ids, RuntimeIds, ULID}

  @obligation_id "triage-product-" <> String.duplicate("b", 64)
  @request_id "triage-delegation:#{@obligation_id}:0"

  defmodule NoWakeDelivery do
    def notify_conversation(agent, source),
      do: SalixIM.TestSupport.ConversationDelivery.notify(__MODULE__, agent, source)

    def deliver(agent_id, payload, opts) do
      result = SalixAgent.deliver(agent_id, payload, Keyword.put(opts, :no_wake, true))

      if match?({:ok, _}, result) do
        SystemsRuntime.Proc.send(
          SystemsRuntime.fetch_env!(:bridge_for_teams_core, :test_triage_delegation_pid),
          {:router_admission, agent_id, payload, opts}
        )
      end

      result
    end
  end

  setup do
    SalixAgent.TestSupport.stop_all_agents()

    overrides = [
      {:bridge_for_teams_core, :salix_client, BridgeForTeams.Salix.Erpc},
      {:bridge_for_teams_core, :test_triage_delegation_pid, SystemsRuntime.Proc.self()},
      {:salix_im, :agent_delivery_mod, NoWakeDelivery},
      {:salix_im, :triage_delegation_mod, TriageDelegation},
      {:salix_store, :s3_backend, SalixStore.S3.Fake},
      {:salix_agent, :group_context_mod, SalixAgent.TestSupport.GroupContext}
    ]

    previous =
      Enum.map(overrides, fn {app, key, value} ->
        old = SystemsRuntime.fetch_env(app, key)
        SystemsRuntime.put_env(app, key, value)
        {app, key, old}
      end)

    on_exit(fn ->
      SalixAgent.TestSupport.stop_all_agents()

      for {app, key, old} <- previous do
        case old do
          {:ok, value} -> SystemsRuntime.put_env(app, key, value)
          :error -> SystemsRuntime.delete_env(app, key)
        end
      end
    end)

    unless SystemsRuntime.Proc.whereis(SalixStore.S3.Fake),
      do: start_supervised!(SalixStore.S3.Fake)

    unless SystemsRuntime.Proc.whereis(Ids), do: start_supervised!(Ids)

    suffix = ULID.generate()

    {:ok, user} =
      Accounts.create_user(%{
        "email" => "triage-delegation-#{suffix}@example.com",
        "name" => "Triage owner"
      })

    {:ok, org} = Orgs.create_org(%{name: "Triage", slug: "triage-#{String.downcase(suffix)}"})
    group_id = Ids.new_group_id(Ids.new_tenant_id())

    org =
      Repo.update!(
        Ecto.Changeset.change(org, salix_tenant_id: Ids.tenant_id_from_group!(group_id))
      )

    project =
      Repo.insert!(%Project{
        org_id: org.id,
        name: "Triage",
        slug: "triage",
        salix_group_id: group_id,
        created_by_user_id: user.id
      })

    router = agent!(project, "Router", "router")
    worker = agent!(project, "Worker", "worker")
    second_worker = agent!(project, "Worker 2", "worker")

    SalixAgent.TestSupport.create_control_group!(group_id, %{
      "router_agent_id" => router.salix_agent_id
    })

    {:ok, control_router} = SalixAgent.Control.get(router.salix_agent_id)
    {:ok, session_id} = RuntimeIds.persisted_router_session_id(control_router)
    :ok = create_session_fixture!(router.salix_agent_id, session_id)

    %{
      project: project,
      router: router,
      worker: worker,
      second_worker: second_worker,
      session_id: session_id
    }
  end

  test "multiple Workers admit a server-authored handoff to the real Router without creating a Task",
       %{project: project, router: router} do
    claim = claim(project, router)
    delegation = hd(claim.payload["delegations"])

    assert {:ok, prepared} = TriageDelegation.prepare(claim, delegation, @request_id)
    refute_received {:router_admission, _, _, _}

    assert TriageDelegation.commit(prepared) ==
             {:ok, %{"disposition" => "routed", "request_id" => @request_id}}

    # The commit enqueues the Router message; delivery follows asynchronously.
    settle_receive({:router_admission, router_id, payload, opts})
    assert router_id == router.salix_agent_id
    assert opts[:source_message_id] == @request_id
    refute Keyword.has_key?(opts, :command_text)
    refute Keyword.has_key?(opts, :trusted_source_text)

    origin = payload.trusted_origin
    assert origin["source_actor_type"] == "provider_system"
    assert origin["source_message_id"] == @request_id
    refute Map.has_key?(origin, "source_text")

    assert origin["triage_delegation"] == %{
             "schema" => "comma.triage-delegation-origin.v1",
             "namespace_key" => claim.namespace_key,
             "obligation_id" => claim.obligation_id,
             "index" => 0,
             "request_id" => @request_id,
             "router_agent_id" => router.salix_agent_id,
             "group_id" => project.salix_group_id
           }

    assert origin["provider_context"] == %{
             "connect_id" => claim.payload["target"]["connect_id"],
             "workspace_id" => "T_SOURCE",
             "channel_id" => "C_SOURCE",
             "thread_ts" => "1788775200.000001",
             "message_ts" => "1788775200.000001",
             "event_type" => "triage_delegation",
             "app_authored" => true
           }

    refute Map.has_key?(origin["provider_context"], "triage_delegation")
    refute Map.has_key?(prepared.metadata, "triage_delegation")
    assert_no_tasks!(project)
  end

  test "handoff carries the assigned task and source context without private payload data",
       %{
         project: project,
         router: router
       } do
    claim = claim(project, router)

    assert {:ok, prepared} =
             TriageDelegation.prepare(claim, hd(claim.payload["delegations"]), @request_id)

    content = prepared.content
    assert content =~ "Assigned task: Inspect the rollout"
    assert content =~ "triage_delegation_ref: #{@request_id}"
    assert content =~ "The rollout reports a token-expired error."
    assert content =~ "slack://T_SOURCE/C_SOURCE/1788775200.000001/1788775201.000002"
    assert content =~ Jason.encode!(claim.payload["target"]["connect_id"])
    assert content =~ ~s("channel_id":"C_SOURCE")
    assert content =~ ~s("thread_ts":"1788775200.000001")
    refute content =~ "claim-secret"
    refute content =~ "hidden-payload-secret"
    refute content =~ "raw-body-secret"
    refute content =~ claim.namespace_key
    refute content =~ claim.run_id
    refute_received {:router_admission, _, _, _}
  end

  test "worker-assigned delegation binds the canonical Task agent without leaking claim secrets",
       %{
         project: project,
         router: router
       } do
    {:ok, %{"agent_id" => task_agent_id}} = BridgeForTeams.TriageContext.task_agent(project)
    base = claim(project, router)

    delegation =
      base.payload["delegations"]
      |> hd()
      |> Map.put("worker_ref", "comma-agent://" <> task_agent_id)

    claim = put_in(base, [:payload, "delegations"], [delegation])

    assert {:ok, prepared} = TriageDelegation.prepare(claim, delegation, @request_id)
    assert prepared.worker_agent_id == task_agent_id
    assert prepared.attrs["runs_on"] == %{"kind" => "salix"}

    assert get_in(prepared.attrs, ["source_refs", "triage_investigation", "worker_agent_id"]) ==
             task_agent_id

    worker_prompt = prepared.attrs["content"]
    refute worker_prompt =~ "claim-secret"
    refute worker_prompt =~ "hidden-payload-secret"
    refute worker_prompt =~ "raw-body-secret"
  end

  test "triage Task pins Salix internal runtime and built-in worker model even when Group defaults to sandbox and a catalog Task model",
       %{project: project, router: router} do
    SalixAgent.TestSupport.create_control_group!(project.salix_group_id, %{
      "router_agent_id" => router.salix_agent_id,
      "default_task_place" => %{"kind" => "sandbox"},
      "default_task_model" => %{"kind" => "catalog", "model" => "anthropic/claude-opus-5-5"}
    })

    {:ok, %{"agent_id" => task_agent_id}} = BridgeForTeams.TriageContext.task_agent(project)
    run_id = "triage-pin-" <> ULID.generate()
    namespace = "triage-pin-" <> run_id
    namespace_key = SalixStore.TriageKeys.namespace_key(namespace)
    obligation_id = "triage-product-" <> SalixIM.CanonicalJSON.sha256(run_id)
    request_id = "triage-delegation:#{obligation_id}:0"

    base =
      claim(project, router)
      |> Map.merge(%{
        namespace_key: namespace_key,
        obligation_id: obligation_id,
        run_id: run_id
      })

    delegation =
      base.payload["delegations"]
      |> hd()
      |> Map.put("worker_ref", "comma-agent://" <> task_agent_id)

    payload =
      base.payload
      |> Map.merge(%{
        "schema" => "comma.triage-product-obligation.v1",
        "obligation_id" => obligation_id,
        "namespace" => namespace,
        "fence_key" => "triage-pin-fence://#{run_id}",
        "run_id" => run_id,
        "communication" => SalixIM.Triage.WorkerSelection.pending_communication(),
        "context_candidates" => [],
        "delegations" => [delegation],
        "target_cutoff" => %{"event_message_timestamps" => ["1788775201.000002"]},
        "settled_at" => 1
      })

    claim = Map.put(base, :payload, payload)

    SalixStore.Repo.query!(
      "INSERT INTO triage_runs (record_key, namespace_key, run_id, body) VALUES ($1,$2,$3,$4)",
      [
        "triage-pin-run://#{run_id}",
        namespace_key,
        run_id,
        %{
          "schema" => "comma.triage-run.v1",
          "run_id" => run_id,
          "authoritative" => true,
          "created_at" => 1,
          "status" => "evaluated"
        }
      ]
    )

    SalixStore.Repo.query!(
      """
      INSERT INTO triage_product_obligations (namespace_key, run_id, obligation_id, payload, state)
      VALUES ($1,$2,$3,$4,'applied')
      """,
      [namespace_key, run_id, obligation_id, claim.payload]
    )

    assert {:ok, prepared} = TriageDelegation.prepare(claim, delegation, request_id)
    assert prepared.attrs["runs_on"] == %{"kind" => "salix"}

    assert {:ok,
            %{
              "disposition" => "created",
              "conversation_id" => conversation_id,
              "worker_agent_id" => ^task_agent_id
            }} = TriageDelegation.commit(prepared)

    {:ok, conv} =
      SalixIM.Conversations.get_group_conversation_record(project.salix_group_id, conversation_id)

    assert is_nil(conv["runs_on"])

    {:ok, participants} =
      SalixIM.ConversationParticipantProjection.list_bounded(
        project.salix_group_id,
        conversation_id
      )

    worker_participant =
      Enum.find(participants, &(&1["agent_id"] == task_agent_id and &1["role_label"] == "worker"))

    assert is_map(worker_participant)
    assert is_nil(get_in(worker_participant, ["payload", "session_model"]))
  end

  defmodule UnavailableCmft do
    def resolve_cmft_project(_group_id), do: {:error, :cft_unavailable}
  end

  test "a swarm whose Router runs on CMFT admits the Task agent delegation to that Router and creates no Task",
       %{project: project, router: router} do
    cmft!(project, nil)
    claim = task_agent_claim(project, router)
    delegation = hd(claim.payload["delegations"])

    assert {:ok, prepared} = TriageDelegation.prepare(claim, delegation, @request_id)
    refute Map.has_key?(prepared, :worker_agent_id)

    assert TriageDelegation.commit(prepared) ==
             {:ok, %{"disposition" => "routed", "request_id" => @request_id}}

    settle_receive({:router_admission, router_id, payload, _opts})
    assert router_id == router.salix_agent_id
    assert payload.trusted_origin["triage_delegation"]["router_agent_id"] == router.salix_agent_id
    assert payload.trusted_origin["provider_context"]["channel_id"] == "C_SOURCE"
    assert_no_tasks!(project)
  end

  test "Triage speaks through the Router only while the Router runs on CMFT", %{project: project} do
    group_id = project.salix_group_id
    assert {:ok, :triage} = TriageDelegation.triage_voice(group_id)

    project = cmft!(project, nil)
    assert {:ok, :router} = TriageDelegation.triage_voice(group_id)

    cmft!(project, "workers_only")
    assert {:ok, :triage} = TriageDelegation.triage_voice(group_id)

    SystemsRuntime.put_env(:bridge_for_teams_core, :triage_cmft_mod, UnavailableCmft)
    on_exit(fn -> SystemsRuntime.delete_env(:bridge_for_teams_core, :triage_cmft_mod) end)
    assert {:error, :cft_unavailable} = TriageDelegation.triage_voice(group_id)
    assert {:error, :cft_unavailable} = TriageDelegation.triage_voice(nil)
  end

  defmodule FreshSlackThread do
    def check(_claim, _opts), do: {:ok, %{status: :fresh, authority_ref: :same}}
  end

  test "a paused colleague records why a pending Slack delegation was suppressed", %{
    project: project,
    router: router
  } do
    claim = task_agent_claim(project, router)

    Repo.update!(
      Ecto.Changeset.change(project,
        operator_role_template: "customer_support",
        operator_charter: "Answer tickets.",
        operator_probation_days: 0,
        operator_paused_at: SystemsClock.utc_now()
      )
    )

    assert {:ok, [%{"status" => "suppressed_stale", "reason" => "swarm_paused"}]} =
             SalixIM.Triage.DelegationEffect.apply(claim,
               freshness_port: FreshSlackThread,
               delegation_port: TriageDelegation
             )
  end

  test "an AI colleague speaks as :lead on probation, :operator once confirmed, and not while paused",
       %{project: project} do
    group_id = project.salix_group_id

    set = fn fields ->
      BridgeForTeams.Repo.update_all(
        Ecto.Query.from(p in BridgeForTeams.Schema.Project, where: p.id == ^project.id),
        set: fields
      )
    end

    set.(
      operator_role_template: "customer_support",
      operator_charter: "Answer tickets.",
      operator_probation_days: 7,
      operator_probation_ends_at: DateTime.add(SystemsClock.utc_now(), 7 * 86_400, :second)
    )

    assert {:ok, :lead} = TriageDelegation.triage_voice(group_id)

    set.(operator_probation_ends_at: nil)
    assert {:ok, :operator} = TriageDelegation.triage_voice(group_id)

    # Its Router on the CMFT machine is the voice, as for any Swarm.
    project = cmft!(project, nil)
    assert {:ok, :router} = TriageDelegation.triage_voice(group_id)
    assert {:ok, false} = TriageDelegation.swarm_paused?(group_id)

    # Paused by its lead: silent, whoever would speak.
    set.(operator_paused_at: SystemsClock.utc_now())
    assert {:ok, :paused} = TriageDelegation.triage_voice(group_id)
    assert {:ok, true} = TriageDelegation.swarm_paused?(group_id)
    cmft!(project, "workers_only")
    assert {:ok, :paused} = TriageDelegation.triage_voice(group_id)
  end

  test "a CMFT swarm whose Router stays in the cloud keeps the Task agent Task",
       %{project: project, router: router} do
    cmft!(project, "workers_only")
    {:ok, %{"agent_id" => task_agent_id}} = BridgeForTeams.TriageContext.task_agent(project)
    claim = task_agent_claim(project, router)

    assert {:ok, %{worker_agent_id: ^task_agent_id}} =
             TriageDelegation.prepare(claim, hd(claim.payload["delegations"]), @request_id)
  end

  test "an unreadable CMFT mode retries instead of creating a Task", %{
    project: project,
    router: router
  } do
    SystemsRuntime.put_env(:bridge_for_teams_core, :triage_cmft_mod, UnavailableCmft)
    on_exit(fn -> SystemsRuntime.delete_env(:bridge_for_teams_core, :triage_cmft_mod) end)
    claim = task_agent_claim(project, router)

    assert {:error, _reason, true} =
             TriageDelegation.prepare(claim, hd(claim.payload["delegations"]), @request_id)

    refute_received {:router_admission, _, _, _}
    assert_no_tasks!(project)
  end

  test "a Task prepared before the Router moved onto CMFT is not created", %{
    project: project,
    router: router
  } do
    claim = task_agent_claim(project, router)

    assert {:ok, %{worker_agent_id: _} = prepared} =
             TriageDelegation.prepare(claim, hd(claim.payload["delegations"]), @request_id)

    cmft!(project, nil)

    assert {:error, _reason, true} = TriageDelegation.commit(prepared)
    refute_received {:router_admission, _, _, _}
    assert_no_tasks!(project)
  end

  test "repeated commit retains the stable source id and persists one Router input", %{
    project: project,
    router: router,
    session_id: session_id
  } do
    claim = claim(project, router)

    assert {:ok, prepared} =
             TriageDelegation.prepare(claim, hd(claim.payload["delegations"]), @request_id)

    for _attempt <- 1..2 do
      assert TriageDelegation.commit(prepared) ==
               {:ok, %{"disposition" => "routed", "request_id" => @request_id}}
    end

    router_id = router.salix_agent_id
    settle_receive({:router_admission, ^router_id, _, opts})
    assert opts[:source_message_id] == @request_id

    assert {:ok, session} = InternalSessionStore.read(router.salix_agent_id, session_id)
    assert MapSet.member?(SalixAgent.InternalSession.get(session, :input_dedupe), @request_id)
    assert MapSet.size(SalixAgent.InternalSession.get(session, :input_dedupe)) == 1
    assert length(SalixAgent.InternalSession.get(session, :input_queue)) == 1
    assert_no_tasks!(project)
  end

  for change <- [
        :archived_project,
        :inactive_project,
        :changed_group,
        :archived_router,
        :missing_router,
        :reassigned_router
      ] do
    test "prepare and commit reject #{change}", %{project: project, router: router} do
      claim = claim(project, router)
      delegation = hd(claim.payload["delegations"])
      assert {:ok, prepared} = TriageDelegation.prepare(claim, delegation, @request_id)

      change_authority!(unquote(change), project, router)

      assert {:error, _reason, false} =
               TriageDelegation.prepare(claim, delegation, @request_id)

      assert {:error, _reason, false} = TriageDelegation.commit(prepared)
      refute_received {:router_admission, _, _, _}
    end
  end

  test "chosen Worker authorization rejects archived, missing, wrong-role and noncanonical targets",
       %{project: project, router: router, worker: worker, second_worker: second_worker} do
    claim = claim(project, router)
    archive_agent_fixture!(worker)
    assert :ok = remove_agent_configuration_fixture!(second_worker.salix_agent_id)

    for worker_ref <- [
          worker.salix_agent_id,
          second_worker.salix_agent_id,
          router.salix_agent_id,
          worker.id,
          worker.salix["name"],
          Ids.new_agent_id(project.salix_group_id),
          Ids.new_agent_id(Ids.new_group_id(Ids.new_tenant_id()))
        ] do
      assert {:error, _reason, false} =
               TriageDelegation.authorize_target(claim, router.salix_agent_id, worker_ref)
    end

    refute_received {:router_admission, _, _, _}
    assert_no_tasks!(project)
  end

  test "chosen Worker authorization rejects stale product or current Router authority", %{
    project: project,
    router: router,
    worker: worker
  } do
    original = claim(project, router)
    stale = put_in(original.payload["product_identity"]["salix_agent_id"], worker.salix_agent_id)

    assert {:error, _reason, false} =
             TriageDelegation.authorize_target(
               stale,
               router.salix_agent_id,
               worker.salix_agent_id
             )

    assert {:error, _reason, false} =
             TriageDelegation.authorize_target(
               original,
               worker.salix_agent_id,
               worker.salix_agent_id
             )

    change_authority!(:reassigned_router, project, router)

    assert {:error, _reason, false} =
             TriageDelegation.authorize_target(
               original,
               router.salix_agent_id,
               worker.salix_agent_id
             )

    refute_received {:router_admission, _, _, _}
  end

  defp cmft!(project, workspace_mode) do
    Repo.update!(
      Ecto.Changeset.change(project,
        execution_mode: "cmft",
        cmft_workspace_mode: workspace_mode,
        cmft_workspace_device_id: if(workspace_mode, do: "device-1")
      )
    )
  end

  defp task_agent_claim(project, router) do
    {:ok, %{"agent_id" => task_agent_id}} = BridgeForTeams.TriageContext.task_agent(project)
    base = claim(project, router)

    delegation =
      base.payload["delegations"]
      |> hd()
      |> Map.put("worker_ref", "comma-agent://" <> task_agent_id)

    put_in(base, [:payload, "delegations"], [delegation])
  end

  defp remove_agent_configuration_fixture!(agent_id) do
    %{num_rows: 1} =
      SalixStore.Repo.query!(
        "UPDATE salix_agents SET config_revision=0 WHERE agent_id=$1",
        [agent_id]
      )

    assert {:error, :not_found} = SalixAgent.Control.get(agent_id)
    :ok
  end

  defp change_authority!(:archived_project, project, _router),
    do: Repo.update!(Ecto.Changeset.change(project, archived_at: SystemsClock.utc_now()))

  defp change_authority!(:inactive_project, project, _router),
    do: Repo.update!(Ecto.Changeset.change(project, status: "inactive"))

  defp change_authority!(:changed_group, project, _router),
    do:
      Repo.update!(
        Ecto.Changeset.change(project,
          salix_group_id: Ids.new_group_id(Ids.new_tenant_id())
        )
      )

  defp change_authority!(:archived_router, _project, router),
    do: archive_agent_fixture!(router)

  defp change_authority!(:missing_router, _project, router),
    do: remove_agent_configuration_fixture!(router.salix_agent_id)

  defp change_authority!(:reassigned_router, project, _router) do
    replacement = agent!(project, "Replacement Router", "router")

    SalixAgent.TestSupport.create_control_group!(project.salix_group_id, %{
      "router_agent_id" => replacement.salix_agent_id
    })
  end

  defp agent!(project, name, role) do
    agent_id = Ids.new_agent_id(project.salix_group_id)

    SalixAgent.TestSupport.create_control_agent!(agent_id, %{
      "name" => name,
      "role" => role,
      "runtime_config" => %{"kind" => "internal"}
    })

    reference =
      Repo.insert!(%Agent{
        project_id: project.id,
        salix_agent_id: agent_id,
        role: role,
        configuration_authority: "salix"
      })

    {:ok, agent} = BridgeForTeams.Agents.get_agent(reference.id)
    agent
  end

  defp assert_no_tasks!(project) do
    assert {:ok, %{"data" => [], "has_more" => false}} =
             SalixIM.Conversations.list_group_conversations(project.salix_group_id,
               kind: "agent_task",
               limit: 10
             )
  end

  defp claim(project, router) do
    %{
      namespace_key: String.duplicate("a", 64),
      obligation_id: @obligation_id,
      run_id: "diagnostic-run",
      claim_token: "claim-secret",
      payload: %{
        "product_identity" => %{
          "project_id" => project.id,
          "project_salix_group_id" => project.salix_group_id,
          "agent_id" => router.id,
          "salix_agent_id" => router.salix_agent_id
        },
        "target" => %{
          "connect_id" => Ids.new_connect_id(),
          "connect_generation" => "private-generation",
          "workspace_id" => "T_SOURCE",
          "channel_id" => "C_SOURCE",
          "thread_ts" => "1788775200.000001"
        },
        "source_messages" => [
          %{
            "actor_id" => "U_SOURCE",
            "actor_kind" => "human",
            "message_ts" => "1788775201.000002",
            "excerpt" => "The rollout reports a token-expired error.",
            "raw_body" => "raw-body-secret"
          }
        ],
        "source_authority" => %{"hidden" => "hidden-payload-secret"},
        "delegations" => [
          %{
            "task" => "Inspect the rollout",
            "source_refs" => ["slack://T_SOURCE/C_SOURCE/1788775200.000001/1788775201.000002"]
          }
        ]
      }
    }
  end
end
