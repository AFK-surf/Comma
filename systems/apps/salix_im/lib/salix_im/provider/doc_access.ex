defmodule SalixIM.Provider.DocAccess do
  @moduledoc """
  The next step after Feishu or Lark refuses a document, spreadsheet or Base
  call, for the identity that made it. `SalixIM.Provider.Feishu` and
  `SalixIM.Provider.Lark` add it to the provider's own error text.

  The steps follow one order. Read or write as the app. When the app is
  refused, use the signed-in account of the person who asked; a write as
  that person needs their agreement first, because the edit history shows
  them as the author. When that person has no account, or it expired, ask
  them to sign in. A table read or a write as a person needs user scopes the
  default sign-in does not ask for; the step names them (`on_demand_scopes/0`
  of the OAuth adapters), and a sign-in that asks for them keeps the default
  ones. When their account is refused too, offer to ask the owner for access
  as them. A scope the app does not offer is fixed only by a tenant admin,
  never by sharing the document.

  A privacy bot's personal connect (`privacy_sign_in`, `SalixIM.Provider`)
  reads only as its person, read-only, and offers no access request or
  other sign-in: a refusal tells the person to ask the owner for access in
  Feishu or Lark, and a missing scope names what an administrator of the
  bot's app adds before the person signs in again (`privacy_im.sign_in`).

  A member's own bot (an `owner_only` connect, the app a scan in Comma made)
  has no tenant admin in the developer console and no tenant OAuth app: the
  person reconnects the plugin in Comma instead, which updates the app's
  scopes by a new scan and signs them in again.
  """

  # Refusals of a document, wiki node, spreadsheet or Base to the identity
  # that asked: 131006 wiki or sheet node, 3380002 docs_ai, 1254302 Base
  # role, 91403 spreadsheet, and the Drive and Docx permission codes.
  @denied_codes ~w(131006 3380002 1254302 91403 2889902 1770032 1063002)
  @app_scope_code "99991672"
  @user_scope_code "99991679"

  @document_reads ~w(fetch_doc list_doc_comments fetch_doc_media
                     list_drive_files list_wiki_spaces list_wiki_nodes search_docs)
  @table_reads ~w(get_base list_base_fields list_base_records get_sheet get_sheet_range)
  @writes ~w(update_doc insert_doc_media add_doc_comment reply_doc_comment
             resolve_doc_comment)

  @doc """
  The result of `api`, with the next step added to a refusal. `connect` is
  the connect the call ran with: one that carries a `user_access_token` acted
  as a person. Other results and other operations pass through unchanged.
  """
  @spec next_step(term(), String.t(), map()) :: term()
  def next_step({:error, reason}, api, connect) when is_binary(reason) do
    with [prefix, name] <- String.split(api, ".", parts: 2),
         action when not is_nil(action) <- action(name),
         step when is_binary(step) <- step(code(reason), reason, prefix, action, connect) do
      {:error, reason <> step}
    else
      _none -> {:error, reason}
    end
  end

  def next_step(result, _api, _connect), do: result

  @doc "Whether `connect` is a privacy bot's personal connect (`SalixIM.Provider`)."
  @spec privacy_sign_in?(term()) :: boolean()
  def privacy_sign_in?(connect), do: is_map(connect) and connect["privacy_sign_in"] == true

  defp action(name) when name in @document_reads, do: :read
  defp action(name) when name in @table_reads, do: :table_read
  defp action(name) when name in @writes, do: :write
  defp action(_name), do: nil

  defp person?(%{"user_access_token" => token}), do: is_binary(token) and token != ""
  defp person?(_connect), do: false

  @doc "Whether `connect` is a member's own bot, the app a scan in Comma made."
  @spec own_bot?(map()) :: boolean()
  def own_bot?(connect), do: is_map(connect) and connect["owner_only"] == true

  @doc """
  Whether the person signs in again by reconnecting the plugin in Comma: on
  a member's own bot, and on a member connect (`member_only`, a Team
  Workspace member's sign-in with the organization's app, made in Comma).
  """
  @spec reconnects_in_comma?(map()) :: boolean()
  def reconnects_in_comma?(connect),
    do: own_bot?(connect) or (is_map(connect) and connect["member_only"] == true)

  @doc """
  What the person behind a member's own bot does to sign in again or give the
  app a scope, as a phrase after "ask them to".
  """
  @spec reconnect(String.t()) :: String.t()
  def reconnect(prefix),
    do:
      "reconnect the plugin in Comma (Plugins → #{product(prefix)} → Connect), which updates the app's scopes and signs them in again"

  defp code(reason) do
    case Regex.run(~r/\berror (\d+)\b/, reason) do
      [_, code] -> code
      nil -> nil
    end
  end

  defp step(code, reason, prefix, _action, %{"privacy_sign_in" => true}),
    do: privacy_step(code, reason, prefix)

  defp step(@app_scope_code, reason, prefix, action, connect) do
    fix =
      if own_bot?(connect),
        do:
          "This is the person's own bot: ask them to #{reconnect(prefix)}. Sharing the document does not help. Until then, ",
        else:
          "Only a tenant admin can fix this: enable it in the #{product(prefix)} developer console and publish a new app version. Sharing the document does not help. Until then, "

    " Next: the app lacks the #{product(prefix)} scope #{scopes(reason)}. " <>
      fix <> as_person(prefix, action, connect)
  end

  defp step(@user_scope_code, reason, prefix, _action, connect) do
    if reconnects_in_comma?(connect),
      do:
        " Next: this person's sign-in lacks the #{product(prefix)} scope #{scopes(reason)}. Ask them to #{reconnect(prefix)}, and continue when they have. Sharing the document does not help.",
      else:
        " Next: this person's sign-in lacks the #{product(prefix)} scope #{scopes(reason)}. Call oauth.request_authorization with provider #{prefix}, their alias and scopes [#{grant(reason, prefix)}], and continue when it completes. If the authorization page refuses it (error 20027), a tenant admin must enable these as user scopes in the #{product(prefix)} developer console and publish a new app version. Sharing the document does not help."
  end

  defp step(code, reason, prefix, action, connect) when code in @denied_codes,
    do: denied_step(person?(connect), reason, prefix, action, connect)

  defp step(_code, _reason, _prefix, _action, _connect), do: nil

  defp privacy_step(@user_scope_code, reason, prefix),
    do:
      " Next: the person's read-only sign-in lacks the #{product(prefix)} scope #{scopes(reason)}. Only an administrator of the bot's app can add it as a user scope in the #{product(prefix)} developer console and publish a new app version; then the person signs in again with privacy_im.sign_in. Nothing is read as the bot."

  defp privacy_step(code, _reason, prefix) when code in @denied_codes,
    do:
      " Next: this person cannot open it. Ask them to request access from its owner in #{product(prefix)}, then read it again. Nothing is read as the bot."

  defp privacy_step(_code, _reason, _prefix), do: nil

  defp denied_step(false, _reason, prefix, action, connect),
    do: " Next: the app may not #{verb(action)} it. " <> as_person(prefix, action, connect)

  defp denied_step(true, _reason, prefix, action, _connect) when action in [:read, :table_read],
    do:
      " Next: this person cannot open it either. Offer to ask the owner for access as them with #{prefix}.request_doc_access, and call it only after they agree."

  defp denied_step(true, _reason, prefix, :write, _connect),
    do:
      " Next: this person cannot edit it either. Offer to ask the owner for edit access as them with #{prefix}.request_doc_access and perm edit, and call it only after they agree."

  # On a member's own bot the person signs in again, with every scope the
  # bot reads and writes with, by reconnecting the plugin in Comma.
  defp as_person(prefix, action, connect) do
    if reconnects_in_comma?(connect),
      do: own_bot_as_person(prefix, action),
      else: as_person(prefix, action)
  end

  defp own_bot_as_person(prefix, :write),
    do:
      "ask the person who asked whether you may write it as them: the edit history will show them as the author. Only after they agree, write it again with account=<their signed-in account> (#{prefix}.list_accounts). If they have none, it is expired, or it lacks the write scopes, ask them to #{reconnect(prefix)}, and write as them when they have."

  defp own_bot_as_person(prefix, _read),
    do:
      "read it again with account=<the signed-in account of the person who asked> (#{prefix}.list_accounts). If they have none, it is expired, or it lacks the scopes, ask them to #{reconnect(prefix)}, and read as them when they have."

  defp as_person(prefix, :read),
    do:
      "read it again with account=<the signed-in account of the person who asked> (#{prefix}.list_accounts). If they have none or it is expired, call oauth.request_authorization with provider #{prefix} and continue when it completes."

  defp as_person(prefix, :table_read),
    do:
      "read it again with account=<the signed-in account of the person who asked> (#{prefix}.list_accounts). If they have none, it is expired, or their sign-in lacks the table scopes, call oauth.request_authorization with provider #{prefix}, their alias (or a new one) and scopes [#{on_demand(prefix, "tables")}], and read as them when it completes."

  defp as_person(prefix, :write),
    do:
      "ask the person who asked whether you may write it as them: the edit history will show them as the author. Only after they agree, write it again with account=<their signed-in account> (#{prefix}.list_accounts). If they have none, it is expired, or their sign-in lacks the write scopes, call oauth.request_authorization with provider #{prefix}, their alias (or a new one) and scopes [#{on_demand(prefix, "document_writes")}], and write as them when it completes."

  defp verb(:write), do: "edit"
  defp verb(_read), do: "open"

  # The user scopes a need asks for beyond the default sign-in, as the
  # provider's sign-in names them.
  defp on_demand(prefix, need), do: Enum.join(adapter(prefix).on_demand_scopes()[need], ", ")

  defp adapter("lark"), do: SalixStore.OAuth.Adapters.Lark
  defp adapter(_feishu), do: SalixStore.OAuth.Adapters.Feishu

  defp product("lark"), do: "Lark"
  defp product(_feishu), do: "Feishu"

  # The scopes a refusal names, `[a, b]` in Feishu's and Lark's text: any
  # one of them is enough.
  defp named_scopes(reason) do
    case Regex.run(~r/\[([\w:.\-]+(?:,\s*[\w:.\-]+)*)\]/, reason) do
      [_, list] -> String.split(list, ~r/,\s*/, trim: true)
      nil -> []
    end
  end

  defp scopes(reason) do
    case named_scopes(reason) do
      [] -> "it names"
      named -> Enum.join(named, ", ")
    end
  end

  # What a new sign-in asks for: only active user-grantable scopes from
  # `ScopeCatalog`, preferring on-demand scopes among those named so retired
  # and app-only alternatives from platform error messages are never echoed
  # into `oauth.request_authorization`.
  defp grant(reason, prefix) do
    named =
      reason
      |> named_scopes()
      |> Enum.filter(&SalixStore.OAuth.LarkSuite.ScopeCatalog.user_grantable?/1)

    on_demand = adapter(prefix).on_demand_scopes() |> Map.values() |> List.flatten()

    case Enum.filter(named, &(&1 in on_demand)) do
      [] when named == [] -> "the user scopes the error names"
      [] -> Enum.join(named, ", ")
      wanted -> Enum.join(wanted, ", ")
    end
  end
end
