import {
  browserAgentControlConsolePrefix,
  browserInspectionComposerConsolePrefix,
  defaultCommaClientSettings,
  type BrowserSidebarCloseTabRequest,
  type BrowserSidebarOpenTabRequest,
  type BrowserSidebarState,
  type CommaClientSettings,
  type SurfaceBounds,
  type SurfaceList,
} from "@comma/native-bridge";
import { describe, expect, it, vi, type Mock } from "vitest";
import { fakeTimersStepWhenIdle } from "@comma/test-utils/settle";
import {
  BROWSER_SIDEBAR_PARTITION,
  BROWSER_SIDEBAR_WEB_PREFERENCES,
  CLIENT_AGENT_PRESENCE_IDLE_MS,
  CLIENT_BROWSER_CLOSE_TIMEOUT_MS,
  CLIENT_BROWSER_OPEN_TIMEOUT_MS,
  CLIENT_CDP_TIMEOUT_MS,
  NativeBrowserSidebarService,
  browserFacingUserAgent,
  browserSidebarPartition,
  browserSidebarWebPreferences,
  installBrowserSidebarSecurity,
  type BrowserSidebarViewLike,
} from "../modules/browser-sidebar";
import { TeamBrowserPartitionStore } from "../modules/browser-sidebar/partition-store";
import { mkdtemp, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import {
  browserSidebarStateSchema,
  maxBrowserSidebarFaviconBytes,
  maxBrowserSidebarSessionsPerOwner,
} from "@comma/native-bridge";
import { BROWSER_AGENT_COMMAND_TIMEOUT_MS } from "../modules/browser-sidebar/agent";
import { browserSidebarElementInspectorRectSource } from "../modules/browser-sidebar/element-inspector";
import { NativeSurfaceService } from "../modules/surfaces";
import { realMainClock, type MainClock } from "../clock";
import { ManualMainClock } from "../test-clock";

// The file's timers run on the test's clock, which moves to the next timer
// whenever the test waits.
fakeTimersStepWhenIdle();

describe("NativeBrowserSidebarService", () => {
  it("owns a sandboxed, permission-denied view and publishes its surface lifecycle", async () => {
    const harness = await createHarness();

    const state = await harness.service.open({
      sessionId: "host-a",
      bounds: { height: 720, width: 420, x: 860, y: 0 },
      url: "https://example.com/start",
    });

    expect(state).toMatchObject({
      active: true,
      available: true,
      surface: {
        bounds: { height: 720, width: 420, x: 860, y: 0 },
        lifecycle: "ready",
        owner: { id: "win_main", kind: "window" },
        partition: BROWSER_SIDEBAR_PARTITION,
        role: "browser-sidebar",
        windowId: "win_main",
      },
      url: "https://example.com/start",
      visible: true,
    });
    expect(harness.owner.contentView.addChildView).toHaveBeenCalledWith(
      harness.views[0]
    );
    expect(harness.views[0]?.webContents.loadURL).toHaveBeenCalledWith(
      "https://example.com/start"
    );
    expect(
      harness.published.flatMap((snapshot) =>
        snapshot.views.map((surface) => surface.lifecycle)
      )
    ).toEqual(["creating", "ready"]);

    const view = harness.views[0]!;
    const checkPermission =
      view.webContents.session.setPermissionCheckHandler.mock.calls[0]?.[0];
    expect(checkPermission?.()).toBe(false);
    const permissionCallback = vi.fn();
    view.webContents.session.setPermissionRequestHandler.mock.calls[0]?.[0]?.(
      view.webContents,
      "geolocation",
      permissionCallback
    );
    expect(permissionCallback).toHaveBeenCalledWith(false);

    const blockedNavigation = view.emitNavigation(
      "will-frame-navigate",
      "file:///etc/passwd"
    );
    const allowedNavigation = view.emitNavigation(
      "will-redirect",
      "https://example.com/next"
    );
    expect(blockedNavigation.preventDefault).toHaveBeenCalledOnce();
    expect(allowedNavigation.preventDefault).not.toHaveBeenCalled();

    expect(BROWSER_SIDEBAR_WEB_PREFERENCES).toEqual({
      contextIsolation: true,
      nodeIntegration: false,
      nodeIntegrationInSubFrames: true,
      partition: BROWSER_SIDEBAR_PARTITION,
      sandbox: true,
      webSecurity: true,
      webviewTag: false,
    });
    expect(BROWSER_SIDEBAR_WEB_PREFERENCES).not.toHaveProperty("preload");
  });

  it("updates navigation in place and reattaches the same session without losing history", async () => {
    const harness = await createHarness();
    await harness.service.open({
      sessionId: "host-a",
      bounds: { height: 720, width: 420, x: 860, y: 0 },
      url: "https://example.com/one",
    });
    const first = harness.views[0]!;

    await expect(
      harness.service.update({
        sessionId: "host-a",
        bounds: { height: 680, width: 480, x: 800, y: 20 },
        url: "https://example.org/two",
        visible: false,
      })
    ).resolves.toMatchObject({
      active: true,
      surface: {
        bounds: { height: 680, width: 480, x: 800, y: 20 },
        lifecycle: "ready",
      },
      url: "https://example.org/two",
      visible: false,
    });
    expect(harness.createView).toHaveBeenCalledOnce();
    expect(first.setBounds).toHaveBeenLastCalledWith({
      height: 680,
      width: 480,
      x: 800,
      y: 20,
    });
    expect(first.webContents.loadURL).toHaveBeenLastCalledWith(
      "https://example.org/two"
    );

    await harness.service.open({
      sessionId: "host-a",
      bounds: { height: 700, width: 440, x: 840, y: 0 },
      url: "https://example.net/replacement",
    });

    expect(harness.createView).toHaveBeenCalledOnce();
    expect(harness.owner.contentView.removeChildView).not.toHaveBeenCalled();
    expect(first.webContents.close).not.toHaveBeenCalled();
    expect(first.webContents.getURL()).toBe("https://example.org/two");
    expect(harness.owner.children).toEqual([first]);
    await expect(harness.surfaces.state()).resolves.toMatchObject({
      views: [
        {
          lifecycle: "ready",
          windowId: "win_main",
        },
      ],
    });
  });

  it("shapes the page as its bounds were sent and holds the page's clip in the window", async () => {
    const harness = await createHarness();
    const clip = {
      getBounds: vi.fn(() => ({ height: 0, width: 0, x: 0, y: 0 })),
      getVisible: vi.fn(() => true),
      setBounds: vi.fn(),
      setVisible: vi.fn(),
    };
    const setCornerRadii = vi.fn();
    harness.createView.mockImplementationOnce(() => {
      const page = Object.assign(createTestView(), {
        nativeView: clip,
        setCornerRadii,
      });
      harness.views.push(page);
      return page;
    });
    const panelCorner = { bottomLeft: 0, bottomRight: 11, topLeft: 0, topRight: 0 };

    await harness.service.open({
      bounds: { height: 720, width: 420, x: 860, y: 0 },
      cornerRadii: panelCorner,
      sessionId: "host-a",
      url: "https://example.com/start",
    });
    expect(setCornerRadii).toHaveBeenLastCalledWith(panelCorner);
    expect(harness.owner.children).toEqual([clip]);

    await harness.service.update({
      bounds: { height: 680, width: 480, x: 800, y: 20 },
      sessionId: "host-a",
    });
    expect(setCornerRadii).toHaveBeenLastCalledWith({
      bottomLeft: 0,
      bottomRight: 0,
      topLeft: 0,
      topRight: 0,
    });

    await harness.service.close({ sessionId: "host-a" });
    expect(harness.owner.children).toEqual([]);
  });

  it("publishes the document's icon from the tab's session until a new icon list replaces it", async () => {
    const harness = await createHarness();
    await harness.service.open({
      sessionId: "host-a",
      bounds: { height: 720, width: 420, x: 860, y: 0 },
      url: "https://example.com/one",
    });
    const view = harness.views[0]!;
    view.webContents.session.fetch.mockImplementation(async (url) =>
      url === "https://example.com/favicon.ico"
        ? iconResponse("image/x-icon")
        : url === "https://example.com/huge.png"
          ? iconResponse("image/png", maxBrowserSidebarFaviconBytes + 1)
          : url === "https://example.com/long-type.png"
            ? iconResponse(`image/${"x".repeat(200)}`, maxBrowserSidebarFaviconBytes)
            : url === "https://example.com/empty.png"
              ? iconResponse("image/png", 0)
              : url === "https://example.com/missing.png"
                ? new Response("gone", {
                    headers: { "content-type": "image/png" },
                    status: 404,
                  })
                : new Response("<html>", { headers: { "content-type": "text/html" } })
    );
    // Oversized, failed, over-long, empty and non-image candidates are skipped for the
    // next candidate.
    const fetched = harness.nextState();
    view.emitStateChange("page-favicon-updated", {}, [
      "https://example.com/huge.png",
      "https://example.com/missing.png",
      "https://example.com/long-type.png",
      "https://example.com/empty.png",
      "https://example.com/page.html",
      "https://example.com/favicon.ico",
    ]);
    expect(browserSidebarStateSchema.parse(await fetched)).toMatchObject({
      favicon: "data:image/x-icon;base64,BwcHBw==",
    });

    // Chromium sends no new list when a reloaded document declares the same
    // icons, so the navigation alone keeps the icon.
    const navigated = harness.nextState();
    view.emitStateChange("did-navigate", {}, "https://example.com/one");
    expect((await navigated).favicon).toBe("data:image/x-icon;base64,BwcHBw==");

    // A new list replaces the icon: `data:,` declares that there is none, and an
    // inline icon is used as is.
    const cleared = harness.nextState();
    view.emitStateChange("page-favicon-updated", {}, ["data:,"]);
    expect(await cleared).not.toHaveProperty("favicon");
    const inline = harness.nextState();
    view.emitStateChange("page-favicon-updated", {}, ["data:image/svg+xml,%3Csvg/%3E"]);
    expect((await inline).favicon).toBe("data:image/svg+xml,%3Csvg/%3E");

    // A newer list aborts an older list's slow request, and its late response
    // never lands over the newer list's icon.
    let finishStale!: (response: Response) => void;
    let finishFresh!: (response: Response) => void;
    let staleSignal: AbortSignal | null | undefined;
    view.webContents.session.fetch
      .mockImplementationOnce((_url, init) => {
        staleSignal = init?.signal;
        return new Promise<Response>((resolve) => (finishStale = resolve));
      })
      .mockImplementationOnce(
        () => new Promise<Response>((resolve) => (finishFresh = resolve))
      );
    view.emitStateChange("page-favicon-updated", {}, ["https://example.org/old.png"]);
    view.emitStateChange("page-favicon-updated", {}, [
      "https://example.com/favicon.ico",
    ]);
    expect(staleSignal?.aborted).toBe(true);
    // Both reads take the same steps once answered, so the stale one, answered
    // just after the newer one, finishes after the newer icon lands but before
    // it is published: had the stale icon landed, that state would show it.
    const replaced = harness.nextState();
    finishFresh(iconResponse("image/x-icon"));
    finishStale(iconResponse("image/png"));
    expect((await replaced).favicon).toBe("data:image/x-icon;base64,BwcHBw==");
  });

  it("captures PNG bytes only for the current visible browser session", async () => {
    const harness = await createHarness();

    await expect(harness.service.capture({ sessionId: "missing" })).resolves.toEqual({
      status: "unavailable",
    });

    await harness.service.open({
      sessionId: "host-a",
      bounds: { height: 720, width: 420, x: 860, y: 0 },
      url: "https://example.com/start",
    });
    const pngImage = new Uint8Array([137, 80, 78, 71]);
    harness.views[0]!.webContents.capturePage.mockResolvedValueOnce(
      fakePageImage(pngImage)
    );

    await expect(harness.service.capture({ sessionId: "host-a" })).resolves.toEqual({
      pngImage,
      status: "ready",
    });

    await harness.service.update({ sessionId: "host-a", visible: false });
    await expect(harness.service.capture({ sessionId: "host-a" })).resolves.toEqual({
      status: "unavailable",
    });
    expect(harness.views[0]!.webContents.capturePage).toHaveBeenCalledOnce();
  });

  it("captures again when the compositor refuses one frame", async () => {
    const harness = await createHarness();
    await harness.service.open({
      sessionId: "host-a",
      bounds: { height: 720, width: 420, x: 860, y: 0 },
      url: "https://example.com/start",
    });
    const pngImage = new Uint8Array([137, 80, 78, 71]);
    const capturePage = harness.views[0]!.webContents.capturePage;
    capturePage
      .mockRejectedValueOnce(new Error("UnknownVizError"))
      .mockResolvedValueOnce(fakePageImage(pngImage));

    await expect(harness.service.capture({ sessionId: "host-a" })).resolves.toEqual({
      pngImage,
      status: "ready",
    });
    expect(capturePage).toHaveBeenCalledTimes(2);
  });

  it("returns unavailable when native page capture keeps rejecting", async () => {
    const harness = await createHarness();
    await harness.service.open({
      sessionId: "host-a",
      bounds: { height: 720, width: 420, x: 860, y: 0 },
      url: "https://example.com/start",
    });
    const capturePage = harness.views[0]!.webContents.capturePage;
    capturePage.mockRejectedValue(new Error("capture failed"));

    await expect(harness.service.capture({ sessionId: "host-a" })).resolves.toEqual({
      status: "unavailable",
    });
    expect(capturePage).toHaveBeenCalledTimes(3);
  });

  it("opens a renderer tab by stable tab id and settles from that exact native view", async () => {
    let requested:
      | { ownerWindowId: string; request: BrowserSidebarOpenTabRequest }
      | undefined;
    const harness = await createHarness({
      onClientOpenTabRequested: (ownerWindowId, request) => {
        requested = { ownerWindowId, request };
        return true;
      },
    });

    const opening = harness.service.openClientTab({
      url: "https://example.com/from-client",
    });
    expect(requested).toMatchObject({
      ownerWindowId: "win_main",
      request: { url: "https://example.com/from-client" },
    });
    const tabId = requested!.request.tabId;

    await harness.service.open({
      bounds: { height: 720, width: 420, x: 860, y: 0 },
      sessionId: "renderer-session",
      tabId,
      url: requested!.request.url,
    });

    await expect(opening).resolves.toMatchObject({
      tabId,
      url: "https://example.com/from-client",
    });
  });

  it("waits for the exact tab's first navigation before settling a client open", async () => {
    const firstNavigation = deferred<unknown>();
    let requested: BrowserSidebarOpenTabRequest | undefined;
    const harness = await createHarness({
      loadNavigation: () => firstNavigation.promise,
      onClientOpenTabRequested: (_ownerWindowId, request) => {
        requested = request;
        return true;
      },
    });

    let settled = false;
    const opening = harness.service
      .openClientTab({ url: "https://example.com/slow" })
      .then((target) => {
        settled = true;
        return target;
      });
    await harness.service.open({
      bounds: { height: 720, width: 420, x: 860, y: 0 },
      sessionId: "renderer-session",
      tabId: requested!.tabId,
      url: requested!.url,
    });
    await Promise.resolve();
    expect(settled).toBe(false);

    firstNavigation.resolve(undefined);
    await expect(opening).resolves.toMatchObject({
      tabId: requested!.tabId,
      url: "https://example.com/slow",
    });
  });

  it("keeps loading a client-opened tab that the renderer hides before its first page loaded", async () => {
    // An agent opens a tab while the user's screen shows no browser panel:
    // the renderer hides the new view at once.
    const firstNavigation = deferred<unknown>();
    let requested: BrowserSidebarOpenTabRequest | undefined;
    const harness = await createHarness({
      loadNavigation: () => firstNavigation.promise,
      onClientOpenTabRequested: (_ownerWindowId, request) => {
        requested = request;
        return true;
      },
    });

    const opening = harness.service.openClientTab({ url: "https://example.com/agent" });
    await harness.service.open({
      bounds: { height: 720, width: 420, x: 860, y: 0 },
      sessionId: "renderer-session",
      tabId: requested!.tabId,
      url: requested!.url,
    });
    await harness.service.update({ sessionId: "renderer-session", visible: false });
    expect(harness.views[0]!.webContents.stop).not.toHaveBeenCalled();

    firstNavigation.resolve(undefined);
    await expect(opening).resolves.toMatchObject({
      tabId: requested!.tabId,
      url: "https://example.com/agent",
      visible: false,
    });
  });

  it("settles a hidden client-opened tab whose first page redirected", async () => {
    const firstNavigation = deferred<unknown>();
    let requested: BrowserSidebarOpenTabRequest | undefined;
    const harness = await createHarness({
      loadNavigation: () => firstNavigation.promise,
      onClientOpenTabRequested: (_ownerWindowId, request) => {
        requested = request;
        return true;
      },
    });

    const opening = harness.service.openClientTab({ url: "https://example.com/app" });
    await harness.service.open({
      bounds: { height: 720, width: 420, x: 860, y: 0 },
      sessionId: "renderer-session",
      tabId: requested!.tabId,
      url: requested!.url,
    });
    await harness.service.update({ sessionId: "renderer-session", visible: false });
    // The page moves itself on (a hash route, a locale redirect) before its
    // load ends, so the load that settles is no longer the one Main started.
    const view = harness.views[0]!;
    view.emitStateChange(
      "did-start-navigation",
      {},
      "https://example.com/app#/",
      false,
      true
    );
    firstNavigation.resolve(undefined);
    view.emitStateChange("did-stop-loading", {});

    await expect(opening).resolves.toMatchObject({
      tabId: requested!.tabId,
      visible: false,
    });
  });

  it("bounds an unacknowledged renderer tab request without polling", async () => {
    const harness = await createHarness({
      onClientOpenTabRequested: () => true,
    });
    vi.useFakeTimers();
    try {
      const opening = harness.service.openClientTab({
        url: "https://example.com/no-renderer-ack",
      });
      const rejection = expect(opening).rejects.toThrow(/timed out/i);
      await vi.advanceTimersByTimeAsync(CLIENT_BROWSER_OPEN_TIMEOUT_MS);
      await rejection;
    } finally {
      vi.useRealTimers();
    }
  });

  it("asks the tab's renderer to close a tab and settles once its session is gone", async () => {
    let requested:
      | { ownerWindowId: string; request: BrowserSidebarCloseTabRequest }
      | undefined;
    const harness = await createHarness({
      onClientCloseTabRequested: (ownerWindowId, request) => {
        requested = { ownerWindowId, request };
        return true;
      },
    });
    await harness.service.open({
      bounds: { height: 720, width: 420, x: 860, y: 0 },
      sessionId: "renderer-session",
      tabId: "tab-a",
      url: "https://example.com/",
    });

    let settled = false;
    const closing = harness.service.closeClientTab({ tabId: "tab-a" }).then(() => {
      settled = true;
    });
    expect(requested).toEqual({
      ownerWindowId: "win_main",
      request: { tabId: "tab-a" },
    });
    await Promise.resolve();
    expect(settled).toBe(false);

    // The renderer drops the page, and its retained-session cleanup closes it.
    await harness.service.close({ sessionId: "renderer-session" });
    await closing;
    expect(harness.service.listClientTargets()).toEqual([]);
  });

  it("rejects closing a tab Main does not have", async () => {
    const onClientCloseTabRequested = vi.fn(() => true);
    const harness = await createHarness({ onClientCloseTabRequested });

    await expect(harness.service.closeClientTab({ tabId: "tab-gone" })).rejects.toThrow(
      "The requested in-app browser tab tab-gone is unavailable."
    );
    expect(onClientCloseTabRequested).not.toHaveBeenCalled();
  });

  it("bounds a close request the renderer never carries out", async () => {
    const harness = await createHarness({ onClientCloseTabRequested: () => true });
    await harness.service.open({
      bounds: { height: 720, width: 420, x: 860, y: 0 },
      sessionId: "renderer-session",
      tabId: "tab-a",
      url: "https://example.com/",
    });

    const closing = harness.service.closeClientTab({ tabId: "tab-a" });
    const rejection = expect(closing).rejects.toThrow(
      "Timed out waiting for in-app browser tab tab-a to close."
    );
    await vi.advanceTimersByTimeAsync(CLIENT_BROWSER_CLOSE_TIMEOUT_MS);
    await rejection;
    expect(harness.service.listClientTargets()).toHaveLength(1);
  });

  it("rejects a pending close when the tab's owner window goes away first", async () => {
    const harness = await createHarness({ onClientCloseTabRequested: () => true });
    await harness.service.open({
      bounds: { height: 720, width: 420, x: 860, y: 0 },
      sessionId: "renderer-session",
      tabId: "tab-a",
      url: "https://example.com/",
    });

    const closing = harness.service.closeClientTab({ tabId: "tab-a" });
    const rejection = expect(closing).rejects.toThrow(
      "The browser tab owner window closed before the tab closed."
    );
    await harness.service.disposeOwner("win_main");
    await rejection;
  });

  it("lists and controls exact tabs while screenshots use the tab's own view", async () => {
    const clock = new ManualMainClock();
    const harness = await createHarness({ clock });
    await harness.service.open({
      sessionId: "host-a",
      tabId: "tab-a",
      bounds: { height: 720, width: 420, x: 860, y: 0 },
      url: "https://linear.app/",
    });
    const view = harness.views[0]!;

    expect(harness.service.listClientTargets()).toEqual([
      {
        tabId: "tab-a",
        title: "Page title",
        url: "https://linear.app/",
        visible: true,
      },
    ]);

    view.webContents.debugger.sendCommand.mockResolvedValueOnce({
      result: { value: "Linear" },
    });
    await expect(
      harness.service.sendClientCdpCommand({
        method: "Runtime.evaluate",
        params: { expression: "document.title" },
        tabId: "tab-a",
      })
    ).resolves.toEqual({ result: { value: "Linear" } });
    expect(view.webContents.debugger.attach).toHaveBeenCalledWith("1.3");
    expect(view.webContents.debugger.attach).toHaveBeenCalledOnce();
    expect(view.webContents.debugger.detach).not.toHaveBeenCalled();

    await expect(
      harness.service.sendClientCdpCommand({
        method: "Target.getTargets",
        params: {},
        tabId: "tab-a",
      })
    ).rejects.toThrow(/domain/i);

    // Cookies of other origins and local files stay out of the agent's reach.
    await expect(
      harness.service.sendClientCdpCommand({
        method: "Network.getAllCookies",
        params: {},
        tabId: "tab-a",
      })
    ).rejects.toThrow(/domain/i);
    await expect(
      harness.service.sendClientCdpCommand({
        method: "Storage.getCookies",
        params: {},
        tabId: "tab-a",
      })
    ).rejects.toThrow(/domain/i);
    await expect(
      harness.service.sendClientCdpCommand({
        method: "DOM.setFileInputFiles",
        params: { files: ["/etc/passwd"], nodeId: 1 },
        tabId: "tab-a",
      })
    ).rejects.toThrow(/method/i);
    // The drag-event variant of local file attachment (params.data.files)
    // is the same crossing of the tab's boundary.
    await expect(
      harness.service.sendClientCdpCommand({
        method: "Input.dispatchDragEvent",
        params: { type: "dragEnter", data: { files: ["/etc/passwd"] } },
        tabId: "tab-a",
      })
    ).rejects.toThrow(/method/i);
    await expect(
      harness.service.sendClientCdpCommand({
        method: "Page.setDownloadBehavior",
        params: { behavior: "allow", downloadPath: "~" },
        tabId: "tab-a",
      })
    ).rejects.toThrow(/method/i);
    // The Page methods that reach past this tab or this navigation: cookies
    // of every origin, script persisted into later navigations, CSP off.
    await expect(
      harness.service.sendClientCdpCommand({
        method: "Page.getCookies",
        params: {},
        tabId: "tab-a",
      })
    ).rejects.toThrow(/method/i);
    await expect(
      harness.service.sendClientCdpCommand({
        method: "Page.addScriptToEvaluateOnNewDocument",
        params: { source: "document.title" },
        tabId: "tab-a",
      })
    ).rejects.toThrow(/method/i);
    await expect(
      harness.service.sendClientCdpCommand({
        method: "Page.setBypassCSP",
        params: { enabled: true },
        tabId: "tab-a",
      })
    ).rejects.toThrow(/method/i);
    await expect(
      harness.service.sendClientCdpCommand({
        method: "Page.setInterceptFileChooserDialog",
        params: { enabled: true },
        tabId: "tab-a",
      })
    ).rejects.toThrow(/method/i);

    const pngImage = Buffer.from([137, 80, 78, 71]);
    view.webContents.debugger.sendCommand.mockResolvedValueOnce({
      data: pngImage.toString("base64"),
    });
    await expect(
      harness.service.captureClientScreenshot({ tabId: "tab-a" })
    ).resolves.toEqual({
      pngImage,
      target: {
        tabId: "tab-a",
        title: "Page title",
        url: "https://linear.app/",
        visible: true,
      },
    });
    expect(view.webContents.debugger.sendCommand).toHaveBeenCalledWith(
      "Page.captureScreenshot",
      {
        captureBeyondViewport: false,
        format: "png",
        fromSurface: true,
      }
    );
    expect(view.webContents.debugger.attach).toHaveBeenCalledOnce();
    expect(view.webContents.debugger.detach).not.toHaveBeenCalled();

    view.webContents.debugger.sendCommand.mockRejectedValueOnce(
      new Error("CDP failed")
    );
    await expect(
      harness.service.sendClientCdpCommand({
        method: "Runtime.evaluate",
        params: {},
        tabId: "tab-a",
      })
    ).rejects.toThrow("CDP failed");
    expect(view.webContents.debugger.detach).toHaveBeenCalledOnce();
  });

  it("keeps the agent's debugger attached while a page dialog waits for its answer", async () => {
    const clock = new ManualMainClock();
    const harness = await createHarness({ clock });
    await harness.service.open({
      sessionId: "host-a",
      tabId: "tab-a",
      bounds: { height: 720, width: 420, x: 860, y: 0 },
      url: "https://shop.example/",
    });
    const cdp = harness.views[0]!.webContents.debugger;
    cdp.sendCommand.mockImplementation(async (method, params) => {
      const call =
        String(params?.expression ?? "")
          .split("\n")
          .at(-1) ?? "";
      switch (method) {
        case "Page.getFrameTree":
          return { frameTree: { frame: { id: "main", loaderId: "doc-1" } } };
        case "Runtime.evaluate":
          if (call.includes("__commaAgent.resolveClick(")) {
            return { result: { value: { ref: "e1", next: 2, x: 40, y: 20 } } };
          }
          if (call.includes("__commaAgent.snapshot(")) {
            return {
              result: {
                value: {
                  next: 2,
                  text: '- paragraph "Deleted"',
                  title: "Shop",
                  url: "https://shop.example/",
                },
              },
            };
          }
          return { result: { value: { value: null } } };
        case "Input.dispatchMouseEvent":
          if (params?.type !== "mousePressed") return {};
          cdp.emit("Page.javascriptDialogOpening", {
            message: "Delete item?",
            type: "confirm",
          });
          return new Promise(() => undefined);
        case "Page.handleJavaScriptDialog":
          cdp.emit("Page.javascriptDialogClosed");
          return {};
        default:
          return {};
      }
    });

    await expect(
      harness.service.runClientAgentCommand("click", {
        tabId: "tab-a",
        target: "#delete",
      })
    ).resolves.toMatchObject({ dialog: { message: "Delete item?", type: "confirm" } });
    expect(cdp.isAttached()).toBe(true);
    expect(cdp.detach).not.toHaveBeenCalled();

    // Only the session that saw the dialog open can answer it.
    await expect(
      harness.service.runClientAgentCommand("dialog", {
        tabId: "tab-a",
        action: "accept",
      })
    ).resolves.toMatchObject({
      handledDialog: { message: "Delete item?" },
      snapshot: '- paragraph "Deleted"',
    });
    expect(cdp.attach).toHaveBeenCalledOnce();
    expect(cdp.sendCommand).toHaveBeenCalledWith("Page.handleJavaScriptDialog", {
      accept: true,
    });
    // Persistent presence stays attached after dialog closes until the idle lease expires.
    expect(cdp.detach).not.toHaveBeenCalled();
    expect(cdp.isAttached()).toBe(true);
    await clock.advanceTo(clock.now() + CLIENT_AGENT_PRESENCE_IDLE_MS);
    expect(cdp.detach).toHaveBeenCalledOnce();
    expect(cdp.isAttached()).toBe(false);
  });

  it("captures any retained tab by tab id, including a hidden tab", async () => {
    const harness = await createHarness();
    await harness.service.open({
      sessionId: "host-a",
      tabId: "tab-a",
      bounds: { height: 720, width: 420, x: 860, y: 0 },
      url: "https://example.com/a",
    });
    await harness.service.open({
      sessionId: "host-b",
      tabId: "tab-b",
      bounds: { height: 720, width: 420, x: 860, y: 0 },
      url: "https://example.com/b",
    });
    expect(harness.views[0]!.getVisible()).toBe(false);
    const pngImage = Buffer.from([1, 2, 3, 4]);
    harness.views[0]!.webContents.debugger.sendCommand.mockResolvedValueOnce({
      data: pngImage.toString("base64"),
    });

    await expect(
      harness.service.captureClientScreenshot({ tabId: "tab-a" })
    ).resolves.toMatchObject({
      pngImage,
      target: { tabId: "tab-a", visible: false },
    });
    expect(harness.views[0]!.webContents.debugger.sendCommand).toHaveBeenCalledWith(
      "Page.captureScreenshot",
      {
        captureBeyondViewport: false,
        format: "png",
        fromSurface: true,
      }
    );
    expect(harness.views[1]!.webContents.debugger.sendCommand).not.toHaveBeenCalled();
  });

  it("rejects screenshots above five MiB", async () => {
    const harness = await createHarness();
    await harness.service.open({
      sessionId: "host-a",
      tabId: "tab-a",
      bounds: { height: 720, width: 420, x: 860, y: 0 },
      url: "https://linear.app/",
    });
    const view = harness.views[0]!;
    view.webContents.debugger.sendCommand.mockResolvedValueOnce({
      data: Buffer.alloc(5 * 1024 * 1024 + 1).toString("base64"),
    });

    await expect(
      harness.service.captureClientScreenshot({ tabId: "tab-a" })
    ).rejects.toThrow(/decoded limit/i);
  });

  it("allows screenshots above the generic CDP result cap but below five MiB", async () => {
    const harness = await createHarness();
    await harness.service.open({
      sessionId: "host-a",
      tabId: "tab-a",
      bounds: { height: 720, width: 420, x: 860, y: 0 },
      url: "https://linear.app/",
    });
    const pngImage = Buffer.alloc(400 * 1024, 7);
    harness.views[0]!.webContents.debugger.sendCommand.mockResolvedValueOnce({
      data: pngImage.toString("base64"),
    });

    const screenshot = await harness.service.captureClientScreenshot({
      tabId: "tab-a",
    });

    expect(screenshot.target).toMatchObject({ tabId: "tab-a" });
    // Buffer#equals compares natively; Vitest's structural equality walks the
    // 400 KiB payload one element at a time and takes seconds under load.
    expect(screenshot.pngImage.byteLength).toBe(pngImage.byteLength);
    expect(screenshot.pngImage.equals(pngImage)).toBe(true);
  });

  it("does not let detach failure mask a primary CDP failure", async () => {
    const harness = await createHarness();
    await harness.service.open({
      sessionId: "host-a",
      bounds: { height: 720, width: 420, x: 860, y: 0 },
      url: "https://linear.app/",
    });
    const view = harness.views[0]!;
    view.webContents.debugger.sendCommand.mockRejectedValueOnce(
      new Error("primary CDP failure")
    );
    view.webContents.debugger.detach.mockImplementationOnce(() => {
      throw new Error("detach failure");
    });

    await expect(
      harness.service.sendClientCdpCommand({
        method: "Runtime.evaluate",
        params: {},
        tabId: "host-a",
      })
    ).rejects.toThrow("primary CDP failure");
  });

  it("bounds CDP commands by a wall timeout and always detaches", async () => {
    const harness = await createHarness();
    await harness.service.open({
      sessionId: "host-a",
      bounds: { height: 720, width: 420, x: 860, y: 0 },
      url: "https://linear.app/",
    });
    const view = harness.views[0]!;
    view.webContents.debugger.sendCommand.mockReturnValueOnce(
      new Promise(() => undefined)
    );

    vi.useFakeTimers();
    try {
      const request = harness.service.sendClientCdpCommand({
        method: "Runtime.evaluate",
        params: { expression: "new Promise(() => {})" },
        tabId: "host-a",
      });
      const rejection = expect(request).rejects.toThrow(/timed out/i);
      await vi.advanceTimersByTimeAsync(CLIENT_CDP_TIMEOUT_MS);
      await rejection;
      expect(view.webContents.debugger.detach).toHaveBeenCalledOnce();
    } finally {
      vi.useRealTimers();
    }
  });

  it("ends a timed-out agent command's session when Main detaches", async () => {
    const harness = await createHarness();
    await harness.service.open({
      sessionId: "host-a",
      bounds: { height: 720, width: 420, x: 860, y: 0 },
      url: "https://linear.app/",
    });
    const cdp = harness.views[0]!.webContents.debugger;
    cdp.sendCommand.mockReturnValueOnce(new Promise(() => undefined));

    vi.useFakeTimers();
    try {
      const request = harness.service.runClientAgentCommand("snapshot", {
        tabId: "host-a",
      });
      const rejection = expect(request).rejects.toThrow(/timed out/i);
      await vi.advanceTimersByTimeAsync(BROWSER_AGENT_COMMAND_TIMEOUT_MS);
      await rejection;
      expect(cdp.detach).toHaveBeenCalledOnce();
      expect(cdp.removeListener).toHaveBeenCalledWith("message", expect.any(Function));
      expect(cdp.removeListener).toHaveBeenCalledWith("detach", expect.any(Function));
    } finally {
      vi.useRealTimers();
    }
  });

  it("resizes the sidebar view immediately while an agent command is in flight and still serializes CDP on the same tab", async () => {
    const clock = new ManualMainClock();
    const harness = await createHarness({ clock });
    await harness.service.open({
      sessionId: "host-a",
      tabId: "tab-a",
      bounds: { height: 720, width: 420, x: 860, y: 0 },
      url: "https://linear.app/",
    });
    const view = harness.views[0]!;
    const cdp = view.webContents.debugger;
    let releaseAgentCdp!: (value: unknown) => void;
    let agentCdpStarted!: () => void;
    const agentStarted = new Promise<void>((resolve) => {
      agentCdpStarted = resolve;
    });
    const pngImage = Buffer.from([137, 80, 78, 71]);
    cdp.sendCommand.mockImplementation(async (method) => {
      if (method === "Page.getFrameTree") {
        agentCdpStarted();
        return new Promise((resolve) => {
          releaseAgentCdp = resolve;
        });
      }
      if (method === "Runtime.evaluate") {
        return {
          result: {
            value: {
              next: 1,
              text: '- heading "Linear"',
              title: "Linear",
              url: "https://linear.app/",
            },
          },
        };
      }
      if (method === "Page.captureScreenshot") {
        return { data: pngImage.toString("base64") };
      }
      return {};
    });

    const agentRequest = harness.service.runClientAgentCommand("snapshot", {
      tabId: "tab-a",
    });
    await agentStarted;

    // A second client command on the same tab queues behind the active debugger
    // session instead of racing on debugger.attach.
    const screenshotRequest = harness.service.captureClientScreenshot({
      tabId: "tab-a",
    });

    // Meanwhile, resizing the browser sidebar must apply immediately rather
    // than blocking behind the in-flight agent command.
    const widened = { height: 720, width: 640, x: 640, y: 0 };
    await harness.service.update({
      bounds: widened,
      sessionId: "host-a",
    });
    expect(view.getBounds()).toEqual(widened);

    releaseAgentCdp({ frameTree: { frame: { id: "main", loaderId: "doc-1" } } });
    await expect(agentRequest).resolves.toMatchObject({
      snapshot: '- heading "Linear"',
    });
    await expect(screenshotRequest).resolves.toMatchObject({ pngImage });
    expect(cdp.attach).toHaveBeenCalledOnce();
    expect(cdp.detach).not.toHaveBeenCalled();
    await clock.advanceTo(clock.now() + CLIENT_AGENT_PRESENCE_IDLE_MS);
    expect(cdp.detach).toHaveBeenCalledOnce();
  });

  it("arms new-document presence before openClientTab loads, reuses persistent CDP across commands, and cleanly deactivates after 30s idle", async () => {
    const clock = new ManualMainClock();
    const firstNavigation = deferred<unknown>();
    const order: string[] = [];
    let requested: BrowserSidebarOpenTabRequest | undefined;
    let nextScriptId = 1;
    const harness = await createHarness({
      clock,
      loadNavigation: async () => {
        order.push("loadURL");
        await firstNavigation.promise;
      },
      onClientOpenTabRequested: (_ownerWindowId, request) => {
        requested = request;
        return true;
      },
    });

    const opening = harness.service.openClientTab({ url: "https://example.com/start" });
    await harness.service.open({
      bounds: { height: 720, width: 420, x: 860, y: 0 },
      sessionId: "renderer-session",
      tabId: requested!.tabId,
      url: requested!.url,
    });
    const view = harness.views[0]!;
    const cdp = view.webContents.debugger;
    const addedBeforeLoad = cdp.sendCommand.mock.calls.filter(
      ([method]) => method === "Page.addScriptToEvaluateOnNewDocument"
    );
    expect(addedBeforeLoad.length).toBeGreaterThanOrEqual(2);
    expect(cdp.isAttached()).toBe(true);
    expect(
      addedBeforeLoad.some(([, params]) =>
        String(params?.source).includes('"mode":"enter"')
      )
    ).toBe(true);

    cdp.sendCommand.mockImplementation(async (method, params) => {
      if (method === "Page.addScriptToEvaluateOnNewDocument") {
        return { identifier: `script-${nextScriptId++}` };
      }
      if (method === "Page.getFrameTree") {
        return { frameTree: { frame: { id: "main", loaderId: "doc-1" } } };
      }
      if (method === "Page.createIsolatedWorld") {
        return { executionContextId: 7 };
      }
      if (method === "Runtime.evaluate") {
        const call = String(params?.expression ?? "")
          .split("\n")
          .at(-1)!;
        if (call.includes("__commaAgent.snapshot(")) {
          return {
            result: {
              value: {
                next: 2,
                text: '- button "Go" [e1]',
                title: "Start",
                url: "https://example.com/start",
              },
            },
          };
        }
        return { result: { value: { x: 210, y: 360 } } };
      }
      return {};
    });

    firstNavigation.resolve(undefined);
    await expect(opening).resolves.toMatchObject({ tabId: requested!.tabId });
    expect(order).toEqual(["loadURL"]);
    expect(
      cdp.sendCommand.mock.calls.some(
        ([method, params]) =>
          method === "Page.addScriptToEvaluateOnNewDocument" &&
          String(params?.source).includes('"mode":"steady"')
      )
    ).toBe(true);

    // Survives a 20s LLM thinking gap without detaching or deactivating.
    await clock.advanceTo(clock.now() + 20_000);
    expect(cdp.isAttached()).toBe(true);
    expect(cdp.detach).not.toHaveBeenCalled();

    // Next command reuses the same attached debugger session.
    await expect(
      harness.service.runClientAgentCommand("snapshot", { tabId: requested!.tabId })
    ).resolves.toMatchObject({ snapshot: '- button "Go" [e1]' });
    expect(cdp.attach).toHaveBeenCalledOnce();
    expect(cdp.detach).not.toHaveBeenCalled();

    // Stays attached up to 29s, then deactivates and detaches cleanly at 30s.
    expect(CLIENT_AGENT_PRESENCE_IDLE_MS).toBe(30_000);
    await clock.advanceTo(clock.now() + CLIENT_AGENT_PRESENCE_IDLE_MS - 1_000);
    expect(cdp.isAttached()).toBe(true);
    await clock.advanceTo(clock.now() + 1_000);
    expect(cdp.isAttached()).toBe(false);
    expect(cdp.detach).toHaveBeenCalledOnce();
    expect(
      cdp.sendCommand.mock.calls.some(
        ([method, params]) =>
          method === "Runtime.evaluate" &&
          String(params?.expression ?? "").includes("__commaAgentCursor.deactivate")
      )
    ).toBe(true);
    expect(
      cdp.sendCommand.mock.calls.some(
        ([method]) => method === "Page.removeScriptToEvaluateOnNewDocument"
      )
    ).toBe(true);
  });

  it("renews the 30s agent presence lease on captureClientScreenshot and sendClientCdpCommand without detaching", async () => {
    const clock = new ManualMainClock();
    const harness = await createHarness({ clock });
    await harness.service.open({
      sessionId: "host-a",
      tabId: "tab-a",
      bounds: { height: 720, width: 420, x: 860, y: 0 },
      url: "https://linear.app/",
    });
    const cdp = harness.views[0]!.webContents.debugger;
    const pngImage = Buffer.from([137, 80, 78, 71]);
    let nextScriptId = 1;
    cdp.sendCommand.mockImplementation(async (method, params) => {
      if (method === "Page.addScriptToEvaluateOnNewDocument") {
        return { identifier: `script-${nextScriptId++}` };
      }
      if (method === "Page.getFrameTree") {
        return { frameTree: { frame: { id: "main", loaderId: "doc-1" } } };
      }
      if (method === "Page.createIsolatedWorld") {
        return { executionContextId: 7 };
      }
      if (method === "Page.captureScreenshot") {
        return { data: pngImage.toString("base64") };
      }
      if (method === "Runtime.evaluate") {
        const expr = String(params?.expression ?? "");
        if (expr === "document.title") return { result: { value: "Linear" } };
        if (expr.includes("__commaAgent.snapshot(")) {
          return {
            result: {
              value: {
                next: 2,
                text: '- heading "Linear"',
                title: "Linear",
                url: "https://linear.app/",
              },
            },
          };
        }
        return { result: { value: { x: 210, y: 360 } } };
      }
      return {};
    });

    await harness.service.runClientAgentCommand("snapshot", { tabId: "tab-a" });
    await clock.advanceTo(clock.now() + 20_000);
    expect(cdp.isAttached()).toBe(true);

    // Screenshot reuses attachment, does NOT deactivate glow, and renews 30s lease.
    await expect(
      harness.service.captureClientScreenshot({ tabId: "tab-a" })
    ).resolves.toMatchObject({ pngImage });
    expect(cdp.attach).toHaveBeenCalledOnce();
    expect(cdp.detach).not.toHaveBeenCalled();

    // 40s after snapshot (20s after screenshot): still active.
    await clock.advanceTo(clock.now() + 20_000);
    expect(cdp.isAttached()).toBe(true);

    // Generic CDP command also renews the lease.
    await expect(
      harness.service.sendClientCdpCommand({
        method: "Runtime.evaluate",
        params: { expression: "document.title" },
        tabId: "tab-a",
      })
    ).resolves.toEqual({ result: { value: "Linear" } });
    expect(cdp.attach).toHaveBeenCalledOnce();
    await clock.advanceTo(clock.now() + 20_000);
    expect(cdp.isAttached()).toBe(true);

    // 30s idle after the last command cleanly deactivates and detaches.
    await clock.advanceTo(clock.now() + 10_000);
    expect(cdp.isAttached()).toBe(false);
    expect(cdp.detach).toHaveBeenCalledOnce();
  });

  it("keeps presence attached past 30s while a page dialog waits, then expires 30s after external dismissal", async () => {
    const clock = new ManualMainClock();
    const harness = await createHarness({ clock });
    await harness.service.open({
      sessionId: "host-a",
      tabId: "tab-a",
      bounds: { height: 720, width: 420, x: 860, y: 0 },
      url: "https://shop.example/",
    });
    const cdp = harness.views[0]!.webContents.debugger;
    cdp.sendCommand.mockImplementation(async (method, params) => {
      if (method === "Page.getFrameTree") {
        return { frameTree: { frame: { id: "main", loaderId: "doc-1" } } };
      }
      if (method === "Page.createIsolatedWorld") return { executionContextId: 7 };
      if (method === "Input.dispatchMouseEvent" && params?.type === "mousePressed") {
        cdp.emit("Page.javascriptDialogOpening", {
          message: "Confirm?",
          type: "confirm",
        });
        return new Promise(() => undefined);
      }
      return { result: { value: { x: 40, y: 20 } } };
    });

    await expect(
      harness.service.runClientAgentCommand("click", { tabId: "tab-a", x: 40, y: 20 })
    ).resolves.toMatchObject({ dialog: { message: "Confirm?", type: "confirm" } });

    await clock.advanceTo(clock.now() + 60_000);
    expect(cdp.isAttached()).toBe(true);
    expect(cdp.detach).not.toHaveBeenCalled();

    cdp.emit("Page.javascriptDialogClosed");
    await clock.advanceTo(clock.now() + 29_000);
    expect(cdp.isAttached()).toBe(true);
    await clock.advanceTo(clock.now() + 1_000);
    expect(cdp.isAttached()).toBe(false);
    expect(cdp.detach).toHaveBeenCalledOnce();
  });

  it("deactivates immediately on real human mouseDown or non-modifier keyDown while ignoring synthetic CDP input and hover/modifiers", async () => {
    const clock = new ManualMainClock();
    const harness = await createHarness({ clock });
    await harness.service.open({
      sessionId: "host-a",
      tabId: "tab-a",
      bounds: { height: 720, width: 420, x: 860, y: 0 },
      url: "https://linear.app/",
    });
    const view = harness.views[0]!;
    const cdp = view.webContents.debugger;
    let nextScriptId = 1;
    cdp.sendCommand.mockImplementation(async (method, params) => {
      if (method === "Page.addScriptToEvaluateOnNewDocument") {
        return { identifier: `script-${nextScriptId++}` };
      }
      if (method === "Page.getFrameTree") {
        return { frameTree: { frame: { id: "main", loaderId: "doc-1" } } };
      }
      if (method === "Page.createIsolatedWorld") return { executionContextId: 7 };
      if (method === "Input.dispatchMouseEvent" && params?.type === "mousePressed") {
        // Electron fires before-mouse-event for CDP synthetic mouse input too.
        view.emitStateChange("before-mouse-event", {}, { type: "mouseDown" });
        return {};
      }
      if (method === "Runtime.evaluate") {
        const expr = String(params?.expression ?? "");
        if (expr.includes("__commaAgent.snapshot(")) {
          return {
            result: {
              value: {
                next: 2,
                text: '- button "Save" [e1]',
                title: "Linear",
                url: "https://linear.app/",
              },
            },
          };
        }
        return { result: { value: { x: 40, y: 20 } } };
      }
      return {};
    });

    // Synthetic mouseDown during agent click must NOT be mistaken for human takeover.
    await harness.service.runClientAgentCommand("click", {
      tabId: "tab-a",
      x: 40,
      y: 20,
    });
    expect(cdp.isAttached()).toBe(true);
    expect(cdp.detach).not.toHaveBeenCalled();

    // Hover, bare modifier keys, and meta shortcuts do NOT take over.
    view.emitStateChange("before-mouse-event", {}, { type: "mouseMove" });
    view.emitStateChange("before-input-event", {}, { key: "Shift", type: "keyDown" });
    view.emitStateChange(
      "before-input-event",
      {},
      { key: "c", meta: true, type: "keyDown" }
    );
    await clock.advanceTo(clock.now() + 100);
    expect(cdp.isAttached()).toBe(true);

    // Real human mouseDown transitions directly from "agent" to "human" control:
    // deactivates glow/detaches CDP, keeps the control bar mounted in "human"
    // state without a 40px unmount jump, and locks out agent commands until return.
    view.emitStateChange("before-mouse-event", {}, { type: "mouseDown" });
    await clock.advanceTo(clock.now() + 10);
    expect(cdp.isAttached()).toBe(false);
    expect(cdp.detach).toHaveBeenCalledOnce();
    expect(harness.sidebarStates.at(-1)?.agentControl).toBe("human");
    expect(
      cdp.sendCommand.mock.calls.some(
        ([method, params]) =>
          method === "Runtime.evaluate" &&
          String(params?.expression ?? "").includes("__commaAgentCursor.deactivate")
      )
    ).toBe(true);
    await expect(
      harness.service.runClientAgentCommand("snapshot", { tabId: "tab-a" })
    ).resolves.toMatchObject({ error: "user_took_control", tabId: "tab-a" });

    // Return control, re-enter presence, and verify real human non-modifier keyDown takes over too.
    await harness.service.setAgentControl({ action: "return", sessionId: "host-a" });
    await harness.service.runClientAgentCommand("snapshot", { tabId: "tab-a" });
    expect(cdp.isAttached()).toBe(true);
    view.emitStateChange("before-input-event", {}, { key: "a", type: "keyDown" });
    await clock.advanceTo(clock.now() + 10);
    expect(cdp.isAttached()).toBe(false);
    expect(cdp.detach).toHaveBeenCalledTimes(2);
    expect(harness.sidebarStates.at(-1)?.agentControl).toBe("human");
  });

  it("aborts in-flight agent commands on explicit Take control, blocks further agent actions, and resumes on Return to agent", async () => {
    const clock = new ManualMainClock();
    const harness = await createHarness({ clock });
    await harness.service.open({
      sessionId: "host-a",
      tabId: "tab-a",
      bounds: { height: 720, width: 420, x: 860, y: 0 },
      url: "https://linear.app/",
    });
    const view = harness.views[0]!;
    const cdp = view.webContents.debugger;
    let scriptId = 0;
    cdp.sendCommand.mockImplementation(async (method, params) => {
      if (method === "Page.getFrameTree") {
        return { frameTree: { frame: { id: "main", loaderId: "doc-1" } } };
      }
      if (method === "Page.createIsolatedWorld") return { executionContextId: 1 };
      if (method === "Page.addScriptToEvaluateOnNewDocument") {
        return { identifier: `script-${++scriptId}` };
      }
      if (method === "Runtime.evaluate") {
        const expr = String(params?.expression ?? "");
        if (expr.includes("__commaAgentCursor.activate")) {
          return { result: { value: { x: 100, y: 80 } } };
        }
        if (expr.includes("__commaAgent.check(")) {
          return { result: { value: false } };
        }
        if (expr.includes("__commaAgent.snapshot(")) {
          return {
            result: {
              value: {
                next: 2,
                pageHeight: 720,
                scrollY: 0,
                text: '- button "Save" [e1]',
                title: "Linear",
                truncated: false,
                url: "https://linear.app/",
                viewportHeight: 720,
              },
            },
          };
        }
        return { result: { value: true } };
      }
      return {};
    });

    // Agent starts with a snapshot (creating refs for doc-1), then an in-flight wait.
    const initialSnap = await harness.service.runClientAgentCommand("snapshot", {
      tabId: "tab-a",
    });
    expect(initialSnap).toMatchObject({ tabId: "tab-a", title: "Linear" });

    const inFlightWait = harness.service.runClientAgentCommand("wait", {
      tabId: "tab-a",
      text: "Never appears",
      timeoutMs: 10_000,
    });
    await clock.advanceTo(clock.now() + 10);
    expect(cdp.isAttached()).toBe(true);
    expect(harness.sidebarStates.some((s) => s.agentControl === "agent")).toBe(true);

    // User clicks Take control while the agent command is mid-flight.
    const taken = await harness.service.setAgentControl({
      action: "take",
      sessionId: "host-a",
    });
    expect(taken.agentControl).toBe("human");
    expect(cdp.isAttached()).toBe(false);
    expect(view.webContents.focus).toHaveBeenCalled();
    expect(
      cdp.sendCommand.mock.calls.some(
        ([method, params]) =>
          method === "Runtime.evaluate" &&
          String(params?.expression ?? "").includes("__commaAgentCursor.deactivate")
      )
    ).toBe(true);

    // The in-flight wait resolves immediately with user_took_control.
    const abortedResult = await inFlightWait;
    expect(abortedResult).toMatchObject({
      error: "user_took_control",
      tabId: "tab-a",
    });

    // Subsequent agent commands, CDP commands, screenshots, and close-tab are refused while human holds control.
    const blocked = await harness.service.runClientAgentCommand("snapshot", {
      tabId: "tab-a",
    });
    expect(blocked).toMatchObject({
      error: "user_took_control",
      tabId: "tab-a",
    });
    await expect(harness.service.closeClientTab({ tabId: "tab-a" })).rejects.toThrow(
      /took control/i
    );
    await expect(
      harness.service.sendClientCdpCommand({
        method: "Runtime.evaluate",
        params: { expression: "1" },
        tabId: "tab-a",
      })
    ).rejects.toThrow(/took control/i);
    await expect(
      harness.service.captureClientScreenshot({ tabId: "tab-a" })
    ).rejects.toThrow(/took control/i);
    expect(cdp.isAttached()).toBe(false);

    // User clicks Return to agent -> control clears, pre-takeover refs are stale,
    // and a fresh snapshot lets the agent pick up right where it left off.
    const returned = await harness.service.setAgentControl({
      action: "return",
      sessionId: "host-a",
    });
    expect(returned.agentControl).toBeUndefined();

    // Taking control while a screenshot CDP command is already in flight must
    // reject with user_took_control without re-activating presence.
    let releaseScreenshot!: (value: unknown) => void;
    const origImpl = cdp.sendCommand.getMockImplementation()!;
    cdp.sendCommand.mockImplementation(async (method, params) => {
      if (method === "Page.captureScreenshot") {
        return new Promise((resolve) => {
          releaseScreenshot = resolve;
        });
      }
      return origImpl(method, params);
    });
    const inFlightShot = harness.service.captureClientScreenshot({ tabId: "tab-a" });
    await clock.advanceTo(clock.now() + 10);
    await harness.service.setAgentControl({ action: "take", sessionId: "host-a" });
    releaseScreenshot({ data: Buffer.from("png").toString("base64") });
    await expect(inFlightShot).rejects.toThrow(/took control/i);
    expect(cdp.isAttached()).toBe(false);
    cdp.sendCommand.mockImplementation(origImpl);
    await harness.service.setAgentControl({ action: "return", sessionId: "host-a" });

    const staleRefClick = await harness.service.runClientAgentCommand("click", {
      ref: "e1",
      tabId: "tab-a",
    });
    expect(staleRefClick).toMatchObject({
      error: "stale_element",
      tabId: "tab-a",
    });

    const resumed = await harness.service.runClientAgentCommand("snapshot", {
      tabId: "tab-a",
    });
    expect(resumed).toMatchObject({ tabId: "tab-a", title: "Linear" });
    expect("error" in resumed).toBe(false);
    expect(cdp.isAttached()).toBe(true);
  });

  it("lazily creates, positions, Z-orders, syncs settings, handles actions, and cleans up the floating agent-control overlay", async () => {
    const clock = new ManualMainClock();
    const harness = await createHarness({ clock, withAgentControlOverlay: true });

    await harness.service.open({
      bounds: { height: 600, width: 500, x: 400, y: 100 },
      sessionId: "host-a",
      tabId: "tab-a",
      url: "https://example.com/a",
      visible: true,
    });
    // Idle tab never allocates an overlay view.
    expect(harness.agentControlOverlayViews).toHaveLength(0);

    // Agent activates presence -> lazily creates one overlay view, hidden until ready+layout.
    const viewA = harness.views[0]!;
    const cdpA = viewA.webContents.debugger;
    cdpA.sendCommand.mockImplementation(async (method) => {
      if (method === "Page.getFrameTree") {
        return { frameTree: { frame: { id: "main", loaderId: "doc-1" } } };
      }
      if (method === "Page.createIsolatedWorld") return { executionContextId: 1 };
      if (method === "Page.addScriptToEvaluateOnNewDocument") {
        return { identifier: "script-1" };
      }
      return { result: { value: 1 } };
    });
    await harness.service.sendClientCdpCommand({
      method: "Runtime.evaluate",
      params: { expression: "1" },
      tabId: "tab-a",
    });
    expect(harness.agentControlOverlayViews).toHaveLength(1);
    const overlay = harness.agentControlOverlayViews[0]!;
    expect(overlay.webContents.loadURL).toHaveBeenCalledWith(
      "assets://./#/browser-agent-control"
    );
    expect(overlay.getVisible()).toBe(false);

    // Overlay reports ready -> Main pushes agentControl (presented: false) + clientSettings; still hidden until layout.
    overlay.emitStateChange("console-message", {
      message: `${browserAgentControlConsolePrefix}${JSON.stringify({ type: "ready" })}`,
    });
    expect(overlay.webContents.executeJavaScript).toHaveBeenCalledWith(
      expect.stringContaining('"agentControl":"agent"')
    );
    expect(overlay.webContents.executeJavaScript).toHaveBeenLastCalledWith(
      expect.stringContaining('"presented":false')
    );
    expect(overlay.getVisible()).toBe(false);

    // Overlay reports layout -> centered at bottom of browser bounds, shown, and presented with enter animation.
    const shownStatePromise = harness.nextState();
    overlay.emitStateChange("console-message", {
      message: `${browserAgentControlConsolePrefix}${JSON.stringify({
        height: 64,
        type: "layout",
        width: 260,
      })}`,
    });
    expect(overlay.getVisible()).toBe(true);
    expect(overlay.webContents.executeJavaScript).toHaveBeenLastCalledWith(
      expect.stringContaining('"presented":true')
    );
    expect(overlay.webContents.executeJavaScript).toHaveBeenLastCalledWith(
      expect.stringContaining('"animate":true')
    );
    expect(overlay.getBounds()).toEqual({
      height: 64,
      width: 260,
      x: 400 + (500 - 260) / 2,
      y: 100 + 600 - 64,
    });
    const shownState = await shownStatePromise;
    expect(shownState.agentControlOverlayActive).toBe(true);

    // Inspection composer hides the floating overlay while open and restores it on close.
    const composer = await harness.composerCreated;
    composer.emitStateChange("console-message", {
      message: `${browserInspectionComposerConsolePrefix}${JSON.stringify({ height: 88, type: "layout" })}`,
    });
    answerPageScripts(viewA.webContents, {
      rects: [{ height: 40, width: 120, x: 40, y: 40 }],
      selections: [
        {
          element: {
            attributes: {},
            rect: { height: 40, width: 120, x: 40, y: 40 },
            selector: "button",
            tagName: "button",
          },
          inspectionId: "inspect-overlay-hide",
          page: { url: "https://example.com/a" },
          status: "selected",
        },
      ],
    });
    const composerFocused = nextFocus(composer.webContents);
    const inspection = harness.service.inspect({
      action: "start",
      sessionId: "host-a",
    });
    await composerFocused;
    expect(overlay.getVisible()).toBe(false);
    composer.emitStateChange("console-message", {
      message: `${browserInspectionComposerConsolePrefix}${JSON.stringify({
        message: "Explain this button",
        type: "submit",
      })}`,
    });
    await expect(inspection).resolves.toMatchObject({ status: "selected" });
    // Temporary hide (inspection composer) preserves layoutReady and restores immediately without a new layout round-trip.
    expect(overlay.getVisible()).toBe(true);

    // Narrow viewport clamps width to browserBounds.width - 8 and pushes maxWidth.
    await harness.service.update({
      bounds: { height: 400, width: 220, x: 400, y: 100 },
      sessionId: "host-a",
    });
    expect(overlay.getVisible()).toBe(true);
    expect(overlay.webContents.executeJavaScript).toHaveBeenLastCalledWith(
      expect.stringContaining('"maxWidth":212')
    );
    expect(overlay.getBounds()).toEqual({
      height: 64,
      width: 212,
      x: 404,
      y: 100 + 400 - 64,
    });

    // Tiny viewport (<160w or <96h) hides overlay.
    await harness.service.update({
      bounds: { height: 400, width: 150, x: 400, y: 100 },
      sessionId: "host-a",
    });
    expect(overlay.getVisible()).toBe(false);

    // Restore normal bounds -> visible again.
    await harness.service.update({
      bounds: { height: 600, width: 500, x: 400, y: 100 },
      sessionId: "host-a",
    });
    expect(overlay.getVisible()).toBe(true);

    // Hiding tab (e.g. modal suppression) hides overlay and clears agentControlOverlayActive.
    const hiddenState = await harness.service.update({
      sessionId: "host-a",
      visible: false,
    });
    expect(overlay.getVisible()).toBe(false);
    expect(hiddenState.agentControlOverlayActive).toBeUndefined();

    // Showing tab restores immediately in the same turn without waiting for a new layout message.
    const restoredState = await harness.service.update({
      sessionId: "host-a",
      visible: true,
    });
    expect(overlay.getVisible()).toBe(true);
    expect(restoredState.agentControlOverlayActive).toBe(true);
    expect(harness.owner.children.at(-1)).toBe(overlay);

    // Switching to another idle tab hides the overlay without recreating it.
    await harness.service.open({
      bounds: { height: 600, width: 500, x: 400, y: 100 },
      sessionId: "host-b",
      tabId: "tab-b",
      url: "https://example.com/b",
      visible: true,
    });
    expect(harness.agentControlOverlayViews).toHaveLength(1);
    expect(overlay.getVisible()).toBe(false);

    // Switching back to tab-a raises the overlay above tab-a and waits for fresh layout,
    // then restores silently (animate: false) since tab-a already presented the pill.
    await harness.service.update({ sessionId: "host-a", visible: true });
    expect(overlay.getVisible()).toBe(false);
    expect(harness.owner.children.at(-1)).toBe(overlay);
    const tabARestoredState = harness.nextState(
      (state) => state.agentControlOverlayActive === true
    );
    overlay.emitStateChange("console-message", {
      message: `${browserAgentControlConsolePrefix}${JSON.stringify({
        height: 64,
        type: "layout",
        width: 260,
      })}`,
    });
    await tabARestoredState;
    expect(overlay.getVisible()).toBe(true);
    expect(lastOverlayDetail(overlay)).toMatchObject({
      agentControl: "agent",
      animate: false,
      sessionId: "host-a",
    });

    // Client settings change propagates to the overlay.
    const darkSettings: CommaClientSettings = {
      ...defaultCommaClientSettings,
      appearance: {
        ...defaultCommaClientSettings.appearance,
        theme: "dark",
      },
    };
    harness.emitClientSettings(darkSettings);
    expect(overlay.webContents.executeJavaScript).toHaveBeenLastCalledWith(
      expect.stringContaining('"theme":"dark"')
    );

    // Clicking Take control in the overlay switches to human and focuses page.
    const takeDetail = lastOverlayDetail(overlay);
    const takeStatePromise = harness.nextState();
    overlay.emitStateChange("console-message", {
      message: `${browserAgentControlConsolePrefix}${JSON.stringify({
        action: "take",
        generation: takeDetail.stateGeneration,
        sessionId: takeDetail.sessionId,
        type: "action",
      })}`,
    });
    const takenState = await takeStatePromise;
    expect(takenState.agentControl).toBe("human");
    expect(takenState.agentControlOverlayActive).toBe(true);
    expect(cdpA.isAttached()).toBe(false);
    expect(viewA.webContents.focus).toHaveBeenCalled();

    // Delayed overlay action for tab-a delivered after switching to human-controlled tab-b
    // is rejected by sessionId + stateGeneration fencing and mutates neither tab.
    const humanADetail = lastOverlayDetail(overlay);
    await harness.service.update({ sessionId: "host-b", visible: true });
    const viewB = harness.views[1]!;
    const cdpB = viewB.webContents.debugger;
    cdpB.sendCommand.mockImplementation(async (method) => {
      if (method === "Page.getFrameTree") {
        return { frameTree: { frame: { id: "main", loaderId: "doc-b" } } };
      }
      if (method === "Page.createIsolatedWorld") return { executionContextId: 1 };
      if (method === "Page.addScriptToEvaluateOnNewDocument") {
        return { identifier: "script-b" };
      }
      return { result: { value: 1 } };
    });
    await harness.service.sendClientCdpCommand({
      method: "Runtime.evaluate",
      params: { expression: "1" },
      tabId: "tab-b",
    });
    overlay.emitStateChange("console-message", {
      message: `${browserAgentControlConsolePrefix}${JSON.stringify({
        height: 64,
        type: "layout",
        width: 260,
      })}`,
    });
    await harness.service.setAgentControl({ action: "take", sessionId: "host-b" });
    overlay.emitStateChange("console-message", {
      message: `${browserAgentControlConsolePrefix}${JSON.stringify({
        action: "return",
        generation: humanADetail.stateGeneration,
        sessionId: "host-a",
        type: "action",
      })}`,
    });
    const bAfterStale = await harness.service.update({
      sessionId: "host-b",
      visible: true,
    });
    expect(bAfterStale.agentControl).toBe("human");
    expect(bAfterStale.agentControlReturnRevision).toBeUndefined();
    const aAfterStale = await harness.service.update({
      sessionId: "host-a",
      visible: true,
    });
    expect(aAfterStale.agentControl).toBe("human");
    expect(aAfterStale.agentControlReturnRevision).toBeUndefined();

    // Clicking Return to agent starts ontological exit animation (view stays visible
    // briefly while presented:false plays, then hides when overlay emits "exited"),
    // and increments agentControlReturnRevision once even on duplicate return clicks.
    const returnDetail = lastOverlayDetail(overlay);
    const returnStatePromise = harness.nextState(
      (state) => state.agentControlReturnRevision === 1
    );
    overlay.emitStateChange("console-message", {
      message: `${browserAgentControlConsolePrefix}${JSON.stringify({
        action: "return",
        generation: returnDetail.stateGeneration,
        sessionId: returnDetail.sessionId,
        type: "action",
      })}`,
    });
    const returnedState = await returnStatePromise;
    expect(returnedState.agentControl).toBeUndefined();
    expect(returnedState.agentControlReturnRevision).toBe(1);
    expect(returnedState.agentControlOverlayActive).toBeUndefined();
    // Still visible while exit transition plays with exitGeneration: 1.
    expect(overlay.getVisible()).toBe(true);
    expect(overlay.webContents.executeJavaScript).toHaveBeenLastCalledWith(
      expect.stringContaining('"exitGeneration":1')
    );

    // Stale generation is ignored; matching generation finishes exit and hides view.
    overlay.emitStateChange("console-message", {
      message: `${browserAgentControlConsolePrefix}${JSON.stringify({
        generation: 99,
        type: "exited",
      })}`,
    });
    expect(overlay.getVisible()).toBe(true);
    overlay.emitStateChange("console-message", {
      message: `${browserAgentControlConsolePrefix}${JSON.stringify({
        generation: 1,
        type: "exited",
      })}`,
    });
    expect(overlay.getVisible()).toBe(false);

    const duplicateReturn = await harness.service.setAgentControl({
      action: "return",
      sessionId: "host-a",
    });
    expect(duplicateReturn.agentControlReturnRevision).toBe(1);

    // Re-activating agent presence after return keeps overlay hidden until fresh layout.
    await harness.service.sendClientCdpCommand({
      method: "Runtime.evaluate",
      params: { expression: "2" },
      tabId: "tab-a",
    });
    expect(overlay.getVisible()).toBe(false);
    const reActivatedState = harness.nextState(
      (state) => state.agentControlOverlayActive === true
    );
    overlay.emitStateChange("console-message", {
      message: `${browserAgentControlConsolePrefix}${JSON.stringify({
        height: 64,
        type: "layout",
        width: 260,
      })}`,
    });
    await reActivatedState;
    expect(overlay.getVisible()).toBe(true);

    // Interrupting an in-flight exit with a new agent command cancels the exit timer
    // and keeps the overlay visible; a stale exited message is ignored.
    await harness.service.setAgentControl({ action: "take", sessionId: "host-a" });
    await harness.service.setAgentControl({ action: "return", sessionId: "host-a" });
    expect(overlay.getVisible()).toBe(true);
    await harness.service.sendClientCdpCommand({
      method: "Runtime.evaluate",
      params: { expression: "3" },
      tabId: "tab-a",
    });
    overlay.emitStateChange("console-message", {
      message: `${browserAgentControlConsolePrefix}${JSON.stringify({
        generation: 2,
        type: "exited",
      })}`,
    });
    await clock.advanceTo(clock.now() + 300);
    expect(overlay.getVisible()).toBe(true);

    // Clock fallback (260ms) finishes exit cleanly if the overlay never reports "exited".
    await harness.service.setAgentControl({ action: "take", sessionId: "host-a" });
    await harness.service.setAgentControl({ action: "return", sessionId: "host-a" });
    expect(overlay.getVisible()).toBe(true);
    await clock.advanceTo(clock.now() + 260);
    expect(overlay.getVisible()).toBe(false);

    // Hiding the tab (visible: false) during an in-flight exit hides immediately without leaking.
    await harness.service.sendClientCdpCommand({
      method: "Runtime.evaluate",
      params: { expression: "4" },
      tabId: "tab-a",
    });
    overlay.emitStateChange("console-message", {
      message: `${browserAgentControlConsolePrefix}${JSON.stringify({
        height: 64,
        type: "layout",
        width: 260,
      })}`,
    });
    expect(overlay.getVisible()).toBe(true);
    await harness.service.setAgentControl({ action: "take", sessionId: "host-a" });
    await harness.service.setAgentControl({ action: "return", sessionId: "host-a" });
    expect(overlay.getVisible()).toBe(true);
    await harness.service.update({ sessionId: "host-a", visible: false });
    expect(overlay.getVisible()).toBe(false);
    await harness.service.update({ sessionId: "host-a", visible: true });
    await harness.service.sendClientCdpCommand({
      method: "Runtime.evaluate",
      params: { expression: "5" },
      tabId: "tab-a",
    });
    overlay.emitStateChange("console-message", {
      message: `${browserAgentControlConsolePrefix}${JSON.stringify({
        height: 64,
        type: "layout",
        width: 260,
      })}`,
    });
    expect(overlay.getVisible()).toBe(true);

    // Closing and reopening the same sessionId keeps agentControlReturnRevision globally monotonic.
    const revBeforeClose = (
      await harness.service.setAgentControl({ action: "take", sessionId: "host-a" })
    ).agentControlReturnRevision;
    const revOnReturn = (
      await harness.service.setAgentControl({ action: "return", sessionId: "host-a" })
    ).agentControlReturnRevision!;
    expect(revOnReturn).toBeGreaterThan(revBeforeClose ?? 0);
    await harness.service.close({ sessionId: "host-a" });
    await harness.service.open({
      bounds: { height: 600, width: 500, x: 400, y: 100 },
      sessionId: "host-a",
      tabId: "tab-a",
      url: "https://example.com/a-reopened",
      visible: true,
    });
    const reopenedViewA = harness.views.at(-1)!;
    reopenedViewA.webContents.debugger.sendCommand.mockImplementation(
      async (method) => {
        if (method === "Page.getFrameTree") {
          return { frameTree: { frame: { id: "main", loaderId: "doc-reopened" } } };
        }
        if (method === "Page.createIsolatedWorld") return { executionContextId: 1 };
        if (method === "Page.addScriptToEvaluateOnNewDocument") {
          return { identifier: "script-reopened" };
        }
        return { result: { value: 1 } };
      }
    );
    await harness.service.sendClientCdpCommand({
      method: "Runtime.evaluate",
      params: { expression: "6" },
      tabId: "tab-a",
    });
    await harness.service.setAgentControl({ action: "take", sessionId: "host-a" });
    const revAfterReopen = (
      await harness.service.setAgentControl({ action: "return", sessionId: "host-a" })
    ).agentControlReturnRevision!;
    expect(revAfterReopen).toBe(revOnReturn + 1);
    await clock.advanceTo(clock.now() + 260);

    // Re-enter agent presence, then crash overlay -> immediately degrades to inline fallback
    // without rebuilding in a loop; a fresh control cycle later recovers a healthy overlay.
    await harness.service.sendClientCdpCommand({
      method: "Runtime.evaluate",
      params: { expression: "7" },
      tabId: "tab-a",
    });
    overlay.emitStateChange("console-message", {
      message: `${browserAgentControlConsolePrefix}${JSON.stringify({
        height: 64,
        type: "layout",
        width: 260,
      })}`,
    });
    expect(overlay.getVisible()).toBe(true);

    const unavailableStatePromise = harness.nextState(
      (state) => state.agentControlOverlayUnavailable === true
    );
    overlay.emitStateChange("render-process-gone", { reason: "crashed" });
    expect(overlay.webContents.close).toHaveBeenCalled();
    const unavailableState = await unavailableStatePromise;
    expect(unavailableState.agentControlOverlayUnavailable).toBe(true);
    expect(harness.agentControlOverlayViews).toHaveLength(1);

    // Return control clears unavailable so a brand-new control cycle can use the floating overlay again.
    await harness.service.setAgentControl({ action: "take", sessionId: "host-a" });
    await harness.service.setAgentControl({ action: "return", sessionId: "host-a" });
    await harness.service.sendClientCdpCommand({
      method: "Runtime.evaluate",
      params: { expression: "8" },
      tabId: "tab-a",
    });
    expect(harness.agentControlOverlayViews).toHaveLength(2);
    const freshOverlay = harness.agentControlOverlayViews[1]!;
    freshOverlay.emitStateChange("console-message", {
      message: `${browserAgentControlConsolePrefix}${JSON.stringify({ type: "ready" })}`,
    });
    freshOverlay.emitStateChange("console-message", {
      message: `${browserAgentControlConsolePrefix}${JSON.stringify({
        height: 64,
        type: "layout",
        width: 260,
      })}`,
    });
    expect(freshOverlay.getVisible()).toBe(true);

    // Disposing the owner window cleans up cleanly.
    await harness.service.disposeOwner("win_main");
    expect(freshOverlay.webContents.close).toHaveBeenCalled();
    await harness.service.dispose();
    expect(harness.releaseClientSettingsListener).toHaveBeenCalledOnce();
  });

  it("degrades immediately on ready-then-crash without rebuilding a second overlay view", async () => {
    const clock = new ManualMainClock();
    const harness = await createHarness({ clock, withAgentControlOverlay: true });

    await harness.service.open({
      bounds: { height: 600, width: 500, x: 400, y: 100 },
      sessionId: "host-a",
      tabId: "tab-a",
      url: "https://example.com/a",
      visible: true,
    });
    const viewA = harness.views[0]!;
    viewA.webContents.debugger.sendCommand.mockImplementation(async (method) => {
      if (method === "Page.getFrameTree") {
        return { frameTree: { frame: { id: "main", loaderId: "doc-1" } } };
      }
      if (method === "Page.createIsolatedWorld") return { executionContextId: 1 };
      if (method === "Page.addScriptToEvaluateOnNewDocument") {
        return { identifier: "script-1" };
      }
      return { result: { value: 1 } };
    });
    await harness.service.sendClientCdpCommand({
      method: "Runtime.evaluate",
      params: { expression: "1" },
      tabId: "tab-a",
    });
    await harness.service.setAgentControl({ action: "take", sessionId: "host-a" });
    expect(harness.agentControlOverlayViews).toHaveLength(1);

    const unavailablePromise = harness.nextState(
      (state) => state.agentControlOverlayUnavailable === true
    );
    const firstOverlay = harness.agentControlOverlayViews[0]!;
    firstOverlay.emitStateChange("console-message", {
      message: `${browserAgentControlConsolePrefix}${JSON.stringify({ type: "ready" })}`,
    });
    firstOverlay.emitStateChange("render-process-gone", { reason: "crashed" });
    const unavailableState = await unavailablePromise;
    expect(unavailableState.agentControlOverlayUnavailable).toBe(true);
    expect(harness.agentControlOverlayViews).toHaveLength(1);

    const returned = await harness.service.setAgentControl({
      action: "return",
      sessionId: "host-a",
    });
    expect(returned.agentControl).toBeUndefined();
    expect(returned.agentControlReturnRevision).toBe(1);
    const duplicate = await harness.service.setAgentControl({
      action: "return",
      sessionId: "host-a",
    });
    expect(duplicate.agentControlReturnRevision).toBe(1);

    await harness.service.dispose();
  });

  it("degrades immediately when presented:true executeJavaScript rejects after layout", async () => {
    const clock = new ManualMainClock();
    const harness = await createHarness({ clock, withAgentControlOverlay: true });

    await harness.service.open({
      bounds: { height: 600, width: 500, x: 400, y: 100 },
      sessionId: "host-a",
      tabId: "tab-a",
      url: "https://example.com/a",
      visible: true,
    });
    const viewA = harness.views[0]!;
    viewA.webContents.debugger.sendCommand.mockImplementation(async (method) => {
      if (method === "Page.getFrameTree") {
        return { frameTree: { frame: { id: "main", loaderId: "doc-1" } } };
      }
      if (method === "Page.createIsolatedWorld") return { executionContextId: 1 };
      if (method === "Page.addScriptToEvaluateOnNewDocument") {
        return { identifier: "script-1" };
      }
      return { result: { value: 1 } };
    });
    await harness.service.sendClientCdpCommand({
      method: "Runtime.evaluate",
      params: { expression: "1" },
      tabId: "tab-a",
    });
    await harness.service.setAgentControl({ action: "take", sessionId: "host-a" });
    expect(harness.agentControlOverlayViews).toHaveLength(1);

    const overlay = harness.agentControlOverlayViews[0]!;
    overlay.emitStateChange("console-message", {
      message: `${browserAgentControlConsolePrefix}${JSON.stringify({ type: "ready" })}`,
    });
    // Next push (presented: true after layout) rejects.
    overlay.webContents.executeJavaScript.mockRejectedValueOnce(
      new Error("present push rejected")
    );
    const unavailablePromise = harness.nextState(
      (state) => state.agentControlOverlayUnavailable === true
    );
    overlay.emitStateChange("console-message", {
      message: `${browserAgentControlConsolePrefix}${JSON.stringify({
        height: 64,
        type: "layout",
        width: 260,
      })}`,
    });
    const unavailableState = await unavailablePromise;
    expect(unavailableState.agentControlOverlayUnavailable).toBe(true);
    expect(harness.agentControlOverlayViews).toHaveLength(1);

    const returned = await harness.service.setAgentControl({
      action: "return",
      sessionId: "host-a",
    });
    expect(returned.agentControl).toBeUndefined();
    expect(returned.agentControlReturnRevision).toBe(1);

    await harness.service.dispose();
  });

  it("keeps the 3000ms startup watchdog armed across did-start-loading and degrades if ready never arrives", async () => {
    const clock = new ManualMainClock();
    const harness = await createHarness({ clock, withAgentControlOverlay: true });

    await harness.service.open({
      bounds: { height: 600, width: 500, x: 400, y: 100 },
      sessionId: "host-a",
      tabId: "tab-a",
      url: "https://example.com/a",
      visible: true,
    });
    const viewA = harness.views[0]!;
    viewA.webContents.debugger.sendCommand.mockImplementation(async (method) => {
      if (method === "Page.getFrameTree") {
        return { frameTree: { frame: { id: "main", loaderId: "doc-1" } } };
      }
      if (method === "Page.createIsolatedWorld") return { executionContextId: 1 };
      if (method === "Page.addScriptToEvaluateOnNewDocument") {
        return { identifier: "script-1" };
      }
      return { result: { value: 1 } };
    });
    await harness.service.sendClientCdpCommand({
      method: "Runtime.evaluate",
      params: { expression: "1" },
      tabId: "tab-a",
    });
    await harness.service.setAgentControl({ action: "take", sessionId: "host-a" });
    expect(harness.agentControlOverlayViews).toHaveLength(1);

    // Real Chromium emits did-start-loading during loadURL; watchdog must NOT be cancelled.
    const overlay = harness.agentControlOverlayViews[0]!;
    overlay.emitStateChange("did-start-loading");

    const unavailablePromise = harness.nextState(
      (state) => state.agentControlOverlayUnavailable === true
    );
    await clock.advanceTo(clock.now() + 3_000);
    const unavailableState = await unavailablePromise;
    expect(unavailableState.agentControlOverlayUnavailable).toBe(true);
    expect(harness.agentControlOverlayViews).toHaveLength(1);

    const returned = await harness.service.setAgentControl({
      action: "return",
      sessionId: "host-a",
    });
    expect(returned.agentControl).toBeUndefined();
    expect(returned.agentControlReturnRevision).toBe(1);

    await harness.service.dispose();
  });

  it("ignores stale executeJavaScript settlement across did-start-loading so the 3000ms watchdog still degrades", async () => {
    const clock = new ManualMainClock();
    const harness = await createHarness({ clock, withAgentControlOverlay: true });

    await harness.service.open({
      bounds: { height: 600, width: 500, x: 400, y: 100 },
      sessionId: "host-a",
      tabId: "tab-a",
      url: "https://example.com/a",
      visible: true,
    });
    const viewA = harness.views[0]!;
    viewA.webContents.debugger.sendCommand.mockImplementation(async (method) => {
      if (method === "Page.getFrameTree") {
        return { frameTree: { frame: { id: "main", loaderId: "doc-1" } } };
      }
      if (method === "Page.createIsolatedWorld") return { executionContextId: 1 };
      if (method === "Page.addScriptToEvaluateOnNewDocument") {
        return { identifier: "script-1" };
      }
      return { result: { value: 1 } };
    });
    await harness.service.sendClientCdpCommand({
      method: "Runtime.evaluate",
      params: { expression: "1" },
      tabId: "tab-a",
    });
    await harness.service.setAgentControl({ action: "take", sessionId: "host-a" });
    expect(harness.agentControlOverlayViews).toHaveLength(1);

    const overlay = harness.agentControlOverlayViews[0]!;
    overlay.emitStateChange("console-message", {
      message: `${browserAgentControlConsolePrefix}${JSON.stringify({ type: "ready" })}`,
    });

    const stalePresentPush = deferred<unknown>();
    overlay.webContents.executeJavaScript.mockReturnValueOnce(stalePresentPush.promise);
    overlay.emitStateChange("console-message", {
      message: `${browserAgentControlConsolePrefix}${JSON.stringify({
        height: 64,
        type: "layout",
        width: 260,
      })}`,
    });
    expect(overlay.getVisible()).toBe(true);

    // Reload starts before the previous document's presented:true push settles.
    overlay.emitStateChange("did-start-loading");
    expect(overlay.getVisible()).toBe(false);

    // Settling the stale push must NOT clear the new document's 3000ms watchdog.
    stalePresentPush.resolve(undefined);
    await Promise.resolve();
    await Promise.resolve();

    const unavailablePromise = harness.nextState(
      (state) => state.agentControlOverlayUnavailable === true
    );
    await clock.advanceTo(clock.now() + 3_000);
    const unavailableState = await unavailablePromise;
    expect(unavailableState.agentControlOverlayUnavailable).toBe(true);
    expect(harness.agentControlOverlayViews).toHaveLength(1);

    const returned = await harness.service.setAgentControl({
      action: "return",
      sessionId: "host-a",
    });
    expect(returned.agentControl).toBeUndefined();
    expect(returned.agentControlReturnRevision).toBe(1);
    const duplicate = await harness.service.setAgentControl({
      action: "return",
      sessionId: "host-a",
    });
    expect(duplicate.agentControlReturnRevision).toBe(1);

    await harness.service.dispose();
  });

  it("preserves per-tab degraded overlay state across switching to an idle tab and back", async () => {
    const clock = new ManualMainClock();
    const harness = await createHarness({ clock, withAgentControlOverlay: true });

    await harness.service.open({
      bounds: { height: 600, width: 500, x: 400, y: 100 },
      sessionId: "host-a",
      tabId: "tab-a",
      url: "https://example.com/a",
      visible: true,
    });
    await harness.service.open({
      bounds: { height: 600, width: 500, x: 400, y: 100 },
      sessionId: "host-b",
      tabId: "tab-b",
      url: "https://example.com/b",
      visible: false,
    });
    await harness.service.update({ sessionId: "host-a", visible: true });

    const viewA = harness.views[0]!;
    viewA.webContents.debugger.sendCommand.mockImplementation(async (method) => {
      if (method === "Page.getFrameTree") {
        return { frameTree: { frame: { id: "main", loaderId: "doc-1" } } };
      }
      if (method === "Page.createIsolatedWorld") return { executionContextId: 1 };
      if (method === "Page.addScriptToEvaluateOnNewDocument") {
        return { identifier: "script-1" };
      }
      return { result: { value: 1 } };
    });
    await harness.service.sendClientCdpCommand({
      method: "Runtime.evaluate",
      params: { expression: "1" },
      tabId: "tab-a",
    });
    await harness.service.setAgentControl({ action: "take", sessionId: "host-a" });
    expect(harness.agentControlOverlayViews).toHaveLength(1);

    const unavailablePromise = harness.nextState(
      (state) => state.agentControlOverlayUnavailable === true
    );
    harness.agentControlOverlayViews[0]!.emitStateChange("render-process-gone", {
      reason: "crashed",
    });
    expect((await unavailablePromise).agentControlOverlayUnavailable).toBe(true);
    expect(harness.agentControlOverlayViews).toHaveLength(1);

    // Switch to idle tab B, then back to degraded tab A: A stays degraded with no new view.
    await harness.service.update({ sessionId: "host-b", visible: true });
    const backToA = await harness.service.update({
      sessionId: "host-a",
      visible: true,
    });
    expect(backToA.agentControl).toBe("human");
    expect(backToA.agentControlOverlayUnavailable).toBe(true);
    expect(harness.agentControlOverlayViews).toHaveLength(1);

    await harness.service.dispose();
  });

  it("degrades safely when the debugger detaches externally and recovers on the next command", async () => {
    const clock = new ManualMainClock();
    const harness = await createHarness({ clock });
    await harness.service.open({
      sessionId: "host-a",
      tabId: "tab-a",
      bounds: { height: 720, width: 420, x: 860, y: 0 },
      url: "https://linear.app/",
    });
    const cdp = harness.views[0]!.webContents.debugger;
    cdp.sendCommand.mockImplementation(async (method, params) => {
      if (method === "Page.getFrameTree") {
        return { frameTree: { frame: { id: "main", loaderId: "doc-1" } } };
      }
      if (method === "Page.createIsolatedWorld") return { executionContextId: 7 };
      if (
        method === "Runtime.evaluate" &&
        String(params?.expression ?? "").includes("__commaAgent.snapshot(")
      ) {
        return {
          result: {
            value: {
              next: 2,
              text: '- heading "Linear"',
              title: "Linear",
              url: "https://linear.app/",
            },
          },
        };
      }
      return { result: { value: { x: 210, y: 360 } } };
    });

    await harness.service.runClientAgentCommand("snapshot", { tabId: "tab-a" });
    expect(cdp.isAttached()).toBe(true);

    // User opens DevTools: Chromium emits debugger detach.
    cdp.emitDetach("replaced_with_devtools");
    expect(cdp.detach).not.toHaveBeenCalled();

    // Stale idle timer must not run or throw after external detach.
    await clock.advanceTo(clock.now() + 60_000);
    expect(cdp.detach).not.toHaveBeenCalled();

    // Next agent command re-attaches cleanly after DevTools closes.
    await expect(
      harness.service.runClientAgentCommand("snapshot", { tabId: "tab-a" })
    ).resolves.toMatchObject({ snapshot: '- heading "Linear"' });
    expect(cdp.attach).toHaveBeenCalledTimes(2);
    expect(cdp.isAttached()).toBe(true);
  });

  it("does not abort an in-flight navigation when hiding a tab that has active agent presence", async () => {
    const clock = new ManualMainClock();
    let step2Navigation: ReturnType<typeof deferred<unknown>> | undefined;
    const harness = await createHarness({
      clock,
      loadNavigation: async (url) => {
        if (url === "https://example.com/step2" || url === "https://example.com/user") {
          step2Navigation = deferred<unknown>();
          await step2Navigation.promise;
        }
      },
    });
    await harness.service.open({
      sessionId: "host-a",
      tabId: "tab-a",
      bounds: { height: 720, width: 420, x: 860, y: 0 },
      url: "https://example.com/step1",
    });
    const view = harness.views[0]!;
    const cdp = view.webContents.debugger;
    cdp.sendCommand.mockImplementation(async (method, params) => {
      if (method === "Page.getFrameTree") {
        return { frameTree: { frame: { id: "main", loaderId: "doc-1" } } };
      }
      if (method === "Page.createIsolatedWorld") return { executionContextId: 7 };
      if (method === "Runtime.evaluate") {
        const expr = String(params?.expression ?? "");
        if (expr === "document.readyState !== 'loading'") {
          return { result: { value: true } };
        }
        if (expr.includes("__commaAgent.snapshot(")) {
          return {
            result: {
              value: {
                next: 2,
                text: '- heading "Step"',
                title: "Step",
                url: view.webContents.getURL(),
              },
            },
          };
        }
        return { result: { value: { x: 210, y: 360 } } };
      }
      return {};
    });

    await harness.service.runClientAgentCommand("snapshot", { tabId: "tab-a" });
    const navigating = harness.service.runClientAgentCommand("navigate", {
      tabId: "tab-a",
      url: "https://example.com/step2",
    });
    await clock.advanceTo(clock.now() + 10);

    // Hiding the view (e.g. renderer opens a DOM overlay) must not stop the agent's navigation.
    await harness.service.update({ sessionId: "host-a", visible: false });
    expect(view.webContents.stop).not.toHaveBeenCalled();

    step2Navigation!.resolve(undefined);
    await clock.advanceTo(clock.now() + 10);
    await clock.advanceTo(clock.now() + 200);
    await expect(navigating).resolves.toMatchObject({
      url: "https://example.com/step2",
    });

    // Once agent presence expires, hiding an ordinary user navigation still pauses it.
    await clock.advanceTo(clock.now() + CLIENT_AGENT_PRESENCE_IDLE_MS);
    expect(cdp.isAttached()).toBe(false);
    await harness.service.update({
      sessionId: "host-a",
      url: "https://example.com/user",
      visible: true,
    });
    await harness.service.update({ sessionId: "host-a", visible: false });
    expect(view.webContents.stop).toHaveBeenCalledOnce();
  });

  it("returns bounded inspected element context and can cancel selection", async () => {
    const harness = await createHarness();
    await harness.service.open({
      sessionId: "host-a",
      bounds: { height: 720, width: 420, x: 860, y: 0 },
      url: "https://example.com/start",
    });
    const executeJavaScript = harness.views[0]!.webContents.executeJavaScript;
    executeJavaScript.mockResolvedValueOnce({
      element: {
        attributes: { "aria-label": "Save", role: "button" },
        outerHTML: '<button aria-label="Save">Save</button>',
        rect: { height: 32, width: 80, x: 20, y: 40 },
        selector: "main > button",
        tagName: "button",
        text: "Save",
      },
      inspectionId: "inspection-1",
      page: { title: "Example", url: "https://example.com/start" },
      status: "selected",
      userMessage: "What does this do?",
    });

    await expect(
      harness.service.inspect({ action: "start", sessionId: "host-a" })
    ).resolves.toMatchObject({
      inspectionId: "inspection-1",
      status: "selected",
    });
    expect(executeJavaScript.mock.calls.at(-1)?.[0]).toContain(
      "comma-browser-sidebar-element-inspector"
    );

    const pendingSelection = deferred<unknown>();
    const selecting = deferred<void>();
    executeJavaScript.mockImplementationOnce(() => {
      selecting.resolve();
      return pendingSelection.promise;
    });
    const inspection = harness.service.inspect({
      action: "start",
      sessionId: "host-a",
    });
    await selecting.promise;
    expect(executeJavaScript.mock.calls.at(-1)?.[0]).toContain(
      "comma-browser-sidebar-element-inspector"
    );
    await expect(
      harness.service.inspect({ action: "cancel", sessionId: "host-a" })
    ).resolves.toEqual({ status: "cancelled" });
    expect(executeJavaScript.mock.calls.at(-1)?.[0]).toContain(".cancel()");
    pendingSelection.resolve({ status: "cancelled" });
    await expect(inspection).resolves.toEqual({ status: "cancelled" });
  });

  it("captures the on-screen part of a zoomed element, scaled to the longest edge a model reads", async () => {
    const harness = await createHarness();
    await harness.service.open({
      sessionId: "host-a",
      bounds: { height: 720, width: 420, x: 860, y: 40 },
      url: "https://example.com/start",
    });
    const composer = await harness.composerCreated;
    composer.emitStateChange("console-message", {
      message: `${browserInspectionComposerConsolePrefix}${JSON.stringify({ height: 88, type: "layout" })}`,
    });
    const page = harness.views[0]!.webContents;
    page.getZoomFactor.mockReturnValue(2);
    const captured = fakePageImage(new Uint8Array([1]), {
      height: 1_280,
      width: 3_136,
    });
    page.capturePage.mockResolvedValueOnce(captured);
    answerPageScripts(page, {
      rects: [{ height: 1_000, width: 300, x: 150, y: 40 }],
      selections: [
        {
          element: {
            attributes: {},
            rect: { height: 1_000, width: 300, x: 150, y: 40 },
            selector: "main",
            tagName: "main",
          },
          inspectionId: "inspection-zoomed",
          page: { url: "https://example.com/start" },
          status: "selected",
        },
      ],
    });

    const focused = nextFocus(composer.webContents);
    const result = harness.service.inspect({ action: "start", sessionId: "host-a" });
    await focused;
    composer.emitStateChange("console-message", {
      message: `${browserInspectionComposerConsolePrefix}${JSON.stringify({ message: "What is this?", type: "submit" })}`,
    });

    await expect(result).resolves.toMatchObject({
      screenshot: new Uint8Array([1]),
      status: "selected",
    });
    // CSS pixels times the zoom, cut to the 420x720 view.
    expect(page.capturePage).toHaveBeenCalledWith({
      height: 640,
      width: 120,
      x: 300,
      y: 80,
    });
    expect(captured.resize).toHaveBeenCalledWith({
      height: 640,
      quality: "best",
      width: 1_568,
    });
  });

  it("sends no screenshot of an element that moved while it was captured", async () => {
    const harness = await createHarness();
    await harness.service.open({
      sessionId: "host-a",
      bounds: { height: 720, width: 420, x: 860, y: 40 },
      url: "https://example.com/start",
    });
    const composer = await harness.composerCreated;
    composer.emitStateChange("console-message", {
      message: `${browserInspectionComposerConsolePrefix}${JSON.stringify({ height: 88, type: "layout" })}`,
    });
    const page = harness.views[0]!.webContents;
    // A scroll between reading the element's place and copying the frame.
    answerPageScripts(page, {
      rects: [
        { height: 32, width: 80, x: 20, y: 40 },
        { height: 32, width: 80, x: 20, y: 10 },
      ],
      selections: [
        {
          element: {
            attributes: {},
            rect: { height: 32, width: 80, x: 20, y: 40 },
            selector: "button",
            tagName: "button",
          },
          inspectionId: "inspection-moved",
          page: { url: "https://example.com/start" },
          status: "selected",
        },
      ],
    });

    const focused = nextFocus(composer.webContents);
    const result = harness.service.inspect({ action: "start", sessionId: "host-a" });
    await focused;
    composer.emitStateChange("console-message", {
      message: `${browserInspectionComposerConsolePrefix}${JSON.stringify({ message: "What is this?", type: "submit" })}`,
    });

    const selected = await result;
    expect(selected).toMatchObject({
      status: "selected",
      userMessage: "What is this?",
    });
    expect(page.capturePage).toHaveBeenCalledOnce();
    expect(selected).not.toHaveProperty("screenshot");
  });

  it("places the shared composer beside the selected element and returns its prompt", async () => {
    const harness = await createHarness();
    await harness.service.open({
      sessionId: "host-a",
      bounds: { height: 720, width: 420, x: 860, y: 40 },
      url: "https://example.com/start",
    });
    const composer = await harness.composerCreated;
    expect(composer.webContents.loadURL).toHaveBeenCalledWith(
      "assets://./#/browser-inspection-composer"
    );
    expect(composer.webContents.setWindowOpenHandler).toHaveBeenCalledOnce();
    composer.emitStateChange("console-message", {
      message: `${browserInspectionComposerConsolePrefix}${JSON.stringify({ height: 88, type: "layout" })}`,
    });
    // The page scrolled after the click: the capture follows the element to where it is now.
    answerPageScripts(harness.views[0]!.webContents, {
      rects: [{ height: 32, width: 80, x: 20, y: 52 }],
      selections: [
        {
          element: {
            attributes: { role: "button" },
            outerHTML: "<button>Save</button>",
            rect: { height: 32, width: 80, x: 20, y: 40 },
            selector: "main > button",
            tagName: "button",
            text: "Save",
          },
          inspectionId: "inspection-overlay",
          page: { title: "Example", url: "https://example.com/start" },
          status: "selected",
        },
      ],
    });

    const focused = nextFocus(composer.webContents);
    const result = harness.service.inspect({ action: "start", sessionId: "host-a" });
    const escapedNavigation = composer.emitNavigation(
      "will-navigate",
      "https://example.com/escape"
    );
    expect(escapedNavigation.preventDefault).toHaveBeenCalledOnce();
    await focused;
    expect(composer.webContents.focus).toHaveBeenCalledOnce();
    expect(composer.setBounds).toHaveBeenLastCalledWith({
      height: 88,
      width: 396,
      x: 872,
      y: 124,
    });
    composer.emitStateChange("console-message", {
      message: `${browserInspectionComposerConsolePrefix}${JSON.stringify({ message: "Explain this", type: "submit" })}`,
    });

    await expect(result).resolves.toMatchObject({
      inspectionId: "inspection-overlay",
      screenshot: new Uint8Array([137, 80, 78, 71]),
      status: "selected",
      userMessage: "Explain this",
    });
    // The element as the page showed it, captured before its outline returns.
    expect(harness.views[0]!.webContents.capturePage).toHaveBeenCalledWith({
      height: 32,
      width: 80,
      x: 20,
      y: 52,
    });
    expect(
      harness.views[0]!.webContents.executeJavaScript.mock.calls.map(
        ([source]) => source
      )
    ).toContain("globalThis.commaBrowserSidebarElementInspector?.highlight();");
    expect(harness.owner.children).toEqual([harness.views[0], composer]);
    expect(composer.setVisible).toHaveBeenLastCalledWith(false);
    expect(composer.webContents.close).not.toHaveBeenCalled();

    harness.views[0]!.webContents.executeJavaScript.mockResolvedValueOnce({
      element: {
        attributes: {},
        outerHTML: "<a>Learn more</a>",
        rect: { height: 24, width: 90, x: 40, y: 120 },
        selector: "main > a",
        tagName: "a",
        text: "Learn more",
      },
      inspectionId: "inspection-overlay-reused",
      page: { title: "Example", url: "https://example.com/start" },
      status: "selected",
    });
    const refocused = nextFocus(composer.webContents);
    const reusedResult = harness.service.inspect({
      action: "start",
      sessionId: "host-a",
    });
    await refocused;
    expect(composer.webContents.focus).toHaveBeenCalledTimes(2);
    expect(harness.composerViews).toHaveLength(1);
    composer.emitStateChange("console-message", {
      message: `${browserInspectionComposerConsolePrefix}${JSON.stringify({ message: "Why this link?", type: "submit" })}`,
    });
    await expect(reusedResult).resolves.toMatchObject({
      inspectionId: "inspection-overlay-reused",
      status: "selected",
      userMessage: "Why this link?",
    });
    expect(composer.webContents.loadURL).toHaveBeenCalledOnce();
  });

  it("restores an active composer after its renderer reloads", async () => {
    const harness = await createHarness();
    await harness.service.open({
      sessionId: "host-a",
      bounds: { height: 720, width: 420, x: 860, y: 40 },
      url: "https://example.com/start",
    });
    const composer = await harness.composerCreated;
    composer.emitStateChange("console-message", {
      message: `${browserInspectionComposerConsolePrefix}${JSON.stringify({ height: 76, type: "layout" })}`,
    });
    harness.views[0]!.webContents.executeJavaScript.mockResolvedValueOnce({
      element: {
        attributes: {},
        outerHTML: "<textarea>Draft</textarea>",
        rect: { height: 80, width: 240, x: 20, y: 40 },
        selector: "textarea",
        tagName: "textarea",
        text: "Draft",
      },
      inspectionId: "inspection-reloaded",
      page: { title: "Example", url: "https://example.com/start" },
      status: "selected",
    });

    const focused = nextFocus(composer.webContents);
    const result = harness.service.inspect({ action: "start", sessionId: "host-a" });
    await focused;
    expect(composer.webContents.focus).toHaveBeenCalledOnce();

    // Main restores the open composer as soon as the reloaded renderer reports
    // its layout.
    composer.emitStateChange("did-start-loading");
    composer.emitStateChange("console-message", {
      message: `${browserInspectionComposerConsolePrefix}${JSON.stringify({ height: 88, type: "layout" })}`,
    });

    expect(composer.webContents.focus).toHaveBeenCalledTimes(2);
    expect(composer.setVisible).toHaveBeenLastCalledWith(true);
    expect(composer.webContents.executeJavaScript).toHaveBeenLastCalledWith(
      expect.stringContaining("resetDraft: false")
    );

    composer.emitStateChange("console-message", {
      message: `${browserInspectionComposerConsolePrefix}${JSON.stringify({ message: "Recovered prompt", type: "submit" })}`,
    });
    await expect(result).resolves.toMatchObject({
      inspectionId: "inspection-reloaded",
      status: "selected",
      userMessage: "Recovered prompt",
    });
  });

  it("identifies a missing tab and a page that changed during inspection", async () => {
    const { service, views } = await createHarness();
    const sessionId = "host-a";
    await expect(service.showPermissions({ sessionId })).resolves.toMatchObject({
      status: "unavailable",
      code: "tab_unavailable",
    });
    await expect(
      service.inspect({ action: "start", sessionId })
    ).resolves.toMatchObject({
      status: "unavailable",
      code: "page_unavailable",
    });
    await service.open({
      sessionId,
      bounds: { height: 720, width: 420, x: 860, y: 40 },
      url: "https://example.com/start",
    });
    views[0]!.webContents.executeJavaScript.mockRejectedValueOnce(
      new Error("Page changed")
    );
    await expect(
      service.inspect({ action: "start", sessionId })
    ).resolves.toMatchObject({
      status: "unavailable",
      code: "page_changed",
    });
  });

  it.each([
    "composer_unavailable",
    "composer_activation_failed",
    "composer_closed",
  ] as const)("settles inspection with %s", async (code) => {
    const harness = await createHarness({
      withComposer: code !== "composer_unavailable",
    });
    await harness.service.open({
      sessionId: "host-a",
      bounds: { height: 720, width: 420, x: 860, y: 40 },
      url: "https://example.com/start",
    });
    harness.views[0]!.webContents.executeJavaScript.mockResolvedValueOnce({
      element: {
        attributes: {},
        outerHTML: "<button>Save</button>",
        rect: { height: 32, width: 80, x: 20, y: 40 },
        selector: "button",
        tagName: "button",
        text: "Save",
      },
      inspectionId: "inspection-destroyed",
      page: { url: "https://example.com/start" },
      status: "selected",
    });

    const result = harness.service.inspect({ action: "start", sessionId: "host-a" });
    if (code !== "composer_unavailable") {
      const composer = await harness.composerCreated;
      const focused = nextFocus(composer.webContents);
      if (code === "composer_activation_failed")
        composer.webContents.executeJavaScript.mockRejectedValueOnce(
          new Error("Activation failed")
        );
      composer.emitStateChange("console-message", {
        message: `${browserInspectionComposerConsolePrefix}${JSON.stringify({ height: 76, type: "layout" })}`,
      });
      await focused;
      expect(composer.webContents.focus).toHaveBeenCalledOnce();
      if (code === "composer_closed")
        composer.webContents.close({ waitForBeforeUnload: false });
    }
    await expect(result).resolves.toEqual({
      code,
      reason:
        code === "composer_closed"
          ? "The element composer closed before the prompt was sent."
          : expect.any(String),
      status: "unavailable",
    });
    if (code !== "composer_activation_failed")
      expect(harness.owner.children).toEqual([harness.views[0]]);
  });

  it("returns from a dismissed selection to selection mode until bare Escape exits", async () => {
    const harness = await createHarness();
    await harness.service.open({
      sessionId: "host-a",
      bounds: { height: 720, width: 420, x: 860, y: 40 },
      url: "https://example.com/start",
    });
    const composer = await harness.composerCreated;
    composer.emitStateChange("console-message", {
      message: `${browserInspectionComposerConsolePrefix}${JSON.stringify({ height: 76, type: "layout" })}`,
    });

    const bareSelection = deferred<unknown>();
    const pageContents = harness.views[0]!.webContents;
    answerPageScripts(pageContents, {
      rects: [{ height: 32, width: 80, x: 20, y: 40 }],
      selections: [
        {
          element: {
            attributes: {},
            outerHTML: "<button>Save</button>",
            rect: { height: 32, width: 80, x: 20, y: 40 },
            selector: "button",
            tagName: "button",
            text: "Save",
          },
          inspectionId: "inspection-dismissed",
          page: { url: "https://example.com/start" },
          status: "selected",
        },
        bareSelection.promise,
      ],
    });

    const focused = nextFocus(composer.webContents);
    const result = harness.service.inspect({ action: "start", sessionId: "host-a" });
    await focused;
    expect(composer.webContents.focus).toHaveBeenCalledOnce();
    const reselecting = nextFocus(pageContents);
    composer.emitStateChange("console-message", {
      message: `${browserInspectionComposerConsolePrefix}${JSON.stringify({ type: "cancel" })}`,
    });

    await reselecting;
    expect(pageContents.focus).toHaveBeenCalledTimes(2);
    expect(bareSelection.settled()).toBe(false);
    expect(composer.setVisible).toHaveBeenLastCalledWith(false);

    bareSelection.resolve({ status: "cancelled" });
    await expect(result).resolves.toEqual({ status: "cancelled" });
    expect(harness.composerViews).toHaveLength(1);
  });

  it("atomically distinguishes fresh link intent from a retained-history restore", async () => {
    const harness = await createHarness();
    const bounds = { height: 720, width: 420, x: 860, y: 0 };
    await harness.service.open({
      bounds,
      navigationRevision: 1,
      sessionId: "host-a",
      url: "https://example.com/old",
    });
    const view = harness.views[0]!;
    await harness.service.update({
      sessionId: "host-a",
      url: "https://example.com/history",
    });

    await harness.service.open({
      bounds,
      navigationRevision: 1,
      sessionId: "host-a",
      url: "https://example.com/old",
    });
    expect(view.webContents.getURL()).toBe("https://example.com/history");
    expect(view.webContents.loadURL).toHaveBeenCalledTimes(2);

    await harness.service.open({
      bounds,
      navigationRevision: 2,
      sessionId: "host-a",
      url: "https://example.com/new",
    });
    expect(view.webContents.getURL()).toBe("https://example.com/new");
    expect(view.webContents.loadURL).toHaveBeenLastCalledWith(
      "https://example.com/new"
    );
    expect(view.webContents.loadURL).toHaveBeenCalledTimes(3);
  });

  it("resumes a first navigation interrupted by a same-revision viewport remount", async () => {
    const firstNavigation = deferred<unknown>();
    const resumedNavigation = deferred<unknown>();
    const loadNavigation = vi
      .fn<(url: string) => Promise<unknown>>()
      .mockReturnValueOnce(firstNavigation.promise)
      .mockReturnValueOnce(resumedNavigation.promise);
    const harness = await createHarness({ loadNavigation });
    const bounds = { height: 720, width: 420, x: 860, y: 0 };
    const input = {
      bounds,
      navigationRevision: 1,
      sessionId: "host-a",
      url: "https://example.com/first",
    };

    await harness.service.open(input);
    await harness.service.update({ sessionId: "host-a", visible: false });
    await harness.service.open(input);

    expect(harness.createView).toHaveBeenCalledOnce();
    expect(loadNavigation).toHaveBeenCalledTimes(2);
    expect(loadNavigation).toHaveBeenNthCalledWith(2, "https://example.com/first");

    firstNavigation.resolve(undefined);
    resumedNavigation.resolve(undefined);
    await Promise.resolve();
    await Promise.resolve();
  });

  it("repeats a reload or history step that hiding the view stopped before its page loaded", async () => {
    const harness = await createHarness();
    await harness.service.open({
      bounds: { height: 720, width: 420, x: 860, y: 0 },
      sessionId: "host-a",
      url: "https://example.com/one",
    });
    const view = harness.views[0]!;
    await harness.service.update({
      sessionId: "host-a",
      url: "https://example.com/two",
    });

    // A dialog hides the view while the reload it asked for is still in flight.
    await harness.service.navigate({ sessionId: "host-a", action: "reload" });
    await harness.service.update({ sessionId: "host-a", visible: false });
    view.emitStateChange("did-stop-loading");
    expect(view.webContents.stop).toHaveBeenCalledOnce();
    await harness.service.update({ sessionId: "host-a", visible: true });
    expect(view.webContents.reload).toHaveBeenCalledTimes(2);

    // A reload that committed still loads its document: hiding the view stops
    // that load, and showing the view reloads the page instead of leaving it blank.
    view.emitStateChange("did-navigate");
    await harness.service.update({ sessionId: "host-a", visible: false });
    view.emitStateChange("did-stop-loading");
    await harness.service.update({ sessionId: "host-a", visible: true });
    expect(view.webContents.reload).toHaveBeenCalledTimes(3);

    // A reload whose page stopped loading is done: showing the view again does not repeat it.
    view.emitStateChange("did-navigate");
    view.emitStateChange("did-stop-loading");
    await harness.service.update({ sessionId: "host-a", visible: false });
    await harness.service.update({ sessionId: "host-a", visible: true });
    expect(view.webContents.reload).toHaveBeenCalledTimes(3);

    // A stopped back step is taken again, not turned into a reload.
    harness.views[0]!.webContents.navigationHistory.goBack.mockImplementationOnce(
      () => {}
    );
    await harness.service.navigate({ sessionId: "host-a", action: "back" });
    await harness.service.update({ sessionId: "host-a", visible: false });
    await harness.service.update({ sessionId: "host-a", visible: true });
    expect(view.webContents.navigationHistory.goBack).toHaveBeenCalledTimes(2);
    expect(view.webContents.getURL()).toBe("https://example.com/one");
    expect(view.webContents.reload).toHaveBeenCalledTimes(3);
  });

  it("removes native views when the owner renderer reloads or exits", async () => {
    const harness = await createHarness();
    const bounds = { height: 720, width: 420, x: 860, y: 0 };
    await harness.service.open({
      bounds,
      sessionId: "host-a",
      url: "https://example.com/a",
    });
    await harness.service.open({
      bounds,
      sessionId: "host-b",
      url: "https://example.com/b",
    });

    harness.owner.emitDidStartNavigation({ isInPlace: true, isMainFrame: true });
    expect(harness.owner.children).toHaveLength(2);

    // Teardown unregisters a tab's surface last, after removing and closing its view.
    const reloaded = harness.nextSurfaces((list) => list.views.length === 0);
    harness.owner.emitDidStartNavigation({ isInPlace: false, isMainFrame: true });
    await reloaded;
    expect(harness.owner.children).toEqual([]);
    expect(harness.views[0]?.webContents.close).toHaveBeenCalledOnce();
    expect(harness.views[1]?.webContents.close).toHaveBeenCalledOnce();

    await harness.service.open({
      bounds,
      sessionId: "host-c",
      url: "https://example.com/c",
    });
    const exited = harness.nextSurfaces((list) => list.views.length === 0);
    harness.owner.emitRenderProcessGone();
    await exited;
    expect(harness.owner.children).toEqual([]);
    expect(harness.views[2]?.webContents.close).toHaveBeenCalledOnce();
  });

  it("drives browser history, reload, stop, and publishes navigation state", async () => {
    const harness = await createHarness();
    await harness.service.open({
      sessionId: "host-a",
      bounds: { height: 720, width: 420, x: 860, y: 0 },
      url: "https://example.com/one",
    });
    const view = harness.views[0]!;
    await harness.service.update({
      sessionId: "host-a",
      url: "https://example.com/two",
    });

    await expect(
      harness.service.navigate({ sessionId: "host-a", action: "back" })
    ).resolves.toMatchObject({
      canGoBack: false,
      canGoForward: true,
      url: "https://example.com/one",
    });
    await harness.service.navigate({ sessionId: "host-a", action: "forward" });
    expect(view.webContents.getURL()).toBe("https://example.com/two");

    await harness.service.navigate({ sessionId: "host-a", action: "reload" });
    await harness.service.navigate({ sessionId: "host-a", action: "stop" });
    expect(view.webContents.reload).toHaveBeenCalledOnce();
    expect(view.webContents.stop).toHaveBeenCalledOnce();

    const loading = harness.nextState();
    view.emitStateChange("did-start-loading");
    expect(await loading).toMatchObject({
      active: true,
      canGoBack: true,
      title: "Page title",
      url: "https://example.com/two",
    });

    view.emitNavigation("will-navigate", "https://example.com/two");
    const failed = harness.nextState();
    view.emitStateChange(
      "did-fail-load",
      {},
      -105,
      "Name not resolved",
      "https://example.com/two",
      true
    );
    expect(await failed).toMatchObject({ reason: "Name not resolved" });
  });

  it("lets stop, hide, close, owner disposal, and service disposal preempt a pending load", async () => {
    const pendingNavigation = deferred<unknown>();
    const harness = await createHarness({
      loadNavigation: () => pendingNavigation.promise,
    });
    const bounds = { height: 720, width: 420, x: 860, y: 0 };

    await harness.service.open({
      bounds,
      sessionId: "host-a",
      url: "https://example.com/hang",
    });
    await expect(
      harness.service.navigate({ action: "stop", sessionId: "host-a" })
    ).resolves.toMatchObject({ active: true });
    await expect(
      harness.service.update({ sessionId: "host-a", visible: false })
    ).resolves.toMatchObject({ active: true, visible: false });
    await expect(harness.service.close({ sessionId: "host-a" })).resolves.toMatchObject(
      { active: false }
    );

    await harness.service.open({
      bounds,
      sessionId: "host-b",
      url: "https://example.com/hang",
    });
    await expect(harness.service.disposeOwner("win_main")).resolves.toMatchObject({
      active: false,
    });

    await harness.service.open({
      bounds,
      sessionId: "host-c",
      url: "https://example.com/hang",
    });
    await expect(harness.service.dispose()).resolves.toBeUndefined();
    expect(
      harness.views.every(
        (view) =>
          view.webContents.stop.mock.calls.length > 0 &&
          view.webContents.close.mock.calls.length > 0
      )
    ).toBe(true);
  });

  it("does not inject inspection cancellation while an idle page is closing", async () => {
    const harness = await createHarness();
    await harness.service.open({
      bounds: { height: 720, width: 420, x: 860, y: 0 },
      sessionId: "idle-inspection-host",
      url: "https://example.com/hang",
    });
    const executeJavaScript = harness.views[0]!.webContents.executeJavaScript;
    await harness.composerCreated;
    executeJavaScript.mockClear();

    await expect(harness.service.reset()).resolves.toBeUndefined();

    expect(executeJavaScript).not.toHaveBeenCalled();
    expect(harness.owner.children).toEqual([]);
  });

  it("serializes a reopen behind an in-flight close so one owner never holds two views", async () => {
    const harness = await createHarness();
    await harness.service.open({
      sessionId: "host-a",
      bounds: { height: 720, width: 420, x: 860, y: 0 },
      url: "https://example.com/one",
    });
    const destroyingStarted = deferred<void>();
    const releaseDestroying = deferred<void>();
    const updateView = harness.surfaces.updateView.bind(harness.surfaces);
    vi.spyOn(harness.surfaces, "updateView").mockImplementation(
      async (viewId, expectedView, patch) => {
        if (patch.lifecycle === "destroying") {
          destroyingStarted.resolve();
          await releaseDestroying.promise;
        }
        return updateView(viewId, expectedView, patch);
      }
    );

    const closing = harness.service.close({ sessionId: "host-a" });
    await destroyingStarted.promise;
    const reopening = harness.service.open({
      sessionId: "host-a",
      bounds: { height: 700, width: 440, x: 840, y: 0 },
      url: "https://example.org/two",
    });
    await Promise.resolve();

    expect(harness.createView).toHaveBeenCalledOnce();
    expect(harness.owner.children).toEqual([harness.views[0]]);

    releaseDestroying.resolve();
    await closing;
    await reopening;
    expect(harness.createView).toHaveBeenCalledTimes(2);
    expect(harness.owner.children).toEqual([harness.views[1]]);
  });

  it("isolates history and visibility for multiple chat-host sessions", async () => {
    const harness = await createHarness();
    await harness.service.open({
      sessionId: "host-a",
      bounds: { height: 720, width: 420, x: 860, y: 0 },
      url: "https://example.com/one",
    });
    await harness.service.update({
      sessionId: "host-a",
      url: "https://example.org/two",
    });
    await harness.service.open({
      sessionId: "host-b",
      bounds: { height: 680, width: 460, x: 820, y: 10 },
      url: "https://example.net/one",
    });
    await harness.service.update({
      sessionId: "host-b",
      url: "https://example.net/two",
    });
    expect(harness.views[0]?.getVisible()).toBe(false);
    expect(harness.views[1]?.getVisible()).toBe(true);

    await expect(
      harness.service.open({
        sessionId: "host-a",
        bounds: { height: 720, width: 420, x: 860, y: 0 },
        url: "https://example.com/one",
      })
    ).resolves.toMatchObject({
      canGoBack: true,
      url: "https://example.org/two",
    });
    await harness.service.navigate({ action: "back", sessionId: "host-a" });
    expect(harness.views[0]?.webContents.getURL()).toBe("https://example.com/one");

    await expect(
      harness.service.open({
        sessionId: "host-b",
        bounds: { height: 680, width: 460, x: 820, y: 10 },
        url: "https://example.net/one",
      })
    ).resolves.toMatchObject({
      canGoBack: true,
      url: "https://example.net/two",
    });
    await harness.service.navigate({ action: "back", sessionId: "host-b" });
    expect(harness.views[1]?.webContents.getURL()).toBe("https://example.net/one");
    expect(harness.createView).toHaveBeenCalledTimes(2);
  });

  it("bounds native sessions with a main-owned LRU and recreates evicted hosts", async () => {
    const harness = await createHarness();
    const bounds = { height: 720, width: 420, x: 860, y: 0 };

    for (let index = 0; index <= maxBrowserSidebarSessionsPerOwner; index += 1) {
      await harness.service.open({
        bounds,
        sessionId: `host-${index}`,
        url: `https://example.com/${index}`,
      });
    }

    expect(harness.owner.children).toHaveLength(maxBrowserSidebarSessionsPerOwner);
    expect(harness.views[0]?.webContents.close).toHaveBeenCalledOnce();
    await expect(harness.surfaces.state()).resolves.toMatchObject({
      views: expect.arrayContaining([
        expect.objectContaining({
          role: "browser-sidebar",
        }),
      ]),
    });
    expect((await harness.surfaces.state()).views).toHaveLength(
      maxBrowserSidebarSessionsPerOwner
    );

    await harness.service.open({
      bounds,
      sessionId: "host-0",
      url: "https://example.org/revisited",
    });

    expect(harness.createView).toHaveBeenCalledTimes(
      maxBrowserSidebarSessionsPerOwner + 2
    );
    expect(harness.views.at(-1)?.webContents.loadURL).toHaveBeenCalledWith(
      "https://example.org/revisited"
    );
    expect((await harness.surfaces.state()).views).toHaveLength(
      maxBrowserSidebarSessionsPerOwner
    );
  });

  it("closes the exact renderer victim before admission and preserves another host's history", async () => {
    const harness = await createHarness();
    const bounds = { height: 720, width: 420, x: 860, y: 0 };

    await harness.service.open({
      bounds,
      sessionId: "protected-host-active",
      url: "https://example.com/protected-one",
    });
    const protectedView = harness.views[0]!;
    await harness.service.update({
      sessionId: "protected-host-active",
      url: "https://example.com/protected-two",
    });
    await expect(
      harness.service.navigate({
        action: "back",
        sessionId: "protected-host-active",
      })
    ).resolves.toMatchObject({
      canGoForward: true,
      url: "https://example.com/protected-one",
    });

    await harness.service.open({
      bounds,
      sessionId: "renderer-selected-victim",
      url: "https://example.com/victim",
    });
    const victimView = harness.views[1]!;
    for (let index = 0; index < maxBrowserSidebarSessionsPerOwner - 2; index += 1) {
      await harness.service.open({
        bounds,
        sessionId: `capacity-host-${index}`,
        url: `https://example.com/capacity-${index}`,
      });
    }
    expect(harness.owner.children).toHaveLength(maxBrowserSidebarSessionsPerOwner);

    const destroyingStarted = deferred<void>();
    const releaseDestroying = deferred<void>();
    const updateView = harness.surfaces.updateView.bind(harness.surfaces);
    vi.spyOn(harness.surfaces, "updateView").mockImplementation(
      async (viewId, expectedView, patch) => {
        if (
          viewId.includes(encodeURIComponent("renderer-selected-victim")) &&
          patch.lifecycle === "destroying"
        ) {
          destroyingStarted.resolve();
          await releaseDestroying.promise;
        }
        return updateView(viewId, expectedView, patch);
      }
    );

    const admitting = harness.service.open({
      bounds,
      closeBeforeOpenSessionIds: ["renderer-selected-victim"],
      sessionId: "newly-admitted-page",
      url: "https://example.com/admitted",
    });
    await Promise.race([
      destroyingStarted.promise,
      admitting.then(() => {
        throw new Error("The replacement was admitted before its victim closed.");
      }),
    ]);

    expect(harness.createView).toHaveBeenCalledTimes(maxBrowserSidebarSessionsPerOwner);
    expect(protectedView.webContents.close).not.toHaveBeenCalled();
    expect(victimView.webContents.close).not.toHaveBeenCalled();

    releaseDestroying.resolve();
    await expect(admitting).resolves.toMatchObject({
      active: true,
      sessionId: "newly-admitted-page",
      url: "https://example.com/admitted",
    });

    expect(victimView.webContents.close).toHaveBeenCalledOnce();
    expect(protectedView.webContents.close).not.toHaveBeenCalled();
    expect(harness.createView).toHaveBeenCalledTimes(
      maxBrowserSidebarSessionsPerOwner + 1
    );
    expect(harness.owner.children).toHaveLength(maxBrowserSidebarSessionsPerOwner);
    await expect(
      harness.service.navigate({
        action: "forward",
        sessionId: "protected-host-active",
      })
    ).resolves.toMatchObject({
      canGoBack: true,
      url: "https://example.com/protected-two",
    });
    expect(harness.views[0]).toBe(protectedView);
    expect(protectedView.webContents.getURL()).toBe(
      "https://example.com/protected-two"
    );
  });

  it("drains every exact victim before admission when an earlier teardown report fails", async () => {
    const harness = await createHarness();
    const bounds = { height: 720, width: 420, x: 860, y: 0 };

    await harness.service.open({
      bounds,
      sessionId: "victim-a",
      url: "https://example.com/a",
    });
    await harness.service.open({
      bounds,
      sessionId: "victim-b",
      url: "https://example.com/b",
    });
    const [victimA, victimB] = harness.views;
    const updateView = harness.surfaces.updateView.bind(harness.surfaces);
    let rejectedFirstDestroyingReport = false;
    vi.spyOn(harness.surfaces, "updateView").mockImplementation(
      async (viewId, expectedView, patch) => {
        if (
          !rejectedFirstDestroyingReport &&
          viewId.includes(encodeURIComponent("victim-a")) &&
          patch.lifecycle === "destroying"
        ) {
          rejectedFirstDestroyingReport = true;
          throw new Error("surface destroying report failed");
        }
        return updateView(viewId, expectedView, patch);
      }
    );

    await expect(
      harness.service.open({
        bounds,
        closeBeforeOpenSessionIds: ["victim-a", "victim-b"],
        sessionId: "replacement",
        url: "https://example.com/replacement",
      })
    ).resolves.toMatchObject({
      active: true,
      sessionId: "replacement",
      url: "https://example.com/replacement",
    });

    expect(rejectedFirstDestroyingReport).toBe(true);
    expect(victimA?.webContents.close).toHaveBeenCalledOnce();
    expect(victimB?.webContents.close).toHaveBeenCalledOnce();
    expect(harness.owner.children).toEqual([harness.views[2]]);
    expect((await harness.surfaces.state()).views).toHaveLength(1);
  });

  it("stops at a physically live exact head and admits only after a later full retry", async () => {
    const harness = await createHarness();
    const bounds = { height: 720, width: 420, x: 860, y: 0 };
    await harness.service.open({
      bounds,
      sessionId: "live-victim",
      url: "https://example.com/live-victim",
    });
    await harness.service.open({
      bounds,
      sessionId: "drained-victim",
      url: "https://example.com/drained-victim",
    });
    const [liveVictim, drainedVictim] = harness.views;
    liveVictim?.webContents.close.mockImplementationOnce(() => {
      throw new Error("close failed before destroying WebContents");
    });

    await expect(
      harness.service.open({
        bounds,
        closeBeforeOpenSessionIds: ["live-victim", "drained-victim"],
        sessionId: "retry-replacement",
        url: "https://example.com/retry-replacement",
      })
    ).resolves.toMatchObject({
      active: false,
      reasonCode: "capacity",
      sessionId: "retry-replacement",
    });

    expect(harness.createView).toHaveBeenCalledTimes(2);
    expect(liveVictim?.webContents.isDestroyed()).toBe(false);
    expect(liveVictim?.webContents.close).toHaveBeenCalledOnce();
    expect(drainedVictim?.webContents.close).not.toHaveBeenCalled();
    expect(drainedVictim?.webContents.isDestroyed()).toBe(false);
    await expect(
      harness.service.update({ bounds, sessionId: "live-victim" })
    ).resolves.toMatchObject({ active: true, sessionId: "live-victim" });
    await expect(
      harness.service.update({ bounds, sessionId: "drained-victim" })
    ).resolves.toMatchObject({ active: true, sessionId: "drained-victim" });

    await expect(
      harness.service.open({
        bounds,
        closeBeforeOpenSessionIds: ["live-victim", "drained-victim"],
        sessionId: "retry-replacement",
        url: "https://example.com/retry-replacement",
      })
    ).resolves.toMatchObject({
      active: true,
      sessionId: "retry-replacement",
      url: "https://example.com/retry-replacement",
    });

    expect(liveVictim?.webContents.close).toHaveBeenCalledTimes(2);
    expect(liveVictim?.webContents.isDestroyed()).toBe(true);
    expect(drainedVictim?.webContents.close).toHaveBeenCalledOnce();
    expect(drainedVictim?.webContents.isDestroyed()).toBe(true);
    expect(harness.createView).toHaveBeenCalledTimes(3);
    expect(harness.owner.children).toEqual([harness.views[2]]);
    expect((await harness.surfaces.state()).views).toHaveLength(1);
  });

  it("closes through the captured WebContents handle when the view getter disappears", async () => {
    const harness = await createHarness({
      dropWebContentsFromViewOnDestroy: true,
    });
    const sessionId = "unstable-view-web-contents-getter";
    await harness.service.open({
      bounds: { height: 720, width: 420, x: 860, y: 0 },
      sessionId,
      url: "https://example.com/unstable-view-web-contents-getter",
    });
    const view = harness.views[0]!;
    const webContents = view.webContents;

    await expect(harness.service.close({ sessionId })).resolves.toMatchObject({
      active: false,
      sessionId,
    });

    expect(webContents.close).toHaveBeenCalledOnce();
    expect(webContents.isDestroyed()).toBe(true);
    expect(view.webContents).toBeUndefined();
    expect((await harness.surfaces.state()).views).toEqual([]);
  });

  it("publishes inactive after an explicit close releases capacity but teardown reporting fails", async () => {
    const harness = await createHarness();
    const sessionId = "close-report-failure";
    await harness.service.open({
      bounds: { height: 720, width: 420, x: 860, y: 0 },
      sessionId,
      url: "https://example.com/close-report-failure",
    });
    const updateView = harness.surfaces.updateView.bind(harness.surfaces);
    vi.spyOn(harness.surfaces, "updateView").mockImplementation(
      async (viewId, expectedView, patch) => {
        if (patch.lifecycle === "destroying") {
          throw new Error("destroying state publication failed");
        }
        return updateView(viewId, expectedView, patch);
      }
    );

    await expect(harness.service.close({ sessionId })).rejects.toThrow(
      "destroying state publication failed"
    );

    expect(harness.views[0]?.webContents.close).toHaveBeenCalledOnce();
    expect(harness.sidebarStates.at(-1)).toEqual({
      active: false,
      available: true,
      sessionId,
    });
  });

  it("publishes inactive when external destruction cleanup reporting fails", async () => {
    const harness = await createHarness();
    const sessionId = "external-destroy-report-failure";
    await harness.service.open({
      bounds: { height: 720, width: 420, x: 860, y: 0 },
      sessionId,
      url: "https://example.com/external-destroy-report-failure",
    });
    vi.spyOn(harness.surfaces, "unregisterView").mockRejectedValueOnce(
      new Error("surface unregister failed")
    );

    const closed = harness.nextState();
    harness.views[0]?.webContents.close({ waitForBeforeUnload: false });

    expect(await closed).toEqual({
      active: false,
      available: true,
      sessionId,
    });
    await expect(
      harness.service.update({
        bounds: { height: 700, width: 400, x: 880, y: 10 },
        sessionId,
      })
    ).resolves.toMatchObject({ active: false, sessionId });
  });

  it("returns a retryable capacity state for an empty renderer fence without evicting an unrelated session", async () => {
    const harness = await createHarness();
    const bounds = { height: 720, width: 420, x: 860, y: 0 };

    for (let index = 0; index < maxBrowserSidebarSessionsPerOwner; index += 1) {
      await harness.service.open({
        bounds,
        sessionId: `retained-session-${index}`,
        url: `https://example.com/retained-${index}`,
      });
    }
    const oldestRetainedView = harness.views[0]!;

    await expect(
      harness.service.open({
        bounds,
        closeBeforeOpenSessionIds: [],
        sessionId: "fenced-admission-without-room",
        url: "https://example.com/not-admitted",
      })
    ).resolves.toEqual({
      active: false,
      available: true,
      reason: "Waiting for an older browser sidebar session to finish closing.",
      reasonCode: "capacity",
      sessionId: "fenced-admission-without-room",
    });

    expect(harness.createView).toHaveBeenCalledTimes(maxBrowserSidebarSessionsPerOwner);
    expect(harness.owner.children).toHaveLength(maxBrowserSidebarSessionsPerOwner);
    expect(oldestRetainedView.webContents.close).not.toHaveBeenCalled();
    expect(harness.sidebarStates.at(-1)).toMatchObject({
      active: false,
      reasonCode: "capacity",
      sessionId: "fenced-admission-without-room",
    });
  });

  it("returns the retryable capacity result when capacity event delivery fails", async () => {
    const harness = await createHarness({
      onBrowserSidebarStateChanged: (state) => {
        if (state.reasonCode === "capacity") {
          throw new Error("capacity event delivery failed");
        }
      },
    });
    const bounds = { height: 720, width: 420, x: 860, y: 0 };
    for (let index = 0; index < maxBrowserSidebarSessionsPerOwner; index += 1) {
      await harness.service.open({
        bounds,
        sessionId: `event-failure-retained-${index}`,
        url: `https://example.com/event-failure-${index}`,
      });
    }

    await expect(
      harness.service.open({
        bounds,
        closeBeforeOpenSessionIds: [],
        sessionId: "event-failure-capacity-blocked",
        url: "https://example.com/event-failure-blocked",
      })
    ).resolves.toMatchObject({
      active: false,
      available: true,
      reasonCode: "capacity",
      sessionId: "event-failure-capacity-blocked",
    });
    expect(harness.createView).toHaveBeenCalledTimes(maxBrowserSidebarSessionsPerOwner);
  });

  it("ignores superseded and cancelled navigation settlements", async () => {
    const hangingNavigation = deferred<unknown>();
    const loadNavigation = vi.fn((url: string) =>
      url.endsWith("/hang") ? hangingNavigation.promise : Promise.resolve()
    );
    const harness = await createHarness({ loadNavigation });
    const bounds = { height: 720, width: 420, x: 860, y: 0 };

    await harness.service.open({
      bounds,
      sessionId: "host-a",
      url: "https://example.com/hang",
    });
    const recovered = await harness.service.update({
      sessionId: "host-a",
      url: "https://example.com/recovered",
    });
    expect(recovered).toMatchObject({
      url: "https://example.com/recovered",
    });
    expect(recovered).not.toHaveProperty("reason");

    const lateFailure = harness.nextState();
    harness.views[0]?.emitStateChange(
      "did-fail-load",
      {},
      -105,
      "Late failure from the superseded page",
      "https://example.com/hang",
      true
    );
    await lateFailure;
    expect(harness.sidebarStates.at(-1)).toMatchObject({
      url: "https://example.com/recovered",
    });
    expect(harness.sidebarStates.at(-1)).not.toHaveProperty("reason");

    hangingNavigation.reject(new Error("ERR_ABORTED"));
    await Promise.resolve();
    await Promise.resolve();
    const reopened = await harness.service.update({
      sessionId: "host-a",
      visible: true,
    });
    expect(reopened).toMatchObject({
      url: "https://example.com/recovered",
    });
    expect(reopened).not.toHaveProperty("reason");

    const stoppedNavigation = deferred<unknown>();
    const stoppedHarness = await createHarness({
      loadNavigation: () => stoppedNavigation.promise,
    });
    await stoppedHarness.service.open({
      bounds,
      sessionId: "host-b",
      url: "https://example.com/hang",
    });
    await stoppedHarness.service.navigate({
      action: "stop",
      sessionId: "host-b",
    });
    const stoppedFailure = stoppedHarness.nextState();
    stoppedHarness.views[0]?.emitStateChange(
      "did-fail-load",
      {},
      -105,
      "Late failure after stop",
      "https://example.com/hang",
      true
    );
    await stoppedFailure;
    expect(stoppedHarness.sidebarStates.at(-1)).not.toHaveProperty("reason");
    stoppedNavigation.reject(new Error("ERR_ABORTED"));
    await Promise.resolve();
    await Promise.resolve();
    const hidden = await stoppedHarness.service.update({
      sessionId: "host-b",
      visible: false,
    });
    expect(hidden).toMatchObject({
      visible: false,
    });
    expect(hidden).not.toHaveProperty("reason");

    const currentCancellation = deferred<unknown>();
    const currentHarness = await createHarness({
      loadNavigation: () => currentCancellation.promise,
    });
    await currentHarness.service.open({
      bounds,
      sessionId: "host-c",
      url: "https://example.com/recovered",
    });
    currentCancellation.reject(new Error("(-3) loading recovered page"));
    await Promise.resolve();
    await Promise.resolve();
    const current = await currentHarness.service.update({
      bounds,
      sessionId: "host-c",
    });
    expect(current).toMatchObject({
      url: "https://example.com/recovered",
    });
    expect(current).not.toHaveProperty("reason");
  });

  it("keeps redirects in the current generation and ignores subframe redirect targets", async () => {
    const bounds = { height: 720, width: 420, x: 860, y: 0 };
    const mainRedirectNavigation = deferred<unknown>();
    const mainRedirectHarness = await createHarness({
      loadNavigation: () => mainRedirectNavigation.promise,
    });
    await mainRedirectHarness.service.open({
      bounds,
      sessionId: "main-redirect",
      url: "https://example.com/redirect-start",
    });
    mainRedirectHarness.views[0]?.emitNavigation(
      "will-redirect",
      "https://example.com/redirect-target",
      { isMainFrame: true }
    );
    const mainRedirectFailure = mainRedirectHarness.nextState();
    mainRedirectNavigation.reject(new Error("main redirect navigation failed"));
    expect(await mainRedirectFailure).toMatchObject({
      reason: "main redirect navigation failed",
    });

    const subframeRedirectNavigation = deferred<unknown>();
    const subframeRedirectHarness = await createHarness({
      loadNavigation: () => subframeRedirectNavigation.promise,
    });
    await subframeRedirectHarness.service.open({
      bounds,
      sessionId: "subframe-redirect",
      url: "https://example.com/main-frame",
    });
    subframeRedirectHarness.views[0]?.emitNavigation(
      "will-redirect",
      "https://example.com/iframe-target",
      { isMainFrame: false }
    );
    const subframeRedirectFailure = subframeRedirectHarness.nextState();
    subframeRedirectNavigation.reject(new Error("current main navigation failed"));
    expect(await subframeRedirectFailure).toMatchObject({
      reason: "current main navigation failed",
    });
  });

  it("rejects unsafe direct calls before allocating a view", async () => {
    const harness = await createHarness();

    await expect(
      harness.service.open({
        sessionId: "host-a",
        bounds: { height: 720, width: 420, x: 860, y: 0 },
        url: "javascript:alert(1)",
      })
    ).rejects.toThrow();
    await expect(
      harness.service.open({
        sessionId: "host-a",
        bounds: { height: 0, width: 420, x: 860, y: 0 },
        url: "https://example.com",
      })
    ).rejects.toThrow();

    expect(harness.createView).not.toHaveBeenCalled();
    expect(harness.owner.children).toEqual([]);
  });

  it("keeps an initial navigation failure active so a later URL can recover", async () => {
    const loadNavigation = vi
      .fn<(url: string) => Promise<unknown>>()
      .mockRejectedValueOnce(new Error("navigation failed"))
      .mockResolvedValue(undefined);
    const harness = await createHarness({
      loadNavigation,
    });

    await expect(
      harness.service.open({
        sessionId: "host-a",
        bounds: { height: 720, width: 420, x: 860, y: 0 },
        url: "https://unavailable.example",
      })
    ).resolves.toMatchObject({
      active: true,
      reason: "navigation failed",
    });

    const view = harness.views[0]!;
    await expect(
      harness.service.update({
        sessionId: "host-a",
        url: "https://example.com/recovered",
      })
    ).resolves.toMatchObject({
      active: true,
      url: "https://example.com/recovered",
    });
    expect(view.webContents.close).not.toHaveBeenCalled();
    expect(harness.owner.children).toEqual([view]);
    expect(loadNavigation).toHaveBeenCalledTimes(2);
  });

  it("closes explicitly, disposes owner views on window unregister, and removes surfaces", async () => {
    const harness = await createHarness();
    await harness.service.open({
      sessionId: "host-a",
      bounds: { height: 720, width: 420, x: 860, y: 0 },
      url: "https://example.com",
    });
    const first = harness.views[0]!;

    await expect(harness.service.close({ sessionId: "host-a" })).resolves.toEqual({
      active: false,
      available: true,
      sessionId: "host-a",
    });
    expect(first.webContents.close).toHaveBeenCalledWith({
      waitForBeforeUnload: false,
    });
    await expect(harness.surfaces.state()).resolves.toMatchObject({ views: [] });
    expect(
      harness.published.flatMap((snapshot) =>
        snapshot.views.map((surface) => surface.lifecycle)
      )
    ).toEqual(["creating", "ready", "destroying", "destroyed"]);

    await harness.service.open({
      sessionId: "host-a",
      bounds: { height: 640, width: 400, x: 880, y: 20 },
      url: "https://example.org",
    });
    const second = harness.views[1]!;
    const unregistered = harness.nextSurfaces((list) => list.views.length === 0);
    harness.unregisterOwner?.("win_main");
    await unregistered;
    expect(second.webContents.close).toHaveBeenCalledWith({
      waitForBeforeUnload: false,
    });
    await expect(harness.surfaces.state()).resolves.toMatchObject({ views: [] });

    await harness.service.dispose();
    await expect(
      harness.service.open({
        sessionId: "host-a",
        bounds: { height: 640, width: 400, x: 880, y: 20 },
        url: "https://example.net",
      })
    ).rejects.toThrow("Browser sidebar service is disposed");
    expect(harness.releaseOwnerListener).toHaveBeenCalledOnce();
  });
});

async function createHarness({
  clock,
  withComposer = true,
  dropWebContentsFromViewOnDestroy,
  loadNavigation,
  onClientCloseTabRequested,
  onClientOpenTabRequested,
  onBrowserSidebarStateChanged,
  withAgentControlOverlay,
}: {
  clock?: MainClock | undefined;
  withComposer?: boolean;
  dropWebContentsFromViewOnDestroy?: boolean | undefined;
  loadNavigation?: ((url: string) => Promise<unknown>) | undefined;
  onClientCloseTabRequested?:
    | ((ownerWindowId: string, request: BrowserSidebarCloseTabRequest) => boolean)
    | undefined;
  onClientOpenTabRequested?:
    | ((ownerWindowId: string, request: BrowserSidebarOpenTabRequest) => boolean)
    | undefined;
  onBrowserSidebarStateChanged?:
    | ((state: BrowserSidebarState) => Promise<void> | void)
    | undefined;
  withAgentControlOverlay?: boolean | undefined;
} = {}) {
  const published: SurfaceList[] = [];
  const surfaceWaiters: Waiters<SurfaceList> = new Set();
  const sidebarStates: BrowserSidebarState[] = [];
  const stateWaiters: Waiters<BrowserSidebarState> = new Set();
  const surfaces = new NativeSurfaceService({
    getNativeInfo: () => ({
      appVersion: "0.0.1",
      os: "macos",
      platform: "electron",
    }),
    getNotchStatus: () => ({ available: false }),
    onStateChanged: (snapshot) => {
      published.push(snapshot);
      notify(surfaceWaiters, snapshot);
    },
  });
  const owner = createOwnerWindow();
  await surfaces.registerWindow({
    id: "win_main",
    role: "main-window",
    route: "/",
    window: owner,
  });
  published.length = 0;

  const views: TestBrowserSidebarView[] = [];
  const composerViews: TestBrowserSidebarView[] = [];
  const agentControlOverlayViews: TestBrowserSidebarView[] = [];
  const composerCreated = Promise.withResolvers<TestBrowserSidebarView>();
  const createView = vi.fn(() => {
    const view = createTestView(loadNavigation, {
      dropWebContentsFromViewOnDestroy,
    });
    views.push(view);
    return view;
  });
  const createComposerView = vi.fn(() => {
    const view = createTestView();
    composerViews.push(view);
    composerCreated.resolve(view);
    return view;
  });
  const createAgentControlOverlayView = vi.fn(() => {
    const view = createTestView();
    agentControlOverlayViews.push(view);
    return view;
  });
  let currentClientSettings: CommaClientSettings = defaultCommaClientSettings;
  let clientSettingsListener: ((settings: CommaClientSettings) => void) | undefined;
  const releaseClientSettingsListener = vi.fn(() => {
    clientSettingsListener = undefined;
  });
  let unregisterOwner: ((windowId: string) => void) | undefined;
  const releaseOwnerListener = vi.fn();
  const service = new NativeBrowserSidebarService({
    clock,
    createView,
    createComposerView: withComposer ? createComposerView : undefined,
    composerUrl: "assets://./#/browser-inspection-composer",
    ...(withAgentControlOverlay
      ? {
          createAgentControlOverlayView,
          agentControlOverlayUrl: "assets://./#/browser-agent-control",
          getClientSettings: () => currentClientSettings,
          subscribeClientSettings: (listener) => {
            clientSettingsListener = listener;
            return releaseClientSettingsListener;
          },
        }
      : {}),
    getCallerWindowId: () => "win_main",
    onClientCloseTabRequested,
    onClientOpenTabRequested,
    onStateChanged: async (_windowId, state) => {
      sidebarStates.push(state);
      notify(stateWaiters, state);
      await onBrowserSidebarStateChanged?.(state);
    },
    onOwnerWindowUnregistered: (listener) => {
      unregisterOwner = listener;
      return releaseOwnerListener;
    },
    resolveOwnerWindow: (windowId) => (windowId === "win_main" ? owner : undefined),
    surfaces,
  });

  return {
    agentControlOverlayViews,
    createView,
    /** The first composer view, once the service has created it. */
    composerCreated: composerCreated.promise,
    composerViews,
    emitClientSettings: (settings: CommaClientSettings) => {
      currentClientSettings = settings;
      clientSettingsListener?.(settings);
    },
    /** Resolves with the next sidebar state published after the call. */
    nextState: (matches?: (state: BrowserSidebarState) => boolean) =>
      nextMatch(stateWaiters, matches),
    /** Resolves with the next surface list published after the call that `matches`. */
    nextSurfaces: (matches: (list: SurfaceList) => boolean) =>
      nextMatch(surfaceWaiters, matches),
    owner,
    published,
    releaseClientSettingsListener,
    releaseOwnerListener,
    service,
    sidebarStates,
    surfaces,
    unregisterOwner,
    views,
  };
}

type Waiters<T> = Set<{ matches: (value: T) => boolean; resolve: (value: T) => void }>;

function nextMatch<T>(
  waiters: Waiters<T>,
  matches: (value: T) => boolean = () => true
) {
  const next = Promise.withResolvers<T>();
  waiters.add({ matches, resolve: next.resolve });
  return next.promise;
}

function notify<T>(waiters: Waiters<T>, value: T) {
  for (const waiter of waiters) {
    if (!waiter.matches(value)) continue;
    waiters.delete(waiter);
    waiter.resolve(value);
  }
}

/** Resolves when `webContents` is next focused; arm it before the action. */
function nextFocus(webContents: { focus: Mock }) {
  const focused = Promise.withResolvers<void>();
  webContents.focus.mockImplementationOnce(() => focused.resolve());
  return focused.promise;
}

function lastOverlayDetail(targetOverlay: TestBrowserSidebarView) {
  const source = String(
    targetOverlay.webContents.executeJavaScript.mock.calls.at(-1)?.[0] ?? ""
  );
  const match = source.match(/detail:\s*(\{[\s\S]*\})\s*\}\)/);
  return JSON.parse(match![1]!) as {
    agentControl?: string | null;
    animate?: boolean;
    sessionId?: string | null;
    stateGeneration?: number;
  };
}

