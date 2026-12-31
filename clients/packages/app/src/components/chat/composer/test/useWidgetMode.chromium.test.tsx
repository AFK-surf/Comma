import { renderWithLocale } from "../../../../test/renderWithLocale";
import "@comma/ui/styles.css";
import "@comma/app/styles.css";
import type { HomeLayoutValue } from "@comma/core-client";
import { CommaI18nProvider } from "@comma/i18n/react";
import { act, cleanup, render, screen, within } from "@comma/test-utils/render";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import { installUiClock } from "@comma/ui/clock";
import { createVirtualUiClock, type VirtualUiClock } from "@comma/ui/clock/virtual";
import { useEffect, useRef, useState } from "react";
import { createPortal } from "react-dom";
import { afterEach, beforeEach, expect, it, vi } from "vitest";
import { page, userEvent } from "vitest/browser";
import { HomeSpacesScope } from "../../../homeSpacesFlag";
import { CommaAuthContext, type CommaAuthContextValue } from "../../../auth-context";
import { homeLayoutKey } from "../../../home/spaces/homeLayoutAdapter";
import { homeSpaceWidgetLimit } from "../../../home/spaces/homeLayoutModel";
import {
  HomeWidgetFace,
  type HomeWidgetView,
} from "../../../home/spaces/HomeWidgetGrid";
import { useWidgetDock, writeWidgetFocus } from "../../../home/spaces/widgetFocus";
import type { HomeWidgetSize } from "../../../home/spaces/widgetGrid";
import { ChatTaskPanel } from "../../tasks/ChatTaskPanel";
import { ComposerDocksVeiledContext } from "../../thread/threadContexts";
import { Composer } from "../Composer";
import { useWidgetMode } from "../useWidgetMode";

let clock: VirtualUiClock;
let restore: () => void;
beforeEach(async () => {
  clock = createVirtualUiClock();
  restore = installUiClock(clock);
  await page.viewport(800, 700);
});
afterEach(() => {
  act(() => writeWidgetFocus(key, undefined));
  cleanup();
  restore();
  window.localStorage.clear();
});

