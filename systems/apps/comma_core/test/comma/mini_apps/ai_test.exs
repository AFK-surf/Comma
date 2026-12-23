defmodule Comma.MiniApps.AITest do
  use ExUnit.Case, async: false

  alias Comma.Data.Workspace
  alias Comma.MiniApps.{AI, App}
  alias Comma.Repo
  alias SalixStore.Ids

  defmodule RecordingLLM do
    @moduledoc false
    def complete(_messages, _tools, opts) do
      Agent.update(:mini_app_ai_cache_recorder, &[opts | &1])
      {:final, "Hello from Mini App"}
    end
  end

  defmodule MapMediaResolver do
    @moduledoc false
    def resolve(_agent_id) do
      {:ok,
       %{
         "analyze_config" => %{
           "provider" => "openai",
           "endpoint" => "https://api.openai.com/v1",
           "model" => "gpt-5.4",
           "prompt_caching" => true
         }
       }}
    end
  end

  defmodule NilMediaResolver do
    @moduledoc false
    def resolve(_agent_id), do: {:ok, nil}
  end

  defmodule KeywordLlmResolver do
    @moduledoc false
    def resolve(_agent_id) do
      {:ok, [provider: "openai", model: "gpt-5.4", prompt_caching: true]}
    end
  end

  setup do
    comma_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(comma_owner) end)

    billing_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(BillingCore.Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(billing_owner) end)

    start_supervised!(%{
      id: :mini_app_ai_cache_recorder,
      start: {Agent, :start_link, [fn -> [] end, [name: :mini_app_ai_cache_recorder]]}
    })

    prev_llm = SystemsRuntime.get_env(:salix_agent, :llm)
    prev_media = SystemsRuntime.get_env(:salix_agent, :media_resolver)
    prev_resolver = SystemsRuntime.get_env(:salix_agent, :llm_resolver)

    SystemsRuntime.put_env(:salix_agent, :llm, RecordingLLM)

    on_exit(fn ->
      for {key, prev} <- [
            {:llm, prev_llm},
            {:media_resolver, prev_media},
            {:llm_resolver, prev_resolver}
          ] do
        if is_nil(prev),
          do: SystemsRuntime.delete_env(:salix_agent, key),
          else: SystemsRuntime.put_env(:salix_agent, key, prev)
      end
    end)

    tenant = Ids.new_tenant_id()
    group = Ids.new_group_id(tenant)
    id = "wsp_mini_ai_#{SystemsRuntime.Proc.unique_integer([:positive])}"

    {:ok, user} =
      Comma.Accounts.create_user(%{
        "email" => "mini-app-ai-#{SystemsRuntime.Proc.unique_integer([:positive])}@example.test"
      })

    workspace =
      Repo.insert!(%Workspace{
        id: id,
        owner_user_id: user["id"],
        salix_tenant_id: tenant,
        salix_group_id: group,
        group_generation: "mini-ai-test",
        salix_router_agent_id: Ids.new_agent_id(group),
        salix_worker_agent_id: Ids.new_agent_id(group),
        billing_owner_id: "acct_" <> id,
        name: "Mini AI Test",
        status: "active"
      })

    :ok =
      BillingCore.Accounts.ensure_account(%{
        repo: BillingCore.Repo,
        billing_account_id: workspace.billing_owner_id,
        surface: "comma",
        product_owner_type: "workspace",
        product_owner_id: workspace.id
      })

    {:ok, _grant} =
      BillingCore.Credits.issue_grant(%{
        repo: BillingCore.Repo,
        billing_account_id: workspace.billing_owner_id,
        credits: 100,
        valid_from: DateTime.add(SystemsClock.utc_now(), -60, :second),
        expires_at: DateTime.add(SystemsClock.utc_now(), 1, :day),
        source_type: "manual_contract",
        source_id: "mini-app-ai-test",
        source_event_id: workspace.id,
        idempotency_key: workspace.id
      })

    app = %App{
      id: "app_mini_ai_#{SystemsRuntime.Proc.unique_integer([:positive])}",
      workspace_id: workspace.id,
      grants: ["ai.chat"]
    }

    rt = %{
      kind: :owner,
      guest: false,
      app: app,
      workspace: workspace,
      version: %{manifest: %{"capabilities" => ["ai.chat"]}}
    }

    %{user: user, workspace: workspace, rt: rt}
  end

  test "sets workspace-scoped prompt_cache_key and disables prompt_caching for map opts", %{
    user: user,
    workspace: workspace,
    rt: rt
  } do
    SystemsRuntime.put_env(:salix_agent, :media_resolver, MapMediaResolver)

    assert {:ok, %{"role" => "assistant", "content" => "Hello from Mini App"}} =
             AI.chat(user, rt, [%{"role" => "user", "content" => "Say hi"}])

    assert [opts] = Agent.get(:mini_app_ai_cache_recorder, &Enum.reverse/1)
    assert is_map(opts)
    assert opts["prompt_caching"] == false
    refute Map.has_key?(opts, :prompt_caching)

    assert opts["prompt_cache_key"] ==
             SalixAgent.LLM.prompt_cache_key("comma:mini_app_ai:" <> workspace.id)

    assert opts["entrypoint"] == "mini_app_ai_chat"
    assert opts["actor_type"] == "user"
    assert opts["billing_context"]["billing_account_id"] == workspace.billing_owner_id
    assert opts["billing_context"]["actor_user_id"] == user["id"]
    assert opts["billing_context"]["mini_app_id"] == rt.app.id

    other_app = %App{
      id: "app_mini_ai_other_#{SystemsRuntime.Proc.unique_integer([:positive])}",
      workspace_id: workspace.id,
      grants: ["ai.chat"]
    }

    assert {:ok, %{"role" => "assistant", "content" => "Hello from Mini App"}} =
             AI.chat(user, %{rt | app: other_app}, [%{"role" => "user", "content" => "Say hi"}])

    assert [opts_first, opts_second] = Agent.get(:mini_app_ai_cache_recorder, &Enum.reverse/1)
    assert opts_second["prompt_cache_key"] == opts_first["prompt_cache_key"]
    assert opts_second["billing_context"]["mini_app_id"] == other_app.id

    assert opts_second["billing_context"]["mini_app_id"] !=
             opts_first["billing_context"]["mini_app_id"]
  end

  test "sets workspace-scoped prompt_cache_key and disables prompt_caching for keyword opts", %{
    user: user,
    workspace: workspace,
    rt: rt
  } do
    SystemsRuntime.put_env(:salix_agent, :media_resolver, NilMediaResolver)
    SystemsRuntime.put_env(:salix_agent, :llm_resolver, KeywordLlmResolver)

    assert {:ok, %{"role" => "assistant", "content" => "Hello from Mini App"}} =
             AI.chat(user, rt, [%{"role" => "user", "content" => "Say hi"}])

    assert [opts] = Agent.get(:mini_app_ai_cache_recorder, &Enum.reverse/1)
    assert Keyword.keyword?(opts)
    assert opts[:prompt_caching] == false

    assert opts[:prompt_cache_key] ==
             SalixAgent.LLM.prompt_cache_key("comma:mini_app_ai:" <> workspace.id)

    assert opts[:entrypoint] == "mini_app_ai_chat"
    assert opts[:actor_type] == "user"
    assert opts[:billing_context]["billing_account_id"] == workspace.billing_owner_id
  end

  test "preserves guest and grant authorization checks without invoking the model", %{
    user: user,
    rt: rt
  } do
    SystemsRuntime.put_env(:salix_agent, :media_resolver, MapMediaResolver)

    assert {:error, :signup_required} =
             AI.chat(user, %{rt | guest: true}, [%{"role" => "user", "content" => "Hi"}])

    assert {:error, :not_granted} =
             AI.chat(user, %{rt | app: %{rt.app | grants: []}}, [
               %{"role" => "user", "content" => "Hi"}
             ])

    assert Agent.get(:mini_app_ai_cache_recorder, & &1) == []
  end
end
