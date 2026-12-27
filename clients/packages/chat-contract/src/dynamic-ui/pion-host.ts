import { installDynamicUiHost } from "./native-host.ts";

type Bridge = { post(text: string): void };
type Shell = { commaUiNonce?: unknown; invarHost?: Bridge };

/**
 * The Pion apps' host page (`comma_host` dynamic_ui_host.pion), in a web view of the app's own: the shared host's
 * sandboxed runtime frame, the runtime messages it lets through said to the app over the view's bridge, and the height
 * it gives the frame said too, so the app sizes its view to it. The shell gives this page a nonce of its own before
 * this script runs; the page keeps it in this closure alone and wraps each message in it (`{nonce, msg}`), so a frame
 * the view's bridge also reaches cannot speak as the page. Once loaded it says `boot`; the app then starts it by script.
 */
export function install(
  post: (text: string) => void = (text) => (globalThis as Shell).invarHost?.post(text)
) {
  const shell = globalThis as Shell;
  const nonce = typeof shell.commaUiNonce === "string" ? shell.commaUiNonce : "";
  delete shell.commaUiNonce;
  const say = (wire: string) =>
    post(`{"nonce":${JSON.stringify(nonce)},"msg":${wire}}`);
  // The height is said below, as the page gives it to the frame.
  const host = installDynamicUiHost((wire) => {
    if ((JSON.parse(wire) as { type: string }).type !== "height") say(wire);
  });
  let told = "";
  new MutationObserver(() => {
    const height = document.body.style.height;
    const value = Number.parseFloat(height);
    if (height === told || !Number.isFinite(value)) return;
    told = height;
    say(JSON.stringify({ type: "height", value }));
  }).observe(document.body, { attributes: true, attributeFilter: ["style"] });
  say(JSON.stringify({ type: "boot" }));
  return {
    start(init: Record<string, unknown>) {
      host.start(init).catch((error: unknown) =>
        say(
          JSON.stringify({
            type: "error",
            reason: error instanceof Error ? error.message : String(error),
          })
        )
      );
    },
    post: (message: Record<string, unknown>) => host.post(message),
    stop: () => host.stop(),
  };
}
