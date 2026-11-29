import "@comma/ui/styles.css";
import "@comma/app/styles.css";

import { initializeCommaI18n } from "@comma/i18n";
import { render } from "@comma/test-utils/render";
import {
  startTransition,
  useLayoutEffect,
  useRef,
  useState,
  type ReactNode,
} from "react";
import { afterEach, beforeEach, expect, it } from "vitest";
import { page, userEvent } from "vitest/browser";
import { ShellIconButton } from "../../../ShellIconButton";
import { TaskPanelBody, TaskPanelToggle, useTaskPanelFold } from "../TaskPanelFold";
import { setTaskPanelCollapsed } from "../taskPanelCollapse";
import type { TaskDetailsPopoverProps } from "../TaskDetailsPopover";

beforeEach(() => {
  initializeCommaI18n(["en"]);
  localStorage.clear();
  setTaskPanelCollapsed(false);
  // Long enough that a transition the body starts is still running when the
  // test reads it, however slowly the runner's frames come.
  document.documentElement.style.setProperty("--motion-duration-panel-enter", "10s");
  document.documentElement.style.setProperty("--motion-duration-panel-exit", "10s");
});

afterEach(() => {
  document.documentElement.style.removeProperty("--motion-duration-panel-enter");
  document.documentElement.style.removeProperty("--motion-duration-panel-exit");
  localStorage.clear();
  setTaskPanelCollapsed(false);
  document.body.replaceChildren();
});

const noop = () => {};

const panel = {
  conversation: {
    group_id: "grp_fold",
    id: "cnv_task",
    kind: "agent_task",
    labels: [],
    status: "running",
    title: "Folded task",
  },
  groupId: "grp_fold",
} as unknown as TaskDetailsPopoverProps;

/** A Task host as wide as `width`: below 1440px the overlay panel folds into the popover. */
function TaskHost({
  actions,
  floatingTrigger = true,
  headerToggle = false,
  width,
}: {
  actions?: ReactNode;
  floatingTrigger?: boolean;
  headerToggle?: boolean;
  width: number;
}) {
  const hostRef = useRef<HTMLDivElement>(null);
  const fold = useTaskPanelFold(hostRef, true, { overlay: true });
  return (
    <div
      ref={hostRef}
      style={{ display: "flex", flexDirection: "column", height: 400, width }}
    >
      {headerToggle ? (
        <div data-testid="header">
          <TaskPanelToggle fold={fold} panel={panel} panelId="task-panel-test" />
        </div>
      ) : null}
      <TaskPanelBody
        floatingActions={actions}
        floatingTrigger={floatingTrigger}
        fold={fold}
        panel={panel}
        panelId="task-panel-test"
      >
        <div data-testid="thread" />
      </TaskPanelBody>
    </div>
  );
}

/**
 * Resolves when the details panel's content starts its reveal or fade, the
 * motion a fold or collapse keeps, or when the fold cancels the reveal still
 * running. The event comes in the frame's animation step, outside the resize
 * delivery the fold lands in, so the test may resize or unmount the host from
 * there.
 */
const nextReveal = (body: HTMLElement) =>
  new Promise<void>((resolve) => {
    const inner = body.querySelector<HTMLElement>(".comma-task-panel-inner")!;
    const onMotion = (event: TransitionEvent) => {
      if (event.target !== inner || event.propertyName !== "opacity") return;
      inner.removeEventListener("transitionrun", onMotion);
      inner.removeEventListener("transitioncancel", onMotion);
      resolve();
    };
    inner.addEventListener("transitionrun", onMotion);
    inner.addEventListener("transitioncancel", onMotion);
  });

const trackTransitions = (body: HTMLElement) =>
  body
    .getAnimations()
    .filter(
      (animation): animation is CSSTransition =>
        animation instanceof CSSTransition &&
        animation.transitionProperty === "grid-template-columns"
    );

it("mounts a narrow Task folded, with the thread at full width from the first frame", () => {
  const view = render(<TaskHost width={600} />);
  const body = view.getByTestId("task-conversation-body");
  const thread = view.container.querySelector<HTMLElement>(".comma-chat-main")!;

  expect(body.dataset.panelOpen).toBe("false");
  expect(trackTransitions(body)).toHaveLength(0);
  expect(thread.getBoundingClientRect().width).toBe(600);
});

it("keeps a rail's own actions in the corner group, before the folded details trigger", async () => {
  const actions = <button type="button">Open task</button>;
  const view = render(<TaskHost actions={actions} width={600} />);
  const corner = view.container.querySelector<HTMLElement>(".comma-task-panel-float")!;
  const buttons = () =>
    Array.from(
      corner.querySelectorAll("button"),
      (button) => button.textContent || button.getAttribute("aria-label")
    );

  expect(buttons()[0]).toBe("Open task");
  expect(buttons()).toHaveLength(2);

  // With the details panel open on the trailing edge, the folded trigger leaves; the action stays.
  const body = view.getByTestId("task-conversation-body");
  const opened = nextReveal(body);
  view.rerender(<TaskHost actions={actions} width={1500} />);
  await opened;
  expect(body.dataset.panelOpen).toBe("true");
  expect(
    view.container.querySelector(".comma-task-panel-float button")?.textContent
  ).toBe("Open task");
  expect(
    view.container.querySelectorAll(".comma-task-panel-float button")
  ).toHaveLength(1);
});

