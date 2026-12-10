import { openMiniAppRunLink } from "./miniAppRunLink";
import { getNativeBridge } from "@comma/native-bridge";

export function supportsDynamicUiWidgets(): boolean {
  return getNativeBridge().platform === "electron";
}

export interface TextClipboardAdapter {
  readFiles?(): Promise<File[]>;
  readText(): Promise<string>;
  writeText(text: string): Promise<void>;
}

/**
 * Runtime boundary for user-triggered clipboard actions.
 * Electron owns the OS side effect in Main; web keeps the browser API and its
 * legacy write fallback.
 */
export const nativePlatformClipboard: TextClipboardAdapter = {
  async readFiles() {
    const bridge = getNativeBridge();
    if (bridge.platform === "electron") {
      const { pngImage } = await bridge.clipboard.readImage();
      return pngImage
        ? [
            new File([new Uint8Array(pngImage)], "clipboard-image.png", {
              type: "image/png",
            }),
          ]
        : [];
    }
    if (typeof navigator === "undefined" || !navigator.clipboard?.read) return [];
    const files: File[] = [];
    for (const item of await navigator.clipboard.read()) {
      const type = item.types.find((mimeType) => mimeType.startsWith("image/"));
      if (!type) continue;
      files.push(
        new File(
          [await item.getType(type)],
          `clipboard-image.${type.slice("image/".length)}`,
          { type }
        )
      );
    }
    return files;
  },
  async readText() {
    const bridge = getNativeBridge();
    if (bridge.platform === "electron") {
      return (await bridge.clipboard.readText()).text;
    }

    if (typeof navigator !== "undefined" && navigator.clipboard?.readText) {
      return navigator.clipboard.readText();
    }

    throw new Error("Clipboard read is unavailable in this runtime.");
  },

  async writeText(text: string) {
    const bridge = getNativeBridge();
    if (bridge.platform === "electron") {
      await bridge.clipboard.writeText({ text });
      return;
    }

    if (typeof navigator !== "undefined" && navigator.clipboard?.writeText) {
      await navigator.clipboard.writeText(text);
      return;
    }

    const textarea = document.createElement("textarea");
    textarea.value = text;
    textarea.setAttribute("readonly", "");
    textarea.style.position = "fixed";
    textarea.style.opacity = "0";
    document.body.appendChild(textarea);
    textarea.select();
    try {
      if (!document.execCommand("copy")) throw new Error("Clipboard write was denied.");
    } finally {
      document.body.removeChild(textarea);
    }
  },
};

/** Opens a URL after a user action. App run links use the current router. Main validates external schemes. */
export async function openNativePlatformExternalUrl(url: string): Promise<void> {
  if (openMiniAppRunLink(url)) return;
  const bridge = getNativeBridge();
  if (bridge.platform === "electron") {
    await bridge.shell.openExternal({ url });
    return;
  }

  // A mail compose link hands off to the mail app: a new tab would stay blank.
  if (/^mailto:/i.test(url)) {
    window.location.assign(url);
    return;
  }
  window.open(url, "_blank", "noopener,noreferrer");
}

/**
 * Opens an external URL produced asynchronously from a user gesture without
 * letting browser popup blocking swallow the destination. When `optional` is
 * true, `resolveUrl` may return `undefined` (for example a flow that finishes
 * in-app instead of opening a browser tab): any pre-opened window is closed,
 * and a blocked popup only fails if a URL was actually needed.
 */
export async function openNativePlatformExternalUrlFromUserAction(
  resolveUrl: () => Promise<string | undefined>,
  options?: { optional?: boolean }
): Promise<Window | undefined> {
  const bridge = getNativeBridge();
  if (bridge.platform === "electron") {
    const url = await resolveUrl();
    if (!url || openMiniAppRunLink(url)) return;
    await bridge.shell.openExternal({ url });
    return;
  }

  const popup = window.open("about:blank", "_blank");
  if (!popup && !options?.optional) {
    throw new Error("The checkout window was blocked by the browser.");
  }
  if (popup) popup.opener = null;

  try {
    const url = await resolveUrl();
    if (!url || openMiniAppRunLink(url)) {
      popup?.close();
      return;
    }
    if (!popup) {
      throw new Error("The authorization window was blocked by the browser.");
    }
    popup.location.href = url;
    return popup;
  } catch (error) {
    popup?.close();
    throw error;
  }
}
