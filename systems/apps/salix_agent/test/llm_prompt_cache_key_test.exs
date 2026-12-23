defmodule SalixAgent.LLMPromptCacheKeyTest do
  @moduledoc """
  `SalixAgent.LLM` derives one stable provider prompt-cache key per session at
  the dispatch seam, so every caller (Round, compaction, titles, the judge)
  gets it without remembering to add one.
  """
  use SystemsClock.Case, async: false

  use SalixAgent.TestSupport.Settle
  alias SalixAgent.LLM

  defmodule CapturingLLM do
    @behaviour SalixAgent.LLM

    @impl true
    def complete(_messages, _tools), do: record([])

    @impl true
    def complete(_messages, _tools, llm_opts), do: record(llm_opts)

    @impl true
    def complete_stream(_messages, _tools, _on_delta), do: record([])

    @impl true
    def complete_stream(_messages, _tools, _on_delta, llm_opts), do: record(llm_opts)

    defp record(opts) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.PersistentTerm.get({__MODULE__, :test_pid}),
        {:llm_called, opts}
      )

      {:final, "ok"}
    end
  end

  setup do
    prev_llm = SystemsRuntime.get_env(:salix_agent, :llm)
    SystemsRuntime.put_env(:salix_agent, :llm, CapturingLLM)
    SystemsRuntime.PersistentTerm.put({CapturingLLM, :test_pid}, SystemsRuntime.Proc.self())
    on_exit(fn -> SystemsRuntime.put_env(:salix_agent, :llm, prev_llm) end)
    :ok
  end

  @messages [%{"role" => "user", "content" => "hi"}]

  test "string-keyed template opts gain a string-keyed prompt_cache_key from the identity" do
    assert {:final, "ok"} =
             LLM.complete(@messages, [], %{"model" => "m", "provider" => "openai"},
               session_id: "ses1_1",
               agent_id: "a"
             )

    settle_receive({:llm_called, opts})
    assert opts["prompt_cache_key"] == LLM.prompt_cache_key("ses1_1")
    refute Map.has_key?(opts, :prompt_cache_key)
  end

  test "catalog dispatch through LLM.complete carries prompt_cache_key for non-gpt openai pools like grok" do
    alias SalixAgent.{AccountPool, SubscriptionStore}

    tenant = SalixStore.Ids.new_tenant_id()
    id = SubscriptionStore.id()
    {:ok, cipher} = SubscriptionStore.seal(tenant, id, %{"access_token" => "subscription-token"})

    {:ok, _record} =
      SubscriptionStore.create(tenant, %{
        "id" => id,
        "credential" => "subscription",
        "source" => "grok",
        "email" => "member@example.com",
        "disabled" => false,
        "status" => "ok",
        "credentials" => cipher,
        "prepared" => true,
        "expires_at" => DateTime.to_iso8601(DateTime.add(SystemsClock.utc_now(), 3600))
      })

    {:ok, route} =
      AccountPool.resolve_config(
        %{"catalog_model" => "grok-4.5", "allow_paid" => false, "credential_scope" => "tenant"},
        tenant
      )

    assert {:final, "ok"} =
             LLM.complete(@messages, [], route,
               session_id: "ses1_grok",
               agent_id: "a"
             )

    settle_receive({:llm_called, opts})
    assert opts["provider"] == "openai"
    assert opts["prompt_cache_key"] == LLM.prompt_cache_key("ses1_grok")
    refute Map.has_key?(opts, "route_session")
  end

  test "gpt-* catalog dispatch via LLM.complete omits prompt_cache_key on openrouter and carries it on codex and openai" do
    alias SalixAgent.{AccountPool, SubscriptionStore}

    tenant = SalixStore.Ids.new_tenant_id()
    expected = LLM.prompt_cache_key("ses1_gpt")

    codex_id = SubscriptionStore.id()

    {:ok, cipher} =
      SubscriptionStore.seal(tenant, codex_id, %{"access_token" => "subscription-token"})

    {:ok, _} =
      SubscriptionStore.create(tenant, %{
        "id" => codex_id,
        "credential" => "subscription",
        "source" => "codex",
        "email" => "member@example.com",
        "disabled" => false,
        "status" => "ok",
        "credentials" => cipher,
        "prepared" => true,
        "expires_at" => DateTime.to_iso8601(DateTime.add(SystemsClock.utc_now(), 3600))
      })

    {:ok, openrouter_key} =
      AccountPool.create(tenant, %{
        "credential_kind" => "provider_api_key",
        "source" => "openrouter",
        "api_key" => "sk-or-v1-0123456789abcdef"
      })

    {:ok, openai_key} =
      AccountPool.create(tenant, %{
        "credential_kind" => "provider_api_key",
        "source" => "openai",
        "api_key" => "sk-proj-0123456789abcdef"
      })

    {:ok, openrouter_route} =
      AccountPool.resolve_config(
        %{
          "catalog_model" => "gpt-5.6-sol",
          "allow_paid" => true,
          "profile_id" => openrouter_key["id"],
          "credential_scope" => "tenant"
        },
        tenant
      )

    assert {:final, "ok"} =
             LLM.complete(@messages, [], openrouter_route,
               session_id: "ses1_gpt",
               agent_id: "a"
             )

    settle_receive({:llm_called, openrouter_opts})
    assert openrouter_opts["provider"] == "openrouter"
    refute Map.has_key?(openrouter_opts, "prompt_cache_key")
    refute Map.has_key?(openrouter_opts, "route_session")

    for {allow_paid, profile_id} <- [{false, codex_id}, {true, openai_key["id"]}] do
      {:ok, route} =
        AccountPool.resolve_config(
          %{
            "catalog_model" => "gpt-5.6-sol",
            "allow_paid" => allow_paid,
            "profile_id" => profile_id,
            "credential_scope" => "tenant"
          },
          tenant
        )

      assert {:final, "ok"} =
               LLM.complete(@messages, [], route,
                 session_id: "ses1_gpt",
                 agent_id: "a"
               )

      settle_receive({:llm_called, openai_opts})
      assert openai_opts["provider"] == "openai"
      assert openai_opts["prompt_cache_key"] == expected
      refute Map.has_key?(openai_opts, "route_session")
    end
  end

  test "string-keyed map identity takes precedence over route session_id on catalog dispatch" do
    alias SalixAgent.{AccountPool, SubscriptionStore}

    tenant = SalixStore.Ids.new_tenant_id()
    expected = LLM.prompt_cache_key("ses1_str")

    codex_id = SubscriptionStore.id()

    {:ok, cipher} =
      SubscriptionStore.seal(tenant, codex_id, %{"access_token" => "subscription-token"})

    {:ok, _} =
      SubscriptionStore.create(tenant, %{
        "id" => codex_id,
        "credential" => "subscription",
        "source" => "codex",
        "email" => "member@example.com",
        "disabled" => false,
        "status" => "ok",
        "credentials" => cipher,
        "prepared" => true,
        "expires_at" => DateTime.to_iso8601(DateTime.add(SystemsClock.utc_now(), 3600))
      })

    {:ok, openai_key} =
      AccountPool.create(tenant, %{
        "credential_kind" => "provider_api_key",
        "source" => "openai",
        "api_key" => "sk-proj-0123456789abcdef"
      })

    for {allow_paid, profile_id} <- [{false, codex_id}, {true, openai_key["id"]}] do
      {:ok, route} =
        AccountPool.resolve_config(
          %{
            "catalog_model" => "gpt-5.6-sol",
            "allow_paid" => allow_paid,
            "profile_id" => profile_id,
            "credential_scope" => "tenant"
          },
          tenant
        )

      for candidate_route <- [route, Map.put(route, "session_id", "ses1_other")] do
        assert {:final, "ok"} =
                 LLM.complete(@messages, [], candidate_route, %{
                   "session_id" => "ses1_str",
                   "agent_id" => "a"
                 })

        settle_receive({:llm_called, opts})
        assert opts["provider"] == "openai"
        assert opts["prompt_cache_key"] == expected
        refute Map.has_key?(opts, "route_session")
      end
    end
  end
end
