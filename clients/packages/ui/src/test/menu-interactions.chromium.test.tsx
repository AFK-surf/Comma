import "@comma/ui/styles.css";

import { Button } from "@comma/ui/components/Button";
import { Dropdown } from "@comma/ui/components/dropdown";
import { HoverCard, HoverPanel } from "@comma/ui/components/hover-card";
import { OverlayBoundaryProvider } from "@comma/ui/components/portal";
import {
  Menu,
  MenuItem,
  MenuPopover,
  MenuSeparator,
  MenuTrigger,
  SharedSubmenu,
  SharedSubmenuScope,
  SubmenuTrigger,
} from "@comma/ui/components/menu";
import { motionDuration, spacing } from "@comma/ui/tokens";
import {
  SelectionActionBar,
  type SelectionActionBarAnchor,
  type SelectionActionBarDirection,
} from "@comma/ui/components/selection-action-bar";
import { TaskListItem } from "@comma/ui/components/TaskListItem";
import { Tooltip } from "@comma/ui/components/tooltip";
import { TrashCanIcon } from "@comma/ui/components/icons";
import "@comma/test-utils/browser-commands";
import { StrictMode, useEffect, useRef, useState } from "react";
import { createRoot, type Root } from "react-dom/client";
import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { commands, page, userEvent } from "vitest/browser";

// Pointer, keyboard, selection and motion behavior of the shared menu, tooltip,
// selection bar, dropdown and press-feedback components, in real Chromium.

const fixtureStyles = `
[data-testid="button-feedback-fixture"] button {
  width: 100px;
  height: 40px;
  transform-origin: center;
}
@layer components {
  [data-testid="button-feedback-fixture"] .existing-transform-feedback {
    transition: transform 120ms linear;
  }
  [data-testid="button-feedback-fixture"] .existing-transform-feedback:active {
    transform: scale(0.94);
  }
}
[data-testid="button-feedback-fixture"] .custom-action-feedback {
  scale: 1;
  transition: scale 120ms linear;
}
[data-testid="button-feedback-fixture"] .custom-action-feedback[data-action-pressed] {
  scale: 0.94;
}
`;

/** Mirrors the chat surface: select text, act on it from a floating bar. */
function SelectionActionBarFixture() {
  const [anchor, setAnchor] = useState<SelectionActionBarAnchor | null>(null);
  const [direction, setDirection] = useState<SelectionActionBarDirection>("none");
  const [quoted, setQuoted] = useState("none");

  // Document-level, exactly as the app's own selection hook listens.
  useEffect(() => {
    const syncSelection = () => {
      const selection = window.getSelection();
      if (!selection || selection.isCollapsed || selection.rangeCount === 0) {
        setAnchor(null);
        return;
      }
      const rect = selection.getRangeAt(0).getBoundingClientRect();
      setAnchor({
        bottom: rect.bottom,
        left: rect.left,
        right: rect.right,
        top: rect.top,
      });
      const { anchorNode, anchorOffset, focusNode, focusOffset } = selection;
      if (!anchorNode || !focusNode) {
        setDirection("none");
      } else if (anchorNode === focusNode) {
        setDirection(anchorOffset < focusOffset ? "forward" : "backward");
      } else {
        const position = anchorNode.compareDocumentPosition(focusNode);
        setDirection(
          position & Node.DOCUMENT_POSITION_FOLLOWING ? "forward" : "backward"
        );
      }
    };

    document.addEventListener("pointerup", syncSelection);
    document.addEventListener("keyup", syncSelection);
    return () => {
      document.removeEventListener("pointerup", syncSelection);
      document.removeEventListener("keyup", syncSelection);
    };
  }, []);

  return (
    <section
      aria-label="Selection action bar fixture"
      className="mt-10 flex flex-col gap-6"
    >
      <p className="max-w-[420px]" data-testid="selection-source-top">
        A passage pinned to the very top of the page, so the bar has to flip below the
        selection instead of resting above it.
      </p>
      <p className="max-w-[420px]" data-testid="selection-source">
        圆橡皮，中间留出金属箍空隙。点 形状 → 铅笔 会得到一支完整的铅笔。
      </p>
      <div data-testid="selection-quoted">Quoted: {quoted}</div>
      {/* Room below, so the top passage can be scrolled to the very top. */}
      <div aria-hidden className="h-[1200px]" />
      <SelectionActionBar
        actions={[
          {
            id: "add-to-chat",
            label: "Add to chat",
            onPress: () => {
              setQuoted(window.getSelection()?.toString() ?? "");
              window.getSelection()?.removeAllRanges();
              setAnchor(null);
            },
            shortcut: ["⌘", "L"],
          },
        ]}
        anchor={anchor}
        ariaLabel="Selection menu"
        direction={direction}
      />
    </section>
  );
}

const longDropdownItems = Array.from({ length: 20 }, (_, index) => ({
  id: `option-${index + 1}`,
  label: `Option ${index + 1}`,
}));

// A font menu's length: each option previews its own family.
const fontDropdownItems = Array.from({ length: 300 }, (_, index) => ({
  id: `family-${index + 1}`,
  label: `Family ${index + 1}`,
  fontFamily: index % 2 ? "serif" : "monospace",
}));

const modelOptions = ["Opus 5.5", "Sonnet 5.5", "Haiku 5.5", "Fable 5.1"];

// Taller than the room above or below its button.
const longMenuRows = Array.from({ length: 40 }, (_, index) => `Row ${index + 1}`);

/** A single-selection menu whose checked row opens over its button. */
function SelectionMenuFixture() {
  const triggerRef = useRef<HTMLSpanElement>(null);
  const [model, setModel] = useState("Sonnet 5.5");
  return (
    <span className="inline-flex" ref={triggerRef}>
      <MenuTrigger>
        <Button hierarchy="secondary-gray">{model}</Button>
        <MenuPopover
          selectionAlign={{
            items: modelOptions.map(() => ({})),
            selectedIndex: modelOptions.indexOf(model),
            triggerRef,
          }}
        >
          <Menu
            aria-label="Model"
            disallowEmptySelection
            onSelectionChange={(keys) => {
              if (keys !== "all") setModel(String([...keys][0]));
            }}
            selectedKeys={[model]}
            selectionMode="single"
            variant="embedded"
          >
            {modelOptions.map((option) => (
              <MenuItem id={option} key={option} selectionIndicator="check">
                {option}
              </MenuItem>
            ))}
          </Menu>
        </MenuPopover>
      </MenuTrigger>
    </span>
  );
}

