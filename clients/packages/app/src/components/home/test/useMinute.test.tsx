import { act, render, screen } from "@comma/test-utils/render";
import { installUiClock } from "@comma/ui/clock";
import { createVirtualUiClock } from "@comma/ui/clock/virtual";
import { afterEach, beforeEach, expect, it } from "vitest";
import { useMinute } from "../useMinute";

let clock: ReturnType<typeof createVirtualUiClock>;
let restore: () => void;
beforeEach(() => {
  clock = createVirtualUiClock({ start: Date.UTC(2026, 0, 1, 9, 0, 20) });
  restore = installUiClock(clock);
});
afterEach(() => restore());

const Time = () => <time>{new Date(useMinute()).toISOString().slice(11, 16)}</time>;
const times = () => screen.getAllByRole("time").map((time) => time.textContent);

it("turns every time shown at once, on one timer that goes with the last of them", () => {
  const view = render(
    <>
      <Time />
      <Time />
      <Time />
    </>
  );
  expect(clock.pending()).toBe(1);
  expect(times()).toEqual(["09:00", "09:00", "09:00"]);
  act(() => clock.advance(40_000));
  expect(times()).toEqual(["09:01", "09:01", "09:01"]);
  act(() => clock.advance(60_000));
  expect(times()).toEqual(["09:02", "09:02", "09:02"]);
  expect(clock.pending()).toBe(1);
  view.unmount();
  expect(clock.pending()).toBe(0);
  // Shown again later, it is the time it is then.
  clock.advance(5 * 60_000);
  render(<Time />);
  expect(times()).toEqual(["09:07"]);
});
