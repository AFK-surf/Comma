import { initializeCommaI18n } from "@comma/i18n";
import { CommaI18nProvider } from "@comma/i18n/react";
import { installNativeBridgeMock } from "@comma/test-utils/native-bridge";
import { act, fireEvent, render, screen, within } from "@comma/test-utils/render";
import { stubProperty } from "@comma/test-utils/stub-property";
import { installUiClock } from "@comma/ui/clock";
import { createVirtualUiClock } from "@comma/ui/clock/virtual";
import { Toaster, toast } from "@comma/ui/components/toast";
import userEvent from "@testing-library/user-event";
import {
  afterEach,
  beforeEach,
  describe,
  expect,
  it,
  onTestFinished,
  vi,
} from "vitest";
import type {
  RecommendationEnvelope,
  RecommendationSource,
} from "@comma/recommendation-contract";
import { DISMISS_UNDO_WINDOW_MS, type HomeDeskBriefing, HomeDesk } from "../HomeDesk";
import { publishShownSidebar, retractShownSidebar } from "../../shell/shownSidebar";
import { requestHomeDeckOpen } from "../homeDeskCollapse";
import {
  buildHomeReviewItems,
  buildReviewExecutePrompt,
  cleanRecommendationText,
  parseFieldDiffLines,
  pickActionLabel,
  type HomeReviewItem,
} from "../homeReviewModels";

const FIXED_NOW = Date.UTC(2026, 11, 1, 14, 0, 0);

let restoreClock: (() => void) | undefined;
let clock: ReturnType<typeof createVirtualUiClock>;

beforeEach(() => {
  const virtual = createVirtualUiClock({ start: FIXED_NOW });
  clock = virtual;
  restoreClock = installUiClock(virtual);
  localStorage.clear();
  initializeCommaI18n(["en"]);
});

