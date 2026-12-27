/* eslint-disable unicorn/require-post-message-target-origin -- Messages target a MessagePort, not a Window. */
import { stubProperty } from "@comma/test-utils/stub-property";
import { afterEach, describe, expect, it, vi } from "vitest";
import { cardIconNames } from "../cardTypes";
import { installDynamicUiHost } from "../native-host";
import { install as installPionHost } from "../pion-host";

afterEach(() => {
  document.body.replaceChildren();
});

describe("the phone host page", () => {
  it("gives the runtime the glyphs and brand answers the app does not have", async () => {
    // The apps start a widget with no icons and keep no logo catalog. Without
    // glyphs a card lost its arrows and marks, and a widget that used
    // <comma-icon> did not start.
    // jsdom frames have no sandbox token list; the page only sets its value.
    stubProperty(HTMLIFrameElement.prototype, "sandbox", {
      get(this: HTMLIFrameElement) {
        return Object.defineProperty({}, "value", {
          set: (tokens: string) => this.setAttribute("sandbox", tokens),
        });
      },
    });
    const host = installDynamicUiHost(() => {});
    const frame = document.querySelector("iframe")!;
    const posted = vi.spyOn(frame.contentWindow!, "postMessage");
    window.dispatchEvent(
      new MessageEvent("message", {
        source: frame.contentWindow,
        data: { type: "comma-ui:ready" },
      })
    );
    await host.start({ payload: {}, icons: { clock: "<svg>app clock</svg>" } });

    const [init, , transfer] = posted.mock.calls.at(-1) as unknown as [
      { type: string; icons: Record<string, string> },
      string,
      MessagePort[],
    ];
    expect(init.type).toBe("comma-ui:init");
    for (const name of [...cardIconNames, "info"])
      expect(init.icons[name]).toContain("<svg");
    // A glyph the app does pass wins.
    expect(init.icons.clock).toBe("<svg>app clock</svg>");

    // A brand the card asks for settles with no logo, so its tile shows an initial.
    const runtime = transfer[0]!;
    const answered = new Promise<unknown>((resolve) => {
      runtime.addEventListener("message", (event) => resolve(event.data));
    });
    runtime.start();
    runtime.postMessage({ type: "brand-icons", names: ["github", 7] });
    expect(await answered).toEqual({ type: "brand-icons", icons: { github: "" } });
    host.stop();
  });

  it("tells the Pion app each height once", async () => {
    stubProperty(HTMLIFrameElement.prototype, "sandbox", {
      get(this: HTMLIFrameElement) {
        return Object.defineProperty({}, "value", {
          set: (tokens: string) => this.setAttribute("sandbox", tokens),
        });
      },
    });
    const told: { type: string; value?: number }[] = [];
    const host = installPionHost((text) => told.push(JSON.parse(text).msg));
    const frame = document.querySelector("iframe")!;
    const posted = vi.spyOn(frame.contentWindow!, "postMessage");
    window.dispatchEvent(
      new MessageEvent("message", {
        source: frame.contentWindow,
        data: { type: "comma-ui:ready" },
      })
    );
    host.start({ payload: {} });
    await vi.waitFor(() => expect(posted).toHaveBeenCalled());
    const [, , transfer] = posted.mock.calls.at(-1) as unknown as [
      unknown,
      string,
      MessagePort[],
    ];
    transfer[0]!.postMessage({ type: "height", value: 240 });
    transfer[0]!.postMessage({ type: "ready" });
    await vi.waitFor(() => expect(told.map((m) => m.type)).toContain("ready"));
    await vi.waitFor(() =>
      expect(told.filter((m) => m.type === "height")).toEqual([
        { type: "height", value: 240 },
      ])
    );
    host.stop();
  });

  it("takes the widget's colour scheme, so its frame stays see-through", async () => {
    stubProperty(HTMLIFrameElement.prototype, "sandbox", {
      get(this: HTMLIFrameElement) {
        return Object.defineProperty({}, "value", {
          set: (tokens: string) => this.setAttribute("sandbox", tokens),
        });
      },
    });
    const host = installDynamicUiHost(() => {});
    window.dispatchEvent(
      new MessageEvent("message", {
        source: document.querySelector("iframe")!.contentWindow,
        data: { type: "comma-ui:ready" },
      })
    );
    const page = document.documentElement.style;
    await host.start({ payload: {}, theme: { scheme: "dark" } });
    expect(page.colorScheme).toBe("dark");
    host.post({ type: "theme", theme: { scheme: "light" } });
    expect(page.colorScheme).toBe("light");
    host.stop();
  });

  it("sends what the app posted before the runtime started right after it starts, the last of each type", async () => {
    stubProperty(HTMLIFrameElement.prototype, "sandbox", {
      get(this: HTMLIFrameElement) {
        return Object.defineProperty({}, "value", {
          set: (tokens: string) => this.setAttribute("sandbox", tokens),
        });
      },
    });
    const host = installDynamicUiHost(() => {});
    const frame = document.querySelector("iframe")!;
    const posted = vi.spyOn(frame.contentWindow!, "postMessage");
    host.post({ type: "theme", theme: { scheme: "light" } });
    host.post({ type: "state", value: { step: 1 } });
    host.post({ type: "theme", theme: { scheme: "dark" } });
    window.dispatchEvent(
      new MessageEvent("message", {
        source: frame.contentWindow,
        data: { type: "comma-ui:ready" },
      })
    );
    await host.start({ payload: {} });
    const [, , transfer] = posted.mock.calls.at(-1) as unknown as [
      unknown,
      string,
      MessagePort[],
    ];
    const runtime = transfer[0]!;
    const got: unknown[] = [];
    const two = new Promise<void>((resolve) => {
      runtime.addEventListener("message", (event) => {
        got.push(event.data);
        if (got.length === 2) resolve();
      });
    });
    runtime.start();
    await two;
    expect(got).toEqual([
      { type: "state", value: { step: 1 } },
      { type: "theme", theme: { scheme: "dark" } },
    ]);
    host.stop();
  });

  it("drops what waits when it stops before the runtime started", async () => {
    stubProperty(HTMLIFrameElement.prototype, "sandbox", {
      get(this: HTMLIFrameElement) {
        return Object.defineProperty({}, "value", {
          set: (tokens: string) => this.setAttribute("sandbox", tokens),
        });
      },
    });
    const host = installDynamicUiHost(() => {});
    const frame = document.querySelector("iframe")!;
    const posted = vi.spyOn(frame.contentWindow!, "postMessage");
    host.post({ type: "state", value: 1 });
    window.dispatchEvent(
      new MessageEvent("message", {
        source: frame.contentWindow,
        data: { type: "comma-ui:ready" },
      })
    );
    host.stop();
    await host.start({ payload: {} });
    expect(
      posted.mock.calls.some(
        ([data]) => (data as { type?: string }).type === "comma-ui:init"
      )
    ).toBe(false);
  });

  it("fails the widget when a save is too big to reach the app", async () => {
    stubProperty(HTMLIFrameElement.prototype, "sandbox", {
      get(this: HTMLIFrameElement) {
        return Object.defineProperty({}, "value", {
          set: (tokens: string) => this.setAttribute("sandbox", tokens),
        });
      },
    });
    let resolveFailed: ((wire: string) => void) | undefined;
    const failed = new Promise<string>((resolve) => {
      resolveFailed = resolve;
    });
    const host = installDynamicUiHost((wire) => resolveFailed?.(wire));
    const frame = document.querySelector("iframe")!;
    const posted = vi.spyOn(frame.contentWindow!, "postMessage");
    window.dispatchEvent(
      new MessageEvent("message", {
        source: frame.contentWindow,
        data: { type: "comma-ui:ready" },
      })
    );
    await host.start({ payload: {} });
    const [, , transfer] = posted.mock.calls.at(-1) as unknown as [
      unknown,
      string,
      MessagePort[],
    ];
    const runtime = transfer[0]!;
    runtime.start();
    runtime.postMessage({ type: "save", value: "x".repeat(40_000) });
    expect(JSON.parse(await failed)).toEqual({
      type: "error",
      reason: "UI state could not be saved",
    });
    host.stop();
  });
});
