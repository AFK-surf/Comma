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
      `{urls, text: {maxCharacters: 32000}}` to `<base>/contents` with the
      `x-api-key` header. Without `:salix_agent, :exa_api_key`, the reader uses direct GET requests.
      Base URL is configurable via `:salix_agent, :exa_base_url` (default
      `https://api.exa.ai`, trailing slashes trimmed) so tests can mock the
      endpoint. Accepts `urls` as a JSON array **or** a comma-separated
      string, or a single `url`; blank entries are dropped and at most 10
      URLs are sent (extras silently truncated, as in Go). Output is the
      Go `formatExaContentsResults` JSON shape: `requestId` (omitted when
      empty), `count`, `results` (each with trimmed
      title/url/author/publishedDate/text plus highlights, empty fields
      omitted), and `costDollars` (omitted when absent). For missing pages,
      empty text, or a JavaScript placeholder, the reader tries a direct GET
      for each affected public URL. On HTTP 402 it tries all public URLs.
      Direct reads share a 20-second budget with a 5-second limit per URL.
      If no direct read succeeds after HTTP 402, the reader reports the error.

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
  alias SalixAgent.Tools.{HttpRequest, WebPage}

  @exa_search_timeout 30_000
  @exa_default_base_url "https://api.exa.ai"
  @exa_max_urls_per_request 10
  @exa_max_error_body 2048
  @exa_max_page_chars 32_000
  @exa_max_output_encoded_bytes 105_000
  @exa_contents_default_max_urls 2
  @exa_contents_hard_max_urls 5
  @exa_contents_default_chars 1_500
  @direct_fetch_per_url_timeout_ms 5_000
  @direct_fetch_total_budget_ms 20_000
  @return_buffer_ms 250
  @max_contents_records 4 * @exa_max_urls_per_request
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
      |> clamp_int(200, @exa_max_page_chars)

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
      |> Keyword.merge(Keyword.delete(opts, :deadline_ms))

    case Req.post(exa_base_url() <> "/contents", options) do
      {:ok, %{status: status, body: %{"results" => results}}}
      when status in 200..299 and is_list(results) ->
        items =
          results
          |> complete_results(urls, max_chars, opts)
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

  # Only caller-supplied URLs can become GET targets, never URLs from a provider response.
  defp complete_results(results, urls, max_chars, opts) do
    groups = Enum.group_by(Enum.uniq(urls), &page_key/1)

    # Reserve ID and exact matches before assigning canonical URLs to remaining slots.
    {indexed, extras} =
      results
      |> Enum.take(@max_contents_records)
      |> Enum.flat_map(fn
        %{"url" => raw} = result when is_binary(raw) and byte_size(raw) <= 4096 ->
          url = String.trim(raw)

          cond do
            url == "" -> []
            result["id"] in urls -> [{0, [result["id"]], result}]
            url in urls -> [{1, [url], result}]
            true -> [{2, Map.get(groups, page_key(url), []), result}]
          end

        _ ->
          []
      end)
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.reduce({%{}, []}, fn
        {_, [], result}, {index, extras} ->
          if empty_page?(result), do: {index, extras}, else: {index, [result | extras]}

        {_, targets, result}, {index, extras} ->
          target = Enum.find(targets, hd(targets), &(not Map.has_key?(index, &1)))
          {Map.update(index, target, result, &merge_page(&1, result)), extras}
      end)

    fetched =
      urls
      |> Enum.uniq()
      |> Enum.filter(&empty_page?(indexed[&1]))
      |> Enum.filter(&allowed_contents_url?/1)
      |> direct_fetch_contents(max_chars, opts)
      |> Map.new(&{&1["url"], &1})

    ordered =
      for url <- urls, item = indexed[url] || fetched[url] do
        merge_page(item, fetched[url] || %{})
      end

    # Keep unmatched provider text ahead of title-only reads without assigning it to another URL.
    (ordered ++ Enum.reverse(extras))
    |> Enum.with_index()
    |> Enum.sort_by(fn {item, index} -> {empty_page?(item), index} end)
    |> Enum.take(length(urls))
    |> Enum.sort_by(&elem(&1, 1))
    |> Enum.map(&elem(&1, 0))
  end

  defp page_key(url) do
    case URI.new(url) do
      {:ok, %URI{scheme: scheme, host: host} = uri}
      when is_binary(host) and is_binary(scheme) ->
        scheme = String.downcase(scheme)
        path = if scheme in ~w(http https) and uri.path in [nil, ""], do: "/", else: uri.path

        {scheme, String.downcase(host), uri.port || URI.default_port(scheme), uri.userinfo, path,
         uri.query}

      _ ->
        url
    end
  end

  defp merge_page(first, second) do
    Map.merge(first, second, fn
      "text", current, replacement ->
        if empty_page?(first) and not empty_page?(second), do: replacement, else: current

      _, current, replacement ->
        if current in [nil, []] or (is_binary(current) and String.trim(current) == ""),
          do: replacement,
          else: current
    end)
  end

  defp empty_page?(item) do
    text = trim(item["text"])

    text in [
      "",
      "Please enable JavaScript to view this page.",
      "You need to enable JavaScript to run this app."
    ] or Regex.match?(~r/\A(?:YouTube\s*)?©\s*\d{4}\s+Google LLC\z/u, text)
  end

  defp direct_fetch_contents([], _max_chars, _opts), do: []

  defp direct_fetch_contents(urls, max_chars, opts) do
    per_url_timeout =
      case Keyword.get(opts, :receive_timeout) do
        ms when is_integer(ms) and ms > 0 -> min(ms, @direct_fetch_per_url_timeout_ms)
        _ -> @direct_fetch_per_url_timeout_ms
      end

    limit = SystemsClock.monotonic_time(:millisecond) + @direct_fetch_total_budget_ms

    total_deadline =
      case opts[:deadline_ms] do
        deadline when is_integer(deadline) -> min(limit, deadline - @return_buffer_ms)
        _ -> limit
      end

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
           body_limit: &WebPage.body_limit/1
         ) do
      {:ok, %{status: status} = response} when status in 200..299 ->
        remaining = deadline_ms - SystemsClock.monotonic_time(:millisecond)

        with true <- remaining > 0,
             {:ok, item} when is_map(item) <- WebPage.extract(response, max_chars, remaining),
             true <- SystemsClock.monotonic_time(:millisecond) < deadline_ms do
          {:ok, Map.put(item, "url", url)}
        else
          _ -> :skip
        end

      _ ->
        :skip
    end
  end

  @doc "Search the web with Exa."
  def search(query, opts \\ [])

  def search(query, opts) when is_binary(query) and is_list(opts) do
    limit = Keyword.get(opts, :limit, 5)
    domains = Keyword.get(opts, :include_domains, [])
    date = Keyword.get(opts, :start_published_date)

    cond do
      String.trim(query) == "" ->
        {:error, :invalid}

      limit not in 1..10 ->
        {:error, :invalid_limit}

      Keyword.has_key?(opts, :include_domains) and not valid_domains?(domains) ->
        {:error, :invalid_include_domains}

      Keyword.has_key?(opts, :exclude_domains) and not valid_domains?(opts[:exclude_domains]) ->
        {:error, :invalid_exclude_domains}

      Keyword.has_key?(opts, :include_domains) and Keyword.has_key?(opts, :exclude_domains) ->
        {:error, :conflicting_domain_filters}

      Keyword.has_key?(opts, :start_published_date) and not valid_search_date?(date) ->
        {:error, :invalid_start_published_date}

      true ->
        with :ok <- validate_search_options(opts), do: exa_search(query, limit, opts)
    end
  end

  def search(_query, _opts), do: {:error, :invalid}

  @doc false
  def validate_search_options(opts) do
    cond do
      Keyword.has_key?(opts, :type) and opts[:type] not in ~w(auto deep deep-lite fast) ->
        {:error, :invalid_search_type}

      Keyword.has_key?(opts, :include_text) and not valid_include_text?(opts[:include_text]) ->
        {:error, :invalid_include_text}

      Keyword.has_key?(opts, :max_age_hours) and opts[:max_age_hours] not in -1..8760 ->
        {:error, :invalid_max_age_hours}

      true ->
        :ok
    end
  end

  defp valid_include_text?([term]) when is_binary(term) do
    text = String.trim(term)
    byte_size(text) in 1..100 and String.valid?(text) and not Regex.match?(~r/\p{Cc}/u, text)
  end

  defp valid_include_text?(_), do: false

  defp exa_search(query, limit, opts) do
    case SystemsRuntime.get_env(:salix_agent, :exa_api_key) do
      key when is_binary(key) and key != "" -> search_request(query, key, limit, opts)
      _ -> {:error, :not_configured}
    end
  end

  @domain ~r/\A(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z](?:[a-z0-9-]{0,61}[a-z0-9])?\z/i

  defp valid_domains?(hosts) when is_list(hosts) and length(hosts) in 1..10 do
    Enum.all?(hosts, &(is_binary(&1) and byte_size(&1) <= 253 and Regex.match?(@domain, &1)))
  end

  defp valid_domains?(_), do: false

  defp valid_search_date?(date) when is_binary(date) and byte_size(date) == 10,
    do: match?({:ok, _}, Date.from_iso8601(date))

  defp valid_search_date?(date) when is_binary(date) and byte_size(date) <= 35 do
    Regex.match?(~r/\A\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d+)?(?:Z|[+-]\d\d:\d\d)\z/, date) and
      match?({:ok, _, _}, DateTime.from_iso8601(date))
  end

  defp valid_search_date?(_), do: false

  defp search_request(query, key, limit, opts) do
    req_opts = Keyword.take(opts, [:receive_timeout, :retry, :redirect, :plug])

    contents = maybe_put(%{text: %{maxCharacters: 1500}}, :maxAgeHours, opts[:max_age_hours])
    include_text = opts[:include_text] && Enum.map(opts[:include_text], &String.trim/1)

    body =
      %{
        query: String.trim(query),
        numResults: limit,
        contents: contents
      }
      |> maybe_put(:type, opts[:type])
      |> maybe_put(:includeText, include_text)
      |> maybe_put(:startPublishedDate, opts[:start_published_date])
      |> maybe_put(:includeDomains, opts[:include_domains])
      |> maybe_put(:excludeDomains, opts[:exclude_domains])

    options =
      [
        json: body,
        headers: [{"x-api-key", key}],
        receive_timeout: @exa_search_timeout,
        retry: :transient
      ]
      |> Keyword.merge(req_opts)

    case post_search(exa_base_url() <> "/search", options, opts[:deadline_ms]) do
      {:ok, %{status: 200, body: %{"results" => results}}} when is_list(results) ->
        results
        |> Enum.take(limit)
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

              item =
                case result["publishedDate"] do
                  date when is_binary(date) ->
                    maybe_put(item, "publishedDate", String.slice(String.trim(date), 0, 64))

                  _ ->
                    item
                end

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

  defp post_search(url, options, deadline) do
    timeout = min(options[:receive_timeout] || @exa_search_timeout, @exa_search_timeout)
    now = SystemsClock.monotonic_time(:millisecond)
    stop = if is_integer(deadline), do: min(deadline, now + timeout), else: now + timeout

    if stop <= now do
      {:error, :timeout}
    else
      # A receive timeout alone does not bound connection setup or retries.
      task = SystemsRuntime.Task.async(fn -> post_before_deadline(url, options, stop) end)

      case SystemsClock.yield(task, max(stop - SystemsClock.monotonic_time(:millisecond), 0)) do
        {:ok, result} ->
          result

        {:exit, reason} ->
          {:error, reason}

        nil ->
          SystemsRuntime.Task.shutdown(task, :brutal_kill)
          {:error, :timeout}
      end
    end
  end

  defp post_before_deadline(url, options, stop) do
    remaining = stop - SystemsClock.monotonic_time(:millisecond)

    if remaining > 0 do
      Req.post(url, Keyword.put(options, :receive_timeout, remaining))
    else
      {:error, :timeout}
    end
  catch
    _, _ -> {:error, :unavailable}
  end

  @doc "Tool defs in stable registration order (willow registry order)."
  @spec defs() ::
          [
            {String.t(), String.t(), (map(), map() -> term()), pos_integer()}
            | {String.t(), String.t(), (map(), map() -> term()), pos_integer(), keyword()}
          ]
  def defs do
    [
      {"web.read_pages", "Read public pages from original URLs.", &__MODULE__.exa_contents/2,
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
    opts = [deadline_ms: ctx[:tool_deadline_ms]]

    case SystemsRuntime.get_env(:salix_agent, :exa_api_key) do
      key when is_binary(key) and key != "" ->
        read_with_exa(urls, key, opts, ctx)

      _ ->
        safe = urls |> Enum.filter(&allowed_contents_url?/1) |> Enum.uniq()
        if safe == [], do: raise("web.read_pages: no public URL")

        case direct_fetch_contents(safe, @exa_max_page_chars, opts) do
          [] -> raise "web.read_pages: direct_fetch_failed"
          items -> format_contents(%{"results" => items})
        end
    end
  end

  defp read_with_exa(urls, api_key, opts, ctx) do
    body = %{urls: urls, text: %{maxCharacters: @exa_max_page_chars}}

    case Req.post(exa_base_url() <> "/contents",
           json: body,
           headers: [{"x-api-key", api_key}],
           receive_timeout: 30_000,
           retry: if(ctx[:triage_read_once] == true, do: false, else: :transient)
         ) do
      {:ok, %{status: status, body: %{"results" => results} = resp}}
      when status in 200..299 and is_list(results) ->
        items = complete_results(results, urls, @exa_max_page_chars, opts)
        format_contents(%{resp | "results" => items})

      {:ok, %{status: status, body: resp}} when status in 200..299 ->
        format_contents(resp)

      {:ok, %{status: 402, body: resp}} ->
        report_exa_refusal(402, resp)

        safe_urls = urls |> Enum.filter(&allowed_contents_url?/1) |> Enum.uniq()

        case direct_fetch_contents(safe_urls, @exa_max_page_chars, opts) do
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
  defp format_contents(%{"results" => raw_results} = resp) when is_list(raw_results) do
    results =
      for %{} = r <- raw_results, url = trim(r["url"]), byte_size(url) <= 4_096 do
        hl =
          for h <- Enum.take(List.wrap(r["highlights"]), 5),
              s = h |> trim() |> String.slice(0, 512),
              s != "",
              do: s

        %{
          "title" => r["title"] |> trim() |> String.slice(0, 256),
          "url" => url,
          "author" => r["author"] |> trim() |> String.slice(0, 128),
          "publishedDate" => r["publishedDate"] |> trim() |> String.slice(0, 64),
          "text" => r["text"] |> trim() |> String.slice(0, @exa_max_page_chars),
          "highlights" => hl
        }
        |> Map.reject(fn {_k, v} -> v in ["", nil, []] end)
      end

    %{"count" => length(results), "results" => results}
    |> maybe_put("requestId", resp["requestId"] |> trim() |> String.slice(0, 128))
    |> maybe_put("costDollars", resp["costDollars"])
    |> fit_output_budget(results)
  end

  defp format_contents(other),
    do: raise("web.read_pages: decode response: unexpected payload #{inspect(other)}")

  defp fit_output_budget(payload, results) do
    fits? = &(byte_size(Jason.encode!(&1)) <= @exa_max_output_encoded_bytes)
    encoded = Jason.encode!(payload)

    cond do
      fits?.(encoded) ->
        encoded

      results == [] ->
        Jason.encode!(%{"count" => 0, "results" => []})

      true ->
        [first | rest] = results
        enc = &Jason.encode!(%{payload | "results" => &1})
        cap = fn list, n -> Enum.map(list, &cap_text(&1, n)) end
        r0 = cap.(rest, 0)

        if rest != [] and fits?.(enc.([first | r0])) do
          hi = Enum.max(for r <- rest, do: String.length(r["text"] || ""))
          f = &[first | cap.(rest, &1)]
          enc.(f.(bsearch_max(0, hi, &fits?.(enc.(f.(&1))))))
        else
          enc1 = &Jason.encode!(%{"count" => 1, "results" => [&1]})
          with_t = Map.take(first, ["url", "title", "text"])

          out =
            if fits?.(enc1.(with_t)) do
              enc1.(with_t)
            else
              core = Map.take(first, ["url", "text"])
              hi = String.length(core["text"] || "")
              enc1.(cap_text(core, bsearch_max(0, hi, &fits?.(enc1.(cap_text(core, &1))))))
            end

          if fits?.(out), do: out, else: Jason.encode!(%{"count" => 0, "results" => []})
        end
    end
  end

  defp cap_text(%{"text" => _} = m, 0), do: Map.delete(m, "text")
  defp cap_text(%{"text" => t} = m, n), do: Map.put(m, "text", String.slice(t, 0, n))
  defp cap_text(m, _n), do: m
  defp bsearch_max(lo, hi, _fits?) when lo >= hi, do: lo

  defp bsearch_max(lo, hi, fits?) do
    mid = div(lo + hi + 1, 2)
    if fits?.(mid), do: bsearch_max(mid, hi, fits?), else: bsearch_max(lo, mid - 1, fits?)
  end

  defp maybe_put(map, _key, empty) when empty in ["", nil], do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp trim(nil), do: ""
  defp trim(s) when is_binary(s), do: String.trim(s)
  defp trim(other) when is_number(other), do: to_string(other)
  defp trim(_), do: ""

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
