import { CoreClient, topicKey, type Topic } from "@comma/core-kernel/client";
import { describe, expect, it } from "vitest";
import type { UpcomingMeetingsValue } from "../src/contract.ts";
import {
  FakeHost,
  inProcessOpener,
  offline,
  signedIn,
  startTestCore,
} from "../src/testing/index.ts";

const upcomingPath = "/v1/comma/groups/grp_1/upcoming-meetings";

function setup(
  workspaces: { id: string; group_id: string; name: string; kind?: string }[] = [
    { id: "wsp_1", group_id: "grp_1", name: "Personal", kind: "standard" },
  ]
) {
  const host = new FakeHost();
  host.api.on("GET", "/v1/comma/workspaces", { data: workspaces });
  const core = startTestCore(host);
  const client = new CoreClient(inProcessOpener(core, host), {
    schedule: () => undefined,
  });
  const values = new Map<string, unknown>();
  const watch = <T>(topic: Topic) => {
    const k = topicKey(topic);
    client.subscribe(
      topic,
      (v) => values.set(k, v),
      () => undefined
    );
    return () => values.get(k) as T;
  };
  core.observeSession(signedIn());
  return { host, core, client, time: host.time!, api: host.api, watch };
}

describe("Upcoming calendar meetings", () => {
  it("loads upcoming meetings, tracks dismissed occurrences, and refreshes on demand", async () => {
    const t = setup();
    t.api.on("GET", upcomingPath, {
      calendar_connected: true,
      meetings: [
        {
          id: "gcal-1",
          title: "AFK All-Hands Meeting",
          start_at: "2026-12-08T10:00:00Z",
          end_at: "2026-12-08T10:30:00Z",
          attendee_count: 14,
          meeting_url: "https://meet.google.com/abc-defg-hij",
          meeting_platform: "google_meet",
          meet_code: "abc-defg-hij",
          html_link: "https://calendar.google.com/event?eid=1",
          source_toolkit: "googlecalendar",
          organizer_self: false,
          bot_eligible: true,
        },
      ],
    });

    const shown = t.watch<UpcomingMeetingsValue>({ topic: "upcomingMeetings" });
    await t.time.pass(100);

    expect(shown()).toMatchObject({
      workspace: "wsp_1",
      groupId: "grp_1",
      calendarConnected: true,
      error: false,
      dismissedKeys: [],
      meetings: [
        {
          id: "gcal-1",
          occurrenceKey: "gcal-1:2026-12-08T10:00:00Z",
          title: "AFK All-Hands Meeting",
          attendeeCount: 14,
          meetingUrl: "https://meet.google.com/abc-defg-hij",
          meetingPlatform: "google_meet",
          meetCode: "abc-defg-hij",
          botEligible: true,
        },
      ],
    });

    await t.client.call("upcomingMeetings.dismiss", {
      occurrenceKey: "gcal-1:2026-12-08T10:00:00Z",
    });
    await t.time.pass(100);
    expect(shown().dismissedKeys).toEqual(["gcal-1:2026-12-08T10:00:00Z"]);
  });

  it("skips guest workspaces without making HTTP requests", async () => {
    const t = setup([
      { id: "wsp_guest", group_id: "grp_guest", name: "Guest", kind: "guest" },
    ]);
    const shown = t.watch<UpcomingMeetingsValue>({
      topic: "upcomingMeetings",
      prefer: "wsp_guest",
    });
    await t.time.pass(100);
    expect(shown()).toMatchObject({
      workspace: "wsp_guest",
      calendarConnected: false,
      meetings: [],
      error: false,
    });
    expect(
      t.api.requests.filter((r) => r.path.includes("upcoming-meetings"))
    ).toHaveLength(0);
  });

  it("preserves prior meetings and sets error on transient fetch failure", async () => {
    const t = setup();
    t.api.on("GET", upcomingPath, {
      calendar_connected: true,
      meetings: [
        {
          id: "gcal-1",
          title: "Standup",
          start_at: "2026-12-08T10:00:00Z",
          end_at: "2026-12-08T10:30:00Z",
          attendee_count: 5,
          meeting_url: "https://meet.google.com/abc-defg-hij",
          meeting_platform: "google_meet",
          meet_code: "abc-defg-hij",
          source_toolkit: "googlecalendar",
          bot_eligible: true,
        },
      ],
    });

    const shown = t.watch<UpcomingMeetingsValue>({ topic: "upcomingMeetings" });
    await t.time.pass(100);
    expect(shown().meetings).toHaveLength(1);

    t.api.on("GET", upcomingPath, offline());
    await t.client.call("upcomingMeetings.refresh", {});
    await t.time.pass(100);
    expect(shown().error).toBe(true);
    expect(shown().meetings).toHaveLength(1);
  });

  it("maps optional attendees (capped at 4) and defaults to empty array when omitted", async () => {
    const t = setup();
    t.api.on("GET", upcomingPath, {
      calendar_connected: true,
      meetings: [
        {
          id: "gcal-att",
          title: "Design Review",
          start_at: "2026-12-08T10:00:00Z",
          end_at: "2026-12-08T10:30:00Z",
          attendee_count: 6,
          attendees: [
            { name: "Alice", email: "alice@example.com" },
            { name: "Bob", email: "bob@example.com" },
            { email: "carol@example.com" },
            { name: "Dave", email: "dave@example.com" },
            { name: "Eve", email: "eve@example.com" },
          ],
          source_toolkit: "googlecalendar",
        },
        {
          id: "gcal-legacy",
          title: "Legacy Payload",
          start_at: "2026-12-08T11:00:00Z",
          end_at: "2026-12-08T11:30:00Z",
          attendee_count: 2,
          source_toolkit: "googlecalendar",
        },
      ],
    });

    const shown = t.watch<UpcomingMeetingsValue>({ topic: "upcomingMeetings" });
    await t.time.pass(100);
    expect(shown().meetings).toHaveLength(2);
    expect(shown().meetings[0]!.attendeeCount).toBe(6);
    expect(shown().meetings[0]!.attendees).toEqual([
      { name: "Alice", email: "alice@example.com" },
      { name: "Bob", email: "bob@example.com" },
      { email: "carol@example.com" },
      { name: "Dave", email: "dave@example.com" },
    ]);
    expect(shown().meetings[1]!.attendees).toEqual([]);
  });
});
