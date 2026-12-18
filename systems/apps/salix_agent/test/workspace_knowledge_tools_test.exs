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
        %{{^tenant_id, ^group_id, ^agent_id} => result} -> result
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
    project_id = "proj-wk-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    bft_agent_uuid = "bft-agent-uuid-#{SystemsRuntime.Proc.unique_integer([:positive])}"

    SystemsRuntime.put_env(:salix_agent, :workspace_knowledge_scope, StubScope)
    SystemsRuntime.put_env(:salix_agent, :group_context_mod, StubGroupContext)
    SystemsRuntime.delete_env(:salix_agent, :wk_test_notify_pid)

    SystemsRuntime.put_env(:salix_agent, :wk_test_scopes, %{
      {tenant_id, group_id, router_id} =>
        {:ok, %{project_id: project_id, agent_id: bft_agent_uuid}}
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
      project_id: project_id,
      bft_agent_uuid: bft_agent_uuid,
      ctx: %{agent_id: router_id, tenant_id: tenant_id, group_id: group_id, role: "router"}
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

    # Stored row uses bft_agent_uuid, never agt1_...
    %{rows: [[stored_agent_id, payload]]} =
      Repo.query!("SELECT agent_id, payload FROM triage_context_entries WHERE entry_id = $1", [
        created["entry_id"]
      ])

    assert stored_agent_id == bft_agent_uuid
    assert payload["evidence_at_ms"] == base_ms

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
    assert Enum.any?(found["entries"], &(&1["value"] == "Ship every Thursday"))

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

  test "ToolDisclosure gates knowledge.* to active CFT Router (@manual) and RoundConfig fingerprint invalidates on project rebinding",
       %{
         tenant_id: tenant_id,
         group_id: group_id,
         router_id: router_id,
         project_id: project_id,
         bft_agent_uuid: bft_agent_uuid
       } do
    cft_router_ctx = %{agent_id: router_id, tenant_id: tenant_id, group_id: group_id}
    router_disc = ToolDisclosure.materialize_static("router", :internal, cft_router_ctx)

    knowledge_tools =
      Enum.filter(router_disc["tools"], &String.starts_with?(&1["name"], "knowledge."))

    assert Enum.map(knowledge_tools, & &1["name"]) |> Enum.sort() == [
             "knowledge.record",
             "knowledge.search"
           ]

    assert Enum.all?(knowledge_tools, &(&1["prompt_visibility"] == "manual"))

    # Hidden for Worker, non-CFT Router, Guest Router, Collaboration Worker, Privacy Worker
    other_group = Ids.new_group_id(tenant_id)
    other_router = Ids.new_agent_id(other_group)

    for {role, ctx} <- [
          {"worker", cft_router_ctx},
          {"router", %{agent_id: other_router, tenant_id: tenant_id, group_id: other_group}},
          {"router", Map.put(cft_router_ctx, :guest_policy, :restricted)},
          {"worker", Map.put(cft_router_ctx, :collaboration_policy, :restricted)},
          {"worker", Map.put(cft_router_ctx, :privacy_cft_policy, :internal)}
        ] do
      disc = ToolDisclosure.materialize_static(role, :internal, ctx)
      refute Enum.any?(disc["tools"], &String.starts_with?(&1["name"], "knowledge."))
    end

    # disclosure_fingerprint makes 0 scope lookups for non-router roles
    SystemsRuntime.put_env(:salix_agent, :wk_test_notify_pid, self())

    assert :none ==
             WorkspaceKnowledge.disclosure_fingerprint("worker", tenant_id, group_id, router_id)

    refute_received {:scope_lookup, _, _, _}

    # Project rebinding changes disclosure_fingerprint
    fp_a = WorkspaceKnowledge.disclosure_fingerprint("router", tenant_id, group_id, router_id)
    assert fp_a == {project_id, bft_agent_uuid}
    assert_received {:scope_lookup, ^tenant_id, ^group_id, ^router_id}

    SystemsRuntime.put_env(:salix_agent, :wk_test_scopes, %{
      {tenant_id, group_id, router_id} =>
        {:ok, %{project_id: "project-B", agent_id: bft_agent_uuid}}
    })

    fp_b = WorkspaceKnowledge.disclosure_fingerprint("router", tenant_id, group_id, router_id)
    assert fp_b == {"project-B", bft_agent_uuid}
    assert_received {:scope_lookup, ^tenant_id, ^group_id, ^router_id}
    refute fp_a == fp_b

    # Within a single ReadScope, repeated scope lookups memoize to 1 call
    SalixStore.ReadScope.run(fn ->
      assert {"project-B", ^bft_agent_uuid} =
               WorkspaceKnowledge.disclosure_fingerprint("router", tenant_id, group_id, router_id)

      assert_received {:scope_lookup, ^tenant_id, ^group_id, ^router_id}

      assert WorkspaceKnowledge.available?(cft_router_ctx)
      refute_received {:scope_lookup, _, _, _}
    end)

    # Verify Tools.registry() + Schemas contract stays valid for knowledge.*
    for name <- ~w(knowledge.search knowledge.record) do
      entry = Tools.find_entry(name)
      assert entry != nil
      assert is_map(Tools.entry_schema(entry))
    end
  end
end
