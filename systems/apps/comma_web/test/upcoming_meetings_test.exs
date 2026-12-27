defmodule CommaWeb.UpcomingMeetingsTest do
  use Comma.DataCase, async: false
  import Plug.Test
  import Plug.Conn

  alias Comma.{Accounts, MemberSourceItems, RecommendationMemberSelection, Repo}
  alias Comma.Data.{MemberSourceItem, RecommendationProfile, Workspace, WorkspaceMembership}

  alias CommaWeb.{
    MemberSourceIngest,
    RecommendationGoogleMemberSource,
    RecommendationOutlookMemberSource,
    UpcomingMeetings
  }

  alias SalixStore.Ids

  @now ~U[2026-12-08 09:59:30Z]
  @now_ms DateTime.to_unix(@now, :millisecond)

  describe "calendar source meeting URL preservation" do
    test "googlecalendar preserves hangoutLink, conferenceData video entry, and organizerSelf" do
      request = fn "GET", url, _opts ->
        cond do
          String.ends_with?(url, "/calendars/primary") ->
            {:ok, %{"id" => "lin@example.com"}}

          String.contains?(url, "/events?") ->
            {:ok,
             %{
               "items" => [
                 %{
                   "id" => "evt-meet",
                   "status" => "confirmed",
                   "summary" => "AFK All-Hands Meeting",
                   "htmlLink" => "https://calendar.google.com/event?eid=1",
                   "hangoutLink" => "https://meet.google.com/abc-defg-hij",
                   "start" => %{"dateTime" => "2026-12-08T10:00:00Z"},
                   "end" => %{"dateTime" => "2026-12-08T10:30:00Z"},
                   "organizer" => %{"self" => true, "email" => "lin@example.com"},
                   "attendees" => [
                     %{
                       "email" => "lin@example.com",
                       "self" => true,
                       "responseStatus" => "accepted"
                     },
                     %{"email" => "alex@example.com", "displayName" => "Alex"}
                   ]
                 },
                 %{
                   "id" => "evt-zoom",
                   "status" => "confirmed",
                   "summary" => "Customer Sync",
                   "htmlLink" => "https://calendar.google.com/event?eid=2",
                   "location" => "https://zoom.us/j/123456789",
                   "start" => %{"dateTime" => "2026-12-08T11:00:00Z"},
                   "end" => %{"dateTime" => "2026-12-08T11:30:00Z"},
                   "organizer" => %{"email" => "alex@example.com"},
                   "attendees" => [
                     %{
                       "email" => "lin@example.com",
                       "self" => true,
                       "responseStatus" => "accepted"
                     },
                     %{"email" => "alex@example.com", "displayName" => "Alex"}
                   ]
                 }
               ]
             }}
        end
      end

      assert {:ok, %{"items" => [meet, zoom]}, _identity} =
               RecommendationGoogleMemberSource.read("googlecalendar", request, @now, [])

      assert meet["meetingUrl"] == "https://meet.google.com/abc-defg-hij"
      assert meet["meetingPlatform"] == "google_meet"
      assert meet["organizerSelf"] == true
      assert zoom["meetingUrl"] == "https://zoom.us/j/123456789"
      assert zoom["meetingPlatform"] == "zoom"
      assert zoom["organizerSelf"] == false
    end

    test "outlook preserves onlineMeeting.joinUrl and organizerSelf" do
      request = fn "GET", url, _opts ->
        cond do
          String.contains?(url, "?$select=id,mail,userPrincipalName") ->
            {:ok, %{"id" => "ol-1", "mail" => "lin@example.com"}}

          String.contains?(url, "/calendarView?") ->
            {:ok,
             %{
               "value" => [
                 %{
                   "id" => "ol-evt-1",
                   "subject" => "Design Review",
                   "webLink" => "https://outlook.office.com/calendar/item/1",
                   "start" => %{"dateTime" => "2026-12-08T10:05:00", "timeZone" => "UTC"},
                   "end" => %{"dateTime" => "2026-12-08T10:35:00", "timeZone" => "UTC"},
                   "isCancelled" => false,
                   "organizer" => %{"emailAddress" => %{"address" => "lin@example.com"}},
                   "attendees" => [
                     %{"emailAddress" => %{"address" => "sam@example.com", "name" => "Sam"}}
                   ],
                   "onlineMeeting" => %{
                     "joinUrl" => "https://teams.microsoft.com/l/meetup-join/19%3ameeting"
                   }
                 }
               ]
             }}

          true ->
            {:ok, %{"value" => []}}
        end
      end

      assert {:ok, %{"items" => [item]}, _identity} =
               RecommendationOutlookMemberSource.read(request, @now)

      assert item["meetingUrl"] == "https://teams.microsoft.com/l/meetup-join/19%3ameeting"
      assert item["meetingPlatform"] == "teams"
      assert item["organizerSelf"] == true
    end
  end

  describe "project_meetings/4" do
    test "returns upcoming and in-progress meetings sorted by start_at, filtering ended/cancelled/solo-without-link" do
      events = [
        %{
          "toolkit" => "googlecalendar",
          "id" => "ended",
          "summary" => "Ended",
          "start" => %{"dateTime" => "2026-12-08T09:00:00Z"},
          "end" => %{"dateTime" => "2026-12-08T09:30:00Z"},
          "attendeeCount" => 3,
          "meetingUrl" => "https://meet.google.com/aaa-bbbb-ccc"
        },
        %{
          "toolkit" => "googlecalendar",
          "id" => "solo-hold",
          "summary" => "Focus Time",
          "start" => %{"dateTime" => "2026-12-08T10:00:00Z"},
          "end" => %{"dateTime" => "2026-12-08T10:30:00Z"},
          "attendeeCount" => 0
        },
        %{
          "toolkit" => "googlecalendar",
          "id" => "all-hands",
          "summary" => "AFK All-Hands Meeting",
          "start" => %{"dateTime" => "2026-12-08T10:00:00Z"},
          "end" => %{"dateTime" => "2026-12-08T10:30:00Z"},
          "attendeeCount" => 14,
          "meetingUrl" => "https://meet.google.com/abc-defg-hij",
          "meetingPlatform" => "google_meet",
          "htmlLink" => "https://calendar.google.com/event?eid=1",
          "organizerSelf" => false
        },
        %{
          "toolkit" => "outlook",
          "id" => "in-progress",
          "subject" => "Standup",
          "start" => %{"dateTime" => "2026-12-08T09:50:00Z"},
          "end" => %{"dateTime" => "2026-12-08T10:15:00Z"},
          "attendeeCount" => 4,
          "meetingUrl" => "https://zoom.us/j/987654321",
          "meetingPlatform" => "zoom",
          "webUrl" => "https://outlook.office.com/calendar/item/2"
        }
      ]

      meetings = UpcomingMeetings.project_meetings(events, @now_ms)

      assert [first, second] = meetings
      assert first["id"] == "in-progress"
      assert first["meeting_platform"] == "zoom"
      assert first["bot_eligible"] == false

      assert second["id"] == "all-hands"
      assert second["title"] == "AFK All-Hands Meeting"
      assert second["attendee_count"] == 14
      assert second["meeting_url"] == "https://meet.google.com/abc-defg-hij"
      assert second["meeting_platform"] == "google_meet"
      assert second["meet_code"] == "abc-defg-hij"
      assert second["bot_eligible"] == true
    end

    test "projects bounded attendees (max 4) from Google, Outlook, and legacy attendeesSummary while excluding self" do
      events = [
        %{
          "toolkit" => "googlecalendar",
          "id" => "gcal-attendees",
          "summary" => "Google Sync",
          "start" => %{"dateTime" => "2026-12-08T10:00:00Z"},
          "end" => %{"dateTime" => "2026-12-08T10:30:00Z"},
          "attendeeCount" => 6,
          "attendees" => [
            %{"displayName" => "Me", "email" => "me@example.com", "self" => true},
            %{"displayName" => "Room A", "email" => "room@example.com", "resource" => true},
            %{
              "displayName" => "Declined",
              "email" => "no@example.com",
              "responseStatus" => "declined"
            },
            %{"displayName" => "Alice\nChen", "email" => "alice@example.com"},
            %{"displayName" => "Bob", "email" => "bob@example.com"},
            %{"email" => "carol@example.com"},
            %{"displayName" => "Dave", "email" => "dave@example.com"},
            %{"displayName" => "Eve", "email" => "eve@example.com"}
          ]
        },
        %{
          "toolkit" => "outlook",
          "id" => "outlook-attendees",
          "subject" => "Outlook Sync",
          "start" => %{"dateTime" => "2026-12-08T10:30:00Z"},
          "end" => %{"dateTime" => "2026-12-08T11:00:00Z"},
          "attendeeCount" => 2,
          "attendees" => [
            %{"emailAddress" => %{"name" => "Me", "address" => "ME@example.com"}},
            %{"emailAddress" => %{"name" => "Grace", "address" => "grace@example.com"}},
            %{
              "emailAddress" => %{"name" => "Skipped", "address" => "skip@example.com"},
              "status" => %{"response" => "declined"}
            }
          ]
        },
        %{
          "toolkit" => "googlecalendar",
          "id" => "legacy-summary",
          "summary" => "Legacy Summary",
          "start" => %{"dateTime" => "2026-12-08T11:00:00Z"},
          "end" => %{"dateTime" => "2026-12-08T11:30:00Z"},
          "attendeeCount" => 3,
          "attendeesSummary" => "Me <me@example.com>, Lin <lin@example.com>, solo@example.com"
        },
        %{
          "toolkit" => "googlecalendar",
          "id" => "no-attendees",
          "summary" => "Solo Link",
          "start" => %{"dateTime" => "2026-12-08T11:30:00Z"},
          "end" => %{"dateTime" => "2026-12-08T12:00:00Z"},
          "attendeeCount" => 0,
          "meetingUrl" => "https://meet.google.com/abc-defg-hij"
        }
      ]

      meetings =
        UpcomingMeetings.project_meetings(events, @now_ms, 24 * 60 * 60_000, 20,
          self_email: "me@example.com"
        )

      by_id = Map.new(meetings, &{&1["id"], &1})

      # Google: self/resource/declined excluded, control chars sanitized, capped at 4, attendee_count preserved
      assert by_id["gcal-attendees"]["attendee_count"] == 6

      assert by_id["gcal-attendees"]["attendees"] == [
               %{"name" => "Alice Chen", "email" => "alice@example.com"},
               %{"name" => "Bob", "email" => "bob@example.com"},
               %{"email" => "carol@example.com"},
               %{"name" => "Dave", "email" => "dave@example.com"}
             ]

      # Outlook: self email excluded case-insensitively, declined excluded
      assert by_id["outlook-attendees"]["attendee_count"] == 2

      assert by_id["outlook-attendees"]["attendees"] == [
               %{"name" => "Grace", "email" => "grace@example.com"}
             ]

      # Legacy attendeesSummary fallback
      assert by_id["legacy-summary"]["attendees"] == [
               %{"name" => "Lin", "email" => "lin@example.com"},
               %{"email" => "solo@example.com"}
             ]

      # Empty attendees returns []
      assert by_id["no-attendees"]["attendees"] == []
    end
  end

  describe "GET /v1/comma/groups/:group_id/upcoming-meetings" do
    test "returns collected calendar meetings for signed-in workspace user" do
      {:ok, user} =
        Accounts.create_user(%{
          "email" =>
            "lin-upcoming-#{SystemsRuntime.Proc.unique_integer([:positive])}@example.test",
          "name" => "Lin",
          "locale" => "en"
        })

      {:ok, session} =
        Accounts.create_session(user["id"], client_kind: "web", client_platform: "macos")

      workspace = insert_workspace(user["id"], "standard")
      group_id = workspace.salix_group_id

      # Before binding calendar: calendar_connected is false and meetings is empty
      conn = request(:get, "/v1/comma/groups/#{group_id}/upcoming-meetings", session["token"])
      assert conn.status == 200
      assert %{"calendar_connected" => false, "meetings" => []} = Jason.decode!(conn.resp_body)

      # Create profile & store a collected Google Calendar event starting in 2 minutes
      now_ms = SystemsClock.system_time(:millisecond)
      start_iso = DateTime.from_unix!(now_ms + 120_000, :millisecond) |> DateTime.to_iso8601()
      end_iso = DateTime.from_unix!(now_ms + 1_920_000, :millisecond) |> DateTime.to_iso8601()

      profile =
        %RecommendationProfile{}
        |> RecommendationProfile.create_changeset(%{
          id: "recp_#{SystemsRuntime.Proc.unique_integer([:positive])}",
          workspace_id: workspace.id,
          user_id: user["id"],
          agent_id: workspace.salix_router_agent_id,
          session_id: "sess_upcoming_test",
          timezone: "UTC"
        })
        |> Ecto.Changeset.put_change(:sources, [%{"connectionId" => "ca-cal", "enabled" => true}])
        |> Repo.insert!()

      future_start_iso =
        DateTime.from_unix!(now_ms + 48 * 60 * 60_000, :millisecond) |> DateTime.to_iso8601()

      future_end_iso =
        DateTime.from_unix!(now_ms + 49 * 60 * 60_000, :millisecond) |> DateTime.to_iso8601()

      later_cal_items = fn source_id, prefix ->
        CommaWeb.MemberSourceIngest.items([
          %{
            "sourceId" => source_id,
            "toolkit" => "googlecalendar",
            "appName" => "Google Calendar",
            "data" => %{
              "memberRelation" => "your_upcoming_events",
              "items" =>
                for idx <- 1..40 do
                  %{
                    "id" => "#{prefix}-#{idx}",
                    "summary" => "Future Meeting #{prefix} #{idx}",
                    "htmlLink" => "https://calendar.google.com/event?eid=#{prefix}-#{idx}",
                    "start" => %{"dateTime" => future_start_iso},
                    "end" => %{"dateTime" => future_end_iso},
                    "attendeeCount" => 3,
                    "meetingUrl" => "https://meet.google.com/aaa-bbbb-ccc",
                    "meetingPlatform" => "google_meet"
                  }
                end
            }
          }
        ])
        |> Map.fetch!(source_id)
      end

      solo_start_iso =
        DateTime.from_unix!(now_ms + 30_000, :millisecond) |> DateTime.to_iso8601()

      solo_end_iso =
        DateTime.from_unix!(now_ms + 1_830_000, :millisecond) |> DateTime.to_iso8601()

      solo_non_meetings =
        for idx <- 1..40 do
          %{
            "id" => "solo-#{idx}",
            "summary" => "Focus Block #{idx}",
            "htmlLink" => "https://calendar.google.com/event?eid=solo-#{idx}",
            "start" => %{"dateTime" => solo_start_iso},
            "end" => %{"dateTime" => solo_end_iso},
            "attendeeCount" => 0
          }
        end

      {:ok, _} =
        MemberSourceItems.record(
          profile.id,
          %{
            collected: %{
              "ca-cal" => %{
                "toolkit" => "googlecalendar",
                "app" => "Google Calendar",
                "items" =>
                  CommaWeb.MemberSourceIngest.items([
                    %{
                      "sourceId" => "ca-cal",
                      "toolkit" => "googlecalendar",
                      "appName" => "Google Calendar",
                      "data" => %{
                        "memberRelation" => "your_upcoming_events",
                        "items" =>
                          solo_non_meetings ++
                            [
                              %{
                                "id" => "gcal-1",
                                "summary" => "AFK All-Hands Meeting",
                                "htmlLink" => "https://calendar.google.com/event?eid=1",
                                "start" => %{"dateTime" => start_iso},
                                "end" => %{"dateTime" => end_iso},
                                "attendeeCount" => 14,
                                "meetingUrl" => "https://meet.google.com/abc-defg-hij",
                                "meetingPlatform" => "google_meet",
                                "organizerSelf" => true
                              }
                            ]
                      }
                    }
                  ])
                  |> Map.fetch!("ca-cal")
              },
              "ca-cal-2" => %{
                "toolkit" => "googlecalendar",
                "app" => "Google Calendar",
                "items" => later_cal_items.("ca-cal-2", "cal2")
              },
              "ca-cal-3" => %{
                "toolkit" => "googlecalendar",
                "app" => "Google Calendar",
                "items" => later_cal_items.("ca-cal-3", "cal3")
              },
              "ca-outlook" => %{
                "toolkit" => "outlook",
                "app" => "Outlook",
                "items" =>
                  for idx <- 1..80 do
                    %{
                      "item_key" => "outlook-mail-#{idx}",
                      "toolkit" => "outlook",
                      "app" => "Outlook",
                      "url" => "https://outlook.office.com/mail/id/m#{idx}",
                      "title" => "Unrelated Outlook email #{idx}",
                      "excerpt" => "Hello",
                      "prompt_context" => "",
                      "relationship" => "your_recent_inbox_and_upcoming_events",
                      "provider_ids" => %{},
                      "facts" => %{}
                    }
                  end
              }
            }
          },
          ["ca-cal", "ca-cal-2", "ca-cal-3", "ca-outlook"],
          SystemsClock.utc_now()
        )

      # Bounded SQL read filters by active meeting window and orders by start time ASC:
      # excludes 80 Outlook mail rows AND 80 day-after-tomorrow events from other calendars.
      calendar_rows =
        MemberSourceItems.current_calendar_items(
          profile.id,
          ~w(googlecalendar outlook),
          now_ms,
          24 * 60 * 60_000,
          40
        )

      assert length(calendar_rows) == 1
      assert hd(calendar_rows).toolkit == "googlecalendar"

      conn = request(:get, "/v1/comma/groups/#{group_id}/upcoming-meetings", session["token"])
      assert conn.status == 200
      body = Jason.decode!(conn.resp_body)
      assert body["calendar_connected"] == true
      assert [meeting] = body["meetings"]
      assert meeting["title"] == "AFK All-Hands Meeting"
      assert meeting["html_link"] == "https://calendar.google.com/event?eid=1"
      assert meeting["attendee_count"] == 14
      assert meeting["meeting_url"] == "https://meet.google.com/abc-defg-hij"
      assert meeting["meeting_platform"] == "google_meet"
      assert meeting["meet_code"] == "abc-defg-hij"
      assert meeting["organizer_self"] == true
      assert meeting["bot_eligible"] == true
    end
  end

  describe "stored-path attendees ingestion (provider -> source -> ingest -> bounded -> projection)" do
    defp google_stored_path(attendees, extra \\ %{}) do
      ev =
        Map.merge(
          %{
            "id" => "e1",
            "status" => "confirmed",
            "summary" => "Sync",
            "htmlLink" => "https://calendar.google.com/event?eid=1",
            "hangoutLink" => "https://meet.google.com/abc-defg-hij",
            "start" => %{"dateTime" => "2026-12-08T10:00:00Z"},
            "end" => %{"dateTime" => "2026-12-08T10:30:00Z"},
            "organizer" => %{"self" => true, "email" => "lin@example.com"},
            "attendees" => [
              %{"email" => "lin@example.com", "self" => true, "responseStatus" => "accepted"}
              | attendees
            ]
          },
          extra
        )

      request_fn = fn "GET", url, _ ->
        cond do
          String.ends_with?(url, "/calendars/primary") -> {:ok, %{"id" => "lin@example.com"}}
          String.contains?(url, "/events?") -> {:ok, %{"items" => [ev]}}
        end
      end

      {:ok, data, _} =
        RecommendationGoogleMemberSource.read("googlecalendar", request_fn, @now, [])

      run_stored_path("googlecalendar", data)
    end

    defp outlook_stored_path(attendees, join) do
      request_fn = fn "GET", url, _ ->
        cond do
          String.contains?(url, "?$select=id,mail,userPrincipalName") ->
            {:ok, %{"id" => "o", "mail" => "lin@example.com"}}

          String.contains?(url, "/calendarView?") ->
            {:ok,
             %{
               "value" => [
                 %{
                   "id" => "o1",
                   "subject" => "Sync",
                   "webLink" => "https://outlook.office.com/calendar/item/1",
                   "start" => %{"dateTime" => "2026-12-08T10:05:00", "timeZone" => "UTC"},
                   "end" => %{"dateTime" => "2026-12-08T10:35:00", "timeZone" => "UTC"},
                   "isCancelled" => false,
                   "organizer" => %{"emailAddress" => %{"address" => "lin@example.com"}},
                   "attendees" => attendees,
                   "onlineMeeting" => %{"joinUrl" => join}
                 }
               ]
             }}

          true ->
            {:ok, %{"value" => []}}
        end
      end

      {:ok, data, _} = RecommendationOutlookMemberSource.read(request_fn, @now)
      run_stored_path("outlook", data)
    end

    defp run_stored_path(toolkit, data) do
      [src] = data["items"]

      [item] =
        MemberSourceIngest.items([
          %{"sourceId" => "s", "toolkit" => toolkit, "appName" => "Cal", "data" => data}
        ])["s"]

      stored = MemberSourceItems.bounded(item)

      [meeting] =
        UpcomingMeetings.project_meetings(
          [struct(MemberSourceItem, stored)],
          @now_ms,
          86_400_000,
          20,
          self_email: "lin@example.com"
        )

      {src, item, stored, meeting}
    end

    defp ol_attendee(name, email, type \\ "required") do
      %{"type" => type, "emailAddress" => %{"name" => name, "address" => email}}
    end

    test "structured attendees reach the stored row" do
      {src, _, stored, _} =
        google_stored_path([%{"email" => "alex@example.com", "displayName" => "Alex"}])

      assert src["attendees"] == [%{"name" => "Alex", "email" => "alex@example.com"}]
      assert stored.facts["attendees"] == src["attendees"]
    end

    test "'Last, First' names stay one person (outlook)" do
      {src, _, _, meeting} =
        outlook_stored_path(
          [
            ol_attendee("Chen, Alex", "alex@example.com"),
            ol_attendee("Wu, Sam", "sam@example.com")
          ],
          "https://teams.microsoft.com/l/meetup-join/19%3ameeting"
        )

      assert meeting["attendee_count"] == 2
      assert meeting["attendees"] == src["attendees"]
    end

    test "four ordinary long addresses come out whole" do
      attendees =
        for {name, i} <-
              Enum.with_index([
                "Alexandria Montgomery",
                "Christopher Wellington",
                "Maximiliano Fernandez",
                "Persephone Blackwood"
              ]) do
          %{
            "displayName" => name,
            "email" =>
              String.downcase(String.replace(name, " ", ".")) <> "@engineering#{i}.example.com"
          }
        end

      {src, _, _, meeting} = google_stored_path(attendees)
      assert meeting["attendees"] == src["attendees"]
    end

    test "a long Teams link keeps attendees and link" do
      join =
        "https://teams.microsoft.com/l/meetup-join/19%3ameeting_" <>
          String.duplicate("Ab1", 30) <>
          "%40thread.v2/0?context=%7b%22Tid%22%3a%22" <>
          String.duplicate("0a", 18) <>
          "%22%2c%22Oid%22%3a%22" <> String.duplicate("1b", 18) <> "%22%7d"

      {src, _, _, meeting} =
        outlook_stored_path(
          for(
            i <- 1..4,
            do: ol_attendee("Person Number #{i}", "person.number#{i}@engineering.example.com")
          ),
          join
        )

      assert meeting["meeting_url"] == join
      assert meeting["attendees"] == src["attendees"]
    end

    test "outlook rooms are not people" do
      {_, _, _, meeting} =
        outlook_stored_path(
          [
            ol_attendee("Alex", "alex@example.com"),
            ol_attendee("Room 5F", "room5f@example.com", "resource")
          ],
          "https://teams.microsoft.com/l/meetup-join/19%3ameeting"
        )

      assert Enum.map(meeting["attendees"], & &1["email"]) == ["alex@example.com"]
    end

    test "adding attendees does not change the stored item fingerprint" do
      {_, item, stored, _} =
        google_stored_path([%{"email" => "alex@example.com", "displayName" => "Alex"}])

      without_attendees = update_in(item, ["facts"], &Map.delete(&1, "attendees"))
      assert MemberSourceItems.bounded(without_attendees).fingerprint == stored.fingerprint
    end

    test "meetingUrl survives the 1000-byte facts cap when attendees push past limit" do
      join =
        "https://teams.microsoft.com/l/meetup-join/19%3ameeting_" <>
          String.duplicate("Ab1", 30) <>
          "%40thread.v2/0?context=%7b%22Tid%22%3a%22" <>
          String.duplicate("0a", 18) <>
          "%22%2c%22Oid%22%3a%22" <> String.duplicate("1b", 18) <> "%22%7d"

      {src, item, _, _} =
        outlook_stored_path(
          for(
            i <- 1..4,
            do: ol_attendee("Person Number #{i}", "person.number#{i}@engineering.example.com")
          ),
          join
        )

      bounded = MemberSourceItems.bounded(put_in(item, ["facts", "attendees"], src["attendees"]))
      assert bounded.facts["meetingUrl"] == join
    end

    test "empty attendees are filtered before taking 4 and model_candidates strips attendees" do
      {src, _, _, meeting} =
        google_stored_path([
          %{"displayName" => "   ", "email" => ""},
          %{"displayName" => "A", "email" => "a@example.com"},
          %{"displayName" => "B", "email" => "b@example.com"},
          %{"displayName" => "C", "email" => "c@example.com"},
          %{"displayName" => "D", "email" => "d@example.com"},
          %{"displayName" => "E", "email" => "e@example.com"}
        ])

      assert length(src["attendees"]) == 4

      assert Enum.map(meeting["attendees"], & &1["email"]) == [
               "a@example.com",
               "b@example.com",
               "c@example.com",
               "d@example.com"
             ]

      [candidate] =
        RecommendationMemberSelection.model_candidates(%{
          member_candidates: [
            %{
              "id" => "ref-1",
              "source" => "src-1",
              "title" => "Sync",
              "excerpt" => "Sync",
              "facts" => %{
                "start" => %{"dateTime" => "2026-12-08T10:00:00Z"},
                "end" => %{"dateTime" => "2026-12-08T10:30:00Z"},
                "attendeesSummary" => "A <a@example.com>",
                "attendees" => src["attendees"]
              }
            }
          ],
          sources: %{"src-1" => %{"toolkit" => "googlecalendar"}},
          prepared_at: @now
        })

      refute Map.has_key?(candidate["facts"], "attendees")
      assert candidate["facts"]["attendeesSummary"] == "A <a@example.com>"
    end

    test "legacy attendeesSummary fallback handles 'Last, First' commas and 240-char truncation" do
      events = [
        %{
          "toolkit" => "outlook",
          "id" => "legacy-comma-trunc",
          "subject" => "Legacy",
          "start" => %{"dateTime" => "2026-12-08T10:00:00Z"},
          "end" => %{"dateTime" => "2026-12-08T10:30:00Z"},
          "attendeeCount" => 4,
          "attendeesSummary" =>
            "Chen, Alex <alex@example.com>, solo@example.com, Wu, Sam <sam@example.com>, Persephone Blackwood <"
        }
      ]

      [meeting] =
        UpcomingMeetings.project_meetings(events, @now_ms, 86_400_000, 20,
          self_email: "lin@example.com"
        )

      assert meeting["attendees"] == [
               %{"name" => "Chen, Alex", "email" => "alex@example.com"},
               %{"email" => "solo@example.com"},
               %{"name" => "Wu, Sam", "email" => "sam@example.com"}
             ]
    end

    for n <- 1..6 do
      test "a Teams meeting with #{n} people keeps the summary meeting prep reads" do
        join =
          "https://teams.microsoft.com/l/meetup-join/19%3ameeting_" <>
            String.duplicate("Ab1Z", 12) <>
            "%40thread.v2/0?context=%7b%22Tid%22%3a%2211111111-2222-3333-4444-555555555555%22%2c%22Oid%22%3a%2211111111-2222-3333-4444-666666666666%22%7d"

        names =
          Enum.take(
            [
              "Person One",
              "Chen, Alex",
              "Person Three",
              "Person Four",
              "Person Five",
              "Person Six"
            ],
            unquote(n)
          )

        attendees =
          for {name, i} <- Enum.with_index(names, 1) do
            ol_attendee(name, "person.number#{i}@engineering.example.com")
          end

        {_src, item, now, meeting} = outlook_stored_path(attendees, join)

        before =
          MemberSourceItems.bounded(update_in(item, ["facts"], &Map.delete(&1, "attendees")))

        assert now.facts["meetingUrl"] == join
        assert length(meeting["attendees"]) == min(unquote(n), 4)
        assert now.facts["attendeesSummary"] == before.facts["attendeesSummary"]
      end
    end
  end

  defp request(method, path, token) do
    conn(method, path)
    |> put_req_header("authorization", "Bearer " <> token)
    |> CommaWeb.Router.call(CommaWeb.Router.init([]))
  end

  defp insert_workspace(user_id, kind) do
    tenant = Ids.new_tenant_id()
    group = Ids.new_group_id(tenant)

    workspace =
      Repo.insert!(%Workspace{
        id: "wsp_um_#{kind}_#{SystemsRuntime.Proc.unique_integer([:positive])}",
        owner_user_id: user_id,
        kind: kind,
        salix_tenant_id: tenant,
        salix_group_id: group,
        group_generation: "um-test",
        salix_router_agent_id: Ids.new_agent_id(group),
        salix_worker_agent_id: Ids.new_agent_id(group),
        billing_owner_id: "um-test",
        name: "Test #{kind}",
        status: "active"
      })

    Repo.insert!(%WorkspaceMembership{
      workspace_id: workspace.id,
      user_id: user_id,
      role: "owner",
      status: "active"
    })

    workspace
  end
end