it("keeps the thread at full width as the overlay panel docks at the trailing edge and folds", async () => {
  const view = render(<TaskHost width={600} />);
  const body = view.getByTestId("task-conversation-body");
  const thread = view.container.querySelector<HTMLElement>(".comma-chat-main")!;
  const details = view.getByTestId("task-details-panel");
  expect(body.dataset.panelOpen).toBe("false");

  const opened = nextReveal(body);
  view.rerender(<TaskHost width={1500} />);
  await opened;
  expect(body.dataset.panelOpen).toBe("true");
  expect(trackTransitions(body)).toHaveLength(0);
  // Out of layout flow: opening the trailing panel does not shrink the main thread.
  expect(thread.getBoundingClientRect().width).toBe(1500);
  expect(Math.round(details.getBoundingClientRect().right)).toBe(
    Math.round(body.getBoundingClientRect().right)
  );

  // Narrowing below --container-4xl folds it back without moving the thread.
  const folded = nextReveal(body);
  view.rerender(<TaskHost width={600} />);
  await folded;
  expect(body.dataset.panelOpen).toBe("false");
  expect(trackTransitions(body)).toHaveLength(0);
  expect(thread.getBoundingClientRect().width).toBe(600);
});

it("toggles the trailing overlay panel from the header button with active/inactive state and zero thread shift", async () => {
  const view = render(<TaskHost floatingTrigger={false} headerToggle width={1500} />);
  const body = view.getByTestId("task-conversation-body");
  const thread = view.container.querySelector<HTMLElement>(".comma-chat-main")!;
  const toggle = view.getByTestId("task-panel-toggle");

  expect(body.dataset.panelOpen).toBe("true");
  expect(toggle).toHaveAttribute("aria-expanded", "true");
  expect(toggle).toHaveAttribute("aria-label", "Hide task details");
  expect(thread.getBoundingClientRect().width).toBe(1500);
  const activeBg = getComputedStyle(toggle).backgroundColor;
  const activeColor = getComputedStyle(toggle).color;

  // Clicking collapses the overlay panel and switches the toggle to its inactive style.
  toggle.click();
  await new Promise((resolve) => queueMicrotask(() => resolve(undefined)));
  expect(body.dataset.panelOpen).toBe("false");
  expect(toggle).toHaveAttribute("aria-expanded", "false");
  expect(toggle).toHaveAttribute("aria-label", "Show task details");
  expect(thread.getBoundingClientRect().width).toBe(1500);
  expect(getComputedStyle(toggle).backgroundColor).not.toBe(activeBg);
  expect(getComputedStyle(toggle).color).not.toBe(activeColor);

  // Clicking again expands it back to active.
  toggle.click();
  await new Promise((resolve) => queueMicrotask(() => resolve(undefined)));
  expect(body.dataset.panelOpen).toBe("true");
  expect(toggle).toHaveAttribute("aria-expanded", "true");
  expect(toggle).toHaveAttribute("aria-label", "Hide task details");
  expect(thread.getBoundingClientRect().width).toBe(1500);
});

const nextMicrotask = () =>
  new Promise<void>((resolve) => queueMicrotask(() => resolve()));

const waitForAttr = (element: HTMLElement, attr: string, expected: string) =>
  new Promise<void>((resolve) => {
    if (element.getAttribute(attr) === expected) {
      resolve();
      return;
    }
    const observer = new MutationObserver(() => {
      if (element.getAttribute(attr) !== expected) return;
      observer.disconnect();
      resolve();
    });
    observer.observe(element, { attributes: true, attributeFilter: [attr] });
  });

const waitForWidth = (element: HTMLElement, expectedWidth: number) =>
  new Promise<void>((resolve) => {
    const observer = new ResizeObserver((entries) => {
      const width = entries[0]?.contentRect.width;
      if (width !== undefined && Math.round(width) === expectedWidth) {
        observer.disconnect();
        queueMicrotask(resolve);
      }
    });
    observer.observe(element);
  });

const nextSelectorPresent = (selector: string) =>
  new Promise<Element>((resolve) => {
    const existing = document.querySelector(selector);
    if (existing) {
      resolve(existing);
      return;
    }
    const observer = new MutationObserver(() => {
      const found = document.querySelector(selector);
      if (!found) return;
      observer.disconnect();
      resolve(found);
    });
    observer.observe(document.body, { childList: true, subtree: true });
  });

