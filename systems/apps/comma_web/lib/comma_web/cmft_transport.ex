defmodule CommaWeb.CmftTransport do
  @moduledoc """
  One dispatch path for CMFT v2 work, whatever runs it:

    * an L4ES managed station (`/v1/station`): a `channel_inbound` frame on its
      presence socket (`CommaWeb.StationSocket`), answered by
      `channel_inbound_ack`; its MCP calls sign with the station key;
    * a bound existing Monoid workspace (`/v1/connect`, `device_kind:
      "stillfail"`, `capabilities.cmft_v2 == 1`): a `cmft.dispatch` request on
      its connector run (`SalixEnv.Connector`), answered `{ok, chat_key}`; its
      MCP calls carry a scoped bearer token (`CommaWeb.CmftMcpToken`) minted
      for this agent and session.

  `targets/3` lists where a dispatch may go now, in order: the thread's last
  target first while it stays eligible (session affinity), then the bound
  workspace, then the Project's eligible stations. A target that is offline
  or times out is skipped for the next one of the same Swarm.
  """

  require SystemsRuntime.Proc

  alias Comma.Ports.CmftControl
  alias CommaWeb.{CmftMcpToken, StationPresence}
  alias SalixStore.Stations.Events

  @default_send_timeout_ms 1_000
  @default_ack_timeout_ms 2_500
  @default_workspace_timeout_ms 5_000

  @typedoc """
  A dispatch target. A workspace target from `targets/3` also carries the
  `run_id` of the connector run its readiness check just read, so a
  `dispatch/4` in the same call path sends there without reading the device
  again. It is never kept across calls: a stale run fails that one dispatch
  as transient, like a disconnect.
  """
  @type target ::
          %{kind: :station, id: String.t()}
          | %{
              required(:kind) => :workspace,
              required(:id) => String.t(),
              optional(:run_id) => String.t()
            }

  @doc "Eligible targets of a Project for `thread_key`, affinity first."
  @spec targets(map(), String.t() | nil, keyword()) :: [target()]
  def targets(project_ctx, thread_key, opts \\ []) do
    workspace =
      case workspace_target(project_ctx, opts) do
        nil -> []
        target -> [target]
      end

    stations =
      case station_ids(project_ctx, opts) do
        ids when is_list(ids) -> Enum.map(ids, &%{kind: :station, id: &1})
        _ -> []
      end

    all = Enum.uniq(workspace ++ stations)

    case affinity(thread_key, project_ctx) do
      id when is_binary(id) ->
        {preferred, rest} = Enum.split_with(all, &(&1.id == id))
        preferred ++ rest

      _ ->
        all
    end
  end

  defp station_ids(project_ctx, opts) do
    group_id = project_ctx[:salix_group_id] || project_ctx[:group_id]

    online =
      case Keyword.fetch(opts, :online_station_ids) do
        {:ok, ids} -> ids
        :error -> group_id |> StationPresence.online() |> MapSet.to_list()
      end

    CmftControl.eligible_station_ids(project_ctx.project_id,
      online_station_ids: online,
      require_quota: Keyword.get(opts, :require_quota, false)
    )
  end

  @doc """
  The bound workspace as a target, when it is connected and said `cmft_v2`,
  with the `run_id` of its connector run.
  """
  def workspace_target(project_ctx, opts \\ []) do
    device_id = project_ctx[:cmft_workspace_device_id]

    with true <- is_binary(device_id) and device_id != "",
         {:ok, run_id} <- workspace_run(project_ctx, device_id, opts) do
      %{kind: :workspace, id: device_id, run_id: run_id}
    else
      _ -> nil
    end
  end

  defp workspace_run(project_ctx, device_id, opts) do
    tenant = project_ctx[:salix_tenant_id] || project_ctx[:tenant_id]
    group = project_ctx[:salix_group_id] || project_ctx[:group_id]

    device =
      case Keyword.fetch(opts, :workspace_devices) do
        {:ok, devices} when is_map(devices) ->
          {:ok, Map.get(devices, device_id)}

        _ ->
          registry().get_device(tenant, group, device_id)
      end

    case device do
      {:ok,
       %{"status" => "connected", "connector_run_id" => run_id, "meta" => %{} = meta} = record}
      when is_binary(run_id) and run_id != "" ->
        if cmft_v2_workspace?(meta) and record["group_id"] in [nil, group],
          do: {:ok, run_id},
          else: {:error, :workspace_not_cmft_v2}

      _ ->
        {:error, :workspace_offline}
    end
  rescue
    _ -> {:error, :workspace_offline}
  end

  # The one readiness rule, shared with `BridgeForTeams.Cmft.workspace_status/3`
  # and `SalixEnv.StillfailDevices.cmft_v2_by_device/1`: a still.fail station
  # that runs CMFT v2 with per-chat MCP.
  @doc false
  def cmft_v2_workspace?(meta) when is_map(meta) do
    caps = meta["capabilities"] || %{}

    meta["device_kind"] == "stillfail" and caps["cmft_v2"] == 1 and
      caps["session_scoped_mcp"] == 1
  end

  def cmft_v2_workspace?(_meta), do: false

  defp affinity(thread_key, project_ctx) when is_binary(thread_key) do
    case CmftControl.thread_affinity(thread_key, project_ctx.project_id) do
      {:ok, id} -> id
      _ -> nil
    end
  end

  defp affinity(_thread_key, _project_ctx), do: nil

  @doc """
  The `session_mcp` a frame carries for `target`: the CFT MCP server, with the
  station key (station) or a fresh scoped bearer token (workspace). The token
  signs `source_message_ids`, the ids of the input the frame carries, and
  `claims`: `%{srq_id: id, thread_key: "cft_req:" <> id}` for a Swarm Task
  Request's own thread, or the input's `origin` (its trusted origin) and the
  Session's `platform` (`CommaWeb.CmftMcpToken`).
  """
  @spec session_mcp(target(), map(), map(), [String.t()], map()) ::
          {:ok, map()} | {:error, term()}
  def session_mcp(target, project_ctx, identity, source_message_ids \\ [], request \\ %{})

  def session_mcp(
        %{kind: :station, id: station_id},
        project_ctx,
        identity,
        source_message_ids,
        request
      ) do
    with {:ok, token} <-
           session_token(project_ctx, identity, source_message_ids, request,
             station_id: station_id
           ) do
      {:ok,
       %{
         "cft" => %{
           "type" => "http",
           "url" => mcp_url(:station),
           "auth" => "station_ed25519",
           "authScope" => "comma-station-mcp-v1",
           "headers" => %{"x-cmft-session-token" => token},
           "enabled" => true,
           "managed" => true
         }
       }}
    end
  end

  def session_mcp(
        %{kind: :workspace, id: device_id},
        project_ctx,
        identity,
        source_message_ids,
        request
      ) do
    with {:ok, token} <-
           session_token(project_ctx, identity, source_message_ids, request, device_id: device_id) do
      {:ok,
       %{
         "cft" => %{
           "type" => "http",
           "url" => mcp_url(:workspace),
           "auth" => "bearer",
           "headers" => %{"Authorization" => "Bearer " <> token},
           "enabled" => true,
           "managed" => true
         }
       }}
    end
  end

  defp session_token(project_ctx, identity, source_message_ids, request, [
         {target_key, target_id}
       ]) do
    claims =
      Map.put(
        %{
          srq_id: request[:srq_id],
          thread_key: request[:thread_key],
          tenant_id: project_ctx[:salix_tenant_id] || project_ctx[:tenant_id],
          group_id: project_ctx[:salix_group_id] || project_ctx[:group_id],
          project_id: project_ctx.project_id,
          agent_id: identity.agent_id,
          cft_session_id: identity.cft_session_id,
          role: identity.role,
          source_message_ids: source_message_ids,
          origin: request[:origin],
          platform: request[:platform]
        },
        target_key,
        target_id
      )

    with {:ok, token, _exp} <- CmftMcpToken.sign(claims), do: {:ok, token}
  end

  # Each machine reaches the MCP endpoint at the origin it already trusts: a
  # managed station the origin it enrolled with; a Monoid workspace the server
  # of its `comma <server> <token>` line, which its station only calls on its
  # own origin.
  @doc false
  def mcp_url(:station),
    do: mcp_url_at(Comma.Stations.Config.origin() || safe_connector_server_url())

  def mcp_url(:workspace),
    do: mcp_url_at(safe_connector_server_url() || Comma.Stations.Config.origin())

  defp mcp_url_at(origin), do: http_origin(origin) <> "/v1/comma/stations/mcp"

  # `scheme://host[:port]` of a server URL, a WebSocket scheme mapped to its
  # HTTP one, as still.fail does with the server of a `comma` line.
  @doc false
  def http_origin(url) when is_binary(url) and url != "" do
    case URI.parse(String.trim(url)) do
      %URI{scheme: scheme, host: host, port: port} when is_binary(host) and host != "" ->
        scheme =
          case scheme do
            "wss" -> "https"
            "ws" -> "http"
            other -> other || "https"
          end

        default_port? = (scheme == "https" and port == 443) or (scheme == "http" and port == 80)
        scheme <> "://" <> host <> if(is_nil(port) or default_port?, do: "", else: ":#{port}")

      _ ->
        String.trim_trailing(url, "/")
    end
  end

  def http_origin(_url), do: ""

  defp safe_connector_server_url do
    SalixEnv.Ports.PublicURL.connector_server_url()
  rescue
    _ -> nil
  end

  @doc """
  Sends `frame` to `target` and waits for its acknowledgement. Returns
  `{:ok, ack}`, `{:error, {:cmft_inbound_rejected, reason}}` (the target
  refused it) or a transient `{:error, :timeout | :station_disconnected |
  :no_online_cmft_station | :workspace_offline}`.
  """
  @spec dispatch(target(), map(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def dispatch(target, frame, project_ctx, opts \\ [])

  def dispatch(%{kind: :station, id: station_id}, %{"id" => _} = frame, _project_ctx, opts) do
    send_timeout = Keyword.get(opts, :send_timeout_ms, @default_send_timeout_ms)
    ack_timeout = Keyword.get(opts, :ack_timeout_ms, @default_ack_timeout_ms)
    ref = SystemsRuntime.Proc.make_ref()

    Events.tool_request(
      station_id,
      {:comma_station_channel_inbound, ref, SystemsRuntime.Proc.self(), frame}
    )

    SystemsRuntime.Proc.receive do
      {:comma_station_channel_inbound_sent, ^ref} ->
        SystemsRuntime.Proc.receive do
          {:comma_station_channel_inbound_ack, ^ref, %{"ok" => true} = ack} ->
            {:ok, ack}

          {:comma_station_channel_inbound_ack, ^ref, ack} ->
            err = if is_map(ack), do: ack["error"] || "rejected", else: "rejected"
            {:error, {:cmft_inbound_rejected, err}}

          {:comma_station_channel_inbound_lost, ^ref} ->
            {:error, :station_disconnected}
        after
          ack_timeout ->
            {:error, :timeout}
        end

      {:comma_station_channel_inbound_lost, ^ref} ->
        {:error, :station_disconnected}
    after
      send_timeout ->
        {:error, :no_online_cmft_station}
    end
  end

  def dispatch(
        %{kind: :workspace, id: device_id} = target,
        %{"id" => _} = frame,
        project_ctx,
        opts
      ) do
    timeout = Keyword.get(opts, :workspace_timeout_ms, @default_workspace_timeout_ms)

    with {:ok, run_id} <- target_run(target, project_ctx, device_id, opts) do
      params = Map.delete(frame, "type")

      case connector().request(run_id, "cmft.dispatch", params, timeout: timeout) do
        {:ok, %{"ok" => true} = result} ->
          {:ok, result}

        {:ok, %{"ok" => false} = result} ->
          {:error, {:cmft_inbound_rejected, result["error"] || "rejected"}}

        {:ok, _other} ->
          {:error, {:cmft_inbound_rejected, "invalid_response"}}

        {:error, :timeout} ->
          {:error, :timeout}

        {:error, :disconnected} ->
          {:error, :station_disconnected}

        {:error, _reason} ->
          {:error, :station_disconnected}
      end
    end
  rescue
    _ -> {:error, :station_disconnected}
  catch
    :exit, _ -> {:error, :station_disconnected}
  end

  # The run `targets/3` read for this target; a target built without one
  # reads the device now.
  defp target_run(%{run_id: run_id}, _project_ctx, _device_id, _opts)
       when is_binary(run_id) and run_id != "",
       do: {:ok, run_id}

  defp target_run(_target, project_ctx, device_id, opts),
    do: workspace_run(project_ctx, device_id, opts)

  @doc "Whether a dispatch failure is transient (retry later, maybe elsewhere)."
  def transient?({:error, reason}), do: transient?(reason)

  def transient?(reason)
      when reason in [
             :timeout,
             :station_disconnected,
             :no_online_cmft_station,
             :workspace_offline,
             :workspace_not_cmft_v2
           ],
      do: true

  def transient?(_reason), do: false

  defp connector, do: SystemsRuntime.get_env(:comma_web, :cmft_connector, SalixEnv.Connector.Live)
  defp registry, do: SystemsRuntime.get_env(:comma_web, :cmft_device_registry, SalixEnv.Registry)
end
