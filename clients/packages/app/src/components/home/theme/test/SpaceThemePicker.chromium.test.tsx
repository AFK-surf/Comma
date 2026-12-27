import "@comma/app/styles.css";
import { CommaI18nProvider } from "@comma/i18n/react";
import { act, cleanup, render } from "@comma/test-utils/render";
import { installUiClock } from "@comma/ui/clock";
import { createVirtualUiClock } from "@comma/ui/clock/virtual";
import { useState } from "react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { cdp, page, userEvent } from "vitest/browser";

import { SpaceThemePicker } from "../SpaceThemePicker";
import {
  fromPolar,
  plainSpaceTheme,
  spaceThemePresets,
  toPolar,
  wrapRadians,
  type SpaceAppearance,
  type SpaceTheme,
  type SpaceThemePresetName,
} from "../spaceThemeMath";
import { SpaceThemePopover } from "../SpaceThemePopover";

const DEGREE = Math.PI / 180;
const at = (degrees: number, radius: number) => fromPolar(degrees * DEGREE, radius);
const three: SpaceTheme = {
  ...plainSpaceTheme,
  points: [at(20, 0.7), at(170, 0.5), at(230, 0.4)],
};

let clock: ReturnType<typeof createVirtualUiClock>;
let restore: () => void;
beforeEach(() => {
  clock = createVirtualUiClock();
  restore = installUiClock(clock);
});
afterEach(() => {
  cleanup();
  restore();
});

function show(initial: SpaceTheme, systemAppearance: SpaceAppearance = "light") {
  const onChange = vi.fn<(next: SpaceTheme) => void>();
  const onPreview = vi.fn<(next: SpaceTheme) => void>();
  let give: ((next: SpaceTheme) => void) | undefined;
  function Owner() {
    const [value, setValue] = useState(initial);
    give = setValue;
    return (
      <SpaceThemePicker
        onChange={(next) => {
          onChange(next);
          setValue(next);
        }}
        onPreview={onPreview}
        systemAppearance={systemAppearance}
        value={value}
      />
    );
  }
  render(
    <CommaI18nProvider locale="en">
      <Owner />
    </CommaI18nProvider>
  );
  return { onChange, onPreview, give: (next: SpaceTheme) => act(() => give?.(next)) };
}

const named = (role: "slider" | "button", name: string) =>
  page.getByRole(role, { name, exact: true }).element() as HTMLElement;
const middle = (element: Element) => {
  const box = element.getBoundingClientRect();
  return { x: box.x + box.width / 2, y: box.y + box.height / 2 };
};
/** Where a color is drawn on the wheel, from its middle. */
const drawn = (index: number) => {
  const canvas = middle(page.getByRole("group", { name: "Colors" }).element());
  const point = middle(named("slider", `Color ${index}`));
  const [x, y] = [point.x - canvas.x, point.y - canvas.y];
  return { x, y, degrees: Math.atan2(y, x) / DEGREE, radius: Math.hypot(x, y) / 96 };
};
/** What the wheel is drawn on, and the ink over it. */
const ground = () => {
  const canvas = page.getByRole("group", { name: "Colors" }).element();
  const { backgroundColor, color } = getComputedStyle(canvas);
  return { backgroundColor, color };
};
const apart = (a: number, b: number) =>
  Math.abs(wrapRadians((a - b) * DEGREE)) / DEGREE;
const last = <T,>(items: readonly T[]) => items[items.length - 1]!;

const send = (
  target: EventTarget,
  type: string,
  x: number,
  y: number,
  init: PointerEventInit
) =>
  target.dispatchEvent(
    new PointerEvent(type, {
      bubbles: true,
      cancelable: true,
      clientX: x,
      clientY: y,
      pointerId: 7,
      pointerType: "mouse",
      ...init,
    })
  );

/** A mouse held down on `element`: each `to` is a move and the frame that follows it. */
function press(element: Element, from = middle(element), init: PointerEventInit = {}) {
  act(() => void send(element, "pointerdown", from.x, from.y, init));
  return {
    to(x: number, y: number, more = init) {
      act(() => {
        send(window, "pointermove", x, y, more);
        clock.advanceFrames(1);
      });
    },
    up(x: number, y: number) {
      act(() => void send(window, "pointerup", x, y, init));
    },
  };
}
const rest = () => act(() => clock.advance(1000));

/** Layouts Chromium has made, with any still owed made now. */
async function layouts() {
  void document.body.offsetWidth;
  const { metrics } = (await cdp().send("Performance.getMetrics")) as {
    metrics: { name: string; value: number }[];
  };
  return metrics.find(({ name }) => name === "LayoutCount")!.value;
}

