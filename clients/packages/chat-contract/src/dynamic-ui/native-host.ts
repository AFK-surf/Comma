/* eslint-disable unicorn/require-post-message-target-origin -- MessagePort and the opaque-origin frame have no target origin. */
import { cardIconDefaults } from "./cardIconDefaults.ts";
import { viewLogos } from "./viewLogos.ts";
import { dynamicUiCsp, dynamicUiDocument } from "./runtime.ts";

/** The runtime messages a phone app may act on; the frame's other messages stay in the page. */
const NATIVE_TYPES = new Set([
  "request",
  "open-link",
  "save",
  "card-state",
  "error",
  "ready",
  "height",
  "settled",
  "map-snapshot",
]);
/** The runtime's policy, plus the `data:` images of the map bases the app draws. */
const nativeCsp = dynamicUiCsp.replace("img-src https:", "img-src https: data:");
/** The largest message, as UTF-8 JSON, that reaches the app. */
export const DYNAMIC_UI_WIRE_MAX_BYTES = 40_000;

/**
 * What of one runtime message goes to the app: its JSON text, or nothing for a type the app does not take or a
 * message over [DYNAMIC_UI_WIRE_MAX_BYTES].
 */
export function nativeWire(message: unknown): string | undefined {
  if (!message || typeof message !== "object") return undefined;
  const type = (message as { type?: unknown }).type;
  if (typeof type !== "string" || !NATIVE_TYPES.has(type)) return undefined;
  const wire = JSON.stringify(message);
  return new TextEncoder().encode(wire).length <= DYNAMIC_UI_WIRE_MAX_BYTES
    ? wire
    : undefined;
}

/** A frame whose scheme is not its page's gets an opaque backdrop, so the page takes the widget's. */
function applyScheme(theme: unknown) {
  const scheme = (theme as { scheme?: unknown } | undefined)?.scheme;
  document.documentElement.style.colorScheme = scheme === "dark" ? "dark" : "light";
}

/**
 * The phone host page's frame: the shared runtime document in a sandboxed frame with an opaque origin. Generated UI
 * only receives a MessagePort bound to that frame; [native] gets the runtime messages [nativeWire] lets through.
 */
export function installDynamicUiHost(native: (wire: string) => void) {
  const frame = document.createElement("iframe");
  frame.sandbox.value = "allow-scripts";
  frame.allow =
    "camera 'none'; microphone 'none'; geolocation 'none'; clipboard-read 'none'; clipboard-write 'none'";
  frame.style.cssText = "border:0;width:100%;height:100%;position:absolute;inset:0";
  frame.title = "Interactive content";
  const doc = dynamicUiDocument().replace(
    "<head>",
    `<head><meta http-equiv="Content-Security-Policy" content="${nativeCsp.replaceAll('"', "&quot;")}">`
  );
  const url = URL.createObjectURL(new Blob([doc], { type: "text/html" }));
  frame.src = url;
  let port: MessagePort | undefined;
  let stopped = false;
  /** What the app posted before the runtime's port was there: the last of each type, sent once it is. */
  const pending = new Map<unknown, Record<string, unknown>>();
  let resolveReady: () => void;
  let rejectReady: (error: Error) => void;
  const ready = new Promise<void>((resolve, reject) => {
    resolveReady = resolve;
    rejectReady = reject;
  });
  void ready.catch(() => {});
  const timer = setTimeout(
    () => rejectReady(Error("Interactive content did not start.")),
    10_000
  );
  const listener = (event: MessageEvent) => {
    if (event.source === frame.contentWindow && event.data?.type === "comma-ui:ready") {
      clearTimeout(timer);
      resolveReady();
    }
  };
  window.addEventListener("message", listener);
  frame.addEventListener("load", () =>
    frame.contentWindow?.postMessage({ type: "comma-ui:hello" }, "*")
  );
  document.body.append(frame);
  return {
    async start(init: Record<string, unknown>) {
      await ready;
      if (stopped) return;
      window.removeEventListener("message", listener);
      applyScheme(init.theme);
      const channel = new MessageChannel();
      port = channel.port1;
      port.addEventListener("message", (event: MessageEvent) => {
        const message = event.data;
        if (stopped || !message || typeof message !== "object") return;
        if (message.type === "height" && Number.isFinite(message.value)) {
          const height = Math.min(12000, Math.max(60, message.value));
          frame.style.height = `${height}px`;
          document.body.style.height = `${height}px`;
        }
        // The app keeps no logo catalog: every brand a card asks for settles
        // with none, so its tile shows the name's initial.
        if (message.type === "brand-icons" && Array.isArray(message.names))
          port?.postMessage({
            type: "brand-icons",
            icons: Object.fromEntries(
              message.names
                .filter((name: unknown) => typeof name === "string")
                .slice(0, 32)
                .map((name: string) => [name, ""])
            ),
          });
        const wire = nativeWire(message);
        if (wire !== undefined) native(wire);
        // A save too big to reach the app fails the widget instead of being lost unsaid.
        else if (message.type === "save" || message.type === "card-state")
          native(
            JSON.stringify({ type: "error", reason: "UI state could not be saved" })
          );
      });
      port.start();
      // The app has no icon registry either: the templates and <comma-icon>
      // draw the glyphs this page carries, under any the app does pass.
      const passed = init.icons && typeof init.icons === "object" ? init.icons : {};
      frame.contentWindow?.postMessage(
        {
          ...init,
          icons: { ...cardIconDefaults, ...passed },
          logos: viewLogos,
          type: "comma-ui:init",
        },
        "*",
        [channel.port2]
      );
      for (const message of pending.values()) {
        if (message.type === "theme") applyScheme(message.theme);
        port.postMessage(message);
      }
      pending.clear();
    },
    /**
     * A message from the app to the runtime (`theme`, `state`, `card-state`). Before the runtime's port is there, the
     * last of each type waits and is sent right after the runtime starts.
     */
    post(message: Record<string, unknown>) {
      if (stopped) return;
      if (port) {
        if (message.type === "theme") applyScheme(message.theme);
        port.postMessage(message);
        return;
      }
      pending.delete(message.type);
      pending.set(message.type, message);
    },
    /** A map base the app drew for a card's `map-snapshot` request. */
    mapSnapshot(id: string, src: string) {
      if (!stopped) port?.postMessage({ type: "map-snapshot", id, src });
    },
    stop() {
      stopped = true;
      pending.clear();
      clearTimeout(timer);
      window.removeEventListener("message", listener);
      port?.postMessage({ type: "stop" });
      port?.close();
      frame.remove();
      URL.revokeObjectURL(url);
    },
  };
}

export type DynamicUiHost = ReturnType<typeof installDynamicUiHost>;
