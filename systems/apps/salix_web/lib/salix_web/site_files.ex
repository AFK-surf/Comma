defmodule SalixWeb.SiteFiles do
  @moduledoc """
  A site's resolved file and share-image sources at one workspace revision.
  Every lookup checks the object token. Only successful resolutions are kept,
  never the workspace, the page bytes, tenant settings or request URLs.
  """

  alias SalixAgent.{AgentWorkspace, ByteBudgetCache}
  alias SalixWeb.SiteOgImage

  @max_bytes 16 * 1024 * 1024
  @primary_root "/.salix/websites"
  @thumbnail_names ~w(thumbnail.png thumbnail.jpg thumbnail.webp og-image.png og-image.jpg)

  def create_table, do: ByteBudgetCache.create(__MODULE__)

  def resolve(agent, site, path) do
    with {:ok, etag} <- AgentWorkspace.manifest_etag(agent) do
      case lookup({agent, etag, site, path}) do
        {:ok, result} -> {:ok, result}
        :miss -> load(agent, site, path)
      end
    end
  end

  # A publish between HEAD and GET makes the HEAD token obsolete. Use only
  # the token read alongside the bytes, including for a derived image version.
  defp load(agent, site, path) do
    base = @primary_root <> "/" <> site

    with {:ok, vfs, etag} <- AgentWorkspace.manifest_with_etag(agent),
         {:ok, file, entry} <- resolve_at_base(vfs, base, if(path == :image, do: "/", else: path)) do
      key = {agent, etag, site, path}

      if path == :image do
        {:ok, version(vfs, base, key)}
      else
        {:ok, %{path: file, entry: entry, pending: {vfs, base, key}}}
      end
    end
  end

  # Resolve once the page prefix tells us whether the author supplied an
  # image. The pending workspace lives only until that decision.
  def finish(%{pending: {vfs, base, key}} = file, needs_image?) do
    thumbnail = if needs_image?, do: thumbnail(vfs, base, file.path)

    version =
      if needs_image? and is_nil(thumbnail) and
           match?({:ok, _, _}, resolve_at_base(vfs, base, "/")) do
        version(vfs, base, key)
      end

    result = %{path: file.path, entry: file.entry, thumbnail: thumbnail, version: version}
    keep(key, result)
  end

  def finish(file, _needs_image?), do: file

  defp version(vfs, base, {agent, etag, site, _}) do
    key = {agent, etag, site, :image}

    case lookup(key) do
      {:ok, version} -> version
      :miss -> keep(key, SiteOgImage.version(vfs, base))
    end
  end

  defp lookup({_, nil, _, _}), do: :miss
  defp lookup(key), do: ByteBudgetCache.lookup(__MODULE__, key)

  defp keep({_, nil, _, _}, value), do: value

  defp keep(key, value) do
    # Detach any sub-binaries so an entry cannot retain a snapshot or request.
    bytes = :erlang.term_to_binary({key, value})
    {key, value} = :erlang.binary_to_term(bytes)
    ByteBudgetCache.put(__MODULE__, key, value, byte_size(bytes) + 512, @max_bytes)
    value
  end

  defp thumbnail(vfs, base, file) do
    [Path.dirname(file), base]
    |> Enum.uniq()
    |> Enum.find_value(fn dir ->
      Enum.find_value(@thumbnail_names, fn name ->
        candidate = dir <> "/" <> name
        if Map.has_key?(vfs, candidate), do: String.replace_prefix(candidate, base, "")
      end)
    end)
  end

  defp resolve_at_base(vfs, base, req_path) do
    path = if req_path == "/", do: base, else: base <> req_path
    candidates = [path, path <> "/index.html"]

    candidates =
      if path == base, do: candidates ++ [base <> "/preview/index.html"], else: candidates

    Enum.find_value(candidates, {:error, :not_found}, fn candidate ->
      case Map.fetch(vfs, candidate) do
        {:ok, entry} -> {:ok, candidate, entry}
        :error -> nil
      end
    end)
  end
end
