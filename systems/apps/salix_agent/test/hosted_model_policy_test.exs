defmodule SalixAgent.HostedModelPolicyTest do
  @moduledoc "Model choice under a billing account's hosted model allowance."
  use SystemsClock.Case, async: false

  alias SalixAgent.{
    AccountPool,
    AgentModel,
    HostedModelPolicy,
    PlatformRouter,
    SubscriptionStore,
    VoiceCuaModel
  }

  alias SalixStore.S3

  @restricted "ba_restricted"
  @dsf %{
    "mode" => "allowlist",
    "models" => [
      "deepseek-flash",
      "deepseek-v4.1-flash-1214",
      "deepseek-v4-1-flash-1017",
      "deepseek-v4.1-flash"
    ],
    "families" => [],
    "default_model" => "deepseek-flash"
  }

  defmodule Policies do
    @moduledoc false
    @behaviour SalixAgent.HostedModelPolicy

    @impl true
    def policy(account_id) do
      case SystemsRuntime.get_env(:salix_agent, :hosted_model_test_policies, %{})[account_id] do
        nil -> {:ok, %{"mode" => "unrestricted"}}
        :unavailable -> {:error, :hosted_model_policy_unavailable}
        policy -> {:ok, policy}
      end
    end
  end

  defmodule Groups do
    @moduledoc false
    def list(_tenant_id), do: {:ok, []}

    def get(group_id, _tenant_id) do
      case SystemsRuntime.get_env(:salix_agent, :hosted_model_test_groups, %{})[group_id] do
        nil ->
          {:error, :not_found}

        account ->
          {:ok, %{"group_id" => group_id, "billing_owner" => %{"billing_account_id" => account}}}
      end
    end
  end

  # The Comma composition's filter, reduced to the allowance.
  defmodule HostedPorts do
    @moduledoc false
    @behaviour SalixAgent.AgentManagement.Ports

    def project_id(_), do: {:error, :target_not_found}

    def internal_worker(_s, m, c),
      do: SalixAgent.AgentManagement.Ports.default_internal_worker(m, c)

    def user_context(_), do: {:ok, SalixAgent.AgentManagement.Ports.no_user_context()}
    def session_model(s, c), do: SalixAgent.AgentManagement.Ports.default_session_model(s, c)
    def task_worker(s), do: SalixAgent.TaskAgent.ensure(s)

    def model_filter(scope) do
      with {:ok, policy} <- HostedModelPolicy.for_scope(scope),
           do: {:ok, HostedModelPolicy.model_filter(policy)}
    end

    def govern_model(scope, choice, context) do
      with {:ok, policy} <- HostedModelPolicy.for_scope(scope),
           do: HostedModelPolicy.govern(policy, choice, role: context[:role])
    end
  end

  setup do
    if SystemsRuntime.Proc.whereis(S3.Fake), do: S3.Fake.reset(), else: start_supervised!(S3.Fake)

    restore =
      for key <- [
            :hosted_model_policy_mod,
            :hosted_model_test_policies,
            :hosted_model_test_groups,
            :group_context_mod,
            :agent_management_ports
          ],
          do: {key, SystemsRuntime.fetch_env(:salix_agent, key)}

    platform = AccountPool.platform_tenant()

    agent =
      SalixAgent.TestSupport.create_control_agent!(SalixAgent.TestSupport.new_agent_id(), %{
        role: "worker"
      })

    tenant = agent["tenant_id"]
    clear_accounts(platform)
    clear_accounts(tenant)

    SystemsRuntime.put_env(:salix_agent, :hosted_model_policy_mod, Policies)
    SystemsRuntime.put_env(:salix_agent, :group_context_mod, Groups)
    SystemsRuntime.put_env(:salix_agent, :hosted_model_test_policies, %{@restricted => @dsf})

    SystemsRuntime.put_env(:salix_agent, :hosted_model_test_groups, %{
      agent["group_id"] => @restricted
    })

    on_exit(fn ->
      SalixAgent.TestSupport.stop_all_agents()
      clear_accounts(platform)
      clear_accounts(tenant)
      PlatformRouter.delete(tenant)

      for {key, value} <- restore do
        case value do
          {:ok, v} -> SystemsRuntime.put_env(:salix_agent, key, v)
          :error -> SystemsRuntime.delete_env(:salix_agent, key)
        end
      end
    end)

    {:ok, _} = add_api_key(platform, "deepseek", "sk-platform-deepseek-0123456789")
    {:ok, _} = add_api_key(platform, "openai", "sk-platform-openai-0123456789")

    {:ok,
     agent: agent,
     platform: platform,
     tenant: tenant,
     scope: %{tenant_id: tenant, group_id: agent["group_id"]}}
  end

  describe "govern/3" do
    test "a restricted account's platform choices run the default model; its own Profiles stay" do
      {:ok, policy} = HostedModelPolicy.for_account(@restricted)
      dsf_worker = %{"kind" => "platform", "tier" => "worker", "model" => "deepseek-flash"}

      # A follower of "Comma" whose tier names a model outside the allowance.
      SalixAgent.TestSupport.configure_platform_models!("gpt-test")
      assert {:ok, ^dsf_worker} = HostedModelPolicy.govern(policy, nil, role: "worker")

      assert {:ok, %{"tier" => "router", "model" => "deepseek-flash"}} =
               HostedModelPolicy.govern(policy, %{"kind" => "platform", "tier" => "router"},
                 role: "router"
               )

      # A legacy Session choice of a platform model, kept from before the plan.
      assert {:ok, %{"model" => "deepseek-flash", "reasoning_effort" => "high"}} =
               HostedModelPolicy.govern(
                 policy,
                 %{
                   "kind" => "platform",
                   "tier" => "worker",
                   "model" => "gpt-6.1-sol",
                   "reasoning_effort" => "high"
                 },
                 role: "worker"
               )

      # The platform Router mark is a platform choice too.
      assert {:ok, ^dsf_worker} =
               HostedModelPolicy.govern(
                 policy,
                 %{"kind" => "catalog", "model" => "gpt-6.1-sol", "platform" => true},
                 role: "worker"
               )

      # An allowed platform model stays.
      assert {:ok, ^dsf_worker} = HostedModelPolicy.govern(policy, dsf_worker, role: "worker")

      # BYOK / BYOA / BYOS: the Tenant's own Profiles and a station runtime are not limited.
      byo = %{"kind" => "catalog", "model" => "gpt-6.1-sol", "allow_paid" => true}
      runtime = %{"kind" => "runtime", "provider" => "codex", "model" => "gpt-6.1-sol"}
      assert {:ok, ^byo} = HostedModelPolicy.govern(policy, byo, role: "worker")
      assert {:ok, ^runtime} = HostedModelPolicy.govern(policy, runtime, role: "worker")

      # A Team Workspace's catalog choice runs on platform keys.
      assert {:ok, ^dsf_worker} =
               HostedModelPolicy.govern(policy, byo, role: "worker", platform_catalog: true)
    end

    test "an unrestricted account keeps every choice, and nothing serves is an error" do
      choice = %{"kind" => "platform", "tier" => "worker", "model" => "gpt-6.1-sol"}

      assert {:ok, ^choice} =
               HostedModelPolicy.govern(HostedModelPolicy.unrestricted(), choice, role: "worker")

      clear_accounts(AccountPool.platform_tenant())
      {:ok, policy} = HostedModelPolicy.for_account(@restricted)

      assert {:error, :hosted_model_unavailable} =
               HostedModelPolicy.govern(policy, choice, role: "worker")
    end

    test "an unreadable allowance is an error, not an unrestricted policy" do
      SystemsRuntime.put_env(:salix_agent, :hosted_model_test_policies, %{
        @restricted => :unavailable
      })

      assert {:error, :hosted_model_policy_unavailable} =
               HostedModelPolicy.for_account(@restricted)
    end
  end

  test "the Agent's execution choice and media follow the allowance", %{
    agent: agent,
    tenant: tenant
  } do
    SystemsRuntime.put_env(:salix_agent, :agent_management_ports, HostedPorts)
    SalixAgent.TestSupport.configure_platform_models!("gpt-test")

    assert {:ok, %{"kind" => "platform", "model" => "deepseek-flash"}, :org_policy} =
             AgentModel.execution_choice(agent)

    assert {:ok, %{"kind" => "platform", "model" => "deepseek-flash"}} =
             AgentModel.session_choice(
               %{"kind" => "platform", "tier" => "worker", "model" => "gpt-6.1-sol"},
               agent
             )

    image = %{
      "provider" => "openai",
      "model" => "gpt-image-2",
      "provider_config" => %{"base_url" => "https://images.example.test/v1"}
    }

    video = %{
      "provider" => "openai",
      "model" => "gpt-6.1-terra",
      "provider_config" => %{"base_url" => "https://videos.example.test/v1"}
    }

    analyze = %{"endpoint" => "https://api.openai.com/v1", "model" => "gpt-6.1-terra"}
    vision = %{"endpoint" => "https://api.openai.com/v1", "model" => "gpt-6.1-terra"}

    quick_edit = %{
      "provider" => "gemini",
      "model" => "nano-banana-2.1",
      "provider_config" => %{"base_url" => "https://gemini.example.test/v1beta"}
    }

    assert {:ok, _} =
             SalixAgent.MediaSettings.put(%{
               "image_config" => image,
               "image_ops_config" => %{"quick_edit" => quick_edit},
               "video_config" => video,
               "analyze_config" => analyze,
               "vision_describer_config" => vision
             })

    assert {:ok, media} = AgentModel.resolve_media_for_agent(agent["agent_id"])
    assert media["analyze_config"] == %{}
    assert media["vision_describer_config"] == %{}
    assert media["image_config"] == %{}
    assert media["image_ops_config"] == %{}
    assert media["video_config"] == %{}

    # Reading an image or `vision_query` resolves no platform describer: nothing reaches it.
    refute SalixAgent.MediaResolver.generation_configured?(media["vision_describer_config"])

    # An unrestricted account keeps the platform's analyze and image models.
    SystemsRuntime.put_env(:salix_agent, :hosted_model_test_policies, %{})
    assert {:ok, media} = AgentModel.resolve_media_for_agent(agent["agent_id"])
    assert media["image_config"] == image
    assert media["image_ops_config"] == %{"quick_edit" => quick_edit}
    assert media["analyze_config"]["model"] == "gpt-6.1-terra"
    assert media["vision_describer_config"]["model"] == "gpt-6.1-terra"

    # An allowance also passes through the generation routes it lists.
    SystemsRuntime.put_env(:salix_agent, :hosted_model_test_policies, %{
      @restricted => %{@dsf | "models" => ["gpt-6.1-terra" | @dsf["models"]]}
    })

    assert {:ok, media} = AgentModel.resolve_media_for_agent(agent["agent_id"])
    assert media["vision_describer_config"]["model"] == "gpt-6.1-terra"
    assert media["image_config"] == %{}
    assert media["image_ops_config"] == %{}
    assert media["video_config"] == video

    tenant_video =
      video |> Map.put("credential_scope", "tenant") |> Map.put("model", "private-video")

    tenant_image = Map.put(image, "credential_scope", "tenant")

    assert {:ok, _} =
             SalixAgent.MediaSettings.put(%{
               "image_config" => tenant_image,
               "video_config" => tenant_video
             })

    assert {:ok, media} = AgentModel.resolve_media_for_agent(agent["agent_id"])
    assert media["image_config"] == tenant_image
    assert media["video_config"] == tenant_video

    # A tenant served by its own Codex subscription never switches to platform image_ops_config.
    SystemsRuntime.put_env(:salix_agent, :hosted_model_test_policies, %{})
    add_codex_subscription(tenant)

    {:ok, codex_choice} =
      SalixAgent.ModelChoice.choose(%{"kind" => "catalog", "model" => "gpt-6.1-terra"}, tenant)

    assert {:ok, codex_media} = SalixAgent.ModelChoice.media(codex_choice, tenant)
    assert codex_media["image_config"]["credential_scope"] == "tenant"
    assert codex_media["image_ops_config"] == %{}
  end

  test "the Router filter drops platform models outside the allowance; QCC terra falls back",
       %{scope: scope, tenant: tenant} do
    SystemsRuntime.put_env(:salix_agent, :agent_management_ports, HostedPorts)
    {:ok, policy} = HostedModelPolicy.for_scope(scope)
    filter = HostedModelPolicy.model_filter(policy)

    models = [
      %{"id" => "gpt-6.1-terra", "served_by" => "platform"},
      %{"id" => "deepseek-flash", "served_by" => "platform"},
      %{"id" => "gpt-6.1-sol", "served_by" => "subscription"}
    ]

    assert Enum.map(filter.(models), & &1["id"]) == ["deepseek-flash", "gpt-6.1-sol"]

    # The platform serves terra, but not to this account: no platform terra.
    assert VoiceCuaModel.resolve_choice(scope, "worker") == nil

    refute VoiceCuaModel.platform_router_override_allowed?(%{
             "tenant_id" => tenant,
             "group_id" => scope.group_id
           })

    # Its own Codex subscription still serves terra.
    add_codex_subscription(tenant)

    assert %{"kind" => "catalog", "model" => "gpt-6.1-terra"} =
             VoiceCuaModel.resolve_choice(scope, "worker")
  end

  test "a platform model's dispatch is metered by the route the admin console prices" do
    platform = AccountPool.platform_tenant()

    {:ok, _} =
      add_api_key(platform, "openrouter", "sk-or-platform-0123456789")

    {:ok, routes} = AccountPool.platform_routes("deepseek-flash")
    assert length(routes) == 2

    # The key that serves first, as dispatch picks it.
    {:ok, record} =
      SalixAgent.ModelChoice.record(
        %{"kind" => "platform", "tier" => "worker", "model" => "deepseek-flash"},
        nil
      )

    {:ok, llm} = SalixAgent.ModelChoice.llm_config(record)
    {:ok, key, _request, _protocol} = AccountPool.platform_key("deepseek-flash")
    route = Enum.find(routes, &(&1["key_id"] == key["id"]))

    # The fact metering prices: `provider` and the request model, as
    # `BillingCore.LLMMetering` normalizes them.
    assert route["provider"] == SalixAgent.LLMProvider.provider(llm)

    assert route["sku"] ==
             llm
             |> Map.new(fn {k, v} -> {to_string(k), v} end)
             |> Map.fetch!("model")
             |> String.downcase()
  end

  test "a restricted account is not lent the platform station runtime" do
    {:ok, policy} = HostedModelPolicy.for_account(@restricted)
    refute HostedModelPolicy.station_tier_allowed?(policy)
    refute SalixAgent.Sandboxes.platform_lent?(@restricted)
    assert SalixAgent.Sandboxes.platform_lent?("ba_unrestricted")
    assert SalixAgent.Sandboxes.platform_lent?(nil)
  end

  describe "a platform Router's mixed route" do
    setup %{tenant: tenant} do
      {:ok, _} = add_api_key(tenant, "openai", "sk-tenant-openai-0123456789")
      :ok
    end

    for billing <- ["record", "deduct"] do
      test "a refused #{billing} check drops only the platform candidates", %{tenant: tenant} do
        billing = unquote(billing)

        {:ok, _} =
          PlatformRouter.put(tenant, %{
            "model" => "gpt-6.1-terra",
            "billing" => billing,
            "allow_paid" => true
          })

        {:ok, llm} = SalixAgent.ModelChoice.resolve_llm(PlatformRouter.choice(tenant), tenant)
        assert AccountPool.platform_route?(llm)

        # The check refuses this route's billing only.
        refused = fn
          ^billing -> {:error, %{reason: "model_not_in_plan"}}
          _other -> :ok
        end

        gate = "platform_admit"
        test = self()

        assert {:ok, meta} =
                 llm
                 |> Map.put(gate, refused)
                 |> AccountPool.dispatch(fn opts ->
                   send(test, {:served, opts["credential_scope"]})
                   {:ok, %{}}
                 end)

        assert_received {:served, "tenant"}
        refute_received {:served, "platform"}
        refute match?(%{"funding" => %{"scope" => "platform"}}, meta)

        # An admitted check lets the platform key serve first.
        assert {:ok, %{"funding" => %{"scope" => "platform", "billing" => ^billing}}} =
                 llm
                 |> Map.put(gate, fn _billing -> :ok end)
                 |> AccountPool.dispatch(fn _opts -> {:ok, %{}} end)
      end
    end
  end

  defmodule RefusingMetering do
    @moduledoc false
    @behaviour SalixAgent.LLMMetering

    @impl true
    def before_llm_call(fact) do
      send(
        SystemsRuntime.get_env(:salix_agent, :hosted_model_test_pid),
        {:fee_check, fact[:settlement]}
      )

      {:error, {:billing_unavailable, %{reason: "model_not_in_plan"}}}
    end

    @impl true
    def after_llm_call(_fact), do: :ok

    @impl true
    def admit_model(fact) do
      send(
        SystemsRuntime.get_env(:salix_agent, :hosted_model_test_pid),
        {:model_check, fact[:settlement]}
      )

      {:error, {:billing_unavailable, %{reason: "model_not_in_plan"}}}
    end
  end

  test "a revoked model on a platform Router: the metering checks keep platform keys out, BYO serves",
       %{tenant: tenant} do
    {:ok, _} = add_api_key(tenant, "openai", "sk-tenant-openai-0123456789")

    for key <- [:llm_metering_mod, :hosted_model_test_pid] do
      previous = SystemsRuntime.fetch_env(:salix_agent, key)

      on_exit(fn ->
        case previous do
          {:ok, v} -> SystemsRuntime.put_env(:salix_agent, key, v)
          :error -> SystemsRuntime.delete_env(:salix_agent, key)
        end
      end)
    end

    SystemsRuntime.put_env(:salix_agent, :llm_metering_mod, RefusingMetering)
    SystemsRuntime.put_env(:salix_agent, :hosted_model_test_pid, self())

    for billing <- ["record", "deduct"] do
      {:ok, _} =
        PlatformRouter.put(tenant, %{
          "model" => "gpt-6.1-terra",
          "billing" => billing,
          "allow_paid" => true
        })

      {:ok, llm} = SalixAgent.ModelChoice.resolve_llm(PlatformRouter.choice(tenant), tenant)
      fact = %{billing_account_id: @restricted, request_id: "req-#{billing}"}
      test = self()

      assert {:ok, _meta} =
               llm
               |> Map.put("platform_admit", SalixAgent.LLMMetering.platform_admit_fun(fact))
               |> AccountPool.dispatch(fn opts ->
                 send(test, {:served, opts["credential_scope"]})
                 {:ok, %{}}
               end)

      # `record` asks the allowance alone; `deduct` the fee check, which asks it too.
      if billing == "record",
        do: assert_received({:model_check, "record"}),
        else: assert_received({:fee_check, "deduct"})

      refute_received {:fee_check, "record"}
      assert_received {:served, "tenant"}
      refute_received {:served, "platform"}
    end
  end

  defmodule RecordRefusingMetering do
    @moduledoc false
    @behaviour SalixAgent.LLMMetering

    @impl true
    def before_llm_call(_fact), do: :ok

    @impl true
    def after_llm_call(_fact), do: :ok

    @impl true
    def admit_model(_fact), do: {:error, {:billing_unavailable, %{reason: "model_not_in_plan"}}}
  end

  test "a real entry checks a chosen, then revoked, record route: no platform call, BYO serves",
       %{tenant: tenant} do
    platform = AccountPool.platform_tenant()
    # One platform key, so the one that serves is known.
    clear_accounts(platform)
    {:ok, _} = add_api_key(platform, "openrouter", "sk-or-v1-platform-hosted-0000")
    {:ok, _} = add_api_key(tenant, "openrouter", "sk-or-v1-tenant-hosted-0000")

    for {app, key} <- [{:salix_agent, :llm_metering_mod}, {:req, :default_options}] do
      previous = SystemsRuntime.fetch_env(app, key)

      on_exit(fn ->
        case previous do
          {:ok, v} -> SystemsRuntime.put_env(app, key, v)
          :error -> SystemsRuntime.delete_env(app, key)
        end
      end)
    end

    test = self()

    Req.default_options(
      adapter: fn request ->
        send(test, {:authorization, Req.Request.get_header(request, "authorization")})

        {request,
         Req.Response.new(
           status: 200,
           body: %{
             "id" => "resp",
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
         )}
      end,
      retry: false
    )

    # Chosen while the model was in the plan: the route carries no check of its own.
    {:ok, _} =
      PlatformRouter.put(tenant, %{
        "model" => "gpt-5.6-sol",
        "billing" => "record",
        "allow_paid" => true
      })

    {:ok, route} = SalixAgent.ModelChoice.resolve_llm(PlatformRouter.choice(tenant), tenant)
    refute Map.has_key?(route, "platform_admit")
    req = %{messages: [%{"role" => "user", "content" => "hi"}]}
    fact = %{billing_account_id: @restricted, request_id: "req-entry"}

    # Allowed now: the platform key serves.
    assert {:ok, _resp, %{"funding" => %{"scope" => "platform"}}} =
             SalixLlm.SiteProxy.complete_served(route, req,
               platform_admit: SalixAgent.LLMMetering.platform_admit_fun(fact)
             )

    assert_received {:authorization, ["Bearer sk-or-v1-platform-hosted-0000"]}

    # Revoked: the same entry sends nothing to a platform key; the Tenant's key serves.
    SystemsRuntime.put_env(:salix_agent, :llm_metering_mod, RecordRefusingMetering)

    assert {:ok, _resp, meta} =
             SalixLlm.SiteProxy.complete_served(route, req,
               platform_admit: SalixAgent.LLMMetering.platform_admit_fun(fact)
             )

    refute meta["funding"]["scope"] == "platform"
    assert_received {:authorization, ["Bearer sk-or-v1-tenant-hosted-0000"]}
    refute_received {:authorization, ["Bearer sk-or-v1-platform-hosted-0000"]}
  end

  defp clear_accounts(tenant_id) do
    SubscriptionStore.query("DELETE FROM subscription_accounts WHERE tenant_id=$1", [tenant_id])
  end

  defp add_api_key(tenant, source, api_key) do
    AccountPool.create(tenant, %{
      "credential_kind" => "provider_api_key",
      "source" => source,
      "api_key" => api_key
    })
  end

  defp add_codex_subscription(tenant) do
    id = SubscriptionStore.id()
    {:ok, cipher} = SubscriptionStore.seal(tenant, id, %{"access_token" => "sub-token"})

    {:ok, record} =
      SubscriptionStore.create(tenant, %{
        "id" => id,
        "credential" => "subscription",
        "source" => "codex",
        "email" => "lin@example.com",
        "disabled" => false,
        "status" => "ok",
        "credentials" => cipher,
        "prepared" => true,
        "expires_at" => DateTime.to_iso8601(DateTime.add(SystemsClock.utc_now(), 3600))
      })

    record
  end
end
