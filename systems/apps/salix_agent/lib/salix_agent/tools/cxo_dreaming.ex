defmodule SalixAgent.Tools.CxoDreaming do
  @moduledoc """
  Dreaming Skill proposal tools of a `"cxo"` Group: `dreaming.propose_skill`
  and `dreaming.list_proposals`.

  Only a Group whose record says `project_kind: "cxo"` carries them
  (`enabled?/2`, checked in `SalixAgent.ToolDisclosure`), and every call
  reads the record again and refuses any other Group, so a `"standard"` or
  `"privacy"` Group neither sees nor runs them.

  CFT decides who acts (`SalixAgent.Ports.CxoDreaming`,
  `BridgeForTeams.DreamingDistillation`):

    * in a round of the Group's Dreaming Worker (role `worker`, purpose
      `cxo_dreaming_worker`, `SalixAgent.CxoDreamingPolicy`), the run's
      owner, while the run is started and its owner is still an
      Organization owner. The run is named by the sealed `conversation_id`
      of the turn's inputs (`run_conversation/1`), never by an argument, and
      CFT checks that it is the run's Task;
    * in any other round, the Router's included, the supervisors who asked
      (`GroupSearch.admit_supervisor!/2`), who must resolve to one live
      Organization owner.

  A proposal is always `"pending"`: it waits for an owner's decision, and
  these tools can neither approve nor deliver it. `evidence_refs` carries
  only opaque Salix ids (`conversation_id`, `group_id`, `message_id`) and
  `occurred_at` times; anything else is refused here before CFT sees it.
  """

  alias SalixAgent.GroupContext
  alias SalixAgent.Ports.CxoDreaming
  alias SalixAgent.Tools.{AsyncPolicy, GroupSearch}
  alias SalixStore.Ids

  @auto_wait_seconds AsyncPolicy.normal_tool_auto_wait_seconds()
  @max_evidence 50
  @evidence_ids %{
    "conversation_id" => &Ids.valid_conversation_id?/1,
    "group_id" => &Ids.valid_group_id?/1,
    "message_id" => &Ids.valid_message_id?/1
  }

  @spec defs() :: [{String.t(), String.t(), (map(), map() -> term()), pos_integer(), keyword()}]
  def defs do
    [
      {"dreaming.propose_skill",
       "Propose a reusable Skill for some of this organization's standard Agent Swarms. " <>
         "The proposal waits for an organization owner's approval; it is never delivered by this call. " <>
         "evidence_refs holds only opaque ids (conversation_id, group_id, message_id) and occurred_at times " <>
         "returned by the cxo.* tools: never a summary, a quote, or words joined by hyphens.",
       &__MODULE__.propose_skill/2, @auto_wait_seconds, [safety: "write"]},
      {"dreaming.list_proposals",
       "List this organization's Dreaming Skill proposals and their status (pending, approved, rejected, revoked), newest first.",
       &__MODULE__.list_proposals/2, @auto_wait_seconds, [safety: "read"]}
    ]
  end

  @doc """
  Whether `group_id` is a `"cxo"` Group. False when no `GroupContext` is
  wired or the record cannot be read.
  """
  @spec enabled?(term(), term()) :: boolean()
  def enabled?(tenant, group) when is_binary(tenant) and is_binary(group) do
    tenant = String.trim(tenant)
    group = String.trim(group)

    with false <- is_nil(SystemsRuntime.get_env(:salix_agent, :group_context_mod)),
         true <- tenant != "" and group != "",
         {:ok, %{"project_kind" => "cxo"}} <- GroupContext.get(group, tenant) do
      true
    else
      _ -> false
    end
  end

  def enabled?(_tenant, _group), do: false

  @doc false
  def propose_skill(args, ctx) when is_map(args) and is_map(ctx) do
    tool = "dreaming.propose_skill"
    cxo_group!(tool, ctx)

    fields = %{
      "skill_name" => arg(args, "skill_name"),
      "skill_description" => arg(args, "skill_description"),
      "skill_body" => arg(args, "skill_body"),
      "target_project_ids" => list(args, "target_project_ids"),
      "evidence_refs" => evidence!(tool, Map.get(args, "evidence_refs", []))
    }

    tool
    |> call(:propose, fields, ctx)
    |> Jason.encode!()
  end

  @doc false
  def list_proposals(args, ctx) when is_map(args) and is_map(ctx) do
    tool = "dreaming.list_proposals"
    cxo_group!(tool, ctx)

    fields =
      %{"status" => arg(args, "status"), "limit" => Map.get(args, "limit")}
      |> Map.reject(fn {_key, value} -> value in [nil, ""] end)

    tool
    |> call(:list_proposals, fields, ctx)
    |> Jason.encode!()
  end

  # A distillation Task's call goes as the run; any other as the supervisors.
  defp call(tool, fun, fields, ctx) do
    base = %{"tenant_id" => text(ctx[:tenant_id]), "group_id" => text(ctx[:group_id])}

    run_result =
      case run_conversation(ctx) do
        nil ->
          {:error, :not_a_dreaming_run}

        conversation_id ->
          apply(CxoDreaming, fun, [
            base
            |> Map.merge(fields)
            |> Map.merge(%{"conversation_id" => conversation_id, "principals" => []})
          ])
      end

    result =
      case run_result do
        {:error, :not_a_dreaming_run} ->
          GroupSearch.admit_supervisor!(tool, ctx)

          apply(CxoDreaming, fun, [
            base
            |> Map.merge(fields)
            |> Map.merge(%{"conversation_id" => nil, "principals" => principals(ctx)})
          ])

        other ->
          other
      end

    case result do
      {:ok, payload} -> payload
      {:error, reason} -> raise format_error(tool, reason)
    end
  end

  @doc """
  For a round of the Group's Dreaming Worker, the Task conversation that
  every input of the turn was sealed in; otherwise nil. A round of any other
  Agent (a Router woken by that Task included) names none, so it never gets
  a run's authority. Only internal deliveries name a conversation; a turn
  that mixes conversations, or has no sealed origin, names none.
  """
  @spec run_conversation(map()) :: String.t() | nil
  def run_conversation(ctx) when is_map(ctx) do
    if dreaming_worker_round?(ctx), do: sealed_conversation(ctx)
  end

  def run_conversation(_ctx), do: nil

  defp dreaming_worker_round?(ctx),
    do: ctx[:role] == "worker" and SalixAgent.CxoDreamingPolicy.restricted?(ctx)

  defp sealed_conversation(ctx) do
    origins = origins(ctx)

    ids =
      origins
      |> Enum.map(&text(&1["conversation_id"]))
      |> Enum.uniq()

    with [_ | _] <- origins,
         true <- Enum.all?(origins, &(&1["provider"] == "internal")),
         [id] when id != "" <- ids do
      id
    else
      _ -> nil
    end
  end

  defp origins(ctx) do
    rest = Map.get(ctx, :trusted_origins) || []
    rest = if is_map(rest), do: Map.values(rest), else: List.wrap(rest)

    [SalixStore.ActingPerson.origin(ctx) | rest]
    |> Enum.filter(&is_map/1)
    |> Enum.uniq()
  end

  defp principals(ctx) do
    for {:provider_user, connect_id, open_id} <- GroupSearch.requesting_people(ctx),
        do: %{"connect_id" => connect_id, "open_id" => open_id}
  end

  defp cxo_group!(tool, ctx) do
    unless enabled?(ctx[:tenant_id], ctx[:group_id]),
      do: raise("#{tool} is only available in this organization's CXO Agent Swarm")

    :ok
  end

  # Only opaque ids and times: a reference that could hold words is refused.
  defp evidence!(tool, refs) when is_list(refs) and length(refs) <= @max_evidence do
    if Enum.all?(refs, &evidence_ref?/1) do
      Enum.map(refs, fn ref -> Map.new(ref, fn {key, value} -> {to_string(key), value} end) end)
    else
      raise "#{tool}: evidence_refs may hold only conversation_id, group_id and message_id " <>
              "values exactly as the cxo.* tools return them, and occurred_at times (ISO 8601); " <>
              "never a summary, a quote or words joined by hyphens"
    end
  end

  defp evidence!(tool, _refs),
    do: raise("#{tool}: evidence_refs must be a list of at most #{@max_evidence} references")

  defp evidence_ref?(ref) when is_map(ref) and map_size(ref) > 0 do
    Enum.all?(ref, fn {key, value} -> evidence_value?(to_string(key), value) end)
  end

  defp evidence_ref?(_ref), do: false

  defp evidence_value?("occurred_at", value) when is_integer(value), do: value >= 0

  defp evidence_value?("occurred_at", value) when is_binary(value),
    do: match?({:ok, _at, _offset}, DateTime.from_iso8601(value))

  defp evidence_value?(key, value) when is_binary(value) do
    case Map.fetch(@evidence_ids, key) do
      {:ok, valid?} -> valid?.(value)
      :error -> false
    end
  end

  defp evidence_value?(_key, _value), do: false

  defp format_error(tool, :org_owner_required),
    do:
      "#{tool} is only for an owner of this organization: the person who asked is not an owner now"

  defp format_error(tool, :proposal_budget_exhausted),
    do: "#{tool}: this distillation run has made all the proposals it may make"

  defp format_error(tool, :run_expired),
    do: "#{tool}: this distillation run has ended"

  defp format_error(tool, :cxo_global_read_off),
    do: "#{tool}: the CXO global read of this organization is off"

  defp format_error(tool, :not_a_cxo_swarm),
    do: "#{tool} is only available in this organization's CXO Agent Swarm"

  defp format_error(tool, reason)
       when reason in [
              :invalid_skill_name,
              :invalid_skill_description,
              :invalid_skill_body,
              :invalid_targets,
              :invalid_evidence_refs
            ],
       do:
         "#{tool}: #{reason |> Atom.to_string() |> String.replace_prefix("invalid_", "")} is not valid " <>
           "(skill_name: lowercase letters, digits and -, at most 64; skill_body: Markdown without frontmatter; " <>
           "target_project_ids: 1 to 20 active standard Agent Swarms of the organization)"

  defp format_error(tool, reason), do: "#{tool} failed: #{inspect(reason)}"

  defp arg(args, key) do
    case Map.get(args, key) do
      value when is_binary(value) -> String.trim(value)
      nil -> ""
      value -> value
    end
  end

  defp list(args, key) do
    case Map.get(args, key) do
      values when is_list(values) -> values
      _other -> []
    end
  end

  defp text(value) when is_binary(value), do: String.trim(value)
  defp text(_value), do: ""
end
