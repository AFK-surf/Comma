defmodule SalixAgent.CrossSwarmAskPolicy do
  @moduledoc """
  Fail-closed, read-only tool allowlist for the Worker that answers
  cross-Swarm asks in a target Swarm (`purpose` `cross_swarm_ask_worker`,
  `SalixIM.TaskPlacement.create_cross_swarm_ask_task_conversation/4`,
  `BridgeForTeams.CrossSwarmAsks`).

  The question comes from another Swarm. Before the target's lead sees the
  draft, nothing in the question may make the target change or send
  anything. So the Worker may only:

    * read files it can see (`fs.read_file`, `fs.list_files`,
      `fs.stat_file`, `fs.glob`, `fs.grep`, the Group's skills and `/org`
      mounts included). No web tool: a search or page fetch could carry what
      it read out in a URL or query before the lead sees the draft;
    * answer in a Task it is in (`im_api.internal.send_message`, which takes
      only a Conversation the Agent is a participant of);
    * use `help` and the async tool-call controls.

  Everything else is neither offered nor run: no write or delete of files,
  memory or skills, no message to any chat, no Task, Loop or schedule, no
  sandbox, station or command, no OAuth credential or MCP tool, no
  `swarm.*` tool. The Group's own Task agent and Router are untouched.

  `SalixAgent.RoundConfig` puts the policy on every round of an Agent with
  this purpose, and `SalixAgent.AgentControl` keeps the purpose and the
  settings that widen tools fixed.
  """

  @purpose "cross_swarm_ask_worker"

  @allowed ~w(
    help
    tool_call.get_result
    tool_call.get_status
    tool_call.cancel
    fs.read_file
    fs.list_files
    fs.stat_file
    fs.glob
    fs.grep
    im_api.internal.send_message
  )

  @doc "The purpose that marks a cross-Swarm ask Worker."
  def purpose, do: @purpose

  @doc "Whether `purpose` marks a cross-Swarm ask Worker."
  def ask_worker_purpose?(purpose), do: purpose == @purpose

  @doc "The policy of a round from the Agent's `purpose`."
  @spec resolve(String.t() | nil) :: :ordinary | :read_only
  def resolve(purpose), do: if(purpose == @purpose, do: :read_only, else: :ordinary)

  @doc "The round's context field this policy reads, for the tool disclosure."
  @spec disclosure(atom()) :: map()
  def disclosure(policy), do: %{"cross_swarm_ask_policy" => Atom.to_string(policy)}

  @doc "Whether this round runs under the policy."
  def restricted?(ctx), do: policy(ctx) != :ordinary

  def allowed_tool?(ctx, name) do
    case policy(ctx) do
      :ordinary -> true
      :read_only -> to_string(name || "") in @allowed
      :unresolved -> false
    end
  end

  def allowed_disclosure?(ctx, candidate) when is_map(candidate),
    do: allowed_tool?(ctx, candidate["name"])

  @doc "`:ok`, or `{:error, :blocked}` for a call this round may not make."
  def authorize_call(ctx, name, _args),
    do: if(allowed_tool?(ctx, name), do: :ok, else: {:error, :blocked})

  defp policy(ctx) when is_map(ctx) do
    case value(ctx, :cross_swarm_ask_policy) ||
           nested_value(ctx, :tool_disclosure, :cross_swarm_ask_policy) do
      value when value in [:ordinary, "ordinary", nil] -> :ordinary
      value when value in [:read_only, "read_only"] -> :read_only
      _ -> :unresolved
    end
  end

  defp policy(_ctx), do: :ordinary

  defp value(map, key), do: Map.get(map, key) || Map.get(map, to_string(key))

  defp nested_value(map, parent_key, child_key) do
    case value(map, parent_key) do
      nested when is_map(nested) -> value(nested, child_key)
      _ -> nil
    end
  end
end
