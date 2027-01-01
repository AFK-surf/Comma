defmodule CommaWeb.RecommendationOutlookMemberSource do
  @moduledoc """
  Bounded, read-only Microsoft Graph mail and calendar collection using the
  same consented, account-pinned proxy and Routine collection budget as Gmail.
  No mailbox writes, subscriptions or independent monitor are created.
  """

  alias CommaWeb.{ProactiveOutlookMailSource, RecommendationMemberRead, RecommendationSourceQuote}
  alias CommaWeb.RecommendationSourceContext

  @graph "https://graph.microsoft.com/v1.0/me"
  @week 7 * 86_400
  @sent_days 30
  @sent_limit 25
  @sent_reply_limit 50
  @unread_all_limit 50
  @sent_replies 10
  @folder_items 15
  @max_folder_depth 8
  @max_folder_lookups 60
  # A message's own text replaces the 255-character preview, which often ends
  # before the deadline or the consequence. Text bodies of 40 messages fit.
  @mail_bytes 4_000_000
  # Junk mail is mostly spam. The most recent few reach the judgment, which
  # sees where they came from.
  @junk 10
  @mail_select "id,conversationId,parentFolderId,subject,from,receivedDateTime,bodyPreview,uniqueBody,webLink,importance,hasAttachments"
  @full_reconcile_ms 60 * 60 * 1_000
  @max_delta_pages 3
  @max_delta_messages 20
  @delta_prefer ~s(outlook.body-content-type="text", odata.maxpagesize=40)
  @delta_prefer_header %{
    "name" => "Prefer",
    "value" => @delta_prefer,
    "type" => "header"
  }

  @doc """
  Bounded, read-only read of the member's own sent Outlook messages of the last
  30 days (`SentItems`), newest per conversation first, for portrait enrichment.
  """
  def own_sent_messages(request, now) do
    since = now |> DateTime.add(-@sent_days * 86_400) |> DateTime.to_iso8601()

    sent_url =
      @graph <>
        "/mailFolders/SentItems/messages?" <>
        URI.encode_query(%{
          "$top" => @sent_limit,
          "$filter" => "sentDateTime ge #{since}",
          "$orderby" => "sentDateTime desc",
          "$select" => "id,conversationId,subject,toRecipients,sentDateTime,bodyPreview,webLink"
        })

    [profile, sent] =
      RecommendationMemberRead.map(
        [@graph <> "?$select=id,mail,userPrincipalName", sent_url],
        &request.("GET", &1, []),
        2
      )

    with {:ok, %{"id" => id} = me} when is_binary(id) and id != "" <- profile,
         true <- is_binary(me["mail"]) or is_binary(me["userPrincipalName"]),
         {:ok, %{"value" => value}} when is_list(value) <- sent do
      items =
        value
        |> Enum.filter(fn m ->
          is_map(m) and is_binary(m["id"]) and is_binary(m["webLink"]) and
            outlook_url?(m["webLink"]) and is_binary(m["sentDateTime"])
        end)
        |> Enum.sort_by(& &1["sentDateTime"], :desc)
        |> Enum.uniq_by(&(&1["conversationId"] || &1["id"]))
        |> Enum.take(@sent_limit)
        |> Enum.flat_map(fn m ->
          subject = clean_sent_text(m["subject"], 160)
          snippet = clean_sent_text(m["bodyPreview"], 200)
          to = outlook_recipients(m["toRecipients"])

          if subject == "" and snippet == "" do
            []
          else
            [
              %{
                "app" => "Outlook",
                "subject" => subject,
                "to" => to,
                "snippet" => snippet,
                "sentAt" => m["sentDateTime"],
                "url" => m["webLink"]
              }
              |> Map.reject(fn {_k, v} -> v in [nil, ""] end)
            ]
          end
        end)

      {:ok, items, %{"provider_user_id" => id}}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_provider_response}
    end
  end

  defp outlook_recipients(recipients) when is_list(recipients) do
    recipients
    |> Enum.take(4)
    |> Enum.flat_map(fn r ->
      name = clean_sent_text(get_in(r, ["emailAddress", "name"]), 60)
      address = clean_sent_text(get_in(r, ["emailAddress", "address"]), 80)

      cond do
        name != "" and address != "" and String.downcase(name) != String.downcase(address) ->
          ["#{name} <#{address}>"]

        address != "" ->
          [address]

        name != "" ->
          [name]

        true ->
          []
      end
    end)
    |> Enum.join(", ")
    |> String.slice(0, 160)
  end

  defp outlook_recipients(_recipients), do: ""

  defp clean_sent_text(value, max_chars) when is_binary(value) do
    value |> String.replace(~r/\s+/u, " ") |> String.trim() |> String.slice(0, max_chars)
  end

  defp clean_sent_text(_value, _max_chars), do: ""

  def read(request, now, opts \\ []) do
    sync_cursor = Keyword.get(opts, :sync_cursor)
    signal? = Keyword.get(opts, :signal, false) == true
    now_ms = DateTime.to_unix(now, :millisecond)

    if signal? and valid_outlook_cursor?(sync_cursor, now_ms) do
      case read_outlook_incremental(request, now, sync_cursor) do
        :fallback_full -> read_outlook_full(request, now)
        other -> other
      end
    else
      read_outlook_full(request, now)
    end
  end

  defp read_outlook_full(request, now) do
    since = now |> DateTime.add(-@week) |> DateTime.to_iso8601()
    sent_since = now |> DateTime.add(-@sent_days * 86_400) |> DateTime.to_iso8601()
    until = now |> DateTime.add(@week) |> DateTime.to_iso8601()

    mail_url = fn folder ->
      @graph <>
        "/mailFolders/" <>
        folder <>
        "/messages?" <>
        URI.encode_query(%{
          "$top" => 40,
          "$filter" => "receivedDateTime ge #{since}",
          "$orderby" => "receivedDateTime desc",
          "$select" => @mail_select
        })
    end

    inbox_delta_url =
      @graph <>
        "/mailFolders/inbox/messages/delta?" <>
        URI.encode_query(%{
          "$filter" => "receivedDateTime ge #{since}",
          "$orderby" => "receivedDateTime desc",
          "$select" => @mail_select <> ",isDraft"
        })

    unread_all_url =
      @graph <>
        "/messages?" <>
        URI.encode_query(%{
          "$top" => @unread_all_limit,
          "$filter" => "receivedDateTime ge #{since} and isRead eq false and isDraft eq false",
          "$orderby" => "receivedDateTime desc",
          "$select" => @mail_select <> ",isDraft,isRead"
        })

    sent_url =
      @graph <>
        "/mailFolders/SentItems/messages?" <>
        URI.encode_query(%{
          "$top" => @sent_reply_limit,
          "$filter" => "sentDateTime ge #{sent_since}",
          "$orderby" => "sentDateTime desc",
          "$select" => "id,conversationId,sentDateTime,parentFolderId"
        })

    mail_opts = [parameters: [ProactiveOutlookMailSource.text_body()], max_bytes: @mail_bytes]
    delta_mail_opts = [parameters: [@delta_prefer_header], max_bytes: @mail_bytes]

    [profile, inbox_delta, calendar, junk, unread_all, sent] =
      RecommendationMemberRead.map(
        [
          {@graph <> "?$select=id,mail,userPrincipalName", []},
          {inbox_delta_url, delta_mail_opts},
          {@graph <>
             "/calendarView?" <>
             URI.encode_query(%{
               "startDateTime" => DateTime.to_iso8601(now),
               "endDateTime" => until,
               "$top" => 40,
               "$orderby" => "start/dateTime",
               "$select" =>
                 "id,subject,start,end,isAllDay,webLink,organizer,attendees,isCancelled,bodyPreview,location,onlineMeeting,onlineMeetingUrl"
             }), []},
          {mail_url.("junkemail"), mail_opts},
          {unread_all_url, mail_opts},
          {sent_url, []}
        ],
        fn {url, opts} -> request.("GET", url, opts) end,
        6
      )

    with {:ok, %{"id" => id} = me} when is_binary(id) and id != "" <- profile,
         true <- is_binary(me["mail"]) or is_binary(me["userPrincipalName"]) do
      {mail, from_delta?} =
        case inbox_delta do
          {:error, {:member_provider_http, code}} when code in [400, 404, 405, 501] ->
            {request.("GET", mail_url.("inbox"), mail_opts), false}

          other ->
            {other, true}
        end

      mailbox = Enum.find([me["mail"], me["userPrincipalName"]], &(is_binary(&1) and &1 != ""))
      {inbox_items, mail_error} = messages(mail)

      delta_link =
        if from_delta? and is_nil(mail_error),
          do: seed_delta_link(request, mail, delta_mail_opts),
          else: nil

      junk_items = junk(junk, inbox_items)
      sent_index = index_sent_resp(sent)
      answered_threads = positive_sent_by_conv(sent)

      {extra_items, extra_lanes} =
        if is_nil(mail_error) do
          expand_inbox_subfolders(
            request,
            me,
            mail,
            inbox_items,
            junk,
            junk_items,
            unread_all,
            sent_index
          )
        else
          {[], []}
        end

      # Drop Inbox items positively answered by a newer-or-equal SentItems entry
      # whenever SentItems returned valid rows (decoupled from folder-walk
      # failures), and emit `:source_answered_threads` so `MemberSourceItems`
      # closes already-pooled items/wakeups and remembers the cutoff if a later
      # poll degrades or `SentItems` rolls past 50. Same-thread junk dedup and
      # strictly-newer subfolder supersession run post-pack in `member_fact/4`
      # so primary records survive when an extra item cannot fit the 20 KB cap.
      inbox_items =
        if map_size(answered_threads) > 0 do
          Enum.reject(inbox_items, fn item ->
            case parse_iso_us(item["messageTimestamp"]) do
              {:ok, at_us} -> not newer_than_map?(at_us, answered_threads, item["threadId"])
              :error -> false
            end
          end)
        else
          inbox_items
        end

      messages = inbox_items ++ extra_items ++ junk_items
      {events, calendar_error} = events(calendar, mailbox)
      failures = Enum.reject([mail_error, calendar_error], &is_nil/1)

      if length(failures) == 2 do
        {:error, :member_source_context_unavailable}
      else
        data = %{
          "messages" => messages,
          "items" => events,
          "memberRelation" => "your_recent_inbox_and_upcoming_events"
        }

        data =
          if extra_lanes != [],
            do: Map.put(data, :source_lanes, extra_lanes),
            else: data

        data =
          if map_size(answered_threads) > 0,
            do: Map.put(data, :source_answered_threads, answered_threads),
            else: data

        data =
          if is_binary(delta_link) do
            Map.put(data, :source_sync_cursor, %{
              "outlookDeltaLink" => delta_link,
              "userId" => id,
              "fullSyncAt" => DateTime.to_unix(now, :millisecond)
            })
          else
            data
          end

        {:ok, RecommendationMemberRead.warn(data, failures), %{"provider_user_id" => id}}
      end
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_provider_response}
    end
  end

  defp read_outlook_incremental(request, now, cursor) do
    case request.("GET", @graph <> "?$select=id,mail,userPrincipalName", []) do
      {:ok, %{"id" => id} = me} when is_binary(id) and id != "" ->
        cond do
          not (is_binary(me["mail"]) or is_binary(me["userPrincipalName"])) ->
            {:error, :invalid_provider_response}

          id != cursor["userId"] ->
            :fallback_full

          true ->
            delta_mail_opts = [parameters: [@delta_prefer_header], max_bytes: @mail_bytes]

            case fetch_outlook_delta(
                   request,
                   cursor["outlookDeltaLink"],
                   delta_mail_opts,
                   @max_delta_pages,
                   [],
                   0
                 ) do
              {:ok, raw_entries, next_delta_link} ->
                {messages, removed_message_ids} = classify_delta_entries(raw_entries, now)

                data = %{
                  "messages" => messages,
                  "items" => [],
                  "memberRelation" => "your_recent_inbox_and_upcoming_events",
                  :source_incremental => true,
                  :source_sync_cursor => %{
                    "outlookDeltaLink" => next_delta_link,
                    "userId" => id,
                    "fullSyncAt" => cursor["fullSyncAt"]
                  }
                }

                data =
                  if removed_message_ids != [],
                    do: Map.put(data, :source_removed_message_ids, removed_message_ids),
                    else: data

                {:ok, data, %{"provider_user_id" => id}}

              :fallback_full ->
                :fallback_full

              {:error, _} = error ->
                error
            end
        end

      {:error, _} = error ->
        error

      _ ->
        {:error, :invalid_provider_response}
    end
  end

  defp seed_delta_link(request, {:ok, %{} = body}, delta_mail_opts) do
    cond do
      valid_graph_delta_url?(body["@odata.deltaLink"]) ->
        body["@odata.deltaLink"]

      valid_graph_delta_url?(body["@odata.nextLink"]) ->
        follow_seed_delta_link(
          request,
          body["@odata.nextLink"],
          delta_mail_opts,
          @max_delta_pages - 1
        )

      true ->
        nil
    end
  end

  defp seed_delta_link(_request, _mail, _delta_mail_opts), do: nil

  defp follow_seed_delta_link(_request, _url, _opts, pages_left) when pages_left <= 0, do: nil

  defp follow_seed_delta_link(request, url, opts, pages_left) do
    if valid_graph_delta_url?(url) do
      case request.("GET", url, opts) do
        {:ok, %{} = body} ->
          cond do
            valid_graph_delta_url?(body["@odata.deltaLink"]) ->
              body["@odata.deltaLink"]

            pages_left > 1 and valid_graph_delta_url?(body["@odata.nextLink"]) ->
              follow_seed_delta_link(request, body["@odata.nextLink"], opts, pages_left - 1)

            true ->
              nil
          end

        _ ->
          nil
      end
    else
      nil
    end
  end

  defp fetch_outlook_delta(_request, _url, _opts, pages_left, _acc_rev, _count)
       when pages_left <= 0,
       do: :fallback_full

  defp fetch_outlook_delta(request, url, opts, pages_left, acc_rev, count) do
    if not valid_graph_delta_url?(url) do
      :fallback_full
    else
      case request.("GET", url, opts) do
        {:ok, %{"value" => value} = body} when is_list(value) ->
          if not Enum.all?(value, &is_map/1) do
            :fallback_full
          else
            next_count = count + length(value)

            if next_count > @max_delta_messages do
              :fallback_full
            else
              next_acc_rev = Enum.reverse(value, acc_rev)

              cond do
                Map.has_key?(body, "@odata.deltaLink") ->
                  if valid_graph_delta_url?(body["@odata.deltaLink"]) do
                    {:ok, Enum.reverse(next_acc_rev), body["@odata.deltaLink"]}
                  else
                    :fallback_full
                  end

                Map.has_key?(body, "@odata.nextLink") ->
                  if pages_left <= 1 do
                    :fallback_full
                  else
                    fetch_outlook_delta(
                      request,
                      body["@odata.nextLink"],
                      opts,
                      pages_left - 1,
                      next_acc_rev,
                      next_count
                    )
                  end

                true ->
                  :fallback_full
              end
            end
          end

        {:error, reason} ->
          if transient_or_auth_error?(reason), do: {:error, reason}, else: :fallback_full

        _ ->
          :fallback_full
      end
    end
  end

  defp classify_delta_entries(entries, now) do
    cutoff_us = DateTime.to_unix(DateTime.add(now, -@week), :microsecond)

    by_id =
      entries
      |> Enum.with_index()
      |> Enum.reduce(%{}, fn {m, idx}, acc ->
        cond do
          Map.has_key?(m, "@removed") ->
            if is_binary(m["id"]) and m["id"] != "",
              do: Map.put(acc, m["id"], {:remove, idx}),
              else: acc

          true ->
            with id when is_binary(id) and id != "" <- m["id"],
                 conv when is_binary(conv) and conv != "" <- m["conversationId"],
                 link when is_binary(link) <- m["webLink"],
                 true <- outlook_url?(link),
                 {:ok, received_us} <- parse_iso_us(m["receivedDateTime"]) do
              if m["isDraft"] == true or received_us < cutoff_us do
                Map.put(acc, id, {:remove, idx})
              else
                Map.put(acc, id, {:keep, m, received_us, idx})
              end
            else
              _ -> acc
            end
        end
      end)

    messages =
      by_id
      |> Enum.flat_map(fn
        {_id, {:keep, m, received_us, idx}} -> [{received_us, idx, m}]
        _ -> []
      end)
      |> Enum.sort_by(fn {received_us, idx, _m} -> {received_us, idx} end, :desc)
      |> Enum.map(&elem(&1, 2))
      |> Enum.uniq_by(& &1["conversationId"])
      |> Enum.map(&build_message/1)

    removed_message_ids =
      by_id
      |> Enum.flat_map(fn
        {id, {:remove, idx}} -> [{idx, id}]
        _ -> []
      end)
      |> Enum.sort_by(&elem(&1, 0), :asc)
      |> Enum.map(&elem(&1, 1))

    {messages, removed_message_ids}
  end

  defp valid_outlook_cursor?(
         %{"outlookDeltaLink" => link, "userId" => user_id, "fullSyncAt" => full_sync_at},
         now_ms
       )
       when is_binary(link) and is_binary(user_id) and user_id != "" and
              is_integer(full_sync_at) and full_sync_at > 0 do
    valid_graph_delta_url?(link) and now_ms - full_sync_at < @full_reconcile_ms
  end

  defp valid_outlook_cursor?(_cursor, _now_ms), do: false

  defp valid_graph_delta_url?(url) when is_binary(url) do
    byte_size(url) > 0 and byte_size(url) <= 4_096 and
      not Regex.match?(~r/[\s\x00-\x1F\x7F]/u, url) and
      not String.contains?(url, "\\") and
      case URI.parse(url) do
        %URI{
          scheme: "https",
          host: "graph.microsoft.com",
          userinfo: nil,
          port: port,
          path: path,
          fragment: nil
        }
        when port in [nil, 443] and is_binary(path) ->
          String.starts_with?(path, "/v1.0/") and
            String.ends_with?(path, "/messages/delta") and
            not String.contains?(path, "..") and
            not String.contains?(String.downcase(path), "%2e") and
            not String.contains?(String.downcase(path), "%5c")

        _ ->
          false
      end
  end

  defp valid_graph_delta_url?(_url), do: false

  defp transient_or_auth_error?(reason) do
    RecommendationMemberRead.transient?(reason) or
      reason in [
        {:member_provider_http, 401},
        {:member_provider_http, 403},
        {:http, 401},
        {:http, 403}
      ]
  end

  defp messages({:ok, %{"value" => value}}) when is_list(value) do
    items =
      value
      |> Enum.filter(fn m ->
        is_map(m) and m["isDraft"] != true and is_binary(m["id"]) and
          is_binary(m["conversationId"]) and
          is_binary(m["webLink"]) and outlook_url?(m["webLink"]) and
          is_binary(m["receivedDateTime"])
      end)
      |> Enum.sort_by(&received_sort_key(&1["receivedDateTime"]), :desc)
      |> Enum.uniq_by(& &1["conversationId"])
      |> Enum.take(40)
      |> Enum.map(&build_message/1)

    {items, nil}
  end

  defp messages({:error, reason}), do: {[], reason}
  defp messages(_), do: {[], :member_source_context_unavailable}

  defp received_sort_key(ts) do
    case parse_iso_us(ts) do
      {:ok, us} -> {1, us}
      :error -> {0, 0}
    end
  end

  defp build_message(m, fallback_subject? \\ false) do
    sender = get_in(m, ["from", "emailAddress", "address"])
    author = get_in(m, ["from", "emailAddress", "name"]) || sender

    subject =
      if fallback_subject?,
        do: message_subject(m["subject"], m["bodyPreview"], author),
        else: m["subject"]

    %{
      "messageId" => m["id"],
      "threadId" => m["conversationId"],
      "subject" => subject,
      "sender" => sender,
      "messageTimestamp" => m["receivedDateTime"],
      "webUrl" => m["webLink"]
    }
    |> Map.put("context", mail_context(m))
    |> RecommendationSourceQuote.put(
      title: subject,
      author: author,
      author_email: sender,
      body: mail_quote(m)
    )
  end

  defp message_subject(subject, preview, author) do
    cond do
      is_binary(subject) and String.trim(subject) != "" ->
        subject

      true ->
        Enum.find_value([preview, author], fn
          val when is_binary(val) ->
            cleaned =
              val |> String.replace(~r/\s+/u, " ") |> String.trim() |> String.slice(0, 120)

            if cleaned != "", do: cleaned

          _ ->
            nil
        end) || subject
    end
  end

  # Reads unread, non-draft mail from visible subfolders of `Inbox` (never
  # hardcoding folder names), using a pure-GET ancestor walk. Fails closed on
  # incomplete classification or unusable `SentItems` pagination so neither
  # hidden/system folders nor already-answered threads leak into the pool.
  defp expand_inbox_subfolders(
         request,
         me,
         {:ok, %{"value" => inbox_raw}},
         inbox_items,
         junk_resp,
         junk_items,
         {:ok, %{"value" => unread_raw}},
         {:ok, sent_conv_latest, sent_has_more?, oldest_sent_us, inferred_sent_ids}
       )
       when is_list(inbox_raw) and is_list(unread_raw) do
    self_addrs =
      [me["mail"], me["userPrincipalName"]]
      |> Enum.filter(&(is_binary(&1) and String.trim(&1) != ""))
      |> MapSet.new(&(&1 |> String.trim() |> String.downcase()))

    junk_raw =
      case junk_resp do
        {:ok, %{"value" => list}} when is_list(list) -> list
        _ -> []
      end

    inferred_inbox_ids = parent_folder_ids(inbox_raw)
    inferred_junk_ids = parent_folder_ids(junk_raw)

    skip_folder_ids =
      MapSet.union(inferred_inbox_ids, MapSet.union(inferred_junk_ids, inferred_sent_ids))

    inbox_latest_by_conv = latest_received_by_conv(inbox_raw)
    known_urls = MapSet.new(inbox_items ++ junk_items, & &1["webUrl"])

    pre_filtered =
      unread_raw
      |> Enum.flat_map(fn m ->
        with true <- is_map(m) and m["isDraft"] != true and m["isRead"] != true,
             id when is_binary(id) and id != "" <- m["id"],
             conv when is_binary(conv) and conv != "" <- m["conversationId"],
             parent when is_binary(parent) and parent != "" <- m["parentFolderId"],
             link when is_binary(link) <- m["webLink"],
             true <- outlook_url?(link),
             false <- MapSet.member?(known_urls, link),
             false <- MapSet.member?(skip_folder_ids, parent),
             {:ok, received_us} <- parse_iso_us(m["receivedDateTime"]),
             false <- self_sender?(m, self_addrs),
             true <- newer_than_map?(received_us, inbox_latest_by_conv, conv),
             true <- newer_than_map?(received_us, sent_conv_latest, conv),
             false <- sent_has_more? and received_us <= oldest_sent_us do
          [%{raw: m, conv_id: conv, parent_id: parent, received_us: received_us}]
        else
          _ -> []
        end
      end)

    unknown_fids = pre_filtered |> Enum.map(& &1.parent_id) |> Enum.uniq()
    lanes = ~w(outlook_sent_replies outlook_folders)

    case classify_inbox_subfolders(request, unknown_fids, inferred_junk_ids, inferred_sent_ids) do
      {:ok, allowed_fids} ->
        candidates =
          pre_filtered
          |> Enum.filter(&MapSet.member?(allowed_fids, &1.parent_id))
          |> Enum.sort_by(& &1.received_us, :desc)
          |> Enum.uniq_by(& &1.conv_id)

        {replies, folders} =
          Enum.split_with(candidates, &Map.has_key?(sent_conv_latest, &1.conv_id))

        reply_items =
          replies
          |> Enum.take(@sent_replies)
          |> Enum.map(fn c ->
            c.raw
            |> build_message(true)
            |> Map.put("memberRelation", "replied_in_your_thread")
            |> Map.put("memberLane", "outlook_sent_replies")
          end)

        folder_items =
          folders
          |> Enum.take(@folder_items)
          |> Enum.map(fn c ->
            c.raw
            |> build_message(true)
            |> Map.put("memberRelation", "in_your_mail_folder")
            |> Map.put("memberLane", "outlook_folders")
          end)

        {reply_items ++ folder_items, lanes}

      :incomplete ->
        {[], []}
    end
  end

  defp expand_inbox_subfolders(_, _, _, _, _, _, _, _), do: {[], []}

  defp index_sent_resp({:ok, %{"value" => sent_raw} = sent_body}) when is_list(sent_raw),
    do: index_sent(sent_raw, sent_body)

  defp index_sent_resp(_resp), do: :incomplete

  defp positive_sent_by_conv({:ok, %{"value" => sent_raw}}) when is_list(sent_raw) do
    Enum.reduce(sent_raw, %{}, fn m, acc ->
      with true <- is_map(m),
           conv when is_binary(conv) and conv != "" <- m["conversationId"],
           {:ok, sent_us} <- parse_iso_us(m["sentDateTime"]) do
        Map.update(acc, conv, sent_us, &max(&1, sent_us))
      else
        _ -> acc
      end
    end)
  end

  defp positive_sent_by_conv(_resp), do: %{}

  defp index_sent(sent_raw, sent_body) do
    has_more? = Map.has_key?(sent_body, "@odata.nextLink")
    sent_ids = parent_folder_ids(sent_raw)

    result =
      Enum.reduce_while(sent_raw, {:ok, %{}, nil}, fn m, {:ok, acc, oldest} ->
        with true <- is_map(m),
             conv when is_binary(conv) and conv != "" <- m["conversationId"],
             {:ok, sent_us} <- parse_iso_us(m["sentDateTime"]) do
          next_acc = Map.update(acc, conv, sent_us, &max(&1, sent_us))
          next_oldest = if is_nil(oldest), do: sent_us, else: min(oldest, sent_us)
          {:cont, {:ok, next_acc, next_oldest}}
        else
          _ -> {:halt, :incomplete}
        end
      end)

    case result do
      {:ok, _by_conv, nil} when has_more? -> :incomplete
      {:ok, by_conv, oldest_us} -> {:ok, by_conv, has_more?, oldest_us, sent_ids}
      :incomplete -> :incomplete
    end
  end

  defp parent_folder_ids(raw_messages) do
    raw_messages
    |> Enum.flat_map(fn
      %{"parentFolderId" => fid} when is_binary(fid) and fid != "" -> [fid]
      _ -> []
    end)
    |> MapSet.new()
  end

  defp latest_received_by_conv(raw_messages) do
    Enum.reduce(raw_messages, %{}, fn m, acc ->
      with true <- is_map(m),
           conv when is_binary(conv) and conv != "" <- m["conversationId"],
           {:ok, received_us} <- parse_iso_us(m["receivedDateTime"]) do
        Map.update(acc, conv, received_us, &max(&1, received_us))
      else
        _ -> acc
      end
    end)
  end

  defp self_sender?(m, self_addrs) do
    case get_in(m, ["from", "emailAddress", "address"]) do
      addr when is_binary(addr) ->
        MapSet.member?(self_addrs, addr |> String.trim() |> String.downcase())

      _ ->
        false
    end
  end

  defp newer_than_map?(ts_us, map, key) do
    case Map.get(map, key) do
      nil -> true
      other_us -> ts_us > other_us
    end
  end

  defp parse_iso_us(value) when is_binary(value) and value != "" do
    case DateTime.from_iso8601(value) do
      {:ok, dt, _offset} -> {:ok, DateTime.to_unix(dt, :microsecond)}
      _ -> :error
    end
  end

  defp parse_iso_us(_value), do: :error

  defp classify_inbox_subfolders(_request, [], _junk_ids, _sent_ids), do: {:ok, MapSet.new()}

  defp classify_inbox_subfolders(request, unknown_fids, junk_ids, sent_ids) do
    inbox_url = @graph <> "/mailFolders/inbox?$select=id,parentFolderId"

    with {:ok, %{"id" => inbox_id, "parentFolderId" => root_id}}
         when is_binary(inbox_id) and inbox_id != "" and is_binary(root_id) and root_id != "" <-
           request.("GET", inbox_url, []) do
      excluded_anchors =
        junk_ids
        |> MapSet.union(sent_ids)
        |> MapSet.put(root_id)

      initial =
        unknown_fids
        |> Enum.reject(&(&1 == inbox_id or MapSet.member?(excluded_anchors, &1)))
        |> Enum.uniq()

      with {:ok, meta} <- walk_folders(request, initial, %{}, 0, 0, inbox_id, excluded_anchors) do
        resolve_allowed(initial, meta)
      end
    else
      _ -> :incomplete
    end
  end

  defp walk_folders(_request, [], meta, _depth, _used, _inbox_id, _excluded), do: {:ok, meta}

  defp walk_folders(_request, _frontier, _meta, depth, _used, _inbox_id, _excluded)
       when depth >= @max_folder_depth,
       do: :incomplete

  defp walk_folders(request, frontier, meta, depth, used, inbox_id, excluded) do
    {valid, invalid} = Enum.split_with(frontier, &valid_folder_id?/1)
    meta = Enum.reduce(invalid, meta, &Map.put(&2, &1, :exclude))

    to_fetch =
      valid
      |> Enum.uniq()
      |> Enum.reject(&Map.has_key?(meta, &1))

    cond do
      to_fetch == [] ->
        {:ok, meta}

      used + length(to_fetch) > @max_folder_lookups ->
        :incomplete

      true ->
        step =
          to_fetch
          |> Enum.chunk_every(6)
          |> Enum.reduce_while({:ok, meta, []}, fn chunk, {:ok, acc, next} ->
            responses =
              RecommendationMemberRead.map(
                chunk,
                fn fid ->
                  url =
                    @graph <>
                      "/mailFolders/" <>
                      URI.encode_www_form(fid) <> "?$select=id,parentFolderId,isHidden"

                  {fid, request.("GET", url, [])}
                end,
                6
              )

            case apply_folder_responses(responses, acc, next, inbox_id, excluded) do
              {:ok, next_acc, next_frontier} -> {:cont, {:ok, next_acc, next_frontier}}
              :incomplete -> {:halt, :incomplete}
            end
          end)

        case step do
          {:ok, next_meta, next_frontier} ->
            walk_folders(
              request,
              Enum.uniq(next_frontier),
              next_meta,
              depth + 1,
              used + length(to_fetch),
              inbox_id,
              excluded
            )

          :incomplete ->
            :incomplete
        end
    end
  end

  defp apply_folder_responses(responses, meta, next, inbox_id, excluded) do
    Enum.reduce_while(responses, {:ok, meta, next}, fn {fid, resp}, {:ok, acc, frontier} ->
      case resp do
        {:ok, %{"id" => ^fid} = folder} ->
          parent = folder["parentFolderId"]

          cond do
            folder["isHidden"] == true ->
              {:cont, {:ok, Map.put(acc, fid, :exclude), frontier}}

            not is_binary(parent) or parent == "" or parent == fid ->
              {:cont, {:ok, Map.put(acc, fid, :exclude), frontier}}

            parent == inbox_id ->
              {:cont, {:ok, Map.put(acc, fid, :allow), frontier}}

            MapSet.member?(excluded, parent) ->
              {:cont, {:ok, Map.put(acc, fid, :exclude), frontier}}

            true ->
              {:cont, {:ok, Map.put(acc, fid, {:parent, parent}), [parent | frontier]}}
          end

        {:error, {:member_provider_http, 404}} ->
          {:cont, {:ok, Map.put(acc, fid, :exclude), frontier}}

        _ ->
          {:halt, :incomplete}
      end
    end)
  end

  defp resolve_allowed(fids, meta) do
    Enum.reduce_while(fids, {:ok, MapSet.new()}, fn fid, {:ok, allowed} ->
      case resolve_folder_node(fid, meta, MapSet.new(), 0) do
        :allow -> {:cont, {:ok, MapSet.put(allowed, fid)}}
        :exclude -> {:cont, {:ok, allowed}}
        :incomplete -> {:halt, :incomplete}
      end
    end)
  end

  defp resolve_folder_node(_fid, _meta, _visited, depth) when depth >= @max_folder_depth,
    do: :incomplete

  defp resolve_folder_node(fid, meta, visited, depth) do
    if MapSet.member?(visited, fid) do
      :exclude
    else
      case Map.get(meta, fid) do
        :allow ->
          :allow

        :exclude ->
          :exclude

        {:parent, parent} ->
          resolve_folder_node(parent, meta, MapSet.put(visited, fid), depth + 1)

        nil ->
          :incomplete
      end
    end
  end

  defp valid_folder_id?(id),
    do: is_binary(id) and byte_size(id) in 1..512 and Regex.match?(~r/^[A-Za-z0-9_+\/=-]+$/, id)

  # Junk mail joins the inbox mail, marked as junk. A conversation already in
  # the inbox stays inbox mail. A failed junk read only leaves junk mail out;
  # the inbox decides readability.
  defp junk({:ok, %{"value" => value}} = junk, messages) when is_list(value) do
    threads = MapSet.new(messages, & &1["threadId"])
    {items, nil} = messages(junk)

    items
    |> Enum.reject(&MapSet.member?(threads, &1["threadId"]))
    |> Enum.take(@junk)
    |> Enum.map(&Map.put(&1, "memberRelation", "in_your_junk_folder"))
  end

  defp junk(_junk, _messages), do: []

  # The pool keeps no attachment. The proactive check reads a mail's attachments
  # before it judges one marked unread.
  defp mail_context(message) do
    context =
      RecommendationSourceContext.attach(
        mail_text(message),
        ~w(sender body bodyPreview)
      )["context"]

    if message["hasAttachments"] == true,
      do: Map.put(context, "attachments", "unread"),
      else: context
  end

  defp mail_text(message) do
    body =
      case ProactiveOutlookMailSource.message_text(message) do
        {:ok, text} when text != "" -> %{"body" => String.replace(text, ~r/\s+/u, " ")}
        _ -> %{"bodyPreview" => message["bodyPreview"]}
      end

    case mail_sender(message) do
      sender when is_binary(sender) and sender != "" -> Map.put(body, "sender", sender)
      _ -> body
    end
  end

  defp mail_sender(message) do
    name = get_in(message, ["from", "emailAddress", "name"]) |> trim_blank()
    address = get_in(message, ["from", "emailAddress", "address"]) |> trim_blank()

    cond do
      is_binary(name) and is_binary(address) and String.downcase(name) != String.downcase(address) ->
        "#{name} <#{address}>"

      is_binary(address) ->
        address

      is_binary(name) ->
        name

      true ->
        nil
    end
  end

  defp trim_blank(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp trim_blank(_value), do: nil

  # The unique body keeps its lines. The model context collapses them.
  defp mail_quote(message),
    do: ProactiveOutlookMailSource.quote_body(message) || {:plain, message["bodyPreview"]}

  defp events({:ok, %{"value" => value}}, mailbox) when is_list(value) do
    items =
      value
      |> Enum.filter(fn event ->
        is_map(event) and event["isCancelled"] != true and is_binary(event["id"]) and
          is_binary(event["webLink"]) and
          outlook_url?(event["webLink"]) and
          member_event?(event, mailbox)
      end)
      |> Enum.uniq_by(& &1["id"])
      |> Enum.take(40)
      |> Enum.map(fn event ->
        {attendee_count, others, structured_attendees} = outlook_other_attendees(event, mailbox)
        summary = others |> Enum.join(", ") |> String.slice(0, 240)
        clean_body = SalixMeet.CalendarPreparation.strip_legacy_block(event["bodyPreview"])
        {meeting_platform, meeting_url} = outlook_meeting_link(event, clean_body)
        organizer_self = outlook_organizer_self?(event, mailbox)

        event
        |> Map.put("bodyPreview", clean_body)
        |> Map.put("webUrl", event["webLink"])
        |> Map.put("attendeeCount", attendee_count)
        |> Map.put("organizerSelf", organizer_self)
        |> then(
          &if(event["isAllDay"] == true,
            do: Map.put(&1, "isAllDay", true),
            else: Map.delete(&1, "isAllDay")
          )
        )
        |> then(&if(summary != "", do: Map.put(&1, "attendeesSummary", summary), else: &1))
        |> then(
          &if(structured_attendees != [],
            do: Map.put(&1, "attendees", structured_attendees),
            else: &1
          )
        )
        |> then(
          &if(is_binary(meeting_url),
            do:
              &1
              |> Map.put("meetingUrl", meeting_url)
              |> Map.put("meetingPlatform", meeting_platform),
            else: &1
          )
        )
        |> RecommendationSourceContext.attach(~w(bodyPreview location))
        |> Map.take(
          ~w(id subject start end isAllDay webUrl attendeeCount attendeesSummary attendees meetingUrl meetingPlatform organizerSelf context)
        )
        |> RecommendationSourceQuote.put(
          title: event["subject"],
          body: {:plain, clean_body}
        )
      end)

    {items, nil}
  end

  defp events({:error, reason}, _), do: {[], reason}
  defp events(_, _), do: {[], :member_source_context_unavailable}

  defp outlook_url?(url) do
    case URI.parse(url) do
      %URI{scheme: "https", host: host, userinfo: nil} ->
        host in ~w(outlook.office.com outlook.office365.com outlook.live.com outlook.cloud.microsoft)

      _ ->
        false
    end
  end

  defp member_event?(_event, mailbox) when not is_binary(mailbox), do: false

  defp member_event?(event, mailbox) do
    self = String.downcase(mailbox)
    organizer = get_in(event, ["organizer", "emailAddress", "address"])
    attendees = event["attendees"] || []

    (is_binary(organizer) and String.downcase(organizer) == self) or
      (is_list(attendees) and
         Enum.any?(attendees, fn attendee ->
           address = get_in(attendee, ["emailAddress", "address"])

           is_binary(address) and String.downcase(address) == self and
             get_in(attendee, ["status", "response"]) != "declined"
         end))
  end

  defp outlook_other_attendees(event, mailbox) do
    self = if is_binary(mailbox), do: String.downcase(mailbox), else: ""

    eligible =
      event
      |> Map.get("attendees", [])
      |> List.wrap()
      |> Enum.filter(fn attendee ->
        address = get_in(attendee, ["emailAddress", "address"]) || ""

        is_map(attendee) and String.downcase(address) != self and
          attendee["type"] != "resource" and
          attendee["resource"] != true and
          get_in(attendee, ["status", "response"]) != "declined"
      end)

    summary_entries =
      eligible
      |> Enum.take(12)
      |> Enum.flat_map(fn attendee ->
        name = get_in(attendee, ["emailAddress", "name"])
        email = get_in(attendee, ["emailAddress", "address"])

        cond do
          is_binary(name) and String.trim(name) != "" and is_binary(email) and email != "" ->
            ["#{String.trim(name)} <#{email}>"]

          is_binary(email) and email != "" ->
            [email]

          is_binary(name) and String.trim(name) != "" ->
            [String.trim(name)]

          true ->
            []
        end
      end)

    structured_attendees =
      eligible
      |> Enum.flat_map(fn attendee ->
        name = sanitize_attendee_text(get_in(attendee, ["emailAddress", "name"]), 120)
        email = sanitize_attendee_text(get_in(attendee, ["emailAddress", "address"]), 254)

        entry =
          %{}
          |> then(&if(name != "", do: Map.put(&1, "name", name), else: &1))
          |> then(&if(email != "", do: Map.put(&1, "email", email), else: &1))

        if entry == %{}, do: [], else: [entry]
      end)
      |> Enum.take(4)

    {length(eligible), summary_entries, structured_attendees}
  end

  defp sanitize_attendee_text(value, max_len) when is_binary(value) do
    value
    |> String.replace(~r/[\x00-\x1F\x7F]+/u, " ")
    |> String.trim()
    |> String.slice(0, max_len)
  end

  defp sanitize_attendee_text(_, _), do: ""

  defp outlook_organizer_self?(event, mailbox) when is_binary(mailbox) do
    organizer = get_in(event, ["organizer", "emailAddress", "address"])
    is_binary(organizer) and String.downcase(organizer) == String.downcase(mailbox)
  end

  defp outlook_organizer_self?(_event, _mailbox), do: false

  defp outlook_meeting_link(event, clean_body) do
    candidates = [
      get_in(event, ["onlineMeeting", "joinUrl"]),
      event["onlineMeetingUrl"]
    ]

    case Enum.find_value(
           candidates,
           &SalixCalendar.OccurrenceQualification.canonical_meeting_url/1
         ) do
      {platform, url} ->
        {Atom.to_string(platform), url}

      nil ->
        location_text =
          case event["location"] do
            %{"displayName" => name} when is_binary(name) -> name
            text when is_binary(text) -> text
            _ -> nil
          end

        fallback =
          SalixCalendar.OccurrenceQualification.text_meeting_url(location_text) ||
            SalixCalendar.OccurrenceQualification.text_meeting_url(clean_body)

        case SalixCalendar.OccurrenceQualification.canonical_meeting_url(fallback) do
          {platform, url} -> {Atom.to_string(platform), url}
          nil -> {nil, nil}
        end
    end
  end
end
