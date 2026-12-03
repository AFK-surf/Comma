defmodule SalixAgent.PrivacyCftPolicy do
  @moduledoc """
  Fail-closed tool allowlist for the Agents of a `privacy` Group: the global
  privacy Feishu / Lark bot of a CFT organization.

  Each chat the bot is in has its own Worker (`purpose` `privacy_cft_worker`)
  and its own Task (`SalixIM.PrivacyCftRouter`). The Worker's scope
  (`SalixStore.PrivacyCftBindings.worker_scope/1`) names its one chat and
  whether that chat is external. `SalixAgent.RoundConfig` puts this policy on
  every round of every Agent of a `privacy` Group, whatever its purpose, so no
  Agent of the Group runs with an ordinary Router or Worker tool set.

  The policy of a round is one of:

    * `:internal` - a Worker of a chat of the organization's own members. It
      may read and list the organization's `/org` Drive, read the organization
      and Group skills, search and read the public web, and read the history of
      its own chat.
    * `:external` - a Worker of an external chat, or of a chat whose kind
      could not be read. As `:internal`, without `/org` and without the
      organization and Group skills.
    * `:unbound` - any other Agent of a `privacy` Group, or a Worker whose
      scope is missing or unreadable. Only the public web.

  Nothing else is offered or run: no `/memory`, no other conversations, no
  other chats, no files outside `/org`, no stations, no Loops, no MCP, no
  writes. A Worker answers in its own Task (`im_api.internal.send_message`
  takes only a Conversation the Agent is a participant of); the Task's
  provider Participant carries that answer to the chat.

  `SalixAgent.AgentControl` keeps the purpose immutable.
  """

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

  @org_reads ~w(fs.read_file fs.list_files fs.stat_file)

  @chat_reads ~w(get_chat_history)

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
       when provider in ["feishu", "lark"] and is_binary(connect) and connect != "" and
              is_binary(chat) and chat != "",
       do: true

  defp bound_scope?(_scope), do: false

  @doc "The round's context fields this policy reads, for the tool disclosure."
  @spec disclosure(atom(), map() | nil) :: map()
  def disclosure(:ordinary, _scope), do: %{"privacy_cft_policy" => "ordinary"}

  def disclosure(policy, scope) when policy in @policies do
    scope = if policy == :unbound, do: %{}, else: scope || %{}

    %{
      "privacy_cft_policy" => Atom.to_string(policy),
      "privacy_cft_scope" => Map.take(scope, ~w(provider connect_id chat_id))
    }
  end

  @doc "Whether this round runs under the privacy policy."
  def restricted?(ctx), do: policy(ctx) != :ordinary

  @doc "Whether this round may see the organization and Group skills and `/org`."
  def organization_context?(ctx), do: policy(ctx) in [:ordinary, :internal]

  def allowed_tool?(ctx, name) do
    name = to_string(name || "")

    case policy(ctx) do
      :ordinary ->
        true

      :unbound ->
        name in @common

      :external ->
        name in @common or name in @worker or chat_read?(ctx, name)

      :internal ->
        name in @common or name in @worker or chat_read?(ctx, name) or name in @org_reads

      :unresolved ->
        false
    end
  end

  def allowed_disclosure?(ctx, candidate) when is_map(candidate),
    do: allowed_tool?(ctx, candidate["name"])

  @doc """
  `:ok`, or `{:error, :blocked}` for a call this round may not make. A chat
  read must name the Worker's own connect and chat. A file read must name a
  path under `/org` (an `:internal` Worker only) or under the skills mount.
  """
  def authorize_call(ctx, name, args) do
    name = to_string(name || "")

    cond do
      policy(ctx) == :ordinary -> :ok
      not allowed_tool?(ctx, name) -> {:error, :blocked}
      not is_map(args) -> {:error, :blocked}
      chat_read?(ctx, name) -> own_chat(ctx, args)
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

  defp readable_path(ctx, name, args) do
    key = if name == "fs.list_files", do: "prefix", else: "path"
    path = arg(args, key)

    if organization_context?(ctx) and (org_path?(path) or skills_path?(path)),
      do: :ok,
      else: {:error, :blocked}
  end

  @doc "Whether `path` is `/org` or under it, after `.` and `..` are resolved."
  def org_path?(path), do: under?(path, @org_prefix)

  defp skills_path?(path), do: under?(path, @skills_prefix)

  defp under?(path, prefix) when is_binary(path) do
    if String.starts_with?(path, "/") and String.valid?(path) and
         not String.contains?(path, [<<0>>, "\\"]) do
      expanded = Path.expand(path, "/")
      expanded == prefix or String.starts_with?(expanded, prefix <> "/")
    else
      false
    end
  end

  defp under?(_path, _prefix), do: false

  @doc """
  Whether a write to the Organization Drive may run in this round: never
  under the privacy policy, whatever the tool.
  """
  def organization_write?(ctx), do: policy(ctx) == :ordinary

  @doc "Whether an Organization Drive read may run in this round."
  def organization_read?(ctx), do: organization_context?(ctx)

  defp chat_read?(ctx, name) do
    case scope(ctx) do
      %{"provider" => provider} when provider in ["feishu", "lark"] ->
        Enum.any?(@chat_reads, &(name == "im_api." <> provider <> "." <> &1))

      _ ->
        false
    end
  end

  defp policy(ctx) when is_map(ctx) do
    case value(ctx, :privacy_cft_policy) ||
           nested_value(ctx, :tool_disclosure, :privacy_cft_policy) do
      value when value in [:ordinary, "ordinary", nil] -> :ordinary
      value when value in [:internal, "internal"] -> :internal
      value when value in [:external, "external"] -> :external
      value when value in [:unbound, "unbound"] -> :unbound
      _ -> :unresolved
    end
  end

  defp policy(_ctx), do: :ordinary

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
