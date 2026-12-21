defmodule Salix.Bindings.MCPCredentials do
  @moduledoc false

  @behaviour SalixMCP.Credentials

  alias Salix.Control.{OAuthApps, OAuthBindings}
  alias SalixStore.OAuth

  @refresh_leeway_ms 60_000

  require Logger

  # X chooses its OAuth account at request time instead of storing a fixed reference.
  # Refresh discovery after account changes so Agents also see the current tool set.
  def oauth_binding_changed(%{"provider" => "x"} = binding) do
    context = SystemsObservability.Context.capture()

    case SystemsRuntime.TaskSupervisor.start_child(SalixWeb.OAuthMCPRefreshSupervisor, fn ->
           SystemsObservability.Context.run(context, fn ->
             refresh_x_bindings(binding["tenant_id"], binding["group_id"], nil)
           end)
         end) do
      {:ok, _pid} -> :ok
      {:error, _reason} -> Logger.warning("X MCP discovery refresh could not start")
    end
  end

  def oauth_binding_changed(_binding), do: :ok

  # Background work reads 64 objects per page and refreshes one binding at a time.
  # The existing supervisor admits at most 16 OAuth discovery workers across providers.
  defp refresh_x_bindings(tenant_id, group_id, cursor) do
    prefix = SalixStore.Keys.ctl_mcp_group_bindings_prefix(tenant_id, group_id)

    case SalixStore.S3.list(prefix, max_keys: 64, continuation_token: cursor) do
      {:ok, %{objects: objects, next: next}} ->
        Enum.each(objects, fn %{key: key} ->
          if String.ends_with?(key, "/state.json") do
            with {:ok, %{"mcp_id" => "mcp1_0000000000000000009"} = binding} <-
                   Salix.Control.Store.get_record(key),
                 true <- binding["enabled"] != false and is_nil(binding["deleted_at"]),
                 false <- get_in(binding, ["config_values", "X_AUTH_MODE"]) == "app_only" do
              SalixMCP.Gateway.refresh_binding(tenant_id, group_id, binding["binding_id"])
            end
          end
        end)

        if next, do: refresh_x_bindings(tenant_id, group_id, next), else: :ok

      {:error, _reason} ->
        Logger.warning("X MCP discovery refresh could not read bindings")
    end
  end

  @impl true
  def resolve(%{
        "mcp_id" => "mcp1_0000000000000000009",
        "config_values" => %{"X_AUTH_MODE" => "app_only"}
      }),
      do: {:ok, %{}}

  def resolve(%{"mcp_id" => "mcp1_0000000000000000009"} = binding) do
    group_id = to_string(binding["group_id"] || "")

    case OAuthBindings.select_provider_record(group_id, "x", "x") do
      {:error, :not_found} ->
        {:ok, %{}}

      {:ok, oauth} ->
        resolve_refs(
          Map.put(binding, "oauth_binding_refs", %{
            "X_BEARER_TOKEN" => %{
              "binding_id" => oauth["binding_id"],
              "provider" => "x",
              "credential" => "access_token",
              "scopes" => ~w(tweet.read users.read)
            }
          })
        )

      {:error, :ambiguous_oauth_accounts} ->
        {:error,
         {:missing_oauth,
          "Multiple X accounts are connected. Give the intended account the alias x."}}

      {:error, _reason} ->
        {:error, {:missing_oauth, "Cannot read the X OAuth connection. Retry the request."}}
    end
  end

  def resolve(%{"oauth_binding_refs" => refs} = mcp_binding) when is_map(refs) do
    resolve_refs(mcp_binding, block_member_im_send: true)
  end

  def resolve(_binding), do: {:ok, %{}}

  @doc """
  Trusted server-side credential resolution for internal Comma/Salix readers
  (Routine member sources, Team Collab document imports) that never expose raw
  tokens to external stdio/remote MCP servers.
  """
  def resolve_internal(%{"oauth_binding_refs" => refs} = binding) when is_map(refs) do
    resolve_refs(binding, block_member_im_send: false)
  end

  def resolve_internal(_binding), do: {:ok, %{}}

  defp resolve_refs(%{"oauth_binding_refs" => refs} = mcp_binding, opts \\ []) do
    group_id = to_string(mcp_binding["group_id"] || "")
    tenant_id = to_string(mcp_binding["tenant_id"] || "")

    refs
    |> Enum.reduce_while({:ok, %{}}, fn {name, ref}, {:ok, acc} ->
      case resolve_ref(tenant_id, group_id, to_string(name), ref, mcp_binding, opts) do
        {:ok, {env_name, value}} -> {:cont, {:ok, Map.put(acc, env_name, value)}}
        {:error, reason} -> {:halt, {:error, {:missing_oauth, reason}}}
      end
    end)
  end

  @impl true
  def resolve_remote_headers(%{"mcp_id" => "mcp1_0000000000000000009"}, _binding),
    do: {:ok, %{}}

  def resolve_remote_headers(_definition, binding) do
    Salix.Control.RemoteMCPOAuth.resolve_headers(binding)
  end

  @impl true
  def redaction_values(_definition, binding) do
    Salix.Control.RemoteMCPOAuth.redaction_values(binding)
  end

  @impl true
  def start_remote_authorization(tenant_id, group_id, binding_id, params) do
    Salix.Control.RemoteMCPOAuth.start_authorization(tenant_id, group_id, binding_id, params)
  end

  @impl true
  def invalidate_remote_oauth_binding(binding, reason) do
    Salix.Control.RemoteMCPOAuth.invalidate_binding_ref(binding, reason)
  end

  @impl true
  def mark_remote_oauth_reauthorization_required(binding, reason) do
    Salix.Control.RemoteMCPOAuth.mark_binding_reauthorization_required(binding, reason)
  end

  # Only when the call carried the refs' tokens: a binding whose own remote
  # OAuth grant resolves sends that instead (`SalixMCP.Config`). A connection
  # with a refresh token is left to its next refresh: a 401 may only mean its
  # access token expired.
  @impl true
  def oauth_refs_refused(%{"oauth_binding_refs" => refs} = mcp_binding) when is_map(refs) do
    case Salix.Control.RemoteMCPOAuth.resolve_headers(mcp_binding) do
      {:ok, headers} when map_size(headers) > 0 -> :ok
      _ -> mark_refs_refused(mcp_binding, refs)
    end
  end

  def oauth_refs_refused(_binding), do: :ok

  defp mark_refs_refused(mcp_binding, refs) do
    group_id = to_string(mcp_binding["group_id"] || "")
    tenant_id = to_string(mcp_binding["tenant_id"] || "")

    Enum.each(refs, fn {name, ref} ->
      with {:ok, normalized} <- normalize_ref(to_string(name), ref),
           {:ok, binding} <- find_binding(group_id, normalized),
           :ok <- ensure_binding_scope(binding, tenant_id, group_id),
           {:ok, conn_id} <- connection_id(binding),
           {:ok, conn} <- load_connection(conn_id),
           {:ok, adapter} <- adapter(nonblank(normalized.provider, binding["provider"])),
           {:ok, token} <- adapter.resolve_credential_value(conn, normalized.credential) do
        _ = OAuth.mark_token_refused(conn_id, token, refreshable: :keep)
      end
    end)

    :ok
  end

  @impl true
  def requester_headers(binding, requester),
    do: Salix.Control.RemoteMCPDeviceSignIn.requester_headers(binding, requester)

  @impl true
  def request_requester_sign_in(binding, requester, waiter),
    do: Salix.Control.RemoteMCPDeviceSignIn.request(binding, requester, waiter)

  @impl true
  def requester_sign_in_rejected(binding, requester),
    do: Salix.Control.RemoteMCPDeviceSignIn.rejected(binding, requester)

  @impl true
  def binding_deleted(binding) do
    if SalixMCP.HostedServices.per_requester?(binding["mcp_id"]),
      do: Salix.Control.RemoteMCPDeviceSignIn.remove_all(binding),
      else: :ok
  end

  defp resolve_ref(tenant_id, group_id, name, ref, mcp_binding, opts) do
    with {:ok, normalized} <- normalize_ref(name, ref),
         {:ok, binding} <- find_binding(group_id, normalized),
         :ok <- ensure_binding_scope(binding, tenant_id, group_id),
         :ok <- ensure_enabled(binding),
         {:ok, conn_id} <- connection_id(binding),
         :ok <-
           ensure_expected_connection(conn_id, Map.get(normalized, :expected_connection_id, "")),
         {:ok, conn} <- load_connection(conn_id),
         :ok <- ensure_connection_status(conn),
         :ok <- ensure_connection_scopes(conn, normalized.scopes),
         # The stored binding's provider decides; a reference that names
         # another one is refused (`SalixAgent.SwarmGovernance`).
         :ok <- ensure_governed_lead(tenant_id, group_id, binding, normalized.provider, conn),
         :ok <- ensure_owner_access(tenant_id, group_id, binding, conn, mcp_binding),
         provider <- nonblank(normalized.provider, binding["provider"]),
         {:ok, adapter} <- adapter(provider),
         :ok <- adapter.validate_credential_value(normalized.credential, conn["scopes"] || []),
         :ok <-
           ensure_mcp_im_send_policy(
             group_id,
             provider,
             binding,
             normalized.credential,
             conn,
             mcp_binding,
             Keyword.get(opts, :block_member_im_send, true)
           ),
         {:ok, conn} <- maybe_refresh(tenant_id, provider, conn_id, conn, adapter),
         {:ok, token} <- adapter.resolve_credential_value(conn, normalized.credential) do
      {:ok, {normalized.env_name, token}}
    end
  end

  defp ensure_mcp_im_send_policy(
         group_id,
         provider,
         binding,
         credential,
         conn,
         _mcp_binding,
         true
       )
       when provider in ["feishu", "lark"] and credential != "client_id" do
    cond do
      binding["alias"] != "#{provider}-member" ->
        :ok

      SalixStore.OAuth.LarkSuite.OrgPolicy.personal_sole_owner_group?(group_id) ->
        :ok

      true ->
        case SalixStore.OAuth.LarkSuite.OrgPolicy.for_group(group_id) do
          {:ok, {:team, policy}} ->
            cond do
              policy.require_directory_email_match == true and
                  conn["verification_method"] != "device_directory_email" ->
                {:error,
                 "organization policy requires a directory-email-verified account for #{provider}-member"}

              policy.disabled_personal_im_capabilities != [] ->
                {:error,
                 "#{provider}-member credential cannot be injected into MCP servers while organization policy disables personal IM capabilities; use web.http_request or personal_im.send_message instead"}

              SalixStore.OAuth.LarkSuite.OrgPolicy.has_member_im_send_scope?(provider, conn) ->
                {:error,
                 "#{provider}-member credential with IM send scopes cannot be injected into MCP servers in a Team Workspace; use web.http_request for reads/docs or personal_im.send_message for sending messages"}

              true ->
                :ok
            end

          {:error, :org_policy_unavailable} ->
            {:error,
             "organization member IM policy is currently unavailable; refusing to inject #{provider}-member credential into MCP server fail-closed"}

          {:ok, _other} ->
            :ok
        end
    end
  end

  defp ensure_mcp_im_send_policy(
         group_id,
         "slack",
         _binding,
         credential,
         conn,
         mcp_binding,
         true
       )
       when credential != "client_id" do
    cond do
      official_slack_mcp_binding?(mcp_binding) ->
        :ok

      SalixStore.OAuth.LarkSuite.OrgPolicy.personal_sole_owner_group?(group_id) ->
        :ok

      true ->
        case SalixStore.OAuth.LarkSuite.OrgPolicy.for_group(group_id) do
          {:ok, {:team, policy}} ->
            cond do
              policy.disabled_personal_im_capabilities != [] ->
                {:error,
                 "slack credential cannot be injected into custom MCP servers while organization policy disables personal IM capabilities; use web.http_request or personal_im.send_message instead"}

              SalixStore.OAuth.LarkSuite.OrgPolicy.has_member_im_send_scope?("slack", conn) ->
                {:error,
                 "slack credential with write scopes cannot be injected into custom MCP servers in a Team Workspace; use personal_im.send_message for sending messages or the built-in official Slack MCP"}

              true ->
                :ok
            end

          {:error, :org_policy_unavailable} ->
            {:error,
             "organization member IM policy is currently unavailable; refusing to inject slack credential into MCP server fail-closed"}

          {:ok, _other} ->
            :ok
        end
    end
  end

  defp ensure_mcp_im_send_policy(
         _group_id,
         _provider,
         _binding,
         _credential,
         _conn,
         _mcp_binding,
         _block?
       ),
       do: :ok

  defp official_slack_mcp_binding?(%{
         "mcp_id" => "mcp1_0000000000000000008",
         "target_ref" => "remote:slack",
         "placement" => "server"
       }),
       do: true

  defp official_slack_mcp_binding?(_binding), do: false

  defp normalize_ref(name, ref) when is_map(ref) do
    ref = stringify(ref)

    {:ok,
     %{
       env_name: string(ref["env_var"] || name),
       provider: provider(ref["provider"]),
       alias: string(ref["alias"]),
       binding_id: string(ref["binding_id"]),
       expected_connection_id: string(ref["expected_connection_id"]),
       scopes: normalize_scopes(ref["scopes"]),
       credential:
         string(
           ref["credential"] || ref["credential_name"] || ref["credentialName"] || "access_token"
         )
     }}
  end

  defp normalize_ref(name, ref) when is_binary(ref) do
    case String.split(ref, ~r/[\/:]/, parts: 2) do
      [provider, alias_name] ->
        {:ok,
         %{
           env_name: name,
           provider: provider(provider),
           alias: string(alias_name),
           binding_id: "",
           scopes: [],
           credential: "access_token"
         }}

      _ ->
        {:error, "OAuth ref #{inspect(name)} must include provider and alias"}
    end
  end

  defp normalize_ref(name, _ref), do: {:error, "OAuth ref #{inspect(name)} must be an object"}

  defp find_binding(group_id, %{binding_id: binding_id}) when binding_id != "" do
    OAuthBindings.get(group_id, binding_id)
  end

  defp find_binding(group_id, %{provider: provider, alias: alias_name}) do
    case Enum.find(OAuthBindings.list_records(group_id), fn binding ->
           binding["provider"] == provider and binding["alias"] == alias_name
         end) do
      nil -> {:error, "OAuth binding #{provider}/#{alias_name} is not connected"}
      binding -> {:ok, binding}
    end
  end

  defp ensure_binding_scope(binding, tenant_id, group_id) do
    cond do
      binding["tenant_id"] != tenant_id ->
        {:error, "OAuth binding does not belong to this tenant"}

      binding["group_id"] != group_id ->
        {:error, "OAuth binding does not belong to this group"}

      true ->
        :ok
    end
  end

  # Under the CFT organization's strict Swarm governance a Feishu or Lark
  # account of the Group is used only while it is a current lead's, as
  # `SalixAgent.OAuthCredentials` rules for every other caller
  # (`SalixAgent.SwarmGovernance.lead_binding?/2`: who owns or connected it).
  defp ensure_governed_lead(tenant_id, group_id, binding, requested_provider, conn) do
    case SalixAgent.SwarmGovernance.authorize_credential(
           fn -> SalixAgent.SwarmGovernance.group(group_id, tenant_id) end,
           binding,
           requested_provider,
           conn
         ) do
      :ok ->
        :ok

      {:error, :provider_mismatch} ->
        {:error,
         "OAuth binding #{binding["provider"]}/#{binding["alias"]} is not a #{requested_provider} binding"}

      {:error, :not_lead} ->
        {:error,
         "OAuth binding is not the Agent Swarm lead's: in this Agent Swarm only its lead's #{binding["provider"]} account is used"}

      {:error, :group_unavailable} ->
        {:error, "Cannot read who may use accounts in this Agent Swarm. Retry the request."}
    end
  end

  # Personal (owned) OAuth credentials cannot be borrowed by an unowned
  # Group-level MCP binding in a shared non-governed Group. They resolve only
  # when:
  #   1. the MCP binding/caller explicitly matches the credential owner
  #      (`owner`, `acting_for`, or device-binding `owner_user_id`),
  #   2. the Group is under strict Swarm governance AND the provider is a
  #      governed provider (`feishu`/`lark`, already verified as current lead
  #      by `ensure_governed_lead/5`), or
  #   3. the Group belongs to a sole-owner Workspace whose sole active member
  #      is that owner.
  defp ensure_owner_access(tenant_id, group_id, binding, conn, mcp_binding) do
    cred_owner = nonblank(conn["owner"], binding["owner"])

    if cred_owner == "" do
      :ok
    else
      cond do
        mcp_owner_matches?(mcp_binding, cred_owner) ->
          :ok

        SalixAgent.SwarmGovernance.governed_provider?(binding["provider"]) and
            strict_governed_group?(group_id, tenant_id) ->
          :ok

        sole_workspace_owner?(group_id, cred_owner) ->
          :ok

        true ->
          {:error,
           "OAuth binding #{binding["provider"]}/#{binding["alias"]} belongs to a personal owner and cannot be used by a shared MCP binding"}
      end
    end
  end

  defp mcp_owner_matches?(mcp_binding, cred_owner) when is_map(mcp_binding) do
    explicit_owner = nonblank(mcp_binding["owner"], mcp_binding["acting_for"])
    owner_user_id = string(mcp_binding["owner_user_id"])

    cond do
      explicit_owner != "" and explicit_owner == cred_owner ->
        true

      owner_user_id != "" and
          (owner_user_id == cred_owner or
             SalixAgent.Principal.encode!({:comma_user, owner_user_id}) == cred_owner) ->
        true

      true ->
        false
    end
  end

  defp mcp_owner_matches?(_mcp_binding, _cred_owner), do: false

  defp strict_governed_group?(group_id, tenant_id) do
    case SalixAgent.SwarmGovernance.group(group_id, tenant_id) do
      {:ok, group} -> SalixAgent.SwarmGovernance.strict?(group)
      _ -> false
    end
  end

  defp sole_workspace_owner?(group_id, cred_owner) do
    workspaces = SystemsRuntime.get_env(:salix_agent, :workspaces_mod, :"Elixir.Comma.Workspaces")

    if Code.ensure_loaded?(workspaces) and function_exported?(workspaces, :sole_owner_user_id, 1) do
      case apply(workspaces, :sole_owner_user_id, [group_id]) do
        {:ok, owner_user_id} when is_binary(owner_user_id) and owner_user_id != "" ->
          SalixAgent.Principal.encode!({:comma_user, owner_user_id}) == cred_owner

        _ ->
          false
      end
    else
      false
    end
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  defp ensure_enabled(binding) do
    if Map.get(binding, "enabled", true) == false do
      {:error, "OAuth binding #{binding["provider"]}/#{binding["alias"]} is disabled"}
    else
      :ok
    end
  end

  defp connection_id(binding) do
    case string(binding["connection_id"]) do
      "" -> {:error, "OAuth binding #{binding["provider"]}/#{binding["alias"]} has no connection"}
      conn_id -> {:ok, conn_id}
    end
  end

  # Member-scoped readers pin the consented connection, not a mutable alias.
  # Reject replacement before token refresh or any provider request.
  defp ensure_expected_connection(_connection_id, ""), do: :ok
  defp ensure_expected_connection(connection_id, connection_id), do: :ok

  defp ensure_expected_connection(_connection_id, _expected),
    do: {:error, "OAuth binding connection changed"}

  defp load_connection(conn_id) do
    case OAuth.get(conn_id) do
      {:ok, conn} -> {:ok, conn}
      {:error, reason} -> {:error, "load OAuth connection: #{format_reason(reason)}"}
    end
  end

  defp ensure_connection_status(conn) do
    case conn["status"] do
      status when status in [nil, "active"] -> :ok
      "reauthorization_required" -> {:error, "OAuth connection requires reauthorization"}
      "revoked" -> {:error, "OAuth connection is revoked"}
      _status -> {:error, "OAuth connection is not active"}
    end
  end

  defp ensure_connection_scopes(conn, required_scopes) do
    granted = MapSet.new(normalize_scopes(conn["scopes"]))
    required = MapSet.new(required_scopes)

    if MapSet.subset?(required, granted) do
      :ok
    else
      {:error, "OAuth connection is missing required scopes"}
    end
  end

  defp adapter(provider) do
    case SalixStore.OAuth.Adapters.for_provider(provider) do
      {:ok, adapter} -> {:ok, adapter}
      {:error, _} -> {:error, "OAuth provider #{inspect(provider)} is not supported"}
    end
  end

  defp maybe_refresh(tenant_id, provider, conn_id, conn, adapter) do
    now = SystemsClock.system_time(:millisecond)

    cond do
      not is_integer(conn["expires_at"]) or conn["expires_at"] <= 0 ->
        {:ok, conn}

      now < conn["expires_at"] - @refresh_leeway_ms ->
        {:ok, conn}

      true ->
        refresh_connection(tenant_id, provider, conn_id, conn, adapter)
    end
  end

  defp refresh_connection(tenant_id, provider, conn_id, conn, adapter) do
    with {:ok, app} <- refresh_app(tenant_id, provider, conn),
         {:ok, _token} <-
           OAuth.valid_token(
             conn_id,
             fn record -> refresh_tokens(adapter, app, record) end,
             leeway_ms: @refresh_leeway_ms
           ),
         {:ok, conn} <- OAuth.get(conn_id) do
      {:ok, conn}
    else
      {:error, :reauthorization_required} ->
        _ = OAuth.mark_reauthorization_required(conn_id, conn)
        {:error, "OAuth connection requires reauthorization"}

      {:error, reason} ->
        {:error, "refresh OAuth connection: #{format_reason(reason)}"}
    end
  end

  # A grant made with a member's own bot app refreshes with that app.
  defp refresh_app(tenant_id, provider, %{"app_source" => source}) when is_map(source),
    do: SalixWeb.OAuthFlow.source_app(tenant_id, provider, source)

  defp refresh_app(tenant_id, provider, _conn), do: OAuthApps.get(tenant_id, provider)

  defp refresh_tokens(adapter, app, record) do
    case adapter.refresh(app, record) do
      {:ok, tokens} when is_map(tokens) -> {:ok, sanitize_tokens(tokens, record)}
      {:error, _} = err -> err
      other -> {:error, "unexpected OAuth refresh result: #{inspect(other)}"}
    end
  end

  defp sanitize_tokens(tokens, record) do
    access_token = to_string(tokens["access_token"] || "")

    if access_token == "" or access_token == record["access_token"] do
      %{}
    else
      tokens
      |> Enum.reject(fn {_key, value} -> is_nil(value) or value == "" end)
      |> Map.new()
      |> then(fn map ->
        if map["scopes"] in [nil, []], do: Map.delete(map, "scopes"), else: map
      end)
    end
  end

  defp provider(value) do
    value |> string() |> String.downcase()
  end

  defp nonblank(value, fallback) do
    case string(value) do
      "" -> string(fallback)
      value -> value
    end
  end

  defp string(nil), do: ""
  defp string(value) when is_binary(value), do: String.trim(value)
  defp string(value), do: value |> to_string() |> String.trim()

  defp stringify(map) when is_map(map),
    do: Map.new(map, fn {key, value} -> {to_string(key), stringify(value)} end)

  defp stringify(list) when is_list(list), do: Enum.map(list, &stringify/1)
  defp stringify(value), do: value

  defp normalize_scopes(scopes) when is_list(scopes) do
    scopes
    |> Enum.map(&string/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp normalize_scopes(_scopes), do: []

  defp format_reason(reason) when is_binary(reason), do: reason
  defp format_reason(reason), do: inspect(reason)
end
