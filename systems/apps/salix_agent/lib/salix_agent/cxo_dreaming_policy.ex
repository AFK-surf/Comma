defmodule SalixAgent.CxoDreamingPolicy do
  @moduledoc """
  Fail-closed tool allowlist for the Worker that runs the offline Dreaming
  distillation Tasks of a `"cxo"` Group (`purpose` `cxo_dreaming_worker`,
  `SalixIM.TaskPlacement.create_cxo_dreaming_task_conversation/4`,
  `BridgeForTeams.DreamingDistillation`).

  The Worker reads the organization's Tasks of one time window and proposes
  Skills that wait for an owner's decision. It may only:

    * read through the CXO global read (`cxo.list_tasks`, `cxo.read_task`),
      within its run's window and read budget;
    * propose and list proposals (`dreaming.propose_skill`,
      `dreaming.list_proposals`);
    * answer in a Task it is in (`im_api.internal.send_message`, which takes
      only a Conversation the Agent is a participant of);
    * use `help` and the async tool-call controls.

  Everything else is neither offered nor run: no web tool (a search or page
  fetch could carry what it read out in a URL or query), no write or delete
  of files, memory or skills, no message to any chat, no Task, Loop or
  schedule, no sandbox, station or command, no OAuth credential or MCP tool.
  The Group's own Task agent and Router are untouched.

  `SalixAgent.RoundConfig` puts the policy on every round of an Agent with
  this purpose, and `SalixAgent.AgentControl` keeps the purpose and the
  settings that widen tools fixed. A run's authority
  (`SalixAgent.Tools.CxoDreaming.run_conversation/1`) is given only to a
  round under this policy.
  """

  @purpose "cxo_dreaming_worker"

  @allowed ~w(
    help
    tool_call.get_result
    tool_call.get_status
    tool_call.cancel
    cxo.list_tasks
    cxo.read_task
    dreaming.propose_skill
    dreaming.list_proposals
    im_api.internal.send_message
  )

  @doc "The purpose that marks a Dreaming distillation Worker."
  def purpose, do: @purpose

  @doc "Whether `purpose` marks a Dreaming distillation Worker."
  def dreaming_worker_purpose?(purpose), do: purpose == @purpose

  @doc "The policy of a round from the Agent's `purpose`."
  @spec resolve(String.t() | nil) :: :ordinary | :read_only
  def resolve(purpose), do: if(purpose == @purpose, do: :read_only, else: :ordinary)

  @doc "The round's context field this policy reads, for the tool disclosure."
  @spec disclosure(atom()) :: map()
  def disclosure(policy), do: %{"cxo_dreaming_policy" => Atom.to_string(policy)}

  @doc "Whether this round is a Dreaming distillation Worker's round."
  def restricted?(ctx), do: policy(ctx) == :read_only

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
    case value(ctx, :cxo_dreaming_policy) ||
           nested_value(ctx, :tool_disclosure, :cxo_dreaming_policy) do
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