function MenuFixture() {
  const [lastTaskAction, setLastTaskAction] = useState("none");
  const [isCustomActionPressed, setIsCustomActionPressed] = useState(false);

  return (
    <main className="min-h-screen bg-primary p-8 text-primary">
      <section
        aria-label="Tooltip interaction fixture"
        className="mx-auto flex max-w-[720px] items-center gap-6"
      >
        <div
          className="rounded-md border border-primary p-3"
          data-testid="tooltip-neutral-area"
        >
          Neutral pointer area
        </div>
        <Tooltip content="Primary tip" placement="bottom">
          <Button hierarchy="secondary-gray">Primary tooltip target</Button>
        </Tooltip>
      </section>
      <section className="mx-auto flex max-w-[480px] flex-col items-start gap-6">
        <MenuTrigger>
          <Button hierarchy="secondary-gray">Open task actions</Button>
          <MenuPopover>
            <Menu aria-label="Task actions">
              <MenuItem id="rename" shortcut="⌥⌘R">
                Rename task
              </MenuItem>
              <MenuSeparator />
              <MenuItem icon={<TrashCanIcon />} id="delete" tone="destructive">
                Delete
              </MenuItem>
            </Menu>
          </MenuPopover>
        </MenuTrigger>
        <MenuTrigger>
          <Button hierarchy="secondary-gray">Open connected filters</Button>
          <MenuPopover closeSubmenusOnPointerLeave isNonModal>
            <Menu aria-label="Connected filters">
              <SubmenuTrigger delay={0}>
                <MenuItem id="status" shortcut="›">
                  Status
                </MenuItem>
                <MenuPopover animation="none" offset={0} placement="left top">
                  <Menu aria-label="Status options">
                    <MenuItem id="backlog">Backlog</MenuItem>
                    <MenuItem id="todo">Todo</MenuItem>
                    <MenuItem id="in-progress">In progress</MenuItem>
                    <MenuItem id="done">Done</MenuItem>
                  </Menu>
                </MenuPopover>
              </SubmenuTrigger>
              <SubmenuTrigger delay={0}>
                <MenuItem id="worker" shortcut="›">
                  Worker
                </MenuItem>
                <MenuPopover animation="none" offset={0} placement="left top">
                  <Menu aria-label="Worker options">
                    <MenuItem id="codex">Codex</MenuItem>
                  </Menu>
                </MenuPopover>
              </SubmenuTrigger>
              <SubmenuTrigger delay={0}>
                <MenuItem id="platform" shortcut="›">
                  Platform
                </MenuItem>
                <MenuPopover animation="none" offset={0} placement="left top">
                  <Menu aria-label="Platform options">
                    <MenuItem id="slack">Slack</MenuItem>
                  </Menu>
                </MenuPopover>
              </SubmenuTrigger>
            </Menu>
          </MenuPopover>
        </MenuTrigger>
        <MenuTrigger>
          <Button hierarchy="secondary-gray">Open safe-area actions</Button>
          <MenuPopover
            closeSubmenusOnPointerLeave
            offset={spacing.xs}
            placement="bottom start"
          >
            <Menu
              aria-label="Safe-area actions"
              onAction={(key) => setLastTaskAction(String(key))}
            >
              <SubmenuTrigger delay={motionDuration.submenuOpenDelay}>
                <MenuItem id="share" shortcut="›">
                  Share
                </MenuItem>
                <MenuPopover animation="none" offset={spacing.xs} placement="right top">
                  <Menu
                    aria-label="Share options"
                    onAction={(key) => setLastTaskAction(String(key))}
                  >
                    <MenuItem id="copy-link">Copy link</MenuItem>
                    <MenuItem id="email">Email</MenuItem>
                    <MenuItem id="message">Message</MenuItem>
                    <MenuItem id="invite">Invite people</MenuItem>
                    <MenuItem id="embed">Embed</MenuItem>
                  </Menu>
                </MenuPopover>
              </SubmenuTrigger>
              <SubmenuTrigger delay={motionDuration.submenuOpenDelay}>
                <MenuItem id="move-to" shortcut="›">
                  Move to
                </MenuItem>
                <MenuPopover animation="none" offset={spacing.xs} placement="right top">
                  <Menu
                    aria-label="Move to options"
                    onAction={(key) => setLastTaskAction(String(key))}
                  >
                    <MenuItem id="inbox">Inbox</MenuItem>
                    <MenuItem id="archive">Archive</MenuItem>
                  </Menu>
                </MenuPopover>
              </SubmenuTrigger>
              <MenuItem id="duplicate">Duplicate</MenuItem>
            </Menu>
          </MenuPopover>
        </MenuTrigger>
        <MenuTrigger>
          <Button hierarchy="secondary-gray">Open shared submenu</Button>
          <MenuPopover closeSubmenusOnPointerLeave placement="bottom start">
            <SharedSubmenuScope>
              <Menu aria-label="Models">
                <SubmenuTrigger delay={0}>
                  <MenuItem id="gpt" shortcut="›">
                    GPT
                  </MenuItem>
                  <SharedSubmenu>
                    <MenuPopover animation="none" offset={0} placement="right top">
                      <Menu aria-label="GPT efforts">
                        <MenuItem id="gpt-low">Low effort</MenuItem>
                        <MenuItem id="gpt-medium">Medium effort</MenuItem>
                        <MenuItem id="gpt-high">High effort</MenuItem>
                        <MenuItem id="gpt-max">Max effort</MenuItem>
                      </Menu>
                    </MenuPopover>
                  </SharedSubmenu>
                </SubmenuTrigger>
                <SubmenuTrigger delay={0}>
                  <MenuItem id="claude" shortcut="›">
                    Claude
                  </MenuItem>
                  <SharedSubmenu>
                    <MenuPopover animation="none" offset={0} placement="right top">
                      <Menu aria-label="Claude efforts">
                        <MenuItem id="claude-standard">Standard</MenuItem>
                      </Menu>
                    </MenuPopover>
                  </SharedSubmenu>
                </SubmenuTrigger>
              </Menu>
            </SharedSubmenuScope>
          </MenuPopover>
        </MenuTrigger>
        <SelectionMenuFixture />
        <TaskListItem
          aria-label="Keyboard task row"
          contextMenu={{
            "aria-label": "Keyboard task actions",
            onAction: (key) => setLastTaskAction(String(key)),
            children: (
              <>
                <MenuItem id="rename-task">Rename keyboard task</MenuItem>
                <MenuItem id="delete-task" tone="destructive">
                  Delete keyboard task
                </MenuItem>
              </>
            ),
          }}
          icon={<span>•</span>}
          title="Keyboard context menu task"
        />
        <output aria-live="polite" data-testid="last-task-action">
          Last task action: {lastTaskAction}
        </output>
      </section>
      <section
        aria-label="Button press feedback fixture"
        className="mt-10 flex gap-6"
        data-testid="button-feedback-fixture"
      >
        <button type="button">Global press feedback</button>
        <button
          className="existing-transform-feedback"
          data-no-press-feedback
          type="button"
        >
          Existing transform feedback
        </button>
        <button
          className="custom-action-feedback"
          data-action-pressed={isCustomActionPressed || undefined}
          data-no-press-feedback
          onPointerCancel={() => setIsCustomActionPressed(false)}
          onPointerDown={() => setIsCustomActionPressed(true)}
          onPointerLeave={() => setIsCustomActionPressed(false)}
          onPointerUp={() => setIsCustomActionPressed(false)}
          type="button"
        >
          Custom action feedback
        </button>
      </section>
      <SelectionActionBarFixture />
      <section
        aria-label="Long dropdown scroll fallback fixture"
        className="fixed right-xl bottom-7xl"
      >
        <Dropdown
          defaultValue="option-3"
          items={longDropdownItems}
          size="sm"
          width="content"
        />
      </section>
      <section aria-label="Long menu fixture" className="fixed top-[60vh] left-[45%]">
        <MenuTrigger>
          <Button hierarchy="secondary-gray">Open long list</Button>
          <MenuPopover>
            <Menu aria-label="Long list">
              {longMenuRows.map((row) => (
                <MenuItem id={row} key={row}>
                  {row}
                </MenuItem>
              ))}
            </Menu>
          </MenuPopover>
        </MenuTrigger>
      </section>
      <section
        aria-label="Virtualized dropdown fixture"
        className="fixed top-[50vh] left-xl w-64"
      >
        <Dropdown
          className="w-full"
          defaultValue="family-280"
          items={fontDropdownItems}
          size="sm"
          virtualized
        />
      </section>
    </main>
  );
}

