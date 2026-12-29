import "@comma/ui/styles.css";
import "@comma/app/styles.css";
import type { HomeLayoutValue } from "@comma/core-client";
import { CommaI18nProvider } from "@comma/i18n/react";
import { act, cleanup, render, screen } from "@comma/test-utils/render";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import { installUiClock, uiClock } from "@comma/ui/clock";
import { createVirtualUiClock, type VirtualUiClock } from "@comma/ui/clock/virtual";
import { memo, useEffect, useState, useSyncExternalStore } from "react";
import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { page, userEvent } from "vitest/browser";
import {
  CommaAuthContext,
  type CommaAuthContextValue,
} from "../../../../../auth-context";
import {
  ChatSidebarProvider,
  driveSidebarHost,
  tasksSidebarHost,
  useChatSidebar,
  useRegisterChatSidebarHost,
} from "../../../../../chat-sidebar/ChatSidebarContext";
import { deterministicHomeWidgetId } from "../../../../../home/spaces/homeLayoutModel";
import { ThreadHomeWidgetsProvider } from "../../../../../home/spaces/useStandingHomeWidget";
import { HomeSpacesScope } from "../../../../../homeSpacesFlag";
import { ThreadFileSourceContext } from "../../../threadContexts";
import { MessageQuoteBlocks } from "../MessageQuoteBlocks";
import { MessageWidgetReplyPreview } from "../MessageWidgetReplyPreview";

const homeSpace = {
  id: "sp_home",
  workspace_id: "workspace-a",
  name: "Home",
  icon: "home",
  theme: { mode: "auto", points: [], intensity: 0, grain: 0 },
  sort_order: 0,
  is_default: true,
  revision: 1,
  created_at: 1,
  updated_at: 1,
};

const launchSpace = {
  id: "sp_launch",
  workspace_id: "workspace-a",
  name: "Launch",
  icon: "zap",
  theme: { mode: "auto", points: [], intensity: 0, grain: 0 },
  sort_order: 1,
  is_default: false,
  revision: 1,
  created_at: 1,
  updated_at: 1,
};

const liveWidget = {
  id: "hwg_11111111-1111-4111-8111-111111111111",
  workspace_id: "workspace-a",
  space_id: "sp_launch",
  kind: "custom_ui",
  size: "large",
  sort_order: 0,
  title: "Tokyo, JP",
  phase: "pinned",
  placement_owner: "user",
  view_rev: 1,
  ui_ref: "cnt_tokyo",
  ui_payload: {
    body: [],
    summary: "Tokyo weather",
    version: 1,
  },
  state_json: {},
  records: [],
  revision: 1,
  created_at: 1,
  updated_at: 1,
};

const meetingsId = deterministicHomeWidgetId("workspace-a", "builtin", "meetings");
const collabsId = deterministicHomeWidgetId("workspace-a", "builtin", "collabs");

const buttonWidget = {
  id: "hwg_22222222-2222-4222-8222-222222222222",
  workspace_id: "workspace-a",
  space_id: "sp_launch",
  kind: "custom_ui",
  size: "regular",
  sort_order: 1,
  title: "Deploy Trigger",
  phase: "pinned",
  placement_owner: "user",
  view_rev: 1,
  ui_ref: "cnt_deploy",
  ui_payload: {
    version: 1,
    summary: "Ready to deploy",
    body: [
      {
        type: "button",
        label: "Run now",
        action: { type: "send", text: "deploy" },
      },
    ],
  },
  state_json: {},
  records: [],
  revision: 1,
  created_at: 1,
  updated_at: 1,
};

function thumbOf(button: HTMLElement): HTMLElement {
  const thumb = button.closest<HTMLElement>(".comma-chat-widget-thumb");
  if (!thumb) {
    throw new Error("Expected hit button inside .comma-chat-widget-thumb");
  }
  return thumb;
}

function createSpaceStore(initialSpaceId: string) {
  let active = initialSpaceId;
  const listeners = new Set<() => void>();
  return {
    get: () => active,
    set: (next: string) => {
      active = next;
      for (const listener of listeners) listener();
    },
    subscribe: (listener: () => void) => {
      listeners.add(listener);
      return () => void listeners.delete(listener);
    },
  };
}

