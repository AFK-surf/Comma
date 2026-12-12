// Keep the preview session ephemeral and isolate untrusted demo content from native capabilities.
import { htmlPreviewRuntimeUrl } from "@comma/chat-contract/html-preview-runtime";
import type { BrowserWindow, Session, WebContents, WebPreferences } from "electron";

export function previewPartition(seq: number): string {
  return `proactive-preview-${seq}`;
}

export function previewWebPreferences({
  partition,
  preloadPath,
}: {
  partition: string;
  preloadPath: string;
}): WebPreferences {
  if (partition.startsWith("persist:"))
    throw new Error("The preview window's partition must stay in memory.");
  return {
    partition,
    preload: preloadPath,
    sandbox: true,
    contextIsolation: true,
    nodeIntegration: false,
    nodeIntegrationInSubFrames: false,
    nodeIntegrationInWorker: false,
    webviewTag: false,
    spellcheck: false,
    navigateOnDragDrop: false,
    safeDialogs: true,
    autoplayPolicy: "user-gesture-required",
  };
}

export function isPreviewRequestAllowed(
  raw: string,
  allowedOrigins: readonly string[]
): boolean {
  let url: URL;
  try {
    url = new URL(raw);
  } catch {
    return false;
  }
  if (raw === htmlPreviewRuntimeUrl) return true;
  if (url.protocol === "data:" || url.protocol === "blob:") return true;
  // The packaged renderer's scheme has no web origin of its own (`URL.origin` is "null"): it is named `assets://.`.
  const origin =
    url.protocol === "assets:" && url.hostname === "." ? "assets://." : url.origin;
  return origin !== "null" && allowedOrigins.includes(origin);
}

export type PreviewSession = Pick<
  Session,
  "setPermissionRequestHandler" | "setPermissionCheckHandler" | "on"
> & {
  webRequest: Pick<Session["webRequest"], "onBeforeRequest">;
};

function isInsideCommaPreview(details: {
  referrer?: string;
  frame?: { url?: string; parent?: unknown } | null;
}): boolean {
  if (details.referrer?.startsWith("comma-preview:")) return true;
  for (let f = details.frame; f; f = f.parent as typeof details.frame)
    if (f.url?.startsWith("comma-preview:")) return true;
  return false;
}

export function hardenPreviewSession(
  session: PreviewSession,
  allowedOrigins: readonly string[],
  onRefused?: (url: string) => void
) {
  session.webRequest.onBeforeRequest({ urls: ["<all_urls>"] }, (details, callback) => {
    const allowed = details.url.startsWith("comma-preview:")
      ? details.url === htmlPreviewRuntimeUrl
      : isInsideCommaPreview(details)
        ? details.url.startsWith("blob:") || details.url.startsWith("data:")
        : isPreviewRequestAllowed(details.url, allowedOrigins);
    if (!allowed) onRefused?.(details.url);
    callback({ cancel: !allowed });
  });
  session.setPermissionRequestHandler((_contents, _permission, callback) =>
    callback(false)
  );
  session.setPermissionCheckHandler(() => false);
  session.on("will-download", (event) => event.preventDefault());
}

export type PreviewContents = Pick<WebContents, "setWindowOpenHandler" | "on">;

export function hardenPreviewContents(contents: PreviewContents, loadUrl: string) {
  contents.setWindowOpenHandler(() => ({ action: "deny" }));
  // The page is one document: it never navigates or redirects away from it.
  contents.on("will-navigate", (event, url) => {
    if (url !== loadUrl) event.preventDefault();
  });
  contents.on("will-redirect", (event) => event.preventDefault());
  contents.on("will-attach-webview", (event) => event.preventDefault());
}

export interface PreviewWindowDeps {
  preloadPath: string;
  loadUrl: string;
  allowedOrigins: readonly string[];
  createWindow: (webPreferences: WebPreferences) => BrowserWindow;
  sessionOf: (partition: string) => PreviewSession & {
    clearStorageData(): Promise<void>;
    clearCache(): Promise<void>;
  };
  load?: (window: BrowserWindow) => Promise<void>;
  onClosed: () => void;
  onRefused?: (url: string) => void;
}

export class ProactivePreviewWindow {
  readonly #deps: PreviewWindowDeps;
  #window: BrowserWindow | undefined;
  #seq = 0;

  constructor(deps: PreviewWindowDeps) {
    this.#deps = deps;
  }

  get isOpen() {
    return !!this.#window && !this.#window.isDestroyed();
  }

  async open() {
    if (this.#window && !this.#window.isDestroyed()) {
      this.#window.focus();
      return;
    }
    const partition = previewPartition(++this.#seq);
    const session = this.#deps.sessionOf(partition);
    hardenPreviewSession(session, this.#deps.allowedOrigins, this.#deps.onRefused);
    const window = this.#deps.createWindow(
      previewWebPreferences({ partition, preloadPath: this.#deps.preloadPath })
    );
    this.#window = window;
    hardenPreviewContents(window.webContents, this.#deps.loadUrl);
    window.once("ready-to-show", () => window.show());
    window.once("closed", () => {
      // Only the person's own close is a close without Apply: Main's `close()` let go of the window first, so its late
      // `closed` (perhaps after the next preview opened) discards nothing.
      const closedByPerson = this.#window === window;
      if (closedByPerson) this.#window = undefined;
      // Nothing of the page stays in the partition's memory either.
      void session.clearStorageData().catch(() => undefined);
      void session.clearCache().catch(() => undefined);
      if (closedByPerson) this.#deps.onClosed();
    });
    if (this.#deps.load) await this.#deps.load(window);
    else await window.loadURL(this.#deps.loadUrl);
  }

  close() {
    const window = this.#window;
    this.#window = undefined;
    if (window && !window.isDestroyed()) window.destroy();
  }
}
