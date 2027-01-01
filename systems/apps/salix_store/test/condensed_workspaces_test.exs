defmodule SalixStore.CondensedWorkspacesTest do
  use SystemsClock.Case, async: false

  alias SalixStore.{CondensedWorkspaces, StandingMemoryPolicy}

  @agent %{"kind" => "agent", "agent_id" => "a", "session_id" => "s"}
  @owner %{"kind" => "user", "user_id" => "usr_lin"}
  @consolidator %{"kind" => "consolidator", "agent_id" => "agt_router", "session_id" => "ses1_1"}

  setup do
    group_id = SalixStore.Ids.new_tenant_id() |> SalixStore.Ids.new_group_id()
    agent_id = SalixStore.Ids.new_agent_id(group_id)
    {:ok, group_id: group_id, agent_id: agent_id}
  end

  test "a batch applies atomically; an unknown id changes nothing and returns the list", %{
    group_id: group_id
  } do
    assert {:ok, %{revision: 0, statements: []}} = CondensedWorkspaces.get(group_id)

    assert {:ok, %{revision: 1, statements: [%{"id" => "s1"}, %{"id" => "s2"}]}, []} =
             CondensedWorkspaces.apply_operations(
               group_id,
               [
                 %{"op" => "add", "text" => "Launch is Friday."},
                 %{"op" => "add", "text" => "Ana owns\nthe release."}
               ],
               @agent
             )

    assert {:ok, workspace, []} =
             CondensedWorkspaces.apply_operations(
               group_id,
               [
                 %{"op" => "replace", "id" => "s1", "text" => "Launch is Monday."},
                 %{"op" => "remove", "id" => "s2"},
                 %{"op" => "add", "text" => "Docs are frozen."}
               ],
               @agent
             )

    assert workspace.revision == 2

    assert CondensedWorkspaces.render(workspace.statements) ==
             "- [s1] Launch is Monday.\n- [s3] Docs are frozen."

    assert {:error, {:conflict, ["s2"], %{revision: 2}}} =
             CondensedWorkspaces.apply_operations(
               group_id,
               [
                 %{"op" => "add", "text" => "Not applied."},
                 %{"op" => "replace", "id" => "s2", "text" => "Gone."}
               ],
               @agent
             )

    assert {:ok, %{revision: 2, statements: [_, _]}} = CondensedWorkspaces.get(group_id)
  end

  describe "StandingMemory partition & rolling-upgrade single-row safety" do
    test "standing_memories are strictly isolated from Group get/1 and preserved across Group writes",
         %{group_id: group_id, agent_id: agent_id} do
      assert {:ok, sm, []} =
               CondensedWorkspaces.apply_standing_operations(
                 group_id,
                 agent_id,
                 [
                   %{
                     "op" => "add",
                     "kind" => "routing_hint",
                     "text" => "lin (lin@example.com): prefer Slack DM"
                   }
                 ],
                 @owner
               )

      assert sm.revision == 1
      assert sm.policy_epoch == 0
      assert [%{"id" => "s1", "origin" => "owner", "pinned" => true}] = sm.statements

      # Group shared get/1 must never expose standing_memories.
      assert {:ok, group_cw} = CondensedWorkspaces.get(group_id)
      assert group_cw.statements == []
      refute Map.has_key?(group_cw, :standing_memories)

      # Group write preserves standing_memories.
      assert {:ok, %{revision: 1}, []} =
               CondensedWorkspaces.apply_operations(
                 group_id,
                 [%{"op" => "add", "text" => "Group shared note."}],
                 @agent
               )

      assert {:ok, %{revision: 1, statements: [%{"id" => "s1"}]}} =
               CondensedWorkspaces.get_standing_memory(group_id, agent_id)
    end

    test "G4 gate rejects credentials while allowing identifiers and human-readable hints",
         %{group_id: group_id, agent_id: agent_id} do
      rejected = [
        "Slack bot token xoxb-123456-abcdef",
        "OpenAI key sk-proj-1234567890abcdef",
        "OpenAI short key sk-abc123456789",
        "GitHub token ghp_1234567890abcdef",
        "Header Bearer abcdef1234567890",
        "-----BEGIN RSA PRIVATE KEY-----",
        "Use api_key=supersecret1234",
        "Use access_token=abcd1234efgh5678",
        "Header auth_token: zzzz9999yyyy",
        "OAuth refresh_token=rrrr8888ssss",
        "Bot bot_token=bbbb7777cccc"
      ]

      for bad <- rejected do
        assert {:error, {:g4_rejected, _}} =
                 CondensedWorkspaces.apply_standing_operations(
                   group_id,
                   agent_id,
                   [%{"op" => "add", "text" => bad}],
                   @owner
                 ),
               "expected G4 to reject: #{bad}"
      end

      allowed = [
        "lin (lin@example.com): prefer Slack #feedback for updates",
        "Channel C01LINEXMPL",
        "Feishu open id ou_1234567890abcdef",
        "Feishu chat oc_1234567890abcdef",
        "Send to chat_id=987654321",
        "Prefer Bearer authentication for internal APIs",
        "Use token: false for local dev"
      ]

      assert {:ok, sm, []} =
               CondensedWorkspaces.apply_standing_operations(
                 group_id,
                 agent_id,
                 Enum.map(allowed, &%{"op" => "add", "kind" => "routing_hint", "text" => &1}),
                 @owner
               )

      assert length(sm.statements) == length(allowed)
    end

    test "4 KiB hard limit + 512 B reserved correction budget prevents pinned preferences from starving corrections",
         %{group_id: group_id, agent_id: agent_id} do
      # Each line "- [sN] " (7-8 B) + 340 B text + "\n" = ~349 B.
      # 10 pinned preferences = ~3490 B (<= 3584 B non-correction limit).
      ten_prefs =
        for i <- 1..10 do
          prefix = "pref-#{i}-"

          %{
            "op" => "add",
            "kind" => "preference",
            "text" => prefix <> String.duplicate("a", 340 - byte_size(prefix))
          }
        end

      assert {:ok, sm, []} =
               CondensedWorkspaces.apply_standing_operations(
                 group_id,
                 agent_id,
                 ten_prefs,
                 @owner
               )

      assert StandingMemoryPolicy.rendered_bytes(sm.statements) <=
               StandingMemoryPolicy.non_correction_limit_bytes()

      # An 11th pinned preference exceeds the 3,584 B non-correction cap and is rejected.
      assert {:error, {:overflow, _bytes, 3584, current}} =
               CondensedWorkspaces.apply_standing_operations(
                 group_id,
                 agent_id,
                 [
                   %{
                     "op" => "add",
                     "kind" => "preference",
                     "text" => "pref-11-" <> String.duplicate("b", 200)
                   }
                 ],
                 @owner
               )

      assert length(current.statements) == 10

      # A new correction STILL fits inside the 512 B reserved correction budget!
      assert {:ok, sm_with_corr, []} =
               CondensedWorkspaces.apply_standing_operations(
                 group_id,
                 agent_id,
                 [
                   %{
                     "op" => "add",
                     "kind" => "correction",
                     "text" =>
                       "Correction: message lin (lin@example.com) on Feishu instead of Slack."
                   }
                 ],
                 @owner
               )

      assert length(sm_with_corr.statements) == 11

      assert StandingMemoryPolicy.rendered_bytes(sm_with_corr.statements) <=
               StandingMemoryPolicy.hard_limit_bytes()
    end

    test "auto decision eviction preserves personal preferences within the 1 KiB preference floor",
         %{group_id: group_id, agent_id: agent_id} do
      seed_live_session!(agent_id, "ses1_pref_floor")

      assert {:ok, _sm, []} =
               CondensedWorkspaces.consolidate_standing_memory(
                 group_id,
                 agent_id,
                 "ses1_pref_floor",
                 %{
                   operations: [
                     %{
                       "op" => "add",
                       "kind" => "preference",
                       "text" =>
                         "User follows FGO and prefers Shanghai weekend exhibition alerts."
                     }
                   ],
                   expected_revision: 0,
                   expected_scanned_seq: 0,
                   expected_policy_epoch: 0,
                   scanned_through_seq: 1
                 },
                 @consolidator
               )

      # Flood 20 auto work decisions across 4 consolidation waves (~320 B each > 3,584 B cap);
      # auto preference stays protected inside the 1 KiB preference floor while older decisions evict.
      {sm_after, all_evicted} =
        Enum.reduce(1..4, {nil, []}, fn wave, {_sm, acc_evicted} ->
          ops =
            for i <- 1..5 do
              prefix = "work-decision-#{wave}-#{i}-"

              %{
                "op" => "add",
                "kind" => "decision",
                "text" => prefix <> String.duplicate("w", 300 - byte_size(prefix))
              }
            end

          assert {:ok, sm, evicted} =
                   CondensedWorkspaces.consolidate_standing_memory(
                     group_id,
                     agent_id,
                     "ses1_pref_floor",
                     %{
                       operations: ops,
                       expected_revision: wave,
                       expected_scanned_seq: wave,
                       expected_policy_epoch: 0,
                       scanned_through_seq: wave + 1
                     },
                     @consolidator
                   )

          {sm, acc_evicted ++ evicted}
        end)

      assert all_evicted != []

      assert Enum.any?(sm_after.statements, fn stmt ->
               stmt["kind"] == "preference" and stmt["text"] =~ "FGO"
             end)
    end

    defp seed_live_session!(agent_id, session_id) do
      group_id = SalixStore.Ids.group_id_from_agent!(agent_id)
      tenant_id = SalixStore.Ids.tenant_id_from_group!(group_id)
      empty_bin = :erlang.term_to_binary(%{}, [:deterministic, {:minor_version, 2}])
      ctx_payload = :erlang.term_to_binary(%{clear_seq: 0}, [:deterministic, {:minor_version, 2}])

      Ecto.Adapters.SQL.query!(
        SalixStore.Repo,
        """
        INSERT INTO salix_agents
          (agent_id, tenant_id, group_id, role, config_revision, config_payload, owner_epoch, root_revision, root_payload)
        VALUES ($1, $2, $3, 'router', 1, $4, 1, 1, $4)
        ON CONFLICT (agent_id) DO NOTHING
        """,
        [agent_id, tenant_id, group_id, empty_bin]
      )

      Ecto.Adapters.SQL.query!(
        SalixStore.Repo,
        """
        INSERT INTO salix_sessions (agent_id, session_id, birth_kind, revision, last_seq, compacted_seq)
        VALUES ($1, $2, 'internal', 1, 20, 0)
        ON CONFLICT (agent_id, session_id) DO NOTHING
        """,
        [agent_id, session_id]
      )

      Ecto.Adapters.SQL.query!(
        SalixStore.Repo,
        """
        INSERT INTO salix_session_contexts (agent_id, session_id, context_revision, payload)
        VALUES ($1, $2, 1, $3)
        ON CONFLICT (agent_id, session_id, context_revision) DO UPDATE SET payload = EXCLUDED.payload
        """,
        [agent_id, session_id, ctx_payload]
      )

      Ecto.Adapters.SQL.query!(
        SalixStore.Repo,
        "UPDATE salix_sessions SET context_revision = 1 WHERE agent_id = $1 AND session_id = $2",
        [agent_id, session_id]
      )
    end

    test "auto consolidation cannot modify/delete owner or pinned statements, and CAS detects conflicts",
         %{group_id: group_id, agent_id: agent_id} do
      seed_live_session!(agent_id, "ses1_1")

      assert {:ok, sm1, []} =
               CondensedWorkspaces.apply_standing_operations(
                 group_id,
                 agent_id,
                 [
                   %{
                     "op" => "add",
                     "kind" => "preference",
                     "text" => "Write weekly reports in English."
                   }
                 ],
                 @owner
               )

      # Auto consolidator attempting to remove owner statement fails cleanly.
      assert {:error, {:protected_statement, ["s1"], _}} =
               CondensedWorkspaces.consolidate_standing_memory(
                 group_id,
                 agent_id,
                 "ses1_1",
                 %{
                   operations: [%{"op" => "remove", "id" => "s1"}],
                   expected_revision: sm1.revision,
                   expected_scanned_seq: 0,
                   expected_policy_epoch: 0,
                   scanned_through_seq: 10
                 },
                 @consolidator
               )

      # Valid CAS consolidation succeeds and advances revision + cursor atomically.
      assert {:ok, sm2, []} =
               CondensedWorkspaces.consolidate_standing_memory(
                 group_id,
                 agent_id,
                 "ses1_1",
                 %{
                   operations: [
                     %{
                       "op" => "add",
                       "kind" => "routing_hint",
                       "text" => "lin (lin@example.com): prefer Slack DM",
                       "source_session_id" => "ses1_1",
                       "source_seq_range" => [1, 10]
                     }
                   ],
                   expected_revision: sm1.revision,
                   expected_scanned_seq: 0,
                   expected_policy_epoch: 0,
                   scanned_through_seq: 10
                 },
                 @consolidator
               )

      assert sm2.revision == sm1.revision + 1
      assert sm2.cursors["ses1_1"]["scanned_through_seq"] == 10

      # Stale expected_revision or expected_scanned_seq fails with :cas_conflict.
      assert {:error, :cas_conflict} =
               CondensedWorkspaces.consolidate_standing_memory(
                 group_id,
                 agent_id,
                 "ses1_1",
                 %{
                   operations: [],
                   expected_revision: sm1.revision,
                   expected_scanned_seq: 0,
                   expected_policy_epoch: 0,
                   scanned_through_seq: 15
                 },
                 @consolidator
               )

      # purge_group_standing_memories clears statements, preserves cursors & toggle, and increments policy_epoch.
      assert {:ok, false} = CondensedWorkspaces.set_standing_memory_enabled(group_id, false)
      assert {:ok, 2} = CondensedWorkspaces.purge_group_standing_memories(group_id)

      assert {:ok,
              %{
                policy_epoch: 2,
                statements: [],
                workspace_enabled?: false,
                cursors: %{"ses1_1" => %{"scanned_through_seq" => 20, "cutoff_seq" => 20}}
              }} = CondensedWorkspaces.get_standing_memory(group_id, agent_id)

      # While disabled, consolidate_standing_memory returns :standing_memory_disabled;
      # once re-enabled, stale policy_epoch 0 still fails with :cas_conflict.
      assert {:error, :standing_memory_disabled} =
               CondensedWorkspaces.consolidate_standing_memory(
                 group_id,
                 agent_id,
                 "ses1_1",
                 %{
                   operations: [],
                   expected_revision: 0,
                   expected_scanned_seq: 0,
                   expected_policy_epoch: 0,
                   scanned_through_seq: 20
                 },
                 @consolidator
               )

      assert {:ok, true} = CondensedWorkspaces.set_standing_memory_enabled(group_id, true)

      assert {:error, :cas_conflict} =
               CondensedWorkspaces.consolidate_standing_memory(
                 group_id,
                 agent_id,
                 "ses1_1",
                 %{
                   operations: [],
                   expected_revision: 0,
                   expected_scanned_seq: 0,
                   expected_policy_epoch: 0,
                   scanned_through_seq: 20
                 },
                 @consolidator
               )
    end

    test "enforces uppercase email G4, decision TTL, owner replace promotion, content_revision, and idempotent purge",
         %{group_id: group_id, agent_id: agent_id} do
      seed_live_session!(agent_id, "ses1_1")
      # Uppercase emails, names, and dates pass G4.
      assert {:ok, _} =
               StandingMemoryPolicy.validate_text(
                 "Contact CHRISTINE2@example.com or DAVID2026@example.com on 2026-12-16"
               )

      # DateTime.compare handles fractional second differences at same second.
      assert StandingMemoryPolicy.expired?(
               %{"expires_at" => "2026-12-15T10:00:00Z"},
               "2026-12-15T10:00:00.500000Z"
             )

      refute StandingMemoryPolicy.expired?(
               %{"expires_at" => "2026-12-15T10:00:00.500000Z"},
               "2026-12-15T10:00:00Z"
             )

      # Auto decision gets a deterministic 30-day default TTL.
      assert {:ok, sm_auto, []} =
               CondensedWorkspaces.consolidate_standing_memory(
                 group_id,
                 agent_id,
                 "ses1_1",
                 %{
                   operations: [
                     %{
                       "op" => "add",
                       "kind" => "decision",
                       "text" => "Use weekly release cadence for Q1."
                     }
                   ],
                   expected_revision: 0,
                   expected_scanned_seq: 0,
                   expected_policy_epoch: 0,
                   scanned_through_seq: 5
                 },
                 @consolidator
               )

      assert [%{"id" => "s1", "origin" => "auto", "pinned" => false, "expires_at" => exp}] =
               sm_auto.statements

      assert is_binary(exp)
      assert sm_auto.content_revision == 1

      # Cursor-only empty consolidation bumps CAS revision but NOT content_revision.
      assert {:ok, sm_cursor_only, []} =
               CondensedWorkspaces.consolidate_standing_memory(
                 group_id,
                 agent_id,
                 "ses1_1",
                 %{
                   operations: [],
                   expected_revision: sm_auto.revision,
                   expected_scanned_seq: 5,
                   expected_policy_epoch: 0,
                   scanned_through_seq: 12
                 },
                 @consolidator
               )

      assert sm_cursor_only.revision == sm_auto.revision + 1
      assert sm_cursor_only.content_revision == sm_auto.content_revision

      # Owner replace promotes auto statement to owner + pinned and clears auto TTL.
      assert {:ok, sm_promoted, []} =
               CondensedWorkspaces.apply_standing_operations(
                 group_id,
                 agent_id,
                 [%{"op" => "replace", "id" => "s1", "text" => "Use bi-weekly release cadence."}],
                 @owner
               )

      assert [%{"id" => "s1", "origin" => "owner", "pinned" => true, "expires_at" => nil}] =
               sm_promoted.statements

      # Idempotent binding_version purge: purge v2 wipes, reactivate & write, stale v1/v2 replay does NOT wipe!
      assert {:ok, 1} =
               CondensedWorkspaces.purge_group_standing_memories(group_id, binding_version: 2)

      assert {:ok, sm_v3, []} =
               CondensedWorkspaces.apply_standing_operations(
                 group_id,
                 agent_id,
                 [%{"op" => "add", "text" => "Post-reactivation owner rule."}],
                 @owner,
                 expected_binding_version: 3
               )

      assert length(sm_v3.statements) == 1

      # Stale v1 and repeated v2 purges are no-ops.
      assert {:ok, 1} =
               CondensedWorkspaces.purge_group_standing_memories(group_id, binding_version: 1)

      assert {:ok, 1} =
               CondensedWorkspaces.purge_group_standing_memories(group_id, binding_version: 2)

      assert {:ok, %{statements: [%{"text" => "Post-reactivation owner rule."}]}} =
               CondensedWorkspaces.get_standing_memory(group_id, agent_id)

      # P1-4: missing session and missing context fail closed without advancing cursor.
      assert {:error, :session_missing} =
               CondensedWorkspaces.consolidate_standing_memory(
                 group_id,
                 agent_id,
                 "ses1_nonexistent",
                 %{
                   operations: [],
                   expected_revision: sm_v3.revision,
                   expected_scanned_seq: 0,
                   expected_policy_epoch: sm_v3.policy_epoch,
                   scanned_through_seq: 5
                 },
                 @consolidator
               )

      Ecto.Adapters.SQL.query!(
        SalixStore.Repo,
        "UPDATE salix_sessions SET context_revision = NULL WHERE agent_id = $1 AND session_id = $2",
        [agent_id, "ses1_1"]
      )

      assert {:error, :context_missing} =
               CondensedWorkspaces.consolidate_standing_memory(
                 group_id,
                 agent_id,
                 "ses1_1",
                 %{
                   operations: [],
                   expected_revision: sm_v3.revision,
                   expected_scanned_seq: 20,
                   expected_policy_epoch: sm_v3.policy_epoch,
                   scanned_through_seq: 25
                 },
                 @consolidator
               )
    end

    test "P1-1: list_pending_consolidations paginates stably across 65 sessions in one group and >256 groups" do
      # Seed 65 pending sessions in a single group (lexicographically first).
      first_gid = "grp_000_many_sessions_#{SystemsRuntime.Proc.unique_integer([:positive])}"
      first_aid = "agt_000_#{SystemsRuntime.Proc.unique_integer([:positive])}"

      cursors_65 =
        Map.new(1..65, fn i ->
          sid = "ses_#{String.pad_leading(Integer.to_string(i), 3, "0")}"
          {sid, %{"scanned_through_seq" => 0, "cutoff_seq" => 0, "pending_target_seq" => i}}
        end)

      now = SystemsClock.timestamp(:utc_datetime_usec)

      SalixStore.Repo.insert!(%CondensedWorkspaces.Row{
        group_id: first_gid,
        revision: 0,
        value: %{"statements" => [], "next_id" => 1},
        updated_by: %{"kind" => "system"},
        updated_at: now,
        policy_epoch: 0,
        standing_memories: %{
          first_aid => %{"revision" => 0, "statements" => [], "cursors" => cursors_65}
        }
      })

      # Seed 260 non-pending groups in between, then one tail group with a pending session.
      tag = SystemsRuntime.Proc.unique_integer([:positive])

      filler_rows =
        for i <- 1..260 do
          gid = "grp_100_#{tag}_#{String.pad_leading(Integer.to_string(i), 4, "0")}"

          %{
            group_id: gid,
            revision: 0,
            value: %{"statements" => [], "next_id" => 1},
            updated_by: %{"kind" => "system"},
            updated_at: now,
            policy_epoch: 0,
            standing_memories: %{"__settings__" => %{"enabled" => true}}
          }
        end

      SalixStore.Repo.insert_all(CondensedWorkspaces.Row, filler_rows)

      tail_gid = "grp_999_tail_#{tag}"
      tail_aid = "agt_999_#{tag}"

      SalixStore.Repo.insert!(%CondensedWorkspaces.Row{
        group_id: tail_gid,
        revision: 0,
        value: %{"statements" => [], "next_id" => 1},
        updated_by: %{"kind" => "system"},
        updated_at: now,
        policy_epoch: 0,
        standing_memories: %{
          tail_aid => %{
            "revision" => 0,
            "statements" => [],
            "cursors" => %{
              "ses_tail" => %{
                "scanned_through_seq" => 0,
                "cutoff_seq" => 0,
                "pending_target_seq" => 9
              }
            }
          }
        }
      })

      # Drain all pages with default limit 64 using stable cursor pagination.
      all_entries =
        Stream.unfold({:start, nil}, fn
          :done ->
            nil

          {_, cursor} ->
            {:ok, batch, next_cursor} =
              CondensedWorkspaces.list_pending_consolidations(cursor, 64)

            next_state = if is_nil(next_cursor), do: :done, else: {:cont, next_cursor}
            {batch, next_state}
        end)
        |> Enum.concat()

      first_group_sids =
        all_entries
        |> Enum.filter(&(&1.group_id == first_gid))
        |> Enum.map(& &1.session_id)
        |> Enum.uniq()

      assert length(first_group_sids) == 65
      assert "ses_065" in first_group_sids
      assert Enum.any?(all_entries, &(&1.group_id == tail_gid and &1.session_id == "ses_tail"))
    end

    test "R6 P1-1 & P1-2: missing row is unpurged for integer binding_version and row lock rejects revoked binding writes",
         %{group_id: group_id, agent_id: agent_id} do
      seed_live_session!(agent_id, "ses1_r6")

      # Missing row for an integer binding_version MUST return {:ok, false} (not {:ok, true}).
      assert {:ok, false} = CondensedWorkspaces.standing_memory_purged_for_version?(group_id, 1)

      # Purging binding_version 1 creates the row with purged_binding_version=1 and session cutoff_seq=20.
      assert {:ok, 1} =
               CondensedWorkspaces.purge_group_standing_memories(group_id,
                 binding_version: 1,
                 agent_ids: [agent_id]
               )

      assert {:ok, true} = CondensedWorkspaces.standing_memory_purged_for_version?(group_id, 1)

      assert {:ok, %{policy_epoch: 1, cursors: %{"ses1_r6" => %{"cutoff_seq" => 20}}}} =
               CondensedWorkspaces.get_standing_memory(group_id, agent_id)

      # In-flight writes carrying expected_binding_version <= purged_binding_version are rejected under row lock!
      assert {:error, :workspace_binding_revoked} =
               CondensedWorkspaces.apply_standing_operations(
                 group_id,
                 agent_id,
                 [%{"op" => "add", "text" => "lin@example.com: revoked v1 owner write"}],
                 @owner,
                 expected_binding_version: 1
               )

      assert {:error, :workspace_binding_revoked} =
               CondensedWorkspaces.consolidate_standing_memory(
                 group_id,
                 agent_id,
                 "ses1_r6",
                 %{
                   operations: [
                     %{
                       "op" => "add",
                       "kind" => "preference",
                       "text" => "lin@example.com: revoked v1 auto write",
                       "source_session_id" => "ses1_r6",
                       "source_seq_range" => [1, 1]
                     }
                   ],
                   expected_revision: 1,
                   expected_scanned_seq: 20,
                   expected_cutoff_seq: 20,
                   expected_policy_epoch: 1,
                   expected_binding_version: 1,
                   scanned_through_seq: 20
                 },
                 @consolidator
               )

      # Newer binding_version 2 write succeeds.
      assert {:ok, %{statements: [%{"text" => "lin@example.com: active v2 write"}]}, []} =
               CondensedWorkspaces.apply_standing_operations(
                 group_id,
                 agent_id,
                 [%{"op" => "add", "text" => "lin@example.com: active v2 write"}],
                 @owner,
                 expected_binding_version: 2
               )

      # Stale purge for binding_version 0 (prev_purged_v > 0) is a no-op and never wipes v2 statements.
      assert {:ok, 1} =
               CondensedWorkspaces.purge_group_standing_memories(group_id, binding_version: 0)

      assert {:ok, %{statements: [%{"text" => "lin@example.com: active v2 write"}]}} =
               CondensedWorkspaces.get_standing_memory(group_id, agent_id)

      # R7 P1-1: 2 -> 3 -> 4 interleaving: purged_v=2, active_v=4, late purge(3) MUST no-op!
      assert {:ok, 2} =
               CondensedWorkspaces.purge_group_standing_memories(group_id, binding_version: 2)

      assert {:ok, %{policy_epoch: 2, statements: [%{"text" => "lin@example.com: v4 note"}]}, []} =
               CondensedWorkspaces.apply_standing_operations(
                 group_id,
                 agent_id,
                 [%{"op" => "add", "text" => "lin@example.com: v4 note"}],
                 @owner,
                 expected_binding_version: 4
               )

      assert {:ok, pre_late_purge} = CondensedWorkspaces.get_standing_memory(group_id, agent_id)

      assert {:ok, 2} =
               CondensedWorkspaces.purge_group_standing_memories(group_id, binding_version: 3)

      assert {:ok, post_late_purge} = CondensedWorkspaces.get_standing_memory(group_id, agent_id)
      assert post_late_purge.policy_epoch == pre_late_purge.policy_epoch
      assert post_late_purge.statements == pre_late_purge.statements
      assert post_late_purge.cursors == pre_late_purge.cursors

      # R7 P0: personal workspace default expected_binding_version: 0 or nil never triggers revocation.
      personal_gid = SalixStore.Ids.new_group_id(SalixStore.Ids.new_tenant_id())
      personal_aid = SalixStore.Ids.new_agent_id(personal_gid)
      seed_live_session!(personal_aid, "ses1_personal_v0")

      assert {:ok, %{statements: [%{"text" => "lin@example.com: personal v0 owner"}]}, []} =
               CondensedWorkspaces.apply_standing_operations(
                 personal_gid,
                 personal_aid,
                 [%{"op" => "add", "text" => "lin@example.com: personal v0 owner"}],
                 @owner,
                 expected_binding_version: 0
               )

      assert {:ok, %{cursors: %{"ses1_personal_v0" => %{"scanned_through_seq" => 5}}}, []} =
               CondensedWorkspaces.consolidate_standing_memory(
                 personal_gid,
                 personal_aid,
                 "ses1_personal_v0",
                 %{
                   operations: [],
                   expected_revision: 1,
                   expected_scanned_seq: 0,
                   expected_cutoff_seq: 0,
                   expected_policy_epoch: 0,
                   expected_binding_version: 0,
                   scanned_through_seq: 5
                 },
                 @consolidator
               )
    end

    test "PR7 Pillar 1: set_standing_memory_enabled fences in-flight CAS, blocks disabled writes, and skips disabled-period history on re-enable without touching cutoff_seq or existing statements" do
      group_id = SalixStore.Ids.new_group_id(SalixStore.Ids.new_tenant_id())
      agent_id = SalixStore.Ids.new_agent_id(group_id)
      session_id = "ses1_pr7_toggle"
      seed_live_session!(agent_id, session_id)

      Ecto.Adapters.SQL.query!(
        SalixStore.Repo,
        "UPDATE salix_sessions SET last_seq = 5 WHERE agent_id = $1 AND session_id = $2",
        [agent_id, session_id]
      )

      # Seed an existing pre-disable statement and initial scan cursor.
      assert {:ok, sm0, []} =
               CondensedWorkspaces.apply_standing_operations(
                 group_id,
                 agent_id,
                 [
                   %{
                     "op" => "add",
                     "kind" => "preference",
                     "text" => "lin@example.com: pre-disable note"
                   }
                 ],
                 @owner
               )

      assert sm0.policy_epoch == 0
      assert sm0.content_revision == 1
      assert length(sm0.statements) == 1

      # Idempotent true -> true with no opts or only [now: dt] is a no-op (does not bump policy_epoch).
      assert {:ok, true} = CondensedWorkspaces.set_standing_memory_enabled(group_id, true)

      assert {:ok, true} =
               CondensedWorkspaces.set_standing_memory_enabled(group_id, true,
                 now: SystemsClock.timestamp(:utc_datetime_usec)
               )

      assert {:ok, %{policy_epoch: 0}} =
               CondensedWorkspaces.get_standing_memory(group_id, agent_id)

      # Disable: bumps policy_epoch and advances scanned_through_seq to live last_seq (5), leaving cutoff_seq at 0.
      assert {:ok, false} = CondensedWorkspaces.set_standing_memory_enabled(group_id, false)
      assert {:ok, sm_disabled} = CondensedWorkspaces.get_standing_memory(group_id, agent_id)
      assert sm_disabled.workspace_enabled? == false
      assert sm_disabled.policy_epoch == 1
      assert sm_disabled.content_revision == 1
      assert length(sm_disabled.statements) == 1
      assert sm_disabled.cursors[session_id]["scanned_through_seq"] == 5
      assert sm_disabled.cursors[session_id]["cutoff_seq"] == 0

      # While disabled, consolidate_standing_memory rolls back with :standing_memory_disabled under FOR UPDATE lock.
      assert {:error, :standing_memory_disabled} =
               CondensedWorkspaces.consolidate_standing_memory(
                 group_id,
                 agent_id,
                 session_id,
                 %{
                   operations: [
                     %{
                       "op" => "add",
                       "kind" => "preference",
                       "text" => "lin@example.com: stale mid-disable write",
                       "source_session_id" => session_id,
                       "source_seq_range" => [1, 5]
                     }
                   ],
                   expected_revision: sm0.revision,
                   expected_scanned_seq: 0,
                   expected_cutoff_seq: 0,
                   expected_policy_epoch: 0,
                   scanned_through_seq: 5
                 },
                 @consolidator
               )

      # While disabled, record_pending_target is a no-op (returns current pending without advancing).
      assert {:ok, 5} =
               CondensedWorkspaces.record_pending_target(group_id, agent_id, session_id, 12)

      assert {:ok, sm_still_disabled} =
               CondensedWorkspaces.get_standing_memory(group_id, agent_id)

      assert sm_still_disabled.cursors[session_id]["pending_target_seq"] == 5

      # Simulate messages written during the disabled period (last_seq advances from 5 to 12).
      Ecto.Adapters.SQL.query!(
        SalixStore.Repo,
        "UPDATE salix_sessions SET last_seq = 12 WHERE agent_id = $1 AND session_id = $2",
        [agent_id, session_id]
      )

      # Re-enable: bumps policy_epoch to 2 and advances scanned_through_seq to 12,
      # preserving cutoff_seq=0, content_revision=1, and pre-disable statements!
      assert {:ok, true} = CondensedWorkspaces.set_standing_memory_enabled(group_id, true)
      assert {:ok, sm_reenabled} = CondensedWorkspaces.get_standing_memory(group_id, agent_id)
      assert sm_reenabled.workspace_enabled? == true
      assert sm_reenabled.policy_epoch == 2
      assert sm_reenabled.content_revision == 1
      assert [%{"text" => "lin@example.com: pre-disable note"}] = sm_reenabled.statements
      assert sm_reenabled.cursors[session_id]["scanned_through_seq"] == 12
      assert sm_reenabled.cursors[session_id]["pending_target_seq"] == 12
      assert sm_reenabled.cursors[session_id]["cutoff_seq"] == 0

      # An old consolidator that started before disable (expected_policy_epoch: 0) fails with :cas_conflict
      # even after rapid disable -> re-enable!
      assert {:error, :cas_conflict} =
               CondensedWorkspaces.consolidate_standing_memory(
                 group_id,
                 agent_id,
                 session_id,
                 %{
                   operations: [
                     %{
                       "op" => "add",
                       "kind" => "preference",
                       "text" => "lin@example.com: stale pre-toggle write",
                       "source_session_id" => session_id,
                       "source_seq_range" => [1, 5]
                     }
                   ],
                   expected_revision: sm0.revision,
                   expected_scanned_seq: 0,
                   expected_cutoff_seq: 0,
                   expected_policy_epoch: 0,
                   scanned_through_seq: 5
                 },
                 @consolidator
               )

      # Queue watermark (next_queue_id) is captured on toggle and preserved across cursor writes,
      # and check_and_record_consolidator_run rejects disabled / stale policy_epoch without writing __rate__.
      Ecto.Adapters.SQL.query!(
        SalixStore.Repo,
        "UPDATE salix_sessions SET next_queue_id = 4, queue_ack_id = 1 WHERE agent_id = $1 AND session_id = $2",
        [agent_id, session_id]
      )

      assert {:ok, false} = CondensedWorkspaces.set_standing_memory_enabled(group_id, false)

      assert {:ok, %{cursors: %{^session_id => %{"scanned_through_queue_id" => 3}}}} =
               CondensedWorkspaces.get_standing_memory(group_id, agent_id)

      # Disabled -> check_and_record_consolidator_run fails closed with 0 __rate__ writes.
      assert {:error, :standing_memory_disabled} =
               CondensedWorkspaces.check_and_record_consolidator_run(group_id, 12, 60,
                 expected_policy_epoch: 3
               )

      assert {:ok, true} = CondensedWorkspaces.set_standing_memory_enabled(group_id, true)

      # Stale expected_policy_epoch -> :cas_conflict with 0 __rate__ writes.
      assert {:error, :cas_conflict} =
               CondensedWorkspaces.check_and_record_consolidator_run(group_id, 12, 60,
                 expected_policy_epoch: 0
               )

      # Verify __rate__ is still empty after both rejected checks.
      row = SalixStore.Repo.get!(CondensedWorkspaces.Row, group_id)
      assert Map.get(row.standing_memories || %{}, "__rate__", []) == []

      # Preserved across advance_standing_clear_floor and consolidate_standing_memory.
      assert {:ok, sm_after_clear} =
               CondensedWorkspaces.advance_standing_clear_floor(
                 group_id,
                 agent_id,
                 session_id,
                 13
               )

      assert sm_after_clear.cursors[session_id]["scanned_through_queue_id"] == 3
    end
  end
end
