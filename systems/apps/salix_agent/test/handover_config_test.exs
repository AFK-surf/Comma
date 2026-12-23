defmodule SalixAgent.HandoverConfigTest do
  # The configuration a handover decision reads: the cache time to live of the
  # model a request runs, and an Agent record's own handover defaults on the
  # LLM options the runtime resolves for a Session.
  use SystemsClock.Case, async: false

  alias SalixAgent.{Handover, InternalSession, LlmResolver}
  alias SalixAgent.InternalSession.State

  defmodule AgentModelResolver do
    @behaviour SalixAgent.LlmResolver

    @impl true
    def resolve(agent_id), do: SalixAgent.AgentModel.resolve_llm_for_agent(agent_id)
  end

  test "a Claude model keeps the one-hour cache on a catalog route" do
    # A catalog route names no protocol; its Claude models run on Anthropic.
    assert Handover.cache_ttl_ms(%{"model" => "claude-opus-5", "base_url" => "catalog://"}) ==
             3_600_000

    assert Handover.cache_ttl_ms(%{"model" => "claude-opus-5", "protocol" => "anthropic"}) ==
             3_600_000

    assert Handover.cache_ttl_ms(%{"model" => "gpt-5", "base_url" => "catalog://"}) == 300_000
    assert Handover.cache_ttl_ms(%{"model" => "claude-opus-5", "protocol" => "openai"}) == 300_000

    assert Handover.cache_ttl_ms(%{
             "model" => "claude-opus-5",
             "base_url" => "catalog://",
             "prompt_cache_ttl" => "5m"
           }) == 300_000

    assert Handover.cache_ttl_ms(%{
             "model" => "claude-opus-5",
             "protocol" => "anthropic",
             "prompt_cache_ttl" => "5m"
           }) == 300_000

    assert Handover.cache_ttl_ms(%{
             "model" => "claude-opus-5",
             "protocol" => "anthropic",
             "prompt_cache_ttl" => "1h"
           }) == 3_600_000
  end

  test "AgentModel.with_handover defaults workers to 5m cache TTL without overriding Routers or explicit TTL" do
    worker =
      SalixAgent.AgentModel.with_handover(%{"model" => "claude-opus-5"}, %{"role" => "worker"})

    assert worker["prompt_cache_ttl"] == "5m"

    atom_worker =
      SalixAgent.AgentModel.with_handover(%{model: "claude-opus-5"}, %{"role" => "worker"})

    assert atom_worker[:prompt_cache_ttl] == "5m"
    refute Map.has_key?(atom_worker, "prompt_cache_ttl")

    explicit =
      SalixAgent.AgentModel.with_handover(
        %{"model" => "claude-opus-5", "prompt_cache_ttl" => "1h"},
        %{"role" => "worker"}
      )

    assert explicit["prompt_cache_ttl"] == "1h"

    router =
      SalixAgent.AgentModel.with_handover(%{"model" => "claude-opus-5"}, %{"role" => "router"})

    refute Map.has_key?(router, "prompt_cache_ttl")
  end

  test "Handover.facts uses 5m cold write cost when prompt_cache_ttl is 5m" do
    session =
      InternalSession.open(%State{
        agent_id: "agt1_ttl5m",
        session_id: "ses1_0000000000000000954",
        system_prompt: String.duplicate("a", 80_000),
        messages: [
          %{
            id: 1,
            seq: 1,
            role: "assistant",
            content: "ok",
            model: "claude-fable-latest",
            profile_id: "prf_a",
            protocol: "anthropic",
            input_tokens: 75_000,
            request_summary_sequence: 0,
            request_compacted_through: 0,
            created_at: 1_000
          }
        ]
      })

    base = %{
      "model" => "claude-fable-latest",
      "protocol" => "anthropic",
      "handover" => %{"cold_marginal_mode" => true}
    }

    facts_1h = Handover.facts(session, base)
    facts_5m = Handover.facts(session, Map.put(base, "prompt_cache_ttl", "5m"))

    assert facts_1h["cache_ttl_ms"] == 3_600_000
    assert facts_5m["cache_ttl_ms"] == 300_000
    assert is_integer(facts_1h["keep_cost_micros"])
    assert is_integer(facts_5m["keep_cost_micros"])
    assert facts_5m["keep_cost_micros"] < facts_1h["keep_cost_micros"]
  end

  describe "an Agent record's own handover defaults" do
    setup do
      prev_resolver = SystemsRuntime.get_env(:salix_agent, :llm_resolver)
      SystemsRuntime.put_env(:salix_agent, :llm_resolver, AgentModelResolver)

      on_exit(fn ->
        if prev_resolver,
          do: SystemsRuntime.put_env(:salix_agent, :llm_resolver, prev_resolver),
          else: SystemsRuntime.delete_env(:salix_agent, :llm_resolver)
      end)

      agent = SalixAgent.TestSupport.new_agent_id()
      SalixAgent.TestSupport.create_control_agent!(agent)
      {:ok, current} = SalixStore.AgentPGStore.read_config(agent)

      settings = %{
        "cold_cache" => false,
        "cold_marginal_mode" => true,
        "cold_threshold_usd" => 0,
        "context_cap" => 50_000
      }

      {:ok, _} =
        SalixStore.AgentPGStore.put_config(
          agent,
          Map.put(current.record, "handover", settings),
          current.revision
        )

      {:ok, agent: agent}
    end

    defp assert_agent_defaults(llm) do
      facts = Handover.facts(nil, llm, %{"static_prefix_tokens" => 12_000})
      assert facts["cold_enabled"] == false
      assert facts["cold_threshold_micros"] == 0
      assert facts["context_cap"] == 50_000
      assert facts["evictable_tokens"] == 0
    end

    test "reach the facts of a Session that follows its Agent", %{agent: agent} do
      assert {:ok, llm} = LlmResolver.resolve_session(agent, nil)
      assert_agent_defaults(llm)
    end

    test "reach the facts of a Session with its own model", %{agent: agent} do
      session =
        InternalSession.open(%State{
          agent_id: agent,
          session_id: "ses1_0000000000000000952",
          model: %{"kind" => "platform", "tier" => "worker"}
        })

      assert LlmResolver.session_model(session) != nil
      assert {:ok, llm} = LlmResolver.resolve_session(agent, session)
      assert_agent_defaults(llm)
    end
  end

  describe "cold_marginal_mode A/B config" do
    setup do
      prev = SystemsRuntime.get_env(:salix_agent, :handover)

      on_exit(fn ->
        if prev,
          do: SystemsRuntime.put_env(:salix_agent, :handover, prev),
          else: SystemsRuntime.delete_env(:salix_agent, :handover)
      end)

      :ok
    end

    defp session_with_prompt(
           tokens,
           prompt_bytes,
           model \\ "claude-fable-latest",
           created_at_s \\ 1_000
         ) do
      InternalSession.open(%State{
        agent_id: "agt1_marginal",
        session_id: "ses1_0000000000000000953",
        system_prompt: String.duplicate("a", prompt_bytes),
        messages: [
          %{
            id: 1,
            seq: 1,
            role: "assistant",
            content: "ok",
            model: model,
            profile_id: "prf_a",
            protocol: "anthropic",
            input_tokens: tokens,
            request_summary_sequence: 0,
            request_compacted_through: 0,
            created_at: created_at_s
          }
        ]
      })
    end

    test "defaults to false and omits all marginal keys for bit-for-bit legacy parity" do
      session = session_with_prompt(75_000, 80_000)
      llm = %{"model" => "claude-fable-latest", "protocol" => "anthropic"}

      facts = Handover.facts(session, llm)
      refute Map.has_key?(facts, "evictable_tokens")
      refute Map.has_key?(facts, "marginal_min_tokens")
      refute Map.has_key?(facts, "keep_cost_micros")
      refute Map.has_key?(facts, "handover_cost_micros")
      assert is_integer(facts["reread_cost_micros"])

      facts_with_extra = Handover.facts(session, llm, %{"static_prefix_tokens" => 20_000})
      refute Map.has_key?(facts_with_extra, "evictable_tokens")
      assert facts_with_extra["reread_cost_micros"] == facts["reread_cost_micros"]
    end

    test "marginal mode computes 1h Claude cache-write costs and enforces AND gate end-to-end" do
      llm = %{
        "model" => "claude-fable-latest",
        "protocol" => "anthropic",
        "profile_id" => "prf_a",
        "context_tokens" => 1_000_000
      }

      # 1h TTL = 3_600_000 ms; created_at = 1_000s (1_000_000 ms) -> expired at 5_000_000 ms.
      expired_extra = %{"now_ms" => 5_000_000}

      # 75k total, 20k static prefix -> 55k evictable (>= 50k),
      # 1h write rate $16/MTok: keep=$1.20 (1_200_000), handover=(20k+1.35k)*16=$0.3416 (341_600),
      # net savings = $0.8584 < $1.00 -> legacy cuts, marginal retains (nil)!
      session_75k = session_with_prompt(75_000, 80_000)
      legacy_facts = Handover.facts(session_75k, llm, expired_extra)
      assert Handover.pending_reason(session_75k, legacy_facts) == "cold_cache"

      SystemsRuntime.put_env(:salix_agent, :handover, cold_marginal_mode: true)
      marginal_facts_75k = Handover.facts(session_75k, llm, expired_extra)

      assert marginal_facts_75k["evictable_tokens"] == 55_000
      assert marginal_facts_75k["keep_cost_micros"] == 1_200_000
      assert marginal_facts_75k["handover_cost_micros"] == 341_600
      assert Handover.pending_reason(session_75k, marginal_facts_75k) == nil

      # 120k total, 20k static prefix -> 100k evictable (>= 50k),
      # keep=$1.92 (1_920_000), handover=$0.3416 (341_600), net=$1.5784 >= $1.00 -> cold_cache!
      session_120k = session_with_prompt(120_000, 80_000)
      marginal_facts_120k = Handover.facts(session_120k, llm, expired_extra)
      assert marginal_facts_120k["evictable_tokens"] == 100_000
      assert marginal_facts_120k["keep_cost_micros"] == 1_920_000
      assert marginal_facts_120k["handover_cost_micros"] == 341_600
      assert Handover.pending_reason(session_120k, marginal_facts_120k) == "cold_cache"

      # Astra unclosed assistant counterexample (lcid=3, 8,000 B output, 85k input, 20k prefix,
      # 1.35k recovery, 1h Claude write $16/MTok): tool call at id=3 backs boundary up to id=2,
      # so id=3 lands in new_kept_tokens (>= 2,000), NOT kept_observed_tokens:
      # keep = 85k + new_kept, handover = 20k + new_kept + 1.35k -> net_savings = 1_018_400 >= 1_000_000 -> cold_cache!
      session_unclosed_assistant =
        InternalSession.open(%State{
          agent_id: "agt1_marginal",
          session_id: "ses1_0000000000000000953",
          system_prompt: String.duplicate("a", 80_000),
          last_ack_message_id: 2,
          messages: [
            %{id: 1, seq: 1, role: "user", content: "prior request"},
            %{id: 2, seq: 2, role: "assistant", content: "prior reply"},
            %{
              id: 3,
              seq: 3,
              role: "assistant",
              content: String.duplicate("a", 8_000),
              tool_calls: [%{"id" => "c1", "name" => "fs.read", "args" => %{}}],
              model: "claude-fable-latest",
              profile_id: "prf_a",
              protocol: "anthropic",
              input_tokens: 85_000,
              request_summary_sequence: 0,
              request_compacted_through: 0,
              created_at: 1_000
            },
            %{id: 4, seq: 4, role: "user", content: "hi"},
            %{id: 5, seq: 5, role: "tool", tool_call_id: "c1", no_wake: true, content: "ok"}
          ]
        })

      unclosed_facts = Handover.facts(session_unclosed_assistant, llm, expired_extra)
      assert unclosed_facts["evictable_tokens"] == 65_000

      assert unclosed_facts["keep_cost_micros"] - unclosed_facts["handover_cost_micros"] ==
               1_018_400

      assert Handover.pending_reason(session_unclosed_assistant, unclosed_facts) == "cold_cache"

      # Cuttable assistant (lcid=2, 8,000 B output, boundary at id=2):
      # id=2 lands in new_evictable_tokens (~2,000), adding to both evictable_tokens and keep_tokens
      # while handover_tokens remains 20k + 1.35k = 21.35k (341_600).
      session_cuttable_assistant =
        InternalSession.open(%State{
          agent_id: "agt1_marginal",
          session_id: "ses1_0000000000000000953",
          system_prompt: String.duplicate("a", 80_000),
          last_ack_message_id: 2,
          messages: [
            %{id: 1, seq: 1, role: "user", content: "prior request"},
            %{
              id: 2,
              seq: 2,
              role: "assistant",
              content: String.duplicate("o", 8_000),
              model: "claude-fable-latest",
              profile_id: "prf_a",
              protocol: "anthropic",
              input_tokens: 85_000,
              request_summary_sequence: 0,
              request_compacted_through: 0,
              created_at: 1_000
            }
          ]
        })

      cuttable_facts = Handover.facts(session_cuttable_assistant, llm, expired_extra)
      assert cuttable_facts["evictable_tokens"] == 67_000
      assert cuttable_facts["keep_cost_micros"] == 1_392_000
      assert cuttable_facts["handover_cost_micros"] == 341_600
      assert Handover.pending_reason(session_cuttable_assistant, cuttable_facts) == "cold_cache"

      # Astra same-round pricing counterexample: 85k observed + 8,000 B (~2k) unread user input,
      # 20k static prefix, 1.35k recovery, 1h Claude write $16/MTok:
      # keep = 87k -> $1.392 (1_392_000), handover = 23.35k -> $0.3736 (373_600),
      # net savings = 1_018_400 >= 1_000_000 -> cold_cache!
      session_85k_unread =
        InternalSession.open(%State{
          agent_id: "agt1_marginal",
          session_id: "ses1_0000000000000000953",
          system_prompt: String.duplicate("a", 80_000),
          last_ack_message_id: 2,
          messages: [
            %{
              id: 1,
              seq: 1,
              role: "user",
              content: "prior request"
            },
            %{
              id: 2,
              seq: 2,
              role: "assistant",
              content: "ok",
              model: "claude-fable-latest",
              profile_id: "prf_a",
              protocol: "anthropic",
              input_tokens: 85_000,
              request_summary_sequence: 0,
              request_compacted_through: 0,
              created_at: 1_000
            },
            %{
              id: 3,
              seq: 3,
              role: "user",
              content: String.duplicate("u", 8_000)
            }
          ]
        })

      marginal_facts_85k = Handover.facts(session_85k_unread, llm, expired_extra)
      assert marginal_facts_85k["evictable_tokens"] == 65_000
      assert marginal_facts_85k["keep_cost_micros"] == 1_392_000
      assert marginal_facts_85k["handover_cost_micros"] == 373_600
      assert Handover.pending_reason(session_85k_unread, marginal_facts_85k) == "cold_cache"

      # No valid closure boundary (assistant tool call at id 1 + unacked tool result at id 2:
      # boundary backs up before id 1 and finds no cut point):
      # evictable_tokens == 0, net savings == 0 -> nil (never falsely triggers cold_cache).
      session_no_boundary =
        InternalSession.open(%State{
          agent_id: "agt1_marginal",
          session_id: "ses1_0000000000000000953",
          system_prompt: String.duplicate("a", 80_000),
          last_ack_message_id: 0,
          messages: [
            %{
              id: 1,
              seq: 1,
              role: "assistant",
              content: "",
              tool_calls: [%{"id" => "c1", "name" => "fs.read", "args" => %{}}],
              model: "claude-fable-latest",
              profile_id: "prf_a",
              protocol: "anthropic",
              input_tokens: 120_000,
              request_summary_sequence: 0,
              request_compacted_through: 0,
              created_at: 1_000
            },
            %{
              id: 2,
              seq: 2,
              role: "user",
              content: "unread follow-up"
            },
            %{
              id: 3,
              seq: 3,
              role: "tool",
              tool_call_id: "c1",
              no_wake: true,
              content: ~s({"ok":true})
            }
          ]
        })

      no_boundary_facts = Handover.facts(session_no_boundary, llm, expired_extra)
      assert no_boundary_facts["evictable_tokens"] == 0

      assert no_boundary_facts["handover_cost_micros"] - no_boundary_facts["keep_cost_micros"] ==
               21_600

      assert Handover.pending_reason(session_no_boundary, no_boundary_facts) == nil

      # Warm cache fast path: even with cold_marginal_mode enabled, warm caches skip
      # marginal window scan and omit marginal keys.
      warm_extra = %{"now_ms" => 1_060_000}
      warm_facts = Handover.facts(session_120k, llm, warm_extra)
      refute Map.has_key?(warm_facts, "evictable_tokens")
      refute Map.has_key?(warm_facts, "keep_cost_micros")
      assert Handover.pending_reason(session_120k, warm_facts) == nil

      # Astra created_at == 0 / missing counterexample: HandoverPolicy.expired? treats
      # atMs == 0 as expired, so Elixir must still compute marginal facts instead of leaking
      # back to legacy 75k >= 50k.
      for ts_mode <- [:zero, :missing] do
        msg = %{
          id: 1,
          seq: 1,
          role: "assistant",
          content: "ok",
          model: "claude-fable-latest",
          profile_id: "prf_a",
          protocol: "anthropic",
          input_tokens: 75_000,
          request_summary_sequence: 0,
          request_compacted_through: 0
        }

        msg = if ts_mode == :zero, do: Map.put(msg, :created_at, 0), else: msg

        session_zero_ts =
          InternalSession.open(%State{
            agent_id: "agt1_marginal",
            session_id: "ses1_0000000000000000953",
            system_prompt: String.duplicate("a", 80_000),
            messages: [msg]
          })

        zero_ts_facts = Handover.facts(session_zero_ts, llm, expired_extra)
        assert zero_ts_facts["evictable_tokens"] == 55_000

        assert zero_ts_facts["keep_cost_micros"] - zero_ts_facts["handover_cost_micros"] ==
                 858_400

        assert Handover.pending_reason(session_zero_ts, zero_ts_facts) == nil
      end

      # Unpriced model under marginal mode: evictable present, costs omitted -> nil (no legacy fallback).
      session_unpriced = session_with_prompt(120_000, 80_000, "unpriced-custom-model")

      unpriced_llm = %{
        "model" => "unpriced-custom-model",
        "protocol" => "anthropic",
        "profile_id" => "prf_a",
        "context_tokens" => 1_000_000
      }

      unpriced_facts = Handover.facts(session_unpriced, unpriced_llm, %{"now_ms" => 5_000_000})
      assert unpriced_facts["evictable_tokens"] == 100_000
      refute Map.has_key?(unpriced_facts, "keep_cost_micros")
      refute Map.has_key?(unpriced_facts, "handover_cost_micros")
      assert Handover.pending_reason(session_unpriced, unpriced_facts) == nil

      # threshold == 0, session override true/false, and model_or_profile_switch precedence.
      assert Handover.pending_reason(
               session_75k,
               Map.put(marginal_facts_75k, "cold_threshold_micros", 0)
             ) == "cold_cache"

      assert Handover.pending_reason(
               session_75k,
               Map.put(marginal_facts_75k, "cold_override", true)
             ) == "cold_cache"

      assert Handover.pending_reason(
               session_120k,
               Map.put(marginal_facts_120k, "cold_override", false)
             ) == nil

      assert Handover.pending_reason(
               session_75k,
               Map.put(marginal_facts_75k, "profile_id", "prf_b")
             ) == "model_or_profile_switch"
    end

    test "perform/3 shadow telemetry logs both retained and handed-over expired samples without retry double-counting" do
      prev_path = CommaLog.path()

      log_path =
        Path.join(
          System.tmp_dir!(),
          "handover_shadow_eval_#{SystemsRuntime.Proc.unique_integer([:positive])}.jsonl"
        )

      :ok = CommaLog.enable(log_path)

      on_exit(fn ->
        if prev_path, do: CommaLog.enable(prev_path), else: CommaLog.disable()
        File.rm(log_path)
      end)

      llm = %{
        "model" => "claude-fable-latest",
        "protocol" => "anthropic",
        "profile_id" => "prf_a",
        "context_tokens" => 1_000_000
      }

      # created_at 4_000s ago is past 1h TTL (3_600s).
      expired_created_at = max(1, SystemsClock.system_time(:second) - 4_000)
      SystemsRuntime.put_env(:salix_agent, :handover, cold_marginal_mode: true)

      # Case 1: Retained under marginal mode (75k total -> legacy cold_cache, marginal nil, disagree=true).
      session_75k = session_with_prompt(75_000, 80_000, "claude-fable-latest", expired_created_at)

      host_75k =
        Handover.host(
          %{agent_id: "agt1_marginal", session_id: "ses1_0000000000000000953"},
          session_75k,
          llm_opts: llm
        )

      {:answer, facts1, host_after_first, :driver} =
        Handover.perform(host_75k, :driver, {:compaction_facts, :maybe_compact})

      assert facts1["evictable_tokens"] == 55_000
      assert host_after_first.shadow_eval_logged? == true

      # Second call on retry must NOT emit a duplicate eval log.
      {:answer, _facts2, _host_after_retry, :driver} =
        Handover.perform(host_after_first, :driver, {:compaction_facts, :maybe_compact})

      # Case 2: Handed over under both policies (120k total -> both cold_cache, disagree=false).
      session_120k =
        session_with_prompt(120_000, 80_000, "claude-fable-latest", expired_created_at)

      host_120k =
        Handover.host(
          %{agent_id: "agt1_marginal", session_id: "ses1_0000000000000000953"},
          session_120k,
          llm_opts: llm
        )

      {:answer, facts, _host2, :driver} =
        Handover.perform(host_120k, :driver, {:compaction_facts, :maybe_compact})

      assert facts["evictable_tokens"] == 100_000

      :ok = CommaLog.flush()

      eval_entries =
        log_path
        |> File.read!()
        |> String.split("\n", trim: true)
        |> Enum.map(&Jason.decode!/1)
        |> Enum.filter(&(&1["event"] == "session_handover_policy_eval"))

      assert [retained_entry, cut_entry] = eval_entries
      assert retained_entry["legacy_reason"] == "cold_cache"
      assert retained_entry["marginal_reason"] == nil
      assert retained_entry["disagree"] == true
      assert retained_entry["observed_tok"] == 75_000
      assert retained_entry["static_prefix_tok"] == 20_000
      assert retained_entry["has_boundary"] == true
      assert retained_entry["kept_observed_tok"] == 0
      assert retained_entry["new_evictable_tok"] == 0
      assert retained_entry["new_kept_tok"] == 0
      assert retained_entry["evictable_tok"] == 55_000
      assert retained_entry["net_savings_micros"] == 858_400
      assert retained_entry["priced"] == true

      assert cut_entry["legacy_reason"] == "cold_cache"
      assert cut_entry["marginal_reason"] == "cold_cache"
      assert cut_entry["disagree"] == false
      assert cut_entry["has_boundary"] == true
      assert cut_entry["evictable_tok"] == 100_000
      assert cut_entry["net_savings_micros"] == 1_578_400
      assert cut_entry["priced"] == true
    end
  end
end
