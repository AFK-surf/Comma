defmodule SalixIM.Provider.LarkSuite.MemberCapabilityPolicyTest do
  use ExUnit.Case, async: false

  alias SalixIM.Provider.LarkSuite.Operations
  alias SalixStore.OAuth.LarkSuite.ScopeCatalog

  defmodule FakeWorkspaces do
    def get_by_group("grp-team"), do: {:ok, %{"kind" => "team", "org_id" => "org-1"}}
    def get_by_group("grp-personal"), do: {:ok, %{"kind" => "personal", "org_id" => nil}}
    def get_by_group(_), do: {:error, :not_found}
  end

  defmodule FakeCftBridge do
    def member_im_policy(_org_id) do
      case :persistent_term.get({__MODULE__, :mode}, :ok) do
        {:disabled, caps} ->
          {:ok,
           %{
             require_directory_email_match: false,
             personal_im_attribution_suffix: false,
             disabled_personal_im_capabilities: caps
           }}

        :unavailable ->
          {:error, :bft_subsystem_unavailable}
      end
    end
  end

  setup do
    prev_ws = SystemsRuntime.get_env(:salix_agent, :workspaces_mod)
    prev_cft = SystemsRuntime.get_env(:comma_core, :cft_bridge_mod)

    SystemsRuntime.put_env(:salix_agent, :workspaces_mod, FakeWorkspaces)
    SystemsRuntime.put_env(:comma_core, :cft_bridge_mod, FakeCftBridge)
    :persistent_term.put({FakeCftBridge, :mode}, {:disabled, []})

    on_exit(fn ->
      :persistent_term.erase({FakeCftBridge, :mode})

      if is_nil(prev_ws),
        do: SystemsRuntime.delete_env(:salix_agent, :workspaces_mod),
        else: SystemsRuntime.put_env(:salix_agent, :workspaces_mod, prev_ws)

      if is_nil(prev_cft),
        do: SystemsRuntime.delete_env(:comma_core, :cft_bridge_mod),
        else: SystemsRuntime.put_env(:comma_core, :cft_bridge_mod, prev_cft)
    end)

    :ok
  end

  test "every member operation declares a valid capability and ONLY list_accounts is :core" do
    controllable_caps = ScopeCatalog.capabilities()

    for provider <- ["feishu", "lark"] do
      assert Operations.capability(provider, "#{provider}.list_accounts") == :core
      assert Operations.capability(provider, "#{provider}.fetch_doc") == "docs_read"
      assert Operations.capability(provider, "#{provider}.update_doc") == "docs_write"
      assert Operations.capability(provider, "#{provider}.get_base") == "tables_read"
      assert Operations.capability(provider, "#{provider}.get_minute") == "meetings_read"
      assert Operations.capability(provider, "#{provider}.get_chat_history") == "im_read"

      core_apis =
        Operations.member_api_names(provider)
        |> Enum.filter(&(Operations.capability(provider, &1) == :core))

      assert core_apis == ["#{provider}.list_accounts"]

      for api <- Operations.member_api_names(provider),
          api != "#{provider}.list_accounts" do
        assert Operations.capability(provider, api) in controllable_caps,
               "expected #{api} to declare a controllable capability in ScopeCatalog.capabilities/0"
      end
    end
  end

  test "enforces disabled capabilities fail-closed on Team WS member_only connects while sparing bots and Personal WS" do
    team_member = %{"member_only" => true, "group_id" => "grp-team"}
    personal_member = %{"member_only" => true, "group_id" => "grp-personal"}
    bot_connect = %{"member_only" => false, "group_id" => "grp-team"}

    :persistent_term.put({FakeCftBridge, :mode}, {:disabled, ["docs_write", "im_read"]})

    for provider <- ["feishu", "lark"] do
      assert :ok ==
               Operations.check_member_capability(
                 provider,
                 team_member,
                 "#{provider}.list_accounts"
               )

      assert :ok ==
               Operations.check_member_capability(provider, team_member, "#{provider}.fetch_doc")

      assert {:error, msg1} =
               Operations.check_member_capability(provider, team_member, "#{provider}.update_doc")

      assert msg1 =~ "docs_write"

      assert {:error, msg2} =
               Operations.check_member_capability(provider, team_member, "#{provider}.list_chats")

      assert msg2 =~ "im_read"

      # Personal WS and non-member bot connects are unaffected
      assert :ok ==
               Operations.check_member_capability(
                 provider,
                 personal_member,
                 "#{provider}.update_doc"
               )

      assert :ok ==
               Operations.check_member_capability(provider, bot_connect, "#{provider}.update_doc")
    end

    # Org policy RPC failure -> fail closed for Team WS member_only, still allow :core
    :persistent_term.put({FakeCftBridge, :mode}, :unavailable)

    for provider <- ["feishu", "lark"] do
      assert :ok ==
               Operations.check_member_capability(
                 provider,
                 team_member,
                 "#{provider}.list_accounts"
               )

      assert {:error, msg} =
               Operations.check_member_capability(provider, team_member, "#{provider}.fetch_doc")

      assert msg =~ "unavailable"
    end
  end

  test "blocks bot connect (member_only: false) + account: <provider>-member when capability is disabled or policy unavailable" do
    :persistent_term.put(
      {FakeCftBridge, :mode},
      {:disabled, ["docs_write", "im_read", "meetings_read"]}
    )

    for {provider, mod} <- [
          {"feishu", SalixIM.Provider.Feishu},
          {"lark", SalixIM.Provider.Lark}
        ] do
      bot_connect = %{
        "connect_id" => "conn-bot-#{provider}",
        "group_id" => "grp-team",
        "provider" => provider,
        "member_only" => false,
        "status" => "connected",
        "credentials" => %{"app_id" => "cli_test", "app_secret" => "sec_test"}
      }

      member_alias = "#{provider}-member"

      # Adversarial bypass via bot connect + account: <provider>-member is blocked fail-closed
      for {api, cap} <- [
            {"#{provider}.update_doc", "docs_write"},
            {"#{provider}.get_chat_history", "im_read"},
            {"#{provider}.get_minute", "meetings_read"}
          ] do
        assert {:error, msg} =
                 mod.call("agent-1", bot_connect, api, %{"account" => member_alias})

        assert msg =~ cap
        assert msg =~ "organization policy disables"
      end

      # Bot app identity (no account / account: "app") and non-member accounts are unaffected
      assert :ok ==
               Operations.check_member_capability(
                 provider,
                 bot_connect,
                 "#{provider}.update_doc",
                 %{}
               )

      assert :ok ==
               Operations.check_member_capability(
                 provider,
                 bot_connect,
                 "#{provider}.update_doc",
                 %{"account" => "app"}
               )

      assert :ok ==
               Operations.check_member_capability(
                 provider,
                 bot_connect,
                 "#{provider}.update_doc",
                 %{"account" => "#{provider}-alice"}
               )
    end

    # When org policy RPC is unavailable, bot connect + account: <provider>-member fails closed
    :persistent_term.put({FakeCftBridge, :mode}, :unavailable)

    for {provider, mod} <- [
          {"feishu", SalixIM.Provider.Feishu},
          {"lark", SalixIM.Provider.Lark}
        ] do
      bot_connect = %{
        "connect_id" => "conn-bot-#{provider}",
        "group_id" => "grp-team",
        "provider" => provider,
        "member_only" => false,
        "status" => "connected",
        "credentials" => %{"app_id" => "cli_test", "app_secret" => "sec_test"}
      }

      assert {:error, msg} =
               mod.call("agent-1", bot_connect, "#{provider}.update_doc", %{
                 "account" => "#{provider}-member"
               })

      assert msg =~ "unavailable"
    end
  end
end
