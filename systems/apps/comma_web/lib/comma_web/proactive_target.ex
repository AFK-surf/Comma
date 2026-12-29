defmodule CommaWeb.ProactiveTarget do
  @moduledoc false

  import Ecto.Query, only: [from: 2]
  alias Comma.Data.OpenThread
  alias SalixAgent.ToolCallProvenance
  alias SalixIM.{ConversationQuestion, Conversations, MailInteraction, ProactiveScope}

  @required {:error, :proactive_target_required}

  def handoff(ctx, key, generation) do
    origins = ToolCallProvenance.origins(ctx)

    if not Enum.any?(origins, &(&1["source_actor_type"] in ["user", "provider_user"])) and
         Enum.any?(origins, fn origin ->
           origin["proactive_handoff_key"] == key and
             origin["proactive_handoff_generation"] == generation
         end), do: :ok, else: @required
  end

  def scope_request(ctx, fallback) do
    case SalixStore.ActingPerson.person(ctx) do
      %{"source_actor_type" => "user", "message_id" => id} when is_binary(id) -> "scope:" <> id
      _ -> fallback
    end
  end

  def thread(ctx, home, profile, id) do
    with {:ok, uuid} <- Ecto.UUID.cast(id),
         %OpenThread{} = t <- Comma.Repo.get_by(OpenThread, profile_id: profile.id, id: uuid),
         {:ok, conv} <- Conversations.get_group_conversation_record(ctx.group_id, home),
         {:ok, ^id} <- authorize(ctx, home, conv, profile.user_id, t) do
      {:ok, Comma.OpenThreads.review_version(t)}
    else
      _ -> @required
    end
  end

  def authorize(ctx, home, conv, owner, action) do
    with {:ok, input} <- owner_input(ctx, home, owner),
         scopes = changed_scopes(conv, owner, input["message_id"]),
         true <- map_size(scopes) == 0 or action == "dismiss",
         entries = MailInteraction.entries(conv),
         {:ok, key} <- select(input, ctx, home, owner, entries, action),
         true <-
           map_size(scopes) == 0 or
             scopes[ProactiveScope.key_from_entry(entries[key])] in ~w(muted brief_only) do
      {:ok, key}
    else
      _ -> @required
    end
  end

  defp changed_scopes(conv, owner, id) do
    request = "scope:" <> id

    for {key, %{"request_id" => ^request, "mode" => mode}} <-
          MailInteraction.scope_rules(conv, owner),
        into: %{},
        do: {key, mode}
  end

  defp select(%{"reply_to_message_id" => id} = input, ctx, home, owner, entries, action)
       when is_binary(id) do
    with {:ok, msg} <- Conversations.get_group_conversation_message(ctx.group_id, home, id),
         true <- msg["actor_type"] == "agent" and msg["agent_id"] == ctx.agent_id,
         true <- msg["seq"] < input["seq"] and msg["metadata"]["proactive_owner"] == owner,
         true <- accepts?(ConversationQuestion.answer_block(input["content"]), id, action) do
      reply(msg["metadata"], id, entries, action)
    end
  end

  defp select(input, _, _, owner, entries, action) do
    texts = for %{"type" => "text", "text" => text} <- input["content"], do: text
    urls = Enum.flat_map(texts, &Comma.ProactiveText.scan_https_urls/1)

    case action do
      %OpenThread{} = t ->
        standalone_thread(t, texts, urls)

      action when action != "dismiss" ->
        matches =
          for {key, %{"owner_id" => ^owner, "state" => state} = e} <- entries,
              state == "active" or (action == "track" and state == "handled"),
              e["source_url"] in urls,
              do: key

        with [key] <- matches,
             nil <- entries[key]["pending"],
             true <- current?(entries[key], input),
             do: {:ok, key}

      _ ->
        @required
    end
  end

  defp standalone_thread(t, texts, urls) do
    ids =
      for text <- texts,
          word <- String.split(text),
          byte_size(word) == 36,
          {:ok, uuid} <- [Ecto.UUID.cast(word)],
          do: uuid

    matches =
      from(other in OpenThread,
        where: other.profile_id == ^t.profile_id and (other.url in ^urls or other.id in ^ids),
        limit: 2,
        select: other.id
      )

    if (urls != [] or ids != []) and Enum.all?(urls, &(&1 == t.url)) and
         Enum.all?(ids, &(&1 == t.id)) and
         Comma.Repo.all(matches) == [t.id],
       do: {:ok, t.id}
  end

  defp reply(%{"proactive_morning_brief" => true} = meta, _, _, %OpenThread{} = thread) do
    shown = get_in(meta, ["proactive_router_context", "open_threads"]) || []
    version = Comma.OpenThreads.review_version(thread)

    if Enum.any?(shown, &(&1["id"] == thread.id and &1["review_version"] == version)),
      do: {:ok, thread.id}
  end

  defp reply(meta, id, entries, action) do
    key = meta["mail_source"]

    with %{"home_message_id" => ^id, "state" => "active"} = e <- entries[key],
         true <-
           e["owner_id"] == meta["proactive_owner"] and
             (is_nil(e["pending"]) or action == "resume"),
         true <- meta["generation"] in [nil, e["generation"]] do
      case action do
        %OpenThread{} = t ->
          if t.source_id == e["account_id"] and t.url not in [nil, ""] and
               t.url == e["source_url"],
             do: {:ok, t.id}

        _ ->
          {:ok, key}
      end
    end
  end

  # ConversationQuestion.prepare/1 and admit_answer/2 bind the stored choice to its question.
  defp accepts?(nil, _, _), do: true

  defp accepts?(%{"question_message_id" => id, "choice_ids" => [choice]}, id, action),
    do:
      if(choice == "dismiss",
        do: action == "dismiss",
        else: action in ~w(handled draft snooze link_task resume)
      )

  defp accepts?(_, _, _), do: false

  defp current?(%{"presented_seq" => seq} = entry, input) when is_integer(seq),
    do: seq < input["seq"] and entry["changed_at"] <= input["created_at"]

  defp current?(entry, input),
    do: is_integer(entry["changed_at"]) and entry["changed_at"] < input["created_at"]

  defp owner_input(ctx, home, owner) do
    with {:person, origin, source} <- SalixStore.ActingPerson.get(ctx),
         true <- origin["source_actor_type"] == "user" and origin["conversation_id"] == home,
         true <-
           origin["agent_group_id"] == ctx.group_id and source == origin["source_message_id"],
         true <- source in ToolCallProvenance.source_ids(ctx),
         {:ok, %{message_id: id}} <- SalixIM.ConversationSourceIdentity.decode(source, home),
         true <- origin["message_id"] == id,
         {:ok,
          %{"actor_type" => "user", "user_id" => ^owner, "owner_comma_interaction_v1" => true} =
            input} <- Conversations.get_group_conversation_message(ctx.group_id, home, id),
         false <- get_in(input, ["metadata", "restricted_session"]) == true do
      {:ok, input}
    else
      _ -> @required
    end
  end
end
