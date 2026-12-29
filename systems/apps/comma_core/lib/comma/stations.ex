defmodule Comma.Stations do
  @moduledoc """
  The station wire Comma serves (`/v1/comma/stations/*`, provider `comma`):
  enrollment, the presence socket's state, member credentials and the roster
  its clients see (docs/architecture/DOMAIN_CONCEPTS.md, "Station").

  Salix keeps the roster, the credential keys and the revocations
  (`SalixStore.Stations`). A station belongs to a Salix Group. The
  `workspace` id stations and credentials carry is the one Salix keeps for
  the Group (`SalixStore.Stations.Workspaces`); nothing here computes it. Who may do what in a
  Group is the answer of the product that owns it
  (`SalixStore.StationMembers`), so a BridgeForTeams Project's members are
  served as a Comma Workspace's are.

  For one release, servers of the release before still write Comma's own
  station tables: `Comma.Stations.Window` merges what they wrote into Salix
  before each read here, until the move is marked complete.

  Comma's own part is its sessions: a client names a Comma Workspace, the
  Auth Session must be unrestricted and in scope for it, and the Workspace
  gives the Group. Restricted sessions never pass.
  """

  import Ecto.Query

  alias Comma.Accounts.User
  alias Comma.Auth.OneTimeCredentials
  alias Comma.Data.{Workspace, WorkspaceMembership}
  alias Comma.Ports.CmftControl
  alias Comma.Repo
  alias Comma.Stations.{Config, Signature, Window}
  alias SalixStore.StationMembers
  alias SalixStore.Stations, as: Roster
  alias SalixStore.Stations.{Events, Station, Workspaces}

  @enroll_purpose "station_enroll"
  @enroll_ttl_seconds 3600
  @relay_purpose "station_relay"
  @relay_ttl_seconds 60
  @workspace_limit 100

  # ── access ─────────────────────────────────────────────────────────────

  @doc """
  The caller's role in the Group of a Comma Workspace, for a session that may
  act there. Answers the Workspace too: its `salix_tenant_id` and
  `salix_group_id` name the Group.
  """
  def member(user, session, workspace_id) when is_binary(workspace_id) do
    with :ok <- unrestricted(session),
         :ok <- Comma.Workspaces.session_scope(session, workspace_id, nil),
         %Workspace{} = workspace <- Repo.get(Workspace, workspace_id),
         :ok <- Window.workspace(workspace),
         {:ok, role} <-
           StationMembers.role(workspace.salix_tenant_id, workspace.salix_group_id, user["id"]) do
      {:ok, workspace, role}
    else
      {:error, _} = error -> error
      _ -> {:error, :not_found}
    end
  end

  def member(_user, _session, _workspace_id), do: {:error, :not_found}

  defp manager(user, session, workspace_id) do
    with {:ok, workspace, role} <- member(user, session, workspace_id) do
      if manager?(workspace.salix_tenant_id, workspace.salix_group_id, user["id"]),
        do: {:ok, workspace, role},
        else: {:error, :forbidden}
    end
  end

  defp manager?(tenant_id, group_id, user_id),
    do: StationMembers.manager?(tenant_id, group_id, user_id)

  # Who may enroll a station: any member but a read-only one. The station is
  # theirs (`enrolled_by`), with access Full until they change it.
  defp enroller(user, session, workspace_id) do
    with {:ok, workspace, role} <- member(user, session, workspace_id) do
      if Comma.Stations.Members.read_only_role?(role),
        do: {:error, :forbidden},
        else: {:ok, workspace, role}
    end
  end

  defp enroller?(tenant_id, group_id, user_id),
    do: StationMembers.enroller?(tenant_id, group_id, user_id)

  defp unrestricted(%{"restricted" => true}), do: {:error, :forbidden}
  defp unrestricted(%{"id" => id}) when is_binary(id), do: :ok
  defp unrestricted(_session), do: {:error, :forbidden}

  @doc "Protocol version of generation-stamped CMFT station enrollment supported by this node."
  def cmft_generation_protocol_version, do: 1

  defp available do
    if Config.enabled?(), do: :ok, else: {:error, :stations_unavailable}
  end

  # ── enrollment ─────────────────────────────────────────────────────────

  @doc """
  A single-use, one-hour enrollment token and the install command that redeems
  it. `origin` is the public origin stations reach this server at: the
  configured one, else the request's own (`Comma.Stations.Config.origin/1`).
  """
  def create_enrollment(user, session, workspace_id, attrs, origin \\ Config.origin()) do
    with :ok <- available(),
         {:ok, workspace, _role} <- enroller(user, session, workspace_id),
         :ok <- Roster.room_for(workspace.salix_tenant_id, workspace.salix_group_id),
         {:ok, name} <- enrollment_name(attrs["name"]) do
      binding_version = if(workspace.kind == "team", do: workspace.binding_version)

      issue_enrollment(
        workspace.salix_tenant_id,
        workspace.salix_group_id,
        user["id"],
        name,
        origin,
        binding_version
      )
    end
  end

  defp issue_enrollment(_tenant_id, _group_id, _user_id, _name, origin, _binding_version)
       when not is_binary(origin),
       do: {:error, :stations_unavailable}

  defp issue_enrollment(tenant_id, group_id, user_id, name, origin, binding_version) do
    payload =
      %{
        "tenant_id" => tenant_id,
        "group_id" => group_id,
        "user_id" => user_id,
        "name" => name
      }
      |> then(fn p ->
        if is_integer(binding_version),
          do: Map.put(p, "binding_version", binding_version),
          else: p
      end)

    with {:ok, grant} <-
           OneTimeCredentials.issue(
             @enroll_purpose,
             payload,
             @enroll_ttl_seconds,
             user_id
           ) do
      # The Group and enroller lead the token so admission can be checked
      # before the single-use grant is consumed. They carry no authority: the
      # consumed grant must name the same Group and enroller.
      token = Enum.join([tenant_id, group_id, user_id, grant.id, grant.secret], ".")

      {:ok,
       %{
         "token" => token,
         "command" => "curl -fsSL #{origin}/stations/install.sh | sh -s -- #{token}",
         "expires_at" => grant.expires_at
       }}
    end
  end

  defp enrollment_name(nil), do: {:ok, "Station"}
  defp enrollment_name(name), do: clean_name(name)

  @doc """
  A station redeems an enrollment token, proving its key over
  `comma-station-enroll-v1:<origin>:<token>:<station>`. The signature is checked
  before the token is consumed, and so are the Group's station limit and the
  enroller's role, so a refusal does not burn the token.
  Re-enrolling into the same Group keeps the station as it is; into another
  Group moves it. The answer's `connector` is what the station connects to
  Salix with, as the enroller's device of that Group.
  """
  def enroll(input, origin \\ Config.origin())

  def enroll(%{"token" => token, "station" => station, "signature" => signature} = input, origin)
      when is_binary(token) and byte_size(token) <= 400 and is_binary(signature) and
             is_binary(origin) do
    started = SystemsClock.monotonic_time()

    result =
      with :ok <- available(),
           true <- Signature.valid_id?(station) || {:error, :invalid_request},
           true <-
             Signature.verify(
               station,
               signature,
               Signature.enroll_message(origin, token, station)
             ) || {:error, :invalid_signature},
           {:ok, kind, group, user_id, id, secret} <- parse_token(token),
           :ok <- admissible(kind, group, user_id, station),
           {:ok, grant} <- consume_enrollment(kind, group, user_id, id, secret, station),
           {:ok, row, moved_from, {place, connector}} <-
             admit_and_mint_connector(kind, group, grant, station, input["version"]),
           :ok <- maybe_revoke_moved_station_connectors(moved_from, row) do
        with {_tenant_id, left} <- moved_from, do: Events.roster_changed(left)
        Events.roster_changed(row.group_id)
        Events.station_changed(row.id)

        {:ok, Map.put(place, "connector", connector)}
      end

    emit(:station_enroll, result, started)
    result
  end

  def enroll(_input, origin) when not is_binary(origin), do: {:error, :stations_unavailable}
  def enroll(_input, _origin), do: {:error, :invalid_request}

  defp parse_token("cmft." <> _ = token) do
    case String.split(token, ".") do
      ["cmft", tenant_id, group_id, id, secret]
      when tenant_id != "" and group_id != "" and id != "" and secret != "" ->
        {:ok, :cmft, {tenant_id, group_id}, nil, id, secret}

      _ ->
        {:error, :token_expired_or_used}
    end
  end

  defp parse_token(token) do
    case String.split(token, ".") do
      [tenant_id, group_id, user_id, id, secret]
      when tenant_id != "" and group_id != "" and user_id != "" ->
        {:ok, :standard, {tenant_id, group_id}, user_id, id, secret}

      _ ->
        {:error, :token_expired_or_used}
    end
  end

  # Admission as the token's enroller, read without consuming the token.
  defp admissible(:cmft, {tenant_id, group_id}, _user_id, station_id) do
    with :ok <- CmftControl.cmft_registration_ready?(station_id) do
      :ok = Window.station(station_id)
      :ok = Window.group(tenant_id, group_id)
      Roster.room_for(tenant_id, group_id, station_id)
    end
  end

  defp admissible(:standard, {tenant_id, group_id}, user_id, station_id) do
    with :ok <- check_standard_bft_ready(station_id) do
      :ok = Window.station(station_id)
      :ok = Window.group(tenant_id, group_id)

      if enroller?(tenant_id, group_id, user_id),
        do: Roster.room_for(tenant_id, group_id, station_id),
        else: {:error, :token_expired_or_used}
    end
  end

  defp check_standard_bft_ready(station_id) do
    if bft_subsystem_enabled?() do
      CmftControl.standard_unregister_supported?(station_id)
    else
      :ok
    end
  end

  defp consume_enrollment(:cmft, {tenant_id, group_id}, _user_id, id, secret, station_id) do
    with {:ok, grant} <-
           CmftControl.validate_enroll_token_v2(tenant_id, group_id, id, secret, station_id) do
      {:ok,
       Map.put(grant, "_cmft_enroll_token", %{
         tenant_id: tenant_id,
         group_id: group_id,
         token_id: id,
         secret: secret
       })}
    end
  end

  defp consume_enrollment(:standard, {tenant_id, group_id}, user_id, id, secret, _station_id) do
    case OneTimeCredentials.consume(@enroll_purpose, id, secret) do
      {:ok, %{"tenant_id" => ^tenant_id, "group_id" => ^group_id, "user_id" => ^user_id} = grant} ->
        {:ok, grant}

      {:error, :auth_unavailable} ->
        {:error, :stations_unavailable}

      _ ->
        {:error, :token_expired_or_used}
    end
  end

  # The enroller must still be a member who may enroll when the token is redeemed.
  defp admit(:cmft, {tenant_id, group_id}, grant, station_id, version, on_admit) do
    Roster.admit(tenant_id, group_id, station_id, %{
      name: grant["name"],
      version: version,
      enrolled_by: grant["user_id"],
      on_admit: on_admit
    })
  end

  defp admit(:standard, {tenant_id, group_id}, grant, station_id, version, on_admit) do
    if enroller?(tenant_id, group_id, grant["user_id"]) do
      Roster.admit(tenant_id, group_id, station_id, %{
        name: grant["name"],
        version: version,
        enrolled_by: grant["user_id"],
        on_admit: on_admit
      })
    else
      {:error, :token_expired_or_used}
    end
  end

  # If a station moved from another Group, immediately revoke any stale CMFT
  # sandbox binding belonging to its previous Group so the old Swarm can no
  # longer push credentials or authorize MCP for this station.
  defp unregister_cmft_on_standard_admit(%Station{} = row, enroll_xid) do
    enrolled_at_us =
      if match?(%DateTime{}, row.enrolled_at),
        do: DateTime.to_unix(row.enrolled_at, :microsecond)

    opts = if is_binary(enroll_xid), do: [enroll_xid: enroll_xid], else: []

    case CmftControl.unregister_managed_station_with_rollback(row.id, enrolled_at_us, opts) do
      {:ok, snapshot} ->
        {:ok, snapshot}

      :ok ->
        {:ok, nil}

      {:error, :bft_subsystem_unavailable} ->
        if bft_subsystem_enabled?() do
          # Defer BFT rollback until AFTER `Roster.admit/4`'s PostgreSQL
          # transaction rolls back so `pg_xact_status(enroll_xid)` is already
          # `aborted` (`:uncommitted`) when BFT executes the rollback!
          {:error,
           {:cmft_post_tx_rollback, :bft_subsystem_unavailable,
            {:standard_unregister, row.id, enrolled_at_us, opts}}}
        else
          {:ok, nil}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp bft_subsystem_enabled? do
    cond do
      SystemsRuntime.get_env(:comma_core, :cmft_disabled_for_standalone_test, false) == true ->
        false

      CmftControl.bft_present?() ->
        true

      true ->
        :bridge_for_teams in deployed_subsystems()
    end
  end

  defp deployed_subsystems do
    case SystemsRuntime.fetch_env(:comma, :deployed_subsystems) do
      {:ok, list} when is_list(list) ->
        list

      _ ->
        case SystemsRuntime.fetch_env(:comma, :enabled_subsystems) do
          {:ok, enabled} when is_list(enabled) ->
            if Enum.any?(enabled, &(&1 in [:comma_product, :bridge_for_teams])),
              do: enabled,
              else: [:alert_router, :salix, :comma_product, :bridge_for_teams]

          _ ->
            [:alert_router, :salix, :comma_product, :bridge_for_teams]
        end
    end
  end

  defp maybe_revoke_moved_station_connectors({old_tenant_id, old_group_id}, %Station{} = row)
       when is_binary(old_tenant_id) and is_binary(old_group_id) and
              (old_tenant_id != row.tenant_id or old_group_id != row.group_id) do
    max_enrolled_at_us =
      if match?(%DateTime{}, row.enrolled_at),
        do: DateTime.to_unix(row.enrolled_at, :microsecond) - 1

    _ = revoke_station_connectors(old_tenant_id, old_group_id, row.id, max_enrolled_at_us)
    :ok
  end

  defp maybe_revoke_moved_station_connectors(_moved_from, _row), do: :ok

  defp revoke_station_connectors(tenant_id, group_id, station_id, max_enrolled_at_us)
       when is_binary(tenant_id) and is_binary(group_id) and is_binary(station_id) do
    _ =
      SalixEnv.ConnectorTokens.revoke_station_devices(
        tenant_id,
        group_id,
        station_id,
        max_enrolled_at_us
      )

    :ok
  end

  defp revoke_station_connectors(_tenant_id, _group_id, _station_id, _max_enrolled_at_us), do: :ok

  defp register_cmft_station_on_admit(
         :cmft,
         %{"sandbox_id" => sandbox_id} = grant,
         %Station{} = row,
         enroll_xid
       )
       when is_binary(sandbox_id) and sandbox_id != "" do
    enrolled_at_us =
      if match?(%DateTime{}, row.enrolled_at),
        do: DateTime.to_unix(row.enrolled_at, :microsecond)

    opts =
      case Map.get(grant, "_cmft_enroll_token") do
        %{} = tok -> [enroll_token: tok]
        _ -> []
      end

    opts = if is_binary(enroll_xid), do: [{:enroll_xid, enroll_xid} | opts], else: opts

    case CmftControl.register_managed_station_with_rollback(
           sandbox_id,
           row.id,
           enrolled_at_us,
           opts
         ) do
      {:ok, snapshot} ->
        {:ok, snapshot}

      :ok ->
        {:ok, nil}

      {:error, :bft_subsystem_unavailable} ->
        # Defer rollback until AFTER `Roster.admit/4`'s PostgreSQL transaction
        # rolls back so `pg_xact_status(enroll_xid)` is already `aborted`.
        {:error,
         {:cmft_post_tx_rollback, :bft_subsystem_unavailable,
          {:cmft_enroll, sandbox_id, row.id, enrolled_at_us}}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp register_cmft_station_on_admit(_kind, _grant, _row, _enroll_xid), do: {:ok, nil}

  defp admit_and_mint_connector(
         :standard,
         {_tenant_id, group_id} = group,
         grant,
         station_id,
         version
       ) do
    case Comma.Workspaces.get_by_group(group_id) do
      {:ok, %{"kind" => "team", "id" => workspace_id}} ->
        # Team Workspace enrollment tokens are pinned to the workspace's
        # `binding_version` and serialized with suspension under the group's
        # credential lifecycle lock so pre-suspension tokens cannot survive
        # suspend -> reactivate and concurrent mint/suspend cannot race.
        # Connector minting runs inside `Roster.admit/4`'s transaction via
        # `:on_admit` so mint failures roll back cleanly without deleting
        # existing station rows, Task/Stats indexes, or prior group ownership.
        Comma.TeamWorkspaces.with_active_team_connector_lock(
          group_id,
          workspace_id,
          grant["user_id"],
          fn locked_ws ->
            admit_standard_with_connector(
              group,
              grant,
              station_id,
              version,
              locked_ws.binding_version
            )
          end,
          expected_binding_version: grant["binding_version"],
          refuse_reason: :token_expired_or_used
        )

      _non_team ->
        admit_standard_with_connector(group, grant, station_id, version, nil)
    end
  end

  defp admit_and_mint_connector(kind, group, grant, station_id, version) do
    case admit(kind, group, grant, station_id, version, fn row, enroll_xid ->
           with {:ok, place} <- placement(row),
                {:ok, cmft_snapshot} <-
                  register_cmft_station_on_admit(kind, grant, row, enroll_xid) do
             case device_connector(row, grant["user_id"], nil) do
               {:ok, connector} ->
                 {:ok, {place, connector}}

               {:error, reason} ->
                 if kind == :cmft and not is_nil(cmft_snapshot) do
                   {:error, {:cmft_post_tx_rollback, reason, {:snapshot, cmft_snapshot}}}
                 else
                   {:error, reason}
                 end
             end
           end
         end) do
      {:ok, %Station{} = committed_row, _moved_from, _extra} = result when kind == :cmft ->
        sandbox_id = grant["sandbox_id"]

        if is_binary(sandbox_id) and sandbox_id != "" and
             match?(%DateTime{}, committed_row.enrolled_at) do
          _ =
            CmftControl.confirm_managed_station_enrollment(
              sandbox_id,
              committed_row.id,
              DateTime.to_unix(committed_row.enrolled_at, :microsecond)
            )
        end

        result

      {:error, {:cmft_post_tx_rollback, reason, action}} ->
        run_post_tx_cmft_rollback(action)
        {:error, reason}

      other ->
        other
    end
  end

  # Unregister any prior CMFT sandbox binding BEFORE minting/rotating the S3
  # Connector credential so a BFT failure rolls back Postgres cleanly without
  # invalidating an existing device's active S3 token. All BFT rollbacks run
  # AFTER `Roster.admit/4` exits its PostgreSQL transaction so `pg_xact_status`
  # has already transitioned to `aborted` (`:uncommitted`).
  defp admit_standard_with_connector(group, grant, station_id, version, binding_version) do
    case admit(:standard, group, grant, station_id, version, fn row, enroll_xid ->
           with {:ok, place} <- placement(row),
                {:ok, cmft_snapshot} <- unregister_cmft_on_standard_admit(row, enroll_xid) do
             case device_connector(row, grant["user_id"], binding_version) do
               {:ok, connector} ->
                 {:ok, {place, connector}}

               {:error, reason} ->
                 if not is_nil(cmft_snapshot) do
                   enrolled_at_us =
                     if match?(%DateTime{}, row.enrolled_at),
                       do: DateTime.to_unix(row.enrolled_at, :microsecond)

                   opts = if is_binary(enroll_xid), do: [enroll_xid: enroll_xid], else: []

                   {:error,
                    {:cmft_post_tx_rollback, reason,
                     {:standard_unregister, row.id, enrolled_at_us, opts}}}
                 else
                   {:error, reason}
                 end
             end
           end
         end) do
      {:ok, %Station{} = committed_row, _moved_from, _extra} = result ->
        if match?(%DateTime{}, committed_row.enrolled_at) do
          _ =
            CmftControl.confirm_standard_unregister(
              committed_row.id,
              DateTime.to_unix(committed_row.enrolled_at, :microsecond)
            )
        end

        result

      {:error, {:cmft_post_tx_rollback, reason, action}} ->
        run_post_tx_cmft_rollback(action)
        {:error, reason}

      other ->
        other
    end
  end

  defp run_post_tx_cmft_rollback({:snapshot, snapshot}) when not is_nil(snapshot) do
    _ = CmftControl.restore_managed_station(snapshot)
    :ok
  end

  defp run_post_tx_cmft_rollback({:standard_unregister, station_id, enrolled_at_us, opts}) do
    _ = CmftControl.rollback_standard_unregister(station_id, enrolled_at_us, opts)
    :ok
  end

  defp run_post_tx_cmft_rollback({:cmft_enroll, sandbox_id, station_id, enrolled_at_us}) do
    _ = CmftControl.rollback_managed_station_enrollment(sandbox_id, station_id, enrolled_at_us)
    :ok
  end

  defp run_post_tx_cmft_rollback(_), do: :ok

  # A computer has no Comma session to mint short-lived credentials with, so
  # its credential lasts until the device is removed. A station enrolled again
  # stays the device it already is.
  defp device_connector(%Station{} = station, user_id, binding_version) do
    {workspace_id, surface} = device_home(station)

    enrolled_at_us =
      if match?(%DateTime{}, station.enrolled_at),
        do: DateTime.to_unix(station.enrolled_at, :microsecond)

    meta =
      device_meta(user_id, workspace_id, surface)
      |> Map.put("enrolled_station_id", station.id)
      |> then(fn m ->
        if is_integer(enrolled_at_us),
          do: Map.put(m, "enrolled_station_at", enrolled_at_us),
          else: m
      end)
      |> then(fn m ->
        if is_integer(binding_version),
          do: Map.put(m, "workspace_binding_version", binding_version),
          else: m
      end)

    lookup_owner =
      if is_binary(user_id) and user_id != "",
        do: user_id,
        else: StationMembers.group_enroller()

    with {:ok, stable_device_id} <-
           enrolled_station_device_id(
             station.tenant_id,
             station.group_id,
             station.id,
             user_id
           ),
         {:ok, token} <-
           SalixEnv.ConnectorTokens.create_group_connector_token(
             station.group_id,
             station.tenant_id,
             %{
               "name" => station.name,
               "stable_device_id" => stable_device_id,
               "meta" => meta
             }
           ) do
      _ =
        SalixStore.StationDeviceLookup.record(
          station.tenant_id,
          station.group_id,
          token["device_id"],
          station.id,
          lookup_owner
        )

      {:ok,
       %{
         "server" => token["server"],
         "token" => token["token"],
         "name" => token["name"],
         "workspace_id" => workspace_id
       }}
    end
  end

  defp enrolled_station_device_id(tenant_id, group_id, station_id, user_id) do
    expected_owner = normalize_device_owner(user_id)

    SalixStore.StationDeviceLookup.devices_of_station(tenant_id, group_id, station_id)
    |> Enum.reduce_while({:ok, nil}, fn device_id, {:ok, nil} ->
      case SalixEnv.Registry.get_device(tenant_id, group_id, device_id) do
        {:ok, %{"meta" => %{"enrolled_station_id" => ^station_id} = meta}} ->
          if normalize_device_owner(meta["owner_user_id"]) == expected_owner do
            {:halt, {:ok, device_id}}
          else
            {:cont, {:ok, nil}}
          end

        {:ok, _other_device} ->
          {:cont, {:ok, nil}}

        {:error, :not_found} ->
          {:cont, {:ok, nil}}

        {:error, _reason} ->
          {:halt, {:error, :stations_unavailable}}
      end
    end)
  end

  defp normalize_device_owner(user_id) when is_binary(user_id) do
    trimmed = String.trim(user_id)

    if trimmed == "" or trimmed == StationMembers.group_enroller(),
      do: nil,
      else: trimmed
  end

  defp normalize_device_owner(_user_id), do: nil

  defp device_meta(user_id, workspace_id, surface) do
    meta = %{"workspace_id" => workspace_id, "surface" => surface}

    if user_id == StationMembers.group_enroller(),
      do: meta,
      else: Map.put(meta, "owner_user_id", user_id)
  end

  # A Comma Workspace's device names the Workspace; a device of another
  # product's Group (a BridgeForTeams Project) names what its stations are told.
  defp device_home(%Station{} = station) do
    case Comma.Workspaces.get_by_group(station.group_id) do
      {:ok, workspace} -> {workspace["id"], "comma"}
      {:error, :not_found} -> {Workspaces.told(station.tenant_id, station.group_id).id, "bft"}
    end
  end

  # What a station is placed with: Salix's part and this server's.
  defp placement(%Station{} = station) do
    with {:ok, place} <- Roster.placement(station) do
      {:ok,
       Map.merge(place, %{
         "provider" => "comma",
         "relay_urls" => Config.relay_urls(),
         "gateway_keys" => Config.gateway_keys()
       })}
    end
  end

  # ── Cloud VM stations ──────────────────────────────────────────────────

  @doc """
  Places the station of a Group's Cloud VM in that Group
  (`SalixStore.Stations.place_cloud_station/5`). The control plane created
  that station, so no enrollment token is redeemed and no member is asked:
  every Group has a roster. The product that owns the Group must have its
  workspace in use (`{:error, :not_found}` otherwise). Answers what the station is placed with (the
  `enroll/2` answer and `"origin"`: the configured one, else `origin`, where
  the station reaches this server).
  """
  def admit_cloud_station(
        tenant_id,
        group_id,
        station_id,
        previous_station_id,
        version,
        origin \\ nil
      ) do
    with {:ok, admission} <-
           prepare_cloud_station(
             tenant_id,
             group_id,
             station_id,
             previous_station_id,
             version,
             origin
           ),
         :ok <- publish_cloud_station(admission) do
      {:ok, admission.place}
    end
  end

  @doc """
  Prepares the local roster write and placement for a managed Station. The
  caller can include this write in its owner transaction. Publish the returned
  admission with `publish_cloud_station/1` only after that transaction commits.
  """
  def prepare_cloud_station(
        tenant_id,
        group_id,
        station_id,
        previous_station_id,
        version,
        origin \\ nil
      ) do
    # The configured origin, else the one the station reaches this server at.
    origin = Config.origin(origin)

    with :ok <- available(),
         true <- is_binary(origin) || {:error, :stations_unavailable},
         true <- (is_binary(tenant_id) and is_binary(group_id)) || {:error, :invalid_request},
         true <- StationMembers.workspace_active?(tenant_id, group_id) || {:error, :not_found},
         :ok <- Window.station(station_id),
         :ok <- Window.group(tenant_id, group_id),
         {:ok, row, replaced} <-
           Roster.place_cloud_station(
             tenant_id,
             group_id,
             station_id,
             previous_station_id,
             version
           ),
         {:ok, place} <- placement(row) do
      {:ok,
       %{
         place: Map.put(place, "origin", origin),
         station_id: row.id,
         previous_station_id: replaced,
         group_id: group_id
       }}
    end
  end

  @doc "Publishes a managed Station admission after its local writes commit."
  def publish_cloud_station(%{
        station_id: station,
        previous_station_id: previous,
        group_id: group
      }) do
    if previous, do: Events.station_removed(previous)
    Events.roster_changed(group)
    Events.station_changed(station)
    :ok
  end

  @doc """
  An enrollment issued for a member of a Group of any product, whose session
  the caller has already authorized (the device-install surfaces of
  `CommaWeb.Stations.DeviceInstall`). The member must not be a read-only one,
  as for `create_enrollment/5`.
  """
  def create_group_enrollment(tenant_id, group_id, user_id, name, origin \\ Config.origin())

  def create_group_enrollment(tenant_id, group_id, user_id, name, origin)
      when is_binary(tenant_id) and is_binary(group_id) and is_binary(user_id) do
    with :ok <- available(),
         :ok <- Window.group(tenant_id, group_id),
         true <- enroller?(tenant_id, group_id, user_id) || {:error, :forbidden},
         :ok <- Roster.room_for(tenant_id, group_id),
         {:ok, name} <- enrollment_name(name) do
      binding_version =
        Repo.one(
          from(w in Workspace,
            where: w.salix_group_id == ^group_id and w.kind == "team",
            select: w.binding_version,
            limit: 1
          )
        )

      issue_enrollment(tenant_id, group_id, user_id, name, origin, binding_version)
    end
  end

  # ── a device's own station ───────────────────────────────────────────

  @doc """
  What a device's station is told of the Group it runs in:
  `SalixStore.Stations.device_mesh/2`, the device's owner (the only person it
  admits, `systems/station/src/mesh/device-mesh.ts`) and the relays to use.
  Nothing while the owner has no role in the Group, or a read-only one.
  """
  def device_mesh(tenant_id, group_id, owner_user_id)
      when is_binary(tenant_id) and is_binary(group_id) and is_binary(owner_user_id) and
             owner_user_id != "" do
    with :ok <- available(),
         :ok <- Window.group(tenant_id, group_id),
         true <- enroller?(tenant_id, group_id, owner_user_id) || {:error, :forbidden},
         {:ok, told} <- Roster.device_mesh(tenant_id, group_id) do
      {:ok,
       Map.merge(told, %{
         "owner" => owner_user_id,
         "relay_urls" => Config.relay_urls(),
         "route_policy" => Config.route_policy()
       })}
    end
  end

  def device_mesh(_tenant_id, _group_id, _owner_user_id), do: {:error, :forbidden}

  # ── the client relay ─────────────────────────────────────────────────

  @doc """
  A one-minute, single-use ticket for the client relay socket
  (`CommaWeb.ClientRelaySocket`): Salix carries the iroh packets of the
  member's device to the Workspace's stations, as it does between stations.
  Any member may have one, for a session that may act in the Workspace.
  `client` is the asking client's telemetry labels
  (`CommaProduct.Telemetry.mesh_client/1`): the ticket carries them to the socket.
  """
  def relay_ticket(user, session, workspace_id, client \\ %{}) do
    with :ok <- available(),
         {:ok, workspace, _role} <- member(user, session, workspace_id),
         {:ok, grant} <-
           OneTimeCredentials.issue(
             @relay_purpose,
             %{
               "tenant_id" => workspace.salix_tenant_id,
               "group_id" => workspace.salix_group_id,
               "user_id" => user["id"],
               "variant" => client[:variant] || "unknown",
               "platform" => client[:platform] || "unknown"
             },
             @relay_ttl_seconds,
             user["id"]
           ) do
      {:ok, %{"ticket" => grant.id <> "." <> grant.secret, "expires_at" => grant.expires_at}}
    end
  end

  @doc """
  Redeems a relay ticket once: the Group the socket carries packets in, while
  the member who asked for it still belongs to it.
  """
  def redeem_relay_ticket(ticket) when is_binary(ticket) do
    with [id, secret] <- String.split(ticket, ".", parts: 2),
         {:ok,
          %{"tenant_id" => tenant_id, "group_id" => group_id, "user_id" => user_id} = granted} <-
           OneTimeCredentials.consume(@relay_purpose, id, secret),
         {:ok, _role} <- StationMembers.role(tenant_id, group_id, user_id) do
      {:ok,
       %{
         tenant_id: tenant_id,
         group_id: group_id,
         user_id: user_id,
         ticket_id: id,
         # A ticket from a server of the release before names no client.
         variant: granted["variant"] || "unknown",
         platform: granted["platform"] || "unknown"
       }}
    else
      {:error, :auth_unavailable} -> {:error, :stations_unavailable}
      _ -> {:error, :invalid_ticket}
    end
  end

  def redeem_relay_ticket(_ticket), do: {:error, :invalid_ticket}

  @doc "Whether the member a relay socket was redeemed for still belongs to its Group."
  def relay_member?(%{tenant_id: tenant_id, group_id: group_id, user_id: user_id}),
    do: match?({:ok, _}, StationMembers.role(tenant_id, group_id, user_id))

  # ── stations themselves ───────────────────────────────────────────────

  @doc "An enrolled, non-removed station."
  def active_station(station_id) do
    :ok = Window.station(station_id)
    Roster.active_station(station_id)
  end

  @doc """
  The presence `state` frame (contract §3), read from the owner rows. Its
  `workspace` is the id Salix keeps for the station's Group, with the ids the
  Group was told before as `workspace_was`.
  """
  def presence_state(station_id, origin \\ Config.origin()) do
    with :ok <- available(),
         :ok <- Window.station(station_id) do
      Roster.presence_state(station_id, %{
        "origin" => origin,
        "relay_urls" => Config.relay_urls(),
        "gateway_keys" => Config.gateway_keys()
      })
    end
  end

  defdelegate connected(station_id, version), to: Roster
  defdelegate disconnected(station_id), to: Roster

  def emit_connect(outcome, started), do: emit(:station_connect, outcome, started)

  # ── clients ────────────────────────────────────────────────────────────

  @doc "Stations of a Workspace's Group for its members, in enrollment order."
  def list(user, session, workspace_id) do
    with {:ok, workspace, _role} <- member(user, session, workspace_id) do
      {:ok, Roster.roster(workspace.salix_tenant_id, workspace.salix_group_id)}
    end
  end

  def rename(user, session, workspace_id, station_id, attrs) do
    with {:ok, workspace, _role} <- manager(user, session, workspace_id),
         {:ok, station} <-
           Roster.rename(
             workspace.salix_tenant_id,
             workspace.salix_group_id,
             station_id,
             attrs["name"]
           ) do
      Events.roster_changed(station.group_id)
      Events.station_changed(station.id)
      {:ok, station}
    end
  end

  @doc "Removes a station: its socket closes with 4004 and it is told `station_removed`."
  def remove(user, session, workspace_id, station_id) do
    with {:ok, workspace, _role} <- manager(user, session, workspace_id),
         {:ok, removed_enrolled_at_us} <-
           Roster.remove_returning_enrolled_at(
             workspace.salix_tenant_id,
             workspace.salix_group_id,
             station_id
           ) do
      _ =
        revoke_station_connectors(
          workspace.salix_tenant_id,
          workspace.salix_group_id,
          station_id,
          removed_enrolled_at_us
        )

      _ = CmftControl.unregister_managed_station(station_id, removed_enrolled_at_us)
      Events.station_removed(station_id)
      Window.tell_removed(station_id)
      Events.roster_changed(workspace.salix_group_id)
      :ok
    end
  end

  @doc "A member credential for one client device (contract §4); its `ws` is the workspace id Salix keeps for the Group."
  def issue_credential(user, session, workspace_id, attrs) do
    started = SystemsClock.monotonic_time()

    result =
      with :ok <- available(),
           {:ok, workspace, _role} <- member(user, session, workspace_id) do
        Comma.Stations.Members.with_credential_lock(workspace.salix_group_id, fn ->
          with :ok <- verify_session_active(user, session),
               {:ok, locked_workspace, _role} <- member(user, session, workspace_id),
               :ok <-
                 Comma.TeamWorkspaces.sync_pending_member_revocation!(
                   locked_workspace,
                   user["id"]
                 ),
               {:ok, issued} <-
                 Roster.issue_credential(
                   locked_workspace.salix_tenant_id,
                   locked_workspace.salix_group_id,
                   user,
                   attrs["device"],
                   session
                 ) do
            {:ok, Map.put(issued, "relay_urls", Config.relay_urls())}
          end
        end)
      end

    emit(:station_credential, result, started)
    result
  end

  defp verify_session_active(user, session) when is_map(user) and is_map(session) do
    now = SystemsClock.timestamp(:utc_datetime_usec)
    user_id = user["id"]
    session_id = session["id"]

    with true <- is_binary(user_id) and is_binary(session_id),
         {:ok, _uuid} <- Ecto.UUID.cast(session_id),
         %User{status: "active", deletion_scheduled_at: nil, auth_epoch: epoch} <-
           Repo.get(User, user_id),
         %Comma.Accounts.AuthSession{
           user_id: ^user_id,
           revoked_at: nil,
           expires_at: expires_at,
           user_auth_epoch: session_epoch
         } <- Repo.get(Comma.Accounts.AuthSession, session_id),
         true <- DateTime.compare(expires_at, now) == :gt,
         true <- is_nil(session_epoch) or session_epoch == epoch do
      :ok
    else
      _ -> {:error, :unauthorized}
    end
  end

  defp verify_session_active(_user, _session), do: {:error, :unauthorized}

  @doc "The account and its Workspaces as station clients see them (contract §5)."
  def me(user, session) do
    with :ok <- unrestricted(session) do
      workspaces =
        Repo.all(
          from(w in Workspace,
            join: m in WorkspaceMembership,
            on: m.workspace_id == w.id,
            where: m.user_id == ^user["id"] and m.status == "active" and w.status == "active",
            order_by: [asc: w.inserted_at, asc: w.id],
            limit: ^@workspace_limit,
            select: %{"id" => w.id, "name" => w.name, "role" => m.role}
          )
        )
        |> Enum.filter(&scoped?(session, &1["id"]))

      {:ok,
       %{
         "user" => %{"id" => user["id"], "email" => user["email"], "name" => user["name"]},
         "workspaces" => workspaces,
         "relay_urls" => Config.relay_urls(),
         "route_policy" => Config.route_policy()
       }}
    end
  end

  defp scoped?(session, workspace_id),
    do: Comma.Workspaces.session_scope(session, workspace_id, nil) == :ok

  @doc """
  The active Comma Workspace that is a Group, with its active members by
  normalized email (push recipients); nil when the Group is not one.
  """
  def workspace_members_by_email(tenant_id, group_id, emails) when is_list(emails) do
    case Repo.one(
           from(w in Workspace,
             where:
               w.salix_tenant_id == ^tenant_id and w.salix_group_id == ^group_id and
                 w.status == "active",
             select: w.id
           )
         ) do
      nil ->
        nil

      workspace_id ->
        members =
          Repo.all(
            from(u in User,
              join: m in WorkspaceMembership,
              on: m.user_id == u.id,
              where:
                m.workspace_id == ^workspace_id and m.status == "active" and u.status == "active" and
                  u.email in ^emails,
              select: {u.email, u.id}
            )
          )

        {workspace_id, Map.new(members)}
    end
  end

  # ── helpers ────────────────────────────────────────────────────────────

  defp clean_name(value) when is_binary(value) do
    name = value |> String.trim() |> String.replace(~r/\s+/u, " ")

    if name != "" and String.length(name) <= 80,
      do: {:ok, name},
      else: {:error, :invalid_name}
  end

  defp clean_name(_value), do: {:error, :invalid_name}

  defp emit(operation, result, started) do
    CommaProduct.Telemetry.emit_operation(
      operation,
      outcome(result),
      SystemsClock.monotonic_time() - started
    )
  end

  defp outcome(:ok), do: :ok
  defp outcome({:ok, _}), do: :ok
  defp outcome({:ok, _, _}), do: :ok
  defp outcome({:error, :stations_unavailable}), do: :unavailable
  defp outcome({:error, :station_removed}), do: :not_found
  defp outcome({:error, :not_found}), do: :not_found
  defp outcome({:error, :too_many_stations}), do: :conflict
  defp outcome({:error, :rate_limited, _}), do: :rate_limited
  defp outcome({:error, _}), do: :rejected
  defp outcome(_), do: :other
end
