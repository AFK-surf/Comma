defmodule Comma.Whiteboards do
  @moduledoc """
  Group VFS-backed Whiteboard documents (`/whiteboards/<board_id>.cboard.json`)
  with a lightweight O(1) index (`/whiteboards/_index.json`).

  Whiteboards are stored as JSON projections in the Group Router's VFS via
  `Comma.Salix.Client` with zero dedicated PostgreSQL tables. Concurrency is
  protected by a full 64-character lowercase hex SHA-256 `revision` ETag with
  atomic compare-and-swap (`If-Match`).
  """

  require Logger

  @whiteboards_dir "/whiteboards/"
  @index_path "/whiteboards/_index.json"
  @file_suffix ".cboard.json"
  @board_id_regex ~r/\A[A-Za-z0-9_-]{4,64}\z/
  @upload_path_regex ~r|\A/uploads/[A-Za-z0-9_-]{22}-[A-Za-z0-9._-]+\z|

  @max_nodes 2_000
  @max_tombstones 10_000
  @max_field_hlcs 32
  @max_hlc_bytes 256
  @tombstone_ttl_ms 7 * 86_400_000
  @max_clock_skew_ms 5_000
  @max_board_bytes 2 * 1024 * 1024
  @max_index_bytes 2 * 1024 * 1024
  @min_crop_span 0.02
  @crop_epsilon 1.0e-9
  @default_list_limit 50
  @max_list_limit 100
  @legacy_bootstrap_limit 50
  @max_index_cas_attempts 5

  @valid_actions ~w(quick_edit remove_bg upscale split_layers)
  @valid_pending_statuses ~w(running failed)

  def max_nodes, do: @max_nodes
  def max_board_bytes, do: @max_board_bytes
  def valid_actions, do: @valid_actions
  def tombstone_ttl_ms, do: @tombstone_ttl_ms
  def max_clock_skew_ms, do: @max_clock_skew_ms

  @doc """
  Returns the canonical whiteboard ID for a task conversation (`wb_<task_id>`).
  If `task_id` already starts with `"wb_"`, returns it unchanged.
  """
  @spec canonical_task_board_id(String.t()) :: String.t()
  def canonical_task_board_id("wb_" <> _ = board_id), do: board_id

  def canonical_task_board_id(task_id) when is_binary(task_id) do
    safe =
      task_id
      |> String.replace(~r/[^A-Za-z0-9_-]/, "")
      |> String.slice(0, 48)

    if safe == "", do: "wb_default", else: "wb_" <> safe
  end

  @doc "PubSub topic for whiteboard revision and realtime broadcasts."
  @spec pubsub_topic(String.t(), String.t()) :: String.t()
  def pubsub_topic(group_id, board_id) when is_binary(group_id) and is_binary(board_id),
    do: "whiteboard:#{group_id}:#{board_id}"

  @doc "PubSub topic for immediate collaboration revocation notifications."
  @spec revocation_topic(String.t(), String.t()) :: String.t()
  def revocation_topic(group_id, board_id) when is_binary(group_id) and is_binary(board_id),
    do: "collaboration_revoked:#{group_id}:#{board_id}"

  @doc "Returns true when `board_id` matches the contract identifier format and is not reserved."
  @spec valid_board_id?(term()) :: boolean()
  def valid_board_id?(board_id) when is_binary(board_id),
    do: Regex.match?(@board_id_regex, board_id) and not String.starts_with?(board_id, "_")

  def valid_board_id?(_board_id), do: false

  @doc "Returns true when `path` matches the GroupFiles `/uploads/...` path format."
  @spec valid_upload_path?(term()) :: boolean()
  def valid_upload_path?(path) when is_binary(path) and byte_size(path) <= 4_096,
    do: Regex.match?(@upload_path_regex, path)

  def valid_upload_path?(_path), do: false

  @doc """
  Returns true when `path` is a valid `/uploads/...` path referenced by at least
  one node on `board` (`asset.file_path`, `asset.poster_path`, `video.poster_path`,
  or `source_file_path`).
  """
  @spec board_references_upload_path?(term(), term()) :: boolean()
  def board_references_upload_path?(%{"nodes" => nodes}, path)
      when is_list(nodes) and is_binary(path) do
    if valid_upload_path?(path) do
      Enum.any?(nodes, fn
        %{} = node ->
          asset = if is_map(node["asset"]), do: node["asset"], else: %{}
          video = if is_map(node["video"]), do: node["video"], else: %{}

          asset["file_path"] == path or
            asset["poster_path"] == path or
            video["poster_path"] == path or
            node["source_file_path"] == path

        _ ->
          false
      end)
    else
      false
    end
  end

  def board_references_upload_path?(_board, _path), do: false

  @doc """
  Returns true when `path` is a temporary whiteboard crop upload scoped to
  `board_id` (`wb-crop-<board_id>-...` or `whiteboard-crop-<board_id>-...`)
  and `source_node_id` exists on `board`.

  This allows collaborators/guests to run `image-ops` immediately after
  uploading a cropped PNG before saving `.cboard.json`, while strictly blocking
  reads of unreferenced files or crops belonging to other tasks/boards.
  """
  @spec board_allows_crop_upload_path?(term(), term(), term(), term()) :: boolean()
  def board_allows_crop_upload_path?(%{"nodes" => nodes}, board_id, source_node_id, path)
      when is_list(nodes) and is_binary(board_id) and is_binary(source_node_id) and
             is_binary(path) do
    if valid_board_id?(board_id) and valid_upload_path?(path) and
         board_has_node?(nodes, source_node_id) do
      crop_filename_for_board?(path, board_id)
    else
      false
    end
  end

  def board_allows_crop_upload_path?(_board, _board_id, _source_node_id, _path), do: false

  defp board_has_node?(nodes, node_id) do
    Enum.any?(nodes, fn
      %{"id" => ^node_id} -> true
      _ -> false
    end)
  end

  defp crop_filename_for_board?(path, board_id) do
    # path already matched @upload_path_regex: /uploads/<22-char-token>-<filename>
    prefix_len = byte_size("/uploads/") + 22 + 1

    if byte_size(path) > prefix_len do
      filename = binary_part(path, prefix_len, byte_size(path) - prefix_len)

      Enum.any?(["wb-crop-", "whiteboard-crop-"], fn crop_prefix ->
        expected_prefix = crop_prefix <> board_id

        String.starts_with?(filename, expected_prefix <> "-") or
          String.starts_with?(filename, expected_prefix <> ".")
      end)
    else
      false
    end
  end

  @doc "Canonical Router VFS path for a whiteboard document."
  @spec board_path(String.t()) :: String.t()
  def board_path(board_id) when is_binary(board_id),
    do: @whiteboards_dir <> board_id <> @file_suffix

  @doc "Canonical Router VFS path for the whiteboard index."
  @spec index_path() :: String.t()
  def index_path, do: @index_path

  @doc "Computes the full 64-character lowercase hex SHA-256 revision for stored bytes."
  @spec revision_for(binary()) :: String.t()
  def revision_for(bytes) when is_binary(bytes) do
    :crypto.hash(:sha256, bytes)
    |> Base.encode16(case: :lower)
  end

  @doc """
  Lists whiteboards from `/whiteboards/_index.json` in a single O(1) VFS read,
  sorted by `updated_at_ms` descending (tie-broken by `id` ascending), with
  `limit` (default 50, max 100) and `cursor` pagination.

  Only when `/whiteboards/_index.json` is absent (`:not_found`) does it perform
  a bounded legacy check (`limit: 50`) to lazily bootstrap `_index.json`.
  """
  @spec list(map(), keyword()) :: {:ok, map()} | {:error, term()}
  def list(group_scope, opts \\ []) when is_map(group_scope) and is_list(opts) do
    with {:ok, limit} <- parse_limit(Keyword.get(opts, :limit)),
         {:ok, cursor} <- decode_cursor(Keyword.get(opts, :cursor)),
         {:ok, boards_map} <- load_index(group_scope) do
      sorted =
        boards_map
        |> Map.values()
        |> Enum.filter(&is_map/1)
        |> Enum.map(&normalize_index_summary/1)
        |> Enum.sort_by(fn item -> {-item["updated_at_ms"], item["id"]} end)

      filtered =
        case cursor do
          nil ->
            sorted

          {cursor_ts, cursor_id} ->
            Enum.filter(sorted, fn item ->
              ts = item["updated_at_ms"]
              ts < cursor_ts or (ts == cursor_ts and item["id"] > cursor_id)
            end)
        end

      {page, rest} = Enum.split(filtered, limit)
      next_cursor = if rest != [] and page != [], do: encode_cursor(List.last(page)), else: nil

      {:ok, %{"whiteboards" => page, "next_cursor" => next_cursor}}
    end
  end

  @doc "Reads a single whiteboard document and its ETag `revision`."
  @spec get(map(), String.t()) :: {:ok, map()} | {:error, term()}
  def get(group_scope, board_id) when is_map(group_scope) do
    with :ok <- validate_board_id(board_id),
         {:ok, board, revision} <- read_and_decode(group_scope, board_path(board_id)) do
      {:ok, %{"board" => board, "revision" => revision}}
    end
  end

  @doc """
  Validates and stores a whiteboard document with required atomic ETag CAS via
  `opts[:if_match]`.

  - Missing `if_match` returns `{:error, :precondition_required}`.
  - `if_match: "none"` atomically creates only if the board does not yet exist.
  - `if_match: "<64-hex-revision>"` atomically replaces only if the stored SHA-256 matches.
  - `if_match: "*"` explicitly overwrites unconditionally.
  - On mismatch, returns `{:error, {:revision_conflict, current_revision, current_board}}`.
  """
  @spec put(map(), String.t(), term(), keyword()) :: {:ok, map()} | {:error, term()}
  def put(group_scope, board_id, board, opts \\ [])
      when is_map(group_scope) and is_list(opts) do
    path = if is_binary(board_id), do: board_path(board_id), else: ""
    if_match = parse_if_match(Keyword.get(opts, :if_match))

    with :ok <- validate_board_id(board_id),
         :ok <- validate_if_match(if_match),
         :ok <- validate_board(board, board_id),
         normalized = normalize_collab_fields(board, SystemsClock.system_time(:millisecond)),
         {:ok, bytes} <- encode_board(normalized),
         {:ok, _result} <- atomic_write_board(group_scope, path, bytes, if_match) do
      revision = revision_for(bytes)

      update_index(
        group_scope,
        &Map.put(&1, board_id, summary_for(board_id, normalized, revision))
      )

      broadcast_revision(group_scope, board_id, if_match, revision, opts)
      {:ok, %{"board" => normalized, "revision" => revision}}
    end
  end

  @doc """
  Deletes a whiteboard document from the Group Router VFS and removes it from
  `/whiteboards/_index.json`. Idempotent: returns `{:ok, %{"deleted" => true}}`
  even when the board is already absent.
  """
  @spec delete(map(), String.t()) :: {:ok, map()} | {:error, term()}
  def delete(group_scope, board_id) when is_map(group_scope) do
    with :ok <- validate_board_id(board_id) do
      case Comma.Salix.Client.delete_agent_file(group_scope, board_path(board_id), []) do
        {:ok, _result} ->
          update_index(group_scope, &Map.delete(&1, board_id))
          {:ok, %{"deleted" => true}}

        {:error, :not_found} ->
          update_index(group_scope, &Map.delete(&1, board_id))
          {:ok, %{"deleted" => true}}

        {:error, reason} ->
          map_salix_error({:error, reason})
      end
    end
  end

  @doc "Parses an HTTP `If-Match` header into `nil`, `\"*\"`, `\"none\"`, or a revision string."
  @spec parse_if_match(term()) :: String.t() | nil
  def parse_if_match(nil), do: nil

  def parse_if_match(value) when is_binary(value) do
    trimmed = String.trim(value)

    cond do
      trimmed == "" ->
        nil

      trimmed == "*" ->
        "*"

      true ->
        trimmed
        |> String.trim_leading("W/")
        |> String.trim_leading("\"")
        |> String.trim_trailing("\"")
        |> case do
          "" -> nil
          tag -> tag
        end
    end
  end

  def parse_if_match(_value), do: nil

  # --- Index & pagination helpers

  defp load_index(group_scope) do
    case Comma.Salix.Client.impl().read_agent_file(group_scope, @index_path, @max_index_bytes) do
      {:ok, bytes} when is_binary(bytes) ->
        case Jason.decode(bytes) do
          {:ok, %{"boards" => boards}} when is_map(boards) -> {:ok, boards}
          _ -> {:error, {:unavailable, :corrupt_index}}
        end

      {:error, :not_found} ->
        bootstrap_index_if_legacy(group_scope)

      {:error, reason} ->
        map_salix_error({:error, reason})
    end
  end

  defp bootstrap_index_if_legacy(group_scope) do
    case Comma.Salix.Client.list_agent_files(group_scope, @whiteboards_dir,
           limit: @legacy_bootstrap_limit
         ) do
      {:ok, %{"files" => files}} when is_list(files) ->
        board_entries =
          files
          |> Enum.reduce([], fn entry, acc ->
            case extract_board_entry(entry) do
              {:ok, pair} -> [pair | acc]
              :ignore -> acc
            end
          end)
          |> Enum.take(@legacy_bootstrap_limit)

        if board_entries == [] do
          {:ok, %{}}
        else
          boards =
            Enum.reduce(board_entries, %{}, fn {board_id, path}, acc ->
              case read_and_decode(group_scope, path) do
                {:ok, board, revision} ->
                  Map.put(acc, board_id, summary_for(board_id, board, revision))

                {:error, _reason} ->
                  acc
              end
            end)

          if boards != %{} do
            payload = Jason.encode!(%{"schema_version" => 1, "boards" => boards})

            case Comma.Salix.Client.write_agent_file_conditional(
                   group_scope,
                   @index_path,
                   payload,
                   if_match: "none"
                 ) do
              {:ok, _} ->
                :ok

              {:error, :conflict} ->
                :ok

              {:error, reason} ->
                Logger.warning(
                  "whiteboard legacy index bootstrap write failed reason=#{inspect(reason)}"
                )
            end
          end

          {:ok, boards}
        end

      {:error, :not_found} ->
        {:ok, %{}}

      {:error, reason} ->
        map_salix_error({:error, reason})
    end
  end

  defp update_index(group_scope, mutator) do
    do_update_index(group_scope, mutator, @max_index_cas_attempts)
  end

  defp do_update_index(_group_scope, _mutator, 0) do
    Logger.warning("whiteboard index update exhausted CAS retries")
    :ok
  end

  defp do_update_index(group_scope, mutator, attempts_left) do
    case Comma.Salix.Client.impl().read_agent_file(group_scope, @index_path, @max_index_bytes) do
      {:ok, bytes} when is_binary(bytes) ->
        current_hash = revision_for(bytes)

        case decode_index_boards(bytes) do
          {:ok, boards} ->
            next_boards = mutator.(boards)

            if next_boards == boards do
              :ok
            else
              write_index_cas(group_scope, next_boards, current_hash, mutator, attempts_left)
            end

          :error ->
            Logger.warning("whiteboard index corrupt; skipping index update")
            :ok
        end

      {:error, :not_found} ->
        next_boards = mutator.(%{})

        if next_boards == %{} do
          :ok
        else
          write_index_cas(group_scope, next_boards, "none", mutator, attempts_left)
        end

      {:error, reason} ->
        Logger.warning("whiteboard index read failed reason=#{inspect(reason)}")
        :ok
    end
  end

  defp write_index_cas(group_scope, boards, if_match, mutator, attempts_left) do
    payload = Jason.encode!(%{"schema_version" => 1, "boards" => boards})

    case Comma.Salix.Client.write_agent_file_conditional(
           group_scope,
           @index_path,
           payload,
           if_match: if_match
         ) do
      {:ok, _result} ->
        :ok

      {:error, :conflict} ->
        do_update_index(group_scope, mutator, attempts_left - 1)

      {:error, reason} ->
        Logger.warning("whiteboard index write failed reason=#{inspect(reason)}")
        :ok
    end
  end

  defp decode_index_boards(bytes) do
    case Jason.decode(bytes) do
      {:ok, %{"boards" => boards}} when is_map(boards) -> {:ok, boards}
      _ -> :error
    end
  end

  defp normalize_index_summary(item) do
    updated_at_ms =
      case item["updated_at_ms"] do
        ms when is_integer(ms) -> ms
        ms when is_float(ms) -> trunc(ms)
        _ -> 0
      end

    node_count =
      case item["node_count"] do
        n when is_integer(n) and n >= 0 -> n
        _ -> 0
      end

    %{
      "id" => if(is_binary(item["id"]), do: item["id"], else: ""),
      "title" => if(is_binary(item["title"]), do: item["title"], else: ""),
      "conversation_id" => item["conversation_id"],
      "node_count" => node_count,
      "updated_at_ms" => updated_at_ms,
      "revision" => item["revision"]
    }
  end

  defp parse_limit(nil), do: {:ok, @default_list_limit}
  defp parse_limit(""), do: {:ok, @default_list_limit}

  defp parse_limit(limit) when is_integer(limit) and limit >= 1 do
    {:ok, min(limit, @max_list_limit)}
  end

  defp parse_limit(limit) when is_binary(limit) do
    case Integer.parse(String.trim(limit)) do
      {n, ""} when n >= 1 -> {:ok, min(n, @max_list_limit)}
      _ -> {:error, {:bad_request, "limit must be a positive integer"}}
    end
  end

  defp parse_limit(_limit),
    do: {:error, {:bad_request, "limit must be a positive integer"}}

  defp encode_cursor(%{"updated_at_ms" => ts, "id" => id})
       when is_integer(ts) and is_binary(id) do
    Base.url_encode64("#{ts}:#{id}", padding: false)
  end

  defp decode_cursor(nil), do: {:ok, nil}
  defp decode_cursor(""), do: {:ok, nil}

  defp decode_cursor(cursor) when is_binary(cursor) do
    with {:ok, raw} <- Base.url_decode64(cursor, padding: false),
         [ts_str, id] when id != "" <- String.split(raw, ":", parts: 2),
         {ts, ""} <- Integer.parse(ts_str) do
      {:ok, {ts, id}}
    else
      _ -> {:error, {:bad_request, "invalid cursor"}}
    end
  end

  defp decode_cursor(_cursor), do: {:error, {:bad_request, "invalid cursor"}}

  defp extract_board_entry(%{"path" => path}) when is_binary(path) do
    if String.starts_with?(path, @whiteboards_dir) and String.ends_with?(path, @file_suffix) do
      prefix_len = byte_size(@whiteboards_dir)
      suffix_len = byte_size(@file_suffix)
      id_len = byte_size(path) - prefix_len - suffix_len

      if id_len > 0 do
        board_id = binary_part(path, prefix_len, id_len)

        if valid_board_id?(board_id) do
          {:ok, {board_id, path}}
        else
          :ignore
        end
      else
        :ignore
      end
    else
      :ignore
    end
  end

  defp extract_board_entry(_entry), do: :ignore

  defp read_and_decode(group_scope, path) do
    case Comma.Salix.Client.impl().read_agent_file(group_scope, path, @max_board_bytes) do
      {:ok, bytes} when is_binary(bytes) ->
        case Jason.decode(bytes) do
          {:ok, board} when is_map(board) -> {:ok, board, revision_for(bytes)}
          _ -> {:error, {:unavailable, :corrupt_board}}
        end

      {:error, reason} ->
        map_salix_error({:error, reason})
    end
  end

  defp summary_for(board_id, board, revision) do
    nodes = if is_list(board["nodes"]), do: board["nodes"], else: []

    updated_at_ms =
      case board["updated_at_ms"] do
        ms when is_integer(ms) -> ms
        ms when is_float(ms) -> trunc(ms)
        _ -> 0
      end

    %{
      "id" => if(is_binary(board["id"]), do: board["id"], else: board_id),
      "title" => if(is_binary(board["title"]), do: board["title"], else: ""),
      "conversation_id" => board["conversation_id"],
      "node_count" => length(nodes),
      "updated_at_ms" => updated_at_ms,
      "revision" => revision
    }
  end

  # --- Atomic CAS write

  defp validate_if_match(nil), do: {:error, :precondition_required}
  defp validate_if_match(value) when is_binary(value) and value != "", do: :ok
  defp validate_if_match(_value), do: {:error, :precondition_required}

  defp atomic_write_board(group_scope, path, bytes, if_match) do
    case Comma.Salix.Client.write_agent_file_conditional(
           group_scope,
           path,
           bytes,
           if_match: if_match
         ) do
      {:ok, result} ->
        {:ok, result}

      {:error, :conflict} ->
        read_current_for_conflict(group_scope, path)

      {:error, :precondition_required} ->
        {:error, :precondition_required}

      {:error, reason} ->
        map_salix_error({:error, reason})
    end
  end

  defp read_current_for_conflict(group_scope, path) do
    case Comma.Salix.Client.impl().read_agent_file(group_scope, path, @max_board_bytes) do
      {:ok, current_bytes} when is_binary(current_bytes) ->
        current_revision = revision_for(current_bytes)

        current_board =
          case Jason.decode(current_bytes) do
            {:ok, decoded} when is_map(decoded) -> decoded
            _ -> nil
          end

        {:error, {:revision_conflict, current_revision, current_board}}

      {:error, :not_found} ->
        {:error, {:revision_conflict, "none", nil}}

      {:error, reason} ->
        map_salix_error({:error, reason})
    end
  end

  # --- Schema validation

  defp validate_board_id(board_id) do
    if valid_board_id?(board_id) do
      :ok
    else
      {:error, {:bad_request, "board_id must match ^[A-Za-z0-9_-]{4,64}$ and not start with '_'"}}
    end
  end

  defp validate_board(board, board_id) when is_map(board) do
    with :ok <- validate_schema_version(board["schema_version"]),
         :ok <- validate_matching_id(board["id"], board_id),
         :ok <- validate_optional_string(board["title"], "title"),
         :ok <- validate_optional_string(board["conversation_id"], "conversation_id"),
         :ok <- validate_optional_timestamp(board["created_at_ms"], "created_at_ms"),
         :ok <- validate_optional_timestamp(board["updated_at_ms"], "updated_at_ms"),
         :ok <- validate_camera(board["camera"]),
         :ok <- validate_tombstones(board["tombstones"]),
         :ok <- validate_nodes(board["nodes"]) do
      :ok
    end
  end

  defp validate_board(_board, _board_id),
    do: {:error, {:bad_request, "board must be a JSON object"}}

  defp validate_schema_version(1), do: :ok

  defp validate_schema_version(_version),
    do: {:error, {:bad_request, "schema_version must be 1"}}

  defp validate_matching_id(id, board_id) when id == board_id, do: :ok

  defp validate_matching_id(_id, _board_id),
    do: {:error, {:bad_request, "board.id must match board_id"}}

  defp validate_optional_string(nil, _field), do: :ok
  defp validate_optional_string(value, _field) when is_binary(value), do: :ok

  defp validate_optional_string(_value, field),
    do: {:error, {:bad_request, "#{field} must be a string"}}

  defp validate_optional_boolean(nil, _field), do: :ok
  defp validate_optional_boolean(value, _field) when is_boolean(value), do: :ok

  defp validate_optional_boolean(_value, field),
    do: {:error, {:bad_request, "#{field} must be a boolean"}}

  defp validate_optional_timestamp(nil, _field), do: :ok

  defp validate_optional_timestamp(value, _field) when is_number(value) and value >= 0,
    do: :ok

  defp validate_optional_timestamp(_value, field),
    do: {:error, {:bad_request, "#{field} must be a non-negative finite number"}}

  defp validate_camera(nil), do: :ok

  defp validate_camera(camera) when is_map(camera) do
    with :ok <- validate_finite_number(camera["x"], "camera.x"),
         :ok <- validate_finite_number(camera["y"], "camera.y"),
         :ok <- validate_positive_number(camera["zoom"], "camera.zoom") do
      :ok
    end
  end

  defp validate_camera(_camera),
    do: {:error, {:bad_request, "camera must be an object"}}

  defp validate_nodes(nodes) when is_list(nodes) do
    if length(nodes) > @max_nodes do
      {:error, {:bad_request, "nodes exceeds maximum of #{@max_nodes}"}}
    else
      nodes
      |> Enum.reduce_while({:ok, MapSet.new()}, fn node, {:ok, seen} ->
        case validate_node(node) do
          :ok ->
            id = node["id"]

            if MapSet.member?(seen, id) do
              {:halt, {:error, {:bad_request, "duplicate node.id: #{id}"}}}
            else
              {:cont, {:ok, MapSet.put(seen, id)}}
            end

          {:error, _} = err ->
            {:halt, err}
        end
      end)
      |> case do
        {:ok, _seen} -> :ok
        {:error, _} = err -> err
      end
    end
  end

  defp validate_nodes(_nodes), do: {:error, {:bad_request, "nodes must be a list"}}

  defp validate_node(node) when is_map(node) do
    with :ok <- validate_node_id(node["id"]),
         :ok <- validate_optional_string(node["kind"], "node.kind"),
         :ok <- validate_optional_string(node["title"], "node.title"),
         :ok <- validate_optional_finite_number(node["x"], "node.x"),
         :ok <- validate_optional_finite_number(node["y"], "node.y"),
         :ok <- validate_optional_non_negative_number(node["w"], "node.w"),
         :ok <- validate_optional_non_negative_number(node["h"], "node.h"),
         :ok <- validate_optional_non_negative_number(node["natural_w"], "node.natural_w"),
         :ok <- validate_optional_non_negative_number(node["natural_h"], "node.natural_h"),
         :ok <- validate_optional_finite_number(node["z_index"], "node.z_index"),
         :ok <- validate_optional_boolean(node["locked"], "node.locked"),
         :ok <- validate_optional_timestamp(node["updated_at_ms"], "node.updated_at_ms"),
         :ok <- validate_optional_hlc(node["hlc"], "node.hlc"),
         :ok <- validate_field_hlcs(node["field_hlcs"]),
         :ok <- validate_crop(node["crop"]),
         :ok <- validate_pending_task(node["pending_task"]),
         :ok <- validate_asset(node["asset"], node["pending_task"]),
         :ok <- validate_video(node["video"]) do
      :ok
    end
  end

  defp validate_node(_node), do: {:error, {:bad_request, "each node must be an object"}}

  defp validate_node_id(id) when is_binary(id) and byte_size(id) in 1..128, do: :ok
  defp validate_node_id(_id), do: {:error, {:bad_request, "node.id must be a non-empty string"}}

  defp validate_finite_number(value, _field) when is_number(value), do: :ok

  defp validate_finite_number(_value, field),
    do: {:error, {:bad_request, "#{field} must be a finite number"}}

  defp validate_positive_number(value, _field) when is_number(value) and value > 0, do: :ok

  defp validate_positive_number(_value, field),
    do: {:error, {:bad_request, "#{field} must be a positive finite number"}}

  defp validate_optional_finite_number(nil, _field), do: :ok
  defp validate_optional_finite_number(value, field), do: validate_finite_number(value, field)

  defp validate_optional_non_negative_number(nil, _field), do: :ok

  defp validate_optional_non_negative_number(value, _field)
       when is_number(value) and value >= 0,
       do: :ok

  defp validate_optional_non_negative_number(_value, field),
    do: {:error, {:bad_request, "#{field} must be a non-negative finite number"}}

  defp validate_crop(nil), do: :ok

  defp validate_crop(%{"u0" => u0, "v0" => v0, "u1" => u1, "v1" => v1})
       when is_number(u0) and is_number(v0) and is_number(u1) and is_number(v1) do
    min_span = @min_crop_span - @crop_epsilon

    if u0 >= 0 and u0 < u1 and u1 <= 1 and u1 - u0 >= min_span and
         v0 >= 0 and v0 < v1 and v1 <= 1 and v1 - v0 >= min_span do
      :ok
    else
      {:error,
       {:bad_request,
        "crop must satisfy 0 <= u0 < u1 <= 1, 0 <= v0 < v1 <= 1, and span >= #{@min_crop_span}"}}
    end
  end

  defp validate_crop(_crop),
    do: {:error, {:bad_request, "crop must be an object with finite numeric u0, v0, u1, v1"}}

  defp validate_asset(nil, _pending_task), do: :ok

  defp validate_asset(asset, pending_task) when is_map(asset) do
    case Map.get(asset, "file_path") do
      nil ->
        :ok

      "" ->
        if is_map(pending_task) do
          :ok
        else
          {:error, {:bad_request, "asset.file_path must match /uploads/<token>-<name>"}}
        end

      path when is_binary(path) ->
        if valid_upload_path?(path) do
          :ok
        else
          {:error, {:bad_request, "asset.file_path must match /uploads/<token>-<name>"}}
        end

      _other ->
        {:error, {:bad_request, "asset.file_path must be a string"}}
    end
  end

  defp validate_asset(_asset, _pending_task),
    do: {:error, {:bad_request, "asset must be an object"}}

  defp validate_video(nil), do: :ok

  defp validate_video(video) when is_map(video) do
    case Map.get(video, "poster_path") do
      nil ->
        :ok

      "" ->
        :ok

      path when is_binary(path) ->
        if valid_upload_path?(path) do
          :ok
        else
          {:error, {:bad_request, "video.poster_path must match /uploads/<token>-<name>"}}
        end

      _other ->
        {:error, {:bad_request, "video.poster_path must be a string"}}
    end
  end

  defp validate_video(_video),
    do: {:error, {:bad_request, "video must be an object"}}

  defp validate_pending_task(nil), do: :ok

  defp validate_pending_task(%{"task_id" => task_id, "action" => action, "status" => status})
       when is_binary(task_id) and byte_size(task_id) in 1..128 and
              action in @valid_actions and status in @valid_pending_statuses do
    :ok
  end

  defp validate_pending_task(_task),
    do: {:error, {:bad_request, "pending_task has invalid task_id, action, or status"}}

  # --- HLC LWW, clock-skew clamping, tombstones & PubSub broadcast

  defp validate_tombstones(nil), do: :ok

  defp validate_tombstones(tombstones) when is_map(tombstones) do
    if map_size(tombstones) > @max_tombstones do
      {:error, {:bad_request, "tombstones exceeds maximum of #{@max_tombstones}"}}
    else
      Enum.reduce_while(tombstones, :ok, fn {node_id, entry}, :ok ->
        with :ok <- validate_node_id(node_id),
             :ok <- validate_tombstone_entry(entry) do
          {:cont, :ok}
        else
          {:error, _} = err -> {:halt, err}
        end
      end)
    end
  end

  defp validate_tombstones(_tombstones),
    do: {:error, {:bad_request, "tombstones must be an object"}}

  defp validate_tombstone_entry(%{"hlc" => hlc, "deleted_at_ms" => deleted_at_ms})
       when is_number(deleted_at_ms) and deleted_at_ms >= 0 do
    case parse_hlc(hlc) do
      {:ok, _} -> :ok
      :error -> {:error, {:bad_request, "tombstone.hlc must be a valid HLC string"}}
    end
  end

  defp validate_tombstone_entry(_entry),
    do:
      {:error,
       {:bad_request, "each tombstone must have a valid hlc and non-negative deleted_at_ms"}}

  defp validate_optional_hlc(nil, _field), do: :ok

  defp validate_optional_hlc(hlc, field) do
    case parse_hlc(hlc) do
      {:ok, _} -> :ok
      :error -> {:error, {:bad_request, "#{field} must be a valid HLC string"}}
    end
  end

  defp validate_field_hlcs(nil), do: :ok

  defp validate_field_hlcs(field_hlcs) when is_map(field_hlcs) do
    if map_size(field_hlcs) > @max_field_hlcs do
      {:error, {:bad_request, "node.field_hlcs exceeds maximum of #{@max_field_hlcs}"}}
    else
      Enum.reduce_while(field_hlcs, :ok, fn {field, hlc}, :ok ->
        cond do
          not is_binary(field) or byte_size(field) not in 1..64 ->
            {:halt, {:error, {:bad_request, "node.field_hlcs keys must be non-empty strings"}}}

          parse_hlc(hlc) == :error ->
            {:halt, {:error, {:bad_request, "node.field_hlcs values must be valid HLC strings"}}}

          true ->
            {:cont, :ok}
        end
      end)
    end
  end

  defp validate_field_hlcs(_field_hlcs),
    do: {:error, {:bad_request, "node.field_hlcs must be an object"}}

  defp normalize_collab_fields(board, server_now_ms) do
    max_hlc_ms = server_now_ms + @max_clock_skew_ms
    cutoff_ms = server_now_ms - @tombstone_ttl_ms

    {has_tombstones?, active_tombstones} =
      case Map.fetch(board, "tombstones") do
        {:ok, tombstones} when is_map(tombstones) ->
          pruned =
            Enum.reduce(tombstones, %{}, fn {node_id,
                                             %{"hlc" => hlc, "deleted_at_ms" => deleted_at_ms}},
                                            acc ->
              clamped_deleted_at = min(trunc(deleted_at_ms), max_hlc_ms)

              if clamped_deleted_at < cutoff_ms do
                acc
              else
                Map.put(acc, node_id, %{
                  "hlc" => clamp_hlc(hlc, max_hlc_ms),
                  "deleted_at_ms" => clamped_deleted_at
                })
              end
            end)

          {true, pruned}

        _ ->
          {false, %{}}
      end

    normalized_nodes =
      board["nodes"]
      |> Enum.map(&clamp_node_hlcs(&1, max_hlc_ms))
      |> Enum.reject(&zombie_node?(&1, active_tombstones))

    board = Map.put(board, "nodes", normalized_nodes)

    if has_tombstones? do
      Map.put(board, "tombstones", active_tombstones)
    else
      board
    end
  end

  defp clamp_node_hlcs(node, max_hlc_ms) do
    node =
      case Map.fetch(node, "hlc") do
        {:ok, hlc} when is_binary(hlc) -> Map.put(node, "hlc", clamp_hlc(hlc, max_hlc_ms))
        _ -> node
      end

    case Map.fetch(node, "field_hlcs") do
      {:ok, field_hlcs} when is_map(field_hlcs) ->
        clamped =
          Map.new(field_hlcs, fn {field, hlc} ->
            {field, clamp_hlc(hlc, max_hlc_ms)}
          end)

        Map.put(node, "field_hlcs", clamped)

      _ ->
        node
    end
  end

  defp zombie_node?(_node, tombstones) when map_size(tombstones) == 0, do: false

  defp zombie_node?(node, tombstones) do
    case Map.get(tombstones, node["id"]) do
      %{"hlc" => tomb_hlc_str} ->
        {:ok, tomb_hlc} = parse_hlc(tomb_hlc_str)
        node_hlc = effective_node_hlc(node)
        node_hlc <= tomb_hlc

      _ ->
        false
    end
  end

  defp effective_node_hlc(node) do
    candidates =
      ([Map.get(node, "hlc")] ++ Map.values(Map.get(node, "field_hlcs") || %{}))
      |> Enum.reduce([], fn value, acc ->
        case parse_hlc(value) do
          {:ok, parsed} -> [parsed | acc]
          :error -> acc
        end
      end)

    case candidates do
      [] ->
        updated_ms =
          case node["updated_at_ms"] do
            ms when is_number(ms) and ms >= 0 -> trunc(ms)
            _ -> 0
          end

        {updated_ms, 0, ""}

      list ->
        Enum.max(list)
    end
  end

  @doc false
  def parse_hlc(hlc) when is_binary(hlc) and byte_size(hlc) in 5..@max_hlc_bytes do
    case String.split(hlc, ":", parts: 3) do
      [ms_str, counter_str, actor_id] when actor_id != "" ->
        with {ms, ""} when ms >= 0 <- Integer.parse(ms_str),
             {counter, ""} when counter >= 0 and counter <= 999_999 <- Integer.parse(counter_str) do
          {:ok, {ms, counter, actor_id}}
        else
          _ -> :error
        end

      _ ->
        :error
    end
  end

  def parse_hlc(_hlc), do: :error

  @doc false
  def clamp_hlc(hlc, max_hlc_ms) when is_binary(hlc) and is_integer(max_hlc_ms) do
    {:ok, {ms, counter, actor_id}} = parse_hlc(hlc)
    clamped_ms = min(ms, max_hlc_ms)
    format_hlc(clamped_ms, counter, actor_id)
  end

  defp format_hlc(ms, counter, actor_id) do
    ms_str = ms |> Integer.to_string() |> String.pad_leading(13, "0")
    counter_str = counter |> Integer.to_string() |> String.pad_leading(4, "0")
    "#{ms_str}:#{counter_str}:#{actor_id}"
  end

  defp broadcast_revision(group_scope, board_id, if_match, revision, opts) do
    group_id = group_scope["default_group_id"] || group_scope["salix_group_id"]

    if is_binary(group_id) and group_id != "" and
         SystemsRuntime.Proc.whereis(SalixWeb.PubSub) != nil do
      prev_revision = if if_match == "*", do: nil, else: if_match

      payload = %{
        board_id: board_id,
        prev_revision: prev_revision,
        revision: revision,
        actor_id: Keyword.get(opts, :actor_id),
        conn_id: Keyword.get(opts, :conn_id)
      }

      Phoenix.PubSub.broadcast(
        SalixWeb.PubSub,
        pubsub_topic(group_id, board_id),
        {:whiteboard_rev, payload}
      )
    end

    :ok
  end

  defp encode_board(board) do
    case Jason.encode(board) do
      {:ok, bytes} when byte_size(bytes) <= @max_board_bytes ->
        {:ok, bytes}

      {:ok, _bytes} ->
        {:error, :file_too_large}

      {:error, _reason} ->
        {:error, {:bad_request, "board cannot be encoded as JSON"}}
    end
  end

  defp map_salix_error({:error, :not_found}), do: {:error, :not_found}
  defp map_salix_error({:error, :too_large}), do: {:error, :file_too_large}
  defp map_salix_error({:error, {:bad_request, _msg}} = err), do: err
  defp map_salix_error({:error, {:forbidden, _msg}} = err), do: err
  defp map_salix_error({:error, :forbidden}), do: {:error, :forbidden}
  defp map_salix_error({:error, reason}), do: {:error, {:unavailable, reason}}
end
