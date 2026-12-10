defmodule CommaWeb.StationSocket do
  @moduledoc """
  The station presence WebSocket, `GET /v1/comma/stations/connect` (contract §3).

  The upgrade is signed in `x-comma-station-*` headers over
  `comma-station-connect-v1:<origin>:<station>:<ts>`; an unknown or removed
  station gets HTTP 404 `station_removed` before the upgrade. The socket then
  holds the station online (`CommaWeb.StationPresence`), sends a `state` frame
  on connect and whenever it changes, `revoke` frames as they happen, and
  answers each text `ping` with `pong`.

  Close codes the station acts on: 4000 replaced by a newer socket of the same
  station, 4004 removed from its Group, 4008 silent for three pings.

  The station says where its mesh endpoint may be reached whenever that
  changes: `{"type":"reach","home_relay","addrs"}`. It is kept with the
  socket's presence entry only (`CommaWeb.StationPresence`), never stored, and
  each entry of `peers` in the `state` frame carries it while that station is
  online. A station that says nothing has no such hints.

  A CMFT station also reports each turn's raw usage (`cmft_turn_usage`) and
  its live draft state (`cmft_draft`), handled by `CommaWeb.CmftRuntimeEvents`.

  Device tool calls (`CommaWeb.StationTools`) ride the same socket: Comma
  pushes `{"type":"tool","id","request"}` and the station answers
  `{"type":"tool_result","id","response"}` with the §8 response header.
  Calls still pending when the socket ends are reported lost to their callers.
  """
  @behaviour WebSock

  import Plug.Conn

  alias Comma.Ports.CmftControl
  alias Comma.Stations
  alias Comma.Stations.{Config, Signature, Window}
  alias CommaWeb.{ChannelBridge, CmftRuntimeEvents, StationPresence}
  alias SalixStore.Stations.Events

  @silent_ms 90_000
  @check_ms 30_000
  # Tool results carry up to 8 MiB of file content, base64-encoded.
  @max_frame_bytes 12 * 1024 * 1024
  # Where a station may be reached: a hint, so bounded and only well-formed.
  @max_addrs 16
  @max_relay_bytes 256

  def upgrade(conn) do
    started = SystemsClock.monotonic_time()
    station = header(conn, "station")

    result =
      cond do
        not websocket?(conn) ->
          {:error, 426, "websocket_required"}

        not Config.enabled?() ->
          {:error, 503, "stations_unavailable"}

        true ->
          case Signature.verify_connect(
                 CommaWeb.StationOrigin.of(conn),
                 station,
                 header(conn, "ts"),
                 header(conn, "signature")
               ) do
            :ok ->
              case Stations.active_station(station) do
                {:ok, active} -> {:ok, active}
                {:error, :station_removed} -> {:error, 404, "station_removed"}
              end

            {:error, :invalid_signature} ->
              {:error, 401, "invalid_signature"}

            {:error, _} ->
              {:error, 400, "invalid_request"}
          end
      end

    Stations.emit_connect(connect_outcome(result), started)

    case result do
      {:ok, active} ->
        enrolled_at_us =
          case Map.get(active, :enrolled_at) do
            %DateTime{} = dt -> DateTime.to_unix(dt, :microsecond)
            _ -> nil
          end

        upgrade_adapter(
          conn,
          :websocket,
          {__MODULE__,
           %{
             station_id: station,
             enrolled_at_us: enrolled_at_us,
             version: header(conn, "version"),
             origin: CommaWeb.StationOrigin.of(conn)
           }, [compress: false, max_frame_size: @max_frame_bytes]}
        )

      {:error, status, error} ->
        conn
        |> put_resp_content_type("application/json")
        |> send_resp(status, Jason.encode!(%{error: error}))
    end
  end

  defp connect_outcome({:ok, _active}), do: :ok
  defp connect_outcome({:error, 404, _}), do: {:error, :station_removed}
  defp connect_outcome({:error, 503, _}), do: {:error, :stations_unavailable}
  defp connect_outcome({:error, _, error}), do: {:error, error}

  defp websocket?(conn) do
    conn.method == "GET" and
      Enum.any?(get_req_header(conn, "upgrade"), &(String.downcase(&1) == "websocket"))
  end

  defp header(conn, name) do
    # x-stillfail-*: a station from before the rename, or a still.fail station enrolled here.
    case get_req_header(conn, "x-comma-station-" <> name) ++
           get_req_header(conn, "x-stillfail-" <> name) do
      [value | _] -> value
      [] -> nil
    end
  end

  @impl WebSock
  def init(%{station_id: station_id} = state) do
    # Verify that this handshake's generation is still current BEFORE taking
    # any side effects (`station_replaced`, `Stations.connected`) so a delayed
    # stale handshake never kicks a newer live socket offline and never sends
    # `4004 station_removed` to an actively enrolled client.
    if not Comma.Stations.Config.enabled?() do
      unavailable(Map.put(state, :connected, false))
    else
      case Stations.active_station(station_id) do
        {:error, :station_removed} ->
          removed(Map.put(state, :connected, false))

        {:ok, active} ->
          if socket_generation_current?(state, active) do
            enrolled_at_us =
              case {Map.get(state, :enrolled_at_us), Map.get(active, :enrolled_at)} do
                {us, _} when is_integer(us) -> us
                {_, %DateTime{} = dt} -> DateTime.to_unix(dt, :microsecond)
                _ -> nil
              end

            Events.subscribe(Events.station_topic(station_id))
            Events.subscribe(Events.keys_topic())
            # Servers of the release before publish elsewhere, while one runs.
            Window.listen_station(station_id)
            # One socket per station: an older one, on any node, closes with 4000.
            # Tag with `enrolled_at_us` so a delayed broadcast from an older
            # generation never disconnects a newer generation's live socket.
            Events.station_replaced(station_id, self(), enrolled_at_us)
            Window.tell_replaced(station_id, self(), enrolled_at_us)
            :ok = Stations.connected(station_id, state.version)

            {connected_last_seen_us, connected_updated_us} =
              case SalixStore.Stations.get_roster_row(station_id) do
                {:ok, %{last_seen_at: %DateTime{} = ls, updated_at: %DateTime{} = up}} ->
                  {DateTime.to_unix(ls, :microsecond), DateTime.to_unix(up, :microsecond)}

                _ ->
                  now_us = DateTime.to_unix(SystemsClock.utc_now(), :microsecond)
                  {now_us, now_us}
              end

            SystemsClock.send_after(self(), :check_silence, @check_ms)

            state =
              Map.merge(state, %{
                enrolled_at_us: enrolled_at_us,
                connected_at_us: connected_updated_us,
                connected_last_seen_us: connected_last_seen_us,
                connected: true,
                group_id: nil,
                window_topic: nil,
                last_frame: nil,
                last_heard: now_ms(),
                tools: %{},
                channels: %{},
                reach: nil
              })

            case refresh(state) do
              {:ok, state, frame} ->
                extra_frames = initial_cmft_frames(state)
                {:push, [frame | extra_frames], state}

              {:replaced, state} ->
                replaced(state)

              {:removed, state} ->
                removed(state)

              {:unavailable, state} ->
                unavailable(state)
            end
          else
            replaced(Map.put(state, :connected, false))
          end
      end
    end
  end

  @impl WebSock
  def handle_in({"ping", opcode: :text}, state),
    do: {:push, {:text, "pong"}, %{state | last_heard: now_ms()}}

  def handle_in({text, opcode: :text}, state) do
    state = %{state | last_heard: now_ms()}

    case Jason.decode(text) do
      {:ok, %{"type" => "reach"} = body} ->
        {:ok, reached(state, reach(body))}

      {:ok, %{"type" => "tool_result", "id" => id, "response" => response}} ->
        case Map.pop(state.tools, id) do
          {{pid, ref}, tools} ->
            send(pid, {:comma_station_tool_result, ref, response})
            {:ok, %{state | tools: tools}}

          {nil, _tools} ->
            {:ok, state}
        end

      {:ok, %{"type" => "managed_profiles_status"} = body} ->
        _ =
          CmftControl.record_managed_profiles_status(
            state.station_id,
            body,
            Map.get(state, :enrolled_at_us)
          )

        {:ok, state}

      {:ok, %{"type" => "cmft_turn_usage"} = body} ->
        _ =
          CmftRuntimeEvents.usage(
            {:station, state.station_id, Map.get(state, :enrolled_at_us)},
            Map.delete(body, "type")
          )

        {:ok, state}

      {:ok, %{"type" => "cmft_draft"} = body} ->
        _ =
          CmftRuntimeEvents.draft(
            {:station, state.station_id, Map.get(state, :enrolled_at_us)},
            Map.delete(body, "type")
          )

        {:ok, state}

      {:ok, %{"type" => "channel_inbound_ack", "id" => id} = body} when is_binary(id) ->
        case Map.pop(state.channels, id) do
          {{pid, ref}, channels} ->
            send(pid, {:comma_station_channel_inbound_ack, ref, body})
            {:ok, %{state | channels: channels}}

          {nil, _channels} ->
            {:ok, state}
        end

      {:ok, %{"type" => "channel_outbound"} = body} ->
        result =
          ChannelBridge.handle_channel_outbound(
            state.station_id,
            body,
            Map.get(state, :enrolled_at_us)
          )

        case body["id"] do
          id when is_binary(id) and id != "" ->
            ack =
              case result do
                {:ok, _} ->
                  %{"type" => "channel_outbound_ack", "id" => id, "ok" => true}

                {:error, {:retryable, reason}} ->
                  %{
                    "type" => "channel_outbound_ack",
                    "id" => id,
                    "ok" => false,
                    "retryable" => true,
                    "error" => format_channel_error(reason)
                  }

                {:error, {:permanent, reason}} ->
                  %{
                    "type" => "channel_outbound_ack",
                    "id" => id,
                    "ok" => false,
                    "retryable" => false,
                    "error" => format_channel_error(reason)
                  }

                {:error, reason} ->
                  %{
                    "type" => "channel_outbound_ack",
                    "id" => id,
                    "ok" => false,
                    "error" => format_channel_error(reason)
                  }
              end

            {:push, {:text, Jason.encode!(ack)}, state}

          _ ->
            {:ok, state}
        end

      _other ->
        {:ok, state}
    end
  end

  def handle_in(_frame, state), do: {:ok, %{state | last_heard: now_ms()}}

  @impl WebSock
  def handle_info({:comma_station, :removed}, state) do
    # Guard against delayed `:removed` broadcasts from an earlier enrollment
    # generation after this station has already re-enrolled: if the station is
    # still active under a newer generation, close with retryable `4000 replaced`
    # (never `4004 station_removed`, which pauses the client for 10 minutes).
    case {Map.get(state, :enrolled_at_us), Stations.active_station(state.station_id)} do
      {socket_us, {:ok, %{enrolled_at: %DateTime{} = active_at}}}
      when is_integer(socket_us) ->
        if DateTime.to_unix(active_at, :microsecond) == socket_us do
          {:ok, state}
        else
          replaced(state)
        end

      {_, {:ok, _active}} ->
        replaced(state)

      _ ->
        removed(state)
    end
  end

  def handle_info({:comma_station_tool, ref, pid, %{"id" => id} = request}, state)
      when is_binary(id) do
    # `type` leads: stations up to still.fail 0.1.8076 read a tool frame only when its text starts with it.
    frame =
      Jason.encode!(Jason.OrderedObject.new([{"type", "tool"}, {"id", id}, {"request", request}]))

    send(pid, {:comma_station_tool_sent, ref})
    {:push, {:text, frame}, %{state | tools: Map.put(state.tools, id, {pid, ref})}}
  end

  def handle_info({:comma_station_cmft_profiles, _station_id}, state) do
    if managed_socket_authorized?(state) do
      case CmftControl.managed_profiles_frame(state.station_id, Map.get(state, :enrolled_at_us)) do
        {:ok, frame} -> {:push, {:text, Jason.encode!(frame)}, state}
        _ -> {:ok, state}
      end
    else
      {:ok, state}
    end
  end

  def handle_info({:comma_station_cmft_profiles_refresh, profile_ids}, state)
      when is_list(profile_ids) do
    if managed_socket_authorized?(state) do
      frame = %{
        "type" => "managed_profiles_refresh",
        "profile_ids" => profile_ids
      }

      {:push, {:text, Jason.encode!(frame)}, state}
    else
      {:ok, state}
    end
  end

  def handle_info({:comma_station_cmft_mcp, _station_id}, state) do
    if managed_socket_authorized?(state) do
      case CmftControl.managed_mcp_servers_frame(
             state.station_id,
             state.origin,
             Map.get(state, :enrolled_at_us)
           ) do
        {:ok, frame} -> {:push, {:text, Jason.encode!(frame)}, state}
        _ -> {:ok, state}
      end
    else
      {:ok, state}
    end
  end

  def handle_info({:comma_station_channel_inbound, ref, pid, %{"id" => id} = frame}, state)
      when is_binary(id) do
    if managed_socket_authorized?(state, channel_inbound_scope(frame)) do
      send(pid, {:comma_station_channel_inbound_sent, ref})

      {:push, {:text, Jason.encode!(frame)},
       %{state | channels: Map.put(state.channels, id, {pid, ref})}}
    else
      send(pid, {:comma_station_channel_inbound_lost, ref})
      {:ok, state}
    end
  end

  def handle_info({:comma_station, :replaced_v2, pid, incoming_us}, state) when pid != self() do
    socket_us = Map.get(state, :enrolled_at_us)

    if is_integer(incoming_us) and is_integer(socket_us) and incoming_us < socket_us do
      ignored =
        state
        |> Map.get(:ignored_replaced_pids, %{})
        |> Map.update(pid, 1, &(&1 + 1))

      {:ok, Map.put(state, :ignored_replaced_pids, ignored)}
    else
      {:stop, :normal, {4000, "replaced"}, state}
    end
  end

  def handle_info({:comma_station, :replaced, pid, incoming_us}, state) when pid != self() do
    socket_us = Map.get(state, :enrolled_at_us)

    if is_integer(incoming_us) and is_integer(socket_us) and incoming_us < socket_us do
      {:ok, state}
    else
      {:stop, :normal, {4000, "replaced"}, state}
    end
  end

  def handle_info({:comma_station, :replaced, pid}, state) when pid != self() do
    ignored = Map.get(state, :ignored_replaced_pids, %{})

    case Map.get(ignored, pid, 0) do
      n when is_integer(n) and n > 1 ->
        {:ok, Map.put(state, :ignored_replaced_pids, Map.put(ignored, pid, n - 1))}

      1 ->
        {:ok, Map.put(state, :ignored_replaced_pids, Map.delete(ignored, pid))}

      _ ->
        # Unpaired 3-tuple `:replaced` can only legitimately come from a
        # pre-upgrade peer during rolling upgrade (before `cmft_generation_protocol_v1`
        # activates) whose node lacks `Events.station_replaced/3`.
        # Any upgraded node (including `node()`) always emits `:replaced_v2`
        # before `:replaced`, so an unpaired 3-tuple from an upgraded node or
        # after protocol activation is ignored rather than disconnecting a live
        # newer-generation socket.
        if not cmft_protocol_active?() and replaced_sender_alive?(pid) and
             legacy_replaced_sender?(pid) do
          if legacy_takeover_confirmed?(state) do
            {:stop, :normal, {4000, "replaced"}, state}
          else
            # Pre-upgrade `StationSocket` broadcasts `:replaced` one line before
            # `Stations.connected/2` commits `last_seen_at` + `updated_at`.
            # Schedule bounded backoff re-checks (up to ~2.7s total) so slow DB
            # writes from a genuinely newer legacy socket are observed, while a
            # stale older socket (which exits or never writes both fields) is ignored.
            SystemsClock.send_after(self(), {:confirm_legacy_replaced, pid, 5}, 150)
            {:ok, state}
          end
        else
          {:ok, state}
        end
    end
  end

  def handle_info({:confirm_legacy_replaced, pid}, state),
    do: handle_info({:confirm_legacy_replaced, pid, 1}, state)

  def handle_info({:confirm_legacy_replaced, pid, remaining}, state)
      when pid != self() and is_integer(remaining) and remaining > 0 do
    cond do
      cmft_protocol_active?() or not replaced_sender_alive?(pid) or
          not legacy_replaced_sender?(pid) ->
        {:ok, state}

      legacy_takeover_confirmed?(state) ->
        {:stop, :normal, {4000, "replaced"}, state}

      remaining > 1 ->
        delay_ms = legacy_confirm_backoff_ms(remaining - 1)
        SystemsClock.send_after(self(), {:confirm_legacy_replaced, pid, remaining - 1}, delay_ms)
        {:ok, state}

      true ->
        {:ok, state}
    end
  end

  def handle_info({:confirm_legacy_replaced, _pid, _remaining}, state), do: {:ok, state}

  def handle_info({:comma_station_ws, :revoke, revocation}, state) do
    {:push, {:text, Jason.encode!(Map.put(revocation, "type", "revoke"))}, state}
  end

  def handle_info({tag, _}, state)
      when tag in [:comma_station, :comma_station_ws, :comma_station_keys] do
    case refresh(state) do
      {:ok, state, nil} -> {:ok, state}
      {:ok, state, frame} -> {:push, frame, state}
      {:replaced, state} -> replaced(state)
      {:removed, state} -> removed(state)
      {:unavailable, state} -> unavailable(state)
    end
  end

  def handle_info(:check_silence, state) do
    if now_ms() - state.last_heard > @silent_ms do
      {:stop, :normal, {4008, "silent"}, state}
    else
      SystemsClock.send_after(self(), :check_silence, @check_ms)
      {:ok, state}
    end
  end

  def handle_info(_message, state), do: {:ok, state}

  @impl WebSock
  def terminate(_reason, state) do
    for {_id, {pid, ref}} <- Map.get(state, :tools, %{}),
        do: send(pid, {:comma_station_tool_lost, ref})

    for {_id, {pid, ref}} <- Map.get(state, :channels, %{}),
        do: send(pid, {:comma_station_channel_inbound_lost, ref})

    if Map.get(state, :connected, true) do
      Stations.disconnected(state.station_id)
    end

    :ok
  end

  defp managed_socket_authorized?(state, scope \\ []) do
    CmftControl.verify_managed_station(
      state.station_id,
      Map.get(state, :enrolled_at_us),
      scope
    ) == :ok
  end

  defp channel_inbound_scope(frame) do
    meta = if is_map(frame["metadata"]), do: frame["metadata"], else: %{}

    [
      project_id: meta["project_id"] || frame["project_id"],
      group_id: meta["group_id"] || frame["group_id"]
    ]
  end

  defp initial_cmft_frames(state) do
    enrolled_at_us = Map.get(state, :enrolled_at_us)

    profiles =
      case CmftControl.managed_profiles_frame(state.station_id, enrolled_at_us) do
        {:ok, frame} -> [{:text, Jason.encode!(frame)}]
        _ -> []
      end

    mcp =
      case CmftControl.managed_mcp_servers_frame(state.station_id, state.origin, enrolled_at_us) do
        {:ok, frame} -> [{:text, Jason.encode!(frame)}]
        _ -> []
      end

    profiles ++ mcp
  end

  defp replaced_sender_alive?(pid) when is_pid(pid) do
    if node(pid) == node() do
      Process.alive?(pid)
    else
      try do
        :erpc.call(node(pid), Process, :alive?, [pid], 1_000) == true
      rescue
        _ -> false
      catch
        _, _ -> false
      end
    end
  end

  defp replaced_sender_alive?(_), do: false

  defp legacy_confirm_backoff_ms(4), do: 300
  defp legacy_confirm_backoff_ms(3), do: 500
  defp legacy_confirm_backoff_ms(2), do: 750
  defp legacy_confirm_backoff_ms(_), do: 1_000

  defp legacy_takeover_confirmed?(%{station_id: station_id} = state)
       when is_binary(station_id) do
    case SalixStore.Stations.get_roster_row(station_id) do
      {:ok, %{removed_at: %DateTime{}}} ->
        true

      {:ok, %{enrolled_at: %DateTime{} = ea, last_seen_at: last_seen_at, updated_at: updated_at}} ->
        cur_gen = Map.get(state, :enrolled_at_us)
        cur_updated = Map.get(state, :connected_at_us)
        cur_last_seen = Map.get(state, :connected_last_seen_us, cur_updated)
        db_gen = DateTime.to_unix(ea, :microsecond)

        cond do
          is_integer(cur_gen) and db_gen > cur_gen ->
            true

          is_integer(cur_updated) and is_integer(cur_last_seen) and
            match?(%DateTime{}, updated_at) and match?(%DateTime{}, last_seen_at) ->
            # Only `Stations.connected/2` advances BOTH `last_seen_at` AND `updated_at`:
            # `Stations.disconnected/1` only updates `last_seen_at`, and `Stations.rename/3`
            # only updates `updated_at`.
            DateTime.to_unix(updated_at, :microsecond) > cur_updated and
              DateTime.to_unix(last_seen_at, :microsecond) > cur_last_seen

          true ->
            false
        end

      {:error, :not_found} ->
        true

      _ ->
        false
    end
  rescue
    _ -> false
  catch
    _, _ -> false
  end

  defp legacy_takeover_confirmed?(_), do: false

  defp cmft_protocol_active? do
    SalixStore.CutoverMarkers.completed_cleanly?("cmft_generation_protocol_v1")
  rescue
    _ -> false
  catch
    _, _ -> false
  end

  defp legacy_replaced_sender?(pid) when is_pid(pid) do
    case SystemsRuntime.get_env(:comma_web, :cmft_legacy_replaced_sender_fn) do
      fun when is_function(fun, 1) ->
        fun.(pid) == true

      _ ->
        sender_node = node(pid)

        if sender_node == node() do
          # This node always emits `:replaced_v2` before `:replaced`, so an
          # unpaired local 3-tuple cannot come from a legitimate local takeover.
          false
        else
          try do
            :erpc.call(
              sender_node,
              :erlang,
              :function_exported,
              [SalixStore.Stations.Events, :station_replaced, 3],
              1_000
            ) == false
          rescue
            _ -> false
          catch
            _, _ -> false
          end
        end
    end
  end

  defp socket_generation_current?(%{enrolled_at_us: socket_us}, %{enrolled_at: %DateTime{} = ea})
       when is_integer(socket_us) do
    DateTime.to_unix(ea, :microsecond) == socket_us
  end

  defp socket_generation_current?(_state, _station), do: true

  # Re-reads the owner rows; follows a move to another Group. A new socket has
  # no last frame, so every connect is told the state, and with it the
  # workspace id Salix keeps for the Group now and the ids it had before.
  defp refresh(state) do
    case Stations.presence_state(state.station_id, state.origin) do
      {:ok, frame, station} ->
        if socket_generation_current?(state, station) do
          state = follow(state, station)
          reach = StationPresence.reach(station.group_id)

          text =
            Jason.encode!(Map.update!(frame, "peers", &StationPresence.with_reach(&1, reach)))

          if text == state.last_frame,
            do: {:ok, state, nil},
            else: {:ok, %{state | last_frame: text}, {:text, text}}
        else
          {:replaced, state}
        end

      {:error, :station_removed} ->
        {:removed, state}

      {:error, _reason} ->
        {:unavailable, state}
    end
  end

  defp unavailable(state), do: {:stop, :normal, {1011, "stations_unavailable"}, state}

  defp follow(%{group_id: group_id} = state, %{group_id: group_id}), do: state

  defp follow(state, station) do
    if old = state.group_id do
      Events.unsubscribe(Events.group_topic(old))
      Window.unlisten(state.window_topic)
      StationPresence.untrack(self(), old, state.station_id)
    end

    Events.subscribe(Events.group_topic(station.group_id))
    window_topic = Window.listen_group(station.group_id)

    {:ok, _ref} = StationPresence.track(self(), station.group_id, state.station_id, meta(state))
    %{state | group_id: station.group_id, window_topic: window_topic}
  end

  defp meta(state), do: %{node: node(), at: SystemsClock.system_time(:second), reach: state.reach}

  # Told where the station is now: its presence entry says so, which tells
  # the Group's sockets (`StationPresence.handle_diff/2`).
  defp reached(%{reach: reach} = state, reach), do: state

  defp reached(state, reach) do
    state = %{state | reach: reach}

    if state.group_id,
      do: StationPresence.update(self(), state.group_id, state.station_id, meta(state))

    state
  end

  # The hints a `reach` frame gives: an http(s) home relay URL and up to
  # 16 `ip:port` direct addresses; anything else is left out, and
  # nothing left is nil.
  defp reach(body) do
    relay = body["home_relay"]

    relay =
      if is_binary(relay) and byte_size(relay) <= @max_relay_bytes and
           match?(
             %URI{scheme: scheme, host: host}
             when scheme in ["http", "https"] and host not in [nil, ""],
             URI.parse(relay)
           ),
         do: relay

    addrs =
      case body["addrs"] do
        list when is_list(list) ->
          list |> Enum.filter(&socket_addr?/1) |> Enum.uniq() |> Enum.take(@max_addrs)

        _ ->
          []
      end

    case {relay, addrs} do
      {nil, []} -> nil
      {nil, addrs} -> %{"addrs" => addrs}
      {relay, []} -> %{"home_relay" => relay}
      {relay, addrs} -> %{"home_relay" => relay, "addrs" => addrs}
    end
  end

  # `a.b.c.d:port` or `[v6]:port`, as iroh writes a socket address.
  defp socket_addr?(value) when is_binary(value) and byte_size(value) <= 64 do
    with [_, host, port] <- Regex.run(~r/\A(.+):(\d{1,5})\z/, value),
         {port, ""} when port in 1..65_535 <- Integer.parse(port),
         {:ok, _ip} <- ip(host) do
      true
    else
      _ -> false
    end
  end

  defp socket_addr?(_value), do: false

  defp ip("[" <> rest) do
    with {v6, "]"} <- String.split_at(rest, -1) do
      v6
      |> String.split("%", parts: 2)
      |> hd()
      |> String.to_charlist()
      |> :inet.parse_ipv6strict_address()
    end
  end

  defp ip(v4), do: :inet.parse_ipv4strict_address(String.to_charlist(v4))

  defp replaced(state), do: {:stop, :normal, {4000, "replaced"}, state}
  defp removed(state), do: {:stop, :normal, {4004, "station_removed"}, state}

  defp format_channel_error(reason) when is_binary(reason), do: reason
  defp format_channel_error(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp format_channel_error({:bad_request, msg}) when is_binary(msg), do: msg
  defp format_channel_error(reason), do: inspect(reason)

  defp now_ms, do: SystemsClock.monotonic_time(:millisecond)
end
