defmodule SalixIM.ModelMentionTask do
  @moduledoc """
  A person's message to the Group's Router that names a model
  (`[name](comma:model/<id>)`, or `comma:model/<id>?effort=<effort>`: the
  composer's @ model mention) starts a Task with that model and the rest of
  the message, without the Router's turn.

  `SalixIM.RouterConversationInput` commits the message delivered to no
  participant: the committed Message is the at-most-once receipt, as for a
  control command. The Task is the Group's Task agent's
  (`SalixIM.TaskPlacement.create_task_conversation/3`), delegated by the
  Router, at the Group's default place; the person who asked owns it and
  writes its first Message, their words. Naming a model chooses it as the menu
  lists it: subscriptions serve it first, and an API key when none can.

  The files the person attached reach the Task: an upload the words name
  (`(workspace file: /uploads/…)`, in the Router's VFS) is shared into the
  Task agent's VFS at the same path before the Task starts. A file kept on the
  person's computer (a `local_file` block) is bound to its one Message and is
  not; the Router's answer says so.

  The Router then answers in the chat with the Task (a `conversation_ref`
  block), or why none started, and is told what happened without a round of
  its own (`no_wake`): its next round knows the Task.
  """

  require Logger

  alias SalixIM.{ConversationMessage, ConversationServer, GroupDirectory, Locale}
  alias SalixIM.{RouterConversationInput, TaskPlacement}
  alias SalixIM.Ports.{AgentWorkspace, TaskCreate}

  @mention ~r/\[([^\]\n]{0,200})\]\(comma:model\/([A-Za-z0-9][A-Za-z0-9._:\/@+-]{0,255}?)(?:\?effort=([a-z_]{1,32}))?\)/u
  # An attachment the composer uploaded (`Comma.GroupFiles`), as its words name it.
  @upload ~r/\(workspace file: (\/uploads\/[A-Za-z0-9_-]{22}-[A-Za-z0-9._-]{1,255})\)/
  @local_files_header "Attached local files on the sender's computer:"
  @local_file_line ~r/\A- .+ \(local path: .+\)\z/
  @attached_only_text "I've attached some files:"
  @title_bytes 120

  @type mention :: %{
          model: String.t(),
          effort: String.t() | nil,
          name: String.t(),
          text: String.t(),
          uploads: [String.t()],
          local_files: non_neg_integer()
        }

  @doc """
  The first model a message names, its effort if it says one, its name as
  written, the text without the model mentions, the uploads the text names and
  how many files on the person's computer `content` carries. `:none` when it
  names none.
  """
  @spec parse(String.t(), term()) :: {:ok, mention()} | :none
  def parse(text, content \\ nil)

  def parse(text, content) when is_binary(text) do
    if :binary.match(text, "(comma:model/") == :nomatch do
      :none
    else
      case Regex.run(@mention, text) do
        [_whole, name, model | effort] ->
          rest = text |> String.replace(@mention, "") |> String.trim()

          {:ok,
           %{
             model: model,
             effort: Enum.find(effort, &(&1 != "")),
             name: String.trim(name),
             text: rest,
             uploads: uploads_named(rest),
             local_files: length(ConversationMessage.local_file_refs(content))
           }}

        nil ->
          :none
      end
    end
  end

  def parse(_text, _content), do: :none

  @doc """
  Starts the Task the committed message `message_id` of `user_id` asks for in
  the Router conversation `conversation`, and answers in it.
  """
  @spec start(String.t(), map(), String.t(), String.t() | nil, mention(), keyword()) :: :ok
  def start(group_id, conversation, message_id, user_id, mention, opts \\ []) do
    router = conversation["router_agent_id"]
    conversation_id = conversation["conversation_id"]
    zh? = Locale.zh?(opts[:locale])

    {reply, context} =
      case create(group_id, router, conversation_id, message_id, user_id, mention) do
        {:ok, %{"conversation_id" => task_id}} ->
          started =
            if zh? do
              "已使用 #{model_name(mention)} 创建任务。" <>
                local_files_note(mention.local_files, true)
            else
              "Started a Task with #{model_name(mention)}." <>
                local_files_note(mention.local_files, false)
            end

          {[
             text_block(started),
             %{
               "type" => "conversation_ref",
               "conversation_id" => task_id,
               "kind" => "agent_task",
               "presentation" => "inline"
             }
           ],
           "The person started a Task directly from Home by naming a model, so you were not asked: " <>
             "\"#{title(mention.text)}\" (conversation #{task_id}) runs with #{model_name(mention)}. " <>
             "It is in your Task list; their words were its first message. This is context only, not a request."}

        {:error, {:upload, path, reason}} ->
          Logger.warning("salix model task upload share failed reason=#{inspect(reason)}")

          msg =
            if zh? do
              "无法使用 #{model_name(mention)} 创建任务：#{upload_name(path)} 未能传递过去，请重新附加。"
            else
              "Could not start a Task with #{model_name(mention)}: " <>
                "#{upload_name(path)} could not be passed to it; attach it again."
            end

          {[text_block(msg)], nil}

        {:error, :empty} ->
          msg =
            if zh?,
              do: "请在模型名称后写明任务内容。",
              else: "Write what the Task should do after the model."

          {[text_block(msg)], nil}

        {:error, reason} ->
          msg =
            if zh? do
              "无法使用 #{model_name(mention)} 创建任务：#{refusal(reason, true)}"
            else
              "Could not start a Task with #{model_name(mention)}: #{refusal(reason, false)}"
            end

          {[text_block(msg)], nil}
      end

    answer(group_id, conversation_id, router, "model-task:" <> message_id, reply)
    if context, do: tell_router(group_id, "model-task:" <> message_id, context)
    :ok
  end

  @doc """
  Starts a Task from the New task window (`CommaWeb.WindowTasks`) as a model
  mention in Home does, without the message in Home: `model_choice` runs it,
  or the Workspace's Task model when it is nil,
  `text` is its first Message, and the uploads `text` names are shared into it
  first. `work_device` (checked by the window) is the caller's computer its
  Worker works on (`SalixIM.WorkDevice`). Made once per `request_id` of `user_id`.
  Answers the Task as soon as it is made, for the window to open it; the
  Router is told after, off the request and without a round of its own.
  """
  @spec start_from_window(String.t(), String.t(), String.t(), String.t(), map()) ::
          {:ok, map()} | {:error, term()}
  def start_from_window(
        group_id,
        router,
        user_id,
        request_id,
        %{text: text} = asked
      )
      when is_binary(text) and text != "" do
    choice = asked[:model_choice]
    runs_on = asked[:runs_on]
    runtime_model = asked[:runtime_model]

    mention = %{
      model_choice: choice,
      runs_on: runs_on,
      runtime_model: runtime_model,
      name: window_model_name(choice, runs_on, runtime_model),
      text: text,
      uploads: uploads_named(text),
      local_files: 0
    }

    with :ok <- share_uploads(group_id, router, mention.uploads),
         {:ok, %{"conversation_id" => task_id} = created} <-
           create_task(
             group_id,
             router,
             user_id,
             mention,
             "comma-window-task:" <> user_id <> ":" <> request_id,
             SalixIM.WorkDevice.put(%{"origin_agent_id" => router}, asked[:work_device])
           ) do
      tell_router_later(
        group_id,
        "window-task:" <> user_id <> ":" <> request_id,
        "The person started a Task from the New task window, so you were not asked: " <>
          "\"#{title(text)}\" (conversation #{task_id}) runs with #{mention.name}. " <>
          "It is in your Task list; their words were its first message. This is context only, not a request."
      )

      {:ok, created}
    end
  end

  @doc """
  Why a Task the window asked for was refused, as the person reads it: the
  model, its effort or place, or a file it names. `:error` for a failure the
  same request may get past when tried again (the Group, its Task agent, the
  Task's create), whose Task may even have been made.
  """
  @spec refusal_message(term(), keyword()) :: {:ok, String.t()} | :error
  def refusal_message(reason, opts \\ [])

  def refusal_message({:upload, path, _reason}, opts) do
    if Locale.zh?(opts[:locale]) do
      {:ok, "#{upload_name(path)} 未能传递至该任务，请重新附加。"}
    else
      {:ok, "#{upload_name(path)} could not be passed to the Task; attach it again."}
    end
  end

  def refusal_message({:runs_on, :device_offline, _source}, opts) do
    if Locale.zh?(opts[:locale]) do
      {:ok, "该 Monoid 工作区当前离线，请待恢复后再试或选择其他工作区。"}
    else
      {:ok, "That Monoid workspace is offline. Try again when it is back, or choose another."}
    end
  end

  def refusal_message({:runs_on, :device_not_found, _source}, opts) do
    if Locale.zh?(opts[:locale]) do
      {:ok, "该 Monoid 工作区已断开连接。"}
    else
      {:ok, "That Monoid workspace is no longer connected."}
    end
  end

  def refusal_message({:model, {:not_on_stillfail, _models}}, opts) do
    if Locale.zh?(opts[:locale]) do
      {:ok, "该 Monoid 工作区不支持所选模型，请更换其他模型或使用工作区默认模型。"}
    else
      {:ok,
       "That Monoid workspace does not support the selected model. Choose another model or Workspace default."}
    end
  end

  def refusal_message({:model, :model_not_served}, opts),
    do: {:ok, refusal(:model_not_served, Locale.zh?(opts[:locale]))}

  def refusal_message({:model, _reason} = reason, opts),
    do: {:ok, refusal(reason, Locale.zh?(opts[:locale]))}

  def refusal_message({:runs_on, _reason, _source} = reason, opts),
    do: {:ok, refusal(reason, Locale.zh?(opts[:locale]))}

  def refusal_message({:bound_runs_on, _bound} = reason, opts),
    do: {:ok, refusal(reason, Locale.zh?(opts[:locale]))}

  def refusal_message({:bound_model, _provider} = reason, opts),
    do: {:ok, refusal(reason, Locale.zh?(opts[:locale]))}

  def refusal_message(reason, opts)
      when reason in [:invalid_model_configuration, :model_not_served, :router_changed],
      do: {:ok, refusal(reason, Locale.zh?(opts[:locale]))}

  def refusal_message(_reason, _opts), do: :error

  defp window_model_name(_model, %{"kind" => "station"}, %{"provider" => p, "model" => m}),
    do: "#{p} (#{m}) on Monoid"

  defp window_model_name(_model, %{"kind" => "station"}, %{"provider" => p}),
    do: "#{p} on Monoid"

  defp window_model_name(_model, %{"kind" => "station"}, nil),
    do: "the Monoid workspace's default model"

  defp window_model_name(%{"model" => model}, _runs_on, _runtime_model), do: model

  defp window_model_name(%{"kind" => "platform"}, _runs_on, _runtime_model),
    do: "Comma's built-in model"

  defp window_model_name(nil, _runs_on, _runtime_model), do: "the Workspace's Task model"

  defp create(_group_id, _router, _conversation_id, _message_id, _user_id, %{text: ""}),
    do: {:error, :empty}

  defp create(group_id, router, conversation_id, message_id, user_id, mention) do
    with :ok <- share_uploads(group_id, router, mention.uploads) do
      create_task(
        group_id,
        router,
        user_id,
        mention,
        "comma-model-task:" <> conversation_id <> ":" <> message_id,
        %{
          "origin_agent_id" => router,
          "parent_conversation_id" => conversation_id,
          "parent_message_id" => message_id
        }
      )
    end
  end

  # Without a model or explicit station the Task runs in Salix with the Workspace's Task model.
  defp create_task(group_id, router, user_id, mention, client_request_id, source_refs) do
    choice =
      cond do
        is_map(mention[:runs_on]) ->
          %{"runs_on" => mention.runs_on}
          |> put_present("model", mention[:runtime_model])

        mention[:model_choice] ->
          %{"model" => mention.model_choice}

        mention[:model] ->
          model =
            %{"kind" => "catalog", "model" => mention.model, "allow_paid" => true}
            |> put_present("reasoning_effort", mention.effort)

          %{"model" => model}

        true ->
          %{"runs_on" => %{"kind" => "salix"}}
      end

    TaskPlacement.create_task_conversation(
      group_id,
      router,
      choice
      |> Map.merge(%{
        "content" => mention.text,
        "title" => title(mention.text),
        "client_request_id" => client_request_id,
        "source_refs" => source_refs
      })
      |> owned_by(user_id)
    )
  end

  # Each upload is shared, not copied, into the Task agent's VFS where the
  # words say it is, before the Task's first Message can reach it.
  defp share_uploads(_group_id, _router, []), do: :ok

  defp share_uploads(group_id, router, paths) do
    with {:ok, worker} <- task_worker(group_id) do
      Enum.reduce_while(paths, :ok, fn path, :ok ->
        with {:ok, ref} <- AgentWorkspace.file_ref(router, path),
             {:ok, _file} <- AgentWorkspace.put_ref(worker, path, ref) do
          {:cont, :ok}
        else
          {:error, reason} -> {:halt, {:error, {:upload, path, reason}}}
        end
      end)
    end
  end

  defp task_worker(group_id) do
    with {:ok, group} <- group(group_id),
         {:ok, worker} <-
           TaskCreate.task_worker(%{tenant_id: group["tenant_id"], group_id: group_id}) do
      {:ok, worker}
    else
      {:error, {:group, _reason}} = error -> error
      {:error, reason} -> {:error, {:task_worker, reason}}
    end
  end

  defp group(group_id) do
    case GroupDirectory.get_group(group_id) do
      {:ok, group} -> {:ok, group}
      {:error, reason} -> {:error, {:group, reason}}
    end
  end

  defp uploads_named(text) do
    if :binary.match(text, "(workspace file: /uploads/") == :nomatch do
      []
    else
      @upload |> Regex.scan(text, capture: :all_but_first) |> List.flatten() |> Enum.uniq()
    end
  end

  @doc false
  def upload_name(path) do
    case Regex.run(~r/\A\/uploads\/[A-Za-z0-9_-]{22}-(.+)\z/, path) do
      [_path, name] -> name
      nil -> path
    end
  end

  @doc false
  def strip_local_files_block(text) when is_binary(text) do
    if :binary.match(text, @local_files_header) == :nomatch do
      {text, 0}
    else
      {kept, stripped} =
        text
        |> String.split("\n\n")
        |> Enum.reduce({[], 0}, fn block, {acc, count} ->
          case String.split(block, "\n") do
            [@local_files_header | lines] when lines != [] ->
              if Enum.all?(lines, &Regex.match?(@local_file_line, &1)) do
                {acc, count + length(lines)}
              else
                {[block | acc], count}
              end

            _ ->
              {[block | acc], count}
          end
        end)

      cleaned = kept |> Enum.reverse() |> Enum.join("\n\n") |> String.trim()

      if stripped > 0 and cleaned == @attached_only_text do
        {"", stripped}
      else
        {cleaned, stripped}
      end
    end
  end

  @doc false
  def attached_only_text, do: @attached_only_text

  @doc false
  def local_files_note(0, _zh?), do: ""

  def local_files_note(1, true),
    do: "电脑本地文件将留在主页，请在任务中重新附加。"

  def local_files_note(1, false),
    do: " The file from your computer stays in Home: attach it to the Task."

  def local_files_note(count, true),
    do: "电脑上的 #{count} 个本地文件将留在主页，请在任务中重新附加。"

  def local_files_note(count, false),
    do: " The #{count} files from your computer stay in Home: attach them to the Task."

  # The words are the person's: they own the Task and write its first Message.
  defp owned_by(attrs, user_id) when is_binary(user_id) and user_id not in ["", "current"],
    do: Map.merge(attrs, %{"owner_user_id" => user_id, "initial_author" => "owner"})

  defp owned_by(attrs, _user_id), do: attrs

  defp title(text) do
    line = text |> String.split("\n", parts: 2) |> hd() |> String.trim()

    if byte_size(line) <= @title_bytes,
      do: line,
      else: String.slice(line, 0, @title_bytes - 1) <> "…"
  end

  defp model_name(%{name: name, model: model}) when is_binary(name) do
    case name |> String.trim() |> String.trim_leading("@") |> String.trim() do
      "" -> model
      cleaned -> cleaned
    end
  end

  defp model_name(%{model: model}), do: model

  defp refusal(:router_changed, true), do: "当前分组的 Router 已变更，请重新发送。"
  defp refusal(:router_changed, false), do: "the Group's Router changed; send it again"

  defp refusal(:invalid_model_configuration, true), do: "该模型不支持所选思考强度。"
  defp refusal(:invalid_model_configuration, false), do: "the model does not take that effort"

  defp refusal(:model_not_served, true),
    do: "当前工作区没有可用账号支持该模型，请连接相应账号或更换其他模型。"

  defp refusal(:model_not_served, false),
    do:
      "no enabled account of this workspace serves that model; connect one or pick another model"

  defp refusal({:model, _reason} = refusal, zh?),
    do: TaskPlacement.user_message(refusal, locale: if(zh?, do: "zh-CN", else: "en"))

  defp refusal({:runs_on, _reason, _source} = refusal, zh?),
    do: TaskPlacement.user_message(refusal, locale: if(zh?, do: "zh-CN", else: "en"))

  defp refusal({:bound_runs_on, _bound} = refusal, zh?),
    do: TaskPlacement.user_message(refusal, locale: if(zh?, do: "zh-CN", else: "en"))

  defp refusal({:bound_model, _provider} = refusal, zh?),
    do: TaskPlacement.user_message(refusal, locale: if(zh?, do: "zh-CN", else: "en"))

  defp refusal({:group, _reason} = refusal, zh?),
    do: TaskPlacement.user_message(refusal, locale: if(zh?, do: "zh-CN", else: "en"))

  defp refusal(reason, true) do
    Logger.info("salix model mention task refused reason=#{inspect(reason)}")
    "请稍后再试。"
  end

  defp refusal(reason, false), do: inspect(reason)

  defp text_block(text), do: %{"type" => "text", "text" => text}

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  @doc """
  The Router's line in Home, delivered to no one, made once per
  `client_request_id` (also `SalixIM.RequestMention`'s).
  """
  def answer(group_id, conversation_id, router, client_request_id, content) do
    case ConversationServer.append_group_conversation_agent_message(
           group_id,
           conversation_id,
           router,
           %{"content" => content, "client_request_id" => client_request_id}
         ) do
      {:ok, _message} ->
        :ok

      {:error, reason} ->
        Logger.warning("salix model task reply failed reason=#{inspect(reason)}")
    end
  end

  @doc """
  Stages what happened for the Router's next round off the request path. Over
  the bounded pool, the Router learns of the Task from its Task list instead.
  """
  def tell_router_later(group_id, source_id, context, event_type \\ "model_task") do
    case SystemsRuntime.TaskSupervisor.start_child(SalixIM.ConversationNotificationTasks, fn ->
           tell_router(group_id, source_id, context, event_type)
         end) do
      {:ok, _pid} ->
        :ok

      {:error, reason} ->
        Logger.warning("salix window task context not started reason=#{inspect(reason)}")
    end
  end

  @doc "What happened, for the Router's next round: staged without waking it."
  def tell_router(group_id, source_id, context, event_type \\ "model_task") do
    case RouterConversationInput.append_provider_input(
           group_id,
           source_id,
           %{content: context, name: "Comma", role: "user", no_wake: true},
           %{"provider" => "comma", "event_type" => event_type}
         ) do
      {:ok, _result} ->
        :ok

      {:error, reason} = error ->
        Logger.warning("salix model task context failed reason=#{inspect(reason)}")
        error
    end
  end
end
