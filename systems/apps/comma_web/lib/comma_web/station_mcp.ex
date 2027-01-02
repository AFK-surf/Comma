defmodule CommaWeb.StationMcp do
  @moduledoc """
  Unified MCP JSON-RPC 2.0 gateway of a CFT Swarm for its CMFT machines
  (`POST /v1/comma/stations/mcp`).

  Authentication, either:

    * a managed L4ES station's Ed25519 key under tag `comma-station-mcp-v1`
      (`x-comma-station-*` headers). The call acts as the Project's Router,
      or as the agent and session named in `params._meta.metadata`
      (`agent_id`, `cft_session_id`) once that agent is verified to be a
      Worker of the same `(tenant_id, group_id)`;
    * a scoped bearer token (`Authorization: Bearer`, `CommaWeb.CmftMcpToken`)
      a bound Monoid workspace got with its dispatch. The identity comes only
      from the verified token; the Project must still be bound to that device.

  The tools an agent may use are its session Tool Disclosure
  (`SalixAgent.RoundConfig`), filtered again here by the agent's
  `disabled_tools`, `SalixAgent.ToolPolicy.role_disabled_tools/1` and its
  `inspector_policy` on every path: `tools/list`, `cft_tool_search`,
  `cft_tool_help`, `cft_tool_call` and a direct `tools/call`. A call runs in
  the request's own process (`SalixAgent.ExternalToolCall`) with every
  `source_message_ids` of the call (they place replies), where the session's
  own disclosure is checked once more, and answers with the tool's settled
  result. Neither the Session's actor nor its stored state is involved for an
  input whose provenance the token carries or its dedupe row keeps. Reply and send tools (`im_api.*`, `ui.create`,
  `oauth.request_authorization`) are available: in CMFT v2 they are the only
  way out (`outbound_mode: "mcp_only"`).

  `tools/list` stays small (at most 45 core tools and five CFT tools, well
  under a runtime's 128-tool cap); the rest of the catalog stays reachable
  without loss through `cft_tool_search`, `cft_tool_help` and `cft_tool_call`.
  `cft_vfs_read` and `cft_vfs_write` read and write the agent's workspace files
  (inbound attachments included) for file sends.

  A machine names the inputs a call answers in `_meta`, but it cannot name an
  input Comma did not deliver to this Session (an id that names none of its
  accepted inputs has no origin), and among those only the ids the call's
  `CommaWeb.CmftMcpToken` signs (the input its dispatch carried), narrowed to
  the ids the call names when it names any, are bound (`bound_source_ids/2`).
  The token is verified and checked live against this Project and machine
  (`station_id` or `device_id`) first. The bound ids alone decide:

    * whom a tool acts for: the person whose credentials, sign-ins and
      personal services it uses (`requester_source_message_ids`; none bound
      means no person, whatever `_meta` names);
      an `im_api.internal.task.create` naming no `source_message_id` while
      `_meta` names more than one person is refused (`acting_source_required`)
      rather than created for the signed input alone;
    * the catalog every discovery method and execution share (Task-delegated
      grants, Triage disclosure);
    * `policy/2`: `task_request.targets`, `task_request.send`,
      `task_request.list` and `task_request.update` run with the
      bound ids only, and are refused with `cmft_source_binding_required` when
      none is bound (a station call without a token, a token without signed
      ids, or no common id), however they are reached.

  Non-person inputs in a mixed Router turn are selected from the authenticated
  station's `_meta.source_message_ids` intersected with this Session's
  admitted dedupe rows rather than requiring the latest dispatch token to sign
  them. Turn membership on CMFT is a station declaration; Comma does not track
  external turn boundaries independently.
  If `_meta.source_message_ids` exceeds the gateway's cap (`@max_source_ids`)
  and is truncated, mixed-turn `own_work` fails closed.

  A token minted for a Swarm Task Request's own thread (`cft_req:<srq_id>`,
  `CommaWeb.CmftSwarmRequests`) signs that request: `task_request.report`
  (direct or through `cft_tool_call`, listed with its `request_id` and
  `content` schema) then reports for it only, through
  `CommaWeb.CmftSwarmRequests.report/2`, checked against the request's live
  binding to this machine (`station_id` or `device_id`) and Project. Every
  call on such a thread names the thread key as its only source, never an
  input of the Router Session it shares: no reply placement, no
  `reply_origin`, no person. Any other token reports only through the Cloud
  path, which needs a Cloud Task.
  """

  import Plug.Conn

  alias Comma.Ports.CmftControl
  alias Comma.Stations
  alias Comma.Stations.{Config, Signature}
  alias CommaWeb.CmftMcpToken
  alias SalixStore.RuntimeIds

  @mcp_tag "comma-station-mcp-v1"
  @max_mcp_bytes 12 * 1024 * 1024
  @protocol_version "2025-03-26"
  @excluded_tools MapSet.new(["wait_for", "end_turn", "call", "help"])
  @max_core_tools 45
  @max_source_ids 50
  @max_search_results 50
  @max_help_names 10
  @max_vfs_read_bytes 8 * 1024 * 1024
  @max_vfs_write_bytes 8 * 1024 * 1024

  # The tools most turns use, offered directly when allowed. The remaining
  # core slots take the disclosure's prompt-listed tools in their order.
  @core_priority ~w(
    im_api.internal.send_message
    im_api.internal.read_conversation
    im_api.internal.update_conversation
    im_api.internal.task.create
    im_api.internal.task.update
    im_api.internal.task.list
    im_api.slack.reply_message
    im_api.slack.add_reaction
    im_api.feishu.reply_text
    im_api.feishu.send_text
    im_api.lark.send_message
    im_api.qq.send_message
    im_api.telegram.send_message
    ui.create
    oauth.request_authorization
    mcp.list
    im.provider_apis_list
    im.connects_list
    fs.read_file
    fs.write_file
    fs.edit_file
    fs.list_files
    web.search
    web.read_pages
    web.http_request
    knowledge.search
    memory.search
    skill.create
    knowledge.record
    knowledge.defer
    knowledge.resolve
    loop.quiet
  )

  @meta_tools ~w(cft_tool_search cft_tool_help cft_tool_call cft_vfs_read cft_vfs_write)

  # Tools that act for the sender of the message a turn answers: they run only
  # for a source id the call's session token signs (`policy/2`).
  @source_bound_tools MapSet.new([
                        "task_request.targets",
                        "task_request.send",
                        "task_request.list",
                        "task_request.update",
                        "collaboration.list",
                        "collaboration.accept",
                        "collaboration.decline"
                      ])

  @doc """
  Reads the request body (at most 12 MiB) ahead of
  `Plug.Parsers`, keeping it as `raw_body` for the station signature and
  decoding it as `body_params`. A larger body is refused with 413 by
  `handle/1`.
  """
  def read_body(conn), do: read_body(conn, [], 0)

  defp read_body(conn, acc, size) do
    case Plug.Conn.read_body(conn, length: 1_048_576, read_length: 1_048_576) do
      {:ok, chunk, conn} ->
        finish_body(conn, [chunk | acc], size + byte_size(chunk))

      {:more, chunk, conn} when size + byte_size(chunk) <= @max_mcp_bytes ->
        read_body(conn, [chunk | acc], size + byte_size(chunk))

      {:more, _chunk, conn} ->
        conn |> assign(:mcp_body_too_large, true) |> put_body_params(%{})

      {:error, _reason} ->
        put_body_params(conn, %{})
    end
  end

  defp finish_body(conn, _acc, size) when size > @max_mcp_bytes,
    do: conn |> assign(:mcp_body_too_large, true) |> put_body_params(%{})

  defp finish_body(conn, acc, _size) do
    raw = acc |> Enum.reverse() |> IO.iodata_to_binary()

    params =
      case Jason.decode(raw) do
        {:ok, %{} = decoded} -> decoded
        _ -> %{}
      end

    conn |> assign(:raw_body, raw) |> put_body_params(params)
  end

  # `Plug.Parsers` then merges these into `params` and reads nothing more.
  defp put_body_params(conn, params), do: %{conn | body_params: params}

  def handle(conn) do
    raw_body = conn.assigns[:raw_body] || ""

    result =
      with true <- Config.enabled?() || {:error, :stations_unavailable},
           true <-
             (byte_size(raw_body) <= @max_mcp_bytes and conn.assigns[:mcp_body_too_large] != true) ||
               {:error, :too_large},
           {:ok, payload} <- decode_rpc_body(conn.body_params, raw_body),
           {:ok, ctx} <- authenticate(conn, raw_body, payload) do
        {:ok, handle_rpc(payload, with_catalog(payload, ctx))}
      end

    case result do
      {:ok, {:reply, response}} -> json(conn, 200, response)
      {:ok, :accepted} -> send_resp(conn, 202, "")
      {:error, reason} -> error_response(conn, reason)
    end
  end

  defp error_response(conn, reason) do
    case reason do
      :cmft_mcp_not_enabled -> json(conn, 403, %{error: "cmft_mcp_not_enabled"})
      :not_managed -> json(conn, 403, %{error: "cmft_mcp_not_enabled"})
      :station_group_mismatch -> json(conn, 403, %{error: "station_group_mismatch"})
      :project_inactive -> json(conn, 403, %{error: "cmft_mcp_not_enabled"})
      :workspace_not_bound -> json(conn, 403, %{error: "workspace_not_bound"})
      :agent_scope_forbidden -> json(conn, 403, %{error: "agent_scope_forbidden"})
      :station_removed -> json(conn, 404, %{error: "station_removed"})
      :invalid_signature -> json(conn, 401, %{error: "invalid_signature"})
      :invalid_token -> json(conn, 401, %{error: "invalid_token"})
      :too_large -> json(conn, 413, %{error: "too_large"})
      :stations_unavailable -> json(conn, 503, %{error: "stations_unavailable"})
      :not_configured -> json(conn, 503, %{error: "stations_unavailable"})
      _ -> json(conn, 400, %{error: "invalid_request"})
    end
  end

  # ── Authentication and identity ────────────────────────────────────────

  defp authenticate(conn, raw_body, payload) do
    case bearer(conn) do
      nil -> authenticate_station(conn, raw_body, payload)
      token -> authenticate_bearer(token)
    end
  end

  defp bearer(conn) do
    case get_req_header(conn, "authorization") do
      ["Bearer " <> token | _] when token != "" -> String.trim(token)
      ["bearer " <> token | _] when token != "" -> String.trim(token)
      _ -> nil
    end
  end

  defp authenticate_bearer(token) do
    with {:ok, %{device_id: device_id} = claims} when is_binary(device_id) <-
           CmftMcpToken.verify(token) |> require_target(:device_id),
         {:ok, mcp_ctx} <- CmftControl.project_mcp_context(claims.project_id, device_id) do
      token_identity(mcp_ctx, claims)
    end
  end

  defp authenticate_station(conn, raw_body, payload) do
    station_id = header(conn, "station")

    with :ok <-
           Signature.verify_request(
             @mcp_tag,
             CommaWeb.StationOrigin.of(conn),
             station_id,
             header(conn, "ts"),
             header(conn, "signature"),
             raw_body
           ),
         {:ok, station} <- Stations.active_station(station_id),
         station_enrolled_at_us =
           if(match?(%DateTime{}, Map.get(station, :enrolled_at)),
             do: DateTime.to_unix(station.enrolled_at, :microsecond),
             else: nil
           ),
         {:ok, mcp_ctx} <- CmftControl.station_mcp_context(station.id, station_enrolled_at_us),
         true <-
           (station.group_id == mcp_ctx.group_id and station.tenant_id == mcp_ctx.tenant_id) ||
             {:error, :station_group_mismatch} do
      case get_req_header(conn, "x-cmft-session-token") do
        [token | _] when token != "" ->
          # The Session a dispatch gave this chat: its agent, Session and role
          # come from the token, which must name this very station.
          with {:ok, %{station_id: ^station_id} = claims} <-
                 CmftMcpToken.verify(token) |> require_target(:station_id) do
            token_identity(mcp_ctx, claims)
          else
            {:ok, _other_station} -> {:error, :invalid_token}
            {:error, _} = error -> error
          end

        _ ->
          station_identity(mcp_ctx, requested_identity(payload))
      end
    end
  end

  defp require_target({:ok, claims}, key) do
    if is_binary(Map.get(claims, key)), do: {:ok, claims}, else: {:error, :invalid_token}
  end

  defp require_target(error, _key), do: error

  # The verified claims, re-checked live against the Project: same tenant and
  # group, a role the Project still runs here (a `workers_only` workspace
  # never runs the Router), and an agent the Project still owns.
  defp token_identity(mcp_ctx, claims) do
    cond do
      mcp_ctx.group_id != claims.group_id or mcp_ctx.tenant_id != claims.tenant_id or
          mcp_ctx.project_id != claims.project_id ->
        {:error, :agent_scope_forbidden}

      claims.role == "router" and mcp_ctx[:cmft_workspace_mode] == "workers_only" ->
        {:error, :agent_scope_forbidden}

      true ->
        with {:ok, agent} <- verify_agent(claims.agent_id, claims.role, mcp_ctx),
             :ok <- verify_session(claims.agent_id, claims.role, claims.cft_session_id, agent) do
          {:ok,
           mcp_ctx
           |> identity_ctx(agent, claims.agent_id, claims.cft_session_id, claims.role)
           |> Map.put(:signed_source_ids, claims[:source_message_ids])
           |> Map.put(:token_origins, token_origins(claims))
           |> Map.put(:platform, claims[:platform])
           |> Map.put(:machine_id, claims[:station_id] || claims[:device_id])
           |> Map.put(:swarm_request, swarm_request(claims))}
        end
    end
  end

  # The trusted origin the token carries, for the one input it signs.
  defp token_origins(%{origin: %{} = origin, source_message_ids: [id]}), do: %{id => origin}
  defp token_origins(_claims), do: %{}

  defp swarm_request(%{srq_id: id, thread_key: key}) when is_binary(id) and is_binary(key),
    do: %{srq_id: id, thread_key: key}

  defp swarm_request(_claims), do: nil

  # The agent a station call names in `_meta.metadata`: honored only for a
  # Worker of the station's own group, or the Project's Router itself.
  defp requested_identity(payload) do
    params = if is_map(payload["params"]), do: payload["params"], else: %{}
    meta = if is_map(params["_meta"]), do: params["_meta"], else: %{}
    metadata = if is_map(meta["metadata"]), do: meta["metadata"], else: %{}

    case {metadata["agent_id"], metadata["cft_session_id"]} do
      {agent_id, session_id} when is_binary(agent_id) and agent_id != "" ->
        %{agent_id: agent_id, session_id: session_id, role: metadata["role"]}

      _ ->
        nil
    end
  end

  # In `workers_only` the Router runs in the cloud: no CMFT machine acts as it.
  defp station_identity(%{cmft_workspace_mode: "workers_only"}, nil),
    do: {:error, :agent_scope_forbidden}

  defp station_identity(mcp_ctx, nil) do
    router_agent_id = mcp_ctx.router_agent_id || "router:" <> mcp_ctx.project_id
    {session_id, agent} = router_session(router_agent_id)
    {:ok, identity_ctx(mcp_ctx, agent, router_agent_id, session_id, "router")}
  end

  defp station_identity(mcp_ctx, %{agent_id: agent_id} = requested) do
    role = if agent_id == mcp_ctx.router_agent_id, do: "router", else: "worker"

    session_id =
      if role == "router" and not valid_session_id?(requested.session_id),
        do: elem(router_session(agent_id), 0),
        else: requested.session_id

    with true <-
           not (role == "router" and mcp_ctx[:cmft_workspace_mode] == "workers_only") ||
             {:error, :agent_scope_forbidden},
         {:ok, agent} <- verify_agent(agent_id, role, mcp_ctx),
         :ok <- verify_session(agent_id, role, session_id, agent) do
      {:ok, identity_ctx(mcp_ctx, agent, agent_id, session_id, role)}
    end
  end

  # The Router acts only in its canonical Session; a Worker in a well-formed
  # Session of its own.
  defp verify_session(router_agent_id, "router", session_id, _agent) do
    if session_id == elem(router_session(router_agent_id), 0),
      do: :ok,
      else: {:error, :agent_scope_forbidden}
  end

  defp verify_session(_agent_id, "worker", session_id, _agent) do
    if valid_session_id?(session_id), do: :ok, else: {:error, :agent_scope_forbidden}
  end

  defp verify_session(_agent_id, _role, _session_id, _agent), do: {:error, :agent_scope_forbidden}

  # An agent acts here only within its own Project: the Router is the
  # Project's Router; a Worker is a live, unbound Worker of the same tenant and
  # group. Anything else is another Swarm's or another tenant's agent.
  defp verify_agent(agent_id, "router", mcp_ctx) do
    if is_binary(agent_id) and agent_id == mcp_ctx.router_agent_id do
      case agent_record(agent_id) do
        {:ok, agent} -> {:ok, agent}
        _ -> {:ok, %{"role" => "router"}}
      end
    else
      {:error, :agent_scope_forbidden}
    end
  end

  defp verify_agent(agent_id, "worker", mcp_ctx) when is_binary(agent_id) do
    case agent_record(agent_id) do
      {:ok, %{"role" => "worker"} = agent} ->
        if agent["group_id"] == mcp_ctx.group_id and agent["tenant_id"] == mcp_ctx.tenant_id and
             not SalixAgent.AgentControl.archived?(agent) and
             not SalixAgent.StationBinding.bound?(agent),
           do: {:ok, agent},
           else: {:error, :agent_scope_forbidden}

      _ ->
        {:error, :agent_scope_forbidden}
    end
  end

  defp verify_agent(_agent_id, _role, _mcp_ctx), do: {:error, :agent_scope_forbidden}

  defp agent_record(agent_id) do
    SalixAgent.AgentControl.get_record(agent_id)
  rescue
    _ -> {:error, :not_found}
  catch
    :exit, _ -> {:error, :not_found}
  end

  defp router_session(router_agent_id) do
    case agent_record(router_agent_id) do
      {:ok, agent} ->
        session_id =
          case RuntimeIds.persisted_router_session_id(agent) do
            {:ok, sid} -> sid
            _ -> "router:" <> router_agent_id
          end

        {session_id, agent}

      _ ->
        {"router:" <> router_agent_id, %{"role" => "router"}}
    end
  rescue
    _ -> {"router:" <> router_agent_id, %{"role" => "router"}}
  end

  defp valid_session_id?(id) when is_binary(id) and id != "",
    do: SalixStore.Ids.valid_session_id?(id) or String.starts_with?(id, "router:")

  defp valid_session_id?(_id), do: false

  defp identity_ctx(mcp_ctx, agent, agent_id, session_id, role) do
    disabled =
      (List.wrap(agent["disabled_tools"]) ++ SalixAgent.ToolPolicy.role_disabled_tools(role))
      |> Enum.filter(&is_binary/1)
      |> MapSet.new()

    mcp_ctx
    |> Map.put(:router_agent_id, mcp_ctx.router_agent_id)
    |> Map.put(:agent_id, agent_id)
    |> Map.put(:session_id, session_id)
    |> Map.put(:role, role)
    |> Map.put(:disabled_tools, disabled)
    |> Map.put(:inspector_policy, agent["inspector_policy"])
    |> maybe_put_control_record(agent)
  end

  defp maybe_put_control_record(ctx, %{"agent_id" => id} = agent)
       when is_binary(id) and id != "" do
    Map.put(ctx, :control_record, SalixAgent.AgentRuntimeConfig.from_control(agent))
  end

  defp maybe_put_control_record(ctx, _agent), do: ctx

  # ── JSON-RPC ───────────────────────────────────────────────────────────

  defp handle_rpc(%{"jsonrpc" => "2.0", "method" => "initialize"} = req, _ctx) do
    {:reply,
     %{
       "jsonrpc" => "2.0",
       "id" => req["id"],
       "result" => %{
         "protocolVersion" => @protocol_version,
         "capabilities" => %{"tools" => %{}},
         "serverInfo" => %{"name" => "cft", "version" => "2.0"}
       }
     }}
  end

  defp handle_rpc(%{"jsonrpc" => "2.0", "method" => "notifications/initialized"} = req, _ctx) do
    if Map.has_key?(req, "id") do
      {:reply, %{"jsonrpc" => "2.0", "id" => req["id"], "result" => %{}}}
    else
      :accepted
    end
  end

  defp handle_rpc(%{"jsonrpc" => "2.0", "method" => method} = req, %{
         provenance_unavailable: true
       })
       when method in ["tools/list", "tools/call"] do
    {:reply, provenance_unavailable(req["id"])}
  end

  defp handle_rpc(%{"jsonrpc" => "2.0", "method" => method} = req, %{
         catalog_unavailable: _reason
       })
       when method in ["tools/list", "tools/call"] do
    {:reply, catalog_unavailable(req["id"])}
  end

  defp handle_rpc(%{"jsonrpc" => "2.0", "method" => "tools/list"} = req, ctx) do
    catalog = allowed_catalog(ctx)

    tools =
      (catalog
       |> core_tools()
       |> Enum.map(&mcp_tool/1)) ++ meta_tool_specs(catalog)

    {:reply, %{"jsonrpc" => "2.0", "id" => req["id"], "result" => %{"tools" => tools}}}
  end

  defp handle_rpc(%{"jsonrpc" => "2.0", "method" => "tools/call"} = req, ctx) do
    id = req["id"]
    params = if is_map(req["params"]), do: req["params"], else: %{}
    requested_name = params["name"]
    {source_message_ids, truncated?} = call_source_ids_with_truncation(ctx, params)
    ctx = if truncated?, do: Map.put(ctx, :source_message_ids_truncated, true), else: ctx
    mark_sources_seen(ctx, source_message_ids)

    result =
      with {:ok, arguments} <- tool_arguments(params),
           do: call_tool(requested_name, arguments, source_message_ids, ctx)

    case result do
      {:unknown, _name} ->
        {:reply, rpc_error(id, -32_602, "Unknown or unavailable tool")}

      # The provenance of the call's inputs could not be read: nothing ran.
      {:error, {:provenance_unavailable, _reason}} ->
        {:reply, provenance_unavailable(id)}

      {:error, reason}
      when reason in [
             :external_tool_config_overloaded,
             :external_tool_config_timeout,
             :external_tool_config_unavailable
           ] ->
        {:reply, catalog_unavailable(id)}

      {:error, {tag, _detail}}
      when tag in [:cache_build_exit, :cache_build_exception, :parallel_runtime_read_failed] ->
        {:reply, catalog_unavailable(id)}

      result ->
        {:reply, %{"jsonrpc" => "2.0", "id" => id, "result" => format_tool_result(result)}}
    end
  end

  defp handle_rpc(%{"jsonrpc" => "2.0", "method" => _unknown} = req, _ctx) do
    {:reply, rpc_error(req["id"], -32_601, "Method not found")}
  end

  defp handle_rpc(req, _ctx) do
    id = if is_map(req), do: req["id"], else: nil
    {:reply, rpc_error(id, -32_600, "Invalid Request")}
  end

  # A misnamed arguments key must not run the tool with no arguments.
  defp tool_arguments(%{"arguments" => arguments}) when is_map(arguments), do: {:ok, arguments}
  defp tool_arguments(%{"arguments" => _other}), do: {:ok, %{}}

  defp tool_arguments(holder) do
    case Enum.find(~w(Arguments args params parameters), &Map.has_key?(holder, &1)) do
      nil -> {:ok, %{}}
      key -> {:error, {:bad_request, ~s(Pass the tool arguments as "arguments", not "#{key}")}}
    end
  end

  defp provenance_unavailable(id),
    do: rpc_error(id, -32_603, "provenance_unavailable: try again")

  defp catalog_unavailable(id),
    do: rpc_error(id, -32_603, "tool_catalog_unavailable: try again")

  defp call_tool("cft_tool_search", args, _ids, ctx), do: {:ok, tool_search(args, ctx)}
  defp call_tool("cft_tool_help", args, _ids, ctx), do: {:ok, tool_help(args, ctx)}

  defp call_tool("cft_tool_call", args, ids, ctx) do
    case {args["name"], tool_arguments(args)} do
      {_name, {:error, _reason} = misnamed} ->
        misnamed

      {n, {:ok, arguments}} when is_binary(n) and n not in @meta_tools ->
        case call_tool(n, arguments, ids, ctx) do
          {:unknown, n} -> {:error, {:bad_request, "Unknown or unavailable tool: #{n}"}}
          result -> result
        end

      _ ->
        {:error, {:bad_request, "cft_tool_call needs the name of an allowed CFT tool"}}
    end
  end

  defp call_tool("cft_vfs_read", args, ids, ctx), do: vfs_read(args, ids, ctx)
  defp call_tool("cft_vfs_write", args, ids, ctx), do: vfs_write(args, ids, ctx)

  defp call_tool(name, arguments, ids, ctx) when is_binary(name) and name != "" do
    case policy(name, request_bound_ids(ctx, ids)) do
      {:error, _reason} = refused ->
        refused

      :ok ->
        case resolve_canonical_tool_name(name, ctx) do
          {:ok, canonical} -> invoke_tool(ctx, canonical, arguments, ids)
          :error -> {:unknown, name}
        end
    end
  end

  defp call_tool(name, _arguments, _ids, _ctx), do: {:unknown, name}

  # ── Catalog and policy ─────────────────────────────────────────────────

  @doc false
  # The tools this agent may call: its Tool Disclosure's callable entries,
  # filtered by its policy. `{name, entry}` pairs, in disclosure order.
  def allowed_catalog(%{catalog: catalog}) when is_list(catalog), do: catalog

  def allowed_catalog(ctx) do
    raw_entries(ctx)
    |> Enum.filter(fn entry ->
      name = is_map(entry) && entry["name"]
      is_binary(name) and name != "" and policy_allowed?(name, ctx)
    end)
    |> Enum.uniq_by(& &1["name"])
  end

  # One catalog read per request: the tool methods read it several times.
  # The catalog is the agent's for this Session as the round would see it,
  # with the trusted origins of the inputs this call is bound to
  # (`bound_source_ids/2`) only, so Task-delegated grants and Triage
  # disclosure apply only for an input Comma dispatched with this token.
  # Listing, search, help and execution share this one set. The origins come
  # from the token, else the inputs' stored provenance
  # (`SalixAgent.ExternalToolCall.resolve_origins/4`); the configuration is
  # built from the agent and its Group, without the Session.
  defp with_catalog(%{"method" => method} = payload, ctx)
       when method in ["tools/list", "tools/call"] do
    params = if is_map(payload["params"]), do: payload["params"], else: %{}
    bound = bound_source_ids(ctx, extract_source_message_ids(params))

    case session_context(ctx, bound) do
      {:ok, session_context} ->
        ctx =
          ctx
          |> Map.put(:bound_source_ids, bound)
          |> Map.put(:session_context, session_context)

        case fetch_runtime_config(ctx, session_context) do
          {:ok, config} ->
            ctx = Map.put(ctx, :runtime_config, config)
            Map.put(ctx, :catalog, request_catalog(allowed_catalog(ctx), ctx))

          {:error, reason} ->
            if transient_catalog_error?(reason) and not custom_tools_fn_configured?() do
              Map.put(ctx, :catalog_unavailable, reason)
            else
              ctx = Map.put(ctx, :runtime_config, nil)
              Map.put(ctx, :catalog, request_catalog(allowed_catalog(ctx), ctx))
            end
        end

      # The bound inputs' provenance (meeting and Triage scopes, grants) could
      # not be read: no tool is listed or runs without it.
      {:error, _reason} ->
        Map.put(ctx, :provenance_unavailable, true)
    end
  end

  defp with_catalog(_payload, ctx), do: ctx

  # On a Swarm Task Request's own thread, `task_request.report` is the CMFT
  # report (`report_swarm_request/2`): the request id and the text, no Task.
  defp request_catalog(catalog, %{swarm_request: %{}}) do
    Enum.map(catalog, fn
      %{"name" => "task_request.report"} = entry ->
        Map.merge(entry, %{
          "description" =>
            "Send the requester the result of this thread's Swarm Task request, once, when the work is done. content is all they get: write what answers them and leave out what they need not see. A different report later is refused.",
          "input_schema" => %{
            "type" => "object",
            "additionalProperties" => false,
            "properties" => %{
              "request_id" => %{
                "type" => "string",
                "description" => "The request_id this thread was given."
              },
              "content" => %{
                "type" => "string",
                "description" => "The text the requester gets."
              }
            },
            "required" => ["request_id", "content"]
          }
        })

      entry ->
        entry
    end)
  end

  defp request_catalog(catalog, _ctx), do: catalog

  # The inputs a call answers. On a Swarm Task Request's own thread that is
  # the request itself (its thread key), never an input of the Router Session
  # the thread shares: with none, the Session would take its current inputs,
  # and a send without a destination would default to their IM chat.
  defp call_source_ids_with_truncation(%{swarm_request: %{thread_key: key}}, _params),
    do: {[key], false}

  defp call_source_ids_with_truncation(_ctx, params),
    do: extract_source_message_ids_with_truncation(params)

  defp mark_sources_seen(%{swarm_request: %{}}, _ids), do: :ok
  defp mark_sources_seen(_ctx, []), do: :ok

  defp mark_sources_seen(%{agent_id: agent_id, session_id: session_id}, ids)
       when is_binary(agent_id) and is_binary(session_id) and is_list(ids) do
    _ =
      SalixAgent.AgentActor.mark_external_sources_seen(agent_id, session_id, ids, timeout: 1_000)

    :ok
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  defp mark_sources_seen(_ctx, _ids), do: :ok

  @doc false
  # Like a round's context, but with the bound ids and their origins only,
  # never the Session's whole current turn: no bound input, no origin. The IM
  # discovery seam picks the current origin and its source id itself
  # (Task-delegated grants check that pairing).
  # `{:ok, context}`, or `{:error, reason}` when the provenance cannot be read.
  def session_context(ctx, source_message_ids) do
    with {:ok, origins, _info} <-
           SalixAgent.ExternalToolCall.resolve_origins(
             ctx.agent_id,
             ctx.session_id,
             source_message_ids,
             Map.get(ctx, :token_origins, %{})
           ) do
      {:ok,
       %{
         session_id: ctx.session_id,
         source_message_ids: source_message_ids,
         trusted_origins: Enum.flat_map(source_message_ids, &List.wrap(origins[&1]))
       }
       |> then(&if(is_binary(ctx[:platform]), do: Map.put(&1, :platform, ctx.platform), else: &1))}
    end
  rescue
    error -> {:error, error}
  catch
    :exit, reason -> {:error, reason}
  end

  defp fetch_runtime_config(ctx, session_context) do
    session_context =
      case ctx[:control_record] do
        %{} = control_record -> Map.put(session_context, :control_record, control_record)
        _ -> session_context
      end

    case SalixAgent.ExternalToolCall.runtime_session_config(
           ctx.agent_id,
           ctx.role,
           session_context
         ) do
      {:ok, config} -> {:ok, config}
      {:error, reason} -> {:error, reason}
      other -> {:error, other}
    end
  rescue
    error -> {:error, error}
  catch
    :exit, reason -> {:error, reason}
  end

  defp custom_tools_fn_configured? do
    case SystemsRuntime.get_env(:comma_web, :station_mcp_tools_fn) do
      fun when is_function(fun, 1) or is_function(fun, 0) -> true
      _ -> false
    end
  end

  defp transient_catalog_error?(reason)
       when reason in [
              :external_tool_config_overloaded,
              :external_tool_config_timeout,
              :external_tool_config_unavailable
            ],
       do: true

  defp transient_catalog_error?({tag, _})
       when tag in [:cache_build_exit, :cache_build_exception, :parallel_runtime_read_failed],
       do: true

  defp transient_catalog_error?(_), do: false

  defp raw_entries(ctx) do
    case SystemsRuntime.get_env(:comma_web, :station_mcp_tools_fn) do
      specs_fn when is_function(specs_fn, 1) -> specs_fn.(ctx)
      specs_fn when is_function(specs_fn, 0) -> specs_fn.()
      _ -> disclosure_entries(ctx)
    end
    |> List.wrap()
  end

  defp disclosure_entries(ctx) do
    case ctx[:runtime_config] do
      %{tool_disclosure: %{"tools" => tools}} when is_list(tools) ->
        tools
        |> Enum.filter(&(&1["callable"] == true))
        |> Enum.map(fn entry ->
          entry
          |> Map.put("input_schema", SalixAgent.ToolDisclosure.entry_schema(entry))
          |> Map.put_new("description", entry["manual"] || entry["summary"] || "")
        end)

      _ ->
        []
    end
  rescue
    _ -> []
  catch
    :exit, _ -> []
  end

  @doc false
  def policy_allowed?(name, ctx) do
    policy(name, Map.get(ctx, :bound_source_ids, [])) == :ok and
      not MapSet.member?(@excluded_tools, name) and
      not Enum.any?(
        SalixAgent.ToolPolicy.tool_permission_names(name),
        &MapSet.member?(Map.get(ctx, :disabled_tools, MapSet.new()), &1)
      ) and
      SalixAgent.InspectorPolicy.allowed_disclosure?(
        %{inspector_policy: Map.get(ctx, :inspector_policy)},
        %{"name" => name}
      )
  end

  defp core_tools(catalog) do
    by_name = Map.new(catalog, &{&1["name"], &1})
    priority = Enum.flat_map(@core_priority, &List.wrap(by_name[&1]))
    chosen_priority = MapSet.new(priority, & &1["name"])

    visible_entries =
      Enum.filter(catalog, fn entry ->
        not MapSet.member?(chosen_priority, entry["name"]) and
          entry["prompt_visibility"] in [nil, "manual", "summary"]
      end)

    visible_by_name = Map.new(visible_entries, &{&1["name"], &1})

    standard_im_read =
      Enum.flat_map(
        SalixAgent.ToolDisclosure.standard_im_read_summary_tools(),
        &List.wrap(visible_by_name[&1])
      )

    chosen_standard_im = MapSet.new(standard_im_read, & &1["name"])
    rest = Enum.reject(visible_entries, &MapSet.member?(chosen_standard_im, &1["name"]))

    Enum.take(priority ++ standard_im_read ++ rest, @max_core_tools)
  end

  defp mcp_tool(entry) do
    %{
      "name" => to_mcp_name(entry["name"]),
      "description" => description(entry),
      "inputSchema" => schema(entry)
    }
  end

  defp description(%{"name" => "fs.read_file"}) do
    SalixAgent.Tools.read_file_description(:mcp)
  end

  defp description(entry),
    do: entry["description"] || entry["manual"] || entry["summary"] || ""

  defp schema(%{"name" => "fs.read_file"} = entry) do
    entry
    |> raw_schema()
    |> strip_schema_property("vision_query")
  end

  defp schema(entry), do: raw_schema(entry)

  defp raw_schema(entry) do
    case entry["input_schema"] || entry["inputSchema"] do
      %{} = schema -> schema
      _ -> %{"type" => "object", "properties" => %{}}
    end
  end

  defp strip_schema_property(%{} = schema, prop) do
    schema =
      case schema["properties"] do
        %{} = props -> Map.put(schema, "properties", Map.delete(props, prop))
        _ -> schema
      end

    case schema["required"] do
      req when is_list(req) -> Map.put(schema, "required", Enum.reject(req, &(&1 == prop)))
      _ -> schema
    end
  end

  defp resolve_canonical_tool_name(name, ctx) do
    catalog = allowed_catalog(ctx)

    case Enum.find(catalog, fn entry ->
           entry["name"] == name or to_mcp_name(entry["name"]) == name
         end) do
      %{"name" => canonical} -> {:ok, canonical}
      _ -> :error
    end
  end

  defp to_mcp_name(canonical_name) when is_binary(canonical_name),
    do: String.replace(canonical_name, ".", "__")

  # ── CFT tools ──────────────────────────────────────────────────────────

  defp meta_tool_specs(catalog) do
    names = MapSet.new(catalog, & &1["name"])

    [
      %{
        "name" => "cft_tool_search",
        "description" =>
          "Search every CFT tool you are allowed to use by words or category (for example `im_api.slack`, `calendar`, `drive`). Returns names and one-line summaries. Read a tool's schema with cft_tool_help, then call it with cft_tool_call.",
        "inputSchema" => %{
          "type" => "object",
          "properties" => %{
            "query" => %{
              "type" => "string",
              "description" => "Words to match in names and summaries."
            },
            "category" => %{
              "type" => "string",
              "description" => "Name prefix, such as im_api.feishu."
            },
            "limit" => %{"type" => "integer", "minimum" => 1, "maximum" => @max_search_results},
            "offset" => %{"type" => "integer", "minimum" => 0}
          }
        }
      },
      %{
        "name" => "cft_tool_help",
        "description" =>
          "The full description and exact JSON input schema of allowed CFT tools, by canonical name (for example im_api.slack.pin_message).",
        "inputSchema" => %{
          "type" => "object",
          "properties" => %{
            "name" => %{"type" => "string"},
            "names" => %{
              "type" => "array",
              "items" => %{"type" => "string"},
              "maxItems" => @max_help_names
            }
          }
        }
      },
      %{
        "name" => "cft_tool_call",
        "description" => "Call any allowed CFT tool by canonical name with its arguments.",
        "inputSchema" => %{
          "type" => "object",
          "properties" => %{
            "name" => %{"type" => "string"},
            "arguments" => %{"type" => "object"}
          },
          "required" => ["name"]
        }
      }
    ] ++
      if(MapSet.member?(names, "fs.read_file"),
        do: [
          %{
            "name" => "cft_vfs_read",
            "description" =>
              "Read raw file bytes of your CFT workspace or an inbound attachment (its attachments[].vfs_path). Text comes back as text, binary files as base64 with mime and size. To visually inspect an image, call fs__read_file instead (it returns native image content).",
            "inputSchema" => %{
              "type" => "object",
              "properties" => %{
                "path" => %{"type" => "string"},
                "max_bytes" => %{
                  "type" => "integer",
                  "minimum" => 1,
                  "maximum" => @max_vfs_read_bytes
                }
              },
              "required" => ["path"]
            }
          }
        ],
        else: []
      ) ++
      if(MapSet.member?(names, "fs.write_file"),
        do: [
          %{
            "name" => "cft_vfs_write",
            "description" =>
              "Write a text or base64 file into your CFT workspace. Returns its path (for im_api.* file/media tools and internal file blocks) and file_ref (for internal image blocks).",
            "inputSchema" => %{
              "type" => "object",
              "properties" => %{
                "path" => %{"type" => "string"},
                "content" => %{"type" => "string"},
                "encoding" => %{"type" => "string", "enum" => ["text", "base64"]}
              },
              "required" => ["path", "content"]
            }
          }
        ],
        else: []
      )
  end

  defp tool_search(args, ctx) do
    query =
      (args["query"] || "")
      |> to_string()
      |> String.downcase()
      |> String.split(~r/\s+/, trim: true)

    category = args["category"] |> to_string() |> String.trim() |> String.downcase()
    limit = clamp(args["limit"], 1, @max_search_results, 20)
    offset = clamp(args["offset"], 0, 100_000, 0)

    matches =
      ctx
      |> allowed_catalog()
      |> Enum.filter(fn entry ->
        name = String.downcase(entry["name"])
        text = name <> " " <> String.downcase(to_string(entry["summary"] || description(entry)))

        (category == "" or String.starts_with?(name, category)) and
          Enum.all?(query, &String.contains?(text, &1))
      end)

    %{
      "total" => length(matches),
      "tools" =>
        matches
        |> Enum.drop(offset)
        |> Enum.take(limit)
        |> Enum.map(fn entry ->
          %{
            "name" => entry["name"],
            "mcp_name" => to_mcp_name(entry["name"]),
            "summary" => first_line(entry["summary"] || description(entry))
          }
        end)
    }
  end

  defp tool_help(args, ctx) do
    names =
      (List.wrap(args["names"]) ++ List.wrap(args["name"]))
      |> Enum.filter(&(is_binary(&1) and &1 != ""))
      |> Enum.uniq()
      |> Enum.take(@max_help_names)

    catalog = allowed_catalog(ctx)

    {found, missing} =
      Enum.reduce(names, {[], []}, fn name, {found, missing} ->
        case Enum.find(catalog, &(&1["name"] == name or to_mcp_name(&1["name"]) == name)) do
          nil ->
            {found, [name | missing]}

          entry ->
            {[
               %{
                 "name" => entry["name"],
                 "mcp_name" => to_mcp_name(entry["name"]),
                 "description" => description(entry),
                 "inputSchema" => schema(entry)
               }
               | found
             ], missing}
        end
      end)

    %{"tools" => Enum.reverse(found), "unavailable" => Enum.reverse(missing)}
  end

  defp vfs_read(args, ids, ctx) do
    max = clamp(args["max_bytes"], 1, @max_vfs_read_bytes, @max_vfs_read_bytes)

    with true <- tool_allowed?("fs.read_file", ctx) || {:error, :not_allowed},
         {:ok, path} <- vfs_path(args["path"]),
         {:ok, body} <-
           SalixAgent.AgentActor.external_file_read(ctx.agent_id, ctx.session_id, path,
             max_bytes: max,
             source_message_ids: ids
           ) do
      mime = MIME.from_path(path)
      text? = String.valid?(body) and text_mime?(mime)

      {:ok,
       %{
         "path" => path,
         "mime" => mime,
         "size" => byte_size(body),
         "encoding" => if(text?, do: "text", else: "base64"),
         "content" => if(text?, do: body, else: Base.encode64(body)),
         "file_ref" => %{"environment_id" => "vfs", "path" => path}
       }}
    else
      {:error, :not_allowed} -> {:error, {:bad_request, "cft_vfs_read is not allowed for you"}}
      {:error, :not_found} -> {:error, {:bad_request, "no such file"}}
      {:error, {:too_large, size}} -> {:error, {:bad_request, "file too large (#{size} bytes)"}}
      {:error, {:bad_request, _}} = error -> error
      _ -> {:error, :tool_execution_failed}
    end
  end

  defp vfs_write(args, ids, ctx) do
    encoding = args["encoding"] || "text"

    with true <- tool_allowed?("fs.write_file", ctx) || {:error, :not_allowed},
         {:ok, path} <- vfs_path(args["path"]),
         {:ok, content} <- decode_content(args["content"], encoding),
         true <-
           byte_size(content) <= @max_vfs_write_bytes || {:error, {:bad_request, "too large"}},
         {:ok, _written} <-
           SalixAgent.AgentActor.external_file_write(ctx.agent_id, ctx.session_id, path, content,
             source_message_ids: ids,
             source_message_ids_truncated: ctx[:source_message_ids_truncated] == true
           ) do
      {:ok,
       %{
         "path" => path,
         "size" => byte_size(content),
         "mime" => MIME.from_path(path),
         "file_ref" => %{"environment_id" => "vfs", "path" => path}
       }}
    else
      {:error, :not_allowed} -> {:error, {:bad_request, "cft_vfs_write is not allowed for you"}}
      {:error, {:bad_request, _}} = error -> error
      {:error, reason} -> {:error, {:bad_request, "write failed: #{inspect(reason)}"}}
      _ -> {:error, :tool_execution_failed}
    end
  end

  defp tool_allowed?(name, ctx), do: Enum.any?(allowed_catalog(ctx), &(&1["name"] == name))

  defp vfs_path(path) when is_binary(path) do
    trimmed = String.trim(path)

    cond do
      trimmed == "" or byte_size(trimmed) > 1024 ->
        {:error, {:bad_request, "path is required"}}

      not String.starts_with?(trimmed, "/") ->
        {:error, {:bad_request, "path must be absolute (start with /)"}}

      ".." in Path.split(trimmed) ->
        {:error, {:bad_request, "path must not contain .."}}

      true ->
        {:ok, trimmed}
    end
  end

  defp vfs_path(_path), do: {:error, {:bad_request, "path is required"}}

  defp decode_content(content, "text") when is_binary(content), do: {:ok, content}

  defp decode_content(content, "base64") when is_binary(content) do
    case Base.decode64(content, ignore: :whitespace) do
      {:ok, bytes} -> {:ok, bytes}
      :error -> {:error, {:bad_request, "content is not valid base64"}}
    end
  end

  defp decode_content(_content, _encoding),
    do: {:error, {:bad_request, "content must be a string and encoding text or base64"}}

  defp text_mime?("text/" <> _), do: true

  defp text_mime?(mime),
    do:
      mime in ~w(application/json application/xml application/javascript application/x-yaml application/yaml application/toml application/x-sh application/octet-stream)

  # ── Execution ──────────────────────────────────────────────────────────

  @doc """
  Whether a machine may run `name` through this gateway, given
  `bound_source_ids`, the source message ids of the call its verified session
  token signs (`bound_source_ids/2`): `:ok`, or
  `{:error, :cmft_source_binding_required}` for a tool that acts for the
  sender of the message a turn answers (`task_request.targets`,
  `task_request.send`, `task_request.list`, `task_request.update`) when no id
  is bound.
  """
  @spec policy(term(), [String.t()]) :: :ok | {:error, :cmft_source_binding_required}
  def policy(name, bound_source_ids) when is_binary(name) do
    if source_bound_tool?(name) and bound_source_ids == [],
      do: {:error, :cmft_source_binding_required},
      else: :ok
  end

  def policy(_name, _bound_source_ids), do: :ok

  @doc """
  The source message ids a call is bound to: those its verified session token
  signs, narrowed to the ids the call names in `_meta` when it names any. None
  for a call without a token or with a token signed before the claim existed.
  """
  @spec bound_source_ids(map(), [String.t()]) :: [String.t()]
  def bound_source_ids(%{signed_source_ids: signed}, []) when is_list(signed), do: signed

  def bound_source_ids(%{signed_source_ids: signed}, ids) when is_list(signed),
    do: Enum.filter(ids, &(&1 in signed))

  def bound_source_ids(_ctx, _ids), do: []

  defp source_bound_tool?(name),
    do: MapSet.member?(@source_bound_tools, String.replace(name, "__", "."))

  defp request_bound_ids(ctx, ids),
    do: Map.get_lazy(ctx, :bound_source_ids, fn -> bound_source_ids(ctx, ids) end)

  # Two sources go to the tool. The person a tool acts for, and whose
  # credentials and sign-ins it uses, comes only from the bound ids
  # (`requester_source_message_ids`; none bound means no person). The call's
  # `_meta` ids, of which only the Session's own inputs have an origin, keep
  # placing replies in the thread they answer. A tool that acts for a
  # message's sender (`task_request.*`) runs with the bound ids for both.
  defp invoke_tool(ctx, canonical_name, arguments, source_message_ids) do
    bound = request_bound_ids(ctx, source_message_ids)

    case policy(canonical_name, bound) do
      :ok ->
        if canonical_name == "task_request.report" and is_map(ctx[:swarm_request]) do
          report_swarm_request(ctx, arguments)
        else
          ids = if source_bound_tool?(canonical_name), do: bound, else: source_message_ids

          exec_opts =
            if(ids == [], do: [], else: [source_message_ids: ids]) ++
              [requester_source_message_ids: bound] ++
              if(ctx[:source_message_ids_truncated] == true,
                do: [source_message_ids_truncated: true],
                else: []
              )

          execute_tool(ctx, canonical_name, arguments, exec_opts)
        end

      {:error, _reason} = refused ->
        refused
    end
  end

  # A Swarm Task Request's own thread (`CommaWeb.CmftSwarmRequests`): the
  # report binds to the request its token signs, never to a Cloud Task; it is
  # archived at the external-runtime seam like the agent's other tool calls.
  defp report_swarm_request(ctx, arguments) do
    SalixAgent.AgentActor.external_tool_call(
      ctx.agent_id,
      ctx.session_id,
      "task_request.report",
      arguments,
      fn -> CommaWeb.CmftSwarmRequests.report(arguments, ctx) end
    )
  rescue
    _ -> {:error, :tool_execution_failed}
  catch
    :exit, _ -> {:error, :tool_execution_failed}
  end

  # The tool runs in this request's process (`SalixAgent.ExternalToolCall`):
  # its result is the call's answer. `exec_opts` name the reply sources and
  # the person; the provenance the token carries and the catalog's
  # configuration (built for the bound ids) come from `ctx`.
  defp execute_tool(ctx, canonical_name, arguments, exec_opts) do
    case SystemsRuntime.get_env(:comma_web, :station_mcp_executor) do
      executor when is_function(executor, 5) ->
        executor.(ctx.agent_id, ctx.session_id, canonical_name, arguments, exec_opts)

      executor when is_function(executor, 4) ->
        executor.(ctx.agent_id, ctx.session_id, canonical_name, arguments)

      _ ->
        ids = Keyword.get(exec_opts, :source_message_ids, [])
        bound = Keyword.fetch!(exec_opts, :requester_source_message_ids)

        # Router tool disclosure does not depend on `source_message_ids` or
        # `trusted_origins` (only Workers resolve Task-delegated IM grants,
        # triage_investigation, and quick_cua from origins).
        opts =
          [
            role: ctx.role,
            source_message_ids: ids,
            requester_source_message_ids: bound,
            origins: Map.get(ctx, :token_origins, %{}),
            platform: ctx[:platform],
            materialize_mcp_images: true
          ] ++
            if(Keyword.get(exec_opts, :source_message_ids_truncated, false),
              do: [source_message_ids_truncated: true],
              else: []
            ) ++
            if(
              is_map(ctx[:runtime_config]) and
                (ctx.role != "worker" or (bound != [] and ids in [[], bound])),
              do: [config: ctx.runtime_config],
              else: []
            )

        case SalixAgent.ExternalToolCall.execute(
               ctx.agent_id,
               ctx.session_id,
               canonical_name,
               arguments,
               opts
             ) do
          {:ok, result} -> {:ok, tool_result(result)}
          {:error, _} = error -> error
        end
    end
  rescue
    _ -> {:error, :tool_execution_failed}
  catch
    :exit, _ -> {:error, :tool_execution_failed}
  end

  # A settled tool result as the MCP answer: its content, and whether it failed
  # (an error, or guidance the call must act on).
  defp tool_result(result) do
    failed? =
      result_value(result, :error) in [true, "true"] or
        result_value(result, :status) == "guidance"

    content = result_value(result, :content) || result_value(result, :output) || ""
    mcp_content = result_value(result, :mcp_content)

    base = %{
      "is_error" => failed?,
      "content" => encode_text(content),
      "status" => if(failed?, do: "error", else: "completed")
    }

    if not failed? and is_list(mcp_content) and mcp_content != [] do
      Map.put(base, "mcp_content", mcp_content)
    else
      base
    end
  end

  defp result_value(map, key) do
    case Map.fetch(map, key) do
      {:ok, value} -> value
      :error -> Map.get(map, Atom.to_string(key))
    end
  end

  # Every distinct source message id of the call from transport `_meta` only:
  # Pion forwards all ids of the delivered batch in `_meta.source_message_ids`;
  # older stations name one in `_meta.source_message_id` or
  # `_meta.metadata.source_message_id`. Model-supplied tool arguments are never
  # trusted for provenance; trusted origin is always derived server-side.
  defp extract_source_message_ids(params) do
    {ids, _truncated?} = extract_source_message_ids_with_truncation(params)
    ids
  end

  defp extract_source_message_ids_with_truncation(params) do
    meta = if is_map(params["_meta"]), do: params["_meta"], else: %{}
    nested_meta = if is_map(meta["metadata"]), do: meta["metadata"], else: %{}

    candidates =
      List.wrap(meta["source_message_ids"]) ++
        [
          meta["source_message_id"],
          nested_meta["source_message_id"]
        ]

    {ids, truncated?} = normalize_source_ids(candidates)
    {ids, truncated? or meta["source_message_ids_truncated"] == true}
  end

  @doc false
  def normalize_source_ids(candidates) when is_list(candidates) do
    unique =
      candidates
      |> Enum.flat_map(fn
        id when is_binary(id) ->
          case String.trim(id) do
            "" -> []
            trimmed -> [trimmed]
          end

        _ ->
          []
      end)
      |> Enum.uniq()

    {ids, rest} = Enum.split(unique, @max_source_ids)
    {ids, rest != []}
  end

  defp format_tool_result({:ok, %{"is_error" => true, "content" => content, "status" => _}})
       when is_binary(content) and content != "" do
    %{"content" => [%{"type" => "text", "text" => content}], "isError" => true}
  end

  defp format_tool_result({:ok, %{"is_error" => true} = payload}) do
    %{"content" => [%{"type" => "text", "text" => encode_text(payload)}], "isError" => true}
  end

  defp format_tool_result(
         {:ok, %{"is_error" => false, "mcp_content" => items, "status" => status}}
       )
       when is_list(items) and status in ["completed", "running", "async_running"] do
    %{"content" => items, "isError" => false}
  end

  defp format_tool_result({:ok, %{"is_error" => false, "content" => content, "status" => status}})
       when is_binary(content) and status in ["completed", "running", "async_running"] do
    %{"content" => [%{"type" => "text", "text" => content}], "isError" => false}
  end

  defp format_tool_result({:ok, %{error: true, content: content}})
       when is_binary(content) and content != "" do
    %{"content" => [%{"type" => "text", "text" => content}], "isError" => true}
  end

  defp format_tool_result({:ok, %{status: "guidance", content: content}})
       when is_binary(content) and content != "" do
    %{"content" => [%{"type" => "text", "text" => content}], "isError" => true}
  end

  defp format_tool_result({:ok, %{error: true} = payload}) do
    %{"content" => [%{"type" => "text", "text" => encode_text(payload)}], "isError" => true}
  end

  defp format_tool_result({:ok, payload}) do
    %{"content" => [%{"type" => "text", "text" => encode_text(payload)}], "isError" => false}
  end

  defp format_tool_result({:error, reason}) do
    %{
      "content" => [%{"type" => "text", "text" => format_error_reason(reason)}],
      "isError" => true
    }
  end

  defp format_tool_result(other) do
    %{"content" => [%{"type" => "text", "text" => encode_text(other)}], "isError" => false}
  end

  defp encode_text(text) when is_binary(text), do: text

  defp encode_text(value) do
    case Jason.encode(value) do
      {:ok, encoded} -> encoded
      {:error, _} -> inspect(value)
    end
  end

  defp format_error_reason({:bad_request, msg}) when is_binary(msg), do: msg
  defp format_error_reason(reason) when is_binary(reason), do: reason
  defp format_error_reason(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp format_error_reason(_), do: "tool_execution_failed"

  defp clamp(n, lo, hi, _default) when is_integer(n), do: n |> max(lo) |> min(hi)
  defp clamp(_n, _lo, _hi, default), do: default

  defp first_line(text) when is_binary(text),
    do: text |> String.split("\n", parts: 2) |> hd() |> String.slice(0, 300)

  defp first_line(_), do: ""

  defp decode_rpc_body(params, _raw) when is_map(params) and map_size(params) > 0,
    do: {:ok, params}

  defp decode_rpc_body(_params, raw) when is_binary(raw) and raw != "" do
    case Jason.decode(raw) do
      {:ok, decoded} when is_map(decoded) -> {:ok, decoded}
      _ -> {:error, :invalid_request}
    end
  end

  defp decode_rpc_body(_, _), do: {:error, :invalid_request}

  defp rpc_error(id, code, message) do
    %{
      "jsonrpc" => "2.0",
      "id" => id,
      "error" => %{"code" => code, "message" => message}
    }
  end

  defp header(conn, name) do
    case get_req_header(conn, "x-comma-station-" <> name) ++
           get_req_header(conn, "x-stillfail-" <> name) do
      [value | _] -> value
      [] -> nil
    end
  end

  defp json(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(body))
  end
end
