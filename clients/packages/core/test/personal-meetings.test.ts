import { CoreClient, topicKey, type Topic } from "@comma/core-kernel/client";
import { describe, expect, it } from "vitest";
import type { MeetingRecorderValue, PersonalMeetingsValue } from "../src/contract.ts";
import {
  FakeHost,
  FakeMeetingMain,
  inProcessOpener,
  json,
  meetingFixture,
  offline,
  signedIn,
  startTestCore,
} from "../src/testing/index.ts";

const settingsPath = "/v1/comma/groups/grp_1/personal-meetings/settings";
const listPath = "/v1/comma/groups/grp_1/personal-meetings";
const joinPath = "/v1/comma/groups/grp_1/personal-meetings/join";

const defaultSettings = {
  enabled: true,
  bot_name: null,
  effective_bot_name: "Lin's Comma",
  caption_language: "auto",
  calendar_autojoin_mode: "off",
  prefer_local_when_desktop_active: true,
  retain_audio: true,
  max_duration_seconds: 10_800,
  max_active_meetings: 1,
  revision: 0,
};

function setup(
  workspaces: { id: string; group_id: string; name: string; kind?: string }[] = [
    { id: "wsp_1", group_id: "grp_1", name: "Personal", kind: "standard" },
  ],
  withMeetingMain = false
) {
  const host = new FakeHost();
  const meetingMain = withMeetingMain ? new FakeMeetingMain() : null;
  if (meetingMain) host.meeting = meetingMain;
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
  return { host, core, client, time: host.time!, api: host.api, watch, meetingMain };
}

