import {
  act,
  cleanup,
  fireEvent,
  render,
  screen,
  waitFor,
} from "@testing-library/react";
import { afterEach, describe, expect, it, vi } from "vitest";
import type {
  MeetingRecorderValue,
  PersonalMeetingItem,
  PersonalMeetingsValue,
  ResolvedWorkspace,
  UpcomingMeetingItem,
  UpcomingMeetingsValue,
} from "@comma/core/contract";
import { CommaI18nProvider } from "@comma/i18n/react";
import { defaultCommaClientSettings } from "@comma/native-bridge";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import { testEpoch } from "@comma/test-utils/test-clock";
import { CommaWebClientSettingsProvider } from "../components/commaClientSettings";
import { MeetingRecorderHost } from "../components/MeetingRecorderHost";
import { UpcomingMeetingReminderCard } from "../components/meetings/UpcomingMeetingReminderCard";
import { UpcomingMeetingReminderHost } from "../components/meetings/UpcomingMeetingReminderHost";
import {
  filterUpcomingMeetingsForReminder,
  findDueUpcomingMeetingForBot,
  isLocalRecordingCoveredByReminder,
  isUpcomingMeetingDue,
} from "../components/meetings/useUpcomingMeetings";

afterEach(() => {
  cleanup();
});

function makeMeeting(
  overrides: Partial<UpcomingMeetingItem> = {}
): UpcomingMeetingItem {
  const startAt = new Date(testEpoch + 45_000).toISOString();
  const endAt = new Date(testEpoch + 30 * 60_000).toISOString();
  return {
    id: "gcal-1",
    occurrenceKey: `gcal-1:${startAt}`,
    title: "AFK All-Hands Meeting",
    startAt,
    endAt,
    attendeeCount: 14,
    meetingUrl: "https://meet.google.com/abc-defg-hij",
    meetingPlatform: "google_meet",
    meetCode: "abc-defg-hij",
    htmlLink: "https://calendar.google.com/event?eid=1",
    sourceToolkit: "googlecalendar",
    organizerSelf: false,
    botEligible: true,
    ...overrides,
  };
}

function makeBot(overrides: Partial<PersonalMeetingItem> = {}): PersonalMeetingItem {
  return {
    meetingId: "mtg-1",
    groupId: "grp_1",
    provider: "comma",
    status: "in_meeting",
    meetUrl: "https://meet.google.com/abc-defg-hij",
    meetCode: "abc-defg-hij",
    title: "AFK All-Hands Meeting",
    botName: "Lin's Comma",
    conversationId: "cnv1_task_1",
    startedAt: new Date(testEpoch).toISOString(),
    endedAt: null,
    errorReason: null,
    ...overrides,
  };
}

function renderCard(
  props: Partial<Parameters<typeof UpcomingMeetingReminderCard>[0]> = {}
) {
  const onJoinMeeting = vi.fn();
  const onDismiss = vi.fn();
  const onSendBot = vi.fn(async () => undefined);
  const onLeaveBot = vi.fn(async () => undefined);
  const onViewBotTask = vi.fn();
  const onStartLocalRecording = vi.fn();

  const view = render(
    <CommaI18nProvider locale="en">
      <UpcomingMeetingReminderCard
        meetings={[makeMeeting()]}
        nowMs={testEpoch}
        onJoinMeeting={onJoinMeeting}
        onDismiss={onDismiss}
        onSendBot={onSendBot}
        onLeaveBot={onLeaveBot}
        onViewBotTask={onViewBotTask}
        onStartLocalRecording={onStartLocalRecording}
        {...props}
      />
    </CommaI18nProvider>
  );

  return {
    ...view,
    onJoinMeeting,
    onDismiss,
    onSendBot,
    onLeaveBot,
    onViewBotTask,
    onStartLocalRecording,
  };
}