let root: Root | undefined;

/** Two files whose hover cards open beside them, as a Task panel lists them, on the pointer's events alone. */
function HoverCardFixture() {
  return (
    <div className="flex flex-col items-end p-40">
      {["First", "Second"].map((name) => (
        <HoverCard
          closeDelay={0}
          content={<p>{name} preview</p>}
          delay={0}
          key={name}
          placement="start top"
          pointerOnly
        >
          <button className="h-8 w-40" type="button">
            {name} file
          </button>
        </HoverCard>
      ))}
      <div className="size-40" data-testid="hover-card-neutral-area" />
    </div>
  );
}

function BoundedHoverCardFixture() {
  const boundaryRef = useRef<HTMLDivElement | null>(null);
  return (
    <div className="flex">
      <div
        className="flex flex-col items-end justify-center gap-4 border"
        data-testid="bounded-pane"
        ref={boundaryRef}
        style={{ width: 520, height: 360, padding: 16 }}
      >
        <OverlayBoundaryProvider boundaryRef={boundaryRef}>
          <HoverCard
            closeDelay={0}
            content={<p>Bounded quote preview</p>}
            delay={0}
            placement="top start"
          >
            <button className="h-10 w-60" type="button">
              Right quote
            </button>
          </HoverCard>
          <HoverCard
            className="w-max max-w-[200px]"
            closeDelay={0}
            content={
              <p>
                A long single-line file path that must stay capped at the caller&apos;s
                tighter max-width even inside a wider boundary
              </p>
            }
            delay={0}
            placement="top end"
          >
            <button className="h-10 w-28 self-start" type="button">
              Capped file
            </button>
          </HoverCard>
          <HoverPanel
            className="w-max max-w-[200px]"
            closeDelay={0}
            content={
              <p className="p-2">
                A long single-line panel description that must stay within both the
                caller cap and a shrinking boundary
              </p>
            }
            delay={0}
            label="Capped panel details"
            placement="top start"
          >
            <button className="h-10 w-28 self-start" type="button">
              Capped panel
            </button>
          </HoverPanel>
        </OverlayBoundaryProvider>
        <div className="size-20" data-testid="bounded-neutral" />
      </div>
      <div style={{ width: 320, height: 360 }} />
    </div>
  );
}

async function mountHoverCards() {
  root?.unmount();
  document.body.replaceChildren();
  const container = document.createElement("div");
  document.body.append(container);
  root = createRoot(container);
  root.render(
    <StrictMode>
      <HoverCardFixture />
    </StrictMode>
  );
  await expect.element(page.getByRole("button", { name: "First file" })).toBeVisible();
}

/** A card that leaves at once is clear in the next frame; React Aria may unmount it later. */
const shown = (card: HTMLElement | undefined) =>
  card !== undefined && getComputedStyle(card).opacity !== "0";
const hoverCard = (text: string) =>
  [...document.querySelectorAll<HTMLElement>('[data-slot="hover-card"]')].find((card) =>
    card.textContent?.includes(text)
  );
/** A file's hover card, as the page shows it. */
const previewOf = (name: string) =>
  page.getByRole("tooltip").filter({ hasText: `${name} preview` });

async function mountFixture() {
  root?.unmount();
  document.body.replaceChildren();
  window.scrollTo(0, 0);
  const style = document.createElement("style");
  style.textContent = fixtureStyles;
  document.head.append(style);
  const container = document.createElement("div");
  container.id = "root";
  document.body.append(container);
  root = createRoot(container);
  root.render(
    <StrictMode>
      <MenuFixture />
    </StrictMode>
  );
  await expect
    .element(page.getByRole("button", { name: "Primary tooltip target" }))
    .toBeVisible();
  await document.fonts.ready;
}

const query = <T extends Element = HTMLElement>(selector: string) =>
  document.querySelector<T>(selector);
const nextFrames = () =>
  new Promise<void>((resolve) =>
    requestAnimationFrame(() => requestAnimationFrame(() => resolve()))
  );
const rectOf = (element: Element) => element.getBoundingClientRect();
const center = (element: Element) => {
  const rect = rectOf(element);
  return { x: rect.left + rect.width / 2, y: rect.top + rect.height / 2 };
};
const sweepPointer = async (
  from: { x: number; y: number },
  to: { x: number; y: number },
  steps: number
) => {
  for (let step = 1; step <= steps; step += 1) {
    const t = step / steps;
    await commands.mouseMove(
      from.x + (to.x - from.x) * t,
      from.y + (to.y - from.y) * t,
      1
    );
  }
};
/** Where the first text in `element` starts to paint. */
const textLeft = (element: Element) => {
  const range = document.createRange();
  range.selectNodeContents(
    document.createTreeWalker(element, NodeFilter.SHOW_TEXT).nextNode()!
  );
  return range.getBoundingClientRect().left;
};
const transitionDurationsAreZero = (element: Element) =>
  getComputedStyle(element)
    .transitionDuration.split(",")
    .map((duration) => duration.trim())
    .every((duration) => duration === "0s" || duration === "0ms");

/** Jumps every finite running animation to its end instead of waiting for it. */
async function finishMotion() {
  await nextFrames();
  for (const animation of document.getAnimations()) {
    if (animation.effect?.getComputedTiming().iterations !== Infinity)
      animation.finish();
  }
}

/** Scrolls a fixture paragraph into view and selects it as a pointer sweep would. */
function selectFixtureText(
  testId: string,
  block: ScrollLogicalPosition,
  backward = false
) {
  const element = query(`[data-testid="${testId}"]`)!;
  element.scrollIntoView({ block });
  const range = document.createRange();
  range.selectNodeContents(element);
  const selection = window.getSelection()!;
  selection.removeAllRanges();
  if (backward) {
    selection.setBaseAndExtent(
      range.endContainer,
      range.endOffset,
      range.startContainer,
      range.startOffset
    );
  } else {
    selection.addRange(range);
  }
  element.dispatchEvent(new PointerEvent("pointerup", { bubbles: true }));
}

const barAttribute = (name: string) =>
  query('[data-slot="selection-action-bar"]')?.getAttribute(name);

function selectionBarGeometry(bar: HTMLElement) {
  const rect = window.getSelection()!.getRangeAt(0).getBoundingClientRect();
  const top = Number.parseFloat(bar.style.top);
  const left = Number.parseFloat(bar.style.left);
  return {
    topClearance: rect.top - (top + bar.offsetHeight),
    bottomClearance: top - rect.bottom,
    centered: Math.abs(left + bar.offsetWidth / 2 - (rect.left + rect.right) / 2) < 1,
  };
}