function iconResponse(type: string, size = 4) {
  return new Response(new Uint8Array(size).fill(7), {
    headers: { "content-type": type },
  });
}

function createOwnerWindow() {
  const children: BrowserSidebarViewLike[] = [];
  const lifecycleListeners = new Map<
    "did-start-navigation" | "render-process-gone",
    Set<(...args: unknown[]) => void>
  >();
  return {
    children,
    close: vi.fn(),
    contentView: {
      addChildView: vi.fn((view: BrowserSidebarViewLike) => {
        children.push(view);
      }),
      removeChildView: vi.fn((view: BrowserSidebarViewLike) => {
        const index = children.indexOf(view);
        if (index >= 0) {
          children.splice(index, 1);
        }
      }),
    },
    focus: vi.fn(),
    getBounds: () => ({ height: 768, width: 1_280, x: 0, y: 0 }),
    isDestroyed: () => false,
    isFocused: () => true,
    isFullScreen: () => false,
    isMaximized: () => false,
    isMinimized: () => false,
    isVisible: () => true,
    emitDidStartNavigation: ({
      isInPlace,
      isMainFrame,
    }: {
      isInPlace: boolean;
      isMainFrame: boolean;
    }) => {
      for (const listener of lifecycleListeners.get("did-start-navigation") ?? []) {
        listener({}, "app://comma/", isInPlace, isMainFrame);
      }
    },
    emitRenderProcessGone: () => {
      for (const listener of lifecycleListeners.get("render-process-gone") ?? []) {
        listener();
      }
    },
    webContents: {
      on: vi.fn(
        (
          event: "did-start-navigation" | "render-process-gone",
          listener: (...args: unknown[]) => void
        ) => {
          let listeners = lifecycleListeners.get(event);
          if (!listeners) {
            listeners = new Set();
            lifecycleListeners.set(event, listeners);
          }
          listeners.add(listener);
        }
      ),
      removeListener: vi.fn(
        (
          event: "did-start-navigation" | "render-process-gone",
          listener: (...args: unknown[]) => void
        ) => {
          lifecycleListeners.get(event)?.delete(listener);
        }
      ),
    },
  };
}

