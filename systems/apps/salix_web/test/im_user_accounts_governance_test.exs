defmodule Salix.Bindings.IMUserAccountsGovernanceTest do
  @moduledoc """
  The Feishu and Lark accounts a Group's reads may use under its CFT
  organization's strict Swarm governance: only a current lead's, decided by
  who owns or connected the account (`SalixAgent.SwarmGovernance.lead_binding?/2`),
  never by its open_id, which belongs to the tenant's OAuth app and differs
  from the lead's open_id under the Swarm's bot app. It holds for the list
  (`Salix.Bindings.IMUserAccounts`) and for every token
  (`SalixAgent.OAuthCredentials`): the calendar sync's
  (`Salix.Bindings.LarkCalendarSource`) and a command's `credential_env`. A
  new lead takes the old lead's accounts away at once. Without governance
  every account resolves for an MCP server, and a connect's reads use a
  person's own sign-in only for that person.
  """
  use SystemsClock.Case, async: false

  alias Salix.Bindings.{IMUserAccounts, LarkCalendarSource}
  alias Salix.Control.OAuthBindings
  alias SalixAgent.OAuthCredentials
  alias SalixStore.Ids

  @connect "imc_gov"
  # The lead and a colleague as the Swarm's bot app knows them.
  @bot_lead "provider_user|imc_gov|ou_bot_lead"
  @bot_other "provider_user|imc_gov|ou_bot_other"
  @lead_user "7b0d8c1e-0000-4000-8000-000000000001"

  setup do
    SalixAgent.TestSupport.stop_all_agents()
    prev_backend = SystemsRuntime.get_env(:salix_store, :s3_backend)
    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
    start_supervised!(SalixStore.S3.Fake)
    :ok = SalixStore.S3.Fake.reset()

    on_exit(fn ->
      SalixAgent.TestSupport.stop_all_agents()
      SystemsRuntime.put_env(:salix_store, :s3_backend, prev_backend)
    end)

    tenant_id = SalixAgent.TestSupport.new_tenant_id()
    group_id = Ids.new_group_id(tenant_id)
    SalixAgent.TestSupport.create_control_group!(group_id)

    router =
      SalixAgent.TestSupport.create_control_agent_in_group!(tenant_id, group_id, %{
        role: "router",
        group_id: group_id
      })

    SalixAgent.TestSupport.create_control_group!(group_id, %{
      "router_agent_id" => router["agent_id"]
    })

    # Each account's open_id is the tenant OAuth app's, never the bot app's.
    for {name, attribution} <- [
          {"lead", %{"owner" => @bot_lead}},
          {"other", %{"owner" => @bot_other}},
          {"lead-shared", %{"authorized_by" => @bot_lead}},
          {"dashboard", %{"authorized_by" => "bft_user|" <> @lead_user}},
          {"legacy", %{}}
        ] do
      connection_id = "conn-#{name}-#{SystemsRuntime.Proc.unique_integer([:positive])}"

      :ok =
        SalixStore.OAuth.put(
          connection_id,
          Map.merge(
            %{
              "connection_id" => connection_id,
              "provider" => "feishu",
              "access_token" => "token-#{name}",
              "expires_at" => SystemsClock.system_time(:millisecond) + 86_400_000,
              "provider_account_id" => "ou_oauth_#{name}",
              "provider_account_name" => name
            },
            attribution
          )
        )

      {:ok, _binding, _previous} =
        OAuthBindings.put(tenant_id, group_id, "feishu", "feishu-#{name}", connection_id)
    end

    acting = %{"group_id" => group_id, "connect_id" => @connect}
    %{group_id: group_id, tenant_id: tenant_id, router_id: router["agent_id"], acting: acting}
  end

  defp lead!(group_id, key, user_ids) do
    SalixAgent.TestSupport.create_control_group!(group_id, %{
      "strict_governance" => true,
      "lead_principals" => [key],
      "lead_user_ids" => user_ids
    })
  end

  defp aliases(group_id, acting) do
    {:ok, accounts} = IMUserAccounts.list("feishu", group_id, acting)
    accounts |> Enum.map(& &1["alias"]) |> Enum.sort()
  end

  defp token(ctx, alias_name),
    do:
      IMUserAccounts.access_token(
        "feishu",
        "FEISHU_USER_ACCESS_TOKEN",
        ctx.router_id,
        alias_name,
        ctx.acting
      )

  defp env(ctx, alias_name) do
    entry = %{
      "env_var" => "T",
      "provider" => "feishu",
      "alias" => alias_name,
      "value" => "access_token"
    }

    OAuthCredentials.resolve(ctx.router_id, [entry])
  end

  defp binding_id(ctx, alias_name) do
    ctx.group_id
    |> OAuthBindings.list()
    |> Enum.find(&(&1["alias"] == alias_name))
    |> Map.fetch!("binding_id")
  end

  defp mcp_ref(ctx, ref) do
    Salix.Bindings.MCPCredentials.resolve(%{
      "group_id" => ctx.group_id,
      "tenant_id" => ctx.tenant_id,
      "oauth_binding_refs" => %{"T" => ref}
    })
  end

  defp mcp(ctx, alias_name) do
    Salix.Bindings.MCPCredentials.resolve(%{
      "group_id" => ctx.group_id,
      "tenant_id" => ctx.tenant_id,
      "oauth_binding_refs" => %{"T" => "feishu/" <> alias_name}
    })
  end

  test "without governance every account resolves, and a person's own serves only them",
       ctx do
    # The read acts for nobody: a person's own sign-in is not there
    # (`Salix.Bindings.IMUserAccountsPersonalTest`).
    assert aliases(ctx.group_id, ctx.acting) ==
             ~w(feishu-dashboard feishu-lead-shared feishu-legacy)

    assert {:ok, "token-legacy"} = token(ctx, "feishu-legacy")
    assert {:error, :not_found} = token(ctx, "feishu-lead")

    for name <- ~w(lead other legacy) do
      assert {:ok, %{"T" => "token-" <> ^name}} = env(ctx, "feishu-" <> name)
      assert {:ok, %{"T" => "token-" <> ^name}} = mcp(ctx, "feishu-" <> name)
    end
  end

  test "under governance only the current lead's accounts are listed and resolve, at once after a change",
       ctx do
    lead!(ctx.group_id, @bot_lead, [@lead_user])

    leads = ~w(feishu-dashboard feishu-lead feishu-lead-shared)
    assert aliases(ctx.group_id, ctx.acting) == leads

    for name <- ~w(lead lead-shared dashboard) do
      assert {:ok, "token-" <> ^name} = token(ctx, "feishu-" <> name)
      assert {:ok, %{"T" => "token-" <> ^name}} = env(ctx, "feishu-" <> name)
      assert {:ok, %{"T" => "token-" <> ^name}} = mcp(ctx, "feishu-" <> name)
    end

    # A colleague's account and one nobody can be told to have connected.
    for name <- ~w(other legacy) do
      assert {:error, _} = token(ctx, "feishu-" <> name)
      assert {:error, message} = env(ctx, "feishu-" <> name)
      assert message =~ "lead"
      assert {:error, {:missing_oauth, message}} = mcp(ctx, "feishu-" <> name)
      assert message =~ "lead"
    end

    # A reference by binding id is held to the stored binding's provider: one
    # that names another provider is refused, whoever's account it is.
    for name <- ~w(other legacy lead) do
      id = binding_id(ctx, "feishu-" <> name)

      assert {:error, {:missing_oauth, _}} =
               mcp_ref(ctx, %{"binding_id" => id, "provider" => "github"})
    end

    assert {:error, {:missing_oauth, message}} =
             mcp_ref(ctx, %{"binding_id" => binding_id(ctx, "feishu-other")})

    assert message =~ "lead"

    assert {:ok, %{"T" => "token-lead"}} =
             mcp_ref(ctx, %{"binding_id" => binding_id(ctx, "feishu-lead")})

    # A new lead: the old lead's accounts stop working, without revocation.
    lead!(ctx.group_id, @bot_other, [])
    assert aliases(ctx.group_id, ctx.acting) == ["feishu-other"]
    assert {:error, _} = token(ctx, "feishu-lead")
    assert {:error, _} = env(ctx, "feishu-dashboard")
    assert {:error, _} = mcp(ctx, "feishu-lead")
    assert {:ok, "token-other"} = token(ctx, "feishu-other")
  end

  test "the calendar sync reads only as the lead", ctx do
    connect = %{"provider" => "feishu", "group_id" => ctx.group_id, "connect_id" => @connect}

    assert {:ok, _client} =
             LarkCalendarSource.identity("feishu", connect, "feishu-other", :member)

    lead!(ctx.group_id, @bot_lead, [])

    for scope <- [:team, :member] do
      assert {:error, :lark_calendar_account_unavailable} =
               LarkCalendarSource.identity("feishu", connect, "feishu-other", scope)

      assert {:ok, _client} = LarkCalendarSource.identity("feishu", connect, "feishu-lead", scope)
    end
  end
end
