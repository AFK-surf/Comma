defmodule SalixAgent.Tools.CrossSwarmAsk do
  @moduledoc """
  Cross-Swarm ask tools of a `"standard"` CFT Swarm's Router:
  `swarm.list_askable_departments` and `swarm.ask_department`. CFT owns the
  asks (`BridgeForTeams.CrossSwarmAsks`, through the injected
  `:salix_agent, :cross_swarm_ask_mod`, failing closed when unconfigured).

  They are disclosed only to the Router of a Group whose `project_kind` is
  `"standard"` (`SalixAgent.RoundConfig`, `SalixAgent.ToolDisclosure`). Every
  call checks again, from the Group record read now and the turn's sealed
  origins, never from the model:

    * the caller is the Group's Router (`ctx.role`) and the Group is
      `"standard"`: a `"cxo"` or `"privacy"` Group's Router, and any Worker
      (the target Swarm's Task Worker of an ask included), is refused;
    * every input of the turn that asks something (`source_message_ids` less
      the staged `no_wake` context) has a sealed origin naming it, and every
      such origin is a person's own provider message
      (`source_actor_type: "provider_user"`, a `{:provider_user, ...}`
      principal). A schedule, a Loop, a Task's report, a product notice (an
      ask's own answer included), a system post or a bot asks nothing here;
    * while the Group's inbound whitelist is on
      (`inbound_whitelist.restricted`), each such person is in its `members`
      or `lead_principals`.

  So the target Swarm, which answers in a Task and never in a Router turn of
  a person, cannot ask on: an ask never leads to another.

  The asking person and the chat the answer goes to come from the origin of
  one asking input: the only one, or the one `source_message_id` names.
  """

  alias SalixAgent.GroupContext
  alias SalixAgent.Tools.AsyncPolicy

  @auto_wait_seconds AsyncPolicy.normal_tool_auto_wait_seconds()
  @context_keys ~w(connect_id workspace_id channel_id channel_type thread_ts message_ts chat_id
                   chat_type message_id message_thread_id root_message_id conversation_id
                   tenant_key)

  def defs do
    [
      {"swarm.list_askable_departments",
       "List the other department Swarms of this organization that take questions from this Swarm now, with their project_id and name. " <>
         "Only for a person's own message to you; a department not listed cannot be asked.",
       empty_schema(), &__MODULE__.list_departments/2, @auto_wait_seconds,
       [safety: "read", roles: ["router"], runtimes: [:internal]]},
      {"swarm.ask_department",
       "Ask another department's Swarm one question for the person you are answering, when they need what that department knows. " <>
         "Pass the department's project_id from swarm.list_askable_departments and the question in full, complete enough to answer without this chat; " <>
         "leave out what that department need not see. That Swarm answers in its own Task; its lead may review the answer first. " <>
         "The answer comes back to you later in this chat, as a notice: tell the person it was asked and that the answer will follow; do not wait for it. " <>
         "When this turn has messages from more than one chat or person, pass source_message_id of the message you are answering.",
       ask_schema(), &__MODULE__.ask_department/2, @auto_wait_seconds,
       [safety: "write", roles: ["router"], runtimes: [:internal]]}
    ]
  end

  @doc false
  def list_departments(_args, ctx) when is_map(ctx) do
    {group, _people} = admit!("swarm.list_askable_departments", ctx)

    case adapter().targets(%{"tenant_id" => text(ctx[:tenant_id]), "group_id" => group}) do
      {:ok, targets} -> Jason.encode!(%{"departments" => targets})
      {:error, reason} -> raise refusal("swarm.list_askable_departments", reason)
    end
  end

  @doc false
  def ask_department(args, ctx) when is_map(args) and is_map(ctx) do
    target = arg(args, "project_id")
    question = arg(args, "question")
    if target == "", do: raise("'project_id' is required")
    if question == "", do: raise("'question' is required")

    {group, people} = admit!("swarm.ask_department", ctx)
    {principal, origin} = pick("swarm.ask_department", people, arg(args, "source_message_id"))

    request = %{
      "tenant_id" => text(ctx[:tenant_id]),
      "group_id" => group,
      "target_project_id" => target,
      "question" => question,
      "requester_principal" => principal,
      "reply_context" => reply_context(origin)
    }

    case adapter().ask(request) do
      {:ok, result} ->
        Jason.encode!(
          Map.put(
            result,
            "note",
            "Asked. The answer comes back to you in this chat as a notice; tell the person it will follow."
          )
        )

      {:error, reason} ->
        raise refusal("swarm.ask_department", reason)
    end
  end

  @doc """
  Whether `group` is a `"standard"` CFT Swarm's Group: made by CFT
  (`billing_owner.surface` `"bridge"`), and with no `project_kind` or
  `"standard"` (CFT writes the field only for a `"cxo"` or `"privacy"`
  Group). CFT checks the Project again on each call.
  """
  @spec standard_swarm?(term()) :: boolean()
  def standard_swarm?(%{} = group) do
    get_in(group, ["billing_owner", "surface"]) == "bridge" and
      group["project_kind"] in [nil, "standard"]
  end

  def standard_swarm?(_group), do: false

  # ---------------------------------------------------------------------------
  # Admission
  # ---------------------------------------------------------------------------

  defp admit!(tool, ctx) do
    unless role(ctx) == "router", do: raise("#{tool} is only for a Swarm's Router")

    tenant = text(ctx[:tenant_id])
    group_id = text(ctx[:group_id])

    group =
      case GroupContext.get(group_id, tenant) do
        {:ok, group} ->
          if standard_swarm?(group),
            do: group,
            else: raise("#{tool} is not available in this Swarm")

        _error ->
          raise "#{tool} is unavailable: this Swarm could not be read"
      end

    people = asking_people(ctx)

    case people do
      [_ | _] -> :ok
      [] -> raise "#{tool} is only for a person's own message: this turn has no such message"
      :not_people -> raise not_people(tool)
    end

    if whitelist_restricted?(group) do
      keys = listed_keys(group)

      unless Enum.all?(people, fn {_id, principal, _origin} -> principal in keys end),
        do: raise(not_listed(tool))
    end

    {group_id, people}
  end

  defp not_people(tool),
    do:
      "#{tool} is only for a person's own message: this turn also carries input from " <>
        "a schedule, a Task, a notice or a bot; the person can ask again in a message of their own"

  defp not_listed(tool),
    do:
      "#{tool} is only for people on this Swarm's inbound whitelist: someone in this turn is not on it"

  @doc false
  # The one person's message a tool acts for (also `SalixAgent.Tools.OperatorProbation`).
  def pick(_tool, [{_id, principal, origin}], ""), do: {principal, origin}

  def pick(tool, people, "") do
    if people |> Enum.map(&elem(&1, 1)) |> Enum.uniq() |> length() == 1 and
         people |> Enum.map(&chat(elem(&1, 2))) |> Enum.uniq() |> length() == 1 do
      {_id, principal, origin} = List.last(people)
      {principal, origin}
    else
      raise "#{tool}: this turn has messages from more than one person or chat; pass " <>
              "source_message_id of the message you are answering"
    end
  end

  def pick(tool, people, wanted) do
    case Enum.find(people, fn {id, _principal, _origin} -> id == wanted end) do
      {_id, principal, origin} -> {principal, origin}
      nil -> raise "#{tool}: source_message_id is not a message of this turn"
    end
  end

  defp chat(origin) do
    context = origin["provider_context"] || %{}
    {origin["provider"], context["connect_id"], context["chat_id"], context["channel_id"]}
  end

  # `[{source_message_id, encoded principal, origin}]` for every asking input
  # of the turn, `[]` when it has none, or `:not_people` when any of them is
  # not a person's own provider message.
  @doc false
  def asking_people(ctx) do
    context_only = ids(Map.get(ctx, :context_only_source_message_ids))

    asking =
      case Map.fetch(ctx, :source_message_ids) do
        {:ok, ids} -> ids |> ids() |> Enum.reject(&(&1 in context_only))
        :error -> []
      end

    origins = origins(ctx)

    Enum.reduce_while(asking, [], fn id, acc ->
      with %{} = origin <- Enum.find(origins, &(text(&1["source_message_id"]) == id)),
           "provider_user" <- text(origin["source_actor_type"]),
           {:provider_user, _connect, _user} = principal <-
             SalixAgent.Principal.from_origin(origin),
           {:ok, key} <- SalixAgent.Principal.encode(principal) do
        {:cont, [{id, key, origin} | acc]}
      else
        _other -> {:halt, :not_people}
      end
    end)
    |> case do
      :not_people -> :not_people
      people -> Enum.reverse(people)
    end
  end

  defp whitelist_restricted?(group),
    do: match?(%{"restricted" => true}, group["inbound_whitelist"])

  defp listed_keys(group) do
    (List.wrap(get_in(group, ["inbound_whitelist", "members"])) ++
       List.wrap(group["department_principals"]) ++
       List.wrap(group["lead_principals"]))
    |> Enum.filter(&is_binary/1)
  end

  defp reply_context(origin) do
    origin
    |> Map.get("provider_context", %{})
    |> Map.take(@context_keys)
    |> Enum.filter(fn {_key, value} -> is_binary(value) and value != "" end)
    |> Map.new()
    |> Map.put("provider", text(origin["provider"]))
  end

  defp origins(ctx) do
    rest = Map.get(ctx, :trusted_origins) || []
    rest = if is_map(rest), do: Map.values(rest), else: List.wrap(rest)

    [SalixStore.ActingPerson.origin(ctx) | rest]
    |> Enum.filter(&is_map/1)
    |> Enum.uniq()
  end

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  defp refusal(tool, :target_unreachable),
    do: "#{tool} refused (target_unreachable): that department cannot be asked from this Swarm"

  defp refusal(tool, :target_not_accepting),
    do: "#{tool} refused (target_not_accepting): that department does not take questions now"

  defp refusal(tool, :rate_limited),
    do: "#{tool} refused (rate_limited): too many questions to that department; try again later"

  defp refusal(tool, :source_not_eligible),
    do: "#{tool} refused (source_not_eligible): this Swarm cannot ask other departments"

  defp refusal(tool, :invalid_question),
    do:
      "#{tool} refused (invalid_question): the question is empty or longer than 4,000 characters"

  defp refusal(tool, reason), do: "#{tool} failed: #{inspect(reason)}"

  defp adapter do
    case SystemsRuntime.get_env(:salix_agent, :cross_swarm_ask_mod) do
      mod when is_atom(mod) and not is_nil(mod) -> mod
      _ -> raise "cross-department asks are not available here"
    end
  end

  defp role(ctx), do: ctx |> Map.get(:role) |> text()

  defp ids(value) do
    value
    |> List.wrap()
    |> Enum.map(&text/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  defp arg(args, key), do: args |> Map.get(key) |> text()

  defp text(nil), do: ""
  defp text(value) when is_binary(value), do: String.trim(value)
  defp text(value) when is_atom(value), do: value |> Atom.to_string() |> String.trim()
  defp text(_value), do: ""

  defp empty_schema,
    do: %{"type" => "object", "additionalProperties" => false, "properties" => %{}}

  defp ask_schema do
    %{
      "type" => "object",
      "additionalProperties" => false,
      "required" => ["project_id", "question"],
      "properties" => %{
        "project_id" => %{"type" => "string", "minLength" => 1, "maxLength" => 64},
        "question" => %{"type" => "string", "minLength" => 1, "maxLength" => 4_000},
        "source_message_id" => %{"type" => "string", "minLength" => 1, "maxLength" => 256}
      }
    }
  end
end
