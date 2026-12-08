import { CommaI18nProvider } from "@comma/i18n/react";
import type { RecommendationEnvelope } from "@comma/recommendation-contract";
import { fireEvent, render, screen } from "@testing-library/react";
import { describe, expect, it, vi } from "vitest";
import type { TaskViewModel } from "../../tasks/useWorkspaceTasks";
import { buildHomeDailyReminders, HomeDailyReminders } from "../HomeDailyReminders";
import type { HomeReviewItem } from "../homeReviewModels";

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

describe("HomeDailyReminders", () => {
  it("shows a connect-apps prompt when no third-party apps are authorized", () => {
    const onConnectApps = vi.fn();
    render(
      <CommaI18nProvider locale="en">
        <HomeDailyReminders
          envelope={makeEnvelope([])}
          items={[]}
          onConnectApps={onConnectApps}
          tasks={[]}
        />
      </CommaI18nProvider>
    );

    expect(screen.getByTestId("fp-daily-reminders-connect")).toBeInTheDocument();
    fireEvent.click(screen.getByTestId("fp-daily-connect-apps"));
    expect(onConnectApps).toHaveBeenCalledTimes(1);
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

    const model = buildHomeDailyReminders({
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
        <HomeDailyReminders
          envelope={envelope}
          items={[linearItem]}
          onFocusItem={onFocusItem}
          onOpenTask={onOpenTask}
          onOpenUrl={onOpenUrl}
          tasks={[runningTask, reviewTask]}
        />
      </CommaI18nProvider>
    );

    fireEvent.click(screen.getByTestId("fp-daily-meeting-row"));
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
        <HomeDailyReminders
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

  it("hides the empty meetings section in a team workspace (no personal briefing or connect-apps CTA) while showing in-progress team tasks", () => {
    const teamTask = makeTask({
      conversationId: "team-task-1",
      id: "team-task-1",
      statusBucket: "in_progress",
      title: "Draft Q4 team release notes",
    });

    render(
      <CommaI18nProvider locale="en">
        <HomeDailyReminders items={[]} tasks={[teamTask]} />
      </CommaI18nProvider>
    );

    expect(screen.getByTestId("fp-daily-reminders")).toBeInTheDocument();
    expect(screen.queryByTestId("fp-daily-meetings")).toBeNull();
    expect(screen.getByTestId("fp-daily-todos")).toHaveTextContent(
      "Draft Q4 team release notes"
    );
  });

  it("deduplicates footer logos when multiple accounts are connected for the same app", () => {
    const github = {
      appId: "github",
      appName: "GitHub",
      connectionId: "conn-gh-1",
      enabled: true,
      kind: "composio" as const,
      label: "GitHub",
    };
    const gmailPrimary = {
      appId: "gmail",
      appName: "Gmail",
      connectionId: "conn-gmail-1",
      enabled: true,
      kind: "managed_oauth" as const,
      label: "Gmail (work)",
    };
    const gmailSecondary = {
      appId: "gmail",
      appName: "Gmail",
      connectionId: "conn-gmail-2",
      enabled: true,
      kind: "managed_oauth" as const,
      label: "Gmail (personal)",
    };
    const gcal = {
      appId: "googlecalendar",
      appName: "Google Calendar",
      connectionId: "conn-gcal-1",
      enabled: true,
      kind: "managed_oauth" as const,
      label: "Google Calendar",
    };
    const linear = {
      appId: "linear",
      appName: "Linear",
      connectionId: "conn-linear-1",
      enabled: true,
      kind: "composio" as const,
      label: "Linear",
    };
    const slack = {
      appId: "slack",
      appName: "Slack",
      connectionId: "conn-slack-1",
      enabled: true,
      kind: "composio" as const,
      label: "Slack",
    };

    const { container } = render(
      <CommaI18nProvider locale="en">
        <HomeDailyReminders
          envelope={makeEnvelope([
            github,
            gmailPrimary,
            gmailSecondary,
            gcal,
            linear,
            slack,
          ])}
          items={[]}
          onConnectApps={vi.fn()}
          tasks={[]}
        />
      </CommaI18nProvider>
    );

    const logos = Array.from(
      container.querySelectorAll<HTMLElement>(".comma-fp-daily-footer-logo")
    );
    expect(logos.map((el) => el.getAttribute("title"))).toEqual([
      "GitHub",
      "Gmail",
      "Google Calendar",
      "Linear",
      "Slack",
    ]);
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

    const model = buildHomeDailyReminders({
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
});
