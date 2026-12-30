defmodule SalixStore.StationVMMLease do
  @moduledoc """
  PostgreSQL-backed cluster lease ownership for embedded `station_vmm` hosts
  connected over `SalixWeb.ConnectorSocket`.

  Every takeover atomically increments `station_vmm_epoch` under a row lock on
  `agent_vmm_registrations` and sets a bounded `station_vmm_lease_expires_at`.
  Renewals and releases are fenced by exact `station_vmm_epoch`, so stale
  sockets disconnecting or crashing on another node can never delete a newer
  generation's lease.
  """

  import Ecto.Query
  require Logger

  alias SalixStore.AgentVMM.Registration
  alias SalixStore.{AgentVMMRegistrations, Compute, Repo}

  @default_lease_ttl_ms 60_000
  @min_lease_ttl_ms 1_000
  @max_lease_ttl_ms 300_000
  @authorization_ttl_seconds 7 * 86_400

  @type lease :: %{
          registration_id: String.t(),
          station_id: String.t(),
          env_id: String.t(),
          owner_node: String.t(),
          connector_run_id: String.t() | nil,
          tenant_id: String.t() | nil,
          group_id: String.t() | nil,
          device_id: String.t() | nil,
          capabilities: map(),
          epoch: pos_integer(),
          lease_expires_at: DateTime.t(),
          registered_at_ms: integer()
        }

  @spec default_lease_ttl_ms() :: pos_integer()
  def default_lease_ttl_ms do
    case SystemsRuntime.get_env(:salix_store, :station_vmm_lease_ttl_ms, @default_lease_ttl_ms) do
      ms when is_integer(ms) and ms in @min_lease_ttl_ms..@max_lease_ttl_ms -> ms
      _ -> @default_lease_ttl_ms
    end
  end

  @doc """
  Pure in-memory check for whether an already-loaded `Registration` struct
  currently holds a ready, enabled, authorized, unexpired `station_vmm` lease.
  """
  @spec active_lease?(Registration.t() | nil, DateTime.t()) :: boolean()
  def active_lease?(registration, now \\ SystemsClock.utc_now())

  def active_lease?(%Registration{} = reg, %DateTime{} = now) do
    reg.status == "ready" and
      reg.desired_enabled == true and
      match?(%DateTime{}, reg.authorization_expires_at) and
      DateTime.compare(reg.authorization_expires_at, now) == :gt and
      is_binary(reg.station_vmm_station_id) and reg.station_vmm_station_id != "" and
      is_binary(reg.station_vmm_env_id) and reg.station_vmm_env_id != "" and
      is_binary(reg.station_vmm_owner_node) and reg.station_vmm_owner_node != "" and
      is_integer(reg.station_vmm_epoch) and reg.station_vmm_epoch > 0 and
      match?(%DateTime{}, reg.station_vmm_lease_expires_at) and
      DateTime.compare(reg.station_vmm_lease_expires_at, now) == :gt
  end

  def active_lease?(_, _), do: false

  @spec acquire_lease(String.t() | nil, map(), keyword()) :: {:ok, lease()} | {:error, atom()}
  def acquire_lease(registration_id, attrs, opts \\ [])
      when (is_binary(registration_id) or is_nil(registration_id)) and is_map(attrs) and
             is_list(opts) do
    station_id = Map.get(attrs, :station_id)
    env_id = Map.get(attrs, :env_id)
    owner_node = Map.get(attrs, :owner_node, to_string(node()))
    connector_run_id = Map.get(attrs, :connector_run_id)
    tenant_id = Map.get(attrs, :tenant_id)
    group_id = Map.get(attrs, :group_id)
    device_id = normalize_optional_string(Map.get(attrs, :device_id))
    user_id = normalize_optional_string(Map.get(attrs, :user_id))
    environment_id = normalize_optional_string(Map.get(attrs, :environment_id))

    auto_register? =
      Keyword.get(opts, :auto_register, Map.get(attrs, :auto_register, false)) == true

    capabilities = normalize_capabilities(Map.get(attrs, :capabilities))
    now = Keyword.get(opts, :now, SystemsClock.utc_now())
    lease_ttl_ms = resolve_ttl_ms(Keyword.get(opts, :lease_ttl_ms))
    reg_id = normalize_optional_string(registration_id)

    cond do
      is_nil(reg_id) and not auto_register? ->
        {:error, :invalid_registration_id}

      not valid_station_id?(station_id) ->
        {:error, :invalid_station_id}

      not is_binary(env_id) or env_id == "" ->
        {:error, :invalid_env_id}

      not is_binary(owner_node) or owner_node == "" ->
        {:error, :invalid_owner_node}

      not is_binary(tenant_id) or tenant_id == "" ->
        {:error, :invalid_scope}

      not is_binary(group_id) or group_id == "" ->
        {:error, :invalid_scope}

      true ->
        normalized_station_id = String.downcase(station_id)
        resolved_device_id = device_id || normalized_station_id
        expires_at = DateTime.add(now, lease_ttl_ms, :millisecond)
        auth_expires_at = DateTime.add(now, @authorization_ttl_seconds, :second)

        case Repo.transaction(fn ->
               if auto_register? do
                 lock_key = "station-vmm-register:#{tenant_id}:#{group_id}:#{resolved_device_id}"
                 Repo.query!("SELECT pg_advisory_xact_lock(hashtext($1))", [lock_key])
               end

               reg =
                 lookup_registration_for_update(
                   reg_id,
                   auto_register?,
                   tenant_id,
                   group_id,
                   resolved_device_id
                 )

               cond do
                 is_nil(reg) and not auto_register? ->
                   Repo.rollback(:registration_not_found)

                 is_nil(reg) and auto_register? ->
                   insert_auto_registration!(%{
                     registration_id: reg_id || new_registration_id(),
                     tenant_id: tenant_id,
                     group_id: group_id,
                     device_id: resolved_device_id,
                     user_id: user_id,
                     environment_id: environment_id,
                     station_id: normalized_station_id,
                     env_id: env_id,
                     owner_node: owner_node,
                     connector_run_id: connector_run_id,
                     capabilities: capabilities,
                     expires_at: expires_at,
                     auth_expires_at: auth_expires_at,
                     now: now
                   })

                 reg.status == "revoked" ->
                   Repo.rollback(:registration_revoked)

                 reg.status != "ready" ->
                   Repo.rollback(:registration_not_ready)

                 reg.desired_enabled != true ->
                   Repo.rollback(:registration_disabled)

                 reg.tenant_id != tenant_id ->
                   Repo.rollback(:tenant_mismatch)

                 reg.group_id != group_id ->
                   Repo.rollback(:group_mismatch)

                 auto_register? and is_binary(reg.station_vmm_station_id) and
                   reg.station_vmm_station_id != "" and
                     reg.station_vmm_station_id != normalized_station_id ->
                   Repo.rollback(:device_mismatch)

                 auto_register? and is_binary(reg.authorizing_subject_id) and
                   reg.authorizing_subject_id != "" and is_binary(user_id) and
                     reg.authorizing_subject_id != user_id ->
                   Repo.rollback(:user_mismatch)

                 true ->
                   new_epoch = (reg.station_vmm_epoch || 0) + 1

                   target_env =
                     cond do
                       is_binary(reg.environment_id) and reg.environment_id != "" ->
                         Repo.one(
                           from(e in Compute.Environment,
                             where:
                               e.id == ^reg.environment_id and e.tenant_id == ^tenant_id and
                                 e.desired_state == "ready",
                             limit: 1
                           )
                         )

                       auto_register? ->
                         resolve_auto_environment(tenant_id, group_id, environment_id)

                       true ->
                         nil
                     end

                   updates =
                     [
                       connected: true,
                       authorization_expires_at: auth_expires_at,
                       station_vmm_station_id: normalized_station_id,
                       station_vmm_env_id: env_id,
                       station_vmm_owner_node: owner_node,
                       station_vmm_connector_run_id: connector_run_id,
                       station_vmm_capabilities: capabilities,
                       station_vmm_epoch: new_epoch,
                       station_vmm_lease_expires_at: expires_at,
                       updated_at: now
                     ]
                     |> maybe_put_field(:device_id, reg.device_id, resolved_device_id)
                     |> maybe_put_field(
                       :authorizing_subject_id,
                       reg.authorizing_subject_id,
                       user_id
                     )
                     |> maybe_put_field(
                       :environment_id,
                       reg.environment_id,
                       target_env && target_env.id
                     )

                   {1, _} =
                     Repo.update_all(
                       from(r in Registration, where: r.id == ^reg.id),
                       set: updates
                     )

                   maybe_ensure_provider_binding(target_env, reg.id)

                   %{
                     registration_id: reg.id,
                     station_id: normalized_station_id,
                     env_id: env_id,
                     owner_node: owner_node,
                     connector_run_id: connector_run_id,
                     tenant_id: reg.tenant_id,
                     group_id: reg.group_id,
                     device_id: reg.device_id || resolved_device_id,
                     capabilities: capabilities,
                     epoch: new_epoch,
                     lease_expires_at: expires_at,
                     registered_at_ms: DateTime.to_unix(now, :millisecond)
                   }
               end
             end) do
          {:ok, lease} ->
            ensure_initial_workload_safely(lease.registration_id)
            {:ok, lease}

          {:error, reason} ->
            {:error, reason}
        end
    end
  rescue
    _ -> {:error, :unavailable}
  end

  @spec renew_lease(String.t(), pos_integer(), keyword()) ::
          {:ok, DateTime.t()} | {:error, atom()}
  def renew_lease(registration_id, epoch, opts \\ [])
      when is_binary(registration_id) and is_integer(epoch) and epoch > 0 and is_list(opts) do
    now = Keyword.get(opts, :now, SystemsClock.utc_now())
    lease_ttl_ms = resolve_ttl_ms(Keyword.get(opts, :lease_ttl_ms))
    expires_at = DateTime.add(now, lease_ttl_ms, :millisecond)
    auth_expires_at = DateTime.add(now, @authorization_ttl_seconds, :second)

    {updated, _} =
      Repo.update_all(
        from(r in Registration,
          where:
            r.id == ^registration_id and r.station_vmm_epoch == ^epoch and
              r.status == "ready" and r.desired_enabled == true and
              not is_nil(r.station_vmm_env_id) and not is_nil(r.station_vmm_owner_node)
        ),
        set: [
          station_vmm_lease_expires_at: expires_at,
          authorization_expires_at: auth_expires_at,
          updated_at: now
        ]
      )

    if updated == 1, do: {:ok, expires_at}, else: {:error, :stale_epoch}
  rescue
    _ -> {:error, :unavailable}
  end

  @spec release_lease(String.t(), pos_integer(), keyword()) :: :ok
  def release_lease(registration_id, epoch, opts \\ [])
      when is_binary(registration_id) and is_integer(epoch) and epoch > 0 and is_list(opts) do
    now = Keyword.get(opts, :now, SystemsClock.utc_now())

    Repo.update_all(
      from(r in Registration,
        where: r.id == ^registration_id and r.station_vmm_epoch == ^epoch,
        update: [
          set: [
            connected: fragment("? IS NOT NULL", r.current_gateway_instance_id),
            station_vmm_env_id: nil,
            station_vmm_owner_node: nil,
            station_vmm_connector_run_id: nil,
            station_vmm_lease_expires_at: nil,
            updated_at: ^now
          ]
        ]
      ),
      []
    )

    :ok
  rescue
    _ -> :ok
  end

  @spec lookup_active_lease(String.t(), keyword()) :: {:ok, lease()} | :error
  def lookup_active_lease(registration_id, opts \\ [])
      when is_binary(registration_id) and is_list(opts) do
    now = Keyword.get(opts, :now, SystemsClock.utc_now())

    case Repo.one(
           from(r in Registration,
             where:
               r.id == ^registration_id and r.status == "ready" and r.desired_enabled == true and
                 r.authorization_expires_at > ^now and
                 not is_nil(r.station_vmm_env_id) and not is_nil(r.station_vmm_owner_node) and
                 not is_nil(r.station_vmm_lease_expires_at) and
                 r.station_vmm_lease_expires_at > ^now,
             select: %{
               registration_id: r.id,
               station_id: r.station_vmm_station_id,
               env_id: r.station_vmm_env_id,
               owner_node: r.station_vmm_owner_node,
               connector_run_id: r.station_vmm_connector_run_id,
               tenant_id: r.tenant_id,
               group_id: r.group_id,
               device_id: r.device_id,
               capabilities: r.station_vmm_capabilities,
               epoch: r.station_vmm_epoch,
               lease_expires_at: r.station_vmm_lease_expires_at,
               updated_at: r.updated_at
             }
           )
         ) do
      nil ->
        :error

      row ->
        registered_at_ms =
          case row.updated_at do
            %DateTime{} = dt -> DateTime.to_unix(dt, :millisecond)
            _ -> DateTime.to_unix(now, :millisecond)
          end

        {:ok,
         row
         |> Map.delete(:updated_at)
         |> Map.put(:capabilities, row.capabilities || %{})
         |> Map.put(:registered_at_ms, registered_at_ms)}
    end
  rescue
    _ -> :error
  end

  @spec reap_expired_leases(pos_integer(), keyword()) :: {:ok, non_neg_integer()}
  def reap_expired_leases(limit \\ 64, opts \\ [])
      when is_integer(limit) and limit in 1..256 and is_list(opts) do
    now = Keyword.get(opts, :now, SystemsClock.utc_now())

    expired_ids =
      Repo.all(
        from(r in Registration,
          where:
            not is_nil(r.station_vmm_lease_expires_at) and
              r.station_vmm_lease_expires_at <= ^now,
          select: r.id,
          limit: ^limit
        )
      )

    if expired_ids == [] do
      {:ok, 0}
    else
      {count, _} =
        Repo.update_all(
          from(r in Registration,
            where:
              r.id in ^expired_ids and not is_nil(r.station_vmm_lease_expires_at) and
                r.station_vmm_lease_expires_at <= ^now,
            update: [
              set: [
                connected: fragment("? IS NOT NULL", r.current_gateway_instance_id),
                station_vmm_env_id: nil,
                station_vmm_owner_node: nil,
                station_vmm_connector_run_id: nil,
                station_vmm_lease_expires_at: nil,
                updated_at: ^now
              ]
            ]
          ),
          []
        )

      {:ok, count}
    end
  rescue
    _ -> {:ok, 0}
  end

  @spec valid_station_id?(term()) :: boolean()
  def valid_station_id?(id) when is_binary(id) do
    byte_size(id) == 64 and Regex.match?(~r/\A[0-9a-fA-F]{64}\z/, id)
  end

  def valid_station_id?(_), do: false

  defp resolve_ttl_ms(ms) when is_integer(ms) and ms in @min_lease_ttl_ms..@max_lease_ttl_ms,
    do: ms

  defp resolve_ttl_ms(_), do: default_lease_ttl_ms()

  defp normalize_capabilities(caps) when is_map(caps), do: caps
  defp normalize_capabilities(_), do: %{}

  defp normalize_optional_string(value) when is_binary(value) do
    trimmed = String.trim(value)
    if trimmed == "", do: nil, else: trimmed
  end

  defp normalize_optional_string(_), do: nil

  defp maybe_put_field(updates, _field, current, _candidate)
       when is_binary(current) and current != "",
       do: updates

  defp maybe_put_field(updates, field, _current, candidate)
       when is_binary(candidate) and candidate != "",
       do: Keyword.put(updates, field, candidate)

  defp maybe_put_field(updates, _field, _current, _candidate), do: updates

  defp lookup_registration_for_update(reg_id, auto_register?, tenant_id, group_id, device_id) do
    by_id =
      if is_binary(reg_id) do
        Repo.one(
          from(r in Registration,
            where: r.id == ^reg_id,
            lock: "FOR UPDATE"
          )
        )
      else
        nil
      end

    cond do
      not is_nil(by_id) ->
        by_id

      auto_register? ->
        Repo.one(
          from(r in Registration,
            where:
              r.tenant_id == ^tenant_id and r.group_id == ^group_id and
                r.device_id == ^device_id,
            order_by: [
              asc: fragment("CASE WHEN ? = 'revoked' THEN 1 ELSE 0 END", r.status),
              desc: r.updated_at,
              desc: r.id
            ],
            limit: 1,
            lock: "FOR UPDATE"
          )
        )

      true ->
        nil
    end
  end

  defp insert_auto_registration!(params) do
    env = resolve_auto_environment(params.tenant_id, params.group_id, params.environment_id)

    row = %Registration{
      id: params.registration_id,
      tenant_id: params.tenant_id,
      group_id: params.group_id,
      device_id: params.device_id,
      surface: "comma",
      environment_id: env && env.id,
      authorizing_subject_id: params.user_id,
      status: "ready",
      revision: 1,
      policy_revision: 1,
      desired_enabled: true,
      next_controller_sequence: 1,
      connected: true,
      authorization_expires_at: params.auth_expires_at,
      station_vmm_station_id: params.station_id,
      station_vmm_env_id: params.env_id,
      station_vmm_owner_node: params.owner_node,
      station_vmm_connector_run_id: params.connector_run_id,
      station_vmm_capabilities: params.capabilities,
      station_vmm_epoch: 1,
      station_vmm_lease_expires_at: params.expires_at,
      created_at: params.now,
      updated_at: params.now
    }

    inserted = Repo.insert!(row)
    maybe_ensure_provider_binding(env, inserted.id)

    %{
      registration_id: inserted.id,
      station_id: params.station_id,
      env_id: params.env_id,
      owner_node: params.owner_node,
      connector_run_id: params.connector_run_id,
      tenant_id: inserted.tenant_id,
      group_id: inserted.group_id,
      device_id: inserted.device_id,
      capabilities: params.capabilities,
      epoch: 1,
      lease_expires_at: params.expires_at,
      registered_at_ms: DateTime.to_unix(params.now, :millisecond)
    }
  end

  defp resolve_auto_environment(tenant_id, group_id, environment_id)
       when is_binary(environment_id) do
    Repo.one(
      from(e in Compute.Environment,
        where:
          e.id == ^environment_id and e.tenant_id == ^tenant_id and e.owner_id == ^group_id and
            e.desired_state == "ready",
        limit: 1
      )
    )
  end

  defp resolve_auto_environment(tenant_id, group_id, nil) do
    Repo.one(
      from(e in Compute.Environment,
        where:
          e.tenant_id == ^tenant_id and e.owner_id == ^group_id and e.desired_state == "ready",
        order_by: [desc: e.updated_at, desc: e.id],
        limit: 1
      )
    )
  end

  defp maybe_ensure_provider_binding(%Compute.Environment{} = env, registration_id) do
    case Compute.ensure_provider_binding(%{
           id:
             "provider_" <>
               Base.url_encode64(SystemsRuntime.Proc.random_bytes(18), padding: false),
           pool_id: env.pool_id,
           environment_id: env.id,
           provider: "agent_vmm",
           provider_ref: registration_id,
           generation: env.generation
         }) do
      {:ok, _binding} ->
        :ok

      {:error, reason} ->
        Logger.warning("station_vmm provider binding ensure failed: #{inspect(reason)}")
        :ok
    end
  end

  defp maybe_ensure_provider_binding(_, _), do: :ok

  defp ensure_initial_workload_safely(registration_id) do
    _ = AgentVMMRegistrations.ensure_initial_workload_for_registration(registration_id)
    :ok
  rescue
    _ -> :ok
  end

  defp new_registration_id do
    "registration_" <> Base.url_encode64(SystemsRuntime.Proc.random_bytes(18), padding: false)
  end
end
