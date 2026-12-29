defmodule SalixAgent.GroupTriagePolicy do
  @moduledoc """
  Fail-closed tool boundary of the Worker that investigates group triage
  batches in private (`purpose` `group_triage_worker`,
  `SalixIM.TaskPlacement.create_group_triage_task_conversation/4`,
  `SalixIM.GroupTriageTask`).

  What the Worker finds may be answered in the group chat, so it may read
  only what that chat's people may know, and write only into the Task of the
  current round. Each round is bound to its Task by the turn's trusted
  origins (`SalixIM.ConversationDelivery`): one `agent_task` Conversation
  whose `group_triage` scope (`provider`, `connect_id`, `chat_id`,
  `thread_key`, `external`, set when the Task was made) names the chat.

    * `:internal` (the chat has no outside members, `external: false`): the
      chat's history and the batch's thread, `/org` and the skills mount
      (`SalixAgent.PrivacyCftPolicy.org_path?/1`), and the Task's own answer;
    * `:external` (outside members, or not known): the chat's history and
      the batch's thread, the Task's own answer, and what
      `SalixAgent.ExternalChatPolicy` allows every external chat: files under
      `/org/external` and read-only MCP tools marked for external chats;
    * `:unbound` (no single trusted Task, or a scope that cannot be read):
      `help` and the async tool-call controls only.

  A chat read must name the scope's chat or thread, through the scope's
  connect (or none), as the app (no `account`): Feishu and Lark
  `get_chat_history` (`chat_id`) and `get_thread_replies` (`thread_id`),
  Slack `get_channel_history` (`channel`) and `get_thread_replies`
  (`channel` and `ts`). Telegram has no read of a chat's history, so a
  Telegram investigation works from the messages in its Task. `im_api.internal.send_message`
  must name the round's own Task. Everything else is neither offered nor run:
  no document, drive, wiki, sheet, Base, directory or other chat, no web, no
  message, reaction, card or thread binding in any chat, no write, Task,
  Loop, sandbox, station, credential or other MCP tool.

  `SalixAgent.RoundConfig` puts the policy on every round of an Agent with
  this purpose, and `SalixAgent.AgentControl` keeps the purpose and the
  settings that widen tools fixed.
  """

  alias SalixAgent.{ExternalChatPolicy, PrivacyCftPolicy}

  @purpose "group_triage_worker"
  @controls ~w(help tool_call.get_result tool_call.get_status tool_call.cancel)
  @file_reads ~w(fs.read_file fs.list_files fs.stat_file)
  @answer "im_api.internal.send_message"
  # The chat reads of each provider: the operation, and the arguments that
  # must name the scope's chat (`chat_id`) and thread (`thread_key`).
  @chat_reads %{
    "feishu" => %{
      "get_chat_history" => [{"chat_id", "chat_id"}],
      "get_thread_replies" => [{"thread_id", "thread_key"}]
    },
    "lark" => %{
      "get_chat_history" => [{"chat_id", "chat_id"}],
      "get_thread_replies" => [{"thread_id", "thread_key"}]
    },
    "slack" => %{
      "get_channel_history" => [{"channel", "chat_id"}],
      "get_thread_replies" => [{"channel", "chat_id"}, {"ts", "thread_key"}]
    },
    "telegram" => %{}
  }

  @doc "The purpose that marks a group triage investigation Worker."
  def purpose, do: @purpose

  @doc "Whether `purpose` marks a group triage investigation Worker."
  def triage_worker_purpose?(purpose), do: purpose == @purpose

  @doc "The policy of a round from the Agent's `purpose`."
  @spec resolve(String.t() | nil) :: :ordinary | :read_only
  def resolve(purpose), do: if(purpose == @purpose, do: :read_only, else: :ordinary)

  @doc "The round's context field this policy reads, for the tool disclosure."
  @spec disclosure(atom()) :: map()
  def disclosure(policy), do: %{"group_triage_policy" => Atom.to_string(policy)}

  @doc "`:ordinary`, `:internal`, `:external` or `:unbound` for this round."
  def level(ctx) do
    case policy(ctx) do
      :ordinary -> :ordinary
      :read_only -> ctx |> task_scope() |> level_of()
      :unresolved -> :unbound
    end
  end

  @doc "Whether this round may see workspace skills in its prompt and projections."
  @spec skills_visible?(term()) :: boolean()
  def skills_visible?(ctx), do: level(ctx) not in [:external, :unbound]

  @doc "Whether this is a triage Worker's round that may not read the organization's own `/org`."
  @spec restricted?(map()) :: boolean()
  def restricted?(ctx), do: policy(ctx) == :read_only and level(ctx) != :internal

  @doc "The chat of an `:external` round (`SalixAgent.ExternalChatPolicy.scope/1`), else `nil`."
  @spec external_scope(map()) :: map() | nil
  def external_scope(ctx) do
    if level(ctx) == :external do
      {:bound, _conversation_id, scope} = task_scope(ctx)
      Map.take(scope, ~w(provider connect_id chat_id))
    end
  end

  def allowed_tool?(ctx, name) do
    name = to_string(name || "")

    case level(ctx) do
      :ordinary ->
        true

      :unbound ->
        name in @controls

      level ->
        name in @controls or name == @answer or chat_read(ctx, name) != nil or
          if(level == :internal,
            do: name in @file_reads,
            else: ExternalChatPolicy.allowed_tool?(ctx, name)
          )
    end
  end

  def allowed_disclosure?(ctx, candidate) when is_map(candidate) do
    allowed_tool?(ctx, candidate["name"]) or
      (level(ctx) == :external and ExternalChatPolicy.allowed_entry?(candidate))
  end

  @doc """
  `:ok`, or `{:error, :blocked}` for a call this round may not make: a tool
  outside its level, an answer into another Conversation, a read of another
  chat or thread, through another connect or a person's account, or a file
  outside `/org` and the skills mount (`/org/external` in an external chat).
  """
  def authorize_call(ctx, name, args) do
    name = to_string(name || "")

    cond do
      not allowed_tool?(ctx, name) -> {:error, :blocked}
      level(ctx) == :ordinary or name in @controls -> :ok
      not is_map(args) -> {:error, :blocked}
      name == @answer -> own_task(ctx, args)
      operation = chat_read(ctx, name) -> own_chat(ctx, operation, args)
      level(ctx) == :external -> ExternalChatPolicy.authorize_call(name, args)
      true -> readable_path(name, args)
    end
  end

  defp own_task(ctx, args) do
    {:bound, conversation_id, _scope} = task_scope(ctx)
    if arg(args, "conversation_id") == conversation_id, do: :ok, else: {:error, :blocked}
  end

  defp own_chat(ctx, operation, args) do
    {:bound, _conversation_id, scope} = task_scope(ctx)

    container =
      Enum.all?(@chat_reads[scope["provider"]][operation], fn {key, field} ->
        arg(args, key) == scope[field]
      end)

    if container and arg(args, "account") == "" and
         arg(args, "connect_id") in ["", scope["connect_id"]],
       do: :ok,
       else: {:error, :blocked}
  end

  defp readable_path(name, args) do
    path = arg(args, if(name == "fs.list_files", do: "prefix", else: "path"))

    if PrivacyCftPolicy.org_path?(path) or PrivacyCftPolicy.skills_path?(path),
      do: :ok,
      else: {:error, :blocked}
  end

  # The chat read `name` is for the bound scope: the chat's history, and the
  # batch's thread when it has one.
  defp chat_read(ctx, name) do
    with {:bound, _conversation_id, scope} <- task_scope(ctx),
         "im_api." <> rest <- name,
         [provider, operation] <- String.split(rest, ".", parts: 2),
         true <- provider == scope["provider"],
         true <- Map.has_key?(@chat_reads[provider], operation),
         true <- operation != "get_thread_replies" or scope["thread_key"] != "" do
      operation
    else
      _other -> nil
    end
  end

  defp level_of({:bound, _conversation_id, %{"external" => false}}), do: :internal
  defp level_of({:bound, _conversation_id, _scope}), do: :external
  defp level_of(:unbound), do: :unbound

  # The one Task of this turn's trusted origins, with its chat scope.
  defp task_scope(ctx) do
    ctx
    |> value(:trusted_origins)
    |> List.wrap()
    |> Enum.filter(&is_map/1)
    |> Enum.map(fn origin ->
      {origin["provider"], origin["conversation_kind"], origin["conversation_id"],
       origin["group_triage"]}
    end)
    |> Enum.uniq()
    |> case do
      [{"internal", "agent_task", conversation_id, %{} = scope}]
      when is_binary(conversation_id) and conversation_id != "" ->
        if valid_scope?(scope), do: {:bound, conversation_id, scope}, else: :unbound

      _none_or_several ->
        :unbound
    end
  end

  defp valid_scope?(scope) do
    Map.has_key?(@chat_reads, scope["provider"]) and nonempty?(scope["connect_id"]) and
      nonempty?(scope["chat_id"]) and is_binary(scope["thread_key"]) and
      is_boolean(scope["external"])
  end

  defp nonempty?(value), do: is_binary(value) and value != ""

  defp arg(args, key) do
    case Map.get(args, key) do
      value when is_binary(value) -> String.trim(value)
      nil -> ""
      _other -> :invalid
    end
  end

  defp policy(ctx) do
    SalixAgent.PolicyDecoder.decode(ctx, :group_triage_policy, [:ordinary, :read_only])
  end

  defp value(map, key), do: Map.get(map, key) || Map.get(map, to_string(key))
end
