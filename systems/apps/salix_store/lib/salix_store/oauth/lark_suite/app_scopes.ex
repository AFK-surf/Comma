defmodule SalixStore.OAuth.LarkSuite.AppScopes do
  @moduledoc """
  Live user-scope negotiation against Feishu/Lark `/open-apis/application/v6/scopes`.

  Before constructing an OAuth authorization URL or RFC 8628 device request,
  callers negotiate the desired user scopes against the app's actually enabled
  user scopes (`scope_type == "user"` and `grant_status == 1`).

  When `/application/v6/scopes` is unreachable, credentials are incomplete, or
  the app reports zero `"user"` scope entries, negotiation falls back safely to
  `:fallback_baseline` without blindly expanding into scopes (like `im:message`)
  that older tenant apps have not enabled, preventing error `20027`.

  Results are cached per `{provider, client_id, secret_hash}` in a bounded ETS
  table (10 min positive TTL, 60 s negative TTL, max 5,000 entries) using
  `SystemsClock.monotonic_time(:millisecond)`.
  """

  alias SalixStore.OAuth.Adapter
  alias SalixStore.OAuth.LarkSuite.ScopeCatalog

  @cache_table :salix_store_lark_app_scopes_cache
  @cache_ttl_ms 600_000
  @negative_ttl_ms 60_000
  @cache_max 5_000
  @receive_timeout_ms 2_500
  @default_api_origins %{
    "feishu" => "https://open.feishu.cn",
    "lark" => "https://open.larksuite.com"
  }

  @type negotiation :: %{
          effective: [String.t()],
          missing: [String.t()],
          source: :live | :fallback_baseline,
          app_user_scopes: MapSet.t(String.t()) | nil
        }

  @doc "Create the bounded ETS cache table (owned by `SalixStore.Application`)."
  @spec create_cache() :: :ok
  def create_cache do
    case SystemsRuntime.ETS.whereis(@cache_table) do
      :undefined ->
        SystemsRuntime.ETS.new(@cache_table, [
          :named_table,
          :public,
          :set,
          read_concurrency: true,
          write_concurrency: true
        ])

        :ok

      _table ->
        :ok
    end
  end

  @doc "Clear all cached app scope snapshots."
  @spec reset_cache() :: :ok
  def reset_cache do
    case SystemsRuntime.ETS.whereis(@cache_table) do
      :undefined -> :ok
      table -> SystemsRuntime.ETS.delete_all_objects(table)
    end

    :ok
  end

  @doc "Invalidate all cached entries for `{provider, client_id}` regardless of secret."
  @spec invalidate(String.t(), String.t()) :: :ok
  def invalidate(provider, client_id) when is_binary(provider) and is_binary(client_id) do
    case SystemsRuntime.ETS.whereis(@cache_table) do
      :undefined ->
        :ok

      table ->
        SystemsRuntime.ETS.match_delete(
          table,
          {{String.downcase(provider), client_id, :_}, :_, :_}
        )
    end

    :ok
  end

  def invalidate(_provider, _client_id), do: :ok

  @doc """
  Fetch enabled user-identity and tenant-identity scopes (`grant_status == 1`)
  for `app` under `provider` (`"feishu"` or `"lark"`) in a single request to
  `/open-apis/application/v6/scopes`.

  Options:
    * `:refresh` — when `true`, bypasses and refreshes the ETS cache.
  """
  @spec fetch_app_scopes(String.t(), map(), keyword()) ::
          {:ok, %{user: MapSet.t(String.t()), tenant: MapSet.t(String.t())}} | {:error, term()}
  def fetch_app_scopes(provider, app, opts \\ [])

  def fetch_app_scopes(provider, app, opts)
      when provider in ["feishu", "lark"] and is_map(app) do
    client_id = Adapter.trim(app["client_id"])
    client_secret = Adapter.trim(app["client_secret"])
    refresh? = Keyword.get(opts, :refresh, false) == true

    if client_id == "" or client_secret == "" do
      {:error, :missing_credentials}
    else
      key = {provider, client_id, :crypto.hash(:sha256, client_secret)}

      cache_lookup = if refresh?, do: :miss, else: cached(key)

      case cache_lookup do
        {:hit, result} ->
          result

        :miss ->
          case load_live_app_scopes(provider, app) do
            {:ok, %{user: %MapSet{} = user, tenant: %MapSet{} = tenant} = scopes} ->
              put_cache(key, {:ok, scopes}, @cache_ttl_ms)
              {:ok, %{user: user, tenant: tenant}}

            {:error, _} = err ->
              put_cache(key, err, @negative_ttl_ms)
              err
          end
      end
    end
  end

  def fetch_app_scopes(_provider, _app, _opts), do: {:error, :invalid_provider_or_app}

  @doc """
  Fetch the set of enabled user-identity scopes (`scope_type == "user"` and
  `grant_status == 1`) for `app` under `provider` (`"feishu"` or `"lark"`).

  Returns `{:ok, MapSet.t(String.t())}` when at least one enabled user scope is
  reported, or `{:error, reason}` when credentials are missing, the endpoint is
  unreachable, or no `"user"` scopes are reported. Failures with valid
  credentials are negatively cached for `@negative_ttl_ms` (60 s).
  """
  @spec fetch_user_scopes(String.t(), map()) ::
          {:ok, MapSet.t(String.t())} | {:error, term()}
  def fetch_user_scopes(provider, app)
      when provider in ["feishu", "lark"] and is_map(app) do
    case fetch_app_scopes(provider, app) do
      {:ok, %{user: user}} ->
        if MapSet.size(user) > 0, do: {:ok, user}, else: {:error, :no_user_scopes}

      {:error, _} = err ->
        err
    end
  end

  def fetch_user_scopes(_provider, _app), do: {:error, :invalid_provider_or_app}

  @doc """
  Negotiate `desired_scopes` against the app's enabled user scopes.

  Options:
    * `:baseline` — fallback baseline scope list when live scopes are
      unavailable (default: `ScopeCatalog.baseline_user_scopes/0`).
    * `:fallback_mode` — `:baseline_cap` (default: cap `desired_scopes` to
      `:baseline` so legacy apps never receive newly added scopes) or
      `:explicit` (keep explicit catalog-validated scopes when live probe is
      unavailable).
    * `:include_offline_access` — force-append `"offline_access"` to
      `effective` (default: preserves whether `"offline_access"` was in
      `desired_scopes`).
  """
  @spec negotiate_user_scopes(String.t(), map(), [String.t()], keyword()) :: {:ok, negotiation()}
  def negotiate_user_scopes(provider, app, desired_scopes, opts \\ [])
      when provider in ["feishu", "lark"] and is_list(desired_scopes) do
    desired =
      desired_scopes
      |> Enum.map(&(&1 |> to_string() |> String.trim()))
      |> Enum.reject(&(&1 == ""))
      |> Enum.uniq()

    want_offline? =
      Keyword.get(opts, :include_offline_access, "offline_access" in desired) == true

    desired_core = desired -- ["offline_access"]

    case fetch_user_scopes(provider, app) do
      {:ok, app_user_scopes} ->
        effective_core = Enum.filter(desired_core, &MapSet.member?(app_user_scopes, &1))
        missing = Enum.reject(desired_core, &MapSet.member?(app_user_scopes, &1))

        effective =
          if want_offline?,
            do: Enum.uniq(effective_core ++ ["offline_access"]),
            else: effective_core

        {:ok,
         %{
           effective: effective,
           missing: missing,
           source: :live,
           app_user_scopes: app_user_scopes
         }}

      {:error, _reason} ->
        fallback_mode = Keyword.get(opts, :fallback_mode, :baseline_cap)
        baseline = Keyword.get(opts, :baseline, ScopeCatalog.baseline_user_scopes())

        effective_core =
          case fallback_mode do
            :explicit ->
              desired_core

            _baseline_cap ->
              baseline_set = MapSet.new(baseline -- ["offline_access"])
              Enum.filter(desired_core, &MapSet.member?(baseline_set, &1))
          end

        missing = desired_core -- effective_core

        effective =
          if want_offline?,
            do: Enum.uniq(effective_core ++ ["offline_access"]),
            else: effective_core

        {:ok,
         %{
           effective: effective,
           missing: missing,
           source: :fallback_baseline,
           app_user_scopes: nil
         }}
    end
  end

  @doc """
  Shared allowlist validation, capability expansion, incremental scope union,
  and live `/application/v6/scopes` negotiation for Feishu and Lark OAuth
  entrypoints (`Tools.OAuth`, `OAuthFlow.start_authorization`, and
  `OAuthFlow.submit_app`).
  """
  @spec resolve_and_negotiate(String.t(), map(), keyword()) ::
          {:ok, map()} | {:error, {:bad_request | :precondition_failed, String.t()}}
  def resolve_and_negotiate(provider, app, opts \\ [])
      when provider in ["feishu", "lark"] and is_map(app) do
    raw_scopes = clean_list(Keyword.get(opts, :scopes, []))
    raw_capabilities = clean_list(Keyword.get(opts, :capabilities, []))
    disabled_capabilities = clean_list(Keyword.get(opts, :disabled_capabilities, []))
    existing = clean_list(Keyword.get(opts, :existing_scopes, []))
    baseline = Keyword.get(opts, :baseline, ScopeCatalog.baseline_user_scopes())

    desired_default =
      Keyword.get(opts, :desired_default, ScopeCatalog.desired_default_user_scopes())

    include_offline? = Keyword.get(opts, :include_offline_access, true)
    skip_live? = Keyword.get(opts, :skip_live_negotiation, false)

    with {:ok, cap_scopes} <- resolve_capabilities(provider, raw_capabilities),
         {:ok, normalized_scopes} <- normalize_scopes(provider, raw_scopes),
         :ok <-
           check_disabled_capabilities(raw_capabilities, normalized_scopes, disabled_capabilities) do
      disabled_only = ScopeCatalog.disabled_only_scopes(disabled_capabilities)
      baseline = baseline -- disabled_only
      desired_default = desired_default -- disabled_only
      existing = existing -- disabled_only
      explicit = Enum.uniq(cap_scopes ++ normalized_scopes)
      negotiation_mode = if explicit == [], do: "default", else: "explicit"

      desired =
        cond do
          explicit == [] and existing != [] ->
            Enum.uniq(desired_default ++ existing)

          explicit == [] ->
            desired_default

          existing != [] ->
            Enum.uniq(existing ++ explicit)

          raw_capabilities != [] or
              Enum.all?(explicit, &(&1 in ScopeCatalog.on_demand_scope_names())) ->
            Enum.uniq(baseline ++ explicit)

          true ->
            explicit
        end

      if skip_live? do
        deferred =
          if include_offline?,
            do: Enum.uniq(desired ++ ["offline_access"]),
            else: desired -- ["offline_access"]

        {:ok,
         %{
           effective: deferred,
           explicit_scopes: explicit,
           negotiation_mode: negotiation_mode,
           requested_capabilities: raw_capabilities,
           source: :deferred
         }}
      else
        fallback_mode =
          Keyword.get(
            opts,
            :fallback_mode,
            if(explicit == [], do: :baseline_cap, else: :explicit)
          )

        {:ok, %{effective: effective, source: source, app_user_scopes: app_user_scopes}} =
          negotiate_user_scopes(provider, app, desired,
            baseline: baseline,
            fallback_mode: fallback_mode,
            include_offline_access: include_offline?
          )

        explicit_core = explicit -- ["offline_access"]

        if source == :live and explicit_core != [] and fallback_mode == :explicit do
          missing_explicit = Enum.reject(explicit_core, &MapSet.member?(app_user_scopes, &1))
          all_missing? = length(missing_explicit) == length(explicit_core)
          missing_capability? = raw_capabilities != [] and missing_explicit != []

          if all_missing? or missing_capability? do
            product = if provider == "lark", do: "Lark", else: "Feishu"

            {:error,
             {:precondition_failed,
              "the #{product} app does not enable #{Enum.join(missing_explicit, ", ")} as user scopes; a tenant admin must enable them as user scopes in the #{product} developer console and publish a new app version"}}
          else
            {:ok,
             %{
               effective: effective,
               explicit_scopes: explicit,
               negotiation_mode: negotiation_mode,
               requested_capabilities: raw_capabilities,
               source: source,
               app_user_scopes: app_user_scopes
             }}
          end
        else
          {:ok,
           %{
             effective: effective,
             explicit_scopes: explicit,
             negotiation_mode: negotiation_mode,
             requested_capabilities: raw_capabilities,
             source: source,
             app_user_scopes: app_user_scopes
           }}
        end
      end
    end
  end

  @doc """
  Member baseline scopes confirmed unavailable as user scopes on the Feishu/Lark
  app from a live scope negotiation. Returns `[]` whenever `source != :live`
  (never guesses unknown scopes as unavailable).
  """
  @spec unavailable_member_baseline_scopes(atom(), MapSet.t(String.t()) | nil) :: [String.t()]
  def unavailable_member_baseline_scopes(:live, %MapSet{} = app_user_scopes) do
    Enum.reject(ScopeCatalog.member_baseline_scopes(), &MapSet.member?(app_user_scopes, &1))
  end

  def unavailable_member_baseline_scopes(_source, _app_user_scopes), do: []

  defp resolve_capabilities(_provider, []), do: {:ok, []}

  defp resolve_capabilities(provider, caps) do
    case ScopeCatalog.resolve_capabilities(caps) do
      {:ok, scopes} ->
        {:ok, scopes}

      {:error, {:unknown_capabilities, unknown}} ->
        {:error,
         {:bad_request,
          "#{provider} oauth: unknown capabilities #{Enum.join(unknown, ", ")}; supported: #{Enum.join(ScopeCatalog.capabilities(), ", ")}"}}
    end
  end

  defp normalize_scopes(_provider, []), do: {:ok, []}

  defp normalize_scopes(provider, scopes) do
    case ScopeCatalog.normalize_user_scopes(scopes) do
      {:ok, valid} ->
        {:ok, valid}

      {:error, {:invalid_user_scopes, details}} ->
        {:error,
         {:bad_request, "#{provider} oauth: " <> ScopeCatalog.format_invalid_user_scopes(details)}}
    end
  end

  defp check_disabled_capabilities(_raw_caps, _norm_scopes, []), do: :ok

  defp check_disabled_capabilities(raw_caps, norm_scopes, disabled_caps) do
    blocked_caps =
      raw_caps
      |> Enum.filter(&(&1 in disabled_caps))
      |> Enum.uniq()
      |> Enum.sort()

    cond do
      blocked_caps != [] ->
        {:error,
         {:precondition_failed,
          "organization policy disables capability #{Enum.join(blocked_caps, ", ")}"}}

      true ->
        case ScopeCatalog.blocked_scopes_by_disabled_capabilities(norm_scopes, disabled_caps) do
          {[], _} ->
            :ok

          {blocked_scopes, owning_caps} ->
            {:error,
             {:precondition_failed,
              "organization policy disables capability #{Enum.join(owning_caps, ", ")} (requested scopes: #{Enum.join(blocked_scopes, ", ")})"}}
        end
    end
  end

  defp clean_list(list) when is_list(list) do
    list
    |> Enum.map(&(&1 |> to_string() |> String.trim()))
    |> Enum.reject(&(&1 == ""))
  end

  defp clean_list(_other), do: []

  # ---- live fetch ----

  defp load_live_app_scopes(provider, app) do
    case SystemsRuntime.get_env(:salix_store, :lark_app_scopes_fn) do
      fun when is_function(fun, 2) ->
        case fun.(provider, app) do
          {:ok, %{user: user, tenant: tenant}} ->
            {:ok, %{user: to_mapset(user), tenant: to_mapset(tenant)}}

          {:ok, scopes} when is_list(scopes) ->
            {:ok, %{user: MapSet.new(scopes), tenant: MapSet.new()}}

          {:ok, %MapSet{} = scopes} ->
            {:ok, %{user: scopes, tenant: MapSet.new()}}

          {:error, _} = err ->
            err

          other ->
            {:error, {:unexpected_result, other}}
        end

      _ ->
        fetch_from_http(provider, app)
    end
  end

  defp to_mapset(%MapSet{} = set), do: set
  defp to_mapset(list) when is_list(list), do: MapSet.new(list)
  defp to_mapset(_other), do: MapSet.new()

  defp fetch_from_http(provider, app) do
    with {:ok, token} <- fetch_tenant_access_token(provider, app),
         {:ok, scopes} <- fetch_application_scopes(provider, token) do
      {:ok, scopes}
    end
  end

  defp fetch_tenant_access_token(provider, app) do
    url =
      Adapter.endpoint(
        provider,
        "tenant_token_url",
        api_origin(provider) <> "/open-apis/auth/v3/tenant_access_token/internal"
      )

    case Req.request(
           [
             method: :post,
             url: url,
             json: %{"app_id" => app["client_id"], "app_secret" => app["client_secret"]},
             receive_timeout: @receive_timeout_ms,
             retry: false,
             redirect: false,
             headers: [{"accept", "application/json"}]
           ] ++ http_options()
         ) do
      {:ok, %{status: status, body: %{"code" => 0, "tenant_access_token" => token}}}
      when status in 200..299 and is_binary(token) and token != "" ->
        {:ok, token}

      {:ok, %{status: status, body: %{"code" => code}}} ->
        {:error, {:tenant_token_failed, status, code}}

      {:ok, %{status: status}} ->
        {:error, {:tenant_token_http, status}}

      {:error, reason} ->
        {:error, {:tenant_token_request, reason}}
    end
  end

  defp fetch_application_scopes(provider, tenant_token) do
    url =
      Adapter.endpoint(
        provider,
        "app_scopes_url",
        api_origin(provider) <> "/open-apis/application/v6/scopes"
      )

    case Req.request(
           [
             method: :get,
             url: url,
             auth: {:bearer, tenant_token},
             receive_timeout: @receive_timeout_ms,
             retry: false,
             redirect: false,
             headers: [{"accept", "application/json"}]
           ] ++ http_options()
         ) do
      {:ok, %{status: status, body: %{"code" => 0, "data" => %{"scopes" => scopes}}}}
      when status in 200..299 and is_list(scopes) ->
        user_scopes =
          scopes
          |> Enum.filter(&enabled_scope?(&1, "user"))
          |> Enum.map(& &1["scope_name"])
          |> Enum.filter(&(is_binary(&1) and &1 != ""))
          |> MapSet.new()

        tenant_scopes =
          scopes
          |> Enum.filter(&enabled_scope?(&1, "tenant"))
          |> Enum.map(& &1["scope_name"])
          |> Enum.filter(&(is_binary(&1) and &1 != ""))
          |> MapSet.new()

        {:ok, %{user: user_scopes, tenant: tenant_scopes}}

      {:ok, %{status: status, body: %{"code" => code}}} ->
        {:error, {:app_scopes_failed, status, code}}

      {:ok, %{status: status}} ->
        {:error, {:app_scopes_http, status}}

      {:error, reason} ->
        {:error, {:app_scopes_request, reason}}
    end
  end

  defp enabled_scope?(
         %{
           "scope_type" => type,
           "grant_status" => 1,
           "scope_name" => name
         },
         type
       )
       when is_binary(name) and name != "",
       do: true

  defp enabled_scope?(_entry, _type), do: false

  defp api_origin(provider) do
    default = Map.fetch!(@default_api_origins, provider)

    case Adapter.endpoint(provider, "api_url", nil) do
      url when is_binary(url) and url != "" ->
        case URI.parse(url) do
          %URI{scheme: scheme, host: host, port: port}
          when is_binary(scheme) and is_binary(host) and host != "" ->
            default_port? =
              (scheme == "https" and port == 443) or (scheme == "http" and port == 80)

            if is_integer(port) and not default_port?,
              do: "#{scheme}://#{host}:#{port}",
              else: "#{scheme}://#{host}"

          _ ->
            default
        end

      _ ->
        default
    end
  end

  defp http_options, do: SystemsRuntime.get_env(:salix_store, :lark_app_scopes_http_options, [])

  # ---- bounded ETS cache ----

  defp cached(key) do
    now = SystemsClock.monotonic_time(:millisecond)

    with table when table != :undefined <- SystemsRuntime.ETS.whereis(@cache_table),
         [{^key, result, expires_at}] when expires_at > now <-
           SystemsRuntime.ETS.lookup(table, key) do
      {:hit, result}
    else
      _miss -> :miss
    end
  end

  defp put_cache(key, result, ttl_ms) do
    case SystemsRuntime.ETS.whereis(@cache_table) do
      :undefined ->
        :ok

      table ->
        if SystemsRuntime.ETS.info(table, :size) >= @cache_max,
          do: SystemsRuntime.ETS.delete_all_objects(table)

        expires_at = SystemsClock.monotonic_time(:millisecond) + ttl_ms
        SystemsRuntime.ETS.insert(table, {key, result, expires_at})
        :ok
    end
  end
end