describe("the colors", () => {
  it("turn together round the wheel's middle, whichever is held", () => {
    for (const heldAt of [1, 2, 3]) {
      show(three);
      const before = [1, 2, 3].map(drawn);
      const canvas = middle(page.getByRole("group", { name: "Colors" }).element());
      const from = before[heldAt - 1]!;
      const pointer = press(named("slider", `Color ${heldAt}`));
      for (let turned = 3; turned <= 90; turned += 3) {
        const angle = (from.degrees + turned) * DEGREE;
        pointer.to(
          canvas.x + from.radius * 96 * Math.cos(angle),
          canvas.y + from.radius * 96 * Math.sin(angle)
        );
        [1, 2, 3].forEach((index) => {
          const now = drawn(index);
          expect(apart(now.degrees, before[index - 1]!.degrees + turned)).toBeLessThan(
            0.2
          );
          expect(now.radius).toBeCloseTo(before[index - 1]!.radius, 2);
        });
      }
      cleanup();
    }
  });

  it("are previewed at each frame, kept once, and never lay the page out", async () => {
    const { onChange, onPreview } = show(three);
    await cdp().send("Performance.enable");
    rest();
    const canvas = middle(page.getByRole("group", { name: "Colors" }).element());
    const pointer = press(named("slider", "Color 1"));
    const before = await layouts();
    for (let frame = 1; frame <= 30; frame += 1) {
      const angle = (20 + frame * 6) * DEGREE;
      const radius = 96 * (0.7 - frame / 100);
      pointer.to(
        canvas.x + radius * Math.cos(angle),
        canvas.y + radius * Math.sin(angle)
      );
      void document.body.offsetWidth;
    }
    expect(await layouts()).toBe(before);
    expect(onPreview).toHaveBeenCalledTimes(30);
    expect(onChange).not.toHaveBeenCalled();
    pointer.up(canvas.x, canvas.y + 40);
    expect(onChange).toHaveBeenCalledTimes(1);
    expect(last(onChange.mock.calls)[0].points).toEqual(
      last(onPreview.mock.calls)[0].points
    );
  });

  it("stay on the wheel for a pointer far outside, and let go out there", () => {
    const { onChange } = show(three);
    const pointer = press(named("slider", "Color 1"));
    pointer.to(-4000, 90);
    pointer.to(5000, 9000);
    [1, 2, 3].forEach((index) => expect(drawn(index).radius).toBeLessThan(1.001));
    expect(drawn(1).radius).toBeCloseTo(1, 2);
    pointer.up(5000, 9000);
    const placed = drawn(1);
    pointer.to(10, 10);
    expect(drawn(1)).toEqual(placed);
    expect(onChange).toHaveBeenCalledTimes(1);
  });

  it("are kept by a real mouse that lets go, once", async () => {
    const { onChange, onPreview } = show(three);
    await userEvent.dragAndDrop(
      named("slider", "Color 1"),
      page.getByRole("group", { name: "Colors" }).element(),
      { targetPosition: { x: 40, y: 160 } }
    );
    expect(onChange).toHaveBeenCalledTimes(1);
    expect(last(onPreview.mock.calls)[0]).toEqual(last(onChange.mock.calls)[0]);
    rest();
    expect(drawn(1).x).toBeLessThan(-40);
  });

  it.each([
    ["Escape", () => userEvent.keyboard("{Escape}")],
    ["pointercancel", () => act(() => void send(window, "pointercancel", 0, 0, {}))],
    [
      "a pointer taken by another",
      () =>
        act(() => {
          const canvas = page.getByRole("group", { name: "Colors" }).element();
          send(canvas, "lostpointercapture", 0, 0, {});
        }),
    ],
    [
      "a window that is left",
      () => act(() => void window.dispatchEvent(new FocusEvent("blur"))),
    ],
  ])(
    "go back where they were on %s, and the pointer moves them no more",
    async (_, giveUp) => {
      const { onChange, onPreview } = show(three);
      rest();
      const before = [1, 2, 3].map(drawn);
      const from = middle(named("slider", "Color 1"));
      const pointer = press(named("slider", "Color 1"));
      pointer.to(from.x - 60, from.y + 60);
      expect(last(onPreview.mock.calls)[0]).not.toEqual(three);
      await giveUp();
      expect(last(onPreview.mock.calls)[0]).toEqual(three);
      const previews = onPreview.mock.calls.length;
      pointer.to(from.x - 90, from.y + 90);
      pointer.up(from.x - 90, from.y + 90);
      rest();
      expect([1, 2, 3].map(drawn)).toEqual(before);
      expect(onPreview).toHaveBeenCalledTimes(previews);
      expect(onChange).not.toHaveBeenCalled();
      // The next drag is a new one, and is kept.
      const next = press(named("slider", "Color 1"));
      next.to(from.x - 60, from.y + 60);
      next.up(from.x - 60, from.y + 60);
      expect(onChange).toHaveBeenCalledTimes(1);
    }
  );

  it("go back to what came from outside, and Plain to no color", async () => {
    const { give, onChange, onPreview } = show(three);
    const from = middle(named("slider", "Color 1"));
    const pointer = press(named("slider", "Color 1"));
    pointer.to(from.x - 60, from.y + 60);
    const outside = { ...three, points: [at(200, 0.7)] };
    give(outside);
    await userEvent.keyboard("{Escape}");
    pointer.up(from.x - 60, from.y + 60);
    rest();
    expect(last(onPreview.mock.calls)[0]).toEqual(outside);
    expect(apart(drawn(1).degrees, 200)).toBeLessThan(0.2);
    expect(onChange).not.toHaveBeenCalled();
    cleanup();

    const plain = show(plainSpaceTheme);
    const canvas = page.getByRole("group", { name: "Colors" }).element();
    const { x, y } = middle(canvas);
    const second = press(canvas, { x: x + 40, y });
    expect(last(plain.onPreview.mock.calls)[0].points).toHaveLength(1);
    await userEvent.keyboard("{Escape}");
    second.up(x + 40, y);
    expect(last(plain.onPreview.mock.calls)[0]).toEqual(plainSpaceTheme);
    expect(plain.onChange).not.toHaveBeenCalled();
  });

  it("take no key while they are held", async () => {
    const { onChange } = show(three);
    const from = middle(named("slider", "Color 1"));
    const pointer = press(named("slider", "Color 1"));
    pointer.to(from.x - 60, from.y + 60);
    await userEvent.keyboard("{ArrowRight}");
    await userEvent.keyboard("{Escape}");
    pointer.up(from.x - 60, from.y + 60);
    expect(onChange).not.toHaveBeenCalled();
  });

  it("move one at a time with Alt held, from the middle of a drag too", () => {
    show(three);
    const [, second, third] = [1, 2, 3].map(drawn);
    const from = middle(named("slider", "Color 1"));
    const pointer = press(named("slider", "Color 1"), from, { altKey: true });
    pointer.to(from.x - 30, from.y + 40, { altKey: true });
    expect(drawn(2)).toEqual(second);
    expect(drawn(3)).toEqual(third);
    expect(drawn(1).x).not.toBeCloseTo(0, 0);
    pointer.to(from.x - 60, from.y + 60, { altKey: false });
    expect(Math.hypot(drawn(2).x - second!.x, drawn(2).y - second!.y)).toBeGreaterThan(
      4
    );
  });

  it("come to a press on the open wheel", () => {
    const { onChange } = show({ ...three, points: [at(20, 0.7)] });
    const canvas = middle(page.getByRole("group", { name: "Colors" }).element());
    const pointer = press(page.getByRole("group", { name: "Colors" }).element(), {
      x: canvas.x - 48,
      y: canvas.y,
    });
    pointer.up(canvas.x - 48, canvas.y);
    expect(onChange).toHaveBeenCalledTimes(1);
    // Not there at once: it runs there.
    expect(drawn(1).x).toBeGreaterThan(-47);
    rest();
    expect(drawn(1).x).toBeCloseTo(-48, 1);
    expect(drawn(1).y).toBeCloseTo(0, 1);
  });

  it("move by the arrow keys, together, and one by one with Alt", async () => {
    const { onChange } = show(three);
    named("slider", "Color 1").focus();
    await userEvent.keyboard("{ArrowRight}");
    const turned = last(onChange.mock.calls)[0].points.map(
      (point) => toPolar(point.x, point.y).angle / DEGREE
    );
    expect(apart(turned[0]!, 23)).toBeLessThan(1e-6);
    expect(apart(turned[1]!, 173)).toBeLessThan(1e-6);
    expect(apart(turned[2]!, 233)).toBeLessThan(1e-6);
    await userEvent.keyboard("{Alt>}{ArrowDown}{/Alt}");
    const { points } = last(onChange.mock.calls)[0];
    expect(toPolar(points[0]!.x, points[0]!.y).radius).toBeCloseTo(0.67, 6);
    expect(toPolar(points[1]!.x, points[1]!.y).radius).toBeCloseTo(0.5, 6);
  });

  it("leave the system's own keys alone, as the amounts do", async () => {
    const { onChange } = show(three);
    for (const [name, keys] of [
      ["Color 1", "{Control>}{ArrowRight}{/Control}"],
      ["Color 1", "{Meta>}{ArrowLeft}{/Meta}"],
      ["Color 3", "{Meta>}{Backspace}{/Meta}"],
      ["Intensity", "{Control>}{ArrowRight}{/Control}"],
      ["Grain", "{Meta>}{ArrowRight}{/Meta}"],
    ] as const) {
      named("slider", name).focus();
      await userEvent.keyboard(keys);
    }
    expect(onChange).not.toHaveBeenCalled();
  });

  it("are one to three, by the buttons and by Delete", async () => {
    show({ ...three, points: [at(20, 0.7)] });
    expect(named("button", "Remove a color")).toBeDisabled();
    await userEvent.click(named("button", "Add a color"));
    await userEvent.click(named("button", "Add a color"));
    rest();
    expect(page.getByRole("slider", { name: /^Color \d/ }).elements()).toHaveLength(3);
    expect(apart(drawn(2).degrees, 170)).toBeLessThan(0.2);
    expect(named("button", "Add a color")).toBeDisabled();
    named("slider", "Color 3").focus();
    await userEvent.keyboard("{Delete}");
    expect(document.activeElement).toBe(named("slider", "Color 2"));
    expect(page.getByRole("slider", { name: /^Color \d/ }).elements()).toHaveLength(2);
  });

  it("run to a theme that comes from outside, and tell no one", () => {
    const { give, onChange } = show(three);
    const from = drawn(1);
    give({ ...three, points: [at(200, 0.7), three.points[1]!, three.points[2]!] });
    expect(drawn(1).x).toBeCloseTo(from.x, 0);
    rest();
    expect(apart(drawn(1).degrees, 200)).toBeLessThan(0.2);
    expect(onChange).not.toHaveBeenCalled();
  });

  it("take what came from outside in a drag that comes to nothing", () => {
    const { give, onChange, onPreview } = show({ ...three, grain: 0.5 });
    const outside = {
      ...three,
      grain: 0.5,
      points: [at(200, 0.7), three.points[1]!, three.points[2]!],
    };
    const slider = named("slider", "Grain");
    const { left, top } = slider.getBoundingClientRect();
    const pointer = press(slider, { x: left + 144, y: top + 16 });
    pointer.to(left + 200, top + 16);
    give(outside);
    expect(apart(drawn(1).degrees, 20)).toBeLessThan(0.2);
    pointer.to(left + 144, top + 16);
    pointer.up(left + 144, top + 16);
    rest();
    expect(apart(drawn(1).degrees, 200)).toBeLessThan(0.2);
    expect(last(onPreview.mock.calls)[0]).toEqual(outside);
    expect(onChange).not.toHaveBeenCalled();
  });
});

