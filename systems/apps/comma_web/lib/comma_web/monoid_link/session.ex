defmodule CommaWeb.MonoidLink.Session do
  @moduledoc """
  Per-room supervised session bridging a `monoid.link` E2EE room to
  `CommaWeb.MonoidLink.Agent`.

  Uses strong-consistency OTP `:global` registration inside
  `SystemsRuntime.Proc.global_trans/2` (keyed on `caller_pid`, never `node()`,
  so concurrent same-node calls serialize properly) with ONE 5-tuple global name
  per Session PID: `{:monoid_link_session, scope, user_id, session_id, invite_fp}`.

  Key guarantees:
    * `stop_for_user/3` calls only the target session PID (found by exact
      `session_id` match in `:global`), never scanning or blocking unrelated
      rooms of the same user.
    * Graceful `:global` conflict resolution (`resolve_global_conflict/3` sends
      `:duplicate_room_conflict` instead of `:kill`, so the loser runs full
      cleanup and exits `:normal`).
    * Two-phase handoff (`:await_joined` -> `:confirm_handoff`): `Session` waits
      in `:pending_join` until `{:await_joined, join_deadline_ms}` arrives (so
      caller death before handoff never consumes a one-time invite), keeps
      `caller_mon_ref` alive with a `2_000ms` ack timer, and does NOT start any
      LLM turn until `:confirm_handoff` completes.
    * Caller-side absolute `deadline_ms` for computer calls capped by
      `computer_reply_timeout_ms`; rejects expired deadlines before dispatching
      `cli.computer` (both in the server callback and inside the spawned task);
      re-checks offer usability before hanging on `pending_computer_calls`.
    * Asynchronous deduplicated `refresh_offers` (`status_task`) versioned by
      `offers_version` so stale snapshots never overwrite newer wait events.
    * Explicit `shutdown: 20_000` on the child spec; parallel `:cancel_cli`
      broadcast across all in-flight tasks with a single shared `1_500ms` grace
      window and concurrent `Proc.exit(pid, :kill)` with a single shared `500ms`
      wait window (`14s < 20s` total).
    * Propagates `cli.leave` `:timeout` / `"already_running"` as `504 stop_timeout`
      and other failures as `502 leave_failed`.
  """

  use SystemsRuntime.Server, restart: :temporary
  require Logger
  require SystemsRuntime.Proc

  alias CommaWeb.MonoidLink.{Agent, CLI, MeetingListener}
  alias SalixAgent.EventArchive.Emit

  @default_scope CommaWeb.MonoidLink
  @registry CommaWeb.MonoidLink.Registry
  @supervisor CommaWeb.MonoidLink.Sessions
  @task_supervisor CommaWeb.MonoidLink.Tasks
  @default_max_sessions_per_user 10
  @default_join_timeout_ms 15_000
  @default_computer_reply_timeout_ms 30_000
  @default_stop_timeout_ms 15_000
  @handoff_ack_timeout_ms 2_000
  @cancel_grace_ms 1_500
  @force_kill_wait_ms 500
  @max_pending_messages 50
  @max_early_replies 32
  @max_recent_computer_refs 64
  @max_line_buffer_bytes 512_000
  @max_transcript_entries 500
  @max_transcript_bytes 131_072
  @max_transcript_seen 2_048
  @max_transcript_speaker_bytes 256
  @max_finalized_call_ids 64
  @max_closed_call_ids 64
  @max_idle_reopen_call_ids 64
  @max_billing_stopped_call_ids 64
  @max_failed_final_snapshots 8
  @max_minutes_seen_seqs 64
  @max_pending_meeting_requests 8
  @max_listener_restarts 3
  @listener_restart_base_ms 1_000
  @default_meeting_drain_wait_ms 12_000
  @listener_stop_timeout_ms 500
  @empty_transcript_reply "目前还没有收到会议语音转写内容"
  @billing_unavailable_notice "Comma billing is unavailable for this workspace, so meeting transcription paused. Check Comma Settings → Usage & billing to continue."
  @billing_transient_notice "Comma billing is temporarily unavailable, so voice transcription has stopped listening to this call. Text chat is not affected."
  @fatal_billing_reasons [
    :insufficient_credits,
    :missing_account,
    :account_inactive,
    :missing_pricing,
    :media_billing_context_missing
  ]
  @terminal_exit_codes [3, 10, 11, 12]
  @terminal_events ~w(disconnected revoked room_ended expired superseded)
  @terminal_server_states ~w(disconnected revoked room_ended expired)

  @doc "Starts a new supervised per-room session guarded by `:global.trans` on `caller_pid`."
  @spec start_session(map()) :: {:ok, map()} | {:error, term()}
  def start_session(attrs) when is_map(attrs) do
    user = Map.fetch!(attrs, :user)
    workspace = Map.fetch!(attrs, :workspace)
    user_id = user["id"]
    max_sessions = max_sessions_per_user(attrs)
    scope = attrs[:scope] || attrs[:pg_scope] || @default_scope
    supervisor = attrs[:supervisor] || @supervisor
    join_timeout_ms = attrs[:join_timeout_ms] || @default_join_timeout_ms
    join_deadline_ms = SystemsClock.monotonic_time(:millisecond) + join_timeout_ms
    caller_pid = SystemsRuntime.Proc.self()

    with {:ok, server_url} <- CLI.validate_server_url(attrs[:server_url]),
         {:ok, invite} <- CLI.validate_invite(attrs[:invite]),
         {:ok, bot_name} <- CLI.validate_bot_name(attrs[:bot_name]) do
      invite_fp = invite_fingerprint(server_url, invite)

      session_id =
        "mlk_" <> Base.url_encode64(SystemsRuntime.Proc.random_bytes(12), padding: false)

      # Key lock requester by caller_pid (NEVER node(), which is reentrant for same-node concurrency!).
      start_result =
        SystemsRuntime.Proc.global_trans({{:monoid_link_user, scope, user_id}, caller_pid}, fn ->
          if SystemsClock.monotonic_time(:millisecond) >= join_deadline_ms do
            {:error, :join_timeout}
          else
            names = :global.registered_names()

            cond do
              Enum.any?(
                names,
                &match?({:monoid_link_session, ^scope, ^user_id, _sid, ^invite_fp}, &1)
              ) ->
                {:error, :already_joined}

              Enum.count(names, &match?({:monoid_link_session, ^scope, ^user_id, _sid, _fp}, &1)) >=
                  max_sessions ->
                {:error, :too_many_sessions}

              true ->
                spec = %{
                  id: session_id,
                  start:
                    {__MODULE__, :start_link,
                     [
                       %{
                         session_id: session_id,
                         scope: scope,
                         caller_pid: caller_pid,
                         user: user,
                         workspace: workspace,
                         server_url: server_url,
                         invite: invite,
                         invite_fp: invite_fp,
                         bot_name: bot_name,
                         cli_mod: attrs[:cli_mod] || default_cli_mod(),
                         cli_opts: attrs[:cli_opts] || [],
                         agent_opts: attrs[:agent_opts] || [],
                         task_supervisor: attrs[:task_supervisor] || @task_supervisor,
                         tmp_root: attrs[:tmp_root] || System.tmp_dir!(),
                         computer_reply_timeout_ms:
                           attrs[:computer_reply_timeout_ms] || @default_computer_reply_timeout_ms,
                         wait_reconnect_base_ms: attrs[:wait_reconnect_base_ms] || 1_000,
                         wait_timeout_reconnect_ms: attrs[:wait_timeout_reconnect_ms] || 100,
                         meeting_listener_starter: attrs[:meeting_listener_starter],
                         meeting_drain_wait_ms:
                           attrs[:meeting_drain_wait_ms] || @default_meeting_drain_wait_ms,
                         listener_restart_base_ms:
                           attrs[:listener_restart_base_ms] || @listener_restart_base_ms
                       }
                     ]},
                  restart: :temporary,
                  shutdown: 20_000
                }

                SystemsRuntime.DynamicSupervisor.start_child(supervisor, spec)
            end
          end
        end)

      case start_result do
        {:ok, pid} ->
          await_session_join(pid, join_deadline_ms)

        {:error, reason} ->
          {:error, unwrap_shutdown_reason(reason)}
      end
    end
  end

  defp await_session_join(pid, join_deadline_ms) do
    remaining_ms = join_deadline_ms - SystemsClock.monotonic_time(:millisecond)

    if remaining_ms <= 0 do
      _ = safe_stop_pid(pid)
      {:error, :join_timeout}
    else
      case SystemsRuntime.Server.call(pid, {:await_joined, join_deadline_ms}, remaining_ms) do
        {:ok, view} ->
          case SystemsRuntime.Server.call(pid, :confirm_handoff, @handoff_ack_timeout_ms) do
            :ok ->
              {:ok, view}

            {:error, reason} ->
              _ = safe_stop_pid(pid)
              {:error, reason}
          end

        {:error, reason} ->
          {:error, reason}
      end
    end
  catch
    :exit, {:shutdown, reason} ->
      {:error, reason}

    :exit, {:timeout, _} ->
      _ = safe_stop_pid(pid)
      {:error, :join_timeout}

    :exit, _reason ->
      {:error, :join_failed}
  end

  @doc false
  def resolve_global_conflict(_name, pid1, pid2) do
    {winner, loser} = if pid1 < pid2, do: {pid1, pid2}, else: {pid2, pid1}
    SystemsRuntime.Proc.send(loser, :duplicate_room_conflict)
    winner
  end

  defp global_user_session_pids(scope, user_id) do
    :global.registered_names()
    |> Enum.filter(&match?({:monoid_link_session, ^scope, ^user_id, _sid, _fp}, &1))
    |> Enum.flat_map(fn name ->
      case :global.whereis_name(name) do
        pid when is_pid(pid) -> [pid]
        _ -> []
      end
    end)
    |> Enum.uniq()
  end

  defp global_exact_session_pid(scope, user_id, session_id) do
    Enum.find_value(:global.registered_names(), fn
      {:monoid_link_session, ^scope, ^user_id, ^session_id, _fp} = name ->
        case :global.whereis_name(name) do
          pid when is_pid(pid) -> pid
          _ -> nil
        end

      _ ->
        nil
    end)
  end

  defp invite_fingerprint(server_url, invite) do
    :crypto.hash(:sha256, server_url <> "\n" <> invite)
  end

  defp unwrap_shutdown_reason({:shutdown, reason}), do: reason
  defp unwrap_shutdown_reason(reason), do: reason

  def start_link(init_arg) do
    SystemsRuntime.Server.start_link(__MODULE__, init_arg, name: via(init_arg.session_id))
  end

  @doc "Lists active sessions owned by `user_id` across all cluster nodes via `:global`."
  @spec list_for_user(String.t(), atom()) :: [map()]
  def list_for_user(user_id, scope \\ @default_scope) when is_binary(user_id) do
    scope
    |> global_user_session_pids(user_id)
    |> Enum.flat_map(fn pid ->
      try do
        case SystemsRuntime.Server.call(pid, {:public_view_for_user, user_id}, 2_000) do
          {:ok, view} -> [view]
          _ -> []
        end
      catch
        :exit, _ -> []
      end
    end)
    |> Enum.sort_by(& &1["session_id"])
  end

  @doc "Looks up a local session PID by `session_id`."
  @spec whereis(String.t()) :: pid() | nil
  def whereis(session_id) when is_binary(session_id) do
    case SystemsRuntime.Registry.lookup(@registry, session_id) do
      [{pid, _user_id}] -> pid
      [] -> nil
    end
  end

  @doc """
  Stops and cleans up the exact session owned by `user_id` by calling only the
  target session PID (never scanning or blocking unrelated rooms of the same user).
  """
  @spec stop_for_user(String.t(), String.t(), keyword()) ::
          :ok | {:error, :not_found | :stop_timeout | :leave_failed}
  def stop_for_user(user_id, session_id, opts \\ [])
      when is_binary(user_id) and is_binary(session_id) do
    scope = Keyword.get(opts, :scope, Keyword.get(opts, :pg_scope, @default_scope))
    timeout_ms = Keyword.get(opts, :timeout_ms, @default_stop_timeout_ms)

    case global_exact_session_pid(scope, user_id, session_id) do
      nil ->
        {:error, :not_found}

      pid ->
        try do
          case SystemsRuntime.Server.call(
                 pid,
                 {:leave_and_stop_for_user_session, user_id, session_id},
                 timeout_ms
               ) do
            :ok -> await_down(pid, timeout_ms)
            {:error, :stop_timeout} -> {:error, :stop_timeout}
            {:error, :leave_failed} -> {:error, :leave_failed}
            {:error, :not_found} -> {:error, :not_found}
          end
        catch
          :exit, {:timeout, _} -> {:error, :stop_timeout}
          :exit, _ -> {:error, :not_found}
        end
    end
  end

  @doc """
  Executes a verified `computer` action through the owning Session using a
  caller-computed absolute `deadline_ms` so outer `Server.call` always outlives
  the Session's internal reply timer.
  """
  @spec execute_computer(pid(), String.t(), map(), timeout()) :: {:ok, map()} | {:error, term()}
  def execute_computer(session_pid, ref, action_spec, timeout_ms \\ 35_000)
      when is_pid(session_pid) and is_binary(ref) and is_map(action_spec) do
    now_ms = SystemsClock.monotonic_time(:millisecond)

    outer_deadline_ms =
      cond do
        timeout_ms == :infinity ->
          now_ms + @default_computer_reply_timeout_ms

        is_integer(timeout_ms) and timeout_ms <= 0 ->
          now_ms

        true ->
          margin = min(5_000, div(timeout_ms, 5))
          now_ms + max(timeout_ms - margin, 1)
      end

    SystemsRuntime.Server.call(
      session_pid,
      {:computer_call, ref, action_spec, outer_deadline_ms},
      timeout_ms
    )
  catch
    :exit, {:timeout, _} ->
      {:error, :computer_reply_timeout}

    :exit, _ ->
      {:error, :session_stopped}
  end

  @doc false
  def max_sessions_per_user(attrs \\ %{}) do
    attrs[:max_sessions_per_user] ||
      SystemsRuntime.get_env(:comma_web, :monoid_link_max_sessions_per_user) ||
      @default_max_sessions_per_user
  end

  defp via(session_id), do: {:via, SystemsRuntime.Registry, {@registry, session_id}}

  defp default_cli_mod, do: SystemsRuntime.get_env(:comma_web, :monoid_link_cli_mod, CLI)

  defp await_down(pid, timeout_ms) do
    ref = SystemsRuntime.Proc.monitor(pid)
    timer = SystemsClock.send_after(SystemsRuntime.Proc.self(), {:stop_timeout, ref}, timeout_ms)

    SystemsRuntime.Proc.receive do
      {:DOWN, ^ref, :process, ^pid, _} ->
        _ = SystemsClock.cancel_timer(timer)
        :ok

      {:stop_timeout, ^ref} ->
        SystemsRuntime.Proc.demonitor(ref, [:flush])
        {:error, :stop_timeout}
    end
  end

  defp safe_stop_pid(pid) do
    SystemsRuntime.Server.stop(pid, :normal, 2_000)
  catch
    :exit, _ -> :ok
  end

  # ---- Server callbacks ----

  @impl true
  def init(arg) do
    SystemsRuntime.Proc.trap_exit(true)

    %{
      session_id: session_id,
      scope: scope,
      caller_pid: caller_pid,
      user: user,
      workspace: workspace,
      server_url: server_url,
      invite: invite,
      invite_fp: invite_fp,
      bot_name: bot_name,
      cli_mod: cli_mod,
      cli_opts: cli_opts,
      agent_opts: agent_opts,
      task_supervisor: task_supervisor,
      tmp_root: tmp_root
    } = arg

    case register_global_session(scope, user["id"], session_id, invite_fp) do
      :ok ->
        caller_mon_ref = SystemsRuntime.Proc.monitor(caller_pid)
        home_dir = Path.join(tmp_root, "comma-mlk-#{session_id}")
        File.mkdir_p!(home_dir)
        File.chmod!(home_dir, 0o700)
        _ = SystemsRuntime.Registry.update_value(@registry, session_id, fn _ -> user["id"] end)

        state = %{
          session_id: session_id,
          scope: scope,
          user: user,
          user_id: user["id"],
          workspace: workspace,
          server_url: server_url,
          invite: invite,
          invite_fp: invite_fp,
          home_dir: home_dir,
          room_number: nil,
          bot_name: bot_name,
          cli_mod: cli_mod,
          cli_opts: cli_opts,
          agent_opts: agent_opts,
          task_supervisor: task_supervisor,
          status: :pending_join,
          joined?: false,
          stopping?: false,
          cleaned_up?: false,
          caller_pid: caller_pid,
          caller_mon_ref: caller_mon_ref,
          caller_handed_off?: false,
          handoff_ack_timer: nil,
          join_waiters: [],
          join_task: nil,
          status_task: nil,
          status_refresh_pending?: false,
          wait_handle: nil,
          wait_reconnect_timer: nil,
          wait_reconnect_attempts: 0,
          wait_reconnect_base_ms: arg.wait_reconnect_base_ms,
          wait_timeout_reconnect_ms: arg.wait_timeout_reconnect_ms,
          line_buffer: "",
          computer_offers: %{},
          offers_version: 0,
          computer_tasks: %{},
          pending_computer_calls: %{},
          early_computer_replies: %{},
          early_reply_order: :queue.new(),
          recent_computer_refs: %{},
          recent_computer_ref_order: :queue.new(),
          computer_reply_timeout_ms: arg.computer_reply_timeout_ms,
          pending_messages: [],
          meeting_call_id: nil,
          meeting_transcript: :queue.new(),
          meeting_transcript_count: 0,
          meeting_transcript_bytes: 0,
          meeting_dropped_chunks_count: 0,
          meeting_trimmed_segments_count: 0,
          meeting_transcript_seen: MapSet.new(),
          meeting_transcript_seen_order: :queue.new(),
          meeting_finalized_call_ids: MapSet.new(),
          meeting_finalized_order: :queue.new(),
          meeting_closed_call_ids: MapSet.new(),
          meeting_closed_order: :queue.new(),
          meeting_idle_reopen_after_seq: %{},
          meeting_idle_reopen_order: :queue.new(),
          meeting_last_seen_seq: -1,
          meeting_billing_stopped_call_ids: MapSet.new(),
          meeting_billing_stopped_order: :queue.new(),
          meeting_in_flight_final_call_id: nil,
          meeting_in_flight_final_snapshot: nil,
          meeting_in_flight_final_reopenable?: false,
          meeting_failed_final_snapshots: %{},
          meeting_failed_final_order: :queue.new(),
          meeting_minutes_seen_seqs: MapSet.new(),
          meeting_minutes_seen_order: :queue.new(),
          meeting_listener: nil,
          meeting_listener_starter: arg[:meeting_listener_starter],
          meeting_ticket_task: nil,
          meeting_refresh_task: nil,
          meeting_drain_timer: nil,
          meeting_drain_call_id: nil,
          meeting_drain_reopenable?: false,
          meeting_drain_wait_ms: arg[:meeting_drain_wait_ms] || @default_meeting_drain_wait_ms,
          meeting_listener_restart_call_id: nil,
          meeting_listener_restart_count: 0,
          meeting_listener_restart_timer: nil,
          meeting_call_started_at_ms: nil,
          meeting_listener_instance_seq: 0,
          listener_restart_base_ms: arg[:listener_restart_base_ms] || @listener_restart_base_ms,
          turn_task: nil,
          turn_retry_timer: nil,
          turn_retry_attempts: 0,
          billing_notice_sent?: false,
          leave_result: :ok
        }

        {:ok, state}

      {:error, reason} ->
        {:stop, {:shutdown, reason}}
    end
  end

  defp register_global_session(scope, user_id, session_id, invite_fp) do
    me = SystemsRuntime.Proc.self()
    name = {:monoid_link_session, scope, user_id, session_id, invite_fp}

    case :global.register_name(name, me, &__MODULE__.resolve_global_conflict/3) do
      :yes -> :ok
      :no -> {:error, :already_joined}
    end
  end

  defp unregister_global_session(scope, user_id, session_id, invite_fp) do
    name = {:monoid_link_session, scope, user_id, session_id, invite_fp}

    if :global.whereis_name(name) == SystemsRuntime.Proc.self() do
      :global.unregister_name(name)
    end

    :ok
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  @impl true
  def handle_call({:await_joined, _join_deadline_ms}, _from, %{stopping?: true} = state) do
    {:reply, {:error, :session_stopped}, state}
  end

  def handle_call(
        {:await_joined, join_deadline_ms},
        {from_pid, _} = from,
        %{status: :pending_join} = state
      ) do
    cond do
      from_pid != state.caller_pid ->
        {:reply, {:error, :invalid_caller}, state}

      join_deadline_ms - SystemsClock.monotonic_time(:millisecond) <= 0 ->
        state = demonitor_caller(state)
        state = begin_stop_and_cleanup(state)
        {:stop, :normal, {:error, :join_timeout}, state}

      true ->
        %{
          cli_mod: cli_mod,
          caller_pid: caller_pid,
          server_url: server_url,
          home_dir: home_dir,
          invite: invite,
          bot_name: bot_name,
          cli_opts: cli_opts
        } = state

        session_pid = SystemsRuntime.Proc.self()

        state = %{
          state
          | status: :joining,
            invite: nil,
            join_waiters: [from | state.join_waiters]
        }

        case start_monitored_task(state.task_supervisor, fn ->
               task_remaining = join_deadline_ms - SystemsClock.monotonic_time(:millisecond)

               result =
                 cond do
                   not SystemsRuntime.Proc.alive?(caller_pid) ->
                     {:error, :caller_exited}

                   task_remaining <= 0 ->
                     {:error, :join_timeout}

                   true ->
                     cli_mod.join(
                       server_url,
                       home_dir,
                       invite,
                       bot_name,
                       Keyword.put(cli_opts, :timeout_ms, task_remaining)
                     )
                 end

               SystemsRuntime.Proc.send(session_pid, {:join_result, result})
             end) do
          {:ok, task} ->
            {:noreply, %{state | join_task: task}}

          {:error, reason} ->
            state = finish_join_failure(state, reason)
            {:stop, :normal, state}
        end
    end
  end

  def handle_call({:await_joined, _join_deadline_ms}, _from, %{status: status} = state)
      when status in [:joined, :pending_admit] do
    # Keep caller_mon_ref alive until :confirm_handoff arrives!
    state = ensure_handoff_ack_timer(state)
    {:reply, {:ok, public_view(state)}, state}
  end

  def handle_call({:await_joined, _join_deadline_ms}, from, state) do
    {:noreply, %{state | join_waiters: [from | state.join_waiters]}}
  end

  def handle_call(:confirm_handoff, _from, %{stopping?: true} = state) do
    {:reply, {:error, :session_stopped}, state}
  end

  def handle_call(:confirm_handoff, _from, state) do
    if state.handoff_ack_timer, do: _ = SystemsClock.cancel_timer(state.handoff_ack_timer)
    state = demonitor_caller(%{state | handoff_ack_timer: nil, caller_handed_off?: true})

    state =
      cond do
        is_binary(state.meeting_call_id) and
          not call_blocked_for_live_events?(state, state.meeting_call_id) and
            not call_billing_stopped?(state, state.meeting_call_id) ->
          maybe_start_meeting_listener(state, state.meeting_call_id)

        true ->
          maybe_probe_active_meeting(state)
      end

    {:noreply, state} = maybe_start_next_turn(state)
    {:reply, :ok, state}
  end

  def handle_call({:public_view_for_user, user_id}, _from, %{user_id: user_id} = state) do
    if state.stopping?,
      do: {:reply, {:error, :not_found}, state},
      else: {:reply, {:ok, public_view(state)}, state}
  end

  def handle_call({:public_view_for_user, _other_user}, _from, state) do
    {:reply, {:error, :not_found}, state}
  end

  def handle_call(:public_view, _from, state) do
    {:reply, public_view(state), state}
  end

  def handle_call(
        {:leave_and_stop_for_user_session, user_id, session_id},
        _from,
        %{user_id: user_id, session_id: session_id} = state
      ) do
    state = begin_stop_and_cleanup(state)
    {:stop, :normal, leave_reply(state.leave_result), state}
  end

  def handle_call({:leave_and_stop_for_user_session, _other_user, _other_sid}, _from, state) do
    {:reply, {:error, :not_found}, state}
  end

  def handle_call(:leave_and_stop, _from, state) do
    state = begin_stop_and_cleanup(state)
    {:stop, :normal, leave_reply(state.leave_result), state}
  end

  def handle_call({:computer_call, _ref, _spec, _deadline_ms}, _from, %{stopping?: true} = state) do
    {:reply, {:error, :session_stopped}, state}
  end

  def handle_call({:computer_call, _ref, _spec, _deadline_ms}, _from, %{joined?: false} = state) do
    {:reply, {:error, :not_joined}, state}
  end

  def handle_call({:computer_call, raw_ref, action_spec, outer_deadline_ms}, from, state) do
    now_ms = SystemsClock.monotonic_time(:millisecond)
    effective_deadline_ms = min(outer_deadline_ms, now_ms + state.computer_reply_timeout_ms)

    if effective_deadline_ms <= now_ms do
      {:reply, {:error, :timeout}, state}
    else
      with {:ok, ref} <- CLI.validate_ref(raw_ref),
           {:ok, offer} <- check_offer_usable(state.computer_offers, ref),
           :ok <- CLI.check_offer_action(offer, action_spec) do
        session_pid = SystemsRuntime.Proc.self()
        call_token = SystemsRuntime.Proc.make_ref()

        %{
          cli_mod: cli_mod,
          server_url: server_url,
          home_dir: home_dir,
          room_number: room_number,
          cli_opts: cli_opts
        } = state

        case start_monitored_task(state.task_supervisor, fn ->
               task_remaining = effective_deadline_ms - SystemsClock.monotonic_time(:millisecond)

               result =
                 if task_remaining <= 0 do
                   {:error, :timeout}
                 else
                   cli_mod.computer(
                     server_url,
                     home_dir,
                     room_number,
                     ref,
                     action_spec,
                     Keyword.put(cli_opts, :timeout_ms, task_remaining)
                   )
                 end

               SystemsRuntime.Proc.send(session_pid, {:computer_cli_result, call_token, result})
             end) do
          {:ok, task} ->
            entry = %{
              from: from,
              ref: ref,
              sender: offer[:sender],
              deadline_ms: effective_deadline_ms,
              task: task
            }

            {:noreply,
             %{state | computer_tasks: Map.put(state.computer_tasks, call_token, entry)}}

          {:error, reason} ->
            {:reply, {:error, reason}, state}
        end
      else
        {:error, reason} ->
          {:reply, {:error, reason}, state}
      end
    end
  end

  # ---- conflict & handoff timeout ----

  @impl true
  def handle_info(:duplicate_room_conflict, state) do
    state = begin_stop_and_cleanup(state)
    {:stop, :normal, state}
  end

  def handle_info(:handoff_ack_timeout, %{caller_handed_off?: false} = state) do
    state = %{state | handoff_ack_timer: nil}
    state = begin_stop_and_cleanup(state)
    {:stop, :normal, state}
  end

  def handle_info(:handoff_ack_timeout, state),
    do: {:noreply, %{state | handoff_ack_timer: nil}}

  # ---- join completion ----

  def handle_info({:join_result, _result}, %{stopping?: true} = state) do
    {:noreply, %{state | join_task: clear_task_ref(state.join_task)}}
  end

  def handle_info({:join_result, {:ok, join_result}}, state) when is_map(join_result) do
    state = %{state | join_task: clear_task_ref(state.join_task)}
    server_state = to_string(join_result["server_state"] || "")

    cond do
      server_state in @terminal_server_states ->
        state = finish_join_failure(state, String.to_atom(server_state))
        {:stop, :normal, state}

      true ->
        room_number = extract_room_number(join_result)

        case CLI.validate_room_number(room_number) do
          {:ok, valid_room} ->
            state = %{state | room_number: valid_room, joined?: true}

            case state.cli_mod.open_wait(
                   state.server_url,
                   state.home_dir,
                   valid_room,
                   state.cli_opts
                 ) do
              {:ok, wait_handle} ->
                offers =
                  %{}
                  |> merge_offers(join_result)
                  |> apply_message_computer_events(List.wrap(join_result["messages"]))

                public_status =
                  if server_state == "pending_redeem", do: :pending_admit, else: :joined

                state =
                  state
                  |> set_offers(offers)
                  |> Map.merge(%{
                    wait_handle: wait_handle,
                    status: public_status,
                    wait_reconnect_attempts: 0
                  })

                state =
                  if state.join_waiters != [] do
                    view = public_view(state)

                    for waiter <- state.join_waiters,
                        do: SystemsRuntime.Server.reply(waiter, {:ok, view})

                    ensure_handoff_ack_timer(%{state | join_waiters: []})
                  else
                    state
                  end

                state = enqueue_post_join_messages(state, join_result)
                maybe_start_next_turn(state)

              {:error, reason} ->
                state = finish_join_failure(state, reason)
                {:stop, :normal, state}
            end

          {:error, reason} ->
            state = finish_join_failure(state, reason)
            {:stop, :normal, state}
        end
    end
  end

  def handle_info({:join_result, {:error, reason}}, state) do
    state = %{state | join_task: clear_task_ref(state.join_task)}
    state = finish_join_failure(state, reason)
    {:stop, :normal, state}
  end

  # ---- async status refresh completion ----

  def handle_info({:status_result, req_version, result}, state) do
    state = %{state | status_task: clear_task_ref(state.status_task)}

    state =
      cond do
        state.stopping? ->
          %{state | status_refresh_pending?: false}

        req_version != state.offers_version or state.status_refresh_pending? ->
          refresh_offers_async(%{state | status_refresh_pending?: false})

        match?({:ok, %{"computers" => list}} when is_list(list), result) ->
          {:ok, %{"computers" => list}} = result
          replaced = Enum.reduce(list, %{}, &put_offer/2)

          state
          |> set_offers(replaced)
          |> fail_pending_missing_offers(replaced)

        true ->
          state
      end

    maybe_start_next_turn(state)
  end

  # ---- wait stream Port messages ----

  def handle_info({port, {:data, {:eol, line}}}, %{wait_handle: port, stopping?: false} = state) do
    combined = state.line_buffer <> line

    if byte_size(combined) > @max_line_buffer_bytes do
      Logger.warning("monoid_link_wait_line_oversized bytes=#{byte_size(combined)}")
      {:noreply, %{state | line_buffer: ""}}
    else
      handle_wait_line(combined, %{state | line_buffer: ""})
    end
  end

  def handle_info(
        {port, {:data, {:noeol, chunk}}},
        %{wait_handle: port, stopping?: false} = state
      ) do
    if byte_size(state.line_buffer) + byte_size(chunk) > @max_line_buffer_bytes do
      Logger.warning("monoid_link_wait_buffer_overflow")
      {:noreply, %{state | line_buffer: ""}}
    else
      {:noreply, %{state | line_buffer: state.line_buffer <> chunk}}
    end
  end

  def handle_info({port, {:exit_status, status}}, %{wait_handle: port, stopping?: false} = state) do
    state = %{state | wait_handle: nil, line_buffer: ""}

    if status in @terminal_exit_codes do
      state = begin_stop_and_cleanup(state)
      {:stop, :normal, state}
    else
      {:noreply, schedule_wait_reconnect(state, status)}
    end
  end

  def handle_info(:reconnect_wait, %{stopping?: false, joined?: true, wait_handle: nil} = state) do
    state = %{state | wait_reconnect_timer: nil}

    case state.cli_mod.open_wait(
           state.server_url,
           state.home_dir,
           state.room_number,
           state.cli_opts
         ) do
      {:ok, wait_handle} ->
        {:noreply, %{state | wait_handle: wait_handle}}

      {:error, _reason} ->
        {:noreply, schedule_wait_reconnect(state, 8)}
    end
  end

  def handle_info(:reconnect_wait, state),
    do: {:noreply, %{state | wait_reconnect_timer: nil}}

  # ---- deterministic mock wait stream seam ----

  def handle_info(
        {:monoid_link_event, handle, event},
        %{wait_handle: handle, stopping?: false} = state
      )
      when is_map(event) do
    handle_payload(event, state)
  end

  def handle_info(
        {:monoid_link_wait_closed, handle, status},
        %{wait_handle: handle, stopping?: false} = state
      ) do
    if status in @terminal_exit_codes or
         status in [:revoked, :disconnected, :room_ended, :expired, :superseded] do
      state = begin_stop_and_cleanup(state)
      {:stop, :normal, state}
    else
      state = %{state | wait_handle: nil, line_buffer: ""}
      {:noreply, schedule_wait_reconnect(state, if(is_integer(status), do: status, else: 8))}
    end
  end

  # ---- async computer CLI result & reply timeout ----

  def handle_info({:computer_cli_result, call_token, result}, state) do
    case Map.pop(state.computer_tasks, call_token) do
      {nil, _} ->
        {:noreply, state}

      {%{from: from, ref: ref, sender: sender, deadline_ms: deadline_ms, task: task},
       computer_tasks} ->
        if task && task.mon_ref, do: SystemsRuntime.Proc.demonitor(task.mon_ref, [:flush])
        state = %{state | computer_tasks: computer_tasks}

        state =
          if state.stopping? do
            SystemsRuntime.Server.reply(from, {:error, :session_stopped})
            state
          else
            handle_computer_cli_outcome(state, from, ref, sender, deadline_ms, result)
          end

        maybe_start_next_turn(state)
    end
  end

  def handle_info({:computer_reply_timeout, req_id}, state) do
    case Map.pop(state.pending_computer_calls, req_id) do
      {nil, _} ->
        {:noreply, state}

      {%{from: from}, pending} ->
        SystemsRuntime.Server.reply(from, {:error, {:computer_reply_timeout, req_id}})
        {:noreply, %{state | pending_computer_calls: pending}}
    end
  end

  # ---- turn lifecycle & retry ----

  def handle_info({:turn_result, task_ref, result}, %{turn_task: %{ref: task_ref}} = state) do
    if state.turn_task.mon_ref,
      do: SystemsRuntime.Proc.demonitor(state.turn_task.mon_ref, [:flush])

    state = %{state | turn_task: nil, turn_retry_attempts: 0}
    state = settle_in_flight_final_minutes(state, result)

    cond do
      state.stopping? ->
        {:noreply, state}

      leave_requested?(result) ->
        state = begin_stop_and_cleanup(state)
        {:stop, :normal, state}

      true ->
        state =
          case result do
            {:error, :insufficient_credits, %{notice_sent: notice_sent?}} ->
              %{state | billing_notice_sent?: state.billing_notice_sent? or notice_sent?}

            _ ->
              state
          end

        maybe_start_next_turn(state)
    end
  end

  def handle_info(:retry_turn, %{stopping?: false} = state) do
    maybe_start_next_turn(%{state | turn_retry_timer: nil})
  end

  def handle_info(:retry_turn, state), do: {:noreply, %{state | turn_retry_timer: nil}}

  # ---- direct monoid.stream MeetingListener events ----

  def handle_info(
        {:meeting_ticket_result, :probe, result},
        %{meeting_ticket_task: %{call_id: :probe}} = state
      ) do
    if state.meeting_ticket_task.mon_ref,
      do: SystemsRuntime.Proc.demonitor(state.meeting_ticket_task.mon_ref, [:flush])

    state = %{state | meeting_ticket_task: nil}

    case result do
      {:ok, %{"call_id" => call_id} = ticket} when is_binary(call_id) and call_id != "" ->
        cond do
          state.stopping? or not state.caller_handed_off? ->
            {:noreply, state}

          not is_nil(state.meeting_listener) ->
            {:noreply, state}

          call_blocked_for_live_events?(state, call_id) or call_billing_stopped?(state, call_id) ->
            {:noreply, state}

          is_binary(state.meeting_call_id) and state.meeting_call_id != call_id ->
            {:noreply, state}

          true ->
            state =
              state
              |> maybe_close_replaced_call(call_id)
              |> switch_meeting_call(call_id)
              |> launch_meeting_listener(call_id, ticket)

            {:noreply, state}
        end

      {:error, :no_active_meeting} ->
        {:noreply, state}

      {:error, reason} ->
        Logger.warning("monoid_link_meeting_probe_failed reason=#{safe_reason(reason)}")

        if is_nil(state.meeting_listener) and not state.stopping? and state.caller_handed_off? do
          {:noreply, schedule_meeting_listener_restart(state, :probe)}
        else
          {:noreply, state}
        end

      _other ->
        {:noreply, state}
    end
  end

  def handle_info(
        {:meeting_ticket_result, call_id, result},
        %{meeting_ticket_task: %{call_id: call_id}} = state
      ) do
    if state.meeting_ticket_task.mon_ref,
      do: SystemsRuntime.Proc.demonitor(state.meeting_ticket_task.mon_ref, [:flush])

    state = %{state | meeting_ticket_task: nil}

    cond do
      state.stopping? or call_billing_stopped?(state, call_id) ->
        {:noreply, state}

      call_blocked_for_live_events?(state, call_id) or state.meeting_call_id != call_id ->
        {:noreply, state}

      match?({:ok, %{}}, result) ->
        {:ok, ticket} = result
        ticket_call_id = ticket["call_id"] || ticket[:call_id]

        if is_binary(ticket_call_id) and ticket_call_id != "" and ticket_call_id != call_id do
          Logger.warning("monoid_link_meeting_ticket_call_mismatch")
          {:noreply, state}
        else
          {:noreply, launch_meeting_listener(state, call_id, ticket)}
        end

      result == {:error, :no_active_meeting} ->
        {:noreply, state}

      true ->
        Logger.warning(
          "monoid_link_meeting_ticket_failed reason=#{safe_reason(elem_or_self(result))}"
        )

        {:noreply, schedule_meeting_listener_restart(state, call_id)}
    end
  end

  def handle_info({:meeting_ticket_result, _stale_call_id, _result}, state), do: {:noreply, state}

  def handle_info(
        {:monoid_link_refresh_ticket, call_id, listener_pid},
        %{meeting_listener: %{call_id: call_id, pid: listener_pid}, stopping?: false} = state
      ) do
    cond do
      call_blocked_for_live_events?(state, call_id) or call_billing_stopped?(state, call_id) ->
        {:noreply, state}

      not is_nil(state.meeting_refresh_task) ->
        {:noreply, state}

      true ->
        session_pid = SystemsRuntime.Proc.self()

        %{
          cli_mod: cli_mod,
          server_url: server_url,
          home_dir: home_dir,
          room_number: room_number,
          bot_name: bot_name,
          cli_opts: cli_opts
        } = state

        ticket_opts = Keyword.put_new(cli_opts, :name, bot_name)

        case start_monitored_task(state.task_supervisor, fn ->
               result = cli_mod.meeting_ticket(server_url, home_dir, room_number, ticket_opts)

               SystemsRuntime.Proc.send(
                 session_pid,
                 {:meeting_refresh_ticket_result, call_id, listener_pid, result}
               )
             end) do
          {:ok, task} ->
            {:noreply, %{state | meeting_refresh_task: Map.put(task, :call_id, call_id)}}

          {:error, reason} ->
            Logger.warning(
              "monoid_link_ticket_refresh_start_failed reason=#{safe_reason(reason)}"
            )

            SystemsRuntime.Proc.send(
              listener_pid,
              {:monoid_link_ticket_updated, call_id, {:error, reason}}
            )

            {:noreply, state}
        end
    end
  end

  def handle_info({:monoid_link_refresh_ticket, _call_id, _pid}, state), do: {:noreply, state}

  def handle_info(
        {:meeting_refresh_ticket_result, call_id, listener_pid, result},
        %{meeting_refresh_task: %{call_id: call_id}} = state
      ) do
    if state.meeting_refresh_task.mon_ref,
      do: SystemsRuntime.Proc.demonitor(state.meeting_refresh_task.mon_ref, [:flush])

    state = %{state | meeting_refresh_task: nil}

    if is_pid(listener_pid) and SystemsRuntime.Proc.alive?(listener_pid) do
      SystemsRuntime.Proc.send(listener_pid, {:monoid_link_ticket_updated, call_id, result})
    end

    {:noreply, state}
  end

  def handle_info({:meeting_refresh_ticket_result, _call_id, _pid, _result}, state),
    do: {:noreply, state}

  def handle_info(
        {:restart_meeting_listener, :probe},
        %{meeting_listener_restart_call_id: :probe, stopping?: false} = state
      ) do
    state = %{state | meeting_listener_restart_timer: nil}
    {:noreply, maybe_probe_active_meeting(state)}
  end

  def handle_info(
        {:restart_meeting_listener, call_id},
        %{meeting_listener_restart_call_id: call_id, stopping?: false} = state
      ) do
    state = %{state | meeting_listener_restart_timer: nil}

    if state.meeting_call_id == call_id and
         not call_blocked_for_live_events?(state, call_id) and
         not call_billing_stopped?(state, call_id) do
      {:noreply, maybe_start_meeting_listener(state, call_id)}
    else
      {:noreply, state}
    end
  end

  def handle_info({:restart_meeting_listener, _stale_call_id}, state),
    do: {:noreply, %{state | meeting_listener_restart_timer: nil}}

  def handle_info({:monoid_link_audio_transcript, call_id, entry}, %{stopping?: false} = state)
      when is_binary(call_id) and is_map(entry) do
    words = entry[:words] || entry["words"] || ""

    allowed? =
      is_binary(words) and String.trim(words) != "" and
        (call_id == state.meeting_drain_call_id or
           not call_blocked_for_live_events?(state, call_id))

    if allowed? do
      meeting =
        %{
          "kind" => "transcript",
          "call_id" => call_id,
          "words" => words,
          "seq" => entry[:seq] || entry["seq"],
          "start_ms" => entry[:start_ms] || entry["start_ms"],
          "end_ms" => entry[:end_ms] || entry["end_ms"],
          "speaker" => entry[:speaker] || entry["speaker"] || ""
        }
        |> Enum.reject(fn {_k, v} -> is_nil(v) end)
        |> Map.new()

      meta_msg = %{
        "audio_listener" => true,
        "instance_id" => entry[:instance_id] || entry["instance_id"],
        "instance_seq" => entry[:instance_seq] || entry["instance_seq"] || 0
      }

      next_state =
        if call_id == state.meeting_drain_call_id do
          append_meeting_transcript(state, meeting, meta_msg)
        else
          state
          |> maybe_close_replaced_call(call_id)
          |> switch_meeting_call(call_id)
          |> append_meeting_transcript(meeting, meta_msg)
        end

      {:noreply, next_state}
    else
      {:noreply, state}
    end
  end

  def handle_info({:monoid_link_audio_transcript, _call_id, _entry}, state), do: {:noreply, state}

  def handle_info(
        {:monoid_link_audio_transcript_dropped, call_id, count},
        %{stopping?: false} = state
      )
      when is_binary(call_id) and is_integer(count) and count > 0 do
    allowed? =
      call_id == state.meeting_drain_call_id or
        not call_blocked_for_live_events?(state, call_id)

    if allowed? do
      next_state =
        if call_id == state.meeting_drain_call_id do
          Map.update!(state, :meeting_dropped_chunks_count, &(&1 + count))
        else
          state
          |> maybe_close_replaced_call(call_id)
          |> switch_meeting_call(call_id)
          |> Map.update!(:meeting_dropped_chunks_count, &(&1 + count))
        end

      {:noreply, next_state}
    else
      {:noreply, state}
    end
  end

  def handle_info({:monoid_link_audio_transcript_dropped, _call_id, _count}, state),
    do: {:noreply, state}

  def handle_info({:monoid_link_billing_exhausted, call_id, reason}, %{stopping?: false} = state) do
    handle_meeting_billing_halted(state, call_id, reason)
  end

  def handle_info({:monoid_link_billing_exhausted, call_id}, %{stopping?: false} = state) do
    handle_meeting_billing_halted(state, call_id, :insufficient_credits)
  end

  def handle_info(
        {:monoid_link_listener_stable, call_id},
        %{
          stopping?: false,
          meeting_listener: %{call_id: call_id},
          meeting_listener_restart_call_id: call_id
        } = state
      ) do
    {:noreply, %{state | meeting_listener_restart_count: 0}}
  end

  def handle_info({:monoid_link_listener_stable, _call_id}, state), do: {:noreply, state}

  def handle_info({:monoid_link_listener_kicked, call_id, _reason}, %{stopping?: false} = state)
      when is_binary(call_id) do
    state =
      state
      |> clear_idle_reopen(call_id)
      |> mark_call_closed(call_id)
      |> cancel_meeting_listener_restart(call_id)
      |> cancel_meeting_ticket_task_for_call(call_id)
      |> stop_meeting_listener_for_call(call_id)

    {:noreply, state}
  end

  def handle_info(
        {:monoid_link_listener_ended, call_id, "alone_timeout"},
        %{stopping?: false} = state
      )
      when is_binary(call_id) do
    state = begin_idle_timeout_end_or_drain(state, call_id)
    maybe_start_next_turn(state)
  end

  def handle_info({:monoid_link_listener_ended, call_id, _reason}, %{stopping?: false} = state)
      when is_binary(call_id) do
    state = begin_meeting_end_or_drain(state, call_id)
    maybe_start_next_turn(state)
  end

  def handle_info(
        {:monoid_link_listener_drained, call_id},
        %{meeting_drain_call_id: call_id} = state
      ) do
    state = finish_meeting_drain_and_finalize(state, call_id)
    maybe_start_next_turn(state)
  end

  def handle_info({:monoid_link_listener_drained, _other_call_id}, state), do: {:noreply, state}

  def handle_info({:meeting_drain_timeout, call_id}, %{meeting_drain_call_id: call_id} = state) do
    state = finish_meeting_drain_and_finalize(state, call_id)
    maybe_start_next_turn(state)
  end

  def handle_info({:meeting_drain_timeout, _stale_call_id}, state), do: {:noreply, state}

  # ---- caller & task monitor exits ----

  def handle_info({:DOWN, mon_ref, :process, _pid, _reason}, %{caller_mon_ref: mon_ref} = state)
      when is_reference(mon_ref) do
    state = %{state | caller_mon_ref: nil}
    state = begin_stop_and_cleanup(state)
    {:stop, :normal, state}
  end

  def handle_info({:DOWN, mon_ref, :process, _pid, reason}, state) do
    cond do
      match?(%{mon_ref: ^mon_ref}, state.join_task) ->
        state = %{state | join_task: nil}

        if state.status == :joining and not state.stopping? do
          Logger.warning("monoid_link_join_task_down reason=#{safe_reason(reason)}")
          state = finish_join_failure(state, :join_failed)
          {:stop, :normal, state}
        else
          {:noreply, state}
        end

      match?(%{mon_ref: ^mon_ref}, state.status_task) ->
        state = %{state | status_task: nil}

        state =
          if state.status_refresh_pending? and not state.stopping? do
            refresh_offers_async(%{state | status_refresh_pending?: false})
          else
            %{state | status_refresh_pending?: false}
          end

        maybe_start_next_turn(state)

      match?(%{mon_ref: ^mon_ref}, state.turn_task) ->
        Logger.warning("monoid_link_turn_task_down reason=#{safe_reason(reason)}")
        sent_flag = state.turn_task[:minutes_sent_flag]
        state = settle_crashed_in_flight_final_minutes(%{state | turn_task: nil}, sent_flag)
        if state.stopping?, do: {:noreply, state}, else: maybe_start_next_turn(state)

      match?(%{mon_ref: ^mon_ref}, state.meeting_ticket_task) ->
        %{call_id: ticket_call_id} = state.meeting_ticket_task
        Logger.warning("monoid_link_meeting_ticket_task_down reason=#{safe_reason(reason)}")
        state = %{state | meeting_ticket_task: nil}

        cond do
          state.stopping? or not state.caller_handed_off? ->
            {:noreply, state}

          ticket_call_id == :probe and is_nil(state.meeting_listener) ->
            {:noreply, schedule_meeting_listener_restart(state, :probe)}

          is_binary(ticket_call_id) and state.meeting_call_id == ticket_call_id and
            not call_blocked_for_live_events?(state, ticket_call_id) and
              not call_billing_stopped?(state, ticket_call_id) ->
            {:noreply, schedule_meeting_listener_restart(state, ticket_call_id)}

          true ->
            {:noreply, state}
        end

      match?(%{mon_ref: ^mon_ref}, state.meeting_refresh_task) ->
        Logger.warning("monoid_link_meeting_refresh_task_down reason=#{safe_reason(reason)}")
        {:noreply, %{state | meeting_refresh_task: nil}}

      match?(%{mon_ref: ^mon_ref}, state.meeting_listener) ->
        %{call_id: listener_call_id} = state.meeting_listener
        state = %{state | meeting_listener: nil}

        cond do
          state.meeting_drain_call_id == listener_call_id and not state.stopping? ->
            state = finish_meeting_drain_and_finalize(state, listener_call_id)
            maybe_start_next_turn(state)

          not state.stopping? and
            state.meeting_call_id == listener_call_id and
            not call_blocked_for_live_events?(state, listener_call_id) and
              not call_billing_stopped?(state, listener_call_id) ->
            Logger.warning(
              "monoid_link_listener_exited_unexpectedly reason=#{safe_reason(reason)}"
            )

            {:noreply, schedule_meeting_listener_restart(state, listener_call_id)}

          true ->
            {:noreply, state}
        end

      true ->
        {matched_token, _} =
          Enum.find(state.computer_tasks, {nil, nil}, fn {_tok, entry} ->
            match?(%{task: %{mon_ref: ^mon_ref}}, entry)
          end)

        if matched_token do
          {%{from: from}, rest} = Map.pop(state.computer_tasks, matched_token)
          SystemsRuntime.Server.reply(from, {:error, :computer_task_failed})
          maybe_start_next_turn(%{state | computer_tasks: rest})
        else
          {:noreply, state}
        end
    end
  end

  def handle_info({:EXIT, _pid, _reason}, state), do: {:noreply, state}
  def handle_info(_other, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    _ = begin_stop_and_cleanup(state)
    :ok
  end

  # ---- payload parsing (v0.1.41 batch format) ----

  defp handle_wait_line(line, state) do
    case CLI.decode_wait_line(line) do
      {:ok, payload} when is_map(payload) -> handle_payload(payload, state)
      _ -> {:noreply, state}
    end
  end

  defp handle_payload(payload, state) do
    state =
      if valid_non_error_payload?(payload) do
        %{state | wait_reconnect_attempts: 0}
      else
        state
      end

    event_kind = to_string(payload["event"] || payload["code"] || payload["type"] || "")
    force_bump? = event_kind in ["computer_offer", "computer_revoked"]
    state = set_offers(state, merge_offers(state.computer_offers, payload), force_bump?)
    events = List.wrap(payload["events"])
    pre_join? = payload["pre_join"] == true

    state =
      if state.status == :pending_admit and not pre_join? and valid_non_error_payload?(payload) do
        %{state | status: :joined}
      else
        state
      end

    cond do
      event_kind in @terminal_events or terminal_in_events?(events) ->
        state = begin_stop_and_cleanup(state)
        {:stop, :normal, state}

      event_kind == "peer_agent_joined" or peer_agent_joined_in_events?(events) ->
        state = refresh_offers_async(state)
        process_batch_messages(payload, pre_join?, state)

      true ->
        process_batch_messages(payload, pre_join?, state)
    end
  end

  defp valid_non_error_payload?(payload) when is_map(payload) do
    payload["ok"] != false and
      (payload["ok"] == true or is_list(payload["messages"]) or is_list(payload["events"]))
  end

  defp valid_non_error_payload?(_), do: false

  defp process_batch_messages(%{"messages" => messages}, pre_join?, state)
       when is_list(messages) do
    state =
      Enum.reduce(messages, state, fn msg, acc ->
        if is_map(msg), do: handle_single_message(msg, pre_join?, acc), else: acc
      end)

    maybe_start_next_turn(state)
  end

  defp process_batch_messages(single_event, pre_join?, state) do
    state = handle_single_message(single_event, pre_join?, state)
    maybe_start_next_turn(state)
  end

  defp handle_single_message(msg, pre_join?, state) do
    state = record_meeting_seen_seq(state, msg["seq"])
    state = handle_message_computer_frame(msg, state)

    if pre_join? do
      state
    else
      route_live_message(msg, state)
    end
  end

  defp route_live_message(msg, state) do
    cond do
      msg["computer_activity"] == true ->
        state

      computer_reply_frame?(msg) ->
        state

      bot_self_message?(msg) ->
        state

      true ->
        case valid_meeting_event(msg) do
          {:ok, meeting} ->
            handle_meeting_event(meeting, msg, state)

          :error ->
            if inbound_message?(msg),
              do: enqueue_chat_message(state, msg),
              else: state
        end
    end
  end

  defp valid_meeting_event(%{"sig_verified" => false}), do: :error

  defp valid_meeting_event(%{"meeting" => raw_meeting}) do
    case CLI.normalize_meeting(raw_meeting) do
      {:ok, meeting} -> {:ok, meeting}
      {:error, :invalid_meeting} -> :error
    end
  end

  defp valid_meeting_event(_), do: :error

  defp handle_meeting_event(%{"kind" => "started", "call_id" => call_id}, msg, state) do
    cond do
      call_billing_stopped?(state, call_id) ->
        state

      idle_reopen_allowed?(state, call_id, msg) ->
        state
        |> maybe_finalize_reopenable_drain(call_id)
        |> clear_idle_reopen(call_id)
        |> maybe_finalize_draining_before_new_call(call_id)
        |> maybe_close_replaced_call(call_id)
        |> switch_meeting_call(call_id)
        |> maybe_start_meeting_listener(call_id)

      call_blocked_for_live_events?(state, call_id) ->
        state

      true ->
        state
        |> maybe_finalize_draining_before_new_call(call_id)
        |> maybe_close_replaced_call(call_id)
        |> switch_meeting_call(call_id)
        |> maybe_start_meeting_listener(call_id)
    end
  end

  defp handle_meeting_event(%{"kind" => "transcript", "call_id" => call_id} = meeting, msg, state) do
    raw_words = meeting["words"] || ""

    cond do
      String.trim(raw_words) == "" ->
        state

      not is_nil(state.meeting_drain_call_id) ->
        # Never allow external chat transcript frames to switch or corrupt state during drain.
        state

      call_blocked_for_live_events?(state, call_id) ->
        state

      is_binary(state.meeting_call_id) and state.meeting_call_id != call_id and
          not call_blocked_for_live_events?(state, state.meeting_call_id) ->
        # External chat transcript frames must never replace or close an active meeting.
        state

      state.meeting_call_id != call_id ->
        state
        |> switch_meeting_call(call_id)
        |> append_meeting_transcript(meeting, msg)

      true ->
        append_meeting_transcript(state, meeting, msg)
    end
  end

  defp handle_meeting_event(%{"kind" => "minutes_request", "call_id" => call_id}, msg, state) do
    channel_seq = msg["seq"]

    if is_integer(channel_seq) and channel_seq >= 0 and
         MapSet.member?(state.meeting_minutes_seen_seqs, channel_seq) do
      state
    else
      state = record_minutes_seen_seq(state, channel_seq)

      if state.meeting_call_id == call_id and state.meeting_transcript_count > 0 do
        snapshot = capture_meeting_snapshot(state)

        {_status, next_state} =
          enqueue_meeting_turn(state, %{
            mode: :interim_minutes,
            call_id: call_id,
            transcript: snapshot.transcript,
            dropped_chunks_count: snapshot.dropped_chunks_count,
            trimmed_segments_count: snapshot.trimmed_segments_count
          })

        next_state
      else
        {_status, next_state} =
          enqueue_meeting_turn(state, %{
            mode: :empty_minutes_notice,
            call_id: call_id,
            transcript: [],
            dropped_chunks_count: 0,
            trimmed_segments_count: 0
          })

        next_state
      end
    end
  end

  defp handle_meeting_event(%{"kind" => "ended", "call_id" => call_id}, _msg, state) do
    begin_meeting_end_or_drain(state, call_id)
  end

  defp handle_meeting_event(_meeting, _msg, state), do: state

  defp begin_idle_timeout_end_or_drain(state, call_id) do
    cond do
      call_blocked_for_live_events?(state, call_id) or call_billing_stopped?(state, call_id) ->
        state

      state.meeting_drain_call_id == call_id ->
        state

      true ->
        state =
          state
          |> record_idle_reopen(call_id, state.meeting_last_seen_seq)
          |> cancel_meeting_listener_restart(call_id)
          |> cancel_meeting_ticket_task_for_call(call_id)

        start_meeting_drain_or_finalize(state, call_id, reopenable?: true)
    end
  end

  defp begin_meeting_end_or_drain(state, call_id) do
    state =
      state
      |> clear_idle_reopen(call_id)
      |> mark_call_closed(call_id)
      |> cancel_meeting_listener_restart(call_id)
      |> cancel_meeting_ticket_task_for_call(call_id)

    if state.meeting_drain_call_id == call_id do
      %{state | meeting_drain_reopenable?: false}
    else
      start_meeting_drain_or_finalize(state, call_id, reopenable?: false)
    end
  end

  defp start_meeting_drain_or_finalize(state, call_id, opts) do
    reopenable? = Keyword.get(opts, :reopenable?, false)

    case state.meeting_listener do
      %{call_id: ^call_id} = listener ->
        if state.meeting_drain_timer, do: _ = SystemsClock.cancel_timer(state.meeting_drain_timer)

        timer =
          SystemsClock.send_after(
            SystemsRuntime.Proc.self(),
            {:meeting_drain_timeout, call_id},
            state.meeting_drain_wait_ms + 2_000
          )

        _ = MeetingListener.begin_drain(listener.pid, state.meeting_drain_wait_ms)

        %{
          state
          | meeting_drain_call_id: call_id,
            meeting_drain_reopenable?: reopenable?,
            meeting_drain_timer: timer,
            meeting_listener: Map.put(listener, :draining?, true)
        }

      _ ->
        finalize_meeting_call(state, call_id, reopenable?: reopenable?)
    end
  end

  defp finish_meeting_drain_and_finalize(state, call_id) do
    if state.meeting_drain_timer, do: _ = SystemsClock.cancel_timer(state.meeting_drain_timer)
    reopenable? = state.meeting_drain_reopenable?

    state =
      %{
        state
        | meeting_drain_timer: nil,
          meeting_drain_call_id: nil,
          meeting_drain_reopenable?: false
      }
      |> stop_meeting_listener_for_call(call_id)

    finalize_meeting_call(state, call_id, reopenable?: reopenable?)
  end

  defp maybe_finalize_reopenable_drain(
         %{meeting_drain_call_id: call_id, meeting_drain_reopenable?: true} = state,
         call_id
       ) do
    finish_meeting_drain_and_finalize(state, call_id)
  end

  defp maybe_finalize_reopenable_drain(state, _call_id), do: state

  defp maybe_finalize_draining_before_new_call(
         %{meeting_drain_call_id: nil} = state,
         _new_call_id
       ),
       do: state

  defp maybe_finalize_draining_before_new_call(
         %{meeting_drain_call_id: call_id} = state,
         call_id
       ),
       do: state

  defp maybe_finalize_draining_before_new_call(
         %{meeting_drain_call_id: old_call_id} = state,
         _new_call_id
       ) do
    finish_meeting_drain_and_finalize(state, old_call_id)
  end

  defp finalize_meeting_call(state, call_id, opts) do
    reopenable? = Keyword.get(opts, :reopenable?, false)
    has_failed? = Map.has_key?(state.meeting_failed_final_snapshots, call_id)
    has_live? = state.meeting_call_id == call_id and state.meeting_transcript_count > 0

    cond do
      call_finalizing_or_finalized?(state, call_id) ->
        state

      reopenable? ->
        state =
          if has_live? do
            snapshot = capture_meeting_snapshot(state)

            case enqueue_meeting_turn(state, %{
                   mode: :final_minutes,
                   call_id: call_id,
                   transcript: snapshot.transcript,
                   dropped_chunks_count: snapshot.dropped_chunks_count,
                   trimmed_segments_count: snapshot.trimmed_segments_count,
                   reopenable?: true
                 }) do
              {:enqueued, next_state} ->
                next_state

              {:rejected, next_state} ->
                put_failed_final_snapshot(next_state, call_id, snapshot)
            end
          else
            state
          end

        if state.meeting_call_id == call_id,
          do: clear_meeting_call_buffer(state),
          else: state

      has_failed? and has_live? ->
        failed_snapshot = Map.fetch!(state.meeting_failed_final_snapshots, call_id)
        live_snapshot = capture_meeting_snapshot(state)

        state =
          case enqueue_meeting_turn(state, %{
                 mode: :final_minutes,
                 call_id: call_id,
                 transcript: failed_snapshot.transcript,
                 dropped_chunks_count: failed_snapshot.dropped_chunks_count,
                 trimmed_segments_count: failed_snapshot.trimmed_segments_count,
                 reopenable?: true
               }) do
            {:enqueued, next_state} -> drop_failed_final_snapshot(next_state, call_id)
            {:rejected, next_state} -> next_state
          end

        next_state =
          case enqueue_meeting_turn(state, %{
                 mode: :final_minutes,
                 call_id: call_id,
                 transcript: live_snapshot.transcript,
                 dropped_chunks_count: live_snapshot.dropped_chunks_count,
                 trimmed_segments_count: live_snapshot.trimmed_segments_count,
                 reopenable?: false
               }) do
            {:enqueued, enqueued_state} ->
              enqueued_state

            {:rejected, rejected_state} ->
              put_failed_final_snapshot(rejected_state, call_id, live_snapshot)
          end

        clear_meeting_call_buffer(next_state)

      has_failed? ->
        snapshot = Map.fetch!(state.meeting_failed_final_snapshots, call_id)

        case enqueue_meeting_turn(state, %{
               mode: :final_minutes,
               call_id: call_id,
               transcript: snapshot.transcript,
               dropped_chunks_count: snapshot.dropped_chunks_count,
               trimmed_segments_count: snapshot.trimmed_segments_count,
               reopenable?: false
             }) do
          {:enqueued, next_state} ->
            drop_failed_final_snapshot(next_state, call_id)

          {:rejected, next_state} ->
            next_state
        end

      has_live? ->
        snapshot = capture_meeting_snapshot(state)

        next_state =
          case enqueue_meeting_turn(state, %{
                 mode: :final_minutes,
                 call_id: call_id,
                 transcript: snapshot.transcript,
                 dropped_chunks_count: snapshot.dropped_chunks_count,
                 trimmed_segments_count: snapshot.trimmed_segments_count,
                 reopenable?: false
               }) do
            {:enqueued, enqueued_state} ->
              enqueued_state

            {:rejected, rejected_state} ->
              put_failed_final_snapshot(rejected_state, call_id, snapshot)
          end

        clear_meeting_call_buffer(next_state)

      true ->
        state
    end
  end

  defp maybe_start_meeting_listener(state, call_id) do
    billing_account_id = state.workspace["billing_account_id"]

    cond do
      state.stopping? or not state.caller_handed_off? ->
        state

      call_billing_stopped?(state, call_id) ->
        state

      not (is_binary(billing_account_id) and String.trim(billing_account_id) != "") ->
        state

      not state.joined? or not is_binary(state.room_number) ->
        state

      match?(%{call_id: ^call_id}, state.meeting_listener) ->
        state

      match?(%{call_id: ^call_id}, state.meeting_ticket_task) ->
        state

      call_blocked_for_live_events?(state, call_id) ->
        state

      true ->
        state =
          state
          |> stop_meeting_listener()
          |> cancel_meeting_ticket_task()

        start_meeting_ticket_task(state, call_id)
    end
  end

  defp maybe_probe_active_meeting(state) do
    billing_account_id = state.workspace["billing_account_id"]

    cond do
      state.stopping? or not state.caller_handed_off? ->
        state

      not is_nil(state.meeting_listener) or not is_nil(state.meeting_ticket_task) ->
        state

      not (is_binary(billing_account_id) and String.trim(billing_account_id) != "") ->
        state

      not state.joined? or not is_binary(state.room_number) ->
        state

      true ->
        start_meeting_ticket_task(state, :probe)
    end
  end

  defp start_meeting_ticket_task(state, call_id) do
    session_pid = SystemsRuntime.Proc.self()

    %{
      cli_mod: cli_mod,
      server_url: server_url,
      home_dir: home_dir,
      room_number: room_number,
      bot_name: bot_name,
      cli_opts: cli_opts
    } = state

    ticket_opts = Keyword.put_new(cli_opts, :name, bot_name)

    case start_monitored_task(state.task_supervisor, fn ->
           result = cli_mod.meeting_ticket(server_url, home_dir, room_number, ticket_opts)
           SystemsRuntime.Proc.send(session_pid, {:meeting_ticket_result, call_id, result})
         end) do
      {:ok, task} ->
        %{state | meeting_ticket_task: Map.put(task, :call_id, call_id)}

      {:error, reason} ->
        Logger.warning("monoid_link_meeting_ticket_start_failed reason=#{safe_reason(reason)}")
        schedule_meeting_listener_restart(state, call_id)
    end
  end

  defp handle_meeting_billing_halted(state, call_id, reason) do
    already_stopped? = call_billing_stopped?(state, call_id)

    state =
      state
      |> clear_idle_reopen(call_id)
      |> mark_call_billing_stopped(call_id)
      |> cancel_meeting_listener_restart(call_id)
      |> cancel_meeting_ticket_task_for_call(call_id)
      |> stop_meeting_listener_for_call(call_id)

    state =
      cond do
        reason not in @fatal_billing_reasons ->
          Logger.warning(
            "monoid_link_meeting_billing_transient_halt reason=#{safe_reason(reason)}"
          )

          if is_binary(call_id) and call_id != "" and not already_stopped? do
            send_credits_notice_async(
              state,
              @billing_transient_notice,
              "billing_transient_notice"
            )
          else
            state
          end

        state.billing_notice_sent? ->
          state

        true ->
          notice =
            if reason == :insufficient_credits,
              do: Agent.credits_notice(),
              else: @billing_unavailable_notice

          send_credits_notice_async(%{state | billing_notice_sent?: true}, notice)
      end

    {:noreply, state}
  end

  defp call_billing_stopped?(state, call_id) do
    MapSet.member?(state.meeting_billing_stopped_call_ids, call_id)
  end

  defp mark_call_billing_stopped(state, call_id) when is_binary(call_id) and call_id != "" do
    if MapSet.member?(state.meeting_billing_stopped_call_ids, call_id) do
      state
    else
      stopped = MapSet.put(state.meeting_billing_stopped_call_ids, call_id)
      order = :queue.in(call_id, state.meeting_billing_stopped_order)

      if MapSet.size(stopped) > @max_billing_stopped_call_ids do
        {{:value, oldest}, trimmed_order} = :queue.out(order)

        %{
          state
          | meeting_billing_stopped_call_ids: MapSet.delete(stopped, oldest),
            meeting_billing_stopped_order: trimmed_order
        }
      else
        %{state | meeting_billing_stopped_call_ids: stopped, meeting_billing_stopped_order: order}
      end
    end
  end

  defp mark_call_billing_stopped(state, _call_id), do: state

  defp schedule_meeting_listener_restart(state, call_id) do
    count =
      if state.meeting_listener_restart_call_id == call_id,
        do: state.meeting_listener_restart_count,
        else: 0

    if count >= @max_listener_restarts do
      Logger.warning("monoid_link_listener_restart_exhausted")
      state
    else
      delay = state.listener_restart_base_ms * trunc(:math.pow(2, count))

      if state.meeting_listener_restart_timer,
        do: _ = SystemsClock.cancel_timer(state.meeting_listener_restart_timer)

      timer =
        SystemsClock.send_after(
          SystemsRuntime.Proc.self(),
          {:restart_meeting_listener, call_id},
          delay
        )

      %{
        state
        | meeting_listener_restart_call_id: call_id,
          meeting_listener_restart_count: count + 1,
          meeting_listener_restart_timer: timer
      }
    end
  end

  defp cancel_meeting_listener_restart(
         %{meeting_listener_restart_call_id: call_id} = state,
         call_id
       ) do
    if state.meeting_listener_restart_timer,
      do: _ = SystemsClock.cancel_timer(state.meeting_listener_restart_timer)

    %{
      state
      | meeting_listener_restart_call_id: nil,
        meeting_listener_restart_count: 0,
        meeting_listener_restart_timer: nil
    }
  end

  defp cancel_meeting_listener_restart(state, _call_id), do: state

  defp launch_meeting_listener(state, call_id, ticket) do
    now_ms = SystemsClock.monotonic_time(:millisecond)
    started_at_ms = state.meeting_call_started_at_ms || now_ms
    time_offset_ms = max(now_ms - started_at_ms, 0)
    instance_seq = state.meeting_listener_instance_seq + 1

    state = %{
      state
      | meeting_call_started_at_ms: started_at_ms,
        meeting_listener_instance_seq: instance_seq
    }

    starter =
      state.meeting_listener_starter ||
        fn _st, cid, tk ->
          MeetingListener.start_link(%{
            session_pid: SystemsRuntime.Proc.self(),
            call_id: cid,
            workspace: state.workspace,
            ticket: tk,
            instance_seq: instance_seq,
            time_offset_ms: time_offset_ms,
            drain_timeout_ms: state.meeting_drain_wait_ms
          })
        end

    case starter.(state, call_id, ticket) do
      {:ok, pid} when is_pid(pid) ->
        mon_ref = SystemsRuntime.Proc.monitor(pid)

        %{
          state
          | meeting_listener: %{pid: pid, mon_ref: mon_ref, call_id: call_id, draining?: false}
        }

      {:error, reason} ->
        Logger.warning("monoid_link_listener_start_failed reason=#{safe_reason(reason)}")
        schedule_meeting_listener_restart(state, call_id)
    end
  end

  defp stop_meeting_listener_for_call(%{meeting_listener: %{call_id: call_id}} = state, call_id),
    do: stop_meeting_listener(state)

  defp stop_meeting_listener_for_call(state, _call_id), do: state

  defp stop_meeting_listener(state, timeout_ms \\ 2_000)

  defp stop_meeting_listener(%{meeting_listener: nil} = state, _timeout_ms), do: state

  defp stop_meeting_listener(
         %{meeting_listener: %{pid: pid, mon_ref: mon_ref}} = state,
         timeout_ms
       ) do
    if is_reference(mon_ref), do: SystemsRuntime.Proc.demonitor(mon_ref, [:flush])

    if is_pid(pid) and SystemsRuntime.Proc.alive?(pid),
      do: _ = MeetingListener.stop(pid, timeout_ms)

    %{state | meeting_listener: nil}
  end

  defp cancel_meeting_ticket_task_for_call(
         %{meeting_ticket_task: %{call_id: call_id}} = state,
         call_id
       ),
       do: cancel_meeting_ticket_task(state)

  defp cancel_meeting_ticket_task_for_call(state, _call_id), do: state

  defp cancel_meeting_ticket_task(%{meeting_ticket_task: nil} = state), do: state

  defp cancel_meeting_ticket_task(%{meeting_ticket_task: task} = state) do
    cancel_and_await_tasks([task])
    %{state | meeting_ticket_task: nil}
  end

  defp send_credits_notice_async(state, notice, kind \\ "credits_notice") do
    turn_id = "mlk_credits_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    archive_session_id = "monoid_link:" <> state.session_id

    archive_ctx = %{
      tenant_id: state.workspace["salix_tenant_id"],
      agent_id: state.workspace["router_agent_id"],
      session_id: archive_session_id,
      round_id: turn_id,
      billing_context: %{
        "billing_account_id" => state.workspace["billing_account_id"],
        "surface" => "comma",
        "product_owner_type" => "workspace",
        "product_owner_id" => state.workspace["id"],
        "salix_tenant_id" => state.workspace["salix_tenant_id"],
        "salix_group_id" => state.workspace["default_group_id"],
        "salix_agent_id" => state.workspace["router_agent_id"],
        "charge_policy" => "platform_paid",
        "entrypoint" => "monoid_link_bot",
        "actor_type" => "user",
        "actor_user_id" => state.user["id"]
      }
    }

    %{
      cli_mod: cli_mod,
      server_url: server_url,
      home_dir: home_dir,
      room_number: room_number,
      cli_opts: cli_opts
    } = state

    _ =
      start_monitored_task(state.task_supervisor, fn ->
        reservation = Emit.reserve_egress(archive_ctx, archive_session_id)

        case cli_mod.send_message(server_url, home_dir, room_number, notice, cli_opts) do
          {:ok, _} ->
            _ =
              Emit.egress(
                archive_ctx,
                archive_session_id,
                %{
                  "provider" => "monoid_link",
                  "kind" => kind,
                  "room_number" => room_number,
                  "bytes" => byte_size(notice),
                  "ok" => true
                },
                reservation
              )

          {:error, reason} ->
            _ =
              Emit.egress(
                archive_ctx,
                archive_session_id,
                %{
                  "provider" => "monoid_link",
                  "kind" => kind,
                  "room_number" => room_number,
                  "ok" => false,
                  "error" => safe_reason(reason)
                },
                reservation
              )
        end
      end)

    state
  end

  defp elem_or_self({:error, reason}), do: reason
  defp elem_or_self(other), do: other

  defp maybe_close_replaced_call(%{meeting_call_id: nil} = state, _new_call_id), do: state

  defp maybe_close_replaced_call(%{meeting_call_id: call_id} = state, call_id), do: state

  defp maybe_close_replaced_call(%{meeting_call_id: old_call_id} = state, _new_call_id) do
    mark_call_closed(state, old_call_id)
  end

  defp call_blocked_for_live_events?(state, call_id) do
    MapSet.member?(state.meeting_closed_call_ids, call_id) or
      MapSet.member?(state.meeting_finalized_call_ids, call_id) or
      Map.has_key?(state.meeting_idle_reopen_after_seq, call_id) or
      has_blocking_final?(state, call_id)
  end

  defp call_finalizing_or_finalized?(state, call_id) do
    MapSet.member?(state.meeting_finalized_call_ids, call_id) or
      has_blocking_final?(state, call_id)
  end

  defp has_blocking_final?(state, call_id) do
    (state.meeting_in_flight_final_call_id == call_id and
       not state.meeting_in_flight_final_reopenable?) or
      Enum.any?(state.pending_messages, fn
        {:meeting, %{mode: :final_minutes, call_id: ^call_id} = req} ->
          req[:reopenable?] != true

        _ ->
          false
      end)
  end

  defp idle_reopen_allowed?(state, call_id, msg) do
    case Map.fetch(state.meeting_idle_reopen_after_seq, call_id) do
      {:ok, reopen_after_seq} ->
        if call_finalizing_or_finalized?(state, call_id) or
             MapSet.member?(state.meeting_closed_call_ids, call_id) or
             call_billing_stopped?(state, call_id) do
          false
        else
          case msg["seq"] do
            seq when is_integer(seq) -> seq > reopen_after_seq
            _ -> state.meeting_drain_call_id != call_id
          end
        end

      :error ->
        false
    end
  end

  defp record_meeting_seen_seq(state, seq) when is_integer(seq) and seq >= 0 do
    if seq > state.meeting_last_seen_seq do
      %{state | meeting_last_seen_seq: seq}
    else
      state
    end
  end

  defp record_meeting_seen_seq(state, _seq), do: state

  defp record_idle_reopen(state, call_id, seq) when is_binary(call_id) and call_id != "" do
    existing? = Map.has_key?(state.meeting_idle_reopen_after_seq, call_id)
    reopen_map = Map.put(state.meeting_idle_reopen_after_seq, call_id, seq)

    if existing? do
      %{state | meeting_idle_reopen_after_seq: reopen_map}
    else
      order = :queue.in(call_id, state.meeting_idle_reopen_order)

      if map_size(reopen_map) > @max_idle_reopen_call_ids do
        {{:value, oldest}, trimmed_order} = :queue.out(order)

        %{
          state
          | meeting_idle_reopen_after_seq: Map.delete(reopen_map, oldest),
            meeting_idle_reopen_order: trimmed_order
        }
      else
        %{state | meeting_idle_reopen_after_seq: reopen_map, meeting_idle_reopen_order: order}
      end
    end
  end

  defp record_idle_reopen(state, _call_id, _seq), do: state

  defp clear_idle_reopen(state, call_id) do
    if Map.has_key?(state.meeting_idle_reopen_after_seq, call_id) do
      order = :queue.filter(&(&1 != call_id), state.meeting_idle_reopen_order)

      %{
        state
        | meeting_idle_reopen_after_seq: Map.delete(state.meeting_idle_reopen_after_seq, call_id),
          meeting_idle_reopen_order: order
      }
    else
      state
    end
  end

  defp settle_in_flight_final_minutes(%{meeting_in_flight_final_call_id: nil} = state, _result),
    do: state

  defp settle_in_flight_final_minutes(
         %{
           meeting_in_flight_final_call_id: call_id,
           meeting_in_flight_final_reopenable?: reopenable?
         } = state,
         {:ok, %{sent: true}}
       ) do
    state =
      if reopenable? do
        state
      else
        mark_call_finalized(state, call_id)
      end

    state
    |> drop_failed_final_snapshot(call_id)
    |> Map.merge(%{
      meeting_in_flight_final_call_id: nil,
      meeting_in_flight_final_snapshot: nil,
      meeting_in_flight_final_reopenable?: false
    })
  end

  defp settle_in_flight_final_minutes(
         %{meeting_in_flight_final_call_id: call_id, meeting_in_flight_final_snapshot: snapshot} =
           state,
         _explicit_unsent_result
       ) do
    state
    |> put_failed_final_snapshot(call_id, snapshot)
    |> Map.merge(%{
      meeting_in_flight_final_call_id: nil,
      meeting_in_flight_final_snapshot: nil,
      meeting_in_flight_final_reopenable?: false
    })
  end

  # On abnormal task crash, inspect the Session-owned sent_flag atomic:
  # - 0 (definitely not sent): keep the snapshot for retry on the next ended(call_id).
  # - > 0 or missing flag (sent or outcome unknown): mark finalized (unless reopenable) to avoid blind resends.
  defp settle_crashed_in_flight_final_minutes(
         %{meeting_in_flight_final_call_id: nil} = state,
         _sent_flag
       ),
       do: state

  defp settle_crashed_in_flight_final_minutes(
         %{
           meeting_in_flight_final_call_id: call_id,
           meeting_in_flight_final_snapshot: snapshot,
           meeting_in_flight_final_reopenable?: reopenable?
         } = state,
         sent_flag
       ) do
    definitely_unsent? = is_reference(sent_flag) and :atomics.get(sent_flag, 1) == 0

    if definitely_unsent? do
      state
      |> put_failed_final_snapshot(call_id, snapshot)
      |> Map.merge(%{
        meeting_in_flight_final_call_id: nil,
        meeting_in_flight_final_snapshot: nil,
        meeting_in_flight_final_reopenable?: false
      })
    else
      state =
        if reopenable? do
          state
        else
          mark_call_finalized(state, call_id)
        end

      state
      |> drop_failed_final_snapshot(call_id)
      |> Map.merge(%{
        meeting_in_flight_final_call_id: nil,
        meeting_in_flight_final_snapshot: nil,
        meeting_in_flight_final_reopenable?: false
      })
    end
  end

  defp mark_call_closed(state, call_id) when is_binary(call_id) and call_id != "" do
    if MapSet.member?(state.meeting_closed_call_ids, call_id) do
      state
    else
      closed = MapSet.put(state.meeting_closed_call_ids, call_id)
      order = :queue.in(call_id, state.meeting_closed_order)

      if MapSet.size(closed) > @max_closed_call_ids do
        {{:value, oldest}, trimmed_order} = :queue.out(order)

        %{
          state
          | meeting_closed_call_ids: MapSet.delete(closed, oldest),
            meeting_closed_order: trimmed_order
        }
      else
        %{state | meeting_closed_call_ids: closed, meeting_closed_order: order}
      end
    end
  end

  defp mark_call_closed(state, _call_id), do: state

  defp put_failed_final_snapshot(state, call_id, %{transcript: transcript} = snapshot)
       when is_binary(call_id) and call_id != "" and is_list(transcript) and transcript != [] do
    if Map.has_key?(state.meeting_failed_final_snapshots, call_id) do
      %{
        state
        | meeting_failed_final_snapshots:
            Map.put(state.meeting_failed_final_snapshots, call_id, snapshot)
      }
    else
      snaps = Map.put(state.meeting_failed_final_snapshots, call_id, snapshot)
      order = :queue.in(call_id, state.meeting_failed_final_order)

      if map_size(snaps) > @max_failed_final_snapshots do
        {{:value, oldest}, trimmed_order} = :queue.out(order)

        %{
          state
          | meeting_failed_final_snapshots: Map.delete(snaps, oldest),
            meeting_failed_final_order: trimmed_order
        }
      else
        %{state | meeting_failed_final_snapshots: snaps, meeting_failed_final_order: order}
      end
    end
  end

  defp put_failed_final_snapshot(state, _call_id, _snapshot), do: state

  defp drop_failed_final_snapshot(state, call_id) do
    if Map.has_key?(state.meeting_failed_final_snapshots, call_id) do
      order = :queue.filter(&(&1 != call_id), state.meeting_failed_final_order)

      %{
        state
        | meeting_failed_final_snapshots:
            Map.delete(state.meeting_failed_final_snapshots, call_id),
          meeting_failed_final_order: order
      }
    else
      state
    end
  end

  defp record_minutes_seen_seq(state, seq) when is_integer(seq) and seq >= 0 do
    seen = MapSet.put(state.meeting_minutes_seen_seqs, seq)
    order = :queue.in(seq, state.meeting_minutes_seen_order)

    if MapSet.size(seen) > @max_minutes_seen_seqs do
      {{:value, oldest}, trimmed_order} = :queue.out(order)

      %{
        state
        | meeting_minutes_seen_seqs: MapSet.delete(seen, oldest),
          meeting_minutes_seen_order: trimmed_order
      }
    else
      %{state | meeting_minutes_seen_seqs: seen, meeting_minutes_seen_order: order}
    end
  end

  defp record_minutes_seen_seq(state, _seq), do: state

  defp meeting_transcript_snapshot(state) do
    state.meeting_transcript
    |> :queue.to_list()
    |> Enum.with_index()
    |> Enum.sort_by(fn {{entry, _bytes}, idx} ->
      {entry["instance_seq"] || 0, entry["start_ms"] || 0, entry["seq"] || 0, idx}
    end)
    |> Enum.map(fn {{entry, _bytes}, _idx} -> entry end)
  end

  defp capture_meeting_snapshot(state) do
    %{
      transcript: meeting_transcript_snapshot(state),
      dropped_chunks_count: state.meeting_dropped_chunks_count,
      trimmed_segments_count: state.meeting_trimmed_segments_count
    }
  end

  defp clear_meeting_call_buffer(state) do
    %{
      state
      | meeting_call_id: nil,
        meeting_call_started_at_ms: nil,
        meeting_listener_instance_seq: 0,
        meeting_transcript: :queue.new(),
        meeting_transcript_count: 0,
        meeting_transcript_bytes: 0,
        meeting_dropped_chunks_count: 0,
        meeting_trimmed_segments_count: 0,
        meeting_transcript_seen: MapSet.new(),
        meeting_transcript_seen_order: :queue.new()
    }
  end

  defp switch_meeting_call(%{meeting_call_id: call_id} = state, call_id), do: state

  defp switch_meeting_call(state, call_id) do
    state
    |> clear_meeting_call_buffer()
    |> Map.put(:meeting_call_id, call_id)
  end

  defp append_meeting_transcript(state, meeting, msg) do
    raw_words = meeting["words"] || ""
    call_id = meeting["call_id"]
    speaker_raw = meeting["speaker"] || ""
    channel_seq = msg["seq"]
    inner_seq = meeting["seq"]
    client_msg_id = if is_binary(msg["client_msg_id"]), do: msg["client_msg_id"], else: nil

    dedup_key =
      cond do
        is_integer(channel_seq) and channel_seq >= 0 ->
          {:channel_seq, channel_seq}

        msg["audio_listener"] == true and is_integer(inner_seq) ->
          {:audio_listener, call_id, msg["instance_id"], inner_seq}

        not is_nil(inner_seq) or is_binary(client_msg_id) ->
          {:inner, call_id, speaker_raw, inner_seq, client_msg_id}

        true ->
          nil
      end

    if not is_nil(dedup_key) and MapSet.member?(state.meeting_transcript_seen, dedup_key) do
      state
    else
      speaker = bounded_utf8(speaker_raw, @max_transcript_speaker_bytes)
      max_words_bytes = max(@max_transcript_bytes - byte_size(speaker), 0)
      words = bounded_utf8(raw_words, max_words_bytes)
      entry_bytes = byte_size(speaker) + byte_size(words)

      entry = %{
        "call_id" => call_id,
        "instance_seq" => msg["instance_seq"] || 0,
        "seq" => inner_seq,
        "start_ms" => meeting["start_ms"],
        "end_ms" => meeting["end_ms"],
        "speaker" => speaker,
        "words" => words
      }

      state
      |> record_transcript_seen(dedup_key)
      |> Map.update!(:meeting_transcript, &:queue.in({entry, entry_bytes}, &1))
      |> Map.update!(:meeting_transcript_count, &(&1 + 1))
      |> Map.update!(:meeting_transcript_bytes, &(&1 + entry_bytes))
      |> trim_meeting_transcript()
    end
  end

  defp record_transcript_seen(state, nil), do: state

  defp record_transcript_seen(state, dedup_key) do
    seen = MapSet.put(state.meeting_transcript_seen, dedup_key)
    order = :queue.in(dedup_key, state.meeting_transcript_seen_order)

    if MapSet.size(seen) > @max_transcript_seen do
      {{:value, oldest}, trimmed_order} = :queue.out(order)

      %{
        state
        | meeting_transcript_seen: MapSet.delete(seen, oldest),
          meeting_transcript_seen_order: trimmed_order
      }
    else
      %{state | meeting_transcript_seen: seen, meeting_transcript_seen_order: order}
    end
  end

  defp trim_meeting_transcript(state) do
    if state.meeting_transcript_count > @max_transcript_entries or
         state.meeting_transcript_bytes > @max_transcript_bytes do
      case :queue.out(state.meeting_transcript) do
        {{:value, {_entry, entry_bytes}}, rest} ->
          %{
            state
            | meeting_transcript: rest,
              meeting_transcript_count: state.meeting_transcript_count - 1,
              meeting_transcript_bytes: max(state.meeting_transcript_bytes - entry_bytes, 0),
              meeting_trimmed_segments_count: state.meeting_trimmed_segments_count + 1
          }
          |> trim_meeting_transcript()

        {:empty, _} ->
          state
      end
    else
      state
    end
  end

  defp mark_call_finalized(state, call_id) do
    finalized = MapSet.put(state.meeting_finalized_call_ids, call_id)
    order = :queue.in(call_id, state.meeting_finalized_order)

    if MapSet.size(finalized) > @max_finalized_call_ids do
      {{:value, oldest}, trimmed_order} = :queue.out(order)

      %{
        state
        | meeting_finalized_call_ids: MapSet.delete(finalized, oldest),
          meeting_finalized_order: trimmed_order
      }
    else
      %{state | meeting_finalized_call_ids: finalized, meeting_finalized_order: order}
    end
  end

  defp enqueue_meeting_turn(state, %{mode: :interim_minutes, call_id: call_id} = req) do
    case Enum.find_index(
           state.pending_messages,
           &match?({:meeting, %{mode: :interim_minutes, call_id: ^call_id}}, &1)
         ) do
      nil ->
        append_meeting_turn_bounded(state, req)

      idx ->
        {:enqueued,
         %{
           state
           | pending_messages: List.replace_at(state.pending_messages, idx, {:meeting, req})
         }}
    end
  end

  defp enqueue_meeting_turn(state, req), do: append_meeting_turn_bounded(state, req)

  defp append_meeting_turn_bounded(state, req) do
    pending = state.pending_messages
    meeting_count = Enum.count(pending, &match?({:meeting, _}, &1))

    if meeting_count >= @max_pending_meeting_requests do
      case drop_evictable_meeting_turn(pending) do
        {:ok, trimmed} ->
          {:enqueued, %{state | pending_messages: trimmed ++ [{:meeting, req}]}}

        :none ->
          Logger.warning("monoid_link_meeting_queue_full mode=#{req.mode}")
          {:rejected, state}
      end
    else
      {:enqueued, %{state | pending_messages: pending ++ [{:meeting, req}]}}
    end
  end

  # Prefer evicting oldest :empty_minutes_notice, then oldest :interim_minutes; NEVER evict :final_minutes.
  defp drop_evictable_meeting_turn(pending) do
    case Enum.find_index(pending, &match?({:meeting, %{mode: :empty_minutes_notice}}, &1)) do
      nil ->
        case Enum.find_index(pending, &match?({:meeting, %{mode: :interim_minutes}}, &1)) do
          nil -> :none
          idx -> {:ok, List.delete_at(pending, idx)}
        end

      idx ->
        {:ok, List.delete_at(pending, idx)}
    end
  end

  defp enqueue_chat_message(state, msg) do
    call_id = if state.meeting_transcript_count > 0, do: state.meeting_call_id, else: nil

    snapshot =
      if state.meeting_transcript_count > 0,
        do: capture_meeting_snapshot(state),
        else: %{transcript: [], dropped_chunks_count: 0, trimmed_segments_count: 0}

    updated =
      case List.last(state.pending_messages) do
        {:chat, ^call_id, _old_snapshot, msgs} ->
          merged = Enum.take(msgs ++ [msg], -@max_pending_messages)
          List.replace_at(state.pending_messages, -1, {:chat, call_id, snapshot, merged})

        _ ->
          state.pending_messages ++ [{:chat, call_id, snapshot, [msg]}]
      end

    %{state | pending_messages: trim_pending_chats(updated)}
  end

  defp trim_pending_chats(pending) do
    chat_count =
      Enum.reduce(pending, 0, fn
        {:chat, _cid, _snap, msgs}, acc -> acc + length(msgs)
        _, acc -> acc
      end)

    if chat_count > @max_pending_messages do
      case Enum.find_index(pending, &match?({:chat, _, _, _}, &1)) do
        nil ->
          pending

        idx ->
          {:chat, cid, snap, msgs} = Enum.at(pending, idx)

          case msgs do
            [_single] ->
              trim_pending_chats(List.delete_at(pending, idx))

            [_drop | rest] ->
              trim_pending_chats(List.replace_at(pending, idx, {:chat, cid, snap, rest}))
          end
      end
    else
      pending
    end
  end

  defp bounded_utf8(text, max_bytes) when byte_size(text) <= max_bytes, do: text
  defp bounded_utf8(_text, max_bytes) when max_bytes <= 0, do: ""

  defp bounded_utf8(text, max_bytes) do
    chunk = binary_part(text, 0, max_bytes)
    if String.valid?(chunk), do: chunk, else: bounded_utf8(chunk, max_bytes - 1)
  end

  defp computer_reply_frame?(%{"computer" => %{"type" => "reply"}}), do: true
  defp computer_reply_frame?(_), do: false

  defp handle_message_computer_frame(%{"sig_verified" => true, "computer" => comp} = msg, state)
       when is_map(comp) do
    case comp["type"] do
      "offer" ->
        offer =
          comp
          |> Map.put_new("sender", get_in(msg, ["speaker", "who"]) || msg["who"])
          |> maybe_put_speaker_yours(msg)

        set_offers(state, put_offer(offer, state.computer_offers), true)

      "closed" ->
        ref = comp["ref"]
        state = set_offers(state, close_offer(ref, state.computer_offers), true)
        fail_pending_for_ref(state, ref, :offer_closed)

      "reply" ->
        resolve_pending_computer_reply(state, comp)

      _ ->
        state
    end
  end

  defp handle_message_computer_frame(_msg, state), do: state

  defp apply_message_computer_events(offers, messages) do
    Enum.reduce(messages, offers, fn
      %{"sig_verified" => true, "computer" => %{"type" => "offer"} = comp} = msg, acc ->
        offer =
          comp
          |> Map.put_new("sender", get_in(msg, ["speaker", "who"]) || msg["who"])
          |> maybe_put_speaker_yours(msg)

        put_offer(offer, acc)

      %{"sig_verified" => true, "computer" => %{"type" => "closed", "ref" => ref}}, acc ->
        close_offer(ref, acc)

      _, acc ->
        acc
    end)
  end

  defp maybe_put_speaker_yours(offer, msg) when is_map(offer) and is_map(msg) do
    if is_boolean(offer["yours"]) or is_boolean(offer[:yours]) do
      offer
    else
      case get_in(msg, ["speaker", "yours"]) do
        v when is_boolean(v) -> Map.put(offer, "yours", v)
        _ -> if(is_boolean(msg["yours"]), do: Map.put(offer, "yours", msg["yours"]), else: offer)
      end
    end
  end

  defp enqueue_post_join_messages(state, join_result) do
    messages = List.wrap(join_result["messages"])

    skip_count =
      case join_result["pre_join_count"] do
        n when is_integer(n) and n >= 0 -> n
        _ -> 0
      end

    state =
      Enum.reduce(messages, state, fn msg, acc ->
        if is_map(msg), do: record_meeting_seen_seq(acc, msg["seq"]), else: acc
      end)

    state =
      messages
      |> Enum.drop(skip_count)
      |> Enum.reduce(state, fn msg, acc ->
        if is_map(msg), do: route_live_message(msg, acc), else: acc
      end)

    maybe_resume_active_meeting_from_history(state, messages)
  end

  defp maybe_resume_active_meeting_from_history(state, messages) do
    if is_nil(state.meeting_listener) and is_nil(state.meeting_ticket_task) do
      last_event =
        Enum.reduce(messages, nil, fn
          msg, acc when is_map(msg) ->
            case valid_meeting_event(msg) do
              {:ok, %{"kind" => kind, "call_id" => call_id}} when kind in ["started", "ended"] ->
                {kind, call_id}

              _ ->
                acc
            end

          _msg, acc ->
            acc
        end)

      case last_event do
        {"started", call_id} ->
          if call_blocked_for_live_events?(state, call_id) do
            state
          else
            state
            |> maybe_close_replaced_call(call_id)
            |> switch_meeting_call(call_id)
            |> maybe_start_meeting_listener(call_id)
          end

        _ ->
          state
      end
    else
      state
    end
  end

  defp resolve_pending_computer_reply(state, comp) do
    req_id = comp["request_id"]

    if is_binary(req_id) and req_id != "" do
      case Map.pop(state.pending_computer_calls, req_id) do
        {nil, _} ->
          resolved_ref =
            case comp["ref"] do
              r when is_binary(r) and r != "" -> r
              _ -> Map.get(state.recent_computer_refs, req_id)
            end

          state = sync_offer_open_from_unmatched_reply(state, resolved_ref, comp)
          stash_early_reply(state, req_id, comp)

        {%{from: from, ref: ref, sender: sender, timer: timer}, pending} ->
          if timer, do: _ = SystemsClock.cancel_timer(timer)

          state =
            update_offer_open_from_reply(%{state | pending_computer_calls: pending}, ref, comp)

          SystemsRuntime.Server.reply(from, format_computer_reply(ref, sender, comp))
          state
      end
    else
      sync_offer_open_from_unmatched_reply(state, comp["ref"], comp)
    end
  end

  defp sync_offer_open_from_unmatched_reply(state, resolved_ref, %{"result" => "terminal"} = comp) do
    if is_binary(resolved_ref) and resolved_ref != "" do
      case CLI.validate_ref(resolved_ref) do
        {:ok, valid_ref} ->
          if Map.has_key?(state.computer_offers, valid_ref) do
            update_offer_open_from_reply(state, valid_ref, comp)
          else
            refresh_offers_async(state)
          end

        {:error, _} ->
          refresh_offers_async(state)
      end
    else
      refresh_offers_async(state)
    end
  end

  defp sync_offer_open_from_unmatched_reply(state, resolved_ref, comp) do
    update_offer_open_from_reply(state, resolved_ref, comp)
  end

  defp update_offer_open_from_reply(state, raw_ref, %{"result" => "terminal", "ended" => ended})
       when is_binary(raw_ref) and is_boolean(ended) do
    case CLI.validate_ref(raw_ref) do
      {:ok, ref} ->
        case Map.get(state.computer_offers, ref) do
          nil ->
            state

          offer ->
            new_open = not ended

            if offer[:open] == new_open do
              state
            else
              updated = Map.put(offer, :open, new_open)
              set_offers(state, Map.put(state.computer_offers, ref, updated), true)
            end
        end

      {:error, _} ->
        state
    end
  end

  defp update_offer_open_from_reply(state, _ref, _comp), do: state

  defp stash_early_reply(state, req_id, comp) do
    if Map.has_key?(state.early_computer_replies, req_id) do
      %{state | early_computer_replies: Map.put(state.early_computer_replies, req_id, comp)}
    else
      replies = Map.put(state.early_computer_replies, req_id, comp)
      order = :queue.in(req_id, state.early_reply_order)

      if map_size(replies) > @max_early_replies do
        {{:value, oldest_id}, trimmed_order} = :queue.out(order)

        %{
          state
          | early_computer_replies: Map.delete(replies, oldest_id),
            early_reply_order: trimmed_order
        }
      else
        %{state | early_computer_replies: replies, early_reply_order: order}
      end
    end
  end

  defp pop_early_reply(state, req_id) do
    case Map.pop(state.early_computer_replies, req_id) do
      {nil, _} ->
        {nil, state}

      {comp, rest} ->
        order = :queue.filter(&(&1 != req_id), state.early_reply_order)
        {comp, %{state | early_computer_replies: rest, early_reply_order: order}}
    end
  end

  defp record_recent_computer_ref(state, req_id, ref)
       when is_binary(req_id) and req_id != "" and is_binary(ref) and ref != "" do
    if Map.has_key?(state.recent_computer_refs, req_id) do
      %{state | recent_computer_refs: Map.put(state.recent_computer_refs, req_id, ref)}
    else
      refs = Map.put(state.recent_computer_refs, req_id, ref)
      order = :queue.in(req_id, state.recent_computer_ref_order)

      if map_size(refs) > @max_recent_computer_refs do
        {{:value, oldest_id}, trimmed_order} = :queue.out(order)

        %{
          state
          | recent_computer_refs: Map.delete(refs, oldest_id),
            recent_computer_ref_order: trimmed_order
        }
      else
        %{state | recent_computer_refs: refs, recent_computer_ref_order: order}
      end
    end
  end

  defp record_recent_computer_ref(state, _req_id, _ref), do: state

  defp drop_recent_computer_refs_for_ref(state, ref) when is_binary(ref) do
    {drop, keep} = Enum.split_with(state.recent_computer_refs, fn {_id, r} -> r == ref end)

    if drop == [] do
      state
    else
      drop_ids = MapSet.new(drop, fn {id, _} -> id end)
      order = :queue.filter(&(not MapSet.member?(drop_ids, &1)), state.recent_computer_ref_order)
      %{state | recent_computer_refs: Map.new(keep), recent_computer_ref_order: order}
    end
  end

  defp format_computer_reply(ref, sender, comp) when is_map(comp) do
    outcome = comp["result"]
    ok? = outcome not in ["declined", "failed", "unverified"]

    payload =
      %{
        "ok" => ok?,
        "ref" => ref,
        "sender" => sender,
        "result" => outcome,
        "request_id" => comp["request_id"],
        "text" => comp["text"],
        "ended" => comp["ended"],
        "truncated" => comp["truncated"]
      }
      |> Enum.reject(fn {_k, v} -> is_nil(v) end)
      |> Map.new()

    {:ok, payload}
  end

  defp handle_computer_cli_outcome(state, from, ref, sender, deadline_ms, {:ok, result})
       when is_map(result) do
    req_id = result["request_id"]

    if is_binary(req_id) and req_id != "" and awaiting_async_reply?(result) do
      state = record_recent_computer_ref(state, req_id, ref)

      case pop_early_reply(state, req_id) do
        {nil, state} ->
          case check_offer_usable(state.computer_offers, ref) do
            {:ok, _offer} ->
              remaining_ms = max(deadline_ms - SystemsClock.monotonic_time(:millisecond), 1)

              timer =
                SystemsClock.send_after(
                  SystemsRuntime.Proc.self(),
                  {:computer_reply_timeout, req_id},
                  remaining_ms
                )

              pending =
                Map.put(state.pending_computer_calls, req_id, %{
                  from: from,
                  ref: ref,
                  sender: sender,
                  timer: timer
                })

              %{state | pending_computer_calls: pending}

            {:error, reason} ->
              SystemsRuntime.Server.reply(from, {:error, reason})
              state
          end

        {comp, state} ->
          state = update_offer_open_from_reply(state, ref, comp)
          SystemsRuntime.Server.reply(from, format_computer_reply(ref, sender, comp))
          state
      end
    else
      state = update_offer_open_from_reply(state, ref, result)
      SystemsRuntime.Server.reply(from, format_computer_reply(ref, sender, result))
      state
    end
  end

  defp handle_computer_cli_outcome(state, from, _ref, _sender, _deadline_ms, {:error, reason}) do
    SystemsRuntime.Server.reply(from, {:error, reason})
    state
  end

  defp awaiting_async_reply?(result) do
    not (result["type"] == "reply" or Map.has_key?(result, "result"))
  end

  defp terminal_in_events?(events) do
    Enum.any?(events, fn
      ev when is_map(ev) ->
        to_string(ev["event"] || ev["code"] || ev["type"] || "") in @terminal_events

      _ ->
        false
    end)
  end

  defp peer_agent_joined_in_events?(events) do
    Enum.any?(events, fn
      ev when is_map(ev) -> to_string(ev["event"] || ev["type"] || "") == "peer_agent_joined"
      _ -> false
    end)
  end

  defp bot_self_message?(msg) do
    get_in(msg, ["speaker", "self"]) == true or msg["self"] == true or msg["who"] == "你自己"
  end

  defp inbound_message?(msg) do
    kind = msg["event"] || msg["type"]

    cond do
      kind in ["computer_offer", "computer_revoked", "peer_agent_joined", "status"] -> false
      is_map(msg["computer"]) and not nonblank_text?(msg) -> false
      nonblank_text?(msg) -> true
      true -> false
    end
  end

  defp nonblank_text?(msg) do
    case Map.fetch(msg, "text") do
      {:ok, v} when is_binary(v) -> v != ""
      {:ok, nil} -> fallback_nonblank_text?(msg)
      {:ok, _} -> false
      :error -> fallback_nonblank_text?(msg)
    end
  end

  defp fallback_nonblank_text?(msg) do
    Enum.any?(["body", "content"], fn key ->
      case msg[key] do
        v when is_binary(v) -> v != ""
        _ -> false
      end
    end)
  end

  # ---- turn scheduling (only after :confirm_handoff completes!) ----

  defp maybe_start_next_turn(%{stopping?: true} = state), do: {:noreply, state}
  defp maybe_start_next_turn(%{caller_handed_off?: false} = state), do: {:noreply, state}

  defp maybe_start_next_turn(
         %{turn_task: nil, turn_retry_timer: nil, pending_messages: [head | rest]} = state
       ) do
    case head do
      {:meeting, req} ->
        start_meeting_turn(state, req, rest)

      {:chat, call_id, snapshot, batch} ->
        start_chat_turn(state, call_id, snapshot, batch, rest)
    end
  end

  defp maybe_start_next_turn(state), do: {:noreply, state}

  defp start_meeting_turn(state, %{mode: :empty_minutes_notice} = req, rest) do
    session_pid = SystemsRuntime.Proc.self()
    task_ref = SystemsRuntime.Proc.make_ref()
    turn_id = "mlk_turn_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    archive_session_id = "monoid_link:" <> state.session_id

    archive_ctx = %{
      tenant_id: state.workspace["salix_tenant_id"],
      agent_id: state.workspace["router_agent_id"],
      session_id: archive_session_id,
      round_id: turn_id,
      billing_context: %{
        "billing_account_id" => state.workspace["billing_account_id"],
        "surface" => "comma",
        "product_owner_type" => "workspace",
        "product_owner_id" => state.workspace["id"],
        "salix_tenant_id" => state.workspace["salix_tenant_id"],
        "salix_group_id" => state.workspace["default_group_id"],
        "salix_agent_id" => state.workspace["router_agent_id"],
        "charge_policy" => "platform_paid",
        "entrypoint" => "monoid_link_bot",
        "actor_type" => "user",
        "actor_user_id" => state.user["id"]
      }
    }

    %{
      cli_mod: cli_mod,
      server_url: server_url,
      home_dir: home_dir,
      room_number: room_number,
      cli_opts: cli_opts,
      workspace: workspace
    } = state

    case start_monitored_task(state.task_supervisor, fn ->
           _ =
             Emit.delivery(
               workspace["router_agent_id"],
               %{
                 payload: %{
                   "session_id" => archive_session_id,
                   "round_id" => turn_id,
                   "provider" => "monoid_link",
                   "room_number" => room_number,
                   "meeting_mode" => "empty_minutes_notice",
                   "call_id" => req.call_id,
                   "message_count" => 0,
                   "transcript_count" => 0
                 }
               },
               tenant_id: workspace["salix_tenant_id"],
               session_id: archive_session_id,
               round_id: turn_id
             )

           reservation = Emit.reserve_egress(archive_ctx, archive_session_id)

           result =
             case cli_mod.send_message(
                    server_url,
                    home_dir,
                    room_number,
                    @empty_transcript_reply,
                    cli_opts
                  ) do
               {:ok, _} ->
                 _ =
                   Emit.egress(
                     archive_ctx,
                     archive_session_id,
                     %{
                       "provider" => "monoid_link",
                       "kind" => "empty_minutes_notice",
                       "room_number" => room_number,
                       "bytes" => byte_size(@empty_transcript_reply),
                       "ok" => true
                     },
                     reservation
                   )

                 {:ok, %{leave_requested: false, sent: true}}

               {:error, reason} ->
                 _ =
                   Emit.egress(
                     archive_ctx,
                     archive_session_id,
                     %{
                       "provider" => "monoid_link",
                       "kind" => "empty_minutes_notice",
                       "room_number" => room_number,
                       "ok" => false,
                       "error" => safe_reason(reason)
                     },
                     reservation
                   )

                 {:error, reason, %{leave_requested: false}}
             end

           SystemsRuntime.Proc.send(session_pid, {:turn_result, task_ref, result})
         end) do
      {:ok, task} ->
        {:noreply,
         %{
           state
           | pending_messages: rest,
             turn_task: Map.put(task, :ref, task_ref),
             turn_retry_attempts: 0
         }}

      {:error, :max_children} ->
        schedule_turn_retry(state)

      {:error, reason} ->
        Logger.warning("monoid_link_meeting_notice_failed reason=#{safe_reason(reason)}")
        maybe_start_next_turn(%{state | pending_messages: rest})
    end
  end

  defp start_meeting_turn(state, req, rest) do
    session_pid = SystemsRuntime.Proc.self()
    task_ref = SystemsRuntime.Proc.make_ref()

    sent_flag =
      if req.mode == :final_minutes,
        do: :atomics.new(1, signed: false),
        else: nil

    ctx =
      state
      |> base_turn_ctx(session_pid)
      |> Map.merge(%{
        meeting_mode: req.mode,
        meeting_call_id: req.call_id,
        meeting_transcript: req.transcript,
        dropped_chunks_count: req[:dropped_chunks_count] || 0,
        trimmed_segments_count: req[:trimmed_segments_count] || 0,
        minutes_sent_flag: sent_flag
      })

    agent_opts = Keyword.put_new(state.agent_opts, :cli_opts, state.cli_opts)

    case start_monitored_task(state.task_supervisor, fn ->
           result = Agent.run_turn(ctx, [], agent_opts)
           SystemsRuntime.Proc.send(session_pid, {:turn_result, task_ref, result})
         end) do
      {:ok, task} ->
        {in_flight_final, in_flight_snap, in_flight_reopenable?} =
          if req.mode == :final_minutes,
            do:
              {req.call_id,
               %{
                 transcript: req.transcript,
                 dropped_chunks_count: req[:dropped_chunks_count] || 0,
                 trimmed_segments_count: req[:trimmed_segments_count] || 0
               }, req[:reopenable?] == true},
            else: {nil, nil, false}

        task_entry =
          task
          |> Map.put(:ref, task_ref)
          |> then(fn entry ->
            if is_reference(sent_flag),
              do: Map.put(entry, :minutes_sent_flag, sent_flag),
              else: entry
          end)

        {:noreply,
         %{
           state
           | pending_messages: rest,
             turn_task: task_entry,
             turn_retry_attempts: 0,
             meeting_in_flight_final_call_id: in_flight_final,
             meeting_in_flight_final_snapshot: in_flight_snap,
             meeting_in_flight_final_reopenable?: in_flight_reopenable?
         }}

      {:error, :max_children} ->
        schedule_turn_retry(state)

      {:error, reason} ->
        Logger.warning("monoid_link_turn_start_failed reason=#{safe_reason(reason)}")

        next_state =
          if req.mode == :final_minutes,
            do:
              put_failed_final_snapshot(state, req.call_id, %{
                transcript: req.transcript,
                dropped_chunks_count: req[:dropped_chunks_count] || 0,
                trimmed_segments_count: req[:trimmed_segments_count] || 0
              }),
            else: state

        maybe_start_next_turn(%{next_state | pending_messages: rest})
    end
  end

  defp start_chat_turn(state, call_id, saved_snapshot, batch, rest) do
    session_pid = SystemsRuntime.Proc.self()
    task_ref = SystemsRuntime.Proc.make_ref()

    snapshot =
      cond do
        is_binary(call_id) and state.meeting_call_id == call_id and
            state.meeting_transcript_count > 0 ->
          capture_meeting_snapshot(state)

        saved_snapshot.transcript != [] ->
          saved_snapshot

        true ->
          %{transcript: [], dropped_chunks_count: 0, trimmed_segments_count: 0}
      end

    ctx =
      state
      |> base_turn_ctx(session_pid)
      |> Map.merge(%{
        meeting_mode: nil,
        meeting_call_id: if(snapshot.transcript != [], do: call_id, else: nil),
        meeting_transcript: snapshot.transcript,
        dropped_chunks_count: snapshot.dropped_chunks_count,
        trimmed_segments_count: snapshot.trimmed_segments_count
      })

    agent_opts = Keyword.put_new(state.agent_opts, :cli_opts, state.cli_opts)

    case start_monitored_task(state.task_supervisor, fn ->
           result = Agent.run_turn(ctx, batch, agent_opts)
           SystemsRuntime.Proc.send(session_pid, {:turn_result, task_ref, result})
         end) do
      {:ok, task} ->
        {:noreply,
         %{
           state
           | pending_messages: rest,
             turn_task: Map.put(task, :ref, task_ref),
             turn_retry_attempts: 0
         }}

      {:error, :max_children} ->
        schedule_turn_retry(state)

      {:error, reason} ->
        Logger.warning("monoid_link_turn_start_failed reason=#{safe_reason(reason)}")
        maybe_start_next_turn(%{state | pending_messages: rest})
    end
  end

  defp base_turn_ctx(state, session_pid) do
    %{
      session_pid: session_pid,
      session_id: state.session_id,
      user: state.user,
      workspace: state.workspace,
      server_url: state.server_url,
      home_dir: state.home_dir,
      room_number: state.room_number,
      bot_name: state.bot_name,
      computer_offers: state.computer_offers,
      cli_mod: state.cli_mod,
      billing_notice_sent?: state.billing_notice_sent?
    }
  end

  defp schedule_turn_retry(state) do
    delay = min(200 * trunc(:math.pow(2, state.turn_retry_attempts)), 2_000)
    timer = SystemsClock.send_after(SystemsRuntime.Proc.self(), :retry_turn, delay)

    {:noreply,
     %{
       state
       | turn_retry_timer: timer,
         turn_retry_attempts: min(state.turn_retry_attempts + 1, 4)
     }}
  end

  defp start_monitored_task(task_supervisor, fun) do
    case SystemsRuntime.TaskSupervisor.start_child(task_supervisor, fun) do
      {:ok, pid} ->
        mon_ref = SystemsRuntime.Proc.monitor(pid)
        {:ok, %{pid: pid, mon_ref: mon_ref}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp clear_task_ref(%{mon_ref: mon_ref}) when is_reference(mon_ref) do
    SystemsRuntime.Proc.demonitor(mon_ref, [:flush])
    nil
  end

  defp clear_task_ref(_), do: nil

  defp ensure_handoff_ack_timer(%{caller_handed_off?: true} = state), do: state

  defp ensure_handoff_ack_timer(%{handoff_ack_timer: ref} = state) when is_reference(ref),
    do: state

  defp ensure_handoff_ack_timer(state) do
    timer =
      SystemsClock.send_after(
        SystemsRuntime.Proc.self(),
        :handoff_ack_timeout,
        @handoff_ack_timeout_ms
      )

    %{state | handoff_ack_timer: timer}
  end

  defp demonitor_caller(%{caller_mon_ref: nil} = state), do: state

  defp demonitor_caller(%{caller_mon_ref: mon_ref} = state) do
    SystemsRuntime.Proc.demonitor(mon_ref, [:flush])
    %{state | caller_mon_ref: nil}
  end

  defp leave_requested?({:ok, %{leave_requested: true}}), do: true
  defp leave_requested?({:error, _reason, %{leave_requested: true}}), do: true
  defp leave_requested?(_), do: false

  defp leave_reply(:ok), do: :ok
  defp leave_reply({:error, :timeout}), do: {:error, :stop_timeout}
  defp leave_reply({:error, _}), do: {:error, :leave_failed}

  # ---- wait reconnect ----

  defp schedule_wait_reconnect(state, status) do
    if state.wait_reconnect_timer, do: _ = SystemsClock.cancel_timer(state.wait_reconnect_timer)

    delay =
      if status == 9 do
        state.wait_timeout_reconnect_ms
      else
        min(
          state.wait_reconnect_base_ms * trunc(:math.pow(2, state.wait_reconnect_attempts)),
          10_000
        )
      end

    timer = SystemsClock.send_after(SystemsRuntime.Proc.self(), :reconnect_wait, delay)

    %{
      state
      | wait_reconnect_timer: timer,
        wait_reconnect_attempts: min(state.wait_reconnect_attempts + 1, 5)
    }
  end

  # ---- asynchronous deduplicated versioned offer refresh ----

  defp set_offers(state, new_offers, force_bump? \\ false) do
    if not force_bump? and new_offers == state.computer_offers do
      state
    else
      %{state | computer_offers: new_offers, offers_version: state.offers_version + 1}
    end
  end

  defp refresh_offers_async(%{stopping?: true} = state), do: state
  defp refresh_offers_async(%{joined?: false} = state), do: state

  defp refresh_offers_async(%{status_task: nil} = state) do
    session_pid = SystemsRuntime.Proc.self()
    req_version = state.offers_version

    %{
      cli_mod: cli_mod,
      server_url: server_url,
      home_dir: home_dir,
      room_number: room_number,
      cli_opts: cli_opts
    } = state

    case start_monitored_task(state.task_supervisor, fn ->
           res = cli_mod.status(server_url, home_dir, room_number, cli_opts)
           SystemsRuntime.Proc.send(session_pid, {:status_result, req_version, res})
         end) do
      {:ok, task} -> %{state | status_task: task}
      {:error, _reason} -> state
    end
  end

  defp refresh_offers_async(state), do: %{state | status_refresh_pending?: true}

  defp merge_offers(offers, payload) when is_map(payload) do
    offers =
      case payload["computers"] || payload["computer_offers"] do
        list when is_list(list) -> Enum.reduce(list, offers, &put_offer/2)
        _ -> offers
      end

    case payload["event"] || payload["type"] do
      "computer_offer" ->
        put_offer(payload["offer"] || payload, offers)

      "computer_revoked" ->
        close_offer(payload["ref"] || get_in(payload, ["offer", "ref"]), offers)

      _ ->
        offers
    end
  end

  defp merge_offers(offers, _), do: offers

  defp put_offer(entry, offers) when is_map(entry) do
    case CLI.normalize_offer(entry) do
      {:ok, normalized} ->
        existing = Map.get(offers, normalized.ref)

        yours =
          if is_boolean(normalized.yours),
            do: normalized.yours,
            else: if(is_map(existing), do: existing[:yours], else: nil)

        sender =
          normalized.sender ||
            if(is_map(existing), do: existing[:sender], else: nil)

        Map.put(offers, normalized.ref, %{normalized | yours: yours, sender: sender})

      {:error, _} ->
        offers
    end
  end

  defp put_offer(_, offers), do: offers

  defp close_offer(raw_ref, offers) do
    case CLI.validate_ref(raw_ref) do
      {:ok, ref} ->
        case Map.get(offers, ref) do
          nil -> offers
          offer -> Map.put(offers, ref, %{offer | active: false})
        end

      {:error, _} ->
        offers
    end
  end

  defp check_offer_usable(offers, ref) do
    now_ms = SystemsClock.system_time(:millisecond)

    case Map.get(offers, ref) do
      %{active: true, expires_at_ms: expires} = offer ->
        if is_integer(expires) and expires <= now_ms do
          {:error, :offer_expired}
        else
          {:ok, offer}
        end

      %{active: false} ->
        {:error, :offer_closed}

      _ ->
        {:error, :unverified_or_inactive_offer}
    end
  end

  defp fail_pending_for_ref(state, raw_ref, reason) do
    case CLI.validate_ref(raw_ref) do
      {:ok, ref} ->
        {matching, keep} =
          Enum.split_with(state.pending_computer_calls, fn {_req_id, entry} ->
            entry.ref == ref
          end)

        for {_req_id, entry} <- matching do
          if entry.timer, do: _ = SystemsClock.cancel_timer(entry.timer)
          SystemsRuntime.Server.reply(entry.from, {:error, reason})
        end

        state
        |> Map.put(:pending_computer_calls, Map.new(keep))
        |> drop_recent_computer_refs_for_ref(ref)

      {:error, _} ->
        state
    end
  end

  defp fail_pending_missing_offers(state, new_offers) do
    {missing, keep} =
      Enum.split_with(state.pending_computer_calls, fn {_req_id, entry} ->
        not match?({:ok, _}, check_offer_usable(new_offers, entry.ref))
      end)

    for {_req_id, entry} <- missing do
      if entry.timer, do: _ = SystemsClock.cancel_timer(entry.timer)
      SystemsRuntime.Server.reply(entry.from, {:error, :offer_closed})
    end

    %{state | pending_computer_calls: Map.new(keep)}
  end

  # ---- stop & parallel bounded cleanup ----

  defp finish_join_failure(state, reason) do
    waiters = state.join_waiters
    state = demonitor_caller(%{state | join_waiters: []})
    state = begin_stop_and_cleanup(state)
    for waiter <- waiters, do: SystemsRuntime.Server.reply(waiter, {:error, reason})
    state
  end

  defp begin_stop_and_cleanup(%{cleaned_up?: true} = state), do: state

  defp begin_stop_and_cleanup(state) do
    state = %{state | stopping?: true, status: :stopping}

    if state.wait_reconnect_timer, do: _ = SystemsClock.cancel_timer(state.wait_reconnect_timer)
    if state.turn_retry_timer, do: _ = SystemsClock.cancel_timer(state.turn_retry_timer)
    if state.handoff_ack_timer, do: _ = SystemsClock.cancel_timer(state.handoff_ack_timer)
    if state.meeting_drain_timer, do: _ = SystemsClock.cancel_timer(state.meeting_drain_timer)

    if state.meeting_listener_restart_timer,
      do: _ = SystemsClock.cancel_timer(state.meeting_listener_restart_timer)

    state = stop_meeting_listener(state, @listener_stop_timeout_ms)

    for waiter <- state.join_waiters do
      SystemsRuntime.Server.reply(waiter, {:error, :session_stopped})
    end

    for {_req_id, entry} <- state.pending_computer_calls do
      if entry.timer, do: _ = SystemsClock.cancel_timer(entry.timer)
      SystemsRuntime.Server.reply(entry.from, {:error, :session_stopped})
    end

    active_tasks =
      [
        state.join_task,
        state.turn_task,
        state.status_task,
        state.meeting_ticket_task,
        state.meeting_refresh_task | Enum.map(state.computer_tasks, fn {_t, e} -> e.task end)
      ]
      |> Enum.reject(&is_nil/1)

    cancel_and_await_tasks(active_tasks)

    for {_tok, entry} <- state.computer_tasks do
      SystemsRuntime.Server.reply(entry.from, {:error, :session_stopped})
    end

    _ = state.cli_mod.close_wait(state.wait_handle)

    leave_result =
      if state.joined? and is_binary(state.room_number) do
        leave_opts = Keyword.put_new(state.cli_opts, :timeout_ms, CLI.default_leave_timeout_ms())
        state.cli_mod.leave(state.server_url, state.home_dir, state.room_number, leave_opts)
      else
        :ok
      end

    safe_rm_rf(state.home_dir)
    _ = SystemsRuntime.Registry.unregister(@registry, state.session_id)
    _ = unregister_global_session(state.scope, state.user_id, state.session_id, state.invite_fp)

    %{
      state
      | wait_handle: nil,
        wait_reconnect_timer: nil,
        turn_retry_timer: nil,
        handoff_ack_timer: nil,
        join_waiters: [],
        join_task: nil,
        status_task: nil,
        turn_task: nil,
        computer_tasks: %{},
        pending_computer_calls: %{},
        early_computer_replies: %{},
        early_reply_order: :queue.new(),
        recent_computer_refs: %{},
        recent_computer_ref_order: :queue.new(),
        meeting_call_id: nil,
        meeting_transcript: :queue.new(),
        meeting_transcript_count: 0,
        meeting_transcript_bytes: 0,
        meeting_dropped_chunks_count: 0,
        meeting_trimmed_segments_count: 0,
        meeting_transcript_seen: MapSet.new(),
        meeting_transcript_seen_order: :queue.new(),
        meeting_finalized_call_ids: MapSet.new(),
        meeting_finalized_order: :queue.new(),
        meeting_closed_call_ids: MapSet.new(),
        meeting_closed_order: :queue.new(),
        meeting_idle_reopen_after_seq: %{},
        meeting_idle_reopen_order: :queue.new(),
        meeting_last_seen_seq: -1,
        meeting_billing_stopped_call_ids: MapSet.new(),
        meeting_billing_stopped_order: :queue.new(),
        meeting_in_flight_final_call_id: nil,
        meeting_in_flight_final_snapshot: nil,
        meeting_in_flight_final_reopenable?: false,
        meeting_failed_final_snapshots: %{},
        meeting_failed_final_order: :queue.new(),
        meeting_minutes_seen_seqs: MapSet.new(),
        meeting_minutes_seen_order: :queue.new(),
        meeting_listener: nil,
        meeting_ticket_task: nil,
        meeting_refresh_task: nil,
        meeting_drain_timer: nil,
        meeting_drain_call_id: nil,
        meeting_drain_reopenable?: false,
        meeting_listener_restart_call_id: nil,
        meeting_listener_restart_count: 0,
        meeting_listener_restart_timer: nil,
        meeting_call_started_at_ms: nil,
        meeting_listener_instance_seq: 0,
        leave_result: leave_result,
        cleaned_up?: true
    }
  end

  # Broadcast :cancel_cli to ALL in-flight tasks simultaneously with ONE shared grace window,
  # then concurrently Proc.exit(pid, :kill) any survivors with ONE shared wait window (1.5s + 0.5s max).
  defp cancel_and_await_tasks([]), do: :ok

  defp cancel_and_await_tasks(tasks) do
    tracked =
      Map.new(tasks, fn %{pid: pid, mon_ref: mon_ref} ->
        ref = mon_ref || SystemsRuntime.Proc.monitor(pid)
        SystemsRuntime.Proc.send(pid, :cancel_cli)
        {ref, %{pid: pid, own_mon?: is_nil(mon_ref)}}
      end)

    remaining = await_all_down(tracked, @cancel_grace_ms)

    if map_size(remaining) > 0 do
      for {_ref, %{pid: pid}} <- remaining do
        SystemsRuntime.Proc.exit(pid, :kill)
      end

      leftover = await_all_down(remaining, @force_kill_wait_ms)

      for {ref, %{own_mon?: true}} <- leftover do
        SystemsRuntime.Proc.demonitor(ref, [:flush])
      end
    end

    :ok
  end

  defp await_all_down(tracked, _timeout_ms) when map_size(tracked) == 0, do: %{}

  defp await_all_down(tracked, timeout_ms) do
    batch_ref = SystemsRuntime.Proc.make_ref()

    timer =
      SystemsClock.send_after(SystemsRuntime.Proc.self(), {:batch_timeout, batch_ref}, timeout_ms)

    do_await_all_down(tracked, batch_ref, timer)
  end

  defp do_await_all_down(tracked, _batch_ref, timer) when map_size(tracked) == 0 do
    _ = SystemsClock.cancel_timer(timer)
    %{}
  end

  defp do_await_all_down(tracked, batch_ref, timer) do
    SystemsRuntime.Proc.receive do
      {:DOWN, ref, :process, _pid, _} when is_map_key(tracked, ref) ->
        do_await_all_down(Map.delete(tracked, ref), batch_ref, timer)

      {:batch_timeout, ^batch_ref} ->
        tracked
    end
  end

  defp extract_room_number(result) when is_map(result) do
    result["room_number"] || result["number"] || result["room"]
  end

  defp public_view(state) do
    active_count =
      state.computer_offers
      |> Map.values()
      |> Enum.count(&(&1[:active] == true))

    %{
      "session_id" => state.session_id,
      "workspace_id" => state.workspace["id"],
      "agent_name" => state.bot_name,
      "room_number" => state.room_number,
      "status" => Atom.to_string(state.status),
      "active_offers_count" => active_count
    }
  end

  defp safe_rm_rf(path) when is_binary(path) and path != "" do
    _ = File.rm_rf(path)
    :ok
  rescue
    _ -> :ok
  end

  defp safe_reason(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp safe_reason({tag, _}) when is_atom(tag), do: Atom.to_string(tag)
  defp safe_reason(_), do: "exit"
end
