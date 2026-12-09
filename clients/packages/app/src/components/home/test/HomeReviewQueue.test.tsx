import { initializeCommaI18n } from "@comma/i18n";
import { CommaI18nProvider } from "@comma/i18n/react";
import { installNativeBridgeMock } from "@comma/test-utils/native-bridge";
import { act, fireEvent, render, screen, within } from "@comma/test-utils/render";
import { stubProperty } from "@comma/test-utils/stub-property";
import { installUiClock } from "@comma/ui/clock";
import { createVirtualUiClock } from "@comma/ui/clock/virtual";
import { Toaster, toast } from "@comma/ui/components/toast";
import userEvent from "@testing-library/user-event";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import {
  ChatSidebarProvider,
  useChatSidebarActions,
  useChatSidebarOpen,
} from "../../chat-sidebar/ChatSidebarContext";
import type {
  RecommendationEnvelope,
  RecommendationSource,
} from "@comma/recommendation-contract";
import {
  DISMISS_UNDO_WINDOW_MS,
  type HomeDeskBriefing,
  HomeFirstPrinciples,
} from "../HomeFirstPrinciples";
import {
  FLOATING_LAYOUT_STORAGE_KEY,
  readFloatingLayoutEnabled,
  setFloatingLayoutEnabled,
} from "../floatingLayoutPreference";
import {
  buildHomeReviewItems,
  buildReviewExecutePrompt,
  cleanRecommendationText,
  parseFieldDiffLines,
  pickActionLabel,
  type HomeReviewItem,
} from "../homeReviewModels";
import {
  clearSnoozedReviewItems,
  getSnoozePresets,
  readSnoozedReviewItems,
  snoozeReviewItem,
  unsnoozeReviewItem,
} from "../reviewSnooze";

const FIXED_NOW = Date.UTC(2026, 11, 1, 14, 0, 0);

let restoreClock: (() => void) | undefined;
let clock: ReturnType<typeof createVirtualUiClock>;

beforeEach(() => {
  const virtual = createVirtualUiClock({ start: FIXED_NOW });
  clock = virtual;
  restoreClock = installUiClock(virtual);
  localStorage.clear();
  clearSnoozedReviewItems();
  initializeCommaI18n(["en"]);
});

afterEach(() => {
  act(() => toast.dismissAll());
  clearSnoozedReviewItems();
  localStorage.clear();
  restoreClock?.();
  restoreClock = undefined;
});

function sampleItems(): HomeReviewItem[] {
  return [
    {
      id: "routine:mail:northwind",
      kind: "routine",
      snoozeKey: "https://mail.example.com/1",
      title: "Northwind asked 3 questions after yesterday's demo",
      reason: "Gmail follow-up waiting 18h",
      sourceLabel: "Gmail",
      sourceUrl: "https://mail.example.com/1",
      body: {
        kind: "draft_reply",
        draft: {
          body: "Hi Priya,\n\nYes, SSO is included on Business.\n\nBest,\nLin",
          cc: "Dana Park",
          recipient: "priya@northwind.example",
          subject: "Re: Follow-up questions from yesterday's demo",
        },
      },
      primaryAction: { kind: "send_reply", label: "Send reply" },
      discussPrompt: "Reply to Northwind follow-up",
    },
    {
      id: "task:launch-diff",
      kind: "task",
      snoozeKey: "task-launch-diff",
      title: "Two launch decisions are blocking Thursday's review",
      reason: "Worker finished and is waiting for your review",
      sourceLabel: "Task",
      body: {
        kind: "field_diff",
        diff: {
          commentDraft: "Assigning to Dana ahead of beta launch.",
          fields: [
            { field: "Assignee", from: "Unassigned", to: "Dana Park" },
            { field: "Status", from: "Triage", to: "In progress" },
          ],
          referenceLabel: "COMMA-172 Pricing page for launch",
        },
      },
      primaryAction: { kind: "apply_changes", label: "Apply changes" },
      discussPrompt: "Discuss launch decisions",
    },
    {
      id: "routine:auto:monday",
      kind: "routine",
      snoozeKey: "auto:monday-pipeline",
      title: "You've asked for the same pipeline summary 4 Mondays in a row",
      reason: "Detected recurring weekly request",
      sourceLabel: "Comma",
      body: {
        kind: "automation_proposal",
        spec: {
          name: "Monday pipeline digest",
          prompt: "Summarize deals that changed stage last week.",
          schedule: "Weekly on Monday at 8:00 AM",
          scope: "Sales pipeline",
        },
      },
      primaryAction: { kind: "create_automation", label: "Create automation" },
      discussPrompt: "Create Monday pipeline digest automation",
    },
  ];
}

describe("reviewSnooze & parseFieldDiffLines", () => {
  it("persists, filters expired entries, and unsnoozes per workspace", () => {
    const presets = getSnoozePresets(FIXED_NOW, "en", {
      laterToday: "Later today",
      tomorrow: "Tomorrow",
      nextWeek: "Next week",
    });
    expect(presets).toHaveLength(3);
    expect(presets[0]!.until).toBeGreaterThan(FIXED_NOW);
    expect(presets[1]!.until).toBeGreaterThan(presets[0]!.until);

    snoozeReviewItem({
      key: "item-1",
      kind: "routine",
      label: "Later today 8:00 PM",
      title: "Reply to demo mail",
      until: FIXED_NOW + 60_000,
      workspaceId: "ws-1",
    });
    expect(readSnoozedReviewItems("ws-1", FIXED_NOW)).toHaveLength(1);
    expect(readSnoozedReviewItems("ws-2", FIXED_NOW)).toHaveLength(0);
    expect(readSnoozedReviewItems("ws-1", FIXED_NOW + 120_000)).toHaveLength(0);

    unsnoozeReviewItem("ws-1", "routine", "item-1");
    expect(readSnoozedReviewItems("ws-1", FIXED_NOW)).toHaveLength(0);
  });

  it("extracts Before -> After diffs from Worker summaries", () => {
    const diffs = parseFieldDiffLines(
      "- Assignee: Unassigned -> Dana Park\n- Priority: Medium → High\nNote: Ready."
    );
    expect(diffs).toEqual([
      { field: "Assignee", from: "Unassigned", to: "Dana Park" },
      { field: "Priority", from: "Medium", to: "High" },
    ]);
  });

  it("cleans angle-bracket mailto/URLs and keeps non-reply Outlook alerts as task_action", () => {
    const cleaned = cleanRecommendationText(
      "Verify new sign-in on account\nSomeone signed in to lin@example.com<mailto:lin@example.com> via iforgot.example.com<iforgot.example.com>.\nhttps://outlook.live.com/owa/?ItemID=FAKE123",
      "Verify new sign-in on account"
    );
    expect(cleaned).not.toContain("<mailto:");
    expect(cleaned).not.toContain("<iforgot.example.com>");
    expect(cleaned).not.toContain("https://outlook.live.com");
    expect(cleaned).toContain("lin@example.com");

    const built = buildHomeReviewItems({
      cards: [
        {
          fallbackText: "Verify new sign-in on account",
          id: "card-outlook",
          sourceIds: ["conn-outlook"],
          template: "text-list@1",
          title: "Microsoft Outlook",
          items: [
            {
              id: "row-1",
              action: {
                label: "Verify new sign-in on account",
                prompt:
                  "Verify new sign-in on account\n\nhttps://outlook.live.com/owa/?ItemID=FAKE123",
                requiresConfirmation: true,
                type: "send_to_comma",
              },
              parts: [
                {
                  kind: "inline-link",
                  link: {
                    href: "https://outlook.live.com/owa/?ItemID=FAKE123",
                    label: "Verify new sign-in on account",
                    objective: "Verify new sign-in on account",
                    quote: [
                      {
                        runs: [
                          {
                            kind: "text",
                            text: "Recent sign-in for lin@example.com<mailto:lin@example.com> on a new device. Visit support.example.com<support.example.com/kb/123>.",
                          },
                        ],
                      },
                    ],
                    sourceId: "conn-outlook",
                  },
                },
              ],
            },
          ],
        },
      ],
      copy: {
        applyChanges: "Apply changes",
        approveTask: "Approve",
        createAutomation: "Create routine",
        openLink: "Open link",
        postReply: "Post reply",
        sendReply: "Send reply",
        startTask: "Start task",
        taskNeedsReviewReason: "Waiting for review",
        taskSourceLabel: "Task",
      },
      sources: [
        {
          appId: "outlook",
          appName: "Microsoft Outlook",
          connectionId: "conn-outlook",
          enabled: true,
          kind: "managed_oauth",
          label: "Microsoft Outlook",
        },
      ],
      tasks: [],
    });

    expect(built).toHaveLength(1);
    expect(built[0]!.body.kind).toBe("task_action");
    expect(built[0]!.primaryAction).toEqual(
      expect.objectContaining({ kind: "start_task", label: "Start task" })
    );
    if (built[0]!.body.kind === "task_action") {
      expect(built[0]!.body.summary).toContain("lin@example.com");
      expect(built[0]!.body.summary).not.toContain("<mailto:");
      expect(built[0]!.body.summary).not.toContain("https://outlook.live.com");
    }
  });
});