function renderWithHome(
  ui: (spaceStore: ReturnType<typeof createSpaceStore>) => React.ReactNode,
  options?: {
    loaded?: boolean;
    withMeetings?: boolean;
    withCollabs?: boolean;
    extraWidgets?: readonly Record<string, unknown>[];
  }
) {
  const loaded = options?.loaded ?? true;
  const withMeetings = options?.withMeetings ?? true;
  const withCollabs = options?.withCollabs ?? false;
  const extraWidgets = options?.extraWidgets ?? [];
  const nowMs = uiClock.now();
  let meetingOffsetMin = 30;
  let meetingAttendeeCount = 3;
  const recorded: Array<{ name: string; params: unknown }> = [];
  const spaceStore = createSpaceStore(launchSpace.id);
  const core = createScriptedCore({
    values: (topic) => {
      if (topic.topic === "homeLayout") {
        return {
          workspace: "workspace-a",
          loaded,
          spaces: loaded ? [homeSpace, launchSpace] : [],
          widgets: loaded ? [liveWidget, ...extraWidgets] : [],
          dismissedBuiltinTypes: [],
          dismissedLoopConversationIds: [],
          activeSpaceId: spaceStore.get(),
          revision: 1,
          failure: null,
        } as unknown as HomeLayoutValue;
      }
      if (topic.topic === "upcomingMeetings") {
        const meetingStart = new Date(nowMs + meetingOffsetMin * 60_000).toISOString();
        const meetingEnd = new Date(
          nowMs + (meetingOffsetMin + 45) * 60_000
        ).toISOString();
        return {
          workspace: "workspace-a",
          workspaceId: "workspace-a",
          meetings: withMeetings
            ? [
                {
                  occurrenceKey: "occ-1",
                  title: "Design Sync",
                  startAt: meetingStart,
                  endAt: meetingEnd,
                  sourceToolkit: "googlecalendar",
                  attendeeCount: meetingAttendeeCount,
                  attendees: [],
                },
              ]
            : [],
        };
      }
      if (topic.topic === "collaborations" && withCollabs) {
        return {
          items: [
            {
              id: "col_1",
              task: {
                id: "tsk_col_1",
                title: "Q3 Launch Review",
                conversation_id: "cnv_col_1",
              },
              task_status: "in_progress",
              title: "Q3 Launch Review",
              status: "active",
              role: "member",
              host: { id: "user-host", name: "Alex", email: "alex@example.com" },
              members: [
                {
                  id: "m-1",
                  status: "active",
                  person: { id: "user-host", name: "Alex", email: "alex@example.com" },
                },
              ],
              invited_at: Math.floor(nowMs / 1000),
            },
          ],
        };
      }
      return undefined;
    },
    calls: (name, params) => {
      recorded.push({ name, params });
      const spaceId = (params as { spaceId?: unknown } | undefined)?.spaceId;
      if (name === "homeLayout.selectSpace" && typeof spaceId === "string") {
        spaceStore.set(spaceId);
      }
      return null;
    },
  });
  return {
    core,
    recorded,
    updateMeeting(offsetMin: number, attendeeCount: number) {
      meetingOffsetMin = offsetMin;
      meetingAttendeeCount = attendeeCount;
      core.changed("upcomingMeetings");
    },
    ...render(
      core.wrap(
        <CommaI18nProvider locale="en">
          <CommaAuthContext
            value={
              {
                userEmail: "lin@example.com",
                userId: "user-a",
              } as CommaAuthContextValue
            }
          >
            <HomeSpacesScope enabled={true}>
              <div style={{ padding: 24, width: 420 }}>{ui(spaceStore)}</div>
            </HomeSpacesScope>
          </CommaAuthContext>
        </CommaI18nProvider>
      )
    ),
  };
}

/**
 * Minimal HomeSpaces harness matching SpaceTravel's ~100ms inert window during Space
 * switch: mounts the Meetings card only when Home Space is active, with `inert` held
 * for 100ms before settling.
 */