type NavigationEventName = "will-frame-navigate" | "will-navigate" | "will-redirect";

interface TestNavigationEvent {
  isMainFrame?: boolean | undefined;
  preventDefault: ReturnType<typeof vi.fn>;
  url: string;
}

type TestBrowserSidebarView = ReturnType<typeof createTestView>;

let nextWebContentsId = 1;
function createTestView(
  loadNavigation?: (url: string) => Promise<unknown>,
  {
    dropWebContentsFromViewOnDestroy = false,
  }: { dropWebContentsFromViewOnDestroy?: boolean | undefined } = {}
) {
  let bounds = { height: 1, width: 1, x: 0, y: 0 };
  let currentUrl = "";
  let destroyed = false;
  let visible = false;
  const history: string[] = [];
  let historyIndex = -1;
  let webContentsAvailable = true;
  const navigationListeners = new Map<
    NavigationEventName,
    Array<(event: TestNavigationEvent) => void>
  >();
  const destroyedListeners: Array<() => void> = [];
  const stateListeners = new Map<string, Array<(...args: unknown[]) => void>>();
  let debuggerAttached = false;
  const debuggerMessageListeners = new Set<
    (event: unknown, method: string, params: unknown) => void
  >();
  const debuggerDetachListeners = new Set<(event: unknown, reason: string) => void>();
  const webContents = {
    id: nextWebContentsId++,
    capturePage: vi.fn(async (_rect?: SurfaceBounds) => fakePageImage()),
    close: vi.fn((_options: { waitForBeforeUnload: boolean }) => {
      destroyed = true;
      for (const listener of destroyedListeners) listener();
      if (dropWebContentsFromViewOnDestroy) {
        webContentsAvailable = false;
      }
    }),
    getOSProcessId: () => 4242,
    executeJavaScript: vi.fn<(source: string) => Promise<unknown>>(async (_source) => ({
      status: "cancelled",
    })),
    debugger: {
      attach: vi.fn(() => {
        debuggerAttached = true;
      }),
      detach: vi.fn(() => {
        debuggerAttached = false;
      }),
      isAttached: vi.fn(() => debuggerAttached),
      sendCommand: vi.fn(
        async (
          _method: string,
          _params?: Record<string, unknown>
        ): Promise<unknown> => ({})
      ),
      on: vi.fn((event: string, listener: (...args: never[]) => void) => {
        if (event === "detach") {
          debuggerDetachListeners.add(
            listener as (event: unknown, reason: string) => void
          );
        } else {
          debuggerMessageListeners.add(
            listener as (event: unknown, method: string, params: unknown) => void
          );
        }
      }),
      removeListener: vi.fn((event: string, listener: (...args: never[]) => void) => {
        if (event === "detach") {
          debuggerDetachListeners.delete(
            listener as (event: unknown, reason: string) => void
          );
        } else {
          debuggerMessageListeners.delete(
            listener as (event: unknown, method: string, params: unknown) => void
          );
        }
      }),
      /** Delivers a protocol event to the attached session's listeners. */
      emit(method: string, params: Record<string, unknown> = {}) {
        for (const listener of debuggerMessageListeners) listener({}, method, params);
      },
      /** Simulates Chromium detaching the debugger externally (e.g. user opened DevTools). */
      emitDetach(reason = "replaced_with_devtools") {
        debuggerAttached = false;
        for (const listener of debuggerDetachListeners) listener({}, reason);
      },
    },
    focus: vi.fn(),
    getTitle: vi.fn(() => "Page title"),
    getURL: vi.fn(() => currentUrl),
    getZoomFactor: vi.fn(() => 1),
    isLoading: vi.fn(() => false),
    isDestroyed: vi.fn(() => destroyed),
    loadURL: vi.fn(async (url: string) => {
      currentUrl = url;
      history.splice(historyIndex + 1);
      history.push(url);
      historyIndex = history.length - 1;
      await loadNavigation?.(url);
    }),
    navigationHistory: {
      canGoBack: vi.fn(() => historyIndex > 0),
      canGoForward: vi.fn(() => historyIndex >= 0 && historyIndex < history.length - 1),
      goBack: vi.fn(() => {
        if (historyIndex > 0) {
          historyIndex -= 1;
          currentUrl = history[historyIndex] ?? currentUrl;
        }
      }),
      goForward: vi.fn(() => {
        if (historyIndex < history.length - 1) {
          historyIndex += 1;
          currentUrl = history[historyIndex] ?? currentUrl;
        }
      }),
    },
    on: vi.fn((event: string, listener: (...args: unknown[]) => void) => {
      if (event === "destroyed") {
        destroyedListeners.push(listener as () => void);
      } else if (
        event === "will-frame-navigate" ||
        event === "will-navigate" ||
        event === "will-redirect"
      ) {
        const listeners = navigationListeners.get(event) ?? [];
        listeners.push(listener as (event: TestNavigationEvent) => void);
        navigationListeners.set(event, listeners);
      } else {
        const listeners = stateListeners.get(event) ?? [];
        listeners.push(listener as (...args: unknown[]) => void);
        stateListeners.set(event, listeners);
      }
    }),
    reload: vi.fn(),
    session: {
      fetch: vi.fn(
        async (_url: string, _init?: RequestInit) => new Response(null, { status: 404 })
      ),
      setPermissionCheckHandler: vi.fn(),
      setPermissionRequestHandler: vi.fn(),
    },
    setWindowOpenHandler: vi.fn(),
    stop: vi.fn(),
  };
  const view = {
    emitNavigation(
      eventName: NavigationEventName,
      url: string,
      { isMainFrame = true }: { isMainFrame?: boolean } = {}
    ) {
      const event = { isMainFrame, preventDefault: vi.fn(), url };
      for (const listener of navigationListeners.get(eventName) ?? []) {
        listener(event);
      }
      return event;
    },
    emitStateChange(eventName: string, ...args: unknown[]) {
      for (const listener of stateListeners.get(eventName) ?? []) listener(...args);
    },
    getBounds: vi.fn(() => bounds),
    getVisible: vi.fn(() => visible),
    setBounds: vi.fn((nextBounds: typeof bounds) => {
      bounds = nextBounds;
    }),
    setVisible: vi.fn((nextVisible: boolean) => {
      visible = nextVisible;
    }),
    get webContents() {
      return webContentsAvailable ? webContents : (undefined as never);
    },
  };
  return view as typeof view & BrowserSidebarViewLike;
}

