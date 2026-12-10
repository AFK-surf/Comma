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
  # A message's own text replaces the 255-character preview, which often ends
  # before the deadline or the consequence. Text bodies of 40 messages fit.
  @mail_bytes 4_000_000
  # Junk mail is mostly spam. The most recent few reach the judgment, which
  # sees where they came from.
  @junk 10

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

  def read(request, now) do
    since = now |> DateTime.add(-@week) |> DateTime.to_iso8601()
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
          "$select" =>
            "id,conversationId,subject,from,receivedDateTime,bodyPreview,uniqueBody,webLink,importance,hasAttachments"
        })
    end

    mail_opts = [parameters: [ProactiveOutlookMailSource.text_body()], max_bytes: @mail_bytes]

    [profile, mail, calendar, junk] =
      RecommendationMemberRead.map(
        [
          {@graph <> "?$select=id,mail,userPrincipalName", []},
          {mail_url.("inbox"), mail_opts},
          {@graph <>
             "/calendarView?" <>
             URI.encode_query(%{
               "startDateTime" => DateTime.to_iso8601(now),
               "endDateTime" => until,
               "$top" => 40,
               "$orderby" => "start/dateTime",
               "$select" =>
                 "id,subject,start,end,webLink,organizer,attendees,isCancelled,bodyPreview,location,onlineMeeting,onlineMeetingUrl"
             }), []},
          {mail_url.("junkemail"), mail_opts}
        ],
        fn {url, opts} -> request.("GET", url, opts) end,
        4
      )

    with {:ok, %{"id" => id} = me} when is_binary(id) and id != "" <- profile,
         true <- is_binary(me["mail"]) or is_binary(me["userPrincipalName"]) do
      mailbox = Enum.find([me["mail"], me["userPrincipalName"]], &(is_binary(&1) and &1 != ""))
      {messages, mail_error} = messages(mail)
      messages = messages ++ junk(junk, messages)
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

        {:ok, RecommendationMemberRead.warn(data, failures), %{"provider_user_id" => id}}
      end
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_provider_response}
    end
  end

  defp messages({:ok, %{"value" => value}}) when is_list(value) do
    items =
      value
      |> Enum.filter(fn m ->
        is_map(m) and is_binary(m["id"]) and is_binary(m["conversationId"]) and
          is_binary(m["webLink"]) and outlook_url?(m["webLink"]) and
          is_binary(m["receivedDateTime"])
      end)
      |> Enum.sort_by(& &1["receivedDateTime"], :desc)
      |> Enum.uniq_by(& &1["conversationId"])
      |> Enum.take(40)
      |> Enum.map(fn m ->
        %{
          "messageId" => m["id"],
          "threadId" => m["conversationId"],
          "subject" => m["subject"],
          "sender" => get_in(m, ["from", "emailAddress", "address"]),
          "messageTimestamp" => m["receivedDateTime"],
          "webUrl" => m["webLink"]
        }
        |> Map.put("context", mail_context(m))
        |> RecommendationSourceQuote.put(
          title: m["subject"],
          author:
            get_in(m, ["from", "emailAddress", "name"]) ||
              get_in(m, ["from", "emailAddress", "address"]),
          author_email: get_in(m, ["from", "emailAddress", "address"]),
          body: mail_quote(m)
        )
      end)

    {items, nil}
  end

  defp messages({:error, reason}), do: {[], reason}
  defp messages(_), do: {[], :member_source_context_unavailable}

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
        {attendee_count, others} = outlook_other_attendees(event, mailbox)
        summary = others |> Enum.join(", ") |> String.slice(0, 240)
        clean_body = SalixMeet.CalendarPreparation.strip_legacy_block(event["bodyPreview"])
        {meeting_platform, meeting_url} = outlook_meeting_link(event, clean_body)
        organizer_self = outlook_organizer_self?(event, mailbox)

        event
        |> Map.put("bodyPreview", clean_body)
        |> Map.put("webUrl", event["webLink"])
        |> Map.put("attendeeCount", attendee_count)
        |> Map.put("organizerSelf", organizer_self)
        |> then(&if(summary != "", do: Map.put(&1, "attendeesSummary", summary), else: &1))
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
          ~w(id subject start end webUrl attendeeCount attendeesSummary meetingUrl meetingPlatform organizerSelf context)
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

    {length(eligible), summary_entries}
  end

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
