defmodule SalixIM.ShareMention do
  @moduledoc """
  A person's message to the Group's Router that names people of their People
  for a shared task (`[name](comma:share/<user id>)`: the composer's @ shared
  task mention) starts one shared task with all of them, the rest of the
  message its first message, without the Router's turn
  (`SalixIM.Ports.Collaborations`, owned by the product). Each person named is
  invited to it as from People.

  As for a model mention (`SalixIM.ModelMentionTask`), the committed message
  is delivered to no participant and is the at-most-once receipt: one shared
  task per message. Uploaded workspace files named in the message
  (`(workspace file: /uploads/…)`) are carried into the collaborative task's
  own isolated `/task/<conversation_id>/uploads/` folder before its first
  message is written. Files kept on the sender's computer (`local_file` blocks
  or local path blocks) stay in the Router chat and are stripped from the
  shared message, and the answer says so. A message that also names people
  for Task requests starts nothing and sends nothing: the answer asks for two
  messages, so no half of it runs.

  The Router then answers in the chat with the Task and is told that it
  started and with whom, never its words: no Router reads a shared task.
  """

  require Logger

  alias SalixIM.{ConversationMessage, Locale, ModelMentionTask}
  alias SalixIM.Ports.Collaborations

  @mention ~r/\[([^\]\n]{1,200})\]\(comma:share\/([A-Za-z0-9][A-Za-z0-9_-]{0,127})\)/u
  @request ~r/\[([^\]\n]{1,200})\]\(comma:request\/([A-Za-z0-9][A-Za-z0-9_-]{0,127})\)/u
  @upload ~r/\(workspace file: (\/uploads\/[A-Za-z0-9_-]{22}-[A-Za-z0-9._-]{1,255})\)/

  @type person :: %{id: String.t(), name: String.t()}
  @type mention :: %{
          people: [person(), ...],
          text: String.t(),
          local_files: non_neg_integer(),
          requests: non_neg_integer()
        }

  @doc """
  Unique uploaded workspace paths (`/uploads/<token>-<name>`) referenced by
  `(workspace file: …)` lines in `text`, in order of appearance.
  """
  @spec upload_paths(String.t()) :: [String.t()]
  def upload_paths(text) when is_binary(text) do
    if :binary.match(text, "(workspace file: /uploads/") == :nomatch do
      []
    else
      @upload |> Regex.scan(text, capture: :all_but_first) |> List.flatten() |> Enum.uniq()
    end
  end

  def upload_paths(_text), do: []

  @doc """
  The people a message names for a shared task, in order and each once, their
  names as written, the text with leading share mentions stripped and
  in-sentence share mentions rewritten as `@name` (request mentions and sender
  local-path blocks stripped), how many files on the person's computer the
  message carries and how many request mentions it has. `:none` when it names
  nobody for a shared task.
  """
  @spec parse(String.t(), term()) :: {:ok, mention()} | :none
  def parse(text, content \\ nil)

  def parse(text, content) when is_binary(text) do
    if :binary.match(text, "(comma:share/") == :nomatch do
      :none
    else
      case Regex.scan(@mention, text) do
        [] ->
          :none

        found ->
          has_request? = :binary.match(text, "(comma:request/") != :nomatch

          rest =
            text
            |> strip_leading_mentions()
            |> then(fn body ->
              Regex.replace(@mention, body, fn _whole, name, _id -> "@" <> String.trim(name) end)
            end)
            |> then(fn body ->
              if has_request?, do: String.replace(body, @request, ""), else: body
            end)
            |> String.trim()

          {clean_text, stripped_local_paths} = ModelMentionTask.strip_local_files_block(rest)
          has_uploads? = upload_paths(clean_text) != []

          local_files =
            stripped_local_paths + length(ConversationMessage.local_file_refs(content))

          clean_text =
            if local_files > 0 and not has_uploads? and
                 clean_text == ModelMentionTask.attached_only_text() do
              ""
            else
              clean_text
            end

          {:ok,
           %{
             people:
               found
               |> Enum.map(fn [_whole, name, id] ->
                 trimmed = String.trim(name)
                 %{id: id, name: if(trimmed == "", do: id, else: trimmed)}
               end)
               |> Enum.uniq_by(& &1.id),
             text: clean_text,
             local_files: local_files,
             requests: if(has_request?, do: length(Regex.scan(@request, text)), else: 0)
           }}
      end
    end
  end

  def parse(_text, _content), do: :none

  @doc """
  Starts the shared task the committed message `message_id` of `user_id` asks
  for in the Router conversation `conversation`, and answers in it.
  """
  @spec start(String.t(), map(), String.t(), String.t() | nil, mention(), keyword()) :: :ok
  def start(group_id, conversation, message_id, user_id, mention, opts \\ []) do
    zh? = Locale.zh?(opts[:locale])

    {reply, context} =
      cond do
        mention.requests > 0 ->
          {[
             text(
               if zh? do
                 "协作任务与请求不能放在同一条消息中，本次未发起协作也未发送请求，请分开发送。"
               else
                 "A collaboration and requests cannot share a message: nothing was started or sent. " <>
                   "Send them as two messages."
               end
             )
           ], nil}

        mention.text == "" ->
          {[
             text(
               if zh? do
                 "请在 #{Locale.join_names(mention.people, true)} 后写明要协作的内容。"
               else
                 "Write what to work on with #{Locale.join_names(mention.people, false)} after the names."
               end
             )
           ], nil}

        true ->
          group_id
          |> deliver(conversation, message_id, user_id, mention)
          |> answer(mention, zh?)
      end

    ModelMentionTask.answer(
      group_id,
      conversation["conversation_id"],
      conversation["router_agent_id"],
      "share-mention:" <> message_id,
      reply
    )

    if context,
      do:
        ModelMentionTask.tell_router(
          group_id,
          "share-mention:" <> message_id,
          context,
          "shared_task"
        )

    :ok
  end

  defp deliver(group_id, conversation, message_id, user_id, mention)
       when is_binary(user_id) and user_id not in ["", "current"] do
    Collaborations.start_from_router(
      group_id,
      user_id,
      Enum.map(mention.people, & &1.id),
      mention.text,
      key(conversation["conversation_id"], message_id)
    )
  end

  defp deliver(_group_id, _conversation, _message_id, _user_id, _mention),
    do: {:error, :host_unknown}

  defp answer({:ok, %{"task_id" => task_id} = task}, mention, zh?) do
    ref =
      %{
        "type" => "conversation_ref",
        "conversation_id" => task_id,
        "kind" => "agent_task",
        "presentation" => "inline"
      }
      |> then(fn block ->
        case task["group_id"] do
          group_id when is_binary(group_id) and group_id != "" ->
            Map.put(block, "group_id", group_id)

          _ ->
            block
        end
      end)

    started =
      if zh? do
        "已与 #{Locale.join_names(mention.people, true)} 发起协作任务，邀请已发送至对方收件箱。" <>
          ModelMentionTask.local_files_note(mention.local_files, true)
      else
        "Started a collaboration with #{Locale.join_names(mention.people, false)}. " <>
          "They are invited to it in their Inbox." <>
          ModelMentionTask.local_files_note(mention.local_files, false)
      end

    {[
       text(started),
       ref
     ],
     "The person started a collaboration with #{Locale.join_names(mention.people, false)} directly from Home " <>
       "(conversation #{task_id}), so you were not asked. You cannot read it: what is said in it " <>
       "belongs to its people. This is context only, not a request."}
  end

  defp answer({:error, {:upload, path, reason}}, mention, zh?) do
    Logger.warning("salix shared task upload share failed reason=#{inspect(reason)}")

    msg =
      if zh? do
        "无法与 #{Locale.join_names(mention.people, true)} 发起协作任务：#{ModelMentionTask.upload_name(path)} 未能传递过去，请重新附加。"
      else
        "Could not start a collaboration with #{Locale.join_names(mention.people, false)}: " <>
          "#{ModelMentionTask.upload_name(path)} could not be passed to it; attach it again."
      end

    {[text(msg)], nil}
  end

  defp answer({:error, reason}, mention, zh?) do
    Logger.info("salix shared task from Home not started reason=#{inspect(reason)}")

    msg =
      if zh? do
        "无法与 #{Locale.join_names(mention.people, true)} 发起协作任务：#{refusal(reason, true)}"
      else
        "Could not start a collaboration with #{Locale.join_names(mention.people, false)}: #{refusal(reason, false)}"
      end

    {[text(msg)], nil}
  end

  # One shared task per message, whatever its ids look like (a request id
  # takes letters, digits, `_` and `-`).
  defp key(conversation_id, message_id) do
    "router-share-" <>
      (:crypto.hash(:sha256, "#{conversation_id}\n#{message_id}")
       |> Base.url_encode64(padding: false))
  end

  defp text(words), do: %{"type" => "text", "text" => words}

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

  defp refusal(:billing_unavailable, true), do: "额度不足。"
  defp refusal(:billing_unavailable, false), do: "not enough credits."

  defp refusal({:bad_request, "people is required"}, true), do: "请至少选择一位伙伴。"

  defp refusal({:bad_request, "people are other people's user ids"}, true),
    do: "只能邀请其他伙伴加入协作任务。"

  defp refusal({:bad_request, "everyone must be among your People"}, true),
    do: "对方已不在你的伙伴列表中。"

  defp refusal({:bad_request, "content is required"}, true), do: "请写明要协作的内容。"
  defp refusal({:bad_request, "content is too long"}, true), do: "内容过长，请精简后重试。"
  defp refusal({:bad_request, "title is too long"}, true), do: "标题过长，请精简后重试。"

  defp refusal({:bad_request, "at most " <> rest}, true) do
    case Integer.parse(rest) do
      {limit, _} when limit > 0 -> "最多同时邀请 #{limit} 位伙伴。"
      _ -> "邀请人数超过上限。"
    end
  end

  defp refusal({:bad_request, _message}, true), do: "请求参数无效，请检查后重试。"

  defp refusal({:bad_request, message}, false) when is_binary(message) and message != "",
    do: message

  defp refusal(reason, true) when reason in [:forbidden, :host_unknown],
    do: "仅工作区所有者可在此发起协作任务。"

  defp refusal(reason, false) when reason in [:forbidden, :host_unknown],
    do: "only the Workspace's owner can start one from here."

  defp refusal(reason, true) when reason in [:not_found, :not_contact],
    do: "对方已不在你的伙伴列表中。"

  defp refusal(reason, false) when reason in [:not_found, :not_contact],
    do: "they are no longer among your People."

  defp refusal(_reason, true), do: "请稍后再试。"
  defp refusal(_reason, false), do: "try again shortly."
end
