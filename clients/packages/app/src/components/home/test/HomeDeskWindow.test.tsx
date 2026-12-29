import { initializeCommaI18n } from "@comma/i18n";
import { CommaI18nProvider } from "@comma/i18n/react";
import { act, fireEvent, render, screen } from "@comma/test-utils/render";
import { testEpoch } from "@comma/test-utils/test-clock";
import { installUiClock } from "@comma/ui/clock";
import { createVirtualUiClock } from "@comma/ui/clock/virtual";
import { afterEach, beforeEach, expect, it, vi } from "vitest";
import type { TaskViewModel } from "../../tasks/useWorkspaceTasks";
import { publishShownSidebar, retractShownSidebar } from "../../shell/shownSidebar";
import { HomeDesk } from "../HomeDesk";
import { HomeFirstPrinciples } from "../HomeFirstPrinciples";
import type { HomeReviewItem } from "../homeReviewModels";

let restoreClock: () => void;
beforeEach(() => {
  restoreClock = installUiClock(createVirtualUiClock({ start: testEpoch }));
  localStorage.clear();
  initializeCommaI18n(["en"]);
});
afterEach(() => {
  act(() => retractShownSidebar("greet"));
  restoreClock();
});

const url = "https://example.com/item";
const card = (
  id: string,
  body: HomeReviewItem["body"],
  more: Partial<HomeReviewItem> = {}
): HomeReviewItem => ({
  id,
  kind: "routine",
  snoozeKey: id,
  title: `Decide on ${id}`,
  sourceLabel: "Gmail",
  sourceUrl: url,
  body,
  primaryAction: { kind: "send_reply", label: "Send reply" },
  discussPrompt: `Discuss ${id}`,
  origin: { author: "Lin", occurredAt: testEpoch, relationship: "mentioned" },
  ...more,
});
const summary = "Three customers asked about yearly plans.";
const cards: HomeReviewItem[] = [
  card("mail", {
    kind: "draft_reply",
    draft: {
      body: "SSO is included.",
      cc: "Dana Park",
      contextExcerpt: "Is SSO included?",
      recipient: "priya@northwind.example",
      subject: "Questions",
    },
  }),
  card("reply-alone", { kind: "draft_reply", draft: { body: "Friday works." } }),
  card("changes", {
    kind: "field_diff",
    diff: {
      commentDraft: "Assigning to Dana.",
      fields: [{ field: "Assignee", from: "Unassigned", to: "Dana Park" }],
    },
  }),
  card("automation", {
    kind: "automation_proposal",
    spec: { name: "Digest", prompt: "Sum it up.", schedule: "Mondays", scope: "Sales" },
  }),
  card(
    "prompt",
    { kind: "task_action", summary },
    {
      primaryAction: {
        kind: "start_task",
        label: "Ask Comma",
        prompt: `Help me with: Decide on prompt\n\n${url}`,
      },
    }
  ),
  card(
    "choices",
    { kind: "task_action", summary },
    {
      brief: {
        deliveryMode: "draft",
        understanding: "Lin asks whether to ship today.",
        options: [
          { draft: "Ship it.", effect: "reply", label: "Ship" },
          { draft: "Look at the build.", effect: "task", label: "Wait" },
        ],
      },
    }
  ),
  card(
    "one-choice",
    { kind: "task_action", summary },
    {
      brief: {
        deliveryMode: "draft",
        understanding: "It is ready.",
        options: [{ effect: "task", label: "Merge as proposed" }],
      },
    }
  ),
  card(
    "result",
    { kind: "task_action", summary: "The page is done." },
    {
      kind: "task",
      primaryAction: { kind: "approve_task", label: "Approve" },
      task: { id: "task-1", title: "Decide on result" } as TaskViewModel,
    }
  ),
];

/** The card in the window over Home, with the ids React hands out left out. */
function windowCard(
  Home: typeof HomeDesk | typeof HomeFirstPrinciples,
  item: HomeReviewItem
) {
  const view = render(
    <CommaI18nProvider locale="en">
      <Home
        items={[item]}
        onAskRouter={vi.fn()}
        onExecute={vi.fn()}
        onOpenUrl={vi.fn()}
        renderRouterChat={() => <div />}
        workspaceId="ws"
      />
    </CommaI18nProvider>
  );
  // No room for a left side, so the decisions open in a window.
  act(() =>
    publishShownSidebar({
      controls: "greet",
      crowded: true,
      label: "Greet",
      shown: false,
      toggle: () => {},
    })
  );
  fireEvent.click(screen.getByTestId("fp-greeting-subtitle"));
  // The window's card is the one with a way out of the window: the left side's may still be leaving.
  const { outerHTML } = screen.getByTestId("fp-deck-sheet-close").closest("article")!;
  view.unmount();
  return outerHTML.replaceAll(
    /\b(id|for|aria-[a-z]+)="[^"]*(?:react-aria|_r_)[^"]*"/g,
    ""
  );
}

it.each(cards.map((item) => [item.id, item] as const))(
  "keeps the window's card as it was before the left side had one: %s",
  (_id, item) => {
    const before = windowCard(HomeFirstPrinciples, item);
    expect(before).toContain(item.title);
    expect(windowCard(HomeDesk, item)).toBe(before);
  }
);
