defmodule CommaWeb.RecommendationMailTasks do
  @moduledoc """
  Links selected mail to its existing Task. Mail with a confirmed Task shows
  that Task, and its row opens the mail. Other mail keeps its pre-task prompt,
  which the member must confirm, as rows from every other source do. Search
  absence never creates a Task.
  """

  alias SalixIM.Conversations
  alias SalixStore.ConversationSearch

  @max_mail_threads 40
  @reserved_reply_threads 5

  # A member's consented mail source has at most 40 records. Canonical reads are capped
  # across this generation, not per card or render. No polling is introduced.
  def prepare(collection, workspace) do
    deadline = SystemsClock.monotonic_time(:millisecond) + 1_500

    stopped = stopped_sources(workspace)

    mail_count = Enum.count(collection.facts, &(&1["toolkit"] in ~w(gmail outlook)))
    per_source = if mail_count > 1, do: 20, else: 40

    {facts, _budget} =
      Enum.map_reduce(collection.facts, 40, fn fact, budget ->
        if fact["toolkit"] in ~w(gmail outlook) do
          allowance = min(budget, per_source)
          {prepare_fact(fact, workspace, allowance, deadline, stopped), budget - allowance}
        else
          {fact, budget}
        end
      end)

    %{collection | facts: facts}
  end

  defp stopped_sources(workspace) do
    with {:ok, group} <- SalixIM.GroupDirectory.get_group(workspace["default_group_id"]),
         {:ok, home} <- SalixIM.ConversationIds.group_router(group),
         {:ok, conversation} <-
           Conversations.get_group_conversation_record(workspace["default_group_id"], home) do
      SalixIM.MailInteraction.entries(conversation)
    else
      _ -> %{}
    end
  end

  defp prepare_fact(fact, workspace, budget, deadline, stopped) do
    original = fact["data"] || %{}

    data =
      if is_map(original["value"]) and is_map(original["_comma"]),
        do: original["value"],
        else: original

    account = fact["sourceId"]

    reply_urls =
      fact["items"]
      |> List.wrap()
      |> Enum.filter(&(&1["relationship"] == "replied_in_your_thread"))
      |> MapSet.new(& &1["url"])

    unhandled =
      (data["messages"] || [])
      |> Enum.reject(fn message ->
        value = stopped[SalixIM.MailInteraction.key(account, message["threadId"])]

        is_map(value) and value["state"] == "handled" and
          value["message_id"] == message["messageId"]
      end)

    messages = select_mail_window(unhandled, reply_urls)
    threads = messages |> Enum.map(& &1["threadId"]) |> Enum.filter(&is_binary/1) |> Enum.uniq()
    group = workspace["default_group_id"]

    tasks =
      case if(budget > 0,
             do: ConversationSearch.mail_tasks(group, account, threads),
             else: {:error, :budget}
           ) do
        {:ok, hits} ->
          hits
          |> Enum.take(budget)
          |> SystemsClock.async_stream(
            fn hit ->
              with {:ok, task} <-
                     Conversations.get_group_conversation_record(group, hit.conversation_id),
                   "agent_task" <- task["kind"],
                   true <- task["created_by_agent_id"] == workspace["router_agent_id"],
                   %{"connection_id" => ^account, "thread_id" => thread} <-
                     get_in(task, ["source_refs", "comma_mail"]),
                   true <- thread == hit.thread_id do
                [{thread, task}]
              else
                _ -> []
              end
            end,
            max_concurrency: 4,
            timeout:
              SystemsClock.timeout(
                max(div(deadline - SystemsClock.monotonic_time(:millisecond), 10), 1)
              ),
            on_timeout: :kill_task
          )
          |> Enum.flat_map(fn
            {:ok, rows} -> rows
            _ -> []
          end)
          |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

        _ ->
          %{}
      end

    messages =
      Enum.reject(messages, fn message ->
        value = stopped[SalixIM.MailInteraction.key(account, message["threadId"])]

        handled =
          is_map(value) and value["state"] == "handled" and
            value["message_id"] == message["messageId"]

        handled or
          case tasks[message["threadId"]] do
            [task] ->
              closed?(task) and
                get_in(task, ["source_refs", "comma_mail", "message_id"]) == message["messageId"]

            _ ->
              false
          end
      end)

    links =
      Map.new(messages, fn message ->
        task =
          case tasks[message["threadId"]] do
            [task] ->
              if closed?(task), do: nil, else: Map.take(task, ~w(conversation_id title status))

            _ ->
              nil
          end

        {message["webUrl"], task}
      end)

    fact
    |> Map.put(
      "data",
      if(is_map(original["_comma"]),
        do: Map.put(original, "value", Map.put(data, "messages", messages)),
        else: Map.put(data, "messages", messages)
      )
    )
    |> Map.put("mailTasks", links)
  end

  defp closed?(task), do: task["status"] in ~w(completed cancelled archived ready_for_review)

  defp select_mail_window(messages, _reply_urls) when length(messages) <= @max_mail_threads,
    do: messages

  defp select_mail_window(messages, reply_urls) do
    indexed = Enum.with_index(messages)

    {replies, others} =
      Enum.split_with(indexed, fn {msg, _idx} -> MapSet.member?(reply_urls, msg["webUrl"]) end)

    reserved = Enum.take(replies, @reserved_reply_threads)
    kept_others = Enum.take(others, @max_mail_threads - length(reserved))
    remaining = @max_mail_threads - length(reserved) - length(kept_others)
    extra_replies = replies |> Enum.drop(length(reserved)) |> Enum.take(max(remaining, 0))
    kept_indices = MapSet.new(reserved ++ kept_others ++ extra_replies, &elem(&1, 1))
    for {msg, idx} <- indexed, MapSet.member?(kept_indices, idx), do: msg
  end

  def project(snapshot, facts) do
    links =
      facts
      |> Enum.filter(&(&1["toolkit"] in ~w(gmail outlook)))
      |> Enum.flat_map(fn fact ->
        for {url, %{} = task} <- fact["mailTasks"] || %{}, do: {{fact["sourceId"], url}, task}
      end)
      |> Map.new()

    snapshot = rewrite(snapshot, links)
    ids = prompt_ids(Map.delete(snapshot, "prompts"))

    if Map.has_key?(snapshot, "prompts"),
      do: Map.update!(snapshot, "prompts", &Map.take(&1, ids)),
      else: snapshot
  end

  defp rewrite(%{"parts" => parts, "action" => _} = item, links) do
    case Enum.find(parts, &mail_link?(&1, links)) do
      %{"link" => link} ->
        item
        |> Map.put("parts", Enum.map(parts, &rewrite(&1, links)))
        |> Map.put("action", %{
          "type" => "open_url",
          "label" => String.slice(link["label"], 0, 80),
          "href" => link["href"],
          "requiresConfirmation" => false
        })

      _ ->
        Map.new(item, fn {key, value} -> {key, rewrite(value, links)} end)
    end
  end

  defp rewrite(%{"kind" => "inline-link", "link" => link} = part, links) do
    case Map.fetch(links, {link["sourceId"], link["href"]}) do
      {:ok, %{"conversation_id" => id} = task} ->
        %{
          "kind" => "inline-task",
          "task" => %{
            "conversationId" => id,
            "label" => String.slice(task["title"] || link["label"], 0, 120),
            "sourceId" => link["sourceId"],
            "status" => task["status"]
          }
        }

      :error ->
        part
    end
  end

  defp rewrite(value, links) when is_map(value),
    do: Map.new(value, fn {key, child} -> {key, rewrite(child, links)} end)

  defp rewrite(value, links) when is_list(value), do: Enum.map(value, &rewrite(&1, links))
  defp rewrite(value, _links), do: value

  defp mail_link?(%{"kind" => "inline-link", "link" => link}, links),
    do: Map.has_key?(links, {link["sourceId"], link["href"]})

  defp mail_link?(_, _), do: false

  defp prompt_ids(map) when is_map(map),
    do:
      List.wrap(map["promptId"]) ++
        Enum.flat_map(Map.values(Map.delete(map, "promptId")), &prompt_ids/1)

  defp prompt_ids(list) when is_list(list), do: Enum.flat_map(list, &prompt_ids/1)
  defp prompt_ids(_), do: []
end