/** How far the dot at `x`, `y` of the field is from gray, 0 to 255. */
const colorAt = (x: number, y: number) => {
  const canvas = page
    .getByRole("group", { name: "Colors" })
    .element()
    .querySelector("canvas")!;
  const scale = canvas.width / 288;
  const { data } = canvas
    .getContext("2d")!
    .getImageData(Math.round(x * scale), Math.round(y * scale), 1, 1);
  const [red, green, blue] = data as unknown as [number, number, number];
  return Math.max(red, green, blue) - Math.min(red, green, blue);
};

describe("the dots", () => {
  const left = [72, 116] as const;
  const right = [216, 116] as const;
  const one = { ...three, points: [at(180, 0.75)] };

  it("take the color of what is near them, and none in Plain", async () => {
    show(one);
    expect(colorAt(...left)).toBeGreaterThan(60);
    expect(colorAt(...right)).toBeLessThan(12);
    await userEvent.click(named("button", "Plain"));
    rest();
    expect(colorAt(...left)).toBeLessThan(12);
  });

  it("run a little behind a color that is dragged, and come to rest round it", () => {
    show(one);
    const canvas = middle(page.getByRole("group", { name: "Colors" }).element());
    const pointer = press(named("slider", "Color 1"));
    pointer.to(canvas.x + 72, canvas.y);
    expect(drawn(1).x).toBeCloseTo(72, 1);
    expect(colorAt(...left)).toBeGreaterThan(60);
    expect(colorAt(...right)).toBeLessThan(12);
    rest();
    expect(colorAt(...left)).toBeLessThan(12);
    expect(colorAt(...right)).toBeGreaterThan(60);
    pointer.up(canvas.x + 72, canvas.y);
  });
});

