// The memory-only preview window's boundary (REQ-R-03, D6): an in-memory partition and a network that reaches only
// the app's renderer, so a PRD's `![](https://attacker.example/pixel.png)` makes no request at all.
import { EventEmitter } from "node:events";
import { describe, expect, it, vi } from "vitest";

import {
  hardenPreviewContents,
  hardenPreviewSession,
  isPreviewRequestAllowed,
  previewWebPreferences,
  ProactivePreviewWindow,
} from "../preview-window";

const APP = ["assets://.", "https://renderer.example"];

/** A session that records its handlers and plays requests through them. */
function fakeSession() {
  let beforeRequest:
    | ((
        details: {
          url: string;
          referrer?: string;
          frame?: { url?: string; parent?: unknown } | null;
        },
        callback: (response: { cancel: boolean }) => void
      ) => void)
    | undefined;
  let permission:
    | ((c: unknown, p: string, callback: (granted: boolean) => void) => void)
    | undefined;
  let permissionCheck: (() => boolean) | undefined;
  const events = new EventEmitter();
  const session = {
    webRequest: {
      onBeforeRequest: vi.fn((_filter: unknown, handler: typeof beforeRequest) => {
        beforeRequest = handler;
      }),
    },
    setPermissionRequestHandler: vi.fn(
      (handler: typeof permission) => (permission = handler)
    ),
    setPermissionCheckHandler: vi.fn(
      (handler: typeof permissionCheck) => (permissionCheck = handler)
    ),
    on: vi.fn((event: string, listener: (...args: unknown[]) => void) => {
      events.on(event, listener);
      return session;
    }),
    clearStorageData: vi.fn(async () => undefined),
    clearCache: vi.fn(async () => undefined),
  };
  const sent: string[] = [];
  return {
    session,
    sent,
    /** A request the page makes: true when it goes out. */
    request(
      url: string,
      extra?: { referrer?: string; frame?: { url?: string; parent?: unknown } | null }
    ) {
      let cancelled = true;
      beforeRequest!({ url, ...extra }, ({ cancel }) => (cancelled = cancel));
      if (!cancelled) sent.push(url);
      return !cancelled;
    },
    permission: (name: string) => {
      let granted = true;
      permission!(undefined, name, (answer) => (granted = answer));
      return granted;
    },
    permissionCheck: () => permissionCheck!(),
    download() {
      const event = {
        defaultPrevented: false,
        preventDefault: () => (event.defaultPrevented = true),
      };
      events.emit("will-download", event);
      return event.defaultPrevented;
    },
  };
}

describe("the preview window's network", () => {
  it("makes no request for a remote image or link of the draft, and loads the app's own renderer", () => {
    const fake = fakeSession();
    hardenPreviewSession(fake.session as never, APP);
    // The Markdown renderer asking for `![](https://attacker.example/pixel.png)`, a prefetched link, a socket.
    expect(fake.request("https://attacker.example/pixel.png")).toBe(false);
    expect(fake.request("http://attacker.example/pixel.png?u=ada")).toBe(false);
    expect(
      fake.request("https://acme.slack.com/archives/C0123ABCD/p1700000000123456")
    ).toBe(false);
    expect(fake.request("wss://attacker.example/")).toBe(false);
    expect(fake.request("assets://./index.js")).toBe(true);
    expect(fake.request("data:image/png;base64,AAAA")).toBe(true);
    expect(fake.sent.filter((url) => url.includes("attacker"))).toEqual([]);
  });

  it("allows exact comma-preview runtime URL and restricts comma-preview frames, ancestors, and referrers to blob:/data: only", () => {
    const fake = fakeSession();
    hardenPreviewSession(fake.session as never, APP);
    expect(fake.request("comma-preview://runtime/")).toBe(true);
    expect(fake.request("comma-preview://runtime/other")).toBe(false);

    const previewFrame = { url: "comma-preview://runtime/", parent: null };
    const nestedFrame = { url: "blob:null/child", parent: previewFrame };
    for (const ctx of [
      { frame: previewFrame },
      { frame: nestedFrame },
      { referrer: "comma-preview://runtime/" },
    ]) {
      expect(fake.request("blob:null/script", ctx)).toBe(true);
      expect(fake.request("data:image/svg+xml;base64,AAAA", ctx)).toBe(true);
      expect(fake.request("https://attacker.example/exfil", ctx)).toBe(false);
      expect(fake.request("wss://attacker.example/ws", ctx)).toBe(false);
      // Reverse access to the app renderer's own assets origin is also blocked.
      expect(fake.request("assets://./index.js", ctx)).toBe(false);
      expect(fake.request("comma-preview://runtime/other", ctx)).toBe(false);
    }
    expect(fake.request("comma-preview://runtime/", { frame: previewFrame })).toBe(
      true
    );
  });

  it("refuses every permission and download", () => {
    const fake = fakeSession();
    hardenPreviewSession(fake.session as never, APP);
    expect(fake.permission("media")).toBe(false);
    expect(fake.permission("clipboard-read")).toBe(false);
    expect(fake.permissionCheck()).toBe(false);
    expect(fake.download()).toBe(true);
  });

  it("is an in-memory, sandboxed renderer without Node", () => {
    const preferences = previewWebPreferences({
      partition: "proactive-preview-1",
      preloadPath: "/app/preload.js",
    });
    expect(preferences).toMatchObject({
      partition: "proactive-preview-1",
      sandbox: true,
      contextIsolation: true,
      nodeIntegration: false,
      webviewTag: false,
    });
    expect(() =>
      previewWebPreferences({
        partition: "persist:preview",
        preloadPath: "/app/preload.js",
      })
    ).toThrow();
    expect(isPreviewRequestAllowed("not a url", APP)).toBe(false);
  });

  it("never opens a window or navigates away", () => {
    const handlers = new Map<
      string,
      (event: { preventDefault(): void }, url?: string) => void
    >();
    let openHandler: (() => { action: string }) | undefined;
    hardenPreviewContents(
      {
        setWindowOpenHandler: (handler: () => { action: string }) =>
          (openHandler = handler),
        on: (
          event: string,
          handler: (event: { preventDefault(): void }, url?: string) => void
        ) => handlers.set(event, handler),
      } as never,
      "assets://./#/proactive-preview"
    );
    expect(openHandler!()).toEqual({ action: "deny" });
    const prevented = (name: string, url?: string) => {
      let stopped = false;
      handlers.get(name)!({ preventDefault: () => (stopped = true) }, url);
      return stopped;
    };
    expect(prevented("will-navigate", "https://attacker.example/")).toBe(true);
    expect(prevented("will-navigate", "assets://./#/proactive-preview")).toBe(false);
    expect(prevented("will-redirect")).toBe(true);
    expect(prevented("will-attach-webview")).toBe(true);
  });
});

