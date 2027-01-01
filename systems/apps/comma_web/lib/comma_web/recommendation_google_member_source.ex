defmodule CommaWeb.RecommendationGoogleMemberSource do
  @moduledoc false

  require SystemsRuntime.Proc

  alias CommaWeb.{RecommendationMemberRead, RecommendationSourceQuote}

  # Official Google APIs through the account-pinned proxy. Each read uses the
  # provider-asserted self identity of the same consented account.
  @gmail "https://gmail.googleapis.com/gmail/v1/users/me"
  @calendar "https://www.googleapis.com/calendar/v3/calendars/primary"
  @drive "https://www.googleapis.com/drive/v3"
  @week 7 * 86_400
  @awaiting "in:inbox -category:promotions newer_than:7d"
  @primary "in:inbox -category:promotions -category:updates -category:social -category:forums newer_than:7d"
  @promotions "in:inbox category:promotions newer_than:7d"
  @spam "in:spam newer_than:7d"
  @window 15
  @recent_window 40
  @max_inbox_threads 40
  @thread_concurrency 10
  @sent_window 25
  @sent_query "in:sent newer_than:30d"
  @sent_reply_unread_query "is:unread -in:inbox -in:spam -in:trash -in:sent -in:drafts -in:chats -category:promotions -is:muted -in:snoozed newer_than:7d"
  @sent_reply_unread_window 200
  @sent_reply_sent_window 200
  @sent_reply_limit 10
  @sent_reply_chunk_size 5
  @max_mime_depth 8
  @max_mime_children 32
  @max_mime_parts 64
  @sent_reply_excluded_labels ~w(INBOX SENT SPAM TRASH DRAFT CHAT CATEGORY_PROMOTIONS)
  @promo_window 5
  @junk 10
  @full_sync_interval_ms 60 * 60 * 1_000
  @history_max_pages 3
  @history_page_size 100
  @history_max_threads 20

  @doc """
  Bounded metadata read of the member's own sent Gmail messages of the last 30
  days (`in:sent newer_than:30d`), newest per thread first, for portrait
  enrichment. Uses `format=metadata` (Subject/To headers + snippet) to stay
  lightweight and read-only.
  """
  def own_sent_messages(request, _now) do
    list_url =
      @gmail <>
        "/messages?" <> URI.encode_query(%{"q" => @sent_query, "maxResults" => @sent_window})

    [profile, listed] =
      RecommendationMemberRead.map([@gmail <> "/profile", list_url], &request.("GET", &1, []), 2)

    with {:ok, %{"emailAddress" => email}} when is_binary(email) and email != "" <- profile,
         {:ok, listed} when is_map(listed) <- listed do
      items =
        listed
        |> Map.get("messages", [])
        |> List.wrap()
        |> Enum.filter(&(is_map(&1) and valid_id?(&1["id"])))
        |> Enum.uniq_by(& &1["id"])
        |> Enum.take(@sent_window)
        |> RecommendationMemberRead.map(
          &request.(
            "GET",
            @gmail <>
              "/messages/" <>
              &1["id"] <>
              "?format=metadata&metadataHeaders=Subject&metadataHeaders=To&metadataHeaders=Date",
            []
          ),
          8
        )
        |> Enum.flat_map(fn
          {:ok, message} when is_map(message) -> sent_mail_item(message, email)
          _ -> []
        end)
        |> Enum.sort_by(&elem(&1, 0), :desc)
        |> Enum.uniq_by(&elem(&1, 1))
        |> Enum.map(&elem(&1, 2))

      {:ok, items, %{"provider_mailbox" => email}}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_provider_response}
    end
  end

  defp sent_mail_item(message, email) do
    labels = if is_list(message["labelIds"]), do: message["labelIds"], else: []

    if valid_id?(message["id"]) and "SENT" in labels and
         Enum.all?(~w(SPAM TRASH DRAFT), &(&1 not in labels)) do
      headers =
        Map.new(
          List.wrap(get_in(message, ["payload", "headers"])),
          &{String.downcase(&1["name"] || ""), &1["value"]}
        )

      subject = clean_sent_text(headers["subject"], 160)
      to = clean_sent_text(headers["to"], 160)
      snippet = clean_sent_text(message["snippet"], 200)

      if subject == "" and snippet == "" do
        []
      else
        thread_key =
          if is_binary(message["threadId"]) and message["threadId"] != "",
            do: message["threadId"],
            else: message["id"]

        item =
          %{
            "app" => "Gmail",
            "subject" => subject,
            "to" => to,
            "snippet" => snippet,
            "sentAt" => timestamp(message["internalDate"]),
            "url" =>
              "https://mail.google.com/mail/?authuser=" <>
                URI.encode_www_form(email) <> "#sent/" <> message["id"]
          }
          |> Map.reject(fn {_k, v} -> v in [nil, ""] end)

        [{internal_ms(message), thread_key, item}]
      end
    else
      []
    end
  end

  defp clean_sent_text(value, max_chars) when is_binary(value) do
    value |> String.replace(~r/\s+/u, " ") |> String.trim() |> String.slice(0, max_chars)
  end

  defp clean_sent_text(_value, _max_chars), do: ""

  defp incremental_cursor(opts, %DateTime{} = now) do
    now_ms = DateTime.to_unix(now, :millisecond)

    case Keyword.get(opts, :sync_cursor) do
      %{
        "gmailHistoryId" => hid,
        "mailbox" => mailbox,
        "fullSyncAt" => full_sync_at
      }
      when is_binary(hid) and is_binary(mailbox) and mailbox != "" and
             is_integer(full_sync_at) and full_sync_at > 0 ->
        if valid_history_id(hid) != nil and now_ms - full_sync_at < @full_sync_interval_ms do
          {:ok,
           %{
             history_id: hid,
             mailbox: mailbox,
             full_sync_at: full_sync_at
           }}
        else
          :full
        end

      _ ->
        :full
    end
  end

  defp read_gmail_incremental(
         request,
         %DateTime{} = now,
         opts,
         %{history_id: prev_history_id, mailbox: prev_mailbox, full_sync_at: prev_full_sync_at}
       ) do
    case request.("GET", @gmail <> "/profile", []) do
      {:ok, %{"emailAddress" => email} = profile} when is_binary(email) and email != "" ->
        if String.downcase(email) != String.downcase(prev_mailbox) do
          read_gmail_full(request, now, opts, {:ok, profile})
        else
          profile_history_id = valid_history_id(profile["historyId"])

          case fetch_gmail_history(
                 request,
                 prev_history_id,
                 nil,
                 @history_max_pages,
                 [],
                 MapSet.new(),
                 nil
               ) do
            :fallback_full ->
              read_gmail_full(request, now, opts, {:ok, profile})

            {:error, _} = error ->
              error

            {:ok, [], history_id} ->
              next_hid = max_history_id(prev_history_id, history_id || profile_history_id)

              {:ok,
               %{
                 "messages" => [],
                 "memberRelation" => "awaiting_your_reply",
                 :source_incremental => true,
                 :source_removed_thread_ids => [],
                 :source_sync_cursor => %{
                   "gmailHistoryId" => next_hid,
                   "mailbox" => email,
                   "fullSyncAt" => prev_full_sync_at
                 }
               }, %{"provider_mailbox" => email}}

            {:ok, thread_ids, history_id} ->
              terms = target_terms(opts)
              now_ms = DateTime.to_unix(now, :millisecond)
              cutoff_ms = now_ms - @week * 1_000
              sent_cutoff_ms = now_ms - 30 * 86_400 * 1_000

              raw_threads =
                RecommendationMemberRead.map(
                  thread_ids,
                  &{&1,
                   bind_thread_response(
                     &1,
                     request.("GET", @gmail <> "/threads/" <> &1 <> "?format=full", [])
                   )},
                  @thread_concurrency
                )

              {items_rev, removed_rev, transient_error, unauthorized?, unreadable?} =
                Enum.reduce(raw_threads, {[], [], nil, false, false}, fn {tid, res},
                                                                         {items_acc, rem_acc,
                                                                          trans_err, unauth?,
                                                                          unread?} ->
                  case res do
                    {:ok, thread} when is_map(thread) ->
                      case classify_incremental_thread(
                             thread,
                             tid,
                             email,
                             terms,
                             cutoff_ms,
                             sent_cutoff_ms
                           ) do
                        {:ok, item} ->
                          {[item | items_acc], rem_acc, trans_err, unauth?, unread?}

                        :removed ->
                          {items_acc, [tid | rem_acc], trans_err, unauth?, unread?}

                        :missing ->
                          {items_acc, rem_acc, trans_err, unauth?, true}
                      end

                    {:error, {:member_provider_http, 404}} ->
                      {items_acc, [tid | rem_acc], trans_err, unauth?, unread?}

                    {:error, {:member_provider_http, 401}} ->
                      {items_acc, rem_acc, trans_err, true, true}

                    {:error, reason} ->
                      next_trans =
                        if is_nil(trans_err) and RecommendationMemberRead.transient?(reason),
                          do: reason,
                          else: trans_err

                      {items_acc, rem_acc, next_trans, unauth?, true}

                    _other ->
                      {items_acc, rem_acc, trans_err, unauth?, true}
                  end
                end)

              items = Enum.reverse(items_rev)
              removed_tids = Enum.reverse(removed_rev)

              if unauthorized? and items == [] and removed_tids == [] do
                {:error, {:member_provider_http, 401}}
              else
                next_hid =
                  if is_nil(transient_error) and not unreadable? do
                    max_history_id(prev_history_id, history_id || profile_history_id)
                  else
                    prev_history_id
                  end

                data = %{
                  "messages" => items,
                  "memberRelation" => "awaiting_your_reply",
                  :source_incremental => true,
                  :source_removed_thread_ids => removed_tids,
                  :source_sync_cursor => %{
                    "gmailHistoryId" => next_hid,
                    "mailbox" => email,
                    "fullSyncAt" => prev_full_sync_at
                  }
                }

                data =
                  if not is_nil(transient_error) or unreadable? do
                    Map.put(data, :source_warnings, [
                      transient_error || :member_source_context_unavailable
                    ])
                  else
                    data
                  end

                {:ok, data, %{"provider_mailbox" => email}}
              end
          end
        end

      {:error, _} = error ->
        error

      _ ->
        {:error, :invalid_provider_response}
    end
  end

  defp fetch_gmail_history(
         _request,
         _start_history_id,
         _page_token,
         0,
         _tids_rev,
         _seen,
         _latest_hid
       ),
       do: :fallback_full

  defp fetch_gmail_history(
         request,
         start_history_id,
         page_token,
         pages_left,
         tids_rev,
         seen,
         latest_hid
       ) do
    params =
      %{"startHistoryId" => start_history_id, "maxResults" => @history_page_size}
      |> then(fn map ->
        if is_binary(page_token) and page_token != "",
          do: Map.put(map, "pageToken", page_token),
          else: map
      end)

    url = @gmail <> "/history?" <> URI.encode_query(params)

    case request.("GET", url, []) do
      {:ok, %{} = body} ->
        history_entries = Map.get(body, "history", [])
        next_page_token = Map.get(body, "nextPageToken")
        page_hid = valid_history_id(body["historyId"])
        first_hid = latest_hid || page_hid

        valid_entries? =
          is_list(history_entries) and Enum.all?(history_entries, &is_map/1) and
            (is_nil(next_page_token) or is_binary(next_page_token))

        if not valid_entries? do
          :fallback_full
        else
          {next_rev, next_seen} =
            history_entries
            |> extract_history_thread_ids()
            |> Enum.reduce({tids_rev, seen}, fn tid, {acc_rev, acc_seen} ->
              if MapSet.member?(acc_seen, tid) do
                {acc_rev, acc_seen}
              else
                {[tid | acc_rev], MapSet.put(acc_seen, tid)}
              end
            end)

          cond do
            MapSet.size(next_seen) > @history_max_threads ->
              :fallback_full

            is_binary(next_page_token) and next_page_token != "" ->
              fetch_gmail_history(
                request,
                start_history_id,
                next_page_token,
                pages_left - 1,
                next_rev,
                next_seen,
                first_hid
              )

            true ->
              {:ok, Enum.reverse(next_rev), first_hid}
          end
        end

      {:error, {:member_provider_http, 404}} ->
        :fallback_full

      {:error, :not_found} ->
        :fallback_full

      {:error, reason} ->
        if RecommendationMemberRead.transient?(reason) or
             reason in [
               {:member_provider_http, 401},
               {:member_provider_http, 403},
               {:http, 401},
               {:http, 403}
             ] do
          {:error, reason}
        else
          :fallback_full
        end

      _other ->
        :fallback_full
    end
  end

  defp extract_history_thread_ids(entries) do
    Enum.flat_map(entries, fn entry ->
      ~w(messagesAdded messagesDeleted labelsAdded labelsRemoved)
      |> Enum.flat_map(fn key ->
        entry
        |> Map.get(key, [])
        |> List.wrap()
        |> Enum.flat_map(fn
          %{"message" => %{"threadId" => tid}} -> if valid_id?(tid), do: [tid], else: []
          %{"threadId" => tid} -> if valid_id?(tid), do: [tid], else: []
          _ -> []
        end)
      end)
    end)
  end

  defp classify_incremental_thread(
         %{"id" => thread_id, "messages" => [_ | _] = messages} = thread,
         expected_id,
         email,
         terms,
         cutoff_ms,
         sent_cutoff_ms
       )
       when thread_id == expected_id do
    latest = latest_non_draft_message(messages)

    if stale_incremental_message?(latest, cutoff_ms) do
      :removed
    else
      case awaiting(thread, email) do
        {:ok, item} ->
          {:ok, item}

        :missing ->
          :missing

        :closed ->
          labels = if is_map(latest), do: latest["labelIds"], else: nil

          cond do
            terms != [] and is_list(labels) and valid_id?(latest["id"]) and
              "INBOX" in labels and "CATEGORY_PROMOTIONS" in labels and
                Enum.all?(~w(SENT SPAM TRASH), &(&1 not in labels)) ->
              with {:ok, item} <- mail_item(latest, thread_id, email, "inbox"),
                   true <- matches_any_term?(item, terms) do
                {:ok, Map.put(item, "memberRelation", "mentions_your_work")}
              else
                _ -> :removed
              end

            is_list(labels) and valid_id?(latest["id"]) and
              "SPAM" in labels and "SENT" not in labels ->
              case mail_item(latest, thread_id, email, "spam") do
                {:ok, item} -> {:ok, Map.put(item, "memberRelation", "in_your_junk_folder")}
                _ -> :removed
              end

            true ->
              case incremental_sent_reply_item(
                     thread,
                     thread_id,
                     email,
                     cutoff_ms,
                     sent_cutoff_ms
                   ) do
                {:ok, item} -> {:ok, item}
                :skip -> :removed
              end
          end
      end
    end
  end

  defp classify_incremental_thread(
         _thread,
         _expected_id,
         _email,
         _terms,
         _cutoff_ms,
         _sent_cutoff_ms
       ),
       do: :missing

  defp stale_incremental_message?(%{"internalDate" => raw}, cutoff_ms) do
    case strict_internal_ms(raw) do
      {:ok, ms} -> ms < cutoff_ms
      :error -> false
    end
  end

  defp stale_incremental_message?(_latest, _cutoff_ms), do: false

  defp incremental_sent_reply_item(
         %{"id" => tid, "messages" => [_ | _] = messages} = thread,
         expected_id,
         email,
         cutoff_ms,
         sent_cutoff_ms
       )
       when tid == expected_id do
    with false <- Map.has_key?(thread, "nextPageToken"),
         true <- Enum.all?(messages, &valid_thread_message?(&1, expected_id)),
         non_draft = Enum.reject(messages, &("DRAFT" in &1["labelIds"])),
         [_ | _] <- non_draft,
         {:ok, stamped} <- stamp_internal_ms(non_draft) do
      max_ms = stamped |> Enum.map(&elem(&1, 1)) |> Enum.max()
      newest = for {m, ms} <- stamped, ms == max_ms, do: m

      earlier_sent? =
        Enum.any?(stamped, fn {m, ms} ->
          labels = m["labelIds"]

          ms < max_ms and ms >= sent_cutoff_ms and "SENT" in labels and "TRASH" not in labels and
            "SPAM" not in labels
        end)

      latest_eligible? =
        Enum.all?(newest, fn m ->
          labels = m["labelIds"]
          "UNREAD" in labels and Enum.all?(@sent_reply_excluded_labels, &(&1 not in labels))
        end)

      latest = List.last(newest)

      with true <- max_ms >= cutoff_ms,
           true <- earlier_sent?,
           true <- latest_eligible?,
           {:ok, item} <- mail_item(latest, tid, email, "all", fallback_subject?: true) do
        {:ok,
         item
         |> Map.put("memberRelation", "replied_in_your_thread")
         |> Map.put("memberLane", "gmail_sent_replies")}
      else
        _ -> :skip
      end
    else
      _ -> :skip
    end
  end

  defp incremental_sent_reply_item(_thread, _expected_id, _email, _cutoff_ms, _sent_cutoff_ms),
    do: :skip

  defp valid_history_id(value) when is_binary(value) do
    if Regex.match?(~r/\A\d+\z/, value), do: value, else: nil
  end

  defp valid_history_id(_value), do: nil

  defp max_history_id(nil, b), do: b
  defp max_history_id(a, nil), do: a

  defp max_history_id(a, b) when is_binary(a) and is_binary(b) do
    if String.to_integer(b) >= String.to_integer(a), do: b, else: a
  end

  # Recent inbox mail delivered to the member's mailbox (including shared
  # aliases and groups), read or not. Provider importance and social
  # categories do not decide whether a matter needs the member. As before,
  # the thread's latest message is not one the member sent. One item per thread.
  # Important mail and primary-tab mail keep their own read windows and precede
  # ordinary non-promotion mail (such as Updates digests and security notices)
  # within a bounded thread cap and the byte budget.
  # When portrait entity terms are provided (`opts[:targets]["terms"]`), one
  # bounded query rescues matching promotions-tab newsletters/digests that
  # specifically name the member's own products or projects.
  # The most recent spam follows it, marked as junk.
  defp read_gmail_full(request, %DateTime{} = now, opts, prefetched_profile) do
    terms = target_terms(opts)

    thread_urls = [
      threads_url("is:important " <> @awaiting, @window),
      threads_url(@primary, @window),
      threads_url(@awaiting, @recent_window),
      threads_url(@spam, @junk)
    ]

    thread_urls =
      if terms == [],
        do: thread_urls,
        else: thread_urls ++ [threads_url(promotions_query(terms), @promo_window)]

    profile =
      if is_nil(prefetched_profile),
        do: request.("GET", @gmail <> "/profile", []),
        else: prefetched_profile

    with {:ok, %{"emailAddress" => email} = profile_data}
         when is_binary(email) and email != "" <- profile,
         [important, primary, recent, spam | promo_rest] =
           RecommendationMemberRead.map(
             thread_urls,
             &request.("GET", &1, []),
             length(thread_urls)
           ),
         promo = List.first(promo_rest),
         {:ok, important} when is_map(important) <- important,
         {:ok, recent} when is_map(recent) <- recent do
      primary_threads =
        case primary do
          {:ok, %{"threads" => threads}} when is_list(threads) -> threads
          _ -> []
        end

      unique_threads =
        (List.wrap(important["threads"]) ++ primary_threads ++ List.wrap(recent["threads"]))
        |> Enum.filter(&(is_map(&1) and valid_id?(&1["id"])))
        |> Enum.uniq_by(& &1["id"])

      window_truncated? =
        length(unique_threads) > @max_inbox_threads or
          (is_binary(recent["nextPageToken"]) and recent["nextPageToken"] != "")

      inbox_thread_ids = unique_threads |> Enum.take(@max_inbox_threads) |> Enum.map(& &1["id"])

      sent_reply_list_urls = [
        messages_url(@sent_reply_unread_query, @sent_reply_unread_window),
        messages_url(@sent_query, @sent_reply_sent_window)
      ]

      sent_list_tasks =
        Enum.map(sent_reply_list_urls, fn url ->
          start_optional(fn -> request.("GET", url, retry: false) end)
        end)

      primary =
        try do
          raw_threads =
            RecommendationMemberRead.map(
              inbox_thread_ids,
              &{&1,
               bind_thread_response(
                 &1,
                 request.("GET", @gmail <> "/threads/" <> &1 <> "?format=full", [])
               )},
              @thread_concurrency
            )

          transient_error =
            Enum.find_value(raw_threads, fn
              {_id, {:error, reason}} ->
                if RecommendationMemberRead.transient?(reason), do: reason

              _ ->
                nil
            end)

          {cache_inbox, failed_inbox_ids, inbox_stressed?} =
            index_thread_results(raw_threads, %{}, MapSet.new(), false)

          results =
            Enum.map(raw_threads, fn
              {_id, {:ok, thread}} when is_map(thread) -> awaiting(thread, email)
              {_id, {:error, {:member_provider_http, 401}}} -> :unauthorized
              _unreadable -> :missing
            end)

          readable = for {:ok, item} <- results, do: item
          missing = Enum.count(results, &(&1 in [:missing, :unauthorized]))

          {promoted, cache_after_promo, failed_after_promo, stressed_after_promo} =
            promotion_items(
              promo,
              request,
              readable,
              email,
              terms,
              cache_inbox,
              failed_inbox_ids,
              inbox_stressed?
            )

          # Keep readable mail, but never report an unreadable mailbox as caught up.
          if readable != [] or promoted != [] or missing == 0 do
            {spam_list, cache_primary, failed_primary_ids, primary_stressed?} =
              spam_items(
                spam,
                request,
                readable ++ promoted,
                email,
                cache_after_promo,
                failed_after_promo,
                stressed_after_promo
              )

            {:ok, readable, promoted, spam_list, cache_primary, failed_primary_ids,
             primary_stressed?, missing, transient_error}
          else
            cond do
              Enum.any?(results, &(&1 == :unauthorized)) ->
                {:error, {:member_provider_http, 401}}

              not is_nil(transient_error) ->
                {:error, transient_error}

              true ->
                {:error, :member_source_context_unavailable}
            end
          end
        catch
          kind, reason ->
            Enum.each(sent_list_tasks, &stop_optional/1)
            :erlang.raise(kind, reason, __STACKTRACE__)
        end

      case primary do
        {:ok, readable, promoted, spam_list, cache_primary, failed_primary_ids, primary_stressed?,
         missing, transient_error} ->
          [unread_list, sent_list] = Enum.map(sent_list_tasks, &await_optional/1)

          fetched_primary =
            for {id, {:ok, %{"id" => id} = thread}} <- cache_primary, into: %{}, do: {id, thread}

          {sent_replies, sent_replies_complete?} =
            sent_reply_items(
              unread_list,
              sent_list,
              request,
              readable,
              fetched_primary,
              failed_primary_ids,
              primary_stressed?,
              email,
              now
            )

          sent_tids = MapSet.new(sent_replies, & &1["threadId"])
          kept_promoted = Enum.reject(promoted, &MapSet.member?(sent_tids, &1["threadId"]))
          kept_spam = Enum.reject(spam_list, &MapSet.member?(sent_tids, &1["threadId"]))

          data = %{
            "messages" => readable ++ sent_replies ++ kept_promoted ++ kept_spam,
            "memberRelation" => "awaiting_your_reply"
          }

          data = if window_truncated?, do: Map.put(data, :source_truncated, true), else: data

          data =
            if sent_replies_complete?,
              do: Map.put(data, :source_lanes, ["gmail_sent_replies"]),
              else: data

          data =
            if missing == 0,
              do: data,
              else:
                Map.put(data, :source_warnings, [
                  transient_error || :member_source_context_unavailable
                ])

          data =
            case {missing == 0 and is_nil(transient_error),
                  valid_history_id(profile_data["historyId"])} do
              {true, history_id} when is_binary(history_id) ->
                Map.put(data, :source_sync_cursor, %{
                  "gmailHistoryId" => history_id,
                  "mailbox" => email,
                  "fullSyncAt" => DateTime.to_unix(now, :millisecond)
                })

              _ ->
                data
            end

          {:ok, data, %{"provider_mailbox" => email}}

        {:error, _} = error ->
          Enum.each(sent_list_tasks, &stop_optional/1)
          error
      end
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_provider_response}
    end
  end

  def read(toolkit, request, now, opts \\ [])

  def read("gmail", request, %DateTime{} = now, opts) do
    case incremental_cursor(opts, now) do
      {:ok, cursor} ->
        read_gmail_incremental(request, now, opts, cursor)

      :full ->
        read_gmail_full(request, now, opts, nil)
    end
  end

  def read("googlecalendar", request, now, _opts) do
    [calendar, events] =
      RecommendationMemberRead.map(
        [
          @calendar,
          @calendar <>
            "/events?" <>
            URI.encode_query(%{
              "maxResults" => 40,
              "singleEvents" => true,
              "orderBy" => "startTime",
              "showDeleted" => false,
              "timeMin" => DateTime.to_iso8601(now),
              "timeMax" => now |> DateTime.add(@week) |> DateTime.to_iso8601()
            })
        ],
        &request.("GET", &1, []),
        2
      )

    with {:ok, %{"id" => calendar}} when is_binary(calendar) and calendar != "" <- calendar,
         {:ok, %{"items" => items}} when is_list(items) <- events do
      selected =
        items
        |> Enum.filter(&eligible_google_event?/1)
        |> Enum.uniq_by(& &1["id"])
        |> Enum.take(40)
        |> Enum.map(fn item ->
          {attendee_count, others, structured_attendees} = calendar_other_attendees(item)
          summary = others |> Enum.join(", ") |> String.slice(0, 240)
          clean_desc = SalixMeet.CalendarPreparation.strip_legacy_block(item["description"])
          {meeting_platform, meeting_url} = google_calendar_meeting_link(item, clean_desc)
          organizer_self = get_in(item, ["organizer", "self"]) == true
          all_day? = google_all_day_event?(item)
          birthday_props = sanitize_birthday_properties(item)

          item
          |> Map.put("description", clean_desc)
          |> Map.put("attendeeCount", attendee_count)
          |> Map.put("organizerSelf", organizer_self)
          |> then(
            &if(all_day?,
              do: Map.put(&1, "allDay", true),
              else: Map.delete(&1, "allDay")
            )
          )
          |> then(
            &if(item["eventType"] in ~w(birthday outOfOffice),
              do: Map.put(&1, "eventType", item["eventType"]),
              else: Map.delete(&1, "eventType")
            )
          )
          |> then(
            &if(map_size(birthday_props) > 0,
              do: Map.put(&1, "birthdayProperties", birthday_props),
              else: Map.delete(&1, "birthdayProperties")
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
          |> CommaWeb.RecommendationSourceContext.attach(~w(status description location))
          |> Map.take(
            ~w(id summary htmlLink start end allDay eventType birthdayProperties attendeeCount attendeesSummary attendees meetingUrl meetingPlatform organizerSelf context)
          )
          |> RecommendationSourceQuote.put(
            title: item["summary"],
            body: {:html, clean_desc}
          )
        end)

      {:ok, %{"items" => selected, "memberRelation" => "your_upcoming_events"},
       %{"provider_calendar_id" => calendar}}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_provider_response}
    end
  end

  # Owned files and comment mentions are independent: either one keeps the
  # source readable, with a partial-source warning for the other.
  def read("googledrive", request, now, _opts) do
    since = now |> DateTime.add(-@week) |> DateTime.to_iso8601()

    [about, owned, recent] =
      RecommendationMemberRead.map(
        [
          @drive <> "/about?fields=user",
          @drive <>
            "/files?" <>
            URI.encode_query(%{
              "q" => "trashed = false and 'me' in owners and modifiedTime > '#{since}'",
              "pageSize" => 40,
              "orderBy" => "modifiedTime desc",
              "fields" =>
                "files(id,name,webViewLink,modifiedTime,owners(permissionId),trashed,description)"
            }),
          @drive <>
            "/files?" <>
            URI.encode_query(%{
              "q" => "trashed = false and modifiedTime > '#{since}'",
              "pageSize" => 5,
              "orderBy" => "modifiedTime desc",
              "fields" => "files(id,name,webViewLink,modifiedTime)"
            })
        ],
        &request.("GET", &1, []),
        3
      )

    {owned, owned_failures} = drive_files(owned)
    {recent, recent_failures} = drive_files(recent)

    with {:ok, %{"user" => %{"permissionId" => user} = me}} when is_binary(user) and user != "" <-
           about,
         false <- owned_failures != [] and recent_failures != [] do
      {mentions, comment_failures} = drive_mentions(request, recent, me["emailAddress"], since)

      selected =
        owned
        |> Enum.filter(fn file ->
          is_map(file) and file["trashed"] != true and is_binary(file["webViewLink"]) and
            is_list(file["owners"]) and
            Enum.any?(file["owners"], &(is_map(&1) and &1["permissionId"] == user))
        end)
        |> Enum.uniq_by(& &1["id"])
        |> Enum.take(40)
        |> Enum.map(fn item ->
          item
          |> CommaWeb.RecommendationSourceContext.attach(~w(description))
          |> Map.take(~w(id name webViewLink modifiedTime context))
          |> Map.put("memberRelation", "your_recently_changed_file")
          |> RecommendationSourceQuote.put(
            title: item["name"],
            body: {:plain, item["description"]}
          )
        end)

      {:ok,
       RecommendationMemberRead.warn(
         %{
           "files" => Enum.uniq_by(mentions ++ selected, & &1["id"]),
           "memberRelation" => "your_files_or_mentions"
         },
         owned_failures ++ recent_failures ++ comment_failures
       ), %{"provider_user_id" => user}}
    else
      true -> {:error, hd(owned_failures)}
      {:error, _} = error -> error
      _ -> {:error, :invalid_provider_response}
    end
  end

  defp eligible_google_event?(event) when is_map(event) do
    attendees = Map.get(event, "attendees", [])

    event["status"] in ~w(confirmed tentative) and
      is_binary(event["htmlLink"]) and
      is_list(attendees) and
      not Enum.any?(
        attendees,
        &(is_map(&1) and &1["self"] == true and &1["responseStatus"] == "declined")
      ) and
      eligible_google_event_type_and_owner?(event, attendees)
  end

  defp eligible_google_event?(_event), do: false

  defp eligible_google_event_type_and_owner?(%{"eventType" => "birthday"} = event, _attendees) do
    props = if is_map(event["birthdayProperties"]), do: event["birthdayProperties"], else: %{}
    has_contact? = is_binary(props["contact"]) and String.trim(props["contact"]) != ""
    owner? = get_in(event, ["organizer", "self"]) == true

    cond do
      has_contact? ->
        false

      props["type"] == "self" ->
        true

      props["type"] in ~w(anniversary custom birthday other) ->
        owner? or is_nil(event["organizer"])

      map_size(props) == 0 ->
        owner?

      true ->
        false
    end
  end

  defp eligible_google_event_type_and_owner?(event, attendees) do
    event["eventType"] in [nil, "default", "outOfOffice"] and
      (get_in(event, ["organizer", "self"]) == true or
         Enum.any?(attendees, &(is_map(&1) and &1["self"] == true)))
  end

  defp google_all_day_event?(%{"start" => %{"date" => date} = start}) when is_binary(date) do
    String.trim(date) != "" and is_nil(start["dateTime"])
  end

  defp google_all_day_event?(_item), do: false

  defp sanitize_birthday_properties(%{
         "eventType" => "birthday",
         "birthdayProperties" => %{} = props
       }) do
    props
    |> Map.take(~w(type customTypeName))
    |> Enum.filter(fn {_k, v} -> is_binary(v) and String.trim(v) != "" end)
    |> Map.new(fn {k, v} -> {k, String.slice(String.trim(v), 0, 80)} end)
  end

  defp sanitize_birthday_properties(_item), do: %{}

  # A promotions rescue query that fails leaves promotions out; inbox decides readability.
  defp promotion_items(
         {:ok, %{"threads" => threads}},
         request,
         inbox,
         email,
         terms,
         fetched,
         failed_ids,
         stressed?
       )
       when is_list(threads) and terms != [] do
    seen = MapSet.new(inbox, & &1["threadId"])

    ids =
      threads
      |> Enum.filter(&(is_map(&1) and valid_id?(&1["id"]) and not MapSet.member?(seen, &1["id"])))
      |> Enum.uniq_by(& &1["id"])
      |> Enum.take(@promo_window)
      |> Enum.map(& &1["id"])

    {responses, next_fetched, next_failed, next_stressed?} =
      fetch_cached_threads(ids, request, 5, fetched, failed_ids, stressed?)

    items =
      Enum.flat_map(responses, fn
        {:ok, %{"id" => thread, "messages" => [_ | _] = messages}} when is_binary(thread) ->
          latest = latest_non_draft_message(messages)
          labels = if is_map(latest), do: latest["labelIds"], else: nil

          with true <- is_list(labels) and valid_id?(latest["id"]),
               true <-
                 "INBOX" in labels and "CATEGORY_PROMOTIONS" in labels and
                   Enum.all?(~w(SENT SPAM TRASH), &(&1 not in labels)),
               {:ok, item} <- mail_item(latest, thread, email, "inbox"),
               true <- matches_any_term?(item, terms) do
            [Map.put(item, "memberRelation", "mentions_your_work")]
          else
            _ -> []
          end

        _unreadable ->
          []
      end)

    {items, next_fetched, next_failed, next_stressed?}
  end

  defp promotion_items(_promo, _request, _inbox, _email, _terms, fetched, failed_ids, stressed?),
    do: {[], fetched, failed_ids, stressed?}

  @promotions_query_max_encoded_bytes 900

  defp target_terms(opts) do
    targets = Keyword.get(opts, :targets, %{}) || %{}
    work_terms = sanitize_target_terms(Map.get(targets, "work_terms"))
    interest_terms = sanitize_target_terms(Map.get(targets, "interest_terms"))
    all_terms = sanitize_target_terms(Map.get(targets, "terms"))

    ordered =
      (interleave_terms(work_terms, interest_terms) ++ all_terms)
      |> Enum.uniq_by(&String.downcase/1)

    fit_promotions_query_budget(ordered)
  end

  defp sanitize_target_terms(raw) do
    raw
    |> List.wrap()
    |> Enum.filter(&is_binary/1)
    |> Enum.map(&(&1 |> String.replace(~r/["():\r\n]/u, " ") |> String.trim()))
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq_by(&String.downcase/1)
  end

  defp interleave_terms([], right), do: right
  defp interleave_terms(left, []), do: left
  defp interleave_terms([l | ls], [r | rs]), do: [l, r | interleave_terms(ls, rs)]

  defp fit_promotions_query_budget(terms) do
    terms
    |> Enum.reduce([], fn term, acc ->
      candidate = acc ++ [term]

      if byte_size(URI.encode_www_form(promotions_query(candidate))) <=
           @promotions_query_max_encoded_bytes do
        candidate
      else
        acc
      end
    end)
  end

  defp promotions_query(terms) do
    clause = Enum.map_join(terms, " OR ", &~s("#{&1}"))
    @promotions <> " (" <> clause <> ")"
  end

  defp matches_any_term?(item, terms) do
    haystack =
      [item["subject"], get_in(item, ["context", "text"]), get_in(item, ["quote", "body"])]
      |> Enum.filter(&is_binary/1)
      |> Enum.join("\n")
      |> String.downcase()

    Enum.any?(terms, &String.contains?(haystack, String.downcase(&1)))
  end

  # A spam read that fails only leaves spam out; the inbox decides readability.
  defp spam_items(
         {:ok, %{"threads" => threads}},
         request,
         inbox,
         email,
         fetched,
         failed_ids,
         stressed?
       )
       when is_list(threads) do
    seen = MapSet.new(inbox, & &1["threadId"])

    ids =
      threads
      |> Enum.filter(&(is_map(&1) and valid_id?(&1["id"]) and not MapSet.member?(seen, &1["id"])))
      |> Enum.uniq_by(& &1["id"])
      |> Enum.map(& &1["id"])

    {responses, next_fetched, next_failed, next_stressed?} =
      fetch_cached_threads(ids, request, 8, fetched, failed_ids, stressed?)

    items =
      Enum.flat_map(responses, fn
        {:ok, %{"id" => thread, "messages" => [_ | _] = messages}} when is_binary(thread) ->
          latest = latest_non_draft_message(messages)
          labels = if is_map(latest), do: latest["labelIds"], else: nil

          with true <- is_list(labels) and valid_id?(latest["id"]),
               true <- "SPAM" in labels and "SENT" not in labels,
               {:ok, item} <- mail_item(latest, thread, email, "spam") do
            [Map.put(item, "memberRelation", "in_your_junk_folder")]
          else
            _ -> []
          end

        _unreadable ->
          []
      end)

    {items, next_fetched, next_failed, next_stressed?}
  end

  defp spam_items(_spam, _request, _inbox, _email, fetched, failed_ids, stressed?),
    do: {[], fetched, failed_ids, stressed?}

  defp fetch_cached_threads(ids, request, concurrency, thread_cache, failed_ids, stressed?) do
    missing_ids = Enum.reject(ids, &Map.has_key?(thread_cache, &1))

    newly_raw =
      if missing_ids == [] do
        []
      else
        RecommendationMemberRead.map(
          missing_ids,
          &{&1,
           bind_thread_response(
             &1,
             request.("GET", @gmail <> "/threads/" <> &1 <> "?format=full", [])
           )},
          concurrency
        )
      end

    {next_cache, next_failed, next_stressed?} =
      index_thread_results(newly_raw, thread_cache, failed_ids, stressed?)

    responses = Enum.map(ids, &Map.fetch!(next_cache, &1))
    {responses, next_cache, next_failed, next_stressed?}
  end

  defp bind_thread_response(id, {:ok, %{"id" => id} = thread}), do: {:ok, thread}
  defp bind_thread_response(_id, {:ok, _mismatched}), do: {:error, :thread_id_mismatch}
  defp bind_thread_response(_id, other), do: other

  defp index_thread_results(raw, thread_cache, failed_ids, stressed?) do
    Enum.reduce(raw, {thread_cache, failed_ids, stressed?}, fn {id, res}, {cache, fail, s} ->
      next_cache = Map.put(cache, id, res)

      case res do
        {:ok, %{"id" => ^id}} ->
          {next_cache, fail, s}

        {:error, reason} ->
          {next_cache, MapSet.put(fail, id), s or halt_reason?(reason)}

        _other ->
          {next_cache, MapSet.put(fail, id), s}
      end
    end)
  end

  defp halt_reason?({kind, 401}) when kind in [:http, :member_provider_http], do: true
  defp halt_reason?(:optional_task_exited), do: true
  defp halt_reason?(reason), do: RecommendationMemberRead.transient?(reason)

  # Runs `fun` behind a bidirectional watcher: unlinked from `parent` so an
  # abnormal worker exit degrades to `{:error, :optional_task_exited}` without
  # terminating `parent`, while `parent` death or explicit `stop_optional/1`
  # immediately kills `worker` (and any linked in-flight request inside it).
  # Forwarding `{ref_tag, result}` through `watcher` preserves pairwise signal
  # ordering before `watcher`'s `:DOWN`.
  defp start_optional(fun) do
    parent = SystemsRuntime.Proc.self()
    ref_tag = SystemsRuntime.Proc.make_ref()
    callers = [parent | Process.get(:"$callers", [])]

    {watcher_pid, watcher_ref} =
      SystemsRuntime.Proc.spawn_monitor(fn ->
        SystemsRuntime.Proc.trap_exit(true)
        watcher = SystemsRuntime.Proc.self()
        parent_ref = SystemsRuntime.Proc.monitor(parent)

        worker_pid =
          SystemsRuntime.Proc.spawn_link(fn ->
            Process.put(:"$callers", callers)
            result = fun.()
            SystemsRuntime.Proc.send(watcher, {ref_tag, result})
          end)

        SystemsRuntime.Proc.receive do
          {^ref_tag, result} ->
            SystemsRuntime.Proc.demonitor(parent_ref, [:flush])
            SystemsRuntime.Proc.send(parent, {ref_tag, result})

          {:EXIT, ^worker_pid, _reason} ->
            SystemsRuntime.Proc.demonitor(parent_ref, [:flush])

          {:DOWN, ^parent_ref, :process, ^parent, _reason} ->
            SystemsRuntime.Proc.exit(worker_pid, :kill)

            SystemsRuntime.Proc.receive do
              {:EXIT, ^worker_pid, _reason} -> :ok
            end

          {:stop_optional, ^ref_tag} ->
            SystemsRuntime.Proc.demonitor(parent_ref, [:flush])
            SystemsRuntime.Proc.exit(worker_pid, :kill)

            SystemsRuntime.Proc.receive do
              {:EXIT, ^worker_pid, _reason} -> :ok
            end
        end
      end)

    {watcher_pid, watcher_ref, ref_tag}
  end

  defp await_optional({watcher_pid, watcher_ref, ref_tag}) do
    SystemsRuntime.Proc.receive do
      {^ref_tag, result} ->
        SystemsRuntime.Proc.demonitor(watcher_ref, [:flush])
        result

      {:DOWN, ^watcher_ref, :process, ^watcher_pid, :normal} ->
        {:error, :optional_task_exited}

      {:DOWN, ^watcher_ref, :process, ^watcher_pid, _reason} ->
        flush_optional_reply(ref_tag)
        {:error, :optional_task_exited}
    end
  end

  defp stop_optional({watcher_pid, watcher_ref, ref_tag}) do
    SystemsRuntime.Proc.send(watcher_pid, {:stop_optional, ref_tag})

    SystemsRuntime.Proc.receive do
      {:DOWN, ^watcher_ref, :process, ^watcher_pid, _reason} -> :ok
    end

    flush_optional_reply(ref_tag)
  end

  defp flush_optional_reply(ref_tag) do
    SystemsRuntime.Proc.receive do
      {^ref_tag, _result} -> :ok
    after
      0 -> :ok
    end
  end

  defp threads_url(query, limit),
    do: @gmail <> "/threads?" <> URI.encode_query(%{"q" => query, "maxResults" => limit})

  defp messages_url(query, limit),
    do: @gmail <> "/messages?" <> URI.encode_query(%{"q" => query, "maxResults" => limit})

  # Rescues unread non-inbox replies (e.g. Skip the Inbox filters) on threads
  # the member sent into within the last 30 days by intersecting two bounded
  # message-level lists, reusing already-fetched inbox threads, and validating
  # each full thread strictly. Optional failures leave inbox untouched and
  # withhold the lane marker so `lane_baselines` only stamps after a clean read.
  defp sent_reply_items(
         unread_list,
         sent_list,
         request,
         readable,
         fetched_threads,
         failed_inbox_ids,
         inbox_stressed?,
         email,
         now
       ) do
    with {:ok, unread_tids, unread_by_thread} <- parse_message_list(unread_list),
         {:ok, sent_tids, sent_by_thread} <- parse_message_list(sent_list) do
      sent_set = MapSet.new(sent_tids)
      seen_readable = MapSet.new(readable, & &1["threadId"])

      intersected_ids =
        Enum.filter(
          unread_tids,
          &(MapSet.member?(sent_set, &1) and not MapSet.member?(seen_readable, &1))
        )

      already_failed? = Enum.any?(intersected_ids, &MapSet.member?(failed_inbox_ids, &1))

      reusable_ids =
        Enum.filter(
          intersected_ids,
          &(Map.has_key?(fetched_threads, &1) and not MapSet.member?(failed_inbox_ids, &1))
        )

      to_fetch =
        intersected_ids
        |> Enum.reject(
          &(Map.has_key?(fetched_threads, &1) or MapSet.member?(failed_inbox_ids, &1))
        )
        |> Enum.take(@sent_reply_limit)

      candidate_set = MapSet.new(reusable_ids ++ to_fetch)
      candidate_ids = Enum.filter(intersected_ids, &MapSet.member?(candidate_set, &1))

      {fetched_extra, fetch_ok?} =
        cond do
          to_fetch == [] -> {%{}, true}
          inbox_stressed? -> {%{}, false}
          true -> fetch_sent_reply_threads(request, to_fetch)
        end

      threads_by_id = Map.merge(fetched_threads, fetched_extra)
      cutoff_ms = DateTime.to_unix(now, :millisecond) - @week * 1_000

      {items_rev, valid_ids?} =
        Enum.reduce(candidate_ids, {[], true}, fn id, {acc, ok?} ->
          case Map.get(threads_by_id, id) do
            %{"id" => ^id} = thread ->
              unread_mids = Map.get(unread_by_thread, id, MapSet.new())
              sent_mids = Map.get(sent_by_thread, id, MapSet.new())

              case sent_reply_item(thread, id, email, cutoff_ms, unread_mids, sent_mids) do
                {:ok, item} -> {[item | acc], ok?}
                :skip -> {acc, ok?}
              end

            %{} ->
              {acc, false}

            nil ->
              {acc, ok?}
          end
        end)

      {Enum.reverse(items_rev), not already_failed? and fetch_ok? and valid_ids?}
    else
      :error -> {[], false}
    end
  end

  defp parse_message_list({:ok, %{} = body}) do
    next_token_result = Map.fetch(body, "nextPageToken")

    valid_next? =
      case next_token_result do
        :error -> true
        {:ok, token} when is_binary(token) -> true
        {:ok, _other} -> false
      end

    has_next? = match?({:ok, token} when is_binary(token) and token != "", next_token_result)

    cond do
      Map.has_key?(body, "messages") and not is_list(body["messages"]) ->
        :error

      not valid_next? ->
        :error

      true ->
        messages = Map.get(body, "messages", [])

        cond do
          messages == [] and has_next? ->
            :error

          Enum.all?(messages, &(is_map(&1) and valid_id?(&1["id"]) and valid_id?(&1["threadId"]))) ->
            ordered_tids = messages |> Enum.map(& &1["threadId"]) |> Enum.uniq()

            ids_by_thread =
              Enum.reduce(messages, %{}, fn %{"id" => mid, "threadId" => tid}, acc ->
                Map.update(acc, tid, MapSet.new([mid]), &MapSet.put(&1, mid))
              end)

            {:ok, ordered_tids, ids_by_thread}

          true ->
            :error
        end
    end
  end

  defp parse_message_list(_response), do: :error

  defp fetch_sent_reply_threads(request, ids) do
    ids
    |> Enum.chunk_every(@sent_reply_chunk_size)
    |> Enum.reduce_while({%{}, true}, fn chunk, {acc, ok?} ->
      results =
        chunk
        |> Enum.map(fn id ->
          {id,
           start_optional(fn ->
             request.("GET", @gmail <> "/threads/" <> id <> "?format=full", retry: false)
           end)}
        end)
        |> Enum.map(fn {id, handle} -> {id, await_optional(handle)} end)

      next_acc =
        Enum.reduce(results, acc, fn
          {id, {:ok, %{} = thread}}, map -> Map.put(map, id, thread)
          _other, map -> map
        end)

      any_error? = Enum.any?(results, &(not match?({_, {:ok, %{}}}, &1)))

      halt? =
        Enum.any?(results, fn
          {_, {:error, reason}} -> halt_reason?(reason)
          _ -> false
        end)

      if halt? do
        {:halt, {next_acc, false}}
      else
        {:cont, {next_acc, ok? and not any_error?}}
      end
    end)
  end

  defp sent_reply_item(
         %{"id" => tid, "messages" => [_ | _] = messages} = thread,
         expected_id,
         email,
         cutoff_ms,
         unread_mids,
         sent_mids
       )
       when tid == expected_id do
    with false <- Map.has_key?(thread, "nextPageToken"),
         true <- Enum.all?(messages, &valid_thread_message?(&1, expected_id)),
         non_draft = Enum.reject(messages, &("DRAFT" in &1["labelIds"])),
         [_ | _] <- non_draft,
         {:ok, stamped} <- stamp_internal_ms(non_draft) do
      max_ms = stamped |> Enum.map(&elem(&1, 1)) |> Enum.max()
      newest = for {m, ms} <- stamped, ms == max_ms, do: m

      earlier_sent? =
        Enum.any?(stamped, fn {m, ms} ->
          labels = m["labelIds"]

          ms < max_ms and MapSet.member?(sent_mids, m["id"]) and "SENT" in labels and
            "TRASH" not in labels and "SPAM" not in labels
        end)

      latest_eligible? =
        Enum.all?(newest, fn m ->
          labels = m["labelIds"]
          "UNREAD" in labels and Enum.all?(@sent_reply_excluded_labels, &(&1 not in labels))
        end)

      latest = List.last(newest)

      with true <- max_ms >= cutoff_ms,
           true <- earlier_sent?,
           true <- latest_eligible?,
           true <- MapSet.member?(unread_mids, latest["id"]),
           {:ok, item} <- mail_item(latest, tid, email, "all", fallback_subject?: true) do
        {:ok,
         item
         |> Map.put("memberRelation", "replied_in_your_thread")
         |> Map.put("memberLane", "gmail_sent_replies")}
      else
        _ -> :skip
      end
    else
      _ -> :skip
    end
  end

  defp sent_reply_item(_thread, _expected_id, _email, _cutoff_ms, _unread_mids, _sent_mids),
    do: :skip

  defp valid_thread_message?(%{"id" => id, "labelIds" => labels} = msg, expected_tid) do
    mtid = msg["threadId"]
    snippet = msg["snippet"]

    valid_id?(id) and is_list(labels) and Enum.all?(labels, &is_binary/1) and
      (is_nil(mtid) or mtid == expected_tid) and
      (is_nil(snippet) or is_binary(snippet)) and
      valid_mail_payload?(msg)
  end

  defp valid_thread_message?(_msg, _expected_tid), do: false

  defp valid_mail_payload?(%{"payload" => nil}), do: true

  defp valid_mail_payload?(%{"payload" => %{} = payload}),
    do: match?({:ok, _count}, valid_mime_part(payload, 0, 0))

  defp valid_mail_payload?(msg) when is_map(msg), do: not Map.has_key?(msg, "payload")

  defp valid_mime_part(_part, depth, _count) when depth > @max_mime_depth, do: :error

  defp valid_mime_part(%{} = part, depth, count) do
    next_count = count + 1
    headers = Map.get(part, "headers")
    body = Map.get(part, "body")
    children = Map.get(part, "parts")

    cond do
      next_count > @max_mime_parts ->
        :error

      not valid_headers?(headers) ->
        :error

      not (is_nil(body) or is_map(body)) ->
        :error

      not (is_nil(part["mimeType"]) or is_binary(part["mimeType"])) ->
        :error

      not (is_nil(part["filename"]) or is_binary(part["filename"])) ->
        :error

      is_nil(children) ->
        {:ok, next_count}

      is_list(children) and length(children) <= @max_mime_children ->
        Enum.reduce_while(children, {:ok, next_count}, fn child, {:ok, acc} ->
          case valid_mime_part(child, depth + 1, acc) do
            {:ok, updated} -> {:cont, {:ok, updated}}
            :error -> {:halt, :error}
          end
        end)

      true ->
        :error
    end
  end

  defp valid_mime_part(_part, _depth, _count), do: :error

  defp valid_headers?(nil), do: true

  defp valid_headers?(headers) when is_list(headers) do
    Enum.all?(headers, fn
      %{} = h ->
        (is_nil(h["name"]) or is_binary(h["name"])) and
          (is_nil(h["value"]) or is_binary(h["value"]))

      _ ->
        false
    end)
  end

  defp valid_headers?(_headers), do: false

  defp stamp_internal_ms(messages) do
    Enum.reduce_while(messages, {:ok, []}, fn msg, {:ok, acc} ->
      case strict_internal_ms(msg["internalDate"]) do
        {:ok, ms} -> {:cont, {:ok, [{msg, ms} | acc]}}
        :error -> {:halt, :error}
      end
    end)
    |> case do
      {:ok, rev} -> {:ok, Enum.reverse(rev)}
      :error -> :error
    end
  end

  defp strict_internal_ms(value) when is_integer(value) and value > 0 do
    case DateTime.from_unix(value, :millisecond) do
      {:ok, _dt} -> {:ok, value}
      _ -> :error
    end
  end

  defp strict_internal_ms(value) when is_binary(value) do
    case Integer.parse(value) do
      {ms, ""} -> strict_internal_ms(ms)
      _ -> :error
    end
  end

  defp strict_internal_ms(_value), do: :error

  defp drive_files({:ok, %{"files" => files}}) when is_list(files), do: {files, []}
  defp drive_files({:error, reason}), do: {[], [reason]}
  defp drive_files(_response), do: {[], [:invalid_provider_response]}

  # The thread's latest message decides: one the member sent closes the thread.
  defp awaiting(%{"id" => thread, "messages" => [_ | _] = messages}, email)
       when is_binary(thread) do
    latest = latest_non_draft_message(messages)
    labels = if is_map(latest), do: latest["labelIds"], else: nil

    cond do
      not (is_list(labels) and valid_id?(latest["id"])) ->
        :missing

      "SENT" in labels or
        "INBOX" not in labels or
          Enum.any?(~w(CATEGORY_PROMOTIONS SPAM TRASH), &(&1 in labels)) ->
        :closed

      true ->
        mail_item(latest, thread, email, "inbox")
    end
  end

  defp awaiting(_thread, _email), do: :missing

  defp latest_non_draft_message(messages) when is_list(messages) do
    non_draft =
      Enum.reject(messages, fn msg ->
        labels = if is_map(msg), do: msg["labelIds"] || [], else: []
        "DRAFT" in labels or "TRASH" in labels
      end)

    case non_draft do
      [_ | _] = list -> Enum.max_by(list, &internal_ms/1)
      [] -> Enum.max_by(messages, &internal_ms/1)
    end
  end

  defp mail_item(message, thread, email, folder, opts \\ []) do
    headers =
      Map.new(
        List.wrap(get_in(message, ["payload", "headers"])),
        &{String.downcase(&1["name"] || ""), &1["value"]}
      )

    text =
      case CommaWeb.ProactiveMailSource.text(message) do
        {:ok, text} -> text
        _ -> nil
      end

    has_attachments? = CommaWeb.ProactiveMailSource.attachments?(message)
    to_header = non_direct_recipient(headers["to"], email)

    subject =
      if Keyword.get(opts, :fallback_subject?, false),
        do: fallback_subject(headers["subject"], message["snippet"], text, headers["from"]),
        else: headers["subject"]

    item = %{
      "messageId" => message["id"],
      "threadId" => thread,
      "subject" => subject,
      "sender" => headers["from"],
      "to" => to_header,
      "messageTimestamp" => timestamp(message["internalDate"]),
      "snippet" => message["snippet"],
      "messageText" => text
    }

    if mail_context?(item, has_attachments?) do
      context_fields =
        cond do
          is_binary(text) and text != "" ->
            ~w(sender to messageText)

          is_binary(item["snippet"]) and String.trim(item["snippet"]) != "" ->
            ~w(sender to snippet)

          true ->
            ~w(sender to subject)
        end

      {:ok,
       item
       # The snippet repeats the start of the text; it stands in only without one.
       |> CommaWeb.RecommendationSourceContext.attach(context_fields)
       |> Map.take(~w(messageId threadId subject sender to messageTimestamp context))
       |> Map.reject(fn {key, value} -> key == "to" and is_nil(value) end)
       # The pool keeps no attachment. The proactive check reads a mail's
       # attachments before it judges one marked unread.
       |> then(
         &if(has_attachments?,
           do: put_in(&1, ["context", "attachments"], "unread"),
           else: &1
         )
       )
       |> Map.put(
         "webUrl",
         "https://mail.google.com/mail/?authuser=" <>
           URI.encode_www_form(email) <> "#" <> folder <> "/" <> message["id"]
       )
       |> RecommendationSourceQuote.put(
         title: item["subject"],
         author: sender_name(item["sender"]),
         author_email: sender_email(item["sender"]),
         body: CommaWeb.ProactiveMailSource.quote_body(message) || {:html, item["snippet"]}
       )}
    else
      :missing
    end
  end

  defp fallback_subject(subject, snippet, text, from) do
    if is_binary(subject) and String.trim(subject) != "" do
      subject
    else
      Enum.find_value([snippet, text, sender_name(from), sender_email(from), from], fn val ->
        cleaned = clean_sent_text(val, 120)
        if cleaned != "", do: cleaned
      end) || subject
    end
  end

  # "Alex Chen <alex@example.com>" is Alex Chen. An address alone stays.
  defp sender_name(from) when is_binary(from) do
    case Regex.run(~r/^\s*"?([^"<]*?)"?\s*<[^>]+>\s*$/u, from) do
      [_, name] when name != "" -> name
      _ -> from
    end
  end

  defp sender_name(_from), do: nil

  def sender_email(from) when is_binary(from) do
    raw =
      case Regex.run(~r/<([^<>\s]+@[^<>\s]+)>/u, from) do
        [_, addr] -> addr
        _ -> String.trim(from)
      end

    if Regex.match?(~r/^[^\s@]+@[^\s@]+\.[^\s@]+$/u, raw),
      do: String.downcase(raw),
      else: nil
  end

  def sender_email(_from), do: nil

  defp internal_ms(%{"internalDate" => value}) do
    case Integer.parse(to_string(value)) do
      {ms, ""} -> ms
      _ -> 0
    end
  end

  defp internal_ms(_message), do: 0

  defp timestamp(value) do
    case Integer.parse(to_string(value)) do
      {ms, ""} -> ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()
      _ -> nil
    end
  end

  # Comments do not surface in a file search, so the five most recently changed
  # files are read. A file without comment access contributes none. Other
  # failures are reported, because they leave mentions unread.
  defp drive_mentions(request, files, email, since) when is_binary(email) and email != "" do
    email = String.downcase(email)

    results =
      files
      |> Enum.filter(&(is_map(&1) and is_binary(&1["id"]) and is_binary(&1["webViewLink"])))
      |> RecommendationMemberRead.map(
        fn file ->
          {file,
           request.(
             "GET",
             @drive <>
               "/files/" <>
               URI.encode(file["id"], &URI.char_unreserved?/1) <>
               "/comments?" <>
               URI.encode_query(%{
                 "startModifiedTime" => since,
                 "pageSize" => 20,
                 "fields" =>
                   "comments(id,content,htmlContent,resolved,modifiedTime,author(me,displayName,photoLink)," <>
                     "replies(content,htmlContent,modifiedTime,author(me,displayName,photoLink)))"
               }),
             []
           )}
        end,
        5
      )

    mentions =
      results
      |> Enum.flat_map(fn
        {file, {:ok, %{"comments" => comments}}} when is_list(comments) ->
          Enum.flat_map(comments, &drive_mention(file, &1, email))

        _unreadable ->
          []
      end)
      |> Enum.take(10)

    failures =
      for {_file, {:error, reason}} <- results,
          not match?({:member_provider_http, status} when status in [403, 404], reason),
          do: reason

    {mentions, failures}
  end

  defp drive_mentions(_request, _files, _email, _since), do: {[], []}

  # The latest open comment or reply by someone else that names the member.
  defp drive_mention(file, %{"id" => id} = comment, email) when is_binary(id) do
    latest =
      [comment | List.wrap(comment["replies"])]
      |> Enum.filter(fn entry ->
        is_map(entry) and get_in(entry, ["author", "me"]) != true and
          Enum.any?(~w(content htmlContent), fn key ->
            is_binary(entry[key]) and String.contains?(String.downcase(entry[key]), email)
          end)
      end)
      |> List.last()

    separator = if String.contains?(file["webViewLink"], "?"), do: "&", else: "?"

    if comment["resolved"] != true and is_map(latest) and is_binary(latest["content"]) do
      [
        %{
          "id" => file["id"] <> ":" <> id,
          "name" => file["name"],
          "webViewLink" => file["webViewLink"] <> separator <> "disco=" <> id,
          "modifiedTime" => latest["modifiedTime"] || comment["modifiedTime"],
          "mention" => latest["content"],
          "memberRelation" => "mentioned_you"
        }
        |> CommaWeb.RecommendationSourceContext.attach(~w(mention))
        |> Map.delete("mention")
        |> RecommendationSourceQuote.put(
          title: file["name"],
          author: get_in(latest, ["author", "displayName"]),
          author_avatar_url: get_in(latest, ["author", "photoLink"]),
          body: {:plain, latest["content"]}
        )
      ]
    else
      []
    end
  end

  defp drive_mention(_file, _comment, _email), do: []

  defp mail_context?(message, has_attachments?) do
    Enum.any?(~w(snippet messageText), fn key ->
      is_binary(message[key]) and String.trim(message[key]) != ""
    end) or
      (has_attachments? and is_binary(message["subject"]) and
         String.trim(message["subject"]) != "")
  end

  # Preserve the bounded To header only when the mail was not addressed directly
  # to the member's own mailbox (e.g., a shared alias or Google Group such as
  # support@...), keeping direct-mail context and fingerprints unchanged.
  defp non_direct_recipient(to, email) when is_binary(to) and is_binary(email) do
    normalized = to |> String.replace(~r/\s+/u, " ") |> String.trim()
    down_email = String.downcase(String.trim(email))

    cond do
      normalized == "" -> nil
      down_email != "" and String.contains?(String.downcase(normalized), down_email) -> nil
      true -> String.slice(normalized, 0, 160)
    end
  end

  defp non_direct_recipient(_to, _email), do: nil

  defp calendar_other_attendees(event) do
    eligible =
      event
      |> Map.get("attendees", [])
      |> List.wrap()
      |> Enum.filter(fn attendee ->
        is_map(attendee) and attendee["self"] != true and attendee["resource"] != true and
          attendee["responseStatus"] != "declined"
      end)

    summary_entries =
      eligible
      |> Enum.take(12)
      |> Enum.flat_map(fn attendee ->
        name = attendee["displayName"]
        email = attendee["email"]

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
        name = sanitize_attendee_text(attendee["displayName"], 120)
        email = sanitize_attendee_text(attendee["email"], 254)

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

  defp google_calendar_meeting_link(event, clean_desc) do
    conference_entries =
      event
      |> get_in(["conferenceData", "entryPoints"])
      |> List.wrap()
      |> Enum.filter(&(is_map(&1) and &1["entryPointType"] == "video"))
      |> Enum.map(& &1["uri"])

    candidates = [event["hangoutLink"] | conference_entries]

    case Enum.find_value(
           candidates,
           &SalixCalendar.OccurrenceQualification.canonical_meeting_url/1
         ) do
      {platform, url} ->
        {Atom.to_string(platform), url}

      nil ->
        fallback =
          SalixCalendar.OccurrenceQualification.text_meeting_url(event["location"]) ||
            SalixCalendar.OccurrenceQualification.text_meeting_url(clean_desc)

        case SalixCalendar.OccurrenceQualification.canonical_meeting_url(fallback) do
          {platform, url} -> {Atom.to_string(platform), url}
          nil -> {nil, nil}
        end
    end
  end

  defp valid_id?(id), do: is_binary(id) and Regex.match?(~r/^[A-Za-z0-9_-]+$/, id)
end
