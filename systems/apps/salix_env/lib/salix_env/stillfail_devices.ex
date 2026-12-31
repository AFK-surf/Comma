defmodule SalixEnv.StillfailDevices do
  @moduledoc """
  The still.fail stations of a Group: devices with `device_kind` `stillfail`,
  each made with the line its station connects with, `comma <server> <token>`,
  which a member pastes into the station's Comma connect.

  Group membership and per-Group `workspace_id` uniqueness live in the bounded
  Postgres directory (`SalixStore.StillfailStations`); live connection status,
  display name, capabilities, and credentials remain authoritative on each
  single-key `SalixEnv.Registry` Device record. Every request-path lookup reads
  the PG candidate ids and performs exact-key Device reads instead of listing
  the shared Group device prefix.
  """

  require Logger

  alias SalixEnv.{ConnectorTokens, Registry}
  alias SalixStore.{Ids, Keys, S3, StillfailStations}

  # A CFT Agent Swarm connects one Monoid workspace (`connect_swarm_line/3`).
  @swarm_stations 1
  @coding_sandbox_prefix "dev-sbx-"
  @coding_sandbox_end "dev-sbx."

  @doc """
  A new still.fail device of the Group and the line its station connects
  with; `meta`, what else the device says (who made it, for which product).
  The token is in the line only, never kept.
  """
  def connect_line(group_id, tenant_id, meta \\ %{}, opts \\ []) when is_map(meta) do
    with {:ok, line, _device_id} <- connect_line_with_device(group_id, tenant_id, meta, opts) do
      {:ok, line}
    end
  end

  @doc false
  def connect_line_with_device(group_id, tenant_id, meta \\ %{}, opts \\ []) when is_map(meta) do
    with :ok <- StillfailStations.room_for(tenant_id, group_id, opts),
         {:ok, token} <-
           ConnectorTokens.create_group_connector_token(group_id, tenant_id, %{
             # (not pinned: the station says which still.fail workspace it is as it connects)
             "default_name" => "Monoid",
             "meta" => Map.merge(meta, %{"surface" => "comma", "device_kind" => "stillfail"})
           }) do
      case StillfailStations.register(tenant_id, group_id, token["device_id"], opts) do
        {:ok, _station} ->
          {:ok, "comma " <> token["server"] <> " " <> token["token"], token["device_id"]}

        {:error, _reason} = error ->
          _ = rollback_minted_device(tenant_id, group_id, token["device_id"])
          error
      end
    end
  end

  @doc """
  The line of a CFT Agent Swarm's Monoid station (`connect_line/4`). A Swarm
  connects one Monoid workspace: while its Group has a still.fail device, even
  one that never connected, a new line is refused with
  `:too_many_stillfail_stations`; removing the device makes room again.
  """
  def connect_swarm_line(group_id, tenant_id, meta) when is_map(meta),
    do: connect_line(group_id, tenant_id, meta, max: @swarm_stations)

  @doc """
  Same as `connect_swarm_line/3`, returning `{:ok, %{"line" => line, "device_id" => device_id}}`
  so clients can bind automatic takeover strictly to the station minted by this session.
  """
  @spec connect_swarm_line_with_device(String.t(), String.t(), map()) ::
          {:ok, map()} | {:error, term()}
  def connect_swarm_line_with_device(group_id, tenant_id, meta) when is_map(meta) do
    with {:ok, line, device_id} <-
           connect_line_with_device(group_id, tenant_id, meta, max: @swarm_stations) do
      {:ok, %{"line" => line, "device_id" => device_id}}
    end
  end

  @doc """
  Registers a client-generated SHA-256 `token_hash` for a CFT Agent Swarm's
  Monoid station without minting or returning a plaintext token.

  CAS semantics via `replace_device_id`:
    * When `replace_device_id` is `nil`, the Swarm must currently have **0**
      still.fail directory rows (so a delayed older offer can never overwrite a
      newer registration that already landed).
    * When `replace_device_id` is a non-empty string, that exact device must be
      the Swarm's sole row, owned (`source_group_id == nil`), unclaimed
      (`workspace_id == nil`), and `pending_unpaired?`. The new token is
      registered first and the directory row is replaced atomically under the
      Group's advisory lock (cleaning up the replaced credentials only after
      commit).
  """
  @spec attach_swarm_token_hash(String.t(), String.t(), String.t(), map(), String.t() | nil) ::
          {:ok, map()} | {:error, term()}
  def attach_swarm_token_hash(
        group_id,
        tenant_id,
        token_hash,
        meta \\ %{},
        replace_device_id \\ nil
      )

  def attach_swarm_token_hash(group_id, tenant_id, token_hash, meta, replace_device_id)
      when is_binary(group_id) and is_binary(tenant_id) and is_binary(token_hash) and
             is_map(meta) and (is_nil(replace_device_id) or is_binary(replace_device_id)) do
    normalized_replace =
      case replace_device_id do
        nil ->
          nil

        id ->
          case String.trim(id) do
            "" -> nil
            trimmed -> trimmed
          end
      end

    if ConnectorTokens.valid_token_hash?(token_hash) do
      with {:ok, replace_plan} <-
             inspect_replaceable_swarm_registration(tenant_id, group_id, normalized_replace),
           {:ok, registered} <-
             ConnectorTokens.register_group_connector_token_hash(
               group_id,
               tenant_id,
               token_hash,
               %{
                 "default_name" => "Monoid",
                 "meta" => Map.merge(meta, %{"surface" => "comma", "device_kind" => "stillfail"})
               }
             ) do
        commit_result =
          case replace_plan do
            :none ->
              StillfailStations.register(
                tenant_id,
                group_id,
                registered["device_id"],
                max: @swarm_stations
              )

            {:replace, old_device_id} ->
              StillfailStations.replace_unclaimed_and_register(
                tenant_id,
                group_id,
                old_device_id,
                registered["device_id"],
                fn row ->
                  verify_pending_unpaired(tenant_id, group_id, row, :too_many_stillfail_stations)
                end
              )
          end

        case commit_result do
          {:ok, _station} ->
            case replace_plan do
              {:replace, old_device_id} ->
                case rollback_minted_device(tenant_id, group_id, old_device_id) do
                  :ok ->
                    :ok

                  {:error, reason} ->
                    Logger.warning(
                      "stillfail_devices_replaced_credential_cleanup_failed group_id=#{group_id} old_device_id=#{old_device_id} reason=#{inspect(reason)}"
                    )
                end

              :none ->
                :ok
            end

            {:ok,
             %{
               "server" => registered["server"],
               "device_id" => registered["device_id"]
             }}

          {:error, _reason} = error ->
            _ = rollback_minted_device(tenant_id, group_id, registered["device_id"])
            error
        end
      end
    else
      {:error, :invalid_token_hash}
    end
  end

  def attach_swarm_token_hash(_group_id, _tenant_id, _token_hash, _meta, _replace_device_id),
    do: {:error, :invalid_token_hash}

  defp inspect_replaceable_swarm_registration(tenant_id, group_id, expected_replace_id) do
    with {:ok, rows} <- StillfailStations.list_stations(tenant_id, group_id) do
      case {expected_replace_id, rows} do
        {nil, []} ->
          {:ok, :none}

        {nil, _non_empty} ->
          {:error, :too_many_stillfail_stations}

        {expected_id,
         [
           %StillfailStations.Station{
             source_group_id: nil,
             workspace_id: nil,
             device_id: expected_id
           } = row
         ]} ->
          case verify_pending_unpaired(tenant_id, group_id, row, :too_many_stillfail_stations) do
            :ok -> {:ok, {:replace, expected_id}}
            {:error, _} = error -> error
          end

        _other ->
          {:error, :too_many_stillfail_stations}
      end
    end
  end

  defp verify_pending_unpaired(tenant_id, group_id, row, busy_error) do
    case Registry.get_device(tenant_id, group_id, row.device_id) do
      {:ok, device} ->
        if stillfail?(device) and pending_unpaired?(row, device),
          do: :ok,
          else: {:error, busy_error}

      {:error, :not_found} ->
        :ok

      {:error, _} = error ->
        error
    end
  end

  @doc """
  Removes a single owned, unclaimed, never-connected still.fail registration
  (`device_id`) without affecting connected, claimed, or shared stations.
  Returns `{:error, :already_connected}` if the station is already connected,
  has claimed a workspace, or is shared.
  """
  @spec cancel_pending(String.t(), String.t()) ::
          :ok | {:error, :not_found | :already_connected | term()}
  def cancel_pending(group_id, device_id) when is_binary(group_id) and is_binary(device_id) do
    with {:ok, tenant_id} <- tenant_for_group(group_id),
         {:ok, :removed} <-
           StillfailStations.remove_unclaimed_owned(
             tenant_id,
             group_id,
             device_id,
             fn row -> verify_pending_unpaired(tenant_id, group_id, row, :already_connected) end
           ),
         :ok <- rollback_minted_device(tenant_id, group_id, device_id) do
      :ok
    end
  end

  def cancel_pending(_group_id, _device_id), do: {:error, :not_found}

  @doc """
  Whether the Group has at least one still.fail device registered in its
  Postgres candidate directory (zero S3 reads).
  """
  @spec exists?(String.t()) :: {:ok, boolean()} | {:error, term()}
  def exists?(group_id) when is_binary(group_id) do
    with {:ok, tenant_id} <- tenant_for_group(group_id) do
      StillfailStations.exists_in_group?(tenant_id, group_id)
    end
  end

  def exists?(_group_id), do: {:error, :invalid_group_id}

  @doc """
  Whether the Group has at least one paired still.fail station with a claimed
  Monoid `workspace_id` (indexed Postgres check, zero S3 reads).
  """
  @spec has_claimed_workspace?(String.t()) :: {:ok, boolean()} | {:error, term()}
  def has_claimed_workspace?(group_id) when is_binary(group_id) do
    with {:ok, tenant_id} <- tenant_for_group(group_id) do
      StillfailStations.has_claimed_workspace?(tenant_id, group_id)
    end
  end

  def has_claimed_workspace?(_group_id), do: {:error, :invalid_group_id}

  @doc """
  The Group's still.fail devices: id, name (what its station called itself
  as it connected: its still.fail workspace and its own name; nil before it
  first connected), its still.fail workspace's id (nil before it first
  connected), whether connected now, when last connected, whether shared from
  another Group (`shared`, `source_group_id`), and the models its Tasks may
  run (`task_models`, by runtime).
  """
  def list(group_id) when is_binary(group_id) do
    with {:ok, entries} <- list_entries(group_id) do
      {:ok,
       Enum.map(entries, fn {device, source_group_id} -> public(device, source_group_id) end)}
    end
  end

  @doc """
  Bounded list of the Group's still.fail devices (`{:ok, stations, false}`).
  Backed by the bounded Postgres directory plus exact-key Device reads, so it
  never truncates behind unrelated Group devices.
  """
  def first_page(group_id) when is_binary(group_id) do
    with {:ok, stations} <- list(group_id) do
      {:ok, stations, false}
    end
  end

  @doc """
  Exact single-device lookup for a still.fail station in `group_id` (owned or
  shared). Checks the Postgres directory first, then verifies the authoritative
  Device record under its owning Group with a single key read.
  """
  @spec get(String.t(), String.t()) :: {:ok, map()} | {:error, :not_found} | {:error, term()}
  def get(group_id, device_id) when is_binary(group_id) and is_binary(device_id) do
    with {:ok, tenant_id} <- tenant_for_group(group_id),
         {:ok, %StillfailStations.Station{source_group_id: source_group_id}} <-
           StillfailStations.get_in_group(tenant_id, group_id, device_id),
         owner_group = source_group_id || group_id,
         {:ok, device} <- Registry.get_device(tenant_id, owner_group, device_id),
         true <- stillfail?(device) do
      {:ok, public(device, source_group_id)}
    else
      {:ok, nil} -> {:error, :not_found}
      false -> {:error, :not_found}
      {:error, _} = error -> error
    end
  end

  def get(_group_id, _device_id), do: {:error, :not_found}

  @doc """
  Resolves the owning Group of `(tenant_id, group_id, device_id)`. When
  `group_id` holds a shared link to a still.fail station owned by another Group
  in the same tenant, returns `source_group_id`; otherwise returns `group_id`.
  """
  @spec owner_group(String.t(), String.t(), String.t()) :: String.t()
  def owner_group(tenant_id, group_id, device_id)
      when is_binary(tenant_id) and is_binary(group_id) and is_binary(device_id) do
    case StillfailStations.owner_group(tenant_id, group_id, device_id) do
      {:ok, owner} when is_binary(owner) and owner != "" -> owner
      _ -> group_id
    end
  end

  def owner_group(_tenant_id, group_id, _device_id), do: group_id

  @doc """
  Links `target_group_id` to an existing owned still.fail station `(tenant_id,
  source_group_id, device_id)` in the same tenant, subject to the single-Swarm
  station cap (`max: #{@swarm_stations}`).
  """
  @spec link_swarm_station(String.t(), String.t(), String.t(), String.t()) ::
          {:ok, map()} | {:error, term()}
  def link_swarm_station(tenant_id, target_group_id, source_group_id, device_id)
      when is_binary(tenant_id) and is_binary(target_group_id) and is_binary(source_group_id) and
             is_binary(device_id) do
    with {:ok, ^tenant_id} <- tenant_for_group(target_group_id),
         {:ok, ^tenant_id} <- tenant_for_group(source_group_id),
         {:ok, %StillfailStations.Station{source_group_id: nil}} <-
           StillfailStations.get_in_group(tenant_id, source_group_id, device_id),
         {:ok, device} <- Registry.get_device(tenant_id, source_group_id, device_id),
         true <- stillfail?(device) || {:error, :not_found},
         {:ok, _linked} <-
           StillfailStations.link_shared(
             tenant_id,
             target_group_id,
             source_group_id,
             device_id,
             get_in(device, ["meta", "stillfail_workspace"]),
             max: @swarm_stations
           ) do
      {:ok, public(device, source_group_id)}
    else
      {:ok, %StillfailStations.Station{}} -> {:error, :source_not_owned}
      {:ok, nil} -> {:error, :not_found}
      {:ok, _other_tenant} -> {:error, :cross_tenant}
      {:error, :source_not_found} -> {:error, :not_found}
      {:error, _} = error -> error
    end
  end

  def link_swarm_station(_tenant_id, _target_group_id, _source_group_id, _device_id),
    do: {:error, :invalid_group_id}

  @doc """
  Bounded list of all owned (`source_group_id IS NULL`) still.fail stations
  across `tenant_id`, hydrated with live Registry status and workspace metadata.
  """
  @spec list_tenant_owned(String.t(), keyword()) :: {:ok, [map()]} | {:error, term()}
  def list_tenant_owned(tenant_id, opts \\ []) when is_binary(tenant_id) do
    with {:ok, rows} <- StillfailStations.list_owned_by_tenant(tenant_id, opts) do
      Enum.reduce_while(rows, {:ok, []}, fn row, {:ok, acc} ->
        case Registry.get_device(tenant_id, row.group_id, row.device_id) do
          {:ok, device} ->
            if stillfail?(device) and not pending_unpaired?(row, device) do
              {:cont, {:ok, [tenant_owned_item(row, device) | acc]}}
            else
              {:cont, {:ok, acc}}
            end

          {:error, :not_found} ->
            {:cont, {:ok, acc}}

          {:error, reason} ->
            {:halt, {:error, reason}}
        end
      end)
      |> case do
        {:ok, items} -> {:ok, Enum.reverse(items)}
        {:error, _} = error -> error
      end
    end
  end

  @doc """
  Reads the Group's still.fail devices once and projects the metadata maps
  used by proactive reconciliation (`owner_emails`, `owner_active_at`,
  `task_say_cas`, `task_read_file`).
  """
  @spec list_metadata(String.t()) ::
          {:ok,
           %{
             owner_emails: %{String.t() => String.t()},
             owner_active_at: %{String.t() => integer()},
             task_say_cas: %{String.t() => true},
             task_read_file: %{String.t() => true}
           }}
          | {:error, term()}
  def list_metadata(group_id) when is_binary(group_id) do
    with {:ok, devices} <- list_records(group_id) do
      {:ok, project_metadata(devices)}
    end
  end

  def list_metadata(_group_id),
    do: {:ok, %{owner_emails: %{}, owner_active_at: %{}, task_say_cas: %{}, task_read_file: %{}}}

  @doc """
  Bound still.fail owner email per device_id for the Group's still.fail
  stations (`%{device_id => normalized_email}`). Reads an explicit override in
  `meta.stillfail_owner_email` first, then the station-reported
  `meta.capabilities.stillfail_owner_email`.
  """
  def owner_emails_by_device(group_id) when is_binary(group_id) do
    case list_metadata(group_id) do
      {:ok, %{owner_emails: emails}} -> emails
      _ -> %{}
    end
  end

  def owner_emails_by_device(_group_id), do: %{}

  @doc """
  Last reported still.fail owner activity timestamp (Unix milliseconds) per
  connected still.fail device in the Group (`%{device_id => unix_ms}`).
  """
  def owner_active_at_by_device(group_id) when is_binary(group_id) do
    case list_metadata(group_id) do
      {:ok, %{owner_active_at: active}} -> active
      _ -> %{}
    end
  end

  def owner_active_at_by_device(_group_id), do: %{}

  @doc """
  Map of `device_id => true` for still.fail stations in the Group that declare
  atomic `task.say` card CAS (`capabilities.task_say_cas == 1`).
  """
  def task_say_cas_by_device(group_id) when is_binary(group_id) do
    case list_metadata(group_id) do
      {:ok, %{task_say_cas: cas}} -> cas
      _ -> %{}
    end
  end

  def task_say_cas_by_device(_group_id), do: %{}

  @doc """
  Map of `device_id => true` for still.fail stations in the Group that declare
  bounded chat attachment reads (`capabilities.task_read_file == 1`).
  """
  def task_read_file_by_device(group_id) when is_binary(group_id) do
    case list_metadata(group_id) do
      {:ok, %{task_read_file: read_file}} -> read_file
      _ -> %{}
    end
  end

  def task_read_file_by_device(_group_id), do: %{}

  @doc """
  Map of `device_id => true` for still.fail stations in the Group that run CFT
  Swarm work (CMFT v2: `capabilities.cmft_v2 == 1`, with per-chat MCP
  `capabilities.session_scoped_mcp == 1`).
  """
  def cmft_v2_by_device(group_id) when is_binary(group_id) do
    case list_records(group_id) do
      {:ok, devices} ->
        for device <- devices,
            caps = get_in(device, ["meta", "capabilities"]) || %{},
            caps["cmft_v2"] == 1 and caps["session_scoped_mcp"] == 1,
            into: %{},
            do: {device["device_id"], true}

      _ ->
        %{}
    end
  end

  def cmft_v2_by_device(_group_id), do: %{}

  @doc """
  Ensures a server-verified still.fail device has a directory row when it
  connects (covers devices minted before this release during rolling upgrade).
  When `require_registered: true` is passed, refuses with
  `{:error, :not_registered}` instead of creating a row.
  """
  def ensure_registered(tenant_id, group_id, device_id, opts \\ [])
      when is_binary(tenant_id) and is_binary(group_id) and is_binary(device_id) and
             is_list(opts) do
    if Keyword.get(opts, :require_registered, false) do
      case StillfailStations.get_in_group(tenant_id, group_id, device_id) do
        {:ok, %StillfailStations.Station{}} -> :ok
        {:ok, nil} -> {:error, :not_registered}
        {:error, _} = error -> error
      end
    else
      with {:ok, _station} <- StillfailStations.ensure(tenant_id, group_id, device_id), do: :ok
    end
  end

  @doc """
  Atomically binds `workspace` to `device_id` in `(tenant_id, group_id)`.
  When another live still.fail device of the Group already holds `workspace`,
  returns `{:error, {:workspace_held, holder_display_name}}`.
  """
  def claim_workspace(tenant_id, group_id, device_id, workspace, opts \\ [])
      when is_binary(tenant_id) and is_binary(group_id) and is_binary(device_id) and
             is_binary(workspace) and is_list(opts) do
    do_claim_workspace(tenant_id, group_id, device_id, workspace, opts, 1)
  end

  defp do_claim_workspace(tenant_id, group_id, device_id, workspace, opts, retries) do
    case StillfailStations.claim_workspace(tenant_id, group_id, device_id, workspace, opts) do
      {:ok, %{newly_claimed: newly_claimed}} ->
        {:ok, %{newly_claimed: newly_claimed}}

      {:error, {:workspace_held, holder_device_id}} when is_binary(holder_device_id) ->
        case Registry.get_device(tenant_id, group_id, holder_device_id) do
          {:ok, device} ->
            if stillfail?(device) do
              {:error, {:workspace_held, display_name_of(device)}}
            else
              {:error, {:workspace_held, "Monoid"}}
            end

          {:error, :not_found} when retries > 0 ->
            # Stale PG row whose S3 Device was already removed; clear and retry once.
            _ = StillfailStations.remove(holder_device_id)
            do_claim_workspace(tenant_id, group_id, device_id, workspace, opts, retries - 1)

          {:error, :not_found} ->
            {:error, {:workspace_held, "Monoid"}}

          {:error, reason} ->
            {:error, reason}
        end

      {:error, {:workspace_held, nil}} ->
        {:error, {:workspace_held, "Monoid"}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc "Releases a freshly claimed workspace if the handshake fails before `Registry.connect` completes."
  def release_workspace_claim(tenant_id, group_id, device_id, workspace)
      when is_binary(tenant_id) and is_binary(group_id) and is_binary(device_id) and
             is_binary(workspace) do
    StillfailStations.release_workspace_claim(tenant_id, group_id, device_id, workspace)
  end

  @doc """
  The record of the still.fail station a Connector run `view` is of, for the
  index pages it sends (`SalixStore.StillfailStations`); `:not_this_group`
  when the run's Device is not a still.fail one.
  """
  def station(%{tenant_id: tenant, group_id: group, device_id: device}) do
    with {:ok, record} <- Registry.get_device(tenant, group, device),
         true <- stillfail?(record) || {:error, :not_this_group} do
      StillfailStations.import_device(
        tenant,
        group,
        device,
        get_in(record, ["meta", "stillfail_workspace"])
      )
    else
      {:error, :not_found} -> {:error, :not_this_group}
      {:error, _reason} = error -> error
    end
  end

  @doc """
  Removes one still.fail station of the Group:
    * for a shared link (`source_group_id != nil`), unlinks the row in this
      Group only and leaves the owning Group's Device and credentials intact;
    * for an owned station, removes its Device, credentials, index rows, and
      cascades deletion of any shared links in other Groups.
  `{:error, :not_found}` for a device that is not one of them.
  """
  def remove(group_id, device_id) when is_binary(group_id) and is_binary(device_id) do
    with {:ok, tenant_id} <- tenant_for_group(group_id),
         {:ok, row} <- StillfailStations.get_in_group(tenant_id, group_id, device_id) do
      case row do
        %StillfailStations.Station{source_group_id: source} when is_binary(source) ->
          case StillfailStations.remove_in_group(tenant_id, group_id, device_id) do
            {:ok, _} -> :ok
            {:error, _} = error -> error
          end

        _owned_or_unindexed ->
          case Registry.get_device(tenant_id, group_id, device_id) do
            {:ok, device} ->
              if stillfail?(device) do
                ConnectorTokens.remove_device(device)
              else
                {:error, :not_found}
              end

            {:error, :not_found} when not is_nil(row) ->
              case StillfailStations.remove_in_group(tenant_id, group_id, device_id) do
                {:ok, _} -> :ok
                {:error, _} = error -> error
              end

            {:error, _} = error ->
              error
          end
      end
    end
  end

  @doc """
  Removes every still.fail station of the Group: shared links are only unlinked
  (preserving their owning Group's Device), while owned stations have their
  credentials, statistics, and any downstream shared links removed.
  """
  def remove_all(group_id) when is_binary(group_id) do
    with {:ok, tenant_id} <- tenant_for_group(group_id),
         {:ok, rows} <- StillfailStations.list_stations(tenant_id, group_id),
         :ok <- remove_indexed_stations(tenant_id, group_id, rows),
         handled_ids = Enum.map(rows, & &1.device_id),
         {:ok, extra_devices} <-
           list_unindexed_stillfail_devices(tenant_id, group_id, handled_ids) do
      Enum.reduce_while(extra_devices, :ok, fn device, :ok ->
        case ConnectorTokens.remove_device(device) do
          :ok -> {:cont, :ok}
          {:error, _} = error -> {:halt, error}
        end
      end)
    end
  end

  defp remove_indexed_stations(tenant_id, group_id, rows) do
    Enum.reduce_while(rows, :ok, fn row, :ok ->
      case row do
        %StillfailStations.Station{source_group_id: source, device_id: device_id}
        when is_binary(source) ->
          case StillfailStations.remove_in_group(tenant_id, group_id, device_id) do
            {:ok, _} -> {:cont, :ok}
            {:error, :not_found} -> {:cont, :ok}
            {:error, _} = error -> {:halt, error}
          end

        %StillfailStations.Station{device_id: device_id} ->
          case Registry.get_device(tenant_id, group_id, device_id) do
            {:ok, device} ->
              if stillfail?(device) do
                case ConnectorTokens.remove_device(device) do
                  :ok -> {:cont, :ok}
                  {:error, _} = error -> {:halt, error}
                end
              else
                _ = StillfailStations.remove_in_group(tenant_id, group_id, device_id)
                {:cont, :ok}
              end

            {:error, :not_found} ->
              _ = StillfailStations.remove_in_group(tenant_id, group_id, device_id)
              {:cont, :ok}

            {:error, _} = error ->
              {:halt, error}
          end
      end
    end)
  end

  defp list_unindexed_stillfail_devices(tenant_id, group_id, handled_ids) do
    handled = MapSet.new(handled_ids)
    prefix = Keys.ctl_group_devices_prefix(tenant_id, group_id)

    with {:ok, keys} <- list_non_sandbox_device_keys(prefix, nil, []) do
      Enum.reduce_while(keys, {:ok, []}, fn %{key: key}, {:ok, acc} ->
        device_id = key |> String.replace_prefix(prefix, "") |> String.trim_trailing(".json")

        if MapSet.member?(handled, device_id) do
          {:cont, {:ok, acc}}
        else
          case Registry.get_device(tenant_id, group_id, device_id) do
            {:ok, device} ->
              if stillfail?(device),
                do: {:cont, {:ok, [device | acc]}},
                else: {:cont, {:ok, acc}}

            {:error, :not_found} ->
              {:cont, {:ok, acc}}

            {:error, reason} ->
              {:halt, {:error, reason}}
          end
        end
      end)
      |> case do
        {:ok, records} -> {:ok, Enum.reverse(records)}
        error -> error
      end
    end
  end

  defp list_non_sandbox_device_keys(prefix, start_after, acc) do
    sandbox_prefix = prefix <> @coding_sandbox_prefix
    sandbox_end = prefix <> @coding_sandbox_end

    opts =
      [max_keys: 1000]
      |> then(fn o -> if start_after, do: Keyword.put(o, :start_after, start_after), else: o end)

    with {:ok, %{objects: objects, next: next}} <- S3.list(prefix, opts) do
      {before_sbx, from_sbx} =
        Enum.split_while(objects, &(not String.starts_with?(&1.key, sandbox_prefix)))

      case from_sbx do
        [] ->
          acc = Enum.reverse(before_sbx, acc)

          if is_nil(next) or before_sbx == [],
            do: {:ok, Enum.reverse(acc)},
            else: list_non_sandbox_device_keys(prefix, List.last(before_sbx).key, acc)

        _hit_sandbox ->
          after_sbx = Enum.drop_while(from_sbx, &String.starts_with?(&1.key, sandbox_prefix))
          acc = Enum.reverse(before_sbx ++ after_sbx, acc)

          cond do
            after_sbx != [] and not is_nil(next) ->
              list_non_sandbox_device_keys(prefix, List.last(after_sbx).key, acc)

            after_sbx != [] ->
              {:ok, Enum.reverse(acc)}

            is_nil(next) ->
              {:ok, Enum.reverse(acc)}

            true ->
              list_non_sandbox_device_keys(prefix, sandbox_end, acc)
          end
      end
    end
  end

  @doc false
  def stillfail?(device), do: get_in(device, ["meta", "device_kind"]) == "stillfail"

  defp list_records(group_id) do
    with {:ok, entries} <- list_entries(group_id) do
      {:ok, Enum.map(entries, &elem(&1, 0))}
    end
  end

  defp list_entries(group_id) do
    with {:ok, tenant_id} <- tenant_for_group(group_id),
         {:ok, rows} <- StillfailStations.list_stations(tenant_id, group_id) do
      hydrate_candidates(tenant_id, group_id, rows)
    end
  end

  defp hydrate_candidates(tenant_id, group_id, rows) do
    Enum.reduce_while(rows, {:ok, []}, fn row, {:ok, acc} ->
      owner_group = row.source_group_id || group_id

      case Registry.get_device(tenant_id, owner_group, row.device_id) do
        {:ok, device} ->
          if stillfail?(device),
            do: {:cont, {:ok, [{device, row.source_group_id} | acc]}},
            else: {:cont, {:ok, acc}}

        {:error, :not_found} ->
          {:cont, {:ok, acc}}

        {:error, reason} ->
          {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, records} -> {:ok, Enum.reverse(records)}
      {:error, _} = error -> error
    end
  end

  defp project_metadata(devices) do
    Enum.reduce(
      devices,
      %{owner_emails: %{}, owner_active_at: %{}, task_say_cas: %{}, task_read_file: %{}},
      fn device, acc ->
        id = device["device_id"]
        email = owner_email(device)
        active_ts = if device["status"] == "connected", do: owner_active_at(device), else: nil
        caps = get_in(device, ["meta", "capabilities"]) || %{}

        acc
        |> then(fn m ->
          if is_binary(email), do: put_in(m, [:owner_emails, id], email), else: m
        end)
        |> then(fn m ->
          if is_integer(active_ts), do: put_in(m, [:owner_active_at, id], active_ts), else: m
        end)
        |> then(fn m ->
          if caps["task_say_cas"] == 1, do: put_in(m, [:task_say_cas, id], true), else: m
        end)
        |> then(fn m ->
          if caps["task_read_file"] == 1, do: put_in(m, [:task_read_file, id], true), else: m
        end)
      end
    )
  end

  defp public(device, source_group_id) do
    %{
      "id" => device["device_id"],
      "name" =>
        if(device["connected_at"],
          do: device["display_name"] || get_in(device, ["meta", "name"])
        ),
      "workspace_id" => get_in(device, ["meta", "stillfail_workspace"]),
      "connected" => device["status"] == "connected",
      "connected_at" => device["connected_at"],
      "shared" => is_binary(source_group_id),
      "source_group_id" => source_group_id,
      "task_models" => task_models(get_in(device, ["meta", "capabilities", "task_models"])),
      "workspace" => workspace(get_in(device, ["meta", "capabilities", "stillfail_workspace"]))
    }
    |> maybe_put_owner_email(owner_email(device))
    |> maybe_put_owner_active_at(owner_active_at(device))
  end

  defp pending_unpaired?(row, device) do
    device["status"] != "connected" and is_nil(device["connected_at"]) and
      is_nil(get_in(device, ["meta", "stillfail_workspace"])) and is_nil(row.workspace_id)
  end

  defp tenant_owned_item(row, device) do
    ws = workspace(get_in(device, ["meta", "capabilities", "stillfail_workspace"]))

    station_name =
      (ws && ws["station"]) ||
        if(device["connected_at"],
          do: device["display_name"] || get_in(device, ["meta", "name"])
        )

    %{
      "group_id" => row.group_id,
      "device_id" => device["device_id"],
      "workspace_id" => get_in(device, ["meta", "stillfail_workspace"]) || row.workspace_id,
      "workspace_name" => (ws && ws["name"]) || station_name,
      "station_name" => station_name,
      "connected" => device["status"] == "connected",
      "connected_at" => device["connected_at"],
      "last_seen_at" => device["last_seen_at"] || device["connected_at"],
      "workspace" => ws,
      "task_models" => task_models(get_in(device, ["meta", "capabilities", "task_models"]))
    }
  end

  defp display_name_of(device) do
    device["display_name"] || get_in(device, ["meta", "name"]) || "Monoid"
  end

  defp rollback_minted_device(tenant_id, group_id, device_id) do
    case Registry.get_device(tenant_id, group_id, device_id) do
      {:ok, device} -> ConnectorTokens.remove_device(device)
      {:error, :not_found} -> :ok
      {:error, _} = error -> error
    end
  end

  defp tenant_for_group(group_id) do
    if Ids.valid_group_id?(group_id) do
      {:ok, Ids.tenant_id_from_group!(group_id)}
    else
      {:error, :invalid_group_id}
    end
  end

  defp maybe_put_owner_email(map, nil), do: map
  defp maybe_put_owner_email(map, email), do: Map.put(map, "owner_email", email)

  defp maybe_put_owner_active_at(map, nil), do: map
  defp maybe_put_owner_active_at(map, ts), do: Map.put(map, "owner_active_at", ts)

  defp owner_email(device) do
    normalize_email(get_in(device, ["meta", "stillfail_owner_email"])) ||
      normalize_email(get_in(device, ["meta", "capabilities", "stillfail_owner_email"]))
  end

  defp owner_active_at(device) do
    case get_in(device, ["meta", "capabilities", "stillfail_owner_active_at"]) do
      ts when is_integer(ts) and ts > 0 -> ts
      _ -> nil
    end
  end

  defp normalize_email(value) when is_binary(value) do
    email = value |> String.trim() |> String.downcase()

    if byte_size(email) <= 200 and Regex.match?(~r/^[^\s@]+@[^\s@]+$/, email),
      do: email,
      else: nil
  end

  defp normalize_email(_value), do: nil

  @workspace_text 200

  defp workspace(%{"name" => name} = said) when is_binary(name) and name != "" do
    stations = said["stations"]

    %{
      "name" => String.slice(name, 0, @workspace_text),
      "emoji" => text(said["emoji"], 16),
      "station" => text(said["station"], @workspace_text),
      "station_count" => if(is_list(stations), do: length(stations))
    }
    |> then(&if(is_list(stations), do: Map.put(&1, "stations", stations(stations)), else: &1))
  end

  defp workspace(_said), do: nil

  # The workspace's stations as it said them, a Task's `runs_on.station` names
  # one by id: each with an id and a name, the first of an id kept, at most as
  # many as a Monoid workspace has.
  @workspace_stations 64

  defp stations(said) do
    said
    |> Enum.flat_map(fn
      %{"id" => id, "name" => name} when is_binary(id) and is_binary(name) ->
        case {text(String.trim(id), @workspace_text), text(String.trim(name), @workspace_text)} do
          {id, name} when is_binary(id) and is_binary(name) -> [%{"id" => id, "name" => name}]
          _blank -> []
        end

      _other ->
        []
    end)
    |> Enum.uniq_by(& &1["id"])
    |> Enum.take(@workspace_stations)
  end

  defp text(value, most) when is_binary(value) and value != "", do: String.slice(value, 0, most)
  defp text(_value, _most), do: nil

  defp task_models(models) when is_map(models) do
    for {runtime, ids} <- models, is_binary(runtime), into: %{} do
      {runtime, for(id <- List.wrap(ids), is_binary(id), do: id)}
    end
  end

  defp task_models(_models), do: %{}
end