afterEach(() => {
  act(() => toast.dismissAll());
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

describe("parseFieldDiffLines", () => {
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

/** Opens the decisions from the greeting; with none left, as the shortcut does. */
function openDeck() {
  if (screen.queryByTestId("fp-deck-sheet")) return;
  const asks = screen.getByTestId<HTMLButtonElement>("fp-greeting-subtitle");
  if (asks.disabled) act(() => requestHomeDeckOpen());
  else fireEvent.click(asks);
}

/** The page of decisions slides out before it is gone. */
const slidesOut = () => act(() => clock.advance(1000));

const cardsShown = () =>
  within(screen.getByTestId("fp-deck-sheet"))
    .getAllByRole("article")
    .map((card) => card.dataset.fpCardId);

/** The card being read. */
const reads = () =>
  screen
    .getAllByRole("article")
    .filter((card) => card.dataset.focused === "true")
    .map((card) => card.dataset.fpCardId);

const steadyDeck = (items: HomeReviewItem[]) => (
  <CommaI18nProvider>
    <HomeDesk
      items={items}
      onExecute={vi.fn()}
      renderRouterChat={() => <div />}
      workspaceId="ws-steady"
    />
  </CommaI18nProvider>
);

/** Opens the decisions and goes to the card with this id. */
function showCard(id: string) {
  openDeck();
  fireEvent.pointerDown(screen.getByTestId(`fp-card-${id}`));
  expect(screen.getByTestId(`fp-card-${id}`)).toHaveAttribute("data-focused", "true");
}

function renderDesk(props: Partial<Parameters<typeof HomeDesk>[0]> = {}) {
  return render(
    <CommaI18nProvider>
      <Toaster />
      <HomeDesk
        items={sampleItems()}
        onExecute={vi.fn()}
        renderRouterChat={({
          activeItemId,
          deckCollapsed,
          focusItem,
          stagedContext,
        }) => (
          <div>
            <button
              data-testid="anchor-chip"
              onClick={() => focusItem("routine:auto:monday")}
              type="button"
            >
              Monday digest ({activeItemId})
            </button>
            <div data-testid="router-deck-state">{String(deckCollapsed)}</div>
            {stagedContext ? (
              <div data-testid="left-staged-context">{stagedContext.label}</div>
            ) : null}
          </div>
        )}
        workspaceId="ws-1"
        {...props}
      />
    </CommaI18nProvider>
  );
}

describe("HomeDesk (Two-Column Desk + Decision Window)", () => {
  it("shows what waits in the left side: closed by default, opened from the greeting", async () => {
    const user = userEvent.setup();
    renderDesk();

    expect(screen.queryByTestId("fp-deck-sheet")).toBeNull();
    expect(screen.getByTestId("router-deck-state")).toHaveTextContent("true");
    const subtitle = screen.getByTestId("fp-greeting-subtitle");
    expect(subtitle).toHaveAttribute("aria-expanded", "false");

    await user.click(subtitle);
    const page = screen.getByRole("region", { name: "3 items to decide" });
    expect(within(page).getByTestId("fp-deck-sheet")).toBeVisible();
    expect(screen.getByTestId("fp-greeting-column")).toContainElement(page);
    expect(screen.queryByRole("dialog")).toBeNull();
    expect(subtitle).toHaveAttribute("aria-expanded", "true");
    expect(screen.getByTestId("router-deck-state")).toHaveTextContent("false");
  });

  it("keeps the window's button over Router Chat while the greeting is folded away", async () => {
    const user = userEvent.setup();
    localStorage.setItem("comma.home.greetCollapsed", "1");
    renderDesk();
    const pill = screen.getByTestId("fp-deck-pill");
    expect(pill).toHaveTextContent("To decide3");
    await user.click(pill);
    expect(screen.getByTestId("fp-deck-sheet")).toBeVisible();
  });

  it("opens when asked before Home was there, as the go-to-decisions shortcut does", () => {
    requestHomeDeckOpen();
    renderDesk();
    expect(screen.getByTestId("fp-deck-sheet")).toBeVisible();
  });

  it("lists the cards one under the other, and the keys act on the one being read", async () => {
    const user = userEvent.setup();
    renderDesk();
    openDeck();

    expect(cardsShown()).toEqual([
      "routine:mail:northwind",
      "task:launch-diff",
      "routine:auto:monday",
    ]);
    expect(reads()).toEqual(["routine:mail:northwind"]);

    fireEvent.keyDown(document.body, { key: "ArrowDown" });
    expect(reads()).toEqual(["task:launch-diff"]);
    fireEvent.keyDown(document.body, { key: "ArrowDown" });
    // It stops at the ends...
    fireEvent.keyDown(document.body, { key: "ArrowDown" });
    expect(reads()).toEqual(["routine:auto:monday"]);
    fireEvent.keyDown(document.body, { key: "ArrowUp" });
    expect(reads()).toEqual(["task:launch-diff"]);

    // ...and never takes the caret from a field being edited.
    const draft = within(
      screen.getByTestId("fp-card-routine:mail:northwind")
    ).getByRole("textbox");
    await user.click(draft);
    expect(reads()).toEqual(["routine:mail:northwind"]);
    fireEvent.keyDown(draft, { key: "ArrowDown" });
    expect(reads()).toEqual(["routine:mail:northwind"]);
  });

  it("goes back with its arrow, Escape or the bar, to where the reader was", async () => {
    const user = userEvent.setup();
    renderDesk();
    const subtitle = screen.getByTestId("fp-greeting-subtitle");

    await user.click(subtitle);
    await user.click(screen.getByTestId("home-space-back"));
    slidesOut();
    expect(screen.queryByTestId("fp-deck-sheet")).toBeNull();

    await user.click(subtitle);
    expect(screen.getByTestId("home-pane-decide")).toContainElement(
      document.activeElement as HTMLElement
    );
    await user.keyboard("{Escape}");
    slidesOut();
    expect(screen.queryByTestId("fp-deck-sheet")).toBeNull();
    expect(subtitle).toHaveFocus();

    await user.click(subtitle);
    await user.click(screen.getByTestId("home-space-add"));
    slidesOut();
    expect(screen.queryByTestId("fp-deck-sheet")).toBeNull();
  });

  it("stays while a card is talked over in Router Chat beside it", async () => {
    const user = userEvent.setup();
    renderDesk();
    openDeck();
    await user.click(screen.getByTestId("fp-discuss-routine:mail:northwind"));
    expect(screen.getByTestId("left-staged-context")).toHaveTextContent("Northwind");
    slidesOut();
    expect(cardsShown()).toHaveLength(3);
  });

  it("opens on the card a Router Chat anchor names", async () => {
    const user = userEvent.setup();
    renderDesk();

    await user.click(screen.getByTestId("anchor-chip"));
    expect(screen.getByTestId("fp-deck-sheet")).toBeVisible();
    const card = screen.getByTestId("fp-card-routine:auto:monday");
    expect(card).toHaveAttribute("data-focused", "true");
    expect(card).toHaveAttribute("data-flash");
    expect(screen.getByTestId("anchor-chip")).toHaveTextContent("routine:auto:monday");
  });

  it("puts a card that comes in while the reader is deciding under the one being read", () => {
    const [first, second, third] = sampleItems();
    const view = render(steadyDeck([second!, third!]));
    showCard(second!.id);
    view.rerender(steadyDeck([first!, second!, third!]));
    expect(cardsShown()).toEqual([second!.id, first!.id, third!.id]);
    expect(
      screen.getByRole("region", { name: "3 items to decide" })
    ).toBeInTheDocument();
  });

  it("takes a card away once it is decided, and Undo puts it back in its place", async () => {
    const user = userEvent.setup();
    const onExecute = vi.fn();
    renderDesk({ onExecute });
    openDeck();

    // A Task's card is done by its main action and talked to in its own
    // conversation: it has no chat or dismiss button.
    const taskCard = screen.getByTestId("fp-card-task:launch-diff");
    expect(within(taskCard).queryByTestId("fp-discuss-task:launch-diff")).toBeNull();
    expect(within(taskCard).queryByTestId("fp-dismiss-task:launch-diff")).toBeNull();
    expect(within(taskCard).queryByTestId("fp-more-task:launch-diff")).toBeNull();

    // Left as it is: the card leaves, the ones after it move up, and Undo
    // brings it back on top.
    const before = cardsShown();
    await user.click(screen.getByTestId("fp-dismiss-routine:mail:northwind"));
    expect(cardsShown()).toEqual(before.slice(1));
    expect(
      screen.getByRole("region", { name: "2 items to decide" })
    ).toBeInTheDocument();
    await user.click(screen.getByTestId("fp-settled-undo"));
    expect(cardsShown()).toEqual(before);

    // A sent reply cannot be taken back: the note says it was sent, offers no
    // Undo, and fades by itself.
    await user.click(screen.getByTestId("fp-primary-routine:mail:northwind"));
    expect(onExecute).toHaveBeenCalledTimes(1);
    await screen.findByTestId("fp-settled-banner");
    expect(cardsShown()).toEqual(before.slice(1));
    expect(screen.queryByTestId("fp-settled-undo")).toBeNull();
    act(() => clock.advance(4000));
    expect(screen.queryByTestId("fp-settled-banner")).toBeNull();
  });

  it("says so in place when nothing is left", () => {
    render(
      <CommaI18nProvider>
        <HomeDesk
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

    // What was read can be read again from here, with nothing waiting too.
    fireEvent.click(screen.getByTestId("fp-greeting-subtitle"));
    expect(screen.getByRole("region", { name: "Nothing to decide" })).toBeVisible();
    expect(screen.getByTestId("fp-refresh-briefing")).toBeVisible();
    expect(screen.getByTestId("fp-cleared-state")).toHaveTextContent("All caught up");
    expect(screen.getByTestId("empty-flag")).toHaveTextContent("true");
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
        <HomeDesk
          items={[priorYearItem, sameYearItem, invalidTimeItem]}
          onExecute={vi.fn()}
          onOpenUrl={vi.fn()}
          renderRouterChat={() => <div />}
          workspaceId="ws-origin-time"
        />
      </CommaI18nProvider>
    );

    openDeck();

    expect(screen.getByTestId(`fp-origin-${priorYearItem.id}`)).toHaveTextContent(
      "2025"
    );
    showCard(sameYearItem.id);
    expect(screen.getByTestId(`fp-origin-${sameYearItem.id}`)).not.toHaveTextContent(
      String(new Date(FIXED_NOW).getFullYear())
    );
    showCard(invalidTimeItem.id);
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
  props: Partial<Parameters<typeof HomeDesk>[0]> = {},
  items: HomeReviewItem[] = [routineItem]
) {
  const onDismiss = vi.fn(async () => true as boolean);
  const onExecute = vi.fn();
  const view = render(
    <CommaI18nProvider>
      <HomeDesk
        items={items}
        onDismiss={onDismiss}
        onExecute={onExecute}
        renderRouterChat={() => <div />}
        workspaceId="ws-undo"
        {...props}
      />
    </CommaI18nProvider>
  );
  openDeck();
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
      "Left as it is: Summarise the open pricing questions"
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
        <HomeDesk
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

  it("names the card's quieter decisions in words, not bare glyphs", () => {
    renderDeck();
    expect(screen.getByTestId("fp-discuss-routine:card:row")).toHaveAccessibleName(
      "Edit in chat"
    );
    expect(screen.getByTestId("fp-dismiss-routine:card:row")).toHaveAccessibleName(
      "Leave it"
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
        <HomeDesk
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
        <HomeDesk
          items={[draftItem]}
          onExecute={onExecute}
          renderRouterChat={() => <div />}
          workspaceId="ws-edit"
        />
      </CommaI18nProvider>
    );
    openDeck();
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
        <HomeDesk
          items={[draftItem]}
          onExecute={vi.fn()}
          renderRouterChat={() => <div />}
          workspaceId="ws-edit"
        />
      </CommaI18nProvider>
    );
    openDeck();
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
        <HomeDesk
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
    openDeck();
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
        <HomeDesk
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
    openDeck();
    await user.click(screen.getByTestId("fp-discuss-routine:a"));
    showCard("routine:b");
    await user.click(screen.getByTestId("fp-discuss-routine:b"));
    expect(onDiscuss).toHaveBeenCalledTimes(2);

    // The composer now holds both cards' text: both buttons are lit.
    view.rerender(
      deck(new Set([first.discussPrompt, second.discussPrompt]), onDiscuss)
    );
    showCard("routine:a");
    expect(screen.getByTestId("fp-discuss-routine:a")).toHaveAttribute(
      "data-active",
      "true"
    );
    showCard("routine:b");
    expect(screen.getByTestId("fp-discuss-routine:b")).toHaveAttribute(
      "data-active",
      "true"
    );

    // The reader removes the first card's snippet (its ×): only that one goes out.
    view.rerender(deck(new Set([second.discussPrompt]), onDiscuss));
    showCard("routine:a");
    expect(screen.getByTestId("fp-discuss-routine:a")).not.toHaveAttribute(
      "data-active"
    );
    showCard("routine:b");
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

  it("sends words for Comma from the card's foot, with what the card is about", async () => {
    const user = userEvent.setup();
    const onAskRouter = vi.fn();
    const onDiscuss = vi.fn();
    const onExecute = vi.fn();
    render(
      <CommaI18nProvider>
        <HomeDesk
          items={[first, second]}
          onAskRouter={onAskRouter}
          onDiscuss={onDiscuss}
          onExecute={onExecute}
          renderRouterChat={() => <div />}
          workspaceId="ws-ask"
        />
      </CommaI18nProvider>
    );
    openDeck();
    // The line takes the staging button's place.
    expect(screen.queryByTestId("fp-discuss-routine:a")).toBeNull();
    const field = screen.getByTestId("fp-ask-routine:a");
    const dismiss = screen.getByTestId("fp-dismiss-routine:a");
    const primary = screen.getByTestId("fp-primary-routine:a");
    // Leave it lives in the card header; idle footer hides ↑ so only the primary CTA is shown.
    expect(dismiss.closest("header")).not.toBeNull();
    expect(screen.queryByTestId("fp-ask-send-routine:a")).toBeNull();
    expect(
      field.compareDocumentPosition(primary) & Node.DOCUMENT_POSITION_FOLLOWING
    ).toBeTruthy();

    // Focusing Tell Comma… activates the single-submit typing state and reveals ↑.
    await user.click(field);
    const send = screen.getByTestId("fp-ask-send-routine:a");
    expect(send).toBeDisabled();
    expect(primary.closest("footer")).toHaveAttribute("data-ask-active", "true");

    await user.type(field, "Only the P0s, please{Enter}");
    expect(onAskRouter).toHaveBeenCalledTimes(1);
    const sent = onAskRouter.mock.calls[0]![0] as string;
    expect(sent.startsWith("Only the P0s, please")).toBe(true);
    expect(sent).toContain("Triage the launch issues");
    expect(onDiscuss).not.toHaveBeenCalled();
    // The card stays, the line empties for the next words.
    expect(field).toHaveValue("");
    expect(screen.getByTestId("fp-ask-send-routine:a")).toBeDisabled();
    expect(screen.getByTestId("fp-deck-sheet")).toBeVisible();

    await user.type(field, "And the owners");
    await user.click(screen.getByTestId("fp-ask-send-routine:a"));
    expect(onAskRouter).toHaveBeenCalledTimes(2);
    expect(onAskRouter.mock.calls[1]![0]).toMatch(/^And the owners/);
    expect(onExecute).not.toHaveBeenCalled();

    // Blurring an empty field restores the idle unified footer.
    await user.keyboard("{Escape}");
    expect(screen.queryByTestId("fp-ask-send-routine:a")).toBeNull();
    expect(primary.closest("footer")).not.toHaveAttribute("data-ask-active");
  });

  it("names the card's other actions in its More menu, where the deck is a window", async () => {
    const user = userEvent.setup();
    const onDiscuss = vi.fn();
    render(deck(new Set(), onDiscuss));
    // The left side is shut for want of room.
    const greet = { controls: "greet", label: "Greet", shown: false, crowded: true };
    act(() => publishShownSidebar({ ...greet, toggle: () => {} }));
    onTestFinished(() => act(() => retractShownSidebar("greet")));
    openDeck();
    await user.click(screen.getByTestId("fp-more-routine:a"));
    await user.click(await screen.findByRole("menuitem", { name: "Leave it" }));
    expect(screen.getByTestId("fp-settled-banner")).toHaveTextContent(first.title);

    // The next card comes in its place.
    await user.click(screen.getByTestId("fp-more-routine:b"));
    await user.click(await screen.findByRole("menuitem", { name: "Edit in chat" }));
    expect(onDiscuss).toHaveBeenCalledWith(second, second.discussPrompt);
  });
});

describe("What a card says it will ask", () => {
  const url = "https://linear.example.com/issue/GLASS-412";
  const asks = (prompt: string, summary?: string): HomeReviewItem => ({
    ...routineCard("routine:icons", "Pick a lighter stroke for the icons"),
    sourceUrl: url,
    body: { kind: "task_action", summary },
    primaryAction: { kind: "start_task", label: "Ask Comma", prompt },
  });
  const cardOf = (item: HomeReviewItem) => {
    const { unmount } = renderDeck({}, [item]);
    const text = screen.getByTestId("fp-card-routine:icons").textContent;
    unmount();
    return text;
  };

  it("says a title and an address once, whatever the prompt wraps them in", () => {
    const title = "Pick a lighter stroke for the icons";
    for (const prompt of [title, `Help me with: ${title} (Linear)\n\n${url}`]) {
      const text = cardOf(asks(prompt))!;
      expect(text.split(title)).toHaveLength(2);
      expect(text).not.toContain(url);
    }
  });

  it("shows what the prompt adds to them, once", () => {
    const more = "Compare 1.25 and 1.5 pixels on the dark ground.";
    expect(cardOf(asks(more, "Two icons failed review."))).toContain(more);
    expect(cardOf(asks(more, more))!.split(more)).toHaveLength(2);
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
        <HomeDesk
          items={[opens, quiet]}
          onExecute={vi.fn()}
          onOpenSource={onOpenSource}
          renderRouterChat={() => <div />}
          workspaceId="ws-source"
        />
      </CommaI18nProvider>
    );
    openDeck();
    const card = screen.getByTestId("fp-card-routine:mail");
    const open = within(card).getByRole("button", {
      name: "Open in Microsoft Outlook",
    });
    expect(open).toHaveTextContent("Outlook");
    expect(open.closest("header")).not.toBeNull();
    expect(card).not.toHaveTextContent("Open source");
    await user.click(open);
    expect(onOpenSource).toHaveBeenCalledWith(opens);
    // It opens beside Home, and the decisions stay where they are.
    slidesOut();
    expect(screen.getByTestId("fp-deck-sheet")).toBeVisible();

    // A source with nothing to open is only named there.
    showCard("routine:plain");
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
        <HomeDesk
          items={[task!, routineCard("routine:plain", "Triage the launch issues")]}
          onExecute={vi.fn()}
          renderRouterChat={() => <div />}
          workspaceId="ws-time"
        />
      </CommaI18nProvider>
    );
    openDeck();
    const time = within(screen.getByTestId("fp-card-task:poster")).getByText("3h ago");
    expect(time.closest("header")).not.toBeNull();
    expect(time).toHaveAttribute("datetime", "2026-12-01T11:00:00.000Z");
    showCard("routine:plain");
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
        <HomeDesk
          items={[reply]}
          onExecute={vi.fn()}
          onOpenUrl={onOpenUrl}
          renderRouterChat={() => <div />}
          workspaceId="ws-original"
        />
      </CommaI18nProvider>
    );
    openDeck();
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
        <HomeDesk
          items={[task, suggestion, reply]}
          onExecute={vi.fn()}
          renderRouterChat={() => <div />}
          workspaceId="ws-quote"
        />
      </CommaI18nProvider>
    );
    openDeck();
    expect(
      screen.getByText("v2 is ready with the brand font.").closest("blockquote")
    ).toBeNull();
    showCard("routine:issue");
    expect(
      screen
        .getByText("GLASS-412 still needs the yearly toggle before Thursday.")
        .closest("blockquote")
    ).not.toBeNull();
    showCard("routine:reply");
    expect(
      screen.getByText("Is SSO included on the Business plan?").closest("blockquote")
    ).not.toBeNull();
    expect(
      screen.getByTestId("fp-editor-routine:reply").closest("blockquote")
    ).toBeNull();
  });
});

/** Records each animation started on an element, for the running test. */
function recordAnimations() {
  const played: { card: string | undefined; ghost: boolean; keyframes: Keyframe[] }[] =
    [];
  stubProperty(HTMLElement.prototype, "animate", {
    value(this: HTMLElement, keyframes: Keyframe[]) {
      played.push({
        card: this.dataset.card,
        ghost: this.inert === true,
        keyframes,
      });
      return { cancel() {}, finished: Promise.resolve() };
    },
  });
  return played;
}

const liveDeck = (items: HomeReviewItem[]) => (
  <CommaI18nProvider>
    <HomeDesk
      items={items}
      onDismiss={vi.fn(async () => true)}
      onExecute={vi.fn()}
      renderRouterChat={() => <div />}
      workspaceId="ws-live"
    />
  </CommaI18nProvider>
);

describe("The deck's motion", () => {
  const first = routineCard("routine:first", "Triage the launch issues");
  const second = routineCard("routine:second", "Summarise the customer bugs");
  const arrival = routineCard("routine:arrival", "Reply to the pricing question");

  it("fades a decided card where it stood and one that comes in, and moves nothing else", async () => {
    const played = recordAnimations();
    const view = render(liveDeck([first, second]));
    openDeck();
    view.rerender(liveDeck([arrival, first, second]));
    expect(played.map(({ card, ghost }) => [card, ghost])).toEqual([
      ["routine:arrival", false],
    ]);
    expect(played[0]!.keyframes.map(({ opacity }) => opacity)).toEqual([0, 1]);

    played.length = 0;
    fireEvent.click(screen.getByTestId("fp-dismiss-routine:first"));
    expect(played.map(({ card, ghost }) => [card, ghost])).toEqual([
      ["routine:first", true],
    ]);
    expect(played[0]!.keyframes.at(-1)?.opacity).toBe(0);
    // The copy that fades is gone with its last frame.
    await act(async () => {});
    expect(cardsShown()).toEqual(["routine:arrival", "routine:second"]);
  });

  it("settles cards without motion when motion is reduced", () => {
    const played = recordAnimations();
    stubProperty(window, "matchMedia", {
      value: (query: string) => ({
        matches: query.includes("reduce"),
        media: query,
        addEventListener() {},
        removeEventListener() {},
      }),
    });
    render(liveDeck([first, second]));
    openDeck();
    fireEvent.click(screen.getByTestId("fp-dismiss-routine:second"));
    expect(cardsShown()).toEqual(["routine:first"]);
    expect(played).toEqual([]);
  });
});

describe("Clearing the deck", () => {
  it("celebrates once when the reader clears the last card, not when it opens empty", async () => {
    const user = userEvent.setup();
    const only = routineCard("routine:last", "Triage the launch issues");
    const view = render(
      <CommaI18nProvider>
        <HomeDesk
          items={[only]}
          onExecute={vi.fn()}
          renderRouterChat={() => <div />}
          workspaceId="ws-clear"
        />
      </CommaI18nProvider>
    );
    openDeck();
    await user.click(screen.getByTestId("fp-dismiss-routine:last"));
    const cleared = screen.getByTestId("routines-cleared");
    expect(cleared).toHaveAttribute("data-celebrating", "true");
    expect(cleared).toHaveTextContent("All caught up");
    view.unmount();

    render(
      <CommaI18nProvider>
        <HomeDesk
          items={[]}
          onExecute={vi.fn()}
          renderRouterChat={() => <div />}
          workspaceId="ws-clear"
        />
      </CommaI18nProvider>
    );

    openDeck();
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
      <HomeDesk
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
    openDeck();

    expect(screen.getByTestId("fp-deck-sheet")).toBeVisible();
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
    openDeck();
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
    openDeck();
    expect(screen.getByTestId("fp-deck-sheet")).toBeVisible();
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
    openDeck();
    expect(screen.getByTestId("fp-cleared-state")).toHaveTextContent("All caught up");
    expect(screen.queryByTestId("fp-briefing-empty")).toBeNull();
    unmount();

    render(
      briefingDeck(briefingOf([]), {
        items: [routineCard("routine:only", "Triage the launch issues")],
        onConnectApps: vi.fn(),
      })
    );

    openDeck();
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
        <HomeDesk
          items={[item]}
          onExecute={onExecute}
          onOpenUrl={onOpenUrl}
          renderRouterChat={() => <div />}
          workspaceId="ws-origin"
        />
      </CommaI18nProvider>
    );
    openDeck();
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
    fireEvent.click(screen.getByTestId(`fp-primary-${item.id}`));
    expect(onExecute).toHaveBeenCalledTimes(1);
    expect(onOpenUrl).toHaveBeenCalledTimes(1);
  });

  it("renders unified 4-layer brief cards with selectable options, honest delivery verbs, and the original in full", () => {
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
        <HomeDesk
          items={[slackItem, gmailItem]}
          onExecute={onExecute}
          onOpenUrl={onOpenUrl}
          renderRouterChat={() => <div />}
          workspaceId="ws-brief"
        />
      </CommaI18nProvider>
    );
    openDeck();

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

    // Layer 4: The original message reads in full under the summary.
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

    // Clicking understanding prose jumps to sourceUrl.
    fireEvent.click(understanding);
    expect(onOpenUrl).toHaveBeenCalledWith(slackUrl);

    // The window stepped aside for the source; back in it, the card kept
    // the chosen option and its draft.
    openDeck();
    fireEvent.click(screen.getByTestId(`fp-primary-${slackItem.id}`));
    expect(onExecute).toHaveBeenCalledWith(
      slackItem,
      "Wait until the build fix lands.",
      slackItem.brief!.options[1]
    );

    // Gmail card with `draft` deliveryMode shows honest "Save Gmail draft" button.
    showCard(gmailItem.id);
    const gmailCard = screen.getByTestId(`fp-card-${gmailItem.id}`);
    expect(
      within(gmailCard).getByTestId(`fp-primary-${gmailItem.id}`)
    ).toHaveTextContent("Save Gmail draft");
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
        <HomeDesk
          items={[draftItem]}
          onDiscuss={vi.fn()}
          onExecute={vi.fn()}
          onOpenSource={onOpenSource}
          onOpenUrl={onOpenUrl}
          workspaceId="ws-mail"
        />
      </CommaI18nProvider>
    );
    openDeck();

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
        <HomeDesk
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

    openDeck();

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
    fireEvent.contextMenu(
      screen.getByTestId("fp-brief-understanding-routine:slack:brief-1"),
      { clientX: 200, clientY: 180 }
    );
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

  it.each([
    ["the meeting ahead", "fp-daily-meeting-next", 10],
    ["another of the day", "fp-daily-meeting-row", 50],
  ])("opens the link context menu on right-click of %s", async (_, place, startsIn) => {
    const user = userEvent.setup();
    const openExternal = vi.fn(async () => ({ ok: true as const }));
    installNativeBridgeMock({
      platform: "electron",
      shell: { openExternal },
    });
    const meetingUrl = "https://meet.google.com/abc-defg-hij";
    const onOpenUrl = vi.fn();
    const meetingAt = (id: string, title: string, inMinutes: number, url = "") => {
      const startAt = new Date(FIXED_NOW + inMinutes * 60_000).toISOString();
      return {
        attendeeCount: 2,
        botEligible: true,
        endAt: new Date(FIXED_NOW + (inMinutes + 30) * 60_000).toISOString(),
        htmlLink: `https://calendar.google.com/event?eid=${id}`,
        id,
        meetCode: "abc-defg-hij",
        meetingPlatform: "google_meet" as const,
        meetingUrl: url || `https://meet.google.com/${id}`,
        occurrenceKey: `${id}:${startAt}`,
        organizerSelf: false,
        sourceToolkit: "googlecalendar",
        startAt,
        title,
      };
    };
    render(
      <CommaI18nProvider>
        <HomeDesk
          calendarConnected
          items={[]}
          onExecute={vi.fn()}
          onOpenUrl={onOpenUrl}
          upcomingMeetings={[
            meetingAt("m-1", "Design Sync", startsIn, meetingUrl),
            meetingAt("m-2", "Release Review", 30),
          ]}
          workspaceId="ws-meeting-menu"
        />
      </CommaI18nProvider>
    );

    const meeting = screen.getByTestId(place);
    expect(meeting).toHaveTextContent("Design Sync");
    fireEvent.contextMenu(meeting, { clientX: 120, clientY: 240 });
    const menu = await screen.findByRole("menu", { name: "Link menu" });
    await user.click(
      within(menu).getByRole("menuitem", { name: "Open in External Browser" })
    );
    expect(openExternal).toHaveBeenCalledWith({ url: meetingUrl });
    expect(onOpenUrl).not.toHaveBeenCalled();
  });

  it("preserves Tell Comma draft and interactive footer state across Leave it and Undo", async () => {
    const user = userEvent.setup();
    const onDismiss = vi.fn(async () => true);
    const onAskRouter = vi.fn();
    render(
      <CommaI18nProvider>
        <HomeDesk
          items={[
            {
              body: {
                kind: "task_action",
                summary: "Kai asked for a ship date.",
              },
              brief: {
                deliveryMode: "send",
                options: [
                  {
                    draft: "We ship Friday.",
                    effect: "reply",
                    label: "Friday",
                  },
                ],
                understanding: "Kai wants a ship date.",
              },
              discussPrompt: "Reply to Kai about the launch",
              id: "routine:undo-ask",
              kind: "routine",
              primaryAction: { kind: "send_reply", label: "Send reply" },
              snoozeKey: "routine:undo-ask",
              origin: {
                author: "Kai",
                channel: "#launch",
                relationship: "mentioned_you",
              },
              sourceLabel: "Slack",
              title: "Answer Kai about the launch",
            },
          ]}
          onAskRouter={onAskRouter}
          onDismiss={onDismiss}
          onExecute={vi.fn()}
          workspaceId="ws-undo-ask"
        />
      </CommaI18nProvider>
    );
    act(() => {
      requestHomeDeckOpen();
    });
    const input = await screen.findByTestId("fp-ask-routine:undo-ask");
    await user.click(input);
    await user.type(input, "Check with design first");
    expect(screen.getByTestId("fp-ask-send-routine:undo-ask")).toBeEnabled();

    await user.click(screen.getByTestId("fp-dismiss-routine:undo-ask"));
    expect(screen.queryByTestId("fp-ask-routine:undo-ask")).toBeNull();

    await user.click(screen.getByTestId("fp-settled-undo"));
    const restoredInput = await screen.findByTestId("fp-ask-routine:undo-ask");
    expect(restoredInput).toHaveValue("Check with design first");
    expect(screen.getByTestId("fp-ask-send-routine:undo-ask")).toBeEnabled();

    await user.clear(restoredInput);
    fireEvent.blur(restoredInput);
    expect(screen.queryByTestId("fp-ask-send-routine:undo-ask")).toBeNull();
    expect(screen.getByTestId("fp-primary-routine:undo-ask")).toBeVisible();
  });
});
