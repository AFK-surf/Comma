defmodule CommaWeb.CmftRuntimeEvents do
  @moduledoc """
  What a CMFT machine reports about its turns, from either transport:

    * `/v1/station` frames `cmft_turn_usage` and `cmft_draft` (`CommaWeb.StationSocket`);
    * `/v1/connect` requests or notifications `cmft.usage` and `cmft.draft`
      (`SalixWeb.ConnectorSocket`, through `:salix_web, :cmft_runtime_events`).

  Usage: the raw counts of one turn are stored once per turn id
  (`BridgeForTeams.Cmft.record_turn_usage/3`, which CFT's own Token ROI rules
  read) and archived at the external-runtime seam
  (`SalixAgent.AgentActor.record_external_usage/3`).

  Draft: `working` shows the agent composing in its Session's activity
  surface, `idle` clears it. A draft is a hint: one that cannot be applied is
  dropped.

  A Swarm Task Request's own thread (`cft_req:<srq_id>`,
  `CommaWeb.CmftSwarmRequests`): a `working` draft from its mapped machine
  makes the request `running`; its usage is stored and archived but settles
  none of the Router Session's inputs.

  A report counts only for the reporter's own Project and that Project's
  agents: a station for the Project its sandbox belongs to, a workspace device
  for the Project it is bound to.
  """

  alias Comma.Ports.CmftControl
  alias CommaWeb.CmftSwarmRequests

  @type source ::
          {:station, String.t()}
          | {:workspace, %{tenant_id: String.t(), group_id: String.t(), device_id: String.t()}}

  @doc "Stores and archives one turn's usage counts."
  @spec usage(source(), map()) :: :ok | {:error, term()}
  def usage(source, payload) when is_map(payload) do
    with {:ok, ctx, reporter} <- authorize(source, payload),
         {:ok, identity} <- agent_identity(ctx, payload),
         :ok <- role_runs_here(source, ctx, identity),
         payload =
           Map.merge(payload, %{
             "role" => identity.role,
             "agent_id" => identity.agent_id,
             "cft_session_id" => identity.session_id
           }),
         {:ok, stored} <- CmftControl.record_turn_usage(ctx.project_id, reporter, payload) do
      # A finished turn acknowledges the input it took: what arrived before
      # it started.
      started_at_ms = turn_started_at_ms(payload)

      # A Swarm Task Request's own thread took none of the Router Session's
      # inputs: its turn acknowledges nothing there.
      _ =
        stored == :inserted and is_binary(identity.session_id) and is_integer(started_at_ms) and
          not CmftSwarmRequests.request_thread?(payload["thread_key"]) and
          safe(fn ->
            SalixAgent.AgentActor.settle_external_turn(
              identity.agent_id,
              identity.session_id,
              started_at_ms,
              timeout: 5_000
            )
          end)

      # A re-sent report is stored once and archived once.
      _ =
        stored == :inserted and
          safe(fn ->
            SalixAgent.AgentActor.record_external_usage(
              identity.agent_id,
              identity.session_id,
              Map.take(payload, ~w(id thread_key chat_key runtime model input_tokens output_tokens
                 cache_read_tokens cache_write_tokens duration_ms tool_calls at_ms))
            )
          end)

      :ok
    end
  end

  def usage(_source, _payload), do: {:error, :invalid_usage}

  defp turn_started_at_ms(%{"at_ms" => at, "duration_ms" => duration})
       when is_integer(at) and is_integer(duration) and duration >= 0,
       do: at - duration

  defp turn_started_at_ms(_payload), do: nil

  @doc "Applies one draft state; never fails the reporter."
  @spec draft(source(), map()) :: :ok
  def draft(source, payload) when is_map(payload) do
    if CmftSwarmRequests.request_thread?(payload["thread_key"]),
      do: request_draft(source, payload),
      else: session_draft(source, payload)
  end

  def draft(_source, _payload), do: :ok

  # A Swarm Task Request's own thread: `working` from its mapped machine
  # starts the request. It shows nothing in the Router Session, whose draft
  # surface belongs to the people of its current turn.
  defp request_draft(source, %{"thread_key" => key} = payload) do
    with "working" <- payload["status"],
         {:ok, ctx, _reporter} <- authorize(source, payload) do
      _ = safe(fn -> CmftSwarmRequests.started(key, ctx.project_id, machine_id(source)) end)
    end

    :ok
  end

  defp session_draft(source, payload) do
    with {:ok, ctx, _reporter} <- authorize(source, payload),
         {:ok, identity} <- agent_identity(ctx, payload),
         :ok <- role_runs_here(source, ctx, identity),
         session_id when is_binary(session_id) <- identity.session_id,
         status when status in ["working", "idle"] <- payload["status"] do
      preview = if is_binary(payload["preview"]), do: String.slice(payload["preview"], 0, 500)

      _ =
        safe(fn ->
          SalixAgent.AgentActor.external_activity(
            identity.agent_id,
            session_id,
            status,
            preview,
            timeout: 5_000
          )
        end)
    end

    :ok
  end

  defp machine_id({:station, station_id}), do: station_id
  defp machine_id({:workspace, %{device_id: device_id}}), do: device_id

  defp authorize({:station, station_id}, payload) when is_binary(station_id) do
    with {:ok, ctx} <- CmftControl.station_mcp_context(station_id),
         true <- payload_project?(payload, ctx) || {:error, :cross_project_report} do
      {:ok, ctx, "station:" <> station_id}
    end
  end

  defp authorize({:workspace, %{device_id: device_id} = scope}, payload)
       when is_binary(device_id) do
    with project_id when is_binary(project_id) and project_id != "" <-
           payload["project_id"] || {:error, :missing_project_id},
         {:ok, ctx} <- CmftControl.project_mcp_context(project_id, device_id),
         true <-
           (ctx.group_id == scope.group_id and ctx.tenant_id == scope.tenant_id) ||
             {:error, :cross_project_report} do
      {:ok, ctx, "workspace:" <> device_id}
    end
  end

  defp authorize(_source, _payload), do: {:error, :unauthorized}

  # In `workers_only` the Router runs in the cloud: no CMFT machine reports a
  # Router turn.
  defp role_runs_here(_source, %{cmft_workspace_mode: "workers_only"}, %{role: "router"}),
    do: {:error, :router_not_on_cmft}

  defp role_runs_here(_source, _ctx, _identity), do: :ok

  defp payload_project?(payload, ctx),
    do: payload["project_id"] in [nil, "", ctx.project_id]

  # The agent and Session a report is of: the Project's Router or one of its
  # group's Workers; the Session from `cft_session_id`, else from the thread
  # key (`cmft:router:<project>` is the Router's own Session).
  defp agent_identity(ctx, payload) do
    agent_id = payload["agent_id"]
    session_id = present(payload["cft_session_id"]) || session_from_thread(payload["thread_key"])

    cond do
      is_binary(ctx.router_agent_id) and agent_id in [nil, "", ctx.router_agent_id] ->
        {:ok,
         %{
           agent_id: ctx.router_agent_id,
           role: "router",
           session_id: session_id || router_session(ctx.router_agent_id)
         }}

      is_binary(agent_id) ->
        case SalixAgent.AgentControl.get_record(agent_id) do
          {:ok, %{"role" => "worker"} = record} ->
            if record["group_id"] == ctx.group_id and record["tenant_id"] == ctx.tenant_id,
              do: {:ok, %{agent_id: agent_id, role: "worker", session_id: session_id}},
              else: {:error, :cross_project_report}

          _ ->
            {:error, :unknown_agent}
        end

      true ->
        {:error, :unknown_agent}
    end
  rescue
    _ -> {:error, :unknown_agent}
  end

  defp session_from_thread("cmft:worker:" <> rest) do
    case String.split(rest, ":") do
      [_project, _agent, session | _] when session != "" -> session
      _ -> nil
    end
  end

  defp session_from_thread(_), do: nil

  defp router_session(router_agent_id) do
    with {:ok, agent} <- SalixAgent.AgentControl.get_record(router_agent_id),
         {:ok, sid} <- SalixStore.RuntimeIds.persisted_router_session_id(agent) do
      sid
    else
      _ -> nil
    end
  rescue
    _ -> nil
  end

  defp present(v) when is_binary(v) and v != "", do: v
  defp present(_), do: nil

  defp safe(fun) do
    fun.()
  rescue
    _ -> :error
  catch
    :exit, _ -> :error
  end
end
