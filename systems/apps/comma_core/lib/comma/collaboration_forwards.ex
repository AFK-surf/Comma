defmodule Comma.CollaborationForwards do
  @moduledoc """
  A person sends what one Message of their own Router chat or Task says into
  a Team Workspace's Task together they are in: its words and its files, as
  an ordinary Message they write there (`forward/5`).

  The copy goes one way and carries nothing that leads back. Only the
  Message's text blocks pass, without Comma markers, file lists, Comma links
  or workspace paths of the source; tool calls and results, cards, thinking,
  Conversation references and local files stay behind. An `@` of those words
  becomes `＠`, so they name no one in the Task: only the person's own note
  can call its Worker. The files and images
  an Agent attached to it are placed into the Task's own
  `/task/<id>/uploads/` folder — copied into a target-owned blob when crossing
  Tenant boundaries (e.g. personal Workspace into a Team Workspace) so later
  source Tenant erasure never breaks Team attachments, and linked by reference
  within the same Tenant — under a name
  that only the same person sending the same file again reaches. Nothing of
  the source Group, Conversation or Message is written in the Task, and
  nothing of the Task becomes readable to the source's Router.

  `post/7` writes words and files already in the Task's folder as the
  person, for any other one-way copy into a Task together.
  """

  alias Comma.{Collaborations, ConversationAttachments, Conversations}

  @note_max_chars 2_000
  @attachments_max 20
  @carried_types ~w(file image)
  @attached_files_header "Attached files in your workspace:"
  @attached_only_text "I've attached some files:"
  @file_list_headers [
    @attached_files_header,
    @attached_only_text,
    "Attached local files on the sender's computer:"
  ]

  @request_id_max_bytes 128
  @forwarded_actors ~w(user agent)
  @source_keys ~w(source_group_id source_conversation_id source_message_id)

  @comma_fence ~r/(```|~~~)comma:[\s\S]*?(?:\1|\z)/u
  @file_line ~r/^- .+ \((?:workspace file|local path): .+\)[ \t]*$/um
  @internal_link ~r/\[([^\]\n]*)\]\((?:comma:|\/)[^)\s]*\)/u
  # Word boundaries are ASCII, as in the clients' preview: under `u` PCRE
  # counts a CJK character as `\w`, which would keep a path or link that
  # follows one.
  @comma_uri ~r/<?(?<![A-Za-z0-9_])comma:[^\s)\]>]*>?/u
  @internal_path ~r{(?<![A-Za-z0-9_./~-])/(?:uploads|drive|task|tasks|org|memory|workspace|\.runtime|\.conversation-attachments)(?:/[^\s)\]"'`<>]*)?}u

  @doc """
  `user` sends Message `source_message_id` of their own `source_group_id` /
  `source_conversation_id` into Task together `task_id` of `group_id`, with
  an optional `note` before it. `include_attachments` (default `true`) or
  `attachment_ids` (attachment indexes of the Message, as its download route
  names them) choose the files that go with it. `client_request_id` makes a
  retry the same send.

  The target must be a Task of an active Team Workspace that `user` hosts or
  is an active member of, and not closed. The source must be a person's or
  an Agent's Message of a Conversation of a Workspace `user` owns and may
  read now: their personal Workspace or their Team Workspace of the Task's
  Organization, never a Team Workspace of another Organization (`:forbidden`).
  Answers the Task as `Comma.Conversations.member_send_message/6` does.
  """
  def forward(user, session, group_id, task_id, attrs)
      when is_binary(group_id) and is_binary(task_id) and is_map(attrs) do
    with {:ok, source} <- source(attrs),
         {:ok, note} <- note(attrs["note"]),
         {:ok, request_id} <- request_id(attrs["client_request_id"]),
         {:ok, target} <- target(user, session, group_id, task_id),
         {:ok, source_scope, message} <-
           Conversations.owner_message(
             user,
             session,
             source.group_id,
             source.conversation_id,
             source.message_id
           ),
         true <- message["actor_type"] in @forwarded_actors || {:error, :not_found},
         :ok <- same_organization(source_scope, target),
         {:ok, attachments} <- attachments(source_scope, message, attrs),
         text = forwarded_text(note, message, source),
         true <-
           text != "" or attachments != [] or {:error, {:bad_request, "nothing to forward"}},
         {:ok, files} <- link_files(user, target, task_id, attachments, request_id) do
      post(user, session, group_id, task_id, text, files, request_id)
    end
  end

  def forward(_user, _session, _group_id, _task_id, _attrs), do: {:error, :not_found}

  @doc """
  Writes `text`, with `files` (`%{"name", "path"}` already in the Task's own
  `/task/<task_id>/` folder) listed after it, in Task together `task_id` of
  `group_id` as `user`: its host or an active member, in an open Task of a
  Team Workspace, as `forward/5` checks.
  """
  def post(user, session, group_id, task_id, text, files, request_id)
      when is_binary(group_id) and is_binary(task_id) and is_binary(text) and is_list(files) and
             is_binary(request_id) do
    with {:ok, target} <- target(user, session, group_id, task_id),
         :ok <- task_files(task_id, files) do
      Conversations.task_together_post(
        user,
        session,
        target,
        task_id,
        compose(text, files),
        request_id
      )
    end
  end

  def post(_user, _session, _group_id, _task_id, _text, _files, _request_id),
    do: {:error, {:bad_request, "text, files and request id are required"}}

  defp task_files(task_id, files) do
    folder = "/task/" <> task_id <> "/"

    if Enum.all?(files, &task_file?(&1, folder)),
      do: :ok,
      else: {:error, {:bad_request, "files must be in the Task's own folder"}}
  end

  defp task_file?(%{"name" => name, "path" => path}, folder)
       when is_binary(name) and is_binary(path) do
    String.starts_with?(path, folder) and not String.contains?(path, ["\\", <<0>>, "\n", " "]) and
      ".." not in String.split(path, "/") and not String.contains?(name, ["\n", "(", ")"])
  end

  defp task_file?(_file, _folder), do: false

  # A Team Workspace of another Organization is not a source: its words stay
  # in that Organization.
  defp same_organization(%{"kind" => "team", "org_id" => source_org}, %{"org_id" => target_org})
       when source_org != target_org,
       do: {:error, :forbidden}

  defp same_organization(_source, _target), do: :ok

  defp source(%{
         "source_group_id" => group_id,
         "source_conversation_id" => conversation_id,
         "source_message_id" => message_id
       })
       when is_binary(group_id) and group_id != "" and is_binary(conversation_id) and
              conversation_id != "" and is_binary(message_id) and message_id != "",
       do: {:ok, %{group_id: group_id, conversation_id: conversation_id, message_id: message_id}}

  defp source(_attrs),
    do:
      {:error,
       {:bad_request,
        "source_group_id, source_conversation_id and source_message_id are required"}}

  defp note(nil), do: {:ok, ""}

  defp note(note) when is_binary(note) do
    note = String.trim(note)

    if String.length(note) <= @note_max_chars,
      do: {:ok, note},
      else: {:error, {:bad_request, "note is at most #{@note_max_chars} characters"}}
  end

  defp note(_note), do: {:error, {:bad_request, "note must be text"}}

  # A Task of an active Team Workspace the caller hosts or is an active
  # member of, still open.
  defp target(user, session, group_id, task_id) do
    with {:ok, scope} <- Collaborations.task_scope(user, session, group_id, task_id),
         true <- scope["kind"] == "team" || {:error, :forbidden},
         :ok <- Collaborations.open_task(scope, task_id) do
      {:ok, scope}
    end
  end

  # The Message's files that go: all of them, none, or those named. A name
  # that is not one of its files is a file that does not exist.
  defp attachments(scope, message, attrs) do
    carried = carried_indexes(message)

    indexes =
      case attrs do
        %{"attachment_ids" => ids} when is_list(ids) -> named_indexes(ids, carried)
        %{"attachment_ids" => nil} -> default_indexes(attrs, carried)
        %{"attachment_ids" => _ids} -> {:error, {:bad_request, "attachment_ids must be a list"}}
        _attrs -> default_indexes(attrs, carried)
      end

    with {:ok, indexes} <- indexes,
         true <-
           length(indexes) <= @attachments_max ||
             {:error, {:bad_request, "at most #{@attachments_max} files at once"}} do
      Enum.reduce_while(indexes, {:ok, []}, fn index, {:ok, acc} ->
        case ConversationAttachments.open_message(scope, message, index) do
          {:ok, attachment} -> {:cont, {:ok, [{index, attachment} | acc]}}
          {:error, _reason} -> {:halt, {:error, :not_found}}
        end
      end)
      |> case do
        {:ok, opened} -> {:ok, Enum.reverse(opened)}
        error -> error
      end
    end
  end

  defp default_indexes(attrs, carried) do
    case Map.get(attrs, "include_attachments", true) do
      include when include in [true, nil] -> {:ok, carried}
      false -> {:ok, []}
      _other -> {:error, {:bad_request, "include_attachments must be true or false"}}
    end
  end

  defp named_indexes(ids, carried) do
    Enum.reduce_while(Enum.uniq(ids), {:ok, []}, fn id, {:ok, acc} ->
      with {:ok, index} <- parse_index(id),
           true <- index in carried do
        {:cont, {:ok, [index | acc]}}
      else
        _ -> {:halt, {:error, :not_found}}
      end
    end)
    |> case do
      {:ok, indexes} -> {:ok, indexes |> Enum.reverse() |> Enum.uniq()}
      error -> error
    end
  end

  defp parse_index(id) when is_integer(id) and id >= 0, do: {:ok, id}
  defp parse_index(id) when is_binary(id), do: ConversationAttachments.parse_index(id)
  defp parse_index(_id), do: {:error, :not_found}

  # Files and images an Agent attached to the Message; cards and anything
  # else it made are not files, and a person's own uploads are named by
  # workspace path, which stays behind.
  defp carried_indexes(%{"actor_type" => "agent", "content" => content})
       when is_list(content) do
    for {block, index} <- Enum.with_index(content),
        is_map(block),
        block["type"] in @carried_types,
        ConversationAttachments.downloadable?(block),
        do: index
  end

  defp carried_indexes(_message), do: []

  defp link_files(user, target, task_id, attachments, request_id) do
    client = Comma.Salix.Client.impl()

    Enum.reduce_while(attachments, {:ok, []}, fn {index, attachment}, {:ok, acc} ->
      key = file_key(user, request_id, index, attachment)

      case client.link_task_file(target, task_id, attachment, key) do
        {:ok, %{"path" => path, "name" => name}} ->
          {:cont, {:ok, [%{"name" => name, "path" => path} | acc]}}

        {:error, _reason} = error ->
          {:halt, error}
      end
    end)
    |> case do
      {:ok, files} -> {:ok, Enum.reverse(files)}
      error -> error
    end
  end

  # Only the same person sending the same file again names the same file: a
  # request id that someone else read in the Task reaches none of theirs.
  # The key has no `-`, which ends it in the stored name.
  defp file_key(user, request_id, index, %{source: {_scope, _agent, ref}}),
    do:
      "f" <>
        (:crypto.hash(
           :sha256,
           Enum.join([user["id"], request_id, Integer.to_string(index), ref["hash"]], "\n")
         )
         |> binary_part(0, 12)
         |> Base.encode16(case: :lower))

  defp request_id(nil), do: {:ok, new_request_id()}

  defp request_id(id) when is_binary(id) do
    case String.trim(id) do
      "" ->
        {:ok, new_request_id()}

      trimmed when byte_size(trimmed) <= @request_id_max_bytes ->
        {:ok, trimmed}

      _long ->
        {:error, {:bad_request, "client_request_id is at most #{@request_id_max_bytes} bytes"}}
    end
  end

  defp request_id(_id), do: {:error, {:bad_request, "client_request_id must be text"}}

  defp new_request_id,
    do: "req_" <> Base.url_encode64(SystemsRuntime.Proc.random_bytes(9), padding: false)

  defp forwarded_text(note, message, source) do
    [note, message |> message_text() |> clean(source) |> unmention()]
    |> Enum.reject(&(&1 == ""))
    |> Enum.join("\n\n")
  end

  defp message_text(%{"content" => content}) when is_binary(content), do: content

  defp message_text(%{"content" => content}) when is_list(content) do
    content
    |> Enum.flat_map(fn
      %{"type" => "text", "text" => text} when is_binary(text) -> [text]
      _other -> []
    end)
    |> Enum.join("\n\n")
  end

  defp message_text(_message), do: ""

  # Words only: no Comma markers, file lists, Comma links or workspace paths
  # of the source.
  defp clean(text, source) do
    text
    |> String.replace(@comma_fence, "")
    |> String.replace(@file_line, "")
    |> String.replace(@internal_link, "\\1")
    |> String.replace(@comma_uri, "")
    |> String.replace(@internal_path, &Path.basename/1)
    |> String.replace(Map.values(source) ++ @source_keys, "")
    |> String.split("\n")
    |> Enum.reject(&(String.trim(&1) in @file_list_headers))
    |> Enum.join("\n")
    |> String.replace(~r/\n{3,}/u, "\n\n")
    |> String.trim()
  end

  # The source's words name no one in the Task: an `@Comma` in them would
  # be the sender's own command to its Worker. Only the sender's note does.
  defp unmention(text), do: String.replace(text, "@", "＠")

  defp compose(text, []), do: text

  defp compose(text, files) do
    lines = Enum.map(files, &"- #{&1["name"]} (workspace file: #{&1["path"]})")
    body = if String.trim(text) == "", do: @attached_only_text, else: text
    body <> "\n\n" <> Enum.join([@attached_files_header | lines], "\n")
  end
end
