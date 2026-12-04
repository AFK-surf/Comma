/* eslint-disable unicorn/require-post-message-target-origin -- MessagePort messages do not accept an origin. */
/// <reference lib="dom" />

/**
 * The offline HTML file preview runtime: one fixed outer shell document loaded in a
 * sandboxed iframe with an opaque origin (`sandbox="allow-scripts"`, no `allow-same-origin`).
 *
 * The outer shell holds only our bootstrap code and mounts the user's HTML inside a nested
 * `<iframe sandbox="allow-scripts" src="blob:...">` governed by the outer shell's
 * `frame-src blob:` CSP. That ensures:
 * - User HTML uses native browser HTML parsing, script execution order, and DOM lifecycle.
 * - Any HTTP(S)/WS subresource request or navigation attempted by user HTML or scripts
 *   (`fetch`, `WebSocket`, `location.href`, `location.replace`, `<meta http-equiv="refresh">`,
 *   `<a href>`, nested `<iframe>`) is blocked by CSP and `frame-src blob:` on both Web and
 *   Electron (WebRTC/STUN UDP is a known browser-level residual shared with `comma-app:`).
 * - The inner `blob:` document inherits the outer shell's strict offline CSP and runs in its
 *   own opaque origin, isolated from both the outer shell and the Comma host.
 */
export const htmlPreviewRuntimeUrl = "comma-preview://runtime/";
export const htmlPreviewWebRuntimePath = "/html-preview-runtime/";

/** Sandbox attribute and CSP directive for both the runtime shell and inner document frame. */
export const htmlPreviewFrameSandbox = "allow-scripts";

/** Largest HTML file rendered inline in the preview pane (10 MB). */
export const htmlPreviewMaxBytes = 10 * 1024 * 1024;

export type HtmlPreviewHelloMessage = { type: "comma-preview:hello" };
export type HtmlPreviewReadyMessage = { type: "comma-preview:ready" };
export type HtmlPreviewInitMessage = { type: "comma-preview:init" };
export type HtmlPreviewHostPortMessage = { type: "render"; bytes: ArrayBuffer };
export type HtmlPreviewFramePortMessage =
  | { type: "rendered" }
  | { type: "error"; reason: string };

/**
 * The runtime shell's bootstrap script. Serialized verbatim into the fixed runtime document,
 * so it must remain completely self-contained.
 */
function runtimeBootstrap(maxBytes: number) {
  let initialized = false;
  let rendered = false;
  let activeBlobUrl: string | undefined;

  window.addEventListener("message", (event: MessageEvent) => {
    if (event.source !== parent) return;
    const data = event.data as { type?: unknown } | null;
    if (!initialized && data?.type === "comma-preview:hello") {
      parent.postMessage({ type: "comma-preview:ready" }, "*");
      return;
    }
    if (initialized || data?.type !== "comma-preview:init" || event.ports.length !== 1)
      return;
    initialized = true;
    start(event.ports[0]!);
  });

  function start(port: MessagePort) {
    port.addEventListener("message", (event: MessageEvent) => {
      const message = event.data as { type?: unknown; bytes?: unknown } | null;
      if (!message || typeof message !== "object") return;
      if (message.type !== "render" || rendered) return;
      rendered = true;
      try {
        if (!(message.bytes instanceof ArrayBuffer))
          throw Error("The HTML payload is invalid.");
        if (message.bytes.byteLength > maxBytes)
          throw Error("The HTML file exceeds the preview limit.");
        const blob = new Blob([message.bytes], {
          type: "text/html; charset=utf-8",
        });
        const url = URL.createObjectURL(blob);
        activeBlobUrl = url;
        const frame = document.createElement("iframe");
        frame.setAttribute("data-testid", "file-preview-html-document");
        frame.setAttribute("sandbox", "allow-scripts");
        frame.setAttribute("referrerpolicy", "no-referrer");
        frame.style.cssText =
          "display:block;width:100%;height:100%;border:0;background:#fff;";
        frame.addEventListener("load", () => {
          port.postMessage({ type: "rendered" });
        });
        frame.addEventListener("error", () => {
          port.postMessage({
            type: "error",
            reason: "Could not load HTML preview document.",
          });
        });
        frame.src = url;
        document.body.replaceChildren(frame);
      } catch (error) {
        port.postMessage({
          type: "error",
          reason: error instanceof Error ? error.message : "Could not render HTML.",
        });
      }
    });
    port.start();
  }

  window.addEventListener("pagehide", () => {
    if (activeBlobUrl) URL.revokeObjectURL(activeBlobUrl);
  });

  parent.postMessage({ type: "comma-preview:ready" }, "*");
}

// An inline script ends at the first `</script`, wherever it appears.
const runtimeScript =
  `(()=>{const __name=(fn)=>fn;(${runtimeBootstrap.toString()})(${htmlPreviewMaxBytes})})()`.replaceAll(
    "</script",
    "<\\/script"
  );

const runtimeDocument = `<!doctype html><html style="height:100%;margin:0;padding:0"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"></head><body style="height:100%;margin:0;padding:0;overflow:hidden"><script>${runtimeScript}</script></body></html>`;

/**
 * Strict offline CSP sent as a response header on both desktop and web hosts.
 * `frame-src blob:` allows only the nested `blob:` HTML document while blocking every
 * remote/relative navigation (`location.href`, `<meta refresh>`, `<a href>`, `<iframe>`).
 */
export const htmlPreviewRuntimeCsp = `sandbox ${htmlPreviewFrameSandbox}; default-src 'none'; script-src 'unsafe-inline' 'wasm-unsafe-eval' blob:; style-src 'unsafe-inline' blob:; img-src blob: data:; font-src blob: data:; media-src blob: data:; worker-src blob:; connect-src 'none'; frame-src blob:; object-src 'none'; base-uri 'none'; form-action 'none'`;

/** The fixed HTML preview runtime document. It holds no user file content. */
export function htmlPreviewRuntimeDocument() {
  return runtimeDocument;
}
