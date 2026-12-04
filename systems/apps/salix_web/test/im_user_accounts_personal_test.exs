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
end
