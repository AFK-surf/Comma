defmodule CommaWeb.ProactiveStandingMemoryTest do
  use SystemsClock.Case, async: false
  use SalixAgent.TestSupport.Settle, scope: ["Elixir.CommaWeb", "Elixir.Comma"]

  import Comma.WorkspaceTestSupport

  alias Comma.{Accounts, Recommendations, StandingMemory}
  alias CommaWeb.{HomeMail, ProactiveCheck, ProactiveDirectHome, ProactiveOwnerContext}
  alias CommaWeb.ProactiveCheck.Pipeline
  alias SalixStore.CondensedWorkspaces

  defmodule FakeOrgDisabledPort do
    @behaviour SalixAgent.StandingMemoryPort

    @impl true
    def eligibility(_tenant_id, _group_id) do
      {:ok,
       %{
         eligible?: true,
         sole_owner_user_id: SystemsRuntime.get_env(:comma_web, :test_sm_owner_id),
         privacy_group?: false,
         enabled?: false,
         org_disabled?: true,
         binding_version: nil
       }}
    end

    @impl true
    def eligibility_with_memory(_tenant_id, _group_id, _agent_id) do
      {:ok,
       %{
         eligible?: true,
         sole_owner_user_id: SystemsRuntime.get_env(:comma_web, :test_sm_owner_id),
         privacy_group?: false,
         enabled?: true,
         org_disabled?: true,
         binding_version: nil
       },
       %{
         statements: [%{"id" => "s1", "kind" => "preference", "text" => "Should never load"}],
         cursors: %{}
       }}
    end
  end

  defmodule FakeNilOrgDisabledPort do
    @behaviour SalixAgent.StandingMemoryPort

    @impl true
    def eligibility(_tenant_id, _group_id) do
      {:ok,
       %{
         eligible?: true,
         sole_owner_user_id: SystemsRuntime.get_env(:comma_web, :test_sm_owner_id),
         privacy_group?: false,
         enabled?: true,
         org_disabled?: nil,
         binding_version: nil
       }}
    end

    @impl true
    def eligibility_with_memory(_tenant_id, _group_id, _agent_id) do
      {:ok,
       %{
         eligible?: true,
         sole_owner_user_id: SystemsRuntime.get_env(:comma_web, :test_sm_owner_id),
         privacy_group?: false,
         enabled?: true,
         org_disabled?: nil,
         binding_version: nil
       },
       %{
         statements: [%{"id" => "s1", "kind" => "preference", "text" => "Nil org flag secret"}],
         cursors: %{}
       }}
    end
  end

  defmodule FakeWrongOwnerPort do
    @behaviour SalixAgent.StandingMemoryPort

    @impl true
    def eligibility(_tenant_id, _group_id) do
      {:ok,
       %{
         eligible?: true,
         sole_owner_user_id: "usr_someone_else",
         privacy_group?: false,
         enabled?: true,
         org_disabled?: false,
         binding_version: nil
       }}
    end

    @impl true
    def eligibility_with_memory(_tenant_id, _group_id, _agent_id) do
      {:ok,
       %{
         eligible?: true,
         sole_owner_user_id: "usr_someone_else",
         privacy_group?: false,
         enabled?: true,
         org_disabled?: false,
         binding_version: nil
       },
       %{
         statements: [%{"id" => "s1", "kind" => "preference", "text" => "Wrong owner secret"}],
         cursors: %{}
       }}
    end
  end

  defmodule FakeFailingPort do
    @behaviour SalixAgent.StandingMemoryPort

    @impl true
    def eligibility(_tenant_id, _group_id), do: {:error, :standing_memory_unavailable}

    @impl true
    def eligibility_with_memory(_tenant_id, _group_id, _agent_id) do
      {:error, {:db_boom, "secret-preference-should-never-be-logged"}}
    end
  end

  defmodule FakePrivacyGroupPort do
    @behaviour SalixAgent.StandingMemoryPort

    @impl true
    def eligibility(_tenant_id, _group_id),
      do: {:ok, SalixAgent.StandingMemoryPort.ineligible(privacy_group?: true)}

    @impl true
    def eligibility_with_memory(_tenant_id, _group_id, _agent_id) do
      {:ok, SalixAgent.StandingMemoryPort.ineligible(privacy_group?: true),
       %{
         statements: [%{"id" => "s1", "kind" => "preference", "text" => "Privacy group secret"}],
         cursors: %{}
       }}
    end
  end

  setup_all do
    unless SystemsRuntime.Proc.whereis(BillingCore.Repo), do: start_supervised!(BillingCore.Repo)
    Ecto.Adapters.SQL.Sandbox.mode(BillingCore.Repo, :manual)
    :ok
  end

  setup do
    comma_owner = CommaWeb.TestRepoSandbox.start_owner!(:transaction)
    billing_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(BillingCore.Repo, shared: true)
    prev_port = SystemsRuntime.get_env(:salix_agent, :standing_memory_port_mod)
    prev_enabled = SystemsRuntime.get_env(:salix_agent, :standing_memory_enabled)

    on_exit(fn ->
      CommaWeb.TestRepoSandbox.stop_owner(comma_owner)
      Ecto.Adapters.SQL.Sandbox.stop_owner(billing_owner)
      SystemsRuntime.delete_env(:comma_web, :test_sm_owner_id)

      for {key, val} <- [
            {:standing_memory_port_mod, prev_port},
            {:standing_memory_enabled, prev_enabled}
          ] do
        if is_nil(val),
          do: SystemsRuntime.delete_env(:salix_agent, key),
          else: SystemsRuntime.put_env(:salix_agent, key, val)
      end
    end)

    :ok
  end

  describe "ProactiveOwnerContext Standing Memory loading and G2/G3 boundaries" do
    test "loads active sole-owner standing memory, filters expired/cleared auto notes, and honors kill switches" do
      {:ok, owner} =
        Accounts.create_user(%{
          "email" => "sm-proactive-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
        })

      workspace = create_ready_workspace!(owner, %{"name" => "Standing Memory Personal"})
      {:ok, profile} = Recommendations.ensure_runtime_profile(workspace["id"], owner["id"])
      {:ok, workspace, ctx, home} = HomeMail.context(owner, %{}, workspace["default_group_id"])
      group_id = workspace["default_group_id"]
      agent_id = workspace["router_agent_id"]
      now = ~U[2026-12-18 10:00:00Z]

      # Owner-authored pinned preference + auto active correction + expired auto decision + cleared auto note.
      {:ok, _} =
        StandingMemory.apply_operations_for_group(owner, %{}, group_id, [
          %{
            "op" => "add",
            "kind" => "preference",
            "text" => "Never interrupt me for #marketing-digest updates"
          }
        ])

      {:ok, _mem, _evicted} =
        CondensedWorkspaces.apply_standing_operations(
          group_id,
          agent_id,
          [
            %{
              "op" => "add",
              "kind" => "correction",
              "text" => "Always alert me when billing alerts mention Stripe",
              "source_session_id" => "sess_1",
              "source_seq_range" => [10, 12]
            },
            %{
              "op" => "add",
              "kind" => "decision",
              "text" => "Expired temporary focus on Q3 launch",
              "expires_at" => "2026-12-17T00:00:00Z"
            },
            %{
              "op" => "add",
              "kind" => "routing_hint",
              "text" => "Cleared auto hint before cutoff",
              "source_session_id" => "sess_1",
              "source_seq_range" => [1, 5]
            }
          ],
          %{"kind" => "system"},
          actor_origin: "auto"
        )

      {:ok, _} = CondensedWorkspaces.advance_standing_clear_floor(group_id, agent_id, "sess_1", 6)

      owner_ctx =
        ProactiveOwnerContext.load(workspace, ctx, home, profile, %{"metadata" => %{}}, now)

      assert owner_ctx.personal? == true
      assert owner_ctx.status.standing_memory == {:ok, 2}

      # Owner-pinned statement ranks ahead of unpinned auto correction; expired & cleared auto entries are absent.
      assert owner_ctx.standing_memory == [
               %{
                 "kind" => "preference",
                 "origin" => "owner",
                 "text" => "Never interrupt me for #marketing-digest updates",
                 "pinned" => true
               },
               %{
                 "kind" => "correction",
                 "origin" => "auto",
                 "text" => "Always alert me when billing alerts mention Stripe"
               }
             ]

      # Pipeline context forwards standing_memory cleanly.
      pipeline_ctx = ProactiveOwnerContext.to_pipeline_ctx(owner_ctx, [])
      assert pipeline_ctx.standing_memory == owner_ctx.standing_memory

      # Workspace-level kill switch disables loading immediately.
      {:ok, %{"enabled" => false}} =
        StandingMemory.set_enabled_for_group(owner, %{}, group_id, false)

      disabled_ctx =
        ProactiveOwnerContext.load(workspace, ctx, home, profile, %{"metadata" => %{}}, now)

      assert disabled_ctx.standing_memory == []
      assert disabled_ctx.status.standing_memory == :skipped

      {:ok, %{"enabled" => true}} =
        StandingMemory.set_enabled_for_group(owner, %{}, group_id, true)

      # Global runtime switch disables loading immediately.
      SystemsRuntime.put_env(:salix_agent, :standing_memory_enabled, false)

      global_off_ctx =
        ProactiveOwnerContext.load(workspace, ctx, home, profile, %{"metadata" => %{}}, now)

      assert global_off_ctx.standing_memory == []
      assert global_off_ctx.status.standing_memory == :skipped
      SystemsRuntime.put_env(:salix_agent, :standing_memory_enabled, true)

      # Shared multi-member workspace never loads personal Standing Memory.
      shared_ws =
        Map.put(workspace, "members", [
          %{"user_id" => owner["id"]},
          %{"user_id" => "usr_teammate"}
        ])

      shared_ctx =
        ProactiveOwnerContext.load(shared_ws, ctx, home, profile, %{"metadata" => %{}}, now)

      assert shared_ctx.personal? == false
      assert shared_ctx.standing_memory == []
      assert shared_ctx.status.standing_memory == :skipped

      # Org kill switch fails closed even if adapter returns memory map for matching owner.
      SystemsRuntime.put_env(:comma_web, :test_sm_owner_id, owner["id"])
      SystemsRuntime.put_env(:salix_agent, :standing_memory_port_mod, FakeOrgDisabledPort)

      org_off_ctx =
        ProactiveOwnerContext.load(workspace, ctx, home, profile, %{"metadata" => %{}}, now)

      assert org_off_ctx.standing_memory == []
      assert org_off_ctx.status.standing_memory == :skipped

      # Missing/nil org_disabled? must fail closed rather than defaulting to allowed.
      SystemsRuntime.put_env(:salix_agent, :standing_memory_port_mod, FakeNilOrgDisabledPort)

      nil_org_ctx =
        ProactiveOwnerContext.load(workspace, ctx, home, profile, %{"metadata" => %{}}, now)

      assert nil_org_ctx.standing_memory == []
      assert nil_org_ctx.status.standing_memory == :skipped

      # Mismatched sole_owner_user_id fails closed.
      SystemsRuntime.put_env(:salix_agent, :standing_memory_port_mod, FakeWrongOwnerPort)

      wrong_owner_ctx =
        ProactiveOwnerContext.load(workspace, ctx, home, profile, %{"metadata" => %{}}, now)

      assert wrong_owner_ctx.standing_memory == []
      assert wrong_owner_ctx.status.standing_memory == :skipped

      # Privacy group fails closed even if adapter returns memory map.
      SystemsRuntime.put_env(:salix_agent, :standing_memory_port_mod, FakePrivacyGroupPort)

      privacy_ctx =
        ProactiveOwnerContext.load(workspace, ctx, home, profile, %{"metadata" => %{}}, now)

      assert privacy_ctx.standing_memory == []
      assert privacy_ctx.status.standing_memory == :skipped

      # Storage/port failure degrades to sanitized atom (never raw error payload) and fails closed.
      SystemsRuntime.put_env(:salix_agent, :standing_memory_port_mod, FakeFailingPort)

      failed_ctx =
        ProactiveOwnerContext.load(workspace, ctx, home, profile, %{"metadata" => %{}}, now)

      assert failed_ctx.standing_memory == []
      assert failed_ctx.status.standing_memory == {:error, :standing_memory_unavailable}
    end

    test "prioritizes pinned/owner/correction statements and bounds serialized projection to <= 2048 bytes" do
      long_auto =
        for i <- 1..30 do
          %{
            "id" => "auto_#{i}",
            "kind" => "decision",
            "origin" => "auto",
            "pinned" => false,
            "text" => "Auto decision #{i}: " <> String.duplicate("detail ", 18)
          }
        end

      statements =
        long_auto ++
          [
            %{
              "id" => "c1",
              "kind" => "correction",
              "origin" => "auto",
              "pinned" => false,
              "text" => "Unpinned auto correction"
            },
            %{
              "id" => "p1",
              "kind" => "preference",
              "origin" => "owner",
              "pinned" => true,
              "text" => "Pinned owner preference must stay first"
            }
          ]

      projected = ProactiveOwnerContext.project_standing_memory(statements)
      assert length(projected) > 0
      assert length(projected) <= 24
      assert byte_size(Jason.encode!(projected)) <= 2_048

      assert hd(projected) == %{
               "kind" => "preference",
               "origin" => "owner",
               "text" => "Pinned owner preference must stay first",
               "pinned" => true
             }

      assert Enum.at(projected, 1) == %{
               "kind" => "correction",
               "origin" => "auto",
               "text" => "Unpinned auto correction"
             }
    end
  end

  describe "Pipeline, Decide pregate, and DirectHome non-leakage" do
    test "forwards standingMemory into Decide pregate and attention LLM input without leaking into DirectHome" do
      now = ~U[2026-12-18 10:00:00Z]
      parent = SystemsRuntime.Proc.self()

      standing_memory = [
        %{
          "kind" => "preference",
          "text" => "Always surface Stripe webhook outage alerts immediately",
          "pinned" => true
        },
        %{
          "kind" => "correction",
          "text" => "Keep #random-memes quiet in briefing"
        }
      ]

      matter = %{
        "id" => "m_sm_1",
        "toolkit" => "slack",
        "app" => "Slack",
        "url" => "https://acme.slack.com/archives/C01234567/p1795000000000100",
        "title" => "Stripe webhook 500s",
        "excerpt" => "Webhook delivery failing in prod",
        "relationship" => "in_watched_channel",
        "facts" => %{"channelName" => "ops-alerts", "sender" => "Monitor"},
        "arrivedAt" => DateTime.to_iso8601(now)
      }

      pregate = ProactiveCheck.pregate_request(matter, [], nil, standing_memory)

      assert pregate["state"]["standingMemory"] == [
               "[pinned preference] Always surface Stripe webhook outage alerts immediately",
               "[correction] Keep #random-memes quiet in briefing"
             ]

      empty_pregate = ProactiveCheck.pregate_request(matter, [], nil, [])
      refute Map.has_key?(empty_pregate["state"], "standingMemory")

      attn = ProactiveCheck.attention_input([matter], [], [], now, [], nil, nil, standing_memory)
      assert attn["standingMemory"] == standing_memory

      empty_attn = ProactiveCheck.attention_input([matter], [], [], now, [], nil, nil, [])
      refute Map.has_key?(empty_attn, "standingMemory")

      context = %{
        history: [],
        timezone: "UTC",
        statements: [],
        standing_memory: standing_memory,
        known: [],
        notebook: nil,
        identity: nil,
        worker_anchors: MapSet.new(),
        recent_consents: []
      }

      ports = %{
        clock: %{now_ms: DateTime.to_unix(now, :millisecond), at: now},
        decide: fn args, entrypoint, _deadline ->
          SystemsRuntime.Proc.send(parent, {:decide_called, entrypoint, args})

          {:ok,
           %{
             "answers" => %{
               "gate" => %{"choice" => "escalate", "probabilities_bp" => %{"escalate" => 9_500}},
               "decision" => %{
                 "choice" => "interrupt",
                 "probabilities_bp" => %{
                   "interrupt" => 9_200,
                   "ask" => 400,
                   "signal" => 200,
                   "briefing" => 100,
                   "resolved" => 50,
                   "unclear" => 50
                 }
               }
             }
           }}
        end,
        llm: fn round_input, _opts ->
          SystemsRuntime.Proc.send(parent, {:llm_called, round_input})

          {:ok,
           %{
             "id" => "m_sm_1",
             "continues" => nil,
             "repeats" => false,
             "code" => false,
             "role" => "act",
             "link" => "portrait",
             "cost" => "Stripe webhooks failing in prod",
             "due" => nil,
             "reversible" => true,
             "decision" => "interrupt",
             "quietReason" => nil,
             "reason" => "Live Stripe webhook errors need owner attention",
             "message" => "Stripe webhook 正在报 500，需要尽快排查。"
           }}
        end
      }

      result = Pipeline.run([matter], context, ports)

      assert_received {:decide_called, "proactive_pregate", decide_args}
      assert decide_args["state"]["standingMemory"] == pregate["state"]["standingMemory"]

      assert_received {:llm_called, llm_input}
      assert llm_input["standingMemory"] == standing_memory

      assert [{^matter, {:ok, {:handoff, decided, msg}}}] = result.screened

      # G3: DirectHome message and router_context never copy standing memory statements.
      built =
        ProactiveDirectHome.build(%{
          home: "conv_home",
          item: decided,
          message: msg,
          evidence: %{"linked" => []},
          profile: %{user_id: "usr_1", timezone: "UTC", locale: "zh-CN"},
          read_recipe: %{},
          channel: "ops-alerts",
          continues: nil,
          snapshot_tail_seq: 1,
          locale: "zh-CN"
        })

      serialized = Jason.encode!(built)
      refute serialized =~ "Always surface Stripe webhook outage alerts immediately"
      refute serialized =~ "Keep #random-memes quiet in briefing"
    end

    test "intercepts verbatim standing memory echoes in reason, message, quietReason, and investigate web_search queries before decide/logging/research" do
      now = ~U[2026-12-18 10:00:00Z]
      parent = SystemsRuntime.Proc.self()
      secret_pref = "Always surface Stripe webhook outage alerts immediately"

      standing_memory = [
        %{
          "kind" => "preference",
          "origin" => "owner",
          "text" => secret_pref,
          "pinned" => true
        }
      ]

      matter = %{
        "id" => "m_echo_1",
        "toolkit" => "slack",
        "app" => "Slack",
        "url" => "https://acme.slack.com/archives/C01234567/p1795000000000200",
        "title" => "Stripe webhook 500s",
        "excerpt" => "Webhook delivery failing in prod",
        "relationship" => "mentioned_you",
        "facts" => %{"channelName" => "ops-alerts", "sender" => "Monitor"},
        "arrivedAt" => DateTime.to_iso8601(now)
      }

      context = %{
        history: [],
        timezone: "UTC",
        statements: [],
        standing_memory: standing_memory,
        known: [],
        notebook: nil,
        identity: nil,
        worker_anchors: MapSet.new(),
        recent_consents: []
      }

      # 1. Echo in `reason` or `message`: retries once without standingMemory and never leaks into DirectHome.
      for echo_field <- ["reason", "message"] do
        ports = %{
          clock: %{now_ms: DateTime.to_unix(now, :millisecond), at: now},
          decide: :skip,
          llm: fn round_input, _opts ->
            if Map.has_key?(round_input, "standingMemory") do
              SystemsRuntime.Proc.send(parent, {:echo_first_call, echo_field})

              {:ok,
               %{
                 "id" => "m_echo_1",
                 "continues" => nil,
                 "repeats" => false,
                 "code" => false,
                 "role" => "act",
                 "link" => "named",
                 "cost" => "Prod webhooks down",
                 "due" => nil,
                 "reversible" => true,
                 "decision" => "interrupt",
                 "quietReason" => nil,
                 "reason" =>
                   if(echo_field == "reason",
                     do: "Matched: #{secret_pref}",
                     else: "Webhook failing"
                   ),
                 "message" =>
                   if(echo_field == "message",
                     do: "Note: #{secret_pref}",
                     else: "Stripe webhook 报 500。"
                   )
               }}
            else
              SystemsRuntime.Proc.send(parent, {:echo_retry_without_sm, echo_field})

              {:ok,
               %{
                 "id" => "m_echo_1",
                 "continues" => nil,
                 "repeats" => false,
                 "code" => false,
                 "role" => "act",
                 "link" => "named",
                 "cost" => "Prod webhooks down",
                 "due" => nil,
                 "reversible" => true,
                 "decision" => "interrupt",
                 "quietReason" => nil,
                 "reason" => "Stripe webhook 500s require owner action",
                 "message" => "Stripe webhook 正在报 500，需要尽快排查。"
               }}
            end
          end
        }

        res = Pipeline.run([matter], context, ports)
        assert_received {:echo_first_call, ^echo_field}
        assert_received {:echo_retry_without_sm, ^echo_field}
        assert [{^matter, {:ok, {:handoff, decided, msg}}}] = res.screened
        refute decided["reason"] =~ secret_pref
        refute msg =~ secret_pref
      end

      # 2. Echo in invalid `quietReason` is blocked before decide/logging and retried cleanly without standingMemory.
      quiet_ports = %{
        clock: %{now_ms: DateTime.to_unix(now, :millisecond), at: now},
        decide: :skip,
        llm: fn round_input, _opts ->
          if Map.has_key?(round_input, "standingMemory") do
            {:ok,
             %{
               "id" => "m_echo_1",
               "continues" => nil,
               "repeats" => false,
               "code" => false,
               "role" => "act",
               "link" => "portrait",
               "cost" => "Prod webhooks down",
               "due" => nil,
               "reversible" => true,
               "decision" => "briefing",
               "quietReason" => secret_pref,
               "reason" => "Quiet",
               "message" => nil
             }}
          else
            SystemsRuntime.Proc.send(parent, :quiet_retry_without_sm)

            {:ok,
             %{
               "id" => "m_echo_1",
               "continues" => nil,
               "repeats" => false,
               "code" => false,
               "role" => "reference",
               "link" => "subscribed",
               "cost" => "",
               "due" => nil,
               "reversible" => true,
               "decision" => "briefing",
               "quietReason" => nil,
               "reason" => "Informational update",
               "message" => nil
             }}
          end
        end
      }

      quiet_res = Pipeline.run([matter], context, quiet_ports)
      assert_received :quiet_retry_without_sm
      assert [{^matter, {:ok, {:settle, "briefing", _}}}] = quiet_res.screened

      # 3. Echo in `investigate` web_search query triggers ZERO external research calls and retries without standingMemory.
      investigate_echo_ports = %{
        clock: %{now_ms: DateTime.to_unix(now, :millisecond), at: now},
        decide: :skip,
        sources: %{
          research_env: fn _ -> %{fake_env: true} end,
          run_research: fn queries, _env, _opts ->
            SystemsRuntime.Proc.send(parent, {:leaked_research_called, queries})
            []
          end
        },
        llm: fn round_input, _opts ->
          if Map.has_key?(round_input, "standingMemory") do
            {:ok,
             %{
               "id" => "m_echo_1",
               "decision" => "investigate",
               "queries" => [%{"source" => "web_search", "query" => secret_pref}],
               "reason" => "Checking web",
               "message" => nil
             }}
          else
            SystemsRuntime.Proc.send(parent, :investigate_retry_without_sm)

            {:ok,
             %{
               "id" => "m_echo_1",
               "continues" => nil,
               "repeats" => false,
               "code" => false,
               "role" => "act",
               "link" => "named",
               "cost" => "Prod webhooks down",
               "due" => nil,
               "reversible" => true,
               "decision" => "interrupt",
               "quietReason" => nil,
               "reason" => "Direct mention on prod errors",
               "message" => "Stripe webhook 正在报 500，需要排查。"
             }}
          end
        end
      }

      inv_echo_res = Pipeline.run([matter], context, investigate_echo_ports)
      refute_received {:leaked_research_called, _}
      assert_received :investigate_retry_without_sm
      assert [{^matter, {:ok, {:handoff, _, _}}}] = inv_echo_res.screened

      # 4. Persistent echo even on memory-free retry fails closed to :invalid_attention_decision with zero research calls.
      persistent_ports = %{
        clock: %{now_ms: DateTime.to_unix(now, :millisecond), at: now},
        decide: :skip,
        sources: %{
          research_env: fn _ -> %{fake_env: true} end,
          run_research: fn queries, _env, _opts ->
            SystemsRuntime.Proc.send(parent, {:persistent_research_called, queries})
            []
          end
        },
        llm: fn _round_input, _opts ->
          {:ok,
           %{
             "id" => "m_echo_1",
             "decision" => "investigate",
             "queries" => [%{"source" => "web_search", "query" => secret_pref}],
             "reason" => "Still leaking",
             "message" => nil
           }}
        end
      }

      persistent_res = Pipeline.run([matter], context, persistent_ports)
      refute_received {:persistent_research_called, _}
      assert [{^matter, {:error, :invalid_attention_decision}}] = persistent_res.screened

      # 5. Positive control: normal non-echoing investigation query still runs research and reaches round 2.
      normal_inv_ports = %{
        clock: %{now_ms: DateTime.to_unix(now, :millisecond), at: now},
        decide: :skip,
        sources: %{
          research_env: fn _ -> %{fake_env: true} end,
          run_research: fn queries, _env, _opts ->
            SystemsRuntime.Proc.send(parent, {:normal_research_called, queries})
            [%{"source" => "web_search", "query" => "Stripe status page", "matches" => []}]
          end
        },
        llm: fn round_input, _opts ->
          if round_input["investigationRound"] == 2 do
            {:ok,
             %{
               "id" => "m_echo_1",
               "continues" => nil,
               "repeats" => false,
               "code" => false,
               "role" => "act",
               "link" => "named",
               "cost" => "Prod webhooks down",
               "due" => nil,
               "reversible" => true,
               "decision" => "interrupt",
               "quietReason" => nil,
               "reason" => "Confirmed active outage",
               "message" => "Stripe webhook 正在报 500，需要排查。"
             }}
          else
            {:ok,
             %{
               "id" => "m_echo_1",
               "decision" => "investigate",
               "queries" => [%{"source" => "web_search", "query" => "Stripe status page"}],
               "reason" => "Check Stripe status",
               "message" => nil
             }}
          end
        end
      }

      normal_res = Pipeline.run([matter], context, normal_inv_ports)

      assert_received {:normal_research_called,
                       [%{"source" => "web_search", "query" => "Stripe status page"}]}

      assert [{^matter, {:ok, {:handoff, _, _}}}] = normal_res.screened

      # 6. Short Chinese phrase (< 6 chars, e.g. "青禾计划") embedded inside web_search query or reason is also blocked.
      short_ctx =
        Map.put(context, :standing_memory, [
          %{"kind" => "preference", "origin" => "owner", "text" => "青禾计划", "pinned" => true}
        ])

      short_query_ports = %{
        clock: %{now_ms: DateTime.to_unix(now, :millisecond), at: now},
        decide: :skip,
        sources: %{
          research_env: fn _ -> %{fake_env: true} end,
          run_research: fn queries, _env, _opts ->
            SystemsRuntime.Proc.send(parent, {:short_research_called, queries})
            []
          end
        },
        llm: fn round_input, _opts ->
          if Map.has_key?(round_input, "standingMemory") do
            {:ok,
             %{
               "id" => "m_echo_1",
               "decision" => "investigate",
               "queries" => [%{"source" => "web_search", "query" => "青禾计划 最新进展"}],
               "reason" => "需跟进青禾计划",
               "message" => nil
             }}
          else
            SystemsRuntime.Proc.send(parent, :short_phrase_retry_without_sm)

            {:ok,
             %{
               "id" => "m_echo_1",
               "continues" => nil,
               "repeats" => false,
               "code" => false,
               "role" => "act",
               "link" => "named",
               "cost" => "Prod webhooks down",
               "due" => nil,
               "reversible" => true,
               "decision" => "interrupt",
               "quietReason" => nil,
               "reason" => "Prod outage requires owner action",
               "message" => "Stripe webhook 报 500，请确认。"
             }}
          end
        end
      }

      short_res = Pipeline.run([matter], short_ctx, short_query_ports)
      refute_received {:short_research_called, _}
      assert_received :short_phrase_retry_without_sm
      assert [{^matter, {:ok, {:handoff, short_decided, short_msg}}}] = short_res.screened
      refute short_decided["reason"] =~ "青禾计划"
      refute short_msg =~ "青禾计划"

      # 7. Multi-round persistence: round 1 echo -> clean stripped retry initiates investigation ->
      # round 2 echo STILL fails closed (guard list persists across rounds, single strip retry budget).
      multi_round_ports = %{
        clock: %{now_ms: DateTime.to_unix(now, :millisecond), at: now},
        decide: :skip,
        sources: %{
          research_env: fn _ -> %{fake_env: true} end,
          run_research: fn queries, _env, _opts ->
            SystemsRuntime.Proc.send(parent, {:multi_round_research, queries})
            [%{"source" => "web_search", "query" => "Stripe status page", "matches" => []}]
          end
        },
        llm: fn round_input, _opts ->
          cond do
            Map.has_key?(round_input, "standingMemory") ->
              {:ok,
               %{
                 "id" => "m_echo_1",
                 "decision" => "investigate",
                 "queries" => [%{"source" => "web_search", "query" => secret_pref}],
                 "reason" => "Leaked query round 1",
                 "message" => nil
               }}

            round_input["investigationRound"] == 2 ->
              SystemsRuntime.Proc.send(
                parent,
                {:round2_has_sm, Map.has_key?(round_input, "standingMemory")}
              )

              {:ok,
               %{
                 "id" => "m_echo_1",
                 "continues" => nil,
                 "repeats" => false,
                 "code" => false,
                 "role" => "act",
                 "link" => "named",
                 "cost" => "Prod webhooks down",
                 "due" => nil,
                 "reversible" => true,
                 "decision" => "interrupt",
                 "quietReason" => nil,
                 "reason" => "Round 2 echoed: #{secret_pref}",
                 "message" => "Stripe webhook 报 500。"
               }}

            true ->
              {:ok,
               %{
                 "id" => "m_echo_1",
                 "decision" => "investigate",
                 "queries" => [%{"source" => "web_search", "query" => "Stripe status page"}],
                 "reason" => "Clean retry query",
                 "message" => nil
               }}
          end
        end
      }

      multi_res = Pipeline.run([matter], context, multi_round_ports)

      assert_received {:multi_round_research,
                       [%{"source" => "web_search", "query" => "Stripe status page"}]}

      refute_received {:multi_round_research, _}
      assert_received {:round2_has_sm, false}
      assert [{^matter, {:error, :invalid_attention_decision}}] = multi_res.screened
    end
  end
end