describe("UpcomingMeetingReminderCard", () => {
  it("renders title, countdown, attendee count, Join Google Meet button, and dismisses", () => {
    const meeting = makeMeeting();
    const { onJoinMeeting, onDismiss } = renderCard({ meetings: [meeting] });

    expect(screen.getByText("AFK All-Hands Meeting")).toBeTruthy();
    expect(screen.getByText("In < 1m • 14 people invited")).toBeTruthy();
    expect(document.querySelector('[data-provider-logo="google-meet"]')).toBeTruthy();
    expect(
      document.querySelector('[data-slot="upcoming-meeting-stack-peek"]')
    ).toBeNull();

    fireEvent.click(screen.getByRole("button", { name: "Join Google Meet" }));
    expect(onJoinMeeting).toHaveBeenCalledWith(meeting);

    fireEvent.click(screen.getByRole("button", { name: "Dismiss reminder" }));
    expect(onDismiss).toHaveBeenCalledWith(meeting);
  });

  it("cycles through stacked due meetings via the recessed peek card and keyboard", () => {
    const first = makeMeeting({
      id: "m1",
      title: "AFK All-Hands Meeting",
      meetingPlatform: "google_meet",
    });
    const second = makeMeeting({
      id: "m2",
      occurrenceKey: `m2:${new Date(testEpoch + 5 * 60_000).toISOString()}`,
      title: "Customer Sync",
      startAt: new Date(testEpoch + 5 * 60_000).toISOString(),
      attendeeCount: 3,
      meetingUrl: "https://zoom.us/j/123456789",
      meetingPlatform: "zoom",
      meetCode: null,
      botEligible: false,
    });
    const third = makeMeeting({
      id: "m3",
      occurrenceKey: `m3:${new Date(testEpoch + 10 * 60_000).toISOString()}`,
      title: "Design Review",
      startAt: new Date(testEpoch + 10 * 60_000).toISOString(),
      attendeeCount: 6,
      meetingUrl: "https://teams.microsoft.com/l/meetup-join/123",
      meetingPlatform: "teams",
      meetCode: null,
      botEligible: false,
    });

    renderCard({ meetings: [first, second, third] });

    expect(screen.queryByText("1 of 3")).toBeNull();
    expect(screen.getByText("AFK All-Hands Meeting")).toBeTruthy();
    expect(screen.getByText("+1")).toBeTruthy();

    const peek = screen.getByRole("button", {
      name: "Show next meeting: Customer Sync",
    });
    fireEvent.click(peek);

    expect(screen.getByText("Customer Sync")).toBeTruthy();
    expect(screen.getByText("In 5m • 3 people invited")).toBeTruthy();
    expect(screen.getByRole("button", { name: "Join Zoom" })).toBeTruthy();
    expect(document.querySelector('[data-provider-logo="zoom"]')).toBeTruthy();

    fireEvent.click(
      screen.getByRole("button", { name: "Show next meeting: Design Review" })
    );
    expect(screen.getByRole("button", { name: "Join Microsoft Teams" })).toBeTruthy();
    expect(
      document.querySelector('[data-provider-logo="microsoft-teams"]')
    ).toBeTruthy();

    // Wraps cleanly back to the first meeting.
    const wrapPeek = screen.getByRole("button", {
      name: "Show next meeting: AFK All-Hands Meeting",
    });
    fireEvent.keyDown(wrapPeek, { key: "ArrowRight" });
    expect(screen.getByText("AFK All-Hands Meeting")).toBeTruthy();
  });

  it("unifies cloud bot dispatch, local recording entry, and live cloud bot status", async () => {
    const meeting = makeMeeting();
    const { onSendBot, onStartLocalRecording, rerender, onLeaveBot, onViewBotTask } =
      renderCard({
        meetings: [meeting],
        botSupported: true,
        canRecordLocally: true,
      });

    fireEvent.click(screen.getByRole("button", { name: "Record locally" }));
    expect(onStartLocalRecording).toHaveBeenCalledTimes(1);

    const sendBtn = screen.getByRole("button", { name: "Have Comma Bot join" });
    fireEvent.click(sendBtn);
    await waitFor(() => expect(onSendBot).toHaveBeenCalledWith(meeting));

    const activeBot = makeBot({ meetUrl: meeting.meetingUrl, title: meeting.title });

    rerender(
      <CommaI18nProvider locale="en">
        <UpcomingMeetingReminderCard
          meetings={[meeting]}
          nowMs={testEpoch}
          botSupported
          canRecordLocally
          activeBotForMeeting={() => activeBot}
          onJoinMeeting={vi.fn()}
          onDismiss={vi.fn()}
          onSendBot={onSendBot}
          onLeaveBot={onLeaveBot}
          onViewBotTask={onViewBotTask}
          onStartLocalRecording={onStartLocalRecording}
        />
      </CommaI18nProvider>
    );

    expect(screen.getByText("Cloud bot recording")).toBeTruthy();
    expect(screen.queryByRole("button", { name: "Record locally" })).toBeNull();
    fireEvent.click(screen.getByRole("button", { name: "View task" }));
    expect(onViewBotTask).toHaveBeenCalledWith(activeBot);
    fireEvent.click(screen.getByRole("button", { name: "Leave" }));
    await waitFor(() => expect(onLeaveBot).toHaveBeenCalledWith("mtg-1"));
  });

  it("offers full-width Record locally on non-bot platforms and embeds live local recording controls", () => {
    const zoomMeeting = makeMeeting({
      id: "zoom-1",
      title: "Q4 Design Sync",
      meetingUrl: "https://zoom.us/j/123456789",
      meetingPlatform: "zoom",
      meetCode: null,
      botEligible: false,
    });
    const onPause = vi.fn();
    const onResume = vi.fn();
    const onStop = vi.fn();

    const { onStartLocalRecording, rerender } = renderCard({
      meetings: [zoomMeeting],
      botSupported: true,
      canRecordLocally: true,
    });

    expect(screen.queryByRole("button", { name: "Have Comma Bot join" })).toBeNull();
    fireEvent.click(screen.getByRole("button", { name: "Record locally" }));
    expect(onStartLocalRecording).toHaveBeenCalledTimes(1);

    rerender(
      <CommaI18nProvider locale="en">
        <UpcomingMeetingReminderCard
          meetings={[zoomMeeting]}
          nowMs={testEpoch}
          botSupported
          localRecording={{
            phase: "recording",
            level: 0.4,
            durationMs: 252_000,
            onPause,
            onResume,
            onStop,
          }}
          onJoinMeeting={vi.fn()}
          onDismiss={vi.fn()}
        />
      </CommaI18nProvider>
    );

    expect(
      document.querySelector('[data-slot="upcoming-meeting-local-recording"]')
    ).toBeTruthy();
    expect(screen.getByText("04:12")).toBeTruthy();
    expect(screen.queryByRole("button", { name: "Have Comma Bot join" })).toBeNull();
    fireEvent.click(screen.getByRole("button", { name: "Pause" }));
    expect(onPause).toHaveBeenCalledTimes(1);
    fireEvent.click(screen.getByRole("button", { name: "Stop recording" }));
    expect(onStop).toHaveBeenCalledTimes(1);
  });

  it("evaluates due window and deduplication helpers deterministically", () => {
    const started = makeMeeting({
      id: "started",
      startAt: new Date(testEpoch - 2 * 60_000).toISOString(),
      endAt: new Date(testEpoch + 28 * 60_000).toISOString(),
    });
    const dueSoon = makeMeeting({
      id: "soon",
      occurrenceKey: `soon:${new Date(testEpoch + 10 * 60_000).toISOString()}`,
      startAt: new Date(testEpoch + 10 * 60_000).toISOString(),
      endAt: new Date(testEpoch + 40 * 60_000).toISOString(),
    });
    const tooFar = makeMeeting({
      startAt: new Date(testEpoch + 30 * 60_000).toISOString(),
      endAt: new Date(testEpoch + 60 * 60_000).toISOString(),
    });
    const ended = makeMeeting({
      startAt: new Date(testEpoch - 60 * 60_000).toISOString(),
      endAt: new Date(testEpoch - 1_000).toISOString(),
    });

    expect(isUpcomingMeetingDue(dueSoon, testEpoch)).toBe(true);
    expect(isUpcomingMeetingDue(tooFar, testEpoch)).toBe(false);
    expect(isUpcomingMeetingDue(ended, testEpoch)).toBe(false);

    const activeBot = makeBot();
    const failedBot = makeBot({ status: "failed" });
    expect(findDueUpcomingMeetingForBot([started], activeBot, testEpoch)).toEqual(
      started
    );
    expect(findDueUpcomingMeetingForBot([started], failedBot, testEpoch)).toBeNull();
    expect(
      findDueUpcomingMeetingForBot([started], activeBot, testEpoch, true)
    ).toBeNull();

    expect(
      filterUpcomingMeetingsForReminder([started, dueSoon], testEpoch, true)
    ).toEqual([dueSoon]);
    const manualPresence = {
      key: "manual:1",
      kind: "manual" as const,
      name: "Manual Recording",
      bundleIdentifier: "surf.comma.desktop",
      processId: 0,
      since: testEpoch,
      status: "active" as const,
    };
    const nativePresence = {
      key: "native:zoom:1",
      kind: "native" as const,
      name: "Zoom Meeting",
      bundleIdentifier: "us.zoom.xos",
      processId: 101,
      since: testEpoch,
      status: "active" as const,
    };
    expect(
      isLocalRecordingCoveredByReminder([started], true, false, {
        meeting: manualPresence,
        occurrenceKey: started.occurrenceKey,
      })
    ).toBe(true);
    // Independent manual recording (no occurrenceKey on core snapshot) must NOT be hijacked.
    expect(
      isLocalRecordingCoveredByReminder([started], true, false, {
        meeting: manualPresence,
        occurrenceKey: undefined,
      })
    ).toBe(false);
    // Even with an occurrenceKey, a native detected call is never hijacked by a reminder card.
    expect(
      isLocalRecordingCoveredByReminder([started], true, false, {
        meeting: nativePresence,
        occurrenceKey: started.occurrenceKey,
      })
    ).toBe(false);
    expect(
      isLocalRecordingCoveredByReminder([started], true, true, {
        meeting: manualPresence,
        occurrenceKey: started.occurrenceKey,
      })
    ).toBe(false);
    expect(
      isLocalRecordingCoveredByReminder([], true, false, {
        meeting: manualPresence,
        occurrenceKey: started.occurrenceKey,
      })
    ).toBe(false);
  });

  it("suppresses duplicate PersonalMeetingBotBar and MeetingRecordingBlock while reminder covers them, then hands over on dismiss", async () => {
    const startAt = new Date(Date.now() + 60_000).toISOString();
    const endAt = new Date(Date.now() + 30 * 60_000).toISOString();
    const dueMeeting = makeMeeting({
      id: "gcal-live",
      occurrenceKey: `gcal-live:${startAt}`,
      startAt,
      endAt,
    });
    const workspace: ResolvedWorkspace = {
      status: "ready",
      workspace: {
        id: "wsp_standard",
        groupId: "grp_standard",
        name: "Personal",
        kind: "standard",
      },
    };
    let upcomingState: UpcomingMeetingsValue = {
      workspace: "wsp_standard",
      groupId: "grp_standard",
      calendarConnected: true,
      meetings: [dueMeeting],
      dismissedKeys: [],
      error: false,
    };
    let botState: PersonalMeetingsValue = {
      supported: true,
      workspace: "wsp_standard",
      groupId: "grp_standard",
      settings: null,
      meetings: [
        makeBot({ meetUrl: dueMeeting.meetingUrl, meetCode: dueMeeting.meetCode }),
      ],
      failedMeeting: null,
      settingsError: false,
      meetingsError: false,
    };
    let recorderState: MeetingRecorderValue = {
      clientVisible: true,
      phase: "idle",
      revision: 1,
      generation: 1,
      meeting: null,
      capture: {
        available: true,
        capped: false,
        channels: 2,
        durationMs: 0,
        level: 0.2,
        microphone: "on",
        permission: "granted",
        revision: 1,
        sampleRate: 48000,
        status: "idle",
      },
      saved: null,
    };

    const core = createScriptedCore({
      values: (topic) => {
        if (topic.topic === "workspace") return workspace;
        if (topic.topic === "upcomingMeetings") return upcomingState;
        if (topic.topic === "personalMeetings") return botState;
        if (topic.topic === "meetingRecorder") return recorderState;
        return undefined;
      },
      calls: (name) => {
        if (name === "upcomingMeetings.dismiss") {
          upcomingState = {
            ...upcomingState,
            dismissedKeys: [dueMeeting.occurrenceKey],
          };
          core.changed("upcomingMeetings");
          return null;
        }
        return null;
      },
    });

    render(
      core.wrap(
        <CommaI18nProvider locale="en">
          <CommaWebClientSettingsProvider
            initialSettings={{
              ...defaultCommaClientSettings,
              personalMeetingBotEnabled: true,
            }}
          >
            <MeetingRecorderHost />
            <UpcomingMeetingReminderHost />
          </CommaWebClientSettingsProvider>
        </CommaI18nProvider>
      )
    );

    // Cloud bot active + due meeting visible -> only the unified reminder card shows, no duplicate bot bar.
    await waitFor(() =>
      expect(screen.getByTestId("upcoming-meeting-reminder")).toBeTruthy()
    );
    expect(screen.getByText("Cloud bot recording")).toBeTruthy();
    expect(screen.queryByTestId("personal-meeting-bot-bar")).toBeNull();

    // External detected meeting (Zoom A): reminder card does NOT offer Record so it cannot start A.
    await act(async () => {
      botState = { ...botState, meetings: [] };
      recorderState = {
        ...recorderState,
        phase: "detected",
        revision: 2,
        meeting: {
          key: "native:zoom:a",
          kind: "native",
          name: "Zoom Meeting",
          bundleIdentifier: "us.zoom.xos",
          processId: 200,
          since: Date.now(),
          status: "active",
        },
      };
      core.changed("personalMeetings");
      core.changed("meetingRecorder");
    });

    await waitFor(() =>
      expect(screen.queryByRole("button", { name: "Record locally" })).toBeNull()
    );

    // External active recording whose window title contains the card title is NOT hijacked;
    // MeetingRecordingBlock keeps ownership.
    await act(async () => {
      recorderState = {
        ...recorderState,
        phase: "recording",
        revision: 3,
        meeting: {
          key: "browser:meet:ext",
          kind: "browser",
          name: "System AFK All-Hands Meeting",
          bundleIdentifier: "com.google.Chrome",
          processId: 201,
          since: Date.now(),
          status: "active",
        },
        capture: { ...recorderState.capture, status: "recording", durationMs: 45_000 },
      };
      core.changed("meetingRecorder");
    });

    await waitFor(() =>
      expect(
        document.querySelector('[data-slot="meeting-recording-block"]')
      ).toBeTruthy()
    );
    expect(
      document.querySelector('[data-slot="upcoming-meeting-local-recording"]')
    ).toBeNull();

    // Recording started explicitly from this reminder card (occurrenceKey stamped by core) embeds into the card and suppresses the duplicate block.
    await act(async () => {
      recorderState = {
        ...recorderState,
        revision: 4,
        occurrenceKey: dueMeeting.occurrenceKey,
        meeting: {
          key: "manual:card",
          kind: "manual",
          name: "Manual Recording",
          bundleIdentifier: "surf.comma.desktop",
          processId: 0,
          since: Date.now(),
          status: "active",
        },
        capture: { ...recorderState.capture, status: "recording", durationMs: 90_000 },
      };
      core.changed("meetingRecorder");
    });

    await waitFor(() =>
      expect(
        document.querySelector('[data-slot="upcoming-meeting-local-recording"]')
      ).toBeTruthy()
    );
    expect(document.querySelector('[data-slot="meeting-recording-block"]')).toBeNull();

    // Dismissing the reminder card hands recording smoothly back to MeetingRecordingBlock.
    fireEvent.click(screen.getByRole("button", { name: "Dismiss reminder" }));
    await waitFor(() =>
      expect(screen.queryByTestId("upcoming-meeting-reminder")).toBeNull()
    );
    await waitFor(() =>
      expect(
        document.querySelector('[data-slot="meeting-recording-block"]')
      ).toBeTruthy()
    );
  });
});
