// "Attach to the input box" (REQ-F-07, REQ-F-08). Only an app on the paste allowlist whose ⌘V is known to put a file
// into the unsent draft (never upload or send it) gets the button; every other target gets drag and Copy. At the
// click, five live checks must all pass (same window, same scope, still editable, the same file by inode and mtime,
// nothing newly copied), or the clipboard is not touched and the button turns into Copy. The paste itself snapshots
// the clipboard, writes the file, posts ⌘V once (never Enter or Return), and restores the clipboard after the
// adapter's rule confirms the file reached the draft (or after the 1500 ms settle window for attachment-tray chat
// adapters with `restoreAfterSettle`) whenever nothing was copied since and the snapshot is non-sensitive.
import type { MainClock } from "../clock";
import { clockSleep } from "../clock";
import type { StatProbe } from "./file-probes";
import type { HotFileStat } from "./hot-file-pool";
import type { SensorFocus, SensorToMain } from "./sensor-protocol";

export const DRAFT_CONFIRM_WINDOW_MS = 1_500;
export const DRAFT_CONFIRM_POLL_MS = 250;

export interface PasteAdapter {
  bundleId: string;
  appName: string;
  verified: boolean;
  minVersion?: string;
  maxVersion?: string;
  verifiedComposerRole: string | readonly string[];
  restoreAfterSettle?: boolean;
  draftConfirmed(before: SensorFocus, after: SensorFocus, fileName: string): boolean;
}

const OBJECT_REPLACEMENT = "￼";
function count(text: string, part: string) {
  return text.split(part).length - 1;
}
export function attachmentAppeared(
  before: SensorFocus,
  after: SensorFocus,
  fileName: string
) {
  if (after.veto) return false;
  if (after.app?.pid !== before.app?.pid) return false;
  // The same box, with no focus move between: a paste that landed elsewhere confirms nothing.
  if (after.elementHash !== before.elementHash) return false;
  if (after.focusChangeEpoch !== before.focusChangeEpoch) return false;
  if (after.window?.windowId !== before.window?.windowId) return false;
  const was = before.element?.value ?? "";
  const now = after.element?.value ?? "";
  if (!after.element?.editable) return false;
  return (
    count(now, OBJECT_REPLACEMENT) > count(was, OBJECT_REPLACEMENT) ||
    (!was.includes(fileName) && now.includes(fileName))
  );
}

const CHAT_COMPOSER_ROLES = ["AXTextArea", "AXTextField"] as const;
const chatAdapter = (bundleId: string, appName: string): PasteAdapter => ({
  bundleId,
  appName,
  verified: true,
  verifiedComposerRole: CHAT_COMPOSER_ROLES,
  restoreAfterSettle: true,
  draftConfirmed: attachmentAppeared,
});

export const DEFAULT_PASTE_ADAPTERS: readonly PasteAdapter[] = [
  chatAdapter("com.apple.MobileSMS", "Messages"),
  {
    // Measured on Mail 16.0 (macOS 27.0.1): ⌘V of a file in the compose body (a WebKit web area, `AXWebArea`) adds it
    // to the unsent draft as an attachment, sends and uploads nothing, and the body's text gains one U+FFFC. Not
    // verified for Apply: Mail stays Copy + drag out.
    bundleId: "com.apple.mail",
    appName: "Mail",
    verified: false,
    verifiedComposerRole: "AXTextArea",
    draftConfirmed: attachmentAppeared,
  },
  chatAdapter("com.tinyspeck.slackmacgap", "Slack"),
  chatAdapter("com.electron.lark", "Feishu"),
  chatAdapter("com.bytedance.macos.feishu", "Feishu"),
  chatAdapter("com.larksuite.larkApp", "Lark"),
  chatAdapter("com.larksuite.macos.lark", "Lark"),
  chatAdapter("com.tencent.xinWeChat", "WeChat"),
  chatAdapter("ru.keepcoder.Telegram", "Telegram"),
  chatAdapter("com.hnc.Discord", "Discord"),
  chatAdapter("net.whatsapp.WhatsApp", "WhatsApp"),
];

function compareVersions(a: string, b: string) {
  const left = a.split(".").map((part) => Number.parseInt(part, 10) || 0);
  const right = b.split(".").map((part) => Number.parseInt(part, 10) || 0);
  for (let i = 0; i < Math.max(left.length, right.length); i++) {
    const delta = (left[i] ?? 0) - (right[i] ?? 0);
    if (delta !== 0) return delta;
  }
  return 0;
}

export function verifiedPasteAdapter(
  adapters: readonly PasteAdapter[],
  target: { bundleId: string; role: string | null; version?: string | null }
): PasteAdapter | undefined {
  return adapters.find((adapter) => {
    if (!adapter.verified || adapter.bundleId !== target.bundleId) return false;
    const roles = Array.isArray(adapter.verifiedComposerRole)
      ? adapter.verifiedComposerRole
      : [adapter.verifiedComposerRole];
    if (!target.role || !roles.includes(target.role)) return false;
    if (adapter.minVersion || adapter.maxVersion) {
      if (!target.version) return false;
      if (adapter.minVersion && compareVersions(target.version, adapter.minVersion) < 0)
        return false;
      if (adapter.maxVersion && compareVersions(target.version, adapter.maxVersion) > 0)
        return false;
    }
    return true;
  });
}

export interface ShownCardBinding {
  cardId: string;
  path: string;
  fileName: string;
  stat: HotFileStat;
  scopeKey: string;
  windowId: number;
  pid: number;
  appBundleId: string;
  elementHash: number | null;
  clipboardChangeCount: number | null;
  focusAtShow: SensorFocus;
}

