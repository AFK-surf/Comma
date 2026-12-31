defmodule SalixStore.WorkspaceKnowledgeSupersedeTest do
  use ExUnit.Case, async: false

  alias SalixStore.{Crypto, Repo, TriageProductRuntime}

  setup do
    Repo.query!("TRUNCATE triage_context_entries")
    :ok
  end

  test "supersedes_entry_id atomically replaces active project entry across subject and kind" do
    {:ok, %{"entries" => [%{"entry_id" => fact_id, "disposition" => "created"}]}} =
      record("proj-1", [
        candidate("project_fact", "Acme approval", "Pending review", "ref-1", 1_760_000_000_000)
      ])

    # Cross-subject supersede (same kind)
    {:ok,
     %{
       "active_count" => 1,
       "entries" => [
         %{
           "entry_id" => moved_id,
           "state" => "active",
           "disposition" => "superseded",
           "superseded_entry_id" => ^fact_id
         }
       ]
     }} =
      record("proj-1", [
        candidate(
          "project_fact",
          "Acme status",
          "Escalated to engineering",
          "ref-2",
          1_760_000_001_000,
          supersedes_entry_id: fact_id
        )
      ])

    assert row_state(fact_id) == {"superseded", moved_id}
    assert row_state(moved_id) == {"active", nil}

    # Exact retry after cross-subject supersede stays idempotent duplicate
    {:ok,
     %{
       "active_count" => 1,
       "entries" => [
         %{
           "entry_id" => ^moved_id,
           "state" => "active",
           "disposition" => "duplicate"
         }
       ]
     }} =
      record("proj-1", [
        candidate(
          "project_fact",
          "Acme status",
          "Escalated to engineering",
          "ref-2",
          1_760_000_001_000,
          supersedes_entry_id: fact_id
        )
      ])

    # Cross-kind supersede (project_fact -> decision with new subject)
    {:ok,
     %{
       "active_count" => 1,
       "entries" => [
         %{
           "entry_id" => decision_id,
           "state" => "active",
           "disposition" => "superseded",
           "superseded_entry_id" => ^moved_id
         }
       ]
     }} =
      record("proj-1", [
        candidate(
          "decision",
          "Acme",
          "Archived after review",
          "ref-3",
          1_760_000_002_000,
          supersedes_entry_id: moved_id
        )
      ])

    assert row_state(moved_id) == {"superseded", decision_id}
    assert row_state(decision_id) == {"active", nil}

    assert {:ok, [%{entry_id: ^decision_id, kind: "decision"}]} =
             TriageProductRuntime.list_active_context("proj-1", knowledge_scopes: ["project"])
  end

  test "cross-subject supersede enforces strict watermark monotonicity and unlocks legacy unwatermarked rows" do
    {:ok, %{"entries" => [%{"entry_id" => current_id}]}} =
      record("proj-1", [
        candidate("project_fact", "Acme pending", "Waiting", "ref-10", 1_760_000_010_000)
      ])

    # Same-ms and older timestamps must be rejected without inserting a duplicate row
    for ts <- [1_760_000_010_000, 1_760_000_009_000] do
      assert {:ok,
              %{
                "active_count" => 0,
                "entries" => [
                  %{
                    "entry_id" => ^current_id,
                    "reason" => "stale_or_unverified_source",
                    "active_entry_id" => ^current_id,
                    "state" => "ignored",
                    "disposition" => "stale_ignored"
                  }
                ]
              }} =
               record("proj-1", [
                 candidate("decision", "Acme", "Archived", "ref-stale-#{ts}", ts,
                   supersedes_entry_id: current_id
                 )
               ])
    end

    assert {:ok, [%{entry_id: ^current_id}]} =
             TriageProductRuntime.list_active_context("proj-1", knowledge_scopes: ["project"])

    # Legacy unwatermarked row can be superseded across subject/kind with exact supersedes_entry_id
    {:ok, %{"entries" => [%{"entry_id" => legacy_id}]}} =
      record("proj-1", [
        %{
          "kind" => "project_fact",
          "subject" => "Legacy deploy window",
          "value" => "Tuesdays",
          "confidence" => "explicit",
          "source_refs" => ["feishu://c1/oc_1/legacy"]
        }
      ])

    assert {:ok,
            %{
              "active_count" => 1,
              "entries" => [
                %{
                  "entry_id" => replaced_id,
                  "state" => "active",
                  "disposition" => "superseded",
                  "superseded_entry_id" => ^legacy_id
                }
              ]
            }} =
             record("proj-1", [
               candidate(
                 "decision",
                 "Deploy schedule",
                 "Thursdays",
                 "ref-legacy-fix",
                 1_760_000_020_000,
                 supersedes_entry_id: legacy_id
               )
             ])

    assert row_state(legacy_id) == {"superseded", replaced_id}
  end

  test "isolates cross-project, non-project scope, and missing or already-superseded targets while allowing project follow_up supersede" do
    {:ok, %{"entries" => [%{"entry_id" => other_proj_id}]}} =
      record("proj-other", [
        candidate("project_fact", "Other secret", "Original", "ref-other", 1_760_000_000_000)
      ])

    person_id = insert_raw_active!("proj-1", "project_fact", "person", "Person note", "Keep")
    person_fu_id = insert_raw_active!("proj-1", "follow_up", "person", "Person follow up", "Keep")
    follow_up_id = insert_raw_active!("proj-1", "follow_up", "project", "Follow up", "Keep")

    for {label, target_id} <- [
          {"other_project", other_proj_id},
          {"person_scope", person_id},
          {"person_follow_up", person_fu_id},
          {"missing", "triage-context-does-not-exist"}
        ] do
      assert {:ok,
              %{
                "active_count" => 0,
                "entries" => [
                  %{
                    "state" => "ignored",
                    "reason" => "target_not_found",
                    "disposition" => "stale_ignored"
                  }
                ]
              }} =
               record("proj-1", [
                 candidate(
                   "decision",
                   "Target #{label}",
                   "Overwrite",
                   "ref-#{label}",
                   1_760_000_050_000,
                   supersedes_entry_id: target_id
                 )
               ])
    end

    assert row_state(other_proj_id) == {"active", nil}
    assert row_state(person_id) == {"active", nil}
    assert row_state(person_fu_id) == {"active", nil}

    # Project-scoped follow_up is eligible for cross-kind supersede.
    assert {:ok,
            %{
              "active_count" => 1,
              "entries" => [
                %{
                  "entry_id" => fu_replacement_id,
                  "state" => "active",
                  "disposition" => "superseded",
                  "superseded_entry_id" => ^follow_up_id
                }
              ]
            }} =
             record("proj-1", [
               candidate(
                 "decision",
                 "Target follow_up_kind",
                 "Resolved into decision",
                 "ref-follow-up",
                 1_760_000_050_000,
                 supersedes_entry_id: follow_up_id
               )
             ])

    assert row_state(follow_up_id) == {"superseded", fu_replacement_id}

    # Already-superseded target returns stale_ignored when new slot is empty (no split-brain)
    {:ok, %{"entries" => [%{"entry_id" => first_id}]}} =
      record("proj-1", [
        candidate("project_fact", "Topic A", "V1", "ref-a1", 1_760_000_000_000)
      ])

    {:ok, %{"entries" => [%{"entry_id" => winner_id, "disposition" => "superseded"}]}} =
      record("proj-1", [
        candidate("decision", "Topic B", "V2", "ref-b1", 1_760_000_001_000,
          supersedes_entry_id: first_id
        )
      ])

    assert {:ok,
            %{
              "active_count" => 0,
              "entries" => [%{"state" => "ignored", "disposition" => "stale_ignored"}]
            }} =
             record("proj-1", [
               candidate("decision", "Topic C", "V3", "ref-c1", 1_760_000_002_000,
                 supersedes_entry_id: first_id
               )
             ])

    assert {:ok, active} =
             TriageProductRuntime.list_active_context("proj-1",
               kinds: ["project_fact", "decision"],
               knowledge_scopes: ["project"]
             )

    assert MapSet.new(Enum.map(active, & &1.entry_id)) ==
             MapSet.new([winner_id, fu_replacement_id])
  end

  test "superseding into an occupied target slot handles same-value merge, dual supersede, and newer-active protection" do
    # 1. Same-value merge into occupied target slot reinforces active and supersedes target
    {:ok, %{"entries" => [%{"entry_id" => old_slot_id}]}} =
      record("proj-1", [
        candidate("project_fact", "Acme pending", "Pending", "ref-m1", 1_760_000_000_000)
      ])

    {:ok, %{"entries" => [%{"entry_id" => dest_active_id}]}} =
      record("proj-1", [
        candidate("decision", "Acme", "Archived", "ref-m2", 1_760_000_001_000)
      ])

    assert {:ok,
            %{
              "active_count" => 1,
              "entries" => [
                %{
                  "entry_id" => ^dest_active_id,
                  "state" => "active",
                  "disposition" => "reinforced",
                  "superseded_entry_id" => ^old_slot_id,
                  "superseded_entry_ids" => [^old_slot_id]
                }
              ]
            }} =
             record("proj-1", [
               candidate("decision", "Acme", "Archived", "ref-m3", 1_760_000_002_000,
                 supersedes_entry_id: old_slot_id
               )
             ])

    assert row_state(old_slot_id) == {"superseded", dest_active_id}
    assert row_state(dest_active_id) == {"active", nil}

    # 2. Occupied target slot with newer active watermark protects active and leaves both untouched
    {:ok, %{"entries" => [%{"entry_id" => stale_old_id}]}} =
      record("proj-1", [
        candidate("project_fact", "Beta pending", "Pending", "ref-p1", 1_760_000_000_000)
      ])

    {:ok, %{"entries" => [%{"entry_id" => newer_dest_id}]}} =
      record("proj-1", [
        candidate("decision", "Beta", "Finalized", "ref-p2", 1_760_000_010_000)
      ])

    assert {:ok,
            %{
              "active_count" => 0,
              "entries" => [
                %{
                  "entry_id" => ^newer_dest_id,
                  "reason" => "stale_or_unverified_source",
                  "active_entry_id" => ^newer_dest_id,
                  "state" => "ignored",
                  "disposition" => "stale_ignored"
                }
              ]
            }} =
             record("proj-1", [
               candidate("decision", "Beta", "Intermediate", "ref-p3", 1_760_000_005_000,
                 supersedes_entry_id: stale_old_id
               )
             ])

    assert row_state(stale_old_id) == {"active", nil}
    assert row_state(newer_dest_id) == {"active", nil}

    # 3. Incoming newer than both target and occupied active atomically supersedes both
    assert {:ok,
            %{
              "active_count" => 1,
              "entries" => [
                %{
                  "entry_id" => merged_id,
                  "state" => "active",
                  "disposition" => "superseded",
                  "superseded_entry_id" => ^stale_old_id,
                  "superseded_entry_ids" => [^stale_old_id, ^newer_dest_id]
                }
              ]
            }} =
             record("proj-1", [
               candidate("decision", "Beta", "Finalized v2", "ref-p4", 1_760_000_020_000,
                 supersedes_entry_id: stale_old_id
               )
             ])

    assert row_state(stale_old_id) == {"superseded", merged_id}
    assert row_state(newer_dest_id) == {"superseded", merged_id}
    assert row_state(merged_id) == {"active", nil}
  end

  test "exact active match with active supersedes_entry_id still retires target and stays idempotent on retry" do
    {:ok, %{"entries" => [%{"entry_id" => old_id}]}} =
      record("proj-1", [
        candidate(
          "project_fact",
          "Acme pending",
          "Pending review",
          "ref-ex1",
          1_760_000_000_000
        )
      ])

    {:ok, %{"entries" => [%{"entry_id" => new_id}]}} =
      record("proj-1", [
        candidate("decision", "Acme", "Archived", "ref-ex2", 1_760_000_005_000)
      ])

    # Replaying the exact same destination payload with supersedes_entry_id retires old_id
    assert {:ok,
            %{
              "active_count" => 1,
              "entries" => [
                %{
                  "entry_id" => ^new_id,
                  "state" => "active",
                  "disposition" => "duplicate",
                  "superseded_entry_id" => ^old_id
                }
              ]
            }} =
             record("proj-1", [
               candidate("decision", "Acme", "Archived", "ref-ex2", 1_760_000_005_000,
                 supersedes_entry_id: old_id
               )
             ])

    assert row_state(old_id) == {"superseded", new_id}
    assert row_state(new_id) == {"active", nil}

    # Second exact retry now sees target retired and returns pure duplicate
    assert {:ok,
            %{
              "active_count" => 1,
              "entries" => [entry]
            }} =
             record("proj-1", [
               candidate("decision", "Acme", "Archived", "ref-ex2", 1_760_000_005_000,
                 supersedes_entry_id: old_id
               )
             ])

    assert entry == %{"entry_id" => new_id, "state" => "active", "disposition" => "duplicate"}
  end

  test "invalid or cross-project supersedes_entry_id never mutates an occupied active slot" do
    {:ok, %{"entries" => [%{"entry_id" => other_proj_id}]}} =
      record("proj-other", [
        candidate("project_fact", "Other topic", "Original", "ref-o1", 1_760_000_000_000)
      ])

    {:ok, %{"entries" => [%{"entry_id" => active_id}]}} =
      record("proj-1", [
        candidate("decision", "Release cadence", "Tuesdays", "ref-r1", 1_760_000_001_000)
      ])

    # Attempting to supersede occupied active_id with a cross-project or missing supersedes_entry_id
    # must return stale_ignored (even with newer ts or matching value) and leave active_id untouched
    for {suffix, val, bad_id} <- [
          {"diff-cross", "Thursdays", other_proj_id},
          {"same-cross", "Tuesdays", other_proj_id},
          {"diff-missing", "Fridays", "triage-context-missing"}
        ] do
      assert {:ok,
              %{
                "active_count" => 0,
                "entries" => [
                  %{
                    "entry_id" => ^active_id,
                    "state" => "ignored",
                    "disposition" => "stale_ignored"
                  }
                ]
              }} =
               record("proj-1", [
                 candidate("decision", "Release cadence", val, "ref-#{suffix}", 1_760_000_010_000,
                   supersedes_entry_id: bad_id
                 )
               ])
    end

    assert row_state(active_id) == {"active", nil}
    assert row_state(other_proj_id) == {"active", nil}

    assert {:ok, [%{entry_id: ^active_id, payload: payload}]} =
             TriageProductRuntime.list_active_context("proj-1", knowledge_scopes: ["project"])

    assert payload["value"] == "Tuesdays"
    assert payload["source_refs"] == ["feishu://c1/oc_1/ref-r1"]
  end

  test "retired slot rejects older or intermediate-watermark writes and cross-slot moves until strictly newer" do
    t_0830 = 1_760_000_000_000
    t_0900 = t_0830 + 1_800_000
    t_0930 = t_0900 + 1_800_000
    t_1000 = t_0930 + 1_800_000
    t_1100 = t_1000 + 3_600_000

    # T (09:00, S1) superseded across slots by N (10:00, S2)
    {:ok, %{"entries" => [%{"entry_id" => old_s1_id}]}} =
      record("proj-1", [
        candidate("project_fact", "Northwind status", "Pending", "ref-nw1", t_0900)
      ])

    {:ok, %{"entries" => [%{"entry_id" => new_s2_id, "disposition" => "superseded"}]}} =
      record("proj-1", [
        candidate("decision", "Northwind", "Archived", "ref-nw2", t_1000,
          supersedes_entry_id: old_s1_id
        )
      ])

    # 09:30 (between 09:00 and 10:00) and 08:30 writes to retired S1 must be stale_ignored
    for {label, ts} <- [{"0930", t_0930}, {"0830", t_0830}] do
      assert {:ok,
              %{
                "active_count" => 0,
                "entries" => [
                  %{
                    "entry_id" => ^new_s2_id,
                    "reason" => "stale_or_unverified_source",
                    "active_entry_id" => ^new_s2_id,
                    "state" => "ignored",
                    "disposition" => "stale_ignored"
                  }
                ]
              }} =
               record("proj-1", [
                 candidate(
                   "project_fact",
                   "Northwind status",
                   "Late #{label}",
                   "ref-#{label}",
                   ts
                 )
               ])
    end

    # Cross-slot migration at 09:30 into retired S1 (10:00) must also be rejected
    {:ok, %{"entries" => [%{"entry_id" => other_id}]}} =
      record("proj-1", [
        candidate("project_fact", "Northwind temp", "Temp", "ref-nwt", t_0830)
      ])

    assert {:ok,
            %{
              "active_count" => 0,
              "entries" => [
                %{
                  "entry_id" => ^new_s2_id,
                  "reason" => "stale_or_unverified_source",
                  "active_entry_id" => ^new_s2_id,
                  "state" => "ignored",
                  "disposition" => "stale_ignored"
                }
              ]
            }} =
             record("proj-1", [
               candidate(
                 "project_fact",
                 "Northwind status",
                 "Moved late",
                 "ref-move-0930",
                 t_0930,
                 supersedes_entry_id: other_id
               )
             ])

    assert row_state(other_id) == {"active", nil}

    assert {:ok, active_rows} =
             TriageProductRuntime.list_active_context("proj-1", knowledge_scopes: ["project"])

    assert Enum.map(active_rows, & &1.entry_id) |> Enum.sort() ==
             Enum.sort([new_s2_id, other_id])

    # Strictly newer (11:00) fact in S1 succeeds
    assert {:ok,
            %{
              "active_count" => 1,
              "entries" => [
                %{"entry_id" => reopened_id, "state" => "active", "disposition" => "created"}
              ]
            }} =
             record("proj-1", [
               candidate("project_fact", "Northwind status", "Reopened", "ref-1100", t_1100)
             ])

    assert row_state(reopened_id) == {"active", nil}

    # Legacy unwatermarked row in S3 superseded by 10:00 N2 in S4 still blocks 09:30 in S3
    {:ok, %{"entries" => [%{"entry_id" => legacy_s3_id}]}} =
      record("proj-1", [
        %{
          "kind" => "project_fact",
          "subject" => "Legacy slot",
          "value" => "Old",
          "confidence" => "explicit",
          "source_refs" => ["feishu://c1/oc_1/legacy-s3"]
        }
      ])

    {:ok, %{"entries" => [%{"entry_id" => s4_id, "disposition" => "superseded"}]}} =
      record("proj-1", [
        candidate("decision", "Modern slot", "Replaced", "ref-s4", t_1000,
          supersedes_entry_id: legacy_s3_id
        )
      ])

    assert {:ok,
            %{
              "active_count" => 0,
              "entries" => [
                %{
                  "entry_id" => ^s4_id,
                  "state" => "ignored",
                  "disposition" => "stale_ignored"
                }
              ]
            }} =
             record("proj-1", [
               candidate("project_fact", "Legacy slot", "Stale replay", "ref-s3-0930", t_0930)
             ])
  end

  test "concurrent cross-slot supersedes on opposite directions serialize without deadlock" do
    for i <- 1..3 do
      proj = "proj-conc-#{i}-#{SystemsRuntime.Proc.unique_integer([:positive])}"
      t0 = 1_760_000_000_000
      t1 = t0 + 10_000

      {:ok, %{"entries" => [%{"entry_id" => a1_id}]}} =
        record(proj, [candidate("project_fact", "Slot Alpha", "A1", "ref-a1-#{i}", t0)])

      {:ok, %{"entries" => [%{"entry_id" => b1_id}]}} =
        record(proj, [candidate("decision", "Slot Beta", "B1", "ref-b1-#{i}", t0)])

      parent = self()

      task1 =
        Task.async(fn ->
          send(parent, {:ready, :t1})

          receive do
            :go ->
              record(proj, [
                candidate("project_fact", "Slot Alpha", "A2", "ref-a2-#{i}", t1,
                  supersedes_entry_id: b1_id
                )
              ])
          end
        end)

      task2 =
        Task.async(fn ->
          send(parent, {:ready, :t2})

          receive do
            :go ->
              record(proj, [
                candidate("decision", "Slot Beta", "B2", "ref-b2-#{i}", t1,
                  supersedes_entry_id: a1_id
                )
              ])
          end
        end)

      receive do
        {:ready, :t1} -> :ok
      end

      receive do
        {:ready, :t2} -> :ok
      end

      send(task1.pid, :go)
      send(task2.pid, :go)

      results = [Task.await(task1, :infinity), Task.await(task2, :infinity)]

      assert Enum.all?(results, &match?({:ok, %{"entries" => [_]}}, &1)),
             "expected clean serialization without deadlock, got: #{inspect(results)}"

      dispositions = Enum.map(results, fn {:ok, %{"entries" => [e]}} -> e["disposition"] end)
      assert Enum.sort(dispositions) == ["stale_ignored", "superseded"]

      assert {:ok, active_rows} =
               TriageProductRuntime.list_active_context(proj, knowledge_scopes: ["project"])

      assert length(active_rows) == 1
    end
  end

  defp record(project_id, candidates) do
    batch_id = "wk-sup-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    TriageProductRuntime.record_group_triage_context(project_id, "agent-1", batch_id, candidates)
  end

  defp candidate(kind, subject, value, ref_suffix, ts_ms, opts \\ []) do
    ref = "feishu://c1/oc_1/#{ref_suffix}"
    iso = ts_ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()

    base = %{
      "kind" => kind,
      "subject" => subject,
      "value" => value,
      "confidence" => "explicit",
      "source_refs" => [ref],
      "source_attribution" => [
        %{
          "source_ref" => ref,
          "actor_id" => "router:agt1",
          "message_ts" => iso,
          "ts_verified" => true
        }
      ]
    }

    case Keyword.get(opts, :supersedes_entry_id) do
      nil -> base
      id -> Map.put(base, "supersedes_entry_id", id)
    end
  end

  defp row_state(entry_id) do
    %{rows: [[state, superseded_by]]} =
      Repo.query!(
        "SELECT state, superseded_by FROM triage_context_entries WHERE entry_id = $1",
        [entry_id]
      )

    {state, superseded_by}
  end

  defp insert_raw_active!(project_id, kind, scope, subject, value) do
    entry_id = "raw-#{kind}-#{scope}-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    next_check_at = if kind == "follow_up", do: ~U[2026-12-20 00:00:00Z], else: nil

    Repo.query!(
      """
      INSERT INTO triage_context_entries
        (entry_id, project_id, agent_id, kind, subject_key, value_key, evidence_key, state, payload, next_check_at, inserted_at, updated_at)
      VALUES ($1, $2, 'agent-1', $3, $4, $5, $6, 'active', $7, $8, now(), now())
      """,
      [
        entry_id,
        project_id,
        kind,
        Crypto.hex(entry_id <> "-s"),
        Crypto.hex(entry_id <> "-v"),
        Crypto.hex(entry_id <> "-e"),
        %{
          "schema" => "comma.triage-context-entry.v1",
          "entry_id" => entry_id,
          "kind" => kind,
          "subject" => subject,
          "value" => value,
          "confidence" => "explicit",
          "knowledge_scope" => scope,
          "source_refs" => ["feishu://c1/oc_1/#{entry_id}"]
        },
        next_check_at
      ]
    )

    entry_id
  end
end
