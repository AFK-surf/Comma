defmodule SalixAgent.AccountPool do
  @moduledoc "Salix-owned subscription accounts and SDK dispatch."
  alias SalixAgent.SubscriptionStore, as: Store
  alias SalixAgent.SubscriptionLog, as: Log
  alias SalixAgent.{Models, Profiles}

  @platform SalixStore.Ids.platform_tenant_id()

  # The Claude Code version Salix's runtimes run. Claude's usage endpoint lists
  # an account's limit resets only to Claude Code of a version that has them,
  # so the worker asks as that version.
  @runtime_lock Path.expand(
                  "../../../../runtime-images/runtime-dependencies.lock.json",
                  __DIR__
                )
  @external_resource @runtime_lock
  @claude_code_version @runtime_lock
                       |> File.read!()
                       |> Jason.decode!()
                       |> get_in(["claude", "version"])

  # The kinds of reset a person may ask for (systems/profiles quota.rs ResetKind).
  @reset_kinds ~w(session weekly model full credit)

  # One entry per subscription product. `flows` lists sign-in modes, default
  # first. The route names the client wire protocol and a reserved
  # `subscription://` base URL whose host identifies the provider; the worker
  # receives only the path, and the selected credential chooses its executor.
  @providers %{
    "codex" => %{
      flows: ["callback", "device"],
      llm_provider: "openai",
      protocol: "responses",
      base_url: "subscription://worker/v1"
    },
    "claude" => %{
      flows: ["callback"],
      llm_provider: "anthropic",
      protocol: "anthropic",
      base_url: "subscription://worker"
    },
    "grok" => %{
      flows: ["device"],
      llm_provider: "openai",
      protocol: "responses",
      base_url: "subscription://grok/v1",
      # The worker has no Grok compaction (see account-proxy/providers.go).
      native_compaction: false
    },
    "kimi-code" => %{
      flows: ["device"],
      llm_provider: "anthropic",
      protocol: "anthropic",
      base_url: "subscription://kimi-code"
    },
    "github-copilot" => %{
      flows: ["device"],
      llm_provider: "openai",
      protocol: "chat_completions",
      base_url: "subscription://github-copilot/v1"
    }
  }

  @doc "Subscription provider IDs that support sign-in and pooled inference."
  def providers, do: Map.keys(@providers)

  def provider?(provider), do: is_map_key(@providers, provider)

  # OpenCode Go signs in with an OpenCode Console account (`SalixAgent.OpenCodeConsole`);
  # the Profile it makes is an `opencode-go` key the Console renews.
  @console_source "opencode-go"

  @doc "Whether `provider` signs in (`begin_oauth/2`): a subscription, or OpenCode Go's Console account."
  def sign_in?(provider), do: provider?(provider) or provider == @console_source

  @doc """
  The per-provider dispatch seam: provider ID to `{protocol, base_url}` route.
  `resolve_config/2` merges this route with the model request ID, and
  `dispatch/4` maps the route back to the provider whose accounts it selects.
  """
  def route(provider) do
    case @providers[provider] do
      %{protocol: protocol, base_url: base_url, llm_provider: llm_provider} ->
        {:ok, %{"provider" => llm_provider, "protocol" => protocol, "base_url" => base_url}}

      nil ->
        {:error, :invalid_input}
    end
  end

  defp route_provider(config) do
    Enum.find_value(@providers, fn {provider, route} ->
      if {config["protocol"], config["base_url"]} == {route.protocol, route.base_url},
        do: provider
    end)
  end

  # Prepare a credential this many seconds before its stored expiry.
  @refresh_lead 30

  def connection(tenant) when is_binary(tenant) do
    key = SystemsRuntime.get_env(:salix_agent, :subscription_storage_key)

    if SalixStore.Ids.valid_tenant_id?(tenant) and is_binary(key) and byte_size(key) == 32,
      do: :ok,
      else: {:error, :not_configured}
  end

  def connection(_), do: {:error, :not_configured}

  def adapter(tenant, path, body, request_opts \\ []) do
    with :ok <- connection(tenant) do
      opts =
        cond do
          path == "/prepare" and body["force_refresh"] == true -> [timeout: 8_000]
          path == "/subscription/seal" -> [timeout: 2_000]
          path in ["/oauth/device/begin", "/oauth/device/poll"] -> [timeout: 30_000]
          true -> []
        end

      case SalixAgent.SubscriptionWorker.request(
             path,
             body,
             %{},
             Keyword.merge(opts, request_opts)
           ) do
        {:ok, data} ->
          Jason.decode(data)

        {:error, 401, _, _, _} when path in ["/prepare", "/quota"] ->
          {:error, :authorization_unavailable}

        {:error, status, _, _, _} when status in [400, 422] ->
          {:error, :invalid_input}

        {:error, status, code, _, _} ->
          if SalixAgent.SubscriptionWorker.rejected_before_execution?(status, code),
            do: {:error, {:worker_rejected, status, code}},
            else: {:error, :unavailable}

        _ ->
          {:error, :unavailable}
      end
    end
  end

  @doc "Codex access-only projection for trusted runtime delivery. The pool owns refresh."
  def codex_access(tenant, id, rejected_revision \\ nil) do
    with :ok <- connection(tenant),
         {:ok, record} <- Store.get(tenant, id),
         true <- usable_codex?(record),
         {:ok, credentials} <- Store.open(tenant, id, record["credentials"]),
         {:ok, record, credentials} <-
           runtime_prepare(tenant, record, credentials, rejected_revision),
         {:ok, current} <- Store.get(tenant, id),
         true <- usable_codex?(current) and current["credentials"] == record["credentials"],
         access when is_binary(access) and byte_size(access) > 0 <- credentials["access_token"],
         account when is_binary(account) and byte_size(account) > 0 <- credentials["account_id"],
         {:ok, expires, _} <- DateTime.from_iso8601(credentials["expired"] || ""),
         true <- DateTime.diff(expires, SystemsClock.utc_now()) > 30 do
      {:ok,
       %{
         "credential_kind" => "subscription_oauth",
         "subscription_account_id" => id,
         "access_token" => access,
         "chatgpt_account_id" => account,
         "expires_at" => DateTime.to_unix(expires),
         "credential_revision" => record["credential_revision"] || record["version"],
         "account_version" => current["version"]
       }}
    else
      _ -> {:error, :subscription_access_unavailable}
    end
  end

  @doc "Typed runtime credential projection for one authoritative native target."
  def runtime_access(tenant, id, provider, rejected_revision \\ nil)

  def runtime_access(tenant, id, "codex", rejected_revision),
    do: codex_access(tenant, id, rejected_revision)

  def runtime_access(tenant, id, "claude", rejected_revision) do
    with {:ok, record} <- Store.get(tenant, id) do
      if record["credential"] == "subscription" do
        claude_oauth_access(tenant, record, rejected_revision)
      else
        provider_key_access(tenant, id, "claude")
      end
    end
  end

  def runtime_access(_, _, _, _), do: {:error, :subscription_access_unavailable}

  defp provider_key_access(tenant, id, provider) do
    with :ok <- connection(tenant),
         {:ok, record} <- Store.get(tenant, id),
         true <- record["credential"] == "api_key",
         true <- record["disabled"] == false,
         true <- provider in compatible_runtimes(Store.connection(record)["protocol"]),
         {:ok, %{"api_key" => api_key}} <- Store.open(tenant, id, record["credentials"]),
         true <- is_binary(api_key) and byte_size(api_key) > 0 do
      {:ok,
       %{
         "credential_kind" => "provider_api_key",
         "subscription_account_id" => id,
         "connection" => Store.connection(record),
         "api_key" => api_key,
         "account_version" => record["version"]
       }}
    else
      _ -> {:error, :subscription_access_unavailable}
    end
  end

  defp claude_oauth_access(tenant, record, rejected) do
    id = record["id"]

    with :ok <- connection(tenant),
         true <-
           record["source"] == "claude" and record["status"] == "ok" and
             record["disabled"] == false,
         {:ok, credentials} <- Store.open(tenant, id, record["credentials"]),
         {:ok, record, credentials} <- runtime_prepare(tenant, record, credentials, rejected),
         {:ok, current} <- Store.get(tenant, id),
         true <-
           current["disabled"] == false and current["status"] == "ok" and
             current["credentials"] == record["credentials"],
         token when is_binary(token) and byte_size(token) > 0 <- credentials["access_token"],
         {:ok, expires, _} <- DateTime.from_iso8601(credentials["expired"] || ""),
         true <- DateTime.diff(expires, SystemsClock.utc_now()) > 30 do
      {:ok,
       %{
         "credential_kind" => "subscription_oauth",
         "subscription_account_id" => id,
         "access_token" => token,
         "expires_at" => DateTime.to_unix(expires),
         "credential_revision" => record["credential_revision"] || record["version"],
         "account_version" => current["version"]
       }}
    else
      _ -> {:error, :subscription_access_unavailable}
    end
  end

  defdelegate compatible_runtimes(protocol), to: Store

  defp usable_codex?(record),
    do:
      subscription?(record) and record["source"] == "codex" and record["status"] == "ok" and
        record["disabled"] == false

  defp subscription?(record), do: record["credential"] == "subscription"

  defp runtime_prepare(tenant, record, credentials, rejected_revision) do
    expires_soon =
      case DateTime.from_iso8601(credentials["expired"] || "") do
        {:ok, expires, _} -> DateTime.diff(expires, SystemsClock.utc_now()) < 300
        _ -> true
      end

    rejected =
      is_binary(rejected_revision) and
        rejected_revision == (record["credential_revision"] || record["version"])

    if expires_soon or rejected,
      do: refresh(tenant, record, true),
      else: {:ok, record, credentials}
  end

  def list(tenant, after_id \\ "", view \\ :all) do
    with :ok <- connection(tenant), do: Store.list(tenant, after_id, view)
  end

  def create(tenant, %{"credential_kind" => "subscription_oauth"} = attrs) do
    Log.context([tenant_id: tenant], fn ->
      Log.span("subscription_account_create", [], fn ->
        with true <- provider?(attrs["provider"]),
             {:ok, data} <- adapter(tenant, "/normalize", attrs),
             {:ok, record} <-
               Store.connect(tenant, attrs["provider"], data["email"], data["credentials"]) do
          # The imported credentials are already normalized. A failed details
          # read must not turn a saved account into a failed import.
          result =
            Log.span("subscription_account_quota", [account_id: record["id"]], fn ->
              fetch_quota(tenant, record, data["credentials"], timeout: 8_000)
            end)

          case result do
            {:ok, account} -> {:ok, account}
            _ -> {:ok, Store.public(record)}
          end
        else
          false -> {:error, :invalid_input}
          other -> other
        end
      end)
    end)
  end

  # A Profile: an API key for a catalog source. The source decides the endpoint,
  # protocols and auth scheme; a user endpoint is accepted where the source has
  # none (Azure, Cloudflare, Custom).
  def create(tenant, %{"credential_kind" => "provider_api_key", "source" => _} = attrs) do
    create_source_key(tenant, Store.id(), attrs)
  end

  def create(tenant, %{"credential_kind" => "provider_api_key"} = attrs) do
    Log.context([tenant_id: tenant], fn ->
      Log.span("provider_account_create", [], fn ->
        with :ok <- connection(tenant),
             {:ok, value} <- provider_value(Map.delete(attrs, "credential_kind")),
             id = Store.id(),
             {:ok, ciphertext} <- Store.seal(tenant, id, value.credentials),
             {:ok, record} <-
               Store.create(
                 tenant,
                 value.public
                 |> Map.merge(%{
                   "id" => id,
                   "credential" => "api_key",
                   "source" => "custom",
                   "status" => "ok",
                   "credentials" => ciphertext,
                   "disabled" => false
                 })
               ) do
          {:ok, Store.public(record)}
        end
      end)
    end)
  end

  def create(_, _), do: {:error, :invalid_input}

  @doc "Create or recover a platform API key with the Admin command ID as its identity."
  def create_platform_key(command_id, attrs) when is_binary(command_id) do
    id = "admin_" <> command_id

    case Store.get(@platform, id) do
      {:ok, %{"credential" => "api_key"} = record} -> {:ok, Store.public(record)}
      {:error, :not_found} -> create_source_key(@platform, id, attrs)
      error -> error
    end
  end

  defp create_source_key(tenant, id, attrs) do
    Log.context([tenant_id: tenant], fn ->
      Log.span("provider_account_create", [], fn ->
        with :ok <- connection(tenant),
             {:ok, value, credentials} <- source_value(tenant, attrs),
             {:ok, ciphertext} <- Store.seal(tenant, id, credentials),
             {:ok, record} <-
               Store.create(
                 tenant,
                 Map.merge(value, %{
                   "id" => id,
                   "credential" => "api_key",
                   "status" => "ok",
                   "credentials" => ciphertext,
                   "disabled" => false
                 })
               ) do
          {:ok, Store.public(record)}
        end
      end)
    end)
  end

  # What an API key's edit may change together: its name, its serving
  # `priority` and its key. One write applies them all or none; a new key
  # needs the Profile unbound, as replacing it alone does.
  @key_edits ~w(name priority api_key)

  def update(tenant, id, attrs) do
    Log.context([tenant_id: tenant, account_id: id], fn ->
      Log.span("account_update", [], fn ->
        with {:ok, record} <- Store.get(tenant, id),
             {:ok, updated} <- update_record(tenant, record, attrs) do
          {:ok, Store.public(updated)}
        end
      end)
    end)
  end

  # The models a Profile does not offer, by model id. Stored as exclusions,
  # so a model the catalog adds later starts offered.
  defp update_record(
         tenant,
         %{"credential" => kind} = record,
         %{"disabled_models" => models, "version" => expected} = attrs
       )
       when kind in ["subscription", "api_key"] and map_size(attrs) == 2 do
    with {:ok, models} <- disabled_models(models) do
      Store.update_edition(tenant, record["id"], expected, fn current ->
        Store.update(tenant, Map.put(current, "disabled_models", models), current["version"])
      end)
    end
  end

  # A platform operator can replace the map or clear it with an empty map.
  defp update_record(
         @platform = tenant,
         %{"credential" => "api_key"} = record,
         %{"route_overrides" => overrides, "version" => expected} = attrs
       )
       when map_size(attrs) == 2 do
    Store.update_edition(tenant, record["id"], expected, fn current ->
      with {:ok, overrides} <-
             route_overrides(tenant, overrides, with_endpoints(current)["endpoints"]) do
        Store.update(tenant, Map.put(current, "route_overrides", overrides), current["version"])
      end
    end)
  end

  # Whether a ChatGPT plan may go on with its credits once a window is used up:
  # its owner's choice, since credits are paid for.
  defp update_record(
         tenant,
         %{"credential" => "subscription", "source" => "codex"} = record,
         %{"use_credits" => use_credits, "version" => expected} = attrs
       )
       when is_boolean(use_credits) and map_size(attrs) == 2 do
    Store.update_edition(tenant, record["id"], expected, fn current ->
      Store.update(tenant, Map.put(current, "use_credits", use_credits), current["version"])
    end)
  end

  defp update_record(
         tenant,
         %{"credential" => "subscription"} = record,
         %{
           "name" => _,
           "version" => expected
         } = attrs
       )
       when map_size(attrs) == 2 do
    with {:ok, name} <- provider_name(attrs["name"]) do
      Store.update_edition(tenant, record["id"], expected, fn current ->
        Store.update(tenant, Map.put(current, "name", name), current["version"])
      end)
    end
  end

  defp update_record(tenant, %{"credential" => "subscription"} = record, attrs) do
    expected = attrs["version"]

    # A stale edition fails before the credential normalization call.
    replacing_credentials? = not is_nil(attrs["credentials"])

    with true <-
           is_binary(expected) and Store.edition(record["version"]) == Store.edition(expected),
         {:ok, replace} <- replacement(tenant, record, attrs["credentials"]) do
      Store.update_edition(tenant, record["id"], expected, fn current ->
        next = current |> replace.() |> Map.merge(Map.take(attrs, ["disabled"]))

        with {:ok, saved} <- Store.update(tenant, next, current["version"]),
             {:ok, _} <-
               if(replacing_credentials?,
                 do: Store.reset_quota_poll(tenant, record["id"]),
                 else: {:ok, :unchanged}
               ),
             {:ok, _} <-
               if(
                 saved["status"] == "ok" and saved["disabled"] == false and
                   (replacing_credentials? or current["disabled"] == true or
                      current["status"] != "ok"),
                 do: Store.wake_runtime_bindings(tenant, record["id"]),
                 else: {:ok, :unchanged}
               ) do
          {:ok, saved}
        end
      end)
    else
      false -> {:error, :conflict}
      other -> other
    end
  end

  defp update_record(tenant, %{"credential" => "api_key"} = record, attrs) do
    expected = attrs["version"]
    edited = Map.keys(attrs) -- ["version"]

    cond do
      Map.has_key?(attrs, "version") and edited != [] and edited -- @key_edits == [] ->
        edit_key(tenant, record, attrs)

      Map.keys(attrs) |> Enum.sort() == ["disabled", "version"] and is_boolean(attrs["disabled"]) ->
        Store.update_edition(tenant, record["id"], expected, fn current ->
          with {:ok, saved} <-
                 Store.update(
                   tenant,
                   Map.put(current, "disabled", attrs["disabled"]),
                   current["version"]
                 ),
               {:ok, _} <-
                 if(current["disabled"] == true and attrs["disabled"] == false,
                   do: Store.wake_runtime_bindings(tenant, record["id"]),
                   else: {:ok, :unchanged}
                 ) do
            {:ok, saved}
          end
        end)

      Map.keys(attrs) |> Enum.sort() == ["connection", "credentials", "version"] ->
        with {:ok, value} <-
               provider_value(%{
                 "name" => record["name"],
                 "connection" => attrs["connection"],
                 "credentials" => attrs["credentials"]
               }) do
          Store.update_edition(
            tenant,
            record["id"],
            expected,
            fn current ->
              with {:ok, ciphertext} <- Store.seal(tenant, record["id"], value.credentials) do
                Store.update(
                  tenant,
                  current
                  |> Map.merge(Map.take(value.public, ~w(endpoint protocol auth)))
                  |> Map.put("credentials", ciphertext),
                  current["version"]
                )
              end
            end,
            true
          )
        end

      true ->
        {:error, :invalid_input}
    end
  end

  defp update_record(_, _, _), do: {:error, :invalid_input}

  defp edit_key(tenant, record, attrs) do
    with {:ok, name} <- optional_edit(attrs, "name", &provider_name/1),
         {:ok, priority} <- optional_edit(attrs, "priority", &priority/1),
         {:ok, key} <-
           optional_edit(attrs, "api_key", fn key ->
             if is_binary(record["source"]),
               do: source_key(record["source"], key),
               else: {:error, :invalid_input}
           end) do
      new_key? = Map.has_key?(attrs, "api_key")

      Store.update_edition(
        tenant,
        record["id"],
        attrs["version"],
        fn current ->
          with {:ok, next} <- put_new_key(tenant, current, new_key?, key) do
            next =
              next
              |> put_edit("name", name)
              |> put_edit("priority", priority)

            Store.update(tenant, next, current["version"])
          end
        end,
        new_key?
      )
    end
  end

  defp optional_edit(attrs, field, validate) do
    if Map.has_key?(attrs, field), do: validate.(attrs[field]), else: {:ok, :keep}
  end

  defp put_edit(record, _field, :keep), do: record
  defp put_edit(record, field, value), do: Map.put(record, field, value)

  defp put_new_key(_tenant, current, false, _key), do: {:ok, current}

  defp put_new_key(tenant, current, true, key) do
    with {:ok, ciphertext} <- Store.seal(tenant, current["id"], key_credentials(key)) do
      {:ok, current |> Map.put("credentials", ciphertext) |> put_key_hint(key)}
    end
  end

  @priority_range -1000..1000

  # An API key's place in the serving order: higher serves first.
  defp priority(value) when is_integer(value) and value in @priority_range, do: {:ok, value}
  defp priority(_), do: {:error, :invalid_input}

  # The change replacing credentials makes to an account, applied to the
  # account as it is when the write takes its lock.
  defp replacement(_tenant, _record, nil), do: {:ok, & &1}

  defp replacement(tenant, record, credentials) do
    with {:ok, data} <-
           adapter(tenant, "/normalize", %{
             "provider" => record["source"],
             "credentials" => credentials
           }),
         {:ok, ciphertext} <- Store.seal(tenant, record["id"], data["credentials"]) do
      {:ok,
       fn current ->
         current
         |> Map.merge(%{
           "credentials" => ciphertext,
           "credential_revision" => Store.id(),
           "email" => data["email"],
           "status" => "ok",
           "prepared" => false
         })
         |> Map.drop([
           "quota",
           "expires_at",
           "cooldown_until",
           "refresh_deadline",
           "reset_attempt",
           "outage_dismissed_epoch",
           "models",
           "model_info",
           "models_checked_at",
           "models_revision"
         ])
       end}
    end
  end

  def delete(tenant, id, version) do
    Log.context([tenant_id: tenant, account_id: id], fn ->
      Log.span("account_delete", [], fn ->
        with {:ok, record} <- Store.get(tenant, id) do
          Store.delete_edition(tenant, id, version, record["credential"] == "api_key")
        else
          {:error, :not_found} -> {:error, :conflict}
          other -> other
        end
      end)
    end)
  end

  def list_bindings(tenant, account_id, after_id \\ 0) do
    with :ok <- connection(tenant),
         {:ok, _} <- Store.get(tenant, account_id),
         do: Store.list_bindings(tenant, account_id, after_id)
  end

  @source_fields ~w(credential_kind source name api_key base_url protocol models model_info priority route_overrides)
  @wire %{
    "anthropic" => "anthropic_messages",
    "chat_completions" => "openai_completions",
    "responses" => "openai_responses"
  }

  defp source_value(tenant, attrs) do
    with true <- Enum.all?(Map.keys(attrs), &(&1 in @source_fields)),
         {:ok, %{"kind" => "api_key"} = source} <- SalixAgent.Models.source(attrs["source"]),
         # A platform-only source (an internal gateway) is the platform's alone.
         true <- source["platform_only"] != true or tenant == platform_tenant(),
         {:ok, key} <- source_key(attrs["source"], attrs["api_key"]),
         {:ok, name} <- provider_name(attrs["name"] || source["name"] <> " API Key"),
         {:ok, priority} <- optional_edit(attrs, "priority", &priority/1),
         {:ok, endpoints} <- source_endpoints(source, attrs, tenant),
         {:ok, overrides} <-
           optional_edit(attrs, "route_overrides", &route_overrides(tenant, &1, endpoints)) do
      protocol = Enum.find(source["protocols"], &Map.has_key?(endpoints, &1))
      # Anthropic and an Anthropic-native Custom endpoint take `x-api-key`.
      auth = if attrs["source"] in ["anthropic", "custom"], do: "api_key", else: "bearer"

      # An internal gateway (a platform-only source) may sit on the cluster's
      # own network, without TLS; so may any platform Profile, which only the
      # platform's operators and deployment configuration create (a local or
      # self-hosted installation's one model).
      platform? = source["platform_only"] == true or tenant == platform_tenant()

      schemes =
        if platform?,
          do: ["https", "http"],
          else: ["https"]

      with {:ok, connection} <-
             provider_connection(
               %{
                 "endpoint" => endpoints[protocol],
                 "protocol" => @wire[protocol],
                 "auth_scheme" => if(protocol == "anthropic", do: auth, else: "bearer")
               },
               schemes,
               platform?
             ) do
        {:ok,
         %{
           "source" => attrs["source"],
           "name" => name,
           "endpoints" => endpoints
         }
         |> Map.merge(stored_connection(connection))
         |> put_key_hint(key)
         |> put_edit("priority", priority)
         |> put_edit("route_overrides", overrides)
         |> Map.merge(custom_models(attrs)), key_credentials(key)}
      end
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_input}
    end
  end

  defp route_overrides(@platform, overrides, endpoints)
       when is_map(overrides) and is_map(endpoints) do
    if Enum.all?(overrides, fn
         {catalog_id, %{"request" => request, "protocol" => protocol} = route}
         when map_size(route) == 2 and is_binary(request) and byte_size(request) in 1..200 ->
           match?({:ok, _}, Models.get(catalog_id)) and Map.has_key?(endpoints, protocol) and
             String.trim(request) == request and not control?(request)

         _ ->
           false
       end),
       do: {:ok, overrides},
       else: {:error, :invalid_input}
  end

  defp route_overrides(_tenant, _overrides, _endpoints), do: {:error, :invalid_input}

  # The source's own endpoints, or the user's one where the source has none.
  # A user endpoint serves one protocol: the source's only one, or the chosen one.
  # A member's endpoint must be a public destination (the egress policy); the
  # platform's own endpoints — a platform-only source, or any endpoint the
  # platform tenant's operators configure — may sit on the cluster's own
  # network, as the schemes above already allow.
  defp source_endpoints(source, attrs, tenant) do
    platform? = source["platform_only"] == true or tenant == platform_tenant()

    case {source["endpoint_required"] == true, attrs["base_url"], attrs["protocol"]} do
      {false, nil, nil} ->
        {:ok, source["endpoints"]}

      {true, url, protocol} when is_binary(url) ->
        protocol = protocol || if(length(source["protocols"]) == 1, do: hd(source["protocols"]))

        if protocol in source["protocols"] and
             (platform? or SalixAgent.ModelDiscovery.public_endpoint?(url)),
           do: {:ok, %{protocol => SalixAgent.ModelDiscovery.normalize_url(url, protocol)}},
           else: {:error, :invalid_input}

      _ ->
        {:error, :invalid_input}
    end
  end

  # A Custom endpoint lists the model ids it serves (from model discovery).
  # One bad id drops only that id, not the endpoint's other models.
  defp custom_models(%{"source" => "custom", "models" => models} = attrs)
       when is_list(models) and length(models) <= 500 do
    models =
      models
      |> Enum.filter(&(is_binary(&1) and &1 != "" and byte_size(&1) <= 200))
      |> Enum.uniq()

    info = model_info(attrs["model_info"], models)
    if info == %{}, do: %{"models" => models}, else: %{"models" => models, "model_info" => info}
  end

  defp custom_models(_), do: %{}

  # Keep the model metadata that Profiles can expose to clients.
  defp model_info(info, models) when is_map(info) do
    for {model, fields} <- info, model in models, is_map(fields), into: %{} do
      {model,
       %{
         "name" => model_name(fields["name"]),
         "release_date" => SalixAgent.Models.discovery_date(fields["release_date"]),
         "context_tokens" => positive(fields["context_tokens"]),
         "max_tokens" => positive(fields["max_tokens"]),
         "images" => if(is_boolean(fields["images"]), do: fields["images"]),
         "efforts" => efforts(fields["efforts"])
       }
       |> Map.reject(fn {_key, value} -> value in [nil, []] end)}
    end
    |> Map.reject(fn {_model, fields} -> fields == %{} end)
  end

  defp model_info(_info, _models), do: %{}

  defp model_name(name) when is_binary(name) do
    name = String.trim(name)
    if byte_size(name) in 1..120, do: name
  end

  defp model_name(_name), do: nil

  defp positive(value) when is_integer(value) and value > 0 and value <= 10_000_000, do: value
  defp positive(_), do: nil

  defp efforts(values) when is_list(values) and length(values) <= 10,
    do: Enum.filter(values, &(is_binary(&1) and &1 != "" and byte_size(&1) <= 32))

  defp efforts(_), do: []

  # A Custom endpoint (Ollama, a self-hosted gateway) may need no key: then it
  # has no key at all, and dispatch sends no auth header. Every catalog source
  # needs one.
  defp source_key("custom", key) when key in [nil, ""], do: {:ok, nil}
  defp source_key(_source, key), do: provider_key(%{"api_key" => key})

  defp key_credentials(nil), do: %{}
  defp key_credentials(key), do: %{"api_key" => key}

  # A keyless Profile has no hint; the public `key_hint` is then null.
  defp put_key_hint(record, nil), do: Map.delete(record, "key_hint")
  defp put_key_hint(record, key), do: Map.put(record, "key_hint", key_hint(key))

  # Enough to tell keys apart in a list; never enough to use one. Only a long
  # key shows its last four characters; a shorter key shows none, so four
  # characters are never a large part of it.
  defp key_hint(key) do
    key = String.trim(key)
    if String.length(key) >= 20, do: "…" <> String.slice(key, -4, 4), else: "…"
  end

  defp provider_value(attrs) when is_map(attrs) and map_size(attrs) == 3 do
    with {:ok, name} <- provider_name(attrs["name"]),
         {:ok, connection} <- provider_connection(attrs["connection"], ["https"], false),
         {:ok, api_key} <- provider_key(attrs["credentials"]) do
      {:ok,
       %{
         public: Map.merge(%{"name" => name}, stored_connection(connection)),
         credentials: %{"api_key" => api_key}
       }}
    end
  end

  defp provider_value(_), do: {:error, :invalid_input}

  defp provider_name(name) when is_binary(name) do
    name = String.trim(name)

    if name != "" and String.length(name) <= 80 and byte_size(name) <= 320 and not control?(name),
      do: {:ok, name},
      else: {:error, :invalid_input}
  end

  defp provider_name(_), do: {:error, :invalid_input}

  @disabled_models_limit 500

  defp disabled_models(models)
       when is_list(models) and length(models) <= @disabled_models_limit do
    if Enum.all?(
         models,
         &(is_binary(&1) and &1 != "" and byte_size(&1) <= 200 and not control?(&1))
       ),
       do: {:ok, Enum.uniq(models)},
       else: {:error, :invalid_input}
  end

  defp disabled_models(_), do: {:error, :invalid_input}

  # Whether a Profile's owner turned this model off for it.
  defp excluded?(record, model), do: model in List.wrap(record["disabled_models"])

  defp provider_connection(connection, schemes, platform?)

  defp provider_connection(connection, schemes, platform?)
       when is_map(connection) and map_size(connection) == 3 do
    endpoint = connection["endpoint"]
    protocol = connection["protocol"]
    auth_scheme = connection["auth_scheme"]
    uri = if is_binary(endpoint), do: URI.parse(endpoint), else: %URI{}

    valid_pair =
      {protocol, auth_scheme} in [
        {"anthropic_messages", "bearer"},
        {"anthropic_messages", "api_key"},
        {"openai_completions", "bearer"},
        {"openai_responses", "bearer"}
      ]

    if is_binary(endpoint) and byte_size(endpoint) <= 2048 and not control?(endpoint) and
         uri.scheme in schemes and is_binary(uri.host) and uri.host != "" and is_nil(uri.userinfo) and
         is_nil(uri.query) and is_nil(uri.fragment) and valid_pair and
         (platform? or SalixAgent.ModelDiscovery.public_endpoint?(endpoint)) do
      {:ok, Map.take(connection, ~w(endpoint protocol auth_scheme))}
    else
      {:error, :invalid_input}
    end
  end

  defp provider_connection(_, _, _), do: {:error, :invalid_input}

  # A key's address as the Profile stores it (Store.connection gives it back).
  defp stored_connection(connection) do
    %{
      "endpoint" => connection["endpoint"],
      "protocol" => Store.stored_protocol(connection["protocol"]),
      "auth" => connection["auth_scheme"]
    }
    |> Map.reject(fn {_, v} -> is_nil(v) end)
  end

  defp provider_key(%{"api_key" => api_key})
       when is_binary(api_key) and byte_size(api_key) > 0 and byte_size(api_key) <= 16_384 do
    if control?(api_key), do: {:error, :invalid_input}, else: {:ok, api_key}
  end

  defp provider_key(_), do: {:error, :invalid_input}

  defp control?(value), do: String.match?(value, ~r/[\x00-\x1F\x7F]/u)

  # Claim before external refresh. If the process dies or the response is lost,
  # the account remains unavailable until reauthorization replaces its material.
  # A late result cannot overwrite a replacement or resurrect a deleted record.
  defp prepare(tenant, record) do
    if subscription?(record) and record["status"] == "ok" and record["prepared"] == true and
         not expiring?(record["expires_at"], @refresh_lead) do
      with {:ok, credentials} <- Store.open(tenant, record["id"], record["credentials"]),
           do: {:ok, record, credentials}
    else
      if subscription?(record), do: refresh(tenant, record), else: {:error, :invalid_input}
    end
  end

  defp expiring?(nil, _lead), do: false

  defp expiring?(value, lead) do
    case DateTime.from_iso8601(value) do
      {:ok, time, _} -> DateTime.diff(time, SystemsClock.utc_now()) < lead
      _ -> false
    end
  end

  defp refreshable_status?(%{"status" => "ok"}), do: true

  defp refreshable_status?(%{"status" => "login", "refresh_deadline" => deadline})
       when is_integer(deadline),
       do: deadline <= SystemsClock.system_time(:second)

  defp refreshable_status?(_record), do: false

  defp refresh(tenant, record, force \\ false)

  # CMFT station-managed profiles hand over OAuth refresh tokens to the
  # station exclusively after one-time handover; cloud refresh must never run.
  defp refresh(_tenant, %{"managed_by" => "cmft_station"}, _force),
    do: {:error, :managed_by_cmft_station}

  defp refresh(tenant, record, force) do
    Log.context([tenant_id: tenant, account_id: record["id"], provider: record["source"]], fn ->
      Log.span("subscription_account_refresh", [], fn ->
        with true <- refreshable_status?(record),
             true <- subscription?(record),
             {:ok, claimed} <-
               Store.update_background(
                 tenant,
                 Map.merge(record, %{
                   "status" => "login",
                   "refresh_deadline" =>
                     SystemsClock.system_time(:second) +
                       if(force, do: 10, else: div(SalixAgent.LLM.request_timeout_ms(), 1000) + 5)
                 }),
                 record["version"]
               ),
             {:ok, credentials} <- Store.open(tenant, record["id"], record["credentials"]),
             {:ok, data} <-
               prepare_admitted(tenant, record, claimed, credentials, force),
             {:ok, ciphertext} <- Store.seal(tenant, record["id"], data["credentials"]),
             {:ok, saved} <-
               Store.apply_background(
                 tenant,
                 record["id"],
                 &still_claimed?(&1, claimed),
                 fn current ->
                   current
                   |> Map.delete("outage_dismissed_epoch")
                   |> Map.merge(%{
                     "status" => "ok",
                     "refresh_deadline" => nil,
                     "credentials" => ciphertext,
                     "credential_revision" => Store.id(),
                     "email" => data["email"],
                     "prepared" => true,
                     "expires_at" => data["credentials"]["expired"]
                   })
                 end
               ) do
          {:ok, saved, data["credentials"]}
        else
          false -> {:error, :authorization_unavailable}
          other -> other
        end
      end)
    end)
  end

  defp prepare_admitted(tenant, record, claimed, credentials, force) do
    case adapter(tenant, "/prepare", %{
           "provider" => record["source"],
           "force_refresh" => force,
           "credentials" => credentials
         }) do
      {:error, _} = error ->
        # Only an explicit authentication rejection requires sign-in. Transient
        # failures release this claim back to `"ok"` without changing replacement
        # credentials (even when recovering an expired refresh claim).
        status =
          if error == {:error, :authorization_unavailable}, do: "login", else: "ok"

        with {:ok, _} <-
               Store.apply_background(
                 tenant,
                 record["id"],
                 &still_claimed?(&1, claimed),
                 &Map.merge(&1, %{"status" => status, "refresh_deadline" => nil})
               ),
             do: error

      result ->
        result
    end
  end

  # The account still holds this refresh's claim on the same credentials: no
  # replacement, deletion or other refresh came in between.
  defp still_claimed?(current, claimed) do
    current["status"] == "login" and
      current["refresh_deadline"] == claimed["refresh_deadline"] and
      current["credential_revision"] == claimed["credential_revision"]
  end

  # The account still has the credentials a background answer was about.
  defp same_credentials?(current, record),
    do: current["credential_revision"] == record["credential_revision"]

  # A quota answer read for `record` is still the newest: no other quota write
  # and no reset since. A slow poll's answer from before a reset must not
  # replace the quota the reset's own read wrote.
  defp quota_still_current?(current, record) do
    same_credentials?(current, record) and current["quota"] == record["quota"] and
      current["reset_attempt"] == record["reset_attempt"]
  end

  def quota(tenant, id) do
    Log.context([tenant_id: tenant, account_id: id], fn ->
      Log.span("subscription_account_quota", [], fn ->
        with {:ok, record} <- Store.get(tenant, id),
             true <- record["managed_by"] != "cmft_station",
             true <- subscription?(record),
             {:ok, record, credentials} <- prepare(tenant, record) do
          fetch_quota(tenant, record, credentials)
        else
          false -> {:error, :invalid_input}
          other -> other
        end
      end)
    end)
  end

  defp fetch_quota(tenant, record, credentials, opts \\ []) do
    retried? = Keyword.get(opts, :retried_after_refresh, false)
    request_opts = Keyword.delete(opts, :retried_after_refresh)

    case adapter(
           tenant,
           "/quota",
           %{
             "provider" => record["source"],
             "credentials" => credentials,
             "client_version" => @claude_code_version
           },
           request_opts
         ) do
      {:ok, %{"body" => answer}} ->
        with {:ok, saved} <-
               Store.apply_background(
                 tenant,
                 record["id"],
                 &quota_still_current?(&1, record),
                 &Map.put(&1, "quota", SalixAgent.Profiles.quota(record["source"], answer))
               ) do
          {:ok, Store.public(saved)}
        end

      {:ok, _not_an_answer} ->
        {:error, :quota_unavailable}

      {:error, :authorization_unavailable} ->
        confirm_quota_auth_failure(tenant, record, request_opts, retried?)

      other ->
        other
    end
  end

  defp confirm_quota_auth_failure(tenant, record, request_opts, false) do
    if record["source"] in ["codex", "claude"] and
         record["managed_by"] != "cmft_station" and
         subscription?(record) do
      with {:ok, current} <- Store.get(tenant, record["id"]),
           true <- same_credentials?(current, record),
           {:ok, refreshed, new_credentials} <- refresh(tenant, current, true) do
        fetch_quota(
          tenant,
          refreshed,
          new_credentials,
          Keyword.put(request_opts, :retried_after_refresh, true)
        )
      else
        false -> {:error, :conflict}
        {:error, _} = error -> error
      end
    else
      {:error, :authorization_unavailable}
    end
  end

  defp confirm_quota_auth_failure(_tenant, _record, _request_opts, true),
    do: {:error, :authorization_unavailable}

  # Persist the logical attempt before the external side effect. An uncertain
  # response leaves its key available for retry, including after a UI reconnect.
  # `kind`: which of the resets the quota lists to use (none: any).
  def reset_quota(tenant, id, %{"version" => version, "request_id" => key} = attrs)
      when is_binary(version) and is_binary(key) do
    kind = attrs["kind"]

    Log.context([tenant_id: tenant, account_id: id], fn ->
      Log.span("subscription_account_reset", [], fn ->
        with :ok <- connection(tenant),
             true <- Regex.match?(~r/^[A-Za-z0-9_-]{16,128}$/, key),
             true <- is_nil(kind) or kind in @reset_kinds,
             {:ok, record} <- Store.get(tenant, id),
             true <- record["source"] in ["codex", "claude"],
             true <- record["status"] == "ok",
             :ok <- reset_admission(record, version, key),
             {:ok, record, credentials} <- prepare(tenant, record),
             {:ok, claimed} <- claim_reset(tenant, record, key, kind),
             {:ok, result} <- execute_reset(tenant, claimed, credentials),
             {:ok, saved, outcome} <- settle_reset(tenant, claimed, result) do
          # Do not turn a completed reset into a failed mutation if this read fails.
          case quota(tenant, id) do
            {:ok, account} ->
              {:ok, %{"outcome" => outcome, "account" => account, "quota_refreshed" => true}}

            _ ->
              {:ok,
               %{
                 "outcome" => outcome,
                 "account" => Store.public(saved),
                 "quota_refreshed" => false
               }}
          end
        else
          false -> {:error, :invalid_input}
          error -> error
        end
      end)
    end)
  end

  def reset_quota(_, _, _), do: {:error, :invalid_input}

  defp reset_admission(record, version, key) do
    case record["reset_attempt"] do
      %{"request_id" => ^key} -> :ok
      %{"outcome" => "pending"} -> {:error, :reset_in_progress}
      _ -> if record["version"] == version, do: :ok, else: {:error, :conflict}
    end
  end

  # The attempt keeps its kind, so a retry with the same key uses the same kind.
  defp claim_reset(tenant, record, key, kind) do
    case record["reset_attempt"] do
      %{"request_id" => ^key} ->
        {:ok, record}

      _ ->
        attempt =
          %{"request_id" => key, "outcome" => "pending"}
          |> then(&if(kind, do: Map.put(&1, "kind", kind), else: &1))

        Store.update_background(
          tenant,
          Map.put(record, "reset_attempt", attempt),
          record["version"]
        )
    end
  end

  defp execute_reset(tenant, record, credentials) do
    attempt = record["reset_attempt"]

    if attempt["outcome"] == "pending" do
      case adapter(tenant, "/quota/reset", %{
             "provider" => record["source"],
             "credentials" => credentials,
             "client_version" => @claude_code_version,
             "redeem_request_id" => attempt["request_id"],
             "kind" => attempt["kind"] || ""
           }) do
        {:ok, %{"code" => code} = result}
        when code in ~w(reset already_redeemed nothing_to_reset no_credit unavailable) ->
          {:ok, result}

        _ ->
          {:error, :reset_pending}
      end
    else
      {:ok, %{"code" => attempt["outcome"]}}
    end
  end

  # Records the reset's outcome once. A request with the same key that settles
  # second (the page retries a pending key) reads the recorded outcome
  # instead of replacing it.
  defp settle_reset(tenant, record, result) do
    if record["reset_attempt"]["outcome"] == result["code"] do
      {:ok, record, result["code"]}
    else
      key = record["reset_attempt"]["request_id"]
      # Keep observed quota until the follow-up read succeeds. Never invent 100%.
      case Store.apply_background(
             tenant,
             record["id"],
             &(same_credentials?(&1, record) and
                 match?(%{"reset_attempt" => %{"request_id" => ^key, "outcome" => "pending"}}, &1)),
             &put_in(&1, ["reset_attempt", "outcome"], result["code"])
           ) do
        {:ok, saved} ->
          {:ok, saved, result["code"]}

        _ ->
          case Store.get(tenant, record["id"]) do
            {:ok, %{"reset_attempt" => %{"request_id" => ^key, "outcome" => outcome}} = current}
            when outcome != "pending" ->
              {:ok, current, outcome}

            _ ->
              {:error, :reset_pending}
          end
      end
    end
  end

  def models(tenant, provider) when provider in ["codex", "claude"] do
    with :ok <- connection(tenant),
         {:ok, record} <- Store.discovery_account(tenant, provider) do
      profile_model_discovery(tenant, record)
    end
  end

  defp profile_model_discovery(tenant, record) do
    case discover_subscription_models(tenant, record) do
      {:ok, _prepared, body} -> {:ok, body}
      {:error, reason, _prepared} -> {:error, reason}
      other -> other
    end
  end

  defp discover_subscription_models(tenant, record) do
    with {:ok, prepared, credentials} <- prepare(tenant, record) do
      case adapter(tenant, "/models", %{
             "provider" => prepared["source"],
             "credentials" => credentials
           }) do
        {:ok, body} -> {:ok, prepared, body}
        {:error, reason} -> {:error, reason, prepared}
      end
    end
  end

  # How long a subscription Profile's listed models stand before its source is asked again.
  @models_ttl_seconds 3600
  # A listing past this many is rejected (clients read at most 500 per Profile):
  # the Profile keeps its last valid listing rather than clearing it.
  @listed_limit 500

  @doc """
  Asks a ChatGPT or Claude subscription Profile's source which models it serves
  and keeps them on the Profile as `models` (provider ids) and `model_info`,
  with `models_checked_at` and `models_revision`.

  A failed, truncated, oversized (>500), or empty-after-sanitization listing
  changes nothing: the Profile keeps its last valid list.
  """
  def refresh_models(tenant, id) do
    case do_refresh_models(tenant, id) do
      {:ok, saved} -> {:ok, saved}
      {:error, reason, _record} -> {:error, reason}
      {:error, _} = error -> error
    end
  end

  defp do_refresh_models(tenant, id) do
    with :ok <- connection(tenant),
         true <- tenant != platform_tenant(),
         {:ok, record} <- Store.get(tenant, id),
         true <- listable?(record),
         {:ok, prepared, listing} <- list_models(tenant, record),
         {:ok, saved} <-
           Store.apply_background(
             tenant,
             id,
             &listing_still_current?(&1, prepared),
             &put_listing(&1, listing)
           ) do
      {:ok, saved}
    else
      false -> {:error, :invalid_input}
      other -> other
    end
  end

  # A listing read with `prepared`'s credentials is still current only while no
  # reauthorization, token refresh, or newer model listing landed in between.
  defp listing_still_current?(current, prepared) do
    current["source"] == prepared["source"] and
      same_credentials?(current, prepared) and
      current["models_revision"] == prepared["models_revision"]
  end

  @doc "Lists a subscription Profile's models (`refresh_models/2`) when due (`models_due?/1`)."
  # A failed listing waits the hour too, keeping the Profile's last valid list.
  def refresh_due_models(tenant, id) do
    with {:ok, record} <- Store.get(tenant, id),
         true <- models_due?(record) do
      case do_refresh_models(tenant, id) do
        {:ok, _} = ok ->
          ok

        {:error, :conflict} = conflict ->
          conflict

        {:error, reason, prepared} ->
          mark_models_checked(tenant, id, prepared)
          {:error, reason}

        {:error, _} = error ->
          mark_models_checked(tenant, id, record)
          error
      end
    else
      false -> :ok
      other -> other
    end
  end

  defp mark_models_checked(tenant, id, record) do
    Store.apply_background(
      tenant,
      id,
      &listing_still_current?(&1, record),
      &Map.put(&1, "models_checked_at", SystemsClock.system_time(:second))
    )
  end

  @doc "Whether a subscription Profile's listed models are older than an hour, or it has none."
  def models_due?(record) do
    listable?(record) and
      case record["models_checked_at"] do
        at when is_integer(at) ->
          SystemsClock.system_time(:second) - at >= @models_ttl_seconds

        _ ->
          true
      end
  end

  defp listable?(%{"disabled" => false, "credential" => "subscription"} = record),
    do: record["source"] in ["codex", "claude"] and record["managed_by"] != "cmft_station"

  defp listable?(_record), do: false

  defp list_models(tenant, %{"credential" => "subscription"} = record) do
    case discover_subscription_models(tenant, record) do
      {:ok, prepared, %{"truncated" => true}} ->
        {:error, :model_discovery_too_large, prepared}

      {:ok, prepared, %{"data" => data}} when is_list(data) ->
        case normalize_listing(data) do
          {:ok, listing} -> {:ok, prepared, listing}
          {:error, reason} -> {:error, reason, prepared}
        end

      {:ok, prepared, _} ->
        {:error, :model_discovery_invalid_response, prepared}

      other ->
        other
    end
  end

  defp list_models(_tenant, _record), do: {:error, :model_discovery_unsupported}

  defp normalize_listing(data) do
    listing =
      for %{"id" => id} = model <- data,
          is_binary(id) and id != "" and byte_size(id) <= 200 do
        %{
          "id" => id,
          "name" => model["name"],
          "release_date" => model["release_date"],
          "context_tokens" => model["context_tokens"],
          "max_tokens" => model["max_tokens"],
          "images" => model["supports_images"],
          "efforts" => model["reasoning_efforts"]
        }
      end
      |> Enum.uniq_by(& &1["id"])

    cond do
      listing == [] -> {:error, :model_discovery_invalid_response}
      length(listing) > @listed_limit -> {:error, :model_discovery_too_large}
      true -> {:ok, listing}
    end
  end

  defp put_listing(record, listing) do
    models = Enum.map(listing, & &1["id"])

    info =
      model_info(
        Map.new(listing, &{&1["id"], Map.drop(&1, ["id"])}),
        models
      )

    record
    |> Map.put("models", models)
    |> Map.put("model_info", info)
    |> Map.put("models_checked_at", SystemsClock.system_time(:second))
    |> Map.put("models_revision", Store.id())
  end

  def begin_oauth(tenant, attrs) do
    Log.context([tenant_id: tenant], fn ->
      Log.span("subscription_oauth_begin", [], fn ->
        with :ok <- oauth_target(tenant, attrs),
             {:ok, attempt} <-
               start_authorization(tenant, attrs, %{
                 "provider" => attrs["provider"],
                 "state" => Store.id()
               }) do
          id = Store.id()
          expires = DateTime.add(SystemsClock.utc_now(), 900)

          with {:ok, ciphertext} <-
                 Store.seal(
                   tenant,
                   id,
                   attempt
                   |> Map.merge(Map.take(attrs, ["account_id", "version"]))
                   |> Map.put(
                     "next_poll_at",
                     SystemsClock.system_time(:second) + (attempt["interval"] || 5)
                   )
                 ),
               {:ok, _} <-
                 Store.query(
                   "INSERT INTO subscription_oauth_attempts (tenant_id,id,ciphertext,expires_at) VALUES ($1,$2,$3,$4)",
                   [tenant, id, ciphertext, expires]
                 ) do
            {:ok,
             Map.merge(Map.take(attempt, ~w(mode user_code interval)), %{
               "id" => id,
               "url" => attempt["url"],
               "expires_at" => DateTime.to_iso8601(expires)
             })}
          end
        end
      end)
    end)
  end

  defp start_authorization(_tenant, %{"provider" => @console_source} = attrs, _body) do
    with false <- Map.has_key?(attrs, "account_id"),
         {:ok, device} <- SalixAgent.OpenCodeConsole.start() do
      {:ok,
       %{
         "provider" => @console_source,
         "mode" => "device",
         "device_code" => device.device_code,
         "user_code" => device.user_code,
         "url" => device.url,
         "interval" => device.interval
       }}
    else
      true -> {:error, :invalid_input}
      other -> other
    end
  end

  defp start_authorization(tenant, %{"provider" => provider} = attrs, body) do
    flows = @providers[provider][:flows] || []

    mode = attrs["mode"] || List.first(flows)

    cond do
      mode not in flows -> {:error, :invalid_input}
      mode == "device" -> adapter(tenant, "/oauth/device/begin", %{"provider" => provider})
      true -> adapter(tenant, "/oauth/begin", body)
    end
  end

  defp oauth_target(tenant, %{"account_id" => id} = attrs) do
    with {:ok, a} <- Store.get(tenant, id),
         true <-
           subscription?(a) and is_binary(attrs["version"]) and
             Store.edition(a["version"]) == Store.edition(attrs["version"]) and
             a["source"] == attrs["provider"] do
      :ok
    else
      false -> {:error, :conflict}
      other -> other
    end
  end

  defp oauth_target(_, _), do: :ok

  # One indexed attempt per poll, at most once per provider interval for 15 minutes.
  # Claim the attempt before external I/O. Concurrent requests cannot exchange it twice.
  def complete_oauth(tenant, id, %{"code" => ""}) do
    Log.context([tenant_id: tenant], fn ->
      Log.span("subscription_oauth_complete", [], fn -> poll_device_authorization(tenant, id) end)
    end)
  end

  def complete_oauth(tenant, id, %{"code" => input}) do
    Log.context([tenant_id: tenant], fn ->
      Log.span("subscription_oauth_complete", [], fn ->
        with {:ok, %{rows: [[ciphertext, expires]]}} <-
               Store.query(
                 "SELECT ciphertext,expires_at FROM subscription_oauth_attempts WHERE tenant_id=$1 AND id=$2",
                 [tenant, id]
               ),
             true <- DateTime.compare(as_datetime(expires), SystemsClock.utc_now()) == :gt,
             {:ok, attempt} <- Store.open(tenant, id, ciphertext),
             true <- attempt["mode"] != "device",
             {:ok, code} <- authorization_code(input, attempt["state"]),
             {:ok, %{num_rows: 1}} <-
               Store.query(
                 "DELETE FROM subscription_oauth_attempts WHERE tenant_id=$1 AND id=$2",
                 [
                   tenant,
                   id
                 ]
               ),
             {:ok, data} <-
               adapter(tenant, "/oauth/exchange", %{"attempt" => attempt, "code" => code}) do
          save_authorization(tenant, attempt, data)
        else
          false -> {:error, :authorization_expired}
          {:ok, _} -> {:error, :authorization_unavailable}
          other -> other
        end
      end)
    end)
  end

  defp poll_device_authorization(tenant, id) do
    with :ok <- connection(tenant),
         {:ok, %{rows: [[ciphertext, expires]]}} <-
           Store.query(
             "SELECT ciphertext,expires_at FROM subscription_oauth_attempts WHERE tenant_id=$1 AND id=$2",
             [tenant, id]
           ),
         true <- DateTime.compare(as_datetime(expires), SystemsClock.utc_now()) == :gt,
         {:ok, %{"mode" => "device"} = attempt} <- Store.open(tenant, id, ciphertext),
         {:ok, %{num_rows: 1}} <-
           Store.query(
             "DELETE FROM subscription_oauth_attempts WHERE tenant_id=$1 AND id=$2 AND ciphertext=$3",
             [tenant, id, ciphertext]
           ) do
      result =
        if SystemsClock.system_time(:second) < attempt["next_poll_at"],
          do: {:ok, %{"status" => "pending"}},
          else: poll_device(tenant, attempt)

      case result do
        {:ok, %{"status" => "pending"} = pending} ->
          # RFC 8628 slow_down: add five seconds to every later poll.
          interval =
            if pending["slow_down"] == true,
              do: min(attempt["interval"] + 5, 900),
              else: attempt["interval"]

          attempt = Map.put(attempt, "interval", interval)

          attempt =
            Map.put(
              attempt,
              "next_poll_at",
              if(SystemsClock.system_time(:second) < attempt["next_poll_at"],
                do: attempt["next_poll_at"],
                else: SystemsClock.system_time(:second) + interval
              )
            )

          with {:ok, sealed} <- Store.seal(tenant, id, attempt),
               {:ok, _} <-
                 Store.query(
                   "INSERT INTO subscription_oauth_attempts (tenant_id,id,ciphertext,expires_at) VALUES ($1,$2,$3,$4)",
                   [tenant, id, sealed, expires]
                 ) do
            {:ok, %{"status" => "pending", "interval" => interval}}
          end

        {:ok, data} ->
          save_authorization(tenant, attempt, data)

        other ->
          other
      end
    else
      false -> {:error, :authorization_expired}
      {:ok, _} -> {:error, :authorization_unavailable}
      other -> other
    end
  end

  defp poll_device(_tenant, %{"provider" => @console_source} = attempt) do
    case SalixAgent.OpenCodeConsole.poll(attempt["device_code"]) do
      {:pending, slow_down} -> {:ok, %{"status" => "pending", "slow_down" => slow_down}}
      {:ok, token} -> {:ok, %{"console" => token}}
      error -> error
    end
  end

  defp poll_device(tenant, attempt),
    do:
      adapter(
        tenant,
        "/oauth/device/poll",
        Map.take(attempt, ~w(provider device_auth_id user_code context))
      )

  defp save_authorization(tenant, _attempt, %{"console" => token}),
    do: save_console(tenant, token)

  defp save_authorization(tenant, attempt, data) do
    if attempt["account_id"] do
      update(tenant, attempt["account_id"], %{
        "version" => attempt["version"],
        "credentials" => data["credentials"]
      })
    else
      create(tenant, %{
        "credential_kind" => "subscription_oauth",
        "provider" => attempt["provider"],
        "credentials" => data["credentials"]
      })
    end
  end

  defp as_datetime(%DateTime{} = time), do: time
  defp as_datetime(time), do: DateTime.from_naive!(time, "Etc/UTC")

  defp authorization_code(input, state) when is_binary(input) do
    input = String.trim(input)

    cond do
      input == "" ->
        {:error, :invalid_input}

      String.contains?(input, "://") ->
        query = URI.parse(input).query || ""
        params = URI.decode_query(query)

        if params["state"] == state and is_binary(params["code"]) and params["code"] != "" and
             !params["error"], do: {:ok, params["code"]}, else: {:error, :invalid_input}

      String.contains?(input, "#") ->
        case String.split(input, "#", parts: 2) do
          [code, ^state] when code != "" -> {:ok, code}
          _ -> {:error, :invalid_input}
        end

      true ->
        {:ok, input}
    end
  end

  defp authorization_code(_, _), do: {:error, :invalid_input}

  def dispatch(opts, call, started? \\ fn -> false end, identity \\ []) do
    cond do
      platform_record_only?(opts) and not platform_record_route_allowed?(opts) ->
        platform_record_only_error("non_platform_route")

      catalog_route?(opts) ->
        dispatch_catalog(opts, call, started?, identity)

      true ->
        opts |> dispatch_pool(call, started?, identity) |> report_model_not_found(opts)
    end
  end

  # `llm_model_not_found` for a route that is not a catalog route (a catalog
  # route logs each attempt in `run_attempts/5`). A subscription pool route is
  # the product's; a Tenant key with its own route is the member's to fix.
  defp report_model_not_found(result, opts) do
    if SalixAgent.LLM.ModelNotFound.answered?(result) do
      config = Map.new(opts, fn {key, value} -> {to_string(key), value} end)

      cond do
        owns_route?(config) ->
          SalixAgent.LLM.ModelNotFound.log(
            result,
            config["model"],
            route_provider(config),
            "tenant"
          )

        config["credential_scope"] == "tenant" ->
          :ok

        true ->
          SalixAgent.LLM.ModelNotFound.log(
            result,
            config["model"],
            SalixAgent.LLMProvider.provider(config) || config["provider"],
            "platform"
          )
      end
    end

    result
  end

  # Subscription plans whose accounts the worker executes, by catalog source.
  # Every provider is one: its pool route fixes the wire protocol, and the
  # catalog supplies only the request id (`route["model"]`).
  # Codex and Claude first, as before the other plans existed.
  @pool_sources ["codex", "claude", "grok", "kimi-code", "github-copilot"]
  if Enum.sort(@pool_sources) != Enum.sort(Map.keys(@providers)),
    do: raise("@pool_sources must list every subscription provider")

  # A catalog route names a model, not a credential. Each Profile that serves
  # the model is a candidate: subscriptions first, then, when the Agent allows
  # pay-per-use, API keys. A candidate that fails before any output reaches
  # the caller hands the request to the next one, whatever its provider.
  defp dispatch_catalog(opts, call, started?, identity) do
    config = Map.new(opts, fn {k, v} -> {to_string(k), v} end)
    tenant = config["catalog_tenant"]
    model = config["catalog_model"]

    base =
      config
      |> Map.drop(
        ~w(catalog_tenant catalog_model allow_paid profile_id protocol base_url platform platform_only platform_admit platform_override_from platform_record_only platform_pricing_exempt require_free_router_exemption)
      )
      |> Map.put("model", model)
      |> put_route_session(identity)

    Log.context([tenant_id: tenant] ++ Log.sanitize(identity), fn ->
      Log.span("catalog_dispatch", [], fn ->
        with :ok <- connection(tenant),
             {:ok, attempts} <- catalog_attempts(tenant, base, model, config) do
          Log.emit("catalog_candidates", candidate_count: length(attempts))

          cond do
            attempts == [] and config["platform_record_only"] == true ->
              platform_record_only_error("platform_record_unavailable")

            attempts == [] and config["platform_only"] == true ->
              unavailable(model)

            attempts == [] ->
              not_served(tenant, model, config)

            true ->
              # Output started, or a pool worker already received response bytes:
              # either way no other Profile may take the request over.
              received = SystemsRuntime.Atomics.new(1, [])
              on_received = fn -> SystemsRuntime.Atomics.put(received, 1, 1) end
              started? = fn -> started?.() or SystemsRuntime.Atomics.get(received, 1) == 1 end

              run_attempts(
                attempts,
                {call, on_received, model},
                started?,
                identity,
                unavailable(model)
              )
          end
        else
          {:error, reason}
          when reason in ["platform_deduct_route", "platform_record_unavailable"] ->
            platform_record_only_error(reason)

          {:error, :not_configured} ->
            SalixAgent.LLM.Error.http("catalog", 400, error_message(:not_configured))

          _ ->
            SalixAgent.LLM.Error.http("catalog", 503, "profile storage unavailable")
        end
      end)
    end)
  end

  # A Router with the platform Router mark (`SalixAgent.PlatformRouter`), while
  # its Tenant's record names this model: the platform keys that serve it
  # first, then the Tenant's subscriptions, and its API keys only when the
  # record allows pay-per-use (the record decides, not the stored choice).
  # Without the record no platform key serves: the normal rules of the
  # unmarked choice apply, with the choice's own `allow_paid`.
  # A QCC turn the Router serves as the QCC model in place of the recorded one
  # (`platform_override_from`) is settled as that record says, while it still
  # names that model.
  # A platform-only routed catalog model (`SalixAgent.PlatformModels.routed_record/3`):
  # platform keys only, never `PlatformRouter.serving/2` and never tenant fallback.
  # Settlement stays entitlement-driven (`nil`) unless `platform_record_only` pins `"record"`.
  defp catalog_attempts(
         _tenant,
         base,
         model,
         %{"platform" => true, "platform_only" => true} = config
       ) do
    billing = if config["platform_record_only"] == true, do: "record", else: nil
    platform_attempts(base, model, billing, config["platform_admit"])
  end

  defp catalog_attempts(
         tenant,
         base,
         model,
         %{"platform" => true, "platform_record_only" => true} = config
       ) do
    serving_model = platform_serving_model(model, config)

    case SalixAgent.PlatformRouter.serving(tenant, serving_model) do
      %{"billing" => "record"} ->
        platform_attempts(base, model, "record", config["platform_admit"])

      %{"billing" => "deduct"} ->
        {:error, "platform_deduct_route"}

      _ ->
        {:error, "platform_record_unavailable"}
    end
  end

  defp catalog_attempts(tenant, base, model, %{"platform" => true} = config) do
    serving_model = platform_serving_model(model, config)

    case SalixAgent.PlatformRouter.serving(tenant, serving_model) do
      nil ->
        catalog_attempts(tenant, base, model, Map.delete(config, "platform"))

      %{"billing" => billing, "allow_paid" => allow_paid} ->
        with {:ok, platform} <-
               platform_attempts(base, model, billing, config["platform_admit"]),
             {:ok, keys} <- tenant_paid_keys(tenant, %{"allow_paid" => allow_paid}) do
          tenant_funding = %{"scope" => "tenant", "billing" => billing}

          tenant_attempts =
            for {kind, funding, prepare} <-
                  subscription_attempts(tenant, base, model) ++
                    key_attempts(tenant, base, model, keys),
                do: {kind, Map.put(funding, :served, tenant_funding), prepare}

          {:ok, platform ++ tenant_attempts}
        end
    end
  end

  # The Agent kept to one Profile: only it serves, a key included (choosing a
  # key is choosing to pay for it). Otherwise every Profile that serves the
  # model, subscriptions first, keys when pay-per-use is allowed.
  defp catalog_attempts(tenant, base, model, %{"profile_id" => id}) when is_binary(id) do
    case Store.get(tenant, id) do
      {:ok, %{"credential" => "subscription", "source" => provider} = record}
      when provider in @pool_sources ->
        {:ok,
         for {:ok, route} <- [plan_route(model, provider)],
             not excluded?(record, model),
             {:ok, [_ | _]} <- [Store.candidates(tenant, provider, route["model"], id, [], model)] do
           {{:subscription, model}, funding(provider, nil),
            fn ->
              base |> pool_opts(tenant, provider, route["model"]) |> Map.put("account_pin", id)
            end}
         end}

      {:ok, %{"credential" => "api_key", "disabled" => false} = record} ->
        {:ok, key_attempts(tenant, base, model, [record])}

      {:ok, _} ->
        {:ok, []}

      {:error, :not_found} ->
        {:ok, []}

      other ->
        other
    end
  end

  # Only the Tenant's own Profiles serve a catalog model; the platform pays
  # only for the Comma model, never for a model the member chose.
  defp catalog_attempts(tenant, base, model, config) do
    with {:ok, keys} <- tenant_paid_keys(tenant, config) do
      {:ok, subscription_attempts(tenant, base, model) ++ key_attempts(tenant, base, model, keys)}
    end
  end

  # The Tenant's API keys serve a catalog choice only when it allows pay-per-use.
  defp tenant_paid_keys(tenant, config) do
    if config["allow_paid"] == true, do: Store.usable_api_keys(tenant), else: {:ok, []}
  end

  @doc "The reserved tenant that owns platform-funded Profiles."
  def platform_tenant, do: @platform

  @doc """
  The first enabled platform API key in serving order (higher `priority`
  first, then by id) that serves a model: the Profile record, the model id it
  is asked for and the protocol. The platform route table's models run on it
  (`SalixAgent.PlatformModels.routed_record/1`). Reads at most the bounded
  page of usable keys.
  """
  def platform_key(model) do
    with {:ok, keys} <- Store.usable_api_keys(@platform) do
      Enum.find_value(keys, {:error, :platform_model_unavailable}, fn key ->
        case key_route(key, model) do
          {:ok, request, protocol} -> {:ok, key, request, protocol}
          :error -> nil
        end
      end)
    end
  end

  @doc """
  The outbound routes of the enabled platform API keys that serve `model`,
  in serving order: `%{"key_id", "source", "protocol", "provider", "sku"}`.
  `provider` and `sku` are the billing key that metering prices a call by
  (`BillingCore.LLMMetering`): the key's provider, or the provider its
  endpoint names, and the request id the key is asked for. Reads at most
  the bounded page of usable keys.
  """
  @spec platform_routes(String.t()) :: {:ok, [map()]} | {:error, term()}
  def platform_routes(model) when is_binary(model) do
    with {:ok, keys} <- Store.usable_api_keys(@platform) do
      {:ok,
       for record <- keys, {:ok, request, protocol} <- [key_route(record, model)] do
         {provider, sku} = platform_route_identity(record, request, protocol)

         %{
           "key_id" => record["id"],
           "request_model" => request,
           "source" => record["source"],
           "protocol" => protocol,
           "provider" => provider,
           "sku" => sku
         }
       end}
    end
  end

  defp platform_route_identity(record, request, protocol) do
    endpoint = get_in(with_endpoints(record), ["endpoints", protocol])
    provider = billing_provider(record["source"], endpoint, request)

    sku =
      request
      |> SalixAgent.LLMProvider.canonical_model()
      |> String.trim()
      |> String.downcase()

    {provider, sku}
  end

  @doc "The catalog entries served by at least one enabled platform API key."
  def platform_catalog_models(models) do
    with {:ok, keys} <- Store.usable_api_keys(@platform) do
      {:ok,
       Enum.filter(models, fn model ->
         Enum.any?(keys, &match?({:ok, _, _}, key_route(&1, model["id"])))
       end)}
    end
  end

  @doc """
  `platform_catalog_models/1` with the wire protocols that the enabled
  platform API keys serve each model on: `[{model, [protocol]}]`. Reads the
  bounded page of usable keys once.
  """
  @spec platform_catalog_protocols([map()]) :: {:ok, [{map(), [String.t()]}]} | {:error, term()}
  def platform_catalog_protocols(models) do
    with {:ok, keys} <- Store.usable_api_keys(@platform) do
      {:ok,
       for model <- models,
           protocols = for(key <- keys, {:ok, _, p} <- [key_route(key, model["id"])], do: p),
           protocols != [] do
         {model, Enum.uniq(protocols)}
       end}
    end
  end

  # Every enabled platform key that serves the model, in serving order
  # (higher `priority` first, then by id), so a failure before output moves
  # to the next. A gate asks the caller's check (`platform_admit`,
  # `SalixAgent.LLMMetering.platform_admit_fun/1`) first: the fee check in
  # `deduct` billing, the hosted model allowance in `record` billing
  # (docs/billing-models.md#hosted-model-allowance). A refusal skips the
  # platform keys and keeps the Tenant's own Profiles. A dispatch without
  # the check never spends a platform key in either billing: only the
  # Tenant's own Profiles stay candidates.
  # The member sees only `"source" => "platform"`, never a platform Profile.
  defp platform_attempts(_base, _model, _billing, admit)
       when not (is_function(admit, 0) or is_function(admit, 1)) do
    Log.emit("platform_admit_missing", outcome: "error", error_code: "platform_admit_missing")
    {:ok, []}
  end

  defp platform_attempts(base, model, billing, admit) do
    with {:ok, keys} <- Store.usable_api_keys(@platform) do
      served =
        if billing,
          do: %{"scope" => "platform", "billing" => billing},
          else: %{"scope" => "platform"}

      raw_candidates =
        for record <- keys, {:ok, request, protocol} <- [key_route(record, model)] do
          {record, request, protocol}
        end

      if raw_candidates == [] do
        {:ok, []}
      else
        pricing_gate = %{
          model: model,
          billing: billing,
          exempt?: billing == "record"
        }

        attempts =
          for {record, request, protocol} <- raw_candidates do
            {:platform_key,
             %{
               "source" => "platform",
               served: served,
               account_id: record["id"],
               route_identity: platform_route_identity(record, request, protocol)
             }, fn -> open_platform_key(base, record, request, protocol, model) end}
          end

        check = if is_function(admit, 1), do: fn -> admit.(billing) end, else: admit
        gate = {:platform_gate, %{"source" => "platform", pricing_gate: pricing_gate}, check}
        {:ok, [gate | attempts]}
      end
    end
  end

  defp filter_priced_platform_keys(platform_keys, %{model: model, billing: billing}) do
    model_meta =
      case SalixAgent.Models.get(model) do
        {:ok, meta} -> meta
        _ -> %{}
      end

    {priced_keys, rejections} =
      Enum.reduce(platform_keys, {[], []}, fn {:platform_key, funding, _prepare} = attempt,
                                              {priced, rejected} ->
        {route_provider, route_sku} = Map.fetch!(funding, :route_identity)

        case SalixAgent.LLMMetering.check_platform_route_pricing(%{
               provider: route_provider,
               sku: route_sku,
               model: model,
               catalog_id: model,
               model_meta: model_meta,
               billing: billing
             }) do
          :ok ->
            {[attempt | priced], rejected}

          {:error, decision} ->
            reason =
              Map.get(decision, :reason) || Map.get(decision, "reason") || "pricing_unavailable"

            Log.emit("platform_route_unpriced",
              outcome: "error",
              error_code: reason,
              provider: route_provider,
              sku: route_sku,
              model: model
            )

            {priced, [{route_provider, route_sku, decision} | rejected]}
        end
      end)

    {Enum.reverse(priced_keys), Enum.reverse(rejections)}
  end

  defp platform_decision_pricing_exempt?(decision) when is_map(decision) do
    (Map.get(decision, :billing_exemption) || Map.get(decision, "billing_exemption")) ==
      "free_router_model" or
      (Map.get(decision, :reason) || Map.get(decision, "reason")) == "allowed_unlimited"
  end

  defp platform_decision_pricing_exempt?(_decision), do: false

  defp platform_pricing_refusal_decision(model, rejections) do
    lookup_unavailable? =
      Enum.any?(rejections, fn {_provider, _sku, decision} ->
        (Map.get(decision, :reason) || Map.get(decision, "reason")) ==
          "pricing_lookup_unavailable"
      end)

    if lookup_unavailable? do
      %{reason: "pricing_lookup_unavailable", resource_kind: :llm, model: model}
    else
      {first_provider, first_sku, first_decision} = hd(rejections)

      missing =
        Map.get(first_decision, :missing_components) ||
          Map.get(first_decision, "missing_components")

      %{
        reason: "pricing_unavailable",
        resource_kind: :llm,
        model: model,
        provider: first_provider,
        sku: first_sku
      }
      |> then(fn map ->
        if is_list(missing) and missing != [],
          do: Map.put(map, :missing_components, missing),
          else: map
      end)
    end
  end

  defp open_platform_key(base, record, request, protocol, model) do
    with %{} = opts <- open_key(@platform, base, record, request, protocol, "platform") do
      opts = Map.put(opts, "catalog_model", model)

      case SalixAgent.ProviderAdapters.headers(record["source"]) do
        headers when headers == %{} ->
          opts

        headers ->
          Map.update(opts, "default_headers", headers, &Map.merge(headers, &1))
      end
    end
  end

  # A fee refusal before a platform attempt, as the stop the member sees when
  # nothing else serves.
  defp platform_refused(decision) do
    {:error, meta} =
      SalixAgent.LLM.Error.http("catalog", 503, "credits do not cover the platform model")

    availability = SalixAgent.BillingAvailability.error(decision)
    funding = Map.merge(availability["funding"] || %{}, %{"source" => "platform"})

    {:error,
     meta
     |> Map.merge(availability)
     |> Map.put("funding", funding)}
  end

  @doc "Whether a tenant's Profile can serve a catalog model at all."
  def profile_serves?(tenant, id, model) when is_binary(id) do
    case Store.get(tenant, id) do
      {:ok, %{"credential" => "subscription", "source" => provider} = record}
      when provider in @pool_sources ->
        plan_serves?(record, model)

      {:ok, %{"credential" => "api_key"} = record} ->
        match?({:ok, _, _}, key_route(record, model))

      _ ->
        false
    end
  end

  def profile_serves?(_, _, _), do: false

  @doc """
  Whether the Tenant's own Codex subscription serves a catalog choice: its
  pinned Profile is one, or, unpinned, an enabled, signed-in Codex
  subscription of the Tenant serves the model. Reads at most the bounded
  serving Profile page.
  """
  def codex_serves?(tenant, %{"kind" => "catalog", "model" => model} = choice)
      when is_binary(tenant) do
    case choice["profile_id"] do
      id when is_binary(id) ->
        match?(
          {:ok, %{"credential" => "subscription", "source" => "codex"}},
          Store.get(tenant, id)
        ) and profile_serves?(tenant, id, model)

      _unpinned ->
        with :ok <- connection(tenant),
             {:ok, %{profiles: profiles}} <- Store.serving_profiles(tenant) do
          Enum.any?(profiles, fn profile ->
            profile["credential"] == "subscription" and profile["source"] == "codex" and
              plan_serves?(profile, model)
          end)
        else
          _ -> false
        end
    end
  end

  def codex_serves?(_tenant, _choice), do: false

  @doc "Whether a tenant's Profile is an API key (pay-per-use)."
  def key_profile?(tenant, id) when is_binary(id),
    do: match?({:ok, %{"credential" => "api_key"}}, Store.get(tenant, id))

  def key_profile?(_, _), do: false

  @doc """
  Models that at least one Profile able to serve Agents now can serve: an
  enabled API key, or an enabled, signed-in subscription. The server form of
  the client's `servingProfiles`/`canServeAgents`. It reads at most 100
  Profiles and returns at most `limit` models, those a subscription serves
  first. Profiles can add model ids they list outside the catalog. `filter` (a function
  of the model list) narrows the models before `limit` applies.
  An optional `profile_id` scopes the local catalog to that tenant-owned, enabled Profile. No provider discovery is required.
  """
  def servable_models(tenant, opts \\ []) do
    limit = Keyword.get(opts, :limit, 50)
    filter = Keyword.get(opts, :filter, &Function.identity/1)
    query = opts |> Keyword.get(:query) |> to_string() |> String.trim() |> String.downcase()

    with :ok <- connection(tenant),
         {:ok, %{profiles: profiles, truncated: profiles_truncated}} <-
           routing_profiles(tenant, Keyword.get(opts, :profile_id)) do
      {plans, keys} =
        Enum.split_with(profiles, &(&1["credential"] == "subscription"))

      plans = Enum.filter(plans, &(&1["source"] in @pool_sources))
      keys = Enum.map(keys, &with_endpoints/1)

      catalog_source =
        if Keyword.get(opts, :recent_only, false),
          do: SalixAgent.Models.listed(),
          else: SalixAgent.Models.list()

      catalog =
        for model <- catalog_source,
            {_, _, _} = served <- [served_by(model["id"], plans, keys)],
            do: servable_entry(model, served)

      custom_listings =
        for %{"source" => "custom"} = key <- keys,
            id <- List.wrap(key["models"]),
            is_binary(id),
            SalixAgent.Models.get(id) == :error,
            not excluded?(key, id),
            do: {id, key}

      custom_by_id = Enum.group_by(custom_listings, &elem(&1, 0), &elem(&1, 1))

      custom =
        for {id, key} <- Enum.uniq_by(custom_listings, &elem(&1, 0)),
            do: custom_entry(id, get_in(key, ["model_info", id]) || %{})

      own_listings = for plan <- plans, id <- plan_own_models(plan), do: {id, plan}
      plans_by_id = Enum.group_by(own_listings, &elem(&1, 0), &elem(&1, 1))

      own =
        for {id, first} <- Enum.uniq_by(own_listings, &elem(&1, 0)) do
          plans = Map.fetch!(plans_by_id, id)
          plan = Enum.find(plans, first, &get_in(&1, ["model_info", id]))
          plan_entry(id, plan, served_by(id, plans, Map.get(custom_by_id, id, [])))
        end

      matching =
        (catalog ++ own ++ custom)
        |> Enum.uniq_by(& &1["id"])
        |> Enum.filter(&servable_match?(&1, query))
        |> filter.()
        |> Enum.sort_by(&if(&1["served_by"] == "subscription", do: 0, else: 1))

      {:ok,
       %{
         "models" => Enum.take(matching, limit),
         "truncated" => profiles_truncated or length(matching) > limit
       }}
    else
      # Without Profile storage no Profile exists.
      {:error, :not_configured} -> {:ok, %{"models" => [], "truncated" => false}}
      error -> error
    end
  end

  @doc """
  Whether an enabled Profile of the Tenant can serve a catalog choice of
  `model` that names no Profile, checked when the choice is stored
  (`SalixAgent.ModelChoice.choose/3`). A subscription counts while it is
  enabled, whatever its sign-in or usage state: those recover, and dispatch
  names them (`not_served/3`). An API key or Custom endpoint counts only when
  `allow_paid` is true.

  Answers `:ok`, `{:error, :pay_per_use_required}` when only keys serve the
  model, or `{:error, :model_not_served}` when no enabled Profile does. Without
  Profile storage, or with more Profiles than one bounded page, it answers
  `:ok`: dispatch still stops an unserved choice as `model_unavailable`.
  """
  @spec choice_served(String.t(), String.t(), boolean()) ::
          :ok | {:error, :model_not_served | :pay_per_use_required}
  def choice_served(tenant, model, allow_paid) do
    with :ok <- connection(tenant),
         {:ok, %{profiles: profiles, truncated: false}} <- Store.enabled_profiles(tenant) do
      {plans, keys} = Enum.split_with(profiles, &(&1["credential"] == "subscription"))
      plans = Enum.filter(plans, &(&1["source"] in @pool_sources))
      keys = Enum.map(keys, &with_endpoints/1)

      case served_by(model, plans, keys) do
        {"subscription", _, _} -> :ok
        {"api_key", _, _} when allow_paid -> :ok
        {"api_key", _, _} -> {:error, :pay_per_use_required}
        nil -> {:error, :model_not_served}
      end
    else
      _unknown -> :ok
    end
  end

  # A pinned choice reads only its tenant-owned Profile, even beyond the list page.
  defp routing_profiles(tenant, nil), do: Store.serving_profiles(tenant)

  defp routing_profiles(tenant, id) when is_binary(id) do
    case Store.get(tenant, id) do
      {:ok, %{"disabled" => false} = profile} ->
        usable =
          profile["credential"] == "api_key" or
            (profile["credential"] == "subscription" and profile["status"] == "ok")

        {:ok, %{profiles: if(usable, do: [profile], else: []), truncated: false}}

      {:ok, _} ->
        {:ok, %{profiles: [], truncated: false}}

      {:error, :not_found} ->
        {:ok, %{profiles: [], truncated: false}}

      error ->
        error
    end
  end

  @doc """
  The catalog and Profile-listed models a station can run with this Profile.
  Excludes models the Profile turned off.
  """
  @spec profile_models(map()) :: [String.t()]
  def profile_models(record) when is_map(record) do
    record = with_endpoints(record)

    {plans, keys} =
      if record["credential"] == "subscription",
        do: {Enum.filter([record], &(&1["source"] in @pool_sources)), []},
        else: {[], [record]}

    catalog =
      for model <- SalixAgent.Models.list(),
          served_by(model["id"], plans, keys) != nil,
          do: model["id"]

    custom =
      for %{"source" => "custom"} <- [record],
          id <- List.wrap(record["models"]),
          is_binary(id),
          not excluded?(record, id),
          do: id

    Enum.uniq(catalog ++ plan_own_models(record) ++ custom)
  end

  # A key stored before endpoints by protocol names its one endpoint.
  defp with_endpoints(%{"endpoints" => %{}} = record), do: record

  defp with_endpoints(%{"protocol" => p, "endpoint" => e} = record) when is_binary(p),
    do: Map.put(record, "endpoints", %{p => e})

  defp with_endpoints(record), do: record

  @doc """
  The platform's API-key Profiles as they serve, for the operator page.

  Up to 50 Profiles, enabled or not, in serving order
  (`SubscriptionStore.api_keys_in_order/1`: the order `platform_key/1` and a
  platform Router's attempts read), with `"truncated"` true when more exist.
  Each Profile carries only public fields (never its key or sealed
  credentials), the tiers of the platform model settings that pin it, every
  model its source and protocols offer (`"disabled"` for one it turned off),
  and the models it serves (`profile_models/1`). `"models"` is the serving
  order per model (`serving_order/2`), with the models the platform route
  table names. `settings` are `SalixAgent.PlatformModels.get/0`'s; nothing
  else is read, so the cost is one bounded query.
  """
  @spec platform_snapshot(map()) :: {:ok, map()} | {:error, term()}
  def platform_snapshot(settings) when is_map(settings) do
    with :ok <- connection(@platform),
         {:ok, %{records: records, truncated: truncated}} <- Store.api_keys_in_order(@platform) do
      routing = settings["routing"]
      route_models = route_table_models(routing)
      profiles = Enum.map(records, &snapshot_profile(&1, settings["tiers"] || %{}))

      {:ok,
       %{
         "profiles" => profiles,
         "models" => serving_order(profiles, route_models),
         "route_table" => %{
           "configured" => is_map(routing),
           "enabled" => is_map(routing) and routing["enabled"] != false,
           "models" => route_models
         },
         "truncated" => truncated
       }}
    end
  end

  defp route_table_models(%{"entries" => entries}) when is_list(entries) do
    for %{"model" => %{"model" => model}} <- entries, is_binary(model), uniq: true, do: model
  end

  defp route_table_models(_routing), do: []

  defp snapshot_profile(record, tiers) do
    record = with_endpoints(record)
    id = record["id"]

    %{
      "id" => id,
      "version" => record["version"],
      "name" => record["name"],
      "source" => record["source"] || "custom",
      "source_name" => key_source(record["source"] || "custom")["name"],
      "key_hint" => record["key_hint"],
      "disabled" => record["disabled"] == true,
      "priority" => Store.priority(record),
      "disabled_models" => List.wrap(record["disabled_models"]),
      "connection" => Store.connection(record),
      "protocols" => key_protocols(record),
      "tier_pins" => tier_pins(tiers, id),
      "offered_models" => offered_models(record),
      "served_models" => profile_models(record)
    }
    |> Map.merge(Map.take(record, ["route_overrides"]))
  end

  # The Platform model tiers that name this Profile.
  defp tier_pins(tiers, id) do
    for tier <- SalixAgent.PlatformModels.tiers(),
        %{"profile_id" => ^id} = entry <- [tiers[tier]],
        do: %{"tier" => tier, "model" => entry["model"]}
  end

  # The protocols a key's endpoints speak, in its source's order.
  defp key_protocols(%{"endpoints" => endpoints} = record) when is_map(endpoints) do
    order =
      case SalixAgent.Models.source(record["source"] || "custom") do
        {:ok, %{"protocols" => protocols}} -> protocols
        _ -> []
      end

    Enum.sort_by(Map.keys(endpoints), &(Enum.find_index(order, fn p -> p == &1 end) || 99))
  end

  defp key_protocols(_record), do: []

  # Every model a key's source and protocols route, its own turned-off ones
  # included (`"disabled"`), so an operator can turn one back on: the catalog
  # models in catalog order, then a Custom endpoint's own ids.
  defp offered_models(record) do
    off = MapSet.new(List.wrap(record["disabled_models"]))

    catalog =
      for model <- SalixAgent.Models.list(),
          {:ok, request, protocol} <- [source_route(record, model["id"])] do
        model
        |> Map.take(~w(id name family vendor))
        |> Map.merge(%{
          "request_model" => request,
          "protocol" => protocol,
          "catalog" => true,
          "disabled" => MapSet.member?(off, model["id"])
        })
      end

    listed = MapSet.new(catalog, & &1["id"])

    protocol =
      case record["endpoints"] do
        %{} = endpoints when map_size(endpoints) == 1 -> hd(Map.keys(endpoints))
        _ -> nil
      end

    custom =
      for id <- Enum.uniq(List.wrap(record["models"])),
          is_binary(id),
          not MapSet.member?(listed, id) do
        %{
          "id" => id,
          "name" => id,
          "family" => nil,
          "vendor" => nil,
          "request_model" => id,
          "protocol" => protocol,
          "catalog" => false,
          "disabled" => MapSet.member?(off, id)
        }
      end

    catalog ++ custom
  end

  @doc """
  Per model, the platform Profiles in the order they serve it: `"serving"`
  (enabled Profiles that did not turn the model off, the first being
  `"primary"`, the rest `"fallbacks"`) and `"off"` (Profiles that offer it but
  are disabled, `"profile_disabled"`, or turned it off, `"model_disabled"`).
  `profiles` are `platform_snapshot/1`'s, in serving order. The rows cover
  every model a Profile offers and every model of `route_models`, which a row
  marks `"in_route_table"`; a model nothing serves is `"unserved"`. Rows go
  in catalog order, then the other models as first named.
  """
  @spec serving_order([map()], [String.t()]) :: [map()]
  def serving_order(profiles, route_models \\ []) do
    offers = for profile <- profiles, model <- profile["offered_models"], do: {profile, model}
    by_model = Enum.group_by(offers, fn {_profile, model} -> model["id"] end)
    routed = MapSet.new(route_models)

    catalog =
      for model <- SalixAgent.Models.list(),
          Map.has_key?(by_model, model["id"]) or MapSet.member?(routed, model["id"]),
          do: model["id"]

    known = MapSet.new(catalog)

    others =
      (Enum.map(offers, fn {_profile, model} -> model["id"] end) ++ route_models)
      |> Enum.uniq()
      |> Enum.reject(&MapSet.member?(known, &1))

    for id <- catalog ++ others do
      entries = Map.get(by_model, id, [])

      {serving, off} =
        entries
        |> Enum.map(fn {profile, model} -> serving_entry(profile, model) end)
        |> Enum.split_with(&(&1["state"] == "serving"))

      catalog_model = SalixAgent.Models.get(id)

      info =
        case {catalog_model, entries} do
          {{:ok, model}, _} -> model
          {:error, [{_profile, model} | _]} -> model
          {:error, []} -> %{}
        end

      %{
        "id" => id,
        "name" => info["name"] || id,
        "family" => info["family"],
        "vendor" => info["vendor"],
        "catalog" => match?({:ok, _}, catalog_model),
        "serving" => serving,
        "primary" => List.first(serving),
        "fallbacks" => Enum.drop(serving, 1),
        "off" => off,
        "in_route_table" => MapSet.member?(routed, id),
        "unserved" => serving == []
      }
    end
  end

  defp serving_entry(profile, model) do
    %{
      "profile_id" => profile["id"],
      "profile_name" => profile["name"],
      "source" => profile["source"],
      "source_name" => profile["source_name"],
      "priority" => profile["priority"],
      "request_model" => model["request_model"],
      "protocol" => model["protocol"],
      "state" =>
        cond do
          profile["disabled"] -> "profile_disabled"
          model["disabled"] -> "model_disabled"
          true -> "serving"
        end
    }
  end

  # A plan serves the model when one of its signed-in accounts still offers it.
  # The key sources that route it are reported as well, so a model a plan
  # serves can also say that pay-per-use keys serve it.
  defp served_by(model, plans, keys) do
    subscriptions =
      plans
      |> Enum.filter(&plan_serves?(&1, model))
      |> Enum.map(& &1["source"])
      |> Enum.uniq()

    key_sources =
      keys
      |> Enum.filter(&match?({:ok, _, _}, key_route(&1, model)))
      |> Enum.map(& &1["source"])
      |> Enum.uniq()

    cond do
      subscriptions != [] -> {"subscription", subscriptions, key_sources}
      key_sources != [] -> {"api_key", [], key_sources}
      true -> nil
    end
  end

  defp servable_entry(model, served) do
    model
    |> Map.take(~w(id name family vendor efforts))
    |> Map.put("in_catalog", true)
    |> Map.merge(serving_info(served))
  end

  defp plan_entry(id, plan, served) do
    info = get_in(plan, ["model_info", id]) || %{}

    %{
      "id" => id,
      "name" => info["name"] || id,
      "family" => nil,
      "vendor" => source_vendor(plan["source"]),
      "efforts" => info["efforts"] || [],
      "in_catalog" => false
    }
    |> Map.merge(serving_info(served))
  end

  defp serving_info({served_by, plans, key_sources}) do
    %{
      "served_by" => served_by,
      "subscription_plans" => plans,
      "api_key_sources" => Enum.map(key_sources, &key_source/1),
      "requires_allow_paid" => served_by != "subscription"
    }
  end

  defp custom_entry(id, info) do
    %{
      "id" => id,
      "name" => id,
      "family" => nil,
      "vendor" => nil,
      "efforts" => info["efforts"] || [],
      "in_catalog" => false,
      "served_by" => "api_key",
      "subscription_plans" => [],
      "api_key_sources" => [key_source("custom")],
      "requires_allow_paid" => true
    }
  end

  defp source_vendor(provider) do
    case SalixAgent.Models.source(provider) do
      {:ok, source} -> source["vendor"] || provider
      :error -> nil
    end
  end

  # A key source with its display name (`SalixAgent.Models.sources/0`).
  defp key_source(id) do
    name =
      case SalixAgent.Models.source(id) do
        {:ok, %{"name" => name}} when is_binary(name) -> name
        _ -> id
      end

    %{"id" => id, "name" => name}
  end

  defp servable_match?(_model, ""), do: true

  defp servable_match?(model, query) do
    Enum.any?(
      ~w(id name family vendor),
      &String.contains?(String.downcase(to_string(model[&1])), query)
    )
  end

  # A plan serves a catalog route unless the route needs the Responses API
  # and the plan's pool does not send it upstream: Copilot sends Chat
  # Completions for every model, which also carries its Claude models.
  defp plan_route(model, provider) do
    with {:ok, route} <- plan_catalog_route(model, provider),
         true <- route["protocol"] != "responses" or @providers[provider].protocol == "responses" do
      {:ok, route}
    else
      _ -> :error
    end
  end

  defp plan_catalog_route(model, provider) do
    case SalixAgent.Models.route(model, provider) do
      {:ok, route} ->
        {:ok, route}

      :error when is_binary(model) and is_map_key(@providers, provider) ->
        if SalixAgent.Models.get(model) == :error do
          {:ok,
           %{"model" => model, "protocol" => @providers[provider].protocol, "listed_only" => true}}
        else
          :error
        end

      :error ->
        :error
    end
  end

  defp plan_own_models(
         %{"credential" => "subscription", "source" => source, "models" => [_ | _] = models} =
           record
       )
       when is_map_key(@providers, source) do
    known = catalog_keys(source)
    as_of = SystemsClock.utc_now()

    for id <- models,
        is_binary(id),
        not MapSet.member?(known, Profiles.model_key(id)),
        not excluded?(record, id),
        SalixAgent.Models.discovery_listed?(get_in(record, ["model_info", id]), as_of),
        do: id
  end

  defp plan_own_models(_record), do: []

  defp catalog_keys(source) do
    key = {__MODULE__, :catalog_keys, source}
    revision = SalixAgent.Models.module_info(:md5)

    case :persistent_term.get(key, nil) do
      {^revision, keys} ->
        keys

      _ ->
        keys =
          Enum.reduce(SalixAgent.Models.list(), MapSet.new(), fn model, keys ->
            keys = put_catalog_key(keys, model["id"])

            Enum.reduce(~w(routes listed_routes), keys, fn kind, keys ->
              case get_in(model, [kind, source, "model"]) do
                id when is_binary(id) -> put_catalog_key(keys, id)
                _ -> keys
              end
            end)
          end)

        :persistent_term.put(key, {revision, keys})
        keys
    end
  end

  defp put_catalog_key(keys, id) do
    key = Profiles.model_key(id)
    alias_key = Regex.replace(~r/(?<=\d)\.(?=\d)/, key, "-")
    keys |> MapSet.put(key) |> MapSet.put(alias_key)
  end

  # Whether one plan account serves a catalog model: its plan routes it and the
  # account did not turn it off. Baseline `routes` stay servable (additive-only
  # so clients not yet reading per-account listings never hit model_not_served);
  # a `listed_only` route needs a listing that includes its provider model id.
  defp plan_serves?(record, model) do
    case plan_route(model, record["source"]) do
      {:ok, %{"model" => request} = route} ->
        not excluded?(record, model) and
          (route["listed_only"] != true or
             plan_lists?(record, model, request))

      _ ->
        false
    end
  end

  defp plan_lists?(record, model, request) do
    if SalixAgent.Models.get(model) == :error,
      do: request in List.wrap(record["models"]),
      else: listed?(record, request)
  end

  defp listed?(%{"models" => [_ | _] = models}, request) do
    request in models or MapSet.member?(listed_keys(models), Profiles.model_key(request))
  end

  defp listed?(_record, _request), do: false

  # Keyed directly by the `models` list (no hash collisions) with a bounded size.
  @listed_cache {__MODULE__, :listed_keys}
  defp listed_keys(models) do
    cache = Process.get(@listed_cache, %{})

    case cache do
      %{^models => keys} ->
        keys

      _ ->
        keys = MapSet.new(models, &Profiles.model_key/1)
        cache = if map_size(cache) >= 16, do: %{}, else: cache
        Process.put(@listed_cache, Map.put(cache, models, keys))
        keys
    end
  end

  defp unavailable(model),
    do: SalixAgent.LLM.Error.http("catalog", 503, "no enabled profile serves #{model}")

  # No Profile of the Tenant may serve the model at all: the choice needs a
  # Profile, pay-per-use or another model, and a retry fails the same way. It
  # stops the input as `model_unavailable`, which tells the member to change
  # the model choice.
  defp not_served(model) do
    case unavailable(model) do
      {:error, %{} = meta} ->
        {:error,
         Map.merge(meta, %{
           "error_class" => "billing_unavailable",
           "reason" => "model_unavailable",
           "retryable" => false
         })}

      other ->
        other
    end
  end

  # Nothing may take the request. When the member's own subscriptions serve
  # the model but their used-up windows hold them back, the input stops as
  # `quota_exhausted`, naming the one that refills first and when, so the
  # member waits for it or chooses another model. A plan with credits its
  # owner has not let it spend is named first, with `credits`, since letting
  # it is the fix at hand. When only the Tenant's API keys serve the model
  # and the choice does not allow pay-per-use, the stop says so
  # (`pay_per_use_required`). Otherwise no Profile serves the model at all.
  # `config["profile_id"]`: the Profile the Agent kept to, if any.
  defp not_served(tenant, model, config) do
    pin = config["profile_id"]

    held =
      for source <- @pool_sources,
          {:ok, route} <- [plan_route(model, source)],
          {:ok, records} <- [Store.held_back(tenant, source, route["model"], pin, model)],
          record <- records,
          do: {source, record, SalixAgent.Profiles.refills_at(record, route["model"])}

    case held do
      [] ->
        Enum.find_value(@pool_sources, fn source ->
          with {:ok, route} <- plan_route(model, source),
               {:ok, %{} = record} <-
                 Store.reauthorization_account(tenant, source, route["model"], pin, model) do
            subscription_sign_in(source, record, %{
              pin: pin,
              model: route["model"],
              catalog_model: model
            })
          else
            _ -> nil
          end
        end) || unpaid_keys(tenant, model, config) || not_served(model)

      held ->
        held
        |> Enum.min_by(&{not unspent_credits?(elem(&1, 1)), elem(&1, 2) || :never})
        |> usage_limit(model)
    end
  end

  # Only an unpinned choice of the Tenant's own that does not allow
  # pay-per-use can be held back from keys that serve its model: a pinned
  # key or a Custom model is pay-per-use already, and a platform Router mark
  # takes pay-per-use from its record.
  defp unpaid_keys(tenant, model, config) do
    with true <-
           is_nil(config["profile_id"]) and config["platform"] != true and
             config["allow_paid"] != true,
         {:ok, keys} <- Store.usable_api_keys(tenant),
         true <- Enum.any?(keys, &match?({:ok, _, _}, key_route(with_endpoints(&1), model))),
         {:error, %{} = meta} <-
           SalixAgent.LLM.Error.http(
             "catalog",
             503,
             "only API keys serve #{model} here, and this model choice does not allow pay-per-use"
           ) do
      {:error,
       Map.merge(meta, %{
         "error_class" => "billing_unavailable",
         "reason" => "model_unavailable",
         "retryable" => false,
         "pay_per_use_required" => true
       })}
    else
      _ -> nil
    end
  end

  defp usage_limit({source, record, refills_at}, model) do
    {:error, meta} =
      SalixAgent.LLM.Error.http(
        "catalog",
        503,
        "subscriptions serving #{model} reached their usage limit"
      )

    funding =
      source
      |> funding(record)
      |> Map.put("reset_at", if(is_integer(refills_at), do: div(refills_at, 1000)))
      |> Map.put("credits", if(unspent_credits?(record), do: true))
      |> compact_funding()

    {:error,
     Map.merge(meta, %{
       "error_class" => "billing_unavailable",
       "reason" => "quota_exhausted",
       "retryable" => false,
       "funding" => funding
     })}
  end

  # A ChatGPT plan that has credits its owner has not let it spend.
  defp unspent_credits?(record) do
    credits = get_in(record, ["quota", "credits"]) || %{}

    record["use_credits"] != true and
      (credits["has_credits"] == true or credits["unlimited"] == true)
  end

  # Only plans with a usable account: an empty pool is not an attempt, so its
  # "unavailable" never hides the answer of a Profile that could have served.
  # An account that turned the model off is not in its plan's pool for it.
  defp subscription_attempts(tenant, base, model) do
    for source <- @pool_sources,
        {:ok, route} <- [plan_route(model, source)],
        {:ok, [_ | _]} <- [Store.candidates(tenant, source, route["model"], nil, [], model)] do
      {{:subscription, model}, funding(source, nil),
       fn -> pool_opts(base, tenant, source, route["model"]) end}
    end
  end

  @doc "Whether `tenant` currently has a dispatchable subscription (or API key when `allow_paid`) for `model`."
  @spec dispatchable_catalog?(String.t(), String.t(), boolean()) :: boolean()
  def dispatchable_catalog?(tenant, model, allow_paid \\ false)
      when is_binary(tenant) and is_binary(model) and is_boolean(allow_paid) do
    subscription_dispatchable?(tenant, model) or
      (allow_paid and key_dispatchable?(tenant, model))
  end

  @doc """
  Whether `tenant` can currently dispatch a stored catalog `choice`, honoring
  an explicit `profile_id` pin, subscription cooldowns, and `allow_paid`.
  """
  @spec choice_dispatchable?(String.t(), map()) :: boolean()
  def choice_dispatchable?(tenant, %{"kind" => "catalog", "model" => model} = choice)
      when is_binary(tenant) and is_binary(model) and model != "" do
    case choice["profile_id"] do
      pin when is_binary(pin) and pin != "" ->
        pinned_profile_dispatchable?(tenant, pin, model)

      _unpinned ->
        dispatchable_catalog?(tenant, model, choice["allow_paid"] == true)
    end
  end

  def choice_dispatchable?(_tenant, _choice), do: false

  defp pinned_profile_dispatchable?(tenant, pin, model) do
    with :ok <- connection(tenant),
         {:ok, %{"disabled" => false} = record} <- Store.get(tenant, pin) do
      case record["credential"] do
        "subscription" ->
          source = record["source"]

          if source in @pool_sources and cooldown_ms(record) == 0 do
            with {:ok, route} <- plan_route(model, source),
                 {:ok, candidates} <-
                   Store.candidates(tenant, source, route["model"], pin, [], model) do
              Enum.any?(candidates, &(cooldown_ms(&1) == 0))
            else
              _ -> false
            end
          else
            false
          end

        "api_key" ->
          match?({:ok, _, _}, key_route(with_endpoints(record), model))

        _ ->
          false
      end
    else
      _ -> false
    end
  end

  @doc """
  Returns `{:ok, model_id}` for an alternative catalog model currently served by
  an enabled, signed-in, non-exhausted, non-cooling subscription Profile of
  `tenant` (never API keys or platform keys), excluding `exclude_models`.
  Returns `:none` when no healthy subscription fallback exists.
  """
  @spec fallback_subscription_model(String.t(), [String.t()]) :: {:ok, String.t()} | :none
  def fallback_subscription_model(tenant, exclude_models \\ [])
      when is_binary(tenant) and is_list(exclude_models) do
    excluded = MapSet.new(exclude_models)

    with :ok <- connection(tenant) do
      plans_by_source =
        Enum.reduce(@pool_sources, %{}, fn source, acc ->
          case Store.serving_subscriptions(tenant, source) do
            {:ok, %{profiles: profiles}} ->
              ready =
                Enum.filter(profiles, fn record ->
                  record["credential"] == "subscription" and
                    record["source"] == source and
                    cooldown_ms(record) == 0
                end)

              if ready == [], do: acc, else: Map.put(acc, source, ready)

            _ ->
              acc
          end
        end)

      if map_size(plans_by_source) == 0 do
        :none
      else
        recent =
          SalixAgent.Models.listed()
          |> Enum.sort_by(&{&1["release_date"] || "", &1["id"]}, :desc)

        recent_ids = MapSet.new(recent, & &1["id"])

        older =
          SalixAgent.Models.list()
          |> Enum.reject(&MapSet.member?(recent_ids, &1["id"]))
          |> Enum.sort_by(&{&1["release_date"] || "", &1["id"]}, :desc)

        (recent ++ older)
        |> Enum.reject(&MapSet.member?(excluded, &1["id"]))
        |> Enum.find_value(:none, fn model ->
          model_id = model["id"]

          if subscription_plans_serve?(plans_by_source, model_id) do
            {:ok, model_id}
          end
        end)
      end
    else
      _ -> :none
    end
  end

  defp subscription_plans_serve?(plans_by_source, model_id) do
    Enum.any?(@pool_sources, fn source ->
      case Map.get(plans_by_source, source) do
        [_ | _] = source_plans ->
          case plan_route(model_id, source) do
            {:ok, route} ->
              Enum.any?(source_plans, &plan_serves?(&1, model_id)) and
                SalixAgent.Profiles.rank(source_plans,
                  model: model_id,
                  provider_model: route["model"]
                ) != []

            :error ->
              false
          end

        _ ->
          false
      end
    end)
  end

  @doc "Whether a subscription Profile record would serve catalog `model` if signed in."
  @spec subscription_record_serves?(map(), String.t()) :: boolean()
  def subscription_record_serves?(
        %{"credential" => "subscription", "source" => source} = record,
        model
      )
      when source in @pool_sources and is_binary(model) and model != "" do
    case plan_route(model, source) do
      {:ok, %{"model" => provider_model}} ->
        plan_serves?(record, model) and
          SalixAgent.Profiles.rank([Map.put(record, "status", "ok")],
            model: model,
            provider_model: provider_model,
            keep_unusable: true
          ) != []

      _ ->
        false
    end
  end

  def subscription_record_serves?(_record, _model), do: false

  @doc """
  Whether `tenant` has any enabled, effectively signed-in cloud subscription Profile
  (including rate-limited/cooling or actively refreshing, excluding `cmft_station`)
  that serves catalog `model` under the same `plan_serves?/2` + `Profiles.rank/2`
  rules as `subscription_record_serves?/2`.
  """
  @spec effective_subscription_for_model?(String.t(), String.t()) :: boolean()
  def effective_subscription_for_model?(tenant, model)
      when is_binary(tenant) and tenant != "" and is_binary(model) and model != "" do
    Enum.any?(@pool_sources, fn source ->
      with {:ok, _route} <- plan_route(model, source),
           {:ok, records} <- Store.effective_subscriptions(tenant, source) do
        Enum.any?(records, &subscription_record_serves?(&1, model))
      else
        _ -> false
      end
    end)
  end

  def effective_subscription_for_model?(_tenant, _model), do: false

  @doc "Whether `tenant` currently has a ready (non-cooling) subscription for `model`."
  @spec subscription_dispatchable?(String.t(), String.t()) :: boolean()
  def subscription_dispatchable?(tenant, model) when is_binary(tenant) and is_binary(model) do
    Enum.any?(@pool_sources, fn source ->
      with {:ok, route} <- plan_route(model, source),
           {:ok, candidates} <- Store.candidates(tenant, source, route["model"], nil, [], model) do
        Enum.any?(candidates, &(cooldown_ms(&1) == 0))
      else
        _ -> false
      end
    end)
  end

  def subscription_dispatchable?(_tenant, _model), do: false

  @doc "Whether an error's `funding` metadata came from a tenant subscription pool attempt."
  @spec subscription_pool_funding?(term()) :: boolean()
  def subscription_pool_funding?(%{"source" => source} = funding)
      when source in @pool_sources do
    not (is_binary(funding["profile_id"]) and funding["profile_id"] != "")
  end

  def subscription_pool_funding?(_funding), do: false

  defp key_dispatchable?(tenant, model) when is_binary(tenant) and is_binary(model) do
    case Store.usable_api_keys(tenant) do
      {:ok, keys} -> Enum.any?(keys, &match?({:ok, _, _}, key_route(&1, model)))
      _ -> false
    end
  end

  defp key_dispatchable?(_tenant, _model), do: false

  # The Profile a failed attempt would have spent, for the member's own fix:
  # its catalog source and, for a key, the Profile they named. Never a credential.
  defp funding(source, nil), do: %{"source" => source}

  defp funding(source, record),
    do: %{"source" => source, "profile_id" => record["id"], "profile_name" => record["name"]}

  # Endpoint, credential and header fields a Profile's route replaces. The
  # rest of `base` is per-request runtime settings (streaming callbacks,
  # prompt_cache_key, transport_retry, response_format) and passes through.
  @route_fields ~w(api_key api_key_env auth_token auth_token_env default_headers
    provider protocol base_url transport account_pool account_pool_tenant account_pin)

  # A plan's pool route on top of the request's own settings.
  defp pool_opts(base, tenant, provider, model) do
    {session, base} = Map.pop(Map.drop(base, @route_fields), "route_session")
    {:ok, route} = resolve_config(%{"account_pool" => provider, "model" => model}, tenant)

    base
    |> Map.merge(route)
    |> maybe_put_prompt_cache_key(session)
  end

  defp key_attempts(tenant, base, model, keys) do
    for record <- keys, {:ok, request, protocol} <- [key_route(record, model)] do
      {:api_key,
       funding(record["source"] || "custom", record) |> Map.put(:account_id, record["id"]),
       fn -> open_key(tenant, base, record, request, protocol, "tenant") end}
    end
  end

  defp open_key(tenant, base, record, request, protocol, scope) do
    case Store.open(tenant, record["id"], record["credentials"]) do
      {:ok, credentials} when is_map(credentials) ->
        credentials = renew_console(tenant, record, credentials)
        key_opts(base, record, request, protocol, credentials["api_key"], scope)

      _ ->
        nil
    end
  end

  # ── OpenCode Go signed in with an OpenCode Console account ──────────────

  # The Console's access token lasts 30 days; it is renewed this long before.
  @console_renew_lead 3 * 24 * 3600

  # A signed-in account is its key: one Profile per Console account, which a
  # later sign-in to the same account renews rather than duplicates.
  defp save_console(tenant, token) do
    email = SalixAgent.OpenCodeConsole.email(token.access)
    console = console_credentials(token, email)

    with :ok <- connection(tenant),
         {:ok, existing} <- console_profile(tenant, email) do
      case existing do
        nil ->
          with {:ok, value, credentials} <-
                 source_value(tenant, %{
                   "source" => @console_source,
                   "api_key" => token.access,
                   "name" => console_name(email)
                 }),
               id = Store.id(),
               {:ok, ciphertext} <- Store.seal(tenant, id, Map.merge(credentials, console)),
               {:ok, record} <-
                 Store.create(
                   tenant,
                   value
                   |> Map.merge(%{
                     "id" => id,
                     "credential" => "api_key",
                     "status" => "ok",
                     "credentials" => ciphertext,
                     "disabled" => false
                   })
                   |> put_console_email(email)
                 ) do
            {:ok, Store.public(record)}
          end

        record ->
          with {:ok, ciphertext} <-
                 Store.seal(
                   tenant,
                   record["id"],
                   Map.merge(key_credentials(token.access), console)
                 ),
               {:ok, saved} <-
                 Store.update_edition(tenant, record["id"], record["version"], fn current ->
                   Store.update(
                     tenant,
                     current
                     |> Map.put("credentials", ciphertext)
                     |> Map.delete("refresh_deadline")
                     |> put_key_hint(token.access),
                     current["version"]
                   )
                 end) do
            {:ok, Store.public(saved)}
          end
      end
    end
  end

  defp console_credentials(token, email) do
    %{
      "console" =>
        %{"refresh" => token.refresh, "expires_at" => token.expires_at}
        |> then(&if(email, do: Map.put(&1, "email", email), else: &1))
    }
  end

  defp console_name(nil), do: "OpenCode Go"
  defp console_name(email), do: "OpenCode Go · " <> email

  defp put_console_email(record, nil), do: Map.put(record, "console_email", "")
  defp put_console_email(record, email), do: Map.put(record, "console_email", email)

  # The Profile an earlier sign-in to this Console account made, if any.
  defp console_profile(_tenant, nil), do: {:ok, nil}

  defp console_profile(tenant, email) do
    with {:ok, %{rows: rows}} <-
           Store.query(
             """
             SELECT value,version FROM subscription_accounts
             WHERE tenant_id=$1 AND value->>'source'=$2 AND value->>'console_email'=$3
             ORDER BY id LIMIT 1
             """,
             [tenant, @console_source, email]
           ) do
      case rows do
        [[value, version]] -> {:ok, Map.put(value, "version", version)}
        [] -> {:ok, nil}
      end
    end
  end

  # A signed-in key close to running out is renewed first. The renewal is
  # claimed on the Profile (`refresh_deadline`), so one request renews while
  # the others keep the current key, which still works for days; a refresh
  # token is spent when used. A refused renewal leaves the key as it is: it
  # works until it runs out, and a new sign-in replaces it.
  defp renew_console(
         tenant,
         record,
         %{"console" => %{"refresh" => refresh} = console} = credentials
       )
       when is_binary(refresh) do
    now = SystemsClock.system_time(:second)

    if console["expires_at"] - now > @console_renew_lead or
         (is_integer(record["refresh_deadline"]) and record["refresh_deadline"] > now) do
      credentials
    else
      claim = Map.put(record, "refresh_deadline", now + 30)

      with {:ok, claimed} <- Store.update_background(tenant, claim, record["version"]),
           {:ok, token} <- SalixAgent.OpenCodeConsole.renew(refresh),
           renewed =
             credentials
             |> Map.put("api_key", token.access)
             |> Map.merge(console_credentials(token, console["email"])),
           {:ok, ciphertext} <- Store.seal(tenant, record["id"], renewed),
           {:ok, _saved} <-
             Store.apply_background(
               tenant,
               record["id"],
               &(&1["refresh_deadline"] == claimed["refresh_deadline"]),
               &(&1
                 |> Map.put("credentials", ciphertext)
                 |> Map.delete("refresh_deadline")
                 |> put_key_hint(token.access))
             ) do
        renewed
      else
        {:error, :refused} ->
          # Signed out at the Console, or the token was spent elsewhere: not
          # asked again before the key runs out, nor more than hourly after.
          Log.emit("console_renew_refused")

          Store.apply_background(
            tenant,
            record["id"],
            &(&1["refresh_deadline"] == now + 30),
            &Map.put(&1, "refresh_deadline", max(console["expires_at"], now + 3600))
          )

          credentials

        {:error, reason} ->
          Log.emit("console_renew_failed", reason: inspect(reason))
          credentials
      end
    end
  end

  defp renew_console(_tenant, _record, credentials), do: credentials

  # The Profile's own credential only: the template's key never reaches a
  # Profile's endpoint. Only a Custom endpoint may have none.
  defp key_opts(base, record, request, protocol, key, scope) do
    {session, base} = Map.pop(Map.drop(base, @route_fields), "route_session")

    auth =
      cond do
        is_binary(key) and key != "" and protocol == "anthropic" and
            record["auth"] == "bearer" ->
          %{"auth_token" => key}

        is_binary(key) and key != "" ->
          %{"api_key" => key}

        record["source"] == "custom" ->
          %{}

        true ->
          nil
      end

    if auth do
      base
      |> Map.merge(auth)
      |> Map.merge(%{
        "provider" => record["source"],
        "protocol" => protocol,
        "base_url" => get_in(with_endpoints(record), ["endpoints", protocol]),
        "model" => request,
        "credential_scope" => scope
      })
      |> Models.put_anthropic_stream_efforts(base["model"], record)
      |> put_source_headers(record, session)
      |> maybe_put_prompt_cache_key(session)
    end
  end

  # Auto-populate a per-session `prompt_cache_key` only for OpenAI catalog
  # routes (subscription pools like Codex/Grok/Copilot and OpenAI API keys).
  # Non-OpenAI routes are never auto-populated, and an explicit non-empty
  # caller `prompt_cache_key` is preserved untouched.
  defp maybe_put_prompt_cache_key(%{"provider" => "openai"} = opts, session)
       when is_binary(session) and session != "" do
    case opts["prompt_cache_key"] do
      key when is_binary(key) and key != "" -> opts
      _ -> Map.put(opts, "prompt_cache_key", session)
    end
  end

  defp maybe_put_prompt_cache_key(opts, _session), do: opts

  # OpenCode Go refuses a request without an `x-opencode-session` id (HTTP 400
  # `MissingSessionID`): one per Session keeps its requests on one routing and
  # prompt-cache lane. Without a Session, the Profile's own id.
  defp put_source_headers(opts, %{"source" => "opencode-go"} = record, session),
    do: Map.put(opts, "default_headers", %{"x-opencode-session" => session || record["id"]})

  # OpenRouter enables provider sticky routing from the first request when
  # `x-session-id` is set, covering both `chat_completions` and `anthropic`
  # protocols. Requests without a Session omit it so unrelated calls are not
  # pinned to the same sticky lane.
  defp put_source_headers(opts, %{"source" => "openrouter"}, session)
       when is_binary(session) and session != "",
       do: Map.put(opts, "default_headers", %{"x-session-id" => session})

  defp put_source_headers(opts, _record, _session), do: opts

  # The Session a catalog request belongs to, for sources that key routing or
  # prompt caching by it (`put_source_headers/3`, `maybe_put_prompt_cache_key/2`).
  defp put_route_session(base, identity) do
    case route_session_id(identity) || present_session_id(base["session_id"]) do
      session when is_binary(session) ->
        Map.put(base, "route_session", SalixAgent.LLM.prompt_cache_key(session))

      nil ->
        base
    end
  end

  defp route_session_id(identity) when is_map(identity) do
    present_session_id(Map.get(identity, :session_id)) ||
      present_session_id(Map.get(identity, "session_id"))
  end

  defp route_session_id(identity) when is_list(identity) do
    present_session_id(Keyword.get(identity, :session_id))
  end

  defp route_session_id(_identity), do: nil

  defp present_session_id(session) when is_binary(session) and session != "", do: session
  defp present_session_id(_), do: nil

  # A key serves nothing its owner turned off for it.
  defp key_route(record, model) do
    if excluded?(record, model), do: :error, else: source_route(record, model)
  end

  # An explicit binding takes precedence over the source's default route.
  defp source_route(%{"route_overrides" => overrides} = record, model)
       when is_map_key(overrides, model) do
    endpoints = with_endpoints(record)["endpoints"]

    case Map.fetch!(overrides, model) do
      %{"request" => request, "protocol" => protocol}
      when is_binary(request) and is_map_key(endpoints, protocol) ->
        {:ok, request, protocol}

      _ ->
        :error
    end
  end

  # The catalog names the request id a source uses. A Custom endpoint is not in
  # the catalog: it serves the model ids it listed when it was connected.
  defp source_route(%{"source" => "custom", "endpoints" => endpoints} = record, model)
       when map_size(endpoints) == 1 do
    if model in List.wrap(record["models"]),
      do: {:ok, model, hd(Map.keys(endpoints))},
      else: :error
  end

  defp source_route(%{"source" => source, "endpoints" => endpoints}, model)
       when is_binary(source) and is_map(endpoints) do
    case SalixAgent.Models.route(model, source) do
      {:ok, %{"model" => request, "protocol" => protocol}} when is_map_key(endpoints, protocol) ->
        {:ok, request, protocol}

      _ ->
        :error
    end
  end

  defp source_route(_, _), do: :error

  defp run_attempts([], _call, _started?, _identity, last), do: last

  # The fee check before the platform keys in `deduct` billing: a refusal
  # skips them, and is the answer when no Profile of the Tenant serves.
  defp run_attempts(
         [{:platform_gate, gate_funding, admit} | rest],
         calls,
         started?,
         identity,
         last
       ) do
    case admit.() do
      :ok ->
        after_platform_gate_admit(gate_funding, nil, rest, calls, started?, identity, last)

      {:ok, decision} when is_map(decision) ->
        rest =
          Enum.map(rest, fn
            {:platform_key, %{served: served} = funding, prepare} when is_map(served) ->
              {:platform_key,
               Map.put(funding, :served, Map.put(served, "admission_decision", decision)),
               prepare}

            other ->
              other
          end)

        after_platform_gate_admit(gate_funding, decision, rest, calls, started?, identity, last)

      {:error, decision} ->
        rest = Enum.reject(rest, &match?({:platform_key, _, _}, &1))

        run_attempts(
          rest,
          calls,
          started?,
          identity,
          first_error(last, platform_refused(decision))
        )
    end
  end

  defp run_attempts(
         [{kind, funding, prepare} | rest],
         {call, on_received, model} = calls,
         started?,
         identity,
         last
       ) do
    {served, funding} = Map.pop(funding, :served)
    {account, funding} = Map.pop(funding, :account_id)
    {_route_identity, funding} = Map.pop(funding, :route_identity)

    case prepare.() do
      nil ->
        # A key Profile whose sealed key does not open (or has none) serves
        # nothing; say which, since the request may then end as a bare 503.
        Log.context([account_id: account], fn ->
          Log.emit("catalog_attempt_unavailable", outcome: "error", error_code: "unavailable")
        end)

        run_attempts(rest, calls, started?, identity, last)

      opts ->
        if excluded_protocol?(opts) do
          run_attempts(rest, calls, started?, identity, last)
        else
          result =
            case kind do
              {:subscription, model} ->
                dispatch_pool(opts, call, started?, identity, on_received, model)

              # Each key's own answer, so a failed catalog dispatch shows
              # which Profile failed and how, as a subscription attempt does.
              kind when kind in [:api_key, :platform_key] ->
                result =
                  Log.context([account_id: account], fn ->
                    Log.span("catalog_key_attempt", [], fn -> call.(opts) end)
                  end)

                # A platform key is not an account of the Tenant.
                if kind == :api_key,
                  do: tag_meta(result, "model_account_id", account),
                  else: result
            end

          report_attempt_model_not_found(result, kind, funding, opts, model)

          case tag_funding(result, funding) do
            {:error, _meta} = error ->
              handle_attempt_error(error, opts, rest, calls, started?, identity, last)

            {:error, {:http, status, _body}, _usage} = error when is_integer(status) ->
              handle_attempt_error(error, opts, rest, calls, started?, identity, last)

            ok ->
              ok
              |> tag_served(served)
              |> tag_served_route(opts)
          end
        end
    end
  end

  defp after_platform_gate_admit(gate_funding, decision, rest, calls, started?, identity, last) do
    pricing_gate = Map.get(gate_funding, :pricing_gate)

    exempt? =
      is_nil(pricing_gate) or
        pricing_gate[:exempt?] == true or
        platform_decision_pricing_exempt?(decision)

    if exempt? do
      run_attempts(rest, calls, started?, identity, last)
    else
      {platform_keys, other_attempts} = Enum.split_with(rest, &match?({:platform_key, _, _}, &1))

      if platform_keys == [] do
        run_attempts(rest, calls, started?, identity, last)
      else
        {priced_keys, rejections} = filter_priced_platform_keys(platform_keys, pricing_gate)

        if priced_keys != [] do
          run_attempts(priced_keys ++ other_attempts, calls, started?, identity, last)
        else
          refusal = platform_pricing_refusal_decision(pricing_gate.model, rejections)

          run_attempts(
            other_attempts,
            calls,
            started?,
            identity,
            first_error(last, platform_refused(refusal))
          )
        end
      end
    end
  end

  # Each attempt that the provider answers "model not found", so a retired
  # route shows even when another Profile then serves the request. The source
  # is the route that answered: the platform key's own source, else the
  # Profile's. A model or endpoint only the member configured (a `custom`
  # Profile, a model the product does not list) is the member's to fix.
  defp report_attempt_model_not_found(result, kind, funding, opts, model) do
    provider = if kind == :platform_key, do: opts["provider"], else: funding["source"]

    if SalixAgent.LLM.ModelNotFound.answered?(result) and provider != "custom" and
         match?({:ok, _}, SalixAgent.Models.get(model)) do
      funded_by = if kind == :platform_key, do: "platform", else: "tenant"
      SalixAgent.LLM.ModelNotFound.log(result, model, provider, funded_by)
    end
  end

  defp excluded_protocol?(%{"exclude_protocols" => excluded, "protocol" => protocol})
       when is_list(excluded) and is_binary(protocol),
       do: protocol in excluded

  defp excluded_protocol?(_opts), do: false

  defp billing_provider(source, base_url, request) do
    SalixAgent.LLMProvider.provider(%{
      "provider" => if(source != "custom", do: source),
      "base_url" => base_url,
      "model" => request
    }) || "unknown"
  end

  defp served_route(opts) when is_map(opts) do
    %{
      "provider" => billing_provider(opts["provider"], opts["base_url"], opts["model"]),
      "model" => opts["model"],
      "catalog_id" => opts["catalog_model"],
      "protocol" => opts["protocol"]
    }
    |> Enum.reject(fn {_key, value} -> value in [nil, ""] end)
    |> Map.new()
  end

  # On a platform Router's route, the response meta names what served it:
  # `%{"scope" => "platform" | "tenant", "billing" => ...}`. Metering reads it.
  defp tag_served(result, served), do: tag_meta(result, "funding", served)

  defp tag_served_route({:error, %{} = meta}, opts) when is_map(opts) do
    route = served_route(opts)
    if route == %{}, do: {:error, meta}, else: {:error, Map.put_new(meta, "served_route", route)}
  end

  defp tag_served_route(result, opts) when is_map(opts) do
    route = served_route(opts)
    if route == %{}, do: result, else: tag_meta(result, "served_route", route)
  end

  defp tag_served_route(result, _opts), do: result

  defp tag_meta(result, _key, nil), do: result

  defp tag_meta(result, key, value) when is_tuple(result) and tuple_size(result) >= 2 do
    last = tuple_size(result) - 1

    case {elem(result, 0), elem(result, last)} do
      {kind, %{} = meta} when kind in [:final, :assistant, :ok] and (last >= 2 or kind == :ok) ->
        put_elem(result, last, Map.put(meta, key, value))

      _ ->
        result
    end
  end

  defp tag_meta(result, _key, _value), do: result

  defp handle_attempt_error(error, opts, rest, calls, started?, identity, last) do
    # Keep the first answer that another Profile could not change.
    tagged = tag_served_route(error, opts)

    if not started?.() and fail_over?(error),
      do: run_attempts(rest, calls, started?, identity, first_error(last, tagged)),
      else: tagged
  end

  # Another Profile helps only when this one could not take the request: its
  # credential, quota or route was refused, or the provider was down. A timeout
  # may have done the work already, and a request error would recur anywhere.
  defp fail_over?(error) do
    status = error_status(error)

    status in [401, 402, 403, 404, 429] or status in [500, 502, 503, 529] or
      model_not_found_400?(error)
  end

  defp model_not_found_400?(error) do
    error_status(error) == 400 and
      (error_failure_class(error) == "model_not_found" or
         structured_model_not_found?(error_body(error)))
  end

  defp structured_model_not_found?(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, %{} = decoded} -> structured_model_not_found?(decoded)
      _ -> false
    end
  end

  defp structured_model_not_found?(%{} = payload) do
    nested = payload["error"] || payload[:error]

    has_model_not_found_field?(payload) or
      (is_map(nested) and has_model_not_found_field?(nested))
  end

  defp structured_model_not_found?(_), do: false

  defp has_model_not_found_field?(%{} = map) do
    Enum.any?(
      [
        map["failure_class"] || map[:failure_class],
        map["code"] || map[:code],
        map["type"] || map[:type]
      ],
      fn
        value when is_binary(value) ->
          value |> String.trim() |> String.downcase() == "model_not_found"

        _ ->
          false
      end
    )
  end

  defp tag_funding({:error, %{} = meta}, funding),
    do: {:error, Map.put_new(meta, "funding", compact_funding(funding))}

  defp tag_funding(result, _funding), do: result

  defp compact_funding(funding),
    do: funding |> Enum.reject(fn {_key, value} -> value in [nil, ""] end) |> Map.new()

  defp first_error({:error, %{"body" => "no enabled profile serves " <> _}}, error), do: error
  defp first_error(last, _error), do: last

  def catalog_route?(opts) when is_map(opts) or is_list(opts) do
    opts = Map.new(opts, fn {key, value} -> {to_string(key), value} end)

    SalixStore.Ids.valid_tenant_id?(opts["catalog_tenant"]) and is_binary(opts["catalog_model"]) and
      opts["base_url"] == "catalog://"
  end

  def catalog_route?(_), do: false

  @doc "Whether a resolved route is a catalog route with the platform Router mark."
  def platform_route?(opts) when is_map(opts) or is_list(opts) do
    catalog_route?(opts) and
      Enum.any?(opts, fn {key, value} -> to_string(key) == "platform" and value == true end)
  end

  def platform_route?(_), do: false

  @doc "Whether a resolved route is a platform-only routed catalog route."
  def platform_only_route?(opts) when is_map(opts) or is_list(opts) do
    catalog_route?(opts) and
      Enum.any?(opts, fn {key, value} -> to_string(key) == "platform_only" and value == true end)
  end

  def platform_only_route?(_), do: false

  @route_control_keys MapSet.new(~w(
    platform platform_only platform_record_only credential_scope catalog_tenant catalog_model
    base_url account_pool_tenant protocol platform_override_from platform_admit
  ))

  @doc """
  Whether a resolved route may execute a platform-only `record` request: either
  a platform-marked catalog route (whose `PlatformRouter` billing is still
  checked at dispatch) or a direct platform-scoped model outside catalog and
  tenant subscription pools. Conflicting duplicate route-control keys fail closed.
  """
  def platform_record_route_allowed?(opts) when is_map(opts) or is_list(opts) do
    if conflicting_route_keys?(opts) do
      false
    else
      config = Map.new(opts, fn {key, value} -> {to_string(key), value} end)

      cond do
        catalog_route?(config) -> config["platform"] == true
        owns_route?(config) -> false
        true -> config["credential_scope"] == "platform"
      end
    end
  end

  def platform_record_route_allowed?(_), do: false

  defp conflicting_route_keys?(opts) do
    opts
    |> Enum.reduce_while(%{}, fn
      {key, value}, seen ->
        sk = to_string(key)

        if MapSet.member?(@route_control_keys, sk) do
          case Map.fetch(seen, sk) do
            {:ok, prev} when prev != value -> {:halt, :conflict}
            _ -> {:cont, Map.put(seen, sk, value)}
          end
        else
          {:cont, seen}
        end

      _other, _seen ->
        {:halt, :conflict}
    end)
    |> Kernel.==(:conflict)
  end

  defp platform_serving_model(model, config) do
    if model == SalixAgent.VoiceCuaModel.model_id() and
         is_binary(config["platform_override_from"]),
       do: config["platform_override_from"],
       else: model
  end

  defp platform_record_only?(opts) when is_map(opts) or is_list(opts) do
    Enum.any?(opts, fn
      {key, value} -> to_string(key) == "platform_record_only" and value == true
      _ -> false
    end)
  end

  defp platform_record_only?(_), do: false

  defp drop_platform_record_only(opts) when is_map(opts),
    do: Map.drop(opts, [:platform_record_only, "platform_record_only"])

  defp drop_platform_record_only(opts) when is_list(opts),
    do: Enum.reject(opts, fn {key, _} -> to_string(key) == "platform_record_only" end)

  defp drop_platform_record_only(opts), do: opts

  defp platform_record_only_error(reason) do
    {:error,
     %{
       "error_class" => "billing_unavailable",
       "reason" => reason,
       "retryable" => false
     }}
  end

  # A pinned account is the only candidate, whatever its rank in the pool. It
  # still passes the pool's filter: its plan, enabled and active, and quota
  # left for this model. Otherwise the request is cleanly unavailable.
  # `catalog_model`: the catalog id this request serves, so an account that
  # turned it off is no candidate. Nil on a template's own pool route.
  defp pool_candidates(tenant, provider, %{"account_pin" => id} = config, catalog_model)
       when is_binary(id),
       do: Store.candidates(tenant, provider, config["model"], id, [], catalog_model)

  defp pool_candidates(tenant, provider, config, catalog_model),
    do: Store.candidates(tenant, provider, config["model"], nil, [], catalog_model)

  # `on_received` runs when a worker passes on the first response bytes.
  # At most this many accounts serve one request, refills included.
  @account_attempts 10

  defp dispatch_pool(
         opts,
         call,
         started?,
         identity,
         on_received \\ fn -> :ok end,
         catalog_model \\ nil
       ) do
    if owns_route?(opts) do
      config = Map.new(opts, fn {k, v} -> {to_string(k), v} end)
      tenant = config["account_pool_tenant"]
      provider = route_provider(config)

      Log.context([tenant_id: tenant, provider: provider] ++ Log.sanitize(identity), fn ->
        Log.span("subscription_dispatch", [], fn ->
          case with(
                 :ok <- connection(tenant),
                 do: pool_candidates(tenant, provider, config, catalog_model)
               ) do
            {:ok, candidates} ->
              {ready, cooling} = Enum.split_with(candidates, &(cooldown_ms(&1) == 0))

              Log.emit("subscription_account_selection",
                candidate_count: length(candidates),
                ready_count: length(ready),
                cooling_count: length(cooling)
              )

              {:error, unavailable} =
                if candidates == [] do
                  case Store.reauthorization_account(
                         tenant,
                         provider,
                         config["model"],
                         config["account_pin"],
                         catalog_model
                       ) do
                    {:ok, %{} = record} ->
                      subscription_sign_in(provider, record, %{
                        pin: config["account_pin"],
                        model: config["model"],
                        catalog_model: catalog_model
                      })

                    _ ->
                      SalixAgent.LLM.Error.subscription_accounts_unavailable(provider)
                  end
                else
                  SalixAgent.LLM.Error.subscription_accounts_unavailable(provider)
                end

              unavailable =
                case cooling do
                  [] ->
                    unavailable

                  _ ->
                    Map.put(
                      unavailable,
                      "retry_after_ms",
                      Enum.min(Enum.map(cooling, &cooldown_ms/1))
                    )
                end

              # An account that rejects a model keeps its rank, so a request
              # that ran out of fetched candidates asks for the next ones.
              refill = fn tried ->
                if is_binary(config["account_pin"]) do
                  []
                else
                  case Store.candidates(
                         tenant,
                         provider,
                         config["model"],
                         nil,
                         tried,
                         catalog_model
                       ) do
                    {:ok, more} -> Enum.filter(more, &(cooldown_ms(&1) == 0))
                    _ -> []
                  end
                end
              end

              budget =
                case config["max_account_attempts"] do
                  n when is_integer(n) and n > 0 -> min(n, @account_attempts)
                  _ -> @account_attempts
                end

              execute_candidates(
                tenant,
                provider,
                config,
                ready,
                {call, on_received},
                started?,
                {:error, unavailable},
                %{
                  tried: [],
                  refill: refill,
                  budget: budget,
                  refreshed: [],
                  catalog_model: catalog_model
                }
              )

            {:error, :not_configured} ->
              SalixAgent.LLM.Error.http(provider, 400, error_message(:not_configured))

            _ ->
              SalixAgent.LLM.Error.http(provider, 503, "subscription storage unavailable")
          end
        end)
      end)
    else
      call.(drop_platform_record_only(opts))
    end
  end

  @doc """
  Whether a `subscription_authentication_required` stop has recovered for `tenant`.

  Mirrors normal dispatch candidacy:
  - Unpinned catalog route (`"pinned" => false` with `"catalog_model"`): any pool provider
    serving `catalog_model` (via `plan_route/2`) that has an enabled, effectively signed-in
    subscription candidate clears the stop.
  - Unpinned single-provider pool route (`"pinned" => false` without `"catalog_model"`):
    any enabled, effectively signed-in subscription of `source` serving `route["model"]`.
  - Pinned route or missing route scope (fail-closed): only the named `profile_id` being
    enabled and effectively signed in (including an active refresh claim).
  """
  def subscription_auth_recovered?(tenant, detail, scope \\ nil)

  def subscription_auth_recovered?(tenant, %{} = detail, scope)
      when is_binary(tenant) and tenant != "" do
    route = if is_map(scope), do: scope, else: detail
    profile_id = detail["profile_id"]
    source = detail["source"]
    catalog_model = route["catalog_model"]

    cond do
      route["pinned"] == false and is_binary(catalog_model) and catalog_model != "" ->
        Enum.any?(@pool_sources, fn pool_source ->
          case plan_route(catalog_model, pool_source) do
            {:ok, planned} ->
              Store.effective_candidates?(
                tenant,
                pool_source,
                planned["model"],
                nil,
                catalog_model
              )

            _ ->
              false
          end
        end)

      route["pinned"] == false and is_binary(source) and source != "" ->
        Store.effective_candidates?(
          tenant,
          source,
          route["model"],
          nil,
          nil
        )

      is_binary(profile_id) and profile_id != "" ->
        case Store.get(tenant, profile_id) do
          {:ok, record} -> Store.effective_ok?(record)
          _ -> false
        end

      true ->
        false
    end
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  def subscription_auth_recovered?(_tenant, _detail, _scope), do: false

  @doc "Whether a Session activity carrying `subscription_authentication_required` has recovered."
  def session_subscription_auth_recovered?(
        agent_id,
        %{
          "state" => "error",
          "issue" => "subscription_authentication_required",
          "issue_detail" => %{} = detail
        } = activity
      )
      when is_binary(agent_id) and agent_id != "" do
    if SalixStore.Ids.valid_agent_id?(agent_id) do
      tenant_id = SalixStore.Ids.tenant_id_from_agent!(agent_id)
      subscription_auth_recovered?(tenant_id, detail, activity["subscription_auth_scope"])
    else
      false
    end
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  def session_subscription_auth_recovered?(_agent_id, _activity), do: false

  defp subscription_sign_in(provider, record, scope) do
    {:error, meta} =
      SalixAgent.LLM.Error.http(provider, 401, "subscription authorization required")

    funding =
      funding(provider, record)
      |> Map.put("pinned", is_binary(scope[:pin]) and scope[:pin] != "")
      |> then(fn map ->
        if is_binary(scope[:model]) and scope[:model] != "",
          do: Map.put(map, "model", scope[:model]),
          else: map
      end)
      |> then(fn map ->
        if is_binary(scope[:catalog_model]) and scope[:catalog_model] != "",
          do: Map.put(map, "catalog_model", scope[:catalog_model]),
          else: map
      end)

    {:error,
     Map.merge(meta, %{
       "error_class" => "billing_unavailable",
       "reason" => "subscription_authentication_required",
       "retryable" => false,
       "funding" => funding
     })}
  end

  defp recovery_failure(tenant, provider, rejected, scope) do
    case Store.get(tenant, rejected["id"]) do
      {:ok, current} ->
        if same_credentials?(current, rejected) and current["status"] == "login" and
             is_nil(current["refresh_deadline"]) do
          subscription_sign_in(provider, current, scope)
        else
          refresh_unavailable(provider, current["refresh_deadline"])
        end

      _ ->
        refresh_unavailable(provider, nil)
    end
  end

  defp refresh_unavailable(provider, deadline) do
    delay =
      if is_integer(deadline),
        do: max(1_000, min(10_000, (deadline - SystemsClock.system_time(:second)) * 1000)),
        else: 1_000

    {:error, meta} =
      SalixAgent.LLM.Error.http(provider, 503, "subscription refresh temporarily unavailable")

    {:error, Map.merge(meta, %{"retryable" => true, "retry_after_ms" => delay})}
  end

  defp cooldown_ms(%{"cooldown_until" => until}) when is_integer(until),
    do: (until - SystemsClock.system_time(:millisecond)) |> max(0) |> min(30_000)

  defp cooldown_ms(_), do: 0

  # Out of fetched candidates after a model-level rejection (403, 404, or
  # model_not_found): fetch the next accounts this request has not tried, since
  # such an account keeps its rank. Account-level failures keep the bound of one
  # fetch.
  defp execute_candidates(tenant, provider, config, [], calls, started?, last, attempts) do
    model_rejected = error_status(last) in [403, 404] or model_not_found_400?(last)

    case model_rejected and attempts.budget > 0 and attempts.refill.(attempts.tried) do
      [_ | _] = more ->
        execute_candidates(tenant, provider, config, more, calls, started?, last, attempts)

      _ ->
        last
    end
  end

  defp execute_candidates(_, _, _, _, _, _, last, %{budget: 0}), do: last

  defp execute_candidates(
         tenant,
         provider,
         config,
         [candidate | rest],
         {call, on_received} = calls,
         started?,
         last,
         attempts
       ) do
    attempts = %{
      attempts
      | tried: [candidate["id"] | attempts.tried],
        budget: attempts.budget - 1
    }

    Log.context([account_id: candidate["id"]], fn ->
      Log.emit("subscription_account_selected", candidate_count: length(rest) + 1)

      case prepare(tenant, candidate) do
        {:ok, record, credentials} ->
          credentials = Map.drop(credentials, ["refresh_token", "id_token"])

          credential = %{"provider" => provider, "credentials" => credentials}

          received = SystemsRuntime.Atomics.new(4, [])

          transport = fn url, opts ->
            path = URI.parse(url).path

            SalixAgent.SubscriptionWorker.post(
              path,
              opts,
              credential,
              fn ->
                SystemsRuntime.Atomics.put(received, 1, 1)
                on_received.()
              end,
              fn -> SystemsRuntime.Atomics.put(received, 2, 1) end,
              fn -> SystemsRuntime.Atomics.put(received, 3, 1) end,
              fn -> SystemsRuntime.Atomics.put(received, 4, 1) end
            )
          end

          resolved =
            config
            |> Map.put("transport", transport)
            |> Models.put_anthropic_stream_efforts(
              attempts.catalog_model || config["model"],
              record
            )

          result = Log.span("subscription_account_attempt", [], fn -> call.(resolved) end)

          case result do
            {:error, _meta} = error ->
              handle_candidate_error(
                error,
                tenant,
                provider,
                config,
                record,
                rest,
                calls,
                started?,
                received,
                attempts
              )

            {:error, {:http, status, _body}, _usage} = error when is_integer(status) ->
              handle_candidate_error(
                error,
                tenant,
                provider,
                config,
                record,
                rest,
                calls,
                started?,
                received,
                attempts
              )

            _ ->
              tag_meta(result, "model_account_id", record["id"])
          end

        {:error, {:worker_rejected, status, code}} ->
          SalixAgent.LLM.Error.http(provider, status, code)

        {:error, :authorization_unavailable} ->
          execute_candidates(
            tenant,
            provider,
            config,
            rest,
            calls,
            started?,
            recovery_failure(tenant, provider, candidate, %{
              pin: config["account_pin"],
              model: config["model"],
              catalog_model: attempts.catalog_model
            }),
            attempts
          )

        _ ->
          execute_candidates(tenant, provider, config, rest, calls, started?, last, attempts)
      end
    end)
  end

  # Reload through the same model and account policy. A concurrent sign-in may
  # already have replaced the rejected credentials. The refresh claim remains
  # the existing compare-and-swap owner, so only one request exchanges them.
  defp recover_rejected_credentials(tenant, provider, config, rejected, catalog_model) do
    with {:ok, [current]} <-
           Store.candidates(tenant, provider, config["model"], rejected["id"], [], catalog_model) do
      if same_credentials?(current, rejected),
        do: refresh(tenant, current, true),
        else: prepare(tenant, current)
    end
  end

  defp require_sign_in(tenant, rejected) do
    Store.apply_background(
      tenant,
      rejected["id"],
      &(same_credentials?(&1, rejected) and &1["status"] == "ok"),
      &Map.merge(&1, %{"status" => "login", "refresh_deadline" => nil})
    )
  end

  defp handle_candidate_error(
         error,
         tenant,
         provider,
         config,
         record,
         rest,
         calls,
         started?,
         received,
         attempts
       ) do
    status = error_status(error)
    recover_auth? = status == 401 and provider in ["codex", "claude"]

    # Owner decision: a 400, 403 or 404 rejects this model or
    # request, not the account, so other requests keep it.
    # Only Codex and Claude have classified refresh authentication failures.
    # Their 401 responses use recovery. Other providers' 401, and
    # 402, 429, 5xx and transport failures still cool it down.
    # A worker that refused before running says nothing of the account,
    # nor does a failure of this node's worker (`worker_down`,
    # `worker_unavailable`, `worker_busy`), even after a partial stream.
    # A stream that the upstream interrupted after it began is
    # not an account limit. With no other ready account, a cooldown
    # would only block the retry of the same request.
    rejected = SystemsRuntime.Atomics.get(received, 2) == 1
    local = SystemsRuntime.Atomics.get(received, 3) == 1

    sole_interrupted =
      rest == [] and SystemsRuntime.Atomics.get(received, 4) == 1 and
        attempts.refill.(attempts.tried) == []

    unless rejected or local or sole_interrupted or recover_auth? or
             status in [400, 403, 404],
           do: cool_down(tenant, record)

    # A 403 for every model means the account itself is refused;
    # each one is logged against the account so that shows.
    if status == 403, do: Log.emit("subscription_account_forbidden", http_status: 403)

    cond do
      rejected ->
        error

      # A request-level 400 fails the same way on every account.
      status == 400 and not model_not_found_400?(error) ->
        error

      # A gateway timeout (504) may have already run upstream; do not replay
      # on another account in the pool, matching `fail_over?/1`.
      status == 504 ->
        error

      SystemsRuntime.Atomics.get(received, 1) == 1 or started?.() ->
        Log.emit("subscription_retry_stopped", candidate_count: length(rest))
        error

      recover_auth? and record["id"] not in attempts.refreshed and attempts.budget > 0 ->
        attempts = %{attempts | refreshed: [record["id"] | attempts.refreshed]}

        case recover_rejected_credentials(
               tenant,
               provider,
               config,
               record,
               attempts.catalog_model
             ) do
          {:ok, renewed, _credentials} ->
            execute_candidates(
              tenant,
              provider,
              config,
              [renewed | rest],
              calls,
              started?,
              error,
              attempts
            )

          _ ->
            execute_candidates(
              tenant,
              provider,
              config,
              rest,
              calls,
              started?,
              recovery_failure(tenant, provider, record, %{
                pin: config["account_pin"],
                model: config["model"],
                catalog_model: attempts.catalog_model
              }),
              attempts
            )
        end

      true ->
        result =
          if recover_auth? do
            if record["id"] in attempts.refreshed, do: require_sign_in(tenant, record)

            recovery_failure(tenant, provider, record, %{
              pin: config["account_pin"],
              model: config["model"],
              catalog_model: attempts.catalog_model
            })
          else
            error
          end

        Log.emit("subscription_retry_next", candidate_count: length(rest))

        execute_candidates(
          tenant,
          provider,
          config,
          rest,
          calls,
          started?,
          result,
          attempts
        )
    end
  end

  defp error_status({:error, inner}), do: error_status(inner)
  defp error_status({:error, inner, _usage}), do: error_status(inner)
  defp error_status({:http, status, _body}) when is_integer(status), do: status
  defp error_status(%{} = meta), do: meta["status"] || meta[:status]
  defp error_status(_), do: nil

  defp error_body({:error, inner}), do: error_body(inner)
  defp error_body({:error, inner, _usage}), do: error_body(inner)
  defp error_body({:http, status, body}) when is_integer(status), do: body
  defp error_body(%{} = meta), do: meta["body"] || meta[:body]
  defp error_body(_), do: nil

  defp error_failure_class({:error, inner}), do: error_failure_class(inner)
  defp error_failure_class({:error, inner, _usage}), do: error_failure_class(inner)

  defp error_failure_class(%{} = meta) do
    case meta["failure_class"] || meta[:failure_class] do
      value when is_binary(value) -> value |> String.trim() |> String.downcase()
      _ -> nil
    end
  end

  defp error_failure_class(_), do: nil

  defp cool_down(tenant, record) do
    Log.context(
      [
        tenant_id: tenant,
        account_id: record["id"],
        provider: record["source"],
        retry_after_ms: 30_000
      ],
      fn ->
        Log.span("subscription_account_cooldown", [], fn ->
          Store.apply_background(
            tenant,
            record["id"],
            &same_credentials?(&1, record),
            &Map.put(&1, "cooldown_until", SystemsClock.system_time(:millisecond) + 30_000)
          )
        end)
      end
    )
  end

  def validate_config(config, tenant) do
    case config do
      # The model is checked when it is chosen (`SalixAgent.ModelChoice.choose/2`).
      # A stored choice whose Custom endpoint was removed later still resolves:
      # no Profile serves it at dispatch, and the input stops as
      # `model_unavailable`.
      %{"catalog_model" => model} when is_binary(tenant) ->
        if is_boolean(config["allow_paid"]) and
             (is_nil(config["profile_id"]) or is_binary(config["profile_id"])) and
             is_binary(model) and model != "",
           do: :ok,
           else: {:error, {:bad_request, "catalog models require a model and allow_paid"}}

      %{"catalog_model" => _} ->
        {:error, {:bad_request, "catalog models require a tenant"}}

      %{"account_pool" => provider} when is_binary(tenant) and is_map_key(@providers, provider) ->
        :ok

      %{"account_pool" => _} ->
        {:error, {:bad_request, "account pools require a tenant and a subscription provider"}}

      _ ->
        :ok
    end
  end

  @doc "A model outside the catalog that a Custom endpoint or subscription lists."
  def custom_model(tenant, model, profile_id \\ nil) do
    case Store.unlisted_model_info(tenant, model, nil, profile_id) do
      {:ok, listing} -> {:ok, unlisted_model(model, listing)}
      :error -> {:error, :invalid_model_configuration}
    end
  end

  @doc "A model an enabled, signed-in subscription of this source lists."
  def plan_listed_model(tenant, provider, model, profile_id \\ nil)

  def plan_listed_model(tenant, provider, model, profile_id) when provider in @pool_sources do
    with {:ok, listing} <- Store.unlisted_model_info(tenant, model, provider, profile_id) do
      {:ok, unlisted_model(model, listing)}
    end
  end

  def plan_listed_model(_, _, _, _), do: :error

  defp unlisted_model(model, %{info: info, credential: credential, source: source}) do
    subscription? = credential == "subscription"

    max_tokens =
      cond do
        subscription? and source == "codex" -> 128_000
        subscription? -> 64_000
        true -> 32_000
      end

    %{
      "id" => model,
      "name" => info["name"] || model,
      "vendor" => if(subscription?, do: source_vendor(source)),
      "efforts" => info["efforts"] || [],
      "max_tokens" => positive(info["max_tokens"]) || max_tokens,
      "context_tokens" =>
        positive(info["context_tokens"]) || if(subscription?, do: 200_000, else: 0),
      "images" => info["images"] == true,
      "custom_only" => not subscription?
    }
  end

  def resolve_config(%{"catalog_model" => model, "platform_only" => true} = config, _tenant)
      when is_binary(model) and model != "" do
    # Platform-routed catalog models (`SalixAgent.PlatformModels.routed_record/3`)
    # stay unsealed until `dispatch_catalog/4` selects a platform API key.
    # Keep the primary platform route's preview `model` and `provider` so
    # pre-dispatch metering matches `platform_routes/1`; `open_platform_key/4`
    # overwrites both with the actual serving key at dispatch.
    preview_model =
      if(is_binary(config["model"]) and config["model"] != "", do: config["model"], else: model)

    {:ok,
     config
     |> Map.take(
       ~w(max_tokens context_tokens reasoning reasoning_effort thinking prompt_caching prompt_cache_ttl supports_images provider)
     )
     |> Map.merge(%{
       "model" => preview_model,
       "catalog_model" => model,
       "catalog_tenant" => @platform,
       "base_url" => "catalog://",
       "credential_scope" => "platform",
       "platform" => true,
       "platform_only" => true
     })}
  end

  def resolve_config(%{"catalog_model" => model} = config, tenant) do
    with :ok <- validate_config(config, tenant) do
      # The Profile is chosen per request in dispatch; until then the route only
      # names the model and who may pay for it.
      {:ok,
       config
       |> Map.take(
         ~w(max_tokens context_tokens reasoning reasoning_effort thinking prompt_caching prompt_cache_ttl supports_images credential_scope)
       )
       |> Map.merge(%{
         "model" => model,
         "catalog_model" => model,
         "allow_paid" => config["allow_paid"],
         "profile_id" => config["profile_id"],
         "catalog_tenant" => tenant,
         "base_url" => "catalog://"
       })
       |> then(&if(config["platform"] == true, do: Map.put(&1, "platform", true), else: &1))}
    end
  end

  def resolve_config(config, tenant) do
    with :ok <- validate_config(config, tenant) do
      case config["account_pool"] do
        provider when is_map_key(@providers, provider) ->
          with :ok <- connection(tenant),
               {:ok, route} <- route(provider) do
            # The owning template supplies the tenant. Drop user endpoints and
            # headers: this route must only execute tenant-owned credentials.
            resolved =
              Map.take(
                config,
                ~w(model max_tokens context_tokens reasoning reasoning_effort thinking prompt_caching prompt_cache_ttl supports_images)
              )

            resolved =
              if @providers[provider][:native_compaction] == false,
                do: Map.put(resolved, "native_compaction", false),
                else: resolved

            {:ok, resolved |> Map.merge(route) |> Map.put("account_pool_tenant", tenant)}
          end

        _ ->
          {:ok, Map.delete(config, "account_pool_tenant")}
      end
    end
  end

  # Billing trusts only the resolved route bound to the local worker, not
  # a user-supplied billing flag. A mismatched route receives no credit exemption.
  def owns_route?(opts) when is_map(opts) or is_list(opts) do
    opts = Map.new(opts, fn {key, value} -> {to_string(key), value} end)

    SalixStore.Ids.valid_tenant_id?(opts["account_pool_tenant"]) and
      route_provider(opts) != nil
  end

  def owns_route?(_), do: false

  def agent_uses_pool?(agent_id, tenant) when is_binary(agent_id) and is_binary(tenant) do
    with {:ok, agent} <- SalixAgent.Control.get(agent_id, tenant),
         {:ok, config} <- SalixAgent.AgentModel.resolve_llm(agent) do
      # Only the Tenant's own Profiles serve a catalog choice; it never falls
      # back to platform credentials.
      owns_route?(config) or
        (is_map(config) and is_binary(config["catalog_model"]) and
           config["catalog_tenant"] == tenant)
    else
      _ -> false
    end
  end

  def agent_uses_pool?(_, _), do: false

  def error_message(:authorization_expired),
    do:
      "Authorization expired after 15 minutes. Select Continue and use the new link and callback URL."

  def error_message(:authorization_unavailable),
    do:
      "This authorization attempt expired, was already used, or ended when the service restarted. Select Continue and use the new link."

  def error_message(:not_configured),
    do:
      "Subscription Proxy requires a 32-byte storage key. Configure subscription_proxy.storage_key or SALIX_SUBSCRIPTION_STORAGE_KEY."

  def error_message(:reset_in_progress),
    do:
      "Another reset is pending. Close this dialog and refresh subscriptions to resume that request."

  def error_message(:reset_pending),
    do:
      "The reset result is not confirmed. Retry the same reset to check its result without using another reset credit."

  def error_message(:conflict), do: "This account changed. Refresh the list and try again."

  def error_message(:account_in_use),
    do: "A workload still uses this account. Open account usage and unbind every workload first."

  def error_message(:not_found),
    do: "The account or authorization attempt is no longer available."

  def error_message(:invalid_input),
    do:
      "Invalid credentials or authorization code. Check the input and start authorization again if needed."

  def error_message(:unauthorized),
    do: "The subscription operation was not authorized."

  def error_message(_),
    do:
      "The subscription adapter could not complete the operation. Refresh before retrying a change."
end