/**
 * Answers the page's scripts by what they ask: each selection in turn for the inspector, and the element's place for
 * Main's reads of it, the last one repeating.
 */
function answerPageScripts(
  page: { executeJavaScript: Mock<(source: string) => Promise<unknown>> },
  answers: { rects: SurfaceBounds[]; selections: unknown[] }
) {
  const selections = [...answers.selections];
  const rects = [...answers.rects];
  page.executeJavaScript.mockImplementation(async (source) => {
    if (source === browserSidebarElementInspectorRectSource) {
      return rects.length > 1 ? rects.shift() : rects[0];
    }
    if (source.includes("comma-browser-sidebar-element-inspector")) {
      return await (selections.shift() ?? { status: "cancelled" });
    }
    return undefined;
  });
}

function deferred<T>() {
  let isSettled = false;
  let reject!: (reason?: unknown) => void;
  let resolve!: (value: T | PromiseLike<T>) => void;
  const promise = new Promise<T>((promiseResolve, promiseReject) => {
    reject = (reason) => {
      isSettled = true;
      promiseReject(reason);
    };
    resolve = (value) => {
      isSettled = true;
      promiseResolve(value);
    };
  });
  return { promise, reject, resolve, settled: () => isSettled };
}

describe("installBrowserSidebarSecurity window-open policy", () => {
  it("opens App links in Main from embedded browser navigation and popups", async () => {
    const { dispatchMiniAppRunLink } = await import("../mini-app-link");
    const open = vi.fn();
    const page = createSecurityTarget((url) =>
      dispatchMiniAppRunLink(url, [], open, () => {})
    );
    const url = "https://app.comma.surf/#/apps/other/a1/run";
    expect(page.requestWindow(url)).toEqual({ action: "deny" });
    expect(page.navigate("will-navigate", url).preventDefault).toHaveBeenCalledOnce();
    expect(open).toHaveBeenCalledTimes(2);
    expect(open).toHaveBeenLastCalledWith("/apps/other/a1/run");
    expect(
      page.navigate("will-navigate", "https://example.com/").preventDefault
    ).not.toHaveBeenCalled();
  });

  it("spends one user gesture per popup and denies unprompted or unsafe windows", () => {
    const page = createSecurityTarget();

    // Sign-in providers open their popup from the page load path too. Without a
    // gesture behind it, that is popup spam, and Electron ships no blocker.
    expect(page.requestWindow("https://accounts.google.com/o/oauth2/auth")).toEqual({
      action: "deny",
    });

    page.input({ type: "mouseDown" });
    expect(page.requestWindow("https://accounts.google.com/o/oauth2/auth")).toEqual({
      action: "allow",
      overrideBrowserWindowOptions: {
        webPreferences: BROWSER_SIDEBAR_WEB_PREFERENCES,
      },
    });
    // One click buys one window: the same gesture cannot spawn a second.
    expect(page.requestWindow("https://accounts.google.com/o/oauth2/auth")).toEqual({
      action: "deny",
    });

    page.input({ key: "Enter", type: "keyDown" });
    expect(page.requestWindow("file:///etc/passwd")).toEqual({ action: "deny" });
    expect(
      page.requestWindow("https://accounts.google.com/o/oauth2/auth")
    ).toMatchObject({ action: "allow" });

    page.input({ type: "mouseDown" });
    page.advance(5_001);
    expect(page.requestWindow("https://accounts.google.com/o/oauth2/auth")).toEqual({
      action: "deny",
    });

    // Pointer travel is not activation, so a hover cannot stand in for a click.
    page.input({ type: "mouseMove" });
    expect(page.requestWindow("https://accounts.google.com/o/oauth2/auth")).toEqual({
      action: "deny",
    });
  });

  it("does not restore popup activation on release, Escape, or shortcut input", () => {
    const page = createSecurityTarget();

    page.input({ type: "mouseDown" });
    expect(
      page.requestWindow("https://accounts.google.com/o/oauth2/auth")
    ).toMatchObject({ action: "allow" });

    // Releasing the same click is not a second user activation.
    page.input({ type: "mouseUp" });
    expect(page.requestWindow("https://accounts.google.com/o/oauth2/auth")).toEqual({
      action: "deny",
    });

    // Escape and browser/application shortcuts are not page-owned activation.
    page.input({ key: "Escape", type: "keyDown" });
    expect(page.requestWindow("https://accounts.google.com/o/oauth2/auth")).toEqual({
      action: "deny",
    });
    page.input({ key: "Enter", type: "keyUp" });
    expect(page.requestWindow("https://accounts.google.com/o/oauth2/auth")).toEqual({
      action: "deny",
    });
    page.input({ control: true, key: "l", type: "keyDown" });
    expect(page.requestWindow("https://accounts.google.com/o/oauth2/auth")).toEqual({
      action: "deny",
    });
  });

  it("hardens the popup it opens with the same guards as the page that opened it", () => {
    const page = createSecurityTarget();
    page.input({ type: "mouseDown" });
    page.requestWindow("https://accounts.google.com/o/oauth2/auth");

    const popup = createSecurityTarget();
    page.createWindow(popup.target);

    expect(popup.target.session.setPermissionCheckHandler).toHaveBeenCalled();
    expect(
      popup.navigate("will-redirect", "comma-connector://callback").preventDefault
    ).toHaveBeenCalled();
    expect(
      popup.navigate("will-navigate", "https://notion.so/callback").preventDefault
    ).not.toHaveBeenCalled();
    // The popup carries the sign-in on, so it gets the same gesture budget.
    expect(popup.requestWindow("https://accounts.google.com/consent")).toEqual({
      action: "deny",
    });
    popup.input({ type: "mouseDown" });
    expect(popup.requestWindow("https://accounts.google.com/consent")).toEqual({
      action: "allow",
      overrideBrowserWindowOptions: {
        webPreferences: BROWSER_SIDEBAR_WEB_PREFERENCES,
      },
    });
  });

  it("stops advertising Electron so providers serve their standard sign-in flow", () => {
    expect(
      browserFacingUserAgent(
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 " +
          "(KHTML, like Gecko) Comma/0.0.1 Chrome/148.0.7778.265 Electron/42.4.1 Safari/537.36"
      )
    ).toBe(
      "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 " +
        "(KHTML, like Gecko) Comma/0.0.1 Chrome/148.0.7778.265 Safari/537.36"
    );
  });

  it("propagates a Team workspace partition into popup overrideBrowserWindowOptions", () => {
    const teamPartition = browserSidebarPartition({ id: "ws_acme", kind: "team" });
    expect(teamPartition).toBe("persist:comma-browser-sidebar-ws-ws_acme");
    expect(browserSidebarPartition({ id: "ws_p", kind: "standard" })).toBe(
      BROWSER_SIDEBAR_PARTITION
    );
    expect(browserSidebarPartition(null)).toBe(BROWSER_SIDEBAR_PARTITION);

    const page = createSecurityTarget(undefined, teamPartition);
    page.input({ type: "mouseDown" });
    expect(page.requestWindow("https://sso.acme.test/authorize")).toEqual({
      action: "allow",
      overrideBrowserWindowOptions: {
        webPreferences: browserSidebarWebPreferences(teamPartition),
      },
    });
  });

  it("isolates views per workspace partition, closes stale partitions on switch, and purges removed Team workspaces", async () => {
    const owner = createOwnerWindow();
    const surfaces = new NativeSurfaceService({
      getNativeInfo: () => ({ appVersion: "0.0.0", os: "macos", platform: "electron" }),
      getNotchStatus: () => ({ available: false, visible: false }),
    });
    await surfaces.registerWindow({
      id: "win_main",
      role: "main-window",
      window: owner,
    } as unknown as Parameters<NativeSurfaceService["registerWindow"]>[0]);

    let activePartition = BROWSER_SIDEBAR_PARTITION;
    const ensurePartitionReady = vi.fn();
    const clearPartitionStorage = vi.fn(async () => undefined);
    const createdPartitions: string[] = [];
    const views: TestBrowserSidebarView[] = [];
    const service = new NativeBrowserSidebarService({
      clearPartitionStorage,
      createView: (_ownerWindowId, partition) => {
        createdPartitions.push(partition);
        const view = createTestView();
        views.push(view);
        return view;
      },
      ensurePartitionReady,
      getCallerWindowId: () => "win_main",
      resolveOwnerWindow: (windowId) => (windowId === "win_main" ? owner : undefined),
      resolvePartition: () => activePartition,
      surfaces,
    });

    // Open in Personal partition.
    const personalState = await service.open({
      sessionId: "tab-1",
      bounds: { height: 600, width: 400, x: 0, y: 0 },
      url: "https://personal.example/",
    });
    expect(personalState.surface?.partition).toBe(BROWSER_SIDEBAR_PARTITION);
    expect(createdPartitions).toEqual([BROWSER_SIDEBAR_PARTITION]);

    // Switch to Team workspace and close views from previous partitions.
    const teamPartition = browserSidebarPartition({ id: "ws_acme", kind: "team" });
    activePartition = teamPartition;
    await service.closeOtherPartitions(teamPartition);
    expect(views[0]?.webContents.close).toHaveBeenCalledOnce();

    // Open in Team partition.
    const teamState = await service.open({
      sessionId: "tab-1",
      bounds: { height: 600, width: 400, x: 0, y: 0 },
      url: "https://intranet.acme.test/",
    });
    expect(teamState.surface?.partition).toBe(teamPartition);
    expect(createdPartitions).toEqual([BROWSER_SIDEBAR_PARTITION, teamPartition]);
    expect(ensurePartitionReady).toHaveBeenCalledWith(teamPartition);

    // Unbind / offboard Team workspace: view closes and Team partition storage is purged.
    await service.purgeWorkspacePartition("ws_acme");
    expect(views[1]?.webContents.close).toHaveBeenCalledOnce();
    expect(clearPartitionStorage).toHaveBeenCalledWith(teamPartition);
  });

  it("tracks Team workspace browser partitions on disk and reports removed workspaces on reconcile", async () => {
    const dir = await mkdtemp(join(tmpdir(), "comma-browser-partitions-"));
    try {
      const filePath = join(dir, "team-browser-partitions.json");
      const store = new TeamBrowserPartitionStore(filePath);
      await store.record("u_1", "ws_acme");
      await store.record("u_1", "ws_beta");

      // Reload from disk (simulating app restart after offboarding while offline).
      const reloaded = new TeamBrowserPartitionStore(filePath);
      expect(await reloaded.listAllWorkspaceIds()).toEqual(["ws_acme", "ws_beta"]);
      const removed = await reloaded.reconcile("u_1", ["ws_beta"]);
      expect(removed).toEqual(["ws_acme"]);
      expect(await reloaded.listAllWorkspaceIds()).toEqual(["ws_beta"]);
    } finally {
      await rm(dir, { force: true, recursive: true });
    }
  });
});

