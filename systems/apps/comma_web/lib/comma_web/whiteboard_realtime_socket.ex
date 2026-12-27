defmodule CommaWeb.WhiteboardRealtimeSocket do
  @moduledoc """
  Stateless ephemeral realtime WebSocket for collaborative whiteboards:

    * `GET /v1/comma/whiteboard-realtime?ticket=...`

  Tickets are 1-minute, single-use credentials issued via
  `Comma.Auth.OneTimeCredentials` (purpose `"wb_rt"`). The socket process
  performs zero DB or disk I/O during connection setup or frame handling:

    * `hello` delivers the current board `revision` and a snapshot of active
      `activities` from `CommaWeb.WhiteboardAiActivity` (plus cross-node `:pg`
      sync).
    * `SalixWeb.PubSub` fans out `ai_activity` (to all viewers including
      requester & guests), `live` drag previews, and `rev` notifications.
    * A lightweight local duplicate `Registry` tracks active viewers per
      `{group_id, board_id}` so `has_subscribers?/2` can gate event bridges in
      O(1).
    * Per-socket token bucket enforces 40 msg/s (burst 60); excess `live`
      frames are silently dropped without disconnecting.
    * Read-only actors (`can_write: false`) receive `ai_activity`, `live`, and
      `rev` and may send `ping`, while `live` frames are silently ignored.
    * Membership / guest authorization is re-checked every 60 s and also listens
      for immediate revocation notices (`4004`). Silence for 3 min closes with
      `4008`; max lifetime of 1 h closes with `4010`.
  """
  @behaviour WebSock

  import Ecto.Query
  import Plug.Conn

  alias Comma.Auth.OneTimeCredentials
  alias Comma.{CollaborationGuests, Repo, Whiteboards, Workspaces}
  alias Comma.Data.{CollaborationGuestSession, TaskCollaborator, Workspace}
  alias Comma.Stations.Members, as: StationMembers

  @pg __MODULE__.PG
  @registry __MODULE__.Registry
  @ticket_purpose "wb_rt"
  @ticket_ttl_seconds 60
  @max_frame_bytes 4_096
  @check_ms 60_000
  @silent_ms 180_000
  @lifetime_ms 3_600_000
  @rate_per_sec 40.0
  @burst 60.0
  @max_live_ops 64

  def pg_scope, do: @pg
  def registry, do: @registry
  def max_frame_bytes, do: @max_frame_bytes

  @doc "O(1) check for whether at least one cluster-wide WebSocket viewer is subscribed to `{group_id, board_id}`."
  @spec has_subscribers?(String.t(), String.t()) :: boolean()
  def has_subscribers?(group_id, board_id)
      when is_binary(group_id) and is_binary(board_id) do
    (SystemsRuntime.Proc.whereis(@registry) != nil and
       Registry.lookup(@registry, {group_id, board_id}) != []) or
      (SystemsRuntime.Proc.whereis(@pg) != nil and
         :pg.get_members(@pg, {:whiteboard_viewers, group_id, board_id}) != [])
  end

  def has_subscribers?(_, _), do: false

  @doc "Path admitted without a Comma session (`CommaWeb.Auth` & `CommaWeb.CORS`); its ticket authorizes it."
  @spec public_path?(String.t()) :: boolean()
  def public_path?(path), do: path == "/v1/comma/whiteboard-realtime"

  def child_spec(_opts) do
    %{
      id: __MODULE__.Supervisor,
      type: :supervisor,
      start:
        {Supervisor, :start_link,
         [
           [
             %{id: @pg, start: {:pg, :start_link, [@pg]}},
             SystemsRuntime.Registry.child_spec(keys: :duplicate, name: @registry),
             {Task.Supervisor, name: CommaWeb.WhiteboardAiActivity.TaskSupervisor},
             CommaWeb.WhiteboardAiActivity
           ],
           [strategy: :one_for_one, name: __MODULE__.Supervisor]
         ]}
    }
  end

  @doc """
  Mints a 1-minute single-use realtime ticket for an already-authorized actor.
  """
  @spec mint_ticket(Plug.Conn.t(), map()) :: {:ok, map()} | {:error, term()}
  def mint_ticket(conn, params) when is_map(params) do
    group_id = Map.fetch!(params, :group_id)
    board_id = Map.fetch!(params, :board_id)
    auth_kind = Map.fetch!(params, :auth_kind)
    actor = Map.fetch!(params, :actor)
    conn_id = "wbc_" <> Base.url_encode64(SystemsRuntime.Proc.random_bytes(12), padding: false)
    server_now_ms = SystemsClock.system_time(:millisecond)

    context = %{
      "group_id" => group_id,
      "board_id" => board_id,
      "task_id" => Map.get(params, :task_id),
      "conn_id" => conn_id,
      "auth_kind" => auth_kind,
      "workspace_id" => Map.get(params, :workspace_id),
      "tenant_id" => Map.get(params, :tenant_id),
      "collaborator_id" => Map.get(params, :collaborator_id),
      "guest_session_id" => Map.get(params, :guest_session_id),
      "revision" => Map.get(params, :revision),
      "actor" => actor
    }

    peer_key = actor["user_id"] || conn_id

    with {:ok, grant} <-
           OneTimeCredentials.issue(@ticket_purpose, context, @ticket_ttl_seconds, peer_key) do
      ticket = grant.id <> "." <> grant.secret
      ws_url = build_ws_url(conn, ticket)

      {:ok,
       %{
         "ticket" => ticket,
         "ws_url" => ws_url,
         "conn_id" => conn_id,
         "server_now_ms" => server_now_ms,
         "actor" => actor
       }}
    end
  end

  @doc "Redeems a single-use realtime ticket and validates that the actor is still authorized."
  @spec redeem_ticket(term()) :: {:ok, map()} | {:error, atom()}
  def redeem_ticket(ticket) when is_binary(ticket) do
    with [id, secret] <- String.split(ticket, ".", parts: 2),
         {:ok,
          %{
            "group_id" => group_id,
            "board_id" => board_id,
            "conn_id" => conn_id,
            "auth_kind" => auth_kind,
            "actor" => %{"user_id" => user_id} = actor
          } = context} <- OneTimeCredentials.consume(@ticket_purpose, id, secret) do
      state = %{
        group_id: group_id,
        board_id: board_id,
        task_id: context["task_id"] || board_id,
        conn_id: conn_id,
        auth_kind: auth_kind,
        workspace_id: context["workspace_id"],
        tenant_id: context["tenant_id"],
        collaborator_id: context["collaborator_id"],
        guest_session_id: context["guest_session_id"],
        revision: context["revision"],
        user_id: user_id,
        can_write: actor["can_write"] == true,
        is_guest: actor["is_guest"] == true,
        actor: actor
      }

      if member_still_authorized?(state) do
        {:ok, state}
      else
        {:error, :access_revoked}
      end
    else
      {:error, :auth_unavailable} -> {:error, :realtime_unavailable}
      _ -> {:error, :invalid_ticket}
    end
  end

  def redeem_ticket(_ticket), do: {:error, :invalid_ticket}

  @doc "HTTP upgrade entry point for `GET /v1/comma/whiteboard-realtime?ticket=...`."
  def upgrade(conn) do
    conn = fetch_query_params(conn)

    result =
      cond do
        not websocket?(conn) -> {:error, 426, "websocket_required"}
        true -> redeem_ticket(conn.query_params["ticket"])
      end

    case result do
      {:ok, init_state} ->
        upgrade_adapter(
          conn,
          :websocket,
          {__MODULE__, init_state, [compress: false, max_frame_size: @max_frame_bytes]}
        )

      {:error, 426, error} ->
        reply(conn, 426, error)

      {:error, :realtime_unavailable} ->
        reply(conn, 503, "realtime_unavailable")

      {:error, :access_revoked} ->
        reply(conn, 401, "access_revoked")

      {:error, _} ->
        reply(conn, 401, "invalid_ticket")
    end
  end

  ## WebSock callbacks

  @impl WebSock
  def init(init_state) do
    group_id = init_state.group_id
    board_id = init_state.board_id
    conn_id = init_state.conn_id
    topic = Whiteboards.pubsub_topic(group_id, board_id)
    revocation_topic = Whiteboards.revocation_topic(group_id, board_id)

    if SystemsRuntime.Proc.whereis(SalixWeb.PubSub) != nil do
      :ok = Phoenix.PubSub.subscribe(SalixWeb.PubSub, topic)
      :ok = Phoenix.PubSub.subscribe(SalixWeb.PubSub, revocation_topic)
    end

    if init_state.is_guest and is_binary(init_state.collaborator_id) do
      _ = CollaborationGuests.subscribe(init_state.collaborator_id)
    end

    register_subscriber(group_id, board_id)

    activities =
      group_id
      |> CommaWeb.WhiteboardAiActivity.list_active(board_id)
      |> Enum.map(&rewrite_activity_for_viewer(&1, init_state.is_guest))

    CommaWeb.WhiteboardAiActivity.ensure_board_enriched(group_id, board_id)
    CommaWeb.WhiteboardAiActivity.sync_remote_activities(group_id, board_id, self())

    SystemsClock.send_after(self(), :check, @check_ms)
    SystemsClock.send_after(self(), :lifetime, @lifetime_ms)

    now_mono = now_ms()

    state =
      Map.merge(init_state, %{
        topic: topic,
        revocation_topic: revocation_topic,
        last_heard: now_mono,
        tokens: @burst,
        bucket_at_ms: now_mono
      })

    hello = %{
      "t" => "hello",
      "conn_id" => conn_id,
      "server_now_ms" => SystemsClock.system_time(:millisecond),
      "revision" => init_state.revision,
      "activities" => activities
    }

    {:push, {:text, Jason.encode!(hello)}, state}
  end

  @impl WebSock
  def handle_in({text, opcode: :text}, state) when is_binary(text) do
    if byte_size(text) > @max_frame_bytes do
      {:stop, :normal, {1009, "message_too_big"}, state}
    else
      state = heard(state)

      case Jason.decode(text) do
        {:ok, %{"t" => "ping"}} ->
          pong = %{"t" => "pong", "server_now_ms" => SystemsClock.system_time(:millisecond)}
          {:push, {:text, Jason.encode!(pong)}, state}

        {:ok, %{"t" => "live", "ops" => ops}} ->
          handle_live(ops, state)

        _ ->
          {:ok, state}
      end
    end
  end

  def handle_in(_frame, state), do: {:ok, heard(state)}

  @impl WebSock
  def handle_info({:wb_ai_activity, payload}, state) when is_map(payload) do
    frame = rewrite_activity_for_viewer(payload, state.is_guest)
    {:push, {:text, Jason.encode!(frame)}, state}
  end

  def handle_info({:wb_live, from_conn_id, ops}, state) do
    if from_conn_id == state.conn_id do
      {:ok, state}
    else
      frame = %{"t" => "live", "conn_id" => from_conn_id, "ops" => ops}
      {:push, {:text, Jason.encode!(frame)}, state}
    end
  end

  def handle_info({:whiteboard_rev, %{board_id: board_id} = rev}, state)
      when board_id == state.board_id do
    same_actor? = is_binary(rev[:actor_id]) and rev[:actor_id] == state.user_id
    same_conn? = is_binary(rev[:conn_id]) and rev[:conn_id] == state.conn_id

    if same_actor? and same_conn? do
      {:ok, %{state | revision: rev[:revision]}}
    else
      safe_conn_id = if same_conn?, do: nil, else: rev[:conn_id]

      frame = %{
        "t" => "rev",
        "prev_rev" => rev[:prev_revision],
        "rev" => rev[:revision],
        "actor_id" => rev[:actor_id],
        "conn_id" => safe_conn_id
      }

      {:push, {:text, Jason.encode!(frame)}, %{state | revision: rev[:revision]}}
    end
  end

  def handle_info(:guest_revoked, %{is_guest: true} = state) do
    {:stop, :normal, {4004, "access_revoked"}, state}
  end

  def handle_info({:collaboration_revoked, payload}, state) when is_map(payload) do
    revoked? =
      payload[:all] == true or
        (is_binary(payload[:user_id]) and payload[:user_id] == state.user_id) or
        (is_binary(state.collaborator_id) and payload[:collaborator_id] == state.collaborator_id)

    if revoked? do
      {:stop, :normal, {4004, "access_revoked"}, state}
    else
      {:ok, state}
    end
  end

  def handle_info(:check, state) do
    cond do
      now_ms() - state.last_heard > @silent_ms ->
        {:stop, :normal, {4008, "silent"}, state}

      not member_still_authorized?(state) ->
        {:stop, :normal, {4004, "access_revoked"}, state}

      true ->
        SystemsClock.send_after(self(), :check, @check_ms)
        {:ok, state}
    end
  end

  def handle_info(:lifetime, state) do
    {:stop, :normal, {4010, "renew"}, state}
  end

  def handle_info(_message, state), do: {:ok, state}

  @impl WebSock
  def terminate(_reason, state) do
    unregister_subscriber(state.group_id, state.board_id)
    :ok
  end

  ## Frame handlers & rate limiting

  defp handle_live(_ops, %{can_write: false} = state), do: {:ok, state}

  defp handle_live(ops, state) do
    case consume_token(state) do
      {:allow, state} ->
        case sanitize_live_ops(ops) do
          {:ok, sanitized} ->
            broadcast_pubsub(state.topic, {:wb_live, state.conn_id, sanitized})
            {:ok, state}

          :error ->
            {:ok, state}
        end

      {:drop, state} ->
        {:ok, state}
    end
  end

  defp consume_token(state) do
    now = now_ms()
    elapsed_ms = max(now - state.bucket_at_ms, 0)
    refilled = min(@burst, state.tokens + elapsed_ms / 1000.0 * @rate_per_sec)

    if refilled >= 1.0 do
      {:allow, %{state | tokens: refilled - 1.0, bucket_at_ms: now}}
    else
      {:drop, %{state | tokens: refilled, bucket_at_ms: now}}
    end
  end

  defp sanitize_live_ops(ops) when is_list(ops) and ops != [] and length(ops) <= @max_live_ops do
    sanitized =
      Enum.reduce_while(ops, [], fn op, acc ->
        case sanitize_live_op(op) do
          {:ok, clean} -> {:cont, [clean | acc]}
          :error -> {:halt, :error}
        end
      end)

    case sanitized do
      :error -> :error
      list -> {:ok, Enum.reverse(list)}
    end
  end

  defp sanitize_live_ops(_), do: :error

  defp sanitize_live_op(%{"id" => id} = op) when is_binary(id) and byte_size(id) in 1..128 do
    clean =
      %{"id" => id}
      |> maybe_put_number("x", op["x"])
      |> maybe_put_number("y", op["y"])
      |> maybe_put_number("w", op["w"])
      |> maybe_put_number("h", op["h"])
      |> maybe_put_number("ts", op["ts"])
      |> maybe_put_number("te", op["te"])

    {:ok, clean}
  end

  defp sanitize_live_op(_), do: :error

  defp maybe_put_number(map, key, val) when is_number(val), do: Map.put(map, key, val)
  defp maybe_put_number(map, _key, _val), do: map

  ## Cluster-wide subscriber tracking (local Registry + :pg O(1) gate for event bridges)

  defp register_subscriber(group_id, board_id) do
    if SystemsRuntime.Proc.whereis(@registry) != nil do
      _ = Registry.register(@registry, {group_id, board_id}, :ok)
    end

    if SystemsRuntime.Proc.whereis(@pg) != nil do
      :ok = :pg.join(@pg, {:whiteboard_viewers, group_id, board_id}, self())
    end

    :ok
  end

  defp unregister_subscriber(group_id, board_id) do
    if SystemsRuntime.Proc.whereis(@pg) != nil do
      _ = :pg.leave(@pg, {:whiteboard_viewers, group_id, board_id}, self())
    end

    if SystemsRuntime.Proc.whereis(@registry) != nil do
      _ = Registry.unregister(@registry, {group_id, board_id})
    end

    :ok
  end

  defp broadcast_pubsub(topic, message) do
    if SystemsRuntime.Proc.whereis(SalixWeb.PubSub) != nil do
      Phoenix.PubSub.broadcast(SalixWeb.PubSub, topic, message)
    end

    :ok
  end

  ## Periodic authorization check

  @doc false
  def member_still_authorized?(%{auth_kind: "group_member"} = state) do
    case Workspaces.get_by_group(state.group_id) do
      {:ok, %{"owner_user_id" => owner_id}} when owner_id == state.user_id ->
        true

      {:ok, %{"salix_tenant_id" => tenant_id}} when is_binary(tenant_id) ->
        case StationMembers.role(tenant_id, state.group_id, state.user_id) do
          {:ok, role} -> not state.can_write or not StationMembers.read_only_role?(role)
          _ -> false
        end

      _ ->
        false
    end
  end

  def member_still_authorized?(%{auth_kind: "collaborator"} = state) do
    Repo.exists?(
      from(c in TaskCollaborator,
        join: w in Workspace,
        on: w.id == c.workspace_id and w.status == "active",
        where:
          c.group_id == ^state.group_id and
            c.conversation_id == ^state.task_id and
            c.user_id == ^state.user_id and
            c.status == "active"
      )
    ) and task_still_open?(state.workspace_id, state.group_id, state.task_id)
  end

  def member_still_authorized?(%{auth_kind: "guest", guest_session_id: session_id} = state)
      when is_binary(session_id) do
    now = SystemsClock.utc_now()

    Repo.exists?(
      from(s in CollaborationGuestSession,
        join: c in TaskCollaborator,
        on: c.id == s.collaborator_id,
        join: w in Workspace,
        on: w.id == s.workspace_id and w.status == "active",
        where:
          s.id == ^session_id and
            is_nil(s.revoked_at) and
            s.expires_at > ^now and
            c.status == "active" and
            is_nil(c.user_id)
      )
    ) and task_still_open?(state.workspace_id, state.group_id, state.task_id)
  end

  def member_still_authorized?(_state), do: false

  defp task_still_open?(workspace_id, group_id, board_id) do
    workspace_result =
      if is_binary(workspace_id) and workspace_id != "" do
        Workspaces.collaboration_host(workspace_id)
      else
        Workspaces.get_by_group(group_id)
      end

    case workspace_result do
      {:ok, ws} ->
        scoped = Workspaces.scope_collaboration_group(ws, group_id)
        Comma.Collaborations.open_task(scoped, board_id) == :ok

      _ ->
        false
    end
  end

  ## Helpers

  defp build_ws_url(conn, ticket) do
    origin =
      CommaWeb.StationOrigin.of(conn) ||
        CommaWeb.StationOrigin.request_origin(conn) ||
        "http://127.0.0.1"

    ws_origin =
      origin
      |> String.replace_prefix("https://", "wss://")
      # nosem: javascript.lang.security.detect-insecure-websocket -- scheme mirrors the request's own origin
      |> String.replace_prefix("http://", "ws://")

    ws_origin <> "/v1/comma/whiteboard-realtime?ticket=" <> URI.encode_www_form(ticket)
  end

  defp websocket?(conn) do
    conn.method == "GET" and
      Enum.any?(get_req_header(conn, "upgrade"), &(String.downcase(&1) == "websocket"))
  end

  defp reply(conn, status, error) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(%{error: error}))
  end

  defp rewrite_activity_for_viewer(activity, true) when is_map(activity) do
    case activity["requester"] do
      %{"avatar_url" => url} = requester when is_binary(url) ->
        case rewrite_whiteboard_avatar_url_for_guest(url) do
          ^url ->
            activity

          rewritten ->
            Map.put(activity, "requester", Map.put(requester, "avatar_url", rewritten))
        end

      _ ->
        activity
    end
  end

  defp rewrite_activity_for_viewer(activity, _is_guest), do: activity

  defp rewrite_whiteboard_avatar_url_for_guest(url) when is_binary(url) do
    case Regex.run(
           ~r|\A/v1/comma/whiteboards/[^/]+/[^/]+/avatars/([^/]+)/([^/?#]+)\z|,
           url
         ) do
      [_full, user_id, avatar_id] ->
        "/v1/comma/public/collaborations/task/whiteboard/avatars/#{user_id}/#{avatar_id}"

      _ ->
        url
    end
  end

  defp heard(state), do: %{state | last_heard: now_ms()}
  defp now_ms, do: SystemsClock.monotonic_time(:millisecond)
end
