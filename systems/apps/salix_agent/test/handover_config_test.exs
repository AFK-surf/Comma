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
      settings = %{"cold_cache" => false, "cold_threshold_usd" => 0, "context_cap" => 50_000}

      {:ok, _} =
        SalixStore.AgentPGStore.put_config(
          agent,
          Map.put(current.record, "handover", settings),
          current.revision
        )

      {:ok, agent: agent}
    end

    defp assert_agent_defaults(llm) do
      facts = Handover.facts(nil, llm)
      assert facts["cold_enabled"] == false
      assert facts["cold_threshold_micros"] == 0
      assert facts["context_cap"] == 50_000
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
end
