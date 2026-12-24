import "../../styles.css";
import { act, cleanup, fireEvent, render } from "@testing-library/react";
import { useRef } from "react";
import { uiClock } from "../../clock";
import { afterEach, expect, it, vi } from "vitest";
import { page } from "vitest/browser";
import { commaReducedMotionAttribute } from "../../tokens";
import { PointToAskOverlay, PointToAskPanel } from "../PointToAskSurface";

afterEach(cleanup);

/** The animations a turn started. The logo and the thinking words loop on their own. */
const motion = () =>
  document
    .getAnimations()
    .filter(
      (a) =>
        !(a instanceof CSSAnimation) &&
        Number(a.effect?.getComputedTiming().endTime) < 1000
    );
const seekMotion = (at: "start" | "end") =>
  motion().forEach((a) => {
    a.pause();
    a.currentTime = at === "start" ? 0 : Number(a.effect!.getComputedTiming().endTime);
  });
const nextFrame = () => new Promise<void>((resolve) => uiClock.frame(() => resolve()));
async function finishMotion() {
  motion().forEach((a) => a.finish());
  await act(async () => {
    await nextFrame();
    await nextFrame();
  });
}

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

it("keeps short replies free of overflow with the Comma thinking bubble", () => {
  const { container, getByText, queryByText, rerender } = render(
    <PointToAskPanel
      appName="Notes"
      summary="Budget"
      messages={[{ id: "q", role: "user", text: "Who approves?" }]}
      status="sending"
      draftText=""
      activitySummary="Reading Notes"
      onSubmit={vi.fn()}
      onRetry={vi.fn()}
      onOpenMain={vi.fn()}
      onClose={vi.fn()}
    />
  );
  expect(getByText("Reading Notes")).toBeTruthy();
  const viewport = container.querySelector('[data-slot="scroll-area-viewport"]')!;
  expect(viewport.scrollHeight - viewport.clientHeight).toBeLessThanOrEqual(1);

  rerender(
    <PointToAskPanel
      appName="Notes"
      summary="Budget"
      messages={[{ id: "q", role: "user", text: "Who approves?" }]}
      status="streaming"
      draftText="Checking `7e7f1f8` and **policy**."
      activitySummary="Reading Notes"
      onSubmit={vi.fn()}
      onRetry={vi.fn()}
      onOpenMain={vi.fn()}
      onClose={vi.fn()}
    />
  );
  // Once assistant draft text arrives, the thinking bubble yields to the Markdown draft.
  expect(queryByText("Reading Notes")).toBeNull();
  expect(container.querySelector("code")?.textContent).toBe("7e7f1f8");
  expect(container.querySelector("strong")?.textContent).toBe("policy");
});

