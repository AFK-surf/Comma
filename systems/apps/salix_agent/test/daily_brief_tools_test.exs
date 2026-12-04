defmodule SalixAgent.DailyBriefToolsTest do
  use SystemsClock.Case, async: false

  alias SalixAgent.Tools.DailyBrief, as: DailyBriefTools

  defmodule OAuthStore do
    def agent_oauth_context("router"), do: {:ok, %{tenant: "tenant", group_id: "group"}}
  end

  # The product: records what the tool handed over.
  defmodule Product do
    def set_time(group_id, origin, brief, time) do
      owner = SystemsRuntime.get_env(:salix_agent, :daily_brief_test_owner)
      SystemsRuntime.Proc.send(owner, {:set_time, group_id, origin, brief, time})
      {:ok, %{"brief" => brief, "time" => time}}
    end

    def set_channel(group_id, origin, channel, mode) do
      owner = SystemsRuntime.get_env(:salix_agent, :daily_brief_test_owner)
      SystemsRuntime.Proc.send(owner, {:set_channel, group_id, origin, channel, mode})
      {:ok, %{"main_channels" => ["#ops"], "with_bot_messages" => ["#ops"]}}
    end

    def set_project(group_id, origin, term, mode) do
      owner = SystemsRuntime.get_env(:salix_agent, :daily_brief_test_owner)
      SystemsRuntime.Proc.send(owner, {:set_project, group_id, origin, term, mode})
      {:ok, %{"projects" => [term]}}
    end

    def set_profile(group_id, origin, kind, value, mode) do
      owner = SystemsRuntime.get_env(:salix_agent, :daily_brief_test_owner)
      SystemsRuntime.Proc.send(owner, {:set_profile, group_id, origin, kind, value, mode})
      {:ok, %{"role" => value, "duties" => [], "exclusions" => []}}
    end
  end

  setup do
    for {key, value} <- [
          oauth_store_mod: OAuthStore,
          daily_brief_mod: Product,
          daily_brief_test_owner: SystemsRuntime.Proc.self()
        ] do
      previous = SystemsRuntime.get_env(:salix_agent, key)
      SystemsRuntime.put_env(:salix_agent, key, value)

      on_exit(fn ->
        if previous,
          do: SystemsRuntime.put_env(:salix_agent, key, previous),
          else: SystemsRuntime.delete_env(:salix_agent, key)
      end)
    end

    :ok
  end

  test "the Router's request reaches the product with the signed origin, not text" do
    origin = %{"provider" => "slack", "provider_context" => %{"user_id" => "U1"}}

    assert DailyBriefTools.set_time(%{"brief" => "mine", "time" => "08:30"}, %{
             agent_id: "router",
             acting: {:person, origin, nil}
           }) == ~s({"brief":"mine","time":"08:30"})

    assert_received {:set_time, "group", ^origin, "mine", "08:30"}
  end

  test "a Feishu or Lark requester is named by their open id" do
    for provider <- ["feishu", "lark"] do
      origin = %{"provider" => provider, "provider_context" => %{"sender_open_id" => "ou_ann"}}

      assert DailyBriefTools.set_time(%{"brief" => "mine", "time" => "08:30"}, %{
               agent_id: "router",
               acting: {:person, origin, nil}
             }) == ~s({"brief":"mine","time":"08:30"})

      assert_received {:set_time, "group", ^origin, "mine", "08:30"}
    end

    ann = %{"provider" => "feishu", "provider_context" => %{"sender_open_id" => "ou_ann"}}
    ben = %{"provider" => "feishu", "provider_context" => %{"sender_open_id" => "ou_ben"}}

    assert_raise RuntimeError, ~r/requester_ambiguous/, fn ->
      DailyBriefTools.set_time(%{"brief" => "mine", "time" => "07:00"}, %{
        agent_id: "router",
        acting: :unnamed,
        trusted_origins: [ann, ben]
      })
    end
  end

  test "a turn several Slack users wrote in changes nothing" do
    alice = %{"provider" => "slack", "provider_context" => %{"user_id" => "UALICE"}}
    bob = %{"provider" => "slack", "provider_context" => %{"user_id" => "UBOB"}}

    assert_raise RuntimeError, ~r/requester_ambiguous/, fn ->
      DailyBriefTools.set_time(%{"brief" => "team", "time" => "07:00"}, %{
        agent_id: "router",
        acting: :unnamed,
        trusted_origins: [bob, alice]
      })
    end

    refute_received {:set_time, _, _, _, _}
  end

  test "a requester changes the channels and projects of their own brief" do
    origin = %{"provider" => "slack", "provider_context" => %{"user_id" => "U1"}}
    ctx = %{agent_id: "router", acting: {:person, origin, nil}}

    assert DailyBriefTools.set_channel(%{"channel" => "#ops", "mode" => "follow_with_bots"}, ctx) =~
             ~s("main_channels":["#ops"])

    assert_received {:set_channel, "group", ^origin, "#ops", "follow_with_bots"}

    assert DailyBriefTools.set_project(%{"term" => "Photon", "mode" => "add"}, ctx) ==
             ~s({"projects":["Photon"]})

    assert_received {:set_project, "group", ^origin, "Photon", "add"}

    assert DailyBriefTools.set_profile(
             %{"kind" => "role", "value" => "iOS Lead", "mode" => "add"},
             ctx
           ) =~ ~s("role":"iOS Lead")

    assert_received {:set_profile, "group", ^origin, "role", "iOS Lead", "add"}
  end
end
