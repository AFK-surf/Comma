defmodule SalixAgent.WorkspaceKnowledgeToolsTest do
  use SystemsClock.Case, async: false

  alias SalixAgent.{ToolDisclosure, Tools}
  alias SalixAgent.Tools.WorkspaceKnowledge
  alias SalixStore.{Crypto, Ids, Repo, TriageProductRuntime}

  defmodule StubScope do
    @behaviour SalixAgent.Ports.WorkspaceKnowledgeScope

    @impl true
    def resolve_workspace_knowledge_scope(tenant_id, group_id, agent_id) do
      if pid = SystemsRuntime.get_env(:salix_agent, :wk_test_notify_pid) do
        send(pid, {:scope_lookup, tenant_id, group_id, agent_id})
      end

      case SystemsRuntime.get_env(:salix_agent, :wk_test_scopes, %{}) do
        %{{^tenant_id, ^group_id, ^agent_id} => :raise} -> raise "transient db fault"
        %{{^tenant_id, ^group_id, ^agent_id} => result} -> result
        _ -> :none
      end
    end

    @impl true
    def resolve_workspace_knowledge_read_scope(tenant_id, group_id) do
      if pid = SystemsRuntime.get_env(:salix_agent, :wk_test_notify_pid) do
        send(pid, {:read_scope_lookup, tenant_id, group_id})
      end

      case SystemsRuntime.get_env(:salix_agent, :wk_test_read_scopes, %{}) do
        %{{^tenant_id, ^group_id} => :raise} -> raise "transient db fault"
        %{{^tenant_id, ^group_id} => result} -> result
        _ -> :none
      end
    end

    @impl true
    def resolve_workspace_knowledge_group_writer_scope(tenant_id, group_id) do
      if pid = SystemsRuntime.get_env(:salix_agent, :wk_test_notify_pid) do
        send(pid, {:group_writer_scope_lookup, tenant_id, group_id})
      end

      case SystemsRuntime.get_env(:salix_agent, :wk_test_group_writer_scopes, %{}) do
        %{{^tenant_id, ^group_id} => :raise} -> raise "transient db fault"
        %{{^tenant_id, ^group_id} => result} -> result
        _ -> :none
      end
    end
  end

  defmodule StubGroupContext do
    def get(group_id, tenant_id) do
      case SystemsRuntime.get_env(:salix_agent, :wk_test_groups, %{}) do
        %{{^tenant_id, ^group_id} => record} -> {:ok, record}
        _ -> {:error, :not_found}
      end
    end
  end

  @envs [
    :workspace_knowledge_scope,
    :wk_test_scopes,
    :wk_test_read_scopes,
    :wk_test_group_writer_scopes,
    :wk_test_groups,
    :wk_test_notify_pid,
    :group_context_mod
  ]

  setup do
    Repo.query!("TRUNCATE triage_context_entries")
    saved = Map.new(@envs, &{&1, SystemsRuntime.get_env(:salix_agent, &1)})

    tenant_id = Ids.new_tenant_id()
    group_id = Ids.new_group_id(tenant_id)
    router_id = Ids.new_agent_id(group_id)
    worker_id = Ids.new_agent_id(group_id)
    project_id = "proj-wk-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    bft_agent_uuid = "bft-agent-uuid-#{SystemsRuntime.Proc.unique_integer([:positive])}"

    SystemsRuntime.put_env(:salix_agent, :workspace_knowledge_scope, StubScope)
    SystemsRuntime.put_env(:salix_agent, :group_context_mod, StubGroupContext)
    SystemsRuntime.delete_env(:salix_agent, :wk_test_notify_pid)

    SystemsRuntime.put_env(:salix_agent, :wk_test_scopes, %{
      {tenant_id, group_id, router_id} =>
        {:ok, %{project_id: project_id, agent_id: bft_agent_uuid}}
    })

    SystemsRuntime.put_env(:salix_agent, :wk_test_read_scopes, %{
      {tenant_id, group_id} => {:ok, %{project_id: project_id}}
    })

    SystemsRuntime.put_env(:salix_agent, :wk_test_group_writer_scopes, %{
      {tenant_id, group_id} => {:ok, %{project_id: project_id, agent_id: bft_agent_uuid}}
    })

    SystemsRuntime.put_env(:salix_agent, :wk_test_groups, %{
      {tenant_id, group_id} => %{"group_id" => group_id, "tenant_id" => tenant_id}
    })

    on_exit(fn ->
      Enum.each(saved, fn
        {k, nil} -> SystemsRuntime.delete_env(:salix_agent, k)
        {k, v} -> SystemsRuntime.put_env(:salix_agent, k, v)
      end)
    end)

    %{
      tenant_id: tenant_id,
      group_id: group_id,
      router_id: router_id,
      worker_id: worker_id,
      project_id: project_id,
      bft_agent_uuid: bft_agent_uuid,
      ctx: %{agent_id: router_id, tenant_id: tenant_id, group_id: group_id, role: "router"},
      worker_ctx: %{agent_id: worker_id, tenant_id: tenant_id, group_id: group_id, role: "worker"}
    }
  end

  test "knowledge.record and knowledge.search roundtrip: create, reinforce, supersede, stale_ignored, legacy supersede, redaction filter, and 16 KiB cap",
       %{ctx: ctx, project_id: project_id, bft_agent_uuid: bft_agent_uuid} do
    base_ms = SystemsClock.system_time(:millisecond) - 60_000
    base_us = base_ms * 1_000 + 456

    # 1. Create using Slack permalink (ignores ?thread_ts=...)
    permalink =
      "https://acme.slack.com/archives/C01ABC234/p#{base_us}?thread_ts=1700000000.000001&cid=C01ABC234"

    created =
      WorkspaceKnowledge.record(
        %{
          "kind" => "decision",
          "subject" => "Release cadence",
          "value" => "Ship every Tuesday",
          "sources" => [%{"ref" => permalink}]
        },
        ctx
      )
      |> Jason.decode!()

    assert created["disposition"] == "created"
    assert created["state"] == "active"
    assert is_binary(created["entry_id"])
    assert created["subject"] == "Release cadence"

    assert_raise RuntimeError, ~r/Only a due follow_up/, fn ->
      WorkspaceKnowledge.defer(
        %{"entry_id" => created["entry_id"], "next_check_at" => base_ms + 3_600_000},
        ctx
      )
    end

    # Stored row uses bft_agent_uuid, never agt1_...
    %{rows: [[stored_agent_id, payload]]} =
      Repo.query!("SELECT agent_id, payload FROM triage_context_entries WHERE entry_id = $1", [
        created["entry_id"]
      ])

    assert stored_agent_id == bft_agent_uuid
    assert payload["evidence_at_ms"] == base_ms
    assert payload["value"] == "Ship every Tuesday"
    assert payload["source_refs"] == [permalink]

    # 2. Reinforce with new source
    reinforced =
      WorkspaceKnowledge.record(
        %{
          "kind" => "decision",
          "subject" => "Release cadence",
          "value" => "Ship every Tuesday",
          "sources" => [
            %{
              "ref" => "feishu://imc1/oc_1/om_2",
              "timestamp" => base_ms - 3
            }
          ]
        },
        ctx
      )
      |> Jason.decode!()

    assert reinforced["disposition"] == "reinforced"
    assert reinforced["entry_id"] == created["entry_id"]

    # 3. Same-ms and older conflicts -> stale_ignored
    for ts <- [base_ms, base_ms - 1] do
      stale =
        WorkspaceKnowledge.record(
          %{
            "kind" => "decision",
            "subject" => "Release cadence",
            "value" => "Ship every Monday",
            "sources" => [%{"ref" => "feishu://imc1/oc_1/om_stale_#{ts}", "timestamp" => ts}]
          },
          ctx
        )
        |> Jason.decode!()

      assert stale["disposition"] == "stale_ignored"
      assert stale["state"] == "ignored"
    end

    # 4. Newer ms supersedes
    newer_sec = div(base_ms + 2_000, 1_000)

    superseded =
      WorkspaceKnowledge.record(
        %{
          "kind" => "decision",
          "subject" => "Release cadence",
          "value" => "Ship every Thursday",
          "sources" => [%{"ref" => "slack://imc1/C01ABC234/#{newer_sec}.500000"}]
        },
        ctx
      )
      |> Jason.decode!()

    assert superseded["disposition"] == "superseded"
    assert superseded["state"] == "active"

    # 5. Legacy unwatermarked entry superseded via supersedes_entry_id
    {:ok, %{"entries" => [%{"entry_id" => legacy_id}]}} =
      TriageProductRuntime.record_group_triage_context(project_id, bft_agent_uuid, "legacy-b1", [
        %{
          "kind" => "project_fact",
          "subject" => "Staging host",
          "value" => "old.example.test",
          "confidence" => "explicit",
          "source_refs" => ["feishu://imc1/oc_1/om_old"]
        }
      ])

    legacy_fix =
      WorkspaceKnowledge.record(
        %{
          "kind" => "project_fact",
          "subject" => "Staging host",
          "value" => "new.example.test",
          "supersedes_entry_id" => legacy_id,
          "sources" => [%{"ref" => "feishu://imc1/oc_1/om_fix", "timestamp" => base_ms + 3_000}]
        },
        ctx
      )
      |> Jason.decode!()

    assert legacy_fix["disposition"] == "superseded"

    # 6. Inject a credential-bearing row directly into DB; knowledge.search must filter it out.
    Repo.query!(
      """
      INSERT INTO triage_context_entries
        (entry_id, project_id, agent_id, kind, subject_key, value_key, evidence_key, state, payload, inserted_at, updated_at)
      VALUES ($1, $2, $3, 'project_fact', $4, $5, $6, 'active', $7, now(), now())
      """,
      [
        "secret-row",
        project_id,
        bft_agent_uuid,
        Crypto.hex("secret-sub"),
        Crypto.hex("secret-val"),
        Crypto.hex("secret-ev"),
        %{
          "subject" => "Signed link",
          "value" => "Safe value",
          "confidence" => "explicit",
          "knowledge_scope" => "project",
          "source_refs" => ["https://example.test/doc?X-Amz-Signature=leak123"]
        }
      ]
    )

    found = WorkspaceKnowledge.search(%{"limit" => 10}, ctx) |> Jason.decode!()
    assert found["untrusted_data"] == true
    assert found["complete"] == true
    refute Enum.any?(found["entries"], &(&1["entry_id"] == "secret-row"))
    assert entry = Enum.find(found["entries"], &(&1["value"] == "Ship every Thursday"))
    assert is_integer(entry["updated_at_ms"]) and entry["updated_at_ms"] > 0
    assert {:ok, %DateTime{}, 0} = DateTime.from_iso8601(entry["updated_at"])

    # 7. Output byte cap <= 16_384 sets complete: false when truncated
    big_val = String.duplicate("a", 1_800)

    for i <- 1..12 do
      WorkspaceKnowledge.record(
        %{
          "kind" => "project_fact",
          "subject" => "Large fact #{i}",
          "value" => big_val,
          "sources" => [
            %{"ref" => "feishu://imc1/oc_1/om_big_#{i}", "timestamp" => base_ms + 10_000 + i}
          ]
        },
        ctx
      )
    end

    raw_big = WorkspaceKnowledge.search(%{"limit" => 20}, ctx)
    assert byte_size(raw_big) <= 16_384
    decoded_big = Jason.decode!(raw_big)
    assert decoded_big["complete"] == false
    assert decoded_big["count"] == length(decoded_big["entries"])
    assert decoded_big["count"] > 0
  end

  test "rejects credentials in subject, value, combined subject: value, and source refs", %{
    ctx: ctx
  } do
    recent_ms = SystemsClock.system_time(:millisecond) - 60_000
    valid_source = [%{"ref" => "feishu://imc1/oc_1/om_1", "timestamp" => recent_ms}]

    for bad_args <- [
          %{
            "kind" => "project_fact",
            "subject" => "xoxb-secret-token",
            "value" => "ok",
            "sources" => valid_source
          },
          %{
            "kind" => "project_fact",
            "subject" => "ok",
            "value" => "api_key=secret123",
            "sources" => valid_source
          },
          %{
            "kind" => "project_fact",
            "subject" => "api_key",
            "value" => "secret123",
            "sources" => valid_source
          },
          %{
            "kind" => "project_fact",
            "subject" => "ok",
            "value" => "ok",
            "sources" => [
              %{"ref" => "https://user:pass@example.test/file", "timestamp" => recent_ms}
            ]
          },
          %{
            "kind" => "project_fact",
            "subject" => "ok",
            "value" => "ok",
            "sources" => [
              %{
                "ref" => "https://example.test/file?X-Amz-Signature=abc",
                "timestamp" => recent_ms
              }
            ]
          }
        ] do
      assert_raise RuntimeError, ~r/Credential/i, fn ->
        WorkspaceKnowledge.record(bad_args, ctx)
      end
    end
  end

  test "rejects missing, unparseable, future, or conflicting per-source timestamps and never copies timestamps across refs",
       %{ctx: ctx} do
    now_ms = SystemsClock.system_time(:millisecond)
    recent_ms = now_ms - 60_000
    future_ms = now_ms + 600_000
    recent_sec = div(recent_ms, 1_000)

    for bad_sources <- [
          [%{"ref" => "feishu://imc1/oc_1/om_no_ts"}],
          [%{"ref" => "feishu://imc1/oc_1/om_bad_ts", "timestamp" => "not-a-timestamp"}],
          # Future timestamp (> now + 5m) must be rejected so watermarks cannot be poisoned
          [%{"ref" => "feishu://imc1/oc_1/om_future", "timestamp" => future_ms}],
          # First source has valid ts, second lacks ts -> must reject (never copy across refs)
          [
            %{"ref" => "feishu://imc1/oc_1/om_ok", "timestamp" => recent_ms},
            %{"ref" => "feishu://imc1/oc_1/om_missing"}
          ],
          # Slack ref with conflicting explicit timestamp -> must reject
          [
            %{
              "ref" => "slack://imc1/C01ABC234/#{recent_sec}.123456",
              "timestamp" => recent_ms - 5_000
            }
          ]
        ] do
      assert_raise RuntimeError, fn ->
        WorkspaceKnowledge.record(
          %{
            "kind" => "project_fact",
            "subject" => "No unwatermarked rows",
            "value" => "Should never persist",
            "sources" => bad_sources
          },
          ctx
        )
      end
    end

    assert_raise RuntimeError, ~r/cannot be in the future/, fn ->
      WorkspaceKnowledge.record(
        %{
          "kind" => "project_fact",
          "subject" => "Future lock attempt",
          "value" => "Should reject",
          "sources" => [%{"ref" => "feishu://imc1/oc_1/om_future_2", "timestamp" => future_ms}]
        },
        ctx
      )
    end

    assert %{rows: [[0]]} = Repo.query!("SELECT count(*) FROM triage_context_entries")
  end

  test "enforces Memory.authorize_writer! (memory_writers, leads, schedule creator) and agt1_ consistency",
       %{tenant_id: tenant_id, group_id: group_id, router_id: router_id, ctx: ctx} do
    allowed_key = SalixAgent.Principal.encode!({:provider_user, "imc1_c", "u_allowed"})
    lead_key = SalixAgent.Principal.encode!({:provider_user, "imc1_c", "u_lead"})

    SystemsRuntime.put_env(:salix_agent, :wk_test_groups, %{
      {tenant_id, group_id} => %{
        "group_id" => group_id,
        "tenant_id" => tenant_id,
        "memory_writers" => %{"restricted" => true, "writers" => [allowed_key]},
        "lead_principals" => [lead_key]
      }
    })

    recent_ms = SystemsClock.system_time(:millisecond) - 60_000

    args = %{
      "kind" => "project_fact",
      "subject" => "Auth check",
      "value" => "Verified",
      "sources" => [%{"ref" => "feishu://imc1/oc_1/om_auth", "timestamp" => recent_ms}]
    }

    # Unauthorized person refused
    unauth_origin = %{"principal_ref" => %{"connect_id" => "imc1_c", "subject_id" => "u_other"}}
    unauth_ctx = Map.put(ctx, :acting, {:person, unauth_origin, "src_1"})

    assert_raise RuntimeError, ~r/Memory in this workspace can be changed only/, fn ->
      WorkspaceKnowledge.record(args, unauth_ctx)
    end

    # Named writer allowed (even if ctx omits :tenant_id/:group_id, derived from agt1_)
    writer_origin = %{"principal_ref" => %{"connect_id" => "imc1_c", "subject_id" => "u_allowed"}}
    writer_ctx = %{agent_id: router_id, acting: {:person, writer_origin, "src_2"}}

    assert %{"disposition" => "created"} =
             WorkspaceKnowledge.record(args, writer_ctx) |> Jason.decode!()

    # Lead bypass allowed
    lead_origin = %{"principal_ref" => %{"connect_id" => "imc1_c", "subject_id" => "u_lead"}}
    lead_ctx = Map.put(ctx, :acting, {:person, lead_origin, "src_3"})

    assert %{"disposition" => "duplicate"} =
             WorkspaceKnowledge.record(args, lead_ctx) |> Jason.decode!()

    # Schedule created by authorized writer allowed
    sched_principal =
      SalixAgent.Principal.encode!({:schedule, "sch1_1", {:provider_user, "imc1_c", "u_allowed"}})

    sched_origin = %{
      "provider" => "schedule",
      "authority" => %{"principal" => sched_principal}
    }

    sched_ctx = Map.put(ctx, :acting, {:person, sched_origin, "src_4"})

    assert %{"disposition" => "duplicate"} =
             WorkspaceKnowledge.record(args, sched_ctx) |> Jason.decode!()

    # Mismatched tenant_id / group_id for agt1_ fails closed
    bad_tenant_ctx = Map.put(writer_ctx, :tenant_id, Ids.new_tenant_id())

    assert_raise RuntimeError, ~r/not available/, fn ->
      WorkspaceKnowledge.search(%{}, bad_tenant_ctx)
    end

    assert_raise RuntimeError, ~r/not available/, fn ->
      WorkspaceKnowledge.record(args, bad_tenant_ctx)
    end
  end

  test "ToolDisclosure gates knowledge.* to active CFT Router and read-only knowledge.search to standard CFT Worker, and RoundConfig fingerprint tracks rebinding",
       %{
         tenant_id: tenant_id,
         group_id: group_id,
         router_id: router_id,
         worker_id: worker_id,
         project_id: project_id,
         bft_agent_uuid: bft_agent_uuid
       } do
    cft_router_ctx =
      SalixAgent.PolicyDecoder.with_ordinary_defaults(%{
        agent_id: router_id,
        tenant_id: tenant_id,
        group_id: group_id
      })

    cft_worker_ctx =
      SalixAgent.PolicyDecoder.with_ordinary_defaults(%{
        agent_id: worker_id,
        tenant_id: tenant_id,
        group_id: group_id
      })

    router_disc = ToolDisclosure.materialize_static("router", :internal, cft_router_ctx)

    knowledge_tools =
      Enum.filter(router_disc["tools"], &String.starts_with?(&1["name"], "knowledge."))

    assert Enum.map(knowledge_tools, & &1["name"]) |> Enum.sort() == [
             "knowledge.defer",
             "knowledge.record",
             "knowledge.resolve",
             "knowledge.search"
           ]

    assert Enum.all?(knowledge_tools, &(&1["prompt_visibility"] == "manual"))
    router_by_name = Map.new(knowledge_tools, &{&1["name"], &1})
    refute router_by_name["knowledge.search"]["router_only"] == true
    assert router_by_name["knowledge.record"]["router_only"] == true
    assert router_by_name["knowledge.defer"]["router_only"] == true
    assert router_by_name["knowledge.resolve"]["router_only"] == true

    # Standard CFT Worker gets only knowledge.search (@manual), never record or resolve.
    worker_disc = ToolDisclosure.materialize_static("worker", :internal, cft_worker_ctx)

    worker_knowledge_tools =
      Enum.filter(worker_disc["tools"], &String.starts_with?(&1["name"], "knowledge."))

    assert Enum.map(worker_knowledge_tools, & &1["name"]) == ["knowledge.search"]
    assert hd(worker_knowledge_tools)["prompt_visibility"] == "manual"

    # Hidden for non-CFT Router/Worker, Guest, Collaboration, Privacy, Triage, Cross-Swarm, CXO, Inspector, and cross-group Workers.
    other_tenant = Ids.new_tenant_id()
    other_group = Ids.new_group_id(tenant_id)
    other_router = Ids.new_agent_id(other_group)
    other_worker = Ids.new_agent_id(other_group)
    foreign_tenant_group = Ids.new_group_id(other_tenant)
    foreign_tenant_worker = Ids.new_agent_id(foreign_tenant_group)

    inspector_policy = %{
      "artifact_root" => "/artifacts",
      "slack_connect_ids" => ["imc_1"],
      "composio_accounts" => %{"linear" => "acc_l", "notion" => "acc_n", "github" => "acc_g"}
    }

    for {role, ctx} <- [
          {"router",
           SalixAgent.PolicyDecoder.with_ordinary_defaults(%{
             agent_id: other_router,
             tenant_id: tenant_id,
             group_id: other_group
           })},
          {"worker",
           SalixAgent.PolicyDecoder.with_ordinary_defaults(%{
             agent_id: other_worker,
             tenant_id: tenant_id,
             group_id: other_group
           })},
          {"worker", Map.put(cft_worker_ctx, :agent_id, other_worker)},
          {"worker", Map.put(cft_worker_ctx, :agent_id, foreign_tenant_worker)},
          {"router", Map.put(cft_router_ctx, :guest_policy, :restricted)},
          {"worker", Map.put(cft_worker_ctx, :guest_policy, :restricted)},
          {"worker", Map.put(cft_worker_ctx, :collaboration_policy, :restricted)},
          {"worker", Map.put(cft_worker_ctx, :collaboration_policy, :team_restricted)},
          {"worker", Map.put(cft_worker_ctx, :collaboration_policy, :sandbox_restricted)},
          {"worker", Map.put(cft_worker_ctx, :privacy_cft_policy, :internal)},
          {"worker", Map.put(cft_worker_ctx, :privacy_cft_policy, :external)},
          {"worker", Map.put(cft_worker_ctx, :privacy_cft_policy, :unbound)},
          {"worker", Map.put(cft_worker_ctx, :group_triage_policy, :read_only)},
          {"worker", Map.put(cft_worker_ctx, :cross_swarm_ask_policy, :read_only)},
          {"worker", Map.put(cft_worker_ctx, :cxo_dreaming_policy, :read_only)},
          {"worker", Map.put(cft_worker_ctx, :inspector_policy, inspector_policy)}
        ] do
      disc = ToolDisclosure.materialize_static(role, :internal, ctx)
      refute Enum.any?(disc["tools"], &String.starts_with?(&1["name"], "knowledge."))
    end

    # disclosure_fingerprint makes 0 scope lookups for unsupported roles (e.g. meeting)
    SystemsRuntime.put_env(:salix_agent, :wk_test_notify_pid, self())

    assert :none ==
             WorkspaceKnowledge.disclosure_fingerprint("meeting", tenant_id, group_id, router_id)

    refute_received {:scope_lookup, _, _, _}
    refute_received {:read_scope_lookup, _, _}

    # Worker disclosure_fingerprint resolves {:worker_read, project_id} and tracks rebinding
    assert {:worker_read, ^project_id} =
             WorkspaceKnowledge.disclosure_fingerprint("worker", tenant_id, group_id, worker_id)

    assert_received {:read_scope_lookup, ^tenant_id, ^group_id}

    # Project rebinding changes disclosure_fingerprint for both Router and Worker
    fp_a = WorkspaceKnowledge.disclosure_fingerprint("router", tenant_id, group_id, router_id)
    assert fp_a == {project_id, bft_agent_uuid}
    assert_received {:scope_lookup, ^tenant_id, ^group_id, ^router_id}

    SystemsRuntime.put_env(:salix_agent, :wk_test_scopes, %{
      {tenant_id, group_id, router_id} =>
        {:ok, %{project_id: "project-B", agent_id: bft_agent_uuid}}
    })

    SystemsRuntime.put_env(:salix_agent, :wk_test_read_scopes, %{
      {tenant_id, group_id} => {:ok, %{project_id: "project-B"}}
    })

    fp_b = WorkspaceKnowledge.disclosure_fingerprint("router", tenant_id, group_id, router_id)
    assert fp_b == {"project-B", bft_agent_uuid}
    assert_received {:scope_lookup, ^tenant_id, ^group_id, ^router_id}
    refute fp_a == fp_b

    assert {:worker_read, "project-B"} ==
             WorkspaceKnowledge.disclosure_fingerprint("worker", tenant_id, group_id, worker_id)

    assert_received {:read_scope_lookup, ^tenant_id, ^group_id}

    # Within a single ReadScope, repeated scope lookups memoize to 1 call
    SalixStore.ReadScope.run(fn ->
      assert {"project-B", ^bft_agent_uuid} =
               WorkspaceKnowledge.disclosure_fingerprint("router", tenant_id, group_id, router_id)

      assert_received {:scope_lookup, ^tenant_id, ^group_id, ^router_id}

      assert WorkspaceKnowledge.available?(cft_router_ctx)
      refute_received {:scope_lookup, _, _, _}

      assert {:worker_read, "project-B"} =
               WorkspaceKnowledge.disclosure_fingerprint("worker", tenant_id, group_id, worker_id)

      assert_received {:read_scope_lookup, ^tenant_id, ^group_id}

      assert WorkspaceKnowledge.available?(Map.put(cft_worker_ctx, :role, "worker"))
      refute_received {:read_scope_lookup, _, _}
    end)

    # Verify Tools.registry() + Schemas contract stays valid for knowledge.*
    for name <- ~w(knowledge.search knowledge.record knowledge.defer knowledge.resolve) do
      entry = Tools.find_entry(name)
      assert entry != nil
      assert is_map(Tools.entry_schema(entry))
    end
  end

  test "standard CFT Worker searches Router-recorded entries read-only, cannot write or resolve, and restricted/cross-group Workers fail closed",
       %{
         tenant_id: tenant_id,
         ctx: router_ctx,
         worker_ctx: worker_ctx
       } do
    recent_ms = SystemsClock.system_time(:millisecond) - 60_000

    created =
      WorkspaceKnowledge.record(
        %{
          "kind" => "decision",
          "subject" => "Billing approval owner",
          "value" => "Route invoice approvals to Jordan",
          "sources" => [%{"ref" => "feishu://imc1/oc_ops/om_owner", "timestamp" => recent_ms}]
        },
        router_ctx
      )
      |> Jason.decode!()

    # Standard CFT Worker reads the Router-recorded entry cleanly.
    found =
      WorkspaceKnowledge.search(%{"query" => "Billing approval"}, worker_ctx)
      |> Jason.decode!()

    assert found["untrusted_data"] == true

    assert [%{"entry_id" => entry_id, "value" => "Route invoice approvals to Jordan"}] =
             found["entries"]

    assert entry_id == created["entry_id"]

    # Worker cannot write or resolve, even if omitting :role or spoofing role: "router".
    write_args = %{
      "kind" => "decision",
      "subject" => "Spoofed",
      "value" => "Should fail",
      "sources" => [%{"ref" => "feishu://imc1/oc_ops/om_spoof", "timestamp" => recent_ms + 1_000}]
    }

    for bad_writer <- [
          worker_ctx,
          Map.delete(worker_ctx, :role),
          Map.put(worker_ctx, :role, "router")
        ] do
      assert_raise RuntimeError, ~r/not available in this workspace/, fn ->
        WorkspaceKnowledge.record(write_args, bad_writer)
      end

      assert_raise RuntimeError, ~r/not available in this workspace/, fn ->
        WorkspaceKnowledge.resolve(%{"entry_id" => entry_id}, bad_writer)
      end
    end

    # Restricted Workers (top-level or inside tool_disclosure) and cross-group/cross-tenant/non-CFT Workers fail closed on search.
    other_group = Ids.new_group_id(tenant_id)
    other_worker = Ids.new_agent_id(other_group)
    other_tenant = Ids.new_tenant_id()
    foreign_worker = Ids.new_agent_id(Ids.new_group_id(other_tenant))

    for blocked_ctx <- [
          Map.put(worker_ctx, :guest_policy, :restricted),
          Map.put(worker_ctx, :collaboration_policy, :restricted),
          Map.put(worker_ctx, :collaboration_policy, :team_restricted),
          Map.put(worker_ctx, :privacy_cft_policy, :internal),
          Map.put(worker_ctx, :group_triage_policy, :read_only),
          Map.put(worker_ctx, :cross_swarm_ask_policy, :read_only),
          Map.put(worker_ctx, :cxo_dreaming_policy, :read_only),
          Map.put(worker_ctx, :recommendation_policy, :restricted),
          Map.put(worker_ctx, :inspector_policy, %{"artifact_root" => "/artifacts"}),
          Map.put(worker_ctx, :tool_disclosure, %{"collaboration_policy" => "restricted"}),
          Map.put(worker_ctx, :tool_disclosure, %{"privacy_cft_policy" => "internal"}),
          Map.put(worker_ctx, :agent_id, other_worker),
          Map.put(worker_ctx, :agent_id, foreign_worker),
          %{agent_id: other_worker, tenant_id: tenant_id, group_id: other_group, role: "worker"}
        ] do
      refute WorkspaceKnowledge.available?(blocked_ctx)

      assert_raise RuntimeError, ~r/not available in this workspace/, fn ->
        WorkspaceKnowledge.search(%{}, blocked_ctx)
      end
    end
  end

  test "transient scope unavailability is never cached in ReadScope, fails open on available?, and reports temporarily unavailable",
       %{
         tenant_id: tenant_id,
         group_id: group_id,
         router_id: router_id,
         worker_id: worker_id,
         project_id: project_id,
         bft_agent_uuid: bft_agent_uuid,
         ctx: router_ctx,
         worker_ctx: worker_ctx
       } do
    alias SalixAgent.Ports.WorkspaceKnowledgeScope

    SystemsRuntime.put_env(:salix_agent, :wk_test_notify_pid, self())

    for fault <- [{:error, :unavailable}, :raise] do
      SystemsRuntime.put_env(:salix_agent, :wk_test_scopes, %{
        {tenant_id, group_id, router_id} => fault
      })

      SystemsRuntime.put_env(:salix_agent, :wk_test_read_scopes, %{
        {tenant_id, group_id} => fault
      })

      SalixStore.ReadScope.run(fn ->
        assert {:error, :unavailable} ==
                 WorkspaceKnowledgeScope.resolve(tenant_id, group_id, router_id)

        assert_received {:scope_lookup, ^tenant_id, ^group_id, ^router_id}

        assert {:error, :unavailable} ==
                 WorkspaceKnowledgeScope.resolve_read(tenant_id, group_id)

        assert_received {:read_scope_lookup, ^tenant_id, ^group_id}

        # available?/1 fails open on transient unavailability for ordinary Router/Worker,
        # while restricted policies still fail closed.
        assert WorkspaceKnowledge.available?(router_ctx)
        assert_received {:scope_lookup, ^tenant_id, ^group_id, ^router_id}

        assert WorkspaceKnowledge.available?(worker_ctx)
        assert_received {:read_scope_lookup, ^tenant_id, ^group_id}

        refute WorkspaceKnowledge.available?(Map.put(worker_ctx, :privacy_cft_policy, :internal))
        refute WorkspaceKnowledge.available?(Map.put(router_ctx, :guest_policy, :restricted))

        assert :unavailable ==
                 WorkspaceKnowledge.disclosure_fingerprint(
                   "router",
                   tenant_id,
                   group_id,
                   router_id
                 )

        assert_received {:scope_lookup, ^tenant_id, ^group_id, ^router_id}

        assert :unavailable ==
                 WorkspaceKnowledge.disclosure_fingerprint(
                   "worker",
                   tenant_id,
                   group_id,
                   worker_id
                 )

        assert_received {:read_scope_lookup, ^tenant_id, ^group_id}

        # Tools raise "temporarily unavailable" instead of "not available in this workspace".
        for fun <- [
              fn -> WorkspaceKnowledge.search(%{}, router_ctx) end,
              fn -> WorkspaceKnowledge.search(%{}, worker_ctx) end,
              fn ->
                WorkspaceKnowledge.record(
                  %{
                    "kind" => "decision",
                    "subject" => "S",
                    "value" => "V",
                    "sources" => [source("unavail", 1_000)]
                  },
                  router_ctx
                )
              end,
              fn -> WorkspaceKnowledge.resolve(%{"entry_id" => "e1"}, router_ctx) end
            ] do
          assert_raise RuntimeError, "Workspace knowledge is temporarily unavailable.", fun
        end

        # Drain lookup notices from the 4 calls above before verifying retry recovery.
        for _ <- 1..3, do: assert_received({:scope_lookup, ^tenant_id, ^group_id, ^router_id})
        assert_received {:read_scope_lookup, ^tenant_id, ^group_id}

        # Once storage recovers inside the SAME ReadScope, retry succeeds immediately and caches.
        SystemsRuntime.put_env(:salix_agent, :wk_test_scopes, %{
          {tenant_id, group_id, router_id} =>
            {:ok, %{project_id: project_id, agent_id: bft_agent_uuid}}
        })

        SystemsRuntime.put_env(:salix_agent, :wk_test_read_scopes, %{
          {tenant_id, group_id} => {:ok, %{project_id: project_id}}
        })

        assert {:ok, %{project_id: ^project_id, agent_id: ^bft_agent_uuid}} =
                 WorkspaceKnowledgeScope.resolve(tenant_id, group_id, router_id)

        assert_received {:scope_lookup, ^tenant_id, ^group_id, ^router_id}

        # Second call inside the same ReadScope hits the memo (0 extra lookups).
        assert {:ok, %{project_id: ^project_id, agent_id: ^bft_agent_uuid}} =
                 WorkspaceKnowledgeScope.resolve(tenant_id, group_id, router_id)

        refute_received {:scope_lookup, _, _, _}

        assert {:ok, %{project_id: ^project_id}} =
                 WorkspaceKnowledgeScope.resolve_read(tenant_id, group_id)

        assert_received {:read_scope_lookup, ^tenant_id, ^group_id}

        assert {:ok, %{project_id: ^project_id}} =
                 WorkspaceKnowledgeScope.resolve_read(tenant_id, group_id)

        refute_received {:read_scope_lookup, _, _}
      end)
    end
  end

  test "RoundConfig never freezes :unavailable into a healthy snapshot and preserves warm snapshots during transient faults" do
    on_exit(&SalixAgent.TestSupport.stop_all_agents/0)
    tenant_id = SalixAgent.TestSupport.new_tenant_id()
    group_id = Ids.new_group_id(tenant_id)
    SalixAgent.TestSupport.create_control_group!(group_id)

    SystemsRuntime.put_env(:salix_agent, :wk_test_groups, %{
      {tenant_id, group_id} => %{"group_id" => group_id, "tenant_id" => tenant_id}
    })

    %{"agent_id" => worker_id} =
      SalixAgent.TestSupport.create_control_agent_in_group!(tenant_id, group_id, %{
        role: "worker"
      })

    project_id = "proj-rc-#{SystemsRuntime.Proc.unique_integer([:positive])}"

    # 1. Cold snapshot during transient unavailability fails open, marks degraded, and rebuilds once resolved to :none.
    SystemsRuntime.put_env(:salix_agent, :wk_test_read_scopes, %{
      {tenant_id, group_id} => {:error, :unavailable}
    })

    {:ok, cold_degraded} = SalixAgent.RoundConfig.build_round_snapshot(worker_id, %{})
    assert {_, _, :unavailable} = cold_degraded.group_search_fingerprint

    assert Enum.any?(
             cold_degraded.session_config.tool_disclosure["tools"],
             &(&1["name"] == "knowledge.search")
           )

    SystemsRuntime.put_env(:salix_agent, :wk_test_read_scopes, %{})

    {:ok, recovered_none} =
      SalixAgent.RoundConfig.refresh_round_snapshot(worker_id, cold_degraded, %{})

    assert {_, _, :none} = recovered_none.group_search_fingerprint

    refute Enum.any?(
             recovered_none.session_config.tool_disclosure["tools"],
             &(&1["name"] == "knowledge.search")
           )

    # 2. Warm healthy snapshot keeps its definite fingerprint during a transient fault.
    SystemsRuntime.put_env(:salix_agent, :wk_test_read_scopes, %{
      {tenant_id, group_id} => {:ok, %{project_id: project_id}}
    })

    {:ok, warm} = SalixAgent.RoundConfig.refresh_round_snapshot(worker_id, recovered_none, %{})
    assert {_, _, {:worker_read, ^project_id}} = warm.group_search_fingerprint

    assert Enum.any?(
             warm.session_config.tool_disclosure["tools"],
             &(&1["name"] == "knowledge.search")
           )

    SystemsRuntime.put_env(:salix_agent, :wk_test_read_scopes, %{
      {tenant_id, group_id} => {:error, :unavailable}
    })

    {:ok, still_warm} = SalixAgent.RoundConfig.refresh_round_snapshot(worker_id, warm, %{})
    assert {_, _, {:worker_read, ^project_id}} = still_warm.group_search_fingerprint

    assert Enum.any?(
             still_warm.session_config.tool_disclosure["tools"],
             &(&1["name"] == "knowledge.search")
           )
  end

  test "knowledge.resolve resolves active entries, is idempotent, enforces writer auth, redacts credentials, and rejects unknown/cross-project entries",
       %{tenant_id: tenant_id, group_id: group_id, ctx: ctx} do
    recent_ms = SystemsClock.system_time(:millisecond) - 60_000

    created =
      WorkspaceKnowledge.record(
        %{
          "kind" => "project_fact",
          "subject" => "PR #99",
          "value" => "In review",
          "sources" => [%{"ref" => "feishu://imc1/oc_1/om_99", "timestamp" => recent_ms}]
        },
        ctx
      )
      |> Jason.decode!()

    entry_id = created["entry_id"]

    # Credential in note (including standalone Bearer token) is rejected.
    for bad_note <- ["api_key=secret123", "Bearer eyJhbGciOiJIUzI1NiJ9.secret.token"] do
      assert_raise RuntimeError, ~r/Credential/i, fn ->
        WorkspaceKnowledge.resolve(
          %{"entry_id" => entry_id, "reason" => "obsolete", "note" => bad_note},
          ctx
        )
      end
    end

    # Unauthorized writer is rejected under memory_writers.
    allowed_key = SalixAgent.Principal.encode!({:provider_user, "imc1_c", "u_allowed"})

    SystemsRuntime.put_env(:salix_agent, :wk_test_groups, %{
      {tenant_id, group_id} => %{
        "group_id" => group_id,
        "tenant_id" => tenant_id,
        "memory_writers" => %{"restricted" => true, "writers" => [allowed_key]}
      }
    })

    unauth_ctx =
      Map.put(
        ctx,
        :acting,
        {:person, %{"principal_ref" => %{"connect_id" => "imc1_c", "subject_id" => "u_other"}},
         "src_1"}
      )

    assert_raise RuntimeError, ~r/Memory in this workspace can be changed only/, fn ->
      WorkspaceKnowledge.resolve(%{"entry_id" => entry_id}, unauth_ctx)
    end

    # Authorized writer resolves cleanly, then repeat is idempotent.
    writer_ctx =
      Map.put(
        ctx,
        :acting,
        {:person, %{"principal_ref" => %{"connect_id" => "imc1_c", "subject_id" => "u_allowed"}},
         "src_2"}
      )

    resolved =
      WorkspaceKnowledge.resolve(
        %{"entry_id" => entry_id, "reason" => "evidenced_completion", "note" => "Merged PR #99"},
        writer_ctx
      )
      |> Jason.decode!()

    assert resolved == %{
             "entry_id" => entry_id,
             "state" => "resolved",
             "disposition" => "resolved",
             "resolved_reason" => "evidenced_completion"
           }

    again =
      WorkspaceKnowledge.resolve(%{"entry_id" => entry_id}, writer_ctx) |> Jason.decode!()

    assert again == %{
             "entry_id" => entry_id,
             "state" => "resolved",
             "disposition" => "already_resolved"
           }

    # Resolved entry no longer returned by search.
    found = WorkspaceKnowledge.search(%{"query" => "PR #99"}, writer_ctx) |> Jason.decode!()
    assert found["entries"] == []

    # Nonexistent / cross-project entry returns helpful error mentioning knowledge.search.
    assert_raise RuntimeError, ~r/knowledge\.search/, fn ->
      WorkspaceKnowledge.resolve(%{"entry_id" => "does-not-exist"}, writer_ctx)
    end
  end

  test "reclassifying PR progress removes the old decision from active recall", %{ctx: ctx} do
    pr = %{"kind" => "decision", "subject" => "PR 42", "value" => "In review"}
    old = record!(Map.put(pr, "sources", [source("review", 60_000)]), ctx)

    update = %{
      "kind" => "project_fact",
      "subject" => "PR 42",
      "value" => "Awaiting CI",
      "sources" => [source("ci", 30_000)],
      "supersedes_entry_id" => old["entry_id"]
    }

    id = record!(update, ctx)["entry_id"]
    result = WorkspaceKnowledge.search(%{}, ctx) |> Jason.decode!()
    assert [%{"entry_id" => ^id, "kind" => "project_fact"}] = result["entries"]
  end

  test "knowledge.defer moves only the next check and preserves the original evidence watermark",
       %{ctx: ctx, worker_ctx: worker, bft_agent_uuid: actor} do
    :ok = SystemsClock.manual(epoch: ~U[2026-12-20 12:00:00Z])
    on_exit(&SystemsClock.reset/0)
    now = SystemsClock.system_time(:millisecond)

    due = %{
      "kind" => "follow_up",
      "subject" => "Release approval",
      "value" => "Awaiting approval",
      "next_check_at" => now,
      "follow_up_basis" => "unconfirmed",
      "sources" => [source("request", 60_000)]
    }

    old = record!(due, ctx)["entry_id"]
    original = payload(old)
    assert original["evidence_at_ms"] == now - 60_000
    assert original["evidence_ts_explicit"] == true

    args = %{
      "entry_id" => old,
      "next_check_at" => "2026-12-20T13:00:00.900Z",
      "note" => "No reply"
    }

    assert_raise RuntimeError, fn -> WorkspaceKnowledge.defer(args, worker) end

    for invalid <- [nil, now - 1, now, now + 999, now + 90 * 86_400_000 + 1000] do
      assert_raise RuntimeError, fn ->
        WorkspaceKnowledge.defer(%{args | "next_check_at" => invalid}, ctx)
      end
    end

    assert %{"entries" => [%{"entry_id" => ^old}]} =
             WorkspaceKnowledge.search(%{"due_only" => true}, ctx) |> Jason.decode!()

    assert %{
             "disposition" => "deferred",
             "state" => "active",
             "entry_id" => id,
             "superseded_entry_id" => ^old,
             "next_check_at" => "2026-12-20T13:00:00Z"
           } = WorkspaceKnowledge.defer(args, ctx) |> Jason.decode!()

    assert id != old
    updated = payload(id)
    assert updated["entry_id"] == id
    assert updated["last_checked_by"] == actor
    assert updated["last_checked_note"] == "No reply"
    assert updated["last_checked_at"] == DateTime.to_iso8601(SystemsClock.utc_now())

    assert Map.drop(updated, ~w(last_checked_by last_checked_note last_checked_at)) ==
             Map.put(original, "entry_id", id)

    assert %{"entries" => []} =
             WorkspaceKnowledge.search(%{"due_only" => true}, ctx) |> Jason.decode!()

    assert %{"disposition" => "stale_ignored"} =
             WorkspaceKnowledge.defer(args, ctx) |> Jason.decode!()

    assert_raise RuntimeError, ~r/due follow_up/, fn ->
      WorkspaceKnowledge.defer(
        %{args | "entry_id" => id, "next_check_at" => now + 7_200_000},
        ctx
      )
    end

    change =
      Map.merge(due, %{
        "supersedes_entry_id" => id,
        "value" => "Under review",
        "next_check_at" => now + 7_200_000
      })

    for age <- [60_001, 60_000] do
      assert %{"disposition" => "stale_ignored"} =
               record!(%{change | "sources" => [source("old", age)]}, ctx)
    end

    assert %{"disposition" => "superseded", "superseded_entry_id" => ^id} =
             record!(%{change | "sources" => [source("response", 59_999)]}, ctx)
  end

  test "a due follow_up rejects pure reschedule without new evidence and supports evidenced update or resolve",
       %{ctx: ctx} do
    :ok = SystemsClock.manual(epoch: ~U[2026-12-20 12:00:00.500Z])
    on_exit(&SystemsClock.reset/0)

    due = %{
      "kind" => "follow_up",
      "subject" => "Upstream PR",
      "value" => "Check whether the PR merged",
      "next_check_at" => "2026-12-20T11:59:00Z",
      "follow_up_basis" => "reminder_confirmed",
      "sources" => [source("initial", 60_000)]
    }

    created = record!(due, ctx)
    old_id = created["entry_id"]

    # Negative regression: direct record/2 rejects pure postpone payloads
    # (missing required fields or empty sources without merge_entry_ids).
    for pure_postpone <- [
          %{"supersedes_entry_id" => old_id, "next_check_at" => "2026-12-20T14:00:00Z"},
          %{
            "kind" => "follow_up",
            "supersedes_entry_id" => old_id,
            "next_check_at" => "2026-12-20T14:00:00Z"
          },
          %{
            "kind" => "follow_up",
            "subject" => "Upstream PR",
            "value" => "Still waiting",
            "supersedes_entry_id" => old_id,
            "next_check_at" => "2026-12-20T14:00:00Z"
          },
          %{
            "kind" => "follow_up",
            "subject" => "Upstream PR",
            "value" => "Still waiting",
            "sources" => [],
            "supersedes_entry_id" => old_id,
            "next_check_at" => "2026-12-20T14:00:00Z"
          }
        ] do
      assert_raise RuntimeError, fn ->
        WorkspaceKnowledge.record(pure_postpone, ctx)
      end
    end

    # The original due follow_up remains active and un-rescheduled.
    assert %{"entries" => [%{"entry_id" => ^old_id, "next_check_at" => "2026-12-20T11:59:00Z"}]} =
             WorkspaceKnowledge.search(%{"due_only" => true}, ctx) |> Jason.decode!()

    # Positive regression 1: updating with strictly newer verified sources advances next_check_at.
    moved =
      record!(
        %{
          "kind" => "follow_up",
          "subject" => "Upstream PR",
          "value" => "Reviewer replied in Slack; waiting until 14:00Z",
          "supersedes_entry_id" => old_id,
          "next_check_at" => "2026-12-20T14:00:00.900Z",
          "follow_up_basis" => "reminder_confirmed",
          "sources" => [source("replied", 10_000)]
        },
        ctx
      )

    new_id = moved["entry_id"]
    assert new_id != old_id
    assert moved["disposition"] == "superseded"
    assert moved["superseded_entry_id"] == old_id
    assert moved["next_check_at"] == "2026-12-20T14:00:00Z"

    assert %{"entries" => []} =
             WorkspaceKnowledge.search(%{"due_only" => true}, ctx) |> Jason.decode!()

    # Positive regression 2: closing the follow_up via knowledge.resolve removes it from active recall.
    resolved =
      WorkspaceKnowledge.resolve(
        %{"entry_id" => new_id, "reason" => "evidenced_completion"},
        ctx
      )
      |> Jason.decode!()

    assert resolved["disposition"] == "resolved"

    assert %{"entries" => []} =
             WorkspaceKnowledge.search(%{"query" => "Upstream PR"}, ctx) |> Jason.decode!()
  end

  test "a Slack permalink supplies its own milliseconds and rejects a whole-second timestamp",
       %{ctx: ctx} do
    ms = div(SystemsClock.system_time(:millisecond), 1_000) * 1_000 - 60_000 + 123
    ref = "https://acme.slack.com/archives/C01ABC234/p#{ms * 1_000 + 456}"
    whole_second = ms |> DateTime.from_unix!(:millisecond) |> DateTime.truncate(:second)
    entry = %{"kind" => "decision", "subject" => "Cadence", "value" => "Weekly"}

    assert_raise RuntimeError, ~r/conflicts/, fn ->
      source = %{"ref" => ref, "timestamp" => DateTime.to_iso8601(whole_second)}
      WorkspaceKnowledge.record(Map.put(entry, "sources", [source]), ctx)
    end

    created = record!(Map.put(entry, "sources", [%{"ref" => ref}]), ctx)
    assert created["disposition"] == "created"
    assert payload(created["entry_id"])["evidence_at_ms"] == ms
  end

  test "follow_up record, window bounds, reschedule, due_only search, and follow_up_expired resolve",
       %{ctx: ctx, project_id: project_id, bft_agent_uuid: bft_agent_uuid} do
    :ok = SystemsClock.manual(epoch: ~U[2026-12-20 12:00:00.500Z])
    on_exit(&SystemsClock.reset/0)

    now_ms = SystemsClock.system_time(:millisecond)
    src_ms = now_ms - 60_000
    due_past_ms = now_ms - 60_000

    # Lower boundary at truncated whole-second precision: 11:55:00Z is 500ms before (now - 5m) -> rejected;
    # 11:55:01Z is 500ms after (now - 5m) -> accepted.
    due_boundary_min_ok_ms = DateTime.to_unix(~U[2026-12-20 11:55:01Z], :millisecond)
    due_boundary_min_trunc_bad_ms = DateTime.to_unix(~U[2026-12-20 11:55:00.900Z], :millisecond)
    future_ms = now_ms + 3_600_000
    future_boundary_max_ms = DateTime.to_unix(~U[2027-03-20 12:00:00Z], :millisecond)
    too_old_ms = now_ms - 301_000
    too_far_ms = now_ms + 90 * 86_400_000 + 1_000

    src = fn tag, ts -> [%{"ref" => "feishu://imc1/oc_1/om_fu_#{tag}", "timestamp" => ts}] end

    # Reject missing next_check_at, out-of-window (including sub-second truncation), follow_up_basis: false,
    # and follow_up fields on non-follow_up
    for bad <- [
          %{
            "kind" => "follow_up",
            "subject" => "Missing check",
            "value" => "v",
            "sources" => src.("m", src_ms)
          },
          %{
            "kind" => "follow_up",
            "subject" => "Sub-second truncated below window",
            "value" => "v",
            "next_check_at" => due_boundary_min_trunc_bad_ms,
            "sources" => src.("trunc", src_ms)
          },
          %{
            "kind" => "follow_up",
            "subject" => "Boolean basis",
            "value" => "v",
            "next_check_at" => future_ms,
            "follow_up_basis" => false,
            "sources" => src.("bool", src_ms)
          },
          %{
            "kind" => "follow_up",
            "subject" => "Too old",
            "value" => "v",
            "next_check_at" => too_old_ms,
            "sources" => src.("old", src_ms)
          },
          %{
            "kind" => "follow_up",
            "subject" => "Too far",
            "value" => "v",
            "next_check_at" => too_far_ms,
            "sources" => src.("far", src_ms)
          },
          %{
            "kind" => "project_fact",
            "subject" => "Fact with next_check",
            "value" => "v",
            "next_check_at" => future_ms,
            "sources" => src.("pf", src_ms)
          },
          %{
            "kind" => "decision",
            "subject" => "Dec with basis",
            "value" => "v",
            "follow_up_basis" => "agent_owned",
            "sources" => src.("dec", src_ms)
          }
        ] do
      assert_raise RuntimeError, fn -> WorkspaceKnowledge.record(bad, ctx) end
    end

    # Create due follow_up at lower window boundary and a slightly newer due follow_up
    fu_early =
      WorkspaceKnowledge.record(
        %{
          "kind" => "follow_up",
          "subject" => "Billing escalation",
          "value" => "Check Stripe ticket",
          "next_check_at" => due_boundary_min_ok_ms,
          "sources" => src.("e1", src_ms)
        },
        ctx
      )
      |> Jason.decode!()

    assert fu_early["disposition"] == "created"
    assert fu_early["next_check_at"] == "2026-12-20T11:55:01Z"

    fu_due =
      WorkspaceKnowledge.record(
        %{
          "kind" => "follow_up",
          "subject" => "Deploy signoff",
          "value" => "Check staging health",
          "next_check_at" =>
            due_past_ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601(),
          "follow_up_basis" => "reminder_confirmed",
          "sources" => src.("d1", src_ms)
        },
        ctx
      )
      |> Jason.decode!()

    assert fu_due["disposition"] == "created"

    # Future follow_up at upper window boundary (now + 90d)
    fu_future =
      WorkspaceKnowledge.record(
        %{
          "kind" => "follow_up",
          "subject" => "Quarterly audit",
          "value" => "Review access logs",
          "next_check_at" => future_boundary_max_ms,
          "sources" => src.("f1", src_ms)
        },
        ctx
      )
      |> Jason.decode!()

    assert fu_future["disposition"] == "created"

    # due_only: true defaults kinds to ["follow_up"], orders by next_check_at ASC, excludes future
    due_res = WorkspaceKnowledge.search(%{"due_only" => true}, ctx) |> Jason.decode!()

    assert Enum.map(due_res["entries"], & &1["entry_id"]) == [
             fu_early["entry_id"],
             fu_due["entry_id"]
           ]

    [first_due, second_due] = due_res["entries"]
    assert first_due["next_check_at"] == fu_early["next_check_at"]
    assert first_due["follow_up_basis"] == "agent_owned"
    assert second_due["follow_up_basis"] == "reminder_confirmed"

    # due_only: true with non-follow_up kinds raises
    for bad_kinds <- [["project_fact"], ["follow_up", "decision"]] do
      assert_raise RuntimeError, ~r/due_only/, fn ->
        WorkspaceKnowledge.search(%{"due_only" => true, "kinds" => bad_kinds}, ctx)
      end
    end

    # Stale reschedule (same source timestamp) returns stale_ignored, omits next_check_at, and keeps entry due
    stale_resched =
      WorkspaceKnowledge.record(
        %{
          "kind" => "follow_up",
          "subject" => "Deploy signoff",
          "value" => "Check staging health",
          "next_check_at" => future_ms,
          "supersedes_entry_id" => fu_due["entry_id"],
          "sources" => src.("d_stale", src_ms)
        },
        ctx
      )
      |> Jason.decode!()

    assert stale_resched["disposition"] == "stale_ignored"
    assert stale_resched["state"] == "ignored"
    refute Map.has_key?(stale_resched, "next_check_at")

    due_still = WorkspaceKnowledge.search(%{"due_only" => true}, ctx) |> Jason.decode!()

    assert Enum.map(due_still["entries"], & &1["entry_id"]) == [
             fu_early["entry_id"],
             fu_due["entry_id"]
           ]

    # Reschedule fu_due to future_ms with newer timestamp -> supersedes and disappears from due_only
    rescheduled =
      WorkspaceKnowledge.record(
        %{
          "kind" => "follow_up",
          "subject" => "Deploy signoff",
          "value" => "Check staging health",
          "next_check_at" => future_ms,
          "supersedes_entry_id" => fu_due["entry_id"],
          "sources" => src.("d2", src_ms + 5_000)
        },
        ctx
      )
      |> Jason.decode!()

    assert rescheduled["disposition"] == "superseded"
    assert rescheduled["superseded_entry_id"] == fu_due["entry_id"]
    assert is_binary(rescheduled["next_check_at"])

    due_after = WorkspaceKnowledge.search(%{"due_only" => true}, ctx) |> Jason.decode!()
    assert Enum.map(due_after["entries"], & &1["entry_id"]) == [fu_early["entry_id"]]

    # Resolve follow_up with reason "follow_up_expired"
    resolved =
      WorkspaceKnowledge.resolve(
        %{"entry_id" => fu_early["entry_id"], "reason" => "follow_up_expired"},
        ctx
      )
      |> Jason.decode!()

    assert resolved == %{
             "entry_id" => fu_early["entry_id"],
             "state" => "resolved",
             "disposition" => "resolved",
             "resolved_reason" => "follow_up_expired"
           }

    assert %{"entries" => []} =
             WorkspaceKnowledge.search(%{"due_only" => true}, ctx) |> Jason.decode!()

    # Resolve non-follow_up with "follow_up_expired" raises and keeps entry active
    fact =
      WorkspaceKnowledge.record(
        %{
          "kind" => "project_fact",
          "subject" => "API version",
          "value" => "v2",
          "sources" => src.("pf_res", src_ms)
        },
        ctx
      )
      |> Jason.decode!()

    assert_raise RuntimeError, ~r/Invalid workspace knowledge resolve request/, fn ->
      WorkspaceKnowledge.resolve(
        %{"entry_id" => fact["entry_id"], "reason" => "follow_up_expired"},
        ctx
      )
    end

    assert %{"entries" => [%{"entry_id" => id}]} =
             WorkspaceKnowledge.search(%{"query" => "API version"}, ctx) |> Jason.decode!()

    assert id == fact["entry_id"]

    # Oversized single multi-byte follow_up (>16 KiB) must NOT starve subsequent due follow_ups
    huge_emoji = String.duplicate("👩‍💻", 1_900)

    huge_fu =
      WorkspaceKnowledge.record(
        %{
          "kind" => "follow_up",
          "subject" => "Oversized due follow-up",
          "value" => huge_emoji,
          "next_check_at" => due_boundary_min_ok_ms,
          "sources" => src.("huge", src_ms)
        },
        ctx
      )
      |> Jason.decode!()

    small_fu =
      WorkspaceKnowledge.record(
        %{
          "kind" => "follow_up",
          "subject" => "Normal due follow-up",
          "value" => "Still visible after oversized entry",
          "next_check_at" => due_past_ms,
          "sources" => src.("small", src_ms)
        },
        ctx
      )
      |> Jason.decode!()

    raw_due_huge = WorkspaceKnowledge.search(%{"due_only" => true}, ctx)
    assert byte_size(raw_due_huge) <= 16_384
    dec_due_huge = Jason.decode!(raw_due_huge)
    assert dec_due_huge["complete"] == false

    assert [
             %{
               "entry_id" => huge_id,
               "kind" => "follow_up",
               "subject" => "Oversized due follow-up",
               "truncated" => true,
               "next_check_at" => "2026-12-20T11:55:01Z",
               "value" => trunc_val
             },
             %{
               "entry_id" => small_id,
               "kind" => "follow_up",
               "subject" => "Normal due follow-up",
               "value" => "Still visible after oversized entry"
             }
           ] = dec_due_huge["entries"]

    assert huge_id == huge_fu["entry_id"]
    assert small_id == small_fu["entry_id"]
    assert String.valid?(trunc_val) and String.ends_with?(trunc_val, "...")

    # Read-side symmetry: invalid follow_up_basis in raw DB payload is stripped on search
    Repo.query!(
      """
      INSERT INTO triage_context_entries
        (entry_id, project_id, agent_id, kind, subject_key, value_key, evidence_key, state, payload, next_check_at, inserted_at, updated_at)
      VALUES ($1, $2, $3, 'follow_up', $4, $5, $6, 'active', $7, $8, now(), now())
      """,
      [
        "bad-basis-row",
        project_id,
        bft_agent_uuid,
        Crypto.hex("bad-basis-sub"),
        Crypto.hex("bad-basis-val"),
        Crypto.hex("bad-basis-ev"),
        %{
          "subject" => "Bogus basis entry",
          "value" => "Check payload filter",
          "confidence" => "explicit",
          "knowledge_scope" => "project",
          "follow_up_basis" => "bogus_value",
          "source_refs" => ["feishu://imc1/oc_1/om_bogus"]
        },
        ~U[2026-12-20 11:59:00Z]
      ]
    )

    bogus_res =
      WorkspaceKnowledge.search(%{"query" => "Bogus basis entry"}, ctx) |> Jason.decode!()

    assert [%{"entry_id" => "bad-basis-row"} = bogus_entry] = bogus_res["entries"]
    refute Map.has_key?(bogus_entry, "follow_up_basis")
  end

  test "knowledge.search cursor pagination: >16 KiB multi-page decisions, limit truncation, frozen due_only, oversized entry, all-credential page, and validation errors",
       %{ctx: ctx, project_id: project_id, bft_agent_uuid: bft_agent_uuid} do
    ordinary_ctx = SalixAgent.PolicyDecoder.with_ordinary_defaults(ctx)
    disclosure = ToolDisclosure.materialize_static("router", :internal, ordinary_ctx)
    disclosed_ctx = Map.put(ordinary_ctx, :tool_disclosure, disclosure)

    assert {:error, err} =
             Tools.validate_tool_params(
               "knowledge.search",
               %{"cursor" => String.duplicate("a", 1_025)},
               disclosed_ctx
             )

    assert err =~ "cursor length must be <= 1024"

    # 1. >16 KiB decisions with limit: 50 -> multi-page, every page <= 16_384 B, 100% union
    val_body = String.duplicate("d", 1_000)
    t_base = ~U[2026-12-20 10:00:00.123456Z]

    expected_ids =
      for i <- 1..24 do
        id = "dec-page-#{String.pad_leading(Integer.to_string(i), 2, "0")}"

        # Share identical sub-millisecond timestamps across groups of 6 so ties cross page boundaries
        ts = DateTime.add(t_base, div(i - 1, 6), :second)

        Repo.query!(
          """
          INSERT INTO triage_context_entries
            (entry_id, project_id, agent_id, kind, subject_key, value_key, evidence_key,
             state, payload, inserted_at, updated_at)
          VALUES ($1, $2, $3, 'decision', $4, $5, $6, 'active', $7, $8, $8)
          """,
          [
            id,
            project_id,
            bft_agent_uuid,
            Crypto.hex("sub-#{id}"),
            Crypto.hex("val-#{id}"),
            Crypto.hex("ev-#{id}"),
            %{
              "subject" => "Decision #{id}",
              "value" => "#{id}: #{val_body}",
              "confidence" => "explicit",
              "knowledge_scope" => "project",
              "source_refs" => ["feishu://imc1/oc_1/om_#{id}"]
            },
            ts
          ]
        )

        id
      end

    {collected_ids, page_count} =
      Stream.unfold(:start, fn
        :done ->
          nil

        cursor ->
          args =
            %{"kinds" => ["decision"], "limit" => 50}
            |> then(&if(cursor == :start, do: &1, else: Map.put(&1, "cursor", cursor)))

          assert :ok = Tools.validate_tool_params("knowledge.search", args, disclosed_ctx)
          raw = WorkspaceKnowledge.search(args, disclosed_ctx)
          assert byte_size(raw) <= 16_384
          page = Jason.decode!(raw)

          if page["complete"] do
            refute Map.has_key?(page, "next_cursor")
            {Enum.map(page["entries"], & &1["entry_id"]), :done}
          else
            assert is_binary(page["next_cursor"]) and page["next_cursor"] != ""
            {Enum.map(page["entries"], & &1["entry_id"]), page["next_cursor"]}
          end
      end)
      |> Enum.reduce({[], 0}, fn ids, {acc, n} -> {acc ++ ids, n + 1} end)

    assert page_count >= 2
    assert length(collected_ids) == 24
    assert Enum.sort(collected_ids) == Enum.sort(expected_ids)

    # 2. Limit truncation pagination (limit: 3 over 7 entries)
    Repo.query!("TRUNCATE triage_context_entries")

    limit_ids =
      for i <- 1..7 do
        id = "lim-#{i}"
        ts = DateTime.add(t_base, i, :second)

        Repo.query!(
          """
          INSERT INTO triage_context_entries
            (entry_id, project_id, agent_id, kind, subject_key, value_key, evidence_key,
             state, payload, inserted_at, updated_at)
          VALUES ($1, $2, $3, 'project_fact', $4, $5, $6, 'active', $7, $8, $8)
          """,
          [
            id,
            project_id,
            bft_agent_uuid,
            Crypto.hex("sub-#{id}"),
            Crypto.hex("val-#{id}"),
            Crypto.hex("ev-#{id}"),
            %{
              "subject" => "Fact #{i}",
              "value" => "Short value #{i}",
              "confidence" => "explicit",
              "knowledge_scope" => "project",
              "source_refs" => ["feishu://imc1/oc_1/om_lim_#{i}"]
            },
            ts
          ]
        )

        id
      end

    p1 =
      WorkspaceKnowledge.search(%{"kinds" => ["project_fact"], "limit" => 3}, disclosed_ctx)
      |> Jason.decode!()

    assert p1["complete"] == false
    assert is_binary(p1["next_cursor"])
    assert length(p1["entries"]) == 3

    p2 =
      WorkspaceKnowledge.search(
        %{"kinds" => ["project_fact"], "limit" => 3, "cursor" => p1["next_cursor"]},
        disclosed_ctx
      )
      |> Jason.decode!()

    assert p2["complete"] == false
    assert is_binary(p2["next_cursor"])
    assert length(p2["entries"]) == 3

    p3 =
      WorkspaceKnowledge.search(
        %{"kinds" => ["project_fact"], "limit" => 3, "cursor" => p2["next_cursor"]},
        disclosed_ctx
      )
      |> Jason.decode!()

    assert p3["complete"] == true
    refute Map.has_key?(p3, "next_cursor")
    assert length(p3["entries"]) == 1

    all_lim = Enum.map(p1["entries"] ++ p2["entries"] ++ p3["entries"], & &1["entry_id"])
    assert all_lim == Enum.reverse(limit_ids)

    # Query mode never emits next_cursor even when truncated by limit
    q_res =
      WorkspaceKnowledge.search(%{"query" => "Short value", "limit" => 2}, disclosed_ctx)
      |> Jason.decode!()

    assert q_res["complete"] == false
    refute Map.has_key?(q_res, "next_cursor")

    # 3. due_only: true freezes due_before across pages under advancing clock
    Repo.query!("TRUNCATE triage_context_entries")
    :ok = SystemsClock.manual(epoch: ~U[2026-12-20 12:00:00.500Z])
    on_exit(&SystemsClock.reset/0)
    now = SystemsClock.utc_now()

    for {id, offset_sec} <- [{"due-1", -120}, {"due-2", -60}, {"due-3", -30}, {"due-late", 10}] do
      due_at = DateTime.add(now, offset_sec, :second)

      Repo.query!(
        """
        INSERT INTO triage_context_entries
          (entry_id, project_id, agent_id, kind, subject_key, value_key, evidence_key,
           state, payload, next_check_at, inserted_at, updated_at)
        VALUES ($1, $2, $3, 'follow_up', $4, $5, $6, 'active', $7, $8, $9, $9)
        """,
        [
          id,
          project_id,
          bft_agent_uuid,
          Crypto.hex("sub-#{id}"),
          Crypto.hex("val-#{id}"),
          Crypto.hex("ev-#{id}"),
          %{
            "subject" => "Follow up #{id}",
            "value" => "Check #{id}",
            "confidence" => "explicit",
            "knowledge_scope" => "project",
            "source_refs" => ["feishu://imc1/oc_1/om_#{id}"]
          },
          due_at,
          now
        ]
      )
    end

    due_p1 =
      WorkspaceKnowledge.search(%{"due_only" => true, "limit" => 2}, disclosed_ctx)
      |> Jason.decode!()

    assert due_p1["complete"] == false
    assert Enum.map(due_p1["entries"], & &1["entry_id"]) == ["due-1", "due-2"]
    assert is_binary(due_p1["next_cursor"])

    # Advance clock past due-late (+10s): old cursor excludes due-late, fresh search includes it
    SystemsClock.advance(11_000)

    due_p2 =
      WorkspaceKnowledge.search(
        %{"due_only" => true, "limit" => 2, "cursor" => due_p1["next_cursor"]},
        disclosed_ctx
      )
      |> Jason.decode!()

    assert due_p2["complete"] == true
    refute Map.has_key?(due_p2, "next_cursor")
    assert Enum.map(due_p2["entries"], & &1["entry_id"]) == ["due-3"]

    fresh_due =
      WorkspaceKnowledge.search(%{"due_only" => true, "limit" => 10}, disclosed_ctx)
      |> Jason.decode!()

    assert Enum.map(fresh_due["entries"], & &1["entry_id"]) == [
             "due-1",
             "due-2",
             "due-3",
             "due-late"
           ]

    # Forged due_only cursors with db > now or t > db must be rejected
    encoded_due_id = Base.url_encode64("due-1", padding: false)

    forged_future_db =
      %{
        "v" => 1,
        "m" => "due",
        "k" => ["follow_up"],
        "t" => DateTime.to_iso8601(now),
        "id" => encoded_due_id,
        "db" => DateTime.to_iso8601(DateTime.add(SystemsClock.utc_now(), 60, :second))
      }
      |> Jason.encode!()
      |> Base.url_encode64(padding: false)

    forged_t_after_db =
      %{
        "v" => 1,
        "m" => "due",
        "k" => ["follow_up"],
        "t" => DateTime.to_iso8601(now),
        "id" => encoded_due_id,
        "db" => DateTime.to_iso8601(DateTime.add(now, -60, :second))
      }
      |> Jason.encode!()
      |> Base.url_encode64(padding: false)

    for forged <- [forged_future_db, forged_t_after_db] do
      assert_raise RuntimeError, ~r/invalid 'cursor'/i, fn ->
        WorkspaceKnowledge.search(%{"due_only" => true, "cursor" => forged}, disclosed_ctx)
      end
    end

    SystemsClock.reset()

    # 4. Oversized single entry (>16 KiB via value + source_refs) still advances without stalling
    Repo.query!("TRUNCATE triage_context_entries")

    huge_refs =
      for i <- 1..40, do: "https://example.test/refs/#{i}/" <> String.duplicate("r", 450)

    Repo.query!(
      """
      INSERT INTO triage_context_entries
        (entry_id, project_id, agent_id, kind, subject_key, value_key, evidence_key,
         state, payload, inserted_at, updated_at)
      VALUES ($1, $2, $3, 'decision', $4, $5, $6, 'active', $7, $8, $8)
      """,
      [
        "huge-entry",
        project_id,
        bft_agent_uuid,
        Crypto.hex("sub-huge"),
        Crypto.hex("val-huge"),
        Crypto.hex("ev-huge"),
        %{
          "subject" => "Huge entry",
          "value" => String.duplicate("x", 18_000),
          "confidence" => "explicit",
          "knowledge_scope" => "project",
          "source_refs" => huge_refs
        },
        DateTime.add(t_base, 10, :second)
      ]
    )

    Repo.query!(
      """
      INSERT INTO triage_context_entries
        (entry_id, project_id, agent_id, kind, subject_key, value_key, evidence_key,
         state, payload, inserted_at, updated_at)
      VALUES ($1, $2, $3, 'decision', $4, $5, $6, 'active', $7, $8, $8)
      """,
      [
        "after-huge",
        project_id,
        bft_agent_uuid,
        Crypto.hex("sub-after-huge"),
        Crypto.hex("val-after-huge"),
        Crypto.hex("ev-after-huge"),
        %{
          "subject" => "Normal after huge",
          "value" => "Visible on next page",
          "confidence" => "explicit",
          "knowledge_scope" => "project",
          "source_refs" => ["feishu://imc1/oc_1/om_after_huge"]
        },
        DateTime.add(t_base, 5, :second)
      ]
    )

    raw_huge_p1 =
      WorkspaceKnowledge.search(%{"kinds" => ["decision"], "limit" => 1}, disclosed_ctx)

    assert byte_size(raw_huge_p1) <= 16_384
    huge_p1 = Jason.decode!(raw_huge_p1)
    assert [%{"entry_id" => "huge-entry", "truncated" => true}] = huge_p1["entries"]
    assert huge_p1["complete"] == false
    assert is_binary(huge_p1["next_cursor"])

    huge_p2 =
      WorkspaceKnowledge.search(
        %{"kinds" => ["decision"], "limit" => 1, "cursor" => huge_p1["next_cursor"]},
        disclosed_ctx
      )
      |> Jason.decode!()

    assert [%{"entry_id" => "after-huge"}] = huge_p2["entries"]
    assert huge_p2["complete"] == true
    refute Map.has_key?(huge_p2, "next_cursor")

    # 5. All-credential page still advances cursor past redacted rows
    Repo.query!("TRUNCATE triage_context_entries")

    for {id, sec, value} <- [
          {"cred-1", 30, "api_key=secret111"},
          {"cred-2", 20, "api_key=secret222"},
          {"clean-1", 10, "Clean surviving decision"}
        ] do
      Repo.query!(
        """
        INSERT INTO triage_context_entries
          (entry_id, project_id, agent_id, kind, subject_key, value_key, evidence_key,
           state, payload, inserted_at, updated_at)
        VALUES ($1, $2, $3, 'decision', $4, $5, $6, 'active', $7, $8, $8)
        """,
        [
          id,
          project_id,
          bft_agent_uuid,
          Crypto.hex("sub-#{id}"),
          Crypto.hex("val-#{id}"),
          Crypto.hex("ev-#{id}"),
          %{
            "subject" => "Row #{id}",
            "value" => value,
            "confidence" => "explicit",
            "knowledge_scope" => "project",
            "source_refs" => ["feishu://imc1/oc_1/om_#{id}"]
          },
          DateTime.add(t_base, sec, :second)
        ]
      )
    end

    cred_p1 =
      WorkspaceKnowledge.search(%{"kinds" => ["decision"], "limit" => 2}, disclosed_ctx)
      |> Jason.decode!()

    assert cred_p1["entries"] == []
    assert cred_p1["count"] == 0
    assert cred_p1["complete"] == false
    assert is_binary(cred_p1["next_cursor"])

    cred_p2 =
      WorkspaceKnowledge.search(
        %{"kinds" => ["decision"], "limit" => 2, "cursor" => cred_p1["next_cursor"]},
        disclosed_ctx
      )
      |> Jason.decode!()

    assert [%{"entry_id" => "clean-1"}] = cred_p2["entries"]
    assert cred_p2["complete"] == true
    refute Map.has_key?(cred_p2, "next_cursor")

    # 6. Error cases: cursor + query, mismatched kinds/due_only, tampered cursor
    sample_cursor = cred_p1["next_cursor"]

    assert_raise RuntimeError, ~r/cursor.*query/i, fn ->
      WorkspaceKnowledge.search(
        %{"query" => "Clean", "cursor" => sample_cursor},
        disclosed_ctx
      )
    end

    assert_raise RuntimeError, ~r/invalid 'cursor'/i, fn ->
      WorkspaceKnowledge.search(
        %{"kinds" => ["project_fact"], "cursor" => sample_cursor},
        disclosed_ctx
      )
    end

    assert_raise RuntimeError, ~r/invalid 'cursor'/i, fn ->
      WorkspaceKnowledge.search(
        %{"due_only" => true, "cursor" => sample_cursor},
        disclosed_ctx
      )
    end

    bad_version =
      %{
        "v" => 2,
        "m" => "recent",
        "k" => ["decision"],
        "t" => DateTime.to_iso8601(t_base),
        "id" => Base.url_encode64("x", padding: false)
      }
      |> Jason.encode!()
      |> Base.url_encode64(padding: false)

    nul_cursor =
      %{
        "v" => 1,
        "m" => "recent",
        "k" => ["decision"],
        "t" => DateTime.to_iso8601(t_base),
        "id" => Base.url_encode64("bad\0id", padding: false)
      }
      |> Jason.encode!()
      |> Base.url_encode64(padding: false)

    bad_id_b64_cursor =
      %{
        "v" => 1,
        "m" => "recent",
        "k" => ["decision"],
        "t" => DateTime.to_iso8601(t_base),
        "id" => "not-valid-base64!!!"
      }
      |> Jason.encode!()
      |> Base.url_encode64(padding: false)

    non_utf8_id_cursor =
      %{
        "v" => 1,
        "m" => "recent",
        "k" => ["decision"],
        "t" => DateTime.to_iso8601(t_base),
        "id" => Base.url_encode64(<<0xFF, 0xFE>>, padding: false)
      }
      |> Jason.encode!()
      |> Base.url_encode64(padding: false)

    for tampered <- [
          "not-base64!!!",
          bad_version,
          nul_cursor,
          bad_id_b64_cursor,
          non_utf8_id_cursor,
          Base.url_encode64("{}", padding: false)
        ] do
      assert_raise RuntimeError, ~r/invalid 'cursor'/i, fn ->
        WorkspaceKnowledge.search(
          %{"kinds" => ["decision"], "cursor" => tampered},
          disclosed_ctx
        )
      end
    end

    # 7. Extreme IDs: 256-byte quote-heavy, 256-byte control-char + oversized entry, and leading-space ID
    Repo.query!("TRUNCATE triage_context_entries")
    quote_id = String.duplicate("\"", 256)
    ctrl_id = "a" <> String.duplicate(<<1>>, 254) <> "b"
    space_id = " leading-space-id"

    for {id, sec, val} <- [
          {quote_id, 40, "Roundtrip check"},
          {ctrl_id, 30, String.duplicate("c", 18_000)},
          {space_id, 20, "Leading space ID value"},
          {"after-extremes", 10, "Final surviving entry"}
        ] do
      Repo.query!(
        """
        INSERT INTO triage_context_entries
          (entry_id, project_id, agent_id, kind, subject_key, value_key, evidence_key,
           state, payload, inserted_at, updated_at)
        VALUES ($1, $2, $3, 'decision', $4, $5, $6, 'active', $7, $8, $8)
        """,
        [
          id,
          project_id,
          bft_agent_uuid,
          Crypto.hex("sub-#{id}"),
          Crypto.hex("val-#{id}"),
          Crypto.hex("ev-#{id}"),
          %{
            "subject" => "Extreme ID test",
            "value" => val,
            "confidence" => "explicit",
            "knowledge_scope" => "project",
            "source_refs" => ["feishu://imc1/oc_1/om_q"]
          },
          DateTime.add(t_base, sec, :second)
        ]
      )
    end

    extreme_ids =
      Stream.unfold(:start, fn
        :done ->
          nil

        cursor ->
          args =
            %{"kinds" => ["decision"], "limit" => 1}
            |> then(&if(cursor == :start, do: &1, else: Map.put(&1, "cursor", cursor)))

          assert :ok = Tools.validate_tool_params("knowledge.search", args, disclosed_ctx)
          raw = WorkspaceKnowledge.search(args, disclosed_ctx)
          assert byte_size(raw) <= 16_384
          page = Jason.decode!(raw)

          if page["complete"] do
            refute Map.has_key?(page, "next_cursor")
            {Enum.map(page["entries"], & &1["entry_id"]), :done}
          else
            assert is_binary(page["next_cursor"]) and byte_size(page["next_cursor"]) <= 1_024
            {Enum.map(page["entries"], & &1["entry_id"]), page["next_cursor"]}
          end
      end)
      |> Enum.concat()

    assert extreme_ids == [quote_id, ctrl_id, space_id, "after-extremes"]
  end

  test "follow_up supersede preserves verified anchors across 3 rounds, due_only wakeup, watermark enforcement, and cross-batch replay",
       %{ctx: ctx, project_id: project_id, bft_agent_uuid: bft_agent_uuid} do
    :ok = SystemsClock.manual(epoch: ~U[2027-01-01 18:00:00Z])
    on_exit(&SystemsClock.reset/0)

    t0_ms = SystemsClock.system_time(:millisecond) - 300_000
    t0_us = t0_ms * 1_000

    slack_permalink =
      "https://acme.slack.com/archives/C01ENG001/p#{t0_us}?thread_ts=#{div(t0_ms, 1_000)}.000000"

    internal_patch = "internal:cnv1_1/msg1_patch"
    ci_run_1 = "https://ci.example.test/runs/101"
    ci_run_2 = "https://ci.example.test/runs/102"

    # T0: Create follow_up with Slack thread permalink + internal patch delivery ref
    t0 =
      record!(
        %{
          "kind" => "follow_up",
          "subject" => "PR #42 CI checks",
          "value" => "Waiting on first CI run",
          "next_check_at" => SystemsClock.system_time(:millisecond) + 3_600_000,
          "sources" => [
            %{"ref" => slack_permalink},
            %{"ref" => internal_patch, "timestamp" => t0_ms + 1_000}
          ]
        },
        ctx
      )

    assert t0["disposition"] == "created"
    t0_id = t0["entry_id"]

    # T1: Supersede follow_up with CI run 1 and updated next_check_at
    t1_ms = t0_ms + 60_000

    t1 =
      record!(
        %{
          "kind" => "follow_up",
          "subject" => "PR #42 CI checks",
          "value" => "CI run 101 in progress",
          "next_check_at" => SystemsClock.system_time(:millisecond) + 7_200_000,
          "supersedes_entry_id" => t0_id,
          "sources" => [%{"ref" => ci_run_1, "timestamp" => t1_ms}]
        },
        ctx
      )

    assert t1["disposition"] == "superseded"
    assert t1["superseded_entry_id"] == t0_id
    t1_id = t1["entry_id"]

    # T2: Supersede again while adjusting subject, adding CI run 2
    t2_ms = t0_ms + 120_000
    t2_next_ms = SystemsClock.system_time(:millisecond) + 10_800_000

    t2_args = %{
      "kind" => "follow_up",
      "subject" => "PR #42 CI checks (retry)",
      "value" => "CI run 102 queued",
      "next_check_at" => t2_next_ms,
      "supersedes_entry_id" => t1_id,
      "sources" => [%{"ref" => ci_run_2, "timestamp" => t2_ms}]
    }

    t2 = record!(t2_args, ctx)
    assert t2["disposition"] == "superseded"
    assert t2["superseded_entry_id"] == t1_id
    t2_id = t2["entry_id"]

    # Advance clock past T2 next_check_at and wake up via due_only search
    SystemsClock.advance(10_805_000)

    due = WorkspaceKnowledge.search(%{"due_only" => true}, ctx) |> Jason.decode!()

    assert [
             %{
               "entry_id" => ^t2_id,
               "kind" => "follow_up",
               "subject" => "PR #42 CI checks (retry)",
               "source_refs" => due_refs
             }
           ] = due["entries"]

    assert Enum.sort(due_refs) ==
             Enum.sort([slack_permalink, internal_patch, ci_run_1, ci_run_2])

    # Monotonic watermark is at T2: same-ms and older supersedes are rejected as stale_ignored
    for stale_ts <- [t2_ms, t2_ms - 1_000] do
      stale =
        record!(
          %{
            "kind" => "follow_up",
            "subject" => "PR #42 CI checks (retry)",
            "value" => "Stale retry #{stale_ts}",
            "next_check_at" => SystemsClock.system_time(:millisecond) + 3_600_000,
            "supersedes_entry_id" => t2_id,
            "sources" => [
              %{
                "ref" => "https://ci.example.test/runs/stale-#{stale_ts}",
                "timestamp" => stale_ts
              }
            ]
          },
          ctx
        )

      assert stale["disposition"] == "stale_ignored"
      assert stale["state"] == "ignored"
    end

    # Exact replay of T2 across a different batch_id stays idempotent duplicate
    t2_iso =
      t2_next_ms
      |> div(1_000)
      |> Kernel.*(1_000)
      |> DateTime.from_unix!(:millisecond)
      |> DateTime.truncate(:second)
      |> DateTime.to_iso8601()

    assert {:ok,
            %{
              "entries" => [
                %{"entry_id" => ^t2_id, "state" => "active", "disposition" => "duplicate"}
              ]
            }} =
             TriageProductRuntime.record_group_triage_context(
               project_id,
               bft_agent_uuid,
               "replay-other-batch-id",
               [
                 %{
                   "kind" => "follow_up",
                   "subject" => "PR #42 CI checks (retry)",
                   "value" => "CI run 102 queued",
                   "confidence" => "explicit",
                   "next_check_at" => t2_iso,
                   "follow_up_basis" => "agent_owned",
                   "supersedes_entry_id" => t1_id,
                   "source_refs" => [ci_run_2],
                   "source_attribution" => [
                     %{
                       "source_ref" => ci_run_2,
                       "actor_id" => "router:" <> ctx.agent_id,
                       "message_ts" =>
                         t2_ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601(),
                       "ts_verified" => true
                     }
                   ]
                 }
               ]
             )
  end

  test "follow_up long-horizon supersede caps source_refs at 20 while preserving Tier 0/1 anchors and newest CI URLs",
       %{ctx: ctx} do
    :ok = SystemsClock.manual(epoch: ~U[2027-01-01 18:00:00Z])
    on_exit(&SystemsClock.reset/0)

    t0_ms = SystemsClock.system_time(:millisecond) - 600_000
    t0_us = t0_ms * 1_000
    slack_permalink = "https://acme.slack.com/archives/C01ENG001/p#{t0_us}"
    internal_patch = "internal:cnv1_1/msg1_patch"

    initial =
      record!(
        %{
          "kind" => "follow_up",
          "subject" => "Long-running CI rollout",
          "value" => "Round 0",
          "next_check_at" => SystemsClock.system_time(:millisecond) + 3_600_000,
          "sources" => [
            %{"ref" => slack_permalink},
            %{"ref" => internal_patch, "timestamp" => t0_ms + 1_000}
          ]
        },
        ctx
      )

    assert initial["disposition"] == "created"

    final_id =
      Enum.reduce(1..22, initial["entry_id"], fn round, prev_id ->
        res =
          record!(
            %{
              "kind" => "follow_up",
              "subject" => "Long-running CI rollout",
              "value" => "Round #{round}",
              "next_check_at" => SystemsClock.system_time(:millisecond) + (round + 1) * 3_600_000,
              "supersedes_entry_id" => prev_id,
              "sources" => [
                %{
                  "ref" => "https://ci.example.test/runs/#{round}",
                  "timestamp" => t0_ms + (round + 1) * 1_000
                }
              ]
            },
            ctx
          )

        assert res["disposition"] == "superseded"
        assert res["superseded_entry_id"] == prev_id
        res["entry_id"]
      end)

    found =
      WorkspaceKnowledge.search(%{"kinds" => ["follow_up"]}, ctx) |> Jason.decode!()

    assert [%{"entry_id" => ^final_id, "source_refs" => final_refs}] = found["entries"]
    assert length(final_refs) == 20
    assert slack_permalink in final_refs
    assert internal_patch in final_refs

    for kept_round <- 5..22 do
      assert "https://ci.example.test/runs/#{kept_round}" in final_refs
    end

    for evicted_round <- 1..4 do
      refute "https://ci.example.test/runs/#{evicted_round}" in final_refs
    end

    stored = payload(final_id)
    assert length(stored["source_attribution"]) == 20
  end

  test "B1: sealed preset_reflection loop worker discloses and executes knowledge writes while rejecting ordinary, mixed, truncated, and restricted contexts",
       %{
         tenant_id: tenant_id,
         group_id: group_id,
         worker_id: worker_id,
         worker_ctx: worker_ctx,
         bft_agent_uuid: bft_agent_uuid
       } do
    sealed_origin = %{
      "provider" => "loop",
      "preset_reflection" => true,
      "loop_id" => "lop_b1_1"
    }

    sealed_ctx =
      worker_ctx
      |> Map.put(:trusted_origins, [sealed_origin])
      |> SalixAgent.PolicyDecoder.with_ordinary_defaults()

    # 1. Sealed preset_reflection + provider: "loop" worker discloses all 4 knowledge tools at manual.
    sealed_disc = ToolDisclosure.materialize_static("worker", :internal, sealed_ctx)

    sealed_knowledge =
      sealed_disc["tools"]
      |> Enum.filter(&String.starts_with?(&1["name"], "knowledge."))
      |> Map.new(&{&1["name"], &1["prompt_visibility"]})

    assert sealed_knowledge == %{
             "knowledge.defer" => "manual",
             "knowledge.record" => "manual",
             "knowledge.resolve" => "manual",
             "knowledge.search" => "manual"
           }

    # 2. Sealed reflection worker can record, defer, and resolve; attribution stamps reflection:<worker_id>
    # and persists under the group's bft router agent UUID.
    now_ms = SystemsClock.system_time(:millisecond)
    src = source("b1_sealed", 60_000)

    recorded =
      record!(
        %{
          "kind" => "follow_up",
          "subject" => "PR #42 merge readiness",
          "value" => "Waiting for final CI pass",
          "next_check_at" => now_ms - 10_000,
          "sources" => [src]
        },
        sealed_ctx
      )

    assert recorded["disposition"] == "created"
    entry_id = recorded["entry_id"]

    %{rows: [[stored_agent_id, stored_payload]]} =
      Repo.query!(
        "SELECT agent_id, payload FROM triage_context_entries WHERE entry_id = $1",
        [entry_id]
      )

    assert stored_agent_id == bft_agent_uuid

    assert Enum.any?(
             stored_payload["source_attribution"],
             &(&1["actor_id"] == "reflection:" <> worker_id)
           )

    deferred =
      WorkspaceKnowledge.defer(
        %{
          "entry_id" => entry_id,
          "next_check_at" => now_ms + 7_200_000,
          "note" => "No CI update yet"
        },
        sealed_ctx
      )
      |> Jason.decode!()

    assert deferred["disposition"] == "deferred"
    assert deferred["superseded_entry_id"] == entry_id
    deferred_id = deferred["entry_id"]

    resolved =
      WorkspaceKnowledge.resolve(
        %{"entry_id" => deferred_id, "reason" => "evidenced_completion", "note" => "Merged"},
        sealed_ctx
      )
      |> Jason.decode!()

    assert resolved["entry_id"] == deferred_id
    assert resolved["state"] == "resolved"

    # 3. Negative contexts: ordinary worker, missing provider=="loop", mixed internal origin,
    # truncated source batch, and restricted policy must all hide write tools and reject writes.
    bad_contexts = [
      SalixAgent.PolicyDecoder.with_ordinary_defaults(worker_ctx),
      Map.put(sealed_ctx, :trusted_origins, [%{"preset_reflection" => true}]),
      Map.put(sealed_ctx, :trusted_origins, [
        sealed_origin,
        %{"provider" => "internal", "conversation_id" => "cnv1_other"}
      ]),
      Map.put(sealed_ctx, :source_message_ids_truncated, true),
      Map.put(sealed_ctx, :guest_policy, :restricted)
    ]

    for bad_ctx <- bad_contexts do
      bad_disc = ToolDisclosure.materialize_static("worker", :internal, bad_ctx)
      bad_names = Enum.map(bad_disc["tools"], & &1["name"])
      refute "knowledge.record" in bad_names
      refute "knowledge.defer" in bad_names
      refute "knowledge.resolve" in bad_names

      assert_raise RuntimeError, ~r/not available/, fn ->
        WorkspaceKnowledge.record(
          %{
            "kind" => "project_fact",
            "subject" => "Blocked fact",
            "value" => "Should not persist",
            "sources" => [source("b1_blocked", 30_000)]
          },
          bad_ctx
        )
      end

      assert_raise RuntimeError, ~r/not available/, fn ->
        WorkspaceKnowledge.defer(
          %{"entry_id" => entry_id, "next_check_at" => now_ms + 3_600_000},
          bad_ctx
        )
      end

      assert_raise RuntimeError, ~r/not available/, fn ->
        WorkspaceKnowledge.resolve(%{"entry_id" => entry_id}, bad_ctx)
      end
    end

    # 4. Restricted memory_writers group fails closed even for a sealed preset_reflection worker.
    SystemsRuntime.put_env(:salix_agent, :wk_test_groups, %{
      {tenant_id, group_id} => %{
        "group_id" => group_id,
        "tenant_id" => tenant_id,
        "memory_writers" => %{"restricted" => true, "writers" => ["user:usr_admin_only"]}
      }
    })

    assert_raise RuntimeError, ~r/Memory in this workspace can be changed only/, fn ->
      WorkspaceKnowledge.record(
        %{
          "kind" => "project_fact",
          "subject" => "Restricted memory group",
          "value" => "Blocked by memory_writers",
          "sources" => [source("b1_mem_restricted", 30_000)]
        },
        sealed_ctx
      )
    end
  end

  defp record!(args, ctx), do: args |> WorkspaceKnowledge.record(ctx) |> Jason.decode!()

  defp source(tag, age_ms) do
    %{
      "ref" => "feishu://imc1/oc_1/om_#{tag}",
      "timestamp" => SystemsClock.system_time(:millisecond) - age_ms
    }
  end

  defp payload(entry_id) do
    %{rows: [[payload]]} =
      Repo.query!("SELECT payload FROM triage_context_entries WHERE entry_id = $1", [entry_id])

    payload
  end
end