describe("HomeFirstPrinciples (Two-Hemisphere Executive Desk)", () => {
  it("renders a scrollable editorial card feed alongside router chat with anchor focus, discuss, mark-done, execute+undo, and deck collapse", async () => {
    const user = userEvent.setup();
    const onExecute = vi.fn();
    const onDiscuss = vi.fn();
    const items = sampleItems();

    render(
      <CommaI18nProvider>
        <Toaster />
        <HomeFirstPrinciples
          items={items}
          onDiscuss={onDiscuss}
          onExecute={onExecute}
          renderRouterChat={({
            activeItemId,
            focusItem,
            onClearStagedContext,
            stagedContext,
          }) => (
            <div>
              <button
                data-testid="proactive-jump-diff"
                onClick={() => focusItem("task:launch-diff")}
                type="button"
              >
                Jump to diff ({activeItemId})
              </button>
              {stagedContext ? (
                <div data-testid="left-staged-context">
                  <span>{stagedContext.label}</span>
                  <button onClick={onClearStagedContext} type="button">
                    Clear
                  </button>
                </div>
              ) : null}
            </div>
          )}
          workspaceId="ws-1"
        />
      </CommaI18nProvider>
    );

    // All decision items render directly in the normal vertical scrollable feed
    expect(screen.getByTestId("fp-card-feed")).toBeVisible();
    expect(screen.getByTestId("fp-card-routine:mail:northwind")).toBeVisible();
    expect(screen.getByTestId("fp-card-task:launch-diff")).toBeVisible();
    expect(screen.getByTestId("fp-card-routine:auto:monday")).toBeVisible();

    // A proactive anchor inside Router Chat focuses the target card in the feed
    await user.click(screen.getByTestId("proactive-jump-diff"));
    expect(screen.getByTestId("fp-card-task:launch-diff")).toHaveAttribute(
      "data-focused",
      "true"
    );

    // The chat icon attaches context to Router Chat without hiding the feed
    await user.click(screen.getByTestId("fp-discuss-routine:auto:monday"));
    expect(screen.getByTestId("left-staged-context")).toHaveTextContent(
      "You've asked for the same pipeline summary"
    );
    expect(screen.getByTestId("fp-card-routine:auto:monday")).toBeVisible();

    // A Task's card is done by its main action and talked to in its own
    // conversation: it has no chat or dismiss button, only Remind later.
    const taskCard = screen.getByTestId("fp-card-task:launch-diff");
    expect(within(taskCard).queryByTestId("fp-discuss-task:launch-diff")).toBeNull();
    expect(within(taskCard).queryByTestId("fp-dismiss-task:launch-diff")).toBeNull();
    expect(within(taskCard).queryByTestId("fp-more-task:launch-diff")).toBeNull();
    expect(within(taskCard).getByTestId("fp-snooze-task:launch-diff")).toBeVisible();

    // Clicking the check icon marks a card done with Undo, and Undo restores it
    await user.click(screen.getByTestId("fp-dismiss-routine:auto:monday"));
    expect(screen.queryByTestId("fp-card-routine:auto:monday")).toBeNull();
    await screen.findByTestId("fp-settled-banner");
    await user.click(screen.getByTestId("fp-settled-undo"));
    expect(screen.getByTestId("fp-card-routine:auto:monday")).toBeVisible();

    // A sent reply cannot be taken back: the note says it was sent, offers no
    // Undo, and fades by itself.
    await user.click(screen.getByTestId("fp-primary-routine:mail:northwind"));
    await screen.findByTestId("fp-settled-banner");
    expect(screen.queryByTestId("fp-card-routine:mail:northwind")).toBeNull();
    expect(screen.queryByTestId("fp-settled-undo")).toBeNull();
    act(() => clock.advance(4000));
    expect(screen.queryByTestId("fp-settled-banner")).toBeNull();

    // No deck-local fold button: the deck folds from Home's native seam.
    expect(screen.queryByTestId("fp-deck-toggle")).toBeNull();
  });

  it("folds the trailing deck from the native seam handle and brings it back", async () => {
    const user = userEvent.setup();
    render(
      <CommaI18nProvider>
        <HomeFirstPrinciples
          items={sampleItems()}
          onExecute={vi.fn()}
          renderRouterChat={({ deckCollapsed }) => (
            <div data-testid="router-deck-state">{String(deckCollapsed)}</div>
          )}
          workspaceId="ws-1"
        />
      </CommaI18nProvider>
    );

    const deck = screen.getByTestId("home-tasks-rail");
    const handle = screen.getByTestId("home-tasks-rail-handle");
    // Router Chat leads the desk; the deck follows it in reading order.
    expect(
      screen.getByTestId("fp-router-hemisphere").compareDocumentPosition(deck) &
        Node.DOCUMENT_POSITION_FOLLOWING
    ).toBeTruthy();
    expect(deck).toHaveAttribute("data-folded", "false");
    expect(handle).toHaveAttribute("aria-expanded", "true");
    expect(handle).toHaveAttribute("aria-controls", deck.id);

    await user.click(handle);
    expect(deck).toHaveAttribute("data-folded", "true");
    expect(handle).toHaveAttribute("aria-expanded", "false");
    expect(screen.getByTestId("router-deck-state")).toHaveTextContent("true");
    expect(screen.getByTestId("home-first-principles")).toHaveAttribute(
      "data-deck-collapsed",
      "true"
    );
    // The fold is the reader's choice on this desk and survives a reload,
    // apart from the three-column Home's rails.
    expect(localStorage.getItem("comma.home.deskCollapsed")).toBe("1");
    expect(localStorage.getItem("comma.homeRailCollapsed")).toBeNull();

    await user.click(handle);
    expect(deck).toHaveAttribute("data-folded", "false");
    expect(handle).toHaveAttribute("aria-expanded", "true");
    expect(screen.getByTestId("router-deck-state")).toHaveTextContent("false");
    expect(localStorage.getItem("comma.home.deskCollapsed")).toBeNull();
  });

  it("opens the deck for a reader who folded the three-column Home's Tasks rail", () => {
    localStorage.setItem("comma.homeRailCollapsed", JSON.stringify({ tasks: true }));
    render(
      <CommaI18nProvider>
        <HomeFirstPrinciples
          items={sampleItems()}
          onExecute={vi.fn()}
          renderRouterChat={() => null}
          workspaceId="ws-1"
        />
      </CommaI18nProvider>
    );

    expect(screen.getByTestId("home-first-principles")).toHaveAttribute(
      "data-deck-collapsed",
      "false"
    );
    expect(screen.getByTestId("home-tasks-rail")).toHaveAttribute(
      "data-folded",
      "false"
    );
    expect(screen.getByTestId("home-tasks-rail-handle")).toHaveAttribute(
      "aria-expanded",
      "true"
    );
  });

  it("unfolds a folded deck when a Router Chat card anchor focuses a card", async () => {
    const user = userEvent.setup();
    localStorage.setItem("comma.home.deskCollapsed", "1");
    render(
      <CommaI18nProvider>
        <HomeFirstPrinciples
          items={sampleItems()}
          onExecute={vi.fn()}
          renderRouterChat={({ focusItem }) => (
            <button
              data-testid="anchor-chip"
              onClick={() => focusItem("routine:auto:monday")}
              type="button"
            >
              Monday digest
            </button>
          )}
          workspaceId="ws-1"
        />
      </CommaI18nProvider>
    );

    expect(screen.getByTestId("home-tasks-rail")).toHaveAttribute(
      "data-folded",
      "true"
    );
    await user.click(screen.getByTestId("anchor-chip"));
    expect(screen.getByTestId("home-tasks-rail")).toHaveAttribute(
      "data-folded",
      "false"
    );
    expect(screen.getByTestId("fp-card-routine:auto:monday")).toHaveAttribute(
      "data-focused",
      "true"
    );
  });

  it("keeps an empty deck open with its seam", () => {
    render(
      <CommaI18nProvider>
        <HomeFirstPrinciples
          items={[]}
          onExecute={vi.fn()}
          onRefreshBriefing={vi.fn()}
          renderRouterChat={({ isEmptyWorkspace }) => (
            <div data-testid="empty-flag">{String(isEmptyWorkspace)}</div>
          )}
          workspaceId="ws-1"
        />
      </CommaI18nProvider>
    );

    // Nothing to decide (or not loaded yet): the deck stays open and
    // says it is cleared, under its title and refresh, and its seam can fold it.
    expect(screen.getByTestId("home-first-principles")).toHaveAttribute(
      "data-deck-collapsed",
      "false"
    );
    expect(screen.getByTestId("home-tasks-rail")).toHaveAttribute(
      "data-folded",
      "false"
    );
    expect(screen.getByTestId("home-tasks-rail-handle")).toHaveAttribute(
      "aria-expanded",
      "true"
    );
    expect(screen.getByRole("heading", { name: "To decide" })).toBeVisible();
    expect(screen.getByTestId("fp-refresh-briefing")).toBeVisible();
    expect(screen.getByTestId("fp-cleared-state")).toHaveTextContent("All caught up");
    expect(screen.getByTestId("empty-flag")).toHaveTextContent("true");
  });

  it("folds the deck away on a desk too narrow for both, cards included", () => {
    // A desk at most 820px wide has no room for the deck beside Router Chat.
    stubProperty(HTMLElement.prototype, "clientWidth", { get: () => 760 });
    render(
      <CommaI18nProvider>
        <HomeFirstPrinciples
          items={sampleItems()}
          onExecute={vi.fn()}
          renderRouterChat={({ deckCollapsed }) => (
            <div data-testid="router-deck-state">{String(deckCollapsed)}</div>
          )}
          workspaceId="ws-1"
        />
      </CommaI18nProvider>
    );

    const desk = screen.getByTestId("home-first-principles");
    expect(desk).toHaveAttribute("data-deck-collapsed", "true");
    expect(desk).not.toHaveAttribute("data-stacked");
    expect(screen.getByTestId("home-tasks-rail")).toHaveAttribute(
      "data-folded",
      "true"
    );
    // Folded by the desk's width, not by the reader: no seam to bring it
    // back, and nothing stored to keep it folded once the desk is wide again.
    expect(screen.queryByTestId("home-tasks-rail-handle")).toBeNull();
    expect(screen.getByTestId("router-deck-state")).toHaveTextContent("true");
    expect(localStorage.getItem("comma.home.deskCollapsed")).toBeNull();
  });

  it("folds and unfolds the deck in the same commit as toggling the right sidebar, without waiting for ResizeObserver", () => {
    // Freeze ResizeObserver so it never delivers a post-paint notification;
    // the desk must still re-measure synchronously in useLayoutEffect when the
    // right sidebar opens/closes or when Home becomes visible again.
    let currentWidth = 1280;
    stubProperty(HTMLElement.prototype, "clientWidth", {
      get: () => currentWidth,
    });
    const observe = vi.fn();
    const disconnect = vi.fn();
    class PassiveResizeObserver {
      observe = observe;
      unobserve = vi.fn();
      disconnect = disconnect;
    }
    vi.stubGlobal("ResizeObserver", PassiveResizeObserver);

    function Harness({ surfaceActive = true }: { surfaceActive?: boolean }) {
      const { toggleActive } = useChatSidebarActions();
      const sidebarOpen = useChatSidebarOpen();
      // Mirrors RightSidebar taking its width in one step in the commit.
      currentWidth = surfaceActive ? (sidebarOpen ? 760 : 1280) : 0;
      return (
        <>
          <button
            data-testid="toggle-sidebar"
            onClick={() => toggleActive()}
            type="button"
          >
            toggle
          </button>
          <HomeFirstPrinciples
            items={sampleItems()}
            onExecute={vi.fn()}
            renderRouterChat={({ deckCollapsed }) => (
              <div data-testid="router-deck-state">{String(deckCollapsed)}</div>
            )}
            surfaceActive={surfaceActive}
            workspaceId="ws-1"
          />
        </>
      );
    }

    try {
      const view = render(
        <CommaI18nProvider>
          <ChatSidebarProvider>
            <Harness />
          </ChatSidebarProvider>
        </CommaI18nProvider>
      );

      const desk = screen.getByTestId("home-first-principles");
      const rail = screen.getByTestId("home-tasks-rail");
      expect(desk).toHaveAttribute("data-deck-collapsed", "false");
      expect(rail).toHaveAttribute("data-folded", "false");

      // Opening the right sidebar shrinks the desk below 820px: deck folds in the same commit.
      fireEvent.click(screen.getByTestId("toggle-sidebar"));
      expect(desk).toHaveAttribute("data-deck-collapsed", "true");
      expect(rail).toHaveAttribute("data-folded", "true");
      expect(screen.getByTestId("router-deck-state")).toHaveTextContent("true");

      // Closing the right sidebar widens the desk back: deck unfolds in the same commit.
      fireEvent.click(screen.getByTestId("toggle-sidebar"));
      expect(desk).toHaveAttribute("data-deck-collapsed", "false");
      expect(rail).toHaveAttribute("data-folded", "false");
      expect(screen.getByTestId("router-deck-state")).toHaveTextContent("false");

      // Toggling while Home is hidden (content-visibility: hidden -> width 0)
      // and returning to Home must also measure synchronously on return.
      view.rerender(
        <CommaI18nProvider>
          <ChatSidebarProvider>
            <Harness surfaceActive={false} />
          </ChatSidebarProvider>
        </CommaI18nProvider>
      );
      fireEvent.click(screen.getByTestId("toggle-sidebar"));
      view.rerender(
        <CommaI18nProvider>
          <ChatSidebarProvider>
            <Harness surfaceActive />
          </ChatSidebarProvider>
        </CommaI18nProvider>
      );
      expect(desk).toHaveAttribute("data-deck-collapsed", "true");
      expect(rail).toHaveAttribute("data-folded", "true");
    } finally {
      vi.unstubAllGlobals();
    }
  });

  it("defaults the floating Router & split workspace flag on, ignores retired home desk storage, and persists opt-out", () => {
    localStorage.setItem("comma.home.desk.v1", "0");
    expect(readFloatingLayoutEnabled()).toBe(true);
    setFloatingLayoutEnabled(false);
    expect(readFloatingLayoutEnabled()).toBe(false);
    expect(localStorage.getItem(FLOATING_LAYOUT_STORAGE_KEY)).toBe("0");
    setFloatingLayoutEnabled(true);
    expect(readFloatingLayoutEnabled()).toBe(true);
    expect(localStorage.getItem(FLOATING_LAYOUT_STORAGE_KEY)).toBeNull();
  });

  it("includes the year when an origin timestamp is from a previous year", () => {
    const priorYearTs = Date.UTC(2025, 11, 29, 12, 0, 0);
    const sameYearTs = FIXED_NOW - 3 * 24 * 60 * 60_000;
    const baseItem = sampleItems()[0]!;

    const priorYearItem: HomeReviewItem = {
      ...baseItem,
      id: "routine:linear:prior-year",
      title: "Prior year Linear issue",
      origin: {
        occurredAt: priorYearTs,
        relationship: "assigned",
      },
      body: {
        kind: "task_action",
        summary: "Status Todo",
      },
    };

    const sameYearItem: HomeReviewItem = {
      ...baseItem,
      id: "routine:linear:same-year",
      title: "Same year Linear issue",
      origin: {
        occurredAt: sameYearTs,
        relationship: "assigned",
      },
      body: {
        kind: "task_action",
        summary: "Status Todo",
      },
    };

    const invalidTimeItem: HomeReviewItem = {
      ...baseItem,
      id: "routine:linear:invalid-time",
      title: "Out-of-range timestamp Linear issue",
      origin: {
        occurredAt: 1e20,
        relationship: "assigned",
      },
      body: {
        kind: "task_action",
        summary: "Status Todo",
      },
    };

    render(
      <CommaI18nProvider>
        <HomeFirstPrinciples
          items={[priorYearItem, sameYearItem, invalidTimeItem]}
          onExecute={vi.fn()}
          onOpenUrl={vi.fn()}
          renderRouterChat={() => <div />}
          workspaceId="ws-origin-time"
        />
      </CommaI18nProvider>
    );

    expect(screen.getByTestId(`fp-origin-${priorYearItem.id}`)).toHaveTextContent(
      "2025"
    );
    expect(screen.getByTestId(`fp-origin-${sameYearItem.id}`)).not.toHaveTextContent(
      String(new Date(FIXED_NOW).getFullYear())
    );
    expect(screen.queryByTestId(`fp-origin-${invalidTimeItem.id}`)).toBeNull();
  });
});

