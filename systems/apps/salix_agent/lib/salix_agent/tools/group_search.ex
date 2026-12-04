defmodule SalixAgent.Tools.GroupSearch do
  @moduledoc """
  Cross-Group conversation search and read tools: `group.search_conversations`
  and `group.read_conversation`.

  Visibility is gated on the caller Group's control record (`search_group_ids`,
  configured via `Salix.Control.Groups` and checked in
  `SalixAgent.ToolDisclosure`). A Group with no authorized target Groups never
  carries these tools in its session disclosure.

  Only a supervisor of the caller Group (`ifc.supervisors`, set on the Data
  policy page) may have the agent search or read, directly or through a
  schedule or Loop they created. Every call checks that each input of the turn
  that asks something (`source_message_ids` less the staged `no_wake` context in
  `context_only_source_message_ids`) has a sealed origin naming it, and that
  every origin's person (`SalixAgent.Principal.from_origin/1`; a schedule's or
  Loop's sealed creator) is a current supervisor, and in a `"cxo"` Group also
  an Organization owner now (in its `inbound_whitelist.members`, written only
  by the CFT owner sync). Staged context (a
  context-only Telegram or API message the agent overhears) asks nothing, so it
  names no requester, as it would not once an earlier turn had taken it in.
  A turn with an asking input that has no sealed origin, with anyone else's
  request, an automation whose creator is not a supervisor, or a Group record
  that cannot be read is refused, and the refusal says which.

  Execution dispatches through `SalixAgent.GroupRuntime` to
  `SalixIM.GroupConversationSearch`.
  """

  alias SalixAgent.{GroupContext, GroupRuntime}
  alias SalixAgent.Tools.AsyncPolicy

  @auto_wait_seconds AsyncPolicy.normal_tool_auto_wait_seconds()
  @read_opts [safety: "read"]

  @spec defs() :: [{String.t(), String.t(), (map(), map() -> term()), pos_integer(), keyword()}]
  def defs do
    [
      {"group.search_conversations",
       "Search Task conversations and non-private IM group chats across other authorized Groups in this tenant. " <>
         "Omit group_ids to search all authorized Groups in one call, or pass a subset of authorized group_ids. " <>
         "Returns hits with hit_id, group_id, group_name, source, snippet and timestamp; pass hit_id to group.read_conversation for full context. " <>
         "Only this group's supervisors may ask for it; tell anyone else it is for supervisors only.",
       &__MODULE__.search_conversations/2, @auto_wait_seconds, @read_opts},
      {"group.read_conversation",
       "Read a bounded window of visible messages for one hit_id returned by group.search_conversations, re-verifying current Group search authorization.",
       &__MODULE__.read_conversation/2, @auto_wait_seconds, @read_opts}
    ]
  end

  @doc "Normalized `search_group_ids` on a Salix Group control record."
  @spec search_group_ids(map()) :: [String.t()]
  def search_group_ids(group_record) when is_map(group_record) do
    group_record["search_group_ids"]
    |> List.wrap()
    |> Enum.filter(&is_binary/1)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  def search_group_ids(_group_record), do: []

  @doc """
  The target Groups `group_id` may search, as `[{group_id, name}]` in
  `search_group_ids` order: those that still exist in the Tenant (the same
  rule as `SalixIM.GroupConversationSearch.authorized_groups/1`).

  `:unknown` when no `GroupContext` is wired or the caller's record cannot be
  read for a reason other than its absence; `[]` when it has none.
  """
  @spec authorized_targets(String.t(), String.t()) :: [{String.t(), String.t()}] | :unknown
  def authorized_targets(tenant, group) when is_binary(tenant) and is_binary(group) do
    cond do
      is_nil(SystemsRuntime.get_env(:salix_agent, :group_context_mod)) ->
        :unknown

      tenant == "" or group == "" ->
        :unknown

      true ->
        case GroupContext.get(group, tenant) do
          {:ok, record} ->
            record
            |> search_group_ids()
            |> Enum.reject(&(&1 == group))
            |> Enum.flat_map(&authorized_target(&1, tenant))

          {:error, :not_found} ->
            []

          _other ->
            :unknown
        end
    end
  end

  def authorized_targets(_tenant, _group), do: :unknown

  defp authorized_target(target_id, tenant) do
    case GroupContext.get(target_id, tenant) do
      {:ok, %{} = target} ->
        [{target_id, target_name(target, target_id)}]

      _gone ->
        []
    end
  end

  defp target_name(target, target_id) do
    case target["name"] do
      name when is_binary(name) ->
        if String.trim(name) == "", do: target_id, else: String.trim(name)

      _ ->
        target_id
    end
  end

  @doc """
  What the `group.*` disclosure of `group_id` depends on: its authorized
  targets with their names. A round snapshot built for another fingerprint is
  rebuilt (`SalixAgent.RoundConfig`).
  """
  @spec disclosure_fingerprint(term(), term()) :: [{String.t(), String.t()}] | :unknown
  def disclosure_fingerprint(tenant, group), do: authorized_targets(text(tenant), text(group))

  @doc """
  Appends the caller Group's authorized target `group_id` and `name` list to
  `group.search_conversations` when a `GroupContext` is wired.
  """
  @spec describe(map(), map()) :: map()
  def describe(%{"name" => "group.search_conversations"} = candidate, ctx) when is_map(ctx) do
    case authorized_targets(ctx_string(ctx, :tenant_id), ctx_string(ctx, :group_id)) do
      [_ | _] = targets ->
        note =
          "Authorized target groups: " <>
            Enum.map_join(targets, ", ", fn {id, name} -> "#{name} (#{id})" end) <> "."

        candidate
        |> Map.update("summary", note, &(&1 <> " " <> note))
        |> Map.update("manual", note, &(&1 <> " " <> note))

      _none ->
        candidate
    end
  end

  def describe(candidate, _ctx), do: candidate

  defp text(nil), do: ""
  defp text(value) when is_binary(value), do: String.trim(value)
  defp text(value), do: value |> to_string() |> String.trim()

  defp ctx_string(ctx, key) do
    ctx
    |> Map.get(key, Map.get(ctx, Atom.to_string(key), ""))
    |> to_string()
    |> String.trim()
  end

  @doc false
  def search_conversations(args, ctx) when is_map(args) and is_map(ctx) do
    query = arg(args, "query")
    if query == "", do: raise("'query' is required")
    admit!("group.search_conversations", ctx)

    case GroupRuntime.call(
           ctx.agent_id,
           :group_conversation_search_mod,
           :group_search_not_configured,
           :search,
           [args]
         ) do
      {:ok, payload} ->
        Jason.encode!(payload)

      {:error, reason} ->
        raise format_error("group.search_conversations", reason)
    end
  end

  @doc false
  def read_conversation(args, ctx) when is_map(args) and is_map(ctx) do
    hit_id = arg(args, "hit_id")
    if hit_id == "", do: raise("'hit_id' is required")
    admit!("group.read_conversation", ctx)

    case GroupRuntime.call(
           ctx.agent_id,
           :group_conversation_search_mod,
           :group_search_not_configured,
           :read,
           [args]
         ) do
      {:ok, payload} ->
        Jason.encode!(payload)

      {:error, reason} ->
        raise format_error("group.read_conversation", reason)
    end
  end

  # Every input of the turn that asks something must be attributable to one of
  # the caller Group's supervisors: each such source id needs a sealed origin
  # naming it, and every origin of those inputs must name a supervisor, a
  # schedule or Loop acting for its creator. Staged `no_wake` context that rode
  # in with the activation (`context_only_source_message_ids`: a context-only
  # Telegram or API message, a context note) asks nothing and names no
  # requester. An asking input with no sealed origin (a system post, a member's
  # message batched with a supervisor's) leaves its id uncovered and refuses
  # the call. Checked on every call, so removing a supervisor takes effect at
  # once.
  #
  # In a `"cxo"` Group every such tool (`group.*`, `cxo.*`, `dreaming.*`) also
  # needs each requester in the Group's `inbound_whitelist.members`: there
  # only the CFT owner sync writes it, with the Organization owners as they
  # are now (`BridgeForTeams.InboundPrincipals`). A supervisor who is no owner
  # any more, and a schedule or Loop they made, is refused at once, though the
  # Supervisors list still names them.
  @doc false
  def admit_supervisor!(tool, ctx), do: admit!(tool, ctx)

  defp admit!(tool, ctx) do
    case supervisor_requesters(ctx) do
      :ok ->
        :ok

      :not_supervisor ->
        raise "#{tool} is only for this group's supervisors: the person who asked is not on " <>
                "this group's Supervisors list (Data policy page)"

      :not_owner ->
        raise "#{tool} is only for this group's supervisors who own the organization now: " <>
                "the person who asked, or who made this schedule or Loop, is not an " <>
                "Organization owner any more"

      :other_requester ->
        raise "#{tool} is only for this group's supervisors: this turn also carries a request " <>
                "from someone who is not a supervisor, or from nobody; the supervisor can ask " <>
                "again in a message of their own"

      :unavailable ->
        raise "#{tool} is unavailable: this group's supervisors could not be read"
    end
  end

  @doc """
  The people who asked for the turn (provider users, or the provider user
  who created the schedule or Loop that fired), one per asking input. Call
  it after `admit_supervisor!/2`, which checks that each is a supervisor.
  """
  @spec requesting_people(map()) :: [{:provider_user, String.t(), String.t()}]
  def requesting_people(ctx) do
    context_only = context_only_ids(ctx)

    ctx
    |> origins()
    |> Enum.reject(&context_only?(&1, ctx, context_only))
    |> Enum.map(&(&1 |> SalixAgent.Principal.from_origin() |> person()))
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  defp supervisor_requesters(ctx) do
    context_only = context_only_ids(ctx)
    origins = ctx |> origins() |> Enum.reject(&context_only?(&1, ctx, context_only))
    principals = Enum.map(origins, &(&1 |> SalixAgent.Principal.from_origin() |> person()))
    attributed? = covered?(ctx, origins, context_only) and Enum.all?(principals, &(&1 != nil))

    case GroupContext.get(ctx_string(ctx, :group_id), ctx_string(ctx, :tenant_id)) do
      {:ok, group} ->
        supervisors =
          case group do
            %{"ifc" => %{"supervisors" => keys}} when is_list(keys) -> keys
            _group -> []
          end

        supervisor? = &(&1 != nil and SalixAgent.Principal.encode!(&1) in supervisors)

        owner? =
          &(group["project_kind"] != "cxo" or
              SalixAgent.Principal.encode!(&1) in owner_keys(group))

        cond do
          attributed? and Enum.all?(principals, supervisor?) and Enum.all?(principals, owner?) ->
            :ok

          attributed? and Enum.all?(principals, supervisor?) ->
            :not_owner

          # A supervisor asked, but another request rode in with theirs.
          Enum.any?(principals, supervisor?) ->
            :other_requester

          true ->
            :not_supervisor
        end

      _error ->
        :unavailable
    end
  end

  defp owner_keys(%{"inbound_whitelist" => %{"members" => keys}}) when is_list(keys), do: keys
  defp owner_keys(_group), do: []

  defp context_only_ids(ctx) do
    ctx
    |> Map.get(:context_only_source_message_ids)
    |> List.wrap()
    |> Enum.map(&text/1)
    |> Enum.reject(&(&1 == ""))
  end

  # An origin that names staged context and none of the turn's asking inputs.
  defp context_only?(_origin, _ctx, []), do: false

  defp context_only?(origin, ctx, context_only) do
    Enum.any?(context_only, &names?(origin, &1)) and
      not Enum.any?(asking_ids(ctx, context_only), &names?(origin, &1))
  end

  defp asking_ids(ctx, context_only) do
    case Map.fetch(ctx, :source_message_ids) do
      {:ok, ids} ->
        ids
        |> List.wrap()
        |> Enum.map(&text/1)
        |> Enum.reject(&(&1 == "" or &1 in context_only))
        |> Enum.uniq()

      :error ->
        []
    end
  end

  # A round (`SalixAgent.Round`, `SalixAgent.SessionToolExecution`) names the
  # turn's inputs in `source_message_ids`; each needs an origin sealed for it.
  # A station Task's call (`SalixAgent.StationToolCalls`) has no Session: its
  # one input is the call itself, sealed with the Task requester's origin.
  defp covered?(ctx, origins, context_only) do
    case Map.fetch(ctx, :source_message_ids) do
      {:ok, _ids} ->
        ids = asking_ids(ctx, context_only)
        ids != [] and Enum.all?(ids, fn id -> Enum.any?(origins, &names?(&1, id)) end)

      :error ->
        match?([_], origins) and SalixStore.ActingPerson.origin(ctx) in origins
    end
  end

  # The person a principal speaks for: a provider user, or the provider user
  # who created the schedule or Loop (`{:schedule, id, creator}`), whose
  # authority it carries.
  defp person({:provider_user, _connect_id, _user} = principal), do: principal
  defp person({:schedule, _id, {:provider_user, _, _} = creator}), do: creator
  defp person(_principal), do: nil

  # An origin names its input by `source_message_id`. A schedule fire
  # (`SalixCluster.Schedules`, `schedule:<id>:<at>`) and a Loop notification
  # (`SalixAgent.Loops.Capabilities`, `loop:<id>:<dedup>`) are delivered under
  # an id their sealed origin's `schedule_id` or `loop_id` names.
  defp names?(origin, id) do
    cond do
      text(origin["source_message_id"]) == id -> true
      origin["provider"] == "schedule" -> prefixed?(id, "schedule:", origin["schedule_id"])
      origin["provider"] == "loop" -> prefixed?(id, "loop:", origin["loop_id"])
      true -> false
    end
  end

  defp prefixed?(id, kind, owner) do
    owner = text(owner)
    owner != "" and String.starts_with?(id, kind <> owner <> ":")
  end

  defp origins(ctx) do
    rest = Map.get(ctx, :trusted_origins) || []
    rest = if is_map(rest), do: Map.values(rest), else: List.wrap(rest)

    [SalixStore.ActingPerson.origin(ctx) | rest]
    |> Enum.filter(&is_map/1)
    |> Enum.uniq()
  end

  defp format_error(tool, :no_authorized_groups),
    do: "#{tool} is not available: no target groups are authorized for this group"

  defp format_error(tool, :unauthorized_group),
    do: "#{tool}: one or more requested group_ids are not authorized for this group"

  defp format_error(tool, :invalid_hit_id),
    do: "#{tool}: invalid hit_id"

  defp format_error(tool, :conversation_not_accessible),
    do: "#{tool}: target conversation is not accessible"

  defp format_error(_tool, :query_required),
    do: "'query' is required"

  defp format_error(tool, :search_timeout),
    do: "#{tool} timed out; narrow the query or specify group_ids"

  defp format_error(tool, reason),
    do: "#{tool} failed: #{inspect(reason)}"

  defp arg(args, key) do
    args
    |> Map.get(key, Map.get(args, String.to_atom(key), ""))
    |> to_string()
    |> String.trim()
  end
end
