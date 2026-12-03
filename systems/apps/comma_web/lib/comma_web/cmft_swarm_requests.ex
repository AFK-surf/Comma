defmodule CommaWeb.CmftSwarmRequests do
  @moduledoc """
  A Swarm Task Request (`Comma.SwarmTaskRequests`) to a Swarm whose Router
  runs on CMFT (`full`): an L4ES managed station (`/v1/station`) or a bound
  Monoid workspace (`/v1/connect`). CFT answers the dispatch with
  `%{"handoff" => "cmft"}` and creates no Cloud Task; this module takes the
  request to the Swarm's machine and settles it from what that machine does.
  New requests need `:comma_core, :cmft_swarm_task_requests_enabled`
  (`Comma.SwarmTaskRequests.admit_cmft/1`).

  Thread: each request runs in its own thread `cft_req:<srq_id>`, apart from
  the Router's continuous `cmft:router:<project_id>` thread and from every
  external IM thread. Its tool calls carry no input of the Router Session
  (`CommaWeb.StationMcp`), so nothing defaults to an IM chat. The frame
  carries `outbound_mode: "mcp_only"`, the Router's context bundle and a
  `session_mcp` whose `CommaWeb.CmftMcpToken` signs `srq_id` and
  `thread_key`. Legacy `channel_outbound` on this thread is refused
  (`CommaWeb.ChannelBridge`).

  One machine per request: before the first frame leaves, the request is
  bound to its thread in Comma (`task_conversation_id`, so no retry or
  reconciliation ever looks it up or creates it in Cloud) and the thread's
  `CmftChannelThread` row names one machine (`last_station_id`), claimed once
  (`BridgeForTeams.Cmft.claim_request_thread/4`: a concurrent sender gets the
  first claim back). From then on a resend (same frame id, which the machine
  deduplicates) goes to that machine only, never to another one, even after a
  lost ACK. A request reserved in Cloud is never handed to CMFT. Once bound,
  the switch being turned off or the hosted quota running out stops resends
  only: the request waits as `dispatch_uncertain`.

  Admission: CFT allows the dispatch only with a bound workspace (its own
  credentials) or an L4ES station whose hosted subscription Profile is
  enabled and not rate limited (`cmft_profile_unavailable` otherwise). The
  first machine is chosen among those online with such a Profile. An offline
  machine or a timeout is transient (the dispatch job retries; after its last
  attempt the request waits as `dispatch_uncertain`, outside the in-flight
  limit); a refusal fails it with `cmft_rejected`. A request never falls back
  to Cloud and never charges a personal account.

  Lifecycle (each step only forward; a late ACK never moves a running or
  ended request back):
    * the machine's ACK (`channel_inbound_ack`, or the `cmft.dispatch`
      result) makes it `queued` (`Comma.SwarmTaskRequests.dispatched/2`);
    * a `working` draft (`cmft_draft` / `cmft.draft`) on its thread from the
      mapped machine makes it `running` (`started/3`), even before the ACK;
    * `task_request.report` through `CommaWeb.StationMcp` with the signed
      claim, from the mapped machine and Project, after CFT checks the
      requester's access again, saves the one report and makes it `completed`
      (`report/2`);
    * reconciliation (`reconcile/1`) cancels an open request once its binding
      is gone (`BridgeForTeams.Cmft.swarm_request_binding/2`: the Swarm left
      CMFT full, the workspace was rebound, the sandbox was deleted), and
      fails it with `cmft_request_timed_out` once its last change is older
      than the session token's lifetime (`CommaWeb.CmftMcpToken.ttl_seconds/0`):
      the machine can no longer report it. A binding that cannot be read now
      changes nothing; the job retries.
  """

  alias Comma.Ports.CmftControl
  alias Comma.SwarmTaskRequests
  alias Comma.SwarmTaskRequests.Request
  alias CommaWeb.{CmftContextBundle, CmftMcpToken, CmftTransport, SwarmTaskRequestReceipts}

  @prefix "cft_req:"

  @doc "The request's own CMFT thread key."
  def thread_key(id) when is_binary(id), do: @prefix <> id

  @doc "Whether `thread_key` is a Swarm Task Request's own thread."
  def request_thread?(@prefix <> "srq_" <> _), do: true
  def request_thread?(_thread_key), do: false

  @doc """
  Sends `request` to its machine: `{:ok, thread_key}` once it acknowledges,
  or `{:error, reason}` (`Comma.SwarmTaskRequests.Dispatch` treats
  `cmft_router_unavailable` and `cmft_rejected` as final; a bound request
  whose claimed station has no hosted quota now (`cmft_profile_unavailable`)
  waits as `dispatch_uncertain`; the rest is transient).
  """
  def dispatch(%Request{} = request, opts \\ []) do
    key = thread_key(request.id)

    with {:ok, ctx} <- project(request),
         {:ok, identity} <- router_identity(ctx, key),
         {:ok, target} <- machine(request, ctx, key, opts) do
      case send_to(target, request, ctx, identity, opts) do
        {:ok, _ack} -> {:ok, key}
        {:error, {:cmft_inbound_rejected, _}} -> {:error, :cmft_rejected}
        {:error, _transient} -> {:error, :no_online_cmft_station}
      end
    end
  end

  defp project(request) do
    project_id = request.project_id

    case CmftControl.resolve_cmft_project(request.salix_group_id) do
      {:ok, {:cmft, %{project_id: ^project_id} = ctx}} ->
        if ctx[:cmft_workspace_mode] == "workers_only",
          do: {:error, :dispatch_unavailable},
          else: {:ok, ctx}

      # The Swarm changed mode since CFT allowed the dispatch, or CFT cannot
      # say now: the next attempt asks again.
      _ ->
        {:error, :dispatch_unavailable}
    end
  end

  defp router_identity(%{router_agent_id: router} = ctx, key)
       when is_binary(router) and router != "" do
    {:ok,
     %{
       agent_id: router,
       role: "router",
       cft_session_id: router_session(router),
       name: "Router",
       thread_key: key,
       project_id: ctx.project_id
     }}
  end

  defp router_identity(_ctx, _key), do: {:error, :cmft_router_unavailable}

  # The Router acts in its canonical Session (`CommaWeb.StationMcp` accepts no
  # other for the Router).
  defp router_session(router) do
    with {:ok, agent} <- SalixAgent.AgentControl.get_record(router),
         {:ok, session} <- SalixStore.RuntimeIds.persisted_router_session_id(agent) do
      session
    else
      _ -> "router:" <> router
    end
  rescue
    _ -> "router:" <> router
  end

  # The request's machine. Mapped already: that machine only, when it is
  # reachable now. Not yet: the first online target with quota, bound and
  # mapped before anything is sent. The targets read here are the ones sent
  # to (a workspace target carries its connector run), so one dispatch reads
  # them once.
  defp machine(request, ctx, key, opts) do
    case control().thread_affinity(key, ctx.project_id) do
      {:ok, machine} when is_binary(machine) ->
        online(ctx, machine, CmftTransport.targets(ctx, key, opts))

      {:ok, nil} ->
        case CmftTransport.targets(ctx, key, Keyword.put(opts, :require_quota, true)) do
          [candidate | _] = targets ->
            with :ok <- bind(request, key),
                 {:ok, machine} <- claim(request, ctx, key, candidate) do
              claimed(ctx, key, machine, targets, opts)
            end

          [] ->
            {:error, :no_online_cmft_station}
        end

      _ ->
        {:error, :dispatch_unavailable}
    end
  end

  # A concurrent sender may have claimed a machine that the quota-filtered
  # list left out: read the targets again without the filter for it, so it is
  # judged as a mapped machine is.
  defp claimed(ctx, key, machine, targets, opts) do
    if Enum.any?(targets, &(&1.id == machine)),
      do: online(ctx, machine, targets),
      else: online(ctx, machine, CmftTransport.targets(ctx, key, opts))
  end

  # The claimed machine, when it is reachable now and, for an L4ES station,
  # still holds a hosted Profile that is not rate limited (another station's
  # quota never counts for it). A bound workspace runs on its own credentials.
  defp online(ctx, machine, targets) do
    case Enum.find(targets, &(&1.id == machine)) do
      %{kind: :station} = target -> with_quota(ctx, target)
      %{} = target -> {:ok, target}
      nil -> {:error, :no_online_cmft_station}
    end
  end

  defp with_quota(ctx, %{id: station} = target) do
    case control().eligible_station_ids(ctx.project_id,
           online_station_ids: [station],
           require_quota: true
         ) do
      [^station] -> {:ok, target}
      [] -> {:error, :cmft_profile_unavailable}
      _unreadable -> {:error, :dispatch_unavailable}
    end
  end

  defp bind(request, key) do
    case SwarmTaskRequests.cmft_bind(request, key) do
      :ok -> :ok
      {:error, _} -> {:error, :dispatch_unavailable}
    end
  end

  # The first claim of the thread wins; a concurrent or later sender gets the
  # winner back and sends only there.
  defp claim(request, ctx, key, candidate) do
    case control().claim_request_thread(key, ctx.project_id, ctx.salix_group_id, %{
           conversation_id: request.id,
           machine_id: candidate.id
         }) do
      {:ok, machine} when is_binary(machine) -> {:ok, machine}
      _ -> {:error, :dispatch_unavailable}
    end
  end

  defp send_to(target, request, ctx, identity, opts) do
    claim = %{srq_id: request.id, thread_key: identity.thread_key}

    with {:ok, session_mcp} <- CmftTransport.session_mcp(target, ctx, identity, [], claim) do
      bundle =
        CmftContextBundle.build(identity.agent_id, "router", ctx, target.kind, %{
          session_id: identity.cft_session_id
        })

      frame =
        request
        |> frame(ctx, identity)
        |> Map.merge(bundle)
        |> Map.put("session_mcp", session_mcp)

      CmftTransport.dispatch(target, frame, ctx, opts)
    end
  end

  defp frame(request, ctx, identity) do
    %{
      "type" => "channel_inbound",
      "id" => frame_id(ctx.project_id, identity.thread_key),
      "thread_key" => identity.thread_key,
      "workspace_id" => "",
      "channel" => "cft",
      "title" => (ctx[:project_name] || "Agent Swarm") <> " · " <> request.title,
      "sender" => "Comma request",
      "text" => request_text(request),
      "attachments" => [],
      "outbound_mode" => "mcp_only",
      "metadata" => %{
        "event_kind" => "swarm_task_request",
        "request_id" => request.id,
        "project_id" => ctx.project_id,
        "org_id" => ctx.org_id,
        "group_id" => ctx.salix_group_id,
        "agent_id" => identity.agent_id,
        "cft_session_id" => identity.cft_session_id,
        "role" => "router",
        "conversation_id" => request.id,
        "sender" => %{},
        "trusted_origin" => %{},
        "trusted_attachment_refs" => []
      }
    }
  end

  defp request_text(request) do
    """
    A member of #{request.org_name} sent this Swarm a Task request from Comma.

    Title: #{request.title}

    #{request.content}

    Do the work this thread asks for. When it is done, call task_request.report with request_id #{request.id} and content, the text to share with the requester. That text is all they get, and it can be sent once.
    """
  end

  defp frame_id(project_id, key) do
    "cft_" <>
      (:crypto.hash(:sha256, project_id <> "|" <> key)
       |> Base.encode16(case: :lower)
       |> binary_part(0, 24))
  end

  @doc """
  The mapped machine started work on the request's thread: an open request
  becomes `running`. A draft from another machine or Project changes nothing.
  """
  def started(@prefix <> id = key, project_id, machine_id)
      when is_binary(project_id) and is_binary(machine_id) do
    with {:ok, {:active, ^machine_id}} <- control().swarm_request_binding(project_id, key),
         %Request{project_id: ^project_id} <- SwarmTaskRequests.get(id) do
      SwarmTaskRequests.cmft_running(id, key)
    end

    :ok
  end

  def started(_key, _project_id, _machine_id), do: :ok

  @doc """
  `task_request.report` from a CMFT machine. `ctx` is the verified
  `CommaWeb.StationMcp` identity: `swarm_request` (the token's signed
  `srq_id` and `thread_key`), `machine_id` (its `station_id` or
  `device_id`), `project_id` and `group_id`. Refused (`:forbidden`) unless
  the argument names the signed request, its binding is active on this
  machine and Project, the request is bound to that thread and open, and CFT
  still allows the requester (`SwarmTaskRequestReceipts.verify_requester/1`).
  When the binding or CFT cannot be read now, `:bft_subsystem_unavailable`:
  the same report can be sent again.
  """
  def report(
        %{"request_id" => id, "content" => content},
        %{
          swarm_request: %{srq_id: id, thread_key: key},
          machine_id: machine,
          project_id: project,
          group_id: group
        }
      )
      when is_binary(machine) and is_binary(project) and is_binary(group) do
    with ^key <- thread_key(id),
         {:ok, {:active, ^machine}} <- control().swarm_request_binding(project, key),
         %Request{task_conversation_id: ^key, project_id: ^project, salix_group_id: ^group} =
           request <- SwarmTaskRequests.get(id),
         :ok <- SwarmTaskRequestReceipts.verify_requester(request),
         {:ok, _saved} <-
           SwarmTaskRequests.save_report(
             request,
             content,
             SwarmTaskRequestReceipts.new(%{"id" => id, "notify" => true}),
             complete: key
           ) do
      {:ok, %{"status" => "reported"}}
    else
      {:error, reason}
      when reason in [:forbidden, :bft_subsystem_unavailable, :already_reported, :invalid_report] ->
        {:error, reason}

      {:error, _unreadable} ->
        {:error, :bft_subsystem_unavailable}

      _ ->
        {:error, :forbidden}
    end
  end

  def report(_args, _ctx), do: {:error, :forbidden}

  @doc """
  Reconciles a CMFT request: an ended one leaves reconciliation; an open one
  is kept while its binding is active and its last change is younger than
  the session token's lifetime, cancelled once the binding is gone, and
  failed with `cmft_request_timed_out` after that lifetime. A binding that
  cannot be read returns the error (the job retries); nothing changes.
  """
  def reconcile(%Request{task_conversation_id: @prefix <> _ = key} = request) do
    if SwarmTaskRequests.terminal?(request.status) do
      SwarmTaskRequests.finish_reconciliation(request)
    else
      case control().swarm_request_binding(request.project_id, key) do
        {:ok, {:active, _machine}} ->
          if expired?(request),
            do: SwarmTaskRequests.cmft_settle(request, "failed", "cmft_request_timed_out"),
            else: :ok

        {:ok, :gone} ->
          SwarmTaskRequests.cmft_settle(request, "cancelled", nil)

        {:error, _} = error ->
          error

        _ ->
          {:error, :cft_unavailable}
      end
    end
  end

  defp expired?(%Request{updated_at: %DateTime{} = at}) do
    DateTime.diff(SystemsClock.utc_now(), at, :second) > CmftMcpToken.ttl_seconds()
  end

  defp expired?(_request), do: false

  defp control,
    do: SystemsRuntime.get_env(:comma_web, :cmft_swarm_request_control, CmftControl)
end
