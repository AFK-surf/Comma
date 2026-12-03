import "@comma/ui/styles.css";
import "@comma/app/styles.css";
import type { VoiceCallValue } from "@comma/core/contract";
import { initializeCommaI18n } from "@comma/i18n";
import { installNativeBridgeMock } from "@comma/test-utils/native-bridge";
import { cleanup, render } from "@comma/test-utils/render";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import { afterEach, beforeAll, expect, it } from "vitest";
import { page } from "vitest/browser";
import { DesktopCallAudio } from "../DesktopCall";

// The call's card as Chromium lays it out: a long Task title or summary stays inside the card, the work list does not
// scroll sideways, and the ripples behind the mark stay inside the card and clear of the title, even at full voice.

beforeAll(() => initializeCommaI18n(["en"]));
afterEach(cleanup);

const long =
  "Find why the login times out for every workspace that signed in this morning";

function open(callState: VoiceCallValue["callState"] = "working") {
  installNativeBridgeMock({ platform: "electron" });
  const call: VoiceCallValue = {
    available: true,
    phase: "connected",
    workspace: "wsp_1",
    muted: false,
    connectedAt: null,
    agentName: "Mika",
    routerCall: true,
    callState,
    transcripts: [],
    delegations: [
      {
        id: "del_1",
        status: "progress",
        summary: long,
        taskId: "tsk_1",
        taskTitle: long,
      },
    ],
  };
  const core = createScriptedCore({
    values: (topic) =>
      topic.topic === "voiceCall"
        ? call
        : topic.topic === "tasks"
          ? { items: [], workspaces: [{ id: "wsp_1", group_id: "grp_1" }] }
          : undefined,
  });
  render(core.wrap(<DesktopCallAudio />));
}

const box = (element: Element) => element.getBoundingClientRect();

async function expanded(callState?: VoiceCallValue["callState"]) {
  await page.viewport(1280, 800);
  open(callState);
  await page.getByRole("button", { name: "Expand call" }).click();
  const list = page.getByRole("list", { name: "Work" });
  await expect.element(list).toBeVisible();
  // Widths are what the tests read: they hold while the fold grows.
  await expect.element(page.getByTestId("voice-call-work")).toBeInTheDocument();
  return {
    card: box(page.getByTestId("voice-call-card").element()),
    list: list.element(),
  };
}

it("keeps a long Task inside the compact card", async () => {
  await page.viewport(1280, 800);
  open();
  await expect.element(page.getByTestId("voice-call-now")).toBeVisible();
  expect(box(page.getByTestId("voice-call-now").element()).right).toBeLessThanOrEqual(
    box(page.getByTestId("voice-call-card").element()).right
  );
});

it("keeps a long Task inside the expanded card", async () => {
  const { card } = await expanded();
  expect(box(page.getByTestId("voice-call-work").element()).right).toBeLessThanOrEqual(
    card.right
  );
});

it("does not scroll the expanded work list sideways", async () => {
  const { list } = await expanded();
  expect(list.scrollWidth).toBeLessThanOrEqual(list.clientWidth);
});

it.each([
  ["compact", false],
  ["expanded", true],
] as const)(
  "keeps the %s card's ripples inside it and clear of the title at full voice, and under the disc in silence",
  async (_, expand) => {
    await page.viewport(1280, 800);
    open("speaking");
    await expect.element(page.getByTestId("voice-call-card")).toBeVisible();
    if (expand) await page.getByRole("button", { name: "Expand call" }).click();
    const surface = page.getByTestId("voice-call-card").element() as HTMLElement;
    const mark = page.getByTestId("voice-call-mark").element();
    const outer = mark.querySelector('[data-ripple="outer"]')!;
    const disc = box(mark.querySelector(".comma-call-mark-disc")!);
    // Silence: the ripples are the disc.
    expect(box(outer).width).toBeCloseTo(disc.width, 1);

    // Full voice, its size read without the ripples' trail (geometry, not timing, is under test here).
    for (const ripple of mark.querySelectorAll<HTMLElement>(".comma-call-ripple"))
      ripple.style.transition = "none";
    surface.style.setProperty("--call-agent-level", "1");
    expect(box(outer).width).toBeCloseTo(disc.width * (expand ? 1.375 : 1.3), 0);
    const ripple = box(outer);
    const card = box(surface);
    expect(ripple.left).toBeGreaterThanOrEqual(card.left);
    expect(ripple.top).toBeGreaterThanOrEqual(card.top);
    expect(ripple.bottom).toBeLessThanOrEqual(card.bottom);
    expect(ripple.right).toBeLessThanOrEqual(
      box(page.getByText("Mika", { exact: true }).element()).left
    );
  }
);

it("draws the mark's disc over its ripples", async () => {
  await page.viewport(1280, 800);
  open("speaking");
  await expect.element(page.getByTestId("voice-call-card")).toBeVisible();
  const mark = page.getByTestId("voice-call-mark").element() as HTMLElement;
  // The mark ignores the pointer; hit testing reads its paint order once it takes it.
  mark.style.pointerEvents = "auto";
  const disc = mark.querySelector(".comma-call-mark-disc")!;
  const centre = box(disc);
  const stack = document.elementsFromPoint(
    centre.left + 2,
    centre.top + centre.height / 2
  );
  const at = (element: Element) => stack.indexOf(element);
  for (const ripple of mark.querySelectorAll(".comma-call-ripple")) {
    expect(at(ripple)).toBeGreaterThan(-1);
    expect(at(disc)).toBeLessThan(at(ripple));
  }
});
