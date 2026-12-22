import {
  nativePlatformClipboard,
  openNativePlatformExternalUrl,
} from "../../../../nativePlatformActions";
import { parseSystemFileLink } from "../../../links/useLinkPreview";

/** Opens an App run link in Comma, or an http(s) URL in the OS browser (Electron) or a new tab (web). */
export async function openUrlInExternalBrowser(url: string): Promise<void> {
  await openNativePlatformExternalUrl(url);
}

export async function copyTextToClipboard(text: string): Promise<void> {
  await nativePlatformClipboard.writeText(text);
}

export function resolveSystemFileLinkFromEventTarget(
  target: EventTarget | null,
  root: Element
): string | null {
  const element =
    target instanceof Element
      ? target
      : target instanceof Node
        ? target.parentElement
        : null;
  const anchor = element?.closest<HTMLAnchorElement>("a[href]");
  if (!anchor || !root.contains(anchor)) return null;
  const rawHref = anchor.getAttribute("href")?.trim();
  if (!rawHref || !parseSystemFileLink(rawHref)) return null;
  return rawHref;
}

export function resolveHttpLinkFromEventTarget(
  target: EventTarget | null,
  root: Element
): string | null {
  const element =
    target instanceof Element
      ? target
      : target instanceof Node
        ? target.parentElement
        : null;
  const anchor = element?.closest<HTMLAnchorElement>("a[href]");
  if (!anchor || !root.contains(anchor)) return null;

  let url: URL;
  try {
    url = new URL(anchor.href);
  } catch {
    return null;
  }
  if (url.protocol !== "http:" && url.protocol !== "https:") return null;
  return url.toString();
}

/** Whether `url` is an http(s) address outside this app's own pages. */
export function isExternalUrl(url: string | null): boolean {
  if (!url) return false;
  try {
    const parsed = new URL(url);
    return (
      (parsed.protocol === "http:" || parsed.protocol === "https:") &&
      parsed.origin !== window.location.origin
    );
  } catch {
    return false;
  }
}
