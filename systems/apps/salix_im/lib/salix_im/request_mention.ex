defmodule SalixIM.RequestMention do
  @moduledoc """
  A person's message to the Group's Router that names people they may ask
  for Tasks (`[name](comma:request/<grant id>)`: the composer's @ request
  mention) sends each of them the rest of the message as a Task request of
  their own, without the Router's turn (`SalixIM.Ports.TaskRequests`, owned
  by the product). Each recipient decides alone and, accepting, makes a Task
  in their own Workspace.

  As for a model mention (`SalixIM.ModelMentionTask`), the committed message
  is delivered to no participant and is the at-most-once receipt: each
  request is sent once per message. A request carries words only: files the
  message attached stay in the Router chat, and the answer says so.

  The Router then answers in the chat whom the request went to and whom it
  did not, and is told what happened without a round of its own (`no_wake`).
  """

  alias SalixIM.{ConversationMessage, Locale, ModelMentionTask}
  alias SalixIM.Ports.TaskRequests

  @mention ~r/\[([^\]\n]{1,200})\]\(comma:request\/([A-Za-z0-9][A-Za-z0-9_-]{0,127})\)/u
  @upload ~r/\(workspace file: \/uploads\/[^)]+\)/
  @workspace_files_header "Attached files in your workspace:"
  @workspace_file_line ~r/\A- .+ \(workspace file: \/uploads\/[^)]+\)\z/

  @type recipient :: %{grant: String.t(), name: String.t()}
  @type mention :: %{
          recipients: [recipient(), ...],
          text: String.t(),
          files: non_neg_integer()
        }

  @doc """
  The people a message names, in order and each once (by grant), their names
  as written, the text with leading request mentions stripped and in-sentence
  request mentions rewritten as `@name`, and how many files the message
  carries. `:none` when it names nobody.
  """
  @spec parse(String.t(), term()) :: {:ok, mention()} | :none
  def parse(text, content \\ nil)

  def parse(text, content) when is_binary(text) do
    if :binary.match(text, "(comma:request/") == :nomatch do
      :none
    else
      case Regex.scan(@mention, text) do
        [] ->
          :none

        found ->
          rest =
            text
            |> strip_leading_mentions()
            |> then(fn body ->
              Regex.replace(@mention, body, fn _whole, name, _grant ->
                "@" <> String.trim(name)
              end)
            end)
            |> String.trim()

          {rest, stripped_local_paths} = ModelMentionTask.strip_local_files_block(rest)
          {rest, stripped_upload_lines} = strip_workspace_files_block(rest)

          {clean_text, inline_uploads} =
            if :binary.match(rest, "(workspace file: /uploads/") == :nomatch do
              {rest, 0}
            else
              {rest |> String.replace(@upload, "") |> String.trim(),
               length(Regex.scan(@upload, rest))}
            end

          total_files =
            stripped_local_paths + stripped_upload_lines + inline_uploads +
              length(ConversationMessage.local_file_refs(content))

          clean_text =
            if total_files > 0 and clean_text == ModelMentionTask.attached_only_text() do
              ""
            else
              clean_text
            end

          {:ok,
           %{
             recipients:
               found
               |> Enum.map(fn [_whole, name, grant] ->
                 trimmed = String.trim(name)
                 %{grant: grant, name: if(trimmed == "", do: grant, else: trimmed)}
               end)
               |> Enum.uniq_by(& &1.grant),
             text: clean_text,
             files: total_files
           }}
      end
    end
  end

  def parse(_text, _content), do: :none

  @doc """
  Sends the requests the committed message `message_id` of `user_id` asks for
  in the Router conversation `conversation`, one to each person it names, and
  answers in it.
  """
  @spec send_request(String.t(), map(), String.t(), String.t() | nil, mention(), keyword()) :: :ok
  def send_request(group_id, conversation, message_id, user_id, mention, opts \\ []) do
    zh? = Locale.zh?(opts[:locale])

    {reply, context} =
      if mention.text == "" do
        {empty_reply(mention.recipients, zh?), nil}
      else
        mention.recipients
        |> Enum.map(&{&1, deliver(group_id, conversation, message_id, user_id, mention, &1)})
        |> answer(mention, zh?)
      end

    ModelMentionTask.answer(
      group_id,
      conversation["conversation_id"],
      conversation["router_agent_id"],
      "request-mention:" <> message_id,
      [%{"type" => "text", "text" => reply}]
    )

    if context,
      do:
        ModelMentionTask.tell_router(
          group_id,
          "request-mention:" <> message_id,
          context,
          "task_request"
        )

    :ok
  end

  defp deliver(group_id, conversation, message_id, user_id, mention, recipient)
       when is_binary(user_id) and user_id not in ["", "current"] do
    TaskRequests.send_from_router(
      group_id,
      user_id,
      recipient.grant,
      mention.text,
      key(conversation["conversation_id"], message_id, recipient.grant)
    )
  end

  defp deliver(_group_id, _conversation, _message_id, _user_id, _mention, _recipient),
    do: {:error, :requester_unknown}

  # What went and what did not, for the person; what went, for the Router.
  defp answer(results, mention, zh?) do
    sent = for {recipient, {:ok, sent}} <- results, do: {recipient, sent}
    refused = for {recipient, {:error, reason}} <- results, do: {recipient, reason}
    joiner = if zh?, do: "", else: " "

    went =
      case sent do
        [] ->
          ""

        _ ->
          sent_recipients = Enum.map(sent, &elem(&1, 0))

          if zh? do
            who = Locale.join_names(sent_recipients, true)

            decision =
              if length(sent) == 1,
                do: "由对方决定是否及如何执行。",
                else: "由各方自行决定是否及如何执行。"

            "已向 #{who} 发送请求，#{decision}" <>
              accepted_note(sent, true) <> files_note(mention, true)
          else
            "Sent the request to #{Locale.join_names(sent_recipients, false)}. " <>
              if(length(sent) == 1,
                do: "They decide whether and how it runs.",
                else: "Each decides alone whether and how it runs."
              ) <> accepted_note(sent, false) <> files_note(mention, false)
          end
      end

    not_went =
      Enum.map_join(refused, joiner, fn {recipient, reason} ->
        if zh? do
          "未能发送给 #{recipient.name}：#{refusal(reason, true)}"
        else
          "Could not send it to #{recipient.name}: #{refusal(reason, false)}"
        end
      end)

    reply = [went, not_went] |> Enum.reject(&(&1 == "")) |> Enum.join(joiner)

    context =
      if sent != [] do
        ids =
          sent
          |> Enum.map(fn {_r, s} -> s["id"] end)
          |> Enum.filter(&is_binary/1)

        id_note =
          case ids do
            [] -> ""
            list -> " (request_id: #{Enum.join(list, ", ")})"
          end

        "The person sent #{Locale.join_names(Enum.map(sent, &elem(&1, 0)), false)} a Task request#{id_note} directly from Home by naming them, " <>
          "so you were not asked: \"#{mention.text}\". Each recipient decides whether it runs. " <>
          "You can check or update its sender-side status with task_request.list and task_request.update. " <>
          "This is context only, not a request."
      end

    {reply, context}
  end

  defp empty_reply(recipients, true),
    do: "请在 #{Locale.join_names(recipients, true)} 后写明要请求的内容。"

  defp empty_reply(recipients, false),
    do: "Write what you are asking #{Locale.join_names(recipients, false)} for after the names."

  defp strip_workspace_files_block(text) do
    if :binary.match(text, @workspace_files_header) == :nomatch do
      {text, 0}
    else
      {kept, stripped} =
        text
        |> String.split("\n\n")
        |> Enum.reduce({[], 0}, fn block, {acc, count} ->
          case String.split(block, "\n") do
            [@workspace_files_header | lines] when lines != [] ->
              if Enum.all?(lines, &Regex.match?(@workspace_file_line, &1)) do
                {acc, count + length(lines)}
              else
                {[block | acc], count}
              end

            _ ->
              {[block | acc], count}
          end
        end)

      {kept |> Enum.reverse() |> Enum.join("\n\n") |> String.trim(), stripped}
    end
  end

  defp strip_leading_mentions(text) do
    trimmed = String.trim_leading(text)

    case Regex.run(@mention, trimmed, return: :index) do
      [{0, len} | _] ->
        trimmed
        |> binary_part(len, byte_size(trimmed) - len)
        |> strip_leading_mentions()

      _ ->
        trimmed
    end
  end

  # One request per message and person, whatever their ids look like.
  defp key(conversation_id, message_id, grant) do
    "router-mention:" <>
      (:crypto.hash(:sha256, "#{conversation_id}\n#{message_id}\n#{grant}")
       |> Base.url_encode64(padding: false))
  end

  defp accepted_note(sent, zh?) do
    case for({recipient, %{"status" => "accepted"}} <- sent, do: recipient) do
      [] ->
        ""

      [one] ->
        if zh?,
          do: "#{one.name} 已开启自动接受请求，已创建为任务。",
          else: " #{one.name} accepts requests automatically: it is a Task now."

      auto ->
        if zh?,
          do: "#{Locale.join_names(auto, true)} 已开启自动接受请求，已创建为任务。",
          else:
            " #{Locale.join_names(auto, false)} accept requests automatically: theirs are Tasks now."
    end
  end

  defp files_note(%{files: 0}, _zh?), do: ""

  defp files_note(%{files: 1}, true), do: "请求仅包含文字，附件将留在当前对话。"
  defp files_note(%{files: 1}, false), do: " A request carries words only: the file stays here."

  defp files_note(%{files: count}, true),
    do: "请求仅包含文字，这 #{count} 个附件将留在当前对话。"

  defp files_note(%{files: count}, false),
    do: " A request carries words only: the #{count} files stay here."

  defp refusal(:task_request_daily_limit, true), do: "今天发给对方的请求已达上限。"
  defp refusal(:task_request_daily_limit, false), do: "you have sent them all you may today."

  defp refusal(:task_request_pending_limit, true), do: "发给对方的待处理请求过多。"

  defp refusal(:task_request_pending_limit, false),
    do: "too many of your requests to them still wait."

  defp refusal(reason, true) when reason in [:not_found, :no_grant],
    do: "你已无法再向对方发送请求。"

  defp refusal(reason, false) when reason in [:not_found, :no_grant],
    do: "you may no longer send them requests."

  defp refusal(:requester_unknown, true), do: "仅工作区所有者可在此发送请求。"

  defp refusal(:requester_unknown, false),
    do: "only the Workspace's owner can send requests from here."

  defp refusal(_reason, true), do: "请稍后再试。"
  defp refusal(_reason, false), do: "try again shortly."
end
