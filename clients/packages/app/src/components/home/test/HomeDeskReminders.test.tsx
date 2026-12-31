import type {
  Collaboration,
  TaskRequestContact,
  UpcomingMeetingItem,
} from "@comma/core/contract";
import { CommaI18nProvider } from "@comma/i18n/react";
import { writeDocumentReducedMotion } from "@comma/ui/tokens";
import { shellOpenExternalInputSchema } from "@comma/native-bridge";
import type { RecommendationEnvelope } from "@comma/recommendation-contract";
import { act, fireEvent, render, screen, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { describe, expect, it, vi } from "vitest";
import type { TaskViewModel } from "../../tasks/useWorkspaceTasks";
import { buildHomeDeskReminders, HomeDeskReminders } from "../HomeDeskReminders";
import type { HomeReviewItem } from "../homeReviewModels";
import { createMemoryHomeLayout, homeLayoutKey } from "../spaces/homeLayoutAdapter";
import { homeBuiltinId } from "../spaces/homeLayoutModel";
import { writeWidgetDock, writeWidgetFocus } from "../spaces/widgetFocus";

const pluginInstall = vi.hoisted(() => ({ install: vi.fn() }));
vi.mock("../../plugins/pluginInstall", () => ({
  usePluginInstall: () => pluginInstall,
}));

const platform = vi.hoisted(() => ({ openExternalUrl: vi.fn() }));
vi.mock("../../../nativePlatformActions", async (importOriginal) => ({
  ...(await importOriginal<typeof import("../../../nativePlatformActions")>()),
  openNativePlatformExternalUrl: platform.openExternalUrl,
}));

function makeTask(overrides: Partial<TaskViewModel> = {}): TaskViewModel {
  return {
    activityStatus: "running",
    conversationId: "conv-task-1",
    groupId: "grp-1",
    id: "conv-task-1",
    messages: [],
    origin: undefined,
    statusBucket: "in_progress",
    title: "Follow up on desktop release",
    updatedAt: 1_700_000_000_000,
    workspaceId: "wsp-1",
    ...overrides,
  };
}

function makeReviewItem(overrides: Partial<HomeReviewItem> = {}): HomeReviewItem {
  return {
    body: { kind: "task_action", summary: "Details" },
    discussPrompt: "Discuss item",
    id: "routine:linear:1",
    kind: "routine",
    primaryAction: { kind: "start_task", label: "Start", prompt: "Handle COM-418" },
    snoozeKey: "linear:1",
    source: {
      appId: "linear",
      appName: "Linear",
      connectionId: "conn-linear",
      enabled: true,
      kind: "composio",
      label: "Linear",
    },
    sourceId: "conn-linear",
    sourceLabel: "Linear",
    sourceUrl: "https://linear.app/demo/issue/COM-418",
    title: "Triage COM-418 dark border contrast",
    ...overrides,
  };
}

function makeEnvelope(
  sources: RecommendationEnvelope["settings"]["sources"],
  summary: NonNullable<RecommendationEnvelope["snapshot"]>["summary"] = [
    { kind: "markdown", text: "Good afternoon." },
  ]
): RecommendationEnvelope {
  return {
    settings: {
      autoEnableNewSources: true,
      schedule: { enabled: true, hour: 8, minute: 0, timezone: "UTC" },
      sourceRevision: 1,
      sources,
      sourcesCheckedAt: "2026-12-07T02:00:00.000Z",
    },
    snapshot: {
      cards: [],
      generatedAt: 1_765_072_800_000,
      generation: 1,
      protocolVersion: 1,
      sourceRevision: 1,
      summary,
      templateCatalogVersion: 1,
      warnings: [],
    },
    state: "fresh",
  };
}

const loopNamed = (name: string) => screen.getByRole("listitem", { name });

describe("HomeDeskReminders", () => {
  it("shows the trailing New widget card when no third-party apps are authorized", () => {
    render(
      <CommaI18nProvider locale="en">
        <HomeDeskReminders
          envelope={makeEnvelope([])}
          items={[]}
          onAsk={vi.fn()}
          onConnectApps={vi.fn()}
          tasks={[]}
        />
      </CommaI18nProvider>
    );

    const add = screen.getByTestId("home-widget-new");
    expect(add).toBeVisible();
    expect(add).toHaveTextContent("New widget");
  });

  it("extracts chronologically sorted meetings and keeps only in-progress tasks in the left column without duplicating Decision Desk items", () => {
    const calendarSource = {
      appId: "googlecalendar",
      appName: "Google Calendar",
      connectionId: "conn-gcal",
      enabled: true,
      kind: "managed_oauth" as const,
      label: "Google Calendar",
    };
    const linearSource = {
      appId: "linear",
      appName: "Linear",
      connectionId: "conn-linear",
      enabled: true,
      kind: "composio" as const,
      label: "Linear",
    };

    const envelope = makeEnvelope(
      [calendarSource, linearSource],
      [
        { kind: "markdown", text: "Before " },
        {
          kind: "inline-link",
          link: {
            href: "https://calendar.google.com/calendar/event?eid=team-sync",
            label: "Design Critique",
            sourceId: "conn-gcal",
          },
        },
        { kind: "markdown", text: " at 4:30pm, review the launch list." },
      ]
    );

    const morningMeeting = makeReviewItem({
      id: "routine:gcal:standup",
      origin: {
        channel: "Room B",
        relationship: "invited_you",
      },
      source: calendarSource,
      sourceId: "conn-gcal",
      sourceLabel: "Google Calendar",
      sourceUrl: "https://calendar.google.com/calendar/event?eid=standup",
      title: "Product Weekly 10:30",
    });

    const linearDecision = makeReviewItem({
      id: "routine:linear:418",
      origin: { relationship: "assigned_to_you" },
      source: linearSource,
      title: "Finalize COM-418",
    });

    const olderRunningTask = makeTask({
      conversationId: "t-run-old",
      id: "t-run-old",
      statusBucket: "in_progress",
      title: "Verify release checklist",
      updatedAt: 200,
    });
    const newerRunningTask = makeTask({
      conversationId: "t-run-new",
      id: "t-run-new",
      latestAgentText: "Checking desktop motion logs",
      statusBucket: "in_progress",
      title: "Audit desktop animations",
      updatedAt: 400,
    });
    const reviewTask = makeTask({
      conversationId: "t-rev",
      id: "t-rev",
      statusBucket: "needs_review",
      title: "Approve weekly recap",
      updatedAt: 500,
    });

    const model = buildHomeDeskReminders({
      envelope,
      items: [morningMeeting, linearDecision],
      locale: "en",
      tasks: [olderRunningTask, newerRunningTask, reviewTask],
    });

    expect(model.hasCalendarSource).toBe(true);
    expect(model.meetings.map((m) => [m.timeLabel, m.title])).toEqual([
      ["10:30", "Product Weekly 10:30"],
      ["16:30", "Design Critique"],
    ]);
    // Only in_progress workspace Tasks appear here (newest first); needs_review
    // Tasks and Decision Desk items stay exclusively in the right column.
    expect(model.todos.map((t) => [t.kind, t.title, t.meta])).toEqual([
      ["workspace_task", "Audit desktop animations", "Checking desktop motion logs"],
      ["workspace_task", "Verify release checklist", undefined],
    ]);
  });

  it("invokes onOpenUrl for summary meetings and onOpenTask for running tasks", () => {
    const onFocusItem = vi.fn();
    const onOpenTask = vi.fn();
    const onOpenUrl = vi.fn();

    const gcal = {
      appId: "googlecalendar",
      appName: "Google Calendar",
      connectionId: "conn-gcal",
      enabled: true,
      kind: "managed_oauth" as const,
      label: "Google Calendar",
    };
    const linear = {
      appId: "linear",
      appName: "Linear",
      connectionId: "conn-linear",
      enabled: true,
      kind: "composio" as const,
      label: "Linear",
    };
    const runningTask = makeTask({
      conversationId: "t-run",
      id: "t-run",
      statusBucket: "in_progress",
      title: "Follow up on desktop release",
    });
    const reviewTask = makeTask({
      conversationId: "t-rev",
      id: "t-rev",
      statusBucket: "needs_review",
      title: "Approve weekly recap",
    });
    const linearItem = makeReviewItem({
      id: "routine:linear:418",
      source: linear,
      title: "Finalize COM-418",
    });
    const envelope = makeEnvelope(
      [gcal, linear],
      [
        {
          kind: "inline-link",
          link: {
            href: "https://calendar.google.com/calendar/event?eid=sync",
            label: "Launch Sync",
            sourceId: "conn-gcal",
          },
        },
        { kind: "markdown", text: " at 2pm" },
      ]
    );

    render(
      <CommaI18nProvider locale="en">
        <HomeDeskReminders
          envelope={envelope}
          items={[linearItem]}
          onFocusItem={onFocusItem}
          onOpenTask={onOpenTask}
          onOpenUrl={onOpenUrl}
          tasks={[runningTask, reviewTask]}
        />
      </CommaI18nProvider>
    );

    fireEvent.click(screen.getByText("Launch Sync"));
    expect(onOpenUrl).toHaveBeenCalledWith(
      "https://calendar.google.com/calendar/event?eid=sync",
      { sourceId: "conn-gcal" }
    );

    const todoRows = screen.getAllByTestId("fp-daily-todo-row");
    expect(todoRows).toHaveLength(1);
    expect(todoRows[0]).toHaveTextContent("Follow up on desktop release");
    fireEvent.click(todoRows[0]!);
    expect(onOpenTask).toHaveBeenCalledWith(runningTask);
    expect(onFocusItem).not.toHaveBeenCalled();
  });

  it("offers an inline calendar connect link when work apps are authorized without a calendar", () => {
    const onConnectApps = vi.fn();
    const linear = {
      appId: "linear",
      appName: "Linear",
      connectionId: "conn-linear",
      enabled: true,
      kind: "composio" as const,
      label: "Linear",
    };

    render(
      <CommaI18nProvider locale="en">
        <HomeDeskReminders
          envelope={makeEnvelope([linear])}
          items={[makeReviewItem()]}
          onConnectApps={onConnectApps}
          tasks={[]}
        />
      </CommaI18nProvider>
    );

    fireEvent.click(screen.getByTestId("fp-daily-connect-calendar"));
    expect(onConnectApps).toHaveBeenCalledTimes(1);
  });

  it("offers the calendars at the connect button, and installs the one picked in the workspace", async () => {
    pluginInstall.install.mockReset();
    const user = userEvent.setup();
    const onConnectApps = vi.fn();
    const linear = {
      appId: "linear",
      appName: "Linear",
      connectionId: "conn-linear",
      enabled: true,
      kind: "composio" as const,
      label: "Linear",
    };

    render(
      <CommaI18nProvider locale="en">
        <HomeDeskReminders
          envelope={makeEnvelope([linear])}
          items={[makeReviewItem()]}
          onConnectApps={onConnectApps}
          tasks={[]}
          workspaceId="wsp-1"
        />
      </CommaI18nProvider>
    );

    await user.click(screen.getByTestId("fp-daily-connect-calendar"));
    const menu = screen.getByRole("menu", { name: "Connect calendar for meetings" });
    expect(
      within(menu)
        .getAllByRole("menuitem")
        .map((item) => item.textContent)
    ).toEqual(["Google Calendar", "Outlook", "Don't see your mailbox?"]);
    await user.click(within(menu).getByRole("menuitem", { name: "Outlook" }));
    await user.click(screen.getByTestId("fp-daily-connect-calendar"));
    await user.click(screen.getByRole("menuitem", { name: "Google Calendar" }));

    expect(pluginInstall.install.mock.calls).toEqual([
      [{ pluginId: "outlook", workspaceId: "wsp-1" }],
      [{ pluginId: "google", workspaceId: "wsp-1" }],
    ]);
    expect(onConnectApps).not.toHaveBeenCalled();
  });

  it("writes to support from the mail app, from a template, when the mailbox is not listed", async () => {
    pluginInstall.install.mockReset();
    platform.openExternalUrl.mockReset();
    const user = userEvent.setup();

    render(
      <CommaI18nProvider locale="en">
        <HomeDeskReminders
          envelope={makeEnvelope([
            {
              appId: "linear",
              appName: "Linear",
              connectionId: "conn-linear",
              enabled: true,
              kind: "composio" as const,
              label: "Linear",
            },
          ])}
          items={[makeReviewItem()]}
          onConnectApps={vi.fn()}
          tasks={[]}
          workspaceId="wsp-1"
        />
      </CommaI18nProvider>
    );

    await user.click(screen.getByTestId("fp-daily-connect-calendar"));
    await user.click(screen.getByRole("menuitem", { name: "Don't see your mailbox?" }));

    expect(platform.openExternalUrl).toHaveBeenCalledTimes(1);
    const url = new URL(String(platform.openExternalUrl.mock.calls[0]?.[0]));
    expect(url.protocol).toBe("mailto:");
    expect(url.pathname).toBe("support@cue.surf");
    expect(url.searchParams.get("subject")).toBe("Please support my mailbox in Comma");
    expect(url.searchParams.get("body")).toContain("Mailbox or calendar I use");
    // The desktop app opens only what its bridge admits.
    expect(
      shellOpenExternalInputSchema.safeParse({
        url: platform.openExternalUrl.mock.calls[0]?.[0],
      }).success
    ).toBe(true);
    expect(pluginInstall.install).not.toHaveBeenCalled();
  });

  it("hides the empty meetings section in a team workspace (no personal briefing or connect-apps CTA) while showing in-progress team tasks", () => {
    const teamTask = makeTask({
      conversationId: "team-task-1",
      id: "team-task-1",
      statusBucket: "in_progress",
      title: "Draft Q4 team release notes",
    });

    render(
      <CommaI18nProvider locale="en">
        <HomeDeskReminders items={[]} tasks={[teamTask]} />
      </CommaI18nProvider>
    );

    expect(screen.queryByTestId("fp-daily-meetings")).toBeNull();
    expect(screen.getByTestId("fp-daily-todos")).toHaveTextContent(
      "Draft Q4 team release notes"
    );
  });

  it("filters out meetings from other local days, parses spaced 12-hour PM times, and prefers explicit text time over occurredAt", () => {
    const calendarSource = {
      appId: "googlecalendar",
      appName: "Google Calendar",
      connectionId: "conn-gcal",
      enabled: true,
      kind: "managed_oauth" as const,
      label: "Google Calendar",
    };
    const todayNoon = new Date(2026, 11, 8, 12, 0, 0).getTime();
    const lastWeekMeetingTime = new Date(2026, 11, 1, 10, 0, 0).getTime();
    const todayUpdatedAt = new Date(2026, 11, 8, 8, 15, 0).getTime();
    const todayTimestampOnly = new Date(2026, 11, 8, 14, 0, 0).getTime();

    const lastWeekMeeting = makeReviewItem({
      id: "routine:gcal:last-week",
      origin: { occurredAt: lastWeekMeetingTime, relationship: "invited_you" },
      source: calendarSource,
      sourceId: "conn-gcal",
      sourceLabel: "Google Calendar",
      sourceUrl: "https://calendar.google.com/calendar/event?eid=last-week",
      title: "Last Week Retro",
    });
    const pmSpacedMeeting = makeReviewItem({
      id: "routine:gcal:pm-spaced",
      origin: { occurredAt: todayUpdatedAt, relationship: "invited_you" },
      source: calendarSource,
      sourceId: "conn-gcal",
      sourceLabel: "Google Calendar",
      sourceUrl: "https://calendar.google.com/calendar/event?eid=pm-spaced",
      title: "Meet at 3:30 PM",
    });
    const timestampMeeting = makeReviewItem({
      id: "routine:gcal:timestamp",
      origin: { occurredAt: todayTimestampOnly, relationship: "invited_you" },
      source: calendarSource,
      sourceId: "conn-gcal",
      sourceLabel: "Google Calendar",
      sourceUrl: "https://calendar.google.com/calendar/event?eid=timestamp",
      title: "Architecture Review",
    });

    const model = buildHomeDeskReminders({
      envelope: makeEnvelope([calendarSource]),
      items: [lastWeekMeeting, pmSpacedMeeting, timestampMeeting],
      locale: "en",
      nowMs: todayNoon,
      tasks: [],
    });

    expect(model.meetings.map((m) => [m.timeLabel, m.title])).toEqual([
      ["14:00", "Architecture Review"],
      ["15:30", "Meet at 3:30 PM"],
    ]);
  });

  it("includes today's direct calendar meetings from Google Calendar and Outlook without a briefing snapshot, keeps distinct occurrences, and omits ambiguous sourceId", () => {
    const todayNoon = new Date(2026, 11, 9, 10, 0, 0).getTime();
    const gcalStart1 = new Date(2026, 11, 9, 10, 0, 0).toISOString();
    const gcalEnd1 = new Date(2026, 11, 9, 10, 30, 0).toISOString();
    const gcalStart2 = new Date(2026, 11, 9, 14, 0, 0).toISOString();
    const gcalEnd2 = new Date(2026, 11, 9, 14, 30, 0).toISOString();
    const outlookStart = new Date(2026, 11, 9, 16, 0, 0).toISOString();
    const outlookEnd = new Date(2026, 11, 9, 16, 30, 0).toISOString();
    const tomorrowStart = new Date(2026, 11, 10, 9, 0, 0).toISOString();
    const tomorrowEnd = new Date(2026, 11, 10, 10, 0, 0).toISOString();

    const upcoming: UpcomingMeetingItem[] = [
      {
        attendeeCount: 5,
        botEligible: true,
        endAt: gcalEnd1,
        htmlLink: "https://calendar.google.com/event?eid=tdm-am",
        id: "evt-tdm-1",
        meetCode: "tga-erpk-kdp",
        meetingPlatform: "google_meet",
        meetingUrl: "https://meet.google.com/tga-erpk-kdp",
        occurrenceKey: `evt-tdm-1:${gcalStart1}`,
        organizerSelf: false,
        sourceToolkit: "googlecalendar",
        startAt: gcalStart1,
        title: "Technical Design Meeting",
      },
      {
        // Same title AND same recurring Meet room at a different time today: must not collapse.
        attendeeCount: 5,
        botEligible: true,
        endAt: gcalEnd2,
        htmlLink: "https://calendar.google.com/event?eid=tdm-pm",
        id: "evt-tdm-2",
        meetCode: "tga-erpk-kdp",
        meetingPlatform: "google_meet",
        meetingUrl: "https://meet.google.com/tga-erpk-kdp",
        occurrenceKey: `evt-tdm-2:${gcalStart2}`,
        organizerSelf: false,
        sourceToolkit: "googlecalendar",
        startAt: gcalStart2,
        title: "Technical Design Meeting",
      },
      {
        attendeeCount: 2,
        botEligible: false,
        endAt: outlookEnd,
        htmlLink: "https://outlook.office.com/calendar/item/2",
        id: "evt-outlook",
        meetCode: null,
        meetingPlatform: "teams",
        meetingUrl: null,
        occurrenceKey: `evt-outlook:${outlookStart}`,
        organizerSelf: true,
        sourceToolkit: "outlook",
        startAt: outlookStart,
        title: "Customer Sync",
      },
      {
        attendeeCount: 3,
        botEligible: true,
        endAt: tomorrowEnd,
        htmlLink: "https://calendar.google.com/event?eid=tomorrow",
        id: "evt-tomorrow",
        meetCode: "abc-defg-hij",
        meetingPlatform: "google_meet",
        meetingUrl: "https://meet.google.com/abc-defg-hij",
        occurrenceKey: `evt-tomorrow:${tomorrowStart}`,
        organizerSelf: false,
        sourceToolkit: "googlecalendar",
        startAt: tomorrowStart,
        title: "Tomorrow Standup",
      },
    ];

    const duplicateBriefingItem = makeReviewItem({
      id: "routine:gcal:tdm",
      origin: { occurredAt: Date.parse(gcalStart1), relationship: "invited_you" },
      source: {
        appId: "googlecalendar",
        appName: "Google Calendar",
        connectionId: "conn-gcal",
        enabled: true,
        kind: "composio",
        label: "Google Calendar",
      },
      sourceId: "conn-gcal",
      sourceLabel: "Google Calendar",
      sourceUrl: "https://calendar.google.com/event?eid=tdm-am",
      title: "Technical Design Meeting",
    });

    const multiOutlookEnvelope = makeEnvelope([
      {
        appId: "googlecalendar",
        appName: "Google Calendar",
        connectionId: "conn-gcal-1",
        enabled: true,
        kind: "composio",
        label: "Google Calendar",
      },
      {
        appId: "outlook",
        appName: "Microsoft Outlook",
        connectionId: "conn-outlook-a",
        enabled: true,
        kind: "composio",
        label: "Outlook A",
      },
      {
        appId: "outlook",
        appName: "Microsoft Outlook",
        connectionId: "conn-outlook-b",
        enabled: true,
        kind: "composio",
        label: "Outlook B",
      },
    ]);

    const model = buildHomeDeskReminders({
      calendarConnected: true,
      envelope: multiOutlookEnvelope,
      items: [duplicateBriefingItem],
      locale: "en",
      nowMs: todayNoon,
      tasks: [],
      upcomingMeetings: upcoming,
    });

    expect(model.hasCalendarSource).toBe(true);
    expect(
      model.meetings.map((m) => [m.timeLabel, m.title, m.meta, m.href, m.sourceId])
    ).toEqual([
      [
        "10:00",
        "Technical Design Meeting",
        "Google Meet",
        "https://meet.google.com/tga-erpk-kdp",
        "conn-gcal-1",
      ],
      [
        "14:00",
        "Technical Design Meeting",
        "Google Meet",
        "https://meet.google.com/tga-erpk-kdp",
        "conn-gcal-1",
      ],
      [
        "16:00",
        "Customer Sync",
        "Teams",
        "https://outlook.office.com/calendar/item/2",
        undefined,
      ],
    ]);

    // When no envelope sources exist yet, sourceId is omitted rather than passing a synthetic ID.
    const coldModel = buildHomeDeskReminders({
      calendarConnected: true,
      envelope: undefined,
      items: [],
      locale: "en",
      nowMs: todayNoon,
      tasks: [],
      upcomingMeetings: [upcoming[2]!],
    });
    expect(coldModel.meetings[0]?.sourceId).toBeUndefined();
  });

  it("deduplicates a rescheduled meeting by its event detail link so stale briefing times are dropped", () => {
    const todayNoon = new Date(2026, 11, 9, 10, 0, 0).getTime();
    const staleStartMs = new Date(2026, 11, 9, 14, 0, 0).getTime();
    const movedStart = new Date(2026, 11, 9, 15, 0, 0).toISOString();
    const movedEnd = new Date(2026, 11, 9, 15, 30, 0).toISOString();

    const movedDirect: UpcomingMeetingItem = {
      attendeeCount: 3,
      botEligible: true,
      endAt: movedEnd,
      htmlLink: "https://calendar.google.com/event?eid=rescheduled-1",
      id: "evt-rescheduled",
      meetCode: "tga-erpk-kdp",
      meetingPlatform: "google_meet",
      meetingUrl: "https://meet.google.com/tga-erpk-kdp",
      occurrenceKey: `evt-rescheduled:${movedStart}`,
      organizerSelf: false,
      sourceToolkit: "googlecalendar",
      startAt: movedStart,
      title: "Design Sync",
    };

    const staleBriefingItem = makeReviewItem({
      id: "routine:gcal:rescheduled",
      origin: { occurredAt: staleStartMs, relationship: "invited_you" },
      source: {
        appId: "googlecalendar",
        appName: "Google Calendar",
        connectionId: "conn-gcal",
        enabled: true,
        kind: "composio",
        label: "Google Calendar",
      },
      sourceId: "conn-gcal",
      sourceLabel: "Google Calendar",
      sourceUrl: "https://calendar.google.com/event?eid=rescheduled-1",
      title: "Design Sync",
    });

    const model = buildHomeDeskReminders({
      calendarConnected: true,
      envelope: undefined,
      items: [staleBriefingItem],
      locale: "en",
      nowMs: todayNoon,
      tasks: [],
      upcomingMeetings: [movedDirect],
    });

    expect(model.meetings.map((m) => [m.timeLabel, m.title])).toEqual([
      ["15:00", "Design Sync"],
    ]);

    // When the same event moves to tomorrow (still inside the 24h upcoming window),
    // today's stale briefing row is dropped as well.
    const movedTomorrow: UpcomingMeetingItem = {
      ...movedDirect,
      endAt: new Date(2026, 11, 10, 9, 30, 0).toISOString(),
      occurrenceKey: `evt-rescheduled:${new Date(2026, 11, 10, 9, 0, 0).toISOString()}`,
      startAt: new Date(2026, 11, 10, 9, 0, 0).toISOString(),
    };
    const crossDayModel = buildHomeDeskReminders({
      calendarConnected: true,
      envelope: undefined,
      items: [staleBriefingItem],
      locale: "en",
      nowMs: todayNoon,
      tasks: [],
      upcomingMeetings: [movedTomorrow],
    });
    expect(crossDayModel.meetings).toEqual([]);
  });

  it("stays quiet while upcomingMeetings is loading or errored and shows the New widget card when empty", () => {
    const calendarSource = {
      appId: "googlecalendar",
      appName: "Google Calendar",
      connectionId: "conn-gcal",
      enabled: true,
      kind: "composio" as const,
      label: "Google Calendar",
    };

    const { rerender } = render(
      <CommaI18nProvider locale="en">
        <HomeDeskReminders
          calendarConnected
          envelope={makeEnvelope([calendarSource])}
          items={[]}
          onAsk={vi.fn()}
          tasks={[]}
          upcomingMeetings={[]}
          upcomingMeetingsError
        />
      </CommaI18nProvider>
    );
    expect(screen.queryByTestId("fp-daily-meetings")).toBeNull();
    expect(screen.queryByTestId("fp-daily-todos")).toBeNull();
    expect(screen.queryByTestId("fp-daily-loop")).toBeNull();
    expect(screen.queryByTestId("fp-daily-collabs")).toBeNull();

    rerender(
      <CommaI18nProvider locale="en">
        <HomeDeskReminders
          calendarConnected
          envelope={makeEnvelope([calendarSource])}
          items={[]}
          onAsk={vi.fn()}
          tasks={[]}
          upcomingMeetings={[]}
          upcomingMeetingsLoading
        />
      </CommaI18nProvider>
    );
    expect(screen.queryByTestId("fp-daily-meetings")).toBeNull();

    rerender(
      <CommaI18nProvider locale="en">
        <HomeDeskReminders
          calendarConnected
          envelope={makeEnvelope([calendarSource])}
          items={[]}
          onAsk={vi.fn()}
          tasks={[]}
          upcomingMeetings={[]}
        />
      </CommaI18nProvider>
    );
    expect(screen.queryByTestId("fp-daily-meetings")).toBeNull();
    expect(screen.queryByTestId("fp-daily-todos")).toBeNull();
    expect(screen.queryByTestId("fp-daily-loop")).toBeNull();
    expect(screen.queryByTestId("fp-daily-collabs")).toBeNull();
    expect(screen.getByTestId("home-widget-new")).toHaveTextContent("New widget");
  });

  it("omits empty sections when only Scheduled & Loops has items", () => {
    const calendarSource = {
      appId: "googlecalendar",
      appName: "Google Calendar",
      connectionId: "conn-gcal",
      enabled: true,
      kind: "composio" as const,
      label: "Google Calendar",
    };
    const dailyLoop = makeTask({
      conversationId: "t-loop-daily",
      id: "t-loop-daily",
      loopStanding: {
        kind: "scheduled",
        text: "Every day at 8:00 AM",
      },
      statusBucket: "loops",
      title: "Daily 8am: PR status briefing",
      updatedAt: 500,
    });

    render(
      <CommaI18nProvider locale="en">
        <HomeDeskReminders
          calendarConnected
          envelope={makeEnvelope([calendarSource])}
          items={[]}
          onConnectApps={vi.fn()}
          peopleEnabled
          tasks={[dailyLoop]}
          upcomingMeetings={[]}
        />
      </CommaI18nProvider>
    );

    expect(screen.queryByTestId("fp-daily-meetings")).toBeNull();
    expect(screen.queryByTestId("fp-daily-todos")).toBeNull();
    expect(screen.queryByTestId("fp-daily-collabs")).toBeNull();
    expect(screen.queryByTestId("fp-daily-all-clear")).toBeNull();
    expect(
      screen.getByRole("listitem", { name: "Daily 8am: PR status briefing" })
    ).toContainElement(screen.getByTestId("fp-daily-loop"));
  });

  it("gives scheduled and event-triggered loop tasks a widget each, with how it stands, and opens them on click", () => {
    const onOpenTask = vi.fn();
    const scheduledTask = makeTask({
      conversationId: "t-loop-cron",
      id: "t-loop-cron",
      loopStanding: {
        kind: "scheduled",
        text: "Every weekday at 9:00 AM",
        title: "Every weekday at 9:00 AM · China Standard Time",
      },
      statusBucket: "loops",
      title: "Morning PR triage digest",
      updatedAt: 300,
    });
    const watchingTask = makeTask({
      activityStatus: "idle",
      conversationId: "t-loop-watch",
      id: "t-loop-watch",
      loopStanding: {
        kind: "event_triggered",
        text: "On new GitHub issues",
      },
      statusBucket: "loops",
      title: "Watch production crash alerts",
      updatedAt: 500,
    });
    const pausedTask = makeTask({
      conversationId: "t-loop-paused",
      id: "t-loop-paused",
      loopStanding: {
        kind: "scheduled",
        text: "Every hour at :00",
      },
      loopStop: {
        failed: false,
        text: "Paused until you reply",
      },
      statusBucket: "loops",
      title: "Weekly billing check",
      updatedAt: 400,
    });
    const runningTask = makeTask({
      conversationId: "t-run",
      id: "t-run",
      statusBucket: "in_progress",
      title: "Ship release notes",
      updatedAt: 600,
    });

    const model = buildHomeDeskReminders({
      items: [],
      locale: "en",
      tasks: [scheduledTask, watchingTask, pausedTask, runningTask],
    });
    expect(model.todos.map((t) => t.title)).toEqual(["Ship release notes"]);
    expect(model.loops.map((l) => [l.title, l.meta, l.metaTitle])).toEqual([
      ["Watch production crash alerts", "On new GitHub issues", undefined],
      ["Weekly billing check", "Paused until you reply", undefined],
      [
        "Morning PR triage digest",
        "Every weekday at 9:00 AM",
        "Every weekday at 9:00 AM · China Standard Time",
      ],
    ]);

    render(
      <CommaI18nProvider locale="en">
        <HomeDeskReminders
          items={[]}
          onOpenTask={onOpenTask}
          tasks={[scheduledTask, watchingTask, pausedTask]}
        />
      </CommaI18nProvider>
    );

    expect(screen.getAllByTestId("fp-daily-loop")).toHaveLength(3);
    expect(loopNamed("Watch production crash alerts")).toHaveTextContent(
      "On new GitHub issues"
    );
    expect(loopNamed("Weekly billing check")).toHaveTextContent(
      "Paused until you reply"
    );
    fireEvent.click(screen.getByRole("button", { name: "Morning PR triage digest" }));
    expect(onOpenTask).toHaveBeenCalledWith(scheduledTask);
  });

  it("shows hosted active collaborations and member/invited collaborations under Collaborations, disjoint from In progress", () => {
    const onOpenTask = vi.fn();
    const onOpenCollaboration = vi.fn();
    const people: TaskRequestContact[] = [
      {
        avatar: null,
        email: "alice@example.com",
        id: "u-alice",
        lastAt: null,
        lastTitle: null,
        name: "Alice",
        receives: [],
        sends: null,
        waiting: null,
      },
      {
        avatar: null,
        email: "bob@example.com",
        id: "u-bob",
        lastAt: null,
        lastTitle: null,
        name: "Bob",
        receives: [],
        sends: null,
        waiting: null,
      },
    ];
    const regularRunning = makeTask({
      conversationId: "t-regular",
      id: "t-regular",
      statusBucket: "in_progress",
      title: "Regular solo task",
      updatedAt: 500,
    });
    const hostedRunning = makeTask({
      conversationId: "t-collab-run",
      id: "t-collab-run",
      latestAgentText: "Syncing slides",
      statusBucket: "in_progress",
      title: "Launch deck together",
      together: ["u-me", "u-alice"],
      updatedAt: 900,
    });
    const hostedReview = makeTask({
      conversationId: "t-collab-review",
      id: "t-collab-review",
      statusBucket: "needs_review",
      title: "Q4 pricing brainstorm",
      together: ["u-bob"],
      updatedAt: 700,
    });
    const hostedDone = makeTask({
      conversationId: "t-collab-done",
      id: "t-collab-done",
      statusBucket: "done",
      title: "Finished collab",
      together: ["u-alice"],
      updatedAt: 950,
    });
    const invitedCollab: Collaboration = {
      host: { email: "bob@example.com", id: "u-bob", name: "Bob" },
      id: "c-invited",
      invited_at: 400,
      members: [],
      status: "invited",
      task: { group_id: "g-bob", id: "t-invited", workspace_id: "w-bob" },
      title: "Review onboarding copy",
    };
    const activeMemberCollab: Collaboration = {
      host: { email: "alice@example.com", id: "u-alice", name: "Alice" },
      id: "c-active",
      invited_at: 800,
      members: [
        {
          person: { email: "me@example.com", id: "u-me", name: "Me" },
          status: "active",
        },
        {
          person: { email: "bob@example.com", id: "u-bob", name: "Bob" },
          status: "active",
        },
      ],
      status: "active",
      task: { group_id: "g-alice", id: "t-member-active", workspace_id: "w-alice" },
      title: "Mobile release checklist",
    };
    const duplicateHostedCollab: Collaboration = {
      host: { email: "me@example.com", id: "u-me", name: "Me" },
      id: "c-dup",
      invited_at: 850,
      members: [],
      status: "active",
      task: { group_id: "grp-1", id: "t-collab-run", workspace_id: "wsp-1" },
      title: "Launch deck together",
    };

    const model = buildHomeDeskReminders({
      collaborations: [activeMemberCollab, invitedCollab, duplicateHostedCollab],
      currentUserId: "u-me",
      items: [],
      locale: "en",
      people,
      tasks: [regularRunning, hostedRunning, hostedReview, hostedDone],
    });

    expect(model.todos.map((t) => t.title)).toEqual(["Regular solo task"]);
    expect(model.collaborations.map((c) => [c.title, c.status, c.meta])).toEqual([
      ["Review onboarding copy", "invited", "Bob invited you"],
      ["Mobile release checklist", "active", "Alice, Bob"],
      ["Launch deck together", "in_progress", "Alice"],
      ["Q4 pricing brainstorm", "needs_review", "Bob"],
    ]);

    render(
      <CommaI18nProvider locale="zh-CN">
        <HomeDeskReminders
          collaborations={[activeMemberCollab, invitedCollab]}
          currentUserId="u-me"
          items={[]}
          onOpenCollaboration={onOpenCollaboration}
          onOpenTask={onOpenTask}
          people={people}
          peopleEnabled
          tasks={[regularRunning, hostedRunning, hostedReview, hostedDone]}
        />
      </CommaI18nProvider>
    );

    const section = screen.getByTestId("fp-daily-collabs");
    expect(section).toHaveTextContent("协作");
    expect(section).toHaveTextContent("4");
    const rows = screen.getAllByTestId("fp-daily-collab-row");
    expect(rows).toHaveLength(4);
    expect(rows[0]).toHaveTextContent("Review onboarding copy");
    expect(rows[0]).toHaveTextContent("Bob 邀请你加入");
    expect(rows[1]).toHaveTextContent("Mobile release checklist");
    expect(rows[1]).toHaveTextContent("Alice, Bob");
    expect(rows[2]).toHaveTextContent("Launch deck together");
    expect(rows[3]).toHaveTextContent("Q4 pricing brainstorm");

    expect(within(rows[0]!).getByTestId("fp-daily-collab-avatars")).toHaveTextContent(
      "B"
    );
    expect(
      within(rows[1]!)
        .getByTestId("fp-daily-collab-avatars")
        .querySelectorAll(".comma-face-presence")
    ).toHaveLength(2);
    expect(
      within(rows[2]!)
        .getByTestId("fp-daily-collab-avatars")
        .querySelectorAll(".comma-face-presence")
    ).toHaveLength(1);

    fireEvent.click(rows[0]!);
    expect(onOpenCollaboration).toHaveBeenCalledWith(invitedCollab);
    fireEvent.click(rows[2]!);
    expect(onOpenTask).toHaveBeenCalledWith(hostedRunning);
  });

  it("renders stacked collaborator avatars with overflow count and collaboration-avatar fallback", () => {
    const people: TaskRequestContact[] = [
      {
        avatar: { grant: "g-alice", revision: "rev-a", source: "target-avatar" },
        email: "alice@example.com",
        id: "u-alice",
        lastAt: null,
        lastTitle: null,
        name: "Alice Lin",
        receives: [],
        sends: null,
        waiting: null,
      },
      {
        avatar: null,
        email: "bob@example.com",
        id: "u-bob",
        lastAt: null,
        lastTitle: null,
        name: "Bob Wu",
        receives: [],
        sends: null,
        waiting: null,
      },
    ];
    const hostedMany = makeTask({
      conversationId: "t-many",
      id: "t-many",
      statusBucket: "in_progress",
      title: "Multi-person launch",
      together: ["u-me", "u-alice", "u-bob"],
      togetherCount: 5,
      updatedAt: 900,
    });
    const memberWithExternalAvatar: Collaboration = {
      host: {
        avatar_id: "av-ext-1",
        email: "carol@example.com",
        id: "u-carol",
        name: "Carol Chen",
      },
      id: "c-ext",
      invited_at: 800,
      members: [
        {
          person: { email: "me@example.com", id: "u-me", name: "Me" },
          status: "active",
        },
        {
          guest_name: "Sam Guest",
          person: null,
          status: "active",
        },
      ],
      status: "active",
      task: { group_id: "g-carol", id: "t-ext", workspace_id: "w-carol" },
      title: "External collab",
    };

    const model = buildHomeDeskReminders({
      collaborations: [memberWithExternalAvatar],
      currentUserId: "u-me",
      items: [],
      locale: "en",
      people,
      tasks: [hostedMany],
    });

    expect(model.collaborations[0]?.faces.map((f) => f.id)).toEqual([
      "u-carol",
      "guest:1:Sam Guest",
    ]);
    expect(model.collaborations[0]?.faces[0]?.avatar).toEqual({
      group: "g-carol",
      revision: "av-ext-1",
      source: "collaboration-avatar",
      task: "t-ext",
      user: "u-carol",
    });
    expect(model.collaborations[1]?.faces.map((f) => f.id)).toEqual([
      "u-alice",
      "u-bob",
    ]);
    expect(model.collaborations[1]?.faceTotal).toBe(4);

    render(
      <CommaI18nProvider locale="en">
        <HomeDeskReminders
          collaborations={[memberWithExternalAvatar]}
          currentUserId="u-me"
          items={[]}
          onOpenCollaboration={vi.fn()}
          onOpenTask={vi.fn()}
          people={people}
          peopleEnabled
          tasks={[hostedMany]}
        />
      </CommaI18nProvider>
    );

    const rows = screen.getAllByTestId("fp-daily-collab-row");
    expect(rows).toHaveLength(2);
    const extAvatars = within(rows[0]!).getByTestId("fp-daily-collab-avatars");
    expect(extAvatars.querySelectorAll(".comma-face-presence")).toHaveLength(2);
    const manyAvatars = within(rows[1]!).getByTestId("fp-daily-collab-avatars");
    expect(manyAvatars.querySelectorAll(".comma-face-presence")).toHaveLength(2);
    expect(manyAvatars).toHaveTextContent("+2");
  });

  it("falls back per-field to collaboration photo, keeps placeholder faces for unknown together IDs, and excludes invited members on active rows", () => {
    const people: TaskRequestContact[] = [
      {
        avatar: null,
        email: "bob@example.com",
        id: "u-bob",
        lastAt: null,
        lastTitle: null,
        name: "Bob Wu",
        receives: [],
        sends: null,
        waiting: null,
      },
    ];
    const activeCollab: Collaboration = {
      host: {
        avatar_id: "av-bob-collab",
        email: "bob@example.com",
        id: "u-bob",
        name: "Bob Wu",
      },
      id: "c-active-mixed",
      invited_at: 700,
      members: [
        {
          person: { email: "me@example.com", id: "u-me", name: "Me" },
          status: "active",
        },
        { guest_name: "Sam Guest", person: null, status: "active" },
        {
          person: { email: "dana@example.com", id: "u-dana", name: "Dana Pending" },
          status: "invited",
        },
      ],
      status: "active",
      task: { group_id: "g-bob", id: "t-mixed", workspace_id: "w-bob" },
      title: "Active room with pending invite",
    };
    const invitedCollab: Collaboration = {
      ...activeCollab,
      id: "c-invited-mixed",
      status: "invited",
      task: { group_id: "g-bob", id: "t-inv-mixed", workspace_id: "w-bob" },
      title: "Pending room with pending invite",
    };
    const hostedWithCollabPhoto = makeTask({
      conversationId: "t-photo-fb",
      id: "t-photo-fb",
      statusBucket: "in_progress",
      title: "Hosted with photo fallback",
      together: ["u-me", "u-bob"],
      togetherCount: 2,
      updatedAt: 950,
    });
    const hostedUnknownIds = makeTask({
      conversationId: "t-unknown",
      id: "t-unknown",
      statusBucket: "in_progress",
      title: "Hosted before people loaded",
      together: ["u-me", "u-anon-1", "u-anon-2"],
      togetherCount: 4,
      updatedAt: 900,
    });

    const model = buildHomeDeskReminders({
      collaborations: [activeCollab, invitedCollab],
      currentUserId: "u-me",
      items: [],
      locale: "en",
      people,
      tasks: [hostedWithCollabPhoto, hostedUnknownIds],
    });

    const byId = new Map(model.collaborations.map((c) => [c.id, c]));
    // Active collaboration excludes invited Dana, keeps active guest Sam
    expect(byId.get("collab:member:c-active-mixed")?.faces.map((f) => f.name)).toEqual([
      "Bob Wu",
      "Sam Guest",
    ]);
    // Invited collaboration includes both active guest Sam and invited Dana
    expect(byId.get("collab:member:c-invited-mixed")?.faces.map((f) => f.name)).toEqual(
      ["Bob Wu", "Sam Guest", "Dana Pending"]
    );
    // Hosted row keeps contact name and falls back to collaboration photo when contact.avatar is null
    expect(byId.get("collab:host:t-photo-fb")?.faces).toEqual([
      {
        avatar: {
          group: "g-bob",
          revision: "av-bob-collab",
          source: "collaboration-avatar",
          task: "t-mixed",
          user: "u-bob",
        },
        email: "bob@example.com",
        id: "u-bob",
        name: "Bob Wu",
      },
    ]);
    // Hosted row with unknown IDs still produces placeholder faces + total count
    expect(byId.get("collab:host:t-unknown")?.faces.map((f) => f.id)).toEqual([
      "u-anon-1",
      "u-anon-2",
    ]);
    expect(byId.get("collab:host:t-unknown")?.faceTotal).toBe(3);
  });

  it("omits Collaborations when empty even with peopleEnabled true and shows the Chinese New widget card", () => {
    const github = {
      appId: "github",
      appName: "GitHub",
      connectionId: "conn-gh",
      enabled: true,
      kind: "composio" as const,
      label: "GitHub",
    };

    const { rerender } = render(
      <CommaI18nProvider locale="zh-CN">
        <HomeDeskReminders
          envelope={makeEnvelope([github])}
          items={[]}
          onAsk={vi.fn()}
          peopleEnabled={false}
          tasks={[]}
        />
      </CommaI18nProvider>
    );
    expect(screen.queryByTestId("fp-daily-collabs")).not.toBeInTheDocument();
    expect(screen.getByTestId("home-widget-new")).toHaveTextContent("新建小组件");

    rerender(
      <CommaI18nProvider locale="zh-CN">
        <HomeDeskReminders
          envelope={makeEnvelope([github])}
          items={[]}
          onAsk={vi.fn()}
          peopleEnabled
          tasks={[]}
        />
      </CommaI18nProvider>
    );
    expect(screen.queryByTestId("fp-daily-collabs")).not.toBeInTheDocument();
    expect(screen.getByTestId("home-widget-new")).toHaveTextContent("新建小组件");
  });

  it("offers a card beside a new widget only when it was removed and has something to show", () => {
    const collab: Collaboration = {
      host: { email: "lin@example.com", id: "u-lin", name: "Alex Lin" },
      id: "c-member-1",
      invited_at: 800,
      members: [],
      status: "active",
      task: { group_id: "g-lin", id: "t-lin-1", workspace_id: "w-lin" },
      title: "Write the store notes",
    };
    const layout = createMemoryHomeLayout();
    const home = (collaborations: Collaboration[]) => (
      <CommaI18nProvider locale="en">
        <HomeDeskReminders
          collaborations={collaborations}
          currentUserId="u-me"
          items={[]}
          layout={layout}
          peopleEnabled
          tasks={[]}
        />
      </CommaI18nProvider>
    );
    const key = homeLayoutKey("", "u-me");
    const slot = document.body.appendChild(document.createElement("div"));
    const offered = () =>
      within(slot).queryByRole("button", { name: "Collaborations" });
    const { rerender } = render(home([]));
    act(() => {
      writeWidgetDock(key, slot);
      writeWidgetFocus(key, { kind: "new" });
    });
    // Nobody to work with yet: an empty card is not worth adding.
    expect(offered()).toBeNull();

    // On Home by itself, then taken off it.
    rerender(home([collab]));
    const card = screen.getByTestId("fp-daily-collabs");
    expect(offered()).toBeNull();
    act(() =>
      layout.dispatch({
        type: "widget.remove",
        id: homeBuiltinId("collabs"),
        at: 1,
        shown: [
          {
            id: homeBuiltinId("collabs"),
            spaceId: layout.state().activeSpaceId,
            kind: "builtin",
            size: "large",
            builtin: "collabs",
          },
        ],
      })
    );
    expect(card).not.toBeInTheDocument();

    fireEvent.click(offered()!);
    expect(screen.getByTestId("fp-daily-collabs")).toHaveTextContent(
      "Write the store notes"
    );
    act(() => writeWidgetDock(key, undefined));
    slot.remove();
  });

  it("offers Leave task in the ... menu for active member collaborations and hides them once confirmed", async () => {
    const user = userEvent.setup();
    let resolveLeave!: (ok: boolean) => void;
    const onLeaveCollaboration = vi.fn(
      () =>
        new Promise<boolean>((resolve) => {
          resolveLeave = resolve;
        })
    );
    const activeMemberCollab: Collaboration = {
      host: { email: "lin@example.com", id: "u-lin", name: "Alex Lin" },
      id: "c-member-1",
      invited_at: 800,
      members: [],
      status: "active",
      task: { group_id: "g-lin", id: "t-lin-1", workspace_id: "w-lin" },
      title: "一起做一个 Linux",
    };
    const invitedCollab: Collaboration = {
      host: { email: "bob@example.com", id: "u-bob", name: "Bob" },
      id: "c-invited-1",
      invited_at: 600,
      members: [],
      status: "invited",
      task: { group_id: "g-bob", id: "t-bob-1", workspace_id: "w-bob" },
      title: "Pending invite",
    };
    const hostedRunning = makeTask({
      conversationId: "t-host-1",
      id: "t-host-1",
      statusBucket: "in_progress",
      title: "Hosted by me",
      together: ["u-me", "u-lin"],
      updatedAt: 900,
    });

    render(
      <CommaI18nProvider locale="zh-CN">
        <HomeDeskReminders
          collaborations={[activeMemberCollab, invitedCollab]}
          currentUserId="u-me"
          items={[]}
          onLeaveCollaboration={onLeaveCollaboration}
          onOpenCollaboration={vi.fn()}
          onOpenTask={vi.fn()}
          peopleEnabled
          tasks={[hostedRunning]}
        />
      </CommaI18nProvider>
    );

    const section = screen.getByTestId("fp-daily-collabs");
    expect(within(section).getAllByTestId("fp-daily-collab-row")).toHaveLength(3);

    // Only the active member collaboration gets the ... menu button.
    const actionButtons = within(section).getAllByTestId("fp-daily-collab-actions");
    expect(actionButtons).toHaveLength(1);

    await user.click(actionButtons[0]!);
    await user.click(screen.getByRole("menuitem", { name: "退出任务" }));

    const dialog = screen.getByRole("dialog");
    expect(dialog).toHaveTextContent("退出“一起做一个 Linux”？");

    // Cancelling keeps the row intact.
    await user.click(within(dialog).getByRole("button", { name: "留在任务中" }));
    expect(onLeaveCollaboration).not.toHaveBeenCalled();
    expect(within(section).getByText("一起做一个 Linux")).toBeInTheDocument();

    // Confirming calls onLeaveCollaboration and hides the row immediately.
    await user.click(actionButtons[0]!);
    await user.click(screen.getByRole("menuitem", { name: "退出任务" }));
    const confirmDialog = screen.getByRole("dialog");
    await user.click(within(confirmDialog).getByRole("button", { name: "退出任务" }));

    expect(onLeaveCollaboration).toHaveBeenCalledTimes(1);
    expect(onLeaveCollaboration).toHaveBeenCalledWith(activeMemberCollab);
    expect(within(section).queryByText("一起做一个 Linux")).not.toBeInTheDocument();

    // If the leave call fails (returns false), the row is restored.
    resolveLeave(false);
    expect(await within(section).findByText("一起做一个 Linux")).toBeInTheDocument();
  });

  it("shows a collaboration again if re-invited with the same id after leaving on the same mounted page", async () => {
    const user = userEvent.setup();
    let resolveLeave!: (ok: boolean) => void;
    const onLeaveCollaboration = vi.fn(
      () =>
        new Promise<boolean>((resolve) => {
          resolveLeave = resolve;
        })
    );
    const activeCollab: Collaboration = {
      host: { email: "lin@example.com", id: "u-lin", name: "Alex Lin" },
      id: "tcb_reinvite_1",
      invited_at: 800,
      members: [],
      status: "active",
      task: { group_id: "g-lin", id: "t-lin-1", workspace_id: "w-lin" },
      title: "一起做一个 Linux",
    };
    const invitedCollab: Collaboration = {
      ...activeCollab,
      status: "invited",
    };

    const renderView = (collaborations: Collaboration[]) => (
      <CommaI18nProvider locale="zh-CN">
        <HomeDeskReminders
          collaborations={collaborations}
          currentUserId="u-me"
          items={[]}
          onLeaveCollaboration={onLeaveCollaboration}
          onOpenCollaboration={vi.fn()}
          onOpenTask={vi.fn()}
          peopleEnabled
          tasks={[]}
        />
      </CommaI18nProvider>
    );

    const { rerender } = render(renderView([activeCollab]));
    const section = screen.getByTestId("fp-daily-collabs");

    await user.click(within(section).getByTestId("fp-daily-collab-actions"));
    await user.click(screen.getByRole("menuitem", { name: "退出任务" }));
    await user.click(
      within(screen.getByRole("dialog")).getByRole("button", { name: "退出任务" })
    );

    // Hidden immediately while leaving is in flight.
    expect(within(section).queryByText("一起做一个 Linux")).not.toBeInTheDocument();

    // Server confirms leave and authoritative list drops the row.
    await act(async () => {
      resolveLeave(true);
    });
    rerender(renderView([]));
    expect(screen.queryByText("一起做一个 Linux")).not.toBeInTheDocument();

    // Host re-invites with the same collaborator row id: row must appear as invited.
    rerender(renderView([invitedCollab]));
    const invitedSection = screen.getByTestId("fp-daily-collabs");
    expect(within(invitedSection).getByText("一起做一个 Linux")).toBeInTheDocument();
    expect(
      within(invitedSection).queryByTestId("fp-daily-collab-actions")
    ).not.toBeInTheDocument();

    // Member accepts and becomes active again with the same id: row and ... menu must appear.
    rerender(renderView([activeCollab]));
    const activeSection = screen.getByTestId("fp-daily-collabs");
    expect(within(activeSection).getByText("一起做一个 Linux")).toBeInTheDocument();
    expect(
      within(activeSection).getByTestId("fp-daily-collab-actions")
    ).toBeInTheDocument();
  });

  it("takes a collaborator's photo from a later collaboration when the first lacks one", () => {
    const first: Collaboration = {
      host: { email: "carol@example.com", id: "u-carol", name: "Carol" },
      id: "c-1",
      invited_at: 100,
      members: [
        {
          person: { email: "bob@example.com", id: "u-bob", name: "Bob" },
          status: "active",
        },
      ],
      status: "active",
      task: { group_id: "g-1", id: "t-1", workspace_id: "w-1" },
      title: "One",
    };
    const later: Collaboration = {
      ...first,
      id: "c-2",
      invited_at: 200,
      members: [
        {
          person: {
            avatar_id: "rev-b",
            email: "bob@example.com",
            id: "u-bob",
            name: "Bob",
          },
          status: "active",
        },
      ],
      task: { group_id: "g-2", id: "t-2", workspace_id: "w-2" },
      title: "Two",
    };
    const hosted = makeTask({
      conversationId: "t-h",
      id: "t-h",
      statusBucket: "in_progress",
      title: "Hosted",
      together: ["u-me", "u-bob"],
      togetherCount: 2,
      updatedAt: 950,
    });

    const model = buildHomeDeskReminders({
      collaborations: [first, later],
      currentUserId: "u-me",
      items: [],
      locale: "en",
      people: [],
      tasks: [hosted],
    });

    const row = model.collaborations.find((c) => c.id === "collab:host:t-h");
    expect(row?.faces).toEqual([
      {
        avatar: {
          group: "g-2",
          revision: "rev-b",
          source: "collaboration-avatar",
          task: "t-2",
          user: "u-bob",
        },
        email: "bob@example.com",
        id: "u-bob",
        name: "Bob",
      },
    ]);
  });

  it("omits member collaborations whose task_status is closed from Home Collaborations", () => {
    const openCollab: Collaboration = {
      host: { email: "lin@example.com", id: "u-lin", name: "Alex Lin" },
      id: "c-open",
      invited_at: 800,
      members: [],
      status: "active",
      task: { group_id: "g-lin", id: "t-open", workspace_id: "w-lin" },
      task_status: "active",
      title: "Open collaboration",
    };
    const closedCollab: Collaboration = {
      host: { email: "lin@example.com", id: "u-lin", name: "Alex Lin" },
      id: "c-closed",
      invited_at: 900,
      members: [],
      status: "active",
      task: { group_id: "g-lin", id: "t-closed", workspace_id: "w-lin" },
      task_status: "cancelled",
      title: "Closed collaboration",
    };
    const model = buildHomeDeskReminders({
      collaborations: [openCollab, closedCollab],
      currentUserId: "u-me",
      items: [],
      locale: "en",
      people: [],
      tasks: [],
    });
    expect(model.collaborations.map((c) => c.title)).toEqual(["Open collaboration"]);
  });

  it("closes an open hosted collaboration via ... menu after confirmation and restores on failure", async () => {
    const user = userEvent.setup();
    let resolveClose!: (ok: boolean) => void;
    const onCloseCollaboration = vi.fn(
      () =>
        new Promise<boolean>((resolve) => {
          resolveClose = resolve;
        })
    );
    const hostedOpen = makeTask({
      archiveVersion: 42,
      conversationId: "t-host-open",
      groupId: "g-collab-1",
      id: "t-host-open",
      statusBucket: "in_progress",
      title: "Hosted collaboration",
      together: ["u-me", "u-lin"],
      updatedAt: 900,
    });

    render(
      <CommaI18nProvider locale="zh-CN">
        <HomeDeskReminders
          collaborations={[]}
          currentUserId="u-me"
          items={[]}
          onCloseCollaboration={onCloseCollaboration}
          onOpenCollaboration={vi.fn()}
          onOpenTask={vi.fn()}
          peopleEnabled
          tasks={[hostedOpen]}
        />
      </CommaI18nProvider>
    );

    const section = screen.getByTestId("fp-daily-collabs");
    const actionButtons = within(section).getAllByTestId("fp-daily-collab-actions");
    expect(actionButtons).toHaveLength(1);

    await user.click(actionButtons[0]!);
    await user.click(screen.getByRole("menuitem", { name: "关闭协作" }));

    const dialog = screen.getByRole("dialog");
    expect(dialog).toHaveTextContent("关闭这个协作？");

    await user.click(within(dialog).getByRole("button", { name: "取消" }));
    expect(onCloseCollaboration).not.toHaveBeenCalled();

    await user.click(actionButtons[0]!);
    await user.click(screen.getByRole("menuitem", { name: "关闭协作" }));
    const confirmDialog = screen.getByRole("dialog");
    await user.click(within(confirmDialog).getByRole("button", { name: "关闭协作" }));

    expect(onCloseCollaboration).toHaveBeenCalledTimes(1);
    expect(onCloseCollaboration).toHaveBeenCalledWith(hostedOpen);
    expect(within(section).queryByText("Hosted collaboration")).not.toBeInTheDocument();

    resolveClose(false);
    expect(await screen.findByText("Hosted collaboration")).toBeInTheDocument();
  });

  it("opens the connect calendar menu when clicking the unconnected Meetings card, and does not open when dragging the card", async () => {
    const user = userEvent.setup();
    render(
      <CommaI18nProvider locale="en">
        <HomeDeskReminders
          envelope={makeEnvelope([
            {
              appId: "linear",
              appName: "Linear",
              connectionId: "conn-linear",
              enabled: true,
              kind: "composio",
              label: "Linear",
            },
          ])}
          items={[]}
          onConnectApps={vi.fn()}
          tasks={[]}
          workspaceId="wsp-1"
        />
      </CommaI18nProvider>
    );

    const card = screen.getByTestId("fp-daily-meetings");
    const trigger = within(card).getByTestId("fp-daily-connect-calendar");

    // Dragging the card >= 4px must not open the connect menu on release
    fireEvent.pointerDown(trigger, {
      button: 0,
      clientX: 40,
      clientY: 40,
      isPrimary: true,
      pointerId: 1,
    });
    fireEvent.pointerMove(window, {
      clientX: 40,
      clientY: 64,
      isPrimary: true,
      pointerId: 1,
    });
    fireEvent.pointerUp(window, {
      clientX: 40,
      clientY: 64,
      isPrimary: true,
      pointerId: 1,
    });
    fireEvent.click(trigger);
    expect(
      screen.queryByRole("menu", { name: "Connect calendar for meetings" })
    ).not.toBeInTheDocument();

    // A normal click anywhere on the card (including its outer rim) opens the menu
    await user.click(trigger);
    const menu = await screen.findByRole("menu", {
      name: "Connect calendar for meetings",
    });
    expect(
      within(menu).getByRole("menuitem", { name: "Google Calendar" })
    ).toBeVisible();
    expect(within(menu).getByRole("menuitem", { name: "Outlook" })).toBeVisible();

    // Clicking the card again while the menu is open closes it
    await user.click(trigger);
    expect(
      screen.queryByRole("menu", { name: "Connect calendar for meetings" })
    ).not.toBeInTheDocument();

    // Keyboard Enter opens the menu with the first item focused, and Escape closes it
    trigger.focus();
    await user.keyboard("{Enter}");
    const keyboardMenu = await screen.findByRole("menu", {
      name: "Connect calendar for meetings",
    });
    expect(
      within(keyboardMenu).getByRole("menuitem", { name: "Google Calendar" })
    ).toHaveFocus();
    await user.keyboard("{Escape}");
    expect(
      screen.queryByRole("menu", { name: "Connect calendar for meetings" })
    ).not.toBeInTheDocument();
  });

  it("publishes data-comma-reduced-motion on the root so the flip tile freezes under app reduced motion", () => {
    try {
      writeDocumentReducedMotion(true);
      expect(document.documentElement.getAttribute("data-comma-reduced-motion")).toBe(
        "true"
      );
    } finally {
      writeDocumentReducedMotion(false);
    }
    expect(document.documentElement.hasAttribute("data-comma-reduced-motion")).toBe(
      false
    );
  });
});
