import "@comma/ui/styles.css";
import "@comma/app/styles.css";
import { CommaI18nProvider } from "@comma/i18n/react";
import { installNativeBridgeMock } from "@comma/test-utils/native-bridge";
import { act, cleanup, render, screen } from "@comma/test-utils/render";
import { installUiClock } from "@comma/ui/clock";
import { createVirtualUiClock, type VirtualUiClock } from "@comma/ui/clock/virtual";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import {
  HomeRouterThreadProvider,
  useRouterThreadHost,
} from "../../router-threads/routerThreadHost";
import { HomeDesk } from "../HomeDesk";
import { HomeFirstPrinciples } from "../HomeFirstPrinciples";
import { HomeSpacesScope } from "../../homeSpacesFlag";
import { RouterThreadsOn } from "../../../test/routerThreadsOn";

let clock: VirtualUiClock;
let restoreClock: () => void;
beforeEach(() => {
  clock = createVirtualUiClock();
  restoreClock = installUiClock(clock);
});
afterEach(() => {
  cleanup();
  restoreClock();
  vi.restoreAllMocks();
});

const target = { conversationId: "cnv_router", groupId: "grp_1", workspaceId: "wsp_1" };

function ThreadButtons() {
  const host = useRouterThreadHost();
  return (
    <>
      <button onClick={() => host?.open("root_1", { intent: "browse" })} type="button">
        open
      </button>
      <button onClick={() => host?.close()} type="button">
        close
      </button>
    </>
  );
}

interface Frame {
  chatLeft: number;
  chatRight: number;
  chatWidth: number;
  greetRight: number;
  panelLeft: number | undefined;
  panelWidth: number | undefined;
  surfaceOpacity: string | undefined;
}

/** Each Home, and where its Greeting stands. */
const homes = [
  {
    greetPanel: () => document.querySelector<HTMLElement>("#comma-home-greet-panel")!,
    Home: HomeFirstPrinciples,
    homeSpaces: false,
  },
  {
    greetPanel: () => screen.getByTestId("home-sidebar"),
    Home: HomeDesk,
    homeSpaces: true,
  },
];
let greetPanel = homes[0]!.greetPanel;

function frame(): Frame {
  const chat = document.querySelector<HTMLElement>(".comma-home-chat")!;
  const chatBox = chat.getBoundingClientRect();
  const greet = greetPanel();
  const panel = document.querySelector<HTMLElement>("#comma-home-thread-panel");
  const surface = panel?.querySelector<HTMLElement>(
    ":scope > .comma-home-rail-surface"
  );
  const box = panel?.getBoundingClientRect();
  return {
    chatLeft: chatBox.left,
    chatRight: chatBox.right,
    chatWidth: chatBox.width,
    greetRight: greet.getBoundingClientRect().right,
    panelLeft: box?.left,
    panelWidth: box?.width,
    surfaceOpacity: surface ? getComputedStyle(surface).opacity : undefined,
  };
}

/** Each of the next `count` UI frames, read after the frame's own writes. */
async function framesFor(count: number): Promise<Frame[]> {
  const frames: Frame[] = [];
  for (let i = 0; i < count; i++) {
    await act(async () => clock.advanceFrames(1));
    frames.push(frame());
  }
  return frames;
}

const sliding = (frames: Frame[]) =>
  frames.filter(
    (f) => f.panelWidth !== undefined && f.panelWidth > 4 && f.panelWidth < 375
  );

describe.each(homes)("Home's thread slide, Home Spaces $homeSpaces", (home) => {
  it("slides the thread in and out whole, the chat narrowing and widening with it", async () => {
    greetPanel = home.greetPanel;
    installNativeBridgeMock({ self: { role: "main-window", windowId: "win_main" } });
    // Room for Greeting beside the chat, or for the 380px thread, not for both.
    render(
      <div style={{ display: "flex", height: 700, width: 1000 }}>
        <CommaI18nProvider>
          <RouterThreadsOn>
            <HomeRouterThreadProvider target={target}>
              <HomeSpacesScope enabled={home.homeSpaces}>
                <home.Home
                  items={[]}
                  onExecute={vi.fn()}
                  renderRouterChat={() => <ThreadButtons />}
                  workspaceId="wsp_1"
                />
              </HomeSpacesScope>
            </HomeRouterThreadProvider>
          </RouterThreadsOn>
        </CommaI18nProvider>
      </div>
    );
    await framesFor(12);

    await act(async () => {
      screen.getByRole("button", { name: "open" }).click();
    });
    const opening = await framesFor(40);
    // It moves over several frames, and is never a faded or shrunken shell on the way.
    expect(sliding(opening).length).toBeGreaterThan(2);
    expect(new Set(sliding(opening).map((f) => f.surfaceOpacity))).toEqual(
      new Set(["1"])
    );
    const docked = opening[opening.length - 1]!;
    expect(docked.panelWidth).toBeCloseTo(380, 0);

    await act(async () => {
      screen.getByRole("button", { name: "close" }).click();
    });
    const closing = await framesFor(40);
    const leaving = sliding(closing);
    expect(leaving.length).toBeGreaterThan(2);
    expect(new Set(leaving.map((f) => f.surfaceOpacity))).toEqual(new Set(["1"]));
    // The chat widens with the thread as it leaves, as it narrowed when it came: never back, and no step at rest.
    for (let i = 1; i < closing.length; i++) {
      expect(closing[i]!.chatWidth).toBeGreaterThanOrEqual(
        closing[i - 1]!.chatWidth - 0.5
      );
    }
    const widened = closing[closing.length - 1]!.chatWidth - docked.chatWidth;
    const steps = closing.map(
      (f, i) => f.chatWidth - (closing[i - 1] ?? docked).chatWidth
    );
    expect(Math.max(...steps)).toBeLessThan(widened / 2);
    // Greeting comes back beside it as the thread goes: nothing overlaps on the way.
    for (const f of closing) {
      expect(f.chatLeft).toBeGreaterThanOrEqual(f.greetRight);
      if (f.panelLeft !== undefined && f.panelWidth! > 0) {
        expect(f.chatRight).toBeLessThanOrEqual(f.panelLeft);
      }
    }
    const rest = closing[closing.length - 1]!;
    expect(rest.chatWidth).toBeGreaterThan(docked.chatWidth);
  });
});
