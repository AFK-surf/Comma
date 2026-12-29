defmodule SalixAgent.PrivacyCftPolicy do
  @moduledoc """
  Fail-closed tool allowlist for the Agents that answer one chat on their
  own: every Agent of a `privacy` Group (the global privacy Feishu / Lark bot
  of a CFT organization), and in any other Group the Workers of its external
  Feishu, Lark and Telegram chats.

  Each chat the bot is in has its own Worker (`purpose` `privacy_cft_worker`)
  and its own Task (`SalixIM.PrivacyCftRouter`). The Worker's scope
  (`SalixStore.PrivacyCftBindings.worker_scope/1`) names its one chat and
  whether that chat is external. `SalixAgent.RoundConfig` puts this policy on
  every round of every Agent of a `privacy` Group, whatever its purpose, so no
  Agent of the Group runs with an ordinary Router or Worker tool set.

  The policy of a round is one of:

    * `:internal` - a Worker of a chat of the organization's own members. It
      may read and list the organization's `/org` Drive, read the organization
      and Group skills, search and read the public web, read the history of
      its own chat, and sign the person it answers in to Feishu or Lark
      read-only for themselves (`privacy_im.sign_in`,
      `SalixAgent.Tools.PrivacySignIn`, private chats only). No other Agent
      has that tool. In a private chat (the scope says `chat_type` `p2p` and
      `external: false`) it also reads, as that person and with their
      read-only sign-in, their Feishu or Lark documents, wiki, Base,
      spreadsheets, Minutes and Drive: only the operations of
      `SalixStore.OAuth.LarkDevice.privacy_readonly_api_names/1`, through
      its own connect. `SalixIM.Provider` checks the same again before it
      runs one, and never with the app's identity. A scope without
      `chat_type`, or with any other value, is not a private chat.
    * `:external` - a Worker of an external chat, or of a chat whose kind
      could not be read. As `:internal`, without the organization and Group
      skills and without the sign-in, and with only what
      `SalixAgent.ExternalChatPolicy` allows every external chat in place of
      `/org`: files under `/org/external` and read-only MCP tools marked for
      external chats. A Telegram chat has no history to read.
    * `:unbound` - any other Agent of a `privacy` Group, or a Worker whose
      scope is missing or unreadable. Only the public web.

  Nothing else is offered or run: no `/memory`, no other conversations, no
  other chats, no files outside `/org`, no stations, no Loops, no other MCP
  tool, no writes. A Worker answers in its own Task (`im_api.internal.send_message`
  takes only a Conversation the Agent is a participant of); the Task's
  provider Participant carries that answer to the chat.

  `SalixAgent.AgentControl` keeps the purpose immutable.
  """

  alias SalixAgent.ExternalChatPolicy

  @purpose "privacy_cft_worker"

  @policies [:internal, :external, :unbound]

  @common ~w(
    help
    tool_call.get_result
    tool_call.get_status
    tool_call.cancel
    web.search
    web.read_pages
  )

  @worker ~w(im_api.internal.send_message)

  # Only an internal privacy chat's Worker has it, never an external one or an
  # Agent of any other Group.
  @sign_in ~w(privacy_im.sign_in)

  @org_reads ~w(fs.read_file fs.list_files fs.stat_file)

  @chat_reads ~w(get_chat_history)

  # What a round reads of the Worker's scope.
  @scope_keys ~w(provider connect_id chat_id chat_type external)

  @org_prefix "/org"
  @skills_prefix "/.runtime/skills"

  @doc "The purpose that marks a privacy chat's Worker."
  def purpose, do: @purpose

  @doc "Whether `purpose` marks a privacy chat's Worker."
  def privacy_purpose?(purpose), do: purpose == @purpose

  @doc """
  The policy of a round from the Agent's `purpose`, its Group's `project_kind`
  and the Worker's scope (`nil` when there is none or it is unreadable).
  """
  @spec resolve(String.t() | nil, String.t() | nil, map() | nil) ::
          :ordinary | :internal | :external | :unbound
  def resolve(purpose, project_kind, scope) do
    cond do
      purpose != @purpose and project_kind != "privacy" -> :ordinary
      purpose != @purpose -> :unbound
      not bound_scope?(scope) -> :unbound
      scope["external"] == false -> :internal
      true -> :external
    end
  end

  defp bound_scope?(%{"provider" => provider, "connect_id" => connect, "chat_id" => chat})
       when provider in ["feishu", "lark", "telegram"] and is_binary(connect) and connect != "" and
              is_binary(chat) and chat != "",
       do: true

  defp bound_scope?(_scope), do: false

  @doc "The fields of a Worker's scope a round carries (`SalixAgent.RoundConfig`)."
  def scope_keys, do: @scope_keys

  @doc "The round's context fields this policy reads, for the tool disclosure."
  @spec disclosure(atom(), map() | nil) :: map()
  def disclosure(:ordinary, _scope), do: %{"privacy_cft_policy" => "ordinary"}

  def disclosure(policy, scope) when policy in @policies do
    scope = if policy == :unbound, do: %{}, else: scope || %{}

    %{
      "privacy_cft_policy" => Atom.to_string(policy),
      "privacy_cft_scope" => Map.take(scope, @scope_keys)
    }
  end

  @doc """
  Whether this round may read the person's own documents with their
  read-only sign-in: an `:internal` Worker of a private chat (`chat_type`
  `p2p`, `external: false`). Anything missing or else is no.
  """
  def personal_docs?(ctx) do
    scope = scope(ctx)

    policy(ctx) == :internal and scope["chat_type"] == "p2p" and scope["external"] == false and
      scope["provider"] in ["feishu", "lark"]
  end

  @doc "Whether this round runs under the privacy policy."
  def restricted?(ctx), do: policy(ctx) != :ordinary

  @doc "Whether this round is an Agent of a `privacy` Group bound to no chat."
  def unbound?(ctx), do: policy(ctx) == :unbound

  @doc "Whether this round may see the organization and Group skills and `/org`."
  def organization_context?(ctx), do: policy(ctx) in [:ordinary, :internal]

  def allowed_tool?(ctx, name) do
    name = to_string(name || "")

    case policy(ctx) do
      :ordinary ->
        name not in @sign_in

      :unbound ->
        name in @common

      :external ->
        name in @common or name in @worker or chat_read?(ctx, name) or
          ExternalChatPolicy.allowed_tool?(ctx, name)

      :internal ->
        name in @common or name in @worker or name in @sign_in or chat_read?(ctx, name) or
          name in @org_reads or personal_doc_read?(ctx, name)

      :unresolved ->
        false
    end
  end

  def allowed_disclosure?(ctx, candidate) when is_map(candidate) do
    allowed_tool?(ctx, candidate["name"]) or
      (policy(ctx) == :external and ExternalChatPolicy.allowed_entry?(candidate))
  end

  @doc "The chat of an `:external` round (`SalixAgent.ExternalChatPolicy.scope/1`), else `nil`."
  @spec external_scope(map()) :: map() | nil
  def external_scope(ctx) do
    if policy(ctx) == :external,
      do: ctx |> scope() |> Map.take(~w(provider connect_id chat_id chat_type))
  end

  @doc """
  `:ok`, or `{:error, :blocked}` for a call this round may not make. A chat
  read must name the Worker's own connect and chat. A file read must name a
  path under `/org` or the skills mount for an `:internal` Worker, and under
  `/org/external` for an `:external` one.
  """
  def authorize_call(ctx, name, args) do
    name = to_string(name || "")

    cond do
      not allowed_tool?(ctx, name) -> {:error, :blocked}
      policy(ctx) == :ordinary -> :ok
      not is_map(args) -> {:error, :blocked}
      chat_read?(ctx, name) -> own_chat(ctx, args)
      personal_doc_read?(ctx, name) -> own_connect(ctx, args)
      name in @common or name in @worker -> :ok
      policy(ctx) == :external -> ExternalChatPolicy.authorize_call(name, args)
      name in @org_reads -> readable_path(ctx, name, args)
      true -> :ok
    end
  end

  # The Worker's own chat only, and its own connect, named explicitly.
  defp own_chat(ctx, args) do
    scope = scope(ctx)

    if arg(args, "connect_id") == scope["connect_id"] and arg(args, "chat_id") == scope["chat_id"],
      do: :ok,
      else: {:error, :blocked}
  end

  # A personal document read goes through the Worker's own connect, named
  # explicitly. Who it reads as is the person of the call, never an argument.
  defp own_connect(ctx, args) do
    if arg(args, "connect_id") == scope(ctx)["connect_id"],
      do: :ok,
      else: {:error, :blocked}
  end

  defp readable_path(ctx, name, args) do
    key = if name == "fs.list_files", do: "prefix", else: "path"
    path = arg(args, key)

    if organization_context?(ctx) and (org_path?(path) or skills_path?(path)),
      do: :ok,
      else: {:error, :blocked}
  end

  @doc "Whether `path` is `/org` or under it, after `.` and `..` are resolved."
  def org_path?(path), do: under?(path, @org_prefix)

  @doc "Whether `path` is the skills mount or under it, after `.` and `..` are resolved."
  def skills_path?(path), do: under?(path, @skills_prefix)

  @doc "Whether `path` is `prefix` or under it, after `.` and `..` are resolved."
  def under?(path, prefix) when is_binary(path) do
    if String.starts_with?(path, "/") and String.valid?(path) and
         not String.contains?(path, [<<0>>, "\\"]) do
      expanded = Path.expand(path, "/")
      expanded == prefix or String.starts_with?(expanded, prefix <> "/")
    else
      false
    end
  end

  def under?(_path, _prefix), do: false

  @doc """
  Whether a write to the Organization Drive may run in this round: never
  under the privacy policy, whatever the tool.
  """
  def organization_write?(ctx), do: policy(ctx) == :ordinary

  defp chat_read?(ctx, name) do
    case scope(ctx) do
      %{"provider" => provider} when provider in ["feishu", "lark"] ->
        Enum.any?(@chat_reads, &(name == "im_api." <> provider <> "." <> &1))

      _ ->
        false
    end
  end

  defp personal_doc_read?(ctx, name) do
    case name do
      "im_api." <> api ->
        personal_docs?(ctx) and
          api in SalixStore.OAuth.LarkDevice.privacy_readonly_api_names(scope(ctx)["provider"])

      _other ->
        false
    end
  end

  defp policy(ctx) do
    SalixAgent.PolicyDecoder.decode(ctx, :privacy_cft_policy, [
      :ordinary,
      :internal,
      :external,
      :unbound
    ])
  end

  defp scope(ctx) do
    case value(ctx, :privacy_cft_scope) ||
           nested_value(ctx, :tool_disclosure, :privacy_cft_scope) do
      %{} = scope -> Map.new(scope, fn {key, value} -> {to_string(key), value} end)
      _ -> %{}
    end
  end

  defp arg(args, key) do
    case Map.get(args, key, Map.get(args, String.to_atom(key))) do
      value when is_binary(value) -> String.trim(value)
      _ -> nil
    end
  end

  defp value(map, key), do: Map.get(map, key) || Map.get(map, to_string(key))

  defp nested_value(map, parent_key, child_key) do
    case value(map, parent_key) do
      nested when is_map(nested) -> value(nested, child_key)
      _ -> nil
    end
  end
end
