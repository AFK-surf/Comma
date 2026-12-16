defmodule SalixAgent.CapabilityBaselineAndMiniskillGuardTest do
  @moduledoc """
  Regression suite for:
    * per-generation capability baseline injection and prompt-cache stability
      across 3 forced handover generations, single-watermark transitions, and
      intra-generation capability changes;
    * hot `RoundConfig.join_round_refresh/3` detection of IM/MCP add/remove,
      same-platform member<->bot operation changes, failure recovery, and
      single-read rebuild reuse;
    * honest readiness states (`ready`, `configured`, `empty`, `unknown`, `omitted`)
      intersected with final `tool_disclosure` and policies (`CrossSwarmAskPolicy`,
      `PrivacyCftPolicy`), plus per-platform IM unknown isolation;
    * `mcp_delta/3` zero-baseline fix and intra-generation deduplication;
    * Feishu & Lark symmetric anti-hijack gating in `MiniskillSelector.start/5`,
      post-refresh re-pruning and `DependencyJob`-controlled re-selection in `finish/2`;
    * per-section UTF-8 byte budgets and `SkillFrontmatter` predicate normalization;
    * zero regression for `im.connects_list`, `PluginCatalogContext`, and
      unconstrained custom miniskills.
  """
  use SystemsClock.Case, async: false

  alias SalixAgent.{
    BuiltinSkills,
    CapabilityBaselineContext,
    ContextProviders,
    DecideFixture,
    InternalSession,
    MigrationNotice,
    MiniskillSelector,
    RoundConfig,
    SkillFrontmatter,
    SkillStore,
    TestSupport
  }

  alias SalixAgent.Tools.{ImRouter, MCP}
  alias SalixStore.S3

  defmodule FakeMCPReady do
    @moduledoc false
    def provider_state(_agent_id) do
      {:ok,
       %{
         "revision" => "mcp-rev-ready",
         "bindings" => [
           %{
             "binding_id" => "bind_slack",
             "alias" => "slack",
             "enabled" => true,
             "status" => "connected"
           }
         ]
       }}
    end

    def dynamic_disclosure_entries(_agent_id) do
      {:ok,
       [
         %{"name" => "mcp.slack.post_message", "callable" => true},
         %{"name" => "mcp.slack.list_channels", "callable" => true}
       ]}
    end
  end

  defmodule FakeMCPEmpty do
    @moduledoc false
    def provider_state(_agent_id), do: {:ok, %{"revision" => "mcp-rev-empty", "bindings" => []}}
    def dynamic_disclosure_entries(_agent_id), do: {:ok, []}
  end

  defmodule FakeMCPFailing do
    @moduledoc false
    def provider_state(_agent_id), do: {:error, :timeout}
    def dynamic_disclosure_entries(_agent_id), do: {:error, :timeout}
  end

  defmodule FakeMCPSnapshotDynamic do
    @moduledoc false
    def snapshot(_agent_id) do
      if ref = SystemsRuntime.get_env(:salix_agent, :cap_test_counters) do
        :atomics.add(ref, 2, 1)
      end

      case SystemsRuntime.get_env(:salix_agent, :cap_test_mcp_mode, :empty) do
        :error ->
          {:error, :timeout}

        :partial ->
          {:ok,
           %{
             status: :partial,
             provider_state: %{"revision" => "mcp-rev-partial", "bindings" => []},
             entries: []
           }}

        :empty ->
          {:ok,
           %{
             status: :ok,
             provider_state: %{"revision" => "mcp-rev-empty", "bindings" => []},
             entries: []
           }}

        {:ready, alias_name, rev} ->
          {:ok,
           %{
             status: :ok,
             provider_state: %{
               "revision" => rev,
               "bindings" => [
                 %{
                   "binding_id" => "bind_#{alias_name}",
                   "alias" => alias_name,
                   "enabled" => true,
                   "status" => "connected"
                 }
               ]
             },
             entries: [%{"name" => "mcp.#{alias_name}.ping", "callable" => true}]
           }}
      end
    end

    def provider_state(agent_id) do
      case snapshot(agent_id) do
        {:ok, %{provider_state: state}} -> {:ok, state}
        err -> err
      end
    end

    def dynamic_disclosure_entries(agent_id) do
      case snapshot(agent_id) do
        {:ok, %{entries: entries}} -> {:ok, entries}
        err -> err
      end
    end
  end

  defmodule FakeIMProvider do
    @moduledoc false
    def list_connects(_agent_id) do
      case SystemsRuntime.get_env(:salix_agent, :cap_test_im_mode, :empty) do
        :error ->
          {:error, :timeout}

        :empty ->
          {:ok, [%{"connect_id" => "internal", "provider" => "internal"}]}

        {:providers, providers} ->
          connects =
            [%{"connect_id" => "internal", "provider" => "internal"}] ++
              Enum.map(providers, fn p -> %{"connect_id" => "imc_#{p}", "provider" => p} end)

          {:ok, connects}

        {:catalog, connects, _manuals, _unknown} ->
          {:ok, connects}
      end
    end

    def discovery_catalog(_agent_id, _context) do
      if ref = SystemsRuntime.get_env(:salix_agent, :cap_test_counters) do
        :atomics.add(ref, 1, 1)
      end

      case SystemsRuntime.get_env(:salix_agent, :cap_test_im_mode, :empty) do
        :error ->
          {:error, :timeout}

        :empty ->
          {:ok,
           %{
             connects: [%{"connect_id" => "internal", "provider" => "internal"}],
             manuals: %{"internal" => default_manual("internal")},
             unknown_providers: []
           }}

        {:providers, providers} ->
          connects =
            [%{"connect_id" => "internal", "provider" => "internal"}] ++
              Enum.map(providers, fn p -> %{"connect_id" => "imc_#{p}", "provider" => p} end)

          manuals =
            Map.new(["internal" | providers], fn p -> {p, default_manual(p)} end)

          {:ok, %{connects: connects, manuals: manuals, unknown_providers: []}}

        {:catalog, connects, manuals, unknown_providers} ->
          {:ok, %{connects: connects, manuals: manuals, unknown_providers: unknown_providers}}
      end
    end

    def group_providers(_agent_id), do: {:ok, ["slack"]}

    def provider_manual(provider), do: {:ok, default_manual(provider)}

    defp default_manual(provider) do
      %{
        "apis" => [
          %{
            "name" => "send_message",
            "description" => "Send via #{provider}",
            "safety" => "write"
          }
        ]
      }
    end
  end

  defmodule FakeIMLegacyProvider do
    @moduledoc false
    def list_connects(_agent_id) do
      {:ok,
       [
         %{"connect_id" => "internal", "provider" => "internal"},
         %{"connect_id" => "imc_feishu", "provider" => "feishu"}
       ]}
    end

    def group_providers(_agent_id), do: {:ok, ["slack"]}

    def provider_manual(provider) do
      {:ok, %{"apis" => [%{"name" => "send_message", "description" => "Send via #{provider}"}]}}
    end
  end

  defmodule FakePluginCatalogAdapter do
    @moduledoc false
    def router_catalog(%{tenant_id: "ten_guard", group_id: "grp_guard"}) do
      {:ok,
       %{
         "installed" => [%{"id" => "slack", "name" => "Slack", "summary" => "Slack workspace."}],
         "uninstalled" => [
           %{
             "id" => "notion",
             "name" => "Notion",
             "summary" => "Pages and databases.",
             "device_local" => false
           }
         ]
       }}
    end
  end

  defp baseline_messages(delta) do
    delta
    |> ContextProviders.model_messages()
    |> Enum.filter(&(&1.type == "capability_baseline"))
  end

  defp guidance_messages(delta) do
    delta
    |> ContextProviders.model_messages()
    |> Enum.filter(&(&1.type == "runtime_guidance"))
  end

  defp adopt(session, delta) do
    Map.put(session, "context_provider_states", ContextProviders.adopted_provider_state(delta))
  end

  defp slack_mcp_config(opts \\ []) do
    mcp_rev = Keyword.get(opts, :mcp_rev, "mcp-rev-1")
    im_providers = Keyword.get(opts, :im_providers, ["internal"])
    im_unknown = Keyword.get(opts, :im_unknown_providers, [])
    enabled_plugins = Keyword.get(opts, :enabled_plugins, ["core-runtime", "slack"])

    mcp_bindings =
      Keyword.get(opts, :mcp_bindings, [
        %{"alias" => "slack", "enabled" => true, "status" => "connected"}
      ])

    mcp_entries =
      Keyword.get(opts, :mcp_entries, [
        %{"name" => "mcp.slack.post_message", "callable" => true},
        %{"name" => "mcp.slack.list_channels", "callable" => true}
      ])

    plugin_projection = %{
      "revision" => Keyword.get(opts, :plugin_rev, "plug-rev-1"),
      "enabled_plugin_ids" => enabled_plugins
    }

    mcp_provider_state = %{
      "revision" => mcp_rev,
      "bindings" => mcp_bindings
    }

    tool_disclosure = Keyword.get(opts, :tool_disclosure)

    signals =
      CapabilityBaselineContext.build_signals(
        plugin_projection: plugin_projection,
        im_status: Keyword.get(opts, :im_status, :ok),
        im_providers: im_providers,
        im_unknown_providers: im_unknown,
        mcp_status: Keyword.get(opts, :mcp_status, :ok),
        mcp_provider_state: mcp_provider_state,
        mcp_entries: mcp_entries,
        tool_disclosure: tool_disclosure
      )

    %{
      plugin_projection: plugin_projection,
      plugin_projection_revision: plugin_projection["revision"],
      mcp_provider_state: mcp_provider_state,
      tool_disclosure: tool_disclosure,
      capability_baseline: signals
    }
  end

  describe "per-generation capability baseline continuity (3 handovers + single-watermark)" do
    test "emits on gen 0, stays silent on gen 0 turn 2, re-emits once per handover gen 1..3 and single-watermark changes, and deduplicates intra-gen mcp_delta" do
      config = slack_mcp_config()

      agent_id = TestSupport.new_agent_id()
      session_id = SalixStore.Ids.new_session_id()
      session = InternalSession.new(agent_id, session_id)

      assert {:delta, d0} = ContextProviders.prepare_activation_delta(session, config)
      assert [b0] = baseline_messages(d0)
      assert b0.content_kind == "model_context"
      assert b0.type == "capability_baseline"
      assert guidance_messages(d0) == []

      gen0_adopted = %{
        "session_id" => session_id,
        "summary_sequence" => 0,
        "compacted_through" => InternalSession.compacted_through(session),
        "context_provider_states" => ContextProviders.adopted_provider_state(d0)
      }

      assert :none = ContextProviders.prepare_activation_delta(gen0_adopted, config)

      # 3 forced handovers (both summary_sequence and compacted_through advance).
      gen3_session =
        Enum.reduce([{1, 10}, {2, 24}, {3, 41}], gen0_adopted, fn {gen, watermark}, acc ->
          handed_over =
            acc
            |> Map.put("summary_sequence", gen)
            |> Map.put("compacted_through", watermark)

          assert {:delta, d_gen} = ContextProviders.prepare_activation_delta(handed_over, config)
          assert [_b_gen] = baseline_messages(d_gen)
          assert guidance_messages(d_gen) == []

          adopted_gen = adopt(handed_over, d_gen)
          assert :none = ContextProviders.prepare_activation_delta(adopted_gen, config)
          adopted_gen
        end)

      # Single-watermark advance (compacted_through changes while summary_sequence stays 3).
      compacted_only = Map.put(gen3_session, "compacted_through", 55)
      assert {:delta, d_wm} = ContextProviders.prepare_activation_delta(compacted_only, config)
      assert [_b_wm] = baseline_messages(d_wm)
      gen3_wm_adopted = adopt(compacted_only, d_wm)
      assert :none = ContextProviders.prepare_activation_delta(gen3_wm_adopted, config)

      # Intra-generation change: MCP revision + binding changed -> baseline refreshes
      # and suppresses redundant mcp_delta (no double emission in same round).
      changed_config =
        slack_mcp_config(
          mcp_rev: "mcp-rev-2",
          im_providers: ["internal", "feishu"],
          mcp_bindings: [
            %{"alias" => "slack", "enabled" => true, "status" => "connected"},
            %{"alias" => "linear", "enabled" => true, "status" => "connected"}
          ],
          mcp_entries: [
            %{"name" => "mcp.slack.post_message", "callable" => true},
            %{"name" => "mcp.slack.list_channels", "callable" => true},
            %{"name" => "mcp.linear.list_issues", "callable" => true}
          ]
        )

      assert {:delta, d_changed} =
               ContextProviders.prepare_activation_delta(gen3_wm_adopted, changed_config)

      assert [b_changed] = baseline_messages(d_changed)
      assert b_changed.type == "capability_baseline"
      assert guidance_messages(d_changed) == []

      settled = adopt(gen3_wm_adopted, d_changed)
      assert :none = ContextProviders.prepare_activation_delta(settled, changed_config)
    end
  end

  describe "hot RoundConfig refresh: IM/MCP changes, same-platform member<->bot switch, and single-read rebuild" do
    test "join_round_refresh rebuilds once on IM/MCP/member<->bot changes without double-reading discovery" do
      prev_im = SystemsRuntime.get_env(:salix_agent, :im_provider_mod)
      prev_im_mode = SystemsRuntime.get_env(:salix_agent, :cap_test_im_mode)
      prev_mcp = SystemsRuntime.get_env(:salix_agent, :mcp_provider_mod)
      prev_mcp_mode = SystemsRuntime.get_env(:salix_agent, :cap_test_mcp_mode)
      prev_counter = SystemsRuntime.get_env(:salix_agent, :cap_test_counters)

      on_exit(fn ->
        restore_env(:im_provider_mod, prev_im)
        restore_env(:cap_test_im_mode, prev_im_mode)
        restore_env(:mcp_provider_mod, prev_mcp)
        restore_env(:cap_test_mcp_mode, prev_mcp_mode)
        restore_env(:cap_test_counters, prev_counter)
      end)

      agent_id = TestSupport.new_agent_id()
      TestSupport.create_control_agent!(agent_id, %{"role" => "router"})

      SystemsRuntime.put_env(:salix_agent, :im_provider_mod, FakeIMProvider)
      SystemsRuntime.put_env(:salix_agent, :cap_test_im_mode, :empty)
      SystemsRuntime.put_env(:salix_agent, :mcp_provider_mod, FakeMCPSnapshotDynamic)
      SystemsRuntime.put_env(:salix_agent, :cap_test_mcp_mode, :error)

      assert {:ok, snap0} = RoundConfig.build_round_snapshot(agent_id, %{})
      assert snap0.session_config.capability_baseline["im_connects"]["status"] == "empty"
      assert snap0.session_config.capability_baseline["mcp"]["status"] == "unknown"

      # Recovery from MCP failure + Feishu member-only connect added.
      member_only_manual = %{"apis" => [%{"name" => "fetch_doc", "description" => "Read doc"}]}

      member_and_bot_manual = %{
        "apis" => [
          %{"name" => "fetch_doc", "description" => "Read doc"},
          %{"name" => "send_message", "description" => "Send as bot"}
        ]
      }

      feishu_connect = %{
        "connect_id" => "feishu-member",
        "provider" => "feishu",
        "member_only" => true
      }

      internal_connect = %{"connect_id" => "internal", "provider" => "internal"}

      SystemsRuntime.put_env(
        :salix_agent,
        :cap_test_im_mode,
        {:catalog, [internal_connect, feishu_connect],
         %{"internal" => %{"apis" => []}, "feishu" => member_only_manual}, []}
      )

      counters = :atomics.new(2, [])
      SystemsRuntime.put_env(:salix_agent, :cap_test_mcp_mode, {:ready, "linear", "rev-1"})
      SystemsRuntime.put_env(:salix_agent, :cap_test_counters, counters)

      assert {:ok, snap1} = RoundConfig.join_round_refresh(agent_id, snap0, %{})
      assert snap1.session_config.capability_baseline["im_connects"]["status"] == "ready"
      assert snap1.session_config.capability_baseline["im_connects"]["providers"] == ["feishu"]
      assert snap1.session_config.capability_baseline["mcp"]["status"] == "ready"

      # Degraded snapshot rebuilt immediately with single IM & MCP read each.
      assert :atomics.get(counters, 1) == 1
      assert :atomics.get(counters, 2) == 1

      # Healthy warm hit does ZERO per-round IM/MCP scans (preserves 2s TTL cache contract).
      :atomics.put(counters, 1, 0)
      :atomics.put(counters, 2, 0)

      assert {:ok, snap1_warm} = RoundConfig.join_round_refresh(agent_id, snap1, %{})
      assert snap1_warm.config_inputs.im_op_digest == snap1.config_inputs.im_op_digest
      assert :atomics.get(counters, 1) == 0
      assert :atomics.get(counters, 2) == 0

      # Full rebuild after TTL reflects member-only -> member+bot operation digest & tools.
      SystemsRuntime.put_env(
        :salix_agent,
        :cap_test_im_mode,
        {:catalog,
         [
           internal_connect,
           feishu_connect,
           %{"connect_id" => "imc_feishu", "provider" => "feishu"}
         ], %{"internal" => %{"apis" => []}, "feishu" => member_and_bot_manual}, []}
      )

      assert {:ok, snap2} = RoundConfig.build_round_snapshot(agent_id, %{})
      assert snap2.config_inputs.im_op_digest != snap1.config_inputs.im_op_digest

      assert Enum.any?(
               snap2.session_config.tool_disclosure["tools"],
               &(&1["name"] == "im_api.feishu.send_message")
             )

      # Reverse switch: member+bot -> member-only removes im_api.feishu.send_message.
      SystemsRuntime.put_env(
        :salix_agent,
        :cap_test_im_mode,
        {:catalog, [internal_connect, feishu_connect],
         %{"internal" => %{"apis" => []}, "feishu" => member_only_manual}, []}
      )

      assert {:ok, snap3} = RoundConfig.build_round_snapshot(agent_id, %{})
      assert snap3.config_inputs.im_op_digest == snap1.config_inputs.im_op_digest

      refute Enum.any?(
               snap3.session_config.tool_disclosure["tools"],
               &(&1["name"] == "im_api.feishu.send_message")
             )
    end
  end

  describe "honest readiness states, policy isolation, per-platform IM errors, and per-section budgets" do
    test "MCP and IM seams distinguish ready, empty, unknown, and group_providers separation" do
      prev_mcp = SystemsRuntime.get_env(:salix_agent, :mcp_provider_mod)
      prev_im = SystemsRuntime.get_env(:salix_agent, :im_provider_mod)
      prev_im_mode = SystemsRuntime.get_env(:salix_agent, :cap_test_im_mode)

      on_exit(fn ->
        restore_env(:mcp_provider_mod, prev_mcp)
        restore_env(:im_provider_mod, prev_im)
        restore_env(:cap_test_im_mode, prev_im_mode)
      end)

      ctx = %{agent_id: "agt_honest_1"}

      # 1. Legacy IM provider with group_providers("slack") separates connect_providers from group_providers.
      SystemsRuntime.put_env(:salix_agent, :mcp_provider_mod, FakeMCPReady)
      SystemsRuntime.put_env(:salix_agent, :im_provider_mod, FakeIMLegacyProvider)

      assert {:ok, mcp_state, mcp_entries} = MCP.snapshot_with_status(ctx)

      assert {:ok, im_entries, im_providers, []} =
               ImRouter.dynamic_disclosure_entries_with_status(ctx)

      assert im_providers == ["feishu", "internal"]
      assert Enum.any?(im_entries, &String.starts_with?(&1["name"], "im_api.slack."))

      ready_signals =
        CapabilityBaselineContext.build_signals(
          plugin_projection: %{"enabled_plugin_ids" => ["slack"]},
          im_status: :ok,
          im_providers: im_providers,
          im_entries: im_entries,
          mcp_status: :ok,
          mcp_provider_state: mcp_state,
          mcp_entries: mcp_entries
        )

      assert ready_signals["plugins"]["status"] == "ready"
      assert ready_signals["im_connects"]["status"] == "ready"
      assert ready_signals["im_connects"]["providers"] == ["feishu"]
      assert ready_signals["mcp"]["status"] == "ready"

      # 2. Per-platform IM error isolation: feishu unknown does NOT poison confirmed lark.
      SystemsRuntime.put_env(:salix_agent, :im_provider_mod, FakeIMProvider)

      SystemsRuntime.put_env(
        :salix_agent,
        :cap_test_im_mode,
        {:catalog,
         [
           %{"connect_id" => "internal", "provider" => "internal"},
           %{"connect_id" => "imc_lark", "provider" => "lark"}
         ],
         %{
           "internal" => %{"apis" => []},
           "lark" => %{"apis" => [%{"name" => "send_message", "description" => "Send via lark"}]}
         }, ["feishu"]}
      )

      assert {:ok, _entries, ["internal", "lark"], ["feishu"]} =
               ImRouter.dynamic_disclosure_entries_with_status(ctx)

      isolated_signals =
        CapabilityBaselineContext.build_signals(
          plugin_projection: %{"enabled_plugin_ids" => ["lark", "feishu"]},
          im_status: :ok,
          im_providers: ["internal", "lark"],
          im_unknown_providers: ["feishu"],
          mcp_status: :ok,
          mcp_provider_state: %{"revision" => "r0", "bindings" => []},
          mcp_entries: []
        )

      assert isolated_signals["im_connects"]["status"] == "ready"
      assert isolated_signals["im_connects"]["providers"] == ["lark"]
      assert isolated_signals["im_connects"]["unknown_providers"] == ["feishu"]

      isolated_config = %{capability_baseline: isolated_signals}

      assert MiniskillSelector.capability_satisfied?(
               %{"requires_capability" => ["im_connect:lark"]},
               isolated_config
             )

      refute MiniskillSelector.capability_satisfied?(
               %{"requires_capability" => ["im_connect:feishu"]},
               isolated_config
             )

      # 2b. Overlapping same-platform delegated unknown: telegram has both a healthy connect
      # and a delegated read failure -> ImRouter + CapabilityBaselineContext preserve both
      # ready connect and unknown_providers (reflected in fingerprint) until recovery.
      SystemsRuntime.put_env(
        :salix_agent,
        :cap_test_im_mode,
        {:catalog,
         [
           %{"connect_id" => "internal", "provider" => "internal"},
           %{"connect_id" => "imc_tg", "provider" => "telegram"}
         ],
         %{
           "internal" => %{"apis" => []},
           "telegram" => %{"apis" => [%{"name" => "get_chat_history", "description" => "Read"}]}
         }, ["telegram"]}
      )

      assert {:ok, tg_entries, ["internal", "telegram"], ["telegram"]} =
               ImRouter.dynamic_disclosure_entries_with_status(ctx)

      overlap_signals =
        CapabilityBaselineContext.build_signals(
          plugin_projection: %{"enabled_plugin_ids" => ["telegram"]},
          im_status: :ok,
          im_providers: ["internal", "telegram"],
          im_unknown_providers: ["telegram"],
          im_entries: tg_entries,
          mcp_status: :ok,
          mcp_provider_state: %{"revision" => "r0", "bindings" => []},
          mcp_entries: []
        )

      assert overlap_signals["im_connects"]["status"] == "ready"
      assert overlap_signals["im_connects"]["providers"] == ["telegram"]
      assert overlap_signals["im_connects"]["unknown_providers"] == ["telegram"]

      assert MiniskillSelector.capability_satisfied?(
               %{"requires_capability" => ["im_connect:telegram"]},
               %{capability_baseline: overlap_signals}
             )

      recovered_signals =
        CapabilityBaselineContext.build_signals(
          plugin_projection: %{"enabled_plugin_ids" => ["telegram"]},
          im_status: :ok,
          im_providers: ["internal", "telegram"],
          im_unknown_providers: [],
          im_entries: tg_entries,
          mcp_status: :ok,
          mcp_provider_state: %{"revision" => "r0", "bindings" => []},
          mcp_entries: []
        )

      assert recovered_signals["im_connects"]["unknown_providers"] == []

      {[_overlap_msg], overlap_state} =
        CapabilityBaselineContext.prepare(%{}, %{capability_baseline: overlap_signals}, %{})

      {[_recovered_msg], recovered_state} =
        CapabilityBaselineContext.prepare(
          %{},
          %{capability_baseline: recovered_signals},
          overlap_state
        )

      assert overlap_state["fingerprint"] != recovered_state["fingerprint"]

      # 3. Unknown state when providers fail / nil.
      SystemsRuntime.put_env(:salix_agent, :mcp_provider_mod, FakeMCPFailing)
      SystemsRuntime.put_env(:salix_agent, :cap_test_im_mode, :error)

      assert {:unavailable, %{}, []} = MCP.snapshot_with_status(ctx)
      assert {:unavailable, [], [], []} = ImRouter.dynamic_disclosure_entries_with_status(ctx)

      unknown_signals =
        CapabilityBaselineContext.build_signals(
          plugin_projection: nil,
          im_status: :unavailable,
          mcp_status: :unavailable
        )

      assert unknown_signals["plugins"]["status"] == "unknown"
      assert unknown_signals["im_connects"]["status"] == "unknown"
      assert unknown_signals["im_connects"]["providers"] == []
      assert unknown_signals["mcp"]["status"] == "unknown"
      assert unknown_signals["mcp"]["bindings"] == []

      unknown_text = CapabilityBaselineContext.render_content(unknown_signals)
      assert String.valid?(unknown_text)
      assert byte_size(unknown_text) <= 2048
    end

    test "disabled or zero-callable-tool MCP bindings are configured (not ready) and fail mcp:<name> gating" do
      signals =
        CapabilityBaselineContext.build_signals(
          plugin_projection: %{"enabled_plugin_ids" => ["slack"]},
          im_status: :ok,
          im_providers: ["internal"],
          mcp_status: :ok,
          mcp_provider_state: %{
            "revision" => "mcp-disabled",
            "bindings" => [
              %{"alias" => "slack", "enabled" => false, "status" => "disabled"},
              %{"alias" => "notion", "enabled" => true, "status" => "connected"}
            ]
          },
          mcp_entries: [
            %{"name" => "mcp.slack.post_message", "callable" => false},
            %{"name" => "mcp.notion.search"}
          ],
          tool_disclosure: %{
            "tools" => [
              %{"name" => "mcp.list", "callable" => true},
              %{"name" => "mcp.slack.post_message", "callable" => false}
            ]
          }
        )

      assert signals["mcp"]["status"] == "configured"
      assert Enum.all?(signals["mcp"]["bindings"], &(&1["tool_count"] == 0))

      config = %{capability_baseline: signals}

      refute MiniskillSelector.capability_satisfied?(
               %{"requires_capability" => ["mcp:slack"]},
               config
             )

      refute MiniskillSelector.capability_satisfied?(
               %{"requires_capability" => ["mcp:notion"]},
               config
             )
    end

    test "CrossSwarmAskPolicy isolates MCP/IM across ContextProviders fresh, legacy baseline, and delta paths" do
      read_only_disclosure = %{
        "revision" => "disc-ro",
        "tools" => [
          %{"name" => "help", "callable" => true},
          %{"name" => "fs.read_file", "callable" => true},
          %{"name" => "im_api.internal.send_message", "callable" => true}
        ]
      }

      signals =
        CapabilityBaselineContext.build_signals(
          plugin_projection: %{"enabled_plugin_ids" => ["core-runtime", "feishu", "slack"]},
          im_status: :ok,
          im_providers: ["internal", "feishu"],
          mcp_status: :ok,
          mcp_provider_state: %{},
          mcp_entries: [],
          tool_disclosure: read_only_disclosure
        )

      assert signals["im_connects"]["status"] == "omitted"
      assert signals["mcp"]["status"] == "omitted"
      assert signals["im_connects"]["discovery_callable"] == false
      assert signals["mcp"]["discovery_callable"] == false

      config = %{
        tool_disclosure: read_only_disclosure,
        tool_disclosure_revision: "disc-ro",
        mcp_provider_state: %{},
        capability_baseline: signals
      }

      # 1. Fresh session via ContextProviders.prepare_activation_delta/2
      assert {:delta, d_fresh} = ContextProviders.prepare_activation_delta(%{}, config)
      assert [b_fresh] = baseline_messages(d_fresh)
      refute b_fresh.content =~ "mcp.list"
      refute b_fresh.content =~ "im.connects_list"
      assert guidance_messages(d_fresh) == []

      # 2. Legacy session (model_context.version != 1) hits baseline_messages/2 without leaking mcp.list
      legacy_session = %{
        "context_provider_states" => %{
          "migration_notice" => %{"version" => MigrationNotice.version()}
        },
        "messages" => [%{"role" => "assistant", "content" => "earlier"}]
      }

      assert {:delta, d_legacy} =
               ContextProviders.prepare_activation_delta(legacy_session, config)

      for msg <- ContextProviders.model_messages(d_legacy) do
        refute msg.content =~ "mcp.list"
        refute msg.content =~ "im.connects_list"
      end

      # 3. Plugin delta round under CrossSwarmAskPolicy omits disallowed MCP/IM scopes.
      assert ContextProviders.plugin_delta_scopes(read_only_disclosure) == [
               :tools,
               :skills,
               :oauth
             ]

      adopted_ro =
        adopt(%{}, d_fresh)
        |> put_in(
          ["context_provider_states", "plugins"],
          %{"revision" => "p1", "enabled_plugin_ids" => ["core-runtime"]}
        )

      delta_config =
        Map.put(config, :plugin_projection, %{
          "revision" => "p2",
          "enabled_plugin_ids" => ["core-runtime", "slack"]
        })

      assert {:delta, d_plugin} =
               ContextProviders.prepare_activation_delta(adopted_ro, delta_config)

      assert [g_plugin] = guidance_messages(d_plugin)
      assert g_plugin.type == "runtime_guidance"
      assert "plugins" in (d_plugin.messages |> hd() |> get_in(["source_refs", "providers"]))
    end

    test "mcp_discovery_callable_in_disclosure? requires exact mcp.list callable: true" do
      without_list = %{
        "tools" => [
          %{"name" => "mcp.slack.post_message", "callable" => true},
          %{"name" => "mcp.list", "callable" => false}
        ]
      }

      assert CapabilityBaselineContext.mcp_allowed_in_disclosure?(without_list)
      refute CapabilityBaselineContext.mcp_discovery_callable_in_disclosure?(without_list)

      with_list = %{
        "tools" => [
          %{"name" => "mcp.list", "callable" => true}
        ]
      }

      assert CapabilityBaselineContext.mcp_discovery_callable_in_disclosure?(with_list)
    end

    test "PrivacyCftPolicy allows specific IM chat reads while hiding im.connects_list discovery hint" do
      privacy_disclosure = %{
        "revision" => "disc-priv",
        "tools" => [
          %{"name" => "help", "callable" => true},
          %{"name" => "im_api.feishu.get_chat_history", "callable" => true}
        ]
      }

      signals =
        CapabilityBaselineContext.build_signals(
          plugin_projection: %{"enabled_plugin_ids" => ["core-runtime", "feishu"]},
          im_status: :ok,
          im_providers: ["internal", "feishu"],
          mcp_status: :ok,
          mcp_provider_state: %{},
          mcp_entries: [],
          tool_disclosure: privacy_disclosure
        )

      assert signals["im_connects"]["status"] == "ready"
      assert signals["im_connects"]["providers"] == ["feishu"]
      assert signals["im_connects"]["discovery_callable"] == false
      assert signals["mcp"]["status"] == "omitted"

      config = %{
        tool_disclosure: privacy_disclosure,
        mcp_provider_state: %{},
        capability_baseline: signals
      }

      assert {:delta, delta} = ContextProviders.prepare_activation_delta(%{}, config)
      assert [baseline] = baseline_messages(delta)
      refute baseline.content =~ "im.connects_list"
      refute baseline.content =~ "mcp.list"
    end

    test "per-section UTF-8 byte budgets prevent 40 long plugin names from crowding out MCP or IM sections" do
      long_alias = String.duplicate("飞书工作区", 20)
      truncated_alias = CapabilityBaselineContext.truncate_utf8_bytes(long_alias, 64)
      assert String.valid?(truncated_alias)
      assert byte_size(truncated_alias) <= 64

      signals =
        CapabilityBaselineContext.build_signals(
          plugin_projection: %{
            "enabled_plugin_ids" =>
              for(i <- 1..40, do: "plugin-#{i}-" <> String.duplicate("插件", 15))
          },
          im_status: :ok,
          im_providers: ["internal", "feishu"],
          mcp_status: :ok,
          mcp_provider_state: %{
            "revision" => "r-big",
            "bindings" => [%{"alias" => "slack", "enabled" => true, "status" => "connected"}]
          },
          mcp_entries: [%{"name" => "mcp.slack.post_message", "callable" => true}]
        )

      rendered = CapabilityBaselineContext.render_content(signals)
      assert signals["plugins"]["status"] == "ready"
      assert signals["im_connects"]["status"] == "ready"
      assert signals["mcp"]["status"] == "ready"
      assert String.valid?(rendered)
      assert byte_size(rendered) <= 2048
      assert rendered =~ "feishu"
      assert rendered =~ "slack"
    end
  end

  describe "mcp_delta zero-baseline fix" do
    test "emits MCP notice when known mcp revision is missing and no capability_baseline was emitted" do
      session = %{
        "context_provider_states" => %{
          "model_context" => %{"version" => 1},
          "migration_notice" => %{"version" => MigrationNotice.version()}
        },
        "messages" => [%{"role" => "assistant", "content" => "earlier"}]
      }

      config = %{
        mcp_provider_state: %{
          "revision" => "mcp-rev-1",
          "bindings" => [%{"alias" => "slack", "enabled" => true}]
        }
      }

      assert {:delta, delta} = ContextProviders.prepare_activation_delta(session, config)
      assert [guidance] = guidance_messages(delta)
      assert guidance.type == "runtime_guidance"
      assert "mcp" in (delta.messages |> hd() |> get_in(["source_refs", "providers"]))

      adopted = adopt(session, delta)
      assert :none = ContextProviders.prepare_activation_delta(adopted, config)

      config2 = %{
        mcp_provider_state: %{
          "revision" => "mcp-rev-2",
          "bindings" => [
            %{"alias" => "slack", "enabled" => true},
            %{"alias" => "github", "enabled" => true}
          ]
        }
      }

      assert {:delta, delta2} = ContextProviders.prepare_activation_delta(adopted, config2)
      assert [_guidance2] = guidance_messages(delta2)
    end

    test "does not emit zero-baseline mcp_delta when bindings list is explicitly empty" do
      session = %{
        "context_provider_states" => %{
          "model_context" => %{"version" => 1},
          "migration_notice" => %{"version" => MigrationNotice.version()}
        }
      }

      config = %{
        mcp_provider_state: %{"revision" => "mcp-rev-empty", "bindings" => []}
      }

      assert {:delta, delta} = ContextProviders.prepare_activation_delta(session, config)
      assert guidance_messages(delta) == []
    end
  end

  describe "MiniskillSelector capability gating, Feishu/Lark symmetry, and DependencyJob finish/2 re-selection" do
    setup do
      DecideFixture.start_provider()
      DecideFixture.put_env(:llm_metering_mod, DecideFixture.Meter)
      DecideFixture.put_env(:event_archive_mod, DecideFixture.Archive)
      DecideFixture.put_env(:decide_test_pid, SystemsRuntime.Proc.self())
      DecideFixture.put_env(:decide_test_deny, false)

      prev_s3 = SystemsRuntime.get_env(:salix_store, :s3_backend)
      SystemsRuntime.put_env(:salix_store, :s3_backend, S3.Fake)
      start_supervised!(S3.Fake)

      root = Path.expand("../../../../resources/salix-system-files/skills", __DIR__)
      prev_builtin = SystemsRuntime.get_env(:salix_agent, :builtin_skills_path)
      SystemsRuntime.put_env(:salix_agent, :builtin_skills_path, root)
      SystemsRuntime.PersistentTerm.erase({BuiltinSkills, :snapshot})

      on_exit(fn ->
        SystemsRuntime.put_env(:salix_store, :s3_backend, prev_s3)
        restore_env(:builtin_skills_path, prev_builtin)
        SystemsRuntime.PersistentTerm.erase({BuiltinSkills, :snapshot})
      end)

      agent = TestSupport.new_agent_id()
      group = SalixStore.Ids.group_id_from_agent!(agent)
      tenant = SalixStore.Ids.tenant_id_from_group!(group)
      session_id = SalixStore.Ids.new_session_id()

      %{
        ctx: %{
          agent_id: agent,
          group_id: group,
          tenant_id: tenant,
          session_id: session_id
        }
      }
    end

    defp deliver_user_message(session, id, text) do
      InternalSession.apply_events(session, [
        %{
          "type" => "delivery",
          "message_id" => id,
          "from_queue" => true,
          "role" => "user",
          "content" => text,
          "source_message_id" => "msg-#{id}",
          "trusted_origin" => %{"provider" => "internal", "source_actor_type" => "user"},
          "created_at" => 1
        }
      ])
    end

    test "pure Slack workspace (even with default-enabled feishu/lark plugins) excludes feishu and lark from candidates",
         %{ctx: ctx} do
      assert {:ok, snapshot} = BuiltinSkills.snapshot()
      assert snapshot.skills["feishu"]["requires_capability"] == ["im_connect:feishu"]
      assert snapshot.skills["lark"]["requires_capability"] == ["im_connect:lark"]

      custom_miniskill = %{
        "skill_id" => "custom-note-helper",
        "name" => "custom-note-helper",
        "description" => "Format short personal reminders.",
        "activation" => "per-message"
      }

      projection = %{
        revision: "skill-rev-1",
        skills: [snapshot.skills["feishu"], snapshot.skills["lark"], custom_miniskill]
      }

      config =
        slack_mcp_config(
          im_providers: ["internal"],
          enabled_plugins: ["core-runtime", "feishu", "lark", "slack"]
        )
        |> Map.merge(%{
          tenant_id: ctx.tenant_id,
          group_id: ctx.group_id,
          skill_projection_revision: "skill-rev-1",
          miniskill_projection: projection
        })

      eligible_ids =
        projection
        |> MiniskillSelector.eligible_per_message_skills(config)
        |> Enum.map(& &1["skill_id"])

      assert eligible_ids == ["custom-note-helper"]

      session =
        InternalSession.new(ctx.agent_id, ctx.session_id)
        |> deliver_user_message(1, "帮我给 lin@example.com 发一条消息")

      pending =
        MiniskillSelector.start(
          session,
          config,
          ctx.agent_id,
          ctx.session_id,
          SystemsClock.monotonic_time(:millisecond) + 2_000
        )

      event = MiniskillSelector.finish(pending, config)
      assert_received {:decision_request, _, _, sent}
      sent_names = Enum.map(sent["state"]["miniskills"], & &1["name"])
      refute "feishu" in sent_names
      refute "lark" in sent_names
      assert "custom-note-helper" in sent_names

      selected_ids =
        event["selection"]["inputs"]
        |> Enum.flat_map(& &1["skills"])
        |> Enum.map(& &1["skill_id"])

      refute "feishu" in selected_ids
      refute "lark" in selected_ids
    end

    test "Feishu and Lark pass capability gate symmetrically when their respective IM connect is active",
         %{ctx: ctx} do
      assert {:ok, snapshot} = BuiltinSkills.snapshot()

      projection = %{
        revision: "skill-rev-sym",
        skills: [snapshot.skills["feishu"], snapshot.skills["lark"]]
      }

      for {active, inactive} <- [{"feishu", "lark"}, {"lark", "feishu"}] do
        config =
          slack_mcp_config(im_providers: ["internal", active])
          |> Map.merge(%{
            tenant_id: ctx.tenant_id,
            group_id: ctx.group_id,
            skill_projection_revision: "skill-rev-sym",
            miniskill_projection: projection
          })

        eligible_ids =
          projection
          |> MiniskillSelector.eligible_per_message_skills(config)
          |> Enum.map(& &1["skill_id"])

        assert eligible_ids == [active]
        refute inactive in eligible_ids
      end

      unknown_config =
        slack_mcp_config(im_status: :unavailable)
        |> Map.merge(%{
          tenant_id: ctx.tenant_id,
          group_id: ctx.group_id,
          skill_projection_revision: "skill-rev-sym",
          miniskill_projection: projection
        })

      assert MiniskillSelector.eligible_per_message_skills(projection, unknown_config) == []
    end

    test "finish/2 re-prunes revoked capabilities, re-selects newly available skills via DependencyJob, and enforces deadline",
         %{ctx: ctx} do
      assert {:ok, snapshot} = BuiltinSkills.snapshot()

      for provider <- ["feishu", "lark"] do
        projection = %{
          revision: "skill-rev-prune",
          skills: [snapshot.skills[provider]]
        }

        with_cap =
          slack_mcp_config(im_providers: ["internal", provider])
          |> Map.merge(%{
            tenant_id: ctx.tenant_id,
            group_id: ctx.group_id,
            skill_projection_revision: "skill-rev-prune",
            miniskill_projection: projection
          })

        without_cap =
          slack_mcp_config(im_providers: ["internal"])
          |> Map.merge(%{
            tenant_id: ctx.tenant_id,
            group_id: ctx.group_id,
            skill_projection_revision: "skill-rev-prune",
            miniskill_projection: projection
          })

        session =
          InternalSession.new(ctx.agent_id, ctx.session_id)
          |> deliver_user_message(1, "Send a #{provider} message to lin@example.com")

        # 1. Revoked between start/5 and finish/2 -> pruned to no_match, 0 runtime messages.
        pending_revoked =
          MiniskillSelector.start(
            session,
            with_cap,
            ctx.agent_id,
            ctx.session_id,
            SystemsClock.monotonic_time(:millisecond) + 2_000
          )

        event_revoked = MiniskillSelector.finish(pending_revoked, without_cap)
        assert [pruned] = event_revoked["selection"]["inputs"]
        assert pruned["skills"] == []
        assert pruned["outcome"] == "no_match"
        assert MiniskillSelector.runtime_messages(event_revoked, ctx.session_id, 2) == []

        # 2. Newly added between start/5 (no_candidates) and finish/2 -> re-selects via DependencyJob.
        pending_added =
          MiniskillSelector.start(
            session,
            without_cap,
            ctx.agent_id,
            ctx.session_id,
            SystemsClock.monotonic_time(:millisecond) + 2_000
          )

        assert pending_added.job == :no_candidates
        event_added = MiniskillSelector.finish(pending_added, with_cap)
        assert [reselected] = event_added["selection"]["inputs"]
        assert reselected["outcome"] == "selected"
        assert Enum.map(reselected["skills"], & &1["skill_id"]) == [provider]

        # 3. Past deadline on newly added candidate -> falls back to configuration_changed.
        expired_pending = %{
          pending_added
          | deadline: SystemsClock.monotonic_time(:millisecond) - 10
        }

        event_expired = MiniskillSelector.finish(expired_pending, with_cap)
        assert [expired] = event_expired["selection"]["inputs"]
        assert expired["outcome"] == "configuration_changed"
        assert expired["skills"] == []
      end
    end

    test "empty-catalog start/5 re-selects and records new revision when refresh introduces a per-message skill",
         %{ctx: ctx} do
      {:ok, created} =
        SkillStore.prepare_group_create(ctx, %{
          "skill_id" => "custom-triage",
          "name" => "custom-triage",
          "content" =>
            "---\nname: custom-triage\ndescription: Triage build failures.\nactivation: per-message\n---\nCheck logs."
        })

      empty_config =
        slack_mcp_config(im_providers: ["internal"])
        |> Map.merge(%{
          tenant_id: ctx.tenant_id,
          group_id: ctx.group_id,
          skill_projection_revision: "rev-empty",
          miniskill_projection: %{revision: "rev-empty", skills: []}
        })

      updated_config =
        slack_mcp_config(im_providers: ["internal"])
        |> Map.merge(%{
          tenant_id: ctx.tenant_id,
          group_id: ctx.group_id,
          skill_projection_revision: "rev-added",
          miniskill_projection: %{revision: "rev-added", skills: [created["skill"]]}
        })

      session =
        InternalSession.new(ctx.agent_id, ctx.session_id)
        |> deliver_user_message(1, "Please triage the build failure")

      pending =
        MiniskillSelector.start(
          session,
          empty_config,
          ctx.agent_id,
          ctx.session_id,
          SystemsClock.monotonic_time(:millisecond) + 2_000
        )

      assert pending.job == :no_candidates
      event = MiniskillSelector.finish(pending, updated_config)
      assert event["selection"]["revision"] == "rev-added"
      assert [msg] = MiniskillSelector.runtime_messages(event, ctx.session_id, 2)
      assert msg["runtime_message_type"] == "miniskill_selection"
      assert msg["no_wake"] == true
      assert msg["content"] =~ "/.runtime/skills/custom-triage/SKILL.md"

      # When re-selection fails inside DependencyJob (e.g., unavailable/timeout),
      # finish/2 normalizes the input outcome to configuration_changed using a fresh pending & deadline.
      prev_decide = SystemsRuntime.get_env(:salix_agent, :decide)

      SystemsRuntime.put_env(
        :salix_agent,
        :decide,
        Keyword.put(prev_decide, :endpoint, "http://127.0.0.1:1/v1/systemone")
      )

      on_exit(fn -> restore_env(:decide, prev_decide) end)

      fresh_pending =
        MiniskillSelector.start(
          session,
          empty_config,
          ctx.agent_id,
          ctx.session_id,
          SystemsClock.monotonic_time(:millisecond) + 5_000
        )

      assert fresh_pending.job == :no_candidates
      unavailable_event = MiniskillSelector.finish(fresh_pending, updated_config)
      assert [unavailable_input] = unavailable_event["selection"]["inputs"]
      assert unavailable_input["outcome"] == "configuration_changed"
      assert unavailable_input["skills"] == []
    end

    test "fallback capability_satisfied? without capability_baseline respects tool_disclosure callable policy" do
      restricted_config = %{
        mcp_provider_state: %{
          "bindings" => [%{"alias" => "slack", "enabled" => true}]
        },
        tool_disclosure: %{
          "tools" => [
            %{"name" => "mcp.slack.post_message", "callable" => false}
          ]
        }
      }

      refute MiniskillSelector.capability_satisfied?(
               %{"requires_capability" => ["mcp:slack"]},
               restricted_config
             )

      allowed_config = %{
        mcp_provider_state: %{
          "bindings" => [%{"alias" => "slack", "enabled" => true}]
        },
        tool_disclosure: %{
          "tools" => [
            %{"name" => "mcp.slack.post_message", "callable" => true}
          ]
        }
      }

      assert MiniskillSelector.capability_satisfied?(
               %{"requires_capability" => ["mcp:slack"]},
               allowed_config
             )
    end
  end

  describe "contract preservation (im.connects_list, PluginCatalogContext, SkillFrontmatter)" do
    test "im.connects_list and PluginCatalogContext keep their existing contracts alongside CapabilityBaselineContext" do
      prev_im = SystemsRuntime.get_env(:salix_agent, :im_provider_mod)
      prev_im_mode = SystemsRuntime.get_env(:salix_agent, :cap_test_im_mode)
      prev_adapter = SystemsRuntime.get_env(:salix_agent, :plugin_install_adapter_mod)

      on_exit(fn ->
        restore_env(:im_provider_mod, prev_im)
        restore_env(:cap_test_im_mode, prev_im_mode)
        restore_env(:plugin_install_adapter_mod, prev_adapter)
      end)

      SystemsRuntime.put_env(:salix_agent, :im_provider_mod, FakeIMProvider)
      SystemsRuntime.put_env(:salix_agent, :cap_test_im_mode, {:providers, ["feishu"]})
      SystemsRuntime.put_env(:salix_agent, :plugin_install_adapter_mod, FakePluginCatalogAdapter)

      json = ImRouter.list_im_connects(%{}, %{agent_id: "agt_contract"})
      decoded = Jason.decode!(json)
      assert Enum.map(decoded["connects"], & &1["provider"]) == ["internal", "feishu"]

      router_config =
        slack_mcp_config(im_providers: ["internal", "feishu"])
        |> Map.merge(%{
          role: "router",
          tenant_id: "ten_guard",
          group_id: "grp_guard",
          tool_disclosure: %{
            "tools" => [
              %{"name" => "plugin.request_install", "callable" => true},
              %{"name" => "im.connects_list", "callable" => true},
              %{"name" => "im_api.feishu.send_message", "callable" => true},
              %{"name" => "mcp.list", "callable" => true},
              %{"name" => "mcp.slack.post_message", "callable" => true}
            ]
          }
        })

      assert {:delta, delta} = ContextProviders.prepare_activation_delta(%{}, router_config)
      assert [_baseline] = baseline_messages(delta)

      catalog_events =
        Enum.filter(delta.messages, fn msg ->
          "plugin_catalog" in get_in(msg, ["source_refs", "providers"])
        end)

      assert length(catalog_events) == 1
    end

    test "SkillFrontmatter parses inline, spaced-colon, indented, and unindented YAML lists and rejects malformed values" do
      assert {:ok, nil} = SkillFrontmatter.parse_builtin_requires_capability(nil)
      assert {:ok, nil} = SkillFrontmatter.parse_builtin_requires_capability("")
      assert {:ok, nil} = SkillFrontmatter.parse_builtin_requires_capability("[]")

      assert {:ok, ["im_connect:feishu", "plugin:feishu"]} =
               SkillFrontmatter.parse_builtin_requires_capability(
                 "im_connect: feishu, plugin : feishu, im_connect:feishu"
               )

      assert {:ok, ["mcp:slack", "tool:im_api.slack."]} =
               SkillFrontmatter.parse_builtin_requires_capability([
                 "MCP:Slack",
                 "tool:im_api.slack."
               ])

      for block <- [
            "requires_capability:\n  - im_connect: feishu\n  - plugin:feishu",
            "requires_capability:\n- im_connect:feishu\n- plugin:feishu"
          ] do
        parsed =
          SkillFrontmatter.parse(
            "---\nname: multi-cap\ndescription: Multiline list.\nactivation: per-message\n#{block}\n---\nBody\n"
          )

        assert {:ok, ["im_connect:feishu", "plugin:feishu"]} =
                 SkillFrontmatter.parse_builtin_requires_capability(parsed["requires_capability"])
      end

      assert {:error, _} = SkillFrontmatter.parse_builtin_requires_capability("unknown:foo")
      assert {:error, _} = SkillFrontmatter.parse_builtin_requires_capability("im_connect:")

      assert {:error, _} =
               SkillFrontmatter.parse_builtin_requires_capability("im_connect:foo bar")

      assert {:error, _} = SkillFrontmatter.parse_builtin_requires_capability(123)
    end
  end

  describe "Anthropic request body rendering with VerifiedKernel (#7804)" do
    defp anthropic_cfg do
      SalixVerifiedKernel.Provider.call(
        :config,
        {%{"model" => "claude-opus-5", "prompt_caching" => true}, "", ""}
      )
    end

    defp kernel_session(fields) do
      SalixVerifiedKernel.Session.new("agt_anthropic", "ses_anthropic")
      |> SalixVerifiedKernel.Session.export()
      |> Map.merge(fields)
      |> SalixVerifiedKernel.Session.open()
    end

    defp render_anthropic_request(session_handle, delta \\ nil) do
      body =
        SalixVerifiedKernel.Session.query(
          session_handle,
          :provider_dispatch,
          {delta, "anthropic", anthropic_cfg(), [], "stream"}
        )

      SalixVerifiedKernel.Provider.call(:normalize, body)
    end

    defp anthropic_text(%{"content" => content}) when is_binary(content), do: content

    defp anthropic_text(%{"content" => blocks}) when is_list(blocks) do
      Enum.map_join(blocks, "\n", fn
        %{"text" => text} when is_binary(text) -> text
        _ -> ""
      end)
    end

    defp anthropic_text(_), do: ""

    defp system_text(blocks) when is_list(blocks) do
      Enum.map_join(blocks, "\n", fn
        %{"text" => text} when is_binary(text) -> text
        _ -> ""
      end)
    end

    test "wakeup-only / runtime-only first round keeps capability_baseline out of Anthropic system and inside messages" do
      config = slack_mcp_config(im_providers: ["internal", "feishu"])
      assert {:delta, delta} = ContextProviders.prepare_activation_delta(%{}, config)
      assert [baseline] = baseline_messages(delta)
      assert baseline.type == "capability_baseline"
      assert baseline.content_kind == "model_context"

      # 1. Activation delta path on a wakeup-only session (no user messages yet).
      wakeup_session = kernel_session(%{system_prompt: "Static system prompt", messages: []})
      wire_delta = render_anthropic_request(wakeup_session, delta)

      assert [
               %{
                 "type" => "text",
                 "text" => "Static system prompt",
                 "cache_control" => %{"type" => "ephemeral"}
               }
             ] = wire_delta["system"]

      refute system_text(wire_delta["system"]) =~ baseline.content
      refute Enum.any?(wire_delta["messages"], &(&1["role"] == "system"))

      assert Enum.any?(
               wire_delta["messages"],
               &(&1["role"] == "user" and anthropic_text(&1) =~ baseline.content)
             )

      # 2. Committed runtime_message path when capability_baseline is the leading message.
      committed_msg = %{
        id: 1,
        role: "runtime",
        kind: "runtime_message",
        type: "capability_baseline",
        content_kind: "model_context",
        runtime_message_id: baseline.runtime_message_id,
        content: baseline.content
      }

      committed_session =
        kernel_session(%{system_prompt: "Static system prompt", messages: [committed_msg]})

      wire_committed = render_anthropic_request(committed_session)

      assert [
               %{
                 "type" => "text",
                 "text" => "Static system prompt",
                 "cache_control" => %{"type" => "ephemeral"}
               }
             ] = wire_committed["system"]

      refute system_text(wire_committed["system"]) =~ baseline.content
      refute Enum.any?(wire_committed["messages"], &(&1["role"] == "system"))

      assert Enum.any?(
               wire_committed["messages"],
               &(&1["role"] == "user" and anthropic_text(&1) =~ baseline.content)
             )
    end

    test "normal user round and post-handover gen 1 round keep static prompt and handover preamble in separate system blocks while capability_baseline stays in messages" do
      config = slack_mcp_config(im_providers: ["internal", "feishu"])
      assert {:delta, delta} = ContextProviders.prepare_activation_delta(%{}, config)
      assert [baseline] = baseline_messages(delta)

      # 1. Normal user round: single static system block, baseline stays in messages.
      user_msg = %{id: 1, role: "user", content: "Check my Slack channels."}

      user_session =
        kernel_session(%{system_prompt: "Static system prompt", messages: [user_msg]})

      wire_user = render_anthropic_request(user_session, delta)

      assert [
               %{
                 "type" => "text",
                 "text" => "Static system prompt",
                 "cache_control" => %{"type" => "ephemeral"}
               }
             ] = wire_user["system"]

      refute system_text(wire_user["system"]) =~ baseline.content
      refute Enum.any?(wire_user["messages"], &(&1["role"] == "system"))

      assert Enum.any?(
               wire_user["messages"],
               &(&1["role"] == "user" and anthropic_text(&1) =~ baseline.content)
             )

      # 2. Post-handover gen 1 first round (with handover preamble + gen 1 capability_baseline):
      # system contains [static_prompt (cached), handover_preamble (uncached)] and NEVER baseline.
      handover_preamble = "<context-handover>gen 1 summary for lin@example.com</context-handover>"

      gen1_session =
        kernel_session(%{
          system_prompt: "Static system prompt",
          summary: handover_preamble,
          summary_sequence: 1,
          compacted_through: 10,
          messages: [%{id: 11, role: "user", content: "Continue after handover."}]
        })

      assert {:delta, gen1_delta} =
               ContextProviders.prepare_activation_delta(
                 %{
                   "session_id" => "ses_anthropic",
                   "summary_sequence" => 1,
                   "compacted_through" => 10,
                   "context_provider_states" => ContextProviders.adopted_provider_state(delta)
                 },
                 config
               )

      assert [gen1_baseline] = baseline_messages(gen1_delta)
      wire_gen1 = render_anthropic_request(gen1_session, gen1_delta)

      assert [
               %{
                 "type" => "text",
                 "text" => "Static system prompt",
                 "cache_control" => %{"type" => "ephemeral"}
               },
               %{
                 "type" => "text",
                 "text" => ^handover_preamble
               } = preamble_block
             ] = wire_gen1["system"]

      refute Map.has_key?(preamble_block, "cache_control")
      refute system_text(wire_gen1["system"]) =~ gen1_baseline.content
      refute Enum.any?(wire_gen1["messages"], &(&1["role"] == "system"))

      assert Enum.any?(
               wire_gen1["messages"],
               &(&1["role"] == "user" and anthropic_text(&1) =~ gen1_baseline.content)
             )
    end
  end

  defp restore_env(key, nil), do: SystemsRuntime.delete_env(:salix_agent, key)
  defp restore_env(key, val), do: SystemsRuntime.put_env(:salix_agent, key, val)
end
