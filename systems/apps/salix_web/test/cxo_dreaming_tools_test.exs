defmodule SalixWeb.CxoDreamingToolsTest do
  @moduledoc """
  The `"cxo"` Group's Dreaming tools (`SalixAgent.Tools.CxoDreaming`) and a
  distillation Task's CXO global reads (`SalixAgent.Tools.CxoTaskSearch`):

    * only a `"cxo"` Group carries and runs `dreaming.*`; a `"standard"` or
      `"privacy"` Group neither sees nor runs them;
    * `evidence_refs` holds opaque ids and times only;
    * a supervisor's turn goes to CFT with the supervisors who asked, and a
      Dreaming Worker's turn with its sealed Task conversation, never an
      argument;
    * the Dreaming Worker lists and reads as its run allows, without a
      supervisor; the Router woken by that Task gets no run authority.

  CFT's side (`SalixAgent.Ports.CxoDreaming`) is scripted here; it is tested
  end to end in `bridge_for_teams_web`.
  """
  use SystemsClock.Case, async: false

  alias Salix.Control.Groups
  alias SalixAgent.ToolDisclosure
  alias SalixAgent.Tools.{CxoDreaming, CxoTaskSearch}
  alias SalixStore.Ids

  @supervisor "provider_user|imc_cxo|U_CEO"
  @run "cnv1_1000000000000000077"

  @env_keys [
    {:salix_store, :s3_backend},
    {:salix_agent, :group_context_mod},
    {:salix_agent, :cxo_dreaming_mod},
    {:salix_agent, :group_runtime_mod},
    {:salix_agent, :group_conversation_search_mod}
  ]

  defmodule CFT do
    @moduledoc "CFT's answers, scripted: reports each request to the test."
    def authorize_read(request), do: answer(:authorize_read, request)
    def propose(request), do: answer(:propose, request)
    def list_proposals(request), do: answer(:list_proposals, request)

    defp answer(fun, request) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.get_env(:salix_agent, :cxo_dreaming_test_pid),
        {fun, request}
      )

      case SystemsRuntime.get_env(:salix_agent, :cxo_dreaming_test_answers, %{})[fun] do
        nil -> {:ok, %{"ok" => true}}
        answer when is_function(answer, 1) -> answer.(request)
        answer -> answer
      end
    end
  end

  # The Task index, scripted: a run-admitted call reaches it.
  defmodule Search do
    @moduledoc false
    def cxo_list(_group_id, args), do: {:ok, %{"tasks" => [], "since" => args["since"]}}
    def cxo_read(_group_id, _args), do: {:ok, %{"messages" => []}}
    def cxo_search(_group_id, _args), do: {:ok, %{"hits" => []}}
  end

  setup do
    SalixAgent.TestSupport.stop_all_agents()
    prev = Map.new(@env_keys, fn {app, key} -> {{app, key}, SystemsRuntime.get_env(app, key)} end)

    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
    SystemsRuntime.put_env(:salix_agent, :group_context_mod, Salix.Bindings.AgentGroupContext)
    SystemsRuntime.put_env(:salix_agent, :group_runtime_mod, Salix.Bindings.AgentGroupRuntime)
    SystemsRuntime.put_env(:salix_agent, :group_conversation_search_mod, Search)
    SystemsRuntime.put_env(:salix_agent, :cxo_dreaming_mod, CFT)
    SystemsRuntime.Test.put_env(:salix_agent, :cxo_dreaming_test_pid, SystemsRuntime.Proc.self())
    SystemsRuntime.Test.put_env(:salix_agent, :cxo_dreaming_test_answers, %{})

    if SystemsRuntime.Proc.whereis(SalixStore.S3.Fake),
      do: SalixStore.S3.Fake.reset(),
      else: start_supervised!(SalixStore.S3.Fake)

    on_exit(fn ->
      SalixAgent.TestSupport.stop_all_agents()

      Enum.each(prev, fn
        {{app, key}, nil} -> SystemsRuntime.delete_env(app, key)
        {{app, key}, val} -> SystemsRuntime.put_env(app, key, val)
      end)
    end)

    SalixAgent.TestSupport.configure_platform_models!()
    {:ok, tenant} = Salix.Control.Tenants.create(%{"name" => "Acme Org"})
    tenant_id = tenant["tenant_id"]

    groups =
      for kind <- ["cxo", "standard", "privacy"], into: %{} do
        {:ok, %{"group_id" => id}} =
          Groups.create_preallocated(
            %{"name" => kind, "project_kind" => kind},
            tenant_id,
            Ids.new_group_id(tenant_id)
          )

        {:ok, _} = Groups.update(id, %{"ifc" => %{"supervisors" => [@supervisor]}}, tenant_id)

        # A cxo Group's supervisors are admitted only as owners now.
        if kind == "cxo",
          do:
            {:ok, _} =
              Groups.update(
                id,
                %{"inbound_whitelist" => %{"restricted" => true, "members" => [@supervisor]}},
                tenant_id
              )

        {:ok, router} =
          SalixAgent.Control.create(
            %{"group_id" => id, "name" => "#{kind} Router", "role" => "router"},
            tenant_id
          )

        {kind, %{group_id: id, router: router}}
      end

    {:ok, _} = Groups.set_cxo_global_read(groups["cxo"].group_id, tenant_id, true)
    %{tenant_id: tenant_id, groups: groups}
  end

  test "only a cxo Group sees and runs dreaming.*", %{tenant_id: tenant_id, groups: groups} do
    for {kind, %{group_id: group_id, router: router}} <- groups do
      tools =
        "router"
        |> ToolDisclosure.materialize_static(
          :internal,
          SalixAgent.PolicyDecoder.with_ordinary_defaults(%{
            tenant_id: tenant_id,
            group_id: group_id,
            agent_id: router["agent_id"]
          })
        )
        |> Map.fetch!("tools")
        |> Enum.map(& &1["name"])

      if kind == "cxo" do
        assert "dreaming.propose_skill" in tools
        assert "dreaming.list_proposals" in tools
      else
        refute Enum.any?(tools, &String.starts_with?(&1, "dreaming."))

        ctx = supervisor_ctx(tenant_id, group_id, router)

        assert_raise RuntimeError, ~r/only available in this organization's CXO/, fn ->
          CxoDreaming.propose_skill(proposal(), ctx)
        end

        assert_raise RuntimeError, ~r/only available in this organization's CXO/, fn ->
          CxoDreaming.list_proposals(%{}, ctx)
        end
      end
    end

    refute_received {:propose, _}
    refute_received {:list_proposals, _}
  end

  test "evidence_refs takes opaque ids and times only", %{tenant_id: tenant_id, groups: groups} do
    %{group_id: cxo, router: router} = groups["cxo"]
    ctx = supervisor_ctx(tenant_id, cxo, router)

    for refs <- [
          [%{"conversation_id" => "users-complained-about-slow-refunds"}],
          [%{"group_id" => "the sales team"}],
          [%{"summary" => "cnv1_1000000000000000001"}],
          [%{"hit_id" => "cxh_abc"}],
          [%{"occurred_at" => "last week"}],
          "cnv1_1000000000000000001"
        ] do
      assert_raise RuntimeError, ~r/evidence_refs/, fn ->
        CxoDreaming.propose_skill(Map.put(proposal(), "evidence_refs", refs), ctx)
      end
    end

    refute_received {:propose, _}

    refs = [
      %{
        "conversation_id" => "cnv1_1000000000000000001",
        "group_id" => cxo,
        "message_id" => "msg1_1000000000000000001",
        "occurred_at" => "2026-12-03T08:00:00Z"
      }
    ]

    CxoDreaming.propose_skill(Map.put(proposal(), "evidence_refs", refs), ctx)
    assert_received {:propose, %{"evidence_refs" => ^refs}}
  end

  test "a supervisor's turn names the supervisors; anyone else is refused",
       %{tenant_id: tenant_id, groups: groups} do
    %{group_id: cxo, router: router} = groups["cxo"]

    CxoDreaming.propose_skill(proposal(), supervisor_ctx(tenant_id, cxo, router))
    assert_received {:propose, request}
    assert request["conversation_id"] == nil
    assert request["principals"] == [%{"connect_id" => "imc_cxo", "open_id" => "U_CEO"}]
    assert request["group_id"] == cxo
    assert request["tenant_id"] == tenant_id

    member = supervisor_ctx(tenant_id, cxo, router, "U_MEMBER")

    assert_raise RuntimeError, ~r/only for this group's supervisors/, fn ->
      CxoDreaming.propose_skill(proposal(), member)
    end

    refute_received {:propose, _}

    # CFT's refusal (the supervisor is no owner now) reaches the Agent.
    SystemsRuntime.Test.put_env(:salix_agent, :cxo_dreaming_test_answers, %{
      propose: {:error, :org_owner_required}
    })

    assert_raise RuntimeError, ~r/only for an owner/, fn ->
      CxoDreaming.propose_skill(proposal(), supervisor_ctx(tenant_id, cxo, router))
    end
  end

  test "the cxo Router woken by the distillation Task has no run authority",
       %{tenant_id: tenant_id, groups: groups} do
    %{group_id: cxo, router: router} = groups["cxo"]
    # The same sealed Task conversation, but a Router's round.
    ctx = %{run_ctx(tenant_id, cxo, router) | role: "router", tool_disclosure: %{}}
    window = %{"since" => "2026-12-02T00:00:00Z", "until" => "2026-12-03T00:00:00Z"}

    for call <- [
          fn -> CxoTaskSearch.read_task(%{"hit_id" => "cxh_x"}, ctx) end,
          fn -> CxoTaskSearch.list_tasks(window, ctx) end,
          fn -> CxoDreaming.propose_skill(proposal(), ctx) end,
          fn -> CxoDreaming.list_proposals(%{}, ctx) end
        ] do
      assert_raise RuntimeError, ~r/only for this group's supervisors/, call
    end

    # CFT was never asked for the run.
    refute_received {:authorize_read, _}
    refute_received {:propose, _}
    refute_received {:list_proposals, _}

    # A plain Worker of the Group (its Task agent) is no Dreaming Worker either.
    plain = %{
      run_ctx(tenant_id, cxo, router)
      | tool_disclosure: %{"cxo_dreaming_policy" => "ordinary"}
    }

    assert_raise RuntimeError, ~r/only for this group's supervisors/, fn ->
      CxoTaskSearch.list_tasks(window, plain)
    end

    refute_received {:authorize_read, _}
  end

  test "the Dreaming Worker proposes and reads as its run, without a supervisor",
       %{tenant_id: tenant_id, groups: groups} do
    %{group_id: cxo, router: router} = groups["cxo"]
    ctx = run_ctx(tenant_id, cxo, router)

    CxoDreaming.propose_skill(proposal(), ctx)
    assert_received {:propose, %{"conversation_id" => @run, "principals" => []}}

    SystemsRuntime.Test.put_env(:salix_agent, :cxo_dreaming_test_answers, %{
      authorize_read: fn
        %{"tool" => "cxo.list_tasks", "since" => "2026-12-02T00:00:00Z"} -> {:ok, %{}}
        %{"tool" => "cxo.list_tasks"} -> {:error, :outside_window}
        %{"tool" => "cxo.read_task"} -> {:error, :read_budget_exhausted}
        _other -> {:error, :tool_not_allowed}
      end
    })

    window = %{"since" => "2026-12-02T00:00:00Z", "until" => "2026-12-03T00:00:00Z"}
    assert %{"tasks" => []} = window |> CxoTaskSearch.list_tasks(ctx) |> Jason.decode!()

    assert_received {:authorize_read,
                     %{"conversation_id" => @run, "tool" => "cxo.list_tasks", "group_id" => ^cxo}}

    assert_raise RuntimeError, ~r/inside this distillation run's window/, fn ->
      CxoTaskSearch.list_tasks(%{window | "since" => "2026-11-01T00:00:00Z"}, ctx)
    end

    assert_raise RuntimeError, ~r/used all its reads/, fn ->
      CxoTaskSearch.read_task(%{"hit_id" => "cxh_x"}, ctx)
    end

    # A search is no run read: it needs a supervisor, and this turn has none.
    assert_raise RuntimeError, ~r/only for this group's supervisors/, fn ->
      CxoTaskSearch.search_tasks(%{"query" => "refund"}, ctx)
    end

    # A Task of the cxo Group that is no run: the supervisor rule.
    SystemsRuntime.Test.put_env(:salix_agent, :cxo_dreaming_test_answers, %{
      authorize_read: {:error, :not_a_dreaming_run}
    })

    assert_raise RuntimeError, ~r/only for this group's supervisors/, fn ->
      CxoTaskSearch.list_tasks(window, ctx)
    end
  end

  defp proposal,
    do: %{
      "skill_name" => "weekly-recap",
      "skill_body" => "Summarize the week.",
      "target_project_ids" => ["11111111-1111-4111-8111-111111111111"]
    }

  defp supervisor_ctx(tenant_id, group_id, router, user \\ "U_CEO") do
    origin = %{
      "provider" => "slack",
      "source_message_id" => "msg_one",
      "principal_ref" => %{"connect_id" => "imc_cxo", "subject_id" => user}
    }

    %{
      agent_id: router["agent_id"],
      tenant_id: tenant_id,
      group_id: group_id,
      source_message_ids: ["msg_one"],
      trusted_origin: origin,
      trusted_origins: [origin]
    }
  end

  # A turn of the Dreaming Worker in the run's Task: its inputs were sealed in
  # that Task conversation, by the system, with no person's principal.
  defp run_ctx(tenant_id, group_id, router) do
    origin = %{
      "provider" => "internal",
      "source_message_id" => "msg_run",
      "conversation_id" => @run,
      "source_actor_type" => "agent"
    }

    %{
      agent_id: router["agent_id"],
      tenant_id: tenant_id,
      group_id: group_id,
      role: "worker",
      tool_disclosure: %{"cxo_dreaming_policy" => "read_only"},
      source_message_ids: ["msg_run"],
      trusted_origin: origin,
      trusted_origins: [origin]
    }
  end
end
