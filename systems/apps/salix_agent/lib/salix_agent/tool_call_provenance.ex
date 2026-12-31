defmodule SalixAgent.ToolCallProvenance do
  @moduledoc false

  require SalixAgent.InternalSession

  alias SalixAgent.InternalSession

  # Modeled in tla/salix/TriageRouterHandoff.tla. A model-authored locator
  # selects one already admitted source; it never creates source authority.
  @task_create "im_api.internal.task.create"
  @schedule_create "schedule.create"
  @send_message "im_api.internal.send_message"

  def select(call, context) do
    # The reply binding a call was admitted with travels with its own context.
    context = Map.put(context, :terminal_reply_binding, call[:terminal_reply])

    case bind_person(call, context) do
      {:ok, context} -> select_bound(call, context)
      {:error, _reason} = error -> error
    end
  end

  @doc """
  The person a call acts for. An activation holds every queued input, so it can
  hold several people. A call acts for the person its `call` envelope names
  (`source_message_id`), for the person whose place a send goes to, or for the
  only person of the activation. Otherwise it acts for nobody: no call borrows
  another person's identity, credentials, ownership or authority by default.
  """
  def bind_person(call, context) do
    # A call nested in a bound call (a `script.run` host call) acts for whom
    # the outer call acts for: it is never inferred again.
    bound =
      if Map.get(context, :acting_bound) == true,
        do: {:ok, context},
        else: bind_fresh(call, context)

    with {:ok, context} <- bound,
         :ok <- require_person(call, context) do
      {:ok, Map.put(context, :acting_bound, true)}
    end
  end

  # A tool that acts as a person (their credentials, devices, calendar, or a
  # schedule, Loop, Task or app they create and own) never runs for nobody in
  # particular: several people wait and the call must name one. It never falls
  # back to a group's enroller or an owner-less creation.
  defp require_person(call, context) do
    if SalixStore.ActingPerson.unnamed?(context) and person_bound?(call),
      do: {:error, "acting_source_required"},
      else: :ok
  end

  @person_bound_prefixes ~w(oauth. device. calendar.)
  @person_bound_tools ~w(loop.create im_api.internal.apps.create)

  defp task_own_work?(call) do
    value(call, :name) == @task_create and value(value(call, :args) || %{}, :own_work) == true
  end

  defp schedule_own_work?(call) do
    value(call, :name) == @schedule_create and value(value(call, :args) || %{}, :own_work) == true
  end

  defp person_bound?(call) do
    name = to_string(value(call, :name) || "")
    args = value(call, :args) || %{}

    cond do
      name == @task_create ->
        not present?(value(args, :source_message_id)) and value(args, :own_work) != true

      name == @schedule_create ->
        value(args, :own_work) != true

      name in @person_bound_tools ->
        true

      true ->
        Enum.any?(@person_bound_prefixes, &String.starts_with?(name, &1))
    end
  end

  defp bind_fresh(call, context) do
    people = context |> origins() |> Enum.filter(&person?/1)

    # A Task names its person's request in its own parameters too; any other
    # source it names is checked by `select_bound`.
    task_source =
      if value(call, :name) == @task_create,
        do: value(value(call, :args) || %{}, :source_message_id)

    task_person =
      if task_source in source_ids(context) and
           Enum.count(people, &(&1["source_message_id"] == task_source)) == 1,
         do: task_source

    named = value(call, :acting_source_message_id) || task_person

    cond do
      present?(named) ->
        case Enum.filter(people, &(&1["source_message_id"] == named)) do
          [origin] -> {:ok, select_origin(context, origin, named)}
          [] -> {:error, "acting_source_unknown"}
          _ -> {:error, "acting_source_ambiguous"}
        end

      # An `own_work: true` Task or schedule belongs to no waiting person: clear
      # person origins and bind `:none` so neither Salix internal turns
      # (`:unnamed`) nor CMFT turns fail or leak a person's requester identity
      # onto Router-owned work.
      task_own_work?(call) or schedule_own_work?(call) ->
        {:ok, context |> nobody(people, :none) |> Map.delete(:reply_origin)}

      # A caller that bound the requester itself (the CMFT gateway's signed
      # dispatch token, `SessionToolExecution.bind_requester/3`) decides the
      # person; bound to nobody, the call carries no person's origin.
      # When several people wait in the bound set (`:unnamed`) or across
      # `_meta` for an unnamed Task, keep `:unnamed` so person-bound tools fail
      # closed as in a Router round.
      Map.has_key?(context, :requester_source_message_ids) ->
        cond do
          SalixStore.ActingPerson.get(context) == :unnamed ->
            {:ok, nobody(context, people, :unnamed)}

          value(call, :name) == @task_create and person_bound?(call) and
              distinct_people(people) > 1 ->
            {:ok, nobody(context, people, :unnamed)}

          match?(
            {kind, _, _} when kind in [:person, :source],
            SalixStore.ActingPerson.get(context)
          ) ->
            {:ok, context}

          true ->
            {:ok, nobody(context, people, :none)}
        end

      distinct_people(people) <= 1 ->
        {:ok, put_acting(context, activation_acting(people, origins(context)))}

      true ->
        case answered_person(call, context, people) do
          %{} = origin ->
            {:ok, select_origin(context, origin, origin["source_message_id"])}

          nil ->
            {:ok, nobody(context, people, :unnamed)}
        end
    end
  end

  # A call bound to nobody carries no person: not the last one, not any. Only
  # the activation's non-person origins (bots, apps, schedules) stay.
  defp nobody(context, people, acting) do
    person_sources = MapSet.new(people, & &1["source_message_id"])
    others = context |> origins() |> Enum.reject(&person?/1)

    context
    |> Map.put_new(:activation_source_message_ids, source_ids(context))
    |> Map.put(:trusted_origins, others)
    |> Map.put(
      :source_message_ids,
      Enum.reject(source_ids(context), &MapSet.member?(person_sources, &1))
    )
    |> put_acting(acting)
  end

  @doc """
  The binding of an activation before a call names anyone: its one person; its
  one non-person source when nobody waits (`{:source, ...}`: no identity);
  `:unnamed` when several people wait; else `:none`.
  """
  def activation_acting(origins) when is_list(origins),
    do: activation_acting(Enum.filter(origins, &person?/1), origins)

  def activation_acting(people, origins) do
    case Enum.uniq_by(people, &person_key/1) do
      [_one] ->
        origin = List.last(people)
        {:person, origin, origin["source_message_id"]}

      [] ->
        sources = Enum.filter(origins, &is_map/1)

        case Enum.uniq_by(sources, &source_key/1) do
          [_one] ->
            origin = List.last(sources)
            {kind_of(origin), origin, origin["source_message_id"]}

          _ ->
            :none
        end

      _ ->
        :unnamed
    end
  end

  @doc """
  Records who a call acts for (`SalixStore.ActingPerson`). The only writer of
  `:acting`; every entry point that binds a caller goes through it.
  """
  def put_acting(context, acting) do
    context
    |> Map.drop([:trusted_origin, "trusted_origin", :source_message_id, "source_message_id"])
    |> Map.drop([:acting_person, :acting_bound])
    |> Map.put(:acting, acting)
  end

  @doc "Binds a context to `origin`, a person's or a non-person source's."
  def act_for(context, origin, source \\ nil)

  def act_for(context, %{} = origin, source) do
    put_acting(context, {kind_of(origin), origin, source || origin["source_message_id"]})
  end

  def act_for(context, _nobody, _source), do: put_acting(context, :none)

  # A person's own origin, or a schedule, Loop or station acting for the person
  # who delegated it (`Principal` `{:schedule, _, person}`), binds a person.
  # Any other source (a bot, an app, a Worker or Triage report, a Task
  # command) is no person's identity.
  defp kind_of(origin) do
    if person?(origin) or delegated_person?(origin), do: :person, else: :source
  end

  defp delegated_person?(origin) do
    case SalixAgent.Principal.from_origin(origin) do
      {:schedule, _id, {:provider_user, _, _}} -> true
      {:schedule, _id, {:comma_user, _}} -> true
      _ -> false
    end
  end

  defp person_key(origin),
    do: SalixAgent.Principal.from_origin(origin) || origin["source_message_id"]

  # Only a complete conversation and sender identify a repeat source. Keep the
  # recipient, sealed principal, grants and any unknown scope fields in the key.
  @source_scope ~w(provider agent_group_id conversation_kind conversation_id)
  @message_fields ~w(source_message_id message_id message_seq source_sent_at_ms created_at
                     voice_turn_seq voice_active_app session_retention min_tier preset_reflection)

  defp source_key(origin) do
    sender? =
      (present?(origin["source_actor_type"]) and present?(origin["source_participant_id"])) or
        (present?(origin["actor_type"]) and present?(origin["actor_id"]))

    cond do
      sender? and Enum.all?(@source_scope, &present?(origin[&1])) and kind_of(origin) == :source ->
        Map.drop(origin, @message_fields)

      home_widget_refresh_origin?(origin) ->
        home_widget_refresh_key(origin)

      true ->
        origin
    end
  end

  # Concurrent `home_widget_refresh` triggers by the same person carry distinct
  # `schedule_id` / `target_widget_id` values. Coalesce them under that person's
  # delegated identity while keeping all remaining authority and scope fields
  # identical; non-widget schedules, station schedules, Loops, creator-less
  # schedules, and mixed/mismatched origins stay fail-closed.
  defp home_widget_refresh_origin?(origin) when is_map(origin) do
    origin["provider"] == "schedule" and
      origin["home_widget_refresh"] == true and
      present?(origin["target_widget_id"]) and
      not present?(origin["device_id"]) and
      case SalixAgent.Principal.from_origin(origin) do
        {:schedule, "widget_refresh:" <> widget_part, {:comma_user, _}} ->
          present?(widget_part) and not String.starts_with?(widget_part, "station:")

        {:schedule, "widget_refresh:" <> widget_part, {:provider_user, _, _}} ->
          present?(widget_part) and not String.starts_with?(widget_part, "station:")

        _ ->
          false
      end
  end

  defp home_widget_refresh_origin?(_origin), do: false

  defp home_widget_refresh_key(origin) do
    {:schedule, _id, person} = SalixAgent.Principal.from_origin(origin)

    authority_rest =
      case origin["authority"] do
        %{} = authority -> Map.delete(authority, "principal")
        other -> other
      end

    scope =
      origin
      |> Map.drop(@message_fields)
      |> Map.drop(~w(schedule_id target_widget_id authority))

    {:home_widget_refresh, person, authority_rest, scope}
  end

  # The person a send answers: the waiting person whose ledger entry has this
  # exact reply operation (the kernel's `sendExact`: a Feishu reply names only
  # the message it quotes), else the one person whose place it names. Several
  # inputs of one entry are one person.
  defp answered_person(call, context, people) do
    # Each reply operation remembers the input it replies to (`source`), so a
    # shared group entry still names the one person quoted.
    exact =
      context
      |> value(:pending_reply_targets)
      |> List.wrap()
      |> Enum.flat_map(fn entry ->
        entry
        |> matching_targets(call)
        |> Enum.map(fn target ->
          Enum.find(people, &(&1["source_message_id"] == target["source"])) ||
            entry["trusted_origin"]
        end)
      end)
      |> Enum.filter(&is_map/1)

    candidates = if exact != [], do: exact, else: Enum.filter(people, &sends_to?(call, &1))

    case Enum.uniq_by(
           candidates,
           &(SalixAgent.Principal.from_origin(&1) || &1["source_message_id"])
         ) do
      [_] -> List.last(candidates)
      _ -> nil
    end
  end

  defp matching_targets(entry, call) do
    name = value(call, :name)
    args = value(call, :args) || %{}

    if is_map(entry) and is_map(args),
      do:
        Enum.filter(List.wrap(entry["targets"]), fn target ->
          is_map(target) and target["tool"] == name and is_map(target["params"]) and
            Enum.all?(target["params"], fn {key, expected} ->
              text(Map.get(args, key)) == expected
            end)
        end),
      else: []
  end

  defp text(nil), do: ""
  defp text(value) when is_binary(value), do: value
  defp text(value) when is_integer(value), do: Integer.to_string(value)
  defp text(value), do: to_string(value)

  @doc "The guidance for a call that needs a person when several people wait."
  def unnamed_person_guidance, do: SalixStore.ActingPerson.guidance()

  @doc """
  Actionable guidance for an `acting_source_*` rejection, including the valid
  admitted person `source_message_id` values in this activation so the model
  can recover on the next call instead of retrying blindly.
  """
  def acting_source_guidance(reason, call, context) when is_binary(reason) do
    named = value(call, :acting_source_message_id)

    valid_ids =
      context
      |> origins()
      |> Enum.filter(&person?/1)
      |> Enum.map(& &1["source_message_id"])
      |> Enum.filter(&present?/1)
      |> selectable_ids(context)
      |> Enum.uniq()
      |> Enum.take(10)

    case {reason, valid_ids} do
      {"acting_source_unknown", []} ->
        "Unknown source_message_id #{inspect(named)} on the call envelope (acting_source_unknown). " <>
          "No person source_message_id waits in this activation; omit source_message_id on the call envelope."

      {"acting_source_unknown", ids} ->
        "Unknown source_message_id #{inspect(named)} on the call envelope (acting_source_unknown). " <>
          "Put one of this activation's valid source_message_id values on the call envelope " <>
          "(call {tool, params, source_message_id}): #{Enum.join(ids, ", ")}."

      {"acting_source_ambiguous", ids} when ids != [] ->
        "Ambiguous source_message_id #{inspect(named)} on the call envelope (acting_source_ambiguous). " <>
          "Put one of this activation's full source_message_id values on the call envelope " <>
          "(call {tool, params, source_message_id}): #{Enum.join(ids, ", ")}."

      {"acting_source_conflict", _ids} ->
        "Do not pass both own_work: true and source_message_id on the call envelope (acting_source_conflict). " <>
          "Omit source_message_id for your own work, or omit own_work to act for a person."

      {"acting_source_required", ids} ->
        acting_required_guidance(ids, call, context)

      _ ->
        unnamed_person_guidance() <> " (" <> reason <> ")"
    end
  end

  defp acting_required_guidance(ids, call, context) do
    cmft? = Map.has_key?(context, :requester_source_message_ids)
    task? = to_string(value(call, :name) || "") == @task_create

    if cmft? and not task? do
      "Several people wait in this turn, so this tool cannot automatically bind one person's credentials or ownership on CMFT (acting_source_required). Run each person's request in a separate single-requester turn."
    else
      base =
        if cmft?,
          do:
            "Multiple inputs or requesters wait in this turn. Pass the requester's source_message_id in im_api.internal.task.create params (acting_source_required).",
          else: unnamed_person_guidance() <> " (acting_source_required)"

      if(ids != [],
        do: "#{base} Valid source_message_id values in this activation: #{Enum.join(ids, ", ")}.",
        else: base
      )
      |> maybe_append_task_own_work_hint(call, context)
    end
  end

  # A CMFT call may select only the people its token signs.
  defp selectable_ids(ids, context) do
    if Map.has_key?(context, :requester_source_message_ids),
      do: Enum.filter(ids, &(&1 in authority_ids(context))),
      else: ids
  end

  defp maybe_append_task_own_work_hint(guidance, call, context) do
    origins = origins(context)

    if to_string(value(call, :name) || "") == @task_create and
         not Enum.any?(origins, &proactive_handoff?/1) do
      guidance <> own_work_hint(context)
    else
      guidance
    end
  end

  # A call nested in `script.run` keeps the person its outer call acts for, so
  # the Router's own Task is created at the top level.
  defp own_work_hint(context) do
    if Map.get(context, :acting_bound) == true do
      " For your own scheduled or background work that nobody in this activation requested, call im_api.internal.task.create directly at the top level (outside script.run) with own_work: true in params instead."
    else
      " For your own scheduled or background work that nobody in this activation requested, pass own_work: true in params instead."
    end
  end

  def task_source_guidance(reason, _call, _context) when is_binary(reason) do
    "Select one admitted Task source using source_message_id for a human request: " <> reason
  end

  defp person?(origin),
    do: is_map(origin) and origin["source_actor_type"] in ["user", "provider_user"]

  defp distinct_people(people) do
    people
    |> Enum.map(&(SalixAgent.Principal.from_origin(&1) || &1["source_message_id"]))
    |> Enum.uniq()
    |> length()
  end

  # A send names its place in its parameters: the person whose input came from
  # that place is the one it answers.
  defp sends_to?(call, origin) do
    name = to_string(value(call, :name) || "")
    args = value(call, :args) || %{}

    with ["im_api", provider, _op] <- String.split(name, "."),
         true <- provider == origin["provider"],
         true <- is_map(args) do
      places = origin_places(origin)
      args |> Map.values() |> Enum.any?(&(is_binary(&1) and &1 in places))
    else
      _ -> false
    end
  end

  defp origin_places(%{"provider" => "internal"} = origin),
    do: Enum.filter([origin["conversation_id"]], &present?/1)

  defp origin_places(origin) do
    context = origin["provider_context"] || %{}

    ~w(channel_id chat_id conversation_id open_chat_id wechat_id)
    |> Enum.map(&context[&1])
    |> Enum.map(fn value -> if is_integer(value), do: Integer.to_string(value), else: value end)
    |> Enum.filter(&present?/1)
  end

  defp select_bound(call, context) do
    args = value(call, :args) || %{}
    source = value(args, :source_message_id)
    origins = origins(context)
    name = value(call, :name)
    no_guidance_error? = is_nil(value(call, :guidance_error))

    cond do
      name == @task_create and no_guidance_error? ->
        own_work? = value(args, :own_work) == true

        cond do
          own_work? and
              (not is_nil(source) or present?(value(call, :acting_source_message_id))) ->
            {:error, "task_source_conflict"}

          # Nested in a call bound to a person (`script.run`), `own_work` would
          # keep that person's identity on the Router's own Task.
          own_work? and Map.get(context, :acting_bound) == true and
              match?({:person, _, _}, SalixStore.ActingPerson.get(context)) ->
            {:error, "acting_source_required"}

          not is_nil(source) ->
            select_human(context, origins, source)

          Enum.any?(origins, &proactive_handoff?/1) ->
            # Comma handed the Router evidence about a matter. Importance does
            # not delegate work: the Router offers the step, and the owner's
            # answer may create the Task by naming that message as its
            # `source_message_id`. A person's message in the same activation
            # does not admit a Task that names none.
            {:error, "proactive_handoff_not_delegation"}

          not own_work? and mixed_unnamed_task?(call, context, origins) ->
            {:error, "acting_source_required"}

          true ->
            {:ok, context}
        end

      name == @schedule_create and no_guidance_error? and value(args, :own_work) == true ->
        cond do
          present?(value(call, :acting_source_message_id)) ->
            {:error, "acting_source_conflict"}

          # Nested in a call bound to a person (`script.run`), `own_work` would
          # keep that person's identity on the Router's own schedule.
          Map.get(context, :acting_bound) == true and
              match?({:person, _, _}, SalixStore.ActingPerson.get(context)) ->
            {:error, "acting_source_required"}

          Enum.any?(origins, &proactive_handoff?/1) ->
            {:error, "proactive_handoff_not_delegation"}

          true ->
            {:ok, context}
        end

      name == @send_message and no_guidance_error? and
        station_conversation?(value(args, :conversation_id)) and
          Enum.any?(origins, &proactive_handoff?/1) ->
        # Continuing a still.fail station chat delegates work on the owner's
        # connected machine, so it enforces the same proactive_handoff invariant
        # as task creation (normal Home conversation replies remain allowed).
        # TriageRouterHandoff.tla models the abstract proactive_handoff
        # non-delegation invariant over delegated actions; gating station
        # send_message here aligns the implementation with that invariant
        # without adding a new protocol state.
        if not is_nil(source) do
          select_human(context, origins, source)
        else
          {:error, "proactive_handoff_not_delegation"}
        end

      true ->
        {:ok, context}
    end
  end

  # A CMFT Router call that binds one person may still share its batch with
  # non-person inputs (such as a schedule, with or without an origin), another
  # person's input, or more inputs than `_meta` listed. A Task that names no
  # source would then be created for that person and post its card in their
  # thread. It must name the person's message or be `own_work: true`.
  defp mixed_unnamed_task?(call, context, origins) do
    Map.has_key?(context, :requester_source_message_ids) and
      value(context, :role) == "router" and
      not present?(value(call, :acting_source_message_id)) and
      acting_human?(context) and
      (value(context, :source_message_ids_truncated) == true or
         distinct_people(Enum.filter(origins, &person?/1)) > 1 or
         not_person_input?(context, origins))
  end

  # The call acts for a person's own message, not for a schedule or Loop that
  # acts for the person who delegated it.
  defp acting_human?(context) do
    case SalixStore.ActingPerson.get(context) do
      {:person, origin, _source} -> person?(origin)
      _ -> false
    end
  end

  defp not_person_input?(context, origins) do
    person_ids = for origin <- origins, person?(origin), do: origin["source_message_id"]

    context
    |> value(:admitted_source_message_ids)
    |> normalize_ids()
    |> Enum.any?(&(&1 not in person_ids))
  end

  defp station_conversation?(id) when is_binary(id),
    do: String.starts_with?(String.trim(id), "station:")

  defp station_conversation?(_id), do: false

  # The argument is only a locator. Role and scope come from the admitted
  # origin, never from model-authored content or the absence of a Triage ref.
  defp select_human(context, origins, source) do
    matches = Enum.filter(origins, &(&1["source_message_id"] == source))

    case {present?(source), matches} do
      {true, [origin]} ->
        if origin["source_actor_type"] in ["user", "provider_user"] and
             present?(value(context, :group_id)) and
             origin["agent_group_id"] == value(context, :group_id) and
             source in authority_ids(context) do
          {:ok, select_origin(context, origin, source)}
        else
          {:error, "task_source_invalid"}
        end

      {false, _} ->
        {:error, "task_source_invalid"}

      {true, []} ->
        {:error, "task_source_unknown"}

      {true, _} ->
        {:error, "task_source_ambiguous"}
    end
  end

  # The selected source becomes the call's only source. The activation still
  # holds its other sources, and a card or send of this call answers a mention
  # among them (`SalixIM.MentionReplyLatency`).
  defp select_origin(context, origin, source) do
    kind = if person?(origin), do: :person, else: :source

    context
    |> Map.put_new(:activation_source_message_ids, source_ids(context))
    |> Map.put(:trusted_origins, [origin])
    |> Map.put(:source_message_ids, [source])
    |> Map.delete(:reply_origin)
    |> put_acting({kind, origin, source})
  end

  @doc """
  Whether the activation's only admitted origins are automatic proactive
  handoffs, with no person's message among them.
  """
  def proactive_handoff_only?(origins) when is_list(origins),
    do: origins != [] and Enum.all?(origins, &proactive_handoff?/1)

  defp proactive_handoff?(origin),
    do: origin["proactive_handoff"] == true and not SalixAgent.Principal.human_authored?(origin)

  def origins(context) do
    case value(context, :trusted_origins) do
      origins when is_list(origins) and origins != [] -> Enum.filter(origins, &is_map/1)
      _ -> List.wrap(SalixStore.ActingPerson.origin(context))
    end
  end

  def source_ids(context) do
    context
    |> value(:source_message_ids)
    |> normalize_ids()
  end

  # The sources a model-named locator may make the acting origin: the call's
  # own, or, when its caller bound the person separately
  # (`requester_source_message_ids`, the CMFT MCP gateway), those only.
  defp authority_ids(context) do
    case value(context, :requester_source_message_ids) do
      ids when is_list(ids) -> Enum.filter(source_ids(context), &(&1 in ids))
      _ -> source_ids(context)
    end
  end

  @doc """
  The activation's declared source ids plus the ones its unacknowledged runtime
  continuations inherited. The kernel owns the transcript, so this is the
  `current_source_ids` query; callers that still hold a plain state map (the
  external runtime, tools, tests) have it admitted for the one read.
  """
  def current_source_ids(session),
    do: InternalSession.query(handle(session), :current_source_ids)

  defp handle(session) when InternalSession.is_session(session), do: session
  defp handle(session) when is_map(session), do: InternalSession.open_envelope(session)
  defp handle(_session), do: InternalSession.open(%{})

  # Only owner-authored message envelope fields carry provenance. A user's
  # content/JSON and a runtime notification's rendered result are never read.
  def message_origins(message, current_source_ids) do
    current_ids = MapSet.new(current_source_ids)

    case value(message, :role) do
      "user" ->
        if MapSet.member?(current_ids, value(message, :source_message_id)),
          do: List.wrap(value(message, :trusted_origin)) |> Enum.filter(&is_map/1),
          else: []

      "runtime" ->
        inherited_ids = normalize_ids(value(message, :trusted_origin_source_message_ids))

        if Enum.any?(inherited_ids, &MapSet.member?(current_ids, &1)) do
          Enum.filter(origins(message), fn origin ->
            source_id = origin["source_message_id"]

            if present?(source_id),
              do: source_id in inherited_ids and MapSet.member?(current_ids, source_id),
              else: true
          end)
        else
          []
        end

      _ ->
        []
    end
  end

  def stamp(record, context) do
    ids = source_ids(context)
    origins = origins(context)
    origin = SalixStore.ActingPerson.origin(context)

    if ids != [] and origins != [] do
      record
      |> Map.put("trusted_origins", origins)
      |> Map.put("trusted_origin_source_message_ids", ids)
      |> put_origin(origin)
    else
      record
    end
  end

  def inherit(record, source) do
    stamp(
      record,
      act_for(
        %{
          source_message_ids: value(source, :trusted_origin_source_message_ids),
          trusted_origins: record_origins(source)
        },
        value(source, :trusted_origin)
      )
    )
  end

  def inherit_many(record, sources) do
    stamp(
      record,
      act_for(
        %{
          source_message_ids:
            Enum.flat_map(sources, &List.wrap(value(&1, :trusted_origin_source_message_ids))),
          trusted_origins: sources |> Enum.flat_map(&record_origins/1) |> Enum.uniq()
        },
        sources |> Enum.reverse() |> Enum.find_value(&value(&1, :trusted_origin))
      )
    )
  end

  def stamp_result(result, context) do
    key = if is_list(result[:events]), do: :events, else: "events"

    if is_list(result[key]) do
      Map.update!(result, key, fn events ->
        Enum.map(events, fn
          %{"type" => "async_tool_call_started"} = event ->
            stamp(event, context)

          %{"type" => "wait_set", "wait" => wait} = event when is_map(wait) ->
            Map.put(event, "wait", stamp(wait, context))

          event ->
            event
        end)
      end)
    else
      result
    end
  end

  # A durable record (an async call, a wait) keeps the origin it ran for.
  defp record_origins(record) do
    case value(record, :trusted_origins) do
      origins when is_list(origins) and origins != [] -> Enum.filter(origins, &is_map/1)
      _ -> List.wrap(value(record, :trusted_origin)) |> Enum.filter(&is_map/1)
    end
  end

  defp put_origin(record, origin) when is_map(origin),
    do: Map.put(record, "trusted_origin", origin)

  defp put_origin(record, _origin), do: record
  defp normalize_ids(ids), do: ids |> List.wrap() |> Enum.filter(&present?/1) |> Enum.uniq()
  defp present?(value), do: is_binary(value) and String.trim(value) != ""
  defp value(map, key) when is_map(map), do: Map.get(map, key, Map.get(map, Atom.to_string(key)))
  defp value(_map, _key), do: nil
end