export type LivenessFailure =
  | "no_sample"
  | "window_changed"
  | "scope_changed"
  | "not_editable"
  | "file_changed"
  | "clipboard_changed";

export function livenessFailures({
  card,
  fresh,
  freshScopeKey,
  freshStat,
  clipboardChangeCount,
}: {
  card: ShownCardBinding;
  fresh: SensorFocus | null;
  freshScopeKey: string | null;
  freshStat: HotFileStat | null;
  clipboardChangeCount: number | null;
}): LivenessFailure[] {
  const failures: LivenessFailure[] = [];
  if (!fresh || fresh.veto || !fresh.app) failures.push("no_sample");
  if (fresh?.window?.windowId !== card.windowId || fresh?.app?.pid !== card.pid)
    failures.push("window_changed");
  if (freshScopeKey !== card.scopeKey) failures.push("scope_changed");
  if (!fresh?.element?.editable) failures.push("not_editable");
  if (
    !freshStat ||
    freshStat.inodeKey !== card.stat.inodeKey ||
    freshStat.mtimeMs !== card.stat.mtimeMs
  )
    failures.push("file_changed");
  if (
    card.clipboardChangeCount === null ||
    clipboardChangeCount !== card.clipboardChangeCount
  )
    failures.push("clipboard_changed");
  return failures;
}

type PasteResult = Extract<SensorToMain, { type: "paste_result" }>;

export interface PasteSensor {
  sample(): Promise<SensorFocus | null>;
  pasteFile(args: {
    path: string;
    expectedPid: number;
    expectedWindowId: number;
    expectedElementHash: number;
    expectedFocusChangeEpoch: number;
    expectedChangeCount: number;
  }): Promise<PasteResult | null>;
  restoreClipboard(snapshotId: string): Promise<boolean>;
  discardClipboard(snapshotId: string): void;
  clipboardChangeCount(): number | null;
}

export type AttachOutcome =
  | { status: "downgraded"; failures: LivenessFailure[] | ["paste_rejected"] }
  | { status: "pasted"; clipboardRestored: boolean };

export class SafePaster {
  readonly #clock: MainClock;
  readonly #sensor: PasteSensor;
  readonly #statProbe: StatProbe;
  readonly #scopeKeyOf: (focus: SensorFocus) => string;

  constructor({
    clock,
    sensor,
    statProbe,
    scopeKeyOf,
  }: {
    clock: MainClock;
    sensor: PasteSensor;
    statProbe: StatProbe;
    scopeKeyOf: (focus: SensorFocus) => string;
  }) {
    this.#clock = clock;
    this.#sensor = sensor;
    this.#statProbe = statProbe;
    this.#scopeKeyOf = scopeKeyOf;
  }

  async attach(
    card: ShownCardBinding,
    adapter: PasteAdapter,
    hooks?: { onPosted?: () => void }
  ): Promise<AttachOutcome> {
    const [fresh, freshStat] = await Promise.all([
      this.#sensor.sample(),
      this.#statProbe(card.path),
    ]);
    const failures = livenessFailures({
      card,
      fresh,
      freshScopeKey: fresh ? this.#scopeKeyOf(fresh) : null,
      freshStat,
      clipboardChangeCount: this.#sensor.clipboardChangeCount(),
    });
    if (
      fresh &&
      ((card.elementHash !== null && fresh.elementHash !== card.elementHash) ||
        fresh.focusChangeEpoch !== card.focusAtShow.focusChangeEpoch)
    )
      failures.push("scope_changed");
    if (
      failures.length > 0 ||
      !fresh ||
      card.clipboardChangeCount === null ||
      card.elementHash === null
    )
      return { status: "downgraded", failures: [...new Set(failures)] };

    const pasted = await this.#sensor.pasteFile({
      path: card.path,
      expectedPid: card.pid,
      expectedWindowId: card.windowId,
      expectedElementHash: card.elementHash,
      expectedFocusChangeEpoch: card.focusAtShow.focusChangeEpoch,
      expectedChangeCount: card.clipboardChangeCount,
    });
    if (
      !pasted ||
      pasted.status !== "posted" ||
      pasted.writtenChangeCount === null ||
      pasted.snapshotId === null
    )
      return { status: "downgraded", failures: ["paste_rejected"] };
    const snapshotId = pasted.snapshotId;
    hooks?.onPosted?.();

    // Restore once the draft shows the file, or after the 1500 ms settle window for attachment-tray chat adapters
    // (`restoreAfterSettle`) whose ⌘V does not mutate AXValue, provided no new clipboard write occurred and the
    // original clipboard held no concealed/transient content.
    const deadline = this.#clock.now() + DRAFT_CONFIRM_WINDOW_MS;
    while (this.#clock.now() < deadline) {
      await clockSleep(this.#clock, DRAFT_CONFIRM_POLL_MS);
      if (this.#sensor.clipboardChangeCount() !== pasted.writtenChangeCount) break;
      const after = await this.#sensor.sample();
      if (after && adapter.draftConfirmed(fresh, after, card.fileName)) {
        if (this.#sensor.clipboardChangeCount() !== pasted.writtenChangeCount) break;
        const restored = await this.#sensor.restoreClipboard(snapshotId);
        return { status: "pasted", clipboardRestored: restored };
      }
    }
    if (
      adapter.restoreAfterSettle &&
      this.#sensor.clipboardChangeCount() === pasted.writtenChangeCount
    ) {
      const restored = await this.#sensor.restoreClipboard(snapshotId);
      return { status: "pasted", clipboardRestored: restored };
    }
    this.#sensor.discardClipboard(snapshotId);
    return { status: "pasted", clipboardRestored: false };
  }
}
