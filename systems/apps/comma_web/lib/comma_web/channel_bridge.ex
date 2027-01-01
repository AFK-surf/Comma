defmodule CommaWeb.ChannelBridge do
  @moduledoc """
  CMFT v2 bridge between real CFT (`BridgeForTeams.Schema.Project` Swarm)
  agents and the Swarm's CMFT targets (`CommaWeb.CmftTransport`: an L4ES
  managed station over `/v1/station`, or a bound Monoid workspace over
  `/v1/connect`). Contract: `cmft_v2_spec` (dispatch payload, thread keys,
  `outbound_mode`, `session_mcp`).

  Inbound path (`maybe_dispatch_staged_delivery/3`):
  - Called from `SalixAgent.AgentActor.SessionDelivery.stage/3` after
    `EventArchive.Emit.delivery/2` for Router and Worker deliveries of every
    business kind (user and attachment-only messages, cron, heartbeat,
    proactive, meeting, Task callbacks, system notices).
  - The Project's Router runs as one continuous Swarm brain
    (`cmft:router:<project_id>`); each Worker Session without a station binding
    runs isolated (`cmft:worker:<project_id>:<agent_id>:<session_id>`), except
    `triage_investigation` Worker deliveries which stay in Salix's lightweight
    cloud runtime (`:passthrough`) so ambient channel triage never launches
    external station/sandbox sessions. With a bound workspace in `workers_only`
    mode the Router stays in the cloud.
  - Each frame carries `outbound_mode: "mcp_only"`, the agent's
    `CommaWeb.CmftContextBundle` and a `session_mcp` scoped to that agent and
    session. The station answers only through CFT MCP `im_api.*` tools.
  - A target that is offline or times out hands the frame to the next eligible
    one; with none left the frame waits in `CommaWeb.CmftDispatchWorker`.

  Outbound path (legacy v1 `channel_outbound`, kept for older stations):
  - Strictly authorizes `(station_id, thread_key)` via `CmftControl` (same
    project + active Roster `group_id` + `"cmft"` mode), then delivers the reply
    to the thread's verified external provider target via
    `SalixIM.Provider.call_api/4`, records it as the Router's message via
    `SalixIM.ConversationServer.append_group_conversation_agent_message/4`, and
    emits `SalixAgent.EventArchive.Emit.egress/3`.
  """

  alias Comma.Ports.CmftControl
  alias CommaWeb.{CmftContextBundle, CmftDispatchWorker, CmftTransport}

  @external_providers ~w(slack feishu lark qq telegram)
  @max_thread_key_bytes 200
  # An inbound delivery forwards inside the caller's delivery deadline
  # (`SalixAgent.deliver/3`, 5 s), which also covers committing the input
  # after the ack. Choosing the targets and dispatching to them get this
  # budget: when it ends, the frame is queued (`CmftDispatchWorker`) and the
  # delivery commits, instead of that deadline killing the delivery after a
  # target took the frame.
  @inbound_dispatch_budget_ms 3_500

  # ── Inbound: Unified SessionDelivery Stage -> CMFT target ─────────────

  @doc """
  Called by `SalixAgent.AgentActor.SessionDelivery.stage/3` for every
  delivery a Router or Worker is offered (lifecycle control frames, `no_wake`
  and already handled deliveries excluded there). Returns `:passthrough` when
  the agent runs in the cloud, `{:cmft_forward, fun}` when it runs on the
  Swarm's CMFT target, or an error the caller retries.
  """
  def maybe_dispatch_staged_delivery(agent_id, entry, opts \\ [])
      when is_binary(agent_id) and is_map(entry) do
    payload = Map.get(entry, :payload) || %{}
    source_id = Map.get(entry, :source_message_id) || Map.get(entry, "source_message_id")
    group_id = safe_group_id_from_agent(agent_id)

    cond do
      not is_binary(group_id) or group_id == "" ->
        :passthrough

      not eligible_inbound_payload?(payload) ->
        :passthrough

      true ->
        case CmftControl.resolve_cmft_project(group_id) do
          {:ok, :cloud} ->
            :passthrough

          {:error, reason} ->
            {:error, reason}

          {:ok, {:cmft, project_ctx}} ->
            case cmft_identity(agent_id, project_ctx, payload) do
              {:ok, identity} ->
                prepare_cmft_forward(
                  project_ctx,
                  group_id,
                  identity,
                  entry,
                  payload,
                  source_id,
                  opts
                )

              :passthrough ->
                :passthrough

              {:error, _reason} = error ->
                error
            end
        end
    end
  end

  @doc """
  Whether `agent_id` runs `session_id` on its Swarm's CMFT machine now
  (`current_identity/3`): `true`, `false`, or an error the caller retries.
  `SalixAgent.AgentActor.SessionDelivery` asks it for a Conversation message
  the Session is not the target of, whose frontier then moves without the
  Session's actor.
  """
  def runs_on_cmft?(agent_id, session_id) when is_binary(agent_id) and is_binary(session_id) do
    case safe_group_id_from_agent(agent_id) do
      group_id when is_binary(group_id) and group_id != "" ->
        case CmftControl.resolve_cmft_project(group_id) do
          {:ok, {:cmft, project_ctx}} ->
            case current_identity(agent_id, project_ctx, session_id) do
              {:ok, _identity} -> true
              :passthrough -> false
              {:error, _} = error -> error
            end

          {:ok, :cloud} ->
            false

          {:error, _} = error ->
            error
        end

      _ ->
        false
    end
  end

  @doc """
  Whether an agent of `role` in the group ran on its CMFT machine when this
  node last knew (`Comma.Ports.CmftControl.runs_on_cmft_cached?/2`, no
  database or RPC): `SalixAgent.deliver/3` builds no cloud round
  configuration ahead for it.
  """
  def runs_on_cmft_cached?(group_id, role), do: CmftControl.runs_on_cmft_cached?(group_id, role)

  @doc """
  Whether `group_id` has a bound Monoid workspace when this node last knew
  (`Comma.Ports.CmftControl.cmft_workspace_cached?/1`, ETS only, no database
  or RPC): `SalixAgent.RoundConfig` uses it to disclose bound-workspace
  placement to cloud Routers (e.g. in `workers_only` mode).
  """
  def cmft_workspace_cached?(group_id), do: CmftControl.cmft_workspace_cached?(group_id)

  @doc """
  Resolves the initial Task-card model label for a CMFT Worker. Checks
  `cmft_turn_usages` first for any runtime/model already reported by the
  Task's primary Worker Session, then falls back to
  `CommaWeb.CmftContextBundle.runtime_model/3`. Returns `{:ok, label}` (which
  may be `""` when a bound workspace picks its own default runtime/model or
  when a known CMFT group is temporarily unavailable) or `:passthrough` when
  the Worker runs outside CMFT.
  """
  @spec resolve_worker_model_label(map(), map()) :: {:ok, String.t()} | :passthrough
  def resolve_worker_model_label(conversation, agent)
      when is_map(conversation) and is_map(agent) do
    group_id = conversation["agent_group_id"]

    with true <- is_binary(group_id) and group_id != "",
         true <- agent["role"] == "worker",
         true <- agent["group_id"] == group_id,
         false <- SalixAgent.AgentControl.archived?(agent),
         false <- SalixAgent.StationBinding.bound?(agent) do
      case CmftControl.resolve_cmft_project(group_id) do
        {:ok, {:cmft, project_ctx}} ->
          reported =
            with conv_id when is_binary(conv_id) and conv_id != "" <-
                   conversation["conversation_id"],
                 session_id when is_binary(session_id) and session_id != "" <-
                   SalixIM.TaskCardProjection.primary_worker_session_id(conversation),
                 {:ok, label} <-
                   reported_worker_model_label(
                     project_ctx.project_id,
                     agent["agent_id"],
                     session_id
                   ) do
              label
            else
              _ -> nil
            end

          if is_binary(reported) and reported != "" do
            {:ok, reported}
          else
            target_kind =
              if is_binary(project_ctx[:cmft_workspace_device_id]) and
                   project_ctx[:cmft_workspace_device_id] != "",
                 do: :workspace,
                 else: :station

            {runtime, model, _effort} =
              CmftContextBundle.runtime_model(agent, project_ctx, target_kind)

            {:ok, SalixIM.AgentModelLabel.format_runtime_label(runtime, model)}
          end

        {:error, :cft_unavailable} ->
          {:ok, ""}

        _ ->
          :passthrough
      end
    else
      _ -> :passthrough
    end
  end

  def resolve_worker_model_label(_conversation, _agent), do: :passthrough

  @doc """
  Resolves the latest reported CMFT model label for a Task card's primary
  Worker Participant from `cmft_turn_usages`. Cloud/personal groups short-circuit
  on ETS via `CmftControl.resolve_cmft_project/1` with zero participant or DB
  queries. Returns `{:ok, label}` when a non-empty reported label exists, else
  `:passthrough` (preserving whatever label the card already has).
  """
  @spec resolve_reported_worker_model_label(String.t(), String.t(), String.t(), keyword()) ::
          {:ok, String.t()} | :passthrough | {:error, term()}
  def resolve_reported_worker_model_label(group_id, conversation_id, primary_pid, opts \\ [])

  def resolve_reported_worker_model_label(group_id, conversation_id, primary_pid, opts)
      when is_binary(group_id) and group_id != "" and is_binary(conversation_id) and
             conversation_id != "" and is_binary(primary_pid) and primary_pid != "" and
             is_list(opts) do
    participant_reader =
      Keyword.get(
        opts,
        :participant_reader,
        &SalixIM.Conversations.get_group_conversation_participant/3
      )

    case CmftControl.resolve_cmft_project(group_id) do
      {:ok, {:cmft, project_ctx}} ->
        with {:ok, participant} <-
               participant_reader.(group_id, conversation_id, primary_pid),
             agent_id when is_binary(agent_id) and agent_id != "" <- participant["agent_id"],
             session_id when is_binary(session_id) and session_id != "" <-
               get_in(participant, ["payload", "session_id"]) do
          reported_worker_model_label(project_ctx.project_id, agent_id, session_id)
        else
          {:error, :unavailable} -> {:error, :unavailable}
          _ -> :passthrough
        end

      {:error, reason} ->
        {:error, reason}

      _ ->
        :passthrough
    end
  end

  def resolve_reported_worker_model_label(_group_id, _conversation_id, _primary_pid, _opts),
    do: :passthrough

  @doc false
  @spec cmft_managed_group?(term()) :: boolean()
  def cmft_managed_group?(group_id) when is_binary(group_id) and group_id != "" do
    case CmftControl.resolve_cmft_project(group_id) do
      {:ok, {:cmft, _project_ctx}} -> true
      {:error, _reason} -> true
      _ -> false
    end
  end

  def cmft_managed_group?(_group_id), do: false

  defp reported_worker_model_label(project_id, agent_id, session_id) do
    case CmftControl.latest_worker_session_model(project_id, agent_id, session_id) do
      {:ok, {runtime, model}} ->
        case SalixIM.AgentModelLabel.format_runtime_label(runtime, model) do
          "" -> :passthrough
          label -> {:ok, label}
        end

      {:ok, nil} ->
        :passthrough

      {:error, reason} ->
        {:error, reason}

      _ ->
        :passthrough
    end
  end

  def maybe_dispatch_router_delivery(agent, source_id, payload, opts \\ [])
      when is_map(agent) and is_map(payload) do
    agent_id = agent["id"] || agent[:id] || agent["agent_id"] || agent[:agent_id]
    entry = %{source_message_id: source_id, payload: payload}

    if is_binary(agent_id) and agent_id != "" do
      maybe_dispatch_staged_delivery(agent_id, entry, opts)
    else
      :passthrough
    end
  end

  # Who runs this delivery on CMFT, and in which session:
  # - the Project's Router: one continuous Swarm brain `cmft:router:<project>`,
  #   unless a bound workspace runs Workers only (the Router stays cloud);
  # - a Worker of the Project's group without a station binding of its own:
  #   one isolated session per Worker Session
  #   `cmft:worker:<project>:<agent>:<session>`.
  defp cmft_identity(agent_id, ctx, payload) do
    session_id = payload[:session_id] || payload["session_id"]

    cond do
      not is_binary(session_id) or session_id == "" ->
        :passthrough

      is_binary(ctx.router_agent_id) and ctx.router_agent_id == agent_id ->
        if ctx[:cmft_workspace_mode] == "workers_only" do
          :passthrough
        else
          {:ok,
           %{
             agent_id: agent_id,
             role: "router",
             cft_session_id: session_id,
             name: "Router",
             thread_key: thread_key(ctx.project_id, "router", agent_id, session_id)
           }}
        end

      true ->
        worker_identity(agent_id, ctx, session_id)
    end
  end

  @doc """
  Whether `agent_id` still runs its `session_id` on the Swarm's CMFT machine
  now (Router not kept in the cloud by `workers_only`; Worker live, of the
  group, without its own station binding): `{:ok, identity}` or
  `:passthrough`. A queued dispatch checks it again before each retry. An
  agent record that cannot be read answers `{:error, :cmft_identity_unavailable}`
  so the delivery retries instead of running in the cloud.
  """
  def current_identity(agent_id, project_ctx, session_id),
    do: cmft_identity(agent_id, project_ctx, %{session_id: session_id})

  defp worker_identity(agent_id, ctx, session_id) do
    agent_control =
      SystemsRuntime.get_env(:comma_web, :cmft_agent_control, SalixAgent.AgentControl)

    case agent_control.get_record(agent_id) do
      {:ok, %{"role" => "worker"} = record} ->
        cond do
          record["group_id"] != ctx.salix_group_id ->
            :passthrough

          SalixAgent.AgentControl.archived?(record) ->
            :passthrough

          SalixAgent.StationBinding.bound?(record) ->
            :passthrough

          true ->
            {:ok,
             %{
               agent_id: agent_id,
               role: "worker",
               cft_session_id: session_id,
               name: record["name"] || agent_id,
               purpose: record["purpose"],
               inspector_policy: record["inspector_policy"],
               thread_key: thread_key(ctx.project_id, "worker", agent_id, session_id)
             }}
        end

      {:ok, _not_worker} ->
        :passthrough

      {:error, :not_found} ->
        :passthrough

      _unavailable ->
        {:error, :cmft_identity_unavailable}
    end
  rescue
    _ -> {:error, :cmft_identity_unavailable}
  catch
    :exit, _ -> {:error, :cmft_identity_unavailable}
  end

  @doc """
  The CMFT thread of an agent's Session: the Project's Router thread, or a
  Worker Session's own thread.
  """
  def thread_key(project_id, "router", _agent_id, _session_id), do: "cmft:router:" <> project_id

  def thread_key(project_id, "worker", agent_id, session_id),
    do:
      bounded_thread_key(
        "cmft:worker:#{project_id}:#{agent_id}:#{session_id}",
        "cmft:worker:#{project_id}:"
      )

  defp bounded_thread_key(raw, prefix) do
    if byte_size(raw) <= @max_thread_key_bytes do
      raw
    else
      prefix <>
        (:crypto.hash(:sha256, raw) |> Base.encode16(case: :lower) |> binary_part(0, 32))
    end
  end

  defp prepare_cmft_forward(project_ctx, group_id, identity, entry, payload, source_id, opts) do
    conversation_id = extract_conversation_id(entry, payload, source_id)
    source_message_id = extract_source_message_id(payload, source_id)

    {session_retention, trusted_origin} =
      payload |> extract_trusted_origin() |> Map.pop("session_retention")

    {min_tier, trusted_origin} = Map.pop(trusted_origin, "min_tier")

    external_target = extract_external_reply_target(trusted_origin, payload, source_message_id)
    channel_name = (external_target && external_target["provider"]) || "cft"
    text = extract_text(payload)
    event_kind = event_kind(payload)
    thread_key = identity.thread_key

    dedupe_id =
      build_dedupe_id(
        project_ctx.project_id,
        thread_key,
        source_message_id,
        event_kind <> "|" <> text
      )

    sender_map = extract_sender_map(payload)

    sender_str =
      extract_sender_string(sender_map, payload, trusted_origin, text, event_kind, channel_name)

    trusted_attachments = extract_trusted_attachments(payload)
    attachments = normalize_attachments(trusted_attachments)

    metadata =
      %{
        "event_kind" => event_kind,
        "project_id" => project_ctx.project_id,
        "org_id" => project_ctx.org_id,
        "group_id" => group_id,
        "agent_id" => identity.agent_id,
        "cft_session_id" => identity.cft_session_id,
        "role" => identity.role,
        "conversation_id" => conversation_id,
        "source_message_id" => source_message_id,
        "sender" => sender_map,
        "trusted_origin" => trusted_origin,
        "trusted_attachment_refs" => trusted_attachments
      }
      |> put_worker_retention(identity.role, session_retention, trusted_attachments, attachments)
      |> put_worker_min_tier(identity.role, min_tier)
      |> put_present("platform", present_string(payload[:platform] || payload["platform"]))
      |> put_present("source_role", source_role(payload))
      |> put_present("reply_target", external_target)
      |> put_present(
        "pre_deliveries",
        json_safe(payload[:pre_deliveries] || payload["pre_deliveries"])
      )
      |> put_present(
        "project_knowledge",
        cmft_workspace_decisions(project_ctx, group_id, identity)
      )

    frame = %{
      "type" => "channel_inbound",
      "id" => dedupe_id,
      "thread_key" => thread_key,
      "workspace_id" => "",
      "channel" => channel_name,
      "title" => frame_title(project_ctx, identity),
      "sender" => sender_str,
      "text" => text,
      "attachments" => attachments,
      "outbound_mode" => "mcp_only",
      "metadata" => metadata
    }

    # The thread names its latest input only once a target takes the frame
    # (`record_target/3`): a frame refused or still queued does not move it.
    opts = Keyword.put_new(opts, :dispatch_budget_ms, @inbound_dispatch_budget_ms)
    {:cmft_forward, fn -> forward(project_ctx, identity, frame, opts) end}
  end

  defp put_worker_retention(metadata, "worker", retention, trusted_attachments, attachments) do
    Map.put(
      metadata,
      "ephemeral",
      retention == "short" and trusted_attachments == [] and attachments == []
    )
  end

  defp put_worker_retention(metadata, _role, _retention, _trusted_attachments, _attachments),
    do: metadata

  defp put_worker_min_tier(metadata, "worker", tier) when tier in ["low", "medium", "high"],
    do: Map.put(metadata, "min_tier", tier)

  defp put_worker_min_tier(metadata, _role, _tier), do: metadata

  defp cmft_workspace_decisions(project_ctx, group_id, %{role: role, agent_id: agent_id} = id)
       when role in ["router", "worker"] do
    tid = Map.get(project_ctx, :salix_tenant_id) || Map.get(project_ctx, :tenant_id)

    {policies, _} =
      SalixAgent.PolicyDecoder.resolve_agent_policies(
        %{agent_id: agent_id, tenant_id: tid, group_id: group_id, purpose: id[:purpose]},
        group: {:ok, %{"project_kind" => "standard"}}
      )

    ctx =
      Map.merge(policies, %{
        role: role,
        agent_id: agent_id,
        tenant_id: tid,
        group_id: group_id,
        recommendation_policy:
          if(id[:purpose] == "comma_recommendation", do: :restricted, else: :ordinary),
        inspector_policy: id[:inspector_policy]
      })

    case SalixAgent.Tools.WorkspaceKnowledge.resolve_read_project_id(ctx) do
      {:ok, pid} -> SalixAgent.WorkspaceDecisionsContext.cmft_render(pid)
      _ -> nil
    end
  end

  defp cmft_workspace_decisions(_project_ctx, _group_id, _identity), do: nil

  @doc """
  Sends one v2 frame to the first target that takes it. A target that
  refuses the frame ends the attempt (the caller retries the delivery). When
  every target is offline or times out, or none is eligible now, the frame is
  queued durably (`CommaWeb.CmftDispatchWorker`) and the delivery is accepted:
  it is never dropped and never falls back to the cloud LLM.
  """
  def forward(project_ctx, identity, frame, opts \\ []) do
    send = fn ->
      targets = CmftTransport.targets(project_ctx, frame["thread_key"], opts)
      dispatch_first(targets, project_ctx, identity, frame, opts)
    end

    case within_budget(send, Keyword.get(opts, :dispatch_budget_ms)) do
      {:ok, _ack} = ok ->
        ok

      {:error, {:cmft_inbound_rejected, _}} = rejected ->
        rejected

      {:error, reason} ->
        if Keyword.get(opts, :queue_on_transient, true) do
          case CmftDispatchWorker.enqueue(project_ctx, identity, frame, reason) do
            {:ok, _job} -> {:ok, %{"ok" => true, "queued" => true}}
            {:error, _} = error -> error
          end
        else
          {:error, reason}
        end
    end
  end

  defp within_budget(send, nil), do: send.()

  # One bound for choosing the targets and dispatching. The task is linked:
  # an exit inside it comes back as a result, so the frame is still queued.
  defp within_budget(send, budget_ms) when is_integer(budget_ms) do
    task =
      SystemsRuntime.Task.async(fn ->
        try do
          send.()
        rescue
          _ -> {:error, :station_disconnected}
        catch
          :exit, _ -> {:error, :station_disconnected}
        end
      end)

    case SystemsClock.yield(task, budget_ms) || SystemsRuntime.Task.shutdown(task, :brutal_kill) do
      {:ok, result} -> result
      {:exit, _reason} -> {:error, :station_disconnected}
      nil -> {:error, :timeout}
    end
  end

  @doc false
  def dispatch_first(targets, project_ctx, identity, frame, opts) do
    targets
    |> Enum.reduce_while({{:error, :no_online_cmft_station}, %{}}, fn target, {_acc, bundles} ->
      bundles =
        Map.put_new_lazy(bundles, target.kind, fn ->
          bundle(identity, project_ctx, target, frame)
        end)

      with {:ok, full} <- full_frame(frame, target, project_ctx, identity, bundles[target.kind]),
           {:ok, ack} <- CmftTransport.dispatch(target, full, project_ctx, opts) do
        record_target(project_ctx, frame, target)
        {:halt, {{:ok, ack}, bundles}}
      else
        {:error, {:cmft_inbound_rejected, _}} = rejected -> {:halt, {rejected, bundles}}
        {:error, reason} -> {:cont, {{:error, reason}, bundles}}
      end
    end)
    |> elem(0)
  end

  # The bundle sees the Session as the round that would have handled this
  # input: the Session's own context plus this input's source id and trusted
  # origin (Task-delegated grants, Triage instructions).
  defp bundle(identity, project_ctx, target, frame) do
    metadata = frame["metadata"] || %{}

    CmftContextBundle.build(identity.agent_id, identity.role, project_ctx, target.kind, %{
      session_id: identity.cft_session_id,
      source_message_id: metadata["source_message_id"],
      trusted_origin: metadata["trusted_origin"],
      platform: metadata["platform"]
    })
  end

  defp record_target(project_ctx, frame, target) do
    _ =
      CmftControl.record_channel_thread(
        frame["thread_key"],
        project_ctx.project_id,
        project_ctx.salix_group_id,
        %{
          conversation_id: get_in(frame, ["metadata", "conversation_id"]) || "default",
          last_source_message_id: get_in(frame, ["metadata", "source_message_id"]),
          last_trusted_origin: stored_origin_of(frame),
          last_station_id: target.id
        }
      )

    :ok
  end

  defp stored_origin_of(frame) do
    origin = get_in(frame, ["metadata", "trusted_origin"]) || %{}

    case get_in(frame, ["metadata", "reply_target"]) do
      %{} = target -> Map.put(origin, "cmft_reply_target", target)
      _ -> origin
    end
  end

  # The context bundle and the target's MCP access, at send time, so a queued
  # frame never holds a credential. The access token signs this input's source
  # id: tools that act for its sender run only for it. It carries the input's
  # trusted origin and the Session's platform with it, so a tool call needs
  # no Session read to place replies or bind the person (`CmftMcpToken`).
  defp full_frame(frame, target, project_ctx, identity, bundle) do
    metadata = frame["metadata"] || %{}

    {sources, context} =
      case metadata["source_message_id"] do
        id when is_binary(id) and id != "" and byte_size(id) <= 256 ->
          # Only a `user` input has an origin in its Session.
          origin = if is_nil(metadata["source_role"]), do: metadata["trusted_origin"]
          {[id], %{origin: origin, platform: metadata["platform"]}}

        _ ->
          {[], %{platform: metadata["platform"]}}
      end

    with {:ok, session_mcp} <-
           CmftTransport.session_mcp(target, project_ctx, identity, sources, context) do
      {:ok,
       frame
       |> Map.merge(bundle)
       |> Map.put("session_mcp", session_mcp)}
    end
  end

  defp frame_title(ctx, identity) do
    swarm = ctx[:project_name] || "Agent Swarm"
    swarm <> " · " <> (identity[:name] || identity.role)
  end

  # Data a station gets as JSON: anything that does not encode is left out.
  defp json_safe(nil), do: nil

  defp json_safe(value) do
    case Jason.encode(value) do
      {:ok, encoded} -> Jason.decode!(encoded)
      {:error, _} -> nil
    end
  rescue
    _ -> nil
  end

  # The role of the input when it is not a `user` message (its Session gives
  # such an input no trusted origin).
  defp source_role(payload) do
    case payload[:role] || payload["role"] do
      role when role in [nil, "", "user", :user] -> nil
      role -> to_string(role)
    end
  end

  defp present_string(value) when is_binary(value) and value != "", do: value
  defp present_string(_value), do: nil

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  # What started this delivery, as the station reads it. A person's message is
  # `user_message`; every other kind (cron, heartbeat, proactive, daily_brief,
  # session_log for meetings, task_request, interactive_callback, system,
  # internal, Worker callbacks) keeps its own name.
  defp event_kind(payload) do
    case payload[:kind] || payload["kind"] do
      kind when kind in [nil, "", "user", "message"] -> "user_message"
      "session_log" -> "meeting"
      kind when is_binary(kind) -> kind
      kind when is_atom(kind) -> Atom.to_string(kind)
      _ -> "user_message"
    end
  end

  # ── Outbound: Station `channel_outbound` -> External Provider & CFT IM ─

  @doc """
  Handles an inbound `channel_outbound` WebSocket frame from a station.
  Verifies that `station_id` belongs to an active `"cmft"` Project (including
  active Roster `group_id` check) and that `thread_key` belongs to that same
  Project, then delivers the reply to the originating external IM provider
  thread (if any) and records the Router agent message in SalixIM.
  """
  def handle_channel_outbound(station_id, payload, expected_enrolled_at_us \\ nil)

  def handle_channel_outbound(
        station_id,
        %{"thread_key" => thread_key} = payload,
        expected_enrolled_at_us
      )
      when is_binary(station_id) and is_binary(thread_key) do
    text = extract_outbound_text(payload)

    cond do
      text == nil ->
        {:error, :empty_outbound_text}

      # A Swarm Task Request's thread answers only through MCP
      # (`task_request.report`), never through a channel.
      CommaWeb.CmftSwarmRequests.request_thread?(thread_key) ->
        {:error, :mcp_only_thread}

      true ->
        with {:ok, ctx} <-
               CmftControl.authorize_channel_outbound(
                 station_id,
                 thread_key,
                 expected_enrolled_at_us
               ) do
          deliver_outbound(ctx, payload, text)
        end
    end
  end

  def handle_channel_outbound(_station_id, _payload, _expected_enrolled_at_us),
    do: {:error, :invalid_channel_outbound}

  defp deliver_outbound(ctx, payload, text) do
    deliverer =
      SystemsRuntime.get_env(
        :comma_web,
        :cmft_outbound_deliverer,
        &default_deliver_outbound/3
      )

    try do
      deliverer.(ctx, payload, text)
    rescue
      _ -> {:error, {:retryable, :outbound_delivery_failed}}
    catch
      :exit, _ -> {:error, {:retryable, :outbound_delivery_failed}}
    end
  end

  defp default_deliver_outbound(ctx, payload, text) do
    cond do
      not is_binary(ctx.router_agent_id) or ctx.router_agent_id == "" ->
        {:error, {:permanent, :missing_router_agent_id}}

      is_map(reply_target(ctx)) ->
        deliver_external_two_phase(ctx, reply_target(ctx), payload, text)

      true ->
        with {:ok, msg} <- append_router_conversation_agent_message(ctx, payload, text, %{}) do
          emit_egress_archive(ctx, payload, text, msg)
          {:ok, msg}
        else
          {:error, reason} -> {:error, {:retryable, reason}}
        end
    end
  end

  defp deliver_external_two_phase(ctx, target, payload, text) do
    case non_empty(payload["id"]) do
      nil ->
        with {:ok, provider_receipt} <-
               deliver_to_external_provider(ctx, target, payload, text, nil),
             {:ok, _msg} <-
               append_external_conversation_reply(ctx, target, payload, text) do
          emit_egress_archive(ctx, payload, text, provider_receipt)
          {:ok, provider_receipt}
        end

      id ->
        operation_ref = "cmft-out:" <> id
        receipt_key = outbound_receipt_key(ctx.salix_group_id, id)
        dispatch_outbound_receipt(receipt_key, ctx, target, payload, text, operation_ref)
    end
  end

  defp dispatch_outbound_receipt(receipt_key, ctx, target, payload, text, operation_ref) do
    case outbound_receipt_store().get(receipt_key) do
      {:ok, %{"status" => "delivered", "conversation_recorded" => true} = rec} ->
        {:ok, rec["receipt"] || %{}}

      {:ok, %{"status" => "delivered", "conversation_recorded" => false} = rec} ->
        finish_external_conversation_phase(
          ctx,
          target,
          payload,
          text,
          rec["receipt"] || %{},
          receipt_key
        )

      {:ok, %{"status" => "retry_after"}} ->
        with {:ok, saved} <-
               mark_outbound_pending(receipt_key, ctx, target, payload, operation_ref) do
          case saved do
            %{"status" => "delivered", "conversation_recorded" => true} ->
              {:ok, saved["receipt"] || %{}}

            %{"status" => "delivered", "conversation_recorded" => false} ->
              finish_external_conversation_phase(
                ctx,
                target,
                payload,
                text,
                saved["receipt"] || %{},
                receipt_key
              )

            _ ->
              send_and_commit_external(receipt_key, ctx, target, payload, text, operation_ref)
          end
        end

      {:ok, %{"status" => "pending"}} ->
        recover_pending_external_delivery(receipt_key, ctx, target, payload, text, operation_ref)

      {:error, :not_found} ->
        pending = pending_receipt_record(ctx, target, payload, operation_ref)

        case outbound_receipt_store().create(receipt_key, pending) do
          {:ok, _created} ->
            send_and_commit_external(receipt_key, ctx, target, payload, text, operation_ref)

          {:error, :exists} ->
            dispatch_outbound_receipt(receipt_key, ctx, target, payload, text, operation_ref)

          {:error, reason} ->
            {:error, {:retryable, reason}}
        end

      {:ok, _other} ->
        {:error, {:retryable, :invalid_outbound_receipt}}

      {:error, reason} ->
        {:error, {:retryable, reason}}
    end
  end

  defp recover_pending_external_delivery(
         receipt_key,
         ctx,
         %{"provider" => "slack"} = target,
         payload,
         text,
         operation_ref
       ) do
    verify_rec = %{
      "participant_actor_type" => "provider",
      "participant_provider" => "slack",
      "agent_group_id" => ctx.salix_group_id,
      "operation_ref" => operation_ref,
      "participant_payload" => %{
        "connect_id" => target["connect_id"],
        "channel_id" => target["channel_id"],
        "thread_ts" => target["thread_ts"]
      }
    }

    case SalixIM.ConversationDelivery.verify(verify_rec) do
      {:ok, found} ->
        with {:ok, saved} <-
               persist_external_delivery_receipt(receipt_key, ctx, target, payload, found) do
          finish_external_conversation_phase(
            ctx,
            target,
            payload,
            text,
            saved["receipt"] || found,
            receipt_key
          )
        end

      {:missing, _reason} ->
        send_and_commit_external(receipt_key, ctx, target, payload, text, operation_ref)

      {:unknown, reason} ->
        {:error, {:retryable, reason}}
    end
  end

  defp recover_pending_external_delivery(receipt_key, ctx, target, payload, text, operation_ref) do
    send_and_commit_external(receipt_key, ctx, target, payload, text, operation_ref)
  end

  defp send_and_commit_external(receipt_key, ctx, target, payload, text, operation_ref) do
    case deliver_to_external_provider(ctx, target, payload, text, operation_ref) do
      {:ok, provider_receipt} ->
        with {:ok, saved} <-
               persist_external_delivery_receipt(
                 receipt_key,
                 ctx,
                 target,
                 payload,
                 provider_receipt
               ) do
          finish_external_conversation_phase(
            ctx,
            target,
            payload,
            text,
            saved["receipt"] || provider_receipt,
            receipt_key
          )
        end

      {:error, {:retryable, {:retry_after, _delay_ms, _reason}}} = err ->
        _ = mark_outbound_retry_after(receipt_key)
        err

      {:error, _reason} = err ->
        err
    end
  end

  defp outbound_receipt_store do
    SystemsRuntime.get_env(:comma_web, :cmft_outbound_receipt_store, SalixStore.CasRecord)
  end

  defp outbound_receipt_key(salix_group_id, id) do
    digest = :crypto.hash(:sha256, id) |> Base.encode16(case: :lower)
    "cmft:outbound:" <> salix_group_id <> ":" <> digest
  end

  defp pending_receipt_record(ctx, target, payload, operation_ref) do
    %{
      "status" => "pending",
      "operation_ref" => operation_ref,
      "provider" => target["provider"],
      "thread_key" => payload["thread_key"],
      "conversation_id" => ctx.conversation_id,
      "recorded_at" => SystemsClock.system_time(:millisecond)
    }
  end

  defp mark_outbound_pending(receipt_key, ctx, target, payload, operation_ref) do
    record = pending_receipt_record(ctx, target, payload, operation_ref)

    case outbound_receipt_store().update(receipt_key, fn
           %{"status" => "delivered"} = existing -> {:unchanged, existing}
           %{"status" => "pending"} = existing -> {:unchanged, existing}
           _ -> record
         end) do
      {:ok, saved} -> {:ok, saved}
      {:error, reason} -> {:error, {:retryable, reason}}
    end
  end

  defp mark_outbound_retry_after(receipt_key) do
    outbound_receipt_store().update(
      receipt_key,
      fn
        %{"status" => "pending"} = existing ->
          Map.put(existing, "status", "retry_after")

        %{} = existing ->
          {:unchanged, existing}

        nil ->
          {:error, :not_found}
      end,
      create: false
    )
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp persist_external_delivery_receipt(receipt_key, ctx, target, payload, provider_receipt) do
    record = %{
      "status" => "delivered",
      "receipt" => normalize_receipt(provider_receipt),
      "conversation_recorded" => false,
      "provider" => target["provider"],
      "thread_key" => payload["thread_key"],
      "conversation_id" => ctx.conversation_id,
      "recorded_at" => SystemsClock.system_time(:millisecond)
    }

    case outbound_receipt_store().update(receipt_key, fn
           %{"status" => "delivered"} = existing -> {:unchanged, existing}
           _ -> record
         end) do
      {:ok, saved} -> {:ok, saved}
      {:error, reason} -> {:error, {:retryable, reason}}
    end
  end

  defp finish_external_conversation_phase(
         ctx,
         target,
         payload,
         text,
         provider_receipt,
         receipt_key
       ) do
    with {:ok, _msg} <- append_external_conversation_reply(ctx, target, payload, text),
         {:ok, _updated} <- mark_outbound_conversation_recorded(receipt_key) do
      emit_egress_archive(ctx, payload, text, provider_receipt)
      {:ok, provider_receipt}
    end
  end

  defp append_external_conversation_reply(ctx, target, payload, text) do
    case append_router_conversation_agent_message(ctx, payload, text, %{
           "provider" => target["provider"],
           "provider_delivered" => true
         }) do
      {:ok, msg} -> {:ok, msg}
      {:error, reason} -> {:error, {:retryable, reason}}
    end
  end

  defp mark_outbound_conversation_recorded(receipt_key) do
    case outbound_receipt_store().update(
           receipt_key,
           fn
             %{"conversation_recorded" => true} = existing ->
               {:unchanged, existing}

             %{} = existing ->
               Map.put(existing, "conversation_recorded", true)

             nil ->
               {:error, :not_found}
           end,
           create: false
         ) do
      {:ok, saved} -> {:ok, saved}
      {:error, reason} -> {:error, {:retryable, reason}}
    end
  end

  defp normalize_receipt(receipt) when is_map(receipt) do
    case Jason.encode(receipt) do
      {:ok, encoded} -> Jason.decode!(encoded)
      {:error, _} -> %{"summary" => inspect(receipt)}
    end
  end

  defp normalize_receipt(receipt), do: %{"value" => inspect(receipt)}

  defp reply_target(%{last_trusted_origin: %{"cmft_reply_target" => %{} = target}}), do: target
  defp reply_target(_), do: nil

  defp deliver_to_external_provider(ctx, target, payload, text, operation_ref) do
    provider_mod = :"Elixir.SalixIM.Provider"

    if Code.ensure_loaded?(provider_mod) and function_exported?(provider_mod, :call_api, 4) do
      connect_id = target["connect_id"]

      case SalixIM.ProviderReply.build_call(target, text,
             mode: :agent_markdown,
             operation_ref: operation_ref
           ) do
        {:ok, provider, api, params} ->
          origin = Map.delete(ctx.last_trusted_origin || %{}, "cmft_reply_target")
          source = ctx.last_source_message_id || target["source_message_id"]

          kind =
            if origin["source_actor_type"] in ["user", "provider_user"] and
                 not Map.has_key?(origin, "triage_delegation"),
               do: :person,
               else: :source

          # The reply acts for the input it answers (`SalixStore.ActingPerson`);
          # a thread with no stored origin binds nobody.
          acting = if map_size(origin) == 0, do: :none, else: {kind, origin, source}

          tool_context = %{
            "acting" => SalixStore.ActingPerson.encode(acting),
            "session_id" => resolve_router_session_id(ctx.router_agent_id)
          }

          args = %{
            "connect_id" => connect_id,
            "params" => params,
            "tool_context" => tool_context,
            "tool_call_id" => operation_ref || payload["id"]
          }

          case apply(provider_mod, :call_api, [ctx.router_agent_id, provider, api, args]) do
            {:ok, receipt} ->
              {:ok, receipt}

            {:error, reason} ->
              {:error, classify_provider_error(reason)}
          end

        {:error, reason} ->
          {:error, {:permanent, reason}}
      end
    else
      {:error, {:retryable, :salix_im_provider_unavailable}}
    end
  end

  defp classify_provider_error(reason) when reason in [:external_chat, :audience_unknown],
    do: {:permanent, reason}

  defp classify_provider_error(reason) do
    if retryable_provider_error?(reason),
      do: {:retryable, reason},
      else: {:permanent, reason}
  end

  defp retryable_provider_error?({:retry_after, _delay_ms, _reason}), do: true
  defp retryable_provider_error?({:ambiguous, _reason}), do: true

  defp retryable_provider_error?({:http, status}) when status in [408, 429] or status in 500..599,
    do: true

  defp retryable_provider_error?({:http, status, _})
       when status in [408, 429] or status in 500..599,
       do: true

  defp retryable_provider_error?(reason)
       when reason in [
              :timeout,
              :closed,
              :econnrefused,
              :econnreset,
              :enetunreach,
              :rate_limited,
              :unavailable
            ],
       do: true

  defp retryable_provider_error?(msg) when is_binary(msg) do
    down = String.downcase(msg)

    Enum.any?(
      [
        "timeout",
        "rate_limit",
        "ratelimit",
        "429",
        "502",
        "503",
        "504",
        "temporarily",
        "unavailable"
      ],
      &String.contains?(down, &1)
    )
  end

  defp retryable_provider_error?(_), do: false

  defp append_router_conversation_agent_message(ctx, payload, text, extra_meta) do
    mod =
      SystemsRuntime.get_env(
        :comma_web,
        :cmft_conversation_server_mod,
        :"Elixir.SalixIM.ConversationServer"
      )

    if Code.ensure_loaded?(mod) and
         function_exported?(mod, :append_group_conversation_agent_message, 4) do
      client_request_id =
        case payload["id"] do
          id when is_binary(id) and id != "" ->
            "cmft-out:" <> id

          _ ->
            "cmft-out:" <>
              (:crypto.hash(:sha256, "#{ctx.conversation_id}|#{text}")
               |> Base.encode16(case: :lower)
               |> binary_part(0, 24))
        end

      attrs = %{
        "client_request_id" => client_request_id,
        "kind" => "message",
        "actor_type" => "agent",
        "agent_id" => ctx.router_agent_id,
        "content" => [%{"type" => "text", "text" => text}],
        "metadata" =>
          Map.merge(
            %{
              "source" => "cmft_channel_outbound",
              "thread_key" => payload["thread_key"]
            },
            extra_meta
          )
      }

      case apply(mod, :append_group_conversation_agent_message, [
             ctx.salix_group_id,
             ctx.conversation_id,
             ctx.router_agent_id,
             attrs
           ]) do
        {:ok, msg} -> {:ok, msg}
        {:error, reason} -> {:error, reason}
        other -> {:ok, other}
      end
    else
      {:error, :salix_im_unavailable}
    end
  end

  defp emit_egress_archive(ctx, payload, text, msg) do
    emit_mod = :"Elixir.SalixAgent.EventArchive.Emit"

    if Code.ensure_loaded?(emit_mod) and function_exported?(emit_mod, :egress, 3) do
      session_id = resolve_router_session_id(ctx.router_agent_id)

      archive_ctx = %{
        agent_id: ctx.router_agent_id,
        billing_context: %{"salix_tenant_id" => ctx.salix_tenant_id}
      }

      egress_payload = %{
        "surface" => "cmft_channel_outbound",
        "thread_key" => payload["thread_key"],
        "conversation_id" => ctx.conversation_id,
        "text" => text,
        "message_id" => is_map(msg) && (msg["message_id"] || msg["id"] || msg["ts"])
      }

      _ = apply(emit_mod, :egress, [archive_ctx, session_id, egress_payload])
      :ok
    else
      :ok
    end
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp resolve_router_session_id(router_agent_id) do
    with {:ok, agent} <- SalixAgent.AgentControl.get_record(router_agent_id),
         {:ok, sid} <- SalixStore.RuntimeIds.persisted_router_session_id(agent) do
      sid
    else
      _ -> "router:" <> router_agent_id
    end
  rescue
    _ -> "router:" <> router_agent_id
  catch
    :exit, _ -> "router:" <> router_agent_id
  end

  defp safe_group_id_from_agent(agent_id) do
    SalixStore.Ids.group_id_from_agent!(agent_id)
  rescue
    _ -> nil
  end

  # ── External Provider Thread Extraction ────────────────────────────────

  defp extract_external_reply_target(trusted_origin, payload, source_message_id)
       when is_map(trusted_origin) do
    provider = non_empty(trusted_origin["provider"] || trusted_origin[:provider])
    pctx = trusted_origin["provider_context"] || trusted_origin[:provider_context] || %{}
    obl = payload[:provider_reply_obligation] || payload["provider_reply_obligation"] || %{}

    if provider in @external_providers and is_map(pctx) do
      connect_id =
        non_empty(
          pctx["connect_id"] || pctx[:connect_id] ||
            (is_map(obl) && (obl["connect_id"] || obl[:connect_id]))
        )

      if connect_id do
        build_external_target(provider, connect_id, pctx, obl, source_message_id)
      else
        nil
      end
    else
      nil
    end
  end

  defp build_external_target("slack", connect_id, pctx, obl, source_message_id) do
    channel_id =
      non_empty(
        pctx["channel_id"] || pctx[:channel_id] ||
          (is_map(obl) && (obl["channel"] || obl[:channel]))
      )

    thread_ts =
      non_empty(
        pctx["thread_ts"] || pctx[:thread_ts] ||
          (is_map(obl) && (obl["thread_ts"] || obl[:thread_ts])) ||
          pctx["message_ts"] || pctx[:message_ts]
      )

    if channel_id && thread_ts do
      %{
        "provider" => "slack",
        "connect_id" => connect_id,
        "channel_id" => channel_id,
        "thread_ts" => thread_ts,
        "external_thread_key" => thread_ts,
        "source_message_id" => source_message_id
      }
    else
      nil
    end
  end

  defp build_external_target(provider, connect_id, pctx, _obl, source_message_id)
       when provider in ["feishu", "lark"] do
    chat_id = non_empty(pctx["chat_id"] || pctx[:chat_id])
    root_id = non_empty(pctx["root_message_id"] || pctx[:root_message_id])
    reply_to_id = non_empty(pctx["reply_to_message_id"] || pctx[:reply_to_message_id])
    msg_id = non_empty(pctx["message_id"] || pctx[:message_id])
    chat_type = non_empty(pctx["chat_type"] || pctx[:chat_type])

    sender_open_id =
      non_empty(
        pctx["sender_open_id"] || pctx[:sender_open_id] ||
          pctx["receive_open_id"] || pctx[:receive_open_id]
      )

    message_thread_id =
      non_empty(
        pctx["message_thread_id"] || pctx[:message_thread_id] ||
          pctx["thread_id"] || pctx[:thread_id]
      )

    reply_message_id = msg_id || root_id || reply_to_id
    ext_thread = root_id || reply_to_id || msg_id || chat_id || sender_open_id

    if (chat_id || reply_message_id || sender_open_id) && ext_thread do
      %{
        "provider" => provider,
        "connect_id" => connect_id,
        "chat_id" => chat_id,
        "chat_type" => chat_type,
        "message_id" => reply_message_id,
        "reply_message_id" => reply_message_id,
        "root_message_id" => root_id,
        "message_thread_id" => message_thread_id,
        "sender_open_id" => sender_open_id,
        "external_thread_key" => ext_thread,
        "source_message_id" => source_message_id
      }
    else
      nil
    end
  end

  defp build_external_target("qq", connect_id, pctx, _obl, source_message_id) do
    chat_id = non_empty(pctx["chat_id"] || pctx[:chat_id])

    reply_message_id =
      non_empty(
        pctx["message_id"] || pctx[:message_id] ||
          pctx["trigger_message_id"] || pctx[:trigger_message_id]
      )

    ext_thread =
      non_empty(
        pctx["root_message_id"] || pctx[:root_message_id] ||
          pctx["message_thread_id"] || pctx[:message_thread_id] || chat_id
      )

    if chat_id && ext_thread do
      %{
        "provider" => "qq",
        "connect_id" => connect_id,
        "chat_id" => chat_id,
        "reply_message_id" => reply_message_id,
        "external_thread_key" => ext_thread,
        "source_message_id" => source_message_id
      }
    else
      nil
    end
  end

  defp build_external_target("telegram", connect_id, pctx, _obl, source_message_id) do
    chat_id = non_empty(pctx["chat_id"] || pctx[:chat_id])
    thread_id = non_empty(pctx["message_thread_id"] || pctx[:message_thread_id])
    ext_thread = thread_id || chat_id

    if chat_id && ext_thread do
      %{
        "provider" => "telegram",
        "connect_id" => connect_id,
        "chat_id" => chat_id,
        "message_thread_id" => thread_id,
        "external_thread_key" => ext_thread,
        "source_message_id" => source_message_id
      }
    else
      nil
    end
  end

  defp non_empty(s) when is_binary(s) do
    trimmed = String.trim(s)
    if trimmed == "", do: nil, else: trimmed
  end

  defp non_empty(_), do: nil

  # ── Payload Filtering & Extraction ─────────────────────────────────────

  # Every business activation is eligible. A person's message with neither
  # text nor attachments says nothing; every other kind is an event by itself.
  defp eligible_inbound_payload?(payload) do
    cond do
      payload[:cmft_handled] == true or payload["cmft_handled"] == true ->
        false

      payload[:no_wake] == true or payload["no_wake"] == true ->
        false

      triage_investigation_payload?(payload) ->
        false

      event_kind(payload) != "user_message" ->
        true

      true ->
        extract_text(payload) != "" or extract_trusted_attachments(payload) != []
    end
  end

  defp extract_text(payload) do
    raw =
      payload[:text] || payload["text"] || payload[:body] || payload["body"] ||
        payload[:content] || payload["content"]

    case raw do
      s when is_binary(s) ->
        String.trim(s)

      list when is_list(list) ->
        list
        |> Enum.flat_map(fn
          %{"type" => "text", "text" => t} when is_binary(t) -> [t]
          %{type: "text", text: t} when is_binary(t) -> [t]
          s when is_binary(s) -> [s]
          _ -> []
        end)
        |> Enum.join("\n")
        |> String.trim()

      _ ->
        ""
    end
  end

  defp extract_outbound_text(payload) do
    raw = payload["text"] || payload["body"] || payload["content"]

    case raw do
      s when is_binary(s) ->
        trimmed = String.trim(s)
        if trimmed == "", do: nil, else: trimmed

      _ ->
        nil
    end
  end

  defp extract_conversation_id(entry, payload, source_id) do
    conv_source = Map.get(entry, :conversation_source) || Map.get(entry, "conversation_source")
    trusted_origin = extract_trusted_origin(payload)

    candidate =
      (is_map(conv_source) && (conv_source[:conversation_id] || conv_source["conversation_id"])) ||
        trusted_origin[:conversation_id] || trusted_origin["conversation_id"] ||
        payload[:conversation_id] || payload["conversation_id"] ||
        source_id

    case candidate do
      s when is_binary(s) and s != "" -> s
      _ -> "default"
    end
  end

  defp extract_source_message_id(payload, source_id) do
    candidate =
      payload[:source_message_id] || payload["source_message_id"] ||
        payload[:message_id] || payload["message_id"] ||
        source_id

    case candidate do
      s when is_binary(s) and s != "" -> s
      _ -> nil
    end
  end

  defp triage_investigation_payload?(payload) do
    origin = extract_trusted_origin(payload)
    is_map(origin["triage_investigation"])
  end

  defp extract_trusted_origin(payload) do
    origin = payload[:trusted_origin] || payload["trusted_origin"]
    if is_map(origin), do: origin, else: %{}
  end

  defp extract_trusted_attachments(payload) do
    refs = payload[:trusted_attachment_refs] || payload["trusted_attachment_refs"]
    if is_list(refs), do: refs, else: []
  end

  defp extract_sender_map(payload) do
    sender = payload[:sender] || payload["sender"]

    cond do
      is_map(sender) ->
        sender

      is_binary(payload[:sender_id] || payload["sender_id"]) or
          is_binary(payload[:sender_name] || payload["sender_name"]) ->
        %{
          "id" => payload[:sender_id] || payload["sender_id"],
          "name" => payload[:sender_name] || payload["sender_name"]
        }

      true ->
        %{}
    end
  end

  @generic_sender_names MapSet.new(["user", "unknown", "a user"])
  @known_provider_header_names ~w(Slack Feishu Lark QQ Telegram WeChat WeCom WhatsApp Discord Email SMS)

  defp extract_sender_string(sender_map, payload, trusted_origin, text, event_kind, channel_name) do
    explicit_candidates = [
      sender_map["name"],
      sender_map[:name],
      sender_map["id"],
      sender_map[:id],
      payload[:sender_name],
      payload["sender_name"],
      payload[:sender_id],
      payload["sender_id"],
      if(is_binary(payload[:sender]), do: payload[:sender], else: nil),
      if(is_binary(payload["sender"]), do: payload["sender"], else: nil)
    ]

    Enum.find_value(explicit_candidates, &non_generic_sender/1) ||
      extract_provider_context_sender(trusted_origin) ||
      extract_header_sender(text) ||
      cond do
        (trusted_origin["source_actor_type"] || trusted_origin[:source_actor_type]) == "agent" ->
          "Router"

        event_kind != "user_message" ->
          "Comma"

        true ->
          provider_display_name(channel_name) ||
            provider_display_name(trusted_origin["provider"] || trusted_origin[:provider]) ||
            "Comma"
      end
  end

  defp extract_provider_context_sender(trusted_origin) when is_map(trusted_origin) do
    ctx = trusted_origin["provider_context"] || trusted_origin[:provider_context]

    if is_map(ctx) do
      [
        ctx["sender_name"],
        ctx[:sender_name],
        ctx["from_username"],
        ctx[:from_username],
        ctx["api_key_name"],
        ctx[:api_key_name]
      ]
      |> Enum.find_value(&non_generic_sender/1)
    else
      nil
    end
  end

  defp extract_provider_context_sender(_), do: nil

  defp extract_header_sender(text) when is_binary(text) do
    cleaned = strip_leading_system_reminders(text)

    case String.split(cleaned, ~r/\r?\n/, parts: 2) do
      [first_line, _body] ->
        trimmed = String.trim_trailing(first_line)

        if String.ends_with?(trimmed, ":") do
          without_colon = String.slice(trimmed, 0, String.length(trimmed) - 1)

          Enum.find_value(@known_provider_header_names, fn provider ->
            prefix = provider <> " message from "

            if String.starts_with?(without_colon, prefix) do
              rest = String.replace_prefix(without_colon, prefix, "")
              name = rest |> String.split(" in ", parts: 2) |> hd()
              non_generic_sender(name)
            end
          end)
        else
          nil
        end

      _ ->
        nil
    end
  end

  defp extract_header_sender(_), do: nil

  defp strip_leading_system_reminders(text) when is_binary(text) do
    trimmed = String.trim_leading(text)

    if String.starts_with?(trimmed, "<system-reminder>") do
      case :binary.match(trimmed, "</system-reminder>") do
        {pos, len} ->
          rest = binary_part(trimmed, pos + len, byte_size(trimmed) - pos - len)
          strip_leading_system_reminders(rest)

        :nomatch ->
          trimmed
      end
    else
      trimmed
    end
  end

  defp strip_leading_system_reminders(_), do: ""

  defp non_generic_sender(value) when is_binary(value) do
    cleaned =
      value
      |> String.replace(~r/[\r\n\t]+/, " ")
      |> String.trim()

    if cleaned == "" or MapSet.member?(@generic_sender_names, String.downcase(cleaned)) do
      nil
    else
      String.slice(cleaned, 0, 80)
    end
  end

  defp non_generic_sender(_), do: nil

  defp provider_display_name(provider) when is_binary(provider) do
    case String.downcase(String.trim(provider)) do
      "" -> nil
      "cft" -> nil
      "internal" -> nil
      "slack" -> "Slack"
      "feishu" -> "Feishu"
      "lark" -> "Lark"
      "qq" -> "QQ"
      "telegram" -> "Telegram"
      "wechat" -> "WeChat"
      "wecom" -> "WeCom"
      "whatsapp" -> "WhatsApp"
      "discord" -> "Discord"
      "email" -> "Email"
      "sms" -> "SMS"
      other -> String.capitalize(other)
    end
  end

  defp provider_display_name(_), do: nil

  defp normalize_attachments(refs) when is_list(refs) do
    Enum.flat_map(refs, fn
      ref when is_map(ref) ->
        file_ref = ref["file_ref"] || ref[:file_ref] || %{}

        name =
          ref["name"] || ref[:name] || ref["filename"] || ref[:filename] || ref["file_name"] ||
            ref[:file_name]

        url = ref["url"] || ref[:url] || ref["download_url"] || ref[:download_url]

        mime =
          ref["mime"] || ref[:mime] || ref["mime_type"] || ref[:mime_type] ||
            ref["content_type"] || ref[:content_type]

        # An image block names its file in `file_ref`; a file block
        # (`SalixIM.ConversationDelivery`: PDF, Office, CSV, ZIP...) in `path`.
        vfs_path =
          ref["vfs_path"] || ref[:vfs_path] ||
            (is_map(file_ref) && (file_ref["path"] || file_ref[:path])) || ref["path"] ||
            ref[:path]

        attachment_id = ref["attachment_id"] || ref[:attachment_id] || ref["id"] || ref[:id]

        entry =
          [
            {"name", name},
            {"url", url},
            {"mime", mime},
            {"vfs_path", vfs_path},
            {"attachment_id", attachment_id}
          ]
          |> Enum.flat_map(fn
            {k, v} when is_binary(v) and v != "" -> [{k, v}]
            _ -> []
          end)
          |> Map.new()

        if map_size(entry) > 0, do: [entry], else: []

      _ ->
        []
    end)
  end

  defp build_dedupe_id(project_id, thread_key, source_message_id, text) do
    material =
      Enum.join(
        [project_id, thread_key, source_message_id || "", text],
        "|"
      )

    "cft_" <>
      (:crypto.hash(:sha256, material) |> Base.encode16(case: :lower) |> binary_part(0, 24))
  end
end
