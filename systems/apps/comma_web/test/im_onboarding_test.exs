defmodule CommaWeb.IMOnboardingTest do
  use Comma.DataCase, async: false
  import Comma.WorkspaceTestSupport

  alias Comma.{Accounts, OnboardingTasks}
  alias CommaWeb.{ChannelLinkTools, IMOnboarding}

  setup_all do
    unless SystemsRuntime.Proc.whereis(BillingCore.Repo) do
      start_supervised!(BillingCore.Repo)
    end

    Ecto.Adapters.SQL.Sandbox.mode(BillingCore.Repo, :manual)
    :ok
  end

  setup do
    billing_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(BillingCore.Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(billing_owner) end)
    :ok
  end

  defp create_user!(prefix) do
    {:ok, user} =
      Accounts.create_user(%{
        "email" => "#{prefix}-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test",
        "name" => "Lin Tester"
      })

    user
  end

  test "Telegram onboarding surfaces starter tasks with concrete service labels and inline actions" do
    user = create_user!("tg-starter")
    workspace = create_ready_workspace!(user)

    {:ok, text, buttons} =
      IMOnboarding.telegram_welcome(user, workspace, "en", include_help_hint: true)

    assert text =~ "Hey, I'm Comma"
    assert text =~ "Gmail"
    assert text =~ "Google Calendar"
    assert text =~ "No app needed"
    refute text =~ "Connect Google"
    refute text =~ "give me a name"
    assert text =~ "/help"

    assert Enum.any?(buttons, &String.starts_with?(Map.get(&1, "callback_data", ""), "ob:"))
    assert Enum.any?(buttons, &String.contains?(Map.get(&1, "url", ""), "/#/plugins"))
  end

  test "Telegram and Signal onboarding prioritize computer-discovered tasks when context exists" do
    user = create_user!("im-computer")
    workspace = create_ready_workspace!(user)
    session = %{"id" => "ses_im", "user_id" => user["id"], "scope" => "full"}

    {:ok, _} =
      OnboardingTasks.report_computer_context(user, session, workspace["id"], %{
        "device_name" => "Lin's MacBook Pro",
        "platform" => "macos",
        "installed_apps" => ["Slack", "Cursor"],
        "active_repos" => [
          %{"name" => "billing-api", "branch" => "main", "remote_host" => "github.com"}
        ],
        "recent_docs" => []
      })

    {:ok, tg_text, tg_buttons} = IMOnboarding.telegram_welcome(user, workspace, "zh-CN")
    assert tg_text =~ "Lin's MacBook Pro"
    assert tg_text =~ "billing-api"
    assert tg_text =~ "GitHub"
    assert Enum.any?(tg_buttons, &String.starts_with?(Map.get(&1, "callback_data", ""), "ob:"))

    {:ok, signal_text} =
      ChannelLinkTools.signal_bound(%{
        "tenant_id" => workspace["salix_tenant_id"],
        "group_id" => workspace["default_group_id"],
        "binding" => %{"display_name" => "Lin", "peer" => "+15550100"}
      })

    assert String.starts_with?(signal_text, "Signal is connected to Comma.")
    assert signal_text =~ "Lin's MacBook Pro"
    assert signal_text =~ "billing-api"
    assert "Signal 已连接到 Comma。" <> _ = IMOnboarding.signal_welcome(user, workspace, "zh-CN")
    assert "Signal 已连接到 Comma。" <> _ = IMOnboarding.default_signal_welcome("zh")
    assert "Signal is connected" <> _ = IMOnboarding.default_signal_welcome()
    assert signal_text =~ "/#/plugins"
  end

  test "Telegram connect prompt names the specific service required for a task" do
    user = create_user!("tg-prompt")

    task = %{
      "id" => "starter:inbox",
      "title" => "Triage my inbox & draft replies",
      "required_plugins" => [
        %{"id" => "google", "name" => "Gmail", "brand" => "google", "installed" => false}
      ]
    }

    assert IMOnboarding.needs_plugin?(task)
    {text, buttons} = IMOnboarding.telegram_connect_prompt(task, "en", user)
    assert text =~ "Gmail"
    refute text =~ "Connect Google"
    assert [%{"text" => "Connect Gmail", "url" => url}] = buttons
    assert url =~ "/#/plugins"
  end
end