const routineItem: HomeReviewItem = {
  id: "routine:card:row",
  kind: "routine",
  snoozeKey: "https://mail.example.com/2",
  title: "Summarise the open pricing questions",
  reason: "Gmail",
  sourceLabel: "Gmail",
  sourceUrl: "https://mail.example.com/2",
  dismissSource: { sourceId: "conn-mail", sourceUrl: "https://mail.example.com/2" },
  body: { kind: "task_action", summary: "Three customers asked about yearly plans." },
  primaryAction: {
    kind: "start_task",
    label: "Ask Comma",
    prompt: "Summarise the open pricing questions",
  },
  discussPrompt: "Summarise the open pricing questions",
};

function renderDeck(
  props: Partial<Parameters<typeof HomeFirstPrinciples>[0]> = {},
  items: HomeReviewItem[] = [routineItem]
) {
  const onDismiss = vi.fn(async () => true as boolean);
  const onExecute = vi.fn();
  const view = render(
    <CommaI18nProvider>
      <HomeFirstPrinciples
        items={items}
        onDismiss={onDismiss}
        onExecute={onExecute}
        renderRouterChat={() => <div />}
        workspaceId="ws-undo"
        {...props}
      />
    </CommaI18nProvider>
  );
  return { ...view, onDismiss, onExecute };
}