function HomeSpacesHarness({
  spaceStore,
}: {
  spaceStore: ReturnType<typeof createSpaceStore>;
}) {
  const activeSpaceId = useSyncExternalStore(spaceStore.subscribe, spaceStore.get);
  const [settled, setSettled] = useState(activeSpaceId === homeSpace.id);

  useEffect(() => {
    if (activeSpaceId !== homeSpace.id) {
      setSettled(false);
      return undefined;
    }
    setSettled(false);
    return uiClock.after(100, () => setSettled(true));
  }, [activeSpaceId]);

  return (
    <>
      <div data-comma-surface-paused="true">
        <div className="comma-spaces">
          <div
            className="comma-widget"
            data-testid="paused-meetings-card"
            data-widget-id={meetingsId}
            tabIndex={-1}
          >
            Paused Meetings card
          </div>
        </div>
      </div>
      <div className="comma-spaces">
        {activeSpaceId === homeSpace.id ? (
          <div className="comma-space-page" inert={!settled || undefined}>
            <div
              className="comma-widget"
              data-testid="live-meetings-card"
              data-widget-id={meetingsId}
              tabIndex={-1}
            >
              Live Meetings card on Home
            </div>
          </div>
        ) : null}
      </div>
    </>
  );
}

/** Sibling route host switcher registering `tasksSidebarHost` then `driveSidebarHost`. */
function SiblingRouteHost({ route }: { route: "tasks" | "drive" }) {
  useRegisterChatSidebarHost(route === "tasks" ? tasksSidebarHost : driveSidebarHost);
  const { activeHost, activeSession } = useChatSidebar();
  return (
    <>
      <output data-testid="active-sidebar-host">
        {activeHost?.conversationId ?? ""}
      </output>
      <output data-testid="opened-widget-pages">
        {activeSession?.widgetPage?.id ?? ""}
      </output>
    </>
  );
}

const MemoFloatingRouterThread = memo(function MemoFloatingRouterThread() {
  return (
    <ThreadFileSourceContext
      value={{ conversationId: "cnv_home_router", groupId: "grp_home" }}
    >
      <div className="comma-chat-message-user">
        <MessageWidgetReplyPreview
          messageId="m-3"
          replies={[
            {
              widgetId: liveWidget.id,
              title: "Stale Snapshot Name",
              kind: "custom_ui",
              subtitle: "Home",
            },
          ]}
          workspaceId="workspace-a"
        />
      </div>
    </ThreadFileSourceContext>
  );
});

function RouteSwitchHarness() {
  const [route, setRoute] = useState<"tasks" | "drive">("tasks");
  return (
    <ChatSidebarProvider>
      <button onClick={() => setRoute("drive")} type="button">
        Switch to Drive
      </button>
      <SiblingRouteHost route={route} />
      <MemoFloatingRouterThread />
    </ChatSidebarProvider>
  );
}

