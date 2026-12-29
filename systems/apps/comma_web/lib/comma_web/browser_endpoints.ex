defmodule CommaWeb.BrowserEndpoints do
  require SystemsRuntime.Proc

  @moduledoc "Authenticated Comma browser control and bounded SSE frames."
  import Plug.Conn
  alias SalixStore.{BrowserBindings, BrowserSettings}
  alias SalixAgent.Browser.Driver

  def list(conn, workspace_id) do
    with {:ok, workspace, _user, _session} <- authorize(conn, workspace_id),
         {:ok, browsers} <- scoped_browsers(workspace, conn.query_params) do
      json(conn, 200, %{browsers: browsers})
    else
      _ -> json(conn, 403, %{error: "browser_forbidden"})
    end
  end

  defp scoped_browsers(workspace, %{
         "conversation_id" => conversation_id,
         "participant_id" => participant_id
       }) do
    with {:ok,
          %{
            "actor_type" => "agent",
            "agent_id" => agent_id,
            "payload" => %{"session_id" => session_id}
          }} <-
           SalixIM.Conversations.get_group_conversation_participant(
             workspace["default_group_id"],
             conversation_id,
             participant_id
           ) do
      binding =
        BrowserBindings.get(%{
          tenant_id: workspace["salix_tenant_id"],
          group_id: workspace["default_group_id"],
          agent_id: agent_id,
          session_id: session_id
        })

      owner = %{
        tenant_id: workspace["salix_tenant_id"],
        group_id: workspace["default_group_id"],
        agent_id: agent_id,
        session_id: session_id
      }

      binding =
        case binding do
          %{status: "ready"} = ready ->
            case SalixAgent.Browser.reconcile_expired(ready) do
              {:ok, :expired} ->
                nil

              {:error, :browser_operation_superseded} ->
                case BrowserBindings.get(owner) do
                  %{status: "ready"} = current -> current
                  _ -> nil
                end

              _ ->
                ready
            end

          _ ->
            nil
        end

      {:ok, if(binding, do: [BrowserBindings.public(binding)], else: [])}
    else
      _ -> {:error, :browser_forbidden}
    end
  end

  defp scoped_browsers(workspace, params) when map_size(params) == 0,
    do: {:ok, BrowserBindings.list(workspace["salix_tenant_id"], workspace["default_group_id"])}

  defp scoped_browsers(_, _), do: {:error, :browser_forbidden}

  def clear_storage(conn, workspace_id) do
    with {:ok, workspace, _user, _session} <- authorize(conn, workspace_id) do
      scope = %{
        tenant_id: workspace["salix_tenant_id"],
        group_id: workspace["default_group_id"]
      }

      if active = BrowserBindings.active(scope) do
        SalixAgent.Browser.reconcile_expired(active)
      end

      case SalixStore.BrowserStorage.clear_idle(scope) do
        {:ok, :ok} ->
          json(conn, 200, %{cleared: true})

        {:error, :browser_shared_profile_in_use} ->
          json(conn, 409, %{error: "browser_shared_profile_in_use"})

        _ ->
          json(conn, 403, %{error: "browser_forbidden"})
      end
    else
      _ ->
        json(conn, 403, %{error: "browser_forbidden"})
    end
  end

  def command(conn, workspace_id, agent, session_id) do
    with {:ok, workspace, user, session} <- authorize(conn, workspace_id),
         {:ok, owner} <- owner(workspace, agent, session_id),
         %{"operation" => op, "viewer_id" => viewer} = body <- conn.body_params,
         true <-
           op in ~w(tabs snapshot take_control return_control input navigate dialog close clear_storage),
         true <- valid_viewer?(viewer),
         args when is_map(args) <- Map.get(body, "args", %{}),
         true <- byte_size(Jason.encode!(args)) <= 16_384,
         :ok <- validate_command_args(op, args),
         {:ok, value} <-
           SalixAgent.Browser.execute(owner, op, args, principal(user, session, viewer)) do
      json(conn, 200, value)
    else
      {:error, reason} when is_atom(reason) ->
        json(conn, 409, %{error: Atom.to_string(reason)})

      {:error, reason} when is_binary(reason) ->
        json(conn, 409, %{error: reason})

      {:error, reason, details} when is_binary(reason) ->
        json(conn, 409, Map.put(details, "error", reason))

      _ ->
        json(conn, 403, %{error: "browser_forbidden"})
    end
  end

  defp validate_command_args("dialog", args) do
    if is_binary(args["dialog_id"]) and args["dialog_id"] != "",
      do: :ok,
      else: {:error, "invalid_input"}
  end

  defp validate_command_args(_op, _args), do: :ok

  def stream(conn, workspace_id, agent, session_id) do
    tab = conn.query_params["tab_id"]
    viewer = conn.query_params["viewer_id"]
    stream_id = SystemsRuntime.Proc.uuid()

    with {:ok, workspace, user, session} <- authorize(conn, workspace_id),
         true <- valid_viewer?(viewer),
         {:ok, owner} <- owner(workspace, agent, session_id),
         {:ok, _} <- BrowserSettings.resolve(owner.tenant_id),
         %{status: "ready"} = row <- BrowserBindings.get(owner),
         true <- is_binary(tab) and byte_size(tab) <= 128,
         {:ok, pid} <- Driver.observe(row),
         {:ok, _} <-
           Driver.request(pid, "stream_start", %{"tab_id" => tab, "viewer_id" => stream_id}) do
      conn = put_resp_header(conn, "cache-control", "no-store")
      me = SystemsRuntime.Proc.self()
      stream_principal = principal(user, session, viewer)

      try do
        case Driver.subscribe_frames(pid, tab, stream_id, me) do
          {:ok, session} ->
            driver_ref = SystemsRuntime.Proc.monitor(pid)

            try do
              SalixWeb.EventStream.open(conn, CommaWeb.EventStreams, fn conn ->
                run_stream(
                  conn,
                  workspace_id,
                  owner,
                  pid,
                  driver_ref,
                  tab,
                  session,
                  row,
                  stream_principal
                )
              end)
            after
              SystemsRuntime.Proc.demonitor(driver_ref, [:flush])
              Driver.unsubscribe_frames(pid, session, stream_id, me)
            end

          :error ->
            json(conn, 403, %{error: "browser_stream_unavailable"})
        end
      after
        # The driver shares observations, so another viewer may still use it.
        # Each stream is bounded. Subsequent stream admission restarts frames.
        SystemsRuntime.Server.cast(pid, {:stop_stream, tab, stream_id})
      end
    else
      _ -> json(conn, 403, %{error: "browser_stream_unavailable"})
    end
  catch
    :exit, _ -> conn
  end

  defp run_stream(conn, workspace, owner, pid, driver_ref, tab, session, row, principal) do
    me = SystemsRuntime.Proc.self()
    stream_ref = make_ref()
    now = SystemsClock.monotonic_time(:millisecond)
    deadline_ms = now + 30_000
    next_validate_ms = now + 2_000

    deadline_ref = SystemsClock.send_after(me, {:stream_deadline, stream_ref}, 30_000)
    validate_ref = SystemsClock.send_after(me, {:validate_stream, stream_ref}, 2_000)
    keepalive_ref = SystemsClock.send_after(me, {:keepalive, stream_ref}, 10_000)
    track_stream_timers(stream_ref, deadline_ref, validate_ref, keepalive_ref)

    initial_state = %{
      workspace: workspace,
      owner: owner,
      pid: pid,
      driver_ref: driver_ref,
      tab: tab,
      session: session,
      row: row,
      principal: principal,
      dialog: nil,
      prev_seq: nil,
      prev_state: nil,
      stream_ref: stream_ref,
      deadline_ms: deadline_ms,
      next_validate_ms: next_validate_ms,
      deadline_ref: deadline_ref,
      validate_ref: validate_ref,
      keepalive_ref: keepalive_ref
    }

    try do
      with {:ok, row} <- refresh_controller_row(owner, row, principal),
           {:ok, frame} <- Driver.frame(pid, tab, me),
           {:ok, dialog} <- Driver.dialog(pid, tab),
           state = %{
             initial_state
             | row: row,
               dialog: dialog,
               prev_seq: if(frame, do: frame["sequence"], else: nil),
               prev_state: public_state(row, principal, dialog)
           },
           {:ok, conn} <- send_event(conn, frame, row, principal, dialog) do
        stream_loop(conn, state)
      else
        _ -> finish_stream(conn, initial_state)
      end
    after
      cancel_tracked_stream_timers(stream_ref)
    end
  end

  defp track_stream_timers(stream_ref, deadline_ref, validate_ref, keepalive_ref) do
    Process.put({__MODULE__, stream_ref}, {deadline_ref, validate_ref, keepalive_ref})
  end

  defp cancel_tracked_stream_timers(stream_ref) do
    case Process.delete({__MODULE__, stream_ref}) do
      {deadline_ref, validate_ref, keepalive_ref} ->
        SystemsClock.cancel_timer(deadline_ref)
        SystemsClock.cancel_timer(validate_ref)
        SystemsClock.cancel_timer(keepalive_ref)

      nil ->
        :ok
    end
  end

  defp finish_stream(conn, state) do
    SystemsClock.cancel_timer(state.deadline_ref)
    SystemsClock.cancel_timer(state.validate_ref)
    SystemsClock.cancel_timer(state.keepalive_ref)
    cancel_tracked_stream_timers(state.stream_ref)
    conn
  end

  defp stream_loop(conn, state) do
    session = state.session
    stream_ref = state.stream_ref
    driver_ref = state.driver_ref
    pid = state.pid

    SystemsRuntime.Proc.receive do
      {SalixWeb.EventStream, :draining} ->
        finish_stream(conn, state)

      {:EXIT, _parent, :shutdown} = exit_message ->
        finish_stream(conn, state)
        SalixWeb.EventStream.forward_shutdown(conn, exit_message)

      {:stream_deadline, ^stream_ref} ->
        finish_stream(conn, state)

      {:DOWN, ^driver_ref, :process, ^pid, _} ->
        finish_stream(conn, state)

      {:browser_detached, ^session} ->
        finish_stream(conn, state)

      {:browser_frame, ^session, _seq} ->
        case check_deadlines(conn, state) do
          {:stop, conn, state} ->
            finish_stream(conn, state)

          {:ok, conn, state} ->
            # Always call Driver.frame/3 so Connection clears this subscriber's
            # in-flight backpressure slot even if the tail wakeup matches prev_seq.
            case Driver.frame(state.pid, state.tab, SystemsRuntime.Proc.self()) do
              {:ok, %{"sequence" => next_seq} = frame} when next_seq != state.prev_seq ->
                next_public = public_state(state.row, state.principal, state.dialog)

                case send_event(conn, frame, state.row, state.principal, state.dialog) do
                  {:ok, conn} ->
                    stream_loop(conn, %{state | prev_seq: next_seq, prev_state: next_public})

                  _ ->
                    finish_stream(conn, state)
                end

              {:ok, _} ->
                stream_loop(conn, state)

              _ ->
                finish_stream(conn, state)
            end
        end

      {:browser_dialog, ^session, dialog} ->
        case check_deadlines(conn, state) do
          {:stop, conn, state} ->
            finish_stream(conn, state)

          {:ok, conn, state} ->
            next_public = public_state(state.row, state.principal, dialog)

            if next_public == state.prev_state do
              stream_loop(conn, %{state | dialog: dialog})
            else
              case send_event(conn, nil, state.row, state.principal, dialog) do
                {:ok, conn} ->
                  stream_loop(conn, %{state | dialog: dialog, prev_state: next_public})

                _ ->
                  finish_stream(conn, state)
              end
            end
        end

      {:validate_stream, ^stream_ref} ->
        if SystemsClock.monotonic_time(:millisecond) < state.next_validate_ms do
          stream_loop(conn, state)
        else
          case run_validation(conn, state) do
            {:ok, conn, state} -> stream_loop(conn, state)
            {:stop, conn, state} -> finish_stream(conn, state)
          end
        end

      {:keepalive, ^stream_ref} ->
        SystemsClock.cancel_timer(state.keepalive_ref)

        keepalive_ref =
          SystemsClock.send_after(SystemsRuntime.Proc.self(), {:keepalive, stream_ref}, 10_000)

        state = %{state | keepalive_ref: keepalive_ref}
        track_stream_timers(stream_ref, state.deadline_ref, state.validate_ref, keepalive_ref)

        case check_deadlines(conn, state) do
          {:stop, conn, state} ->
            finish_stream(conn, state)

          {:ok, conn, state} ->
            next_public = public_state(state.row, state.principal, state.dialog)

            case send_event(conn, nil, state.row, state.principal, state.dialog) do
              {:ok, conn} ->
                stream_loop(conn, %{state | prev_state: next_public})

              _ ->
                finish_stream(conn, state)
            end
        end
    end
  end

  defp check_deadlines(conn, state) do
    now = SystemsClock.monotonic_time(:millisecond)

    cond do
      now >= state.deadline_ms ->
        {:stop, conn, state}

      now >= state.next_validate_ms ->
        run_validation(conn, state)

      true ->
        {:ok, conn, state}
    end
  end

  defp run_validation(conn, state) do
    SystemsClock.cancel_timer(state.validate_ref)
    now = SystemsClock.monotonic_time(:millisecond)

    validate_ref =
      SystemsClock.send_after(
        SystemsRuntime.Proc.self(),
        {:validate_stream, state.stream_ref},
        2_000
      )

    state = %{state | validate_ref: validate_ref, next_validate_ms: now + 2_000}
    track_stream_timers(state.stream_ref, state.deadline_ref, validate_ref, state.keepalive_ref)

    case validate_stream(conn, state.workspace, state.owner, state.principal) do
      {:ok, conn, row} ->
        next_public = public_state(row, state.principal, state.dialog)
        state = %{state | row: row}

        if next_public == state.prev_state do
          {:ok, conn, state}
        else
          case send_event(conn, nil, row, state.principal, state.dialog) do
            {:ok, conn} -> {:ok, conn, %{state | prev_state: next_public}}
            _ -> {:stop, conn, state}
          end
        end

      _ ->
        {:stop, conn, state}
    end
  end

  defp send_event(conn, frame, row, principal, dialog) do
    chunk(
      conn,
      "data: " <>
        Jason.encode!(%{
          frame: frame,
          browser: BrowserBindings.public(row),
          can_control: can_control?(row, principal),
          dialog: dialog
        }) <> "\n\n"
    )
  end

  defp public_state(row, principal, dialog),
    do: {BrowserBindings.public(row), can_control?(row, principal), dialog}

  defp can_control?(row, principal) do
    row.controller == principal and not is_nil(row.controller_expires_at) and
      DateTime.compare(row.controller_expires_at, SystemsClock.utc_now()) == :gt
  end

  defp refresh_controller_row(owner, row, principal) do
    if row.controller == principal do
      case BrowserBindings.heartbeat(owner, principal) do
        {:ok, expires_at} ->
          {:ok, %{row | controller_expires_at: expires_at}}

        :expired ->
          case BrowserBindings.get(owner) do
            %{status: "ready"} = fresh -> {:ok, fresh}
            _ -> {:error, :browser_not_ready}
          end
      end
    else
      {:ok, row}
    end
  end

  defp validate_stream(conn, workspace, owner, principal) do
    with {:ok, _, _, _} <- reauthorize(conn, workspace),
         {:ok, _} <- BrowserSettings.resolve(owner.tenant_id),
         %{status: "ready"} = row <- BrowserBindings.get(owner) do
      if row.controller == principal do
        case chunk(conn, ": ping\n\n") do
          {:ok, conn} ->
            with {:ok, row} <- refresh_controller_row(owner, row, principal) do
              {:ok, conn, row}
            end

          _ ->
            {:error, :disconnected}
        end
      else
        {:ok, conn, row}
      end
    else
      _ -> {:error, :browser_forbidden}
    end
  end

  defp authorize(conn, workspace_id) do
    with user when is_map(user) <- conn.assigns[:comma_user],
         session when is_map(session) <- conn.assigns[:comma_session],
         false <-
           session["restricted"] == true or session["session_source"] == "channel_task_panel",
         {:ok, workspace} <- Comma.Workspaces.authorize(user, session, workspace_id),
         {:ok, workspace} <- Comma.Salix.Client.impl().resolve_workspace_scope(workspace) do
      {:ok, workspace, user, session}
    else
      _ -> {:error, :browser_forbidden}
    end
  end

  defp reauthorize(conn, workspace) do
    with token when is_binary(token) <- conn.assigns[:auth_token],
         {:ok, user, session} <- Comma.Accounts.validate_session(token) do
      conn |> assign(:comma_user, user) |> assign(:comma_session, session) |> authorize(workspace)
    else
      _ -> {:error, :browser_forbidden}
    end
  end

  defp owner(workspace, agent, session) do
    owner = SalixAgent.Browser.owner(%{agent_id: agent, session_id: session})

    if owner.tenant_id == workspace["salix_tenant_id"] and
         owner.group_id == workspace["default_group_id"],
       do: {:ok, owner},
       else: {:error, :browser_forbidden}
  rescue
    _ -> {:error, :browser_forbidden}
  end

  defp valid_viewer?(value),
    do: is_binary(value) and Regex.match?(~r/^[a-zA-Z0-9-]{16,64}$/, value)

  defp principal(user, session, viewer), do: user["id"] <> ":" <> session["id"] <> ":" <> viewer

  defp json(conn, status, value),
    do:
      conn
      |> put_resp_header("cache-control", "no-store")
      |> put_resp_content_type("application/json")
      |> send_resp(status, Jason.encode!(value))
end
