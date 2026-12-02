import { afterEach, describe, expect, it } from "vitest";
import { act, render } from "@comma/test-utils/render";
import { installUiClock } from "../../../clock";
import { createVirtualUiClock } from "../../../clock/virtual";
import { NativeSurfaceSuppressor } from "../NativeSurfaceSuppressor";
import {
  NATIVE_SURFACE_HIDE_TIMEOUT_MS,
  claimNativeSurfaceSuppression,
  isNativeSurfaceHiding,
  isNativeSurfaceSuppressed,
  markNativeSurfaceHidden,
  markNativeSurfaceVisible,
  releaseNativeSurfaceSuppression,
  useNativeSurfaceHiding,
  useNativeSurfaceSuppressed,
} from "../nativeSurfaceSuppression";

afterEach(() => {
  // Claims and visible surfaces are module-level; drop any a test left behind.
  releaseNativeSurfaceSuppression("a");
  releaseNativeSurfaceSuppression("b");
  markNativeSurfaceHidden("surface-a");
  markNativeSurfaceHidden("surface-b");
});

describe("nativeSurfaceSuppression", () => {
  it("is suppressed while any claim is held", () => {
    expect(isNativeSurfaceSuppressed()).toBe(false);
    claimNativeSurfaceSuppression("a");
    claimNativeSurfaceSuppression("b");
    releaseNativeSurfaceSuppression("a");
    expect(isNativeSurfaceSuppressed()).toBe(true);
    releaseNativeSurfaceSuppression("b");
    expect(isNativeSurfaceSuppressed()).toBe(false);
  });

  it("notifies subscribers only when the resolved state flips", () => {
    const seen: boolean[] = [];
    const Probe = () => {
      seen.push(useNativeSurfaceSuppressed());
      return null;
    };
    render(<Probe />);
    expect(seen).toEqual([false]);
    act(() => claimNativeSurfaceSuppression("a"));
    act(() => claimNativeSurfaceSuppression("b")); // no flip, no render
    expect(seen).toEqual([false, true]);
    act(() => releaseNativeSurfaceSuppression("b")); // still held by "a"
    expect(seen).toEqual([false, true]);
    act(() => releaseNativeSurfaceSuppression("a"));
    expect(seen).toEqual([false, true, false]);
  });

  it("NativeSurfaceSuppressor holds a claim for its mount lifetime", () => {
    const view = render(<NativeSurfaceSuppressor />);
    expect(isNativeSurfaceSuppressed()).toBe(true);
    view.unmount();
    expect(isNativeSurfaceSuppressed()).toBe(false);
  });

  it("marks overlays as hiding only while a visible native surface has not yet hidden", () => {
    const seen: boolean[] = [];
    const Probe = () => {
      seen.push(useNativeSurfaceHiding());
      return null;
    };
    render(<Probe />);
    expect(seen).toEqual([false]);
    expect(document.documentElement.dataset.nativeSurfaceHiding).toBeUndefined();

    // No visible native surface -> zero hiding delay.
    act(() => claimNativeSurfaceSuppression("a"));
    expect(isNativeSurfaceHiding()).toBe(false);
    expect(document.documentElement.dataset.nativeSurfaceHiding).toBeUndefined();
    act(() => releaseNativeSurfaceSuppression("a"));

    // Visible native surface -> hiding turns on synchronously and clears once all surfaces hide.
    act(() => {
      markNativeSurfaceVisible("surface-a");
      markNativeSurfaceVisible("surface-b");
    });
    expect(isNativeSurfaceHiding()).toBe(false);

    act(() => claimNativeSurfaceSuppression("a"));
    expect(isNativeSurfaceHiding()).toBe(true);
    expect(document.documentElement.dataset.nativeSurfaceHiding).toBe("true");
    expect(seen).toEqual([false, true]);

    act(() => markNativeSurfaceHidden("surface-a"));
    expect(isNativeSurfaceHiding()).toBe(true);

    act(() => markNativeSurfaceHidden("surface-b"));
    expect(isNativeSurfaceHiding()).toBe(false);
    expect(document.documentElement.dataset.nativeSurfaceHiding).toBeUndefined();
    expect(seen).toEqual([false, true, false]);
  });

  it("fails open if a visible native surface stalls past NATIVE_SURFACE_HIDE_TIMEOUT_MS", () => {
    const clock = createVirtualUiClock({ start: 1_000, frameMs: 16 });
    const restore = installUiClock(clock);
    try {
      markNativeSurfaceVisible("surface-a");
      claimNativeSurfaceSuppression("a");
      expect(isNativeSurfaceHiding()).toBe(true);
      expect(document.documentElement.dataset.nativeSurfaceHiding).toBe("true");

      clock.advance(NATIVE_SURFACE_HIDE_TIMEOUT_MS - 1);
      expect(isNativeSurfaceHiding()).toBe(true);

      clock.advance(1);
      expect(isNativeSurfaceHiding()).toBe(false);
      expect(document.documentElement.dataset.nativeSurfaceHiding).toBeUndefined();

      // Releasing the claim resets the timeout gate for subsequent opens.
      releaseNativeSurfaceSuppression("a");
      claimNativeSurfaceSuppression("a");
      expect(isNativeSurfaceHiding()).toBe(true);
      expect(document.documentElement.dataset.nativeSurfaceHiding).toBe("true");
    } finally {
      releaseNativeSurfaceSuppression("a");
      markNativeSurfaceHidden("surface-a");
      restore();
    }
  });
});