describe("MessageWidgetReplyPreview (Chromium)", () => {
  let clock: VirtualUiClock;
  let restore: () => void;

  beforeEach(async () => {
    clock = createVirtualUiClock();
    restore = installUiClock(clock);
    await page.viewport(560, 480);
  });

  afterEach(() => {
    cleanup();
    restore();
    window.localStorage.clear();
  });

  it("switches Space, waits out SpaceTravel's 100ms inert transition via uiClock.frame, and focuses the unpaused Home canvas card", async () => {
    const { recorded } = renderWithHome((spaceStore) => (
      <>
        <HomeSpacesHarness spaceStore={spaceStore} />
        <div className="comma-chat-message-user">
          <MessageQuoteBlocks
            messageId="m-1"
            quotes={["Tokyo humidity is 62% with light rain expected tonight."]}
          />
          <MessageWidgetReplyPreview
            messageId="m-2"
            replies={[
              {
                widgetId: meetingsId,
                title: "Stale Meetings Label",
                kind: "meetings",
                subtitle: "Launch",
              },
              {
                widgetId: liveWidget.id,
                title: "Stale Snapshot Name",
                kind: "custom_ui",
                subtitle: "Home",
              },
              {
                widgetId: "hwg_99999999-9999-4999-8999-999999999999",
                title: "🚀 超长中文小组件标题测试截断不撑爆气泡溢出检查",
                kind: "loop",
                subtitle: "Launch",
              },
              {
                widgetId: "hwg_88888888-8888-4888-8888-888888888888",
                title: "",
                kind: "custom_ui",
                subtitle: "",
              },
            ]}
            workspaceId="workspace-a"
          />
        </div>
      </>
    ));

    await act(async () => clock.advanceFrames(2));

    // Normal quote coexists cleanly
    expect(screen.getByTestId("chat-message-quote")).toBeVisible();

    // Starts on Launch Space: live Meetings card is not mounted yet.
    expect(screen.queryByTestId("live-meetings-card")).toBeNull();

    // Auto-placed builtin Meetings card resolves live as "Meetings, Home", renders the REAL
    // MeetingDayFace ("Design Sync", not a fake "Home" placeholder), and clicking switches to Home Space
    const meetingsButton = screen.getByRole("button", { name: "Meetings, Home" });
    const meetingsThumb = thumbOf(meetingsButton);
    expect(meetingsButton).toBeVisible();
    expect(meetingsButton).toBeEnabled();
    expect(meetingsThumb).toHaveAttribute("data-widget-live", "true");
    expect(meetingsThumb).toHaveTextContent("Design Sync");
    await userEvent.click(meetingsButton);
    expect(recorded.length).toBeGreaterThan(0);

    // During the first ~100ms SpaceTravel spring window the page is inert;
    // advance halfway to confirm locate retries without giving up, then past
    // 100ms so React commits inert removal, and one frame for uiClock.frame to focus.
    await act(async () => clock.advance(50));
    const liveCard = screen.getByTestId("live-meetings-card");
    expect(document.activeElement).not.toBe(liveCard);
    await act(async () => clock.advance(60));
    await act(async () => clock.advanceFrames(1));
    expect(document.activeElement).toBe(liveCard);
    expect(document.activeElement).not.toBe(meetingsButton);
    expect(document.activeElement).not.toBe(screen.getByTestId("paused-meetings-card"));

    // Live custom_ui widget resolves live title "Tokyo, JP" and current space "Launch",
    // renders a real scaled HomeWidgetFace thumbnail (large 2x1 -> 82x40),
    // and stays disabled when rendered outside a sidebar host (no fake clickable button).
    const liveButton = screen.getByRole("button", { name: "Tokyo, JP, Launch" });
    const liveThumb = thumbOf(liveButton);
    expect(liveButton).toBeVisible();
    expect(liveThumb).toHaveAttribute("data-widget-live", "true");
    expect(liveThumb).toHaveAttribute("data-size", "large");
    expect(liveButton).toBeDisabled();
    const liveRect = liveThumb.getBoundingClientRect();
    expect(Math.round(liveRect.width)).toBe(82);
    expect(Math.round(liveRect.height)).toBe(40);
    expect(
      liveThumb.querySelector('[data-testid="chat-widget-reply-face"]')
    ).not.toBeNull();

    // Deleted widget gracefully shows a muted 40x40 fallback card clamped well under 240px and disabled
    const deletedButton = screen.getByRole("button", {
      name: "🚀 超长中文小组件标题测试截断不撑爆气泡溢出检查, Launch",
    });
    const deletedThumb = thumbOf(deletedButton);
    expect(deletedButton).toBeVisible();
    expect(deletedButton).toBeDisabled();
    expect(deletedThumb).toHaveAttribute("data-widget-live", "false");
    const deletedRect = deletedThumb.getBoundingClientRect();
    expect(Math.round(deletedRect.width)).toBe(40);
    expect(Math.round(deletedRect.height)).toBe(40);

    // Empty-snapshot deleted widget falls back to generic widget label
    const fallbackButton = screen.getByRole("button", { name: "Widget" });
    expect(fallbackButton).toBeVisible();
    expect(fallbackButton).toBeDisabled();
  });

  it("reads sidebar.getActiveHost() live on click after sibling route switches from tasksSidebarHost to driveSidebarHost", async () => {
    renderWithHome(() => <RouteSwitchHarness />);

    await act(async () => clock.advanceFrames(2));
    expect(screen.getByTestId("active-sidebar-host")).toHaveTextContent(
      tasksSidebarHost.conversationId
    );

    // Switch sibling route host to Drive while FloatingRouterThread stays memoized
    await userEvent.click(screen.getByRole("button", { name: "Switch to Drive" }));
    await act(async () => clock.advanceFrames(2));
    expect(screen.getByTestId("active-sidebar-host")).toHaveTextContent(
      driveSidebarHost.conversationId
    );

    const liveButton = screen.getByRole("button", { name: "Tokyo, JP, Launch" });
    expect(liveButton).toBeEnabled();
    await userEvent.click(liveButton);
    await act(async () => clock.advanceFrames(2));

    // Opened into driveSidebarHost's active session (not stale tasksSidebarHost)
    expect(screen.getByTestId("opened-widget-pages")).toHaveTextContent(liveWidget.id);
  });

  it("disables unpinned empty builtin cards (1:1 Home visibility) and locks pre-hydration size without deleted flash", async () => {
    renderWithHome(
      () => (
        <div className="comma-chat-message-user">
          <MessageWidgetReplyPreview
            messageId="m-empty-meet"
            replies={[
              {
                widgetId: meetingsId,
                title: "Meetings",
                kind: "meetings",
                subtitle: "Home",
                size: "large",
              },
            ]}
            workspaceId="workspace-a"
          />
        </div>
      ),
      { loaded: true, withMeetings: false }
    );
    await act(async () => clock.advanceFrames(2));
    const emptyMeetBtn = screen.getByRole("button", { name: "Meetings, Home" });
    const emptyMeetThumb = thumbOf(emptyMeetBtn);
    expect(emptyMeetBtn).toBeDisabled();
    expect(emptyMeetThumb).toHaveAttribute("data-widget-live", "false");
    cleanup();

    // Before layout hydration (`loaded: false`), a Large snapshot locks 82x40 without deleted opacity flash.
    renderWithHome(
      () => (
        <div className="comma-chat-message-user">
          <MessageWidgetReplyPreview
            messageId="m-prehydrate"
            replies={[
              {
                widgetId: liveWidget.id,
                title: "Tokyo, JP",
                kind: "custom_ui",
                subtitle: "Launch",
                size: "large",
              },
            ]}
            workspaceId="workspace-a"
          />
        </div>
      ),
      { loaded: false }
    );
    await act(async () => clock.advanceFrames(2));
    const pendingBtn = screen.getByRole("button", { name: "Tokyo, JP, Launch" });
    const pendingThumb = thumbOf(pendingBtn);
    expect(pendingBtn).toBeDisabled();
    expect(pendingThumb).toHaveAttribute("data-widget-live", "pending");
    expect(pendingThumb).toHaveAttribute("data-size", "large");
    expect(pendingThumb.className).not.toContain("comma-chat-widget-thumb-removed");
    const rect = pendingThumb.getBoundingClientRect();
    expect(Math.round(rect.width)).toBe(82);
    expect(Math.round(rect.height)).toBe(40);
  });

  it("uses overlay hit-target so 2x1 Collabs and DeclarativeUiView with buttons never nest <button> inside <button>", async () => {
    const { recorded } = renderWithHome(
      (spaceStore) => (
        <ChatSidebarProvider>
          <SiblingRouteHost route="tasks" />
          <HomeSpacesHarness spaceStore={spaceStore} />
          <ThreadFileSourceContext
            value={{ conversationId: "cnv_home_router", groupId: "grp_home" }}
          >
            <div className="comma-chat-message-user">
              <MessageWidgetReplyPreview
                messageId="m-overlay"
                replies={[
                  {
                    widgetId: collabsId,
                    title: "Collaborations",
                    kind: "collabs",
                    subtitle: "Home",
                    size: "large",
                  },
                  {
                    widgetId: buttonWidget.id,
                    title: "Deploy Trigger",
                    kind: "custom_ui",
                    subtitle: "Launch",
                    size: "regular",
                  },
                ]}
                workspaceId="workspace-a"
              />
            </div>
          </ThreadFileSourceContext>
        </ChatSidebarProvider>
      ),
      {
        loaded: true,
        withCollabs: true,
        extraWidgets: [buttonWidget],
      }
    );
    await act(async () => clock.advanceFrames(2));

    const collabsHit = screen.getByRole("button", { name: "Collaborations, Home" });
    const collabsThumb = thumbOf(collabsHit);
    expect(collabsThumb).toHaveAttribute("data-widget-live", "true");
    expect(collabsHit.querySelector("button")).toBeNull();
    expect(collabsThumb).toHaveTextContent("Q3 Launch Review");
    await userEvent.click(collabsHit);
    expect(recorded.length).toBeGreaterThan(0);

    const deployHit = screen.getByRole("button", { name: "Deploy Trigger, Launch" });
    const deployThumb = thumbOf(deployHit);
    expect(deployThumb).toHaveAttribute("data-widget-live", "true");
    expect(deployHit.querySelector("button")).toBeNull();
    expect(deployHit).toBeEnabled();
    await userEvent.click(deployHit);
    await act(async () => clock.advanceFrames(2));
    expect(screen.getByTestId("opened-widget-pages")).toHaveTextContent(
      buttonWidget.id
    );
  });

  it("falls back to standalone hydration when ThreadHomeWidgetsProvider is disabled and propagates live meeting updates", async () => {
    const { updateMeeting } = renderWithHome(() => (
      <ThreadHomeWidgetsProvider enabled={false} workspaceId="workspace-a">
        <div className="comma-chat-message-user">
          <MessageWidgetReplyPreview
            messageId="m-disabled-provider"
            replies={[
              {
                widgetId: meetingsId,
                title: "Meetings",
                kind: "meetings",
                subtitle: "Home",
                size: "large",
              },
            ]}
            workspaceId="workspace-a"
          />
        </div>
      </ThreadHomeWidgetsProvider>
    ));
    await act(async () => clock.advanceFrames(2));

    // Must NOT get stuck in "pending" when outer ThreadHomeWidgetsProvider has enabled={false}
    const meetingsHit = screen.getByRole("button", { name: "Meetings, Home" });
    const meetingsThumb = thumbOf(meetingsHit);
    expect(meetingsThumb).toHaveAttribute("data-widget-live", "true");
    expect(meetingsThumb).toHaveTextContent("30");
    expect(meetingsThumb).toHaveTextContent("3");

    // Rescheduling the meeting time & attendee count propagates live (not swallowed by lossy memo)
    await act(async () => {
      updateMeeting(45, 7);
      await Promise.resolve();
    });
    await act(async () => clock.advanceFrames(2));
    expect(meetingsThumb).toHaveTextContent("45");
    expect(meetingsThumb).toHaveTextContent("7");
  });

  it("mounts 64 thumbnails under ThreadHomeWidgetsProvider with zero IntersectionObserver allocations", async () => {
    const OrigIO = window.IntersectionObserver;
    let ioCount = 0;
    window.IntersectionObserver = class extends OrigIO {
      constructor(cb: IntersectionObserverCallback, opts?: IntersectionObserverInit) {
        ioCount += 1;
        super(cb, opts);
      }
    };
    try {
      const replies = Array.from({ length: 64 }, (_, i) => ({
        widgetId: i % 2 === 0 ? liveWidget.id : meetingsId,
        title: i % 2 === 0 ? "Tokyo, JP" : "Meetings",
        kind: i % 2 === 0 ? "custom_ui" : "meetings",
        subtitle: i % 2 === 0 ? "Launch" : "Home",
        size: "large" as const,
      }));
      renderWithHome(() => (
        <ThreadHomeWidgetsProvider enabled workspaceId="workspace-a">
          <div className="comma-chat-message-user">
            {replies.map((r, i) => (
              <MessageWidgetReplyPreview
                key={`msg-${i}`}
                messageId={`msg-${i}`}
                replies={[r]}
                workspaceId="workspace-a"
              />
            ))}
          </div>
        </ThreadHomeWidgetsProvider>
      ));
      await act(async () => clock.advanceFrames(2));
      expect(screen.getAllByTestId("chat-message-widget-reply")).toHaveLength(64);
      expect(ioCount).toBe(0);
    } finally {
      window.IntersectionObserver = OrigIO;
    }
  });
});
