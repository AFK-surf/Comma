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
  surface, or, with `step`, the tool it runs now on its own machine; `idle`
  clears it. A draft is a hint: one that cannot be applied is dropped.

  An idle `cmft_draft` can include `source_message_ids`, the source IDs the
  station confirms it delivered to this turn. The field is optional.
  An idle draft also triggers redelivery of unsettled inputs at turn end.
  If the draft is lost, the next idle report triggers the check.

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

  require Logger

  @max_unsettled_redeliveries_per_idle 8

  @type source ::
          {:station, String.t()}
          | {:station, String.t(), integer() | nil}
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
          case SalixAgent.AgentActor.external_activity(
                 identity.agent_id,
                 session_id,
                 status,
                 preview,
                 timeout: 5_000,
                 source: draft_source(ctx, identity, session_id, status, preview, payload),
                 source_message_ids: idle_sources(status, payload),
                 step: draft_step(status, payload["step"])
               ) do
            {:ok, %{"status" => "idle", "unsettled" => [_ | _] = unsettled}} ->
              start_redelivery(unsettled)

            other ->
              other
          end
        end)
    end

    :ok
  end

  defp idle_sources("idle", %{"source_message_ids" => ids}) when is_list(ids) do
    {confirmed, _truncated?} = CommaWeb.StationMcp.normalize_source_ids(ids)
    confirmed
  end

  defp idle_sources(_, _), do: []

  defp start_redelivery(unsettled) do
    case safe(fn ->
           SystemsRuntime.TaskSupervisor.start_child(CommaWeb.LinearAgent.TaskSupervisor, fn ->
             redeliver_unsettled(unsettled)
           end)
         end) do
      {:ok, _pid} -> :ok
      _ -> Logger.warning("CMFT could not start unsettled input redelivery")
    end
  end

  defp redeliver_unsettled(unsettled) when is_list(unsettled) do
    {to_send, dropped} = Enum.split(unsettled, @max_unsettled_redeliveries_per_idle)

    if dropped != [] do
      Salix.Telemetry.emit_operation(
        "comma_web",
        "cmft_unsettled_redelivery_dropped",
        "bft",
        "dropped",
        0
      )

      Logger.warning("cmft unsettled redelivery cap reached; dropped excess entries",
        dropped_count: length(dropped)
      )
    end

    # The system redelivers the same message to its original recipient without exposing it to an operator.
    client = BridgeForTeams.Salix.Client.impl()

    Enum.each(to_send, fn item ->
      redeliver_one(client, item)
    end)

    :ok
  end

  defp redeliver_one(
         client,
         %{
           "source_message_id" => source_id,
           "group_id" => group_id,
           "conversation_id" => conversation_id,
           "message_id" => message_id,
           "participant_id" => participant_id
         }
       )
       when is_binary(source_id) and source_id != "" and is_binary(group_id) and group_id != "" and
              is_binary(conversation_id) and conversation_id != "" and is_binary(message_id) and
              message_id != "" and is_binary(participant_id) and participant_id != "" do
    started = SystemsClock.monotonic_time()
    request_id = "external-turn-unsettled:" <> source_id

    result =
      safe(fn ->
        client.redeliver_group_conversation_agent_message(
          group_id,
          conversation_id,
          %{
            "participant_id" => participant_id,
            "message_id" => message_id,
            "request_id" => request_id
          }
        )
      end)

    outcome =
      case result do
        {:ok, _} -> "ok"
        _ -> "error"
      end

    Salix.Telemetry.emit_operation(
      "comma_web",
      "cmft_unsettled_redelivery",
      "bft",
      outcome,
      SystemsClock.monotonic_time() - started
    )

    if outcome == "error" do
      Logger.warning("cmft unsettled redelivery failed")
    end

    :ok
  end

  defp redeliver_one(_client, _item), do: :ok

  # The tool a `working` draft says the machine runs now on its own machine
  # (`step`: its runtime's tool `name` and call `id`). A tool the machine
  # calls through Comma's MCP gateway is shown from the gateway's own call
  # (`SalixAgent.ExternalToolCall`), never from this report.
  defp draft_step("working", %{"name" => name} = step) when is_binary(name) do
    case SalixAgent.ActivityEvent.external_tool_name(String.slice(name, 0, 128)) do
      nil ->
        nil

      tool ->
        %{
          id: if(is_binary(step["id"]), do: String.slice(step["id"], 0, 128)),
          name: tool,
          args: %{}
        }
    end
  end

  defp draft_step(_status, _step), do: nil

  # The input a draft answers: the latest one a target took on the Session's
  # own thread (`CommaWeb.ChannelBridge.thread_key/4`), never a thread the
  # report names. A report shows no draft text for an input of another
  # Conversation; a Router's thread spans its Conversations, so its report
  # must name the Conversation.
  defp draft_source(ctx, identity, session_id, "working", preview, payload)
       when is_binary(preview) and preview != "" do
    thread_key =
      CommaWeb.ChannelBridge.thread_key(
        ctx.project_id,
        identity.role,
        identity.agent_id,
        session_id
      )

    with {:ok, {_source_id, %{} = origin} = source} <-
           CmftControl.channel_thread_source(thread_key, ctx.project_id),
         true <- same_conversation?(identity.role, payload["conversation_id"], origin) do
      source
    else
      _ -> nil
    end
  end

  defp draft_source(_ctx, _identity, _session_id, _status, _preview, _payload), do: nil

  defp same_conversation?(_role, conversation_id, origin)
       when is_binary(conversation_id) and conversation_id != "",
       do: origin["conversation_id"] == conversation_id

  defp same_conversation?("router", _conversation_id, _origin), do: false
  defp same_conversation?(_role, _conversation_id, _origin), do: true

  defp machine_id({:station, station_id}), do: station_id
  defp machine_id({:station, station_id, _enrolled_at_us}), do: station_id
  defp machine_id({:workspace, %{device_id: device_id}}), do: device_id

  defp authorize({:station, station_id}, payload) when is_binary(station_id) do
    authorize({:station, station_id, nil}, payload)
  end

  defp authorize({:station, station_id, expected_enrolled_at_us}, payload)
       when is_binary(station_id) do
    with {:ok, ctx} <- CmftControl.station_mcp_context(station_id, expected_enrolled_at_us),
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