describe("Home decision deck: actions, Undo and refresh", () => {
  it("reads the server's generic prompt label as no verb, keeping a real one", () => {
    expect(pickActionLabel("Use prompt", "Pricing questions", "Ask Comma")).toBe(
      "Ask Comma"
    );
    expect(pickActionLabel("  填入输入框 ", "价格问题", "让 Comma 处理")).toBe(
      "让 Comma 处理"
    );
    expect(pickActionLabel("Merge PR", "PR #12", "Ask Comma")).toBe("Merge PR");
    expect(pickActionLabel("Pricing questions", "Pricing questions", "Ask Comma")).toBe(
      "Ask Comma"
    );
  });

  it("holds a dismiss for the Undo window: Undo inside it sends nothing", async () => {
    const user = userEvent.setup();
    const { onDismiss } = renderDeck();
    await user.click(screen.getByTestId("fp-dismiss-routine:card:row"));
    expect(screen.queryByTestId("fp-card-routine:card:row")).toBeNull();
    expect(screen.getByTestId("fp-settled-banner")).toHaveTextContent(
      "Marked done: Summarise the open pricing questions"
    );
    act(() => clock.advance(DISMISS_UNDO_WINDOW_MS - 1));
    expect(onDismiss).not.toHaveBeenCalled();

    await user.click(screen.getByTestId("fp-settled-undo"));
    expect(screen.getByTestId("fp-card-routine:card:row")).toBeVisible();
    act(() => clock.advance(DISMISS_UNDO_WINDOW_MS * 2));
    expect(onDismiss).not.toHaveBeenCalled();
  });

  it("sends a dismiss when its window ends, and brings the card back if the server keeps it", async () => {
    const user = userEvent.setup();
    const { onDismiss } = renderDeck();
    onDismiss.mockResolvedValueOnce(false);
    await user.click(screen.getByTestId("fp-dismiss-routine:card:row"));
    await act(async () => clock.advance(DISMISS_UNDO_WINDOW_MS));
    expect(onDismiss).toHaveBeenCalledTimes(1);
    expect(onDismiss).toHaveBeenCalledWith(routineItem);
    expect(screen.queryByTestId("fp-settled-banner")).toBeNull();
    // The server refused: the card is back.
    expect(screen.getByTestId("fp-card-routine:card:row")).toBeVisible();
  });

  it("sends a waiting dismiss when Home goes away", async () => {
    const user = userEvent.setup();
    const { onDismiss, unmount } = renderDeck();
    await user.click(screen.getByTestId("fp-dismiss-routine:card:row"));
    expect(onDismiss).not.toHaveBeenCalled();
    unmount();
    expect(onDismiss).toHaveBeenCalledWith(routineItem);
  });

  it("flushes and awaits a waiting dismiss before triggering a manual briefing refresh", async () => {
    const user = userEvent.setup();
    let resolveDismiss!: (ok: boolean) => void;
    const onDismiss = vi.fn(
      () =>
        new Promise<boolean>((resolve) => {
          resolveDismiss = resolve;
        })
    );
    const onRefreshBriefing = vi.fn();
    renderDeck({ onDismiss, onRefreshBriefing });

    await user.click(screen.getByTestId("fp-dismiss-routine:card:row"));
    expect(onDismiss).not.toHaveBeenCalled();
    expect(screen.getByTestId("fp-settled-banner")).toBeVisible();

    await user.click(screen.getByTestId("fp-refresh-briefing"));
    expect(onDismiss).toHaveBeenCalledTimes(1);
    expect(onDismiss).toHaveBeenCalledWith(routineItem);
    expect(onRefreshBriefing).not.toHaveBeenCalled();
    expect(screen.queryByTestId("fp-settled-banner")).toBeNull();

    await act(async () => {
      resolveDismiss(true);
    });
    expect(onRefreshBriefing).toHaveBeenCalledTimes(1);
  });

  it("flushes a waiting dismiss on pagehide without duplicating on unmount", async () => {
    const user = userEvent.setup();
    const { onDismiss, unmount } = renderDeck();
    await user.click(screen.getByTestId("fp-dismiss-routine:card:row"));
    expect(onDismiss).not.toHaveBeenCalled();

    act(() => {
      window.dispatchEvent(new Event("pagehide"));
      window.dispatchEvent(new Event("pagehide"));
    });
    expect(onDismiss).toHaveBeenCalledTimes(1);
    expect(onDismiss).toHaveBeenCalledWith(routineItem);

    unmount();
    expect(onDismiss).toHaveBeenCalledTimes(1);
  });

  it("keys local dismissal by source identity so a refreshed item reusing the same row id stays visible", async () => {
    const user = userEvent.setup();
    const { onDismiss, rerender } = renderDeck();
    await user.click(screen.getByTestId("fp-dismiss-routine:card:row"));
    await act(async () => clock.advance(DISMISS_UNDO_WINDOW_MS));
    expect(onDismiss).toHaveBeenCalledTimes(1);

    const replacement: HomeReviewItem = {
      ...routineItem,
      title: "Review the new security follow-up",
      snoozeKey: "https://mail.example.com/3",
      sourceUrl: "https://mail.example.com/3",
      dismissSource: {
        sourceId: "conn-mail",
        sourceUrl: "https://mail.example.com/3",
      },
    };
    rerender(
      <CommaI18nProvider>
        <HomeFirstPrinciples
          items={[replacement]}
          onDismiss={onDismiss}
          onExecute={vi.fn()}
          renderRouterChat={() => <div />}
          workspaceId="ws-undo"
        />
      </CommaI18nProvider>
    );
    expect(screen.getByTestId("fp-card-routine:card:row")).toHaveTextContent(
      "Review the new security follow-up"
    );
  });

  it("undoes a snooze by bringing the card back from later", async () => {
    const user = userEvent.setup();
    renderDeck();
    await user.click(screen.getByTestId("fp-snooze-routine:card:row"));
    await user.click(await screen.findByRole("menuitem", { name: /Tomorrow/ }));
    expect(screen.queryByTestId("fp-card-routine:card:row")).toBeNull();
    expect(readSnoozedReviewItems("ws-undo")).toHaveLength(1);

    await user.click(screen.getByTestId("fp-settled-undo"));
    expect(screen.getByTestId("fp-card-routine:card:row")).toBeVisible();
    expect(readSnoozedReviewItems("ws-undo")).toHaveLength(0);
  });

  it("offers no Undo after asking Comma or approving a Task", async () => {
    const user = userEvent.setup();
    const approve: HomeReviewItem = {
      ...routineItem,
      id: "task:approve",
      kind: "task",
      snoozeKey: "approve",
      title: "Ship the pricing page",
      body: { kind: "task_action", summary: "Ready." },
      primaryAction: { kind: "approve_task", label: "Mark as done" },
    };
    const { onExecute } = renderDeck({}, [routineItem, approve]);
    await user.click(screen.getByTestId("fp-primary-routine:card:row"));
    expect(onExecute).toHaveBeenCalledWith(routineItem, undefined);
    expect(screen.getByTestId("fp-settled-banner")).toBeVisible();
    expect(screen.queryByTestId("fp-settled-undo")).toBeNull();

    await user.click(screen.getByTestId("fp-primary-task:approve"));
    expect(screen.getByTestId("fp-settled-banner")).toHaveTextContent(
      "Ship the pricing page"
    );
    expect(screen.queryByTestId("fp-settled-undo")).toBeNull();
  });

  it("names the chat button for what it does", () => {
    renderDeck();
    expect(screen.getByTestId("fp-discuss-routine:card:row")).toHaveAccessibleName(
      "Edit in chat"
    );
  });

  it("refreshes the briefing from the deck's header, and waits while one is made", async () => {
    const user = userEvent.setup();
    const onRefreshBriefing = vi.fn();
    const { rerender } = renderDeck({ onRefreshBriefing });
    await user.click(screen.getByRole("button", { name: "Refresh briefing" }));
    expect(onRefreshBriefing).toHaveBeenCalledTimes(1);

    rerender(
      <CommaI18nProvider>
        <HomeFirstPrinciples
          isRefreshingBriefing
          items={[]}
          onExecute={vi.fn()}
          onRefreshBriefing={onRefreshBriefing}
          renderRouterChat={() => <div />}
          workspaceId="ws-undo"
        />
      </CommaI18nProvider>
    );
    expect(screen.getByTestId("fp-cleared-state")).toBeVisible();
    expect(screen.getByRole("button", { name: "Refresh briefing" })).toBeDisabled();
  });
});

describe("Editing a card's proposed text", () => {
  const draftItem: HomeReviewItem = {
    id: "routine:mail:edit",
    kind: "routine",
    snoozeKey: "https://mail.example.com/edit",
    title: "Reply to Northwind",
    sourceLabel: "Gmail",
    body: {
      kind: "draft_reply",
      draft: { body: "Hi Priya,\n\nSSO is included on Business." },
    },
    primaryAction: { kind: "send_reply", label: "Send reply" },
    discussPrompt: "Reply to Northwind",
  };

  it("edits the reply as plain text in place, and Reset beside Send puts it back", async () => {
    const user = userEvent.setup();
    const onExecute = vi.fn();
    render(
      <CommaI18nProvider>
        <HomeFirstPrinciples
          items={[draftItem]}
          onExecute={onExecute}
          renderRouterChat={() => <div />}
          workspaceId="ws-edit"
        />
      </CommaI18nProvider>
    );
    const card = screen.getByTestId("fp-card-routine:mail:edit");
    const field = within(card).getByRole("textbox", { name: "Editable draft" });
    expect(field).toHaveValue("Hi Priya,\n\nSSO is included on Business.");
    // Unchanged, there is nothing to put back.
    expect(within(card).queryByRole("button", { name: "Reset" })).toBeNull();

    await user.click(field);
    await user.type(field, " Thanks!");
    await user.keyboard("{Escape}");
    expect(field).not.toHaveFocus();
    expect(field).toHaveValue("Hi Priya,\n\nSSO is included on Business. Thanks!");

    await user.click(within(card).getByTestId("fp-primary-routine:mail:edit"));
    expect(onExecute).toHaveBeenCalledWith(
      draftItem,
      "Hi Priya,\n\nSSO is included on Business. Thanks!"
    );
  });

  it("puts back the card's text from the footer", async () => {
    const user = userEvent.setup();
    render(
      <CommaI18nProvider>
        <HomeFirstPrinciples
          items={[draftItem]}
          onExecute={vi.fn()}
          renderRouterChat={() => <div />}
          workspaceId="ws-edit"
        />
      </CommaI18nProvider>
    );
    const card = screen.getByTestId("fp-card-routine:mail:edit");
    const field = within(card).getByRole("textbox", { name: "Editable draft" });
    await user.type(field, " Cheers");
    const reset = within(card.querySelector("footer")!).getByRole("button", {
      name: "Reset",
    });
    await user.click(reset);
    expect(field).toHaveValue("Hi Priya,\n\nSSO is included on Business.");
    expect(within(card).queryByRole("button", { name: "Reset" })).toBeNull();
  });

  it("offers an empty comment as a quiet Add a note, folding back if left empty", async () => {
    const user = userEvent.setup();
    render(
      <CommaI18nProvider>
        <HomeFirstPrinciples
          items={[
            {
              ...draftItem,
              id: "task:diff",
              body: {
                kind: "field_diff",
                diff: {
                  commentDraft: "",
                  fields: [
                    { field: "Status", from: "Triage", to: "Doing" },
                    { field: "Owner", from: "None", to: "Dana" },
                  ],
                },
              },
            },
          ]}
          onExecute={vi.fn()}
          renderRouterChat={() => <div />}
          workspaceId="ws-edit"
        />
      </CommaI18nProvider>
    );
    const card = screen.getByTestId("fp-card-task:diff");
    await user.click(within(card).getByRole("button", { name: "Add a note" }));
    const field = within(card).getByRole("textbox", { name: "Comment" });
    expect(field).toHaveFocus();
    await user.keyboard("{Escape}");
    expect(within(card).queryByRole("textbox", { name: "Comment" })).toBeNull();
    expect(within(card).getByRole("button", { name: "Add a note" })).toBeVisible();
  });
});

/** A Routine card whose chat button stages its prompt. */
const routineCard = (id: string, title: string): HomeReviewItem => ({
  id,
  kind: "routine",
  snoozeKey: id,
  title,
  sourceLabel: "Linear",
  body: { kind: "task_action", summary: title },
  primaryAction: { kind: "start_task", label: "Ask Comma", prompt: title },
  discussPrompt: title,
});

