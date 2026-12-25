defmodule Comma.Whiteboards do
  @moduledoc """
  Group VFS-backed Whiteboard documents (`/whiteboards/<board_id>.cboard.json`).

  Whiteboards are stored as JSON projections in the Group Router's VFS via
  `Comma.Salix.Client` with zero dedicated PostgreSQL tables. Concurrency is
  protected by a 16-character lowercase hex SHA-256 `revision` ETag with
  optimistic compare-and-swap (`If-Match`).
  """

  @whiteboards_dir "/whiteboards/"
  @file_suffix ".cboard.json"
  @board_id_regex ~r/\A[A-Za-z0-9_-]{4,64}\z/
  @upload_path_regex ~r|\A/uploads/[A-Za-z0-9_-]{22}-[A-Za-z0-9._-]+\z|

  @max_nodes 2_000
  @max_board_bytes 2 * 1024 * 1024
  @min_crop_span 0.02
  @crop_epsilon 1.0e-9
  @list_page_limit 100
  @max_list_pages 1

  @valid_actions ~w(quick_edit remove_bg upscale split_layers)
  @valid_pending_statuses ~w(running failed)

  def max_nodes, do: @max_nodes
  def max_board_bytes, do: @max_board_bytes
  def valid_actions, do: @valid_actions

  @doc "Returns true when `board_id` matches the contract identifier format."
  @spec valid_board_id?(term()) :: boolean()
  def valid_board_id?(board_id) when is_binary(board_id),
    do: Regex.match?(@board_id_regex, board_id)

  def valid_board_id?(_board_id), do: false

  @doc "Returns true when `path` matches the GroupFiles `/uploads/...` path format."
  @spec valid_upload_path?(term()) :: boolean()
  def valid_upload_path?(path) when is_binary(path) and byte_size(path) <= 4_096,
    do: Regex.match?(@upload_path_regex, path)

  def valid_upload_path?(_path), do: false

  @doc "Canonical Router VFS path for a whiteboard document."
  @spec board_path(String.t()) :: String.t()
  def board_path(board_id) when is_binary(board_id),
    do: @whiteboards_dir <> board_id <> @file_suffix

  @doc "Computes the 16-character lowercase hex SHA-256 revision prefix for stored bytes."
  @spec revision_for(binary()) :: String.t()
  def revision_for(bytes) when is_binary(bytes) do
    :crypto.hash(:sha256, bytes)
    |> Base.encode16(case: :lower)
    |> binary_part(0, 16)
  end

  @doc """
  Lists whiteboards in the Group Router VFS under `/whiteboards/`, sorted by
  `updated_at_ms` descending. Returns `{:ok, []}` when no whiteboards exist yet.
  """
  @spec list(map()) :: {:ok, [map()]} | {:error, term()}
  def list(group_scope) when is_map(group_scope) do
    with {:ok, paths} <- list_board_paths(group_scope, nil, 0, []) do
      summaries =
        paths
        |> Enum.reduce([], fn {board_id, path}, acc ->
          case read_and_decode(group_scope, path) do
            {:ok, board, revision} ->
              [summary_for(board_id, board, revision) | acc]

            {:error, :not_found} ->
              acc

            {:error, _reason} ->
              acc
          end
        end)
        |> Enum.sort_by(fn item -> {-item["updated_at_ms"], item["id"]} end)

      {:ok, summaries}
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
  Validates and stores a whiteboard document with optional ETag CAS via
  `opts[:if_match]`.

  - `if_match: nil | "*"` writes unconditionally.
  - `if_match: "none"` succeeds only if the board does not yet exist.
  - `if_match: "<revision>"` succeeds only if the existing board's revision matches.
  - On mismatch, returns `{:error, {:revision_conflict, current_revision, current_board}}`.
  """
  @spec put(map(), String.t(), term(), keyword()) :: {:ok, map()} | {:error, term()}
  def put(group_scope, board_id, board, opts \\ [])
      when is_map(group_scope) and is_list(opts) do
    path = if is_binary(board_id), do: board_path(board_id), else: ""
    if_match = parse_if_match(Keyword.get(opts, :if_match))

    with :ok <- validate_board_id(board_id),
         :ok <- validate_board(board, board_id),
         {:ok, bytes} <- encode_board(board),
         :ok <- check_precondition(group_scope, path, if_match),
         {:ok, _result} <-
           Comma.Salix.Client.impl().write_agent_file(group_scope, path, bytes)
           |> map_salix_error() do
      {:ok, %{"board" => board, "revision" => revision_for(bytes)}}
    end
  end

  @doc """
  Deletes a whiteboard document from the Group Router VFS. Idempotent: returns
  `{:ok, %{"deleted" => true}}` even when the board is already absent.
  """
  @spec delete(map(), String.t()) :: {:ok, map()} | {:error, term()}
  def delete(group_scope, board_id) when is_map(group_scope) do
    with :ok <- validate_board_id(board_id) do
      case Comma.Salix.Client.delete_agent_file(group_scope, board_path(board_id), []) do
        {:ok, _result} -> {:ok, %{"deleted" => true}}
        {:error, :not_found} -> {:ok, %{"deleted" => true}}
        {:error, reason} -> map_salix_error({:error, reason})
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

  # --- Listing & reading helpers

  defp list_board_paths(_group_scope, _cursor, page, acc) when page >= @max_list_pages do
    {:ok, acc}
  end

  defp list_board_paths(group_scope, cursor, page, acc) do
    opts = [limit: @list_page_limit] ++ if(cursor, do: [cursor: cursor], else: [])

    case Comma.Salix.Client.list_agent_files(group_scope, @whiteboards_dir, opts) do
      {:ok, %{"files" => files} = result} when is_list(files) ->
        matched =
          Enum.reduce(files, acc, fn entry, list ->
            case extract_board_entry(entry) do
              {:ok, pair} -> [pair | list]
              :ignore -> list
            end
          end)

        case result["next_cursor"] do
          next when is_binary(next) and next != "" and next != cursor ->
            list_board_paths(group_scope, next, page + 1, matched)

          _ ->
            {:ok, matched}
        end

      {:error, :not_found} ->
        {:ok, acc}

      {:error, reason} ->
        map_salix_error({:error, reason})
    end
  end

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

  # --- Precondition CAS

  defp check_precondition(_group_scope, _path, nil), do: :ok
  defp check_precondition(_group_scope, _path, "*"), do: :ok

  defp check_precondition(group_scope, path, expected) when is_binary(expected) do
    case Comma.Salix.Client.impl().read_agent_file(group_scope, path, @max_board_bytes) do
      {:ok, current_bytes} when is_binary(current_bytes) ->
        current_revision = revision_for(current_bytes)

        if expected == current_revision do
          :ok
        else
          current_board =
            case Jason.decode(current_bytes) do
              {:ok, decoded} when is_map(decoded) -> decoded
              _ -> nil
            end

          {:error, {:revision_conflict, current_revision, current_board}}
        end

      {:error, :not_found} ->
        if expected == "none" do
          :ok
        else
          {:error, {:revision_conflict, nil, nil}}
        end

      {:error, reason} ->
        map_salix_error({:error, reason})
    end
  end

  # --- Schema validation

  defp validate_board_id(board_id) do
    if valid_board_id?(board_id) do
      :ok
    else
      {:error, {:bad_request, "board_id must match ^[A-Za-z0-9_-]{4,64}$"}}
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
         :ok <- validate_crop(node["crop"]),
         :ok <- validate_asset(node["asset"]),
         :ok <- validate_pending_task(node["pending_task"]) do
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

  defp validate_asset(nil), do: :ok

  defp validate_asset(asset) when is_map(asset) do
    case Map.get(asset, "file_path") do
      nil ->
        :ok

      "" ->
        :ok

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

  defp validate_asset(_asset), do: {:error, {:bad_request, "asset must be an object"}}

  defp validate_pending_task(nil), do: :ok

  defp validate_pending_task(%{"task_id" => task_id, "action" => action, "status" => status})
       when is_binary(task_id) and byte_size(task_id) in 1..128 and
              action in @valid_actions and status in @valid_pending_statuses do
    :ok
  end

  defp validate_pending_task(_task),
    do: {:error, {:bad_request, "pending_task has invalid task_id, action, or status"}}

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

  defp map_salix_error({:ok, _value} = ok), do: ok
  defp map_salix_error({:error, :not_found}), do: {:error, :not_found}
  defp map_salix_error({:error, :too_large}), do: {:error, :file_too_large}
  defp map_salix_error({:error, {:bad_request, _msg}} = err), do: err
  defp map_salix_error({:error, {:forbidden, _msg}} = err), do: err
  defp map_salix_error({:error, :forbidden}), do: {:error, :forbidden}
  defp map_salix_error({:error, reason}), do: {:error, {:unavailable, reason}}
end
