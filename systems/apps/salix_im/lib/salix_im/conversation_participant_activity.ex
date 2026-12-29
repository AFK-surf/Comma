defmodule SalixIM.ConversationParticipantActivity do
  @moduledoc false

  alias SalixIM.ConversationSourceIdentity
  alias SalixIM.Ports.SessionActivity

  import SalixIM.Provider.Util, only: [str: 1]

  @participant_realtime_key "_participant_realtime"
  @max_working_conversations 8

  def read(group_id, conversation_id, participant_id, participant) when is_map(participant) do
    if str(participant["actor_type"]) == "agent" do
      read_agent(group_id, conversation_id, participant_id, participant)
    else
      {:error, :participant_status_unavailable}
    end
  end

  def session_ref(participant) when is_map(participant) do
    agent_id = str(participant["agent_id"])
    session_id = participant |> Map.get("payload", %{}) |> session_id_from_payload()

    if str(participant["actor_type"]) != "agent" or not active_participant?(participant) or
         agent_id == "" or session_id == "",
       do: nil,
       else: {agent_id, session_id}
  end

  def session_ref(_participant), do: nil

  @doc false
  def session_snapshot(canonical, activity, draft) when is_map(canonical) do
    realtime =
      %{}
      |> put_optional("activity", activity)
      |> put_optional("draft", draft)

    if realtime == %{},
      do: canonical,
      else: Map.put(canonical, @participant_realtime_key, realtime)
  end

  defp read_agent(group_id, conversation_id, participant_id, participant) do
    case session_ref(participant) do
      nil ->
        reason =
          cond do
            not active_participant?(participant) -> :participant_status_unavailable
            str(participant["agent_id"]) == "" -> :agent_id_missing
            true -> :session_id_missing
          end

        {:error, reason}

      {agent_id, session_id} ->
        case SessionActivity.get(agent_id, session_id) do
          {:ok, activity} when is_map(activity) ->
            {:ok, status_result(group_id, conversation_id, participant_id, activity)}

          {:error, :not_found} ->
            {:error, :session_not_found}

          {:error, _reason} ->
            {:error, :runtime_unavailable}
        end
    end
  end

  def status_result(group_id, conversation_id, participant_id, session_snapshot)
      when is_binary(group_id) and is_binary(conversation_id) and is_binary(participant_id) and
             is_map(session_snapshot) do
    realtime = session_snapshot[@participant_realtime_key] || %{}

    canonical = Map.drop(session_snapshot, [@participant_realtime_key, "draft"])

    active_sources_match_participant =
      exact_active_participant_sources?(canonical, group_id, conversation_id, participant_id)

    presentation_activity =
      case realtime["activity"] do
        %{} = candidate ->
          if exact_scope?(candidate, group_id, conversation_id, participant_id),
            do: presentation_activity(candidate),
            else: nil

        _other ->
          nil
      end

    execution_activity =
      execution_activity(
        canonical,
        realtime["activity"],
        group_id,
        conversation_id,
        participant_id,
        active_sources_match_participant
      )

    draft =
      case realtime["draft"] do
        %{} = candidate ->
          if exact_scope?(candidate, group_id, conversation_id, participant_id),
            do: draft(candidate),
            else: nil

        _other ->
          nil
      end

    %{
      "conversation_id" => conversation_id,
      "participant_id" => participant_id,
      "activity" =>
        canonical
        |> Map.take(~w(state status updated_at issue issue_detail subscription_auth_scope))
        |> put_optional("working_provider", working_provider(canonical))
        |> put_optional("loop_wake", loop_wake(canonical))
        |> put_optional("waiting", waiting(canonical))
        |> put_optional("wait_tool", wait_tool(canonical))
        |> put_optional("wait_started_at", wait_started_at(canonical))
        |> put_optional(
          "working_conversation_ids",
          working_conversation_ids(canonical, conversation_id)
        )
    }
    |> Map.put("active_sources_match_participant", active_sources_match_participant)
    |> put_optional("presentation_activity", presentation_activity)
    |> put_optional("execution_activity", execution_activity)
    |> put_optional("wait", canonical["wait"])
    |> put_optional("issue", canonical["issue"])
    |> put_optional("draft", draft)
  end

  # One bounded activation, already owned by the runtime; never scan history or
  # expose provider source IDs. Mixed activations keep the generic presentation.
  defp working_provider(%{"state" => "active", "_active_source_message_ids" => sources})
       when is_list(sources) and sources != [] do
    case Enum.map(sources, &source_provider/1) |> Enum.uniq() do
      [provider] when provider in ["wechat", "telegram", "signal"] -> provider
      _ -> nil
    end
  end

  defp working_provider(_), do: nil

  # Keep the source IDs private. A mixed activation still represents chat work.
  defp loop_wake(%{"state" => "active", "_active_source_message_ids" => sources})
       when is_list(sources) and sources != [] do
    if Enum.all?(sources, &loop_source?/1), do: true, else: nil
  end

  defp loop_wake(_), do: nil

  # A structured wait, such as a Router waiting for a delegated Task. The hint
  # carries only the fact, never the reason: that is model text. A wait on a
  # running tool call is that tool's work, not waiting: it names the tool.
  defp waiting(%{"state" => "active", "wait" => %{"tool_name" => name}}) when is_binary(name),
    do: nil

  defp waiting(%{"state" => "active", "wait" => %{}}), do: true
  defp waiting(_), do: nil

  defp wait_tool(%{"state" => "active", "wait" => %{"tool_name" => name}}) when is_binary(name),
    do: name

  defp wait_tool(_), do: nil

  # When the wait, or the tool call it waits on, began.
  defp wait_started_at(%{"state" => "active", "wait" => %{"started_at_ms" => started}})
       when is_integer(started),
       do: started

  defp wait_started_at(_), do: nil

  # A Router has one Session for Home and every Task it delegates. The other
  # Conversations with input in the current activation name that work, such as
  # Worker reports. A wait keeps the Home request unacknowledged, so it stays
  # beside them. The list keeps source order and a small bound.
  defp working_conversation_ids(
         %{"state" => "active", "_active_source_message_ids" => sources},
         conversation_id
       )
       when is_list(sources) do
    sources
    |> Enum.flat_map(fn source ->
      case ConversationSourceIdentity.conversation_id(source) do
        {:ok, ^conversation_id} -> []
        {:ok, other} -> [other]
        {:error, :invalid_source_identity} -> []
      end
    end)
    |> Enum.uniq()
    |> Enum.take(@max_working_conversations)
    |> case do
      [] -> nil
      ids -> ids
    end
  end

  defp working_conversation_ids(_canonical, _conversation_id), do: nil

  defp loop_source?("loop:" <> source), do: source != ""
  defp loop_source?(_), do: false

  defp source_provider("im_provider:" <> source) do
    case String.split(source, ":", parts: 3) do
      [provider, connect_id, event_id]
      when provider in ["wechat", "telegram", "signal"] and connect_id != "" and event_id != "" ->
        provider

      _ ->
        nil
    end
  end

  defp source_provider(_), do: nil

  defp exact_scope?(candidate, group_id, conversation_id, participant_id) do
    candidate["agent_group_id"] == group_id and
      candidate["conversation_id"] == conversation_id and
      candidate["participant_id"] == participant_id
  end

  defp exact_active_participant_sources?(%{"_active_sources_truncated" => true}, _, _, _),
    do: false

  defp exact_active_participant_sources?(
         %{"state" => "active", "_active_source_message_ids" => sources} = canonical,
         group_id,
         conversation_id,
         participant_id
       )
       when is_list(sources) and sources != [] do
    loop_origins = canonical["_active_loop_origins"]

    Enum.all?(sources, fn source ->
      match?(
        {:ok, %{participant_id: ^participant_id}},
        ConversationSourceIdentity.decode(source, conversation_id)
      ) or
        matching_loop_source?(source, loop_origins, group_id, conversation_id, participant_id)
    end)
  end

  defp exact_active_participant_sources?(
         _canonical,
         _group_id,
         _conversation_id,
         _participant_id
       ),
       do: false

  defp matching_loop_source?(source, loop_origins, group_id, conversation_id, participant_id)
       when is_map(loop_origins) and is_binary(group_id) and group_id != "" and
              is_binary(conversation_id) and conversation_id != "" and
              is_binary(participant_id) and participant_id != "" do
    if loop_source?(source) do
      case Map.get(loop_origins, source) do
        %{
          "provider" => "loop",
          "conversation_kind" => "agent_task",
          "agent_group_id" => ^group_id,
          "conversation_id" => ^conversation_id,
          "participant_id" => ^participant_id
        } ->
          true

        _ ->
          false
      end
    else
      false
    end
  end

  defp matching_loop_source?(_, _, _, _, _), do: false

  defp execution_activity(
         %{"state" => "active"} = canonical,
         %{
           "phase" => "execution",
           "status" => "running",
           "summary_class" => "public",
           "tool_name" => tool_name
         } = candidate,
         group_id,
         conversation_id,
         participant_id,
         active_sources_match_participant
       )
       when is_binary(tool_name) do
    has_explicit_scope? =
      candidate["agent_group_id"] != nil or
        candidate["conversation_id"] != nil or
        candidate["participant_id"] != nil

    call_id_matches? =
      case wait_tool(canonical) do
        nil ->
          true

        _tool ->
          wait_call_id =
            canonical["_wait_tool_call_id"] || get_in(canonical, ["wait", "tool_call_id"])

          cand_call_id = candidate["tool_call_id"]

          is_binary(wait_call_id) and wait_call_id != "" and
            is_binary(cand_call_id) and cand_call_id == wait_call_id
      end

    allowed? =
      String.trim(tool_name) != "" and
        call_id_matches? and
        if has_explicit_scope? do
          exact_scope?(candidate, group_id, conversation_id, participant_id)
        else
          active_sources_match_participant
        end

    if allowed? do
      candidate
      |> Map.take(~w(phase status summary_class tool_name goal target updated_at))
      |> Map.put("exact_scope", has_explicit_scope?)
    else
      nil
    end
  end

  defp execution_activity(
         _canonical,
         _candidate,
         _group_id,
         _conversation_id,
         _participant_id,
         _active_sources_match_participant
       ),
       do: nil

  defp presentation_activity(%{} = activity) do
    Map.take(
      activity,
      ~w(phase status action summary summary_class goal target tool_name display_strength display_priority display_hold_ms producer_epoch response_key sequence source_message_ids started_at completed_at updated_at)
    )
  end

  defp draft(%{} = draft) do
    case Map.take(
           draft,
           ~w(response_key revision status text ui source_message_ids created_at updated_at)
         ) do
      %{"response_key" => response_key} = public
      when is_binary(response_key) and response_key != "" ->
        public

      _other ->
        nil
    end
  end

  defp session_id_from_payload(payload) when is_map(payload), do: str(payload["session_id"])
  defp session_id_from_payload(_payload), do: ""

  defp active_participant?(participant) do
    str(participant["state"]) in ["", "active"]
  end

  defp put_optional(map, _key, value) when value in [nil, ""], do: map
  defp put_optional(map, key, value), do: Map.put(map, key, value)
end