function dropdownScrollSnapshot(viewport: HTMLElement) {
  const viewportRect = rectOf(viewport);
  const firstVisibleOption = [
    ...viewport.querySelectorAll<HTMLElement>('[role="option"]'),
  ].find((option) => {
    const optionRect = rectOf(option);
    return optionRect.bottom > viewportRect.top && optionRect.top < viewportRect.bottom;
  });
  return {
    firstVisibleOption: firstVisibleOption?.textContent?.trim() ?? null,
    scrollTop: viewport.scrollTop,
  };
}

const inViewport = (element: Element, viewport: Element) => {
  const rect = rectOf(element);
  const bounds = rectOf(viewport);
  return rect.top >= bounds.top - 1 && rect.bottom <= bounds.bottom + 1;
};

const appState = () => ({
  appIsInert: query("#root")?.inert,
  documentOverflow: getComputedStyle(document.documentElement).overflow,
});

const optionFont = (option: Element) =>
  getComputedStyle(option.querySelector('[data-slot="dropdown-option-label"]')!)
    .fontFamily;
const itemClasses = (item: { element(): Element }) =>
  item.element().querySelector('[data-slot="menu-item-content"]')!.className;
const exitingPopovers = () =>
  document.querySelectorAll('[data-slot="menu-popover"][data-exiting]');

async function holdButton(name: string) {
  await userEvent.hover(page.getByRole("button", { name }));
  await commands.mouseDown();
  await nextFrames();
  for (const animation of document.getAnimations()) animation.finish();
  const element = page.getByRole("button", { name }).element();
  const style = getComputedStyle(element);
  return {
    scale: style.scale,
    transform: style.transform,
    transitionDuration: style.transitionDuration,
    transitionProperty: style.transitionProperty,
    width: rectOf(element).width,
  };
}

beforeEach(async () => {
  await page.viewport(1280, 720);
});

afterEach(async () => {
  await commands.mouseUp().catch(() => {});
  document.documentElement.style.removeProperty("--motion-duration-menu-exit");
  document.documentElement.style.removeProperty("--motion-duration-hover-card-enter");
  document.documentElement.style.removeProperty("--motion-duration-hover-card-exit");
  window.getSelection()?.removeAllRanges();
  root?.unmount();
  root = undefined;
  document.body.replaceChildren();
});