describe("A card's chat button and its other actions", () => {
  const first = routineCard("routine:a", "Triage the launch issues");
  const second = routineCard("routine:b", "Summarise the customer bugs");

  function deck(staged: ReadonlySet<string>, onDiscuss = vi.fn()) {
    return (
      <CommaI18nProvider>
        <HomeFirstPrinciples
          items={[first, second]}
          onDiscuss={onDiscuss}
          onExecute={vi.fn()}
          renderRouterChat={() => <div />}
          stagedPromptTexts={staged}
          workspaceId="ws-chat"
        />
      </CommaI18nProvider>
    );
  }

  it("is lit while what it staged is in the composer, and goes out once removed", async () => {
    const user = userEvent.setup();
    const onDiscuss = vi.fn();
    const view = render(deck(new Set(), onDiscuss));
    await user.click(screen.getByTestId("fp-discuss-routine:a"));
    await user.click(screen.getByTestId("fp-discuss-routine:b"));
    expect(onDiscuss).toHaveBeenCalledTimes(2);

    // The composer now holds both cards' text: both buttons are lit.
    view.rerender(
      deck(new Set([first.discussPrompt, second.discussPrompt]), onDiscuss)
    );
    expect(screen.getByTestId("fp-discuss-routine:a")).toHaveAttribute(
      "data-active",
      "true"
    );
    expect(screen.getByTestId("fp-discuss-routine:b")).toHaveAttribute(
      "data-active",
      "true"
    );

    // The reader removes the first card's snippet (its ×): only that one goes out.
    view.rerender(deck(new Set([second.discussPrompt]), onDiscuss));
    expect(screen.getByTestId("fp-discuss-routine:a")).not.toHaveAttribute(
      "data-active"
    );
    expect(screen.getByTestId("fp-discuss-routine:b")).toHaveAttribute(
      "data-active",
      "true"
    );

    // Sent: the composer is empty, nothing stays lit.
    view.rerender(deck(new Set(), onDiscuss));
    expect(screen.getByTestId("fp-discuss-routine:b")).not.toHaveAttribute(
      "data-active"
    );
  });

  it("names the card's other actions in its More menu", async () => {
    const user = userEvent.setup();
    const onDiscuss = vi.fn();
    render(deck(new Set(), onDiscuss));
    await user.click(screen.getByTestId("fp-more-routine:a"));
    await user.click(await screen.findByRole("menuitem", { name: "Edit in chat" }));
    expect(onDiscuss).toHaveBeenCalledWith(first, first.discussPrompt);

    await user.click(screen.getByTestId("fp-more-routine:a"));
    await user.click(await screen.findByRole("menuitem", { name: "Mark as done" }));
    expect(screen.queryByTestId("fp-card-routine:a")).toBeNull();
    expect(screen.getByTestId("fp-settled-banner")).toBeVisible();
  });
});

describe("A suggestion's source", () => {
  it("opens from the card's header, as a Task card's Details do", async () => {
    const user = userEvent.setup();
    const onOpenSource = vi.fn();
    const opens = {
      ...routineCard("routine:mail", "Resubmit the cancellation request"),
      sourceLabel: "Microsoft Outlook",
      sourceUrl: "https://mail.example.com/thread/10482",
    };
    const quiet = { ...routineCard("routine:plain", "Triage the launch issues") };
    render(
      <CommaI18nProvider>
        <HomeFirstPrinciples
          items={[opens, quiet]}
          onExecute={vi.fn()}
          onOpenSource={onOpenSource}
          renderRouterChat={() => <div />}
          workspaceId="ws-source"
        />
      </CommaI18nProvider>
    );
    const card = screen.getByTestId("fp-card-routine:mail");
    const open = within(card).getByRole("button", {
      name: "Open in Microsoft Outlook",
    });
    expect(open).toHaveTextContent("Outlook");
    expect(open.closest("header")).not.toBeNull();
    expect(card).not.toHaveTextContent("Open source");
    await user.click(open);
    expect(onOpenSource).toHaveBeenCalledWith(opens);

    // A source with nothing to open is only named there.
    const plain = screen.getByTestId("fp-card-routine:plain");
    expect(within(plain).queryByRole("button", { name: /Open in/ })).toBeNull();
    expect(within(plain).getByText("Linear").closest("header")).not.toBeNull();
  });
});

describe("When a card last changed", () => {
  it("shows in a Task card's header, and a Routine row without a time shows none", () => {
    const [task] = buildHomeReviewItems({
      cards: [],
      copy: {
        applyChanges: "Apply changes",
        approveTask: "Mark as done",
        createAutomation: "Create routine",
        openLink: "Open link",
        postReply: "Post reply",
        sendReply: "Send reply",
        startTask: "Start task",
        taskNeedsReviewReason: "Waiting for review",
        taskSourceLabel: "Task",
      },
      sources: [],
      tasks: [
        {
          activityStatus: "ready_for_review",
          conversationId: "cnv_poster",
          groupId: "grp",
          id: "poster",
          messages: [],
          origin: undefined,
          statusBucket: "needs_review",
          title: "Refine the launch poster",
          updatedAt: FIXED_NOW - 3 * 60 * 60_000,
          workspaceId: "ws-time",
        },
      ],
    });
    render(
      <CommaI18nProvider>
        <HomeFirstPrinciples
          items={[task!, routineCard("routine:plain", "Triage the launch issues")]}
          onExecute={vi.fn()}
          renderRouterChat={() => <div />}
          workspaceId="ws-time"
        />
      </CommaI18nProvider>
    );
    const time = within(screen.getByTestId("fp-card-task:poster")).getByText("3h ago");
    expect(time.closest("header")).not.toBeNull();
    expect(time).toHaveAttribute("datetime", "2026-12-01T11:00:00.000Z");
    expect(
      screen.getByTestId("fp-card-routine:plain").querySelector("time")
    ).toBeNull();
  });
});

describe("A drafted reply's original", () => {
  it("opens from the header like every card's source, not from its To line", async () => {
    const user = userEvent.setup();
    const onOpenUrl = vi.fn();
    const reply: HomeReviewItem = {
      id: "routine:reply-original",
      kind: "routine",
      snoozeKey: "routine:reply-original",
      title: "Reply to Northwind",
      sourceLabel: "Gmail",
      body: {
        kind: "draft_reply",
        draft: {
          body: "Hi Priya, SSO is included on Business.",
          originalLabel: "Re: Follow-up from the demo",
          originalUrl: "https://mail.example.com/thread/2",
          recipient: "priya@northwind.example",
        },
      },
      primaryAction: { kind: "send_reply", label: "Send reply" },
      discussPrompt: "Reply to Northwind",
    };
    render(
      <CommaI18nProvider>
        <HomeFirstPrinciples
          items={[reply]}
          onExecute={vi.fn()}
          onOpenUrl={onOpenUrl}
          renderRouterChat={() => <div />}
          workspaceId="ws-original"
        />
      </CommaI18nProvider>
    );
    const card = screen.getByTestId("fp-card-routine:reply-original");
    expect(
      within(card).queryByRole("button", { name: /Re: Follow-up|Original/ })
    ).toBeNull();
    const open = within(card).getByRole("button", { name: "Open in Gmail" });
    expect(open.closest("header")).not.toBeNull();
    await user.click(open);
    expect(onOpenUrl).toHaveBeenCalledWith("https://mail.example.com/thread/2");
  });
});

describe("Whose words a card shows", () => {
  it("puts a source's words on the quote rail, and a Task's result and Comma's draft off it", () => {
    const suggestion = {
      ...routineCard("routine:issue", "Triage the launch issues"),
      body: {
        kind: "task_action" as const,
        summary: "GLASS-412 still needs the yearly toggle before Thursday.",
      },
    };
    const reply: HomeReviewItem = {
      id: "routine:reply",
      kind: "routine",
      snoozeKey: "routine:reply",
      title: "Reply to Northwind",
      sourceLabel: "Gmail",
      body: {
        kind: "draft_reply",
        draft: {
          body: "Hi Priya, SSO is included on Business.",
          contextExcerpt: "Is SSO included on the Business plan?",
          contextSender: "Priya",
        },
      },
      primaryAction: { kind: "send_reply", label: "Send reply" },
      discussPrompt: "Reply to Northwind",
    };
    const task: HomeReviewItem = {
      id: "task:poster",
      kind: "task",
      snoozeKey: "poster",
      title: "Refine the launch poster",
      sourceLabel: "Task",
      task: {
        activityStatus: "ready_for_review",
        conversationId: "cnv_poster",
        groupId: "grp",
        id: "poster",
        messages: [],
        origin: undefined,
        statusBucket: "needs_review",
        title: "Refine the launch poster",
        updatedAt: 1,
        workspaceId: "ws-quote",
      },
      body: { kind: "task_action", summary: "v2 is ready with the brand font." },
      primaryAction: { kind: "approve_task", label: "Mark as done" },
      discussPrompt: "Refine the launch poster",
    };
    render(
      <CommaI18nProvider>
        <HomeFirstPrinciples
          items={[task, suggestion, reply]}
          onExecute={vi.fn()}
          renderRouterChat={() => <div />}
          workspaceId="ws-quote"
        />
      </CommaI18nProvider>
    );
    expect(
      screen
        .getByText("GLASS-412 still needs the yearly toggle before Thursday.")
        .closest("blockquote")
    ).not.toBeNull();
    expect(
      screen.getByText("Is SSO included on the Business plan?").closest("blockquote")
    ).not.toBeNull();
    expect(
      screen.getByTestId("fp-editor-routine:reply").closest("blockquote")
    ).toBeNull();
    expect(
      screen.getByText("v2 is ready with the brand font.").closest("blockquote")
    ).toBeNull();
  });
});

/**
 * Lays the deck's cards out 100px apart, in order, and records each glide,
 * for the running test.
 */
function measuredDeck() {
  const glides: { id: string | undefined; keyframes: unknown }[] = [];
  stubProperty(HTMLElement.prototype, "animate", {
    value(this: HTMLElement, keyframes: unknown) {
      glides.push({ id: this.dataset.fpCardId, keyframes });
      return { cancel() {}, finished: Promise.resolve() };
    },
  });
  stubProperty(HTMLElement.prototype, "offsetTop", {
    get(this: HTMLElement) {
      if (this.dataset.fpCardId === undefined) return 0;
      const cards = [
        ...(this.parentElement?.querySelectorAll("[data-fp-card-id]") ?? []),
      ];
      return cards.indexOf(this) * 100;
    },
  });
  return glides;
}

const liveDeck = (items: HomeReviewItem[]) => (
  <CommaI18nProvider>
    <HomeFirstPrinciples
      items={items}
      onExecute={vi.fn()}
      renderRouterChat={() => <div />}
      workspaceId="ws-live"
    />
  </CommaI18nProvider>
);

describe("A card that arrives live", () => {
  const first = routineCard("routine:first", "Triage the launch issues");
  const second = routineCard("routine:second", "Summarise the customer bugs");
  const arrival = routineCard("routine:arrival", "Reply to the pricing question");

  it("makes room: the cards below glide down from where they were", () => {
    const glides = measuredDeck();
    const view = render(liveDeck([first, second]));
    // The feed is live two frames after its first paint.
    act(() => clock.advance(64));
    view.rerender(liveDeck([arrival, first, second]));
    expect(glides).toEqual([
      {
        id: "routine:first",
        keyframes: [
          { transform: "translateY(-100px)" },
          { transform: "translateY(0)" },
        ],
      },
      {
        id: "routine:second",
        keyframes: [
          { transform: "translateY(-100px)" },
          { transform: "translateY(0)" },
        ],
      },
    ]);
  });

  it("stays still on its first paint and when motion is reduced", () => {
    const glides = measuredDeck();
    // Cards that are there before the feed is live do not move.
    const early = render(liveDeck([first, second]));
    early.rerender(liveDeck([arrival, first, second]));
    expect(glides).toEqual([]);
    early.unmount();

    stubProperty(window, "matchMedia", {
      value: (query: string) => ({
        matches: query.includes("reduce"),
        media: query,
        addEventListener() {},
        removeEventListener() {},
      }),
    });
    const reduced = render(liveDeck([first, second]));
    act(() => clock.advance(64));
    reduced.rerender(liveDeck([arrival, first, second]));
    expect(glides).toEqual([]);
  });
});

