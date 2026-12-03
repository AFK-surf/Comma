defmodule CommaWeb.CmftDispatchWorker do
  @moduledoc """
  Durable retry of a CMFT v2 dispatch that found no target to take it: every
  eligible station and the bound workspace were offline, disconnected or
  timed out. The delivery itself is already committed (`no_wake`) in the
  agent's Salix Session, so the cloud LLM never answers it; this job owns
  bringing it to the Swarm's CMFT machine.

  Each attempt resolves the Project again and walks its current targets with
  session affinity first (`CommaWeb.CmftTransport.targets/3`), so a frame
  moves to another online station of the group when its last one stays away.
  Backoff is exponential (5 s doubling, capped at 5 minutes) for at most 40
  attempts, about three hours. One job exists per frame id (the dispatch
  dedupe id); the station also deduplicates by that id, so a frame delivered
  twice runs once.

  Job args hold the frame without its `session_mcp` (a credential): the
  context bundle and MCP access are built again at send time. Each attempt
  first checks that the agent still runs on CMFT (Project in `"cmft"` mode,
  Router not kept in the cloud by `workers_only`, Worker live and without its
  own station binding); if not, or if a target refuses the frame itself, the
  job is cancelled rather than retried.
  """

  use Oban.Worker,
    queue: :cmft_dispatch,
    max_attempts: 40,
    unique: [
      period: 86_400,
      keys: [:dedupe_id],
      states: :incomplete
    ]

  alias Comma.Ports.CmftControl
  alias CommaWeb.ChannelBridge

  @max_backoff_seconds 300

  @doc "Queues `frame` for `identity` of the Project."
  def enqueue(project_ctx, identity, %{"id" => dedupe_id} = frame, reason) do
    args = %{
      "dedupe_id" => dedupe_id,
      "group_id" => project_ctx.salix_group_id,
      "project_id" => project_ctx.project_id,
      "agent_id" => identity.agent_id,
      "role" => identity.role,
      "cft_session_id" => identity.cft_session_id,
      "name" => identity[:name],
      "thread_key" => identity.thread_key,
      "frame" => Map.drop(frame, ["session_mcp"]),
      "first_error" => format_reason(reason)
    }

    Oban.insert(Comma.Oban, new(args))
  rescue
    error -> {:error, {:cmft_queue_unavailable, Exception.message(error)}}
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}) do
    if triage_investigation_frame?(args["frame"]) do
      {:cancel, :triage_runs_in_cloud}
    else
      do_perform(args)
    end
  end

  defp do_perform(args) do
    expected_project = args["project_id"]

    with {:ok, {:cmft, %{project_id: ^expected_project} = ctx}} <-
           CmftControl.resolve_cmft_project(args["group_id"]),
         {:ok, identity} <-
           ChannelBridge.current_identity(args["agent_id"], ctx, args["cft_session_id"]) do
      identity = Map.put(identity, :name, args["name"] || identity[:name])

      case ChannelBridge.forward(ctx, identity, args["frame"], queue_on_transient: false) do
        {:ok, _ack} ->
          :ok

        # The target refused the frame itself: sending it again changes nothing.
        {:error, {:cmft_inbound_rejected, _} = reason} ->
          {:cancel, format_reason(reason)}

        {:error, reason} ->
          {:error, format_reason(reason)}
      end
    else
      # The agent no longer runs here: the Swarm left `"cmft"`, a
      # `workers_only` workspace keeps the Router in the cloud, or the Worker
      # was archived or bound to its own station.
      {:ok, _not_cmft} -> {:cancel, :project_not_cmft}
      :passthrough -> {:cancel, :agent_not_on_cmft}
      {:error, reason} -> {:error, format_reason(reason)}
    end
  end

  @impl Oban.Worker
  def backoff(%Oban.Job{attempt: attempt}) do
    min(5 * Integer.pow(2, max(attempt - 1, 0)), @max_backoff_seconds)
  end

  defp triage_investigation_frame?(%{"metadata" => %{"trusted_origin" => origin}})
       when is_map(origin),
       do: is_map(origin["triage_investigation"])

  defp triage_investigation_frame?(_frame), do: false

  defp format_reason(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp format_reason(reason) when is_binary(reason), do: reason

  defp format_reason({:cmft_inbound_rejected, why}),
    do: "cmft_inbound_rejected:" <> format_reason(why)

  defp format_reason(reason), do: inspect(reason)
end
