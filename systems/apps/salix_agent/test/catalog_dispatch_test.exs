defmodule SalixAgent.CatalogDispatchTest do
  use SystemsClock.Case, async: false

  alias SalixAgent.{AccountPool, ModelChoice, Models, PlatformRouter}
  alias SalixAgent.SubscriptionStore, as: Store

  setup do
    {:ok, tenant: SalixStore.Ids.new_tenant_id()}
  end

  test "the legacy production Fireworks request uses the GLM-5.2 catalog id" do
    for provider <- ~w(openai fireworks) do
      assert {:ok, "glm-5-2"} =
               Models.catalog_id(provider, "accounts/fireworks/models/glm-5p2")
    end
  end

  test "an API-key Profile for a catalog source seals its key and shows only a hint", %{
    tenant: tenant
  } do
    assert {:ok, profile} = key(tenant, "openrouter", "sk-or-v1-0123456789abcdef")

    assert profile["source"] == "openrouter"
    assert profile["name"] == "OpenRouter API Key"
    assert profile["key_hint"] == "…cdef"
    refute inspect(profile) =~ "0123456789"

    assert {:ok, renamed} =
             AccountPool.update(tenant, profile["id"], %{
               "name" => "Team",
               "version" => profile["version"]
             })

    assert {:ok, replaced} =
             AccountPool.update(tenant, profile["id"], %{
               "api_key" => "sk-or-v1-replacement-9999",
               "version" => renamed["version"]
             })

    assert replaced["name"] == "Team"
    assert replaced["key_hint"] == "…9999"

    # A key shorter than 20 characters shows none of them.
    assert {:ok, %{"key_hint" => "…"}} = key(tenant, "openai", "sk-0123456789abcd")

    # A user endpoint only where the source has none, and only https.
    assert {:error, :invalid_input} =
             key(tenant, "openrouter", "sk-valid-key-0000", %{"base_url" => "https://x.test/v1"})

    assert {:error, :invalid_input} = key(tenant, "azure-openai", "sk-valid-key-0000")

    assert {:ok, %{"source" => "azure-openai"}} =
             key(tenant, "azure-openai", "sk-valid-key-0000", %{
               "base_url" => "https://team.openai.azure.com/openai/v1",
               "protocol" => "responses"
             })

    assert {:error, :invalid_input} = key(tenant, "codex", "sk-valid-key-0000")
    assert {:error, :invalid_input} = key(tenant, "no-such-source", "sk-valid-key-0000")
  end

  test "a platform Profile never serves a model the member chose", %{tenant: tenant} do
    platform = AccountPool.platform_tenant()

    on_exit(fn ->
      Store.query("DELETE FROM subscription_accounts WHERE tenant_id=$1", [platform])
    end)

    {:ok, _} = key(platform, "openrouter", "sk-or-v1-platform-0000")

    {:ok, _} =
      key(platform, "custom", "sk-custom-platform-0123", %{
        "base_url" => "https://llm.example.test/v1",
        "protocol" => "chat_completions",
        "models" => ["platform-model"]
      })

    for allow_paid <- [false, true] do
      assert {:error, _} =
               AccountPool.dispatch(route(tenant, "gpt-5.6-sol", allow_paid), fn _ ->
                 flunk("the platform must not pay for a member's model")
               end)
    end

    assert {:error, :invalid_model_configuration} =
             AccountPool.custom_model(tenant, "platform-model")
  end

  test "a catalog route reaches the model through another provider's key", %{tenant: tenant} do
    {:ok, _} = key(tenant, "openrouter", "sk-or-v1-0123456789abcdef")
    route = route(tenant, "gpt-5.6-sol", true)

    assert AccountPool.catalog_route?(route)

    assert {:ok, opts} = AccountPool.dispatch(route, &{:ok, &1})
    assert opts["base_url"] == "https://openrouter.ai/api/v1"
    assert opts["protocol"] == "chat_completions"
    assert opts["model"] == "openai/gpt-5.6-sol"
    assert opts["api_key"] == "sk-or-v1-0123456789abcdef"
    assert opts["credential_scope"] == "tenant"
    assert opts["reasoning_effort"] == "high"
  end

  test "Anthropic streaming effort follows the selected Profile's declaration", %{tenant: tenant} do
    {:ok, _} = key(tenant, "anthropic", "sk-ant-test-0123456789")
    {:ok, _} = key(tenant, "minimax", "sk-minimax-test-0123456789")

    {:ok, custom} =
      key(tenant, "custom", "sk-custom-test-0123456789", %{
        "base_url" => "https://llm.example.test",
        "protocol" => "anthropic",
        "models" => ["compatible-model"],
        "model_info" => %{"compatible-model" => %{"efforts" => ["low"]}}
      })

    for {model, profile_id, stream_effort} <- [
          {"claude-sonnet-5-5", nil, "low"},
          {"minimax-m2.5", nil, nil},
          {"compatible-model", custom["id"], "low"}
        ] do
      route =
        tenant
        |> route(model, true)
        |> Map.merge(%{"reasoning_effort" => "low", "profile_id" => profile_id})

      assert {:ok, opts} = AccountPool.dispatch(route, &{:ok, &1})
      assert opts["protocol"] == "anthropic"

      cfg = SalixVerifiedKernel.Provider.call(:config, {opts, "", ""})
      messages = [%{role: "user", content: "hello"}]
      stream = SalixVerifiedKernel.Provider.body("anthropic", cfg, messages, [], "stream")
      blocking = SalixVerifiedKernel.Provider.body("anthropic", cfg, messages, [], "complete")

      assert get_in(Jason.decode!(stream), ["output_config", "effort"]) == stream_effort
      assert get_in(Jason.decode!(blocking), ["output_config", "effort"]) == "low"
    end
  end

  test "an unlisted Claude stream uses the chosen subscription's effort declaration", %{
    tenant: tenant
  } do
    model = "claude-test-unlisted"

    for {declared, expected} <- [{%{"efforts" => ["low"]}, "low"}, {%{}, nil}] do
      profile =
        subscription(tenant, "claude", %{
          "models" => [model],
          "model_info" => %{model => declared}
        })

      route =
        tenant
        |> route(model, false)
        |> Map.merge(%{"profile_id" => profile["id"], "reasoning_effort" => "low"})

      assert {:ok, opts} = AccountPool.dispatch(route, &{:ok, &1})
      assert opts["protocol"] == "anthropic"

      cfg = SalixVerifiedKernel.Provider.call(:config, {Map.delete(opts, "transport"), "", ""})
      messages = [%{role: "user", content: "hello"}]
      stream = SalixVerifiedKernel.Provider.body("anthropic", cfg, messages, [], "stream")
      assert get_in(Jason.decode!(stream), ["output_config", "effort"]) == expected
    end
  end

  test "an OpenCode Go key is asked with the Session's x-opencode-session, which it requires", %{
    tenant: tenant
  } do
    {:ok, profile} = key(tenant, "opencode-go", "oc-go-0123456789abcdef")
    route = route(tenant, "deepseek-v4.1-flash", true)

    assert {:ok, opts} =
             AccountPool.dispatch(route, &{:ok, &1}, fn -> false end, session_id: "s1")

    assert opts["base_url"] =~ "opencode.ai"
    session = opts["default_headers"]["x-opencode-session"]
    assert session == SalixAgent.LLM.prompt_cache_key("s1")

    # The same Session keeps its id; another has its own; none falls back to the Profile.
    assert {:ok, %{"default_headers" => %{"x-opencode-session" => ^session}}} =
             AccountPool.dispatch(route, &{:ok, &1}, fn -> false end, session_id: "s1")

    assert {:ok, %{"default_headers" => %{"x-opencode-session" => other}}} =
             AccountPool.dispatch(route, &{:ok, &1}, fn -> false end, session_id: "s2")

    refute other == session

    assert {:ok, %{"default_headers" => %{"x-opencode-session" => fallback}}} =
             AccountPool.dispatch(route, &{:ok, &1})

    assert fallback == profile["id"]

    # Another source's key carries no such header.
    {:ok, _} = key(tenant, "openai", "sk-proj-0123456789abcdef")

    assert {:ok, opts} =
             AccountPool.dispatch(route(tenant, "gpt-5.6-sol", true), &{:ok, &1}, fn -> false end,
               session_id: "s1"
             )

    refute Map.has_key?(opts, "default_headers")
  end

  test "an OpenRouter key carries the Session's x-session-id across protocols and omits it without a Session",
       %{tenant: tenant} do
    {:ok, _} = key(tenant, "openrouter", "sk-or-v1-0123456789abcdef")
    chat_route = route(tenant, "gpt-5.6-sol", true)
    anthropic_route = route(tenant, "claude-fable-5-2", true)

    assert {:ok, opts} =
             AccountPool.dispatch(chat_route, &{:ok, &1}, fn -> false end, session_id: "s1")

    assert opts["provider"] == "openrouter"
    assert opts["protocol"] == "chat_completions"
    session = opts["default_headers"]["x-session-id"]
    assert session == SalixAgent.LLM.prompt_cache_key("s1")
    refute Map.has_key?(opts["default_headers"], "x-opencode-session")
    refute Map.has_key?(opts, "prompt_cache_key")
    refute Map.has_key?(opts, "route_session")

    assert {:ok, %{"default_headers" => %{"x-session-id" => ^session}}} =
             AccountPool.dispatch(chat_route, &{:ok, &1}, fn -> false end, session_id: "s1")

    assert {:ok, %{"default_headers" => %{"x-session-id" => other}}} =
             AccountPool.dispatch(chat_route, &{:ok, &1}, fn -> false end, session_id: "s2")

    assert other == SalixAgent.LLM.prompt_cache_key("s2")
    refute other == session

    assert {:ok, anthropic_opts} =
             AccountPool.dispatch(anthropic_route, &{:ok, &1}, fn -> false end, session_id: "s1")

    assert anthropic_opts["provider"] == "openrouter"
    assert anthropic_opts["protocol"] == "anthropic"
    assert anthropic_opts["default_headers"] == %{"x-session-id" => session}
    refute Map.has_key?(anthropic_opts, "prompt_cache_key")
    refute Map.has_key?(anthropic_opts, "route_session")

    cfg =
      SalixVerifiedKernel.Provider.call(
        :config,
        {Map.delete(anthropic_opts, "transport"), "", ""}
      )

    {_url, headers} = SalixVerifiedKernel.Provider.call(:endpoint, {"anthropic", cfg, "complete"})
    assert {"x-session-id", session} in headers

    body =
      SalixVerifiedKernel.Provider.body(
        "anthropic",
        cfg,
        [%{role: "user", content: "hello"}],
        [],
        "complete"
      )
      |> Jason.decode!()

    refute Map.has_key?(body, "x-session-id")
    refute Map.has_key?(body, "prompt_cache_key")

    for r <- [chat_route, anthropic_route] do
      assert {:ok, no_session_opts} = AccountPool.dispatch(r, &{:ok, &1})
      refute Map.has_key?(no_session_opts, "default_headers")
      refute Map.has_key?(no_session_opts, "prompt_cache_key")
      refute Map.has_key?(no_session_opts, "route_session")

      assert {:ok, blank_session_opts} =
               AccountPool.dispatch(r, &{:ok, &1}, fn -> false end, session_id: "")

      refute Map.has_key?(blank_session_opts, "default_headers")
      refute Map.has_key?(blank_session_opts, "prompt_cache_key")
      refute Map.has_key?(blank_session_opts, "route_session")
    end
  end

  test "catalog dispatch promotes route_session to prompt_cache_key for openai pools and keys without leaking route_session",
       %{tenant: tenant} do
    expected = SalixAgent.LLM.prompt_cache_key("ses1_cache")

    grok = subscription(tenant, "grok")
    codex = subscription(tenant, "codex")
    copilot = subscription(tenant, "github-copilot")
    {:ok, openai_key} = key(tenant, "openai", "sk-proj-0123456789abcdef")

    for {model, allow_paid, profile_id} <- [
          {"grok-4.5", false, grok["id"]},
          {"gpt-5.6-sol", false, codex["id"]},
          {"gemini-3.5-flash", false, copilot["id"]},
          {"gpt-5.6-sol", true, openai_key["id"]}
        ] do
      r =
        tenant
        |> route(model, allow_paid)
        |> Map.put("profile_id", profile_id)

      assert {:ok, opts} =
               AccountPool.dispatch(r, &{:ok, &1}, fn -> false end, session_id: "ses1_cache")

      assert opts["provider"] == "openai"
      assert opts["prompt_cache_key"] == expected
      refute Map.has_key?(opts, "route_session")

      assert {:ok, explicit_opts} =
               AccountPool.dispatch(
                 Map.put(r, "prompt_cache_key", "explicit-cache-key"),
                 &{:ok, &1},
                 fn -> false end,
                 session_id: "ses1_cache"
               )

      assert explicit_opts["prompt_cache_key"] == "explicit-cache-key"
      refute Map.has_key?(explicit_opts, "route_session")

      for blank <- [nil, ""] do
        assert {:ok, blank_opts} =
                 AccountPool.dispatch(
                   Map.put(r, "prompt_cache_key", blank),
                   &{:ok, &1},
                   fn -> false end,
                   session_id: "ses1_cache"
                 )

        assert blank_opts["prompt_cache_key"] == expected
        refute Map.has_key?(blank_opts, "route_session")
      end

      assert {:ok, no_session_opts} = AccountPool.dispatch(r, &{:ok, &1})
      refute Map.has_key?(no_session_opts, "prompt_cache_key")
      refute Map.has_key?(no_session_opts, "route_session")
    end
  end

  test "catalog dispatch omits prompt_cache_key and route_session on non-openai routes", %{
    tenant: tenant
  } do
    expected = SalixAgent.LLM.prompt_cache_key("ses1_non_openai")

    claude = subscription(tenant, "claude")
    kimi = subscription(tenant, "kimi-code")
    {:ok, anthropic_key} = key(tenant, "anthropic", "sk-ant-test-0123456789")
    {:ok, openrouter_key} = key(tenant, "openrouter", "sk-or-v1-0123456789abcdef")
    {:ok, opencode_key} = key(tenant, "opencode-go", "oc-go-0123456789abcdef")

    for {model, allow_paid, profile_id, expected_provider} <- [
          {"claude-fable-5-2", false, claude["id"], "anthropic"},
          {"kimi-k3", false, kimi["id"], "anthropic"},
          {"claude-fable-5-2", true, anthropic_key["id"], "anthropic"},
          {"gpt-5.6-sol", true, openrouter_key["id"], "openrouter"},
          {"deepseek-v4.1-flash", true, opencode_key["id"], "opencode-go"}
        ] do
      r =
        tenant
        |> route(model, allow_paid)
        |> Map.put("profile_id", profile_id)

      assert {:ok, opts} =
               AccountPool.dispatch(r, &{:ok, &1}, fn -> false end, session_id: "ses1_non_openai")

      assert opts["provider"] == expected_provider
      refute Map.has_key?(opts, "prompt_cache_key")
      refute Map.has_key?(opts, "route_session")

      if expected_provider == "opencode-go" do
        assert opts["default_headers"]["x-opencode-session"] == expected
      end

      if expected_provider == "openrouter" do
        assert opts["default_headers"]["x-session-id"] == expected
      end

      assert {:ok, explicit_opts} =
               AccountPool.dispatch(
                 Map.put(r, "prompt_cache_key", "explicit-non-openai-key"),
                 &{:ok, &1},
                 fn -> false end,
                 session_id: "ses1_non_openai"
               )

      assert explicit_opts["prompt_cache_key"] == "explicit-non-openai-key"
      refute Map.has_key?(explicit_opts, "route_session")
    end
  end

  test "without pay-per-use an API key never serves the request", %{tenant: tenant} do
    {:ok, _} = key(tenant, "openai", "sk-proj-0123456789abcdef")

    assert {:error, error} =
             AccountPool.dispatch(route(tenant, "gpt-5.6-sol", false), fn _ ->
               flunk("a pay-per-use key must not be called")
             end)

    # 25df, 2026-11-18: the stop said no Profile served the model, while the
    # workspace's key did. It now names the choice's missing pay-per-use.
    assert error["body"] =~
             "only API keys serve gpt-5.6-sol here, and this model choice does not allow pay-per-use"

    assert error["pay_per_use_required"] == true

    # A retry finds no Profile either: the input stops and names the model.
    assert error["retryable"] == false
    assert error["error_class"] == "billing_unavailable"
    assert error["reason"] == "model_unavailable"
  end

  test "a failure before output moves to the next Profile; a started stream does not", %{
    tenant: tenant
  } do
    {:ok, _} = key(tenant, "openai", "sk-proj-0123456789abcdef")
    {:ok, _} = key(tenant, "openrouter", "sk-or-v1-0123456789abcdef")
    route = route(tenant, "gpt-5.6-sol", true)
    calls = :counters.new(1, [])

    fail_first = fn opts ->
      :counters.add(calls, 1, 1)

      if :counters.get(calls, 1) == 1,
        do: {:error, %{"status" => 429}},
        else: {:ok, opts["base_url"]}
    end

    assert {:ok, _} = AccountPool.dispatch(route, fail_first)
    assert :counters.get(calls, 1) == 2

    started = :counters.new(1, [])

    assert {:error, %{"status" => 500}} =
             AccountPool.dispatch(
               route,
               fn _ ->
                 :counters.add(started, 1, 1)
                 {:error, %{"status" => 500}}
               end,
               fn -> true end
             )

    assert :counters.get(started, 1) == 1
  end

  test "a failed attempt names the Profile it would have spent, never its credential", %{
    tenant: tenant
  } do
    {:ok, profile} =
      key(tenant, "openai", "sk-proj-0123456789abcdef", %{"name" => "Team OpenAI key"})

    assert {:error, meta} =
             AccountPool.dispatch(route(tenant, "gpt-5.6-sol", true), fn _ ->
               {:error, %{"status" => 402, "body" => "insufficient_quota"}}
             end)

    assert meta["funding"] == %{
             "source" => "openai",
             "profile_id" => profile["id"],
             "profile_name" => "Team OpenAI key"
           }

    refute inspect(meta) =~ "sk-proj-0123456789abcdef"
  end

  test "a failed catalog dispatch logs which key Profile failed, and one whose key does not open",
       %{tenant: tenant} do
    {:ok, broken} = key(tenant, "openai", "sk-proj-0123456789abcdef")
    {:ok, failing} = key(tenant, "openrouter", "sk-or-v1-0123456789abcdef")

    # Sealed for another Tenant, so this Tenant's read cannot open it.
    {:ok, record} = Store.get(tenant, broken["id"])

    {:ok, foreign} =
      Store.seal(SalixStore.Ids.new_tenant_id(), broken["id"], %{"api_key" => "sk-proj-x"})

    {:ok, _} = Store.update(tenant, Map.put(record, "credentials", foreign), record["version"])

    previous_level = Logger.level()
    Logger.configure(level: :info)
    on_exit(fn -> Logger.configure(level: previous_level) end)

    log =
      ExUnit.CaptureLog.capture_log(
        [level: :info, format: {CommaLog.Formatter, :format}, metadata: :all],
        fn ->
          assert {:error, %{"status" => 503}} =
                   AccountPool.dispatch(route(tenant, "gpt-5.6-sol", true), fn opts ->
                     assert opts["api_key"] == "sk-or-v1-0123456789abcdef"
                     {:error, %{"status" => 503, "body" => "upstream unavailable"}}
                   end)
        end
      )

    rows = log |> String.split("\n", trim: true) |> Enum.map(&Jason.decode!/1)

    assert [skipped] = Enum.filter(rows, &(&1["msg"] == "catalog_attempt_unavailable"))
    assert skipped["account_id"] == broken["id"]
    assert skipped["outcome"] == "error"

    assert [attempt] = Enum.filter(rows, &(&1["msg"] == "catalog_key_attempt_finish"))
    assert attempt["account_id"] == failing["id"]
    assert attempt["http_status"] == 503
    assert attempt["error_code"] == "provider_error"

    assert [finish] = Enum.filter(rows, &(&1["msg"] == "catalog_dispatch_finish"))
    assert finish["http_status"] == 503
    refute Map.has_key?(finish, "account_id")
    refute log =~ "sk-or-v1-0123456789abcdef"
  end

  test "a Custom endpoint may have no key, and then gets no credential", %{tenant: tenant} do
    endpoint = %{
      "base_url" => "https://ollama.example.test",
      "protocol" => "chat_completions",
      "models" => ["llama3.2:3b"]
    }

    assert {:ok, keyless} =
             AccountPool.create(
               tenant,
               Map.merge(endpoint, %{
                 "credential_kind" => "provider_api_key",
                 "source" => "custom"
               })
             )

    assert {:ok, empty} = key(tenant, "custom", "", endpoint)

    for profile <- [keyless, empty] do
      assert profile["key_hint"] == nil
      assert profile["connection"]["auth_scheme"] == "bearer"
      assert profile["models"] == ["llama3.2:3b"]
    end

    # Dispatch passes no key: the template's own key does not leak to the endpoint.
    route =
      route(tenant, "llama3.2:3b", false)
      |> Map.merge(%{"profile_id" => keyless["id"], "api_key" => "template-key"})

    assert {:ok, opts} = AccountPool.dispatch(route, &{:ok, &1})
    assert opts["base_url"] == "https://ollama.example.test/v1"
    assert opts["model"] == "llama3.2:3b"
    for field <- ~w(api_key api_key_env auth_token auth_token_env), do: refute(opts[field])

    # A key can be added later and removed again.
    {:ok, keyed} =
      AccountPool.update(tenant, keyless["id"], %{
        "api_key" => "sk-local-0123456789",
        "version" => keyless["version"]
      })

    assert keyed["key_hint"] == "…"
    assert {:ok, opts} = AccountPool.dispatch(route, &{:ok, &1})
    assert opts["api_key"] == "sk-local-0123456789"

    {:ok, cleared} =
      AccountPool.update(tenant, keyless["id"], %{"api_key" => "", "version" => keyed["version"]})

    assert cleared["key_hint"] == nil
    assert {:ok, opts} = AccountPool.dispatch(route, &{:ok, &1})
    refute opts["api_key"]

    # Every catalog source still needs a key, on create and on replace.
    assert {:error, :invalid_input} = key(tenant, "openrouter", "")

    assert {:error, :invalid_input} =
             AccountPool.create(tenant, %{
               "credential_kind" => "provider_api_key",
               "source" => "openrouter"
             })

    {:ok, router} = key(tenant, "openrouter", "sk-or-v1-0123456789abcdef")

    assert {:error, :invalid_input} =
             AccountPool.update(tenant, router["id"], %{
               "api_key" => "",
               "version" => router["version"]
             })
  end

  test "a model only a Custom endpoint lists can be chosen and served", %{tenant: tenant} do
    # Not in the catalog, and no Custom endpoint lists it yet.
    assert {:error, _} = choose(tenant, "llama3.2:3b", nil, true)

    {:ok, custom} =
      key(tenant, "custom", "", %{
        "base_url" => "https://ollama.example.test/v1",
        "protocol" => "chat_completions",
        "models" => ["llama3.2:3b"]
      })

    # Automatic, with pay-per-use allowed.
    {:ok, choice} = choose(tenant, "llama3.2:3b", nil, true)
    {:ok, template} = ModelChoice.record(choice, tenant)
    assert template["model_display_name"] == "llama3.2:3b"
    assert template["model_vendor"] == nil
    assert template["max_tokens"] == 32_000
    assert template["context_tokens"] == 0
    assert template["supports_images"] == false

    {:ok, llm} = ModelChoice.resolve_llm(choice, tenant)
    assert {:ok, opts} = AccountPool.dispatch(llm, &{:ok, &1})
    assert opts["base_url"] == "https://ollama.example.test/v1"
    assert opts["model"] == "llama3.2:3b"

    # Without pay-per-use the Custom key does not serve, as for any key.
    assert {:error, _} =
             AccountPool.dispatch(route(tenant, "llama3.2:3b", false), fn _ ->
               flunk("a pay-per-use key must not be called")
             end)

    # A new Custom-only choice opts in. Old choices with no flag inherit
    # that default, while stored false keeps the original billing decision.
    assert {:ok, %{"allow_paid" => true}} = choose(tenant, "llama3.2:3b", nil, false)

    legacy = %{"kind" => "catalog", "model" => "llama3.2:3b"}
    assert {:ok, %{"allow_paid" => true}} = ModelChoice.public(legacy, tenant)
    stored = Map.put(legacy, "allow_paid", false)
    assert {:ok, %{"allow_paid" => false}} = ModelChoice.public(stored, tenant)

    # Pinned to the Custom Profile.
    {:ok, pinned} = choose(tenant, "llama3.2:3b", nil, false, custom["id"])
    {:ok, llm} = ModelChoice.resolve_llm(pinned, tenant)
    assert {:ok, opts} = AccountPool.dispatch(llm, &{:ok, &1})
    assert opts["model"] == "llama3.2:3b"

    # Such a model has no reasoning efforts.
    assert {:error, :invalid_model_configuration} = choose(tenant, "llama3.2:3b", "high", true)

    # Another tenant's Custom endpoint does not make the model known here.
    assert {:error, _} = choose(SalixStore.Ids.new_tenant_id(), "llama3.2:3b", nil, true)

    # Once the endpoint's Profile is removed, a stored choice still reads as
    # that model, and dispatch stops the input as `model_unavailable`.
    AccountPool.delete(tenant, custom["id"], custom["version"])
    assert {:error, :not_found} = Store.get(tenant, custom["id"])
    {:ok, template} = ModelChoice.record(choice, tenant)
    assert template["model_display_name"] == "llama3.2:3b"
    assert {:ok, %{"catalog_model" => "llama3.2:3b"}} = ModelChoice.public(choice, tenant)
    {:ok, llm} = ModelChoice.resolve_llm(choice, tenant)

    assert {:error, %{"reason" => "model_unavailable", "retryable" => false}} =
             AccountPool.dispatch(llm, fn _ -> flunk("no Profile serves the model") end)
  end

  test "an Agent kept to one Profile uses only that Profile", %{tenant: tenant} do
    {:ok, openai} = key(tenant, "openai", "sk-proj-0123456789abcdef")
    {:ok, _router} = key(tenant, "openrouter", "sk-or-v1-0123456789abcdef")

    # Keeping to a key is choosing to pay for it, whatever allow_paid says.
    pinned = route(tenant, "gpt-5.6-sol", false) |> Map.put("profile_id", openai["id"])
    assert {:ok, opts} = AccountPool.dispatch(pinned, &{:ok, &1})
    assert opts["base_url"] == "https://api.openai.com/v1"

    calls = :counters.new(1, [])

    assert {:error, _} =
             AccountPool.dispatch(pinned, fn _ ->
               :counters.add(calls, 1, 1)
               {:error, %{"status" => 429}}
             end)

    assert :counters.get(calls, 1) == 1

    subscription = subscription(tenant, "codex")
    kept = route(tenant, "gpt-5.6-sol", true) |> Map.put("profile_id", subscription["id"])
    assert {:ok, opts} = AccountPool.dispatch(kept, &{:ok, &1})
    assert opts["base_url"] == "subscription://worker/v1"

    # A plan pinned for a model it does not serve fails without a call or a crash.
    kimi = subscription(tenant, "kimi-code")
    refute AccountPool.profile_serves?(tenant, kimi["id"], "gpt-5.6-sol")

    assert {:error, _} =
             route(tenant, "gpt-5.6-sol", false)
             |> Map.put("profile_id", kimi["id"])
             |> AccountPool.dispatch(fn _ -> flunk("must not dispatch") end)

    assert AccountPool.profile_serves?(tenant, openai["id"], "gpt-5.6-sol")
    refute AccountPool.profile_serves?(tenant, openai["id"], "claude-opus-5")
    refute AccountPool.profile_serves?(tenant, "missing", "gpt-5.6-sol")

    assert {:error, :invalid_model_configuration} =
             choose(tenant, "claude-opus-5", nil, false, openai["id"])
  end

  # A provider for `SalixAgent.LLM.complete_stream/5`: it streams one delta of
  # the given kind, then fails with an overloaded 529, and counts its calls.
  defmodule StreamThenOverloaded do
    def complete_stream(_messages, _tools, on_delta, opts) do
      {counter, kind} = SystemsRuntime.PersistentTerm.get({__MODULE__, :test})
      :counters.add(counter, 1, 1)
      fetch = &(Map.get(opts, &1) || Map.get(opts, to_string(&1)))

      case kind do
        :text ->
          on_delta.("Hel")

        :tool ->
          fetch.(:on_tool_delta).(%{index: 0, id: "t", name: "reply", fragment: "{"})

        :reasoning ->
          fetch.(:on_reasoning_delta).(SalixAgent.LLM.ReasoningDelta.private_reasoning("x"))
      end

      {:error, %{"status" => 529, "body" => "overloaded_error"}}
    end
  end

  # A worker that passes on response bytes, then fails.
  defmodule BytesThenOverloadedWorker do
    use GenServer
    def start_link(_), do: GenServer.start_link(__MODULE__, nil)
    def init(state), do: {:ok, state}

    def handle_call({:start, id, _payload, reply_to}, _from, state) do
      SystemsRuntime.Proc.send(
        reply_to,
        {:subscription, id, %{"type" => "data", "data" => Base.encode64("part")}}
      )

      SystemsRuntime.Proc.send(
        reply_to,
        {:subscription, id, %{"type" => "error", "status" => 529, "code" => "busy"}}
      )

      {:reply, :ok, state}
    end

    def handle_cast(_, state), do: {:noreply, state}
  end

  describe "accounts that reject a model" do
    setup %{tenant: tenant} do
      {:ok, pool} =
        AccountPool.resolve_config(%{"account_pool" => "codex", "model" => "gpt-5.6-sol"}, tenant)

      {:ok, pool: pool}
    end

    test "HTTP 400 model_not_found retries the next subscription account without cooling down the first",
         %{tenant: tenant, pool: pool} do
      first = subscription(tenant, "codex", %{"email" => "lin-1@example.com"})
      second = subscription(tenant, "codex", %{"email" => "lin-2@example.com"})
      calls = :counters.new(1, [])

      model_not_found_body =
        ~s({"error":{"code":"subscription_request_failed","message":"subscription_request_failed","failure_class":"model_not_found"}})

      assert {:ok, :second_ok} =
               AccountPool.dispatch(pool, fn _opts ->
                 :counters.add(calls, 1, 1)

                 if :counters.get(calls, 1) == 1 do
                   {:error, %{"status" => 400, "body" => model_not_found_body}}
                 else
                   {:ok, :second_ok}
                 end
               end)

      assert :counters.get(calls, 1) == 2

      for account <- [first, second] do
        assert {:ok, stored} = Store.get(tenant, account["id"])
        assert stored["cooldown_until"] == nil
      end
    end

    test "HTTP 400 model_not_found refills past the initial candidate batch", %{
      tenant: tenant,
      pool: pool
    } do
      accounts =
        for idx <- 1..4 do
          subscription(tenant, "codex", %{"email" => "lin-#{idx}@example.com"})
        end

      calls = :counters.new(1, [])

      model_not_found_body =
        ~s({"error":{"code":"subscription_request_failed","message":"subscription_request_failed","failure_class":"model_not_found"}})

      previous_level = Logger.level()
      Logger.configure(level: :info)
      on_exit(fn -> Logger.configure(level: previous_level) end)

      log =
        ExUnit.CaptureLog.capture_log(
          [level: :info, format: {CommaLog.Formatter, :format}, metadata: :all],
          fn ->
            assert {:ok, :fourth_ok} =
                     AccountPool.dispatch(pool, fn _opts ->
                       :counters.add(calls, 1, 1)

                       if :counters.get(calls, 1) < 4 do
                         {:error, %{"status" => 400, "body" => model_not_found_body}}
                       else
                         {:ok, :fourth_ok}
                       end
                     end)
          end
        )

      assert :counters.get(calls, 1) == 4

      selected_ids =
        log
        |> String.split("\n", trim: true)
        |> Enum.map(&Jason.decode!/1)
        |> Enum.filter(&(&1["msg"] == "subscription_account_selected"))
        |> Enum.map(& &1["account_id"])

      assert length(selected_ids) == 4
      assert MapSet.new(selected_ids) == MapSet.new(Enum.map(accounts, & &1["id"]))
    end

    test "a request-level HTTP 400 stops on the first subscription account without retrying", %{
      tenant: tenant,
      pool: pool
    } do
      subscription(tenant, "codex", %{"email" => "lin-a@example.com"})
      subscription(tenant, "codex", %{"email" => "lin-b@example.com"})
      calls = :counters.new(1, [])

      invalid_body = ~s({"error":{"type":"invalid_request_error","message":"bad parameter"}})

      assert {:error, %{"status" => 400}} =
               AccountPool.dispatch(pool, fn _opts ->
                 :counters.add(calls, 1, 1)
                 {:error, %{"status" => 400, "body" => invalid_body}}
               end)

      assert :counters.get(calls, 1) == 1
    end

    test "HTTP 400 with model_not_found only in message does not retry or fail over", %{
      tenant: tenant,
      pool: pool
    } do
      subscription(tenant, "codex", %{"email" => "lin-m1@example.com"})
      subscription(tenant, "codex", %{"email" => "lin-m2@example.com"})
      {:ok, _} = key(tenant, "openai", "sk-proj-0123456789abcdef")

      message_only_body =
        ~s({"error":{"type":"invalid_request_error","message":"unknown parameter: model_not_found"}})

      pool_calls = :counters.new(1, [])

      assert {:error, %{"status" => 400}} =
               AccountPool.dispatch(pool, fn _opts ->
                 :counters.add(pool_calls, 1, 1)
                 {:error, %{"status" => 400, "body" => message_only_body}}
               end)

      assert :counters.get(pool_calls, 1) == 1

      catalog_calls = :counters.new(1, [])

      assert {:error, %{"status" => 400}} =
               AccountPool.dispatch(route(tenant, "gpt-5.6-sol", true), fn opts ->
                 :counters.add(catalog_calls, 1, 1)
                 assert opts["base_url"] == "subscription://worker/v1"
                 {:error, %{"status" => 400, "body" => message_only_body}}
               end)

      assert :counters.get(catalog_calls, 1) == 1
    end

    test "HTTP 504 with structured model_not_found does not fail over", %{tenant: tenant} do
      {:ok, _} = key(tenant, "openai", "sk-proj-0123456789abcdef")
      {:ok, _} = key(tenant, "openrouter", "sk-or-v1-0123456789abcdef")

      timeout_body = ~s({"error":{"code":"model_not_found","message":"gateway timeout"}})
      calls = :counters.new(1, [])

      assert {:error, %{"status" => 504}} =
               AccountPool.dispatch(route(tenant, "gpt-5.6-sol", true), fn _opts ->
                 :counters.add(calls, 1, 1)
                 {:error, %{"status" => 504, "body" => timeout_body}}
               end)

      assert :counters.get(calls, 1) == 1
    end

    test "direct API key HTTP 400 with structured code model_not_found fails over to the next API key",
         %{tenant: tenant} do
      {:ok, _} = key(tenant, "openai", "sk-proj-0123456789abcdef")
      {:ok, _} = key(tenant, "openrouter", "sk-or-v1-0123456789abcdef")

      body = ~s({"error":{"code":"model_not_found","message":"model unavailable"}})
      calls = :counters.new(1, [])
      first_url = make_ref()

      assert {:ok, opts} =
               AccountPool.dispatch(route(tenant, "gpt-5.6-sol", true), fn opts ->
                 :counters.add(calls, 1, 1)

                 if :counters.get(calls, 1) == 1 do
                   Process.put(first_url, opts["base_url"])
                   {:error, %{"status" => 400, "body" => body}}
                 else
                   {:ok, opts}
                 end
               end)

      assert :counters.get(calls, 1) == 2

      assert MapSet.new([Process.get(first_url), opts["base_url"]]) ==
               MapSet.new(["https://api.openai.com/v1", "https://openrouter.ai/api/v1"])
    end

    test "direct API key HTTP 400 from LLM.Error.http/3 with decoded map fails over only on structured model_not_found",
         %{tenant: tenant} do
      {:ok, _} = key(tenant, "openai", "sk-proj-0123456789abcdef")
      {:ok, _} = key(tenant, "openrouter", "sk-or-v1-0123456789abcdef")
      catalog = route(tenant, "gpt-5.6-sol", true)

      calls = :counters.new(1, [])
      first_url = make_ref()

      assert {:ok, opts} =
               AccountPool.dispatch(catalog, fn opts ->
                 :counters.add(calls, 1, 1)

                 if :counters.get(calls, 1) == 1 do
                   Process.put(first_url, opts["base_url"])

                   SalixAgent.LLM.Error.http("openai", 400, %{
                     "error" => %{"code" => "model_not_found"}
                   })
                 else
                   {:ok, opts}
                 end
               end)

      assert :counters.get(calls, 1) == 2

      assert MapSet.new([Process.get(first_url), opts["base_url"]]) ==
               MapSet.new(["https://api.openai.com/v1", "https://openrouter.ai/api/v1"])

      message_only_calls = :counters.new(1, [])

      assert {:error, %{"status" => 400}} =
               AccountPool.dispatch(catalog, fn _opts ->
                 :counters.add(message_only_calls, 1, 1)

                 SalixAgent.LLM.Error.http("openai", 400, %{
                   "error" => %{
                     "type" => "invalid_request_error",
                     "message" => "unknown parameter: model_not_found"
                   }
                 })
               end)

      assert :counters.get(message_only_calls, 1) == 1
    end

    test "HTTP 504 does not replay on another subscription account in the pool", %{
      tenant: tenant,
      pool: pool
    } do
      subscription(tenant, "codex", %{"email" => "lin-504a@example.com"})
      subscription(tenant, "codex", %{"email" => "lin-504b@example.com"})

      tuple_504 = {:error, {:http, 504, ~s({"error":{"code":"model_not_found"}})}, nil}
      tuple_calls = :counters.new(1, [])

      assert ^tuple_504 =
               AccountPool.dispatch(pool, fn _opts ->
                 :counters.add(tuple_calls, 1, 1)
                 tuple_504
               end)

      assert :counters.get(tuple_calls, 1) == 1

      map_calls = :counters.new(1, [])

      assert {:error, %{"status" => 504}} =
               AccountPool.dispatch(pool, fn _opts ->
                 :counters.add(map_calls, 1, 1)

                 SalixAgent.LLM.Error.http("openai_responses", 504, %{
                   "error" => %{"code" => "model_not_found"}
                 })
               end)

      assert :counters.get(map_calls, 1) == 1
    end

    test "SiteProxy HTTP 400 error tuples retry and fail over only for structured model_not_found without cooling down",
         %{tenant: tenant, pool: pool} do
      first = subscription(tenant, "codex", %{"email" => "lin-sp1@example.com"})
      second = subscription(tenant, "codex", %{"email" => "lin-sp2@example.com"})
      {:ok, _} = key(tenant, "openai", "sk-proj-0123456789abcdef")
      catalog = route(tenant, "gpt-5.6-sol", true)

      model_not_found_body =
        ~s({"error":{"code":"subscription_request_failed","message":"subscription_request_failed","failure_class":"model_not_found"}})

      invalid_body = ~s({"error":{"type":"invalid_request_error","message":"bad parameter"}})

      for error_tuple <- [
            {:error, {:http, 400, model_not_found_body}},
            {:error, {:http, 400, model_not_found_body}, nil}
          ] do
        calls = :counters.new(1, [])

        assert {:ok, :next_account} =
                 AccountPool.dispatch(pool, fn _opts ->
                   :counters.add(calls, 1, 1)
                   if :counters.get(calls, 1) == 1, do: error_tuple, else: {:ok, :next_account}
                 end)

        assert :counters.get(calls, 1) == 2

        for account <- [first, second] do
          assert {:ok, stored} = Store.get(tenant, account["id"])
          assert stored["cooldown_until"] == nil
        end

        assert {:ok, opts} =
                 AccountPool.dispatch(catalog, fn opts ->
                   if opts["base_url"] == "subscription://worker/v1",
                     do: error_tuple,
                     else: {:ok, opts}
                 end)

        assert opts["base_url"] == "https://api.openai.com/v1"
      end

      for error_tuple <- [
            {:error, {:http, 400, invalid_body}},
            {:error, {:http, 400, invalid_body}, nil}
          ] do
        pool_calls = :counters.new(1, [])

        assert ^error_tuple =
                 AccountPool.dispatch(pool, fn _opts ->
                   :counters.add(pool_calls, 1, 1)
                   error_tuple
                 end)

        assert :counters.get(pool_calls, 1) == 1

        catalog_calls = :counters.new(1, [])

        assert ^error_tuple =
                 AccountPool.dispatch(catalog, fn opts ->
                   :counters.add(catalog_calls, 1, 1)
                   assert opts["base_url"] == "subscription://worker/v1"
                   error_tuple
                 end)

        assert :counters.get(catalog_calls, 1) == 1

        for account <- [first, second] do
          assert {:ok, stored} = Store.get(tenant, account["id"])
          assert stored["cooldown_until"] == nil
        end
      end
    end

    test "catalog dispatch fails over to an API key on HTTP 400 model_not_found, but not on request-level HTTP 400",
         %{tenant: tenant} do
      subscription(tenant, "codex", %{"email" => "lin@example.com"})
      {:ok, _} = key(tenant, "openai", "sk-proj-0123456789abcdef")
      catalog = route(tenant, "gpt-5.6-sol", true)

      model_not_found_body =
        ~s({"error":{"code":"subscription_request_failed","message":"subscription_request_failed","failure_class":"model_not_found"}})

      assert {:ok, opts} =
               AccountPool.dispatch(catalog, fn opts ->
                 if opts["base_url"] == "subscription://worker/v1" do
                   {:error, %{"status" => 400, "body" => model_not_found_body}}
                 else
                   {:ok, opts}
                 end
               end)

      assert opts["base_url"] == "https://api.openai.com/v1"

      invalid_body = ~s({"error":{"type":"invalid_request_error","message":"bad parameter"}})
      calls = :counters.new(1, [])

      assert {:error, %{"status" => 400}} =
               AccountPool.dispatch(catalog, fn opts ->
                 :counters.add(calls, 1, 1)
                 assert opts["base_url"] == "subscription://worker/v1"
                 {:error, %{"status" => 400, "body" => invalid_body}}
               end)

      assert :counters.get(calls, 1) == 1
    end
  end

  test "a model turned off on a Profile is not served by it; another Profile serves it", %{
    tenant: tenant
  } do
    plan = subscription(tenant, "codex")
    {:ok, router} = key(tenant, "openrouter", "sk-or-v1-0123456789abcdef")
    assert AccountPool.profile_serves?(tenant, plan["id"], "gpt-5.6-sol")

    assert {:ok, off} =
             AccountPool.update(tenant, plan["id"], %{
               "disabled_models" => ["gpt-5.6-sol", "gpt-5.6-sol"],
               "version" => plan["version"]
             })

    assert off["disabled_models"] == ["gpt-5.6-sol"]
    assert {:ok, %{"disabled_models" => ["gpt-5.6-sol"]}} = Store.get(tenant, plan["id"])
    refute AccountPool.profile_serves?(tenant, plan["id"], "gpt-5.6-sol")
    assert AccountPool.profile_serves?(tenant, plan["id"], "gpt-6-luna")
    assert AccountPool.profile_serves?(tenant, router["id"], "gpt-5.6-sol")

    # The plan's pool has no account for the model, so the key serves it.
    assert {:ok, opts} = AccountPool.dispatch(route(tenant, "gpt-5.6-sol", true), &{:ok, &1})
    assert opts["base_url"] == "https://openrouter.ai/api/v1"

    assert {:error, error} =
             AccountPool.dispatch(route(tenant, "gpt-5.6-sol", false), fn _ ->
               flunk("an account that turned the model off must not serve it")
             end)

    # The key serves the model, but this choice does not allow pay-per-use.
    assert error["body"] =~ "only API keys serve gpt-5.6-sol here"

    assert {:error, _} =
             route(tenant, "gpt-5.6-sol", false)
             |> Map.put("profile_id", plan["id"])
             |> AccountPool.dispatch(fn _ ->
               flunk("a pin must not serve a model it turned off")
             end)

    # Another account of the same plan still offers it.
    other = subscription(tenant, "codex")

    assert {:ok, opts} = AccountPool.dispatch(route(tenant, "gpt-5.6-sol", false), &{:ok, &1})
    assert opts["base_url"] == "subscription://worker/v1"

    assert {:ok, [only]} =
             Store.candidates(tenant, "codex", "gpt-5.6-sol", nil, [], "gpt-5.6-sol")

    assert only["id"] == other["id"]

    # An API key's exclusion holds on the automatic and the pinned path.
    {:ok, _} =
      AccountPool.update(tenant, router["id"], %{
        "disabled_models" => ["claude-opus-5"],
        "version" => router["version"]
      })

    refute AccountPool.profile_serves?(tenant, router["id"], "claude-opus-5")

    assert {:error, _} =
             AccountPool.dispatch(route(tenant, "claude-opus-5", true), fn _ ->
               flunk("a key must not serve a model it turned off")
             end)

    assert {:error, _} =
             route(tenant, "claude-opus-5", true)
             |> Map.put("profile_id", router["id"])
             |> AccountPool.dispatch(fn _ -> flunk("must not dispatch") end)

    # Turning it back on serves it again.
    {:ok, on} =
      AccountPool.update(tenant, plan["id"], %{
        "disabled_models" => [],
        "version" => off["version"]
      })

    assert on["disabled_models"] == []
    assert AccountPool.profile_serves?(tenant, plan["id"], "gpt-5.6-sol")
  end

  test "a subscription additively serves its listed-only models while keeping baseline routes and API keys unaffected",
       %{tenant: tenant} do
    # Unlisted, a ChatGPT plan serves its baseline routes and none of its listed_only routes.
    unlisted = subscription(tenant, "codex")
    assert AccountPool.profile_serves?(tenant, unlisted["id"], "gpt-5.6-sol")
    refute AccountPool.profile_serves?(tenant, unlisted["id"], "gpt-5.5")

    # Listed, it additively serves the listed_only model while keeping baseline routes servable.
    listed = subscription(tenant, "codex", %{"models" => ["gpt-5.5"]})
    assert AccountPool.profile_serves?(tenant, listed["id"], "gpt-5.5")
    assert AccountPool.profile_serves?(tenant, listed["id"], "gpt-5.6-sol")

    assert {:ok, [only]} = Store.candidates(tenant, "codex", "gpt-5.5", nil, [], "gpt-5.5")
    assert only["id"] == listed["id"]

    # Both accounts can still serve the baseline plan model.
    assert {:ok, baseline_candidates} =
             Store.candidates(tenant, "codex", "gpt-5.6-sol", nil, [], "gpt-5.6-sol")

    assert length(baseline_candidates) == 2

    # A station borrowing the plan gets catalog ids, not raw provider spellings.
    {:ok, stored} = Store.get(tenant, listed["id"])
    assert "gpt-5.5" in AccountPool.profile_models(stored)
    assert "gpt-5.6-sol" in AccountPool.profile_models(stored)

    assert {:ok, opts} = AccountPool.dispatch(route(tenant, "gpt-5.5", false), &{:ok, &1})
    assert opts["base_url"] == "subscription://worker/v1"
    assert opts["model"] == "gpt-5.5"

    # API keys keep their catalog routes without per-key listing filtering.
    {:ok, router} = key(tenant, "openrouter", "sk-or-v1-0123456789abcdef")
    assert AccountPool.profile_serves?(tenant, router["id"], "gpt-5.6-sol")
    assert AccountPool.profile_serves?(tenant, router["id"], "claude-opus-5")
  end

  test "an unlisted subscription model dispatches without granting paid fallback", %{
    tenant: tenant
  } do
    id = "gpt-7-preview"
    unlisted = subscription(tenant, "codex")

    plan =
      subscription(tenant, "codex", %{
        "models" => [id, "gpt-5.5-20261201"],
        "model_info" => %{
          id => %{
            "name" => "GPT-7 Preview",
            "context_tokens" => 1_050_000,
            "max_tokens" => 96_000,
            "efforts" => ["high"],
            "images" => true
          }
        }
      })

    {:ok, _custom} =
      key(tenant, "custom", "", %{
        "base_url" => "https://api.example.test/v1",
        "protocol" => "chat_completions",
        "models" => [id]
      })

    assert {:ok, %{"models" => [entry]}} = AccountPool.servable_models(tenant, query: id)

    assert %{
             "id" => ^id,
             "name" => "GPT-7 Preview",
             "served_by" => "subscription",
             "vendor" => "openai",
             "in_catalog" => false,
             "efforts" => ["high"],
             "subscription_plans" => ["codex"],
             "api_key_sources" => [%{"id" => "custom"}],
             "requires_allow_paid" => false
           } = entry

    assert id in AccountPool.profile_models(plan)
    refute "gpt-5.5-20261201" in AccountPool.profile_models(plan)
    refute AccountPool.profile_serves?(tenant, unlisted["id"], id)
    assert {:ok, [candidate]} = Store.candidates(tenant, "codex", id, nil, [], id)
    assert candidate["id"] == plan["id"]

    assert {:ok, %{"allow_paid" => false} = choice} =
             ModelChoice.choose(%{"kind" => "catalog", "model" => id}, tenant, served: true)

    assert {:ok, route} = ModelChoice.resolve_llm(choice, tenant)

    assert {:ok,
            %{
              "base_url" => "subscription://worker/v1",
              "model" => ^id,
              "context_tokens" => 1_050_000,
              "max_tokens" => 96_000,
              "supports_images" => true
            }} = AccountPool.dispatch(route, &{:ok, &1})

    assert {:ok, _} = AccountPool.delete(tenant, plan["id"], plan["version"])

    assert {:ok, %{"provider_config" => %{"allow_paid" => false}}} =
             ModelChoice.record(choice, tenant)

    assert {:ok, no_subscription} = ModelChoice.resolve_llm(choice, tenant)

    assert {:error,
            %{
              "reason" => "model_unavailable",
              "pay_per_use_required" => true,
              "retryable" => false
            }} =
             AccountPool.dispatch(no_subscription, fn _ ->
               flunk("a removed subscription must not grant pay-per-use")
             end)
  end

  test "older Claude models and alternate spellings do not reappear as discoveries", %{
    tenant: tenant
  } do
    older = %{
      "claude-3-opus-20240229" => "2024-02-29",
      "claude-3-5-sonnet-20241022" => "2024-10-22",
      "claude-3-7-sonnet-20250219" => "2025-02-19"
    }

    alias_id = "claude-opus-4-1-20250805"
    fresh = "claude-next-preview"
    info = Map.new(older, fn {id, date} -> {id, %{"release_date" => date}} end)

    plan =
      subscription(tenant, "claude", %{
        "models" => [alias_id, fresh | Map.keys(older)],
        "model_info" => info
      })

    assert {:ok, %{"models" => models}} = AccountPool.servable_models(tenant)
    discovered = for %{"in_catalog" => false, "id" => id} <- models, do: id
    assert discovered == [fresh]
    assert fresh in AccountPool.profile_models(plan)
    refute alias_id in AccountPool.profile_models(plan)
  end

  test "a usable key supplies its own limits while an OAuth refresh keeps the plan eligible",
       %{tenant: tenant} do
    id = "gpt-7-preview"
    now = SystemsClock.system_time(:second)

    subscription(tenant, "codex", %{
      "status" => "login",
      "refresh_deadline" => now - 1,
      "models" => [id]
    })

    subscription(tenant, "codex", %{
      "models" => [id],
      "disabled_models" => [id]
    })

    {:ok, custom} =
      key(tenant, "custom", "", %{
        "base_url" => "https://api.example.test/v1",
        "protocol" => "chat_completions",
        "models" => [id],
        "model_info" => %{id => %{"context_tokens" => 50_000, "max_tokens" => 16_000}}
      })

    request = %{"kind" => "catalog", "model" => id}

    assert {:ok, %{"custom_only" => true, "context_tokens" => 50_000, "max_tokens" => 16_000}} =
             AccountPool.custom_model(tenant, id)

    assert :error = AccountPool.plan_listed_model(tenant, "codex", id)
    assert {:ok, %{"allow_paid" => true}} = ModelChoice.choose(request, tenant)

    refreshing =
      subscription(tenant, "codex", %{
        "status" => "login",
        "refresh_deadline" => now + 300,
        "models" => [id],
        "model_info" => %{id => %{"name" => "GPT-7 Preview", "efforts" => ["high"]}}
      })

    assert {:ok, %{"custom_only" => false, "max_tokens" => 128_000}} =
             AccountPool.custom_model(tenant, id)

    runtime = %{
      "kind" => "runtime",
      "provider" => "codex",
      "model" => id,
      "reasoning_effort" => "high"
    }

    assert {:ok, ^runtime} = ModelChoice.choose(runtime, tenant, account_id: refreshing["id"])
    assert {:ok, %{"allow_paid" => false}} = ModelChoice.choose(request, tenant)

    assert {:ok, %{"allow_paid" => true} = pinned} =
             ModelChoice.choose(Map.put(request, "profile_id", custom["id"]), tenant)

    assert {:ok, %{"max_tokens" => 16_000, "context_tokens" => 50_000, "model_vendor" => nil}} =
             ModelChoice.record(pinned, tenant)

    assert {:ok, llm} = ModelChoice.resolve_llm(pinned, tenant)

    assert {:ok, %{"max_tokens" => 16_000, "base_url" => "https://api.example.test/v1"}} =
             AccountPool.dispatch(llm, &{:ok, &1})
  end

  test "runtime choices use subscription metadata and remain readable after removal", %{
    tenant: tenant
  } do
    id = "gpt-7-preview"

    subscription(tenant, "codex", %{
      "models" => [id],
      "disabled_models" => [id],
      "model_info" => %{id => %{"name" => "Disabled listing", "efforts" => ["low"]}}
    })

    plan =
      subscription(tenant, "codex", %{
        "models" => [id],
        "model_info" => %{id => %{"name" => "GPT-7 Preview", "efforts" => ["high"]}}
      })

    subscription(tenant, "claude", %{"models" => ["claude-next-preview"]})

    request = %{
      "kind" => "runtime",
      "provider" => "codex",
      "model" => id,
      "reasoning_effort" => "high"
    }

    assert {:ok, ^request} = ModelChoice.choose(request, tenant)
    assert {:ok, ^request} = SalixAgent.StationBinding.model(request, tenant)

    assert {:ok,
            %{
              "model" => ^id,
              "model_display_name" => "GPT-7 Preview",
              "model_vendor" => "openai",
              "context_tokens" => 200_000,
              "max_tokens" => 128_000
            }} = ModelChoice.record(request, tenant)

    assert {:ok, %{"context_tokens" => 200_000, "max_tokens" => 128_000, "custom_only" => false}} =
             AccountPool.custom_model(tenant, id)

    assert {:ok,
            %{"model_vendor" => "anthropic", "context_tokens" => 200_000, "max_tokens" => 64_000}} =
             ModelChoice.record(
               %{"kind" => "runtime", "provider" => "claude", "model" => "claude-next-preview"},
               tenant
             )

    for invalid <- [
          Map.put(request, "reasoning_effort", "low"),
          Map.put(request, "model", "gpt-7-unlisted"),
          Map.put(request, "provider", "claude")
        ] do
      assert {:error, :invalid_model_configuration} = ModelChoice.choose(invalid, tenant)
    end

    assert {:ok, _} = AccountPool.delete(tenant, plan["id"], plan["version"])
    assert {:error, :invalid_model_configuration} = ModelChoice.choose(request, tenant)

    assert {:ok,
            %{"model" => ^id, "model_display_name" => ^id, "model_vendor" => "openai"} = stale} =
             ModelChoice.record(request, tenant)

    assert {:error, :invalid_model_configuration} = ModelChoice.llm_config(stale)
  end

  test "a subscription serves before any pay-per-use key", %{tenant: tenant} do
    subscription(tenant, "codex")
    {:ok, _} = key(tenant, "openai", "sk-proj-0123456789abcdef")

    assert {:ok, opts} = AccountPool.dispatch(route(tenant, "gpt-5.6-sol", true), &{:ok, &1})
    assert opts["base_url"] == "subscription://worker/v1"
    assert opts["model"] == "gpt-5.6-sol"
    assert is_function(opts["transport"], 2)
  end

  test "own subscriptions at their usage limit stop the input as quota_exhausted, naming the one that refills first",
       %{tenant: tenant} do
    now = SystemsClock.system_time(:millisecond)

    used_up = fn hours ->
      %{
        "quota" => %{
          "observed_at" => now,
          "windows" => [
            %{"used_percent" => 100, "resets_at" => now + hours * 3_600_000, "minutes" => 10_080}
          ]
        }
      }
    end

    later = subscription(tenant, "codex", Map.put(used_up.(30), "name", "Later"))
    sooner = subscription(tenant, "codex", Map.put(used_up.(3), "name", "ChatGPT Plus"))

    for route <- [
          route(tenant, "gpt-5.6-sol", false),
          Map.put(route(tenant, "gpt-5.6-sol", false), "profile_id", sooner["id"])
        ] do
      assert {:error, error} =
               AccountPool.dispatch(route, fn _ -> flunk("a used-up plan must not be called") end)

      assert error["error_class"] == "billing_unavailable"
      assert error["reason"] == "quota_exhausted"
      assert error["retryable"] == false

      assert error["funding"] == %{
               "source" => "codex",
               "profile_id" => sooner["id"],
               "profile_name" => "ChatGPT Plus",
               "reset_at" => div(now + 3 * 3_600_000, 1000)
             }
    end

    # Kept to the other plan, the stop names that one.
    assert {:error, %{"reason" => "quota_exhausted", "funding" => %{"profile_id" => id}}} =
             route(tenant, "gpt-5.6-sol", false)
             |> Map.put("profile_id", later["id"])
             |> AccountPool.dispatch(fn _ -> flunk("a used-up plan must not be called") end)

    assert id == later["id"]

    # A plan with allowance left serves; pay-per-use serves past used-up plans.
    {:ok, _} = key(tenant, "openai", "sk-proj-0123456789abcdef")
    assert {:ok, opts} = AccountPool.dispatch(route(tenant, "gpt-5.6-sol", true), &{:ok, &1})
    assert opts["base_url"] == "https://api.openai.com/v1"

    subscription(tenant, "codex")
    assert {:ok, opts} = AccountPool.dispatch(route(tenant, "gpt-5.6-sol", false), &{:ok, &1})
    assert opts["base_url"] == "subscription://worker/v1"
  end

  test "a used-up ChatGPT plan goes on with its credits only once its owner lets it",
       %{tenant: tenant} do
    now = SystemsClock.system_time(:millisecond)

    plan =
      subscription(tenant, "codex", %{
        "name" => "ChatGPT Pro",
        "quota" => %{
          "observed_at" => now,
          "windows" => [
            %{"used_percent" => 100, "resets_at" => now + 3_600_000, "minutes" => 10_080}
          ],
          "credits" => %{"has_credits" => true, "unlimited" => false, "balance" => "60470"}
        }
      })

    # Credits alone are not spent: the stop says the plan has some.
    assert {:error, %{"reason" => "quota_exhausted", "funding" => funding}} =
             AccountPool.dispatch(route(tenant, "gpt-5.6-sol", false), fn _ ->
               flunk("credits must not be spent unasked")
             end)

    assert funding["profile_id"] == plan["id"]
    assert funding["credits"] == true

    {:ok, on} =
      AccountPool.update(tenant, plan["id"], %{
        "use_credits" => true,
        "version" => plan["version"]
      })

    assert on["use_credits"] == true

    # Plans a provider asked to wait do not keep it from serving now.
    for _ <- 1..3, do: subscription(tenant, "codex", %{"cooldown_until" => now + 60_000})
    assert {:ok, [first | _]} = Store.candidates(tenant, "codex", "gpt-5.6-sol")
    assert first["id"] == plan["id"]
    assert {:ok, opts} = AccountPool.dispatch(route(tenant, "gpt-5.6-sol", false), &{:ok, &1})
    assert opts["base_url"] == "subscription://worker/v1"

    # A plan with allowance left still serves first.
    fresh = subscription(tenant, "codex")
    assert {:ok, [first, second | _]} = Store.candidates(tenant, "codex", "gpt-5.6-sol")
    assert {first["id"], second["id"]} == {fresh["id"], plan["id"]}
  end

  describe "a platform Router" do
    setup %{tenant: tenant} do
      platform = AccountPool.platform_tenant()

      on_exit(fn ->
        Store.query("DELETE FROM subscription_accounts WHERE tenant_id=$1", [platform])
        PlatformRouter.delete(tenant)
      end)

      {:ok, platform_key} = key(platform, "openrouter", "sk-or-v1-platform-router-0000")
      {:ok, platform_key: platform_key}
    end

    test "serves on platform keys first, then the tenant's subscriptions; its keys only when the record allows pay-per-use",
         %{tenant: tenant, platform_key: platform_key} do
      subscription(tenant, "codex")
      {:ok, _} = key(tenant, "openai", "sk-proj-0123456789abcdef")

      assert {:ok, %{"allow_paid" => false}} =
               PlatformRouter.put(tenant, %{"model" => "gpt-5.6-sol", "billing" => "record"})

      route = marked_route(tenant, "gpt-5.6-sol")
      assert route["platform"] == true
      refute route["allow_paid"]

      # The platform key serves, and the meta names what served it.
      assert {:ok, opts} = AccountPool.dispatch(route, &{:ok, &1})
      assert opts["api_key"] == "sk-or-v1-platform-router-0000"
      assert opts["credential_scope"] == "platform"
      assert opts["funding"] == %{"scope" => "platform", "billing" => "record"}

      attempts = fn -> Enum.reverse(Process.get(:attempts, [])) end

      record_attempt = fn opts ->
        Process.put(:attempts, [opts["base_url"] | Process.get(:attempts, [])])
      end

      # A platform key refused before output: the tenant's subscription serves.
      platform_fails = fn opts ->
        record_attempt.(opts)

        if opts["api_key"] == "sk-or-v1-platform-router-0000",
          do: {:error, %{"status" => 429}},
          else: {:ok, opts}
      end

      assert {:ok, opts} = AccountPool.dispatch(route, platform_fails)
      assert opts["base_url"] == "subscription://worker/v1"
      assert opts["funding"] == %{"scope" => "tenant", "billing" => "record"}
      assert attempts.() == ["https://openrouter.ai/api/v1", "subscription://worker/v1"]

      # No subscription serves either: the tenant's API key is not tried, and
      # the stop is the platform attempt's.
      only_tenant_key = fn opts ->
        record_attempt.(opts)

        if opts["api_key"] == "sk-proj-0123456789abcdef",
          do: {:ok, opts},
          else: {:error, %{"status" => 429}}
      end

      Process.delete(:attempts)
      assert {:error, meta} = AccountPool.dispatch(route, only_tenant_key)
      assert meta["funding"] == %{"source" => "platform"}
      assert attempts.() == ["https://openrouter.ai/api/v1", "subscription://worker/v1"]

      # When nothing serves, the stop is the platform's and names no platform Profile.
      assert {:error, meta} =
               AccountPool.dispatch(route, fn _ ->
                 {:error, %{"status" => 402, "body" => "insufficient_quota"}}
               end)

      assert meta["funding"] == %{"source" => "platform"}
      refute inspect(meta) =~ platform_key["id"]
      refute inspect(meta) =~ "sk-or-v1-platform-router-0000"

      # The record allows pay-per-use: the tenant's key serves past the
      # subscriptions, funded by the tenant. The record decides, so the stored
      # choice without `allow_paid` does not keep the key out.
      assert {:ok, %{"allow_paid" => true}} =
               PlatformRouter.put(tenant, %{
                 "model" => "gpt-5.6-sol",
                 "billing" => "record",
                 "allow_paid" => "true"
               })

      subscription(tenant, "codex")
      Process.delete(:attempts)
      assert {:ok, opts} = AccountPool.dispatch(route, only_tenant_key)
      assert opts["api_key"] == "sk-proj-0123456789abcdef"
      assert opts["funding"] == %{"scope" => "tenant", "billing" => "record"}
      assert hd(attempts.()) == "https://openrouter.ai/api/v1"
      assert List.last(attempts.()) == "https://api.openai.com/v1"

      # Turned off again without re-applying: a stored choice that still
      # allows pay-per-use does not keep the key path.
      assert {:ok, %{"allow_paid" => false}} =
               PlatformRouter.put(tenant, %{"model" => "gpt-5.6-sol", "billing" => "record"})

      paid = marked_route(tenant, "gpt-5.6-sol", true)
      assert paid["platform"] == true
      assert paid["allow_paid"] == true
      assert paid["base_url"] == "catalog://"

      subscription(tenant, "codex")
      Process.delete(:attempts)
      assert {:error, _meta} = AccountPool.dispatch(paid, only_tenant_key)
      refute "https://api.openai.com/v1" in attempts.()

      # Cleared, no platform key serves and the choice's own `allow_paid`
      # applies; nothing is platform-funded.
      :ok = PlatformRouter.delete(tenant)
      subscription(tenant, "codex")
      assert {:ok, opts} = AccountPool.dispatch(route, &{:ok, &1})
      assert opts["base_url"] == "subscription://worker/v1"
      refute Map.has_key?(opts, "funding")

      Process.delete(:attempts)
      assert {:error, _meta} = AccountPool.dispatch(route, only_tenant_key)
      refute "https://api.openai.com/v1" in attempts.()
      refute "https://openrouter.ai/api/v1" in attempts.()

      Process.delete(:attempts)
      assert {:ok, opts} = AccountPool.dispatch(paid, only_tenant_key)
      assert opts["api_key"] == "sk-proj-0123456789abcdef"
      assert opts["credential_scope"] == "tenant"
      refute Map.has_key?(opts, "funding")
      refute "https://openrouter.ai/api/v1" in attempts.()

      # A tenant with no Profile of its own gets the usual stop.
      bare = SalixStore.Ids.new_tenant_id()

      assert {:error, error} =
               AccountPool.dispatch(marked_route(bare, "gpt-5.6-sol"), fn _ ->
                 flunk("no platform key without the record")
               end)

      assert error["reason"] == "model_unavailable"
    end

    test "priority, then id, orders the platform keys; a failure falls over to the next",
         %{tenant: tenant, platform_key: openrouter} do
      platform = AccountPool.platform_tenant()
      {:ok, openai} = key(platform, "openai", "sk-proj-platform-direct-0000")
      {:ok, _} = PlatformRouter.put(tenant, %{"model" => "gpt-5.6-sol", "billing" => "record"})
      route = marked_route(tenant, "gpt-5.6-sol")

      first = fn ->
        {:ok, record, _request, _protocol} = AccountPool.platform_key("gpt-5.6-sol")
        record["id"]
      end

      tried = fn ->
        Process.delete(:tried)

        AccountPool.dispatch(route, fn opts ->
          Process.put(:tried, Process.get(:tried, []) ++ [opts["api_key"]])
          {:error, %{"status" => 429}}
        end)

        Process.get(:tried)
      end

      # At equal priority the keys go by id, as the Profile list does.
      {:ok, %{"accounts" => by_id}} = AccountPool.list(platform)
      ids = for %{"credential_kind" => "provider_api_key"} = p <- by_id, do: p["id"]
      assert first.() == hd(ids)

      # Whichever priority is higher serves first, the route table's model
      # and the platform Router alike; the other follows.
      {:ok, openai} = set(openai, %{"priority" => 10})
      assert first.() == openai["id"]
      assert tried.() == ["sk-proj-platform-direct-0000", "sk-or-v1-platform-router-0000"]

      {:ok, openrouter} = set(openrouter, %{"priority" => 20})
      assert openrouter["priority"] == 20
      assert first.() == openrouter["id"]
      assert tried.() == ["sk-or-v1-platform-router-0000", "sk-proj-platform-direct-0000"]

      # The first turns the model off: the next serves it, and only it.
      {:ok, openrouter} = set(openrouter, %{"disabled_models" => ["gpt-5.6-sol"]})
      assert first.() == openai["id"]
      assert tried.() == ["sk-proj-platform-direct-0000"]

      # A priority is a whole number from -1000 to 1000; nothing else is stored.
      for bad <- [1001, -1001, "5", 1.5, nil] do
        assert {:error, :invalid_input} = set(openrouter, %{"priority" => bad})
      end

      assert {:error, :invalid_input} =
               key(platform, "openai", "sk-proj-platform-direct-1111", %{"priority" => 2000})

      assert {:ok, %{"priority" => -5}} =
               key(platform, "openai", "sk-proj-platform-direct-2222", %{"priority" => -5})
    end

    test "a route override replaces the default request and protocol until cleared",
         %{tenant: tenant, platform_key: openrouter} do
      model = "gpt-5.6-sol"
      platform = AccountPool.platform_tenant()

      assert {:ok, %{"model" => default, "protocol" => "chat_completions"}} =
               Models.route(model, "openrouter")

      assert {:ok, _, ^default, "chat_completions"} = AccountPool.platform_key(model)

      overrides = %{
        model => %{"request" => "openai/Provider-Deployment", "protocol" => "anthropic"}
      }

      assert {:ok, %{"route_overrides" => ^overrides} = updated} =
               set(openrouter, %{"route_overrides" => overrides})

      assert {:ok, %{"route_overrides" => ^overrides}} = stored(updated)

      assert {:ok, _, "openai/Provider-Deployment", "anthropic"} =
               AccountPool.platform_key(model)

      assert {:error, :conflict} = set(openrouter, %{"route_overrides" => %{}})

      for bad <- [
            nil,
            %{model => %{"request" => "wrong protocol", "protocol" => "responses"}},
            %{model => %{"request" => "", "protocol" => "anthropic"}},
            %{"unknown-catalog-id" => overrides[model]}
          ] do
        assert {:error, :invalid_input} = set(updated, %{"route_overrides" => bad})
      end

      assert {:error, :invalid_input} =
               key(tenant, "openrouter", "sk-or-v1-tenant-invalid", %{
                 "route_overrides" => overrides
               })

      {:ok, tenant_key} = key(tenant, "openrouter", "sk-or-v1-tenant-default")

      assert {:error, :invalid_input} =
               AccountPool.update(tenant, tenant_key["id"], %{
                 "route_overrides" => overrides,
                 "version" => tenant_key["version"]
               })

      assert {:ok, %{"route_overrides" => %{}}} = set(updated, %{"route_overrides" => %{}})
      assert {:ok, _, ^default, "chat_completions"} = AccountPool.platform_key(model)
      assert AccountPool.profile_serves?(platform, openrouter["id"], model)
    end

    test "a legacy Custom Profile can bind a catalog model using its single endpoint" do
      platform = AccountPool.platform_tenant()
      model = "gpt-5.1-thinking"

      assert {:ok, profile} =
               AccountPool.create(platform, %{
                 "credential_kind" => "provider_api_key",
                 "name" => "Legacy gateway",
                 "connection" => %{
                   "endpoint" => "https://gateway.example.test/v1",
                   "protocol" => "openai_responses",
                   "auth_scheme" => "bearer"
                 },
                 "credentials" => %{"api_key" => "test-legacy-key"}
               })

      overrides = %{model => %{"request" => "Legacy-Deployment", "protocol" => "responses"}}
      assert {:ok, _} = set(profile, %{"route_overrides" => overrides})
      assert {:ok, record, "Legacy-Deployment", "responses"} = AccountPool.platform_key(model)
      assert record["id"] == profile["id"]
    end

    test "bindings for missing Cloudflare and OpenRouter routes enter priority failover",
         %{tenant: tenant, platform_key: openrouter} do
      platform = AccountPool.platform_tenant()
      model = "gpt-5.1-thinking"
      cloudflare = "cloudflare-ai-gateway"
      assert :error = Models.route(model, cloudflare)
      assert :error = Models.route(model, "openrouter")
      assert {:error, :platform_model_unavailable} = AccountPool.platform_key(model)

      cf_override = %{
        model => %{"request" => "openai/Primary-Deployment", "protocol" => "responses"}
      }

      assert {:ok, %{"route_overrides" => ^cf_override} = cf} =
               key(platform, cloudflare, "test-cloudflare-key", %{
                 "base_url" =>
                   "https://gateway.ai.cloudflare.com/v1/test-account/test-gateway/openai",
                 "protocol" => "responses",
                 "priority" => 20,
                 "route_overrides" => cf_override
               })

      or_override = %{
        model => %{"request" => "openai/Fallback-Deployment", "protocol" => "chat_completions"}
      }

      assert {:ok, openrouter} = set(openrouter, %{"route_overrides" => or_override})

      assert {:ok, _} = PlatformRouter.put(tenant, %{"model" => model, "billing" => "record"})
      route = marked_route(tenant, model)
      assert {:ok, [entry]} = AccountPool.platform_catalog_models([%{"id" => model}])
      assert entry["id"] == model

      assert {:ok, %{"profiles" => profiles}} = AccountPool.platform_snapshot(%{})
      assert Enum.all?(profiles, &(model in &1["served_models"]))

      assert {:ok, all_routes} = AccountPool.platform_routes(model)

      assert Enum.map(all_routes, &{&1["key_id"], &1["sku"], &1["protocol"]}) == [
               {cf["id"], "openai/primary-deployment", "responses"},
               {openrouter["id"], "openai/fallback-deployment", "chat_completions"}
             ]

      assert {:ok, chosen, "openai/Primary-Deployment", "responses"} =
               AccountPool.platform_key(model)

      assert chosen["id"] == cf["id"]

      assert {:ok, opts} =
               AccountPool.dispatch(route, fn opts ->
                 if opts["provider"] == cloudflare do
                   assert opts["model"] == "openai/Primary-Deployment"
                   assert opts["protocol"] == "responses"
                   {:error, %{"status" => 429}}
                 else
                   {:ok, opts}
                 end
               end)

      assert opts["provider"] == "openrouter"
      assert opts["model"] == "openai/Fallback-Deployment"
      assert opts["protocol"] == "chat_completions"
      assert opts["catalog_model"] == model

      assert {:ok, _} = set(cf, %{"disabled_models" => [model]})
      assert {:ok, [fallback]} = AccountPool.platform_routes(model)
      assert fallback["key_id"] == openrouter["id"]

      assert {:ok, _} = set(openrouter, %{"disabled_models" => [model]})
      assert {:ok, []} = AccountPool.platform_catalog_models([%{"id" => model}])
      assert {:error, :platform_model_unavailable} = AccountPool.platform_key(model)
    end

    test "one edit renames, reprioritizes and rekeys a key together, or changes nothing",
         %{platform_key: profile} do
      assert {:ok, edited} =
               set(profile, %{
                 "name" => "Primary OpenRouter",
                 "priority" => 7,
                 "api_key" => "sk-or-v1-platform-rotated-4321"
               })

      assert {edited["name"], edited["priority"], edited["key_hint"]} ==
               {"Primary OpenRouter", 7, "…4321"}

      refute inspect(edited) =~ "rotated"

      # A stale version, or one bad field, changes none of them.
      assert {:error, :conflict} = set(profile, %{"name" => "Stale", "priority" => 1})
      assert {:error, :invalid_input} = set(edited, %{"name" => "Bad", "priority" => 5000})
      assert {:ok, %{"name" => "Primary OpenRouter", "priority" => 7}} = stored(edited)

      {:ok, record, _, _} = AccountPool.platform_key("gpt-5.6-sol")

      assert {:ok, %{"api_key" => "sk-or-v1-platform-rotated-4321"}} =
               Store.open(AccountPool.platform_tenant(), record["id"], record["credentials"])
    end

    test "in deduct billing a fee refusal skips the platform keys", %{tenant: tenant} do
      assert {:ok, _} =
               PlatformRouter.put(tenant, %{"model" => "gpt-5.6-sol", "billing" => "deduct"})

      refuse = fn -> {:error, %{reason: "insufficient_credits"}} end
      refused = Map.put(marked_route(tenant, "gpt-5.6-sol"), "platform_admit", refuse)

      # No subscription of the tenant serves, and its API key is not tried
      # without pay-per-use: the stop is the refusal.
      {:ok, _} = key(tenant, "openai", "sk-proj-0123456789abcdef")

      assert {:error, error} =
               AccountPool.dispatch(refused, fn _ ->
                 flunk("a refused platform key must not serve")
               end)

      assert error["error_class"] == "billing_unavailable"
      assert error["reason"] == "insufficient_credits"
      assert error["retryable"] == false

      # The tenant's subscription serves past the refusal.
      subscription(tenant, "codex")
      assert {:ok, opts} = AccountPool.dispatch(refused, &{:ok, &1})
      assert opts["funding"] == %{"scope" => "tenant", "billing" => "deduct"}

      # Admitted, the platform key serves.
      admitted = Map.put(refused, "platform_admit", fn -> :ok end)
      assert {:ok, opts} = AccountPool.dispatch(admitted, &{:ok, &1})
      assert opts["funding"] == %{"scope" => "platform", "billing" => "deduct"}
    end

    test "the site proxy keeps what served a platform Router apart from the body and the usage",
         %{tenant: tenant} do
      assert {:ok, _} =
               PlatformRouter.put(tenant, %{"model" => "gpt-5.6-sol", "billing" => "record"})

      previous = SystemsRuntime.fetch_env(:req, :default_options)

      on_exit(fn ->
        case previous do
          {:ok, value} -> SystemsRuntime.put_env(:req, :default_options, value)
          :error -> SystemsRuntime.delete_env(:req, :default_options)
        end
      end)

      # A provider that answers a completion with usage, and a stream that
      # reports none.
      Req.default_options(adapter: &platform_provider/1, retry: false)
      route = marked_route(tenant, "gpt-5.6-sol")
      req = %{messages: [%{"role" => "user", "content" => "hi"}]}
      platform = %{"funding" => %{"scope" => "platform", "billing" => "record"}}

      assert {:ok, resp, ^platform} = SalixLlm.SiteProxy.complete_served(route, req)
      refute Map.has_key?(resp, "funding")
      assert resp["usage"]["total_tokens"] == 3

      # The plain API answers the body alone.
      assert {:ok, ^resp} = SalixLlm.SiteProxy.complete(route, req)

      assert {:ok, nil, ^platform} =
               SalixLlm.SiteProxy.stream_served(route, req, fn _chunk -> :ok end)

      assert {:ok, nil} = SalixLlm.SiteProxy.stream(route, req, fn _chunk -> :ok end)
    end

    for billing <- ["deduct", "record"] do
      test "in #{billing} billing a dispatch without its check never spends a platform key", %{
        tenant: tenant
      } do
        billing = unquote(billing)

        assert {:ok, _} =
                 PlatformRouter.put(tenant, %{"model" => "gpt-5.6-sol", "billing" => billing})

        unchecked = tenant |> marked_route("gpt-5.6-sol") |> Map.delete("platform_admit")

        no_platform_key = fn opts ->
          if opts["credential_scope"] == "platform",
            do: flunk("an unchecked dispatch must not reach a platform key"),
            else: {:ok, opts}
        end

        # Nothing of the tenant serves: the dispatch ends without a provider call.
        assert {:error, error} = AccountPool.dispatch(unchecked, no_platform_key)
        refute error["funding"]["scope"] == "platform"

        # The tenant's own subscription stays a candidate, funded by the tenant.
        subscription(tenant, "codex")
        assert {:ok, opts} = AccountPool.dispatch(unchecked, no_platform_key)
        assert opts["funding"] == %{"scope" => "tenant", "billing" => billing}
      end
    end

    test "resolve_config preserves prompt_cache_ttl across platform_only, catalog, and account_pool clauses",
         %{tenant: tenant} do
      {:ok, platform_only} =
        AccountPool.resolve_config(
          %{
            "catalog_model" => "claude-sonnet-5-5",
            "platform_only" => true,
            "prompt_cache_ttl" => "5m"
          },
          tenant
        )

      assert platform_only["prompt_cache_ttl"] == "5m"

      {:ok, catalog} =
        AccountPool.resolve_config(
          %{
            "catalog_model" => "claude-sonnet-5-5",
            "allow_paid" => false,
            "prompt_cache_ttl" => "5m"
          },
          tenant
        )

      assert catalog["prompt_cache_ttl"] == "5m"

      {:ok, pool} =
        AccountPool.resolve_config(
          %{
            "account_pool" => "claude",
            "model" => "claude-sonnet-5-5",
            "prompt_cache_ttl" => "5m"
          },
          tenant
        )

      assert pool["prompt_cache_ttl"] == "5m"
    end

    test "platform_record_only admits only platform-scoped direct routes and record platform Router keys without tenant fallback",
         %{tenant: tenant} do
      subscription(tenant, "codex")
      {:ok, _} = key(tenant, "openai", "sk-proj-0123456789abcdef")

      direct_platform = %{
        "model" => "gpt-5.6-sol",
        "base_url" => "https://platform.example.test/v1",
        "credential_scope" => "platform",
        "platform_record_only" => true
      }

      direct_tenant = %{
        "model" => "gpt-5.6-sol",
        "base_url" => "https://byok.example.test/v1",
        "credential_scope" => "tenant",
        "platform_record_only" => true
      }

      direct_missing_scope = %{
        "model" => "gpt-5.6-sol",
        "base_url" => "https://unknown.example.test/v1",
        "platform_record_only" => true
      }

      tenant_catalog = Map.put(route(tenant, "gpt-5.6-sol", true), "platform_record_only", true)

      {:ok, resolved_pool} =
        AccountPool.resolve_config(%{"account_pool" => "codex", "model" => "gpt-5.6-sol"}, tenant)

      assert AccountPool.owns_route?(resolved_pool)

      tenant_pool =
        Map.merge(resolved_pool, %{
          "credential_scope" => "platform",
          "platform_record_only" => true
        })

      assert AccountPool.platform_record_route_allowed?(direct_platform)
      refute AccountPool.platform_record_route_allowed?(direct_tenant)
      refute AccountPool.platform_record_route_allowed?(direct_missing_scope)
      refute AccountPool.platform_record_route_allowed?(tenant_catalog)
      refute AccountPool.platform_record_route_allowed?(tenant_pool)
      refute AccountPool.platform_record_route_allowed?(nil)

      # Direct platform route executes and strips platform_record_only before calling transport.
      assert {:ok, forwarded} = AccountPool.dispatch(direct_platform, &{:ok, &1})
      refute Map.has_key?(forwarded, "platform_record_only")
      refute Map.has_key?(forwarded, :platform_record_only)

      never_call = fn _ -> flunk("ineligible route must never dispatch") end

      for blocked <- [direct_tenant, direct_missing_scope, tenant_catalog, tenant_pool] do
        assert {:error,
                %{
                  "error_class" => "billing_unavailable",
                  "reason" => "non_platform_route",
                  "retryable" => false
                }} = AccountPool.dispatch(blocked, never_call)
      end

      # Conflicting duplicate atom/string route-control keys fail closed.
      conflicting = [
        {:platform, true},
        {"platform", false},
        {"platform_record_only", true},
        {"catalog_tenant", tenant},
        {"catalog_model", "gpt-5.6-sol"},
        {"base_url", "catalog://"},
        {"allow_paid", true}
      ]

      refute AccountPool.platform_record_route_allowed?(conflicting)

      assert {:error,
              %{
                "error_class" => "billing_unavailable",
                "reason" => "non_platform_route",
                "retryable" => false
              }} = AccountPool.dispatch(conflicting, never_call)

      marked = Map.put(marked_route(tenant, "gpt-5.6-sol", true), "platform_record_only", true)
      assert AccountPool.platform_record_route_allowed?(marked)

      # Missing PlatformRouter record -> platform_record_unavailable (no tenant fallback).
      assert {:error,
              %{
                "error_class" => "billing_unavailable",
                "reason" => "platform_record_unavailable",
                "retryable" => false
              }} = AccountPool.dispatch(marked, never_call)

      # Deduct PlatformRouter -> platform_deduct_route even when platform_admit would allow it.
      assert {:ok, _} =
               PlatformRouter.put(tenant, %{
                 "model" => "gpt-5.6-sol",
                 "billing" => "deduct",
                 "allow_paid" => true
               })

      assert {:error,
              %{
                "error_class" => "billing_unavailable",
                "reason" => "platform_deduct_route",
                "retryable" => false
              }} =
               AccountPool.dispatch(
                 Map.put(marked, "platform_admit", fn -> :ok end),
                 never_call
               )

      # Record PlatformRouter -> uses platform key only (never appends tenant fallback).
      assert {:ok, _} =
               PlatformRouter.put(tenant, %{
                 "model" => "gpt-5.6-sol",
                 "billing" => "record",
                 "allow_paid" => true
               })

      assert {:ok, opts} = AccountPool.dispatch(marked, &{:ok, &1})
      assert opts["credential_scope"] == "platform"
      assert opts["funding"] == %{"scope" => "platform", "billing" => "record"}
      refute Map.has_key?(opts, "platform_record_only")

      # Missing platform_admit on record fails closed (no tenant fallback).
      assert {:error,
              %{
                "error_class" => "billing_unavailable",
                "reason" => "platform_record_unavailable",
                "retryable" => false
              }} = AccountPool.dispatch(Map.delete(marked, "platform_admit"), never_call)

      # Refusing platform_admit on record stops with the policy refusal (no tenant fallback).
      assert {:error,
              %{
                "error_class" => "billing_unavailable",
                "reason" => "model_not_in_plan",
                "retryable" => false
              }} =
               AccountPool.dispatch(
                 Map.put(marked, "platform_admit", fn "record" ->
                   {:error, %{reason: "model_not_in_plan"}}
                 end),
                 never_call
               )

      # When the platform key fails before output, dispatch must not fall back to tenant routes.
      attempts = :counters.new(1, [])

      assert {:error, %{"status" => 502}} =
               AccountPool.dispatch(marked, fn attempt_opts ->
                 :counters.add(attempts, 1, 1)
                 assert attempt_opts["credential_scope"] == "platform"
                 {:error, %{"status" => 502}}
               end)

      assert :counters.get(attempts, 1) == 1

      # When no platform keys remain, returns platform_record_unavailable (never tenant fallback).
      Store.query("DELETE FROM subscription_accounts WHERE tenant_id=$1", [
        AccountPool.platform_tenant()
      ])

      assert {:error,
              %{
                "error_class" => "billing_unavailable",
                "reason" => "platform_record_unavailable",
                "retryable" => false
              }} = AccountPool.dispatch(marked, never_call)
    end
  end

  test "pinning an API key is choosing to pay for it", %{tenant: tenant} do
    {:ok, openai} = key(tenant, "openai", "sk-proj-0123456789abcdef")
    subscription = subscription(tenant, "codex")

    {:ok, pinned} = choose(tenant, "gpt-5.6-sol", nil, false, openai["id"])
    assert pinned["allow_paid"] == true

    {:ok, plan} = choose(tenant, "gpt-5.6-sol", nil, false, subscription["id"])
    assert plan["allow_paid"] == false
  end

  defp platform_provider(request) do
    if is_function(request.into, 2) do
      chunk =
        "data: " <>
          Jason.encode!(%{"choices" => [%{"index" => 0, "delta" => %{"content" => "hi"}}]}) <>
          "\n\ndata: [DONE]\n\n"

      response =
        Req.Response.new(
          status: 200,
          body: "",
          headers: %{"content-type" => ["text/event-stream"]}
        )

      {_, acc} = request.into.({:data, chunk}, {request, response})
      acc
    else
      body = %{
        "id" => "resp-platform",
        "object" => "chat.completion",
        "choices" => [
          %{
            "index" => 0,
            "message" => %{"role" => "assistant", "content" => "hi"},
            "finish_reason" => "stop"
          }
        ],
        "usage" => %{"prompt_tokens" => 2, "completion_tokens" => 1, "total_tokens" => 3}
      }

      {request, Req.Response.new(status: 200, body: body)}
    end
  end

  defp key(tenant, source, api_key, extra \\ %{}) do
    AccountPool.create(
      tenant,
      Map.merge(
        %{"credential_kind" => "provider_api_key", "source" => source, "api_key" => api_key},
        extra
      )
    )
  end

  defp set(profile, attrs) do
    tenant = AccountPool.platform_tenant()
    AccountPool.update(tenant, profile["id"], Map.put(attrs, "version", profile["version"]))
  end

  defp stored(profile) do
    {:ok, record} = Store.get(AccountPool.platform_tenant(), profile["id"])
    {:ok, Store.public(record)}
  end

  defp route(tenant, model, allow_paid) do
    {:ok, route} =
      AccountPool.resolve_config(
        %{
          "catalog_model" => model,
          "allow_paid" => allow_paid,
          "reasoning_effort" => "high",
          "credential_scope" => "tenant"
        },
        tenant
      )

    route
  end

  # The route of a Router holding the platform Router's marked choice.
  defp marked_route(tenant, model, allow_paid \\ false) do
    choice = %{"kind" => "catalog", "model" => model, "platform" => true}
    choice = if allow_paid, do: Map.put(choice, "allow_paid", true), else: choice
    {:ok, record} = ModelChoice.record(choice, tenant)
    assert record["provider_config"]["platform"] == true
    assert {:ok, %{} = route} = ModelChoice.llm_config(record)
    assert route["catalog_model"] == model
    # The check every dispatching entry sets (`LLMMetering.platform_admit_fun/1`), admitting.
    Map.put(route, "platform_admit", fn _billing -> :ok end)
  end

  # A ready subscription account: prepared credentials that do not expire soon,
  # so dispatch opens them without asking the worker to refresh.
  defp subscription(tenant, provider, extra \\ %{}) do
    id = Store.id()
    {:ok, cipher} = Store.seal(tenant, id, %{"access_token" => "subscription-token"})

    {:ok, record} =
      Store.create(
        tenant,
        Map.merge(
          %{
            "id" => id,
            "credential" => "subscription",
            "source" => provider,
            "email" => "member@example.com",
            "disabled" => false,
            "status" => "ok",
            "credentials" => cipher,
            "prepared" => true,
            "expires_at" => DateTime.to_iso8601(DateTime.add(SystemsClock.utc_now(), 3600))
          },
          extra
        )
      )

    record
  end

  defp choose(tenant, model, effort, allow_paid, profile_id \\ nil) do
    %{
      "kind" => "catalog",
      "model" => model,
      "reasoning_effort" => effort,
      "allow_paid" => allow_paid,
      "profile_id" => profile_id
    }
    |> Map.reject(fn {_key, value} -> is_nil(value) end)
    |> ModelChoice.choose(tenant)
  end
end