/** The percentage as it is seen: each digit's roll shows one line of ten. */
const percentBeside = (slider: Element) =>
  [...slider.firstElementChild!.lastElementChild!.children]
    .slice(0, 3)
    .map((place) => {
      const roll = place.firstElementChild as HTMLElement;
      if (getComputedStyle(roll).visibility === "hidden") return "";
      const up = place.getBoundingClientRect().top - roll.getBoundingClientRect().top;
      return roll.textContent!.split("\n")[Math.round(up / 20)];
    })
    .join("");

/** Where the fill ends and the bar stands, from the row's start as it is laid out. */
const seen = (slider: Element) => {
  const { left } = slider.getBoundingClientRect();
  const row = slider.firstElementChild!;
  const [fill, bar] = row.children as unknown as [Element, Element];
  return {
    pull: row.getBoundingClientRect().left - left,
    fill: fill.getBoundingClientRect().right - left,
    bar: bar.getBoundingClientRect().left - left,
  };
};
const barOpacity = (slider: Element) => {
  for (const animation of slider.getAnimations({ subtree: true })) animation.finish();
  const bar = slider.firstElementChild!.children[1]!;
  return Number(getComputedStyle(bar, "::before").opacity);
};

describe("an amount", () => {
  it.each(["Intensity", "Grain"] as const)(
    "%s is where the pointer is in its row, gives a little past its end and comes back",
    async (name) => {
      const kind = name === "Grain" ? "grain" : "intensity";
      const { onChange, onPreview } = show({ ...three, [kind]: 0 });
      const slider = named("slider", name);
      const { left, top } = slider.getBoundingClientRect();
      expect(seen(slider)).toEqual({ pull: 0, fill: 0, bar: 5 });
      await cdp().send("Performance.enable");
      const pointer = press(slider, { x: left + 8, y: top + 16 });
      const before = await layouts();
      pointer.to(left + 144, top + 16);
      expect(last(onPreview.mock.calls)[0][kind]).toBeCloseTo(0.5, 6);
      expect(percentBeside(slider)).toBe("50");
      // Not there at once: it runs there, and is under the pointer from then on.
      expect(seen(slider).fill).toBeLessThan(40);
      rest();
      expect(seen(slider).fill).toBeCloseTo(144, 1);
      expect(seen(slider).bar).toBeCloseTo(135, 1);
      pointer.to(left + 23, top + 16);
      expect(seen(slider).fill).toBeCloseTo(23, 1);
      expect(percentBeside(slider)).toBe("8");
      pointer.to(left + 900, top - 300);
      expect(last(onPreview.mock.calls)[0][kind]).toBe(1);
      expect(percentBeside(slider)).toBe("100");
      expect(seen(slider).pull).toBeGreaterThan(2);
      expect(seen(slider).pull).toBeLessThanOrEqual(4);
      expect(await layouts()).toBe(before);
      pointer.up(left + 900, top - 300);
      rest();
      expect(seen(slider)).toEqual({ pull: 0, fill: 288, bar: 279 });
      expect(last(onChange.mock.calls)[0][kind]).toBe(1);
    }
  );

  it("runs to a click, and to a whole tenth near it, when the pointer lets go", () => {
    const { onChange } = show({ ...three, grain: 0 });
    const slider = named("slider", "Grain");
    const { left, top } = slider.getBoundingClientRect();
    const click = (x: number) => {
      const pointer = press(slider, { x: left + x, y: top + 16 });
      pointer.to(left + x + 3, top + 13);
      expect(seen(slider).fill).toBeCloseTo(from, 1);
      pointer.up(left + x + 3, top + 13);
      expect(seen(slider).fill).toBeCloseTo(from, 1);
      rest();
      from = seen(slider).fill;
    };
    let from = 0;
    click(208);
    expect(last(onChange.mock.calls)[0].grain).toBe(0.7);
    expect(from).toBeCloseTo(201.6, 1);
    click(101);
    expect(last(onChange.mock.calls)[0].grain).toBeCloseTo(101 / 288, 6);
    expect(onChange).toHaveBeenCalledTimes(2);
  });

  it("takes no tenth in a drag, and no click from a press that is taken away", () => {
    const { onChange } = show({ ...three, grain: 0 });
    const slider = named("slider", "Grain");
    const { left, top } = slider.getBoundingClientRect();
    const pointer = press(slider, { x: left + 100, y: top + 16 });
    pointer.to(left + 145, top + 16);
    pointer.up(left + 145, top + 16);
    expect(last(onChange.mock.calls)[0].grain).toBeCloseTo(145 / 288, 6);
    press(slider, { x: left + 20, y: top + 16 });
    act(() => void send(window, "pointercancel", left + 20, top + 16, {}));
    expect(onChange).toHaveBeenCalledTimes(1);
  });

  it.each([
    ["Escape", () => userEvent.keyboard("{Escape}")],
    ["pointercancel", () => act(() => void send(window, "pointercancel", 0, 0, {}))],
  ])("goes back where it was on %s", async (_, giveUp) => {
    const { onChange, onPreview } = show({ ...three, grain: 0.25 });
    const slider = named("slider", "Grain");
    const { left, top } = slider.getBoundingClientRect();
    const pointer = press(slider, { x: left + 100, y: top + 16 });
    pointer.to(left + 900, top + 16);
    expect(last(onPreview.mock.calls)[0].grain).toBe(1);
    await giveUp();
    pointer.up(left + 900, top + 16);
    rest();
    expect(last(onPreview.mock.calls)[0].grain).toBe(0.25);
    expect(seen(slider)).toEqual({ pull: 0, fill: 72, bar: 63 });
    expect(percentBeside(slider)).toBe("25");
    expect(onChange).not.toHaveBeenCalled();
  });

  it("shows its bar while it is held, and faintly where a word is", () => {
    show({ ...three, grain: 0.5 });
    const slider = named("slider", "Grain");
    const { left, top } = slider.getBoundingClientRect();
    expect(barOpacity(slider)).toBe(0);
    // React hears of a pointer that enters by the one before `pointerover`.
    act(() => void send(slider, "pointerover", left + 144, top + 16, {}));
    const pointer = press(slider, { x: left + 144, y: top + 16 });
    expect(barOpacity(slider)).toBeCloseTo(0.9, 3);
    for (const [x, opacity] of [
      [40, 0.1],
      [100, 0.9],
      [255, 0.1],
    ] as const) {
      pointer.to(left + x, top + 16);
      rest();
      expect(barOpacity(slider)).toBeCloseTo(opacity, 3);
    }
    pointer.up(left + 255, top + 16);
    expect(barOpacity(slider)).toBe(0);
  });

  it("keeps its bar off the words for a pointer that was there before it", () => {
    show({ ...three, grain: 0.5 });
    const slider = named("slider", "Grain");
    const { left, top } = slider.getBoundingClientRect();
    const pointer = press(slider, { x: left + 144, y: top + 16 });
    pointer.to(left + 40, top + 16);
    rest();
    expect(barOpacity(slider)).toBeCloseTo(0.1, 3);
    pointer.up(left + 40, top + 16);
  });

  it("moves by the keys and stops at its ends", async () => {
    const { onChange } = show({ ...three, intensity: 0.5 });
    const slider = named("slider", "Intensity");
    slider.focus();
    await userEvent.keyboard("{ArrowRight}");
    expect(slider).toHaveAttribute("aria-valuetext", "52%");
    await userEvent.keyboard("{End}{ArrowRight}");
    expect(slider).toHaveAttribute("aria-valuetext", "100%");
    expect(onChange).toHaveBeenCalledTimes(2);
  });
});

