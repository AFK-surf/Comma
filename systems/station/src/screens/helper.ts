// The screens the Computer Use helper shows (an app's windows, a whole display), as sources of views. Each view is a
// connection to the helper (`{control: "screen.view", view, auth_token}`, CommaComputerUseSocketServer.swift) that then
// speaks still.fail Helper's messages (CUStream/ScreenView.swift, ported from still.fail's): screen-pipe.ts's
// `HelperView` reads it, the view Windows' desktop has too, and asks for each frame, so a slow link gets fewer frames
// and never a queue of them.
//
// Opening is still.fail's desktop.ts `Desktop.open` (afk/main 7470ca2abe): H.265 where the client takes it (the helper
// makes H.264 where this Mac has no hardware encoder of it), and a helper that was granted Screen Recording since it
// started says so (`code: "restart"`) and ends; it is started again and asked once more. A grant missing says where it
// is given (`station.screen.captureOff`). Cue's own: the helper is the Computer Use daemon, started by the connector
// (`ScreenHelper.ensure`), not an app of the station's own; there is no window asking for the grant.
//
// As still.fail's desktop: a view a person drives carries the Mac's clipboard both ways (text, PNG; the helper's
// CUStream/ScreenClipboard.swift), and a view that asks for it the system output (`audio: true`, never a preview's: its
// CUStream/SystemAudio.swift), of the display, or of an app's view only those apps, never a Comma app's (Cue's: a
// Core Audio process tap or ScreenCaptureKit's filter, docs/desktop-screen.md "Clipboard and sound").
import type { ScreenCatalog } from "../mesh/screens.ts";
import { Context, Layer } from "effect";
import { connect } from "node:net";
import { wall } from "../ops/fibers.ts";
import { ScreenRefused } from "./hub.ts";
import { AS_IS, HelperView } from "./screen-pipe.ts";
import { AgentPresence, type AgentSaid, type Codec, type ScreenSource, type ViewOptions, codecFor } from "./source.ts";

/// Desktop Computer Use takeover & agent-presence coordination shared between the station's screen sources (macOS
/// helper, Windows desktop) and `makeComputerUse`.
export type DesktopScreenControl = {
  hold(): (immediate?: boolean) => void;
  held(): boolean;
  watchHold(listener: (held: boolean) => void): () => void;
  readonly agent: string | null;
  watchAgent(heard: (said: AgentSaid) => void): () => void;
  touchAgent(sessionKey: string, ttlMs?: number): void;
  endAgent(sessionKey: string): void;
};

/// Default fail-open lease TTL matching macOS `SessionRegistry.defaultIdleTimeout` (15 min) so an abandoned session,
/// local Notch Stop, or helper crash can never pin `agent: true` forever.
export const DESKTOP_AGENT_LEASE_TTL_MS = 15 * 60_000;
/// Brief grace window when a desktop view closes in Control so switching `app <-> display` keeps the hold unbroken.
const DESKTOP_HOLD_SWAP_GRACE_MS = 400;

export type ScreenHelpersOptions = {
  releaseGraceMs?: number;
  after?: (ms: number, f: () => void) => () => void;
};

/// What a view of the helper's screens asks besides a source's own: whether its input is taken, which apps it shows,
/// what shows where the picture has no window.
export type HelperViewOptions = ViewOptions & { control?: boolean; apps?: string[]; background?: string };

/// The name macOS lists the helper under in System Settings (apps/electron's packaged "Comma Computer Use.app").
export const HELPER_APP = "Comma Computer Use";
const OPEN_TIMEOUT_MS = 15_000;

/// A helper a connector keeps running: how to start it, the token and socket that reach it.
export type ScreenHelper = {
  ensure(): Promise<void>;
  authToken(): string;
  socketPath: string;
};

/// The helpers this station's connectors keep, the latest attached first: the mesh's views use it.
export class ScreenHelpers implements DesktopScreenControl {
  readonly #helpers: ScreenHelper[] = [];
  readonly #releaseGraceMs: number;
  readonly #after: (ms: number, f: () => void) => () => void;
  #held = 0;
  #graceTimer: (() => void) | null = null;
  readonly #holdListeners = new Set<(held: boolean) => void>();
  readonly #agent = new AgentPresence();
  readonly #agentSessions = new Map<string, { cancel: () => void }>();

