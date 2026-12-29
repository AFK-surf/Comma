defmodule SalixAgent.Tools.Web do
  @moduledoc """
  Web and script tools.

  Entry shape matches the `@registry` in `SalixAgent.Tools`: `defs/0` returns
  `{name, description, fun, auto_wait_seconds}` entries, optionally followed by
  registry metadata, where `fun` is a 2-arity capture taking `(args, ctx)` with
  `ctx = %{agent_id, session_id}`.
  `web.read_pages` is read-only. `script.run_file` shares the `salix.call`
  host gateway with `script.run`, so it may produce the nested tool's journal
  events and is classified as a potential write at the outer disclosure
  boundary. Program failures become model-only failed tool results while
  preserving host events and observations completed before the failure.

  ## Tools

    * `web.read_pages` — POST
      `{urls, text: {maxCharacters: 10000}}` to `<base>/contents` with the
      `x-api-key` header. API key resolution matches `web.search` in
      `SalixAgent.Tools` (`:salix_agent, :exa_api_key`).
      Base URL is configurable via `:salix_agent, :exa_base_url` (default
      `https://api.exa.ai`, trailing slashes trimmed) so tests can mock the
      endpoint. Accepts `urls` as a JSON array **or** a comma-separated
      string, or a single `url`; blank entries are dropped and at most 10
      URLs are sent (extras silently truncated, as in Go). Output is the
      Go `formatExaContentsResults` JSON shape: `requestId` (omitted when
      empty), `count`, `results` (each with trimmed
      title/url/author/publishedDate/text plus highlights, empty fields
      omitted), and `costDollars` (omitted when absent). Non-2xx responses
      raise `web.read_pages failed: http <status>: <body[..2048]>`.

    * `script.run_file` — the C source is read from the agent-visible file
      backend (128 KiB cap, the compiler's own source bound). `env` entries
      (`[{"name", "value"}, ...]`, non-empty unique names, string values)
      reach the program as `config.env`. Execution mirrors `script.run`:
      `SalixAgent.ScriptRun.run/4` compiles and runs the program once in the
      spinfoam child, JSON-encodes the `script.result` value, appends a
      `--- console ---` section when the program logged, and returns
      `{content, events}` when host calls accumulated journal events.

    * `script.sdk` — the programming guide for `script.run` followed by the
      exact `spinfoam.h` of this node's binary (`SalixAgent.ScriptRun.Sdk`).

    * `web.http_request` — one HTTP request to a JSON API with the caller's
      method, headers, query and body; implemented in
      `SalixAgent.Tools.HttpRequest`, registered here so the web tools stay
      one area. Classified `safety: "write"`: the method decides whether it
      reads or writes, so the registry cannot promise a read.

  Skills are discovered and read through the normal fs tools under
  `/.runtime/skills`; this module intentionally has no skill discovery tool.
  """

  alias SalixAgent.Egress.Destination
  alias SalixAgent.FileBackend
  alias SalixAgent.Tools.HttpRequest

  @exa_default_base_url "https://api.exa.ai"
  @exa_max_urls_per_request 10
  @exa_max_error_body 2048
  @exa_text_max_characters 10_000
  @exa_contents_default_max_urls 2
  @exa_contents_hard_max_urls 5
  @exa_contents_default_chars 1_500
  @exa_contents_hard_max_chars 4_000
  @direct_fetch_per_url_timeout_ms 5_000
  @direct_fetch_total_budget_ms 20_000
  @direct_fetch_max_bytes 131_072
  @html_title_re ~r/<title\b[^>]*>(.*?)<\/title>/isu
  @html_drop_blocks_re ~r/<!--.*?-->|<(script|style|noscript)\b[^>]*>.*?<\/\1\s*>/isu
  @html_drop_unclosed_re ~r/<(?:script|style|noscript)\b.*|<!--.*/isu
  @html_tag_re ~r/<[^>]+>/u
  @html_entity_re ~r/&(?:nbsp|amp|lt|gt|quot|apos|#39);/
  @html_sniff_re ~r/<html\b/i
  @whitespace_re ~r/\s+/u
  @max_script_file_size SalixAgent.Spinfoam.Build.max_source_bytes()
  @normal_auto_wait_seconds SalixAgent.Tools.AsyncPolicy.normal_tool_auto_wait_seconds()
  @host_gateway_opts [safety: "write"]
  @read_opts [safety: "read"]
  @write_opts [safety: "write"]

  @doc "Whether `url` is a public HTTP(S) URL safe to pass to Exa contents/read helpers."
  def public_url?(url) when is_binary(url) do
    url = String.trim(url)

    with true <- url != "" and byte_size(url) <= 2_048,
         %URI{scheme: scheme, host: host, userinfo: nil} <- URI.parse(url),
         true <- scheme in ~w(http https),
         true <- is_binary(host) and host != "",
         false <- Destination.blocked_name?(host),
         false <- private_ip_literal?(host) do
      true
    else
      _ -> false
    end
  end

  def public_url?(_url), do: false

  defp private_ip_literal?(host) do
    case :inet.parse_address(String.to_charlist(host)) do
      {:ok, ip} -> Destination.blocked_address?(ip)
      {:error, _} -> false
    end
  end

  @doc "Bounded non-raising Exa `/contents` reader shared by proactive evidence and research."
  def contents(urls, opts \\ [])

  def contents(url, opts) when is_binary(url), do: contents([url], opts)

  def contents(urls, opts) when is_list(urls) do
    max_urls =
      opts
      |> Keyword.get(:max_urls, @exa_contents_default_max_urls)
      |> clamp_int(1, @exa_contents_hard_max_urls)

    max_chars =
      opts
      |> Keyword.get(:max_characters, @exa_contents_default_chars)
      |> clamp_int(200, @exa_contents_hard_max_chars)

    clean_urls =
      urls
      |> Enum.filter(&is_binary/1)
      |> Enum.map(&String.trim/1)
      |> Enum.filter(&allowed_contents_url?/1)
      |> Enum.uniq()
      |> Enum.take(max_urls)

    if clean_urls == [] do
      {:error, :invalid}
    else
      case SystemsRuntime.get_env(:salix_agent, :exa_api_key) do
        key when is_binary(key) and key != "" ->
          req_opts = Keyword.drop(opts, [:max_urls, :max_characters])

          case contents_request(clean_urls, key, max_chars, req_opts) do
            {:error, {:http, 402}} ->
              case direct_fetch_contents(clean_urls, max_chars, req_opts) do
                [_ | _] = items -> {:ok, items}
                [] -> {:error, {:http, 402}}
              end

            other ->
              other
          end

        _ ->
          {:error, :not_configured}
      end
    end
  end

  def contents(_urls, _opts), do: {:error, :invalid}

  defp contents_request(urls, key, max_chars, opts) do
    options =
      [
        json: %{urls: urls, text: %{maxCharacters: max_chars}},
        headers: [{"x-api-key", key}],
        receive_timeout: 8_000,
        retry: false
      ]
      |> Keyword.merge(opts)

    case Req.post(exa_base_url() <> "/contents", options) do
      {:ok, %{status: status, body: %{"results" => results}}}
      when status in 200..299 and is_list(results) ->
        items =
          results
          |> Enum.take(length(urls))
          |> Enum.flat_map(fn
            %{"url" => url} = result when is_binary(url) ->
              if String.length(url) <= 4096 do
                title = result["title"] |> trim() |> String.slice(0, 256)
                text = result["text"] |> trim() |> String.slice(0, max_chars)

                if title == "" and text == "" do
                  []
                else
                  [
                    %{"url" => String.trim(url), "title" => title, "text" => text}
                    |> Map.reject(fn {_k, v} -> v == "" end)
                  ]
                end
              else
                []
              end

            _ ->
              []
          end)

        {:ok, items}

      {:ok, %{status: status}} when status in 200..299 ->
        {:error, :invalid_response}

      {:ok, %{status: status, body: body}} ->
        report_exa_refusal(status, body)
        {:error, {:http, status}}

      {:error, reason} ->
        {:error, {:transport, reason}}
    end
  end

  defp clamp_int(n, low, high) when is_integer(n), do: n |> max(low) |> min(high)
  defp clamp_int(_n, low, _high), do: low

  defp allowed_contents_url?(url) when is_binary(url) do
    if SystemsRuntime.get_env(:salix_agent, :http_request_allow_private_hosts, false) == true do
      trimmed = String.trim(url)

      with true <- trimmed != "" and byte_size(trimmed) <= 2_048,
           {:ok, %URI{scheme: scheme, host: host, userinfo: nil}} <- URI.new(trimmed),
           true <- scheme in ~w(http https),
           true <- is_binary(host) and host != "" do
        true
      else
        _ -> false
      end
    else
      public_url?(url)
    end
  end

  defp allowed_contents_url?(_url), do: false

  defp direct_fetch_contents([], _max_chars, _opts), do: []

  defp direct_fetch_contents(urls, max_chars, opts) do
    per_url_timeout =
      case Keyword.get(opts, :receive_timeout) do
        ms when is_integer(ms) and ms > 0 -> min(ms, @direct_fetch_per_url_timeout_ms)
        _ -> @direct_fetch_per_url_timeout_ms
      end

    total_deadline = SystemsClock.monotonic_time(:millisecond) + @direct_fetch_total_budget_ms

    urls
    |> Enum.reduce_while([], fn url, acc ->
      now = SystemsClock.monotonic_time(:millisecond)
      remaining = total_deadline - now

      if remaining < 500 do
        {:halt, acc}
      else
        url_deadline = now + min(per_url_timeout, remaining)

        case direct_fetch_one(url, max_chars, url_deadline) do
          {:ok, item} -> {:cont, [item | acc]}
          :skip -> {:cont, acc}
        end
      end
    end)
    |> Enum.reverse()
  end

  defp direct_fetch_one(url, max_chars, deadline_ms) do
    case HttpRequest.public_get(url,
           deadline_ms: deadline_ms,
           max_bytes: @direct_fetch_max_bytes
         ) do
      {:ok, %{status: status, headers: headers, body: body, truncated: truncated}}
      when status in 200..299 and is_binary(body) ->
        with true <- SystemsClock.monotonic_time(:millisecond) < deadline_ms,
             true <- identity_encoding?(headers),
             true <- text_response?(headers),
             {:ok, valid_body} <- valid_utf8_body(body, truncated) do
          {title, text} = extract_title_and_text(valid_body, headers, max_chars)

          if (title == "" and text == "") or
               SystemsClock.monotonic_time(:millisecond) >= deadline_ms do
            :skip
          else
            item =
              %{"url" => url, "title" => title, "text" => text}
              |> Map.reject(fn {_k, v} -> v == "" end)

            {:ok, item}
          end
        else
          _ -> :skip
        end

      _ ->
        :skip
    end
  end

  defp identity_encoding?(headers) do
    case header_value(headers, "content-encoding") do
      nil -> true
      "" -> true
      "identity" -> true
      _ -> false
    end
  end

  defp valid_utf8_body(body, truncated) when is_binary(body) do
    case :unicode.characters_to_binary(body, :utf8, :utf8) do
      valid when is_binary(valid) ->
        {:ok, valid}

      {:incomplete, valid_prefix, _rest} when truncated == true ->
        {:ok, valid_prefix}

      _ ->
        :error
    end
  end

  defp text_response?(headers) do
    case content_type(headers) do
      nil ->
        true

      ct ->
        String.starts_with?(ct, "text/") or
          ct in ~w(application/xhtml+xml application/xml application/json)
    end
  end

  defp content_type(headers) do
    case header_value(headers, "content-type") do
      nil -> nil
      value -> value |> String.split(";", parts: 2) |> hd() |> String.trim()
    end
  end

  defp header_value(headers, target) do
    Enum.find_value(headers, fn {k, v} ->
      if String.downcase(to_string(k)) == target do
        v |> to_string() |> String.trim() |> String.downcase()
      end
    end)
  end

  defp extract_title_and_text(body, headers, max_chars) do
    ct = content_type(headers)

    html? =
      ct in ["text/html", "application/xhtml+xml"] or
        (ct == nil and Regex.match?(@html_sniff_re, String.slice(body, 0, 2048)))

    if html? do
      cleaned =
        body
        |> String.replace(@html_drop_blocks_re, " ")
        |> String.replace(@html_drop_unclosed_re, " ")

      title =
        case Regex.run(@html_title_re, cleaned, capture: :all_but_first) do
          [raw] -> raw |> decode_html_entities() |> normalize_ws() |> String.slice(0, 256)
          _ -> ""
        end

      text =
        cleaned
        |> String.replace(@html_tag_re, " ")
        |> decode_html_entities()
        |> normalize_ws()
        |> String.slice(0, max_chars)

      {title, text}
    else
      {"", body |> normalize_ws() |> String.slice(0, max_chars)}
    end
  end

  defp decode_html_entities(text) do
    Regex.replace(@html_entity_re, text, fn
      "&nbsp;" -> " "
      "&amp;" -> "&"
      "&lt;" -> "<"
      "&gt;" -> ">"
      "&quot;" -> "\""
      "&apos;" -> "'"
      "&#39;" -> "'"
    end)
  end

  defp normalize_ws(text) do
    text
    |> String.replace(@whitespace_re, " ")
    |> String.trim()
  end

  @doc "The shared Exa search used by agent tools and Mini Apps."
  def search(query, opts \\ [])

  def search(query, opts) when is_binary(query) do
    if String.trim(query) == "" do
      {:error, :invalid}
    else
      case SystemsRuntime.get_env(:salix_agent, :exa_api_key) do
        key when is_binary(key) and key != "" -> search_request(query, key, opts)
        _ -> {:error, :not_configured}
      end
    end
  end

  def search(_query, _opts), do: {:error, :invalid}

  defp search_request(query, key, opts) do
    {start_published_date, req_opts} = Keyword.pop(opts, :start_published_date)

    body =
      %{
        query: String.trim(query),
        numResults: 5,
        contents: %{text: %{maxCharacters: 1500}}
      }
      |> then(fn payload ->
        if is_binary(start_published_date) and start_published_date != "",
          do: Map.put(payload, :startPublishedDate, start_published_date),
          else: payload
      end)

    options =
      [
        json: body,
        headers: [{"x-api-key", key}],
        receive_timeout: 30_000,
        retry: :transient
      ]
      |> Keyword.merge(req_opts)

    case Req.post(exa_base_url() <> "/search", options) do
      {:ok, %{status: 200, body: %{"results" => results}}} when is_list(results) ->
        results
        |> Enum.take(5)
        |> Enum.reduce_while({:ok, []}, fn
          %{"url" => url} = result, {:ok, acc} when is_binary(url) ->
            title = result["title"] || ""
            text = result["text"] || ""

            if is_binary(title) and is_binary(text) and String.length(url) <= 4096 do
              item = %{
                "title" => String.slice(title, 0, 512),
                "url" => url,
                "text" => String.slice(text, 0, 1200)
              }

              {:cont, {:ok, [item | acc]}}
            else
              {:halt, {:error, :invalid_response}}
            end

          _, _ ->
            {:halt, {:error, :invalid_response}}
        end)
        |> case do
          {:ok, items} -> {:ok, Enum.reverse(items)}
          error -> error
        end

      {:ok, %{status: 200}} ->
        {:error, :invalid_response}

      {:ok, %{status: status, body: body}} ->
        report_exa_refusal(status, body)
        {:error, {:http, status}}

      {:error, reason} ->
        {:error, {:transport, reason}}
    end
  end

  @doc "Tool defs in stable registration order (willow registry order)."
  @spec defs() ::
          [
            {String.t(), String.t(), (map(), map() -> term()), pos_integer()}
            | {String.t(), String.t(), (map(), map() -> term()), pos_integer(), keyword()}
          ]
  def defs do
    [
      {"web.read_pages",
       "Fetch full page contents and metadata for a list of URLs using Exa AI. " <>
         "Use this tool when you need to read the actual content of web pages, " <>
         "for example after using web.search to find relevant URLs. " <>
         "Returns the full contents payload inline.", &__MODULE__.exa_contents/2,
       @normal_auto_wait_seconds},
      {"script.run_file",
       "Run a C source file from the VFS once through spinfoam, exactly like script.run (read its description and script.sdk for the API). " <>
         "env entries [{name, value}] are readable by the program as config.env strings.",
       &__MODULE__.script_run_file/2, @normal_auto_wait_seconds, @host_gateway_opts},
      {"script.sdk",
       "Read this before writing a script.run program: the exact spinfoam.h header the embedded compiler uses, the eBPF target constraints (integer C, 4 KiB stack, no heap or libc, 128 handles, 16 KiB JSON values), the compiler rules that make a program fail to build, the salix.call / script.result / script.log contract with argument and result shapes, and a complete example.",
       &__MODULE__.script_sdk/2, @normal_auto_wait_seconds, @read_opts},
      {"web.http_request",
       "Call an HTTP JSON API: one request with your choice of method (GET, POST, PUT, PATCH, DELETE, HEAD), headers, query and JSON body. " <>
         "Returns status, ok, headers and the parsed JSON body (body_text when not JSON); a non-2xx status is a result, not an error, so check ok. " <>
         "Redirects are not followed and requests are never retried. Only public http(s) hosts are reachable, " <>
         "unless via_tailnet is true: then the host is a device in the Group's tailnet (a MagicDNS name or Tailscale address from tailnet.peers). " <>
         "With tailcat set to a Tailcat address (tc..., as a user's tailcat serve prints it), the request goes to the URL's port on that Tailcat server instead; the URL host only names the Host header. " <>
         "To use a group OAuth credential, reference it with credential_env and write ${ENV_VAR} in the header value. " <>
         "The same call works from script.run through the salix.call gateway and from a background loop through sf_host_call.",
       &SalixAgent.Tools.HttpRequest.request/2, @normal_auto_wait_seconds, @write_opts}
    ]
  end

  # ---- web.read_pages ----

  @doc false
  def exa_contents(args, ctx) do
    urls = parse_urls(args)
    if urls == [], do: raise("web.read_pages: urls array cannot be empty")
    urls = Enum.take(urls, @exa_max_urls_per_request)

    api_key =
      SystemsRuntime.get_env(:salix_agent, :exa_api_key) ||
        raise "web.read_pages is not configured: set :salix_agent, :exa_api_key"

    body = %{urls: urls, text: %{maxCharacters: @exa_text_max_characters}}

    case Req.post(exa_base_url() <> "/contents",
           json: body,
           headers: [{"x-api-key", api_key}],
           receive_timeout: 30_000,
           retry: if(ctx[:triage_read_once] == true, do: false, else: :transient)
         ) do
      {:ok, %{status: status, body: resp}} when status in 200..299 ->
        format_contents(resp)

      {:ok, %{status: 402, body: resp}} ->
        report_exa_refusal(402, resp)

        safe_urls = urls |> Enum.filter(&allowed_contents_url?/1) |> Enum.uniq()

        case direct_fetch_contents(safe_urls, @exa_text_max_characters, []) do
          [_ | _] = items -> format_contents(%{"results" => items})
          [] -> raise "web.read_pages: failed: http 402: #{error_body(resp)}"
        end

      {:ok, %{status: status, body: resp}} ->
        report_exa_refusal(status, resp)
        raise "web.read_pages: failed: http #{status}: #{error_body(resp)}"

      {:error, reason} ->
        raise "web.read_pages: transport error #{inspect(reason)}"
    end
  end

  # The platform pays for Exa: an exhausted or rejected account stops every
  # member's search and page reads until an operator acts.
  defp report_exa_refusal(status, body),
    do: SalixAgent.PlatformServiceAccount.report("exa", status, body)

  defp exa_base_url do
    (SystemsRuntime.get_env(:salix_agent, :exa_base_url) || @exa_default_base_url)
    |> String.trim_trailing("/")
  end

  # `urls` (array or comma-separated string) or single `url`; trim + drop blanks.
  @doc false
  def parse_urls(args) when is_map(args) do
    case parse_urls_list(args["urls"] || args[:urls]) do
      [_ | _] = urls -> urls
      [] -> parse_single_url(args["url"] || args[:url])
    end
  end

  def parse_urls(_other), do: []

  defp parse_urls_list(list) when is_list(list) do
    list
    |> Enum.filter(&is_binary/1)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp parse_urls_list(s) when is_binary(s) do
    s
    |> String.split(",")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp parse_urls_list(_other), do: []

  defp parse_single_url(u) when is_binary(u) do
    case String.trim(u) do
      "" -> []
      trimmed -> [trimmed]
    end
  end

  defp parse_single_url(_other), do: []

  # Mirror Go formatExaContentsResults: trimmed fields, omitempty semantics.
  defp format_contents(resp) when is_map(resp) do
    results =
      for r <- List.wrap(resp["results"]) do
        %{
          "title" => trim(r["title"]),
          "url" => trim(r["url"]),
          "author" => trim(r["author"]),
          "publishedDate" => trim(r["publishedDate"]),
          "text" => trim(r["text"]),
          "highlights" => r["highlights"] || []
        }
        |> Map.reject(fn {_k, v} -> v in ["", nil, []] end)
      end

    %{"count" => length(results), "results" => results}
    |> maybe_put("requestId", trim(resp["requestId"]))
    |> maybe_put("costDollars", resp["costDollars"])
    |> Jason.encode!()
  end

  defp format_contents(other),
    do: raise("web.read_pages: decode response: unexpected payload #{inspect(other)}")

  defp maybe_put(map, _key, empty) when empty in ["", nil], do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp trim(nil), do: ""
  defp trim(s) when is_binary(s), do: String.trim(s)
  defp trim(other), do: other |> to_string() |> String.trim()

  defp error_body(resp) do
    text =
      case resp do
        b when is_binary(b) -> b
        other -> Jason.encode!(other)
      end
      |> String.trim()

    case String.slice(text, 0, @exa_max_error_body) do
      "" -> "error"
      t -> t
    end
  end

  # ---- script.run_file / script.sdk ----

  @doc false
  def script_sdk(_args, _ctx) do
    case SalixAgent.ScriptRun.Sdk.document() do
      {:ok, document} -> document
      {:error, reason} -> raise "script.sdk unavailable on this node: #{inspect(reason)}"
    end
  end

  @doc false
  def script_run_file(args, ctx) do
    path = arg(args, "path")
    if path == "", do: raise("script.run_file: missing path")
    env = decode_script_env(args["env"] || args[:env] || [])

    code =
      case FileBackend.read(ctx, path) do
        {:ok, body, false} ->
          if byte_size(body) > @max_script_file_size do
            raise "script too large: #{byte_size(body)} bytes (limit #{@max_script_file_size})"
          end

          body

        {:ok, _body, true} ->
          raise "script too large (limit #{@max_script_file_size} bytes)"

        {:error, :not_found} ->
          raise "read vfs file: no such file: #{path}"

        {:error, reason} ->
          raise "read vfs file: #{inspect(reason)}"
      end

    SalixAgent.ScriptRun.run(%{"main.c" => code}, "main.c", env, ctx)
  end

  # Non-empty unique names, string values (the JavaScript host's contract).
  defp decode_script_env(entries) when is_list(entries) do
    Enum.reduce(entries, %{}, fn entry, acc ->
      name = entry["name"] || entry[:name] || ""
      name = name |> to_string() |> String.trim()
      if name == "", do: raise("env entries require a non-empty name")
      if Map.has_key?(acc, name), do: raise(~s(env contains duplicate name "#{name}"))
      Map.put(acc, name, to_string(entry["value"] || entry[:value] || ""))
    end)
  end

  defp decode_script_env(_), do: raise("env must be an array of {name, value} entries")

  # Same string-args pattern as SalixAgent.Tools.
  defp arg(args, key), do: to_string(args[key] || args[String.to_atom(key)] || "")
end
