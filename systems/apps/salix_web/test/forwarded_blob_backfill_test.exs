defmodule SalixWeb.ForwardedBlobBackfillTest do
  use SystemsClock.Case, async: false
  use SalixAgent.TestSupport.Settle, scope: ["Elixir.Salix"]

  alias Salix.Control.{Groups, TenantErasure, Tenants}
  alias SalixAgent.{AgentActor, AgentWorkspace}
  alias SalixStore.{Blob, CutoverMarkers, Keys, Repo, S3}
  alias SalixWeb.Migrations.ForwardedBlobBackfill

  setup do
    SalixAgent.TestSupport.stop_all_agents()
    prev_store = SystemsRuntime.get_env(:salix_store, :s3_backend)
    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)

    if SystemsRuntime.Proc.whereis(SalixStore.S3.Fake) do
      SalixStore.S3.Fake.reset()
    else
      start_supervised!(SalixStore.S3.Fake)
    end

    marker_name = TenantErasure.blob_backfill_marker()
    prev_marker = CutoverMarkers.get(marker_name)

    Repo.query!("DELETE FROM salix_cutover_markers WHERE name = $1", [marker_name])

    on_exit(fn ->
      SalixAgent.TestSupport.stop_all_agents()
      SystemsRuntime.put_env(:salix_store, :s3_backend, prev_store)

      if is_nil(prev_marker) do
        Repo.query!("DELETE FROM salix_cutover_markers WHERE name = $1", [marker_name])
      else
        CutoverMarkers.record(marker_name, prev_marker)
      end
    end)

    :ok
  end

  defp seed_agent!(tenant_id, group_id, opts \\ []) do
    {:ok, agent} =
      SalixAgent.Control.create(
        %{"group_id" => group_id, "name" => "Agent", "role" => "worker"},
        tenant_id
      )

    agent_id = agent["agent_id"]

    if Keyword.get(opts, :archived, false) do
      {:ok, _} = SalixAgent.Control.archive_any(agent_id, tenant_id)
    end

    agent_id
  end

  test "isolates all shared UUIDs across forwarded, moved, and archived Team paths while leaving Team-private blobs intact" do
    {:ok, personal_t} = Tenants.create(%{"name" => "Personal"})
    personal_tid = personal_t["tenant_id"]
    {:ok, personal_g} = Groups.create(%{"name" => "Personal Group"}, personal_tid)
    personal_gid = personal_g["group_id"]
    personal_agent = seed_agent!(personal_tid, personal_gid)

    {:ok, team_t} = Tenants.create(%{"name" => "Team"})
    team_tid = team_t["tenant_id"]
    {:ok, team_g} = Groups.create(%{"name" => "Team Group"}, team_tid)
    team_gid = team_g["group_id"]
    team_worker = seed_agent!(team_tid, team_gid)
    team_archived = seed_agent!(team_tid, team_gid, archived: true)

    # Personal uploads a blob; pre-#6764 forward linked it into Team, then a
    # Team agent copied/moved it outside `/task/.../uploads/f...` and into an archived worker.
    {:ok, shared_ref} = Blob.put(personal_agent, "shared-confidential-bytes")
    {:ok, team_private_ref} = Blob.put(team_worker, "team-only-bytes")

    shared_str_ref = %{
      "kind" => shared_ref.kind,
      "uuid" => shared_ref.uuid,
      "size" => shared_ref.size,
      "hash" => shared_ref.hash
    }

    private_str_ref = %{
      "kind" => team_private_ref.kind,
      "uuid" => team_private_ref.uuid,
      "size" => team_private_ref.size,
      "hash" => team_private_ref.hash
    }

    :ok =
      AgentWorkspace.prepare_seed(personal_agent, %{
        "/uploads/original.txt" => %{
          "ref" => shared_str_ref,
          "size" => shared_ref.size,
          "hash" => shared_ref.hash
        }
      })

    forwarded_path = "/task/cnv1_abc/uploads/f0123456789abcdef01234567-doc.txt"
    moved_path = "/notes/moved-copy.txt"
    archived_path = "/archive/copied.txt"
    private_path = "/team/private.txt"

    :ok =
      AgentWorkspace.prepare_seed(team_worker, %{
        forwarded_path => %{
          "ref" => shared_str_ref,
          "size" => shared_ref.size,
          "hash" => shared_ref.hash
        },
        moved_path => %{
          "ref" => shared_str_ref,
          "size" => shared_ref.size,
          "hash" => shared_ref.hash
        },
        private_path => %{
          "ref" => private_str_ref,
          "size" => team_private_ref.size,
          "hash" => team_private_ref.hash
        }
      })

    :ok =
      AgentWorkspace.prepare_seed(team_archived, %{
        archived_path => %{
          "ref" => shared_str_ref,
          "size" => shared_ref.size,
          "hash" => shared_ref.hash
        }
      })

    # 1. Dry-run reports exact UUID intersection and outside-forward-path count without mutating.
    assert {:ok, dry} =
             ForwardedBlobBackfill.run(
               team_group_ids: [team_gid],
               personal_group_ids: [personal_gid],
               dry_run: true,
               page_size: 1
             )

    assert dry.dry_run == true
    assert dry.team_agents_scanned == 2
    assert dry.personal_agents_scanned == 1
    assert dry.shared_blob_uuids == 1
    assert dry.shared_entries_total == 3
    assert dry.shared_entries_outside_forward_path == 2
    assert dry.marker_recorded == false
    refute TenantErasure.blob_backfill_complete?()

    # 2. Apply isolates all 3 Team entries into fresh UUIDs and marks cutover complete cleanly.
    assert {:ok, applied} =
             ForwardedBlobBackfill.run(
               team_group_ids: [team_gid],
               personal_group_ids: [personal_gid],
               dry_run: false,
               page_size: 1
             )

    assert applied.dry_run == false
    assert applied.isolated == 3
    assert applied.failed == 0
    assert applied.marker_recorded == true
    assert applied.marker_complete_cleanly == true
    assert TenantErasure.blob_backfill_complete?()

    # Team-private blob UUID stayed untouched.
    assert {:ok, %{"ref" => %{"uuid" => priv_uuid}}} =
             AgentWorkspace.entry(team_worker, private_path)

    assert priv_uuid == team_private_ref.uuid

    # Every isolated Team entry now owns a distinct UUID != personal shared_ref.uuid.
    for {aid, p} <- [
          {team_worker, forwarded_path},
          {team_worker, moved_path},
          {team_archived, archived_path}
        ] do
      assert {:ok, %{"ref" => %{"uuid" => new_uuid}}} = AgentWorkspace.entry(aid, p)
      assert new_uuid != shared_ref.uuid
    end

    # Deleting the personal blob leaves all 3 Team files readable with identical content.
    assert :ok = S3.delete(Keys.blob(shared_ref.uuid))
    assert {:ok, "shared-confidential-bytes"} = AgentWorkspace.read(team_worker, forwarded_path)
    assert {:ok, "shared-confidential-bytes"} = AgentWorkspace.read(team_worker, moved_path)
    assert {:ok, "shared-confidential-bytes"} = AgentWorkspace.read(team_archived, archived_path)
    assert {:ok, "team-only-bytes"} = AgentWorkspace.read(team_worker, private_path)
  end

  test "if_match_uuid CAS rejects stale commits and missing source blobs leave marker incomplete" do
    {:ok, personal_t} = Tenants.create(%{"name" => "Personal CAS"})
    personal_tid = personal_t["tenant_id"]
    {:ok, personal_g} = Groups.create(%{"name" => "Personal Group"}, personal_tid)
    personal_gid = personal_g["group_id"]
    personal_agent = seed_agent!(personal_tid, personal_gid)

    {:ok, team_t} = Tenants.create(%{"name" => "Team CAS"})
    team_tid = team_t["tenant_id"]
    {:ok, team_g} = Groups.create(%{"name" => "Team Group"}, team_tid)
    team_gid = team_g["group_id"]
    team_worker = seed_agent!(team_tid, team_gid)

    {:ok, v1_ref} = Blob.put(team_worker, "version-1")
    {:ok, v2_ref} = Blob.put(team_worker, "version-2-newer")

    v2_str_ref = %{
      "kind" => v2_ref.kind,
      "uuid" => v2_ref.uuid,
      "size" => v2_ref.size,
      "hash" => v2_ref.hash
    }

    :ok =
      AgentWorkspace.prepare_seed(team_worker, %{
        "/doc.txt" => %{"ref" => v2_str_ref, "size" => v2_ref.size, "hash" => v2_ref.hash}
      })

    # Stale CAS expecting v1_ref.uuid must be rejected so v2 is never overwritten.
    {:ok, stale_event} =
      AgentWorkspace.prepare_managed_write_stream(team_worker, "/doc.txt", ["version-1"])

    assert {:error, :uuid_mismatch} =
             AgentActor.commit_workspace_operation(
               team_worker,
               "cas-test-stale",
               %{"path" => "/doc.txt"},
               [Map.put(stale_event, "if_match_uuid", v1_ref.uuid)],
               storage_authorized: true
             )

    assert :ok = AgentWorkspace.discard_prepared_write(stale_event)
    assert {:ok, "version-2-newer"} = AgentWorkspace.read(team_worker, "/doc.txt")

    # Already-missing source blob is counted as `skipped_missing` (never deadlocks global erasure).
    {:ok, missing_ref} = Blob.put(personal_agent, "will-disappear")
    assert :ok = S3.delete(Keys.blob(missing_ref.uuid))

    missing_str_ref = %{
      "kind" => missing_ref.kind,
      "uuid" => missing_ref.uuid,
      "size" => missing_ref.size,
      "hash" => missing_ref.hash
    }

    :ok =
      AgentWorkspace.prepare_seed(personal_agent, %{
        "/lost.txt" => %{
          "ref" => missing_str_ref,
          "size" => missing_ref.size,
          "hash" => missing_ref.hash
        }
      })

    :ok =
      AgentWorkspace.prepare_seed(team_worker, %{
        "/lost.txt" => %{
          "ref" => missing_str_ref,
          "size" => missing_ref.size,
          "hash" => missing_ref.hash
        }
      })

    assert {:ok, missing_report} =
             ForwardedBlobBackfill.run(
               team_group_ids: [team_gid],
               personal_group_ids: [personal_gid],
               dry_run: false
             )

    assert missing_report.skipped_missing == 1
    assert missing_report.failed == 0
    assert missing_report.marker_complete_cleanly == true
    assert TenantErasure.blob_backfill_complete?()

    # Transient S3 storage failure during isolation sets failed == 1 and leaves marker incomplete.
    {:ok, failing_ref} = Blob.put(personal_agent, "transient-s3-failure")

    failing_str_ref = %{
      "kind" => failing_ref.kind,
      "uuid" => failing_ref.uuid,
      "size" => failing_ref.size,
      "hash" => failing_ref.hash
    }

    :ok =
      AgentWorkspace.prepare_seed(personal_agent, %{
        "/flaky.txt" => %{
          "ref" => failing_str_ref,
          "size" => failing_ref.size,
          "hash" => failing_ref.hash
        }
      })

    :ok =
      AgentWorkspace.prepare_seed(team_worker, %{
        "/flaky.txt" => %{
          "ref" => failing_str_ref,
          "size" => failing_ref.size,
          "hash" => failing_ref.hash
        }
      })

    SalixStore.S3.Fake.set_fault({:fail, 503, :head, Keys.blob(failing_ref.uuid)})

    assert {:ok, fail_report} =
             ForwardedBlobBackfill.run(
               team_group_ids: [team_gid],
               personal_group_ids: [personal_gid],
               dry_run: false
             )

    SalixStore.S3.Fake.set_fault(nil)

    assert fail_report.failed == 1
    assert fail_report.isolated == 0
    assert fail_report.marker_complete_cleanly == false
    refute TenantErasure.blob_backfill_complete?()

    assert %{
             "phase" => "incomplete",
             "failed" => 1
           } = CutoverMarkers.get(TenantErasure.blob_backfill_marker())

    assert {:ok, %{"ref" => %{"uuid" => current_uuid}}} =
             AgentWorkspace.entry(team_worker, "/flaky.txt")

    assert current_uuid == failing_ref.uuid
  end

  test "concurrent Team copy during apply keeps marker incomplete until a follow-up run verifies zero live shared blobs" do
    {:ok, personal_t} = Tenants.create(%{"name" => "Personal Race"})
    personal_tid = personal_t["tenant_id"]
    {:ok, personal_g} = Groups.create(%{"name" => "Personal Race Group"}, personal_tid)
    personal_gid = personal_g["group_id"]
    personal_agent = seed_agent!(personal_tid, personal_gid)

    {:ok, team_t} = Tenants.create(%{"name" => "Team Race"})
    team_tid = team_t["tenant_id"]
    {:ok, team_g} = Groups.create(%{"name" => "Team Race Group"}, team_tid)
    team_gid = team_g["group_id"]
    team_worker = seed_agent!(team_tid, team_gid)
    team_peer = seed_agent!(team_tid, team_gid)

    {:ok, shared_ref} = Blob.put(personal_agent, "race-shared-bytes")

    shared_str_ref = %{
      "kind" => shared_ref.kind,
      "uuid" => shared_ref.uuid,
      "size" => shared_ref.size,
      "hash" => shared_ref.hash
    }

    :ok =
      AgentWorkspace.prepare_seed(personal_agent, %{
        "/uploads/race.txt" => %{
          "ref" => shared_str_ref,
          "size" => shared_ref.size,
          "hash" => shared_ref.hash
        }
      })

    :ok =
      AgentWorkspace.prepare_seed(team_worker, %{
        "/initial.txt" => %{
          "ref" => shared_str_ref,
          "size" => shared_ref.size,
          "hash" => shared_ref.hash
        }
      })

    # Simulate a concurrent Team copy landing between isolation and post-apply verification.
    after_isolate = fn ->
      :ok =
        AgentWorkspace.prepare_seed(team_peer, %{
          "/late-copy.txt" => %{
            "ref" => shared_str_ref,
            "size" => shared_ref.size,
            "hash" => shared_ref.hash
          }
        })
    end

    assert {:ok, first_run} =
             ForwardedBlobBackfill.run(
               team_group_ids: [team_gid],
               personal_group_ids: [personal_gid],
               dry_run: false,
               after_isolate_fun: after_isolate
             )

    assert first_run.failed == 0
    assert first_run.isolated >= 1
    assert first_run.post_apply_verified == true
    assert first_run.post_apply_live_shared_blob_uuids == 1
    assert first_run.marker_complete_cleanly == false
    refute TenantErasure.blob_backfill_complete?()

    assert %{
             "phase" => "incomplete",
             "post_apply_verified" => true,
             "post_apply_live_shared_blob_uuids" => 1
           } = CutoverMarkers.get(TenantErasure.blob_backfill_marker())

    # Second run isolates the remaining late copy and verifies zero live shared blobs.
    assert {:ok, second_run} =
             ForwardedBlobBackfill.run(
               team_group_ids: [team_gid],
               personal_group_ids: [personal_gid],
               dry_run: false
             )

    assert second_run.failed == 0
    assert second_run.isolated == 1
    assert second_run.post_apply_verified == true
    assert second_run.post_apply_live_shared_blob_uuids == 0
    assert second_run.marker_complete_cleanly == true
    assert TenantErasure.blob_backfill_complete?()
  end

  test "post-apply verification S3 error fails closed and leaves cutover marker incomplete" do
    {:ok, personal_t} = Tenants.create(%{"name" => "Personal Verify Err"})
    personal_tid = personal_t["tenant_id"]
    {:ok, personal_g} = Groups.create(%{"name" => "Personal Verify Err Group"}, personal_tid)
    personal_gid = personal_g["group_id"]
    personal_agent = seed_agent!(personal_tid, personal_gid)

    {:ok, team_t} = Tenants.create(%{"name" => "Team Verify Err"})
    team_tid = team_t["tenant_id"]
    {:ok, team_g} = Groups.create(%{"name" => "Team Verify Err Group"}, team_tid)
    team_gid = team_g["group_id"]
    team_worker = seed_agent!(team_tid, team_gid)

    {:ok, shared_ref} = Blob.put(personal_agent, "verify-err-bytes")

    shared_str_ref = %{
      "kind" => shared_ref.kind,
      "uuid" => shared_ref.uuid,
      "size" => shared_ref.size,
      "hash" => shared_ref.hash
    }

    :ok =
      AgentWorkspace.prepare_seed(personal_agent, %{
        "/uploads/err.txt" => %{
          "ref" => shared_str_ref,
          "size" => shared_ref.size,
          "hash" => shared_ref.hash
        }
      })

    after_isolate = fn ->
      :ok =
        AgentWorkspace.prepare_seed(team_worker, %{
          "/late-err.txt" => %{
            "ref" => shared_str_ref,
            "size" => shared_ref.size,
            "hash" => shared_ref.hash
          }
        })

      SalixStore.S3.Fake.set_fault({:fail, 503, :head, Keys.blob(shared_ref.uuid)})
    end

    result =
      ForwardedBlobBackfill.run(
        team_group_ids: [team_gid],
        personal_group_ids: [personal_gid],
        dry_run: false,
        after_isolate_fun: after_isolate
      )

    SalixStore.S3.Fake.set_fault(nil)

    assert {:error, {:post_apply_verification_failed, {:post_apply_head_failed, _, _}}} = result
    refute TenantErasure.blob_backfill_complete?()

    assert %{
             "phase" => "incomplete",
             "post_apply_verified" => false,
             "error_code" => "post_apply_head_failed"
           } = CutoverMarkers.get(TenantErasure.blob_backfill_marker())
  end

  test "ambiguous_after commit settles as isolated and preserves new Team blob after personal deletion" do
    {:ok, personal_t} = Tenants.create(%{"name" => "Personal Ambiguous After"})
    personal_tid = personal_t["tenant_id"]
    {:ok, personal_g} = Groups.create(%{"name" => "Personal Amb G"}, personal_tid)
    personal_gid = personal_g["group_id"]
    personal_agent = seed_agent!(personal_tid, personal_gid)

    {:ok, team_t} = Tenants.create(%{"name" => "Team Ambiguous After"})
    team_tid = team_t["tenant_id"]
    {:ok, team_g} = Groups.create(%{"name" => "Team Amb G"}, team_tid)
    team_gid = team_g["group_id"]
    team_worker = seed_agent!(team_tid, team_gid)

    {:ok, shared_ref} = Blob.put(personal_agent, "ambiguous-after-bytes")

    shared_str_ref = %{
      "kind" => shared_ref.kind,
      "uuid" => shared_ref.uuid,
      "size" => shared_ref.size,
      "hash" => shared_ref.hash
    }

    :ok =
      AgentWorkspace.prepare_seed(personal_agent, %{
        "/p.txt" => %{
          "ref" => shared_str_ref,
          "size" => shared_ref.size,
          "hash" => shared_ref.hash
        }
      })

    :ok =
      AgentWorkspace.prepare_seed(team_worker, %{
        "/t.txt" => %{
          "ref" => shared_str_ref,
          "size" => shared_ref.size,
          "hash" => shared_ref.hash
        }
      })

    manifest_key = Keys.agent_workspace_state(team_worker)
    SalixStore.S3.Fake.set_fault({:ambiguous_after, :put, manifest_key})

    assert {:ok, report} =
             ForwardedBlobBackfill.run(
               team_group_ids: [team_gid],
               personal_group_ids: [personal_gid],
               dry_run: false
             )

    SalixStore.S3.Fake.set_fault(nil)

    assert report.isolated == 1
    assert report.failed == 0
    assert report.marker_complete_cleanly == true
    assert TenantErasure.blob_backfill_complete?()

    assert :ok = S3.delete(Keys.blob(shared_ref.uuid))
    assert {:ok, "ambiguous-after-bytes"} = AgentWorkspace.read(team_worker, "/t.txt")
  end

  test "apply_after_next_get commit fails closed without discarding the prepared Team blob" do
    {:ok, personal_t} = Tenants.create(%{"name" => "Personal Late Put"})
    personal_tid = personal_t["tenant_id"]
    {:ok, personal_g} = Groups.create(%{"name" => "Personal Late G"}, personal_tid)
    personal_gid = personal_g["group_id"]
    personal_agent = seed_agent!(personal_tid, personal_gid)

    {:ok, team_t} = Tenants.create(%{"name" => "Team Late Put"})
    team_tid = team_t["tenant_id"]
    {:ok, team_g} = Groups.create(%{"name" => "Team Late G"}, team_tid)
    team_gid = team_g["group_id"]
    team_worker = seed_agent!(team_tid, team_gid)

    {:ok, shared_ref} = Blob.put(personal_agent, "late-put-bytes")

    shared_str_ref = %{
      "kind" => shared_ref.kind,
      "uuid" => shared_ref.uuid,
      "size" => shared_ref.size,
      "hash" => shared_ref.hash
    }

    :ok =
      AgentWorkspace.prepare_seed(personal_agent, %{
        "/p.txt" => %{
          "ref" => shared_str_ref,
          "size" => shared_ref.size,
          "hash" => shared_ref.hash
        }
      })

    :ok =
      AgentWorkspace.prepare_seed(team_worker, %{
        "/t.txt" => %{
          "ref" => shared_str_ref,
          "size" => shared_ref.size,
          "hash" => shared_ref.hash
        }
      })

    manifest_key = Keys.agent_workspace_state(team_worker)
    SalixStore.S3.Fake.set_fault({:apply_after_next_get, :put, manifest_key})

    assert {:ok, report} =
             ForwardedBlobBackfill.run(
               team_group_ids: [team_gid],
               personal_group_ids: [personal_gid],
               dry_run: false
             )

    SalixStore.S3.Fake.set_fault(nil)

    assert report.failed == 1
    assert report.isolated == 0
    assert report.marker_complete_cleanly == false
    refute TenantErasure.blob_backfill_complete?()

    assert %{"phase" => "incomplete"} = CutoverMarkers.get(TenantErasure.blob_backfill_marker())

    # The settlement GET triggered the late PUT; because we did NOT discard the
    # prepared blob, deleting the original personal blob leaves the Team copy readable.
    assert :ok = S3.delete(Keys.blob(shared_ref.uuid))
    assert {:ok, "late-put-bytes"} = AgentWorkspace.read(team_worker, "/t.txt")
  end

  test "stale complete marker is revoked immediately when a re-run fails during Pass 1" do
    {:ok, team_t} = Tenants.create(%{"name" => "Team Revoke"})
    team_tid = team_t["tenant_id"]
    {:ok, team_g} = Groups.create(%{"name" => "Team Revoke G"}, team_tid)
    team_gid = team_g["group_id"]
    team_worker = seed_agent!(team_tid, team_gid)

    CutoverMarkers.record(TenantErasure.blob_backfill_marker(), %{
      "phase" => "complete",
      "processed" => 0,
      "failed" => 0,
      "post_apply_verified" => true,
      "post_apply_live_shared_blob_uuids" => 0
    })

    assert TenantErasure.blob_backfill_complete?()

    SalixStore.S3.Fake.set_fault({:fail, 503, :get, Keys.agent_workspace_state(team_worker)})

    assert {:error, {:team_manifest_read_failed, _, _}} =
             ForwardedBlobBackfill.run(
               team_group_ids: [team_gid],
               personal_group_ids: [],
               dry_run: false
             )

    SalixStore.S3.Fake.set_fault(nil)

    refute TenantErasure.blob_backfill_complete?()

    assert %{
             "phase" => "incomplete",
             "post_apply_verified" => false,
             "error_code" => "team_manifest_read_failed"
           } = CutoverMarkers.get(TenantErasure.blob_backfill_marker())
  end

  test "legacy manifest entry with outer size (missing nested ref.size) is detected and isolated" do
    {:ok, personal_t} = Tenants.create(%{"name" => "Personal Legacy"})
    personal_tid = personal_t["tenant_id"]
    {:ok, personal_g} = Groups.create(%{"name" => "Personal Legacy G"}, personal_tid)
    personal_gid = personal_g["group_id"]
    personal_agent = seed_agent!(personal_tid, personal_gid)

    {:ok, team_t} = Tenants.create(%{"name" => "Team Legacy"})
    team_tid = team_t["tenant_id"]
    {:ok, team_g} = Groups.create(%{"name" => "Team Legacy G"}, team_tid)
    team_gid = team_g["group_id"]
    team_worker = seed_agent!(team_tid, team_gid)

    {:ok, shared_ref} = Blob.put(personal_agent, "legacy-outer-size-bytes")

    legacy_ref = %{"kind" => "blob", "uuid" => shared_ref.uuid}

    :ok =
      AgentWorkspace.prepare_seed(personal_agent, %{
        "/legacy-p.txt" => %{
          "ref" => legacy_ref,
          "size" => shared_ref.size,
          "hash" => shared_ref.hash
        }
      })

    :ok =
      AgentWorkspace.prepare_seed(team_worker, %{
        "/legacy-t.txt" => %{
          "ref" => legacy_ref,
          "size" => shared_ref.size,
          "hash" => shared_ref.hash
        }
      })

    assert {:ok, dry} =
             ForwardedBlobBackfill.run(
               team_group_ids: [team_gid],
               personal_group_ids: [personal_gid],
               dry_run: true,
               classify_live: true
             )

    assert dry.shared_blob_uuids == 1
    assert dry.live_shared_blob_uuids == 1
    assert dry.missing_shared_blob_uuids == 0

    assert {:ok, applied} =
             ForwardedBlobBackfill.run(
               team_group_ids: [team_gid],
               personal_group_ids: [personal_gid],
               dry_run: false
             )

    assert applied.isolated == 1
    assert applied.failed == 0
    assert applied.marker_complete_cleanly == true

    assert :ok = S3.delete(Keys.blob(shared_ref.uuid))
    assert {:ok, "legacy-outer-size-bytes"} = AgentWorkspace.read(team_worker, "/legacy-t.txt")
  end

  test "minimal legacy manifest entry with no size, kind, or hash is isolated using S3.head size" do
    {:ok, personal_t} = Tenants.create(%{"name" => "Personal Minimal Legacy"})
    personal_tid = personal_t["tenant_id"]
    {:ok, personal_g} = Groups.create(%{"name" => "Personal Min Legacy G"}, personal_tid)
    personal_gid = personal_g["group_id"]
    personal_agent = seed_agent!(personal_tid, personal_gid)

    {:ok, team_t} = Tenants.create(%{"name" => "Team Minimal Legacy"})
    team_tid = team_t["tenant_id"]
    {:ok, team_g} = Groups.create(%{"name" => "Team Min Legacy G"}, team_tid)
    team_gid = team_g["group_id"]
    team_worker = seed_agent!(team_tid, team_gid)

    {:ok, shared_ref} = Blob.put(personal_agent, "minimal-legacy-bytes")
    minimal_entry = %{"ref" => %{"uuid" => shared_ref.uuid}}

    :ok = AgentWorkspace.prepare_seed(personal_agent, %{"/min-p.txt" => minimal_entry})
    :ok = AgentWorkspace.prepare_seed(team_worker, %{"/min-t.txt" => minimal_entry})

    assert {:ok, dry} =
             ForwardedBlobBackfill.run(
               team_group_ids: [team_gid],
               personal_group_ids: [personal_gid],
               dry_run: true,
               classify_live: true
             )

    assert dry.shared_blob_uuids == 1
    assert dry.live_shared_blob_uuids == 1

    assert {:ok, applied} =
             ForwardedBlobBackfill.run(
               team_group_ids: [team_gid],
               personal_group_ids: [personal_gid],
               dry_run: false
             )

    assert applied.isolated == 1
    assert applied.failed == 0
    assert applied.marker_complete_cleanly == true

    assert :ok = S3.delete(Keys.blob(shared_ref.uuid))
    assert {:ok, "minimal-legacy-bytes"} = AgentWorkspace.read(team_worker, "/min-t.txt")
  end

  test "expired running lease rejects late complete, allows incomplete finalization, and finish always persists run_id" do
    run_id_1 = "bf_expired_lease_test_1"
    assert :ok = CutoverMarkers.claim_forwarded_blob_isolation_run(run_id_1)
    assert {:error, :already_running} = CutoverMarkers.claim_forwarded_blob_isolation_run("other")

    Repo.query!(
      """
      UPDATE salix_cutover_markers
      SET completed_at = now() - interval '40 minutes'
      WHERE name = $1
      """,
      [TenantErasure.blob_backfill_marker()]
    )

    assert {:error, :run_lost_ownership} =
             CutoverMarkers.finish_forwarded_blob_isolation_run(run_id_1, %{
               "phase" => "complete",
               "failed" => 0,
               "post_apply_verified" => true,
               "post_apply_live_shared_blob_uuids" => 0
             })

    refute TenantErasure.blob_backfill_complete?()

    assert :ok =
             CutoverMarkers.finish_forwarded_blob_isolation_run(run_id_1, %{
               "phase" => "incomplete",
               "post_apply_verified" => false
             })

    assert %{"phase" => "incomplete", "run_id" => ^run_id_1} =
             CutoverMarkers.get(TenantErasure.blob_backfill_marker())

    # Consecutive clean run persists its own run_id on complete.
    run_id_2 = "bf_expired_lease_test_2"
    assert :ok = CutoverMarkers.claim_forwarded_blob_isolation_run(run_id_2)

    assert :ok =
             CutoverMarkers.finish_forwarded_blob_isolation_run(run_id_2, %{
               "phase" => "complete",
               "failed" => 0,
               "post_apply_verified" => true,
               "post_apply_live_shared_blob_uuids" => 0
             })

    assert TenantErasure.blob_backfill_complete?()

    assert %{"phase" => "complete", "run_id" => ^run_id_2} =
             CutoverMarkers.get(TenantErasure.blob_backfill_marker())
  end
end
