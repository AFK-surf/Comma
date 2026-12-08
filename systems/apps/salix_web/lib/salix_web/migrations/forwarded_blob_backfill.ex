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
       recording the cutover marker.
    4. Apply (`dry_run: false`): for each Team entry with `ref.uuid in S`,
       verifies the source blob exists, streams bytes into a fresh prepared blob,
       and commits a `vfs_write` through
       `SalixAgent.AgentActor.commit_workspace_operation/5` guarded by
       `"if_match_uuid" => old_uuid` CAS and `storage_authorized: true`.
       Records `Salix.Control.TenantErasure.blob_backfill_marker/0` in
       `salix_cutover_markers`: `phase: "complete"` only when `failed == 0`,
       otherwise `phase: "incomplete"`.
  """

  alias Salix.Control.TenantErasure
  alias SalixAgent.{AgentActor, AgentWorkspace}
  alias SalixStore.{Blob, Codec, CutoverMarkers, Keys, Repo, S3}

  @default_page_size 100
  @group_chunk_size 200
  @forward_path_regex ~r|^/task/[^/]+/uploads/f[0-9a-f]{24}-|

  @type report :: %{
          dry_run: boolean(),
          team_agents_scanned: non_neg_integer(),
          personal_agents_scanned: non_neg_integer(),
          shared_blob_uuids: non_neg_integer(),
          shared_entries_total: non_neg_integer(),
          shared_entries_outside_forward_path: non_neg_integer(),
          isolated: non_neg_integer(),
          skipped_changed: non_neg_integer(),
          skipped_missing: non_neg_integer(),
          failed: non_neg_integer(),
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
    * `:dry_run` — boolean, defaults to `true`.
    * `:page_size` — positive integer keyset page size for `salix_agents`,
      defaults to `#{@default_page_size}`.
  """
  @spec run(keyword()) :: {:ok, report()} | {:error, term()}
  def run(opts \\ []) when is_list(opts) do
    team_group_ids = normalize_ids(Keyword.get(opts, :team_group_ids, []))
    personal_group_ids = normalize_ids(Keyword.get(opts, :personal_group_ids, []))
    dry_run? = Keyword.get(opts, :dry_run, true) != false
    page_size = Keyword.get(opts, :page_size, @default_page_size)

    with {:ok, team_blobs, team_agents_scanned} <-
           scan_team_manifests(team_group_ids, page_size),
         {:ok, shared_uuids, personal_agents_scanned} <-
           intersect_personal_manifests(personal_group_ids, team_blobs, page_size) do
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

      if dry_run? do
        {:ok,
         %{
           dry_run: true,
           team_agents_scanned: team_agents_scanned,
           personal_agents_scanned: personal_agents_scanned,
           shared_blob_uuids: MapSet.size(shared_uuids),
           shared_entries_total: length(shared_entries),
           shared_entries_outside_forward_path: outside_count,
           isolated: 0,
           skipped_changed: 0,
           skipped_missing: 0,
           failed: 0,
           marker_recorded: false,
           marker_complete_cleanly: TenantErasure.blob_backfill_complete?()
         }}
      else
        apply_isolation(
          shared_entries,
          shared_uuids,
          team_agents_scanned,
          personal_agents_scanned,
          outside_count
        )
      end
    end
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
         shared_entries,
         shared_uuids,
         team_agents_scanned,
         personal_agents_scanned,
         outside_count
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

    phase = if counts.failed == 0, do: "complete", else: "incomplete"

    evidence = %{
      "phase" => phase,
      "processed" => length(shared_entries),
      "isolated" => counts.isolated,
      "skipped_changed" => counts.skipped_changed,
      "skipped_missing" => counts.skipped_missing,
      "failed" => counts.failed,
      "shared_blob_uuids" => MapSet.size(shared_uuids),
      "shared_entries_outside_forward_path" => outside_count
    }

    CutoverMarkers.record(TenantErasure.blob_backfill_marker(), evidence)

    {:ok,
     %{
       dry_run: false,
       team_agents_scanned: team_agents_scanned,
       personal_agents_scanned: personal_agents_scanned,
       shared_blob_uuids: MapSet.size(shared_uuids),
       shared_entries_total: length(shared_entries),
       shared_entries_outside_forward_path: outside_count,
       isolated: counts.isolated,
       skipped_changed: counts.skipped_changed,
       skipped_missing: counts.skipped_missing,
       failed: counts.failed,
       marker_recorded: true,
       marker_complete_cleanly: counts.failed == 0
     }}
  end

  defp isolate_entry(%{agent_id: agent_id, path: path, ref: %{"uuid" => old_uuid} = ref}, shared) do
    case S3.head(Keys.blob(old_uuid)) do
      {:error, :not_found} ->
        # The blob body is already absent from storage, so personal erasure is
        # a no-op and there is no live Team data to protect; never deadlock
        # global erasure over a dangling manifest reference.
        :skipped_missing

      {:ok, _head} ->
        with {:ok, stream, _size} <- Blob.stream(agent_id, ref),
             {:ok, event} <- AgentWorkspace.prepare_managed_write_stream(agent_id, path, stream) do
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

            {:error, _reason} ->
              _ = AgentWorkspace.discard_prepared_write(event)
              :failed
          end
        else
          {:error, _reason} ->
            :failed
        end

      {:error, _reason} ->
        :failed
    end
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

      {:ok, %{"ref" => %{"uuid" => new_uuid}}} when is_binary(new_uuid) ->
        if MapSet.member?(shared_uuids, new_uuid), do: :failed, else: :skipped_changed

      {:ok, _other} ->
        :failed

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

  defp normalize_entry_ref(%{"ref" => ref}) when is_map(ref), do: stringify_blob_ref(ref)
  defp normalize_entry_ref(%{ref: ref}) when is_map(ref), do: stringify_blob_ref(ref)
  defp normalize_entry_ref(_entry), do: :error

  defp stringify_blob_ref(ref) do
    uuid = Map.get(ref, "uuid") || Map.get(ref, :uuid)
    size = Map.get(ref, "size") || Map.get(ref, :size)
    hash = Map.get(ref, "hash") || Map.get(ref, :hash)
    kind = Map.get(ref, "kind") || Map.get(ref, :kind) || "blob"

    if is_binary(uuid) and uuid != "" and is_integer(size) and size >= 0 do
      {:ok, %{"kind" => kind, "uuid" => uuid, "size" => size, "hash" => hash}}
    else
      :error
    end
  end

  defp isolation_operation_id(agent_id, path, old_uuid, new_uuid) do
    digest =
      [agent_id, path, old_uuid, new_uuid]
      |> Enum.join(<<0>>)
      |> then(&:crypto.hash(:sha256, &1))
      |> Base.encode16(case: :lower)

    "forwarded-blob-isolate:" <> digest
  end

  defp normalize_ids(ids) when is_list(ids) do
    ids
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp normalize_ids(_ids), do: []
end
