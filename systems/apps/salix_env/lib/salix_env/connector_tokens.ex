defmodule SalixEnv.ConnectorTokens do
  @moduledoc """
  Connector credential public API.

  The credential is carried as a bearer token for `/v1/connect` and recovers
  group-scoped device/connector identity. Group existence and public server URL
  are supplied through ports by the composition host.

  Mint reservation, revoke high-water fencing, exact owner-stop confirmation, and legacy
  predecessor migration are one durable retryable protocol.
  """

  require Logger

  alias SalixEnv.Ports.{GroupDirectory, PublicURL}
  alias SalixEnv.Registry
  alias SalixStore.{Keys, S3}

  @scope_local_file_read "local_file_read"
  @token_hash_regex ~r/\A[0-9a-f]{64}\z/
  @external_hash_registration_ttl_seconds 300
  # A scoped credential exists to serve short-lived attachment reads and must
  # not become a durable bearer capability; its lifetime is bounded even when
  # the caller asks for none.
  @scoped_token_default_ttl_seconds 2 * 60 * 60
  @scoped_token_max_ttl_seconds 24 * 60 * 60

  @doc "Create a group-scoped connector credential."
  @spec create_group_connector_token(String.t(), String.t(), map()) ::
          {:ok, map()} | {:error, term()}
  def create_group_connector_token(group_id, tenant_id, attrs \\ %{})

  def create_group_connector_token(group_id, tenant_id, attrs) when is_map(attrs),
    do: create_connector_token(group_id, tenant_id, attrs, :user)

  def create_group_connector_token(_group_id, _tenant_id, _attrs),
    do: {:error, {:bad_request, "station attributes must be an object"}}

  @doc "True when `token_hash` is a 64-character lowercase hex SHA-256 digest."
  @spec valid_token_hash?(term()) :: boolean()
  def valid_token_hash?(token_hash) when is_binary(token_hash),
    do: byte_size(token_hash) == 64 and Regex.match?(@token_hash_regex, token_hash)

  def valid_token_hash?(_token_hash), do: false

  @doc """
  Register a client-generated SHA-256 connector token hash without minting or
  returning a plaintext token. The credential must complete its first
  connection within 5 minutes (`admit_registration/1`).
  """
  @spec register_group_connector_token_hash(String.t(), String.t(), String.t(), map()) ::
          {:ok, map()} | {:error, term()}
  def register_group_connector_token_hash(group_id, tenant_id, token_hash, attrs \\ %{})

  def register_group_connector_token_hash(group_id, tenant_id, token_hash, attrs)
      when is_binary(token_hash) and is_map(attrs) do
    if valid_token_hash?(token_hash) do
      forced_attrs =
        Map.put(attrs, "registration_expires_in_seconds", @external_hash_registration_ttl_seconds)

      create_connector_token(
        group_id,
        tenant_id,
        forced_attrs,
        :user,
        {:external_hash, token_hash}
      )
    else
      {:error, :invalid_token_hash}
    end
  end

  def register_group_connector_token_hash(_group_id, _tenant_id, _token_hash, _attrs),
    do: {:error, :invalid_token_hash}

  @doc "Issue a credential for the existing Group Compute device. The caller authorizes Group access."
  def create_group_compute_connector_token(group_id, tenant_id) do
    with {:ok, _group} <- GroupDirectory.get_group(group_id, tenant_id),
         {:ok,
          %{"tenant_id" => ^tenant_id, "device_id" => device, "connector_id" => connector} = rec} <-
           SalixStore.Compute.group_workload(group_id) do
      create_connector_token(
        group_id,
        tenant_id,
        %{
          "default_name" => "Cloud Workspace",
          "alias" => "cloud-vm",
          "meta" => %{"kind" => "cloud_vm", "provider" => rec["provider"]}
        },
        {:group_compute, device, connector}
      )
    else
      {:error, _} = error -> error
      _ -> {:error, :group_compute_device_unavailable}
    end
  end

  defp create_connector_token(group_id, tenant_id, attrs, owner, token_mode \\ :mint) do
    with {:ok, _group} <- GroupDirectory.get_group(group_id, tenant_id),
         {:ok, scope} <- connector_token_scope(attrs["scope"]),
         {:ok, expires_at} <- connector_token_expires_at(scope, attrs["expires_in_seconds"]),
         {:ok, registration_expires_at} <-
           connector_token_expires_at(nil, attrs["registration_expires_in_seconds"]),
         {:ok, raw_meta} <- validate_station_enrollment_meta(connector_token_meta(attrs["meta"])),
         {:ok, meta} <- prepare_mint_meta(owner, tenant_id, group_id, raw_meta),
         {:ok, device_id} <-
           credential_device(owner, group_id, tenant_id, meta, attrs["stable_device_id"]) do
      {raw, token_hash} =
        case token_mode do
          :mint ->
            minted = "salix_conn_" <> random_id()
            {minted, token_hash(minted)}

          {:external_hash, external_hash} ->
            {nil, external_hash}
        end

      now = now()

      connector_id =
        case owner do
          {:group_compute, _, connector} -> connector
          :user -> "conn_" <> random_id()
        end

      # A name the minter chose is the device's name; `/v1/connect` keeps it
      # over the name the client dials with. A defaulted one yields to it.
      pinned_name = nonblank(attrs["name"], nil)
      name = pinned_name || nonblank(attrs["default_name"], "Group Station")
      alias_name = nonblank(attrs["alias"], name)

      with {:ok, credential_generation, _device, reservation} <-
             Registry.reserve_connector_credential(
               tenant_id,
               group_id,
               device_id,
               connector_id,
               expires_at,
               Map.merge(meta, %{"name" => name, "alias" => alias_name})
             ) do
        rec =
          %{
            "token_hash" => token_hash,
            "tenant_id" => tenant_id,
            "group_id" => group_id,
            "device_id" => device_id,
            "connector_id" => connector_id,
            "credential_generation" => credential_generation,
            "name" => name,
            "alias" => alias_name,
            "meta" => meta,
            "created_at" => now,
            "expires_at" => expires_at
          }
          |> put_scope(scope)
          |> then(fn rec -> if pinned_name, do: Map.put(rec, "pinned_name", true), else: rec end)
          |> then(fn rec ->
            if registration_expires_at,
              do: Map.put(rec, "registration_expires_at", registration_expires_at),
              else: rec
          end)

        case put_new(Keys.ctl_connector_token(token_hash), rec) do
          {:ok, _} ->
            if owner == :user, do: sweep_devices(rec)

            case token_mode do
              :mint ->
                {:ok, connector_token_response(rec, raw)}

              {:external_hash, _external_hash} ->
                {:ok,
                 %{
                   "device_id" => device_id,
                   "server" => PublicURL.connector_server_url(),
                   "registration_expires_at" => registration_expires_at
                 }}
            end

          {:error, _} = token_error ->
            case Registry.rollback_connector_credential_reservation(
                   tenant_id,
                   group_id,
                   device_id,
                   connector_id,
                   credential_generation,
                   reservation
                 ) do
              :ok -> token_error
              {:error, reason} -> {:error, {:token_persist_failed, token_error, reason}}
            end
        end
      end
    end
  end

  @doc """
  Revoke a group's connector credential presented as its raw token.

  Revocation first CAS-advances the stable device's monotonic credential
  high-water mark. That write is the admission fence and also removes routing
  authority from the exact current run. Socket stopping is a separately
  confirmed cleanup effect: an unavailable owner returns a retryable error and
  the token record remains as the durable operation handle. Only confirmed
  containment permits token deletion.
  """
  @spec revoke_group_connector_token(String.t(), String.t(), String.t()) ::
          :ok | {:error, term()}
  def revoke_group_connector_token(group_id, tenant_id, raw_token)
      when is_binary(raw_token) and raw_token != "" do
    token_hash = token_hash(raw_token)

    case get_record(Keys.ctl_connector_token(token_hash)) do
      {:ok, %{"group_id" => ^group_id, "tenant_id" => ^tenant_id} = record} ->
        revoke_record(record, token_hash)

      {:ok, _foreign} ->
        {:error, :not_found}

      {:error, :not_found} ->
        :ok

      {:error, _} = error ->
        error
    end
  end

  def revoke_group_connector_token(_group_id, _tenant_id, _raw_token),
    do: {:error, {:bad_request, "invalid request body"}}

  @doc "Validate a presented connector credential."
  @spec validate_connector_token(String.t() | nil) ::
          {:ok, String.t(), map()} | {:error, :unauthorized}
  def validate_connector_token(raw_token) when is_binary(raw_token) and raw_token != "" do
    case get_record(Keys.ctl_connector_token(token_hash(raw_token))) do
      {:ok, rec} ->
        if token_expired?(rec) or registration_expired?(rec) do
          {:error, :unauthorized}
        else
          {:ok, rec["tenant_id"], rec}
        end

      {:error, :not_found} ->
        {:error, :unauthorized}

      {:error, _} ->
        {:error, :unauthorized}
    end
  end

  def validate_connector_token(_raw_token), do: {:error, :unauthorized}

  @doc "Commit first registration within its deadline. Reconnect keeps the same credential lifetime."
  def admit_registration(token_hash) when is_binary(token_hash) and token_hash != "",
    do: admit_registration(token_hash, 3)

  def admit_registration(_), do: {:error, :unauthorized}

  defp admit_registration(_token_hash, 0), do: {:error, :registration_unavailable}

  defp admit_registration(token_hash, attempts) do
    key = Keys.ctl_connector_token(token_hash)

    with {:ok, %{body: body, etag: etag}} <- S3.get(key),
         {:ok, record} <- Jason.decode(body),
         true <- not token_expired?(record) and not registration_expired?(record),
         true <- credential_generation_active?(record) do
      if is_integer(record["registration_expires_at"]) and is_nil(record["registered_at"]) do
        registered = Map.put(record, "registered_at", now())

        case S3.put(key, Jason.encode!(registered), if_match: etag) do
          {:ok, _} -> :ok
          {:error, :precondition_failed} -> admit_registration(token_hash, attempts - 1)
          {:error, {:ambiguous, _}} -> admit_registration(token_hash, attempts - 1)
          {:error, _} -> {:error, :registration_unavailable}
        end
      else
        :ok
      end
    else
      _ -> {:error, :unauthorized}
    end
  end

  @doc """
  True while the credential record exists, has not expired, and its exact
  generation remains the stable device's active generation above the durable
  revocation high-water mark. Storage faults fail closed.
  """
  @spec credential_active?(String.t() | nil) :: boolean()
  def credential_active?(token_hash) when is_binary(token_hash) and token_hash != "" do
    case get_record(Keys.ctl_connector_token(token_hash)) do
      {:ok, record} ->
        not token_expired?(record) and not registration_expired?(record) and
          credential_generation_active?(record)

      _ ->
        false
    end
  end

  def credential_active?(_token_hash), do: false

  @doc """
  Authoritative live check for Connector credentials covering:
  1. Station enrollment roster liveness & exact enrollment generation (`enrolled_station_id` / `enrolled_station_at`)
  2. Team Workspace live binding status, `binding_version`, and owner account status
  """
  @spec credential_live_authorized?(map()) :: boolean()
  def credential_live_authorized?(%{"tenant_id" => tenant_id, "group_id" => group_id} = record)
      when is_binary(tenant_id) and is_binary(group_id) do
    meta = if is_map(record["meta"]), do: record["meta"], else: %{}

    station_enrollment_live_authorized?(tenant_id, group_id, meta) and
      team_workspace_live_authorized?(tenant_id, group_id, meta)
  end

  def credential_live_authorized?(_record), do: false

  @doc """
  Server-authoritative classification evaluated once at socket admission and
  credential renewal.

  Returns `true` for:
  1. Post-upgrade enrolled Stations (`enrolled_station_id`),
  2. Team Workspace credentials stamped with `workspace_binding_version`, and
  3. Any credential (including pre-upgrade unversioned or `device_kind` tokens)
     belonging to a Team Workspace group (`kind == "team"`).

  Returns `false` for Personal Workspace Desktop Connectors and non-Station
  Personal credentials so they incur zero Postgres queries for the lifetime of
  the socket.
  """
  def live_authority_gated?(%{"tenant_id" => tenant_id, "group_id" => group_id} = record)
      when is_binary(tenant_id) and is_binary(group_id) do
    meta = if is_map(record["meta"]), do: record["meta"], else: %{}

    station_enrollment_claim(meta) != :none or
      not is_nil(meta["workspace_binding_version"]) or
      team_workspace_group?(tenant_id, group_id)
  end

  def live_authority_gated?(_record), do: false

  defp station_enrollment_claim(meta) when is_map(meta) do
    station_id = trim(meta["enrolled_station_id"])
    enrolled_at = Map.get(meta, "enrolled_station_at")

    cond do
      station_id == "" and is_nil(enrolled_at) ->
        :none

      station_id != "" and is_integer(enrolled_at) and enrolled_at > 0 ->
        {:ok, station_id, enrolled_at}

      true ->
        :invalid
    end
  end

  defp station_enrollment_claim(_meta), do: :none

  defp station_enrollment_live_authorized?(tenant_id, group_id, meta)
       when is_binary(tenant_id) and is_binary(group_id) and is_map(meta) do
    case station_enrollment_claim(meta) do
      :none ->
        true

      :invalid ->
        false

      {:ok, station_id, enrolled_at_us} ->
        try do
          SalixStore.Stations.active_enrollment?(tenant_id, group_id, station_id, enrolled_at_us)
        rescue
          _ -> false
        end
    end
  end

  defp station_enrollment_live_authorized?(_tenant_id, _group_id, _meta), do: true

  defp validate_station_enrollment_meta(meta) when is_map(meta) do
    case station_enrollment_claim(meta) do
      :none ->
        {:ok, meta}

      {:ok, _station_id, _enrolled_at} ->
        {:ok, meta}

      :invalid ->
        if trim(meta["enrolled_station_id"]) != "" do
          {:error,
           {:bad_request, "enrolled_station_id requires positive integer enrolled_station_at"}}
        else
          {:error, {:bad_request, "enrolled_station_at requires enrolled_station_id"}}
        end
    end
  end

  defp team_workspace_group?(tenant_id, group_id) do
    team_ws_mod =
      SystemsRuntime.get_env(:salix_env, :team_workspaces_mod, :"Elixir.Comma.TeamWorkspaces")

    cond do
      Code.ensure_loaded?(team_ws_mod) and
          function_exported?(team_ws_mod, :team_workspace_group_status, 2) ->
        try do
          apply(team_ws_mod, :team_workspace_group_status, [tenant_id, group_id]) != :no
        rescue
          DBConnection.OwnershipError -> false
          _ -> true
        catch
          :exit, _ -> true
        end

      Code.ensure_loaded?(team_ws_mod) and
          function_exported?(team_ws_mod, :team_workspace_group?, 2) ->
        try do
          apply(team_ws_mod, :team_workspace_group?, [tenant_id, group_id]) == true
        rescue
          DBConnection.OwnershipError -> false
          _ -> true
        catch
          :exit, _ -> true
        end

      true ->
        false
    end
  end

  defp prepare_mint_meta(:user, tenant_id, group_id, meta) do
    team_ws_mod =
      SystemsRuntime.get_env(:salix_env, :team_workspaces_mod, :"Elixir.Comma.TeamWorkspaces")

    if Code.ensure_loaded?(team_ws_mod) and
         function_exported?(team_ws_mod, :prepare_connector_mint_meta, 3) do
      try do
        apply(team_ws_mod, :prepare_connector_mint_meta, [tenant_id, group_id, meta])
      rescue
        DBConnection.OwnershipError -> {:ok, meta}
        _ -> {:error, :unavailable}
      catch
        :exit, _ -> {:error, :unavailable}
      end
    else
      {:ok, meta}
    end
  end

  defp prepare_mint_meta(_owner, _tenant_id, _group_id, meta), do: {:ok, meta}

  defp team_workspace_live_authorized?(tenant_id, group_id, meta) do
    team_ws_mod =
      SystemsRuntime.get_env(:salix_env, :team_workspaces_mod, :"Elixir.Comma.TeamWorkspaces")

    cond do
      Code.ensure_loaded?(team_ws_mod) and
          function_exported?(team_ws_mod, :connector_credential_authorized?, 3) ->
        try do
          apply(team_ws_mod, :connector_credential_authorized?, [tenant_id, group_id, meta]) ==
            true
        rescue
          _ -> false
        catch
          :exit, _ -> false
        end

      is_integer(meta["workspace_binding_version"]) ->
        false

      true ->
        true
    end
  end

  defp credential_generation_active?(
         %{
           "tenant_id" => tenant_id,
           "group_id" => group_id,
           "device_id" => device_id,
           "connector_id" => connector_id,
           "credential_generation" => generation
         } = record
       ) do
    case Registry.connector_credential_active?(
           tenant_id,
           group_id,
           device_id,
           connector_id,
           generation
         ) do
      {:ok, true} -> credential_live_authorized?(record)
      {:ok, false} -> false
      {:error, _} -> false
    end
  end

  # Pre-generation scoped records cannot satisfy the exact-generation fence.
  # Existing connectors must remint/reconnect after deployment; allowing the
  # old record would make revocation fail open at both admission and read time.
  defp credential_generation_active?(%{"scope" => @scope_local_file_read}), do: false

  defp credential_generation_active?(
         %{
           "tenant_id" => tenant_id,
           "group_id" => group_id,
           "device_id" => device_id,
           "connector_id" => connector_id
         } = record
       ) do
    case Registry.legacy_connector_credential_active?(
           tenant_id,
           group_id,
           device_id,
           connector_id
         ) do
      {:ok, true} -> credential_live_authorized?(record)
      {:ok, false} -> false
      {:error, _} -> false
    end
  end

  defp credential_generation_active?(_malformed_legacy_record), do: false

  @doc "Revoke a connector credential by its stored hash after verifying its device scope."
  @spec revoke_connector_token(String.t(), String.t(), String.t(), String.t()) ::
          :ok | {:error, :not_found | term()}
  def revoke_connector_token(token_hash, device_id, group_id, tenant_id)
      when is_binary(token_hash) and token_hash != "" do
    case get_record(Keys.ctl_connector_token(token_hash)) do
      {:ok, record} ->
        if Map.take(record, ["device_id", "group_id", "tenant_id"]) == %{
             "device_id" => device_id,
             "group_id" => group_id,
             "tenant_id" => tenant_id
           },
           do: revoke_record(record, token_hash),
           else: {:error, :not_found}

      {:error, :not_found} ->
        :ok

      {:error, _} = error ->
        error
    end
  end

  def revoke_connector_token(_token_hash, _device_id, _group_id, _tenant_id), do: :ok

  @doc """
  Revoke every credential of a stable device record before the device is
  deleted, when the caller does not hold a token hash. Revocations whose owner
  stop is still pending are retried first, then the connected run is revoked so
  its socket is stopped, then the latest reserved generation fences every
  older one. Any unconfirmed stop fails the call, so the device record and its
  pending stop targets stay as the retry handle. Token records are named only
  by their hash, so they stay behind as rows that can no longer connect.
  """
  @spec revoke_device_credentials(map(), keyword()) :: :ok | {:error, term()}
  def revoke_device_credentials(device, opts \\ []) when is_map(device) and is_list(opts) do
    case managed_compute_workload_status(device) do
      :managed_compute ->
        :ok

      {:error, _} = error ->
        error

      :user_connector ->
        do_revoke_device_credentials(device, opts)
    end
  end

  @doc """
  Best-effort Registry cleanup for connector devices provably attributed to
  `station_id` (`meta["enrolled_station_id"] == station_id`) in
  `(tenant_id, group_id)` within `max_enrolled_at_us`.

  Never revokes unattributed independent Desktop Connectors that happened to
  register a relay for `station_id`, and never deletes `StationDeviceLookup`
  rows of existing Registry devices (so delayed cleanup cannot wipe out a
  concurrent re-enrollment's stable `device_id` mapping).

  Authoritative denial for enrolled Stations is guaranteed atomically at
  Postgres commit time via `SalixStore.Stations.active_enrollment?/4`.
  """
  @spec revoke_station_devices(String.t(), String.t(), String.t(), integer() | nil) :: :ok
  def revoke_station_devices(tenant_id, group_id, station_id, max_enrolled_at_us \\ nil)

  def revoke_station_devices(tenant_id, group_id, station_id, max_enrolled_at_us)
      when is_binary(tenant_id) and is_binary(group_id) and is_binary(station_id) do
    tenant_id
    |> SalixStore.StationDeviceLookup.devices_of_station(group_id, station_id)
    |> Enum.each(fn device_id ->
      case Registry.get_device(tenant_id, group_id, device_id) do
        {:ok, %{"meta" => %{"enrolled_station_id" => ^station_id} = meta} = device} ->
          enrolled_at_us = meta["enrolled_station_at"]

          within_fence? =
            is_nil(max_enrolled_at_us) or
              (is_integer(enrolled_at_us) and enrolled_at_us <= max_enrolled_at_us)

          if within_fence? do
            _ = revoke_device_credentials(device)
          end

        {:error, :not_found} ->
          _ = SalixStore.StationDeviceLookup.remove(tenant_id, group_id, device_id)

        _ ->
          :ok
      end
    end)

    :ok
  rescue
    _ -> :ok
  end

  def revoke_station_devices(_, _, _, _), do: :ok

  defp managed_compute_workload_status(device) do
    tenant_id = device["tenant_id"]
    group_id = device["group_id"]
    device_id = device["device_id"]

    managed_candidate? =
      (is_binary(device_id) and String.starts_with?(device_id, "dev-station-")) or
        if(is_map(device["meta"]), do: device["meta"]["managed_compute"]) == true

    if managed_candidate? and nonblank?(tenant_id) and nonblank?(group_id) and
         nonblank?(device_id) do
      case SalixStore.ComputeGroupStation.device_owner(tenant_id, group_id, device_id) do
        {:workload, _record} ->
          :managed_compute

        {:group_default, _record} ->
          :managed_compute

        {:error, :vmm_station_not_authorized} ->
          # Orphaned or revoked `dev-station-*` workload: owned by Compute/AgentVMM,
          # never a user Connector credential (SalixWeb.Connect already rejects it).
          :managed_compute

        {:error, :group_workload_unavailable} ->
          {:error, :group_workload_unavailable}

        :unmanaged ->
          :user_connector
      end
    else
      :user_connector
    end
  end

  defp do_revoke_device_credentials(device, opts) do
    scope = {device["tenant_id"], device["group_id"], device["device_id"]}
    max_binding_version = Keyword.get(opts, :max_binding_version)

    connected_creds =
      if device["status"] == "connected" and
           binding_version_within?(connected_binding_version(device), max_binding_version) do
        if positive?(device["credential_generation"]) do
          [{device["connector_id"], device["credential_generation"]}]
        else
          [{:legacy, device["connector_id"]}]
        end
      else
        []
      end

    offline_legacy_creds =
      if device["status"] != "connected" and
           nonblank?(device["connector_id"]) and
           not positive?(device["credential_generation"]) and
           device["connector_id"] not in List.wrap(device["revoked_legacy_connector_ids"]) and
           binding_version_within?(connected_binding_version(device), max_binding_version) do
        [{:legacy, device["connector_id"]}]
      else
        []
      end

    active_creds =
      if binding_version_within?(device["active_credential_binding_version"], max_binding_version) do
        [{device["active_connector_id"], device["latest_credential_generation"]}]
      else
        []
      end

    (pending_device_credentials(device, max_binding_version) ++
       connected_creds ++ offline_legacy_creds ++ active_creds)
    |> Enum.filter(fn
      {:legacy, connector_id} -> nonblank?(connector_id)
      {:stop_pending_legacy, connector_id, targets} -> nonblank?(connector_id) and targets != []
      {:stop_pending_generation, generation, targets} -> positive?(generation) and targets != []
      {connector_id, generation} -> nonblank?(connector_id) and positive?(generation)
    end)
    |> Enum.uniq()
    |> Enum.reduce(:ok, fn credential, acc ->
      case revoke_device_credential(scope, credential) do
        :ok -> acc
        {:error, _} = error -> if(acc == :ok, do: error, else: acc)
      end
    end)
  end

  defp connected_binding_version(device) do
    cond do
      is_integer(device["connected_credential_binding_version"]) ->
        device["connected_credential_binding_version"]

      positive?(device["credential_generation"]) and
          device["credential_generation"] == device["active_credential_generation"] ->
        device["active_credential_binding_version"]

      true ->
        nil
    end
  end

  defp binding_version_within?(_credential_version, nil), do: true

  defp binding_version_within?(credential_version, max_binding_version)
       when is_integer(max_binding_version) do
    (credential_version || 0) <= max_binding_version
  end

  defp pending_device_credentials(
         %{"pending_connector_revocations" => pending},
         max_binding_version
       )
       when is_map(pending) do
    pending
    |> Enum.sort()
    |> Enum.flat_map(fn
      {"legacy:" <> connector_id, raw_targets} ->
        eligible = eligible_pending_targets(raw_targets, max_binding_version)
        {superseded, revoked} = Enum.split_with(eligible, &(&1["reason"] == "superseded"))

        cond do
          revoked != [] -> [{:legacy, connector_id}]
          superseded != [] -> [{:stop_pending_legacy, connector_id, superseded}]
          true -> []
        end

      {generation, raw_targets} ->
        eligible = eligible_pending_targets(raw_targets, max_binding_version)
        {superseded, revoked} = Enum.split_with(eligible, &(&1["reason"] == "superseded"))

        case Integer.parse(generation) do
          {gen, ""} when gen > 0 ->
            revoked_ops =
              case Enum.find_value(revoked, & &1["connector_id"]) do
                cid when is_binary(cid) and cid != "" -> [{cid, gen}]
                _ -> []
              end

            superseded_ops =
              if superseded != [], do: [{:stop_pending_generation, gen, superseded}], else: []

            revoked_ops ++ superseded_ops

          _ ->
            []
        end
    end)
  end

  defp pending_device_credentials(_device, _max_binding_version), do: []

  defp eligible_pending_targets(raw_targets, max_binding_version) do
    raw_targets
    |> List.wrap()
    |> Enum.filter(fn target ->
      is_map(target) and
        binding_version_within?(target["workspace_binding_version"], max_binding_version)
    end)
  end

  defp revoke_device_credential({tenant_id, group_id, device_id}, {:legacy, connector_id}) do
    with {:ok, _device, stop_targets} <-
           Registry.revoke_legacy_connector_credential(
             tenant_id,
             group_id,
             device_id,
             connector_id
           ),
         :ok <- stop_revoked_owners(stop_targets) do
      Registry.confirm_legacy_connector_revocation(tenant_id, group_id, device_id, connector_id)
    end
  end

  defp revoke_device_credential(
         {tenant_id, group_id, device_id},
         {:stop_pending_legacy, connector_id, targets}
       ) do
    Enum.reduce(targets, :ok, fn target, acc ->
      res =
        with :ok <- stop_revoked_owners([target]) do
          Registry.confirm_legacy_connector_owner_stop(
            tenant_id,
            group_id,
            device_id,
            connector_id,
            target
          )
        end

      case res do
        :ok -> acc
        {:error, _} = err -> if(acc == :ok, do: err, else: acc)
      end
    end)
  end

  defp revoke_device_credential(
         {tenant_id, group_id, device_id},
         {:stop_pending_generation, generation, targets}
       ) do
    Enum.reduce(targets, :ok, fn target, acc ->
      res =
        with :ok <- stop_revoked_owners([target]) do
          Registry.confirm_connector_owner_stop(
            tenant_id,
            group_id,
            device_id,
            generation,
            target
          )
        end

      case res do
        :ok -> acc
        {:error, _} = err -> if(acc == :ok, do: err, else: acc)
      end
    end)
  end

  defp revoke_device_credential({tenant_id, group_id, device_id}, {connector_id, generation}),
    do: revoke_generation(tenant_id, group_id, device_id, connector_id, generation)

  defp nonblank?(value), do: is_binary(value) and value != ""
  defp positive?(value), do: is_integer(value) and value > 0

  @doc """
  Finish one generation-bearing credential's revocation after an operator has
  independently proved the listed `:dead_nodes` terminated. This trusted
  release-RPC operation is not an HTTP endpoint. Absence from cluster discovery
  alone is never death proof. Reachable members must confirm their own stops.

  The exact device/group/tenant scope is checked before any mutation; the
  generation is fenced before clearing any stop target. Failures retain the
  token as the retry handle. Unlike legacy device retirement, this preserves
  the stable device, its successor credential, and other pending generations.
  """
  def recover_connector_token(token_hash, device_id, group_id, tenant_id, opts \\ []) do
    if is_binary(token_hash) and Regex.match?(~r/\A[0-9a-f]{64}\z/, token_hash) do
      recover_scoped_token(
        token_hash,
        device_id,
        group_id,
        tenant_id,
        opts |> Keyword.get(:dead_nodes, []) |> Enum.map(&to_string/1)
      )
    else
      {:error, :invalid_token_hash}
    end
  end

  defp recover_scoped_token(token_hash, device_id, group_id, tenant_id, dead_nodes) do
    key = Keys.ctl_connector_token(token_hash)

    case get_record(key) do
      {:ok,
       %{
         "device_id" => ^device_id,
         "group_id" => ^group_id,
         "tenant_id" => ^tenant_id,
         "connector_id" => connector_id,
         "credential_generation" => generation
       } = record}
      when is_integer(generation) and generation > 0 ->
        with {:ok, _device, targets} <-
               Registry.revoke_connector_credential(
                 tenant_id,
                 group_id,
                 device_id,
                 connector_id,
                 generation
               ),
             :ok <- recover_stop_targets(record, targets, dead_nodes),
             :ok <- revoke_record(record, token_hash) do
          require_token_record_gone(key)
        end

      {:ok, %{"device_id" => ^device_id, "group_id" => ^group_id, "tenant_id" => ^tenant_id}} ->
        {:error, :generation_credential_required}

      {:ok, _foreign} ->
        {:error, :token_scope_mismatch}

      {:error, :not_found} ->
        {:ok, :already_revoked}

      error ->
        error
    end
  end

  defp recover_stop_targets(record, targets, dead_nodes) do
    Enum.reduce_while(targets, :ok, fn target, :ok ->
      owner_node = target["node"]

      result =
        if is_binary(owner_node) and owner_node != "" and
             owner_node in dead_nodes and is_nil(SalixEnv.ClusterNodes.find(owner_node)) do
          :ok
        else
          stop_revoked_owner(target)
        end

      with :ok <- result,
           :ok <-
             Registry.confirm_connector_owner_stop(
               record["tenant_id"],
               record["group_id"],
               record["device_id"],
               record["credential_generation"],
               target
             ) do
        {:cont, :ok}
      else
        error -> {:halt, error}
      end
    end)
  end

  @doc """
  Retire a pre-generation connector credential whose pending owner stops point
  at BEAM nodes that no longer exist, then delete its stable device.

  Revocation fails closed on an owner it cannot reach, and the fail-closed
  guarantee lives on the stable device record (`revoked_legacy_connector_ids`
  plus the pending stop targets); `Registry.legacy_connector_credential_active?/4`
  answers `{:ok, true}` for a device that does not exist. So the device may
  only go once the exact token record is proven deleted, and every step before
  that halts the retirement instead of logging and moving on:

    1. the token record at `token_hash` must exist and be scoped to exactly
       `device_id`/`group_id`/`tenant_id`, and must be pre-generation;
    2. each pending stop target on a node that is not a cluster member is
       confirmed only when the operator lists that node in `:dead_nodes`
       (compare against `kubectl get pod -o wide`); an unlisted one halts.
       Targets on cluster members are left to the revocation itself, which
       asks that node whether the owner is still registered;
    3. the revocation runs and must answer `:ok`;
    4. the token record must now read back as `{:error, :not_found}`;
    5. only then is the stable device deleted.

  Idempotent: once both the token record and the device are gone the call
  answers `{:ok, :already_retired}`.
  """
  @spec retire_legacy_connector(String.t(), String.t(), String.t(), String.t(), keyword()) ::
          :ok | {:ok, :already_retired} | {:error, term()}
  def retire_legacy_connector(token_hash, device_id, group_id, tenant_id, opts \\ [])

  def retire_legacy_connector(token_hash, device_id, group_id, tenant_id, opts)
      when is_binary(token_hash) and byte_size(token_hash) == 64 do
    dead_nodes = opts |> Keyword.get(:dead_nodes, []) |> Enum.map(&to_string/1)
    key = Keys.ctl_connector_token(token_hash)

    case retirement_record(key, device_id, group_id, tenant_id) do
      :already_retired ->
        {:ok, :already_retired}

      {:ok, record} ->
        with :ok <- confirm_attested_dead_owners(record, dead_nodes),
             :ok <- revoke_record(record, token_hash),
             :ok <- require_token_record_gone(key),
             {:ok, _device} <- Registry.delete_device(tenant_id, group_id, device_id) do
          :ok
        end

      other ->
        other
    end
  end

  def retire_legacy_connector(_token_hash, _device_id, _group_id, _tenant_id, _opts),
    do: {:error, :invalid_token_hash}

  defp retirement_record(key, device_id, group_id, tenant_id) do
    case get_record(key) do
      {:ok,
       %{"device_id" => ^device_id, "group_id" => ^group_id, "tenant_id" => ^tenant_id} = record} ->
        if credential_generation_bearing?(record),
          do: {:error, :not_a_legacy_credential},
          else: {:ok, record}

      {:ok, _foreign} ->
        {:error, :token_scope_mismatch}

      {:error, :not_found} ->
        case Registry.get_device(tenant_id, group_id, device_id) do
          {:error, :not_found} -> :already_retired
          {:ok, _device} -> {:error, :token_record_not_found}
          {:error, _} = error -> error
        end

      {:error, _} = error ->
        error
    end
  end

  defp credential_generation_bearing?(%{"credential_generation" => generation})
       when is_integer(generation) and generation > 0,
       do: true

  defp credential_generation_bearing?(_record), do: false

  defp confirm_attested_dead_owners(
         %{
           "tenant_id" => tenant_id,
           "group_id" => group_id,
           "device_id" => device_id,
           "connector_id" => connector_id
         },
         dead_nodes
       )
       when is_binary(connector_id) and connector_id != "" do
    with {:ok, device} <- Registry.get_device(tenant_id, group_id, device_id) do
      device
      |> Registry.pending_legacy_stop_targets(connector_id)
      |> Enum.reduce_while(:ok, fn target, :ok ->
        node_name = target["node"]

        cond do
          not is_binary(node_name) or node_name == "" ->
            {:halt, {:error, {:invalid_owner_target, target}}}

          not is_nil(SalixEnv.ClusterNodes.find(node_name)) ->
            # A cluster member answers for itself during the revocation.
            {:cont, :ok}

          node_name in dead_nodes ->
            case Registry.confirm_legacy_connector_owner_stop(
                   tenant_id,
                   group_id,
                   device_id,
                   connector_id,
                   target
                 ) do
              :ok -> {:cont, :ok}
              {:error, reason} -> {:halt, {:error, {:owner_stop_confirmation_failed, reason}}}
            end

          true ->
            {:halt, {:error, {:owner_node_not_attested_dead, node_name}}}
        end
      end)
    end
  end

  defp confirm_attested_dead_owners(_record, _dead_nodes), do: {:error, :malformed_legacy_record}

  defp require_token_record_gone(key) do
    case get_record(key) do
      {:error, :not_found} -> :ok
      {:ok, _record} -> {:error, :token_record_still_present}
      {:error, _} = error -> error
    end
  end

  # A client that minted a device and revoked its credential before it ever
  # connected (a restart, a refused or failed connection) leaves that device in
  # the workspace's list. Its owner's next mint on the same surface removes
  # them, and removes the group's expired devices; the mint itself never
  # depends on this cleanup.
  defp sweep_devices(%{"meta" => %{"owner_user_id" => owner, "surface" => surface}} = rec)
       when is_binary(owner) and owner != "" and is_binary(surface) and surface != "" do
    case Registry.sweep_devices(
           rec["tenant_id"],
           rec["group_id"],
           owner,
           surface,
           rec["device_id"]
         ) do
      {:ok, %{expired: expired}} ->
        Enum.each(expired, &remove_expired_device/1)

      {:error, reason} ->
        Logger.warning(
          "connector devices not swept: group=#{rec["group_id"]} reason=#{inspect(reason)}"
        )
    end
  end

  defp sweep_devices(_rec), do: :ok

  defp remove_expired_device(device) do
    with {:ok, current} <-
           Registry.get_device(device["tenant_id"], device["group_id"], device["device_id"]),
         true <- Registry.expired_device?(current, SystemsClock.system_time(:millisecond)),
         {:error, reason} <- remove_device(current) do
      Logger.warning(
        "expired device not removed: group=#{device["group_id"]} reason=#{inspect(reason)}"
      )
    end
  end

  @doc """
  Permanently remove one stable device: revoke every credential it holds
  (`revoke_device_credentials/1`), then delete its record and current run.
  Settings device removal, device expiry and the one-time duplicate cleanup
  all take this path. When the device was minted for an enrolled Comma station,
  also removes that exact enrollment generation from `SalixStore.Stations` so
  its presence socket closes (`4004 station_removed`) instead of remaining
  online without a Connector.
  """
  @spec remove_device(map()) :: :ok | {:error, term()}
  def remove_device(device) when is_map(device) do
    with :ok <- revoke_device_credentials(device),
         {:ok, _record} <-
           Registry.delete_device(device["tenant_id"], device["group_id"], device["device_id"]) do
      # A still.fail station's statistics go with its device.
      if get_in(device, ["meta", "device_kind"]) == "stillfail",
        do: SalixStore.StillfailStations.remove(device["device_id"])

      _ =
        remove_enrolled_station_for_device(
          device["tenant_id"],
          device["group_id"],
          device["meta"]
        )

      :ok
    end
  end

  @doc """
  Self-heals an already-orphaned `SalixStore.Stations` row when an enrolled
  station's rejected Connector credential dials Salix after its `Registry`
  device record was already deleted (for example, before device removal also
  removed the station row). Only acts when `Registry.get_device/3` confirms
  `:not_found` and fences on `enrolled_station_at` so a rotated or re-enrolled
  station is never touched.
  """
  @spec reconcile_deleted_device_station(String.t(), String.t(), map()) :: :ok
  def reconcile_deleted_device_station(tenant_id, group_id, meta)
      when is_binary(tenant_id) and is_binary(group_id) and is_map(meta) do
    device_id = trim(meta["device_id"])

    with {:ok, _station_id, _expected_enrolled_at_us} <- enrolled_station_removal_target(meta),
         true <- device_id != "",
         {:error, :not_found} <- Registry.get_device(tenant_id, group_id, device_id) do
      _ = remove_enrolled_station_for_device(tenant_id, group_id, meta)
      :ok
    else
      _ -> :ok
    end
  rescue
    _ -> :ok
  end

  def reconcile_deleted_device_station(_, _, _), do: :ok

  defp remove_enrolled_station_for_device(tenant_id, group_id, meta)
       when is_binary(tenant_id) and is_binary(group_id) and is_map(meta) do
    case enrolled_station_removal_target(meta) do
      {:ok, station_id, expected_enrolled_at_us} ->
        maybe_merge_station_window(station_id)

        case SalixStore.Stations.remove_returning_enrolled_at(
               tenant_id,
               group_id,
               station_id,
               expected_enrolled_at_us
             ) do
          {:ok, removed_enrolled_at_us} ->
            maybe_unregister_cmft_station(station_id, removed_enrolled_at_us)
            SalixStore.Stations.Events.station_removed(station_id)
            maybe_tell_station_window_removed(station_id)
            SalixStore.Stations.Events.roster_changed(group_id)
            {:ok, station_id, removed_enrolled_at_us}

          _ ->
            :noop
        end

      :none ->
        :noop
    end
  rescue
    _ -> :noop
  end

  defp remove_enrolled_station_for_device(_, _, _), do: :noop

  defp enrolled_station_removal_target(meta) when is_map(meta) do
    station_id = trim(meta["enrolled_station_id"])
    enrolled_at = Map.get(meta, "enrolled_station_at")

    if station_id != "" and is_integer(enrolled_at) and enrolled_at > 0 do
      {:ok, station_id, enrolled_at}
    else
      :none
    end
  end

  defp maybe_merge_station_window(station_id) do
    mod = :"Elixir.Comma.Stations.Window"

    if Code.ensure_loaded?(mod) and function_exported?(mod, :station, 1) do
      _ = apply(mod, :station, [station_id])
    end

    :ok
  rescue
    _ -> :ok
  end

  defp maybe_tell_station_window_removed(station_id) do
    mod = :"Elixir.Comma.Stations.Window"

    if Code.ensure_loaded?(mod) and function_exported?(mod, :tell_removed, 1) do
      _ = apply(mod, :tell_removed, [station_id])
    end

    :ok
  rescue
    _ -> :ok
  end

  defp maybe_unregister_cmft_station(station_id, removed_enrolled_at_us)
       when is_integer(removed_enrolled_at_us) and removed_enrolled_at_us > 0 do
    mod = :"Elixir.Comma.Ports.CmftControl"

    if Code.ensure_loaded?(mod) and function_exported?(mod, :unregister_managed_station, 2) do
      _ = apply(mod, :unregister_managed_station, [station_id, removed_enrolled_at_us])
    end

    :ok
  rescue
    _ -> :ok
  end

  defp maybe_unregister_cmft_station(_, _), do: :ok

  @doc """
  One-time cleanup of a group's duplicate devices: remove each offline device
  `Registry.superseded_devices/1` selects. Before removal each device is read
  again and must still be selected. A device that cannot be removed is kept
  and reported in `failed`.
  """
  @spec remove_superseded_devices(String.t(), String.t()) ::
          {:ok, %{removed: [String.t()], failed: [{String.t(), term()}]}} | {:error, term()}
  def remove_superseded_devices(tenant_id, group_id) do
    with {:ok, records} <- Registry.list_by_group(group_id, coding_sandboxes: :exclude) do
      records = Enum.filter(records, &(&1["tenant_id"] == tenant_id))
      selected = records |> Registry.superseded_devices() |> MapSet.new(& &1["device_id"])

      result =
        Enum.reduce(selected, %{removed: [], failed: []}, fn device_id, acc ->
          case remove_superseded_device(records, tenant_id, group_id, device_id) do
            :ok -> %{acc | removed: [device_id | acc.removed]}
            :kept -> acc
            {:error, reason} -> %{acc | failed: [{device_id, reason} | acc.failed]}
          end
        end)

      {:ok, %{removed: Enum.sort(result.removed), failed: Enum.reverse(result.failed)}}
    end
  end

  defp remove_superseded_device(records, tenant_id, group_id, device_id) do
    with {:ok, current} <- Registry.get_device(tenant_id, group_id, device_id) do
      others = Enum.reject(records, &(&1["device_id"] == device_id))

      if Enum.any?(
           Registry.superseded_devices([current | others]),
           &(&1["device_id"] == device_id)
         ),
         do: remove_device(current),
         else: :kept
    else
      {:error, :not_found} -> :kept
      {:error, _} = error -> error
    end
  end

  defp connector_token_meta(meta) when is_map(meta) do
    meta
    |> stringify_keys()
    |> Map.take([
      "credential_origin",
      "device_kind",
      "enrolled_station_at",
      "enrolled_station_id",
      "owner_user_id",
      "provision_request_id",
      "provisioner_id",
      "surface",
      "workspace_binding_version",
      "workspace_id"
    ])
  end

  defp connector_token_meta(_meta), do: %{}

  defp connector_token_scope(nil), do: {:ok, nil}
  defp connector_token_scope(""), do: {:ok, nil}
  defp connector_token_scope(@scope_local_file_read), do: {:ok, @scope_local_file_read}

  defp connector_token_scope(_scope),
    do: {:error, {:bad_request, "unsupported station token scope"}}

  defp put_scope(rec, nil), do: rec
  defp put_scope(rec, scope), do: Map.put(rec, "scope", scope)

  # Device identity is decoupled from credential identity: rotating the
  # credential must not strand routes bound to the stable device. Reuse is
  # granted only when the caller proves continuity — the durable Registry
  # device record for this exact tenant/group exists and is owned by the same
  # user this new credential is minted for.
  defp credential_device({:group_compute, device, _}, _group, _tenant, _meta, _stable),
    do: {:ok, device}

  defp credential_device(:user, group, tenant, meta, stable),
    do: connector_token_device(group, tenant, meta, stable)

  defp connector_token_device(_group_id, _tenant_id, _meta, nil),
    do: {:ok, "dev_" <> random_id()}

  defp connector_token_device(_group_id, _tenant_id, _meta, ""),
    do: {:ok, "dev_" <> random_id()}

  defp connector_token_device(group_id, tenant_id, meta, stable_device_id)
       when is_binary(stable_device_id) do
    requested_owner = trim(meta["owner_user_id"])
    requested_station = trim(meta["enrolled_station_id"])

    if requested_owner == "" and requested_station == "" do
      {:error, {:bad_request, "owner metadata is required to reuse a stable device"}}
    else
      # The permanent refusal is reserved for the two provable cases: the
      # registry has no record of the device, or the record belongs to a
      # different owner (or, for group-enrolled BFT stations with no user owner,
      # a different proven station key). A transient registry failure propagates
      # as retryable so the client keeps its durable identity.
      case Registry.get_device(tenant_id, group_id, stable_device_id) do
        {:ok, device} ->
          device_meta = if is_map(device["meta"]), do: device["meta"], else: %{}

          device_owner = trim(device_meta["owner_user_id"])
          device_station = trim(device_meta["enrolled_station_id"])

          # Keep independent Desktop Connectors (`enrolled_station_id == ""`) and
          # Station enrollment devices (`enrolled_station_id == station_id`)
          # strictly disjoint so neither can inherit the other's revocation scope.
          identity_matches? =
            if requested_owner != "" do
              device_owner == requested_owner and device_station == requested_station
            else
              device_owner == "" and requested_station != "" and
                device_station == requested_station
            end

          if identity_matches?,
            do: {:ok, stable_device_id},
            else: {:error, :stable_device_unavailable}

        {:error, :not_found} ->
          {:error, :stable_device_unavailable}

        {:error, reason} ->
          {:error, {:unavailable, reason}}
      end
    end
  end

  defp connector_token_device(_group_id, _tenant_id, _meta, _stable_device_id),
    do: {:error, {:bad_request, "stable_device_id must be a string"}}

  defp revoke_record(%{"credential_generation" => generation} = record, token_hash)
       when is_integer(generation) and generation > 0 do
    with :ok <-
           revoke_generation(
             record["tenant_id"],
             record["group_id"],
             record["device_id"],
             record["connector_id"],
             generation
           ) do
      delete_token_record(token_hash)
    end
  end

  # Pre-generation scoped sockets already fail closed at Registry admission
  # and read_ref use time. They cannot carry unrestricted authority while the
  # client remints into the generation protocol.
  defp revoke_record(%{"scope" => @scope_local_file_read}, token_hash),
    do: delete_token_record(token_hash)

  # Pre-generation unrestricted connectors need an explicit non-pruned
  # migration fence. Deleting their token alone would leave an already-open
  # socket and a racing admission fully authorized.
  defp revoke_record(
         %{
           "tenant_id" => tenant_id,
           "group_id" => group_id,
           "device_id" => device_id,
           "connector_id" => connector_id
         },
         token_hash
       ) do
    with {:ok, _device, stop_targets} <-
           Registry.revoke_legacy_connector_credential(
             tenant_id,
             group_id,
             device_id,
             connector_id
           ),
         :ok <- stop_revoked_owners(stop_targets),
         :ok <-
           Registry.confirm_legacy_connector_revocation(
             tenant_id,
             group_id,
             device_id,
             connector_id
           ) do
      delete_token_record(token_hash)
    end
  end

  defp revoke_record(_malformed_legacy_record, token_hash), do: delete_token_record(token_hash)

  defp revoke_generation(tenant_id, group_id, device_id, connector_id, generation) do
    with {:ok, _device, stop_target} <-
           Registry.revoke_connector_credential(
             tenant_id,
             group_id,
             device_id,
             connector_id,
             generation
           ),
         :ok <- stop_revoked_owners(stop_target) do
      Registry.confirm_connector_revocation(
        tenant_id,
        group_id,
        device_id,
        connector_id,
        generation
      )
    end
  end

  defp stop_revoked_owners(targets) when is_list(targets) do
    Enum.reduce(targets, :ok, fn target, result ->
      case {result, stop_revoked_owner(target)} do
        {:ok, :ok} -> :ok
        {:ok, {:error, _} = error} -> error
        {{:error, _} = first_error, _later_result} -> first_error
      end
    end)
  end

  defp stop_revoked_owners(nil), do: :ok
  defp stop_revoked_owners(target) when is_map(target), do: stop_revoked_owner(target)

  defp stop_revoked_owner(nil), do: :ok

  defp stop_revoked_owner(%{"node" => node, "transport_id" => transport_id} = target)
       when is_binary(node) and node != "" and is_binary(transport_id) and transport_id != "" do
    case SalixEnv.Bridge.stop_owner_on(node, transport_id) do
      :ok -> :ok
      {:error, reason} -> {:error, {:owner_stop_unconfirmed, unconfirmed_reason(reason, target)}}
    end
  catch
    kind, reason -> {:error, {:owner_stop_unconfirmed, {kind, reason}}}
  end

  defp stop_revoked_owner(_invalid_target),
    do: {:error, {:owner_stop_unconfirmed, :invalid_owner_target}}

  # Name the exact target that blocked confirmation. A pre-generation device
  # accumulates one pending stop target per owner move (`retire_previous/2`
  # keeps the target when the previous node cannot be reached), so after a
  # few Pod rollouts the list can hold owners on nodes that no longer exist.
  # Revocation must still fail closed — a node that left the distribution is
  # indistinguishable from a partitioned one that may still serve its socket —
  # but the operator confirming a dead owner by hand needs to know which one.
  defp unconfirmed_reason(:owner_node_unavailable, target) do
    {:owner_node_unavailable, Map.take(target, ["node", "connector_run_id", "transport_id"])}
  end

  defp unconfirmed_reason(reason, _target), do: reason

  defp delete_token_record(token_hash) do
    case S3.delete(Keys.ctl_connector_token(token_hash)) do
      :ok -> :ok
      {:error, :not_found} -> :ok
      {:error, _} = error -> error
    end
  end

  defp connector_token_response(rec, raw) do
    server = PublicURL.connector_server_url()

    rec
    |> Map.take([
      "token_hash",
      "tenant_id",
      "group_id",
      "device_id",
      "connector_id",
      "credential_generation",
      "name",
      "alias",
      "scope",
      "created_at",
      "registration_expires_at",
      "expires_at"
    ])
    |> Map.merge(%{
      "token" => raw,
      "server" => server,
      "connect_url" => server <> "/v1/connect",
      "env" => %{
        "SALIX_SERVER" => server,
        "SALIX_CONNECTOR_TOKEN" => raw
      }
    })
  end

  defp connector_token_expires_at(nil, nil),
    do: {:ok, nil}

  defp connector_token_expires_at(nil, ""), do: {:ok, nil}

  defp connector_token_expires_at(@scope_local_file_read, empty)
       when empty in [nil, ""],
       do: {:ok, now() + @scoped_token_default_ttl_seconds}

  defp connector_token_expires_at(@scope_local_file_read, seconds)
       when is_integer(seconds) and seconds > 0,
       do: {:ok, now() + min(seconds, @scoped_token_max_ttl_seconds)}

  defp connector_token_expires_at(nil, seconds) when is_integer(seconds) and seconds > 0,
    do: {:ok, now() + seconds}

  defp connector_token_expires_at(_scope, _seconds),
    do: {:error, {:bad_request, "expires_in_seconds must be a positive integer"}}

  defp nonblank(value, fallback) do
    case trim(value) do
      "" -> fallback
      trimmed -> trimmed
    end
  end

  defp token_expired?(%{"expires_at" => expires_at}) when is_integer(expires_at),
    do: now() >= expires_at

  defp token_expired?(_), do: false

  defp registration_expired?(%{"registered_at" => registered_at})
       when is_integer(registered_at),
       do: false

  defp registration_expired?(%{"registration_expires_at" => expires_at})
       when is_integer(expires_at),
       do: now() >= expires_at

  defp registration_expired?(_), do: false

  defp put_new(key, rec), do: put_new(key, rec, 3)

  defp put_new(_key, _rec, 0), do: {:error, {:ambiguous, :token_persist}}

  defp put_new(key, rec, attempts) do
    case S3.put(key, Jason.encode!(rec), if_none_match: "*") do
      {:ok, _} -> {:ok, rec}
      {:error, :precondition_failed} -> settle_token_put(key, rec, attempts)
      {:error, {:ambiguous, _}} -> settle_token_put(key, rec, attempts)
      {:error, _} = err -> err
    end
  end

  # A conditional token PUT may have landed even when its response was lost.
  # Read back exact bytes, then retry the same if-none-match operation when the
  # object is still absent. This also closes the fake/backend late-apply window:
  # a delayed first write makes the retry lose 412, whose readback settles it.
  defp settle_token_put(key, rec, attempts) do
    case get_record(key) do
      {:ok, ^rec} -> {:ok, rec}
      {:ok, _other} -> {:error, :exists}
      {:error, :not_found} -> put_new(key, rec, attempts - 1)
      {:error, _} = error -> error
    end
  end

  defp get_record(key) do
    case S3.get(key) do
      {:ok, %{body: body}} -> Jason.decode(body)
      {:error, _} = err -> err
    end
  end

  defp stringify_keys(map) when is_map(map),
    do: Map.new(map, fn {key, value} -> {to_string(key), value} end)

  defp token_hash(raw), do: :crypto.hash(:sha256, raw) |> Base.encode16(case: :lower)
  defp random_id, do: SystemsRuntime.Proc.random_bytes(16) |> Base.url_encode64(padding: false)
  defp now, do: SystemsClock.system_time(:second)
  defp trim(nil), do: ""
  defp trim(value), do: value |> to_string() |> String.trim()
end
