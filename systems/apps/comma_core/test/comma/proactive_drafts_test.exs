defmodule Comma.ProactiveDraftsTest do
  use Comma.DataCase, async: false

  alias Comma.Data.{
    EphemeralProactiveDraft,
    RecommendationProfile,
    Workspace,
    WorkspaceMembership
  }

  alias Comma.{MemberSourceItems, ProactiveDrafts, ProactiveTrUsage, Repo}
  alias SalixStore.Ids

  @now ~U[2026-12-10 10:00:00.000000Z]

  test "a discard refuses reads at once, undo is a CAS inside 10 s, and the reaper deletes on time" do
    {profile, workspace} = profile_fixture!()
    {:ok, row} = put!(profile, workspace)
    assert {:ok, _} = ProactiveDrafts.get_readable(row.id, profile.user_id, workspace.id, @now)

    # Device A closes the preview: burn in 10 s, every read and Apply refused now.
    assert {:ok, burning} =
             ProactiveDrafts.discard(row.id, profile.user_id, workspace.id, 1, @now)

    assert burning.row_generation == row.row_generation + 1
    t3 = DateTime.add(@now, 3, :second)

    assert {:error, :draft_unavailable} =
             ProactiveDrafts.get_readable(row.id, profile.user_id, workspace.id, t3)

    assert {:error, :draft_unavailable} =
             ProactiveDrafts.with_locked(row.id, profile.user_id, workspace.id, 1, t3, fn _ ->
               {:ok, :applied}
             end)

    # Undo with the discard's generation restores the draft.
    assert {:error, :burn_window_elapsed} =
             ProactiveDrafts.undo_discard(
               row.id,
               profile.user_id,
               workspace.id,
               row.row_generation,
               t3
             )

    assert {:ok, _} =
             ProactiveDrafts.undo_discard(
               row.id,
               profile.user_id,
               workspace.id,
               burning.row_generation,
               t3
             )

    # The burn job of that generation no longer deletes the undone draft.
    assert ProactiveDrafts.reap(row.id, burning.row_generation, DateTime.add(@now, 10, :second)) ==
             0

    assert {:ok, _} = ProactiveDrafts.get_readable(row.id, profile.user_id, workspace.id, t3)

    # Discard again; the device crashes; the job deletes at burn_at.
    {:ok, again} = ProactiveDrafts.discard(row.id, profile.user_id, workspace.id, 1, t3)
    t12 = DateTime.add(t3, 9, :second)
    assert ProactiveDrafts.reap(row.id, again.row_generation, t12) == 0
    assert ProactiveDrafts.reap(row.id, again.row_generation, DateTime.add(t3, 10, :second)) == 1
    refute Repo.get(EphemeralProactiveDraft, row.id)

    assert {:error, :burn_window_elapsed} =
             ProactiveDrafts.undo_discard(
               row.id,
               profile.user_id,
               workspace.id,
               again.row_generation,
               t3
             )
  end

  test "revoking, resetting or removing a contributing source deletes drafts in the same transaction" do
    {profile, workspace} = profile_fixture!()
    {:ok, row} = put!(profile, workspace)

    :ok = MemberSourceItems.purge_source(workspace.id, "ca_other", profile.user_id)
    assert Repo.get(EphemeralProactiveDraft, row.id)

    :ok = MemberSourceItems.purge_source(workspace.id, "ca_github", profile.user_id)
    refute Repo.get(EphemeralProactiveDraft, row.id)

    {:ok, row} = put!(profile, workspace)
    :ok = MemberSourceItems.purge_toolkits(workspace.id, ["slack"])
    refute Repo.get(EphemeralProactiveDraft, row.id)

    {:ok, row} = put!(profile, workspace)
    :ok = MemberSourceItems.reset(profile.id)
    refute Repo.get(EphemeralProactiveDraft, row.id)
  end

  test "a late write from a read that a revocation overtook cannot bring a draft back" do
    {profile, workspace} = profile_fixture!()

    profile
    |> Ecto.Changeset.change(sources: [source("ca_slack", "slack")])
    |> Repo.update!()

    :ok = MemberSourceItems.purge_source(workspace.id, "ca_github", profile.user_id)

    assert {:error, :source_revoked} = put!(profile, workspace)
    refute ProactiveDrafts.for_root(workspace.id, profile.user_id, "rk1:root")
  end

  test "the body is capped at 64 KiB, the root key has one row, and the Home handle commits first" do
    {profile, workspace} = profile_fixture!()

    assert {:error, :draft_too_large} =
             put!(profile, workspace, body: String.duplicate("a", 65_537))

    assert {:error, :tr_already_accepted} =
             put!(profile, workspace, commit: fn _ -> {:error, :tr_already_accepted} end)

    refute ProactiveDrafts.for_root(workspace.id, profile.user_id, "rk1:root")

    {:ok, first} = put!(profile, workspace)
    {:ok, second} = put!(profile, workspace, expected_rev: 1)
    assert second.id == first.id and second.draft_rev == 2

    # The database refuses an oversized body even past the module.
    assert_raise Ecto.ConstraintError, fn ->
      second
      |> Ecto.Changeset.change(body_markdown: String.duplicate("b", 65_537))
      |> Repo.update!()
    end
  end

  test "a reset of the profile fences out a draft judged before it, sources still enabled" do
    {profile, workspace} = profile_fixture!()
    generation = fn -> Repo.get!(RecommendationProfile, profile.id).proactive_reset_generation end
    before = generation.()

    :ok = MemberSourceItems.reset(profile.id)
    assert generation.() == before + 1

    assert {:error, :profile_reset} = put!(profile, workspace, reset_generation: before)
    refute ProactiveDrafts.for_root(workspace.id, profile.user_id, "rk1:root")
    assert {:ok, _} = put!(profile, workspace, reset_generation: before + 1)
  end

  test "a rewrite is a revision CAS: a burning or changed draft is never replaced or revived" do
    {profile, workspace} = profile_fixture!()
    {:ok, row} = put!(profile, workspace)

    # A first-draft write while a readable revision exists, or a stale revision, is refused.
    assert {:error, :draft_rev_changed} = put!(profile, workspace)
    assert {:error, :draft_rev_changed} = put!(profile, workspace, expected_rev: 2)

    # The owner discards while a rewrite is running: the late rewrite loses.
    {:ok, burning} = ProactiveDrafts.discard(row.id, profile.user_id, workspace.id, 1, @now)
    assert {:error, :draft_unavailable} = put!(profile, workspace, expected_rev: 1)
    assert {:error, :draft_unavailable} = put!(profile, workspace)
    still = Repo.get(EphemeralProactiveDraft, row.id)
    assert still.burn_at == burning.burn_at and still.draft_rev == 1
  end

  test "a delete names one revision of one root of one owner" do
    {profile, workspace} = profile_fixture!()
    {:ok, row} = put!(profile, workspace)

    ref = %{
      owner_user_id: profile.user_id,
      workspace_id: workspace.id,
      root_key: "rk1:root",
      id: row.id,
      draft_rev: 1
    }

    assert ProactiveDrafts.delete(%{ref | draft_rev: 2}) == 0
    assert ProactiveDrafts.delete(%{ref | root_key: "rk1:other"}) == 0
    assert ProactiveDrafts.delete(%{ref | owner_user_id: "usr_other"}) == 0
    assert ProactiveDrafts.delete(Map.put(ref, :evidence_rev, "ev1:newer")) == 0

    # A stale claim's delete of revision 1 leaves a rewrite that committed first.
    {:ok, rewritten} = put!(profile, workspace, expected_rev: 1)
    assert ProactiveDrafts.delete(Map.put(ref, :evidence_rev, "ev1:x")) == 0
    assert Repo.get(EphemeralProactiveDraft, rewritten.id).draft_rev == 2

    assert ProactiveDrafts.delete(%{ref | draft_rev: 2}) == 1
  end

  test "daily caps are the owner's across Workspaces; a quiet pre-gate and seen evidence spend no evaluation" do
    owner = "usr_" <> Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))

    for n <- 1..15 do
      :ok = ProactiveTrUsage.admit_evaluation(owner, "wsp_a", "rk1:a#{n}", "ev1:#{n}", @now)
      :ok = ProactiveTrUsage.admit_evaluation(owner, "wsp_b", "rk1:b#{n}", "ev1:#{n}", @now)
    end

    assert {:error, :daily_budget_exhausted} =
             ProactiveTrUsage.admit_evaluation(owner, "wsp_c", "rk1:c", "ev1:c", @now)

    # The same evidence is judged once, whichever path asks.
    assert {:error, :seen} =
             ProactiveTrUsage.admit_evaluation(owner, "wsp_b", "rk1:a1", "ev1:1", @now)

    :ok = ProactiveTrUsage.note_quiet(owner, "wsp_c", "rk1:q", "ev1:q", @now)

    assert {:error, :seen} =
             ProactiveTrUsage.admit_evaluation(owner, "wsp_c", "rk1:q", "ev1:q", @now)

    assert ProactiveTrUsage.seen?(owner, "rk1:q", "ev1:q", @now)
    assert ProactiveTrUsage.seen?(owner, "rk1:a1", "ev1:1", @now)
    refute ProactiveTrUsage.seen?(owner, "rk1:a1", "ev1:2", @now)
    refute ProactiveTrUsage.seen?("usr_other", "rk1:a1", "ev1:1", @now)

    for n <- 1..30 do
      :ok =
        ProactiveTrUsage.admit_read(
          owner,
          if(rem(n, 2) == 0, do: "wsp_a", else: "wsp_b"),
          :reserved,
          "ca_slack",
          "slack:a/C1/#{n}.000001",
          nil,
          @now
        )
    end

    for n <- 31..60,
        do:
          :ok = ProactiveTrUsage.admit_read(owner, "wsp_c", :reserved, "ca_x", "k#{n}", nil, @now)

    assert {:error, :daily_budget_exhausted} =
             ProactiveTrUsage.admit_read(owner, "wsp_a", :reserved, "ca_x", "k61", nil, @now)
  end

  test "only one device holds a claim lease at a time" do
    {profile, workspace} = profile_fixture!()
    {:ok, row} = put!(profile, workspace)

    assert {:ok, _} = ProactiveDrafts.claim(row.id, profile.user_id, workspace.id, "mac-a", @now)

    assert {:error, :claimed_elsewhere} =
             ProactiveDrafts.claim(row.id, profile.user_id, workspace.id, "mac-b", @now)

    assert {:ok, _} = ProactiveDrafts.claim(row.id, profile.user_id, workspace.id, "mac-a", @now)

    later = DateTime.add(@now, 61, :second)
    assert {:ok, _} = ProactiveDrafts.claim(row.id, profile.user_id, workspace.id, "mac-b", later)
  end

  test "file reads have independent ten-second cooldowns but share the source bucket" do
    owner = "usr_" <> Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))

    admit = fn purpose, ms ->
      ProactiveTrUsage.admit_read(
        owner,
        "wsp_f",
        purpose,
        "ca_slack",
        "slack:a/C1/1.000001",
        "rk1:file",
        DateTime.add(@now, ms, :millisecond)
      )
    end

    assert :ok = admit.(:file, 0)
    assert :ok = admit.(:trigger, 1)
    assert {:error, :cooldown} = admit.(:file, 9_999)
    assert :ok = admit.(:file, 10_000)
    assert {:error, :rate_limited} = admit.(:file, 20_000)
    assert {:error, :cooldown} = admit.(:trigger, 299_999)
    assert :ok = admit.(:trigger, 300_001)
  end

  test "targeted reads keep a 5-minute cooldown, a 3-token bucket and a 60/day cap with 10 reserved" do
    owner = "usr_" <> Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))
    ws = "wsp_usage"

    admit = fn purpose, source, anchor, at ->
      ProactiveTrUsage.admit_read(owner, ws, purpose, source, anchor, "rk1:x", at)
    end

    assert :ok = admit.(:trigger, "ca_slack", "slack:a/C1/1.000001", @now)

    assert {:error, :cooldown} =
             admit.(:trigger, "ca_slack", "slack:a/C1/1.000001", DateTime.add(@now, 299, :second))

    # Two different threads within a minute are both read.
    assert :ok =
             admit.(:trigger, "ca_slack", "slack:a/C1/2.000001", DateTime.add(@now, 30, :second))

    assert :ok =
             admit.(:trigger, "ca_slack", "slack:a/C1/3.000001", DateTime.add(@now, 40, :second))

    assert {:error, :rate_limited} =
             admit.(:trigger, "ca_slack", "slack:a/C1/4.000001", DateTime.add(@now, 50, :second))

    # Another source has its own bucket; a reserved re-read is never throttled.
    assert :ok =
             admit.(:trigger, "ca_github", "github:a/b/issues/1", DateTime.add(@now, 50, :second))

    assert :ok =
             admit.(:reserved, "ca_slack", "slack:a/C1/1.000001", DateTime.add(@now, 51, :second))

    # One token back after 100 s.
    assert :ok =
             admit.(:trigger, "ca_slack", "slack:a/C1/4.000001", DateTime.add(@now, 150, :second))

    # Fill the regular 50 across the day, then only the reserve remains.
    start = DateTime.add(@now, 600, :second)

    regular =
      Enum.reduce_while(1..60, 0, fn n, count ->
        at = DateTime.add(start, n * 400, :second)

        case admit.(:draft, "ca_github", "github:a/b/issues/#{n + 10}", at) do
          :ok -> {:cont, count + 1}
          {:error, :daily_budget_exhausted} -> {:halt, count}
        end
      end)

    # 5 regular reads came before; 45 more reach the regular cap of 50.
    assert regular == 45
    late = DateTime.add(start, 61 * 400, :second)
    assert :ok = admit.(:reserved, "ca_github", "github:a/b/issues/99", late)

    assert ProactiveTrUsage.admit(owner, ws, :draft, "rk1:x", late) == :ok

    for _ <- 1..4, do: :ok = ProactiveTrUsage.admit(owner, ws, :draft, "rk1:x", late)

    assert {:error, :daily_budget_exhausted} =
             ProactiveTrUsage.admit(owner, ws, :draft, "rk1:x", late)
  end

  test "artifact DB CHECK constraint, projection isolation, and combined image budget" do
    {profile, workspace} = profile_fixture!()

    png =
      <<0x89, "PNG", 13, 10, 26, 10, 0, 0, 0, 13, "IHDR", 0, 0, 0, 8, 0, 0, 0, 8, 8, 2, 0, 0, 0>>

    {:ok, prd} = put!(profile, workspace, root: "rk1:prd_default")
    assert prd.artifact_kind == "prd"
    assert is_nil(prd.artifact_mime)
    assert is_nil(prd.artifact_bytes)

    {:ok, img} =
      put!(profile, workspace,
        root: "rk1:img_row",
        artifact_kind: "image",
        artifact_mime: "image/png",
        artifact_bytes: png
      )

    assert {:ok, meta} = ProactiveDrafts.get_readable(img.id, profile.user_id, workspace.id, @now)
    assert meta.artifact_kind == "image"
    assert meta.artifact_mime == "image/png"
    assert is_nil(meta.artifact_bytes)

    listed_img =
      ProactiveDrafts.list_readable(profile.user_id, workspace.id, @now)
      |> Enum.find(&(&1.id == img.id))

    assert listed_img.artifact_kind == "image"
    assert listed_img.artifact_mime == "image/png"
    refute Map.has_key?(listed_img, :artifact_bytes)

    found = ProactiveDrafts.for_root(workspace.id, profile.user_id, "rk1:img_row")
    assert found.artifact_kind == "image"
    assert is_nil(found.artifact_bytes)

    assert {:ok, full} =
             ProactiveDrafts.get_readable_with_artifact(
               img.id,
               profile.user_id,
               workspace.id,
               @now,
               1
             )

    assert full.artifact_bytes == png

    assert {:error, :draft_rev_changed} =
             ProactiveDrafts.get_readable_with_artifact(
               img.id,
               profile.user_id,
               workspace.id,
               @now,
               2
             )

    base_sql = """
    INSERT INTO ephemeral_proactive_drafts
      (id, profile_id, owner_user_id, workspace_id, root_key, mail_key, intent_epoch,
       draft_rev, row_generation, evidence_rev, title, contributing_sources, body_markdown,
       artifact_kind, artifact_mime, artifact_bytes, expires_at, inserted_at, updated_at)
    VALUES
      ($1, $2, $3, $4, $5, $6, 'ep1', 1, 1, 'ev1', 't', '[]'::jsonb, 'cap', 'image', $7, $8, $9, $9, $9)
    """

    exp = DateTime.add(@now, 3600, :second)
    {:ok, pid_bin} = Ecto.UUID.dump(profile.id)

    assert_raise Postgrex.Error, ~r/ephemeral_proactive_drafts_artifact_check/, fn ->
      Repo.query!(base_sql, [
        "pdr_bad_mime",
        pid_bin,
        profile.user_id,
        workspace.id,
        "rk1:bad1",
        "mk1",
        nil,
        png,
        exp
      ])
    end

    oversized = :binary.copy(<<0>>, 2_097_153)

    assert_raise Postgrex.Error, ~r/ephemeral_proactive_drafts_artifact_check/, fn ->
      Repo.query!(base_sql, [
        "pdr_bad_size",
        pid_bin,
        profile.user_id,
        workspace.id,
        "rk1:bad2",
        "mk2",
        "image/png",
        oversized,
        exp
      ])
    end

    owner = "owner_img_budget_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    assert :ok = ProactiveTrUsage.admit_image(owner, workspace.id, "rk1:a", "ev1", @now)

    assert {:error, :already_dispatched} =
             ProactiveTrUsage.admit_image(owner, workspace.id, "rk1:a", "ev1", @now)

    assert :ok = ProactiveTrUsage.admit_image(owner, workspace.id, "rk1:b", "ev1", @now)

    assert {:error, :daily_budget_exhausted} =
             ProactiveTrUsage.admit_image(owner, workspace.id, "rk1:c", "ev1", @now)

    assert :ok = ProactiveTrUsage.admit(owner, workspace.id, :draft, "rk1:d", @now)
    assert :ok = ProactiveTrUsage.admit(owner, workspace.id, :draft, "rk1:e", @now)
    assert :ok = ProactiveTrUsage.admit(owner, workspace.id, :draft, "rk1:f", @now)

    assert {:error, :daily_budget_exhausted} =
             ProactiveTrUsage.admit(owner, workspace.id, :draft, "rk1:g", @now)
  end

  test "demo artifact CHECK constraint, 128 KiB limit, combined 5-draft cap with concurrency, and 2-demo sub-cap" do
    {profile, workspace} = profile_fixture!()

    html_128k =
      "<!doctype html><html><body>" <> :binary.copy("a", 131_072 - 41) <> "</body></html>"

    assert byte_size(html_128k) == 131_072

    {:ok, row} =
      put!(profile, workspace,
        root: "rk1:demo_ok",
        artifact_kind: "demo",
        artifact_mime: "text/html",
        artifact_bytes: html_128k
      )

    {:ok, meta_only} =
      ProactiveDrafts.get_readable(row.id, profile.user_id, workspace.id, @now)

    assert meta_only.artifact_kind == "demo"
    assert meta_only.artifact_mime == "text/html"
    assert is_nil(meta_only.artifact_bytes)

    {:ok, with_bytes} =
      ProactiveDrafts.get_readable_with_artifact(row.id, profile.user_id, workspace.id, @now, 1)

    assert with_bytes.artifact_bytes == html_128k

    assert {:error, :artifact_too_large} =
             put!(profile, workspace,
               root: "rk1:demo_big",
               artifact_kind: "demo",
               artifact_mime: "text/html",
               artifact_bytes: html_128k <> "!"
             )

    assert {:error, :invalid_artifact} =
             put!(profile, workspace,
               root: "rk1:demo_mime",
               artifact_kind: "demo",
               artifact_mime: "text/plain",
               artifact_bytes: "<h1>hi</h1>"
             )

    base_sql = """
    INSERT INTO ephemeral_proactive_drafts
      (id, profile_id, owner_user_id, workspace_id, root_key, mail_key, intent_epoch,
       draft_rev, row_generation, evidence_rev, title, contributing_sources, body_markdown,
       artifact_kind, artifact_mime, artifact_bytes, expires_at, inserted_at, updated_at)
    VALUES
      ($1, $2, $3, $4, $5, $6, 'ep1', 1, 1, 'ev1', 't', '[]'::jsonb, 'cap', 'demo', $7, $8, $9, $9, $9)
    """

    exp = DateTime.add(@now, 3600, :second)
    {:ok, pid_bin} = Ecto.UUID.dump(profile.id)

    assert_raise Postgrex.Error, ~r/ephemeral_proactive_drafts_artifact_check/, fn ->
      Repo.query!(base_sql, [
        "pdr_demo_null_mime",
        pid_bin,
        profile.user_id,
        workspace.id,
        "rk1:dbad1",
        "mk1",
        nil,
        "<h1>hi</h1>",
        exp
      ])
    end

    assert_raise Postgrex.Error, ~r/ephemeral_proactive_drafts_artifact_check/, fn ->
      Repo.query!(base_sql, [
        "pdr_demo_oversize",
        pid_bin,
        profile.user_id,
        workspace.id,
        "rk1:dbad2",
        "mk2",
        "text/html",
        html_128k <> "!",
        exp
      ])
    end

    # Demo 2-per-24h sub-cap + (draft_demo, root_key, evidence_rev) deduplication.
    owner = "owner_demo_budget_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    assert :ok = ProactiveTrUsage.admit_demo(owner, workspace.id, "rk1:d1", "ev1", @now)

    assert {:error, :already_dispatched} =
             ProactiveTrUsage.admit_demo(owner, workspace.id, "rk1:d1", "ev1", @now)

    assert :ok = ProactiveTrUsage.admit_demo(owner, workspace.id, "rk1:d2", "ev1", @now)

    assert {:error, :daily_budget_exhausted} =
             ProactiveTrUsage.admit_demo(owner, workspace.id, "rk1:d3", "ev1", @now)

    # Combined 5-draft cap across draft / draft_image / draft_demo (2 demos + 2 images = 4).
    assert :ok = ProactiveTrUsage.admit_image(owner, workspace.id, "rk1:i1", "ev1", @now)
    assert :ok = ProactiveTrUsage.admit_image(owner, workspace.id, "rk1:i2", "ev1", @now)

    # 5th slot contention: two concurrent admissions race for the final slot; exactly 1 wins.
    t1 = Task.async(fn -> ProactiveTrUsage.admit(owner, workspace.id, :draft, "rk1:p1", @now) end)
    t2 = Task.async(fn -> ProactiveTrUsage.admit(owner, workspace.id, :draft, "rk1:p2", @now) end)
    results = Enum.sort([Task.await(t1, :infinity), Task.await(t2, :infinity)])
    assert results == [:ok, {:error, :daily_budget_exhausted}]
  end

  test "R2-C-b I0: PG DML executes before commit_handle so deterministic DB errors never touch Home" do
    {profile, workspace} = profile_fixture!()
    calls = :atomics.new(1, signed: false)

    assert_raise Postgrex.Error, fn ->
      ProactiveDrafts.put(
        %{
          profile_id: profile.id,
          owner_user_id: profile.user_id,
          workspace_id: workspace.id,
          root_key: "rk1:dml_first",
          mail_key: ~s(["proactive_root","rk1:dml_first"]),
          intent_epoch: "e1",
          evidence_rev: "ev1:x",
          # NOT NULL constraint violation on ephemeral_proactive_drafts.title
          title: nil,
          contributing_sources: [
            %{"source_id" => "ca_slack", "toolkit" => "slack", "anchor_key" => "slack:a/C1/1"}
          ],
          body_markdown: "# PRD\n",
          artifact_kind: "prd"
        },
        @now,
        fn _handle ->
          :atomics.add(calls, 1, 1)
          :ok
        end
      )
    end

    assert :atomics.get(calls, 1) == 0
    refute ProactiveDrafts.for_root(workspace.id, profile.user_id, "rk1:dml_first")
  end

  test "R2-C-b I3: replaces allows replacing an unheld orphan, rolls back on commit_handle error, and never replaces a burning draft" do
    {profile, workspace} = profile_fixture!()
    {:ok, orig} = put!(profile, workspace, root: "rk1:orphan")

    # Without :replaces, first-draft put against readable row still fails
    assert {:error, :draft_rev_changed} = put!(profile, workspace, root: "rk1:orphan")

    # With :replaces, commit_handle receives replaced_id and rolls back PG delete+insert on error
    assert {:error, :still_held} =
             ProactiveDrafts.put(
               %{
                 profile_id: profile.id,
                 owner_user_id: profile.user_id,
                 workspace_id: workspace.id,
                 root_key: "rk1:orphan",
                 mail_key: ~s(["proactive_root","rk1:orphan"]),
                 intent_epoch: "e2",
                 evidence_rev: "ev2:x",
                 title: "Replacement",
                 contributing_sources: [
                   %{
                     "source_id" => "ca_slack",
                     "toolkit" => "slack",
                     "anchor_key" => "slack:a/C1/1"
                   }
                 ],
                 body_markdown: "# New\n",
                 artifact_kind: "prd",
                 replaces: orig.id
               },
               @now,
               fn handle ->
                 assert handle.replaced_id == orig.id
                 {:error, :still_held}
               end
             )

    assert ProactiveDrafts.for_root(workspace.id, profile.user_id, "rk1:orphan").id == orig.id

    # With :replaces and :ok commit_handle, orphan is replaced with rev 1 and bumped row_generation
    assert {:ok, replaced} =
             ProactiveDrafts.put(
               %{
                 profile_id: profile.id,
                 owner_user_id: profile.user_id,
                 workspace_id: workspace.id,
                 root_key: "rk1:orphan",
                 mail_key: ~s(["proactive_root","rk1:orphan"]),
                 intent_epoch: "e2",
                 evidence_rev: "ev2:x",
                 title: "Replacement",
                 contributing_sources: [
                   %{
                     "source_id" => "ca_slack",
                     "toolkit" => "slack",
                     "anchor_key" => "slack:a/C1/1"
                   }
                 ],
                 body_markdown: "# New\n",
                 artifact_kind: "prd",
                 replaces: orig.id
               },
               @now,
               fn handle ->
                 assert handle.replaced_id == orig.id
                 :ok
               end
             )

    assert replaced.id != orig.id
    assert replaced.draft_rev == 1
    assert replaced.row_generation == orig.row_generation + 1

    # Burning draft is NEVER replaced even with :replaces
    {:ok, burning} =
      ProactiveDrafts.discard(replaced.id, profile.user_id, workspace.id, 1, @now)

    assert {:error, :draft_unavailable} =
             ProactiveDrafts.put(
               %{
                 profile_id: profile.id,
                 owner_user_id: profile.user_id,
                 workspace_id: workspace.id,
                 root_key: "rk1:orphan",
                 mail_key: ~s(["proactive_root","rk1:orphan"]),
                 intent_epoch: "e3",
                 evidence_rev: "ev3:x",
                 title: "Should Not Replace Burning",
                 contributing_sources: [
                   %{
                     "source_id" => "ca_slack",
                     "toolkit" => "slack",
                     "anchor_key" => "slack:a/C1/1"
                   }
                 ],
                 body_markdown: "# Nope\n",
                 artifact_kind: "prd",
                 replaces: burning.id
               },
               DateTime.add(@now, 1, :second),
               fn _ -> flunk("commit_handle must not run for burning draft") end
             )
  end

  defp put!(profile, workspace, opts \\ []) do
    root = Keyword.get(opts, :root, "rk1:root")

    ProactiveDrafts.put(
      %{
        profile_id: profile.id,
        owner_user_id: profile.user_id,
        workspace_id: workspace.id,
        root_key: root,
        mail_key: ~s(["proactive_root","#{root}"]),
        intent_epoch: "e1",
        evidence_rev: "ev1:x",
        title: "Invoice export",
        contributing_sources: [
          %{
            "source_id" => "ca_slack",
            "toolkit" => "slack",
            "anchor_key" => "slack:a/C1/1.000001"
          },
          %{
            "source_id" => "ca_github",
            "toolkit" => "github",
            "anchor_key" => "github:a/b/issues/1"
          }
        ],
        body_markdown: Keyword.get(opts, :body, "# PRD\n"),
        artifact_kind: Keyword.get(opts, :artifact_kind, "prd"),
        artifact_mime: Keyword.get(opts, :artifact_mime),
        artifact_bytes: Keyword.get(opts, :artifact_bytes),
        expected_rev: Keyword.get(opts, :expected_rev),
        expected_reset_generation: Keyword.get(opts, :reset_generation)
      },
      @now,
      Keyword.get(opts, :commit, fn _handle -> :ok end)
    )
  end

  defp source(id, app),
    do: %{"connectionId" => id, "appId" => app, "kind" => "managed_oauth", "enabled" => true}

  defp profile_fixture! do
    {:ok, user} =
      Comma.Accounts.create_user(%{
        "email" => "drafts-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
      })

    tenant_id = Ids.new_tenant_id()
    group_id = Ids.new_group_id(tenant_id)

    workspace =
      %Workspace{}
      |> Workspace.changeset(%{
        id: "wsp-drafts-#{SystemsRuntime.Proc.unique_integer([:positive])}",
        owner_user_id: user["id"],
        salix_tenant_id: tenant_id,
        salix_group_id: group_id,
        group_generation: "generation-1",
        salix_router_agent_id: Ids.new_agent_id(group_id),
        salix_worker_agent_id: Ids.new_agent_id(group_id),
        billing_owner_id: "billing-#{user["id"]}",
        name: "Drafts",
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
      |> Ecto.Changeset.change(
        sources: [source("ca_slack", "slack"), source("ca_github", "github")]
      )
      |> Repo.update!()

    {profile, workspace}
  end
end
