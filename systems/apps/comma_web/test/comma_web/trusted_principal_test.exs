defmodule CommaWeb.TrustedPrincipalTest do
  use ExUnit.Case, async: true

  alias CommaWeb.TrustedPrincipal
  alias SalixAgent.Principal
  alias SalixIM.ProviderPrincipalRef
  alias SalixStore.Ids

  describe "principal_ref" do
    test "names a person from a historical reference without a namespace" do
      assert_principal(
        %{
          "provider" => "slack",
          "principal_ref" => %{"connect_id" => "cn_1", "subject_id" => "U1"}
        },
        {:provider_user, "cn_1", "U1"}
      )

      assert_principal(
        %{"provider" => "internal", "principal_ref" => %{"subject_id" => "usr_1"}},
        {:comma_user, "usr_1"}
      )
    end

    test "names Comma and provider users from sealed references" do
      assert_principal(
        %{"provider" => "internal", "principal_ref" => seal("user", "internal")},
        {:comma_user, "member"}
      )

      for provider <- ~w(slack feishu lark) do
        ref = seal("provider_user", provider)

        assert_principal(
          %{"provider" => provider, "principal_ref" => ref},
          {:provider_user, "cn_1", "member"}
        )

        assert_principal(
          %{"provider" => "internal", "source_provider" => provider, "principal_ref" => ref},
          {:provider_user, "cn_1", "member"}
        )
      end
    end

    test "reads the sealed provider of a historical Conversation origin" do
      for provider <- ~w(slack feishu) do
        origin = %{"provider" => "internal", "principal_ref" => seal("provider_user", provider)}
        expected = {:provider_user, "cn_1", "member"}
        assert_principal(origin, expected)
        assert_principal(Map.put(origin, "source_actor_type", "provider_user"), expected)
      end
    end

    test "a historical provider actor has no Comma identity" do
      origin = %{
        "provider" => "internal",
        "source_actor_type" => "provider_user",
        "principal_ref" => %{"namespace" => "comma_user", "subject_id" => "member"}
      }

      assert_principal(origin, nil)
      assert_principal(Map.put(origin, "source_actor_type", "user"), {:comma_user, "member"})
    end

    test "rejects Comma references from an explicit external source" do
      ref = seal("user", "internal")

      for provider <- ~w(slack feishu bft) do
        assert_principal(%{"provider" => provider, "principal_ref" => ref}, nil)
      end

      for provider <- ["slack", nil] do
        assert_principal(
          %{"provider" => "internal", "source_provider" => provider, "principal_ref" => ref},
          nil
        )
      end
    end

    test "rejects a reference with an unsupported namespace or invalid provider binding" do
      ref = seal("provider_user", "slack")

      for invalid_ref <- [
            Map.put(ref, "namespace", "bft"),
            Map.put(ref, "namespace", "unknown_user"),
            Map.put(ref, "namespace", "feishu_user"),
            Map.put(ref, "namespace", ""),
            Map.delete(ref, "connect_id"),
            Map.put(ref, "connect_id", ""),
            Map.put(ref, "connect_id", "   "),
            Map.put(ref, "connect_id", 1),
            Map.put(ref, "connect_id", "cn|1")
          ] do
        assert_principal(%{"provider" => "slack", "principal_ref" => invalid_ref}, nil)
      end

      assert_principal(
        %{"provider" => "unknown", "principal_ref" => seal("provider_user", "unknown")},
        nil
      )

      assert_principal(
        %{"provider" => "internal", "source_provider" => "feishu", "principal_ref" => ref},
        nil
      )

      assert_principal(
        %{"provider" => "internal", "source_provider" => nil, "principal_ref" => ref},
        nil
      )

      for invalid_ref <- [
            Map.delete(ref, "connect_id"),
            Map.delete(ref, "subject_id"),
            Map.put(ref, "namespace", "bft_user"),
            Map.put(ref, "namespace", "unknown_user")
          ] do
        assert_principal(%{"provider" => "internal", "principal_ref" => invalid_ref}, nil)
      end

      assert_principal(
        %{
          "provider" => "internal",
          "source_actor_type" => "user",
          "participant_id" => "usr_1",
          "authority" => command("comma_user|usr_1"),
          "principal_ref" => Map.delete(ref, "connect_id")
        },
        nil
      )
    end

    test "a ref without a subject, or not a map, names nobody" do
      assert TrustedPrincipal.from_origin(%{"principal_ref" => %{"connect_id" => "cn_1"}}) == nil
      assert TrustedPrincipal.from_origin(%{"principal_ref" => %{"subject_id" => "  "}}) == nil
      assert TrustedPrincipal.from_origin(%{"principal_ref" => "comma_user|usr_1"}) == nil
    end
  end

  describe "unsealed identity fields are never a principal" do
    test "provider inbound without a principal_ref" do
      for origin <- [
            %{"provider" => "slack", "user_id" => "U1", "source_actor_type" => "provider_user"},
            %{"provider" => "feishu", "participant_id" => "usr_1", "source_actor_type" => "user"},
            %{"provider" => "slack", "authority" => command("comma_user|usr_1")},
            %{"participant_id" => "usr_1", "source_actor_type" => "user"}
          ] do
        assert TrustedPrincipal.from_origin(origin) == nil, inspect(origin)
      end
    end

    test "non-map origins" do
      assert TrustedPrincipal.from_origin(nil) == nil
      assert TrustedPrincipal.from_origin("comma_user|usr_1") == nil
      assert TrustedPrincipal.from_origin([{"principal_ref", %{"subject_id" => "usr_1"}}]) == nil
    end
  end

  describe "internal deliveries" do
    test "a person's message names its participant" do
      assert TrustedPrincipal.from_origin(%{
               "provider" => "internal",
               "participant_id" => "usr_1",
               "source_actor_type" => "user"
             }) == {:comma_user, "usr_1"}

      assert TrustedPrincipal.from_origin(%{
               "provider" => "internal",
               "participant_id" => "usr_1",
               "source_actor_type" => "agent",
               "authority" => command("comma_user|usr_1")
             }) == {:comma_user, "usr_1"}
    end

    test "agent and system posts name nobody" do
      for actor <- ["agent", "system", "provider_system", nil] do
        assert TrustedPrincipal.from_origin(%{
                 "provider" => "internal",
                 "participant_id" => "agt_1",
                 "source_actor_type" => actor
               }) == nil
      end
    end

    test "a sealed data block overrides a claimed user actor type" do
      for key <- ["authority"] do
        assert TrustedPrincipal.from_origin(%{
                 "provider" => "internal",
                 "participant_id" => "usr_1",
                 "source_actor_type" => "user",
                 key => %{"integrity" => "data"}
               }) == nil
      end
    end

    test "a sealed data block with atom keys also overrides a claimed user actor type" do
      for key <- [:authority] do
        origin = %{
          :provider => "internal",
          :participant_id => "usr_1",
          :source_actor_type => "user",
          key => %{integrity: "data"}
        }

        assert TrustedPrincipal.from_origin(origin) == nil
        refute TrustedPrincipal.human_authored?(origin)
      end
    end

    test "a person-authored delivery without a participant names nobody" do
      assert TrustedPrincipal.from_origin(%{
               "provider" => "internal",
               "participant_id" => " ",
               "source_actor_type" => "user"
             }) == nil
    end

    test "an organization command keeps only its sealed assigned agent" do
      base = %{"provider" => "internal", "meeting_preparation" => %{"id" => "m1"}}

      assert TrustedPrincipal.from_origin(Map.put(base, "authority", command("agent|agt_1"))) ==
               {:agent, "agt_1"}

      assert TrustedPrincipal.from_origin(
               base
               |> Map.put("authority", command("comma_user|usr_1"))
               |> Map.put("participant_id", "usr_1")
               |> Map.put("source_actor_type", "user")
             ) == nil

      assert TrustedPrincipal.from_origin(%{
               "provider" => "internal",
               "triage_investigation" => %{},
               "participant_id" => "usr_1",
               "source_actor_type" => "user"
             }) == nil
    end
  end

  describe "schedule and Loop deliveries" do
    test "act with the sealed creator's authority" do
      assert TrustedPrincipal.from_origin(%{
               "provider" => "schedule",
               "schedule_id" => "sch_1",
               "authority" => command("schedule|sch_1|comma_user|usr_1")
             }) == {:schedule, "sch_1", {:comma_user, "usr_1"}}

      assert TrustedPrincipal.from_origin(%{
               "provider" => "loop",
               "loop_id" => "lp_1",
               "authority" => command("schedule|loop:lp_1|provider_user|cn_1|U1")
             }) == {:schedule, "loop:lp_1", {:provider_user, "cn_1", "U1"}}
    end

    test "never take a person from unsealed fields" do
      for origin <- [
            %{"provider" => "schedule", "schedule_id" => "sch_1"},
            %{"provider" => "schedule", "creator" => "comma_user|usr_1"},
            %{"provider" => "loop", "participant_id" => "usr_1", "source_actor_type" => "user"},
            %{"provider" => "schedule", "authority" => command("comma_user|")},
            %{"provider" => "schedule", "authority" => command("schedule||comma_user|usr_1")},
            %{"provider" => "schedule", "authority" => command("owner|usr_1")},
            %{"provider" => "schedule", "authority" => "comma_user|usr_1"}
          ] do
        assert TrustedPrincipal.from_origin(origin) == nil, inspect(origin)
      end
    end
  end

  defp seal(actor, provider) do
    ProviderPrincipalRef.seal(%{
      "source_actor_type" => actor,
      "provider" => provider,
      "group_id" => Ids.new_group_id(Ids.new_tenant_id()),
      "subject_id" => "member",
      "connect_id" => "cn_1"
    })
  end

  defp assert_principal(origin, expected) do
    assert TrustedPrincipal.from_origin(origin) == expected, inspect(origin)
    assert Principal.from_origin(origin) == expected, inspect(origin)
  end

  defp command(principal), do: %{"integrity" => "command", "principal" => principal}
end
