defmodule SalixAgent.AppStoreConnect.TaskTriggerTest do
  use SystemsClock.Case, async: false
  use SalixAgent.TestSupport.Settle

  alias SalixAgent.AppStoreConnect.{Account, TaskTrigger}
  alias SalixStore.{Ids, Repo}

  setup do
    tenant = Ids.new_tenant_id()
    group = Ids.new_group_id(tenant)

    on_exit(fn ->
      _ = Repo.query("DELETE FROM asc_aso_nudges WHERE tenant_id = $1", [tenant])

      _ =
        Repo.query("DELETE FROM asc_retired_scopes WHERE scope_key IN ($1, $2)", [
          "tenant:" <> tenant,
          "group:" <> group
        ])
    end)

    %{tenant: tenant, group: group}
  end

  test "skips non-iOS tasks" do
    assert {:skip, :not_ios_task} =
             TaskTrigger.evaluate(%{
               "repo" => "AFK-surf/backend",
               "title" => "feat: add billing webhook",
               "files" => ["lib/billing/webhook.ex", "test/webhook_test.exs"]
             })
  end

  test "classifies release_prep, localization_change, first_ios_repo, and user_facing_feature" do
    assert {:suggest, %{trigger_kind: "release_prep", repo_key: "AFK-surf/ios-app"}} =
             TaskTrigger.evaluate(%{
               "repo" => "AFK-surf/ios-app",
               "title" => "Bump version to 2.4.0 for App Store release",
               "files" => ["App/Info.plist", "App.xcodeproj/project.pbxproj"],
               "version_changed" => true
             })

    assert {:suggest, %{trigger_kind: "localization_change"}} =
             TaskTrigger.evaluate(%{
               "repo" => "AFK-surf/ios-app",
               "title" => "Add Japanese and Korean translations",
               "files" => ["App/Localizable.xcstrings"]
             })

    assert {:suggest, %{trigger_kind: "first_ios_repo"}} =
             TaskTrigger.evaluate(%{
               "repo" => "AFK-surf/new-ios-app",
               "title" => "Initial SwiftUI app scaffold",
               "files" => ["Package.swift", "Sources/App.swift"],
               "first_ios_repo" => true
             })

    assert {:suggest, %{trigger_kind: "user_facing_feature"}} =
             TaskTrigger.evaluate(%{
               "repo" => "AFK-surf/ios-app",
               "title" => "feat: add interactive Live Activity widget",
               "files" => ["App/Widgets/SessionLiveActivity.swift"]
             })
  end

  test "filters out trivial bugfixes, refactors, and test-only iOS changes" do
    assert {:skip, :low_signal_change} =
             TaskTrigger.evaluate(%{
               "repo" => "AFK-surf/ios-app",
               "title" => "fix: guard nil crash in cache helper",
               "files" => ["App/Core/CacheHelper.swift"]
             })

    assert {:skip, :low_signal_change} =
             TaskTrigger.evaluate(%{
               "repo" => "AFK-surf/ios-app",
               "title" => "refactor: clean up internal networking helpers",
               "files" => ["App/Networking/HTTPClient.swift"]
             })

    assert {:skip, :low_signal_change} =
             TaskTrigger.evaluate(%{
               "repo" => "AFK-surf/ios-app",
               "title" => "Add unit tests for parser",
               "files" => ["Tests/ParserTests.swift"]
             })

    # Low-signal prefixes beat localization/release file heuristics and never burn cooldown
    assert {:skip, :low_signal_change} =
             TaskTrigger.evaluate(%{
               "repo" => "AFK-surf/ios-app",
               "title" => "fix: crash on missing string key",
               "files" => ["App/Localizable.strings"]
             })

    assert {:skip, :low_signal_change} =
             TaskTrigger.evaluate(%{
               "repo" => "AFK-surf/ios-app",
               "title" => "fix: typo before release",
               "files" => ["App/Info.plist"]
             })

    assert {:skip, :low_signal_change} =
             TaskTrigger.evaluate(%{
               "repo" => "AFK-surf/ios-app",
               "title" => "Add cache class",
               "files" => ["App.xcodeproj/project.pbxproj", "App/Core/Cache.swift"]
             })

    assert {:skip, :low_signal_change} =
             TaskTrigger.evaluate(%{
               "repo" => "AFK-surf/ios-app",
               "title" => "perf: optimize image decoding",
               "files" => ["App/Views/FeedView.swift"]
             })
  end

  test "skips nudge recording when scope is retired", %{tenant: tenant, group: group} do
    assert :ok = Account.retire_group_in_tx(tenant, group)

    assert {:skip, :scope_retired} =
             TaskTrigger.check_and_record_nudge(
               tenant,
               group,
               "AFK-surf/ios-app",
               "release_prep",
               task_id: "task-retired"
             )

    {:ok, %{rows: [[count]]}} =
      Repo.query(
        "SELECT count(*) FROM asc_aso_nudges WHERE tenant_id = $1 AND group_id = $2",
        [tenant, group]
      )

    assert count == 0
  end

  test "enforces 7-day cooldown per (tenant, group, repo_key, trigger_kind) using SystemsClock",
       %{tenant: tenant, group: group} do
    assert {:ok, :allowed} =
             TaskTrigger.check_and_record_nudge(
               tenant,
               group,
               "AFK-surf/ios-app",
               "release_prep",
               task_id: "task-1"
             )

    # Immediate repeat hits cooldown
    assert {:ok, :cooldown, %DateTime{} = next_allowed_at} =
             TaskTrigger.check_and_record_nudge(
               tenant,
               group,
               "AFK-surf/ios-app",
               "release_prep",
               task_id: "task-2"
             )

    assert DateTime.compare(next_allowed_at, SystemsClock.utc_now()) == :gt

    # Different trigger_kind on same repo is independent
    assert {:ok, :allowed} =
             TaskTrigger.check_and_record_nudge(
               tenant,
               group,
               "AFK-surf/ios-app",
               "localization_change",
               task_id: "task-3"
             )

    # Advance 6 days -> still in cooldown
    SystemsClock.advance(6 * 24 * 60 * 60 * 1_000)

    assert {:ok, :cooldown, _} =
             TaskTrigger.check_and_record_nudge(
               tenant,
               group,
               "AFK-surf/ios-app",
               "release_prep",
               task_id: "task-4"
             )

    # Advance remaining 1 day + 1 second -> allowed again
    SystemsClock.advance((24 * 60 * 60 + 1) * 1_000)

    assert {:ok, :allowed} =
             TaskTrigger.check_and_record_nudge(
               tenant,
               group,
               "AFK-surf/ios-app",
               "release_prep",
               task_id: "task-5"
             )
  end

  test "detects bilingual post-launch iOS Tasks even without explicit changed files" do
    assert {:suggest, zh_launch} =
             TaskTrigger.evaluate(%{
               "title" => "iOS 1.2 App Store 上架后检查",
               "summary" => "新版本已经审核通过并上架，检查首日反馈",
               "repo" => "AFK-surf/comma-ios"
             })

    assert zh_launch.trigger_kind == "post_launch"
    assert zh_launch.repo_key == "AFK-surf/comma-ios"
    assert Enum.any?(zh_launch.suggested_actions, &String.contains?(&1, "Comma Browser sign-in"))
    refute Enum.any?(zh_launch.suggested_actions, &String.contains?(&1, "manual keys"))

    assert {:suggest, en_launch} =
             TaskTrigger.evaluate(%{
               "title" => "iOS app went live on the App Store",
               "summary" => "v2.0 is now Ready for Sale",
               "repo" => "AFK-surf/comma-ios"
             })

    assert en_launch.trigger_kind == "post_launch"

    assert {:suggest, flag_launch} =
             TaskTrigger.evaluate(%{
               "title" => "Shipped v1.5",
               "is_ios_repo" => true,
               "post_launch" => true
             })

    assert flag_launch.trigger_kind == "post_launch"
  end
end
