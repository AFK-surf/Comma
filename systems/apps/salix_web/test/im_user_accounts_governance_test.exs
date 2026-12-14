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

  defp mcp(ctx, alias_name, extra \\ %{}) do
    Salix.Bindings.MCPCredentials.resolve(
      Map.merge(
        %{
          "group_id" => ctx.group_id,
          "tenant_id" => ctx.tenant_id,
          "oauth_binding_refs" => %{"T" => "feishu/" <> alias_name}
        },
        extra
      )
    )
  end

  test "without governance shared accounts resolve, owned credentials are protected on MCP, and a person's own serves only them",
       ctx do
    # The read acts for nobody: a person's own sign-in is not there
    # (`Salix.Bindings.IMUserAccountsPersonalTest`).
    assert aliases(ctx.group_id, ctx.acting) ==
             ~w(feishu-dashboard feishu-lead-shared feishu-legacy)

    assert {:ok, "token-legacy"} = token(ctx, "feishu-legacy")
    assert {:error, :not_found} = token(ctx, "feishu-lead")

    for name <- ~w(lead other legacy) do
      assert {:ok, %{"T" => "token-" <> ^name}} = env(ctx, "feishu-" <> name)
    end

    # Shared (unowned) bindings resolve for an unowned Group-level MCP binding.
    for name <- ~w(lead-shared dashboard legacy) do
      assert {:ok, %{"T" => "token-" <> ^name}} = mcp(ctx, "feishu-" <> name)
    end

    # Personal (owned) bindings cannot be borrowed by an unowned Group-level
    # MCP binding in a non-governed shared Group.
    for name <- ~w(lead other) do
      assert {:error, {:missing_oauth, message}} = mcp(ctx, "feishu-" <> name)
      assert message =~ "personal owner"
    end

    # Matching explicit owner resolves.
    assert {:ok, %{"T" => "token-lead"}} = mcp(ctx, "feishu-lead", %{"owner" => @bot_lead})
    assert {:error, {:missing_oauth, _}} = mcp(ctx, "feishu-lead", %{"owner" => @bot_other})

    # Sole-owner Workspace allows resolving the sole owner's own credential.
    solo_owner = SalixAgent.Principal.encode!({:comma_user, "usr_solo_1"})
    solo_conn_id = "conn-solo-#{SystemsRuntime.Proc.unique_integer([:positive])}"

    :ok =
      SalixStore.OAuth.put(solo_conn_id, %{
        "connection_id" => solo_conn_id,
        "provider" => "feishu",
        "access_token" => "token-solo",
        "expires_at" => SystemsClock.system_time(:millisecond) + 86_400_000,
        "owner" => solo_owner
      })

    {:ok, _binding, _prev} =
      OAuthBindings.put(ctx.tenant_id, ctx.group_id, "feishu", "feishu-solo", solo_conn_id)

    defmodule SoloWorkspaceStub do
      def sole_owner_user_id(_group_id), do: {:ok, "usr_solo_1"}
      def team_group?(_group_id), do: false
    end

    prev_workspaces = SystemsRuntime.get_env(:salix_agent, :workspaces_mod)
    SystemsRuntime.put_env(:salix_agent, :workspaces_mod, SoloWorkspaceStub)

    try do
      assert {:ok, %{"T" => "token-solo"}} = mcp(ctx, "feishu-solo")
      assert {:error, {:missing_oauth, _}} = mcp(ctx, "feishu-other")
    after
      if prev_workspaces,
        do: SystemsRuntime.put_env(:salix_agent, :workspaces_mod, prev_workspaces),
        else: SystemsRuntime.delete_env(:salix_agent, :workspaces_mod)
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

    # Strict governance only waives personal-owner checks for governed providers
    # (feishu/lark). A personal GitHub credential must still be refused for an
    # unowned Group-level MCP binding, while a device MCP binding carrying a
    # matching `owner_user_id` resolves and a mismatched one is refused.
    gh_owner = SalixAgent.Principal.encode!({:comma_user, "usr_gh_member"})
    gh_conn_id = "conn-gh-#{SystemsRuntime.Proc.unique_integer([:positive])}"

    :ok =
      SalixStore.OAuth.put(gh_conn_id, %{
        "connection_id" => gh_conn_id,
        "provider" => "github",
        "access_token" => "token-gh-personal",
        "owner" => gh_owner
      })

    {:ok, _gh_binding, _prev} =
      OAuthBindings.put(ctx.tenant_id, ctx.group_id, "github", "gh-personal", gh_conn_id)

    assert {:error, {:missing_oauth, gh_msg}} =
             Salix.Bindings.MCPCredentials.resolve(%{
               "group_id" => ctx.group_id,
               "tenant_id" => ctx.tenant_id,
               "oauth_binding_refs" => %{"T" => "github/gh-personal"}
             })

    assert gh_msg =~ "personal owner"

    assert {:ok, %{"T" => "token-gh-personal"}} =
             Salix.Bindings.MCPCredentials.resolve(%{
               "group_id" => ctx.group_id,
               "tenant_id" => ctx.tenant_id,
               "owner_user_id" => "usr_gh_member",
               "oauth_binding_refs" => %{"T" => "github/gh-personal"}
             })

    assert {:error, {:missing_oauth, _}} =
             Salix.Bindings.MCPCredentials.resolve(%{
               "group_id" => ctx.group_id,
               "tenant_id" => ctx.tenant_id,
               "owner_user_id" => "usr_other_member",
               "oauth_binding_refs" => %{"T" => "github/gh-personal"}
             })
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

  test "personal_im requires sole-owner Workspace and owner match, refusing multi-member Swarms (Feishu + Lark)",
       ctx do
    defmodule PersonalIMWorkspacesStub do
      def sole_owner_user_id(group_id) do
        case :persistent_term.get({__MODULE__, :owners}, %{})[group_id] do
          uid when is_binary(uid) -> {:ok, uid}
          _ -> :none
        end
      end
    end

    prev_ws = SystemsRuntime.get_env(:salix_agent, :workspaces_mod)
    SystemsRuntime.put_env(:salix_agent, :workspaces_mod, PersonalIMWorkspacesStub)
    :persistent_term.put({PersonalIMWorkspacesStub, :owners}, %{})

    on_exit(fn ->
      :persistent_term.erase({PersonalIMWorkspacesStub, :owners})

      if prev_ws,
        do: SystemsRuntime.put_env(:salix_agent, :workspaces_mod, prev_ws),
        else: SystemsRuntime.delete_env(:salix_agent, :workspaces_mod)
    end)

    solo_uid = "usr_solo_lin"
    solo_owner = SalixAgent.Principal.encode!({:comma_user, solo_uid})
    other_owner = SalixAgent.Principal.encode!({:comma_user, "usr_other_member"})

    # Seed sole-owner Workspace bindings + Lark lead/shared bindings.
    for provider <- ~w(feishu lark) do
      for {suffix, attribution} <- [
            {"solo", %{"owner" => solo_owner}},
            {"lead", %{"owner" => @bot_lead}},
            {"lead-shared", %{"authorized_by" => @bot_lead}}
          ],
          not (provider == "feishu" and suffix in ~w(lead lead-shared)) do
        conn_id = "conn-#{provider}-#{suffix}-#{SystemsRuntime.Proc.unique_integer([:positive])}"

        :ok =
          SalixStore.OAuth.put(
            conn_id,
            Map.merge(
              %{
                "connection_id" => conn_id,
                "provider" => provider,
                "access_token" => "token-#{provider}-#{suffix}",
                "expires_at" => SystemsClock.system_time(:millisecond) + 86_400_000,
                "provider_account_id" => "ou_oauth_#{provider}_#{suffix}",
                "provider_account_name" => suffix
              },
              attribution
            )
          )

        {:ok, _binding, _prev} =
          OAuthBindings.put(
            ctx.tenant_id,
            ctx.group_id,
            provider,
            "#{provider}-#{suffix}",
            conn_id
          )
      end
    end

    solo_origin = %{
      "provider" => "internal",
      "principal_ref" => %{"kind" => "comma_user", "subject_id" => solo_uid}
    }

    other_origin = %{
      "provider" => "internal",
      "principal_ref" => %{"kind" => "comma_user", "subject_id" => "usr_other_member"}
    }

    for {provider, env_var} <- [
          {"feishu", "FEISHU_USER_ACCESS_TOKEN"},
          {"lark", "LARK_USER_ACCESS_TOKEN"}
        ] do
      solo_alias = "#{provider}-solo"
      shared_alias = "#{provider}-lead-shared"

      # 1) Multi-member Group (`sole_owner_user_id` -> :none): `personal_im: true` is refused
      # even for the binding's own owner.
      :persistent_term.put({PersonalIMWorkspacesStub, :owners}, %{})

      solo_im_acting =
        Map.merge(ctx.acting, %{"personal_im" => true, "trusted_origin" => solo_origin})

      assert {:ok, []} = IMUserAccounts.list(provider, ctx.group_id, solo_im_acting)

      assert {:error, :not_found} =
               IMUserAccounts.access_token(
                 provider,
                 env_var,
                 ctx.router_id,
                 solo_alias,
                 solo_im_acting
               )

      # 2) Sole-owner Workspace (`sole_owner_user_id` -> {:ok, solo_uid}): owner's own binding
      # succeeds for `personal_im: true`, while non-owner, shared, nobody, and member_calendar fail.
      :persistent_term.put({PersonalIMWorkspacesStub, :owners}, %{ctx.group_id => solo_uid})

      assert {:ok, [%{"alias" => ^solo_alias}]} =
               IMUserAccounts.list(provider, ctx.group_id, solo_im_acting)

      assert {:ok, _tok} =
               IMUserAccounts.access_token(
                 provider,
                 env_var,
                 ctx.router_id,
                 solo_alias,
                 solo_im_acting
               )

      assert {:error, :not_found} =
               IMUserAccounts.access_token(
                 provider,
                 env_var,
                 ctx.router_id,
                 shared_alias,
                 solo_im_acting
               )

      for bad_acting <- [
            Map.merge(ctx.acting, %{"personal_im" => true, "trusted_origin" => other_origin}),
            Map.merge(ctx.acting, %{
              "personal_im" => true,
              "member_calendar" => true,
              "trusted_origin" => other_origin
            }),
            Map.put(ctx.acting, "personal_im", true),
            Map.merge(ctx.acting, %{
              "personal_im" => true,
              "tool_context" => %{acting_for: other_owner}
            })
          ] do
        assert {:ok, []} = IMUserAccounts.list(provider, ctx.group_id, bad_acting)

        assert {:error, :not_found} =
                 IMUserAccounts.access_token(
                   provider,
                   env_var,
                   ctx.router_id,
                   solo_alias,
                   bad_acting
                 )
      end
    end
  end

  test "CFT Swarm keeps legacy 4 IM reads on bot connects while blocking 9 new personal IM user reads (Feishu + Lark)",
       ctx do
    defmodule MultiMemberSwarmWorkspacesStub do
      def sole_owner_user_id(_group_id), do: :none
    end

    prev_ws = SystemsRuntime.get_env(:salix_agent, :workspaces_mod)
    SystemsRuntime.put_env(:salix_agent, :workspaces_mod, MultiMemberSwarmWorkspacesStub)

    on_exit(fn ->
      if prev_ws,
        do: SystemsRuntime.put_env(:salix_agent, :workspaces_mod, prev_ws),
        else: SystemsRuntime.delete_env(:salix_agent, :workspaces_mod)
    end)

    plug = fn conn, _opts ->
      {:ok, _raw, conn} = Plug.Conn.read_body(conn)

      body =
        case conn.request_path do
          "/open-apis/docs_ai/v1/documents/DocxGov1/fetch" ->
            %{
              "code" => 0,
              "msg" => "success",
              "data" => %{"document" => %{"content" => "Shared"}}
            }

          "/open-apis/im/v1/messages/om_gov_1" ->
            %{
              "code" => 0,
              "msg" => "success",
              "data" => %{
                "items" => [
                  %{
                    "message_id" => "om_gov_1",
                    "chat_id" => "oc_ext",
                    "msg_type" => "text",
                    "create_time" => "1760000000000",
                    "body" => %{"content" => Jason.encode!(%{"text" => "hello"})}
                  }
                ]
              }
            }

          "/open-apis/im/v1/message_links/query" ->
            %{
              "code" => 0,
              "msg" => "success",
              "data" => %{"messages" => []}
            }

          _ ->
            %{"code" => 0, "msg" => "success", "data" => %{"items" => [], "has_more" => false}}
        end

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, Jason.encode!(body))
    end

    server =
      start_supervised!(
        {Bandit, plug: plug, ip: {127, 0, 0, 1}, port: 0},
        id: :strict_swarm_im_isolation_bandit
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
    base = "http://127.0.0.1:#{port}/open-apis"

    prev_feishu = SystemsRuntime.get_env(:salix_im, :feishu_api_base_url)
    prev_lark = SystemsRuntime.get_env(:salix_im, :lark_api_base_url)
    SystemsRuntime.put_env(:salix_im, :feishu_api_base_url, base)
    SystemsRuntime.put_env(:salix_im, :lark_api_base_url, base)

    on_exit(fn ->
      if prev_feishu,
        do: SystemsRuntime.put_env(:salix_im, :feishu_api_base_url, prev_feishu),
        else: SystemsRuntime.delete_env(:salix_im, :feishu_api_base_url)

      if prev_lark,
        do: SystemsRuntime.put_env(:salix_im, :lark_api_base_url, prev_lark),
        else: SystemsRuntime.delete_env(:salix_im, :lark_api_base_url)
    end)

    # Seed Lark lead + shared bindings (Feishu bindings are already seeded in setup).
    for {suffix, attribution} <- [
          {"lead", %{"owner" => @bot_lead}},
          {"lead-shared", %{"authorized_by" => @bot_lead}}
        ] do
      lark_conn_id = "conn-lark-#{suffix}-e2e-#{SystemsRuntime.Proc.unique_integer([:positive])}"

      :ok =
        SalixStore.OAuth.put(
          lark_conn_id,
          Map.merge(
            %{
              "connection_id" => lark_conn_id,
              "provider" => "lark",
              "access_token" => "token-lark-#{suffix}",
              "expires_at" => SystemsClock.system_time(:millisecond) + 86_400_000,
              "provider_account_id" => "ou_oauth_lark_#{suffix}",
              "provider_account_name" => suffix
            },
            attribution
          )
        )

      {:ok, _, _} =
        OAuthBindings.put(ctx.tenant_id, ctx.group_id, "lark", "lark-#{suffix}", lark_conn_id)
    end

    colleague_origin = %{
      "provider" => "feishu",
      "principal_ref" => %{
        "kind" => "provider_user",
        "connect_id" => @connect,
        "subject_id" => "ou_bot_other"
      }
    }

    colleague_tool_ctx = %{
      "acting" => SalixStore.ActingPerson.encode({:person, colleague_origin, "om_colleague"})
    }

    for provider <- ~w(feishu lark) do
      connect_id = "#{@connect}_#{provider}"
      domain = if provider == "lark", do: "larksuite.com", else: "feishu.cn"

      bot = %{
        "tenant_id" => ctx.tenant_id,
        "group_id" => ctx.group_id,
        "connect_id" => connect_id,
        "provider" => provider,
        "status" => "connected",
        "app_id" => "cli_gov_#{provider}",
        "app_secret" => "sec_gov",
        "tenant_access_token" => "t-gov"
      }

      {:ok, _} =
        SalixStore.CasRecord.create(
          SalixStore.Keys.ctl_im_connect(ctx.group_id, connect_id),
          bot
        )

      # Non-governed CFT Swarm: shared account still serves legacy 4 reads on bot connect.
      assert {:ok, %{"messages" => []}} =
               SalixIM.Provider.call_api(
                 ctx.router_id,
                 provider,
                 "#{provider}.get_chat_history",
                 %{
                   "connect_id" => connect_id,
                   "params" => %{"chat_id" => "oc_ext", "account" => "#{provider}-lead-shared"},
                   "tool_context" => colleague_tool_ctx
                 }
               )

      # Strict Swarm governance: colleague still uses lead's account for docs and legacy 4 reads.
      lead!(ctx.group_id, @bot_lead, [@lead_user])
      lead_alias = "#{provider}-lead"

      assert {:ok, %{"content" => "Shared"}} =
               SalixIM.Provider.call_api(ctx.router_id, provider, "#{provider}.fetch_doc", %{
                 "connect_id" => connect_id,
                 "params" => %{"doc" => "DocxGov1", "account" => lead_alias},
                 "tool_context" => colleague_tool_ctx
               })

      for {op, params} <- [
            {"get_chat_history", %{"chat_id" => "oc_ext", "account" => lead_alias}},
            {"get_thread_replies", %{"thread_id" => "omt_1", "account" => lead_alias}},
            {"get_message", %{"message_id" => "om_gov_1", "account" => lead_alias}},
            {"read_message_link",
             %{
               "url" => "https://applink.#{domain}/client/message/link/open?token=tok_1",
               "account" => lead_alias
             }}
          ] do
        assert {:ok, _} =
                 SalixIM.Provider.call_api(ctx.router_id, provider, "#{provider}.#{op}", %{
                   "connect_id" => connect_id,
                   "params" => params,
                   "tool_context" => colleague_tool_ctx
                 })
      end

      # Newly opened personal IM user reads are REFUSED on multi-member Swarms.
      for {op, params} <- [
            {"list_chats", %{"account" => lead_alias}},
            {"search_user_messages", %{"query" => "salary", "account" => lead_alias}}
          ] do
        assert {:error, reason} =
                 SalixIM.Provider.call_api(ctx.router_id, provider, "#{provider}.#{op}", %{
                   "connect_id" => connect_id,
                   "params" => params,
                   "tool_context" => colleague_tool_ctx
                 })

        assert reason =~ "sole-owner Workspace"
      end

      # Reset governance off for the next provider iteration's non-governed check.
      SalixAgent.TestSupport.create_control_group!(ctx.group_id, %{"strict_governance" => false})
    end
  end
end