/** How light the panel's text is, from 0 to 1. */
const inkLightness = () => {
  const context = document.createElement("canvas").getContext("2d")!;
  context.fillStyle = getComputedStyle(
    page.getByRole("group", { name: "Space theme" }).element()
  ).color;
  context.fillRect(0, 0, 1, 1);
  return context.getImageData(0, 0, 1, 1).data[1]! / 255;
};

/** The name at the panel's head, as it is seen. */
const shownName = () =>
  ["Dusk", "Plain", "Custom"].filter((name) =>
    page
      .getByText(name, { exact: true })
      .elements()
      .some((element) => getComputedStyle(element).opacity === "1")
  );

/** A preset's place, on a page not shown as well. */
const swatch = (name: string) =>
  page
    .getByRole("button", { name, exact: true, includeHidden: true })
    .element()
    .getBoundingClientRect();
const canFocus = (name: string) => {
  const button = page
    .getByRole("button", { name, exact: true, includeHidden: true })
    .element() as HTMLElement;
  button.focus();
  return document.activeElement === button;
};
const colors = (name: SpaceThemePresetName): SpaceTheme => ({
  ...plainSpaceTheme,
  points: spaceThemePresets.find((preset) => preset.name === name)!.points,
});

describe("the presets", () => {
  /** How far the pages are drawn from the first one's place. */
  const turned = () => {
    const row = page.getByRole("group", { name: "Color presets" }).element();
    return Math.round(row.getBoundingClientRect().x - swatch("Plain").x) + 23;
  };
  /** A trackpad's sideways moves, one a frame. The browser's own scroll is kept off. */
  const swipe = (...moves: number[]) => {
    for (const deltaX of moves)
      act(() => {
        const event = new WheelEvent("wheel", {
          bubbles: true,
          cancelable: true,
          deltaX,
        });
        page
          .getByRole("group", { name: "Color presets" })
          .element()
          .dispatchEvent(event);
        expect(event.defaultPrevented).toBe(true);
        clock.advanceFrames(1);
      });
  };
  it("come nine at a time, and only those shown take the focus", async () => {
    show(plainSpaceTheme);
    expect(turned()).toBe(0);
    expect([canFocus("Sage"), canFocus("Midnight")]).toEqual([true, false]);
    expect(named("button", "Previous presets")).toBeDisabled();
    named("button", "More presets").focus();
    await userEvent.keyboard("{Enter}");
    // The arrow is off now, and the other one has the focus.
    expect(named("button", "More presets")).toBeDisabled();
    expect(document.activeElement).toBe(named("button", "Previous presets"));
    rest();
    expect(turned()).toBe(240);
    expect([canFocus("Sage"), canFocus("Midnight")]).toEqual([false, true]);
  });

  it("turn back from where they are, without a jump", async () => {
    show(plainSpaceTheme);
    await userEvent.click(named("button", "More presets"));
    act(() => clock.advanceFrames(6));
    const between = turned();
    expect(between).toBeGreaterThan(20);
    expect(between).toBeLessThan(220);
    await userEvent.click(named("button", "Previous presets"));
    // Still on its way there, slower and slower.
    expect(turned()).toBe(between);
    act(() => clock.advanceFrames(1));
    expect(turned()).toBeGreaterThan(between);
    rest();
    expect(turned()).toBe(0);
  });

  it("follow a trackpad, and settle on the nearest page", () => {
    show(plainSpaceTheme);
    swipe(...Array<number>(50).fill(2));
    expect(turned()).toBe(100);
    rest();
    expect(turned()).toBe(0);
    swipe(...Array<number>(70).fill(2));
    expect(turned()).toBe(140);
    rest();
    expect(turned()).toBe(240);
    expect(canFocus("Midnight")).toBe(true);
  });

  it("turn at a flick, however short, and go on as fast as it went", () => {
    show(plainSpaceTheme);
    // The fingers leave it at the fourth, and the system runs it out.
    swipe(8, 16, 16, 7);
    const before = turned();
    expect(before).toBeLessThan(90);
    act(() => clock.advanceFrames(1));
    expect(turned() - before).toBeGreaterThan(7);
    swipe(6, 5, 4, 3, 2, 1);
    rest();
    expect(turned()).toBe(240);
    // One with no run-out at all.
    swipe(-16, -16, -16);
    rest();
    expect(turned()).toBe(0);
  });

  it("never pass the page they are thrown to, nor go farther out from past an end", () => {
    show(plainSpaceTheme);
    const run = () =>
      Array.from({ length: 40 }, () => {
        act(() => clock.advanceFrames(1));
        return turned();
      });
    swipe(40, 80, 80, 30);
    expect(Math.max(...run())).toBe(240);
    // Fast, and past the end when the fingers leave it.
    swipe(-60, -120, -120);
    const out = turned();
    expect(out).toBeLessThan(0);
    swipe(-40);
    expect(Math.min(...run())).toBeGreaterThanOrEqual(out);
    rest();
    expect(turned()).toBe(0);
  });

  it("give a little past an end, and are not held there by a swipe's run-out", () => {
    show(plainSpaceTheme);
    swipe(-200, -200, -200);
    expect(turned()).toBeLessThan(-8);
    expect(turned()).toBeGreaterThanOrEqual(-16);
    swipe(...Array.from({ length: 40 }, (_, index) => -90 + index * 2));
    expect(turned()).toBe(0);
    // Fingers that turn back have them at once.
    swipe(60);
    expect(turned()).toBe(60);
  });

  it("open at the one in use, go to one from outside, and stay for a color of one's own", async () => {
    const { give } = show(colors("dusk"));
    expect(turned()).toBe(240);
    give(colors("sage"));
    rest();
    expect(turned()).toBe(0);
    await userEvent.click(named("button", "More presets"));
    give(three);
    rest();
    expect(turned()).toBe(240);
  });
});

