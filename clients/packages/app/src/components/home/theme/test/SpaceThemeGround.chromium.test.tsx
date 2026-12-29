import "@comma/app/styles.css";
import { act, cleanup, render } from "@comma/test-utils/render";
import { afterEach, describe, expect, it, vi } from "vitest";
import { cdp, page } from "vitest/browser";

import {
  SpaceChrome,
  SpaceChromeFrame,
  SpaceChromeProvider,
} from "../../../shell/SpaceChrome";
import { paintSpaceChrome, SpaceThemeGround } from "../SpaceThemeGround";
import {
  deriveSpaceChromeTokens,
  fromPolar,
  plainSpaceTheme,
  spaceChromeOf,
  type SpaceTheme,
} from "../spaceThemeMath";

const at = (degrees: number, radius: number) =>
  fromPolar((degrees * Math.PI) / 180, radius);
const one: SpaceTheme = { ...plainSpaceTheme, points: [at(130, 0.6)], grain: 0.2 };
const three: SpaceTheme = {
  ...plainSpaceTheme,
  points: [at(20, 0.9), at(170, 0.8), at(230, 0.7)],
  intensity: 1,
  grain: 0.8,
};

// Dark, where a card is lifted out of the ground.
const tokensOf = (theme: SpaceTheme) => deriveSpaceChromeTokens(theme, "dark");
const show = (theme: SpaceTheme) =>
  render(
    <SpaceChromeProvider value={spaceChromeOf(tokensOf(theme))}>
      <SpaceChromeFrame data-testid="frame">
        <SpaceThemeGround />
        <SpaceChrome data-testid="sidebar">
          Inbox
          <hr style={{ borderColor: "var(--color-border-primary)" }} />
          <article style={{ background: "var(--comma-chrome-surface)" }}>Today</article>
        </SpaceChrome>
      </SpaceChromeFrame>
    </SpaceChromeProvider>
  );
const element = (id: string) => page.getByTestId(id).element();
const grain = () => getComputedStyle(element("comma-chrome-ground").firstElementChild!);
/** What is seen of the chrome. */
const seen = () => {
  const ground = getComputedStyle(element("comma-chrome-ground"));
  const sidebar = element("sidebar");
  return {
    color: ground.backgroundColor,
    image: ground.backgroundImage,
    grain: grain().opacity,
    ink: getComputedStyle(sidebar).color,
    card: getComputedStyle(sidebar.querySelector("article")!).backgroundColor,
    line: getComputedStyle(sidebar.querySelector("hr")!).borderTopColor,
  };
};
/** Layouts Chromium has made, with any still owed made now. */
async function layouts() {
  void document.body.offsetWidth;
  const { metrics } = (await cdp().send("Performance.getMetrics")) as {
    metrics: { name: string; value: number }[];
  };
  return metrics.find(({ name }) => name === "LayoutCount")!.value;
}

afterEach(() => {
  cleanup();
  vi.restoreAllMocks();
});

describe("a Space's ground", () => {
  // First here: the page keeps the grain it has once drawn.
  it("draws its grain anew where the last one failed", async () => {
    const real = HTMLCanvasElement.prototype.toBlob;
    let drawn: (() => void) | undefined;
    const tile = new Promise<void>((resolve) => (drawn = resolve));
    vi.spyOn(HTMLCanvasElement.prototype, "toBlob")
      .mockImplementationOnce((done) => done(null))
      .mockImplementation(function (this: HTMLCanvasElement, done) {
        real.call(this, (blob) => {
          done(blob);
          drawn?.();
        });
      });
    show(three);
    await act(async () => {});
    expect(grain().backgroundImage).toBe("none");
    cleanup();
    show(three);
    await act(() => tile);
    expect(grain().backgroundImage).toContain("blob:");
  });

  it.each([
    ["one color to three", one, three],
    ["Plain to a color", plainSpaceTheme, one],
    ["three colors to Plain", three, plainSpaceTheme],
  ])("is painted in a drag as React draws it: %s", async (_, from, to) => {
    show(to);
    const wanted = seen();
    cleanup();
    show(from);
    expect(seen()).not.toEqual(wanted);
    await cdp().send("Performance.enable");
    const before = await layouts();
    paintSpaceChrome(element("frame") as HTMLElement, tokensOf(to));
    expect(seen()).toEqual(wanted);
    expect(await layouts()).toBe(before);
  });
});