  constructor(options: ScreenHelpersOptions = {}) {
    this.#releaseGraceMs = options.releaseGraceMs ?? 0;
    this.#after = options.after ?? wall.after;
  }

  /// Gives the function that takes it away again.
  attach(helper: ScreenHelper): () => void {
    this.#helpers.unshift(helper);
    return () => {
      const at = this.#helpers.indexOf(helper);
      if (at >= 0) this.#helpers.splice(at, 1);
    };
  }

  current(): ScreenHelper | null {
    return this.#helpers[0] ?? null;
  }

  /// A person's desktop screen view entered Control: computer_use pauses until every controlling view leaves Control.
  hold(): (immediate?: boolean) => void {
    const wasHeld = this.held();
    if (this.#graceTimer !== null) {
      this.#graceTimer();
      this.#graceTimer = null;
    }
    this.#held++;
    if (!wasHeld) this.#notifyHold(true);
    let active = true;
    return (immediate = true) => {
      if (!active) return;
      active = false;
      this.#held = Math.max(0, this.#held - 1);
      if (this.#held > 0) return;
      if (immediate || this.#releaseGraceMs <= 0) {
        if (this.#graceTimer !== null) {
          this.#graceTimer();
          this.#graceTimer = null;
        }
        this.#notifyHold(false);
        return;
      }
      if (this.#graceTimer !== null) this.#graceTimer();
      this.#graceTimer = this.#after(this.#releaseGraceMs, () => {
        this.#graceTimer = null;
        if (this.#held === 0) this.#notifyHold(false);
      });
    };
  }

  /// Whether a person drives this computer's screen in Comma now (including a brief app<->display swap grace window).
  held(): boolean {
    return this.#held > 0 || this.#graceTimer !== null;
  }

  /// Hears transitions between unheld and held (`false <-> true`); returns the unsubscribe function.
  watchHold(listener: (held: boolean) => void): () => void {
    this.#holdListeners.add(listener);
    return () => void this.#holdListeners.delete(listener);
  }

  #notifyHold(held: boolean) {
    for (const listener of [...this.#holdListeners]) listener(held);
  }

  /// Active Computer Use lease presence on desktop screens.
  get agent(): string | null {
    return this.#agent.lease;
  }

  watchAgent(heard: (said: AgentSaid) => void): () => void {
    return this.#agent.watch(heard);
  }

  /// Records or refreshes an active Computer Use session lease with fail-open TTL expiry so an abandoned session,
  /// local Notch Stop, or helper crash can never leave `agent: true` stuck forever.
  touchAgent(sessionKey: string, ttlMs = DESKTOP_AGENT_LEASE_TTL_MS): void {
    const key = sessionKey.trim();
    if (!key) return;
    const prev = this.#agentSessions.get(key);
    prev?.cancel();
    const cancel = ttlMs > 0 ? this.#after(ttlMs, () => this.endAgent(key)) : () => {};
    this.#agentSessions.set(key, { cancel });
    this.#agent.lease = "agent";
  }

  /// Ends one Computer Use session lease; clears `agent` once no active desktop sessions remain.
  endAgent(sessionKey: string): void {
    const key = sessionKey.trim();
    if (!key) return;
    const existing = this.#agentSessions.get(key);
    if (!existing) return;
    this.#agentSessions.delete(key);
    existing.cancel();
    if (this.#agentSessions.size === 0) this.#agent.lease = null;
  }

  /// Cancels pending grace and lease timers (used on shutdown or test cleanup).
  dispose(): void {
    if (this.#graceTimer !== null) {
      this.#graceTimer();
      this.#graceTimer = null;
    }
    for (const entry of this.#agentSessions.values()) entry.cancel();
    this.#agentSessions.clear();
    this.#agent.lease = null;
  }

  #catalog: (() => Promise<ScreenCatalog>) | null = null;

  /// What the mesh's views would list for the computer's owner, while the station serves them (mesh/mesh.ts); gives the
  /// function that takes it away again.
  offerCatalog(catalog: () => Promise<ScreenCatalog>): () => void {
    this.#catalog = catalog;
    return () => {
      if (this.#catalog === catalog) this.#catalog = null;
    };
  }

  /// Null while the station serves no views of its screens: its owner's app cannot open one now.
  catalog(): (() => Promise<ScreenCatalog>) | null {
    return this.#catalog;
  }
}

export class ScreenHelpersService extends Context.Service<ScreenHelpersService, ScreenHelpers>()("comma/ScreenHelpers") {
  static readonly layer = Layer.sync(ScreenHelpersService, () => new ScreenHelpers({ releaseGraceMs: DESKTOP_HOLD_SWAP_GRACE_MS }));
}

type HelperError = Error & { code?: string };

/// One view on the helper, once its info says it runs: `make` reads the connection (a desktop's or a simulator's
/// input). Started again once when the helper says it ends to take a grant (still.fail desktop.ts `open`'s attempts);
/// a grant missing is refused saying where it is given.
export async function openView<View extends HelperView>(helper: ScreenHelper, view: Record<string, unknown>, make: (socket: ReturnType<typeof connect>) => View): Promise<View> {
  for (let attempt = 0; ; attempt++) {
    await helper.ensure();
    const socket = connect({ path: helper.socketPath });
    socket.once("connect", () => socket.write(`${JSON.stringify({ control: "screen.view", view, auth_token: helper.authToken() })}\n`));
    const opened = make(socket);
    let unarm = () => {};
    try {
      await Promise.race([
        opened.ready,
        new Promise((_, reject) => (unarm = wall.after(OPEN_TIMEOUT_MS, () => reject(new Error("the screen did not start"))))),
      ]);
      return opened;
    } catch (error) {
      opened.close();
      const code = (error as HelperError).code;
      // Granted since the helper started: it has left its socket, and starts again for the next connection.
      if (code === "restart" && attempt === 0) continue;
      if (code === "capture" || code === "restart") throw new ScreenRefused(503, "station.screen.captureOff", { app: HELPER_APP });
      throw new ScreenRefused(503, "station.screen.failed", { said: (error as Error).message });
    } finally {
      unarm();
    }
  }
}

/// The screens a helper shows: an app's windows, the main display. Their sizes are the helper's to say as they open.
export function helperSources(helper: () => ScreenHelper | null, control?: DesktopScreenControl): ScreenSource[] {
  // H.265 where the client takes it and this Mac's hardware encodes it (the helper's info says which it made).
  const codecs: readonly Codec[] = ["h265", "h264"];
  const source = (id: "app" | "display"): ScreenSource => ({
    id,
    kind: "desktop",
    codecs,
    get agent() {
      return control?.agent ?? null;
    },
    ...(control
      ? {
          hold: () => control.hold(),
          watchAgent: (heard: (said: AgentSaid) => void) => control.watchAgent(heard),
        }
      : {}),
    // Text and pictures (still.fail desktop.ts `clipboard`): a helper from before lets their messages be.
    clipboard: () => ["text", "png"],
    open: async (options: HelperViewOptions) => {
      const running = helper();
      if (running === null) throw new ScreenRefused(501, "station.screen.failed", { said: "this computer does not stream screens" });
      const codec = codecFor(options, codecs);
      if (codec === undefined) throw new ScreenRefused(415, "station.screen.codec", { codec: "H.264" });
      const audio = options.audio === true && !options.peek;
      return openView(
        running,
        {
          target: id,
          codec,
          control: options.control === true,
          maxWidth: options.maxWidth,
          maxHeight: options.maxHeight,
          ...(id === "app" && options.apps?.length ? { apps: options.apps } : {}),
          ...(options.bitrate !== undefined ? { bitrate: Math.round(options.bitrate) } : {}),
          ...(options.background !== undefined ? { background: options.background } : {}),
          // The pointer apart from the pictures (message 6), which the client draws.
          ...(options.cursor ? { cursor: true } : {}),
          // The system output too (still.fail desktop.ts `open`): a helper from before says no `audio` in its info.
          ...(audio ? { audio: true, ...(options.opus ? { audioCodec: "opus" } : {}) } : {}),
          // Each frame's times (message 66): a helper from before lets it be, and says none.
          ...(options.timing ? { timing: true } : {}),
        },
        (socket) => new HelperView(codec, socket, () => {}, AS_IS, "ScreenCaptureKit", wall.now, audio, options.timing === true),
      );
    },
  });
  return [source("app"), source("display")];
}
