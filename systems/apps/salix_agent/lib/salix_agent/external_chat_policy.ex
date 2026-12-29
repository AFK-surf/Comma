defmodule SalixAgent.ExternalChatPolicy do
  @moduledoc """
  What an Agent may use beyond its own chat while it answers a chat with
  outside members, or one whose members cannot be told. It is one set of pure
  rules for both policies with an `:external` level:
  `SalixAgent.GroupTriagePolicy` and `SalixAgent.PrivacyCftPolicy`.

  Two things only, both read-only:

    * files under `/org/external`: what the organization puts there is meant
      for outside people. The path is resolved (`.` and `..`) before it is
      compared. Nothing else of `/org`, no skill and no other file. An
      external round never writes there (`SalixAgent.OrganizationDriveMount`);
    * a tool of an MCP server that an administrator marked for external chats
      (`external_safe`, `SalixMCP.ExternalAccess`) and that the server itself
      declares read-only. The mark is read from the round's disclosure here,
      and again from the binding when the call runs. The server gets the
      signed origin of the chat with each call, so it, not the Agent, decides
      what that chat may see.
  """

  alias SalixAgent.{GroupTriagePolicy, PrivacyCftPolicy}

  @file_reads ~w(fs.read_file fs.list_files fs.stat_file)
  @prefix "/org/external"

  @doc "Whether a disclosure entry or candidate may be offered in an external round."
  @spec allowed_entry?(map()) :: boolean()
  def allowed_entry?(entry) when is_map(entry) do
    name = to_string(entry["name"] || "")

    name in @file_reads or
      (String.starts_with?(name, "mcp.") and entry["external_safe"] == true and
         entry["safety"] == "read")
  end

  @doc "Whether the round's own disclosure offers `name` as such an entry."
  @spec allowed_tool?(map(), String.t()) :: boolean()
  def allowed_tool?(_ctx, name) when name in @file_reads, do: true

  def allowed_tool?(ctx, "mcp." <> _ = name) do
    case Map.get(ctx, :tool_disclosure) || Map.get(ctx, "tool_disclosure") do
      %{"tools" => tools} when is_list(tools) ->
        Enum.any?(tools, &(is_map(&1) and &1["name"] == name and allowed_entry?(&1)))

      _none ->
        false
    end
  end

  def allowed_tool?(_ctx, _name), do: false

  @doc "`:ok`, or `{:error, :blocked}` for a file outside `/org/external`."
  @spec authorize_call(String.t(), map()) :: :ok | {:error, :blocked}
  def authorize_call(name, args) when name in @file_reads and is_map(args) do
    path = args[if(name == "fs.list_files", do: "prefix", else: "path")]

    if is_binary(path) and readable_path?(String.trim(path)),
      do: :ok,
      else: {:error, :blocked}
  end

  def authorize_call("mcp." <> _, args) when is_map(args), do: :ok
  def authorize_call(_name, _args), do: {:error, :blocked}

  @doc "Whether an external round may read `path`: `/org/external` or under it."
  @spec readable_path?(term()) :: boolean()
  def readable_path?(path), do: PrivacyCftPolicy.under?(path, @prefix)

  @doc """
  The chat an external round answers, or `nil` when the round is not one:
  `provider`, `connect_id`, `chat_id` and, for a private chat only,
  `chat_type` `"p2p"`.
  """
  @spec scope(map()) :: map() | nil
  def scope(ctx),
    do: PrivacyCftPolicy.external_scope(ctx) || GroupTriagePolicy.external_scope(ctx)

  @doc "Whether this round answers one chat on its own, but is bound to none."
  @spec unbound?(map()) :: boolean()
  def unbound?(ctx),
    do:
      scope(ctx) == nil and
        (PrivacyCftPolicy.unbound?(ctx) or GroupTriagePolicy.restricted?(ctx))

  @doc "Whether this round is held to an external chat's reads, or to none at all."
  @spec restricted?(map()) :: boolean()
  def restricted?(ctx),
    do: not PrivacyCftPolicy.organization_context?(ctx) or GroupTriagePolicy.restricted?(ctx)
end
