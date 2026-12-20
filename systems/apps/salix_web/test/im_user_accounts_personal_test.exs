defmodule Salix.Bindings.IMUserAccountsPersonalTest do
  @moduledoc """
  A person's own Feishu or Lark sign-in (`owner`) serves a connect's reads as
  that person (`Salix.Bindings.IMUserAccounts`) only for that person, so a
  colleague cannot read as them: not through the account list, and not by
  naming the alias for a token. A sign-in with no owner is the Group's. Only
  the members' calendars read a person's own sign-in from a chat, never the
  team calendar (`Salix.Bindings.LarkCalendarAccountsTest`). Under the CFT
  organization's strict Swarm governance the lead's sign-in serves everyone
  who asks the Swarm, and nobody else's is used.
  """
  use SystemsClock.Case, async: false

  alias Salix.Bindings.IMUserAccounts
  alias Salix.Control.OAuthBindings
  alias SalixAgent.OAuthCredentials
  alias SalixStore.Ids

  @connect "imc_people"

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

    %{tenant_id: tenant_id, group_id: group_id, router_id: router["agent_id"]}
  end

  for provider <- ~w(feishu lark) do
    @provider provider

    describe provider do
      setup ctx do
        provider = @provider
        alice = person(provider, ctx, "ou_alice")
        carol = person(provider, ctx, "ou_carol")

        # Alice's and Carol's own sign-ins in a chat, a shared one, one
        # connected on the CFT dashboard, and a member's own sign-in of Alice.
        for {name, attribution} <- [
              {"alice", %{"owner" => alice.key, "authorized_by" => alice.key}},
              {"carol", %{"owner" => carol.key, "authorized_by" => carol.key}},
              {"shared", %{"authorized_by" => alice.key}},
              {"dashboard",
               %{"authorized_by" => "bft_user|7b0d8c1e-0000-4000-8000-0000000000aa"}},
              {"member", %{"owner" => alice.key}}
            ] do
          sign_in!(ctx, provider, name, attribution)
        end

        %{
          provider: provider,
          alice: alice,
          bob: person(provider, ctx, "ou_bob"),
          carol: carol,
          nobody: %{acting: %{"group_id" => ctx.group_id, "connect_id" => @connect}},
          members_calendar: %{
            acting: %{
              "group_id" => ctx.group_id,
              "connect_id" => @connect,
              "member_calendar" => true
            }
          }
        }
      end

      test "a person's own sign-in serves only them; naming its alias does not get past it",
           ctx do
        p = ctx.provider
        everyone = Enum.sort(["#{p}-dashboard", "#{p}-shared"])

        assert aliases(ctx, ctx.bob) == everyone
        assert aliases(ctx, ctx.nobody) == everyone
        assert aliases(ctx, ctx.alice) == Enum.sort(everyone ++ ["#{p}-alice", "#{p}-member"])

        for asker <- [ctx.bob, ctx.carol, ctx.nobody] do
          assert {:error, :not_found} = token(ctx, asker, "alice")
          assert {:error, :not_found} = token(ctx, asker, "member")
        end

        assert {:ok, "token-alice"} = token(ctx, ctx.alice, "alice")
        assert {:ok, "token-member"} = token(ctx, ctx.alice, "member")
        assert {:ok, "token-shared"} = token(ctx, ctx.bob, "shared")
        assert {:ok, "token-dashboard"} = token(ctx, ctx.nobody, "dashboard")

        # The members' calendars read people's own sign-ins from a chat, never
        # a member's own sign-in.
        assert aliases(ctx, ctx.members_calendar) ==
                 Enum.sort(everyone ++ ["#{p}-alice", "#{p}-carol"])

        assert {:ok, "token-carol"} = token(ctx, ctx.members_calendar, "carol")
        assert {:error, :not_found} = token(ctx, ctx.members_calendar, "member")
      end

      test "under strict governance the lead's sign-in serves everyone, and nobody else's is used",
           ctx do
        p = ctx.provider

        SalixAgent.TestSupport.create_control_group!(ctx.group_id, %{
          "strict_governance" => true,
          "lead_principals" => [ctx.alice.key],
          "lead_user_ids" => []
        })

        lead = Enum.sort(["#{p}-alice", "#{p}-shared"])

        for asker <- [ctx.bob, ctx.carol, ctx.nobody, ctx.members_calendar] do
          assert aliases(ctx, asker) == lead
          assert {:ok, "token-alice"} = token(ctx, asker, "alice")
          assert {:error, :not_found} = token(ctx, asker, "carol")
        end

        assert aliases(ctx, ctx.alice) == Enum.sort(lead ++ ["#{p}-member"])
        assert {:error, :not_found} = token(ctx, ctx.bob, "member")
        assert {:error, :not_found} = token(ctx, ctx.carol, "dashboard")
      end
    end
  end

  # A person who writes to the connect: who a read for their tool call acts for.
  defp person(provider, ctx, open_id) do
    origin = %{
      "provider" => provider,
      "source_actor_type" => "provider_user",
      "principal_ref" => %{"connect_id" => @connect, "subject_id" => open_id},
      "provider_context" => %{"connect_id" => @connect, "chat_id" => "oc_team"}
    }

    key = OAuthCredentials.origin_person(origin)
    assert key == "provider_user|#{@connect}|#{open_id}"

    %{
      key: key,
      acting: %{"trusted_origin" => origin, "connect_id" => @connect, "group_id" => ctx.group_id}
    }
  end

  defp sign_in!(ctx, provider, name, attribution) do
    connection_id = "conn-#{name}-#{SystemsRuntime.Proc.unique_integer([:positive])}"

    :ok =
      SalixStore.OAuth.put(
        connection_id,
        Map.merge(
          %{
            "connection_id" => connection_id,
            "provider" => provider,
            "access_token" => "token-#{name}",
            "expires_at" => SystemsClock.system_time(:millisecond) + 86_400_000,
            "provider_account_id" => "ou_oauth_#{name}",
            "provider_account_name" => name
          },
          attribution
        )
      )

    {:ok, _binding, _previous} =
      OAuthBindings.put(
        ctx.tenant_id,
        ctx.group_id,
        provider,
        "#{provider}-#{name}",
        connection_id
      )
  end

  defp aliases(ctx, asker) do
    {:ok, accounts} = IMUserAccounts.list(ctx.provider, ctx.group_id, asker.acting)
    accounts |> Enum.map(& &1["alias"]) |> Enum.sort()
  end

  defp token(ctx, asker, name),
    do:
      IMUserAccounts.access_token(
        ctx.provider,
        "T",
        ctx.router_id,
        "#{ctx.provider}-#{name}",
        asker.acting
      )

  test "personal_im list queries sole_owner_user_id at most once regardless of binding count",
       ctx do
    counter = :counters.new(1, [:atomics])

    defmodule CountingWorkspaces do
      def sole_owner_user_id(_group_id) do
        :counters.add(:persistent_term.get({__MODULE__, :counter}), 1, 1)
        {:ok, "usr_lin"}
      end
    end

    :persistent_term.put({CountingWorkspaces, :counter}, counter)
    prev = SystemsRuntime.get_env(:salix_agent, :workspaces_mod)
    SystemsRuntime.put_env(:salix_agent, :workspaces_mod, CountingWorkspaces)

    on_exit(fn ->
      :persistent_term.erase({CountingWorkspaces, :counter})

      if prev,
        do: SystemsRuntime.put_env(:salix_agent, :workspaces_mod, prev),
        else: SystemsRuntime.delete_env(:salix_agent, :workspaces_mod)
    end)

    owner = "comma_user|usr_lin"

    for provider <- ~w(feishu lark) do
      :counters.put(counter, 1, 0)

      for suffix <- ["member", "extra1", "extra2"] do
        sign_in!(ctx, provider, suffix, %{"owner" => owner})
      end

      acting = %{
        "group_id" => ctx.group_id,
        "personal_im" => true,
        "trusted_origin" => %{
          "principal_ref" => %{"kind" => "comma_user", "subject_id" => "usr_lin"}
        }
      }

      assert {:ok, accounts} = IMUserAccounts.list(provider, ctx.group_id, acting)
      assert length(accounts) == 3
      assert :counters.get(counter, 1) == 1
    end
  end

  test "4A require_directory_email_match refuses browser_oauth member bindings at read time",
       ctx do
    org_id = SystemsRuntime.Proc.uuid()

    defmodule StrictTeamWorkspaces do
      def sole_owner_user_id(_group_id), do: {:ok, "usr_lin"}

      def get_by_group(_group_id),
        do: {:ok, %{"kind" => "team", "org_id" => :persistent_term.get({__MODULE__, :org_id})}}
    end

    defmodule StrictCftBridge do
      def member_im_policy(_org_id),
        do: {:ok, %{require_directory_email_match: true, personal_im_attribution_suffix: false}}
    end

    :persistent_term.put({StrictTeamWorkspaces, :org_id}, org_id)
    prev_ws = SystemsRuntime.get_env(:salix_agent, :workspaces_mod)
    prev_bridge = SystemsRuntime.get_env(:comma_core, :cft_bridge_mod)
    SystemsRuntime.put_env(:salix_agent, :workspaces_mod, StrictTeamWorkspaces)
    SystemsRuntime.put_env(:comma_core, :cft_bridge_mod, StrictCftBridge)

    on_exit(fn ->
      :persistent_term.erase({StrictTeamWorkspaces, :org_id})

      if prev_ws,
        do: SystemsRuntime.put_env(:salix_agent, :workspaces_mod, prev_ws),
        else: SystemsRuntime.delete_env(:salix_agent, :workspaces_mod)

      if prev_bridge,
        do: SystemsRuntime.put_env(:comma_core, :cft_bridge_mod, prev_bridge),
        else: SystemsRuntime.delete_env(:comma_core, :cft_bridge_mod)
    end)

    owner = "comma_user|usr_lin"

    acting = %{
      "group_id" => ctx.group_id,
      "personal_im" => true,
      "trusted_origin" => %{
        "principal_ref" => %{"kind" => "comma_user", "subject_id" => "usr_lin"}
      }
    }

    for provider <- ~w(feishu lark) do
      # browser_oauth member binding is hidden and member_connect? is false.
      sign_in!(ctx, provider, "member", %{
        "owner" => owner,
        "comma_member" => %{"user_id" => "usr_lin", "workspace_id" => "ws_1"},
        "app_source" => %{"kind" => "tenant_oauth_app"},
        "verification_method" => "browser_oauth"
      })

      assert {:ok, []} = IMUserAccounts.list(provider, ctx.group_id, acting)
      refute IMUserAccounts.member_connect?(provider, ctx.group_id)

      # Re-signing with device_directory_email restores visibility and member_connect?.
      sign_in!(ctx, provider, "member", %{
        "owner" => owner,
        "comma_member" => %{"user_id" => "usr_lin", "workspace_id" => "ws_1"},
        "app_source" => %{"kind" => "tenant_oauth_app"},
        "verification_method" => "device_directory_email"
      })

      assert {:ok, [%{"alias" => member_alias}]} =
               IMUserAccounts.list(provider, ctx.group_id, acting)

      assert member_alias == "#{provider}-member"
      assert IMUserAccounts.member_connect?(provider, ctx.group_id)
    end

    # Bridge unavailable (:bft_subsystem_unavailable) also fails closed for browser_oauth.
    defmodule UnavailableCftBridge do
      def member_im_policy(_org_id), do: {:error, :bft_subsystem_unavailable}
    end

    SystemsRuntime.put_env(:comma_core, :cft_bridge_mod, UnavailableCftBridge)

    for provider <- ~w(feishu lark) do
      sign_in!(ctx, provider, "member", %{
        "owner" => owner,
        "comma_member" => %{"user_id" => "usr_lin", "workspace_id" => "ws_1"},
        "app_source" => %{"kind" => "tenant_oauth_app"},
        "verification_method" => "browser_oauth"
      })

      assert {:ok, []} = IMUserAccounts.list(provider, ctx.group_id, acting)
      refute IMUserAccounts.member_connect?(provider, ctx.group_id)
    end
  end

  test "personal_im Slack accepts sole-owner comma_member binding with owner: nil and rejects unowned, mismatched, or non-Slack",
       ctx do
    defmodule SlackCommaMemberWorkspaces do
      def sole_owner_identity(_group_id),
        do: {:ok, %{user_id: "usr_lin", workspace_id: "ws_lin"}}
    end

    prev_ws = SystemsRuntime.get_env(:salix_agent, :workspaces_mod)
    SystemsRuntime.put_env(:salix_agent, :workspaces_mod, SlackCommaMemberWorkspaces)

    on_exit(fn ->
      if prev_ws,
        do: SystemsRuntime.put_env(:salix_agent, :workspaces_mod, prev_ws),
        else: SystemsRuntime.delete_env(:salix_agent, :workspaces_mod)
    end)

    lin_acting = %{
      "group_id" => ctx.group_id,
      "personal_im" => true,
      "trusted_origin" => %{
        "principal_ref" => %{"kind" => "comma_user", "subject_id" => "usr_lin"}
      }
    }

    other_acting = %{
      "group_id" => ctx.group_id,
      "personal_im" => true,
      "trusted_origin" => %{
        "principal_ref" => %{"kind" => "comma_user", "subject_id" => "usr_alex"}
      }
    }

    # Matching Plugins-UI Slack connection (owner: nil, comma_member matches sole owner)
    conn_ok = "conn-" <> SystemsRuntime.Proc.uuid()

    :ok =
      SalixStore.OAuth.put(conn_ok, %{
        "connection_id" => conn_ok,
        "tenant" => ctx.tenant_id,
        "provider" => "slack",
        "owner" => nil,
        "comma_member" => %{"user_id" => "usr_lin", "workspace_id" => "ws_lin"},
        "access_token" => "xoxp-comma-member-token",
        "slack_user_token" => "xoxp-comma-member-token",
        "expires_at" => SystemsClock.system_time(:millisecond) + 86_400_000,
        "provider_account_id" => "U0LIN",
        "provider_account_name" => "Lin",
        "status" => "active"
      })

    {:ok, _, _} =
      Salix.Control.OAuthBindings.put(ctx.tenant_id, ctx.group_id, "slack", "slack", conn_ok)

    # Unowned Slack connection (owner: nil, comma_member: nil) must stay hidden
    conn_unowned = "conn-" <> SystemsRuntime.Proc.uuid()

    :ok =
      SalixStore.OAuth.put(conn_unowned, %{
        "connection_id" => conn_unowned,
        "tenant" => ctx.tenant_id,
        "provider" => "slack",
        "owner" => nil,
        "access_token" => "xoxp-unowned-token",
        "expires_at" => SystemsClock.system_time(:millisecond) + 86_400_000,
        "status" => "active"
      })

    {:ok, _, _} =
      Salix.Control.OAuthBindings.put(
        ctx.tenant_id,
        ctx.group_id,
        "slack",
        "slack-shared",
        conn_unowned
      )

    # Mismatched workspace_id in comma_member must stay hidden
    conn_wrong_ws = "conn-" <> SystemsRuntime.Proc.uuid()

    :ok =
      SalixStore.OAuth.put(conn_wrong_ws, %{
        "connection_id" => conn_wrong_ws,
        "tenant" => ctx.tenant_id,
        "provider" => "slack",
        "owner" => nil,
        "comma_member" => %{"user_id" => "usr_lin", "workspace_id" => "ws_other"},
        "access_token" => "xoxp-wrong-ws-token",
        "expires_at" => SystemsClock.system_time(:millisecond) + 86_400_000,
        "status" => "active"
      })

    {:ok, _, _} =
      Salix.Control.OAuthBindings.put(
        ctx.tenant_id,
        ctx.group_id,
        "slack",
        "slack-wrong-ws",
        conn_wrong_ws
      )

    # Feishu binding with owner: nil and comma_member must still be refused
    conn_feishu = "conn-" <> SystemsRuntime.Proc.uuid()

    :ok =
      SalixStore.OAuth.put(conn_feishu, %{
        "connection_id" => conn_feishu,
        "tenant" => ctx.tenant_id,
        "provider" => "feishu",
        "owner" => nil,
        "comma_member" => %{"user_id" => "usr_lin", "workspace_id" => "ws_lin"},
        "access_token" => "u-feishu-unowned",
        "expires_at" => SystemsClock.system_time(:millisecond) + 86_400_000,
        "status" => "active"
      })

    {:ok, _, _} =
      Salix.Control.OAuthBindings.put(
        ctx.tenant_id,
        ctx.group_id,
        "feishu",
        "feishu-member",
        conn_feishu
      )

    assert {:ok, [%{"alias" => "slack"}]} = IMUserAccounts.list("slack", ctx.group_id, lin_acting)

    assert {:ok, "xoxp-comma-member-token"} =
             IMUserAccounts.access_token(
               "slack",
               "SLACK_USER_TOKEN",
               ctx.router_id,
               "slack",
               lin_acting
             )

    assert {:error, :not_found} =
             IMUserAccounts.access_token(
               "slack",
               "SLACK_USER_TOKEN",
               ctx.router_id,
               "slack-shared",
               lin_acting
             )

    assert {:error, :not_found} =
             IMUserAccounts.access_token(
               "slack",
               "SLACK_USER_TOKEN",
               ctx.router_id,
               "slack-wrong-ws",
               lin_acting
             )

    assert {:ok, []} = IMUserAccounts.list("slack", ctx.group_id, other_acting)
    assert {:ok, []} = IMUserAccounts.list("feishu", ctx.group_id, lin_acting)
  end

  test "personal WS allows external IM turns to list owner accounts", ctx do
    defmodule CrossChannelPersonalWorkspaces do
      def get_by_group(_group_id), do: {:ok, %{"kind" => "standard", "status" => "active"}}
      def sole_owner_user_id(_group_id), do: {:ok, "usr_lin"}

      def sole_owner_identity(_group_id),
        do: {:ok, %{user_id: "usr_lin", workspace_id: "ws_lin"}}
    end

    defmodule CrossChannelTeamWorkspaces do
      def get_by_group(_group_id), do: {:ok, %{"kind" => "team", "status" => "active"}}
      def sole_owner_user_id(_group_id), do: {:ok, "usr_lin"}

      def sole_owner_identity(_group_id),
        do: {:ok, %{user_id: "usr_lin", workspace_id: "ws_lin"}}
    end

    defmodule VerifiedOwnerPort do
      def personal_provider_user_owner?(_group_id, connect_id, subject_id, owner_user_id) do
        owner_user_id == "usr_lin" and
          {connect_id, subject_id} in [{"imc_wx", "wx_owner"}, {"imc_tg", "tg_owner"}]
      end
    end

    prev_ws = SystemsRuntime.get_env(:salix_agent, :workspaces_mod)
    prev_port = SystemsRuntime.get_env(:salix_agent, :personal_im_send_mod)
    SystemsRuntime.put_env(:salix_agent, :workspaces_mod, CrossChannelPersonalWorkspaces)
    SystemsRuntime.put_env(:salix_agent, :personal_im_send_mod, VerifiedOwnerPort)

    on_exit(fn ->
      if prev_ws,
        do: SystemsRuntime.put_env(:salix_agent, :workspaces_mod, prev_ws),
        else: SystemsRuntime.delete_env(:salix_agent, :workspaces_mod)

      if prev_port,
        do: SystemsRuntime.put_env(:salix_agent, :personal_im_send_mod, prev_port),
        else: SystemsRuntime.delete_env(:salix_agent, :personal_im_send_mod)
    end)

    owner = "comma_user|usr_lin"
    sign_in!(ctx, "feishu", "member", %{"owner" => owner})
    sign_in!(ctx, "lark", "member", %{"owner" => owner})

    conn_slack = "conn-" <> SystemsRuntime.Proc.uuid()

    :ok =
      SalixStore.OAuth.put(conn_slack, %{
        "connection_id" => conn_slack,
        "tenant" => ctx.tenant_id,
        "provider" => "slack",
        "owner" => nil,
        "comma_member" => %{"user_id" => "usr_lin", "workspace_id" => "ws_lin"},
        "access_token" => "xoxp-wx-slack",
        "slack_user_token" => "xoxp-wx-slack",
        "expires_at" => SystemsClock.system_time(:millisecond) + 86_400_000,
        "provider_account_id" => "U0LIN",
        "provider_account_name" => "Lin",
        "status" => "active"
      })

    {:ok, _, _} =
      OAuthBindings.put(ctx.tenant_id, ctx.group_id, "slack", "slack", conn_slack)

    wechat_acting = %{
      "group_id" => ctx.group_id,
      "personal_im" => true,
      "trusted_origin" => %{
        "provider" => "wechat",
        "source_actor_type" => "provider_user",
        "provider_context" => %{"wechat_id" => "wx_owner"},
        "principal_ref" => %{"connect_id" => "imc_wx", "subject_id" => "wx_owner"}
      }
    }

    other_acting = %{
      "group_id" => ctx.group_id,
      "personal_im" => true,
      "trusted_origin" => %{
        "principal_ref" => %{"kind" => "comma_user", "subject_id" => "usr_alex"}
      }
    }

    nobody_acting = %{"group_id" => ctx.group_id, "personal_im" => true}

    stranger_dm_acting = %{
      "group_id" => ctx.group_id,
      "personal_im" => true,
      "trusted_origin" => %{
        "provider" => "telegram",
        "source_actor_type" => "provider_user",
        "provider_context" => %{"chat_type" => "private"},
        "principal_ref" => %{"connect_id" => "imc_tg", "subject_id" => "tg_stranger"}
      }
    }

    missing_chat_type_acting = %{
      "group_id" => ctx.group_id,
      "personal_im" => true,
      "trusted_origin" => %{
        "provider" => "telegram",
        "source_actor_type" => "provider_user",
        "principal_ref" => %{"connect_id" => "imc_tg", "subject_id" => "tg_owner"}
      }
    }

    mpim_acting = %{
      "group_id" => ctx.group_id,
      "personal_im" => true,
      "trusted_origin" => %{
        "provider" => "slack",
        "source_actor_type" => "provider_user",
        "provider_context" => %{"channel_type" => "mpim"},
        "principal_ref" => %{"connect_id" => "imc_sl", "subject_id" => "sl_owner"}
      }
    }

    no_origin_provider_acting = %{
      "group_id" => ctx.group_id,
      "personal_im" => true,
      "person" => "provider_user|imc_wx|wx_owner"
    }

    group_chat_acting = %{
      "group_id" => ctx.group_id,
      "personal_im" => true,
      "trusted_origin" => %{
        "provider" => "telegram",
        "source_actor_type" => "provider_user",
        "provider_context" => %{"chat_type" => "group"},
        "principal_ref" => %{"connect_id" => "imc_tg", "subject_id" => "tg_stranger"}
      }
    }

    channel_acting = %{
      "group_id" => ctx.group_id,
      "personal_im" => true,
      "trusted_origin" => %{
        "provider" => "slack",
        "source_actor_type" => "provider_user",
        "provider_context" => %{"channel_type" => "channel"},
        "principal_ref" => %{"connect_id" => "imc_sl", "subject_id" => "sl_stranger"}
      }
    }

    cases = [
      {"feishu", "feishu-member", "TOKEN", "token-member"},
      {"lark", "lark-member", "TOKEN", "token-member"},
      {"slack", "slack", "SLACK_USER_TOKEN", "xoxp-wx-slack"}
    ]

    for {provider, alias_name, env_key, expected_token} <- cases do
      assert {:ok, [%{"alias" => ^alias_name}]} =
               IMUserAccounts.list(provider, ctx.group_id, wechat_acting)

      assert {:ok, ^expected_token} =
               IMUserAccounts.access_token(
                 provider,
                 env_key,
                 ctx.router_id,
                 alias_name,
                 wechat_acting
               )

      for denied <- [
            other_acting,
            nobody_acting,
            group_chat_acting,
            channel_acting,
            stranger_dm_acting,
            missing_chat_type_acting,
            mpim_acting,
            no_origin_provider_acting
          ] do
        assert {:ok, []} = IMUserAccounts.list(provider, ctx.group_id, denied)

        assert {:error, :not_found} =
                 IMUserAccounts.access_token(
                   provider,
                   env_key,
                   ctx.router_id,
                   alias_name,
                   denied
                 )
      end
    end

    SystemsRuntime.put_env(:salix_agent, :workspaces_mod, CrossChannelTeamWorkspaces)

    for {provider, alias_name, env_key, _expected_token} <- cases do
      assert {:ok, []} = IMUserAccounts.list(provider, ctx.group_id, wechat_acting)

      assert {:error, :not_found} =
               IMUserAccounts.access_token(
                 provider,
                 env_key,
                 ctx.router_id,
                 alias_name,
                 wechat_acting
               )
    end
  end
end
