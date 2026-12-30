defmodule BridgeForTeamsWeb.DashboardSwarmStillfail do
  @moduledoc """
  The Agent Swarm still.fail page for `DashboardAPIController`: the swarm's
  still.fail station (`SalixEnv.StillfailDevices`), its one Monoid workspace,
  what still.fail's agents spent by person in the last 30 days (of one
  station with `device_id`), the station's line to connect with, removing it,
  and the Monoid takeover: whether that station runs the swarm as its Router
  (`BridgeForTeams.Cmft.workspace_takeover/1`).

  A swarm connects one Monoid workspace: Salix refuses a second line while the
  Group has a still.fail device (`connect_swarm_line/3`). A swarm connected
  several before keeps them listed and removable; it takes over only once one
  is left.

  The page reads Salix through the client (`stillfail_stations/1`,
  `station_usage/6`), two bounded queries of the swarm's Group. Every swarm
  member reads it; making a line, removing stations and turning the takeover
  on or off are for swarm admins, and a takeover change is audited. A line is
  shown once, at the answer that made it.
  """
  use Gettext, backend: BridgeForTeamsWeb.Gettext

  alias BridgeForTeams.{Cmft, Memberships, Observability, Projects}
  alias BridgeForTeams.Salix.Client

  @takeover_action "project.monoid_takeover_changed"
  @attach_action "project.stillfail_station_attached"
  @reuse_action "project.stillfail_station_reused"
  @disconnect_action "project.stillfail_station_disconnected"
  @token_hash_regex ~r/\A[0-9a-f]{64}\z/

  @source "stillfail"
  @days 30
  @max_swarm_stations 1
  @max_org_projects 500
  @system_card_kinds ~w(login secret vault signin device adb rig)
  @attention_kinds ~w(need failed done)
  @active_statuses ~w(in_progress running waiting needs_review)
  @active_window_ms 24 * 60 * 60 * 1_000
  @max_tasks 50

  @doc "The page; `device_id` in `params` keeps one station's usage and tasks."
  def page(org, user, project, role, params \\ %{}) do
    now = SystemsClock.utc_now()
    today = DateTime.to_date(now)
    from = today |> Date.add(-(@days - 1)) |> Date.to_iso8601()
    now_ms = DateTime.to_unix(now, :millisecond)

    with {:ok, device} <- device_filter(params),
         {:ok, raw_stations} <- call(:stillfail_stations, [project.salix_group_id]),
         {:ok, usage} <-
           call(:station_usage, [
             project.salix_group_id,
             from,
             Date.to_iso8601(today),
             :person,
             @source,
             device
           ]) do
      {stations, available_org_stations} =
        decorate_and_list_available(org, user, project, role, raw_stations)

      tasks = load_tasks(project.salix_group_id, device, now_ms)

      {:ok,
       %{
         "project" => %{"id" => project.id, "name" => project.name, "role" => role},
         "days" => @days,
         "stations" => stations,
         "available_org_stations" => available_org_stations,
         "tasks" => tasks,
         "usage" => usage,
         "takeover" => takeover(project, stations)
       }}
    end
  end

  @doc """
  Compact Monoid status section for the Agent Swarm Connections page, reusing
  the same station decoration and org-station reuse filtering as `page/5`.
  """
  def monoid_summary(org, user, project, role) do
    case Client.call_optional(:stillfail_stations, [project.salix_group_id]) do
      {:ok, raw_stations} when is_list(raw_stations) ->
        {stations, available_org_stations} =
          decorate_and_list_available(org, user, project, role, raw_stations)

        status =
          cond do
            stations == [] -> "empty"
            Enum.any?(stations, &(&1["connected"] == true)) -> "ready"
            true -> "degraded"
          end

        %{
          "status" => status,
          "stations" => stations,
          "available_org_stations" => available_org_stations,
          "max" => @max_swarm_stations
        }

      _error ->
        %{
          "status" => "unavailable",
          "stations" => [],
          "available_org_stations" => [],
          "max" => @max_swarm_stations
        }
    end
  end

  @doc """
  Links this Agent Swarm to another active Agent Swarm's owned Monoid
  workspace within the same organization. Requires target project admin plus
  either organization owner/admin or source project admin.
  """
  def reuse(org, user, project, role, params) when is_map(params) do
    with :ok <- reuse_admin(org, user, project, role, params),
         :ok <- ensure_active_project(project),
         {:ok, source_project_id, device_id} <- reuse_params(params),
         :ok <- ensure_different_project(project, source_project_id),
         {:ok, source_project} <- load_org_source_project(org, source_project_id),
         :ok <- ensure_active_project(source_project),
         :ok <- reuse_source_admin(org, user, project, source_project, device_id),
         {:ok, station} <-
           call_reuse(
             org.salix_tenant_id,
             project.salix_group_id,
             source_project.salix_group_id,
             device_id
           ) do
      enriched =
        station
        |> Map.put("shared", true)
        |> Map.put("source_project", %{
          "id" => source_project.id,
          "name" => source_project.name
        })

      _ =
        reuse_audit(
          org,
          user,
          project,
          "ok",
          nil,
          source_project.id,
          device_id,
          station["workspace_id"]
        )

      {:ok,
       %{
         "notice" => gettext("Monoid workspace linked to this Agent Swarm."),
         "station" => enriched
       }}
    end
  end

  def reuse(_org, _user, _project, _role, _params), do: invalid_reuse()

  @doc """
  Turns the Monoid takeover on (`enabled: true` with the swarm's connected
  station `device_id`) or off (`enabled: false`; swarm admins only).
  """
  def set_takeover(org, user, project, role, params) do
    with :ok <- takeover_admin(org, user, project, role, params),
         {:ok, enabled, device} <- takeover_params(params),
         :ok <- takeover_station(project, enabled, device) do
      result =
        if enabled,
          do: Cmft.start_workspace_takeover(project.id, device),
          else: Cmft.stop_workspace_takeover(project.id)

      case result do
        {:ok, status} ->
          _ = takeover_audit(org, user, project, "ok", nil, enabled, device)

          {:ok,
           %{
             "notice" =>
               if(enabled,
                 do: gettext("Monoid now runs this Agent Swarm as its Router."),
                 else: gettext("This Agent Swarm's Router runs in the cloud again.")
               ),
             "takeover" => public_takeover(status)
           }}

        {:error, reason} ->
          _ = takeover_audit(org, user, project, "failed", reason, enabled, device)
          takeover_error(reason)
      end
    end
  end

  # `station_ready`: whether the swarm's one station could take over now, so
  # the page says "update Monoid" before an admin tries.
  defp takeover(project, stations) do
    case Cmft.workspace_takeover(project.id) do
      {:ok, status} ->
        ready =
          case stations do
            [%{"id" => id, "connected" => true, "shared" => false}] ->
              Cmft.workspace_takeover_ready?(project.id, id)

            [%{"id" => id, "connected" => true} = station]
            when not is_map_key(station, "shared") ->
              Cmft.workspace_takeover_ready?(project.id, id)

            _ ->
              false
          end

        status |> public_takeover() |> Map.put("station_ready", ready)

      _other ->
        nil
    end
  rescue
    _ -> nil
  end

  defp public_takeover(%{"enabled" => enabled, "workspace" => workspace}) do
    %{
      "enabled" => enabled,
      "device_id" => workspace && workspace["device_id"],
      "ready" => is_map(workspace) and workspace["ready"] == true
    }
  end

  defp takeover_admin(org, user, project, role, params) do
    with {:error, 403, _code, _message, _details} = denied <- admin(role) do
      _ =
        takeover_audit(
          org,
          user,
          project,
          "denied",
          :forbidden,
          params["enabled"] == true,
          nil
        )

      denied
    end
  end

  defp takeover_params(%{"enabled" => true, "device_id" => device}) when is_binary(device) do
    case String.trim(device) do
      "" -> invalid_takeover()
      device -> {:ok, true, device}
    end
  end

  defp takeover_params(%{"enabled" => false}), do: {:ok, false, nil}
  defp takeover_params(_params), do: invalid_takeover()

  defp invalid_takeover,
    do:
      {:error, 422, "invalid_takeover",
       gettext("Choose a connected Monoid station to take over, or turn the takeover off."), %{}}

  # The takeover goes only to the swarm's one station, connected now.
  defp takeover_station(_project, false, _device), do: :ok

  defp takeover_station(project, true, device) do
    with {:ok, stations} <- call(:stillfail_stations, [project.salix_group_id]) do
      case {stations, Enum.find(stations, &(&1["id"] == device))} do
        {_stations, nil} ->
          {:error, 404, "not_found", gettext("This Agent Swarm has no such still.fail station."),
           %{}}

        {_stations, %{"shared" => true}} ->
          {:error, 409, "shared_stillfail_station",
           gettext(
             "Shared Monoid stations cannot take over this Agent Swarm's Router. Connect a dedicated Monoid workspace to enable takeover."
           ), %{}}

        {[_only], %{"connected" => true}} ->
          :ok

        {[_only], _offline} ->
          takeover_error(:workspace_not_ready)

        {_several, _station} ->
          {:error, 409, "too_many_stillfail_stations",
           gettext(
             "This Agent Swarm has more than one Monoid station. Keep one and disconnect the others, then try again."
           ), %{}}
      end
    end
  end

  defp takeover_error(:workspace_not_ready),
    do:
      {:error, 409, "monoid_not_ready",
       gettext(
         "This Monoid station cannot take over yet. Connect it and update Monoid, then try again."
       ), %{}}

  defp takeover_error(:not_found),
    do: {:error, 409, "project_inactive", gettext("This Agent Swarm is not active."), %{}}

  defp takeover_error(_reason),
    do: {:error, 503, "write_failed", gettext("Couldn't change the Monoid takeover."), %{}}

  defp takeover_audit(org, user, project, result, reason, enabled, device) do
    attrs = %{
      org_id: org.id,
      actor_type: "user",
      actor_user_id: user.id,
      actor_label: user.email || user.name || user.id,
      action: @takeover_action,
      resource_type: "project",
      resource_id: project.id,
      resource_label: project.name,
      result: result,
      request_id: SystemsRuntime.Proc.uuid(),
      metadata: %{"enabled" => enabled, "device_id" => device}
    }

    if result == "ok",
      do: Observability.record_audit(attrs),
      else: Observability.record_write_attempt(Map.put(attrs, :reason, reason))
  end

  @doc """
  The swarm's still.fail station line, `comma <server> <token>` (swarm admins
  only); refused while the swarm has a station.
  """
  def connect(org, _user, project, role, _params) do
    with :ok <- admin(role) do
      case Client.call_optional(:stillfail_connect_line_with_device, [
             org.salix_tenant_id,
             project.salix_group_id
           ]) do
        {:ok, %{"line" => line, "device_id" => device_id}}
        when is_binary(line) and is_binary(device_id) ->
          {:ok, %{"line" => line, "device_id" => device_id}}

        {:error, reason} when reason in [:unsupported, :unavailable] ->
          with {:ok, line} <-
                 call(:stillfail_connect_line, [org.salix_tenant_id, project.salix_group_id]) do
            {:ok, %{"line" => line}}
          end

        {:error, :too_many_stillfail_stations} ->
          {:error, 409, "too_many_stillfail_stations",
           gettext(
             "This Agent Swarm already has a Monoid station. Disconnect it before you add another."
           ), %{}}

        {:error, _reason} ->
          {:error, 503, "unavailable", gettext("Salix did not answer. Try again in a moment."),
           %{}}
      end
    end
  end

  @doc """
  Registers a client-generated SHA-256 `token_hash` for one-click Monoid
  connection (swarm admins only) without returning any plaintext secret.
  """
  def attach(org, user, project, role, params) when is_map(params) do
    with :ok <- attach_admin(org, user, project, role),
         {:ok, token_hash} <- attach_token_hash(org, user, project, params),
         {:ok, replace_device_id} <- attach_replace_device_id(org, user, project, params),
         {:ok, %{"server" => server, "device_id" => device_id}} <-
           call_attach(org, user, project, token_hash, replace_device_id) do
      _ = attach_audit(org, user, project, "ok", nil, device_id)
      {:ok, %{"server" => server, "device_id" => device_id}}
    end
  end

  def attach(org, user, project, role, _params) do
    with :ok <- attach_admin(org, user, project, role) do
      _ = attach_audit(org, user, project, "failed", :invalid_token_hash, nil)
      invalid_token_hash()
    end
  end

  defp attach_admin(org, user, project, role) do
    with {:error, 403, _code, _message, _details} = denied <- admin(role) do
      _ = attach_audit(org, user, project, "denied", :forbidden, nil)
      denied
    end
  end

  defp attach_token_hash(org, user, project, %{"token_hash" => token_hash})
       when is_binary(token_hash) do
    if byte_size(token_hash) == 64 and Regex.match?(@token_hash_regex, token_hash) do
      {:ok, token_hash}
    else
      _ = attach_audit(org, user, project, "failed", :invalid_token_hash, nil)
      invalid_token_hash()
    end
  end

  defp attach_token_hash(org, user, project, _params) do
    _ = attach_audit(org, user, project, "failed", :invalid_token_hash, nil)
    invalid_token_hash()
  end

  defp attach_replace_device_id(_org, _user, _project, %{"replace_device_id" => nil}),
    do: {:ok, nil}

  defp attach_replace_device_id(_org, _user, _project, %{"replace_device_id" => id})
       when is_binary(id) do
    case String.trim(id) do
      "" -> {:ok, nil}
      trimmed -> {:ok, trimmed}
    end
  end

  defp attach_replace_device_id(org, user, project, %{"replace_device_id" => _invalid}) do
    _ = attach_audit(org, user, project, "failed", :invalid_replace_device_id, nil)

    {:error, 422, "invalid_replace_device_id",
     gettext("replace_device_id must be a station id string."), %{}}
  end

  defp attach_replace_device_id(_org, _user, _project, _params), do: {:ok, nil}

  defp invalid_token_hash,
    do:
      {:error, 422, "invalid_token_hash",
       gettext("token_hash must be a 64-character lowercase hexadecimal SHA-256 digest."), %{}}

  defp call_attach(org, user, project, token_hash, replace_device_id) do
    case Client.call_optional(:stillfail_attach_token_hash, [
           org.salix_tenant_id,
           project.salix_group_id,
           token_hash,
           replace_device_id
         ]) do
      {:ok, %{"server" => server, "device_id" => device_id}}
      when is_binary(server) and is_binary(device_id) ->
        {:ok, %{"server" => server, "device_id" => device_id}}

      {:error, :invalid_token_hash} ->
        _ = attach_audit(org, user, project, "failed", :invalid_token_hash, nil)
        invalid_token_hash()

      {:error, :too_many_stillfail_stations} ->
        _ = attach_audit(org, user, project, "failed", :already_connected, nil)

        {:error, 409, "already_connected",
         gettext(
           "This Agent Swarm already has a Monoid station. Disconnect it before you add another."
         ), %{}}

      {:error, :exists} ->
        _ = attach_audit(org, user, project, "failed", :exists, nil)

        {:error, 409, "token_hash_exists",
         gettext("This connection token was already registered. Try connecting again."), %{}}

      {:error, reason} when reason in [:unsupported, :unavailable] ->
        _ = attach_audit(org, user, project, "failed", reason, nil)
        {:error, 503, "unavailable", gettext("Salix cannot answer this yet."), %{}}

      {:error, reason} ->
        _ = attach_audit(org, user, project, "failed", reason, nil)

        {:error, 503, "unavailable", gettext("Salix did not answer. Try again in a moment."), %{}}
    end
  end

  defp attach_audit(org, user, project, result, reason, device_id) do
    attrs = %{
      org_id: org.id,
      actor_type: "user",
      actor_user_id: user.id,
      actor_label: user.email || user.name || user.id,
      action: @attach_action,
      resource_type: "project",
      resource_id: project.id,
      resource_label: project.name,
      result: result,
      request_id: SystemsRuntime.Proc.uuid(),
      metadata: %{"device_id" => device_id}
    }

    if result == "ok",
      do: Observability.record_audit(attrs),
      else: Observability.record_write_attempt(Map.put(attrs, :reason, reason))
  end

  @doc "Removes the swarm's still.fail stations and what they sent (swarm admins only)."
  def disconnect(org, user, project, role) do
    with :ok <- admin(role),
         :ok <- release_workspace(project, :any),
         {:ok, _removed} <- call(:remove_stillfail_stations, [project.salix_group_id]) do
      _ = disconnect_audit(org, user, project, nil)
      {:ok, %{"notice" => gettext("This Agent Swarm no longer has still.fail stations.")}}
    end
  end

  @doc "Removes one still.fail station of the swarm and what it sent (swarm admins only)."
  def disconnect_one(org, user, project, role, device_id) do
    with :ok <- admin(role),
         :ok <- release_workspace(project, device_id),
         {:ok, _removed} <- call(:remove_stillfail_station, [project.salix_group_id, device_id]) do
      _ = disconnect_audit(org, user, project, device_id)
      {:ok, %{"notice" => gettext("The still.fail station was disconnected.")}}
    end
  end

  @doc """
  Cancels a pending, never-connected still.fail registration (`device_id`) on
  its own route (`DELETE .../stillfail/stations/:device_id/pending`) without
  ever releasing an active Router takeover or disconnecting a connected station.
  """
  def cancel_pending(org, user, project, role, device_id) do
    with :ok <- admin(role) do
      case Client.call_optional(:cancel_pending_stillfail_station, [
             project.salix_group_id,
             device_id
           ]) do
        {:ok, _removed} ->
          _ = disconnect_audit(org, user, project, device_id)
          {:ok, %{"notice" => gettext("The pending Monoid connection was cancelled.")}}

        {:error, :already_connected} ->
          {:error, 409, "already_connected", gettext("This Monoid station is already connected."),
           %{}}

        {:error, :not_found} ->
          {:error, 404, "not_found", gettext("This Agent Swarm has no such still.fail station."),
           %{}}

        {:error, reason} when reason in [:unsupported, :unavailable] ->
          {:error, 503, "unavailable", gettext("Salix cannot answer this yet."), %{}}

        {:error, _reason} ->
          {:error, 503, "unavailable", gettext("Salix did not answer. Try again in a moment."),
           %{}}
      end
    end
  end

  # A removed station answers nothing: a takeover by it ends first.
  defp release_workspace(project, device) do
    case Cmft.release_workspace_device(project.id, device) do
      :ok -> :ok
      {:error, _reason} -> takeover_error(:release_failed)
    end
  end

  # An empty or absent `device_id` is every station's usage.
  defp device_filter(%{"device_id" => device}) when is_binary(device) do
    case String.trim(device) do
      "" -> {:ok, nil}
      device -> {:ok, device}
    end
  end

  defp device_filter(%{"device_id" => _invalid}),
    do: {:error, 422, "invalid_device", gettext("device_id must be a station's id."), %{}}

  defp device_filter(_params), do: {:ok, nil}

  defp call(fun, args) do
    case Client.call_optional(fun, args) do
      {:ok, value} ->
        {:ok, value}

      {:error, :not_found} ->
        {:error, 404, "not_found", gettext("This Agent Swarm has no such still.fail station."),
         %{}}

      {:error, :too_many_stillfail_stations} ->
        {:error, 409, "too_many_stillfail_stations",
         gettext(
           "This Agent Swarm already has a Monoid station. Disconnect it before you add another."
         ), %{}}

      {:error, {:workspace_held, _holder}} ->
        {:error, 409, "workspace_already_connected",
         gettext("This Monoid workspace is already connected to this Agent Swarm."), %{}}

      {:error, :unsupported} ->
        {:error, 503, "unavailable", gettext("Salix cannot answer this yet."), %{}}

      {:error, reason} ->
        {:error, 503, "unavailable",
         gettext("Salix did not answer: %{reason}", reason: inspect(reason)), %{}}
    end
  end

  defp admin("admin"), do: :ok

  defp admin(_role),
    do: {:error, 403, "forbidden", gettext("Only Agent Swarm admins can change this."), %{}}

  defp decorate_and_list_available(org, user, project, role, raw_stations) do
    stations = List.wrap(raw_stations)
    needs_source_lookup? = Enum.any?(stations, &is_binary(&1["source_group_id"]))
    can_manage? = role == "admin"

    if not needs_source_lookup? and not can_manage? do
      {Enum.map(stations, &decorate_station(&1, %{})), []}
    else
      org_projects =
        Projects.list_projects(org.id, kinds: :all, limit: @max_org_projects)

      by_group =
        Map.new(org_projects, fn p ->
          {p.salix_group_id, p}
        end)

      decorated = Enum.map(stations, &decorate_station(&1, by_group))

      available =
        if can_manage? do
          bound_device_ids = MapSet.new(decorated, & &1["id"])
          list_available_org_stations(org, user, project, by_group, bound_device_ids)
        else
          []
        end

      {decorated, available}
    end
  end

  defp decorate_station(station, by_group) when is_map(station) do
    source_group_id = station["source_group_id"]
    shared? = station["shared"] == true or is_binary(source_group_id)

    source_project =
      case source_group_id && Map.get(by_group, source_group_id) do
        %{id: id, name: name} -> %{"id" => id, "name" => name}
        _ -> nil
      end

    station
    |> Map.put("shared", shared?)
    |> Map.put("source_project", source_project)
  end

  defp list_available_org_stations(org, user, project, by_group, bound_device_ids) do
    case Client.call_optional(:list_tenant_stillfail_stations, [org.salix_tenant_id]) do
      {:ok, owned} when is_list(owned) ->
        candidates =
          for item <- owned,
              is_map(item),
              device_id = item["device_id"],
              not MapSet.member?(bound_device_ids, device_id),
              group_id = item["group_id"],
              src_project = group_id && Map.get(by_group, group_id),
              not is_nil(src_project),
              src_project.id != project.id,
              is_nil(src_project.archived_at) do
            {src_project, item}
          end

        roles =
          candidates
          |> Enum.map(fn {src_project, _item} -> src_project.id end)
          |> Enum.uniq()
          |> Memberships.project_roles(user.id)

        # The effective role carries the restrictions: no role on a Swarm an
        # org admin does not hold under strict governance, none on a "cxo" or
        # "privacy" Swarm for anyone but the owner.
        allowed =
          Enum.filter(candidates, fn {src_project, _item} ->
            Map.get(roles, src_project.id) == "admin"
          end)

        Enum.map(allowed, fn {src_project, item} ->
          %{
            "source_project_id" => src_project.id,
            "source_project_name" => src_project.name,
            "device_id" => item["device_id"],
            "workspace_id" => item["workspace_id"],
            "workspace_name" => item["workspace_name"],
            "station_name" => item["station_name"],
            "connected" => item["connected"] == true
          }
        end)

      _other ->
        []
    end
  end

  defp reuse_admin(org, user, project, role, params) do
    with {:error, 403, _code, _message, _details} = denied <- admin(role) do
      _ =
        reuse_audit(
          org,
          user,
          project,
          "denied",
          :forbidden,
          params["source_project_id"],
          params["device_id"],
          nil
        )

      denied
    end
  end

  defp reuse_source_admin(org, user, project, source_project, device_id) do
    # The effective role, not the org role: an org admin without a grant holds
    # no role under strict governance, and a "cxo" or "privacy" Swarm answers
    # only to the owner.
    source_admin? = Memberships.project_role(source_project.id, user.id) == {:ok, "admin"}

    if source_admin? do
      :ok
    else
      _ =
        reuse_audit(
          org,
          user,
          project,
          "denied",
          :forbidden,
          source_project.id,
          device_id,
          nil
        )

      {:error, 403, "forbidden",
       gettext(
         "You must hold an admin role on the source Agent Swarm (under strict governance, and for CXO or privacy Swarms, its owner must approve) to reuse its Monoid workspace."
       ), %{}}
    end
  end

  defp reuse_params(%{"source_project_id" => source_id, "device_id" => device_id})
       when is_binary(source_id) and is_binary(device_id) do
    source_id = String.trim(source_id)
    device_id = String.trim(device_id)

    if source_id != "" and device_id != "",
      do: {:ok, source_id, device_id},
      else: invalid_reuse()
  end

  defp reuse_params(_params), do: invalid_reuse()

  defp invalid_reuse,
    do:
      {:error, 422, "invalid_reuse",
       gettext("Choose a source Agent Swarm and Monoid station to reuse."), %{}}

  defp ensure_different_project(%{id: id}, id),
    do:
      {:error, 422, "same_project", gettext("Choose a different Agent Swarm as the source."), %{}}

  defp ensure_different_project(_project, _source_id), do: :ok

  defp ensure_active_project(%{archived_at: nil}), do: :ok

  defp ensure_active_project(_project),
    do:
      {:error, 409, "project_archived",
       gettext("Archived Agent Swarms cannot share or link a Monoid workspace."), %{}}

  defp load_org_source_project(org, source_project_id) do
    case Ecto.UUID.cast(source_project_id) do
      {:ok, uuid} ->
        case Projects.get_project(uuid) do
          {:ok, %{org_id: org_id} = source_project} when org_id == org.id ->
            {:ok, source_project}

          _ ->
            {:error, 404, "not_found", gettext("Source Agent Swarm not found."), %{}}
        end

      :error ->
        {:error, 404, "not_found", gettext("Source Agent Swarm not found."), %{}}
    end
  end

  defp call_reuse(tenant_id, target_group_id, source_group_id, device_id) do
    case Client.call_optional(:link_stillfail_station, [
           tenant_id,
           target_group_id,
           source_group_id,
           device_id
         ]) do
      {:ok, station} ->
        {:ok, station}

      {:error, :source_not_owned} ->
        {:error, 409, "source_not_owned",
         gettext("Only an Agent Swarm's own Monoid workspace can be reused."), %{}}

      {:error, :too_many_stillfail_stations} ->
        {:error, 409, "too_many_stillfail_stations",
         gettext(
           "This Agent Swarm already has a Monoid station. Disconnect it before you add another."
         ), %{}}

      {:error, {:workspace_held, _holder}} ->
        {:error, 409, "workspace_already_connected",
         gettext("This Monoid workspace is already connected to this Agent Swarm."), %{}}

      {:error, :not_found} ->
        {:error, 404, "not_found", gettext("This Agent Swarm has no such still.fail station."),
         %{}}

      {:error, :unsupported} ->
        {:error, 503, "unavailable", gettext("Salix cannot answer this yet."), %{}}

      {:error, reason} ->
        {:error, 503, "unavailable",
         gettext("Salix did not answer: %{reason}", reason: inspect(reason)), %{}}
    end
  end

  defp reuse_audit(org, user, project, result, reason, source_project_id, device_id, workspace_id) do
    attrs = %{
      org_id: org.id,
      actor_type: "user",
      actor_user_id: user.id,
      actor_label: user.email || user.name || user.id,
      action: @reuse_action,
      resource_type: "project",
      resource_id: project.id,
      resource_label: project.name,
      result: result,
      request_id: SystemsRuntime.Proc.uuid(),
      metadata: %{
        "source_project_id" => source_project_id,
        "device_id" => device_id,
        "workspace_id" => workspace_id
      }
    }

    if result == "ok",
      do: Observability.record_audit(attrs),
      else: Observability.record_write_attempt(Map.put(attrs, :reason, reason))
  end

  defp disconnect_audit(org, user, project, device_id) do
    Observability.record_audit(%{
      org_id: org.id,
      actor_type: "user",
      actor_user_id: user.id,
      actor_label: user.email || user.name || user.id,
      action: @disconnect_action,
      resource_type: "project",
      resource_id: project.id,
      resource_label: project.name,
      result: "ok",
      request_id: SystemsRuntime.Proc.uuid(),
      metadata: %{"device_id" => device_id}
    })
  end

  defp load_tasks(group_id, device, now_ms) do
    case Client.call_optional(:daily_brief_station_tasks, [group_id]) do
      {:ok, rows} when is_list(rows) ->
        format_tasks(rows, device, now_ms)

      _other ->
        []
    end
  rescue
    _ -> []
  catch
    :exit, _ -> []
  end

  defp format_tasks(rows, device, now_ms) do
    active_cutoff_ms = now_ms - @active_window_ms

    rows
    |> Enum.flat_map(&serialize_task(&1, device, active_cutoff_ms))
    |> Enum.sort_by(fn task ->
      {task_priority(task), -(task["last_activity_at"] || 0), task["id"]}
    end)
    |> Enum.take(@max_tasks)
  end

  defp serialize_task(row, device, active_cutoff_ms) when is_map(row) do
    station_id = normalize_optional_text(field(row, :station_id, "station_id"))
    thread = normalize_optional_text(field(row, :thread, "thread"))
    device_id = normalize_optional_text(field(row, :device_id, "device_id"))
    url = normalize_optional_text(field(row, :url, "url"))
    status = normalize_optional_text(field(row, :status, "status"))
    attention = normalize_optional_text(field(row, :attention, "attention"))
    last_activity_at = integer_or_nil(field(row, :last_activity_at, "last_activity_at"))

    valid_url? = is_binary(url) and String.starts_with?(url, "https://")
    matches_device? = is_nil(device) or device_id == device

    visible? =
      attention in @attention_kinds or
        (status in @active_statuses and is_integer(last_activity_at) and
           last_activity_at >= active_cutoff_ms)

    if is_binary(station_id) and is_binary(thread) and valid_url? and matches_device? and visible? do
      card_kind = extract_card_kind(field(row, :labels, "labels"))
      title = normalize_optional_text(field(row, :title, "title")) || thread

      [
        %{
          "id" => "#{station_id}:#{thread}",
          "station_id" => station_id,
          "device_id" => device_id,
          "title" => title,
          "url" => url,
          "status" => status,
          "attention" => attention,
          "note" => normalize_optional_text(field(row, :note, "note")),
          "card_kind" => card_kind,
          "waits_for" => normalize_waits_for(field(row, :waits_for, "waits_for")),
          "created_by" => normalize_optional_text(field(row, :created_by, "created_by")),
          "last_activity_at" => last_activity_at
        }
      ]
    else
      []
    end
  end

  defp serialize_task(_row, _device, _active_cutoff_ms), do: []

  defp task_priority(%{"attention" => "need", "card_kind" => kind})
       when kind in @system_card_kinds,
       do: 0

  defp task_priority(%{"attention" => "need"}), do: 1
  defp task_priority(%{"attention" => nil, "status" => "needs_review"}), do: 1
  defp task_priority(%{"attention" => "failed"}), do: 2
  defp task_priority(%{"attention" => "done"}), do: 3
  defp task_priority(_task), do: 4

  defp extract_card_kind(labels) when is_list(labels) do
    Enum.find_value(labels, fn
      "card:" <> kind when kind != "" -> kind
      _ -> nil
    end)
  end

  defp extract_card_kind(_labels), do: nil

  defp normalize_waits_for(list) when is_list(list) do
    list
    |> Enum.filter(&is_binary/1)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp normalize_waits_for(_), do: []

  defp normalize_optional_text(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp normalize_optional_text(_), do: nil

  defp integer_or_nil(value) when is_integer(value), do: value
  defp integer_or_nil(_), do: nil

  defp field(map, atom_key, string_key) do
    case Map.fetch(map, atom_key) do
      {:ok, value} -> value
      :error -> Map.get(map, string_key)
    end
  end
end
