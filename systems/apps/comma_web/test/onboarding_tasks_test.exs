defmodule Comma.OnboardingTasksTest do
  use Comma.DataCase, async: false

  alias Comma.{Accounts, OnboardingTasks, Plugins}

  setup do
    unless SystemsRuntime.Proc.whereis(BillingCore.Repo), do: start_supervised!(BillingCore.Repo)
    owner = Ecto.Adapters.SQL.Sandbox.start_owner!(BillingCore.Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(owner) end)
    :ok
  end

  defp create_user!(prefix) do
    {:ok, user} =
      Accounts.create_user(%{
        "email" => "#{prefix}-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test",
        "name" => "Alex Tester"
      })

    user
  end

  test "returns pure-mobile starter tasks when no computer context was reported" do
    user = create_user!("mobile-only")
    workspace = create_ready_workspace!(user)
    session = %{"id" => "ses_mobile", "user_id" => user["id"], "scope" => "full"}

    assert {:ok, res} =
             OnboardingTasks.list_tasks(user, session, workspace["id"], locale: "en-US")

    assert res["source"] == "starter"
    assert res["device_name"] == nil
    assert length(res["tasks"]) >= 1
    assert Enum.any?(res["tasks"], &(&1["id"] == "starter:news" and &1["required_plugins"] == []))

    assert {:ok, zh} = OnboardingTasks.list_tasks(user, session, workspace["id"], locale: "zh-CN")
    assert zh["source"] == "starter"
    assert Enum.any?(zh["tasks"], &String.contains?(&1["title"], "科技"))
  end

  test "synthesizes computer-discovered tasks, filters sensitive docs, and isolates users" do
    alice = create_user!("alice-onboard")
    bob = create_user!("bob-onboard")
    workspace = create_ready_workspace!(alice)
    alice_session = %{"id" => "ses_alice", "user_id" => alice["id"], "scope" => "full"}
    bob_session = %{"id" => "ses_bob", "user_id" => bob["id"], "scope" => "full"}

    assert {:ok, %{"ok" => true, "observed_at" => observed_at}} =
             OnboardingTasks.report_computer_context(alice, alice_session, workspace["id"], %{
               "device_name" => "Alex’s MacBook Pro",
               "platform" => "macos",
               "installed_apps" => ["Slack", "Linear", "UnknownGame"],
               "active_repos" => [
                 %{
                   "name" => "my-saas-app",
                   "branch" => "feat/billing",
                   "remote_host" => "github.com",
                   "updated_at" => observed_at_hint()
                 }
               ],
               "recent_docs" => [
                 %{
                   "name" => "Q4-Launch-Plan.pdf",
                   "ext" => "pdf",
                   "updated_at" => observed_at_hint()
                 },
                 %{
                   "name" => "bank-passwords.txt",
                   "ext" => "txt",
                   "updated_at" => observed_at_hint()
                 }
               ]
             })

    assert is_integer(observed_at)

    assert {:ok, res} =
             OnboardingTasks.list_tasks(alice, alice_session, workspace["id"], locale: "en-US")

    assert res["source"] == "computer"
    assert res["device_name"] == "Alex’s MacBook Pro"
    assert res["observed_at"] == observed_at

    ids = Enum.map(res["tasks"], & &1["id"])
    assert "repo:my-saas-app" in ids
    refute Enum.any?(res["tasks"], &String.contains?(&1["title"], "bank-passwords"))

    repo_task = Enum.find(res["tasks"], &(&1["id"] == "repo:my-saas-app"))
    assert String.contains?(repo_task["reason"], "Alex’s MacBook Pro")
    assert String.contains?(repo_task["prompt"], "past 7 days")

    assert {:ok, zh_res} =
             OnboardingTasks.list_tasks(alice, alice_session, workspace["id"], locale: "zh-CN")

    zh_repo = Enum.find(zh_res["tasks"], &(&1["id"] == "repo:my-saas-app"))
    assert String.contains?(zh_repo["prompt"], "最近一周")
    refute String.contains?(zh_repo["reason"], "·")

    # Another user cannot read Alice's workspace or computer context
    assert {:error, _} = OnboardingTasks.list_tasks(bob, bob_session, workspace["id"])

    # Installing a plugin reflects immediately as installed: true in required_plugins
    case repo_task["required_plugins"] do
      [%{"id" => plugin_id} | _] ->
        assert {:ok, %{"installed" => true}} =
                 Plugins.install(alice, alice_session, workspace["id"], plugin_id)

        assert {:ok, refreshed} =
                 OnboardingTasks.list_tasks(alice, alice_session, workspace["id"])

        updated_repo = Enum.find(refreshed["tasks"], &(&1["id"] == "repo:my-saas-app"))
        assert hd(updated_repo["required_plugins"])["installed"] == true

      [] ->
        :ok
    end

    # Context expires cleanly after 7 days
    assert {:ok, expired} =
             OnboardingTasks.list_tasks(alice, alice_session, workspace["id"],
               locale: "en-US",
               now: observed_at + 8 * 24 * 3600
             )

    assert expired["source"] == "starter"
  end

  defp observed_at_hint, do: SystemsClock.system_time(:second) - 300
end