const key = homeLayoutKey("workspace-a", "user-a");
const space = {
  id: "sp_first",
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
const widget = { id: "loop-prices", kind: "loop_ui", spaceId: "home" } as const;

const prices: HomeWidgetView = { title: "Prices", renderBody: () => <p>4.10</p> };

const pressed = vi.fn();
const dockClicked = vi.fn();
const sent = vi.fn();

/** The message being written, as a conversation keeps it. */
function messageDraft(first: string) {
  let text = first;
  const listeners = new Set<() => void>();
  return {
    getSnapshot: () => text,
    subscribe: (listener: () => void) => {
      listeners.add(listener);
      return () => void listeners.delete(listener);
    },
    set: (next: string) => {
      text = next;
      for (const listener of listeners) listener();
    },
  };
}

function Chat({
  draft,
  size = "small",
  withTaskPanel = false,
}: {
  draft: ReturnType<typeof messageDraft>;
  size?: HomeWidgetSize | undefined;
  withTaskPanel?: boolean | undefined;
}) {
  const [modeHost, setModeHost] = useState<HTMLDivElement | null>(null);
  const send = useRef(sent);
  const writes = {
    draftSource: draft,
    onDraftChange: draft.set,
    onSend: send.current,
  };
  const mode = useWidgetMode(
    {
      conversationId: undefined,
      enabled: true,
      home: true,
      taskConversationId: undefined,
      workspaceId: "workspace-a",
    },
    writes
  );
  const dock = useWidgetDock(key);
  return (
    <>
      <output data-testid="dock">{dock ? "there" : "not there"}</output>
      {dock ? createPortal(<HomeWidgetFace size={size} view={prices} />, dock) : null}
      <div className="comma-chat-drop-zone" style={{ display: "flex", height: 600 }}>
        <div style={{ flex: 1 }}>
          <button onClick={pressed} type="button">
            An older message
          </button>
        </div>
        <div className="comma-chat-composer-zone">
          <div className="comma-chat-composer-frame">
            <div className="comma-composer-mode-slot" ref={setModeHost} />
            <div
              className="comma-chat-composer-docks"
              data-testid="composer-docks"
              inert={mode.mode !== undefined || undefined}
            >
              {withTaskPanel ? (
                <div
                  className="comma-chat-task-panel"
                  data-testid="status-dock-pill"
                  style={{ height: 36 }}
                >
                  <button onClick={dockClicked} type="button">
                    1 in progress · 2 Loops
                  </button>
                </div>
              ) : null}
            </div>
            <Composer
              {...writes}
              {...mode}
              modeHost={modeHost}
              submitDisabled={false}
            />
          </div>
        </div>
      </div>
    </>
  );
}

const filled = Array.from({ length: homeSpaceWidgetLimit }, (_, index) => ({
  id: `hwg_${index}`,
  workspace_id: "workspace-a",
  space_id: space.id,
  kind: "custom_ui",
  size: "large",
  sort_order: index,
  col: 0,
  title: `Page ${index}`,
  phase: "pinned",
  placement_owner: "user",
  view_rev: 1,
  state_json: {},
  records: [],
  revision: 1,
  created_at: 1,
  updated_at: 1,
}));

async function chat(
  text = "",
  widgets: readonly object[] = [],
  size?: HomeWidgetSize,
  enabled = true,
  withTaskPanel = false
) {
  sent.mockClear();
  pressed.mockClear();
  dockClicked.mockClear();
  const draft = messageDraft(text);
  const core = createScriptedCore({
    values: (topic) =>
      topic.topic === "homeLayout"
        ? ({
            workspace: "workspace-a",
            loaded: true,
            spaces: [space],
            widgets,
            dismissedBuiltinTypes: [],
            dismissedLoopConversationIds: [],
            activeSpaceId: space.id,
            revision: 1,
            failure: null,
          } as unknown as HomeLayoutValue)
        : undefined,
    calls: () => null,
  });
  const { switchLocale } = renderWithLocale(
    core.wrap(
      <CommaAuthContext
        value={
          { userEmail: "lin@example.com", userId: "user-a" } as CommaAuthContextValue
        }
      >
        <HomeSpacesScope enabled={enabled}>
          <Chat draft={draft} size={size} withTaskPanel={withTaskPanel} />
        </HomeSpacesScope>
      </CommaAuthContext>
    )
  );
  await act(async () => clock.advanceFrames(2));
  return { ...draft, switchLocale };
}

const input = () => screen.getByRole("textbox");
const idea = () => input().dataset.placeholder;
const wait = (ms: number) => act(async () => clock.advance(ms));
const replySlot = () => screen.getByTestId("composer-mode-reply-widget");
const advanceWaapi = (el: HTMLElement, ms: number, finish = false) => {
  for (const anim of el.getAnimations({ subtree: true })) {
    if (anim.playState === "running") {
      anim.pause();
    }
    if (finish) {
      anim.finish();
    } else {
      anim.currentTime = Number(anim.currentTime ?? 0) + ms;
    }
  }
};
const focusOn = (focus: Parameters<typeof writeWidgetFocus>[1]) =>
  act(async () => writeWidgetFocus(key, focus));

it("translates the current widget idea before the carousel moves", async () => {
  const { switchLocale } = await chat();
  await focusOn({ kind: "new" });
  await wait(400);
  const composer = input();
  expect(idea()).toBe("Email still waiting on me, the oldest first");
  switchLocale("zh-CN");
  expect(input()).toBe(composer);
  expect(idea()).toBe("还在等我回的邮件，等得最久的排最前");
});

it("turns to a new widget where it stands, and shows one idea after another", async () => {
  await chat();
  const before = input().getBoundingClientRect();
  await focusOn({ kind: "new" });
  await wait(400);
  expect(input()).toHaveFocus();
  expect(input().getBoundingClientRect().top).toBeCloseTo(before.top, 0);
  expect(screen.getByRole("heading", { name: "New widget" })).toBeVisible();

  const seen = new Set<string | undefined>();
  for (let turn = 0; turn < 5; turn += 1) {
    seen.add(idea());
    await wait(4200);
    await wait(150);
  }
  expect(seen.size).toBe(5);

  // The one in sight is taken with Tab, and stands from then on.
  const taken = idea()!;
  await act(() => userEvent.keyboard("{Tab}"));
  expect(input()).toHaveTextContent(taken);
  await wait(10_000);
  expect(input()).toHaveTextContent(taken);
});

it("keeps one idea in sight for a reader who asked for less motion", async () => {
  document.documentElement.dataset.commaReducedMotion = "true";
  await chat();
  await focusOn({ kind: "new" });
  const first = idea();
  await wait(20_000);
  expect(idea()).toBe(first);
  delete document.documentElement.dataset.commaReducedMotion;
});

it("puts the thread out of reach, and a press on it goes back to the message", async () => {
  await chat("half a thought");
  await focusOn({ kind: "reply", title: "Prices", widget });
  await wait(400);
  expect(input()).toHaveTextContent("");
  expect(idea()).toContain("Prices");
  expect(screen.getByTestId("dock")).toHaveTextContent(/^there/);

  const older = screen.getByRole("button", { name: "An older message" });
  const at = older.getBoundingClientRect();
  const hit = document.elementFromPoint(at.left + 4, at.top + 4)!;
  await act(() => userEvent.click(hit, { position: { x: 4, y: 4 } }));
  await wait(400);
  expect(pressed).not.toHaveBeenCalled();
  expect(input()).toHaveTextContent("half a thought");
  await act(() => userEvent.click(older));
  expect(pressed).toHaveBeenCalledOnce();
});

it("leaves on Esc from anywhere, with what was written as the message", async () => {
  const draft = await chat();
  await focusOn({ kind: "reply", title: "Prices", widget });
  await act(() => userEvent.type(input(), "Only the morning"));
  await act(async () => (document.activeElement as HTMLElement).blur());
  await act(() => userEvent.keyboard("{Escape}"));
  await wait(400);
  expect(draft.getSnapshot()).toBe("Only the morning");
  expect(input()).toHaveTextContent("Only the morning");
});

it("sends words on a widget with its name and Space, each under an id of its own", async () => {
  const draft = await chat("half a thought");
  for (const words of ["Only the morning", "Only the morning"]) {
    await focusOn({ kind: "reply", title: "Prices", widget });
    await act(() => userEvent.type(input(), words));
    await act(() => userEvent.keyboard("{Enter}"));
    await wait(400);
  }
  const asked = sent.mock.calls as [
    string,
    {
      clientRequestId?: string;
      attachedTexts?: readonly { source?: string; text: string }[];
    },
  ][];
  expect(asked).toHaveLength(2);
  for (const [text, options] of asked) {
    expect(text).toBe("Only the morning");
    const widgetMeta = options.attachedTexts?.find(
      (item) => item.source === "home_widget"
    )?.text;
    expect(widgetMeta).toContain("widget_action: reply");
    expect(widgetMeta).toContain("widget_title: Prices");
    expect(widgetMeta).toContain("widget_subtitle: Home");
  }
  const ids = asked.map(([, options]) => options.clientRequestId);
  expect(new Set(ids).size).toBe(2);
  expect(ids).not.toContain(undefined);
  expect(draft.getSnapshot()).toBe("half a thought");
  expect(input()).toHaveTextContent("half a thought");
});

it.each([
  ["small", 158],
  ["large", 328],
] as const)(
  "stands a %s widget over the composer as wide as on Home, its close in its corner",
  async (size, width) => {
    await chat("", [], size);
    await focusOn({ kind: "reply", title: "Prices", widget });
    await wait(400);
    const head = screen.getByTestId("composer-mode-reply-widget");
    const region = within(head).getByRole("region");
    const card = region.getBoundingClientRect();
    expect(within(region).getByText("4.10")).toBeVisible();
    expect(card.width).toBe(width);
    expect(card.left).toBe(head.getBoundingClientRect().left);
    const corner = within(region)
      .getByRole("button", { name: "Close" })
      .getBoundingClientRect();
    expect(card.right - corner.right).toBe(8);
    expect(corner.top - card.top).toBe(8);
  }
);

it("asks for nothing that has nowhere to stand, and keeps what was written", async () => {
  await chat("", filled);
  await focusOn({ kind: "new" });
  await act(() => userEvent.type(input(), "Rain?"));
  await act(() => userEvent.keyboard("{Enter}"));
  await wait(400);
  expect(sent).not.toHaveBeenCalled();
  expect(input()).toHaveTextContent("Rain?");
});

it("ends once the widget it writes about is off Home", async () => {
  await chat();
  await focusOn({
    kind: "reply",
    title: "Tides",
    widget: { id: "hwg_tides", kind: "custom_ui", spaceId: "home" },
  });
  await wait(400);
  expect(within(document.body).queryByTestId("composer-veil")).toBeNull();
});

it("offers a new widget in the message box with Home Spaces enabled", async () => {
  await chat("", [], undefined, true);
  await act(() => userEvent.type(input(), "/new"));
  await wait(400);
  expect(screen.queryAllByRole("option", { name: /New widget/ })).toHaveLength(1);
  await focusOn({ kind: "new" });
  await wait(400);
  expect(screen.queryAllByRole("heading", { name: "New widget" })).toHaveLength(1);
});

it("stacks New widget bar cleanly above the composer status dock and composer without vertical overlap", async () => {
  await chat("", [], undefined, true, true);
  await focusOn({ kind: "new" });
  await wait(400);
  const dock = screen.getByTestId("status-dock-pill");
  const modeBar = screen.getByTestId("composer-mode-new-widget");
  expect(dock).toBeVisible();
  expect(modeBar).toBeVisible();
  for (const anim of document.getAnimations()) anim.finish();
  const dockRect = dock.getBoundingClientRect();
  const modeRect = modeBar.getBoundingClientRect();
  const composerRect = input().getBoundingClientRect();
  expect(dockRect.height).toBeGreaterThan(0);
  expect(modeRect.height).toBeGreaterThan(0);
  expect(modeRect.bottom).toBeLessThanOrEqual(dockRect.top);
  expect(dockRect.bottom).toBeLessThanOrEqual(composerRect.top);
});

it("stacks docked reply widget card above the composer status dock and composer", async () => {
  await chat("", [], "large", true, true);
  await focusOn({ kind: "reply", title: "Prices", widget });
  await wait(400);
  const taskPanel = screen.getByTestId("status-dock-pill");
  const head = screen.getByTestId("composer-mode-reply-widget");
  const card = within(head).getByRole("region");
  expect(taskPanel).toBeVisible();
  expect(card).toBeVisible();
  for (const anim of document.getAnimations()) anim.finish();
  const cardRect = card.getBoundingClientRect();
  const taskPanelRect = taskPanel.getBoundingClientRect();
  const composerRect = input().getBoundingClientRect();
  expect(cardRect.height).toBeGreaterThan(0);
  expect(taskPanelRect.height).toBeGreaterThan(0);
  expect(cardRect.bottom).toBeLessThanOrEqual(taskPanelRect.top);
  expect(taskPanelRect.bottom).toBeLessThanOrEqual(composerRect.top);
  // DOM order matches visual order (card -> task panel -> composer) for keyboard Tab order.
  expect(
    head.compareDocumentPosition(taskPanel) & Node.DOCUMENT_POSITION_FOLLOWING
  ).toBeTruthy();
  expect(
    taskPanel.compareDocumentPosition(input()) & Node.DOCUMENT_POSITION_FOLLOWING
  ).toBeTruthy();

  // Middle docks step back under the veil and become inert: clicking dock hits veil, not dock button.
  const docksWrapper = screen.getByTestId("composer-docks");
  expect(docksWrapper).toHaveAttribute("inert");
  const hitAtDock = document.elementFromPoint(
    taskPanelRect.left + taskPanelRect.width / 2,
    taskPanelRect.top + taskPanelRect.height / 2
  );
  expect(hitAtDock?.classList.contains("comma-composer-veil")).toBe(true);

  // Shift+Tab from composer skips inert dock and lands directly on the docked card close button.
  input().focus();
  await act(() => userEvent.keyboard("{Shift>}{Tab}{/Shift}"));
  expect(document.activeElement).toBe(
    within(card).getByRole("button", { name: "Close" })
  );

  // Clicking the veil dismisses widget mode without firing the dock button.
  await act(() => userEvent.click(hitAtDock as Element));
  await wait(400);
  expect(dockClicked).not.toHaveBeenCalled();
  expect(screen.queryByTestId("composer-mode-reply-widget")).toBeNull();
  expect(docksWrapper).not.toHaveAttribute("inert");

  // Re-enter and verify Close button on the docked card stays interactive above the veil.
  await focusOn({ kind: "reply", title: "Prices", widget });
  await wait(400);
  const head2 = screen.getByTestId("composer-mode-reply-widget");
  const card2 = within(head2).getByRole("region");
  await act(() =>
    userEvent.click(within(card2).getByRole("button", { name: "Close" }))
  );
  await wait(400);
  expect(screen.queryByTestId("composer-mode-reply-widget")).toBeNull();
});

it("suppresses mode.head when modeHost is explicitly null (awaiting portal mount)", async () => {
  const draft = messageDraft("");
  const core = createScriptedCore({ values: () => undefined, calls: () => null });
  render(
    core.wrap(
      <CommaI18nProvider locale="en">
        <Composer
          draftSource={draft}
          mode={{
            head: <div data-testid="null-host-head">Mode head</div>,
            id: "widget",
            onLeave: () => undefined,
            placeholder: "Ask",
          }}
          modeHost={null}
          onDraftChange={() => undefined}
          onSend={() => true}
          submitDisabled={false}
        />
      </CommaI18nProvider>
    )
  );
  await act(async () => clock.advanceFrames(2));
  expect(screen.queryByTestId("null-host-head")).toBeNull();
});

it("attaches target_widget_id and reply preview metadata when sending a widget reply", async () => {
  await chat();
  await focusOn({ kind: "reply", title: "Prices", widget });
  await wait(400);
  await act(() => userEvent.type(input(), "Add humidity"));
  await act(() => userEvent.keyboard("{Enter}"));
  await wait(200);
  expect(sent).toHaveBeenCalledOnce();
  const [text, options] = sent.mock.calls[0]!;
  expect(text).toBe("Add humidity");
  expect(options?.attachedTexts).toContainEqual({
    source: "home_widget",
    text: `target_widget_id: ${widget.id}\nwidget_action: reply\nwidget_title: Prices\nwidget_kind: loop\nwidget_subtitle: Home`,
  });
});

it("retains the Reply docked card with data-leaving during exit transition and removes it after menuExit", async () => {
  await chat();
  await focusOn({ kind: "reply", title: "Prices", widget });
  await wait(300);
  const modeEl = screen.getByTestId("composer-mode-reply-widget");
  expect(modeEl).not.toHaveAttribute("data-leaving");

  // Closing marks data-leaving rather than hard-cutting on frame 1
  await focusOn(undefined);
  const leavingEl = screen.getByTestId("composer-mode-reply-widget");
  expect(leavingEl).toHaveAttribute("data-leaving", "");

  // Cleanly removed after Question/AgentCard 240ms fold
  await wait(280);
  expect(screen.queryByTestId("composer-mode-reply-widget")).toBeNull();

  // Interrupting exit mid-fold (after 80ms) smoothly re-opens from live folded height
  await focusOn({ kind: "reply", title: "Prices", widget });
  await wait(40);
  expect(replySlot()).not.toHaveAttribute("data-leaving");
  const fullHeight = replySlot().getBoundingClientRect().height;
  expect(fullHeight).toBeGreaterThan(60);

  await focusOn(undefined);
  await wait(80);
  advanceWaapi(replySlot(), 80);
  expect(replySlot()).toHaveAttribute("data-leaving", "");
  const foldedHeight = replySlot().getBoundingClientRect().height;
  expect(foldedHeight).toBeLessThan(fullHeight - 10);

  await focusOn({ kind: "reply", title: "Prices", widget });
  expect(replySlot()).not.toHaveAttribute("data-leaving");
  await wait(16);
  advanceWaapi(replySlot(), 16);
  const reopenMidHeight = replySlot().getBoundingClientRect().height;
  expect(reopenMidHeight).toBeGreaterThan(foldedHeight);
  expect(reopenMidHeight).toBeLessThan(fullHeight - 4);

  advanceWaapi(replySlot(), 300, true);
  await wait(300);
  expect(replySlot()).toBeVisible();
  expect(
    Math.abs(replySlot().getBoundingClientRect().height - fullHeight)
  ).toBeLessThan(2);

  // Symmetric interrupt: closing mid-reopen continues folding from current intermediate height
  await focusOn(undefined);
  await wait(80);
  advanceWaapi(replySlot(), 80);
  await focusOn({ kind: "reply", title: "Prices", widget });
  await wait(40);
  advanceWaapi(replySlot(), 40);
  const midBeforeReclose = replySlot().getBoundingClientRect().height;
  expect(midBeforeReclose).toBeLessThan(fullHeight - 4);

  await focusOn(undefined);
  await wait(16);
  advanceWaapi(replySlot(), 16);
  const recloseHeight = replySlot().getBoundingClientRect().height;
  expect(recloseHeight).toBeLessThanOrEqual(midBeforeReclose + 2);
  advanceWaapi(replySlot(), 280, true);
  await wait(280);
  expect(screen.queryByTestId("composer-mode-reply-widget")).toBeNull();
});

it("closes an open ChatTaskPanel popover when docks become veiled and lets Escape exit Widget mode", async () => {
  const onLeave = vi.fn();
  const runningItems = [
    {
      archiveVersion: undefined,
      conversationId: "task-1",
      groupId: "g-1",
      loopStop: undefined,
      messageId: undefined,
      needsAttention: false,
      needsInput: false,
      running: true,
      status: "running" as const,
      statusBucket: "in_progress" as const,
      title: "Running task 1",
      turnKey: "turn-1",
      unreadCount: 0,
      updatedAt: 1,
      version: 1,
    },
    {
      archiveVersion: undefined,
      conversationId: "task-2",
      groupId: "g-1",
      loopStop: undefined,
      messageId: undefined,
      needsAttention: false,
      needsInput: false,
      running: true,
      status: "running" as const,
      statusBucket: "in_progress" as const,
      title: "Running task 2",
      turnKey: "turn-2",
      unreadCount: 0,
      updatedAt: 2,
      version: 1,
    },
  ];
  function Harness({ veiled }: { veiled: boolean }) {
    useEffect(() => {
      if (!veiled) return;
      const onKeyDown = (event: KeyboardEvent) => {
        if (event.key === "Escape") onLeave();
      };
      window.addEventListener("keydown", onKeyDown);
      return () => window.removeEventListener("keydown", onKeyDown);
    }, [veiled]);
    return (
      <div className="comma-chat-composer-frame">
        <ComposerDocksVeiledContext.Provider value={veiled}>
          <div className="comma-chat-composer-docks" inert={veiled || undefined}>
            <ChatTaskPanel
              items={runningItems}
              onArchive={vi.fn()}
              onDismiss={vi.fn()}
              onOpen={vi.fn()}
              onReveal={vi.fn()}
            />
          </div>
        </ComposerDocksVeiledContext.Provider>
      </div>
    );
  }

  const { rerender } = await render(<Harness veiled={false} />);
  // Open the dock popover before entering Widget mode.
  const toggle = document.querySelector<HTMLButtonElement>(
    '[data-testid="chat-task-panel"] button[aria-expanded]'
  );
  expect(toggle).not.toBeNull();
  await act(async () => {
    toggle!.click();
  });
  expect(
    document.querySelector(
      '[data-testid="chat-dock-active-popover"], [data-testid="chat-dock-attention-popover"]'
    )
  ).not.toBeNull();

  // Enter Widget mode -> docks become veiled -> popover must close immediately.
  await rerender(<Harness veiled={true} />);
  expect(
    document.querySelector(
      '[data-testid="chat-dock-active-popover"], [data-testid="chat-dock-attention-popover"]'
    )
  ).toBeNull();

  // Pressing Escape must now reach Widget mode onLeave instead of being swallowed by ChatTaskPanel.
  window.dispatchEvent(
    new KeyboardEvent("keydown", { bubbles: true, cancelable: true, key: "Escape" })
  );
  expect(onLeave).toHaveBeenCalledTimes(1);
});
