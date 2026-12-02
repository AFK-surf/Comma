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
  `cft_tool_help`, `cft_tool_call` and a direct `tools/call`. Execution goes
  through `SalixAgent.InternalAgentRuntime.execute_session_tool/5` with every
  `source_message_ids` of the call, where the session's own disclosure is
  checked once more. Reply and send tools (`im_api.*`, `ui.create`,
  `oauth.request_authorization`) are available: in CMFT v2 they are the only
  way out (`outbound_mode: "mcp_only"`).

  `tools/list` stays small (at most 45 core tools and five CFT tools, well
  under a runtime's 128-tool cap); the rest of the catalog stays reachable
  without loss through `cft_tool_search`, `cft_tool_help` and `cft_tool_call`.
  `cft_vfs_read` and `cft_vfs_write` read and write the agent's workspace files
  (inbound attachments included) for file sends.

  Every call applies `policy/1`: `task_request.targets` and `task_request.send`
  act for the person who sent the message a turn answers, and a call here is
  not yet bound server-side to that message, so they are refused with
  `cmft_source_binding_required` however they are reached.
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
    im_api.internal.triage.complete
    im_api.internal.task.create
    im_api.internal.task.update
    im_api.internal.task.list
    im_api.slack.reply_message
    im_api.slack.post_message
    im_api.slack.add_reaction
    im_api.feishu.reply_text
    im_api.feishu.send_text
    im_api.lark.send_message
    im_api.qq.send_message
    im_api.telegram.send_message
    ui.create
    oauth.request_authorization
    im.provider_apis_list
    im.connects_list
    fs.read_file
    fs.write_file
    fs.edit_file
    fs.list_files
    web.search
    web.read_pages
  )

  @meta_tools ~w(cft_tool_search cft_tool_help cft_tool_call cft_vfs_read cft_vfs_write)

  # Tools that act for the sender of the message a turn answers. Refused here
  # until a call is bound server-side to that message's thread.
  @source_bound_tools MapSet.new(["task_request.targets", "task_request.send"])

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
         {:ok, mcp_ctx} <- CmftControl.station_mcp_context(station.id),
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
          {:ok, identity_ctx(mcp_ctx, agent, claims.agent_id, claims.cft_session_id, claims.role)}
        end
    end
  end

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
  end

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
    arguments = if is_map(params["arguments"]), do: params["arguments"], else: %{}
    source_message_ids = extract_source_message_ids(params)

    case call_tool(requested_name, arguments, source_message_ids, ctx) do
      {:unknown, _name} ->
        {:reply, rpc_error(id, -32_602, "Unknown or unavailable tool")}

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

  defp call_tool("cft_tool_search", args, _ids, ctx), do: {:ok, tool_search(args, ctx)}
  defp call_tool("cft_tool_help", args, _ids, ctx), do: {:ok, tool_help(args, ctx)}

  defp call_tool("cft_tool_call", args, ids, ctx) do
    name = args["name"]
    arguments = if is_map(args["arguments"]), do: args["arguments"], else: %{}

    case name do
      n when is_binary(n) and n not in @meta_tools ->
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
    case policy(name) do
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
  # The catalog is the agent's for this Session as the round would see it:
  # the Session's own context, with the trusted origins of the messages this
  # call acts on, so Task-delegated grants and Triage disclosure apply.
  defp with_catalog(%{"method" => method} = payload, ctx)
       when method in ["tools/list", "tools/call"] do
    params = if is_map(payload["params"]), do: payload["params"], else: %{}
    ids = extract_source_message_ids(params)
    ctx = Map.put(ctx, :session_context, session_context(ctx, ids))
    Map.put(ctx, :catalog, allowed_catalog(ctx))
  end

  defp with_catalog(_payload, ctx), do: ctx

  @doc false
  def session_context(ctx, source_message_ids) do
    case SalixAgent.InternalSessionStore.read(ctx.agent_id, ctx.session_id) do
      {:ok, session} ->
        base = SalixAgent.RoundConfig.round_session_context(session)

        if source_message_ids == [] do
          base
        else
          origins =
            SalixAgent.InternalSession.current_turn_trusted_origins(session, source_message_ids)

          # Like a round's context: ids and their origins only. The IM
          # discovery seam picks the current origin and its source id itself
          # (Task-delegated grants check that pairing).
          base
          |> Map.put(:source_message_ids, source_message_ids)
          |> Map.put(:trusted_origins, origins)
        end

      _ ->
        %{session_id: ctx.session_id}
    end
  rescue
    _ -> %{session_id: ctx.session_id}
  catch
    :exit, _ -> %{session_id: ctx.session_id}
  end

  defp raw_entries(ctx) do
    case SystemsRuntime.get_env(:comma_web, :station_mcp_tools_fn) do
      specs_fn when is_function(specs_fn, 1) -> specs_fn.(ctx)
      specs_fn when is_function(specs_fn, 0) -> specs_fn.()
      _ -> disclosure_entries(ctx)
    end
    |> List.wrap()
  end

  defp disclosure_entries(ctx) do
    case SalixAgent.AgentActor.runtime_session_config(
           ctx.agent_id,
           %{session_context: Map.get(ctx, :session_context) || %{session_id: ctx.session_id}},
           timeout: 10_000
         ) do
      {:ok, %{tool_disclosure: %{"tools" => tools}}} when is_list(tools) ->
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
    policy(name) == :ok and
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
    chosen = MapSet.new(priority, & &1["name"])

    listed =
      Enum.filter(catalog, fn entry ->
        not MapSet.member?(chosen, entry["name"]) and
          entry["prompt_visibility"] in [nil, "manual", "summary"]
      end)

    Enum.take(priority ++ listed, @max_core_tools)
  end

  defp mcp_tool(entry) do
    %{
      "name" => to_mcp_name(entry["name"]),
      "description" => description(entry),
      "inputSchema" => schema(entry)
    }
  end

  defp description(entry),
    do: entry["description"] || entry["manual"] || entry["summary"] || ""

  defp schema(entry) do
    case entry["input_schema"] || entry["inputSchema"] do
      %{} = schema -> schema
      _ -> %{"type" => "object", "properties" => %{}}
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
          "The full description and exact JSON input schema of allowed CFT tools, by canonical name (for example im_api.slack.reply_message).",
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
              "Read a file of your CFT workspace or an inbound attachment (its attachments[].vfs_path). Text comes back as text, anything else as base64, with mime and size.",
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
              "Write a text or base64 file into your CFT workspace. Returns its path and file_ref, which im_api.* file sends and ui.create take.",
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
            "summary" => entry["summary"] || first_line(description(entry))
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
         "file_ref" => %{"path" => path}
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
             source_message_ids: ids
           ) do
      {:ok,
       %{
         "path" => path,
         "size" => byte_size(content),
         "mime" => MIME.from_path(path),
         "file_ref" => %{"path" => path}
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
  Whether a station may run `canonical_name` through this gateway: `:ok`, or
  `{:error, :cmft_source_binding_required}` for a tool that acts for the
  sender of the message a turn answers (`task_request.targets`,
  `task_request.send`).
  """
  @spec policy(term()) :: :ok | {:error, :cmft_source_binding_required}
  def policy(name) when is_binary(name) do
    canonical = String.replace(name, "__", ".")

    if MapSet.member?(@source_bound_tools, canonical),
      do: {:error, :cmft_source_binding_required},
      else: :ok
  end

  def policy(_name), do: :ok

  defp invoke_tool(ctx, canonical_name, arguments, source_message_ids) do
    case policy(canonical_name) do
      :ok ->
        exec_opts =
          if source_message_ids == [],
            do: [],
            else: [source_message_ids: source_message_ids]

        execute_tool(ctx, canonical_name, arguments, exec_opts)

      {:error, _reason} = refused ->
        refused
    end
  end

  defp execute_tool(ctx, canonical_name, arguments, exec_opts) do
    executor =
      SystemsRuntime.get_env(
        :comma_web,
        :station_mcp_executor,
        &SalixAgent.InternalAgentRuntime.execute_session_tool/5
      )

    cond do
      is_function(executor, 5) ->
        executor.(ctx.agent_id, ctx.session_id, canonical_name, arguments, exec_opts)

      is_function(executor, 4) ->
        executor.(ctx.agent_id, ctx.session_id, canonical_name, arguments)

      true ->
        {:error, :tool_execution_failed}
    end
  rescue
    _ -> {:error, :tool_execution_failed}
  catch
    :exit, _ -> {:error, :tool_execution_failed}
  end

  # Every distinct source message id of the call from transport `_meta` only:
  # Pion forwards all ids of the delivered batch in `_meta.source_message_ids`;
  # older stations name one in `_meta.source_message_id` or
  # `_meta.metadata.source_message_id`. Model-supplied tool arguments are never
  # trusted for provenance; trusted origin is always derived server-side.
  defp extract_source_message_ids(params) do
    meta = if is_map(params["_meta"]), do: params["_meta"], else: %{}
    nested_meta = if is_map(meta["metadata"]), do: meta["metadata"], else: %{}

    candidates =
      List.wrap(meta["source_message_ids"]) ++
        [
          meta["source_message_id"],
          nested_meta["source_message_id"]
        ]

    merge_source_ids([], candidates)
  end

  defp merge_source_ids(ids, more) do
    (ids ++ List.wrap(more))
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
    |> Enum.take(@max_source_ids)
  end

  defp format_tool_result({:ok, %{"is_error" => true} = payload}) do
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