describe("Clearing the deck", () => {
  it("celebrates once when the reader clears the last card, not when it opens empty", async () => {
    const user = userEvent.setup();
    const only = routineCard("routine:last", "Triage the launch issues");
    const view = render(
      <CommaI18nProvider>
        <HomeFirstPrinciples
          items={[only]}
          onExecute={vi.fn()}
          renderRouterChat={() => <div />}
          workspaceId="ws-clear"
        />
      </CommaI18nProvider>
    );
    await user.click(screen.getByTestId("fp-dismiss-routine:last"));
    const cleared = screen.getByTestId("routines-cleared");
    expect(cleared).toHaveAttribute("data-celebrating", "true");
    expect(cleared).toHaveTextContent("All caught up");
    view.unmount();

    render(
      <CommaI18nProvider>
        <HomeFirstPrinciples
          items={[]}
          onExecute={vi.fn()}
          renderRouterChat={() => <div />}
          workspaceId="ws-clear"
        />
      </CommaI18nProvider>
    );
    expect(screen.getByTestId("routines-cleared")).not.toHaveAttribute(
      "data-celebrating"
    );
  });
});

const githubSource: RecommendationSource = {
  appId: "github",
  appName: "GitHub",
  connectionId: "github-account",
  enabled: true,
  kind: "native_mcp_oauth",
  label: "github",
};

/** The member's briefing: `snapshot` made from `sources`, or none yet. */
function briefingOf(
  sources: RecommendationSource[],
  {
    discovering = false,
    lastError,
    snapshot = null,
  }: { discovering?: boolean; lastError?: string; snapshot?: object | null } = {}
): HomeDeskBriefing {
  return {
    discovering,
    envelope: {
      ...(lastError ? { lastError } : {}),
      settings: {
        autoEnableNewSources: true,
        schedule: { enabled: true, hour: 8, minute: 0, timezone: "UTC" },
        sourceRevision: 1,
        sources,
        sourcesCheckedAt: "2026-12-01T00:00:00Z",
      },
      snapshot,
      state: snapshot ? "fresh" : "empty",
    } as RecommendationEnvelope,
  };
}

function briefingDeck(
  briefing: HomeDeskBriefing,
  {
    isRefreshingBriefing = false,
    items = [],
    onConnectApps,
  }: {
    isRefreshingBriefing?: boolean;
    items?: HomeReviewItem[];
    onConnectApps?: () => void;
  } = {}
) {
  return (
    <CommaI18nProvider>
      <HomeFirstPrinciples
        briefing={briefing}
        isRefreshingBriefing={isRefreshingBriefing}
        items={items}
        onConnectApps={onConnectApps}
        onExecute={vi.fn()}
        renderRouterChat={() => <div />}
        workspaceId="ws-brief"
      />
    </CommaI18nProvider>
  );
}

