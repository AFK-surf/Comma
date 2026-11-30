defmodule CommaWeb.TrustedPrincipalTest do
  use ExUnit.Case, async: true

  alias CommaWeb.TrustedPrincipal

  describe "principal_ref" do
    test "names a provider user or a Comma user" do
      assert TrustedPrincipal.from_origin(%{
               "provider" => "slack",
               "principal_ref" => %{"connect_id" => "cn_1", "subject_id" => "U1"}
             }) == {:provider_user, "cn_1", "U1"}

      assert TrustedPrincipal.from_origin(%{"principal_ref" => %{"subject_id" => "usr_1"}}) ==
               {:comma_user, "usr_1"}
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

  defp command(principal), do: %{"integrity" => "command", "principal" => principal}
end
