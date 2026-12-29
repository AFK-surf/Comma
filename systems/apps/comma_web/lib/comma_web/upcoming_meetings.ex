defmodule CommaWeb.UpcomingMeetings do
  @moduledoc """
  Bounded, read-only projection of a signed-in user's upcoming and in-progress
  calendar meetings from already-collected `Comma.MemberSourceItems`
  (`googlecalendar` and `outlook`).

  Zero external provider API calls are issued on read. Clients fetch at most
  the next 24 hours (capped at 20 events) and evaluate the local reminder
  window and countdown on their own clock.
  """

  alias Comma.{MemberSourceConsents, MemberSourceItems, Repo, Workspaces}
  alias Comma.Data.{MemberSourceItem, RecommendationProfile}
  alias SalixCalendar.OccurrenceQualification
  alias SalixStore.ProactiveKernel

  @calendar_toolkits ~w(googlecalendar outlook)
  @max_meetings 20
  @max_attendees 4
  @max_attendee_name_chars 120
  @max_attendee_email_chars 254
  @max_source_items 80
  @default_horizon_ms 24 * 60 * 60 * 1_000
  @max_meeting_duration_ms 12 * 60 * 60 * 1_000
  @meet_code_re ~r/^\/([a-z]{3}-[a-z]{4}-[a-z]{3})(?:\/|$)/i

  @doc """
  Lists upcoming and currently in-progress calendar meetings for an authorized
  workspace user.
  """
  @spec list(map(), map(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def list(user, session, group_id, opts \\ []) do
    with {:ok, workspace} <- authorize(user, session, group_id) do
      now_ms = Keyword.get(opts, :now_ms, SystemsClock.system_time(:millisecond))
      horizon_ms = Keyword.get(opts, :horizon_ms, @default_horizon_ms)
      limit = opts |> Keyword.get(:limit, @max_meetings) |> max(1) |> min(@max_meetings)

      case Repo.get_by(RecommendationProfile,
             workspace_id: workspace["id"],
             user_id: user["id"]
           ) do
        %RecommendationProfile{id: profile_id} ->
          calendar_items =
            MemberSourceItems.current_calendar_items(
              profile_id,
              @calendar_toolkits,
              now_ms,
              horizon_ms,
              min(limit * 2, @max_source_items)
            )

          calendar_connected = calendar_connected?(workspace["id"], user["id"], calendar_items)

          meetings =
            project_meetings(calendar_items, now_ms, horizon_ms, limit, self_email: user["email"])

          {:ok,
           %{
             "calendar_connected" => calendar_connected,
             "meetings" => meetings
           }}

        nil ->
          calendar_connected = calendar_connected?(workspace["id"], user["id"], [])
          {:ok, %{"calendar_connected" => calendar_connected, "meetings" => []}}
      end
    end
  end

  @doc """
  Pure projection over `MemberSourceItem` structs or plain event maps, useful
  for deterministic testing.
  """
  @spec project_meetings(
          [MemberSourceItem.t() | map()],
          integer(),
          pos_integer(),
          pos_integer(),
          keyword()
        ) :: [map()]
  def project_meetings(
        items,
        now_ms,
        horizon_ms \\ @default_horizon_ms,
        limit \\ @max_meetings,
        opts \\ []
      )
      when is_list(items) and is_integer(now_ms) do
    self_email = normalize_self_email(Keyword.get(opts, :self_email))

    items
    |> Enum.flat_map(fn item ->
      case build_meeting(item, now_ms, horizon_ms, self_email) do
        {:ok, meeting} -> [meeting]
        :ignore -> []
      end
    end)
    |> Enum.uniq_by(&dedupe_key/1)
    |> Enum.sort_by(fn m -> {m["start_ms"], m["id"]} end)
    |> Enum.take(limit)
    |> Enum.map(&Map.delete(&1, "start_ms"))
  end

  defp authorize(user, session, group_id) do
    if user["kind"] == "guest" do
      {:error, :guest_workspace_not_supported}
    else
      case Workspaces.authorize_group(user, session, group_id) do
        {:ok, %{"kind" => "guest"}} -> {:error, :guest_workspace_not_supported}
        {:ok, workspace} -> {:ok, workspace}
        {:error, _} = error -> error
      end
    end
  end

  defp calendar_connected?(workspace_id, user_id, calendar_items) do
    if calendar_items != [] do
      true
    else
      Enum.any?(@calendar_toolkits, fn toolkit ->
        MemberSourceConsents.toolkit_bindings(workspace_id, user_id, toolkit) != []
      end)
    end
  end

  defp build_meeting(
         %MemberSourceItem{
           toolkit: toolkit,
           item_key: key,
           title: item_title,
           url: item_url,
           facts: facts,
           context: ctx
         },
         now_ms,
         horizon_ms,
         self_email
       )
       when is_map(facts) do
    build_from_map(
      toolkit,
      key,
      item_title,
      item_url,
      facts,
      if(is_map(ctx), do: ctx, else: %{}),
      now_ms,
      horizon_ms,
      self_email
    )
  end

  defp build_meeting(%{"toolkit" => toolkit} = event, now_ms, horizon_ms, self_email) do
    ctx = if is_map(event["context"]), do: event["context"], else: %{}
    key = event["id"] || event["item_key"] || ""
    build_from_map(toolkit, key, nil, nil, event, ctx, now_ms, horizon_ms, self_email)
  end

  defp build_meeting(_other, _now_ms, _horizon_ms, _self_email), do: :ignore

  defp build_from_map(
         toolkit,
         key,
         item_title,
         item_url,
         facts,
         ctx,
         now_ms,
         horizon_ms,
         self_email
       ) do
    status = facts["status"] || ctx["status"]
    cancelled? = status == "cancelled" or facts["isCancelled"] == true
    declined? = facts["responseStatus"] == "declined"

    all_day? =
      facts["allDay"] == true or facts["isAllDay"] == true or
        facts["eventType"] in ~w(birthday outOfOffice)

    with false <- cancelled? or declined? or all_day?,
         {:ok, start_ms} <- ProactiveKernel.calendar_start_ms(facts),
         {:ok, end_ms} <- parse_end_ms(facts),
         duration_ms = end_ms - start_ms,
         true <- duration_ms > 0 and duration_ms < @max_meeting_duration_ms,
         true <- end_ms > now_ms and start_ms <= now_ms + horizon_ms,
         {platform, meeting_url} = resolve_meeting_link(facts, ctx),
         attendee_count = parse_attendee_count(facts, ctx),
         true <- is_binary(meeting_url) or attendee_count > 0 do
      title =
        first_non_empty([item_title, facts["summary"], facts["subject"], facts["title"]]) ||
          "Meeting"

      html_link = first_non_empty([item_url, facts["htmlLink"], facts["webUrl"], facts["url"]])
      meet_code = extract_meet_code(platform, meeting_url)
      id = first_non_empty([facts["id"], key]) || "#{toolkit}:#{start_ms}"
      attendees = parse_attendees(facts, ctx, self_email)

      {:ok,
       %{
         "id" => id,
         "title" => title,
         "start_at" => DateTime.from_unix!(start_ms, :millisecond) |> DateTime.to_iso8601(),
         "end_at" => DateTime.from_unix!(end_ms, :millisecond) |> DateTime.to_iso8601(),
         "start_ms" => start_ms,
         "attendee_count" => attendee_count,
         "attendees" => attendees,
         "meeting_url" => meeting_url,
         "meeting_platform" => platform,
         "meet_code" => meet_code,
         "html_link" => html_link,
         "source_toolkit" => toolkit,
         "organizer_self" => facts["organizerSelf"] == true,
         "bot_eligible" => platform == "google_meet" and is_binary(meeting_url)
       }}
    else
      _ -> :ignore
    end
  end

  defp parse_end_ms(%{"end" => bound}), do: ProactiveKernel.calendar_start_ms(%{"start" => bound})
  defp parse_end_ms(_), do: :error

  defp parse_attendee_count(facts, ctx) do
    cond do
      is_integer(facts["attendeeCount"]) and facts["attendeeCount"] >= 0 ->
        facts["attendeeCount"]

      is_integer(ctx["attendeeCount"]) and ctx["attendeeCount"] >= 0 ->
        ctx["attendeeCount"]

      is_list(facts["attendees"]) ->
        length(facts["attendees"])

      true ->
        0
    end
  end

  defp parse_attendees(facts, ctx, self_email) do
    raw =
      cond do
        is_list(facts["attendees"]) and facts["attendees"] != [] ->
          Enum.flat_map(facts["attendees"], &normalize_attendee_map(&1, self_email))

        is_list(ctx["attendees"]) and ctx["attendees"] != [] ->
          Enum.flat_map(ctx["attendees"], &normalize_attendee_map(&1, self_email))

        is_binary(facts["attendeesSummary"]) and String.trim(facts["attendeesSummary"]) != "" ->
          parse_attendees_summary(facts["attendeesSummary"], self_email)

        is_binary(ctx["attendeesSummary"]) and String.trim(ctx["attendeesSummary"]) != "" ->
          parse_attendees_summary(ctx["attendeesSummary"], self_email)

        true ->
          []
      end

    raw
    |> Enum.uniq_by(fn entry ->
      String.downcase(entry["email"] || entry["name"] || "")
    end)
    |> Enum.take(@max_attendees)
  end

  defp normalize_attendee_map(attendee, self_email) when is_map(attendee) do
    cond do
      attendee["self"] == true ->
        []

      attendee["resource"] == true ->
        []

      attendee["type"] == "resource" ->
        []

      attendee["responseStatus"] == "declined" ->
        []

      get_in(attendee, ["status", "response"]) == "declined" ->
        []

      true ->
        raw_name =
          attendee["name"] || attendee["displayName"] ||
            get_in(attendee, ["emailAddress", "name"])

        raw_email =
          attendee["email"] || get_in(attendee, ["emailAddress", "address"])

        build_attendee_entry(raw_name, raw_email, self_email)
    end
  end

  defp normalize_attendee_map(_, _self_email), do: []

  @attendee_summary_re ~r/(?:^|,\s*)(?:([^<>@]+?)\s*<([^<>\s@]+@[^<>\s@]+)>|<([^<>\s@]+@[^<>\s@]+)>|([^\s,<>@]+@[^\s,<>@]+\.[^\s,<>@]+)(?=,|\s*$))/

  defp parse_attendees_summary(summary, self_email) when is_binary(summary) do
    @attendee_summary_re
    |> Regex.scan(summary)
    |> Enum.flat_map(fn
      [_, name_part, email_part] ->
        build_attendee_entry(name_part, email_part, self_email)

      [_, "", "", email_part] ->
        build_attendee_entry(nil, email_part, self_email)

      [_, "", "", "", email_part] ->
        build_attendee_entry(nil, email_part, self_email)

      _ ->
        []
    end)
  end

  defp build_attendee_entry(raw_name, raw_email, self_email) do
    name = sanitize_attendee_text(raw_name, @max_attendee_name_chars)
    email = sanitize_attendee_text(raw_email, @max_attendee_email_chars)

    if is_binary(self_email) and email != "" and String.downcase(email) == self_email do
      []
    else
      entry =
        %{}
        |> then(&if(name != "", do: Map.put(&1, "name", name), else: &1))
        |> then(&if(email != "", do: Map.put(&1, "email", email), else: &1))

      if entry == %{}, do: [], else: [entry]
    end
  end

  defp normalize_self_email(email) when is_binary(email) do
    trimmed = email |> String.trim() |> String.downcase()
    if trimmed == "", do: nil, else: trimmed
  end

  defp normalize_self_email(_), do: nil

  defp sanitize_attendee_text(value, max_len) when is_binary(value) do
    value
    |> String.replace(~r/[\x00-\x1F\x7F]+/u, " ")
    |> String.trim()
    |> String.slice(0, max_len)
  end

  defp sanitize_attendee_text(_, _), do: ""

  defp resolve_meeting_link(facts, ctx) do
    case OccurrenceQualification.canonical_meeting_url(facts["meetingUrl"]) do
      {platform, url} ->
        {Atom.to_string(platform), url}

      nil ->
        fallback =
          OccurrenceQualification.text_meeting_url(ctx["location"]) ||
            OccurrenceQualification.text_meeting_url(ctx["description"]) ||
            OccurrenceQualification.text_meeting_url(ctx["bodyPreview"]) ||
            OccurrenceQualification.text_meeting_url(ctx["text"])

        case OccurrenceQualification.canonical_meeting_url(fallback) do
          {platform, url} -> {Atom.to_string(platform), url}
          nil -> {nil, nil}
        end
    end
  end

  defp extract_meet_code("google_meet", url) when is_binary(url) do
    case URI.parse(url) do
      %URI{path: path} when is_binary(path) ->
        case Regex.run(@meet_code_re, path) do
          [_, code] -> String.downcase(code)
          _ -> nil
        end

      _ ->
        nil
    end
  end

  defp extract_meet_code(_platform, _url), do: nil

  defp dedupe_key(meeting) do
    if is_binary(meeting["meeting_url"]) do
      {:url, meeting["meeting_url"], meeting["start_ms"]}
    else
      {:id, meeting["source_toolkit"], meeting["id"], meeting["start_ms"]}
    end
  end

  defp first_non_empty(values) do
    Enum.find_value(values, fn
      value when is_binary(value) ->
        trimmed = String.trim(value)
        if trimmed != "", do: trimmed

      _ ->
        nil
    end)
  end
end