describe("the preview window's life", () => {
  it("each opening is a fresh partition, cleared when the person closes it, which closes the preview without Apply", async () => {
    const sessions = new Map<string, ReturnType<typeof fakeSession>>();
    const windows: EventEmitter[] = [];
    const onClosed = vi.fn();
    const previewWindow = new ProactivePreviewWindow({
      preloadPath: "/app/preload.js",
      loadUrl: "assets://./#/proactive-preview",
      allowedOrigins: APP,
      createWindow: (webPreferences) => {
        const window = Object.assign(new EventEmitter(), {
          webPreferences,
          webContents: { setWindowOpenHandler: vi.fn(), on: vi.fn() },
          isDestroyed: () => false,
          focus: vi.fn(),
          show: vi.fn(),
          destroy: vi.fn(() => window.emit("closed")),
          loadURL: vi.fn(async () => undefined),
        });
        windows.push(window);
        return window as never;
      },
      sessionOf: (partition) => {
        const fake = fakeSession();
        sessions.set(partition, fake);
        return fake.session as never;
      },
      onClosed,
    });
    await previewWindow.open();
    windows[0]!.emit("closed");
    expect(onClosed).toHaveBeenCalledOnce();
    await previewWindow.open();
    expect([...sessions.keys()]).toEqual([
      "proactive-preview-1",
      "proactive-preview-2",
    ]);
    expect(
      sessions.get("proactive-preview-1")!.session.clearStorageData
    ).toHaveBeenCalled();
    expect(
      (windows[1] as unknown as { webPreferences: { partition: string } })
        .webPreferences.partition
    ).toBe("proactive-preview-2");
  });

  it("a close from Main is no close without Apply, even when its window says closed after the next one opened", async () => {
    const windows: EventEmitter[] = [];
    const onClosed = vi.fn();
    const previewWindow = new ProactivePreviewWindow({
      preloadPath: "/app/preload.js",
      loadUrl: "assets://./#/proactive-preview",
      allowedOrigins: APP,
      createWindow: (webPreferences) => {
        const window = Object.assign(new EventEmitter(), {
          webPreferences,
          webContents: { setWindowOpenHandler: vi.fn(), on: vi.fn() },
          isDestroyed: () => false,
          focus: vi.fn(),
          show: vi.fn(),
          // Electron says `closed` later, not within destroy().
          destroy: vi.fn(),
          loadURL: vi.fn(async () => undefined),
        });
        windows.push(window);
        return window as never;
      },
      sessionOf: () => fakeSession().session as never,
      onClosed,
    });
    await previewWindow.open();
    previewWindow.close();
    await previewWindow.open();
    windows[0]!.emit("closed");
    expect(onClosed).not.toHaveBeenCalled();
    windows[1]!.emit("closed");
    expect(onClosed).toHaveBeenCalledOnce();
  });
});
