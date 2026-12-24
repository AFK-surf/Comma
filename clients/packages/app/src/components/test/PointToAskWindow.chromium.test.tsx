import "@comma/ui/styles.css";
import "@comma/app/styles.css";
import { initializeCommaI18n } from "@comma/i18n";
import {
  webNativeBridge,
  type PointToAskAction,
  type PointToAskView,
} from "@comma/native-bridge";
import { act, cleanup, fireEvent, render } from "@comma/test-utils/render";
import { uiClock } from "@comma/ui/clock";
import { afterEach, beforeEach, expect, it, vi } from "vitest";
import { page } from "vitest/browser";
import { PointToAskWindow } from "../PointToAskWindow";

initializeCommaI18n(["en"]);

/** The window with Main's side of the bridge: what Main publishes, and what the window asks of it. */
let publish: (view: PointToAskView | null) => void;
let acts: PointToAskAction[];
beforeEach(async () => {
  await page.viewport(900, 800);
  acts = [];
  vi.stubGlobal("commaNative", {
    ...webNativeBridge,
    pointToAsk: {
      ...webNativeBridge.pointToAsk,
      onChanged: (on: (view: PointToAskView | null) => void) => {
        publish = (view) => act(() => on(view));
        return () => {};
      },
      act: async (a: { command: PointToAskAction }) => void acts.push(a.command),
    },
  });
});
afterEach(() => {
  cleanup();
  vi.unstubAllGlobals();
  vi.restoreAllMocks();
});

const picking: PointToAskView = {
  selection: 1,
  mode: "picking",
  originX: 0,
  originY: 0,
  bounds: { x: 120, y: 100, w: 500, h: 60 },
  appName: "Slack",
  summary: "Launch budget",
  protectedTarget: false,
  status: "ready",
  draftText: "",
  messages: [],
};
const limits = { x: 120, top: 8, bottom: 792 };
const question = { id: "q", role: "user" as const, text: "Who approves?" };

const motion = () =>
  document
    .getAnimations()
    .filter(
      (a) =>
        !(a instanceof CSSAnimation) &&
        Number(a.effect?.getComputedTiming().endTime) < 1000
    );
const seek = (at: "start" | "end") =>
  motion().forEach((a) => {
    a.pause();
    a.currentTime = at === "start" ? 0 : Number(a.effect!.getComputedTiming().endTime);
  });
const nextFrame = () => new Promise<void>((resolve) => uiClock.frame(() => resolve()));
async function finish() {
  motion().forEach((a) => a.finish());
  await act(async () => {
    await nextFrame();
    await nextFrame();
  });
}
const rect = (el: Element) => el.getBoundingClientRect();
const card = () => document.querySelector('[data-testid="point-to-ask-card"]')!;
const shell = () => document.querySelector('[data-testid="ai-input-shell"]')!;
const label = () =>
  document.querySelector('button[aria-hidden="true"]')!.lastElementChild!;
const expectSame = (a: DOMRect, b: DOMRect) => {
  for (const side of ["left", "top", "width", "height"] as const)
    expect(Math.abs(a[side] - b[side]), side).toBeLessThanOrEqual(1.5);
};
const over = (el: Element, from: Element, buttons = 0) => {
  fireEvent.pointerOut(from, { relatedTarget: el, buttons });
  fireEvent.pointerOver(el, { relatedTarget: from, buttons });
};
/** Where the drawn words of the question are. */
function wordsAt() {
  const walker = document.createTreeWalker(card(), NodeFilter.SHOW_TEXT);
  while (walker.nextNode() && walker.currentNode.textContent !== question.text);
  const range = document.createRange();
  range.selectNodeContents(walker.currentNode);
  return range.getBoundingClientRect();
}

