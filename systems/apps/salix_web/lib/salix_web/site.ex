defmodule SalixWeb.Site do
  @moduledoc """
  Public static serving for agent-hosted VFS websites.

  Two entry points share one resolver:

    * `serve_host/3` — public site server. `SalixWeb.Endpoint` routes requests
      whose Host matches `{site}-{base32-agent-id}.{domain}` here. Public site
      reads intentionally do not require bearer auth.
    * `serve/4` — the path-addressed `/site/:agent/:site/...` dev fallback
      kept for deployments without a wildcard sites domain.

  Serving behavior: `index.html` resolution for bare/directory URLs with a
  `preview/index.html` entrypoint fallback at the site root, path traversal
  rejection, reserved `/_*` paths blocked from static serving, content-type mapping,
  `Cache-Control: no-cache` for every public file so stable asset URLs
  revalidate after an update, content-hash `ETag` / `If-None-Match` plus
  `Last-Modified` / `If-Modified-Since` 304s for byte-stable non-HTML assets,
  and tenant favicon / og:image / twitter HTML head decoration. Decorated HTML
  always returns its current representation instead of using validators that
  cover only the source file.

  A page's share image is the first of: its own `og:image`, a thumbnail file in
  its directory, one at the site root, a screenshot of the site's home page
  (`SalixWeb.SiteOgImage`, host mode only), and the tenant's default. With that
  image go the text tags link previews need, taken from the page's `<title>` and
  description. X shows no card without `og:title`, and `<title>` does not count.
  A page with its own `og:image` keeps its Open Graph tags as written.

  Reads are lease-free state materialization, matching the site-serving
  invariant that public GETs never claim the agent.
  """

  import Plug.Conn

  alias Salix.Control.Tenants
  alias SalixAgent.{Control, SiteId}
  alias SalixStore.{Blob, Ids}
  alias SalixWeb.{SiteFiles, SiteOgImage}

  @html_decoration_scan_bytes 256 * 1024

  @mime_types %{
    ".avif" => "image/avif",
    ".css" => "text/css; charset=utf-8",
    ".gif" => "image/gif",
    ".htm" => "text/html; charset=utf-8",
    ".html" => "text/html; charset=utf-8",
    ".jpeg" => "image/jpeg",
    ".jpg" => "image/jpeg",
    ".js" => "text/javascript; charset=utf-8",
    ".json" => "application/json",
    ".mjs" => "text/javascript; charset=utf-8",
    ".pdf" => "application/pdf",
    ".png" => "image/png",
    ".svg" => "image/svg+xml",
    ".wasm" => "application/wasm",
    ".webp" => "image/webp",
    ".xml" => "text/xml; charset=utf-8",
    ".woff2" => "font/woff2"
  }

  # ---- public entry points ----

  @doc """
  Serve a request to a site host (`{site}-{b32}.{domain}`). `agent_id` is the
  canonical id decoded from the Host label.
  """
  @spec serve_host(Plug.Conn.t(), String.t(), String.t()) :: Plug.Conn.t()
  def serve_host(conn, agent_id, site_name) do
    case lookup_agent(agent_id) do
      {:ok, canonical_id, _agent} ->
        do_serve(conn, canonical_id, site_name, conn.request_path, :host)

      {:error, :not_found} ->
        site_error(conn, 404, "Site not found")

      {:error, _} ->
        site_error(conn, 500, "Internal server error")
    end
  end

  @doc "Path-addressed serving for `/site/:agent/:site/...` (dev fallback)."
  @spec serve(Plug.Conn.t(), String.t(), String.t(), [String.t()]) :: Plug.Conn.t()
  def serve(conn, agent_id, site_name, path_segments) do
    case lookup_agent(agent_id) do
      {:ok, canonical_id, _agent} ->
        do_serve(
          conn,
          canonical_id,
          site_name,
          "/" <> Enum.join(path_segments, "/"),
          :path
        )

      {:error, :not_found} ->
        site_error(conn, 404, "Site not found")

      {:error, _} ->
        site_error(conn, 500, "Internal server error")
    end
  end

  @doc """
  Find the agent record for a host-decoded canonical Salix agent id.
  """
  @spec lookup_agent(String.t()) :: {:ok, String.t(), map()} | {:error, term()}
  def lookup_agent(agent_id) do
    case Control.get(agent_id) do
      {:ok, agent} -> {:ok, agent_id, agent}
      other -> other
    end
  end

  # ---- serving ----

  defp do_serve(conn, agent_id, site_name, raw_path, mode) do
    req_path = clean_path(raw_path)

    cond do
      not SiteId.valid_site_name?(site_name) ->
        site_error(conn, 404, "Site not found")

      String.contains?(req_path, "..") ->
        site_error(conn, 400, "Invalid path")

      mode == :host and req_path == SiteOgImage.path() ->
        serve_default_og_image(conn, agent_id, site_name)

      # Root /_* paths are private website control state. Endpoint dispatches
      # /_api and /_api/* before static serving; everything else reserved here,
      # including _api.json, drafts, and automatic version snapshots, is never
      # exposed as a static file.
      req_path == "/_" or String.starts_with?(req_path, "/_") ->
        site_error(conn, 404, "Not found")

      true ->
        case SiteFiles.resolve(agent_id, site_name, req_path) do
          {:ok, file} -> serve_resolved(conn, agent_id, site_name, file, mode)
          {:error, :not_found} -> site_error(conn, 404, "Not found")
          {:error, _} -> site_error(conn, 500, "Internal server error")
        end
    end
  end

  defp serve_default_og_image(conn, agent_id, site_name) do
    with :ok <- SalixAgent.Browser.capture_access(Ids.tenant_id_from_agent!(agent_id)),
         {:ok, version} <- SiteFiles.resolve(agent_id, site_name, :image) do
      etag = ~s("#{version}")

      if etag_matches?(get_req_header(conn, "if-none-match"), etag) do
        conn |> put_og_image_headers(etag) |> send_resp(304, "")
      else
        case SiteOgImage.fetch(agent_id, site_name, version) do
          {:ok, image} ->
            conn
            |> put_resp_header("content-type", "image/jpeg")
            |> put_og_image_headers(etag)
            |> send_resp(200, image)

          {:error, reason} ->
            image_error(conn, reason)
        end
      end
    else
      {:error, reason} -> image_error(conn, reason)
    end
  end

  defp image_error(conn, reason)
       when reason in [
              :not_found,
              :browser_disabled,
              :browser_not_configured,
              :browser_capture_restricted
            ],
       do: site_error(conn, 404, "Not found")

  defp image_error(conn, _reason) do
    conn
    |> put_resp_header("retry-after", SiteOgImage.retry_after_seconds())
    |> site_error(503, "Preview image unavailable")
  end

  defp put_og_image_headers(conn, etag) do
    conn
    |> put_resp_header("cache-control", "no-cache")
    |> put_resp_header("etag", etag)
  end

  defp serve_resolved(conn, agent_id, site_name, file, mode) do
    content_type = content_type(file.path)
    html? = html_content_type?(content_type)
    unless html?, do: SiteFiles.finish(file, false)

    if not_modified?(conn, content_type, file.entry) do
      conn |> put_cache_headers(content_type, file.entry) |> send_resp(304, "")
    else
      # Keep the bytes and validators on the same immutable manifest entry.
      {:ok, stream, size} = Blob.stream(agent_id, file.entry["ref"])

      conn =
        conn
        |> put_resp_header("content-type", content_type)
        |> put_cache_headers(content_type, file.entry)

      if html? do
        {favicon, default} = tenant_site_branding(agent_id)

        image = fn authored? ->
          file = SiteFiles.finish(file, not authored?)
          unless authored?, do: page_image(conn, agent_id, site_name, file, default, mode)
        end

        stream_html_response(
          conn,
          stream,
          size,
          favicon,
          image,
          page_url(conn, agent_id, site_name, mode)
        )
      else
        stream_response(conn, stream, size)
      end
    end
  end

  defp stream_response(conn, stream, size) do
    conn
    |> put_resp_header("content-length", Integer.to_string(size))
    |> send_chunked(200)
    |> stream_chunks(stream)
  end

  defp stream_chunks(conn, stream) do
    Enum.reduce_while(stream, conn, fn piece, conn ->
      case Plug.Conn.chunk(conn, IO.iodata_to_binary(piece)) do
        {:ok, conn} -> {:cont, conn}
        {:error, _reason} -> {:halt, conn}
      end
    end)
  end

  defp stream_html_response(conn, stream, size, favicon_url, page_image, page_url) do
    state =
      Enum.reduce_while(
        stream,
        %{
          conn: conn,
          prefix: "",
          sent?: false,
          size: size,
          favicon_url: favicon_url,
          page_image: page_image,
          page_url: page_url
        },
        &stream_html_chunk/2
      )

    if state.sent? do
      state.conn
    else
      decorated = decorate_html_prefix(state.prefix, state)

      case state.conn
           |> start_length_stream(byte_size(decorated))
           |> maybe_chunk(decorated) do
        {:ok, conn} -> conn
        {:error, _reason} -> state.conn
      end
    end
  end

  defp stream_html_chunk(piece, %{sent?: true, conn: conn} = state) do
    case Plug.Conn.chunk(conn, IO.iodata_to_binary(piece)) do
      {:ok, conn} -> {:cont, %{state | conn: conn}}
      {:error, _reason} -> {:halt, state}
    end
  end

  defp stream_html_chunk(piece, state) do
    body = state.prefix <> IO.iodata_to_binary(piece)

    if byte_size(body) < @html_decoration_scan_bytes do
      {:cont, %{state | prefix: body}}
    else
      <<prefix::binary-size(@html_decoration_scan_bytes), rest::binary>> = body
      decorated = decorate_html_prefix(prefix, state)
      length = state.size + byte_size(decorated) - byte_size(prefix)
      conn = start_length_stream(state.conn, length)

      case Plug.Conn.chunk(conn, decorated) do
        {:ok, conn} ->
          case maybe_chunk(conn, rest) do
            {:ok, conn} -> {:cont, %{conn: conn, sent?: true}}
            {:error, _reason} -> {:halt, %{state | conn: conn, prefix: "", sent?: true}}
          end

        {:error, _reason} ->
          {:halt, state}
      end
    end
  end

  defp maybe_chunk(conn, ""), do: {:ok, conn}
  defp maybe_chunk(conn, piece), do: Plug.Conn.chunk(conn, piece)

  defp start_length_stream(conn, length) do
    conn
    |> put_resp_header("content-length", Integer.to_string(length))
    |> send_chunked(200)
  end

  defp decorate_html_prefix(prefix, state) do
    case :unicode.characters_to_binary(prefix, :utf8, :utf8) do
      valid when is_binary(valid) ->
        decorate_valid_html(valid, state)

      {:incomplete, valid, tail} ->
        decorate_valid_html(valid, state) <> tail

      {:error, _, _} ->
        prefix
    end
  end

  defp decorate_valid_html(valid, state) do
    offset = if String.starts_with?(valid, <<0xEF, 0xBB, 0xBF>>), do: 3, else: 0

    head =
      scan_head(valid, offset, %{
        offset: offset,
        names: MapSet.new(),
        title: nil,
        description: nil
      })

    image = state.page_image.(MapSet.member?(head.names, "og:image"))
    tags = site_html_decoration_tags(head, state.favicon_url, image, state.page_url)
    inject_html_head(valid, head.offset, tags)
  end

  # Keep byte offsets into the original prefix. Skip comments and raw text so
  # a string containing "<head>" or "</head>" cannot move the insertion point.
  @head_token ~r/<!--.*?(?:-->|\z)|<(script|style|title)(?=[\s>])(?:[^>"']++|"[^"]*"|'[^']*')*>(.*?)(?:<\/\1\s*>|\z)|<([\/!\w:-]+)(?:[^>"']++|"[^"]*"|'[^']*')*>/is
  @attribute ~r/\s+([^\s=\/>]+)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+))/i

  defp scan_head(html, start, head) do
    case Regex.run(@head_token, html, offset: start, return: :index) do
      nil ->
        head

      [{pos, len} | captures] ->
        next = pos + len

        case captures do
          [raw, text] ->
            if String.downcase(:binary.part(html, raw), :ascii) == "title" do
              scan_head(html, next, %{head | title: attribute_text(:binary.part(html, text))})
            else
              scan_head(html, next, head)
            end

          [_, _, tag] ->
            case String.downcase(:binary.part(html, tag), :ascii) do
              name when name in ["body", "/head", "/html"] ->
                head

              name when name in ["head", "html", "!doctype"] ->
                scan_head(html, next, %{head | offset: next})

              "meta" ->
                scan_head(html, next, read_meta(head, binary_part(html, pos, len)))

              _ ->
                scan_head(html, next, head)
            end

          [] ->
            scan_head(html, next, head)
        end
    end
  end

  defp read_meta(head, tag) do
    attrs =
      Regex.scan(@attribute, tag)
      |> Map.new(fn [_, key | values] -> {String.downcase(key, :ascii), List.last(values)} end)

    case trimmed(attrs["content"]) do
      nil ->
        head

      content ->
        name = String.downcase(attrs["name"] || "", :ascii)
        property = String.downcase(attrs["property"] || "", :ascii)
        names = head.names |> MapSet.put(name) |> MapSet.put(property)

        description =
          if name == "description", do: attribute_text(content), else: head.description

        %{head | names: names, description: description}
    end
  end

  # ---- conditional requests / headers ----

  defp not_modified?(conn, content_type, entry) do
    if html_content_type?(content_type) do
      false
    else
      case get_req_header(conn, "if-none-match") do
        [] -> not_modified_since?(conn, entry)
        values -> etag_matches?(values, entry_etag(entry))
      end
    end
  end

  defp not_modified_since?(conn, entry) do
    with ts when is_integer(ts) <- entry["modified_at"],
         [ims | _] <- get_req_header(conn, "if-modified-since"),
         {:ok, since} <- parse_http_date(ims) do
      ts <= since
    else
      _ -> false
    end
  end

  defp etag_matches?(_values, nil), do: false

  defp etag_matches?(values, etag) do
    Enum.any?(values, fn value ->
      value
      |> String.split(",")
      |> Enum.any?(fn candidate -> String.trim(candidate) in ["*", etag] end)
    end)
  end

  defp entry_etag(%{"hash" => hash}) when is_binary(hash), do: ~s("#{hash}")
  defp entry_etag(_entry), do: nil

  defp put_cache_headers(conn, content_type, entry) do
    conn = put_resp_header(conn, "cache-control", "no-cache")

    if html_content_type?(content_type) do
      conn
    else
      conn =
        case entry_etag(entry) do
          nil -> conn
          etag -> put_resp_header(conn, "etag", etag)
        end

      case entry["modified_at"] do
        ts when is_integer(ts) -> put_resp_header(conn, "last-modified", http_date(ts))
        _ -> conn
      end
    end
  end

  defp html_content_type?(content_type), do: String.starts_with?(content_type, "text/html")

  defp http_date(unix) do
    unix
    |> DateTime.from_unix!()
    |> Calendar.strftime("%a, %d %b %Y %H:%M:%S GMT")
  end

  defp parse_http_date(value) do
    case :httpd_util.convert_request_date(String.to_charlist(value)) do
      :bad_date ->
        :error

      erl_dt ->
        {:ok, erl_dt |> :calendar.datetime_to_gregorian_seconds() |> Kernel.-(62_167_219_200)}
    end
  end

  @doc false
  def content_type(path) do
    ext = String.downcase(Path.extname(path))

    case Map.fetch(@mime_types, ext) do
      {:ok, type} ->
        type

      :error ->
        # Approximate Go's /etc/mime.types lookup with the MIME library.
        case ext do
          "." <> rest ->
            case MIME.type(rest) do
              "application/octet-stream" -> "application/octet-stream"
              "text/" <> _ = type -> type <> "; charset=utf-8"
              type -> type
            end

          _ ->
            "application/octet-stream"
        end
    end
  end

  # ---- path cleaning ----

  defp clean_path(path) do
    cleaned =
      path
      |> String.split("/")
      |> Enum.reduce([], fn
        "", acc -> acc
        ".", acc -> acc
        "..", [] -> []
        "..", [_ | rest] -> rest
        seg, acc -> [seg | acc]
      end)
      |> Enum.reverse()
      |> Enum.join("/")

    "/" <> cleaned
  end

  # ---- error pages ----

  @doc false
  def site_error(conn, status, message) do
    body =
      "<!doctype html><html><head><title>#{status} #{message}</title></head>" <>
        "<body><h1>#{status} #{message}</h1></body></html>"

    conn
    |> put_resp_content_type("text/html")
    |> send_resp(status, body)
  end

  # ---- HTML decoration ----

  defp tenant_site_branding(agent_id) do
    with {:ok, tenant} <- Tenants.get(Ids.tenant_id_from_agent!(agent_id)),
         {:ok, config} <- Jason.decode(tenant["config"] || "{}") do
      {trimmed(config["favicon_url"]), trimmed(config["default_og_image_url"])}
    else
      _ -> {nil, nil}
    end
  end

  defp page_url(conn, agent_id, site_name, :host),
    do: SiteId.site_url(agent_id, site_name) <> clean_path(conn.request_path)

  defp page_url(conn, _agent_id, _site_name, :path),
    do: absolute_url(conn, clean_path(conn.request_path))

  defp page_image(conn, agent, site, file, default, mode) do
    cond do
      file.thumbnail ->
        %{url: site_path_url(conn, agent, site, file.thumbnail, mode)}

      mode == :host and is_binary(file.version) and SiteOgImage.available?(agent) ->
        SiteOgImage.warm(agent, site, file.version)
        %{url: SiteId.site_url(agent, site) <> SiteOgImage.url(file.version), screenshot: true}

      url = default_image_url(conn, agent, site, default, mode) ->
        %{url: url}

      true ->
        nil
    end
  end

  defp site_path_url(_conn, agent, site, path, :host), do: SiteId.site_url(agent, site) <> path

  defp site_path_url(conn, agent, site, path, :path),
    do: absolute_url(conn, "/site/" <> URI.encode(agent) <> "/" <> URI.encode(site) <> path)

  defp default_image_url(_conn, _agent, _site, nil, _mode), do: nil
  defp default_image_url(conn, _agent, _site, url, :path), do: absolute_url(conn, url)

  defp default_image_url(_conn, agent, site, url, :host),
    do: SiteId.site_url(agent, site) |> URI.merge(url) |> URI.to_string()

  # Absolute refs pass through; relative refs resolve against the request
  # scheme/host (X-Forwarded-* aware).
  defp absolute_url(conn, ref) do
    ref = String.trim(ref)

    cond do
      ref == "" ->
        nil

      match?(%URI{scheme: scheme} when is_binary(scheme), URI.parse(ref)) ->
        ref

      String.starts_with?(ref, "//") ->
        request_scheme(conn) <> ":" <> ref

      true ->
        ref = if String.starts_with?(ref, "/"), do: ref, else: "/" <> ref
        request_scheme(conn) <> "://" <> request_host(conn) <> ref
    end
  end

  defp request_scheme(conn) do
    case first_forwarded(conn, "x-forwarded-proto") do
      nil -> Atom.to_string(conn.scheme || :http)
      proto -> proto
    end
  end

  defp request_host(conn) do
    case first_forwarded(conn, "x-forwarded-host") do
      nil ->
        host = conn.host || "localhost"
        if conn.port in [80, 443, nil], do: host, else: "#{host}:#{conn.port}"

      host ->
        host
    end
  end

  defp first_forwarded(conn, header) do
    case get_req_header(conn, header) do
      [value | _] ->
        case value |> String.split(",") |> List.first() |> String.trim() do
          "" -> nil
          first -> first
        end

      _ ->
        nil
    end
  end

  defp site_html_decoration_tags(head, favicon_url, page_image, page_url) do
    []
    |> maybe_add_favicon(favicon_url)
    |> maybe_add_og_tags(head, page_image, page_url)
    |> Enum.reverse()
    |> Enum.join("")
  end

  defp maybe_add_favicon(tags, nil), do: tags

  defp maybe_add_favicon(tags, favicon_url),
    do: [~s(<link rel="icon" href="#{html_escape(favicon_url)}">\n) | tags]

  defp maybe_add_og_tags(tags, _head, nil, _page_url), do: tags

  defp maybe_add_og_tags(tags, head, page_image, page_url) do
    image = html_escape(page_image.url)

    missing =
      [
        {"property", "og:title", head.title},
        {"property", "og:description", head.description},
        {"property", "og:url", html_escape(page_url)},
        {"property", "og:type", "website"},
        {"name", "twitter:image", image},
        {"name", "twitter:card", "summary_large_image"}
      ]
      |> Enum.reject(fn {_attr, name, content} ->
        is_nil(content) or MapSet.member?(head.names, name)
      end)

    [{"property", "og:image", image}]
    |> Kernel.++(screenshot_tags(page_image))
    |> Kernel.++(missing)
    |> Enum.reduce(tags, fn {attr, name, content}, tags ->
      [~s(<meta #{attr}="#{name}" content="#{content}">\n) | tags]
    end)
  end

  # Facebook shows an image on the first share only when it knows the size.
  defp screenshot_tags(%{screenshot: _}) do
    {width, height} = SalixAgent.Browser.capture_size()

    [
      {"property", "og:image:type", "image/jpeg"},
      {"property", "og:image:width", width},
      {"property", "og:image:height", height}
    ]
  end

  defp screenshot_tags(_page_image), do: []

  # Both values are already HTML text. Only a quote can break out of the attribute.
  defp attribute_text(text) do
    case text |> String.split() |> Enum.join(" ") do
      "" -> nil
      text -> String.replace(text, "\"", "&quot;")
    end
  end

  defp inject_html_head(body, _offset, ""), do: body

  defp inject_html_head(body, offset, tags) do
    <<before_head::binary-size(^offset), rest::binary>> = body
    before_head <> tags <> rest
  end

  defp trimmed(value) when is_binary(value) do
    value = String.trim(value)
    if value == "", do: nil, else: value
  end

  defp trimmed(_), do: nil

  defp html_escape(value) do
    value
    |> String.replace("&", "&amp;")
    |> String.replace("\"", "&quot;")
    |> String.replace("<", "&lt;")
    |> String.replace(">", "&gt;")
  end
end
