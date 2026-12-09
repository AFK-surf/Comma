defmodule CommaWeb.OrganizationDriveBrowse do
  @moduledoc """
  Direct HTTP access to a Team Workspace's Organization Drive
  (`SalixStore.OrganizationDrive`), backing `/v1/comma/groups/:group_id/drive/*`.

  Every read and mutation validates live CFT organization membership through
  `CommaWeb.TeamOrganizationDriveAccess`. Writes stream request bytes into
  `SalixStore.Blob` up to the single-file cap and re-check membership before
  publishing the manifest entry, discarding the blob on revocation or conflict.
  """

  alias CommaWeb.TeamOrganizationDriveAccess
  alias SalixStore.{Blob, OrganizationDrive}

  @max_entries 2_000
  @max_path_bytes 1_024
  @max_write_bytes 50 * 1024 * 1024

  @doc "Maximum bytes accepted for a single Organization Drive HTTP upload."
  def max_write_bytes, do: @max_write_bytes

  @doc "Lists Organization Drive files for a resolved tenant with cursor pagination (up to #{@max_entries} entries per page)."
  @spec tree(String.t(), keyword()) :: {:ok, map()} | {:error, :invalid_path}
  def tree(tenant, opts \\ []) when is_binary(tenant) do
    limit = normalize_limit(Keyword.get(opts, :limit))

    with {:ok, cursor} <- normalize_cursor(Keyword.get(opts, :cursor)) do
      rows = OrganizationDrive.list_entries(tenant, "", limit + 1, after: cursor)
      {admitted, rest} = Enum.split(rows, limit)
      has_more = rest != []
      next_cursor = if has_more and admitted != [], do: List.last(admitted).path, else: nil

      {:ok,
       %{
         "entries" => Enum.map(admitted, &entry_view/1),
         "truncated" => has_more,
         "next_cursor" => next_cursor,
         "writable" => true
       }}
    end
  end

  @doc "Opens one Organization Drive file for streaming."
  @spec open_file(String.t(), term()) ::
          {:ok, Enumerable.t(), non_neg_integer()} | {:error, term()}
  def open_file(tenant, path) when is_binary(tenant) do
    with {:ok, path} <- file_path(path) do
      case OrganizationDrive.get(tenant, path) do
        nil -> {:error, :not_found}
        file -> Blob.stream(tenant, file.blob_ref)
      end
    end
  end

  @doc """
  Streams an upload into `SalixStore.Blob` and publishes it to the Organization
  Drive manifest after re-verifying live organization membership.
  """
  @spec write_file(String.t(), String.t(), term(), Enumerable.t(), keyword()) ::
          {:ok, map()} | {:error, term()} | :not_team
  def write_file(user_id, group_id, path, body_stream, opts \\ []) do
    expected_etag = normalize_etag(Keyword.get(opts, :expected_etag))

    with {:ok, path} <- file_path(path),
         {:ok, tenant} <- TeamOrganizationDriveAccess.authorize_user_group(user_id, group_id),
         existing = OrganizationDrive.get(tenant, path),
         :ok <- check_expected_etag(existing, expected_etag),
         {:ok, ref} <- stream_to_blob(tenant, body_stream) do
      case TeamOrganizationDriveAccess.authorize_user_group(user_id, group_id) do
        {:ok, ^tenant} ->
          case commit_put(tenant, path, ref, existing, expected_etag) do
            :ok ->
              written = OrganizationDrive.get(tenant, path)

              {:ok,
               %{
                 "path" => path,
                 "etag" => ref.uuid,
                 "size" => ref.size,
                 "modified_at" => modified_at_seconds(written && written.updated_at)
               }}

            {:error, reason} ->
              Blob.discard(ref)
              {:error, reason}
          end

        _revoked ->
          Blob.discard(ref)
          {:error, :forbidden}
      end
    end
  end

  @doc "Deletes one Organization Drive file after verifying live organization membership."
  @spec delete_file(String.t(), String.t(), term(), keyword()) ::
          {:ok, map()} | {:error, term()} | :not_team
  def delete_file(user_id, group_id, path, opts \\ []) do
    expected_etag = normalize_etag(Keyword.get(opts, :expected_etag))

    with {:ok, path} <- file_path(path),
         {:ok, tenant} <- TeamOrganizationDriveAccess.authorize_user_group(user_id, group_id) do
      case OrganizationDrive.get(tenant, path) do
        nil ->
          {:error, :not_found}

        file ->
          with :ok <- check_expected_etag(file, expected_etag),
               {:ok, ^tenant} <-
                 TeamOrganizationDriveAccess.authorize_user_group(user_id, group_id) do
            case OrganizationDrive.delete(tenant, file.path, file.etag) do
              :ok -> {:ok, %{"deleted" => true, "path" => file.path}}
              {:error, :precondition} -> {:error, :changed}
            end
          else
            {:ok, _other_tenant} -> {:error, :forbidden}
            {:error, _reason} = error -> error
            :not_team -> {:error, :forbidden}
          end
      end
    end
  end

  @doc "Validates a relative Organization Drive file path."
  @spec file_path(term()) :: {:ok, String.t()} | {:error, :invalid_path}
  def file_path(path)
      when is_binary(path) and path != "" and byte_size(path) <= @max_path_bytes do
    if String.valid?(path) and not String.contains?(path, [<<0>>, "\\"]) and
         Enum.all?(String.split(path, "/"), &(&1 not in ["", ".", ".."])) do
      {:ok, path}
    else
      {:error, :invalid_path}
    end
  end

  def file_path(_path), do: {:error, :invalid_path}

  defp stream_to_blob(tenant, body_stream) do
    init_state = Blob.put_stream_init(tenant)
    do_stream_to_blob(init_state, body_stream)
  end

  defp do_stream_to_blob(init_state, body_stream) do
    result =
      Enum.reduce_while(body_stream, {:ok, init_state}, fn
        {:error, reason}, {:ok, state} ->
          {:halt, {:error, reason, state}}

        chunk, {:ok, state} when is_binary(chunk) ->
          if state.size + byte_size(chunk) > @max_write_bytes do
            {:halt, {:error, :file_too_large, state}}
          else
            case Blob.put_stream_step(state, chunk) do
              {:ok, next_state} -> {:cont, {:ok, next_state}}
              {:error, reason, next_state} -> {:halt, {:error, reason, next_state}}
            end
          end
      end)

    case result do
      {:ok, final_state} ->
        case Blob.put_stream_finish(final_state) do
          {:ok, ref} ->
            {:ok, ref}

          {:error, reason} ->
            Blob.put_stream_abort(final_state)
            {:error, reason}
        end

      {:error, reason, failed_state} ->
        Blob.put_stream_abort(failed_state)
        {:error, reason}
    end
  end

  defp commit_put(tenant, path, ref, existing, expected_etag) do
    target_etag = if is_binary(expected_etag), do: expected_etag, else: existing && existing.etag

    case OrganizationDrive.put(tenant, path, target_etag, ref) do
      :ok -> :ok
      {:error, :precondition} -> {:error, :changed}
    end
  end

  defp normalize_cursor(nil), do: {:ok, nil}
  defp normalize_cursor(""), do: {:ok, nil}
  defp normalize_cursor(cursor), do: file_path(cursor)

  defp normalize_limit(limit) when is_integer(limit) and limit > 0, do: min(limit, @max_entries)
  defp normalize_limit(_), do: @max_entries

  defp check_expected_etag(_existing, nil), do: :ok
  defp check_expected_etag(%{etag: etag}, etag), do: :ok
  defp check_expected_etag(_existing, _expected), do: {:error, :changed}

  defp normalize_etag(etag) when is_binary(etag) and etag != "", do: etag
  defp normalize_etag(_), do: nil

  defp entry_view(file) do
    %{
      "path" => file.path,
      "name" => file.path |> String.split("/") |> List.last(),
      "kind" => "file",
      "size" => blob_size(file.blob_ref),
      "modified_at" => modified_at_seconds(file.updated_at),
      "etag" => file.etag
    }
  end

  defp blob_size(%{"size" => size}) when is_integer(size) and size >= 0, do: size
  defp blob_size(%{size: size}) when is_integer(size) and size >= 0, do: size
  defp blob_size(_), do: 0

  defp modified_at_seconds(%DateTime{} = dt), do: DateTime.to_unix(dt, :second)
  defp modified_at_seconds(_), do: nil
end