it("preserves collapse preference and unmounts the narrow popover cleanly across responsive resizes", async () => {
  const view = render(<TaskHost floatingTrigger={false} headerToggle width={1500} />);
  const body = view.getByTestId("task-conversation-body");
  const details = view.getByTestId("task-details-panel");
  expect(body.dataset.panelOpen).toBe("true");
  expect(details.hasAttribute("inert")).toBe(false);

  // Shrink below --container-4xl: panel auto-folds and switches toggle to the popover.
  const folded = waitForAttr(body, "data-panel-open", "false");
  view.rerender(<TaskHost floatingTrigger={false} headerToggle width={900} />);
  await folded;
  expect(body.dataset.panelOpen).toBe("false");
  expect(details.hasAttribute("inert")).toBe(true);
  const narrowToggle = view.getByTestId("task-panel-toggle");
  expect(narrowToggle).toHaveAttribute("aria-expanded", "false");

  // Open the narrow popover, then widen back past --container-4xl: popover unmounts and overlay reopens.
  const popoverOpened = nextSelectorPresent('[data-testid="task-panel-popover"]');
  narrowToggle.click();
  await popoverOpened;
  expect(narrowToggle).toHaveAttribute("aria-expanded", "true");

  const reopened = waitForAttr(body, "data-panel-open", "true");
  view.rerender(<TaskHost floatingTrigger={false} headerToggle width={1500} />);
  await reopened;
  expect(body.dataset.panelOpen).toBe("true");
  expect(document.querySelector('[data-testid="task-panel-popover"]')).toBeNull();

  // Manually collapse when wide, shrink to narrow, then widen again: stays collapsed.
  view.getByTestId("task-panel-toggle").click();
  await nextMicrotask();
  expect(body.dataset.panelOpen).toBe("false");

  const shrunk = waitForWidth(body, 360);
  view.rerender(<TaskHost floatingTrigger={false} headerToggle width={360} />);
  await shrunk;
  expect(body.dataset.panelOpen).toBe("false");
  // Narrow host never overflows horizontally.
  expect(body.scrollWidth).toBeLessThanOrEqual(360);

  const widened = waitForWidth(body, 1500);
  view.rerender(<TaskHost floatingTrigger={false} headerToggle width={1500} />);
  await widened;
  expect(view.getByTestId("task-panel-toggle")).toHaveAttribute(
    "aria-expanded",
    "false"
  );
  expect(body.dataset.panelOpen).toBe("false");
});

it("lands the measured fold in the commit of a transition mount, before its passive effects run", async () => {
  const actEnvironment = globalThis as {
    IS_REACT_ACT_ENVIRONMENT?: boolean | undefined;
  };
  const previousActEnvironment = actEnvironment.IS_REACT_ACT_ENVIRONMENT;
  actEnvironment.IS_REACT_ACT_ENVIRONMENT = false;
  let committed: (value: string | undefined) => void = noop;
  const atCommitEnd = new Promise<string | undefined>((resolve) => {
    committed = resolve;
  });
  function Probe({ children }: { children: ReactNode }) {
    const ref = useRef<HTMLDivElement>(null);
    useLayoutEffect(() => {
      queueMicrotask(() =>
        committed(
          ref.current?.querySelector<HTMLElement>(
            "[data-testid='task-conversation-body']"
          )?.dataset.panelOpen
        )
      );
    }, []);
    return <div ref={ref}>{children}</div>;
  }
  let show: () => void = noop;
  function Later() {
    const [shown, setShown] = useState(false);
    show = () => startTransition(() => setShown(true));
    return shown ? (
      <Probe>
        <TaskHost width={600} />
      </Probe>
    ) : null;
  }

  try {
    render(<Later />);
    show();
    expect(await atCommitEnd).toBe("false");
  } finally {
    actEnvironment.IS_REACT_ACT_ENVIRONMENT = previousActEnvironment;
  }
});

it("keeps the floating group's corners concentric with its buttons and their focus ring inset", async () => {
  const view = render(
    <TaskHost
      actions={
        <ShellIconButton
          icon="expand"
          label="Open task"
          onClick={noop}
          testId="chat-open-page"
        />
      }
      width={600}
    />
  );

  const buttons = Array.from(
    view.container.querySelectorAll<HTMLButtonElement>(".comma-task-panel-float button")
  );
  expect(buttons).toHaveLength(2);
  const corner = getComputedStyle(
    view.container.querySelector(".comma-task-panel-float")!
  );
  const inset = parseFloat(corner.paddingTop) + parseFloat(corner.borderTopWidth);
  for (const button of buttons) {
    const radius = parseFloat(getComputedStyle(button).borderTopLeftRadius);
    expect(radius).toBeLessThan(button.getBoundingClientRect().height / 2);
    expect(parseFloat(corner.borderTopLeftRadius)).toBeCloseTo(radius + inset, 1);
  }

  await userEvent.tab();
  const openPageButton = page
    .getByTestId("chat-open-page")
    .element() as HTMLButtonElement;
  expect(openPageButton.matches(":focus-visible")).toBe(true);
  const focusStyle = getComputedStyle(openPageButton);
  expect(focusStyle.boxShadow).toContain("inset");
});

it("lifts the corner capsule with the extra-small shadow", () => {
  const view = render(<TaskHost width={600} />);
  const corner = view.container.querySelector<HTMLElement>(".comma-task-panel-float")!;
  const reference = document.createElement("div");
  reference.style.boxShadow = "var(--shadow-xs)";
  document.body.append(reference);

  expect(getComputedStyle(corner).boxShadow).toBe(
    getComputedStyle(reference).boxShadow
  );
});
