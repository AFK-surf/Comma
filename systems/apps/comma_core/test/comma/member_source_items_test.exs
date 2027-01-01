defmodule Comma.MemberSourceItemsTest do
  use Comma.DataCase, async: false

  import Ecto.Query

  alias Comma.Data.{MemberSourceItem, RecommendationProfile, Workspace, WorkspaceMembership}
  alias Comma.{MemberSourceConsents, MemberSourceItems, OpenThreads, Repo}
  alias SalixStore.Ids

  test "a first recording is history, later arrivals and changes are pending once" do
    {profile, _workspace} = profile_fixture!()
    now = ~U[2026-09-24 08:00:00.000000Z]

    assert {:ok, %{new: 0, changed: 0}} =
             record(profile, %{"ca-mail" => [mail("a", "Weekly digest")]}, ["ca-mail"], now)

    refute MemberSourceItems.pending?(profile.id)

    assert {:ok, %{new: 1, changed: 1}} =
             record(
               profile,
               %{
                 "ca-mail" => [mail("a", "Weekly digest, now urgent"), mail("b", "Approve today")]
               },
               ["ca-mail"],
               DateTime.add(now, 900)
             )

    pending = Enum.sort_by(MemberSourceItems.pending(profile.id, 24), & &1.title)
    assert Enum.map(pending, & &1.title) == ["Mail a", "Mail b"]
    assert Enum.all?(pending, &(not &1.baseline))

    # An outcome settles only the version it judged.
    [first, second] = pending
    stale = %{second | fingerprint: "an older version"}
    :ok = MemberSourceItems.settle([first, stale], %{"outcome" => "quiet"})
    assert [%{id: id}] = MemberSourceItems.pending(profile.id, 24)
    assert id == second.id

    # An unusable judgment keeps the item waiting for a bounded number of tries.
    :ok = MemberSourceItems.settle([second], %{"outcome" => "retry", "attempts" => 1})
    assert [%{id: ^id}] = MemberSourceItems.pending(profile.id, 24)

    :ok =
      MemberSourceItems.settle([second], %{
        "outcome" => "retry",
        "attempts" => MemberSourceItems.judge_attempts()
      })

    assert MemberSourceItems.pending(profile.id, 24) == []
  end

  test "a judged item waits again from its next_at, a bounded number of times, and from its due_at" do
    {profile, _workspace} = profile_fixture!()
    now = ~U[2026-09-24 08:00:00.000000Z]
    assert {:ok, _} = record(profile, %{"ca-mail" => []}, ["ca-mail"], now)

    assert {:ok, %{new: 1}} =
             record(profile, %{"ca-mail" => [mail("a", "Review")]}, ["ca-mail"], now)

    [item] = MemberSourceItems.pending(profile.id, 24)
    clock = SystemsClock.system_time(:millisecond)

    waits? = fn attention ->
      :ok = MemberSourceItems.settle([item], attention)
      MemberSourceItems.pending?(profile.id)
    end

    # Not before its time.
    refute waits?.(%{"outcome" => "deferred", "next_at" => clock + 60_000, "rechecks" => 1})
    assert MemberSourceItems.next_wakeup_at(profile.id, clock) == clock + 60_000
    assert waits?.(%{"outcome" => "deferred", "next_at" => clock, "rechecks" => 1})
    assert MemberSourceItems.ready_followup_pending?(profile.id)

    # Legacy budget-deferred rows within 24h of changed_at still wake at next_at without a recheck cap.
    Repo.update_all(from(i in MemberSourceItem, where: i.id == ^item.id),
      set: [changed_at: DateTime.from_unix!(clock, :millisecond)]
    )

    refute waits?.(%{
             "outcome" => "deferred",
             "reason" => "notification_budget",
             "next_at" => clock + 60_000,
             "rechecks" => 4
           })

    assert MemberSourceItems.next_wakeup_at(profile.id, clock) == clock + 60_000

    assert waits?.(%{
             "outcome" => "deferred",
             "reason" => "notification_budget",
             "next_at" => clock,
             "rechecks" => 4
           })

    assert MemberSourceItems.ready_followup_pending?(profile.id)
    assert [%MemberSourceItem{id: id}] = MemberSourceItems.pending(profile.id, 24)
    assert id == item.id

    # Its own due time still wakes it, also when the judgment kept it quiet.
    assert waits?.(%{
             "outcome" => "deferred",
             "next_at" => clock + 60_000,
             "due_at" => clock
           })

    assert waits?.(%{"outcome" => "quiet", "due_at" => clock})
    refute waits?.(%{"outcome" => "quiet", "due_at" => clock + 60_000})
  end

  test "a full 1,200-byte record context keeps its scope, attachments and stable fingerprint" do
    {profile, _workspace} = profile_fixture!()
    now = ~U[2026-11-25 04:18:00.000000Z]

    full_text = "body: " <> String.duplicate("a", 1_194)
    assert byte_size(full_text) == 1_200

    item =
      mail("invite", "Apple Developer invite")
      |> Map.put("context", %{
        "scope" => "record_excerpt",
        "text" => full_text,
        "truncated" => true,
        "attachments" => "unread"
      })

    assert {:ok, %{new: 0, changed: 0}} =
             record(profile, %{"ca-mail" => [item]}, ["ca-mail"], now)

    refute MemberSourceItems.pending?(profile.id)

    [stored] = Repo.all(items(profile.id))
    assert stored.baseline == true
    assert stored.context["scope"] == "record_excerpt"
    assert stored.context["attachments"] == "unread"
    assert stored.context["text"] == full_text

    # Re-recording the same item alongside an unrelated new arrival keeps the
    # baseline item unchanged and leaves only the new arrival pending.
    later = DateTime.add(now, 900)

    assert {:ok, %{new: 1, changed: 0}} =
             record(
               profile,
               %{"ca-mail" => [item, mail("newer", "New mail")]},
               ["ca-mail"],
               later
             )

    assert [%{item_key: "newer"}] = MemberSourceItems.pending(profile.id, 24)
    assert Repo.get!(MemberSourceItem, stored.id).baseline == true
  end

  test "pre-v2 fingerprints rebase silently once without clearing baseline or attention" do
    {profile, _workspace} = profile_fixture!()
    now = ~U[2026-11-25 04:18:00.000000Z]

    base = mail("base", "Old baseline mail")
    quiet = mail("quiet", "Settled quiet mail")

    assert {:ok, %{new: 0, changed: 0}} =
             record(profile, %{"ca-mail" => [base]}, ["ca-mail"], now)

    assert {:ok, %{new: 1, changed: 0}} =
             record(profile, %{"ca-mail" => [base, quiet]}, ["ca-mail"], DateTime.add(now, 60))

    [quiet_row] = MemberSourceItems.pending(profile.id, 24)
    :ok = MemberSourceItems.settle([quiet_row], %{"outcome" => "quiet"})
    [base_row] = Repo.all(from(i in items(profile.id), where: i.item_key == "base"))

    # Simulate legacy unprefixed fingerprints from before the per-item context fix.
    legacy_fp = String.duplicate("a", 64)
    Repo.update_all(items(profile.id), set: [fingerprint: legacy_fp])

    # Re-collecting with expanded context rebases silently: changed == 0,
    # baseline and attention remain intact, and fingerprints upgrade to `v3:` <= 64 chars.
    expanded_base =
      Map.put(base, "context", %{
        "scope" => "record_excerpt",
        "text" => "body: expanded base",
        "truncated" => false
      })

    expanded_quiet =
      Map.put(quiet, "context", %{
        "scope" => "record_excerpt",
        "text" => "body: expanded quiet",
        "truncated" => false
      })

    later = DateTime.add(now, 900)

    assert {:ok, %{new: 0, changed: 0}} =
             record(profile, %{"ca-mail" => [expanded_base, expanded_quiet]}, ["ca-mail"], later)

    refute MemberSourceItems.pending?(profile.id)

    rebased_base = Repo.get!(MemberSourceItem, base_row.id)
    rebased_quiet = Repo.get!(MemberSourceItem, quiet_row.id)

    assert String.starts_with?(rebased_base.fingerprint, "v3:")
    assert byte_size(rebased_base.fingerprint) <= 64
    assert rebased_base.baseline == true
    assert rebased_base.changed_at == base_row.changed_at
    assert rebased_base.context["text"] == "body: expanded base"

    assert String.starts_with?(rebased_quiet.fingerprint, "v3:")
    assert rebased_quiet.attention == %{"outcome" => "quiet"}
    assert rebased_quiet.changed_at == quiet_row.changed_at
    assert rebased_quiet.context["text"] == "body: expanded quiet"

    # Once on `v3:`, a genuine edit on a non-Slack item triggers `changed: 1` immediately.
    edited_quiet =
      Map.put(expanded_quiet, "context", %{
        "scope" => "record_excerpt",
        "text" => "body: urgent follow-up",
        "truncated" => false
      })

    assert {:ok, %{new: 0, changed: 1}} =
             record(
               profile,
               %{"ca-mail" => [expanded_base, edited_quiet]},
               ["ca-mail"],
               DateTime.add(later, 900)
             )

    assert [%{item_key: "quiet"}] = MemberSourceItems.pending(profile.id, 24)
  end

  test "a new quote keeps the item's version and outcome" do
    {profile, _workspace} = profile_fixture!()
    now = ~U[2026-09-24 08:00:00.000000Z]
    assert {:ok, _} = record(profile, %{"ca-mail" => []}, ["ca-mail"], now)

    item = Map.put(mail("a", "Approve today"), "quote", %{"title" => "Mail a"})
    at = DateTime.add(now, 900)
    assert {:ok, %{new: 1}} = record(profile, %{"ca-mail" => [item]}, ["ca-mail"], at)

    assert [%{quote: %{"title" => "Mail a"}} = arrived] =
             MemberSourceItems.pending(profile.id, 24)

    :ok = MemberSourceItems.settle([arrived], %{"outcome" => "quiet"})

    # Observations and handled marks are keyed by the version, so display
    # text must not change it or send the item to consumers again.
    reworded = Map.put(item, "quote", %{"title" => "Mail a", "lines" => ["Approve today"]})
    at = DateTime.add(now, 1_800)

    assert {:ok, %{new: 0, changed: 0}} =
             record(profile, %{"ca-mail" => [reworded]}, ["ca-mail"], at)

    refute MemberSourceItems.pending?(profile.id)
    stored = Repo.get!(MemberSourceItem, arrived.id)
    assert stored.quote == %{"title" => "Mail a", "lines" => ["Approve today"]}

    assert {stored.fingerprint, stored.changed_at, stored.attention} ==
             {arrived.fingerprint, arrived.changed_at, %{"outcome" => "quiet"}}
  end

  test "adding or refreshing Slack channelName updates facts in place without changing fingerprint or re-screening" do
    {profile, _workspace} = profile_fixture!()
    now = ~U[2026-11-28 08:00:00.000000Z]
    assert {:ok, _} = record(profile, %{"ca-slack" => []}, ["ca-slack"], now)

    base = %{
      "item_key" => "slack-msg-1",
      "toolkit" => "slack",
      "url" => "https://afk-ai.slack.com/archives/C0BEVT4QPC7/p1795872000000100",
      "app" => "Slack",
      "title" => "comma 新的 tf 更新了",
      "excerpt" => "comma 新的 tf 更新了",
      "relationship" => "mentioned_you",
      "facts" => %{"ts" => "1795872000.000100"}
    }

    at = DateTime.add(now, 900)
    assert {:ok, %{new: 1}} = record(profile, %{"ca-slack" => [base]}, ["ca-slack"], at)
    assert [arrived] = MemberSourceItems.pending(profile.id, 24)
    :ok = MemberSourceItems.settle([arrived], %{"outcome" => "quiet"})

    named =
      base
      |> put_in(["facts", "channelName"], "comma-ios")
      |> put_in(["facts", "userNames"], %{"UOWNER" => "peng"})
      |> put_in(["facts", "channelNames"], %{"C0BEVT4QPC7" => "comma-ios"})
      |> put_in(["facts", "groupDm"], true)

    assert {:ok, %{new: 0, changed: 0}} =
             record(profile, %{"ca-slack" => [named]}, ["ca-slack"], DateTime.add(now, 1_800))

    refute MemberSourceItems.pending?(profile.id)
    stored = Repo.get!(MemberSourceItem, arrived.id)

    assert stored.facts == %{
             "ts" => "1795872000.000100",
             "channelName" => "comma-ios",
             "userNames" => %{"UOWNER" => "peng"},
             "channelNames" => %{"C0BEVT4QPC7" => "comma-ios"},
             "groupDm" => true
           }

    assert {stored.fingerprint, stored.changed_at, stored.attention} ==
             {arrived.fingerprint, arrived.changed_at, %{"outcome" => "quiet"}}

    # Adding or mutating `next`/`next_2` neighbors in Slack `search_neighbors`
    # context (including truncation fragments near the 1,200-byte boundary and
    # nil-to-next-only transitions) updates stored context without changing the
    # fingerprint or forcing re-screening, while legacy Slack `v3:` rows rebase
    # silently only when substantive content matches (preserving `_prior_fps`).
    long_prev = String.duplicate("x", 1_140)
    near_limit_before = "sender: alice\nprevious: {\"text\":\"#{long_prev}\"}"

    with_prev =
      Map.put(named, "context", %{
        "scope" => "search_neighbors",
        "text" => near_limit_before,
        "truncated" => false
      })

    assert {:ok, %{new: 0, changed: 1}} =
             record(profile, %{"ca-slack" => [with_prev]}, ["ca-slack"], DateTime.add(now, 2_400))

    assert [prev_row] = MemberSourceItems.pending(profile.id, 24)
    :ok = MemberSourceItems.settle([prev_row], %{"outcome" => "quiet"})

    # Simulate a legacy Slack `v3:` fingerprint written before `next`/`next_2` exclusion
    # with old `previous` before `previous_2` line order.
    legacy_slack_fp = "v3:" <> String.duplicate("c", 61)

    Repo.update_all(
      from(i in items(profile.id), where: i.id == ^prev_row.id),
      set: [
        fingerprint: legacy_slack_fp,
        context: %{
          "scope" => "search_neighbors",
          "text" => near_limit_before <> "\nnext: {\"text\":\"old\"}",
          "truncated" => false
        }
      ]
    )

    # Truncated fragment (`\nnex`) after the 1,200-byte cutoff must still match
    # and silently rebase the legacy Slack row while preserving `_prior_fps`.
    with_truncated_next =
      Map.put(named, "context", %{
        "scope" => "search_neighbors",
        "text" => near_limit_before <> "\nnex",
        "truncated" => true
      })

    assert {:ok, %{new: 0, changed: 0}} =
             record(
               profile,
               %{"ca-slack" => [with_truncated_next]},
               ["ca-slack"],
               DateTime.add(now, 2_700)
             )

    refute MemberSourceItems.pending?(profile.id)
    rebased_slack = Repo.get!(MemberSourceItem, prev_row.id)
    assert rebased_slack.fingerprint == prev_row.fingerprint
    assert rebased_slack.attention == %{"outcome" => "quiet"}
    assert legacy_slack_fp in (rebased_slack.provider_ids["_prior_fps"] || [])

    # Full `next`/`next_2` arrival updates stored context in place without re-screening.
    with_next =
      Map.put(named, "context", %{
        "scope" => "search_neighbors",
        "text" =>
          near_limit_before <>
            "\nnext: {\"text\":\"chatter 1\"}\nnext_2: {\"text\":\"chatter 2\"}",
        "truncated" => true
      })

    assert {:ok, %{new: 0, changed: 0}} =
             record(profile, %{"ca-slack" => [with_next]}, ["ca-slack"], DateTime.add(now, 3_000))

    refute MemberSourceItems.pending?(profile.id)
    stored_next = Repo.get!(MemberSourceItem, prev_row.id)
    assert stored_next.fingerprint == prev_row.fingerprint
    assert stored_next.attention == %{"outcome" => "quiet"}
    assert stored_next.context["text"] =~ "next: "

    # A legacy Slack row that ALSO changed substantively on first post-deploy
    # collection must NOT be swallowed as a silent rebase.
    Repo.update_all(
      from(i in items(profile.id), where: i.id == ^prev_row.id),
      set: [fingerprint: "v3:" <> String.duplicate("d", 61)]
    )

    edited_legacy = Map.put(with_next, "excerpt", "线上故障，请立即回滚")

    assert {:ok, %{new: 0, changed: 1}} =
             record(
               profile,
               %{"ca-slack" => [edited_legacy]},
               ["ca-slack"],
               DateTime.add(now, 3_300)
             )

    assert [%{item_key: "slack-msg-1"}] = MemberSourceItems.pending(profile.id, 24)

    # Empty context (nil) transitioning to next-only search_neighbors stays unchanged.
    no_sender = %{
      "item_key" => "slack-msg-no-sender",
      "toolkit" => "slack",
      "url" => "https://afk-ai.slack.com/archives/C0BEVT4QPC7/p1795872099000100",
      "app" => "Slack",
      "title" => "Ping",
      "excerpt" => "Ping",
      "relationship" => "mentioned_you",
      "facts" => %{"ts" => "1795872099.000100"}
    }

    assert {:ok, %{new: 1, changed: 0}} =
             record(
               profile,
               %{"ca-slack" => [edited_legacy, no_sender]},
               ["ca-slack"],
               DateTime.add(now, 3_600)
             )

    no_sender_row =
      Repo.get_by!(MemberSourceItem, profile_id: profile.id, item_key: "slack-msg-no-sender")

    :ok = MemberSourceItems.settle([no_sender_row], %{"outcome" => "quiet"})

    no_sender_with_next =
      Map.put(no_sender, "context", %{
        "scope" => "search_neighbors",
        "text" => "next: {\"text\":\"later\"}",
        "truncated" => false
      })

    assert {:ok, %{new: 0, changed: 0}} =
             record(
               profile,
               %{"ca-slack" => [edited_legacy, no_sender_with_next]},
               ["ca-slack"],
               DateTime.add(now, 3_900)
             )

    stored_no_sender = Repo.get!(MemberSourceItem, no_sender_row.id)
    assert stored_no_sender.fingerprint == no_sender_row.fingerprint
    assert stored_no_sender.attention == %{"outcome" => "quiet"}
    assert stored_no_sender.context["text"] == "next: {\"text\":\"later\"}"

    # Feishu/Lark channelName is also excluded from fingerprinting.
    assert {:ok, _} = record(profile, %{"ca-feishu" => []}, ["ca-feishu"], now)

    feishu_base = %{
      "item_key" => "feishu-msg-1",
      "toolkit" => "feishu",
      "url" => "https://applink.feishu.cn/client/chat/open?openChatId=oc_launch",
      "app" => "Feishu",
      "title" => "@Ada can you sign off?",
      "excerpt" => "@Ada can you sign off?",
      "relationship" => "mentioned_you",
      "facts" => %{}
    }

    assert {:ok, %{new: 1}} =
             record(
               profile,
               %{"ca-feishu" => [feishu_base]},
               ["ca-feishu"],
               DateTime.add(now, 2_700)
             )

    assert [feishu_arrived] = MemberSourceItems.pending(profile.id, 24)
    :ok = MemberSourceItems.settle([feishu_arrived], %{"outcome" => "quiet"})

    feishu_named = put_in(feishu_base, ["facts", "channelName"], "Launch")

    assert {:ok, %{new: 0, changed: 0}} =
             record(
               profile,
               %{"ca-feishu" => [feishu_named]},
               ["ca-feishu"],
               DateTime.add(now, 3_600)
             )

    refute MemberSourceItems.pending?(profile.id)
    feishu_stored = Repo.get!(MemberSourceItem, feishu_arrived.id)
    assert feishu_stored.facts == %{"channelName" => "Launch"}
    assert feishu_stored.fingerprint == feishu_arrived.fingerprint
  end

  test "backfilling Notion modifiedTime updates facts in place without changing fingerprint or re-screening" do
    {profile, _workspace} = profile_fixture!()
    now = ~U[2026-12-07 02:00:00.000000Z]
    assert {:ok, _} = record(profile, %{"ca-notion" => []}, ["ca-notion"], now)

    legacy = %{
      "item_key" => "notion-task-1",
      "toolkit" => "notion",
      "url" => "https://www.notion.so/task-1",
      "app" => "Notion",
      "title" => "Ship the guide",
      "excerpt" => "Ship the guide",
      "context" => %{
        "scope" => "record_excerpt",
        "text" => "role: Owner\nstatus: In progress\nlast_edited_time: 2026-12-06T12:00:00Z",
        "truncated" => false
      },
      "relationship" => "involves_you",
      "facts" => %{}
    }

    assert {:ok, %{new: 1}} =
             record(profile, %{"ca-notion" => [legacy]}, ["ca-notion"], DateTime.add(now, 900))

    assert [arrived] = MemberSourceItems.pending(profile.id, 24)
    :ok = MemberSourceItems.settle([arrived], %{"outcome" => "quiet"})
    refute MemberSourceItems.pending?(profile.id)

    backfilled = put_in(legacy, ["facts", "modifiedTime"], "2026-12-06T12:00:00Z")

    assert {:ok, %{new: 0, changed: 0}} =
             record(
               profile,
               %{"ca-notion" => [backfilled]},
               ["ca-notion"],
               DateTime.add(now, 1_800)
             )

    refute MemberSourceItems.pending?(profile.id)
    stored = Repo.get!(MemberSourceItem, arrived.id)
    assert stored.facts == %{"modifiedTime" => "2026-12-06T12:00:00Z"}

    assert {stored.fingerprint, stored.changed_at, stored.attention} ==
             {arrived.fingerprint, arrived.changed_at, %{"outcome" => "quiet"}}
  end

  test "an item waits only while its source's latest successful collection returns it" do
    {profile, _workspace} = profile_fixture!()
    now = ~U[2026-09-24 08:00:00.000000Z]
    at = &DateTime.add(now, &1 * 900)
    inbox = &record(profile, %{"ca-mail" => &1}, ["ca-mail"], &2)

    {:ok, _} = inbox.([mail("a", "Digest")], now)
    {:ok, _} = inbox.([mail("a", "Digest"), mail("b", "Approve today")], at.(1))
    assert [%{title: "Mail b"} = arrived] = MemberSourceItems.pending(profile.id, 24)

    # The member answered: the next collection no longer returns the mail.
    {:ok, _} = inbox.([mail("a", "Digest")], at.(2))
    refute MemberSourceItems.pending?(profile.id)

    assert {:error, :withdrawn} =
             MemberSourceItems.while_pending(arrived, fn -> flunk("told") end)

    # Returned again unchanged, it still waits for its first outcome.
    {:ok, _} = inbox.([mail("a", "Digest"), mail("b", "Approve today")], at.(3))
    assert [%{id: id}] = MemberSourceItems.pending(profile.id, 24)
    assert id == arrived.id

    # A failed read cannot confirm it, so it waits for a successful read.
    {:ok, _} =
      MemberSourceItems.record(
        profile.id,
        %{failed: %{"ca-mail" => %{"appId" => "gmail", "class" => "read", "message" => "503"}}},
        ["ca-mail"],
        at.(4)
      )

    refute MemberSourceItems.pending?(profile.id)
    {:ok, _} = inbox.([mail("a", "Digest"), mail("b", "Approve today")], at.(5))
    assert {:ok, :sent} = MemberSourceItems.while_pending(arrived, fn -> {:ok, :sent} end)

    # A changed version needs a new judgment; the judged version is withdrawn.
    {:ok, _} = inbox.([mail("a", "Digest"), mail("b", "Approve today by noon")], at.(6))

    assert {:error, :withdrawn} =
             MemberSourceItems.while_pending(arrived, fn -> flunk("told") end)

    assert [%{id: ^id}] = MemberSourceItems.pending(profile.id, 24)
  end

  test "items leave the pool when the source is removed, revoked, rebound or expired" do
    {profile, workspace} = profile_fixture!()
    user = %{"id" => profile.user_id}
    now = SystemsClock.utc_now()
    {:ok, :ok} = MemberSourceConsents.record(user, %{}, workspace.id, "gmail", "ca-mail")
    {:ok, :ok} = MemberSourceConsents.record(user, %{}, workspace.id, "slack", "ca-slack")

    collect = fn sources ->
      {:ok, _} =
        record(profile, Map.new(sources, &{&1, [mail(&1, "Item from " <> &1)]}), sources, now)
    end

    collect.(~w(ca-mail ca-slack ca-calendar))

    # A source the profile no longer enables loses its items on the next recording.
    collect.(~w(ca-mail ca-slack))
    assert sources(profile.id) == ~w(ca-mail ca-slack)

    # Another consented account of the toolkit is its own source; a
    # reconnection that replaces the account takes the old account's items.
    {:ok, :ok} = MemberSourceConsents.record(user, %{}, workspace.id, "gmail", "ca-mail-3")
    assert sources(profile.id) == ~w(ca-mail ca-slack)

    {:ok, :ok} =
      MemberSourceConsents.replace(user, %{}, workspace.id, "gmail", "ca-mail", "ca-mail-2")

    assert sources(profile.id) == ~w(ca-slack)

    :ok = MemberSourceConsents.forget_connection(workspace.id, "ca-slack")
    assert sources(profile.id) == []
    # Their states go too, so a reconnected account records a new baseline.
    assert MemberSourceItems.current(profile.id) == []

    collect.(~w(ca-mail-2))
    old = DateTime.add(now, -(MemberSourceItems.retention_days() * 86_400 + 60), :second)
    Repo.update_all(items(profile.id), set: [last_seen_at: old])
    assert MemberSourceItems.expire(now) == 1
    assert sources(profile.id) == []
  end

  test "an open thread keeps the owner's correction and leaves with its source" do
    {profile, workspace} = profile_fixture!()
    now = ~U[2026-11-01 08:00:00.000000Z]
    {:ok, _} = record(profile, %{"ca-slack" => []}, ["ca-slack"], now)

    thread = fn key, status, summary ->
      %{
        "thread_key" => key,
        "kind" => "promised",
        "status" => status,
        "summary" => summary,
        "url" => "https://team.slack.com/archives/C1/p1",
        "evidence_at" => now
      }
    end

    put = fn entries, opts ->
      OpenThreads.record(
        profile.id,
        "ca-slack",
        "slack",
        entries,
        Keyword.merge([now: now], opts)
      )
    end

    list = fn -> OpenThreads.list(profile.id, now) end

    # A thread first seen resolved is not recorded.
    assert {:ok, %{open: 2}} =
             put.(
               [
                 thread.("slack:C1/1.0", "open", "Send Lena the numbers"),
                 thread.("slack:C1/2.0", "resolved", "Done"),
                 thread.("slack:C1/3.0", "open", "Reply to Milo")
               ],
               []
             )

    [%{id: lena}] = Enum.filter(list.(), &(&1.thread_key == "slack:C1/1.0"))
    [%{id: milo}] = Enum.filter(list.(), &(&1.thread_key == "slack:C1/3.0"))

    # A later message in the same thread updates it.
    assert {:ok, %{open: 2}} =
             put.([thread.("slack:C1/1.0", "open", "Send Lena the Q3 numbers")], [])

    assert %{summary: "Send Lena the Q3 numbers"} = Enum.find(list.(), &(&1.id == lena))

    # Only the owner's profile corrects a thread, and a correction stands: the
    # extraction neither reopens nor rewrites it.
    {other, _} = profile_fixture!()
    assert {:error, :open_thread_not_found} = OpenThreads.set_status(other.id, lena, "dismissed")
    assert {:ok, _} = OpenThreads.set_status(profile.id, lena, "dismissed")
    assert {:ok, _} = OpenThreads.set_status(profile.id, milo, "resolved")

    assert {:ok, %{open: 0}} =
             put.(
               [
                 thread.("slack:C1/1.0", "open", "Again"),
                 thread.("slack:C1/3.0", "open", "Again")
               ],
               []
             )

    assert [%{status: "dismissed", summary: "Send Lena the Q3 numbers"}] =
             Enum.filter(list.(), &(&1.id == lena))

    assert [%{status: "resolved", summary: "Reply to Milo"}] =
             Enum.filter(list.(), &(&1.id == milo))

    # The profile's bound drops old uncorrected threads, never a correction.
    many = for n <- 1..45, do: thread.("slack:C2/#{n}.0", "open", "Item #{n}")
    assert {:ok, %{open: 40}} = put.(many, [])
    assert Enum.any?(list.(), &(&1.id == lena))

    # Opening it again returns it to the extraction.
    assert {:ok, _} = OpenThreads.set_status(profile.id, milo, "open")

    replied =
      Map.put(
        thread.("slack:C1/3.0", "resolved", "Replied to Milo"),
        "evidence_at",
        DateTime.add(now, 60)
      )

    assert {:ok, _} = put.([replied], [])

    assert [%{status: "resolved", summary: "Replied to Milo"}] =
             Enum.filter(list.(), &(&1.id == milo))

    # Stale or equal-timestamp evidence cannot resurrect an uncorrected resolved thread.
    stale_open =
      Map.put(
        thread.("slack:C1/3.0", "open", "Stale open replay"),
        "evidence_at",
        DateTime.add(now, 30)
      )

    assert {:ok, _} = put.([stale_open], [])

    assert [%{status: "resolved", summary: "Replied to Milo"}] =
             Enum.filter(list.(), &(&1.id == milo))

    # A source the member no longer collects, or a read the current account
    # check rejects, records nothing.
    assert {:error, :member_source_changed} =
             OpenThreads.record(
               profile.id,
               "ca-other",
               "slack",
               [thread.("slack:C3/1.0", "open", "x")],
               now: now
             )

    assert {:error, :member_source_changed} =
             put.([thread.("slack:C3/1.0", "open", "x")], current?: fn _profile -> false end)

    refute Enum.any?(list.(), &(&1.thread_key == "slack:C3/1.0"))

    # Past retention a thread is no longer listed, and the hourly sweep deletes it.
    later = DateTime.add(now, 46 * 86_400, :second)
    assert OpenThreads.list(profile.id, later) == []
    count = length(list.())
    assert OpenThreads.expire_all(DateTime.add(later, 60)) == count
    assert list.() == []

    # Tracking resolves an open thread it found done, never a correction, and
    # the cursor keeps the newest message the extraction judged.
    {:ok, _} = put.([thread.("slack:C1/4.0", "open", "Ask Ana")], read_until: "100.000001")
    [%{id: ana}] = Enum.filter(list.(), &(&1.thread_key == "slack:C1/4.0"))
    assert OpenThreads.cursor(profile.id, "ca-slack") == "100.000001"
    assert [%{id: ^ana, checked_ts: nil}] = OpenThreads.tracked(profile.id, "ca-slack")
    {:ok, _} = OpenThreads.set_status(profile.id, ana, "dismissed")
    {:ok, _} = put.([], closed: [ana], checked: %{ana => "101.000001"})
    assert [%{status: "dismissed"}] = Enum.filter(list.(), &(&1.id == ana))
    {:ok, _} = OpenThreads.set_status(profile.id, ana, "open")
    {:ok, _} = put.([], closed: [ana], checked: %{ana => "102.000001"}, read_until: "103.000001")

    assert [%{status: "resolved", checked_ts: "102.000001"}] =
             Enum.filter(list.(), &(&1.id == ana))

    assert OpenThreads.cursor(profile.id, "ca-slack") == "103.000001"

    # Revoking the account deletes its threads and its cursor with its items.
    {:ok, _} = put.([thread.("slack:C1/5.0", "open", "Ask Bo")], [])
    :ok = MemberSourceConsents.forget_connection(workspace.id, "ca-slack")
    assert list.() == []
    assert OpenThreads.cursor(profile.id, "ca-slack") == nil
  end

  test "tracking takes every open thread in turn, those read longest ago first" do
    {profile, _workspace} = profile_fixture!()
    now = SystemsClock.utc_now()
    {:ok, _} = record(profile, %{"ca-slack" => []}, ["ca-slack"], now)

    entries =
      for n <- 1..12,
          do: %{
            "thread_key" => "slack:C1/#{n}.0",
            "kind" => "asked",
            "status" => "open",
            "summary" => "Question #{n}",
            "url" => "https://team.slack.com/archives/C1/p#{n}",
            "evidence_at" => now
          }

    {:ok, %{open: 12}} = OpenThreads.record(profile.id, "ca-slack", "slack", entries, now: now)
    first = OpenThreads.tracked(profile.id, "ca-slack")
    assert length(first) == 10

    # A read without news still counts as a turn.
    {:ok, _} =
      OpenThreads.record(profile.id, "ca-slack", "slack", [],
        now: now,
        tracked: Enum.map(first, & &1.id)
      )

    second = OpenThreads.tracked(profile.id, "ca-slack")
    rest = Enum.map(second, & &1.id) -- Enum.map(first, & &1.id)
    assert length(rest) == 2
    assert Enum.take(Enum.map(second, & &1.id), 2) == rest

    # Monotonic checked_ts: a slower older read never moves checked_ts backwards.
    [sample | _] = first

    {:ok, _} =
      OpenThreads.record(profile.id, "ca-slack", "slack", [],
        now: now,
        checked: %{sample.id => "1796550000.000200"}
      )

    {:ok, _} =
      OpenThreads.record(profile.id, "ca-slack", "slack", [],
        now: now,
        checked: %{sample.id => "1796540000.000100"}
      )

    updated = Enum.find(OpenThreads.list(profile.id, now), &(&1.id == sample.id))
    assert updated.checked_ts == "1796550000.000200"

    # Rich closure stores handover permalink/quote, advances evidence_at, blocks
    # intermediate older-message replays from reopening, and respects owner corrections.
    promise_at = ~U[2026-12-06 07:55:23.000000Z]
    middle_at = ~U[2026-12-06 08:10:00.000000Z]
    handover_at = ~U[2026-12-06 08:51:00.000000Z]
    promise_url = "https://team.slack.com/archives/C0FLAT/p1796543723000100"
    handover_url = "https://team.slack.com/archives/C0FLAT/p1796547060000200"

    {:ok, _} =
      OpenThreads.record(
        profile.id,
        "ca-slack",
        "slack",
        [
          %{
            "thread_key" => "slack:C0FLAT/1796543723.000100",
            "kind" => "promised",
            "status" => "open",
            "summary" => "Upload Chromium base to R2",
            "quote" => "晚点传 R2",
            "url" => promise_url,
            "evidence_at" => promise_at,
            "checked_ts" => "1796543723.000100"
          }
        ],
        now: handover_at
      )

    [r2] =
      Enum.filter(
        OpenThreads.list(profile.id, handover_at),
        &(&1.thread_key == "slack:C0FLAT/1796543723.000100")
      )

    {:ok, _} =
      OpenThreads.record(
        profile.id,
        "ca-slack",
        "slack",
        [],
        now: handover_at,
        closed: [
          %{
            id: r2.id,
            url: handover_url,
            quote: "R2 上传好了，仓库 https://github.com/AFK-surf/zan",
            evidence_at: handover_at,
            checked_ts: "1796547060.000200"
          }
        ]
      )

    resolved_r2 = Enum.find(OpenThreads.list(profile.id, handover_at), &(&1.id == r2.id))
    assert resolved_r2.status == "resolved"
    assert resolved_r2.url == handover_url
    assert resolved_r2.quote =~ "github.com/AFK-surf/zan"
    assert resolved_r2.evidence_at == handover_at
    assert resolved_r2.checked_ts == "1796547060.000200"
    assert resolved_r2.corrected_at == nil

    # Replaying an intermediate message between 15:55 and 16:51 does NOT reopen it.
    {:ok, _} =
      OpenThreads.record(
        profile.id,
        "ca-slack",
        "slack",
        [
          %{
            "thread_key" => "slack:C0FLAT/1796543723.000100",
            "kind" => "promised",
            "status" => "open",
            "summary" => "Upload Chromium base to R2",
            "quote" => "还在传",
            "url" => "https://team.slack.com/archives/C0FLAT/p1796544600000100",
            "evidence_at" => middle_at,
            "checked_ts" => "1796544600.000100"
          }
        ],
        now: handover_at
      )

    still_resolved = Enum.find(OpenThreads.list(profile.id, handover_at), &(&1.id == r2.id))
    assert still_resolved.status == "resolved"
    assert still_resolved.url == handover_url
    assert still_resolved.evidence_at == handover_at

    # Chronological collapsing: duplicate {thread_key, kind} entries in one record/5 call
    # keep the newer resolved state instead of dropping it via uniq_by.
    {:ok, _} =
      OpenThreads.record(
        profile.id,
        "ca-slack",
        "slack",
        [
          %{
            "thread_key" => "slack:C0FLAT/1796550000.000100",
            "kind" => "promised",
            "status" => "open",
            "summary" => "Share release notes",
            "url" => "https://team.slack.com/archives/C0FLAT/p1796550000000100",
            "evidence_at" => promise_at
          }
        ],
        now: handover_at
      )

    {:ok, _} =
      OpenThreads.record(
        profile.id,
        "ca-slack",
        "slack",
        [
          %{
            "thread_key" => "slack:C0FLAT/1796550000.000100",
            "kind" => "promised",
            "status" => "open",
            "summary" => "Share release notes",
            "url" => "https://team.slack.com/archives/C0FLAT/p1796550100000100",
            "evidence_at" => middle_at
          },
          %{
            "thread_key" => "slack:C0FLAT/1796550000.000100",
            "kind" => "promised",
            "status" => "resolved",
            "summary" => "Share release notes",
            "url" => "https://team.slack.com/archives/C0FLAT/p1796550200000100",
            "evidence_at" => handover_at
          }
        ],
        now: handover_at
      )

    [collapsed] =
      Enum.filter(
        OpenThreads.list(profile.id, handover_at),
        &(&1.thread_key == "slack:C0FLAT/1796550000.000100")
      )

    assert collapsed.status == "resolved"
    assert collapsed.url == "https://team.slack.com/archives/C0FLAT/p1796550200000100"
  end

  test "current_events/2 reads the same calendar events as current/1, solo holds included" do
    {profile, _workspace} = profile_fixture!()
    now = SystemsClock.utc_now()

    event = fn key, facts ->
      key
      |> mail("Event")
      |> Map.merge(%{"toolkit" => "googlecalendar", "relationship" => "on_your_calendar"})
      |> Map.put("facts", facts)
    end

    times = %{"start" => "2026-12-21T10:00:00Z", "end" => "2026-12-21T11:00:00Z"}

    local = %{
      "start" => %{"dateTime" => "2026-12-21T10:00:00", "timeZone" => "Asia/Shanghai"},
      "end" => %{"dateTime" => "2026-12-21T11:00:00", "timeZone" => "Asia/Shanghai"}
    }

    {:ok, _} =
      collect(
        profile,
        "ca-cal",
        "googlecalendar",
        [event.("solo", times), event.("local", local), event.("untimed", %{})],
        nil,
        now
      )

    keys = fn -> Enum.map(events(profile.id), & &1.item_key) end
    assert keys.() == ["solo", "local"]

    # What left the page, or a source whose last read failed, is not current.
    {:ok, _} = collect(profile, "ca-cal", "googlecalendar", [event.("local", local)], nil, now)
    assert keys.() == ["local"]

    Repo.update_all(from(s in Comma.Data.MemberSourceState, where: s.profile_id == ^profile.id),
      set: [failure: %{"class" => "read"}, attempted_at: DateTime.add(now, 60, :second)]
    )

    assert keys.() == []
  end

  test "a retryable item keeps a bounded recovery window across rolling source pages and survives the 400-item pool sweep" do
    {profile, _workspace} = profile_fixture!()
    now = ~U[2026-11-20 02:00:00.000000Z]

    gh_item = fn key, text ->
      %{
        "item_key" => key,
        "toolkit" => "github",
        "app" => "GitHub",
        "url" => "https://github.com/AFK-surf/still.fail/actions/runs/" <> key,
        "title" => "CI run " <> key,
        "excerpt" => text,
        "prompt_context" => text,
        "relationship" => "failed_in_your_repo",
        "facts" => %{},
        "provider_ids" => %{},
        "fingerprint" => :crypto.hash(:sha256, text) |> Base.encode16(case: :lower)
      }
    end

    record_gh = fn items, at ->
      Repo.get!(RecommendationProfile, profile.id)
      |> Ecto.Changeset.change(sources: [%{"connectionId" => "ca-gh", "enabled" => true}])
      |> Repo.update!()

      MemberSourceItems.record(
        profile.id,
        %{collected: %{"ca-gh" => %{"toolkit" => "github", "app" => "GitHub", "items" => items}}},
        ["ca-gh"],
        at
      )
    end

    {:ok, _} = record_gh.([], now)

    {:ok, %{new: 1}} =
      record_gh.([gh_item.("1001", "Gate failed on main")], DateTime.add(now, 60))

    [run_1] = MemberSourceItems.pending(profile.id, 24)

    # First judgment timed out (`attempts: 0, failures: 1`), then 3 newer CI runs
    # push `1001` out of the per-repo `current_keys` window.
    :ok =
      MemberSourceItems.settle([run_1], %{
        "outcome" => "retry",
        "attempts" => 0,
        "failures" => 1
      })

    newer = for k <- ~w(1002 1003 1004), do: gh_item.(k, "Failure " <> k)
    {:ok, %{new: 3}} = record_gh.(newer, DateTime.add(now, 960))

    pending_keys = MemberSourceItems.pending(profile.id, 24) |> Enum.map(& &1.item_key)
    assert "1001" in pending_keys
    assert {:ok, :recovered} = MemberSourceItems.while_pending(run_1, fn -> {:ok, :recovered} end)

    # Settle the newer 3 items and flood 405 passive settled notifications so the
    # source exceeds the 400-item retention bound: active `retry` row `1001` stays.
    newer_rows =
      MemberSourceItems.pending(profile.id, 24) |> Enum.reject(&(&1.item_key == "1001"))

    :ok = MemberSourceItems.settle(newer_rows, %{"outcome" => "quiet"})

    flood = for n <- 1..405, do: gh_item.("noise-#{n}", "Subscribed notification #{n}")
    {:ok, _} = record_gh.(flood, DateTime.add(now, 1_800))

    flood_rows =
      Repo.all(
        from(i in MemberSourceItem,
          where: i.profile_id == ^profile.id and i.source_id == "ca-gh" and is_nil(i.attention)
        )
      )

    :ok = MemberSourceItems.settle(flood_rows, %{"outcome" => "quiet"})
    {:ok, _} = record_gh.([gh_item.("noise-406", "One more")], DateTime.add(now, 2_400))

    total_count =
      Repo.one!(
        from(i in MemberSourceItem,
          where: i.profile_id == ^profile.id and i.source_id == "ca-gh",
          select: count(i.id)
        )
      )

    assert total_count == 400
    assert Repo.get(MemberSourceItem, run_1.id) != nil
    assert "1001" in Enum.map(MemberSourceItems.pending(profile.id, 24), & &1.item_key)

    # Off-window recovery stops once failures reach 3 or the 48-hour grace elapses.
    :ok =
      MemberSourceItems.settle([run_1], %{
        "outcome" => "retry",
        "attempts" => 0,
        "failures" => 3
      })

    refute "1001" in Enum.map(MemberSourceItems.pending(profile.id, 24), & &1.item_key)

    :ok =
      MemberSourceItems.settle([run_1], %{
        "outcome" => "retry",
        "attempts" => 0,
        "failures" => 1
      })

    {:ok, _} = record_gh.([gh_item.("noise-406", "One more")], DateTime.add(now, 49 * 3_600))
    refute "1001" in Enum.map(MemberSourceItems.pending(profile.id, 24), & &1.item_key)

    # Non-truncated mailbox reads still withdraw answered mail immediately, while
    # a truncated mailbox read keeps a retryable mail item eligible.
    {:ok, _} = record(profile, %{"ca-mail" => []}, ["ca-mail"], now)

    {:ok, _} =
      record(profile, %{"ca-mail" => [mail("m1", "Urgent")]}, ["ca-mail"], DateTime.add(now, 60))

    [m1] = MemberSourceItems.pending(profile.id, 24)

    :ok =
      MemberSourceItems.settle([m1], %{"outcome" => "retry", "attempts" => 0, "failures" => 1})

    {:ok, _} =
      MemberSourceItems.record(
        profile.id,
        %{
          collected: %{
            "ca-mail" => %{
              "toolkit" => "gmail",
              "app" => "Gmail",
              "bound" => %{"truncated" => false},
              "items" => []
            }
          }
        },
        ["ca-mail"],
        DateTime.add(now, 120)
      )

    assert MemberSourceItems.pending(profile.id, 24) == []

    {:ok, _} =
      MemberSourceItems.record(
        profile.id,
        %{
          collected: %{
            "ca-mail" => %{
              "toolkit" => "gmail",
              "app" => "Gmail",
              "bound" => %{"truncated" => true},
              "items" => []
            }
          }
        },
        ["ca-mail"],
        DateTime.add(now, 180)
      )

    assert [%{id: id}] = MemberSourceItems.pending(profile.id, 24)
    assert id == m1.id
  end

  test "pending/2 prioritizes direct human obligations ahead of high-volume CI and file-edit backlogs" do
    {profile, _workspace} = profile_fixture!()
    start = ~U[2026-11-20 02:00:00.000000Z]
    enabled = ["ca-gh", "ca-slack", "ca-drive"]

    Repo.get!(RecommendationProfile, profile.id)
    |> Ecto.Changeset.change(
      sources: Enum.map(enabled, &%{"connectionId" => &1, "enabled" => true})
    )
    |> Repo.update!()

    record_multi = fn gh_items, slack_items, drive_items, at ->
      MemberSourceItems.record(
        profile.id,
        %{
          collected: %{
            "ca-gh" => %{"toolkit" => "github", "app" => "GitHub", "items" => gh_items},
            "ca-slack" => %{"toolkit" => "slack", "app" => "Slack", "items" => slack_items},
            "ca-drive" => %{
              "toolkit" => "googledrive",
              "app" => "Google Drive",
              "items" => drive_items
            }
          }
        },
        enabled,
        at
      )
    end

    {:ok, _} = record_multi.([], [], [], start)

    ci_burst =
      for n <- 1..30 do
        %{
          "toolkit" => "github",
          "item_key" => "ci-#{n}",
          "url" => "https://github.com/org/repo/actions/runs/#{n}",
          "title" => "CI failed ##{n}",
          "relationship" => "failed_in_your_repo"
        }
      end

    drive_burst =
      for n <- 1..30 do
        %{
          "toolkit" => "googledrive",
          "item_key" => "doc-#{n}",
          "url" => "https://drive.google.com/file/d/#{n}",
          "title" => "Edited doc #{n}",
          "relationship" => "your_recently_changed_file"
        }
      end

    {:ok, _} = record_multi.(ci_burst, [], drive_burst, DateTime.add(start, 60))

    # A brand-new Slack DM and a GitHub PR review request arrive AFTER the 60-item noise backlog.
    dm = %{
      "toolkit" => "slack",
      "item_key" => "dm-urgent",
      "url" => "https://team.slack.com/archives/D1/p1",
      "title" => "Need deploy sign-off now",
      "relationship" => "direct_message_to_you"
    }

    pr_review = %{
      "toolkit" => "github",
      "item_key" => "pr-review-1",
      "url" => "https://github.com/org/repo/pull/99",
      "title" => "Please review PR #99",
      "relationship" => "review_requested_from_you"
    }

    {:ok, _} =
      record_multi.([pr_review | ci_burst], [dm], drive_burst, DateTime.add(start, 3_600))

    pending = MemberSourceItems.pending(profile.id, 10)
    top_two = pending |> Enum.take(2) |> Enum.map(& &1.item_key) |> Enum.sort()
    assert top_two == ["dm-urgent", "pr-review-1"]
    assert length(pending) == 10
  end

  test "the 400-item sweep keeps first only the items that can still wait for a consumer" do
    {profile, _workspace} = profile_fixture!()
    start = ~U[2026-11-20 02:00:00.000000Z]
    at = DateTime.add(start, 50 * 3_600)
    clock = SystemsClock.system_time(:millisecond)
    recent = DateTime.add(at, -3_600)
    stale = DateTime.add(at, -49 * 3_600)

    {:ok, _} = collect(profile, "ca-gh", "github", [], nil, start)

    put_rows!(profile, "ca-gh", "github", start, [
      # Off-window retries whose recovery window has closed.
      {"retry-exhausted", %{"outcome" => "retry", "attempts" => 0, "failures" => 3}, recent},
      {"retry-stale", %{"outcome" => "retry", "attempts" => 0, "failures" => 1}, stale},
      # A legacy budget-deferred matter with rechecks=4 and next_at still wakes and stays protected.
      {"deferred-legacy-rechecks",
       %{
         "outcome" => "deferred",
         "reason" => "notification_budget",
         "next_at" => clock,
         "rechecks" => 4
       }, recent},
      # Items a later check can still wake.
      {"retry-live", %{"outcome" => "retry", "attempts" => 0, "failures" => 1}, recent},
      {"quiet-due", %{"outcome" => "quiet", "due_at" => clock + 3_600_000}, recent},
      {"deferred-due",
       %{"outcome" => "deferred", "next_at" => clock, "rechecks" => 4, "due_at" => clock}, recent}
    ])

    {:ok, %{new: 1}} = collect(profile, "ca-gh", "github", [run("new")], nil, at)

    assert source_count(profile, "ca-gh") == 400

    assert kept_special_keys(profile, "ca-gh") ==
             ~w(deferred-due deferred-legacy-rechecks new quiet-due retry-live)

    # A non-truncated mailbox read reflects the live inbox, so an off-window
    # mail retry has no recovery window to keep. A truncated read keeps it.
    for {truncated, kept} <- [{false, ~w(new)}, {true, ~w(new retry-live)}] do
      bound = %{"truncated" => truncated}
      {:ok, _} = collect(profile, "ca-mail", "gmail", [], bound, start)

      put_rows!(profile, "ca-mail", "gmail", start, [
        {"retry-live", %{"outcome" => "retry", "attempts" => 0, "failures" => 1}, recent}
      ])

      {:ok, _} = collect(profile, "ca-mail", "gmail", [mail("new", "New")], bound, at)

      assert source_count(profile, "ca-mail") == 400
      assert kept_special_keys(profile, "ca-mail") == kept
      MemberSourceItems.reset(profile.id)
    end
  end

  test "has_pooled_data?/1 tracks whether any source state or item exists for a profile" do
    {profile, _workspace} = profile_fixture!()
    refute MemberSourceItems.has_pooled_data?(profile.id)

    {:ok, _} = record(profile, %{"ca-mail" => [mail("a", "Hello")]}, ["ca-mail"])
    assert MemberSourceItems.has_pooled_data?(profile.id)

    :ok = MemberSourceItems.retain_sources(profile.id, [])
    refute MemberSourceItems.has_pooled_data?(profile.id)
  end

  # Settled rows of one source: the given special rows, seen first, and 400
  # quiet notifications seen later, so the specials go first in a plain sweep.
  defp put_rows!(profile, source_id, toolkit, start, specials) do
    noise =
      for n <- 1..400 do
        {"noise-#{n}", %{"outcome" => "quiet"}, DateTime.add(start, 3_600 + n)}
      end

    rows =
      for {{key, attention, changed_at}, index} <- Enum.with_index(specials ++ noise) do
        seen = if index < length(specials), do: start, else: changed_at

        %{
          id: SystemsRuntime.Proc.uuid(),
          profile_id: profile.id,
          source_id: source_id,
          toolkit: toolkit,
          item_key: key,
          url: "https://example.test/" <> key,
          fingerprint: key,
          baseline: false,
          attention: attention,
          facts: %{},
          provider_ids: %{},
          first_seen_at: start,
          last_seen_at: seen,
          changed_at: changed_at
        }
      end

    Repo.insert_all(MemberSourceItem, rows)
  end

  defp collect(profile, source_id, toolkit, items, bound, at) do
    Repo.get!(RecommendationProfile, profile.id)
    |> Ecto.Changeset.change(sources: [%{"connectionId" => source_id, "enabled" => true}])
    |> Repo.update!()

    source = %{"toolkit" => toolkit, "app" => toolkit, "bound" => bound, "items" => items}
    MemberSourceItems.record(profile.id, %{collected: %{source_id => source}}, [source_id], at)
  end

  defp source_count(profile, source_id),
    do: Repo.one!(from(i in items(profile.id), where: i.source_id == ^source_id, select: count()))

  defp kept_special_keys(profile, source_id) do
    from(i in items(profile.id),
      where: i.source_id == ^source_id and not like(i.item_key, "noise-%"),
      select: i.item_key,
      order_by: i.item_key
    )
    |> Repo.all()
  end

  defp run(key) do
    %{
      "item_key" => key,
      "toolkit" => "github",
      "app" => "GitHub",
      "url" => "https://github.com/AFK-surf/still.fail/actions/runs/" <> key,
      "title" => "CI run " <> key,
      "excerpt" => key,
      "fingerprint" => key
    }
  end

  defp record(profile, sources, enabled, at \\ SystemsClock.utc_now()) do
    # Fixture settings represent the selection captured by a normal collection.
    Repo.get!(RecommendationProfile, profile.id)
    |> Ecto.Changeset.change(
      sources: Enum.map(enabled, &%{"connectionId" => &1, "enabled" => true})
    )
    |> Repo.update!()

    MemberSourceItems.record(
      profile.id,
      %{collected: Map.new(sources, fn {id, items} -> {id, source(items)} end)},
      enabled,
      at
    )
  end

  defp source(items), do: %{"toolkit" => "gmail", "app" => "Gmail", "items" => items}

  # One item whose source text is `text`; changed text is a new version.
  defp mail(key, text) do
    %{
      "item_key" => key,
      "toolkit" => "gmail",
      "app" => "Gmail",
      "url" => "https://mail.google.com/mail/#inbox/" <> key,
      "title" => "Mail " <> key,
      "excerpt" => text,
      "prompt_context" => text,
      "relationship" => "unread_in_inbox",
      "facts" => %{},
      "provider_ids" => %{},
      # A caller's text-only version must not hide changes to other evidence.
      "fingerprint" => :crypto.hash(:sha256, text) |> Base.encode16(case: :lower)
    }
  end

  defp events(profile_id),
    do: MemberSourceItems.current_events(profile_id, ~w(googlecalendar outlook))

  defp items(profile_id), do: from(i in MemberSourceItem, where: i.profile_id == ^profile_id)

  defp sources(profile_id),
    do: Repo.all(from(i in items(profile_id), select: i.source_id, distinct: true, order_by: 1))

  defp profile_fixture! do
    {:ok, user} =
      Comma.Accounts.create_user(%{
        "email" => "source-items-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
      })

    tenant_id = Ids.new_tenant_id()
    group_id = Ids.new_group_id(tenant_id)

    workspace =
      %Workspace{}
      |> Workspace.changeset(%{
        id: "wsp-source-items-#{SystemsRuntime.Proc.unique_integer([:positive])}",
        owner_user_id: user["id"],
        salix_tenant_id: tenant_id,
        salix_group_id: group_id,
        group_generation: "generation-1",
        salix_router_agent_id: Ids.new_agent_id(group_id),
        salix_worker_agent_id: Ids.new_agent_id(group_id),
        billing_owner_id: "billing-#{user["id"]}",
        name: "Source items",
        status: "active"
      })
      |> Repo.insert!()

    %WorkspaceMembership{}
    |> WorkspaceMembership.changeset(%{
      workspace_id: workspace.id,
      user_id: user["id"],
      role: "owner",
      status: "active"
    })
    |> Repo.insert!()

    profile =
      %RecommendationProfile{}
      |> RecommendationProfile.create_changeset(%{
        workspace_id: workspace.id,
        user_id: user["id"],
        relevance_mode: "member",
        timezone: "Asia/Singapore"
      })
      |> Repo.insert!()

    {profile, workspace}
  end

  test "per-source 400-item cap prioritizes unjudged items carrying prep metadata ahead of settled history" do
    {profile, _workspace} = profile_fixture!()
    base_time = ~U[2026-10-01 08:00:00.000000Z]

    # Seed empty baseline so subsequent arrivals are non-baseline.
    assert {:ok, _} = record(profile, %{"ca-cal" => []}, ["ca-cal"], base_time)

    # Record an older unjudged item and attach meeting-prep metadata (no "outcome" key yet).
    prep_item = mail("unjudged-with-prep", "Upcoming planning sync")

    assert {:ok, %{new: 1}} =
             record(profile, %{"ca-cal" => [prep_item]}, ["ca-cal"], DateTime.add(base_time, 60))

    [row] = MemberSourceItems.pending(profile.id, 10)

    row
    |> Ecto.Changeset.change(attention: %{"prep_checked_at" => 1_790_000_000_000})
    |> Repo.update!()

    # Now fill 405 newer items and settle them all as quiet (priority 0).
    newer = for i <- 1..405, do: mail("settled-#{i}", "Older digest #{i}")

    assert {:ok, _} =
             record(
               profile,
               %{"ca-cal" => [prep_item | Enum.take(newer, 200)]},
               ["ca-cal"],
               DateTime.add(base_time, 120)
             )

    settled_ids =
      Repo.all(
        from(i in items(profile.id),
          where: i.item_key != "unjudged-with-prep",
          select: i
        )
      )

    :ok = MemberSourceItems.settle(settled_ids, %{"outcome" => "quiet"})

    # Insert remaining 205 newer items; settle them, then record one more wave so cap trims to 400.
    assert {:ok, _} =
             record(
               profile,
               %{"ca-cal" => Enum.drop(newer, 200)},
               ["ca-cal"],
               DateTime.add(base_time, 180)
             )

    Repo.update_all(
      from(i in items(profile.id), where: i.item_key != "unjudged-with-prep"),
      set: [attention: %{"outcome" => "quiet"}]
    )

    # Re-record another newer batch to trigger cap eviction while unjudged-with-prep has older last_seen_at.
    extra = for i <- 406..420, do: mail("extra-#{i}", "Extra #{i}")

    assert {:ok, _} =
             record(profile, %{"ca-cal" => extra}, ["ca-cal"], DateTime.add(base_time, 240))

    # The unjudged item with prep metadata must survive the 400-item cap!
    assert Repo.exists?(from(i in items(profile.id), where: i.item_key == "unjudged-with-prep"))
  end

  test "off-page rolling-window deferred and due_at items recover within bounds while non-truncated mail withdraws immediately" do
    {profile, _workspace} = profile_fixture!()
    now = SystemsClock.utc_now()
    now_ms = DateTime.to_unix(now, :millisecond)

    slack_msg = fn key, text ->
      %{
        "item_key" => key,
        "toolkit" => "slack",
        "app" => "Slack",
        "url" => "https://team.slack.com/archives/C1/p" <> key,
        "title" => "Slack " <> key,
        "excerpt" => text,
        "relationship" => "mentioned_you",
        "facts" => %{},
        "provider_ids" => %{}
      }
    end

    {:ok, _} = collect(profile, "ca-slack", "slack", [], %{"truncated" => false}, now)

    {:ok, %{new: 2}} =
      collect(
        profile,
        "ca-slack",
        "slack",
        [slack_msg.("s-def", "Deferred Slack ask"), slack_msg.("s-due", "Due Slack ask")],
        %{"truncated" => false},
        DateTime.add(now, 60)
      )

    rows = Map.new(MemberSourceItems.pending(profile.id, 10), &{&1.item_key, &1})

    :ok =
      MemberSourceItems.settle([rows["s-def"]], %{
        "outcome" => "deferred",
        "next_at" => now_ms,
        "rechecks" => 1
      })

    :ok =
      MemberSourceItems.settle([rows["s-due"]], %{
        "outcome" => "quiet",
        "due_at" => now_ms - 60_000
      })

    # Newer Slack traffic pushes both items out of `current_keys`, yet both recover off-page.
    {:ok, _} =
      collect(
        profile,
        "ca-slack",
        "slack",
        [slack_msg.("s-new", "Newer chatter")],
        %{"truncated" => false},
        DateTime.add(now, 3_600)
      )

    pending_keys = MemberSourceItems.pending(profile.id, 10) |> Enum.map(& &1.item_key)
    assert "s-def" in pending_keys
    assert "s-due" in pending_keys

    assert {:ok, :ok} = MemberSourceItems.while_pending(rows["s-def"], fn -> {:ok, :ok} end)

    # Once 25 hours pass past changed_at, off-page budget-deferred stops recovering.
    {:ok, _} =
      collect(
        profile,
        "ca-slack",
        "slack",
        [slack_msg.("s-new-2", "Day later")],
        %{"truncated" => false},
        DateTime.add(now, 25 * 3_600)
      )

    pending_later = MemberSourceItems.pending(profile.id, 10) |> Enum.map(& &1.item_key)
    refute "s-def" in pending_later

    # Non-truncated Gmail deferred item withdraws immediately once absent from current_keys.
    {:ok, _} = collect(profile, "ca-mail", "gmail", [], %{"truncated" => false}, now)

    {:ok, %{new: 1}} =
      collect(
        profile,
        "ca-mail",
        "gmail",
        [mail("m-def", "Deferred mail")],
        %{"truncated" => false},
        DateTime.add(now, 60)
      )

    [m_def] =
      MemberSourceItems.pending(profile.id, 24)
      |> Enum.filter(&(&1.item_key == "m-def"))

    :ok =
      MemberSourceItems.settle([m_def], %{
        "outcome" => "deferred",
        "next_at" => now_ms,
        "rechecks" => 1
      })

    {:ok, _} =
      collect(
        profile,
        "ca-mail",
        "gmail",
        [],
        %{"truncated" => false},
        DateTime.add(now, 120)
      )

    refute "m-def" in Enum.map(MemberSourceItems.pending(profile.id, 24), & &1.item_key)
  end

  for days <- [3, 6] do
    @tag quiet_days: days
    test "a #{days}-day quiet window keeps an off-page item until 24h after it ends", %{
      quiet_days: days
    } do
      SystemsClock.manual()
      on_exit(fn -> SystemsClock.reset() end)
      {profile, _workspace} = profile_fixture!()
      day0 = SystemsClock.utc_now()
      hour = 3_600_000
      ends_at = DateTime.to_unix(day0, :millisecond) + days * 24 * hour

      Repo.get!(RecommendationProfile, profile.id)
      |> Ecto.Changeset.change(
        sources:
          Enum.map(~w(ca-slack ca-mail ca-big), &%{"connectionId" => &1, "enabled" => true})
      )
      |> Repo.update!()

      collect_all = fn slack, mail, big, at ->
        source = fn toolkit, truncated, items ->
          %{
            "toolkit" => toolkit,
            "app" => toolkit,
            "bound" => %{"truncated" => truncated},
            "items" => items
          }
        end

        {:ok, _} =
          MemberSourceItems.record(
            profile.id,
            %{
              collected: %{
                "ca-slack" => source.("slack", false, slack),
                "ca-mail" => source.("gmail", false, mail),
                "ca-big" => source.("gmail", true, big)
              }
            },
            ~w(ca-slack ca-mail ca-big),
            at
          )
      end

      # Moves the clock to `hours` after the start and collects a page without the held items.
      at_hour = fn hours ->
        target = DateTime.add(day0, hours * 3_600)
        SystemsClock.advance(DateTime.diff(target, SystemsClock.utc_now(), :millisecond))
        collect_all.([], [], [], SystemsClock.utc_now())
      end

      pending_keys = fn ->
        profile.id |> MemberSourceItems.pending(24) |> Enum.map(& &1.item_key) |> Enum.sort()
      end

      stored_keys = fn ->
        Repo.all(from(i in items(profile.id), select: i.item_key, order_by: i.item_key))
      end

      slack = fn key -> %{mail(key, key) | "toolkit" => "slack", "app" => "Slack"} end
      collect_all.([], [], [], day0)

      collect_all.(
        [slack.("s-quiet"), slack.("s-meeting"), slack.("s-old")],
        [mail("m-archived", "Archived")],
        [mail("m-truncated", "Beyond the page")],
        DateTime.add(day0, 60)
      )

      rows = Map.new(MemberSourceItems.pending(profile.id, 24), &{&1.item_key, &1})
      deferred = %{"outcome" => "deferred", "reason" => "quiet_hours", "next_at" => ends_at}

      # The archived mail and the meeting deferral would wake the check first if they still waited.
      sooner = %{deferred | "next_at" => ends_at - hour}
      held = Map.take(rows, ~w(s-quiet s-old m-truncated))
      :ok = MemberSourceItems.settle(Map.values(held), deferred)
      :ok = MemberSourceItems.settle([rows["m-archived"]], sooner)
      :ok = MemberSourceItems.settle([rows["s-meeting"]], %{sooner | "reason" => "in_meeting"})

      # The absolute retention limit from first sight still applies.
      Repo.update_all(from(i in items(profile.id), where: i.item_key == "s-old"),
        set: [first_seen_at: DateTime.add(day0, -91 * 86_400)]
      )

      for day <- 1..(days - 1), do: at_hour.(day * 24)
      assert pending_keys.() == []
      at_hour.(days * 24 - 12)

      assert MemberSourceItems.next_wakeup_at(
               profile.id,
               SystemsClock.system_time(:millisecond)
             ) == ends_at

      MemberSourceItems.expire(SystemsClock.utc_now())

      if days > MemberSourceItems.retention_days() do
        assert stored_keys.() == ~w(m-truncated s-quiet)
      end

      at_hour.(days * 24 + 1)
      MemberSourceItems.expire(SystemsClock.utc_now())
      expected = if days > MemberSourceItems.retention_days(), do: [], else: ["s-old"]
      assert pending_keys.() == Enum.sort(~w(m-truncated s-quiet) ++ expected)
      assert MemberSourceItems.ready_followup_pending?(profile.id)

      assert {:ok, :ran} =
               MemberSourceItems.while_pending(rows["s-quiet"], fn -> {:ok, :ran} end)

      at_hour.(days * 24 + 25)
      assert pending_keys.() == []

      assert {:error, :withdrawn} =
               MemberSourceItems.while_pending(rows["s-quiet"], fn -> {:ok, :ran} end)

      at_hour.(days * 24 + 96)
      MemberSourceItems.expire(SystemsClock.utc_now())
      assert stored_keys.() == []
    end
  end

  test "recoverable deferred items are those that pending returns once they wake" do
    SystemsClock.manual()
    on_exit(fn -> SystemsClock.reset() end)
    {profile, _workspace} = profile_fixture!()
    start = SystemsClock.utc_now()
    day = 86_400
    ends_at = DateTime.to_unix(start, :millisecond) + 3 * day * 1_000
    ids = ~w(ca-slack ca-mail ca-big)

    Repo.get!(RecommendationProfile, profile.id)
    |> Ecto.Changeset.change(sources: Enum.map(ids, &%{"connectionId" => &1, "enabled" => true}))
    |> Repo.update!()

    collect_all = fn slack, mail, big, at ->
      source = fn toolkit, truncated, items ->
        %{
          "toolkit" => toolkit,
          "app" => toolkit,
          "bound" => %{"truncated" => truncated},
          "items" => items
        }
      end

      collected = %{
        "ca-slack" => source.("slack", false, slack),
        "ca-mail" => source.("gmail", false, mail),
        "ca-big" => source.("gmail", true, big)
      }

      {:ok, _} = MemberSourceItems.record(profile.id, %{collected: collected}, ids, at)
    end

    slack = fn key -> %{mail(key, key) | "toolkit" => "slack", "app" => "Slack"} end
    kept = [slack.("s-on-page"), slack.("s-budget")]
    collect_all.([], [], [], start)

    collect_all.(
      [slack.("s-off-page"), slack.("s-routed"), slack.("s-no-wake") | kept],
      [mail("m-withdrawn", "Archived"), mail("m-due", "Archived, has a due time")],
      [mail("m-truncated", "Beyond the page")],
      DateTime.add(start, 60)
    )

    held = %{"outcome" => "deferred", "reason" => "quiet_hours", "next_at" => ends_at}

    special = %{
      "s-routed" => %{"outcome" => "routed"},
      "s-no-wake" => Map.delete(held, "next_at"),
      "s-budget" => %{held | "reason" => "notification_budget"},
      "m-due" => Map.put(held, "due_at", ends_at)
    }

    for item <- MemberSourceItems.pending(profile.id, 24),
        do: :ok = MemberSourceItems.settle([item], special[item.item_key] || held)

    keys = fn source_ids ->
      profile.id
      |> MemberSourceItems.recoverable_deferred_items(source_ids)
      |> Enum.map(& &1.item_key)
      |> Enum.sort()
    end

    # The later pages return only the items still in the channel.
    SystemsClock.advance(2 * day * 1_000)
    collect_all.(kept, [], [], SystemsClock.utc_now())

    expected = ~w(m-due m-truncated s-off-page s-on-page)
    assert MemberSourceItems.pending(profile.id, 24) == []
    assert keys.(ids) == expected
    assert keys.(["ca-slack"]) == ~w(s-off-page s-on-page)
    assert keys.([]) == []

    # Just after the hold, both agree until a check settles the item.
    SystemsClock.advance(day * 1_000 + 2_000)
    collect_all.(kept, [], [], SystemsClock.utc_now())
    pending = MemberSourceItems.pending(profile.id, 24)
    assert pending |> Enum.map(& &1.item_key) |> Enum.sort() == expected
    assert keys.(ids) == expected

    :ok = MemberSourceItems.settle(pending, %{"outcome" => "routed"})
    assert keys.(ids) == []
  end

  test "one unreadable stored number neither breaks the pool nor hides other items" do
    {profile, _workspace} = profile_fixture!()
    now = SystemsClock.utc_now()
    now_ms = DateTime.to_unix(now, :millisecond)
    bad = ["", "abc", "1.5", String.duplicate("9", 30), %{}]
    keys = for n <- 0..(length(bad) - 1), do: "bad-#{n}"
    page = Enum.map(["good" | keys], &mail(&1, &1))

    {:ok, _} = collect(profile, "ca-big", "gmail", [], %{"truncated" => true}, now)
    {:ok, _} = collect(profile, "ca-big", "gmail", page, %{"truncated" => true}, now)

    attention = %{"outcome" => "deferred", "reason" => "quiet_hours", "role" => "act"}

    put =
      &Repo.update_all(from(i in items(profile.id), where: i.item_key == ^&1),
        set: [attention: &2]
      )

    put.("good", Map.put(attention, "next_at", now_ms - 1_000))

    for outcome <- ~w(deferred retry waiting quiet), read? <- [true, false] do
      for {key, value} <- Enum.zip(keys, bad) do
        fields = ~w(next_at due_at at quiet_hold_until attempts failures)
        put.(key, Map.merge(%{attention | "outcome" => outcome}, Map.new(fields, &{&1, value})))
      end

      current = if read?, do: page, else: []
      {:ok, _} = collect(profile, "ca-big", "gmail", current, %{"truncated" => true}, now)

      assert "good" in Enum.map(MemberSourceItems.pending(profile.id, 24), & &1.item_key)
      assert MemberSourceItems.ready_followup_pending?(profile.id)
      assert MemberSourceItems.next_wakeup_at(profile.id, now_ms) == nil
      assert length(MemberSourceItems.judged(profile.id, 24)) == 6
      assert is_list(MemberSourceItems.active_obligations(profile.id))
      assert MemberSourceItems.recent_deferred_items(profile.id, 0) == []
      MemberSourceItems.move_quiet_deferrals(items(profile.id), now_ms, now_ms, 0)
    end

    # A largest stored number must not overflow the hold either.
    put.("bad-0", Map.put(attention, "next_at", 9_223_372_036_854_775_807))
    assert "good" in Enum.map(MemberSourceItems.pending(profile.id, 24), & &1.item_key)

    Repo.update_all(items(profile.id), set: [last_seen_at: DateTime.add(now, -6 * 86_400)])
    MemberSourceItems.expire(now)
    left = Repo.all(from(i in items(profile.id), select: i.item_key, order_by: i.item_key))
    assert left == ~w(bad-0 good)
  end

  test "a quiet hold ends for mail a complete read withdrew, and never outlasts its limit" do
    {profile, _workspace} = profile_fixture!()
    now = SystemsClock.utc_now()
    now_ms = DateTime.to_unix(now, :millisecond)
    day = 86_400_000

    read = fn items, truncated ->
      {:ok, _} = collect(profile, "ca-big", "gmail", items, %{"truncated" => truncated}, now)
      Enum.map(MemberSourceItems.pending(profile.id, 24), & &1.item_key)
    end

    age = fn days ->
      at = DateTime.add(now, -days * 86_400)
      Repo.update_all(items(profile.id), set: [changed_at: at])
    end

    read.([], true)
    read.([mail("m", "Held")], true)
    [row] = MemberSourceItems.pending(profile.id, 24)
    deferred = %{"outcome" => "deferred", "reason" => "quiet_hours", "next_at" => now_ms}
    hold = fn -> Repo.get!(MemberSourceItem, row.id).attention["quiet_hold_until"] end

    age.(6)
    1 = MemberSourceItems.settle_if_pending([row], deferred)
    assert hold.() == now_ms + day
    assert read.([], true) == ["m"]
    # The mail is not in the whole inbox: the member handled it.
    assert read.([], false) == []
    assert read.([], true) == []

    # Back in the inbox, the next quiet deferral holds it again, at most 15 days after its last change.
    read.([mail("m", "Held")], true)

    1 = MemberSourceItems.settle_if_pending([row], %{deferred | "next_at" => now_ms + 30 * day})
    assert hold.() == DateTime.to_unix(DateTime.add(now, 9 * 86_400), :millisecond)

    # A row stored before the hold passes it on, and a decision drops it.
    Repo.update_all(items(profile.id), set: [attention: deferred])
    1 = MemberSourceItems.settle_if_pending([row], %{"outcome" => "retry", "attempts" => 1})
    assert hold.() == now_ms + day
    1 = MemberSourceItems.settle_if_pending([row], %{"outcome" => "quiet"})
    assert hold.() == nil
  end

  test "withdrawn mail stays withdrawn within its first day, until it is back in the inbox" do
    SystemsClock.manual()
    on_exit(fn -> SystemsClock.reset() end)
    {profile, _workspace} = profile_fixture!()
    start = SystemsClock.system_time(:millisecond)
    hour = 3_600_000

    read = fn hours, items, truncated ->
      SystemsClock.advance(start + hours * hour - SystemsClock.system_time(:millisecond))
      bound = %{"truncated" => truncated}
      {:ok, _} = collect(profile, "ca-big", "gmail", items, bound, SystemsClock.utc_now())
      Enum.map(MemberSourceItems.pending(profile.id, 24), & &1.item_key)
    end

    stored = fn row -> Repo.get!(MemberSourceItem, row.id).attention end
    now_ms = fn -> SystemsClock.system_time(:millisecond) end
    page = [mail("held", "Held"), mail("retried", "Retried")]
    read.(0, [], true)
    read.(0, page, true)
    rows = Map.new(MemberSourceItems.pending(profile.id, 24), &{&1.item_key, &1})
    ends_at = start + 4 * hour
    deferred = %{"outcome" => "deferred", "reason" => "quiet_hours", "next_at" => ends_at}
    2 = MemberSourceItems.settle_if_pending(Map.values(rows), deferred)

    read.(1, [], false)
    read.(3, [], true)
    assert MemberSourceItems.next_wakeup_at(profile.id, now_ms.()) == nil

    # Neither a shorter window nor a screening that started before brings it back.
    MemberSourceItems.move_quiet_deferrals(items(profile.id), now_ms.(), now_ms.(), 0)
    assert stored.(rows["held"])["next_at"] == ends_at
    assert MemberSourceItems.pending(profile.id, 24) == []
    1 = MemberSourceItems.settle_if_pending([rows["held"]], deferred)
    1 = MemberSourceItems.settle_if_pending([rows["retried"]], %{"outcome" => "retry"})
    assert read.(5, [], true) == []

    # Back in the inbox it waits as before, also after it leaves a truncated page.
    assert Enum.sort(read.(6, page, true)) == ~w(held retried)
    later = %{deferred | "next_at" => start + 30 * hour}
    1 = MemberSourceItems.settle_if_pending([rows["held"]], later)
    assert stored.(rows["held"])["quiet_hold_until"] == start + 54 * hour
    read.(29, [], true)
    assert MemberSourceItems.next_wakeup_at(profile.id, now_ms.()) == start + 30 * hour
    assert "held" in read.(31, [], true)
  end

  test "a complete read withdraws a retried mail also after its quiet hold ended" do
    SystemsClock.manual()
    on_exit(fn -> SystemsClock.reset() end)
    {profile, _workspace} = profile_fixture!()
    start = SystemsClock.system_time(:millisecond)
    hour = 3_600_000

    read = fn hours, items, truncated ->
      SystemsClock.advance(start + hours * hour - SystemsClock.system_time(:millisecond))
      bound = %{"truncated" => truncated}
      {:ok, _} = collect(profile, "ca-big", "gmail", items, bound, SystemsClock.utc_now())
      profile.id |> MemberSourceItems.pending(24) |> Enum.map(& &1.item_key) |> Enum.sort()
    end

    page = [mail("due", "Due"), mail("retried", "Retried")]
    read.(0, [], true)
    read.(0, page, true)
    rows = Map.new(MemberSourceItems.pending(profile.id, 24), &{&1.item_key, &1})
    ends_at = start + 4 * hour
    deferred = %{"outcome" => "deferred", "reason" => "quiet_hours", "next_at" => ends_at}
    due = Map.put(deferred, "due_at", start + 31 * hour)
    1 = MemberSourceItems.settle_if_pending([rows["retried"]], deferred)
    1 = MemberSourceItems.settle_if_pending([rows["due"]], due)

    assert read.(4, page, true) == ~w(due retried)
    retry = %{"outcome" => "retry", "attempts" => 1}
    1 = MemberSourceItems.settle_if_pending([rows["retried"]], retry)

    # The hold ended at hour 28. The mail first leaves the whole inbox after that.
    assert read.(29, [], false) == []
    assert read.(30, [], true) == []
    # Its own due time still wakes a withdrawn mail.
    assert read.(31, [], true) == ["due"]
    assert read.(32, page, true) == ~w(due retried)
    assert read.(33, [], true) == ~w(due retried)
  end

  test "the per-source cap keeps a retry that a quiet hold still protects" do
    {profile, _workspace} = profile_fixture!()
    now = SystemsClock.utc_now()
    now_ms = DateTime.to_unix(now, :millisecond)
    {:ok, _} = collect(profile, "ca-gh", "github", [], nil, now)

    {:ok, _} =
      collect(
        profile,
        "ca-gh",
        "github",
        [run("held"), run("stale"), run("gone"), run("gone-later")],
        nil,
        now
      )

    for {key, hold} <- [{"held", now_ms + 60_000}, {"stale", now_ms - 60_000}] do
      Repo.update_all(from(i in items(profile.id), where: i.item_key == ^key),
        set: [
          changed_at: DateTime.add(now, -6 * 86_400),
          attention: %{"outcome" => "retry", "attempts" => 1, "quiet_hold_until" => hold}
        ]
      )
    end

    # Withdrawn items lose their place, however recent.
    for {key, attention} <- [
          {"gone", %{"outcome" => "retry", "attempts" => 1}},
          {"gone-later", %{"outcome" => "deferred", "next_at" => now_ms + 60_000}}
        ] do
      Repo.update_all(from(i in items(profile.id), where: i.item_key == ^key),
        set: [attention: Map.put(attention, "quiet_hold_until", 0)]
      )
    end

    flood = for n <- 1..400, do: run("noise-#{n}")
    {:ok, _} = collect(profile, "ca-gh", "github", flood, nil, now)
    assert kept_special_keys(profile, "ca-gh") == ["held"]
  end

  test "pending/2 reserves bounded wakeup slots so new-arrival bursts cannot starve due deferred items" do
    {profile, _workspace} = profile_fixture!()
    now = SystemsClock.utc_now()
    now_ms = DateTime.to_unix(now, :millisecond)

    {:ok, _} = collect(profile, "ca-gh", "github", [], nil, now)

    {:ok, _} =
      collect(
        profile,
        "ca-gh",
        "github",
        [
          %{
            "item_key" => "due-deferred",
            "toolkit" => "github",
            "app" => "GitHub",
            "url" => "https://github.com/org/repo/pull/1",
            "title" => "Deferred PR",
            "relationship" => "review_requested_from_you"
          }
        ],
        nil,
        DateTime.add(now, 60)
      )

    [deferred_row] = MemberSourceItems.pending(profile.id, 24)

    :ok =
      MemberSourceItems.settle([deferred_row], %{
        "outcome" => "deferred",
        "next_at" => now_ms - 1_000,
        "rechecks" => 1
      })

    # Flood 30 brand-new arrivals; the due deferred item must stay in the top 24.
    flood =
      for n <- 1..30 do
        %{
          "item_key" => "fresh-#{n}",
          "toolkit" => "github",
          "app" => "GitHub",
          "url" => "https://github.com/org/repo/actions/runs/#{n}",
          "title" => "CI run #{n}",
          "relationship" => "failed_in_your_repo"
        }
      end

    {:ok, _} = collect(profile, "ca-gh", "github", flood, nil, DateTime.add(now, 120))

    pending = MemberSourceItems.pending(profile.id, 24)
    assert length(pending) == 24
    assert hd(pending).item_key == "due-deferred"
  end

  test "next_wakeup_at/2 picks the earliest eligible next_at, due_at, or recoverable prep_deferred_until within 24h" do
    {profile, _workspace} = profile_fixture!()
    now = SystemsClock.utc_now()
    now_ms = DateTime.to_unix(now, :millisecond)

    cal_item = %{
      "item_key" => "cal-1",
      "toolkit" => "googlecalendar",
      "app" => "Calendar",
      "url" => "https://calendar.google.com/event/1",
      "title" => "Design Sync",
      "relationship" => "your_recent_inbox_and_upcoming_events",
      "facts" => %{}
    }

    Repo.get!(RecommendationProfile, profile.id)
    |> Ecto.Changeset.change(
      sources: [
        %{"connectionId" => "ca-cal", "enabled" => true},
        %{"connectionId" => "ca-gh", "enabled" => true}
      ]
    )
    |> Repo.update!()

    {:ok, _} =
      MemberSourceItems.record(
        profile.id,
        %{
          collected: %{
            "ca-cal" => %{
              "toolkit" => "googlecalendar",
              "app" => "Calendar",
              "items" => [cal_item]
            },
            "ca-gh" => %{"toolkit" => "github", "app" => "GitHub", "items" => []}
          }
        },
        ["ca-cal", "ca-gh"],
        now
      )

    {:ok, _} =
      MemberSourceItems.record(
        profile.id,
        %{
          collected: %{
            "ca-gh" => %{
              "toolkit" => "github",
              "app" => "GitHub",
              "items" => [run("gh-def"), run("gh-due")]
            }
          }
        },
        ["ca-cal", "ca-gh"],
        DateTime.add(now, 60)
      )

    [cal_row] = Repo.all(from(i in items(profile.id), where: i.item_key == "cal-1"))
    gh_rows = Map.new(MemberSourceItems.pending(profile.id, 10), &{&1.item_key, &1})

    # Deferred budget item in 2h, due item in 1h, prep deferred in 5m (meeting in 20m -> recoverable!).
    :ok =
      MemberSourceItems.settle([gh_rows["gh-def"]], %{
        "outcome" => "deferred",
        "next_at" => now_ms + 2 * 3_600_000,
        "rechecks" => 1
      })

    :ok =
      MemberSourceItems.settle([gh_rows["gh-due"]], %{
        "outcome" => "quiet",
        "due_at" => now_ms + 3_600_000
      })

    prep_wake = now_ms + 5 * 60_000

    :ok =
      MemberSourceItems.merge_attention(cal_row, %{
        "prep_deferred_start_ms" => now_ms + 20 * 60_000,
        "prep_deferred_until" => prep_wake
      })

    assert MemberSourceItems.next_wakeup_at(profile.id, now_ms) == prep_wake

    # If prep_deferred_until exceeds start_ms - 5m (unrecoverable), it is skipped and due_at wins.
    :ok =
      MemberSourceItems.merge_attention(cal_row, %{
        "prep_deferred_start_ms" => now_ms + 10 * 60_000,
        "prep_deferred_until" => now_ms + 6 * 60_000
      })

    assert MemberSourceItems.next_wakeup_at(profile.id, now_ms) == now_ms + 3_600_000
  end

  test "unscreened_pending?/1 is true only for current non-baseline items without an outcome" do
    {profile, _workspace} = profile_fixture!()
    now = ~U[2026-12-09 13:00:00.000000Z]

    Repo.get!(RecommendationProfile, profile.id)
    |> Ecto.Changeset.change(sources: [%{"connectionId" => "ca-mail", "enabled" => true}])
    |> Repo.update!()

    item = fn key ->
      %{
        "item_key" => key,
        "toolkit" => "gmail",
        "app" => "Gmail",
        "url" => "https://mail.google.com/mail/u/0/#inbox/" <> key,
        "title" => "Mail " <> key,
        "excerpt" => "Body " <> key,
        "relationship" => "awaiting_your_reply",
        "facts" => %{"messageTimestamp" => DateTime.to_iso8601(now)}
      }
    end

    # Baseline items are never unscreened pending.
    {:ok, _} =
      MemberSourceItems.record(
        profile.id,
        %{
          collected: %{
            "ca-mail" => %{"toolkit" => "gmail", "app" => "Gmail", "items" => [item.("base-1")]}
          }
        },
        ["ca-mail"],
        now
      )

    refute MemberSourceItems.unscreened_pending?(profile.id)

    # New arrival is unscreened pending.
    {:ok, _} =
      MemberSourceItems.record(
        profile.id,
        %{
          collected: %{
            "ca-mail" => %{
              "toolkit" => "gmail",
              "app" => "Gmail",
              "items" => [item.("base-1"), item.("new-1")]
            }
          }
        },
        ["ca-mail"],
        DateTime.add(now, 60)
      )

    assert MemberSourceItems.unscreened_pending?(profile.id)

    # Settling as retry or deferred clears unscreened_pending?/1 even while pending?/1 stays true for retry.
    [row] = MemberSourceItems.pending(profile.id, 10)
    :ok = MemberSourceItems.settle([row], %{"outcome" => "retry", "attempts" => 1})
    assert MemberSourceItems.pending?(profile.id)
    refute MemberSourceItems.unscreened_pending?(profile.id)

    :ok =
      MemberSourceItems.settle([row], %{
        "outcome" => "deferred",
        "next_at" => DateTime.to_unix(now, :millisecond) + 600_000,
        "rechecks" => 1
      })

    refute MemberSourceItems.unscreened_pending?(profile.id)
  end

  test "next_wakeup_at schedules upcoming non-solo meetings at start - 35m and preserves meeting envelope keys under bounding" do
    {profile, _workspace} = profile_fixture!()
    now = ~U[2026-12-10 08:00:00.000000Z]

    Repo.get!(RecommendationProfile, profile.id)
    |> Ecto.Changeset.change(sources: [%{"connectionId" => "ca-cal", "enabled" => true}])
    |> Repo.update!()

    meeting_start = DateTime.add(now, 90 * 60, :second)
    solo_start = DateTime.add(now, 50 * 60, :second)
    all_day_start = DateTime.add(now, 60 * 60, :second)
    expected_wake = DateTime.add(meeting_start, -35 * 60, :second)

    cal_item = fn key, start_dt, attendees, all_day? ->
      %{
        "item_key" => key,
        "toolkit" => "googlecalendar",
        "app" => "Google Calendar",
        "url" => "https://calendar.google.com/event/" <> key,
        "title" => "Event " <> key,
        "excerpt" => "Agenda " <> key,
        "relationship" => "your_upcoming_events",
        "facts" => %{
          "kind" => "event",
          "trust" => "trusted",
          "start" => DateTime.to_iso8601(start_dt),
          "end" => DateTime.to_iso8601(DateTime.add(start_dt, 30 * 60, :second)),
          "occurredAt" => DateTime.to_iso8601(start_dt),
          "attendeeCount" => attendees,
          "allDay" => all_day?,
          "padding" => String.duplicate("x", 1_500)
        }
      }
    end

    {:ok, _} =
      MemberSourceItems.record(
        profile.id,
        %{
          collected: %{
            "ca-cal" => %{
              "toolkit" => "googlecalendar",
              "app" => "Google Calendar",
              "items" => [
                cal_item.("solo", solo_start, 0, false),
                cal_item.("allday", all_day_start, 3, true),
                cal_item.("team", meeting_start, 1, false)
              ]
            }
          }
        },
        ["ca-cal"],
        now
      )

    # Bounding must keep attendeeCount and allDay even when facts exceed 1000B.
    stored =
      MemberSourceItems.current(profile.id)
      |> Enum.flat_map(& &1.items)
      |> Map.new(&{&1.item_key, &1})

    assert stored["team"].facts["attendeeCount"] == 1
    assert stored["team"].facts["allDay"] == false
    assert stored["allday"].facts["allDay"] == true

    # Only the non-solo (including 1:1 attendeeCount == 1), non-all-day meeting schedules a start - 35m prep wakeup.
    wake = MemberSourceItems.next_wakeup_at(profile.id, DateTime.to_unix(now, :millisecond))
    assert wake == DateTime.to_unix(expected_wake, :millisecond)
  end

  test "14-day due_at obligation survives 5-day expire, Gmail off-window drop, and 30 newer quiet items, and clears on close" do
    SystemsClock.manual()
    on_exit(fn -> SystemsClock.reset() end)

    {profile, _workspace} = profile_fixture!()
    day0 = SystemsClock.utc_now()
    day11 = DateTime.add(day0, 11 * 86_400, :second)
    day11_ms = DateTime.to_unix(day11, :millisecond)

    {:ok, _} = collect(profile, "ca-mail", "gmail", [], %{"truncated" => false}, day0)

    vanta_url = "https://mail.google.com/mail/u/0/#inbox/vanta-soc2"

    vanta =
      mail("vanta-soc2", "Complete Vanta SOC 2 training by Dec 24")
      |> Map.put("url", vanta_url)

    {:ok, %{new: 1}} =
      collect(
        profile,
        "ca-mail",
        "gmail",
        [vanta],
        %{"truncated" => false},
        DateTime.add(day0, 60)
      )

    [row] = MemberSourceItems.pending(profile.id, 24)

    :ok =
      MemberSourceItems.settle([row], %{
        "outcome" => "quiet",
        "role" => "act",
        "due_at" => day11_ms,
        "at" => DateTime.to_unix(day0, :millisecond),
        "assessment" => %{"link" => "assigned", "due" => "2026-12-24T10:00:00Z"}
      })

    # Flood 30 newer quiet non-obligation items and drop Vanta from non-truncated Gmail current_keys.
    noise = for i <- 1..30, do: mail("noise-#{i}", "Newsletter #{i}")

    {:ok, _} =
      collect(
        profile,
        "ca-mail",
        "gmail",
        noise,
        %{"truncated" => false},
        DateTime.add(day0, 3_600)
      )

    for n <- MemberSourceItems.pending(profile.id, 40) do
      :ok =
        MemberSourceItems.settle([n], %{
          "outcome" => "quiet",
          "role" => "reference",
          "at" => DateTime.to_unix(day0, :millisecond) + 3_600_000,
          "assessment" => %{"link" => "subscribed"}
        })
    end

    # active_obligations/2 must surface Vanta ahead of the 30 newer quiet items.
    assert [%{item_key: "vanta-soc2"}] = MemberSourceItems.active_obligations(profile.id, 12)

    # Day 6 sweep (past 5-day retention) must NOT delete the active due_at obligation.
    SystemsClock.advance(6 * 86_400_000)
    day6 = SystemsClock.utc_now()
    _ = MemberSourceItems.expire(day6)
    assert Repo.get(MemberSourceItem, row.id) != nil

    # Day 10 (20h before due_at): next_wakeup_at schedules the off-window Gmail due_at.
    day10_ms = day11_ms - 20 * 3_600_000
    assert MemberSourceItems.next_wakeup_at(profile.id, day10_ms) == day11_ms

    # Day 11 wakeup: Vanta enters pending/2 even though it left Gmail's 7-day window.
    SystemsClock.advance(5 * 86_400_000)
    assert "vanta-soc2" in Enum.map(MemberSourceItems.pending(profile.id, 24), & &1.item_key)

    # Closing by URL clears due_at and stops future wakeups.
    assert 1 == MemberSourceItems.clear_due_by_url(profile.id, vanta_url, SystemsClock.utc_now())
    refute "vanta-soc2" in Enum.map(MemberSourceItems.pending(profile.id, 24), & &1.item_key)
    assert MemberSourceItems.active_obligations(profile.id, 12) == []
  end

  test "Comma.OpenThreads.upsert_assigned/3 persists multi-day assigned obligations, respects tombstones, and resolves by URL" do
    {profile, _workspace} = profile_fixture!()
    now = ~U[2026-12-10 02:00:00.000000Z]

    Repo.get!(RecommendationProfile, profile.id)
    |> Ecto.Changeset.change(sources: [%{"connectionId" => "src-gmail", "enabled" => true}])
    |> Repo.update!()

    url = "https://mail.google.com/mail/u/0/#inbox/vanta-1224"

    assert {:ok, :ok} =
             Comma.OpenThreads.upsert_assigned(
               profile.id,
               %{
                 source_id: "src-gmail",
                 toolkit: "gmail",
                 thread_key: "gmail:vanta-1224",
                 summary: "Complete Vanta SOC 2 compliance tasks",
                 quote: "Due Dec 24 before audit freeze",
                 counterpart: "Vanta <noreply@vanta.com>",
                 url: url,
                 due_on: ~D[2026-12-24],
                 evidence_at: now
               },
               now: now
             )

    assert [thread] = Comma.OpenThreads.list(profile.id, now)
    assert thread.kind == "assigned"
    assert thread.status == "open"
    assert thread.due_on == ~D[2026-12-24]

    # Survives beyond 45d evidence age when due_on is still upcoming.
    day50 = DateTime.add(now, 50 * 86_400, :second)

    assert {:ok, :ok} =
             Comma.OpenThreads.upsert_assigned(
               profile.id,
               %{
                 source_id: "src-gmail",
                 toolkit: "gmail",
                 thread_key: "gmail:vanta-1224",
                 summary: "Complete Vanta SOC 2 compliance tasks",
                 url: url,
                 due_on: Date.add(DateTime.to_date(day50), 5),
                 evidence_at: now
               },
               now: now
             )

    assert 0 == Comma.OpenThreads.expire_all(day50)
    assert [_still_open] = Comma.OpenThreads.list(profile.id, day50)

    # Resolving by URL with corrected?: true prevents subsequent re-upsert resurrection.
    assert {:ok, 1} =
             Comma.OpenThreads.resolve_by_url(profile.id, url, now: now, corrected?: true)

    assert {:ok, :ok} =
             Comma.OpenThreads.upsert_assigned(
               profile.id,
               %{
                 source_id: "src-gmail",
                 toolkit: "gmail",
                 thread_key: "gmail:vanta-1224",
                 summary: "Complete Vanta SOC 2 compliance tasks",
                 url: url,
                 due_on: ~D[2026-12-24],
                 evidence_at: DateTime.add(now, 3_600)
               },
               now: DateTime.add(now, 3_600)
             )

    assert [closed] = Comma.OpenThreads.list(profile.id, now)
    assert closed.status == "resolved"
    assert closed.corrected_at != nil
  end

  test "clear_due_by_url/3 atomically resolves deferred rows while preserving prep_* metadata" do
    SystemsClock.manual()
    on_exit(fn -> SystemsClock.reset() end)

    {profile, _workspace} = profile_fixture!()
    t0 = SystemsClock.utc_now()

    source_id = "src-atomic"
    url_a = "https://mail.google.com/mail/u/0/#inbox/atomic-a"

    {:ok, _} =
      collect(
        profile,
        source_id,
        "gmail",
        [mail("base-1", "Baseline")],
        %{},
        t0
      )

    SystemsClock.advance(60_000)
    t1 = SystemsClock.utc_now()
    t1_ms = DateTime.to_unix(t1, :millisecond)

    {:ok, _} =
      collect(
        profile,
        source_id,
        "gmail",
        [mail("atomic-a", "Matter A") |> Map.put("url", url_a)],
        %{},
        t1
      )

    [row_a] = MemberSourceItems.pending(profile.id, 10)

    :ok =
      MemberSourceItems.settle([row_a], %{
        "outcome" => "deferred",
        "reason" => "quiet_hours",
        "pool" => "ordinary",
        "at" => t1_ms,
        "next_at" => t1_ms + 60_000,
        "due_at" => t1_ms + 3_600_000,
        "assessment" => %{"role" => "act", "cost" => "slip"}
      })

    :ok = MemberSourceItems.merge_attention(row_a, %{"prep_start_ms" => t1_ms + 1_800_000})

    assert 1 == MemberSourceItems.clear_due_by_url(profile.id, url_a, DateTime.add(t1, 180))
    resolved_a = Repo.get!(MemberSourceItem, row_a.id)
    assert resolved_a.attention["outcome"] == "resolved"
    refute Map.has_key?(resolved_a.attention, "due_at")
    refute Map.has_key?(resolved_a.attention, "next_at")
    assert resolved_a.attention["prep_start_ms"] == t1_ms + 1_800_000
  end

  test "ready_followup_pending?/1 includes unscreened items and due deferred wakeups while excluding retry items" do
    SystemsClock.manual()
    on_exit(fn -> SystemsClock.reset() end)

    {profile, _workspace} = profile_fixture!()
    t0 = SystemsClock.utc_now()
    source_id = "src-followup"

    {:ok, _} =
      collect(
        profile,
        source_id,
        "gmail",
        [mail("base-f", "Baseline")],
        %{},
        t0
      )

    refute MemberSourceItems.ready_followup_pending?(profile.id)

    SystemsClock.advance(60_000)
    t1 = SystemsClock.utc_now()
    t1_ms = DateTime.to_unix(t1, :millisecond)

    {:ok, _} =
      collect(
        profile,
        source_id,
        "gmail",
        [mail("f-1", "Due deferred candidate")],
        %{},
        t1
      )

    assert MemberSourceItems.ready_followup_pending?(profile.id)

    [item] = MemberSourceItems.pending(profile.id, 10)

    # Settled as retry -> excluded so failed items respect backoff.
    :ok =
      MemberSourceItems.settle([item], %{
        "outcome" => "retry",
        "attempts" => 1,
        "failures" => 1,
        "at" => t1_ms
      })

    refute MemberSourceItems.ready_followup_pending?(profile.id)

    # Settled as deferred in the future -> false until next_at arrives, then true.
    :ok =
      MemberSourceItems.settle([item], %{
        "outcome" => "deferred",
        "reason" => "notification_budget",
        "pool" => "ordinary",
        "at" => t1_ms,
        "next_at" => t1_ms + 60_000,
        "rechecks" => 1
      })

    refute MemberSourceItems.ready_followup_pending?(profile.id)

    SystemsClock.advance(60_000)
    assert MemberSourceItems.ready_followup_pending?(profile.id)
  end

  test "settle_if_pending/2 updates pending items while preserving prep_* and never overwrites terminal outcomes" do
    {profile, _workspace} = profile_fixture!()
    t0 = SystemsClock.utc_now()
    t0_ms = DateTime.to_unix(t0, :millisecond)
    source_id = "src-settle-if-pending"

    {:ok, _} = collect(profile, source_id, "gmail", [mail("base-sip", "Base")], %{}, t0)

    {:ok, _} =
      collect(
        profile,
        source_id,
        "gmail",
        [mail("sip-1", "Alert 1"), mail("sip-2", "Alert 2")],
        %{},
        DateTime.add(t0, 60)
      )

    [item1, item2] =
      from(i in items(profile.id),
        where: i.item_key in ["sip-1", "sip-2"],
        order_by: [asc: i.item_key]
      )
      |> Repo.all()

    :ok = MemberSourceItems.merge_attention(item1, %{"prep_start_ms" => t0_ms + 1_800_000})

    assert 1 ==
             MemberSourceItems.settle_if_pending([item1], %{
               "outcome" => "deferred",
               "at" => t0_ms + 1_000,
               "reason" => "quiet_hours",
               "next_at" => t0_ms + 60_000
             })

    deferred = Repo.get!(MemberSourceItem, item1.id)
    assert deferred.attention["outcome"] == "deferred"
    assert deferred.attention["prep_start_ms"] == t0_ms + 1_800_000

    # A second deferral updates an existing deferred item.
    assert 1 ==
             MemberSourceItems.settle_if_pending([item1], %{
               "outcome" => "deferred",
               "at" => t0_ms + 2_000,
               "reason" => "in_meeting",
               "next_at" => t0_ms + 120_000
             })

    assert Repo.get!(MemberSourceItem, item1.id).attention["next_at"] == t0_ms + 120_000

    # Terminal outcomes are never overwritten back to deferred.
    for terminal <- ~w(routed routed_earlier resolved dismissed duplicate off) do
      :ok = MemberSourceItems.settle([item2], %{"outcome" => terminal, "at" => t0_ms + 3_000})

      assert 0 ==
               MemberSourceItems.settle_if_pending([item2], %{
                 "outcome" => "deferred",
                 "at" => t0_ms + 4_000,
                 "reason" => "quiet_hours"
               })

      assert Repo.get!(MemberSourceItem, item2.id).attention["outcome"] == terminal
    end

    # Fingerprint mismatch also refuses stale settlement (0 rows updated).
    stale_item1 = %{item1 | fingerprint: "stale-fingerprint"}

    assert 0 ==
             MemberSourceItems.settle_if_pending([stale_item1], %{
               "outcome" => "deferred",
               "at" => t0_ms + 5_000,
               "next_at" => t0_ms + 999_000
             })

    assert Repo.get!(MemberSourceItem, item1.id).attention["next_at"] == t0_ms + 120_000

    # Concurrent clear_due_by_url marks item1 resolved; a late settle_if_pending updates 0 rows.
    :ok =
      MemberSourceItems.settle([item1], %{
        "outcome" => "quiet",
        "at" => t0_ms + 5_500,
        "due_at" => t0_ms + 3_600_000
      })

    assert 1 ==
             MemberSourceItems.clear_due_by_url(
               profile.id,
               item1.url,
               DateTime.from_unix!(t0_ms + 6_000, :millisecond)
             )

    assert 0 ==
             MemberSourceItems.settle_if_pending([item1], %{
               "outcome" => "retry",
               "at" => t0_ms + 7_000,
               "attempts" => 1
             })

    assert Repo.get!(MemberSourceItem, item1.id).attention["outcome"] == "resolved"
  end

  test "stale (>24h) legacy budget-deferred rows expire for in-current wakeup, off-window wakeup, and retention while preserving fresh, non-budget, and due_at rows" do
    {profile, _workspace} = profile_fixture!()
    hour_s = 3_600
    hour_ms = hour_s * 1_000
    now_dt = SystemsClock.utc_now()
    now_ms = DateTime.to_unix(now_dt, :millisecond)
    t0 = DateTime.add(now_dt, -25 * hour_s, :second)

    slack = fn key, text ->
      mail(key, text)
      |> Map.put("toolkit", "slack")
      |> Map.put("app", "Slack")
      |> Map.put("url", "https://acme.slack.com/archives/C1/p" <> key)
    end

    assert {:ok, _} = record(profile, %{"ca-s" => []}, ["ca-s"], t0)

    legacy_reasons = ~w(
      notification_budget
      handoff_budget
      budgets
      prep_budget
      screen_cap
      daily_cap
      spacing
    )

    stale_legacy_items =
      for r <- legacy_reasons, do: slack.("stale-#{r}", "Old #{r} message")

    stale_with_due = slack.("stale-legacy-due", "Old budget row with real deadline")
    stale_quiet_hours = slack.("stale-quiet-hours", "Quiet hours deferral")
    stale_in_meeting = slack.("stale-in-meeting", "Meeting deferral")
    stale_waiting = slack.("stale-waiting", "Waiting item")
    stale_off_window = slack.("stale-off-window", "Off-window legacy row")
    fresh_legacy = slack.("fresh-legacy", "Fresh budget row")

    all_stale =
      stale_legacy_items ++
        [stale_with_due, stale_quiet_hours, stale_in_meeting, stale_waiting, stale_off_window]

    assert {:ok, _} = record(profile, %{"ca-s" => all_stale}, ["ca-s"], t0)

    # Record fresh_legacy 2 hours after t0 (23h before now_dt) while stale items remain 25h old.
    # Freeze collected_at at t_fresh so stale_off_window still satisfies
    # `changed_at >= collected_at - 24h` yet violates `changed_at >= now - 24h`.
    t_fresh = DateTime.add(t0, 2 * hour_s, :second)

    kept_current =
      stale_legacy_items ++
        [stale_with_due, stale_quiet_hours, stale_in_meeting, stale_waiting, fresh_legacy]

    assert {:ok, _} = record(profile, %{"ca-s" => kept_current}, ["ca-s"], t_fresh)

    future_next = now_ms + 60_000

    by_key = fn key ->
      Repo.one!(from(i in items(profile.id), where: i.item_key == ^key))
    end

    for r <- legacy_reasons do
      :ok =
        MemberSourceItems.settle([by_key.("stale-#{r}")], %{
          "outcome" => "deferred",
          "reason" => r,
          "pool" => "ordinary",
          "next_at" => future_next
        })
    end

    :ok =
      MemberSourceItems.settle([by_key.("stale-off-window")], %{
        "outcome" => "deferred",
        "reason" => "notification_budget",
        "pool" => "ordinary",
        "next_at" => now_ms - 1_000
      })

    # Stale legacy budget rows (both in-current future next_at and off-window past next_at)
    # neither appear as pending nor schedule a wakeup (even after crossing future_next).
    :ok = MemberSourceItems.settle([by_key.("fresh-legacy")], %{"outcome" => "quiet"})
    :ok = MemberSourceItems.settle([by_key.("stale-legacy-due")], %{"outcome" => "quiet"})
    :ok = MemberSourceItems.settle([by_key.("stale-quiet-hours")], %{"outcome" => "quiet"})
    :ok = MemberSourceItems.settle([by_key.("stale-in-meeting")], %{"outcome" => "quiet"})
    :ok = MemberSourceItems.settle([by_key.("stale-waiting")], %{"outcome" => "quiet"})

    assert MemberSourceItems.next_wakeup_at(profile.id, now_ms) == nil
    assert MemberSourceItems.pending(profile.id, 50) == []

    # Fresh legacy row (23h old, next_at in 60s -> 23h01m old at wakeup) DOES schedule wakeup.
    :ok =
      MemberSourceItems.settle([by_key.("fresh-legacy")], %{
        "outcome" => "deferred",
        "reason" => "notification_budget",
        "pool" => "ordinary",
        "next_at" => future_next
      })

    assert MemberSourceItems.next_wakeup_at(profile.id, now_ms) == future_next

    # Fresh legacy row whose future next_at lands at >24h after changed_at (e.g. +2h -> 25h old)
    # does NOT schedule a doomed wakeup.
    :ok =
      MemberSourceItems.settle([by_key.("fresh-legacy")], %{
        "outcome" => "deferred",
        "reason" => "notification_budget",
        "pool" => "ordinary",
        "next_at" => now_ms + 2 * hour_ms
      })

    assert MemberSourceItems.next_wakeup_at(profile.id, now_ms) == nil

    # Set due next_at on every row: stale legacy budget rows (without due_at) stay excluded,
    # while fresh legacy, stale legacy with due_at, non-budget deferrals, and waiting rows wake.
    due_now = now_ms - 1_000

    for r <- legacy_reasons do
      :ok =
        MemberSourceItems.settle([by_key.("stale-#{r}")], %{
          "outcome" => "deferred",
          "reason" => r,
          "pool" => "ordinary",
          "next_at" => due_now
        })
    end

    :ok =
      MemberSourceItems.settle([by_key.("fresh-legacy")], %{
        "outcome" => "deferred",
        "reason" => "notification_budget",
        "pool" => "ordinary",
        "next_at" => due_now
      })

    :ok =
      MemberSourceItems.settle([by_key.("stale-legacy-due")], %{
        "outcome" => "deferred",
        "reason" => "notification_budget",
        "pool" => "ordinary",
        "next_at" => due_now,
        "due_at" => due_now
      })

    :ok =
      MemberSourceItems.settle([by_key.("stale-quiet-hours")], %{
        "outcome" => "deferred",
        "reason" => "quiet_hours",
        "pool" => "ordinary",
        "next_at" => due_now
      })

    :ok =
      MemberSourceItems.settle([by_key.("stale-in-meeting")], %{
        "outcome" => "deferred",
        "reason" => "in_meeting",
        "pool" => "ordinary",
        "next_at" => due_now
      })

    :ok =
      MemberSourceItems.settle([by_key.("stale-waiting")], %{
        "outcome" => "waiting",
        "next_at" => due_now
      })

    pending_keys =
      profile.id
      |> MemberSourceItems.pending(50)
      |> Enum.map(& &1.item_key)
      |> Enum.sort()

    assert pending_keys == [
             "fresh-legacy",
             "stale-in-meeting",
             "stale-legacy-due",
             "stale-quiet-hours",
             "stale-waiting"
           ]

    # A new content change on a stale legacy row resets attention & changed_at, making it pending again.
    updated_item = slack.("stale-notification_budget", "Brand new reply on old thread")
    t_upd = SystemsClock.utc_now()

    assert {:ok, %{changed: 1}} =
             record(
               profile,
               %{"ca-s" => [updated_item | kept_current -- [hd(stale_legacy_items)]]},
               ["ca-s"],
               t_upd
             )

    pending_after_change =
      profile.id
      |> MemberSourceItems.pending(50)
      |> Enum.map(& &1.item_key)

    assert "stale-notification_budget" in pending_after_change

    # Retention ordering: under the 400-item per-source cap, stale legacy budget rows (no due_at)
    # no longer hold priority 2 and are evicted ahead of 402 newer unjudged rows, while stale-legacy-due stays.
    {cap_profile, _} = profile_fixture!()
    cap_t0 = DateTime.add(t_upd, -30 * hour_s, :second)
    assert {:ok, _} = record(cap_profile, %{"ca-cap" => []}, ["ca-cap"], cap_t0)
    old_budget = mail("cap-old-budget", "Old budget item")
    old_budget_due = mail("cap-old-budget-due", "Old budget item with due")

    assert {:ok, _} =
             record(cap_profile, %{"ca-cap" => [old_budget, old_budget_due]}, ["ca-cap"], cap_t0)

    [r1, r2] =
      Enum.map(["cap-old-budget", "cap-old-budget-due"], fn k ->
        Repo.one!(from(i in items(cap_profile.id), where: i.item_key == ^k))
      end)

    :ok =
      MemberSourceItems.settle([r1], %{
        "outcome" => "deferred",
        "reason" => "notification_budget",
        "next_at" => DateTime.to_unix(t_upd, :millisecond) + 60_000
      })

    :ok =
      MemberSourceItems.settle([r2], %{
        "outcome" => "deferred",
        "reason" => "notification_budget",
        "next_at" => DateTime.to_unix(t_upd, :millisecond) + 60_000,
        "due_at" => DateTime.to_unix(t_upd, :millisecond) + 60_000
      })

    fillers = for idx <- 1..402, do: mail("cap-fill-#{idx}", "Filler #{idx}")

    assert {:ok, _} =
             record(
               cap_profile,
               %{"ca-cap" => Enum.take(fillers, 200)},
               ["ca-cap"],
               DateTime.add(t_upd, 1, :second)
             )

    assert {:ok, _} =
             record(
               cap_profile,
               %{"ca-cap" => Enum.drop(fillers, 200)},
               ["ca-cap"],
               DateTime.add(t_upd, 2, :second)
             )

    remaining = Repo.all(from(i in items(cap_profile.id), select: i.item_key))
    refute "cap-old-budget" in remaining
    assert "cap-old-budget-due" in remaining

    # Within history tier 0, a stale (>24h) legacy budget row still returned on the current page
    # whose last_seen_at fell within the 6h touch throttle stays ahead of newer off-page quiet
    # history across two consecutive scrapes so it is not evicted and re-inserted as fresh.
    {page_profile, _} = profile_fixture!()
    page_now = DateTime.add(t_upd, 10, :second)
    page_old_changed = DateTime.add(page_now, -25 * hour_s, :second)
    assert {:ok, _} = record(page_profile, %{"ca-p" => []}, ["ca-p"], page_old_changed)

    in_page_old = mail("in-page-old-budget", "Still on page old budget")
    assert {:ok, _} = record(page_profile, %{"ca-p" => [in_page_old]}, ["ca-p"], page_old_changed)

    in_page_row =
      Repo.one!(from(i in items(page_profile.id), where: i.item_key == "in-page-old-budget"))

    :ok =
      MemberSourceItems.settle([in_page_row], %{
        "outcome" => "deferred",
        "reason" => "notification_budget",
        "next_at" => DateTime.to_unix(page_now, :millisecond) + 60_000
      })

    # Seed 399 off-page quiet history rows with last_seen_at 30m ago, while in_page_old was
    # last seen 1h ago (inside the 6h touch throttle so unchanged recording does not bump it).
    quiet_t = DateTime.add(page_now, -1_800, :second)
    quiet_items = for idx <- 1..399, do: mail("quiet-hist-#{idx}", "Quiet #{idx}")
    assert {:ok, _} = record(page_profile, %{"ca-p" => quiet_items}, ["ca-p"], quiet_t)

    quiet_rows =
      Repo.all(from(i in items(page_profile.id), where: like(i.item_key, "quiet-hist-%")))

    :ok = MemberSourceItems.settle(quiet_rows, %{"outcome" => "quiet"})

    Repo.update_all(from(i in MemberSourceItem, where: i.id == ^in_page_row.id),
      set: [last_seen_at: DateTime.add(page_now, -3_600, :second)]
    )

    new_arrival = mail("page-new-arrival", "Brand new item")

    assert {:ok, %{new: 1, changed: 0}} =
             record(page_profile, %{"ca-p" => [in_page_old, new_arrival]}, ["ca-p"], page_now)

    kept_keys_1 = Repo.all(from(i in items(page_profile.id), select: i.item_key))
    assert "in-page-old-budget" in kept_keys_1
    assert length(kept_keys_1) == 400

    assert {:ok, %{new: 0, changed: 0}} =
             record(
               page_profile,
               %{"ca-p" => [in_page_old, new_arrival]},
               ["ca-p"],
               DateTime.add(page_now, 60, :second)
             )

    refute "in-page-old-budget" in Enum.map(
             MemberSourceItems.pending(page_profile.id, 50),
             & &1.item_key
           )
  end

  test "lane_baselines timestamps suppress historical expanded mail items across truncation and reset on re-baseline" do
    {profile, _} = profile_fixture!()
    t0 = ~U[2026-12-15 08:00:00.000000Z]
    t1 = ~U[2026-12-15 09:00:00.000000Z]
    t2 = ~U[2026-12-15 09:15:00.000000Z]

    Repo.get!(RecommendationProfile, profile.id)
    |> Ecto.Changeset.change(
      sources: [
        %{"connectionId" => "ca-out", "enabled" => true},
        %{"connectionId" => "ca-slack", "enabled" => true}
      ]
    )
    |> Repo.update!()

    out_item = fn key, rel, ts, opts ->
      %{
        "item_key" => key,
        "toolkit" => "outlook",
        "app" => "Outlook",
        "url" => "https://outlook.office.com/mail/#{key}",
        "title" => "Subject #{key}",
        "excerpt" => "Body #{key}",
        "relationship" => rel,
        "facts" => if(ts, do: %{"messageTimestamp" => ts}, else: %{}),
        "provider_ids" => %{
          "messageId" => Keyword.get(opts, :msg_id, key),
          "threadId" => Keyword.get(opts, :thread_id, "t-#{key}")
        }
      }
    end

    rec = fn items, lanes, at ->
      MemberSourceItems.record(
        profile.id,
        %{
          collected: %{
            "ca-out" => %{
              "toolkit" => "outlook",
              "app" => "Outlook",
              "items" => items,
              "lanes" => lanes
            }
          }
        },
        ["ca-out", "ca-slack"],
        at
      )
    end

    # Baseline both sources before expanded lanes are enabled.
    assert {:ok, %{new: 0, changed: 0}} =
             MemberSourceItems.record(
               profile.id,
               %{
                 collected: %{
                   "ca-out" => %{
                     "toolkit" => "outlook",
                     "app" => "Outlook",
                     "items" => [
                       out_item.(
                         "in-1",
                         "your_recent_inbox_and_upcoming_events",
                         "2026-12-15T07:00:00Z",
                         []
                       )
                     ]
                   },
                   "ca-slack" => %{
                     "toolkit" => "slack",
                     "app" => "Slack",
                     "items" => []
                   }
                 }
               },
               ["ca-out", "ca-slack"],
               t0
             )

    # First run with expanded lane enabled: existing folder item (even timestamped at t1) is baselined.
    old_seen = out_item.("f-old-1", "in_your_mail_folder", "2026-12-15T09:00:00Z", [])
    unreported = out_item.("r-unrep", "replied_in_your_thread", "2026-12-15T09:00:00Z", [])
    assert {:ok, %{new: 0, changed: 0}} = rec.([old_seen, unreported], ["outlook_folders"], t1)
    refute MemberSourceItems.pending?(profile.id)

    state =
      Repo.get_by!(Comma.Data.MemberSourceState, profile_id: profile.id, source_id: "ca-out")

    assert Map.has_key?(state.lane_baselines, "outlook_folders")
    refute Map.has_key?(state.lane_baselines, "outlook_sent_replies")

    # Second run: a previously truncated older item (< t1) and an undated item remain baselined,
    # while a genuinely new item (>= t1) becomes pending.
    old_late = out_item.("f-old-2", "in_your_mail_folder", "2026-12-15T08:30:00Z", [])
    undated = out_item.("f-nodate", "in_your_mail_folder", nil, [])
    fresh = out_item.("f-new", "in_your_mail_folder", "2026-12-15T09:05:00Z", [])

    assert {:ok, %{new: 1, changed: 0}} =
             rec.([old_seen, old_late, undated, fresh], ["outlook_folders"], t2)

    assert Enum.map(MemberSourceItems.pending(profile.id, 10), & &1.item_key) == ["f-new"]

    # Slack replied_in_your_thread is unaffected by mail lane_baselines.
    slack_reply = %{
      "item_key" => "sl-1",
      "toolkit" => "slack",
      "app" => "Slack",
      "url" => "https://team.slack.com/archives/C1/p1",
      "title" => "Reply",
      "excerpt" => "Reply",
      "relationship" => "replied_in_your_thread",
      "facts" => %{"ts" => "1797325500.000100"},
      "provider_ids" => %{}
    }

    assert {:ok, %{new: 1, changed: 0}} =
             MemberSourceItems.record(
               profile.id,
               %{
                 collected: %{
                   "ca-slack" => %{
                     "toolkit" => "slack",
                     "app" => "Slack",
                     "items" => [slack_reply]
                   }
                 }
               },
               ["ca-out", "ca-slack"],
               t2
             )

    # Re-baseline after >5 days resets lane_baselines and baselines everything cleanly.
    t_gap = DateTime.add(t2, 6 * 86_400, :second)
    assert {:ok, %{new: 0, changed: 0}} = rec.([], ["outlook_sent_replies"], t_gap)

    state_gap =
      Repo.get_by!(Comma.Data.MemberSourceState, profile_id: profile.id, source_id: "ca-out")

    assert Map.keys(state_gap.lane_baselines) == ["outlook_sent_replies"]
  end

  test "pool-level mail identity dedup suppresses moves while preserving junk upgrades, unjudged moves, and relationship-only rebases" do
    {profile, _} = profile_fixture!()
    t0 = ~U[2026-12-15 08:00:00.000000Z]
    t1 = ~U[2026-12-15 08:15:00.000000Z]
    t2 = ~U[2026-12-15 08:30:00.000000Z]
    t3 = ~U[2026-12-15 08:45:00.000000Z]

    Repo.get!(RecommendationProfile, profile.id)
    |> Ecto.Changeset.change(
      sources: [
        %{"connectionId" => "ca-out", "enabled" => true},
        %{"connectionId" => "ca-gm", "enabled" => true}
      ]
    )
    |> Repo.update!()

    rec = fn sid, tk, items, lanes, at ->
      MemberSourceItems.record(
        profile.id,
        %{
          collected: %{sid => %{"toolkit" => tk, "app" => tk, "items" => items, "lanes" => lanes}}
        },
        ["ca-out", "ca-gm"],
        at
      )
    end

    assert {:ok, _} = rec.("ca-out", "outlook", [], ~w(outlook_folders outlook_sent_replies), t0)
    assert {:ok, _} = rec.("ca-gm", "gmail", [], ~w(gmail_sent_replies), t0)

    inbox_msg = %{
      "item_key" => "out-inbox-1",
      "toolkit" => "outlook",
      "url" => "https://outlook.office.com/mail/1",
      "title" => "Ticket",
      "excerpt" => "Reply",
      "relationship" => "your_recent_inbox_and_upcoming_events",
      "facts" => %{"messageTimestamp" => "2026-12-15T08:05:00Z"},
      "provider_ids" => %{"messageId" => "m1", "threadId" => "conv-1"}
    }

    junk_msg = %{
      "item_key" => "out-junk-1",
      "toolkit" => "outlook",
      "url" => "https://outlook.office.com/mail/j1",
      "title" => "Bug",
      "excerpt" => "Crash",
      "relationship" => "in_your_junk_folder",
      "facts" => %{"messageTimestamp" => "2026-12-15T08:06:00Z"},
      "provider_ids" => %{"messageId" => "mj1", "threadId" => "conv-j"}
    }

    unjudged_msg = %{
      "item_key" => "out-unj-1",
      "toolkit" => "outlook",
      "url" => "https://outlook.office.com/mail/u1",
      "title" => "Pending",
      "excerpt" => "Hi",
      "relationship" => "your_recent_inbox_and_upcoming_events",
      "facts" => %{"messageTimestamp" => "2026-12-15T08:07:00Z"},
      "provider_ids" => %{"messageId" => "mu1", "threadId" => "conv-u"}
    }

    assert {:ok, %{new: 3, changed: 0}} =
             rec.("ca-out", "outlook", [inbox_msg, junk_msg, unjudged_msg], [], t1)

    row_in = Repo.one!(from(i in items(profile.id), where: i.item_key == "out-inbox-1"))
    row_junk = Repo.one!(from(i in items(profile.id), where: i.item_key == "out-junk-1"))

    :ok =
      MemberSourceItems.settle([row_in], %{
        "outcome" => "resolved",
        "due_at" => DateTime.to_unix(t3, :millisecond) + 60_000,
        "next_at" => DateTime.to_unix(t3, :millisecond) + 60_000
      })

    :ok = MemberSourceItems.settle([row_junk], %{"outcome" => "quiet"})

    # Move all three to new URLs/IDs with same (threadId, messageTimestamp) (incl. timezone offset).
    moved_in = %{
      inbox_msg
      | "item_key" => "out-news-1",
        "url" => "https://outlook.office.com/mail/1-moved",
        "relationship" => "in_your_mail_folder",
        "facts" => %{"messageTimestamp" => "2026-12-15T16:05:00+08:00"},
        "provider_ids" => %{"messageId" => "m1-moved", "threadId" => "conv-1"}
    }

    promoted_junk = %{
      junk_msg
      | "item_key" => "out-news-j1",
        "url" => "https://outlook.office.com/mail/j1-moved",
        "relationship" => "in_your_mail_folder",
        "provider_ids" => %{"messageId" => "mj1-moved", "threadId" => "conv-j"}
    }

    moved_unjudged = %{
      unjudged_msg
      | "item_key" => "out-news-u1",
        "url" => "https://outlook.office.com/mail/u1-moved",
        "relationship" => "in_your_mail_folder",
        "provider_ids" => %{"messageId" => "mu1-moved", "threadId" => "conv-u"}
    }

    # moved_in relocates in place (same id, resolved outcome without due_at/next_at);
    # promoted_junk (trust upgrade) and moved_unjudged (still pending) stay pending.
    assert {:ok, %{new: 2, changed: 0}} =
             rec.("ca-out", "outlook", [moved_in, promoted_junk, moved_unjudged], [], t2)

    assert is_nil(Repo.get_by(MemberSourceItem, profile_id: profile.id, item_key: "out-inbox-1"))
    moved_row = Repo.one!(from(i in items(profile.id), where: i.item_key == "out-news-1"))
    assert moved_row.id == row_in.id
    assert moved_row.attention == %{"outcome" => "resolved"}
    assert moved_row.provider_ids["_prior_urls"] == [inbox_msg["url"]]

    assert Enum.sort(Enum.map(MemberSourceItems.pending(profile.id, 10), & &1.item_key)) ==
             ["out-news-j1", "out-news-u1"]

    # Relationship-only transition between trusted mail relations rebases in place without clearing attention.
    :ok =
      MemberSourceItems.settle(
        [Repo.get_by!(MemberSourceItem, profile_id: profile.id, item_key: "out-news-j1")],
        %{"outcome" => "quiet"}
      )

    rel_changed = %{promoted_junk | "relationship" => "replied_in_your_thread"}
    assert {:ok, %{new: 0, changed: 0}} = rec.("ca-out", "outlook", [rel_changed], [], t3)
    rebased_row = Repo.get_by!(MemberSourceItem, profile_id: profile.id, item_key: "out-news-j1")
    assert rebased_row.relationship == "replied_in_your_thread"
    assert rebased_row.attention == %{"outcome" => "quiet"}

    # Gmail relabel (#inbox -> #all) deduplicates by provider_ids.messageId.
    gm_in = %{
      "item_key" => "gm-in-1",
      "toolkit" => "gmail",
      "url" => "https://mail.google.com/mail/?authuser=me#inbox/gm1",
      "title" => "Hello",
      "excerpt" => "Hi",
      "relationship" => "awaiting_your_reply",
      "facts" => %{"messageTimestamp" => "2026-12-15T08:10:00Z"},
      "provider_ids" => %{"messageId" => "gm1", "threadId" => "gt1"}
    }

    assert {:ok, %{new: 1, changed: 0}} = rec.("ca-gm", "gmail", [gm_in], [], t1)

    :ok =
      MemberSourceItems.settle(
        [Repo.get_by!(MemberSourceItem, profile_id: profile.id, item_key: "gm-in-1")],
        %{"outcome" => "dismissed"}
      )

    gm_all = %{
      gm_in
      | "item_key" => "gm-all-1",
        "url" => "https://mail.google.com/mail/?authuser=me#all/gm1",
        "relationship" => "replied_in_your_thread"
    }

    gm_old = Repo.get_by!(MemberSourceItem, profile_id: profile.id, item_key: "gm-in-1")

    assert {:ok, %{new: 0, changed: 0}} = rec.("ca-gm", "gmail", [gm_all], [], t2)
    assert is_nil(Repo.get_by(MemberSourceItem, profile_id: profile.id, item_key: "gm-in-1"))
    gm_row = Repo.get_by!(MemberSourceItem, profile_id: profile.id, item_key: "gm-all-1")
    assert gm_row.id == gm_old.id
    assert gm_row.attention == %{"outcome" => "dismissed"}
    assert gm_row.provider_ids["_prior_urls"] == [gm_in["url"]]
  end

  test "move migration preserves retry and scheduled wakeups, bypasses lane_baselines for confirmed moves, rejects collisions, and stamps collected_at" do
    {profile, _} = profile_fixture!()
    t0 = ~U[2026-12-15 08:00:00.000000Z]
    t1 = ~U[2026-12-15 09:00:00.000000Z]
    t2 = ~U[2026-12-15 10:00:05.000000Z]
    read_t2_ms = DateTime.to_unix(~U[2026-12-15 10:00:00.000000Z], :millisecond)
    t3 = ~U[2026-12-15 10:15:00.000000Z]
    clock_ms = SystemsClock.system_time(:millisecond)

    Repo.get!(RecommendationProfile, profile.id)
    |> Ecto.Changeset.change(sources: [%{"connectionId" => "ca-out", "enabled" => true}])
    |> Repo.update!()

    rec = fn items, lanes, at, collected_ms ->
      source =
        %{
          "toolkit" => "outlook",
          "app" => "Outlook",
          "items" => items,
          "lanes" => lanes
        }
        |> then(&if(collected_ms, do: Map.put(&1, "collected_at", collected_ms), else: &1))

      MemberSourceItems.record(profile.id, %{collected: %{"ca-out" => source}}, ["ca-out"], at)
    end

    make = fn key, rel, ts, opts ->
      %{
        "item_key" => key,
        "toolkit" => "outlook",
        "url" => "https://outlook.office.com/mail/#{key}",
        "title" => Keyword.get(opts, :title, "Title #{key}"),
        "excerpt" => "Excerpt",
        "context" => %{"text" => Keyword.get(opts, :body, "Body #{key}")},
        "relationship" => rel,
        "facts" => %{"messageTimestamp" => ts, "sender" => Keyword.get(opts, :sender, "a@x.test")},
        "provider_ids" => %{
          "messageId" => Keyword.get(opts, :msg_id, key),
          "threadId" => Keyword.get(opts, :thread, "th-#{key}")
        }
      }
    end

    assert {:ok, _} = rec.([], [], t0, nil)

    # Seed pre-lane-stamp items: deferred (next_at only), deferred (due_at), retry, junk, unjudged, and resolved collision A.
    def_next =
      make.("dn-1", "your_recent_inbox_and_upcoming_events", "2026-12-15T08:10:00Z",
        title: "DN",
        body: "DN body"
      )

    def_due =
      make.("dd-1", "your_recent_inbox_and_upcoming_events", "2026-12-15T08:11:00Z",
        title: "DD",
        body: "DD body"
      )

    ret =
      make.("rt-1", "your_recent_inbox_and_upcoming_events", "2026-12-15T08:12:00Z",
        title: "RT",
        body: "RT body"
      )

    junk =
      make.("jk-1", "in_your_junk_folder", "2026-12-15T08:13:00Z", title: "JK", body: "JK body")

    unj =
      make.("uj-1", "your_recent_inbox_and_upcoming_events", "2026-12-15T08:14:00Z",
        title: "UJ",
        body: "UJ body"
      )

    col_a =
      make.("ca-1", "your_recent_inbox_and_upcoming_events", "2026-12-15T08:20:00Z",
        thread: "th-col",
        title: "Same",
        body: "First message"
      )

    assert {:ok, %{new: 6}} = rec.([def_next, def_due, ret, junk, unj, col_a], [], t1, nil)

    next_at = clock_ms + 300_000
    due_at = clock_ms + 600_000

    :ok =
      MemberSourceItems.settle(
        [Repo.get_by!(MemberSourceItem, profile_id: profile.id, item_key: "dn-1")],
        %{"outcome" => "deferred", "next_at" => next_at}
      )

    :ok =
      MemberSourceItems.settle(
        [Repo.get_by!(MemberSourceItem, profile_id: profile.id, item_key: "dd-1")],
        %{"outcome" => "deferred", "due_at" => due_at, "next_at" => due_at}
      )

    :ok =
      MemberSourceItems.settle(
        [Repo.get_by!(MemberSourceItem, profile_id: profile.id, item_key: "rt-1")],
        %{"outcome" => "retry", "attempts" => 1}
      )

    :ok =
      MemberSourceItems.settle(
        [Repo.get_by!(MemberSourceItem, profile_id: profile.id, item_key: "jk-1")],
        %{"outcome" => "quiet"}
      )

    :ok =
      MemberSourceItems.settle(
        [Repo.get_by!(MemberSourceItem, profile_id: profile.id, item_key: "ca-1")],
        %{"outcome" => "resolved"}
      )

    # Stamp outlook_folders using read-start 10:00:00Z while write time is 10:00:05Z.
    assert {:ok, %{new: 0}} =
             rec.([def_next, def_due, ret, junk, unj, col_a], ["outlook_folders"], t2, read_t2_ms)

    # Stale read predating read_t2_ms is discarded without replacing current_keys.
    assert {:ok, %{new: 0}} = rec.([], ["outlook_folders"], t2, read_t2_ms - 5_000)

    state =
      Repo.get_by!(Comma.Data.MemberSourceState, profile_id: profile.id, source_id: "ca-out")

    assert length(state.current_keys) == 6
    assert state.lane_baselines["outlook_folders"] == "2026-12-15T10:00:00.000Z"

    # Move all 5 pre-stamp items into outlook_folders + arrive 10:00:02Z (between read_t2 and t2) + same-thread same-ts distinct body col_b.
    moved = [
      %{
        def_next
        | "item_key" => "dn-2",
          "url" => "https://outlook.office.com/mail/dn-2",
          "relationship" => "in_your_mail_folder",
          "provider_ids" => %{"messageId" => "dn-2", "threadId" => "th-dn-1"}
      },
      %{
        def_due
        | "item_key" => "dd-2",
          "url" => "https://outlook.office.com/mail/dd-2",
          "relationship" => "in_your_mail_folder",
          "provider_ids" => %{"messageId" => "dd-2", "threadId" => "th-dd-1"}
      },
      %{
        ret
        | "item_key" => "rt-2",
          "url" => "https://outlook.office.com/mail/rt-2",
          "relationship" => "in_your_mail_folder",
          "provider_ids" => %{"messageId" => "rt-2", "threadId" => "th-rt-1"}
      },
      %{
        junk
        | "item_key" => "jk-2",
          "url" => "https://outlook.office.com/mail/jk-2",
          "relationship" => "in_your_mail_folder",
          "provider_ids" => %{"messageId" => "jk-2", "threadId" => "th-jk-1"}
      },
      %{
        unj
        | "item_key" => "uj-2",
          "url" => "https://outlook.office.com/mail/uj-2",
          "relationship" => "in_your_mail_folder",
          "provider_ids" => %{"messageId" => "uj-2", "threadId" => "th-uj-1"}
      },
      make.("mid-gap", "in_your_mail_folder", "2026-12-15T10:00:02Z",
        title: "Gap",
        body: "Arrived mid-read"
      ),
      make.("cb-1", "your_recent_inbox_and_upcoming_events", "2026-12-15T08:20:00Z",
        thread: "th-col",
        title: "Same",
        body: "Second message"
      )
    ]

    dn_old_id = Repo.get_by!(MemberSourceItem, profile_id: profile.id, item_key: "dn-1").id
    dd_old_id = Repo.get_by!(MemberSourceItem, profile_id: profile.id, item_key: "dd-1").id
    jk_snap = Repo.get_by!(MemberSourceItem, profile_id: profile.id, item_key: "jk-1")
    uj_snap = Repo.get_by!(MemberSourceItem, profile_id: profile.id, item_key: "uj-1")
    ca_old_id = Repo.get_by!(MemberSourceItem, profile_id: profile.id, item_key: "ca-1").id

    # rt-2, jk-2, uj-2, mid-gap, and cb-1 count as new (5); dn-2 & dd-2 relocate scheduled in place
    # without inflating new; cb-1 does NOT inherit resolved from col_a (distinct body, even inside Inbox).
    assert {:ok, %{new: 5, changed: 0}} =
             rec.(moved, ["outlook_folders"], t3, DateTime.to_unix(t3, :millisecond))

    assert is_nil(Repo.get_by(MemberSourceItem, profile_id: profile.id, item_key: "dn-1"))
    dn_new = Repo.get_by!(MemberSourceItem, profile_id: profile.id, item_key: "dn-2")
    assert dn_new.id == dn_old_id
    assert dn_new.baseline == false
    assert dn_new.attention == %{"outcome" => "deferred", "next_at" => next_at}
    assert dn_new.first_seen_at == t1
    assert dn_new.changed_at == t1
    assert dn_new.provider_ids["_prior_urls"] == [def_next["url"]]

    assert is_nil(Repo.get_by(MemberSourceItem, profile_id: profile.id, item_key: "dd-1"))
    dd_new = Repo.get_by!(MemberSourceItem, profile_id: profile.id, item_key: "dd-2")
    assert dd_new.id == dd_old_id
    assert dd_new.baseline == false
    assert dd_new.attention["due_at"] == due_at

    # Late junk-era settle on pre-upgrade snapshot is rejected (trust_upgrade clears _prior_fps & _prior_urls).
    :ok = MemberSourceItems.settle([jk_snap], %{"outcome" => "quiet"})
    jk_new = Repo.get_by!(MemberSourceItem, profile_id: profile.id, item_key: "jk-2")
    assert is_nil(jk_new.attention)
    refute Map.has_key?(jk_new.provider_ids, "_prior_urls")
    refute Map.has_key?(jk_new.provider_ids, "_prior_fps")

    rt_new = Repo.get_by!(MemberSourceItem, profile_id: profile.id, item_key: "rt-2")
    assert rt_new.baseline == false
    assert rt_new.attention == %{"outcome" => "retry", "attempts" => 1}

    cb_row = Repo.get_by!(MemberSourceItem, profile_id: profile.id, item_key: "cb-1")
    assert is_nil(cb_row.attention)

    assert MemberSourceItems.next_wakeup_at(profile.id, clock_ms) == next_at

    assert Enum.sort(Enum.map(MemberSourceItems.pending(profile.id, 20), & &1.item_key)) ==
             ["cb-1", "jk-2", "mid-gap", "rt-2", "uj-2"]

    # Late settlement on pre-move unjudged snapshot lands on the relocated row via _prior_fps.
    :ok = MemberSourceItems.settle([uj_snap], %{"outcome" => "routed"})

    assert Repo.get_by!(MemberSourceItem, profile_id: profile.id, item_key: "uj-2").attention[
             "outcome"
           ] == "routed"

    # Closing via the OLD URL resolves the relocated dd-2 row and clears its due_at.
    assert MemberSourceItems.clear_due_by_url(profile.id, def_due["url"], t3) == 1
    dd_closed = Repo.get_by!(MemberSourceItem, profile_id: profile.id, item_key: "dd-2")
    assert dd_closed.attention["outcome"] == "resolved"
    refute Map.has_key?(dd_closed.attention, "due_at")

    assert Enum.sort(MemberSourceItems.url_aliases(profile.id, def_due["url"])) ==
             Enum.sort([def_due["url"], dd_new.url])

    # 3-hop terminal move (ca-1 -> ca-2 -> ca-3) stays one row without false ambiguity.
    ca2 = %{
      col_a
      | "item_key" => "ca-2",
        "url" => "https://outlook.office.com/mail/ca-2",
        "provider_ids" => %{"messageId" => "ca-2", "threadId" => "th-col"}
    }

    ca3 = %{
      col_a
      | "item_key" => "ca-3",
        "url" => "https://outlook.office.com/mail/ca-3",
        "provider_ids" => %{"messageId" => "ca-3", "threadId" => "th-col"}
    }

    t4 = ~U[2026-12-15 10:20:00.000000Z]
    t5 = ~U[2026-12-15 10:25:00.000000Z]

    assert {:ok, %{new: 0}} =
             rec.(moved ++ [ca2], ["outlook_folders"], t4, DateTime.to_unix(t4, :millisecond))

    assert {:ok, %{new: 0}} =
             rec.(moved ++ [ca3], ["outlook_folders"], t5, DateTime.to_unix(t5, :millisecond))

    ca3_row = Repo.get_by!(MemberSourceItem, profile_id: profile.id, item_key: "ca-3")
    assert ca3_row.id == ca_old_id
    assert ca3_row.attention == %{"outcome" => "resolved"}
    assert is_nil(Repo.get_by(MemberSourceItem, profile_id: profile.id, item_key: "ca-2"))

    # Same-snapshot concurrent Outlook message with identical (thread, ts, sender, title, body) is NOT suppressed,
    # and an expired legacy budget deferral does NOT revive when moved.
    t6 = ~U[2026-12-15 10:30:00.000000Z]

    leg1 =
      make.("leg-1", "your_recent_inbox_and_upcoming_events", "2026-12-13T08:00:00Z",
        title: "Leg",
        body: "Leg body"
      )

    assert {:ok, %{new: 1}} =
             rec.(
               moved ++ [ca3, leg1],
               ["outlook_folders"],
               t6,
               DateTime.to_unix(t6, :millisecond)
             )

    from(i in MemberSourceItem, where: i.profile_id == ^profile.id and i.item_key == "leg-1")
    |> Repo.update_all(
      set: [
        changed_at: ~U[2026-12-13 08:00:00.000000Z],
        attention: %{
          "outcome" => "deferred",
          "reason" => "notification_budget",
          "next_at" => next_at
        }
      ]
    )

    t7 = ~U[2026-12-15 10:35:00.000000Z]

    leg2 = %{
      leg1
      | "item_key" => "leg-2",
        "url" => "https://outlook.office.com/mail/leg-2",
        "relationship" => "in_your_mail_folder",
        "provider_ids" => %{"messageId" => "leg-2", "threadId" => "th-leg-1"}
    }

    ca_dup = %{
      ca3
      | "item_key" => "ca-dup",
        "url" => "https://outlook.office.com/mail/ca-dup",
        "provider_ids" => %{"messageId" => "ca-dup", "threadId" => "th-col"}
    }

    assert {:ok, %{new: 1}} =
             rec.(
               moved ++ [ca3, ca_dup, leg2],
               ["outlook_folders"],
               t7,
               DateTime.to_unix(t7, :millisecond)
             )

    assert Repo.get_by!(MemberSourceItem, profile_id: profile.id, item_key: "ca-dup").baseline ==
             false

    leg2_row = Repo.get_by!(MemberSourceItem, profile_id: profile.id, item_key: "leg-2")
    assert leg2_row.baseline == true
    refute Map.has_key?(leg2_row.attention, "next_at")
    assert is_nil(Repo.get_by(MemberSourceItem, profile_id: profile.id, item_key: "leg-1"))
  end

  test "answered_threads closes due wakeups and survives degradation, A->B->A preserves one active obligation, and stale failures do not mask newer successes" do
    {profile, _} = profile_fixture!()
    t0 = ~U[2026-12-15 08:00:00.000000Z]
    t1 = ~U[2026-12-15 09:00:00.000000Z]
    t2 = ~U[2026-12-15 12:00:00.000000Z]
    t3 = ~U[2026-12-15 12:15:00.000000Z]
    t4 = ~U[2026-12-15 12:30:00.000000Z]
    clock_ms = SystemsClock.system_time(:millisecond)

    Repo.get!(RecommendationProfile, profile.id)
    |> Ecto.Changeset.change(sources: [%{"connectionId" => "ca-out", "enabled" => true}])
    |> Repo.update!()

    make = fn key, thread, ts, title ->
      %{
        "item_key" => key,
        "toolkit" => "outlook",
        "url" => "https://outlook.office.com/mail/#{key}",
        "title" => title,
        "excerpt" => title,
        "context" => %{"text" => title},
        "relationship" => "your_recent_inbox_and_upcoming_events",
        "facts" => %{"messageTimestamp" => ts, "sender" => "s@x.test"},
        "provider_ids" => %{"messageId" => key, "threadId" => thread}
      }
    end

    rec = fn items, at, answered, opts ->
      source = %{
        "toolkit" => "outlook",
        "app" => "Outlook",
        "items" => items,
        "bound" => %{"truncated" => Keyword.get(opts, :truncated, false)},
        "answered_threads" => answered,
        "collected_at" => DateTime.to_unix(at, :millisecond)
      }

      MemberSourceItems.record(profile.id, %{collected: %{"ca-out" => source}}, ["ca-out"], at)
    end

    assert {:ok, _} = rec.([], t0, %{}, [])

    item_c = make.("c-1", "th-replied", "2026-12-15T08:30:00Z", "Report due Friday")
    item_c_next = make.("c-next", "th-replied", "2026-12-15T08:30:10Z", "Quick ping")
    item_c_wait = make.("c-wait", "th-replied", "2026-12-15T08:30:12Z", "Waiting bare")
    item_c_quiet = make.("c-quiet", "th-replied", "2026-12-15T08:30:14Z", "Quiet bare")
    item_c_retry = make.("c-retry", "th-replied", "2026-12-15T08:30:16Z", "Retry with stale due")
    item_c_routed = make.("c-routed", "th-replied", "2026-12-15T08:30:20Z", "Already routed")
    item_keep = make.("k-1", "th-other", "2026-12-15T08:31:00Z", "Unanswered obligation")

    assert {:ok, %{new: 7}} =
             rec.(
               [
                 item_c,
                 item_c_next,
                 item_c_wait,
                 item_c_quiet,
                 item_c_retry,
                 item_c_routed,
                 item_keep
               ],
               t1,
               %{},
               []
             )

    due_soon = clock_ms + 120_000
    due_later = clock_ms + 300_000

    :ok =
      MemberSourceItems.settle(
        [Repo.get_by!(MemberSourceItem, profile_id: profile.id, item_key: "c-1")],
        %{
          "role" => "act",
          "outcome" => "deferred",
          "due_at" => due_soon,
          "next_at" => due_soon - 30_000,
          "prep_deferred_until" => due_soon - 30_000,
          "assessment" => %{"link" => "named"}
        }
      )

    :ok =
      MemberSourceItems.settle(
        [Repo.get_by!(MemberSourceItem, profile_id: profile.id, item_key: "c-next")],
        %{"outcome" => "deferred", "next_at" => due_soon - 60_000}
      )

    :ok =
      MemberSourceItems.settle(
        [Repo.get_by!(MemberSourceItem, profile_id: profile.id, item_key: "c-wait")],
        %{"outcome" => "waiting", "role" => "waiting", "at" => clock_ms}
      )

    :ok =
      MemberSourceItems.settle(
        [Repo.get_by!(MemberSourceItem, profile_id: profile.id, item_key: "c-quiet")],
        %{"role" => "act", "outcome" => "quiet", "assessment" => %{"link" => "named"}}
      )

    :ok =
      MemberSourceItems.settle(
        [Repo.get_by!(MemberSourceItem, profile_id: profile.id, item_key: "c-retry")],
        %{"outcome" => "retry", "due_at" => due_soon}
      )

    :ok =
      MemberSourceItems.settle(
        [Repo.get_by!(MemberSourceItem, profile_id: profile.id, item_key: "c-routed")],
        %{"role" => "act", "outcome" => "routed", "assessment" => %{"link" => "named"}}
      )

    c_next_snap = Repo.get_by!(MemberSourceItem, profile_id: profile.id, item_key: "c-next")

    :ok =
      MemberSourceItems.settle(
        [Repo.get_by!(MemberSourceItem, profile_id: profile.id, item_key: "k-1")],
        %{
          "role" => "act",
          "outcome" => "deferred",
          "due_at" => due_later,
          "assessment" => %{"link" => "named"}
        }
      )

    # User replies on th-replied at 12:00Z while k-1 moves k-1 -> k-2 (and source is truncated).
    k1_id = Repo.get_by!(MemberSourceItem, profile_id: profile.id, item_key: "k-1").id
    k1_snap = Repo.get_by!(MemberSourceItem, profile_id: profile.id, item_key: "k-1")

    item_k2 = %{
      item_keep
      | "item_key" => "k-2",
        "url" => "https://outlook.office.com/mail/k-2",
        "relationship" => "in_your_mail_folder",
        "provider_ids" => %{"messageId" => "k-2", "threadId" => "th-other"}
    }

    sent_us = DateTime.to_unix(t2, :microsecond)
    assert {:ok, %{new: 0}} = rec.([item_k2], t2, %{"th-replied" => sent_us}, truncated: true)

    # Per DOMAIN_CONCEPTS.md:3823, independent due_at reminders survive reply (only next_at/prep_deferred_until drop).
    c_row = Repo.get_by!(MemberSourceItem, profile_id: profile.id, item_key: "c-1")
    assert c_row.attention["outcome"] == "deferred"
    assert c_row.attention["due_at"] == due_soon
    refute Map.has_key?(c_row.attention, "next_at")
    refute Map.has_key?(c_row.attention, "prep_deferred_until")
    assert MemberSourceItems.next_wakeup_at(profile.id, clock_ms) == due_soon

    # Without due_at (including bare waiting/quiet with no schedule keys), answered items settle
    # as resolved/replied and retry strips any stale due_at immediately; unconditional settle(routed) cannot overwrite.
    for key <- ~w(c-wait c-quiet c-retry) do
      row = Repo.get_by!(MemberSourceItem, profile_id: profile.id, item_key: key)
      assert row.attention["outcome"] == "resolved"
      assert row.attention["reason"] == "replied"
      refute Map.has_key?(row.attention, "due_at")
    end

    cn_row = Repo.get_by!(MemberSourceItem, profile_id: profile.id, item_key: "c-next")
    assert cn_row.attention["outcome"] == "resolved"
    assert cn_row.attention["reason"] == "replied"
    refute Map.has_key?(cn_row.attention, "next_at")
    :ok = MemberSourceItems.settle([c_next_snap], %{"outcome" => "routed"})
    cn_after = Repo.get_by!(MemberSourceItem, profile_id: profile.id, item_key: "c-next")
    assert cn_after.attention["outcome"] == "resolved"
    assert cn_after.attention["reason"] == "replied"

    :ok =
      MemberSourceItems.settle([c_next_snap], %{"outcome" => "resolved", "reason" => "manual"})

    assert Repo.get_by!(MemberSourceItem, profile_id: profile.id, item_key: "c-next").attention[
             "reason"
           ] == "manual"

    # Routed delivery history stays intact.
    assert Repo.get_by!(MemberSourceItem, profile_id: profile.id, item_key: "c-routed").attention[
             "outcome"
           ] == "routed"

    # Relocated k-2 stays a single active_obligation row alongside due-preserving c-1 (not duplicated k-1 + k-2).
    assert Enum.sort(Enum.map(MemberSourceItems.active_obligations(profile.id), & &1.item_key)) ==
             ["c-1", "k-2"]

    # Degraded poll (no answered_threads) returns old unseen c-0 AND already-routed c-routed:
    # both are excluded from current_keys / current/1 (so Routine cannot re-surface them),
    # while a strictly newer reply c-2 enters normally. Meanwhile k-2 moves back to k-1 (A->B->A).
    old_unseen = make.("c-0", "th-replied", "2026-12-15T08:00:00Z", "Old inbox")
    newer_reply = make.("c-2", "th-replied", "2026-12-15T12:10:00Z", "New follow-up")
    c_prev_fp = c_row.fingerprint

    item_c_drift = %{
      item_c
      | "facts" => %{"messageTimestamp" => "2026-12-15T08:30:00.000Z", "sender" => "s@x.test"},
        "context" => %{"text" => "Report due Friday (refreshed excerpt)"}
    }

    assert {:ok, %{new: 1, changed: 0}} =
             rec.(
               [old_unseen, item_c_drift, item_c_routed, newer_reply, item_keep],
               t3,
               %{},
               []
             )

    c_after_drift = Repo.get_by!(MemberSourceItem, profile_id: profile.id, item_key: "c-1")
    assert c_after_drift.fingerprint != c_prev_fp
    assert c_after_drift.attention["outcome"] == "deferred"
    assert c_after_drift.attention["due_at"] == due_soon

    assert Repo.get_by!(MemberSourceItem, profile_id: profile.id, item_key: "c-0").attention[
             "outcome"
           ] == "resolved"

    assert is_nil(
             Repo.get_by!(MemberSourceItem, profile_id: profile.id, item_key: "c-2").attention
           )

    state_t3 =
      Repo.get_by!(Comma.Data.MemberSourceState, profile_id: profile.id, source_id: "ca-out")

    refute "c-routed" in state_t3.current_keys
    refute "c-0" in state_t3.current_keys
    assert "c-2" in state_t3.current_keys
    [%{items: current_items}] = MemberSourceItems.current(profile.id)
    assert Enum.sort(Enum.map(current_items, & &1.item_key)) == ["c-2", "k-1"]
    assert Repo.get_by!(MemberSourceItem, profile_id: profile.id, item_key: "k-1").id == k1_id

    assert Enum.sort(Enum.map(MemberSourceItems.active_obligations(profile.id), & &1.item_key)) ==
             ["c-1", "k-1"]

    # Clear c-1 and k-1 (via intermediate k-2 URL), then verify late settle_if_pending_ids on k1_snap is rejected.
    assert MemberSourceItems.clear_due_by_url(profile.id, item_c["url"], t3) == 1
    assert MemberSourceItems.clear_due_by_url(profile.id, item_k2["url"], t3) == 1
    assert [] = MemberSourceItems.settle_if_pending_ids([k1_snap], %{"outcome" => "deferred"})
    assert is_nil(MemberSourceItems.next_wakeup_at(profile.id, clock_ms))

    # Stale failure predating t3 is ignored without masking the current pool.
    stale_ms = DateTime.to_unix(t2, :millisecond)

    assert {:ok, %{new: 0}} =
             MemberSourceItems.record(
               profile.id,
               %{
                 collected: %{},
                 failed: %{"ca-out" => %{"appId" => "outlook", "class" => "timeout"}},
                 collected_at_ms: stale_ms
               },
               ["ca-out"],
               t4
             )

    state =
      Repo.get_by!(Comma.Data.MemberSourceState, profile_id: profile.id, source_id: "ca-out")

    assert is_nil(state.failure)
    assert state.attempted_at == t3
    assert [%{collected: true}] = MemberSourceItems.current(profile.id)

    # Newer failure at t4 is recorded and blocks a late success from between t3 and t4.
    assert {:ok, %{new: 0}} =
             MemberSourceItems.record(
               profile.id,
               %{
                 collected: %{},
                 failed: %{"ca-out" => %{"appId" => "outlook", "class" => "timeout"}},
                 collected_at_ms: DateTime.to_unix(t4, :millisecond)
               },
               ["ca-out"],
               t4
             )

    assert {:ok, %{new: 0}} =
             rec.([], ~U[2026-12-15 12:20:00.000000Z], %{}, [])

    state_after =
      Repo.get_by!(Comma.Data.MemberSourceState, profile_id: profile.id, source_id: "ca-out")

    assert state_after.failure["class"] == "timeout"

    # answeredThreads 200-entry cap prioritizes threads present in the current read.
    t5 = ~U[2026-12-15 12:40:00.000000Z]
    base_us = DateTime.to_unix(t0, :microsecond)

    bulk_answered =
      Map.new(1..201, fn n -> {"th-bulk-#{n}", base_us + n * 1_000_000} end)
      |> Map.put("th-active-old", base_us - 1_000_000)

    active_old_item = make.("ao-1", "th-active-old", "2026-12-14T00:00:00Z", "Active old")
    assert {:ok, _} = rec.([active_old_item], t5, bulk_answered, [])

    state_t5 =
      Repo.get_by!(Comma.Data.MemberSourceState, profile_id: profile.id, source_id: "ca-out")

    kept_answered = state_t5.bound["answeredThreads"]
    assert map_size(kept_answered) == 200

    hash_of = fn tid -> :crypto.hash(:sha256, tid) |> Base.url_encode64(padding: false) end
    assert Map.has_key?(kept_answered, hash_of.("th-active-old"))
    refute Map.has_key?(kept_answered, hash_of.("th-bulk-1"))
    refute "ao-1" in state_t5.current_keys

    # Cross-source alias isolation: when two sources share a URL, omitted source_id refuses diffusion.
    Repo.get!(RecommendationProfile, profile.id)
    |> Ecto.Changeset.change(
      sources: [
        %{"connectionId" => "ca-out", "enabled" => true},
        %{"connectionId" => "ca-out-2", "enabled" => true}
      ]
    )
    |> Repo.update!()

    shared_url = "https://outlook.office.com/mail/shared-alias"

    for {sid, cur_key, cur_url} <- [
          {"ca-out", "s1-cur", "https://outlook.office.com/mail/s1-cur"},
          {"ca-out-2", "s2-cur", "https://outlook.office.com/mail/s2-cur"}
        ] do
      Repo.insert!(%MemberSourceItem{
        id: SystemsRuntime.Proc.uuid(),
        profile_id: profile.id,
        source_id: sid,
        item_key: cur_key,
        toolkit: "outlook",
        url: cur_url,
        app: "Outlook",
        title: cur_key,
        excerpt: cur_key,
        prompt_context: "",
        relationship: "in_your_mail_folder",
        facts: %{},
        provider_ids: %{"_prior_urls" => [shared_url]},
        fingerprint: "v3:#{cur_key}",
        baseline: false,
        attention: %{"outcome" => "deferred", "due_at" => due_later},
        first_seen_at: t5,
        last_seen_at: t5,
        changed_at: t5
      })
    end

    assert MemberSourceItems.url_aliases(profile.id, shared_url) == [shared_url]

    assert Enum.sort(MemberSourceItems.url_aliases(profile.id, shared_url, "ca-out")) ==
             Enum.sort([shared_url, "https://outlook.office.com/mail/s1-cur"])

    assert MemberSourceItems.clear_due_by_url(profile.id, shared_url, t5) == 0

    assert MemberSourceItems.clear_due_by_url(profile.id, shared_url, t5, source_id: "ca-out") ==
             1

    assert Repo.get_by!(MemberSourceItem, profile_id: profile.id, item_key: "s1-cur").attention[
             "outcome"
           ] == "resolved"

    assert Repo.get_by!(MemberSourceItem, profile_id: profile.id, item_key: "s2-cur").attention[
             "outcome"
           ] == "deferred"

    # Ambiguity is detected BEFORE filtering attention IS NOT NULL (and blocks cross-source exact-URL clearing too).
    Repo.insert!(%MemberSourceItem{
      id: SystemsRuntime.Proc.uuid(),
      profile_id: profile.id,
      source_id: "ca-out",
      item_key: "s1-exact-nil",
      toolkit: "outlook",
      url: "https://outlook.office.com/mail/s2-cur",
      app: "Outlook",
      title: "nil-att peer",
      excerpt: "nil-att peer",
      prompt_context: "",
      relationship: "in_your_mail_folder",
      facts: %{},
      provider_ids: %{},
      fingerprint: "v3:s1-exact-nil",
      baseline: false,
      attention: nil,
      first_seen_at: t5,
      last_seen_at: t5,
      changed_at: t5
    })

    assert MemberSourceItems.clear_due_by_url(
             profile.id,
             "https://outlook.office.com/mail/s2-cur",
             t5
           ) == 0

    assert Repo.get_by!(MemberSourceItem, profile_id: profile.id, item_key: "s2-cur").attention[
             "outcome"
           ] == "deferred"

    {:ok, :ok} =
      Comma.OpenThreads.upsert_assigned(profile.id, %{
        source_id: "ca-out-2",
        toolkit: "outlook",
        thread_key: "outlook:th-s2-exact",
        summary: "Peer exact thread",
        url: "https://outlook.office.com/mail/s2-cur",
        due_on: ~D[2026-12-24],
        evidence_at: t5
      })

    assert {:ok, 0} =
             Comma.OpenThreads.resolve_by_url(
               profile.id,
               "https://outlook.office.com/mail/s2-cur",
               now: t5
             )

    assert [%{status: "open", source_id: "ca-out-2"}] = Comma.OpenThreads.list(profile.id, t5)

    # unique_url_by_message_id scopes strictly to (profile_id, source_id, "gmail") and fails closed on duplicates.
    gmail_url = "https://mail.google.com/mail/?authuser=me%40example.com#all/gm-u1"

    for {sid, key, toolkit, url} <- [
          {"ca-gm-1", "gm-k1", "gmail", gmail_url},
          {"ca-gm-2", "gm-k2", "gmail", "https://mail.google.com/mail/#all/gm-u1-other"},
          {"ca-gm-1", "ol-k1", "outlook", "https://outlook.office.com/mail/gm-u1"}
        ] do
      Repo.insert!(%MemberSourceItem{
        id: SystemsRuntime.Proc.uuid(),
        profile_id: profile.id,
        source_id: sid,
        item_key: key,
        toolkit: toolkit,
        url: url,
        app: "Mail",
        title: key,
        excerpt: key,
        prompt_context: "",
        relationship: "replied_in_your_thread",
        facts: %{},
        provider_ids: %{"messageId" => "gm-u1"},
        fingerprint: "v3:#{key}",
        baseline: false,
        first_seen_at: t5,
        last_seen_at: t5,
        changed_at: t5
      })
    end

    assert MemberSourceItems.unique_url_by_message_id(profile.id, "ca-gm-1", "gm-u1") ==
             gmail_url

    assert MemberSourceItems.unique_url_by_message_id(profile.id, "ca-gm-1", "missing") == nil
    assert MemberSourceItems.unique_url_by_message_id(profile.id, nil, "gm-u1") == nil

    Repo.insert!(%MemberSourceItem{
      id: SystemsRuntime.Proc.uuid(),
      profile_id: profile.id,
      source_id: "ca-gm-1",
      item_key: "gm-k1-dup",
      toolkit: "gmail",
      url: "https://mail.google.com/mail/?authuser=me%40example.com#inbox/gm-u1",
      app: "Gmail",
      title: "dup",
      excerpt: "dup",
      prompt_context: "",
      relationship: "awaiting_your_reply",
      facts: %{},
      provider_ids: %{"messageId" => "gm-u1"},
      fingerprint: "v3:gm-k1-dup",
      baseline: false,
      first_seen_at: t5,
      last_seen_at: t5,
      changed_at: t5
    })

    assert MemberSourceItems.unique_url_by_message_id(profile.id, "ca-gm-1", "gm-u1") == nil
  end

  test "waiting next_at survives pagination for rolling/truncated sources while non-truncated mail withdraws, and waiting with independent due_at still wakes at due_at after archive" do
    SystemsClock.manual()
    on_exit(fn -> SystemsClock.reset() end)
    {profile, _workspace} = profile_fixture!()
    start = SystemsClock.utc_now()
    start_ms = DateTime.to_unix(start, :millisecond)
    hour = 3_600_000

    # Baseline all 3 sources together so none are pruned
    ids = ~w(ca-slack ca-gm-full ca-gm-trunc)

    Repo.get!(RecommendationProfile, profile.id)
    |> Ecto.Changeset.change(sources: Enum.map(ids, &%{"connectionId" => &1, "enabled" => true}))
    |> Repo.update!()

    collect_all = fn slack, gm_full, gm_trunc, at ->
      collected = %{
        "ca-slack" => %{
          "toolkit" => "slack",
          "app" => "Slack",
          "bound" => %{"truncated" => false},
          "items" => slack
        },
        "ca-gm-full" => %{
          "toolkit" => "gmail",
          "app" => "Gmail",
          "bound" => %{"truncated" => false},
          "items" => gm_full
        },
        "ca-gm-trunc" => %{
          "toolkit" => "gmail",
          "app" => "Gmail",
          "bound" => %{"truncated" => true},
          "items" => gm_trunc
        }
      }

      {:ok, _} = MemberSourceItems.record(profile.id, %{collected: collected}, ids, at)
    end

    collect_all.([], [], [], start)

    slack_item = %{mail("s-wait", "Waiting on teammate") | "toolkit" => "slack", "app" => "Slack"}
    gmail_full = mail("m-wait-full", "Mail waiting full")
    gmail_due = mail("m-wait-due", "Mail waiting with due_at")
    gmail_trunc = mail("m-wait-trunc", "Mail waiting truncated")

    t1 = DateTime.add(start, 60)
    collect_all.([slack_item], [gmail_full, gmail_due], [gmail_trunc], t1)

    rows = Map.new(MemberSourceItems.pending(profile.id, 24), &{&1.item_key, &1})

    wait_wake = start_ms + 36 * hour
    due_wake = start_ms + 72 * hour

    for key <- ~w(s-wait m-wait-full m-wait-trunc) do
      assert 1 ==
               MemberSourceItems.settle_if_pending([rows[key]], %{
                 "outcome" => "waiting",
                 "waiting_checks" => 0,
                 "next_at" => wait_wake
               })
    end

    # Waiting mail with independent due_at (T+72h) has NO silence next_at
    assert 1 ==
             MemberSourceItems.settle_if_pending([rows["m-wait-due"]], %{
               "outcome" => "waiting",
               "waiting_checks" => 0,
               "due_at" => due_wake
             })

    # Subsequent reads drop all items off the latest page (non-truncated archive for ca-gm-full)
    SystemsClock.advance(37 * hour)
    t_wait = SystemsClock.utc_now()
    collect_all.([], [], [], t_wait)

    # Rolling Slack and truncated Gmail survive off-window waiting sleep; non-truncated Gmail withdrew immediately!
    woken_keys =
      MemberSourceItems.pending(profile.id, 24) |> Enum.map(& &1.item_key) |> Enum.sort()

    assert woken_keys == ~w(m-wait-trunc s-wait)
    assert MemberSourceItems.ready_followup_pending?(profile.id)

    # Settle the waiting items -> nothing remains pending before due_wake
    :ok =
      MemberSourceItems.settle([rows["s-wait"], rows["m-wait-trunc"]], %{"outcome" => "quiet"})

    refute MemberSourceItems.ready_followup_pending?(profile.id)
    assert MemberSourceItems.pending(profile.id, 24) == []

    # At T+72h, archived waiting mail with independent due_at still wakes normally
    SystemsClock.advance(36 * hour)
    t_due = SystemsClock.utc_now()
    collect_all.([], [], [], t_due)

    assert [%{item_key: "m-wait-due"}] = MemberSourceItems.pending(profile.id, 24)
    assert MemberSourceItems.ready_followup_pending?(profile.id)
  end

  test "complete mailbox read withdraws waiting.next_at permanently across later truncated reads, and recent_activity_items enforces enabled sources by default" do
    SystemsClock.manual()
    on_exit(fn -> SystemsClock.reset() end)
    {profile, _workspace} = profile_fixture!()
    t0 = SystemsClock.utc_now()
    t0_ms = DateTime.to_unix(t0, :millisecond)
    hour = 3_600_000

    Repo.get!(RecommendationProfile, profile.id)
    |> Ecto.Changeset.change(
      sources: Enum.map(~w(src_gmail src_slack), &%{"connectionId" => &1, "enabled" => true})
    )
    |> Repo.update!()

    ids = ~w(src_gmail src_slack)

    Repo.get!(RecommendationProfile, profile.id)
    |> Ecto.Changeset.change(sources: Enum.map(ids, &%{"connectionId" => &1, "enabled" => true}))
    |> Repo.update!()

    base_mail = mail("m-base", "Baseline mail")
    mail_item = mail("m-wait-withdraw", "Waiting on vendor reply")

    slack_item = %{
      mail("s-terminal-guard", "Terminal guard item")
      | "toolkit" => "slack",
        "app" => "Slack"
    }

    # Initial baseline + live collection
    {:ok, _} =
      MemberSourceItems.record(
        profile.id,
        %{
          collected: %{
            "src_gmail" => %{
              "toolkit" => "gmail",
              "app" => "Gmail",
              "bound" => %{"truncated" => false},
              "items" => [base_mail]
            },
            "src_slack" => %{
              "toolkit" => "slack",
              "app" => "Slack",
              "bound" => %{"truncated" => false},
              "items" => []
            }
          }
        },
        ids,
        DateTime.add(t0, -60, :second)
      )

    {:ok, _} =
      MemberSourceItems.record(
        profile.id,
        %{
          collected: %{
            "src_gmail" => %{
              "toolkit" => "gmail",
              "app" => "Gmail",
              "bound" => %{"truncated" => false},
              "items" => [mail_item]
            },
            "src_slack" => %{
              "toolkit" => "slack",
              "app" => "Slack",
              "bound" => %{"truncated" => false},
              "items" => [slack_item]
            }
          }
        },
        ids,
        t0
      )

    rows =
      Repo.all(from(i in MemberSourceItem, where: i.profile_id == ^profile.id))
      |> Map.new(&{&1.item_key, &1})

    # Set waiting.next_at on mail item
    assert 1 ==
             MemberSourceItems.settle_if_pending([rows["m-wait-withdraw"]], %{
               "outcome" => "waiting",
               "waiting_checks" => 0,
               "waiting_since" => t0_ms,
               "next_at" => t0_ms + 24 * hour,
               "at" => t0_ms
             })

    # Complete mailbox read (not truncated) without m-wait-withdraw -> marks quiet_hold_until = 0
    {:ok, _} =
      MemberSourceItems.record(
        profile.id,
        %{
          collected: %{
            "src_gmail" => %{
              "toolkit" => "gmail",
              "app" => "Gmail",
              "bound" => %{"truncated" => false},
              "items" => []
            }
          }
        },
        ids,
        DateTime.add(t0, 3_600, :second)
      )

    withdrawn = Repo.get!(MemberSourceItem, rows["m-wait-withdraw"].id)
    assert withdrawn.attention["quiet_hold_until"] == 0

    # Later switch to truncated: true at wake time -> must NOT resurrect m-wait-withdraw!
    SystemsClock.advance(25 * hour)
    t_wake = SystemsClock.utc_now()

    {:ok, _} =
      MemberSourceItems.record(
        profile.id,
        %{
          collected: %{
            "src_gmail" => %{
              "toolkit" => "gmail",
              "app" => "Gmail",
              "bound" => %{"truncated" => true},
              "items" => []
            }
          }
        },
        ids,
        t_wake
      )

    pending_keys = MemberSourceItems.pending(profile.id, 24) |> Enum.map(& &1.item_key)
    refute "m-wait-withdraw" in pending_keys

    # recent_activity_items filters baseline items, disabled sources, and failed source states,
    # and defaults to the profile's enabled sources when :enabled_source_ids is omitted.
    recent_ids =
      MemberSourceItems.recent_activity_items(
        profile.id,
        DateTime.add(t0, -3_600, :second),
        enabled_source_ids: ["src_gmail", "src_slack"]
      )
      |> Enum.map(& &1.item_key)

    refute "m-base" in recent_ids
    assert "s-terminal-guard" in recent_ids

    only_gmail =
      MemberSourceItems.recent_activity_items(
        profile.id,
        DateTime.add(t0, -3_600, :second),
        enabled_source_ids: ["src_gmail"]
      )
      |> Enum.map(& &1.item_key)

    refute "s-terminal-guard" in only_gmail

    # Disable src_slack on the profile -> calling without explicit allowlist excludes it
    Repo.get!(RecommendationProfile, profile.id)
    |> Ecto.Changeset.change(sources: [%{"connectionId" => "src_gmail", "enabled" => true}])
    |> Repo.update!()

    default_enabled_ids =
      MemberSourceItems.recent_activity_items(
        profile.id,
        DateTime.add(t0, -3_600, :second)
      )
      |> Enum.map(& &1.item_key)

    refute "s-terminal-guard" in default_enabled_ids
  end

  test "complete mailbox read withdraws both unjudged and ordinary in-flight retry rows so late waiting settle cannot revive on later truncated reads" do
    SystemsClock.manual()
    on_exit(fn -> SystemsClock.reset() end)
    {profile, _workspace} = profile_fixture!()
    t0 = SystemsClock.utc_now()
    t0_ms = DateTime.to_unix(t0, :millisecond)
    hour = 3_600_000

    Repo.get!(RecommendationProfile, profile.id)
    |> Ecto.Changeset.change(sources: [%{"connectionId" => "src_gmail", "enabled" => true}])
    |> Repo.update!()

    assert {:ok, _} =
             MemberSourceItems.record(
               profile.id,
               %{
                 collected: %{
                   "src_gmail" => %{
                     "toolkit" => "gmail",
                     "app" => "Gmail",
                     "bound" => %{"truncated" => false},
                     "items" => []
                   }
                 }
               },
               ["src_gmail"],
               DateTime.add(t0, -60, :second)
             )

    assert {:ok, _} =
             MemberSourceItems.record(
               profile.id,
               %{
                 collected: %{
                   "src_gmail" => %{
                     "toolkit" => "gmail",
                     "app" => "Gmail",
                     "bound" => %{"truncated" => false},
                     "items" => [
                       %{
                         "item_key" => "m-inflight",
                         "toolkit" => "gmail",
                         "app" => "Gmail",
                         "url" => "https://mail.google.com/mail/u/0/#inbox/m-inflight",
                         "title" => "Archived while unjudged",
                         "excerpt" => "Waiting on reply",
                         "relationship" => "addressed_to_you",
                         "facts" => %{"threadId" => "th-inflight", "messageId" => "m-inflight"}
                       },
                       %{
                         "item_key" => "m-retry-ordinary",
                         "toolkit" => "gmail",
                         "app" => "Gmail",
                         "url" => "https://mail.google.com/mail/u/0/#inbox/m-retry-ordinary",
                         "title" => "Archived while in ordinary retry",
                         "excerpt" => "Waiting on reply",
                         "relationship" => "addressed_to_you",
                         "facts" => %{"threadId" => "th-retry", "messageId" => "m-retry-ordinary"}
                       }
                     ]
                   }
                 }
               },
               ["src_gmail"],
               t0
             )

    rows =
      Repo.all(from(i in MemberSourceItem, where: i.profile_id == ^profile.id))
      |> Map.new(&{&1.item_key, &1})

    # Put m-retry-ordinary into ordinary retry (no waiting_anchor!)
    assert 1 ==
             MemberSourceItems.settle_if_pending([rows["m-retry-ordinary"]], %{
               "outcome" => "retry",
               "attempts" => 1,
               "at" => t0_ms + 1_000
             })

    # Complete Gmail read sees both m-inflight and m-retry-ordinary missing -> stamps quiet_hold_until: 0 on both
    t1 = DateTime.add(t0, 60, :second)

    assert {:ok, _} =
             MemberSourceItems.record(
               profile.id,
               %{
                 collected: %{
                   "src_gmail" => %{
                     "toolkit" => "gmail",
                     "app" => "Gmail",
                     "bound" => %{"truncated" => false},
                     "items" => []
                   }
                 }
               },
               ["src_gmail"],
               t1
             )

    assert Repo.get!(MemberSourceItem, rows["m-inflight"].id).attention["quiet_hold_until"] == 0

    assert Repo.get!(MemberSourceItem, rows["m-retry-ordinary"].id).attention["waiting_withdrawn"] ==
             true

    # Late waiting settlements arrive with stale snapshots -> quiet_hold_until: 0 preserved AND next_at stripped
    for key <- ~w(m-inflight m-retry-ordinary) do
      assert [_] =
               MemberSourceItems.settle_if_pending_ids([rows[key]], %{
                 "outcome" => "waiting",
                 "at" => t0_ms + 60_000,
                 "next_at" => t0_ms + 2 * hour,
                 "waiting_checks" => 0
               })

      reloaded = Repo.get!(MemberSourceItem, rows[key].id)
      assert reloaded.attention["quiet_hold_until"] == 0
      assert is_nil(reloaded.attention["next_at"])
    end

    # Subsequent truncated read (still missing both mails) must NOT revive either
    SystemsClock.advance(3 * hour)
    t_wait = SystemsClock.utc_now()

    assert {:ok, _} =
             MemberSourceItems.record(
               profile.id,
               %{
                 collected: %{
                   "src_gmail" => %{
                     "toolkit" => "gmail",
                     "app" => "Gmail",
                     "bound" => %{"truncated" => true},
                     "items" => []
                   }
                 }
               },
               ["src_gmail"],
               t_wait
             )

    pending_keys = MemberSourceItems.pending(profile.id, 20) |> Enum.map(& &1.item_key)
    refute "m-inflight" in pending_keys
    refute "m-retry-ordinary" in pending_keys
  end

  test "R5 P1-2: Feishu/Lark upgrade adding messageId/threadId rebases without resetting baseline, deferred next_at, or changed_at, while ID change or content edit still re-screens" do
    SystemsClock.manual()
    on_exit(fn -> SystemsClock.reset() end)
    {profile, _workspace} = profile_fixture!()
    t0 = SystemsClock.utc_now()
    t0_ms = DateTime.to_unix(t0, :millisecond)
    hour = 3_600_000
    chat_url = "https://applink.feishu.cn/client/chat/open?openChatId=oc_rebase_1"

    Repo.get!(RecommendationProfile, profile.id)
    |> Ecto.Changeset.change(sources: [%{"connectionId" => "src_feishu", "enabled" => true}])
    |> Repo.update!()

    feishu_item = fn key, excerpt, pids ->
      %{
        "item_key" => key,
        "toolkit" => "feishu",
        "app" => "Feishu",
        "url" => chat_url,
        "title" => "Feishu group message",
        "excerpt" => excerpt,
        "relationship" => "addressed_to_you",
        "facts" => %{"messageTimestamp" => "2026-12-22T10:00:00Z"},
        "provider_ids" => pids
      }
    end

    # 1. Baseline row with empty provider_ids
    assert {:ok, _} =
             MemberSourceItems.record(
               profile.id,
               %{
                 collected: %{
                   "src_feishu" => %{
                     "toolkit" => "feishu",
                     "app" => "Feishu",
                     "bound" => %{"truncated" => false},
                     "items" => [feishu_item.("fk_base", "Old baseline msg", %{})]
                   }
                 }
               },
               ["src_feishu"],
               DateTime.add(t0, -120, :second)
             )

    # 2. Live row with empty provider_ids, then deferred with future next_at
    assert {:ok, _} =
             MemberSourceItems.record(
               profile.id,
               %{
                 collected: %{
                   "src_feishu" => %{
                     "toolkit" => "feishu",
                     "app" => "Feishu",
                     "bound" => %{"truncated" => false},
                     "items" => [
                       feishu_item.("fk_base", "Old baseline msg", %{}),
                       feishu_item.("fk_def", "Deferred msg", %{})
                     ]
                   }
                 }
               },
               ["src_feishu"],
               t0
             )

    rows0 =
      Repo.all(from(i in MemberSourceItem, where: i.profile_id == ^profile.id))
      |> Map.new(&{&1.item_key, &1})

    assert rows0["fk_base"].baseline == true
    assert rows0["fk_def"].baseline == false

    future_next_at = t0_ms + 4 * hour

    assert 1 ==
             MemberSourceItems.settle_if_pending([rows0["fk_def"]], %{
               "outcome" => "deferred",
               "reason" => "quiet_hours",
               "next_at" => future_next_at
             })

    old_base = Repo.get!(MemberSourceItem, rows0["fk_base"].id)
    old_def = Repo.get!(MemberSourceItem, rows0["fk_def"].id)

    # 3. Upgrade collection adds messageId for the first time with identical content -> REBASED
    t1 = DateTime.add(t0, 60, :second)

    assert {:ok, %{changed: 0, new: 0}} =
             MemberSourceItems.record(
               profile.id,
               %{
                 collected: %{
                   "src_feishu" => %{
                     "toolkit" => "feishu",
                     "app" => "Feishu",
                     "bound" => %{"truncated" => false},
                     "items" => [
                       feishu_item.("fk_base", "Old baseline msg", %{"messageId" => "om_base_1"}),
                       feishu_item.("fk_def", "Deferred msg", %{"messageId" => "om_def_1"})
                     ]
                   }
                 }
               },
               ["src_feishu"],
               t1
             )

    rebased_base = Repo.get!(MemberSourceItem, old_base.id)
    rebased_def = Repo.get!(MemberSourceItem, old_def.id)

    assert rebased_base.baseline == true
    assert rebased_base.changed_at == old_base.changed_at
    assert rebased_base.provider_ids["messageId"] == "om_base_1"
    assert old_base.fingerprint in (rebased_base.provider_ids["_prior_fps"] || [])

    assert rebased_def.baseline == false
    assert rebased_def.changed_at == old_def.changed_at
    assert rebased_def.attention["outcome"] == "deferred"
    assert rebased_def.attention["next_at"] == future_next_at
    assert rebased_def.provider_ids["messageId"] == "om_def_1"
    assert old_def.fingerprint in (rebased_def.provider_ids["_prior_fps"] || [])

    # 4. Subsequent ID change (`om_base_1 -> om_base_2`) or real content edit -> CHANGED (re-screened)
    t2 = DateTime.add(t0, 120, :second)

    assert {:ok, %{changed: 2, new: 0}} =
             MemberSourceItems.record(
               profile.id,
               %{
                 collected: %{
                   "src_feishu" => %{
                     "toolkit" => "feishu",
                     "app" => "Feishu",
                     "bound" => %{"truncated" => false},
                     "items" => [
                       feishu_item.("fk_base", "Old baseline msg", %{"messageId" => "om_base_2"}),
                       feishu_item.("fk_def", "Edited deferred msg", %{"messageId" => "om_def_1"})
                     ]
                   }
                 }
               },
               ["src_feishu"],
               t2
             )

    changed_base = Repo.get!(MemberSourceItem, old_base.id)
    changed_def = Repo.get!(MemberSourceItem, old_def.id)
    assert changed_base.changed_at == t2
    assert is_nil(changed_base.attention)
    assert changed_def.changed_at == t2
    assert is_nil(changed_def.attention)
  end

  test "incremental record merges current_keys, removes deleted threads, replaces updated threads, and preserves monotonic syncCursor" do
    {profile, _workspace} = profile_fixture!()

    Repo.get!(RecommendationProfile, profile.id)
    |> Ecto.Changeset.change(sources: [%{"connectionId" => "src_gmail", "enabled" => true}])
    |> Repo.update!()

    t0 = SystemsClock.utc_now()
    t0_ms = DateTime.to_unix(t0, :millisecond)

    gmail_item = fn key, tid, mid, subject ->
      %{
        "item_key" => key,
        "toolkit" => "gmail",
        "app" => "Gmail",
        "url" => "https://mail.google.com/mail/?authuser=alex%40example.com#inbox/" <> mid,
        "title" => subject,
        "excerpt" => subject,
        "context" => %{"text" => subject},
        "prompt_context" => subject,
        "relationship" => "awaiting_your_reply",
        "facts" => %{"messageTimestamp" => DateTime.to_iso8601(t0)},
        "provider_ids" => %{"threadId" => tid, "messageId" => mid}
      }
    end

    # 1. Baseline full sync with 2 threads and syncCursor
    assert {:ok, %{new: 0, changed: 0}} =
             MemberSourceItems.record(
               profile.id,
               %{
                 collected: %{
                   "src_gmail" => %{
                     "toolkit" => "gmail",
                     "app" => "Gmail",
                     "bound" => %{"truncated" => false},
                     "sync_cursor" => %{
                       "gmailHistoryId" => "500",
                       "mailbox" => "alex@example.com",
                       "fullSyncAt" => t0_ms
                     },
                     "items" => [
                       gmail_item.("k1", "t1", "m1", "Thread 1"),
                       gmail_item.("k2", "t2", "m2", "Thread 2")
                     ]
                   }
                 }
               },
               ["src_gmail"],
               t0
             )

    assert MemberSourceItems.sync_cursors(profile.id) == %{
             "src_gmail" => %{
               "gmailHistoryId" => "500",
               "mailbox" => "alex@example.com",
               "fullSyncAt" => t0_ms
             }
           }

    # 2. Incremental sync adds k3 without losing k1/k2, and refuses to regress historyId
    t1 = DateTime.add(t0, 60, :second)

    assert {:ok, %{new: 1, changed: 0}} =
             MemberSourceItems.record(
               profile.id,
               %{
                 collected: %{
                   "src_gmail" => %{
                     "toolkit" => "gmail",
                     "app" => "Gmail",
                     "bound" => %{"truncated" => false},
                     "incremental" => true,
                     "removed_thread_ids" => [],
                     "sync_cursor" => %{
                       "gmailHistoryId" => "450",
                       "mailbox" => "alex@example.com",
                       "fullSyncAt" => t0_ms
                     },
                     "items" => [gmail_item.("k3", "t3", "m3", "Thread 3")]
                   }
                 }
               },
               ["src_gmail"],
               t1
             )

    [state_after_add] = MemberSourceItems.states(profile.id)
    assert state_after_add.current_keys == ["k3", "k1", "k2"]
    assert state_after_add.bound["syncCursor"]["gmailHistoryId"] == "500"

    # Give k2 an active waiting attention so we can verify replacement withdraws it.
    from(i in MemberSourceItem,
      where: i.profile_id == ^profile.id and i.source_id == "src_gmail" and i.item_key == "k2"
    )
    |> Repo.update_all(
      set: [
        baseline: false,
        attention: %{"outcome" => "waiting", "next_at" => t0_ms + 3_600_000}
      ]
    )

    # 3. Incremental sync removes t1 and updates t2 with a new message key k2_v2
    t2 = DateTime.add(t0, 120, :second)

    assert {:ok, %{new: 1, changed: 0}} =
             MemberSourceItems.record(
               profile.id,
               %{
                 collected: %{
                   "src_gmail" => %{
                     "toolkit" => "gmail",
                     "app" => "Gmail",
                     "bound" => %{"truncated" => false},
                     "incremental" => true,
                     "removed_thread_ids" => ["t1"],
                     "sync_cursor" => %{
                       "gmailHistoryId" => "520",
                       "mailbox" => "alex@example.com",
                       "fullSyncAt" => t0_ms
                     },
                     "items" => [gmail_item.("k2_v2", "t2", "m2_v2", "Thread 2 reply")]
                   }
                 }
               },
               ["src_gmail"],
               t2
             )

    [state_after_rem] = MemberSourceItems.states(profile.id)
    assert state_after_rem.current_keys == ["k2_v2", "k3"]
    assert state_after_rem.bound["syncCursor"]["gmailHistoryId"] == "520"

    replaced_k2 =
      Repo.one!(
        from(i in MemberSourceItem,
          where: i.profile_id == ^profile.id and i.source_id == "src_gmail" and i.item_key == "k2"
        )
      )

    assert replaced_k2.attention["quiet_hold_until"] == 0

    # 4. sync_cursors/2 omits states past the retention period (about to be treated as baseline).
    past_retention = DateTime.add(t2, (MemberSourceItems.retention_days() + 1) * 86_400, :second)
    assert MemberSourceItems.sync_cursors(profile.id, past_retention) == %{}
  end

  test "Outlook syncCursor validation, removed_message_ids precision, calendar preservation, and conversation replacement" do
    {profile, _workspace} = profile_fixture!()

    Repo.get!(RecommendationProfile, profile.id)
    |> Ecto.Changeset.change(sources: [%{"connectionId" => "src_outlook", "enabled" => true}])
    |> Repo.update!()

    t0 = SystemsClock.utc_now()
    t0_ms = DateTime.to_unix(t0, :millisecond)

    valid_delta_1 =
      "https://graph.microsoft.com/v1.0/me/mailFolders/inbox/messages/delta?$deltatoken=tok1"

    valid_delta_2 =
      "https://graph.microsoft.com/v1.0/me/mailFolders/inbox/messages/delta?$deltatoken=tok2"

    valid_delta_3 =
      "https://graph.microsoft.com/v1.0/me/mailFolders/inbox/messages/delta?$deltatoken=tok3"

    outlook_mail = fn key, tid, mid, subject ->
      %{
        "item_key" => key,
        "toolkit" => "outlook",
        "app" => "Outlook",
        "url" => "https://outlook.office.com/mail/id/" <> mid,
        "title" => subject,
        "excerpt" => subject,
        "context" => %{"text" => subject},
        "prompt_context" => subject,
        "relationship" => "your_recent_inbox_and_upcoming_events",
        "facts" => %{"messageTimestamp" => DateTime.to_iso8601(t0)},
        "provider_ids" => %{"threadId" => tid, "messageId" => mid}
      }
    end

    outlook_event = fn key, eid, subject ->
      %{
        "item_key" => key,
        "toolkit" => "outlook",
        "app" => "Outlook",
        "url" => "https://outlook.office.com/calendar/item/" <> eid,
        "title" => subject,
        "excerpt" => subject,
        "context" => %{"text" => subject},
        "prompt_context" => subject,
        "relationship" => "your_recent_inbox_and_upcoming_events",
        "facts" => %{
          "kind" => "event",
          "start" => %{"dateTime" => DateTime.to_iso8601(DateTime.add(t0, 3_600, :second))},
          "end" => %{"dateTime" => DateTime.to_iso8601(DateTime.add(t0, 5_400, :second))}
        },
        "provider_ids" => %{"eventId" => eid}
      }
    end

    # 1. Baseline full sync with 2 messages on same conversation (different messageIds), 1 other thread, and 1 calendar event.
    assert {:ok, %{new: 0, changed: 0}} =
             MemberSourceItems.record(
               profile.id,
               %{
                 collected: %{
                   "src_outlook" => %{
                     "toolkit" => "outlook",
                     "app" => "Outlook",
                     "bound" => %{"truncated" => false},
                     "sync_cursor" => %{
                       "outlookDeltaLink" => valid_delta_1,
                       "userId" => "graph-user-1",
                       "fullSyncAt" => t0_ms
                     },
                     "items" => [
                       outlook_mail.("k_m1", "conv-1", "m1", "Conv 1 Old"),
                       outlook_mail.("k_m2", "conv-1", "m2", "Conv 1 Keep"),
                       outlook_mail.("k_m3", "conv-2", "m3", "Conv 2"),
                       outlook_event.("k_ev1", "ev-1", "Design Review")
                     ]
                   }
                 }
               },
               ["src_outlook"],
               t0
             )

    assert MemberSourceItems.sync_cursors(profile.id) == %{
             "src_outlook" => %{
               "outlookDeltaLink" => valid_delta_1,
               "userId" => "graph-user-1",
               "fullSyncAt" => t0_ms
             }
           }

    # Give k_m1 and k_m3 active waiting attention to verify withdrawal on removal/replacement.
    from(i in MemberSourceItem,
      where:
        i.profile_id == ^profile.id and i.source_id == "src_outlook" and
          i.item_key in ["k_m1", "k_m3", "k_ev1"]
    )
    |> Repo.update_all(
      set: [
        baseline: false,
        attention: %{"outcome" => "waiting", "next_at" => t0_ms + 3_600_000}
      ]
    )

    # 2. Invalid Outlook delta URLs are rejected and preserve prior valid cursor on incremental sync.
    invalid_urls = [
      "http://graph.microsoft.com/v1.0/me/mailFolders/inbox/messages/delta?$deltatoken=x",
      "https://evil.example.com/v1.0/me/mailFolders/inbox/messages/delta?$deltatoken=x",
      "https://user:pass@graph.microsoft.com/v1.0/me/mailFolders/inbox/messages/delta?$deltatoken=x",
      "https://graph.microsoft.com/v1.0/me/../admin/messages/delta?$deltatoken=x",
      "https://graph.microsoft.com/v1.0/me/sendMail",
      "https://graph.microsoft.com/v1.0/me/mailFolders/inbox/messages/delta?$deltatoken=x#frag",
      "https://graph.microsoft.com/v1.0/me\\mailFolders/inbox/messages/delta?$deltatoken=x",
      "https://graph.microsoft.com/v1.0/me/mailFolders/inbox/messages/delta?$deltatoken=bad token",
      "https://graph.microsoft.com/v1.0/me/mailFolders/inbox/messages/delta?$deltatoken=" <>
        String.duplicate("a", 4_100)
    ]

    Enum.with_index(invalid_urls, 1)
    |> Enum.each(fn {bad_url, idx} ->
      t_bad = DateTime.add(t0, idx * 10, :second)

      assert {:ok, %{new: 0, changed: 0}} =
               MemberSourceItems.record(
                 profile.id,
                 %{
                   collected: %{
                     "src_outlook" => %{
                       "toolkit" => "outlook",
                       "app" => "Outlook",
                       "bound" => %{"truncated" => false},
                       "incremental" => true,
                       "sync_cursor" => %{
                         "outlookDeltaLink" => bad_url,
                         "userId" => "graph-user-1",
                         "fullSyncAt" => t0_ms
                       },
                       "items" => []
                     }
                   }
                 },
                 ["src_outlook"],
                 t_bad
               )

      assert MemberSourceItems.sync_cursors(profile.id, t_bad)["src_outlook"]["outlookDeltaLink"] ==
               valid_delta_1
    end)

    # 3. Incremental sync with removed_message_ids: withdraws ONLY m1, keeps sibling m2 in conv-1, keeps conv-2 and calendar event k_ev1.
    t1 = DateTime.add(t0, 120, :second)
    t1_ms = DateTime.to_unix(t1, :millisecond)

    assert {:ok, %{new: 0, changed: 0}} =
             MemberSourceItems.record(
               profile.id,
               %{
                 collected: %{
                   "src_outlook" => %{
                     "toolkit" => "outlook",
                     "app" => "Outlook",
                     "bound" => %{"truncated" => false},
                     "incremental" => true,
                     "removed_message_ids" => ["m1"],
                     "sync_cursor" => %{
                       "outlookDeltaLink" => valid_delta_2,
                       "userId" => "graph-user-1",
                       "fullSyncAt" => t1_ms
                     },
                     "items" => []
                   }
                 }
               },
               ["src_outlook"],
               t1
             )

    [state_after_rm] = MemberSourceItems.states(profile.id)
    assert state_after_rm.current_keys == ["k_m2", "k_m3", "k_ev1"]
    assert state_after_rm.bound["syncCursor"]["outlookDeltaLink"] == valid_delta_2
    # Incremental merge preserves original fullSyncAt for the same userId.
    assert state_after_rm.bound["syncCursor"]["fullSyncAt"] == t0_ms

    m1_row =
      Repo.one!(
        from(i in MemberSourceItem,
          where: i.profile_id == ^profile.id and i.item_key == "k_m1"
        )
      )

    ev1_row =
      Repo.one!(
        from(i in MemberSourceItem,
          where: i.profile_id == ^profile.id and i.item_key == "k_ev1"
        )
      )

    assert m1_row.attention["quiet_hold_until"] == 0
    assert ev1_row.attention["outcome"] == "waiting"
    refute ev1_row.attention["quiet_hold_until"] == 0

    # 4. Incremental new message on existing conversation conv-2 replaces k_m3, withdraws k_m3 attention, keeps k_ev1 intact.
    t2 = DateTime.add(t0, 180, :second)

    assert {:ok, %{new: 1, changed: 0}} =
             MemberSourceItems.record(
               profile.id,
               %{
                 collected: %{
                   "src_outlook" => %{
                     "toolkit" => "outlook",
                     "app" => "Outlook",
                     "bound" => %{"truncated" => false},
                     "incremental" => true,
                     "sync_cursor" => %{
                       "outlookDeltaLink" => valid_delta_3,
                       "userId" => "graph-user-1",
                       "fullSyncAt" => t0_ms
                     },
                     "items" => [outlook_mail.("k_m3_v2", "conv-2", "m3_v2", "Conv 2 Reply")]
                   }
                 }
               },
               ["src_outlook"],
               t2
             )

    [state_after_reply] = MemberSourceItems.states(profile.id)
    assert state_after_reply.current_keys == ["k_m3_v2", "k_m2", "k_ev1"]
    assert state_after_reply.bound["syncCursor"]["outlookDeltaLink"] == valid_delta_3
    assert state_after_reply.bound["syncCursor"]["fullSyncAt"] == t0_ms

    m3_row =
      Repo.one!(
        from(i in MemberSourceItem,
          where: i.profile_id == ^profile.id and i.item_key == "k_m3"
        )
      )

    assert m3_row.attention["quiet_hold_until"] == 0

    # 5. Full sync without a valid sync_cursor (e.g. Outlook mail failed, only calendar succeeded) clears stale outlookDeltaLink.
    t3 = DateTime.add(t0, 240, :second)

    assert {:ok, _} =
             MemberSourceItems.record(
               profile.id,
               %{
                 collected: %{
                   "src_outlook" => %{
                     "toolkit" => "outlook",
                     "app" => "Outlook",
                     "bound" => %{"truncated" => false},
                     "incremental" => false,
                     "items" => [outlook_event.("k_ev1", "ev-1", "Design Review")]
                   }
                 }
               },
               ["src_outlook"],
               t3
             )

    [state_after_degraded_full] = MemberSourceItems.states(profile.id)
    refute Map.has_key?(state_after_degraded_full.bound, "syncCursor")
    assert MemberSourceItems.sync_cursors(profile.id, t3) == %{}

    # 6. Cross-type cursor transition (e.g. Outlook -> Gmail shape) safely replaces without crashing.
    t4 = DateTime.add(t0, 300, :second)

    assert {:ok, _} =
             MemberSourceItems.record(
               profile.id,
               %{
                 collected: %{
                   "src_outlook" => %{
                     "toolkit" => "outlook",
                     "app" => "Outlook",
                     "bound" => %{"truncated" => false},
                     "sync_cursor" => %{
                       "outlookDeltaLink" => valid_delta_3,
                       "userId" => "graph-user-1",
                       "fullSyncAt" => DateTime.to_unix(t4, :millisecond)
                     },
                     "items" => []
                   }
                 }
               },
               ["src_outlook"],
               t4
             )

    t5 = DateTime.add(t0, 360, :second)

    assert {:ok, _} =
             MemberSourceItems.record(
               profile.id,
               %{
                 collected: %{
                   "src_outlook" => %{
                     "toolkit" => "gmail",
                     "app" => "Gmail",
                     "bound" => %{"truncated" => false},
                     "incremental" => true,
                     "sync_cursor" => %{
                       "gmailHistoryId" => "900",
                       "mailbox" => "me@example.com",
                       "fullSyncAt" => t0_ms
                     },
                     "items" => []
                   }
                 }
               },
               ["src_outlook"],
               t5
             )

    [state_cross] = MemberSourceItems.states(profile.id)
    assert state_cross.bound["syncCursor"]["gmailHistoryId"] == "900"
  end
end