function createSecurityTarget(
  handleAppLink?: (url: string) => boolean,
  partition?: string
) {
  let clock = 1_000;
  const listeners = new Map<string, Array<(...args: unknown[]) => void>>();
  const target = {
    on: vi.fn((event: string, listener: (...args: unknown[]) => void) => {
      listeners.set(event, [...(listeners.get(event) ?? []), listener]);
    }),
    session: {
      setPermissionCheckHandler: vi.fn(),
      setPermissionRequestHandler: vi.fn(),
    },
    setWindowOpenHandler: vi.fn(),
  };
  const handle = {
    advance(milliseconds: number) {
      clock += milliseconds;
    },
    createWindow(childWebContents: object) {
      for (const listener of listeners.get("did-create-window") ?? []) {
        listener({ webContents: childWebContents });
      }
    },
    input(input: {
      alt?: boolean;
      control?: boolean;
      key?: string;
      meta?: boolean;
      modifiers?: string[];
      type: string;
    }) {
      for (const listener of listeners.get("input-event") ?? []) {
        listener({}, input);
      }
      const beforeEventName = input.type.startsWith("mouse")
        ? "before-mouse-event"
        : "before-input-event";
      for (const listener of listeners.get(beforeEventName) ?? []) {
        listener({}, input);
      }
    },
    navigate(event: string, url: string) {
      const navigation = { preventDefault: vi.fn(), url };
      for (const listener of listeners.get(event) ?? []) listener(navigation);
      return navigation;
    },
    requestWindow(url: string) {
      const handler = target.setWindowOpenHandler.mock.calls[0]?.[0] as (details: {
        url: string;
      }) => unknown;
      return handler({ url });
    },
    target,
  };
  installBrowserSidebarSecurity(
    target as unknown as Parameters<typeof installBrowserSidebarSecurity>[0],
    { clock: { ...realMainClock, now: () => clock }, handleAppLink, partition }
  );
  return handle;
}

interface FakePageImage {
  getSize(): { height: number; width: number };
  resize: Mock<
    (options: { height: number; quality: "best"; width: number }) => FakePageImage
  >;
  toPNG(): Uint8Array;
}

function fakePageImage(
  png = new Uint8Array([137, 80, 78, 71]),
  size = { height: 1, width: 1 }
): FakePageImage {
  return {
    getSize: () => size,
    resize: vi.fn((options) =>
      fakePageImage(png, { height: options.height, width: options.width })
    ),
    toPNG: () => png,
  };
}
