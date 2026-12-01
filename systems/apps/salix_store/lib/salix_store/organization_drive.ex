defmodule SalixStore.OrganizationDrive do
  @moduledoc "The file manifest for the Organization Drive of a Salix Tenant."

  import Ecto.Query

  alias SalixStore.Repo

  defmodule File do
    @moduledoc false
    use Ecto.Schema

    @primary_key false
    schema "organization_drive_files" do
      field(:tenant_id, :string, primary_key: true)
      field(:path, :string, primary_key: true)
      field(:etag, :string)
      field(:blob_ref, :map)
      field(:updated_at, :utc_datetime_usec)
    end
  end

  def get(tenant, path), do: Repo.one(file(tenant, path))

  @doc "List paths in a directory or at the exact file path."
  def list(tenant, prefix, limit) do
    query = from(f in File, where: f.tenant_id == ^tenant, order_by: f.path, select: f.path)

    query =
      case prefix do
        "" ->
          query

        path ->
          first = path <> "/"
          next = path <> "0"
          where(query, [f], f.path == ^path or (f.path >= ^first and f.path < ^next))
      end

    Repo.all(limit(query, ^limit))
  end

  @doc "Publish a new Blob only if the path still has the expected ETag."
  def put(tenant, path, nil, ref) do
    {count, _rows} =
      Repo.insert_all(
        File,
        [Map.merge(attributes(ref), %{tenant_id: tenant, path: path})],
        on_conflict: :nothing,
        conflict_target: [:tenant_id, :path]
      )

    result(count)
  end

  def put(tenant, path, expected, ref) do
    {count, _rows} =
      Repo.update_all(version(tenant, path, expected), set: Map.to_list(attributes(ref)))

    result(count)
  end

  def delete(tenant, path, expected) do
    {count, _rows} = Repo.delete_all(version(tenant, path, expected))
    result(count)
  end

  defp attributes(ref) do
    %{
      etag: ref.uuid,
      blob_ref: ref,
      updated_at: SystemsClock.utc_now()
    }
  end

  defp file(tenant, path), do: from(f in File, where: f.tenant_id == ^tenant and f.path == ^path)
  defp version(tenant, path, etag), do: where(file(tenant, path), [f], f.etag == ^etag)

  defp result(1), do: :ok
  defp result(0), do: {:error, :precondition}
end
