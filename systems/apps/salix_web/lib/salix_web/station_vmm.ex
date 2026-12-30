defmodule SalixWeb.StationVMM do
  @moduledoc """
  Control-plane registry, RPC facade, and bidirectional credit-flow-controlled
  stream facade for embedded `station_vmm` hosts connected over
  `SalixWeb.ConnectorSocket` (`/v1/connect`).

  Cluster ownership is stored in PostgreSQL `agent_vmm_registrations` via
  `SalixStore.StationVMMLease` with a strictly monotonic `station_vmm_epoch`
  and bounded lease expiry (`station_vmm_lease_expires_at`). This local
  `SystemsRuntime.Server` tracks local socket process monitors for fast
  takeover notification and epoch-fenced disconnect cleanup.
  """

  use SystemsRuntime.Server
  require SystemsClock

  alias SalixEnv.Protocol
  alias SalixStore.StationVMMLease

  @default_stream_credit 262_144
  @max_stream_credit 1_048_576
  @stream_op_timeout_ms 5_000

  @vmm_methods MapSet.new([
                 "vmm.register",
                 "vmm.phase",
                 "vmm.record_boot",
                 "vmm.retire",
                 "vmm.reconcile",
                 "vmm.observations",
                 "vmm.image_import",
                 "vmm.image.import",
                 "vmm.image.list",
                 "vmm.container.create",
                 "vmm.container.start",
                 "vmm.container.list",
                 "vmm.container.stop",
                 "vmm.container.delete",
                 "vmm.volume.create",
                 "vmm.volume.list",
                 "vmm.volume.delete",
                 "vmm.process.start",
                 "vmm.process.write",
                 "vmm.process.tail",
                 "vmm.process.stop",
                 "vmm.exec",
                 "vmm.workspace",
                 "vmm.build_vm",
                 "vmm.stream_open",
                 "vmm.stream_close"
               ])

  @type entry :: %{
          required(:registration_id) => String.t(),
          required(:station_id) => String.t(),
          required(:env_id) => String.t(),
          required(:owner_node) => String.t(),
          required(:epoch) => pos_integer(),
          required(:lease_expires_at) => DateTime.t(),
          required(:capabilities) => map(),
          required(:registered_at_ms) => integer(),
          optional(:connector_run_id) => String.t() | nil,
          optional(:tenant_id) => String.t() | nil,
          optional(:group_id) => String.t() | nil,
          optional(:device_id) => String.t() | nil,
          optional(:owner_pid) => pid() | nil
        }

  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    SystemsRuntime.Server.start_link(__MODULE__, opts, name: name)
  end

  @spec valid_station_id?(term()) :: boolean()
  def valid_station_id?(id), do: StationVMMLease.valid_station_id?(id)

  @spec vmm_method?(term()) :: boolean()
  def vmm_method?(method) when is_binary(method), do: MapSet.member?(@vmm_methods, method)
  def vmm_method?(_), do: false

  @spec default_stream_credit() :: pos_integer()
  def default_stream_credit, do: @default_stream_credit

  @spec max_stream_credit() :: pos_integer()
  def max_stream_credit, do: @max_stream_credit

  @spec register_host(String.t() | nil, map(), GenServer.server()) ::
          {:ok, entry()} | {:error, atom()}
  def register_host(registration_id, info, server \\ __MODULE__)
      when (is_binary(registration_id) or is_nil(registration_id)) and is_map(info) do
    owner_pid = Map.get(info, :owner_pid)

    if not is_pid(owner_pid) or not Process.alive?(owner_pid) do
      {:error, :invalid_owner_pid}
    else
      lease_opts =
        info
        |> Map.take([:lease_ttl_ms, :now, :auto_register])
        |> Map.to_list()

      with {:ok, lease} <- StationVMMLease.acquire_lease(registration_id, info, lease_opts) do
        entry = Map.put(lease, :owner_pid, owner_pid)

        :ok =
          SystemsRuntime.Server.call(
            server,
            {:track_local_owner, lease.registration_id, lease, owner_pid}
          )

        {:ok, entry}
      end
    end
  end

  @spec renew_host(String.t(), pos_integer(), keyword()) ::
          {:ok, DateTime.t()} | {:error, atom()}
  def renew_host(registration_id, epoch, opts \\ [])
      when is_binary(registration_id) and is_integer(epoch) and epoch > 0 and is_list(opts) do
    StationVMMLease.renew_lease(registration_id, epoch, opts)
  end

  @spec unregister_host(String.t(), pid() | pos_integer(), GenServer.server()) :: :ok
  def unregister_host(registration_id, owner_or_epoch, server \\ __MODULE__)

  def unregister_host(registration_id, owner_pid, server)
      when is_binary(registration_id) and is_pid(owner_pid) do
    case SystemsRuntime.Server.call(
           server,
           {:untrack_local_owner, registration_id, {:pid, owner_pid}}
         ) do
      {:ok, epoch} ->
        :ok = StationVMMLease.release_lease(registration_id, epoch)

      :none ->
        :ok
    end
  end

  def unregister_host(registration_id, epoch, server)
      when is_binary(registration_id) and is_integer(epoch) and epoch > 0 do
    :ok = StationVMMLease.release_lease(registration_id, epoch)

    _ =
      SystemsRuntime.Server.call(server, {:untrack_local_owner, registration_id, {:epoch, epoch}})

    :ok
  end

  @spec lookup(String.t(), keyword()) :: {:ok, entry()} | :error
  def lookup(registration_id, opts \\ [])
      when is_binary(registration_id) and is_list(opts) do
    StationVMMLease.lookup_active_lease(registration_id, opts)
  end

  @spec active_transport(String.t(), keyword()) :: {:connector_socket, entry()} | :legacy_worker
  def active_transport(registration_id, opts \\ [])
      when is_binary(registration_id) and is_list(opts) do
    case lookup(registration_id, opts) do
      {:ok, entry} -> {:connector_socket, entry}
      :error -> :legacy_worker
    end
  end

  @spec call(String.t(), String.t(), map(), keyword()) :: {:ok, term()} | {:error, term()}
  def call(registration_id, method, params \\ %{}, opts \\ [])
      when is_binary(registration_id) and is_binary(method) and is_map(params) do
    lookup_opts = Keyword.take(opts, [:now])

    if not vmm_method?(method) do
      {:error, :unsupported_vmm_method}
    else
      case lookup(registration_id, lookup_opts) do
        {:ok, %{env_id: env_id, owner_node: owner_node}} ->
          call_leased(registration_id, env_id, owner_node, method, params, opts)

        :error ->
          {:error, :vmm_host_not_connected}
      end
    end
  end

  @doc """
  Dispatch a VMM RPC using lease routing metadata (`env_id`, `owner_node`)
  already loaded by the caller, avoiding a second PostgreSQL query.
  """
  @spec call_leased(String.t(), String.t(), String.t(), String.t(), map(), keyword()) ::
          {:ok, term()} | {:error, term()}
  def call_leased(registration_id, env_id, owner_node, method, params \\ %{}, opts \\ [])
      when is_binary(registration_id) and is_binary(env_id) and is_binary(owner_node) and
             is_binary(method) and is_map(params) do
    bridge = Keyword.get(opts, :bridge, SalixEnv.Bridge)
    timeout = Keyword.get(opts, :timeout, Protocol.timeout(method, params))

    cond do
      not vmm_method?(method) ->
        {:error, :unsupported_vmm_method}

      env_id == "" or owner_node == "" ->
        {:error, :vmm_host_not_connected}

      true ->
        envelope =
          Protocol.request(method, Map.put(params, "registration_id", registration_id))

        dispatch_bridge_rpc(owner_node, bridge, env_id, envelope, timeout)
    end
  end

  @spec exec(String.t(), map(), keyword()) :: {:ok, term()} | {:error, term()}
  def exec(registration_id, params, opts \\ [])
      when is_binary(registration_id) and is_map(params) do
    with :ok <- validate_exec_params(params) do
      call(registration_id, "vmm.exec", params, opts)
    end
  end

  @spec workspace(String.t(), map(), keyword()) :: {:ok, term()} | {:error, term()}
  def workspace(registration_id, params, opts \\ [])
      when is_binary(registration_id) and is_map(params) do
    op = Map.get(params, "op")

    if is_binary(op) and op != "" do
      call(registration_id, "vmm.workspace", params, opts)
    else
      {:error, :invalid_workspace_op}
    end
  end

  @spec build_vm(String.t(), map(), keyword()) :: {:ok, term()} | {:error, term()}
  def build_vm(registration_id, params, opts \\ [])
      when is_binary(registration_id) and is_map(params) do
    call(registration_id, "vmm.build_vm", params, opts)
  end

  @spec image_import(String.t(), map(), keyword()) :: {:ok, term()} | {:error, term()}
  def image_import(registration_id, params, opts \\ [])
      when is_binary(registration_id) and is_map(params) do
    with {:ok, normalized} <- normalize_image_import_params(params) do
      call(registration_id, "vmm.image_import", normalized, opts)
    end
  end

  @spec retire(String.t(), map(), keyword()) :: {:ok, term()} | {:error, term()}
  def retire(registration_id, params \\ %{}, opts \\ [])
      when is_binary(registration_id) and is_map(params) do
    call(registration_id, "vmm.retire", params, opts)
  end

  @doc """
  Open a bidirectional credit-flow-controlled VMM stream (`vmm.stream_open`) to
  the host currently holding the PG lease for `registration_id`.
  """
  @spec open_stream(String.t(), String.t(), map(), pid(), keyword()) ::
          {:ok,
           %{
             stream_id: String.t(),
             owner: pid(),
             result: map(),
             send_credit: non_neg_integer(),
             recv_credit: pos_integer()
           }}
          | {:error, term()}
  def open_stream(registration_id, kind, params, relay, opts \\ [])
      when is_binary(registration_id) and is_binary(kind) and is_map(params) and is_pid(relay) do
    lookup_opts = Keyword.take(opts, [:now])

    case lookup(registration_id, lookup_opts) do
      {:ok, %{env_id: env_id, owner_node: owner_node}} ->
        open_stream_leased(registration_id, env_id, owner_node, kind, params, relay, opts)

      :error ->
        {:error, :vmm_host_not_connected}
    end
  end

  @doc """
  Open a bidirectional credit-flow-controlled VMM stream using lease routing
  metadata (`env_id`, `owner_node`) already loaded by the caller, avoiding a
  second PostgreSQL query.
  """
  @spec open_stream_leased(
          String.t(),
          String.t(),
          String.t(),
          String.t(),
          map(),
          pid(),
          keyword()
        ) ::
          {:ok,
           %{
             stream_id: String.t(),
             owner: pid(),
             result: map(),
             send_credit: non_neg_integer(),
             recv_credit: pos_integer()
           }}
          | {:error, term()}
  def open_stream_leased(registration_id, env_id, owner_node, kind, params, relay, opts \\ [])
      when is_binary(registration_id) and is_binary(env_id) and is_binary(owner_node) and
             is_binary(kind) and is_map(params) and is_pid(relay) do
    bridge = Keyword.get(opts, :bridge, SalixEnv.Bridge)
    timeout = Keyword.get(opts, :timeout, Protocol.timeout("vmm.stream_open", params))
    initial_credit = Keyword.get(opts, :initial_credit, @default_stream_credit)

    cond do
      kind == "" ->
        {:error, :invalid_stream_kind}

      env_id == "" or owner_node == "" ->
        {:error, :vmm_host_not_connected}

      not (is_integer(initial_credit) and initial_credit in 1..@max_stream_credit) ->
        {:error, :invalid_initial_credit}

      true ->
        stream_params =
          params
          |> Map.put("registration_id", registration_id)
          |> Map.put("kind", kind)
          |> Map.put("initial_credit", initial_credit)

        envelope = Protocol.request("vmm.stream_open", stream_params)
        stream_id = envelope["id"]

        case dispatch_bridge_open_stream(owner_node, bridge, env_id, envelope, relay, timeout) do
          {:ok, %{owner: owner, result: result}} ->
            send_credit =
              case is_map(result) and result["initial_credit"] do
                n when is_integer(n) and n in 0..@max_stream_credit -> n
                _ -> @default_stream_credit
              end

            {:ok,
             %{
               stream_id: stream_id,
               owner: owner,
               result: result,
               send_credit: send_credit,
               recv_credit: initial_credit
             }}

          {:error, _} = error ->
            error
        end
    end
  end

  @doc """
  Send bytes (and/or EOF) on an open VMM stream, enforcing the peer's send
  credit window on the owning `ConnectorSocket`. Returns
  `{:error, :credit_exhausted}` when `byte_size(bytes)` exceeds remaining send
  credit.
  """
  @spec send_stream_data(pid(), String.t(), binary(), keyword()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def send_stream_data(owner_pid, stream_id, bytes, opts \\ [])
      when is_pid(owner_pid) and is_binary(stream_id) and is_binary(bytes) do
    eof = Keyword.get(opts, :eof, false)
    relay = Keyword.get(opts, :relay, self())
    timeout = Keyword.get(opts, :timeout, @stream_op_timeout_ms)
    ref = SystemsRuntime.Proc.monitor(owner_pid)

    SystemsRuntime.Proc.send(
      owner_pid,
      {:env_vmm_stream_send, ref, SystemsRuntime.Proc.self(), relay, stream_id, bytes, eof}
    )

    await_stream_reply(ref, owner_pid, timeout)
  end

  @doc """
  Grant additional receive credit (`vmm_credit`) to the peer on an open VMM
  stream.
  """
  @spec grant_stream_credit(pid(), String.t(), pos_integer(), keyword()) ::
          {:ok, pos_integer()} | {:error, term()}
  def grant_stream_credit(owner_pid, stream_id, credit, opts \\ [])
      when is_pid(owner_pid) and is_binary(stream_id) and is_integer(credit) do
    relay = Keyword.get(opts, :relay, self())
    timeout = Keyword.get(opts, :timeout, @stream_op_timeout_ms)
    ref = SystemsRuntime.Proc.monitor(owner_pid)

    SystemsRuntime.Proc.send(
      owner_pid,
      {:env_vmm_stream_grant_credit, ref, SystemsRuntime.Proc.self(), relay, stream_id, credit}
    )

    await_stream_reply(ref, owner_pid, timeout)
  end

  @spec close_stream(String.t(), String.t(), String.t(), keyword()) ::
          {:ok, term()} | {:error, term()}
  def close_stream(registration_id, stream_id, reason \\ "closed", opts \\ [])
      when is_binary(registration_id) and is_binary(stream_id) and is_binary(reason) do
    call(
      registration_id,
      "vmm.stream_close",
      %{"stream_id" => stream_id, "reason" => reason},
      opts
    )
  end

  @doc false
  def await_pending_releases(server \\ __MODULE__) do
    SystemsRuntime.Server.call(server, :await_pending_releases)
  end

  @doc false
  def local_bridge_rpc(bridge, env_id, envelope, timeout) do
    if bridge == SalixEnv.Bridge and
         SystemsRuntime.Registry.lookup(SalixEnv.Bridges, env_id) == [] do
      {:error, :vmm_env_not_registered}
    else
      bridge.rpc(env_id, envelope, timeout)
    end
  end

  # ---- Server callbacks ----

  @impl true
  def init(_opts) do
    {:ok, %{owners: %{}, monitors: %{}, pending_releases: %{}, release_waiters: []}}
  end

  @impl true
  def handle_call(:await_pending_releases, from, state) do
    if map_size(state.pending_releases) == 0 do
      {:reply, :ok, state}
    else
      {:noreply, %{state | release_waiters: [from | state.release_waiters]}}
    end
  end

  def handle_call({:track_local_owner, registration_id, lease, owner_pid}, _from, state) do
    existing = Map.get(state.owners, registration_id)

    cond do
      not is_nil(existing) and existing.epoch > lease.epoch ->
        {:reply, :ok, state}

      not Process.alive?(owner_pid) ->
        state = spawn_release_lease(state, registration_id, lease.epoch)
        {:reply, :ok, state}

      true ->
        state = supersede_local_owner(state, registration_id, owner_pid)
        mon_ref = SystemsRuntime.Proc.monitor(owner_pid)

        owners =
          Map.put(state.owners, registration_id, %{
            owner_pid: owner_pid,
            epoch: lease.epoch,
            env_id: lease.env_id
          })

        monitors = Map.put(state.monitors, mon_ref, {registration_id, owner_pid, lease.epoch})
        {:reply, :ok, %{state | owners: owners, monitors: monitors}}
    end
  end

  def handle_call({:untrack_local_owner, registration_id, {:pid, owner_pid}}, _from, state) do
    case Map.get(state.owners, registration_id) do
      %{owner_pid: ^owner_pid, epoch: epoch} ->
        state = drop_local_owner(state, registration_id, owner_pid)
        {:reply, {:ok, epoch}, state}

      _ ->
        {:reply, :none, state}
    end
  end

  def handle_call({:untrack_local_owner, registration_id, {:epoch, epoch}}, _from, state) do
    state =
      case Map.get(state.owners, registration_id) do
        %{owner_pid: owner_pid, epoch: ^epoch} ->
          drop_local_owner(state, registration_id, owner_pid)

        _ ->
          state
      end

    {:reply, :ok, state}
  end

  @impl true
  def handle_info({:DOWN, mon_ref, :process, owner_pid, _reason}, state) do
    case Map.pop(state.pending_releases, mon_ref) do
      {true, remaining} ->
        state = %{state | pending_releases: remaining}

        if map_size(remaining) == 0 do
          for waiter <- state.release_waiters do
            GenServer.reply(waiter, :ok)
          end

          {:noreply, %{state | release_waiters: []}}
        else
          {:noreply, state}
        end

      {nil, _pending} ->
        case Map.pop(state.monitors, mon_ref) do
          {{registration_id, ^owner_pid, epoch}, monitors} ->
            state = %{state | monitors: monitors}
            state = spawn_release_lease(state, registration_id, epoch)

            state =
              case Map.get(state.owners, registration_id) do
                %{owner_pid: ^owner_pid, epoch: ^epoch} ->
                  %{state | owners: Map.delete(state.owners, registration_id)}

                _ ->
                  state
              end

            {:noreply, state}

          {nil, _monitors} ->
            {:noreply, state}
        end
    end
  end

  def handle_info(_other, state), do: {:noreply, state}

  # ---- internal helpers ----

  defp spawn_release_lease(state, registration_id, epoch) do
    fun = fn -> StationVMMLease.release_lease(registration_id, epoch) end

    started =
      case Process.whereis(SalixWeb.ConnectorControlTaskSupervisor) do
        pid when is_pid(pid) ->
          SystemsRuntime.TaskSupervisor.start_child(SalixWeb.ConnectorControlTaskSupervisor, fun)

        nil ->
          Task.start(fun)
      end

    case started do
      {:ok, task_pid} when is_pid(task_pid) ->
        mon_ref = SystemsRuntime.Proc.monitor(task_pid)
        %{state | pending_releases: Map.put(state.pending_releases, mon_ref, true)}

      _ ->
        state
    end
  end

  defp dispatch_bridge_rpc(owner_node, bridge, env_id, envelope, timeout) do
    local_node = to_string(node())

    cond do
      owner_node == local_node ->
        local_bridge_rpc(bridge, env_id, envelope, timeout)

      target_node = SalixEnv.ClusterNodes.find(owner_node) ->
        try do
          :erpc.call(
            target_node,
            __MODULE__,
            :local_bridge_rpc,
            [bridge, env_id, envelope, timeout],
            timeout + 5_000
          )
        catch
          _, _ -> {:error, :vmm_erpc_failed}
        end

      true ->
        {:error, :vmm_owner_node_unavailable}
    end
  end

  defp dispatch_bridge_open_stream(owner_node, bridge, env_id, envelope, relay, timeout) do
    local_node = to_string(node())

    cond do
      owner_node == local_node ->
        bridge.open_vmm_stream(env_id, envelope, relay, timeout)

      target_node = SalixEnv.ClusterNodes.find(owner_node) ->
        try do
          :erpc.call(
            target_node,
            bridge,
            :open_vmm_stream,
            [env_id, envelope, relay, timeout],
            timeout + 5_000
          )
        catch
          _, _ -> {:error, :vmm_owner_node_unavailable}
        end

      true ->
        {:error, :vmm_owner_node_unavailable}
    end
  end

  defp await_stream_reply(ref, owner_pid, timeout) do
    SystemsClock.vreceive do
      {:env_vmm_stream_reply, ^ref, reply} ->
        SystemsRuntime.Proc.demonitor(ref, [:flush])
        reply

      {:DOWN, ^ref, :process, ^owner_pid, _reason} ->
        {:error, :disconnected}
    after
      timeout ->
        SystemsRuntime.Proc.demonitor(ref, [:flush])
        {:error, :timeout}
    end
  end

  defp supersede_local_owner(state, registration_id, new_owner_pid) do
    case Map.get(state.owners, registration_id) do
      %{owner_pid: old_pid} ->
        if old_pid != new_owner_pid and Process.alive?(old_pid) do
          send(old_pid, {:station_vmm_superseded, registration_id, new_owner_pid})
        end

        drop_local_owner(state, registration_id, old_pid)

      nil ->
        state
    end
  end

  defp drop_local_owner(state, registration_id, owner_pid) do
    {to_drop, keep} =
      Enum.split_with(state.monitors, fn {_ref, {reg, pid, _epoch}} ->
        reg == registration_id and pid == owner_pid
      end)

    for {ref, _} <- to_drop do
      SystemsRuntime.Proc.demonitor(ref, [:flush])
    end

    owners =
      case Map.get(state.owners, registration_id) do
        %{owner_pid: ^owner_pid} -> Map.delete(state.owners, registration_id)
        _ -> state.owners
      end

    %{state | owners: owners, monitors: Map.new(keep)}
  end

  defp validate_exec_params(params) do
    cmd = Map.get(params, "command") || Map.get(params, "argv")

    if is_list(cmd) and cmd != [] and length(cmd) <= 64 and
         Enum.all?(cmd, &(is_binary(&1) and &1 != "")) do
      :ok
    else
      {:error, :invalid_exec_command}
    end
  end

  defp normalize_image_import_params(params) do
    inline_blob? =
      Map.has_key?(params, "data") or Map.has_key?(params, "data_b64") or
        Map.has_key?(params, "blob")

    url = Map.get(params, "url") || Map.get(params, "x-comma-archive-url")
    sha256 = Map.get(params, "sha256") || Map.get(params, "x-comma-archive-sha256")

    cond do
      inline_blob? ->
        {:error, :inline_image_blob_forbidden}

      not (is_binary(url) and
               (String.starts_with?(url, "https://") or String.starts_with?(url, "http://"))) ->
        {:error, :invalid_image_url}

      not (is_binary(sha256) and byte_size(sha256) == 64 and
               Regex.match?(~r/\A[0-9a-fA-F]{64}\z/, sha256)) ->
        {:error, :invalid_image_sha256}

      true ->
        normalized =
          params
          |> Map.put("url", url)
          |> Map.put("sha256", String.downcase(sha256))

        {:ok, normalized}
    end
  end
end
