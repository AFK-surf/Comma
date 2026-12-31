defmodule SalixWeb.Connect do
  @moduledoc """
  The `GET /v1/connect` WebSocket upgrade. A station opens this
  socket; the server allocates a connector run, writes the durable record stamped
  with THIS node, and upgrades the connection to
  `SalixWeb.ConnectorSocket`.

  Query parameters:

    * `name`     — human-readable connector/device name (required)
    * `alias`    — tool-facing alias (defaults to `name`)
    * `os`, `arch` — advertised metadata
    * `stillfail_workspace` — the still.fail workspace a still.fail station's
      connect is of; a Group takes one connect of a workspace (409 for a
      second device of it)
    * `scope` — optional Connector-owned current scope (`local_file_read` or
      the existing full empty value), used only for generation-fenced routing
      projection; token scope remains authoritative for socket authorization

  Auth already happened in `SalixWeb.Auth`; a connector credential supplies
  the stable device, connector and group identity. Current connector clients
  also send `X-Salix-Connector-Instance-ID`, which stays stable across socket
  reconnects in one process and changes after process replacement.

  This upgrade owns the request-side admission/CAS boundary and passes the exact committed run
  identity to the socket owner.
  """

  import Plug.Conn
  require Logger
  alias SalixEnv.Registry

  # Bandit's 8,000,000-byte default rejects a valid 8 MiB inline read once the
  # response envelope is included. Keep the larger bound scoped to connectors.
  @max_connector_message_bytes 16 * 1024 * 1024

  @connector_instance_header "x-salix-connector-instance-id"
  # A station that takes stream chunks as binary frames (SalixEnv.Protocol).
  @stream_frames_header "x-salix-connector-stream-frames"

  @spec upgrade(Plug.Conn.t(), String.t()) :: Plug.Conn.t()
  def upgrade(conn, tenant_id) do
    params = conn.query_params

    with {:ok, scope} <- connector_scope(conn, tenant_id, params) do
      do_scoped_upgrade(conn, tenant_id, params, scope)
    else
      {:error, {status, message}} -> json_error(conn, status, message)
    end
  end

  defp do_scoped_upgrade(conn, tenant_id, params, scope) do
    name = scope.name
    group_id = scope.group_id

    cond do
      name == "" ->
        json_error(conn, 400, "name is required")

      group_id == "" ->
        json_error(conn, 400, "group_id is required")

      true ->
        with {:ok, connector_scope} <- connector_reported_scope(params),
             {:ok, scope} <- stillfail_workspace(tenant_id, scope, params) do
          do_upgrade(
            conn,
            tenant_id,
            params,
            name,
            group_id,
            Map.put(scope, :connector_scope, connector_scope)
          )
        else
          {:error, {status, message}} -> json_error(conn, status, message)
          {:error, message} -> json_error(conn, 400, message)
        end
    end
  end

  # A still.fail station names the workspace its connect is of; another device
  # of the Group already of it is refused atomically via the Postgres directory
  # unique constraint, so its usage is not counted twice. Also ensures a row for
  # devices minted before the directory rollout.
  defp stillfail_workspace(
         tenant_id,
         %{meta: %{"device_kind" => "stillfail"} = meta} = scope,
         params
       ) do
    device_id = meta["device_id"]
    require_registered? = meta["product"] == "cft"

    case trimmed(params["stillfail_workspace"]) do
      "" ->
        case SalixEnv.StillfailDevices.ensure_registered(
               tenant_id,
               scope.group_id,
               device_id,
               require_registered: require_registered?
             ) do
          :ok ->
            {:ok, scope}

          {:error, :not_registered} ->
            {:error, {401, "still.fail registration was cancelled or replaced"}}

          {:error, :not_this_group} ->
            {:error, {403, "still.fail device does not belong to this group"}}

          {:error, _reason} ->
            {:error, {503, "still.fail workspace directory unavailable; retry"}}
        end

      workspace ->
        case SalixEnv.StillfailDevices.claim_workspace(
               tenant_id,
               scope.group_id,
               device_id,
               workspace,
               require_registered: require_registered?
             ) do
          {:ok, %{newly_claimed: newly_claimed}} ->
            {:ok,
             scope
             |> Map.put(:meta, Map.put(meta, "stillfail_workspace", workspace))
             |> Map.put(:stillfail_workspace_claim, if(newly_claimed, do: workspace))}

          {:error, :not_registered} ->
            {:error, {401, "still.fail registration was cancelled or replaced"}}

          {:error, {:workspace_held, name}} ->
            {:error,
             {409,
              "this still.fail workspace is connected to this Comma workspace already, as #{name}; disconnect that one in Comma's still.fail plugin first"}}

          {:error, :not_this_group} ->
            {:error, {403, "still.fail device does not belong to this group"}}

          {:error, _reason} ->
            {:error, {503, "still.fail workspace directory unavailable; retry"}}
        end
    end
  end

  defp stillfail_workspace(_tenant_id, scope, _params), do: {:ok, scope}

  defp do_upgrade(conn, tenant_id, params, name, group_id, scope) do
    process_instance_id = connector_process_instance_id(conn)

    meta =
      scope
      |> Map.get(:meta, %{})
      |> Map.merge(%{
        "tenant_id" => tenant_id,
        "group_id" => group_id,
        "name" => name,
        "alias" => scope.alias,
        "os" => params["os"] || "",
        "arch" => params["arch"] || ""
      })
      |> Enum.reject(fn {_k, v} -> is_nil(v) end)
      |> Map.new()

    {product, tenant_name, group_name} = connect_context(tenant_id, meta, scope)

    case register(scope, fn ->
           Registry.connect(
             to_string(node()),
             meta,
             registry_connect_opts(params, scope, process_instance_id)
           )
         end) do
      {:ok, transport_id, record} ->
        conn
        |> upgrade_adapter(
          :websocket,
          {SalixWeb.ConnectorSocket,
           [
             env_id: transport_id,
             connector_run_id: record["connector_run_id"],
             connection_generation: record["connection_generation"],
             tenant_id: tenant_id,
             group_id: group_id,
             product: product,
             tenant_name: tenant_name,
             group_name: group_name,
             owner_user_id: meta["owner_user_id"],
             device_id: meta["device_id"],
             connector_id: meta["connector_id"],
             managed_compute: Map.has_key?(scope, :workload),
             workload_id: get_in(scope, [:workload, :id]),
             workload_generation: get_in(scope, [:workload, :generation]),
             workload_owner: get_in(scope, [:workload, :owner]),
             credential_generation: meta["credential_generation"],
             scope: meta["scope"],
             token_expires_at: Map.get(scope, :token_expires_at),
             token_created_at: Map.get(scope, :token_created_at),
             token_pinned_name: Map.get(scope, :token_pinned_name),
             token_registration_expires_at: Map.get(scope, :token_registration_expires_at),
             token_hash: Map.get(scope, :token_hash),
             credential_meta: meta,
             process_instance_id: record["process_instance_id"],
             binary_streams: get_req_header(conn, @stream_frames_header) == ["binary"]
           ],
           [
             compress: false,
             max_frame_size: @max_connector_message_bytes,
             max_fragmented_message_size: @max_connector_message_bytes
           ]}
        )

      {:error, reason} ->
        if ws = Map.get(scope, :stillfail_workspace_claim) do
          _ =
            SalixEnv.StillfailDevices.release_workspace_claim(
              tenant_id,
              group_id,
              meta["device_id"],
              ws
            )
        end

        if reason in [:unauthorized, :connector_credential_revoked] do
          SalixEnv.ConnectorTokens.reconcile_deleted_device_station(tenant_id, group_id, meta)
        end

        status = registry_error_status(reason)

        if workload = Map.get(scope, :workload) do
          Logger.warning(
            "workload connect rejected stage=connect status=#{status} " <>
              "workload=#{workload.id} generation=#{workload.generation} " <>
              "reason=#{workload_reject_reason(reason)}"
          )
        end

        json_error(
          conn,
          status,
          "could not register connector run: #{inspect(reason)}"
        )
    end
  end

  defp registry_error_status(:unauthorized), do: 403
  defp registry_error_status(:registration_unavailable), do: 503
  defp registry_error_status(:reclaim_conflict), do: 503
  defp registry_error_status(:connector_credential_revoked), do: 403
  defp registry_error_status(:connector_credential_expired), do: 403
  defp registry_error_status({:ambiguous, _reason}), do: 503

  defp registry_error_status({:http, status}) when status in [408, 429, 500, 502, 503, 504],
    do: 503

  defp registry_error_status({:http, status, _body})
       when status in [408, 429, 500, 502, 503, 504],
       do: 503

  defp registry_error_status(_reason), do: 500

  defp json_error(conn, status, message) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(%{"error" => message}))
  end

  defp trimmed(nil), do: ""
  defp trimmed(v), do: String.trim(to_string(v))

  defp connector_scope(%{assigns: %{connector_token: token}}, tenant_id, params) do
    token_group = trimmed(token["group_id"])
    query_group = trimmed(params["group_id"])

    cond do
      query_group != "" ->
        {:error, {400, "group_id is not accepted with station credential auth"}}

      true ->
        with {:ok, group_record} <- validate_connector_token_scope(token, tenant_id, token_group) do
          name = connector_name(token, trimmed(params["name"]))

          alias_name =
            trimmed(params["alias"])
            |> default_to(token["alias"] || name)

          {:ok,
           %{
             group_id: token_group,
             group_name: nonblank(group_record["name"]),
             name: name,
             alias: alias_name,
             token_expires_at: token["expires_at"],
             token_created_at: token["created_at"],
             token_pinned_name: token["pinned_name"],
             token_registration_expires_at: token["registration_expires_at"],
             token_hash: token["token_hash"],
             credential_generation: token["credential_generation"],
             meta:
               (token["meta"] || %{})
               |> Map.put("device_id", token["device_id"])
               |> Map.put("connector_id", token["connector_id"])
               |> Map.put("credential_generation", token["credential_generation"])
               |> put_token_scope(token["scope"])
           }}
        else
          _ -> {:error, {403, "station credential scope is not available"}}
        end
    end
  end

  # Workload owners project their existing Station identity through one path.
  defp connector_scope(%{assigns: %{connector_workload: workload}}, tenant_id, _params),
    do: workload_scope(workload, tenant_id)

  defp connector_scope(_conn, _tenant_id, _params),
    do: {:error, {403, "station credential is required"}}

  # Each owner projects only its exact Workload into the shared Station transport.
  defp workload_scope(workload, tenant_id) do
    with {:ok, %{"tenant_id" => ^tenant_id, "group_id" => group_id} = rec} <-
           SalixStore.ComputeStation.record(workload),
         resource = rec["provider_resource_name"] || rec["provider_ref"],
         env_id when is_binary(env_id) and env_id != "" <- rec["env_id"] do
      name = rec["name"] || "Cloud VM"

      {:ok,
       %{
         group_id: group_id,
         name: name,
         alias: rec["alias"] || "cloud-vm",
         workload: %{
           id: workload.id,
           generation: workload.generation,
           owner: rec["owner"],
           provider: rec["provider"],
           env_id: env_id
         },
         meta: %{
           "device_id" => rec["device_id"],
           "connector_id" => rec["connector_id"],
           "provider" => rec["provider"],
           "provider_resource_name" => resource,
           "profile_key" => get_in(rec, ["provider_spec", "profile_key"]),
           "managed_compute" => true,
           "workload_id" => workload.id,
           "workload_generation" => workload.generation,
           # A station that connects while its VM wakes belongs to that wake.
           "wake_operation_id" => if(rec["status"] == "waking", do: rec["wake_operation_id"])
         }
       }}
    else
      other ->
        Logger.warning(
          "workload connect rejected stage=connect status=403 " <>
            "workload=#{workload.id} generation=#{workload.generation} " <>
            "reason=#{workload_scope_reject_reason(other)}"
        )

        {:error, {403, "this Workload has no device to connect as"}}
    end
  end

  defp workload_reject_reason(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp workload_reject_reason({:http, status}) when is_integer(status), do: "http_#{status}"

  defp workload_reject_reason({:http, status, _body}) when is_integer(status),
    do: "http_#{status}"

  defp workload_reject_reason({:ambiguous, _reason}), do: "ambiguous"
  defp workload_reject_reason(_reason), do: "error"

  defp workload_scope_reject_reason({:error, reason}) when is_atom(reason),
    do: Atom.to_string(reason)

  defp workload_scope_reject_reason({:ok, %{"tenant_id" => _}}), do: "tenant_mismatch"
  defp workload_scope_reject_reason({:ok, _rec}), do: "missing_scope_fields"
  defp workload_scope_reject_reason(nil), do: "missing_env_id"
  defp workload_scope_reject_reason(""), do: "missing_env_id"
  defp workload_scope_reject_reason(_other), do: "unavailable"

  # A name chosen when the credential was minted wins over the dialed one, so a
  # client that dials with a fixed product name still shows as its own device.
  defp connector_name(%{"pinned_name" => true, "name" => name}, _dialed)
       when is_binary(name) and name != "",
       do: name

  defp connector_name(token, dialed),
    do: default_to(dialed, token["name"] || "Group Station")

  # Registration uses the resource owner's lock and exact Workload generation.
  defp register(%{workload: workload}, connect),
    do: SalixStore.ComputeStation.with_connection(workload.id, workload.generation, connect)

  defp register(_scope, connect), do: connect.()

  defp registry_connect_opts(_params, %{workload: workload}, _process_instance_id),
    do: [transport_id: workload.env_id]

  defp registry_connect_opts(_params, scope, ""), do: credential_admission_opts(scope)

  defp registry_connect_opts(_params, scope, process_instance_id),
    do: [process_instance_id: process_instance_id] ++ credential_admission_opts(scope)

  # Threads the credential expiry into the Registry admission so the recheck
  # is enforced by a pre-CAS check plus exact post-CAS compensation:
  # auth-then-pause cannot become a serving owner or retire its predecessor.
  defp credential_admission_opts(scope) do
    []
    |> maybe_put_opt(:token_expires_at, Map.get(scope, :token_expires_at))
    |> maybe_put_opt(:credential_generation, Map.get(scope, :credential_generation))
    |> maybe_put_opt(:registration_token_hash, Map.get(scope, :token_hash))
    |> maybe_put_opt(:connector_scope, Map.get(scope, :connector_scope))
  end

  defp maybe_put_opt(opts, _key, nil), do: opts
  defp maybe_put_opt(opts, key, value), do: Keyword.put(opts, key, value)

  defp connector_process_instance_id(conn) do
    conn
    |> get_req_header(@connector_instance_header)
    |> List.first()
    |> trimmed()
    |> case do
      id when byte_size(id) <= 128 -> id
      _ -> ""
    end
  end

  defp validate_connector_token_scope(_token, tenant_id, group) do
    case Salix.Control.Groups.get(group, tenant_id) do
      {:ok, group_record} -> {:ok, group_record}
      _ -> {:error, :not_found}
    end
  end

  defp connect_context(tenant_id, meta, scope) do
    tenant =
      case Salix.Control.Tenants.get(tenant_id) do
        {:ok, record} when is_map(record) -> record
        _ -> nil
      end

    product =
      nonblank(meta["product"]) ||
        nonblank(tenant && tenant["product"]) ||
        if(nonblank(meta["owner_user_id"]), do: "comma")

    {product, nonblank(tenant && tenant["name"]), nonblank(Map.get(scope, :group_name))}
  end

  defp nonblank(v) when is_binary(v) do
    case String.trim(v) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp nonblank(_), do: nil

  # The credential's capability scope is server-authoritative: it travels from
  # the token record into the durable registry meta, never from anything the
  # connector claims about itself.
  defp put_token_scope(meta, scope) when is_binary(scope) and scope != "",
    do: Map.put(meta, "scope", scope)

  defp put_token_scope(meta, _scope), do: meta

  defp connector_reported_scope(params) do
    case Map.fetch(params, "scope") do
      :error -> {:ok, nil}
      {:ok, scope} when scope in ["", "local_file_read"] -> {:ok, scope}
      {:ok, _invalid} -> {:error, "unsupported station-reported scope"}
    end
  end

  defp default_to("", fallback), do: fallback
  defp default_to(v, _fallback), do: v
end
