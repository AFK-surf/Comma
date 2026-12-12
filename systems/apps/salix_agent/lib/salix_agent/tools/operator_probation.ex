defmodule SalixAgent.Tools.OperatorProbation do
  @moduledoc """
  `swarm.decide_probation`: an AI colleague's Router records its direct
  lead's decision on its probation (confirm, or extend by some days), which
  the lead gave in a private chat message. CFT owns the profile and decides
  (`BridgeForTeams.Operators.ProbationChat`, through the injected
  `:salix_agent, :operator_probation_mod`, failing closed when unconfigured).

  Disclosed only to the Router of a `"standard"` CFT Swarm whose Group is
  marked `operator` (an AI colleague, `SalixAgent.RoundConfig`). Each call
  checks again, from the turn's sealed origins and never
  from the model:

    * the caller is the Group's Router and the Group is a `"standard"` Swarm
      marked `operator`;
    * every asking input of the turn is a person's own provider message
      (`SalixAgent.Tools.CrossSwarmAsk.asking_people/1`): a schedule, a Task,
      a notice, a bot or a forwarded claim decides nothing;
    * the message it acts for (the only person's, or the one
      `source_message_id` names) is a private chat with the bot: a Slack
      `im`, or a Feishu or Lark `p2p` chat.

  CFT then answers only when that person is the Swarm's direct lead on that
  connect (by the lead's email), and the Swarm is on probation.
  """

  alias SalixAgent.GroupContext
  alias SalixAgent.Tools.{AsyncPolicy, CrossSwarmAsk}

  @tool "swarm.decide_probation"
  @auto_wait_seconds AsyncPolicy.normal_tool_auto_wait_seconds()

  @doc "The tool's name."
  def tool_name, do: @tool

  @doc """
  Whether the Group is an AI colleague's: a `"standard"` CFT Swarm marked
  `operator`. Disclosure (`SalixAgent.RoundConfig`) and each call use this.
  """
  def offered?(%{} = group),
    do: CrossSwarmAsk.standard_swarm?(group) and group["operator"] == true

  def offered?(_group), do: false

  @doc "`offered?/1` for the Group read now; false when it cannot be read."
  def offered_in?(tenant_id, group_id) when is_binary(tenant_id) and is_binary(group_id) do
    case GroupContext.get(group_id, tenant_id) do
      {:ok, group} -> offered?(group)
      _error -> false
    end
  end

  def offered_in?(_tenant_id, _group_id), do: false

  def defs do
    [
      {@tool,
       "Record your direct lead's decision on your probation as an AI colleague: confirm you in the role, or extend the probation by some days. " <>
         "Only for your lead's own private message to you that says so (a question card answer counts); in a group chat, from anyone else, or from a schedule it is refused. " <>
         "When this turn has messages from more than one chat or person, pass source_message_id of your lead's message.",
       schema(), &__MODULE__.decide/2, @auto_wait_seconds,
       [safety: "write", roles: ["router"], runtimes: [:internal]]}
    ]
  end

  @doc false
  def decide(args, ctx) when is_map(args) and is_map(ctx) do
    decision = text(args["decision"])

    unless decision in ["confirm", "extend"],
      do: raise("'decision' must be confirm or extend")

    group_id = admit!(ctx)

    people =
      case CrossSwarmAsk.asking_people(ctx) do
        [_ | _] = people ->
          people

        [] ->
          raise "#{@tool} is only for your lead's own message: this turn has no such message"

        :not_people ->
          raise "#{@tool} is only for your lead's own message: this turn also carries input from a schedule, a Task, a notice or a bot"
      end

    {principal, origin} = CrossSwarmAsk.pick(@tool, people, text(args["source_message_id"]))

    unless private_chat?(origin),
      do: raise("#{@tool} refused (not_private): your lead decides in a private chat with you")

    request = %{
      "tenant_id" => text(ctx[:tenant_id]),
      "group_id" => group_id,
      "requester_principal" => principal,
      "decision" => decision,
      "days" => args["days"]
    }

    case adapter().decide_probation(request) do
      {:ok, result} -> Jason.encode!(result)
      {:error, reason} -> raise refusal(reason)
    end
  end

  defp admit!(ctx) do
    unless text(ctx[:role]) == "router", do: raise("#{@tool} is only for a Swarm's Router")

    group_id = text(ctx[:group_id])

    case GroupContext.get(group_id, text(ctx[:tenant_id])) do
      {:ok, group} ->
        if offered?(group),
          do: group_id,
          else: raise("#{@tool} is not available in this Swarm")

      _error ->
        raise "#{@tool} is unavailable: this Swarm could not be read"
    end
  end

  defp private_chat?(%{"provider" => "slack"} = origin),
    do: text(get_in(origin, ["provider_context", "channel_type"])) == "im"

  defp private_chat?(%{"provider" => provider} = origin) when provider in ["feishu", "lark"],
    do: text(get_in(origin, ["provider_context", "chat_type"])) == "p2p"

  defp private_chat?(_origin), do: false

  defp refusal(:not_lead),
    do: "#{@tool} refused (not_lead): only your direct lead decides your probation"

  defp refusal(:not_on_probation),
    do: "#{@tool} refused (not_on_probation): you are not on probation now"

  defp refusal(:probation_changed),
    do:
      "#{@tool} refused (probation_changed): your probation changed while this was decided; tell your lead what it is now and ask again if they still want this"

  defp refusal(:invalid_days),
    do: "#{@tool} refused (invalid_days): extend takes days from 1 to 90"

  defp refusal(reason), do: "#{@tool} failed: #{inspect(reason)}"

  defp adapter do
    case SystemsRuntime.get_env(:salix_agent, :operator_probation_mod) do
      mod when is_atom(mod) and not is_nil(mod) -> mod
      _ -> raise "#{@tool} is not available here"
    end
  end

  defp text(nil), do: ""
  defp text(value) when is_binary(value), do: String.trim(value)
  defp text(value) when is_atom(value), do: value |> Atom.to_string() |> String.trim()
  defp text(_value), do: ""

  defp schema do
    %{
      "type" => "object",
      "additionalProperties" => false,
      "required" => ["decision"],
      "properties" => %{
        "decision" => %{"type" => "string", "enum" => ["confirm", "extend"]},
        "days" => %{
          "type" => "integer",
          "minimum" => 1,
          "maximum" => 90,
          "description" => "With extend: the new probation length in days, counted from now."
        },
        "source_message_id" => %{"type" => "string", "minLength" => 1, "maxLength" => 256}
      }
    }
  end
end