for (const [name, bounds, place] of [
  ["below", picking.bounds, { y: 168, up: false }],
  ["above", { x: 120, y: 600, w: 500, h: 60 }, { y: 592, up: true }],
  ["over the foot of", { x: 120, y: 400, w: 500, h: 260 }, { y: 668, up: false }],
] as const)
  it(`stays one surface from the pick to the close ${name} the target`, async () => {
    const anchor = { ...limits, ...place };
    render(<PointToAskWindow />);
    publish({ ...picking, bounds });
    const picked = rect(document.querySelector("button")!.lastElementChild!);

    const panel: PointToAskView = { ...picking, bounds, mode: "panel", anchor };
    publish(panel);
    seek("start");
    expectSame(rect(shell()), picked);
    await finish();
    const composer = rect(shell());
    expect(composer.left).toBe(anchor.x);
    expect(place.up ? composer.bottom : composer.top).toBeCloseTo(place.y, 0);

    // Sent: the card starts as the composer, and the question where it was typed.
    const field = document.querySelector("textarea")!;
    fireEvent.change(field, { target: { value: question.text } });
    const typed = rect(field),
      inset = parseFloat(getComputedStyle(field).paddingLeft);
    fireEvent.keyDown(field, { key: "Enter" });
    expect(acts.at(-1)).toEqual({ action: "submit", text: question.text });
    const asked: PointToAskView = {
      ...panel,
      status: "sending",
      messages: [question],
    };
    publish(asked);
    seek("start");
    expectSame(rect(card()), composer);
    const words = wordsAt();
    expect(Math.abs(words.left - typed.left - inset)).toBeLessThan(1.5);
    expect(
      Math.abs(words.top + words.height / 2 - (typed.top + typed.height / 2))
    ).toBeLessThan(2);
    await finish();
    expect(rect(card()).height).toBeGreaterThan(composer.height + 20);

    // Answered: the card grows away from the target and stays inside the limits.
    const text = "Finance approves every change to the budget.\n\n".repeat(12);
    publish({
      ...asked,
      status: "answered",
      messages: [question, { id: "a", role: "assistant", text }],
    });
    await act(nextFrame);
    await finish();
    const full = rect(card());
    expect(full.height).toBeGreaterThan(300);
    expect(full.top).toBeGreaterThanOrEqual(limits.top);
    expect(full.bottom).toBeLessThanOrEqual(limits.bottom);
    if (place.up) expect(full.bottom).toBeCloseTo(place.y, 0);
    else if (name === "below") expect(full.top).toBeCloseTo(place.y, 0);

    // Closed: back to the label, and then nothing is left.
    publish(null);
    seek("start");
    expectSame(rect(card()), full);
    seek("end");
    expectSame(rect(card()), rect(label()));
    await finish();
    expect(document.querySelector("button")).toBeNull();
  });

const below: PointToAskView = {
  ...picking,
  mode: "panel",
  anchor: { ...limits, y: 168, up: false },
};

it("keeps a session opened while the last one is closing", async () => {
  const { getByText } = render(<PointToAskWindow />);
  publish(below);
  await finish();
  publish(null);
  expect(motion().length).toBeGreaterThan(0);
  publish({ ...picking, selection: 2, summary: "Venue" });
  await finish();
  expect(getByText("Venue")).toBeTruthy();
});

it("closes at once when the window is already hidden", async () => {
  render(<PointToAskWindow />);
  publish(below);
  await finish();
  vi.spyOn(document, "hidden", "get").mockReturnValue(true);
  publish(null);
  expect(document.querySelector("button")).toBeNull();
  expect(acts.at(-1)).toEqual({ action: "ready" });
});

it("takes clicks only over the card, and keeps a drag that leaves it", async () => {
  render(<PointToAskWindow />);
  publish({ ...below, status: "answered", messages: [question] });
  await finish();
  const taken = () =>
    acts.flatMap((a) => (a.action === "interactive" ? [a.value] : [])).at(-1);
  over(card(), document.body);
  expect(taken()).toBe(true);
  // Into the composer inside the card and out of it again: still the card.
  over(shell(), card());
  over(card(), shell());
  expect(taken()).toBe(true);
  over(document.body, card(), 1);
  expect(taken()).toBe(true);
  fireEvent.pointerUp(window);
  expect(taken()).toBe(false);
});
