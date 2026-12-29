import { describe, expect, it, vi } from "vitest";
import type { Session } from "electron";
import {
  allowedRendererOrigins,
  installDynamicUiNetworkSecurity,
  installSessionSecurity,
  installWindowSecurity,
  isAllowedUrl,
} from "../security";

describe("Electron security guards", () => {
  it("allows only packaged and configured dev renderer navigation origins", () => {
    const origins = new Set(
      allowedRendererOrigins("https://vite.comma.test/some/path")
    );

    expect(isAllowedUrl("assets://./", origins)).toBe(true);
    expect(isAllowedUrl("assets://./settings", origins)).toBe(true);
    expect(isAllowedUrl("https://vite.comma.test/app", origins)).toBe(true);
    expect(isAllowedUrl("https://example.com/phish", origins)).toBe(false);
  });

  it("denies window-open by default and blocks unallowlisted navigation", () => {
    const on = vi.fn();
    const setWindowOpenHandler = vi.fn();
    const logger = { warn: vi.fn() };

    installWindowSecurity({
      logger,
      webContents: { on, setWindowOpenHandler },
    });

    const openHandler = setWindowOpenHandler.mock.calls[0]?.[0] as (details: {
      url: string;
    }) => { action: "allow" | "deny" };
    const navigateHandler = on.mock.calls[0]?.[1] as (
      event: { preventDefault: () => void },
      url: string
    ) => void;
    const preventDefault = vi.fn();

    expect(openHandler({ url: "https://example.com" })).toEqual({
      action: "deny",
    });
    navigateHandler({ preventDefault }, "https://example.com");

    expect(on).toHaveBeenCalledWith("will-navigate", expect.any(Function));
    expect(preventDefault).toHaveBeenCalled();
    expect(logger.warn).toHaveBeenCalledWith("Blocked renderer window-open request.", {
      url: "https://example.com",
    });
  });

  it("denies session permission requests and synchronous checks by default", () => {
    const setPermissionCheckHandler = vi.fn();
    const setPermissionRequestHandler = vi.fn();

    installSessionSecurity({ setPermissionCheckHandler, setPermissionRequestHandler });

    const requestHandler = setPermissionRequestHandler.mock.calls[0]?.[0] as (
      webContents: unknown,
      permission: string,
      callback: (permissionGranted: boolean) => void
    ) => void;
    const checkHandler = setPermissionCheckHandler.mock.calls[0]?.[0] as (
      webContents: unknown,
      permission: string
    ) => boolean;
    const callback = vi.fn();

    requestHandler({}, "media", callback);

    expect(callback).toHaveBeenCalledWith(false);
    expect(checkHandler({}, "media")).toBe(false);
  });

  it("grants the device permissions of Comma apps to the app's own top frame alone", () => {
    const setPermissionCheckHandler = vi.fn();
    const setPermissionRequestHandler = vi.fn();
    installSessionSecurity(
      { setPermissionCheckHandler, setPermissionRequestHandler },
      { appOrigins: ["assets://."] }
    );
    const requestHandler = setPermissionRequestHandler.mock.calls[0]?.[0] as (
      webContents: unknown,
      permission: string,
      callback: (permissionGranted: boolean) => void,
      details: Record<string, unknown>
    ) => void;
    const answer = (permission: string, details: Record<string, unknown>) => {
      let granted: boolean | undefined;
      requestHandler({}, permission, (value) => (granted = value), details);
      return granted;
    };
    const app = { isMainFrame: true, requestingUrl: "assets://./index.html" };

    expect(answer("media", { ...app, mediaTypes: ["audio"] })).toBe(true);
    expect(answer("media", { ...app, mediaTypes: ["audio", "video"] })).toBe(true);
    expect(answer("midi", app)).toBe(true);
    expect(answer("fullscreen", app)).toBe(true);
    // A remote screen in full screen takes Escape for the computer it controls.
    expect(answer("keyboardLock", app)).toBe(true);
    expect(answer("keyboardLock", { ...app, isMainFrame: false })).toBe(false);
    expect(answer("screen-wake-lock", app)).toBe(true);
    // No media type, a frame inside the page, another origin, or another permission: refused.
    expect(answer("media", { ...app, mediaTypes: [] })).toBe(false);
    expect(answer("media", { ...app, isMainFrame: false, mediaTypes: ["audio"] })).toBe(
      false
    );
    expect(answer("midi", { ...app, isMainFrame: false })).toBe(false);
    expect(
      answer("media", {
        isMainFrame: true,
        mediaTypes: ["audio"],
        requestingUrl: "https://example.com/",
      })
    ).toBe(false);
    // Electron reports all MIDI requests as midiSysex. The SDK requests no system exclusive messages.
    expect(answer("midiSysex", app)).toBe(true);
    expect(answer("midiSysex", { ...app, isMainFrame: false })).toBe(false);
    // The page's media check, so it sees the devices' names: its top frame alone.
    const checkHandler = setPermissionCheckHandler.mock.calls[0]?.[0] as (
      webContents: unknown,
      permission: string,
      requestingOrigin: string,
      details: Record<string, unknown>
    ) => boolean;
    const check = (permission: string, details: Record<string, unknown>) =>
      checkHandler({}, permission, "assets://.", details);
    expect(check("media", { ...app, mediaType: "audio" })).toBe(true);
    expect(check("media", { ...app, isMainFrame: false, mediaType: "audio" })).toBe(
      false
    );
    expect(
      check("media", {
        isMainFrame: true,
        mediaType: "audio",
        requestingUrl: "https://example.com/",
      })
    ).toBe(false);
    expect(check("midi", app)).toBe(false);
    // Settings reads the page's geolocation permission to say when sharing is blocked.
    expect(check("geolocation", app)).toBe(true);
    expect(check("geolocation", { ...app, isMainFrame: false })).toBe(false);
    expect(answer("display-capture", app)).toBe(false);
    expect(answer("geolocation", app)).toBe(true);
    expect(answer("geolocation", { ...app, isMainFrame: false })).toBe(false);
  });

  it("allows USB checks only for a mini-app frame embedded in a Comma page", () => {
    const setPermissionCheckHandler = vi.fn();
    installSessionSecurity(
      { setPermissionCheckHandler, setPermissionRequestHandler: vi.fn() },
      { appOrigins: ["assets://."] }
    );
    const check = setPermissionCheckHandler.mock.calls[0]![0];
    const contents = { getURL: () => "assets://./index.html" };
    const frame = { isMainFrame: false, requestingUrl: "comma-app://runtime/" };
    expect(check(contents, "usb", "null", frame)).toBe(true);
    expect(
      check(contents, "usb", "null", { ...frame, requestingUrl: "comma-ui://runtime/" })
    ).toBe(false);
    expect(
      check(contents, "usb", "null", {
        ...frame,
        requestingUrl: "comma-preview://runtime/",
      })
    ).toBe(false);
    expect(check({ getURL: () => "https://other.test/" }, "usb", "null", frame)).toBe(
      false
    );
    expect(
      check(contents, "usb", "assets://.", {
        isMainFrame: true,
        requestingUrl: "assets://./index.html",
      })
    ).toBe(false);
  });

  it("lets a Comma app frame load only the runtime, blob: and data: URLs", () => {
    let beforeRequest:
      | ((
          details: Record<string, unknown>,
          callback: (response: { cancel: boolean }) => void
        ) => void)
      | undefined;
    const webRequest = {
      onBeforeRequest: vi.fn((listener: typeof beforeRequest) => {
        beforeRequest = listener;
      }),
      onBeforeSendHeaders: vi.fn(),
      onCompleted: vi.fn(),
      onErrorOccurred: vi.fn(),
    };
    installDynamicUiNetworkSecurity({ webRequest } as unknown as Session);
    const frame = {
      url: "comma-app://runtime/",
      parent: { url: "assets://./", parent: null },
    };
    const cancelled = (details: Record<string, unknown>) => {
      let result: boolean | undefined;
      beforeRequest!({ id: 1, resourceType: "xhr", ...details }, ({ cancel }) => {
        result = cancel;
      });
      return result;
    };

    expect(cancelled({ url: "comma-app://runtime/", frame: frame.parent })).toBe(false);
    expect(cancelled({ url: "comma-app://runtime/other" })).toBe(true);
    expect(cancelled({ url: "blob:null/1", frame })).toBe(false);
    expect(cancelled({ url: "data:image/png;base64,AA==", frame })).toBe(false);
    for (const url of [
      "https://example.com/",
      "http://127.0.0.1/",
      "ws://127.0.0.1/",
      "assets://./v1/comma/workspaces",
    ])
      expect(cancelled({ url, frame })).toBe(true);
    // A frame inside the app frame, and a request that names it as referrer.
    expect(
      cancelled({
        url: "https://example.com/",
        frame: { url: "about:blank", parent: frame },
      })
    ).toBe(true);
    expect(
      cancelled({ url: "https://example.com/", referrer: "comma-app://runtime/" })
    ).toBe(true);
    // The HTML preview frame gets the same offline network isolation.
    const previewFrame = {
      url: "comma-preview://runtime/",
      parent: { url: "assets://./", parent: null },
    };
    expect(
      cancelled({ url: "comma-preview://runtime/", frame: previewFrame.parent })
    ).toBe(false);
    expect(cancelled({ url: "comma-preview://runtime/other" })).toBe(true);
    expect(cancelled({ url: "blob:null/2", frame: previewFrame })).toBe(false);
    expect(cancelled({ url: "data:image/svg+xml,<svg/>", frame: previewFrame })).toBe(
      false
    );
    for (const url of [
      "https://example.com/",
      "http://127.0.0.1/",
      "ws://127.0.0.1/",
      "assets://./v1/comma/workspaces",
    ])
      expect(cancelled({ url, frame: previewFrame })).toBe(true);
    expect(
      cancelled({
        url: "https://example.com/",
        frame: { url: "about:blank", parent: previewFrame },
      })
    ).toBe(true);
    expect(
      cancelled({ url: "https://example.com/", referrer: "comma-preview://runtime/" })
    ).toBe(true);
    // The Comma renderer itself is not held.
    expect(cancelled({ url: "https://example.com/", frame: frame.parent })).toBe(false);
  });

  it("gates renderer cross-origin https image requests to public hosts, blocks redirects to private hosts, and strips sensitive headers", () => {
    let beforeRequest:
      | ((
          details: Record<string, unknown>,
          callback: (response: { cancel: boolean }) => void
        ) => void)
      | undefined;
    let beforeSendHeaders:
      | ((
          details: Record<string, unknown>,
          callback: (response: { requestHeaders: Record<string, string> }) => void
        ) => void)
      | undefined;
    let onCompleted: ((details: { id: number }) => void) | undefined;
    const webRequest = {
      onBeforeRequest: vi.fn((listener: typeof beforeRequest) => {
        beforeRequest = listener;
      }),
      onBeforeSendHeaders: vi.fn((listener: typeof beforeSendHeaders) => {
        beforeSendHeaders = listener;
      }),
      onCompleted: vi.fn((listener: typeof onCompleted) => {
        onCompleted = listener;
      }),
      onErrorOccurred: vi.fn(),
    };
    installDynamicUiNetworkSecurity({ webRequest } as unknown as Session);
    const rendererFrame = { url: "assets://./", parent: null };
    const cancelled = (details: Record<string, unknown>) => {
      let result: boolean | undefined;
      beforeRequest!(
        { id: 10, resourceType: "image", frame: rendererFrame, ...details },
        ({ cancel }) => {
          result = cancel;
        }
      );
      return result;
    };
    const headersFor = (id: number, requestHeaders: Record<string, string>) => {
      let out: Record<string, string> | undefined;
      beforeSendHeaders!({ id, requestHeaders }, (res) => {
        out = res.requestHeaders;
      });
      return out!;
    };

    // Public https App Logo allowed and stripped of cookies/auth/referer
    expect(
      cancelled({
        id: 10,
        url: "https://t0.gstatic.com/faviconV2?client=SOCIAL&url=https://linear.app",
      })
    ).toBe(false);
    expect(
      headersFor(10, {
        Accept: "image/*",
        Cookie: "session=secret",
        Authorization: "Bearer tok",
        "Proxy-Authorization": "Basic abc",
        Referer: "assets://./",
      })
    ).toEqual({ Accept: "image/*" });

    // Private, loopback, trailing-dot, octal/hex IPv4, and backslash image URLs blocked
    for (const badUrl of [
      "https://127.0.0.1/logo.png",
      "https://localhost./logo.png",
      "https://10.0.0.5/logo.png",
      "https://169.254.169.254/latest/meta-data/",
      "https://127.1/logo.png",
      "https://0177.0.0.1/logo.png",
      "https://0x7f.0.0.1/logo.png",
      "https://example.com\\@127.0.0.1/logo.png",
    ]) {
      expect(cancelled({ id: 11, url: badUrl })).toBe(true);
    }

    // Redirect SSRF: an initially-allowed public https image (id=10) redirecting to a private https or http target is blocked
    expect(cancelled({ id: 10, url: "https://127.0.0.1/secret.png" })).toBe(true);
    expect(cancelled({ id: 12, url: "https://linear.app/favicon.ico" })).toBe(false);
    expect(cancelled({ id: 12, url: "http://127.0.0.1/secret.png" })).toBe(true);

    // Completed requests are cleaned up and no longer stripped
    expect(cancelled({ id: 13, url: "https://stripe.com/favicon.ico" })).toBe(false);
    onCompleted!({ id: 13 });
    expect(headersFor(13, { Accept: "image/*", Cookie: "session=keep" })).toEqual({
      Accept: "image/*",
      Cookie: "session=keep",
    });
  });

  it("blocks a Comma app frame's own navigation and redirects", () => {
    const on = vi.fn();
    installWindowSecurity({ webContents: { on, setWindowOpenHandler: vi.fn() } });
    const handler = (name: string) =>
      on.mock.calls.find(([event]) => event === name)?.[1] as (
        event: Record<string, unknown>
      ) => void;
    const navigate = {
      preventDefault: vi.fn(),
      frame: { url: "comma-app://runtime/" },
    };
    handler("will-frame-navigate")(navigate);
    const redirect = { preventDefault: vi.fn(), url: "comma-app://runtime/" };
    handler("will-redirect")(redirect);

    expect(navigate.preventDefault).toHaveBeenCalled();
    expect(redirect.preventDefault).toHaveBeenCalled();

    const previewShell = { url: "comma-preview://runtime/", parent: null };
    const previewNavigate = {
      preventDefault: vi.fn(),
      url: "https://example.com/",
      frame: previewShell,
      initiator: previewShell,
    };
    handler("will-frame-navigate")(previewNavigate);
    expect(previewNavigate.preventDefault).toHaveBeenCalled();

    // Initial child blob: load initiated by the runtime shell is allowed.
    const childBlobLoad = {
      preventDefault: vi.fn(),
      url: "blob:null/html-doc",
      frame: { url: "about:blank", parent: previewShell },
      initiator: previewShell,
    };
    handler("will-frame-navigate")(childBlobLoad);
    expect(childBlobLoad.preventDefault).not.toHaveBeenCalled();

    // Any subsequent navigation from the inner blob: frame (e.g. location.href = https://...) is blocked.
    const childFrame = { url: "blob:null/html-doc", parent: previewShell };
    const childEscape = {
      preventDefault: vi.fn(),
      url: "https://example.com/leak",
      frame: childFrame,
      initiator: childFrame,
    };
    handler("will-frame-navigate")(childEscape);
    expect(childEscape.preventDefault).toHaveBeenCalled();

    const previewRedirect = {
      preventDefault: vi.fn(),
      url: "comma-preview://runtime/",
    };
    handler("will-redirect")(previewRedirect);
    const childRedirect = {
      preventDefault: vi.fn(),
      url: "https://example.com/",
      frame: childFrame,
    };
    handler("will-redirect")(childRedirect);

    expect(previewRedirect.preventDefault).toHaveBeenCalled();
    expect(childRedirect.preventDefault).toHaveBeenCalled();
  });
});

it("routes App window-open and navigation requests to Main and prevents browser navigation", async () => {
  const { dispatchMiniAppRunLink } = await import("../mini-app-link");
  const routes: string[] = [];
  const on = vi.fn();
  const setWindowOpenHandler = vi.fn();
  installWindowSecurity({
    handleAppLink: (url) =>
      dispatchMiniAppRunLink(
        url,
        [],
        (route) => routes.push(route),
        () => {}
      ),
    webContents: { on, setWindowOpenHandler },
  });
  const url = "https://app.comma.surf/#/apps/another/app/run?version=3";
  const open = setWindowOpenHandler.mock.calls[0]![0];
  expect(open({ url })).toEqual({ action: "deny" });
  const navigate = on.mock.calls.find(([name]) => name === "will-navigate")![1];
  const preventDefault = vi.fn();
  navigate({ preventDefault }, url);
  expect(preventDefault).toHaveBeenCalledOnce();
  expect(routes).toEqual([
    "/apps/another/app/run?version=3",
    "/apps/another/app/run?version=3",
  ]);
});