it("opens only the focused composer, wraps long questions and respects composition", async () => {
  const submit = vi.fn();
  const { container, getByRole } = render(panel("ready", submit));
  const field = getByRole("textbox");
  const send = getByRole("button");
  const shell = container.querySelector('[data-testid="ai-input-shell"]')!;
  const size = shell.getBoundingClientRect();
  expect(size.width).toBe(420);
  expect(size.height).toBeGreaterThanOrEqual(36);
  expect(size.height).toBeLessThanOrEqual(52);
  expect(parseFloat(getComputedStyle(shell).borderRadius)).toBeGreaterThanOrEqual(
    size.height / 2
  );
  expect(document.activeElement).toBe(field);
  expect(send.matches(":disabled")).toBe(true);
  const text = "Can you help me understand this budget? ".repeat(4);
  fireEvent.change(field, { target: { value: text } });
  await new Promise<void>((resolve) =>
    uiClock.frame(() => uiClock.frame(() => resolve()))
  );
  for (const a of shell.getAnimations({ subtree: true })) a.finish();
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

it("renders user bubbles and Markdown assistant bubbles in light and dark modes without mask clipping", () => {
  try {
    for (const [dark, expectedUserBg] of [
      [false, "rgb(32, 91, 255)"],
      [true, "rgb(59, 124, 255)"],
    ] as const) {
      document.documentElement.classList.toggle("dark", dark);
      const { container, getByText, unmount } = render(
        <>
          <div
            data-testid="ai-bg-probe"
            style={{ backgroundColor: "var(--color-markdown-bg-message)" }}
          />
          <PointToAskPanel
            appName="Notes"
            summary="Budget"
            messages={[
              { id: "q", role: "user", text: "Who approves?" },
              { id: "a", role: "assistant", text: "Finance leads `Q4` (**final**)." },
            ]}
            status="streaming"
            draftText="Checking policy."
            onSubmit={vi.fn()}
            onRetry={vi.fn()}
            onOpenMain={vi.fn()}
            onClose={vi.fn()}
          />
        </>
      );
      const expectedAiBg = getComputedStyle(
        document.querySelector('[data-testid="ai-bg-probe"]')!
      ).backgroundColor;
      const userBubble = getByText("Who approves?");
      const userStyle = getComputedStyle(userBubble);
      expect(userStyle.backgroundColor).toBe(expectedUserBg);
      expect(userStyle.color).toBe("rgb(255, 255, 255)");
      expect(userStyle.borderRadius).toBe("20px");
      expect(userStyle.paddingTop).toBe("10px");
      expect(userStyle.paddingLeft).toBe("13px");

      expect(container.querySelector("code")?.textContent).toBe("Q4");
      expect(container.querySelector("strong")?.textContent).toBe("final");
      expect(container.textContent).not.toContain("`Q4`");

      const aiBubbles = [
        ...container.querySelectorAll<HTMLElement>(
          "[data-bubble-tail='left'] [data-last-slot]"
        ),
      ];
      expect(aiBubbles.length).toBeGreaterThanOrEqual(2);
      for (const aiBubble of aiBubbles) {
        const aiStyle = getComputedStyle(aiBubble);
        expect(aiStyle.backgroundColor).toBe(expectedAiBg);
        expect(aiStyle.borderRadius).toBe("20px");
        expect(aiStyle.paddingTop).toBe("10px");
        expect(aiStyle.paddingLeft).toBe("13px");
      }
      unmount();
    }
  } finally {
    document.documentElement.classList.remove("dark");
  }
});

it("deduplicates badge text when summary matches appName while keeping protected warning", () => {
  const { getAllByText, rerender } = render(
    <PointToAskOverlay
      originX={0}
      originY={0}
      bounds={{ x: 40, y: 80, w: 300, h: 200 }}
      protectedTarget={false}
      appName="Slack"
      summary="Slack"
      onHover={vi.fn()}
      onSelect={vi.fn()}
      onCancel={vi.fn()}
    />
  );
  expect(getAllByText("Slack")).toHaveLength(1);

  rerender(
    <PointToAskOverlay
      originX={0}
      originY={0}
      bounds={{ x: 40, y: 80, w: 300, h: 200 }}
      protectedTarget
      appName="Slack"
      summary="Slack"
      onHover={vi.fn()}
      onSelect={vi.fn()}
      onCancel={vi.fn()}
    />
  );
  expect(getAllByText("Slack")).toHaveLength(1);
  expect(getAllByText(/protected/i)).toHaveLength(1);
});

it("separates point clicks (< 6px) from drag regions (>= 6px) and handles right-click/blur/sliver cancel", async () => {
  await page.viewport(960, 600);
  const onHover = vi.fn();
  const onSelect = vi.fn();
  const onSelectRegion = vi.fn();
  const onCancel = vi.fn();
  const { getByRole, getByText } = render(
    <PointToAskOverlay
      originX={0}
      originY={0}
      bounds={{ x: 60, y: 80, w: 240, h: 48 }}
      protectedTarget={false}
      appName="Notes"
      summary="Canvas"
      onHover={onHover}
      onSelect={onSelect}
      onSelectRegion={onSelectRegion}
      onCancel={onCancel}
    />
  );
  const overlay = getByRole("button");

  // 1. Light click (< 6px) triggers onSelect, never onSelectRegion.
  fireEvent.mouseDown(overlay, { button: 0, screenX: 120, screenY: 100 });
  fireEvent(window, new MouseEvent("mousemove", { screenX: 123, screenY: 102 }));
  fireEvent(
    window,
    new MouseEvent("mouseup", { button: 0, screenX: 123, screenY: 102 })
  );
  expect(onSelect).toHaveBeenCalledExactlyOnceWith(123, 102);
  expect(onSelectRegion).not.toHaveBeenCalled();

  // 2. Drag >= 6px switches to dashed box + 4 corner dots + live dimensions and pauses onHover.
  onHover.mockClear();
  fireEvent.mouseDown(overlay, { button: 0, screenX: 420, screenY: 320 });
  fireEvent(window, new MouseEvent("mousemove", { screenX: 100, screenY: 140 }));
  fireEvent.mouseMove(overlay, { screenX: 100, screenY: 140 });
  expect(onHover).not.toHaveBeenCalled();
  const box = overlay.firstElementChild as HTMLElement;
  expect(getComputedStyle(box).borderStyle).toBe("dashed");
  expect(box.children).toHaveLength(4);
  expect(getByText("320 × 180")).toBeTruthy();
  fireEvent(
    window,
    new MouseEvent("mouseup", { button: 0, screenX: 100, screenY: 140 })
  );
  expect(onSelectRegion).toHaveBeenCalledExactlyOnceWith({
    x: 100,
    y: 140,
    w: 320,
    h: 180,
  });
  expect(onSelect).toHaveBeenCalledTimes(1);

  // 3. Right-click mid-drag cancels drag without onCancel, refreshes onHover, and ignores subsequent mouseup.
  onHover.mockClear();
  fireEvent.mouseDown(overlay, { button: 0, screenX: 100, screenY: 100 });
  fireEvent(window, new MouseEvent("mousemove", { screenX: 260, screenY: 220 }));
  fireEvent.contextMenu(overlay, { screenX: 260, screenY: 220 });
  expect(onCancel).not.toHaveBeenCalled();
  expect(onHover).toHaveBeenCalledExactlyOnceWith(260, 220);
  fireEvent(
    window,
    new MouseEvent("mouseup", { button: 0, screenX: 260, screenY: 220 })
  );
  expect(onSelectRegion).toHaveBeenCalledTimes(1);
  expect(onSelect).toHaveBeenCalledTimes(1);

  // 4. Right-click when idle calls onCancel.
  fireEvent.contextMenu(overlay);
  expect(onCancel).toHaveBeenCalledOnce();

  // 5. Window blur mid-drag cancels drag, restores onHover, and prevents stale mouseup firing.
  onHover.mockClear();
  fireEvent.mouseDown(overlay, { button: 0, screenX: 100, screenY: 100 });
  fireEvent(window, new MouseEvent("mousemove", { screenX: 260, screenY: 220 }));
  fireEvent(window, new Event("blur"));
  fireEvent.mouseMove(overlay, { screenX: 280, screenY: 230 });
  expect(onHover).toHaveBeenCalledExactlyOnceWith(280, 230);
  fireEvent(
    window,
    new MouseEvent("mouseup", { button: 0, screenX: 280, screenY: 230 })
  );
  expect(onSelectRegion).toHaveBeenCalledTimes(1);
  expect(onSelect).toHaveBeenCalledTimes(1);

  // 6. Tiny sliver (< 12px on either axis) cancels without firing onSelect/onSelectRegion and refreshes onHover.
  onHover.mockClear();
  fireEvent.mouseDown(overlay, { button: 0, screenX: 100, screenY: 100 });
  fireEvent(window, new MouseEvent("mousemove", { screenX: 220, screenY: 106 }));
  fireEvent(
    window,
    new MouseEvent("mouseup", { button: 0, screenX: 220, screenY: 106 })
  );
  expect(onHover).toHaveBeenCalledExactlyOnceWith(220, 106);
  expect(onSelectRegion).toHaveBeenCalledTimes(1);
  expect(onSelect).toHaveBeenCalledTimes(1);
});

it("shows protected feedback when a rejected region clears bounds while protectedTarget stays true", () => {
  const { getByText, queryByText } = render(
    <PointToAskOverlay
      originX={0}
      originY={0}
      protectedTarget
      appName=""
      summary=""
      onHover={vi.fn()}
      onSelect={vi.fn()}
      onCancel={vi.fn()}
    />
  );
  expect(getByText(/protected/i)).toBeTruthy();
  expect(queryByText(/click to select/i)).toBeNull();
});

it("prevents Enter submission during IME composition in the expanded follow-up input", () => {
  const submit = vi.fn();
  const { getByRole } = render(panel("answered", submit));
  const field = getByRole("textbox");
  fireEvent.change(field, { target: { value: "追问" } });
  const composingEnter = new KeyboardEvent("keydown", {
    key: "Enter",
    bubbles: true,
    cancelable: true,
    isComposing: true,
  });
  field.dispatchEvent(composingEnter);
  expect(composingEnter.defaultPrevented).toBe(true);
  expect(submit).not.toHaveBeenCalled();

  const plainEnter = new KeyboardEvent("keydown", {
    key: "Enter",
    bubbles: true,
    cancelable: true,
    isComposing: false,
  });
  field.dispatchEvent(plainEnter);
  expect(submit).toHaveBeenCalledExactlyOnceWith("追问");
});

it("pins the dragged region box without flashing back while selectRegion is pending", async () => {
  await page.viewport(960, 600);
  let resolveRegion!: () => void;
  const onHover = vi.fn();
  const onSelectRegion = vi.fn(
    () =>
      new Promise<void>((resolve) => {
        resolveRegion = resolve;
      })
  );
  const { getByRole, getByText, rerender } = render(
    <PointToAskOverlay
      originX={0}
      originY={0}
      bounds={{ x: 20, y: 30, w: 600, h: 400 }}
      protectedTarget={false}
      appName="Notes"
      summary="Window"
      onHover={onHover}
      onSelect={vi.fn()}
      onSelectRegion={onSelectRegion}
      onCancel={vi.fn()}
    />
  );
  const overlay = getByRole("button");
  fireEvent.mouseDown(overlay, { button: 0, screenX: 100, screenY: 120 });
  fireEvent(window, new MouseEvent("mousemove", { screenX: 340, screenY: 280 }));
  fireEvent(
    window,
    new MouseEvent("mouseup", { button: 0, screenX: 340, screenY: 280 })
  );

  // Immediately after mouseup, before main resolves, box stays pinned at 240x160 (never flashes to 600x400).
  const box = overlay.firstElementChild as HTMLElement;
  expect(box.style.width).toBe("240px");
  expect(box.style.height).toBe("160px");
  expect(getByText("240 × 160")).toBeTruthy();

  // Pointer motion while committing must not trigger onHover, and left mousedown must not restart drag.
  fireEvent.mouseMove(overlay, { screenX: 350, screenY: 290 });
  expect(onHover).not.toHaveBeenCalled();
  fireEvent.mouseDown(overlay, { button: 0, screenX: 10, screenY: 10 });
  fireEvent(window, new MouseEvent("mousemove", { screenX: 50, screenY: 50 }));
  expect(box.style.width).toBe("240px");
  expect(box.style.height).toBe("160px");

  // Once anchor arrives with the cropped bounds, switches directly to anchored bounds.
  rerender(
    <PointToAskOverlay
      originX={0}
      originY={0}
      anchor={{ x: 100, y: 288 }}
      bounds={{ x: 100, y: 120, w: 240, h: 160 }}
      protectedTarget={false}
      appName="Notes"
      summary="240 × 160"
      onHover={onHover}
      onSelect={vi.fn()}
      onSelectRegion={onSelectRegion}
      onCancel={vi.fn()}
    />
  );
  expect(box.style.width).toBe("240px");
  expect(box.style.height).toBe("160px");
  resolveRegion();
  await Promise.resolve();
});

it("cancels the selection on right-click while selectRegion is committing", async () => {
  await page.viewport(960, 600);
  const onCancel = vi.fn();
  const onSelectRegion = vi.fn(() => new Promise<void>(() => {}));
  const { getByRole } = render(
    <PointToAskOverlay
      originX={0}
      originY={0}
      bounds={{ x: 20, y: 30, w: 600, h: 400 }}
      protectedTarget={false}
      appName="Notes"
      summary="Window"
      onHover={vi.fn()}
      onSelect={vi.fn()}
      onSelectRegion={onSelectRegion}
      onCancel={onCancel}
    />
  );
  const overlay = getByRole("button");
  fireEvent.mouseDown(overlay, { button: 0, screenX: 100, screenY: 120 });
  fireEvent(window, new MouseEvent("mousemove", { screenX: 340, screenY: 280 }));
  fireEvent(
    window,
    new MouseEvent("mouseup", { button: 0, screenX: 340, screenY: 280 })
  );
  fireEvent.contextMenu(overlay, { screenX: 340, screenY: 280 });
  expect(onCancel).toHaveBeenCalledOnce();
});

it("exposes voice input, restores pass-through after recording ends outside, handles Escape and external links", () => {
  const onInteractive = vi.fn();
  const onVoicePress = vi.fn();
  const onVoiceCancel = vi.fn();
  const onOpenLink = vi.fn();
  const onClose = vi.fn();
  const { container, getByRole, rerender } = render(
    <PointToAskPanel
      appName="Notes"
      summary="Budget"
      messages={[]}
      status="ready"
      draftText=""
      onInteractive={onInteractive}
      onVoicePress={onVoicePress}
      onVoiceCancel={onVoiceCancel}
      onVoiceConfirm={vi.fn()}
      onSubmit={vi.fn()}
      onRetry={vi.fn()}
      onOpenMain={vi.fn()}
      onClose={onClose}
    />
  );
  // Empty composer exposes voice trigger; typing reveals send button alongside it.
  expect(getByRole("button", { name: /voice/i })).toBeTruthy();
  fireEvent.change(getByRole("textbox"), { target: { value: "Hello" } });
  expect(getByRole("button", { name: /send/i })).toBeTruthy();

  // Recording in compact mode locks interactive=true even when pointer leaves.
  onInteractive.mockClear();
  rerender(
    <PointToAskPanel
      appName="Notes"
      summary="Budget"
      messages={[]}
      status="ready"
      draftText=""
      voicePhase="recording"
      voiceLevel={0.4}
      onInteractive={onInteractive}
      onVoicePress={onVoicePress}
      onVoiceCancel={onVoiceCancel}
      onVoiceConfirm={vi.fn()}
      onSubmit={vi.fn()}
      onRetry={vi.fn()}
      onOpenMain={vi.fn()}
      onClose={onClose}
    />
  );
  expect(onInteractive).toHaveBeenCalledWith(true);
  onInteractive.mockClear();
  fireEvent.pointerLeave(container.firstElementChild!);
  expect(onInteractive).not.toHaveBeenCalledWith(false);

  // Escape during recording cancels voice without letting a bubbling window listener close the session.
  const windowClose = vi.fn();
  const onWindowKeyDown = (e: KeyboardEvent) => {
    if (e.key === "Escape" && !e.defaultPrevented) windowClose();
  };
  window.addEventListener("keydown", onWindowKeyDown);
  try {
    fireEvent.keyDown(document.activeElement!, { key: "Escape" });
    expect(onVoiceCancel).toHaveBeenCalledOnce();
    expect(windowClose).not.toHaveBeenCalled();
  } finally {
    window.removeEventListener("keydown", onWindowKeyDown);
  }

  // Once dictation returns to idle while pointer is outside, pass-through is restored immediately.
  rerender(
    <PointToAskPanel
      appName="Notes"
      summary="Budget"
      messages={[]}
      status="ready"
      draftText=""
      voicePhase="idle"
      onInteractive={onInteractive}
      onVoicePress={onVoicePress}
      onVoiceCancel={onVoiceCancel}
      onVoiceConfirm={vi.fn()}
      onSubmit={vi.fn()}
      onRetry={vi.fn()}
      onOpenMain={vi.fn()}
      onClose={onClose}
    />
  );
  expect(onInteractive).toHaveBeenCalledWith(false);

  // External Markdown links delegate to onOpenLink without navigating the panel.
  rerender(
    <PointToAskPanel
      appName="Notes"
      summary="Budget"
      messages={[
        { id: "q", role: "user", text: "Link?" },
        { id: "a", role: "assistant", text: "See [Comma](https://comma.surf/docs)." },
      ]}
      status="answered"
      draftText=""
      onOpenLink={onOpenLink}
      onSubmit={vi.fn()}
      onRetry={vi.fn()}
      onOpenMain={vi.fn()}
      onClose={onClose}
    />
  );
  const link = getByRole("link", { name: "Comma" });
  const click = new MouseEvent("click", { bubbles: true, cancelable: true });
  link.dispatchEvent(click);
  expect(click.defaultPrevented).toBe(true);
  expect(onOpenLink).toHaveBeenCalledExactlyOnceWith("https://comma.surf/docs");
});

it("applies the 3-layer floating shadow to compact AiInput and expanded panel while keeping inner input shadow-xs", () => {
  try {
    for (const [dark, expectedLayers] of [
      [
        false,
        ["rgba(16, 24, 40, 0.16)", "rgba(16, 24, 40, 0.1)", "rgba(16, 24, 40, 0.08)"],
      ],
      [true, ["rgba(0, 0, 0, 0.56)", "rgba(0, 0, 0, 0.4)", "rgba(0, 0, 0, 0.32)"]],
    ] as const) {
      document.documentElement.classList.toggle("dark", dark);
      const { container, rerender, unmount } = render(panel("ready"));
      const compactShell = container.querySelector('[data-testid="ai-input-shell"]')!;
      const compactShadow = getComputedStyle(compactShell).boxShadow;
      for (const layer of expectedLayers) expect(compactShadow).toContain(layer);

      rerender(panel("answered"));
      const expandedCard = container.querySelector(
        '[data-testid="point-to-ask-card"]'
      ) as HTMLElement;
      const cardShadow = getComputedStyle(expandedCard).boxShadow;
      for (const layer of expectedLayers) expect(cardShadow).toContain(layer);

      const innerShell = container.querySelector('[data-testid="ai-input-shell"]')!;
      expect(getComputedStyle(innerShell).boxShadow).not.toContain(expectedLayers[0]);
      unmount();
    }
  } finally {
    document.documentElement.classList.remove("dark");
  }
});

it("renders regionNotice warnings on PointToAskOverlay and tolerates rejected region commits", async () => {
  await page.viewport(960, 600);
  const onSelectRegion = vi.fn(() => Promise.reject(new Error("ipc boom")));
  const { getByRole, getByText, queryByText, rerender } = render(
    <PointToAskOverlay
      originX={0}
      originY={0}
      protectedTarget={false}
      regionNotice="no_screen_recording"
      appName=""
      summary=""
      onHover={vi.fn()}
      onSelect={vi.fn()}
      onSelectRegion={onSelectRegion}
      onCancel={vi.fn()}
    />
  );
  const overlay = getByRole("button");
  const pill = overlay.lastElementChild as HTMLElement;
  const textEl = getByText(/Allow Screen Recording/i);
  const iconEl = pill.querySelector("svg")!;
  expect(getComputedStyle(pill).maxWidth).toBe("448px");
  const pillRect = pill.getBoundingClientRect();
  const textRect = textEl.getBoundingClientRect();
  const iconRect = iconEl.getBoundingClientRect();
  expect(pillRect.width).toBeGreaterThanOrEqual(160);
  expect(pillRect.height).toBeLessThanOrEqual(44);
  expect(pillRect.top).toBe(56);
  expect(textRect.width).toBeGreaterThanOrEqual(100);
  expect(iconRect.left).toBeGreaterThanOrEqual(pillRect.left);
  expect(iconRect.right).toBeLessThanOrEqual(pillRect.right);
  expect(iconRect.right).toBeLessThanOrEqual(textRect.left);

  rerender(
    <PointToAskOverlay
      originX={0}
      originY={0}
      bounds={{ x: 120, y: 240, w: 300, h: 180 }}
      protectedTarget={false}
      regionNotice="no_screen_recording"
      appName="Slack"
      summary="General"
      onHover={vi.fn()}
      onSelect={vi.fn()}
      onSelectRegion={onSelectRegion}
      onCancel={vi.fn()}
    />
  );
  expect(queryByText("Slack")).toBeNull();
  const pinnedPillRect = (
    overlay.lastElementChild as HTMLElement
  ).getBoundingClientRect();
  expect(pinnedPillRect.top).toBe(56);
  expect(pinnedPillRect.width).toBeGreaterThanOrEqual(160);

  rerender(
    <PointToAskOverlay
      originX={0}
      originY={0}
      protectedTarget={false}
      regionNotice="occluded"
      appName=""
      summary=""
      onHover={vi.fn()}
      onSelect={vi.fn()}
      onSelectRegion={onSelectRegion}
      onCancel={vi.fn()}
    />
  );
  expect(getByText(/overlaps another window/i)).toBeTruthy();

  rerender(
    <PointToAskOverlay
      originX={0}
      originY={0}
      protectedTarget={false}
      regionNotice="capture_failed"
      appName=""
      summary=""
      onHover={vi.fn()}
      onSelect={vi.fn()}
      onSelectRegion={onSelectRegion}
      onCancel={vi.fn()}
    />
  );
  expect(getByText(/Could not capture this region/i)).toBeTruthy();

  // Rejected onSelectRegion promise must not trigger an unhandled rejection and resets drag.
  fireEvent.mouseDown(overlay, { button: 0, screenX: 100, screenY: 100 });
  fireEvent(window, new MouseEvent("mousemove", { screenX: 260, screenY: 220 }));
  fireEvent(
    window,
    new MouseEvent("mouseup", { button: 0, screenX: 260, screenY: 220 })
  );
  await Promise.resolve();
  await Promise.resolve();
  expect(onSelectRegion).toHaveBeenCalledOnce();
});

it("morphs compact pill into expanded card with stable outer layout height and releases locks on finish", async () => {
  await page.viewport(800, 600);
  const { container, rerender } = render(panel("ready"));
  const compactHeight = container
    .querySelector('[data-testid="ai-input-shell"]')!
    .getBoundingClientRect().height;

  rerender(
    <PointToAskPanel
      appName="Notes"
      summary="Budget"
      messages={[{ id: "q", role: "user", text: "Who approves?" }]}
      status="sending"
      draftText=""
      activitySummary="Thinking"
      onSubmit={vi.fn()}
      onRetry={vi.fn()}
      onOpenMain={vi.fn()}
      onClose={vi.fn()}
    />
  );

  const anchor = container.firstElementChild as HTMLElement;
  const card = container.querySelector(
    '[data-testid="point-to-ask-card"]'
  ) as HTMLElement;
  const inner = card.firstElementChild as HTMLElement;
  const lockedAnchorHeight = anchor.getBoundingClientRect().height;
  expect(lockedAnchorHeight).toBeGreaterThan(compactHeight + 4);
  expect(card.style.position).toBe("absolute");
  expect(parseFloat(inner.style.height)).toBeCloseTo(lockedAnchorHeight, 0);

  const thinkingLogo = card.querySelector(
    ".comma-chat-thinking-logo .comma-logo-animation"
  ) as HTMLElement;
  expect(thinkingLogo.getBoundingClientRect().width).toBeLessThanOrEqual(16.5);
  expect(thinkingLogo.getBoundingClientRect().height).toBeLessThanOrEqual(16.5);

  const cardAnims = card.getAnimations();
  expect(cardAnims.length).toBeGreaterThanOrEqual(1);
  const cardAnim = cardAnims[0]!;
  expect(cardAnim.effect?.getTiming().duration).toBe(280);
  expect(cardAnim.effect?.getTiming().easing).toBe("cubic-bezier(0.32, 0.72, 0, 1)");
  const keyframes = (cardAnim.effect as KeyframeEffect).getKeyframes();
  expect(keyframes[0]?.borderRadius).toBe("19px");
  expect(keyframes[1]?.borderRadius).toBe("16px");
  expect(parseFloat(String(keyframes[0]?.height))).toBeCloseTo(compactHeight, 0);

  // Mid-animation: outer layout anchor height stays constant (zero NSWindow resize jitter).
  cardAnim.currentTime = 100;
  expect(anchor.getBoundingClientRect().height).toBeCloseTo(lockedAnchorHeight, 0);
  expect(card.getBoundingClientRect().height).toBeLessThan(lockedAnchorHeight);

  // Finishing clears all inline layout locks so subsequent growth is unconstrained.
  await finishMotion();
  expect(anchor.style.height).toBe("");
  expect(card.style.position).toBe("");
  expect(inner.style.height).toBe("");
  expect(card.getAnimations()).toHaveLength(0);
});

it("immediately cancels morph and releases height lock when streaming draftText arrives", async () => {
  await page.viewport(800, 600);
  const { container, rerender } = render(panel("ready"));
  rerender(
    <PointToAskPanel
      appName="Notes"
      summary="Budget"
      messages={[{ id: "q", role: "user", text: "Who approves?" }]}
      status="sending"
      draftText=""
      onSubmit={vi.fn()}
      onRetry={vi.fn()}
      onOpenMain={vi.fn()}
      onClose={vi.fn()}
    />
  );
  const anchor = container.firstElementChild as HTMLElement;
  const card = container.querySelector(
    '[data-testid="point-to-ask-card"]'
  ) as HTMLElement;
  expect(card.getAnimations().length).toBeGreaterThanOrEqual(1);
  expect(card.style.position).toBe("absolute");

  rerender(
    <PointToAskPanel
      appName="Notes"
      summary="Budget"
      messages={[{ id: "q", role: "user", text: "Who approves?" }]}
      status="streaming"
      draftText={"Finance approves all Q4 budget changes.\n".repeat(4)}
      onSubmit={vi.fn()}
      onRetry={vi.fn()}
      onOpenMain={vi.fn()}
      onClose={vi.fn()}
    />
  );
  expect(anchor.style.height).toBe("");
  expect(card.style.position).toBe("");
  expect(card.getAnimations()).toHaveLength(0);
});

it("skips expand morph when prefers-reduced-motion is reduce or when mounted directly expanded", async () => {
  await page.viewport(800, 600);
  // 1. Direct expanded mount never triggers morph.
  const direct = render(panel("sending"));
  const directCard = direct.container.querySelector(
    '[data-testid="point-to-ask-card"]'
  ) as HTMLElement;
  expect(directCard.style.position).toBe("");
  expect(directCard.getAnimations()).toHaveLength(0);
  direct.unmount();

  // 2. prefers-reduced-motion: reduce skips morph on compact -> expanded transition.
  const spy = vi.spyOn(window, "matchMedia").mockImplementation((query: string) => ({
    matches: query === "(prefers-reduced-motion: reduce)",
    media: query,
    onchange: null,
    addListener: vi.fn(),
    removeListener: vi.fn(),
    addEventListener: vi.fn(),
    removeEventListener: vi.fn(),
    dispatchEvent: vi.fn(() => false),
  }));
  try {
    const { container, rerender } = render(panel("ready"));
    rerender(panel("sending"));
    const anchor = container.firstElementChild as HTMLElement;
    const card = container.querySelector(
      '[data-testid="point-to-ask-card"]'
    ) as HTMLElement;
    expect(anchor.style.height).toBe("");
    expect(card.style.position).toBe("");
    expect(card.getAnimations()).toHaveLength(0);
  } finally {
    spy.mockRestore();
  }
});

it("shows fill-back pill only for editable targets alongside a permanent icon-only copy button with swap feedback", async () => {
  await page.viewport(800, 600);
  const onFillBack = vi.fn();
  const writeText = vi.fn(async () => {});
  const clipboard = {
    readText: async () => "",
    writeText,
  };
  const baseProps = {
    appName: "Notes",
    summary: "Meeting draft",
    messages: [
      { id: "q1", role: "user" as const, text: "Make this more concise" },
      {
        id: "a1",
        role: "assistant" as const,
        text: "Thanks for the update — I will review it today.",
      },
    ],
    status: "answered",
    draftText: "",
    clipboard,
    onFillBack,
    onSubmit: vi.fn(),
    onRetry: vi.fn(),
    onOpenMain: vi.fn(),
    onClose: vi.fn(),
  };

  // 1. Non-editable target: no fill-back button, but permanent 28x28 icon-only Copy button is rendered.
  const { queryByRole, getByRole, getByTestId, getByText, rerender } = render(
    <PointToAskPanel {...baseProps} />
  );
  expect(queryByRole("button", { name: /Replace selection|Insert into/i })).toBeNull();
  const copyBtn = getByRole("button", { name: "Copy" });
  expect(copyBtn.querySelector(".t-icon-swap")?.getAttribute("data-state")).toBe("a");
  expect(copyBtn.getBoundingClientRect().height).toBe(28);
  expect(copyBtn.getBoundingClientRect().width).toBe(28);

  // 2. Editable target (insert mode) while streaming: pill is disabled, and streaming draft has no action bar.
  rerender(
    <PointToAskPanel
      {...baseProps}
      status="streaming"
      draftText="Streaming another option…"
      editableTarget={{ mode: "insert" }}
    />
  );
  const insertBtn = getByRole("button", { name: "Insert into Notes" });
  expect(insertBtn.matches(":disabled")).toBe(true);
  expect(insertBtn.getBoundingClientRect().height).toBe(28);

  // 3. Editable target (replace mode) when answered: enabled 28px pill, clicking triggers onFillBack("a1").
  rerender(
    <PointToAskPanel
      {...baseProps}
      status="answered"
      editableTarget={{ mode: "replace" }}
    />
  );
  const replaceBtn = getByRole("button", { name: "Replace selection" });
  expect(replaceBtn.matches(":disabled")).toBe(false);
  expect(replaceBtn.getBoundingClientRect().height).toBe(28);
  fireEvent.click(replaceBtn);
  expect(onFillBack).toHaveBeenCalledExactlyOnceWith("a1");

  // 4. Filling state: disabled with "Applying…".
  rerender(
    <PointToAskPanel
      {...baseProps}
      editableTarget={{ mode: "replace" }}
      fillBack={{ messageId: "a1", status: "filling" }}
    />
  );
  expect(getByRole("button", { name: "Applying…" }).matches(":disabled")).toBe(true);

  // 5. Filled state: restrained 28px confirmation with green check alongside permanent Copy button.
  rerender(
    <PointToAskPanel
      {...baseProps}
      editableTarget={{ mode: "replace" }}
      fillBack={{ messageId: "a1", status: "filled" }}
    />
  );
  const doneBadge = getByTestId("point-to-ask-fill-back-done");
  expect(doneBadge.textContent).toContain("Replaced");
  expect(doneBadge.getBoundingClientRect().height).toBe(28);

  // 6. Failed state (TOCTOU window_changed): surfaces message and reuses the single icon-only Copy button (no duplicate text Copy button).
  rerender(
    <PointToAskPanel
      {...baseProps}
      editableTarget={{ mode: "replace" }}
      fillBack={{ messageId: "a1", status: "failed", error: "window_changed" }}
    />
  );
  expect(getByText(/Target window changed/i)).toBeTruthy();
  const fallbackCopyBtn = getByRole("button", { name: "Copy" });
  await act(async () => {
    fireEvent.click(fallbackCopyBtn);
    await Promise.resolve();
    await Promise.resolve();
  });
  expect(writeText).toHaveBeenCalledExactlyOnceWith(
    "Thanks for the update — I will review it today."
  );
  const copiedBtn = getByRole("button", { name: "Copied" });
  expect(copiedBtn.querySelector(".t-icon-swap")?.getAttribute("data-state")).toBe("b");
});

it("keeps the transcript scrollbar flush with the card right edge without overlapping bubbles", async () => {
  await page.viewport(640, 640);
  const longAnswer = Array.from(
    { length: 10 },
    (_, i) => `- Point ${i + 1}: detailed summary item for scrolling verification.`
  ).join("\n");
  const { container, getByTestId } = render(
    <PointToAskPanel
      appName="Slack"
      summary="Long conversation summary"
      messages={[
        { id: "u1", role: "user", text: "Summarize" },
        { id: "a1", role: "assistant", text: longAnswer },
      ]}
      status="answered"
      draftText=""
      onSubmit={vi.fn()}
      onRetry={vi.fn()}
      onOpenMain={vi.fn()}
      onClose={vi.fn()}
    />
  );
  const card = getByTestId("point-to-ask-card").getBoundingClientRect();
  const viewport = container
    .querySelector('[data-slot="scroll-area-viewport"]')!
    .getBoundingClientRect();
  const userBubble = container
    .querySelector('[data-bubble-tail="right"]')!
    .getBoundingClientRect();
  const composer = container
    .querySelector('[data-testid="ai-input-shell"]')!
    .getBoundingClientRect();

  // ScrollArea viewport spans flush to the card's inner edges (1px border each side).
  expect(Math.abs(viewport.left - card.left)).toBeLessThanOrEqual(2);
  expect(Math.abs(card.right - viewport.right)).toBeLessThanOrEqual(2);

  // Content bubbles and composer retain 16px horizontal padding inside the card.
  expect(card.right - userBubble.right).toBeGreaterThanOrEqual(15);
  expect(card.right - composer.right).toBeGreaterThanOrEqual(15);
  expect(composer.left - card.left).toBeGreaterThanOrEqual(15);

  const scrollbar = container.querySelector<HTMLElement>(
    '[data-slot="scroll-area-scrollbar"][data-axis="vertical"]'
  );
  expect(scrollbar).not.toBeNull();
  const sb = scrollbar!.getBoundingClientRect();
  // Scrollbar sits flush against the card right edge (1px border + 2px scrollbar inset).
  expect(card.right - sb.right).toBeLessThanOrEqual(4);
  expect(userBubble.right).toBeLessThanOrEqual(sb.left);
});

const pickedProps = {
  appName: "Slack",
  summary: "Launch budget",
  protectedTarget: false,
  originX: 0,
  originY: 0,
  bounds: { x: 60, y: 40, w: 320, h: 80 },
  onHover: vi.fn(),
  onSelect: vi.fn(),
  onCancel: vi.fn(),
  onRetry: vi.fn(),
  onOpenMain: vi.fn(),
  onClose: vi.fn(),
};
/** The overlay and the panel in one window, as the picker window draws them. */
function Picked(p: {
  picking?: boolean;
  status?: string;
  messages?: { id: string; role: "user" | "assistant"; text: string }[];
  draftText?: string;
  leaving?: boolean;
  onLeft?: () => void;
  onSubmit?: (text: string) => void;
}) {
  const labelRef = useRef<HTMLSpanElement>(null);
  const shared = { ...pickedProps, labelRef, leaving: p.leaving };
  return (
    <div
      style={{ position: "fixed", left: 0, top: 64, width: 612, padding: "64px 96px" }}
    >
      <PointToAskOverlay {...shared} anchor={p.picking ? undefined : { x: 0, y: 64 }} />
      {!p.picking && (
        <PointToAskPanel
          {...shared}
          closeMs={240}
          onLeft={p.onLeft}
          status={p.status ?? "ready"}
          messages={p.messages ?? []}
          draftText={p.draftText ?? ""}
          onSubmit={p.onSubmit ?? vi.fn()}
        />
      )}
    </div>
  );
}
const box = (el: Element) => {
  const { left, top, width, height } = el.getBoundingClientRect();
  return { left, top, width, height };
};
const expectSameBox = (a: ReturnType<typeof box>, b: ReturnType<typeof box>) => {
  for (const side of ["left", "top", "width", "height"] as const)
    expect(Math.abs(a[side] - b[side]), side).toBeLessThanOrEqual(1);
};
const labelOf = (container: HTMLElement) =>
  container.querySelector("button")!.lastElementChild!;
const shellIn = (container: HTMLElement) =>
  container.querySelector('[data-testid="ai-input-shell"]')!;

it("opens the composer from the picked label and leaves nothing behind", async () => {
  await page.viewport(800, 600);
  const { container, getByRole, getAllByText, rerender } = render(<Picked picking />);
  const label = box(labelOf(container));
  rerender(<Picked />);
  expect(motion().length).toBeGreaterThan(0);
  seekMotion("start");
  expectSameBox(box(shellIn(container)), label);
  // The words are typed into the field from the first frame.
  expect(document.activeElement).toBe(getByRole("textbox"));

  await finishMotion();
  expect(motion()).toHaveLength(0);
  expect(shellIn(container).getAttribute("style") ?? "").toBe("");
  expect(box(shellIn(container)).width).toBeGreaterThan(label.width);
  // The label's words were drawn twice on the way. Only the label itself is left.
  expect(getAllByText("Launch budget")).toHaveLength(1);
});

it("starts the question where it was typed", async () => {
  await page.viewport(800, 600);
  const onSubmit = vi.fn();
  const { container, getByRole, rerender } = render(<Picked onSubmit={onSubmit} />);
  await finishMotion();
  const field = getByRole("textbox") as HTMLTextAreaElement;
  fireEvent.change(field, { target: { value: "Who approves?" } });
  const typed = field.getBoundingClientRect();
  const inset = parseFloat(getComputedStyle(field).paddingLeft);
  fireEvent.keyDown(field, { key: "Enter" });
  expect(onSubmit).toHaveBeenCalledExactlyOnceWith("Who approves?");

  rerender(
    <Picked
      status="sending"
      messages={[{ id: "q", role: "user", text: "Who approves?" }]}
    />
  );
  seekMotion("start");
  const card = container.querySelector('[data-testid="point-to-ask-card"]')!;
  const walker = document.createTreeWalker(card, NodeFilter.SHOW_TEXT);
  while (walker.nextNode() && walker.currentNode.textContent !== "Who approves?");
  const words = document.createRange();
  words.selectNodeContents(walker.currentNode);
  const asked = words.getBoundingClientRect();
  expect(Math.abs(asked.left - typed.left - inset)).toBeLessThan(1.5);
  expect(
    Math.abs(asked.top + asked.height / 2 - (typed.top + typed.height / 2))
  ).toBeLessThan(2);
});

it("closes the composer and the card back to the label, then reports it once", async () => {
  await page.viewport(800, 600);
  const messages = [{ id: "q", role: "user" as const, text: "Who approves?" }];
  for (const open of [{}, { status: "sending", messages }]) {
    const onLeft = vi.fn();
    const { container, rerender, unmount } = render(
      <Picked {...open} onLeft={onLeft} />
    );
    await finishMotion();
    const surface = open.status
      ? container.querySelector('[data-testid="point-to-ask-card"]')!
      : shellIn(container);
    const before = box(surface);
    rerender(<Picked {...open} onLeft={onLeft} leaving />);
    seekMotion("start");
    expectSameBox(box(surface), before);
    seekMotion("end");
    expectSameBox(box(surface), box(labelOf(container)));
    expect(onLeft).not.toHaveBeenCalled();
    await finishMotion();
    expect(onLeft).toHaveBeenCalledOnce();
    unmount();
  }
});

it("grows the card with the answer from the height it had", async () => {
  await page.viewport(800, 600);
  const messages = [{ id: "q", role: "user" as const, text: "Who approves?" }];
  const at = (draftText: string) => (
    <Picked status="streaming" messages={messages} draftText={draftText} />
  );
  const { container, rerender } = render(at("Finance."));
  await act(nextFrame);
  await finishMotion();
  const card = container.querySelector('[data-testid="point-to-ask-card"]')!;
  const before = box(card).height;
  rerender(at("Finance approves every change to the budget.\n\n".repeat(3)));
  await act(nextFrame);
  await act(nextFrame);
  seekMotion("start");
  expect(Math.abs(box(card).height - before)).toBeLessThanOrEqual(1);
  await finishMotion();
  const once = box(card).height;
  expect(once).toBeGreaterThan(before + 20);

  // And from there with the next part of it.
  rerender(at("Finance approves every change to the budget.\n\n".repeat(4)));
  await act(nextFrame);
  await act(nextFrame);
  seekMotion("start");
  expect(Math.abs(box(card).height - once)).toBeLessThanOrEqual(1);
  await finishMotion();
  expect(box(card).height).toBeGreaterThan(once + 10);
});

it("leaves the last answer still when a follow-up fails", async () => {
  await page.viewport(800, 600);
  const messages = [
    { id: "q", role: "user" as const, text: "Who approves?" },
    { id: "a", role: "assistant" as const, text: "Finance approves the budget." },
    { id: "q2", role: "user" as const, text: "And who pays?" },
  ];
  const { container, rerender } = render(
    <Picked status="sending" messages={messages} />
  );
  await finishMotion();
  rerender(<Picked status="error" messages={messages} />);
  const old = container.querySelector(".markdown-stream-bubble")!;
  expect(old.textContent).toContain("Finance approves");
  expect(
    old
      .getAnimations({ subtree: true })
      .filter((a) => !(a instanceof CSSAnimation) && !(a instanceof CSSTransition))
  ).toHaveLength(0);
});

it("opens and closes at once when motion is reduced", async () => {
  await page.viewport(800, 600);
  const real = window.matchMedia.bind(window);
  const spy = vi
    .spyOn(window, "matchMedia")
    .mockImplementation((query: string) =>
      query === "(prefers-reduced-motion: reduce)"
        ? ({ ...real("all"), matches: true } as MediaQueryList)
        : real(query)
    );
  try {
    const onLeft = vi.fn();
    const { rerender } = render(<Picked onLeft={onLeft} />);
    expect(motion()).toHaveLength(0);
    rerender(<Picked onLeft={onLeft} leaving />);
    expect(onLeft).toHaveBeenCalledOnce();
  } finally {
    spy.mockRestore();
  }
  // Comma's own setting counts like the system's.
  cleanup();
  document.documentElement.setAttribute(commaReducedMotionAttribute, "true");
  try {
    render(<Picked />);
    expect(motion()).toHaveLength(0);
  } finally {
    document.documentElement.removeAttribute(commaReducedMotionAttribute);
  }
});

it("closes from where it is when the pick is still opening", async () => {
  await page.viewport(800, 600);
  const { container, rerender } = render(<Picked picking />);
  rerender(<Picked />);
  motion().forEach((a) => {
    a.pause();
    a.currentTime = 40;
  });
  const halfway = box(shellIn(container));
  rerender(<Picked leaving />);
  seekMotion("start");
  expectSameBox(box(shellIn(container)), halfway);
});
