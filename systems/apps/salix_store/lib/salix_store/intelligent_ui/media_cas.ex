defmodule SalixStore.IntelligentUI.MediaCAS do
  @moduledoc """
  Server-side SSRF-protected, content-addressed (CAS) avatar and media cache
  with short-lived HMAC-SHA256 signed paths for Comma Intelligent UI.

  Unified 3A/3B signed CAS contract:
  - Signed HTTP path (zero query, pure `[0-9A-Za-z._/-]`):
    `/v1/comma/cas/ui/v1.<sha256>.<ext>.<exp>.<sig>`
  - Stable persistent CAS reference (single colon, pure `[0-9A-Za-z._/-]`):
    `cas:<sha256>.<ext>`

  Security invariants:
  - Strict `https://` only, no userinfo, default port (443) only, bounded URL length.
  - DNS-pinned connections via `SalixStore.Net.PublicHostPolicy` (rejects loopback,
    RFC 1918 private, link-local/metadata, CGNAT, reserved, IPv6-embedded private,
    single-label internal hostnames, and internal suffixes).
  - Zero redirects followed (`redirect: false`) to prevent redirect-based SSRF.
  - No arbitrary-domain favicon scraping (URI-decoded basename/segment check blocks
    all `favicon.*` and `apple-touch-icon*` paths).
  - Strict raster MIME whitelist (`image/png`, `image/jpeg`, `image/webp`, `image/gif`,
    `image/avif`) paired with strict binary magic-byte verification (rejects SVG/HTML,
    truncated PNG headers, GIF/HTML polyglots, and HEIC masquerading as AVIF).
  - Bounded streaming download (`<= 2 MiB`) checked BEFORE buffering, with
    `compressed: false`, `"accept-encoding" => "identity"`, and a hard total deadline.
  """

  alias SalixStore.{Keys, S3}
  alias SalixStore.Net.PublicHostPolicy

  @key_context "comma-intelligent-ui-media-cas-v1"
  @max_url_bytes 2_048
  @max_bytes 2 * 1024 * 1024
  @timeout_ms 5_000
  @default_ttl_seconds 900
  @min_ttl_seconds 60
  @max_ttl_seconds 3_600
  @default_bucket_seconds 300
  @max_auto_ingest_per_card 8
  @digest_re ~r/\A[0-9a-f]{64}\z/
  @cas_ref_re ~r/\Acas:([0-9a-f]{64})\.(png|jpg|webp|gif|avif)\z/
  @signed_path_re ~r/\A\/v1\/comma\/cas\/ui\/v1\.([0-9a-f]{64})\.(png|jpg|webp|gif|avif)\.(\d+)\.([A-Za-z0-9_-]{16,128})\z/

  @mime_to_ext %{
    "image/png" => "png",
    "image/jpeg" => "jpg",
    "image/webp" => "webp",
    "image/gif" => "gif",
    "image/avif" => "avif"
  }

  @ext_to_mime %{
    "png" => "image/png",
    "jpg" => "image/jpeg",
    "webp" => "image/webp",
    "gif" => "image/gif",
    "avif" => "image/avif"
  }

  @allowed_mimes Map.keys(@mime_to_ext)
  @accept_header Enum.join(@allowed_mimes, ", ")
  @polyglot_markers ["<script", "<svg", "<!doctype", "<html"]

  @type media_result :: %{
          digest: String.t(),
          ext: String.t(),
          content_type: String.t(),
          size: non_neg_integer(),
          cas_ref: String.t(),
          path: String.t(),
          expires_at: integer()
        }

  @doc "Maximum allowed media payload size in bytes (2 MiB)."
  @spec max_bytes() :: pos_integer()
  def max_bytes, do: @max_bytes

  @doc "Allowed image MIME types (SVG and HTML are strictly excluded)."
  @spec allowed_mime_types() :: [String.t()]
  def allowed_mime_types, do: @allowed_mimes

  @doc """
  Fetches an external HTTPS avatar/media URL with SSRF, redirect, compression,
  total-deadline, and streaming size-cap protection, validates MIME type and
  magic bytes, stores it in CAS S3, and returns stable `cas:<sha256>.<ext>` plus
  a short-lived signed `/v1/comma/cas/ui/v1.<sha256>.<ext>.<exp>.<sig>` path.
  """
  @spec ingest_url(String.t(), keyword()) :: {:ok, media_result()} | {:error, term()}
  def ingest_url(url, opts \\ [])

  def ingest_url(url, opts) when is_binary(url) and is_list(opts) do
    total_timeout_ms =
      case Keyword.get(opts, :total_timeout_ms, @timeout_ms) do
        ms when is_integer(ms) and ms > 0 -> min(ms, @timeout_ms)
        _ -> @timeout_ms
      end

    with {:ok, uri} <- validate_source_url(url) do
      case SystemsClock.run_bounded(
             fn ->
               with {:ok, target} <- resolve_pinned_target(uri, opts),
                    {:ok, mime, body} <- fetch_bounded_image(target, opts, total_timeout_ms) do
                 put_bytes(body, mime, opts)
               end
             end,
             total_timeout_ms
           ) do
        {:ok, result} -> result
        :timeout -> {:error, :timeout}
        {:exit, reason} -> {:error, {:transport, reason}}
      end
    end
  end

  def ingest_url(_url, _opts), do: {:error, :invalid_url}

  @doc """
  Validates raw image bytes against the MIME whitelist, strict magic bytes, and
  2 MiB size cap, writes them immutably to CAS S3, and returns a short-lived
  signed `/v1/comma/cas/ui/v1.<sha256>.<ext>.<exp>.<sig>` path.
  """
  @spec put_bytes(binary(), String.t(), keyword()) :: {:ok, media_result()} | {:error, term()}
  def put_bytes(body, content_type, opts \\ [])

  def put_bytes(body, content_type, opts)
      when is_binary(body) and is_binary(content_type) and is_list(opts) do
    mime = normalize_mime(content_type)

    with {:ok, ext} <- fetch_allowed_ext(mime),
         :ok <- validate_size(body),
         :ok <- validate_magic_bytes(body, mime),
         digest = sha256_hex(body),
         key = Keys.intelligent_ui_cas_media(digest, ext),
         {:ok, _} <- S3.put(key, body, content_type: mime),
         {:ok, path, expires_at} <- sign_path(digest, ext, opts) do
      {:ok,
       %{
         digest: digest,
         ext: ext,
         content_type: mime,
         size: byte_size(body),
         cas_ref: "cas:#{digest}.#{ext}",
         path: path,
         expires_at: expires_at
       }}
    end
  end

  def put_bytes(_body, _content_type, _opts), do: {:error, :invalid_media}

  @doc """
  Produces a short-lived HMAC-SHA256 signed path:
  `/v1/comma/cas/ui/v1.<digest>.<ext>.<exp>.<sig>` (no query string).
  """
  @spec sign_path(String.t(), String.t(), keyword()) ::
          {:ok, String.t(), integer()} | {:error, term()}
  def sign_path(digest, ext, opts \\ [])

  def sign_path(digest, ext, opts)
      when is_binary(digest) and is_binary(ext) and is_list(opts) do
    with true <- Regex.match?(@digest_re, digest),
         true <- Map.has_key?(@ext_to_mime, ext),
         {:ok, key} <- signing_key(opts) do
      ttl =
        opts
        |> Keyword.get(:ttl_seconds, @default_ttl_seconds)
        |> clamp_ttl()

      now = Keyword.get(opts, :now, SystemsClock.system_time(:second))
      bucket = Keyword.get(opts, :bucket_seconds, @default_bucket_seconds)
      exp = align_expiry(now + ttl, bucket)
      sig = sign_token(key, digest, ext, exp)
      {:ok, "/v1/comma/cas/ui/v1.#{digest}.#{ext}.#{exp}.#{sig}", exp}
    else
      false -> {:error, :invalid_asset}
      {:error, _} = err -> err
    end
  end

  @doc """
  Returns a short-lived S3 presigned GET URL for an already-ingested CAS object
  when the configured S3 backend supports `presign_get/2`.
  """
  @spec presign_cas(String.t(), String.t(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def presign_cas(digest, ext, opts \\ [])

  def presign_cas(digest, ext, opts)
      when is_binary(digest) and is_binary(ext) and is_list(opts) do
    with true <- Regex.match?(@digest_re, digest),
         {:ok, mime} <- Map.fetch(@ext_to_mime, ext) do
      ttl =
        opts
        |> Keyword.get(:ttl_seconds, @default_ttl_seconds)
        |> clamp_ttl()

      S3.presign_get(Keys.intelligent_ui_cas_media(digest, ext),
        expires_in: ttl,
        content_type: mime
      )
    else
      _ -> {:error, :invalid_asset}
    end
  end

  @doc """
  Verifies a signed token `v1.<digest>.<ext>.<exp>.<sig>` and returns
  `{:ok, digest, ext, remaining_ttl}`.
  """
  @spec verify_signed_token(String.t(), keyword()) ::
          {:ok, String.t(), String.t(), pos_integer()} | {:error, atom()}
  def verify_signed_token(token, opts \\ [])

  def verify_signed_token(token, opts) when is_binary(token) and is_list(opts) do
    with {:ok, digest, ext, exp, sig_param} <- parse_signed_token(token),
         {:ok, key} <- signing_key(opts),
         expected = sign_token(key, digest, ext, exp),
         true <- byte_size(sig_param) == byte_size(expected),
         true <- :crypto.hash_equals(sig_param, expected) do
      now = Keyword.get(opts, :now, SystemsClock.system_time(:second))
      remaining = exp - now

      if remaining > 0 do
        {:ok, digest, ext, remaining}
      else
        {:error, :expired}
      end
    else
      {:error, _} = err -> err
      _ -> {:error, :invalid_signature}
    end
  end

  def verify_signed_token(_token, _opts), do: {:error, :invalid_signature}

  @doc """
  Verifies a signed token `v1.<digest>.<ext>.<exp>.<sig>` and loads bytes from CAS S3.

  Distinguishes missing objects (`{:error, :not_found}`) from storage backend
  failures (`{:error, {:storage_error, reason}}`) and missing signing config
  (`{:error, :signing_not_configured}`) so callers can map transient failures to 503.
  """
  @spec fetch_signed_token(String.t(), keyword()) ::
          {:ok, String.t(), binary(), pos_integer()} | {:error, term()}
  def fetch_signed_token(token, opts \\ []) do
    with {:ok, digest, ext, remaining_ttl} <- verify_signed_token(token, opts),
         {:ok, mime} <- Map.fetch(@ext_to_mime, ext) do
      case S3.get(Keys.intelligent_ui_cas_media(digest, ext)) do
        {:ok, %{body: body}} when is_binary(body) ->
          {:ok, mime, body, remaining_ttl}

        {:error, :not_found} ->
          {:error, :not_found}

        {:error, reason} ->
          {:error, {:storage_error, reason}}

        other ->
          {:error, {:storage_error, other}}
      end
    else
      {:error, reason} when is_atom(reason) -> {:error, reason}
      _ -> {:error, :invalid_asset}
    end
  end

  # ---- Write-time stabilization & read-time re-signing for CIR v1 payloads ----

  @doc """
  Stabilizes CAS media references in a CIR v1 payload before persistence:
  - Converts any short-lived `/v1/comma/cas/ui/v1.<digest>.<ext>.<exp>.<sig>`
    paths into stable `cas:<digest>.<ext>` references so persisted Home widgets
    do not freeze expiring tokens.
  - When `ingest_external: true` (or `:intelligent_ui_media_auto_ingest` config
    is enabled), ingests up to #{@max_auto_ingest_per_card} unique safe external
    `https://` avatar/media URLs into CAS S3 and replaces them with `cas:<digest>.<ext>`,
    gracefully falling back to the original URL on any ingest error.
  """
  @spec stabilize_cir_media(term(), keyword()) :: term()
  def stabilize_cir_media(cir, opts \\ [])

  def stabilize_cir_media(%{"format" => "cir/1"} = cir, opts) when is_list(opts) do
    state = init_stabilize_state(opts)

    {icon, state} =
      case cir["icon"] do
        val when is_binary(val) -> stabilize_url_value(val, state)
        other -> {other, state}
      end

    {nodes, state} =
      case cir["nodes"] do
        list when is_list(list) -> stabilize_nodes(list, state)
        other -> {other, state}
      end

    {data, _state} =
      case cir["data"] do
        map when is_map(map) -> stabilize_term(map, state)
        other -> {other, state}
      end

    cir
    |> then(fn c -> if is_nil(icon), do: c, else: Map.put(c, "icon", icon) end)
    |> Map.put("nodes", nodes)
    |> Map.put("data", data)
  end

  def stabilize_cir_media(other, _opts), do: other

  @doc """
  Stabilizes CAS media references inside a standalone CIR `data` map before a
  DB transaction (so no network/S3 I/O occurs under a Postgres lock).
  """
  @spec stabilize_data_media(term(), keyword()) :: term()
  def stabilize_data_media(data, opts \\ []) when is_list(opts) do
    if is_map(data) do
      {clean, _state} = stabilize_term(data, init_stabilize_state(opts))
      clean
    else
      data
    end
  end

  defp init_stabilize_state(opts) do
    ingest? =
      Keyword.get(
        opts,
        :ingest_external,
        SystemsRuntime.get_env(:salix_store, :intelligent_ui_media_auto_ingest, false) == true
      )

    %{ingest?: ingest?, opts: opts, cache: %{}, budget: @max_auto_ingest_per_card}
  end

  @doc """
  Re-signs stable `cas:<digest>.<ext>` references (and refreshes any existing
  `/v1/comma/cas/ui/v1...` paths) anywhere in a CIR v1 payload (`cir["icon"]`,
  `nodes`, and `data`) at read/projection time so persisted Home widgets never
  suffer broken images after the short TTL expires.
  """
  @spec resign_cir_media(term(), keyword()) :: term()
  def resign_cir_media(cir, opts \\ [])

  def resign_cir_media(%{"format" => "cir/1"} = cir, opts) when is_list(opts) do
    case signing_key(opts) do
      {:ok, _key} ->
        icon =
          case cir["icon"] do
            val when is_binary(val) -> resign_url_value(val, opts)
            other -> other
          end

        nodes =
          case cir["nodes"] do
            list when is_list(list) -> resign_term(list, opts)
            other -> other
          end

        data =
          case cir["data"] do
            map when is_map(map) -> resign_term(map, opts)
            other -> other
          end

        cir
        |> then(fn c -> if is_nil(icon), do: c, else: Map.put(c, "icon", icon) end)
        |> Map.put("nodes", nodes)
        |> Map.put("data", data)

      {:error, _} ->
        cir
    end
  end

  def resign_cir_media(other, _opts), do: other

  defp stabilize_nodes(nodes, state) do
    {rev, state} =
      Enum.reduce(nodes, {[], state}, fn node, {acc, st} ->
        {updated, st} = stabilize_node(node, st)
        {[updated | acc], st}
      end)

    {Enum.reverse(rev), state}
  end

  defp stabilize_node(%{"type" => type, "props" => %{} = props} = node, state)
       when type in ["Surface", "Item", "Media"] do
    {props, state} =
      case type do
        "Media" ->
          stabilize_prop_url(props, "src", state)

        _ ->
          {props, state} = stabilize_prop_url(props, "icon", state)
          stabilize_people_prop(props, state)
      end

    {Map.put(node, "props", props), state}
  end

  defp stabilize_node(node, state), do: {node, state}

  defp stabilize_prop_url(props, key, state) do
    case Map.get(props, key) do
      val when is_binary(val) ->
        {new_val, state} = stabilize_url_value(val, state)
        {Map.put(props, key, new_val), state}

      _ ->
        {props, state}
    end
  end

  defp stabilize_people_prop(%{"people" => people} = props, state) when is_list(people) do
    {rev, state} =
      Enum.reduce(people, {[], state}, fn
        %{"src" => src} = person, {acc, st} when is_binary(src) ->
          {new_src, st} = stabilize_url_value(src, st)
          {[Map.put(person, "src", new_src) | acc], st}

        entry, {acc, st} ->
          {[entry | acc], st}
      end)

    {Map.put(props, "people", Enum.reverse(rev)), state}
  end

  defp stabilize_people_prop(props, state), do: {props, state}

  defp stabilize_term(map, state) when is_map(map) do
    {map, state} =
      if Map.has_key?(map, "name") and is_binary(Map.get(map, "src")) do
        {new_src, st} = stabilize_url_value(map["src"], state)
        {Map.put(map, "src", new_src), st}
      else
        {map, state}
      end

    Enum.reduce(map, {%{}, state}, fn
      {k, v}, {acc, st} when is_binary(v) ->
        case Regex.run(@signed_path_re, v) do
          [_, digest, ext, _exp, _sig] -> {Map.put(acc, k, "cas:#{digest}.#{ext}"), st}
          nil -> {Map.put(acc, k, v), st}
        end

      {k, v}, {acc, st} when is_map(v) or is_list(v) ->
        {v2, st} = stabilize_term(v, st)
        {Map.put(acc, k, v2), st}

      {k, v}, {acc, st} ->
        {Map.put(acc, k, v), st}
    end)
  end

  defp stabilize_term(list, state) when is_list(list) do
    {rev, state} =
      Enum.reduce(list, {[], state}, fn
        item, {acc, st} when is_binary(item) ->
          case Regex.run(@signed_path_re, item) do
            [_, digest, ext, _exp, _sig] -> {["cas:#{digest}.#{ext}" | acc], st}
            nil -> {[item | acc], st}
          end

        item, {acc, st} when is_map(item) or is_list(item) ->
          {item2, st} = stabilize_term(item, st)
          {[item2 | acc], st}

        item, {acc, st} ->
          {[item | acc], st}
      end)

    {Enum.reverse(rev), state}
  end

  defp stabilize_term(other, state), do: {other, state}

  defp stabilize_url_value(val, state) do
    case Regex.run(@signed_path_re, val) do
      [_, digest, ext, _exp, _sig] ->
        {"cas:#{digest}.#{ext}", state}

      nil ->
        if state.ingest? and String.starts_with?(val, "https://") do
          case Map.fetch(state.cache, val) do
            {:ok, cached} ->
              {cached, state}

            :error when state.budget > 0 ->
              case ingest_url(val, state.opts) do
                {:ok, %{cas_ref: cas_ref}} ->
                  {cas_ref,
                   %{
                     state
                     | cache: Map.put(state.cache, val, cas_ref),
                       budget: state.budget - 1
                   }}

                {:error, _} ->
                  {val,
                   %{state | cache: Map.put(state.cache, val, val), budget: state.budget - 1}}
              end

            :error ->
              {val, state}
          end
        else
          {val, state}
        end
    end
  end

  defp resign_term(val, opts) when is_binary(val), do: resign_url_value(val, opts)

  defp resign_term(map, opts) when is_map(map) do
    Map.new(map, fn {k, v} -> {k, resign_term(v, opts)} end)
  end

  defp resign_term(list, opts) when is_list(list) do
    Enum.map(list, &resign_term(&1, opts))
  end

  defp resign_term(other, _opts), do: other

  defp resign_url_value(val, opts) do
    cond do
      match = Regex.run(@cas_ref_re, val) ->
        [_, digest, ext] = match

        case sign_path(digest, ext, opts) do
          {:ok, signed, _exp} -> signed
          _ -> val
        end

      match = Regex.run(@signed_path_re, val) ->
        [_, digest, ext, _exp, _sig] = match

        case sign_path(digest, ext, opts) do
          {:ok, signed, _exp} -> signed
          _ -> val
        end

      true ->
        val
    end
  end

  # ---- URL & SSRF validation ----

  defp validate_source_url(url) do
    trimmed = String.trim(url)

    cond do
      trimmed != url or byte_size(url) == 0 or byte_size(url) > @max_url_bytes ->
        {:error, :invalid_url}

      has_control_or_ws?(url) ->
        {:error, :invalid_url}

      true ->
        case URI.new(url) do
          {:ok, %URI{scheme: "https", host: host, userinfo: nil, port: port} = uri}
          when is_binary(host) and host != "" and port in [nil, 443] ->
            cond do
              String.contains?(host, ["\\", "@"]) ->
                {:error, :invalid_url}

              favicon_path?(uri.path) ->
                {:error, :favicon_not_supported}

              true ->
                {:ok, %{uri | fragment: nil}}
            end

          _ ->
            {:error, :invalid_url}
        end
    end
  end

  defp favicon_path?(nil), do: false

  defp favicon_path?(path) when is_binary(path) do
    decoded =
      try do
        URI.decode(path)
      rescue
        ArgumentError -> path
      end

    segments =
      decoded
      |> String.downcase()
      |> String.trim_trailing("/")
      |> String.split("/", trim: true)

    Enum.any?(segments, fn seg ->
      String.starts_with?(seg, "favicon.") or
        seg == "favicon" or
        String.starts_with?(seg, "apple-touch-icon")
    end)
  end

  defp resolve_pinned_target(%URI{host: host} = uri, opts) do
    allow_private? = Keyword.get(opts, :allow_private, false) == true
    resolver = Keyword.get(opts, :resolver, :inet)
    trimmed_host = host |> String.trim() |> String.trim_trailing(".") |> String.downcase()

    cond do
      not allow_private? and trimmed_host == "" ->
        {:error, :ssrf_blocked}

      not allow_private? and PublicHostPolicy.parse_ip_literal(trimmed_host) == :error and
          not String.contains?(trimmed_host, ".") ->
        {:error, :ssrf_blocked}

      true ->
        case PublicHostPolicy.resolve_addresses(trimmed_host,
               allow_private: allow_private?,
               resolver: resolver
             ) do
          {:ok, [address | _]} ->
            {:ok, PublicHostPolicy.pinned_target(%{uri | host: trimmed_host}, address)}

          {:error, {:blocked_name, _}} ->
            {:error, :ssrf_blocked}

          {:error, {:blocked_address, _, _}} ->
            {:error, :ssrf_blocked}

          {:error, {:unresolved, _}} ->
            {:error, :unresolved_host}
        end
    end
  end

  defp fetch_bounded_image(target, opts, total_timeout_ms) do
    deadline_ms = SystemsClock.monotonic_time(:millisecond) + total_timeout_ms

    req_opts =
      Keyword.merge(
        [
          method: :get,
          url: target.url,
          headers: %{
            "host" => target.host_header,
            "accept" => @accept_header,
            "accept-encoding" => "identity",
            "user-agent" => "Comma-MediaCAS/1"
          },
          connect_options: Keyword.put(target.connect_options, :timeout, total_timeout_ms),
          inet6: target.inet6,
          compressed: false,
          redirect: false,
          retry: false,
          decode_body: false,
          receive_timeout: total_timeout_ms,
          pool_timeout: total_timeout_ms,
          into: &collect_bounded_body(&1, &2, deadline_ms)
        ],
        Keyword.get(opts, :http_options) ||
          SystemsRuntime.get_env(:salix_store, :intelligent_ui_media_http_options, [])
      )

    case Req.request(req_opts) do
      {:ok, %Req.Response{status: status}} when status in 300..399 ->
        {:error, :redirect_blocked}

      {:ok, %Req.Response{status: 200, body: :too_large}} ->
        {:error, :too_large}

      {:ok, %Req.Response{status: 200, body: :timeout}} ->
        {:error, :timeout}

      {:ok, %Req.Response{status: 200, body: {chunks, size}} = response}
      when is_list(chunks) and is_integer(size) ->
        body = chunks |> Enum.reverse() |> IO.iodata_to_binary()
        validate_fetched_response(response, body)

      {:ok, %Req.Response{status: 200, body: body} = response} when is_binary(body) ->
        validate_fetched_response(response, body)

      {:ok, %Req.Response{status: status}} ->
        {:error, {:http_status, status}}

      {:error, reason} ->
        {:error, {:transport, reason}}
    end
  end

  defp validate_fetched_response(response, body) do
    mime = response_mime(response)

    with {:ok, _ext} <- fetch_allowed_ext(mime),
         :ok <- validate_size(body),
         :ok <- validate_magic_bytes(body, mime) do
      {:ok, mime, body}
    end
  end

  # Check byte budget and total deadline BEFORE buffering each chunk (O(n) iodata).
  defp collect_bounded_body({:data, chunk}, {request, response}, deadline_ms) do
    {chunks, size} =
      case response.body do
        {c, s} when is_list(c) and is_integer(s) -> {c, s}
        _ -> {[], 0}
      end

    now_ms = SystemsClock.monotonic_time(:millisecond)

    cond do
      is_integer(deadline_ms) and now_ms > deadline_ms ->
        {:halt, {request, %{response | body: :timeout}}}

      size + byte_size(chunk) > @max_bytes ->
        {:halt, {request, %{response | body: :too_large}}}

      true ->
        {:cont, {request, %{response | body: {[chunk | chunks], size + byte_size(chunk)}}}}
    end
  end

  defp response_mime(response) do
    case Req.Response.get_header(response, "content-type") do
      [value | _] -> normalize_mime(value)
      _ -> ""
    end
  end

  defp normalize_mime(value) when is_binary(value) do
    value |> String.split(";", parts: 2) |> hd() |> String.trim() |> String.downcase()
  end

  defp fetch_allowed_ext(mime) do
    case Map.fetch(@mime_to_ext, mime) do
      {:ok, ext} -> {:ok, ext}
      :error -> {:error, :unsupported_media_type}
    end
  end

  defp validate_size(body) when byte_size(body) == 0, do: {:error, :empty_body}
  defp validate_size(body) when byte_size(body) > @max_bytes, do: {:error, :too_large}
  defp validate_size(_body), do: :ok

  # Defense-in-depth magic-byte verification (blocks SVG/HTML, truncated PNGs,
  # GIF/HTML polyglots, and HEIC masquerading as AVIF).
  defp validate_magic_bytes(
         <<0x89, "PNG\r\n", 0x1A, "\n", 13::big-32, "IHDR", _dims::binary-size(8), _::binary>>,
         "image/png"
       ),
       do: :ok

  defp validate_magic_bytes(
         <<0xFF, 0xD8, 0xFF, marker, _rest::binary-size(8), _::binary>>,
         "image/jpeg"
       )
       when marker >= 0xC0 and marker != 0xFF,
       do: :ok

  defp validate_magic_bytes(
         <<"RIFF", riff_size::little-32, "WEBP", _chunk::binary-size(4), _::binary>>,
         "image/webp"
       )
       when riff_size >= 4,
       do: :ok

  defp validate_magic_bytes(
         <<"GIF", ver::binary-size(3), _rest::binary-size(8), _::binary>> = body,
         "image/gif"
       )
       when ver in ["87a", "89a"] do
    lower = body |> binary_part(0, min(byte_size(body), 4096)) |> String.downcase()

    if Enum.any?(@polyglot_markers, &String.contains?(lower, &1)) do
      {:error, :invalid_magic_bytes}
    else
      :ok
    end
  end

  defp validate_magic_bytes(
         <<box_size::big-32, "ftyp", major::binary-size(4), _minor::32, _::binary>> = body,
         "image/avif"
       )
       when box_size >= 16 and byte_size(body) >= box_size do
    compat_bytes = box_size - 16

    compat_brands =
      if compat_bytes >= 4 do
        for <<brand::binary-size(4) <- binary_part(body, 16, div(compat_bytes, 4) * 4)>>,
          do: brand
      else
        []
      end

    cond do
      major in ["avif", "avis"] ->
        :ok

      major == "mif1" and Enum.any?(compat_brands, &(&1 in ["avif", "avis"])) ->
        :ok

      true ->
        {:error, :invalid_magic_bytes}
    end
  end

  defp validate_magic_bytes(_body, _mime), do: {:error, :invalid_magic_bytes}

  # ---- Signing & token parsing ----

  defp parse_signed_token("v1." <> rest) do
    case String.split(rest, ".", parts: 4) do
      [digest, ext, exp_str, sig] ->
        with true <- Regex.match?(@digest_re, digest),
             true <- Map.has_key?(@ext_to_mime, ext),
             {:ok, exp} <- parse_exp(exp_str),
             true <- byte_size(sig) >= 16 and byte_size(sig) <= 128 do
          {:ok, digest, ext, exp, sig}
        else
          _ -> {:error, :invalid_asset}
        end

      _ ->
        {:error, :invalid_asset}
    end
  end

  defp parse_signed_token(_), do: {:error, :invalid_asset}

  defp parse_exp(exp) when is_integer(exp) and exp > 0, do: {:ok, exp}

  defp parse_exp(exp) when is_binary(exp) do
    case Integer.parse(exp) do
      {n, ""} when n > 0 -> {:ok, n}
      _ -> {:error, :invalid_signature}
    end
  end

  defp parse_exp(_), do: {:error, :invalid_signature}

  defp clamp_ttl(n) when is_integer(n), do: n |> max(@min_ttl_seconds) |> min(@max_ttl_seconds)
  defp clamp_ttl(_), do: @default_ttl_seconds

  defp align_expiry(raw_exp, bucket) when is_integer(bucket) and bucket > 1 do
    div(raw_exp + bucket - 1, bucket) * bucket
  end

  defp align_expiry(raw_exp, _bucket), do: raw_exp

  defp sign_token(key, digest, ext, exp) do
    payload = "v1:#{digest}.#{ext}:#{exp}"

    :crypto.mac(:hmac, :sha256, key, payload)
    |> Base.url_encode64(padding: false)
  end

  defp signing_key(opts) do
    secret =
      Keyword.get(opts, :secret) ||
        SystemsRuntime.get_env(:salix_store, :intelligent_ui_media_secret) ||
        SystemsRuntime.get_env(:comma_web, :link_preview_avatar_secret) ||
        SystemsRuntime.get_env(:comma_web, :api_token) ||
        SystemsRuntime.get_env(:salix_web, :api_token)

    if is_binary(secret) and String.trim(secret) != "" do
      {:ok, :crypto.mac(:hmac, :sha256, secret, @key_context)}
    else
      {:error, :signing_not_configured}
    end
  end

  defp sha256_hex(body), do: :crypto.hash(:sha256, body) |> Base.encode16(case: :lower)

  defp has_control_or_ws?(bin) do
    bin
    |> :binary.bin_to_list()
    |> Enum.any?(fn b -> b <= 0x20 or b == 0x7F end)
  end
end