describe("Personal cloud meeting bot", () => {
  it("reads settings and meetings independently: one failing does not hide the other", async () => {
    const t = setup();
    t.api.on("GET", settingsPath, offline());
    t.api.on("GET", listPath, {
      meetings: [
        {
          meeting_id: "mtg-1",
          group_id: "grp_1",
          provider: "comma",
          status: "ended",
          meet_url: "https://meet.google.com/abc-defg-hij",
          title: "Design Review",
          bot_name: "Lin's Comma",
          conversation_id: "conv-1",
        },
      ],
    });
    const shown = t.watch<PersonalMeetingsValue>({ topic: "personalMeetings" });
    await t.time.pass(100);
    expect(shown()).toMatchObject({
      workspace: "wsp_1",
      groupId: "grp_1",
      supported: true,
      settings: null,
      settingsError: true,
      meetingsError: false,
      meetings: [{ meetingId: "mtg-1", status: "ended", title: "Design Review" }],
    });
  });

  it("publishes supported: false without requests on team or guest workspaces", async () => {
    const t = setup([
      { id: "wsp_team", group_id: "grp_team", name: "Acme", kind: "team" },
      { id: "wsp_guest", group_id: "grp_guest", name: "Guest", kind: "guest" },
    ]);
    const teamShown = t.watch<PersonalMeetingsValue>({
      topic: "personalMeetings",
      prefer: "wsp_team",
    });
    const guestShown = t.watch<PersonalMeetingsValue>({
      topic: "personalMeetings",
      prefer: "wsp_guest",
    });
    await t.time.pass(100);
    expect(teamShown()).toMatchObject({
      workspace: "wsp_team",
      supported: false,
      settings: null,
      meetings: [],
    });
    expect(guestShown()).toMatchObject({
      workspace: "wsp_guest",
      supported: false,
      settings: null,
      meetings: [],
    });
    expect(
      t.api.requests.filter((r) => r.path.includes("personal-meetings"))
    ).toHaveLength(0);
  });

  it("joins, polls boundedly only while active, leaves, and updates settings", async () => {
    const t = setup();
    let activeStatus = "in_meeting";
    t.api.on("GET", settingsPath, defaultSettings);
    t.api.on("GET", listPath, () =>
      json(200, {
        meetings: [
          {
            meeting_id: "mtg-live",
            group_id: "grp_1",
            provider: "comma",
            status: activeStatus,
            meet_url: "https://meet.google.com/abc-defg-hij",
            title: "Weekly Sync",
            bot_name: "Lin's Comma",
            conversation_id: "conv-live",
          },
        ],
      })
    );
    t.api.on("POST", joinPath, {
      meeting_id: "mtg-live",
      group_id: "grp_1",
      provider: "comma",
      status: "joining",
      meet_url: "https://meet.google.com/abc-defg-hij",
      title: "Weekly Sync",
      bot_name: "Lin's Comma",
      conversation_id: "conv-live",
    });
    t.api.on("POST", "/v1/comma/groups/grp_1/personal-meetings/mtg-live/leave", () => {
      activeStatus = "ended";
      return json(200, { meeting_id: "mtg-live", status: "leaving" });
    });
    t.api.on("PUT", settingsPath, (req) => {
      const body = req.body as Record<string, unknown>;
      return json(200, {
        ...defaultSettings,
        bot_name: body.bot_name ?? null,
        effective_bot_name: (body.bot_name as string) || "Lin's Comma",
        retain_audio: body.retain_audio ?? true,
        revision: 1,
      });
    });

    const shown = t.watch<PersonalMeetingsValue>({ topic: "personalMeetings" });
    await t.time.pass(100);
    expect(shown().settings?.effectiveBotName).toBe("Lin's Comma");

    const listReadsBefore = t.api.seen("GET", listPath).length;
    await t.time.pass(5_100);
    expect(t.api.seen("GET", listPath).length).toBeGreaterThan(listReadsBefore);

    const leaveCall = t.client.call("personalMeetings.leave", {
      groupId: "grp_1",
      meetingId: "mtg-live",
    });
    await t.time.pass(100);
    await expect(leaveCall).resolves.toEqual({
      meetingId: "mtg-live",
      status: "leaving",
    });

    // One more poll tick sees "ended" and stops polling completely.
    await t.time.pass(5_100);
    expect(shown().meetings[0]?.status).toBe("ended");
    const listReadsAfterEnd = t.api.seen("GET", listPath).length;
    await t.time.pass(15_000);
    expect(t.api.seen("GET", listPath).length).toBe(listReadsAfterEnd);

    const saveCall = t.client.call("personalMeetings.updateSettings", {
      groupId: "grp_1",
      botName: "Lin Bot",
      retainAudio: false,
      revision: 0,
    });
    await t.time.pass(100);
    await expect(saveCall).resolves.toMatchObject({
      botName: "Lin Bot",
      effectiveBotName: "Lin Bot",
      retainAudio: false,
      revision: 1,
    });
    expect(shown().settings?.botName).toBe("Lin Bot");
  });

  it("sends calls' fields in the server's shape and rejects invalid ones before any request", async () => {
    const t = setup();
    t.api.on("GET", settingsPath, defaultSettings);
    t.api.on("GET", listPath, { meetings: [] });
    t.api.on("POST", joinPath, { meeting_id: "mtg-1", status: "joining" });
    t.api.on("PUT", settingsPath, { ...defaultSettings, revision: 1 });
    t.watch<PersonalMeetingsValue>({ topic: "personalMeetings" });
    await t.time.pass(100);

    const join = t.client.call("personalMeetings.join", {
      groupId: "grp_1",
      meetUrl: " https://meet.google.com/abc-defg-hij ",
      title: "  ",
      retainAudio: false,
    });
    const save = t.client.call("personalMeetings.updateSettings", {
      groupId: "grp_1",
      botName: null,
      calendarAutojoinMode: "organized_by_me",
      preferLocalWhenDesktopActive: false,
    });
    await t.time.pass(100);
    await join;
    await save;
    expect(t.api.seen("POST", joinPath).map((r) => r.body)).toEqual([
      { meet_url: "https://meet.google.com/abc-defg-hij", retain_audio: false },
    ]);
    expect(t.api.seen("PUT", settingsPath).map((r) => r.body)).toEqual([
      {
        bot_name: null,
        calendar_autojoin_mode: "organized_by_me",
        prefer_local_when_desktop_active: false,
      },
    ]);

    for (const [name, params] of [
      ["personalMeetings.join", { groupId: "grp_1", meetUrl: "  " }],
      ["personalMeetings.updateSettings", { groupId: "grp_1" }],
      [
        "personalMeetings.updateSettings",
        { groupId: "grp_1", botName: "a".repeat(61) },
      ],
      [
        "personalMeetings.updateSettings",
        { groupId: "grp_1", calendarAutojoinMode: "x" },
      ],
      ["personalMeetings.leave", { groupId: "grp_1" }],
    ] as const)
      await expect(t.client.call(name, params)).rejects.toBeTruthy();
    expect(t.api.seen("POST", joinPath)).toHaveLength(1);
    expect(t.api.seen("PUT", settingsPath)).toHaveLength(1);
  });

  it("refreshes the list instead of overwriting active status on already_in_meeting", async () => {
    const t = setup();
    t.api.on("GET", settingsPath, defaultSettings);
    t.api.on("GET", listPath, {
      meetings: [
        {
          meeting_id: "mtg-live",
          group_id: "grp_1",
          provider: "comma",
          status: "active",
          meet_url: "https://meet.google.com/abc-defg-hij",
          title: "Weekly Sync",
          bot_name: "Lin's Comma",
          conversation_id: "conv-live",
        },
      ],
    });
    t.api.on("POST", joinPath, {
      meeting_id: "mtg-live",
      provider: "comma",
      status: "already_in_meeting",
      task_id: "conv-live",
    });

    const shown = t.watch<PersonalMeetingsValue>({ topic: "personalMeetings" });
    await t.time.pass(100);
    expect(shown().meetings[0]?.status).toBe("in_meeting");
    const listReadsBefore = t.api.seen("GET", listPath).length;

    const joined = t.client.call("personalMeetings.join", {
      groupId: "grp_1",
      meetUrl: "https://meet.google.com/abc-defg-hij",
    });
    await t.time.pass(100);
    await expect(joined).resolves.toMatchObject({
      meetingId: "mtg-live",
      status: "in_meeting",
    });
    expect(shown().meetings[0]?.status).toBe("in_meeting");
    expect(t.api.seen("GET", listPath).length).toBeGreaterThan(listReadsBefore);
  });

  it("suppresses desktop auto-record when preferLocalWhenDesktopActive is false", async () => {
    const t = setup(undefined, true);
    let status = "in_meeting";
    t.api.on("GET", settingsPath, {
      ...defaultSettings,
      prefer_local_when_desktop_active: false,
    });
    t.api.on("GET", listPath, () =>
      json(200, {
        meetings: [
          {
            meeting_id: "mtg-cloud",
            group_id: "grp_1",
            provider: "comma",
            status,
            meet_url: "https://meet.google.com/abc-defg-hij",
            title: "Cloud Sync",
            bot_name: "Lin's Comma",
          },
        ],
      })
    );
    t.api.on("POST", "/v1/comma/groups/grp_1/personal-meetings/mtg-cloud/leave", () => {
      status = "ended";
      return json(200, { meeting_id: "mtg-cloud", status: "ended" });
    });

    const personal = t.watch<PersonalMeetingsValue>({ topic: "personalMeetings" });
    const recorder = t.watch<MeetingRecorderValue>({ topic: "meetingRecorder" });
    await t.time.pass(100);
    expect(personal().meetings[0]?.status).toBe("in_meeting");

    t.meetingMain!.emit({
      kind: "preferences",
      preferences: {
        meetingStartRecording: "auto",
        meetingHideRecorder: false,
        meetingSmartSummary: true,
      },
    });
    t.meetingMain!.emit({
      kind: "presence",
      state: { available: true, meetings: [meetingFixture.meeting], revision: 1 },
    });
    await t.time.pass(100);

    expect(recorder().phase).toBe("idle");
    expect(recorder().cloudBotActive).toBe(true);
    expect(t.meetingMain!.calls.filter((c) => c.op === "start")).toHaveLength(0);

    const left = t.client.call("personalMeetings.leave", {
      groupId: "grp_1",
      meetingId: "mtg-cloud",
    });
    await t.time.pass(100);
    await left;
    expect(recorder().cloudBotActive).toBeUndefined();
  });

  it("keeps desktop detection active when preferLocalWhenDesktopActive is on", async () => {
    const t = setup(undefined, true);
    t.api.on("GET", settingsPath, {
      ...defaultSettings,
      prefer_local_when_desktop_active: true,
    });
    t.api.on("GET", listPath, {
      meetings: [
        {
          meeting_id: "mtg-cloud",
          group_id: "grp_1",
          provider: "comma",
          status: "in_meeting",
          meet_url: "https://meet.google.com/abc-defg-hij",
          title: "Cloud Sync",
          bot_name: "Lin's Comma",
        },
      ],
    });

    t.watch<PersonalMeetingsValue>({ topic: "personalMeetings" });
    const recorder = t.watch<MeetingRecorderValue>({ topic: "meetingRecorder" });
    await t.time.pass(100);

    t.meetingMain!.emit({
      kind: "presence",
      state: { available: true, meetings: [meetingFixture.meeting], revision: 1 },
    });
    await t.time.pass(100);

    expect(recorder().cloudBotActive).toBeUndefined();
    expect(recorder().phase).toBe("detected");
  });

  it("maps SalixMeet wire payloads (task_id, numeric epoch timestamps, active/provisioning statuses, max_concurrency, autojoin enum)", async () => {
    const t = setup();
    t.api.on("GET", settingsPath, {
      bot_name: "Lin's Comma",
      effective_bot_name: "Lin's Comma",
      caption_language: "cmn-Hans-CN",
      calendar_autojoin_mode: "all_non_solo",
      prefer_local_when_desktop_active: true,
      retain_audio: true,
      max_duration_seconds: 10_800,
      max_concurrency: 2,
      revision: 3,
    });
    t.api.on("GET", listPath, {
      meetings: [
        {
          meeting_id: "mtg-salix-1",
          provider: "comma",
          status: "active",
          meet_url: "https://meet.google.com/abc-defg-hij",
          title: "Product Review",
          bot_name: "Lin's Comma",
          task_id: "cnv1_task_salix",
          start_at: 1_796_200_000,
          joined_at: 1_796_200_030,
          left_at: null,
        },
        {
          meeting_id: "mtg-salix-2",
          provider: "comma",
          status: "provisioning",
          meet_url: "https://meet.google.com/xyz-uvwx-rst",
          task_id: "cnv1_task_salix_2",
          start_at: 1_796_200_100,
        },
      ],
    });
    const shown = t.watch<PersonalMeetingsValue>({ topic: "personalMeetings" });
    await t.time.pass(100);

    expect(shown().settings).toMatchObject({
      calendarAutojoinMode: "all_non_solo",
      maxActiveMeetings: 2,
      revision: 3,
    });
    expect(shown().meetings).toEqual([
      expect.objectContaining({
        meetingId: "mtg-salix-1",
        status: "in_meeting",
        conversationId: "cnv1_task_salix",
        startedAt: new Date(1_796_200_030 * 1000).toISOString(),
        endedAt: null,
      }),
      expect.objectContaining({
        meetingId: "mtg-salix-2",
        status: "joining",
        conversationId: "cnv1_task_salix_2",
        startedAt: new Date(1_796_200_100 * 1000).toISOString(),
      }),
    ]);
  });

  it("suppresses desktop auto-record while bot is joining or in waiting_room, and releases suppression when it fails", async () => {
    const t = setup(undefined, true);
    let status = "joining";
    t.api.on("GET", settingsPath, {
      ...defaultSettings,
      prefer_local_when_desktop_active: false,
    });
    t.api.on("GET", listPath, () =>
      json(200, {
        meetings: [
          {
            meeting_id: "mtg-cloud-join",
            group_id: "grp_1",
            provider: "comma",
            status,
            meet_url: "https://meet.google.com/abc-defg-hij",
            title: "Cloud Join",
            bot_name: "Lin's Comma",
            error_reason: status === "failed" ? "admission_denied" : null,
          },
        ],
      })
    );

    const personal = t.watch<PersonalMeetingsValue>({ topic: "personalMeetings" });
    const recorder = t.watch<MeetingRecorderValue>({ topic: "meetingRecorder" });
    await t.time.pass(100);
    expect(personal().meetings[0]?.status).toBe("joining");

    t.meetingMain!.emit({
      kind: "presence",
      state: { available: true, meetings: [meetingFixture.meeting], revision: 1 },
    });
    await t.time.pass(100);

    expect(recorder().phase).toBe("idle");
    expect(recorder().cloudBotActive).toBe(true);

    status = "waiting_room";
    await t.time.pass(5_100);
    expect(personal().meetings[0]?.status).toBe("waiting_room");
    expect(recorder().cloudBotActive).toBe(true);

    status = "failed";
    await t.time.pass(5_100);
    expect(personal().meetings[0]?.status).toBe("failed");
    expect(personal().failedMeeting).toMatchObject({
      meetingId: "mtg-cloud-join",
      status: "failed",
      errorReason: "admission_denied",
    });
    expect(recorder().cloudBotActive).toBeUndefined();

    const dismissed = t.client.call("personalMeetings.dismissFailed", {
      meetingId: "mtg-cloud-join",
    });
    await t.time.pass(100);
    await dismissed;
    expect(personal().failedMeeting).toBeNull();
  });

  it("surfaces meetingsError after two consecutive active poll failures and clears on recovery", async () => {
    const t = setup();
    let failPolls = false;
    t.api.on("GET", settingsPath, defaultSettings);
    t.api.on("GET", listPath, () =>
      failPolls
        ? json(503, { error: "service_unavailable" })
        : json(200, {
            meetings: [
              {
                meeting_id: "mtg-poll",
                group_id: "grp_1",
                provider: "comma",
                status: "joining",
                meet_url: "https://meet.google.com/abc-defg-hij",
                title: "Poll Sync",
              },
            ],
          })
    );

    const shown = t.watch<PersonalMeetingsValue>({ topic: "personalMeetings" });
    await t.time.pass(100);
    expect(shown().meetingsError).toBe(false);

    failPolls = true;
    await t.time.pass(5_100);
    expect(shown().meetingsError).toBe(false);

    await t.time.pass(5_100);
    expect(shown().meetingsError).toBe(true);
    expect(shown().meetings[0]?.meetingId).toBe("mtg-poll");

    failPolls = false;
    await t.time.pass(5_100);
    expect(shown().meetingsError).toBe(false);
  });
});
