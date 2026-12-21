defmodule SalixWeb.Migrations.ForwardedBlobBackfill do
  @moduledoc """
  One-time, bounded, idempotent isolation of historical cross-tenant shared
  manifest `blobs/{uuid}` entries before enabling personal-tenant manifest blob
  deletion. (Immutable historical message attachment snapshots are outside
  manifest backfill scope.)

  Before PR #6764, `Comma.CollaborationForwards` linked personal-workspace
  blobs into Team Workspace task manifests by reference. Because Team agents
  can subsequently `copy`, `move`, `env.copy`, or attach those files elsewhere
  in the Team Workspace via zero-copy ref propagation, path-only matching is
  incomplete.

  This backfill instead computes the exact UUID intersection using the indexed
  `salix_agents_group (group_id, agent_id)` B-tree:

    1. Read-only pass 1: pages `salix_agents` by `group_id` for Team Workspace
       groups and collects `uuid -> [%{agent_id, path, ref}]` across every
       manifest entry.
    2. Read-only pass 2: pages `salix_agents` by `group_id` for Personal
       Workspace groups (defaulting to those belonging to users who have or had
       a Team Workspace, or all personal groups when provided) and intersects
       their manifest UUIDs against pass 1 to obtain the shared UUID set `S`.
    3. Dry-run (`dry_run: true`, default): returns counts including
       `shared_entries_outside_forward_path` without modifying storage or
       recording the cutover marker. Pass `classify_live: true` to classify
       `live_shared_blob_uuids` vs `missing_shared_blob_uuids`.
    4. Apply (`dry_run: false`): atomically claims exclusive ownership of
       `Salix.Control.TenantErasure.blob_backfill_marker/0` (`phase: "running"`,
       revoking any stale `"complete"` marker) before Pass 1. For each Team entry with `ref.uuid in S`,
       verifies the source blob exists, streams bytes into a fresh prepared blob,
       and commits a `vfs_write` through
       `SalixAgent.AgentActor.commit_workspace_operation/5` guarded by
       `"if_match_uuid" => old_uuid` CAS and `storage_authorized: true`.
       Ambiguous commit outcomes never discard the prepared blob; instead a
       single settlement read checks whether the commit landed.
       When `failed == 0`, optionally re-discovers Team and Personal groups via
       `:group_resolver`, runs a fresh post-apply verification pass over Team
       and Personal manifests, and checks `S3.head/1` for every remaining shared
       UUID to confirm zero live shared blobs remain.
       Finalizes `Salix.Control.TenantErasure.blob_backfill_marker/0` atomically
       with `phase: "complete"` only when `failed == 0`, post-apply verification
       succeeds, and `post_apply_live_shared_blob_uuids == 0`; otherwise
       `phase: "incomplete"` (failing closed with fixed error codes only).
  """

  alias Salix.Control.TenantErasure
  alias SalixAgent.{AgentActor, AgentWorkspace}
  alias SalixStore.{Blob, Codec, CutoverMarkers, Keys, Repo, S3}

  @default_page_size 100
  @group_chunk_size 200
  @forward_path_regex ~r|^/task/[^/]+/uploads/f[0-9a-f]{24}-|

  @type report :: %{
          dry_run: boolean(),
          team_groups_count: non_neg_integer(),
          personal_groups_count: non_neg_integer(),
          team_agents_scanned: non_neg_integer(),
          personal_agents_scanned: non_neg_integer(),
          shared_blob_uuids: non_neg_integer(),
          live_shared_blob_uuids: non_neg_integer() | nil,
          missing_shared_blob_uuids: non_neg_integer() | nil,
          shared_entries_total: non_neg_integer(),
          shared_entries_outside_forward_path: non_neg_integer(),
          isolated: non_neg_integer(),
          skipped_changed: non_neg_integer(),
          skipped_missing: non_neg_integer(),
          failed: non_neg_integer(),
          post_apply_verified: boolean(),
          post_apply_shared_blob_uuids: non_neg_integer() | nil,
          post_apply_live_shared_blob_uuids: non_neg_integer() | nil,
          post_apply_missing_shared_blob_uuids: non_neg_integer() | nil,
          marker_recorded: boolean(),
          marker_complete_cleanly: boolean()
        }

  @doc """
  Runs dry-run (`dry_run: true`, default) or apply (`dry_run: false`) isolation.

  Options:
    * `:team_group_ids` — list of Team Workspace `salix_group_id`s (including
      any Team-hosted collaboration groups).
    * `:personal_group_ids` — list of Personal Workspace `salix_group_id`s
      (including personal-hosted collaboration groups).
    * `:group_resolver` — optional 0-arity function returning
      `{:ok, team_group_ids, personal_group_ids} | {:error, reason}`. When
      provided, invoked before Pass 1 and again right before post-apply
      verification so newly created groups are covered.
    * `:dry_run` — boolean, defaults to `true`.
    * `:classify_live` — boolean, defaults to `false`. When `true` on a
      dry-run, inspects `S3.head/1` for each shared UUID to report
      `live_shared_blob_uuids` and `missing_shared_blob_uuids`.
    * `:page_size` — positive integer keyset page size for `salix_agents`,
      defaults to `#{@default_page_size}`.
    * `:after_isolate_fun` — optional 0-arity test hook invoked between
      isolation and post-apply verification when `dry_run: false` and
      `failed == 0`.
  """
  @spec run(keyword()) :: {:ok, report()} | {:error, term()}
  def run(opts \\ []) when is_list(opts) do
    dry_run? = Keyword.get(opts, :dry_run, true) != false
    page_size = Keyword.get(opts, :page_size, @default_page_size)
    after_isolate_fun = Keyword.get(opts, :after_isolate_fun)
    group_resolver = Keyword.get(opts, :group_resolver)
    classify_live? = Keyword.get(opts, :classify_live, false) == true

    if dry_run? do
      run_dry(opts, group_resolver, page_size, classify_live?)
    else
      run_apply(opts, group_resolver, page_size, after_isolate_fun)
    end
  end

  defp run_dry(opts, group_resolver, page_size, classify_live?) do
    with {:ok, team_group_ids, personal_group_ids} <- resolve_groups(opts, group_resolver),
         {:ok, team_blobs, team_agents_scanned} <-
           scan_team_manifests(team_group_ids, page_size),
         {:ok, shared_uuids, personal_agents_scanned} <-
           intersect_personal_manifests(personal_group_ids, team_blobs, page_size),
         {:ok, live_count, missing_count} <-
           maybe_classify_shared_blobs(shared_uuids, classify_live?) do
      {shared_entries, outside_count} = collect_shared_entries(team_blobs, shared_uuids)

      {:ok,
       %{
         dry_run: true,
         team_groups_count: length(team_group_ids),
         personal_groups_count: length(personal_group_ids),
         team_agents_scanned: team_agents_scanned,
         personal_agents_scanned: personal_agents_scanned,
         shared_blob_uuids: MapSet.size(shared_uuids),
         live_shared_blob_uuids: live_count,
         missing_shared_blob_uuids: missing_count,
         shared_entries_total: length(shared_entries),
         shared_entries_outside_forward_path: outside_count,
         isolated: 0,
         skipped_changed: 0,
         skipped_missing: 0,
         failed: 0,
         post_apply_verified: false,
         post_apply_shared_blob_uuids: nil,
         post_apply_live_shared_blob_uuids: nil,
         post_apply_missing_shared_blob_uuids: nil,
         marker_recorded: false,
         marker_complete_cleanly: TenantErasure.blob_backfill_complete?()
       }}
    end
  end

  defp run_apply(opts, group_resolver, page_size, after_isolate_fun) do
    run_id = "bf_" <> Base.encode16(SystemsRuntime.Proc.random_bytes(12), case: :lower)

    with :ok <- CutoverMarkers.claim_forwarded_blob_isolation_run(run_id) do
      try do
        with {:ok, team_group_ids, personal_group_ids} <- resolve_groups(opts, group_resolver),
             {:ok, team_blobs, team_agents_scanned} <-
               scan_team_manifests(team_group_ids, page_size),
             {:ok, shared_uuids, personal_agents_scanned} <-
               intersect_personal_manifests(personal_group_ids, team_blobs, page_size) do
          {shared_entries, outside_count} = collect_shared_entries(team_blobs, shared_uuids)

          apply_isolation(
            run_id,
            shared_entries,
            shared_uuids,
            team_agents_scanned,
            personal_agents_scanned,
            outside_count,
            team_group_ids,
            personal_group_ids,
            opts,
            group_resolver,
            page_size,
            after_isolate_fun
          )
        else
          {:error, reason} ->
            _ =
              CutoverMarkers.finish_forwarded_blob_isolation_run(run_id, %{
                "phase" => "incomplete",
                "post_apply_verified" => false,
                "error_code" => error_code_for(reason)
              })

            {:error, reason}
        end
      rescue
        exception ->
          _ = safe_finish_unexpected_error(run_id)
          reraise exception, __STACKTRACE__
      catch
        kind, reason ->
          _ = safe_finish_unexpected_error(run_id)
          :erlang.raise(kind, reason, __STACKTRACE__)
      end
    end
  end

  defp safe_finish_unexpected_error(run_id) do
    CutoverMarkers.finish_forwarded_blob_isolation_run(run_id, %{
      "phase" => "incomplete",
      "post_apply_verified" => false,
      "error_code" => "unexpected_exception"
    })
  rescue
    _exception -> :error
  catch
    _kind, _reason -> :error
  end

  defp resolve_groups(_opts, group_resolver) when is_function(group_resolver, 0) do
    case group_resolver.() do
      {:ok, team_group_ids, personal_group_ids} ->
        {:ok, normalize_ids(team_group_ids), normalize_ids(personal_group_ids)}

      {:error, _} = error ->
        error
    end
  end

  defp resolve_groups(opts, _group_resolver) do
    {:ok, normalize_ids(Keyword.get(opts, :team_group_ids, [])),
     normalize_ids(Keyword.get(opts, :personal_group_ids, []))}
  end

  defp collect_shared_entries(team_blobs, shared_uuids) do
    shared_entries =
      team_blobs
      |> Enum.flat_map(fn {uuid, entries} ->
        if MapSet.member?(shared_uuids, uuid), do: entries, else: []
      end)
      |> Enum.sort_by(&{&1.agent_id, &1.path})

    outside_count =
      Enum.count(shared_entries, fn %{path: path} ->
        not Regex.match?(@forward_path_regex, path)
      end)

    {shared_entries, outside_count}
  end

  defp maybe_classify_shared_blobs(_shared_uuids, false), do: {:ok, nil, nil}

  defp maybe_classify_shared_blobs(shared_uuids, true) do
    classify_shared_blobs(shared_uuids)
  end

  defp scan_team_manifests([], _page_size), do: {:ok, %{}, 0}

  defp scan_team_manifests(team_group_ids, page_size) do
    team_group_ids
    |> Enum.chunk_every(@group_chunk_size)
    |> Enum.reduce_while({:ok, %{}, 0}, fn chunk, {:ok, acc_blobs, acc_count} ->
      case page_group_agents(
             chunk,
             nil,
             page_size,
             acc_blobs,
             acc_count,
             &collect_team_page_blobs/2
           ) do
        {:ok, next_blobs, next_count} -> {:cont, {:ok, next_blobs, next_count}}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp intersect_personal_manifests(_personal_group_ids, team_blobs, _page_size)
       when map_size(team_blobs) == 0 do
    {:ok, MapSet.new(), 0}
  end

  defp intersect_personal_manifests([], _team_blobs, _page_size) do
    {:ok, MapSet.new(), 0}
  end

  defp intersect_personal_manifests(personal_group_ids, team_blobs, page_size) do
    collector = fn rows, acc_shared ->
      collect_personal_intersections(rows, team_blobs, acc_shared)
    end

    personal_group_ids
    |> Enum.chunk_every(@group_chunk_size)
    |> Enum.reduce_while({:ok, MapSet.new(), 0}, fn chunk, {:ok, acc_shared, acc_count} ->
      case page_group_agents(chunk, nil, page_size, acc_shared, acc_count, collector) do
        {:ok, next_shared, next_count} -> {:cont, {:ok, next_shared, next_count}}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp page_group_agents(group_ids, cursor, page_size, acc_state, acc_count, collector) do
    rows = query_group_agent_page(group_ids, cursor, page_size)

    if rows == [] do
      {:ok, acc_state, acc_count}
    else
      case collector.(rows, acc_state) do
        {:ok, next_state} ->
          {last_group, last_agent} = List.last(rows)
          next_count = acc_count + length(rows)

          if length(rows) < page_size do
            {:ok, next_state, next_count}
          else
            page_group_agents(
              group_ids,
              {last_group, last_agent},
              page_size,
              next_state,
              next_count,
              collector
            )
          end

        {:error, _} = error ->
          error
      end
    end
  end

  # Uses `salix_agents_group (group_id, agent_id)` index.
  defp query_group_agent_page(group_ids, nil, page_size) do
    Repo.query!(
      """
      SELECT group_id, agent_id
      FROM salix_agents
      WHERE group_id = ANY($1)
      ORDER BY group_id, agent_id
      LIMIT $2
      """,
      [group_ids, page_size]
    ).rows
    |> Enum.map(fn [gid, aid] -> {gid, aid} end)
  end

  defp query_group_agent_page(group_ids, {last_group, last_agent}, page_size) do
    Repo.query!(
      """
      SELECT group_id, agent_id
      FROM salix_agents
      WHERE group_id = ANY($1)
        AND (group_id, agent_id) > ($2, $3)
      ORDER BY group_id, agent_id
      LIMIT $4
      """,
      [group_ids, last_group, last_agent, page_size]
    ).rows
    |> Enum.map(fn [gid, aid] -> {gid, aid} end)
  end

  defp collect_team_page_blobs(rows, acc_blobs) do
    Enum.reduce_while(rows, {:ok, acc_blobs}, fn {_gid, agent_id}, {:ok, blobs} ->
      case read_agent_manifest_entries(agent_id) do
        {:ok, entries} ->
          updated =
            Enum.reduce(entries, blobs, fn %{ref: %{"uuid" => uuid}} = entry, map ->
              Map.update(map, uuid, [entry], &[entry | &1])
            end)

          {:cont, {:ok, updated}}

        {:error, reason} ->
          {:halt, {:error, {:team_manifest_read_failed, agent_id, reason}}}
      end
    end)
  end

  defp collect_personal_intersections(rows, team_blobs, acc_shared) do
    Enum.reduce_while(rows, {:ok, acc_shared}, fn {_gid, agent_id}, {:ok, shared} ->
      case read_agent_manifest_entries(agent_id) do
        {:ok, entries} ->
          updated =
            Enum.reduce(entries, shared, fn %{ref: %{"uuid" => uuid}}, set ->
              if Map.has_key?(team_blobs, uuid), do: MapSet.put(set, uuid), else: set
            end)

          {:cont, {:ok, updated}}

        {:error, reason} ->
          {:halt, {:error, {:personal_manifest_read_failed, agent_id, reason}}}
      end
    end)
  end

  defp apply_isolation(
         run_id,
         shared_entries,
         shared_uuids,
         team_agents_scanned,
         personal_agents_scanned,
         outside_count,
         team_group_ids,
         personal_group_ids,
         opts,
         group_resolver,
         page_size,
         after_isolate_fun
       ) do
    counts =
      Enum.reduce(
        shared_entries,
        %{isolated: 0, skipped_changed: 0, skipped_missing: 0, failed: 0},
        fn entry, acc ->
          case isolate_entry(entry, shared_uuids) do
            :isolated -> Map.update!(acc, :isolated, &(&1 + 1))
            :skipped_changed -> Map.update!(acc, :skipped_changed, &(&1 + 1))
            :skipped_missing -> Map.update!(acc, :skipped_missing, &(&1 + 1))
            :failed -> Map.update!(acc, :failed, &(&1 + 1))
          end
        end
      )

    base_evidence = %{
      "run_id" => run_id,
      "processed" => length(shared_entries),
      "isolated" => counts.isolated,
      "skipped_changed" => counts.skipped_changed,
      "skipped_missing" => counts.skipped_missing,
      "failed" => counts.failed,
      "shared_blob_uuids" => MapSet.size(shared_uuids),
      "shared_entries_outside_forward_path" => outside_count
    }

    base_report = %{
      dry_run: false,
      team_groups_count: length(team_group_ids),
      personal_groups_count: length(personal_group_ids),
      team_agents_scanned: team_agents_scanned,
      personal_agents_scanned: personal_agents_scanned,
      shared_blob_uuids: MapSet.size(shared_uuids),
      live_shared_blob_uuids: nil,
      missing_shared_blob_uuids: nil,
      shared_entries_total: length(shared_entries),
      shared_entries_outside_forward_path: outside_count,
      isolated: counts.isolated,
      skipped_changed: counts.skipped_changed,
      skipped_missing: counts.skipped_missing,
      failed: counts.failed,
      marker_recorded: true
    }

    if counts.failed > 0 do
      evidence =
        Map.merge(base_evidence, %{
          "phase" => "incomplete",
          "post_apply_verified" => false
        })

      with :ok <- CutoverMarkers.finish_forwarded_blob_isolation_run(run_id, evidence) do
        {:ok,
         Map.merge(base_report, %{
           post_apply_verified: false,
           post_apply_shared_blob_uuids: nil,
           post_apply_live_shared_blob_uuids: nil,
           post_apply_missing_shared_blob_uuids: nil,
           marker_complete_cleanly: false
         })}
      end
    else
      if is_function(after_isolate_fun, 0), do: after_isolate_fun.()

      verify_result =
        with {:ok, verify_team_gids, verify_personal_gids} <-
               resolve_groups(opts, group_resolver),
             {:ok, verify} <-
               verify_post_apply_shared_blobs(verify_team_gids, verify_personal_gids, page_size) do
          {:ok, verify_team_gids, verify_personal_gids, verify}
        end

      case verify_result do
        {:ok, verify_team_gids, verify_personal_gids, verify} ->
          complete_cleanly? = verify.live_shared_blob_uuids == 0
          phase = if complete_cleanly?, do: "complete", else: "incomplete"

          evidence =
            Map.merge(base_evidence, %{
              "phase" => phase,
              "post_apply_verified" => true,
              "post_apply_shared_blob_uuids" => verify.shared_blob_uuids,
              "post_apply_live_shared_blob_uuids" => verify.live_shared_blob_uuids,
              "post_apply_missing_shared_blob_uuids" => verify.missing_shared_blob_uuids
            })

          with :ok <- CutoverMarkers.finish_forwarded_blob_isolation_run(run_id, evidence) do
            {:ok,
             Map.merge(base_report, %{
               team_groups_count: length(verify_team_gids),
               personal_groups_count: length(verify_personal_gids),
               post_apply_verified: true,
               post_apply_shared_blob_uuids: verify.shared_blob_uuids,
               post_apply_live_shared_blob_uuids: verify.live_shared_blob_uuids,
               post_apply_missing_shared_blob_uuids: verify.missing_shared_blob_uuids,
               marker_complete_cleanly: complete_cleanly?
             })}
          end

        {:error, reason} ->
          evidence =
            Map.merge(base_evidence, %{
              "phase" => "incomplete",
              "post_apply_verified" => false,
              "error_code" => error_code_for(reason)
            })

          _ = CutoverMarkers.finish_forwarded_blob_isolation_run(run_id, evidence)

          {:error, {:post_apply_verification_failed, reason}}
      end
    end
  end

  defp verify_post_apply_shared_blobs(team_group_ids, personal_group_ids, page_size) do
    with {:ok, verify_team_blobs, _team_scanned} <-
           scan_team_manifests(team_group_ids, page_size),
         {:ok, verify_shared_uuids, _personal_scanned} <-
           intersect_personal_manifests(personal_group_ids, verify_team_blobs, page_size),
         {:ok, live_count, missing_count} <- classify_shared_blobs(verify_shared_uuids) do
      {:ok,
       %{
         shared_blob_uuids: MapSet.size(verify_shared_uuids),
         live_shared_blob_uuids: live_count,
         missing_shared_blob_uuids: missing_count
       }}
    end
  end

  defp classify_shared_blobs(shared_uuids) do
    shared_uuids
    |> MapSet.to_list()
    |> Enum.sort()
    |> Enum.reduce_while({:ok, 0, 0}, fn uuid, {:ok, live_count, missing_count} ->
      case S3.head(Keys.blob(uuid)) do
        {:ok, _head} ->
          {:cont, {:ok, live_count + 1, missing_count}}

        {:error, :not_found} ->
          {:cont, {:ok, live_count, missing_count + 1}}

        {:error, reason} ->
          {:halt, {:error, {:post_apply_head_failed, uuid, reason}}}
      end
    end)
  end

  defp isolate_entry(%{agent_id: agent_id, path: path, ref: %{"uuid" => old_uuid} = ref}, shared) do
    case AgentWorkspace.prepare_isolated_copy_entry(agent_id, agent_id, path, %{"ref" => ref}) do
      {:error, :not_found} ->
        # The blob body is already absent from storage, so personal erasure is
        # a no-op and there is no live Team data to protect; never deadlock
        # global erasure over a dangling manifest reference.
        :skipped_missing

      {:ok, event} ->
        cas_event = Map.put(event, "if_match_uuid", old_uuid)
        new_uuid = get_in(event, ["ref", "uuid"]) || ""
        op_id = isolation_operation_id(agent_id, path, old_uuid, new_uuid)

        result_json = %{
          "path" => path,
          "size" => event["size"],
          "hash" => event["hash"]
        }

        case commit_isolation(agent_id, op_id, result_json, [cas_event]) do
          {:ok, _} ->
            :isolated

          {:error, :uuid_mismatch} ->
            _ = AgentWorkspace.discard_prepared_write(event)
            verify_changed_entry_not_shared(agent_id, path, shared)

          {:error, {:bad_request, _}} ->
            _ = AgentWorkspace.discard_prepared_write(event)
            :failed

          {:error, :precondition_failed} ->
            _ = AgentWorkspace.discard_prepared_write(event)
            :failed

          {:error, _ambiguous_or_transient} ->
            # Never discard the prepared blob on ambiguous/timeout/5xx commit
            # errors: the manifest PUT may have landed or still be in flight.
            settle_ambiguous_isolation(agent_id, path, op_id, event, new_uuid)
        end

      {:error, _reason} ->
        :failed
    end
  end

  defp settle_ambiguous_isolation(agent_id, path, op_id, event, new_uuid) do
    # Perform a single manifest read so we inspect both the operation ledger and
    # the VFS entry atomically without prematurely triggering late-landing S3
    # writes on a second GET.
    committed? =
      case S3.get(Keys.agent_workspace_state(agent_id)) do
        {:ok, %{body: body}} ->
          snapshot = Codec.decode_snapshot(body)
          operations = extract_operations(snapshot)
          vfs = extract_vfs(snapshot)
          op_recorded? = is_map(Map.get(operations, op_id))

          entry_matches? =
            case Map.get(vfs, path) do
              entry when is_map(entry) -> extract_entry_uuid(entry) == new_uuid
              _ -> false
            end

          op_recorded? or entry_matches?

        _other ->
          false
      end

    if committed? do
      _ = Blob.adopt(event["ref"])
      :isolated
    else
      # Keep the prepared blob and its cleanup intent intact so a late-landing
      # manifest write can never point to a deleted blob body.
      :failed
    end
  rescue
    _exception -> :failed
  end

  defp commit_isolation(agent_id, op_id, result_json, events) do
    opts = [
      storage_authorized: true,
      entrypoint: "forwarded_blob_backfill",
      actor_type: "system"
    ]

    case AgentActor.commit_workspace_operation(agent_id, op_id, result_json, events, opts) do
      {:error, {:bad_request, "agent is archived"}} ->
        AgentWorkspace.commit_archived_operation(agent_id, op_id, result_json, events, opts)

      other ->
        other
    end
  end

  defp verify_changed_entry_not_shared(agent_id, path, shared_uuids) do
    case AgentWorkspace.entry(agent_id, path) do
      {:error, :not_found} ->
        :skipped_changed

      {:ok, entry} when is_map(entry) ->
        case extract_entry_uuid(entry) do
          new_uuid when is_binary(new_uuid) and new_uuid != "" ->
            if MapSet.member?(shared_uuids, new_uuid), do: :failed, else: :skipped_changed

          _ ->
            :failed
        end

      {:error, _reason} ->
        :failed
    end
  end

  defp read_agent_manifest_entries(agent_id) do
    case S3.get(Keys.agent_workspace_state(agent_id)) do
      {:ok, %{body: body}} ->
        snapshot = Codec.decode_snapshot(body)
        vfs = extract_vfs(snapshot)

        entries =
          Enum.flat_map(vfs, fn {path, entry} ->
            case normalize_entry_ref(entry) do
              {:ok, ref} -> [%{agent_id: agent_id, path: path, ref: ref}]
              :error -> []
            end
          end)

        {:ok, entries}

      {:error, :not_found} ->
        {:ok, []}

      {:error, reason} ->
        {:error, reason}
    end
  rescue
    exception -> {:error, {:manifest_decode_failed, exception.__struct__}}
  end

  defp extract_vfs(%{vfs: vfs}) when is_map(vfs), do: vfs
  defp extract_vfs(%{"vfs" => vfs}) when is_map(vfs), do: vfs
  defp extract_vfs(_other), do: %{}

  defp extract_operations(%{operations: ops}) when is_map(ops), do: ops
  defp extract_operations(%{"operations" => ops}) when is_map(ops), do: ops
  defp extract_operations(_other), do: %{}

  # Matches all 4 ref shapes inspected by `Salix.Control.TenantErasure.extract_vfs_blobs/1`,
  # falling back to outer entry `size`/`hash` when omitted inside `ref`. Never silently
  # skips an entry with a valid non-empty UUID string.
  defp extract_entry_uuid(%{"ref" => %{"uuid" => uuid}}) when is_binary(uuid) and uuid != "",
    do: uuid

  defp extract_entry_uuid(%{ref: %{uuid: uuid}}) when is_binary(uuid) and uuid != "",
    do: uuid

  defp extract_entry_uuid(%{"ref" => %{uuid: uuid}}) when is_binary(uuid) and uuid != "",
    do: uuid

  defp extract_entry_uuid(%{ref: %{"uuid" => uuid}}) when is_binary(uuid) and uuid != "",
    do: uuid

  defp extract_entry_uuid(_entry), do: nil

  defp normalize_entry_ref(entry) when is_map(entry) do
    case extract_entry_uuid(entry) do
      uuid when is_binary(uuid) and uuid != "" ->
        ref = Map.get(entry, "ref") || Map.get(entry, :ref) || %{}

        size =
          Map.get(ref, "size") || Map.get(ref, :size) || Map.get(entry, "size") ||
            Map.get(entry, :size)

        hash =
          Map.get(ref, "hash") || Map.get(ref, :hash) || Map.get(entry, "hash") ||
            Map.get(entry, :hash)

        kind = Map.get(ref, "kind") || Map.get(ref, :kind) || "blob"

        {:ok, %{"kind" => kind, "uuid" => uuid, "size" => size, "hash" => hash}}

      _ ->
        :error
    end
  end

  defp normalize_entry_ref(_entry), do: :error

  defp isolation_operation_id(agent_id, path, old_uuid, new_uuid) do
    digest =
      [agent_id, path, old_uuid, new_uuid]
      |> Enum.join(<<0>>)
      |> then(&:crypto.hash(:sha256, &1))
      |> Base.encode16(case: :lower)

    "forwarded-blob-isolate:" <> digest
  end

  defp error_code_for({:team_manifest_read_failed, _, _}), do: "team_manifest_read_failed"
  defp error_code_for({:personal_manifest_read_failed, _, _}), do: "personal_manifest_read_failed"
  defp error_code_for({:post_apply_head_failed, _, _}), do: "post_apply_head_failed"
  defp error_code_for({:group_ownership_overlap, _}), do: "group_ownership_overlap"
  defp error_code_for(:already_running), do: "already_running"
  defp error_code_for(:run_lost_ownership), do: "run_lost_ownership"
  defp error_code_for(:unexpected_exception), do: "unexpected_exception"
  defp error_code_for(_other), do: "verification_failed"

  defp normalize_ids(ids) when is_list(ids) do
    ids
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp normalize_ids(_ids), do: []
end
