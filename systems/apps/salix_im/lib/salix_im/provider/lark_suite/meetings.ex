defmodule SalixIM.Provider.LarkSuite.Meetings do
  alias SalixIM.Provider.LarkSuite.Message

  @moduledoc """
  Feishu and Lark meetings, AI meeting notes and recordings, and the documents and wiki
  pages there are, found and read as the app or as a person who signed in
  (`im_api.feishu.*`, `SalixIM.Ports.FeishuUserAccounts`), so the bot needs no
  link.

  Without `account`, a search (`feishu.search_docs`, `feishu.list_drive_files`,
  `feishu.search_meetings`) runs as the app and then as every active account,
  and a read (`feishu.get_meeting`, `feishu.get_note`) tries the app and then each
  account until one may see the meeting; `account=app` is the app alone. A
  person sees what they took part in or may open, the app what was shared
  with it. A unified note's transcript is given only to a person. What the
  search finds is read with the document, wiki and Minutes operations and the
  same `account`.

  Request shapes follow the official
  [larksuite/cli](https://github.com/larksuite/cli) `vc`, `note`,
  `docs +search` and `drive` shortcuts. A result is labelled with the people Feishu names for it: the
  meeting's participants, or else the account that read it.
  """

  import SalixIM.Provider.LarkSuite.Region, only: [operation: 2]
  import SalixIM.Provider.Util, only: [str: 1, int_or: 2, maybe_put: 3]

  alias SalixIM.Ports.AgentWorkspace
  alias SalixIM.Provider.DocAccess
  alias SalixIM.Provider.LarkSuite.Operations

  @max_page_size 30
  # The app's own identity, as an account of a read.
  @app_alias "app"
  @app %{"alias" => @app_alias, "open_id" => nil, "name" => "the app", "status" => "active"}
  @max_doc_page_size 20
  @identity_batch 10
  @max_query_chars 50
  @main_doc 1
  @verbatim_doc 2
  @recording_missing 121_004
  @recording_generating 124_002
  @max_transcript_pages 500
  # Feishu gives message links only to apps it has opened them to, so a refused
  # read is common; the link's own text names the chat it came from.
  defp message_link_fallback(region),
    do:
      ". The text of a shared message link names the chat it came from (\"message link from <chat>\"): if the bot is in that chat, find the messages with #{region.provider}.search_chats and #{region.provider}.get_chat_history around the time the link was shared and quote what you found; otherwise ask the person to forward the messages to this chat (a merged forward is read whole with #{region.provider}.get_message)."

  @inline_transcript_bytes 60_000
  @transcript_head_chars 12_000

  def call(agent_id, connect, api, params, region) do
    case operation(api, region) do
      {:ok, operation} ->
        do_call(agent_id, connect, operation, params, region)

      _ ->
        {:error, "unsupported #{region.product} meeting api"}
    end
  end

  defp do_call(_agent_id, connect, "list_accounts", _params, region) do
    with {:ok, accounts} <- accounts(connect, region) do
      {:ok, %{"accounts" => Enum.map(accounts, &Map.put(&1, "account", account_ref(&1)))}}
    end
  end

  defp do_call(agent_id, connect, "search_meetings", params, region) do
    with {:ok, body} <- search_body(params, region) do
      query = search_query(params)

      search_as_accounts(
        agent_id,
        connect,
        params,
        "meetings",
        fn as_user ->
          with {:ok, data} <-
                 region.api.post_read(
                   as_user,
                   "/vc/v1/meetings/search?" <> URI.encode_query(query),
                   body
                 ) do
            {:ok, List.wrap(data["items"]), data["has_more"] == true, data["page_token"]}
          end
        end,
        region,
        "search_meetings"
      )
    end
  end

  # Documents and wiki pages the person may open, by keyword: Feishu's own
  # search (`docs +search` of the official CLI, user identity only).
  defp do_call(agent_id, connect, "search_docs", params, region) do
    with {:ok, query} <- required(params, "query") do
      size = (params["page_size"] || 15) |> int_or(15) |> min(@max_doc_page_size) |> max(1)

      body =
        %{
          "query" => query,
          "page_size" => size,
          "doc_filter" => %{},
          "wiki_filter" => %{}
        }
        |> maybe_put("page_token", blank_nil(params["page_token"]))

      search_as_accounts(
        agent_id,
        connect,
        params,
        "documents",
        fn as_user ->
          with {:ok, data} <- region.api.post_read(as_user, "/search/v2/doc_wiki/search", body) do
            {:ok, Enum.map(List.wrap(data["res_units"]), &search_hit/1), data["has_more"] == true,
             data["page_token"]}
          end
        end,
        region,
        "search_docs"
      )
    end
  end

  # The files and folders of the person's own cloud space, one folder at a
  # time; without `folder` the root of their space.
  defp do_call(agent_id, connect, "list_drive_files", params, region) do
    query =
      %{"page_size" => "50"}
      |> maybe_put("folder_token", blank_nil(params["folder"]))
      |> maybe_put("page_token", blank_nil(params["page_token"]))

    search_as_accounts(
      agent_id,
      connect,
      params,
      "files",
      fn as_user ->
        with {:ok, data} <- region.api.get(as_user, "/drive/v1/files", query) do
          {:ok, List.wrap(data["files"]), data["has_more"] == true,
           data["next_page_token"] || data["page_token"]}
        end
      end,
      region,
      "list_drive_files"
    )
  end

  defp do_call(agent_id, connect, "get_meeting", params, region) do
    with {:ok, meeting_id} <- required(params, "meeting_id"),
         {:ok, accounts} <- chosen_accounts(connect, params, region) do
      first_readable(
        accounts,
        params,
        fn account ->
          with {:ok, as_user} <- as_user(agent_id, connect, account, region, api: "get_meeting"),
               {:ok, data} <-
                 region.api.get(as_user, "/vc/v1/meetings/#{segment(meeting_id)}", %{
                   "with_participants" => "true",
                   "user_id_type" => "open_id"
                 }) do
            meeting = data["meeting"] || %{}

            result =
              %{
                "account" => account_ref(account),
                "meeting_id" => meeting_id,
                "meeting" => meeting,
                "note_id" => blank_nil(meeting["note_id"])
              }
              |> put_recording(as_user, meeting_id, region)

            {:ok, result}
          end
        end,
        region
      )
    end
  end

  defp do_call(agent_id, connect, "get_note", params, region) do
    with {:ok, note_id} <- required(params, "note_id"),
         {:ok, accounts} <- chosen_accounts(connect, params, region) do
      first_readable(
        accounts,
        params,
        fn account ->
          with {:ok, as_user} <- as_user(agent_id, connect, account, region, api: "get_note"),
               {:ok, data} <- region.api.get(as_user, "/vc/v1/notes/#{segment(note_id)}") do
            note = data["note"] || %{}
            artifacts = List.wrap(note["artifacts"])
            type = display_type(note["note_display_type"] || note["display_type"])

            result = %{
              "account" => account_ref(account),
              "note_id" => note_id,
              "note_doc_token" => artifact_doc(artifacts, @main_doc),
              "verbatim_doc_token" => artifact_doc(artifacts, @verbatim_doc),
              "shared_doc_tokens" =>
                for(%{"doc_token" => token} <- List.wrap(note["references"]), do: token),
              "display_type" => type,
              "creator_id" => note["creator_id"],
              "create_time" => note["create_time"]
            }

            with {:ok, result} <-
                   with_transcript(agent_id, as_user, note_id, type, params, result, region) do
              {:ok, result}
            end
          end
        end,
        region
      )
    end
  end

  # A message link (`/client/message/link/open?token=...`, "copy message
  # link" in the client) is a snapshot of messages copied when the link was
  # made; its token is not a message ID. Lark resolves it whole: the request
  # takes the full URL unchanged (`im message_links query` of the official
  # CLI). The app may not see a link a person may, so each identity is tried
  # in turn.
  defp do_call(agent_id, connect, "read_message_link", params, region) do
    im_opts = if(connect["member_only"] == true, do: [personal_im: true], else: [])

    with {:ok, url} <- message_link(params["url"], region),
         {:ok, accounts} <- chosen_accounts(connect, params, region, im_opts) do
      first_readable(
        accounts,
        params,
        fn account ->
          with {:ok, as_user} <-
                 as_user(
                   agent_id,
                   connect,
                   account,
                   region,
                   Keyword.put(im_opts, :api, "read_message_link")
                 ),
               {:ok, data} <-
                 region.api.post_read(as_user, "/im/v1/message_links/query", %{
                   "message_link_url" => url
                 }) do
            {:ok, message_link_result(account, url, data)}
          end
        end,
        region
      )
      |> case do
        {:ok, _} = ok -> ok
        {:error, reason} -> {:error, reason_text(reason) <> message_link_fallback(region)}
      end
    end
  end

  defp do_call(_agent_id, _connect, _api, _params, region),
    do: {:error, "unsupported #{region.product} meeting api"}

  # ---------------------------------------------------------------------------
  # accounts
  # ---------------------------------------------------------------------------

  def as_account(agent_id, connect, alias_name, region, opts \\ [])

  def as_account(_agent_id, connect, @app_alias, _region, _opts), do: {:ok, connect}

  def as_account(agent_id, connect, alias_name, region, opts) do
    with {:ok, accounts} <- accounts(connect, region, opts),
         {:ok, account} <- find_account(connect, accounts, alias_name, region, opts),
         do: as_user(agent_id, connect, account, region, opts)
  end

  defp accounts(connect, region, opts \\ []) do
    case region.user_accounts.list(connect["group_id"], acting(connect, opts)) do
      # A member connect knows only its own member.
      {:ok, accounts} ->
        if connect["member_only"] == true do
          member = connect["member_alias"] || "#{region.provider}-member"
          {:ok, Enum.filter(accounts, &(&1["alias"] == member))}
        else
          {:ok, accounts}
        end

      {:error, reason} ->
        {:error, "could not read the signed-in #{region.product} accounts: #{inspect(reason)}"}
    end
  end

  # Who the read is for (`SalixIM.Ports.FeishuUserAccounts`): the person of the
  # tool call that runs it, through this connect. A member's own sign-in is
  # one of the accounts only when the call acts for them; outside a tool call
  # the read acts for nobody.
  defp acting(connect, opts) do
    tool_context = SalixIM.Provider.current_tool_context()

    %{
      "trusted_origin" => SalixStore.ActingPerson.origin(tool_context),
      "tool_context" => tool_context,
      "connect_id" => connect["connect_id"],
      "group_id" => connect["group_id"]
    }
    |> maybe_put("personal_im", if(Keyword.get(opts, :personal_im) == true, do: true))
  end

  # How a person signs in again. A member's own bot, made by a scan in Comma,
  # has no OAuth app of the tenant, and a member connect's sign-in is made in
  # Comma: the person reconnects the plugin there. A privacy bot's person
  # signs in again in their chat with the bot (`privacy_im.sign_in`).
  defp sign_in_again(connect, alias_name, region) do
    cond do
      DocAccess.privacy_sign_in?(connect) ->
        "call privacy_im.sign_in with action start and ask that person to confirm the link in #{region.product}"

      DocAccess.reconnects_in_comma?(connect) ->
        "ask that person to " <> DocAccess.reconnect("#{region.provider}")

      true ->
        "ask that person to sign in again: call oauth.request_authorization with provider #{region.provider} and alias #{alias_name}, and send its authorization_url in the chat the request came from"
    end
  end

  # Who a read runs as: the app itself and then every active signed-in
  # account, or the one `account` names (`app` for the app alone).
  defp chosen_accounts(connect, params, region, opts \\ []) do
    with {:ok, accounts} <- accounts(connect, region, opts) do
      case str(params["account"]) do
        "" ->
          {:ok, [@app | Enum.filter(accounts, &(&1["status"] == "active"))]}

        @app_alias ->
          {:ok, [@app]}

        alias_name ->
          with {:ok, account} <- find_account(connect, accounts, alias_name, region, opts),
               do: {:ok, [account]}
      end
    end
  end

  defp one_account_per_page([_one], _params), do: :ok

  defp one_account_per_page(_accounts, params) do
    if blank_nil(params["page_token"]),
      do:
        {:error, "a page_token belongs to one account: pass the account of its next_pages entry"},
      else: :ok
  end

  # One read per chosen account, as that person; the items name the account
  # that found them, and a page token belongs to the account whose read made
  # it. Only when the single account fails is the read an error.
  defp search_as_accounts(agent_id, connect, params, key, read, region, operation) do
    with {:ok, identities} <- chosen_accounts(connect, params, region),
         {accounts, next_from} = identity_batch(identities, params),
         :ok <- one_account_per_page(accounts, params) do
      results =
        Enum.map(accounts, fn account ->
          with {:ok, as_user} <- as_user(agent_id, connect, account, region, api: operation),
               {:ok, items, more?, token} <- read.(as_user) do
            {:ok, account, items, more?, token}
          else
            {:error, reason} -> {:error, account, reason}
          end
        end)

      found =
        for {:ok, account, items, _more?, _token} <- results,
            %{} = item <- items,
            do: Map.put(item, "account", account_ref(account))

      guidance =
        cond do
          identities != [@app] ->
            nil

          DocAccess.own_bot?(connect) ->
            "Searched as the app only: the person has not signed in with this bot. A person sees more than the app; to search as them, ask them to " <>
              DocAccess.reconnect("#{region.provider}") <> "."

          true ->
            "Searched as the app only: no #{region.product} account is signed in. A person sees more than the app; to search as them, call oauth.request_authorization with provider #{region.provider}, an alias such as #{region.provider}-<their name> and a reason, and send its authorization_url in the chat the request came from."
        end

      case {found, results} do
        {[], [{:error, _account, reason}]} ->
          {:error, reason}

        _ ->
          {:ok,
           %{
             key => found,
             "has_more" => Enum.any?(results, &match?({:ok, _, _, true, _}, &1)),
             "next_pages" =>
               for(
                 {:ok, account, _items, true, token} <- results,
                 token = blank_nil(token),
                 do: %{"account" => account_ref(account), "page_token" => token}
               ),
             "failed_accounts" =>
               for({:error, account, reason} <- results, do: failure(account, reason))
           }
           |> maybe_put("guidance", guidance)
           |> maybe_put(
             "more_accounts",
             if(next_from,
               do: %{
                 "accounts_from" => next_from,
                 "guidance" =>
                   "More signed-in accounts remain: call again with accounts_from to search as them."
               }
             )
           )}
      end
    end
  end

  # A search hit, with its title without Feishu's highlight tags and the link
  # and token the read operations take.
  defp search_hit(%{} = unit) do
    meta = unit["result_meta"] || %{}

    %{
      "title" =>
        (unit["title_highlighted"] || unit["title"] || "")
        |> str()
        |> String.replace(~r{</?h>}, ""),
      "type" => List.first(List.wrap(meta["doc_types"])) || unit["entity_type"],
      "url" => meta["url"],
      "token" => meta["token"],
      "owner" => meta["owner_name"],
      "update_time" => meta["update_time"],
      "summary" => unit["summary_highlighted"] |> str() |> String.replace(~r{</?h>}, "")
    }
    |> Map.reject(fn {_key, value} -> value in [nil, ""] end)
  end

  defp search_hit(_unit), do: nil

  defp find_account(connect, accounts, wanted, region, opts) do
    case Enum.find(accounts, &(wanted in [&1["alias"], &1["open_id"]])) do
      %{"status" => "active"} = account ->
        {:ok, account}

      %{} = account ->
        {:error,
         "the #{region.product} account #{account["name"] || wanted} is #{account["status"]}; " <>
           sign_in_again(connect, account["alias"], region)}

      nil ->
        if Keyword.get(opts, :personal_im) == true do
          {:error,
           "no signed-in #{region.product} account #{wanted} available for personal IM read: " <>
             "personal IM reads require the requester's own authorized account (such as #{region.provider}-member) in a sole-owner Workspace, and do not allow shared accounts, borrowing another person's account, or multi-member Swarms"}
        else
          {:error,
           "no signed-in #{region.product} account #{wanted}; #{region.provider}.list_accounts names them"}
        end
    end
  end

  defp as_user(_agent_id, connect, @app, _region, _opts), do: {:ok, connect}

  defp as_user(agent_id, connect, account, region, opts) do
    with :ok <- check_member_account_capability(connect, account, region, opts) do
      case region.user_accounts.access_token(agent_id, account["alias"], acting(connect, opts)) do
        {:ok, token} ->
          owner = blank_nil(account["open_id"]) || blank_nil(account["alias"])

          {:ok,
           connect
           |> region.api.as_user(token)
           |> maybe_put("member_owner", owner)}

        {:error, reason} ->
          {:error,
           "the #{region.product} account #{account["name"] || account["alias"]} cannot be used: #{reason_text(reason)}. If it expired or needs authorization again, " <>
             sign_in_again(connect, account["alias"], region)}
      end
    end
  end

  defp check_member_account_capability(connect, account, region, opts) do
    member_alias = "#{region.provider}-member"
    api = Keyword.get(opts, :api)

    if account["alias"] == member_alias and is_binary(api) and api != "" do
      Operations.check_member_capability_for_group(
        region.provider,
        connect["group_id"],
        "#{region.provider}.#{String.trim_leading(api, "#{region.provider}.")}"
      )
    else
      :ok
    end
  end

  # The first account whose read succeeds; else the last refusal, with every
  # account's reason when there were several.
  defp first_readable(identities, params, read, region) do
    {accounts, next_from} = identity_batch(identities, params)

    Enum.reduce_while(accounts, [], fn account, failures ->
      case read.(account) do
        {:ok, _} = ok -> {:halt, ok}
        {:error, reason} -> {:cont, [failure(account, reason) | failures]}
      end
    end)
    |> case do
      {:ok, _} = ok ->
        ok

      [only] when is_nil(next_from) ->
        {:error, only["error"]}

      failures ->
        {:error,
         "no signed-in #{region.product} account can read it: " <>
           Enum.map_join(Enum.reverse(failures), "; ", &"#{&1["account"]}: #{&1["error"]}") <>
           if(next_from,
             do: "; more accounts remain: call again with accounts_from #{next_from}",
             else: ""
           )}
    end
  end

  defp failure(account, reason),
    do: %{"account" => account_ref(account), "error" => reason_text(reason)}

  # How a result names the identity that read it, for the `account` of the
  # next read: `app` is only ever the app, so an account a person labelled
  # `app` is named by its open_id.
  defp account_ref(@app), do: @app_alias
  defp account_ref(%{"alias" => @app_alias} = account), do: account["open_id"]
  defp account_ref(account), do: account["alias"]

  # At most @identity_batch identities per call. The rest are read by the
  # next call with `accounts_from`, so a Group may hold any number of
  # accounts without one call fanning out to all of them.
  defp identity_batch([_one] = identities, _params), do: {identities, nil}

  defp identity_batch(identities, params) do
    from = params["accounts_from"] |> int_or(0) |> max(0)
    batch = Enum.slice(identities, from, @identity_batch)
    next = from + @identity_batch
    {batch, if(next < length(identities), do: next)}
  end

  # ---------------------------------------------------------------------------
  # message links
  # ---------------------------------------------------------------------------

  defp message_link(url, region) do
    url = str(url)
    uri = URI.parse(url)
    query = URI.decode_query(uri.query || "")

    if uri.scheme == "https" and String.starts_with?(uri.host || "", "applink.") and
         uri.path == "/client/message/link/open" and str(query["token"]) != "",
       do: {:ok, url},
       else:
         {:error,
          "url must be a #{region.product} message link (#{region.applink}/client/message/link/open?token=...), passed whole"}
  end

  # The copied messages as `feishu.get_message` gives a message. The chat
  # they came from is named only when Feishu lets this identity see it.
  defp message_link_result(account, url, data) do
    messages =
      for %{} = wrapper <- List.wrap(data["messages"]),
          %{} = message <- [wrapper["message"] || wrapper],
          do: Message.normalize(message)

    chat = if is_map(data["chat_info"]), do: data["chat_info"], else: %{}
    chat_id = blank_nil(chat["chat_id"])

    %{
      "account" => account_ref(account),
      "url" => url,
      "messages" => messages,
      "chat_id" => chat_id,
      "chat" => if(chat["is_authorized"] == true, do: Map.drop(chat, ["is_authorized"]))
    }
    |> Map.reject(fn {_key, value} -> is_nil(value) end)
  end

  # ---------------------------------------------------------------------------
  # transcript of a unified note
  # ---------------------------------------------------------------------------

  # A unified note keeps its transcript in the note itself, not in a
  # verbatim document; Feishu pages it by cursor. A partial transcript would
  # mislead, so any failed or stuck page fails the read.
  defp with_transcript(
         _agent_id,
         _as_user,
         _note_id,
         _type,
         %{"include_transcript" => flag},
         result,
         _region
       )
       when flag not in [true, "true"],
       do: {:ok, result}

  defp with_transcript(_agent_id, _as_user, _note_id, _type, params, result, _region)
       when not is_map_key(params, "include_transcript"),
       do: {:ok, result}

  defp with_transcript(_agent_id, _as_user, _note_id, type, _params, result, region)
       when type != "unified" do
    {:ok,
     Map.put(
       result,
       "transcript_guidance",
       "This note keeps its transcript in the document verbatim_doc_token; read it with #{region.provider}.fetch_doc and the same account."
     )}
  end

  defp with_transcript(agent_id, as_user, note_id, _type, params, result, region) do
    locale = blank_nil(params["locale"]) || "zh_cn"

    with {:ok, transcript} <- unified_transcript(as_user, note_id, locale, nil, [], 1, region) do
      put_transcript(agent_id, note_id, transcript, result, region)
    end
  end

  defp unified_transcript(_as_user, _note_id, _locale, _cursor, _chunks, page, _region)
       when page > @max_transcript_pages,
       do: {:error, "the transcript has more than #{@max_transcript_pages} pages"}

  defp unified_transcript(as_user, note_id, locale, cursor, chunks, page, region) do
    query =
      %{"format" => "markdown", "locale" => locale, "page_size" => "200"}
      |> maybe_put("cursor_id", cursor)

    with {:ok, data} <-
           region.api.get(
             as_user,
             "/vc/v1/notes/#{segment(note_id)}/unified_note_transcript",
             query
           ) do
      chunks = [get_in(data, ["transcript", "markdown"]) || "" | chunks]
      next = blank_nil(data["next_cursor_id"])

      cond do
        data["has_more"] != true ->
          {:ok, chunks |> Enum.reverse() |> Enum.join()}

        is_nil(next) or next == cursor ->
          {:error,
           "#{region.product}'s transcript pages stopped advancing; the transcript was not read"}

        true ->
          unified_transcript(as_user, note_id, locale, next, chunks, page + 1, region)
      end
    end
  end

  defp put_transcript(_agent_id, _note_id, transcript, result, _region)
       when byte_size(transcript) <= @inline_transcript_bytes,
       do: {:ok, Map.put(result, "transcript", transcript)}

  defp put_transcript(agent_id, note_id, transcript, result, region) do
    path = "/#{region.provider}/notes/#{note_id}-transcript.md"

    case AgentWorkspace.write(agent_id, path, transcript) do
      {:ok, _} ->
        {:ok,
         Map.merge(result, %{
           "transcript" => String.slice(transcript, 0, @transcript_head_chars),
           "transcript_truncated" => true,
           "vfs_path" => path,
           "guidance" =>
             "The transcript is larger than one tool result. The full transcript is at vfs_path; read it with fs.read_file."
         })}

      {:error, reason} ->
        {:error, "could not stage the transcript in the agent workspace: #{inspect(reason)}"}
    end
  end

  # ---------------------------------------------------------------------------
  # recording
  # ---------------------------------------------------------------------------

  defp put_recording(result, as_user, meeting_id, region) do
    case region.api.get(as_user, "/vc/v1/meetings/#{segment(meeting_id)}/recording") do
      {:ok, %{"recording" => %{"url" => url}}} ->
        case region.minutes.minute_token(url) do
          {:ok, token} -> Map.merge(result, %{"minute_token" => token, "minute_url" => url})
          {:error, _} -> Map.put(result, "minute_url", url)
        end

      {:error, reason} ->
        Map.put(result, "recording", recording_state(reason))

      _none ->
        Map.put(result, "recording", "none")
    end
  end

  defp recording_state(reason) do
    cond do
      String.contains?(reason, "error #{@recording_missing} ") -> "none"
      String.contains?(reason, "error #{@recording_generating} ") -> "generating"
      true -> "unavailable: " <> reason
    end
  end

  # ---------------------------------------------------------------------------
  # params and results
  # ---------------------------------------------------------------------------

  defp search_body(params, region) do
    query = str(params["query"])

    with :ok <- query_length(query),
         {:ok, start_time} <- region.minutes.time_param(params["start"], :start),
         {:ok, end_time} <- region.minutes.time_param(params["end"], :end) do
      participants = region.minutes.ids(params["participant_ids"])
      organizers = region.minutes.ids(params["organizer_ids"])

      filter =
        %{}
        |> maybe_put("participant_ids", if(participants != [], do: participants))
        |> maybe_put("organizer_ids", if(organizers != [], do: organizers))
        |> maybe_put(
          "start_time",
          if(start_time || end_time,
            do: %{} |> maybe_put("start_time", start_time) |> maybe_put("end_time", end_time)
          )
        )

      if query == "" and filter == %{} do
        {:error, "pass at least one of query, organizer_ids, participant_ids, start, or end"}
      else
        {:ok,
         %{}
         |> maybe_put("query", if(query != "", do: query))
         |> maybe_put("meeting_filter", if(filter != %{}, do: filter))}
      end
    end
  end

  defp query_length(query) do
    if String.length(query) > @max_query_chars,
      do: {:error, "query is limited to #{@max_query_chars} characters"},
      else: :ok
  end

  defp search_query(params) do
    size = (params["page_size"] || 15) |> int_or(15) |> min(@max_page_size) |> max(1)

    %{"page_size" => Integer.to_string(size)}
    |> maybe_put("page_token", blank_nil(params["page_token"]))
  end

  defp required(params, key) do
    case str(params[key]) do
      "" -> {:error, "#{key} is required"}
      value -> {:ok, value}
    end
  end

  defp artifact_doc(artifacts, type) do
    Enum.find_value(artifacts, fn artifact ->
      if int_or(artifact["artifact_type"], 0) == type, do: blank_nil(artifact["doc_token"])
    end)
  end

  defp display_type(value) do
    case int_or(value, 0) do
      1 -> "normal"
      2 -> "unified"
      _ -> "unknown"
    end
  end

  # Read as people, the result is labelled with them. What the app itself
  # found has no audience this module can name, so it gets the fail-closed
  # label.

  defp blank_nil(value) do
    case str(value) do
      "" -> nil
      text -> text
    end
  end

  defp segment(value), do: value |> str() |> URI.encode_www_form()

  defp reason_text(reason) when is_binary(reason), do: reason
  defp reason_text(reason), do: inspect(reason)
end
