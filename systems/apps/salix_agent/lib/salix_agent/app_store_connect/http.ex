defmodule SalixAgent.AppStoreConnect.HTTP do
  @moduledoc """
  Shared HTTP transport, ES256 JWT authentication, bounded streaming gunzip,
  same-origin pagination, and JSON:API / validation helpers for App Store Connect.

  Security & stability invariants:
  - `deadline_ms` budget is checked before every request and retry, and passed
    down as a bounded `receive_timeout`. For GET, the deadline also bounds
    the full Req call, including pool checkout and connection setup.
  - HTTP 429 `Retry-After` on GET requests uses bounded backoff via
    `SystemsClock.sleep/1` (respecting `deadline_ms`).
  - `maybe_gunzip/2` uses `:zlib.safeInflate/2` with a hard 32 MiB output cap
    to defeat gzip bombs (`{:error, :response_too_large}`).
  - `asc_get_paginated/5` validates every `links.next` URL against the exact
    configured ASC API origin (scheme + host + port) and a max page cap to
    prevent SSRF, JWT leakage, and infinite pagination loops.
  - `validate_upload_url/1` requires `https` and rejects loopback, link-local,
    and RFC1918/ULA private IP hosts before sending presigned screenshot chunks.
  """

  alias SalixAgent.AppStoreConnect.JWT

  @default_asc_base_url "https://api.appstoreconnect.apple.com/v1"
  @default_itunes_base_url "https://itunes.apple.com"
  @default_hints_base_url "https://search.itunes.apple.com"

  @max_gunzip_bytes 32 * 1024 * 1024
  @gunzip_chunk_bytes 64 * 1024
  @default_max_pages 10
  @max_429_retries 2
  @max_retry_after_ms 2_000

  @valid_id_regex ~r/\A[A-Za-z0-9][A-Za-z0-9._-]{0,127}\z/
  @valid_country_regex ~r/\A[a-zA-Z]{2}\z/

  def max_gunzip_bytes, do: @max_gunzip_bytes

  # ---- Authenticated ASC requests ----

  @doc "Send a single authenticated App Store Connect API JSON request."
  def asc_request(credentials, method, path, query, json_body, opts) do
    with {:ok, jwt} <- JWT.sign(credentials, opts) do
      url = build_url(asc_base_url(opts), path, query)

      headers =
        [
          {"authorization", "Bearer " <> jwt},
          {"accept", "application/json"}
        ]
        |> maybe_add_content_type(json_body)

      encoded_body = if is_nil(json_body), do: nil, else: Jason.encode!(json_body)
      http_json(method, url, headers, encoded_body, opts)
    end
  end

  @doc """
  Fetch a paginated JSON:API collection from App Store Connect, following
  `links.next` only when it matches the configured ASC origin and staying
  within `opts[:max_pages]` (default `10`).

  Returns `{:ok, %{"data" => [...], "included" => [...], "meta" => ...}}`.
  """
  def asc_get_paginated(credentials, path, query, opts \\ []) do
    max_pages = clamp_int(Keyword.get(opts, :max_pages), @default_max_pages, 1, 50)
    base = asc_base_url(opts)

    with {:ok, jwt} <- JWT.sign(credentials, opts) do
      headers = [
        {"authorization", "Bearer " <> jwt},
        {"accept", "application/json"}
      ]

      first_url = build_url(base, path, query)
      fetch_pages(first_url, base, headers, opts, 1, max_pages, [], [], %{})
    end
  end

  defp fetch_pages(url, base, headers, opts, page, max_pages, acc_data, acc_inc, last_meta) do
    with {:ok, resp} <- http_json(:get, url, headers, nil, opts) do
      data = acc_data ++ List.wrap(Map.get(resp, "data"))
      included = acc_inc ++ List.wrap(Map.get(resp, "included"))
      meta = Map.get(resp, "meta", last_meta)
      next_url = get_in(resp, ["links", "next"])

      cond do
        not is_binary(next_url) or String.trim(next_url) == "" ->
          {:ok, %{"data" => data, "included" => included, "meta" => meta}}

        page >= max_pages ->
          {:ok,
           %{
             "data" => data,
             "included" => included,
             "meta" => Map.put(meta || %{}, "truncated_pages", true)
           }}

        true ->
          case validate_pagination_url(next_url, base) do
            {:ok, safe_next} ->
              fetch_pages(
                safe_next,
                base,
                headers,
                opts,
                page + 1,
                max_pages,
                data,
                included,
                meta
              )

            {:error, reason} ->
              {:error, reason}
          end
      end
    end
  end

  @doc "Validate that a pagination `links.next` URL shares the exact origin of `base_url`."
  def validate_pagination_url(next_url, base_url)
      when is_binary(next_url) and is_binary(base_url) do
    next_uri = URI.parse(String.trim(next_url))
    base_uri = URI.parse(String.trim(base_url))

    cond do
      next_uri.scheme not in ["https", "http"] ->
        {:error, :invalid_pagination_url}

      base_uri.scheme == "https" and next_uri.scheme != "https" ->
        {:error, :invalid_pagination_url}

      next_uri.scheme != base_uri.scheme ->
        {:error, :invalid_pagination_url}

      not is_binary(next_uri.host) or next_uri.host == "" ->
        {:error, :invalid_pagination_url}

      String.downcase(next_uri.host) != String.downcase(base_uri.host || "") ->
        {:error, :invalid_pagination_url}

      effective_port(next_uri) != effective_port(base_uri) ->
        {:error, :invalid_pagination_url}

      is_binary(next_uri.userinfo) and next_uri.userinfo != "" ->
        {:error, :invalid_pagination_url}

      true ->
        {:ok, String.trim(next_url)}
    end
  end

  def validate_pagination_url(_, _), do: {:error, :invalid_pagination_url}

  @doc """
  Validate a presigned upload chunk URL from Apple's `uploadOperations`.
  Requires `https` and rejects loopback, link-local, and private IP hosts.
  """
  def validate_upload_url(url) when is_binary(url) do
    trimmed = String.trim(url)
    uri = URI.parse(trimmed)

    cond do
      uri.scheme != "https" ->
        {:error, :invalid_upload_url}

      not is_binary(uri.host) or uri.host == "" ->
        {:error, :invalid_upload_url}

      is_binary(uri.userinfo) and uri.userinfo != "" ->
        {:error, :invalid_upload_url}

      private_or_loopback_host?(uri.host) ->
        {:error, :invalid_upload_url}

      true ->
        {:ok, trimmed}
    end
  end

  def validate_upload_url(_), do: {:error, :invalid_upload_url}

  defp private_or_loopback_host?(host) do
    down =
      host
      |> String.trim()
      |> String.downcase()
      |> String.trim_leading("[")
      |> String.trim_trailing("]")

    cond do
      down in ["localhost", "0.0.0.0", "::", "::1"] or String.ends_with?(down, ".localhost") or
        String.ends_with?(down, ".local") or String.ends_with?(down, ".internal") ->
        true

      true ->
        case :inet.parse_address(String.to_charlist(down)) do
          {:ok, {127, _, _, _}} -> true
          {:ok, {10, _, _, _}} -> true
          {:ok, {0, _, _, _}} -> true
          {:ok, {169, 254, _, _}} -> true
          {:ok, {172, b, _, _}} when b >= 16 and b <= 31 -> true
          {:ok, {192, 168, _, _}} -> true
          {:ok, {100, b, _, _}} when b >= 64 and b <= 127 -> true
          {:ok, {0, 0, 0, 0, 0, 0, 0, 0}} -> true
          {:ok, {0, 0, 0, 0, 0, 0, 0, 1}} -> true
          {:ok, {0, 0, 0, 0, 0, 0xFFFF, _, _}} -> true
          {:ok, {a, _, _, _, _, _, _, _}} when a >= 0xFC00 and a <= 0xFDFF -> true
          {:ok, {a, _, _, _, _, _, _, _}} when a >= 0xFE80 and a <= 0xFEBF -> true
          _ -> false
        end
    end
  end

  defp effective_port(%URI{port: port}) when is_integer(port), do: port
  defp effective_port(%URI{scheme: "https"}), do: 443
  defp effective_port(%URI{scheme: "http"}), do: 80
  defp effective_port(_), do: nil

  # ---- Raw & JSON HTTP execution with deadline & bounded 429 backoff ----

  def http_json(method, url, headers, body, opts) do
    with {:ok, raw_body} <- http_raw(method, url, headers, body, opts) do
      decode_json_body(raw_body)
    end
  end

  def http_raw(method, url, headers, body, opts) do
    max_retries =
      if method == :get and Keyword.get(opts, :retry_429, true) do
        clamp_int(Keyword.get(opts, :max_429_retries), @max_429_retries, 0, 3)
      else
        0
      end

    do_http_raw(method, url, headers, body, opts, 0, max_retries)
  end

  defp do_http_raw(method, url, headers, body, opts, attempt, max_retries) do
    case apply_deadline(opts) do
      {:error, :deadline_exceeded} ->
        {:error, :deadline_exceeded}

      {:ok, bounded_opts} ->
        case dispatch_http(method, url, headers, body, bounded_opts) do
          {:ok, %{status: status, body: resp_body}} when status in 200..299 ->
            {:ok, resp_body}

          {:ok, %{status: 401}} ->
            {:error, :unauthorized}

          {:ok, %{status: 403}} ->
            {:error, :forbidden}

          {:ok, %{status: 404}} ->
            {:error, :not_found}

          {:ok, %{status: 409, body: resp_body}} ->
            {:error, {:conflict, extract_apple_error(resp_body)}}

          {:ok, %{status: 429} = resp} ->
            maybe_retry_429(resp, method, url, headers, body, opts, attempt, max_retries)

          {:ok, %{status: status, body: resp_body}} ->
            {:error, {:http_error, status, extract_apple_error(resp_body)}}

          {:error, reason} ->
            {:error, {:transport_error, reason}}
        end
    end
  rescue
    error -> {:error, {:transport_error, error}}
  end

  defp maybe_retry_429(resp, method, url, headers, body, opts, attempt, max_retries) do
    delay_ms = parse_retry_after_ms(Map.get(resp, :headers))

    if attempt < max_retries and is_integer(delay_ms) and delay_ms >= 0 and
         within_deadline?(opts, delay_ms) do
      if delay_ms > 0, do: SystemsClock.sleep(delay_ms)
      do_http_raw(method, url, headers, body, opts, attempt + 1, max_retries)
    else
      {:error, :rate_limited}
    end
  end

  defp parse_retry_after_ms(headers) when is_list(headers) do
    Enum.find_value(headers, fn
      {k, v} when is_binary(k) ->
        if String.downcase(k) == "retry-after", do: parse_retry_after_value(v), else: nil

      _ ->
        nil
    end)
  end

  defp parse_retry_after_ms(headers) when is_map(headers) do
    Enum.find_value(headers, fn {k, v} ->
      if String.downcase(to_string(k)) == "retry-after", do: parse_retry_after_value(v), else: nil
    end)
  end

  defp parse_retry_after_ms(_), do: nil

  defp parse_retry_after_value([first | _]), do: parse_retry_after_value(first)

  defp parse_retry_after_value(val) when is_binary(val) do
    case Integer.parse(String.trim(val)) do
      {secs, ""} when secs > 0 -> min(secs * 1_000, @max_retry_after_ms)
      _ -> nil
    end
  end

  defp parse_retry_after_value(secs) when is_integer(secs) and secs > 0,
    do: min(secs * 1_000, @max_retry_after_ms)

  defp parse_retry_after_value(_), do: nil

  defp within_deadline?(opts, delay_ms) do
    case Keyword.get(opts, :deadline_ms) do
      deadline when is_integer(deadline) ->
        deadline - SystemsClock.monotonic_time(:millisecond) > delay_ms + 50

      _ ->
        true
    end
  end

  def apply_deadline(opts) do
    case Keyword.get(opts, :deadline_ms) do
      deadline when is_integer(deadline) ->
        remaining = deadline - SystemsClock.monotonic_time(:millisecond)

        if remaining <= 0 do
          {:error, :deadline_exceeded}
        else
          cap = Keyword.get(opts, :receive_timeout, 20_000)
          {:ok, Keyword.put(opts, :receive_timeout, min(remaining, cap))}
        end

      _ ->
        {:ok, opts}
    end
  end

  def dispatch_http(method, url, headers, body, opts) do
    adapter =
      Keyword.get(opts, :http_client) || SystemsRuntime.get_env(:salix_agent, :asc_http_client)

    cond do
      is_function(adapter, 1) ->
        adapter.(%{method: method, url: url, headers: headers, body: body, opts: opts})

      is_atom(adapter) and not is_nil(adapter) ->
        adapter.request(method, url, headers, body, opts)

      true ->
        request = [
          method: method,
          url: url,
          headers: headers,
          body: body,
          retry: false,
          redirect: false,
          decode_body: false,
          receive_timeout: Keyword.get(opts, :receive_timeout, 20_000)
        ]

        request_with_deadline(method, request, opts[:deadline_ms])
    end
  end

  # A receive timeout alone does not cover pool checkout and connection setup.
  defp request_with_deadline(:get, request, deadline) when is_integer(deadline) do
    remaining = deadline - SystemsClock.monotonic_time(:millisecond)

    if remaining > 0 do
      case SystemsClock.run_bounded(fn -> Req.request(request) end, remaining) do
        {:ok, response} -> response
        {:exit, reason} -> {:error, reason}
        :timeout -> {:error, :deadline_exceeded}
      end
    else
      {:error, :deadline_exceeded}
    end
  end

  defp request_with_deadline(_, request, _), do: Req.request(request)

  # ---- Bounded streaming gunzip (defeats gzip bombs) ----

  @doc """
  Decompress a gzip binary using bounded streaming `:zlib.safeInflate/2` with a
  hard output limit (`max_bytes`, default 32 MiB). Passes through non-gzip text
  if within `max_bytes`. Returns `{:error, :response_too_large}` if exceeded.
  """
  def maybe_gunzip(data, max_bytes \\ @max_gunzip_bytes)

  def maybe_gunzip(<<0x1F, 0x8B, _rest::binary>> = gz, max_bytes)
      when is_integer(max_bytes) and max_bytes > 0 do
    gunzip_bounded(gz, max_bytes)
  end

  def maybe_gunzip(text, max_bytes) when is_binary(text) and is_integer(max_bytes) do
    if byte_size(text) > max_bytes do
      {:error, :response_too_large}
    else
      {:ok, text}
    end
  end

  def maybe_gunzip(_, _), do: {:error, :invalid_response}

  defp gunzip_bounded(gz, max_bytes) do
    z = :zlib.open()

    try do
      :zlib.inflateInit(z, 31)
      inflate_chunks(z, gz, max_bytes, 0, [])
    rescue
      _ -> {:error, :invalid_gzip}
    catch
      _, _ -> {:error, :invalid_gzip}
    after
      try do
        :zlib.close(z)
      rescue
        _ -> :ok
      catch
        _, _ -> :ok
      end
    end
  end

  defp inflate_chunks(z, <<>>, _max_bytes, _total, acc) do
    :ok = :zlib.inflateEnd(z)
    {:ok, acc |> Enum.reverse() |> IO.iodata_to_binary()}
  end

  defp inflate_chunks(z, bin, max_bytes, total, acc) do
    chunk_size = min(byte_size(bin), @gunzip_chunk_bytes)
    <<chunk::binary-size(^chunk_size), rest::binary>> = bin

    case drain_safe_inflate(z, chunk, max_bytes, total, acc) do
      {:ok, new_total, new_acc} ->
        inflate_chunks(z, rest, max_bytes, new_total, new_acc)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp drain_safe_inflate(z, input, max_bytes, total, acc) do
    case :zlib.safeInflate(z, input) do
      {:continue, output} ->
        out_size = IO.iodata_length(output)

        if total + out_size > max_bytes do
          {:error, :response_too_large}
        else
          drain_safe_inflate(z, [], max_bytes, total + out_size, [output | acc])
        end

      {:finished, output} ->
        out_size = IO.iodata_length(output)

        if total + out_size > max_bytes do
          {:error, :response_too_large}
        else
          {:ok, total + out_size, [output | acc]}
        end
    end
  end

  # ---- JSON:API, URL, TSV & validation helpers ----

  def public_headers, do: [{"accept", "application/json"}]

  def maybe_add_content_type(headers, nil), do: headers
  def maybe_add_content_type(headers, _body), do: [{"content-type", "application/json"} | headers]

  def decode_json_body(body) when is_map(body) or is_list(body), do: {:ok, body}

  def decode_json_body(body) when is_binary(body) do
    case String.trim(body) do
      "" ->
        {:ok, %{}}

      trimmed ->
        case Jason.decode(trimmed) do
          {:ok, decoded} -> {:ok, decoded}
          {:error, _} -> {:error, :invalid_response}
        end
    end
  end

  def decode_json_body(_), do: {:error, :invalid_response}

  def extract_apple_error(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, decoded} -> extract_apple_error(decoded)
      _ -> String.slice(body, 0, 200)
    end
  end

  def extract_apple_error(%{"errors" => [%{"detail" => detail} | _]}) when is_binary(detail),
    do: detail

  def extract_apple_error(%{"errors" => [%{"title" => title} | _]}) when is_binary(title),
    do: title

  def extract_apple_error(_), do: nil

  def index_included(resp, type) do
    resp
    |> Map.get("included", [])
    |> List.wrap()
    |> Enum.filter(&(Map.get(&1, "type") == type))
    |> Map.new(&{Map.get(&1, "id"), &1})
  end

  def relationship_ids(item, rel_name) do
    item
    |> get_in(["relationships", rel_name, "data"])
    |> List.wrap()
    |> Enum.map(&Map.get(&1, "id"))
    |> Enum.reject(&is_nil/1)
  end

  def relationship_id(item, rel_name),
    do: get_in(item, ["relationships", rel_name, "data", "id"])

  def build_url(base, path, []), do: String.trim_trailing(base, "/") <> path

  def build_url(base, path, query) do
    String.trim_trailing(base, "/") <> path <> "?" <> URI.encode_query(query)
  end

  def asc_base_url(opts) do
    Keyword.get(opts, :asc_api_base_url) ||
      SystemsRuntime.get_env(:salix_agent, :asc_api_base_url) ||
      @default_asc_base_url
  end

  def itunes_base_url(opts) do
    Keyword.get(opts, :asc_itunes_base_url) ||
      SystemsRuntime.get_env(:salix_agent, :asc_itunes_base_url) ||
      @default_itunes_base_url
  end

  def hints_base_url(opts) do
    Keyword.get(opts, :asc_hints_base_url) ||
      SystemsRuntime.get_env(:salix_agent, :asc_hints_base_url) ||
      @default_hints_base_url
  end

  def maybe_add_query(query, _key, nil), do: query
  def maybe_add_query(query, _key, ""), do: query
  def maybe_add_query(query, key, value), do: query ++ [{key, to_string(value)}]

  def maybe_add_allowed_query(query, key, val, allowed) when is_binary(val) do
    if val in allowed, do: query ++ [{key, val}], else: query
  end

  def maybe_add_allowed_query(query, _key, _val, _allowed), do: query

  def maybe_add_bool_query(query, key, true), do: query ++ [{key, "true"}]
  def maybe_add_bool_query(query, key, false), do: query ++ [{key, "false"}]
  def maybe_add_bool_query(query, _key, _), do: query

  def maybe_put_rel(rels, _key, _type, nil), do: rels
  def maybe_put_rel(rels, _key, _type, ""), do: rels

  def maybe_put_rel(rels, key, type, id) when is_binary(id),
    do: Map.put(rels, key, %{"data" => %{"type" => type, "id" => id}})

  def put_optional_str(map, _key, nil), do: map
  def put_optional_str(map, key, val) when is_binary(val), do: Map.put(map, key, val)
  def put_optional_str(map, _key, _val), do: map

  def put_optional_bool(map, key, val) when is_boolean(val), do: Map.put(map, key, val)
  def put_optional_bool(map, _key, _val), do: map

  def put_optional_int(map, key, val) when is_integer(val) and val > 0, do: Map.put(map, key, val)
  def put_optional_int(map, _key, _val), do: map

  def ok_or({:ok, val}, _err), do: {:ok, val}
  def ok_or(:error, err), do: {:error, err}

  def validate_id(id, error_atom) when is_binary(id) do
    if Regex.match?(@valid_id_regex, id) and not String.contains?(id, "..") do
      :ok
    else
      {:error, error_atom}
    end
  end

  def validate_id(_, error_atom), do: {:error, error_atom}

  def maybe_validate_id(nil, _error_atom), do: :ok
  def maybe_validate_id("", _error_atom), do: :ok
  def maybe_validate_id(id, error_atom), do: validate_id(id, error_atom)

  def validate_email(email) when is_binary(email) do
    if Regex.match?(~r/\A[^\s@]+@[^\s@]+\.[^\s@]+\z/, email) and byte_size(email) <= 254 do
      :ok
    else
      {:error, :invalid_email}
    end
  end

  def validate_email(_), do: {:error, :invalid_email}

  def validate_id_list(ids, empty_error, invalid_error) when is_list(ids) do
    cleaned =
      ids
      |> Enum.map(fn
        s when is_binary(s) -> String.trim(s)
        _ -> ""
      end)
      |> Enum.reject(&(&1 == ""))
      |> Enum.uniq()

    cond do
      cleaned == [] ->
        {:error, empty_error}

      Enum.all?(cleaned, &(validate_id(&1, invalid_error) == :ok)) ->
        {:ok, cleaned}

      true ->
        {:error, invalid_error}
    end
  end

  def validate_id_list(_, empty_error, _invalid_error), do: {:error, empty_error}

  def validate_optional_id_list(nil, _invalid_error), do: {:ok, []}
  def validate_optional_id_list([], _invalid_error), do: {:ok, []}

  def validate_optional_id_list(ids, invalid_error),
    do: validate_id_list(ids, invalid_error, invalid_error)

  def normalize_country(country) when is_binary(country) do
    trimmed = String.trim(country)
    if Regex.match?(@valid_country_regex, trimmed), do: String.downcase(trimmed), else: "us"
  end

  def normalize_country(_), do: "us"

  def clamp_int(v, _default, min_v, max_v) when is_integer(v),
    do: v |> max(min_v) |> min(max_v)

  def clamp_int(_, default, _min_v, _max_v), do: default

  def fetch_str(map, keys) do
    Enum.find_value(keys, fn key ->
      case Map.fetch(map, key) do
        {:ok, val} when is_binary(val) ->
          trimmed = String.trim(val)
          if trimmed == "", do: nil, else: trimmed

        _ ->
          nil
      end
    end)
  end

  def fetch_val(map, keys) do
    Enum.reduce_while(keys, nil, fn key, _acc ->
      case Map.fetch(map, key) do
        {:ok, val} when not is_nil(val) -> {:halt, val}
        _ -> {:cont, nil}
      end
    end)
  end

  def parse_int_or_zero(val) when is_binary(val) do
    case Integer.parse(String.trim(val)) do
      {n, _} -> n
      :error -> 0
    end
  end

  def parse_int_or_zero(val) when is_integer(val), do: val
  def parse_int_or_zero(_), do: 0

  def parse_float_or_zero(val) when is_binary(val) do
    case Float.parse(String.trim(val)) do
      {n, _} -> n
      :error -> 0.0
    end
  end

  def parse_float_or_zero(val) when is_number(val), do: val * 1.0
  def parse_float_or_zero(_), do: 0.0

  def parse_generic_tsv(tsv) when is_binary(tsv) do
    lines =
      tsv
      |> String.split(~r/\r?\n/, trim: true)
      |> Enum.reject(&(String.trim(&1) == ""))

    case lines do
      [header_line | data_lines] ->
        headers = String.split(header_line, "\t") |> Enum.map(&String.trim/1)

        Enum.map(data_lines, fn line ->
          cols = String.split(line, "\t") |> Enum.map(&String.trim/1)
          headers |> Enum.zip(cols) |> Map.new()
        end)

      _ ->
        []
    end
  end

  def parse_generic_tsv(_), do: []
end
