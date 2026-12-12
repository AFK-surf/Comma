import "../../styles.css";
import { cleanup, fireEvent, render } from "@testing-library/react";
import { afterEach, expect, it, vi } from "vitest";
import { page } from "vitest/browser";
import { PointToAskOverlay, PointToAskPanel } from "../PointToAskSurface";

afterEach(cleanup);

it("anchors a short protection label below the target on a secondary display", async () => {
  await page.viewport(800, 480);
  const { getByRole } = render(
    <PointToAskOverlay
      originX={-1440}
      originY={-120}
      bounds={{ x: -952, y: -106, w: 280, h: 42 }}
      protectedTarget
      appName="Notes"
      summary=""
      onHover={vi.fn()}
      onSelect={vi.fn()}
      onCancel={vi.fn()}
    />
  );
  const label = getByRole("button").lastElementChild!.getBoundingClientRect();
  expect(label.left).toBe(488);
  expect(label.top).toBeGreaterThan(56);
  expect(label.right).toBeLessThanOrEqual(792);
});

const panel = (status: string, onSubmit = vi.fn()) => (
  <PointToAskPanel
    appName="Notes"
    summary="Budget"
    messages={
      status === "ready" ? [] : [{ id: "q", role: "user", text: "Who approves?" }]
    }
    status={status}
    draftText={status === "streaming" ? "Finance." : ""}
    onSubmit={onSubmit}
    onRetry={vi.fn()}
    onOpenMain={vi.fn()}
    onClose={vi.fn()}
  />
);

it("prevents editing during a pending reply and enables follow-up after it arrives", () => {
  const { getByRole, getAllByRole, rerender } = render(panel("ready"));
  expect(document.activeElement).toBe(getByRole("textbox"));
  for (const status of ["sending", "streaming", "mixed_pending"]) {
    rerender(panel(status));
    expect(getByRole("textbox").matches(":disabled")).toBe(true);
    expect(document.activeElement).not.toBe(getByRole("textbox"));
  }
  rerender(panel("answered"));
  expect(getByRole("textbox").matches(":disabled")).toBe(false);
  rerender(<div style={{ width: 300 }}>{panel("mixed_done")}</div>);
  const open = getAllByRole("button")[1]!;
  expect(open.getBoundingClientRect().top).toBe(
    open.previousElementSibling!.getBoundingClientRect().top
  );
});

it("keeps short replies free of overflow throughout the loading rotation", () => {
  const { container, rerender } = render(panel("sending"));
  for (const status of ["sending", "streaming", "mixed_pending"]) {
    rerender(panel(status));
    // Freeze the spinner at its largest vertical extent even with reduced motion.
    const spinner = container.querySelector<SVGSVGElement>("output svg")!;
    spinner.style.animation = "none";
    spinner.style.transform = "rotate(45deg)";
    const viewport = container.querySelector('[data-slot="scroll-area-viewport"]')!;
    expect(viewport.scrollHeight - viewport.clientHeight, status).toBeLessThanOrEqual(
      1
    );
  }
});

it("opens only the focused composer, wraps long questions and respects composition", () => {
  const submit = vi.fn();
  const { container, getByRole } = render(panel("ready", submit));
  const field = getByRole("textbox");
  const send = getByRole("button");
  const shell = container.firstElementChild!;
  const size = shell.getBoundingClientRect();
  expect(size.width).toBe(420);
  expect(size.height).toBeGreaterThanOrEqual(46);
  expect(size.height).toBeLessThanOrEqual(52);
  expect(parseFloat(getComputedStyle(shell).borderRadius)).toBeGreaterThanOrEqual(
    size.height / 2
  );
  expect(document.activeElement).toBe(field);
  expect(send.matches(":disabled")).toBe(true);
  const text = "Can you help me understand this budget? ".repeat(4);
  fireEvent.change(field, { target: { value: text } });
  expect(shell.getBoundingClientRect().height).toBeGreaterThan(size.height);
  expect(field.scrollWidth).toBeLessThanOrEqual(field.clientWidth);
  expect(send.matches(":disabled")).toBe(false);
  fireEvent.keyDown(field, { key: "Enter", isComposing: true });
  fireEvent.keyDown(field, { key: "Enter", shiftKey: true });
  expect(submit).not.toHaveBeenCalled();
  fireEvent.keyDown(field, { key: "Enter" });
  expect(submit).toHaveBeenCalledExactlyOnceWith(text.trim());
});

it("leaves the target and surrounding screen clickable while locked", () => {
  const { getByRole } = render(
    <>
      <button aria-label="Budget" style={{ position: "fixed", inset: 0 }} />
      <PointToAskOverlay
        originX={0}
        originY={0}
        anchor={{ x: 0, y: 132 }}
        bounds={{ x: 90, y: 140, w: 536, h: 48 }}
        protectedTarget={false}
        appName="Notes"
        summary="Budget"
        onHover={vi.fn()}
        onSelect={vi.fn()}
        onCancel={vi.fn()}
      />
    </>
  );
  for (const y of [10, 120, 155, 320]) {
    expect(document.elementFromPoint(120, y)).toBe(
      getByRole("button", { name: "Budget" })
    );
  }
});