describe("An empty deck before the first briefing", () => {
  it("asks for apps to read where none is connected, and opens where they connect", async () => {
    const user = userEvent.setup();
    const onConnectApps = vi.fn();
    render(briefingDeck(briefingOf([]), { onConnectApps }));

    expect(screen.getByTestId("home-tasks-rail")).toHaveAttribute(
      "data-folded",
      "false"
    );
    const empty = screen.getByTestId("recommendations-empty");
    expect(empty).toHaveTextContent("Connect apps to get your daily briefing");
    // Four sample app marks stand in for the apps a briefing reads.
    expect(empty.querySelectorAll("[data-provider-logo]")).toHaveLength(4);
    expect(screen.queryByTestId("fp-cleared-state")).toBeNull();

    await user.click(within(empty).getByRole("button", { name: "Connect apps" }));
    expect(onConnectApps).toHaveBeenCalledOnce();
  });

  it("says a briefing is being made, its apps looked for, or ready to be made", () => {
    const { rerender } = render(
      briefingDeck(briefingOf([githubSource]), { isRefreshingBriefing: true })
    );
    expect(screen.getByTestId("recommendations-generating")).toHaveTextContent(
      "Generating your briefing…"
    );

    rerender(briefingDeck(briefingOf([], { discovering: true })));
    expect(screen.getByTestId("recommendations-discovering")).toHaveTextContent(
      "Looking for connected apps…"
    );

    rerender(briefingDeck(briefingOf([githubSource])));
    expect(screen.getByTestId("recommendations-ready")).toHaveTextContent(
      "Refresh to generate your first briefing."
    );
    expect(screen.queryByRole("button", { name: "Connect apps" })).toBeNull();

    rerender(
      briefingDeck(briefingOf([githubSource], { lastError: "renderer_declined" }))
    );
    expect(screen.getByTestId("recommendations-ready")).toHaveTextContent(
      "Nothing new in your apps to brief today."
    );
  });

  it("says nothing until the briefing's first read answers", () => {
    render(briefingDeck({ discovering: false, envelope: undefined }));
    expect(screen.getByTestId("home-tasks-rail")).toHaveAttribute(
      "data-folded",
      "false"
    );
    expect(screen.getByTestId("fp-briefing-empty")).toBeEmptyDOMElement();
    expect(screen.queryByTestId("fp-cleared-state")).toBeNull();
  });

  it("is cleared once a briefing was made, or when the reader clears its last card", async () => {
    const user = userEvent.setup();
    const { unmount } = render(
      briefingDeck(
        briefingOf([githubSource], { snapshot: { cards: [], generation: 1 } })
      )
    );
    expect(screen.getByTestId("fp-cleared-state")).toHaveTextContent("All caught up");
    expect(screen.queryByTestId("fp-briefing-empty")).toBeNull();
    unmount();

    render(
      briefingDeck(briefingOf([]), {
        items: [routineCard("routine:only", "Triage the launch issues")],
        onConnectApps: vi.fn(),
      })
    );
    await user.click(screen.getByTestId("fp-dismiss-routine:only"));
    expect(screen.getByTestId("routines-cleared")).toHaveAttribute(
      "data-celebrating",
      "true"
    );
    expect(screen.queryByTestId("recommendations-empty")).toBeNull();
  });

  it("renders verified origin coordinates, explicit Original attribution, and builds link-preserving Router prompts", () => {
    const slackUrl = "https://acme.slack.com/archives/C01/p1796376540000100";
    const built = buildHomeReviewItems({
      cards: [
        {
          fallbackText: "Slack",
          id: "slack",
          sourceIds: ["conn-slack"],
          template: "text-list@1",
          title: "Slack",
          items: [
            {
              id: "item-1",
              action: {
                label: "Use prompt",
                prompt: `Decide whether to hide internal child tasks\n\n${slackUrl}`,
                requiresConfirmation: true,
                type: "send_to_comma",
              },
              parts: [
                {
                  kind: "inline-link",
                  link: {
                    href: slackUrl,
                    label: "Decide whether to hide internal child tasks",
                    objective: "Decide whether to hide internal child tasks",
                    origin: {
                      author: "gemini-monoid",
                      channel: "#comma-app",
                      occurredAt: FIXED_NOW - 30 * 60_000,
                      relationship: "mentioned_you",
                    },
                    quote: [
                      {
                        runs: [
                          {
                            kind: "text",
                            text: "gemini-monoid: Should internal child tasks be hidden from the sidebar?",
                          },
                        ],
                      },
                    ],
                    sourceId: "conn-slack",
                  },
                },
              ],
            },
          ],
        },
      ],
      copy: {
        applyChanges: "Apply changes",
        approveTask: "Mark as done",
        createAutomation: "Create automation",
        openLink: "Open",
        postReply: "Post reply",
        sendReply: "Send reply",
        startTask: "Ask Comma",
        taskNeedsReviewReason: "Waiting for review",
        taskSourceLabel: "Task",
      },
      sources: [
        {
          appId: "slack",
          appName: "Slack",
          connectionId: "conn-slack",
          enabled: true,
          kind: "composio",
          label: "Slack",
        },
      ],
      tasks: [],
    });

    expect(built).toHaveLength(1);
    const item = built[0]!;
    expect(item.origin).toEqual({
      author: "gemini-monoid",
      channel: "#comma-app",
      occurredAt: FIXED_NOW - 30 * 60_000,
      relationship: "mentioned_you",
    });

    // Transparent Router prompts keep verb, origin coordinate, URL, and edited draft.
    const taskPrompt = buildReviewExecutePrompt(item, { isZh: false });
    expect(taskPrompt).toContain("Slack #comma-app");
    expect(taskPrompt).toContain(slackUrl);
    expect(taskPrompt.split(slackUrl)).toHaveLength(2);

    const [mailItem, diffItem] = sampleItems();
    const replyPrompt = buildReviewExecutePrompt(mailItem!, {
      editedText: "Hi Priya, yes SSO is included.",
      isZh: false,
    });
    expect(replyPrompt).toContain("Reply on Gmail");
    expect(replyPrompt).toContain("Hi Priya, yes SSO is included.");
    expect(replyPrompt).toContain("https://mail.example.com/1");

    const diffPrompt = buildReviewExecutePrompt(diffItem!, {
      editedText: "Shipping Thursday.",
      isZh: false,
    });
    expect(diffPrompt).toContain("Assignee: Unassigned -> Dana Park");
    expect(diffPrompt).toContain("Status: Triage -> In progress");
    expect(diffPrompt).toContain("Comment: Shipping Thursday.");

    const onExecute = vi.fn();
    const onOpenUrl = vi.fn();
    render(
      <CommaI18nProvider>
        <HomeFirstPrinciples
          items={[item]}
          onExecute={onExecute}
          onOpenUrl={onOpenUrl}
          renderRouterChat={() => <div />}
          workspaceId="ws-origin"
        />
      </CommaI18nProvider>
    );
    const card = screen.getByTestId(`fp-card-${item.id}`);
    const sourceBtn = within(card).getByTestId(`fp-source-${item.id}`);
    expect(sourceBtn).toHaveTextContent("Slack");
    expect(sourceBtn).toHaveTextContent("#comma-app");
    const origin = within(card).getByTestId(`fp-origin-${item.id}`);
    expect(origin).not.toHaveTextContent("Original");
    expect(origin).toHaveTextContent("gemini-monoid");
    const relBadge = within(origin).getByText("Mentioned you");
    expect(relBadge).toHaveAttribute("data-tone", "mention");
    // Leading duplicate `gemini-monoid:` prefix is stripped inside the blockquote.
    const blockquote = card.querySelector("blockquote");
    expect(blockquote?.textContent).toBe(
      "Should internal child tasks be hidden from the sidebar?"
    );
    // Clicking the card body jumps to the source URL, while footer buttons do not.
    fireEvent.click(blockquote!);
    expect(onOpenUrl).toHaveBeenCalledTimes(1);
    expect(onOpenUrl).toHaveBeenCalledWith(slackUrl);
    fireEvent.click(within(card).getByTestId(`fp-primary-${item.id}`));
    expect(onExecute).toHaveBeenCalledTimes(1);
    expect(onOpenUrl).toHaveBeenCalledTimes(1);
  });

  it("renders unified 4-layer brief cards with selectable options, honest delivery verbs, and collapsed original disclosure", () => {
    const slackUrl = "https://acme.slack.com/archives/C1/p1796376540000100";
    const mailUrl = "https://mail.google.com/mail/u/0/#inbox/msg-2";

    const built = buildHomeReviewItems({
      cards: [
        {
          fallbackText: "Slack",
          id: "card-slack",
          items: [
            {
              action: {
                label: "Use prompt",
                memberTask: true,
                prompt: `Decide v0.4 release timing\n\n${slackUrl}`,
                requiresConfirmation: true,
                sourceId: "conn-slack",
                sourceUrl: slackUrl,
                type: "send_to_comma",
              },
              id: "row-slack",
              parts: [
                {
                  kind: "inline-link",
                  link: {
                    brief: {
                      deliveryMode: "send_as_bot",
                      options: [
                        {
                          draft: "Let's ship v0.4 today.",
                          effect: "reply",
                          label: "Ship today",
                        },
                        {
                          draft: "Wait until the build fix lands.",
                          effect: "reply",
                          label: "Wait for fix",
                        },
                        {
                          draft: "Check the failing CI job first.",
                          effect: "task",
                          label: "Inspect CI",
                        },
                      ],
                      understanding:
                        "Lin asked in #comma-app whether to ship v0.4 today or wait for the fix.",
                    },
                    href: slackUrl,
                    label: "Decide v0.4 release timing",
                    objective: "Decide v0.4 release timing",
                    origin: {
                      author: "lin",
                      channel: "#comma-app",
                      occurredAt: FIXED_NOW - 10 * 60_000,
                      relationship: "mentioned_you",
                    },
                    quote: [
                      {
                        runs: [
                          {
                            kind: "text",
                            text: "lin: Should we ship v0.4 today or wait for the build fix?",
                          },
                        ],
                      },
                    ],
                    sourceId: "conn-slack",
                  },
                },
              ],
            },
          ],
          sourceIds: ["conn-slack"],
          template: "text-list@1",
          title: "Slack",
        },
        {
          fallbackText: "Gmail",
          id: "card-gmail",
          items: [
            {
              action: {
                label: "Use prompt",
                memberTask: true,
                prompt: `Reply on Friday release window\n\n${mailUrl}`,
                requiresConfirmation: true,
                sourceId: "conn-gmail",
                sourceUrl: mailUrl,
                type: "send_to_comma",
              },
              id: "row-gmail",
              parts: [
                {
                  kind: "inline-link",
                  link: {
                    brief: {
                      deliveryMode: "draft",
                      options: [
                        {
                          draft: "Friday 10:00 works on my side.",
                          effect: "reply",
                          label: "Confirm Friday",
                        },
                      ],
                      understanding:
                        "Alex wants confirmation on the Friday 10:00 release window.",
                    },
                    href: mailUrl,
                    label: "Reply on Friday release window",
                    objective: "Reply on Friday release window",
                    origin: {
                      author: "Alex",
                      occurredAt: FIXED_NOW - 20 * 60_000,
                      relationship: "awaiting_your_reply",
                    },
                    quote: [
                      {
                        runs: [{ kind: "text", text: "Can we confirm Friday 10:00?" }],
                      },
                    ],
                    sourceId: "conn-gmail",
                  },
                },
              ],
            },
          ],
          sourceIds: ["conn-gmail"],
          template: "text-list@1",
          title: "Gmail",
        },
      ],
      copy: {
        applyChanges: "Apply changes",
        approveTask: "Mark as done",
        createAutomation: "Create automation",
        openLink: "Open",
        postReply: "Post reply",
        sendReply: "Send reply",
        startTask: "Ask Comma",
        taskNeedsReviewReason: "Waiting for review",
        taskSourceLabel: "Task",
      },
      sources: [
        {
          appId: "slack",
          appName: "Slack",
          connectionId: "conn-slack",
          enabled: true,
          kind: "im_connect",
          label: "Slack",
        },
        {
          appId: "gmail",
          appName: "Gmail",
          connectionId: "conn-gmail",
          enabled: true,
          kind: "managed_oauth",
          label: "Gmail",
        },
      ],
      tasks: [],
    });

    expect(built).toHaveLength(2);
    const [slackItem, gmailItem] = built as [HomeReviewItem, HomeReviewItem];

    const onExecute = vi.fn();
    const onOpenUrl = vi.fn();
    render(
      <CommaI18nProvider>
        <HomeFirstPrinciples
          items={[slackItem, gmailItem]}
          onExecute={onExecute}
          onOpenUrl={onOpenUrl}
          renderRouterChat={() => <div />}
          workspaceId="ws-brief"
        />
      </CommaI18nProvider>
    );

    const slackCard = screen.getByTestId(`fp-card-${slackItem.id}`);
    // Layer 2: Comma understanding is unquoted prose (not in blockquote).
    const understanding = within(slackCard).getByTestId(
      `fp-brief-understanding-${slackItem.id}`
    );
    expect(understanding.closest("blockquote")).toBeNull();
    expect(understanding).toHaveTextContent("ship v0.4 today or wait");

    // Layer 3: Honest button label reflects server-verified deliveryMode (`send_as_bot`).
    const primaryBtn = within(slackCard).getByTestId(`fp-primary-${slackItem.id}`);
    expect(primaryBtn).toHaveTextContent("Reply as Comma in #comma-app");

    // Layer 4: Original message is collapsed by default; toggling does NOT trigger card jump.
    expect(
      within(slackCard).queryByTestId(`fp-original-quote-${slackItem.id}`)
    ).toBeNull();
    fireEvent.click(
      within(slackCard).getByTestId(`fp-original-toggle-${slackItem.id}`)
    );
    expect(
      within(slackCard).getByTestId(`fp-original-quote-${slackItem.id}`)
    ).toHaveTextContent("Should we ship v0.4 today or wait for the build fix?");
    expect(onOpenUrl).not.toHaveBeenCalled();

    // Switching options updates draft & button verb without triggering card jump.
    fireEvent.click(within(slackCard).getByTestId(`fp-brief-option-${slackItem.id}-2`));
    expect(primaryBtn).toHaveTextContent("Ask Comma to handle");
    expect(onOpenUrl).not.toHaveBeenCalled();

    // Switch to option 1 ("Wait for fix"), verify prompt + execute passes selectedOption.
    fireEvent.click(within(slackCard).getByTestId(`fp-brief-option-${slackItem.id}-1`));
    expect(primaryBtn).toHaveTextContent("Reply as Comma in #comma-app");
    const builtPrompt = buildReviewExecutePrompt(slackItem, {
      editedText: "Hold v0.4 until CI is green.",
      isZh: false,
      selectedOption: slackItem.brief!.options[1],
    });
    expect(builtPrompt).toContain("Reply as Comma on Slack #comma-app");
    expect(builtPrompt).toContain("Decision: Wait for fix");
    expect(builtPrompt).toContain("Hold v0.4 until CI is green.");
    expect(builtPrompt).toContain(slackUrl);

    // Gmail card with `draft` deliveryMode shows honest "Save Gmail draft" button.
    const gmailCard = screen.getByTestId(`fp-card-${gmailItem.id}`);
    expect(
      within(gmailCard).getByTestId(`fp-primary-${gmailItem.id}`)
    ).toHaveTextContent("Save Gmail draft");

    // Clicking understanding prose jumps to sourceUrl.
    fireEvent.click(understanding);
    expect(onOpenUrl).toHaveBeenCalledWith(slackUrl);

    fireEvent.click(primaryBtn);
    expect(onExecute).toHaveBeenCalledWith(
      slackItem,
      "Wait until the build fix lands.",
      slackItem.brief!.options[1]
    );
  });

  it("forwards exact connection IDs and routes draft links via onOpenSource", () => {
    const workUrl = "https://mail.google.com/mail/u/0/#inbox/msg-work";
    const personalUrl = "https://mail.google.com/mail/u/0/#inbox/msg-personal";
    const externalUrl = "https://mail.google.com/mail/u/0/#inbox/msg-other";
    const sources: RecommendationSource[] = [
      {
        appId: "gmail",
        appName: "Gmail",
        connectionId: "ca-gmail-work",
        enabled: true,
        kind: "composio",
        label: "Work Gmail",
      },
      {
        appId: "gmail",
        appName: "Gmail",
        connectionId: "ca-gmail-personal",
        enabled: true,
        kind: "composio",
        label: "Personal Gmail",
      },
    ];
    const copy = {
      applyChanges: "Apply changes",
      approveTask: "Mark as done",
      createAutomation: "Create automation",
      openLink: "Open",
      postReply: "Post reply",
      sendReply: "Send reply",
      startTask: "Ask Comma",
      taskNeedsReviewReason: "Waiting for review",
      taskSourceLabel: "Task",
    };

    const built = buildHomeReviewItems({
      cards: [
        {
          fallbackText: "Gmail",
          id: "card-app-level",
          sourceIds: ["gmail"],
          template: "text-list@1",
          title: "Gmail",
          items: [
            {
              id: "row-app-level",
              action: {
                label: "Reply",
                prompt: "Follow up on refund",
                requiresConfirmation: true,
                type: "send_to_comma",
              },
              parts: [
                {
                  kind: "inline-link",
                  link: {
                    href: personalUrl,
                    label: "Support",
                    objective: "Follow up on refund",
                    sourceId: "gmail",
                  },
                },
              ],
            },
          ],
        },
        {
          fallbackText: "Gmail",
          id: "card-open-url",
          sourceIds: ["ca-gmail-work", "ca-gmail-personal"],
          template: "text-list@1",
          title: "Gmail",
          items: [
            {
              id: "row-second-link",
              action: {
                href: personalUrl,
                label: "Open second",
                requiresConfirmation: false,
                type: "open_url",
              },
              parts: [
                {
                  kind: "inline-link",
                  link: {
                    href: workUrl,
                    label: "Work thread",
                    sourceId: "ca-gmail-work",
                  },
                },
                {
                  kind: "inline-link",
                  link: {
                    href: personalUrl,
                    label: "Personal thread",
                    sourceId: "ca-gmail-personal",
                  },
                },
              ],
            },
            {
              id: "row-unrelated-action",
              action: {
                href: externalUrl,
                label: "Open unrelated",
                requiresConfirmation: false,
                type: "open_url",
              },
              parts: [
                {
                  kind: "inline-link",
                  link: {
                    href: workUrl,
                    label: "Work thread",
                    sourceId: "ca-gmail-work",
                  },
                },
              ],
            },
          ],
        },
      ],
      copy,
      sources,
      tasks: [],
    });

    const appLevelItem = built.find(
      (i) => i.id === "routine:card-app-level:row-app-level"
    );
    expect(appLevelItem?.source?.appId).toBe("gmail");
    expect(appLevelItem?.sourceId).toBeUndefined();

    const secondLinkItem = built.find(
      (i) => i.id === "routine:card-open-url:row-second-link"
    );
    expect(secondLinkItem?.sourceId).toBe("ca-gmail-work");
    expect(secondLinkItem?.primaryAction).toMatchObject({
      href: personalUrl,
      kind: "open_url",
      sourceId: "ca-gmail-personal",
    });

    const unrelatedActionItem = built.find(
      (i) => i.id === "routine:card-open-url:row-unrelated-action"
    );
    expect(unrelatedActionItem?.sourceId).toBe("ca-gmail-work");
    expect(unrelatedActionItem?.primaryAction).toEqual({
      href: externalUrl,
      kind: "open_url",
      label: "Open unrelated",
    });

    const draftItem: HomeReviewItem = {
      id: "routine:gmail:draft-personal",
      kind: "routine",
      snoozeKey: personalUrl,
      title: "Reply to personal email",
      reason: "Gmail",
      source: sources[1],
      sourceId: "ca-gmail-personal",
      sourceLabel: "Gmail",
      sourceUrl: personalUrl,
      body: {
        kind: "draft_reply",
        draft: {
          body: "Hi Alex,\n\nThanks for sending this over.\n\nBest,\nLin",
          originalLabel: "Original email",
          originalUrl: personalUrl,
          recipient: "alex@example.com",
          subject: "Re: Receipt",
        },
      },
      primaryAction: { kind: "send_reply", label: "Send reply" },
      discussPrompt: "Reply to personal email",
    };

    const onOpenSource = vi.fn();
    const onOpenUrl = vi.fn();
    render(
      <CommaI18nProvider>
        <HomeFirstPrinciples
          items={[draftItem]}
          onDiscuss={vi.fn()}
          onExecute={vi.fn()}
          onOpenSource={onOpenSource}
          onOpenUrl={onOpenUrl}
          workspaceId="ws-mail"
        />
      </CommaI18nProvider>
    );

    fireEvent.click(screen.getByTestId("fp-source-routine:gmail:draft-personal"));
    expect(onOpenSource).toHaveBeenCalledWith(draftItem);
    expect(onOpenUrl).not.toHaveBeenCalled();
  });
});

