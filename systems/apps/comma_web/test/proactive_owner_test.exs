defmodule CommaWeb.ProactiveOwnerTest do
  use SystemsClock.Case, async: true

  alias CommaWeb.{ProactiveCheck, ProactiveOwner}

  describe "ProactiveOwner fail-closed station row ownership" do
    test "device_owner_emails fails closed in shared workspaces (Alice vs Bob two-user isolation)" do
      :ok = Ecto.Adapters.SQL.Sandbox.checkout(Comma.Repo)

      shared_ws = %{
        "owner_user_id" => "usr_alice",
        "status" => "active",
        "default_group_id" => "grp_test",
        "members" => [%{"user_id" => "usr_alice", "role" => "owner"}, %{"user_id" => "usr_bob"}]
      }

      personal_ws = %{
        "owner_user_id" => "usr_alice",
        "status" => "active",
        "default_group_id" => "grp_test",
        "members" => [%{"user_id" => "usr_alice", "role" => "owner"}]
      }

      team_ws = %{
        "kind" => "team",
        "owner_user_id" => "usr_alice",
        "status" => "active",
        "default_group_id" => "grp_test",
        "members" => [%{"user_id" => "usr_alice", "role" => "owner"}]
      }

      refute ProactiveOwner.single_owner_workspace?(
               Comma.Workspaces.public(shared_ws),
               "usr_alice"
             )

      refute ProactiveOwner.single_owner_workspace?(
               Map.put(personal_ws, "home_group_id", "home"),
               "usr_alice"
             )

      refute ProactiveOwner.personal_workspace_owner?(shared_ws, "usr_alice")
      refute ProactiveOwner.personal_workspace_owner?(shared_ws, "usr_bob")
      refute ProactiveOwner.personal_workspace_owner?(personal_ws, "usr_bob")
      assert ProactiveOwner.personal_workspace_owner?(personal_ws, "usr_alice")
      refute ProactiveOwner.personal_workspace_owner?(team_ws, "usr_alice")

      assert ProactiveOwner.single_owner_workspace?(personal_ws, "usr_alice")
      assert ProactiveOwner.single_owner_workspace?(team_ws, "usr_alice")
      refute ProactiveOwner.single_owner_workspace?(team_ws, "usr_bob")
      refute ProactiveOwner.single_owner_workspace?(shared_ws, "usr_alice")

      assert ProactiveOwner.device_owner_emails("grp_team", "usr_alice", team_ws) == %{}

      # In a shared workspace, device_owner_emails must return %{} for both Alice and Bob,
      # so Bob's row on Bob's device never passes for Alice.
      alice_device_emails =
        ProactiveOwner.device_owner_emails("grp_shared", "usr_alice", shared_ws)

      assert alice_device_emails == %{}

      refute ProactiveOwner.single_owner_workspace?(%{personal_ws | "members" => []}, "usr_alice")

      in_memory_ws = %{
        "id" => "ws_in_memory",
        "owner_user_id" => "usr_alice",
        "kind" => "standard",
        "members" => [%{"user_id" => "usr_alice"}]
      }

      assert ProactiveOwner.single_owner_workspace?(in_memory_ws, "usr_alice")
      assert ProactiveOwner.personal_workspace_owner?(in_memory_ws, "usr_alice")

      refute ProactiveOwner.single_owner_workspace?(
               %{in_memory_ws | "members" => [%{"user_id" => "usr_alice", "role" => "member"}]},
               "usr_alice"
             )

      {:ok, db_owner} =
        Comma.Accounts.create_user(%{
          "email" => "prov-owner-#{SystemsRuntime.Proc.unique_integer([:positive])}@example.com"
        })

      tenant_id = SalixStore.Ids.new_tenant_id()
      prov_group = SalixStore.Ids.new_group_id(tenant_id)

      prov_row =
        Comma.Repo.insert!(%Comma.Data.Workspace{
          id: "wsp_prov_team_#{SystemsRuntime.Proc.unique_integer([:positive])}",
          owner_user_id: db_owner["id"],
          salix_tenant_id: tenant_id,
          salix_group_id: prov_group,
          group_generation: "prov-team-1",
          salix_router_agent_id: SalixStore.Ids.new_agent_id(prov_group),
          salix_worker_agent_id: SalixStore.Ids.new_agent_id(prov_group),
          billing_owner_id: "prov-team-1",
          name: "Provisioning Team",
          kind: "team",
          org_id: "org_prov_#{SystemsRuntime.Proc.unique_integer([:positive])}",
          status: "provisioning"
        })

      Comma.Repo.insert!(%Comma.Data.WorkspaceMembership{
        workspace_id: prov_row.id,
        user_id: db_owner["id"],
        role: "owner",
        status: "active"
      })

      assert Comma.Workspaces.sole_owner_user_id(prov_group) == {:ok, db_owner["id"]}
      assert {:ok, prov_ws} = Comma.Workspaces.get_by_group(prov_group)
      prov_public = Comma.Workspaces.public(prov_ws)

      refute ProactiveOwner.single_owner_workspace?(prov_public, db_owner["id"])

      refute ProactiveOwner.single_owner_workspace?(
               Map.delete(prov_public, "status"),
               db_owner["id"]
             )

      refute ProactiveOwner.single_owner_workspace?(
               Map.put(prov_public, "status", "ready"),
               db_owner["id"]
             )

      Comma.Repo.update!(Ecto.Changeset.change(prov_row, status: "suspended"))
      assert {:ok, suspended_ws} = Comma.Workspaces.get_by_group(prov_group)
      suspended_public = Comma.Workspaces.public(suspended_ws)
      refute ProactiveOwner.single_owner_workspace?(suspended_public, db_owner["id"])

      refute ProactiveOwner.single_owner_workspace?(
               Map.delete(suspended_public, "status"),
               db_owner["id"]
             )

      Comma.Repo.update!(Ecto.Changeset.change(prov_row, status: "active"))
      assert {:ok, active_ws} = Comma.Workspaces.get_by_group(prov_group)

      assert ProactiveOwner.single_owner_workspace?(
               Comma.Workspaces.public(active_ws),
               db_owner["id"]
             )
    end
  end

  describe "ProactiveCheck.sanitize_message_links/3" do
    test "keeps verified https URLs and strips unverified markdown, autolink, bare, non-https, or junk-body links" do
      matter = %{
        "url" => "https://github.com/AFK-surf/Cue/pull/5590",
        "relationship" => "authored_by_you",
        "excerpt" => "See https://dexweekly.example/issues/373",
        "linked" => [%{"url" => "https://developer.apple.com/testflight/help"}]
      }

      msg =
        "Check [PR #5590](https://github.com/AFK-surf/Cue/pull/5590), " <>
          "[DEX](https://dexweekly.example/issues/373), " <>
          "[Docs](https://developer.apple.com/testflight/help), " <>
          "[Phish](https://evil.example/steal), " <>
          "<https://evil.example/auto>, " <>
          "https://evil.example/bare, " <>
          "and [JS](javascript:alert(1))."

      cleaned = ProactiveCheck.sanitize_message_links(msg, matter)
      assert cleaned =~ "[PR #5590](https://github.com/AFK-surf/Cue/pull/5590)"
      assert cleaned =~ "[DEX](https://dexweekly.example/issues/373)"
      assert cleaned =~ "[Docs](https://developer.apple.com/testflight/help)"
      refute cleaned =~ "https://evil.example/steal"
      refute cleaned =~ "https://evil.example/auto"
      refute cleaned =~ "https://evil.example/bare"
      refute cleaned =~ "javascript:"
      assert cleaned =~ "Phish"
      assert cleaned =~ "and JS."

      # Verified bare URLs are preserved, while unverified bare URLs in junk mail are stripped.
      assert ProactiveCheck.sanitize_message_links(
               "Read https://dexweekly.example/issues/373 now.",
               matter
             ) == "Read https://dexweekly.example/issues/373 now."

      # Junk mail body URLs are never treated as verified links (markdown OR bare).
      junk = %{
        "url" => "https://mail.google.com/mail/u/0/#spam/j1",
        "relationship" => "in_your_junk_folder",
        "excerpt" => "Claim prize at https://phish.example/claim"
      }

      assert ProactiveCheck.sanitize_message_links(
               "Open [claim](https://phish.example/claim) or https://phish.example/claim now.",
               junk
             ) == "Open claim or now."
    end

    test "preserves verified bare URLs followed by sentence punctuation and strips trailing punctuation from inline excerpt URLs" do
      matter = %{
        "url" => "https://github.com/AFK-surf/Cue/pull/6102",
        "relationship" => "authored_by_you",
        "excerpt" =>
          "See https://docs.example.com/spec. Also check https://status.example.com/inc-7!"
      }

      assert ProactiveCheck.sanitize_message_links(
               "The PR is still open: https://github.com/AFK-surf/Cue/pull/6102.",
               matter
             ) == "The PR is still open: https://github.com/AFK-surf/Cue/pull/6102."

      assert ProactiveCheck.sanitize_message_links(
               "Read [the spec](https://docs.example.com/spec) and https://status.example.com/inc-7, then ignore https://evil.example/x.",
               matter
             ) ==
               "Read [the spec](https://docs.example.com/spec) and https://status.example.com/inc-7, then ignore."
    end

    test "preserves verified balanced-parenthesis Markdown and bare URLs while stripping unverified ones" do
      wiki = "https://en.wikipedia.org/wiki/Foo_(bar)"

      matter = %{
        "url" => wiki,
        "relationship" => "authored_by_you",
        "excerpt" => "Reference: #{wiki}"
      }

      assert ProactiveCheck.sanitize_message_links(
               "Check [Foo](https://en.wikipedia.org/wiki/Foo_(bar)) and https://en.wikipedia.org/wiki/Foo_(bar).",
               matter
             ) ==
               "Check [Foo](https://en.wikipedia.org/wiki/Foo_(bar)) and https://en.wikipedia.org/wiki/Foo_(bar)."

      assert ProactiveCheck.sanitize_message_links(
               "Ignore [Phish](https://evil.example/Foo_(bar)) and https://evil.example/Baz_(qux).",
               matter
             ) == "Ignore Phish and."
    end

    test "cleans dangling comma and empty parentheses left after stripping an unverified URL" do
      matter = %{
        "url" => "https://calendar.google.com/event?eid=abc",
        "relationship" => "your_recent_inbox_and_upcoming_events",
        "excerpt" => "Weekly sync at 11:00 Taipei"
      }

      assert ProactiveCheck.sanitize_message_links(
               "Sync starts soon (11:00 Taipei, https://unverified.example/meet).",
               matter
             ) == "Sync starts soon (11:00 Taipei)."

      assert ProactiveCheck.sanitize_message_links(
               "Join link (https://unverified.example/meet) ready.",
               matter
             ) == "Join link ready."

      # Verified URLs ending with () and normal code identifiers like retry() stay byte-untouched.
      api_url = "https://docs.example/api/run()"
      api_matter = Map.put(matter, "url", api_url)

      assert ProactiveCheck.sanitize_message_links(
               "Call retry() or see [run](#{api_url}).",
               api_matter
             ) == "Call retry() or see [run](#{api_url})."

      assert ProactiveCheck.sanitize_message_links(
               "Call retry() or see [run](#{api_url}) (https://unverified.example/bad).",
               api_matter
             ) == "Call retry() or see [run](#{api_url})."
    end
  end
end
