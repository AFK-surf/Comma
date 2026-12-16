defmodule SalixVoice do
  require Logger
  require SystemsRuntime.Proc

  @moduledoc """
  Voice call core: admission and carrier attach (docs/messaging-voice.md).

  A carrier route (Twilio webhook, or `comma.voice.v1` over WebSocket/HTTPS) calls
  `admit/1` after it has authenticated and bound the caller, then its socket
  process calls `attach/3`. After attach the socket and the call exchange:

    * socket to call: `{:voice_carrier, :audio, binary}`,
      `{:voice_carrier, :mark_played, name}`, `{:voice_carrier, :hangup, reason}`,
      `{:voice_carrier, :hangup, reason, socket_pid}` (a WebSocket's hangup,
      counted only from the attached socket),
      `{:voice_carrier, :metrics, metrics, transport}` (client playback report),
      `{:voice_carrier, :disconnected, socket_pid}` (closed without a hangup),
      `{:voice_carrier, :dtmf, digit}`
    * call to socket: `{:voice_call, :audio, binary}`, `{:voice_call, :clear}`,
      `{:voice_call, :mark, name}`, `{:voice_call, :transcript, role, text, final?}`,
      `{:voice_call, :identity, agent_name, router_call?}`,
      `{:voice_call, :state, :listening | :speaking | :thinking | :working}`,
      `{:voice_call, :delegation, %{delegation_id, status, summary, task_id, task_title}}`,
      `{:voice_call, :file, %{id, device_id, path, label?}}` (show a local file),
      `{:voice_call, :replaced}` (a resumed socket took the call over),
      `{:voice_call, :end, reason}`

  Each side monitors the other. The voice provider reaches a call with
  `SystemsRuntime.Server.call(pid, {:voice_provider, op, request})` after resolving the pid
  from the `:pg` group `{:call, call_id}` in `SalixVoice.PG`.
  """

  alias SalixVoice.{CallActor, Settings, StreamToken}

  @pg SalixVoice.PG

  @type admit_error ::
          :disabled | :busy | :node_full | :draining | :not_configured | :audience_unknown | map()

  @doc """
  Admit a call on this node and start its `CallActor`.

  Required: `carrier` (`:twilio | :websocket`), `tenant_id`, `group_id`,
  `connect_id`, `caller` (`%{"kind", "value"}`), `carrier_call_id` (Twilio
  `CallSid`; nil for WebSocket, which uses the call ID), `audio_format`
  (`:pcmu_8k | :pcm16_24k`). Optional: `key_id`, `key_name`, `principal`
  (the voice key's principal string: the caller acts with the key creator's
  authority), `key_expires_at` (`DateTime` or unix ms: the call ends as
  revoked then), `display_name`, `local_device_id` (the desktop client's own
  station device).

  A Twilio admission also returns the stream token for `<Stream url>`.
  """
  @spec admit(map()) ::
          {:ok, %{call_id: String.t(), token: String.t() | nil}} | {:error, admit_error()}
  def admit(attrs) when is_map(attrs) do
    with :ok <- not_draining(),
         {:ok, settings} <- load_settings(),
         :ok <- enabled(settings),
         :ok <- configured(settings, attrs),
         :ok <- node_capacity(settings),
         :ok <- group_free(attrs.group_id),
         :ok <- admit_operator_audience(attrs),
         {:ok, billing_admission} <- voice_admission(attrs, settings) do
      call_id = new_call_id()
      carrier_call_id = attrs[:carrier_call_id] || call_id

      with {:ok, token} <- stream_token(attrs.carrier, call_id, carrier_call_id, attrs) do
        args =
          attrs
          |> Map.take([
            :carrier,
            :tenant_id,
            :group_id,
            :connect_id,
            :caller,
            :audio_format,
            :key_id,
            :key_expires_at,
            :key_name,
            :principal,
            :display_name,
            :local_device_id,
            :text_only?
          ])
          |> Map.merge(%{
            call_id: call_id,
            carrier_call_id: carrier_call_id,
            settings: settings,
            billing_admission: billing_admission,
            started_at_ms: SystemsClock.system_time(:millisecond)
          })

        case SystemsRuntime.DynamicSupervisor.start_child(
               SalixVoice.CallSupervisor,
               {CallActor, args}
             ) do
          {:ok, _pid} -> {:ok, %{call_id: call_id, token: token}}
          {:error, _reason} -> {:error, :not_configured}
        end
      end
    end
  end

  defp admit_operator_audience(attrs) do
    directory =
      SystemsRuntime.get_env(:salix_voice, :group_directory_mod, SalixIM.GroupDirectory)

    case directory.get_group(attrs.group_id) do
      {:ok, %{"operator" => true}} -> {:error, :audience_unknown}
      {:ok, %{} = _group} -> :ok
      _unavailable -> {:error, :audience_unknown}
    end
  end

  @doc false
  def authorize(attrs) do
    case authorize_decision(attrs) do
      {:ok, _admission} -> :ok
      {:error, _} = error -> error
    end
  end

  @doc false
  # Authorizes a voice call or preview and captures server-side admission facts
  # (`authorized_at`, `binding_version`) so in-flight calls that finish after a
  # Team Workspace suspension still settle once under their admission version.
  def authorize_decision(attrs) do
    case SystemsRuntime.get_env(:salix_voice, :metering_mod) do
      nil ->
        {:ok, %{}}

      mod ->
        directory =
          SystemsRuntime.get_env(:salix_voice, :group_directory_mod, SalixIM.GroupDirectory)

        with {:ok, group} <- directory.get_group(attrs.group_id),
             owner = group["billing_owner"],
             auth_attrs = Map.put(attrs, :owner_snapshot, owner),
             {:ok, admission} <-
               normalize_authorize_result(
                 call_metering_authorize(mod, auth_attrs),
                 owner
               ) do
          {:ok, admission}
        else
          {:error, {:billing_unavailable, decision}} ->
            {:error, SalixAgent.BillingAvailability.error(decision)}

          {:error, _} ->
            {:error, SalixAgent.BillingAvailability.error(%{"reason" => "fee_control_error"})}
        end
    end
  end

  defp call_metering_authorize(mod, auth_attrs) do
    if Code.ensure_loaded?(mod) and function_exported?(mod, :authorize_with_decision, 1) do
      mod.authorize_with_decision(auth_attrs)
    else
      mod.authorize(auth_attrs)
    end
  end

  defp normalize_authorize_result({:ok, decision}, owner) when is_map(decision) do
    authorized_at =
      Map.get(decision, :authorized_at) || Map.get(decision, "authorized_at") ||
        SystemsClock.utc_now()

    binding_version =
      Map.get(decision, :binding_version) || Map.get(decision, "binding_version") ||
        lookup_team_binding_version(owner, authorized_at)

    {:ok, compact_admission(authorized_at, binding_version, owner)}
  end

  defp normalize_authorize_result(:ok, owner) do
    authorized_at = SystemsClock.utc_now()
    binding_version = lookup_team_binding_version(owner, authorized_at)
    {:ok, compact_admission(authorized_at, binding_version, owner)}
  end

  defp normalize_authorize_result({:error, _} = error, _owner), do: error
  defp normalize_authorize_result(_other, _owner), do: {:error, :fee_control_error}

  defp compact_admission(authorized_at, binding_version, owner) do
    %{}
    |> then(&if(authorized_at, do: Map.put(&1, :authorized_at, authorized_at), else: &1))
    |> then(&if(binding_version, do: Map.put(&1, :binding_version, binding_version), else: &1))
    |> then(&if(is_map(owner), do: Map.put(&1, :owner_snapshot, owner), else: &1))
  end

  defp lookup_team_binding_version(owner, at) when is_map(owner) do
    ba_id = owner["billing_account_id"] || owner[:billing_account_id]
    pools = :"Elixir.BillingCore.TeamWorkspacePools"

    if is_binary(ba_id) and String.starts_with?(ba_id, "ba_team_ws_") and
         Code.ensure_loaded?(pools) and function_exported?(pools, :get_member_summary, 2) do
      case apply(pools, :get_member_summary, [ba_id, at]) do
        {:ok, %{binding_version: v}} when is_integer(v) -> v
        _ -> nil
      end
    else
      nil
    end
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  defp lookup_team_binding_version(_owner, _at), do: nil

  @doc false
  # Charges one ended model session (a call or a voice sample) to the Group's
  # billing owner. When `:metering_retry_mod` is configured (production), the
  # durable retry intent (with exact `source_key`, `owner_snapshot`,
  # `authorized_at`, and `binding_version`) is persisted synchronously BEFORE
  # returning `:ok` to the caller so a node exit right after call finalization
  # can never drop settlement. Immediate settlement then runs asynchronously
  # using the same idempotent `source_key`.
  def charge(group_id, attrs, label) do
    mod = SystemsRuntime.get_env(:salix_voice, :metering_mod)
    retry_mod = SystemsRuntime.get_env(:salix_voice, :metering_retry_mod)

    cond do
      not Enum.any?(attrs.components, &(&1.quantity > 0)) ->
        :ok

      retry_mod != nil ->
        charge_attrs = Map.put(attrs, :owner_snapshot, resolve_owner_snapshot(group_id, attrs))

        case persist_metering_intent(retry_mod, charge_attrs, label) do
          :ok ->
            if mod != nil do
              SystemsRuntime.TaskSupervisor.start_child(SalixVoice.TaskSupervisor, fn ->
                try do
                  mod.charge(charge_attrs)
                catch
                  kind, reason ->
                    Logger.warning(
                      "voice metering immediate attempt failed #{label} #{inspect({kind, reason})}; durable retry already persisted"
                    )
                end
              end)
            end

            :ok

          {:error, reason} ->
            case direct_charge_fallback(mod, charge_attrs) do
              :ok ->
                Logger.warning(
                  "voice metering durable enqueue failed #{label} #{inspect(reason)}; direct charge succeeded"
                )

                :ok

              {:error, _fallback_reason} ->
                # Persist to the Pod-independent spool so even if the caller exits
                # or the Pod is replaced before retry succeeds, any Pod can recover
                # and settle with the exact original source_key.
                case SalixVoice.MeteringSpool.persist(group_id, charge_attrs, label) do
                  :ok ->
                    :telemetry.execute(
                      [:salix_voice, :metering, :failed],
                      %{count: 1},
                      %{carrier: to_string(charge_attrs[:carrier] || "unknown")}
                    )

                    Logger.error(
                      "voice metering durable enqueue failed #{label} #{inspect(reason)}; persisted to spool"
                    )

                    {:error, reason}

                  {:error, spool_reason} ->
                    :telemetry.execute(
                      [:salix_voice, :metering, :spool_failed],
                      %{count: 1},
                      %{carrier: to_string(charge_attrs[:carrier] || "unknown")}
                    )

                    Logger.error(
                      "voice metering durable enqueue and spool persist failed #{label} enqueue=#{inspect(reason)} spool=#{inspect(spool_reason)}"
                    )

                    {:error, {:spool_persist_failed, reason, spool_reason}}
                end
            end
        end

      mod != nil ->
        SystemsRuntime.TaskSupervisor.start_child(SalixVoice.TaskSupervisor, fn ->
          charge_attrs = Map.put(attrs, :owner_snapshot, resolve_owner_snapshot(group_id, attrs))
          charge_with_retry(mod, charge_attrs, label, 3)
        end)

        :ok

      true ->
        :ok
    end
  end

  @doc false
  # Replays a previously spooled metering intent without re-spooling on failure.
  def settle_persisted(group_id, charge_attrs, label) when is_map(charge_attrs) do
    mod = SystemsRuntime.get_env(:salix_voice, :metering_mod)
    retry_mod = SystemsRuntime.get_env(:salix_voice, :metering_retry_mod)

    resolved =
      Map.put(charge_attrs, :owner_snapshot, resolve_owner_snapshot(group_id, charge_attrs))

    cond do
      retry_mod != nil ->
        case persist_metering_intent(retry_mod, resolved, label) do
          :ok -> :ok
          {:error, reason} -> direct_charge_fallback(mod, resolved) |> map_settle_error(reason)
        end

      mod != nil ->
        direct_charge_fallback(mod, resolved)

      true ->
        {:error, :billing_adapter_not_configured}
    end
  end

  defp map_settle_error(:ok, _enqueue_reason), do: :ok
  defp map_settle_error({:error, _fallback_reason}, enqueue_reason), do: {:error, enqueue_reason}

  defp resolve_owner_snapshot(group_id, attrs) do
    case Map.get(attrs, :owner_snapshot) do
      snapshot when is_map(snapshot) ->
        snapshot

      _ ->
        directory =
          SystemsRuntime.get_env(:salix_voice, :group_directory_mod, SalixIM.GroupDirectory)

        case directory.get_group(group_id) do
          {:ok, group} when is_map(group) -> group["billing_owner"]
          _ -> nil
        end
    end
  end

  defp persist_metering_intent(retry_mod, charge_attrs, label) do
    case retry_mod.enqueue(charge_attrs, label) do
      :ok -> :ok
      {:ok, _} -> :ok
      {:error, reason} -> {:error, reason}
      other -> {:error, {:unexpected_enqueue_result, other}}
    end
  catch
    kind, reason -> {:error, {:exception, kind, reason}}
  end

  defp direct_charge_fallback(nil, _charge_attrs), do: {:error, :billing_adapter_not_configured}

  defp direct_charge_fallback(mod, charge_attrs) do
    case mod.charge(charge_attrs) do
      :ok -> :ok
      {:ok, _} -> :ok
      {:unattributed, _} -> :ok
      {:error, reason} -> {:error, reason}
      _other -> :ok
    end
  catch
    kind, reason -> {:error, {:exception, kind, reason}}
  end

  # Reuses the same idempotent `source_key` across bounded in-process attempts
  # when `:metering_retry_mod` is not configured (standalone `salix_voice` tests).
  defp charge_with_retry(mod, charge_attrs, label, attempts_left) do
    result =
      try do
        mod.charge(charge_attrs)
      catch
        kind, reason -> {:error, {:exception, kind, reason}}
      end

    case result do
      {:error, reason} when attempts_left > 1 ->
        Logger.warning(
          "voice metering transient failure #{label} attempts_left=#{attempts_left - 1} reason=#{inspect(reason)}"
        )

        charge_with_retry(mod, charge_attrs, label, attempts_left - 1)

      {:error, reason} ->
        :telemetry.execute(
          [:salix_voice, :metering, :failed],
          %{count: 1},
          %{carrier: to_string(charge_attrs[:carrier] || "unknown")}
        )

        Logger.error("voice metering failed #{label} #{inspect(reason)}")
        {:error, reason}

      other ->
        other
    end
  end

  @doc """
  Attach the carrier socket `socket` to a call named by its call ID (WebSocket)
  or its stream token (Twilio). One socket per call. Pass
  `carrier_call_id: callSid` from the Twilio `start` message so the call
  checks it against the admitted `CallSid`.
  """
  @spec attach(String.t(), pid(), keyword()) :: {:ok, pid(), map()} | {:error, term()}
  def attach(call_id_or_token, socket, opts \\ [])

  def attach("vc_" <> _ = call_id, socket, opts) when SystemsRuntime.Proc.is_process(socket),
    do: attach_pid(whereis(call_id), socket, Keyword.put(opts, :via, :call_id))

  def attach(token, socket, opts)
      when is_binary(token) and SystemsRuntime.Proc.is_process(socket) do
    case StreamToken.verify(token, SystemsClock.system_time(:second)) do
      {:ok, claims} ->
        attach_pid(whereis(claims["call_id"]), socket, Keyword.put(opts, :via, :token))

      {:error, reason} ->
        {:error, reason}
    end
  end

  def attach(_ref, _socket, _opts), do: {:error, :invalid_token}

  defp attach_pid(nil, _socket, _opts), do: {:error, :call_not_found}

  defp attach_pid(pid, socket, opts) do
    SystemsClock.call(pid, {:attach, socket, opts}, 5_000)
  catch
    :exit, _ -> {:error, :call_not_found}
  end

  @doc """
  Attach `socket` to the live WebSocket call named by `resume_token` (from the
  call's `session.started`), replacing a lost or stale socket. `opts` carry
  the new socket's `group_id`, `key_id` and `audio_format`, which must be the
  call's own. Any failure is `{:error, :resume_expired}`.
  """
  @spec resume(term(), pid(), keyword()) :: {:ok, pid(), map()} | {:error, :resume_expired}
  def resume(resume_token, socket, opts)
      when is_binary(resume_token) and byte_size(resume_token) <= 256 and
             SystemsRuntime.Proc.is_process(socket) do
    with [call_id, _secret] <- String.split(resume_token, ".", parts: 2),
         pid when not is_nil(pid) <- whereis(call_id),
         {:ok, pid, info} <- SystemsClock.call(pid, {:resume, socket, resume_token, opts}, 5_000) do
      {:ok, pid, info}
    else
      _ -> {:error, :resume_expired}
    end
  catch
    :exit, _ -> {:error, :resume_expired}
  end

  def resume(_resume_token, _socket, _opts), do: {:error, :resume_expired}

  @doc "The live `CallActor` pid of `call_id`, or nil."
  @spec whereis(String.t()) :: pid() | nil
  def whereis(call_id) when is_binary(call_id) do
    case :pg.get_members(@pg, {:call, call_id}) do
      [pid | _] -> pid
      [] -> nil
    end
  end

  def whereis(_call_id), do: nil

  @doc "Call information for a live call."
  @spec info(String.t()) :: {:ok, map()} | {:error, :call_not_found}
  def info(call_id) do
    case whereis(call_id) do
      nil -> {:error, :call_not_found}
      pid -> SystemsClock.call(pid, :info, 5_000)
    end
  catch
    :exit, _ -> {:error, :call_not_found}
  end

  @doc """
  True when the Group has a live call anywhere in the cluster. A call waiting
  for its lost WebSocket to resume does not count: a new call ends it.
  """
  def group_busy?(group_id), do: :pg.get_members(@pg, {:group_call, group_id}) != []

  # Every live call of the Group, a call waiting for a resume included.
  defp group_calls(group_id),
    do:
      :pg.get_members(@pg, {:group_call, group_id}) ++
        :pg.get_members(@pg, {:group_call_held, group_id})

  @doc """
  Ends an admitted call that no carrier socket has attached to, so its Group
  is free again before the attach timeout. `call_id` names the call; the
  WebSocket and Twilio sockets use it when their attach fails or their stream
  closes before `start`. A call with an attached socket ignores it.
  """
  @spec abandon(String.t(), atom()) :: :ok
  def abandon(call_id, reason) when is_atom(reason) do
    if pid = whereis(call_id), do: SystemsRuntime.Proc.send(pid, {:voice_abandon, nil, reason})
    :ok
  end

  @doc """
  Like `abandon/2` for a Twilio call that the carrier reports finished
  (status callback): the Group's unattached call with that `CallSid` ends.
  """
  @spec abandon_carrier_call(String.t(), String.t(), atom()) :: :ok
  def abandon_carrier_call(group_id, carrier_call_id, reason)
      when is_binary(group_id) and is_binary(carrier_call_id) and is_atom(reason) do
    for pid <- group_calls(group_id),
        do: SystemsRuntime.Proc.send(pid, {:voice_abandon, carrier_call_id, reason})

    :ok
  end

  @doc """
  Ends every live call of a deleted Group, Twilio and WebSocket alike: each
  plays a short notice and ends as `:revoked` (WebSocket close 4401).
  """
  @spec revoke_group(String.t()) :: :ok
  def revoke_group(group_id) when is_binary(group_id) do
    if SystemsRuntime.Proc.whereis(@pg) do
      for pid <- group_calls(group_id) ++ :pg.get_members(@pg, {:live_control_group, group_id}),
          do: SystemsRuntime.Proc.send(pid, {:voice_group_revoked, group_id})
    end

    :ok
  end

  @doc """
  Ends the Group's live call from `caller` after its binding is removed: a
  phone number removed from the Group's voice connect, or a Signal ACI
  removed from the Group's Signal connect. A short notice, then reason
  `:revoked`.
  """
  @spec revoke_caller(String.t(), String.t()) :: :ok
  def revoke_caller(group_id, e164) when is_binary(group_id) and is_binary(e164) do
    if SystemsRuntime.Proc.whereis(@pg) do
      for pid <- group_calls(group_id),
          do: SystemsRuntime.Proc.send(pid, {:voice_caller_revoked, group_id, e164})
    end

    :ok
  end

  @doc "Number of calls on this node."
  def local_call_count, do: length(:pg.get_local_members(@pg, :calls))

  @doc """
  Readiness facts for a voice route: whether admission would currently refuse
  for platform reasons. Group-specific checks stay with the caller.
  """
  @spec readiness() :: :ok | {:error, :disabled | :not_configured | :draining | :node_full}
  def readiness do
    with :ok <- not_draining(),
         {:ok, settings} <- load_settings(),
         :ok <- enabled(settings),
         :ok <- configured(settings, %{}) do
      node_capacity(settings)
    end
  end

  @doc "A new call ID: `vc_` and 26 Crockford base32 characters, time-ordered."
  def new_call_id do
    <<value::unsigned-size(128)>> =
      <<SystemsClock.system_time(:millisecond)::unsigned-size(48),
        SystemsRuntime.Proc.random_bytes(10)::binary>>

    "vc_" <> crockford(value, 26, [])
  end

  @alphabet ~c"0123456789ABCDEFGHJKMNPQRSTVWXYZ"
  defp crockford(_value, 0, acc), do: List.to_string(acc)

  defp crockford(value, n, acc),
    do:
      crockford(Bitwise.bsr(value, 5), n - 1, [Enum.at(@alphabet, Bitwise.band(value, 31)) | acc])

  defp not_draining do
    if SalixCluster.NodeLifecycle.draining?(), do: {:error, :draining}, else: :ok
  end

  defp load_settings do
    case Settings.get() do
      {:ok, settings} -> {:ok, settings}
      {:error, _reason} -> {:error, :not_configured}
    end
  end

  defp enabled(%{"enabled" => true}), do: :ok
  defp enabled(_settings), do: {:error, :disabled}

  # A text-only channel runs no voice model: it needs no voice model key, and no voice-seconds admission (the
  # Router's own model turns are metered by the agent as always).
  defp configured(_settings, %{text_only?: true}), do: :ok

  defp configured(settings, _attrs) do
    if present?(settings["openai_api_key"]), do: :ok, else: {:error, :not_configured}
  end

  defp voice_admission(%{text_only?: true}, _settings), do: {:ok, %{}}

  defp voice_admission(attrs, settings),
    do: authorize_decision(Map.put(attrs, :sku, settings["gpt_live_model"]))

  defp node_capacity(settings) do
    if local_call_count() >= settings["max_calls_per_node"],
      do: {:error, :node_full},
      else: :ok
  end

  defp group_free(group_id), do: if(group_busy?(group_id), do: {:error, :busy}, else: :ok)

  defp stream_token(:twilio, call_id, carrier_call_id, attrs) do
    token =
      StreamToken.mint(
        %{
          "call_id" => call_id,
          "connect_id" => attrs.connect_id,
          "group_id" => attrs.group_id,
          "carrier_call_id" => carrier_call_id
        },
        SystemsClock.system_time(:second)
      )

    {:ok, token}
  rescue
    _ -> {:error, :not_configured}
  end

  defp stream_token(_carrier, _call_id, _carrier_call_id, _attrs), do: {:ok, nil}

  defp present?(value), do: is_binary(value) and String.trim(value) != ""
end
