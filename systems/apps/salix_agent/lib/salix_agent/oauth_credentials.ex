defmodule SalixAgent.OAuthCredentials do
  @moduledoc """
  Exec `credential_env` resolver — the Salix port of willow's
  `internal/oauth/resolver.go` (`Resolver.ResolveAll`, `maybeRefresh`,
  `ResolveExecCredentials`): turns model-authored credential references
  (`{env_var, provider, alias, value}`) into resolved env values usable at
  exec dispatch time. The model never sees secret values; the resolved map is
  merged into the connector exec env and the `credential_env` field is never
  forwarded.

  Refresh is gated by storage CAS, not an in-process mutex: an expiring
  connection goes through `SalixStore.OAuth.valid_token/3`, whose `If-Match`
  write serializes concurrent refreshers across nodes (willow's
  `UpdateOAuthConnectionTokensCAS` + reload-on-CAS-miss). Willow's 60s
  `refreshLeeway` is preserved through `valid_token`'s `leeway_ms`.

  Error strings follow willow's `ResolveError` verbatim:
  `oauth credential {provider}/{alias} for {env_var}: {reason}`.

  ## Intentional divergences from willow

    * The CAS refresh path is `SalixStore.OAuth.valid_token/3` over the S3
      connection record; a refresh response that carries no/blank
      `access_token` still performs a version-bump write of the unchanged
      record (willow skips the write entirely in that case). Refresh fields
      that are nil/blank (`refresh_token`, `token_type`, empty `scopes`) are
      dropped before the merge so authorization-time values are preserved,
      matching willow's token_type/scopes carry-over.
    * Bindings come from the `SalixAgent.OAuthStore` seam
      (`bindings_for_group/1`), which is already tenant-scoped; willow's
      per-binding "binding is not owned by this tenant" check has no
      equivalent and is dropped.
    * Adapters resolve through the `:oauth_adapters_fn` app-env seam
      (default `SalixStore.OAuth.Adapters.for_provider/1`) and the refresh
      call through `:oauth_refresher_fn` (default `adapter.refresh(app,
      conn)`) — test seams willow covers with injected registry/clock.
    * Willow detects `invalid_grant` by string-matching the refresh error;
      Salix adapters signal `{:error, :reauthorization_required}` directly
      (contract C1). The string match is retained as a fallback for binary
      error reasons. On that failure the connection record's `"status"` is
      flipped to `"reauthorization_required"` through
      `SalixStore.OAuth.mark_reauthorization_required/2`, which skips the
      mark when a concurrent refresher already rotated the refresh token.
    * Willow's lazy tenant-config load is replaced by a lazy
      `OAuthStore.provider_app/2` call — only made when an entry actually
      triggers refresh.
  """

  alias SalixAgent.{OAuthStore, Principal}
  alias SalixStore.OAuth.{EgressPolicy, EgressProxyToken}

  # willow resolver.go: refreshLeeway = 60 * time.Second.
  @refresh_leeway_ms 60_000
  @redacted "[redacted credential]"
  @remote_mcp "remote_mcp"

  @typedoc "One normalized credential reference."
  @type ref :: %{
          env_var: String.t(),
          provider: String.t(),
          alias: String.t(),
          value: String.t()
        }

  @doc """
  Resolve every `credential_env` entry to a `%{env_var => value}` map.

  `entries` is the raw list the model passed (string- or atom-keyed maps with
  `env_var` / `provider` / `alias` / `value`). On any resolution error the
  partial result is discarded and `{:error, message}` is returned for the
  offending entry (willow: ResolveAll discards partial output).

  Options: `:acting_for` — the encoded person a tool call acts for, or nil for
  none; a binding with an `"owner"` then resolves only for that person. Salix's
  own reads (a Lark connect reading as a signed-in member) pass no `:acting_for`
  and label what they read. `:bindings` — the bindings to resolve from, read
  by the caller one by one, in place of listing the Agent's Group; only those
  of that Group count. `:now` — clock in ms (default
  `SystemsClock.system_time/1`).
  """
  @spec resolve(String.t(), term(), keyword()) ::
          {:ok, %{String.t() => String.t()}} | {:error, String.t()}
  def resolve(agent_id, entries, opts \\ [])

  def resolve(_agent_id, entries, _opts) when not is_list(entries),
    do: {:error, "invalid credential_env: must be an array"}

  # Explicitly empty array is a no-op (willow: stripped before forwarding).
  def resolve(_agent_id, [], _opts), do: {:ok, %{}}

  def resolve(agent_id, entries, opts) do
    with {:ok, resolved} <- resolve_entries(agent_id, entries, opts),
         do: {:ok, Map.new(resolved, fn {env_var, value, _secret} -> {env_var, value} end)}
  end

  defp resolve_entries(_agent_id, entries, _opts) when not is_list(entries),
    do: {:error, "invalid credential_env: must be an array"}

  defp resolve_entries(_agent_id, [], _opts), do: {:ok, []}

  defp resolve_entries(agent_id, entries, opts) do
    with {:ok, refs} <- normalize_entries(entries),
         {:ok, %{tenant: tenant, group_id: group_id}} <- agent_context(agent_id),
         {:ok, bindings} <- group_bindings(group_id, opts[:bindings]),
         {:ok, governance} <- governance(refs, group_id, tenant) do
      opts = opts |> Keyword.put(:group_id, group_id) |> Keyword.put(:governance, governance)

      requested_vars = MapSet.new(refs, & &1.env_var)

      Enum.reduce_while(refs, {:ok, [], []}, fn ref, {:ok, acc, extra_acc} ->
        case resolve_one(ref, tenant, bindings, opts) do
          {:ok, value, secret, extras} ->
            {:cont, {:ok, [{ref.env_var, value, secret} | acc], extras ++ extra_acc}}

          {:ok, value, secret} ->
            {:cont, {:ok, [{ref.env_var, value, secret} | acc], extra_acc}}

          {:error, reason} ->
            {:halt, {:error, resolve_error(ref, reason)}}
        end
      end)
      |> case do
        {:ok, resolved, extras} ->
          extras
          |> Enum.reverse()
          |> Enum.reduce_while({:ok, [], MapSet.new()}, fn {env_var, _val, _sec} = item,
                                                           {:ok, acc, seen_extra} ->
            cond do
              MapSet.member?(requested_vars, env_var) ->
                {:halt,
                 {:error,
                  "oauth credential_env cannot bind #{env_var}: reserved for controlled oauth egress proxy base URL"}}

              MapSet.member?(seen_extra, env_var) ->
                {:cont, {:ok, acc, seen_extra}}

              true ->
                {:cont, {:ok, [item | acc], MapSet.put(seen_extra, env_var)}}
            end
          end)
          |> case do
            {:ok, filtered_extras, _seen} ->
              {:ok, Enum.reverse(resolved) ++ Enum.reverse(filtered_extras)}

            {:error, _} = err ->
              err
          end

        error ->
          error
      end
    end
  end

  @doc """
  `resolve/3` for a tool call that hands the values to a subprocess or a
  request: a personal credential resolves only for its owner.
  """
  @spec resolve_for_call(map(), String.t(), term()) ::
          {:ok, %{String.t() => String.t()}} | {:error, String.t()}
  def resolve_for_call(ctx, agent_id, entries) do
    {person, origin} = acting_context(ctx)
    resolve(agent_id, entries, acting_for: person, acting_origin: origin)
  end

  @doc """
  `resolve_for_call/3` for a command whose output reaches the model: also the
  values `redact/2` takes out of it. A secret's field marked not secret (a
  tenant id, a base URL) stays readable in the output.
  """
  @spec resolve_for_command(map(), String.t(), term()) ::
          {:ok, %{String.t() => String.t()}, [String.t()]} | {:error, String.t()}
  def resolve_for_command(ctx, agent_id, entries) do
    {person, origin} = acting_context(ctx)

    with {:ok, resolved} <-
           resolve_entries(agent_id, entries,
             acting_for: person,
             acting_origin: origin,
             for_command: true
           ) do
      {:ok, Map.new(resolved, fn {env_var, value, _secret} -> {env_var, value} end),
       for({_env_var, value, true} <- resolved, do: value)}
    end
  end

  @doc """
  After a request to `host` that carried `secrets` (the values of the
  `entries` it actually placed in the request) got `status` and `body` back:
  mark each of those credentials whose provider says its own API refused the
  token (`token_refused?/3` of its adapter) as needing reauthorization, so
  `oauth.list_credentials` and Plugins stop showing it as usable. A token
  replaced meanwhile is not marked. Best effort, never raises.
  """
  @spec note_response(
          String.t(),
          term(),
          %{String.t() => String.t()},
          String.t(),
          integer(),
          term()
        ) :: :ok
  def note_response(agent_id, entries, secrets, host, status, body) do
    with true <- map_size(secrets) > 0,
         {:ok, refs} <- normalize_entries(entries),
         {:ok, %{tenant: tenant, group_id: group_id}} <- agent_context(agent_id),
         {:ok, bindings} <- refused_bindings(refs, group_id, tenant) do
      Enum.each(refs, &note_refused(&1, bindings, secrets, host, status, body))
    end

    :ok
  rescue
    _ -> :ok
  end

  # A `privacy` Group's sign-ins are read one by one, by the id their alias
  # gives (`SalixStore.PrivacyCftBindings.sign_in_binding_id/2`): its bindings
  # are never listed.
  defp refused_bindings(refs, group_id, tenant) do
    case SalixAgent.SwarmGovernance.group(group_id, tenant) do
      {:ok, %{"project_kind" => "privacy"}} ->
        bindings =
          for %{provider: provider, alias: alias_name} <- refs,
              provider in ["feishu", "lark"],
              binding_id = SalixStore.PrivacyCftBindings.sign_in_binding_id(provider, alias_name),
              {:ok, binding} <- [OAuthStore.binding(group_id, binding_id)],
              do: binding

        {:ok, bindings}

      {:ok, _group} ->
        group_bindings(group_id, nil)

      {:error, _reason} = error ->
        error
    end
  end

  defp note_refused(ref, bindings, secrets, host, status, body) do
    with token when is_binary(token) <- Map.get(secrets, ref.env_var),
         {:ok, adapter} <- adapter_for(ref.provider),
         true <- refused?(adapter, host, status, body),
         {:ok, binding} <- find_binding(bindings, ref),
         {:ok, conn_id} <- connection_id(binding) do
      _ = SalixStore.OAuth.mark_token_refused(conn_id, token)
    end
  end

  defp refused?(adapter, host, status, body) do
    Code.ensure_loaded?(adapter) and function_exported?(adapter, :token_refused?, 3) and
      adapter.token_refused?(host, status, body) == true
  end

  @doc """
  The person a tool call acts for, encoded as a credential's `"owner"` is, or
  nil: an agent, or a delivery no person authored, is nobody's person.
  """
  @spec acting_for(map()) :: String.t() | nil
  def acting_for(ctx) do
    {person, _origin} = acting_context(ctx)
    person
  end

  @doc """
  The person a tool call acts for (encoded, or nil) paired with the sealed
  origin or Task `source_refs` backing that attribution.
  """
  @spec acting_context(map()) :: {String.t() | nil, map() | nil}
  def acting_context(ctx) do
    origin = SalixStore.ActingPerson.person!(ctx)

    case origin_person(origin) do
      person when is_binary(person) -> {person, origin}
      nil -> task_oauth_requester_context(ctx, origin)
    end
  end

  defp task_oauth_requester_context(ctx, origin) do
    case SystemsRuntime.get_env(:salix_agent, :task_oauth_requester_mod) do
      nil ->
        {nil, origin}

      mod ->
        cond do
          Code.ensure_loaded?(mod) and function_exported?(mod, :oauth_requester_context, 1) ->
            case mod.oauth_requester_context(ctx) do
              {:ok, person, task_origin} when is_binary(person) and person != "" ->
                {person, task_origin}

              _ ->
                {nil, origin}
            end

          Code.ensure_loaded?(mod) and function_exported?(mod, :oauth_requester, 1) ->
            case mod.oauth_requester(ctx) do
              {:ok, person} when is_binary(person) and person != "" -> {person, nil}
              _ -> {nil, origin}
            end

          true ->
            {nil, origin}
        end
    end
  end

  @doc "As `acting_for/1`, for a sealed origin a caller already holds."
  @spec origin_person(map() | nil) :: String.t() | nil
  def origin_person(origin), do: origin |> Principal.from_origin() |> person_ref()

  defp person_ref({:provider_user, _, _} = person), do: Principal.encode!(person)
  defp person_ref({:comma_user, _} = person), do: Principal.encode!(person)
  # A station or a schedule acts for the person it was delegated by.
  defp person_ref({:schedule, _, person}), do: person_ref(person)
  defp person_ref(_), do: nil

  @doc "True when the person `acting_for` (encoded, or nil) may use `binding`."
  @spec usable_by?(map(), String.t() | nil) :: boolean()
  def usable_by?(binding, acting_for) do
    case binding["owner"] do
      owner when owner in [nil, ""] -> true
      owner -> owner == acting_for
    end
  end

  @doc """
  True when the person `acting_for` (encoded, or nil) may use `binding` in
  `group_id`. In addition to `usable_by?/2`, an active sole-owner personal
  Workspace allows human 1:1 external-IM `provider_user` turns (e.g., WeChat or
  Telegram DMs) to resolve the sole owner's `comma_user|<uid>` bindings while
  still refusing `nil` (unattributed/system/proactive), multi-person group
  chats, and foreign `comma_user` principals.
  """
  @spec usable_by?(map(), String.t() | nil, String.t() | nil, keyword()) :: boolean()
  def usable_by?(binding, acting_for, group_id, opts \\ []) do
    usable_by?(binding, acting_for) or
      personal_provider_user_for_owner?(binding, acting_for, group_id, opts[:acting_origin])
  end

  @doc """
  True when `acting_for` is a `provider_user|<connect>|<subject>` whose
  `acting_origin` positively identifies a 1:1 DM (failing closed on `nil` or
  missing `chat_type`) and whose `(connect, subject)` is verified as belonging
  to `owner_uid` in active sole-owner personal Workspace `group_id`.
  """
  @spec personal_owner_provider_user?(
          String.t() | nil,
          String.t() | nil,
          String.t() | nil,
          term()
        ) ::
          boolean()
  def personal_owner_provider_user?(acting_for, group_id, owner_uid, acting_origin)
      when is_binary(acting_for) and acting_for != "" and is_binary(group_id) and
             group_id != "" and is_binary(owner_uid) and owner_uid != "" do
    with {:ok, {:provider_user, connect_id, subject_id}} <- Principal.decode(acting_for),
         true <- Principal.direct_dm_origin?(acting_origin) do
      SalixAgent.PersonalIMSendPort.personal_provider_user_owner?(
        group_id,
        connect_id,
        subject_id,
        owner_uid
      )
    else
      _ -> false
    end
  end

  def personal_owner_provider_user?(_acting_for, _group_id, _owner_uid, _acting_origin),
    do: false

  defp personal_provider_user_for_owner?(binding, acting_for, group_id, acting_origin)
       when is_map(binding) and is_binary(acting_for) and is_binary(group_id) and
              group_id != "" do
    case binding["owner"] do
      owner when is_binary(owner) and owner != "" ->
        case SalixStore.OAuth.LarkSuite.OrgPolicy.personal_sole_owner_user_id(group_id) do
          {:ok, uid} ->
            owner == Principal.encode!({:comma_user, uid}) and
              personal_owner_provider_user?(acting_for, group_id, uid, acting_origin)

          :none ->
            false
        end

      _ ->
        false
    end
  end

  defp personal_provider_user_for_owner?(_binding, _acting_for, _group_id, _acting_origin),
    do: false

  @doc """
  `result` with every credential value in `values` replaced, in each string of
  it. A command can print its environment; what it prints reaches the model and
  the archive.
  """
  @spec redact(term(), [String.t()]) :: term()
  def redact(result, values) do
    case Enum.filter(values, &(is_binary(&1) and &1 != "")) do
      [] -> result
      values -> scrub(result, values)
    end
  end

  defp scrub(text, values) when is_binary(text), do: String.replace(text, values, @redacted)
  defp scrub(list, values) when is_list(list), do: Enum.map(list, &scrub(&1, values))

  defp scrub(%{} = map, values),
    do: Map.new(map, fn {key, value} -> {key, scrub(value, values)} end)

  defp scrub(other, _values), do: other

  # ---- entry normalization (willow ResolveExecCredentials) ----

  defp normalize_entries(entries) do
    entries
    |> Enum.reduce_while({:ok, [], MapSet.new()}, fn entry, {:ok, acc, seen} ->
      with {:ok, ref} <- normalize_entry(entry) do
        if MapSet.member?(seen, ref.env_var) do
          {:halt,
           {:error, "oauth credential_env contains duplicate env_var #{inspect(ref.env_var)}"}}
        else
          {:cont, {:ok, [ref | acc], MapSet.put(seen, ref.env_var)}}
        end
      else
        {:error, _} = err -> {:halt, err}
      end
    end)
    |> case do
      {:ok, refs, _seen} -> {:ok, Enum.reverse(refs)}
      {:error, _} = err -> err
    end
  end

  defp normalize_entry(entry) when is_map(entry) do
    env_var = entry |> field("env_var") |> String.trim()

    if env_var == "" do
      {:error, "oauth credential_env contains empty env_var"}
    else
      {:ok,
       %{
         env_var: env_var,
         provider: entry |> field("provider") |> String.trim() |> String.downcase(),
         alias: entry |> field("alias") |> String.trim(),
         value: entry |> field("value") |> String.trim()
       }}
    end
  end

  defp normalize_entry(_entry),
    do: {:error, "invalid credential_env: entries must be objects"}

  defp field(entry, key),
    do: to_string(Map.get(entry, key, Map.get(entry, String.to_atom(key))) || "")

  # ---- group context ----

  defp agent_context(agent_id) do
    case OAuthStore.agent_oauth_context(agent_id) do
      {:ok, %{tenant: _, group_id: group_id} = ctx} ->
        if String.trim(to_string(group_id)) == "" do
          {:error, "agent has no group; cannot resolve oauth credentials"}
        else
          {:ok, ctx}
        end

      {:error, :oauth_store_not_configured} ->
        {:error, "oauth credentials are not configured for this runtime"}

      {:error, reason} ->
        {:error, "load agent: #{format_reason(reason)}"}
    end
  end

  # A caller that already read the one binding it resolves hands it over: the
  # Group's bindings are then not listed. Only a binding of the Agent's own
  # Group counts.
  defp group_bindings(group_id, bindings) when is_list(bindings),
    do: {:ok, Enum.filter(bindings, &(is_map(&1) and &1["group_id"] == group_id))}

  defp group_bindings(group_id, nil) do
    case OAuthStore.bindings_for_group(group_id) do
      {:ok, bindings} -> {:ok, bindings}
      {:error, reason} -> {:error, "list oauth bindings: #{format_reason(reason)}"}
    end
  end

  # ---- per-entry resolution (willow ResolveAll body) ----

  defp resolve_one(ref, tenant, bindings, opts) do
    with :ok <- require_fields(ref),
         {:ok, binding} <- find_binding(bindings, ref),
         :ok <- check_owner(binding, opts),
         :ok <- check_governance(ref, binding, opts[:governance]),
         :ok <- check_binding_enabled(binding),
         {:ok, conn_id} <- connection_id(binding),
         {:ok, conn} <- load_connection(conn_id),
         :ok <- check_status(conn),
         {:ok, org_policy} <- check_member_org_policy(ref, conn, opts) do
      if member_egress_proxy_required?(ref, conn, org_policy, opts) do
        resolve_member_egress_proxy(ref, tenant, conn_id, conn, opts)
      else
        with {:ok, value} <-
               resolve_conn_value(
                 ref,
                 tenant,
                 conn_id,
                 conn,
                 Keyword.put(opts, :binding, binding)
               ) do
          {:ok, value, secret_value?(ref, conn)}
        end
      end
    end
  end

  defp check_member_org_policy(
         %{provider: provider, alias: alias_name, value: value},
         conn,
         opts
       )
       when provider in ["feishu", "lark"] do
    if alias_name == "#{provider}-member" and value != "client_id" do
      case SalixStore.OAuth.LarkSuite.OrgPolicy.check_member_connection(opts[:group_id], conn) do
        {:ok, org_policy} ->
          {:ok, org_policy}

        {:error, :directory_email_verification_required} ->
          {:error,
           "organization policy requires a directory-email-verified account for #{provider}-member"}

        {:error, :org_policy_unavailable} ->
          {:error,
           "organization member IM policy is currently unavailable; refusing to resolve #{provider}-member credential"}
      end
    else
      {:ok, :not_applicable}
    end
  end

  defp check_member_org_policy(_ref, _conn, _opts), do: {:ok, :not_applicable}

  defp member_egress_proxy_required?(
         %{provider: provider, alias: alias_name, value: value},
         conn,
         org_policy,
         opts
       )
       when provider in ["feishu", "lark"] do
    if opts[:for_command] == true and alias_name == "#{provider}-member" and value != "client_id" do
      case org_policy do
        {:team, %{disabled_personal_im_capabilities: [_ | _]}} ->
          true

        {:team, %{require_directory_email_match: true}} ->
          true

        _other ->
          not SalixStore.OAuth.LarkSuite.OrgPolicy.personal_sole_owner_group?(opts[:group_id]) and
            EgressPolicy.has_member_im_send_scope?(provider, conn)
      end
    else
      false
    end
  end

  defp member_egress_proxy_required?(
         %{provider: "slack", value: value},
         conn,
         _org_policy,
         opts
       ) do
    opts[:for_command] == true and value != "client_id" and
      not SalixStore.OAuth.LarkSuite.OrgPolicy.personal_sole_owner_group?(opts[:group_id]) and
      EgressPolicy.has_member_im_send_scope?("slack", conn)
  end

  defp member_egress_proxy_required?(_ref, _conn, _org_policy, _opts), do: false

  defp resolve_member_egress_proxy(ref, tenant, conn_id, conn, opts) do
    owner = opts[:acting_for]
    base = OAuthStore.public_base_url() |> normalize_public_base_url()

    with {:ok, adapter} <- adapter_for(ref.provider),
         :ok <- validate_value(adapter, ref.value, conn),
         :ok <- require_egress_owner(ref.provider, owner),
         {:ok, base_url} <- require_egress_base_url(ref.provider, base),
         {:ok, proxy_token} <-
           EgressProxyToken.mint(%{
             tenant_id: tenant,
             group_id: opts[:group_id],
             provider: ref.provider,
             alias: ref.alias,
             connection_id: conn_id,
             owner: owner
           }) do
      base_env_var = "#{String.upcase(ref.provider)}_API_BASE_URL"

      proxy_url =
        if ref.provider == "slack",
          do: "#{base_url}/v1/oauth/egress-proxy/slack/api",
          else: "#{base_url}/v1/oauth/egress-proxy/#{ref.provider}"

      {:ok, proxy_token, true, [{base_env_var, proxy_url, false}]}
    else
      {:error, reason} when is_binary(reason) -> {:error, reason}
      {:error, reason} -> {:error, "mint oauth egress proxy token: #{format_reason(reason)}"}
    end
  end

  defp require_egress_owner(_provider, owner) when is_binary(owner) and owner != "", do: :ok

  defp require_egress_owner(provider, _owner) do
    cred_label = if provider == "slack", do: "slack", else: "#{provider}-member"

    {:error,
     "#{cred_label} credential with IM send scopes requires an acting owner for oauth egress proxy"}
  end

  defp require_egress_base_url(_provider, base) when is_binary(base) and base != "",
    do: {:ok, base}

  defp require_egress_base_url(provider, _base) do
    cred_label = if provider == "slack", do: "slack", else: "#{provider}-member"

    {:error,
     "#{cred_label} credential with IM send scopes requires oauth egress proxy (public_base_url is not configured); use im.call_api for reads or personal_im.send_message for owner-confirmed sends"}
  end

  defp normalize_public_base_url(url) when is_binary(url) do
    trimmed = url |> String.trim() |> String.trim_trailing("/")

    case URI.parse(trimmed) do
      %URI{scheme: scheme, host: host}
      when scheme in ["http", "https"] and is_binary(host) and host != "" ->
        trimmed

      _ ->
        nil
    end
  end

  defp normalize_public_base_url(_url), do: nil

  defp resolve_conn_value(ref, tenant, conn_id, conn, opts) do
    if ref.provider == @remote_mcp do
      remote_mcp_value(ref, tenant, conn_id)
    else
      with {:ok, adapter} <- adapter_for(ref.provider),
           do: resolve_value(ref, adapter, tenant, conn_id, conn, opts)
    end
  end

  defp secret_value?(%{provider: "secret", value: value}, conn),
    do: SalixStore.OAuth.Adapters.Secret.secret_value?(conn, value)

  defp secret_value?(_ref, _conn), do: true

  # A remote MCP connection has its own client and endpoints, and its owner
  # refreshes it for the MCP gateway too.
  defp remote_mcp_value(%{value: "access_token"}, tenant, conn_id) do
    case OAuthStore.remote_mcp_token(tenant, conn_id) do
      {:ok, token} -> {:ok, token}
      {:error, reason} -> {:error, "refresh failed: #{format_reason(reason)}"}
    end
  end

  defp remote_mcp_value(%{value: value}, _tenant, _conn_id),
    do: {:error, "remote_mcp: unsupported credential value #{inspect(value)}"}

  # The app's public id: a CLI that takes a token from its environment asks
  # which app the token is for, so it is the app the grant was made with
  # (`connection_app/3`), the same one its refresh uses.
  defp resolve_value(%{value: "client_id"} = ref, _adapter, tenant, _conn_id, conn, _opts) do
    with {:ok, %{"client_id" => client_id}} <- connection_app(tenant, ref.provider, conn),
         do: {:ok, client_id}
  end

  defp resolve_value(ref, adapter, tenant, conn_id, conn, opts) do
    with :ok <- validate_value(adapter, ref.value, conn),
         {:ok, conn} <- maybe_refresh(adapter, tenant, ref.provider, conn_id, conn, opts) do
      case adapter.resolve_credential_value(conn, ref.value) do
        {:ok, value} -> {:ok, value}
        {:error, reason} -> {:error, format_reason(reason)}
      end
    end
  end

  defp require_fields(%{provider: p, alias: a, value: v}) do
    if p == "" or a == "" or v == "" do
      {:error, "provider, alias, and value are required"}
    else
      :ok
    end
  end

  defp adapter_for(provider) do
    case adapters_fn().(provider) do
      {:ok, adapter} -> {:ok, adapter}
      {:error, _} -> {:error, "oauth provider #{inspect(provider)} is not supported"}
    end
  end

  defp find_binding(bindings, ref) do
    bindings
    |> Enum.find(fn b -> b["provider"] == ref.provider and b["alias"] == ref.alias end)
    |> case do
      nil -> {:error, "is not bound to this agent group"}
      binding -> {:ok, binding}
    end
  end

  defp check_owner(binding, opts) do
    if not Keyword.has_key?(opts, :acting_for) or
         usable_by?(binding, opts[:acting_for], opts[:group_id],
           acting_origin: opts[:acting_origin]
         ),
       do: :ok,
       else:
         {:error,
          "belongs to another person; the person this work is for connects their own account with oauth.request_authorization under another alias"}
  end

  # Under the CFT organization's strict Swarm governance
  # (`SalixAgent.SwarmGovernance`) a Feishu or Lark account of the Group is
  # used only while it is a current lead's, for every caller: a person who is
  # no longer the lead loses it at once, with no revocation. The Group is read
  # only when a Feishu or Lark credential is asked for.
  defp governance(refs, group_id, tenant) do
    if Enum.any?(refs, &SalixAgent.SwarmGovernance.governed_provider?(&1.provider)) do
      case SalixAgent.SwarmGovernance.group(group_id, tenant) do
        {:ok, group} ->
          {:ok, if(SalixAgent.SwarmGovernance.strict?(group), do: group)}

        {:error, reason} ->
          {:error, "read who may use accounts here: #{format_reason(reason)}"}
      end
    else
      {:ok, nil}
    end
  end

  defp check_governance(ref, binding, group) do
    case SalixAgent.SwarmGovernance.authorize_credential(
           group,
           binding,
           ref.provider,
           binding
         ) do
      :ok ->
        :ok

      {:error, :provider_mismatch} ->
        {:error, "is bound to another provider"}

      {:error, _not_lead} ->
        {:error,
         "is not the Agent Swarm lead's: in this Agent Swarm only its lead's #{binding["provider"]} account is used, connected by the lead"}
    end
  end

  defp check_binding_enabled(binding) do
    if Map.get(binding, "enabled", true) == false do
      {:error, "is disabled"}
    else
      :ok
    end
  end

  defp connection_id(binding) do
    case String.trim(to_string(binding["connection_id"] || "")) do
      "" -> {:error, "binding has no connection"}
      conn_id -> {:ok, conn_id}
    end
  end

  defp load_connection(conn_id) do
    case SalixStore.OAuth.get(conn_id) do
      {:ok, conn} -> {:ok, conn}
      {:error, reason} -> {:error, "load connection: #{format_reason(reason)}"}
    end
  end

  defp check_status(conn) do
    case conn["status"] do
      "reauthorization_required" -> {:error, "requires reauthorization"}
      "revoked" -> {:error, "is revoked"}
      _ -> :ok
    end
  end

  defp validate_value(adapter, value, conn) do
    case adapter.validate_credential_value(value, conn["scopes"] || []) do
      :ok -> :ok
      {:error, reason} -> {:error, format_reason(reason)}
    end
  end

  # ---- refresh (willow maybeRefresh) ----

  defp maybe_refresh(adapter, tenant, provider, conn_id, conn, opts) do
    now = opts[:now] || SystemsClock.system_time(:millisecond)
    expires_at = conn["expires_at"]

    cond do
      not is_integer(expires_at) or expires_at <= 0 ->
        # No expiry recorded → never refresh (willow: conn.ExpiresAt == nil).
        {:ok, conn}

      now < expires_at - @refresh_leeway_ms ->
        {:ok, conn}

      true ->
        do_refresh(adapter, tenant, provider, conn_id, conn, now, opts)
    end
  end

  defp do_refresh(adapter, tenant, provider, conn_id, conn, now, opts) do
    with {:ok, app} <- connection_app(tenant, provider, conn) do
      refresher = fn record ->
        case refresher_fn().(adapter, app, record) do
          {:ok, tokens} when is_map(tokens) -> {:ok, sanitize_tokens(tokens, record)}
          {:error, _} = err -> err
          other -> {:error, "unexpected refresh result: #{inspect(other)}"}
        end
      end

      # Refresh tokens that expire within the next 60s, matching willow's
      # eager refresh window.
      case SalixStore.OAuth.valid_token(conn_id, refresher,
             now: now,
             leeway_ms: @refresh_leeway_ms
           ) do
        {:ok, _token} ->
          reload_connection(conn_id)

        {:error, :reauthorization_required} ->
          mark_reauthorization_required(conn_id, conn, provider, opts)
          {:error, "refresh failed (reauthorization required)"}

        {:error, reason} ->
          if invalid_grant?(reason) do
            mark_reauthorization_required(conn_id, conn, provider, opts)
            {:error, "refresh failed (reauthorization required): #{format_reason(reason)}"}
          else
            {:error, "refresh failed: #{format_reason(reason)}"}
          end
      end
    end
  end

  # A grant made with a member's own bot app refreshes with that app, not the
  # tenant's provider app.
  defp connection_app(tenant, provider, %{"app_source" => source}) when is_map(source),
    do: OAuthStore.source_app(tenant, provider, source)

  defp connection_app(tenant, provider, _conn), do: refresh_app(tenant, provider)

  defp refresh_app(tenant, provider) do
    case OAuthStore.provider_app(tenant, provider) do
      {:ok, %{"client_id" => cid, "client_secret" => secret} = app}
      when is_binary(cid) and cid != "" and is_binary(secret) and secret != "" ->
        {:ok, app}

      # A provider a Workspace defined can be a public client.
      {:ok, %{"client_id" => cid} = app} when is_binary(cid) and cid != "" ->
        if SalixStore.OAuth.Adapters.custom?(provider),
          do: {:ok, app},
          else: {:error, "provider app for #{provider} is not configured"}

      _ ->
        {:error, "provider app for #{provider} is not configured"}
    end
  end

  defp reload_connection(conn_id) do
    case SalixStore.OAuth.get(conn_id) do
      {:ok, conn} -> {:ok, conn}
      {:error, reason} -> {:error, "reload connection after refresh: #{format_reason(reason)}"}
    end
  end

  # Drop nil/blank refresh fields so Map.merge in the CAS write preserves the
  # authorization-time values (willow: token_type/scopes carry-over, and an
  # unchanged/blank access token leaves the row alone).
  defp sanitize_tokens(tokens, record) do
    access_token = to_string(tokens["access_token"] || "")

    if access_token == "" or access_token == record["access_token"] do
      %{}
    else
      tokens
      |> Enum.reject(fn {_k, v} -> is_nil(v) or v == "" end)
      |> Map.new()
      |> then(fn m -> if m["scopes"] in [nil, []], do: Map.delete(m, "scopes"), else: m end)
    end
  end

  # willow resolver.go isInvalidGrant.
  # The connection's owners hear of it once it can no longer refresh: an agent
  # cannot fix a refused grant, and it stays refused until someone reconnects.
  defp mark_reauthorization_required(conn_id, conn, provider, opts) do
    # A mark skipped because another caller already rotated the token leaves
    # the connection usable: only a stored refusal is news for the owners.
    with :ok <- SalixStore.OAuth.mark_reauthorization_required(conn_id, conn),
         {:ok, %{"status" => "reauthorization_required"}} <- SalixStore.OAuth.get(conn_id) do
      alias_name = get_in(opts, [:binding, "alias"]) || ""

      SalixAgent.Ports.OwnerAlerts.notify(
        opts[:group_id],
        "reauthorization_required",
        provider <> "/" <> alias_name,
        %{"provider" => provider, "alias" => alias_name}
      )
    end

    :ok
  end

  defp invalid_grant?(reason) when is_binary(reason) do
    msg = String.downcase(reason)

    String.contains?(msg, "invalid_grant") or String.contains?(msg, "invalid grant") or
      String.contains?(msg, "expired_token")
  end

  defp invalid_grant?(_), do: false

  # ---- error formatting (willow ResolveError.Error) ----

  defp resolve_error(%{provider: p, alias: a, env_var: env_var}, reason)
       when p != "" and a != "" do
    "oauth credential #{p}/#{a} for #{env_var}: #{reason}"
  end

  defp resolve_error(%{env_var: env_var}, reason),
    do: "oauth credential for #{env_var}: #{reason}"

  defp format_reason(reason) when is_binary(reason), do: reason
  defp format_reason(reason), do: inspect(reason)

  # ---- seams ----

  defp adapters_fn do
    SystemsRuntime.get_env(
      :salix_agent,
      :oauth_adapters_fn,
      &SalixStore.OAuth.Adapters.for_provider/1
    )
  end

  defp refresher_fn do
    SystemsRuntime.get_env(:salix_agent, :oauth_refresher_fn, fn adapter, app, conn ->
      adapter.refresh(app, conn)
    end)
  end
end
