defmodule SalixMeet.Meeting do
  @moduledoc """
  One GenServer per live meeting. It holds
  leadership by CAS-renewing the `meet/{id}/state.json` object on an interval —
  the lease is folded into that object. Other writers (the join outbox,
  delivery) CAS the same object, so renewal fences on the leader's epoch, not on
  its last ETag: a claim by another node changes the epoch, and the process then
  **surrenders** (drops to standby).

  Join is at-most-once through the durable `SalixMeet.JoinDispatch` outbox.
  The Meeting process gates calls on live leadership, while the winning caller
  owns the bounded external runtime call. Replays and re-elections are
  resumable from S3, never from process memory.
  """
  use SystemsRuntime.Server
  require Logger

  alias SalixMeet.Store

  @renew_interval 10_000
  @max_pending_triggers 16
  @live_meeting_statuses ~w(active processing)

  def start_link(opts) do
    id = Keyword.fetch!(opts, :id)
    SystemsRuntime.Server.start_link(__MODULE__, opts, name: via(id))
  end

  @doc "Is this node currently the meeting leader?"
  @spec leader?(String.t()) :: boolean()
  def leader?(id) do
    case SystemsRuntime.Registry.lookup(SalixMeet.Registry, id) do
      [{pid, _}] -> SystemsRuntime.Server.call(pid, :leader?)
      [] -> false
    end
  end

  @doc "Request to join (at most once). Returns the `join_requested_at` timestamp."
  @spec join(String.t()) :: {:ok, integer()} | {:error, term()}
  def join(id) do
    case SystemsRuntime.Registry.lookup(SalixMeet.Registry, id) do
      [{pid, _}] ->
        if SystemsRuntime.Server.call(pid, :leader?),
          do: SalixMeet.JoinDispatch.run(id),
          else: {:error, :not_leader}

      [] ->
        {:error, :not_running}
    end
  end

  @doc """
  Trigger asynchronous immediate join dispatch (and any pending start notice or
  meeting trigger delivery) on the meeting leader without blocking the caller.
  """
  @spec request_join_async(String.t()) :: :ok | {:error, term()}
  def request_join_async(id) when is_binary(id) and id != "" do
    with :ok <- ensure_meeting_process(id) do
      case SystemsRuntime.Registry.lookup(SalixMeet.Registry, id) do
        [{pid, _}] ->
          SystemsRuntime.Server.cast(pid, :trigger_join)
          :ok

        [] ->
          {:error, :not_running}
      end
    end
  end

  defp ensure_meeting_process(id) do
    case SalixMeet.Application.start_meeting(id) do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
      {:error, {:already_present, _pid}} -> :ok
      {:error, _} = error -> error
    end
  end

  @doc false
  @spec pending_join_work?(map() | nil) :: boolean()
  def pending_join_work?(doc) when is_map(doc) do
    meeting_state = doc["state"] || %{}

    needs_compensating_leave?(meeting_state) or
      needs_immediate_join?(doc) or
      needs_start_notice?(meeting_state) or
      needs_join_notice?(meeting_state) or
      needs_trigger_delivery?(meeting_state)
  end

  def pending_join_work?(_doc), do: false

  @doc false
  @spec append_pending_trigger(String.t(), map()) :: {:ok, map()} | {:error, term()}
  def append_pending_trigger(meeting_id, trigger)
      when is_binary(meeting_id) and meeting_id != "" and is_map(trigger) do
    full_key = {__MODULE__, :append_trigger_full, meeting_id}
    Process.delete(full_key)

    result =
      Store.update_state_retrying(meeting_id, fn current ->
        current = current || %{}

        if current["status"] in SalixMeet.RuntimeEvents.terminal_statuses() do
          Process.put(full_key, false)
          current
        else
          case merge_pending_triggers(pending_triggers(current), trigger) do
            {:ok, triggers} ->
              Process.put(full_key, false)

              current
              |> Map.delete("pending_trigger")
              |> Map.put("pending_triggers", triggers)

            {:error, :too_many_pending_triggers} ->
              Process.put(full_key, true)
              current
          end
        end
      end)

    full? = Process.delete(full_key) == true

    cond do
      full? -> {:error, :too_many_pending_triggers}
      match?({:ok, %{"state" => _}, _etag}, result) -> {:ok, elem(result, 1)["state"]}
      match?({:error, _}, result) -> result
      true -> {:error, :unexpected_update_result}
    end
  end

  @doc false
  @spec pending_triggers(map() | nil) :: [map()]
  def pending_triggers(meeting_state) when is_map(meeting_state) do
    list =
      meeting_state["pending_triggers"]
      |> List.wrap()
      |> Enum.filter(&(is_map(&1) and map_size(&1) > 0))

    legacy =
      case meeting_state["pending_trigger"] do
        %{} = trig when map_size(trig) > 0 -> [trig]
        _ -> []
      end

    (legacy ++ list)
    |> Enum.uniq_by(&trigger_key/1)
  end

  def pending_triggers(_meeting_state), do: []

  @doc false
  @spec resume_pending_join(String.t(), map() | nil) :: :ok | {:error, term()}
  def resume_pending_join(meeting_id, doc) when is_binary(meeting_id) and meeting_id != "" do
    if pending_join_work?(doc) do
      request_join_async(meeting_id)
    else
      :ok
    end
  end

  def resume_pending_join(_meeting_id, _doc), do: :ok

  @doc "Stops a locally running meeting process on this node, if any."
  @spec stop_local(String.t()) :: :ok
  def stop_local(id) when is_binary(id) and id != "" do
    if SystemsRuntime.Proc.whereis(SalixMeet.Registry) do
      case SystemsRuntime.Registry.lookup(SalixMeet.Registry, id) do
        [{pid, _}] ->
          if SystemsRuntime.Proc.whereis(SalixMeet.MeetingSup) do
            _ = SystemsRuntime.DynamicSupervisor.terminate_child(SalixMeet.MeetingSup, pid)
          else
            _ = SystemsRuntime.Server.stop(pid, :normal, 1_000)
          end

          :ok

        [] ->
          :ok
      end
    else
      :ok
    end
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  @doc "Stops every meeting process for `id` across all connected nodes."
  @spec stop_cluster(String.t()) :: :ok
  def stop_cluster(id) when is_binary(id) and id != "" do
    nodes = [node() | Node.list()]
    _ = :erpc.multicall(nodes, __MODULE__, :stop_local, [id], 5_000)
    :ok
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp via(id), do: {:via, SystemsRuntime.Registry, {SalixMeet.Registry, id}}

  @impl true
  def init(opts) do
    state = %{
      id: Keyword.fetch!(opts, :id),
      node: Keyword.get(opts, :node, to_string(node())),
      interval: Keyword.get(opts, :interval_ms, @renew_interval),
      etag: nil,
      doc: nil,
      live_work_ref: nil,
      join_work_ref: nil
    }

    {:ok, state, {:continue, :acquire}}
  end

  @impl true
  def handle_continue(:acquire, state), do: {:noreply, tick(state)}

  @impl true
  def handle_cast(:trigger_join, %{join_work_ref: ref} = state) when is_reference(ref),
    do: {:noreply, state}

  def handle_cast(:trigger_join, state) do
    state =
      if leader_held?(state) do
        refresh_doc(state)
      else
        acquire_or_renew(state)
      end

    {:noreply, maybe_run_join_work(state)}
  end

  @impl true
  def handle_info(:tick, state), do: {:noreply, tick(state)}

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{live_work_ref: ref} = state),
    do: {:noreply, %{state | live_work_ref: nil}}

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{join_work_ref: ref} = state),
    do: {:noreply, %{state | join_work_ref: nil}}

  def handle_info({:DOWN, _ref, :process, _pid, _reason}, state),
    do: {:noreply, state}

  @impl true
  def handle_call(:leader?, _from, state), do: {:reply, leader_held?(state), state}

  defp leader_held?(state), do: state.etag != nil and state.doc["leader_node"] == state.node

  defp tick(state) do
    state = acquire_or_renew(state)
    state = maybe_run_join_work(state)
    state = maybe_run_live_work(state)
    SystemsClock.send_after(SystemsRuntime.Proc.self(), :tick, state.interval)
    state
  end

  defp maybe_run_join_work(%{join_work_ref: ref} = state) when is_reference(ref), do: state

  defp maybe_run_join_work(state) do
    cond do
      not leader_held?(state) ->
        state

      pending_join_work?(state.doc) ->
        id = state.id
        spawn_join_work(state, fn -> run_join_work(id) end)

      true ->
        state
    end
  end

  defp spawn_join_work(state, work) do
    {_pid, ref} = spawn_monitor(work)
    %{state | join_work_ref: ref}
  end

  defp needs_compensating_leave?(meeting_state) when is_map(meeting_state) do
    present_compensating_leave?(meeting_state["pending_compensating_leave"]) or
      (meeting_state["status"] in SalixMeet.RuntimeEvents.terminal_statuses() and
         get_in(meeting_state, ["join_dispatch", "status"]) == "dispatching" and
         meeting_state["runtime_source"] != "lark_bot")
  end

  defp needs_compensating_leave?(_meeting_state), do: false

  defp present_compensating_leave?(true), do: true
  defp present_compensating_leave?(v) when is_binary(v) and v != "", do: true
  defp present_compensating_leave?(_), do: false

  defp needs_start_notice?(meeting_state) when is_map(meeting_state) do
    meeting_state["pending_start_notice"] == true
  end

  defp needs_start_notice?(_meeting_state), do: false

  defp needs_immediate_join?(doc) when is_map(doc) do
    meeting_state = doc["state"] || %{}
    dispatch_status = get_in(meeting_state, ["join_dispatch", "status"])

    meeting_state["pending_immediate_join"] == true and
      meeting_state["status"] not in SalixMeet.RuntimeEvents.terminal_statuses() and
      (dispatch_status != "dispatched" or Store.join_retry_candidate?(doc))
  end

  defp needs_immediate_join?(_doc), do: false

  defp needs_join_notice?(meeting_state) when is_map(meeting_state) do
    is_map(meeting_state["pending_join_notice"]) and
      map_size(meeting_state["pending_join_notice"]) > 0
  end

  defp needs_join_notice?(_meeting_state), do: false

  defp needs_trigger_delivery?(meeting_state) when is_map(meeting_state) do
    has_trigger? = pending_triggers(meeting_state) != []

    has_trigger? and
      (meeting_state["status"] in SalixMeet.RuntimeEvents.terminal_statuses() or
         get_in(meeting_state, ["join_dispatch", "status"]) in ["dispatched", "abandoned"] or
         meeting_state["status"] == "active")
  end

  defp needs_trigger_delivery?(_meeting_state), do: false

  defp run_join_work(id) do
    case Store.get(id) do
      {:ok, doc, _etag} ->
        maybe_compensate_terminal_leave(id, doc)
        maybe_dispatch_immediate_join(id, doc)
        maybe_deliver_start_notice(id)
        maybe_deliver_pending_join_notice(id)
        maybe_deliver_pending_trigger(id)

      {:error, _reason} ->
        :ok
    end
  rescue
    error ->
      Logger.warning("meeting #{id} async join work crashed: #{Exception.message(error)}")
      :ok
  end

  defp maybe_compensate_terminal_leave(id, doc) do
    if needs_compensating_leave?(doc["state"]) do
      _ = SalixMeet.JoinDispatch.compensate_terminal_join_leave(id, doc)
    end

    :ok
  end

  defp maybe_deliver_start_notice(id) do
    case Store.get(id) do
      {:ok, %{"state" => meeting_state}, _etag} ->
        cond do
          meeting_state["pending_start_notice"] != true ->
            :ok

          meeting_state["status"] in (@live_meeting_statuses ++
                                        SalixMeet.RuntimeEvents.terminal_statuses()) ->
            clear_state_keys(id, ["pending_start_notice"])

          true ->
            result = safe_deliver_start_notice(id, meeting_state)

            case result do
              :ok ->
                clear_state_keys(id, ["pending_start_notice"])

              {:ok, _} ->
                clear_state_keys(id, ["pending_start_notice"])

              {:error, reason} ->
                Logger.warning("meeting #{id} async start notice failed: #{inspect(reason)}")
                :ok
            end
        end

      _ ->
        :ok
    end

    :ok
  end

  defp safe_deliver_start_notice(id, meeting_state) do
    case meeting_state["provider"] do
      "comma" -> SalixMeet.CommaProvider.deliver_start_notice(id, meeting_state)
      "feishu" -> SalixMeet.FeishuProvider.deliver_start_notice(id, meeting_state)
      "lark" -> SalixMeet.LarkProvider.deliver_start_notice(id, meeting_state)
      _ -> :ok
    end
  rescue
    error ->
      Logger.warning("meeting #{id} async start notice crashed: #{Exception.message(error)}")
      {:error, {:exception, Exception.message(error)}}
  catch
    kind, reason ->
      Logger.warning("meeting #{id} async start notice exited: #{inspect({kind, reason})}")
      {:error, {kind, reason}}
  end

  defp maybe_dispatch_immediate_join(id, doc) do
    meeting_state = doc["state"] || %{}

    cond do
      not needs_immediate_join?(doc) ->
        :ok

      get_in(meeting_state, ["join_dispatch", "status"]) == "abandoned" ->
        recover_abandoned_immediate_join(id, meeting_state)

      true ->
        case SalixMeet.JoinDispatch.run(id) do
          {:ok, _joined_at} ->
            clear_state_keys(id, ["pending_immediate_join"])

          {:error, reason}
          when reason in [
                 :join_in_progress,
                 :join_liveness_unavailable,
                 :lost,
                 :join_not_claimable
               ] ->
            :ok

          {:error, {:join_dispatch_checkpoint_failed, _reason}} ->
            :ok

          {:error, {:join_deferred, _reason}} ->
            :ok

          {:error, :terminal_meeting} ->
            clear_state_keys(id, [
              "pending_immediate_join",
              "pending_start_notice",
              "pending_trigger",
              "pending_triggers"
            ])

          {:error, :abandoned} ->
            case Store.get(id) do
              {:ok, %{"state" => fresh_state}, _etag} ->
                if fresh_state["status"] in SalixMeet.RuntimeEvents.terminal_statuses() do
                  clear_state_keys(id, [
                    "pending_immediate_join",
                    "pending_start_notice",
                    "pending_trigger",
                    "pending_triggers"
                  ])
                else
                  recover_abandoned_immediate_join(id, fresh_state)
                end

              _ ->
                :ok
            end

          {:error, {:join_abandoned, {:already_in_meeting, _existing_id}}} ->
            finalize_already_in_meeting(id)

          {:error, reason} ->
            finalize_immediate_join_failure(id, format_join_error(reason))
        end
    end

    :ok
  end

  defp recover_abandoned_immediate_join(id, meeting_state) do
    last_error = to_string(get_in(meeting_state, ["join_dispatch", "last_error"]) || "")

    cond do
      String.contains?(last_error, "cancelled_by_user") or
          String.contains?(last_error, "terminal_meeting") ->
        clear_state_keys(id, [
          "pending_immediate_join",
          "pending_start_notice",
          "pending_trigger",
          "pending_triggers"
        ])

      String.contains?(last_error, "already_in_meeting") ->
        finalize_already_in_meeting(id)

      true ->
        error_text = if last_error == "", do: "join_abandoned", else: last_error
        finalize_immediate_join_failure(id, error_text)
    end
  end

  defp maybe_deliver_pending_join_notice(id) do
    case Store.get(id) do
      {:ok, %{"state" => meeting_state}, _etag} ->
        if needs_join_notice?(meeting_state) do
          case notify_join_status(id, meeting_state, meeting_state["pending_join_notice"]) do
            :ok ->
              clear_state_keys(id, ["pending_join_notice"])

            {:ok, _} ->
              clear_state_keys(id, ["pending_join_notice"])

            {:error, reason} ->
              Logger.warning("meeting #{id} async join notice failed: #{inspect(reason)}")
              :ok
          end
        end

      _ ->
        :ok
    end

    :ok
  end

  defp maybe_deliver_pending_trigger(id) do
    case Store.get(id) do
      {:ok, %{"state" => meeting_state}, _etag} ->
        triggers = pending_triggers(meeting_state)

        cond do
          triggers == [] ->
            :ok

          meeting_state["status"] in SalixMeet.RuntimeEvents.terminal_statuses() or
              get_in(meeting_state, ["join_dispatch", "status"]) == "abandoned" ->
            clear_state_keys(id, ["pending_trigger", "pending_triggers"])

          get_in(meeting_state, ["join_dispatch", "status"]) == "dispatched" or
              meeting_state["status"] == "active" ->
            Enum.each(triggers, fn trigger ->
              case SalixMeet.Runtime.deliver_event(
                     meeting_state["tenant_id"],
                     meeting_state["group_id"],
                     trigger
                   ) do
                {:ok, _result} ->
                  remove_delivered_trigger(id, trigger_key(trigger))

                {:error, reason} ->
                  Logger.warning(
                    "meeting #{id} async trigger delivery failed: #{inspect(reason)}"
                  )
              end
            end)

          true ->
            :ok
        end

      _ ->
        :ok
    end

    :ok
  end

  defp remove_delivered_trigger(id, delivered_key) do
    _ =
      Store.update_state_retrying(id, fn current ->
        current = current || %{}

        remaining =
          current
          |> pending_triggers()
          |> Enum.reject(&(trigger_key(&1) == delivered_key))

        next = Map.delete(current, "pending_trigger")

        if remaining == [] do
          Map.delete(next, "pending_triggers")
        else
          Map.put(next, "pending_triggers", remaining)
        end
      end)

    :ok
  end

  defp merge_pending_triggers(existing, new_trigger) do
    key = trigger_key(new_trigger)

    cond do
      Enum.any?(existing, &(trigger_key(&1) == key)) ->
        {:ok, existing}

      length(existing) >= @max_pending_triggers ->
        {:error, :too_many_pending_triggers}

      true ->
        {:ok, existing ++ [new_trigger]}
    end
  end

  defp trigger_key(trigger) when is_map(trigger) do
    cond do
      is_binary(trigger["source_message_id"]) and String.trim(trigger["source_message_id"]) != "" ->
        String.trim(trigger["source_message_id"])

      is_binary(trigger["event_id"]) and String.trim(trigger["event_id"]) != "" ->
        String.trim(trigger["event_id"])

      true ->
        Integer.to_string(:erlang.phash2(trigger))
    end
  end

  defp trigger_key(other), do: Integer.to_string(:erlang.phash2(other))

  defp finalize_already_in_meeting(id) do
    now = SystemsClock.system_time(:second)
    now_ms = SystemsClock.system_time(:millisecond)

    _ =
      Store.update_state_retrying(id, fn current ->
        current = current || %{}

        next =
          current
          |> Map.delete("pending_immediate_join")
          |> Map.delete("pending_start_notice")

        cond do
          next["status"] in SalixMeet.RuntimeEvents.terminal_statuses() ->
            next
            |> Map.delete("pending_trigger")
            |> Map.delete("pending_triggers")

          next["status"] in @live_meeting_statuses ->
            next

          get_in(next, ["join_dispatch", "status"]) in ["dispatched", "dispatching"] ->
            next

          true ->
            delivery =
              (next["delivery"] || %{})
              |> Map.put("status", "skipped")
              |> Map.put("skipped_reason", "already_in_meeting")
              |> Map.put("updated_at", now_ms)

            next
            |> Map.delete("pending_trigger")
            |> Map.delete("pending_triggers")
            |> Map.put("status", "failed")
            |> Map.put("error", "already_in_meeting")
            |> Map.put("left_at", next["left_at"] || now)
            |> Map.put("updated_at", now)
            |> Map.put("delivery", delivery)
            |> Map.put("pending_join_notice", %{
              "type" => "status",
              "status" => "already_in_meeting"
            })
        end
      end)

    :ok
  end

  defp finalize_immediate_join_failure(id, error_text) do
    now = SystemsClock.system_time(:second)
    transition_key = {__MODULE__, :transitioned_to_failed, id}
    Process.delete(transition_key)

    updated_state =
      case Store.update_state_retrying(id, fn current ->
             current = current || %{}
             dispatch_status = get_in(current, ["join_dispatch", "status"])

             cond do
               current["status"] in SalixMeet.RuntimeEvents.terminal_statuses() ->
                 Process.put(transition_key, false)

                 current
                 |> Map.delete("pending_immediate_join")
                 |> Map.delete("pending_start_notice")
                 |> Map.delete("pending_trigger")
                 |> Map.delete("pending_triggers")

               current["status"] in @live_meeting_statuses ->
                 Process.put(transition_key, false)

                 current
                 |> Map.delete("pending_immediate_join")
                 |> Map.delete("pending_start_notice")

               dispatch_status in ["dispatched", "dispatching"] ->
                 Process.put(transition_key, false)
                 current

               true ->
                 Process.put(transition_key, true)

                 current
                 |> Map.delete("pending_immediate_join")
                 |> Map.delete("pending_start_notice")
                 |> Map.delete("pending_trigger")
                 |> Map.delete("pending_triggers")
                 |> Map.put("status", "failed")
                 |> Map.put("error", error_text)
                 |> Map.put("left_at", current["left_at"] || now)
                 |> Map.put("updated_at", now)
             end
           end) do
        {:ok, %{"state" => state}, _etag} -> state
        _ -> nil
      end

    transitioned? = Process.delete(transition_key) == true

    if transitioned? and is_map(updated_state) and updated_state["provider"] == "comma" do
      _ = SalixMeet.CommaProvider.sync_failed_live_status(updated_state)
    end

    :ok
  end

  defp clear_state_keys(id, keys) when is_list(keys) do
    _ =
      Store.update_state_retrying(id, fn current ->
        Enum.reduce(keys, current || %{}, &Map.delete(&2, &1))
      end)

    :ok
  end

  defp notify_join_status(id, state, event) do
    notifier =
      SystemsRuntime.get_env(
        :salix_meet,
        :meeting_status_notifier_mod,
        SalixMeet.ProviderDispatcher
      )

    notifier.notify(id, state, event)
  rescue
    error ->
      Logger.warning(
        "meeting #{id} async join status notify crashed: #{Exception.message(error)}"
      )

      {:error, {:exception, Exception.message(error)}}
  catch
    kind, reason ->
      Logger.warning("meeting #{id} async join status notify exited: #{inspect({kind, reason})}")
      {:error, {kind, reason}}
  end

  defp format_join_error({:join_failed, msg}) when is_binary(msg), do: msg
  defp format_join_error({:join_abandoned, reason}), do: format_join_error(reason)
  defp format_join_error(reason) when is_binary(reason), do: reason
  defp format_join_error(reason), do: inspect(reason)

  defp refresh_doc(%{node: node, doc: %{"epoch" => epoch}} = state) do
    case Store.get(state.id) do
      {:ok, %{"leader_node" => ^node, "epoch" => ^epoch} = doc, etag} ->
        %{state | doc: doc, etag: etag}

      {:ok, _doc, _etag} ->
        %{state | doc: nil, etag: nil}

      {:error, _} ->
        state
    end
  end

  defp refresh_doc(state), do: %{state | doc: nil, etag: nil}

  defp maybe_run_live_work(%{live_work_ref: ref} = state) when is_reference(ref), do: state

  defp maybe_run_live_work(state) do
    id = state.id

    cond do
      not leader_held?(state) ->
        state

      # Lark holds this bot in the meeting: the leader reads what Lark heard,
      # and the copilot answers what that read brought.
      SalixMeet.LarkBot.live?(state.doc) ->
        spawn_live_work(state, fn ->
          _ = SalixMeet.LarkBot.poll(id)
          if copilot_enabled?(), do: SalixMeet.Ports.Copilot.maybe_speak(id)
        end)

      copilot_enabled?() and active?(state.doc) ->
        spawn_live_work(state, fn -> SalixMeet.Ports.Copilot.maybe_speak(id) end)

      true ->
        state
    end
  end

  defp spawn_live_work(state, work) do
    {_pid, ref} = spawn_monitor(work)
    %{state | live_work_ref: ref}
  end

  defp active?(doc), do: get_in(doc || %{}, ["state", "status"]) == "active"

  defp copilot_enabled?, do: SystemsRuntime.get_env(:salix_meet, :copilot_enabled, true)

  # Standby: (re)load the state object — resumable across restarts/elections —
  # then try to claim leadership by CAS.
  defp acquire_or_renew(%{etag: nil} = state) do
    case load(state.id) do
      {:ok, _doc, etag} -> claim(%{state | etag: etag})
      {:error, _} -> state
    end
  end

  # Leader: CAS-renew the epoch it holds; a lost epoch surrenders (fail-closed).
  defp acquire_or_renew(state) do
    case Store.renew_leader(state.id, state.node, state.doc["epoch"]) do
      {:ok, doc, etag} ->
        %{state | doc: doc, etag: etag}

      {:error, :lost} ->
        Logger.info("meeting #{state.id}: surrendered leadership (CAS lost)")
        %{state | doc: nil, etag: nil}

      {:error, {:held_by, _, _}} ->
        %{state | doc: nil, etag: nil}

      _ ->
        %{state | doc: nil, etag: nil}
    end
  end

  defp claim(state) do
    case Store.claim_leader(state.id, state.node, state.etag) do
      {:ok, doc, etag} ->
        Logger.info("meeting #{state.id}: leader on #{state.node}")
        %{state | doc: doc, etag: etag}

      _ ->
        %{state | doc: nil, etag: nil}
    end
  end

  # Resumable load: create-once on first sight, otherwise read the existing doc.
  defp load(id) do
    case Store.create_once(id) do
      {:ok, doc, etag} -> {:ok, doc, etag}
      {:error, :exists} -> Store.get(id)
      other -> other
    end
  end
end
