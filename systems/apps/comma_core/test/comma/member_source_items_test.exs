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
    cap = MemberSourceItems.rechecks()

    waits? = fn attention ->
      :ok = MemberSourceItems.settle([item], attention)
      MemberSourceItems.pending?(profile.id)
    end

    # Not before its time.
    refute waits?.(%{"outcome" => "deferred", "next_at" => clock + 60_000, "rechecks" => 1})
    assert waits?.(%{"outcome" => "deferred", "next_at" => clock, "rechecks" => 1})

    # After the budget rechecks it stays in the owner's next actions.
    refute waits?.(%{"outcome" => "deferred", "next_at" => clock, "rechecks" => cap})

    # Its own due time still wakes it, also when the judgment kept it quiet.
    assert waits?.(%{
             "outcome" => "deferred",
             "next_at" => clock,
             "rechecks" => cap,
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

    # Once on `v3:`, a genuine edit triggers `changed: 1` as usual.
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
    cap = MemberSourceItems.rechecks()
    recent = DateTime.add(at, -3_600)
    stale = DateTime.add(at, -49 * 3_600)

    {:ok, _} = collect(profile, "ca-gh", "github", [], nil, start)

    put_rows!(profile, "ca-gh", "github", start, [
      # Off-window retries whose recovery window has closed.
      {"retry-exhausted", %{"outcome" => "retry", "attempts" => 0, "failures" => 3}, recent},
      {"retry-stale", %{"outcome" => "retry", "attempts" => 0, "failures" => 1}, stale},
      # A deferred matter after its last recheck, with no due time.
      {"deferred-spent", %{"outcome" => "deferred", "next_at" => clock, "rechecks" => cap},
       recent},
      # Items a later check can still wake.
      {"retry-live", %{"outcome" => "retry", "attempts" => 0, "failures" => 1}, recent},
      {"quiet-due", %{"outcome" => "quiet", "due_at" => clock + 3_600_000}, recent},
      {"deferred-due",
       %{"outcome" => "deferred", "next_at" => clock, "rechecks" => cap, "due_at" => clock},
       recent}
    ])

    {:ok, %{new: 1}} = collect(profile, "ca-gh", "github", [run("new")], nil, at)

    assert source_count(profile, "ca-gh") == 400

    assert kept_special_keys(profile, "ca-gh") ==
             ~w(deferred-due new quiet-due retry-live)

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

  test "redefer_if_unchanged/3 and clear_due_by_url/3 atomically preserve unrelated keys and never resurrect resolved rows" do
    SystemsClock.manual()
    on_exit(fn -> SystemsClock.reset() end)

    {profile, _workspace} = profile_fixture!()
    t0 = SystemsClock.utc_now()
    t0_ms = DateTime.to_unix(t0, :millisecond)

    source_id = "src-atomic"
    url_a = "https://mail.google.com/mail/u/0/#inbox/atomic-a"
    url_b = "https://mail.google.com/mail/u/0/#inbox/atomic-b"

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
        [
          mail("atomic-a", "Matter A") |> Map.put("url", url_a),
          mail("atomic-b", "Matter B") |> Map.put("url", url_b)
        ],
        %{},
        t1
      )

    rows =
      MemberSourceItems.pending(profile.id, 10)
      |> Map.new(&{&1.item_key, &1})

    row_a = rows["atomic-a"]
    row_b = rows["atomic-b"]

    :ok =
      MemberSourceItems.settle([row_a], %{
        "outcome" => "deferred",
        "reason" => "notification_budget",
        "pool" => "ordinary",
        "at" => t1_ms,
        "next_at" => t1_ms + 60_000,
        "due_at" => t1_ms + 3_600_000,
        "rechecks" => 1,
        "assessment" => %{"role" => "act", "cost" => "slip"}
      })

    :ok = MemberSourceItems.merge_attention(row_a, %{"prep_start_ms" => t1_ms + 1_800_000})

    :ok =
      MemberSourceItems.settle([row_b], %{
        "outcome" => "deferred",
        "reason" => "notification_budget",
        "pool" => "ordinary",
        "at" => t1_ms,
        "next_at" => t1_ms + 60_000,
        "rechecks" => 1
      })

    stale_a = Repo.get!(MemberSourceItem, row_a.id)
    stale_b = Repo.get!(MemberSourceItem, row_b.id)

    # Atomic redefer preserves prep_start_ms, due_at, rechecks, and assessment.
    :ok =
      MemberSourceItems.redefer_if_unchanged(stale_a, t1_ms, %{
        "at" => t1_ms + 120_000,
        "reason" => "screen_cap",
        "pool" => "ordinary",
        "next_at" => t1_ms + 180_000
      })

    after_redefer = Repo.get!(MemberSourceItem, row_a.id)
    assert after_redefer.attention["outcome"] == "deferred"
    assert after_redefer.attention["reason"] == "screen_cap"
    assert after_redefer.attention["next_at"] == t1_ms + 180_000
    assert after_redefer.attention["prep_start_ms"] == t1_ms + 1_800_000
    assert after_redefer.attention["due_at"] == t1_ms + 3_600_000
    assert after_redefer.attention["rechecks"] == 1
    assert after_redefer.attention["assessment"] == %{"role" => "act", "cost" => "slip"}

    # Stale expected_at is ignored without overwriting newer scheduling state.
    :ok =
      MemberSourceItems.redefer_if_unchanged(stale_a, t0_ms, %{
        "at" => t1_ms + 240_000,
        "reason" => "notification_budget",
        "next_at" => t1_ms + 300_000
      })

    assert Repo.get!(MemberSourceItem, row_a.id).attention["next_at"] == t1_ms + 180_000

    # Concurrent clear_due_by_url atomically resolves row_a while keeping prep_start_ms,
    # and a late redefer_if_unchanged from a stale snapshot cannot resurrect row_b.
    assert 1 == MemberSourceItems.clear_due_by_url(profile.id, url_a, DateTime.add(t1, 180))
    resolved_a = Repo.get!(MemberSourceItem, row_a.id)
    assert resolved_a.attention["outcome"] == "resolved"
    refute Map.has_key?(resolved_a.attention, "due_at")
    refute Map.has_key?(resolved_a.attention, "next_at")
    assert resolved_a.attention["prep_start_ms"] == t1_ms + 1_800_000

    assert 1 == MemberSourceItems.clear_due_by_url(profile.id, url_b, DateTime.add(t1, 180))

    :ok =
      MemberSourceItems.redefer_if_unchanged(stale_b, t1_ms, %{
        "at" => t1_ms + 200_000,
        "reason" => "notification_budget",
        "pool" => "ordinary",
        "next_at" => t1_ms + 260_000
      })

    assert Repo.get!(MemberSourceItem, row_b.id).attention["outcome"] == "resolved"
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
end