describe("menu, tooltip and selection components in the browser", () => {
  it("tooltip motion follows pointer and keyboard intent", async () => {
    await mountFixture();
    const target = page.getByRole("button", { name: "Primary tooltip target" });
    const neutral = page.getByTestId("tooltip-neutral-area");

    await userEvent.click(target);
    await userEvent.hover(neutral);
    await expect.element(page.getByRole("tooltip")).not.toBeInTheDocument();

    await userEvent.hover(target);
    const pointerTooltip = page.getByRole("tooltip", { name: "Primary tip" });
    await expect.element(pointerTooltip).toBeVisible();
    expect(pointerTooltip.element().getAttribute("data-instant")).toBeNull();
    expect(transitionDurationsAreZero(pointerTooltip.element())).toBe(false);

    await mountFixture();
    await userEvent.hover(page.getByTestId("tooltip-neutral-area"));
    await userEvent.keyboard("{Tab}");
    await expect
      .element(page.getByRole("button", { name: "Primary tooltip target" }))
      .toHaveFocus();
    const keyboardTooltip = page.getByRole("tooltip", { name: "Primary tip" });
    await expect.element(keyboardTooltip).toHaveAttribute("data-instant", "true");
    expect(transitionDurationsAreZero(keyboardTooltip.element())).toBe(true);
  });

  it("a hover card fades out when the pointer leaves, and goes at once when another takes over or a press dismisses it", async () => {
    // A long exit, so a card that fades is still there to see.
    document.documentElement.style.setProperty(
      "--motion-duration-hover-card-exit",
      "2000ms"
    );
    await mountHoverCards();
    const first = page.getByRole("button", { name: "First file" });
    const second = page.getByRole("button", { name: "Second file" });
    const neutral = page.getByTestId("hover-card-neutral-area");
    await userEvent.hover(neutral);

    await userEvent.hover(first);
    await expect.element(previewOf("First")).toBeInTheDocument();
    expect(previewOf("First").element().dataset.instant).toBeUndefined();

    // The next file's card replaces it at once.
    await userEvent.hover(second);
    await expect.element(previewOf("Second")).toHaveAttribute("data-instant", "true");
    await nextFrames();
    expect(shown(hoverCard("First preview"))).toBe(false);

    // That card still fades out when the pointer leaves the list.
    await userEvent.hover(neutral);
    await expect.element(previewOf("Second")).toHaveAttribute("data-exiting");
    const leaving = previewOf("Second").element();
    expect(leaving.dataset.instant).toBeUndefined();
    expect(transitionDurationsAreZero(leaving)).toBe(false);
    await finishMotion();
    await expect.element(previewOf("Second")).not.toBeInTheDocument();
    await expect.element(previewOf("First")).not.toBeInTheDocument();

    // A press dismisses the card at once.
    await userEvent.hover(first);
    await expect.element(previewOf("First")).toBeInTheDocument();
    await userEvent.click(first);
    await nextFrames();
    expect(shown(hoverCard("First preview"))).toBe(false);
  });

  it("a bounded hover card keeps its exit transition, stays within its boundary, and preserves tighter max-width classes", async () => {
    document.documentElement.style.setProperty(
      "--motion-duration-hover-card-exit",
      "2000ms"
    );

    root?.unmount();
    document.body.replaceChildren();
    const container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);
    root.render(
      <StrictMode>
        <BoundedHoverCardFixture />
      </StrictMode>
    );

    const pane = page.getByTestId("bounded-pane");
    const quoteTrigger = page.getByRole("button", { name: "Right quote" });
    const fileTrigger = page.getByRole("button", { name: "Capped file" });
    const panelTrigger = page.getByRole("button", { name: "Capped panel" });
    const neutral = page.getByTestId("bounded-neutral");
    await expect.element(quoteTrigger).toBeVisible();

    await userEvent.hover(quoteTrigger);
    const quoteCard = page.getByRole("tooltip");
    await expect.element(quoteCard).toBeVisible();
    await finishMotion();
    const paneRect = rectOf(pane.element());
    const quoteCardRect = rectOf(quoteCard.element());
    expect(quoteCard.element().dataset.bounded).toBe("true");
    expect(quoteCardRect.right).toBeLessThanOrEqual(paneRect.right);

    // Leaving a bounded card fades it out via data-exiting, matching unbounded cards.
    await userEvent.hover(neutral);
    await expect.element(quoteCard).toHaveAttribute("data-exiting");
    expect(transitionDurationsAreZero(quoteCard.element())).toBe(false);
    await finishMotion();
    await expect.element(quoteCard).not.toBeInTheDocument();

    // Dismissing mid-enter must cancel the in-flight filter transition and
    // unmount immediately instead of lingering behind the next surface.
    document.documentElement.style.setProperty(
      "--motion-duration-hover-card-enter",
      "2000ms"
    );
    await userEvent.hover(quoteTrigger);
    await expect.element(quoteCard).toBeInTheDocument();
    await nextFrames();
    await userEvent.click(quoteTrigger);
    await nextFrames();
    expect(document.querySelector('[data-slot="hover-card"]')).toBeNull();
    document.documentElement.style.removeProperty("--motion-duration-hover-card-enter");

    // A caller's smaller max-w utility wins in a wide boundary, yet clamps to
    // the boundary when the pane narrows below that cap, then restores on grow.
    await userEvent.hover(fileTrigger);
    const fileCard = page.getByRole("tooltip");
    await expect.element(fileCard).toBeVisible();
    await finishMotion();
    const widePaneRect = rectOf(pane.element());
    const wideFileRect = rectOf(fileCard.element());
    expect(wideFileRect.width).toBeGreaterThan(180);
    expect(wideFileRect.width).toBeLessThanOrEqual(201);
    expect(wideFileRect.left).toBeGreaterThanOrEqual(widePaneRect.left);
    expect(wideFileRect.right).toBeLessThanOrEqual(widePaneRect.right);

    (pane.element() as HTMLElement).style.width = "180px";
    await nextFrames();
    expect(fileCard.element().hasAttribute("data-exiting")).toBe(false);
    const narrowPaneRect = rectOf(pane.element());
    const narrowFileRect = rectOf(fileCard.element());
    expect(narrowFileRect.width).toBeLessThanOrEqual(157);
    expect(narrowFileRect.left).toBeGreaterThanOrEqual(narrowPaneRect.left);
    expect(narrowFileRect.right).toBeLessThanOrEqual(narrowPaneRect.right);

    (pane.element() as HTMLElement).style.width = "520px";
    await nextFrames();
    expect(fileCard.element().hasAttribute("data-exiting")).toBe(false);
    const restoredFileRect = rectOf(fileCard.element());
    expect(restoredFileRect.width).toBeGreaterThan(180);
    expect(restoredFileRect.width).toBeLessThanOrEqual(201);

    // Dismiss the card, then check the same wide -> narrow -> wide clamping on HoverPanel.
    await userEvent.keyboard("{Escape}");
    await expect.element(fileCard).not.toBeInTheDocument();

    await userEvent.hover(panelTrigger);
    const panel = page.getByRole("dialog", { name: "Capped panel details" });
    await expect.element(panel).toBeVisible();
    await finishMotion();
    const widePanelRect = rectOf(panel.element());
    expect(widePanelRect.width).toBeGreaterThan(180);
    expect(widePanelRect.width).toBeLessThanOrEqual(201);
    expect(widePanelRect.left).toBeGreaterThanOrEqual(widePaneRect.left);
    expect(widePanelRect.right).toBeLessThanOrEqual(widePaneRect.right);

    (pane.element() as HTMLElement).style.width = "180px";
    await nextFrames();
    const narrowPanelPaneRect = rectOf(pane.element());
    const narrowPanelRect = rectOf(panel.element());
    expect(narrowPanelRect.width).toBeLessThanOrEqual(157);
    expect(narrowPanelRect.left).toBeGreaterThanOrEqual(narrowPanelPaneRect.left);
    expect(narrowPanelRect.right).toBeLessThanOrEqual(narrowPanelPaneRect.right);

    (pane.element() as HTMLElement).style.width = "520px";
    await nextFrames();
    const restoredPanelRect = rectOf(panel.element());
    expect(restoredPanelRect.width).toBeGreaterThan(180);
    expect(restoredPanelRect.width).toBeLessThanOrEqual(201);
  });

  it("selection action bar rests above the selection and flips near the top edge", async () => {
    await mountFixture();
    selectFixtureText("selection-source", "center");

    await expect.poll(() => barAttribute("data-placement")).toBe("top");
    await expect.poll(() => barAttribute("data-visible")).toBe("true");
    const barElement = query('[data-slot="selection-action-bar"]')!;
    const keycaps = [...barElement.querySelectorAll("kbd")].map((node) => {
      const rect = rectOf(node);
      return { height: Math.round(rect.height), width: Math.round(rect.width) };
    });
    expect(
      [...barElement.querySelectorAll("kbd")].map((node) => node.textContent)
    ).toEqual(["⌘", "L"]);
    // A wide symbol and a narrow letter occupy the same square keycap.
    expect(keycaps[0]).toEqual(keycaps[1]);
    expect(keycaps[0]!.width).toBe(keycaps[0]!.height);
    // The label sits further from its keycaps than the keycaps from each other.
    const action = page.getByRole("button", { name: "Add to chat" }).element();
    expect(getComputedStyle(action).columnGap).toBe("4px");
    expect(
      getComputedStyle(query('[data-slot="selection-action-bar-keys"]')!).columnGap
    ).toBe("2px");
    await expect
      .poll(() => selectionBarGeometry(barElement))
      .toMatchObject({ topClearance: 8, centered: true });

    await userEvent.click(page.getByRole("button", { name: "Add to chat" }));
    await expect
      .element(page.getByTestId("selection-quoted"))
      .toHaveTextContent("圆橡皮");
    await expect
      .poll(
        () => query('[data-slot="selection-action-bar"]')?.checkVisibility() ?? false
      )
      .toBe(false);

    // A selection scrolled hard against the viewport top has no room above it.
    selectFixtureText("selection-source-top", "start");
    await expect.poll(() => barAttribute("data-placement")).toBe("bottom");
    await expect
      .poll(() => selectionBarGeometry(query('[data-slot="selection-action-bar"]')!))
      .toMatchObject({ bottomClearance: 8 });
  });

  it("selection reply field wraps a long question and grows with it", async () => {
    root?.unmount();
    document.body.replaceChildren();
    const container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);
    root.render(
      <StrictMode>
        <SelectionActionBar
          actions={[
            {
              id: "add-to-chat",
              label: "Add to chat",
              onPress: () => {},
              shortcut: ["⌘", "L"],
            },
          ]}
          anchor={{ bottom: 420, left: 400, right: 600, top: 400 }}
          ariaLabel="Selection menu"
          reply={{
            excerpt: "圆橡皮，中间留出金属箍空隙。",
            failedLabel: "Couldn't send.",
            onDismiss: () => {},
            onEngage: () => {},
            onSubmit: () => undefined,
            placeholder: "Ask about this…",
          }}
        />
      </StrictMode>
    );
    const field = page.getByRole("textbox", { name: "Ask about this…" });
    await expect.element(field).toBeVisible();
    await document.fonts.ready;
    const textarea = field.element() as HTMLTextAreaElement;
    // Layout metrics, not painted rects: the bar's enter transition scales it.
    const oneLine = textarea.offsetHeight;
    const bar = query('[data-slot="selection-action-bar"]')!;

    // The fill's input event commits the text and re-places the bar before it
    // resolves, so the layout below is final.
    await userEvent.fill(
      textarea,
      "这段推测里哪一句站不住？请把它换成我平时会遇到的场景，再说一遍为什么好笑。"
    );
    expect(textarea.offsetHeight).toBeGreaterThan(oneLine);
    // Wrapped, not scrolled sideways.
    expect(textarea.scrollWidth).toBeLessThanOrEqual(textarea.clientWidth);
    // The actions sit on the field's last line.
    const action = page
      .getByRole("button", { name: "Add to chat" })
      .element() as HTMLElement;
    expect(
      Math.abs(
        action.offsetTop +
          action.offsetHeight -
          (textarea.offsetTop + textarea.offsetHeight)
      )
    ).toBeLessThanOrEqual(4);
    // Grown upward: the bar still rests its gap above the selection.
    expect(bar.offsetTop + bar.offsetHeight).toBe(392);
  });

  it("selection action bar arrives along the direction the selection was drawn", async () => {
    await mountFixture();
    const travel = () =>
      Number.parseFloat(
        getComputedStyle(query('[data-slot="selection-action-bar"]')!).getPropertyValue(
          "--comma-selection-action-bar-travel"
        )
      );

    selectFixtureText("selection-source", "center");
    await expect.poll(() => barAttribute("data-direction")).toBe("forward");
    // A left-to-right sweep hands the bar in from the left.
    expect(travel()).toBe(-1);

    selectFixtureText("selection-source", "center", true);
    await expect.poll(() => barAttribute("data-direction")).toBe("backward");
    expect(travel()).toBe(1);

    // Both directions settle at the same resting transform.
    await expect.poll(() => barAttribute("data-visible")).toBe("true");
    await expect
      .poll(
        () => getComputedStyle(query('[data-slot="selection-action-bar"]')!).transform
      )
      .toBe("matrix(1, 0, 0, 1, 0, 0)");
  });

  it("long dropdown preserves wheel progress when edge hover falls back to scrolling", async () => {
    await page.viewport(900, 500);
    await mountFixture();
    const fixture = query('[aria-label="Long dropdown scroll fallback fixture"]')!;
    await userEvent.click(
      fixture.querySelector<HTMLElement>('[data-slot="dropdown-trigger"]')!
    );

    await expect.poll(() => query('[data-slot="dropdown-popover"]')).not.toBeNull();
    const popover = query('[data-slot="dropdown-popover"]')!;
    const viewport = popover.querySelector<HTMLElement>(
      '[data-slot="scroll-area-viewport"]'
    )!;
    const scrollDownFade = popover.querySelector('[data-slot="dropdown-scroll-down"]')!;
    expect(getComputedStyle(scrollDownFade).pointerEvents).toBe("none");
    // The chevron covers the clipped row; that row's text does not show through it.
    expect(getComputedStyle(scrollDownFade).backgroundColor).toBe(
      getComputedStyle(popover).backgroundColor
    );
    await expect
      .poll(() => ({
        clientHeight: viewport.clientHeight,
        scrollHeight: viewport.scrollHeight,
      }))
      .toMatchObject({ clientHeight: 177, scrollHeight: 728 });

    await finishMotion();
    await userEvent.hover(viewport);
    await commands.mouseWheel(0, 200);
    await expect.poll(() => viewport.scrollTop).toBe(200);
    const beforeHover = dropdownScrollSnapshot(viewport);
    expect(beforeHover.firstVisibleOption).toBe("Option 6");

    const box = rectOf(popover);
    await userEvent.hover(popover, {
      position: { x: box.width / 2, y: box.height - 8 },
    });
    await expect.poll(() => popover.getAttribute("data-content-expanded")).toBe("true");
    expect(popover.getAttribute("data-scroll-fallback")).toBe("true");
    expect(popover.hasAttribute("data-content-fully-expanded")).toBe(false);
    await expect.poll(() => viewport.clientHeight).toBeGreaterThan(177);
    await expect.poll(() => dropdownScrollSnapshot(viewport)).toEqual(beforeHover);
  });

  it("long virtualized dropdown opens on its checked option and mounts only rows in view", async () => {
    await mountFixture();
    const fixture = query('[aria-label="Virtualized dropdown fixture"]')!;
    const trigger = fixture.querySelector<HTMLElement>(
      '[data-slot="dropdown-trigger"]'
    )!;
    const triggerTop = rectOf(trigger).top;
    await userEvent.click(trigger);

    const checked = page.getByRole("option", { name: "Family 280", exact: true });
    await expect.element(checked).toHaveFocus();
    // The list stops at its size's height (20rem for `sm`) and scrolls to the
    // checked option, which opens over the trigger.
    await expect.poll(() => rectOf(checked.element()).top).toBeCloseTo(triggerTop, 0);
    const popover = query('[data-slot="dropdown-popover"]')!;
    const rootFontSize = Number.parseFloat(
      getComputedStyle(document.documentElement).fontSize
    );
    expect(rectOf(popover).height).toBeLessThanOrEqual(20 * rootFontSize);
    expect(popover.querySelectorAll('[role="option"]').length).toBeLessThan(60);
    expect(optionFont(checked.element())).toBe("serif");

    // Rows mount as they scroll into view, with their own face.
    const viewport = popover.querySelector<HTMLElement>(
      '[data-slot="scroll-area-viewport"]'
    )!;
    viewport.scrollTop = 0;
    const first = page.getByRole("option", { name: "Family 1", exact: true });
    await expect.poll(() => inViewport(first.element(), viewport)).toBe(true);
    expect(optionFont(first.element())).toBe("monospace");

    // Keyboard focus travels to rows that were never mounted.
    (checked.element() as HTMLElement).focus();
    await userEvent.keyboard("{End}");
    const last = page.getByRole("option", { name: "Family 300", exact: true });
    await expect.element(last).toHaveFocus();
    expect(inViewport(last.element(), viewport)).toBe(true);
    await userEvent.keyboard("{Enter}");
    await expect.poll(() => trigger.textContent).toBe("Family 300");
  });

  it("a click opens a menu over its button and leaves it open, and a drag chooses", async () => {
    await mountFixture();
    // The only menu the fixture opens; React Aria names it after its button.
    const menu = page.getByRole("menu");

    const sonnet = page.getByRole("button", { name: "Sonnet 5.5" });
    await userEvent.hover(sonnet);
    await commands.mouseDown();
    await expect.element(menu).toBeVisible();
    // The menu enters scaled and moved; read where its rows land.
    await finishMotion();
    // The checked row opens under the pointer that pressed the button.
    const pressed = center(sonnet.element());
    expect(
      document.elementFromPoint(pressed.x, pressed.y)?.closest('[role="menuitemradio"]')
    ).toBe(page.getByRole("menuitemradio", { name: "Sonnet 5.5" }).element());
    await commands.mouseUp();
    await finishMotion();
    await expect.element(menu).toBeVisible();

    await userEvent.click(page.getByRole("menuitemradio", { name: "Haiku 5.5" }));
    await expect.element(menu).not.toBeInTheDocument();
    const haiku = page.getByRole("button", { name: "Haiku 5.5" });
    await expect.element(haiku).toBeVisible();

    // Pressed on the button and released on another row, the press chooses it.
    await userEvent.hover(haiku);
    await commands.mouseDown();
    await expect.element(menu).toBeVisible();
    await finishMotion();
    const opus = center(
      page.getByRole("menuitemradio", { name: "Opus 5.5" }).element()
    );
    await commands.mouseMove(opus.x, opus.y, 4);
    await commands.mouseUp();
    await expect.element(menu).not.toBeInTheDocument();
    await expect.element(page.getByRole("button", { name: "Opus 5.5" })).toBeVisible();
  });

  it("a selection-aligned menu opens its checked row's text over its button's text", async () => {
    await mountFixture();
    const trigger = page.getByRole("button", { name: "Sonnet 5.5" });
    await userEvent.click(trigger);
    const checked = page.getByRole("menuitemradio", { name: "Sonnet 5.5" });
    await expect.element(checked).toBeVisible();
    await finishMotion();
    const label = checked.element().querySelector('[data-slot="menu-item-label"]')!;
    // The check and its gutter hang left of the button: the menu moves, not the text.
    expect(Math.abs(textLeft(label) - textLeft(trigger.element()))).toBeLessThan(0.5);
  });

  it("a click opens a menu too tall for the room around its button beside it and leaves it open", async () => {
    await mountFixture();
    const trigger = page.getByRole("button", { name: "Open long list" });
    await userEvent.hover(trigger);
    await commands.mouseDown();
    const menu = page.getByRole("menu");
    await expect.element(menu).toBeVisible();
    await finishMotion();
    // The list scrolls within the room above its button instead of running
    // over it, so the release lands on no row.
    const pressed = center(trigger.element());
    expect(
      document.elementFromPoint(pressed.x, pressed.y)?.closest('[role="menuitem"]')
    ).toBeNull();
    const popover = query('[data-slot="menu-popover"]')!;
    expect(rectOf(popover).top).toBeGreaterThanOrEqual(0);
    expect(rectOf(popover).bottom).toBeLessThanOrEqual(rectOf(trigger.element()).top);
    await commands.mouseUp();
    await finishMotion();
    await expect.element(menu).toBeVisible();
  });

  it("connected submenus preserve one active path and close after group exit", async () => {
    await mountFixture();
    const activeBackground = /(?:^|\s)bg-quaternary(?:\s|$)/;
    const trigger = page.getByRole("button", { name: "Open connected filters" });
    const status = page.getByRole("menuitem", { name: "Status" });
    const worker = page.getByRole("menuitem", { name: "Worker" });
    const statusMenu = page.getByRole("dialog", { name: "Status" });
    const workerMenu = page.getByRole("dialog", { name: "Worker" });

    await userEvent.click(trigger);
    // Hover a settled menu: a pointer resting on an arriving row would ride it.
    await finishMotion();
    await userEvent.hover(status);
    await expect.element(statusMenu).toBeVisible();
    expect(itemClasses(status)).toMatch(activeBackground);

    await userEvent.hover(page.getByRole("menuitem", { name: "Backlog" }));
    await expect.element(status).toHaveAttribute("aria-expanded", "true");
    expect(itemClasses(status)).toMatch(activeBackground);
    // The submenu docks flush against its trigger row.
    expect(
      Math.abs(rectOf(statusMenu.element()).right - rectOf(status.element()).left)
    ).toBeLessThanOrEqual(1);

    await userEvent.hover(worker);
    await expect.element(statusMenu).not.toBeInTheDocument();
    await expect.element(workerMenu).toBeVisible();
    await expect.element(status).toHaveAttribute("aria-expanded", "false");
    await expect.element(worker).toHaveAttribute("aria-expanded", "true");
    expect(itemClasses(status)).not.toMatch(activeBackground);
    expect(itemClasses(worker)).toMatch(activeBackground);

    const codex = page.getByRole("menuitem", { name: "Codex" });
    await userEvent.hover(codex);
    await expect.element(codex).toHaveFocus();

    await userEvent.hover(query("main")!, { position: { x: 10, y: 10 } });
    await expect.element(workerMenu).not.toBeInTheDocument();
    await expect.element(worker).toHaveAttribute("aria-expanded", "false");
    expect(itemClasses(worker)).not.toMatch(activeBackground);
    await expect
      .element(page.getByRole("menu", { name: "Open connected filters" }))
      .toBeVisible();
    await expect.element(worker).toHaveFocus();

    await userEvent.keyboard("{ArrowDown}");
    await expect
      .element(page.getByRole("menuitem", { name: "Platform" }))
      .toHaveFocus();
    await userEvent.keyboard("{Escape}");
    await expect
      .element(page.getByRole("menu", { name: "Open connected filters" }))
      .not.toBeInTheDocument();
    await expect.element(trigger).toHaveFocus();
  });

  it("safe triangle preserves diagonal sweeps across siblings and gaps, switches instantly vertically, and allows direct clicks", async () => {
    await mountFixture();

    // 1. Right-opening menu with 4px gap: diagonal sweep Share -> Move to -> gap -> Embed
    await userEvent.click(page.getByRole("button", { name: "Open safe-area actions" }));
    await finishMotion();
    const share = page.getByRole("menuitem", { name: "Share" });
    const moveTo = page.getByRole("menuitem", { name: "Move to" });
    const duplicate = page.getByRole("menuitem", { name: "Duplicate" });
    const shareMenu = page.getByRole("dialog", { name: "Share" });
    const moveToMenu = page.getByRole("dialog", { name: "Move to" });

    const shareRect = rectOf(share.element());
    const startPt = {
      x: shareRect.left + shareRect.width * 0.4,
      y: shareRect.top + shareRect.height * 0.65,
    };
    await commands.mouseMove(startPt.x, startPt.y, 1);
    await expect.element(shareMenu).toBeVisible();

    const embed = page.getByRole("menuitem", { name: "Embed" });
    const embedPt = center(embed.element());
    await sweepPointer(startPt, embedPt, 12);
    await expect.element(shareMenu).toBeVisible();
    await expect.element(moveToMenu).not.toBeInTheDocument();
    await expect.element(embed).toHaveFocus();

    // 2. Smooth multi-step straight vertical move Share -> Move to (after
    // sliding horizontally right on Share) switches immediately (0ms)
    await commands.mouseMove(shareRect.left + 16, shareRect.top + 8, 1);
    await expect.element(shareMenu).toBeVisible();
    await sweepPointer(
      { x: shareRect.left + 16, y: shareRect.top + 8 },
      { x: shareRect.left + shareRect.width * 0.72, y: shareRect.top + 8 },
      6
    );
    const moveToRect = rectOf(moveTo.element());
    const verticalX = shareRect.left + shareRect.width * 0.72;
    await sweepPointer(
      { x: verticalX, y: shareRect.top + 8 },
      { x: verticalX, y: moveToRect.top + moveToRect.height / 2 },
      12
    );
    await expect.element(moveToMenu).toBeVisible();
    await expect.element(shareMenu).not.toBeInTheDocument();

    // 3. Diagonal pause inside safe triangle over Move to auto-releases after idle timeout
    await commands.mouseMove(startPt.x, startPt.y, 1);
    await expect.element(shareMenu).toBeVisible();
    const midMoveToPt = {
      x: moveToRect.left + moveToRect.width * 0.72,
      y: moveToRect.top + moveToRect.height * 0.5,
    };
    await commands.mouseMove(midMoveToPt.x, midMoveToPt.y, 1);
    await expect.element(shareMenu).toBeVisible();
    await expect.element(moveToMenu).not.toBeInTheDocument();
    const idleSteps = Math.ceil(motionDuration.submenuSafeAreaIdle / 32) + 2;
    for (let i = 0; i < idleSteps; i += 1) {
      await nextFrames();
    }
    await expect.element(moveToMenu).toBeVisible();

    // 4. Clicking Duplicate while inside Share's safe triangle executes on first click
    await commands.mouseMove(startPt.x, startPt.y, 1);
    await expect.element(shareMenu).toBeVisible();
    const dupRect = rectOf(duplicate.element());
    const dupSafePt = {
      x: dupRect.left + dupRect.width * 0.85,
      y: dupRect.top + dupRect.height * 0.5,
    };
    await sweepPointer(startPt, dupSafePt, 4);
    await expect.element(shareMenu).toBeVisible();
    await commands.mouseDown("left");
    await commands.mouseUp("left");
    await expect
      .element(page.getByTestId("last-task-action"))
      .toHaveTextContent("Last task action: duplicate");
  });

  it("safe triangle works for left-opening connected filters and SharedSubmenu", async () => {
    await mountFixture();

    // Left-opening flush connected filters: diagonal sweep Status -> Worker -> Platform -> Done
    await userEvent.click(page.getByRole("button", { name: "Open connected filters" }));
    await finishMotion();
    const status = page.getByRole("menuitem", { name: "Status" });
    const statusMenu = page.getByRole("dialog", { name: "Status" });
    const workerMenu = page.getByRole("dialog", { name: "Worker" });
    const statusRect = rectOf(status.element());
    const statusStart = {
      x: statusRect.left + statusRect.width * 0.65,
      y: statusRect.top + statusRect.height * 0.55,
    };
    await commands.mouseMove(statusStart.x, statusStart.y, 1);
    await expect.element(statusMenu).toBeVisible();

    const done = page.getByRole("menuitem", { name: "Done" });
    await sweepPointer(statusStart, center(done.element()), 14);
    await expect.element(statusMenu).toBeVisible();
    await expect.element(workerMenu).not.toBeInTheDocument();
    await expect.element(done).toHaveFocus();
    await userEvent.keyboard("{Escape}");

    // SharedSubmenu: diagonal sweep GPT -> Claude -> Max effort
    await userEvent.click(page.getByRole("button", { name: "Open shared submenu" }));
    await finishMotion();
    const gpt = page.getByRole("menuitem", { name: "GPT" });
    const gptMenu = page.getByRole("dialog", { name: "GPT" });
    const claudeMenu = page.getByRole("dialog", { name: "Claude" });
    const gptRect = rectOf(gpt.element());
    const gptStart = {
      x: gptRect.left + gptRect.width * 0.4,
      y: gptRect.top + gptRect.height * 0.65,
    };
    await commands.mouseMove(gptStart.x, gptStart.y, 1);
    await expect.element(gptMenu).toBeVisible();

    const maxEffort = page.getByRole("menuitem", { name: "Max effort" });
    await sweepPointer(gptStart, center(maxEffort.element()), 12);
    await expect.element(gptMenu).toBeVisible();
    await expect.element(claudeMenu).not.toBeInTheDocument();
    await expect.element(maxEffort).toHaveFocus();
  });

  it("task list pointer context menu exits in place without locking the app", async () => {
    await mountFixture();
    const row = page.getByLabelText("Keyboard task row");
    const menu = page.getByRole("menu", { name: "Keyboard task actions" });

    document.documentElement.style.setProperty("--motion-duration-menu-exit", "1000ms");
    await userEvent.click(row, { button: "right" });
    await expect.element(menu).toBeVisible();
    const popover = menu.element().closest<HTMLElement>('[data-slot="menu-popover"]')!;
    expect(popover.getAttribute("data-animation")).toBe("anchor");
    await expect
      .poll(appState)
      .toEqual({ appIsInert: false, documentOverflow: "visible" });
    await finishMotion();
    const open = rectOf(popover);

    await userEvent.click(page.getByRole("menuitem", { name: "Rename keyboard task" }));
    await expect.poll(() => exitingPopovers().length).toBe(1);
    const leaving = rectOf(exitingPopovers()[0]!);
    expect(Math.abs(leaving.x - open.x)).toBeLessThan(1);
    expect(Math.abs(leaving.y - open.y)).toBeLessThan(1);
    await finishMotion();
    await expect.poll(() => exitingPopovers().length).toBe(0);
    await expect
      .element(page.getByTestId("last-task-action"))
      .toHaveTextContent("Last task action: rename-task");

    document.documentElement.style.removeProperty("--motion-duration-menu-exit");
    await userEvent.click(row, { button: "right" });
    await expect.element(menu).toBeVisible();
    await userEvent.keyboard("{Escape}");
    await expect.element(menu).not.toBeInTheDocument();
    await expect
      .poll(appState)
      .toEqual({ appIsInert: false, documentOverflow: "visible" });
  });

  it("a context menu opened again during its exit takes focus and closes on Escape", async () => {
    await mountFixture();
    const row = page.getByLabelText("Keyboard task row");
    const rename = page.getByRole("menuitem", { name: "Rename keyboard task" });

    // Hold the exit open so the second right click lands inside it.
    document.documentElement.style.setProperty("--motion-duration-menu-exit", "1000ms");
    await userEvent.click(row, { button: "right" });
    await expect.element(rename).toHaveFocus();
    await userEvent.keyboard("{Escape}");
    await expect.poll(() => exitingPopovers().length).toBe(1);

    await userEvent.click(row, { button: "right" });
    await expect.poll(() => exitingPopovers().length).toBe(0);
    await expect
      .element(page.getByRole("menu", { name: "Keyboard task actions" }))
      .toBeVisible();
    await expect.element(rename).toHaveFocus();
    await userEvent.keyboard("{Escape}");
    await finishMotion();
    await expect
      .element(page.getByRole("menu", { name: "Keyboard task actions" }))
      .not.toBeInTheDocument();
  });

  it("opted-out transform feedback is not compounded by the global press scale", async () => {
    await mountFixture();
    const pressed = await holdButton("Existing transform feedback");
    expect(pressed.scale).toBe("none");
    expect(pressed.transform).toBe("matrix(0.94, 0, 0, 0.94, 0, 0)");
    expect(pressed.width).toBeCloseTo(94, 1);
  });

  it("buttons without custom feedback retain the shared press scale", async () => {
    await mountFixture();
    const pressed = await holdButton("Global press feedback");
    expect(pressed.scale).toBe("0.98");
    expect(pressed.transform).toBe("none");
    expect(pressed.width).toBeCloseTo(98, 1);
  });

  it("reduced motion disables later transitions and custom action scaling", async () => {
    await commands.emulateMedia({ reducedMotion: "reduce" });
    try {
      await mountFixture();
      const transform = page
        .getByRole("button", { name: "Existing transform feedback" })
        .element();
      expect({
        duration: getComputedStyle(transform).transitionDuration,
        property: getComputedStyle(transform).transitionProperty,
      }).toEqual({ duration: "0s", property: "none" });

      const pressed = await holdButton("Custom action feedback");
      expect(pressed.scale).toBe("none");
      expect(pressed.transform).toBe("none");
      expect(pressed.transitionDuration).toBe("0s");
      expect(pressed.transitionProperty).toBe("none");
      expect(pressed.width).toBeCloseTo(100, 1);
    } finally {
      await commands.emulateMedia({ reducedMotion: "no-preference" });
    }
  });
});
