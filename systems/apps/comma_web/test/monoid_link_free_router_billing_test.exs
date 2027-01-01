defmodule CommaWeb.MonoidLinkFreeRouterBillingTest do
  use SystemsClock.Case, async: false

  alias Comma.{Accounts, Billing.HostedModels, Billing.RouterModels, Data.Workspace, Repo}
  alias CommaWeb.MonoidLink.Agent
  alias CommaWeb.MonoidLinkEndpoints
  alias SalixStore.Ids

  @valid_invite "mlk3_billing_test_invite_token_value_123456"

  defmodule StubLLM do
    @behaviour SalixAgent.LLM

    @impl true
    def complete(_messages, _tools), do: {:final, "Hello from room bot"}

    @impl true
    def complete_stream(_messages, _tools, _on_delta, _llm_opts) do
      {:final, "Hello from room bot",
       %{"usage" => %{"prompt_tokens" => 10, "completion_tokens" => 5}}}
    end
  end

  defmodule RecordingMetering do
    @behaviour SalixAgent.LLMMetering

    @impl true
    def before_llm_call(fact) do
      result = BillingCore.LLMMetering.before_llm_call(fact)

      if pid = SystemsRuntime.get_env(:comma_web, :mlk_billing_test_pid) do
        SystemsRuntime.Proc.send(pid, {:before_llm_call, fact, result})
      end

      result
    end

    @impl true
    def after_llm_call(fact) do
      if pid = SystemsRuntime.get_env(:comma_web, :mlk_billing_test_pid) do
        SystemsRuntime.Proc.send(pid, {:after_llm_call, fact})
      end

      :ok
    end

    @impl true
    def admit_model(fact), do: BillingCore.LLMMetering.admit_model(fact)
  end

  defmodule StubCLI do
    @behaviour CommaWeb.MonoidLink.CLI

    @impl true
    def join(_server, _home, _invite, _name, _opts), do: {:ok, %{"room_number" => "dfrtz8"}}

    @impl true
    def open_wait(_server, _home, _room, _opts),
      do: {:ok, {:mock_wait, SystemsRuntime.Proc.make_ref()}}

    @impl true
    def close_wait(_handle), do: :ok

    @impl true
    def send_message(_server, _home, _room, text, opts) do
      if pid = opts[:test_pid], do: SystemsRuntime.Proc.send(pid, {:cli_send, text})
      {:ok, %{"sent" => true}}
    end

    @impl true
    def history(_server, _home, _room, _limit, _opts), do: {:ok, %{"messages" => []}}

    @impl true
    def status(_server, _home, _room, _opts), do: {:ok, %{"computers" => []}}

    @impl true
    def meeting_ticket(_server, _home, _room, _opts), do: {:error, :no_active_meeting}

    @impl true
    def leave(_server, _home, _room, _opts), do: :ok

    @impl true
    def computer(_server, _home, _room, _ref, _spec, _opts), do: {:ok, %{"ok" => true}}
  end

  setup do
    unless SystemsRuntime.Proc.whereis(BillingCore.Repo), do: start_supervised!(BillingCore.Repo)
    Ecto.Adapters.SQL.Sandbox.mode(BillingCore.Repo, :manual)

    comma_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Comma.Repo, shared: true)
    billing_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(BillingCore.Repo, shared: true)

    prev_llm = SystemsRuntime.get_env(:salix_agent, :llm)
    prev_metering = SystemsRuntime.get_env(:salix_agent, :llm_metering_mod)
    prev_policy = SystemsRuntime.get_env(:billing_core, :llm_billing_policy)
    prev_pid = SystemsRuntime.get_env(:comma_web, :mlk_billing_test_pid)
    {:ok, prev_router_policy} = RouterModels.get()

    SystemsRuntime.put_env(:salix_agent, :llm, StubLLM)
    SystemsRuntime.put_env(:salix_agent, :llm_metering_mod, RecordingMetering)
    SystemsRuntime.put_env(:billing_core, :llm_billing_policy, HostedModels)
    SystemsRuntime.put_env(:comma_web, :mlk_billing_test_pid, self())

    on_exit(fn ->
      restore_env(:salix_agent, :llm, prev_llm)
      restore_env(:salix_agent, :llm_metering_mod, prev_metering)
      restore_env(:billing_core, :llm_billing_policy, prev_policy)
      restore_env(:comma_web, :mlk_billing_test_pid, prev_pid)

      Repo.query!(
        "UPDATE comma_billing_policy SET models = $1, revision = $2 WHERE id = 1",
        [prev_router_policy.models, prev_router_policy.revision]
      )

      Ecto.Adapters.SQL.Sandbox.stop_owner(billing_owner)

      if SystemsRuntime.Proc.whereis(BillingCore.Repo),
        do: Ecto.Adapters.SQL.Sandbox.mode(BillingCore.Repo, :auto)

      Ecto.Adapters.SQL.Sandbox.stop_owner(comma_owner)
    end)

    id = SystemsRuntime.Proc.unique_integer([:positive])
    {:ok, user} = Accounts.create_user(%{"email" => "mlk-free-#{id}@example.test"})
    workspace_id = "ws_mlk_free_#{id}"
    tenant_id = Ids.new_tenant_id()
    group_id = Ids.new_group_id(tenant_id)
    router_agent_id = Ids.new_agent_id(group_id)
    worker_agent_id = Ids.new_agent_id(group_id)
    account_id = "ba_mlk_free_#{id}"

    %Workspace{}
    |> Ecto.Changeset.change(%{
      id: workspace_id,
      name: "MonoidLink Billing Test",
      owner_user_id: user["id"],
      salix_tenant_id: tenant_id,
      salix_group_id: group_id,
      group_generation: "1",
      salix_router_agent_id: router_agent_id,
      salix_worker_agent_id: worker_agent_id,
      billing_owner_id: account_id,
      status: "active",
      kind: "standard"
    })
    |> Repo.insert!()

    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      """
      INSERT INTO billing_accounts (id, surface, product_owner_type, product_owner_id, status)
      VALUES ($1, 'comma', 'workspace', $2, 'active')
      """,
      [account_id, workspace_id]
    )

    Repo.query!(
      "UPDATE comma_billing_policy SET models = $1 WHERE id = 1",
      [[%{"provider" => "deepseek", "sku" => "deepseek-flash"}]]
    )

    workspace = %{
      "id" => workspace_id,
      "status" => "active",
      "salix_tenant_id" => tenant_id,
      "default_group_id" => group_id,
      "router_agent_id" => router_agent_id,
      "worker_agent_id" => worker_agent_id,
      "billing_account_id" => account_id
    }

    {:ok, user: user, workspace: workspace}
  end

  defp join_opts(workspace, llm_config) do
    [
      bootstrap: fn _uid ->
        {:ok, %{"status" => "ready", "workspace" => %{"id" => workspace["id"]}}}
      end,
      authorize_workspace: fn _user, _session, _ws_id -> {:ok, workspace} end,
      llm_resolver: fn _ws -> {:ok, llm_config} end,
      start_session: fn _attrs ->
        {:ok,
         %{
           "session_id" => "mlk_test_sess",
           "workspace_id" => workspace["id"],
           "agent_name" => "Comma",
           "room_number" => "dfrtz8",
           "status" => "joined"
         }}
      end
    ]
  end

  defp turn_ctx(user, workspace) do
    %{
      session_id: "mlk_sess_billing",
      user: user,
      workspace: workspace,
      server_url: "https://link.monoid.build",
      home_dir: System.tmp_dir!(),
      room_number: "dfrtz8",
      bot_name: "Comma",
      computer_offers: %{},
      cli_mod: StubCLI,
      billing_notice_sent?: false
    }
  end

  defp balance_credits(account_id) do
    [[bal]] =
      Ecto.Adapters.SQL.query!(
        BillingCore.Repo,
        "SELECT COALESCE(SUM(remaining_credits), 0)::bigint FROM credit_grants WHERE billing_account_id = $1",
        [account_id]
      ).rows

    bal
  end

  defp issue_signup_credits!(user, workspace, credits \\ 20_000_000) do
    {:ok, _grant} =
      BillingCore.Credits.issue_grant(%{
        repo: BillingCore.Repo,
        id: "grant_mlk_signup_#{user["id"]}",
        billing_account_id: workspace["billing_account_id"],
        idempotency_key: "comma:signup:mlk:#{user["id"]}",
        source_type: "comma_signup",
        source_id: user["id"],
        credits: credits,
        valid_from: SystemsClock.utc_now(),
        expires_at: nil,
        now: SystemsClock.utc_now(),
        metadata: %{"surface" => "comma", "reason" => "registration"}
      })

    :ok
  end

  test "free router model on zero-balance workspace admits join and run_turn with free_router_model exemption",
       %{user: user, workspace: workspace} do
    free_llm = %{"provider" => "deepseek", "model" => "deepseek-flash"}
    assert balance_credits(workspace["billing_account_id"]) == 0

    assert {:ok, %{"status" => "joined"}} =
             MonoidLinkEndpoints.join(
               user,
               %{},
               %{"invite" => @valid_invite},
               join_opts(workspace, free_llm)
             )

    assert {:ok, %{sent: true, leave_requested: false}} =
             Agent.run_turn(
               turn_ctx(user, workspace),
               [%{"speaker" => %{"who" => "owner", "yours" => true}, "text" => "hi"}],
               llm_resolver: fn _ws -> {:ok, free_llm} end,
               cli_opts: [test_pid: self()]
             )

    assert_received {:before_llm_call, before_fact,
                     {:ok, %{allowed?: true, billing_exemption: "free_router_model"}}}

    assert before_fact.model_purpose == :monoid_link_bot
    refute Map.has_key?(before_fact, :settlement)
    assert before_fact.salix_agent_id == workspace["router_agent_id"]

    assert_received {:after_llm_call, after_fact}
    assert after_fact.billing_exemption == "free_router_model"
    assert BillingCore.LLMMetering.usage_row(after_fact)["charge_status"] == "free_router_model"
    assert balance_credits(workspace["billing_account_id"]) == 0

    # Strict workspace ownership guards remain enforced for :monoid_link_bot.
    base_fact = %{
      model_purpose: :monoid_link_bot,
      surface: "comma",
      product_owner_type: "workspace",
      product_owner_id: workspace["id"],
      salix_agent_id: workspace["router_agent_id"],
      tenant_id: workspace["salix_tenant_id"],
      billing_account_id: workspace["billing_account_id"],
      provider: "deepseek",
      sku: "deepseek-flash"
    }

    assert {:ok, true} = RouterModels.free_call?(base_fact)

    assert {:ok, false} =
             RouterModels.free_call?(%{base_fact | salix_agent_id: workspace["worker_agent_id"]})

    assert {:ok, false} = RouterModels.free_call?(%{base_fact | tenant_id: "tnt_other"})
    assert {:ok, false} = RouterModels.free_call?(%{base_fact | product_owner_id: "ws_other"})
    assert {:ok, false} = RouterModels.free_call?(%{base_fact | billing_account_id: "ba_other"})
  end

  test "non-free model is denied at zero balance and allowed with normal metering when signup credits exist",
       %{user: user, workspace: workspace} do
    paid_llm = %{"provider" => "openai", "model" => "gpt-5.4"}
    assert balance_credits(workspace["billing_account_id"]) == 0

    # Zero-balance workspace + non-free model -> 402 insufficient_credits on join and run_turn.
    assert {:error, {402, :insufficient_credits}} =
             MonoidLinkEndpoints.join(
               user,
               %{},
               %{"invite" => @valid_invite},
               join_opts(workspace, paid_llm)
             )

    assert {:error, :insufficient_credits, %{leave_requested: false}} =
             Agent.run_turn(
               turn_ctx(user, workspace),
               [%{"speaker" => %{"who" => "owner", "yours" => true}, "text" => "hi"}],
               llm_resolver: fn _ws -> {:ok, paid_llm} end,
               cli_opts: [test_pid: self()]
             )

    refute_received {:before_llm_call, _, {:ok, %{billing_exemption: "free_router_model"}}}

    # Grant SignupCredits and seed active catalog pricing for gpt-5.4 -> join and run_turn
    # proceed with NO free_router_model exemption (normal metering path).
    issue_signup_credits!(user, workspace)
    seed_llm_pricing!("catalog", "gpt-5.4")
    seed_llm_pricing!("openai", "gpt-5.4")
    assert balance_credits(workspace["billing_account_id"]) > 0

    assert {:ok, %{"status" => "joined"}} =
             MonoidLinkEndpoints.join(
               user,
               %{},
               %{"invite" => @valid_invite},
               join_opts(workspace, paid_llm)
             )

    assert {:ok, %{sent: true, leave_requested: false}} =
             Agent.run_turn(
               turn_ctx(user, workspace),
               [%{"speaker" => %{"who" => "owner", "yours" => true}, "text" => "hi"}],
               llm_resolver: fn _ws -> {:ok, paid_llm} end,
               cli_opts: [test_pid: self()]
             )

    assert_received {:before_llm_call, paid_before_fact, {:ok, paid_decision}}
    assert paid_decision.allowed? == true
    assert paid_before_fact.model_purpose == :monoid_link_bot
    refute Map.has_key?(paid_before_fact, :settlement)
    refute Map.get(paid_decision, :billing_exemption) == "free_router_model"

    assert_received {:after_llm_call, paid_after_fact}
    refute paid_after_fact[:billing_exemption] == "free_router_model"

    refute BillingCore.LLMMetering.usage_row(paid_after_fact)["charge_status"] ==
             "free_router_model"
  end

  defp seed_llm_pricing!(provider, sku) do
    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      """
      INSERT INTO meter_pricing_catalog
        (id, resource_kind, provider, sku, component, meter_unit,
         usd_micros_per_unit, effective_at, version)
      SELECT 'mlk-test:' || $1 || ':' || $2 || ':' || component, 'llm', $1, $2, component,
             'token', 1, $3, 'mlk-test-v1'
      FROM unnest(ARRAY['input', 'output', 'cache_read', 'cache_write', 'cache_write_1h']) component
      ON CONFLICT (id) DO NOTHING
      """,
      [provider, sku, DateTime.add(SystemsClock.utc_now(), -3600)]
    )

    :ok
  end

  defp restore_env(app, key, nil), do: SystemsRuntime.delete_env(app, key)
  defp restore_env(app, key, value), do: SystemsRuntime.put_env(app, key, value)
end