describe("Home link context menu", () => {
  afterEach(() => {
    Reflect.deleteProperty(globalThis, "commaNative");
  });

  it("opens a link context menu on right-click of the card source button or card surface, without hijacking draft inputs or footer controls", async () => {
    const user = userEvent.setup();
    const openExternal = vi.fn(async () => ({ ok: true as const }));
    const writeText = vi.fn(async () => ({ ok: true as const }));
    installNativeBridgeMock({
      clipboard: { writeText },
      platform: "electron",
      shell: { openExternal },
    });
    const onOpenSource = vi.fn();
    const onOpenUrl = vi.fn();
    const slackUrl = "https://acme.slack.com/archives/C123/p1712345678";
    const briefCard: HomeReviewItem = {
      id: "routine:slack:brief-1",
      kind: "routine",
      snoozeKey: slackUrl,
      title: "Decide whether to merge PR #6860",
      sourceId: "ca-slack",
      sourceLabel: "Slack",
      sourceUrl: slackUrl,
      origin: {
        author: "Claude",
        channel: "#hippo",
        relationship: "mentioned_you",
      },
      brief: {
        deliveryMode: "send",
        understanding: "CI is green and awaits your merge decision.",
        options: [
          {
            label: "Merge as proposed",
            draft: "Looks good, merge PR #6860.",
            effect: "reply",
          },
        ],
      },
      body: {
        kind: "task_action",
        summary: "Original Slack thread message.",
      },
      primaryAction: { kind: "send_reply", label: "Reply in #hippo" },
      discussPrompt: "Discuss PR #6860",
    };

    render(
      <CommaI18nProvider>
        <HomeFirstPrinciples
          items={[briefCard]}
          onExecute={vi.fn()}
          onOpenSource={onOpenSource}
          onOpenUrl={onOpenUrl}
          renderRouterChat={() => <div />}
          workspaceId="ws-link-menu"
        />
        <Toaster />
      </CommaI18nProvider>
    );

    // 1. Right-click on the header source button (#hippo ↗) -> Open in External Browser
    const sourceBtn = screen.getByTestId("fp-source-routine:slack:brief-1");
    fireEvent.contextMenu(sourceBtn, { clientX: 320, clientY: 120 });
    const menu = await screen.findByRole("menu", { name: "Link menu" });
    await user.click(
      within(menu).getByRole("menuitem", { name: "Open in External Browser" })
    );
    expect(openExternal).toHaveBeenCalledTimes(1);
    expect(openExternal).toHaveBeenCalledWith({ url: slackUrl });
    expect(onOpenSource).not.toHaveBeenCalled();
    expect(onOpenUrl).not.toHaveBeenCalled();

    // 2. Right-click on the card surface -> Open in Comma
    const understanding = screen.getByTestId(
      "fp-brief-understanding-routine:slack:brief-1"
    );
    fireEvent.contextMenu(understanding, { clientX: 200, clientY: 180 });
    const surfaceMenu = await screen.findByRole("menu", { name: "Link menu" });
    await user.click(
      within(surfaceMenu).getByRole("menuitem", { name: "Open in Comma" })
    );
    expect(onOpenSource).toHaveBeenCalledTimes(1);
    expect(onOpenSource).toHaveBeenCalledWith(briefCard);

    // 3. Right-click on the card surface -> Copy Link
    fireEvent.contextMenu(understanding, { clientX: 200, clientY: 180 });
    const copyMenu = await screen.findByRole("menu", { name: "Link menu" });
    await user.click(within(copyMenu).getByRole("menuitem", { name: "Copy Link" }));
    expect(writeText).toHaveBeenCalledWith({ text: slackUrl });

    // 4. Right-clicking inside the editable draft textarea or footer does NOT open the link menu
    const editor = screen.getByTestId("fp-editor-routine:slack:brief-1");
    fireEvent.contextMenu(editor, { clientX: 200, clientY: 260 });
    expect(screen.queryByRole("menu", { name: "Link menu" })).toBeNull();

    const primaryBtn = screen.getByTestId("fp-primary-routine:slack:brief-1");
    fireEvent.contextMenu(primaryBtn, { clientX: 140, clientY: 320 });
    expect(screen.queryByRole("menu", { name: "Link menu" })).toBeNull();
  });

  it("opens the link context menu on right-click of a daily meeting row with a URL", async () => {
    const user = userEvent.setup();
    const openExternal = vi.fn(async () => ({ ok: true as const }));
    installNativeBridgeMock({
      platform: "electron",
      shell: { openExternal },
    });
    const meetingUrl = "https://meet.google.com/abc-defg-hij";
    const onOpenUrl = vi.fn();
    render(
      <CommaI18nProvider>
        <HomeFirstPrinciples
          calendarConnected
          items={[]}
          onExecute={vi.fn()}
          onOpenUrl={onOpenUrl}
          upcomingMeetings={[
            {
              attendeeCount: 2,
              botEligible: true,
              endAt: new Date(FIXED_NOW + 60 * 60 * 1000).toISOString(),
              htmlLink: "https://calendar.google.com/event?eid=m-1",
              id: "m-1",
              meetCode: "abc-defg-hij",
              meetingPlatform: "google_meet",
              meetingUrl,
              occurrenceKey: `m-1:${new Date(FIXED_NOW + 30 * 60 * 1000).toISOString()}`,
              organizerSelf: false,
              sourceToolkit: "googlecalendar",
              startAt: new Date(FIXED_NOW + 30 * 60 * 1000).toISOString(),
              title: "Design Sync",
            },
          ]}
          workspaceId="ws-meeting-menu"
        />
      </CommaI18nProvider>
    );

    const meetingRow = screen.getByTestId("fp-daily-meeting-row");
    fireEvent.contextMenu(meetingRow, { clientX: 120, clientY: 240 });
    const menu = await screen.findByRole("menu", { name: "Link menu" });
    await user.click(
      within(menu).getByRole("menuitem", { name: "Open in External Browser" })
    );
    expect(openExternal).toHaveBeenCalledWith({ url: meetingUrl });
    expect(onOpenUrl).not.toHaveBeenCalled();
  });
});