/** What the system says of motion: `reduce`, or nothing. */
const motion = (value: string) =>
  cdp().send("Emulation.setEmulatedMedia", {
    features: [{ name: "prefers-reduced-motion", value }],
  });

describe("the panel", () => {
  it("is light or dark as the Space is, and as the system for auto", async () => {
    const { onChange } = show(three, "dark");
    expect(inkLightness()).toBeGreaterThan(0.85);
    await userEvent.click(named("button", "Light"));
    rest();
    expect(last(onChange.mock.calls)[0].mode).toBe("light");
    expect(inkLightness()).toBeLessThan(0.2);
  });

  it("takes a preset whole, names it, and goes back to Plain", async () => {
    const { onChange } = show({ ...three, mode: "dark", grain: 0.9, intensity: 1 });
    expect(shownName()).toEqual(["Custom"]);
    await userEvent.click(named("button", "More presets"));
    rest();
    await userEvent.click(named("button", "Dusk"));
    rest();
    expect(named("button", "Dusk")).toHaveAttribute("aria-pressed", "true");
    expect(shownName()).toEqual(["Dusk"]);
    const dusk = last(onChange.mock.calls)[0];
    expect(dusk).toMatchObject({ mode: "dark", grain: 0.2, intensity: 0.4 });
    expect(dusk.points).toHaveLength(3);
    // Left as soon as a color moves, before it is let go.
    const from = middle(named("slider", "Color 1"));
    const pointer = press(named("slider", "Color 1"));
    pointer.to(from.x + 20, from.y);
    expect(onChange).toHaveBeenCalledTimes(1);
    expect(shownName()).toEqual(["Custom"]);
    pointer.up(from.x + 20, from.y);
    await userEvent.click(named("button", "Previous presets"));
    rest();
    await userEvent.click(named("button", "Plain"));
    rest();
    expect(last(onChange.mock.calls)[0].points).toEqual([]);
    expect(shownName()).toEqual(["Plain"]);
  });

  it("leaves the intensity alone while there is no color for it", async () => {
    const { onChange } = show(plainSpaceTheme);
    const slider = named("slider", "Intensity");
    expect(slider).toHaveAttribute("aria-disabled", "true");
    expect(slider.tabIndex).toBe(-1);
    const { left, top } = slider.getBoundingClientRect();
    press(slider, { x: left + 150, y: top + 12 }).up(left + 150, top + 12);
    expect(onChange).not.toHaveBeenCalled();
    await userEvent.click(named("button", "Add a color"));
    expect(slider).not.toHaveAttribute("aria-disabled");
    press(slider, { x: left + 284, y: top + 12 }).up(left + 284, top + 12);
    expect(last(onChange.mock.calls)[0].intensity).toBe(1);
  });

  it("fades and grows nothing for who wants less motion", async () => {
    show(three);
    await motion("reduce");
    try {
      for (const control of [
        named("slider", "Color 1"),
        named("slider", "Intensity"),
        named("button", "More presets"),
        named("button", "Plain"),
      ])
        for (const element of [control, ...control.querySelectorAll("*")])
          for (const part of [undefined, "::before"])
            expect(getComputedStyle(element, part).transitionDuration).toBe("0s");
    } finally {
      await motion("");
    }
  });

  it("keeps Plain in Comma's gray in an app of another hue", () => {
    const root = document.documentElement;
    const app = { "--comma-theme-h": "263deg", "--comma-theme-c": "0.04" };
    show(plainSpaceTheme);
    const own = ground();
    for (const [name, value] of Object.entries(app))
      root.style.setProperty(name, value);
    try {
      expect(ground()).toEqual(own);
    } finally {
      for (const name of Object.keys(app)) root.style.removeProperty(name);
    }
  });

  it("gives Plain a color where the wheel is pressed", () => {
    const { onChange } = show(plainSpaceTheme);
    const canvas = page.getByRole("group", { name: "Colors" }).element();
    const { x, y } = middle(canvas);
    press(canvas, { x: x + 48, y }).up(x + 48, y);
    expect(last(onChange.mock.calls)[0].points).toEqual([{ x: 0.75, y: 0.5 }]);
    rest();
    expect(drawn(1).x).toBeCloseTo(48, 1);
  });
});

/** To the end of its fade, and what React Aria does after it. */
const gone = (dialog: Element) =>
  act(async () => {
    await Promise.all(
      document.getAnimations().map((animation) => {
        animation.finish();
        return animation.finished;
      })
    );
    while (dialog.isConnected) await new Promise(requestAnimationFrame);
    await new Promise(requestAnimationFrame);
    await new Promise(requestAnimationFrame);
  });

describe("the popover", () => {
  function open(anchor: { x: number; y: number }, sidebarWidth: number) {
    const onClose = vi.fn();
    render(
      <CommaI18nProvider locale="en">
        <div data-testid="sidebar" style={{ width: sidebarWidth, height: 200 }} />
      </CommaI18nProvider>
    );
    render(
      <CommaI18nProvider locale="en">
        <SpaceThemePopover
          anchor={anchor}
          onChange={() => {}}
          onClose={onClose}
          sidebar={page.getByTestId("sidebar").element()}
          systemAppearance="light"
          value={three}
        />
      </CommaI18nProvider>
    );
    for (const animation of document.getAnimations()) animation.finish();
    const box = page
      .getByRole("dialog", { name: "Space theme" })
      .element()
      .getBoundingClientRect();
    return { onClose, box };
  }

  it("opens beside the sidebar, level with the pointer, wholly in the window", async () => {
    await page.viewport(1200, 800);
    const { box } = open({ x: 90, y: 400 }, 380);
    expect([box.left, box.top, box.width, box.height]).toEqual([392, 197, 304, 406]);
    cleanup();
    // From the Space indicator, at the window's foot.
    expect(open({ x: 190, y: 780 }, 380).box.bottom).toBe(792);
  });

  it("follows the window, comes over a sidebar that fills it, and shuts on Escape", async () => {
    await page.viewport(1200, 800);
    const { onClose } = open({ x: 300, y: 400 }, 380);
    await act(async () => {
      const resized = new Promise((done) =>
        window.addEventListener("resize", done, { once: true })
      );
      await page.viewport(640, 600);
      await resized;
    });
    const box = page.getByRole("dialog").element().getBoundingClientRect();
    expect(box.right).toBeLessThanOrEqual(632);
    expect(box.bottom).toBe(592);
    named("slider", "Color 1").focus();
    await userEvent.keyboard("{Escape}");
    expect(onClose).toHaveBeenCalled();
  });

  describe("on its way out", () => {
    const root = document.documentElement;
    const slow = "--motion-duration-menu-exit";
    afterEach(() => root.style.removeProperty(slow));

    async function openByKey() {
      const onChange = vi.fn<(next: SpaceTheme) => void>();
      const onPreview = vi.fn<(next: SpaceTheme) => void>();
      let shut: (() => void) | undefined;
      function Owner() {
        const [anchor, setAnchor] = useState<{ x: number; y: number } | null>(null);
        shut = () => setAnchor(null);
        return (
          <>
            <button onClick={() => setAnchor({ x: 90, y: 400 })}>Choose a theme</button>
            <div
              data-testid="outside"
              style={{ position: "fixed", right: 0, top: 0, width: 200, height: 200 }}
            />
            <input
              aria-label="Reply"
              style={{ position: "fixed", right: 0, bottom: 0 }}
            />
            <SpaceThemePopover
              anchor={anchor}
              onChange={onChange}
              onClose={() => setAnchor(null)}
              onPreview={onPreview}
              sidebar={null}
              systemAppearance="light"
              value={three}
            />
          </>
        );
      }
      await page.viewport(1200, 800);
      render(
        <CommaI18nProvider locale="en">
          <Owner />
        </CommaI18nProvider>
      );
      const opener = named("button", "Choose a theme");
      opener.focus();
      await userEvent.keyboard("{Enter}");
      const dialog = page.getByRole("dialog", { name: "Space theme" }).element();
      for (const animation of document.getAnimations()) animation.finish();
      return { onChange, onPreview, opener, dialog, shut: () => act(() => shut?.()) };
    }
    it.each(["Escape", "its owner"])(
      "keeps nothing of a drag that %s shuts it in",
      async (by) => {
        const { onChange, onPreview, dialog, shut } = await openByKey();
        root.style.setProperty(slow, "20s");
        const from = middle(named("slider", "Color 1"));
        const pointer = press(named("slider", "Color 1"));
        pointer.to(from.x - 60, from.y + 60);
        expect(last(onPreview.mock.calls)[0]).not.toEqual(three);
        if (by === "Escape") await userEvent.keyboard("{Escape}");
        else shut();
        expect(dialog.isConnected).toBe(true);
        pointer.to(from.x - 90, from.y + 90);
        pointer.up(from.x - 90, from.y + 90);
        await gone(dialog);
        expect(last(onPreview.mock.calls)[0]).toEqual(three);
        expect(onChange).not.toHaveBeenCalled();
      }
    );

    it("takes no press and no key, and gives the focus back to what opened it", async () => {
      const { onChange, opener, dialog } = await openByKey();
      const intensity = named("slider", "Intensity");
      const { x, y } = middle(intensity);
      intensity.focus();
      root.style.setProperty(slow, "20s");
      await userEvent.keyboard("{Escape}");
      expect(dialog.isConnected).toBe(true);
      expect(dialog.contains(document.elementFromPoint(x, y))).toBe(false);
      await userEvent.keyboard("{ArrowRight}");
      expect(onChange).not.toHaveBeenCalled();
      await gone(dialog);
      expect(document.activeElement).toBe(opener);
      expect(opener.matches(":focus-visible")).toBe(true);
    });

    it("leaves the focus with a control pressed outside, and shows no ring for a bare press", async () => {
      const first = await openByKey();
      named("slider", "Intensity").focus();
      await page.getByRole("textbox").click();
      await gone(first.dialog);
      expect(document.activeElement).toBe(page.getByRole("textbox").element());
      cleanup();

      const second = await openByKey();
      named("slider", "Intensity").focus();
      await page.getByTestId("outside").click();
      await gone(second.dialog);
      expect(second.opener.matches(":focus-visible")).toBe(false);
    });
  });
});
